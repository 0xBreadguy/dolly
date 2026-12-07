const std = @import("std");
const kiln = @import("kiln");
const gl_mod = @import("gl.zig");
const gl = gl_mod.c;
const shaders = @import("shaders.zig");
const gizmos_mod = @import("gizmos.zig");
const cam_mod = @import("camera.zig");
const stage_mod = @import("../project/stage.zig");
const timeline_mod = @import("../project/timeline.zig");
const tex_mod = @import("textures.zig");
const video_source = @import("video_source.zig");

pub const RenderMode = enum {
    film,
    stage,
    passes,
};

pub const VideoFrameKeys = struct {
    /// Exact decoded video frame index uploaded for `curr_state_idx` (null for static PNGs).
    curr_frame: ?u64 = null,
    /// Exact decoded video frame index uploaded for `next_state_idx` (null for static PNGs).
    next_frame: ?u64 = null,
};

pub const FrameOpticalHashes = struct {
    pass13: [32]u8,
    pass4: [32]u8,
    has_grain: bool,
};

pub const RenderQuality = struct {
    dof_taps: u32 = 256,
    /// When true (and `mode == .film`), skips Passes 1–3 when the exact Passes 1–3 optical
    /// hash matches the previous rendered `.film` frame.
    enable_held_skip: bool = false,
    video_keys: ?VideoFrameKeys = null,
};

pub const RenderOutput = struct {
    fbo: gl.GLuint,
    tex: gl.GLuint,
    passes13_skipped: bool = false,
};

pub const NEAR_PLANE_M: f32 = 0.02;
pub const FAR_PLANE_M: f32 = 100.0;
/// Slight inward margin past `NEAR_PLANE_M` so CPU-clipped UI quad vertices stay
/// strictly inside `gl_Position.z >= -gl_Position.w` after float32 vertex math
/// (prevents Apple's OpenGL Software Renderer from dropping subsequent draws).
const NEAR_CLIP_DEPTH_M: f32 = NEAR_PLANE_M + 1e-4;

pub const PlaneVert = extern struct {
    x: f32,
    y: f32,
    u: f32,
    v: f32,
};

/// Base inflated UI quad (+1.5% margin on each edge for full SDF AA ramp under roll),
/// ordered CCW when viewed from +Z.
pub const BASE_PLANE_QUAD = blk: {
    const m: f32 = 0.015;
    const lo: f32 = -0.5 - m;
    const hi: f32 = 0.5 + m;
    const uv_lo: f32 = -m;
    const uv_hi: f32 = 1.0 + m;
    break :blk [4]PlaneVert{
        .{ .x = lo, .y = lo, .u = uv_lo, .v = uv_hi },
        .{ .x = hi, .y = lo, .u = uv_hi, .v = uv_hi },
        .{ .x = hi, .y = hi, .u = uv_hi, .v = uv_lo },
        .{ .x = lo, .y = hi, .u = uv_lo, .v = uv_lo },
    };
};

pub const ClippedPlaneTris = struct {
    verts: [9]PlaneVert = undefined,
    count: usize = 0,
};

fn planeVertViewDepth(v: PlaneVert, plane_w: f32, plane_h: f32, view: *const cam_mod.Mat4) f32 {
    const wx = v.x * plane_w;
    const wy = v.y * plane_h;
    const view_z = view[2] * wx + view[6] * wy + view[14];
    return -view_z;
}

/// Clips the inflated 3D UI quad against `view_depth >= NEAR_CLIP_DEPTH_M` on the CPU
/// (Sutherland-Hodgman against 1 half-space -> convex 0..5-gon -> fan of 0..3 triangles).
/// When all 4 corners are in front of the near plane, emits the exact unclipped 2-triangle quad.
pub fn clipQuadToNearPlane(
    plane_w: f32,
    plane_h: f32,
    view: *const cam_mod.Mat4,
) ClippedPlaneTris {
    var poly: [5]PlaneVert = undefined;
    var poly_len: usize = 0;

    var depths: [4]f32 = undefined;
    for (BASE_PLANE_QUAD, 0..) |v, i| {
        depths[i] = planeVertViewDepth(v, plane_w, plane_h, view) - NEAR_CLIP_DEPTH_M;
    }

    for (0..4) |i| {
        const curr = BASE_PLANE_QUAD[i];
        const next = BASE_PLANE_QUAD[(i + 1) % 4];
        const d_curr = depths[i];
        const d_next = depths[(i + 1) % 4];
        const curr_in = d_curr >= 0.0;
        const next_in = d_next >= 0.0;

        if (curr_in) {
            poly[poly_len] = curr;
            poly_len += 1;
        }
        if (curr_in != next_in and d_curr != 0.0 and d_next != 0.0) {
            const denom = d_curr - d_next;
            const t = if (@abs(denom) > 1e-9) std.math.clamp(d_curr / denom, 0.0, 1.0) else 0.5;
            poly[poly_len] = .{
                .x = curr.x + (next.x - curr.x) * t,
                .y = curr.y + (next.y - curr.y) * t,
                .u = curr.u + (next.u - curr.u) * t,
                .v = curr.v + (next.v - curr.v) * t,
            };
            poly_len += 1;
        }
    }

    var out: ClippedPlaneTris = .{};
    if (poly_len < 3) return out;
    var i: usize = 1;
    while (i + 1 < poly_len) : (i += 1) {
        out.verts[out.count + 0] = poly[0];
        out.verts[out.count + 1] = poly[i];
        out.verts[out.count + 2] = poly[i + 1];
        out.count += 3;
    }
    return out;
}

