//! Headless scripted Studio recorder (`dolly open <dir> --record <script.json> --out <film.mp4>`).
//!
//! Runs the real `StudioApp` + `LiveStudioHost` offscreen on an EGL/CGL GPU context under a
//! deterministic virtual clock, attaches a real `McpServer` over the live Unix socket for `"mcp"`
//! script events, injects scripted human input (`human_click`, `human_move`, `human_drag`,
//! `human_key`, `human_text`, `human_wheel`) through the exact same `StudioInputRouter` as
//! interactive `dolly open`, and streams GPU readback frames straight into `ffmpeg`.
//!
//! Safety contract (see `docs/recording.md`):
//! - The project's `stage.json` is never written. Studio and the in-process MCP server run on a
//!   private copy inside a fresh `0700` temp directory that is deleted on every exit path.
//! - Output goes only to `--out` (published by an atomic rename once ffmpeg succeeds) and `--log`.
//! - SIGINT/SIGTERM set a process-global flag checked at every frame, MCP pump iteration and
//!   encoder write/wait, so cleanup (kill + reap ffmpeg, delete temp files) always runs. A second
//!   signal force-quits immediately (temp files may then be left behind).
const std = @import("std");
const kiln = @import("kiln");
const clay_mod = kiln.layout.clay;
const semantics_mod = kiln.layout.semantics;
const host_types = kiln.host.types;

const safe_fs = @import("../project/safe_fs.zig");
const gl_mod = @import("../renderer/gl.zig");
const render_4k = @import("../export/render_4k.zig");
const audio_mixer = @import("../audio/mixer.zig");
const wav_mod = @import("../audio/wav.zig");
const studio_app = @import("app.zig");
const agent_bridge = @import("../agent/bridge.zig");
const mcp_server = @import("../mcp/server.zig");

const STUDIO_ATLAS = @embedFile("studio_atlas");

/// Longest recording (and latest event time) a script may ask for.
pub const MAX_DURATION_SEC: f64 = 600.0;
/// Same limit the stage loader uses.
const MAX_STAGE_BYTES: usize = 8 * 1024 * 1024;
const MAX_SCRIPT_BYTES: usize = 4 * 1024 * 1024;
/// A blocked encoder pipe that accepts no bytes for this long fails the recording.
const ENCODER_STALL_MS: f64 = 120_000.0;
/// After SIGTERM, how long ffmpeg gets to exit before SIGKILL.
const ENCODER_TERM_GRACE_MS: f64 = 2_000.0;
/// After closing ffmpeg's stdin on the cancel path, how long it gets to exit on its own.
const ENCODER_EOF_GRACE_MS: f64 = 300.0;

/// MCP tool names a script may call (Dolly's six tools plus Kiln's five built-ins).
const KNOWN_TOOLS = [_][]const u8{
    "get_stage",     "snapshot", "act",       "seek",        "render",            "verify_cues",
    "kiln_snapshot", "kiln_act", "kiln_seek", "kiln_resize", "kiln_export_frame",
};

pub const RecordOptions = struct {
    project_dir: []const u8,
    script_path: []const u8,
    out_path: []const u8,
    width: ?u32 = null,
    height: ?u32 = null,
    dpr: ?f32 = null,
    fps: ?u32 = null,
    codec: render_4k.VideoCodec = .h264,
    audio: ?bool = null,
    log_path: ?[]const u8 = null,
    /// Receives a human-readable reason when `run` returns an error (CLI prints it).
    failure: ?*RecordFailure = null,
    /// Wall-clock budget for one scripted MCP call; exceeding it fails the recording.
    mcp_call_timeout_ms: u32 = 120_000,
    /// Test hook: encoder executable (default `ffmpeg` from `PATH`).
    ffmpeg_path: ?[]const u8 = null,
    /// Test hook: parent directory for the private `dolly-rec-*` dir (default `/tmp`).
    tmp_root: ?[]const u8 = null,
};

pub const RecordSummary = struct {
    width: u32,
    height: u32,
    fps: u32,
    frames_recorded: u64,
    mcp_calls: u64,
    human_events: u64,
    elapsed_ms: f64,
    readback_path: render_4k.ReadbackPath,
};

/// Human-readable failure reason (first failure wins), filled when `run` returns an error.
pub const RecordFailure = struct {
    buf: [2048]u8 = undefined,
    len: usize = 0,
    partial_log_buf: [4096]u8 = undefined,
    partial_log_len: usize = 0,

    pub fn message(self: *const RecordFailure) []const u8 {
        return self.buf[0..self.len];
    }

    fn set(self: *RecordFailure, comptime fmt: []const u8, args: anytype) void {
        if (self.len != 0) return;
        var w = std.Io.Writer.fixed(&self.buf);
        w.print(fmt, args) catch {};
        self.len = w.end;
    }

    /// Where a failed run wrote the MCP calls it made (`<log stem>.failed<ext>`); "" when none.
    pub fn partialLog(self: *const RecordFailure) []const u8 {
        return self.partial_log_buf[0..self.partial_log_len];
    }

    fn setPartialLog(self: *RecordFailure, path: []const u8) void {
        const n = @min(path.len, self.partial_log_buf.len);
        @memcpy(self.partial_log_buf[0..n], path[0..n]);
        self.partial_log_len = n;
    }
};

/// The sibling a failed run writes its partial log to: `film.jsonl` -> `film.failed.jsonl`.
/// `--log` itself is only written next to a published film, so an existing film keeps its log.
pub fn failedLogPath(allocator: std.mem.Allocator, log_path: []const u8) ![]u8 {
    const ext = std.Io.Dir.path.extension(log_path);
    return std.fmt.allocPrint(allocator, "{s}.failed{s}", .{ log_path[0 .. log_path.len - ext.len], ext });
}

fn noteFailure(failure: ?*RecordFailure, comptime fmt: []const u8, args: anytype) void {
    if (failure) |f| f.set(fmt, args);
}

// ---------------------------------------------------------------------------
// Signals (process-global: one active recording per process)
// ---------------------------------------------------------------------------

var g_recording_active = std.atomic.Value(bool).init(false);
var g_interrupted = std.atomic.Value(bool).init(false);
var g_encoder_pid = std.atomic.Value(std.posix.pid_t).init(0);
/// `128 + signo` of the first signal (130 for SIGINT, 143 for SIGTERM); 0 when none arrived.
var g_exit_code = std.atomic.Value(u8).init(0);
/// CLOCK_MONOTONIC time of the first signal (0 when none arrived).
var g_first_signal_ns = std.atomic.Value(i64).init(0);

/// A repeat signal sooner than this after the first is the same stop request delivered twice
/// (`timeout` and other wrappers signal both the child and its process group; so do systemd and
/// CI cancels), so the clean shutdown continues. Only a later, deliberate repeat force-quits.
pub const FORCE_QUIT_AFTER_NS: i64 = std.time.ns_per_s;

/// Files the force-quit path removes with `unlink`/`rmdir` (async-signal-safe), in order: the
/// temp film, the private dir's files, then the private dir itself. NUL-terminated copies,
/// registered as each path becomes known and cleared when the recording returns.
const CleanupSlot = enum(u8) { temp_film, priv_stage, priv_wav, priv_socket, priv_dir };
const CLEANUP_PATH_MAX = 4096;
const CLEANUP_SLOTS = @backingInt(CleanupSlot.priv_dir) + 1;
var g_cleanup_paths: [CLEANUP_SLOTS][CLEANUP_PATH_MAX]u8 = undefined;
var g_cleanup_set: [CLEANUP_SLOTS]std.atomic.Value(bool) = @splat(.init(false));

fn registerCleanup(slot: CleanupSlot, path: []const u8) void {
    const i = @backingInt(slot);
    g_cleanup_set[i].store(false, .seq_cst);
    if (path.len == 0 or path.len >= CLEANUP_PATH_MAX) return;
    @memcpy(g_cleanup_paths[i][0..path.len], path);
    g_cleanup_paths[i][path.len] = 0;
    g_cleanup_set[i].store(true, .seq_cst);
}

fn clearCleanupPaths() void {
    for (&g_cleanup_set) |*f| f.store(false, .seq_cst);
}

/// Force-quit cleanup. Async-signal-safe: `unlink`/`rmdir` on preformatted paths only.
fn forceQuitCleanup() void {
    for (&g_cleanup_set, 0..) |*f, i| {
        if (!f.load(.seq_cst)) continue;
        const p: [*:0]const u8 = @ptrCast(&g_cleanup_paths[i]);
        if (i == @backingInt(CleanupSlot.priv_dir)) {
            _ = std.c.rmdir(p);
        } else {
            _ = std.c.unlink(p);
        }
    }
}

fn monotonicNs() i64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
    return @as(i64, @intCast(ts.sec)) * std.time.ns_per_s + @as(i64, @intCast(ts.nsec));
}

fn interrupted() bool {
    return g_interrupted.load(.seq_cst);
}

/// Shell-convention exit status for an interrupted recording: 130 for SIGINT, 143 for SIGTERM.
pub fn interruptExitCode() u8 {
    const code = g_exit_code.load(.seq_cst);
    return if (code == 0) 130 else code;
}

fn onRecordSignal(sig: std.posix.SIG) callconv(.c) void {
    const code: u8 = 128 +| @as(u8, @truncate(@backingInt(sig)));
    const now = @max(1, monotonicNs());
    // Record the first signal's code and time before raising the flag, so a reader (or a nested
    // handler) that sees the flag also sees them.
    _ = g_exit_code.cmpxchgStrong(0, code, .seq_cst, .seq_cst);
    _ = g_first_signal_ns.cmpxchgStrong(0, now, .seq_cst, .seq_cst);
    if (!g_interrupted.swap(true, .seq_cst)) return;
    // A repeat this soon is the same stop request delivered twice: keep shutting down cleanly.
    if (now - g_first_signal_ns.load(.seq_cst) < FORCE_QUIT_AFTER_NS) return;
    // A deliberate second signal: force quit. Only async-signal-safe calls here.
    const pid = g_encoder_pid.load(.seq_cst);
    if (pid > 0) {
        _ = std.c.kill(-pid, .KILL);
        _ = std.c.kill(pid, .KILL);
    }
    forceQuitCleanup();
    std.c._exit(interruptExitCode());
}

