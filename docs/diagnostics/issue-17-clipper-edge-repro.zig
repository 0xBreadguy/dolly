// Minimal standalone reproducer for residual edge cases in Dolly's issue #17
// production frustum clipper (src/renderer/pipeline.zig at HEAD 312e985).
//
// Zero external dependencies. Run with:
//   zig run -OReleaseFast docs/diagnostics/issue-17-clipper-edge-repro.zig
//
// Demonstrates:
//   1. Real 16:9 NDC insets at 8K/4K/1080p under the 16-ULP clipRowF32ErrorBound slack.
//   2. Post-cast 64-step lockstep nextAfter(x, cx32)/nextAfter(y, cy32) pushing glSafe
//      vertices outside the GL clip volume (and emitting despite !insideAll(&safety, x, y)),
//      plus negative-area triangles slipping past `if (area == 0.0) continue;`.
//   3. Verification that tightening slack to 4 ULPs, replacing lockstep nextAfter with
//      ray bisection toward (cx, cy) + fail-closed, and rejecting `area <= 0.0` closes
//      all three edge cases.
const std = @import("std");

const Vec3 = [3]f32;
const Mat4 = [16]f32;
const SENSOR_HEIGHT_MM: f32 = 24.0;
const NEAR_PLANE_M: f32 = 0.02;
const FAR_PLANE_M: f32 = 100.0;
const NEAR_CLIP_DEPTH_M: f32 = NEAR_PLANE_M + 1e-4;
const FRUSTUM_GUARD_REL: f64 = 5e-5;
const FAR_CLIP_DEPTH_M: f64 = FAR_PLANE_M - 0.5;
const MAX_CLIPPED_PLANE_POLY: usize = 16;

const BASE_PLANE_QUAD = blk: {
    const m: f32 = 0.015;
    const lo: f32 = -0.5 - m;
    const hi: f32 = 0.5 + m;
    break :blk [4][2]f32{ .{ lo, lo }, .{ hi, lo }, .{ hi, hi }, .{ lo, hi } };
};

fn sub(a: Vec3, b: Vec3) Vec3 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}
fn add(a: Vec3, b: Vec3) Vec3 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}
fn scale(v: Vec3, s: f32) Vec3 {
    return .{ v[0] * s, v[1] * s, v[2] * s };
}
fn dot(a: Vec3, b: Vec3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}
fn cross(a: Vec3, b: Vec3) Vec3 {
    return .{
        a[1] * b[2] - a[2] * b[1],
        a[2] * b[0] - a[0] * b[2],
        a[0] * b[1] - a[1] * b[0],
    };
}
fn normalize(v: Vec3) Vec3 {
    const l = @sqrt(dot(v, v));
    return if (l < 1e-7) .{ 0, 0, 1 } else scale(v, 1.0 / l);
}
fn verticalFovRad(focal_length_mm: f32) f32 {
    return 2.0 * std.math.atan(SENSOR_HEIGHT_MM / (2.0 * @max(8.0, focal_length_mm)));
}
fn perspective(fov_y_rad: f32, aspect: f32, near: f32, far: f32) Mat4 {
    const f = 1.0 / @tan(fov_y_rad * 0.5);
    const nf = 1.0 / (near - far);
    return .{
        f / aspect, 0, 0,                     0,
        0,          f, 0,                     0,
        0,          0, (far + near) * nf,     -1,
        0,          0, 2.0 * far * near * nf, 0,
    };
}
fn lookAtWithRoll(eye: Vec3, target: Vec3, roll_deg: f32) Mat4 {
    const fwd = normalize(sub(target, eye));
    var world_up = Vec3{ 0, 1, 0 };
    if (@abs(dot(fwd, world_up)) > 0.995) world_up = .{ 0, 0, -1 };
    var right = normalize(cross(fwd, world_up));
    var up = cross(right, fwd);
    if (@abs(roll_deg) > 1e-5) {
        const rad = roll_deg * (std.math.pi / 180.0);
        const c = @cos(rad);
        const s = @sin(rad);
        const rot_r = add(scale(right, c), scale(up, s));
        const rot_u = add(scale(right, -s), scale(up, c));
        right = rot_r;
        up = rot_u;
    }
    return .{
        right[0],         up[0],         -fwd[0],       0,
        right[1],         up[1],         -fwd[1],       0,
        right[2],         up[2],         -fwd[2],       0,
        -dot(right, eye), -dot(up, eye), dot(fwd, eye), 1,
    };
}

