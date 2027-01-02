//! `dolly doctor` (is this machine ready?) and `dolly validate` (is this project ready?), plus the
//! `--json` bodies for `dolly inspect` and `dolly meta`.
//!
//! `runValidate`, `writeInspectJson` and `writeMetaJson` never create a GL context, so they work on
//! machines that can't render. Only `runDoctor` opens one. Nothing here flushes the writer.
const std = @import("std");
const build_options = @import("build_options");
const kiln = @import("kiln");
const stage_mod = @import("stage.zig");
const safe_fs = @import("safe_fs.zig");
const gl_mod = @import("../renderer/gl.zig");
const lut_mod = @import("../renderer/lut.zig");
const png_io = @import("../renderer/png_io.zig");
const video_source = @import("../renderer/video_source.zig");
const wav_mod = @import("../audio/wav.zig");

const JSON_OPTS = std.json.Stringify.Options{ .whitespace = .indent_2, .emit_null_optional_fields = false };

fn writeJson(value: anytype, writer: *std.Io.Writer) !void {
    try std.json.Stringify.value(value, JSON_OPTS, writer);
    try writer.writeByte('\n');
}

// ---------------------------------------------------------------------------
// dolly validate
// ---------------------------------------------------------------------------

pub const ValidateOptions = struct {
    /// Warnings fail the run too.
    strict: bool = false,
    json: bool = false,
};

pub const Severity = enum { @"error", warning };

pub const Diagnostic = struct {
    severity: Severity,
    /// Stable machine-readable id, such as `missing_asset`.
    code: []const u8,
    /// Where in `stage.json`, such as `objects[1].states[0].source`.
    path: []const u8,
    message: []const u8,
};