/// Fixed multi-pass GLES 3.1/3.2 / OpenGL 4.1 Core HDR Render Graph:
/// Pass 1:   Scene HDR (RGBA16F RGB + Camera-space depth in Alpha, + R8 coverage MRT)
/// Pass 2a:  16x16 Tile CoC classification (maxAbsCoc, maxNearCoc, hasPlane)
/// Pass 2b:  Tile CoC dilation by ceil(maxCoc / 16)
/// Pass 2c:  Tile-accelerated Golden-angle spiral DoF (IGN jitter + axial CA -> RGBA16F)
/// Pass 3:   Dual-tier Bloom (1/4-res Karis prefilter + 1/4 & 1/8 tight separable Gaussian)
/// Pass 4:   Filmic Composite & Grade (straight-alpha un-premultiply for transparent -> RGBA8)
/// Pass 5:   Viewport Mode Router (Film | Stage 3D Director View + Gizmos | 3x2 Passes Grid)
pub const Pipeline = struct {
    width: u32 = 0,
    height: u32 = 0,
    tile_w: u32 = 0,
    tile_h: u32 = 0,
    bloom_q_w: u32 = 0,
    bloom_q_h: u32 = 0,
    bloom_e_w: u32 = 0,
    bloom_e_h: u32 = 0,

    // Geometry
    plane_vao: gl.GLuint = 0,
    plane_vbo: gl.GLuint = 0,
    empty_vao: gl.GLuint = 0,
    gizmos: gizmos_mod.GizmoBatch = .{},

    // Programs
    bg_prog: gl.GLuint = 0,
    win_prog: gl.GLuint = 0,
    tile_build_prog: gl.GLuint = 0,
    tile_dilate_prog: gl.GLuint = 0,
    dof_prog: gl.GLuint = 0,
    bloom_pre_prog: gl.GLuint = 0,
    bloom_down_prog: gl.GLuint = 0,
    bloom_blur_prog: gl.GLuint = 0,
    comp_prog: gl.GLuint = 0,
    passes_prog: gl.GLuint = 0,
    line_prog: gl.GLuint = 0,

    // FBOs & attachments
    scene_fbo: gl.GLuint = 0,
    scene_tex: gl.GLuint = 0,
    scene_cov_tex: gl.GLuint = 0,
    scene_depth_rb: gl.GLuint = 0,

    tile_fbo: [2]gl.GLuint = .{ 0, 0 },
    tile_tex: [2]gl.GLuint = .{ 0, 0 },

    dof_fbo: gl.GLuint = 0,
    dof_tex: gl.GLuint = 0,
    dof_cov_tex: gl.GLuint = 0,

    bloom_q_fbo: [2]gl.GLuint = .{ 0, 0 },
    bloom_q_tex: [2]gl.GLuint = .{ 0, 0 },

    bloom_e_fbo: [2]gl.GLuint = .{ 0, 0 },
    bloom_e_tex: [2]gl.GLuint = .{ 0, 0 },

    final_fbo: gl.GLuint = 0,
    final_tex: gl.GLuint = 0,
    final_depth_rb: gl.GLuint = 0,
    final_hdr: bool = false,

    passes_fbo: gl.GLuint = 0,
    passes_tex: gl.GLuint = 0,

    /// Held-Time 4K cache: SHA-256 of every optical input to Passes 1–3 for the currently
    /// populated `dof_tex` / `dof_cov_tex` / `bloom_q_tex[0]` / `bloom_e_tex[0]` FBOs.
    last_pass13_hash: ?[32]u8 = null,

    pub fn init(caps: gl_mod.GlCaps, width: u32, height: u32) !Pipeline {
        return initWithCache(caps, null, width, height);
    }

    /// Initializes the render graph, optionally linking every shader through Kiln's shared
    /// `ProgramCache` (giving `glProgramBinary` disk caching + macOS OpenGL 4.1 Core translation).
    pub fn initWithCache(
        caps: gl_mod.GlCaps,
        program_cache: ?*kiln.gfx.shaders.ProgramCache,
        width: u32,
        height: u32,
    ) !Pipeline {
        return initWithCacheAndPrecision(caps, program_cache, width, height, false);
    }

    /// Initializes the render graph with optional `GL_RGBA16F` high-precision final output targets
    /// (used by 10-bit/16-bit `ProRes 4444` export via Kiln `v0.3.0` GPU quant pack).
    pub fn initWithCacheAndPrecision(
        caps: gl_mod.GlCaps,
        program_cache: ?*kiln.gfx.shaders.ProgramCache,
        width: u32,
        height: u32,
        high_precision_output: bool,
    ) !Pipeline {
        if (!caps.has_color_buffer_float) {
            std.log.err("GPU lacks GL_EXT_color_buffer_float (required for RGBA16F HDR targets).", .{});
            return error.MissingFloatFramebufferSupport;
        }

        var self = Pipeline{
            .final_hdr = high_precision_output,
        };
        errdefer self.teardown(true);

        self.bg_prog = try linkProg(program_cache, shaders.FULLSCREEN_VERT, shaders.BG_FRAG, "bg");
        self.win_prog = try linkProg(program_cache, shaders.WINDOW_VERT, shaders.WINDOW_FRAG, "window");
        self.tile_build_prog = try linkProg(program_cache, shaders.FULLSCREEN_VERT, shaders.DOF_TILE_BUILD_FRAG, "dof_tile_build");
        self.tile_dilate_prog = try linkProg(program_cache, shaders.FULLSCREEN_VERT, shaders.DOF_TILE_DILATE_FRAG, "dof_tile_dilate");
        self.dof_prog = try linkProg(program_cache, shaders.FULLSCREEN_VERT, shaders.DOF_FRAG, "dof");
        self.bloom_pre_prog = try linkProg(program_cache, shaders.FULLSCREEN_VERT, shaders.BLOOM_PREFILTER_FRAG, "bloom_prefilter");
        self.bloom_down_prog = try linkProg(program_cache, shaders.FULLSCREEN_VERT, shaders.BLOOM_DOWN_FRAG, "bloom_down");
        self.bloom_blur_prog = try linkProg(program_cache, shaders.FULLSCREEN_VERT, shaders.BLOOM_BLUR_FRAG, "bloom_blur");
        self.comp_prog = try linkProg(program_cache, shaders.FULLSCREEN_VERT, shaders.COMPOSITE_FRAG, "composite");
        self.passes_prog = try linkProg(program_cache, shaders.FULLSCREEN_VERT, shaders.PASSES_FRAG, "passes");
        self.line_prog = try linkProg(program_cache, gizmos_mod.LINE_VERT, gizmos_mod.LINE_FRAG, "gizmo_lines");

        // Dynamic VBO sized for up to 3 near-plane-clipped triangles (9 vertices).
        gl.glGenVertexArrays(1, &self.plane_vao);
        gl.glGenBuffers(1, &self.plane_vbo);
        gl.glBindVertexArray(self.plane_vao);
        gl.glBindBuffer(gl.GL_ARRAY_BUFFER, self.plane_vbo);
        gl.glBufferData(gl.GL_ARRAY_BUFFER, 9 * @sizeOf(PlaneVert), null, gl.GL_DYNAMIC_DRAW);
        gl.glEnableVertexAttribArray(0);
        gl.glVertexAttribPointer(0, 2, gl.GL_FLOAT, gl.GL_FALSE, @sizeOf(PlaneVert), null);
        gl.glEnableVertexAttribArray(1);
        gl.glVertexAttribPointer(1, 2, gl.GL_FLOAT, gl.GL_FALSE, @sizeOf(PlaneVert), @ptrFromInt(2 * @sizeOf(f32)));

        gl.glGenVertexArrays(1, &self.empty_vao);
        gl.glBindVertexArray(0);

        self.gizmos = gizmos_mod.GizmoBatch.init();

        try self.resize(width, height);
        return self;
    }

    pub fn deinit(self: *Pipeline) void {
        self.teardown(true);
    }

    pub fn teardown(self: *Pipeline, gl_valid: bool) void {
        self.gizmos.teardown(gl_valid);
        if (gl_valid) {
            self.destroyTargets();
            if (self.plane_vbo != 0) gl.glDeleteBuffers(1, &self.plane_vbo);
            if (self.plane_vao != 0) gl.glDeleteVertexArrays(1, &self.plane_vao);
            if (self.empty_vao != 0) gl.glDeleteVertexArrays(1, &self.empty_vao);
            if (self.bg_prog != 0) gl.glDeleteProgram(self.bg_prog);
            if (self.win_prog != 0) gl.glDeleteProgram(self.win_prog);
            if (self.tile_build_prog != 0) gl.glDeleteProgram(self.tile_build_prog);
            if (self.tile_dilate_prog != 0) gl.glDeleteProgram(self.tile_dilate_prog);
            if (self.dof_prog != 0) gl.glDeleteProgram(self.dof_prog);
            if (self.bloom_pre_prog != 0) gl.glDeleteProgram(self.bloom_pre_prog);
            if (self.bloom_down_prog != 0) gl.glDeleteProgram(self.bloom_down_prog);
            if (self.bloom_blur_prog != 0) gl.glDeleteProgram(self.bloom_blur_prog);
            if (self.comp_prog != 0) gl.glDeleteProgram(self.comp_prog);
            if (self.passes_prog != 0) gl.glDeleteProgram(self.passes_prog);
            if (self.line_prog != 0) gl.glDeleteProgram(self.line_prog);
        }
        self.* = .{};
    }

    fn destroyTargets(self: *Pipeline) void {
        if (self.scene_fbo != 0) gl.glDeleteFramebuffers(1, &self.scene_fbo);
        if (self.scene_tex != 0) gl.glDeleteTextures(1, &self.scene_tex);
        if (self.scene_cov_tex != 0) gl.glDeleteTextures(1, &self.scene_cov_tex);
        if (self.scene_depth_rb != 0) gl.glDeleteRenderbuffers(1, &self.scene_depth_rb);

        for (0..2) |i| {
            if (self.tile_fbo[i] != 0) gl.glDeleteFramebuffers(1, &self.tile_fbo[i]);
            if (self.tile_tex[i] != 0) gl.glDeleteTextures(1, &self.tile_tex[i]);
            if (self.bloom_q_fbo[i] != 0) gl.glDeleteFramebuffers(1, &self.bloom_q_fbo[i]);
            if (self.bloom_q_tex[i] != 0) gl.glDeleteTextures(1, &self.bloom_q_tex[i]);
            if (self.bloom_e_fbo[i] != 0) gl.glDeleteFramebuffers(1, &self.bloom_e_fbo[i]);
            if (self.bloom_e_tex[i] != 0) gl.glDeleteTextures(1, &self.bloom_e_tex[i]);
        }

        if (self.dof_fbo != 0) gl.glDeleteFramebuffers(1, &self.dof_fbo);
        if (self.dof_tex != 0) gl.glDeleteTextures(1, &self.dof_tex);
        if (self.dof_cov_tex != 0) gl.glDeleteTextures(1, &self.dof_cov_tex);

        if (self.final_fbo != 0) gl.glDeleteFramebuffers(1, &self.final_fbo);
        if (self.final_tex != 0) gl.glDeleteTextures(1, &self.final_tex);
        if (self.final_depth_rb != 0) gl.glDeleteRenderbuffers(1, &self.final_depth_rb);

        if (self.passes_fbo != 0) gl.glDeleteFramebuffers(1, &self.passes_fbo);
        if (self.passes_tex != 0) gl.glDeleteTextures(1, &self.passes_tex);

        self.scene_fbo = 0;
        self.scene_tex = 0;
        self.scene_cov_tex = 0;
        self.scene_depth_rb = 0;
        self.tile_fbo = .{ 0, 0 };
        self.tile_tex = .{ 0, 0 };
        self.dof_fbo = 0;
        self.dof_tex = 0;
        self.dof_cov_tex = 0;
        self.bloom_q_fbo = .{ 0, 0 };
        self.bloom_q_tex = .{ 0, 0 };
        self.bloom_e_fbo = .{ 0, 0 };
        self.bloom_e_tex = .{ 0, 0 };
        self.final_fbo = 0;
        self.final_tex = 0;
        self.final_depth_rb = 0;
        self.passes_fbo = 0;
        self.passes_tex = 0;
        self.last_pass13_hash = null;
    }

    /// Invalidates the Held-Time 4K Passes 1–3 FBO cache (call whenever state textures are
    /// reloaded or between independent export segments).
    pub fn invalidateHeldCache(self: *Pipeline) void {
        self.last_pass13_hash = null;
    }

    /// Computes exact SHA-256 optical input digests for Passes 1–3 (`pass13`) and Pass 4
    /// (`pass4`). When two consecutive `.film` frames share `pass13`, Passes 1–3 produce
    /// mathematically identical HDR DoF + Bloom FBOs. When they also share `pass4` (which
    /// requires `grain_amount <= 0.0001` or identical `frame_index`), Pass 4 output is
    /// bit-identical as well.
    pub fn computeFrameOpticalHashes(
        self: *const Pipeline,
        s: *const stage_mod.Stage,
        eval: *const timeline_mod.EvaluatedFrame,
        state_textures: []const tex_mod.UiTexture,
        mode: RenderMode,
        quality: RenderQuality,
        transparent_override: bool,
    ) FrameOpticalHashes {
        const w_f: f32 = @floatFromInt(self.width);
        const h_f: f32 = @floatFromInt(self.height);
        const aspect: f32 = w_f / @max(1.0, h_f);

        const curr_tex = state_textures[eval.curr_state_idx];
        const next_tex = state_textures[eval.next_state_idx];

        const fov_y = cam_mod.verticalFovRad(eval.focal_length_mm);
        const half_tan_y = @tan(fov_y * 0.5);
        const view = cam_mod.lookAtWithRoll(eval.camera_pos, eval.camera_target, eval.roll_deg);
        const cam_right = cam_mod.Vec3{ view[0], view[4], view[8] };
        const cam_up = cam_mod.Vec3{ view[1], view[5], view[9] };
        const cam_fwd = cam_mod.Vec3{ -view[2], -view[6], -view[10] };

        const bg_mode_enum: stage_mod.BackgroundMode = if (mode == .stage)
            .void
        else if (transparent_override)
            .transparent
        else
            stage_mod.BackgroundMode.fromString(s.stage.background_mode) catch .cyclorama;
        const bg_mode_i: i32 = switch (bg_mode_enum) {
            .void => 0,
            .cyclorama => 1,
            .transparent => 2,
        };
        const is_transparent: i32 = if (bg_mode_enum == .transparent) 1 else 0;
        const subpixel_layout_enum = stage_mod.SubpixelLayout.fromString(s.surface.subpixel_layout) catch .rgb_stripe;

        var h13 = OpticalHasher.init();
        h13.putU32(self.width);
        h13.putU32(self.height);
        h13.putBool(self.final_hdr);
        h13.putU32(@backingInt(mode));
        h13.putI32(bg_mode_i);
        h13.putI32(is_transparent);
        h13.putVec3(s.stage.background_color);
        h13.putVec3(s.stage.cyclorama_inner);
        h13.putVec3(s.stage.cyclorama_outer);
        h13.putF32(s.stage.plane_width_m);
        h13.putF32(s.stage.corner_radius_px);
        h13.putF32(s.stage.bezel_mm);

        // Plane aspect derives from state_textures[0]
        h13.putU32(state_textures[0].width);
        h13.putU32(state_textures[0].height);

        // Active & next state textures + video frame keys
        h13.putU64(eval.curr_state_idx);
        h13.putU32(curr_tex.id);
        h13.putU32(curr_tex.width);
        h13.putU32(curr_tex.height);
        h13.putF32(eval.transition_mix);
        h13.putU64(eval.next_state_idx);
        h13.putU32(next_tex.id);
        h13.putU32(next_tex.width);
        h13.putU32(next_tex.height);

        const curr_is_video = eval.curr_state_idx < s.states.len and video_source.isVideoPath(s.states[eval.curr_state_idx].source);
        h13.putBool(curr_is_video);
        if (curr_is_video) {
            if (quality.video_keys) |vk| {
                if (vk.curr_frame) |cf| {
                    h13.putBool(true);
                    h13.putU64(cf);
                } else {
                    h13.putBool(false);
                    h13.putF64(eval.time_sec);
                }
            } else {
                h13.putBool(false);
                h13.putF64(eval.time_sec);
            }
        }
        const next_active = eval.transition_mix > 0.001 and eval.next_state_idx < s.states.len;
        const next_is_video = next_active and video_source.isVideoPath(s.states[eval.next_state_idx].source);
        h13.putBool(next_is_video);
        if (next_is_video) {
            if (quality.video_keys) |vk| {
                if (vk.next_frame) |nf| {
                    h13.putBool(true);
                    h13.putU64(nf);
                } else {
                    h13.putBool(false);
                    h13.putF64(eval.time_sec);
                }
            } else {
                h13.putBool(false);
                h13.putF64(eval.time_sec);
            }
        }

        // Camera pose & projection
        h13.putVec3(eval.camera_pos);
        h13.putVec3(eval.camera_target);
        h13.putF32(eval.roll_deg);
        h13.putF32(eval.focal_length_mm);
        h13.putF32(half_tan_y);
        h13.putVec3(cam_right);
        h13.putVec3(cam_up);
        h13.putVec3(cam_fwd);

        // Surface & lighting
        h13.putU32(s.surface.virtual_resolution[0]);
        h13.putU32(s.surface.virtual_resolution[1]);
        h13.putU32(@intCast(@backingInt(subpixel_layout_enum)));
        h13.putF32(s.surface.subpixel_strength);
        h13.putF32(s.surface.subpixel_peak);
        h13.putF32(s.surface.pixel_gap);
        h13.putF32(s.surface.glass_reflectivity);
        h13.putF32(s.surface.glass_roughness);
        h13.putF32(eval.light_pool_intensity);
        h13.putVec3(eval.light_pool_pos);
        h13.putVec2(s.surface.light_pool_spread);
        h13.putVec3(s.surface.light_pool_color);

        // Lens & DoF (Pass 2a/2b/2c)
        h13.putF32(eval.aperture_fstop);
        h13.putF32(eval.focus_distance_m);
        h13.putF32(s.lens.max_coc_px);
        h13.putU32(@min(quality.dof_taps, 256));
        h13.putF32(s.film.axial_ca);

        // Bloom (Pass 3)
        h13.putF32(s.film.bloom_threshold);
        h13.putF32(s.film.bloom_radius);

        const pass13 = h13.final();

        // Pass 4 (Composite & Grade)
        const has_grain = s.film.grain_amount > 0.0001;
        const grain_frame_idx: u32 = if (has_grain) @truncate(eval.frame_index) else 0;
        var h4 = OpticalHasher.init();
        h4.putBytes(&pass13);
        h4.putF32(s.film.bloom_intensity);
        h4.putF32(eval.exposure_ev);
        h4.putF32(s.film.highlight_shoulder);
        h4.putF32(s.film.vignette);
        h4.putF32(s.film.grain_amount);
        h4.putF32(s.film.grain_size);
        h4.putF32(s.film.chromatic_aberration);
        h4.putU32(grain_frame_idx);
        h4.putU32(s.meta.seed);
        h4.putI32(is_transparent);
        h4.putF32(aspect);

        return .{
            .pass13 = pass13,
            .pass4 = h4.final(),
            .has_grain = has_grain,
        };
    }

    pub fn resize(self: *Pipeline, width: u32, height: u32) !void {
        const w = @max(@as(u32, 16), width);
        const h = @max(@as(u32, 16), height);
        if (self.width == w and self.height == h and self.scene_fbo != 0) return;
        self.destroyTargets();

        self.width = w;
        self.height = h;
        self.tile_w = @max(@as(u32, 1), (w + 15) / 16);
        self.tile_h = @max(@as(u32, 1), (h + 15) / 16);
        self.bloom_q_w = @max(@as(u32, 1), w / 4);
        self.bloom_q_h = @max(@as(u32, 1), h / 4);
        self.bloom_e_w = @max(@as(u32, 1), w / 8);
        self.bloom_e_h = @max(@as(u32, 1), h / 8);

        const draw_bufs_2 = [_]gl.GLenum{ gl.GL_COLOR_ATTACHMENT0, gl.GL_COLOR_ATTACHMENT1 };

        // Pass 1: Scene RGBA16F + R8 coverage + Depth24
        self.scene_tex = createRenderTex(w, h, gl_mod.GL_RGBA16F, gl.GL_RGBA, gl_mod.GL_HALF_FLOAT, gl.GL_LINEAR);
        self.scene_cov_tex = createRenderTex(w, h, gl_mod.GL_R8, gl.GL_RED, gl.GL_UNSIGNED_BYTE, gl.GL_LINEAR);
        gl.glGenRenderbuffers(1, &self.scene_depth_rb);
        gl.glBindRenderbuffer(gl.GL_RENDERBUFFER, self.scene_depth_rb);
        gl.glRenderbufferStorage(gl.GL_RENDERBUFFER, gl.GL_DEPTH_COMPONENT24, @intCast(w), @intCast(h));

        gl.glGenFramebuffers(1, &self.scene_fbo);
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.scene_fbo);
        gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT0, gl.GL_TEXTURE_2D, self.scene_tex, 0);
        gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT1, gl.GL_TEXTURE_2D, self.scene_cov_tex, 0);
        gl.glFramebufferRenderbuffer(gl.GL_FRAMEBUFFER, gl.GL_DEPTH_ATTACHMENT, gl.GL_RENDERBUFFER, self.scene_depth_rb);
        gl.glDrawBuffers(2, &draw_bufs_2);
        try checkFbo("scene");

        // Pass 2a/2b: 16x16 CoC tile textures (RGBA16F, nearest)
        for (0..2) |i| {
            self.tile_tex[i] = createRenderTex(self.tile_w, self.tile_h, gl_mod.GL_RGBA16F, gl.GL_RGBA, gl_mod.GL_HALF_FLOAT, gl.GL_NEAREST);
            gl.glGenFramebuffers(1, &self.tile_fbo[i]);
            gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.tile_fbo[i]);
            gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT0, gl.GL_TEXTURE_2D, self.tile_tex[i], 0);
            try checkFbo("tile");
        }

        // Pass 2c: DoF RGBA16F + R8 coverage
        self.dof_tex = createRenderTex(w, h, gl_mod.GL_RGBA16F, gl.GL_RGBA, gl_mod.GL_HALF_FLOAT, gl.GL_LINEAR);
        self.dof_cov_tex = createRenderTex(w, h, gl_mod.GL_R8, gl.GL_RED, gl.GL_UNSIGNED_BYTE, gl.GL_LINEAR);
        gl.glGenFramebuffers(1, &self.dof_fbo);
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.dof_fbo);
        gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT0, gl.GL_TEXTURE_2D, self.dof_tex, 0);
        gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT1, gl.GL_TEXTURE_2D, self.dof_cov_tex, 0);
        gl.glDrawBuffers(2, &draw_bufs_2);
        try checkFbo("dof");

        // Pass 3: Dual-tier Bloom (1/4 res tight + 1/8 res wide halation)
        for (0..2) |i| {
            self.bloom_q_tex[i] = createRenderTex(self.bloom_q_w, self.bloom_q_h, gl_mod.GL_RGBA16F, gl.GL_RGBA, gl_mod.GL_HALF_FLOAT, gl.GL_LINEAR);
            gl.glGenFramebuffers(1, &self.bloom_q_fbo[i]);
            gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.bloom_q_fbo[i]);
            gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT0, gl.GL_TEXTURE_2D, self.bloom_q_tex[i], 0);
            try checkFbo("bloom_q");

            self.bloom_e_tex[i] = createRenderTex(self.bloom_e_w, self.bloom_e_h, gl_mod.GL_RGBA16F, gl.GL_RGBA, gl_mod.GL_HALF_FLOAT, gl.GL_LINEAR);
            gl.glGenFramebuffers(1, &self.bloom_e_fbo[i]);
            gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.bloom_e_fbo[i]);
            gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT0, gl.GL_TEXTURE_2D, self.bloom_e_tex[i], 0);
            try checkFbo("bloom_e");
        }

        // Pass 4: Final Film / Stage (RGBA8 by default, RGBA16F for 10/16-bit ProRes 4444) + Depth24
        const out_internal_fmt: gl.GLint = if (self.final_hdr) @intCast(gl_mod.GL_RGBA16F) else gl.GL_RGBA8;
        const out_type: gl.GLenum = if (self.final_hdr) gl_mod.GL_HALF_FLOAT else gl.GL_UNSIGNED_BYTE;
        self.final_tex = createRenderTex(w, h, out_internal_fmt, gl.GL_RGBA, out_type, gl.GL_LINEAR);
        gl.glGenRenderbuffers(1, &self.final_depth_rb);
        gl.glBindRenderbuffer(gl.GL_RENDERBUFFER, self.final_depth_rb);
        gl.glRenderbufferStorage(gl.GL_RENDERBUFFER, gl.GL_DEPTH_COMPONENT24, @intCast(w), @intCast(h));
        gl.glGenFramebuffers(1, &self.final_fbo);
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.final_fbo);
        gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT0, gl.GL_TEXTURE_2D, self.final_tex, 0);
        gl.glFramebufferRenderbuffer(gl.GL_FRAMEBUFFER, gl.GL_DEPTH_ATTACHMENT, gl.GL_RENDERBUFFER, self.final_depth_rb);
        try checkFbo("final");

        // Pass 5: 6-up Passes breakdown
        self.passes_tex = createRenderTex(w, h, out_internal_fmt, gl.GL_RGBA, out_type, gl.GL_LINEAR);
        gl.glGenFramebuffers(1, &self.passes_fbo);
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.passes_fbo);
        gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT0, gl.GL_TEXTURE_2D, self.passes_tex, 0);
        try checkFbo("passes");

        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, 0);
    }

    pub fn renderFrame(
        self: *Pipeline,
        s: *const stage_mod.Stage,
        eval: *const timeline_mod.EvaluatedFrame,
        state_textures: []const tex_mod.UiTexture,
        mode: RenderMode,
        quality: RenderQuality,
        transparent_override: bool,
    ) RenderOutput {
        return self.renderFrameWithStageCam(s, eval, state_textures, mode, quality, transparent_override, null);
    }

    pub fn renderFrameWithStageCam(
        self: *Pipeline,
        s: *const stage_mod.Stage,
        eval: *const timeline_mod.EvaluatedFrame,
        state_textures: []const tex_mod.UiTexture,
        mode: RenderMode,
        quality: RenderQuality,
        transparent_override: bool,
        stage_cam_opt: ?gizmos_mod.StageCamera,
    ) RenderOutput {
        const w_f: f32 = @floatFromInt(self.width);
        const h_f: f32 = @floatFromInt(self.height);
        const aspect: f32 = w_f / @max(1.0, h_f);

        const curr_tex = state_textures[eval.curr_state_idx];
        const next_tex = state_textures[eval.next_state_idx];
        const plane_aspect = @as(f32, @floatFromInt(state_textures[0].width)) /
            @max(1.0, @as(f32, @floatFromInt(state_textures[0].height)));
        const plane_w = s.stage.plane_width_m;
        const plane_h = plane_w / plane_aspect;

        const is_stage = (mode == .stage);
        const stage_cam = stage_cam_opt orelse gizmos_mod.StageCamera{};

        const active_pos = if (is_stage) stage_cam.eye() else eval.camera_pos;
        const active_target = if (is_stage) stage_cam.target else eval.camera_target;
        const active_roll: f32 = if (is_stage) 0.0 else eval.roll_deg;
        const fov_y = if (is_stage) (42.0 * std.math.pi / 180.0) else cam_mod.verticalFovRad(eval.focal_length_mm);
        const half_tan_y = @tan(fov_y * 0.5);
        const view = cam_mod.lookAtWithRoll(active_pos, active_target, active_roll);
        const proj = cam_mod.perspective(fov_y, aspect, NEAR_PLANE_M, FAR_PLANE_M);
        const cam_right = cam_mod.Vec3{ view[0], view[4], view[8] };
        const cam_up = cam_mod.Vec3{ view[1], view[5], view[9] };
        const cam_fwd = cam_mod.Vec3{ -view[2], -view[6], -view[10] };

        const bg_mode_enum: stage_mod.BackgroundMode = if (is_stage)
            .void
        else if (transparent_override)
            .transparent
        else
            stage_mod.BackgroundMode.fromString(s.stage.background_mode) catch .cyclorama;
        const bg_mode_i: i32 = switch (bg_mode_enum) {
            .void => 0,
            .cyclorama => 1,
            .transparent => 2,
        };
        const is_transparent: i32 = if (bg_mode_enum == .transparent) 1 else 0;
        const subpixel_layout_enum = stage_mod.SubpixelLayout.fromString(s.surface.subpixel_layout) catch .rgb_stripe;

        const corner_norm = s.stage.corner_radius_px / @max(1.0, @as(f32, @floatFromInt(s.surface.virtual_resolution[1])));
        const corner_m = corner_norm * plane_h;
        const bezel_norm = (s.stage.bezel_mm * 0.001) / @max(0.05, plane_h);

        // Defensive GL state reset (Kiln M2 safe; also clears prior-frame FBO texture bindings
        // on units 0..3 so no render target remains bound as a sampler during feedback passes).
        gl.glDisable(gl.GL_SCISSOR_TEST);
        gl.glDisable(gl.GL_BLEND);
        gl.glDisable(gl.GL_CULL_FACE);
        gl.glDisable(gl.GL_DEPTH_TEST);
        gl.glColorMask(gl.GL_TRUE, gl.GL_TRUE, gl.GL_TRUE, gl.GL_TRUE);
        gl.glDepthMask(gl.GL_TRUE);
        for (0..4) |unit| {
            gl.glActiveTexture(@intCast(gl.GL_TEXTURE0 + unit));
            gl.glBindTexture(gl.GL_TEXTURE_2D, 0);
        }
        gl.glActiveTexture(gl.GL_TEXTURE0);

        const coc_scale = h_f / 1080.0;

        // Held-Time 4K: when consecutive `.film` frames share the exact Passes 1–3 optical hash,
        // `dof_tex`, `dof_cov_tex`, `bloom_q_tex[0]`, and `bloom_e_tex[0]` already hold the exact
        // bit-identical HDR buffers — skip Passes 1–3 and jump directly to Pass 4 Composite/Grain.
        var skip_passes_1_to_3 = false;
        var current_pass13_hash: ?[32]u8 = null;
        if (mode == .film and quality.enable_held_skip) {
            const hashes = self.computeFrameOpticalHashes(s, eval, state_textures, mode, quality, transparent_override);
            current_pass13_hash = hashes.pass13;
            if (self.last_pass13_hash) |prev_hash| {
                if (std.mem.eql(u8, &prev_hash, &hashes.pass13)) {
                    skip_passes_1_to_3 = true;
                }
            }
        } else {
            self.last_pass13_hash = null;
        }

        if (!skip_passes_1_to_3) {
            // -------------------------------------------------------------------
            // PASS 1: Scene HDR + World-Space Backdrop + Camera-Space Depth in Alpha
            // -------------------------------------------------------------------
            gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.scene_fbo);
            gl.glViewport(0, 0, @intCast(self.width), @intCast(self.height));
            gl.glDisable(gl.GL_DEPTH_TEST);
            gl.glDepthMask(gl.GL_TRUE);
            if (gl_mod.is_macos) {
                // Desktop OpenGL 4.1 Core: prefer `glClearDepth` over the ES-compat
                // `glClearDepthf` (Apple's Software Renderer can ignore `glClearDepthf`).
                gl_mod.glClearDepth(1.0);
            } else {
                gl.glClearDepthf(1.0);
            }
            gl.glClear(gl.GL_DEPTH_BUFFER_BIT);

            gl.glUseProgram(self.bg_prog);
            setInt(self.bg_prog, "uBgMode", bg_mode_i);
            setVec3(self.bg_prog, "uBgColor", if (is_stage) .{ 0.015, 0.017, 0.023 } else s.stage.background_color);
            setVec3(self.bg_prog, "uCycInner", s.stage.cyclorama_inner);
            setVec3(self.bg_prog, "uCycOuter", s.stage.cyclorama_outer);
            setFloat(self.bg_prog, "uAspect", aspect);
            setFloat(self.bg_prog, "uHalfTanY", half_tan_y);
            setVec3(self.bg_prog, "uCamPos", active_pos);
            setVec3(self.bg_prog, "uCamRight", cam_right);
            setVec3(self.bg_prog, "uCamUp", cam_up);
            setVec3(self.bg_prog, "uCamFwd", cam_fwd);
            setVec2(self.bg_prog, "uPlaneSize", .{ plane_w, plane_h });
            setFloat(self.bg_prog, "uCornerRadiusM", corner_m);
            setVec3(self.bg_prog, "uLightPoolPos", eval.light_pool_pos);
            gl.glBindVertexArray(self.empty_vao);
            gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);

            // 1b: 3D UI Window plane (single quad; always write depth for Stage gizmo occlusion)
            gl.glEnable(gl.GL_DEPTH_TEST);
            gl.glDepthFunc(gl.GL_ALWAYS);
            gl.glUseProgram(self.win_prog);
            setVec2(self.win_prog, "uPlaneSize", .{ plane_w, plane_h });
            setMat4(self.win_prog, "uView", &view);
            setMat4(self.win_prog, "uProj", &proj);

            gl.glActiveTexture(gl.GL_TEXTURE0);
            gl.glBindTexture(gl.GL_TEXTURE_2D, curr_tex.id);
            setInt(self.win_prog, "uFrameCurr", 0);
            gl.glActiveTexture(gl.GL_TEXTURE1);
            gl.glBindTexture(gl.GL_TEXTURE_2D, next_tex.id);
            setInt(self.win_prog, "uFrameNext", 1);
            setFloat(self.win_prog, "uTransitionMix", eval.transition_mix);

            setVec2(self.win_prog, "uVirtualRes", .{
                @floatFromInt(s.surface.virtual_resolution[0]),
                @floatFromInt(s.surface.virtual_resolution[1]),
            });
            setInt(self.win_prog, "uSubpixelLayout", @intCast(@backingInt(subpixel_layout_enum)));
            setFloat(self.win_prog, "uSubpixelStrength", s.surface.subpixel_strength);
            setFloat(self.win_prog, "uSubpixelPeak", s.surface.subpixel_peak);
            setFloat(self.win_prog, "uPixelGap", s.surface.pixel_gap);

            setVec3(self.win_prog, "uCamPos", active_pos);
            setVec3(self.win_prog, "uCamRight", cam_right);
            setVec3(self.win_prog, "uCamUp", cam_up);
            setVec3(self.win_prog, "uCamFwd", cam_fwd);
            setFloat(self.win_prog, "uHalfTanY", half_tan_y);
            setFloat(self.win_prog, "uGlassReflectivity", s.surface.glass_reflectivity);
            setFloat(self.win_prog, "uGlassRoughness", s.surface.glass_roughness);
            setFloat(self.win_prog, "uLightPoolIntensity", eval.light_pool_intensity);
            setVec3(self.win_prog, "uLightPoolPos", eval.light_pool_pos);
            setVec2(self.win_prog, "uLightPoolSpread", s.surface.light_pool_spread);
            setVec3(self.win_prog, "uLightPoolColor", s.surface.light_pool_color);
            setFloat(self.win_prog, "uCornerRadiusNorm", corner_norm);
            setFloat(self.win_prog, "uCornerRadiusM", corner_m);
            setFloat(self.win_prog, "uBezelNorm", bezel_norm);

            setInt(self.win_prog, "uBgMode", bg_mode_i);
            setVec3(self.win_prog, "uBgColor", if (is_stage) .{ 0.015, 0.017, 0.023 } else s.stage.background_color);
            setVec3(self.win_prog, "uCycInner", s.stage.cyclorama_inner);
            setVec3(self.win_prog, "uCycOuter", s.stage.cyclorama_outer);
            setVec2(self.win_prog, "uViewportRes", .{ w_f, h_f });

            const clipped_quad = clipQuadToNearPlane(plane_w, plane_h, &view);
            if (clipped_quad.count >= 3) {
                gl.glBindVertexArray(self.plane_vao);
                gl.glBindBuffer(gl.GL_ARRAY_BUFFER, self.plane_vbo);
                gl.glBufferSubData(
                    gl.GL_ARRAY_BUFFER,
                    0,
                    @intCast(clipped_quad.count * @sizeOf(PlaneVert)),
                    &clipped_quad.verts,
                );
                gl.glDrawArrays(gl.GL_TRIANGLES, 0, @intCast(clipped_quad.count));
            }
            gl.glDepthFunc(gl.GL_LESS);
            gl.glDisable(gl.GL_DEPTH_TEST);

            // -------------------------------------------------------------------
            // STAGE MODE FAST PATH: Grade Pass 1 -> Copy Depth -> 3D Director Gizmos
            // -------------------------------------------------------------------
            if (is_stage) {
                gl.glBindVertexArray(self.empty_vao);
                gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.final_fbo);
                gl.glViewport(0, 0, @intCast(self.width), @intCast(self.height));
                gl.glUseProgram(self.comp_prog);

                gl.glActiveTexture(gl.GL_TEXTURE0);
                gl.glBindTexture(gl.GL_TEXTURE_2D, self.scene_tex);
                setInt(self.comp_prog, "uDofTex", 0);
                gl.glActiveTexture(gl.GL_TEXTURE1);
                gl.glBindTexture(gl.GL_TEXTURE_2D, self.scene_cov_tex);
                setInt(self.comp_prog, "uDofCovTex", 1);
                gl.glActiveTexture(gl.GL_TEXTURE2);
                gl.glBindTexture(gl.GL_TEXTURE_2D, self.scene_tex);
                setInt(self.comp_prog, "uBloomTightTex", 2);
                gl.glActiveTexture(gl.GL_TEXTURE3);
                gl.glBindTexture(gl.GL_TEXTURE_2D, self.scene_tex);
                setInt(self.comp_prog, "uBloomWideTex", 3);

                setFloat(self.comp_prog, "uBloomIntensity", 0.0);
                setFloat(self.comp_prog, "uExposureEv", eval.exposure_ev);
                setFloat(self.comp_prog, "uHighlightShoulder", s.film.highlight_shoulder);
                setFloat(self.comp_prog, "uVignette", 0.14);
                setFloat(self.comp_prog, "uGrainAmount", 0.0);
                setFloat(self.comp_prog, "uGrainSize", 1.0);
                setFloat(self.comp_prog, "uChromaticAberration", 0.0);
                setUint(self.comp_prog, "uFrameIndex", 0);
                setUint(self.comp_prog, "uSeed", s.meta.seed);
                setInt(self.comp_prog, "uTransparentBg", 0);
                setFloat(self.comp_prog, "uAspect", aspect);
                gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);

                // Blit depth buffer from Pass 1 so 3D gizmos occlude cleanly behind the UI plane
                gl.glBindFramebuffer(gl.GL_READ_FRAMEBUFFER, self.scene_fbo);
                gl.glBindFramebuffer(gl.GL_DRAW_FRAMEBUFFER, self.final_fbo);
                gl.glBlitFramebuffer(
                    0,
                    0,
                    @intCast(self.width),
                    @intCast(self.height),
                    0,
                    0,
                    @intCast(self.width),
                    @intCast(self.height),
                    gl.GL_DEPTH_BUFFER_BIT,
                    gl.GL_NEAREST,
                );
                gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.final_fbo);

                const film_aspect: f32 = @as(f32, @floatFromInt(s.meta.resolution[0])) /
                    @max(1.0, @as(f32, @floatFromInt(s.meta.resolution[1])));
                self.gizmos.buildStageGizmos(s, eval, plane_w, plane_h, film_aspect);
                const vp_mat = cam_mod.mulMat4(proj, view);
                self.gizmos.draw(self.line_prog, &vp_mat);
                gl.glBindVertexArray(0);
                return .{ .fbo = self.final_fbo, .tex = self.final_tex };
            }

            const max_coc_px = s.lens.max_coc_px * coc_scale;

            // -------------------------------------------------------------------
            // PASS 2a: 16x16 Tile CoC Classification
            // -------------------------------------------------------------------
            gl.glBindVertexArray(self.empty_vao);
            gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.tile_fbo[0]);
            gl.glViewport(0, 0, @intCast(self.tile_w), @intCast(self.tile_h));
            gl.glUseProgram(self.tile_build_prog);
            gl.glActiveTexture(gl.GL_TEXTURE0);
            gl.glBindTexture(gl.GL_TEXTURE_2D, self.scene_tex);
            setInt(self.tile_build_prog, "uSceneTex", 0);
            gl.glActiveTexture(gl.GL_TEXTURE1);
            gl.glBindTexture(gl.GL_TEXTURE_2D, self.scene_cov_tex);
            setInt(self.tile_build_prog, "uCoverageTex", 1);
            setIvec2(self.tile_build_prog, "uSceneSize", .{ @intCast(self.width), @intCast(self.height) });
            setFloat(self.tile_build_prog, "uViewportHeight", h_f);
            setFloat(self.tile_build_prog, "uFocalLengthM", eval.focal_length_mm * 0.001);
            setFloat(self.tile_build_prog, "uApertureFstop", eval.aperture_fstop);
            setFloat(self.tile_build_prog, "uFocusDistanceM", eval.focus_distance_m);
            setFloat(self.tile_build_prog, "uMaxCocPx", max_coc_px);
            gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);

            // -------------------------------------------------------------------
            // PASS 2b: Dilate Tile CoC Bounds
            // -------------------------------------------------------------------
            gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.tile_fbo[1]);
            gl.glViewport(0, 0, @intCast(self.tile_w), @intCast(self.tile_h));
            gl.glUseProgram(self.tile_dilate_prog);
            gl.glActiveTexture(gl.GL_TEXTURE0);
            gl.glBindTexture(gl.GL_TEXTURE_2D, self.tile_tex[0]);
            setInt(self.tile_dilate_prog, "uTileSrc", 0);
            setIvec2(self.tile_dilate_prog, "uTileSize", .{ @intCast(self.tile_w), @intCast(self.tile_h) });
            const tile_rad: i32 = @intFromFloat(@ceil(max_coc_px / 16.0));
            setInt(self.tile_dilate_prog, "uTileRadius", @min(tile_rad, 8));
            gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);

            // -------------------------------------------------------------------
            // PASS 2c: Tile-Accelerated Golden-Angle Spiral DoF
            // -------------------------------------------------------------------
            gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.dof_fbo);
            gl.glViewport(0, 0, @intCast(self.width), @intCast(self.height));
            gl.glUseProgram(self.dof_prog);

            gl.glActiveTexture(gl.GL_TEXTURE0);
            gl.glBindTexture(gl.GL_TEXTURE_2D, self.scene_tex);
            setInt(self.dof_prog, "uSceneTex", 0);
            gl.glActiveTexture(gl.GL_TEXTURE1);
            gl.glBindTexture(gl.GL_TEXTURE_2D, self.scene_cov_tex);
            setInt(self.dof_prog, "uCoverageTex", 1);
            gl.glActiveTexture(gl.GL_TEXTURE2);
            gl.glBindTexture(gl.GL_TEXTURE_2D, self.tile_tex[1]);
            setInt(self.dof_prog, "uTileTex", 2);

            setIvec2(self.dof_prog, "uTileSize", .{ @intCast(self.tile_w), @intCast(self.tile_h) });
            setVec2(self.dof_prog, "uTexelSize", .{ 1.0 / w_f, 1.0 / h_f });
            setFloat(self.dof_prog, "uViewportHeight", h_f);
            setFloat(self.dof_prog, "uFocalLengthM", eval.focal_length_mm * 0.001);
            setFloat(self.dof_prog, "uApertureFstop", eval.aperture_fstop);
            setFloat(self.dof_prog, "uFocusDistanceM", eval.focus_distance_m);
            setFloat(self.dof_prog, "uMaxCocPx", max_coc_px);
            setInt(self.dof_prog, "uTapCount", @intCast(@min(quality.dof_taps, 256)));
            setFloat(self.dof_prog, "uAxialCA", s.film.axial_ca);
            setInt(self.dof_prog, "uTransparentBg", is_transparent);
            gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);

            // -------------------------------------------------------------------
            // PASS 3: Dual-Tier Anti-Ghost Bloom (1/4 tight + 1/8 wide halation)
            // -------------------------------------------------------------------
            gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.bloom_q_fbo[0]);
            gl.glViewport(0, 0, @intCast(self.bloom_q_w), @intCast(self.bloom_q_h));
            gl.glUseProgram(self.bloom_pre_prog);
            gl.glActiveTexture(gl.GL_TEXTURE0);
            gl.glBindTexture(gl.GL_TEXTURE_2D, self.dof_tex);
            setInt(self.bloom_pre_prog, "uDofTex", 0);
            setVec2(self.bloom_pre_prog, "uSrcTexelSize", .{ 1.0 / w_f, 1.0 / h_f });
            setFloat(self.bloom_pre_prog, "uThreshold", s.film.bloom_threshold);
            gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);

            const qw_f: f32 = @floatFromInt(self.bloom_q_w);
            const qh_f: f32 = @floatFromInt(self.bloom_q_h);
            const r_tight = std.math.clamp(s.film.bloom_radius, 0.5, 1.6);
            gl.glUseProgram(self.bloom_blur_prog);
            setInt(self.bloom_blur_prog, "uSrcTex", 0);
            for (0..2) |p| {
                const mult: f32 = if (p == 0) 1.0 else 1.25;
                gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.bloom_q_fbo[1]);
                gl.glBindTexture(gl.GL_TEXTURE_2D, self.bloom_q_tex[0]);
                setVec2(self.bloom_blur_prog, "uDirection", .{ (r_tight * mult) / qw_f, 0.0 });
                gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);

                gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.bloom_q_fbo[0]);
                gl.glBindTexture(gl.GL_TEXTURE_2D, self.bloom_q_tex[1]);
                setVec2(self.bloom_blur_prog, "uDirection", .{ 0.0, (r_tight * mult) / qh_f });
                gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);
            }

            const ew_f: f32 = @floatFromInt(self.bloom_e_w);
            const eh_f: f32 = @floatFromInt(self.bloom_e_h);
            gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.bloom_e_fbo[0]);
            gl.glViewport(0, 0, @intCast(self.bloom_e_w), @intCast(self.bloom_e_h));
            gl.glUseProgram(self.bloom_down_prog);
            gl.glBindTexture(gl.GL_TEXTURE_2D, self.bloom_q_tex[0]);
            setInt(self.bloom_down_prog, "uSrcTex", 0);
            setVec2(self.bloom_down_prog, "uSrcTexelSize", .{ 1.0 / qw_f, 1.0 / qh_f });
            gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);

            gl.glUseProgram(self.bloom_blur_prog);
            setInt(self.bloom_blur_prog, "uSrcTex", 0);
            for (0..2) |p| {
                const mult: f32 = if (p == 0) 1.1 else 1.45;
                gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.bloom_e_fbo[1]);
                gl.glBindTexture(gl.GL_TEXTURE_2D, self.bloom_e_tex[0]);
                setVec2(self.bloom_blur_prog, "uDirection", .{ (r_tight * mult) / ew_f, 0.0 });
                gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);

                gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.bloom_e_fbo[0]);
                gl.glBindTexture(gl.GL_TEXTURE_2D, self.bloom_e_tex[1]);
                setVec2(self.bloom_blur_prog, "uDirection", .{ 0.0, (r_tight * mult) / eh_f });
                gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);
            }

            self.last_pass13_hash = current_pass13_hash;
        }

        // -------------------------------------------------------------------
        // PASS 4: Filmic Composite & Grade
        // -------------------------------------------------------------------
        gl.glBindVertexArray(self.empty_vao);
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.final_fbo);
        gl.glViewport(0, 0, @intCast(self.width), @intCast(self.height));
        gl.glUseProgram(self.comp_prog);

        gl.glActiveTexture(gl.GL_TEXTURE0);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.dof_tex);
        setInt(self.comp_prog, "uDofTex", 0);
        gl.glActiveTexture(gl.GL_TEXTURE1);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.dof_cov_tex);
        setInt(self.comp_prog, "uDofCovTex", 1);
        gl.glActiveTexture(gl.GL_TEXTURE2);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.bloom_q_tex[0]);
        setInt(self.comp_prog, "uBloomTightTex", 2);
        gl.glActiveTexture(gl.GL_TEXTURE3);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.bloom_e_tex[0]);
        setInt(self.comp_prog, "uBloomWideTex", 3);

        const has_grain = s.film.grain_amount > 0.0001;
        setFloat(self.comp_prog, "uBloomIntensity", s.film.bloom_intensity);
        setFloat(self.comp_prog, "uExposureEv", eval.exposure_ev);
        setFloat(self.comp_prog, "uHighlightShoulder", s.film.highlight_shoulder);
        setFloat(self.comp_prog, "uVignette", s.film.vignette);
        setFloat(self.comp_prog, "uGrainAmount", s.film.grain_amount);
        setFloat(self.comp_prog, "uGrainSize", s.film.grain_size * coc_scale);
        setFloat(self.comp_prog, "uChromaticAberration", s.film.chromatic_aberration);
        // Key film grain by `eval.frame_index` when grain is active; when grain is disabled,
        // keep spatial +/-0.5 LSB anti-banding dither static (`0`) so held frames are bit-identical.
        setUint(self.comp_prog, "uFrameIndex", if (has_grain) @truncate(eval.frame_index) else 0);
        setUint(self.comp_prog, "uSeed", s.meta.seed);
        setInt(self.comp_prog, "uTransparentBg", is_transparent);
        setFloat(self.comp_prog, "uAspect", aspect);
        gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);

        if (mode == .film) {
            gl.glBindVertexArray(0);
            return .{
                .fbo = self.final_fbo,
                .tex = self.final_tex,
                .passes13_skipped = skip_passes_1_to_3,
            };
        }

        // -------------------------------------------------------------------
        // PASS 5: 6-Up Passes Diagnostic Breakdown
        // -------------------------------------------------------------------
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.passes_fbo);
        gl.glViewport(0, 0, @intCast(self.width), @intCast(self.height));
        gl.glUseProgram(self.passes_prog);

        gl.glActiveTexture(gl.GL_TEXTURE0);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.scene_tex);
        setInt(self.passes_prog, "uSceneTex", 0);
        gl.glActiveTexture(gl.GL_TEXTURE1);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.dof_tex);
        setInt(self.passes_prog, "uDofTex", 1);
        gl.glActiveTexture(gl.GL_TEXTURE2);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.bloom_q_tex[0]);
        setInt(self.passes_prog, "uBloomTex", 2);
        gl.glActiveTexture(gl.GL_TEXTURE3);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.final_tex);
        setInt(self.passes_prog, "uFinalTex", 3);

        setFloat(self.passes_prog, "uFocusDistanceM", eval.focus_distance_m);
        setVec2(self.passes_prog, "uViewportRes", .{ w_f, h_f });
        gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);
        gl.glBindVertexArray(0);

        return .{ .fbo = self.passes_fbo, .tex = self.passes_tex };
    }

    /// Test/inspection helper that reads RGBA8 pixels from `fbo`. Export and still paths
    /// use `kiln.headless.readback.ReadbackRing` instead.
    pub fn readbackRgba8(self: *const Pipeline, fbo: gl.GLuint, out_rgba: []u8) void {
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, fbo);
        gl.glPixelStorei(gl.GL_PACK_ALIGNMENT, 1);
        gl.glReadPixels(0, 0, @intCast(self.width), @intCast(self.height), gl.GL_RGBA, gl.GL_UNSIGNED_BYTE, out_rgba.ptr);
    }
};

