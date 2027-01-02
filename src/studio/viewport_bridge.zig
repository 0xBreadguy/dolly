const std = @import("std");
const kiln = @import("kiln");
const gl_mod = @import("../renderer/gl.zig");
const pipe_mod = @import("../renderer/pipeline.zig");
const gizmos_mod = @import("../renderer/gizmos.zig");
const video_source = @import("../renderer/video_source.zig");
const cam_mod = @import("../renderer/camera.zig");
const stage_mod = @import("../project/stage.zig");
const timeline_mod = @import("../project/timeline.zig");
const watcher_mod = @import("../project/watcher.zig");
const edit_mod = @import("../project/edit.zig");
const audio_mod = @import("../audio/modulation.zig");

pub const OpticalProbe = struct {
    uv: [2]f32,
    virtual_px: [2]f32,
    subpixel_vis: f32,
    coc_px: f32,
    depth_m: f32,
    hit_plane: bool,
};

pub const FramingStats = struct {
    plane_min_x: f32,
    plane_max_x: f32,
    plane_min_y: f32,
    plane_max_y: f32,
    screen_coverage: f32,
    fully_in_frame: bool,
    center_coc_px: f32,
    subpixel_visibility: f32,
};

/// Evaluates exact raycasted UI plane depth, signed CoC (px), subpixel visibility (0..1),
/// and virtual pixel coordinates at a normalized viewport UV `[u, v]` in `[0..1]^2`.
pub fn probeAtUv(
    s: *const stage_mod.Stage,
    eval: *const timeline_mod.EvaluatedFrame,
    plane_aspect: f32,
    viewport_aspect: f32,
    uv: [2]f32,
) OpticalProbe {
    const plane_w = s.stage.plane_width_m;
    const plane_h = plane_w / @max(0.1, plane_aspect);
    const clamped_uv = [2]f32{
        std.math.clamp(uv[0], 0.0, 1.0),
        std.math.clamp(uv[1], 0.0, 1.0),
    };
    const hit = cam_mod.raycastUiPlane(
        eval.camera_pos,
        eval.camera_target,
        eval.roll_deg,
        eval.focal_length_mm,
        @max(0.1, viewport_aspect),
        clamped_uv,
        plane_w,
        plane_h,
    ) orelse return .{
        .uv = clamped_uv,
        .virtual_px = .{ 0.0, 0.0 },
        .subpixel_vis = 0.0,
        .coc_px = 0.0,
        .depth_m = eval.focus_distance_m,
        .hit_plane = false,
    };

    const f_m = eval.focal_length_mm * 0.001;
    const denom = @max(0.01, eval.aperture_fstop * @max(0.02, eval.focus_distance_m - f_m));
    const coc_diam = (f_m * f_m / denom) * ((hit.distance_m - eval.focus_distance_m) / hit.distance_m);
    const coc_px = std.math.clamp(0.5 * coc_diam * (1080.0 / 0.024), -s.lens.max_coc_px, s.lens.max_coc_px);
    const world_h_at_d = 2.0 * hit.distance_m * @tan(cam_mod.verticalFovRad(eval.focal_length_mm) * 0.5);
    const vpx_per_screen_px = (@as(f32, @floatFromInt(s.surface.virtual_resolution[1])) / plane_h) *
        (world_h_at_d / @max(1.0, @as(f32, @floatFromInt(s.meta.resolution[1]))));
    const t = std.math.clamp((vpx_per_screen_px - 0.10) / 0.20, 0.0, 1.0);
    const sub_vis = if (hit.inside_plane) 1.0 - (t * t * (3.0 - 2.0 * t)) else 0.0;
    const vx = std.math.clamp(hit.plane_uv[0], 0.0, 1.0) * @as(f32, @floatFromInt(s.surface.virtual_resolution[0]));
    const vy = std.math.clamp(hit.plane_uv[1], 0.0, 1.0) * @as(f32, @floatFromInt(s.surface.virtual_resolution[1]));

    return .{
        .uv = clamped_uv,
        .virtual_px = .{ vx, vy },
        .subpixel_vis = sub_vis,
        .coc_px = coc_px,
        .depth_m = hit.distance_m,
        .hit_plane = hit.inside_plane,
    };
}