const Validator = struct {
    arena: std.mem.Allocator,
    project_dir: []const u8,
    list: std.ArrayList(Diagnostic) = .empty,
    /// Source path -> probe result, so a clip shared by many states is probed once.
    visuals: std.StringHashMapUnmanaged(Visual) = .empty,

    /// A probed image or clip. `problem` is null when it can be used.
    const Visual = struct {
        problem: ?Problem = null,
        aspect: ?f32 = null,
    };

    const Problem = struct {
        severity: Severity = .@"error",
        code: []const u8,
        message: []const u8,
    };

    fn add(self: *Validator, severity: Severity, code: []const u8, path: []const u8, comptime fmt: []const u8, args: anytype) !void {
        try self.list.append(self.arena, .{
            .severity = severity,
            .code = code,
            .path = path,
            .message = try std.fmt.allocPrint(self.arena, fmt, args),
        });
    }

    fn at(self: *Validator, comptime fmt: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(self.arena, fmt, args);
    }

    fn count(self: *const Validator, severity: Severity) usize {
        var n: usize = 0;
        for (self.list.items) |d| {
            if (d.severity == severity) n += 1;
        }
        return n;
    }

    fn fullPath(self: *Validator, rel: []const u8) ![]const u8 {
        return std.Io.Dir.path.join(self.arena, &.{ self.project_dir, rel });
    }

    /// Null when `rel` names a readable regular file in the project.
    fn fileProblem(self: *Validator, rel: []const u8) !?Problem {
        if (rel.len == 0) return .{ .code = "missing_asset", .message = "the path is empty" };
        const io = safe_fs.defaultIo();
        const full = try self.fullPath(rel);
        const st = std.Io.Dir.cwd().statFile(io, full, .{}) catch |err| return switch (err) {
            error.FileNotFound, error.NotDir => .{ .code = "missing_asset", .message = try self.at("{s} not found", .{rel}) },
            else => .{ .code = "unreadable_asset", .message = try self.at("can't read {s} ({s})", .{ rel, @errorName(err) }) },
        };
        if (st.kind != .file) return .{ .code = "unreadable_asset", .message = try self.at("{s} is not a file", .{rel}) };
        std.Io.Dir.cwd().access(io, full, .{ .read = true }) catch |err| {
            return .{ .code = "unreadable_asset", .message = try self.at("can't read {s} ({s})", .{ rel, @errorName(err) }) };
        };
        return null;
    }

    fn probePng(self: *Validator, rel: []const u8) !Visual {
        if (try self.fileProblem(rel)) |p| return .{ .problem = p };
        const io = safe_fs.defaultIo();
        const bad = Visual{ .problem = .{ .code = "invalid_png", .message = try self.at("{s} is not a readable PNG", .{rel}) } };
        var f = std.Io.Dir.cwd().openFile(io, try self.fullPath(rel), .{}) catch return bad;
        defer f.close(io);
        var hdr: [24]u8 = undefined;
        const n = f.readPositionalAll(io, &hdr, 0) catch return bad;
        if (n < hdr.len or !std.mem.eql(u8, hdr[0..8], "\x89PNG\r\n\x1a\n") or !std.mem.eql(u8, hdr[12..16], "IHDR")) return bad;
        const w = std.mem.readInt(u32, hdr[16..20], .big);
        const h = std.mem.readInt(u32, hdr[20..24], .big);
        if (w == 0 or h == 0) return bad;
        if (w > png_io.MAX_PNG_DIM or h > png_io.MAX_PNG_DIM or @as(u64, w) * h > png_io.MAX_PNG_PIXELS) {
            return .{ .problem = .{ .code = "png_too_large", .message = try self.at("{s} is {d}x{d}, larger than Dolly loads", .{ rel, w, h }) } };
        }
        return .{ .aspect = @as(f32, @floatFromInt(w)) / @as(f32, @floatFromInt(h)) };
    }

    fn probeVisual(self: *Validator, rel: []const u8) !Visual {
        if (!video_source.isVideoPath(rel)) return self.probePng(rel);
        if (try self.fileProblem(rel)) |p| return .{ .problem = p };
        const info = video_source.probeVideo(self.arena, try self.fullPath(rel)) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            // `std.process.run` couldn't start ffprobe; the clip itself may be fine.
            error.FileNotFound => .{ .problem = .{
                .severity = .warning,
                .code = "ffprobe_missing",
                .message = try self.at("{s} was not checked because ffprobe is not on PATH", .{rel}),
            } },
            else => .{ .problem = .{ .code = "invalid_video", .message = try self.at("ffprobe can't read {s}", .{rel}) } },
        };
        return .{ .aspect = info.aspect() };
    }

    fn visual(self: *Validator, rel: []const u8) !Visual {
        if (self.visuals.get(rel)) |v| return v;
        const v = try self.probeVisual(rel);
        try self.visuals.put(self.arena, rel, v);
        return v;
    }

    /// `drawn` is false for media the renderer never loads; problems there are only warnings.
    fn checkStates(self: *Validator, states: []const stage_mod.UiState, prefix: []const u8, drawn: bool) !void {
        var first_aspect: ?f32 = null;
        for (states, 0..) |st, i| {
            const path = try self.at("{s}states[{d}].source", .{ prefix, i });
            const v = try self.visual(st.source);
            if (v.problem) |p| {
                try self.add(if (drawn) p.severity else .warning, p.code, path, "{s}", .{p.message});
                continue;
            }
            const aspect = v.aspect orelse continue;
            if (i == 0) first_aspect = aspect;
            const first = first_aspect orelse continue;
            // Same limit as `video_source.StateMediaSet`, which refuses to load the stage.
            if (drawn and @abs(aspect - first) > 0.02) {
                try self.add(.@"error", "mismatched_state_aspect", path, "{s} has aspect {d:.3}, but the first state has {d:.3}", .{ st.source, aspect, first });
            }
        }
    }

    fn checkMask(self: *Validator, rel: []const u8, path: []const u8) !void {
        const p = (try self.probePng(rel)).problem orelse return;
        try self.add(p.severity, p.code, path, "{s}", .{p.message});
    }

    fn checkLut(self: *Validator, rel: []const u8) !void {
        const path = "film.lut_path";
        if (try self.fileProblem(rel)) |p| return self.add(p.severity, p.code, path, "{s}", .{p.message});
        const raw = lut_mod.readProjectFile(self.arena, self.project_dir, rel) catch |err| {
            return self.add(.@"error", "invalid_lut", path, "can't read LUT {s} ({s})", .{ rel, @errorName(err) });
        };
        var cube = lut_mod.parse(self.arena, raw) catch |err| {
            return self.add(.@"error", "invalid_lut", path, "invalid .cube LUT {s} ({s})", .{ rel, @errorName(err) });
        };
        cube.deinit(self.arena);
    }

    /// Checks a WAV the mixer reads directly: 48 kHz, mono or stereo, in a sample format it decodes.
    fn checkWav(self: *Validator, rel: []const u8, path: []const u8) !void {
        if (try self.fileProblem(rel)) |p| return self.add(p.severity, p.code, path, "{s}", .{p.message});
        const info = probeWav(try self.fullPath(rel)) catch {
            return self.add(.@"error", "invalid_wav", path, "{s} is not a readable WAV; convert it with `dolly audio import`", .{rel});
        };
        if (info.sample_rate != wav_mod.SAMPLE_RATE) {
            return self.add(.@"error", "wav_sample_rate", path, "{s} is {d} Hz; Dolly needs 48000 Hz (use `dolly audio import`)", .{ rel, info.sample_rate });
        }
        const decodes = (info.format == 1 and (info.bits == 16 or info.bits == 24 or info.bits == 32)) or (info.format == 3 and info.bits == 32);
        if (!decodes or info.channels < 1 or info.channels > 2) {
            return self.add(.@"error", "unsupported_wav", path, "{s} has an unsupported sample format or channel count (use `dolly audio import`)", .{rel});
        }
    }

    fn checkAudio(self: *Validator, aud: *const stage_mod.AudioSpec) !void {
        const stems = aud.stems orelse {
            // A legacy bed may be any format: ffmpeg decodes what the WAV reader can't.
            if (aud.path) |p| {
                if (try self.fileProblem(p)) |pr| try self.add(pr.severity, pr.code, "audio.path", "{s}", .{pr.message});
            }
            return;
        };
        for (stems, 0..) |*st, i| {
            switch (st.source) {
                .wav => |w| {
                    const base = try self.at("audio.stems[{d}].source.wav", .{i});
                    var active: ?usize = null;
                    if (w.active_take) |tid| {
                        for (w.takes, 0..) |tk, ti| {
                            if (std.mem.eql(u8, tk.id, tid)) {
                                active = ti;
                                break;
                            }
                        }
                        if (active == null) try self.add(.warning, "unresolved_take", try self.at("{s}.active_take", .{base}), "no take is named \"{s}\", so {s} plays instead", .{ tid, w.path });
                    }
                    const base_path = try self.at("{s}.path", .{base});
                    if (active == null) {
                        try self.checkWav(w.path, base_path);
                    } else if (try self.fileProblem(w.path)) |p| {
                        try self.add(.warning, p.code, base_path, "{s} (not playing: another take is active)", .{p.message});
                    }
                    for (w.takes, 0..) |tk, ti| {
                        const take_path = try self.at("{s}.takes[{d}].path", .{ base, ti });
                        if (active == ti) {
                            try self.checkWav(tk.path, take_path);
                        } else if (try self.fileProblem(tk.path)) |p| {
                            try self.add(.warning, p.code, take_path, "{s} (not playing: this take is inactive)", .{p.message});
                        }
                    }
                },
                .hit => |h| if (h.wav_path) |p| try self.checkWav(p, try self.at("audio.stems[{d}].source.hit.wav_path", .{i})),
                .tone, .noise => {},
            }
        }
        if (aud.reverb) |rev| switch (rev.ir) {
            .wav => |p| try self.checkWav(p, "audio.reverb.ir.wav"),
            .noise => {},
        };
    }

    fn checkCues(self: *Validator, s: *const stage_mod.Stage) !void {
        for (s.cues, 0..) |cue, i| {
            const expect = cue.expect orelse continue;
            if (expect.state_id) |id| {
                if (!hasState(s, id)) {
                    try self.add(.@"error", "unresolved_state_id", try self.at("cues[{d}].expect.state_id", .{i}), "cue \"{s}\" expects state \"{s}\", which doesn't exist", .{ cue.id, id });
                }
            }
            if (expect.stem_id) |id| {
                if (!hasStem(s, id)) {
                    try self.add(.@"error", "unresolved_stem_id", try self.at("cues[{d}].expect.stem_id", .{i}), "cue \"{s}\" expects stem \"{s}\", which doesn't exist", .{ cue.id, id });
                }
            }
        }
    }

    fn checkPastEnd(self: *Validator, s: *const stage_mod.Stage) !void {
        const past = stage_mod.pastEnd(s, s.meta.duration_sec, s.meta.fps);
        const rows = [_]struct { usize, []const u8, []const u8, []const u8 }{
            .{ past.keyframes, "keyframes_past_end", "keyframes", "keyframe(s)" },
            .{ past.states, "states_past_end", "states", "state(s)" },
            .{ past.cues, "cues_past_end", "cues", "cue(s)" },
            .{ past.stem_ends, "stem_ends_past_end", "audio.stems", "stem(s)" },
        };
        for (rows) |row| {
            if (row[0] == 0) continue;
            try self.add(.warning, row[1], row[2], "{d} {s} past the {d:.2}s end will not play", .{ row[0], row[3], s.meta.duration_sec });
        }
    }

    fn checkStage(self: *Validator, s: *const stage_mod.Stage) !void {
        // Root states only give cue times and the default aspect once `objects` exists.
        try self.checkStates(s.states, "", s.objects == null);
        var base_mask_used = s.objects == null;
        if (s.objects) |objs| {
            for (objs, 0..) |*obj, i| {
                try self.checkStates(obj.states, try self.at("objects[{d}].", .{i}), true);
                const surface_mask = if (obj.surface) |ov| ov.mask else null;
                if (obj.mask) |m| {
                    try self.checkMask(m, try self.at("objects[{d}].mask", .{i}));
                } else if (surface_mask) |m| {
                    try self.checkMask(m, try self.at("objects[{d}].surface.mask", .{i}));
                } else if (obj.effectiveMask(s.surface) != null) {
                    base_mask_used = true;
                }
            }
        }
        if (s.surface.mask) |m| {
            if (base_mask_used) try self.checkMask(m, "surface.mask");
        }
        if (s.film.lut_path) |lp| try self.checkLut(lp);
        const transfer = s.film.effectiveHdrTransfer();
        if (transfer != .sdr) {
            if (s.film.effectiveLutStrength() > 0) {
                try self.add(.warning, "hdr_display_lut", "film.lut_path", "Dolly treats .cube files as SDR display LUTs. Check the {s} grade without the LUT by setting film.lut_strength to 0.", .{transfer.toString()});
            }
            if (std.mem.eql(u8, s.stage.background_mode, "transparent")) {
                try self.add(.warning, "hdr_transparent", "stage.background_mode", "Transparent ProRes and PNG exports are SDR. Use an opaque background for {s} delivery or set film.hdr_transfer to sdr.", .{transfer.toString()});
            }
        }
        if (s.audio) |*aud| try self.checkAudio(aud);
        try self.checkCues(s);
        try self.checkPastEnd(s);
    }

    /// Parses `stage.json` like `stage.loadFromSlice`, but says where the JSON is wrong.
    fn loadStage(self: *Validator) !?stage_mod.Stage {
        const full = try self.fullPath("stage.json");
        const data = std.Io.Dir.cwd().readFileAlloc(safe_fs.defaultIo(), full, self.arena, .limited(stage_mod.MAX_STAGE_JSON_BYTES)) catch |err| {
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.FileNotFound, error.NotDir => try self.add(.@"error", "stage_not_found", "stage.json", "no Dolly project at {s}", .{self.project_dir}),
                else => try self.add(.@"error", "stage_unreadable", "stage.json", "can't read stage.json ({s})", .{@errorName(err)}),
            }
            return null;
        };
        var scanner = std.json.Scanner.initCompleteInput(self.arena, data);
        var where = std.json.Scanner.Diagnostics{};
        scanner.enableDiagnostics(&where);
        const s = std.json.parseFromTokenSourceLeaky(stage_mod.Stage, self.arena, &scanner, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = false,
        }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try self.add(.@"error", "stage_parse_error", "stage.json", "{s} at line {d}, column {d}", .{ @errorName(err), where.getLine(), where.getColumn() });
            return null;
        };
        s.validate() catch |err| {
            try self.add(.@"error", "invalid_stage", "stage.json", "{s}", .{@errorName(err)});
            return null;
        };
        return s;
    }
};