const SignalGuard = struct {
    old_int: std.posix.Sigaction = undefined,
    old_term: std.posix.Sigaction = undefined,

    fn install() SignalGuard {
        g_interrupted.store(false, .seq_cst);
        g_exit_code.store(0, .seq_cst);
        g_first_signal_ns.store(0, .seq_cst);
        clearCleanupPaths();
        // No SA_RESTART: our own poll()/waitpid() calls return EINTR and re-check the flag.
        const act: std.posix.Sigaction = .{
            .handler = .{ .handler = onRecordSignal },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        var g: SignalGuard = .{};
        std.posix.sigaction(.INT, &act, &g.old_int);
        std.posix.sigaction(.TERM, &act, &g.old_term);
        return g;
    }

    fn restore(self: *SignalGuard) void {
        clearCleanupPaths();
        std.posix.sigaction(.INT, &self.old_int, null);
        std.posix.sigaction(.TERM, &self.old_term, null);
    }
};

fn sleepMs(ms: c_int) void {
    var none: [0]std.c.pollfd = .{};
    _ = std.c.poll(&none, 0, ms);
}

// ---------------------------------------------------------------------------
// Script model and strict parsing
// ---------------------------------------------------------------------------

const EventKind = enum {
    mcp,
    human_click,
    human_move,
    human_drag,
    human_key,
    human_text,
    human_wheel,

    fn isPointer(self: EventKind) bool {
        return switch (self) {
            .human_click, .human_move, .human_drag, .human_wheel => true,
            else => false,
        };
    }

    fn allowedKeys(self: EventKind) []const []const u8 {
        return switch (self) {
            .mcp => &.{ "tool", "args", "expect_error" },
            .human_click => &.{ "target", "pos", "uv", "mods" },
            .human_move => &.{ "target", "pos", "uv", "duration_sec", "duration_frames" },
            .human_drag => &.{ "target", "from", "to", "mods", "duration_sec", "duration_frames" },
            .human_key => &.{ "key", "mods" },
            .human_text => &.{"text"},
            .human_wheel => &.{ "target", "pos", "uv", "dx", "dy", "mods" },
        };
    }
};

const ScheduledEvent = struct {
    kind: EventKind,
    /// Index in the script's `events` array (for error messages).
    index: usize,
    start_frame: u64,
    /// Inclusive last frame this event touches (`== start_frame` for instant events).
    end_frame: u64,
    // MCP fields
    tool: ?[]u8 = null,
    args_json: ?[]u8 = null,
    expect_error: bool = false,
    // Human input fields
    target: ?[]u8 = null,
    pos: ?[2]f32 = null,
    uv: ?[2]f32 = null,
    from: ?[2]f32 = null,
    to: ?[2]f32 = null,
    key: ?[]u8 = null,
    text: ?[]u8 = null,
    mods: host_types.Modifiers = .{},
    dx: f32 = 0.0,
    dy: f32 = 0.0,
    // Active gesture runtime state
    active: bool = false,
    resolved_from: [2]f32 = .{ 0.0, 0.0 },
    resolved_to: [2]f32 = .{ 0.0, 0.0 },
    last_pos: [2]f32 = .{ 0.0, 0.0 },

    fn deinit(self: *ScheduledEvent, allocator: std.mem.Allocator) void {
        if (self.tool) |s| allocator.free(s);
        if (self.args_json) |s| allocator.free(s);
        if (self.target) |s| allocator.free(s);
        if (self.key) |s| allocator.free(s);
        if (self.text) |s| allocator.free(s);
    }
};

const ParsedScript = struct {
    width: u32 = 1600,
    height: u32 = 960,
    dpr: f32 = 1.0,
    fps: u32 = 60,
    duration_sec: ?f64 = null,
    audio: bool = false,
    events: std.ArrayList(ScheduledEvent) = .empty,

    fn deinit(self: *ParsedScript, allocator: std.mem.Allocator) void {
        for (self.events.items) |*ev| ev.deinit(allocator);
        self.events.deinit(allocator);
    }
};

/// Formats script errors as `events[3] (human_click): ...` and returns `error.InvalidRecordScript`.
const ScriptCtx = struct {
    failure: ?*RecordFailure,
    index: ?usize = null,
    kind: ?EventKind = null,

    fn err(self: ScriptCtx, comptime fmt: []const u8, args: anytype) error{InvalidRecordScript} {
        if (self.failure) |f| {
            if (f.len == 0) {
                var w = std.Io.Writer.fixed(&f.buf);
                if (self.index) |i| {
                    w.print("record script: events[{d}]", .{i}) catch {};
                    if (self.kind) |k| w.print(" ({s})", .{@tagName(k)}) catch {};
                    w.writeAll(": ") catch {};
                } else {
                    w.writeAll("record script: ") catch {};
                }
                w.print(fmt, args) catch {};
                f.len = w.end;
            }
        }
        return error.InvalidRecordScript;
    }

    fn optNumber(self: ScriptCtx, obj: std.json.ObjectMap, key: []const u8) !?f64 {
        const v = obj.get(key) orelse return null;
        const f: f64 = switch (v) {
            .integer => |i| @floatFromInt(i),
            .float => |x| x,
            else => return self.err("`{s}` must be a number", .{key}),
        };
        if (!std.math.isFinite(f)) return self.err("`{s}` must be finite", .{key});
        return f;
    }

    /// A whole number (`3` or `3.0`); fractional values and non-numbers are errors, never truncated.
    fn optWhole(self: ScriptCtx, obj: std.json.ObjectMap, key: []const u8) !?i64 {
        const v = obj.get(key) orelse return null;
        return switch (v) {
            .integer => |i| i,
            .float => |x| blk: {
                if (!std.math.isFinite(x) or x != @trunc(x) or @abs(x) > 9.0e15) {
                    return self.err("`{s}` must be a whole number", .{key});
                }
                break :blk @intFromFloat(x);
            },
            .number_string => self.err("`{s}` is out of range", .{key}),
            else => self.err("`{s}` must be a whole number", .{key}),
        };
    }

    fn optBool(self: ScriptCtx, obj: std.json.ObjectMap, key: []const u8) !?bool {
        const v = obj.get(key) orelse return null;
        return switch (v) {
            .bool => |b| b,
            else => self.err("`{s}` must be true or false", .{key}),
        };
    }

    fn optString(self: ScriptCtx, obj: std.json.ObjectMap, key: []const u8) !?[]const u8 {
        const v = obj.get(key) orelse return null;
        return switch (v) {
            .string => |s| s,
            else => self.err("`{s}` must be a string", .{key}),
        };
    }

    fn optVec2(self: ScriptCtx, obj: std.json.ObjectMap, key: []const u8) !?[2]f32 {
        const v = obj.get(key) orelse return null;
        const arr = switch (v) {
            .array => |a| a,
            else => return self.err("`{s}` must be a [x, y] array", .{key}),
        };
        if (arr.items.len != 2) return self.err("`{s}` must have exactly two numbers", .{key});
        var out: [2]f32 = undefined;
        for (arr.items, 0..) |item, i| {
            const f: f64 = switch (item) {
                .integer => |n| @floatFromInt(n),
                .float => |x| x,
                else => return self.err("`{s}` must contain numbers", .{key}),
            };
            if (!std.math.isFinite(f) or @abs(f) > 1.0e6) return self.err("`{s}` values must be finite", .{key});
            out[i] = @floatCast(f);
        }
        return out;
    }

    fn optUv(self: ScriptCtx, obj: std.json.ObjectMap, key: []const u8) !?[2]f32 {
        const v = (try self.optVec2(obj, key)) orelse return null;
        if (v[0] < 0.0 or v[0] > 1.0 or v[1] < 0.0 or v[1] > 1.0) {
            return self.err("`{s}` is a position inside the target and must be within [0, 1]", .{key});
        }
        return v;
    }

    /// Seconds or frames (mutually exclusive), validated `0..=600 s` BEFORE any float->int conversion.
    fn optFrames(self: ScriptCtx, obj: std.json.ObjectMap, sec_key: []const u8, frame_key: []const u8, fps: u32) !?u64 {
        const frames_val = try self.optWhole(obj, frame_key);
        const sec_val = try self.optNumber(obj, sec_key);
        if (frames_val != null and sec_val != null) {
            return self.err("use `{s}` or `{s}`, not both", .{ sec_key, frame_key });
        }
        const max_frames: i64 = @intFromFloat(MAX_DURATION_SEC * @as(f64, @floatFromInt(fps)));
        if (frames_val) |n| {
            if (n < 0 or n > max_frames) return self.err("`{s}` must be between 0 and {d}", .{ frame_key, max_frames });
            return @intCast(n);
        }
        if (sec_val) |s| {
            if (s < 0.0 or s > MAX_DURATION_SEC) return self.err("`{s}` must be between 0 and 600 seconds", .{sec_key});
            return @intFromFloat(@round(s * @as(f64, @floatFromInt(fps))));
        }
        return null;
    }

    fn mods(self: ScriptCtx, obj: std.json.ObjectMap) !host_types.Modifiers {
        var out: host_types.Modifiers = .{};
        const mv = obj.get("mods") orelse return out;
        const arr = switch (mv) {
            .array => |a| a,
            else => return self.err("`mods` must be an array of strings", .{}),
        };
        for (arr.items) |item| {
            const s = switch (item) {
                .string => |str| str,
                else => return self.err("`mods` must be an array of strings", .{}),
            };
            if (std.ascii.eqlIgnoreCase(s, "ctrl") or std.ascii.eqlIgnoreCase(s, "control")) {
                out.ctrl = true;
            } else if (std.ascii.eqlIgnoreCase(s, "shift")) {
                out.shift = true;
            } else if (std.ascii.eqlIgnoreCase(s, "alt") or std.ascii.eqlIgnoreCase(s, "option")) {
                out.alt = true;
            } else if (std.ascii.eqlIgnoreCase(s, "super") or std.ascii.eqlIgnoreCase(s, "cmd") or std.ascii.eqlIgnoreCase(s, "meta")) {
                out.super = true;
            } else {
                return self.err("unknown modifier '{s}' (use ctrl, shift, alt, super)", .{s});
            }
        }
        return out;
    }
};

fn isCommentKey(key: []const u8) bool {
    return key.len > 0 and key[0] == '_';
}

fn containsKey(list: []const []const u8, key: []const u8) bool {
    for (list) |k| {
        if (std.mem.eql(u8, k, key)) return true;
    }
    return false;
}

fn isKnownTool(name: []const u8) bool {
    return containsKey(&KNOWN_TOOLS, name);
}

fn parseScriptFile(allocator: std.mem.Allocator, script_path: []const u8, fps_override: ?u32, failure: ?*RecordFailure) !ParsedScript {
    const io = safe_fs.defaultIo();
    const raw = std.Io.Dir.cwd().readFileAlloc(io, script_path, allocator, .limited(MAX_SCRIPT_BYTES)) catch |err| {
        noteFailure(failure, "could not read record script '{s}': {s}", .{ script_path, @errorName(err) });
        return err;
    };
    defer allocator.free(raw);
    return parseScriptSlice(allocator, raw, fps_override, failure);
}

fn parseScriptSlice(allocator: std.mem.Allocator, raw: []const u8, fps_override: ?u32, failure: ?*RecordFailure) !ParsedScript {
    const top = ScriptCtx{ .failure = failure };
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{}) catch |err| {
        return top.err("not valid JSON ({s})", .{@errorName(err)});
    };
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |o| o,
        else => return top.err("the top level must be a JSON object", .{}),
    };

    const top_keys = [_][]const u8{ "width", "height", "dpr", "fps", "duration_sec", "audio", "events" };
    {
        var it = root.iterator();
        while (it.next()) |entry| {
            const k = entry.key_ptr.*;
            if (!containsKey(&top_keys, k) and !isCommentKey(k)) return top.err("unknown field `{s}`", .{k});
        }
    }

    var script = ParsedScript{};
    errdefer script.deinit(allocator);

    if (try top.optWhole(root, "width")) |w| {
        if (w < 320 or w > 7680) return top.err("`width` must be between 320 and 7680", .{});
        script.width = @intCast(w);
    }
    if (try top.optWhole(root, "height")) |h| {
        if (h < 240 or h > 4320) return top.err("`height` must be between 240 and 4320", .{});
        script.height = @intCast(h);
    }
    if (try top.optNumber(root, "dpr")) |d| {
        if (d < 0.5 or d > 4.0) return top.err("`dpr` must be between 0.5 and 4", .{});
        script.dpr = @floatCast(d);
    }
    if (try top.optWhole(root, "fps")) |f| {
        if (f != 24 and f != 30 and f != 60) return top.err("`fps` must be 24, 30 or 60", .{});
        script.fps = @intCast(f);
    }
    if (fps_override) |f| {
        if (f != 24 and f != 30 and f != 60) {
            noteFailure(failure, "--fps must be 24, 30 or 60", .{});
            return error.InvalidFps;
        }
        script.fps = f;
    }
    if (try top.optNumber(root, "duration_sec")) |d| {
        if (d <= 0.0 or d > MAX_DURATION_SEC) return top.err("`duration_sec` must be greater than 0 and at most 600", .{});
        script.duration_sec = d;
    }
    if (try top.optBool(root, "audio")) |a| script.audio = a;

    const fps = script.fps;
    const evs_val = root.get("events") orelse return script;
    const arr = switch (evs_val) {
        .array => |a| a,
        else => return top.err("`events` must be an array", .{}),
    };
    for (arr.items, 0..) |item, idx| {
        var ctx = ScriptCtx{ .failure = failure, .index = idx };
        const obj = switch (item) {
            .object => |o| o,
            else => return ctx.err("each event must be a JSON object", .{}),
        };
        const type_str = (try ctx.optString(obj, "type")) orelse return ctx.err("missing `type`", .{});
        const kind = std.meta.stringToEnum(EventKind, type_str) orelse
            return ctx.err("unknown event type '{s}'", .{type_str});
        ctx.kind = kind;

        {
            var it = obj.iterator();
            while (it.next()) |entry| {
                const k = entry.key_ptr.*;
                if (std.mem.eql(u8, k, "type") or std.mem.eql(u8, k, "at_sec") or std.mem.eql(u8, k, "at_frame")) continue;
                if (isCommentKey(k) or containsKey(kind.allowedKeys(), k)) continue;
                if (std.mem.eql(u8, k, "target") and (kind == .human_key or kind == .human_text)) {
                    return ctx.err("`target` isn't supported here; keys and text go to the focused control (click it first)", .{});
                }
                if (std.mem.eql(u8, k, "expect_error")) return ctx.err("`expect_error` only applies to mcp events", .{});
                return ctx.err("unknown field `{s}`", .{k});
            }
        }

        const start_frame: u64 = (try ctx.optFrames(obj, "at_sec", "at_frame", fps)) orelse 0;
        const dur_opt = try ctx.optFrames(obj, "duration_sec", "duration_frames", fps);
        const dur_frames: u64 = switch (kind) {
            // A drag always spans at least one frame so its pointer-up lands on a later frame.
            .human_drag => @max(@as(u64, 1), dur_opt orelse @as(u64, @intFromFloat(@round(0.4 * @as(f64, @floatFromInt(fps)))))),
            .human_move => dur_opt orelse 0,
            else => 0,
        };

        var ev = ScheduledEvent{
            .kind = kind,
            .index = idx,
            .start_frame = start_frame,
            .end_frame = start_frame + dur_frames,
            .mods = try ctx.mods(obj),
        };
        errdefer ev.deinit(allocator);

        if (try ctx.optString(obj, "target")) |t| {
            if (t.len == 0) return ctx.err("`target` must not be empty", .{});
            ev.target = try allocator.dupe(u8, t);
        }
        ev.pos = try ctx.optVec2(obj, "pos");
        ev.uv = try ctx.optUv(obj, "uv");
        if (ev.target != null) {
            ev.from = try ctx.optUv(obj, "from");
            ev.to = try ctx.optUv(obj, "to");
        } else {
            ev.from = try ctx.optVec2(obj, "from");
            ev.to = try ctx.optVec2(obj, "to");
        }
        if (try ctx.optNumber(obj, "dx")) |v| {
            if (@abs(v) > 1.0e6) return ctx.err("`dx` must be between -1e6 and 1e6", .{});
            ev.dx = @floatCast(v);
        }
        if (try ctx.optNumber(obj, "dy")) |v| {
            if (@abs(v) > 1.0e6) return ctx.err("`dy` must be between -1e6 and 1e6", .{});
            ev.dy = @floatCast(v);
        }

        if (ev.pos != null and ev.target != null) return ctx.err("use `pos` or `target`, not both", .{});
        if (ev.uv != null and ev.target == null) return ctx.err("`uv` needs a `target`", .{});

        switch (kind) {
            .mcp => {
                const tool_name = (try ctx.optString(obj, "tool")) orelse return ctx.err("missing `tool`", .{});
                if (!isKnownTool(tool_name)) return ctx.err("unknown MCP tool '{s}'", .{tool_name});
                ev.tool = try allocator.dupe(u8, tool_name);
                ev.expect_error = (try ctx.optBool(obj, "expect_error")) orelse false;
                var args_w: std.Io.Writer.Allocating = .init(allocator);
                errdefer args_w.deinit();
                if (obj.get("args")) |av| {
                    if (av != .object) return ctx.err("`args` must be a JSON object", .{});
                    try std.json.Stringify.value(av, .{}, &args_w.writer);
                } else {
                    try args_w.writer.writeAll("{}");
                }
                ev.args_json = try args_w.toOwnedSlice();
            },
            .human_click, .human_move, .human_wheel => {
                if (ev.pos == null and ev.target == null) return ctx.err("needs `pos` or `target`", .{});
            },
            .human_drag => {
                if (ev.target == null and (ev.from == null or ev.to == null)) {
                    return ctx.err("needs `target`, or both `from` and `to`", .{});
                }
            },
            .human_key => {
                const k = (try ctx.optString(obj, "key")) orelse return ctx.err("missing `key`", .{});
                if (host_types.KeyShortcut.parse(k).key == .unknown) return ctx.err("unknown key '{s}'", .{k});
                ev.key = try allocator.dupe(u8, k);
            },
            .human_text => {
                const t = (try ctx.optString(obj, "text")) orelse return ctx.err("missing `text`", .{});
                if (t.len == 0) return ctx.err("`text` must not be empty", .{});
                ev.text = try allocator.dupe(u8, t);
            },
        }

        try script.events.append(allocator, ev);
    }

    return script;
}