/// Objects at or below this opacity can't be clicked: nothing of them is on screen.
pub const PICK_MIN_OPACITY: f32 = 0.001;

/// What a click on the picture focuses on.
pub const FocusPick = struct {
    /// View depth of the clicked point.
    distance_m: f32,
    /// Point on the panel that was hit, or `null` when the click missed every panel.
    uv: ?[2]f32,
    /// Index into `s.objects` of the panel that was hit (`null` on single-plane stages).
    object: ?usize,
};

/// Finds the frontmost visible panel under a viewport point. Screen plates have no depth and
/// hidden objects aren't on screen, so neither can take focus. Flush panels tie in depth; the
/// later one wins because the renderer draws it on top.
pub fn pickFocus(
    s: *const stage_mod.Stage,
    eval: *const timeline_mod.EvaluatedFrame,
    plane_aspect: f32,
    object_aspects: []const f32,
    viewport_aspect: f32,
    uv: [2]f32,
) ?FocusPick {
    if (s.objects) |objs| {
        var best: ?FocusPick = null;
        for (objs, 0..) |*obj, oi| {
            if (obj.effectiveSpace() == .screen) continue;
            const oe = timeline_mod.evaluateObject(obj, eval.time_sec);
            if (oe.opacity <= PICK_MIN_OPACITY) continue;
            const tex_aspect = if (oi < object_aspects.len) object_aspects[oi] else plane_aspect;
            const ow = obj.effectivePlaneWidth(s.stage);
            const oh = ow / stage_mod.croppedAspect(@max(0.1, tex_aspect), oe.uv_rect);
            const hit = cam_mod.raycastTransformedPlane(
                eval.camera_pos,
                eval.camera_target,
                eval.roll_deg,
                eval.focal_length_mm,
                viewport_aspect,
                uv,
                oe.model,
                ow,
                oh,
            ) orelse continue;
            if (!hit.inside_plane) continue;
            if (best) |b| {
                if (hit.distance_m > b.distance_m + 1e-5 * b.distance_m) continue;
            }
            best = .{ .distance_m = hit.distance_m, .uv = hit.plane_uv, .object = oi };
        }
        if (best) |b| return b;
    }
    const plane_w = s.stage.plane_width_m;
    const hit = cam_mod.raycastUiPlane(
        eval.camera_pos,
        eval.camera_target,
        eval.roll_deg,
        eval.focal_length_mm,
        viewport_aspect,
        uv,
        plane_w,
        plane_w / @max(0.1, plane_aspect),
    ) orelse return null;
    // Multi-object stages draw no panel at the origin, so a miss there is only a distance.
    const on_plane = hit.inside_plane and s.objects == null;
    return .{ .distance_m = hit.distance_m, .uv = if (on_plane) hit.plane_uv else null, .object = null };
}

/// Aspect (w/h) of the delivered film, from `meta.resolution`.
pub fn filmAspect(s: *const stage_mod.Stage) f32 {
    return @as(f32, @floatFromInt(s.meta.resolution[0])) / @max(1.0, @as(f32, @floatFromInt(s.meta.resolution[1])));
}

pub const VirtualPxError = error{ InvalidVirtualPx, VirtualPxOutOfBounds, TargetBehindCamera };