fn hasState(s: *const stage_mod.Stage, id: []const u8) bool {
    for (s.states) |st| if (std.mem.eql(u8, st.id, id)) return true;
    for (s.objects orelse &.{}) |obj| {
        for (obj.states) |st| if (std.mem.eql(u8, st.id, id)) return true;
    }
    return false;
}

fn hasStem(s: *const stage_mod.Stage, id: []const u8) bool {
    const aud = s.audio orelse return false;
    for (aud.stems orelse &.{}) |st| if (std.mem.eql(u8, st.id, id)) return true;
    return false;
}

const WavInfo = struct { format: u16, channels: u16, sample_rate: u32, bits: u16 };

/// Walks the chunk headers only, so long files cost the same as short ones.
fn probeWav(path: []const u8) !WavInfo {
    const io = safe_fs.defaultIo();
    var f = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    const size = (try f.stat(io)).size;
    var riff: [12]u8 = undefined;
    if (try f.readPositionalAll(io, &riff, 0) < riff.len) return error.InvalidWav;
    if (!std.mem.eql(u8, riff[0..4], "RIFF") or !std.mem.eql(u8, riff[8..12], "WAVE")) return error.InvalidWav;

    var info: ?WavInfo = null;
    var has_data = false;
    var pos: u64 = 12;
    while (pos + 8 <= size) {
        var head: [8]u8 = undefined;
        if (try f.readPositionalAll(io, &head, pos) < head.len) break;
        const len = std.mem.readInt(u32, head[4..8], .little);
        pos += 8;
        if (pos + len > size) break;
        if (std.mem.eql(u8, head[0..4], "fmt ") and len >= 16) {
            var fmt: [40]u8 = @splat(0);
            _ = try f.readPositionalAll(io, fmt[0..@min(len, fmt.len)], pos);
            var format = std.mem.readInt(u16, fmt[0..2], .little);
            // WAVE_FORMAT_EXTENSIBLE keeps the real format at the start of its subformat GUID.
            if (format == 0xFFFE and len >= 40) format = std.mem.readInt(u16, fmt[24..26], .little);
            info = .{
                .format = format,
                .channels = std.mem.readInt(u16, fmt[2..4], .little),
                .sample_rate = std.mem.readInt(u32, fmt[4..8], .little),
                .bits = std.mem.readInt(u16, fmt[14..16], .little),
            };
        } else if (std.mem.eql(u8, head[0..4], "data")) {
            has_data = true;
        }
        pos += @as(u64, len) + (len & 1);
    }
    if (!has_data) return error.InvalidWav;
    return info orelse error.InvalidWav;
}