/// Total frames for the recording: explicit `duration_sec`, or the longer of the stage duration and
/// the last event + 0.5 s, capped at 600 s.
fn computeTotalFrames(script: *const ParsedScript, fps: u32, stage_duration_sec: f64) u64 {
    const fps_f: f64 = @floatFromInt(fps);
    var max_end: u64 = 0;
    for (script.events.items) |ev| max_end = @max(max_end, ev.end_frame);
    const derived = @min(MAX_DURATION_SEC, @max(@min(stage_duration_sec, MAX_DURATION_SEC), (@as(f64, @floatFromInt(max_end)) / fps_f) + 0.5));
    const duration_sec = script.duration_sec orelse derived;
    return @max(@as(u64, 1), @as(u64, @intFromFloat(@round(duration_sec * fps_f))));
}

/// Every event (including a drag's pointer-up frame) must land inside `0..<total_frames`, and a
/// pointer gesture that spans frames (drag, move with a duration) can't overlap another pointer event.
fn validateSchedule(script: *const ParsedScript, total_frames: u64, fps: u32, failure: ?*RecordFailure) !void {
    const fps_f: f64 = @floatFromInt(fps);
    for (script.events.items) |ev| {
        if (ev.end_frame >= total_frames) {
            const ctx = ScriptCtx{ .failure = failure, .index = ev.index, .kind = ev.kind };
            if (script.duration_sec != null) {
                return ctx.err("ends at frame {d} ({d:.3} s) but `duration_sec` only gives frames 0..{d}", .{
                    ev.end_frame, @as(f64, @floatFromInt(ev.end_frame)) / fps_f, total_frames - 1,
                });
            }
            return ctx.err("ends at frame {d} ({d:.3} s), past the 600 s limit", .{
                ev.end_frame, @as(f64, @floatFromInt(ev.end_frame)) / fps_f,
            });
        }
    }
    for (script.events.items, 0..) |a, i| {
        if (!a.kind.isPointer() or a.end_frame == a.start_frame) continue;
        for (script.events.items, 0..) |b, j| {
            if (i == j or !b.kind.isPointer()) continue;
            if (b.start_frame <= a.end_frame and a.start_frame <= b.end_frame) {
                const ctx = ScriptCtx{ .failure = failure, .index = b.index, .kind = b.kind };
                return ctx.err("overlaps the {s} at events[{d}] (frames {d}..{d}); pointer gestures can't overlap", .{
                    @tagName(a.kind), a.index, a.start_frame, a.end_frame,
                });
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Output aliasing (checked before anything is created)
// ---------------------------------------------------------------------------

const PathId = struct {
    canon: []u8,
    exists: bool = false,
    inode: u64 = 0,
    size: u64 = 0,
    mtime_ns: i128 = 0,

    fn init(allocator: std.mem.Allocator, path: []const u8) !PathId {
        const io = safe_fs.defaultIo();
        const cwd = std.Io.Dir.cwd();
        var id: PathId = .{ .canon = undefined };
        if (cwd.realPathFileAlloc(io, path, allocator)) |rp| {
            defer allocator.free(rp);
            id.canon = try allocator.dupe(u8, rp);
        } else |_| {
            const parent = std.Io.Dir.path.dirname(path) orelse ".";
            const base = std.Io.Dir.path.basename(path);
            if (cwd.realPathFileAlloc(io, parent, allocator)) |rp| {
                defer allocator.free(rp);
                id.canon = try std.Io.Dir.path.join(allocator, &.{ rp, base });
            } else |_| {
                const cwd_abs = try cwd.realPathFileAlloc(io, ".", allocator);
                defer allocator.free(cwd_abs);
                id.canon = try std.fs.path.resolveAlloc(allocator, &.{ cwd_abs, path });
            }
        }
        if (cwd.statFile(io, path, .{})) |st| {
            id.exists = true;
            id.inode = @intCast(st.inode);
            id.size = st.size;
            id.mtime_ns = @intCast(st.mtime.nanoseconds);
        } else |_| {}
        return id;
    }

    fn deinit(self: *PathId, allocator: std.mem.Allocator) void {
        allocator.free(self.canon);
    }

    fn same(a: *const PathId, b: *const PathId) bool {
        if (std.mem.eql(u8, a.canon, b.canon)) return true;
        return a.exists and b.exists and a.inode == b.inode and a.size == b.size and a.mtime_ns == b.mtime_ns;
    }
};

/// `--out` / `--log` must be a regular file or not exist yet. A directory (or other special
/// file) would otherwise only fail at publish time, after the whole film rendered.
fn checkOutputTarget(failure: ?*RecordFailure, flag: []const u8, path: []const u8) !void {
    const st = std.Io.Dir.cwd().statFile(safe_fs.defaultIo(), path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => {
            noteFailure(failure, "{s} '{s}': {s}", .{ flag, path, @errorName(err) });
            return err;
        },
    };
    switch (st.kind) {
        .file => {},
        .sym_link => {
            noteFailure(failure, "{s} '{s}' is a symlink; give the real path", .{ flag, path });
            return error.SymlinkNotAllowed;
        },
        else => {
            noteFailure(failure, "{s} '{s}' exists and isn't a regular file", .{ flag, path });
            return error.OutputNotAFile;
        },
    }
}

fn checkOutputAliases(allocator: std.mem.Allocator, opts: *const RecordOptions) !void {
    try checkOutputTarget(opts.failure, "--out", opts.out_path);
    if (opts.log_path) |lp| try checkOutputTarget(opts.failure, "--log", lp);

    const stage_path = try std.Io.Dir.path.join(allocator, &.{ opts.project_dir, "stage.json" });
    defer allocator.free(stage_path);
    var stage_id = try PathId.init(allocator, stage_path);
    defer stage_id.deinit(allocator);
    var script_id = try PathId.init(allocator, opts.script_path);
    defer script_id.deinit(allocator);
    var out_id = try PathId.init(allocator, opts.out_path);
    defer out_id.deinit(allocator);

    if (out_id.same(&stage_id)) {
        noteFailure(opts.failure, "--out '{s}' is the project's stage.json; pick another file", .{opts.out_path});
        return error.OutputAliasesInput;
    }
    if (out_id.same(&script_id)) {
        noteFailure(opts.failure, "--out '{s}' is the record script itself; pick another file", .{opts.out_path});
        return error.OutputAliasesInput;
    }
    if (opts.log_path) |lp| {
        var log_id = try PathId.init(allocator, lp);
        defer log_id.deinit(allocator);
        if (log_id.same(&stage_id)) {
            noteFailure(opts.failure, "--log '{s}' is the project's stage.json; pick another file", .{lp});
            return error.OutputAliasesInput;
        }
        if (log_id.same(&script_id)) {
            noteFailure(opts.failure, "--log '{s}' is the record script itself; pick another file", .{lp});
            return error.OutputAliasesInput;
        }
        if (log_id.same(&out_id)) {
            noteFailure(opts.failure, "--log and --out are the same file ('{s}')", .{lp});
            return error.OutputAliasesInput;
        }
        // A failed run writes `<log stem>.failed<ext>`; it must not land on an input or the film.
        const failed_log = try failedLogPath(allocator, lp);
        defer allocator.free(failed_log);
        try checkOutputTarget(opts.failure, "--log's failure sibling", failed_log);
        var failed_id = try PathId.init(allocator, failed_log);
        defer failed_id.deinit(allocator);
        if (failed_id.same(&stage_id) or failed_id.same(&script_id) or failed_id.same(&out_id)) {
            noteFailure(opts.failure, "--log '{s}' would put a failed run's log at '{s}', which is an input or --out", .{ lp, failed_log });
            return error.OutputAliasesInput;
        }
    }
}

// ---------------------------------------------------------------------------
// Private working directory
// ---------------------------------------------------------------------------

/// Creates `<root>/dolly-rec-<hex>` exclusively (`mkdir` fails if it exists) with mode `0700`.
fn createPrivateDir(allocator: std.mem.Allocator, root: []const u8) ![]u8 {
    const trimmed = std.mem.trimEnd(u8, root, "/");
    var attempt: usize = 0;
    while (attempt < 16) : (attempt += 1) {
        const hex = safe_fs.randomHex16();
        const path = try std.fmt.allocPrint(allocator, "{s}/dolly-rec-{s}", .{ trimmed, &hex });
        errdefer allocator.free(path);
        const path_z = try allocator.dupeSentinel(u8, path, 0);
        defer allocator.free(path_z);
        const rc = std.c.mkdir(path_z, 0o700);
        if (rc == 0) {
            // umask can only remove bits; make sure the owner can use it and nobody else can.
            if (std.c.chmod(path_z, 0o700) != 0) {
                _ = std.c.rmdir(path_z);
                return error.PrivateDirCreateFailed;
            }
            return path;
        }
        switch (std.c.errno(rc)) {
            .EXIST => {
                allocator.free(path);
                continue;
            },
            else => return error.PrivateDirCreateFailed,
        }
    }
    return error.PrivateDirCreateFailed;
}

fn copyStageIntoPrivateDir(allocator: std.mem.Allocator, project_dir: []const u8, private_stage: []const u8, failure: ?*RecordFailure) !void {
    const io = safe_fs.defaultIo();
    const src = try std.Io.Dir.path.join(allocator, &.{ project_dir, "stage.json" });
    defer allocator.free(src);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, src, allocator, .limited(MAX_STAGE_BYTES)) catch |err| {
        noteFailure(failure, "could not read '{s}': {s}", .{ src, @errorName(err) });
        return err;
    };
    defer allocator.free(bytes);
    try safe_fs.writeFileAtomicNoSymlink(private_stage, bytes);
}

/// Bounces the (initial) soundtrack and writes it as a private WAV of exactly
/// `total_frames * (48000 / fps)` stereo sample frames, trimmed or zero-padded to match the video.
fn writeExactLengthAudio(
    allocator: std.mem.Allocator,
    app: *studio_app.StudioApp,
    project_dir: []const u8,
    wav_path: []const u8,
    total_frames: u64,
    fps: u32,
) !void {
    var bounced = try audio_mixer.bounce(allocator, &app.session.current, project_dir, app.session.plane_aspect, null);
    defer bounced.deinit(allocator);
    const samples_per_frame: u64 = wav_mod.SAMPLE_RATE / fps;
    const want: usize = @intCast(total_frames * samples_per_frame);
    var buf = try wav_mod.StereoBuffer.initZero(allocator, want);
    defer buf.deinit(allocator);
    const n = @min(want, bounced.master.frames);
    @memcpy(buf.samples[0 .. n * 2], bounced.master.samples[0 .. n * 2]);
    try wav_mod.writeWavF32(allocator, wav_path, &buf);
}

// ---------------------------------------------------------------------------
// Encoder process (own process group, non-blocking stdin, interruptible waits)
// ---------------------------------------------------------------------------

const Encoder = struct {
    child: std.process.Child,
    pid: std.posix.pid_t,
    stdin_fd: std.posix.fd_t,
    stdin_open: bool = true,
    reaped: bool = false,
    status: u32 = 0,

    fn spawn(io: std.Io, argv: []const []const u8) !Encoder {
        // `.pgid = 0`: ffmpeg gets its own process group so a terminal Ctrl-C reaches only Dolly,
        // which then shuts ffmpeg down itself (and can kill the whole group).
        const child = try std.process.spawn(io, .{
            .argv = argv,
            .stdin = .pipe,
            .stdout = .ignore,
            .stderr = .inherit,
            .pgid = 0,
        });
        var enc = Encoder{
            .child = child,
            .pid = child.id.?,
            .stdin_fd = child.stdin.?.handle,
        };
        g_encoder_pid.store(enc.pid, .seq_cst);
        const fl = std.c.fcntl(enc.stdin_fd, std.c.F.GETFL, @as(c_int, 0));
        const nonblock_bit: c_int = @intCast(@as(u32, @bitCast(std.c.O{ .NONBLOCK = true })));
        if (fl < 0 or std.c.fcntl(enc.stdin_fd, std.c.F.SETFL, fl | nonblock_bit) < 0) {
            enc.abort(io);
            return error.EncoderSetupFailed;
        }
        return enc;
    }

    fn closeStdin(self: *Encoder, io: std.Io) void {
        if (!self.stdin_open) return;
        if (self.child.stdin) |f| f.close(io);
        self.child.stdin = null;
        self.stdin_open = false;
    }

    fn markReaped(self: *Encoder, status: c_int) void {
        self.reaped = true;
        self.status = @bitCast(status);
        self.child.id = null;
        g_encoder_pid.store(0, .seq_cst);
    }

    /// Non-blocking reap; true once the child has exited and been reaped.
    fn tryReap(self: *Encoder) bool {
        if (self.reaped) return true;
        var status: c_int = 0;
        const r = std.c.waitpid(self.pid, &status, std.c.W.NOHANG);
        if (r == self.pid) {
            self.markReaped(status);
            return true;
        }
        if (r < 0 and std.c.errno(r) == .CHILD) {
            self.markReaped(0);
            return true;
        }
        return false;
    }

    fn exitedOk(self: *const Encoder) bool {
        return self.reaped and std.c.W.IFEXITED(self.status) and std.c.W.EXITSTATUS(self.status) == 0;
    }

    fn exitCode(self: *const Encoder) i32 {
        if (std.c.W.IFEXITED(self.status)) return std.c.W.EXITSTATUS(self.status);
        return -1;
    }

    /// Writes all of `bytes`, polling with a bounded timeout so the interrupt flag is checked even
    /// while ffmpeg is not reading. EPIPE becomes `error.BrokenPipe`.
    fn writeAll(self: *Encoder, bytes: []const u8) !void {
        var off: usize = 0;
        var stall = safe_fs.Timer.start();
        while (off < bytes.len) {
            if (interrupted()) return error.Interrupted;
            const rc = std.c.write(self.stdin_fd, bytes[off..].ptr, bytes.len - off);
            if (rc > 0) {
                off += @intCast(rc);
                stall = safe_fs.Timer.start();
                continue;
            }
            const e = if (rc < 0) std.c.errno(rc) else std.c.E.AGAIN;
            switch (e) {
                .AGAIN => {
                    if (stall.readMs() > ENCODER_STALL_MS) return error.EncoderStalled;
                    var pfd = [1]std.c.pollfd{.{ .fd = self.stdin_fd, .events = std.posix.POLL.OUT, .revents = 0 }};
                    _ = std.c.poll(&pfd, 1, 100);
                },
                .INTR => {},
                .PIPE => return error.BrokenPipe,
                else => return error.EncoderWriteFailed,
            }
        }
    }

    /// Waits for exit; with `interruptible`, returns `error.Interrupted` as soon as the flag is set.
    fn wait(self: *Encoder, interruptible: bool) !void {
        while (!self.tryReap()) {
            if (interruptible and interrupted()) return error.Interrupted;
            sleepMs(10);
        }
    }

    /// Cancel path (idempotent): close stdin, SIGTERM the process group, bounded wait, SIGKILL, reap.
    fn abort(self: *Encoder, io: std.Io) void {
        self.closeStdin(io);
        // A short grace first: on EOF ffmpeg usually exits by itself, without an error line.
        var grace = safe_fs.Timer.start();
        while (grace.readMs() < ENCODER_EOF_GRACE_MS) {
            if (self.tryReap()) return;
            sleepMs(10);
        }
        _ = std.c.kill(-self.pid, .TERM);
        _ = std.c.kill(self.pid, .TERM);
        var t = safe_fs.Timer.start();
        while (t.readMs() < ENCODER_TERM_GRACE_MS) {
            if (self.tryReap()) return;
            sleepMs(10);
        }
        _ = std.c.kill(-self.pid, .KILL);
        _ = std.c.kill(self.pid, .KILL);
        while (true) {
            var status: c_int = 0;
            const r = std.c.waitpid(self.pid, &status, 0);
            if (r == self.pid) {
                self.markReaped(status);
                return;
            }
            if (r < 0 and std.c.errno(r) == .INTR) continue;
            self.markReaped(0);
            return;
        }
    }

    /// Writes encoder input, mapping EPIPE (ffmpeg exited early) to `error.FfmpegExitedEarly`
    /// after reaping, unless the recording was interrupted.
    fn feed(self: *Encoder, io: std.Io, bytes: []const u8, failure: ?*RecordFailure) !void {
        self.writeAll(bytes) catch |err| switch (err) {
            error.BrokenPipe => {
                if (interrupted()) return error.Interrupted;
                self.closeStdin(io);
                try self.wait(true);
                noteFailure(failure, "ffmpeg exited early (exit code {d}); see its error above", .{self.exitCode()});
                return error.FfmpegExitedEarly;
            },
            error.EncoderStalled => {
                noteFailure(failure, "ffmpeg stopped reading input for 120 s", .{});
                return err;
            },
            else => return err,
        };
    }
};

// ---------------------------------------------------------------------------
// MCP calls over the private live socket
// ---------------------------------------------------------------------------

const RawCall = union(enum) {
    /// The JSON-RPC response line (owned).
    response: []u8,
    /// `McpServer.handleJsonLine` itself failed (transport-level).
    worker_error: anyerror,
};

/// Closes the recorder's live socket server (listener and accepted clients) so a worker blocked
/// on a socket read sees EOF instead of waiting for its deadline.
fn shutdownLiveServer(live_host: *agent_bridge.LiveStudioHost) void {
    if (live_host.server) |*srv| {
        srv.deinit();
        live_host.server = null;
    }
}

fn runAttachedMcpCall(
    allocator: std.mem.Allocator,
    mcp: *mcp_server.McpServer,
    live_host: *agent_bridge.LiveStudioHost,
    rpc_id: u64,
    tool_name: []const u8,
    args_json: []const u8,
    timeout_ms: u32,
) !RawCall {
    var req_w: std.Io.Writer.Allocating = .init(allocator);
    defer req_w.deinit();
    try req_w.writer.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/call\",\"params\":{{\"name\":", .{rpc_id});
    try std.json.Stringify.encodeJsonString(tool_name, .{}, &req_w.writer);
    try req_w.writer.writeAll(",\"arguments\":");
    try req_w.writer.writeAll(args_json);
    try req_w.writer.writeAll("}}");
    const req_line = req_w.written();

    var done = std.atomic.Value(bool).init(false);
    var resp_w: std.Io.Writer.Allocating = .init(allocator);
    defer resp_w.deinit();
    var call_err: ?anyerror = null;

    const Worker = struct {
        fn run(
            srv: *mcp_server.McpServer,
            line: []const u8,
            out: *std.Io.Writer.Allocating,
            err_slot: *?anyerror,
            done_flag: *std.atomic.Value(bool),
        ) void {
            defer done_flag.store(true, .release);
            srv.handleJsonLine(line, &out.writer) catch |err| {
                err_slot.* = err;
            };
        }
    };

    const thr = try std.Thread.spawn(.{}, Worker.run, .{ mcp, req_line, &resp_w, &call_err, &done });
    var pump_timer = safe_fs.Timer.start();
    var stop: ?anyerror = null;
    while (!done.load(.acquire)) {
        if (interrupted()) {
            stop = error.Interrupted;
            break;
        }
        if (pump_timer.readMs() > @as(f64, @floatFromInt(timeout_ms))) {
            stop = error.McpCallTimeout;
            break;
        }
        _ = live_host.pollDrain(8.0);
        if (live_host.listenFd()) |lfd| {
            var pfd = [1]std.c.pollfd{.{ .fd = lfd, .events = std.posix.POLL.IN, .revents = 0 }};
            _ = std.c.poll(&pfd, 1, 1);
        }
    }
    if (stop) |e| {
        // Stop serving: the worker's socket read then ends with EOF (or its own deadline).
        shutdownLiveServer(live_host);
        thr.join();
        return e;
    }
    thr.join();
    // A signal can land on the worker thread and fail its socket read; report the interrupt
    // (exit 130/143), not a transport failure.
    if (interrupted()) return error.Interrupted;

    if (call_err) |err| return .{ .worker_error = err };
    return .{ .response = try resp_w.toOwnedSlice() };
}

/// Synthesized MCP result for tools a recording refuses (they would write outside `--out`/`--log`
/// or launch a second renderer on the recorder's GPU context).
fn recordModeRefusal(tool: []const u8, args_json: []const u8, allocator: std.mem.Allocator) !?[]const u8 {
    if (std.mem.eql(u8, tool, "render")) return "render";
    if (std.mem.eql(u8, tool, "verify_cues")) return "verify_cues";
    if (std.mem.eql(u8, tool, "kiln_export_frame")) return "kiln_export_frame";
    const png_key: ?[]const u8 = if (std.mem.eql(u8, tool, "snapshot"))
        "png_path"
    else if (std.mem.eql(u8, tool, "kiln_snapshot"))
        "png"
    else
        null;
    const key = png_key orelse return null;
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, args_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const v = parsed.value.object.get(key) orelse return null;
    if (v == .null) return null;
    return if (std.mem.eql(u8, tool, "snapshot")) "snapshot png_path" else "kiln_snapshot png";
}

fn synthesizeRefusal(allocator: std.mem.Allocator, rpc_id: u64, what: []const u8) ![]u8 {
    var text_w: std.Io.Writer.Allocating = .init(allocator);
    defer text_w.deinit();
    try text_w.writer.writeAll("{\"ok\":false,\"error\":\"action_refused\",\"reason\":\"recording\",\"hint\":");
    var hint_buf: [256]u8 = undefined;
    const hint = std.fmt.bufPrint(&hint_buf, "`dolly open --record` refuses {s}: a recording writes only --out and --log.", .{what}) catch "refused while recording";
    try std.json.Stringify.encodeJsonString(hint, .{}, &text_w.writer);
    try text_w.writer.writeByte('}');

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"content\":[{{\"type\":\"text\",\"text\":", .{rpc_id});
    try std.json.Stringify.encodeJsonString(text_w.written(), .{}, &out.writer);
    try out.writer.writeAll("}],\"isError\":true}}");
    return try out.toOwnedSlice();
}

const Verdict = struct {
    /// The call failed (JSON-RPC error, `isError`, or a top-level `"ok":false` payload).
    failed: bool,
    /// The failure is transport-level (malformed/missing response, unresponsive socket): it fails
    /// the recording even when `expect_error` is set.
    transport: bool,
    /// Unwrapped diagnostic text (owned).
    detail: []u8,
};

fn classifyMcpResponse(allocator: std.mem.Allocator, resp: []const u8, expected_id: u64) !Verdict {
    const trimmed = std.mem.trim(u8, resp, " \t\r\n");
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch {
        return .{ .failed = true, .transport = true, .detail = try allocator.dupe(u8, "malformed MCP response") };
    };
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |o| o,
        else => return .{ .failed = true, .transport = true, .detail = try allocator.dupe(u8, "malformed MCP response") },
    };
    const id_ok = if (root.get("id")) |idv| switch (idv) {
        .integer => |i| i >= 0 and @as(u64, @intCast(i)) == expected_id,
        else => false,
    } else false;
    if (!id_ok) return .{ .failed = true, .transport = true, .detail = try allocator.dupe(u8, "MCP response id does not match the request") };

    if (root.get("error")) |ev| {
        var msg: []const u8 = "JSON-RPC error";
        var code: i64 = 0;
        if (ev == .object) {
            if (ev.object.get("message")) |m| {
                if (m == .string) msg = m.string;
            }
            if (ev.object.get("code")) |c| {
                if (c == .integer) code = c.integer;
            }
        }
        return .{ .failed = true, .transport = false, .detail = try std.fmt.allocPrint(allocator, "JSON-RPC error {d}: {s}", .{ code, msg }) };
    }
    const result = root.get("result") orelse
        return .{ .failed = true, .transport = true, .detail = try allocator.dupe(u8, "MCP response has no result") };
    const robj = switch (result) {
        .object => |o| o,
        else => return .{ .failed = true, .transport = true, .detail = try allocator.dupe(u8, "MCP result is not an object") },
    };
    const is_error = if (robj.get("isError")) |v| (v == .bool and v.bool) else false;
    var text: []const u8 = "";
    if (robj.get("content")) |cv| {
        if (cv == .array and cv.array.items.len > 0 and cv.array.items[0] == .object) {
            if (cv.array.items[0].object.get("text")) |tv| {
                if (tv == .string) text = tv.string;
            }
        }
    }
    var payload_failed = false;
    var transport = false;
    if (std.json.parseFromSlice(std.json.Value, allocator, text, .{})) |inner| {
        defer inner.deinit();
        if (inner.value == .object) {
            if (inner.value.object.get("ok")) |okv| {
                if (okv == .bool and !okv.bool) payload_failed = true;
            }
            if (inner.value.object.get("error")) |errv| {
                if (errv == .string and (std.mem.eql(u8, errv.string, "studio_unresponsive") or
                    std.mem.eql(u8, errv.string, "NoLiveStudioSocket")))
                {
                    transport = true;
                }
            }
        }
    } else |_| {}
    const failed = is_error or payload_failed;
    return .{ .failed = failed, .transport = failed and transport, .detail = try allocator.dupe(u8, text) };
}

