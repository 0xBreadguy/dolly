//! Headless scripted Studio recorder (`dolly open <dir> --record <script.json> --out <film.mp4>`).
//!
//! Runs the real `StudioApp` + `LiveStudioHost` offscreen on an EGL/CGL GPU context under a
//! deterministic virtual clock, attaches a real `McpServer` over the live Unix socket for `"mcp"`
//! script events, injects scripted human input (`human_click`, `human_move`, `human_drag`,
//! `human_key`, `human_text`, `human_wheel`) through the exact same `StudioInputRouter` as
//! interactive `dolly open`, and streams GPU readback frames straight into `ffmpeg`.
const std = @import("std");
const kiln = @import("kiln");
const clay_mod = kiln.layout.clay;
const semantics_mod = kiln.layout.semantics;
const host_types = kiln.host.types;

const safe_fs = @import("../project/safe_fs.zig");
const stage_mod = @import("../project/stage.zig");
const gl_mod = @import("../renderer/gl.zig");
const render_4k = @import("../export/render_4k.zig");
const audio_mixer = @import("../audio/mixer.zig");
const studio_app = @import("app.zig");
const agent_bridge = @import("../agent/bridge.zig");
const domain = @import("../agent/domain.zig");
const mcp_server = @import("../mcp/server.zig");

const STUDIO_ATLAS = @embedFile("studio_atlas");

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
    /// By default recording restores `stage.json` afterward so repeated runs are non-destructive.
    keep_stage_edits: bool = false,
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

const EventKind = enum {
    mcp,
    human_click,
    human_move,
    human_drag,
    human_key,
    human_text,
    human_wheel,
};

