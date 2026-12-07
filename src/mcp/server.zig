const std = @import("std");
const build_options = @import("build_options");
const kiln = @import("kiln");
const stage_mod = @import("../project/stage.zig");
const safe_fs = @import("../project/safe_fs.zig");
const timeline_mod = @import("../project/timeline.zig");
const watcher_mod = @import("../project/watcher.zig");
const cam_mod = @import("../renderer/camera.zig");
const gl_mod = @import("../renderer/gl.zig");
const pipe_mod = @import("../renderer/pipeline.zig");
const gizmos_mod = @import("../renderer/gizmos.zig");
const video_source = @import("../renderer/video_source.zig");
const render_4k = @import("../export/render_4k.zig");
const verify_cues = @import("../export/verify_cues.zig");
const audio_mixer = @import("../audio/mixer.zig");

const PROTOCOL_VERSION = "2024-11-05";

const INIT_RESULT_JSON =
    "{\"protocolVersion\":\"" ++ PROTOCOL_VERSION ++ "\"," ++
    "\"capabilities\":{\"tools\":{}}," ++
    "\"serverInfo\":{\"name\":\"dolly\",\"version\":\"" ++ build_options.version ++ "\"}," ++
    "\"instructions\":\"Call get_stage or snapshot first to inspect the 3D stage and optics. Use seek and act (set_param, click_to_focus, upsert_keyframe, upsert_cue, apply_preset) to direct the shot. Call render for 4K/1080p stills or video (which automatically runs FFmpeg cue verification).\"}";

const TOOLS_LIST_JSON =
    "{\"tools\":[" ++
    "{\"name\":\"get_stage\",\"description\":\"Return the complete current stage.json document plus the catalog of settable parameters with min/max ranges and current values.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{}}}," ++
    "{\"name\":\"snapshot\",\"description\":\"Return semantic 3D stage & camera telemetry (pose, speed, distance, focus plane, raycasted UI screen bounds & coverage %, CoC, subpixel visibility, keyframe override status, counts) and optionally render a still PNG (film, stage, passes, or headless sound sheet).\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"png_path\":{\"type\":\"string\",\"description\":\"Optional output path to render a still PNG of the current frame or sound sheet.\"},\"mode\":{\"type\":\"string\",\"enum\":[\"film\",\"stage\",\"passes\",\"sound\"]},\"width\":{\"type\":\"integer\",\"minimum\":160,\"maximum\":3840},\"height\":{\"type\":\"integer\",\"minimum\":90,\"maximum\":2160},\"dof_taps\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":256}}}}," ++
    "{\"name\":\"act\",\"description\":\"Mutate stage parameters, click-to-focus on the 3D UI plane, upsert keyframes or cues/markers, edit audio stem/master mix (mute/gain/pan/send/filter/active_take; solo is never persisted), set meta duration/fps, apply presets, switch viewport mode, or orbit the 3D stage camera. Persists atomically to stage.json.\",\"inputSchema\":{\"type\":\"object\",\"required\":[\"action\"],\"properties\":{\"action\":{\"type\":\"string\",\"enum\":[\"set_param\",\"click_to_focus\",\"apply_preset\",\"set_mode\",\"orbit_stage\",\"upsert_keyframe\",\"upsert_cue\",\"set_meta\",\"set_stem_param\",\"set_audio_master\"]},\"param\":{\"type\":\"string\",\"description\":\"Dotted parameter name (see get_stage).\"},\"value\":{\"description\":\"Numeric, boolean, or string value for set_param / set_stem_param.\"},\"apply_to_keyframes\":{\"type\":\"boolean\",\"description\":\"When true (default for click_to_focus), clears conflicting keyframe overrides so the change takes immediate effect.\"},\"uv\":{\"type\":\"array\",\"items\":{\"type\":\"number\"},\"minItems\":2,\"maxItems\":2,\"description\":\"Viewport-normalized [u, v] in [0..1] for click_to_focus.\"},\"preset\":{\"type\":\"string\",\"enum\":[\"macro_reveal\",\"cinematic_orbit\",\"focus_rack\",\"hero_tilt\"]},\"mode\":{\"type\":\"string\",\"enum\":[\"film\",\"stage\",\"passes\"]},\"yaw_deg\":{\"type\":\"number\"},\"pitch_deg\":{\"type\":\"number\"},\"distance\":{\"type\":\"number\"},\"id\":{\"type\":\"string\"},\"label\":{\"type\":\"string\"},\"stem_id\":{\"type\":\"string\"},\"t_sec\":{\"type\":\"number\",\"minimum\":0},\"easing\":{\"type\":\"string\",\"enum\":[\"linear\",\"ease_in_out\",\"cubic_out\",\"expo_out\",\"spring\"]},\"position\":{\"type\":\"array\",\"items\":{\"type\":\"number\"},\"minItems\":3,\"maxItems\":3},\"target\":{\"type\":\"array\",\"items\":{\"type\":\"number\"},\"minItems\":3,\"maxItems\":3},\"roll_deg\":{\"type\":\"number\"},\"fov_deg\":{\"type\":\"number\"},\"aperture_fstop\":{\"type\":\"number\"},\"focus_distance_m\":{\"type\":\"number\"},\"kind\":{\"type\":\"string\"},\"tol_ms\":{\"type\":\"number\"},\"state_id\":{\"type\":\"string\"},\"duration_sec\":{\"type\":\"number\"},\"fps\":{\"type\":\"integer\",\"enum\":[24,30,60]},\"normalize\":{\"type\":\"boolean\"},\"target_lufs\":{\"type\":\"number\"},\"gain_db\":{\"type\":\"number\"},\"ceiling_dbtp\":{\"type\":\"number\"},\"highpass_hz\":{\"type\":\"number\"},\"fade_out_sec\":{\"type\":\"number\"}}}}," ++
    "{\"name\":\"seek\",\"description\":\"Move the deterministic virtual playhead to an exact time, frame index, state_id, keyframe_id, or cue_id.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"t_sec\":{\"type\":\"number\",\"minimum\":0},\"frame\":{\"type\":\"integer\",\"minimum\":0},\"state_id\":{\"type\":\"string\"},\"keyframe_id\":{\"type\":\"string\"},\"cue_id\":{\"type\":\"string\"}}}}," ++
    "{\"name\":\"render\",\"description\":\"Run a deterministic headless still PNG, Sound Sheet PNG (mode=sound), audio-only 48 kHz bounce (mode=bounce), or full video export (H.264 BT.709 MP4 or ProRes 4444 MOV) and optional automatic post-export FFmpeg cue & EBU R128 loudness verification.\",\"inputSchema\":{\"type\":\"object\",\"required\":[\"out_path\"],\"properties\":{\"out_path\":{\"type\":\"string\"},\"width\":{\"type\":\"integer\",\"minimum\":64,\"maximum\":7680},\"height\":{\"type\":\"integer\",\"minimum\":64,\"maximum\":4320},\"mode\":{\"type\":\"string\",\"enum\":[\"film\",\"stage\",\"passes\",\"sound\",\"bounce\"]},\"still_sec\":{\"type\":\"number\",\"minimum\":0},\"frame\":{\"type\":\"integer\",\"minimum\":0},\"dof_taps\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":256},\"codec\":{\"type\":\"string\",\"enum\":[\"h264\",\"prores4444\"]},\"transparent\":{\"type\":\"boolean\"},\"stems\":{\"type\":\"boolean\"},\"verify_cues\":{\"type\":\"boolean\"}}}}," ++
    "{\"name\":\"verify_cues\",\"description\":\"Independently probe an exported MP4/MOV via FFmpeg against stage.json cues and EBU R128 loudness targets (detecting off-by-one state cuts, silent transitions, fps mismatch, AAC priming drift, and loudness/true-peak violations).\",\"inputSchema\":{\"type\":\"object\",\"required\":[\"media_path\"],\"properties\":{\"media_path\":{\"type\":\"string\"},\"report_path\":{\"type\":\"string\",\"description\":\"Optional path to write verify-cues.json.\"}}}}" ++
    "]}";