const OpticalHasher = struct {
    h: std.crypto.hash.sha2.Sha256,

    fn init() OpticalHasher {
        return .{ .h = std.crypto.hash.sha2.Sha256.init(.{}) };
    }

    fn putBytes(self: *OpticalHasher, b: []const u8) void {
        self.h.update(b);
    }

    fn putBool(self: *OpticalHasher, v: bool) void {
        const b = [1]u8{@intFromBool(v)};
        self.h.update(&b);
    }

    fn putU32(self: *OpticalHasher, v: u32) void {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, v, .little);
        self.h.update(&buf);
    }

    fn putI32(self: *OpticalHasher, v: i32) void {
        self.putU32(@bitCast(v));
    }

    fn putU64(self: *OpticalHasher, v: u64) void {
        var buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &buf, v, .little);
        self.h.update(&buf);
    }

    fn putF32(self: *OpticalHasher, v: f32) void {
        // Canonicalize -0.0 to +0.0 so numerically identical floats always hash identically.
        const bits: u32 = if (v == 0.0) 0 else @bitCast(v);
        self.putU32(bits);
    }

    fn putF64(self: *OpticalHasher, v: f64) void {
        const bits: u64 = if (v == 0.0) 0 else @bitCast(v);
        self.putU64(bits);
    }

    fn putVec2(self: *OpticalHasher, v: [2]f32) void {
        self.putF32(v[0]);
        self.putF32(v[1]);
    }

    fn putVec3(self: *OpticalHasher, v: [3]f32) void {
        self.putF32(v[0]);
        self.putF32(v[1]);
        self.putF32(v[2]);
    }

    fn final(self: *OpticalHasher) [32]u8 {
        return self.h.finalResult();
    }
};

