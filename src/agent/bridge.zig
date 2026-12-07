//! Single adapter boundary isolating experimental `kiln-agent` imports from the rest of Dolly.
//!
//! Stability contract (Kiln v1.0.0-rc.1):
//! - `kiln-agent` is experimental; `AgentSession` and the NDJSON wire contract are stable.
//! - ONLY this file imports `@import("kiln-agent")`.
//! - Exposes:
//!   1. Project-hash-scoped socket naming & discovery (`dolly-<8hex>`).
//!   2. `McpHost` wrapping `kiln_agent.mcp.McpServer` with Dolly's `CustomTool`s + Kiln built-ins.
//!   3. `LiveStudioHost` hosting `kiln_agent.socket.LiveSocketServer` + live `AgentSession` +
//!      offscreen FBO capture + Dolly domain command routing into Studio's authoritative `StageSession`.
const std = @import("std");
const builtin = @import("builtin");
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
/// Short write timeout for the interactive 60fps Studio loop so a slow client never stalls UI.
pub const INTERACTIVE_WRITE_TIMEOUT_MS: i32 = 50;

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

/// Local security guard (https://github.com/0xBreadguy/kiln/issues/60):
/// Kiln's `ensureSecureDir` does not verify directory UID ownership or `chmod` errors.
/// Verify via `O_NOFOLLOW | O_DIRECTORY` + `fstat` that the socket directory is owned by the
/// current UID and locked to `0o700` before creating or discovering sockets inside it.
fn verifySecureSocketDir(allocator: std.mem.Allocator, dir_override: ?[]const u8, create_if_missing: bool) !void {
    const dir_path = try kiln_agent.socket.resolveSocketDir(allocator, dir_override);
    defer allocator.free(dir_path);
    const dir_z = try allocator.dupeSentinel(u8, dir_path, 0);
    defer allocator.free(dir_z);

    if (create_if_missing) {
        if (std.c.mkdir(dir_z, 0o700) != 0) {
            const e = std.c.errno(-1);
            if (e != .EXIST) return error.DirCreateFailed;
        }
    }

    const io = safe_fs.defaultIo();
    // `.iterate = true` avoids Linux `O_PATH` so `fchmod(dir.handle, 0o700)` operates on the pinned fd.
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .follow_symlinks = false, .iterate = true }) catch |err| {
        if (!create_if_missing and err == error.FileNotFound) return error.NoLiveSocket;
        return error.InsecureSocketDir;
    };
    defer dir.close(io);

    const OwnerMode = struct { uid: std.c.uid_t, mode: u32, is_dir: bool };
    const statFd = struct {
        fn call(fd: std.c.fd_t) !OwnerMode {
            if (comptime builtin.os.tag == .linux) {
                const linux = std.os.linux;
                var sx = std.mem.zeroes(linux.Statx);
                const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .UID = true, .MODE = true, .TYPE = true }, &sx);
                if (linux.errno(rc) != .SUCCESS) return error.InsecureSocketDir;
                return .{
                    .uid = sx.uid,
                    .mode = sx.mode,
                    .is_dir = (sx.mode & linux.S.IFMT) == linux.S.IFDIR,
                };
            } else {
                var st: std.c.Stat = undefined;
                if (std.c.fstat(fd, &st) != 0) return error.InsecureSocketDir;
                return .{
                    .uid = st.uid,
                    .mode = @intCast(st.mode),
                    .is_dir = (st.mode & std.c.S.IFMT) == std.c.S.IFDIR,
                };
            }
        }
    }.call;

    var info = try statFd(dir.handle);
    if (!info.is_dir or info.uid != std.c.getuid()) return error.InsecureSocketDir;
    if ((info.mode & 0o077) != 0) {
        if (std.c.fchmod(dir.handle, 0o700) != 0) return error.InsecureSocketDir;
        info = try statFd(dir.handle);
        if ((info.mode & 0o077) != 0) return error.InsecureSocketDir;
    }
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
/// Verifies directory UID ownership (`0o700`) and non-blocking socket liveness.
/// Returns owned socket path if a live Studio instance is running, or `null` if none exists.
pub fn discoverLiveSocket(
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    dir_override: ?[]const u8,
) !?[]u8 {
    verifySecureSocketDir(allocator, dir_override, false) catch |err| switch (err) {
        error.NoLiveSocket => return null,
        else => return err,
    };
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
    return kiln_agent.socket.sendLine(allocator, socket_path, line, timeout_ms);
}

