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
/// (Apple's OpenGL Software Renderer mishandles UI triangles crossing the clip volume; #17).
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

/// Relative inset for the left/right/bottom/top planes: CPU-clipped vertices satisfy
/// `|clip.x|, |clip.y| <= (1 - FRUSTUM_GUARD_REL) * clip.w`, so after `WINDOW_VERT`
/// recomputes `gl_Position` in float32 (with or without FMA) they stay strictly inside
/// the GL clip volume and the driver never clips the UI plane itself (issue #17: Apple's
/// OpenGL Software Renderer can drop perspective UI triangles that cross the clip
/// volume). Lower bound: float32 rounding of the clipped local coordinates; 5e-5 leaves
/// headroom where 1e-5..2e-5 still spilled in a 100k-camera audit (the side planes also
/// subtract a per-camera float32 error bound; see `frustumClipPlanes`). Upper bound: the
/// inset is `FRUSTUM_GUARD_REL * width / 2` px, 0.19 px at the 7680 px export limit,
/// well inside the 0.5 px that keeps the outermost pixel centres covered.
pub const FRUSTUM_GUARD_REL: f64 = 5e-5;
/// Far bound for CPU clipping, in view depth. Float32 `w - z` near the far plane has
/// ~7.6e-6 ulps, so a bound just under `FAR_PLANE_M` could still round past
/// `gl_Position.z > gl_Position.w`; 0.5 m keeps ~13 ulps while losing 0.5% of the range.
pub const FAR_CLIP_DEPTH_M: f64 = FAR_PLANE_M - 0.5;

/// A convex quad clipped by six half-spaces gains at most one vertex per plane: a 10-gon,
/// or 24 vertices once fan-triangulated.
pub const CONVEX_CLIP_POLY_BOUND: usize = 4 + 6;
/// Clip scratch capacity. Rounding can make a polygon very slightly non-convex, so a
/// plane nearly aligned with an edge may add a second crossing pair; the headroom
/// absorbs that instead of dropping the plane. Overflow still emits nothing.
pub const MAX_CLIPPED_PLANE_POLY: usize = 16;
/// Fan triangulation of a `MAX_CLIPPED_PLANE_POLY`-gon; also the plane VBO capacity.
pub const MAX_CLIPPED_PLANE_VERTS: usize = (MAX_CLIPPED_PLANE_POLY - 2) * 3;

pub const ClippedPlaneTris = struct {
    verts: [MAX_CLIPPED_PLANE_VERTS]PlaneVert = undefined,
    count: usize = 0,
};

/// Signed distance `a*x + b*y + c` of a UI-plane point (local quad coordinates) to one
/// clip half-space; >= 0 is inside. View depth and clip coordinates are affine in local
/// (x, y) because the plane sits at world z = 0, so linear interpolation is exact.
const ClipPlane = struct {
    a: f64,
    b: f64,
    c: f64,

    fn at(self: ClipPlane, x: f64, y: f64) f64 {
        return self.a * x + self.b * y + self.c;
    }
};

/// Float32 error bound for `WINDOW_VERT` over the inflated quad. With world.z = 0
/// and world.w = 1, a perspective side/w row contains two rounded position products
/// and an exact translation. A sparse projection row adds one multiply: at most five
/// roundings affect each position term and three affect translation, including either
/// view-dot association. Gamma_n = n*u/(1-n*u) covers fused or separate operations.
/// Keeping those weights separate avoids unnecessarily clipping border pixel centres
/// in panned close-ups. Dense custom projection rows retain the conservative bound.
fn clipRowF32ErrorBound(r: usize, plane_w: f32, plane_h: f32, view: *const cam_mod.Mat4, proj: *const cam_mod.Mat4) f64 {
    const reach: f64 = 0.5 + 0.015; // max |x|, |y| of BASE_PLANE_QUAD
    var axes: f64 = 0;
    var translation: f64 = 0;
    var nonzero_entries: usize = 0;
    for (0..4) |k| {
        const p = @abs(@as(f64, proj[k * 4 + r]));
        if (p != 0.0) nonzero_entries += 1;
        axes += p * (@abs(@as(f64, view[k])) * @abs(@as(f64, plane_w)) * reach +
            @abs(@as(f64, view[4 + k])) * @abs(@as(f64, plane_h)) * reach);
        translation += p * @abs(@as(f64, view[12 + k]));
    }
    const u: f64 = 1.0 / 16777216.0;
    if (nonzero_entries <= 1) return axes * (5.0 * u / (1.0 - 5.0 * u)) + translation * (3.0 * u / (1.0 - 3.0 * u));
    return (axes + translation) * (16.0 * u);
}

/// Row `r` of `proj * view * (x * plane_w, y * plane_h, 0, 1)` as an affine function of (x, y).
fn clipRow(r: usize, plane_w: f32, plane_h: f32, view: *const cam_mod.Mat4, proj: *const cam_mod.Mat4) ClipPlane {
    var out: ClipPlane = .{ .a = 0, .b = 0, .c = 0 };
    for (0..4) |k| {
        const p: f64 = proj[k * 4 + r];
        out.a += p * @as(f64, view[k]) * @as(f64, plane_w);
        out.b += p * @as(f64, view[4 + k]) * @as(f64, plane_h);
        out.c += p * @as(f64, view[12 + k]);
    }
    return out;
}

/// Near depth, far depth, then -x, +x, -y, +y. Near goes first so every surviving point
/// has `clip.w = view depth >= near_m > 0` before the side planes are tested. Side planes
/// are `(1 - xy_eps) * w -/+ row - slack >= 0`, where `slack` bounds the shader's float32
/// error in `w` and `row` (~1e-6 NDC in ordinary shots; it only widens the inset for very
/// long lenses close to the near plane).
fn frustumClipPlanes(
    plane_w: f32,
    plane_h: f32,
    view: *const cam_mod.Mat4,
    proj: *const cam_mod.Mat4,
    near_m: f64,
    far_m: f64,
    xy_eps: f64,
) [6]ClipPlane {
    const depth: ClipPlane = .{
        .a = -@as(f64, view[2]) * @as(f64, plane_w),
        .b = -@as(f64, view[6]) * @as(f64, plane_h),
        .c = -@as(f64, view[14]),
    };
    const w = clipRow(3, plane_w, plane_h, view, proj);
    const w_err = clipRowF32ErrorBound(3, plane_w, plane_h, view, proj);
    const k = 1.0 - xy_eps;
    var planes: [6]ClipPlane = undefined;
    planes[0] = .{ .a = depth.a, .b = depth.b, .c = depth.c - near_m - w_err };
    planes[1] = .{ .a = -depth.a, .b = -depth.b, .c = far_m - depth.c - w_err };
    for ([_]usize{ 0, 1 }, 0..) |row_i, i| {
        const row = clipRow(row_i, plane_w, plane_h, view, proj);
        // Absolute slack so the shader's own float32 error can't push |x| past w.
        const slack = w_err + clipRowF32ErrorBound(row_i, plane_w, plane_h, view, proj);
        planes[2 + 2 * i] = .{ .a = k * w.a + row.a, .b = k * w.b + row.b, .c = k * w.c + row.c - slack };
        planes[3 + 2 * i] = .{ .a = k * w.a - row.a, .b = k * w.b - row.b, .c = k * w.c - row.c - slack };
    }
    return planes;
}

fn insideAll(planes: *const [6]ClipPlane, x: f64, y: f64) bool {
    for (planes) |pl| {
        if (!(pl.at(x, y) >= 0.0)) return false;
    }
    return true;
}

/// `BASE_PLANE_QUAD`'s UV is an affine function of local (x, y) (an axis-aligned
/// rectangle), so clipped vertices take their UV from their final position: exact,
/// perspective-correct, and immune to drift from repeated interpolation.
const PlaneUvMap = struct {
    du_dx: f64,
    du_dy: f64,
    u0: f64,
    dv_dx: f64,
    dv_dy: f64,
    v0: f64,

    fn uv(self: PlaneUvMap, x: f64, y: f64) [2]f32 {
        return .{
            @floatCast(self.u0 + self.du_dx * x + self.du_dy * y),
            @floatCast(self.v0 + self.dv_dx * x + self.dv_dy * y),
        };
    }
};

const PLANE_UV_MAP: PlaneUvMap = blk: {
    const q = BASE_PLANE_QUAD;
    if (q[0].y != q[1].y or q[0].x != q[3].x or q[2].x != q[1].x or q[2].y != q[3].y) {
        @compileError("BASE_PLANE_QUAD must be an axis-aligned rectangle");
    }
    const x0: f64 = q[0].x;
    const y0: f64 = q[0].y;
    const dx: f64 = @as(f64, q[1].x) - x0;
    const dy: f64 = @as(f64, q[3].y) - y0;
    const du_dx = (@as(f64, q[1].u) - q[0].u) / dx;
    const du_dy = (@as(f64, q[3].u) - q[0].u) / dy;
    const dv_dx = (@as(f64, q[1].v) - q[0].v) / dx;
    const dv_dy = (@as(f64, q[3].v) - q[0].v) / dy;
    break :blk .{
        .du_dx = du_dx,
        .du_dy = du_dy,
        .u0 = @as(f64, q[0].u) - du_dx * x0 - du_dy * y0,
        .dv_dx = dv_dx,
        .dv_dy = dv_dy,
        .v0 = @as(f64, q[0].v) - dv_dx * x0 - dv_dy * y0,
    };
};

const NO_CORNER: u8 = 0xff;

const ClipPoint = struct {
    x: f64,
    y: f64,
    /// Index into `BASE_PLANE_QUAD` for an original corner (emitted bit-exact), else `NO_CORNER`.
    corner: u8,
};

/// Clips the inflated 3D UI quad to the camera frustum on the CPU and returns a triangle
/// fan with the quad's winding (0..8 triangles for a convex result). Sutherland-Hodgman
/// in float64 against `view_depth >= NEAR_CLIP_DEPTH_M`, `view_depth <= FAR_CLIP_DEPTH_M`
/// and the side planes inset by `FRUSTUM_GUARD_REL`. Surviving corners are emitted
/// exactly; if casting a new vertex moves it outside half the margin, a bounded search
/// along the ray toward the centroid finds a safe representable point. Moving each axis
/// independently by one ulp would leave that ray and can cross another clip plane.
/// Coincident vertices and non-positive-area triangles are dropped. When every corner is
/// already inside, emits the exact unclipped 2-triangle quad. Non-finite cameras or
/// overflowing scratch (impossible for consistent float signs) emit nothing.
pub fn clipPlaneQuadToFrustum(
    plane_w: f32,
    plane_h: f32,
    view: *const cam_mod.Mat4,
    proj: *const cam_mod.Mat4,
) ClippedPlaneTris {
    var out: ClippedPlaneTris = .{};
    const planes = frustumClipPlanes(plane_w, plane_h, view, proj, NEAR_CLIP_DEPTH_M, FAR_CLIP_DEPTH_M, FRUSTUM_GUARD_REL);
    for (planes) |pl| {
        if (!std.math.isFinite(pl.a) or !std.math.isFinite(pl.b) or !std.math.isFinite(pl.c)) return out;
    }

    // Fast path, tested against the same inset planes: the exact original quad.
    var all_inside = true;
    for (BASE_PLANE_QUAD) |v| {
        if (!insideAll(&planes, v.x, v.y)) all_inside = false;
    }
    if (all_inside) {
        const fan = [_]usize{ 0, 1, 2, 0, 2, 3 };
        for (fan, 0..) |vi, i| out.verts[i] = BASE_PLANE_QUAD[vi];
        out.count = fan.len;
        return out;
    }

    var poly: [MAX_CLIPPED_PLANE_POLY]ClipPoint = undefined;
    var next: [MAX_CLIPPED_PLANE_POLY]ClipPoint = undefined;
    for (BASE_PLANE_QUAD, 0..) |v, i| poly[i] = .{ .x = v.x, .y = v.y, .corner = @intCast(i) };
    var poly_len: usize = BASE_PLANE_QUAD.len;

    for (planes) |pl| {
        var next_len: usize = 0;
        for (0..poly_len) |i| {
            const curr = poly[i];
            const nxt = poly[(i + 1) % poly_len];
            const d_curr = pl.at(curr.x, curr.y);
            const d_next = pl.at(nxt.x, nxt.y);
            const curr_in = d_curr >= 0.0;
            const next_in = d_next >= 0.0;

            if (curr_in) {
                if (next_len == next.len) return out;
                next[next_len] = curr;
                next_len += 1;
            }
            // A vertex exactly on the plane is kept as-is; never emit a duplicate of it.
            if (curr_in != next_in and d_curr != 0.0 and d_next != 0.0) {
                if (next_len == next.len) return out;
                const t = std.math.clamp(d_curr / (d_curr - d_next), 0.0, 1.0);
                next[next_len] = .{
                    .x = curr.x + (nxt.x - curr.x) * t,
                    .y = curr.y + (nxt.y - curr.y) * t,
                    .corner = NO_CORNER,
                };
                next_len += 1;
            }
        }
        if (next_len < 3) return out;
        @memcpy(poly[0..next_len], next[0..next_len]);
        poly_len = next_len;
    }

    // Cast once. Check what the GPU will actually see against half the margins.
    const safety = frustumClipPlanes(
        plane_w,
        plane_h,
        view,
        proj,
        NEAR_PLANE_M + 0.5 * (@as(f64, NEAR_CLIP_DEPTH_M) - NEAR_PLANE_M),
        FAR_PLANE_M - 0.5 * (FAR_PLANE_M - FAR_CLIP_DEPTH_M),
        0.5 * FRUSTUM_GUARD_REL,
    );
    var cx: f64 = 0;
    var cy: f64 = 0;
    for (poly[0..poly_len]) |p| {
        cx += p.x;
        cy += p.y;
    }
    cx /= @floatFromInt(poly_len);
    cy /= @floatFromInt(poly_len);
    const cx32: f32 = @floatCast(cx);
    const cy32: f32 = @floatCast(cy);
    if (!insideAll(&safety, cx32, cy32)) return out;

    var emit: [MAX_CLIPPED_PLANE_POLY]PlaneVert = undefined;
    var emit_len: usize = 0;
    for (poly[0..poly_len]) |p| {
        var v: PlaneVert = undefined;
        if (p.corner != NO_CORNER) {
            v = BASE_PLANE_QUAD[p.corner];
        } else {
            var x: f32 = @floatCast(p.x);
            var y: f32 = @floatCast(p.y);
            if (!insideAll(&safety, x, y)) {
                var lo: f64 = 0.0;
                var hi: f64 = 1.0;
                // Keep a tested-safe endpoint throughout; float32 quantization need
                // not make the inside predicate monotone at the boundary.
                x = cx32;
                y = cy32;
                for (0..32) |_| {
                    const mid = 0.5 * (lo + hi);
                    const mx: f32 = @floatCast(p.x + (@as(f64, cx32) - p.x) * mid);
                    const my: f32 = @floatCast(p.y + (@as(f64, cy32) - p.y) * mid);
                    if (insideAll(&safety, mx, my)) {
                        hi = mid;
                        x = mx;
                        y = my;
                    } else {
                        lo = mid;
                    }
                }
            }
            const uv = PLANE_UV_MAP.uv(x, y);
            v = .{ .x = x, .y = y, .u = uv[0], .v = uv[1] };
        }
        if (!std.math.isFinite(v.x) or !std.math.isFinite(v.y) or !std.math.isFinite(v.u) or !std.math.isFinite(v.v)) return out;
        if (!insideAll(&safety, v.x, v.y)) return out;
        if (emit_len > 0 and emit[emit_len - 1].x == v.x and emit[emit_len - 1].y == v.y) continue;
        emit[emit_len] = v;
        emit_len += 1;
    }
    while (emit_len > 0 and emit[emit_len - 1].x == emit[0].x and emit[emit_len - 1].y == emit[0].y) emit_len -= 1;
    if (emit_len < 3) return out;

    var i: usize = 1;
    while (i + 1 < emit_len) : (i += 1) {
        const a = emit[0];
        const b = emit[i];
        const c = emit[i + 1];
        const area = (@as(f64, b.x) - a.x) * (@as(f64, c.y) - a.y) - (@as(f64, b.y) - a.y) * (@as(f64, c.x) - a.x);
        if (area <= 0.0) continue;
        out.verts[out.count + 0] = a;
        out.verts[out.count + 1] = b;
        out.verts[out.count + 2] = c;
        out.count += 3;
    }
    return out;
}

