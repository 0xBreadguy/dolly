//! Single adapter boundary isolating experimental `kiln-agent` imports from the rest of Dolly.
//!
//! Stability contract (Kiln v1.0.0):
//! - `kiln-agent` is experimental; `AgentSession` and the NDJSON wire contract are stable.
//! - ONLY this file imports `@import("kiln-agent")`.
//! - Exposes:
//!   1. Project-hash-scoped socket naming & discovery (`dolly-<8hex>`).
//!   2. `McpHost` wrapping `kiln_agent.mcp.McpServer` with Dolly's `CustomTool`s + Kiln built-ins.
//!   3. `LiveStudioHost` hosting `kiln_agent.socket.LiveSocketServer` + live `AgentSession` +
//!      offscreen FBO capture + Dolly domain command routing into Studio's authoritative `StageSession`.
const std = @import("std");
const kiln = @import("kiln");
const kiln_agent = @import("kiln-agent");
const gl_mod = kiln.gfx.gl;
const gl = gl_mod.c;
const clay_mod = kiln.layout.clay;
const semantics_mod = kiln.layout.semantics;
const session_mod = kiln.headless.session;
const png_mod = kiln.headless.png;
const viewport_mod = kiln.gfx.viewport;

const safe_fs = @import("../project/safe_fs.zig");
const stage_mod = @import("../project/stage.zig");
const pipe_mod = @import("../renderer/pipeline.zig");
const studio_app = @import("../studio/app.zig");
const domain = @import("domain.zig");

pub const PROTOCOL_VERSION = kiln_agent.mcp.PROTOCOL_VERSION;
pub const CustomTool = kiln_agent.mcp.CustomTool;
pub const CustomToolHandler = kiln_agent.mcp.CustomToolHandler;
pub const Transport = kiln_agent.mcp.Transport;
pub const DEFAULT_SOCKET_TIMEOUT_MS: i32 = kiln_agent.socket.DEFAULT_TIMEOUT_MS;
/// Non-blocking outbound stall timeout (ms) for the interactive Studio loop: `pollOnce()` never
/// blocks, and 500 ms gives macOS's 8 KiB AF_UNIX `SO_SNDBUF` ample headroom to drain large
/// semantic snapshots across frames while still evicting permanently stalled clients quickly.
pub const INTERACTIVE_WRITE_TIMEOUT_MS: i32 = 500;
/// 4 MiB line limit for MCP and live Unix-socket traffic so full `stage.json` / semantic snapshots fit cleanly.
pub const MAX_LINE_BYTES: usize = 4 * 1024 * 1024;

// ---------------------------------------------------------------------------
// Project-hash-scoped Unix socket naming & discovery (`dolly-<8hex>`)
// ---------------------------------------------------------------------------

/// Computes a deterministic per-project socket `app_name` (`dolly-<8hex>`) from the Wyhash
/// of the canonical project directory realpath so multiple open Dolly projects never collide.
pub fn projectAppName(allocator: std.mem.Allocator, project_dir: []const u8, out: *[32]u8) ![]const u8 {
    const io = safe_fs.defaultIo();
    const canon = std.Io.Dir.cwd().realPathFileAlloc(io, project_dir, allocator) catch null;
    defer if (canon) |c| allocator.free(c);
    const key = canon orelse project_dir;
    const h: u32 = @truncate(std.hash.Wyhash.hash(0xD011_A6E7, key));
    return try std.fmt.bufPrint(out, "dolly-{x:0>8}", .{h});
}

/// Non-blocking kernel `connect()` liveness probe for a candidate Unix socket.
/// Succeeds immediately in the listening backlog even before the server calls `accept()`,
/// and immediately rejects dead sockets left behind by recycled PIDs or exited processes.
pub fn probeSocketListening(socket_path: []const u8) bool {
    const max_sun_path = @typeInfo(@FieldType(std.c.sockaddr.un, "path")).array.len - 1;
    if (socket_path.len == 0 or socket_path.len > max_sun_path) return false;

    const fd = std.c.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0);
    if (fd < 0) return false;
    defer _ = std.c.close(fd);

    const fl = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
    if (fl < 0) return false;
    const nonblock_bit: c_int = @intCast(@as(u32, @bitCast(std.c.O{ .NONBLOCK = true })));
    _ = std.c.fcntl(fd, std.c.F.SETFL, fl | nonblock_bit);
    _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));

    var addr: std.c.sockaddr.un = std.mem.zeroes(std.c.sockaddr.un);
    addr.family = std.posix.AF.UNIX;
    @memcpy(addr.path[0..socket_path.len], socket_path);
    addr.path[socket_path.len] = 0;

    const addr_len: std.c.socklen_t = @intCast(@sizeOf(std.c.sockaddr.un));
    if (std.c.connect(fd, @ptrCast(&addr), addr_len) == 0) return true;
    const e = std.c.errno(-1);
    return e == .INPROGRESS or e == .AGAIN;
}

/// Probes for a live `dolly open` Studio Unix socket for `project_dir`.
/// Kiln's `discoverSocket` enforces strict `0o700` dir / `0o600` socket permissions and UID ownership;
/// we additionally confirm the socket is actively listening before attaching.
/// Returns owned socket path if a live Studio instance is running, or `null` if none exists.
pub fn discoverLiveSocket(
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    dir_override: ?[]const u8,
) !?[]u8 {
    var name_buf: [32]u8 = undefined;
    const app_name = try projectAppName(allocator, project_dir, &name_buf);
    const sock = kiln_agent.socket.discoverSocket(allocator, app_name, dir_override) catch |err| switch (err) {
        error.NoLiveSocket => return null,
        else => return err,
    };
    if (!probeSocketListening(sock)) {
        allocator.free(sock);
        return null;
    }
    return sock;
}

/// Sends one NDJSON line to a live Dolly Studio Unix socket and returns the response line.
pub fn sendSocketLine(
    allocator: std.mem.Allocator,
    socket_path: []const u8,
    line: []const u8,
    timeout_ms: i32,
) ![]u8 {
    return kiln_agent.socket.sendLineWithOptions(allocator, socket_path, line, .{
        .timeout_ms = timeout_ms,
        .max_line_bytes = MAX_LINE_BYTES,
    });
}

