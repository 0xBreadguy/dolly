const std = @import("std");
const gl_mod = @import("gl.zig");
const gl = gl_mod.c;
const shaders = @import("shaders.zig");
const cam_mod = @import("camera.zig");
const stage_mod = @import("../project/stage.zig");
const timeline_mod = @import("../project/timeline.zig");

pub const LINE_VERT = shaders.GLSL_HEADER ++
    \\layout(location = 0) in vec3 aPos;
    \\layout(location = 1) in vec4 aColor;
    \\uniform mat4 uViewProj;
    \\out vec4 vColor;
    \\void main() {
    \\    vColor = aColor;
    \\    gl_Position = uViewProj * vec4(aPos, 1.0);
    \\}
;

pub const LINE_FRAG = shaders.GLSL_HEADER ++
    \\uniform float uAlphaScale;
    \\in vec4 vColor;
    \\out vec4 outColor;
    \\void main() {
    \\    outColor = vec4(vColor.rgb, vColor.a * uAlphaScale);
    \\}
;

pub const LineVertex = extern struct {
    pos: [3]f32,
    col: [4]f32,
};

/// Orbitable 3D director's camera for Stage mode.
pub const StageCamera = struct {
    yaw_deg: f32 = -28.0,
    pitch_deg: f32 = 18.0,
    distance: f32 = 4.2,
    target: [3]f32 = .{ 0.0, -0.02, 0.28 },

    pub fn eye(self: StageCamera) cam_mod.Vec3 {
        const yaw = self.yaw_deg * (std.math.pi / 180.0);
        const pitch = std.math.clamp(self.pitch_deg, -82.0, 82.0) * (std.math.pi / 180.0);
        const cp = @cos(pitch);
        return .{
            self.target[0] + self.distance * cp * @sin(yaw),
            self.target[1] + self.distance * @sin(pitch),
            self.target[2] + self.distance * cp * @cos(yaw),
        };
    }

    pub fn orbit(self: *StageCamera, dx_px: f32, dy_px: f32) void {
        self.yaw_deg -= dx_px * 0.35;
        self.pitch_deg = std.math.clamp(self.pitch_deg + dy_px * 0.28, -78.0, 78.0);
    }

    pub fn zoom(self: *StageCamera, wheel_y: f32) void {
        const factor = std.math.pow(f32, 0.90, wheel_y);
        self.distance = std.math.clamp(self.distance * factor, 0.55, 14.0);
    }
};

