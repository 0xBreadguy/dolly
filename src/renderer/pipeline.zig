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
const lut_mod = @import("lut.zig");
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
    /// 0 when the GPU couldn't link a program or make a target that the stage asks for (logged).
    /// There is no frame then; exports must fail instead of reading it.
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
    var raw_1080p = s.lens.effectiveOverscan1080p(s.maxAxialCa());
    // "auto" has to cover the whole blur reach, which stretched and bladed bokeh extend.
    const reach = BokehOptics.of(s).reach();
    if (raw_1080p > 0.0 and reach > 1.0 and s.lens.overscan_px.? == .auto) raw_1080p = @min(raw_1080p * reach, 128.0);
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

/// `film.bloom_scale_mode == "physical"`: the separable Gaussians of Pass 3, chosen so the glow covers
/// the same share of the frame height at any render size as texel mode covers at 1080p.
///
/// Variances add, so the plan works in variance. It takes the variance texel mode builds up at
/// 1080p (box downsampling, Gaussians, bilinear upsampling), scales it to the render height,
/// subtracts what resampling already contributes there and leaves the rest to equal Gaussians.
/// Frames well above 1080p start further down the pyramid, which keeps the passes few.
pub const BloomPlan = struct {
    /// Extra halvings before the tight tier: it runs at `1/4 >> level` and the wide one a level lower.
    level: u32,
    tight: Blur,
    wide: Blur,

    pub const Blur = struct {
        passes: u32,
        /// Step of each pass in texels, at most `MAX_STEP`.
        step: f32,
    };

    /// Wider steps make the 9-tap kernel skip texels and print ghost copies of bright edges.
    pub const MAX_STEP: f32 = 1.6;
    pub const MAX_LEVEL: u32 = 2;

    /// Variance in texels^2 that one `BLOOM_BLUR_FRAG` pass adds along its axis. A bilinear tap at
    /// `x` splits between its two texels, so its second moment interpolates `x^2` between integers.
    fn passVariance(step: f64) f64 {
        var sum: f64 = 0.0;
        for ([_][2]f64{ .{ 1.3846153846, 0.3162162162 }, .{ 3.2307692308, 0.0702702703 } }) |tap| {
            const x = tap[0] * step;
            const n = @floor(x);
            sum += 2.0 * tap[1] * (n * n + (x - n) * (2.0 * n + 1.0));
        }
        return sum;
    }

    /// Variance in pixels^2 of averaging down to `texel`-pixel texels and bilinearly back up.
    fn resampleVariance(texel: f64) f64 {
        return (texel * texel - 1.0) / 12.0 + texel * texel / 6.0;
    }

    fn solve(variance: f64) Blur {
        if (variance < 1e-3) return .{ .passes = 0, .step = 0.0 };
        const passes = @ceil(variance / passVariance(MAX_STEP));
        // `passVariance` only ever grows with the step.
        var lo: f64 = 0.0;
        var hi: f64 = MAX_STEP;
        for (0..40) |_| {
            const mid = 0.5 * (lo + hi);
            if (passVariance(mid) * passes < variance) lo = mid else hi = mid;
        }
        return .{ .passes = @intFromFloat(passes), .step = @floatCast(hi) };
    }

    /// `radius` is the clamped `film.bloom_radius`; `frame_h` is the output height without overscan.
    pub fn init(radius: f32, frame_h: f32) BloomPlan {
        const r: f64 = radius;
        const scale = @max(1e-3, @as(f64, frame_h) / 1080.0);
        // Texel mode at 1080p, in pixels^2. Its tiers have 4 and 8 pixel texels.
        const ref_tight = 16.0 * (passVariance(r) + passVariance(r * 1.25));
        const ref_wide = 64.0 * (passVariance(r * 1.1) + passVariance(r * 1.45));
        const want_tight = scale * scale * (resampleVariance(4.0) + ref_tight);
        const want_wide = scale * scale * (resampleVariance(8.0) + ref_tight + ref_wide);

        const level: u32 = @intFromFloat(std.math.clamp(@round(@log2(scale)), 0.0, @as(f64, MAX_LEVEL)));
        const texel = 4.0 * @exp2(@as(f64, @floatFromInt(level)));
        const tight = solve((want_tight - resampleVariance(texel)) / (texel * texel));
        const tight_px = @as(f64, @floatFromInt(tight.passes)) * passVariance(tight.step) * texel * texel;
        const wide = solve((want_wide - resampleVariance(2.0 * texel) - tight_px) / (4.0 * texel * texel));
        return .{ .level = level, .tight = tight, .wide = wide };
    }
};

/// One flat facet of a slab's side: a straight edge, or a slice of a rounded corner. Each is an
/// ordinary plane quad with its own frame, so it goes through `clipPlaneQuadToFrustum` and
/// `WINDOW_VERT_MULTI` like a panel does.
pub const SlabFacet = struct {
    /// Local +X runs along the outline, +Y towards the panel's face and +Z outwards.
    model: cam_mod.Mat4,
    model_view: cam_mod.Mat4,
    /// Outward normals at the start and end of the facet.
    n0: [3]f32,
    n1: [3]f32,
    /// Length along the outline, and the slab's thickness.
    size: [2]f32,
    /// Drawn quad: length, height, padding before the facet and in front of the face. The padding
    /// leaves room for antialiasing.
    quad: [4]f32,
    /// The facet's start/end is part of the silhouette.
    aa: [2]i32,
    vbo_first: gl.GLint = 0,
    vbo_count: gl.GLsizei = 0,
};

/// Facets per rounded corner. At 16 the outline stays within 0.13% of the corner radius.
const SLAB_CORNER_FACETS: usize = 16;
pub const MAX_SLAB_FACETS: usize = 4 * (1 + SLAB_CORNER_FACETS);

/// The facets of a slab's side that face the camera, `thickness_m` deep behind the panel `model` of
/// `w` x `h` metres. None when the camera is behind the face: the panel is flat from there.
/// `px_per_m` is the height in pixels of one metre at a view depth of one metre.
pub fn buildSlabFacets(
    out: *[MAX_SLAB_FACETS]SlabFacet,
    model: *const cam_mod.Mat4,
    view: *const cam_mod.Mat4,
    eye: [3]f32,
    w: f32,
    h: f32,
    corner_m: f32,
    thickness_m: f32,
    px_per_m: f32,
) []SlabFacet {
    const V3 = @Vector(3, f64);
    const H = struct {
        fn v3(m: *const cam_mod.Mat4, col: usize) V3 {
            return .{ m[col * 4], m[col * 4 + 1], m[col * 4 + 2] };
        }
        fn dot(a: V3, b: V3) f64 {
            return @reduce(.Add, a * b);
        }
        fn splat(x: f64) V3 {
            return @splat(x);
        }
    };
    const ax = H.v3(model, 0);
    const ay = H.v3(model, 1);
    const az = H.v3(model, 2);
    const center = H.v3(model, 3);
    const cam: V3 = .{ eye[0], eye[1], eye[2] };
    const rel = cam - center;
    if (!(thickness_m > 0.0) or !(H.dot(rel, az) > 0.0)) return out[0..0];
    const cam_xy = [2]f64{ H.dot(rel, ax), H.dot(rel, ay) };

    // The outline, counter-clockwise from the right edge's lower end, as points with normals.
    const Facet2 = struct { p: [2][2]f64, n: [2][2]f64, visible: bool };
    var outline: [MAX_SLAB_FACETS]Facet2 = undefined;
    var n_outline: usize = 0;
    const hw = 0.5 * @as(f64, w);
    const hh = 0.5 * @as(f64, h);
    const r = std.math.clamp(@as(f64, corner_m), 0.0, @min(hw, hh));
    const dirs = [5][2]f64{ .{ 1, 0 }, .{ 0, 1 }, .{ -1, 0 }, .{ 0, -1 }, .{ 1, 0 } };
    const arcs = [4][2]f64{ .{ hw - r, hh - r }, .{ r - hw, hh - r }, .{ r - hw, r - hh }, .{ hw - r, r - hh } };
    for (0..4) |side| {
        const n = dirs[side];
        const from = arcs[(side + 3) % 4];
        const to = arcs[side];
        const a = [2]f64{ from[0] + n[0] * r, from[1] + n[1] * r };
        const b = [2]f64{ to[0] + n[0] * r, to[1] + n[1] * r };
        if (@abs(b[0] - a[0]) + @abs(b[1] - a[1]) > 1e-7) {
            outline[n_outline] = .{ .p = .{ a, b }, .n = .{ n, n }, .visible = false };
            n_outline += 1;
        }
        if (r < 1e-5) continue;
        const next = dirs[side + 1];
        var prev = n;
        for (1..SLAB_CORNER_FACETS + 1) |k| {
            const ang = (std.math.pi / 2.0) * @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(SLAB_CORNER_FACETS));
            const c: f64 = if (k == SLAB_CORNER_FACETS) 0.0 else @cos(ang);
            const s: f64 = if (k == SLAB_CORNER_FACETS) 1.0 else @sin(ang);
            const cur = [2]f64{ n[0] * c + next[0] * s, n[1] * c + next[1] * s };
            outline[n_outline] = .{
                .p = .{ .{ to[0] + prev[0] * r, to[1] + prev[1] * r }, .{ to[0] + cur[0] * r, to[1] + cur[1] * r } },
                .n = .{ prev, cur },
                .visible = false,
            };
            n_outline += 1;
            prev = cur;
        }
    }
    for (outline[0..n_outline]) |*f| {
        const d = [2]f64{ f.p[1][0] - f.p[0][0], f.p[1][1] - f.p[0][1] };
        f.visible = d[1] * (cam_xy[0] - f.p[0][0]) - d[0] * (cam_xy[1] - f.p[0][1]) > 0.0;
    }

    const fwd = -V3{ view[2], view[6], view[10] };
    const thick: f64 = thickness_m;
    var count: usize = 0;
    for (outline[0..n_outline], 0..) |*f, i| {
        if (!f.visible) continue;
        const d = [2]f64{ f.p[1][0] - f.p[0][0], f.p[1][1] - f.p[0][1] };
        const len = @sqrt(d[0] * d[0] + d[1] * d[1]);
        const tangent = ax * H.splat(d[0] / len) + ay * H.splat(d[1] / len);
        const outward = ax * H.splat(d[1] / len) - ay * H.splat(d[0] / len);

        // Two pixels of padding along each axis, measured where a pixel covers most of the facet.
        var pad_along: f64 = 0.0;
        var pad_down: f64 = 0.0;
        for (f.p) |p| {
            const ray = center + ax * H.splat(p[0]) + ay * H.splat(p[1]) - az * H.splat(thick) - cam;
            const dist2 = @max(1e-12, H.dot(ray, ray));
            const px = @max(@as(f64, NEAR_PLANE_M), H.dot(ray, fwd)) / px_per_m;
            inline for (.{ tangent, az }, .{ &pad_along, &pad_down }) |axis, pad| {
                const along = H.dot(ray, axis);
                const sine = @sqrt(@max(0.0, 1.0 - along * along / dist2));
                pad.* = @max(pad.*, 2.0 * px / @max(0.01, sine));
            }
        }

        const mid = center + ax * H.splat(0.5 * (f.p[0][0] + f.p[1][0])) + ay * H.splat(0.5 * (f.p[0][1] + f.p[1][1])) - az * H.splat(0.5 * thick);
        var m: cam_mod.Mat4 = @splat(0.0);
        for ([_]V3{ tangent, az, outward, mid }, 0..) |col, ci| {
            for (0..3) |ri| m[ci * 4 + ri] = @floatCast(@as([3]f64, col)[ri]);
        }
        m[15] = 1.0;
        var normals: [2][3]f32 = undefined;
        for (f.n, &normals) |n, *dst| {
            const v: [3]f64 = ax * H.splat(n[0]) + ay * H.splat(n[1]);
            for (v, dst) |c, *o| o.* = @floatCast(c);
        }
        out[count] = .{
            .model = m,
            .model_view = cam_mod.mulMat4F64ToF32(view.*, m),
            .n0 = normals[0],
            .n1 = normals[1],
            .size = .{ @floatCast(len), thickness_m },
            .quad = .{ @floatCast(len + 2.0 * pad_along), @floatCast(thick + 2.0 * pad_down), @floatCast(pad_along), @floatCast(pad_down) },
            .aa = .{
                if (outline[(i + n_outline - 1) % n_outline].visible) 0 else 1,
                if (outline[(i + 1) % n_outline].visible) 0 else 1,
            },
        };
        count += 1;
    }
    return out[0..count];
}