const ClipPlane = struct {
    a: f64,
    b: f64,
    c: f64,
    fn at(self: ClipPlane, x: f64, y: f64) f64 {
        return self.a * x + self.b * y + self.c;
    }
};

fn clipRowF32ErrorBound(r: usize, plane_w: f32, plane_h: f32, view: *const Mat4, proj: *const Mat4, ulps: f64) f64 {
    const reach: f64 = 0.5 + 0.015;
    var sum: f64 = 0;
    for (0..4) |k| {
        const eye_mag = @abs(@as(f64, view[k])) * @abs(@as(f64, plane_w)) * reach +
            @abs(@as(f64, view[4 + k])) * @abs(@as(f64, plane_h)) * reach +
            @abs(@as(f64, view[12 + k]));
        sum += @abs(@as(f64, proj[k * 4 + r])) * eye_mag;
    }
    return sum * (ulps / 16777216.0);
}

fn clipRow(r: usize, plane_w: f32, plane_h: f32, view: *const Mat4, proj: *const Mat4) ClipPlane {
    var out: ClipPlane = .{ .a = 0, .b = 0, .c = 0 };
    for (0..4) |k| {
        const p: f64 = proj[k * 4 + r];
        out.a += p * @as(f64, view[k]) * @as(f64, plane_w);
        out.b += p * @as(f64, view[4 + k]) * @as(f64, plane_h);
        out.c += p * @as(f64, view[12 + k]);
    }
    return out;
}

fn frustumClipPlanes(plane_w: f32, plane_h: f32, view: *const Mat4, proj: *const Mat4, near_m: f64, far_m: f64, xy_eps: f64, ulps: f64) [6]ClipPlane {
    const depth: ClipPlane = .{
        .a = -@as(f64, view[2]) * @as(f64, plane_w),
        .b = -@as(f64, view[6]) * @as(f64, plane_h),
        .c = -@as(f64, view[14]),
    };
    const w = clipRow(3, plane_w, plane_h, view, proj);
    const w_err = clipRowF32ErrorBound(3, plane_w, plane_h, view, proj, ulps);
    const k = 1.0 - xy_eps;
    var planes: [6]ClipPlane = undefined;
    planes[0] = .{ .a = depth.a, .b = depth.b, .c = depth.c - near_m };
    planes[1] = .{ .a = -depth.a, .b = -depth.b, .c = far_m - depth.c };
    for ([_]usize{ 0, 1 }, 0..) |row_i, i| {
        const row = clipRow(row_i, plane_w, plane_h, view, proj);
        const slack = w_err + clipRowF32ErrorBound(row_i, plane_w, plane_h, view, proj, ulps);
        planes[2 + 2 * i] = .{ .a = k * w.a + row.a, .b = k * w.b + row.b, .c = k * w.c + row.c - slack };
        planes[3 + 2 * i] = .{ .a = k * w.a - row.a, .b = k * w.b - row.b, .c = k * w.c - row.c - slack };
    }
    return planes;
}

fn insideAll(planes: *const [6]ClipPlane, x: f64, y: f64) bool {
    for (planes) |pl| if (!(pl.at(x, y) >= 0.0)) return false;
    return true;
}

