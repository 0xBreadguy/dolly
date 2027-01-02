const std = @import("std");
const stage_mod = @import("stage.zig");
const safe_fs = @import("safe_fs.zig");
const cam_mod = @import("../renderer/camera.zig");
const video_source = @import("../renderer/video_source.zig");

pub const EvaluatedFrame = struct {
    frame_index: u64,
    time_sec: f64,
    camera_pos: [3]f32,
    camera_target: [3]f32,
    roll_deg: f32,
    focal_length_mm: f32,
    aperture_fstop: f32,
    focus_distance_m: f32,
    exposure_ev: f32,
    light_pool_intensity: f32,
    light_pool_pos: [3]f32,
    light_pool_color: [3]f32,
    light_pool_spread: [2]f32,
    background_color: [3]f32,
    cyclorama_inner: [3]f32,
    cyclorama_outer: [3]f32,
    bloom_intensity: f32,
    subpixel_strength: f32,
    glass_reflectivity: f32,
    chromatic_aberration: f32,
    axial_ca: f32,
    curr_state_idx: usize,
    next_state_idx: usize,
    transition_mix: f32,
};

pub const EvaluatedObject = struct {
    pose: stage_mod.ObjectPose,
    model: cam_mod.Mat4,
    normal: cam_mod.Vec3,
    curr_state_idx: usize,
    next_state_idx: usize,
    transition_mix: f32,
    /// Resolved source crop `[u0, v0, u1, v1]` (full texture when unset).
    uv_rect: [4]f32 = stage_mod.FULL_UV_RECT,
    /// Resolved surface opacity (`1.0` when unset).
    opacity: f32 = 1.0,
    /// Resolved panel exposure in stops (`0.0` when unset).
    exposure_ev: f32 = 0.0,

    pub fn isVisible(self: *const EvaluatedObject) bool {
        return self.opacity > stage_mod.MIN_VISIBLE_OPACITY;
    }
};

pub const EvaluatedState = struct {
    curr_state_idx: usize,
    next_state_idx: usize,
    transition_mix: f32,
};

/// Evaluates active state index & crossfade mix from a sorted `UiState` slice at continuous `time_sec`.
pub fn evaluateStates(states: []const stage_mod.UiState, time_sec: f64) EvaluatedState {
    if (states.len == 0) return .{ .curr_state_idx = 0, .next_state_idx = 0, .transition_mix = 0.0 };
    var curr_idx: usize = 0;
    var next_idx: usize = 0;
    var mix: f32 = 0.0;
    for (states, 0..) |st, i| {
        if (time_sec >= st.t_sec) {
            curr_idx = i;
            next_idx = i;
        }
    }
    if (curr_idx > 0) {
        const st = states[curr_idx];
        const tr_kind = stage_mod.TransitionKind.fromString(st.transition.type) catch .cut;
        if (tr_kind == .crossfade and st.transition.duration_sec > 1e-6) {
            const elapsed = time_sec - st.t_sec;
            if (elapsed >= 0.0 and elapsed < st.transition.duration_sec) {
                const frac = std.math.clamp(elapsed / st.transition.duration_sec, 0.0, 1.0);
                const smooth = frac * frac * (3.0 - 2.0 * frac);
                next_idx = curr_idx;
                curr_idx = curr_idx - 1;
                mix = @floatCast(smooth);
            }
        }
    }
    return .{
        .curr_state_idx = curr_idx,
        .next_state_idx = next_idx,
        .transition_mix = mix,
    };
}

fn isHardCutObjectKeyframe(kfs: []const stage_mod.ObjectKeyframe, idx: usize) bool {
    if (idx == 0 or idx >= kfs.len) return false;
    const kind = stage_mod.EasingKind.fromString(kfs[idx].easing) catch .ease_in_out;
    if (kind == .hold) return true;
    return @abs(kfs[idx].t_sec - kfs[idx - 1].t_sec) <= 1e-9;
}

/// Interpolates two valid crops. Overshooting curves (`spring`, custom beziers) are clamped back
/// to a non-empty rectangle inside the texture.
fn lerpUvRect(a: [4]f32, b: [4]f32, t: f32) [4]f32 {
    if (std.mem.eql(f32, &a, &b)) return a;
    const min_span: f32 = 1e-4;
    var out: [4]f32 = undefined;
    for (0..2) |i| {
        const lo = std.math.clamp(lerpF32(a[i], b[i], t), 0.0, 1.0 - min_span);
        out[i] = lo;
        out[i + 2] = std.math.clamp(lerpF32(a[i + 2], b[i + 2], t), lo + min_span, 1.0);
    }
    return out;
}