fn linkProg(
    cache_opt: ?*kiln.gfx.shaders.ProgramCache,
    vert_src: []const u8,
    frag_src: []const u8,
    label: []const u8,
) !gl.GLuint {
    if (cache_opt) |cache| {
        return cache.link(vert_src, frag_src);
    }
    return shaders.compileProgram(vert_src, frag_src, label);
}

fn createRenderTex(w: u32, h: u32, internal_fmt: gl.GLint, fmt: gl.GLenum, ty: gl.GLenum, filter: gl.GLint) gl.GLuint {
    var tex: gl.GLuint = 0;
    gl.glGenTextures(1, &tex);
    gl.glBindTexture(gl.GL_TEXTURE_2D, tex);
    gl.glTexImage2D(gl.GL_TEXTURE_2D, 0, internal_fmt, @intCast(w), @intCast(h), 0, fmt, ty, null);
    gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MIN_FILTER, filter);
    gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MAG_FILTER, filter);
    gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_WRAP_S, gl.GL_CLAMP_TO_EDGE);
    gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_WRAP_T, gl.GL_CLAMP_TO_EDGE);
    return tex;
}

fn checkFbo(label: []const u8) !void {
    const st = gl.glCheckFramebufferStatus(gl.GL_FRAMEBUFFER);
    if (st != gl.GL_FRAMEBUFFER_COMPLETE) {
        std.log.err("Framebuffer '{s}' incomplete: 0x{x}", .{ label, st });
        return error.FboIncomplete;
    }
}