fn appendLogEntry(
    w: *std.Io.Writer,
    frame_idx: u64,
    t_sec: f64,
    tool: []const u8,
    expect_error: bool,
    ok: bool,
    err_name: ?[]const u8,
    response: ?[]const u8,
) !void {
    try w.print("{{\"frame\":{d},\"t_sec\":{d:.4},\"tool\":", .{ frame_idx, t_sec });
    try std.json.Stringify.encodeJsonString(tool, .{}, w);
    try w.print(",\"ok\":{}", .{ok});
    if (expect_error) try w.writeAll(",\"expect_error\":true");
    if (err_name) |e| {
        try w.writeAll(",\"error\":");
        try std.json.Stringify.encodeJsonString(e, .{}, w);
    }
    try w.writeAll(",\"response\":");
    if (response) |r| {
        try std.json.Stringify.encodeJsonString(std.mem.trimEnd(u8, r, "\r\n"), .{}, w);
    } else {
        try w.writeAll("null");
    }
    try w.writeAll("}\n");
}

// ---------------------------------------------------------------------------
// Human input against the live semantic tree
// ---------------------------------------------------------------------------

const InputCtx = struct {
    app: *studio_app.StudioApp,
    layout: *clay_mod.LayoutContext,
    sem: *semantics_mod.SemanticTree,
    renderer: *kiln.gfx.renderer.Renderer,
    router: *studio_app.StudioInputRouter,
    failure: ?*RecordFailure,

    fn relayout(self: *InputCtx) void {
        self.layout.beginLayout();
        self.sem.reset();
        studio_app.StudioApp.layoutCb(self.app, self.layout, self.sem);
        _ = self.layout.endLayout();
        self.sem.resolve(self.layout);
    }

    fn dispatch(self: *InputCtx, ev: host_types.Event) void {
        self.router.dispatch(self.app, self.layout, self.sem, self.renderer, ev);
    }

    /// Resolves `tid` against the current UI: it must exist, be unambiguous, visible, unoccluded
    /// and enabled. Reported before anything is dispatched.
    fn resolveTarget(self: *InputCtx, ev: *const ScheduledEvent, frame_idx: u64, tid: []const u8) !*const semantics_mod.ResolvedNode {
        switch (self.sem.resolveTarget(tid)) {
            .found => |node| {
                if (!node.visible or node.occluded or node.disabled or node.visible_bounds.w <= 0.0 or node.visible_bounds.h <= 0.0) {
                    const why: []const u8 = if (node.disabled) "disabled" else if (node.occluded) "covered by a dialog" else "not visible";
                    noteFailure(self.failure, "frame {d}: events[{d}] ({s}) target '{s}' is {s}", .{ frame_idx, ev.index, @tagName(ev.kind), tid, why });
                    return error.TargetNotUsable;
                }
                return node;
            },
            .not_found => {
                noteFailure(self.failure, "frame {d}: events[{d}] ({s}) target '{s}' was not found in the Studio UI", .{ frame_idx, ev.index, @tagName(ev.kind), tid });
                return error.UnknownTarget;
            },
            .ambiguous => {
                noteFailure(self.failure, "frame {d}: events[{d}] ({s}) target '{s}' matches more than one control", .{ frame_idx, ev.index, @tagName(ev.kind), tid });
                return error.AmbiguousTarget;
            },
        }
    }
};