/// Evaluates an object's pose keyframes (`position`, `rotation_deg`, `uv_rect`, `opacity` and
/// `exposure_ev` with the same deterministic easing curves as camera keyframes) and its active UI
/// state at `time_sec`. The last three fall back from the keyframe to `pose`, then to the object.
pub fn evaluateObject(obj: *const stage_mod.StageObject, time_sec: f64) EvaluatedObject {
    const base_uv = obj.pose.uv_rect orelse obj.uv_rect orelse stage_mod.FULL_UV_RECT;
    const base_opacity = obj.pose.opacity orelse obj.opacity orelse 1.0;
    const base_ev = obj.pose.exposure_ev orelse obj.exposure_ev orelse 0.0;
    var uv_rect = base_uv;
    var opacity = base_opacity;
    var exposure_ev = base_ev;
    const pose: stage_mod.ObjectPose = blk: {
        const kfs = obj.keyframes;
        if (kfs.len == 0) break :blk obj.pose;
        var has_any_cut = false;
        for (1..kfs.len) |i| {
            if (isHardCutObjectKeyframe(kfs, i)) {
                has_any_cut = true;
                break;
            }
        }
        var k0_idx: usize = 0;
        var k1_idx: usize = 0;
        if (kfs.len == 1 or time_sec < kfs[0].t_sec) {
            k0_idx = 0;
            k1_idx = 0;
        } else if (time_sec >= kfs[kfs.len - 1].t_sec) {
            k0_idx = kfs.len - 1;
            k1_idx = kfs.len - 1;
        } else if (has_any_cut) {
            // Right-continuous interval lookup matching camera keyframes: at exact t == kf.t_sec
            // (including same-time pairs), the last keyframe at t_sec owns the boundary so object
            // cuts land on the exact same frame as camera cuts.
            var last_le: usize = 0;
            for (kfs, 0..) |kf, i| {
                if (kf.t_sec <= time_sec) last_le = i else break;
            }
            k0_idx = last_le;
            k1_idx = if (last_le + 1 < kfs.len) last_le + 1 else last_le;
        } else {
            if (time_sec <= kfs[0].t_sec) {
                k0_idx = 0;
                k1_idx = 0;
            } else {
                for (0..kfs.len - 1) |i| {
                    if (time_sec >= kfs[i].t_sec and time_sec <= kfs[i + 1].t_sec) {
                        k0_idx = i;
                        k1_idx = i + 1;
                        break;
                    }
                }
            }
        }
        const kf0 = kfs[k0_idx];
        const kf1 = kfs[k1_idx];
        const span = kf1.t_sec - kf0.t_sec;
        const raw_u: f64 = if (span > 1e-9) (time_sec - kf0.t_sec) / span else 0.0;
        const ease_kind = stage_mod.EasingKind.fromString(kf1.easing) catch .ease_in_out;
        const w: f32 = if (ease_kind == .hold)
            (if (time_sec >= kf1.t_sec and k1_idx != k0_idx) @as(f32, 1.0) else @as(f32, 0.0))
        else
            @floatCast(evalEasing(ease_kind, kf1.bezier, raw_u));
        uv_rect = lerpUvRect(kf0.pose.uv_rect orelse base_uv, kf1.pose.uv_rect orelse base_uv, w);
        opacity = std.math.clamp(lerpF32(kf0.pose.opacity orelse base_opacity, kf1.pose.opacity orelse base_opacity, w), 0.0, 1.0);
        const max_ev = stage_mod.MAX_OBJECT_EXPOSURE_EV;
        exposure_ev = std.math.clamp(lerpF32(kf0.pose.exposure_ev orelse base_ev, kf1.pose.exposure_ev orelse base_ev, w), -max_ev, max_ev);
        break :blk .{
            .position = lerpVec3(kf0.pose.position, kf1.pose.position, w),
            .rotation_deg = lerpVec3(kf0.pose.rotation_deg, kf1.pose.rotation_deg, w),
        };
    };

    const model = cam_mod.modelMatrixFromPose(pose.position, pose.rotation_deg);
    const normal = cam_mod.planeNormalFromModel(model);
    const st = evaluateStates(obj.states, time_sec);
    return .{
        .pose = pose,
        .model = model,
        .normal = normal,
        .curr_state_idx = st.curr_state_idx,
        .next_state_idx = st.next_state_idx,
        .transition_mix = st.transition_mix,
        .uv_rect = uv_rect,
        .opacity = opacity,
        .exposure_ev = exposure_ev,
    };
}

pub const Telemetry = struct {
    time_sec: f64,
    camera_speed: f32,
    camera_distance_m: f32,
    focus_distance_m: f32,
    aperture_fstop: f32,
    transition_mix: f32,
};

/// Continuous camera-shot interval `[start_sec, end_sec)` bounded by hard camera cuts
/// (`easing == "hold"` keyframes or duplicate-timestamp keyframe pairs).
pub const ShotBounds = struct {
    start_sec: f64,
    end_sec: f64,
    has_cuts: bool,
};

fn isHardCutKeyframe(kfs: []const stage_mod.Keyframe, idx: usize) bool {
    if (idx == 0 or idx >= kfs.len) return false;
    const kind = stage_mod.EasingKind.fromString(kfs[idx].easing) catch .ease_in_out;
    if (kind == .hold) return true;
    return @abs(kfs[idx].t_sec - kfs[idx - 1].t_sec) <= 1e-9;
}

/// Returns true if any hard camera cut lies strictly in `(t0, t1]`.
pub fn hasCameraCutIn(s: *const stage_mod.Stage, t0: f64, t1: f64) bool {
    if (t1 <= t0) return false;
    for (1..s.keyframes.len) |i| {
        if (!isHardCutKeyframe(s.keyframes, i)) continue;
        const ct = s.keyframes[i].t_sec;
        if (ct > t0 and ct <= t1) return true;
    }
    return false;
}

/// Returns the continuous shot interval `[start_sec, end_sec)` containing `time_sec`.
/// Right-continuous at exact cut timestamps: at `t == t_cut`, returns the incoming shot.
pub fn shotBoundsAt(s: *const stage_mod.Stage, time_sec: f64) ShotBounds {
    var start_sec: f64 = 0.0;
    var end_sec: f64 = s.meta.duration_sec;
    var has_cuts = false;
    const t = std.math.clamp(time_sec, 0.0, s.meta.duration_sec);

    for (1..s.keyframes.len) |i| {
        if (!isHardCutKeyframe(s.keyframes, i)) continue;
        has_cuts = true;
        const ct = s.keyframes[i].t_sec;
        if (ct <= t) {
            if (ct > start_sec) start_sec = ct;
        } else {
            if (ct < end_sec) end_sec = ct;
            break;
        }
    }
    return .{
        .start_sec = start_sec,
        .end_sec = @max(start_sec, end_sec),
        .has_cuts = has_cuts,
    };
}

/// Evaluates continuous camera & lens telemetry at `time_sec` independent of `meta.fps`.
/// Camera velocity uses a fixed-step `dt = 1/240 s` central difference (one-sided at boundaries),
/// never reading across a hard camera cut (`easing == "hold"` or same-time keyframe pair).
/// Describes the directed move: handheld drift is left out, so a static handheld shot reads speed 0.
pub fn telemetry(s: *const stage_mod.Stage, time_sec: f64, plane_aspect: f32) Telemetry {
    const dt: f64 = 1.0 / 240.0;
    const t = std.math.clamp(time_sec, 0.0, s.meta.duration_sec);
    const eval = evaluateForTelemetry(s, t, plane_aspect, &.{});
    const bounds = shotBoundsAt(s, t);

    var t_lo: f64 = undefined;
    var t_hi: f64 = undefined;
    if (!bounds.has_cuts) {
        // Cut-free stages stay bit-identical to v0.4.0 telemetry.
        t_lo = @max(0.0, t - dt * 0.5);
        t_hi = @min(s.meta.duration_sec, t + dt * 0.5);
    } else {
        // Stay strictly inside [bounds.start_sec, bounds.end_sec) so finite differences
        // never mix camera positions from two different shots.
        const shot_hi = if (bounds.end_sec < s.meta.duration_sec)
            @max(bounds.start_sec, std.math.nextAfter(f64, bounds.end_sec, -std.math.inf(f64)))
        else
            bounds.end_sec;
        t_lo = @max(bounds.start_sec, t - dt * 0.5);
        t_hi = @min(shot_hi, t + dt * 0.5);
        // Preserve full dt span near shot boundaries when the shot is long enough.
        if (t_hi - t_lo < dt * 0.999) {
            if (t_lo <= bounds.start_sec + 1e-12) {
                t_hi = @min(shot_hi, bounds.start_sec + dt);
            } else if (t_hi >= shot_hi - 1e-12) {
                t_lo = @max(bounds.start_sec, shot_hi - dt);
            }
        }
    }
    const span = t_hi - t_lo;
    const speed: f32 = if (span > 1e-7) blk: {
        const e_lo = evaluateForTelemetry(s, t_lo, plane_aspect, &.{});
        const e_hi = evaluateForTelemetry(s, t_hi, plane_aspect, &.{});
        const dx = e_hi.camera_pos[0] - e_lo.camera_pos[0];
        const dy = e_hi.camera_pos[1] - e_lo.camera_pos[1];
        const dz = e_hi.camera_pos[2] - e_lo.camera_pos[2];
        const dist = @sqrt(dx * dx + dy * dy + dz * dz);
        break :blk @floatCast(@as(f64, dist) / span);
    } else 0.0;

    const cdx = eval.camera_pos[0] - eval.camera_target[0];
    const cdy = eval.camera_pos[1] - eval.camera_target[1];
    const cdz = eval.camera_pos[2] - eval.camera_target[2];
    const cam_dist = @sqrt(cdx * cdx + cdy * cdy + cdz * cdz);

    return .{
        .time_sec = t,
        .camera_speed = speed,
        .camera_distance_m = cam_dist,
        .focus_distance_m = eval.focus_distance_m,
        .aperture_fstop = eval.aperture_fstop,
        .transition_mix = eval.transition_mix,
    };
}