/// Returns true if a `kiln_act` / `AgentSession` JSON response reports failure
/// (top-level `"ok": false`, non-null `"error"`, or any failed entry inside `"results"`).
pub fn responseIsError(allocator: std.mem.Allocator, json_line: []const u8) bool {
    const trimmed = std.mem.trim(u8, json_line, " \t\r\n");
    if (trimmed.len == 0) return false;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch return false;
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return false,
    };
    if (obj.get("ok")) |ok_v| {
        if (ok_v == .bool and !ok_v.bool) return true;
    }
    if (obj.get("error")) |err_v| {
        if (err_v != .null) return true;
    }
    if (obj.get("results")) |res_v| {
        if (res_v == .array) {
            for (res_v.array.items) |item| {
                if (item == .object) {
                    if (item.object.get("ok")) |item_ok| {
                        if (item_ok == .bool and !item_ok.bool) return true;
                    }
                    if (item.object.get("error")) |item_err| {
                        if (item_err != .null) return true;
                    }
                }
            }
        }
    }
    return false;
}

fn extractTargetId(obj: std.json.ObjectMap) ?[]const u8 {
    return domain.getStr(obj, "target") orelse domain.getStr(obj, "ref");
}

fn extractErrorCode(allocator: std.mem.Allocator, json_line: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, json_line, " \t\r\n");
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch return "action_failed";
    defer parsed.deinit();
    if (parsed.value != .object) return "action_failed";
    const err_str = domain.getStr(parsed.value.object, "error") orelse return "action_failed";
    // Return static known Kiln/Dolly error codes so the slice stays valid after `parsed.deinit()`.
    const known = [_][]const u8{
        "target_not_found",
        "target_ambiguous",
        "target_clipped",
        "target_occluded",
        "target_disabled",
        "action_refused",
        "action_not_supported",
        "action_not_handled",
        "missing_target",
        "missing_key",
        "missing_text",
        "missing_delta",
        "missing_time",
        "missing_index",
        "missing_preset",
        "missing_mode",
        "unknown_action",
        "unknown_target",
        "unknown_preset",
        "unknown_mode",
        "invalid_number",
        "invalid_delta",
        "invalid_time",
        "invalid_index",
        "invalid_uv",
        "invalid_virtual_px",
        "virtual_px_out_of_bounds",
        "target_behind_camera",
        "target_out_of_frame",
        "no_audio",
        "no_stem_selected",
        "no_keyframe_selected",
        "semantic_tree_truncated",
    };
    for (known) |code| {
        if (std.mem.eql(u8, err_str, code)) return code;
    }
    return "action_failed";
}

fn serializeSingleActStep(allocator: std.mem.Allocator, step_obj: std.json.ObjectMap) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.writeAll("{\"op\":\"act\"");
    var it = step_obj.iterator();
    while (it.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, "op")) continue;
        try out.writer.writeByte(',');
        try std.json.Stringify.encodeJsonString(entry.key_ptr.*, .{}, &out.writer);
        try out.writer.writeByte(':');
        try std.json.Stringify.value(entry.value_ptr.*, .{}, &out.writer);
    }
    try out.writer.writeByte('}');
    return try out.toOwnedSlice();
}

/// Executes a `kiln_act` NDJSON request while automatically scrolling valid, non-occluded
/// inspector controls into view before dispatch (both single-step and multi-step `steps` batches).
/// `driver` must provide `.session` (`*AgentSession` or `AgentSession`), `.renderCurrent()`, and
/// `.handleCommandJson(line, writer)`. Restores `inspector_scroll` on failure and returns `true`
/// iff the action/batch succeeded. Caller owns the surrounding `beginAgentBatch` / `endAgentBatch` / `rollbackAgentBatch`.
pub fn executeKilnActWithAutoScroll(
    allocator: std.mem.Allocator,
    app: *studio_app.StudioApp,
    driver: anytype,
    line: []const u8,
    writer: *std.Io.Writer,
) !bool {
    const saved_scroll = app.inspector_scroll;
    const can_scroll = app.agent_policy != .inspect and !app.isUserDragging();

    var parsed_opt: ?std.json.Parsed(std.json.Value) = std.json.parseFromSlice(
        std.json.Value,
        allocator,
        std.mem.trim(u8, line, " \t\r\n"),
        .{},
    ) catch null;
    defer if (parsed_opt) |*p| p.deinit();

    if (can_scroll) {
        if (parsed_opt) |p| {
            if (p.value == .object) {
                const root = p.value.object;
                if (root.get("steps")) |st_val| {
                    if (st_val == .array and st_val.array.items.len > 0) {
                        var all_objects = true;
                        var any_inspector_scroll_candidate = false;
                        for (st_val.array.items) |item| {
                            if (item != .object) {
                                all_objects = false;
                                break;
                            }
                            if (extractTargetId(item.object)) |tid| {
                                if (driver.session.semantics.resolveTarget(tid) == .found) {
                                    const n = driver.session.semantics.resolveTarget(tid).found;
                                    if (!n.visible and !n.occluded and !n.disabled) {
                                        any_inspector_scroll_candidate = true;
                                    }
                                }
                            }
                        }
                        if (all_objects and (any_inspector_scroll_candidate or (st_val.array.items.len > 1 and app.inspector_scroll.canScrollY()))) {
                            const include_snapshot = domain.getBool(root, "include_snapshot") orelse false;
                            var steps_executed: usize = 0;
                            var step_buf: std.Io.Writer.Allocating = .init(allocator);
                            defer step_buf.deinit();

                            for (st_val.array.items, 0..) |item, idx| {
                                if (extractTargetId(item.object)) |tid| {
                                    if (app.scrollInspectorTargetIntoView(&driver.session.semantics, tid)) {
                                        driver.renderCurrent();
                                    }
                                }
                                const single_line = try serializeSingleActStep(allocator, item.object);
                                defer allocator.free(single_line);

                                step_buf.clearRetainingCapacity();
                                try driver.handleCommandJson(single_line, &step_buf.writer);
                                if (responseIsError(allocator, step_buf.written())) {
                                    const err_code = extractErrorCode(allocator, step_buf.written());
                                    app.inspector_scroll = saved_scroll;
                                    driver.renderCurrent();
                                    try writer.writeAll("{\"ok\":false,\"error\":");
                                    try std.json.Stringify.encodeJsonString(err_code, .{}, writer);
                                    try writer.print(",\"failed_step\":{d},\"steps_executed\":{d},\"frame\":{d},\"settled\":{}", .{
                                        idx,
                                        steps_executed,
                                        driver.session.clock.frame_index,
                                        driver.session.settled,
                                    });
                                    if (include_snapshot) {
                                        step_buf.clearRetainingCapacity();
                                        try driver.handleCommandJson("{\"op\":\"snapshot\"}", &step_buf.writer);
                                        const snap_trim = std.mem.trimEnd(u8, step_buf.written(), "\r\n");
                                        if (snap_trim.len > 0) {
                                            try writer.writeAll(",\"snapshot\":");
                                            try writer.writeAll(snap_trim);
                                        }
                                    }
                                    try writer.writeAll("}\n");
                                    return false;
                                }
                                steps_executed += 1;
                            }

                            try writer.print("{{\"ok\":true,\"frame\":{d},\"steps_executed\":{d},\"settled\":{}", .{
                                driver.session.clock.frame_index,
                                steps_executed,
                                driver.session.settled,
                            });
                            if (include_snapshot) {
                                step_buf.clearRetainingCapacity();
                                try driver.handleCommandJson("{\"op\":\"snapshot\"}", &step_buf.writer);
                                const snap_trim = std.mem.trimEnd(u8, step_buf.written(), "\r\n");
                                if (snap_trim.len > 0) {
                                    try writer.writeAll(",\"snapshot\":");
                                    try writer.writeAll(snap_trim);
                                }
                            }
                            try writer.writeAll("}\n");
                            return true;
                        }
                    }
                } else if (extractTargetId(root)) |tid| {
                    if (app.scrollInspectorTargetIntoView(&driver.session.semantics, tid)) {
                        driver.renderCurrent();
                    }
                }
            }
        }
    }

    var act_buf: std.Io.Writer.Allocating = .init(allocator);
    defer act_buf.deinit();
    try driver.handleCommandJson(line, &act_buf.writer);
    const failed = responseIsError(allocator, act_buf.written());
    if (failed) {
        app.inspector_scroll = saved_scroll;
        driver.renderCurrent();
    }
    try writer.writeAll(act_buf.written());
    return !failed;
}