/// Projects a UI-plane pixel (`surface.virtual_resolution` space) through the evaluated camera
/// into a viewport of `view_aspect` (w/h). The returned `distance_m` and `plane_uv` do not depend
/// on `view_aspect`; `viewport_uv` and `in_viewport` do. Shared by `act click_to_focus` /
/// `act set_loupe` (`agent/domain.zig`) and the Studio `set_loupe` semantic action (`app.zig`).
pub fn projectVirtualPx(
    s: *const stage_mod.Stage,
    eval: *const timeline_mod.EvaluatedFrame,
    plane_aspect: f32,
    view_aspect: f32,
    vpx: [2]f32,
) VirtualPxError!cam_mod.PlaneProjection {
    if (!std.math.isFinite(vpx[0]) or !std.math.isFinite(vpx[1])) return error.InvalidVirtualPx;
    const vw: f32 = @floatFromInt(@max(@as(u32, 1), s.surface.virtual_resolution[0]));
    const vh: f32 = @floatFromInt(@max(@as(u32, 1), s.surface.virtual_resolution[1]));
    if (vpx[0] < 0.0 or vpx[0] > vw or vpx[1] < 0.0 or vpx[1] > vh) return error.VirtualPxOutOfBounds;
    const plane_w = s.stage.plane_width_m;
    const plane_h = plane_w / @max(0.1, plane_aspect);
    return cam_mod.projectPlaneUvToViewport(
        eval.camera_pos,
        eval.camera_target,
        eval.roll_deg,
        eval.focal_length_mm,
        view_aspect,
        .{ vpx[0] / vw, vpx[1] / vh },
        plane_w,
        plane_h,
    ) orelse error.TargetBehindCamera;
}