/// Reads PNG width/height directly from the 24-byte PNG IHDR header without needing an EGL/GL context.
pub fn readPngAspect(path: []const u8) ?f32 {
    const io = safe_fs.defaultIo();
    var f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer f.close(io);
    var hdr: [24]u8 = undefined;
    const n = f.readPositionalAll(io, &hdr, 0) catch return null;
    if (n < 24) return null;
    const sig = [_]u8{ 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A };
    if (!std.mem.eql(u8, hdr[0..8], &sig)) return null;
    if (!std.mem.eql(u8, hdr[12..16], "IHDR")) return null;
    const w = std.mem.readInt(u32, hdr[16..20], .big);
    const h = std.mem.readInt(u32, hdr[20..24], .big);
    if (w == 0 or h == 0) return null;
    return @as(f32, @floatFromInt(w)) / @as(f32, @floatFromInt(h));
}

pub fn resolveProjectPlaneAspect(allocator: std.mem.Allocator, project_dir: []const u8, s: *const stage_mod.Stage) f32 {
    const primary = s.primaryStates();
    if (primary.len == 0) return 16.0 / 9.0;
    const src = primary[0].source;
    const full = std.Io.Dir.path.join(allocator, &.{ project_dir, src }) catch return 16.0 / 9.0;
    defer allocator.free(full);
    if (video_source.isVideoPath(src)) {
        return video_source.probeVideoAspect(allocator, full) orelse 16.0 / 9.0;
    }
    return readPngAspect(full) orelse 16.0 / 9.0;
}

pub fn timeSecForFrame(frame_index: u64, fps: u32) f64 {
    return @as(f64, @floatFromInt(frame_index)) / @as(f64, @floatFromInt(fps));
}

/// Deterministic centered shutter subframe timestamp for sample `sample_idx` of `sample_count`.
/// Uses fixed `(k + 0.5) / N` offsets across `dt = (shutter_angle_deg / 360.0) / fps`, clamped
/// to `[0.0, duration_sec]`.
pub fn shutterSubframeTime(
    base_time_sec: f64,
    fps: u32,
    duration_sec: f64,
    shutter_angle_deg: f32,
    sample_idx: u32,
    sample_count: u32,
) f64 {
    if (sample_count <= 1 or shutter_angle_deg <= 0.0) return base_time_sec;
    const frame_dt: f64 = 1.0 / @as(f64, @floatFromInt(@max(@as(u32, 1), fps)));
    const shutter_dt: f64 = (@as(f64, shutter_angle_deg) / 360.0) * frame_dt;
    const u: f64 = (@as(f64, @floatFromInt(sample_idx)) + 0.5) / @as(f64, @floatFromInt(sample_count));
    return std.math.clamp(base_time_sec + (u - 0.5) * shutter_dt, 0.0, @max(0.0, duration_sec));
}

/// Like `shutterSubframeTime`, clamped strictly inside the continuous shot containing
/// `base_time_sec` (respecting both camera and v0.3 object hard cuts) so shutter motion blur
/// never smears two hard-cut (`hold` or same-time) shots together.
/// Cut-free stages return the exact same value as `shutterSubframeTime`.
pub fn shutterSubframeTimeInShot(
    s: *const stage_mod.Stage,
    base_time_sec: f64,
    fps: u32,
    shutter_angle_deg: f32,
    sample_idx: u32,
    sample_count: u32,
) f64 {
    const raw = shutterSubframeTime(base_time_sec, fps, s.meta.duration_sec, shutter_angle_deg, sample_idx, sample_count);
    var bounds = shotBoundsAt(s, base_time_sec);
    if (s.objects) |objs| {
        const t = std.math.clamp(base_time_sec, 0.0, s.meta.duration_sec);
        for (objs) |obj| {
            if (obj.keyframes.len < 2) continue; // `1..0` would underflow
            for (1..obj.keyframes.len) |i| {
                if (!isHardCutObjectKeyframe(obj.keyframes, i)) continue;
                bounds.has_cuts = true;
                const ct = obj.keyframes[i].t_sec;
                if (ct <= t) {
                    if (ct > bounds.start_sec) bounds.start_sec = ct;
                } else {
                    if (ct < bounds.end_sec) bounds.end_sec = ct;
                    break;
                }
            }
        }
        bounds.end_sec = @max(bounds.start_sec, bounds.end_sec);
    }
    if (!bounds.has_cuts) return raw;
    const shot_hi = if (bounds.end_sec < s.meta.duration_sec)
        @max(bounds.start_sec, std.math.nextAfter(f64, bounds.end_sec, -std.math.inf(f64)))
    else
        bounds.end_sec;
    return std.math.clamp(raw, bounds.start_sec, shot_hi);
}

pub fn evalEasing(kind: stage_mod.EasingKind, bezier: ?[4]f32, raw_u: f64) f64 {
    const u = std.math.clamp(raw_u, 0.0, 1.0);
    // `.hold` always steps instantaneously at u == 1.0 regardless of any bezier field.
    if (kind == .hold) {
        return if (u >= 1.0) 1.0 else 0.0;
    }
    if (bezier) |b| {
        return evalCubicBezier(b[0], b[1], b[2], b[3], u);
    }
    return switch (kind) {
        .linear => u,
        .ease_in_out => if (u < 0.5) 4.0 * u * u * u else 1.0 - std.math.pow(f64, -2.0 * u + 2.0, 3.0) / 2.0,
        .cubic_out => 1.0 - std.math.pow(f64, 1.0 - u, 3.0),
        .expo_out => if (u >= 1.0) 1.0 else 1.0 - std.math.pow(f64, 2.0, -10.0 * u),
        .spring => blk: {
            if (u <= 0.0) break :blk 0.0;
            if (u >= 1.0) break :blk 1.0;
            const decay = @exp(-7.5 * u);
            break :blk 1.0 - decay * (@cos(9.0 * u) + 0.35 * @sin(9.0 * u));
        },
        .hold => unreachable,
    };
}