fn windowVertClipF32(x: f32, y: f32, pw: f32, ph: f32, view: *const Mat4, proj: *const Mat4, fused: bool) [4]f32 {
    const world = [4]f32{ x * pw, y * ph, 0.0, 1.0 };
    var eye_v: [4]f32 = @splat(0);
    for (0..4) |r| for (0..4) |c_i| {
        eye_v[r] = if (fused) @mulAdd(f32, view[c_i * 4 + r], world[c_i], eye_v[r]) else eye_v[r] + view[c_i * 4 + r] * world[c_i];
    };
    var clip: [4]f32 = @splat(0);
    for (0..4) |r| for (0..4) |c_i| {
        clip[r] = if (fused) @mulAdd(f32, proj[c_i * 4 + r], eye_v[c_i], clip[r]) else clip[r] + proj[c_i * 4 + r] * eye_v[c_i];
    };
    return clip;
}

fn glSafe(x: f32, y: f32, pw: f32, ph: f32, view: *const Mat4, proj: *const Mat4) bool {
    for ([_]bool{ false, true }) |fused| {
        const c = windowVertClipF32(x, y, pw, ph, view, proj, fused);
        if (!(c[3] > 0) or !(@abs(c[0]) < c[3]) or !(@abs(c[1]) < c[3]) or !(c[2] > -c[3] and c[2] < c[3])) return false;
    }
    return true;
}

const RunResult = struct {
    tri_count: usize = 0,
    max_ndc_x: f64 = 0,
    max_ndc_y: f64 = 0,
    worsened_by_lockstep: bool = false,
    fail_safety_emitted: bool = false,
    gl_spill: bool = false,
    neg_area: bool = false,
};