/// Checks `<project_dir>/stage.json` and every file it references without a GPU, and writes the
/// findings. Returns whether the project passed: no errors, and with `strict` no warnings either.
pub fn runValidate(allocator: std.mem.Allocator, project_dir: []const u8, opts: ValidateOptions, writer: *std.Io.Writer) !bool {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var v = Validator{ .arena = arena_state.allocator(), .project_dir = project_dir };

    const loaded = try v.loadStage();
    if (loaded) |*s| try v.checkStage(s);

    const errors = v.count(.@"error");
    const warnings = v.count(.warning);
    const ok = errors == 0 and (!opts.strict or warnings == 0);
    if (opts.json) {
        try writeJson(.{
            .ok = ok,
            .strict = opts.strict,
            .project = project_dir,
            .schema_version = if (loaded) |s| @as(?[]const u8, s.schema_version) else null,
            .errors = errors,
            .warnings = warnings,
            .diagnostics = v.list.items,
        }, writer);
        return ok;
    }
    for (v.list.items) |d| {
        try writer.print("{s}[{s}] {s}: {s}\n", .{ @tagName(d.severity), d.code, d.path, d.message });
    }
    try writer.print("{s}: {s} ({d} error(s), {d} warning(s){s})\n", .{
        if (ok) "OK" else "FAILED",
        project_dir,
        errors,
        warnings,
        if (opts.strict) ", strict" else "",
    });
    return ok;
}