/// Resolves `s.lens.overscan_px` (in 1080p height-scaled pixels, or `"auto"`) to an integer
/// pixel margin `m` at render dimensions `(width, height)`, clamped against GPU `max_texture_size`.
/// Returns `0` when overscan is unset or `0` so default renders stay zero-cost and byte-identical.
pub fn resolveOverscanPx(
    s: *const stage_mod.Stage,
    width: u32,
    height: u32,
    max_texture_size: u32,
) u32 {
    const raw_1080p = s.lens.effectiveOverscan1080p(s.maxAxialCa());
    if (!std.math.isFinite(raw_1080p) or raw_1080p <= 0.0) return 0;
    const scaled = raw_1080p * (@as(f32, @floatFromInt(height)) / 1080.0);
    if (!std.math.isFinite(scaled) or scaled <= 0.0) return 0;
    const m_raw: u32 = @intFromFloat(@ceil(scaled));
    const max_dim = @max(width, height);
    const max_tex = if (max_texture_size >= 512) max_texture_size else 16384;
    const max_margin: u32 = if (max_tex > max_dim) (max_tex - max_dim) / 2 else 0;
    return @min(m_raw, max_margin);
}

/// Half a source texel expressed in panel uv, so bilinear taps at a crop's border don't pull in
/// neighbouring page content. Zero for the full texture, where `CLAMP_TO_EDGE` does that job.
fn cropUvInset(uv_rect: [4]f32, tex: tex_mod.UiTexture) [2]f32 {
    if (stage_mod.isFullUvRect(uv_rect)) return .{ 0.0, 0.0 };
    const tex_w: f32 = @floatFromInt(@max(@as(u32, 1), tex.width));
    const tex_h: f32 = @floatFromInt(@max(@as(u32, 1), tex.height));
    return .{
        @min(0.5, 0.5 / (tex_w * (uv_rect[2] - uv_rect[0]))),
        @min(0.5, 0.5 / (tex_h * (uv_rect[3] - uv_rect[1]))),
    };
}