fn pointIn(node: *const semantics_mod.ResolvedNode, uv: [2]f32) [2]f32 {
    const r = node.visible_bounds;
    return .{ r.x + r.w * uv[0], r.y + r.h * uv[1] };
}

const CENTER_UV: [2]f32 = .{ 0.5, 0.5 };

/// Dispatches the part of `ev` that falls on `frame_idx`. `dispatched` tracks whether an earlier
/// event already ran this frame (named targets then re-resolve against a fresh layout).
fn dispatchHumanAt(s: *InputCtx, ev: *ScheduledEvent, frame_idx: u64, dispatched: *bool, human_events: *u64) !void {
    switch (ev.kind) {
        .mcp => return,
        .human_drag, .human_move => {
            if (frame_idx == ev.start_frame) {
                var p0: [2]f32 = .{ s.router.last_mouse_x, s.router.last_mouse_y };
                var p1: [2]f32 = undefined;
                // Targets and raw `pos` both see the UI after earlier events on this frame.
                if (dispatched.*) s.relayout();
                if (ev.target) |tid| {
                    const node = try s.resolveTarget(ev, frame_idx, tid);
                    if (ev.kind == .human_drag) {
                        p0 = pointIn(node, ev.from orelse CENTER_UV);
                        p1 = pointIn(node, ev.to orelse CENTER_UV);
                    } else {
                        p1 = pointIn(node, ev.uv orelse CENTER_UV);
                    }
                } else if (ev.kind == .human_drag) {
                    p0 = ev.from.?;
                    p1 = ev.to.?;
                } else {
                    p1 = ev.pos.?;
                }
                dispatched.* = true;
                human_events.* += 1;
                if (ev.kind == .human_drag) {
                    ev.resolved_from = p0;
                    ev.resolved_to = p1;
                    ev.last_pos = p0;
                    ev.active = true;
                    s.dispatch(.{ .pointer_move = .{ .x = p0[0], .y = p0[1], .dx = 0, .dy = 0, .source = .user } });
                    s.dispatch(.{ .pointer_down = .{ .x = p0[0], .y = p0[1], .button = .left, .mods = ev.mods, .source = .user } });
                } else if (ev.end_frame == ev.start_frame) {
                    s.dispatch(.{ .pointer_move = .{ .x = p1[0], .y = p1[1], .dx = p1[0] - p0[0], .dy = p1[1] - p0[1], .source = .user } });
                } else {
                    ev.resolved_from = p0;
                    ev.resolved_to = p1;
                    ev.last_pos = p0;
                    ev.active = true;
                }
            } else if (ev.active and frame_idx <= ev.end_frame) {
                const span = @max(@as(u64, 1), ev.end_frame - ev.start_frame);
                const frac: f32 = @floatCast(@as(f64, @floatFromInt(frame_idx - ev.start_frame)) / @as(f64, @floatFromInt(span)));
                const nx = ev.resolved_from[0] + (ev.resolved_to[0] - ev.resolved_from[0]) * frac;
                const ny = ev.resolved_from[1] + (ev.resolved_to[1] - ev.resolved_from[1]) * frac;
                const dx = nx - ev.last_pos[0];
                const dy = ny - ev.last_pos[1];
                ev.last_pos = .{ nx, ny };
                dispatched.* = true;
                s.dispatch(.{ .pointer_move = .{ .x = nx, .y = ny, .dx = dx, .dy = dy, .source = .user } });
                if (frame_idx == ev.end_frame) {
                    if (ev.kind == .human_drag) {
                        s.dispatch(.{ .pointer_up = .{ .x = nx, .y = ny, .button = .left, .mods = ev.mods, .source = .user } });
                    }
                    ev.active = false;
                }
            }
        },
        .human_click => {
            if (frame_idx != ev.start_frame) return;
            var pt: [2]f32 = undefined;
            if (dispatched.*) s.relayout();
            if (ev.target) |tid| {
                if (s.app.scrollInspectorTargetIntoView(s.sem, tid)) s.relayout();
                pt = pointIn(try s.resolveTarget(ev, frame_idx, tid), ev.uv orelse CENTER_UV);
            } else {
                pt = ev.pos.?;
            }
            s.dispatch(.{ .pointer_move = .{ .x = pt[0], .y = pt[1], .dx = 0, .dy = 0, .source = .user } });
            s.dispatch(.{ .pointer_down = .{ .x = pt[0], .y = pt[1], .button = .left, .mods = ev.mods, .source = .user } });
            s.dispatch(.{ .pointer_up = .{ .x = pt[0], .y = pt[1], .button = .left, .mods = ev.mods, .source = .user } });
            dispatched.* = true;
            human_events.* += 1;
        },
        .human_wheel => {
            if (frame_idx != ev.start_frame) return;
            var pt: [2]f32 = undefined;
            if (dispatched.*) s.relayout();
            if (ev.target) |tid| {
                pt = pointIn(try s.resolveTarget(ev, frame_idx, tid), ev.uv orelse CENTER_UV);
            } else {
                pt = ev.pos.?;
            }
            s.dispatch(.{ .wheel = .{ .x = pt[0], .y = pt[1], .dx = ev.dx, .dy = ev.dy, .mods = ev.mods, .source = .user } });
            dispatched.* = true;
            human_events.* += 1;
        },
        .human_key => {
            if (frame_idx != ev.start_frame) return;
            const chord = host_types.KeyShortcut.parse(ev.key.?);
            const mods = host_types.Modifiers{
                .shift = chord.mods.shift or ev.mods.shift,
                .ctrl = chord.mods.ctrl or ev.mods.ctrl,
                .alt = chord.mods.alt or ev.mods.alt,
                .super = chord.mods.super or ev.mods.super,
            };
            s.dispatch(.{ .key_down = .{ .key = chord.key, .repeat = false, .mods = mods, .source = .user } });
            s.dispatch(.{ .key_up = .{ .key = chord.key, .mods = mods, .source = .user } });
            dispatched.* = true;
            human_events.* += 1;
        },
        .human_text => {
            if (frame_idx != ev.start_frame) return;
            s.dispatch(.{ .text_input = .{ .text = ev.text.?, .source = .user } });
            dispatched.* = true;
            human_events.* += 1;
        },
    }
}

