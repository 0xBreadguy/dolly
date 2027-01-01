//! Unified Dolly MCP Server (`dolly mcp <dir> [--attach | --headless]`).
//!
//! Runs on `kiln-agent`'s `McpServer` isolated behind `src/agent/bridge.zig`:
//! - Preserves all 6 documented Dolly MCP tools (`get_stage`, `snapshot`, `act`, `seek`, `render`,
//!   `verify_cues`) via `CustomTool` registrations with full backward-compatible schemas/responses.
//! - Exposes Kiln's additive built-in semantic tools (`kiln_snapshot`, `kiln_act`, `kiln_seek`,
//!   `kiln_resize`, `kiln_export_frame`).
//! - Auto-attaches to a running `dolly open <dir>` Studio window via its project-hash-scoped
//!   Unix-domain socket (`dolly-<8hex>`), routing Dolly domain mutations into Studio's authoritative
//!   `StageSession`, or falls back cleanly to headless `in_process` mode with lazy GPU init.
const std = @import("std");
const build_options = @import("build_options");
const kiln = @import("kiln");
const safe_fs = @import("../project/safe_fs.zig");
const stage_mod = @import("../project/stage.zig");
const watcher_mod = @import("../project/watcher.zig");
const gl_mod = @import("../renderer/gl.zig");
const pipe_mod = @import("../renderer/pipeline.zig");
const gizmos_mod = @import("../renderer/gizmos.zig");
const video_source = @import("../renderer/video_source.zig");
const render_4k = @import("../export/render_4k.zig");
const cut_sheet = @import("../export/cut_sheet.zig");
const verify_cues = @import("../export/verify_cues.zig");
const audio_mixer = @import("../audio/mixer.zig");
const studio_app = @import("../studio/app.zig");
const agent_bridge = @import("../agent/bridge.zig");
const domain = @import("../agent/domain.zig");

const STUDIO_ATLAS = @embedFile("studio_atlas");

pub const AttachMode = enum {
    /// Probe for a live `dolly open` Studio socket for `<dir>`; fall back to headless if none.
    auto,
    /// Require an active `dolly open` Studio socket for `<dir>` (fail if none is running).
    attach,
    /// Never attach to a live Studio window; always run in headless `in_process` mode.
    headless,
};

pub const InitOptions = struct {
    attach_mode: AttachMode = .auto,
    /// When true, headless `kiln_*` tools run on Kiln's GPU-backed `HeadlessDriver` (offscreen
    /// EGL/CGL) so `kiln_export_frame` and PNG `kiln_snapshot` work without an interactive window.
    headless_gpu: bool = false,
    /// Optional socket directory override (used by isolated tests).
    socket_dir_override: ?[]const u8 = null,
    /// Timeout (ms) for live socket round-trips.
    socket_timeout_ms: i32 = agent_bridge.DEFAULT_SOCKET_TIMEOUT_MS,
    /// Test hook: make the `--gpu` headless driver's init fail as if EGL/CGL were unavailable.
    test_fail_gpu_init: bool = false,
    /// Optional private `stage.json` path (`dolly open --record`) so this server never opens the
    /// project's real stage file; assets still resolve against `project_dir`.
    stage_path: ?[]const u8 = null,
};