fn setInt(prog: gl.GLuint, name: [:0]const u8, v: i32) void {
    const loc = gl.glGetUniformLocation(prog, name.ptr);
    if (loc >= 0) gl.glUniform1i(loc, v);
}

fn setIvec2(prog: gl.GLuint, name: [:0]const u8, v: [2]i32) void {
    const loc = gl.glGetUniformLocation(prog, name.ptr);
    if (loc >= 0) gl.glUniform2i(loc, v[0], v[1]);
}

fn setUint(prog: gl.GLuint, name: [:0]const u8, v: u32) void {
    const loc = gl.glGetUniformLocation(prog, name.ptr);
    if (loc >= 0) gl.glUniform1ui(loc, v);
}

fn setFloat(prog: gl.GLuint, name: [:0]const u8, v: f32) void {
    const loc = gl.glGetUniformLocation(prog, name.ptr);
    if (loc >= 0) gl.glUniform1f(loc, v);
}

fn setVec2(prog: gl.GLuint, name: [:0]const u8, v: [2]f32) void {
    const loc = gl.glGetUniformLocation(prog, name.ptr);
    if (loc >= 0) gl.glUniform2f(loc, v[0], v[1]);
}

fn setVec3(prog: gl.GLuint, name: [:0]const u8, v: [3]f32) void {
    const loc = gl.glGetUniformLocation(prog, name.ptr);
    if (loc >= 0) gl.glUniform3f(loc, v[0], v[1], v[2]);
}

fn setMat4(prog: gl.GLuint, name: [:0]const u8, m: *const cam_mod.Mat4) void {
    const loc = gl.glGetUniformLocation(prog, name.ptr);
    if (loc >= 0) gl.glUniformMatrix4fv(loc, 1, gl.GL_FALSE, m);
}