fn evalCubicBezier(x1: f32, y1: f32, x2: f32, y2: f32, x_target: f64) f64 {
    // Clamp X handles to [0, 1] so B_x(t) stays monotonic and Newton/bisection always converges.
    const cx1: f64 = std.math.clamp(@as(f64, x1), 0.0, 1.0);
    const cy1: f64 = y1;
    const cx2: f64 = std.math.clamp(@as(f64, x2), 0.0, 1.0);
    const cy2: f64 = y2;

    var lo: f64 = 0.0;
    var hi: f64 = 1.0;
    var t: f64 = x_target;
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        const mt = 1.0 - t;
        const bx = 3.0 * mt * mt * t * cx1 + 3.0 * mt * t * t * cx2 + t * t * t;
        const err = bx - x_target;
        if (@abs(err) < 1e-6) break;
        if (err < 0.0) lo = t else hi = t;
        const dbx = 3.0 * mt * mt * cx1 + 6.0 * mt * t * (cx2 - cx1) + 3.0 * t * t * (1.0 - cx2);
        if (@abs(dbx) > 1e-6) {
            const next_t = t - err / dbx;
            t = if (next_t > lo and next_t < hi) next_t else 0.5 * (lo + hi);
        } else {
            t = 0.5 * (lo + hi);
        }
    }
    const mt = 1.0 - t;
    return 3.0 * mt * mt * t * cy1 + 3.0 * mt * t * t * cy2 + t * t * t;
}

fn lerpF32(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * t;
}

fn lerpVec3(a: [3]f32, b: [3]f32, t: f32) [3]f32 {
    return .{
        lerpF32(a[0], b[0], t),
        lerpF32(a[1], b[1], t),
        lerpF32(a[2], b[2], t),
    };
}

/// `lerpF32` for values that must not go below `floor`, which overshooting curves (`spring`, custom
/// beziers) could otherwise reach. Equal ends are returned bit-exactly.
fn lerpFloored(a: f32, b: f32, t: f32, floor: f32) f32 {
    if (a == b) return a;
    return @max(floor, lerpF32(a, b, t));
}

/// True when the segment arriving at keyframe `idx` may be part of a `through` curve: a camera move
/// inside one shot that isn't an `arc`.
fn isSplineSegment(kfs: []const stage_mod.Keyframe, idx: usize) bool {
    return idx > 0 and idx < kfs.len and !isHardCutKeyframe(kfs, idx) and !(kfs[idx].camera.arc orelse false);
}

/// True when the camera passes `kfs[idx]` without stopping. Needs a spline segment on both sides:
/// at the ends of a shot and next to an `arc` move there is no speed to carry over.
fn isPassedThrough(kfs: []const stage_mod.Keyframe, idx: usize) bool {
    return (kfs[idx].camera.through orelse false) and isSplineSegment(kfs, idx) and isSplineSegment(kfs, idx + 1);
}

/// True when the segment arriving at keyframe `idx` is evaluated as a `through` curve.
pub fn isThroughSegment(kfs: []const stage_mod.Keyframe, idx: usize) bool {
    return isSplineSegment(kfs, idx) and (isPassedThrough(kfs, idx - 1) or isPassedThrough(kfs, idx));
}

/// Steepest start or end slope a `through` curve takes from an easing. Beyond 3 a cubic overshoots.
const MAX_END_SLOPE: f64 = 3.0;

/// Slope of the line from the origin to the first handle that isn't on it.
fn bezierEndSlope(x1: f64, y1: f64, x2: f64, y2: f64) f64 {
    const eps = 1e-6;
    const x, const y = if (@abs(x1) > eps or @abs(y1) > eps) .{ x1, y1 } else .{ x2, y2 };
    if (x <= eps) return if (y > eps) MAX_END_SLOPE else 0.0;
    return std.math.clamp(y / x, 0.0, MAX_END_SLOPE);
}

/// Speed of an easing at its start and end, relative to a linear move. A `through` curve uses it
/// where the camera does stop, so `ease_in_out` still starts from rest and `cubic_out` still settles.
fn easingEndSlopes(kf: *const stage_mod.Keyframe) [2]f64 {
    if (kf.bezier) |b| {
        const x1: f64 = std.math.clamp(b[0], 0.0, 1.0);
        const x2: f64 = std.math.clamp(b[2], 0.0, 1.0);
        return .{
            bezierEndSlope(x1, b[1], x2, b[3]),
            bezierEndSlope(1.0 - x2, 1.0 - @as(f64, b[3]), 1.0 - x1, 1.0 - @as(f64, b[1])),
        };
    }
    return switch (stage_mod.EasingKind.fromString(kf.easing) catch .ease_in_out) {
        .linear => .{ 1.0, 1.0 },
        .ease_in_out, .hold => .{ 0.0, 0.0 },
        .cubic_out, .expo_out, .spring => .{ MAX_END_SLOPE, 0.0 },
    };
}

/// Shared velocity (per second) at a passed-through keyframe: the Catmull-Rom tangent on keyframe
/// times. It is limited to 3x the slower neighbouring move, so the curve never loops or runs past a
/// mark that the camera rests at on one side.
fn passVelocity(p: [3][3]f32, h0: f64, h1: f64) [3]f64 {
    var v: [3]f64 = undefined;
    var v_sq: f64 = 0.0;
    var s0_sq: f64 = 0.0;
    var s1_sq: f64 = 0.0;
    for (0..3) |i| {
        const s0 = (@as(f64, p[1][i]) - p[0][i]) / h0;
        const s1 = (@as(f64, p[2][i]) - p[1][i]) / h1;
        v[i] = (s0 * h1 + s1 * h0) / (h0 + h1);
        v_sq += v[i] * v[i];
        s0_sq += s0 * s0;
        s1_sq += s1 * s1;
    }
    const limit = MAX_END_SLOPE * @sqrt(@min(s0_sq, s1_sq));
    const speed = @sqrt(v_sq);
    if (speed > limit) {
        for (&v) |*x| x.* *= limit / speed;
    }
    return v;
}

const CameraPoint = enum { position, target };