pub const McpServer = struct {
    allocator: std.mem.Allocator,
    session: watcher_mod.StageSession,
    playhead_sec: f64 = 0.0,
    mode: pipe_mod.RenderMode = .film,
    stage_cam: gizmos_mod.StageCamera = .{},
    loupe: domain.LoupeState = .{},

    /// Non-null when attached to a live `dolly open` Studio Unix-domain socket.
    live_socket_path: ?[]u8 = null,
    attach_mode: AttachMode = .auto,
    headless_gpu: bool = false,
    socket_dir_override: ?[]u8 = null,
    socket_timeout_ms: i32 = agent_bridge.DEFAULT_SOCKET_TIMEOUT_MS,

    // Lazy headless EGL context (only created if a headless visual tool requests GPU rendering).
    egl_ready: bool = false,
    egl: kiln.headless.egl.EglHeadless = undefined,
    caps: gl_mod.GlCaps = .{},
    prog_cache: kiln.gfx.shaders.ProgramCache = undefined,
    pipeline: pipe_mod.Pipeline = .{},
    pipeline_ready: bool = false,
    media: ?video_source.SceneMediaSet = null,
    tex_sources_hash: u64 = 0,

    // Lazy headless StudioApp + driver for headless `kiln_*` built-in semantic tools:
    // - default (`headless_gpu == false`): pure-CPU `CpuDriver` (zero EGL, semantics-only).
    // - `--gpu` (`headless_gpu == true`): GPU-backed `HeadlessDriver` (offscreen EGL/CGL PNGs).
    cpu_app: ?*studio_app.StudioApp = null,
    cpu_driver: ?kiln.headless.cpu_driver.CpuDriver = null,
    gpu_driver: ?kiln.headless.driver.HeadlessDriver = null,
    gpu_driver_w: i32 = 1600,
    gpu_driver_h: i32 = 960,
    gpu_driver_dpr: f32 = 1.0,
    /// Latched `--gpu` driver init failure: logged once, never retried. Semantic `kiln_*` ops then
    /// run on the CPU driver and PNG ops answer `capture_unsupported` / `gpu_init_failed:<err>`.
    gpu_init_error: ?anyerror = null,
    /// The `--gpu` driver started at least once this session. A later re-init failure (after
    /// `render` released it) then falls back for that call only and is retried next call.
    gpu_driver_started: bool = false,
    /// The current streak's re-init failure after `gpu_driver_started` (cleared on success).
    gpu_retry_error: ?anyerror = null,
    test_fail_gpu_init: bool = false,

    pub fn init(allocator: std.mem.Allocator, project_dir: []const u8) !McpServer {
        return initWithOptions(allocator, project_dir, .{});
    }

    pub fn initWithOptions(allocator: std.mem.Allocator, project_dir: []const u8, opts: InitOptions) !McpServer {
        var live_sock: ?[]u8 = null;
        errdefer if (live_sock) |p| allocator.free(p);
        var dir_ovr: ?[]u8 = null;
        errdefer if (dir_ovr) |d| allocator.free(d);
        if (opts.socket_dir_override) |d| {
            dir_ovr = try allocator.dupe(u8, d);
        }

        if (opts.attach_mode != .headless) {
            live_sock = try agent_bridge.discoverLiveSocket(allocator, project_dir, dir_ovr);
            if (opts.attach_mode == .attach and live_sock == null) {
                return error.NoLiveStudioSocket;
            }
        }

        const sess = if (opts.stage_path) |sp|
            try watcher_mod.StageSession.initWithStagePath(allocator, project_dir, sp)
        else
            try watcher_mod.StageSession.init(allocator, project_dir);
        return .{
            .allocator = allocator,
            .session = sess,
            .live_socket_path = live_sock,
            .attach_mode = opts.attach_mode,
            .headless_gpu = opts.headless_gpu,
            .socket_dir_override = dir_ovr,
            .socket_timeout_ms = opts.socket_timeout_ms,
            .test_fail_gpu_init = opts.test_fail_gpu_init,
        };
    }

    pub fn deinit(self: *McpServer) void {
        self.releaseGpu();
        if (self.cpu_driver) |*drv| drv.deinit();
        if (self.cpu_app) |app| app.deinit();
        if (self.live_socket_path) |p| self.allocator.free(p);
        if (self.socket_dir_override) |d| self.allocator.free(d);
        self.session.deinit();
    }

    pub fn isAttachedLive(self: *const McpServer) bool {
        return self.live_socket_path != null;
    }

    /// Re-probes for a live Studio socket in `.auto` / `.attach` modes so:
    /// - Studio launched AFTER `dolly mcp` started is discovered immediately (never bypassing Inspect/drag/undo).
    /// - A dead socket from an exited Studio is dropped cleanly (falling back to headless in `.auto`).
    fn refreshLiveSocket(self: *McpServer) void {
        if (self.attach_mode == .headless) return;
        if (self.live_socket_path) |p| {
            if (agent_bridge.probeSocketListening(p)) return;
            self.allocator.free(p);
            self.live_socket_path = null;
        }
        self.live_socket_path = agent_bridge.discoverLiveSocket(
            self.allocator,
            self.session.project_dir,
            self.socket_dir_override,
        ) catch null;
    }

    fn hasRunningLiveStudio(self: *const McpServer) bool {
        const sock = agent_bridge.discoverLiveSocket(
            self.allocator,
            self.session.project_dir,
            self.socket_dir_override,
        ) catch return false;
        if (sock) |p| {
            self.allocator.free(p);
            return true;
        }
        return false;
    }

    fn releaseStandaloneGpu(self: *McpServer) void {
        if (self.pipeline_ready) {
            self.pipeline.deinit();
            self.pipeline_ready = false;
        }
        if (self.media) |*m| {
            m.deinit(self.egl_ready);
            self.media = null;
        }
        if (self.egl_ready) {
            self.prog_cache.deinit(true);
            self.egl.deinit();
            self.egl_ready = false;
            self.tex_sources_hash = 0;
        }
    }

    /// Cleanly tears down lazy EGL/GL resources (including GPU `HeadlessDriver`) so `render_4k.run()`
    /// (which calls `eglTerminate` on the shared default surfaceless EGLDisplay) never invalidates
    /// live server handles. Preserves `cpu_app` and desired GPU driver dimensions for lazy re-init.
    fn releaseGpu(self: *McpServer) void {
        self.releaseStandaloneGpu();
        if (self.gpu_driver) |*drv| {
            self.gpu_driver_w = drv.egl.width;
            self.gpu_driver_h = drv.egl.height;
            self.gpu_driver_dpr = drv.dpr;
            if (self.cpu_app) |app| {
                app.passes.releaseGl(true);
            }
            drv.deinit();
            self.gpu_driver = null;
        }
    }

    /// Builds a value-safe `McpHost` backed by `kiln-agent`'s `McpServer` bound to `self`'s live address.
    fn makeHost(self: *McpServer, tools_buf: *[6]agent_bridge.CustomTool) agent_bridge.McpHost {
        tools_buf.* = .{
            .{
                .name = "get_stage",
                .description = "Return the complete current stage.json document plus the catalog of settable parameters with min/max ranges and current values.",
                .input_schema = domain.SCHEMA_GET_STAGE,
                .ctx = self,
                .handler = toolGetStageCb,
            },
            .{
                .name = "snapshot",
                .description = "Return semantic 3D stage & camera telemetry (pose, speed, distance, focus plane, raycasted UI screen bounds & coverage %, CoC, subpixel visibility, keyframe override status, counts) and optionally render a still PNG (film, stage, passes, or headless sound sheet).",
                .input_schema = domain.SCHEMA_SNAPSHOT,
                .ctx = self,
                .handler = toolSnapshotCb,
            },
            .{
                .name = "act",
                .description = "Mutate stage parameters, click-to-focus on the 3D UI plane, create, patch or delete objects, object poses, states, looks, camera keys or cues/markers, edit audio stem/master mix (mute/gain/pan/send/filter/active_take; solo is never persisted), set meta duration/fps, apply presets, switch viewport mode, or orbit the 3D stage camera. Persists atomically to stage.json.",
                .input_schema = domain.SCHEMA_ACT,
                .ctx = self,
                .handler = toolActCb,
            },
            .{
                .name = "seek",
                .description = "Move the deterministic virtual playhead to an exact time, frame index, state_id, keyframe_id, or cue_id.",
                .input_schema = domain.SCHEMA_SEEK,
                .ctx = self,
                .handler = toolSeekCb,
            },
            .{
                .name = "render",
                .description = "Run a deterministic headless still PNG, Film Cut Sheet PNG with optional report_path JSON (mode=cut_sheet), Sound Sheet PNG (mode=sound), audio-only 48 kHz bounce (mode=bounce), or full video export (H.264/HEVC10 MP4 or ProRes 4444 MOV) and optional automatic post-export FFmpeg cue & EBU R128 loudness verification.",
                .input_schema = domain.SCHEMA_RENDER,
                .ctx = self,
                .handler = toolRenderCb,
            },
            .{
                .name = "verify_cues",
                .description = "Independently probe an exported MP4/MOV via FFmpeg against stage.json cues and EBU R128 loudness targets (detecting off-by-one state cuts, silent transitions, fps mismatch, AAC priming drift, and loudness/true-peak violations).",
                .input_schema = domain.SCHEMA_VERIFY_CUES,
                .ctx = self,
                .handler = toolVerifyCuesCb,
            },
        };

        const transport: agent_bridge.Transport = .{ .in_process = .{
            .ctx = self,
            .handle = handleKilnOp,
        } };

        return agent_bridge.McpHost.init(self.allocator, .{
            .server_name = "dolly",
            .server_version = build_options.version,
            .instructions = domain.MCP_INSTRUCTIONS,
            .max_line_bytes = agent_bridge.MAX_LINE_BYTES,
            .transport = transport,
            .custom_tools = tools_buf,
        });
    }

    /// Runs the blocking stdio JSON-RPC 2.0 MCP loop until EOF.
    pub fn runStdio(self: *McpServer) !void {
        const io = safe_fs.defaultIo();
        var stdin_buf: [16 * 1024]u8 = undefined;
        var stdout_buf: [16 * 1024]u8 = undefined;
        var stdin_r = std.Io.File.stdin().readerStreaming(io, &stdin_buf);
        var stdout_w = std.Io.File.stdout().writerStreaming(io, &stdout_buf);
        try self.runStream(&stdin_r.interface, &stdout_w.interface);
    }

    /// Runs the JSON-RPC 2.0 MCP loop over arbitrary streams, re-probing live Studio per request.
    pub fn runStream(self: *McpServer, stdin: *std.Io.Reader, stdout: *std.Io.Writer) !void {
        var line_w: std.Io.Writer.Allocating = .init(self.allocator);
        defer line_w.deinit();
        var resp_w: std.Io.Writer.Allocating = .init(self.allocator);
        defer resp_w.deinit();

        const max_line_bytes: usize = agent_bridge.MAX_LINE_BYTES;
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

    /// Processes a single JSON-RPC 2.0 request line (no trailing `\n` written).
    pub fn handleJsonLine(self: *McpServer, line: []const u8, writer: *std.Io.Writer) !void {
        self.refreshLiveSocket();
        var tools_buf: [6]agent_bridge.CustomTool = undefined;
        var host = self.makeHost(&tools_buf);
        try host.handleJsonLine(line, writer);
    }

    // -----------------------------------------------------------------------
    // Headless `in_process` handler for Kiln's built-in `kiln_*` tools
    // -----------------------------------------------------------------------

    fn ensureHeadlessApp(self: *McpServer) !*studio_app.StudioApp {
        if (self.cpu_app == null) {
            if (self.session.dirty) try self.session.flushSave();
            // Same stage file as the session (a private copy under `--record`), never a fresh
            // `<project_dir>/stage.json`.
            const app = try studio_app.StudioApp.initWithStagePath(self.allocator, self.session.project_dir, self.session.stage_path);
            app.deterministic_headless = true;
            app.loupe_in_film_aspect = true;
            app.live_mix.async_enabled = false;
            self.cpu_app = app;
        }
        return self.cpu_app.?;
    }

    /// Returns the plain `--headless` driver: Kiln's `CpuDriver` wrapped so every semantic rebuild
    /// re-emits `stage.camera_focus` / `stage.loupe` (see `agent_bridge.CpuStudioDriver`).
    fn ensureCpuDriver(self: *McpServer) !agent_bridge.CpuStudioDriver {
        if (self.cpu_driver == null) {
            const app = try self.ensureHeadlessApp();
            // Construct `cpu_driver` in its final field storage BEFORE `stepOne()` so
            // `app.sem_ptr` (captured in `layoutCb`) never dangles into a returned stack frame!
            self.cpu_driver = try kiln.headless.cpu_driver.CpuDriver.init(self.allocator, .{
                .width = 1600,
                .height = 960,
                .dpr = 1.0,
            }, STUDIO_ATLAS, app.callbacks());
            errdefer {
                self.cpu_driver.?.deinit();
                self.cpu_driver = null;
            }
            self.cpu_driver.?.setPolicyGate(studio_app.StudioApp.policyAllowCb, app);
            var first = agent_bridge.CpuStudioDriver.init(&self.cpu_driver.?, app);
            first.stepOne();
        }
        return agent_bridge.CpuStudioDriver.init(&self.cpu_driver.?, self.cpu_app.?);
    }

    /// Records a `--gpu` driver init failure and says so on stderr. Latched (never retried) only
    /// when the driver has never started; after a successful start, the failure covers this
    /// call and the next call retries.
    fn latchGpuInitFailure(self: *McpServer, err: anyerror) void {
        if (self.gpu_driver_started) {
            if (self.gpu_retry_error == null) std.log.warn(
                "dolly mcp --headless --gpu: GPU driver re-init failed ({s}); falling back to the CPU driver for this call and retrying on the next one.",
                .{@errorName(err)},
            );
            self.gpu_retry_error = err;
            return;
        }
        if (self.gpu_init_error != null) return;
        self.gpu_init_error = err;
        std.log.warn(
            "dolly mcp --headless --gpu: GPU driver init failed ({s}); kiln_* semantic tools continue on the CPU driver and PNG capture answers capture_unsupported.",
            .{@errorName(err)},
        );
    }

    fn ensureGpuDriver(self: *McpServer) !*kiln.headless.driver.HeadlessDriver {
        if (self.gpu_driver == null) {
            if (self.gpu_init_error != null) return error.HeadlessGpuInitFailed;
            // Release any standalone EGL context before HeadlessDriver creates its own EGL/CGL context.
            if (self.egl_ready) self.releaseStandaloneGpu();
            const app = try self.ensureHeadlessApp();
            const out_dir = try std.Io.Dir.path.join(self.allocator, &.{ self.session.project_dir, "out" });
            defer self.allocator.free(out_dir);
            try safe_fs.ensureDirPath(out_dir);

            gl_mod.preferSyncSoftwareJit();
            // Construct `gpu_driver` in its final field storage BEFORE `stepOne()`.
            self.gpu_driver = self.initHeadlessGpuDriver(app, out_dir) catch |err| {
                if (err == error.OutOfMemory) return err;
                self.latchGpuInitFailure(err);
                return error.HeadlessGpuInitFailed;
            };
            errdefer {
                app.passes.releaseGl(true);
                self.gpu_driver.?.deinit();
                self.gpu_driver = null;
            }
            self.gpu_driver.?.setPolicyGate(studio_app.StudioApp.policyAllowCb, app);
            self.gpu_driver.?.stepOne();
            self.gpu_driver_started = true;
            self.gpu_retry_error = null;
        }
        return &self.gpu_driver.?;
    }

    fn initHeadlessGpuDriver(self: *McpServer, app: *studio_app.StudioApp, out_dir: []const u8) !kiln.headless.driver.HeadlessDriver {
        if (self.test_fail_gpu_init) return error.EglNoDisplay;
        return kiln.headless.driver.HeadlessDriver.init(self.allocator, .{
            .width = self.gpu_driver_w,
            .height = self.gpu_driver_h,
            .dpr = self.gpu_driver_dpr,
            .max_elements = 4096,
            .output_dir = out_dir,
        }, STUDIO_ATLAS, app.callbacks());
    }

    fn handleKilnOp(raw: *anyopaque, line: []const u8, writer: *std.Io.Writer) anyerror!void {
        const self: *McpServer = @ptrCast(@alignCast(raw));
        if (self.live_socket_path) |sock| {
            const trimmed = std.mem.trimEnd(u8, line, "\r\n");
            const resp = agent_bridge.sendSocketLine(self.allocator, sock, trimmed, self.socket_timeout_ms) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                try writeSocketErrJson(writer, err);
                try writer.writeByte('\n');
                return;
            };
            defer self.allocator.free(resp);
            try writer.writeAll(resp);
            if (!std.mem.endsWith(u8, resp, "\n")) try writer.writeByte('\n');
            return;
        }
        // Buffer the in-process answer so a thrown error never follows a partial write, and answer
        // thrown errors with the same `{"ok":false,"error":"<Name>"}` line live Studio's socket sends.
        var buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer buf.deinit();
        self.handleInProcessKilnOp(line, &buf.writer) catch |err| {
            try writer.print("{{\"ok\":false,\"error\":\"{s}\"}}\n", .{@errorName(err)});
            return;
        };
        try writer.writeAll(buf.written());
    }

    fn flushHeadlessAppSave(
        self: *McpServer,
        app: *studio_app.StudioApp,
        is_act: bool,
        batch_closed: *bool,
    ) !void {
        if (!app.session.dirty) return;
        app.session.flushSave() catch |err| {
            if (is_act and !batch_closed.*) {
                _ = app.rollbackAgentBatch();
                app.session.dirty = false;
                batch_closed.* = true;
            }
            return err;
        };
        _ = self.session.pollExternalReload();
    }

    fn handleInProcessKilnOp(self: *McpServer, line: []const u8, writer: *std.Io.Writer) anyerror!void {
        var is_act = false;
        var wants_png = false;
        {
            var p = std.json.parseFromSlice(std.json.Value, self.allocator, line, .{}) catch null;
            defer if (p) |*pp| pp.deinit();
            if (p) |pp| {
                if (pp.value == .object) {
                    const op = domain.getStr(pp.value.object, "op") orelse "";
                    is_act = std.mem.eql(u8, op, "act");
                    // Kiln captures only for a non-empty string `png` on `snapshot` / `export_frame`.
                    const png = domain.getStr(pp.value.object, "png") orelse "";
                    wants_png = png.len > 0 and (std.mem.eql(u8, op, "snapshot") or std.mem.eql(u8, op, "export_frame"));
                }
            }
        }
        if (is_act and self.attach_mode == .headless and self.hasRunningLiveStudio()) {
            try writer.writeAll("{\"ok\":false,\"error\":\"live_studio_running\",\"reason\":\"headless_mutation_blocked_while_studio_open\"}\n");
            return;
        }
        if (self.attach_mode == .attach and self.live_socket_path == null) {
            try writer.writeAll("{\"ok\":false,\"error\":\"NoLiveStudioSocket\"}\n");
            return;
        }

        if (self.session.dirty) try self.session.flushSave();
        const gpu_drv: ?*kiln.headless.driver.HeadlessDriver = if (self.headless_gpu and self.gpu_init_error == null)
            self.ensureGpuDriver() catch |err| switch (err) {
                error.HeadlessGpuInitFailed => null,
                else => return err,
            }
        else
            null;
        if (gpu_drv) |drv| {
            const app = self.cpu_app.?;
            _ = app.session.pollExternalReload();
            app.vp.seekTo(self.playhead_sec);
            app.vp.mode = self.mode;
            app.vp.loupe_enabled = self.loupe.enabled;
            app.vp.loupe_uv = self.loupe.uv;
            drv.renderCurrent();

            if (is_act) app.beginAgentBatch("Studio action");
            var batch_closed = !is_act;
            defer if (!batch_closed) {
                _ = app.rollbackAgentBatch();
            };

            if (is_act) {
                const ok = try agent_bridge.executeKilnActWithAutoScroll(
                    self.allocator,
                    app,
                    drv,
                    line,
                    writer,
                );
                if (!ok) {
                    _ = app.rollbackAgentBatch();
                    batch_closed = true;
                } else {
                    try self.flushHeadlessAppSave(app, true, &batch_closed);
                    app.endAgentBatch();
                    batch_closed = true;
                }
            } else {
                try drv.handleCommandJson(line, writer);
                try self.flushHeadlessAppSave(app, false, &batch_closed);
            }

            self.gpu_driver_w = drv.egl.width;
            self.gpu_driver_h = drv.egl.height;
            self.gpu_driver_dpr = drv.dpr;
            self.playhead_sec = app.vp.playhead_sec;
            self.mode = app.vp.mode;
            self.loupe = .{
                .enabled = app.vp.loupe_enabled,
                .uv = app.vp.loupe_uv,
            };
            return;
        }

        // `--gpu` driver init failed (latched, or this call's re-init): PNG ops say why instead of
        // a bare `capture_unsupported`.
        const gpu_err: ?anyerror = if (self.gpu_init_error != null)
            self.gpu_init_error
        else if (self.headless_gpu)
            self.gpu_retry_error
        else
            null;
        if (gpu_err) |gerr| {
            if (wants_png) {
                try writer.print(
                    "{{\"ok\":false,\"error\":\"capture_unsupported\",\"reason\":\"gpu_init_failed:{s}\"}}\n",
                    .{@errorName(gerr)},
                );
                return;
            }
        }

        var drv = try self.ensureCpuDriver();
        const app = self.cpu_app.?;
        _ = app.session.pollExternalReload();
        app.vp.seekTo(self.playhead_sec);
        app.vp.mode = self.mode;
        app.vp.loupe_enabled = self.loupe.enabled;
        app.vp.loupe_uv = self.loupe.uv;
        drv.renderCurrent();

        if (is_act) app.beginAgentBatch("Studio action");
        var batch_closed = !is_act;
        defer if (!batch_closed) {
            _ = app.rollbackAgentBatch();
        };

        if (is_act) {
            const ok = try agent_bridge.executeKilnActWithAutoScroll(
                self.allocator,
                app,
                &drv,
                line,
                writer,
            );
            if (!ok) {
                _ = app.rollbackAgentBatch();
                batch_closed = true;
            } else {
                try self.flushHeadlessAppSave(app, true, &batch_closed);
                app.endAgentBatch();
                batch_closed = true;
            }
        } else {
            try drv.handleCommandJson(line, writer);
            try self.flushHeadlessAppSave(app, false, &batch_closed);
        }

        self.playhead_sec = app.vp.playhead_sec;
        self.mode = app.vp.mode;
        self.loupe = .{
            .enabled = app.vp.loupe_enabled,
            .uv = app.vp.loupe_uv,
        };
    }

    // -----------------------------------------------------------------------
    // Dolly CustomTool callbacks (live socket forwarding OR headless execution)
    // -----------------------------------------------------------------------

    fn forwardDollySocketOp(
        self: *McpServer,
        op: []const u8,
        args_json: []const u8,
        out: *std.Io.Writer,
    ) !void {
        const sock = self.live_socket_path orelse return error.NoLiveStudioSocket;
        const trimmed_args = std.mem.trim(u8, args_json, " \t\r\n");
        const args_obj = if (trimmed_args.len > 0) trimmed_args else "{}";
        const req = try std.fmt.allocPrint(self.allocator, "{{\"op\":\"{s}\",\"args\":{s}}}", .{ op, args_obj });
        defer self.allocator.free(req);

        const resp = agent_bridge.sendSocketLine(self.allocator, sock, req, self.socket_timeout_ms) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try writeSocketErrJson(out, err);
            return;
        };
        defer self.allocator.free(resp);
        try out.writeAll(resp);
    }

    fn parseArgsObject(self: *McpServer, args_json: []const u8) !?std.json.Parsed(std.json.Value) {
        const trimmed = std.mem.trim(u8, args_json, " \t\r\n");
        if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "{}")) return null;
        return try std.json.parseFromSlice(std.json.Value, self.allocator, trimmed, .{});
    }

    fn toolGetStageCb(ctx: ?*anyopaque, _: std.mem.Allocator, args_json: []const u8, out: *std.Io.Writer) anyerror!void {
        const self: *McpServer = @ptrCast(@alignCast(ctx orelse return error.MissingContext));
        if (self.live_socket_path != null) {
            return self.forwardDollySocketOp("dolly_get_stage", args_json, out);
        }
        if (self.attach_mode == .attach) {
            try writeToolErrJson(out, "NoLiveStudioSocket");
            return;
        }
        _ = self.session.pollExternalReload();
        domain.writeGetStageJson(&self.session, out) catch |err| {
            try writeToolErrJson(out, @errorName(err));
        };
    }

    fn toolSnapshotCb(ctx: ?*anyopaque, _: std.mem.Allocator, args_json: []const u8, out: *std.Io.Writer) anyerror!void {
        const self: *McpServer = @ptrCast(@alignCast(ctx orelse return error.MissingContext));
        var parsed_opt = self.parseArgsObject(args_json) catch {
            try writeToolErrJson(out, "InvalidArguments");
            return;
        };
        defer if (parsed_opt) |*p| p.deinit();
        const args: ?std.json.ObjectMap = if (parsed_opt) |p| switch (p.value) {
            .object => |o| o,
            else => null,
        } else null;

        // In live-attach mode, render Sound Sheet locally (CPU-only) after flushing live Studio,
        // and forward all other snapshots straight to live Studio's authoritative session + GL context.
        // Resolve relative `png_path` against this MCP server's CWD before forwarding so `docs/mcp.md`
        // holds even if Studio was launched from a different working directory.
        if (self.live_socket_path != null) {
            const is_sound = if (domain.getStr(args, "mode")) |ms| std.mem.eql(u8, ms, "sound") else false;
            if (!(is_sound and domain.getStr(args, "png_path") != null)) {
                if (domain.getStr(args, "png_path")) |rel_png| {
                    if (!std.Io.Dir.path.isAbsolute(rel_png)) {
                        const abs_args = self.rewriteArgsWithAbsolutePngPath(args.?, rel_png) catch null;
                        defer if (abs_args) |a| self.allocator.free(a);
                        if (abs_args) |a| {
                            return self.forwardDollySocketOp("dolly_snapshot", a, out);
                        }
                    }
                }
                return self.forwardDollySocketOp("dolly_snapshot", args_json, out);
            }
            // Sound-sheet snapshot only needs flushed stage.json, not an exclusive video export lock.
            _ = self.prepareLiveRenderQuiet();
            _ = self.session.pollExternalReload();
        } else {
            if (self.attach_mode == .attach) {
                try writeToolErrJson(out, "NoLiveStudioSocket");
                return;
            }
            _ = self.session.pollExternalReload();
        }

        self.toolSnapshotHeadless(args, out) catch |err| {
            try writeToolErrJson(out, @errorName(err));
        };
    }

    fn rewriteArgsWithAbsolutePngPath(self: *McpServer, orig: std.json.ObjectMap, rel_png: []const u8) ![]u8 {
        const io = safe_fs.defaultIo();
        const cwd_abs = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", self.allocator);
        defer self.allocator.free(cwd_abs);
        const abs_png = try std.Io.Dir.path.join(self.allocator, &.{ cwd_abs, rel_png });
        defer self.allocator.free(abs_png);

        var out: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer out.deinit();
        try out.writer.writeByte('{');
        var first = true;
        var it = orig.iterator();
        while (it.next()) |entry| {
            if (!first) try out.writer.writeByte(',');
            first = false;
            try std.json.Stringify.encodeJsonString(entry.key_ptr.*, .{}, &out.writer);
            try out.writer.writeByte(':');
            if (std.mem.eql(u8, entry.key_ptr.*, "png_path")) {
                try std.json.Stringify.encodeJsonString(abs_png, .{}, &out.writer);
            } else {
                try std.json.Stringify.value(entry.value_ptr.*, .{}, &out.writer);
            }
        }
        try out.writer.writeByte('}');
        return try out.toOwnedSlice();
    }

    fn toolActCb(ctx: ?*anyopaque, _: std.mem.Allocator, args_json: []const u8, out: *std.Io.Writer) anyerror!void {
        const self: *McpServer = @ptrCast(@alignCast(ctx orelse return error.MissingContext));
        if (self.live_socket_path != null) {
            return self.forwardDollySocketOp("dolly_act", args_json, out);
        }
        if (self.attach_mode == .attach) {
            try writeToolErrJson(out, "NoLiveStudioSocket");
            return;
        }
        if (self.attach_mode == .headless and self.hasRunningLiveStudio()) {
            try out.writeAll("{\"ok\":false,\"error\":\"live_studio_running\",\"reason\":\"headless_mutation_blocked_while_studio_open\"}");
            return;
        }

        _ = self.session.pollExternalReload();
        var parsed_opt = self.parseArgsObject(args_json) catch {
            try writeToolErrJson(out, "InvalidArguments");
            return;
        };
        defer if (parsed_opt) |*p| p.deinit();
        const args: ?std.json.ObjectMap = if (parsed_opt) |p| switch (p.value) {
            .object => |o| o,
            else => null,
        } else null;

        const res = domain.executeAct(
            self.allocator,
            &self.session,
            self.playhead_sec,
            &self.mode,
            &self.stage_cam,
            &self.loupe,
            args,
            false,
        ) catch |err| {
            try writeToolErrJson(out, @errorName(err));
            return;
        };
        if (res.focus_uv) |uv| {
            self.loupe.uv = uv;
        }
        try domain.writeTelemetryJsonFull(&self.session, self.playhead_sec, self.mode, self.loupe, null, 0.0, res.warning, out);
    }

    fn toolSeekCb(ctx: ?*anyopaque, _: std.mem.Allocator, args_json: []const u8, out: *std.Io.Writer) anyerror!void {
        const self: *McpServer = @ptrCast(@alignCast(ctx orelse return error.MissingContext));
        if (self.live_socket_path != null) {
            return self.forwardDollySocketOp("dolly_seek", args_json, out);
        }
        if (self.attach_mode == .attach) {
            try writeToolErrJson(out, "NoLiveStudioSocket");
            return;
        }

        _ = self.session.pollExternalReload();
        var parsed_opt = self.parseArgsObject(args_json) catch {
            try writeToolErrJson(out, "InvalidArguments");
            return;
        };
        defer if (parsed_opt) |*p| p.deinit();
        const args: ?std.json.ObjectMap = if (parsed_opt) |p| switch (p.value) {
            .object => |o| o,
            else => null,
        } else null;

        self.playhead_sec = domain.resolveSeekTarget(&self.session, args) catch |err| {
            try writeToolErrJson(out, @errorName(err));
            return;
        };
        try domain.writeTelemetryJsonFull(&self.session, self.playhead_sec, self.mode, self.loupe, null, 0.0, null, out);
    }

    fn toolRenderCb(ctx: ?*anyopaque, _: std.mem.Allocator, args_json: []const u8, out: *std.Io.Writer) anyerror!void {
        const self: *McpServer = @ptrCast(@alignCast(ctx orelse return error.MissingContext));
        var parsed_opt = self.parseArgsObject(args_json) catch {
            try writeToolErrJson(out, "InvalidArguments");
            return;
        };
        defer if (parsed_opt) |*p| p.deinit();
        const args: ?std.json.ObjectMap = if (parsed_opt) |p| switch (p.value) {
            .object => |o| o,
            else => null,
        } else null;

        var reserved_live = false;
        var prepared_stage_path: ?[]u8 = null;
        defer {
            if (reserved_live) self.finishLiveRenderQuiet();
            if (prepared_stage_path) |sp| {
                std.Io.Dir.cwd().deleteFile(safe_fs.defaultIo(), sp) catch {};
                self.allocator.free(sp);
            }
        }
        if (self.live_socket_path != null) {
            // Ask live Studio to check active exports, reserve the export lock, and write a frozen
            // stage snapshot so rendering & cue verification target one immutable revision while
            // preventing Studio or a second MCP client from racing on `audio/master.wav`.
            if (!try self.prepareLiveRender(out, &prepared_stage_path)) return;
            reserved_live = true;
            _ = self.session.pollExternalReload();
        } else {
            _ = self.session.pollExternalReload();
        }

        self.toolRenderHeadless(args, prepared_stage_path, out) catch |err| {
            try writeToolErrJson(out, @errorName(err));
        };
    }

    fn toolVerifyCuesCb(ctx: ?*anyopaque, _: std.mem.Allocator, args_json: []const u8, out: *std.Io.Writer) anyerror!void {
        const self: *McpServer = @ptrCast(@alignCast(ctx orelse return error.MissingContext));
        var parsed_opt = self.parseArgsObject(args_json) catch {
            try writeToolErrJson(out, "InvalidArguments");
            return;
        };
        defer if (parsed_opt) |*p| p.deinit();
        const args: ?std.json.ObjectMap = if (parsed_opt) |p| switch (p.value) {
            .object => |o| o,
            else => null,
        } else null;

        if (self.live_socket_path != null) {
            // Best-effort read-only flush of stage.json from live Studio (without claiming export lock).
            _ = self.prepareLiveRenderQuiet();
        }
        _ = self.session.pollExternalReload();

        self.toolVerifyCuesHeadless(args, out) catch |err| {
            try writeToolErrJson(out, @errorName(err));
        };
    }

    fn prepareLiveRender(self: *McpServer, out: *std.Io.Writer, out_stage_path: *?[]u8) !bool {
        const sock = self.live_socket_path orelse return true;
        const resp = agent_bridge.sendSocketLine(self.allocator, sock, "{\"op\":\"dolly_prepare_render\",\"reserve\":true}", self.socket_timeout_ms) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try writeSocketErrJson(out, err);
            return false;
        };
        defer self.allocator.free(resp);
        if (std.mem.find(u8, resp, "\"ok\":true") == null) {
            try out.writeAll(resp);
            return false;
        }
        self.applyPreparedMeta(resp);
        if (std.json.parseFromSlice(std.json.Value, self.allocator, resp, .{})) |parsed| {
            defer parsed.deinit();
            if (parsed.value == .object) {
                if (domain.getStr(parsed.value.object, "stage_path")) |sp| {
                    out_stage_path.* = self.allocator.dupe(u8, sp) catch null;
                }
            }
        } else |_| {}
        return true;
    }

    fn finishLiveRenderQuiet(self: *McpServer) void {
        const sock = self.live_socket_path orelse return;
        const resp = agent_bridge.sendSocketLine(self.allocator, sock, "{\"op\":\"dolly_finish_render\"}", self.socket_timeout_ms) catch return;
        self.allocator.free(resp);
    }

    fn prepareLiveRenderQuiet(self: *McpServer) bool {
        const sock = self.live_socket_path orelse return true;
        const resp = agent_bridge.sendSocketLine(self.allocator, sock, "{\"op\":\"dolly_prepare_render\",\"reserve\":false}", self.socket_timeout_ms) catch return false;
        defer self.allocator.free(resp);
        if (std.mem.find(u8, resp, "\"ok\":true") == null) return false;
        self.applyPreparedMeta(resp);
        return true;
    }

    fn applyPreparedMeta(self: *McpServer, resp_json: []const u8) void {
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, resp_json, .{}) catch return;
        defer parsed.deinit();
        const obj = switch (parsed.value) {
            .object => |o| o,
            else => return,
        };
        if (domain.getFloat(obj, "playhead_sec")) |t| self.playhead_sec = t;
        if (domain.getStr(obj, "mode")) |m| {
            if (domain.parseMode(m)) |pm| self.mode = pm else |_| {}
        }
    }

    // -----------------------------------------------------------------------
    // Headless tool implementations (lazy GPU + audio bounce + render + cues)
    // -----------------------------------------------------------------------

    fn toolSnapshotHeadless(self: *McpServer, args: ?std.json.ObjectMap, writer: *std.Io.Writer) !void {
        var req_mode = self.mode;
        var sound_sheet = false;
        if (domain.getStr(args, "mode")) |ms| {
            if (std.mem.eql(u8, ms, "sound")) {
                sound_sheet = true;
            } else {
                req_mode = try domain.parseMode(ms);
            }
        }

        var snapshot_media: ?*const video_source.SceneMediaSet = null;
        var rendered_png: ?[]const u8 = null;
        var render_ms: f64 = 0.0;

        if (domain.getStr(args, "png_path")) |png_path| {
            var timer = safe_fs.Timer.start();
            if (sound_sheet) {
                var bounced = try audio_mixer.bounce(self.allocator, &self.session.current, self.session.project_dir, self.session.plane_aspect, null);
                defer bounced.deinit(self.allocator);
                try audio_mixer.renderSoundSheet(self.allocator, &self.session.current, &bounced, png_path);
            } else {
                const w = try domain.getClampedU32(args, "width", 1280, 160, 3840);
                const h = try domain.getClampedU32(args, "height", 720, 90, 2160);
                const taps = try domain.getClampedU32(args, "dof_taps", 64, 1, 256);
                if (self.gpu_driver) |*drv| {
                    // Reuse `HeadlessDriver`'s already-current EGL/CGL context rather than creating
                    // a competing second EGL display.
                    const app = self.cpu_app.?;
                    _ = app.session.pollExternalReload();
                    app.vp.seekTo(self.playhead_sec);
                    // A full Studio UI frame is only needed to (re)build the viewport pipeline and
                    // state media: skip it when both are current, but still reload after a stage
                    // edit or a `capture` that replaced the frame files (new revision / sources hash).
                    const media_current = app.vp.pipeline_ready and app.vp.media != null and
                        app.vp.loaded_revision == app.session.revision and
                        app.vp.loaded_sources_hash == app.session.sources_hash;
                    if (!media_current) drv.renderCurrent();
                    if (!app.vp.pipeline_ready or app.vp.media == null) return error.HeadlessGpuNotReady;
                    const prev_w = app.vp.pipeline.width;
                    const prev_h = app.vp.pipeline.height;
                    const resized = prev_w != w or prev_h != h;
                    if (resized) try app.vp.pipeline.resize(w, h);
                    defer {
                        if (resized and prev_w > 0 and prev_h > 0) {
                            app.vp.pipeline.resize(prev_w, prev_h) catch {};
                        }
                        app.vp.content_epoch +%= 1;
                        kiln.gfx.gl.c.glBindFramebuffer(kiln.gfx.gl.c.GL_FRAMEBUFFER, drv.egl.fbo);
                    }
                    snapshot_media = &app.vp.media.?;
                    const eval = domain.evalWithMedia(&self.session, self.playhead_sec, snapshot_media);
                    if (app.vp.media) |*m| {
                        try m.updateForEval(&self.session.current, &eval);
                    }
                    const out = app.vp.pipeline.renderSceneWithStageCam(
                        &self.session.current,
                        &eval,
                        &app.vp.media.?,
                        req_mode,
                        .{ .dof_taps = taps },
                        false,
                        self.stage_cam,
                    );
                    try kiln.headless.png.captureFramebufferPng(self.allocator, out.fbo, @intCast(w), @intCast(h), png_path);
                } else {
                    try self.ensureGpu(w, h);
                    snapshot_media = &self.media.?;
                    const eval = domain.evalWithMedia(&self.session, self.playhead_sec, snapshot_media);
                    if (self.media) |*m| {
                        try m.updateForEval(&self.session.current, &eval);
                    }
                    const out = self.pipeline.renderSceneWithStageCam(
                        &self.session.current,
                        &eval,
                        &self.media.?,
                        req_mode,
                        .{ .dof_taps = taps },
                        false,
                        self.stage_cam,
                    );
                    try kiln.headless.png.captureFramebufferPng(self.allocator, out.fbo, @intCast(w), @intCast(h), png_path);
                }
            }
            render_ms = timer.readMs();
            rendered_png = png_path;
        }

        try domain.writeTelemetryWithMedia(&self.session, self.playhead_sec, req_mode, self.loupe, rendered_png, render_ms, null, snapshot_media, writer);
    }

    fn toolRenderHeadless(self: *McpServer, args: ?std.json.ObjectMap, frozen_stage_path: ?[]const u8, writer: *std.Io.Writer) !void {
        const out_path = domain.getStr(args, "out_path") orelse return error.MissingOutPath;
        const write_stems: bool = domain.getBool(args, "stems") orelse false;

        if (domain.getStr(args, "mode")) |m| {
            if (std.mem.eql(u8, m, "cut_sheet")) {
                var frozen = if (frozen_stage_path) |path| try stage_mod.loadFromFile(self.allocator, path) else null;
                defer if (frozen) |*loaded| loaded.deinit();
                const stage = if (frozen) |*loaded| loaded.stage() else &self.session.current;
                const opts = cut_sheet.CutSheetOptions{
                    .out_path = out_path,
                    .report_path = domain.getStr(args, "report_path"),
                    .tile_width = try domain.getClampedU32(args, "width", 480, 160, 7680),
                    .tile_height = try domain.getClampedU32(args, "height", 270, 64, 4320),
                    .max_tiles = try domain.getClampedU32(args, "max_tiles", 16, 1, 64),
                    .dof_taps = try domain.getClampedU32(args, "dof_taps", 32, 1, 256),
                };
                self.releaseGpu();
                try cut_sheet.renderCutSheet(self.allocator, self.session.project_dir, stage, opts);
                try std.json.Stringify.value(.{ .ok = true, .mode = "cut_sheet", .out_path = out_path, .report_path = opts.report_path }, .{ .emit_null_optional_fields = false }, writer);
                return;
            }
            if (std.mem.eql(u8, m, "sound")) {
                if (self.live_socket_path == null) try self.session.flushSave();
                var timer = safe_fs.Timer.start();
                var bounced = try audio_mixer.bounce(self.allocator, &self.session.current, self.session.project_dir, self.session.plane_aspect, null);
                defer bounced.deinit(self.allocator);
                try audio_mixer.renderSoundSheet(self.allocator, &self.session.current, &bounced, out_path);
                const ms = timer.readMs();
                try writer.print("{{\"ok\":true,\"mode\":\"sound\",\"out_path\":{f},\"elapsed_ms\":{d:.2},\"audio_report\":", .{ std.json.fmt(out_path, .{}), ms });
                try std.json.Stringify.value(bounced.report, .{ .emit_null_optional_fields = false }, writer);
                try writer.writeByte('}');
                return;
            }
            if (std.mem.eql(u8, m, "bounce")) {
                if (self.live_socket_path == null) try self.session.flushSave();
                var timer = safe_fs.Timer.start();
                const out_dir = std.Io.Dir.path.dirname(out_path) orelse ".";
                const prev_rep = try std.Io.Dir.path.join(self.allocator, &.{ out_dir, "report.json" });
                defer self.allocator.free(prev_rep);
                var bounced = try audio_mixer.bounce(self.allocator, &self.session.current, self.session.project_dir, self.session.plane_aspect, prev_rep);
                defer bounced.deinit(self.allocator);
                const master_path = try audio_mixer.writeBounceOutputs(self.allocator, &bounced, out_dir, out_path, write_stems);
                defer self.allocator.free(master_path);
                const ms = timer.readMs();
                try writer.print("{{\"ok\":true,\"mode\":\"bounce\",\"out_path\":{f},\"elapsed_ms\":{d:.2},\"audio_report\":", .{ std.json.fmt(master_path, .{}), ms });
                try std.json.Stringify.value(bounced.report, .{ .emit_null_optional_fields = false }, writer);
                try writer.writeByte('}');
                return;
            }
        }

        const w: ?u32 = if (domain.hasKey(args, "width")) try domain.getClampedU32(args, "width", 1920, 64, 7680) else null;
        const h: ?u32 = if (domain.hasKey(args, "height")) try domain.getClampedU32(args, "height", 1080, 64, 4320) else null;
        const mode: pipe_mod.RenderMode = if (domain.getStr(args, "mode")) |m| try domain.parseMode(m) else self.mode;
        const still_sec: ?f64 = domain.getFloat(args, "still_sec");
        const still_frame: ?u64 = if (domain.hasKey(args, "frame")) blk: {
            const fi = domain.getInt(args, "frame") orelse return error.InvalidArgument;
            if (fi < 0) return error.InvalidArgument;
            break :blk @intCast(fi);
        } else null;
        const frame_range: ?render_4k.FrameRange = if (domain.hasKey(args, "frame_start") or domain.hasKey(args, "frame_end")) blk: {
            if (still_sec != null or still_frame != null) return error.InvalidArgument;
            const fs: u64 = if (domain.hasKey(args, "frame_start")) b2: {
                const v = domain.getInt(args, "frame_start") orelse return error.InvalidArgument;
                if (v < 0) return error.InvalidArgument;
                break :b2 @intCast(v);
            } else 0;
            const fe: ?u64 = if (domain.hasKey(args, "frame_end")) b3: {
                const v = domain.getInt(args, "frame_end") orelse return error.InvalidArgument;
                if (v <= 0) return error.InvalidArgument;
                break :b3 @intCast(v);
            } else null;
            if (fe) |e| {
                if (fs >= e) return error.InvalidArgument;
            }
            break :blk .{ .start = fs, .end = fe };
        } else null;
        const dof_taps = try domain.getClampedU32(args, "dof_taps", 256, 1, 256);
        const transparent: bool = domain.getBool(args, "transparent") orelse false;
        const codec: render_4k.VideoCodec = if (domain.getStr(args, "codec")) |c|
            (if (std.mem.eql(u8, c, "prores4444"))
                .prores4444
            else if (std.mem.eql(u8, c, "hevc10"))
                .hevc10
            else if (std.mem.eql(u8, c, "h264"))
                .h264
            else
                return error.InvalidCodec)
        else
            .h264;
        const explicit_verify = domain.getBool(args, "verify_cues");

        if (self.live_socket_path == null) try self.session.flushSave();
        // Freeze a snapshot of the exact stage revision so rendering and post-export verification
        // always describe the exact same stage even if `stage.json` is edited mid-export.
        var local_snap_path: ?[]u8 = null;
        defer if (local_snap_path) |sp| {
            std.Io.Dir.cwd().deleteFile(safe_fs.defaultIo(), sp) catch {};
            self.allocator.free(sp);
        };
        const stage_file_for_render: ?[]const u8 = if (frozen_stage_path) |sp| sp else blk: {
            const out_dir = try std.Io.Dir.path.join(self.allocator, &.{ self.session.project_dir, "out" });
            defer self.allocator.free(out_dir);
            try safe_fs.ensureDirPath(out_dir);
            const snap = try std.Io.Dir.path.join(self.allocator, &.{ out_dir, ".mcp-export-stage.json" });
            errdefer self.allocator.free(snap);
            const snap_bytes = try stage_mod.serializeAlloc(self.allocator, &self.session.current);
            defer self.allocator.free(snap_bytes);
            try stage_mod.writeBytesAtomic(snap, snap_bytes);
            local_snap_path = snap;
            break :blk snap;
        };
        // Release our lazy EGL context before `render_4k.run` owns/terminates the default EGLDisplay.
        self.releaseGpu();

        const summary = try render_4k.run(self.allocator, .{
            .project_dir = self.session.project_dir,
            .out_path = out_path,
            .width = w,
            .height = h,
            .mode = mode,
            .dof_taps = dof_taps,
            .still_sec = still_sec,
            .still_frame = still_frame,
            .frame_range = frame_range,
            .codec = codec,
            .transparent = transparent,
            .write_stems = write_stems,
            .stage_path = stage_file_for_render,
        });

        const is_still = still_sec != null or still_frame != null;
        try writer.print(
            "{{\"ok\":true,\"out_path\":{f},\"width\":{d},\"height\":{d},\"frames\":{d},\"elapsed_ms\":{d:.2},\"gpu\":{f}",
            .{
                std.json.fmt(out_path, .{}),
                summary.width,
                summary.height,
                summary.frames_rendered,
                summary.elapsed_ms,
                std.json.fmt(summary.gpuRenderer(), .{}),
            },
        );

        if (!is_still) {
            var verify_loaded: ?stage_mod.LoadedStage = if (stage_file_for_render) |sf|
                stage_mod.loadFromFile(self.allocator, sf) catch null
            else
                null;
            defer if (verify_loaded) |*vl| vl.deinit();
            const verify_stage: *const stage_mod.Stage = if (verify_loaded) |*vl| vl.stage() else &self.session.current;
            const should_verify = if (explicit_verify) |ev|
                ev
            else
                (verify_stage.cues.len > 0 or verify_stage.states.len > 1 or verify_stage.audio != null);
            if (should_verify) {
                const vr: render_4k.ResolvedFrameRange = render_4k.resolveFrameRange(frame_range, verify_stage.totalFrames()) catch .{ .start = 0, .end = verify_stage.totalFrames() };
                if (verify_cues.verifyMediaRange(self.allocator, verify_stage, out_path, vr.start, vr.end)) |rep_val| {
                    var rep = rep_val;
                    defer rep.deinit(self.allocator);
                    try writer.writeAll(",\"cue_verification\":");
                    try std.json.Stringify.value(rep, .{}, writer);
                } else |err| {
                    try writer.print(",\"cue_verification\":{{\"ok\":false,\"error\":\"{s}\"}}", .{@errorName(err)});
                }
            }
        }
        try writer.writeByte('}');
    }

    fn toolVerifyCuesHeadless(self: *McpServer, args: ?std.json.ObjectMap, writer: *std.Io.Writer) !void {
        const media_path = domain.getStr(args, "media_path") orelse return error.MissingMediaPath;
        var rep = try verify_cues.verifyMedia(self.allocator, &self.session.current, media_path);
        defer rep.deinit(self.allocator);

        if (domain.getStr(args, "report_path")) |rp| {
            try rep.saveAtomic(self.allocator, rp);
        }
        try std.json.Stringify.value(rep, .{}, writer);
    }

    fn ensureGpu(self: *McpServer, w: u32, h: u32) !void {
        if (!self.egl_ready) {
            gl_mod.preferSyncSoftwareJit();
            self.egl = try kiln.headless.egl.EglHeadless.init(.{ .width = 16, .height = 16, .format = .rgba8 });
            self.caps = gl_mod.GlCaps.queryLive();
            self.prog_cache = kiln.gfx.shaders.ProgramCache.init(self.allocator, kiln.gfx.gl.GlCaps.probe());
            self.egl_ready = true;
        }
        if (!self.pipeline_ready) {
            self.pipeline = try pipe_mod.Pipeline.initWithCache(self.caps, &self.prog_cache, w, h);
            self.pipeline_ready = true;
        } else if (self.pipeline.width != w or self.pipeline.height != h) {
            try self.pipeline.resize(w, h);
        }
        if (self.media == null or self.tex_sources_hash != self.session.sources_hash) {
            if (self.media) |*m| {
                m.deinit(true);
                self.media = null;
            }
            const next_media = try video_source.SceneMediaSet.init(
                self.allocator,
                self.session.project_dir,
                &self.session.current,
                self.caps,
                false,
            );
            self.session.plane_aspect = next_media.planeAspect();
            self.media = next_media;
            self.tex_sources_hash = self.session.sources_hash;
        }
    }
};

fn writeToolErrJson(writer: *std.Io.Writer, err_name: []const u8) !void {
    try writer.writeAll("{\"ok\":false,\"error\":");
    try std.json.Stringify.encodeJsonString(err_name, .{}, writer);
    try writer.writeByte('}');
}

fn writeSocketErrJson(writer: *std.Io.Writer, err: anyerror) !void {
    try writer.writeAll("{\"ok\":false,\"error\":\"studio_unresponsive\",\"reason\":");
    try std.json.Stringify.encodeJsonString(@errorName(err), .{}, writer);
    try writer.writeAll(",\"hint\":\"Live Studio did not answer on its Unix socket in time. It may be busy (a large synchronous snapshot), stalled, or suspended by the OS. Bring the Studio window forward and retry, or close Studio and use dolly mcp --headless (headless edits are refused while Studio is open).\"}");
}