fn runClipper(pw: f32, ph: f32, view: *const Mat4, proj: *const Mat4, ulps: f64, use_bisect_fix: bool) RunResult {
    var res: RunResult = .{};
    const planes = frustumClipPlanes(pw, ph, view, proj, NEAR_CLIP_DEPTH_M, FAR_CLIP_DEPTH_M, FRUSTUM_GUARD_REL, ulps);
    var poly: [MAX_CLIPPED_PLANE_POLY][2]f64 = undefined;
    var next: [MAX_CLIPPED_PLANE_POLY][2]f64 = undefined;
    for (BASE_PLANE_QUAD, 0..) |v, i| poly[i] = .{ v[0], v[1] };
    var poly_len: usize = 4;
    for (planes) |pl| {
        var nl: usize = 0;
        for (0..poly_len) |i| {
            const c = poly[i];
            const n = poly[(i + 1) % poly_len];
            const dc = pl.at(c[0], c[1]);
            const dn = pl.at(n[0], n[1]);
            if (dc >= 0.0) {
                if (nl == 16) return res;
                next[nl] = c;
                nl += 1;
            }
            if ((dc >= 0.0) != (dn >= 0.0) and dc != 0.0 and dn != 0.0) {
                if (nl == 16) return res;
                const t = std.math.clamp(dc / (dc - dn), 0.0, 1.0);
                next[nl] = .{ c[0] + (n[0] - c[0]) * t, c[1] + (n[1] - c[1]) * t };
                nl += 1;
            }
        }
        if (nl < 3) return res;
        @memcpy(poly[0..nl], next[0..nl]);
        poly_len = nl;
    }

    const safety = frustumClipPlanes(
        pw,
        ph,
        view,
        proj,
        NEAR_PLANE_M + 0.5 * (@as(f64, NEAR_CLIP_DEPTH_M) - NEAR_PLANE_M),
        FAR_PLANE_M - 0.5 * (FAR_PLANE_M - FAR_CLIP_DEPTH_M),
        0.5 * FRUSTUM_GUARD_REL,
        ulps,
    );
    var cx: f64 = 0;
    var cy: f64 = 0;
    for (poly[0..poly_len]) |p| {
        cx += p[0];
        cy += p[1];
    }
    cx /= @floatFromInt(poly_len);
    cy /= @floatFromInt(poly_len);
    const cx32: f32 = @floatCast(cx);
    const cy32: f32 = @floatCast(cy);

    if (use_bisect_fix and !insideAll(&safety, cx32, cy32)) return res;

    var emit: [MAX_CLIPPED_PLANE_POLY][2]f32 = undefined;
    var elen: usize = 0;
    for (poly[0..poly_len]) |p| {
        const x0: f32 = @floatCast(p[0]);
        const y0: f32 = @floatCast(p[1]);
        var x: f32 = x0;
        var y: f32 = y0;
        if (!use_bisect_fix) {
            const safe_before = glSafe(x0, y0, pw, ph, view, proj);
            var steps: usize = 0;
            while (steps < 64 and !insideAll(&safety, x, y)) : (steps += 1) {
                x = std.math.nextAfter(f32, x, cx32);
                y = std.math.nextAfter(f32, y, cy32);
            }
            if (safe_before and !glSafe(x, y, pw, ph, view, proj)) res.worsened_by_lockstep = true;
        } else if (!insideAll(&safety, x, y)) {
            var lo: f64 = 0.0;
            var hi: f64 = 1.0;
            for (0..32) |_| {
                const mid = 0.5 * (lo + hi);
                const mx: f32 = @floatCast(p[0] + (cx - p[0]) * mid);
                const my: f32 = @floatCast(p[1] + (cy - p[1]) * mid);
                if (insideAll(&safety, mx, my)) hi = mid else lo = mid;
            }
            x = @floatCast(p[0] + (cx - p[0]) * hi);
            y = @floatCast(p[1] + (cy - p[1]) * hi);
            if (!insideAll(&safety, x, y)) {
                x = cx32;
                y = cy32;
            }
            if (!insideAll(&safety, x, y)) return res;
        }
        if (elen > 0 and emit[elen - 1][0] == x and emit[elen - 1][1] == y) continue;
        emit[elen] = .{ x, y };
        elen += 1;
    }
    while (elen > 0 and emit[elen - 1][0] == emit[0][0] and emit[elen - 1][1] == emit[0][1]) elen -= 1;
    if (elen < 3) return res;

    var i: usize = 1;
    while (i + 1 < elen) : (i += 1) {
        const a = emit[0];
        const b = emit[i];
        const c = emit[i + 1];
        const area = (@as(f64, b[0]) - a[0]) * (@as(f64, c[1]) - a[1]) - (@as(f64, b[1]) - a[1]) * (@as(f64, c[0]) - a[0]);
        if (use_bisect_fix) {
            if (area <= 0.0) continue;
        } else {
            if (area == 0.0) continue;
        }
        if (area < 0.0) res.neg_area = true;
        res.tri_count += 1;
        for ([_][2]f32{ a, b, c }) |v| {
            if (!insideAll(&safety, v[0], v[1])) res.fail_safety_emitted = true;
            if (!glSafe(v[0], v[1], pw, ph, view, proj)) res.gl_spill = true;
            const c32 = windowVertClipF32(v[0], v[1], pw, ph, view, proj, false);
            res.max_ndc_x = @max(res.max_ndc_x, @abs(@as(f64, c32[0]) / @as(f64, c32[3])));
            res.max_ndc_y = @max(res.max_ndc_y, @abs(@as(f64, c32[1]) / @as(f64, c32[3])));
        }
    }
    return res;
}