fn initStudioReadbackRing(
    allocator: std.mem.Allocator,
    codec: render_4k.VideoCodec,
    width: u32,
    height: u32,
) !struct { ring: kiln.headless.readback.ReadbackRing, readback_path: render_4k.ReadbackPath } {
    if (codec == .h264 and (width & 3) == 0 and (height & 1) == 0) {
        if (kiln.headless.readback.ReadbackRing.init(allocator, @intCast(width), @intCast(height), .nv12)) |ring_val| {
            var ring = ring_val;
            ring.setFlipY(true);
            if (ring.enableGpuQuantPack()) {
                return .{ .ring = ring, .readback_path = .nv12_gpu };
            }
            ring.deinit();
        } else |_| {}
    } else if (codec == .hevc10 and (width & 1) == 0 and (height & 1) == 0) {
        if (kiln.headless.readback.ReadbackRing.init(allocator, @intCast(width), @intCast(height), .p010)) |ring_val| {
            var ring = ring_val;
            ring.setFlipY(true);
            if (ring.enableGpuQuantPack()) {
                return .{ .ring = ring, .readback_path = .p010_gpu };
            }
            ring.deinit();
        } else |_| {}
    }
    var fallback = try kiln.headless.readback.ReadbackRing.init(allocator, @intCast(width), @intCast(height), .rgba8);
    fallback.setFlipY(false);
    return .{ .ring = fallback, .readback_path = .rgba8_cpu };
}