// ---------------------------------------------------------------------------
// McpHost: wraps `kiln_agent.mcp.McpServer` behind our stability adapter
// ---------------------------------------------------------------------------

pub const McpHostConfig = struct {
    server_name: []const u8 = "dolly",
    server_version: []const u8,
    instructions: ?[]const u8 = null,
    max_line_bytes: usize = MAX_LINE_BYTES,
    transport: Transport,
    custom_tools: []const CustomTool = &.{},
};

pub const McpHost = struct {
    allocator: std.mem.Allocator,
    inner: kiln_agent.mcp.McpServer,

    pub fn init(allocator: std.mem.Allocator, cfg: McpHostConfig) McpHost {
        return .{
            .allocator = allocator,
            .inner = kiln_agent.mcp.McpServer.init(allocator, .{
                .server_name = cfg.server_name,
                .server_version = cfg.server_version,
                .instructions = cfg.instructions,
                .max_line_bytes = cfg.max_line_bytes,
                .transport = cfg.transport,
                .custom_tools = cfg.custom_tools,
            }),
        };
    }

    /// Processes a single JSON-RPC 2.0 request line, writing the single-line response (no trailing `\n`)
    /// to `writer`. Notifications produce zero bytes.
    pub fn handleJsonLine(self: *McpHost, line: []const u8, writer: *std.Io.Writer) !void {
        var raw_buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer raw_buf.deinit();

        try self.inner.processLine(line, &raw_buf.writer);
        const trimmed = std.mem.trimEnd(u8, raw_buf.written(), "\r\n");
        if (trimmed.len == 0) return;
        try writer.writeAll(trimmed);
    }

    /// Runs the blocking stdio JSON-RPC 2.0 loop over stdin/stdout until EOF.
    pub fn runStdio(self: *McpHost) !void {
        try self.inner.runStdio();
    }

    pub fn runStream(self: *McpHost, stdin: *std.Io.Reader, stdout: *std.Io.Writer) !void {
        try self.inner.runStream(stdin, stdout);
    }
};

// ---------------------------------------------------------------------------
// LiveStudioHost: Live Unix-domain socket bridge for `dolly open` & tests
// ---------------------------------------------------------------------------

pub const LiveHostConfig = struct {
    /// Optional socket directory override (used in tests for isolated temp directories).
    dir_override: ?[]const u8 = null,
    /// When true, socket bind failures log a warning and leave `server = null` instead of failing.
    resilient: bool = true,
    /// Interactive write timeout (ms) so a stalled client never blocks 60fps UI.
    write_timeout_ms: i32 = INTERACTIVE_WRITE_TIMEOUT_MS,
    /// Optional renderer (non-null in `dolly open`, null in pure-CPU socket tests).
    renderer: ?*kiln.gfx.renderer.Renderer = null,
    fb_w: i32 = 1600,
    fb_h: i32 = 960,
    logical_w: f32 = 1600.0,
    logical_h: f32 = 960.0,
    dpr: f32 = 1.0,
    clear_color: [4]f32 = .{ 11.0 / 255.0, 11.0 / 255.0, 12.0 / 255.0, 1.0 },
};