fn cameraPoint(kf: *const stage_mod.Keyframe, comptime which: CameraPoint) [3]f32 {
    return @field(kf.camera, @tagName(which));
}

/// Cubic Hermite position on the `through` segment arriving at `kfs[idx]`, at raw progress `u`.
/// Runs on time rather than eased progress, so velocity is continuous across passed keyframes.
/// Only keyframes of the same shot are read (`isPassedThrough`).
fn throughPoint(kfs: []const stage_mod.Keyframe, idx: usize, u: f64, comptime which: CameraPoint) [3]f32 {
    const k0 = &kfs[idx - 1];
    const k1 = &kfs[idx];
    const h = k1.t_sec - k0.t_sec;
    const p0 = cameraPoint(k0, which);
    const p1 = cameraPoint(k1, which);
    const slopes = easingEndSlopes(k1);

    var m0: [3]f64 = undefined;
    var m1: [3]f64 = undefined;
    for (0..3) |i| {
        const d = @as(f64, p1[i]) - p0[i];
        m0[i] = d * slopes[0];
        m1[i] = d * slopes[1];
    }
    if (isPassedThrough(kfs, idx - 1)) {
        const before = &kfs[idx - 2];
        const v = passVelocity(.{ cameraPoint(before, which), p0, p1 }, k0.t_sec - before.t_sec, h);
        for (0..3) |i| m0[i] = v[i] * h;
    }
    if (isPassedThrough(kfs, idx)) {
        const after = &kfs[idx + 1];
        const v = passVelocity(.{ p0, p1, cameraPoint(after, which) }, h, after.t_sec - k1.t_sec);
        for (0..3) |i| m1[i] = v[i] * h;
    }

    const t = std.math.clamp(u, 0.0, 1.0);
    const t2 = t * t;
    const t3 = t2 * t;
    var out: [3]f32 = undefined;
    for (0..3) |i| {
        out[i] = @floatCast((2.0 * t3 - 3.0 * t2 + 1.0) * p0[i] + (t3 - 2.0 * t2 + t) * m0[i] +
            (3.0 * t2 - 2.0 * t3) * p1[i] + (t3 - t2) * m1[i]);
    }
    return out;
}

/// The focus window of the segment arriving at `kf`, if any.
pub fn focusWindowFor(s: *const stage_mod.Stage, kf: *const stage_mod.Keyframe) ?[2]f32 {
    const ov = kf.overrides orelse return s.lens.focus_window;
    return ov.focus_window orelse s.lens.focus_window;
}

/// Eased focus weight on the segment arriving at `kf` at raw progress `raw_u`: the segment's easing,
/// squeezed into its focus window. A `hold` still steps at the keyframe itself, whatever the window.
pub fn focusWeight(s: *const stage_mod.Stage, kf: *const stage_mod.Keyframe, raw_u: f64) f32 {
    const kind = stage_mod.EasingKind.fromString(kf.easing) catch .ease_in_out;
    if (kind == .hold) return if (raw_u >= 1.0) 1.0 else 0.0;
    const u = if (focusWindowFor(s, kf)) |win|
        std.math.clamp((raw_u - win[0]) / (@as(f64, win[1]) - win[0]), 0.0, 1.0)
    else
        raw_u;
    return @floatCast(evalEasing(kind, kf.bezier, u));
}

const MIN_FOCUS_M: f64 = 0.05;
const MAX_FOCUS_M: f64 = 1000.0;

/// Interpolates two focus distances evenly in dioptres (`1/m`). Overshooting curves stop at the
/// nearest and farthest distance instead of passing through infinity.
fn lerpDiopter(d0: f32, d1: f32, w: f32) f32 {
    if (d0 == d1) return d0;
    const inv0 = 1.0 / @max(MIN_FOCUS_M, @as(f64, d0));
    const inv1 = 1.0 / @max(MIN_FOCUS_M, @as(f64, d1));
    const inv = inv0 + (inv1 - inv0) * @as(f64, w);
    return @floatCast(1.0 / std.math.clamp(inv, 1.0 / MAX_FOCUS_M, 1.0 / MIN_FOCUS_M));
}

/// Unit-scale handheld drift at `time_sec`, each channel within `[-1, 1]`.
const HandheldDrift = struct {
    position: [3]f64,
    target: [3]f64,
    roll: f64,
};

/// Pure function of its arguments. Every channel sums three sine octaves with unrelated frequency
/// ratios and seed-derived phases, so it is smooth, never visibly repeats, and needs no state.
fn handheldDrift(seed: u32, time_sec: f64, freq_hz: f64) HandheldDrift {
    const octaves = [_]struct { ratio: f64, gain: f64 }{
        .{ .ratio = 1.0, .gain = 0.62 },
        .{ .ratio = 1.9319, .gain = 0.27 },
        .{ .ratio = 3.7137, .gain = 0.11 },
    };
    var ch: [7]f64 = undefined;
    for (&ch, 0..) |*out, c| {
        var sum: f64 = 0.0;
        for (octaves, 0..) |o, i| {
            const phase = handheldPhase(seed, c * octaves.len + i);
            // Detune channels a little so they don't drift in lockstep.
            const ratio = o.ratio * (1.0 + 0.037 * @as(f64, @floatFromInt(c)));
            sum += o.gain * @sin(2.0 * std.math.pi * (freq_hz * ratio * time_sec + phase));
        }
        out.* = sum;
    }
    return .{ .position = ch[0..3].*, .target = ch[3..6].*, .roll = ch[6] };
}

/// Phase in turns, `[0, 1)`, from a SplitMix64 finalizer over the seed and sine index.
fn handheldPhase(seed: u32, index: u64) f64 {
    var z = ((@as(u64, seed) << 32) | index) +% 0x9E3779B97F4A7C15;
    z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
    z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
    z ^= z >> 31;
    return @as(f64, @floatFromInt(z >> 11)) / 9007199254740992.0;
}

/// Full-scale handheld travel as a fraction of the camera-to-target distance, so the same amount
/// looks the same in a macro shot and a wide one, and full-scale roll in degrees.
const HANDHELD_POSITION: f64 = 0.012;
const HANDHELD_TARGET: f64 = 0.008;
const HANDHELD_ROLL_DEG: f64 = 0.45;

fn applyHandheld(s: *const stage_mod.Stage, time_sec: f64, pos: *[3]f32, target: *[3]f32, roll: *f32) void {
    const amount: f64 = s.lens.effectiveHandheldAmount();
    if (amount <= 0.0) return;
    const drift = handheldDrift(s.meta.seed, time_sec, s.lens.effectiveHandheldFreqHz());
    const reach: f64 = amount * cam_mod.length(cam_mod.sub(pos.*, target.*));
    for (0..3) |i| {
        pos[i] += @floatCast(drift.position[i] * HANDHELD_POSITION * reach);
        target[i] += @floatCast(drift.target[i] * HANDHELD_TARGET * reach);
    }
    roll.* += @floatCast(drift.roll * HANDHELD_ROLL_DEG * amount);
}