/// Raycasts a 32x18 grid across the camera frustum so framing coverage and bounds remain exact
/// even on oblique macro shots where UI plane corners sit behind the camera.
pub fn computeFraming(
    s: *const stage_mod.Stage,
    eval: *const timeline_mod.EvaluatedFrame,
    plane_aspect: f32,
) FramingStats {
    const aspect = @as(f32, @floatFromInt(s.meta.resolution[0])) / @max(1.0, @as(f32, @floatFromInt(s.meta.resolution[1])));
    const plane_w = s.stage.plane_width_m;
    const plane_h = plane_w / @max(0.1, plane_aspect);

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
    const center = probeAtUv(s, eval, plane_aspect, aspect, .{ 0.5, 0.5 });

    return .{
        .plane_min_x = min_x,
        .plane_max_x = max_x,
        .plane_min_y = min_y,
        .plane_max_y = max_y,
        .screen_coverage = coverage,
        .fully_in_frame = in_frame,
        .center_coc_px = center.coc_px,
        .subpixel_visibility = center.subpixel_vis,
    };
}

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
    /// With Loop off, playback stops on the last frame instead of starting over.
    loop: bool = true,
    frame_counter: u64 = 0,

    // Smooth click-to-focus rack animation & visual indicator
    focus_spring: kiln.motion.Spring = kiln.motion.Spring.init(0.72),
    focus_override_active: bool = false,
    last_click_uv: ?[2]f32 = null,
    focus_ping_alpha: f32 = 0.0,

    // Phase 4 Ghost Reticle (`InputSource.agent` focus-rack / viewport indicator)
    ghost_reticle_x: kiln.motion.Spring = kiln.motion.Spring.init(0.5),
    ghost_reticle_y: kiln.motion.Spring = kiln.motion.Spring.init(0.5),
    ghost_reticle_alpha: f32 = 0.0,
    ghost_reticle_active: bool = false,

    // Phase 4 Glass Witness live optical subpixel loupe
    loupe_enabled: bool = false,
    loupe_uv: [2]f32 = .{ 0.5, 0.5 },
    loupe_zoom: f32 = 6.0,

    // Drag state for Stage orbit
    dragging_orbit: bool = false,
    orbit_source: kiln.host.types.InputSource = .user,

    // GL state owned across `gl_generation`
    gl_generation: u32 = 0,
    /// Bumped whenever offscreen still captures touch `pipeline` so keyed `GpuViewport`
    /// retention re-renders the live interactive preview cleanly.
    content_epoch: u64 = 0,
    pipeline: pipe_mod.Pipeline = .{},
    pipeline_ready: bool = false,
    media: ?video_source.SceneMediaSet = null,
    loaded_revision: u64 = 0,
    loaded_sources_hash: u64 = 0,
    plane_aspect: f32 = 16.0 / 9.0,
    /// Source aspects read from disk, for the time before (or without) GL media.
    /// Valid while `cpu_aspects_hash` equals `session.sources_hash`.
    cpu_aspects: []f32 = &.{},
    cpu_aspects_hash: u64 = 0,
    last_eval: timeline_mod.EvaluatedFrame = undefined,
    has_eval: bool = false,
    last_vp_aspect: f32 = 16.0 / 9.0,
    last_logical: kiln.gfx.viewport.LogicalRect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    pointer_blocked_ctx: ?*anyopaque = null,
    pointer_blocked_fn: ?*const fn (ctx: *anyopaque, x: f32, y: f32) bool = null,
    prepare_calls: u64 = 0,
    focus_clicks: u64 = 0,
    /// Set when a click on the picture changed a focus that moves over time, so the studio
    /// can say that a keyframe was changed or added. The studio clears it after reading.
    focus_edit: ?edit_mod.SetResult = null,

    pub fn init(allocator: std.mem.Allocator, session: *watcher_mod.StageSession) DollyViewport {
        var self = DollyViewport{
            .allocator = allocator,
            .session = session,
            .plane_aspect = session.plane_aspect,
        };
        const ev = timeline_mod.evaluateWithAspects(&session.current, 0.0, 0, self.plane_aspect, self.objectAspects());
        self.focus_spring = kiln.motion.Spring.init(ev.focus_distance_m);
        self.last_eval = ev;
        self.has_eval = true;
        return self;
    }

    pub fn deinit(self: *DollyViewport) void {
        self.releaseGl(true);
        self.allocator.free(self.cpu_aspects);
        self.cpu_aspects = &.{};
    }

    /// Source aspect of every `objects[i]`, so preview focus matches export on stages whose
    /// objects have different aspects. Empty on single-plane stages.
    pub fn objectAspects(self: *DollyViewport) []const f32 {
        const objs = self.session.current.objects orelse return &.{};
        if (self.media) |*m| {
            if (m.object_aspects.len == objs.len and self.loaded_sources_hash == self.session.sources_hash) return m.object_aspects;
        }
        if (self.cpu_aspects.len != objs.len or self.cpu_aspects_hash != self.session.sources_hash) {
            const next = audio_mod.resolveObjectAspects(self.allocator, self.session.project_dir, &self.session.current, self.plane_aspect) catch return &.{};
            self.allocator.free(self.cpu_aspects);
            self.cpu_aspects = next;
            self.cpu_aspects_hash = self.session.sources_hash;
        }
        return self.cpu_aspects;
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
                if (self.loop) {
                    self.playhead_sec = @mod(self.playhead_sec, dur);
                } else {
                    self.playhead_sec = dur;
                    self.playing = false;
                }
            }
            self.frame_counter += 1;
            moving = true;
        }
        return self.stepSpringsOnly(dt) or moving;
    }

    /// Steps focus-pull, ping, and Ghost Reticle springs without advancing film playback.
    /// Used by live `kiln_seek` (`frames` / `settle`) so springs settle without drifting `playhead_sec`.
    pub fn stepSpringsOnly(self: *DollyViewport, dt: f32) bool {
        var moving = false;
        if (self.focus_override_active) {
            self.focus_spring.step(dt, false);
            if (self.focus_spring.isSettled()) {
                // The pull has arrived; from here the saved value is what shows.
                self.focus_override_active = false;
            }
            moving = true;
        }
        if (self.focus_ping_alpha > 0.005) {
            self.focus_ping_alpha = @max(0.0, self.focus_ping_alpha - dt * 1.4);
            moving = true;
        }
        if (self.ghost_reticle_active) {
            self.ghost_reticle_x.step(dt, false);
            self.ghost_reticle_y.step(dt, false);
            self.ghost_reticle_alpha = @max(0.0, self.ghost_reticle_alpha - dt * 0.72);
            if (self.ghost_reticle_alpha <= 0.005 and self.ghost_reticle_x.isSettled() and self.ghost_reticle_y.isSettled()) {
                self.ghost_reticle_active = false;
                self.ghost_reticle_alpha = 0.0;
            } else {
                moving = true;
            }
        }
        return moving;
    }

    /// Animates the translucent Ghost Reticle gliding smoothly to an agent-targeted viewport UV.
    pub fn triggerGhostReticle(self: *DollyViewport, uv: [2]f32) void {
        const tx = std.math.clamp(uv[0], 0.02, 0.98);
        const ty = std.math.clamp(uv[1], 0.02, 0.98);
        if (!self.ghost_reticle_active) {
            const start = self.last_click_uv orelse [2]f32{ 0.5, 0.5 };
            self.ghost_reticle_x = kiln.motion.Spring.init(start[0]);
            self.ghost_reticle_y = kiln.motion.Spring.init(start[1]);
        }
        self.ghost_reticle_x.setTarget(tx, false);
        self.ghost_reticle_y.setTarget(ty, false);
        self.ghost_reticle_alpha = 1.0;
        self.ghost_reticle_active = true;
    }

    pub fn currentLoupeProbe(self: *DollyViewport) OpticalProbe {
        const eval = if (self.has_eval) self.last_eval else self.currentEval();
        return probeAtUv(&self.session.current, &eval, self.plane_aspect, self.last_vp_aspect, self.loupe_uv);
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
        h.update(std.mem.asBytes(&self.content_epoch));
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
        var eval = timeline_mod.evaluateWithAspects(s, self.playhead_sec, fidx, self.plane_aspect, self.objectAspects());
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

        if (self.media == null or self.loaded_revision != self.session.revision) {
            self.reloadStateTextures(caps) catch |err| {
                std.log.err("Dolly state texture load failed: {}", .{err});
                return false;
            };
        }
        return if (self.media) |*m| m.hasMedia() else false;
    }

    fn reloadStateTextures(self: *DollyViewport, caps: gl_mod.GlCaps) !void {
        const s = &self.session.current;
        // Skip media re-load for slider edits, but reload whenever states/objects/masks or file mtimes change!
        const count_matches = if (self.media) |*m|
            if (s.objects) |objs|
                m.objects.len == objs.len
            else
                (m.legacy != null and m.legacy.?.states.textures.len == s.states.len)
        else
            false;
        if (count_matches and
            self.loaded_revision != 0 and
            self.loaded_sources_hash == self.session.sources_hash)
        {
            self.loaded_revision = self.session.revision;
            return;
        }

        if (self.media) |*m| {
            m.deinit(true);
            self.media = null;
        }

        const next_media = try video_source.SceneMediaSet.init(
            self.allocator,
            self.session.project_dir,
            s,
            caps,
            false,
        );
        self.plane_aspect = next_media.planeAspect();
        self.media = next_media;
        self.loaded_revision = self.session.revision;
        self.loaded_sources_hash = self.session.sources_hash;
    }

    fn releaseGl(self: *DollyViewport, gl_valid: bool) void {
        if (self.pipeline_ready) {
            self.pipeline.teardown(gl_valid);
            self.pipeline_ready = false;
        }
        if (self.media) |*m| {
            m.deinit(gl_valid);
            self.media = null;
        }
        self.loaded_revision = 0;
    }

    fn prepareCb(raw: *anyopaque, vp: kiln.gfx.viewport.ViewportContext) kiln.gfx.viewport.CompositeResult {
        const self: *DollyViewport = @ptrCast(@alignCast(raw));
        self.last_logical = vp.logical;
        if (!self.ensureGl(vp)) return .skip;
        self.prepare_calls += 1;

        const eval = self.currentEval();
        if (self.media) |*m| {
            m.updateForEval(&self.session.current, &eval) catch |err| {
                std.log.warn("Dolly video state update failed: {}", .{err});
            };
        }
        const taps: u32 = if (vp.headless and vp.physical.w >= 3840) 256 else self.interactive_dof_taps;
        const out = self.pipeline.renderSceneWithStageCam(
            &self.session.current,
            &eval,
            &self.media.?,
            self.mode,
            .{ .dof_taps = taps },
            false,
            self.stage_cam,
        );
        if (out.fbo == 0 or out.tex == 0) return .skip;

        return .{ .texture = .{
            .tex_id = out.tex,
            .uv_flip_y = true,
            .premultiplied = false,
            .corner_radius = .{ 0, 0, 0, 0 },
            .opacity = 1.0,
        } };
    }

    fn onInputCb(raw: *anyopaque, input: kiln.gfx.viewport.ViewportInput) bool {
        const self: *DollyViewport = @ptrCast(@alignCast(raw));
        // Defense-in-depth guard: decline viewport input if Studio chrome owns this logical point.
        if (input.kind == .pointer_down or input.kind == .wheel or !self.dragging_orbit) {
            if (self.pointer_blocked_fn) |blocked| {
                const lx = self.last_logical.x + input.uv[0] * self.last_logical.w;
                const ly = self.last_logical.y + input.uv[1] * self.last_logical.h;
                if (blocked(self.pointer_blocked_ctx.?, lx, ly)) return false;
            }
        }
        switch (self.mode) {
            .stage => {
                switch (input.kind) {
                    .pointer_down => {
                        self.dragging_orbit = true;
                        self.orbit_source = input.source;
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
                if (input.kind == .pointer_move) {
                    self.loupe_uv = input.uv;
                    return false;
                }
                if (input.kind == .pointer_down) {
                    self.loupe_uv = input.uv;
                    if (input.source == .agent) {
                        self.triggerGhostReticle(input.uv);
                    }
                    const eval = self.currentEval();
                    const pick = pickFocus(
                        &self.session.current,
                        &eval,
                        self.plane_aspect,
                        self.objectAspects(),
                        self.last_vp_aspect,
                        input.uv,
                    );
                    if (pick) |hit| {
                        self.focus_spring.setTarget(hit.distance_m, false);
                        self.focus_override_active = true;
                        self.last_click_uv = input.uv;
                        self.focus_ping_alpha = 1.0;
                        self.focus_clicks += 1;

                        // Save the new focus. One undo step takes the whole click back.
                        self.session.checkpointWithSource("Set focus", input.source);
                        const s = &self.session.current;
                        // The primary object is the default target, so it stays un-named.
                        const object: ?[]const u8 = if (hit.object) |oi|
                            (if (edit_mod.primaryFocusObject(s) == oi) null else s.objects.?[oi].id)
                        else
                            null;
                        if (edit_mod.isAnimated(s, .focus)) {
                            // Focus changes over time here, so the click belongs to the
                            // keyframe at the playhead (added if there is none).
                            const t = self.playhead_sec;
                            const point: ?edit_mod.FocusPoint = if (hit.uv) |uv| .{ .object = object, .uv = uv } else null;
                            if (edit_mod.setAnimatedFocusPoint(self.session, t, point, hit.distance_m)) |res| {
                                self.focus_edit = res;
                            } else |_| {
                                self.session.discardCheckpoint();
                            }
                        } else {
                            s.lens.focus_distance_m = hit.distance_m;
                            s.lens.focus_point_uv = hit.uv;
                            s.lens.focus_object = object;
                            if (object != null) s.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V4);
                            self.session.markDirty();
                        }
                        return true;
                    }
                }
                return false;
            },
            .passes => return false,
        }
    }

    pub fn emitViewportSemantics(
        self: *DollyViewport,
        logical: kiln.gfx.viewport.LogicalRect,
        out: *kiln.layout.semantics.SemanticWriter,
    ) void {
        self.last_logical = logical;
        if (logical.w > 0.0 and logical.h > 0.0) {
            self.last_vp_aspect = logical.w / logical.h;
        }
        const eval = if (self.has_eval) self.last_eval else self.currentEval();
        const framing = computeFraming(&self.session.current, &eval, self.plane_aspect);
        var val_buf: [128]u8 = undefined;
        const val = std.fmt.bufPrint(
            &val_buf,
            "mode={s} t={d:.2}s focus={d:.2}m f/{d:.1} state={d}",
            .{ @tagName(self.mode), eval.time_sec, eval.focus_distance_m, eval.aperture_fstop, eval.curr_state_idx },
        ) catch "";
        var meta_buf: [320]u8 = undefined;
        const meta = std.fmt.bufPrint(
            &meta_buf,
            "{{\"mode\":\"{s}\",\"focus_distance_m\":{d:.4},\"aperture_fstop\":{d:.2},\"focal_length_mm\":{d:.1},\"screen_coverage\":{d:.4},\"center_coc_px\":{d:.3},\"subpixel_vis\":{d:.4},\"playhead_sec\":{d:.4}}}",
            .{
                @tagName(self.mode),
                eval.focus_distance_m,
                eval.aperture_fstop,
                eval.focal_length_mm,
                framing.screen_coverage,
                framing.center_coc_px,
                framing.subpixel_visibility,
                eval.time_sec,
            },
        ) catch null;

        const focus_uv = self.last_click_uv orelse .{ 0.5, 0.5 };
        const fx = logical.x + logical.w * focus_uv[0];
        const fy = logical.y + logical.h * focus_uv[1];
        out.emit(.{
            .id = "stage.camera_focus",
            .role = .viewport_object,
            .label = "Active Cinema Camera & Focus Plane",
            .value = val,
            .actions = .{ .click = true, .drag = true },
            .meta_json = meta,
        }, .{ .x = fx - 20, .y = fy - 20, .w = 40, .h = 40 });

        if (self.loupe_enabled and self.mode == .film) {
            const pr = probeAtUv(&self.session.current, &eval, self.plane_aspect, self.last_vp_aspect, self.loupe_uv);
            var lval_buf: [128]u8 = undefined;
            const lval = std.fmt.bufPrint(
                &lval_buf,
                "depth={d:.2}m coc={d:.2}px subpx={d:.0}%",
                .{ pr.depth_m, pr.coc_px, pr.subpixel_vis * 100.0 },
            ) catch "";
            var lmeta_buf: [256]u8 = undefined;
            const lmeta = std.fmt.bufPrint(
                &lmeta_buf,
                "{{\"uv\":[{d:.4},{d:.4}],\"virtual_px\":[{d:.1},{d:.1}],\"subpixel_vis\":{d:.4},\"coc_px\":{d:.3},\"depth_m\":{d:.4}}}",
                .{ pr.uv[0], pr.uv[1], pr.virtual_px[0], pr.virtual_px[1], pr.subpixel_vis, pr.coc_px, pr.depth_m },
            ) catch null;
            const lx = logical.x + logical.w * pr.uv[0];
            const ly = logical.y + logical.h * pr.uv[1];
            out.emit(.{
                .id = "stage.loupe",
                .role = .viewport_object,
                .label = "Glass Witness Optical Subpixel Loupe",
                .value = lval,
                .meta_json = lmeta,
            }, .{ .x = lx - 24, .y = ly - 24, .w = 48, .h = 48 });
        }
    }

    /// Emits `stage.camera_focus` and `stage.loupe` semantic nodes directly in pure-CPU hosts
    /// where `kiln.gfx.renderer.Renderer` does not invoke `GpuViewport.describe`.
    pub fn emitDirectSemantics(
        self: *DollyViewport,
        logical: kiln.gfx.viewport.LogicalRect,
        sem: *kiln.layout.semantics.SemanticTree,
    ) void {
        if (sem.find("stage.camera_focus") != null) return;
        var w = kiln.layout.semantics.SemanticWriter{
            .tree = sem,
            .clip_bounds = .{ .x = logical.x, .y = logical.y, .w = logical.w, .h = logical.h },
        };
        self.emitViewportSemantics(logical, &w);
    }

    fn describeCb(raw: *anyopaque, vp: kiln.gfx.viewport.ViewportContext, out: *kiln.layout.semantics.SemanticWriter) void {
        const self: *DollyViewport = @ptrCast(@alignCast(raw));
        self.emitViewportSemantics(vp.logical, out);
    }

    fn teardownCb(raw: *anyopaque, gl_valid: bool) void {
        const self: *DollyViewport = @ptrCast(@alignCast(raw));
        self.releaseGl(gl_valid);
    }
};