// ---------------------------------------------------------------------------
// dolly doctor
// ---------------------------------------------------------------------------

pub const DoctorOptions = struct {
    /// Also check what `dolly capture` needs: Node and a Chromium-family browser.
    check_capture: bool = false,
    json: bool = false,
};

/// `warn` limits some features; `fail` means Dolly can't do its main job here.
pub const CheckStatus = enum { ok, warn, fail };

pub const DoctorCheck = struct {
    name: []const u8,
    status: CheckStatus,
    detail: []const u8,
    /// What to do about it, when `status` isn't `ok`.
    fix: ?[]const u8 = null,
};

/// 4K output plus overscan needs textures up to this size.
const MIN_TEXTURE_SIZE: i32 = 4096;
/// `dolly capture` is developed and tested on this Node major version.
const CAPTURE_NODE_MAJOR: u32 = 26;

const FFMPEG_FIX = "Install ffmpeg (macOS: `brew install ffmpeg`) and make sure it is on PATH.";

const Doctor = struct {
    arena: std.mem.Allocator,
    checks: std.ArrayList(DoctorCheck) = .empty,
    gpu: ?gl_mod.GlCaps = null,

    fn add(self: *Doctor, name: []const u8, status: CheckStatus, detail: []const u8, fix: ?[]const u8) !void {
        try self.checks.append(self.arena, .{
            .name = name,
            .status = status,
            .detail = detail,
            .fix = if (status == .ok) null else fix,
        });
    }

    fn print(self: *Doctor, comptime fmt: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(self.arena, fmt, args);
    }

    /// Stdout of a command that exited 0, or null when it is missing or failed.
    fn output(self: *Doctor, argv: []const []const u8) !?[]const u8 {
        const res = std.process.run(self.arena, safe_fs.defaultIo(), .{
            .argv = argv,
            .stdout_limit = .limited(4 * 1024 * 1024),
            .stderr_limit = .limited(1024 * 1024),
        }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
        return if (res.term == .exited and res.term.exited == 0) res.stdout else null;
    }

    fn checkGpu(self: *Doctor) !void {
        const api = if (gl_mod.is_macos) "CGL" else "EGL";
        const fix = "Rendering needs a GPU driver or a software renderer. On Linux without a GPU, install Mesa and set LIBGL_ALWAYS_SOFTWARE=1 EGL_PLATFORM=surfaceless.";
        gl_mod.preferSyncSoftwareJit();
        var ctx = kiln.headless.egl.EglHeadless.init(.{ .width = 16, .height = 16, .format = .rgba8 }) catch |err| {
            try self.add("gl_context", .fail, try self.print("can't create a headless {s} context ({s})", .{ api, @errorName(err) }), fix);
            return;
        };
        defer ctx.deinit();
        var caps = gl_mod.GlCaps.queryLive();
        // GL owns these strings, and they may not outlive the context.
        caps.vendor = try self.arena.dupe(u8, caps.vendor);
        caps.renderer = try self.arena.dupe(u8, caps.renderer);
        caps.version = try self.arena.dupe(u8, caps.version);
        self.gpu = caps;

        try self.add("gl_context", .ok, try self.print("{s}: {s} ({s})", .{ api, caps.renderer, caps.version }), null);
        try self.add(
            "color_buffer_float",
            if (caps.has_color_buffer_float) .ok else .fail,
            if (caps.has_color_buffer_float) "HDR (RGBA16F) render targets work" else "no HDR render targets (EXT_color_buffer_float)",
            "Update the GPU driver, or use Mesa's software renderer.",
        );
        try self.add(
            "max_texture_size",
            if (caps.max_texture_size >= MIN_TEXTURE_SIZE) .ok else .warn,
            try self.print("{d} px", .{caps.max_texture_size}),
            "4K renders need 4096 px textures; render at --1080p instead.",
        );
    }

    fn checkFfmpeg(self: *Doctor) !void {
        for ([_][]const u8{ "ffmpeg", "ffprobe" }) |tool| {
            if (try self.output(&.{ tool, "-version" })) |out| {
                try self.add(tool, .ok, firstLine(out), null);
            } else {
                try self.add(tool, .fail, try self.print("{s} is missing or doesn't run", .{tool}), FFMPEG_FIX);
            }
        }
        const encoders = try self.output(&.{ "ffmpeg", "-hide_banner", "-encoders" }) orelse "";
        const rows = [_]struct { []const u8, CheckStatus, []const u8 }{
            .{ "libx264", .fail, "H.264, the default export codec" },
            .{ "libx265", .warn, "--codec hevc10" },
            .{ "prores_ks", .warn, "--codec prores4444" },
        };
        for (rows) |row| {
            const found = listsName(encoders, row[0]);
            try self.add(
                try self.print("encoder_{s}", .{row[0]}),
                if (found) .ok else row[1],
                try self.print("{s} ({s})", .{ if (found) "available" else "missing from ffmpeg", row[2] }),
                "Install a full ffmpeg build that includes this encoder.",
            );
        }
        const filters = try self.output(&.{ "ffmpeg", "-hide_banner", "-filters" }) orelse "";
        const found = listsName(filters, "ebur128");
        try self.add(
            "filter_ebur128",
            if (found) .ok else .warn,
            if (found) "available (loudness of delivered files)" else "missing from ffmpeg (loudness of delivered files)",
            "Install a full ffmpeg build that includes the ebur128 filter.",
        );
    }

    fn checkCapture(self: *Doctor) !void {
        const node_fix = "Install Node 26 and make sure `node` is on PATH.";
        if (try self.output(&.{ "node", "--version" })) |out| {
            const version = firstLine(out);
            const digits = std.mem.trimStart(u8, version, "v");
            const major = std.fmt.parseInt(u32, digits[0 .. std.mem.findScalar(u8, digits, '.') orelse digits.len], 10) catch 0;
            try self.add("node", if (major >= CAPTURE_NODE_MAJOR) .ok else .warn, version, node_fix);
        } else {
            try self.add("node", .fail, "node is missing or doesn't run", node_fix);
        }

        const env = getEnv("DOLLY_BROWSER");
        const env_ok = if (env) |e| try self.findProgram(e) else null;
        const found = env_ok orelse try self.findBrowser();
        const fix = "Install Chromium or Chrome, or set DOLLY_BROWSER to its executable.";
        if (found) |path| {
            if (env != null and env_ok == null) {
                try self.add("browser", .warn, try self.print("DOLLY_BROWSER={s} doesn't exist; capture will use {s}", .{ env.?, path }), "Fix or unset DOLLY_BROWSER.");
            } else {
                try self.add("browser", .ok, path, null);
            }
        } else {
            try self.add("browser", .fail, "no Chromium or Chrome found", fix);
        }
    }

    /// Same places, in the same order, as `browserBins` in `capture/capture.zig`.
    fn findBrowser(self: *Doctor) !?[]const u8 {
        for ([_][]const u8{ "chromium", "google-chrome-stable", "google-chrome" }) |name| {
            if (try self.findProgram(name)) |p| return p;
        }
        const home = getEnv("HOME") orelse "";
        const chrome = "Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
        const chromium = "Applications/Chromium.app/Contents/MacOS/Chromium";
        for ([_][]const u8{
            "/" ++ chrome,
            try std.Io.Dir.path.join(self.arena, &.{ home, chrome }),
            "/" ++ chromium,
            try std.Io.Dir.path.join(self.arena, &.{ home, chromium }),
            "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
            "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
        }) |path| {
            if (isExecutable(path)) return path;
        }
        return null;
    }

    /// Resolves a path, or a bare name through PATH, to an executable file.
    fn findProgram(self: *Doctor, name: []const u8) !?[]const u8 {
        if (std.mem.findScalar(u8, name, '/') != null) return if (isExecutable(name)) name else null;
        var dirs = std.mem.tokenizeScalar(u8, getEnv("PATH") orelse "", ':');
        while (dirs.next()) |dir| {
            const full = try std.Io.Dir.path.join(self.arena, &.{ dir, name });
            if (isExecutable(full)) return full;
        }
        return null;
    }
};

fn getEnv(name: [*:0]const u8) ?[]const u8 {
    const v = std.mem.span(std.c.getenv(name) orelse return null);
    return if (v.len == 0) null else v;
}

fn isExecutable(path: []const u8) bool {
    const io = safe_fs.defaultIo();
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    if (st.kind != .file) return false;
    std.Io.Dir.cwd().access(io, path, .{ .execute = true }) catch return false;
    return true;
}

fn firstLine(s: []const u8) []const u8 {
    return std.mem.trim(u8, s[0 .. std.mem.findScalar(u8, s, '\n') orelse s.len], " \r\t");
}

/// Whether `ffmpeg -encoders` / `-filters` lists `name`: `<flags> <name> <description>` per line.
fn listsName(listing: []const u8, name: []const u8) bool {
    var lines = std.mem.tokenizeScalar(u8, listing, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " \t\r");
        _ = words.next() orelse continue;
        if (std.mem.eql(u8, words.next() orelse continue, name)) return true;
    }
    return false;
}