/// Camera position for an `arc` move at weight `w`: orbits the interpolated `target`, blending
/// distance, azimuth (shortest way round) and elevation. Endpoints are returned bit-exactly.
/// A half-turn is ambiguous, so it always goes towards increasing azimuth (from `+Z` to `+X`).
fn arcPosition(a: *const stage_mod.CameraPose, b: *const stage_mod.CameraPose, target: [3]f32, w: f32) [3]f32 {
    if (w == 0.0) return a.position;
    if (w == 1.0) return b.position;
    const Polar = struct {
        r: f64,
        az: f64,
        el: f64,
        /// Straight above or below the target, where azimuth means nothing.
        pole: bool,

        fn of(cam: *const stage_mod.CameraPose) @This() {
            const dx = @as(f64, cam.position[0]) - cam.target[0];
            const dy = @as(f64, cam.position[1]) - cam.target[1];
            const dz = @as(f64, cam.position[2]) - cam.target[2];
            const flat = @sqrt(dx * dx + dz * dz);
            const r = @sqrt(flat * flat + dy * dy);
            return .{
                .r = r,
                .az = std.math.atan2(dx, dz),
                .el = if (r > 0.0) std.math.asin(std.math.clamp(dy / r, -1.0, 1.0)) else 0.0,
                .pole = flat <= 1e-6 * r,
            };
        }
    };
    var p0 = Polar.of(a);
    var p1 = Polar.of(b);
    // A camera sitting on its target has no direction to orbit from.
    if (p0.r < 1e-6 or p1.r < 1e-6) return lerpVec3(a.position, b.position, w);
    if (p0.pole) p0.az = p1.az;
    if (p1.pole) p1.az = p0.az;

    var d_az = p1.az - p0.az;
    if (d_az > std.math.pi + 1e-6) d_az -= 2.0 * std.math.pi;
    if (d_az < -std.math.pi + 1e-6) d_az += 2.0 * std.math.pi;

    const u: f64 = w;
    // Overshooting curves must not push the camera through its target.
    const r = @max(1e-3 * @min(p0.r, p1.r), p0.r + (p1.r - p0.r) * u);
    const az = p0.az + d_az * u;
    const el = p0.el + (p1.el - p0.el) * u;
    return .{
        @floatCast(@as(f64, target[0]) + r * @cos(el) * @sin(az)),
        @floatCast(@as(f64, target[1]) + r * @sin(el)),
        @floatCast(@as(f64, target[2]) + r * @cos(el) * @cos(az)),
    };
}

fn viewDepthToPlaneUv(pos: [3]f32, target: [3]f32, uv: [2]f32, plane_w: f32, plane_h: f32, model_opt: ?cam_mod.Mat4) f32 {
    const local_pt = cam_mod.planePointFromUv(uv, plane_w, plane_h);
    const pt = if (model_opt) |m| cam_mod.transformPoint(m, local_pt) else local_pt;
    const fwd = cam_mod.normalize(cam_mod.sub(target, pos));
    const view_z = cam_mod.dot(cam_mod.sub(pt, pos), fwd);
    return @max(0.05, view_z);
}

const ResolvedFocus = struct {
    /// Object that `uv` is measured on (`null` = the legacy plane at the origin).
    obj_idx: ?usize,
    /// True once a `focus_object` has been named, so the target tracks moving objects.
    named: bool = false,
    /// Focus point; `null` means `dist` is an explicit distance.
    uv: ?[2]f32,
    dist: f32,

    fn setObject(self: *ResolvedFocus, idx: usize) void {
        // A point on another object means nothing here, so start from the new object's centre.
        if (self.obj_idx != idx or self.uv == null) self.uv = .{ 0.5, 0.5 };
        self.obj_idx = idx;
        self.named = true;
    }
};

/// Object that un-named focus points and the screen bounce refer to: the first one in the 3D scene.
pub fn primaryFocusObject(s: *const stage_mod.Stage) ?usize {
    const objs = s.objects orelse return null;
    for (objs, 0..) |*obj, i| {
        if (obj.effectiveSpace() == .world) return i;
    }
    return null;
}

/// Resolve the carried-forward focus spec at keyframe `idx` so segment boundaries never pop
/// when keyframes mix `focus_object`, `focus_point_uv`, `focus_distance_m`, and omitted overrides.
/// Within one keyframe an explicit distance wins, but the named object stays current for later
/// `focus_point_uv` overrides.
fn resolveKeyframeFocus(s: *const stage_mod.Stage, idx: usize, primary_idx: ?usize) ResolvedFocus {
    var cur = ResolvedFocus{
        .obj_idx = primary_idx,
        .uv = s.lens.focus_point_uv,
        .dist = s.lens.focus_distance_m,
    };
    if (s.lens.focus_object) |id| {
        if (s.findObjectIndex(id)) |oi| {
            cur.setObject(oi);
            if (s.lens.focus_point_uv) |uv| cur.uv = uv;
        }
    }
    for (s.keyframes[0 .. idx + 1]) |*kf| {
        const ov = kf.overrides orelse continue;
        if (ov.focus_object) |id| {
            if (s.findObjectIndex(id)) |oi| cur.setObject(oi);
        }
        if (ov.focus_distance_m) |d| {
            cur.uv = null;
            cur.dist = d;
        } else if (ov.focus_point_uv) |uv| {
            cur.uv = uv;
        }
    }
    return cur;
}

/// Source texture aspect of object `idx`. `object_aspects` is exact (loaded media); without it only
/// the primary aspect is known, so other objects use it when they show the same source, then their
/// own `surface.virtual_resolution`, then the primary aspect.
fn objectTextureAspect(
    s: *const stage_mod.Stage,
    idx: usize,
    uv_rect: [4]f32,
    plane_aspect: f32,
    object_aspects: []const f32,
) f32 {
    if (idx == 0) return plane_aspect;
    if (idx < object_aspects.len) return object_aspects[idx];
    const objs = s.objects.?;
    const same_source = objs[0].states.len > 0 and objs[idx].states.len > 0 and
        std.mem.eql(u8, objs[0].states[0].source, objs[idx].states[0].source);
    if (!same_source and stage_mod.isFullUvRect(uv_rect)) {
        if (objs[idx].surface) |ov| {
            if (ov.virtual_resolution) |vr| {
                return @as(f32, @floatFromInt(vr[0])) / @max(1.0, @as(f32, @floatFromInt(vr[1])));
            }
        }
    }
    return plane_aspect;
}