const ParamSpec = struct {
    name: []const u8,
    kind: []const u8,
    min: ?f32 = null,
    max: ?f32 = null,
};

const PARAM_SPECS = [_]ParamSpec{
    .{ .name = "lens.focal_length_mm", .kind = "number", .min = 18.0, .max = 200.0 },
    .{ .name = "lens.aperture_fstop", .kind = "number", .min = 0.95, .max = 22.0 },
    .{ .name = "lens.focus_distance_m", .kind = "number", .min = 0.05, .max = 50.0 },
    .{ .name = "lens.max_coc_px", .kind = "number", .min = 0.0, .max = 96.0 },
    .{ .name = "surface.subpixel_layout", .kind = "enum(none|rgb_stripe|bgr_stripe|oled_stripe)" },
    .{ .name = "surface.subpixel_strength", .kind = "number", .min = 0.0, .max = 1.0 },
    .{ .name = "surface.subpixel_peak", .kind = "number", .min = 1.05, .max = 6.0 },
    .{ .name = "surface.pixel_gap", .kind = "number", .min = 0.0, .max = 0.45 },
    .{ .name = "surface.glass_reflectivity", .kind = "number", .min = 0.0, .max = 1.0 },
    .{ .name = "surface.glass_roughness", .kind = "number", .min = 0.02, .max = 1.0 },
    .{ .name = "surface.light_pool_intensity", .kind = "number", .min = 0.0, .max = 4.0 },
    .{ .name = "film.bloom_intensity", .kind = "number", .min = 0.0, .max = 2.0 },
    .{ .name = "film.bloom_threshold", .kind = "number", .min = 0.0, .max = 4.0 },
    .{ .name = "film.exposure_ev", .kind = "number", .min = -4.0, .max = 4.0 },
    .{ .name = "film.highlight_shoulder", .kind = "number", .min = 0.5, .max = 1.0 },
    .{ .name = "film.vignette", .kind = "number", .min = 0.0, .max = 1.0 },
    .{ .name = "film.grain_amount", .kind = "number", .min = 0.0, .max = 0.25 },
    .{ .name = "film.chromatic_aberration", .kind = "number", .min = 0.0, .max = 1.0 },
    .{ .name = "film.axial_ca", .kind = "number", .min = 0.0, .max = 0.3 },
    .{ .name = "stage.background_mode", .kind = "enum(void|cyclorama|transparent)" },
    .{ .name = "stage.bezel_mm", .kind = "number", .min = 0.0, .max = 50.0 },
    .{ .name = "stage.corner_radius_px", .kind = "number", .min = 0.0, .max = 256.0 },
};

const FramingTelemetry = struct {
    plane_min_x: f32,
    plane_max_x: f32,
    plane_min_y: f32,
    plane_max_y: f32,
    screen_coverage: f32,
    fully_in_frame: bool,
    center_coc_px: f32,
    subpixel_visibility: f32,
};