/// Checks that this machine can render, encode and (optionally) capture, and writes a report.
/// Needs no project. Returns false when any check failed; warnings don't count.
pub fn runDoctor(allocator: std.mem.Allocator, opts: DoctorOptions, writer: *std.Io.Writer) !bool {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var d = Doctor{ .arena = arena_state.allocator() };
    try d.checkGpu();
    try d.checkFfmpeg();
    if (opts.check_capture) try d.checkCapture();

    var ok = true;
    for (d.checks.items) |c| {
        if (c.status == .fail) ok = false;
    }
    if (opts.json) {
        try writeJson(.{ .ok = ok, .version = build_options.version, .checks = d.checks.items, .gpu = d.gpu }, writer);
        return ok;
    }
    try writer.print("dolly {s} doctor\n", .{build_options.version});
    for (d.checks.items) |c| {
        try writer.print("  {s: <4}  {s: <18}  {s}\n", .{ @tagName(c.status), c.name, c.detail });
        if (c.fix) |fix| try writer.print("        {s: <18}  -> {s}\n", .{ "", fix });
    }
    try writer.writeAll(if (ok) "Ready to render.\n" else "Not ready: fix the failed checks above.\n");
    return ok;
}

// ---------------------------------------------------------------------------
// dolly inspect --json / dolly meta --json
// ---------------------------------------------------------------------------

