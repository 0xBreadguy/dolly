const std = @import("std");
const stage_mod = @import("stage.zig");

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
    audio_peaks: [96]f32 = .{0.0} ** 96,
    has_audio_peaks: bool = false,

    pub fn init(allocator: std.mem.Allocator, project_dir: []const u8) !StageSession {
        const dir_copy = try allocator.dupe(u8, project_dir);
        errdefer allocator.free(dir_copy);
        const stage_path = try std.fs.path.join(allocator, &.{ project_dir, "stage.json" });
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
        self.loadAudioPeaksIfPresent();
        return self;
    }

    pub fn deinit(self: *StageSession) void {
        if (self.dirty) {
            self.flushSave() catch {};
        }
        self.loaded.deinit();
        self.allocator.free(self.stage_path);
        self.allocator.free(self.project_dir);
    }

    pub fn markDirty(self: *StageSession) void {
        self.dirty = true;
        self.dirty_since_ns = std.time.nanoTimestamp();
        self.status_label = "EDITING";
        self.revision += 1;
    }

    pub fn applyPreset(self: *StageSession, preset: stage_mod.PresetKind) void {
        const p = stage_mod.makePreset(self.current.meta.name, preset);
        self.current.keyframes = p.keyframes;
        self.current.lens = p.lens;
        self.markDirty();
    }

    /// Periodic tick: flushes debounced saves (~150ms) and polls for external `stage.json` edits (~250ms).
    /// Returns true if an external edit was hot-reloaded.
    pub fn tick(self: *StageSession, force_flush: bool) bool {
        const now = std.time.nanoTimestamp();
        if (self.dirty and (force_flush or (now - self.dirty_since_ns) >= 150 * std.time.ns_per_ms)) {
            self.flushSave() catch |err| {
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
        try stage_mod.saveAtomic(self.allocator, self.stage_path, &self.current);
        self.dirty = false;
        self.status_label = "SYNCED";
        self.refreshDiskFingerprint();
    }

    pub fn pollExternalReload(self: *StageSession) bool {
        const stat = std.fs.cwd().statFile(self.stage_path) catch return false;
        if (stat.mtime == self.last_seen_mtime) return false;
        self.last_seen_mtime = stat.mtime;

        const raw = std.fs.cwd().readFileAlloc(self.allocator, self.stage_path, 8 * 1024 * 1024) catch return false;
        defer self.allocator.free(raw);
        const h = std.hash.Wyhash.hash(0, raw);
        if (h == self.last_written_hash) return false;

        const next_loaded = stage_mod.loadFromFile(self.allocator, self.stage_path) catch |err| {
            std.log.warn("Ignoring invalid external stage.json edit: {}", .{err});
            self.status_label = "JSON ERR";
            return false;
        };

        self.loaded.deinit();
        self.loaded = next_loaded;
        self.current = self.loaded.stage().*;
        self.last_written_hash = h;
        self.status_label = "RELOADED";
        self.revision += 1;
        self.loadAudioPeaksIfPresent();
        return true;
    }

    fn refreshDiskFingerprint(self: *StageSession) void {
        if (std.fs.cwd().statFile(self.stage_path)) |st| {
            self.last_seen_mtime = st.mtime;
        } else |_| {}
        if (std.fs.cwd().readFileAlloc(self.allocator, self.stage_path, 8 * 1024 * 1024)) |raw| {
            defer self.allocator.free(raw);
            self.last_written_hash = std.hash.Wyhash.hash(0, raw);
        } else |_| {}
    }

    fn loadAudioPeaksIfPresent(self: *StageSession) void {
        self.has_audio_peaks = false;
        const aud = self.current.audio orelse return;
        const full = std.fs.path.join(self.allocator, &.{ self.project_dir, aud.path }) catch return;
        defer self.allocator.free(full);

        const data = std.fs.cwd().readFileAlloc(self.allocator, full, 32 * 1024 * 1024) catch return;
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
