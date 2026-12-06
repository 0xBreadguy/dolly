const std = @import("std");
const kiln = @import("kiln");
const gl_mod = @import("../renderer/gl.zig");
const pipe_mod = @import("../renderer/pipeline.zig");
const gizmos_mod = @import("../renderer/gizmos.zig");
const tex_mod = @import("../renderer/textures.zig");
const cam_mod = @import("../renderer/camera.zig");
const stage_mod = @import("../project/stage.zig");
const timeline_mod = @import("../project/timeline.zig");
const watcher_mod = @import("../project/watcher.zig");

/// Bridges Dolly's 5-pass HDR `Pipeline` into Kiln's two-phase `kiln.gfx.viewport.GpuViewport` hook:
/// - Shares Kiln's `ProgramCache` (`glProgramBinary` disk cache + macOS GL 4.1 Core translation).
/// - Renders Film (56-tap interactive DoF), Stage (orbitable 3D director view + gizmos), or Passes (6-up).
/// - Handles viewport-local normalized UV input: click-to-focus raycasting in Film mode,
///   and 3D orbit/zoom in Stage mode.
/// - Emits semantic 3D camera/focus telemetry into Kiln's `SemanticWriter` (`describe()`).
pub const DollyViewport = struct {
    allocator: std.mem.Allocator,
    session: *watcher_mod.StageSession,

    mode: pipe_mod.RenderMode = .film,
    stage_cam: gizmos_mod.StageCamera = .{},
    interactive_dof_taps: u32 = 56,

    playhead_sec: f64 = 0.0,
    playing: bool = false,
    frame_counter: u64 = 0,

    // Smooth click-to-focus rack animation & visual indicator
    focus_spring: kiln.motion.Spring = kiln.motion.Spring.init(0.72),
    focus_override_active: bool = false,
    last_click_uv: ?[2]f32 = null,
    focus_ping_alpha: f32 = 0.0,

    // Drag state for Stage orbit
    dragging_orbit: bool = false,

    // GL state owned across `gl_generation`
    gl_generation: u32 = 0,
    pipeline: pipe_mod.Pipeline = .{},
    pipeline_ready: bool = false,
    state_textures: std.ArrayListUnmanaged(tex_mod.UiTexture) = .{},
    loaded_revision: u64 = 0,
    loaded_sources_hash: u64 = 0,
    plane_aspect: f32 = 16.0 / 9.0,
    last_eval: timeline_mod.EvaluatedFrame = undefined,
    has_eval: bool = false,
    last_vp_aspect: f32 = 16.0 / 9.0,
    prepare_calls: u64 = 0,
    focus_clicks: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, session: *watcher_mod.StageSession) DollyViewport {
        var self = DollyViewport{
            .allocator = allocator,
            .session = session,
            .plane_aspect = session.plane_aspect,
        };
        const ev = timeline_mod.evaluate(&session.current, 0.0, 0, self.plane_aspect);
        self.focus_spring = kiln.motion.Spring.init(ev.focus_distance_m);
        self.last_eval = ev;
        self.has_eval = true;
        return self;
    }

    pub fn deinit(self: *DollyViewport) void {
        self.releaseGl(true);
        self.state_textures.deinit(self.allocator);
    }

    pub fn hooks(self: *DollyViewport) kiln.gfx.viewport.ViewportHooks {
        return .{
            .ctx = self,
            .prepare = prepareCb,
            .describe = describeCb,
            .on_input = onInputCb,
            .teardown = teardownCb,
        };
    }

    pub fn update(self: *DollyViewport, dt: f32) bool {
        var moving = false;
        if (self.playing) {
            self.playhead_sec += @as(f64, dt);
            const dur = self.session.current.meta.duration_sec;
            if (dur > 0.0 and self.playhead_sec >= dur) {
                self.playhead_sec = @mod(self.playhead_sec, dur);
            }
            self.frame_counter += 1;
            moving = true;
        }
        if (self.focus_override_active) {
            self.focus_spring.step(dt, false);
            if (!self.focus_spring.isSettled()) moving = true;
        }
        if (self.focus_ping_alpha > 0.005) {
            self.focus_ping_alpha = @max(0.0, self.focus_ping_alpha - dt * 1.4);
            moving = true;
        }
        return moving;
    }

    pub fn seekTo(self: *DollyViewport, t_sec: f64) void {
        self.playhead_sec = std.math.clamp(t_sec, 0.0, self.session.current.meta.duration_sec);
        self.focus_override_active = false;
        self.frame_counter = @intFromFloat(@round(self.playhead_sec * @as(f64, @floatFromInt(self.session.current.meta.fps))));
    }

    /// Computes a deterministic retention key so Kiln skips redundant 3D passes at 4 Hz idle when paused.
    pub fn contentKey(self: *const DollyViewport) u64 {
        var h = std.hash.Wyhash.init(0xD011_9E57);
        h.update(std.mem.asBytes(&self.session.revision));
        h.update(std.mem.asBytes(&self.mode));
        h.update(std.mem.asBytes(&self.playhead_sec));
        h.update(std.mem.asBytes(&self.stage_cam));
        h.update(std.mem.asBytes(&self.focus_spring.value));
        h.update(std.mem.asBytes(&self.focus_override_active));
        h.update(std.mem.asBytes(&self.interactive_dof_taps));
        return h.final();
    }

    pub fn currentEval(self: *DollyViewport) timeline_mod.EvaluatedFrame {
        const s = &self.session.current;
        const fidx: u64 = @intFromFloat(@round(self.playhead_sec * @as(f64, @floatFromInt(s.meta.fps))));
        var eval = timeline_mod.evaluate(s, self.playhead_sec, fidx, self.plane_aspect);
        if (self.focus_override_active) {
            eval.focus_distance_m = @max(0.05, self.focus_spring.value);
        }
        self.last_eval = eval;
        self.has_eval = true;
        return eval;
    }

    fn ensureGl(self: *DollyViewport, vp: kiln.gfx.viewport.ViewportContext) bool {
        if (self.gl_generation != vp.gl_generation) {
            self.releaseGl(false);
            self.gl_generation = vp.gl_generation;
        }

        const w: u32 = @intCast(@max(vp.physical.w, 16));
        const h: u32 = @intCast(@max(vp.physical.h, 16));
        self.last_vp_aspect = @as(f32, @floatFromInt(w)) / @as(f32, @floatFromInt(h));

        const caps = gl_mod.GlCaps.fromKiln(vp.caps);
        if (!self.pipeline_ready) {
            self.pipeline = pipe_mod.Pipeline.initWithCache(caps, vp.program_cache, w, h) catch |err| {
                std.log.err("Dolly Pipeline init failed: {}", .{err});
                return false;
            };
            self.pipeline_ready = true;
        } else if (self.pipeline.width != w or self.pipeline.height != h) {
            self.pipeline.resize(w, h) catch |err| {
                std.log.err("Dolly Pipeline resize failed: {}", .{err});
                return false;
            };
        }

        if (self.state_textures.items.len == 0 or self.loaded_revision != self.session.revision) {
            self.reloadStateTextures(caps) catch |err| {
                std.log.err("Dolly state texture load failed: {}", .{err});
                return false;
            };
        }
        return self.state_textures.items.len > 0;
    }

    fn reloadStateTextures(self: *DollyViewport, caps: gl_mod.GlCaps) !void {
        const s = &self.session.current;
        // Skip PNG re-decode for slider edits, but reload whenever state count, paths, or file mtimes change!
        if (self.state_textures.items.len == s.states.len and
            self.loaded_revision != 0 and
            self.loaded_sources_hash == self.session.sources_hash)
        {
            self.loaded_revision = self.session.revision;
            return;
        }

        for (self.state_textures.items) |*t| t.deinit();
        self.state_textures.clearRetainingCapacity();

        for (s.states) |st| {
            const full_path = try std.fs.path.join(self.allocator, &.{ self.session.project_dir, st.source });
            defer self.allocator.free(full_path);
            const tex = try tex_mod.UiTexture.uploadFromPng(self.allocator, full_path, caps);
            try self.state_textures.append(self.allocator, tex);
        }
        if (self.state_textures.items.len > 0) {
            const t0 = self.state_textures.items[0];
            self.plane_aspect = @as(f32, @floatFromInt(t0.width)) / @max(1.0, @as(f32, @floatFromInt(t0.height)));
        }
        self.loaded_revision = self.session.revision;
        self.loaded_sources_hash = self.session.sources_hash;
    }

    fn releaseGl(self: *DollyViewport, gl_valid: bool) void {
        if (self.pipeline_ready) {
            self.pipeline.teardown(gl_valid);
            self.pipeline_ready = false;
        }
        if (gl_valid) {
            for (self.state_textures.items) |*t| t.deinit();
        }
        self.state_textures.clearRetainingCapacity();
        self.loaded_revision = 0;
    }

    fn prepareCb(raw: *anyopaque, vp: kiln.gfx.viewport.ViewportContext) kiln.gfx.viewport.CompositeResult {
        const self: *DollyViewport = @ptrCast(@alignCast(raw));
        if (!self.ensureGl(vp)) return .skip;
        self.prepare_calls += 1;

        const eval = self.currentEval();
        const taps: u32 = if (vp.headless and vp.physical.w >= 3840) 256 else self.interactive_dof_taps;
        const out = self.pipeline.renderFrameWithStageCam(
            &self.session.current,
            &eval,
            self.state_textures.items,
            self.mode,
            .{ .dof_taps = taps },
            false,
            self.stage_cam,
        );

        return .{ .texture = .{
            .tex_id = out.tex,
            .uv_flip_y = true,
            .premultiplied = false,
            .corner_radius = .{ 12, 12, 12, 12 },
            .opacity = 1.0,
        } };
    }

    fn onInputCb(raw: *anyopaque, input: kiln.gfx.viewport.ViewportInput) bool {
        const self: *DollyViewport = @ptrCast(@alignCast(raw));
        switch (self.mode) {
            .stage => {
                switch (input.kind) {
                    .pointer_down => {
                        self.dragging_orbit = true;
                        return true;
                    },
                    .pointer_up => {
                        self.dragging_orbit = false;
                        return true;
                    },
                    .pointer_move => {
                        if (self.dragging_orbit) {
                            self.stage_cam.orbit(input.delta[0], input.delta[1]);
                            return true;
                        }
                        return false;
                    },
                    .wheel => {
                        self.stage_cam.zoom(input.delta[1]);
                        return true;
                    },
                }
            },
            .film => {
                if (input.kind == .pointer_down) {
                    const eval = self.currentEval();
                    const plane_w = self.session.current.stage.plane_width_m;
                    const plane_h = plane_w / @max(0.1, self.plane_aspect);
                    if (cam_mod.raycastUiPlane(
                        eval.camera_pos,
                        eval.camera_target,
                        eval.roll_deg,
                        eval.focal_length_mm,
                        self.last_vp_aspect,
                        input.uv,
                        plane_w,
                        plane_h,
                    )) |hit| {
                        self.focus_spring.setTarget(hit.distance_m, false);
                        self.focus_override_active = true;
                        self.last_click_uv = input.uv;
                        self.focus_ping_alpha = 1.0;
                        self.focus_clicks += 1;

                        // Persist click-to-focus cleanly back into `stage.json`
                        self.session.current.lens.focus_distance_m = hit.distance_m;
                        if (hit.inside_plane) {
                            self.session.current.lens.focus_point_uv = hit.plane_uv;
                        } else {
                            self.session.current.lens.focus_point_uv = null;
                        }
                        self.session.markDirty();
                        return true;
                    }
                }
                return false;
            },
            .passes => return false,
        }
    }

    fn describeCb(raw: *anyopaque, vp: kiln.gfx.viewport.ViewportContext, out: *kiln.layout.semantics.SemanticWriter) void {
        const self: *DollyViewport = @ptrCast(@alignCast(raw));
        const eval = if (self.has_eval) self.last_eval else self.currentEval();
        var val_buf: [128]u8 = undefined;
        const val = std.fmt.bufPrint(
            &val_buf,
            "mode={s} t={d:.2}s focus={d:.2}m f/{d:.1} state={d}",
            .{ @tagName(self.mode), eval.time_sec, eval.focus_distance_m, eval.aperture_fstop, eval.curr_state_idx },
        ) catch "";

        const focus_uv = self.last_click_uv orelse .{ 0.5, 0.5 };
        const fx = vp.logical.x + vp.logical.w * focus_uv[0];
        const fy = vp.logical.y + vp.logical.h * focus_uv[1];
        out.emit(.{
            .id = "stage.camera_focus",
            .role = .viewport_object,
            .label = "Active Cinema Camera & Focus Plane",
            .value = val,
            .actions = .{ .click = true, .drag = true },
        }, .{ .x = fx - 20, .y = fy - 20, .w = 40, .h = 40 });
    }

    fn teardownCb(raw: *anyopaque, gl_valid: bool) void {
        const self: *DollyViewport = @ptrCast(@alignCast(raw));
        self.releaseGl(gl_valid);
    }
};