/// Body of `dolly inspect --json`. Pass `caps` only for `--gpu`; otherwise `gpu` is omitted.
pub fn writeInspectJson(s: *const stage_mod.Stage, caps: ?gl_mod.GlCaps, writer: *std.Io.Writer) !void {
    var state_count = s.states.len;
    for (s.objects orelse &.{}) |obj| state_count += obj.states.len;
    const stems: usize = if (s.audio) |a| (if (a.stems) |st| st.len else @intFromBool(a.path != null)) else 0;
    try writeJson(.{
        .name = s.meta.name,
        .schema_version = s.schema_version,
        .resolution = s.meta.resolution,
        .fps = s.meta.fps,
        .duration_sec = s.meta.duration_sec,
        .frames = s.totalFrames(),
        .seed = s.meta.seed,
        .lens = .{
            .focus_interp = s.lens.effectiveFocusInterp(),
            .focus_window = s.lens.focus_window,
            .handheld_amount = s.lens.effectiveHandheldAmount(),
            .handheld_freq_hz = s.lens.effectiveHandheldFreqHz(),
            .tilt_deg = s.lens.effectiveTiltDeg(),
            .tilt_align_object = s.lens.effectiveTiltAlignObject(),
            .bokeh_anamorphic = s.lens.effectiveBokehAnamorphic(),
            .iris_blades = s.lens.effectiveIrisBlades(),
            .iris_rotation_deg = s.lens.effectiveIrisRotationDeg(),
            .cats_eye = s.lens.effectiveCatsEye(),
        },
        .film = .{
            .shoulder_mode = s.film.effectiveShoulderMode(),
            .hdr_transfer = s.film.effectiveHdrTransfer(),
            .hdr_paper_white_nits = s.film.effectiveHdrPaperWhiteNits(),
        },
        .surface = .{
            .virtual_resolution = s.surface.virtual_resolution,
            .subpixel_layout = s.surface.subpixel_layout,
            .subpixel_peak = s.surface.subpixel_peak,
        },
        .counts = .{
            .objects = if (s.objects) |o| o.len else 0,
            .states = state_count,
            .keyframes = s.keyframes.len,
            .cues = s.cues.len,
            .stems = stems,
        },
        .gpu = caps,
    }, writer);
}

/// Body of `dolly meta --json`. `changed` is what `stage.applyMetaEdit` returned; `warnings` lists
/// the `PastEnd` codes for the resulting duration and fps.
pub fn writeMetaJson(s: *const stage_mod.Stage, changed: bool, writer: *std.Io.Writer) !void {
    var codes: [4][]const u8 = undefined;
    try writeJson(.{
        .name = s.meta.name,
        .duration_sec = s.meta.duration_sec,
        .fps = s.meta.fps,
        .frames = s.totalFrames(),
        .resolution = s.meta.resolution,
        .seed = s.meta.seed,
        .changed = changed,
        .warnings = stage_mod.pastEnd(s, s.meta.duration_sec, s.meta.fps).codes(&codes),
    }, writer);
}
