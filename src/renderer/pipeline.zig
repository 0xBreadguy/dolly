const std = @import("std");
const gl_mod = @import("gl.zig");
const gl = gl_mod.c;
const shaders = @import("shaders.zig");
const cam_mod = @import("camera.zig");
const stage_mod = @import("../project/stage.zig");
const timeline_mod = @import("../project/timeline.zig");
const tex_mod = @import("textures.zig");

pub const RenderMode = enum {
    film,
    passes,
};

pub const RenderQuality = struct {
    dof_taps: u32 = 256,
    bloom_passes: u32 = 3,
};

/// Fixed 5-pass GLES 3.1/3.2 HDR Render Graph:
/// Pass 1: Scene HDR (RGBA16F RGB + Camera-space depth in Alpha, + R8 coverage MRT)
/// Pass 2: Golden-angle spiral DoF (RGBA16F RGB + Signed CoC in Alpha, + R8 blurred coverage)
/// Pass 3: Quarter-res Karis prefilter + separable Gaussian bloom ping-pong (RGBA16F)
/// Pass 4: Filmic composite & grade (RGBA8)
/// Pass 5: Viewport Mode Router (Film or 3x2 Passes diagnostic grid)
pub const Pipeline = struct {
    width: u32 = 0,
    height: u32 = 0,
    bloom_w: u32 = 0,
    bloom_h: u32 = 0,

    // Geometry
    plane_vao: gl.GLuint = 0,
    plane_vbo: gl.GLuint = 0,
    empty_vao: gl.GLuint = 0,

    // Programs
    bg_prog: gl.GLuint = 0,
    win_prog: gl.GLuint = 0,
    dof_prog: gl.GLuint = 0,
    bloom_pre_prog: gl.GLuint = 0,
    bloom_blur_prog: gl.GLuint = 0,
    comp_prog: gl.GLuint = 0,
    passes_prog: gl.GLuint = 0,

    // FBOs & attachments
    scene_fbo: gl.GLuint = 0,
    scene_tex: gl.GLuint = 0,     // RGBA16F: RGB=HDR, A=view depth (m)
    scene_cov_tex: gl.GLuint = 0, // R8: plane coverage alpha
    scene_depth_rb: gl.GLuint = 0,

    dof_fbo: gl.GLuint = 0,
    dof_tex: gl.GLuint = 0,       // RGBA16F: RGB=DoF HDR, A=signed CoC [-1..1]
    dof_cov_tex: gl.GLuint = 0,   // R8: bokeh-blurred coverage alpha

    bloom_fbo: [2]gl.GLuint = .{ 0, 0 },
    bloom_tex: [2]gl.GLuint = .{ 0, 0 },

    final_fbo: gl.GLuint = 0,
    final_tex: gl.GLuint = 0,     // RGBA8: Film output

    passes_fbo: gl.GLuint = 0,
    passes_tex: gl.GLuint = 0,    // RGBA8: 3x2 Passes diagnostic output

    pub fn init(caps: gl_mod.GlCaps, width: u32, height: u32) !Pipeline {
        if (!caps.has_color_buffer_float) {
            std.log.err("GPU lacks GL_EXT_color_buffer_float (required for RGBA16F HDR + depth-in-alpha targets).", .{});
            return error.MissingFloatFramebufferSupport;
        }

        var self = Pipeline{};
        errdefer self.deinit();

        self.bg_prog = try shaders.compileProgram(shaders.FULLSCREEN_VERT, shaders.BG_FRAG, "bg");
        self.win_prog = try shaders.compileProgram(shaders.WINDOW_VERT, shaders.WINDOW_FRAG, "window");
        self.dof_prog = try shaders.compileProgram(shaders.FULLSCREEN_VERT, shaders.DOF_FRAG, "dof");
        self.bloom_pre_prog = try shaders.compileProgram(shaders.FULLSCREEN_VERT, shaders.BLOOM_PREFILTER_FRAG, "bloom_prefilter");
        self.bloom_blur_prog = try shaders.compileProgram(shaders.FULLSCREEN_VERT, shaders.BLOOM_BLUR_FRAG, "bloom_blur");
        self.comp_prog = try shaders.compileProgram(shaders.FULLSCREEN_VERT, shaders.COMPOSITE_FRAG, "composite");
        self.passes_prog = try shaders.compileProgram(shaders.FULLSCREEN_VERT, shaders.PASSES_FRAG, "passes");

        // Unit quad for the 3D UI plane (pos in [-0.5..+0.5], uv v=0 top)
        const quad_verts = [_]f32{
            // x,     y,     u,   v
            -0.5, -0.5, 0.0, 1.0,
             0.5, -0.5, 1.0, 1.0,
             0.5,  0.5, 1.0, 0.0,
            -0.5, -0.5, 0.0, 1.0,
             0.5,  0.5, 1.0, 0.0,
            -0.5,  0.5, 0.0, 0.0,
        };
        gl.glGenVertexArrays(1, &self.plane_vao);
        gl.glGenBuffers(1, &self.plane_vbo);
        gl.glBindVertexArray(self.plane_vao);
        gl.glBindBuffer(gl.GL_ARRAY_BUFFER, self.plane_vbo);
        gl.glBufferData(gl.GL_ARRAY_BUFFER, @sizeOf(@TypeOf(quad_verts)), &quad_verts, gl.GL_STATIC_DRAW);
        gl.glEnableVertexAttribArray(0);
        gl.glVertexAttribPointer(0, 2, gl.GL_FLOAT, gl.GL_FALSE, 4 * @sizeOf(f32), null);
        gl.glEnableVertexAttribArray(1);
        gl.glVertexAttribPointer(1, 2, gl.GL_FLOAT, gl.GL_FALSE, 4 * @sizeOf(f32), @ptrFromInt(2 * @sizeOf(f32)));

        gl.glGenVertexArrays(1, &self.empty_vao);
        gl.glBindVertexArray(0);

        try self.resize(width, height);
        return self;
    }

    pub fn deinit(self: *Pipeline) void {
        self.destroyTargets();
        if (self.plane_vbo != 0) gl.glDeleteBuffers(1, &self.plane_vbo);
        if (self.plane_vao != 0) gl.glDeleteVertexArrays(1, &self.plane_vao);
        if (self.empty_vao != 0) gl.glDeleteVertexArrays(1, &self.empty_vao);
        if (self.bg_prog != 0) gl.glDeleteProgram(self.bg_prog);
        if (self.win_prog != 0) gl.glDeleteProgram(self.win_prog);
        if (self.dof_prog != 0) gl.glDeleteProgram(self.dof_prog);
        if (self.bloom_pre_prog != 0) gl.glDeleteProgram(self.bloom_pre_prog);
        if (self.bloom_blur_prog != 0) gl.glDeleteProgram(self.bloom_blur_prog);
        if (self.comp_prog != 0) gl.glDeleteProgram(self.comp_prog);
        if (self.passes_prog != 0) gl.glDeleteProgram(self.passes_prog);
        self.* = .{};
    }

    fn destroyTargets(self: *Pipeline) void {
        if (self.scene_fbo != 0) gl.glDeleteFramebuffers(1, &self.scene_fbo);
        if (self.scene_tex != 0) gl.glDeleteTextures(1, &self.scene_tex);
        if (self.scene_cov_tex != 0) gl.glDeleteTextures(1, &self.scene_cov_tex);
        if (self.scene_depth_rb != 0) gl.glDeleteRenderbuffers(1, &self.scene_depth_rb);

        if (self.dof_fbo != 0) gl.glDeleteFramebuffers(1, &self.dof_fbo);
        if (self.dof_tex != 0) gl.glDeleteTextures(1, &self.dof_tex);
        if (self.dof_cov_tex != 0) gl.glDeleteTextures(1, &self.dof_cov_tex);

        for (0..2) |i| {
            if (self.bloom_fbo[i] != 0) gl.glDeleteFramebuffers(1, &self.bloom_fbo[i]);
            if (self.bloom_tex[i] != 0) gl.glDeleteTextures(1, &self.bloom_tex[i]);
        }

        if (self.final_fbo != 0) gl.glDeleteFramebuffers(1, &self.final_fbo);
        if (self.final_tex != 0) gl.glDeleteTextures(1, &self.final_tex);

        if (self.passes_fbo != 0) gl.glDeleteFramebuffers(1, &self.passes_fbo);
        if (self.passes_tex != 0) gl.glDeleteTextures(1, &self.passes_tex);

        self.scene_fbo = 0;
        self.scene_tex = 0;
        self.scene_cov_tex = 0;
        self.scene_depth_rb = 0;
        self.dof_fbo = 0;
        self.dof_tex = 0;
        self.dof_cov_tex = 0;
        self.bloom_fbo = .{ 0, 0 };
        self.bloom_tex = .{ 0, 0 };
        self.final_fbo = 0;
        self.final_tex = 0;
        self.passes_fbo = 0;
        self.passes_tex = 0;
    }

    pub fn resize(self: *Pipeline, width: u32, height: u32) !void {
        if (self.width == width and self.height == height and self.scene_fbo != 0) return;
        self.destroyTargets();

        self.width = width;
        self.height = height;
        self.bloom_w = @max(@as(u32, 1), width / 4);
        self.bloom_h = @max(@as(u32, 1), height / 4);

        const draw_bufs_2 = [_]gl.GLenum{ gl.GL_COLOR_ATTACHMENT0, gl.GL_COLOR_ATTACHMENT1 };

        // Pass 1: Scene RGBA16F + R8 coverage + Depth24
        self.scene_tex = createRenderTex(width, height, gl_mod.GL_RGBA16F, gl.GL_RGBA, gl.GL_HALF_FLOAT);
        self.scene_cov_tex = createRenderTex(width, height, gl_mod.GL_R8, gl.GL_RED, gl.GL_UNSIGNED_BYTE);
        gl.glGenRenderbuffers(1, &self.scene_depth_rb);
        gl.glBindRenderbuffer(gl.GL_RENDERBUFFER, self.scene_depth_rb);
        gl.glRenderbufferStorage(gl.GL_RENDERBUFFER, gl.GL_DEPTH_COMPONENT24, @intCast(width), @intCast(height));

        gl.glGenFramebuffers(1, &self.scene_fbo);
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.scene_fbo);
        gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT0, gl.GL_TEXTURE_2D, self.scene_tex, 0);
        gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT1, gl.GL_TEXTURE_2D, self.scene_cov_tex, 0);
        gl.glFramebufferRenderbuffer(gl.GL_FRAMEBUFFER, gl.GL_DEPTH_ATTACHMENT, gl.GL_RENDERBUFFER, self.scene_depth_rb);
        gl.glDrawBuffers(2, &draw_bufs_2);
        try checkFbo("scene");

        // Pass 2: DoF RGBA16F + R8 coverage
        self.dof_tex = createRenderTex(width, height, gl_mod.GL_RGBA16F, gl.GL_RGBA, gl.GL_HALF_FLOAT);
        self.dof_cov_tex = createRenderTex(width, height, gl_mod.GL_R8, gl.GL_RED, gl.GL_UNSIGNED_BYTE);
        gl.glGenFramebuffers(1, &self.dof_fbo);
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.dof_fbo);
        gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT0, gl.GL_TEXTURE_2D, self.dof_tex, 0);
        gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT1, gl.GL_TEXTURE_2D, self.dof_cov_tex, 0);
        gl.glDrawBuffers(2, &draw_bufs_2);
        try checkFbo("dof");

        // Pass 3: Quarter-res Bloom ping-pong (RGBA16F)
        for (0..2) |i| {
            self.bloom_tex[i] = createRenderTex(self.bloom_w, self.bloom_h, gl_mod.GL_RGBA16F, gl.GL_RGBA, gl.GL_HALF_FLOAT);
            gl.glGenFramebuffers(1, &self.bloom_fbo[i]);
            gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.bloom_fbo[i]);
            gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT0, gl.GL_TEXTURE_2D, self.bloom_tex[i], 0);
            try checkFbo("bloom");
        }

        // Pass 4: Final Film RGBA8
        self.final_tex = createRenderTex(width, height, gl.GL_RGBA8, gl.GL_RGBA, gl.GL_UNSIGNED_BYTE);
        gl.glGenFramebuffers(1, &self.final_fbo);
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.final_fbo);
        gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT0, gl.GL_TEXTURE_2D, self.final_tex, 0);
        try checkFbo("final");

        // Pass 5: 6-up Passes breakdown RGBA8
        self.passes_tex = createRenderTex(width, height, gl.GL_RGBA8, gl.GL_RGBA, gl.GL_UNSIGNED_BYTE);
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
    ) gl.GLuint {
        const w_f: f32 = @floatFromInt(self.width);
        const h_f: f32 = @floatFromInt(self.height);
        const aspect: f32 = w_f / @max(1.0, h_f);

        const curr_tex = state_textures[eval.curr_state_idx];
        const next_tex = state_textures[eval.next_state_idx];
        const plane_aspect = @as(f32, @floatFromInt(curr_tex.width)) / @max(1.0, @as(f32, @floatFromInt(curr_tex.height)));
        const plane_w = s.stage.plane_width_m;
        const plane_h = plane_w / plane_aspect;

        const bg_mode_enum: stage_mod.BackgroundMode = if (transparent_override)
            .transparent
        else
            stage_mod.BackgroundMode.fromString(s.stage.background_mode) catch .cyclorama;
        const bg_mode_i: i32 = switch (bg_mode_enum) {
            .void => 0,
            .cyclorama => 1,
            .transparent => 2,
        };
        const subpixel_layout_enum = stage_mod.SubpixelLayout.fromString(s.surface.subpixel_layout) catch .rgb_stripe;

        gl.glDisable(gl.GL_BLEND);
        gl.glDisable(gl.GL_CULL_FACE);

        // -------------------------------------------------------------------
        // PASS 1: Scene HDR + Camera-Space Depth in Alpha
        // -------------------------------------------------------------------
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.scene_fbo);
        gl.glViewport(0, 0, @intCast(self.width), @intCast(self.height));
        gl.glDisable(gl.GL_DEPTH_TEST);
        gl.glClearDepthf(1.0);
        gl.glClear(gl.GL_DEPTH_BUFFER_BIT);

        // 1a: Studio backdrop (obsidian void / cyclorama / transparent)
        gl.glUseProgram(self.bg_prog);
        setInt(self.bg_prog, "uBgMode", bg_mode_i);
        setVec3(self.bg_prog, "uBgColor", s.stage.background_color);
        setVec3(self.bg_prog, "uCycInner", s.stage.cyclorama_inner);
        setVec3(self.bg_prog, "uCycOuter", s.stage.cyclorama_outer);
        setFloat(self.bg_prog, "uAspect", aspect);
        gl.glBindVertexArray(self.empty_vao);
        gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);

        // 1b: 3D UI Window plane
        const fov_y = cam_mod.verticalFovRad(eval.focal_length_mm);
        const view = cam_mod.lookAtWithRoll(eval.camera_pos, eval.camera_target, eval.roll_deg);
        const proj = cam_mod.perspective(fov_y, aspect, 0.02, 100.0);

        gl.glEnable(gl.GL_DEPTH_TEST);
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
        setInt(self.win_prog, "uSubpixelLayout", @intCast(@intFromEnum(subpixel_layout_enum)));
        setFloat(self.win_prog, "uSubpixelStrength", s.surface.subpixel_strength);
        setFloat(self.win_prog, "uSubpixelGain", s.surface.subpixel_gain);
        setFloat(self.win_prog, "uPixelGap", s.surface.pixel_gap);

        setVec3(self.win_prog, "uCameraPos", eval.camera_pos);
        setFloat(self.win_prog, "uGlassReflectivity", s.surface.glass_reflectivity);
        setFloat(self.win_prog, "uGlassRoughness", s.surface.glass_roughness);
        setFloat(self.win_prog, "uLightPoolIntensity", eval.light_pool_intensity);
        setVec3(self.win_prog, "uLightPoolPos", eval.light_pool_pos);
        setVec2(self.win_prog, "uLightPoolSpread", s.surface.light_pool_spread);
        setVec3(self.win_prog, "uLightPoolColor", s.surface.light_pool_color);

        const corner_norm = s.stage.corner_radius_px / @max(1.0, @as(f32, @floatFromInt(s.surface.virtual_resolution[1])));
        const bezel_norm = (s.stage.bezel_mm * 0.001) / @max(0.05, plane_h);
        setFloat(self.win_prog, "uCornerRadiusNorm", corner_norm);
        setFloat(self.win_prog, "uBezelNorm", bezel_norm);

        setInt(self.win_prog, "uBgMode", bg_mode_i);
        setVec3(self.win_prog, "uBgColor", s.stage.background_color);
        setVec3(self.win_prog, "uCycInner", s.stage.cyclorama_inner);
        setVec3(self.win_prog, "uCycOuter", s.stage.cyclorama_outer);
        setVec2(self.win_prog, "uViewportRes", .{ w_f, h_f });

        gl.glBindVertexArray(self.plane_vao);
        gl.glDrawArrays(gl.GL_TRIANGLES, 0, 6);
        gl.glDisable(gl.GL_DEPTH_TEST);

        // -------------------------------------------------------------------
        // PASS 2: Golden-Angle Spiral Depth of Field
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

        // Scale max CoC linearly with output height so 1080p and 4K have identical bokeh framing
        const coc_scale = h_f / 1080.0;
        setVec2(self.dof_prog, "uTexelSize", .{ 1.0 / w_f, 1.0 / h_f });
        setFloat(self.dof_prog, "uViewportHeight", h_f);
        setFloat(self.dof_prog, "uFocalLengthM", eval.focal_length_mm * 0.001);
        setFloat(self.dof_prog, "uApertureFstop", eval.aperture_fstop);
        setFloat(self.dof_prog, "uFocusDistanceM", eval.focus_distance_m);
        setFloat(self.dof_prog, "uMaxCocPx", s.lens.max_coc_px * coc_scale);
        setInt(self.dof_prog, "uTapCount", @intCast(@min(quality.dof_taps, 256)));

        gl.glBindVertexArray(self.empty_vao);
        gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);

        // -------------------------------------------------------------------
        // PASS 3: Quarter-Res Karis Prefilter + Separable Bloom
        // -------------------------------------------------------------------
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.bloom_fbo[0]);
        gl.glViewport(0, 0, @intCast(self.bloom_w), @intCast(self.bloom_h));
        gl.glUseProgram(self.bloom_pre_prog);
        gl.glActiveTexture(gl.GL_TEXTURE0);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.dof_tex);
        setInt(self.bloom_pre_prog, "uDofTex", 0);
        setVec2(self.bloom_pre_prog, "uSrcTexelSize", .{ 1.0 / w_f, 1.0 / h_f });
        setFloat(self.bloom_pre_prog, "uThreshold", s.film.bloom_threshold);
        gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);

        gl.glUseProgram(self.bloom_blur_prog);
        setInt(self.bloom_blur_prog, "uSrcTex", 0);
        const bw_f: f32 = @floatFromInt(self.bloom_w);
        const bh_f: f32 = @floatFromInt(self.bloom_h);
        const radius = s.film.bloom_radius * coc_scale;

        var pass_i: u32 = 0;
        while (pass_i < quality.bloom_passes) : (pass_i += 1) {
            const step_mult = 1.0 + @as(f32, @floatFromInt(pass_i)) * 0.65;
            // Horizontal: bloom[0] -> bloom[1]
            gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.bloom_fbo[1]);
            gl.glBindTexture(gl.GL_TEXTURE_2D, self.bloom_tex[0]);
            setVec2(self.bloom_blur_prog, "uDirection", .{ (radius * step_mult) / bw_f, 0.0 });
            gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);

            // Vertical: bloom[1] -> bloom[0]
            gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.bloom_fbo[0]);
            gl.glBindTexture(gl.GL_TEXTURE_2D, self.bloom_tex[1]);
            setVec2(self.bloom_blur_prog, "uDirection", .{ 0.0, (radius * step_mult) / bh_f });
            gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);
        }

        // -------------------------------------------------------------------
        // PASS 4: Filmic Composite & Grade
        // -------------------------------------------------------------------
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
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.bloom_tex[0]);
        setInt(self.comp_prog, "uBloomTex", 2);

        setFloat(self.comp_prog, "uBloomIntensity", s.film.bloom_intensity);
        setFloat(self.comp_prog, "uExposureEv", eval.exposure_ev);
        setFloat(self.comp_prog, "uHighlightShoulder", s.film.highlight_shoulder);
        setFloat(self.comp_prog, "uVignette", s.film.vignette);
        setFloat(self.comp_prog, "uGrainAmount", s.film.grain_amount);
        setFloat(self.comp_prog, "uGrainSize", s.film.grain_size * coc_scale);
        setFloat(self.comp_prog, "uChromaticAberration", s.film.chromatic_aberration);
        setUint(self.comp_prog, "uFrameIndex", @truncate(eval.frame_index));
        setUint(self.comp_prog, "uSeed", s.meta.seed);
        setInt(self.comp_prog, "uTransparentBg", if (bg_mode_enum == .transparent) 1 else 0);
        setFloat(self.comp_prog, "uAspect", aspect);

        gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);

        if (mode == .film) {
            return self.final_fbo;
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
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.bloom_tex[0]);
        setInt(self.passes_prog, "uBloomTex", 2);
        gl.glActiveTexture(gl.GL_TEXTURE3);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.final_tex);
        setInt(self.passes_prog, "uFinalTex", 3);

        setFloat(self.passes_prog, "uFocusDistanceM", eval.focus_distance_m);
        setVec2(self.passes_prog, "uViewportRes", .{ w_f, h_f });

        gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);
        return self.passes_fbo;
    }

    /// Read back RGBA8 pixels from the specified target FBO (bottom-up GL origin).
    pub fn readbackRgba8(self: *const Pipeline, fbo: gl.GLuint, out_rgba: []u8) void {
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, fbo);
        gl.glPixelStorei(gl.GL_PACK_ALIGNMENT, 4);
        gl.glReadPixels(0, 0, @intCast(self.width), @intCast(self.height), gl.GL_RGBA, gl.GL_UNSIGNED_BYTE, out_rgba.ptr);
    }
};

fn createRenderTex(w: u32, h: u32, internal_fmt: gl.GLint, fmt: gl.GLenum, ty: gl.GLenum) gl.GLuint {
    var tex: gl.GLuint = 0;
    gl.glGenTextures(1, &tex);
    gl.glBindTexture(gl.GL_TEXTURE_2D, tex);
    gl.glTexImage2D(gl.GL_TEXTURE_2D, 0, internal_fmt, @intCast(w), @intCast(h), 0, fmt, ty, null);
    gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MIN_FILTER, gl.GL_LINEAR);
    gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MAG_FILTER, gl.GL_LINEAR);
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