/// Fixed multi-pass GLES 3.1/3.2 / OpenGL 4.1 Core HDR Render Graph:
/// Pass 1:   Scene HDR (RGBA16F RGB + Camera-space depth in Alpha, + R8 coverage MRT)
/// Pass 2a:  16x16 Tile CoC classification (maxAbsCoc, maxNearCoc, hasPlane)
/// Pass 2b:  Tile CoC dilation by ceil(maxCoc / 16)
/// Pass 2c:  Tile-accelerated Golden-angle spiral DoF (IGN jitter + axial CA -> RGBA16F)
/// Pass 3:   Dual-tier Bloom (1/4-res Karis prefilter + 1/4 & 1/8 tight separable Gaussian)
/// Pass 4:   Filmic Composite & Grade (straight-alpha un-premultiply for transparent -> RGBA8)
/// Pass 4b:  Screen-space plates (`space == "screen"`) over the graded film, in Film and Passes modes
/// Pass 5:   Viewport Mode Router (Film | Stage 3D Director View + Gizmos | 3x2 Passes Grid)
pub const Pipeline = struct {
    width: u32 = 0,
    height: u32 = 0,
    overscan_px: u32 = 0,
    scene_width: u32 = 0,
    scene_height: u32 = 0,
    max_texture_size: u32 = 16384,
    tile_w: u32 = 0,
    tile_h: u32 = 0,
    bloom_q_w: u32 = 0,
    bloom_q_h: u32 = 0,
    bloom_e_w: u32 = 0,
    bloom_e_h: u32 = 0,

    // Geometry
    plane_vao: gl.GLuint = 0,
    plane_vbo: gl.GLuint = 0,
    plane_vbo_cap: usize = 0,
    empty_vao: gl.GLuint = 0,
    gizmos: gizmos_mod.GizmoBatch = .{},

    // Programs
    bg_prog: gl.GLuint = 0,
    win_prog: gl.GLuint = 0,
    win_multi_prog: gl.GLuint = 0,
    /// Linked on first use by stages with `cast_shadows`, `lights`, `screen_bounce` or a light roll.
    bg_fx_prog: gl.GLuint = 0,
    win_fx_prog: gl.GLuint = 0,
    tile_reduce_prog: gl.GLuint = 0,
    tile_build_prog: gl.GLuint = 0,
    tile_dilate_prog: gl.GLuint = 0,
    dof_prog: gl.GLuint = 0,
    dof_prog_transparent: gl.GLuint = 0,
    dof_prog_multi: gl.GLuint = 0,
    dof_prog_multi_transparent: gl.GLuint = 0,
    shutter_accum_prog: gl.GLuint = 0,
    bloom_pre_prog: gl.GLuint = 0,
    bloom_down_prog: gl.GLuint = 0,
    bloom_blur_prog: gl.GLuint = 0,
    comp_prog: gl.GLuint = 0,
    passes_prog: gl.GLuint = 0,
    /// Linked on first use by stages with `space == "screen"` objects.
    screen_plate_prog: gl.GLuint = 0,
    line_prog: gl.GLuint = 0,

    // FBOs & attachments
    scene_fbo: gl.GLuint = 0,
    scene_tex: gl.GLuint = 0,
    scene_cov_tex: gl.GLuint = 0,
    scene_depth_rb: gl.GLuint = 0,
    /// Compact radiance copy (Pass 1 MRT 2: R11F_G11F_B10F with RGBA16F fallback) gathered by the
    /// plane-interior DoF fast path.
    gather_tex: gl.GLuint = 0,
    gather_uses_r11f: bool = true,
    compact_dof: bool = false,

    tile_fbo: [3]gl.GLuint = .{ 0, 0, 0 },
    tile_tex: [3]gl.GLuint = .{ 0, 0, 0 },
    /// 4x4 depth/coverage reduction feeding the 16x16 tile build.
    tile_q_w: u32 = 0,
    tile_q_h: u32 = 0,
    tile_q_fbo: gl.GLuint = 0,
    tile_q_tex: gl.GLuint = 0,

    dof_fbo: gl.GLuint = 0,
    dof_tex: gl.GLuint = 0,
    dof_cov_tex: gl.GLuint = 0,

    // Lazy-allocated shutter accumulation ping-pong targets (0 bytes when shutter_angle_deg == 0).
    shutter_fbo: [2]gl.GLuint = .{ 0, 0 },
    shutter_dof_tex: [2]gl.GLuint = .{ 0, 0 },
    shutter_cov_tex: [2]gl.GLuint = .{ 0, 0 },
    active_dof_tex: gl.GLuint = 0,
    active_dof_cov_tex: gl.GLuint = 0,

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

        // Apple's OpenGL Software Renderer (`GLRendererFloat`, used on GPU-less Macs and macOS CI)
        // synchronously LLVM-JITs every shader variant (`GLLLVM_SYNC_JIT=1`), spending >10s per context
        // compiling the 4x-unrolled multi-specialization DoF CFG. Use the compact single-loop DoF shader
        // on Apple Software Renderer: identical optical math and render graph, <1s JIT.
        const compact_dof = gl_mod.is_macos and std.mem.find(u8, caps.renderer, "Apple Software Renderer") != null;

        var self = Pipeline{
            .final_hdr = high_precision_output,
            .gather_uses_r11f = hasR11fColorRenderable(caps),
            .compact_dof = compact_dof,
            .max_texture_size = if (caps.max_texture_size >= 512) @intCast(caps.max_texture_size) else 16384,
        };
        errdefer self.teardown(true);

        self.bg_prog = try linkProg(program_cache, shaders.FULLSCREEN_VERT, shaders.BG_FRAG, "bg");
        self.win_prog = try linkProg(program_cache, shaders.WINDOW_VERT, shaders.WINDOW_FRAG, "window");
        self.tile_reduce_prog = try linkProg(program_cache, shaders.FULLSCREEN_VERT, shaders.DOF_TILE_REDUCE_FRAG, "dof_tile_reduce");
        self.tile_build_prog = try linkProg(program_cache, shaders.FULLSCREEN_VERT, shaders.DOF_TILE_BUILD_FRAG, "dof_tile_build");
        self.tile_dilate_prog = try linkProg(program_cache, shaders.FULLSCREEN_VERT, shaders.DOF_TILE_DILATE_FRAG, "dof_tile_dilate");
        self.dof_prog = try linkProg(program_cache, shaders.FULLSCREEN_VERT, if (compact_dof) shaders.DOF_FRAG_COMPACT else shaders.DOF_FRAG, "dof");
        self.dof_prog_transparent = try linkProg(program_cache, shaders.FULLSCREEN_VERT, if (compact_dof) shaders.DOF_FRAG_TRANSPARENT_COMPACT else shaders.DOF_FRAG_TRANSPARENT, "dof_transparent");
        self.bloom_pre_prog = try linkProg(program_cache, shaders.FULLSCREEN_VERT, shaders.BLOOM_PREFILTER_FRAG, "bloom_prefilter");
        self.bloom_down_prog = try linkProg(program_cache, shaders.FULLSCREEN_VERT, shaders.BLOOM_DOWN_FRAG, "bloom_down");
        self.bloom_blur_prog = try linkProg(program_cache, shaders.FULLSCREEN_VERT, shaders.BLOOM_BLUR_FRAG, "bloom_blur");
        self.comp_prog = try linkProg(program_cache, shaders.FULLSCREEN_VERT, shaders.COMPOSITE_FRAG, "composite");
        self.passes_prog = try linkProg(program_cache, shaders.FULLSCREEN_VERT, shaders.PASSES_FRAG, "passes");
        self.line_prog = try linkProg(program_cache, gizmos_mod.LINE_VERT, gizmos_mod.LINE_FRAG, "gizmo_lines");

        // Dynamic VBO starts sized for single-plane (42 verts) and grows lazily for multi-object stages.
        gl.glGenVertexArrays(1, &self.plane_vao);
        gl.glGenBuffers(1, &self.plane_vbo);
        gl.glBindVertexArray(self.plane_vao);
        gl.glBindBuffer(gl.GL_ARRAY_BUFFER, self.plane_vbo);
        self.plane_vbo_cap = MAX_CLIPPED_PLANE_VERTS;
        gl.glBufferData(gl.GL_ARRAY_BUFFER, @intCast(self.plane_vbo_cap * @sizeOf(PlaneVert)), null, gl.GL_DYNAMIC_DRAW);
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
            if (self.win_multi_prog != 0) gl.glDeleteProgram(self.win_multi_prog);
            if (self.bg_fx_prog != 0) gl.glDeleteProgram(self.bg_fx_prog);
            if (self.win_fx_prog != 0) gl.glDeleteProgram(self.win_fx_prog);
            if (self.tile_reduce_prog != 0) gl.glDeleteProgram(self.tile_reduce_prog);
            if (self.tile_build_prog != 0) gl.glDeleteProgram(self.tile_build_prog);
            if (self.tile_dilate_prog != 0) gl.glDeleteProgram(self.tile_dilate_prog);
            if (self.dof_prog != 0) gl.glDeleteProgram(self.dof_prog);
            if (self.dof_prog_transparent != 0) gl.glDeleteProgram(self.dof_prog_transparent);
            if (self.dof_prog_multi != 0) gl.glDeleteProgram(self.dof_prog_multi);
            if (self.dof_prog_multi_transparent != 0) gl.glDeleteProgram(self.dof_prog_multi_transparent);
            if (self.shutter_accum_prog != 0) gl.glDeleteProgram(self.shutter_accum_prog);
            if (self.bloom_pre_prog != 0) gl.glDeleteProgram(self.bloom_pre_prog);
            if (self.bloom_down_prog != 0) gl.glDeleteProgram(self.bloom_down_prog);
            if (self.bloom_blur_prog != 0) gl.glDeleteProgram(self.bloom_blur_prog);
            if (self.comp_prog != 0) gl.glDeleteProgram(self.comp_prog);
            if (self.passes_prog != 0) gl.glDeleteProgram(self.passes_prog);
            if (self.screen_plate_prog != 0) gl.glDeleteProgram(self.screen_plate_prog);
            if (self.line_prog != 0) gl.glDeleteProgram(self.line_prog);
        }
        self.* = .{};
    }

    fn destroyPass13Targets(self: *Pipeline) void {
        if (self.scene_fbo != 0) gl.glDeleteFramebuffers(1, &self.scene_fbo);
        if (self.scene_tex != 0) gl.glDeleteTextures(1, &self.scene_tex);
        if (self.scene_cov_tex != 0) gl.glDeleteTextures(1, &self.scene_cov_tex);
        if (self.scene_depth_rb != 0) gl.glDeleteRenderbuffers(1, &self.scene_depth_rb);
        if (self.gather_tex != 0) gl.glDeleteTextures(1, &self.gather_tex);

        for (0..3) |i| {
            if (self.tile_fbo[i] != 0) gl.glDeleteFramebuffers(1, &self.tile_fbo[i]);
            if (self.tile_tex[i] != 0) gl.glDeleteTextures(1, &self.tile_tex[i]);
        }
        if (self.tile_q_fbo != 0) gl.glDeleteFramebuffers(1, &self.tile_q_fbo);
        if (self.tile_q_tex != 0) gl.glDeleteTextures(1, &self.tile_q_tex);
        for (0..2) |i| {
            if (self.bloom_q_fbo[i] != 0) gl.glDeleteFramebuffers(1, &self.bloom_q_fbo[i]);
            if (self.bloom_q_tex[i] != 0) gl.glDeleteTextures(1, &self.bloom_q_tex[i]);
            if (self.bloom_e_fbo[i] != 0) gl.glDeleteFramebuffers(1, &self.bloom_e_fbo[i]);
            if (self.bloom_e_tex[i] != 0) gl.glDeleteTextures(1, &self.bloom_e_tex[i]);
        }

        if (self.dof_fbo != 0) gl.glDeleteFramebuffers(1, &self.dof_fbo);
        if (self.dof_tex != 0) gl.glDeleteTextures(1, &self.dof_tex);
        if (self.dof_cov_tex != 0) gl.glDeleteTextures(1, &self.dof_cov_tex);

        for (0..2) |i| {
            if (self.shutter_fbo[i] != 0) gl.glDeleteFramebuffers(1, &self.shutter_fbo[i]);
            if (self.shutter_dof_tex[i] != 0) gl.glDeleteTextures(1, &self.shutter_dof_tex[i]);
            if (self.shutter_cov_tex[i] != 0) gl.glDeleteTextures(1, &self.shutter_cov_tex[i]);
        }
        self.scene_fbo = 0;
        self.scene_tex = 0;
        self.scene_cov_tex = 0;
        self.scene_depth_rb = 0;
        self.gather_tex = 0;
        self.tile_fbo = .{ 0, 0, 0 };
        self.tile_tex = .{ 0, 0, 0 };
        self.tile_q_fbo = 0;
        self.tile_q_tex = 0;
        self.dof_fbo = 0;
        self.dof_tex = 0;
        self.dof_cov_tex = 0;
        self.shutter_fbo = .{ 0, 0 };
        self.shutter_dof_tex = .{ 0, 0 };
        self.shutter_cov_tex = .{ 0, 0 };
        self.active_dof_tex = 0;
        self.active_dof_cov_tex = 0;
        self.bloom_q_fbo = .{ 0, 0 };
        self.bloom_q_tex = .{ 0, 0 };
        self.bloom_e_fbo = .{ 0, 0 };
        self.bloom_e_tex = .{ 0, 0 };
        self.last_pass13_hash = null;
    }

    fn destroyOutputTargets(self: *Pipeline) void {
        if (self.final_fbo != 0) gl.glDeleteFramebuffers(1, &self.final_fbo);
        if (self.final_tex != 0) gl.glDeleteTextures(1, &self.final_tex);
        if (self.final_depth_rb != 0) gl.glDeleteRenderbuffers(1, &self.final_depth_rb);

        if (self.passes_fbo != 0) gl.glDeleteFramebuffers(1, &self.passes_fbo);
        if (self.passes_tex != 0) gl.glDeleteTextures(1, &self.passes_tex);

        self.final_fbo = 0;
        self.final_tex = 0;
        self.final_depth_rb = 0;
        self.passes_fbo = 0;
        self.passes_tex = 0;
    }

    fn destroyTargets(self: *Pipeline) void {
        self.destroyPass13Targets();
        self.destroyOutputTargets();
    }

    /// Invalidates the Held-Time 4K Passes 1–3 FBO cache (call whenever state textures are
    /// reloaded or between independent export segments).
    pub fn invalidateHeldCache(self: *Pipeline) void {
        self.last_pass13_hash = null;
    }

    fn hashPass12Eval(
        h13: *OpticalHasher,
        s: *const stage_mod.Stage,
        eval: *const timeline_mod.EvaluatedFrame,
        media: *const video_source.SceneMediaSet,
        quality: RenderQuality,
        is_subframe: bool,
    ) void {
        const fov_y = cam_mod.verticalFovRad(eval.focal_length_mm);
        const half_tan_y = @tan(fov_y * 0.5);
        const view = cam_mod.lookAtWithRoll(eval.camera_pos, eval.camera_target, eval.roll_deg);
        const cam_right = cam_mod.Vec3{ view[0], view[4], view[8] };
        const cam_up = cam_mod.Vec3{ view[1], view[5], view[9] };
        const cam_fwd = cam_mod.Vec3{ -view[2], -view[6], -view[10] };

        h13.putVec3(eval.background_color);
        h13.putVec3(eval.cyclorama_inner);
        h13.putVec3(eval.cyclorama_outer);

        if (s.objects) |objs| {
            var base_surf = s.surface;
            base_surf.subpixel_strength = eval.subpixel_strength;
            base_surf.glass_reflectivity = eval.glass_reflectivity;
            for (objs, 0..) |*obj, oi| {
                const oe = timeline_mod.evaluateObject(obj, eval.time_sec);
                // Screen plates never touch Passes 1-3; `hashScreenPlates` covers them for Pass 4.
                const drawn = obj.effectiveSpace() == .world and oe.isVisible();
                h13.putU64(oi);
                h13.putBool(drawn);
                if (!drawn) continue;
                const eff_surf = obj.effectiveSurface(base_surf);

                for (oe.model) |mval| h13.putF32(mval);
                hashObjectContent(h13, obj, &oe, &media.objects[oi], eval.time_sec, is_subframe);

                h13.putF32(oe.exposure_ev);
                h13.putF32(eff_surf.subpixel_strength);
                h13.putF32(eff_surf.glass_reflectivity);
                const lp_int = if (obj.surface) |ov| (ov.light_pool_intensity orelse eval.light_pool_intensity) else eval.light_pool_intensity;
                h13.putF32(lp_int);
            }
        } else {
            const leg = media.legacy.?;
            const state_textures = leg.states.textures;
            const curr_tex = state_textures[eval.curr_state_idx];
            const next_tex = state_textures[eval.next_state_idx];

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
                if (!is_subframe) {
                    const cf_opt = if (quality.video_keys) |vk| vk.curr_frame else leg.states.videoFrameForState(eval.curr_state_idx);
                    if (cf_opt) |cf| {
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
                if (!is_subframe) {
                    const nf_opt = if (quality.video_keys) |vk| vk.next_frame else leg.states.videoFrameForState(eval.next_state_idx);
                    if (nf_opt) |nf| {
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

            // Animated surface & lighting
            h13.putF32(eval.subpixel_strength);
            h13.putF32(eval.glass_reflectivity);
            h13.putF32(eval.light_pool_intensity);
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
        h13.putVec3(eval.light_pool_pos);

        // Lens & DoF (Pass 2a/2b/2c)
        h13.putF32(eval.aperture_fstop);
        h13.putF32(eval.focus_distance_m);
        h13.putF32(eval.axial_ca);
    }

    /// What an object shows: its crop, opacity, active textures and exact video frames.
    fn hashObjectContent(
        h: *OpticalHasher,
        obj: *const stage_mod.StageObject,
        oe: *const timeline_mod.EvaluatedObject,
        om: *const video_source.ObjectMedia,
        time_sec: f64,
        is_subframe: bool,
    ) void {
        for (oe.uv_rect) |v| h.putF32(v);
        h.putF32(oe.opacity);
        h.putF32(oe.transition_mix);
        const next_active = oe.transition_mix > 0.001 and oe.next_state_idx < obj.states.len;
        for ([_]usize{ oe.curr_state_idx, oe.next_state_idx }, [_]bool{ oe.curr_state_idx < obj.states.len, next_active }) |si, active| {
            const tex = om.states.textures[si];
            h.putU64(si);
            h.putU32(tex.id);
            h.putU32(tex.width);
            h.putU32(tex.height);
            const is_video = active and video_source.isVideoPath(obj.states[si].source);
            h.putBool(is_video);
            if (!is_video) continue;
            const frame_key: ?u64 = if (is_subframe) null else om.states.videoFrameForState(si);
            h.putBool(frame_key != null);
            if (frame_key) |k| h.putU64(k) else h.putF64(time_sec);
        }
    }

    /// Everything `drawScreenPlates` reads, for the Pass 4 (finished frame) digest.
    fn hashScreenPlates(
        h: *OpticalHasher,
        s: *const stage_mod.Stage,
        media: *const video_source.SceneMediaSet,
        time_sec: f64,
    ) void {
        const objs = s.objects orelse return;
        for (objs, 0..) |*obj, oi| {
            if (obj.effectiveSpace() != .screen) continue;
            const oe = timeline_mod.evaluateObject(obj, time_sec);
            if (!oe.isVisible()) continue;
            const om = &media.objects[oi];
            h.putU64(oi);
            h.putVec3(oe.pose.position);
            h.putF32(oe.pose.rotation_deg[2]);
            h.putF32(obj.effectivePlaneWidth(s.stage));
            h.putF32(obj.effectiveCornerRadiusPx(s.stage, s.surface));
            h.putU32(obj.effectiveSurface(s.surface).virtual_resolution[1]);
            h.putBool(obj.effectiveAlphaMode(s.surface) == .texture_alpha);
            h.putU32(if (om.mask) |mt| mt.id else 0);
            hashObjectContent(h, obj, &oe, om, time_sec, false);
        }
    }

    fn vec3EqBits(a: [3]f32, b: [3]f32) bool {
        return @as(u32, @bitCast(if (a[0] == 0.0) @as(f32, 0.0) else a[0])) == @as(u32, @bitCast(if (b[0] == 0.0) @as(f32, 0.0) else b[0])) and
            @as(u32, @bitCast(if (a[1] == 0.0) @as(f32, 0.0) else a[1])) == @as(u32, @bitCast(if (b[1] == 0.0) @as(f32, 0.0) else b[1])) and
            @as(u32, @bitCast(if (a[2] == 0.0) @as(f32, 0.0) else a[2])) == @as(u32, @bitCast(if (b[2] == 0.0) @as(f32, 0.0) else b[2]));
    }

    fn f32EqBits(a: f32, b: f32) bool {
        return @as(u32, @bitCast(if (a == 0.0) @as(f32, 0.0) else a)) == @as(u32, @bitCast(if (b == 0.0) @as(f32, 0.0) else b));
    }

    fn subframePass12Equal(
        s: *const stage_mod.Stage,
        a: *const timeline_mod.EvaluatedFrame,
        b: *const timeline_mod.EvaluatedFrame,
    ) bool {
        const base_eq = vec3EqBits(a.camera_pos, b.camera_pos) and
            vec3EqBits(a.camera_target, b.camera_target) and
            f32EqBits(a.roll_deg, b.roll_deg) and
            f32EqBits(a.focal_length_mm, b.focal_length_mm) and
            f32EqBits(a.aperture_fstop, b.aperture_fstop) and
            f32EqBits(a.focus_distance_m, b.focus_distance_m) and
            f32EqBits(a.light_pool_intensity, b.light_pool_intensity) and
            vec3EqBits(a.light_pool_pos, b.light_pool_pos) and
            vec3EqBits(a.background_color, b.background_color) and
            vec3EqBits(a.cyclorama_inner, b.cyclorama_inner) and
            vec3EqBits(a.cyclorama_outer, b.cyclorama_outer) and
            f32EqBits(a.subpixel_strength, b.subpixel_strength) and
            f32EqBits(a.glass_reflectivity, b.glass_reflectivity) and
            f32EqBits(a.axial_ca, b.axial_ca) and
            a.curr_state_idx == b.curr_state_idx and
            a.next_state_idx == b.next_state_idx and
            f32EqBits(a.transition_mix, b.transition_mix);
        if (!base_eq) return false;
        if (s.objects) |objs| {
            for (objs) |*obj| {
                // Screen plates are composited after the shutter accumulation.
                if (obj.effectiveSpace() == .screen) continue;
                const oa = timeline_mod.evaluateObject(obj, a.time_sec);
                const ob = timeline_mod.evaluateObject(obj, b.time_sec);
                if (!oa.isVisible() and !ob.isVisible()) continue;
                if (!f32EqBits(oa.opacity, ob.opacity) or
                    !f32EqBits(oa.exposure_ev, ob.exposure_ev) or
                    !std.mem.eql(f32, &oa.uv_rect, &ob.uv_rect) or
                    !vec3EqBits(oa.pose.position, ob.pose.position) or
                    !vec3EqBits(oa.pose.rotation_deg, ob.pose.rotation_deg) or
                    oa.curr_state_idx != ob.curr_state_idx or
                    oa.next_state_idx != ob.next_state_idx or
                    !f32EqBits(oa.transition_mix, ob.transition_mix))
                {
                    return false;
                }
            }
        }
        return true;
    }

    /// Computes exact SHA-256 optical input digests for Passes 1–3 (`pass13`) and Pass 4
    /// (`pass4`). Legacy single-plane wrapper around `computeSceneOpticalHashes`.
    pub fn computeFrameOpticalHashes(
        self: *const Pipeline,
        s: *const stage_mod.Stage,
        eval: *const timeline_mod.EvaluatedFrame,
        state_textures: []const tex_mod.UiTexture,
        mode: RenderMode,
        quality: RenderQuality,
        transparent_override: bool,
    ) FrameOpticalHashes {
        var fake_media = video_source.SceneMediaSet{
            .allocator = std.heap.page_allocator,
            .legacy = .{
                .states = .{
                    .allocator = std.heap.page_allocator,
                    .textures = @constCast(state_textures),
                    .videos = &.{},
                },
                .mask = null,
            },
            .objects = &.{},
        };
        return self.computeSceneOpticalHashes(s, eval, &fake_media, mode, quality, transparent_override);
    }

    /// Computes exact SHA-256 optical input digests for Passes 1–3 (`pass13`) and Pass 4
    /// (`pass4`) across both legacy single-plane and v0.3 multi-object stages.
    pub fn computeSceneOpticalHashes(
        self: *const Pipeline,
        s: *const stage_mod.Stage,
        eval: *const timeline_mod.EvaluatedFrame,
        media: *const video_source.SceneMediaSet,
        mode: RenderMode,
        quality: RenderQuality,
        transparent_override: bool,
    ) FrameOpticalHashes {
        const w_f: f32 = @floatFromInt(self.width);
        const h_f: f32 = @floatFromInt(self.height);
        const aspect: f32 = w_f / @max(1.0, h_f);
        const primary_tex0 = media.primaryTextures()[0];
        const plane_aspect = @as(f32, @floatFromInt(primary_tex0.width)) /
            @max(1.0, @as(f32, @floatFromInt(primary_tex0.height)));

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

        var h13 = OpticalHasher.init();
        h13.putU32(self.width);
        h13.putU32(self.height);
        h13.putBool(self.final_hdr);
        h13.putU32(@backingInt(mode));
        h13.putI32(bg_mode_i);
        h13.putI32(is_transparent);

        if (s.objects) |objs| {
            h13.putBool(true);
            h13.putU64(objs.len);
            for (objs, 0..) |*obj, oi| {
                if (obj.effectiveSpace() == .screen) continue;
                const om = media.objects[oi];
                const state_textures = om.states.textures;
                const eff_surf = obj.effectiveSurface(s.surface);
                const subpixel_layout_enum = stage_mod.SubpixelLayout.fromString(eff_surf.subpixel_layout) catch .rgb_stripe;

                h13.putU64(oi);
                h13.putF32(obj.effectivePlaneWidth(s.stage));
                h13.putF32(obj.effectiveCornerRadiusPx(s.stage, s.surface));
                h13.putF32(obj.effectiveBezelMm(s.stage, s.surface));
                h13.putBool(obj.effectiveAlphaMode(s.surface) == .texture_alpha);
                if (om.mask) |mt| {
                    h13.putBool(true);
                    h13.putU32(mt.id);
                    h13.putU32(mt.width);
                    h13.putU32(mt.height);
                } else {
                    h13.putBool(false);
                }
                h13.putU32(state_textures[0].width);
                h13.putU32(state_textures[0].height);
                h13.putU32(eff_surf.virtual_resolution[0]);
                h13.putU32(eff_surf.virtual_resolution[1]);
                h13.putU32(@intCast(@backingInt(subpixel_layout_enum)));
                h13.putF32(eff_surf.subpixel_peak);
                h13.putF32(eff_surf.pixel_gap);
                h13.putF32(eff_surf.glass_roughness);
            }
            h13.putVec2(s.surface.light_pool_spread);
            h13.putVec3(s.surface.light_pool_color);
        } else {
            h13.putBool(false);
            const leg = media.legacy.?;
            const state_textures = leg.states.textures;
            const subpixel_layout_enum = stage_mod.SubpixelLayout.fromString(s.surface.subpixel_layout) catch .rgb_stripe;

            h13.putF32(s.stage.plane_width_m);
            h13.putF32(s.stage.corner_radius_px);
            h13.putF32(s.stage.bezel_mm);
            h13.putBool(s.surface.effectiveAlphaMode() == .texture_alpha);
            if (leg.mask) |mt| {
                h13.putBool(true);
                h13.putU32(mt.id);
                h13.putU32(mt.width);
                h13.putU32(mt.height);
            } else {
                h13.putBool(false);
            }
            h13.putU32(state_textures[0].width);
            h13.putU32(state_textures[0].height);
            h13.putU32(s.surface.virtual_resolution[0]);
            h13.putU32(s.surface.virtual_resolution[1]);
            h13.putU32(@intCast(@backingInt(subpixel_layout_enum)));
            h13.putF32(s.surface.subpixel_peak);
            h13.putF32(s.surface.pixel_gap);
            h13.putF32(s.surface.glass_roughness);
            h13.putVec2(s.surface.light_pool_spread);
            h13.putVec3(s.surface.light_pool_color);
        }

        h13.putBytes(&stageLightingDigest(s));

        h13.putF32(s.lens.max_coc_px);
        h13.putU32(resolveOverscanPx(s, self.width, self.height, self.max_texture_size));
        h13.putU32(@min(quality.dof_taps, 256));
        h13.putF32(s.film.bloom_threshold);
        h13.putF32(s.film.bloom_radius);

        // Shutter configuration + per-subframe Pass 1-2 optical inputs
        const shutter_angle = s.film.effectiveShutterAngleDeg();
        const shutter_samples: u32 = if (mode == .stage) 1 else s.film.effectiveShutterSamples();
        h13.putF32(shutter_angle);
        h13.putU32(shutter_samples);

        if (shutter_samples <= 1) {
            h13.putBool(false);
            hashPass12Eval(&h13, s, eval, media, quality, false);
        } else {
            var sub_evals: [stage_mod.FilmSettings.MAX_SHUTTER_SAMPLES]timeline_mod.EvaluatedFrame = undefined;
            var all_equal = true;
            for (0..shutter_samples) |k| {
                const tk = timeline_mod.shutterSubframeTimeInShot(
                    s,
                    eval.time_sec,
                    s.meta.fps,
                    shutter_angle,
                    @intCast(k),
                    shutter_samples,
                );
                sub_evals[k] = timeline_mod.evaluateWithAspects(s, tk, eval.frame_index, plane_aspect, media.object_aspects);
                if (k > 0 and !subframePass12Equal(s, &sub_evals[0], &sub_evals[k])) {
                    all_equal = false;
                }
            }
            if (all_equal) {
                h13.putBool(false);
                hashPass12Eval(&h13, s, eval, media, quality, false);
            } else {
                h13.putBool(true);
                for (0..shutter_samples) |k| {
                    hashPass12Eval(&h13, s, &sub_evals[k], media, quality, true);
                }
            }
        }

        const pass13 = h13.final();

        // Pass 4 (Composite & Grade)
        const has_grain = s.film.grain_amount > 0.0001;
        const grain_frame_idx: u32 = if (has_grain) @truncate(eval.frame_index) else 0;
        var h4 = OpticalHasher.init();
        h4.putBytes(&pass13);
        h4.putF32(eval.bloom_intensity);
        h4.putF32(eval.exposure_ev);
        h4.putF32(s.film.highlight_shoulder);
        h4.putF32(s.film.vignette);
        h4.putF32(s.film.grain_amount);
        h4.putF32(s.film.grain_size);
        h4.putF32(eval.chromatic_aberration);
        h4.putU32(grain_frame_idx);
        h4.putU32(s.meta.seed);
        h4.putI32(is_transparent);
        h4.putF32(aspect);
        hashScreenPlates(&h4, s, media, eval.time_sec);

        return .{
            .pass13 = pass13,
            .pass4 = h4.final(),
            .has_grain = has_grain,
        };
    }

    fn createPass13Targets(self: *Pipeline, w: u32, h: u32, overscan: u32) !void {
        const sw = w + 2 * overscan;
        const sh = h + 2 * overscan;
        self.overscan_px = overscan;
        self.scene_width = sw;
        self.scene_height = sh;
        self.tile_w = @max(@as(u32, 1), (sw + 15) / 16);
        self.tile_h = @max(@as(u32, 1), (sh + 15) / 16);
        self.tile_q_w = @max(@as(u32, 1), (sw + 3) / 4);
        self.tile_q_h = @max(@as(u32, 1), (sh + 3) / 4);
        self.bloom_q_w = @max(@as(u32, 1), sw / 4);
        self.bloom_q_h = @max(@as(u32, 1), sh / 4);
        self.bloom_e_w = @max(@as(u32, 1), sw / 8);
        self.bloom_e_h = @max(@as(u32, 1), sh / 8);

        const draw_bufs_2 = [_]gl.GLenum{ gl.GL_COLOR_ATTACHMENT0, gl.GL_COLOR_ATTACHMENT1 };

        // Pass 1: Scene RGBA16F + R8 coverage + compact radiance copy (R11F_G11F_B10F with RGBA16F fallback) + Depth24
        self.scene_tex = createRenderTex(sw, sh, gl_mod.GL_RGBA16F, gl.GL_RGBA, gl_mod.GL_HALF_FLOAT, gl.GL_LINEAR);
        self.scene_cov_tex = createRenderTex(sw, sh, gl_mod.GL_R8, gl.GL_RED, gl.GL_UNSIGNED_BYTE, gl.GL_LINEAR);
        gl.glGenRenderbuffers(1, &self.scene_depth_rb);
        gl.glBindRenderbuffer(gl.GL_RENDERBUFFER, self.scene_depth_rb);
        gl.glRenderbufferStorage(gl.GL_RENDERBUFFER, gl.GL_DEPTH_COMPONENT24, @intCast(sw), @intCast(sh));

        gl.glGenFramebuffers(1, &self.scene_fbo);
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.scene_fbo);
        gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT0, gl.GL_TEXTURE_2D, self.scene_tex, 0);
        gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT1, gl.GL_TEXTURE_2D, self.scene_cov_tex, 0);
        gl.glFramebufferRenderbuffer(gl.GL_FRAMEBUFFER, gl.GL_DEPTH_ATTACHMENT, gl.GL_RENDERBUFFER, self.scene_depth_rb);
        const draw_bufs_3 = [_]gl.GLenum{ gl.GL_COLOR_ATTACHMENT0, gl.GL_COLOR_ATTACHMENT1, gl.GL_COLOR_ATTACHMENT2 };
        gl.glDrawBuffers(3, &draw_bufs_3);

        if (self.gather_uses_r11f) {
            self.gather_tex = createRenderTex(sw, sh, GL_R11F_G11F_B10F, gl.GL_RGB, gl_mod.GL_HALF_FLOAT, gl.GL_LINEAR);
            gl.glTexParameteri(gl.GL_TEXTURE_2D, GL_TEXTURE_MAX_LEVEL, 1);
            gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT2, gl.GL_TEXTURE_2D, self.gather_tex, 0);
            const r11f_err = gl.glGetError();
            const r11f_st = gl.glCheckFramebufferStatus(gl.GL_FRAMEBUFFER);
            if (r11f_err != gl.GL_NO_ERROR or r11f_st != gl.GL_FRAMEBUFFER_COMPLETE) {
                std.log.warn("R11F_G11F_B10F MRT attachment unsupported (err=0x{x}, fbo=0x{x}); falling back to RGBA16F", .{ r11f_err, r11f_st });
                gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT2, gl.GL_TEXTURE_2D, 0, 0);
                gl.glDeleteTextures(1, &self.gather_tex);
                self.gather_tex = 0;
                while (gl.glGetError() != gl.GL_NO_ERROR) {}
                self.gather_uses_r11f = false;
            }
        }
        if (!self.gather_uses_r11f) {
            self.gather_tex = createRenderTex(sw, sh, gl_mod.GL_RGBA16F, gl.GL_RGBA, gl_mod.GL_HALF_FLOAT, gl.GL_LINEAR);
            gl.glTexParameteri(gl.GL_TEXTURE_2D, GL_TEXTURE_MAX_LEVEL, 1);
            gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT2, gl.GL_TEXTURE_2D, self.gather_tex, 0);
        }
        try checkFbo("scene");

        // Pass 2a/2b: 16x16 CoC tile textures (RGBA16F, nearest)
        self.tile_q_tex = createRenderTex(self.tile_q_w, self.tile_q_h, gl_mod.GL_RGBA16F, gl.GL_RGBA, gl_mod.GL_HALF_FLOAT, gl.GL_NEAREST);
        gl.glGenFramebuffers(1, &self.tile_q_fbo);
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.tile_q_fbo);
        gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT0, gl.GL_TEXTURE_2D, self.tile_q_tex, 0);
        try checkFbo("tile_q");
        for (0..3) |i| {
            self.tile_tex[i] = createRenderTex(self.tile_w, self.tile_h, gl_mod.GL_RGBA16F, gl.GL_RGBA, gl_mod.GL_HALF_FLOAT, gl.GL_NEAREST);
            gl.glGenFramebuffers(1, &self.tile_fbo[i]);
            gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.tile_fbo[i]);
            gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT0, gl.GL_TEXTURE_2D, self.tile_tex[i], 0);
            try checkFbo("tile");
        }

        // Pass 2c: DoF RGBA16F + R8 coverage
        self.dof_tex = createRenderTex(sw, sh, gl_mod.GL_RGBA16F, gl.GL_RGBA, gl_mod.GL_HALF_FLOAT, gl.GL_LINEAR);
        self.dof_cov_tex = createRenderTex(sw, sh, gl_mod.GL_R8, gl.GL_RED, gl.GL_UNSIGNED_BYTE, gl.GL_LINEAR);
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
    }

    fn createOutputTargets(self: *Pipeline, w: u32, h: u32) !void {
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
    }

    fn ensureOverscan(self: *Pipeline, desired_overscan: u32) void {
        if (self.overscan_px == desired_overscan and self.scene_fbo != 0) return;
        self.destroyPass13Targets();
        self.createPass13Targets(self.width, self.height, desired_overscan) catch |err| {
            std.log.err("Overscan Pass 1-3 allocation ({d}px) failed ({}); falling back to 0px", .{ desired_overscan, err });
            self.destroyPass13Targets();
            while (gl.glGetError() != gl.GL_NO_ERROR) {}
            self.createPass13Targets(self.width, self.height, 0) catch |fallback_err| {
                std.log.err("Fallback Pass 1-3 allocation failed: {}", .{fallback_err});
            };
        };
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, 0);
    }

    pub fn resize(self: *Pipeline, width: u32, height: u32) !void {
        const w = @max(@as(u32, 16), width);
        const h = @max(@as(u32, 16), height);
        if (self.width == w and self.height == h and self.scene_fbo != 0) return;
        self.destroyTargets();

        self.width = w;
        self.height = h;
        try self.createPass13Targets(w, h, 0);
        try self.createOutputTargets(w, h);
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

    fn ensureShutterResources(self: *Pipeline) bool {
        if (self.shutter_accum_prog == 0) {
            self.shutter_accum_prog = shaders.compileProgram(
                shaders.FULLSCREEN_VERT,
                shaders.SHUTTER_ACCUM_FRAG,
                "shutter_accum",
            ) catch |err| {
                std.log.err("Failed to compile shutter accumulation shader: {}", .{err});
                return false;
            };
        }
        if (self.shutter_fbo[0] != 0) return true;

        const w = self.scene_width;
        const h = self.scene_height;
        const draw_bufs_2 = [_]gl.GLenum{ gl.GL_COLOR_ATTACHMENT0, gl.GL_COLOR_ATTACHMENT1 };
        var use_r16f = true;

        for (0..2) |i| {
            self.shutter_dof_tex[i] = createRenderTex(w, h, gl_mod.GL_RGBA16F, gl.GL_RGBA, gl_mod.GL_HALF_FLOAT, gl.GL_LINEAR);
            gl.glGenFramebuffers(1, &self.shutter_fbo[i]);
            gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.shutter_fbo[i]);
            gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT0, gl.GL_TEXTURE_2D, self.shutter_dof_tex[i], 0);
            gl.glDrawBuffers(2, &draw_bufs_2);

            if (use_r16f) {
                self.shutter_cov_tex[i] = createRenderTex(w, h, GL_R16F, gl.GL_RED, gl_mod.GL_HALF_FLOAT, gl.GL_LINEAR);
                gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT1, gl.GL_TEXTURE_2D, self.shutter_cov_tex[i], 0);
                const err = gl.glGetError();
                const st = gl.glCheckFramebufferStatus(gl.GL_FRAMEBUFFER);
                if (err != gl.GL_NO_ERROR or st != gl.GL_FRAMEBUFFER_COMPLETE) {
                    gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT1, gl.GL_TEXTURE_2D, 0, 0);
                    gl.glDeleteTextures(1, &self.shutter_cov_tex[i]);
                    self.shutter_cov_tex[i] = 0;
                    while (gl.glGetError() != gl.GL_NO_ERROR) {}
                    use_r16f = false;
                }
            }
            if (!use_r16f) {
                self.shutter_cov_tex[i] = createRenderTex(w, h, gl_mod.GL_RGBA16F, gl.GL_RGBA, gl_mod.GL_HALF_FLOAT, gl.GL_LINEAR);
                gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT1, gl.GL_TEXTURE_2D, self.shutter_cov_tex[i], 0);
                if (gl.glCheckFramebufferStatus(gl.GL_FRAMEBUFFER) != gl.GL_FRAMEBUFFER_COMPLETE) {
                    for (0..2) |j| {
                        if (self.shutter_fbo[j] != 0) gl.glDeleteFramebuffers(1, &self.shutter_fbo[j]);
                        if (self.shutter_dof_tex[j] != 0) gl.glDeleteTextures(1, &self.shutter_dof_tex[j]);
                        if (self.shutter_cov_tex[j] != 0) gl.glDeleteTextures(1, &self.shutter_cov_tex[j]);
                    }
                    self.shutter_fbo = .{ 0, 0 };
                    self.shutter_dof_tex = .{ 0, 0 };
                    self.shutter_cov_tex = .{ 0, 0 };
                    gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, 0);
                    return false;
                }
            }
        }
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, 0);
        return true;
    }

    fn renderSamplePasses1And2(
        self: *Pipeline,
        s: *const stage_mod.Stage,
        sample_eval: *const timeline_mod.EvaluatedFrame,
        media: *const video_source.SceneMediaSet,
        quality: RenderQuality,
        is_stage: bool,
        stage_cam: gizmos_mod.StageCamera,
        bg_mode_i: i32,
        is_transparent: i32,
        is_multi_stage: bool,
        legacy_shaped: bool,
        show_shadow: i32,
        plane_w: f32,
        plane_h: f32,
        corner_norm: f32,
        corner_m: f32,
        h_f: f32,
        aspect: f32,
        coc_scale: f32,
        m: u32,
        m_f: f32,
        sw_f: f32,
        sh_f: f32,
        crop_scale: [2]f32,
        crop_offset: [2]f32,
    ) ?RenderOutput {
        const active_pos = if (is_stage) stage_cam.eye() else sample_eval.camera_pos;
        const active_target = if (is_stage) stage_cam.target else sample_eval.camera_target;
        const active_roll: f32 = if (is_stage) 0.0 else sample_eval.roll_deg;
        const fov_y = if (is_stage) (42.0 * std.math.pi / 180.0) else cam_mod.verticalFovRad(sample_eval.focal_length_mm);
        const half_tan_y = @tan(fov_y * 0.5);
        const view = cam_mod.lookAtWithRoll(active_pos, active_target, active_roll);
        const proj = cam_mod.perspectiveFromHalfTan(half_tan_y, aspect, NEAR_PLANE_M, FAR_PLANE_M);
        // Overscan expands Pass 1-3 frustum symmetrically by m pixels per side so pixel (i+m, j+m)
        // maps to the exact same camera ray and angular pitch as output pixel (i, j).
        const os_half_tan_y: f32 = if (m == 0) half_tan_y else half_tan_y * (sh_f / @max(1.0, h_f));
        const os_aspect: f32 = if (m == 0) aspect else sw_f / @max(1.0, sh_f);
        const os_proj = if (m == 0) proj else cam_mod.perspectiveFromHalfTan(os_half_tan_y, os_aspect, NEAR_PLANE_M, FAR_PLANE_M);
        const cam_right = cam_mod.Vec3{ view[0], view[4], view[8] };
        const cam_up = cam_mod.Vec3{ view[1], view[5], view[9] };
        const cam_fwd = cam_mod.Vec3{ -view[2], -view[6], -view[10] };

        // -------------------------------------------------------------------
        // PASS 1: Scene HDR + World-Space Backdrop + Camera-Space Depth in Alpha
        // -------------------------------------------------------------------
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.scene_fbo);
        gl.glViewport(0, 0, @intCast(self.scene_width), @intCast(self.scene_height));
        gl.glDisable(gl.GL_DEPTH_TEST);
        gl.glDepthMask(gl.GL_TRUE);
        kiln.gfx.gl.clearDepth(1.0);
        gl.glClear(gl.GL_DEPTH_BUFFER_BIT);

        const fx = SceneFx.init(s, sample_eval, media, bg_mode_i == 1, plane_w, plane_h);
        const fx_fallback_tex = media.primaryTextures()[0].id;
        if (fx.use_bg and self.bg_fx_prog == 0) {
            self.bg_fx_prog = shaders.compileProgram(shaders.FULLSCREEN_VERT, shaders.BG_FRAG_FX, "bg_fx") catch 0;
        }
        const bg_prog = if (fx.use_bg and self.bg_fx_prog != 0) self.bg_fx_prog else self.bg_prog;
        gl.glUseProgram(bg_prog);
        setInt(bg_prog, "uBgMode", bg_mode_i);
        setVec3(bg_prog, "uBgColor", if (is_stage) .{ 0.015, 0.017, 0.023 } else sample_eval.background_color);
        setVec3(bg_prog, "uCycInner", sample_eval.cyclorama_inner);
        setVec3(bg_prog, "uCycOuter", sample_eval.cyclorama_outer);
        setFloat(bg_prog, "uAspect", os_aspect);
        setFloat(bg_prog, "uHalfTanY", os_half_tan_y);
        setVec3(bg_prog, "uCamPos", active_pos);
        setVec3(bg_prog, "uCamRight", cam_right);
        setVec3(bg_prog, "uCamUp", cam_up);
        setVec3(bg_prog, "uCamFwd", cam_fwd);
        setVec2(bg_prog, "uPlaneSize", .{ plane_w, plane_h });
        setFloat(bg_prog, "uCornerRadiusM", corner_m);
        setVec3(bg_prog, "uLightPoolPos", fx.key_pos);
        setInt(bg_prog, "uShowShadow", show_shadow);
        if (bg_prog == self.bg_fx_prog) fx.upload(bg_prog, fx_fallback_tex);
        gl.glBindVertexArray(self.empty_vao);
        gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);

        // Build CPU-frustum-clipped geometry list for all visible object(s)
        var draw_objs: [stage_mod.MAX_OBJECTS]DrawObject = undefined;
        var vis_count: usize = 0;
        var obj_aspects: [stage_mod.MAX_OBJECTS]f32 = undefined;
        var obj_aspects_len: usize = 0;
        var vbo_cursor: usize = 0;

        var base_surf = s.surface;
        base_surf.subpixel_strength = sample_eval.subpixel_strength;
        base_surf.glass_reflectivity = sample_eval.glass_reflectivity;

        gl.glBindVertexArray(self.plane_vao);
        gl.glBindBuffer(gl.GL_ARRAY_BUFFER, self.plane_vbo);

        if (s.objects) |objs| {
            const needed_cap = objs.len * MAX_CLIPPED_PLANE_VERTS;
            if (needed_cap > self.plane_vbo_cap) {
                self.plane_vbo_cap = stage_mod.MAX_OBJECTS * MAX_CLIPPED_PLANE_VERTS;
                gl.glBufferData(gl.GL_ARRAY_BUFFER, @intCast(self.plane_vbo_cap * @sizeOf(PlaneVert)), null, gl.GL_DYNAMIC_DRAW);
            }
            obj_aspects_len = objs.len;
            for (objs, 0..) |*obj, oi| {
                const om = media.objects[oi];
                const tex0 = om.states.textures[0];
                const tex_asp = @as(f32, @floatFromInt(tex0.width)) / @max(1.0, @as(f32, @floatFromInt(tex0.height)));
                const oe = timeline_mod.evaluateObject(obj, sample_eval.time_sec);
                const o_asp = stage_mod.croppedAspect(tex_asp, oe.uv_rect);
                obj_aspects[oi] = o_asp;
                if (obj.effectiveSpace() == .screen or !oe.isVisible()) continue;

                const ow = obj.effectivePlaneWidth(s.stage);
                const oh = ow / o_asp;
                const mv = cam_mod.mulMat4F64ToF32(view, oe.model);
                const clipped = clipPlaneQuadToFrustum(ow, oh, &mv, &os_proj);
                if (clipped.count < 3) continue;

                gl.glBufferSubData(
                    gl.GL_ARRAY_BUFFER,
                    @intCast(vbo_cursor * @sizeOf(PlaneVert)),
                    @intCast(clipped.count * @sizeOf(PlaneVert)),
                    &clipped.verts,
                );

                const eff_surf = obj.effectiveSurface(base_surf);
                const cr_px = obj.effectiveCornerRadiusPx(s.stage, s.surface);
                const bz_mm = obj.effectiveBezelMm(s.stage, s.surface);
                const o_corner_norm = cr_px / @max(1.0, @as(f32, @floatFromInt(eff_surf.virtual_resolution[1])));
                const o_corner_m = o_corner_norm * oh;
                const o_bezel_norm = (bz_mm * 0.001) / @max(0.05, oh);
                const lp_int = if (obj.surface) |ov| (ov.light_pool_intensity orelse sample_eval.light_pool_intensity) else sample_eval.light_pool_intensity;
                const center_depth: f64 = -@as(f64, mv[14]);

                draw_objs[vis_count] = .{
                    .obj_idx = oi,
                    .model = oe.model,
                    .model_view = mv,
                    .normal = oe.normal,
                    .plane_w = ow,
                    .plane_h = oh,
                    .corner_norm = o_corner_norm,
                    .corner_m = o_corner_m,
                    .bezel_norm = o_bezel_norm,
                    .curr_tex = om.states.textures[oe.curr_state_idx],
                    .next_tex = om.states.textures[oe.next_state_idx],
                    .transition_mix = oe.transition_mix,
                    .mask_tex = om.mask,
                    .use_texture_alpha = obj.effectiveAlphaMode(s.surface) == .texture_alpha,
                    .surface = eff_surf,
                    .light_pool_intensity = lp_int,
                    .uv_rect = oe.uv_rect,
                    .uv_inset = cropUvInset(oe.uv_rect, om.states.textures[oe.curr_state_idx]),
                    .opacity = oe.opacity,
                    .exposure_ev = oe.exposure_ev,
                    .center_view_depth = center_depth,
                    .vbo_first = @intCast(vbo_cursor),
                    .vbo_count = @intCast(clipped.count),
                };
                vbo_cursor += clipped.count;
                vis_count += 1;
            }
        } else {
            const leg = media.legacy.?;
            const clipped = clipPlaneQuadToFrustum(plane_w, plane_h, &view, &os_proj);
            if (clipped.count >= 3) {
                gl.glBufferSubData(
                    gl.GL_ARRAY_BUFFER,
                    0,
                    @intCast(clipped.count * @sizeOf(PlaneVert)),
                    &clipped.verts,
                );
                const bezel_norm = (s.stage.bezel_mm * 0.001) / @max(0.05, plane_h);
                draw_objs[0] = .{
                    .obj_idx = 0,
                    .model = cam_mod.identityMat4(),
                    .model_view = view,
                    .normal = .{ 0.0, 0.0, 1.0 },
                    .plane_w = plane_w,
                    .plane_h = plane_h,
                    .corner_norm = corner_norm,
                    .corner_m = corner_m,
                    .bezel_norm = bezel_norm,
                    .curr_tex = leg.states.textures[sample_eval.curr_state_idx],
                    .next_tex = leg.states.textures[sample_eval.next_state_idx],
                    .transition_mix = sample_eval.transition_mix,
                    .mask_tex = leg.mask,
                    .use_texture_alpha = s.surface.effectiveAlphaMode() == .texture_alpha,
                    .surface = base_surf,
                    .light_pool_intensity = sample_eval.light_pool_intensity,
                    .center_view_depth = -@as(f64, view[14]),
                    .vbo_first = 0,
                    .vbo_count = @intCast(clipped.count),
                };
                vis_count = 1;
            }
        }

        // 1b: Draw visible 3D UI plane(s)
        if (vis_count > 0) {
            const use_win_multi = is_multi_stage or legacy_shaped;
            if (fx.use_window and self.win_fx_prog == 0) {
                self.win_fx_prog = shaders.compileProgram(shaders.WINDOW_VERT_MULTI, shaders.WINDOW_FRAG_FX, "window_fx") catch 0;
            }
            const win_fx: ?*const SceneFx = if (fx.use_window and self.win_fx_prog != 0) &fx else null;
            const active_win_prog: gl.GLuint = if (win_fx != null) self.win_fx_prog else if (use_win_multi) blk_w: {
                if (self.win_multi_prog == 0) {
                    self.win_multi_prog = shaders.compileProgram(shaders.WINDOW_VERT_MULTI, shaders.WINDOW_FRAG_MULTI, "window_multi") catch self.win_prog;
                }
                break :blk_w self.win_multi_prog;
            } else self.win_prog;
            const active_is_multi = win_fx != null or (use_win_multi and active_win_prog == self.win_multi_prog);

            gl.glUseProgram(active_win_prog);
            setMat4(active_win_prog, "uProj", &os_proj);
            setVec3(active_win_prog, "uCamPos", active_pos);
            setVec3(active_win_prog, "uCamRight", cam_right);
            setVec3(active_win_prog, "uCamUp", cam_up);
            setVec3(active_win_prog, "uCamFwd", cam_fwd);
            setFloat(active_win_prog, "uHalfTanY", os_half_tan_y);
            setVec3(active_win_prog, "uLightPoolPos", fx.key_pos);
            setVec2(active_win_prog, "uLightPoolSpread", s.surface.light_pool_spread);
            setVec3(active_win_prog, "uLightPoolColor", fx.key_color);
            setInt(active_win_prog, "uBgMode", bg_mode_i);
            setVec3(active_win_prog, "uBgColor", if (is_stage) .{ 0.015, 0.017, 0.023 } else sample_eval.background_color);
            setVec3(active_win_prog, "uCycInner", sample_eval.cyclorama_inner);
            setVec3(active_win_prog, "uCycOuter", sample_eval.cyclorama_outer);
            setVec2(active_win_prog, "uViewportRes", .{ sw_f, sh_f });
            if (win_fx) |f| {
                f.upload(active_win_prog, fx_fallback_tex);
                f.uploadLights(active_win_prog);
            }

            if (vis_count == 1) {
                // Single visible object fast path (bit-identical to legacy single-plane render)
                gl.glEnable(gl.GL_DEPTH_TEST);
                gl.glDepthFunc(gl.GL_ALWAYS);
                gl.glDepthMask(gl.GL_TRUE);
                gl.glDisable(gl.GL_BLEND);
                gl.glColorMask(gl.GL_TRUE, gl.GL_TRUE, gl.GL_TRUE, gl.GL_TRUE);
                self.bindAndDrawObject(active_win_prog, &draw_objs[0], 0, show_shadow, active_is_multi, win_fx);
            } else {
                // Multi-object 3-draw Pass 1 (GLES 3.0 / OpenGL 4.1 Core compliant):
                // Sort back-to-front by center view depth (deterministic tie-break by obj_idx).
                const vis_slice = draw_objs[0..vis_count];
                std.sort.insertion(DrawObject, vis_slice, {}, struct {
                    fn lessThan(_: void, a: DrawObject, b: DrawObject) bool {
                        if (a.center_view_depth != b.center_view_depth) {
                            return a.center_view_depth > b.center_view_depth;
                        }
                        return a.obj_idx < b.obj_idx;
                    }
                }.lessThan);

                // P1: Opaque interior depth prepass (resolves arbitrary crossing planes per pixel)
                gl.glEnable(gl.GL_DEPTH_TEST);
                gl.glDepthFunc(gl.GL_LESS);
                gl.glDepthMask(gl.GL_TRUE);
                gl.glDisable(gl.GL_BLEND);
                gl.glColorMask(gl.GL_FALSE, gl.GL_FALSE, gl.GL_FALSE, gl.GL_TRUE);
                for (vis_slice) |*obj| {
                    self.bindAndDrawObject(active_win_prog, obj, 1, 0, active_is_multi, win_fx);
                }

                // P2: Back-to-front premultiplied OVER color + coverage composite (scene.a protected)
                gl.glDepthFunc(gl.GL_LEQUAL);
                gl.glDepthMask(gl.GL_FALSE);
                gl.glColorMask(gl.GL_TRUE, gl.GL_TRUE, gl.GL_TRUE, gl.GL_FALSE);
                gl.glEnable(gl.GL_BLEND);
                gl.glBlendFunc(gl.GL_ONE, gl.GL_ONE_MINUS_SRC_ALPHA);
                for (vis_slice) |*obj| {
                    self.bindAndDrawObject(active_win_prog, obj, 2, 0, active_is_multi, win_fx);
                }

                // P3: Majority-coverage semi-transparent edge depth fill (0.5 <= cov < 0.998)
                gl.glDisable(gl.GL_BLEND);
                gl.glDepthFunc(gl.GL_LESS);
                gl.glDepthMask(gl.GL_TRUE);
                gl.glColorMask(gl.GL_FALSE, gl.GL_FALSE, gl.GL_FALSE, gl.GL_TRUE);
                for (vis_slice) |*obj| {
                    self.bindAndDrawObject(active_win_prog, obj, 3, 0, active_is_multi, win_fx);
                }

                gl.glColorMask(gl.GL_TRUE, gl.GL_TRUE, gl.GL_TRUE, gl.GL_TRUE);
            }
            gl.glDepthFunc(gl.GL_LESS);
            gl.glDepthMask(gl.GL_TRUE);
            gl.glDisable(gl.GL_BLEND);
            gl.glDisable(gl.GL_DEPTH_TEST);
        }
        if (fx.use_bg or fx.use_window) SceneFx.unbind();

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
            setFloat(self.comp_prog, "uExposureEv", sample_eval.exposure_ev);
            setFloat(self.comp_prog, "uHighlightShoulder", s.film.highlight_shoulder);
            setFloat(self.comp_prog, "uVignette", 0.14);
            setFloat(self.comp_prog, "uGrainAmount", 0.0);
            setFloat(self.comp_prog, "uGrainSize", 1.0);
            setFloat(self.comp_prog, "uChromaticAberration", 0.0);
            setUint(self.comp_prog, "uFrameIndex", 0);
            setUint(self.comp_prog, "uSeed", s.meta.seed);
            setInt(self.comp_prog, "uTransparentBg", 0);
            setFloat(self.comp_prog, "uAspect", aspect);
            setVec2(self.comp_prog, "uCropScale", crop_scale);
            setVec2(self.comp_prog, "uCropOffset", crop_offset);
            gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);

            // Blit depth buffer from Pass 1 so 3D gizmos occlude cleanly behind all UI planes
            gl.glBindFramebuffer(gl.GL_READ_FRAMEBUFFER, self.scene_fbo);
            gl.glBindFramebuffer(gl.GL_DRAW_FRAMEBUFFER, self.final_fbo);
            gl.glBlitFramebuffer(
                @intCast(m),
                @intCast(m),
                @intCast(m + self.width),
                @intCast(m + self.height),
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
            self.gizmos.buildStageGizmosWithAspects(s, sample_eval, plane_w, plane_h, obj_aspects[0..obj_aspects_len], film_aspect);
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
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.tile_q_fbo);
        gl.glViewport(0, 0, @intCast(self.tile_q_w), @intCast(self.tile_q_h));
        gl.glUseProgram(self.tile_reduce_prog);
        gl.glActiveTexture(gl.GL_TEXTURE0);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.scene_tex);
        setInt(self.tile_reduce_prog, "uSceneTex", 0);
        gl.glActiveTexture(gl.GL_TEXTURE1);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.scene_cov_tex);
        setInt(self.tile_reduce_prog, "uCoverageTex", 1);
        setIvec2(self.tile_reduce_prog, "uSceneSize", .{ @intCast(self.scene_width), @intCast(self.scene_height) });
        gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);

        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.tile_fbo[0]);
        gl.glViewport(0, 0, @intCast(self.tile_w), @intCast(self.tile_h));
        gl.glUseProgram(self.tile_build_prog);
        gl.glActiveTexture(gl.GL_TEXTURE0);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.tile_q_tex);
        setInt(self.tile_build_prog, "uReduceTex", 0);
        setIvec2(self.tile_build_prog, "uReduceSize", .{ @intCast(self.tile_q_w), @intCast(self.tile_q_h) });
        setFloat(self.tile_build_prog, "uViewportHeight", h_f);
        setFloat(self.tile_build_prog, "uFocalLengthM", sample_eval.focal_length_mm * 0.001);
        setFloat(self.tile_build_prog, "uApertureFstop", sample_eval.aperture_fstop);
        setFloat(self.tile_build_prog, "uFocusDistanceM", sample_eval.focus_distance_m);
        setFloat(self.tile_build_prog, "uMaxCocPx", max_coc_px);
        gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);

        // -------------------------------------------------------------------
        // PASS 2b: Dilate Tile CoC Bounds (separable: horizontal -> tile[2], vertical -> tile[1])
        // -------------------------------------------------------------------
        const max_tap_reach = max_coc_px * (1.0 + @abs(sample_eval.axial_ca));
        const tile_rad: i32 = @intFromFloat(@ceil(max_tap_reach / 16.0));
        const use_gather_mip1 = max_tap_reach > 23.5;
        gl.glUseProgram(self.tile_dilate_prog);
        setInt(self.tile_dilate_prog, "uTileSrc", 0);
        setIvec2(self.tile_dilate_prog, "uTileSize", .{ @intCast(self.tile_w), @intCast(self.tile_h) });
        setInt(self.tile_dilate_prog, "uTileRadius", @min(tile_rad, 16));
        // Plane-interior flag must cover the full tap reach (+ bilinear footprint, wider on mip 1).
        const flag_reach = max_tap_reach + (if (use_gather_mip1) @as(f32, 4.0) else @as(f32, 2.0));
        const flag_rad: i32 = @intFromFloat(@ceil(flag_reach / 16.0));
        setInt(self.tile_dilate_prog, "uFlagRadius", @min(flag_rad, 16));
        gl.glActiveTexture(gl.GL_TEXTURE0);
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.tile_fbo[2]);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.tile_tex[0]);
        setIvec2(self.tile_dilate_prog, "uDir", .{ 1, 0 });
        gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.tile_fbo[1]);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.tile_tex[2]);
        setIvec2(self.tile_dilate_prog, "uDir", .{ 0, 1 });
        gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);

        // -------------------------------------------------------------------
        // PASS 2c: Tile-Accelerated Golden-Angle Spiral DoF
        // -------------------------------------------------------------------
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.dof_fbo);
        gl.glViewport(0, 0, @intCast(self.scene_width), @intCast(self.scene_height));
        const dof_prog: gl.GLuint = if (is_multi_stage) blk_m: {
            const slot = if (is_transparent != 0) &self.dof_prog_multi_transparent else &self.dof_prog_multi;
            if (slot.* == 0) {
                const src = if (is_transparent != 0) shaders.DOF_FRAG_MULTI_TRANSPARENT else shaders.DOF_FRAG_MULTI;
                const lbl = if (is_transparent != 0) "dof_multi_transparent" else "dof_multi";
                slot.* = shaders.compileProgram(shaders.FULLSCREEN_VERT, src, lbl) catch (if (is_transparent != 0) self.dof_prog_transparent else self.dof_prog);
            }
            break :blk_m slot.*;
        } else if (is_transparent != 0)
            self.dof_prog_transparent
        else
            self.dof_prog;
        gl.glUseProgram(dof_prog);

        // Single-plane analytic fast path is ONLY valid when rendering a single unposed legacy
        // plane at world z=0 without shaped cutouts; multi-object scenes always run the exact
        // per-texel depth gather with uInvZ zeroed so multi-depth occlusion/bokeh stays exact.
        const allow_analytic_inv_z = !is_multi_stage;
        const pz: f64 = active_pos[2];
        const inv_z_ok = allow_analytic_inv_z and @abs(pz) > 1e-4;
        const fast_ok = !is_multi_stage and !legacy_shaped and flag_rad <= 16 and inv_z_ok;

        gl.glActiveTexture(gl.GL_TEXTURE0);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.scene_tex);
        setInt(dof_prog, "uSceneTex", 0);
        gl.glActiveTexture(gl.GL_TEXTURE1);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.scene_cov_tex);
        setInt(dof_prog, "uCoverageTex", 1);
        gl.glActiveTexture(gl.GL_TEXTURE2);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.tile_tex[1]);
        setInt(dof_prog, "uTileTex", 2);
        gl.glActiveTexture(gl.GL_TEXTURE3);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.gather_tex);
        setInt(dof_prog, "uGatherTex", 3);
        // Far taps (> 24 px) read the half-resolution level of the radiance copy (fast path only).
        if (fast_ok and !self.compact_dof and use_gather_mip1) {
            gl.glGenerateMipmap(gl.GL_TEXTURE_2D);
            gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MIN_FILTER, GL_LINEAR_MIPMAP_NEAREST);
        } else {
            gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MIN_FILTER, gl.GL_LINEAR);
        }
        gl.glActiveTexture(gl.GL_TEXTURE0);
        if (inv_z_ok) {
            // UI plane (world z = 0): 1/viewDepth is affine in overscanned screen uv.
            const tan_x: f64 = @as(f64, os_half_tan_y) * @as(f64, os_aspect);
            const tan_y: f64 = os_half_tan_y;
            const rz: f64 = cam_right[2];
            const uz: f64 = cam_up[2];
            const fz: f64 = cam_fwd[2];
            const kz: f64 = -1.0 / pz;
            setVec3(dof_prog, "uInvZ", .{
                @floatCast(kz * 2.0 * rz * tan_x),
                @floatCast(kz * 2.0 * uz * tan_y),
                @floatCast(kz * (fz - rz * tan_x - uz * tan_y)),
            });
        } else {
            setVec3(dof_prog, "uInvZ", .{ 0.0, 0.0, 0.0 });
        }
        setInt(dof_prog, "uFastPath", if (fast_ok) 1 else 0);

        setIvec2(dof_prog, "uTileSize", .{ @intCast(self.tile_w), @intCast(self.tile_h) });
        setVec2(dof_prog, "uTexelSize", .{ 1.0 / sw_f, 1.0 / sh_f });
        setFloat(dof_prog, "uViewportHeight", h_f);
        setFloat(dof_prog, "uFocalLengthM", sample_eval.focal_length_mm * 0.001);
        setFloat(dof_prog, "uApertureFstop", sample_eval.aperture_fstop);
        setFloat(dof_prog, "uFocusDistanceM", sample_eval.focus_distance_m);
        setFloat(dof_prog, "uMaxCocPx", max_coc_px);
        setInt(dof_prog, "uTapCount", @intCast(@min(quality.dof_taps, 256)));
        setFloat(dof_prog, "uAxialCA", sample_eval.axial_ca);
        setFloat(dof_prog, "uOverscanPx", m_f);
        gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);
        return null;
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
        var fake_media = video_source.SceneMediaSet{
            .allocator = std.heap.page_allocator,
            .legacy = .{
                .states = .{
                    .allocator = std.heap.page_allocator,
                    .textures = @constCast(state_textures),
                    .videos = &.{},
                },
                .mask = null,
            },
            .objects = &.{},
        };
        return self.renderSceneWithStageCam(s, eval, &fake_media, mode, quality, transparent_override, stage_cam_opt);
    }

    pub fn renderScene(
        self: *Pipeline,
        s: *const stage_mod.Stage,
        eval: *const timeline_mod.EvaluatedFrame,
        media: *const video_source.SceneMediaSet,
        mode: RenderMode,
        quality: RenderQuality,
        transparent_override: bool,
    ) RenderOutput {
        return self.renderSceneWithStageCam(s, eval, media, mode, quality, transparent_override, null);
    }

    const DrawObject = struct {
        obj_idx: usize,
        model: cam_mod.Mat4,
        model_view: cam_mod.Mat4,
        normal: cam_mod.Vec3,
        plane_w: f32,
        plane_h: f32,
        corner_norm: f32,
        corner_m: f32,
        bezel_norm: f32,
        curr_tex: tex_mod.UiTexture,
        next_tex: tex_mod.UiTexture,
        transition_mix: f32,
        mask_tex: ?tex_mod.UiTexture,
        use_texture_alpha: bool,
        surface: stage_mod.SurfaceSettings,
        light_pool_intensity: f32,
        uv_rect: [4]f32 = stage_mod.FULL_UV_RECT,
        uv_inset: [2]f32 = .{ 0.0, 0.0 },
        opacity: f32 = 1.0,
        exposure_ev: f32 = 0.0,
        center_view_depth: f64,
        vbo_first: gl.GLint,
        vbo_count: gl.GLsizei,
    };

    fn bindAndDrawObject(
        self: *const Pipeline,
        prog: gl.GLuint,
        obj: *const DrawObject,
        pass_id: i32,
        show_shadow: i32,
        is_multi_prog: bool,
        fx: ?*const SceneFx,
    ) void {
        _ = self;
        const subpixel_layout_enum = stage_mod.SubpixelLayout.fromString(obj.surface.subpixel_layout) catch .rgb_stripe;
        setVec2(prog, "uPlaneSize", .{ obj.plane_w, obj.plane_h });
        if (is_multi_prog) {
            setMat4(prog, "uModel", &obj.model);
            setMat4(prog, "uModelView", &obj.model_view);
            setVec3(prog, "uPlaneNormal", obj.normal);
            setInt(prog, "uPass", pass_id);
            setInt(prog, "uShowShadow", show_shadow);
        } else {
            setMat4(prog, "uView", &obj.model_view);
        }
        if (fx) |f| f.uploadObject(prog, obj.obj_idx, obj.light_pool_intensity);

        gl.glActiveTexture(gl.GL_TEXTURE0);
        gl.glBindTexture(gl.GL_TEXTURE_2D, obj.curr_tex.id);
        setInt(prog, "uFrameCurr", 0);
        gl.glActiveTexture(gl.GL_TEXTURE1);
        gl.glBindTexture(gl.GL_TEXTURE_2D, obj.next_tex.id);
        setInt(prog, "uFrameNext", 1);
        if (is_multi_prog) {
            gl.glActiveTexture(gl.GL_TEXTURE2);
            gl.glBindTexture(gl.GL_TEXTURE_2D, if (obj.mask_tex) |mt| mt.id else obj.curr_tex.id);
            setInt(prog, "uMaskTex", 2);
            setInt(prog, "uUseTextureAlpha", if (obj.use_texture_alpha) 1 else 0);
            setInt(prog, "uHasMask", if (obj.mask_tex != null) 1 else 0);
            setVec4(prog, "uUvRect", obj.uv_rect);
            setVec2(prog, "uUvInset", obj.uv_inset);
            setFloat(prog, "uOpacity", obj.opacity);
            setFloat(prog, "uObjExposureEv", obj.exposure_ev);
        }
        setFloat(prog, "uTransitionMix", obj.transition_mix);

        setVec2(prog, "uVirtualRes", .{
            @floatFromInt(obj.surface.virtual_resolution[0]),
            @floatFromInt(obj.surface.virtual_resolution[1]),
        });
        setInt(prog, "uSubpixelLayout", @intCast(@backingInt(subpixel_layout_enum)));
        setFloat(prog, "uSubpixelStrength", obj.surface.subpixel_strength);
        setFloat(prog, "uSubpixelPeak", obj.surface.subpixel_peak);
        setFloat(prog, "uPixelGap", obj.surface.pixel_gap);
        setFloat(prog, "uGlassReflectivity", obj.surface.glass_reflectivity);
        setFloat(prog, "uGlassRoughness", obj.surface.glass_roughness);
        setFloat(prog, "uLightPoolIntensity", obj.light_pool_intensity);
        setFloat(prog, "uCornerRadiusNorm", obj.corner_norm);
        setFloat(prog, "uCornerRadiusM", obj.corner_m);
        setFloat(prog, "uBezelNorm", obj.bezel_norm);

        gl.glDrawArrays(gl.GL_TRIANGLES, obj.vbo_first, obj.vbo_count);
    }

    const ScreenPlate = struct {
        obj_idx: usize,
        eval: timeline_mod.EvaluatedObject,
    };

    /// Pass 4b: draws visible `space == "screen"` objects into `final_fbo` after the grade, ordered
    /// by `pose.position[2]` (higher on top, ties by object order). Plates bypass DoF, bloom, grade,
    /// grain and shutter blur.
    fn drawScreenPlates(
        self: *Pipeline,
        s: *const stage_mod.Stage,
        media: *const video_source.SceneMediaSet,
        time_sec: f64,
        transparent: bool,
    ) void {
        const objs = s.objects orelse return;
        var plates: [stage_mod.MAX_OBJECTS]ScreenPlate = undefined;
        var count: usize = 0;
        for (objs, 0..) |*obj, oi| {
            if (obj.effectiveSpace() != .screen) continue;
            const oe = timeline_mod.evaluateObject(obj, time_sec);
            if (!oe.isVisible()) continue;
            plates[count] = .{ .obj_idx = oi, .eval = oe };
            count += 1;
        }
        if (count == 0) return;
        // Insertion sort is stable, so equal z keeps object order.
        std.sort.insertion(ScreenPlate, plates[0..count], {}, struct {
            fn lessThan(_: void, a: ScreenPlate, b: ScreenPlate) bool {
                return a.eval.pose.position[2] < b.eval.pose.position[2];
            }
        }.lessThan);

        if (self.screen_plate_prog == 0) {
            self.screen_plate_prog = shaders.compileProgram(shaders.SCREEN_PLATE_VERT, shaders.SCREEN_PLATE_FRAG, "screen_plate") catch |err| {
                std.log.err("Failed to compile screen plate shader: {}", .{err});
                return;
            };
        }
        const prog = self.screen_plate_prog;
        const w_f: f32 = @floatFromInt(self.width);
        const h_f: f32 = @floatFromInt(self.height);

        gl.glBindVertexArray(self.empty_vao);
        gl.glViewport(0, 0, @intCast(self.width), @intCast(self.height));
        gl.glDisable(gl.GL_DEPTH_TEST);
        gl.glUseProgram(prog);
        setInt(prog, "uFrameCurr", 0);
        setInt(prog, "uFrameNext", 1);
        setInt(prog, "uMaskTex", 2);
        setInt(prog, "uDstTex", 3);
        setInt(prog, "uStraightDst", if (transparent) 1 else 0);
        if (transparent) {
            gl.glDisable(gl.GL_BLEND);
        } else {
            gl.glEnable(gl.GL_BLEND);
            gl.glBlendFuncSeparate(gl.GL_SRC_ALPHA, gl.GL_ONE_MINUS_SRC_ALPHA, gl.GL_ONE, gl.GL_ONE_MINUS_SRC_ALPHA);
        }

        for (plates[0..count]) |*plate| {
            const obj = &objs[plate.obj_idx];
            const oe = &plate.eval;
            const om = &media.objects[plate.obj_idx];
            const tex0 = om.states.textures[0];
            const curr_tex = om.states.textures[oe.curr_state_idx];
            const next_tex = om.states.textures[oe.next_state_idx];
            const tex_asp = @as(f32, @floatFromInt(tex0.width)) / @max(1.0, @as(f32, @floatFromInt(tex0.height)));

            const plate_w = obj.effectivePlaneWidth(s.stage) * w_f;
            const plate_h = plate_w / stage_mod.croppedAspect(tex_asp, oe.uv_rect);
            if (!(plate_w > 0.0) or !(plate_h > 0.0)) continue;
            const roll = oe.pose.rotation_deg[2] * (std.math.pi / 180.0);
            const cos_r: f32 = if (roll == 0.0) 1.0 else @cos(roll);
            const sin_r: f32 = if (roll == 0.0) 0.0 else @sin(roll);
            const vres_h: f32 = @floatFromInt(@max(@as(u32, 1), obj.effectiveSurface(s.surface).virtual_resolution[1]));

            if (transparent) {
                // Straight-alpha OVER has to read the frame it writes, so sample a copy. `passes_tex`
                // has the same size and format, and Pass 5 repaints it afterwards.
                gl.glActiveTexture(gl.GL_TEXTURE3);
                gl.glBindTexture(gl.GL_TEXTURE_2D, 0);
                gl.glBindFramebuffer(gl.GL_READ_FRAMEBUFFER, self.final_fbo);
                gl.glBindFramebuffer(gl.GL_DRAW_FRAMEBUFFER, self.passes_fbo);
                gl.glBlitFramebuffer(
                    0,
                    0,
                    @intCast(self.width),
                    @intCast(self.height),
                    0,
                    0,
                    @intCast(self.width),
                    @intCast(self.height),
                    gl.GL_COLOR_BUFFER_BIT,
                    gl.GL_NEAREST,
                );
                gl.glBindTexture(gl.GL_TEXTURE_2D, self.passes_tex);
            }
            gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.final_fbo);

            gl.glActiveTexture(gl.GL_TEXTURE0);
            gl.glBindTexture(gl.GL_TEXTURE_2D, curr_tex.id);
            gl.glActiveTexture(gl.GL_TEXTURE1);
            gl.glBindTexture(gl.GL_TEXTURE_2D, next_tex.id);
            gl.glActiveTexture(gl.GL_TEXTURE2);
            gl.glBindTexture(gl.GL_TEXTURE_2D, if (om.mask) |mt| mt.id else curr_tex.id);

            setVec2(prog, "uCenter", .{ oe.pose.position[0], oe.pose.position[1] });
            setVec2(prog, "uAxisX", .{ plate_w * cos_r / w_f, plate_w * sin_r / h_f });
            setVec2(prog, "uAxisY", .{ -plate_h * sin_r / w_f, plate_h * cos_r / h_f });
            setVec2(prog, "uInflate", .{ 1.0 + 2.0 / plate_w, 1.0 + 2.0 / plate_h });
            setVec2(prog, "uPlatePx", .{ plate_w, plate_h });
            setFloat(prog, "uCornerPx", obj.effectiveCornerRadiusPx(s.stage, s.surface) / vres_h * plate_h);
            setVec4(prog, "uUvRect", oe.uv_rect);
            setVec2(prog, "uUvInset", cropUvInset(oe.uv_rect, curr_tex));
            setFloat(prog, "uOpacity", oe.opacity);
            setFloat(prog, "uTransitionMix", oe.transition_mix);
            setInt(prog, "uUseTextureAlpha", if (obj.effectiveAlphaMode(s.surface) == .texture_alpha) 1 else 0);
            setInt(prog, "uHasMask", if (om.mask != null) 1 else 0);
            gl.glDrawArrays(gl.GL_TRIANGLES, 0, 6);
        }

        gl.glDisable(gl.GL_BLEND);
        for (0..4) |unit| {
            gl.glActiveTexture(@intCast(gl.GL_TEXTURE0 + unit));
            gl.glBindTexture(gl.GL_TEXTURE_2D, 0);
        }
        gl.glActiveTexture(gl.GL_TEXTURE0);
    }

    pub fn renderSceneWithStageCam(
        self: *Pipeline,
        s: *const stage_mod.Stage,
        eval: *const timeline_mod.EvaluatedFrame,
        media: *const video_source.SceneMediaSet,
        mode: RenderMode,
        quality: RenderQuality,
        transparent_override: bool,
        stage_cam_opt: ?gizmos_mod.StageCamera,
    ) RenderOutput {
        const desired_overscan = resolveOverscanPx(s, self.width, self.height, self.max_texture_size);
        self.ensureOverscan(desired_overscan);
        const w_f: f32 = @floatFromInt(self.width);
        const h_f: f32 = @floatFromInt(self.height);
        const aspect: f32 = w_f / @max(1.0, h_f);
        const m = self.overscan_px;
        const m_f: f32 = @floatFromInt(m);
        const sw_f: f32 = @floatFromInt(self.scene_width);
        const sh_f: f32 = @floatFromInt(self.scene_height);
        const crop_scale = [2]f32{
            if (m == 0) 1.0 else w_f / sw_f,
            if (m == 0) 1.0 else h_f / sh_f,
        };
        const crop_offset = [2]f32{
            if (m == 0) 0.0 else m_f / sw_f,
            if (m == 0) 0.0 else m_f / sh_f,
        };

        const is_multi_stage = s.hasObjects();
        const primary_tex0 = media.primaryTextures()[0];
        const plane_aspect = @as(f32, @floatFromInt(primary_tex0.width)) /
            @max(1.0, @as(f32, @floatFromInt(primary_tex0.height)));
        const plane_w = if (s.objects) |objs| objs[0].effectivePlaneWidth(s.stage) else s.stage.plane_width_m;
        const plane_h = plane_w / plane_aspect;

        const is_stage = (mode == .stage);
        const stage_cam = stage_cam_opt orelse gizmos_mod.StageCamera{};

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
        const legacy_shaped = !is_multi_stage and s.surface.isShaped();
        const show_shadow: i32 = if (!is_multi_stage and !legacy_shaped) 1 else 0;

        const corner_norm = s.stage.corner_radius_px / @max(1.0, @as(f32, @floatFromInt(s.surface.virtual_resolution[1])));
        const corner_m = corner_norm * plane_h;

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
        // `active_dof_tex`, `active_dof_cov_tex`, `bloom_q_tex[0]`, and `bloom_e_tex[0]` already
        // hold the exact bit-identical HDR buffers — skip Passes 1–3 and jump directly to Pass 4.
        var skip_passes_1_to_3 = false;
        var current_pass13_hash: ?[32]u8 = null;
        if (mode == .film and quality.enable_held_skip) {
            const hashes = self.computeSceneOpticalHashes(s, eval, media, mode, quality, transparent_override);
            current_pass13_hash = hashes.pass13;
            if (self.last_pass13_hash) |prev_hash| {
                if (std.mem.eql(u8, &prev_hash, &hashes.pass13) and self.active_dof_tex != 0) {
                    skip_passes_1_to_3 = true;
                }
            }
        } else {
            self.last_pass13_hash = null;
        }

        if (!skip_passes_1_to_3) {
            const shutter_angle = s.film.effectiveShutterAngleDeg();
            const shutter_samples: u32 = if (is_stage) 1 else s.film.effectiveShutterSamples();
            var used_shutter_accum = false;

            if (shutter_samples > 1) {
                var sub_evals: [stage_mod.FilmSettings.MAX_SHUTTER_SAMPLES]timeline_mod.EvaluatedFrame = undefined;
                var all_equal = true;
                for (0..shutter_samples) |k| {
                    const tk = timeline_mod.shutterSubframeTimeInShot(
                        s,
                        eval.time_sec,
                        s.meta.fps,
                        shutter_angle,
                        @intCast(k),
                        shutter_samples,
                    );
                    sub_evals[k] = timeline_mod.evaluateWithAspects(s, tk, eval.frame_index, plane_aspect, media.object_aspects);
                    if (k > 0 and !subframePass12Equal(s, &sub_evals[0], &sub_evals[k])) {
                        all_equal = false;
                    }
                }

                if (!all_equal and self.ensureShutterResources()) {
                    const inv_n: f32 = 1.0 / @as(f32, @floatFromInt(shutter_samples));
                    for (0..shutter_samples) |k| {
                        for (0..4) |unit| {
                            gl.glActiveTexture(@intCast(gl.GL_TEXTURE0 + unit));
                            gl.glBindTexture(gl.GL_TEXTURE_2D, 0);
                        }
                        gl.glActiveTexture(gl.GL_TEXTURE0);
                        _ = self.renderSamplePasses1And2(
                            s,
                            &sub_evals[k],
                            media,
                            quality,
                            false,
                            stage_cam,
                            bg_mode_i,
                            is_transparent,
                            is_multi_stage,
                            legacy_shaped,
                            show_shadow,
                            plane_w,
                            plane_h,
                            corner_norm,
                            corner_m,
                            h_f,
                            aspect,
                            coc_scale,
                            m,
                            m_f,
                            sw_f,
                            sh_f,
                            crop_scale,
                            crop_offset,
                        );

                        const dst: usize = k & 1;
                        const src: usize = 1 - dst;
                        const is_last = (k + 1 == shutter_samples);
                        gl.glBindVertexArray(self.empty_vao);
                        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.shutter_fbo[dst]);
                        gl.glViewport(0, 0, @intCast(self.scene_width), @intCast(self.scene_height));
                        gl.glUseProgram(self.shutter_accum_prog);

                        gl.glActiveTexture(gl.GL_TEXTURE0);
                        gl.glBindTexture(gl.GL_TEXTURE_2D, self.dof_tex);
                        setInt(self.shutter_accum_prog, "uCurrDof", 0);
                        gl.glActiveTexture(gl.GL_TEXTURE1);
                        gl.glBindTexture(gl.GL_TEXTURE_2D, self.dof_cov_tex);
                        setInt(self.shutter_accum_prog, "uCurrCov", 1);
                        gl.glActiveTexture(gl.GL_TEXTURE2);
                        gl.glBindTexture(gl.GL_TEXTURE_2D, self.shutter_dof_tex[src]);
                        setInt(self.shutter_accum_prog, "uPrevDof", 2);
                        gl.glActiveTexture(gl.GL_TEXTURE3);
                        gl.glBindTexture(gl.GL_TEXTURE_2D, self.shutter_cov_tex[src]);
                        setInt(self.shutter_accum_prog, "uPrevCov", 3);
                        setInt(self.shutter_accum_prog, "uFirst", if (k == 0) 1 else 0);
                        setFloat(self.shutter_accum_prog, "uScale", if (is_last) inv_n else 1.0);
                        gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);
                    }
                    for (0..4) |unit| {
                        gl.glActiveTexture(@intCast(gl.GL_TEXTURE0 + unit));
                        gl.glBindTexture(gl.GL_TEXTURE_2D, 0);
                    }
                    gl.glActiveTexture(gl.GL_TEXTURE0);

                    const final_slot: usize = (shutter_samples - 1) & 1;
                    self.active_dof_tex = self.shutter_dof_tex[final_slot];
                    self.active_dof_cov_tex = self.shutter_cov_tex[final_slot];
                    used_shutter_accum = true;
                }
            }

            if (!used_shutter_accum) {
                if (self.renderSamplePasses1And2(
                    s,
                    eval,
                    media,
                    quality,
                    is_stage,
                    stage_cam,
                    bg_mode_i,
                    is_transparent,
                    is_multi_stage,
                    legacy_shaped,
                    show_shadow,
                    plane_w,
                    plane_h,
                    corner_norm,
                    corner_m,
                    h_f,
                    aspect,
                    coc_scale,
                    m,
                    m_f,
                    sw_f,
                    sh_f,
                    crop_scale,
                    crop_offset,
                )) |stage_out| {
                    return stage_out;
                }
                self.active_dof_tex = self.dof_tex;
                self.active_dof_cov_tex = self.dof_cov_tex;
            }

            // -------------------------------------------------------------------
            // PASS 3: Dual-Tier Anti-Ghost Bloom (1/4 tight + 1/8 wide halation)
            // -------------------------------------------------------------------
            gl.glBindVertexArray(self.empty_vao);
            gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.bloom_q_fbo[0]);
            gl.glViewport(0, 0, @intCast(self.bloom_q_w), @intCast(self.bloom_q_h));
            gl.glUseProgram(self.bloom_pre_prog);
            gl.glActiveTexture(gl.GL_TEXTURE0);
            gl.glBindTexture(gl.GL_TEXTURE_2D, self.active_dof_tex);
            setInt(self.bloom_pre_prog, "uDofTex", 0);
            setVec2(self.bloom_pre_prog, "uSrcTexelSize", .{ 1.0 / sw_f, 1.0 / sh_f });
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
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.active_dof_tex);
        setInt(self.comp_prog, "uDofTex", 0);
        gl.glActiveTexture(gl.GL_TEXTURE1);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.active_dof_cov_tex);
        setInt(self.comp_prog, "uDofCovTex", 1);
        gl.glActiveTexture(gl.GL_TEXTURE2);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.bloom_q_tex[0]);
        setInt(self.comp_prog, "uBloomTightTex", 2);
        gl.glActiveTexture(gl.GL_TEXTURE3);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.bloom_e_tex[0]);
        setInt(self.comp_prog, "uBloomWideTex", 3);

        const has_grain = s.film.grain_amount > 0.0001;
        setFloat(self.comp_prog, "uBloomIntensity", eval.bloom_intensity);
        setFloat(self.comp_prog, "uExposureEv", eval.exposure_ev);
        setFloat(self.comp_prog, "uHighlightShoulder", s.film.highlight_shoulder);
        setFloat(self.comp_prog, "uVignette", s.film.vignette);
        setFloat(self.comp_prog, "uGrainAmount", s.film.grain_amount);
        setFloat(self.comp_prog, "uGrainSize", s.film.grain_size * coc_scale);
        setFloat(self.comp_prog, "uChromaticAberration", eval.chromatic_aberration);
        // Key film grain by `eval.frame_index` when grain is active; when grain is disabled,
        // keep spatial +/-0.5 LSB anti-banding dither static (`0`) so held frames are bit-identical.
        setUint(self.comp_prog, "uFrameIndex", if (has_grain) @truncate(eval.frame_index) else 0);
        setUint(self.comp_prog, "uSeed", s.meta.seed);
        setInt(self.comp_prog, "uTransparentBg", is_transparent);
        setFloat(self.comp_prog, "uAspect", aspect);
        setVec2(self.comp_prog, "uCropScale", crop_scale);
        setVec2(self.comp_prog, "uCropOffset", crop_offset);
        gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);

        self.drawScreenPlates(s, media, eval.time_sec, is_transparent != 0);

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
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.active_dof_tex);
        setInt(self.passes_prog, "uDofTex", 1);
        gl.glActiveTexture(gl.GL_TEXTURE2);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.bloom_q_tex[0]);
        setInt(self.passes_prog, "uBloomTex", 2);
        gl.glActiveTexture(gl.GL_TEXTURE3);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.final_tex);
        setInt(self.passes_prog, "uFinalTex", 3);

        setFloat(self.passes_prog, "uFocusDistanceM", eval.focus_distance_m);
        setVec2(self.passes_prog, "uViewportRes", .{ w_f, h_f });
        setVec2(self.passes_prog, "uCropScale", crop_scale);
        setVec2(self.passes_prog, "uCropOffset", crop_offset);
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