/// Fixed multi-pass GLES 3.1/3.2 / OpenGL 4.1 Core HDR Render Graph:
/// Pass 1:   Scene HDR (RGBA16F RGB + Camera-space depth in Alpha, + R8 coverage MRT)
/// Pass 2a:  16x16 Tile CoC classification (maxAbsCoc, maxNearCoc, hasPlane)
/// Pass 2b:  Tile CoC dilation by ceil(maxCoc / 16)
/// Pass 2c:  Tile-accelerated Golden-angle spiral DoF (IGN jitter + axial CA -> RGBA16F)
/// Pass 3:   Dual-tier Bloom (1/4-res Karis prefilter + 1/4 & 1/8 tight separable Gaussian)
/// Pass 4:   Filmic Composite & Grade (straight-alpha un-premultiply for transparent -> RGBA8)
///           `renderSceneHdr` encodes PQ/HLG into its own RGBA16F target instead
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
    /// Slab sides of the sample being drawn, in the order of their objects.
    facets: std.ArrayList(SlabFacet) = .empty,
    facet_verts: std.ArrayList(PlaneVert) = .empty,
    facet_vao: gl.GLuint = 0,
    facet_vbo: gl.GLuint = 0,

    // Programs
    bg_prog: gl.GLuint = 0,
    win_prog: gl.GLuint = 0,
    win_multi_prog: gl.GLuint = 0,
    /// Linked on first use by stages with `cast_shadows`, `lights`, `screen_bounce` or a light roll.
    bg_fx_prog: gl.GLuint = 0,
    win_fx_prog: gl.GLuint = 0,
    /// Linked on first use by stages with a `thickness_mm` or `glass_depth_mm`.
    win_slab_prog: gl.GLuint = 0,
    tile_reduce_prog: gl.GLuint = 0,
    tile_build_prog: gl.GLuint = 0,
    tile_dilate_prog: gl.GLuint = 0,
    dof_prog: gl.GLuint = 0,
    dof_prog_transparent: gl.GLuint = 0,
    dof_prog_multi: gl.GLuint = 0,
    dof_prog_multi_transparent: gl.GLuint = 0,
    /// Linked on first use by stages with a tilted focus plane or shaped bokeh. Indexed by
    /// [multi-object][transparent] like `shaders.DOF_FRAG_OPTICS`.
    tile_build_optics_prog: gl.GLuint = 0,
    dof_optics_prog: [2][2]gl.GLuint = @splat(.{ 0, 0 }),
    shutter_accum_prog: gl.GLuint = 0,
    bloom_pre_prog: gl.GLuint = 0,
    bloom_down_prog: gl.GLuint = 0,
    bloom_blur_prog: gl.GLuint = 0,
    comp_prog: gl.GLuint = 0,
    /// Linked on first use by films with a `lut_path`.
    comp_lut_prog: gl.GLuint = 0,
    /// Linked on first use by `shoulder_mode == "hue_preserving"`, and by `renderSceneHdr`. Both are
    /// indexed by [has LUT].
    comp_hue_prog: [2]gl.GLuint = .{ 0, 0 },
    comp_hdr_prog: [2]gl.GLuint = .{ 0, 0 },
    passes_prog: gl.GLuint = 0,
    /// Linked on first use by stages with `space == "screen"` objects.
    screen_plate_prog: gl.GLuint = 0,
    screen_plate_hdr_prog: gl.GLuint = 0,
    line_prog: gl.GLuint = 0,
    /// Links the v0.5 optics and shoulder programs. Tests replace it to simulate a driver that can't.
    compile_v5: *const fn ([]const u8, []const u8, []const u8) anyerror!gl.GLuint = shaders.compileProgram,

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

    /// 1/16 and 1/32 levels, made on first use by physical bloom above 1080p.
    bloom_x_fbo: [BloomPlan.MAX_LEVEL][2]gl.GLuint = @splat(.{ 0, 0 }),
    bloom_x_tex: [BloomPlan.MAX_LEVEL][2]gl.GLuint = @splat(.{ 0, 0 }),
    /// Finished tight and wide tiers of the last Pass 3.
    active_bloom_tight: gl.GLuint = 0,
    active_bloom_wide: gl.GLuint = 0,

    final_fbo: gl.GLuint = 0,
    final_tex: gl.GLuint = 0,
    final_depth_rb: gl.GLuint = 0,
    final_hdr: bool = false,
    /// PQ/HLG frame, made by the first `renderSceneHdr`.
    final_hdr_fbo: gl.GLuint = 0,
    final_hdr_tex: gl.GLuint = 0,
    /// Reused by `readbackRgb16`: one RGBA float frame, made with the target above. Empty when memory
    /// is short.
    hdr_readback_buf: []f32 = &.{},

    passes_fbo: gl.GLuint = 0,
    passes_tex: gl.GLuint = 0,

    /// Held-Time 4K cache: SHA-256 of every optical input to Passes 1–3 for the currently
    /// populated `dof_tex` / `dof_cov_tex` / `active_bloom_tight` / `active_bloom_wide` FBOs.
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
        self.facets.deinit(std.heap.page_allocator);
        self.facet_verts.deinit(std.heap.page_allocator);
        self.freeHdrReadback();
        if (gl_valid) {
            self.destroyTargets();
            if (self.plane_vbo != 0) gl.glDeleteBuffers(1, &self.plane_vbo);
            if (self.plane_vao != 0) gl.glDeleteVertexArrays(1, &self.plane_vao);
            if (self.empty_vao != 0) gl.glDeleteVertexArrays(1, &self.empty_vao);
            if (self.facet_vbo != 0) gl.glDeleteBuffers(1, &self.facet_vbo);
            if (self.facet_vao != 0) gl.glDeleteVertexArrays(1, &self.facet_vao);
            if (self.bg_prog != 0) gl.glDeleteProgram(self.bg_prog);
            if (self.win_prog != 0) gl.glDeleteProgram(self.win_prog);
            if (self.win_multi_prog != 0) gl.glDeleteProgram(self.win_multi_prog);
            if (self.bg_fx_prog != 0) gl.glDeleteProgram(self.bg_fx_prog);
            if (self.win_fx_prog != 0) gl.glDeleteProgram(self.win_fx_prog);
            if (self.win_slab_prog != 0) gl.glDeleteProgram(self.win_slab_prog);
            if (self.tile_reduce_prog != 0) gl.glDeleteProgram(self.tile_reduce_prog);
            if (self.tile_build_prog != 0) gl.glDeleteProgram(self.tile_build_prog);
            if (self.tile_dilate_prog != 0) gl.glDeleteProgram(self.tile_dilate_prog);
            if (self.dof_prog != 0) gl.glDeleteProgram(self.dof_prog);
            if (self.dof_prog_transparent != 0) gl.glDeleteProgram(self.dof_prog_transparent);
            if (self.dof_prog_multi != 0) gl.glDeleteProgram(self.dof_prog_multi);
            if (self.dof_prog_multi_transparent != 0) gl.glDeleteProgram(self.dof_prog_multi_transparent);
            if (self.tile_build_optics_prog != 0) gl.glDeleteProgram(self.tile_build_optics_prog);
            for (self.dof_optics_prog) |row| for (row) |prog| if (prog != 0) gl.glDeleteProgram(prog);
            if (self.shutter_accum_prog != 0) gl.glDeleteProgram(self.shutter_accum_prog);
            if (self.bloom_pre_prog != 0) gl.glDeleteProgram(self.bloom_pre_prog);
            if (self.bloom_down_prog != 0) gl.glDeleteProgram(self.bloom_down_prog);
            if (self.bloom_blur_prog != 0) gl.glDeleteProgram(self.bloom_blur_prog);
            if (self.comp_prog != 0) gl.glDeleteProgram(self.comp_prog);
            if (self.comp_lut_prog != 0) gl.glDeleteProgram(self.comp_lut_prog);
            for (self.comp_hue_prog ++ self.comp_hdr_prog) |prog| if (prog != 0) gl.glDeleteProgram(prog);
            if (self.passes_prog != 0) gl.glDeleteProgram(self.passes_prog);
            if (self.screen_plate_prog != 0) gl.glDeleteProgram(self.screen_plate_prog);
            if (self.screen_plate_hdr_prog != 0) gl.glDeleteProgram(self.screen_plate_hdr_prog);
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
        self.destroyBloomExtra();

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
        self.active_bloom_tight = 0;
        self.active_bloom_wide = 0;
        self.last_pass13_hash = null;
    }

    fn destroyBloomExtra(self: *Pipeline) void {
        for (&self.bloom_x_fbo, &self.bloom_x_tex) |*fbos, *texs| {
            for (fbos) |*f| if (f.* != 0) gl.glDeleteFramebuffers(1, f);
            for (texs) |*t| if (t.* != 0) gl.glDeleteTextures(1, t);
            fbos.* = .{ 0, 0 };
            texs.* = .{ 0, 0 };
        }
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
        self.destroyHdrTargets();
    }

    fn destroyHdrTargets(self: *Pipeline) void {
        if (self.final_hdr_fbo != 0) gl.glDeleteFramebuffers(1, &self.final_hdr_fbo);
        if (self.final_hdr_tex != 0) gl.glDeleteTextures(1, &self.final_hdr_tex);
        self.final_hdr_fbo = 0;
        self.final_hdr_tex = 0;
        self.freeHdrReadback();
    }

    fn freeHdrReadback(self: *Pipeline) void {
        std.heap.page_allocator.free(self.hdr_readback_buf);
        self.hdr_readback_buf = &.{};
    }

    /// Makes the output-sized RGBA16F target and its readback buffer if they don't exist yet.
    fn ensureHdrTargets(self: *Pipeline) bool {
        if (self.final_hdr_fbo != 0) return true;
        self.final_hdr_tex = createRenderTex(self.width, self.height, gl_mod.GL_RGBA16F, gl.GL_RGBA, gl_mod.GL_HALF_FLOAT, gl.GL_LINEAR);
        gl.glGenFramebuffers(1, &self.final_hdr_fbo);
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.final_hdr_fbo);
        gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT0, gl.GL_TEXTURE_2D, self.final_hdr_tex, 0);
        checkFbo("final_hdr") catch {
            self.destroyHdrTargets();
            return false;
        };
        // `readbackRgb16` still works without it, in small pieces.
        const len = @as(usize, self.width) * self.height * 4;
        self.hdr_readback_buf = std.heap.page_allocator.alloc(f32, len) catch &.{};
        return true;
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
        h13.putVec2(eval.light_pool_spread);
        h13.putVec3(eval.light_pool_color);

        // Lens & DoF (Pass 2a/2b/2c)
        h13.putF32(eval.aperture_fstop);
        h13.putF32(eval.focus_distance_m);
        h13.putF32(eval.axial_ca);
        // Follows the focused panel's pose and racks between panels, which the distance alone misses.
        if (BokehOptics.of(s).tilted) {
            for (resolveFocusPlane(s, eval, media, &view)) |v| h13.putF32(v);
        }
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
            vec3EqBits(a.light_pool_color, b.light_pool_color) and
            f32EqBits(a.light_pool_spread[0], b.light_pool_spread[0]) and
            f32EqBits(a.light_pool_spread[1], b.light_pool_spread[1]) and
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
        if (s.lens.effectiveTiltAlignObject() > 0.0 and
            !std.meta.eql(FocusAim.at(s, a.time_sec), FocusAim.at(s, b.time_sec))) return false;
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
        }

        h13.putBytes(&stageLightingDigest(s));
        h13.putBytes(&stageOpticsDigest(s));
        hashLensV5(&h13, s);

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
        const lut = activeLut(s, media);
        h4.putBool(lut != null);
        if (lut) |l| {
            h4.putBytes(&l.sha256);
            h4.putF32(s.film.effectiveLutStrength());
        }
        // The other v0.5 settings shape Passes 1-3 and reached `pass13` in resolved form.
        h4.putU32(@backingInt(s.film.effectiveShoulderMode()));
        h4.putU32(@backingInt(s.film.effectiveHdrTransfer()));
        h4.putF32(s.film.effectiveHdrPaperWhiteNits());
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

        var slab = SlabUse.of(s);
        if (slab.thick or slab.glass) {
            if (self.win_slab_prog == 0) {
                self.win_slab_prog = shaders.compileProgram(shaders.WINDOW_VERT_MULTI, shaders.WINDOW_FRAG_SLAB, "window_slab") catch 0;
            }
            if (self.win_slab_prog == 0) slab = .{};
        }
        self.facets.clearRetainingCapacity();
        self.facet_verts.clearRetainingCapacity();
        const facet_cam = FacetCamera{
            .eye = active_pos,
            .view = view,
            .proj = os_proj,
            .px_per_m = h_f / (2.0 * half_tan_y),
        };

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
                const eff_surf = obj.effectiveSurface(base_surf);
                const facets: FacetRange = if (slab.thick) self.addSlabFacets(
                    &facet_cam,
                    &oe.model,
                    ow,
                    oh,
                    obj.effectiveCornerRadiusPx(s.stage, s.surface) / @max(1.0, @as(f32, @floatFromInt(eff_surf.virtual_resolution[1]))) * oh,
                    obj.effectiveThicknessMm(s.stage, s.surface) * 0.001,
                ) else .{};
                if (clipped.count < 3 and facets.count == 0) continue;

                if (clipped.count > 0) gl.glBufferSubData(
                    gl.GL_ARRAY_BUFFER,
                    @intCast(vbo_cursor * @sizeOf(PlaneVert)),
                    @intCast(clipped.count * @sizeOf(PlaneVert)),
                    &clipped.verts,
                );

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
                    .glass_depth_m = if (slab.glass) obj.effectiveGlassDepthMm(s.stage, s.surface) * 0.001 else 0.0,
                    .facets = facets,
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
            const facets: FacetRange = if (slab.thick) self.addSlabFacets(
                &facet_cam,
                &cam_mod.identityMat4(),
                plane_w,
                plane_h,
                corner_m,
                s.stage.effectiveThicknessMm(s.surface) * 0.001,
            ) else .{};
            if (clipped.count >= 3 or facets.count > 0) {
                if (clipped.count > 0) gl.glBufferSubData(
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
                    .glass_depth_m = if (slab.glass) s.stage.effectiveGlassDepthMm(s.surface) * 0.001 else 0.0,
                    .facets = facets,
                    .center_view_depth = -@as(f64, view[14]),
                    .vbo_first = 0,
                    .vbo_count = @intCast(clipped.count),
                };
                vis_count = 1;
            }
        }

        // 1b: Draw visible 3D UI plane(s)
        if (vis_count > 0) {
            self.uploadFacetVerts();
            const use_win_multi = is_multi_stage or legacy_shaped;
            const use_slab = slab.thick or slab.glass;
            if (fx.use_window and !use_slab and self.win_fx_prog == 0) {
                self.win_fx_prog = shaders.compileProgram(shaders.WINDOW_VERT_MULTI, shaders.WINDOW_FRAG_FX, "window_fx") catch 0;
            }
            // The slab shader includes the whole light rig, with the light pool as its only light.
            const win_fx: ?*const SceneFx = if (use_slab or (fx.use_window and self.win_fx_prog != 0)) &fx else null;
            const active_win_prog: gl.GLuint = if (use_slab) self.win_slab_prog else if (win_fx != null) self.win_fx_prog else if (use_win_multi) blk_w: {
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
            setVec2(active_win_prog, "uLightPoolSpread", sample_eval.light_pool_spread);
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

            if (vis_count == 1 and !slab.thick) {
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
        if (fx.use_bg or fx.use_window or slab.thick or slab.glass) SceneFx.unbind();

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
        const bokeh = BokehOptics.of(s);
        // `renderSceneTo` linked both programs, or gave up on the frame.
        const optics_prog: ?gl.GLuint = if (bokeh.active) self.dof_optics_prog[@intFromBool(is_multi_stage)][@intFromBool(is_transparent != 0)] else null;
        const optics_uniforms: OpticsUniforms = if (optics_prog != null) .{
            .focus_plane = resolveFocusPlane(s, sample_eval, media, &view),
            .tan_half = .{ os_half_tan_y * os_aspect, os_half_tan_y },
            .lens = .{ sample_eval.focal_length_mm * 0.001, sample_eval.aperture_fstop, h_f / (cam_mod.SENSOR_HEIGHT_MM * 0.001), max_coc_px },
        } else undefined;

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
        const tile_build_prog = if (optics_prog != null) self.tile_build_optics_prog else self.tile_build_prog;
        gl.glUseProgram(tile_build_prog);
        gl.glActiveTexture(gl.GL_TEXTURE0);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.tile_q_tex);
        setInt(tile_build_prog, "uReduceTex", 0);
        setIvec2(tile_build_prog, "uReduceSize", .{ @intCast(self.tile_q_w), @intCast(self.tile_q_h) });
        setFloat(tile_build_prog, "uViewportHeight", h_f);
        setFloat(tile_build_prog, "uFocalLengthM", sample_eval.focal_length_mm * 0.001);
        setFloat(tile_build_prog, "uApertureFstop", sample_eval.aperture_fstop);
        setFloat(tile_build_prog, "uFocusDistanceM", sample_eval.focus_distance_m);
        setFloat(tile_build_prog, "uMaxCocPx", max_coc_px);
        if (optics_prog != null) {
            optics_uniforms.upload(tile_build_prog);
            setVec2(tile_build_prog, "uSceneSize", .{ sw_f, sh_f });
        }
        gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);

        // -------------------------------------------------------------------
        // PASS 2b: Dilate Tile CoC Bounds (separable: horizontal -> tile[2], vertical -> tile[1])
        // -------------------------------------------------------------------
        const round_reach = max_coc_px * (1.0 + @abs(sample_eval.axial_ca));
        const max_tap_reach = if (optics_prog != null) round_reach * bokeh.reach() else round_reach;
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
        // One pass reaches 16 tiles. Stretched bokeh can go further at high resolutions.
        var tiles_left: i32 = if (optics_prog != null) tile_rad - 16 else 0;
        while (tiles_left > 0) : (tiles_left -= 16) {
            setInt(self.tile_dilate_prog, "uTileRadius", @min(tiles_left, 16));
            for ([_][2]usize{ .{ 1, 2 }, .{ 2, 1 } }, [_][2]i32{ .{ 1, 0 }, .{ 0, 1 } }) |step, dir| {
                gl.glBindTexture(gl.GL_TEXTURE_2D, 0);
                gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.tile_fbo[step[1]]);
                gl.glBindTexture(gl.GL_TEXTURE_2D, self.tile_tex[step[0]]);
                setIvec2(self.tile_dilate_prog, "uDir", dir);
                gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);
            }
        }

        // -------------------------------------------------------------------
        // PASS 2c: Tile-Accelerated Golden-Angle Spiral DoF
        // -------------------------------------------------------------------
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, self.dof_fbo);
        gl.glViewport(0, 0, @intCast(self.scene_width), @intCast(self.scene_height));
        const dof_prog: gl.GLuint = if (optics_prog) |prog| prog else if (is_multi_stage) blk_m: {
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
        // A slab's side is fully covered too, but it isn't on that plane.
        // The optics shaders only have the exact gather.
        const fast_ok = optics_prog == null and !is_multi_stage and !legacy_shaped and !slab.thick and flag_rad <= 16 and inv_z_ok;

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
        if (optics_prog != null) {
            optics_uniforms.upload(dof_prog);
            // Measured on the output frame, so overscan doesn't move the cat's eyes.
            setVec2(dof_prog, "uFrameNdc", .{ 2.0 * sw_f / @max(1.0, h_f), 2.0 * sh_f / @max(1.0, h_f) });
            setVec2(dof_prog, "uBokehStretch", bokeh.stretch);
            setVec3(dof_prog, "uIris", .{ @floatFromInt(bokeh.blades), bokeh.iris_rot_rad, bokeh.irisScale() });
            setFloat(dof_prog, "uCatsEye", bokeh.cats_eye);
        }
        gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);
        return null;
    }

    /// The gather program for stages with `BokehOptics`, or null (logged) when it doesn't link.
    fn ensureOpticsPrograms(self: *Pipeline, multi: bool, transparent: bool) ?gl.GLuint {
        const mi = @intFromBool(multi);
        const ti = @intFromBool(transparent);
        if (self.tile_build_optics_prog == 0) {
            self.tile_build_optics_prog = self.compile_v5(shaders.FULLSCREEN_VERT, shaders.DOF_TILE_BUILD_OPTICS_FRAG, "dof_tile_build_optics") catch return null;
        }
        const slot = &self.dof_optics_prog[mi][ti];
        if (slot.* == 0) {
            slot.* = self.compile_v5(shaders.FULLSCREEN_VERT, shaders.DOF_FRAG_OPTICS[mi][ti], "dof_optics") catch return null;
        }
        return slot.*;
    }

    /// False (logged) when the stage asks for v0.5 optics or the hue-preserving shoulder and the GPU
    /// can't link the program.
    fn ensureV5Programs(
        self: *Pipeline,
        s: *const stage_mod.Stage,
        multi: bool,
        transparent: bool,
        has_lut: bool,
        hdr: stage_mod.HdrTransfer,
    ) bool {
        if (BokehOptics.of(s).active and self.ensureOpticsPrograms(multi, transparent) == null) return false;
        // HDR has no shoulder.
        if (hdr == .sdr and s.film.effectiveShoulderMode() == .hue_preserving) {
            const slot = &self.comp_hue_prog[@intFromBool(has_lut)];
            if (slot.* == 0) {
                slot.* = self.compile_v5(shaders.FULLSCREEN_VERT, shaders.COMPOSITE_FRAG_HUE[@intFromBool(has_lut)], "composite_hue") catch return false;
            }
        }
        return true;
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

    /// Renders a film frame encoded for HDR delivery: Rec.2020 primaries with a PQ or HLG signal in
    /// `[0, 1]`, in an RGBA16F target. Read it with `readbackRgb16`.
    ///
    /// Passes 1-3 are the ones `renderScene` runs, and share its held-frame cache. Pass 4 differs:
    /// - Linear 1.0 (SDR white, and the white of screen plates) shows at `film.hdr_paper_white_nits`.
    /// - `film.highlight_shoulder` and `shoulder_mode` don't apply. Highlights keep their real
    ///   intensity up to 800 nits (PQ) or about 820 (HLG), then roll off towards 1000.
    /// - A film LUT grades colors up to SDR white exactly as in SDR. Brighter ones are graded at the
    ///   brightest SDR version of their hue, then get their intensity back.
    ///
    /// The frame is always opaque.
    ///
    /// `hdr_transfer` comes from the caller, so a delivery can override the stage. `.sdr` is the same
    /// as `renderScene` in film mode. When the GPU can't make the HDR target or program, the error is
    /// logged and `fbo` is 0; treat that as a failed export.
    pub fn renderSceneHdr(
        self: *Pipeline,
        s: *const stage_mod.Stage,
        eval: *const timeline_mod.EvaluatedFrame,
        media: *const video_source.SceneMediaSet,
        quality: RenderQuality,
        hdr_transfer: stage_mod.HdrTransfer,
    ) RenderOutput {
        return self.renderSceneTo(s, eval, media, .film, quality, false, null, hdr_transfer);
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
        glass_depth_m: f32 = 0.0,
        facets: FacetRange = .{},
        center_view_depth: f64,
        vbo_first: gl.GLint,
        vbo_count: gl.GLsizei,
    };

    /// Slice of `Pipeline.facets`.
    const FacetRange = struct { first: usize = 0, count: usize = 0 };

    const FacetCamera = struct {
        eye: [3]f32,
        view: cam_mod.Mat4,
        proj: cam_mod.Mat4,
        px_per_m: f32,
    };

    fn addSlabFacets(
        self: *Pipeline,
        cam: *const FacetCamera,
        model: *const cam_mod.Mat4,
        w: f32,
        h: f32,
        corner_m: f32,
        thickness_m: f32,
    ) FacetRange {
        const gpa = std.heap.page_allocator;
        const first = self.facets.items.len;
        var buf: [MAX_SLAB_FACETS]SlabFacet = undefined;
        for (buildSlabFacets(&buf, model, &cam.view, cam.eye, w, h, corner_m, thickness_m, cam.px_per_m)) |facet| {
            const clipped = clipPlaneQuadToFrustum(facet.quad[0], facet.quad[1], &facet.model_view, &cam.proj);
            if (clipped.count < 3) continue;
            var f = facet;
            f.vbo_first = @intCast(self.facet_verts.items.len);
            f.vbo_count = @intCast(clipped.count);
            self.facet_verts.appendSlice(gpa, clipped.verts[0..clipped.count]) catch break;
            self.facets.append(gpa, f) catch break;
        }
        return .{ .first = first, .count = self.facets.items.len - first };
    }

    fn uploadFacetVerts(self: *Pipeline) void {
        const verts = self.facet_verts.items;
        if (verts.len == 0) return;
        if (self.facet_vao == 0) {
            gl.glGenVertexArrays(1, &self.facet_vao);
            gl.glGenBuffers(1, &self.facet_vbo);
            gl.glBindVertexArray(self.facet_vao);
            gl.glBindBuffer(gl.GL_ARRAY_BUFFER, self.facet_vbo);
            gl.glEnableVertexAttribArray(0);
            gl.glVertexAttribPointer(0, 2, gl.GL_FLOAT, gl.GL_FALSE, @sizeOf(PlaneVert), null);
            gl.glEnableVertexAttribArray(1);
            gl.glVertexAttribPointer(1, 2, gl.GL_FLOAT, gl.GL_FALSE, @sizeOf(PlaneVert), @ptrFromInt(2 * @sizeOf(f32)));
            gl.glBindVertexArray(self.plane_vao);
        }
        gl.glBindBuffer(gl.GL_ARRAY_BUFFER, self.facet_vbo);
        gl.glBufferData(gl.GL_ARRAY_BUFFER, @intCast(verts.len * @sizeOf(PlaneVert)), verts.ptr, gl.GL_STREAM_DRAW);
    }

    /// Draws a slab's side before its face, whose antialiased rim then blends over the metal.
    fn drawSlabFacets(
        self: *const Pipeline,
        prog: gl.GLuint,
        obj: *const DrawObject,
        pass_id: i32,
        fx: *const SceneFx,
    ) void {
        if (obj.facets.count == 0) return;
        gl.glBindVertexArray(self.facet_vao);
        // Unused here, but drivers want a complete texture behind every sampler of the program.
        for ([_][:0]const u8{ "uFrameCurr", "uFrameNext", "uMaskTex" }, 0..) |name, unit| {
            gl.glActiveTexture(@intCast(gl.GL_TEXTURE0 + unit));
            gl.glBindTexture(gl.GL_TEXTURE_2D, obj.curr_tex.id);
            setInt(prog, name, @intCast(unit));
        }
        setInt(prog, "uEdge", 1);
        setInt(prog, "uPass", pass_id);
        setVec3(prog, "uPlaneNormal", obj.normal);
        setFloat(prog, "uOpacity", obj.opacity);
        fx.uploadObject(prog, obj.obj_idx, obj.light_pool_intensity);
        for (self.facets.items[obj.facets.first..][0..obj.facets.count]) |*f| {
            setVec2(prog, "uPlaneSize", .{ f.quad[0], f.quad[1] });
            setMat4(prog, "uModel", &f.model);
            setMat4(prog, "uModelView", &f.model_view);
            setVec2(prog, "uEdgeSize", f.size);
            setVec4(prog, "uEdgeQuad", f.quad);
            setIvec2(prog, "uEdgeAa", f.aa);
            setVec3(prog, "uEdgeN0", f.n0);
            setVec3(prog, "uEdgeN1", f.n1);
            gl.glDrawArrays(gl.GL_TRIANGLES, f.vbo_first, f.vbo_count);
        }
        setInt(prog, "uEdge", 0);
        gl.glBindVertexArray(self.plane_vao);
    }

    fn bindAndDrawObject(
        self: *const Pipeline,
        prog: gl.GLuint,
        obj: *const DrawObject,
        pass_id: i32,
        show_shadow: i32,
        is_multi_prog: bool,
        fx: ?*const SceneFx,
    ) void {
        if (fx) |f| self.drawSlabFacets(prog, obj, pass_id, f);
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
            setFloat(prog, "uGlassDepthM", obj.glass_depth_m);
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

    /// Texture unit of the film LUT, after the four 2D inputs of Pass 4.
    const LUT_UNIT: u32 = 4;

    const ScreenPlate = struct {
        obj_idx: usize,
        eval: timeline_mod.EvaluatedObject,
    };

    /// Pass 4b: draws visible `space == "screen"` objects into the finished frame (`final_fbo`, or
    /// `final_hdr_fbo` for HDR), ordered by `pose.position[2]` (higher on top, ties by object order).
    /// Plates bypass DoF, bloom, grade, grain and shutter blur. `transparent` is for SDR only. False when
    /// they couldn't be drawn.
    fn drawScreenPlates(
        self: *Pipeline,
        s: *const stage_mod.Stage,
        media: *const video_source.SceneMediaSet,
        time_sec: f64,
        transparent: bool,
        hdr: stage_mod.HdrTransfer,
    ) bool {
        const objs = s.objects orelse return true;
        var plates: [stage_mod.MAX_OBJECTS]ScreenPlate = undefined;
        var count: usize = 0;
        for (objs, 0..) |*obj, oi| {
            if (obj.effectiveSpace() != .screen) continue;
            const oe = timeline_mod.evaluateObject(obj, time_sec);
            if (!oe.isVisible()) continue;
            plates[count] = .{ .obj_idx = oi, .eval = oe };
            count += 1;
        }
        if (count == 0) return true;
        // Insertion sort is stable, so equal z keeps object order.
        std.sort.insertion(ScreenPlate, plates[0..count], {}, struct {
            fn lessThan(_: void, a: ScreenPlate, b: ScreenPlate) bool {
                return a.eval.pose.position[2] < b.eval.pose.position[2];
            }
        }.lessThan);

        const is_hdr = hdr != .sdr;
        const slot = if (is_hdr) &self.screen_plate_hdr_prog else &self.screen_plate_prog;
        if (slot.* == 0) {
            const frag = if (is_hdr) shaders.SCREEN_PLATE_FRAG_HDR else shaders.SCREEN_PLATE_FRAG;
            slot.* = shaders.compileProgram(shaders.SCREEN_PLATE_VERT, frag, "screen_plate") catch |err| {
                std.log.err("Failed to compile screen plate shader: {}", .{err});
                return false;
            };
        }
        const prog = slot.*;
        const dst_fbo = if (is_hdr) self.final_hdr_fbo else self.final_fbo;
        const w_f: f32 = @floatFromInt(self.width);
        const h_f: f32 = @floatFromInt(self.height);

        gl.glBindVertexArray(self.empty_vao);
        gl.glViewport(0, 0, @intCast(self.width), @intCast(self.height));
        gl.glDisable(gl.GL_DEPTH_TEST);
        gl.glUseProgram(prog);
        if (is_hdr) uploadHdr(s, prog, hdr);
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

            // Straight-alpha OVER has to read the frame it writes, so it samples a copy. `passes_tex`
            // has the same size and format, and Pass 5 repaints it afterwards.
            if (transparent) {
                gl.glActiveTexture(gl.GL_TEXTURE3);
                gl.glBindTexture(gl.GL_TEXTURE_2D, 0);
                gl.glBindFramebuffer(gl.GL_READ_FRAMEBUFFER, dst_fbo);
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
            gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, dst_fbo);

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
        return true;
    }

    const BloomLevel = struct { fbo: [2]gl.GLuint, tex: [2]gl.GLuint, w: u32, h: u32 };

    /// Bloom pyramid level `i`, at `1/4 >> i` of the scene size.
    fn bloomLevel(self: *const Pipeline, i: u32) BloomLevel {
        return switch (i) {
            0 => .{ .fbo = self.bloom_q_fbo, .tex = self.bloom_q_tex, .w = self.bloom_q_w, .h = self.bloom_q_h },
            1 => .{ .fbo = self.bloom_e_fbo, .tex = self.bloom_e_tex, .w = self.bloom_e_w, .h = self.bloom_e_h },
            else => .{
                .fbo = self.bloom_x_fbo[i - 2],
                .tex = self.bloom_x_tex[i - 2],
                .w = @max(@as(u32, 1), self.scene_width / (@as(u32, 4) << @intCast(i))),
                .h = @max(@as(u32, 1), self.scene_height / (@as(u32, 4) << @intCast(i))),
            },
        };
    }

    /// Makes sure the first `n` extra levels exist.
    fn ensureBloomExtra(self: *Pipeline, n: u32) bool {
        for (0..n) |x| {
            if (self.bloom_x_fbo[x][0] != 0) continue;
            const dims = self.bloomLevel(@intCast(x + 2));
            for (&self.bloom_x_fbo[x], &self.bloom_x_tex[x]) |*fbo, *tex| {
                tex.* = createRenderTex(dims.w, dims.h, gl_mod.GL_RGBA16F, gl.GL_RGBA, gl_mod.GL_HALF_FLOAT, gl.GL_LINEAR);
                gl.glGenFramebuffers(1, fbo);
                gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, fbo.*);
                gl.glFramebufferTexture2D(gl.GL_FRAMEBUFFER, gl.GL_COLOR_ATTACHMENT0, gl.GL_TEXTURE_2D, tex.*, 0);
                checkFbo("bloom_x") catch {
                    self.destroyBloomExtra();
                    return false;
                };
            }
        }
        return true;
    }

    /// One horizontal and one vertical 9-tap Gaussian, `step` texels apart. Reads on unit 0.
    fn blurBloom(self: *const Pipeline, i: u32, step: f32) void {
        const lv = self.bloomLevel(i);
        gl.glViewport(0, 0, @intCast(lv.w), @intCast(lv.h));
        gl.glUseProgram(self.bloom_blur_prog);
        setInt(self.bloom_blur_prog, "uSrcTex", 0);
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, lv.fbo[1]);
        gl.glBindTexture(gl.GL_TEXTURE_2D, lv.tex[0]);
        setVec2(self.bloom_blur_prog, "uDirection", .{ step / @as(f32, @floatFromInt(lv.w)), 0.0 });
        gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);

        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, lv.fbo[0]);
        gl.glBindTexture(gl.GL_TEXTURE_2D, lv.tex[1]);
        setVec2(self.bloom_blur_prog, "uDirection", .{ 0.0, step / @as(f32, @floatFromInt(lv.h)) });
        gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);
    }

    /// Averages level `i` down into level `i + 1`. Reads on unit 0.
    fn downsampleBloom(self: *const Pipeline, i: u32) void {
        const src = self.bloomLevel(i);
        const dst = self.bloomLevel(i + 1);
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, dst.fbo[0]);
        gl.glViewport(0, 0, @intCast(dst.w), @intCast(dst.h));
        gl.glUseProgram(self.bloom_down_prog);
        gl.glBindTexture(gl.GL_TEXTURE_2D, src.tex[0]);
        setInt(self.bloom_down_prog, "uSrcTex", 0);
        setVec2(self.bloom_down_prog, "uSrcTexelSize", .{ 1.0 / @as(f32, @floatFromInt(src.w)), 1.0 / @as(f32, @floatFromInt(src.h)) });
        gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);
    }

    /// Always SDR, whatever `film.hdr_transfer` says; see `renderSceneHdr`.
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
        return self.renderSceneTo(s, eval, media, mode, quality, transparent_override, stage_cam_opt, .sdr);
    }

    /// Sets the inputs of `shaders.HDR_GLSL`.
    fn uploadHdr(s: *const stage_mod.Stage, prog: gl.GLuint, hdr: stage_mod.HdrTransfer) void {
        setInt(prog, "uHdrTransfer", if (hdr == .hlg) 2 else 1);
        setFloat(prog, "uPaperWhiteNits", s.film.effectiveHdrPaperWhiteNits());
    }

    fn renderSceneTo(
        self: *Pipeline,
        s: *const stage_mod.Stage,
        eval: *const timeline_mod.EvaluatedFrame,
        media: *const video_source.SceneMediaSet,
        mode: RenderMode,
        quality: RenderQuality,
        transparent_override: bool,
        stage_cam_opt: ?gizmos_mod.StageCamera,
        hdr: stage_mod.HdrTransfer,
    ) RenderOutput {
        const has_lut = activeLut(s, media) != null;
        if (hdr != .sdr) {
            const slot = &self.comp_hdr_prog[@intFromBool(has_lut)];
            if (slot.* == 0) {
                slot.* = shaders.compileProgram(shaders.FULLSCREEN_VERT, shaders.COMPOSITE_FRAG_HDR[@intFromBool(has_lut)], "composite_hdr") catch return .{ .fbo = 0, .tex = 0 };
            }
            if (!self.ensureHdrTargets()) return .{ .fbo = 0, .tex = 0 };
        }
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
        // Link the v0.5 programs this frame needs before drawing anything. Without one the frame would
        // silently miss an effect the stage asks for, so there is no frame.
        if (!is_stage and !self.ensureV5Programs(s, is_multi_stage, is_transparent != 0, has_lut, hdr)) {
            return .{ .fbo = 0, .tex = 0 };
        }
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
        // `active_dof_tex`, `active_dof_cov_tex`, `active_bloom_tight`, and `active_bloom_wide` already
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

            const r_tight = std.math.clamp(s.film.bloom_radius, 0.5, 1.6);
            var level: u32 = 0;
            switch (s.film.effectiveBloomScaleMode()) {
                .texel => {
                    for ([_]f32{ 1.0, 1.25 }) |mult| self.blurBloom(0, r_tight * mult);
                    self.downsampleBloom(0);
                    for ([_]f32{ 1.1, 1.45 }) |mult| self.blurBloom(1, r_tight * mult);
                },
                .physical => {
                    const plan = BloomPlan.init(r_tight, h_f);
                    if (self.ensureBloomExtra(plan.level)) {
                        level = plan.level;
                        for (0..level) |l| self.downsampleBloom(@intCast(l));
                        for (0..plan.tight.passes) |_| self.blurBloom(level, plan.tight.step);
                        self.downsampleBloom(level);
                        for (0..plan.wide.passes) |_| self.blurBloom(level + 1, plan.wide.step);
                    } else {
                        self.downsampleBloom(0);
                    }
                },
            }
            self.active_bloom_tight = self.bloomLevel(level).tex[0];
            self.active_bloom_wide = self.bloomLevel(level + 1).tex[0];

            self.last_pass13_hash = current_pass13_hash;
        }

        // -------------------------------------------------------------------
        // PASS 4: Filmic Composite & Grade
        // -------------------------------------------------------------------
        gl.glBindVertexArray(self.empty_vao);
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, if (hdr == .sdr) self.final_fbo else self.final_hdr_fbo);
        gl.glViewport(0, 0, @intCast(self.width), @intCast(self.height));
        // HDR has no shoulder, so only SDR frames pick a hue-preserving program.
        var special_prog: gl.GLuint = 0;
        if (hdr != .sdr) {
            special_prog = self.comp_hdr_prog[@intFromBool(has_lut)];
        } else if (s.film.effectiveShoulderMode() == .hue_preserving) {
            special_prog = self.comp_hue_prog[@intFromBool(has_lut)];
        }
        const lut: ?*const lut_mod.LutTexture = blk_lut: {
            const l = activeLut(s, media) orelse break :blk_lut null;
            if (special_prog != 0) break :blk_lut l;
            if (self.comp_lut_prog == 0) {
                self.comp_lut_prog = shaders.compileProgram(shaders.FULLSCREEN_VERT, shaders.COMPOSITE_FRAG_LUT, "composite_lut") catch 0;
            }
            break :blk_lut if (self.comp_lut_prog != 0) l else null;
        };
        const comp_prog = if (special_prog != 0) special_prog else if (lut != null) self.comp_lut_prog else self.comp_prog;
        gl.glUseProgram(comp_prog);
        if (hdr != .sdr) uploadHdr(s, comp_prog, hdr);
        if (lut) |l| {
            l.bind(LUT_UNIT);
            setInt(comp_prog, "uLutTex", LUT_UNIT);
            setFloat(comp_prog, "uLutSize", @floatFromInt(l.size));
            setFloat(comp_prog, "uLutStrength", s.film.effectiveLutStrength());
            setVec3(comp_prog, "uLutMin", l.domain_min);
            setVec3(comp_prog, "uLutMax", l.domain_max);
        }

        gl.glActiveTexture(gl.GL_TEXTURE0);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.active_dof_tex);
        setInt(comp_prog, "uDofTex", 0);
        gl.glActiveTexture(gl.GL_TEXTURE1);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.active_dof_cov_tex);
        setInt(comp_prog, "uDofCovTex", 1);
        gl.glActiveTexture(gl.GL_TEXTURE2);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.active_bloom_tight);
        setInt(comp_prog, "uBloomTightTex", 2);
        gl.glActiveTexture(gl.GL_TEXTURE3);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.active_bloom_wide);
        setInt(comp_prog, "uBloomWideTex", 3);

        const has_grain = s.film.grain_amount > 0.0001;
        setFloat(comp_prog, "uBloomIntensity", eval.bloom_intensity);
        setFloat(comp_prog, "uExposureEv", eval.exposure_ev);
        setFloat(comp_prog, "uHighlightShoulder", s.film.highlight_shoulder);
        setFloat(comp_prog, "uVignette", s.film.vignette);
        setFloat(comp_prog, "uGrainAmount", s.film.grain_amount);
        setFloat(comp_prog, "uGrainSize", s.film.grain_size * coc_scale);
        setFloat(comp_prog, "uChromaticAberration", eval.chromatic_aberration);
        // Key film grain by `eval.frame_index` when grain is active; when grain is disabled,
        // keep spatial +/-0.5 LSB anti-banding dither static (`0`) so held frames are bit-identical.
        setUint(comp_prog, "uFrameIndex", if (has_grain) @truncate(eval.frame_index) else 0);
        setUint(comp_prog, "uSeed", s.meta.seed);
        // HDR frames are always opaque: no HDR delivery format carries alpha.
        const transparent_out = hdr == .sdr and is_transparent != 0;
        setInt(comp_prog, "uTransparentBg", @intFromBool(transparent_out));
        setFloat(comp_prog, "uAspect", aspect);
        setVec2(comp_prog, "uCropScale", crop_scale);
        setVec2(comp_prog, "uCropOffset", crop_offset);
        gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);
        if (lut != null) lut_mod.LutTexture.unbind(LUT_UNIT);

        const plates_ok = self.drawScreenPlates(s, media, eval.time_sec, transparent_out, hdr);

        if (mode == .film) {
            gl.glBindVertexArray(0);
            if (hdr != .sdr and !plates_ok) return .{ .fbo = 0, .tex = 0 };
            return .{
                .fbo = if (hdr == .sdr) self.final_fbo else self.final_hdr_fbo,
                .tex = if (hdr == .sdr) self.final_tex else self.final_hdr_tex,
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
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.active_bloom_tight);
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

    /// Reads a render target (float HDR or SDR RGBA8) as tightly packed 16-bit RGB, top row first and
    /// little-endian: FFmpeg's `-f rawvideo -pix_fmt rgb48le`. `[0, 1]` maps to `[0, 65535]`.
    /// `out_rgb16` holds `width * height * 3` samples. Blocks until the GPU is done.
    pub fn readbackRgb16(self: *const Pipeline, fbo: gl.GLuint, out_rgb16: []u16) void {
        const w: usize = self.width;
        const h: usize = self.height;
        std.debug.assert(out_rgb16.len == w * h * 3);

        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, fbo);
        gl.glBindBuffer(gl.GL_PIXEL_PACK_BUFFER, 0);
        gl.glPixelStorei(gl.GL_PACK_ALIGNMENT, 1);

        // GLES 3.0 rejects GL_FLOAT readback on RGBA8 targets with GL_INVALID_OPERATION.
        if (!self.final_hdr and (fbo == self.final_fbo or fbo == self.passes_fbo)) {
            var chunk_u8: [256 * 4]u8 = undefined;
            var y0: usize = 0;
            while (y0 < h) : (y0 += 1) {
                var x0: usize = 0;
                while (x0 < w) : (x0 += 256) {
                    const n: usize = @min(@as(usize, 256), w - x0);
                    gl.glReadPixels(@intCast(x0), @intCast(y0), @intCast(n), 1, gl.GL_RGBA, gl.GL_UNSIGNED_BYTE, &chunk_u8);
                    const dst = out_rgb16[((h - 1 - y0) * w + x0) * 3 ..][0 .. n * 3];
                    for (0..n) |x| {
                        for (0..3) |c| {
                            dst[x * 3 + c] = std.mem.nativeToLittle(u16, @as(u16, chunk_u8[x * 4 + c]) * 257);
                        }
                    }
                }
            }
            return;
        }

        // The whole frame at once, or part of a row at a time without the buffer.
        var chunk: [256 * 4]f32 = undefined;
        const whole = self.hdr_readback_buf.len >= w * h * 4;
        const buf: []f32 = if (whole) self.hdr_readback_buf else &chunk;
        const cols = if (whole) w else 256;
        const rows = if (whole) h else 1;

        var y0: usize = 0;
        while (y0 < h) : (y0 += rows) {
            var x0: usize = 0;
            while (x0 < w) : (x0 += cols) {
                const n = @min(cols, w - x0);
                // RGBA + FLOAT is the one pair both GLES 3.0 and desktop GL accept for float targets.
                gl.glReadPixels(@intCast(x0), @intCast(y0), @intCast(n), @intCast(rows), gl.GL_RGBA, gl.GL_FLOAT, buf.ptr);
                for (0..rows) |r| {
                    const src = buf[r * n * 4 ..][0 .. n * 4];
                    const dst = out_rgb16[((h - 1 - (y0 + r)) * w + x0) * 3 ..][0 .. n * 3];
                    for (0..n) |x| {
                        const px: @Vector(4, f32) = src[x * 4 ..][0..4].*;
                        // `@max` and `@min` drop NaN, so a bad pixel can't trap the conversion.
                        const unit = @min(@max(px, @as(@Vector(4, f32), @splat(0.0))), @as(@Vector(4, f32), @splat(1.0)));
                        const q: [4]u16 = @as(@Vector(4, u16), @intFromFloat(unit * @as(@Vector(4, f32), @splat(65535.0)) + @as(@Vector(4, f32), @splat(0.5))));
                        for (0..3) |c| dst[x * 3 + c] = std.mem.nativeToLittle(u16, q[c]);
                    }
                }
            }
        }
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

/// Digest of `film.bloom_scale_mode`, `thickness_mm` and `glass_depth_mm`, needed wherever
/// `stageLightingDigest` is. The film LUT is not in it: what counts there is the file's content.
pub fn stageOpticsDigest(s: *const stage_mod.Stage) [32]u8 {
    var h = OpticalHasher.init();
    h.putU32(@backingInt(s.film.effectiveBloomScaleMode()));
    if (s.objects) |objs| {
        for (objs) |*obj| {
            h.putF32(obj.effectiveThicknessMm(s.stage, s.surface));
            h.putF32(obj.effectiveGlassDepthMm(s.stage, s.surface));
        }
    } else {
        h.putF32(s.stage.effectiveThicknessMm(s.surface));
        h.putF32(s.stage.effectiveGlassDepthMm(s.surface));
    }
    return h.final();
}

/// The v0.5 lens settings that shape Passes 1-3.
fn hashLensV5(h: *OpticalHasher, s: *const stage_mod.Stage) void {
    const lens = &s.lens;
    h.putVec2(lens.effectiveTiltDeg());
    h.putF32(lens.effectiveTiltAlignObject());
    h.putF32(lens.effectiveBokehAnamorphic());
    h.putU32(lens.effectiveIrisBlades());
    h.putF32(lens.effectiveIrisRotationDeg());
    h.putF32(lens.effectiveCatsEye());
}

/// Digest of every v0.5 setting that changes pixels and isn't a field of `EvaluatedFrame`: lens tilt
/// and bokeh, highlight shoulder, HDR output, and which panel a tilted focus plane follows. For caches
/// of whole segments, which also hash each evaluated frame and `stageLightingDigest`. Too slow to run
/// per frame; `computeSceneOpticalHashes` hashes the resolved values instead. A delivery that
/// overrides the stage's HDR transfer has to add its own choice to the key.
pub fn stageV5OpticsDigest(s: *const stage_mod.Stage) [32]u8 {
    var h = OpticalHasher.init();
    hashLensV5(&h, s);
    h.putU32(@backingInt(s.film.effectiveShoulderMode()));
    h.putU32(@backingInt(s.film.effectiveHdrTransfer()));
    h.putF32(s.film.effectiveHdrPaperWhiteNits());
    // Already in the evaluated camera and focus distance, but cheap and harmless to repeat.
    h.putU32(@backingInt(s.lens.effectiveFocusInterp()));
    h.putF32(s.lens.effectiveHandheldAmount());
    h.putF32(s.lens.effectiveHandheldFreqHz());
    putOptional(&h, s.lens.focus_window);

    const aims = s.lens.effectiveTiltAlignObject() > 0.0;
    h.putBool(aims);
    if (!aims) return h.final();

    for (s.keyframes, 0..) |*kf, i| {
        const ov = s.effectiveOverrides(kf);
        h.putF64(kf.t_sec);
        h.putU64(kf.easing.len);
        h.putBytes(kf.easing);
        putOptional(&h, kf.bezier);
        putOptional(&h, ov.focus_window);
        const target = FocusTarget.ofKeyframe(s, i);
        h.putU64(target.obj orelse std.math.maxInt(u64));
        putOptional(&h, target.uv);
    }
    return h.final();
}

fn putOptional(h: *OpticalHasher, v: anytype) void {
    h.putBool(v != null);
    if (v) |xs| for (xs) |x| h.putF32(x);
}

/// Resolved v0.5 lens character. `active` is false for every older stage and for settings that spell
/// out the defaults, which keep the plain DoF programs.
const BokehOptics = struct {
    active: bool,
    /// The focus plane isn't parallel to the sensor.
    tilted: bool,
    /// Widens (`> 1`) or heightens (`< 1`) the blur disc; the other axis keeps its size.
    stretch: [2]f32,
    /// 0 for a round aperture.
    blades: u32,
    iris_rot_rad: f32,
    cats_eye: f32,

    fn of(s: *const stage_mod.Stage) BokehOptics {
        const tilt = s.lens.effectiveTiltDeg();
        const squeeze = std.math.clamp(s.lens.effectiveBokehAnamorphic(), 0.5, 2.0);
        const blades = s.lens.effectiveIrisBlades();
        var o = BokehOptics{
            .active = false,
            .tilted = tilt[0] != 0.0 or tilt[1] != 0.0 or s.lens.effectiveTiltAlignObject() > 0.0,
            .stretch = .{ @max(1.0, squeeze), @max(1.0, 1.0 / squeeze) },
            .blades = if (blades >= 5) blades else 0,
            .iris_rot_rad = s.lens.effectiveIrisRotationDeg() * (std.math.pi / 180.0),
            .cats_eye = std.math.clamp(s.lens.effectiveCatsEye(), 0.0, 1.0),
        };
        o.active = o.tilted or squeeze != 1.0 or o.blades != 0 or o.cats_eye > 0.0;
        return o;
    }

    /// Distance from the centre to the middle of a blade, where a polygon covers as much area as the
    /// round aperture of radius 1. Blur strength then doesn't change with the blade count.
    fn irisScale(self: BokehOptics) f32 {
        if (self.blades == 0) return 1.0;
        const n: f32 = @floatFromInt(self.blades);
        return @sqrt(std.math.pi / (n * @tan(std.math.pi / n)));
    }

    /// Farthest point of the aperture's outline, in units of a round aperture's radius.
    fn reach(self: BokehOptics) f32 {
        const corner = if (self.blades == 0) 1.0 else self.irisScale() / @cos(std.math.pi / @as(f32, @floatFromInt(self.blades)));
        return corner * @max(self.stretch[0], self.stretch[1]);
    }
};

/// Inputs of `shaders.DOF_OPTICS_GLSL`.
const OpticsUniforms = struct {
    focus_plane: [4]f32,
    tan_half: [2]f32,
    lens: [4]f32,

    fn upload(self: *const OpticsUniforms, prog: gl.GLuint) void {
        setVec4(prog, "uFocusPlane", self.focus_plane);
        setVec2(prog, "uTanHalf", self.tan_half);
        setVec4(prog, "uOpticsLens", self.lens);
    }
};

/// The panel and point that focus rests on at a keyframe. Carries overrides forward like
/// `timeline.resolveKeyframeFocus`, which decides the focus distance; keep the two in step.
const FocusTarget = struct {
    /// Null = the legacy plane at the origin.
    obj: ?usize,
    /// Null = an explicit distance, measured on the optical axis.
    uv: ?[2]f32,

    fn ofKeyframe(s: *const stage_mod.Stage, idx: usize) FocusTarget {
        var cur = FocusTarget{ .obj = timeline_mod.primaryFocusObject(s), .uv = s.lens.focus_point_uv };
        if (s.lens.focus_object) |id| {
            cur.setObject(s, id);
            if (s.findObjectIndex(id) != null and s.lens.focus_point_uv != null) cur.uv = s.lens.focus_point_uv;
        }
        for (s.keyframes[0..@min(idx + 1, s.keyframes.len)]) |*kf| {
            const ov = kf.overrides orelse continue;
            if (ov.focus_object) |id| cur.setObject(s, id);
            if (ov.focus_distance_m != null) cur.uv = null else if (ov.focus_point_uv) |uv| cur.uv = uv;
        }
        return cur;
    }

    fn setObject(self: *FocusTarget, s: *const stage_mod.Stage, id: []const u8) void {
        const idx = s.findObjectIndex(id) orelse return;
        if (self.obj != idx or self.uv == null) self.uv = .{ 0.5, 0.5 };
        self.obj = idx;
    }
};

/// What focus rests on at one moment: `mix` of the way from one target to the other.
const FocusAim = struct {
    from: FocusTarget,
    to: FocusTarget,
    mix: f32,

    fn at(s: *const stage_mod.Stage, time_sec: f64) FocusAim {
        const kfs = s.keyframes;
        var i: usize = 0;
        for (kfs, 0..) |*kf, k| {
            if (kf.t_sec <= time_sec) i = k else break;
        }
        const from = FocusTarget.ofKeyframe(s, i);
        const rest = FocusAim{ .from = from, .to = from, .mix = 0.0 };
        if (i + 1 >= kfs.len or time_sec < kfs[i].t_sec) return rest;
        const next = &kfs[i + 1];
        const span = next.t_sec - kfs[i].t_sec;
        const easing = stage_mod.EasingKind.fromString(next.easing) catch .ease_in_out;
        const to = FocusTarget.ofKeyframe(s, i + 1);
        if (span <= 1e-9 or easing == .hold or std.meta.eql(from, to)) return rest;
        const mix = timeline_mod.focusWeight(s, next, (time_sec - kfs[i].t_sec) / span);
        // A pull along one panel moves the point; anything else blends the two view rays, which also
        // matches what a dioptre pull does to the distance.
        if (from.obj == to.obj and s.lens.effectiveFocusInterp() == .meters) {
            if (from.uv) |a| if (to.uv) |b| {
                const point = FocusTarget{ .obj = from.obj, .uv = .{ a[0] + (b[0] - a[0]) * mix, a[1] + (b[1] - a[1]) * mix } };
                return .{ .from = point, .to = point, .mix = 0.0 };
            };
        }
        return .{ .from = from, .to = to, .mix = mix };
    }
};

/// Least `z` of the focus plane's normal: about 75 degrees of tilt.
const MIN_FOCUS_NORMAL_Z: f64 = 0.25;

fn unitFacingCamera(v: [3]f64) [3]f64 {
    const len = @sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
    if (!(len > 1e-9)) return .{ 0.0, 0.0, 1.0 };
    const k = (if (v[2] < 0.0) @as(f64, -1.0) else 1.0) / len;
    return .{ v[0] * k, v[1] * k, v[2] * k };
}

/// Limits how far a normal leans away from the optical axis.
fn limitFocusTilt(v: [3]f64) [3]f64 {
    const len = @sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
    if (v[2] >= MIN_FOCUS_NORMAL_Z * len) return .{ v[0] / len, v[1] / len, v[2] / len };
    const side = @sqrt(v[0] * v[0] + v[1] * v[1]);
    if (!(side > 1e-9)) return .{ 0.0, 0.0, 1.0 };
    const k = @sqrt(1.0 - MIN_FOCUS_NORMAL_Z * MIN_FOCUS_NORMAL_Z) / side;
    return .{ v[0] * k, v[1] * k, MIN_FOCUS_NORMAL_Z };
}

/// The plane of sharp focus in camera space as `{ n.x, n.y, n.z, d }` with `dot(n, P) = -d`. Untilted
/// that is `{ 0, 0, 1, focus_distance_m }`.
///
/// `tilt_align_object` turns it towards the focused panel about the focus point, so at 1 a panel in
/// focus is sharp from edge to edge wherever on it the focus point sits. `tilt_deg` then turns it
/// about the optical axis: positive pitch brings the plane closer at the top of the frame, positive
/// yaw pushes it away at the right.
fn resolveFocusPlane(
    s: *const stage_mod.Stage,
    eval: *const timeline_mod.EvaluatedFrame,
    media: *const video_source.SceneMediaSet,
    view: *const cam_mod.Mat4,
) [4]f32 {
    var n = [3]f64{ 0.0, 0.0, 1.0 };
    // Where the plane crosses the optical axis.
    var axis_m: f64 = eval.focus_distance_m;

    const aligned: f64 = std.math.clamp(s.lens.effectiveTiltAlignObject(), 0.0, 1.0);
    if (aligned > 0.0) {
        const aim = FocusAim.at(s, eval.time_sec);
        var normals: [2][3]f64 = undefined;
        var rays: [2][2]f64 = undefined;
        for ([_]FocusTarget{ aim.from, aim.to }, &normals, &rays) |target, *normal, *ray| {
            var size = [2]f32{ s.stage.plane_width_m, s.stage.plane_width_m / @max(0.1, media.planeAspect()) };
            var mv = view.*;
            if (target.obj) |oi| {
                const oe = timeline_mod.evaluateObject(&s.objects.?[oi], eval.time_sec);
                size = SceneFx.objectSize(s, &s.objects.?[oi], &oe, &media.objects[oi]);
                mv = cam_mod.mulMat4F64ToF32(view.*, oe.model);
            }
            normal.* = unitFacingCamera(.{ mv[8], mv[9], mv[10] });
            ray.* = .{ 0.0, 0.0 };
            const p = cam_mod.transformPoint(mv, cam_mod.planePointFromUv(target.uv orelse continue, size[0], size[1]));
            if (p[2] < -NEAR_PLANE_M) ray.* = .{ -@as(f64, p[0]) / p[2], -@as(f64, p[1]) / p[2] };
        }
        const mix: f64 = aim.mix;
        var leaning = n;
        for (&leaning, normals[0], normals[1]) |*c, a, b| c.* += (a + (b - a) * mix - c.*) * aligned;
        n = limitFocusTilt(leaning);
        const rx = rays[0][0] + (rays[1][0] - rays[0][0]) * mix;
        const ry = rays[0][1] + (rays[1][1] - rays[0][1]) * mix;
        axis_m = @max(0.05, axis_m * (n[2] - n[0] * rx - n[1] * ry) / n[2]);
    }

    const tilt = s.lens.effectiveTiltDeg();
    if (tilt[0] != 0.0 or tilt[1] != 0.0) {
        const pitch = @as(f64, tilt[0]) * (std.math.pi / 180.0);
        const yaw = @as(f64, tilt[1]) * (std.math.pi / 180.0);
        // Through constants: assigning `n` from its own elements would read ones already overwritten.
        const y = n[1] * @cos(pitch) - n[2] * @sin(pitch);
        const z = n[1] * @sin(pitch) + n[2] * @cos(pitch);
        const turned = [3]f64{ n[0] * @cos(yaw) + z * @sin(yaw), y, z * @cos(yaw) - n[0] * @sin(yaw) };
        n = limitFocusTilt(turned);
    }
    return .{ @floatCast(n[0]), @floatCast(n[1]), @floatCast(n[2]), @floatCast(n[2] * axis_m) };
}

/// View depth that is sharp at the centre of the frame. `focus_distance_m`, unless `tilt_align_object`
/// turned the focus plane about a focus point away from the centre.
pub fn resolveFocusPlaneDistanceAtCenter(
    s: *const stage_mod.Stage,
    eval: *const timeline_mod.EvaluatedFrame,
    media: *const video_source.SceneMediaSet,
) f32 {
    if (!BokehOptics.of(s).tilted) return eval.focus_distance_m;
    const view = cam_mod.lookAtWithRoll(eval.camera_pos, eval.camera_target, eval.roll_deg);
    const plane = resolveFocusPlane(s, eval, media, &view);
    return plane[3] / plane[2];
}

/// Which slab features any 3D panel of the stage uses. Independent of visibility, so a film never
/// switches shaders midway.
const SlabUse = struct {
    thick: bool = false,
    glass: bool = false,

    fn of(s: *const stage_mod.Stage) SlabUse {
        var use = SlabUse{};
        if (s.objects) |objs| {
            for (objs) |*obj| {
                if (obj.effectiveThicknessMm(s.stage, s.surface) > 0.0) use.thick = true;
                if (obj.effectiveGlassDepthMm(s.stage, s.surface) > 0.0) use.glass = true;
            }
        } else {
            use.thick = s.stage.effectiveThicknessMm(s.surface) > 0.0;
            use.glass = s.stage.effectiveGlassDepthMm(s.surface) > 0.0;
        }
        return use;
    }
};

/// The film LUT when it changes the picture, else null.
fn activeLut(s: *const stage_mod.Stage, media: *const video_source.SceneMediaSet) ?*const lut_mod.LutTexture {
    if (s.film.effectiveLutStrength() == 0.0) return null;
    return if (media.lut) |*l| l else null;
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
            .spread = eval.light_pool_spread,
            .roll_deg = pool_roll,
            .color = eval.light_pool_color,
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