const ScheduledEvent = struct {
    kind: EventKind,
    start_frame: u64,
    end_frame: u64,
    // MCP fields
    tool: ?[]u8 = null,
    args_json: ?[]u8 = null,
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

fn parseModsArray(obj: std.json.ObjectMap) host_types.Modifiers {
    var mods: host_types.Modifiers = .{};
    const mv = obj.get("mods") orelse return mods;
    const arr = switch (mv) {
        .array => |a| a,
        else => return mods,
    };
    for (arr.items) |item| {
        const s = switch (item) {
            .string => |str| str,
            else => continue,
        };
        if (std.ascii.eqlIgnoreCase(s, "ctrl") or std.ascii.eqlIgnoreCase(s, "control")) mods.ctrl = true;
        if (std.ascii.eqlIgnoreCase(s, "shift")) mods.shift = true;
        if (std.ascii.eqlIgnoreCase(s, "alt") or std.ascii.eqlIgnoreCase(s, "option")) mods.alt = true;
        if (std.ascii.eqlIgnoreCase(s, "super") or std.ascii.eqlIgnoreCase(s, "cmd") or std.ascii.eqlIgnoreCase(s, "meta")) mods.super = true;
    }
    return mods;
}

fn parseScriptFile(allocator: std.mem.Allocator, script_path: []const u8, fps_override: ?u32) !ParsedScript {
    const io = safe_fs.defaultIo();
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, script_path, allocator, .limited(4 * 1024 * 1024));
    defer allocator.free(raw);

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, raw, .{});
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |o| o,
        else => return error.InvalidRecordScript,
    };

    var script = ParsedScript{};
    errdefer script.deinit(allocator);

    if (domain.getInt(root, "width")) |w| {
        if (w < 320 or w > 7680) return error.InvalidResolution;
        script.width = @intCast(w);
    }
    if (domain.getInt(root, "height")) |h| {
        if (h < 240 or h > 4320) return error.InvalidResolution;
        script.height = @intCast(h);
    }
    if (domain.getFloat(root, "dpr")) |d| {
        if (!std.math.isFinite(d) or d < 0.5 or d > 4.0) return error.InvalidDpr;
        script.dpr = @floatCast(d);
    }
    if (domain.getInt(root, "fps")) |f| {
        if (f != 24 and f != 30 and f != 60) return error.InvalidFps;
        script.fps = @intCast(f);
    }
    if (fps_override) |f| {
        if (f != 24 and f != 30 and f != 60) return error.InvalidFps;
        script.fps = f;
    }
    if (domain.getFloat(root, "duration_sec")) |d| {
        if (!std.math.isFinite(d) or d <= 0.0 or d > 600.0) return error.InvalidDuration;
        script.duration_sec = d;
    }
    if (domain.getBool(root, "audio")) |a| {
        script.audio = a;
    }

    const fps_f: f64 = @floatFromInt(script.fps);
    if (root.get("events")) |evs_val| {
        const arr = switch (evs_val) {
            .array => |a| a,
            else => return error.InvalidRecordScript,
        };
        for (arr.items) |item| {
            const obj = switch (item) {
                .object => |o| o,
                else => return error.InvalidRecordScript,
            };
            const type_str = domain.getStr(obj, "type") orelse return error.MissingEventType;
            const kind = std.meta.stringToEnum(EventKind, type_str) orelse return error.UnknownEventType;

            const start_frame: u64 = if (domain.getInt(obj, "at_frame")) |af| blk: {
                if (af < 0) return error.InvalidEventTimestamp;
                break :blk @intCast(af);
            } else blk: {
                const at_sec = domain.getFloat(obj, "at_sec") orelse 0.0;
                if (at_sec < 0.0) return error.InvalidEventTimestamp;
                break :blk @intFromFloat(@round(at_sec * fps_f));
            };

            const dur_frames: u64 = if (domain.getInt(obj, "duration_frames")) |df| blk: {
                if (df < 0) return error.InvalidEventTimestamp;
                break :blk @intCast(df);
            } else if (domain.getFloat(obj, "duration_sec")) |ds| blk: {
                if (ds < 0.0) return error.InvalidEventTimestamp;
                break :blk @intFromFloat(@round(ds * fps_f));
            } else if (kind == .human_drag)
                @max(@as(u64, 1), @as(u64, @intFromFloat(@round(0.4 * fps_f))))
            else
                0;

            var ev = ScheduledEvent{
                .kind = kind,
                .start_frame = start_frame,
                .end_frame = start_frame + dur_frames,
                .mods = parseModsArray(obj),
                .pos = domain.getVec2(obj, "pos"),
                .uv = domain.getVec2(obj, "uv"),
                .from = domain.getVec2(obj, "from"),
                .to = domain.getVec2(obj, "to"),
                .dx = if (domain.getFloat(obj, "dx")) |v| @floatCast(v) else 0.0,
                .dy = if (domain.getFloat(obj, "dy")) |v| @floatCast(v) else 0.0,
            };
            errdefer ev.deinit(allocator);

            if (domain.getStr(obj, "target")) |t| ev.target = try allocator.dupe(u8, t);
            if (domain.getStr(obj, "key")) |k| ev.key = try allocator.dupe(u8, k);
            if (domain.getStr(obj, "text")) |t| ev.text = try allocator.dupe(u8, t);
            if (kind == .mcp) {
                const tool_name = domain.getStr(obj, "tool") orelse return error.MissingMcpTool;
                ev.tool = try allocator.dupe(u8, tool_name);
                var args_w: std.Io.Writer.Allocating = .init(allocator);
                errdefer args_w.deinit();
                if (obj.get("args")) |av| {
                    try std.json.Stringify.value(av, .{}, &args_w.writer);
                } else {
                    try args_w.writer.writeAll("{}");
                }
                ev.args_json = try args_w.toOwnedSlice();
            }

            try script.events.append(allocator, ev);
        }
    }

    return script;
}