/// Digest of the v0.4 lighting settings that no evaluated frame carries: `cast_shadows`,
/// `screen_bounce`, `light_pool_roll_deg` and `lights`. Part of the Passes 1-3 digest; any other
/// cache of rendered pixels that hashes settings field by field needs it too.
pub fn stageLightingDigest(s: *const stage_mod.Stage) [32]u8 {
    var h = OpticalHasher.init();
    h.putBool(s.stage.cast_shadows orelse false);
    h.putF32(s.stage.effectiveScreenBounce());
    h.putF32(s.surface.light_pool_roll_deg orelse 0.0);
    const lights = s.stage.lights orelse &.{};
    h.putU32(@intCast(lights.len));
    for (lights) |*l| {
        h.putVec3(l.position);
        h.putVec2(l.spread);
        h.putF32(l.roll_deg);
        h.putVec3(l.color);
        h.putF32(l.intensity);
    }
    return h.final();
}

/// Resolved inputs of the opt-in lighting shaders (`BG_FRAG_FX`, `WINDOW_FRAG_FX`) for one sample.
const SceneFx = struct {
    const Casters = stage_mod.MAX_SHADOW_CASTERS;
    const Lights = stage_mod.MAX_STUDIO_LIGHTS;
    /// Texture units after the three that panels use.
    const BOUNCE_UNIT: u32 = 3;

    /// Panel frame as the shaders take it: unit axes with the half extents in `w`.
    const Panel = struct {
        center: [3]f32,
        x: [4]f32,
        y: [4]f32,
        n: [3]f32,

        fn init(model: *const cam_mod.Mat4, w: f32, h: f32) Panel {
            return .{
                .center = .{ model[12], model[13], model[14] },
                .x = .{ model[0], model[1], model[2], 0.5 * w },
                .y = .{ model[4], model[5], model[6], 0.5 * h },
                .n = .{ model[8], model[9], model[10] },
            };
        }
    };

    const Bounce = struct {
        gain: f32,
        mix: f32,
        tex: [2]tex_mod.UiTexture,
        uv_rect: [4]f32,
        use_alpha: bool,
        panel: Panel,
    };

    use_bg: bool,
    use_window: bool,

    /// Position and color of the primary light: `lights[0]`, or the evaluated light pool.
    key_pos: [3]f32,
    key_color: [3]f32,
    key_radius: f32,

    light_count: usize,
    light_pos: [Lights][4]f32 = @splat(@splat(0.0)),
    light_shape: [Lights][4]f32 = @splat(@splat(0.0)),
    light_color: [Lights][3]f32 = @splat(@splat(0.0)),
    /// No rig: light 0 is the light pool, whose intensity objects may override.
    pool_light: bool,

    caster_count: usize = 0,
    caster_obj: [Casters]usize = @splat(0),
    caster_center: [Casters][4]f32 = @splat(@splat(0.0)),
    caster_x: [Casters][4]f32 = @splat(@splat(0.0)),
    caster_y: [Casters][4]f32 = @splat(@splat(0.0)),
    caster_n: [Casters][4]f32 = @splat(@splat(0.0)),

    bounce: ?Bounce = null,

    fn init(
        s: *const stage_mod.Stage,
        eval: *const timeline_mod.EvaluatedFrame,
        media: *const video_source.SceneMediaSet,
        cyclorama: bool,
        legacy_w: f32,
        legacy_h: f32,
    ) SceneFx {
        const pool_roll = s.surface.light_pool_roll_deg orelse 0.0;
        const pool = [1]stage_mod.StudioLight{.{
            .position = eval.light_pool_pos,
            .spread = s.surface.light_pool_spread,
            .roll_deg = pool_roll,
            .color = s.surface.light_pool_color,
            .intensity = eval.light_pool_intensity,
        }};
        const rig = s.stage.lights orelse &.{};
        const lights: []const stage_mod.StudioLight = if (rig.len > 0) rig[0..@min(rig.len, Lights)] else &pool;

        const key = &lights[0];
        var fx: SceneFx = .{
            .use_bg = false,
            .use_window = rig.len > 0 or pool_roll != 0.0,
            .key_pos = key.position,
            .key_color = key.color,
            // Disc with about the softbox's area, floored like the shader floors `spread`.
            .key_radius = 0.5 * @sqrt(@max(0.05, key.spread[0]) * @max(0.05, key.spread[1])),
            .light_count = lights.len,
            .pool_light = rig.len == 0,
        };
        for (lights, 0..) |*l, i| {
            const roll: f64 = @as(f64, l.roll_deg) * (std.math.pi / 180.0);
            fx.light_pos[i] = .{ l.position[0], l.position[1], l.position[2], l.intensity };
            fx.light_shape[i] = .{
                l.spread[0],
                l.spread[1],
                if (roll == 0.0) 1.0 else @floatCast(@cos(roll)),
                if (roll == 0.0) 0.0 else @floatCast(@sin(roll)),
            };
            fx.light_color[i] = l.color;
        }

        if (s.stage.cast_shadows orelse false) fx.collectCasters(s, media, eval.time_sec);
        if (cyclorama) fx.bounce = resolveBounce(s, eval, media, legacy_w, legacy_h);

        fx.use_bg = cyclorama and (fx.caster_count > 0 or fx.bounce != null);
        fx.use_window = fx.use_window or fx.caster_count > 0 or fx.bounce != null;
        return fx;
    }

    fn objectSize(
        s: *const stage_mod.Stage,
        obj: *const stage_mod.StageObject,
        oe: *const timeline_mod.EvaluatedObject,
        om: *const video_source.ObjectMedia,
    ) [2]f32 {
        const tex0 = om.states.textures[0];
        const tex_asp = @as(f32, @floatFromInt(tex0.width)) / @max(1.0, @as(f32, @floatFromInt(tex0.height)));
        const w = obj.effectivePlaneWidth(s.stage);
        return .{ w, w / stage_mod.croppedAspect(tex_asp, oe.uv_rect) };
    }

    /// The first `MAX_SHADOW_CASTERS` visible objects, in object order so the set is stable while
    /// they move. Off-screen panels count: their shadows can still reach into the frame.
    fn collectCasters(self: *SceneFx, s: *const stage_mod.Stage, media: *const video_source.SceneMediaSet, time_sec: f64) void {
        for (s.objects orelse return, 0..) |*obj, oi| {
            if (self.caster_count == Casters) return;
            if (obj.effectiveSpace() != .world) continue;
            const oe = timeline_mod.evaluateObject(obj, time_sec);
            if (oe.opacity <= stage_mod.MIN_CASTER_OPACITY) continue;
            const size = objectSize(s, obj, &oe, &media.objects[oi]);
            const vres_h: f32 = @floatFromInt(@max(@as(u32, 1), obj.effectiveSurface(s.surface).virtual_resolution[1]));
            const radius = obj.effectiveCornerRadiusPx(s.stage, s.surface) / vres_h * size[1];
            const p = Panel.init(&oe.model, size[0], size[1]);
            const i = self.caster_count;
            self.caster_obj[i] = oi;
            self.caster_center[i] = .{ p.center[0], p.center[1], p.center[2], oe.opacity };
            self.caster_x[i] = p.x;
            self.caster_y[i] = p.y;
            self.caster_n[i] = .{ p.n[0], p.n[1], p.n[2], @min(radius, 0.5 * @min(size[0], size[1])) };
            self.caster_count += 1;
        }
    }

    fn resolveBounce(
        s: *const stage_mod.Stage,
        eval: *const timeline_mod.EvaluatedFrame,
        media: *const video_source.SceneMediaSet,
        legacy_w: f32,
        legacy_h: f32,
    ) ?Bounce {
        const gain = s.stage.effectiveScreenBounce();
        if (gain == 0.0) return null;
        if (s.objects) |objs| {
            const oi = timeline_mod.primaryFocusObject(s) orelse return null;
            const obj = &objs[oi];
            const oe = timeline_mod.evaluateObject(obj, eval.time_sec);
            if (!oe.isVisible()) return null;
            const om = &media.objects[oi];
            const size = objectSize(s, obj, &oe, om);
            return .{
                .gain = gain * oe.opacity * @exp2(oe.exposure_ev),
                .mix = oe.transition_mix,
                .tex = .{ om.states.textures[oe.curr_state_idx], om.states.textures[oe.next_state_idx] },
                .uv_rect = oe.uv_rect,
                .use_alpha = obj.effectiveAlphaMode(s.surface) == .texture_alpha,
                .panel = .init(&oe.model, size[0], size[1]),
            };
        }
        const textures = media.legacy.?.states.textures;
        return .{
            .gain = gain,
            .mix = eval.transition_mix,
            .tex = .{ textures[eval.curr_state_idx], textures[eval.next_state_idx] },
            .uv_rect = stage_mod.FULL_UV_RECT,
            .use_alpha = s.surface.effectiveAlphaMode() == .texture_alpha,
            .panel = .init(&cam_mod.identityMat4(), legacy_w, legacy_h),
        };
    }

    fn casterSlot(self: *const SceneFx, obj_idx: usize) i32 {
        for (self.caster_obj[0..self.caster_count], 0..) |oi, i| {
            if (oi == obj_idx) return @intCast(i);
        }
        return -1;
    }

    /// Uploads everything in `SCENE_FX_GLSL`. Leaves texture unit 0 active.
    fn upload(self: *const SceneFx, prog: gl.GLuint, fallback_tex: gl.GLuint) void {
        setInt(prog, "uCasterCount", @intCast(self.caster_count));
        setVec4Array(prog, "uCasterCenter", &self.caster_center);
        setVec4Array(prog, "uCasterX", &self.caster_x);
        setVec4Array(prog, "uCasterY", &self.caster_y);
        setVec4Array(prog, "uCasterN", &self.caster_n);
        setVec3(prog, "uShadowLightPos", self.key_pos);
        setFloat(prog, "uShadowLightRadius", self.key_radius);

        // The samplers always get a complete texture, even while the bounce is off.
        const ids: [2]gl.GLuint = if (self.bounce) |*b| .{ b.tex[0].id, b.tex[1].id } else .{ fallback_tex, fallback_tex };
        for (ids, [_][:0]const u8{ "uBounceCurr", "uBounceNext" }, 0..) |id, name, i| {
            const unit = BOUNCE_UNIT + i;
            gl.glActiveTexture(@intCast(gl.GL_TEXTURE0 + unit));
            gl.glBindTexture(gl.GL_TEXTURE_2D, id);
            setInt(prog, name, @intCast(unit));
        }
        gl.glActiveTexture(gl.GL_TEXTURE0);

        setFloat(prog, "uScreenBounce", if (self.bounce) |*b| b.gain else 0.0);
        const b = if (self.bounce) |*b| b else return;
        // Same blur whatever the capture scale or crop: the mip where the crop is 8 texels long.
        var lod: [2]f32 = undefined;
        var inset: [2]f32 = .{ 0.0, 0.0 };
        for (b.tex, 0..) |tex, i| {
            const w = @as(f32, @floatFromInt(@max(@as(u32, 1), tex.width))) * (b.uv_rect[2] - b.uv_rect[0]);
            const h = @as(f32, @floatFromInt(@max(@as(u32, 1), tex.height))) * (b.uv_rect[3] - b.uv_rect[1]);
            lod[i] = @max(0.0, @log2(@max(w, h)) - 3.0);
            const half_texel = 0.5 * @exp2(lod[i]);
            inset[0] = @max(inset[0], @min(0.5, half_texel / w));
            inset[1] = @max(inset[1], @min(0.5, half_texel / h));
        }
        setVec2(prog, "uBounceLod", lod);
        setVec2(prog, "uBounceInset", inset);
        setFloat(prog, "uBounceMix", b.mix);
        setVec4(prog, "uBounceUvRect", b.uv_rect);
        setInt(prog, "uBounceUseAlpha", if (b.use_alpha) 1 else 0);
        setVec3(prog, "uBounceCenter", b.panel.center);
        setVec4(prog, "uBounceX", b.panel.x);
        setVec4(prog, "uBounceY", b.panel.y);
        setVec3(prog, "uBounceN", b.panel.n);
    }

    fn uploadLights(self: *const SceneFx, prog: gl.GLuint) void {
        setInt(prog, "uLightCount", @intCast(self.light_count));
        setVec4Array(prog, "uLightPos", &self.light_pos);
        setVec4Array(prog, "uLightShape", &self.light_shape);
        setVec3Array(prog, "uLightColor", &self.light_color);
    }

    /// Per-panel inputs, set before each draw with the window program.
    fn uploadObject(self: *const SceneFx, prog: gl.GLuint, obj_idx: usize, pool_intensity: f32) void {
        setInt(prog, "uCasterSelf", self.casterSlot(obj_idx));
        if (self.pool_light) {
            var l = self.light_pos[0];
            l[3] = pool_intensity;
            setVec4(prog, "uLightPos", l);
        }
    }

    fn unbind() void {
        for ([_]u32{ BOUNCE_UNIT, BOUNCE_UNIT + 1 }) |unit| {
            gl.glActiveTexture(@intCast(gl.GL_TEXTURE0 + unit));
            gl.glBindTexture(gl.GL_TEXTURE_2D, 0);
        }
        gl.glActiveTexture(gl.GL_TEXTURE0);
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

const GL_R11F_G11F_B10F: gl.GLint = 0x8C3A;
const GL_R16F: gl.GLint = 0x822D;
const GL_TEXTURE_MAX_LEVEL: gl.GLenum = 0x813D;
const GL_LINEAR_MIPMAP_NEAREST: gl.GLint = 0x2701;

/// Desktop OpenGL 3.0+ (including macOS OpenGL 4.1 Core) guarantees `GL_R11F_G11F_B10F` is
/// color-renderable and filterable. OpenGL ES 3.0–3.2 requires `GL_EXT_color_buffer_float`
/// (or `GL_APPLE_color_buffer_packed_float`) to attach `GL_R11F_G11F_B10F` to an FBO.
fn hasR11fColorRenderable(caps: gl_mod.GlCaps) bool {
    if (!caps.is_gles) return true;
    var num_exts: gl.GLint = 0;
    gl.glGetIntegerv(gl.GL_NUM_EXTENSIONS, &num_exts);
    var i: gl.GLint = 0;
    while (i < num_exts) : (i += 1) {
        const ext_ptr = gl.glGetStringi(gl.GL_EXTENSIONS, @intCast(i));
        if (ext_ptr == null) continue;
        const ext = std.mem.span(@as([*:0]const u8, @ptrCast(ext_ptr)));
        if (std.mem.eql(u8, ext, "GL_EXT_color_buffer_float") or
            std.mem.eql(u8, ext, "GL_APPLE_color_buffer_packed_float"))
        {
            return true;
        }
    }
    return false;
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

fn setVec4(prog: gl.GLuint, name: [:0]const u8, v: [4]f32) void {
    const loc = gl.glGetUniformLocation(prog, name.ptr);
    if (loc >= 0) gl.glUniform4f(loc, v[0], v[1], v[2], v[3]);
}

fn setVec3Array(prog: gl.GLuint, name: [:0]const u8, v: []const [3]f32) void {
    const loc = gl.glGetUniformLocation(prog, name.ptr);
    if (loc >= 0) gl.glUniform3fv(loc, @intCast(v.len), @ptrCast(v.ptr));
}

fn setVec4Array(prog: gl.GLuint, name: [:0]const u8, v: []const [4]f32) void {
    const loc = gl.glGetUniformLocation(prog, name.ptr);
    if (loc >= 0) gl.glUniform4fv(loc, @intCast(v.len), @ptrCast(v.ptr));
}

fn setMat4(prog: gl.GLuint, name: [:0]const u8, m: *const cam_mod.Mat4) void {
    const loc = gl.glGetUniformLocation(prog, name.ptr);
    if (loc >= 0) gl.glUniformMatrix4fv(loc, 1, gl.GL_FALSE, m);
}