pub fn main() void {
    const print = std.debug.print;
    const asp: f32 = 16.0 / 9.0;

    print("=== 1. Real 16:9 Border Inset: Production (16 ULP) vs Tightened (4 ULP) ===\n", .{});
    const BorderCase = struct { label: []const u8, fl: f32, z: f32, ox: f32, oy: f32 };
    for ([_]BorderCase{
        .{ .label = "85mm z=0.05m pan(0.6,0.3)", .fl = 85, .z = 0.05, .ox = 0.6, .oy = 0.3 },
        .{ .label = "200mm z=0.10m pan(0.6,0.3)", .fl = 200, .z = 0.10, .ox = 0.6, .oy = 0.3 },
        .{ .label = "200mm z=0.05m pan(0.6,0.3)", .fl = 200, .z = 0.05, .ox = 0.6, .oy = 0.3 },
        .{ .label = "200mm z=0.025m pan(0.6,0.3)", .fl = 200, .z = 0.025, .ox = 0.6, .oy = 0.3 },
    }) |bc| {
        const view = lookAtWithRoll(.{ bc.ox, bc.oy, bc.z }, .{ bc.ox, bc.oy, 0.0 }, 0.0);
        const proj = perspective(verticalFovRad(bc.fl), asp, NEAR_PLANE_M, FAR_PLANE_M);
        const prod = runClipper(1.6, 0.9, &view, &proj, 16.0, false);
        const tight = runClipper(1.6, 0.9, &view, &proj, 4.0, true);
        const p_in = 1.0 - prod.max_ndc_x;
        const t_in = 1.0 - tight.max_ndc_x;
        print("  {s}: prod={d:.2}px@8K ({d:.2}px@4K) | 4-ULP={d:.2}px@8K ({d:.2}px@4K)\n", .{
            bc.label, p_in * 3840.0, p_in * 1920.0, t_in * 3840.0, t_in * 1920.0,
        });
    }

    print("\n=== 2. Post-Cast Lockstep Sweep (50k unvalidated extreme cameras) ===\n", .{});
    var prng = std.Random.DefaultPrng.init(0x9999);
    const rnd = prng.random();
    var p_fail_s: usize = 0;
    var p_spill: usize = 0;
    var p_worsen: usize = 0;
    var p_neg: usize = 0;
    var f_fail_s: usize = 0;
    var f_spill: usize = 0;
    var f_neg: usize = 0;

    for (0..50_000) |idx| {
        const pw: f32 = if (idx % 2 == 0) 1.6 else 10.0 + rnd.float(f32) * 2000.0;
        const ph = pw / asp;
        const fl: f32 = if (idx % 2 == 0) 400.0 + rnd.float(f32) * 2600.0 else 50.0 + rnd.float(f32) * 500.0;
        const z = 0.0202 + rnd.float(f32) * 0.04;
        const eye = Vec3{ (rnd.float(f32) - 0.5) * pw * 0.8, (rnd.float(f32) - 0.5) * ph * 0.8, z };
        const tgt = Vec3{ eye[0] + (rnd.float(f32) - 0.5) * 0.2, eye[1] + (rnd.float(f32) - 0.5) * 0.2, 0.0 };
        const roll = (rnd.float(f32) - 0.5) * 90.0;
        const view = lookAtWithRoll(eye, tgt, roll);
        const proj = perspective(verticalFovRad(fl), asp, NEAR_PLANE_M, FAR_PLANE_M);

        const pr = runClipper(pw, ph, &view, &proj, 16.0, false);
        if (pr.fail_safety_emitted) p_fail_s += 1;
        if (pr.gl_spill) p_spill += 1;
        if (pr.worsened_by_lockstep) p_worsen += 1;
        if (pr.neg_area) p_neg += 1;

        const fx = runClipper(pw, ph, &view, &proj, 4.0, true);
        if (fx.fail_safety_emitted) f_fail_s += 1;
        if (fx.gl_spill) f_spill += 1;
        if (fx.neg_area) f_neg += 1;
    }
    print("  Production (16-ULP + 64-step lockstep): fail_safety={d} gl_spill={d} (worsened_from_safe={d}) neg_area={d}\n", .{
        p_fail_s, p_spill, p_worsen, p_neg,
    });
    print("  Proposed   (4-ULP + bisect + fail-closed): fail_safety={d} gl_spill={d} neg_area={d}\n", .{
        f_fail_s, f_spill, f_neg,
    });
}