fn resolvePoint(
    sem: *const semantics_mod.SemanticTree,
    target_opt: ?[]const u8,
    pos_opt: ?[2]f32,
    uv_opt: ?[2]f32,
    fallback: [2]f32,
) [2]f32 {
    if (pos_opt) |p| return p;
    if (target_opt) |tid| {
        switch (sem.resolveTarget(tid)) {
            .found => |node| {
                const rect = if (node.visible_bounds.w > 0.0 and node.visible_bounds.h > 0.0)
                    node.visible_bounds
                else
                    node.bounds;
                const u = if (uv_opt) |uv| std.math.clamp(uv[0], 0.0, 1.0) else 0.5;
                const v = if (uv_opt) |uv| std.math.clamp(uv[1], 0.0, 1.0) else 0.5;
                return .{ rect.x + rect.w * u, rect.y + rect.h * v };
            },
            .not_found, .ambiguous => {},
        }
    }
    return fallback;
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

fn runAttachedMcpCall(
    allocator: std.mem.Allocator,
    mcp: *mcp_server.McpServer,
    live_host: *agent_bridge.LiveStudioHost,
    rpc_id: u64,
    tool_name: []const u8,
    args_json: []const u8,
) ![]u8 {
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
    errdefer resp_w.deinit();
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
    while (!done.load(.acquire)) {
        _ = live_host.pollDrain(8.0);
        if (live_host.listenFd()) |lfd| {
            var pfd = [1]std.c.pollfd{.{ .fd = lfd, .events = std.posix.POLL.IN, .revents = 0 }};
            _ = std.c.poll(&pfd, 1, 1);
        }
        if (pump_timer.readMs() > 15_000.0) break;
    }
    thr.join();

    if (call_err) |err| return err;
    return try resp_w.toOwnedSlice();
}

pub fn run(allocator: std.mem.Allocator, opts: RecordOptions) !RecordSummary {
    const io = safe_fs.defaultIo();
    var total_timer = safe_fs.Timer.start();

    if (opts.codec == .png_seq) return error.UnsupportedCodecForRecord;

    var script = try parseScriptFile(allocator, opts.script_path, opts.fps);
    defer script.deinit(allocator);

    const width = opts.width orelse script.width;
    const height = opts.height orelse script.height;
    const dpr = opts.dpr orelse script.dpr;
    const fps = opts.fps orelse script.fps;
    const use_audio = opts.audio orelse script.audio;
    if (width < 320 or width > 7680 or height < 240 or height > 4320) return error.InvalidResolution;
    if (!std.math.isFinite(dpr) or dpr < 0.5 or dpr > 4.0) return error.InvalidDpr;
    if (fps != 24 and fps != 30 and fps != 60) return error.InvalidFps;

    const fb_w: i32 = @intCast(width);
    const fb_h: i32 = @intCast(height);
    const logical_w: f32 = @as(f32, @floatFromInt(fb_w)) / dpr;
    const logical_h: f32 = @as(f32, @floatFromInt(fb_h)) / dpr;

    // Snapshot original `stage.json` so non-destructive recording leaves the project spotless.
    const stage_path = try std.Io.Dir.path.join(allocator, &.{ opts.project_dir, "stage.json" });
    defer allocator.free(stage_path);
    const orig_stage_bytes = try std.Io.Dir.cwd().readFileAlloc(io, stage_path, allocator, .limited(4 * 1024 * 1024));
    defer allocator.free(orig_stage_bytes);
    defer if (!opts.keep_stage_edits) {
        stage_mod.writeBytesAtomic(stage_path, orig_stage_bytes) catch {};
    };

    try safe_fs.rejectSymlinkPath(opts.out_path);
    if (std.Io.Dir.path.dirname(opts.out_path)) |parent| {
        if (parent.len > 0) try safe_fs.ensureDirPath(parent);
    }

    const app = try studio_app.StudioApp.init(allocator, opts.project_dir);
    defer app.deinit();
    app.deterministic_headless = true;
    app.live_mix.async_enabled = false;

    const fps_f: f64 = @floatFromInt(fps);
    var max_event_end: u64 = 0;
    for (script.events.items) |ev| {
        if (ev.end_frame > max_event_end) max_event_end = ev.end_frame;
    }
    const default_dur = @max(app.session.current.meta.duration_sec, (@as(f64, @floatFromInt(max_event_end)) / fps_f) + 0.5);
    const duration_sec = script.duration_sec orelse default_dur;
    const total_frames: u64 = @max(@as(u64, 1), @as(u64, @intFromFloat(@round(duration_sec * fps_f))));

    // Optional soundtrack bounce for muxing with the recorded Studio footage.
    var temp_audio_wav: ?[]u8 = null;
    defer if (temp_audio_wav) |p| {
        std.Io.Dir.cwd().deleteFile(io, p) catch {};
        allocator.free(p);
    };
    if (use_audio and app.session.current.audio != null) {
        const out_dir = try std.Io.Dir.path.join(allocator, &.{ opts.project_dir, "out" });
        defer allocator.free(out_dir);
        try safe_fs.ensureDirPath(out_dir);
        const wav_path = try std.fmt.allocPrint(allocator, "{s}/.rec-audio-{s}.wav", .{ out_dir, safe_fs.randomHex16() });
        errdefer allocator.free(wav_path);
        var bounced = try audio_mixer.bounce(allocator, &app.session.current, opts.project_dir, app.session.plane_aspect, null);
        defer bounced.deinit(allocator);
        const written = try audio_mixer.writeBounceOutputs(allocator, &bounced, out_dir, wav_path, false);
        allocator.free(written);
        temp_audio_wav = wav_path;
    }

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

    // Isolated per-run Unix socket directory so recording never collides with an open desktop Studio.
    const sock_dir = try std.fmt.allocPrint(allocator, "/tmp/dolly-rec-{s}", .{safe_fs.randomHex16()});
    defer {
        std.Io.Dir.cwd().deleteTree(io, sock_dir) catch {};
        allocator.free(sock_dir);
    }

    const live_host = try agent_bridge.LiveStudioHost.init(allocator, app, layout, .{
        .dir_override = sock_dir,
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

    var mcp = try mcp_server.McpServer.initWithOptions(allocator, opts.project_dir, .{
        .attach_mode = .attach,
        .socket_dir_override = sock_dir,
        .socket_timeout_ms = 5000,
    });
    defer mcp.deinit();

    var ring_setup = try initStudioReadbackRing(allocator, opts.codec, width, height);
    defer ring_setup.ring.deinit();
    const readback_path = ring_setup.readback_path;

    // Atomic output sibling path so interrupted recordings never corrupt an existing output file.
    const ext: []const u8 = if (opts.codec == .prores4444) "mov" else "mp4";
    const tmp_out = try std.fmt.allocPrint(allocator, "{s}.recording-{s}.{s}", .{ opts.out_path, safe_fs.randomHex16(), ext });
    defer allocator.free(tmp_out);
    try safe_fs.rejectSymlinkPath(tmp_out);
    var published = false;
    errdefer if (!published) std.Io.Dir.cwd().deleteFile(io, tmp_out) catch {};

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
        .audio_master_wav = temp_audio_wav,
        .out_path = tmp_out,
        .pad_even = pad_even,
    });

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .pipe,
    });
    var reaped = false;
    errdefer if (!reaped) {
        if (child.stdin) |f| {
            f.close(io);
            child.stdin = null;
        }
        if (child.stderr) |f| {
            f.close(io);
            child.stderr = null;
        }
        child.kill(io);
    };

    var log_buf: std.Io.Writer.Allocating = .init(allocator);
    defer log_buf.deinit();

    var input_router = studio_app.StudioInputRouter{};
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
        const t_sec: f64 = @as(f64, @floatFromInt(frame_idx)) / fps_f;
        app.clock_sec = t_sec;
        live_host.syncFrame(fb_w, fb_h, logical_w, logical_h, dpr, t_sec, frame_idx);

        // 1. Dispatch scheduled human gestures & events at `frame_idx`.
        for (script.events.items) |*ev| {
            if (ev.kind == .mcp) continue;

            if (ev.kind == .human_drag) {
                if (frame_idx == ev.start_frame) {
                    const p0 = resolvePoint(&sem, ev.target, if (ev.target == null) ev.from else null, if (ev.target != null) ev.from else null, .{ logical_w * 0.5, logical_h * 0.5 });
                    const p1 = resolvePoint(&sem, ev.target, if (ev.target == null) ev.to else null, if (ev.target != null) ev.to else null, .{ p0[0] + 120.0, p0[1] });
                    ev.resolved_from = p0;
                    ev.resolved_to = p1;
                    ev.last_pos = p0;
                    ev.active = true;
                    input_router.dispatch(app, layout, &sem, renderer, .{ .pointer_move = .{ .x = p0[0], .y = p0[1], .dx = 0, .dy = 0, .source = .user } });
                    input_router.dispatch(app, layout, &sem, renderer, .{ .pointer_down = .{ .x = p0[0], .y = p0[1], .button = .left, .mods = ev.mods, .source = .user } });
                    human_events += 1;
                } else if (ev.active and frame_idx <= ev.end_frame) {
                    const span = @max(@as(u64, 1), ev.end_frame - ev.start_frame);
                    const frac: f32 = @floatCast(@as(f64, @floatFromInt(frame_idx - ev.start_frame)) / @as(f64, @floatFromInt(span)));
                    const nx = ev.resolved_from[0] + (ev.resolved_to[0] - ev.resolved_from[0]) * frac;
                    const ny = ev.resolved_from[1] + (ev.resolved_to[1] - ev.resolved_from[1]) * frac;
                    const dx = nx - ev.last_pos[0];
                    const dy = ny - ev.last_pos[1];
                    ev.last_pos = .{ nx, ny };
                    input_router.dispatch(app, layout, &sem, renderer, .{ .pointer_move = .{ .x = nx, .y = ny, .dx = dx, .dy = dy, .source = .user } });
                    if (frame_idx == ev.end_frame) {
                        input_router.dispatch(app, layout, &sem, renderer, .{ .pointer_up = .{ .x = nx, .y = ny, .button = .left, .mods = ev.mods, .source = .user } });
                        ev.active = false;
                    }
                }
                continue;
            }

            if (ev.kind == .human_move) {
                if (frame_idx == ev.start_frame) {
                    const p1 = resolvePoint(&sem, ev.target, ev.pos, ev.uv, .{ input_router.last_mouse_x, input_router.last_mouse_y });
                    if (ev.end_frame <= ev.start_frame) {
                        input_router.dispatch(app, layout, &sem, renderer, .{ .pointer_move = .{
                            .x = p1[0],
                            .y = p1[1],
                            .dx = p1[0] - input_router.last_mouse_x,
                            .dy = p1[1] - input_router.last_mouse_y,
                            .source = .user,
                        } });
                    } else {
                        ev.resolved_from = .{ input_router.last_mouse_x, input_router.last_mouse_y };
                        ev.resolved_to = p1;
                        ev.last_pos = ev.resolved_from;
                        ev.active = true;
                    }
                    human_events += 1;
                } else if (ev.active and frame_idx <= ev.end_frame) {
                    const span = @max(@as(u64, 1), ev.end_frame - ev.start_frame);
                    const frac: f32 = @floatCast(@as(f64, @floatFromInt(frame_idx - ev.start_frame)) / @as(f64, @floatFromInt(span)));
                    const nx = ev.resolved_from[0] + (ev.resolved_to[0] - ev.resolved_from[0]) * frac;
                    const ny = ev.resolved_from[1] + (ev.resolved_to[1] - ev.resolved_from[1]) * frac;
                    const dx = nx - ev.last_pos[0];
                    const dy = ny - ev.last_pos[1];
                    ev.last_pos = .{ nx, ny };
                    input_router.dispatch(app, layout, &sem, renderer, .{ .pointer_move = .{ .x = nx, .y = ny, .dx = dx, .dy = dy, .source = .user } });
                    if (frame_idx == ev.end_frame) ev.active = false;
                }
                continue;
            }

            if (frame_idx != ev.start_frame) continue;

            switch (ev.kind) {
                .human_click => {
                    if (ev.target) |tid| {
                        if (app.scrollInspectorTargetIntoView(&sem, tid)) {
                            layout.beginLayout();
                            sem.reset();
                            studio_app.StudioApp.layoutCb(app, layout, &sem);
                            _ = layout.endLayout();
                            sem.resolve(layout);
                        }
                    }
                    const pt = resolvePoint(&sem, ev.target, ev.pos, ev.uv, .{ logical_w * 0.5, logical_h * 0.5 });
                    input_router.dispatch(app, layout, &sem, renderer, .{ .pointer_move = .{ .x = pt[0], .y = pt[1], .dx = 0, .dy = 0, .source = .user } });
                    input_router.dispatch(app, layout, &sem, renderer, .{ .pointer_down = .{ .x = pt[0], .y = pt[1], .button = .left, .mods = ev.mods, .source = .user } });
                    input_router.dispatch(app, layout, &sem, renderer, .{ .pointer_up = .{ .x = pt[0], .y = pt[1], .button = .left, .mods = ev.mods, .source = .user } });
                    human_events += 1;
                },
                .human_key => {
                    const kname = ev.key orelse continue;
                    const chord = host_types.KeyShortcut.parse(kname);
                    const mods = host_types.Modifiers{
                        .shift = chord.mods.shift or ev.mods.shift,
                        .ctrl = chord.mods.ctrl or ev.mods.ctrl,
                        .alt = chord.mods.alt or ev.mods.alt,
                        .super = chord.mods.super or ev.mods.super,
                    };
                    input_router.dispatch(app, layout, &sem, renderer, .{ .key_down = .{ .key = chord.key, .repeat = false, .mods = mods, .source = .user } });
                    input_router.dispatch(app, layout, &sem, renderer, .{ .key_up = .{ .key = chord.key, .mods = mods, .source = .user } });
                    human_events += 1;
                },
                .human_text => {
                    const txt = ev.text orelse continue;
                    input_router.dispatch(app, layout, &sem, renderer, .{ .text_input = .{ .text = txt, .source = .user } });
                    human_events += 1;
                },
                .human_wheel => {
                    const pt = resolvePoint(&sem, ev.target, ev.pos, ev.uv, .{ logical_w * 0.5, logical_h * 0.5 });
                    input_router.dispatch(app, layout, &sem, renderer, .{ .wheel = .{ .x = pt[0], .y = pt[1], .dx = ev.dx, .dy = ev.dy, .mods = ev.mods, .source = .user } });
                    human_events += 1;
                },
                .mcp, .human_move, .human_drag => unreachable,
            }
        }

        // 2. Dispatch scheduled real MCP RPCs over the live Unix socket at `frame_idx`.
        for (script.events.items) |*ev| {
            if (ev.kind != .mcp or frame_idx != ev.start_frame) continue;
            const resp = try runAttachedMcpCall(
                allocator,
                &mcp,
                live_host,
                rpc_id,
                ev.tool.?,
                ev.args_json.?,
            );
            defer allocator.free(resp);
            rpc_id += 1;
            mcp_calls += 1;
            if (opts.log_path != null) {
                try log_buf.writer.print("{{\"frame\":{d},\"t_sec\":{d:.4},\"tool\":", .{ frame_idx, t_sec });
                try std.json.Stringify.encodeJsonString(ev.tool.?, .{}, &log_buf.writer);
                try log_buf.writer.writeAll(",\"response\":");
                try std.json.Stringify.encodeJsonString(std.mem.trimEnd(u8, resp, "\r\n"), .{}, &log_buf.writer);
                try log_buf.writer.writeAll("}\n");
            }
        }

        // 3. Step Studio simulation, layout, and GPU render into `egl.fbo`.
        _ = studio_app.StudioApp.updateCb(app, dt, t_sec, frame_idx);
        const thumbs_fp = app.passes.thumb_sources_hash;
        const cur_fp = @import("passes.zig").StudioPasses.thumbFingerprint(app.session.current.states, app.session.sources_hash);
        if (thumbs_fp != cur_fp) {
            app.passes.syncThumbnails(&renderer.textures, app.session.project_dir, app.session.current.states, app.session.sources_hash);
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

        // 4. Async GPU readback straight into `ffmpeg` stdin.
        const stdin_file = child.stdin.?;
        switch (readback_path) {
            .nv12_gpu, .p010_gpu, .rgba16_gpu => {
                if (try ring_setup.ring.pushTextureAndMap(egl.color_tex)) |mapped| {
                    defer mapped.release();
                    try stdin_file.writeStreamingAll(io, mapped.bytes);
                }
            },
            .rgba16_cpu, .rgba8_cpu, .still_png, .png_seq => {
                if (try ring_setup.ring.pushAndPop(egl.fbo)) |ready_bytes| {
                    try stdin_file.writeStreamingAll(io, ready_bytes);
                }
            },
        }
    }

    if (try ring_setup.ring.flushLast()) |last_bytes| {
        try child.stdin.?.writeStreamingAll(io, last_bytes);
    }
    child.stdin.?.close(io);
    child.stdin = null;

    var err_buf: [4096]u8 = undefined;
    var err_r = child.stderr.?.readerStreaming(io, &err_buf);
    const stderr_bytes = err_r.interface.allocRemaining(allocator, .limited(256 * 1024)) catch &.{};
    defer if (stderr_bytes.len > 0) allocator.free(stderr_bytes);
    child.stderr.?.close(io);
    child.stderr = null;

    const term = try child.wait(io);
    reaped = true;
    if (term != .exited or term.exited != 0) {
        if (stderr_bytes.len > 0) std.log.err("ffmpeg studio record failed: {s}", .{stderr_bytes});
        return error.FfmpegRecordFailed;
    }

    try safe_fs.rejectSymlinkPath(opts.out_path);
    try std.Io.Dir.cwd().rename(tmp_out, std.Io.Dir.cwd(), opts.out_path, io);
    published = true;

    if (opts.log_path) |lp| {
        try safe_fs.writeFileAtomicNoSymlink(lp, log_buf.written());
    }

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