pub const McpServer = struct {
    allocator: std.mem.Allocator,
    session: watcher_mod.StageSession,
    playhead_sec: f64 = 0.0,
    mode: pipe_mod.RenderMode = .film,
    stage_cam: gizmos_mod.StageCamera = .{},

    // Lazy headless EGL context (only created if a tool requests GPU rendering)
    egl_ready: bool = false,
    egl: kiln.headless.egl.EglHeadless = undefined,
    caps: gl_mod.GlCaps = .{},
    prog_cache: kiln.gfx.shaders.ProgramCache = undefined,
    pipeline: pipe_mod.Pipeline = .{},
    pipeline_ready: bool = false,
    media: ?video_source.StateMediaSet = null,
    tex_sources_hash: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, project_dir: []const u8) !McpServer {
        const sess = try watcher_mod.StageSession.init(allocator, project_dir);
        return .{
            .allocator = allocator,
            .session = sess,
        };
    }

    pub fn deinit(self: *McpServer) void {
        self.releaseGpu();
        self.session.deinit();
    }

    /// Cleanly tears down lazy EGL/GL resources so `render_4k.run()` (which calls `eglTerminate`
    /// on the shared default surfaceless EGLDisplay) never invalidates live server handles.
    fn releaseGpu(self: *McpServer) void {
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

    /// Runs the blocking stdio JSON-RPC 2.0 MCP loop until EOF.
    pub fn runStdio(self: *McpServer) !void {
        const io = safe_fs.defaultIo();
        var stdin_buf: [8192]u8 = undefined;
        var stdin_r = std.Io.File.stdin().readerStreaming(io, &stdin_buf);
        var stdout_buf: [8192]u8 = undefined;
        var stdout_w = std.Io.File.stdout().writerStreaming(io, &stdout_buf);

        var line_buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer line_buf.deinit();
        var out_buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer out_buf.deinit();

        const max_line_bytes: usize = 4 * 1024 * 1024;
        while (true) {
            line_buf.clearRetainingCapacity();
            var eof = false;
            if (stdin_r.interface.streamDelimiterLimit(&line_buf.writer, '\n', .limited(max_line_bytes + 1))) |_| {
                _ = stdin_r.interface.takeByte() catch |err| switch (err) {
                    error.EndOfStream => eof = true,
                    error.ReadFailed => return stdin_r.err orelse error.ReadFailed,
                };
                if (eof and line_buf.written().len == 0) break;
                const trimmed = std.mem.trim(u8, line_buf.written(), " \r\t");
                if (trimmed.len > 0) {
                    out_buf.clearRetainingCapacity();
                    try self.handleJsonLine(trimmed, &out_buf.writer);
                    if (out_buf.written().len > 0) {
                        stdout_w.interface.writeAll(out_buf.written()) catch return stdout_w.err orelse error.WriteFailed;
                        stdout_w.interface.writeByte('\n') catch return stdout_w.err orelse error.WriteFailed;
                        stdout_w.interface.flush() catch return stdout_w.err orelse error.WriteFailed;
                    }
                }
            } else |err| switch (err) {
                error.StreamTooLong => {
                    _ = stdin_r.interface.discardDelimiterInclusive('\n') catch |de| switch (de) {
                        error.EndOfStream => eof = true,
                        error.ReadFailed => return stdin_r.err orelse error.ReadFailed,
                    };
                    stdout_w.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"Request exceeds 4 MiB line limit\"}}\n") catch return stdout_w.err orelse error.WriteFailed;
                    stdout_w.interface.flush() catch return stdout_w.err orelse error.WriteFailed;
                },
                error.ReadFailed => return stdin_r.err orelse error.ReadFailed,
                error.WriteFailed => return error.OutOfMemory,
            }
            if (eof) break;
        }
    }

    /// Processes a single JSON-RPC 2.0 request line (also directly testable in unit tests).
    pub fn handleJsonLine(self: *McpServer, line: []const u8, writer: *std.Io.Writer) !void {
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, line, .{}) catch {
            try writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"Parse error\"}}");
            return;
        };
        defer parsed.deinit();

        const root = switch (parsed.value) {
            .object => |o| o,
            else => {
                try writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"Invalid Request\"}}");
                return;
            },
        };

        const id_opt = root.get("id");
        const method_val = root.get("method") orelse {
            if (id_opt) |id_v| {
                try writeRpcErr(writer, id_v, -32600, "Invalid Request: missing method");
            }
            return;
        };
        const method = switch (method_val) {
            .string => |s| s,
            else => {
                if (id_opt) |id_v| {
                    try writeRpcErr(writer, id_v, -32600, "Invalid Request: method must be string");
                }
                return;
            },
        };

        // Notifications have no `id` and expect no response
        if (id_opt == null) return;
        const id_val = id_opt.?;

        if (std.mem.eql(u8, method, "initialize")) {
            try writeRpcOk(writer, id_val, INIT_RESULT_JSON);
            return;
        }
        if (std.mem.eql(u8, method, "ping")) {
            try writeRpcOk(writer, id_val, "{}");
            return;
        }
        if (std.mem.eql(u8, method, "tools/list")) {
            try writeRpcOk(writer, id_val, TOOLS_LIST_JSON);
            return;
        }
        if (std.mem.eql(u8, method, "tools/call")) {
            const params = switch (root.get("params") orelse std.json.Value.null) {
                .object => |o| o,
                else => {
                    try writeRpcErr(writer, id_val, -32602, "Missing params object");
                    return;
                },
            };
            const tool_name = switch (params.get("name") orelse std.json.Value.null) {
                .string => |s| s,
                else => {
                    try writeRpcErr(writer, id_val, -32602, "Missing tool name");
                    return;
                },
            };
            if (!isKnownTool(tool_name)) {
                try writeRpcErr(writer, id_val, -32602, "Unknown tool");
                return;
            }
            const args_obj: ?std.json.ObjectMap = if (params.get("arguments")) |av| switch (av) {
                .object => |o| o,
                else => null,
            } else null;

            var payload: std.Io.Writer.Allocating = .init(self.allocator);
            defer payload.deinit();

            const call_res = self.dispatchTool(tool_name, args_obj, &payload.writer);
            if (call_res) |_| {
                try writeToolResult(writer, id_val, payload.written(), false);
            } else |err| {
                var err_buf: [256]u8 = undefined;
                const msg = std.fmt.bufPrint(&err_buf, "{{\"ok\":false,\"error\":\"{s}\"}}", .{@errorName(err)}) catch "{\"ok\":false}";
                try writeToolResult(writer, id_val, msg, true);
            }
            return;
        }

        try writeRpcErr(writer, id_val, -32601, "Method not found");
    }

    fn isKnownTool(name: []const u8) bool {
        return std.mem.eql(u8, name, "get_stage") or
            std.mem.eql(u8, name, "snapshot") or
            std.mem.eql(u8, name, "act") or
            std.mem.eql(u8, name, "seek") or
            std.mem.eql(u8, name, "render") or
            std.mem.eql(u8, name, "verify_cues");
    }

    fn dispatchTool(
        self: *McpServer,
        name: []const u8,
        args: ?std.json.ObjectMap,
        writer: *std.Io.Writer,
    ) !void {
        // Pick up any external stage.json edits before acting or inspecting
        _ = self.session.pollExternalReload();

        if (std.mem.eql(u8, name, "get_stage")) {
            return self.toolGetStage(writer);
        } else if (std.mem.eql(u8, name, "snapshot")) {
            return self.toolSnapshot(args, writer);
        } else if (std.mem.eql(u8, name, "act")) {
            return self.toolAct(args, writer);
        } else if (std.mem.eql(u8, name, "seek")) {
            return self.toolSeek(args, writer);
        } else if (std.mem.eql(u8, name, "render")) {
            return self.toolRender(args, writer);
        } else if (std.mem.eql(u8, name, "verify_cues")) {
            return self.toolVerifyCues(args, writer);
        }
        return error.UnknownTool;
    }

    fn toolGetStage(self: *McpServer, writer: *std.Io.Writer) !void {
        try writer.writeAll("{\"ok\":true,\"stage\":");
        try std.json.Stringify.value(self.session.current, .{ .emit_null_optional_fields = false }, writer);
        try writer.writeAll(",\"parameters\":");
        try std.json.Stringify.value(&PARAM_SPECS, .{ .emit_null_optional_fields = false }, writer);
        try writer.writeByte('}');
    }

    fn toolSnapshot(self: *McpServer, args: ?std.json.ObjectMap, writer: *std.Io.Writer) !void {
        var req_mode = self.mode;
        var sound_sheet = false;
        if (getStr(args, "mode")) |ms| {
            if (std.mem.eql(u8, ms, "sound")) {
                sound_sheet = true;
            } else {
                req_mode = try parseMode(ms);
            }
        }

        var rendered_png: ?[]const u8 = null;
        var render_ms: f64 = 0.0;

        if (getStr(args, "png_path")) |png_path| {
            var timer = safe_fs.Timer.start();
            if (sound_sheet) {
                var bounced = try audio_mixer.bounce(self.allocator, &self.session.current, self.session.project_dir, self.session.plane_aspect, null);
                defer bounced.deinit(self.allocator);
                try audio_mixer.renderSoundSheet(self.allocator, &self.session.current, &bounced, png_path);
            } else {
                const w = try getClampedU32(args, "width", 1280, 160, 3840);
                const h = try getClampedU32(args, "height", 720, 90, 2160);
                const taps = try getClampedU32(args, "dof_taps", 64, 1, 256);
                try self.ensureGpu(w, h);
                const eval = self.currentEval();
                if (self.media) |*m| {
                    try m.updateForEval(self.session.current.states, &eval);
                }
                const out = self.pipeline.renderFrameWithStageCam(
                    &self.session.current,
                    &eval,
                    self.media.?.textures,
                    req_mode,
                    .{ .dof_taps = taps },
                    false,
                    self.stage_cam,
                );
                try kiln.headless.png.captureFramebufferPng(self.allocator, out.fbo, @intCast(w), @intCast(h), png_path);
            }
            render_ms = timer.readMs();
            rendered_png = png_path;
        }

        try self.writeTelemetryJson(writer, req_mode, rendered_png, render_ms);
    }

    fn toolAct(self: *McpServer, args: ?std.json.ObjectMap, writer: *std.Io.Writer) !void {
        const action = getStr(args, "action") orelse return error.MissingAction;
        const s = &self.session.current;

        if (std.mem.eql(u8, action, "set_param")) {
            const param = getStr(args, "param") orelse return error.MissingParam;
            const val = if (args) |a| (a.get("value") orelse return error.MissingValue) else return error.MissingValue;
            try applyStageParam(s, param, val);
            // Optional: clear conflicting keyframe overrides so the base lens edit takes immediate effect
            if (getBool(args, "apply_to_keyframes") orelse false) {
                try self.clearConflictingKeyframeOverrides(param);
            } else {
                self.session.markDirty();
                try self.session.flushSave();
            }
        } else if (std.mem.eql(u8, action, "click_to_focus")) {
            const uv = getVec2(args, "uv") orelse return error.MissingUv;
            const eval = self.currentEval();
            const aspect = @as(f32, @floatFromInt(s.meta.resolution[0])) / @max(1.0, @as(f32, @floatFromInt(s.meta.resolution[1])));
            const plane_w = s.stage.plane_width_m;
            const plane_h = plane_w / @max(0.1, self.session.plane_aspect);
            const hit = cam_mod.raycastUiPlane(
                eval.camera_pos,
                eval.camera_target,
                eval.roll_deg,
                eval.focal_length_mm,
                aspect,
                uv,
                plane_w,
                plane_h,
            ) orelse return error.RaycastMissedPlane;
            s.lens.focus_distance_m = hit.distance_m;
            s.lens.focus_point_uv = if (hit.inside_plane) hit.plane_uv else null;
            if (getBool(args, "apply_to_keyframes") orelse true) {
                try self.clearConflictingKeyframeOverrides("lens.focus_distance_m");
            } else {
                self.session.markDirty();
                try self.session.flushSave();
            }
        } else if (std.mem.eql(u8, action, "apply_preset")) {
            const pstr = getStr(args, "preset") orelse return error.MissingPreset;
            const preset = try stage_mod.PresetKind.fromString(pstr);
            self.session.applyPreset(preset);
            try self.session.forceSaveAndReload();
        } else if (std.mem.eql(u8, action, "set_mode")) {
            const mstr = getStr(args, "mode") orelse return error.MissingMode;
            self.mode = try parseMode(mstr);
        } else if (std.mem.eql(u8, action, "orbit_stage")) {
            if (getFloat(args, "yaw_deg")) |v| self.stage_cam.yaw_deg = @floatCast(v);
            if (getFloat(args, "pitch_deg")) |v| self.stage_cam.pitch_deg = std.math.clamp(@as(f32, @floatCast(v)), -80.0, 80.0);
            if (getFloat(args, "distance")) |v| self.stage_cam.distance = std.math.clamp(@as(f32, @floatCast(v)), 0.55, 14.0);
        } else if (std.mem.eql(u8, action, "upsert_keyframe")) {
            try self.actUpsertKeyframe(args);
        } else if (std.mem.eql(u8, action, "upsert_cue")) {
            try self.actUpsertCue(args);
        } else if (std.mem.eql(u8, action, "set_meta")) {
            if (getFloat(args, "duration_sec")) |d| {
                if (d <= 0.0 or d > 600.0) return error.InvalidDuration;
                s.meta.duration_sec = d;
            }
            if (getInt(args, "fps")) |f| {
                if (f != 24 and f != 30 and f != 60) return error.InvalidFps;
                s.meta.fps = @intCast(f);
            }
            self.session.markDirty();
            try self.session.flushSave();
        } else if (std.mem.eql(u8, action, "set_stem_param")) {
            try self.actSetStemParam(args);
        } else if (std.mem.eql(u8, action, "set_audio_master")) {
            try self.actSetAudioMaster(args);
        } else {
            return error.UnknownAction;
        }

        try self.writeTelemetryJson(writer, self.mode, null, 0.0);
    }

    fn clearConflictingKeyframeOverrides(self: *McpServer, param: []const u8) !void {
        const is_ap = std.mem.eql(u8, param, "lens.aperture_fstop");
        const is_foc = std.mem.eql(u8, param, "lens.focus_distance_m");
        if (!is_ap and !is_foc) {
            self.session.markDirty();
            try self.session.flushSave();
            return;
        }
        const orig = self.session.current.keyframes;
        const copy = try self.allocator.dupe(stage_mod.Keyframe, orig);
        defer self.allocator.free(copy);
        for (copy) |*kf| {
            if (kf.overrides) |*ov| {
                if (is_ap) ov.aperture_fstop = null;
                if (is_foc) {
                    ov.focus_distance_m = null;
                    ov.focus_point_uv = null;
                }
            }
        }
        self.session.current.keyframes = copy;
        try self.session.forceSaveAndReload();
    }

    fn actUpsertKeyframe(self: *McpServer, args: ?std.json.ObjectMap) !void {
        const s = &self.session.current;
        const t_sec = std.math.clamp(getFloat(args, "t_sec") orelse self.playhead_sec, 0.0, s.meta.duration_sec);
        const eval = self.currentEval();
        var id_buf: [64]u8 = undefined;
        const id = getStr(args, "id") orelse try std.fmt.bufPrint(&id_buf, "kf_{d}", .{@as(u64, @intFromFloat(@round(t_sec * 1000.0)))});
        const easing = getStr(args, "easing") orelse "ease_in_out";
        _ = try stage_mod.EasingKind.fromString(easing);

        var ov = stage_mod.KeyframeOverrides{};
        var has_ov = false;
        if (getFloat(args, "aperture_fstop")) |a| {
            ov.aperture_fstop = std.math.clamp(@as(f32, @floatCast(a)), 0.95, 22.0);
            has_ov = true;
        }
        if (getFloat(args, "focus_distance_m")) |fd| {
            ov.focus_distance_m = std.math.clamp(@as(f32, @floatCast(fd)), 0.05, 50.0);
            has_ov = true;
        }

        const new_kf = stage_mod.Keyframe{
            .id = id,
            .t_sec = t_sec,
            .easing = easing,
            .camera = .{
                .position = getVec3(args, "position") orelse eval.camera_pos,
                .target = getVec3(args, "target") orelse eval.camera_target,
                .roll_deg = if (getFloat(args, "roll_deg")) |r| @floatCast(r) else eval.roll_deg,
                .fov_deg = if (getFloat(args, "fov_deg")) |fv| std.math.clamp(@as(f32, @floatCast(fv)), 10.0, 120.0) else null,
            },
            .overrides = if (has_ov) ov else null,
        };

        var list: std.ArrayList(stage_mod.Keyframe) = .empty;
        defer list.deinit(self.allocator);
        var replaced = false;
        for (s.keyframes) |kf| {
            if (std.mem.eql(u8, kf.id, id)) {
                try list.append(self.allocator, new_kf);
                replaced = true;
            } else {
                try list.append(self.allocator, kf);
            }
        }
        if (!replaced) try list.append(self.allocator, new_kf);

        std.mem.sort(stage_mod.Keyframe, list.items, {}, struct {
            fn lessThan(_: void, a: stage_mod.Keyframe, b: stage_mod.Keyframe) bool {
                return a.t_sec < b.t_sec;
            }
        }.lessThan);

        self.session.current.keyframes = list.items;
        try self.session.forceSaveAndReload();
    }

    fn actUpsertCue(self: *McpServer, args: ?std.json.ObjectMap) !void {
        const s = &self.session.current;
        const id = getStr(args, "id") orelse return error.MissingCueId;
        const t_sec = std.math.clamp(getFloat(args, "t_sec") orelse self.playhead_sec, 0.0, s.meta.duration_sec);
        const kind = getStr(args, "kind") orelse "state_cut";
        const tol_ms = std.math.clamp(getFloat(args, "tol_ms") orelse 34.0, 1.0, 500.0);
        const is_marker = std.mem.eql(u8, kind, "marker");

        const new_cue = stage_mod.Cue{
            .id = id,
            .label = getStr(args, "label"),
            .t_sec = t_sec,
            .kind = kind,
            .expect = if (is_marker) null else .{
                .state_id = getStr(args, "state_id"),
                .stem_id = getStr(args, "stem_id"),
                .tol_ms = tol_ms,
            },
        };

        var list: std.ArrayList(stage_mod.Cue) = .empty;
        defer list.deinit(self.allocator);
        var replaced = false;
        for (s.cues) |c| {
            if (std.mem.eql(u8, c.id, id)) {
                try list.append(self.allocator, new_cue);
                replaced = true;
            } else {
                try list.append(self.allocator, c);
            }
        }
        if (!replaced) try list.append(self.allocator, new_cue);

        std.mem.sort(stage_mod.Cue, list.items, {}, struct {
            fn lessThan(_: void, a: stage_mod.Cue, b: stage_mod.Cue) bool {
                return a.t_sec < b.t_sec;
            }
        }.lessThan);

        self.session.current.cues = list.items;
        try self.session.forceSaveAndReload();
    }

    fn actSetStemParam(self: *McpServer, args: ?std.json.ObjectMap) !void {
        const stem_id = getStr(args, "stem_id") orelse return error.MissingStemId;
        const param = getStr(args, "param") orelse return error.MissingParam;
        if (std.mem.eql(u8, param, "solo")) return error.SoloCannotBePersisted;
        const val = if (args) |a| (a.get("value") orelse return error.MissingValue) else return error.MissingValue;

        const aud_opt = &self.session.current.audio;
        if (aud_opt.* == null) return error.NoAudioConfigured;
        const orig_stems = aud_opt.*.?.stems orelse return error.AudioNotMultiStem;

        const copy = try self.allocator.dupe(stage_mod.AudioStem, orig_stems);
        defer self.allocator.free(copy);

        var found = false;
        for (copy) |*st| {
            if (!std.mem.eql(u8, st.id, stem_id)) continue;
            found = true;
            if (std.mem.eql(u8, param, "gain_db")) {
                st.gain_db = std.math.clamp(try jsonF32(val), -60.0, 12.0);
            } else if (std.mem.eql(u8, param, "pan")) {
                st.pan = std.math.clamp(try jsonF32(val), -1.0, 1.0);
            } else if (std.mem.eql(u8, param, "send")) {
                st.send = std.math.clamp(try jsonF32(val), 0.0, 2.0);
            } else if (std.mem.eql(u8, param, "lowpass_hz")) {
                st.lowpass_hz = std.math.clamp(try jsonF32(val), 20.0, 20_000.0);
            } else if (std.mem.eql(u8, param, "lowpass_q")) {
                st.lowpass_q = std.math.clamp(try jsonF32(val), 0.25, 18.0);
            } else if (std.mem.eql(u8, param, "highpass_hz")) {
                st.highpass_hz = std.math.clamp(try jsonF32(val), 15.0, 12_000.0);
            } else if (std.mem.eql(u8, param, "mute")) {
                st.mute = switch (val) {
                    .bool => |b| b,
                    else => return error.InvalidValueType,
                };
            } else if (std.mem.eql(u8, param, "active_take")) {
                switch (st.source) {
                    .wav => |*w| {
                        w.active_take = switch (val) {
                            .string => |str| str,
                            .null => null,
                            else => return error.InvalidValueType,
                        };
                    },
                    else => return error.NotAWavStem,
                }
            } else {
                return error.UnknownStemParam;
            }
            break;
        }
        if (!found) return error.StemNotFound;

        self.session.current.schema_version = stage_mod.SCHEMA_VERSION_V2;
        aud_opt.*.?.stems = copy;
        try self.session.forceSaveAndReload();
    }

    fn actSetAudioMaster(self: *McpServer, args: ?std.json.ObjectMap) !void {
        if (self.session.current.audio == null) return error.NoAudioConfigured;
        var m = self.session.current.audio.?.master orelse stage_mod.AudioMaster{};
        if (getBool(args, "normalize")) |b| m.normalize = b;
        if (getFloat(args, "target_lufs")) |v| m.target_lufs = std.math.clamp(@as(f32, @floatCast(v)), -36.0, -6.0);
        if (getFloat(args, "gain_db")) |v| m.gain_db = std.math.clamp(@as(f32, @floatCast(v)), -24.0, 24.0);
        if (getFloat(args, "ceiling_dbtp")) |v| m.ceiling_dbtp = std.math.clamp(@as(f32, @floatCast(v)), -6.0, 0.0);
        if (getFloat(args, "highpass_hz")) |v| m.highpass_hz = std.math.clamp(@as(f32, @floatCast(v)), 0.0, 120.0);
        if (getFloat(args, "fade_out_sec")) |v| m.fade_out_sec = std.math.clamp(@as(f32, @floatCast(v)), 0.0, 10.0);
        self.session.current.schema_version = stage_mod.SCHEMA_VERSION_V2;
        self.session.current.audio.?.master = m;
        self.session.markDirty();
        try self.session.flushSave();
    }

    fn toolSeek(self: *McpServer, args: ?std.json.ObjectMap, writer: *std.Io.Writer) !void {
        const s = &self.session.current;
        if (getFloat(args, "t_sec")) |t| {
            self.playhead_sec = std.math.clamp(t, 0.0, s.meta.duration_sec);
        } else if (getInt(args, "frame")) |f| {
            if (f < 0) return error.InvalidArgument;
            const t = timeline_mod.timeSecForFrame(@intCast(f), s.meta.fps);
            self.playhead_sec = std.math.clamp(t, 0.0, s.meta.duration_sec);
        } else if (getStr(args, "state_id")) |sid| {
            var found = false;
            for (s.states) |st| {
                if (std.mem.eql(u8, st.id, sid)) {
                    self.playhead_sec = st.t_sec;
                    found = true;
                    break;
                }
            }
            if (!found) return error.StateNotFound;
        } else if (getStr(args, "keyframe_id")) |kid| {
            var found = false;
            for (s.keyframes) |kf| {
                if (std.mem.eql(u8, kf.id, kid)) {
                    self.playhead_sec = kf.t_sec;
                    found = true;
                    break;
                }
            }
            if (!found) return error.KeyframeNotFound;
        } else if (getStr(args, "cue_id")) |cid| {
            var found = false;
            for (s.cues) |c| {
                if (std.mem.eql(u8, c.id, cid)) {
                    self.playhead_sec = c.t_sec;
                    found = true;
                    break;
                }
            }
            if (!found) return error.CueNotFound;
        } else {
            return error.MissingSeekTarget;
        }

        try self.writeTelemetryJson(writer, self.mode, null, 0.0);
    }

    fn toolRender(self: *McpServer, args: ?std.json.ObjectMap, writer: *std.Io.Writer) !void {
        const out_path = getStr(args, "out_path") orelse return error.MissingOutPath;
        const write_stems: bool = getBool(args, "stems") orelse false;

        if (getStr(args, "mode")) |m| {
            if (std.mem.eql(u8, m, "sound")) {
                try self.session.flushSave();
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
                try self.session.flushSave();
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

        const w: ?u32 = if (hasKey(args, "width")) try getClampedU32(args, "width", 1920, 64, 7680) else null;
        const h: ?u32 = if (hasKey(args, "height")) try getClampedU32(args, "height", 1080, 64, 4320) else null;
        const mode: pipe_mod.RenderMode = if (getStr(args, "mode")) |m| try parseMode(m) else self.mode;
        const still_sec: ?f64 = getFloat(args, "still_sec");
        const still_frame: ?u64 = if (hasKey(args, "frame")) blk: {
            const fi = getInt(args, "frame") orelse return error.InvalidArgument;
            if (fi < 0) return error.InvalidArgument;
            break :blk @intCast(fi);
        } else null;
        const dof_taps = try getClampedU32(args, "dof_taps", 256, 1, 256);
        const transparent: bool = getBool(args, "transparent") orelse false;
        const codec: render_4k.VideoCodec = if (getStr(args, "codec")) |c|
            (if (std.mem.eql(u8, c, "prores4444")) .prores4444 else if (std.mem.eql(u8, c, "h264")) .h264 else return error.InvalidCodec)
        else
            .h264;
        const want_verify = getBool(args, "verify_cues") orelse true;

        try self.session.flushSave();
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
            .codec = codec,
            .transparent = transparent,
            .write_stems = write_stems,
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

        if (!is_still and want_verify and (self.session.current.cues.len > 0 or self.session.current.states.len > 1)) {
            if (verify_cues.verifyMedia(self.allocator, &self.session.current, out_path)) |rep_val| {
                var rep = rep_val;
                defer rep.deinit(self.allocator);
                try writer.writeAll(",\"cue_verification\":");
                try std.json.Stringify.value(rep, .{}, writer);
            } else |err| {
                try writer.print(",\"cue_verification\":{{\"ok\":false,\"error\":\"{s}\"}}", .{@errorName(err)});
            }
        }
        try writer.writeByte('}');
    }

    fn toolVerifyCues(self: *McpServer, args: ?std.json.ObjectMap, writer: *std.Io.Writer) !void {
        const media_path = getStr(args, "media_path") orelse return error.MissingMediaPath;
        var rep = try verify_cues.verifyMedia(self.allocator, &self.session.current, media_path);
        defer rep.deinit(self.allocator);

        if (getStr(args, "report_path")) |rp| {
            try rep.saveAtomic(self.allocator, rp);
        }
        try std.json.Stringify.value(rep, .{}, writer);
    }

    fn currentEval(self: *const McpServer) timeline_mod.EvaluatedFrame {
        const s = &self.session.current;
        const fidx: u64 = @intFromFloat(@round(self.playhead_sec * @as(f64, @floatFromInt(s.meta.fps))));
        return timeline_mod.evaluate(s, self.playhead_sec, fidx, self.session.plane_aspect);
    }

    /// Raycasts a 32x18 grid across the camera frustum so framing coverage and bounds remain exact
    /// even on oblique macro shots where UI plane corners sit behind the camera.
    fn computeFraming(self: *const McpServer, eval: *const timeline_mod.EvaluatedFrame) FramingTelemetry {
        const s = &self.session.current;
        const aspect = @as(f32, @floatFromInt(s.meta.resolution[0])) / @max(1.0, @as(f32, @floatFromInt(s.meta.resolution[1])));
        const plane_w = s.stage.plane_width_m;
        const plane_h = plane_w / @max(0.1, self.session.plane_aspect);

        const gx: usize = 32;
        const gy: usize = 18;
        var hits: usize = 0;
        var min_x: f32 = 1.0;
        var max_x: f32 = -1.0;
        var min_y: f32 = 1.0;
        var max_y: f32 = -1.0;
        var edge_hit = false;

        for (0..gy) |iy| {
            const v = (@as(f32, @floatFromInt(iy)) + 0.5) / @as(f32, @floatFromInt(gy));
            const ndc_y = 1.0 - 2.0 * v;
            for (0..gx) |ix| {
                const u = (@as(f32, @floatFromInt(ix)) + 0.5) / @as(f32, @floatFromInt(gx));
                const ndc_x = 2.0 * u - 1.0;
                if (cam_mod.raycastUiPlane(
                    eval.camera_pos,
                    eval.camera_target,
                    eval.roll_deg,
                    eval.focal_length_mm,
                    aspect,
                    .{ u, v },
                    plane_w,
                    plane_h,
                )) |hit| {
                    if (hit.inside_plane) {
                        hits += 1;
                        min_x = @min(min_x, ndc_x);
                        max_x = @max(max_x, ndc_x);
                        min_y = @min(min_y, ndc_y);
                        max_y = @max(max_y, ndc_y);
                        if (ix == 0 or ix == gx - 1 or iy == 0 or iy == gy - 1) edge_hit = true;
                    }
                }
            }
        }

        if (hits == 0) {
            min_x = 0.0;
            max_x = 0.0;
            min_y = 0.0;
            max_y = 0.0;
        }
        const coverage = @as(f32, @floatFromInt(hits)) / @as(f32, @floatFromInt(gx * gy));
        const in_frame = hits > 0 and !edge_hit;

        var center_coc: f32 = 0.0;
        var sub_vis: f32 = 0.0;
        if (cam_mod.raycastUiPlane(
            eval.camera_pos,
            eval.camera_target,
            eval.roll_deg,
            eval.focal_length_mm,
            aspect,
            .{ 0.5, 0.5 },
            plane_w,
            plane_h,
        )) |hit| {
            const f_m = eval.focal_length_mm * 0.001;
            const denom = @max(0.01, eval.aperture_fstop * @max(0.02, eval.focus_distance_m - f_m));
            const coc_diam = (f_m * f_m / denom) * ((hit.distance_m - eval.focus_distance_m) / hit.distance_m);
            center_coc = std.math.clamp(0.5 * coc_diam * (1080.0 / 0.024), -s.lens.max_coc_px, s.lens.max_coc_px);
            const world_h_at_d = 2.0 * hit.distance_m * @tan(cam_mod.verticalFovRad(eval.focal_length_mm) * 0.5);
            const vpx_per_screen_px = (@as(f32, @floatFromInt(s.surface.virtual_resolution[1])) / plane_h) * (world_h_at_d / @as(f32, @floatFromInt(s.meta.resolution[1])));
            const t = std.math.clamp((vpx_per_screen_px - 0.10) / 0.20, 0.0, 1.0);
            sub_vis = 1.0 - (t * t * (3.0 - 2.0 * t));
        }

        return .{
            .plane_min_x = min_x,
            .plane_max_x = max_x,
            .plane_min_y = min_y,
            .plane_max_y = max_y,
            .screen_coverage = coverage,
            .fully_in_frame = in_frame,
            .center_coc_px = center_coc,
            .subpixel_visibility = sub_vis,
        };
    }

    fn findShadowingKeyframe(self: *const McpServer) ?[]const u8 {
        const s = &self.session.current;
        for (s.keyframes) |kf| {
            if (kf.overrides) |ov| {
                if (ov.aperture_fstop != null or ov.focus_distance_m != null or ov.focus_point_uv != null) {
                    return kf.id;
                }
            }
        }
        return null;
    }

    fn writeTelemetryJson(
        self: *const McpServer,
        writer: *std.Io.Writer,
        mode: pipe_mod.RenderMode,
        png_path: ?[]const u8,
        render_ms: f64,
    ) !void {
        const s = &self.session.current;
        const eval = self.currentEval();
        const tel = timeline_mod.telemetry(s, eval.time_sec, self.session.plane_aspect);
        const fr = self.computeFraming(&eval);
        const state_id = s.states[eval.curr_state_idx].id;
        const stem_count: usize = if (s.audio) |a| (if (a.stems) |st| st.len else if (a.path != null) 1 else 0) else 0;

        const SnapshotPayload = struct {
            ok: bool = true,
            project: []const u8,
            mode: []const u8,
            playhead_sec: f64,
            frame_index: u64,
            fps: u32,
            duration_sec: f64,
            active_state_id: []const u8,
            transition_mix: f32,
            camera: struct {
                position: [3]f32,
                target: [3]f32,
                roll_deg: f32,
                focal_length_mm: f32,
            },
            telemetry: timeline_mod.Telemetry,
            optics: struct {
                aperture_fstop: f32,
                focus_distance_m: f32,
                focus_point_uv: ?[2]f32,
                max_coc_px: f32,
                center_coc_px: f32,
                subpixel_layout: []const u8,
                subpixel_visibility: f32,
                subpixel_peak: f32,
                shadowed_by_keyframe: ?[]const u8 = null,
            },
            framing: FramingTelemetry,
            png_path: ?[]const u8 = null,
            render_ms: ?f64 = null,
            counts: struct {
                states: usize,
                keyframes: usize,
                cues: usize,
                stems: usize,
            },
        };

        const body = SnapshotPayload{
            .project = s.meta.name,
            .mode = @tagName(mode),
            .playhead_sec = eval.time_sec,
            .frame_index = eval.frame_index,
            .fps = s.meta.fps,
            .duration_sec = s.meta.duration_sec,
            .active_state_id = state_id,
            .transition_mix = eval.transition_mix,
            .camera = .{
                .position = eval.camera_pos,
                .target = eval.camera_target,
                .roll_deg = eval.roll_deg,
                .focal_length_mm = eval.focal_length_mm,
            },
            .telemetry = tel,
            .optics = .{
                .aperture_fstop = eval.aperture_fstop,
                .focus_distance_m = eval.focus_distance_m,
                .focus_point_uv = s.lens.focus_point_uv,
                .max_coc_px = s.lens.max_coc_px,
                .center_coc_px = fr.center_coc_px,
                .subpixel_layout = s.surface.subpixel_layout,
                .subpixel_visibility = fr.subpixel_visibility,
                .subpixel_peak = s.surface.subpixel_peak,
                .shadowed_by_keyframe = self.findShadowingKeyframe(),
            },
            .framing = fr,
            .png_path = png_path,
            .render_ms = if (png_path != null) render_ms else null,
            .counts = .{
                .states = s.states.len,
                .keyframes = s.keyframes.len,
                .cues = s.cues.len,
                .stems = stem_count,
            },
        };
        try std.json.Stringify.value(body, .{ .emit_null_optional_fields = false }, writer);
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
            const next_media = try video_source.StateMediaSet.init(
                self.allocator,
                self.session.project_dir,
                self.session.current.states,
                self.caps,
                self.session.current.meta.fps,
                false,
            );
            self.session.plane_aspect = next_media.planeAspect();
            self.media = next_media;
            self.tex_sources_hash = self.session.sources_hash;
        }
    }
};

