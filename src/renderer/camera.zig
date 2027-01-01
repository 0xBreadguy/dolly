const std = @import("std");

pub const Vec3 = [3]f32;
pub const Mat4 = [16]f32; // column-major for OpenGL ES

pub const SENSOR_HEIGHT_MM: f32 = 24.0; // Full-frame 35mm cinema gate

pub fn sub(a: Vec3, b: Vec3) Vec3 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

pub fn add(a: Vec3, b: Vec3) Vec3 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}

pub fn scale(v: Vec3, s: f32) Vec3 {
    return .{ v[0] * s, v[1] * s, v[2] * s };
}

pub fn dot(a: Vec3, b: Vec3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

pub fn cross(a: Vec3, b: Vec3) Vec3 {
    return .{
        a[1] * b[2] - a[2] * b[1],
        a[2] * b[0] - a[0] * b[2],
        a[0] * b[1] - a[1] * b[0],
    };
}

pub fn length(v: Vec3) f32 {
    return @sqrt(dot(v, v));
}

pub fn normalize(v: Vec3) Vec3 {
    const l = length(v);
    if (l < 1e-7) return .{ 0, 0, 1 };
    return scale(v, 1.0 / l);
}

pub fn mulMat4(a: Mat4, b: Mat4) Mat4 {
    var out: Mat4 = @splat(0);
    for (0..4) |col| {
        for (0..4) |row| {
            var sum: f32 = 0.0;
            for (0..4) |k| {
                sum += a[k * 4 + row] * b[col * 4 + k];
            }
            out[col * 4 + row] = sum;
        }
    }
    return out;
}

/// Multiplies two `Mat4` matrices in `f64` and rounds once to `f32`.
/// When `b` is the identity matrix, the result is bit-identical to `a`.
pub fn mulMat4F64ToF32(a: Mat4, b: Mat4) Mat4 {
    var out: Mat4 = @splat(0);
    for (0..4) |col| {
        for (0..4) |row| {
            var sum: f64 = 0.0;
            for (0..4) |k| {
                sum += @as(f64, a[k * 4 + row]) * @as(f64, b[col * 4 + k]);
            }
            out[col * 4 + row] = @floatCast(sum);
        }
    }
    return out;
}

pub fn identityMat4() Mat4 {
    return .{
        1, 0, 0, 0,
        0, 1, 0, 0,
        0, 0, 1, 0,
        0, 0, 0, 1,
    };
}

/// Builds a rigid local-to-world transform `M = T(position) * Ry(ry) * Rx(rx) * Rz(rz)` in `f64`
/// (with `rotation_deg = [rx, ry, rz]` in right-handed degrees) and rounds once to `f32`.
/// Zero position and zero rotation produce the exact identity matrix.
pub fn modelMatrixFromPose(position: Vec3, rotation_deg: Vec3) Mat4 {
    const deg_to_rad: f64 = std.math.pi / 180.0;
    const rx: f64 = @as(f64, rotation_deg[0]) * deg_to_rad;
    const ry: f64 = @as(f64, rotation_deg[1]) * deg_to_rad;
    const rz: f64 = @as(f64, rotation_deg[2]) * deg_to_rad;

    const cx: f64 = if (rotation_deg[0] == 0.0) 1.0 else @cos(rx);
    const sx: f64 = if (rotation_deg[0] == 0.0) 0.0 else @sin(rx);
    const cy: f64 = if (rotation_deg[1] == 0.0) 1.0 else @cos(ry);
    const sy: f64 = if (rotation_deg[1] == 0.0) 0.0 else @sin(ry);
    const cz: f64 = if (rotation_deg[2] == 0.0) 1.0 else @cos(rz);
    const sz: f64 = if (rotation_deg[2] == 0.0) 0.0 else @sin(rz);

    // R = Ry * Rx * Rz (column-major):
    // Col 0 (local +X): (cy*cz + sy*sx*sz, cx*sz, -sy*cz + cy*sx*sz)
    // Col 1 (local +Y): (-cy*sz + sy*sx*cz, cx*cz, sy*sz + cy*sx*cz)
    // Col 2 (local +Z): (sy*cx, -sx, cy*cx)
    const r00 = cy * cz + sy * sx * sz;
    const r10 = cx * sz;
    const r20 = -sy * cz + cy * sx * sz;

    const r01 = -cy * sz + sy * sx * cz;
    const r11 = cx * cz;
    const r21 = sy * sz + cy * sx * cz;

    const r02 = sy * cx;
    const r12 = -sx;
    const r22 = cy * cx;

    return .{
        @floatCast(r00), @floatCast(r10), @floatCast(r20), 0.0,
        @floatCast(r01), @floatCast(r11), @floatCast(r21), 0.0,
        @floatCast(r02), @floatCast(r12), @floatCast(r22), 0.0,
        position[0],     position[1],     position[2],     1.0,
    };
}

/// Returns the world-space normal (`M * (0, 0, 1, 0)`) of a rigidly posed plane.
pub fn planeNormalFromModel(model: Mat4) Vec3 {
    return normalize(.{ model[8], model[9], model[10] });
}

/// Transforms a 3D point `(p, 1)` by a column-major `Mat4`.
pub fn transformPoint(m: Mat4, p: Vec3) Vec3 {
    return .{
        m[0] * p[0] + m[4] * p[1] + m[8] * p[2] + m[12],
        m[1] * p[0] + m[5] * p[1] + m[9] * p[2] + m[13],
        m[2] * p[0] + m[6] * p[1] + m[10] * p[2] + m[14],
    };
}

/// Convert physical focal length (mm) on a 24mm full-frame vertical gate to vertical FOV (radians).
pub fn verticalFovRad(focal_length_mm: f32) f32 {
    const f = @max(8.0, focal_length_mm);
    return 2.0 * std.math.atan(SENSOR_HEIGHT_MM / (2.0 * f));
}

pub fn perspective(fov_y_rad: f32, aspect: f32, near: f32, far: f32) Mat4 {
    return perspectiveFromHalfTan(@tan(fov_y_rad * 0.5), aspect, near, far);
}

pub fn perspectiveFromHalfTan(half_tan_y: f32, aspect: f32, near: f32, far: f32) Mat4 {
    const f = 1.0 / half_tan_y;
    const nf = 1.0 / (near - far);
    return .{
        f / aspect, 0, 0,                     0,
        0,          f, 0,                     0,
        0,          0, (far + near) * nf,     -1,
        0,          0, 2.0 * far * near * nf, 0,
    };
}

pub fn lookAtWithRoll(eye: Vec3, target: Vec3, roll_deg: f32) Mat4 {
    const fwd = normalize(sub(target, eye));
    var world_up = Vec3{ 0, 1, 0 };
    if (@abs(dot(fwd, world_up)) > 0.995) {
        world_up = .{ 0, 0, -1 };
    }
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

/// Map normalized UI UV (0,0 = top-left, 1,1 = bottom-right) to world position on the z=0 plane.
pub fn planePointFromUv(uv: [2]f32, plane_w: f32, plane_h: f32) Vec3 {
    const x = (uv[0] - 0.5) * plane_w;
    const y = (0.5 - uv[1]) * plane_h;
    return .{ x, y, 0.0 };
}

/// Raycast from viewport normalized UV (0,0 = top-left, 1,1 = bottom-right) onto the z=0 UI plane.
/// Returns focus distance in meters along the camera ray and hit UV on the plane if inside [0,1]^2.
pub const FocusHit = struct {
    distance_m: f32,
    plane_uv: [2]f32,
    inside_plane: bool,
};

pub fn raycastUiPlane(
    eye: Vec3,
    target: Vec3,
    roll_deg: f32,
    focal_length_mm: f32,
    aspect: f32,
    viewport_uv: [2]f32,
    plane_w: f32,
    plane_h: f32,
) ?FocusHit {
    const view = lookAtWithRoll(eye, target, roll_deg);
    const right = Vec3{ view[0], view[4], view[8] };
    const up = Vec3{ view[1], view[5], view[9] };
    const fwd = Vec3{ -view[2], -view[6], -view[10] };

    const half_h = @tan(verticalFovRad(focal_length_mm) * 0.5);
    const half_w = half_h * aspect;
    const ndc_x = viewport_uv[0] * 2.0 - 1.0;
    const ndc_y = 1.0 - viewport_uv[1] * 2.0;

    const ray_dir = normalize(add(
        fwd,
        add(scale(right, ndc_x * half_w), scale(up, ndc_y * half_h)),
    ));

    if (@abs(ray_dir[2]) < 1e-6) return null;
    const t = -eye[2] / ray_dir[2];
    if (t <= 0.01) return null;

    const hit = add(eye, scale(ray_dir, t));
    const u = hit[0] / plane_w + 0.5;
    const v = 0.5 - hit[1] / plane_h;
    // Camera-space view Z depth along forward axis (matches shader linearViewDepth)
    const view_depth = dot(sub(hit, eye), fwd);
    return .{
        .distance_m = @max(0.05, view_depth),
        .plane_uv = .{ u, v },
        .inside_plane = u >= 0.0 and u <= 1.0 and v >= 0.0 and v <= 1.0,
    };
}

/// Raycast from viewport normalized UV onto an arbitrarily posed 3D UI plane (`model` rigid transform).
pub fn raycastTransformedPlane(
    eye: Vec3,
    target: Vec3,
    roll_deg: f32,
    focal_length_mm: f32,
    aspect: f32,
    viewport_uv: [2]f32,
    model: Mat4,
    plane_w: f32,
    plane_h: f32,
) ?FocusHit {
    const view = lookAtWithRoll(eye, target, roll_deg);
    const right = Vec3{ view[0], view[4], view[8] };
    const up = Vec3{ view[1], view[5], view[9] };
    const fwd = Vec3{ -view[2], -view[6], -view[10] };

    const half_h = @tan(verticalFovRad(focal_length_mm) * 0.5);
    const half_w = half_h * aspect;
    const ndc_x = viewport_uv[0] * 2.0 - 1.0;
    const ndc_y = 1.0 - viewport_uv[1] * 2.0;

    const ray_dir = normalize(add(
        fwd,
        add(scale(right, ndc_x * half_w), scale(up, ndc_y * half_h)),
    ));

    const center = Vec3{ model[12], model[13], model[14] };
    const axis_x = Vec3{ model[0], model[1], model[2] };
    const axis_y = Vec3{ model[4], model[5], model[6] };
    const normal = planeNormalFromModel(model);

    const denom = dot(ray_dir, normal);
    if (@abs(denom) < 1e-6) return null;
    const t = dot(sub(center, eye), normal) / denom;
    if (t <= 0.01) return null;

    const hit = add(eye, scale(ray_dir, t));
    const local = sub(hit, center);
    const lx = dot(local, axis_x);
    const ly = dot(local, axis_y);
    const u = lx / @max(1e-5, plane_w) + 0.5;
    const v = 0.5 - ly / @max(1e-5, plane_h);
    const view_depth = dot(sub(hit, eye), fwd);
    return .{
        .distance_m = @max(0.05, view_depth),
        .plane_uv = .{ u, v },
        .inside_plane = u >= 0.0 and u <= 1.0 and v >= 0.0 and v <= 1.0,
    };
}

/// Projection of a UI-plane point (`plane_uv` in `[0..1]^2`, top-left origin) into camera
/// view depth and viewport-normalized UV `[u, v]` (top-left origin).
pub const PlaneProjection = struct {
    distance_m: f32,
    viewport_uv: [2]f32,
    plane_uv: [2]f32,
    in_viewport: bool,
};

/// Projects a UI-plane point (`plane_uv` in `[0..1]^2`) on the `z = 0` plane into the active
/// camera's linear view depth and normalized viewport UV. Returns `null` if the point lies
/// behind (or too close to) the camera plane.
pub fn projectPlaneUvToViewport(
    eye: Vec3,
    target: Vec3,
    roll_deg: f32,
    focal_length_mm: f32,
    aspect: f32,
    plane_uv: [2]f32,
    plane_w: f32,
    plane_h: f32,
) ?PlaneProjection {
    const view = lookAtWithRoll(eye, target, roll_deg);
    const right = Vec3{ view[0], view[4], view[8] };
    const up = Vec3{ view[1], view[5], view[9] };
    const fwd = Vec3{ -view[2], -view[6], -view[10] };

    const world = planePointFromUv(plane_uv, plane_w, plane_h);
    const delta = sub(world, eye);
    const cz = dot(delta, fwd);
    if (!std.math.isFinite(cz) or cz <= 0.01) return null;

    const cx = dot(delta, right);
    const cy = dot(delta, up);
    const half_h = @tan(verticalFovRad(focal_length_mm) * 0.5);
    const half_w = half_h * @max(0.1, aspect);
    const ndc_x = cx / (cz * half_w);
    const ndc_y = cy / (cz * half_h);
    const vp_u = (ndc_x + 1.0) * 0.5;
    const vp_v = (1.0 - ndc_y) * 0.5;
    if (!std.math.isFinite(vp_u) or !std.math.isFinite(vp_v)) return null;

    return .{
        .distance_m = @max(0.05, cz),
        .viewport_uv = .{ vp_u, vp_v },
        .plane_uv = plane_uv,
        .in_viewport = vp_u >= 0.0 and vp_u <= 1.0 and vp_v >= 0.0 and vp_v <= 1.0,
    };
}