/// View depth of point `uv` on object `obj_idx` as posed and cropped at `obj_time_sec`.
pub fn focusDepthAt(
    s: *const stage_mod.Stage,
    obj_idx: ?usize,
    uv: [2]f32,
    cam_pos: [3]f32,
    cam_target: [3]f32,
    obj_time_sec: f64,
    plane_aspect: f32,
    object_aspects: []const f32,
) f32 {
    const idx = obj_idx orelse {
        const plane_w = s.stage.plane_width_m;
        return viewDepthToPlaneUv(cam_pos, cam_target, uv, plane_w, plane_w / @max(0.1, plane_aspect), null);
    };
    const obj = &s.objects.?[idx];
    const oe = evaluateObject(obj, obj_time_sec);
    const tex_aspect = objectTextureAspect(s, idx, oe.uv_rect, plane_aspect, object_aspects);
    const plane_w = obj.effectivePlaneWidth(s.stage);
    const plane_h = plane_w / stage_mod.croppedAspect(@max(0.1, tex_aspect), oe.uv_rect);
    return viewDepthToPlaneUv(cam_pos, cam_target, uv, plane_w, plane_h, oe.model);
}

fn focalLengthForKeyframe(s: *const stage_mod.Stage, kf: stage_mod.Keyframe) f32 {
    if (kf.camera.fov_deg) |fov_deg| {
        const clamped = std.math.clamp(fov_deg, 8.0, 110.0);
        const rad = clamped * (std.math.pi / 180.0);
        return cam_mod.SENSOR_HEIGHT_MM / (2.0 * @tan(rad * 0.5));
    }
    return s.lens.focal_length_mm;
}

/// `evaluateWithAspects` for callers that only know the primary source aspect. Exact unless
/// `focus_object` names an object whose source aspect differs (see `objectTextureAspect`).
pub fn evaluate(
    s: *const stage_mod.Stage,
    time_sec: f64,
    frame_index: u64,
    plane_aspect: f32,
) EvaluatedFrame {
    return evaluateWithAspects(s, time_sec, frame_index, plane_aspect, &.{});
}

/// Evaluates camera, lens, look and state at `time_sec`. `plane_aspect` is the primary source's
/// width/height; `object_aspects[i]` is the same for `s.objects[i]` (`SceneMediaSet.object_aspects`).
pub fn evaluateWithAspects(
    s: *const stage_mod.Stage,
    time_sec: f64,
    frame_index: u64,
    plane_aspect: f32,
    object_aspects: []const f32,
) EvaluatedFrame {
    return evaluateWithOptions(s, time_sec, frame_index, plane_aspect, object_aspects, .{});
}

/// The directed move without handheld drift. Use it for audio rides, motion measurements and
/// anything that writes the current view back into a keyframe.
pub fn evaluateForTelemetry(
    s: *const stage_mod.Stage,
    time_sec: f64,
    plane_aspect: f32,
    object_aspects: []const f32,
) EvaluatedFrame {
    return evaluateWithOptions(s, time_sec, 0, plane_aspect, object_aspects, .{ .apply_handheld = false });
}

pub const EvalOptions = struct {
    /// Add `lens.handheld_amount` drift to the camera.
    apply_handheld: bool = true,
};