fn applyStageParam(s: *stage_mod.Stage, param: []const u8, val: std.json.Value) !void {
    if (std.mem.eql(u8, param, "surface.subpixel_layout")) {
        const str = switch (val) {
            .string => |st| st,
            else => return error.ExpectedString,
        };
        const layout = try stage_mod.SubpixelLayout.fromString(str);
        s.surface.subpixel_layout = layout.toString();
        return;
    }
    if (std.mem.eql(u8, param, "stage.background_mode")) {
        const str = switch (val) {
            .string => |st| st,
            else => return error.ExpectedString,
        };
        const bg = try stage_mod.BackgroundMode.fromString(str);
        s.stage.background_mode = bg.toString();
        return;
    }

    const num_f64: f64 = switch (val) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => return error.ExpectedNumber,
    };
    if (!std.math.isFinite(num_f64)) return error.NonFiniteParameter;
    const num: f32 = @floatCast(num_f64);

    if (std.mem.eql(u8, param, "lens.focal_length_mm")) {
        s.lens.focal_length_mm = std.math.clamp(num, 18.0, 200.0);
    } else if (std.mem.eql(u8, param, "lens.aperture_fstop")) {
        s.lens.aperture_fstop = std.math.clamp(num, 0.95, 22.0);
    } else if (std.mem.eql(u8, param, "lens.focus_distance_m")) {
        s.lens.focus_distance_m = std.math.clamp(num, 0.05, 50.0);
        s.lens.focus_point_uv = null;
    } else if (std.mem.eql(u8, param, "lens.max_coc_px")) {
        s.lens.max_coc_px = std.math.clamp(num, 0.0, 96.0);
    } else if (std.mem.eql(u8, param, "surface.subpixel_strength")) {
        s.surface.subpixel_strength = std.math.clamp(num, 0.0, 1.0);
    } else if (std.mem.eql(u8, param, "surface.subpixel_peak")) {
        s.surface.subpixel_peak = std.math.clamp(num, 1.05, 6.0);
    } else if (std.mem.eql(u8, param, "surface.pixel_gap")) {
        s.surface.pixel_gap = std.math.clamp(num, 0.0, 0.45);
    } else if (std.mem.eql(u8, param, "surface.glass_reflectivity")) {
        s.surface.glass_reflectivity = std.math.clamp(num, 0.0, 1.0);
    } else if (std.mem.eql(u8, param, "surface.glass_roughness")) {
        s.surface.glass_roughness = std.math.clamp(num, 0.02, 1.0);
    } else if (std.mem.eql(u8, param, "surface.light_pool_intensity")) {
        s.surface.light_pool_intensity = std.math.clamp(num, 0.0, 4.0);
    } else if (std.mem.eql(u8, param, "film.bloom_intensity")) {
        s.film.bloom_intensity = std.math.clamp(num, 0.0, 2.0);
    } else if (std.mem.eql(u8, param, "film.bloom_threshold")) {
        s.film.bloom_threshold = std.math.clamp(num, 0.0, 4.0);
    } else if (std.mem.eql(u8, param, "film.exposure_ev")) {
        s.film.exposure_ev = std.math.clamp(num, -4.0, 4.0);
    } else if (std.mem.eql(u8, param, "film.highlight_shoulder")) {
        s.film.highlight_shoulder = std.math.clamp(num, 0.5, 1.0);
    } else if (std.mem.eql(u8, param, "film.vignette")) {
        s.film.vignette = std.math.clamp(num, 0.0, 1.0);
    } else if (std.mem.eql(u8, param, "film.grain_amount")) {
        s.film.grain_amount = std.math.clamp(num, 0.0, 0.25);
    } else if (std.mem.eql(u8, param, "film.chromatic_aberration")) {
        s.film.chromatic_aberration = std.math.clamp(num, 0.0, 1.0);
    } else if (std.mem.eql(u8, param, "film.axial_ca")) {
        s.film.axial_ca = std.math.clamp(num, 0.0, 0.3);
    } else if (std.mem.eql(u8, param, "stage.bezel_mm")) {
        s.stage.bezel_mm = std.math.clamp(num, 0.0, 50.0);
    } else if (std.mem.eql(u8, param, "stage.corner_radius_px")) {
        s.stage.corner_radius_px = std.math.clamp(num, 0.0, 256.0);
    } else {
        return error.UnknownParameter;
    }
}