// ---------------------------------------------------------------------------
// McpHost: wraps `kiln_agent.mcp.McpServer` behind our stability adapter
// ---------------------------------------------------------------------------

pub const McpHostConfig = struct {
    server_name: []const u8 = "dolly",
    server_version: []const u8,
    instructions: ?[]const u8 = null,
    transport: Transport,
    custom_tools: []const CustomTool = &.{},
};

pub const McpHost = struct {
    allocator: std.mem.Allocator,
    inner: kiln_agent.mcp.McpServer,
    instructions: ?[]const u8,

    pub fn init(allocator: std.mem.Allocator, cfg: McpHostConfig) McpHost {
        return .{
            .allocator = allocator,
            .inner = kiln_agent.mcp.McpServer.init(allocator, .{
                .server_name = cfg.server_name,
                .server_version = cfg.server_version,
                .transport = cfg.transport,
                .custom_tools = cfg.custom_tools,
            }),
            .instructions = cfg.instructions,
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

        // Adapter shim 1 (https://github.com/0xBreadguy/kiln/issues/55): `kiln_agent.mcp.ServerConfig` omits an
        // optional `instructions` field on `initialize`, so inject `instructions` when present.
        if (self.instructions) |instr| {
            if (std.mem.find(u8, trimmed, "\"protocolVersion\":") != null and
                std.mem.find(u8, trimmed, "\"instructions\":") == null and
                trimmed.len >= 2 and trimmed[trimmed.len - 1] == '}' and trimmed[trimmed.len - 2] == '}')
            {
                try writer.writeAll(trimmed[0 .. trimmed.len - 2]);
                try writer.writeAll(",\"instructions\":");
                try std.json.Stringify.encodeJsonString(instr, .{}, writer);
                try writer.writeAll("}}");
                return;
            }
        }

        // Adapter shim 2 (https://github.com/0xBreadguy/kiln/issues/55): `kiln_agent.mcp.McpServer` hardcodes
        // `"isError":false` for `CustomTool` results even when the custom tool returns a structured
        // failure/refusal JSON (`{"ok":false,...}`). Flip `isError` to `true` for those responses.
        const false_suffix = ",\"isError\":false}}";
        if (std.mem.endsWith(u8, trimmed, false_suffix) and
            std.mem.find(u8, trimmed, "\"text\":\"{\\\"ok\\\":false") != null)
        {
            try writer.writeAll(trimmed[0 .. trimmed.len - false_suffix.len]);
            try writer.writeAll(",\"isError\":true}}");
            return;
        }

        // Adapter shim 3 (https://github.com/0xBreadguy/kiln/issues/54): `kiln_agent.mcp.writeJsonRpcError`
        // emits three closing braces (`}}}`) for a two-brace error envelope (`{"jsonrpc":...,"error":{...}}`).
        if (std.mem.find(u8, trimmed, ",\"error\":{\"code\":") != null and
            std.mem.endsWith(u8, trimmed, "}}}"))
        {
            try writer.writeAll(trimmed[0 .. trimmed.len - 1]);
            return;
        }

        try writer.writeAll(trimmed);
    }

    /// Runs the blocking stdio JSON-RPC 2.0 loop over stdin/stdout until EOF.
    /// Accepts lines up to 4 MiB while routing all JSON-RPC dispatch through `kiln_agent.mcp.McpServer`.
    pub fn runStdio(self: *McpHost) !void {
        const io = safe_fs.defaultIo();
        var stdin_buf: [16 * 1024]u8 = undefined;
        var stdout_buf: [16 * 1024]u8 = undefined;
        var stdin_r = std.Io.File.stdin().readerStreaming(io, &stdin_buf);
        var stdout_w = std.Io.File.stdout().writerStreaming(io, &stdout_buf);
        try self.runStream(&stdin_r.interface, &stdout_w.interface);
    }

    pub fn runStream(self: *McpHost, stdin: *std.Io.Reader, stdout: *std.Io.Writer) !void {
        var line_w: std.Io.Writer.Allocating = .init(self.allocator);
        defer line_w.deinit();
        var resp_w: std.Io.Writer.Allocating = .init(self.allocator);
        defer resp_w.deinit();

        const max_line_bytes: usize = 4 * 1024 * 1024;
        while (true) {
            line_w.clearRetainingCapacity();
            var eof = false;
            if (stdin.streamDelimiterLimit(&line_w.writer, '\n', .limited(max_line_bytes + 1))) |_| {
                _ = stdin.takeByte() catch |err| switch (err) {
                    error.EndOfStream => eof = true,
                    error.ReadFailed => return error.ReadFailed,
                };
                if (eof and line_w.written().len == 0) break;
                const trimmed = std.mem.trim(u8, line_w.written(), " \t\r\n");
                if (trimmed.len > 0) {
                    resp_w.clearRetainingCapacity();
                    try self.handleJsonLine(trimmed, &resp_w.writer);
                    if (resp_w.written().len > 0) {
                        try stdout.writeAll(resp_w.written());
                        try stdout.writeByte('\n');
                        try stdout.flush();
                    }
                }
            } else |err| switch (err) {
                error.StreamTooLong => {
                    _ = stdin.discardDelimiterInclusive('\n') catch |de| switch (de) {
                        error.EndOfStream => eof = true,
                        error.ReadFailed => return error.ReadFailed,
                    };
                    try stdout.writeAll("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"Line too long\"}}\n");
                    try stdout.flush();
                },
                error.ReadFailed => return error.ReadFailed,
                error.WriteFailed => return error.OutOfMemory,
            }
            if (eof) break;
        }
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
        const out_dir = std.Io.Dir.path.join(allocator, &.{ app.session.project_dir, "out" }) catch null;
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
        const dir_ok: bool = blk: {
            verifySecureSocketDir(allocator, cfg.dir_override, true) catch |err| {
                if (!cfg.resilient) return err;
                std.log.warn("Dolly live agent socket disabled ({s}); Studio will continue normally.", .{@errorName(err)});
                break :blk false;
            };
            break :blk true;
        };
        if (dir_ok) {
            if (kiln_agent.socket.LiveSocketServer.init(allocator, .{
                .app_name = app_name,
                .dir_override = cfg.dir_override,
                .write_timeout_ms = cfg.write_timeout_ms,
            })) |srv| {
                self.server = srv;
            } else |err| {
                if (!cfg.resilient) return err;
                std.log.warn("Dolly live agent socket disabled ({s}); Studio will continue normally.", .{@errorName(err)});
            }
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
    }

    /// Non-blocking single-frame pump for the live Unix-domain socket.
    /// Returns the number of NDJSON commands processed this frame.
    pub fn pollOnce(self: *LiveStudioHost) usize {
        if (self.server) |*srv| {
            return srv.pollOnceWithHandler(self, handleSocketLine);
        }
        return 0;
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
        };
    }

    fn liveUpdateCb(raw: *anyopaque, dt: f32, _: f64, _: u64) bool {
        const self: *LiveStudioHost = @ptrCast(@alignCast(raw));
        // Adapter shim (https://github.com/0xBreadguy/kiln/issues/56): keep StudioApp's monotonic
        // live clock and playhead intact instead of letting AgentSession's VirtualClock rewind
        // `app.clock_sec` or drift playback. During explicit `kiln_seek`, step UI/focus/reticle
        // springs only so `settle:true` settles smoothly without advancing film playback.
        if (self.in_live_seek and dt > 0.0) {
            const vp_moving = self.app.vp.stepSpringsOnly(dt);
            const scroll_moving = self.app.inspector_scroll.step(dt);
            if (vp_moving or scroll_moving) self.app.ui_dirty = true;
            return vp_moving or scroll_moving;
        }
        const cbs = self.app.callbacks();
        return cbs.update(cbs.ctx, 0.0, self.elapsed_sec, self.frame_index);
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
            .resize = resizeCb,
            .capture_png = if (self.renderer != null) capturePngCb else null,
            .probe_pixel = if (self.renderer != null) probePixelCb else null,
        };
    }

    fn renderFrameCb(raw: *anyopaque, cmds: clay_mod.c.Clay_RenderCommandArray, sem: *semantics_mod.SemanticTree) void {
        const self: *LiveStudioHost = @ptrCast(@alignCast(raw));
        const r = self.renderer orelse return;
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
    ) bool {
        const self: *LiveStudioHost = @ptrCast(@alignCast(raw));
        const r = self.renderer orelse return false;
        const prev_src = self.app.vp.active_input_source;
        self.app.vp.active_input_source = .agent;
        defer self.app.vp.active_input_source = prev_src;
        return r.routeViewportInput(kind, x, y, delta, button, mods);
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
        // Always render a fresh frame into the offscreen capture FBO so we never read a stale or swapped backbuffer.
        self.agent_session.renderCurrent(self.backendHooks());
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
        self.agent_session.renderCurrent(self.backendHooks());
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
        const prev_vp_src = self.app.vp.active_input_source;
        self.app.active_input_source = .agent;
        self.app.vp.active_input_source = .agent;
        defer {
            self.app.active_input_source = prev_src;
            self.app.vp.active_input_source = prev_vp_src;
        }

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

        // Bound multi-step/drag budgets on live `kiln_act` so a single RPC can never freeze 60fps UI.
        if (is_act) {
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
        defer if (is_act) self.app.endAgentBatch();

        // Always rebuild live layout & SemanticTree before `act` or `snapshot` so user edits
        // (e.g. selecting a keyframe or opening a panel) never leave a stale hit-test tree.
        if (is_act or is_snapshot or self.agent_session.clock.frame_index == 0) {
            self.agent_session.renderCurrent(self.backendHooks());
        }

        const prev_seek = self.in_live_seek;
        if (is_seek) self.in_live_seek = true;
        defer self.in_live_seek = prev_seek;
        try self.agent_session.handleCommandJson(self.backendHooks(), line, writer);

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

            try domain.writeTelemetryJson(
                &self.app.session,
                self.app.vp.playhead_sec,
                req_mode,
                rendered_png,
                render_ms,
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
            try domain.writeTelemetryJson(
                &self.app.session,
                self.app.vp.playhead_sec,
                self.app.vp.mode,
                null,
                0.0,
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
            defer self.app.endAgentBatch();

            const res = domain.executeAct(
                self.allocator,
                &self.app.session,
                self.app.vp.playhead_sec,
                &self.app.vp.mode,
                &self.app.vp.stage_cam,
                args,
                true,
            ) catch |err| {
                try writeDollyErr(writer, @errorName(err), null);
                return;
            };

            if (res.focus_uv) |uv| {
                if (res.focus_distance_m) |dist| {
                    self.app.vp.focus_spring.setTarget(dist, false);
                    self.app.vp.focus_override_active = true;
                }
                self.app.vp.last_click_uv = uv;
                self.app.vp.loupe_uv = uv;
                self.app.vp.triggerGhostReticle(uv);
            }
            self.app.ui_dirty = true;
            try domain.writeTelemetryJson(
                &self.app.session,
                self.app.vp.playhead_sec,
                self.app.vp.mode,
                null,
                0.0,
                writer,
            );
            return;
        }

        if (std.mem.eql(u8, op, "dolly_prepare_render")) {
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