pub const LiveStudioHost = struct {
    allocator: std.mem.Allocator,
    app: *studio_app.StudioApp,
    layout_ctx: *clay_mod.LayoutContext,
    renderer: ?*kiln.gfx.renderer.Renderer,
    agent_session: session_mod.AgentSession,
    server: ?kiln_agent.socket.LiveSocketServer = null,
    output_dir_fd: ?std.Io.Dir = null,

    // Offscreen capture FBO for live PNG snapshots (never reads swapped backbuffer 0).
    cap_fbo: gl.GLuint = 0,
    cap_tex: gl.GLuint = 0,
    cap_w: i32 = 0,
    cap_h: i32 = 0,

    // Synced from the interactive window loop each frame.
    fb_w: i32,
    fb_h: i32,
    logical_w: f32,
    logical_h: f32,
    dpr: f32,
    clear_color: [4]f32,
    elapsed_sec: f64 = 0.0,
    frame_index: u64 = 0,
    /// True while processing a live `kiln_seek` RPC so focus/reticle/scroll springs can settle
    /// without advancing film playback or rewinding `app.clock_sec`.
    in_live_seek: bool = false,
    /// True after `handleSocketLine` has already rendered a fresh offscreen capture frame for a
    /// read-only `snapshot` command so `capturePngCb` / `probePixelCb` skip a redundant 2nd render.
    rendered_snapshot_frame: bool = false,

    pub fn init(
        allocator: std.mem.Allocator,
        app: *studio_app.StudioApp,
        layout_ctx: *clay_mod.LayoutContext,
        cfg: LiveHostConfig,
    ) !*LiveStudioHost {
        const self = try allocator.create(LiveStudioHost);
        errdefer allocator.destroy(self);

        const fps: u64 = @max(@as(u32, 1), app.session.current.meta.fps);
        const clock = kiln.headless.clock.VirtualClock.init(fps, 1, app.session.current.meta.seed);

        self.* = .{
            .allocator = allocator,
            .app = app,
            .layout_ctx = layout_ctx,
            .renderer = cfg.renderer,
            .agent_session = undefined,
            .fb_w = cfg.fb_w,
            .fb_h = cfg.fb_h,
            .logical_w = cfg.logical_w,
            .logical_h = cfg.logical_h,
            .dpr = cfg.dpr,
            .clear_color = cfg.clear_color,
        };
        self.agent_session = session_mod.AgentSession.init(allocator, layout_ctx, clock, self.liveAppCallbacks());
        errdefer self.agent_session.deinit();
        self.agent_session.setPolicyGate(studio_app.StudioApp.policyAllowCb, app);

        // Pin `<project_dir>/out` as the jailed output directory for `kiln_snapshot` / `kiln_export_frame`.
        // `dolly open --record` never writes into the project, so it gets no output dir (PNG ops fail closed).
        const out_dir = if (app.recording) null else std.Io.Dir.path.join(allocator, &.{ app.session.project_dir, "out" }) catch null;
        defer if (out_dir) |d| allocator.free(d);
        if (out_dir) |d| {
            safe_fs.ensureDirPath(d) catch {};
            self.output_dir_fd = kiln.headless.driver.HeadlessDriver.pinOutputDir(d) catch null;
        }
        errdefer if (self.output_dir_fd) |*fd| {
            fd.close(safe_fs.defaultIo());
            self.output_dir_fd = null;
        };

        var name_buf: [32]u8 = undefined;
        const app_name = projectAppName(allocator, app.session.project_dir, &name_buf) catch "dolly";
        if (kiln_agent.socket.LiveSocketServer.init(allocator, .{
            .app_name = app_name,
            .dir_override = cfg.dir_override,
            .write_timeout_ms = cfg.write_timeout_ms,
            .max_line_bytes = MAX_LINE_BYTES,
        })) |srv| {
            self.server = srv;
        } else |err| {
            if (!cfg.resilient) return err;
            std.log.warn("Dolly live agent socket disabled ({s}); Studio will continue normally.", .{@errorName(err)});
        }

        return self;
    }

    pub fn deinit(self: *LiveStudioHost) void {
        if (self.server) |*srv| srv.deinit();
        if (self.output_dir_fd) |*fd| fd.close(safe_fs.defaultIo());
        self.releaseGl(false);
        self.agent_session.deinit();
        self.allocator.destroy(self);
    }

    pub fn releaseGl(self: *LiveStudioHost, gl_valid: bool) void {
        if (gl_valid) {
            if (self.cap_fbo != 0) gl.glDeleteFramebuffers(1, &self.cap_fbo);
            if (self.cap_tex != 0) gl.glDeleteTextures(1, &self.cap_tex);
        }
        self.cap_fbo = 0;
        self.cap_tex = 0;
        self.cap_w = 0;
        self.cap_h = 0;
    }

    pub fn hasServer(self: *const LiveStudioHost) bool {
        return self.server != null;
    }

    pub fn hasClients(self: *const LiveStudioHost) bool {
        if (self.server) |*srv| return srv.clientCount() > 0;
        return false;
    }

    /// Returns true if any connected Unix-socket client still has unsent outbound bytes buffered
    /// (for example while draining a large `kiln_snapshot` over macOS's 8 KiB `SO_SNDBUF`).
    pub fn hasPendingWrites(self: *const LiveStudioHost) bool {
        if (self.server) |*srv| {
            for (srv.clients.items) |*slot| {
                if (slot.out_offset < slot.out_buf.items.len) return true;
            }
        }
        return false;
    }

    pub fn socketPath(self: *const LiveStudioHost) ?[]const u8 {
        if (self.server) |*srv| return srv.path();
        return null;
    }

    pub fn listenFd(self: *const LiveStudioHost) ?std.c.fd_t {
        if (self.server) |*srv| return srv.listen_fd;
        return null;
    }

    pub fn syncFrame(
        self: *LiveStudioHost,
        fb_w: i32,
        fb_h: i32,
        logical_w: f32,
        logical_h: f32,
        dpr: f32,
        elapsed_sec: f64,
        frame_index: u64,
    ) void {
        self.fb_w = fb_w;
        self.fb_h = fb_h;
        self.logical_w = logical_w;
        self.logical_h = logical_h;
        self.dpr = dpr;
        self.elapsed_sec = elapsed_sec;
        self.frame_index = frame_index;
        self.agent_session.syncClock(elapsed_sec);
    }

    /// Monotonic session timestamp (seconds) so live interactive hosts never step backwards
    /// behind multi-tick agent commands.
    pub fn sessionTimeSecs(self: *const LiveStudioHost) f64 {
        return self.agent_session.timeSecs();
    }

    /// Non-blocking single-frame pump for the live Unix-domain socket.
    /// Returns the number of NDJSON commands processed this frame.
    pub fn pollOnce(self: *LiveStudioHost) usize {
        if (self.server) |*srv| {
            return srv.pollOnceWithHandler(self, handleSocketLine);
        }
        return 0;
    }

    /// Pumps incoming commands and drains any buffered outbound response bytes within
    /// `max_budget_ms` using bounded `poll()` waits (never busy-spinning). This allows large
    /// responses (e.g. full semantic snapshots over macOS's 8 KiB AF_UNIX `SO_SNDBUF`) to finish
    /// in a single Studio frame or occluded tick instead of stalling across multiple frames.
    pub fn pollDrain(self: *LiveStudioHost, max_budget_ms: f64) usize {
        var total = self.pollOnce();
        if (max_budget_ms <= 0.0) return total;
        var timer = safe_fs.Timer.start();
        while (self.hasPendingWrites() and timer.readMs() < max_budget_ms) {
            if (self.server) |*srv| {
                var pfds: [kiln_agent.socket.MAX_CLIENTS]std.c.pollfd = undefined;
                var n: usize = 0;
                for (srv.clients.items) |*slot| {
                    if (n >= pfds.len) break;
                    if (slot.out_offset < slot.out_buf.items.len) {
                        pfds[n] = .{ .fd = slot.fd, .events = std.posix.POLL.OUT, .revents = 0 };
                        n += 1;
                    }
                }
                if (n == 0) break;
                const rem_ms: i32 = @max(1, @as(i32, @intFromFloat(@ceil(max_budget_ms - timer.readMs()))));
                _ = std.c.poll(&pfds, @intCast(n), @min(rem_ms, 2));
            }
            total += self.pollOnce();
        }
        return total;
    }

    /// Directly handles one NDJSON line (also callable in tests without spinning threads).
    pub fn handleCommandJson(self: *LiveStudioHost, line: []const u8, writer: *std.Io.Writer) !void {
        try handleSocketLine(self, line, writer);
    }

    // -----------------------------------------------------------------------
    // Wrapped AppCallbacks (preserves StudioApp live monotonic clock)
    // -----------------------------------------------------------------------

    fn liveAppCallbacks(self: *LiveStudioHost) session_mod.AppCallbacks {
        return .{
            .ctx = self,
            .update = liveUpdateCb,
            .layout = liveLayoutCb,
            .on_event = liveOnEventCb,
            .on_action = liveOnActionCb,
            .on_batch_begin = liveOnBatchBeginCb,
            .on_batch_end = liveOnBatchEndCb,
            .now_secs = liveNowSecsCb,
        };
    }

    fn liveNowSecsCb(raw: *anyopaque) f64 {
        const self: *LiveStudioHost = @ptrCast(@alignCast(raw));
        return self.elapsed_sec;
    }

    fn liveOnBatchBeginCb(raw: *anyopaque, batch: session_mod.BatchBegin) void {
        const self: *LiveStudioHost = @ptrCast(@alignCast(raw));
        if (batch.source == .agent) {
            self.app.beginAgentBatch("Studio batch");
        }
    }

    fn liveOnBatchEndCb(raw: *anyopaque, batch: session_mod.BatchEnd) void {
        const self: *LiveStudioHost = @ptrCast(@alignCast(raw));
        if (batch.source == .agent) {
            self.app.endAgentBatch();
        }
    }

    fn liveUpdateCb(raw: *anyopaque, dt: f32, time_secs: f64, _: u64) bool {
        const self: *LiveStudioHost = @ptrCast(@alignCast(raw));
        // During explicit `kiln_seek`, step UI/focus/reticle springs only so `settle:true` settles
        // smoothly without advancing film playback; monotonic `time_secs` comes from `AgentSession.now_secs`.
        if (self.in_live_seek and dt > 0.0) {
            const vp_moving = self.app.vp.stepSpringsOnly(dt);
            const scroll_moving = self.app.inspector_scroll.step(dt);
            if (vp_moving or scroll_moving) self.app.ui_dirty = true;
            return vp_moving or scroll_moving;
        }
        const cbs = self.app.callbacks();
        return cbs.update(cbs.ctx, 0.0, @max(self.elapsed_sec, time_secs), self.frame_index);
    }

    fn liveLayoutCb(raw: *anyopaque, layout: *clay_mod.LayoutContext, sem: *semantics_mod.SemanticTree) void {
        const self: *LiveStudioHost = @ptrCast(@alignCast(raw));
        const cbs = self.app.callbacks();
        cbs.layout(cbs.ctx, layout, sem);
    }

    fn liveOnEventCb(raw: *anyopaque, ev: kiln.host.types.Event) void {
        const self: *LiveStudioHost = @ptrCast(@alignCast(raw));
        if (self.app.callbacks().on_event) |cb| cb(self.app, ev);
    }

    fn liveOnActionCb(raw: *anyopaque, act_in: session_mod.SemanticAction) session_mod.ActionResult {
        const self: *LiveStudioHost = @ptrCast(@alignCast(raw));
        if (self.app.callbacks().on_action) |cb| return cb(self.app, act_in);
        return .{ .err = "action_not_handled" };
    }

    // -----------------------------------------------------------------------
    // Live BackendHooks (offscreen FBO capture, viewport routing, resize guard)
    // -----------------------------------------------------------------------

    pub fn backendHooks(self: *LiveStudioHost) session_mod.BackendHooks {
        return .{
            .ctx = self,
            .render_frame = renderFrameCb,
            .viewport_info = viewportInfoCb,
            .route_viewport_input = routeViewportInputCb,
            .viewport_input_gated = true,
            .resize = resizeCb,
            .capture_png = if (self.renderer != null) capturePngCb else null,
            .probe_pixel = if (self.renderer != null) probePixelCb else null,
        };
    }

    fn renderFrameCb(raw: *anyopaque, cmds: clay_mod.c.Clay_RenderCommandArray, sem: *semantics_mod.SemanticTree) void {
        const self: *LiveStudioHost = @ptrCast(@alignCast(raw));
        const r = self.renderer orelse {
            self.app.vp.emitDirectSemantics(self.app.viewportLogicalRect(), sem);
            return;
        };
        // Render into offscreen capture FBO when available (never touching swapped backbuffer 0).
        const target_fbo = self.ensureCaptureFbo() catch return;
        const prev_fbo = r.main_fbo;
        r.setMainFbo(target_fbo);
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, target_fbo);
        r.render(cmds, .{
            .logical_w = self.logical_w,
            .logical_h = self.logical_h,
            .fb_w = self.fb_w,
            .fb_h = self.fb_h,
            .dpr = self.dpr,
            .clear_color = self.clear_color,
            .time_secs = self.elapsed_sec,
            .dt_secs = 0.0,
            .frame_index = self.frame_index,
            .headless = false,
            .semantics = sem,
        });
        r.setMainFbo(prev_fbo);
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, prev_fbo);
    }

    fn viewportInfoCb(raw: *anyopaque) session_mod.ViewportInfo {
        const self: *LiveStudioHost = @ptrCast(@alignCast(raw));
        return .{
            .width = self.fb_w,
            .height = self.fb_h,
            .dpr = self.dpr,
            .draws = if (self.renderer) |r| r.draws else 0,
            .vram_bytes = if (self.renderer) |r| r.textures.total_vram_bytes else 0,
        };
    }

    fn routeViewportInputCb(
        raw: *anyopaque,
        kind: @FieldType(viewport_mod.ViewportInput, "kind"),
        x: f32,
        y: f32,
        delta: [2]f32,
        button: u8,
        mods: u8,
        source: kiln.host.types.InputSource,
    ) bool {
        const self: *LiveStudioHost = @ptrCast(@alignCast(raw));
        const r = self.renderer orelse return false;
        return r.routeViewportInputCheckedWithSource(
            self.layout_ctx,
            &self.agent_session.semantics,
            kind,
            x,
            y,
            delta,
            button,
            mods,
            source,
        );
    }

    fn resizeCb(_: *anyopaque, _: i32, _: i32, _: f32) anyerror!void {
        // Refuse programmatic viewport resize in a live desktop window so SDL window metrics stay authoritative.
        return error.ResizeUnsupportedInLiveWindow;
    }

    fn ensureCaptureFbo(self: *LiveStudioHost) !gl.GLuint {
        if (self.fb_w <= 0 or self.fb_h <= 0) return error.InvalidDimensions;
        if (self.cap_fbo != 0 and self.cap_w == self.fb_w and self.cap_h == self.fb_h) {
            return self.cap_fbo;
        }
        self.releaseGl(true);

        var tex: gl.GLuint = 0;
        gl.glGenTextures(1, &tex);
        gl.glBindTexture(gl.GL_TEXTURE_2D, tex);
        gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MIN_FILTER, gl.GL_LINEAR);
        gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MAG_FILTER, gl.GL_LINEAR);
        gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_WRAP_S, gl.GL_CLAMP_TO_EDGE);
        gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_WRAP_T, gl.GL_CLAMP_TO_EDGE);
        gl.glTexImage2D(gl.GL_TEXTURE_2D, 0, gl.GL_RGBA8, self.fb_w, self.fb_h, 0, gl.GL_RGBA, gl.GL_UNSIGNED_BYTE, null);

        var fbo: gl.GLuint = 0;
        gl.glGenFramebuffers(1, &fbo);
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, fbo);
        gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT0, gl.GL_TEXTURE_2D, tex, 0);
        const status = gl.glCheckFramebufferStatus(gl.GL_FRAMEBUFFER);
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, 0);
        gl.glBindTexture(gl.GL_TEXTURE_2D, 0);
        if (status != gl.GL_FRAMEBUFFER_COMPLETE) {
            gl.glDeleteFramebuffers(1, &fbo);
            gl.glDeleteTextures(1, &tex);
            return error.FramebufferIncomplete;
        }

        self.cap_fbo = fbo;
        self.cap_tex = tex;
        self.cap_w = self.fb_w;
        self.cap_h = self.fb_h;
        return fbo;
    }

    fn capturePngCb(raw: *anyopaque, rel_path: []const u8, sem: *const semantics_mod.SemanticTree) anyerror!void {
        const self: *LiveStudioHost = @ptrCast(@alignCast(raw));
        const out_fd = self.output_dir_fd orelse return error.CaptureOutputDirUnavailable;
        try png_mod.validateSafeRelativePath(rel_path);
        // Ensure the offscreen capture FBO holds a fresh frame for this snapshot (skip a duplicate
        // render when `handleSocketLine` already rendered this read-only `snapshot` command).
        if (!self.rendered_snapshot_frame) {
            self.agent_session.renderCurrent(self.backendHooks());
        }
        const fbo = try self.ensureCaptureFbo();
        const rgba = try png_mod.readFramebufferRgba(self.allocator, fbo, self.cap_w, self.cap_h);
        defer self.allocator.free(rgba);
        session_mod.maskPrivatePixels(rgba, self.cap_w, self.cap_h, self.dpr, sem, self.clear_color);
        const png_bytes = try png_mod.encodePng(self.allocator, self.cap_w, self.cap_h, rgba);
        defer self.allocator.free(png_bytes);
        try png_mod.writeBytesAtomicInDir(out_fd, rel_path, png_bytes);
    }

    fn probePixelCb(raw: *anyopaque, x: i32, y: i32, sem: *const semantics_mod.SemanticTree) [4]u8 {
        const self: *LiveStudioHost = @ptrCast(@alignCast(raw));
        if (session_mod.maskedPixelAt(x, y, self.fb_w, self.fb_h, self.dpr, sem, self.clear_color)) |masked| {
            return masked;
        }
        const fbo = self.ensureCaptureFbo() catch return .{ 0, 0, 0, 0 };
        if (!self.rendered_snapshot_frame) {
            self.agent_session.renderCurrent(self.backendHooks());
        }
        return png_mod.probePixel(fbo, self.cap_w, self.cap_h, x, y);
    }

    // -----------------------------------------------------------------------
    // Unified NDJSON socket dispatch (Dolly domain ops + Kiln built-in ops)
    // -----------------------------------------------------------------------

    fn handleSocketLine(self: *LiveStudioHost, line: []const u8, writer: *std.Io.Writer) anyerror!void {
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, line, .{}) catch {
            try session_mod.writeErr(writer, "invalid_json");
            return;
        };
        defer parsed.deinit();

        const root = switch (parsed.value) {
            .object => |o| o,
            else => {
                try session_mod.writeErr(writer, "invalid_json");
                return;
            },
        };
        const op = domain.getStr(root, "op") orelse {
            try session_mod.writeErr(writer, "unknown_op");
            return;
        };

        // 1. Dolly domain ops (routed from attached `dolly mcp` CustomTools into live Studio's StageSession)
        if (std.mem.startsWith(u8, op, "dolly_")) {
            const args_obj: ?std.json.ObjectMap = if (root.get("args")) |av| switch (av) {
                .object => |o| o,
                else => null,
            } else null;
            try self.handleDollyOp(op, args_obj, writer);
            try writer.writeByte('\n');
            return;
        }

        // 2. Kiln built-in ops (`snapshot`, `act`, `seek`, `resize`, `export_frame`)
        const prev_src = self.app.active_input_source;
        self.app.active_input_source = .agent;
        defer self.app.active_input_source = prev_src;

        const is_act = std.mem.eql(u8, op, "act");
        const is_seek = std.mem.eql(u8, op, "seek");
        const is_snapshot = std.mem.eql(u8, op, "snapshot");
        const is_export_frame = std.mem.eql(u8, op, "export_frame");

        // Enforce drag protection, Inspect mode, and interactive frame-budget caps on live `kiln_seek`.
        if (is_seek) {
            if (self.app.isUserDragging()) {
                try writeDollyErr(writer, "action_refused", "user_dragging");
                try writer.writeByte('\n');
                return;
            }
            if (self.app.agent_policy == .inspect) {
                try writeDollyErr(writer, "action_refused", "inspect_mode");
                try writer.writeByte('\n');
                return;
            }
            if (domain.getInt(root, "frames")) |nf| {
                if (nf > 16) {
                    try writeDollyErr(writer, "seek_budget_exceeded", "live_max_16_frames");
                    try writer.writeByte('\n');
                    return;
                }
            }
            if (domain.getBool(root, "settle") orelse false) {
                const mf = domain.getInt(root, "max_frames") orelse 180;
                if (mf > 16) {
                    try writeDollyErr(writer, "seek_budget_exceeded", "live_max_16_frames");
                    try writer.writeByte('\n');
                    return;
                }
            }
        }

        // Refuse `time_ms` on live `kiln_export_frame` because live Studio is playhead authority.
        if (is_export_frame and domain.hasKey(root, "time_ms")) {
            try writeDollyErr(writer, "time_ms_unsupported_in_live_window", null);
            try writer.writeByte('\n');
            return;
        }

        // Bound multi-step/drag budgets and enforce drag/Inspect guards on live `kiln_act` so a single RPC
        // can never freeze 60fps UI or mutate/scroll while the human is dragging or in Inspect mode.
        if (is_act) {
            if (self.app.isUserDragging()) {
                try writeDollyErr(writer, "action_refused", "user_dragging");
                try writer.writeByte('\n');
                return;
            }
            if (self.app.agent_policy == .inspect) {
                try writeDollyErr(writer, "action_refused", "inspect_mode");
                try writer.writeByte('\n');
                return;
            }
            if (root.get("steps")) |st_val| {
                switch (st_val) {
                    .array => |arr| {
                        if (arr.items.len > 16) {
                            try writeDollyErr(writer, "batch_budget_exceeded", "live_max_16_steps");
                            try writer.writeByte('\n');
                            return;
                        }
                        for (arr.items) |item| {
                            if (item == .object) {
                                if (domain.getInt(item.object, "steps")) |ds| {
                                    if (ds > 16) {
                                        try writeDollyErr(writer, "drag_budget_exceeded", "live_max_16_drag_steps");
                                        try writer.writeByte('\n');
                                        return;
                                    }
                                }
                            }
                        }
                    },
                    .integer => |ds| {
                        if (ds > 16) {
                            try writeDollyErr(writer, "drag_budget_exceeded", "live_max_16_drag_steps");
                            try writer.writeByte('\n');
                            return;
                        }
                    },
                    else => {},
                }
            }
            self.app.beginAgentBatch("Studio action");
        }
        var batch_closed = !is_act;
        defer if (!batch_closed) {
            _ = self.app.rollbackAgentBatch();
        };

        // Always rebuild live layout & SemanticTree before `act` or `snapshot` so user edits
        // (e.g. selecting a keyframe or opening a panel) never leave a stale hit-test tree.
        const prev_rendered = self.rendered_snapshot_frame;
        self.rendered_snapshot_frame = false;
        defer self.rendered_snapshot_frame = prev_rendered;
        if (is_act or is_snapshot or self.agent_session.clock.frame_index == 0) {
            self.agent_session.renderCurrent(self.backendHooks());
            if (is_snapshot) self.rendered_snapshot_frame = true;
        }

        const prev_seek = self.in_live_seek;
        if (is_seek) self.in_live_seek = true;
        defer self.in_live_seek = prev_seek;
        if (is_act) {
            const LiveDriverAdapter = struct {
                host: *LiveStudioHost,
                session: *session_mod.AgentSession,

                pub fn renderCurrent(a: *@This()) void {
                    a.session.renderCurrent(a.host.backendHooks());
                }

                pub fn handleCommandJson(a: *@This(), cmd_line: []const u8, w: *std.Io.Writer) !void {
                    try a.session.handleCommandJson(a.host.backendHooks(), cmd_line, w);
                }
            };
            var adapter = LiveDriverAdapter{ .host = self, .session = &self.agent_session };
            const ok = try executeKilnActWithAutoScroll(
                self.allocator,
                self.app,
                &adapter,
                line,
                writer,
            );
            if (!ok) {
                _ = self.app.rollbackAgentBatch();
            } else {
                self.app.endAgentBatch();
            }
            batch_closed = true;
        } else {
            try self.agent_session.handleCommandJson(self.backendHooks(), line, writer);
        }

        // Playhead authority sync: agent `kiln_seek` with `time_ms` pauses audio and seeks `vp.playhead_sec`.
        if (is_seek) {
            if (domain.getFloat(root, "time_ms")) |ms| {
                self.app.vp.playing = false;
                self.app.seek(ms / 1000.0);
            }
            self.app.ui_dirty = true;
        } else if (is_act) {
            self.app.ui_dirty = true;
        }
    }

    fn handleDollyOp(self: *LiveStudioHost, op: []const u8, args: ?std.json.ObjectMap, writer: *std.Io.Writer) !void {
        if (std.mem.eql(u8, op, "dolly_get_stage")) {
            try domain.writeGetStageJson(&self.app.session, writer);
            return;
        }

        if (std.mem.eql(u8, op, "dolly_snapshot")) {
            var req_mode = self.app.vp.mode;
            if (domain.getStr(args, "mode")) |ms| {
                if (!std.mem.eql(u8, ms, "sound")) {
                    req_mode = domain.parseMode(ms) catch |err| {
                        try writeDollyErr(writer, @errorName(err), null);
                        return;
                    };
                }
            }

            var rendered_png: ?[]const u8 = null;
            var render_ms: f64 = 0.0;
            if (domain.getStr(args, "png_path")) |png_path| {
                const is_sound = if (domain.getStr(args, "mode")) |ms| std.mem.eql(u8, ms, "sound") else false;
                if (!is_sound) {
                    const w = domain.getClampedU32(args, "width", 1280, 160, 3840) catch |err| {
                        try writeDollyErr(writer, @errorName(err), null);
                        return;
                    };
                    const h = domain.getClampedU32(args, "height", 720, 90, 2160) catch |err| {
                        try writeDollyErr(writer, @errorName(err), null);
                        return;
                    };
                    const taps = domain.getClampedU32(args, "dof_taps", 64, 1, 256) catch |err| {
                        try writeDollyErr(writer, @errorName(err), null);
                        return;
                    };
                    // Keep synchronous live-window snapshots within interactive budget; heavy 4K/256-tap
                    // stills belong on `render` (which runs out-of-process in `dolly mcp`).
                    if (w > 1920 or h > 1080 or taps > 64) {
                        try writeDollyErr(writer, "live_snapshot_too_large_use_render", "max_1920x1080_64taps");
                        return;
                    }
                    safe_fs.rejectSymlinkPath(png_path) catch |err| {
                        try writeDollyErr(writer, @errorName(err), null);
                        return;
                    };
                    var timer = safe_fs.Timer.start();
                    self.renderOffscreenStill(req_mode, w, h, taps, png_path) catch |err| {
                        try writeDollyErr(writer, @errorName(err), null);
                        return;
                    };
                    render_ms = timer.readMs();
                    rendered_png = png_path;
                }
            }

            const loupe_state = domain.LoupeState{
                .enabled = self.app.vp.loupe_enabled,
                .uv = self.app.vp.loupe_uv,
            };
            try domain.writeTelemetryJsonFull(
                &self.app.session,
                self.app.vp.playhead_sec,
                req_mode,
                loupe_state,
                rendered_png,
                render_ms,
                null,
                writer,
            );
            return;
        }

        if (std.mem.eql(u8, op, "dolly_seek")) {
            if (self.app.isUserDragging()) {
                try writeDollyErr(writer, "action_refused", "user_dragging");
                return;
            }
            if (self.app.agent_policy == .inspect) {
                try writeDollyErr(writer, "action_refused", "inspect_mode");
                return;
            }
            const target_t = domain.resolveSeekTarget(&self.app.session, args) catch |err| {
                try writeDollyErr(writer, @errorName(err), null);
                return;
            };
            self.app.vp.playing = false;
            self.app.seek(target_t);
            const loupe_state = domain.LoupeState{
                .enabled = self.app.vp.loupe_enabled,
                .uv = self.app.vp.loupe_uv,
            };
            try domain.writeTelemetryJsonFull(
                &self.app.session,
                self.app.vp.playhead_sec,
                self.app.vp.mode,
                loupe_state,
                null,
                0.0,
                null,
                writer,
            );
            return;
        }

        if (std.mem.eql(u8, op, "dolly_act")) {
            if (self.app.isUserDragging()) {
                try writeDollyErr(writer, "action_refused", "user_dragging");
                return;
            }
            if (self.app.agent_policy == .inspect) {
                try writeDollyErr(writer, "action_refused", "inspect_mode");
                return;
            }

            var lbl_buf: [64]u8 = undefined;
            const batch_lbl = domain.formatActUndoLabel(&lbl_buf, args);
            self.app.beginAgentBatch(batch_lbl);
            var act_committed = false;
            defer if (!act_committed) {
                _ = self.app.rollbackAgentBatch();
            };

            var loupe_state = domain.LoupeState{
                .enabled = self.app.vp.loupe_enabled,
                .uv = self.app.vp.loupe_uv,
            };
            const res = domain.executeAct(
                self.allocator,
                &self.app.session,
                self.app.vp.playhead_sec,
                &self.app.vp.mode,
                &self.app.vp.stage_cam,
                &loupe_state,
                args,
                true,
            ) catch |err| {
                try writeDollyErr(writer, @errorName(err), null);
                return;
            };
            self.app.endAgentBatch();
            act_committed = true;

            self.app.vp.loupe_enabled = loupe_state.enabled;
            self.app.vp.loupe_uv = loupe_state.uv;
            if (res.focus_distance_m) |dist| {
                self.app.vp.focus_spring.setTarget(dist, false);
                self.app.vp.focus_override_active = true;
            }
            if (res.focus_uv) |uv| {
                self.app.vp.last_click_uv = uv;
                self.app.vp.loupe_uv = uv;
                self.app.vp.triggerGhostReticle(uv);
            }
            self.app.ui_dirty = true;
            const final_loupe = domain.LoupeState{
                .enabled = self.app.vp.loupe_enabled,
                .uv = self.app.vp.loupe_uv,
            };
            try domain.writeTelemetryJsonFull(
                &self.app.session,
                self.app.vp.playhead_sec,
                self.app.vp.mode,
                final_loupe,
                null,
                0.0,
                res.warning,
                writer,
            );
            return;
        }

        if (std.mem.eql(u8, op, "dolly_prepare_render")) {
            if (self.app.recording) {
                try writeDollyErr(writer, "action_refused", "recording");
                return;
            }
            const reserve = domain.getBool(args, "reserve") orelse true;
            if (reserve and self.app.isAnyExportRunning()) {
                try writeDollyErr(writer, "action_refused", "export_in_progress");
                return;
            }
            self.app.session.flushSave() catch |err| {
                try writeDollyErr(writer, @errorName(err), null);
                return;
            };
            var stage_snap_path: ?[]u8 = null;
            defer if (stage_snap_path) |p| self.allocator.free(p);
            if (reserve) {
                const out_dir = std.Io.Dir.path.join(self.allocator, &.{ self.app.session.project_dir, "out" }) catch |err| {
                    try writeDollyErr(writer, @errorName(err), null);
                    return;
                };
                defer self.allocator.free(out_dir);
                safe_fs.ensureDirPath(out_dir) catch |err| {
                    try writeDollyErr(writer, @errorName(err), null);
                    return;
                };
                stage_snap_path = std.Io.Dir.path.join(self.allocator, &.{ out_dir, ".mcp-export-stage.json" }) catch |err| {
                    try writeDollyErr(writer, @errorName(err), null);
                    return;
                };
                const snap_bytes = stage_mod.serializeAlloc(self.allocator, &self.app.session.current) catch |err| {
                    try writeDollyErr(writer, @errorName(err), null);
                    return;
                };
                defer self.allocator.free(snap_bytes);
                stage_mod.writeBytesAtomic(stage_snap_path.?, snap_bytes) catch |err| {
                    try writeDollyErr(writer, @errorName(err), null);
                    return;
                };
                self.app.external_export_active = true;
            }
            try writer.print(
                "{{\"ok\":true,\"mode\":\"{s}\",\"playhead_sec\":{d:.6},\"plane_aspect\":{d:.6}",
                .{ @tagName(self.app.vp.mode), self.app.vp.playhead_sec, self.app.session.plane_aspect },
            );
            if (stage_snap_path) |sp| {
                try writer.print(",\"stage_path\":{f}", .{std.json.fmt(sp, .{})});
            }
            try writer.writeByte('}');
            return;
        }

        if (std.mem.eql(u8, op, "dolly_finish_render")) {
            self.app.external_export_active = false;
            try writer.writeAll("{\"ok\":true}");
            return;
        }

        try writeDollyErr(writer, "unknown_op", null);
    }

    fn renderOffscreenStill(
        self: *LiveStudioHost,
        mode: pipe_mod.RenderMode,
        w: u32,
        h: u32,
        dof_taps: u32,
        png_path: []const u8,
    ) !void {
        if (!self.app.vp.pipeline_ready or self.app.vp.media == null) return error.LiveGpuNotReady;
        const prev_w = self.app.vp.pipeline.width;
        const prev_h = self.app.vp.pipeline.height;
        const resized = prev_w != w or prev_h != h;
        if (resized) try self.app.vp.pipeline.resize(w, h);
        defer {
            if (resized and prev_w > 0 and prev_h > 0) {
                self.app.vp.pipeline.resize(prev_w, prev_h) catch {};
            }
            // Invalidate keyed `GpuViewport` retention so the live on-screen viewport re-renders
            // cleanly with the interactive mode and resolution instead of caching our offscreen output.
            self.app.vp.content_epoch +%= 1;
            self.app.ui_dirty = true;
            gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, 0);
        }

        const eval = self.app.vp.currentEval();
        if (self.app.vp.media) |*m| {
            try m.updateForEval(self.app.session.current.states, &eval);
        }
        const out = self.app.vp.pipeline.renderFrameWithStageCam(
            &self.app.session.current,
            &eval,
            self.app.vp.media.?.textures,
            mode,
            .{ .dof_taps = dof_taps },
            false,
            self.app.vp.stage_cam,
        );
        try png_mod.captureFramebufferPng(self.allocator, out.fbo, @intCast(w), @intCast(h), png_path);
    }
};

fn writeDollyErr(writer: *std.Io.Writer, code: []const u8, reason: ?[]const u8) !void {
    try writer.writeAll("{\"ok\":false,\"error\":");
    try std.json.Stringify.encodeJsonString(code, .{}, writer);
    if (reason) |r| {
        try writer.writeAll(",\"reason\":");
        try std.json.Stringify.encodeJsonString(r, .{}, writer);
    }
    try writer.writeByte('}');
}