fn parseMode(s: []const u8) !pipe_mod.RenderMode {
    if (std.mem.eql(u8, s, "film")) return .film;
    if (std.mem.eql(u8, s, "stage")) return .stage;
    if (std.mem.eql(u8, s, "passes")) return .passes;
    return error.InvalidMode;
}

fn writeRpcOk(writer: *std.Io.Writer, id_val: std.json.Value, raw_result_json: []const u8) !void {
    try writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try std.json.Stringify.value(id_val, .{}, writer);
    try writer.writeAll(",\"result\":");
    try writer.writeAll(raw_result_json);
    try writer.writeByte('}');
}

fn writeRpcErr(writer: *std.Io.Writer, id_val: std.json.Value, code: i32, msg: []const u8) !void {
    try writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try std.json.Stringify.value(id_val, .{}, writer);
    try writer.print(",\"error\":{{\"code\":{d},\"message\":{f}}}}}", .{ code, std.json.fmt(msg, .{}) });
}

fn writeToolResult(writer: *std.Io.Writer, id_val: std.json.Value, text_json: []const u8, is_error: bool) !void {
    try writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try std.json.Stringify.value(id_val, .{}, writer);
    try writer.writeAll(",\"result\":{\"content\":[{\"type\":\"text\",\"text\":");
    try std.json.Stringify.value(text_json, .{}, writer);
    try writer.print("}}],\"isError\":{}}}}}", .{is_error});
}