pub fn evaluateWithOptions(
    s: *const stage_mod.Stage,
    time_sec: f64,
    frame_index: u64,
    plane_aspect: f32,
    object_aspects: []const f32,
    opts: EvalOptions,
) EvaluatedFrame {
    // 1. Keyframe camera & overrides interpolation
    const kfs = s.keyframes;
    var has_any_cut = false;
    for (1..kfs.len) |i| {
        if (isHardCutKeyframe(kfs, i)) {
            has_any_cut = true;
            break;
        }
    }

    var k0_idx: usize = 0;
    var k1_idx: usize = 0;
    if (kfs.len == 1 or time_sec < kfs[0].t_sec) {
        k0_idx = 0;
        k1_idx = 0;
    } else if (time_sec >= kfs[kfs.len - 1].t_sec) {
        k0_idx = kfs.len - 1;
        k1_idx = kfs.len - 1;
    } else if (has_any_cut) {
        // Right-continuous interval lookup: at exact t == kf.t_sec (including same-time pairs),
        // the last keyframe at t_sec owns the boundary so hard cuts land on the exact frame.
        var last_le: usize = 0;
        for (kfs, 0..) |kf, i| {
            if (kf.t_sec <= time_sec) last_le = i else break;
        }
        k0_idx = last_le;
        k1_idx = if (last_le + 1 < kfs.len) last_le + 1 else last_le;
    } else {
        // Cut-free stages retain exact historical inclusive lookup for bit-identical evaluation.
        if (time_sec <= kfs[0].t_sec) {
            k0_idx = 0;
            k1_idx = 0;
        } else {
            for (0..kfs.len - 1) |i| {
                if (time_sec >= kfs[i].t_sec and time_sec <= kfs[i + 1].t_sec) {
                    k0_idx = i;
                    k1_idx = i + 1;
                    break;
                }
            }
        }
    }

    const kf0 = kfs[k0_idx];
    const kf1 = kfs[k1_idx];
    const span = kf1.t_sec - kf0.t_sec;
    const raw_u: f64 = if (span > 1e-9) (time_sec - kf0.t_sec) / span else 0.0;
    const ease_kind = stage_mod.EasingKind.fromString(kf1.easing) catch .ease_in_out;
    const w: f32 = if (ease_kind == .hold)
        (if (time_sec >= kf1.t_sec and k1_idx != k0_idx) @as(f32, 1.0) else @as(f32, 0.0))
    else
        @floatCast(evalEasing(ease_kind, kf1.bezier, raw_u));

    const through = k1_idx != k0_idx and isThroughSegment(kfs, k1_idx);
    var target = if (through)
        throughPoint(kfs, k1_idx, raw_u, .target)
    else
        lerpVec3(kf0.camera.target, kf1.camera.target, w);
    var pos = if (through)
        throughPoint(kfs, k1_idx, raw_u, .position)
    else if ((kf1.camera.arc orelse false) and ease_kind != .hold)
        arcPosition(&kf0.camera, &kf1.camera, target, w)
    else
        lerpVec3(kf0.camera.position, kf1.camera.position, w);
    var roll = lerpF32(kf0.camera.roll_deg, kf1.camera.roll_deg, w);
    const focal_mm = lerpF32(focalLengthForKeyframe(s, kf0), focalLengthForKeyframe(s, kf1), w);
    // Before focus, so a focus point stays sharp while the camera drifts.
    if (opts.apply_handheld) applyHandheld(s, time_sec, &pos, &target, &roll);

    // Base stage -> named look -> keyframe overrides
    const ov0 = s.effectiveOverrides(&kf0);
    const ov1 = s.effectiveOverrides(&kf1);

    const ap0 = ov0.aperture_fstop orelse s.lens.aperture_fstop;
    const ap1 = ov1.aperture_fstop orelse s.lens.aperture_fstop;
    const aperture = lerpF32(ap0, ap1, w);

    const ev0 = ov0.exposure_ev orelse s.film.exposure_ev;
    const ev1 = ov1.exposure_ev orelse s.film.exposure_ev;
    const exposure = lerpF32(ev0, ev1, w);

    const lp_int0 = ov0.light_pool_intensity orelse s.surface.light_pool_intensity;
    const lp_int1 = ov1.light_pool_intensity orelse s.surface.light_pool_intensity;
    const lp_int = lerpF32(lp_int0, lp_int1, w);

    const lp_pos0 = ov0.light_pool_pos orelse s.surface.light_pool_pos;
    const lp_pos1 = ov1.light_pool_pos orelse s.surface.light_pool_pos;
    const lp_pos = lerpVec3(lp_pos0, lp_pos1, w);

    const lp_col0 = ov0.light_pool_color orelse s.surface.light_pool_color;
    const lp_col1 = ov1.light_pool_color orelse s.surface.light_pool_color;
    var lp_col: [3]f32 = undefined;
    for (&lp_col, lp_col0, lp_col1) |*c, a, b| c.* = lerpFloored(a, b, w, 0.0);

    const lp_spr0 = ov0.light_pool_spread orelse s.surface.light_pool_spread;
    const lp_spr1 = ov1.light_pool_spread orelse s.surface.light_pool_spread;
    var lp_spr: [2]f32 = undefined;
    for (&lp_spr, lp_spr0, lp_spr1) |*c, a, b| c.* = lerpFloored(a, b, w, 1e-3);

    const bg_col = lerpVec3(
        ov0.background_color orelse s.stage.background_color,
        ov1.background_color orelse s.stage.background_color,
        w,
    );
    const cyc_in = lerpVec3(
        ov0.cyclorama_inner orelse s.stage.cyclorama_inner,
        ov1.cyclorama_inner orelse s.stage.cyclorama_inner,
        w,
    );
    const cyc_out = lerpVec3(
        ov0.cyclorama_outer orelse s.stage.cyclorama_outer,
        ov1.cyclorama_outer orelse s.stage.cyclorama_outer,
        w,
    );
    const bloom_int = lerpF32(
        ov0.bloom_intensity orelse s.film.bloom_intensity,
        ov1.bloom_intensity orelse s.film.bloom_intensity,
        w,
    );
    const subpx_str = lerpF32(
        ov0.subpixel_strength orelse s.surface.subpixel_strength,
        ov1.subpixel_strength orelse s.surface.subpixel_strength,
        w,
    );
    const glass_refl = lerpF32(
        ov0.glass_reflectivity orelse s.surface.glass_reflectivity,
        ov1.glass_reflectivity orelse s.surface.glass_reflectivity,
        w,
    );
    const chrom_ab = lerpF32(
        ov0.chromatic_aberration orelse s.film.chromatic_aberration,
        ov1.chromatic_aberration orelse s.film.chromatic_aberration,
        w,
    );
    const axial_ca = lerpF32(
        ov0.axial_ca orelse s.film.axial_ca,
        ov1.axial_ca orelse s.film.axial_ca,
        w,
    );

    // Continuous carried-forward focus resolution (zero pops across mixed uv/dist/default keyframes)
    const primary_idx = primaryFocusObject(s);
    const rf0 = resolveKeyframeFocus(s, k0_idx, primary_idx);
    const rf1 = resolveKeyframeFocus(s, k1_idx, primary_idx);
    const w_f = if (focusWindowFor(s, &kf1) == null) w else focusWeight(s, &kf1, raw_u);
    const diopter = s.lens.effectiveFocusInterp() == .diopter;
    const focus_dist: f32 = blk: {
        if (rf0.uv) |uv0| {
            if (rf1.uv) |uv1| {
                // Dioptre pulls blend the two depths below, even along one panel.
                if (rf0.obj_idx == rf1.obj_idx and !diopter) {
                    const uv = [2]f32{ lerpF32(uv0[0], uv1[0], w_f), lerpF32(uv0[1], uv1[1], w_f) };
                    break :blk focusDepthAt(s, rf0.obj_idx, uv, pos, target, time_sec, plane_aspect, object_aspects);
                }
            }
        }
        // Rack between two different targets. A named object is tracked where it is now; an
        // un-named point keeps its depth at the keyframe (unchanged since v0.3).
        const d0 = if (rf0.uv) |uv0|
            (if (rf0.named or rf1.uv != null)
                focusDepthAt(s, rf0.obj_idx, uv0, pos, target, time_sec, plane_aspect, object_aspects)
            else
                focusDepthAt(s, rf0.obj_idx, uv0, kf0.camera.position, kf0.camera.target, kf0.t_sec, plane_aspect, object_aspects))
        else
            rf0.dist;
        const d1 = if (rf1.uv) |uv1|
            (if (rf1.named or rf0.uv != null)
                focusDepthAt(s, rf1.obj_idx, uv1, pos, target, time_sec, plane_aspect, object_aspects)
            else
                focusDepthAt(s, rf1.obj_idx, uv1, kf1.camera.position, kf1.camera.target, kf1.t_sec, plane_aspect, object_aspects))
        else
            rf1.dist;
        break :blk if (diopter) lerpDiopter(d0, d1, w_f) else lerpF32(d0, d1, w_f);
    };

    // 2. Active UI state & crossfade transition (primary object states if root `states` is empty)
    const st_eval = evaluateStates(s.primaryStates(), time_sec);

    return .{
        .frame_index = frame_index,
        .time_sec = time_sec,
        .camera_pos = pos,
        .camera_target = target,
        .roll_deg = roll,
        .focal_length_mm = focal_mm,
        .aperture_fstop = aperture,
        .focus_distance_m = focus_dist,
        .exposure_ev = exposure,
        .light_pool_intensity = lp_int,
        .light_pool_pos = lp_pos,
        .light_pool_color = lp_col,
        .light_pool_spread = lp_spr,
        .background_color = bg_col,
        .cyclorama_inner = cyc_in,
        .cyclorama_outer = cyc_out,
        .bloom_intensity = bloom_int,
        .subpixel_strength = subpx_str,
        .glass_reflectivity = glass_refl,
        .chromatic_aberration = chrom_ab,
        .axial_ca = axial_ca,
        .curr_state_idx = st_eval.curr_state_idx,
        .next_state_idx = st_eval.next_state_idx,
        .transition_mix = st_eval.transition_mix,
    };
}