/// Writes a failed run's partial log to its `.failed` sibling and records where it went.
fn writeFailedLog(failure: ?*RecordFailure, path: []const u8, bytes: []const u8) void {
    safe_fs.writeFileAtomicNoSymlink(path, bytes) catch return;
    if (failure) |f| f.setPartialLog(path);
}

fn ensureParentDir(path: []const u8) !void {
    if (std.Io.Dir.path.dirname(path)) |parent| {
        if (parent.len > 0) try safe_fs.ensureDirPath(parent);
    }
}

fn prepareOutputPath(failure: ?*RecordFailure, flag: []const u8, path: []const u8) !void {
    safe_fs.rejectSymlinkPath(path) catch |err| {
        noteFailure(failure, "{s} '{s}': {s}", .{ flag, path, @errorName(err) });
        return err;
    };
    ensureParentDir(path) catch |err| {
        noteFailure(failure, "could not create the folder for {s} '{s}': {s}", .{ flag, path, @errorName(err) });
        return err;
    };
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

pub fn run(allocator: std.mem.Allocator, opts: RecordOptions) !RecordSummary {
    const io = safe_fs.defaultIo();
    var total_timer = safe_fs.Timer.start();

    if (opts.codec == .png_seq) {
        noteFailure(opts.failure, "png-seq can't be recorded; use h264, hevc10 or prores4444", .{});
        return error.UnsupportedCodecForRecord;
    }

    // 1. Validate everything that needs no GPU before creating any file.
    var script = try parseScriptFile(allocator, opts.script_path, opts.fps, opts.failure);
    defer script.deinit(allocator);

    const width = opts.width orelse script.width;
    const height = opts.height orelse script.height;
    const dpr = opts.dpr orelse script.dpr;
    const fps = script.fps;
    const use_audio = opts.audio orelse script.audio;
    if (width < 320 or width > 7680 or height < 240 or height > 4320) {
        noteFailure(opts.failure, "size {d}x{d} is outside 320x240..7680x4320", .{ width, height });
        return error.InvalidResolution;
    }
    if (!std.math.isFinite(dpr) or dpr < 0.5 or dpr > 4.0) {
        noteFailure(opts.failure, "--dpr must be between 0.5 and 4", .{});
        return error.InvalidDpr;
    }

    try checkOutputAliases(allocator, &opts);

    // 2. One recording per process: the interrupt flag and encoder pid are process-global.
    if (g_recording_active.cmpxchgStrong(false, true, .seq_cst, .seq_cst) != null) {
        noteFailure(opts.failure, "another recording is already running in this process", .{});
        return error.RecorderBusy;
    }
    defer g_recording_active.store(false, .seq_cst);

    // Restored last, after the encoder is reaped and every temp file is gone.
    var signals = SignalGuard.install();
    defer signals.restore();

    // 3. Private 0700 working dir: stage copy, socket, temp WAV. Deleted on every exit path.
    const priv_dir = createPrivateDir(allocator, opts.tmp_root orelse "/tmp") catch |err| {
        noteFailure(opts.failure, "could not create a private temp directory: {s}", .{@errorName(err)});
        return err;
    };
    defer {
        std.Io.Dir.cwd().deleteTree(io, priv_dir) catch {};
        allocator.free(priv_dir);
    }
    registerCleanup(.priv_dir, priv_dir);
    const priv_stage = try std.Io.Dir.path.join(allocator, &.{ priv_dir, "stage.json" });
    defer allocator.free(priv_stage);
    registerCleanup(.priv_stage, priv_stage);
    try copyStageIntoPrivateDir(allocator, opts.project_dir, priv_stage, opts.failure);

    const app = studio_app.StudioApp.initWithStagePath(allocator, opts.project_dir, priv_stage) catch |err| {
        noteFailure(opts.failure, "could not open the project: {s}", .{@errorName(err)});
        return err;
    };
    defer app.deinit();
    app.recording = true;
    app.deterministic_headless = true;
    app.live_mix.async_enabled = false;

    const fps_f: f64 = @floatFromInt(fps);
    const total_frames = computeTotalFrames(&script, fps, app.session.current.meta.duration_sec);
    try validateSchedule(&script, total_frames, fps, opts.failure);

    // 4. Optional soundtrack: the INITIAL stage's mix, bounced before the script runs.
    var audio_wav: ?[]u8 = null;
    defer if (audio_wav) |p| allocator.free(p);
    if (use_audio and app.session.current.audio != null) {
        audio_wav = try std.Io.Dir.path.join(allocator, &.{ priv_dir, "soundtrack.wav" });
        registerCleanup(.priv_wav, audio_wav.?);
        try writeExactLengthAudio(allocator, app, opts.project_dir, audio_wav.?, total_frames, fps);
    }
    if (interrupted()) return error.Interrupted;

    // 5. Output locations (the only places a recording writes). Missing parent directories are
    //    created here and left in place if the run later fails.
    try prepareOutputPath(opts.failure, "--out", opts.out_path);
    if (opts.log_path) |lp| try prepareOutputPath(opts.failure, "--log", lp);

    const fb_w: i32 = @intCast(width);
    const fb_h: i32 = @intCast(height);
    const logical_w: f32 = @as(f32, @floatFromInt(fb_w)) / dpr;
    const logical_h: f32 = @as(f32, @floatFromInt(fb_h)) / dpr;

    gl_mod.preferSyncSoftwareJit();
    var egl = try kiln.headless.egl.EglHeadless.init(.{
        .width = fb_w,
        .height = fb_h,
        .format = .rgba8,
    });
    defer egl.deinit();
    defer app.passes.releaseGl(true);

    const renderer = try kiln.gfx.renderer.Renderer.init(allocator, .{
        .fb_width = fb_w,
        .fb_height = fb_h,
        .logical_width = logical_w,
        .logical_height = logical_h,
    }, STUDIO_ATLAS);
    defer renderer.deinit();
    renderer.setMainFbo(egl.fbo);

    const layout = try clay_mod.LayoutContext.init(
        allocator,
        .{ .width = logical_w, .height = logical_h, .max_elements = 4096 },
        kiln.text.atlas.TextAtlas.measureCallback,
        renderer.text_atlas,
    );
    defer layout.deinit();

    var sem = semantics_mod.SemanticTree.init(allocator);
    defer sem.deinit();

    // The live socket lives inside the private dir, so it never collides with an open Studio.
    const live_host = try agent_bridge.LiveStudioHost.init(allocator, app, layout, .{
        .dir_override = priv_dir,
        .resilient = false,
        .write_timeout_ms = 2000,
        .renderer = renderer,
        .fb_w = fb_w,
        .fb_h = fb_h,
        .logical_w = logical_w,
        .logical_h = logical_h,
        .dpr = dpr,
        .clear_color = studio_app.CLEAR_COLOR,
    });
    defer live_host.deinit();
    defer live_host.releaseGl(true);
    if (live_host.server) |srv| registerCleanup(.priv_socket, srv.socket_path);

    var mcp = try mcp_server.McpServer.initWithOptions(allocator, opts.project_dir, .{
        .attach_mode = .attach,
        .socket_dir_override = priv_dir,
        .socket_timeout_ms = 5000,
        .stage_path = priv_stage,
    });
    defer mcp.deinit();

    var ring_setup = try initStudioReadbackRing(allocator, opts.codec, width, height);
    defer ring_setup.ring.deinit();
    const readback_path = ring_setup.readback_path;

    // Atomic output sibling path so interrupted recordings never corrupt an existing output file.
    const ext: []const u8 = if (opts.codec == .prores4444) "mov" else "mp4";
    const tmp_out = try std.fmt.allocPrint(allocator, "{s}.recording-{s}.{s}", .{ opts.out_path, safe_fs.randomHex16(), ext });
    defer allocator.free(tmp_out);
    safe_fs.rejectSymlinkPath(tmp_out) catch |err| {
        noteFailure(opts.failure, "temp film '{s}': {s}", .{ tmp_out, @errorName(err) });
        return err;
    };
    registerCleanup(.temp_film, tmp_out);
    var published = false;
    defer if (!published) std.Io.Dir.cwd().deleteFile(io, tmp_out) catch {};

    const size_str = try std.fmt.allocPrint(allocator, "{d}x{d}", .{ width, height });
    defer allocator.free(size_str);
    const fps_str = try std.fmt.allocPrint(allocator, "{d}", .{fps});
    defer allocator.free(fps_str);
    const pad_even = (opts.codec == .h264 or opts.codec == .hevc10) and ((width & 1) != 0 or (height & 1) != 0);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try render_4k.appendFfmpegArgs(allocator, &argv, .{
        .readback_path = readback_path,
        .codec = opts.codec,
        .transparent = false,
        .size_str = size_str,
        .fps_str = fps_str,
        .audio_master_wav = audio_wav,
        .out_path = tmp_out,
        .pad_even = pad_even,
    });
    if (opts.ffmpeg_path) |p| argv.items[0] = p;

    var enc = Encoder.spawn(io, argv.items) catch |err| {
        noteFailure(opts.failure, "could not start {s}: {s}", .{ argv.items[0], @errorName(err) });
        return err;
    };
    defer enc.abort(io);

    var log_buf: std.Io.Writer.Allocating = .init(allocator);
    defer log_buf.deinit();
    var log_written = false;
    // On any failure from here on (including Ctrl-C), the calls made so far go to the log's
    // `.failed` sibling. `--log` itself is only replaced next to a published film.
    const failed_log: ?[]u8 = if (opts.log_path) |lp| try failedLogPath(allocator, lp) else null;
    defer if (failed_log) |fl| allocator.free(fl);
    errdefer if (failed_log) |fl| {
        if (!log_written) writeFailedLog(opts.failure, fl, log_buf.written());
    };

    var input_router = studio_app.StudioInputRouter{};
    var input_ctx = InputCtx{
        .app = app,
        .layout = layout,
        .sem = &sem,
        .renderer = renderer,
        .router = &input_router,
        .failure = opts.failure,
    };
    const dt: f32 = @floatCast(1.0 / fps_f);
    var mcp_calls: u64 = 0;
    var human_events: u64 = 0;
    var rpc_id: u64 = 1;

    // Initial layout/render pass so frame 0 events have a valid SemanticTree.
    {
        layout.beginLayout();
        sem.reset();
        studio_app.StudioApp.layoutCb(app, layout, &sem);
        const cmds = layout.endLayout();
        sem.resolve(layout);
        renderer.setMainFbo(egl.fbo);
        kiln.gfx.gl.c.glBindFramebuffer(kiln.gfx.gl.c.GL_FRAMEBUFFER, egl.fbo);
        renderer.render(cmds, .{
            .logical_w = logical_w,
            .logical_h = logical_h,
            .fb_w = fb_w,
            .fb_h = fb_h,
            .dpr = dpr,
            .clear_color = studio_app.CLEAR_COLOR,
            .time_secs = 0.0,
            .dt_secs = 0.0,
            .frame_index = 0,
            .headless = true,
            .semantics = &sem,
        });
    }

    var frame_idx: u64 = 0;
    while (frame_idx < total_frames) : (frame_idx += 1) {
        if (interrupted()) return error.Interrupted;
        const t_sec: f64 = @as(f64, @floatFromInt(frame_idx)) / fps_f;
        app.clock_sec = t_sec;
        live_host.syncFrame(fb_w, fb_h, logical_w, logical_h, dpr, t_sec, frame_idx);

        // 1. Scripted events at `frame_idx`, strictly in script order: human gestures through the
        //    shared input router, MCP calls over the private live Unix socket. A same-frame MCP
        //    edit listed before a click lands before that click (and vice versa).
        var dispatched = false;
        for (script.events.items) |*ev| {
            if (ev.kind != .mcp) {
                try dispatchHumanAt(&input_ctx, ev, frame_idx, &dispatched, &human_events);
                continue;
            }
            if (frame_idx != ev.start_frame) continue;
            // An MCP call can change the UI, so later same-frame human targets must re-resolve.
            defer dispatched = true;
            if (interrupted()) return error.Interrupted;
            const tool = ev.tool.?;
            const this_id = rpc_id;
            rpc_id += 1;
            mcp_calls += 1;

            var raw: RawCall = undefined;
            if (try recordModeRefusal(tool, ev.args_json.?, allocator)) |what| {
                raw = .{ .response = try synthesizeRefusal(allocator, this_id, what) };
            } else {
                raw = runAttachedMcpCall(allocator, &mcp, live_host, this_id, tool, ev.args_json.?, opts.mcp_call_timeout_ms) catch |err| {
                    if (opts.log_path != null) {
                        appendLogEntry(&log_buf.writer, frame_idx, t_sec, tool, ev.expect_error, false, @errorName(err), null) catch {};
                    }
                    switch (err) {
                        error.McpCallTimeout => noteFailure(opts.failure, "frame {d}: events[{d}] MCP '{s}' did not finish within {d} ms", .{ frame_idx, ev.index, tool, opts.mcp_call_timeout_ms }),
                        error.Interrupted => {},
                        else => noteFailure(opts.failure, "frame {d}: events[{d}] MCP '{s}' failed: {s}", .{ frame_idx, ev.index, tool, @errorName(err) }),
                    }
                    return err;
                };
            }
            switch (raw) {
                .worker_error => |werr| {
                    if (opts.log_path != null) {
                        appendLogEntry(&log_buf.writer, frame_idx, t_sec, tool, ev.expect_error, false, @errorName(werr), null) catch {};
                    }
                    noteFailure(opts.failure, "frame {d}: events[{d}] MCP '{s}' failed in transport: {s}", .{ frame_idx, ev.index, tool, @errorName(werr) });
                    return error.McpTransportFailed;
                },
                .response => |resp| {
                    defer allocator.free(resp);
                    const verdict = try classifyMcpResponse(allocator, resp, this_id);
                    defer allocator.free(verdict.detail);
                    if (opts.log_path != null) {
                        try appendLogEntry(&log_buf.writer, frame_idx, t_sec, tool, ev.expect_error, !verdict.failed, null, resp);
                    }
                    if (verdict.transport) {
                        noteFailure(opts.failure, "frame {d}: events[{d}] MCP '{s}' failed in transport: {s}", .{ frame_idx, ev.index, tool, verdict.detail });
                        return error.McpTransportFailed;
                    }
                    if (verdict.failed and !ev.expect_error) {
                        noteFailure(opts.failure, "frame {d}: events[{d}] MCP '{s}' returned an error: {s}", .{ frame_idx, ev.index, tool, verdict.detail });
                        return error.McpCallFailed;
                    }
                    if (!verdict.failed and ev.expect_error) {
                        noteFailure(opts.failure, "frame {d}: events[{d}] MCP '{s}' succeeded but the script expected an error (expect_error)", .{ frame_idx, ev.index, tool });
                        return error.McpUnexpectedSuccess;
                    }
                },
            }
        }

        // 2. Step Studio simulation, layout, and GPU render into `egl.fbo`.
        _ = studio_app.StudioApp.updateCb(app, dt, t_sec, frame_idx);
        const thumbs_fp = app.passes.thumb_sources_hash;
        const cur_fp = @import("passes.zig").StudioPasses.thumbFingerprint(app.session.current.primaryStates(), app.session.sources_hash);
        if (thumbs_fp != cur_fp) {
            app.passes.syncThumbnails(&renderer.textures, app.session.project_dir, app.session.current.primaryStates(), app.session.sources_hash);
        }

        layout.beginLayout();
        sem.reset();
        studio_app.StudioApp.layoutCb(app, layout, &sem);
        const cmds = layout.endLayout();
        sem.resolve(layout);

        renderer.setMainFbo(egl.fbo);
        kiln.gfx.gl.c.glBindFramebuffer(kiln.gfx.gl.c.GL_FRAMEBUFFER, egl.fbo);
        renderer.render(cmds, .{
            .logical_w = logical_w,
            .logical_h = logical_h,
            .fb_w = fb_w,
            .fb_h = fb_h,
            .dpr = dpr,
            .clear_color = studio_app.CLEAR_COLOR,
            .time_secs = t_sec,
            .dt_secs = dt,
            .frame_index = frame_idx,
            .headless = true,
            .semantics = &sem,
        });

        // 3. Async GPU readback straight into `ffmpeg` stdin.
        switch (readback_path) {
            .nv12_gpu, .p010_gpu, .rgba16_gpu => {
                if (try ring_setup.ring.pushTextureAndMap(egl.color_tex)) |mapped| {
                    defer mapped.release();
                    try enc.feed(io, mapped.bytes, opts.failure);
                }
            },
            .rgba16_cpu, .rgba8_cpu, .still_png, .png_seq => {
                if (try ring_setup.ring.pushAndPop(egl.fbo)) |ready_bytes| {
                    try enc.feed(io, ready_bytes, opts.failure);
                }
            },
        }
    }

    if (interrupted()) return error.Interrupted;
    if (try ring_setup.ring.flushLast()) |last_bytes| {
        try enc.feed(io, last_bytes, opts.failure);
    }
    if (interrupted()) return error.Interrupted;
    enc.closeStdin(io);
    try enc.wait(true);
    if (!enc.exitedOk()) {
        noteFailure(opts.failure, "ffmpeg failed (exit code {d}); see its error above", .{enc.exitCode()});
        return error.FfmpegRecordFailed;
    }

    // Last chance to stop: past this point the log and film are published together.
    if (interrupted()) return error.Interrupted;
    safe_fs.rejectSymlinkPath(opts.out_path) catch |err| {
        noteFailure(opts.failure, "--out '{s}': {s}", .{ opts.out_path, @errorName(err) });
        return err;
    };
    // Publication order: the log first, then the film, so a published film always has its log.
    if (opts.log_path) |lp| {
        safe_fs.writeFileAtomicNoSymlink(lp, log_buf.written()) catch |err| {
            noteFailure(opts.failure, "could not write --log '{s}': {s}", .{ lp, @errorName(err) });
            return err;
        };
        log_written = true;
    }
    std.Io.Dir.cwd().rename(tmp_out, std.Io.Dir.cwd(), opts.out_path, io) catch |err| {
        noteFailure(opts.failure, "could not publish '{s}': {s}", .{ opts.out_path, @errorName(err) });
        return err;
    };
    published = true;

    return .{
        .width = width,
        .height = height,
        .fps = fps,
        .frames_recorded = total_frames,
        .mcp_calls = mcp_calls,
        .human_events = human_events,
        .elapsed_ms = total_timer.readMs(),
        .readback_path = readback_path,
    };
}

const RECORD_ONLY_FLAGS = [_][]const u8{ "--out", "--log", "--size", "--dpr", "--fps", "--codec", "--audio", "--no-audio" };
const OPEN_VALUE_FLAGS = [_][]const u8{ "--verify-studio", "--record", "--out", "--log", "--size", "--dpr", "--fps", "--codec" };

/// For the flags after `dolly open <dir>`: the first record-only flag (`--out --log --size --dpr
/// --fps --codec --audio --no-audio`, even an explicit `--codec h264`) when `--record` is absent.
/// Flag values are skipped the same way `dolly open` consumes them.
pub fn strayRecordOnlyFlag(flags: []const []const u8) ?[]const u8 {
    var has_record = false;
    var first: ?[]const u8 = null;
    var i: usize = 0;
    while (i < flags.len) : (i += 1) {
        const a = flags[i];
        if (std.mem.eql(u8, a, "--record")) has_record = true;
        if (first == null) {
            for (RECORD_ONLY_FLAGS) |f| {
                if (std.mem.eql(u8, a, f)) first = f;
            }
        }
        if (containsKey(&OPEN_VALUE_FLAGS, a) and i + 1 < flags.len) i += 1;
    }
    return if (has_record) null else first;
}

// Exposed for unit tests (pure parsing/validation; no GPU, files or processes).
pub const testing = struct {
    pub fn parseScript(allocator: std.mem.Allocator, raw: []const u8, fps_override: ?u32, failure: ?*RecordFailure) !void {
        var s = try parseScriptSlice(allocator, raw, fps_override, failure);
        defer s.deinit(allocator);
    }

    /// Parses and validates the schedule against a stage of `stage_duration_sec`; returns total frames.
    pub fn scheduleFrames(allocator: std.mem.Allocator, raw: []const u8, stage_duration_sec: f64, failure: ?*RecordFailure) !u64 {
        var s = try parseScriptSlice(allocator, raw, null, failure);
        defer s.deinit(allocator);
        const total = computeTotalFrames(&s, s.fps, stage_duration_sec);
        try validateSchedule(&s, total, s.fps, failure);
        return total;
    }

    pub fn classify(allocator: std.mem.Allocator, resp: []const u8, expected_id: u64) !struct { failed: bool, transport: bool } {
        const v = try classifyMcpResponse(allocator, resp, expected_id);
        allocator.free(v.detail);
        return .{ .failed = v.failed, .transport = v.transport };
    }
};