fn hasKey(obj: ?std.json.ObjectMap, key: []const u8) bool {
    const o = obj orelse return false;
    return o.get(key) != null;
}

fn getStr(obj: ?std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const o = obj orelse return null;
    const v = o.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn getInt(obj: ?std.json.ObjectMap, key: []const u8) ?i64 {
    const o = obj orelse return null;
    const v = o.get(key) orelse return null;
    return switch (v) {
        .integer => |i| i,
        .float => |f| {
            if (!std.math.isFinite(f)) return null;
            if (f < @as(f64, @floatFromInt(std.math.minInt(i64))) or f >= 9223372036854775808.0) return null;
            return @intFromFloat(f);
        },
        else => null,
    };
}

fn getClampedU32(obj: ?std.json.ObjectMap, key: []const u8, default_val: u32, min_val: u32, max_val: u32) !u32 {
    if (!hasKey(obj, key)) return default_val;
    const raw = getInt(obj, key) orelse return error.InvalidArgument;
    if (raw < 0) return error.InvalidArgument;
    const cast_val = std.math.cast(u32, raw) orelse return error.InvalidArgument;
    return std.math.clamp(cast_val, min_val, max_val);
}

fn jsonF32(v: std.json.Value) !f32 {
    const f: f64 = switch (v) {
        .float => |x| x,
        .integer => |i| @floatFromInt(i),
        else => return error.InvalidValueType,
    };
    if (!std.math.isFinite(f)) return error.NonFiniteParameter;
    return @floatCast(f);
}

fn getFloat(obj: ?std.json.ObjectMap, key: []const u8) ?f64 {
    const o = obj orelse return null;
    const v = o.get(key) orelse return null;
    return switch (v) {
        .float => |f| if (std.math.isFinite(f)) f else null,
        .integer => |i| @floatFromInt(i),
        else => null,
    };
}

fn getBool(obj: ?std.json.ObjectMap, key: []const u8) ?bool {
    const o = obj orelse return null;
    const v = o.get(key) orelse return null;
    return switch (v) {
        .bool => |b| b,
        else => null,
    };
}

fn getVec2(obj: ?std.json.ObjectMap, key: []const u8) ?[2]f32 {
    const o = obj orelse return null;
    const v = o.get(key) orelse return null;
    const arr = switch (v) {
        .array => |a| a,
        else => return null,
    };
    if (arr.items.len < 2) return null;
    const x: f64 = switch (arr.items[0]) {
        .float => |f| if (std.math.isFinite(f)) f else return null,
        .integer => |i| @floatFromInt(i),
        else => return null,
    };
    const y: f64 = switch (arr.items[1]) {
        .float => |f| if (std.math.isFinite(f)) f else return null,
        .integer => |i| @floatFromInt(i),
        else => return null,
    };
    return .{ @floatCast(x), @floatCast(y) };
}

fn getVec3(obj: ?std.json.ObjectMap, key: []const u8) ?[3]f32 {
    const o = obj orelse return null;
    const v = o.get(key) orelse return null;
    const arr = switch (v) {
        .array => |a| a,
        else => return null,
    };
    if (arr.items.len < 3) return null;
    var out: [3]f32 = undefined;
    for (0..3) |idx| {
        const val: f64 = switch (arr.items[idx]) {
            .float => |f| if (std.math.isFinite(f)) f else return null,
            .integer => |i| @floatFromInt(i),
            else => return null,
        };
        out[idx] = @floatCast(val);
    }
    return out;
}
