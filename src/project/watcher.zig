const std = @import("std");
const kiln = @import("kiln");
const stage_mod = @import("stage.zig");
const safe_fs = @import("safe_fs.zig");
const video_source = @import("../renderer/video_source.zig");

pub const InputSource = kiln.host.types.InputSource;

/// Manages live two-way sync between Dolly's in-memory mutable `Stage` and `<dir>/stage.json`:
/// - UI edits mark `dirty = true` and debounce (~150ms) an atomic `.tmp` + rename write.
/// - External edits (human editor or coding agent) are detected by mtime + content hash
///   and hot-reloaded without fighting in-progress slider drags.
pub const StageSession = struct {
    allocator: std.mem.Allocator,
    project_dir: []u8,
    stage_path: []u8,
    loaded: stage_mod.LoadedStage,
    /// Mutable live copy of `Stage` (slices point into `loaded.parsed` arena or static preset slices).
    current: stage_mod.Stage,

    dirty: bool = false,
    dirty_since_ns: i128 = 0,
    last_written_hash: u64 = 0,
    last_seen_mtime: i128 = 0,
    last_poll_ns: i128 = 0,
    status_label: []const u8 = "SYNCED",
    revision: u64 = 1,

    /// Optional 96-bin normalized audio waveform peaks (0..1) for the bottom timeline.
    audio_peaks: [96]f32 = @splat(0.0),
    has_audio_peaks: bool = false,
    /// True aspect ratio of `states[0]` read from its 24-byte PNG IHDR header (available before EGL init).
    plane_aspect: f32 = 16.0 / 9.0,
    /// Fingerprint of `states[0]` (`path`, `mtime`, `size`) so idle polls never re-spawn `ffprobe`.
    cached_aspect_hash: u64 = 0,
    /// Content/mtime hash of `states[].source` so GPU textures reload if a frame PNG changes in-place.
    sources_hash: u64 = 0,
    /// Scratch buffer for duration-scaled preset keyframes.
    preset_kf_buf: [8]stage_mod.Keyframe = undefined,

    /// Undo and redo stacks. Each entry is the whole stage serialised as it was before (undo) or
    /// after (redo) one user or agent action, so a restore can never leave dangling slices.
    undo_stack: std.ArrayList(HistoryEntry) = .empty,
    redo_stack: std.ArrayList(HistoryEntry) = .empty,
    /// Stable storage for the label returned by `undo()` / `redo()` after popping an entry.
    last_history_label_buf: [96]u8 = undefined,
    last_history_label_len: usize = 0,
    /// Multi-step agent batch coalescing state: all mutations inside a single agent batch
    /// collapse into one labeled `InputSource.agent` undo checkpoint.
    agent_batch_depth: u32 = 0,
    agent_batch_checkpointed: bool = false,
    agent_batch_mutated: bool = false,
    agent_batch_label_buf: [96]u8 = undefined,
    agent_batch_label_len: usize = 0,
    /// History the batch's checkpoint set aside: the user's redo entries, and the oldest undo
    /// entry if the checkpoint pushed it past `HISTORY_MAX`. A rolled-back or no-op batch puts
    /// them back; a committed batch frees them.
    agent_batch_saved_redo: std.ArrayList(HistoryEntry) = .empty,
    agent_batch_trimmed_undo: ?HistoryEntry = null,

    pub const HISTORY_MAX: usize = 64;

    pub const HistoryEntry = struct {
        bytes: []u8,
        label_buf: [96]u8 = undefined,
        label_len: usize = 0,
        source: InputSource = .user,

        pub fn label(self: *const HistoryEntry) []const u8 {
            return self.label_buf[0..self.label_len];
        }

        pub fn init(bytes: []u8, text: []const u8, source: InputSource) HistoryEntry {
            var e = HistoryEntry{
                .bytes = bytes,
                .source = source,
            };
            const n = @min(text.len, e.label_buf.len);
            @memcpy(e.label_buf[0..n], text[0..n]);
            e.label_len = n;
            return e;
        }
    };

    pub fn init(allocator: std.mem.Allocator, project_dir: []const u8) !StageSession {
        const default_path = try std.Io.Dir.path.join(allocator, &.{ project_dir, "stage.json" });
        defer allocator.free(default_path);
        return initWithStagePath(allocator, project_dir, default_path);
    }

    /// Like `init`, but loads, saves, reloads and fingerprints `stage_path_in` instead of
    /// `<project_dir>/stage.json`. Assets (frames, audio) still resolve against `project_dir`.
    /// `dolly open --record` uses this to run Studio on a private copy of the stage.
    pub fn initWithStagePath(allocator: std.mem.Allocator, project_dir: []const u8, stage_path_in: []const u8) !StageSession {
        const dir_copy = try allocator.dupe(u8, project_dir);
        errdefer allocator.free(dir_copy);
        const stage_path = try allocator.dupe(u8, stage_path_in);
        errdefer allocator.free(stage_path);

        var loaded = try stage_mod.loadFromFile(allocator, stage_path);
        errdefer loaded.deinit();

        const cur = loaded.stage().*;
        var self = StageSession{
            .allocator = allocator,
            .project_dir = dir_copy,
            .stage_path = stage_path,
            .loaded = loaded,
            .current = cur,
        };
        self.refreshDiskFingerprint();
        self.refreshAssetMetadata();
        self.loadAudioPeaksIfPresent();
        return self;
    }

    pub fn deinit(self: *StageSession) void {
        if (self.dirty) {
            self.flushSave() catch {};
        }
        self.dropAgentBatchHistory();
        self.clearHistory(&self.undo_stack);
        self.clearHistory(&self.redo_stack);
        self.undo_stack.deinit(self.allocator);
        self.redo_stack.deinit(self.allocator);
        self.agent_batch_saved_redo.deinit(self.allocator);
        self.loaded.deinit();
        self.allocator.free(self.stage_path);
        self.allocator.free(self.project_dir);
    }

    fn clearHistory(self: *StageSession, stack: *std.ArrayList(HistoryEntry)) void {
        for (stack.items) |e| self.allocator.free(e.bytes);
        stack.clearRetainingCapacity();
    }

    /// Puts back the history an agent batch's checkpoint set aside (the batch was rolled back
    /// or changed nothing), so a failed agent call can't cost the user their redo entries.
    fn restoreAgentBatchHistory(self: *StageSession) void {
        if (self.redo_stack.items.len == 0) {
            std.mem.swap(std.ArrayList(HistoryEntry), &self.redo_stack, &self.agent_batch_saved_redo);
        } else {
            self.clearHistory(&self.agent_batch_saved_redo);
        }
        if (self.agent_batch_trimmed_undo) |e| {
            self.agent_batch_trimmed_undo = null;
            if (self.undo_stack.items.len < HISTORY_MAX) {
                self.undo_stack.insert(self.allocator, 0, e) catch self.allocator.free(e.bytes);
            } else {
                self.allocator.free(e.bytes);
            }
        }
    }

    /// Frees the history an agent batch's checkpoint set aside (the checkpoint stands).
    fn dropAgentBatchHistory(self: *StageSession) void {
        self.clearHistory(&self.agent_batch_saved_redo);
        if (self.agent_batch_trimmed_undo) |e| {
            self.agent_batch_trimmed_undo = null;
            self.allocator.free(e.bytes);
        }
    }

    /// Begins an agent batch so multiple mutations coalesce into a single `InputSource.agent`
    /// undo entry (`"Agent: <label>"`). Nestable; pair every call with `endAgentBatch()`.
    pub fn beginAgentBatch(self: *StageSession, label: []const u8) void {
        if (self.agent_batch_depth == 0) {
            const formatted = if (std.mem.startsWith(u8, label, "Agent:"))
                std.fmt.bufPrint(&self.agent_batch_label_buf, "{s}", .{label}) catch self.agent_batch_label_buf[0..0]
            else
                std.fmt.bufPrint(&self.agent_batch_label_buf, "Agent: {s}", .{label}) catch self.agent_batch_label_buf[0..0];
            self.agent_batch_label_len = formatted.len;
            self.agent_batch_checkpointed = false;
            self.agent_batch_mutated = false;
        }
        self.agent_batch_depth += 1;
    }

    /// Ends the outermost agent batch. Returns the coalesced undo label when a local mutation
    /// occurred and the agent checkpoint is still on top of the undo stack; otherwise discards
    /// any unused checkpoint and returns `null`.
    pub fn endAgentBatch(self: *StageSession) ?[]const u8 {
        if (self.agent_batch_depth == 0) return null;
        self.agent_batch_depth -= 1;
        if (self.agent_batch_depth > 0) return null;

        if (!self.agent_batch_checkpointed) return null;
        self.agent_batch_checkpointed = false;
        if (!self.agent_batch_mutated) {
            if (self.lastUndoSource() == .agent) {
                self.discardCheckpoint();
                self.restoreAgentBatchHistory();
            } else {
                self.dropAgentBatchHistory();
            }
            return null;
        }
        self.agent_batch_mutated = false;
        self.dropAgentBatchHistory();
        if (self.lastUndoSource() != .agent) return null;
        return self.agent_batch_label_buf[0..self.agent_batch_label_len];
    }

    /// Aborts the outermost agent batch and rolls back any stage mutations recorded since it began,
    /// leaving the undo and redo stacks clean so partially-failed batches stay atomic.
    pub fn rollbackAgentBatch(self: *StageSession) bool {
        if (self.agent_batch_depth == 0) return false;
        self.agent_batch_depth -= 1;
        if (self.agent_batch_depth > 0) return false;

        const had_checkpoint = self.agent_batch_checkpointed;
        const had_mutation = self.agent_batch_mutated;
        self.agent_batch_checkpointed = false;
        self.agent_batch_mutated = false;

        if (!had_checkpoint or self.lastUndoSource() != .agent) {
            self.dropAgentBatchHistory();
            return false;
        }
        if (!had_mutation) {
            self.discardCheckpoint();
            self.restoreAgentBatchHistory();
            return false;
        }
        if (self.undo() != null) {
            if (self.redo_stack.pop()) |e| self.allocator.free(e.bytes);
            self.restoreAgentBatchHistory();
            self.flushSave() catch {};
            return true;
        }
        self.dropAgentBatchHistory();
        return false;
    }

    /// Records the stage as it is now, before one user action changes it. Call once per action
    /// (once per drag, not once per pointer move). A new action discards anything left to redo.
    pub fn checkpoint(self: *StageSession, label: []const u8) void {
        self.checkpointWithSource(label, if (self.agent_batch_depth > 0) .agent else .user);
    }

    /// Provenance-tagged checkpoint. When an agent batch is active, collapses subsequent
    /// checkpoints in the same batch into the single batch undo entry.
    pub fn checkpointWithSource(self: *StageSession, label: []const u8, source: InputSource) void {
        var effective_label = label;
        var effective_source = source;
        if (self.agent_batch_depth > 0) {
            if (self.agent_batch_checkpointed) return;
            self.agent_batch_checkpointed = true;
            effective_label = self.agent_batch_label_buf[0..self.agent_batch_label_len];
            effective_source = .agent;
        }
        const bytes = stage_mod.serializeAlloc(self.allocator, &self.current) catch {
            if (self.agent_batch_depth > 0) self.agent_batch_checkpointed = false;
            return;
        };
        const in_batch = self.agent_batch_depth > 0;
        if (self.undo_stack.items.len >= HISTORY_MAX) {
            const oldest = self.undo_stack.orderedRemove(0);
            if (in_batch and self.agent_batch_trimmed_undo == null) {
                self.agent_batch_trimmed_undo = oldest;
            } else {
                self.allocator.free(oldest.bytes);
            }
        }
        self.undo_stack.append(self.allocator, HistoryEntry.init(bytes, effective_label, effective_source)) catch {
            self.allocator.free(bytes);
            if (in_batch) {
                self.agent_batch_checkpointed = false;
                self.restoreAgentBatchHistory();
            }
            return;
        };
        if (in_batch and self.agent_batch_saved_redo.items.len == 0) {
            // Set the user's redo entries aside rather than freeing them: if the batch fails or
            // changes nothing, `restoreAgentBatchHistory` puts them back.
            std.mem.swap(std.ArrayList(HistoryEntry), &self.redo_stack, &self.agent_batch_saved_redo);
        } else {
            self.clearHistory(&self.redo_stack);
        }
    }

    /// Drops the newest checkpoint without restoring it (the action turned out to change nothing).
    pub fn discardCheckpoint(self: *StageSession) void {
        if (self.agent_batch_depth > 0) return;
        if (self.undo_stack.pop()) |e| self.allocator.free(e.bytes);
    }

    pub fn lastUndoSource(self: *const StageSession) ?InputSource {
        if (self.undo_stack.items.len == 0) return null;
        return self.undo_stack.items[self.undo_stack.items.len - 1].source;
    }

    pub fn lastUndoLabel(self: *const StageSession) ?[]const u8 {
        if (self.undo_stack.items.len == 0) return null;
        return self.undo_stack.items[self.undo_stack.items.len - 1].label();
    }

    pub fn canUndo(self: *const StageSession) bool {
        return self.undo_stack.items.len > 0;
    }

    pub fn canRedo(self: *const StageSession) bool {
        return self.redo_stack.items.len > 0;
    }

    /// Restores the stage to how it was before the last action. Returns that action's label.
    pub fn undo(self: *StageSession) ?[]const u8 {
        return self.stepHistory(&self.undo_stack, &self.redo_stack);
    }

    /// Re-applies the action that `undo` last took back. Returns its label.
    pub fn redo(self: *StageSession) ?[]const u8 {
        return self.stepHistory(&self.redo_stack, &self.undo_stack);
    }

    fn stepHistory(
        self: *StageSession,
        from: *std.ArrayList(HistoryEntry),
        to: *std.ArrayList(HistoryEntry),
    ) ?[]const u8 {
        const entry = from.pop() orelse return null;
        const now_bytes = stage_mod.serializeAlloc(self.allocator, &self.current) catch {
            from.append(self.allocator, entry) catch self.allocator.free(entry.bytes);
            return null;
        };
        const next_loaded = stage_mod.loadFromSlice(self.allocator, entry.bytes) catch {
            self.allocator.free(now_bytes);
            self.allocator.free(entry.bytes);
            return null;
        };
        const lbl = entry.label();
        const n = @min(lbl.len, self.last_history_label_buf.len);
        @memcpy(self.last_history_label_buf[0..n], lbl[0..n]);
        self.last_history_label_len = n;

        to.append(self.allocator, HistoryEntry.init(now_bytes, lbl, entry.source)) catch self.allocator.free(now_bytes);
        self.allocator.free(entry.bytes);

        self.loaded.deinit();
        self.loaded = next_loaded;
        self.current = self.loaded.stage().*;
        self.markDirty();
        return self.last_history_label_buf[0..self.last_history_label_len];
    }

    /// Re-homes `current` into a fresh arena after an edit pointed one of its slices at
    /// temporary memory (a new keyframe list, a changed stem). The caller may free that
    /// temporary memory as soon as this returns. Nothing is written to disk here.
    pub fn rebuild(self: *StageSession) !void {
        const bytes = try stage_mod.serializeAlloc(self.allocator, &self.current);
        defer self.allocator.free(bytes);
        const next_loaded = try stage_mod.loadFromSlice(self.allocator, bytes);
        self.loaded.deinit();
        self.loaded = next_loaded;
        self.current = self.loaded.stage().*;
    }

    pub fn markDirty(self: *StageSession) void {
        self.dirty = true;
        self.dirty_since_ns = safe_fs.nowNs();
        self.status_label = "EDITING";
        self.revision += 1;
        if (self.agent_batch_depth > 0 and self.agent_batch_checkpointed) {
            self.agent_batch_mutated = true;
        }
    }

    pub fn applyPreset(self: *StageSession, preset: stage_mod.PresetKind) void {
        const p = stage_mod.makePreset(self.current.meta.name, preset);
        const n = @min(p.keyframes.len, self.preset_kf_buf.len);
        const scale = if (p.meta.duration_sec > 0.01) self.current.meta.duration_sec / p.meta.duration_sec else 1.0;
        for (0..n) |i| {
            self.preset_kf_buf[i] = p.keyframes[i];
            self.preset_kf_buf[i].t_sec = p.keyframes[i].t_sec * scale;
        }
        self.current.keyframes = self.preset_kf_buf[0..n];
        self.current.lens = p.lens;
        // Move the keyframes out of the scratch buffer so a later edit can never alias it.
        self.rebuild() catch {};
        self.markDirty();
    }

    /// Periodic tick: flushes debounced saves (~150ms) and polls for external `stage.json` edits (~250ms).
    /// Returns true if an external edit was hot-reloaded.
    pub fn tick(self: *StageSession, force_flush: bool) bool {
        const now = safe_fs.nowNs();
        if (self.dirty and (force_flush or (now - self.dirty_since_ns) >= 150 * std.time.ns_per_ms)) {
            self.flushSave() catch |err| {
                if (err == error.ExternalConflict) {
                    self.dirty = false;
                    _ = self.pollExternalReload();
                    self.status_label = "CONFLICT";
                    return true;
                }
                std.log.warn("stage.json atomic save failed: {}", .{err});
                self.status_label = "SAVE ERR";
                return false;
            };
        }

        if (!self.dirty and (now - self.last_poll_ns) >= 250 * std.time.ns_per_ms) {
            self.last_poll_ns = now;
            return self.pollExternalReload();
        }
        return false;
    }

    pub fn flushSave(self: *StageSession) !void {
        const io = safe_fs.defaultIo();
        // Detect concurrent external edits before overwriting (e.g. MCP + Studio open simultaneously)
        if (std.Io.Dir.cwd().statFile(io, self.stage_path, .{})) |st| {
            const st_mtime: i128 = @intCast(st.mtime.nanoseconds);
            if (st_mtime != self.last_seen_mtime and self.last_seen_mtime != 0) {
                if (std.Io.Dir.cwd().readFileAlloc(io, self.stage_path, self.allocator, .limited(8 * 1024 * 1024))) |raw| {
                    defer self.allocator.free(raw);
                    if (std.hash.Wyhash.hash(0, raw) != self.last_written_hash) {
                        return error.ExternalConflict;
                    }
                } else |_| {}
            }
        } else |_| {}

        try stage_mod.saveAtomic(self.allocator, self.stage_path, &self.current);
        self.dirty = false;
        self.status_label = "SYNCED";
        self.refreshDiskFingerprint();
        self.refreshAssetMetadata();
    }

    /// Saves unconditionally (reloads after save so arena owns any freshly mutated slices cleanly).
    pub fn forceSaveAndReload(self: *StageSession) !void {
        try stage_mod.saveAtomic(self.allocator, self.stage_path, &self.current);
        const next_loaded = try stage_mod.loadFromFile(self.allocator, self.stage_path);
        self.loaded.deinit();
        self.loaded = next_loaded;
        self.current = self.loaded.stage().*;
        self.dirty = false;
        self.status_label = "SYNCED";
        self.revision += 1;
        if (self.agent_batch_depth > 0 and self.agent_batch_checkpointed) {
            self.agent_batch_mutated = true;
        }
        self.refreshDiskFingerprint();
        self.refreshAssetMetadata();
    }

    pub fn pollExternalReload(self: *StageSession) bool {
        if (self.dirty) return false;
        const io = safe_fs.defaultIo();
        const stat = std.Io.Dir.cwd().statFile(io, self.stage_path, .{}) catch return false;
        const stat_mtime: i128 = @intCast(stat.mtime.nanoseconds);
        if (stat_mtime == self.last_seen_mtime) {
            // Still refresh asset mtime hash so in-place PNG recaptures trigger texture reloads
            const prev_src = self.sources_hash;
            self.refreshAssetMetadata();
            if (self.sources_hash != prev_src) {
                self.revision += 1;
                return true;
            }
            return false;
        }

        const raw = std.Io.Dir.cwd().readFileAlloc(io, self.stage_path, self.allocator, .limited(8 * 1024 * 1024)) catch return false;
        defer self.allocator.free(raw);
        const h = std.hash.Wyhash.hash(0, raw);
        if (h == self.last_written_hash) {
            self.last_seen_mtime = stat_mtime;
            return false;
        }

        const next_loaded = stage_mod.loadFromFile(self.allocator, self.stage_path) catch |err| {
            std.log.warn("Ignoring invalid external stage.json edit: {}", .{err});
            self.status_label = "JSON ERR";
            return false;
        };

        self.last_seen_mtime = stat_mtime;
        self.loaded.deinit();
        self.loaded = next_loaded;
        self.current = self.loaded.stage().*;
        self.last_written_hash = h;
        self.status_label = "RELOADED";
        self.revision += 1;
        self.refreshAssetMetadata();
        self.loadAudioPeaksIfPresent();
        return true;
    }

    fn hashAssetPath(self: *const StageSession, io: std.Io, hasher: *std.hash.Wyhash, rel: []const u8) void {
        hasher.update(rel);
        hasher.update(&[_]u8{0});
        const full = std.Io.Dir.path.join(self.allocator, &.{ self.project_dir, rel }) catch return;
        defer self.allocator.free(full);
        if (std.Io.Dir.cwd().statFile(io, full, .{})) |fstat| {
            const mt: i64 = @truncate(fstat.mtime.nanoseconds);
            hasher.update(std.mem.asBytes(&mt));
            hasher.update(std.mem.asBytes(&fstat.size));
        } else |_| {}
    }

    fn refreshAssetMetadata(self: *StageSession) void {
        const io = safe_fs.defaultIo();
        var hasher = std.hash.Wyhash.init(0xD011_7001);
        const am = self.current.surface.effectiveAlphaMode();
        hasher.update(am.toString());
        hasher.update(&[_]u8{0});
        if (self.current.surface.mask) |m| self.hashAssetPath(io, &hasher, m);
        if (self.current.film.lut_path) |p| {
            hasher.update("lut");
            self.hashAssetPath(io, &hasher, p);
        }

        if (self.current.objects) |objs| {
            hasher.update(&[_]u8{1});
            const n_objs: u64 = objs.len;
            hasher.update(std.mem.asBytes(&n_objs));
            for (objs, 0..) |*obj, oi| {
                const oam = obj.effectiveAlphaMode(self.current.surface);
                hasher.update(oam.toString());
                hasher.update(&[_]u8{0});
                if (obj.effectiveMask(self.current.surface)) |m| self.hashAssetPath(io, &hasher, m);
                for (obj.states, 0..) |st, si| {
                    self.hashAssetPath(io, &hasher, st.source);
                    if (oi == 0 and si == 0) {
                        const state0_hash = hasher.final();
                        if (state0_hash != self.cached_aspect_hash) {
                            const full = std.Io.Dir.path.join(self.allocator, &.{ self.project_dir, st.source }) catch continue;
                            defer self.allocator.free(full);
                            if (video_source.isVideoPath(st.source)) {
                                if (video_source.probeVideoAspect(self.allocator, full)) |asp| self.plane_aspect = asp;
                            } else {
                                if (readPngAspect(full)) |asp| self.plane_aspect = asp;
                            }
                            self.cached_aspect_hash = state0_hash;
                        }
                    }
                }
            }
        } else {
            hasher.update(&[_]u8{0});
            for (self.current.states, 0..) |st, i| {
                self.hashAssetPath(io, &hasher, st.source);
                if (i == 0) {
                    const state0_hash = hasher.final();
                    if (state0_hash != self.cached_aspect_hash) {
                        const full = std.Io.Dir.path.join(self.allocator, &.{ self.project_dir, st.source }) catch continue;
                        defer self.allocator.free(full);
                        if (video_source.isVideoPath(st.source)) {
                            if (video_source.probeVideoAspect(self.allocator, full)) |asp| self.plane_aspect = asp;
                        } else {
                            if (readPngAspect(full)) |asp| self.plane_aspect = asp;
                        }
                        self.cached_aspect_hash = state0_hash;
                    }
                }
            }
        }
        self.sources_hash = hasher.final();
    }

    fn readPngAspect(path: []const u8) ?f32 {
        const io = safe_fs.defaultIo();
        var f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
        defer f.close(io);
        var hdr: [24]u8 = undefined;
        const n = f.readPositionalAll(io, &hdr, 0) catch return null;
        if (n < 24) return null;
        const sig = [_]u8{ 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A };
        if (!std.mem.eql(u8, hdr[0..8], &sig)) return null;
        if (!std.mem.eql(u8, hdr[12..16], "IHDR")) return null;
        const w = std.mem.readInt(u32, hdr[16..20], .big);
        const h = std.mem.readInt(u32, hdr[20..24], .big);
        if (w == 0 or h == 0) return null;
        return @as(f32, @floatFromInt(w)) / @as(f32, @floatFromInt(h));
    }

    fn refreshDiskFingerprint(self: *StageSession) void {
        const io = safe_fs.defaultIo();
        if (std.Io.Dir.cwd().statFile(io, self.stage_path, .{})) |st| {
            self.last_seen_mtime = @intCast(st.mtime.nanoseconds);
        } else |_| {}
        if (std.Io.Dir.cwd().readFileAlloc(io, self.stage_path, self.allocator, .limited(8 * 1024 * 1024))) |raw| {
            defer self.allocator.free(raw);
            self.last_written_hash = std.hash.Wyhash.hash(0, raw);
        } else |_| {}
    }

    fn loadAudioPeaksIfPresent(self: *StageSession) void {
        self.has_audio_peaks = false;
        const aud = self.current.audio orelse return;
        const rel_path = aud.path orelse return;
        const full = std.Io.Dir.path.join(self.allocator, &.{ self.project_dir, rel_path }) catch return;
        defer self.allocator.free(full);

        const io = safe_fs.defaultIo();
        const data = std.Io.Dir.cwd().readFileAlloc(io, full, self.allocator, .limited(32 * 1024 * 1024)) catch return;
        defer self.allocator.free(data);

        // Parse standard RIFF/WAVE 16-bit PCM header cleanly for timeline waveform preview
        if (data.len < 44 or !std.mem.eql(u8, data[0..4], "RIFF") or !std.mem.eql(u8, data[8..12], "WAVE")) return;
        var pos: usize = 12;
        var bits_per_sample: u16 = 16;
        var data_slice: []const u8 = &.{};
        while (pos + 8 <= data.len) {
            const id = data[pos .. pos + 4];
            const sz = std.mem.readInt(u32, data[pos + 4 ..][0..4], .little);
            pos += 8;
            if (pos + sz > data.len) break;
            if (std.mem.eql(u8, id, "fmt ") and sz >= 16) {
                bits_per_sample = std.mem.readInt(u16, data[pos + 14 ..][0..2], .little);
            } else if (std.mem.eql(u8, id, "data")) {
                data_slice = data[pos .. pos + sz];
                break;
            }
            pos += sz + (sz & 1);
        }
        if (bits_per_sample != 16 or data_slice.len < 192) return;

        const total_samples = data_slice.len / 2;
        const samples_per_bin = @max(@as(usize, 1), total_samples / self.audio_peaks.len);
        for (0..self.audio_peaks.len) |b| {
            const start = b * samples_per_bin;
            const end = @min(total_samples, start + samples_per_bin);
            var peak: f32 = 0.0;
            var s_i = start;
            while (s_i < end) : (s_i += 1) {
                const v = std.mem.readInt(i16, data_slice[s_i * 2 ..][0..2], .little);
                const av: f32 = @abs(@as(f32, @floatFromInt(v))) / 32768.0;
                if (av > peak) peak = av;
            }
            self.audio_peaks[b] = peak;
        }
        self.has_audio_peaks = true;
    }
};