/// Immediate-mode 3D wireframe gizmo batch for Stage mode:
/// - Perspective studio ground grid
/// - Film camera frustum pyramid + near/far frames + up arrow
/// - Focus-distance plane & reticle ring at exact `eval.focus_distance_m`
/// - Camera track spline across all keyframes + keyframe diamonds
/// - Overhead softbox light pool emitter wireframe + light rays
pub const GizmoBatch = struct {
    const MAX_VERTS = 4096;

    vao: gl.GLuint = 0,
    vbo: gl.GLuint = 0,
    verts: [MAX_VERTS]LineVertex = undefined,
    count: usize = 0,

    pub fn init() GizmoBatch {
        var self = GizmoBatch{};
        gl.glGenVertexArrays(1, &self.vao);
        gl.glGenBuffers(1, &self.vbo);
        gl.glBindVertexArray(self.vao);
        gl.glBindBuffer(gl.GL_ARRAY_BUFFER, self.vbo);
        gl.glBufferData(gl.GL_ARRAY_BUFFER, @intCast(MAX_VERTS * @sizeOf(LineVertex)), null, gl.GL_DYNAMIC_DRAW);
        gl.glEnableVertexAttribArray(0);
        gl.glVertexAttribPointer(0, 3, gl.GL_FLOAT, gl.GL_FALSE, @sizeOf(LineVertex), null);
        gl.glEnableVertexAttribArray(1);
        gl.glVertexAttribPointer(1, 4, gl.GL_FLOAT, gl.GL_FALSE, @sizeOf(LineVertex), @ptrFromInt(3 * @sizeOf(f32)));
        gl.glBindVertexArray(0);
        return self;
    }

    pub fn teardown(self: *GizmoBatch, gl_valid: bool) void {
        if (gl_valid) {
            if (self.vbo != 0) gl.glDeleteBuffers(1, &self.vbo);
            if (self.vao != 0) gl.glDeleteVertexArrays(1, &self.vao);
        }
        self.vbo = 0;
        self.vao = 0;
        self.count = 0;
    }

    pub fn clear(self: *GizmoBatch) void {
        self.count = 0;
    }

    pub fn line(self: *GizmoBatch, a: cam_mod.Vec3, b: cam_mod.Vec3, col: [4]f32) void {
        if (self.count + 2 > MAX_VERTS) return;
        self.verts[self.count] = .{ .pos = a, .col = col };
        self.verts[self.count + 1] = .{ .pos = b, .col = col };
        self.count += 2;
    }

    fn rect3(self: *GizmoBatch, center: cam_mod.Vec3, right: cam_mod.Vec3, up: cam_mod.Vec3, half_w: f32, half_h: f32, col: [4]f32) void {
        const r = cam_mod.scale(right, half_w);
        const u = cam_mod.scale(up, half_h);
        const p0 = cam_mod.sub(cam_mod.sub(center, r), u);
        const p1 = cam_mod.sub(cam_mod.add(center, r), u);
        const p2 = cam_mod.add(cam_mod.add(center, r), u);
        const p3 = cam_mod.add(cam_mod.sub(center, r), u);
        self.line(p0, p1, col);
        self.line(p1, p2, col);
        self.line(p2, p3, col);
        self.line(p3, p0, col);
    }

    fn circle3(self: *GizmoBatch, center: cam_mod.Vec3, right: cam_mod.Vec3, up: cam_mod.Vec3, radius: f32, segs: usize, col: [4]f32) void {
        var prev: cam_mod.Vec3 = undefined;
        for (0..segs + 1) |i| {
            const ang = (@as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(segs))) * (2.0 * std.math.pi);
            const pt = cam_mod.add(
                center,
                cam_mod.add(cam_mod.scale(right, @cos(ang) * radius), cam_mod.scale(up, @sin(ang) * radius)),
            );
            if (i > 0) self.line(prev, pt, col);
            prev = pt;
        }
    }

    fn diamond(self: *GizmoBatch, c: cam_mod.Vec3, r: f32, col: [4]f32) void {
        const xp = cam_mod.Vec3{ c[0] + r, c[1], c[2] };
        const xm = cam_mod.Vec3{ c[0] - r, c[1], c[2] };
        const yp = cam_mod.Vec3{ c[0], c[1] + r, c[2] };
        const ym = cam_mod.Vec3{ c[0], c[1] - r, c[2] };
        const zp = cam_mod.Vec3{ c[0], c[1], c[2] + r };
        const zm = cam_mod.Vec3{ c[0], c[1], c[2] - r };
        self.line(xp, yp, col);
        self.line(yp, xm, col);
        self.line(xm, ym, col);
        self.line(ym, xp, col);
        self.line(zp, yp, col);
        self.line(yp, zm, col);
        self.line(zm, ym, col);
        self.line(ym, zp, col);
    }

    /// Draws wireframes for every object in a multi-object stage (or the legacy origin plane),
    /// plus animated object keyframe tracks in Stage mode.
    pub fn buildStageGizmos(
        self: *GizmoBatch,
        s: *const stage_mod.Stage,
        eval: *const timeline_mod.EvaluatedFrame,
        plane_w: f32,
        plane_h: f32,
        film_aspect: f32,
    ) void {
        self.buildStageGizmosWithAspects(s, eval, plane_w, plane_h, &.{}, film_aspect);
    }

    pub fn buildStageGizmosWithAspects(
        self: *GizmoBatch,
        s: *const stage_mod.Stage,
        eval: *const timeline_mod.EvaluatedFrame,
        plane_w: f32,
        plane_h: f32,
        object_aspects: []const f32,
        film_aspect: f32,
    ) void {
        self.clear();

        // 1. Studio darkroom ground grid below the floating glass slab
        const floor_y = -plane_h * 0.5 - 0.18;
        const grid_col = [4]f32{ 0.18, 0.21, 0.27, 0.55 };
        const axis_col = [4]f32{ 0.26, 0.31, 0.40, 0.80 };
        var gi: i32 = -6;
        while (gi <= 6) : (gi += 1) {
            const g: f32 = @as(f32, @floatFromInt(gi)) * 0.45;
            const c = if (gi == 0) axis_col else grid_col;
            self.line(.{ g, floor_y, -1.2 }, .{ g, floor_y, 4.4 }, c);
            self.line(.{ -2.7, floor_y, g + 1.5 }, .{ 2.7, floor_y, g + 1.5 }, c);
        }

        // 2. UI plane outline frame(s) (subtle white-blue bounding hairline)
        if (s.objects) |objs| {
            const obj_frame_col = [4]f32{ 0.45, 0.56, 0.72, 0.65 };
            const obj_path_col = [4]f32{ 0.52, 0.84, 0.96, 0.72 };
            for (objs, 0..) |*obj, oi| {
                // Screen plates have no place in the 3D scene.
                if (obj.effectiveSpace() == .screen) continue;
                const oe = timeline_mod.evaluateObject(obj, eval.time_sec);
                const ow = obj.effectivePlaneWidth(s.stage);
                const asp = if (oi < object_aspects.len) object_aspects[oi] else (plane_w / @max(0.05, plane_h));
                const oh = ow / @max(0.05, asp);
                const center = cam_mod.Vec3{ oe.model[12], oe.model[13], oe.model[14] };
                const rx = cam_mod.Vec3{ oe.model[0], oe.model[1], oe.model[2] };
                const ry = cam_mod.Vec3{ oe.model[4], oe.model[5], oe.model[6] };
                const offset_c = cam_mod.add(center, cam_mod.scale(oe.normal, 0.002));
                self.rect3(offset_c, rx, ry, ow * 0.5, oh * 0.5, obj_frame_col);
                if (obj.keyframes.len >= 2) {
                    const psteps: usize = 24;
                    var prev_p: cam_mod.Vec3 = undefined;
                    for (0..psteps + 1) |si| {
                        const tt = (s.meta.duration_sec * @as(f64, @floatFromInt(si))) / @as(f64, @floatFromInt(psteps));
                        const p = timeline_mod.evaluateObject(obj, tt).pose.position;
                        if (si > 0) self.line(prev_p, p, obj_path_col);
                        prev_p = p;
                    }
                    for (obj.keyframes) |okf| {
                        self.diamond(okf.pose.position, 0.022, obj_path_col);
                    }
                }
            }
        } else {
            self.rect3(.{ 0, 0, 0.002 }, .{ 1, 0, 0 }, .{ 0, 1, 0 }, plane_w * 0.5, plane_h * 0.5, .{ 0.45, 0.56, 0.72, 0.65 });
        }

        // 3. Active film camera frustum & focus-distance plane
        const view = cam_mod.lookAtWithRoll(eval.camera_pos, eval.camera_target, eval.roll_deg);
        const right = cam_mod.Vec3{ view[0], view[4], view[8] };
        const up = cam_mod.Vec3{ view[1], view[5], view[9] };
        const fwd = cam_mod.Vec3{ -view[2], -view[6], -view[10] };

        const half_tan_y = @tan(cam_mod.verticalFovRad(eval.focal_length_mm) * 0.5);
        const near_d: f32 = 0.12;
        const focus_d: f32 = std.math.clamp(eval.focus_distance_m, 0.16, 6.0);
        const frustum_col = [4]f32{ 0.30, 0.78, 0.98, 0.90 };
        const focus_col = [4]f32{ 0.24, 0.92, 0.60, 0.95 };

        // Camera body marker + up chevron above the near frustum
        self.diamond(eval.camera_pos, 0.042, frustum_col);
        const near_c = cam_mod.add(eval.camera_pos, cam_mod.scale(fwd, near_d));
        const nh = near_d * half_tan_y;
        const nw = nh * film_aspect;
        self.rect3(near_c, right, up, nw, nh, frustum_col);
        const chev_l = cam_mod.add(cam_mod.sub(near_c, cam_mod.scale(right, nw * 0.42)), cam_mod.scale(up, nh * 1.15));
        const chev_r = cam_mod.add(cam_mod.add(near_c, cam_mod.scale(right, nw * 0.42)), cam_mod.scale(up, nh * 1.15));
        const chev_t = cam_mod.add(near_c, cam_mod.scale(up, nh * 1.65));
        self.line(chev_l, chev_t, frustum_col);
        self.line(chev_r, chev_t, frustum_col);

        // Focus plane rectangle + optical center reticle ring
        const focus_c = cam_mod.add(eval.camera_pos, cam_mod.scale(fwd, focus_d));
        const fh = focus_d * half_tan_y;
        const fw = fh * film_aspect;
        self.rect3(focus_c, right, up, fw, fh, focus_col);
        self.circle3(focus_c, right, up, @min(fw, fh) * 0.24, 32, focus_col);
        // Optical axis centerline
        self.line(eval.camera_pos, focus_c, .{ 0.24, 0.92, 0.60, 0.55 });

        // Frustum pyramid corner rays from camera eye to focus plane
        const fr = cam_mod.scale(right, fw);
        const fu = cam_mod.scale(up, fh);
        const corners = [4]cam_mod.Vec3{
            cam_mod.sub(cam_mod.sub(focus_c, fr), fu),
            cam_mod.sub(cam_mod.add(focus_c, fr), fu),
            cam_mod.add(cam_mod.add(focus_c, fr), fu),
            cam_mod.add(cam_mod.sub(focus_c, fr), fu),
        };
        for (corners) |corner| {
            self.line(eval.camera_pos, corner, .{ 0.30, 0.78, 0.98, 0.55 });
        }

        // 4. Camera track spline across the full timeline (breaking cleanly across hard cuts)
        const spline_col = [4]f32{ 0.98, 0.74, 0.26, 0.90 };
        const steps: usize = 48;
        const plane_aspect = plane_w / @max(0.05, plane_h);
        var prev_pos: cam_mod.Vec3 = undefined;
        var prev_t: f64 = 0.0;
        for (0..steps + 1) |i| {
            const t = (s.meta.duration_sec * @as(f64, @floatFromInt(i))) / @as(f64, @floatFromInt(steps));
            // The directed move: handheld drift would fray the line.
            const ev = timeline_mod.evaluateForTelemetry(s, t, plane_aspect, &.{});
            if (i > 0 and !timeline_mod.hasCameraCutIn(s, prev_t, t)) {
                self.line(prev_pos, ev.camera_pos, spline_col);
            }
            prev_pos = ev.camera_pos;
            prev_t = t;
        }
        for (s.keyframes) |kf| {
            self.diamond(kf.camera.position, 0.032, .{ 1.0, 0.85, 0.40, 1.0 });
        }

        // 5. Overhead softbox light pool gizmo (neutral white so it never competes with amber track)
        const lp = eval.light_pool_pos;
        const light_col = [4]f32{ 0.92, 0.94, 0.98, 0.42 };
        self.rect3(lp, .{ 1, 0, 0 }, .{ 0, 1, 0 }, eval.light_pool_spread[0] * 0.5, eval.light_pool_spread[1] * 0.5, light_col);
        self.line(lp, .{ lp[0], lp[1], 0.0 }, .{ 0.92, 0.94, 0.98, 0.18 });
        self.diamond(lp, 0.024, light_col);
    }

    pub fn draw(self: *const GizmoBatch, prog: gl.GLuint, view_proj: *const cam_mod.Mat4) void {
        if (self.count == 0 or self.vao == 0) return;
        gl.glEnable(gl.GL_BLEND);
        gl.glBlendFunc(gl.GL_SRC_ALPHA, gl.GL_ONE_MINUS_SRC_ALPHA);
        gl.glEnable(gl.GL_DEPTH_TEST);
        gl.glDepthMask(gl.GL_FALSE);

        gl.glUseProgram(prog);
        const loc = gl.glGetUniformLocation(prog, "uViewProj");
        if (loc >= 0) gl.glUniformMatrix4fv(loc, 1, gl.GL_FALSE, view_proj);
        const alpha_loc = gl.glGetUniformLocation(prog, "uAlphaScale");

        gl.glBindVertexArray(self.vao);
        gl.glBindBuffer(gl.GL_ARRAY_BUFFER, self.vbo);
        gl.glBufferSubData(gl.GL_ARRAY_BUFFER, 0, @intCast(self.count * @sizeOf(LineVertex)), &self.verts);

        // Pass 1: visible gizmos in front of the UI slab
        gl.glDepthFunc(gl.GL_LEQUAL);
        if (alpha_loc >= 0) gl.glUniform1f(alpha_loc, 1.0);
        gl.glDrawArrays(gl.GL_LINES, 0, @intCast(self.count));

        // Pass 2: ghosted occluded gizmos behind the UI slab (keeps focus plane & track legible)
        gl.glDepthFunc(gl.GL_GREATER);
        if (alpha_loc >= 0) gl.glUniform1f(alpha_loc, 0.25);
        gl.glDrawArrays(gl.GL_LINES, 0, @intCast(self.count));

        gl.glDepthFunc(gl.GL_LESS);
        gl.glDepthMask(gl.GL_TRUE);
        gl.glDisable(gl.GL_BLEND);
        gl.glBindVertexArray(0);
    }
};
