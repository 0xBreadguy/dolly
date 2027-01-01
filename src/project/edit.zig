//! Keyframe edits for the studio: the operations behind "change a value at the playhead",
//! "+ Key", duplicate, delete and retime. Every function leaves `session.current` valid and
//! owned by the session's arena, marks it dirty, and never writes to disk itself.
//!
//! Callers record an undo checkpoint (`session.checkpoint`) before calling in.
const std = @import("std");
const stage_mod = @import("stage.zig");
const timeline_mod = @import("timeline.zig");
const watcher_mod = @import("watcher.zig");
const cam_mod = @import("../renderer/camera.zig");

const Keyframe = stage_mod.Keyframe;
const Session = watcher_mod.StageSession;

/// Settings a keyframe can override, which is what makes them change over time.
pub const AnimField = enum {
    aperture,
    focus,
    exposure,
    light_pool,
};

pub const SetResult = struct {
    key_index: usize,
    /// True when no keyframe existed at that time and one was added to hold the value.
    inserted: bool,
};

/// True when at least one keyframe overrides `field`, so the setting varies along the timeline.
pub fn isAnimated(s: *const stage_mod.Stage, field: AnimField) bool {
    for (s.keyframes) |kf| {
        const ov = kf.overrides orelse continue;
        switch (field) {
            .aperture => if (ov.aperture_fstop != null) return true,
            .focus => if (ov.focus_distance_m != null or ov.focus_point_uv != null) return true,
            .exposure => if (ov.exposure_ev != null) return true,
            .light_pool => if (ov.light_pool_intensity != null) return true,
        }
    }
    return false;
}

/// True when the keyframe at `idx` itself carries a value for `field`.
pub fn keyHasValue(s: *const stage_mod.Stage, idx: usize, field: AnimField) bool {
    if (idx >= s.keyframes.len) return false;
    const ov = s.keyframes[idx].overrides orelse return false;
    return switch (field) {
        .aperture => ov.aperture_fstop != null,
        .focus => ov.focus_distance_m != null or ov.focus_point_uv != null,
        .exposure => ov.exposure_ev != null,
        .light_pool => ov.light_pool_intensity != null,
    };
}

/// Half a frame: a playhead this close to a keyframe counts as being on it.
pub fn keyTolerance(s: *const stage_mod.Stage) f64 {
    return 0.5 / @as(f64, @floatFromInt(@max(@as(u32, 1), s.meta.fps))) + 1e-6;
}

pub fn keyIndexAt(s: *const stage_mod.Stage, t_sec: f64) ?usize {
    const tol = keyTolerance(s);
    for (s.keyframes, 0..) |kf, i| {
        if (@abs(kf.t_sec - t_sec) <= tol) return i;
    }
    return null;
}

/// Index of the nearest keyframe strictly before (`dir < 0`) or after (`dir > 0`) `t_sec`.
pub fn neighbourKey(s: *const stage_mod.Stage, t_sec: f64, dir: i8) ?usize {
    const tol = keyTolerance(s);
    if (dir < 0) {
        var i = s.keyframes.len;
        while (i > 0) {
            i -= 1;
            if (s.keyframes[i].t_sec < t_sec - tol) return i;
        }
        return null;
    }
    for (s.keyframes, 0..) |kf, i| {
        if (kf.t_sec > t_sec + tol) return i;
    }
    return null;
}

/// Snaps `t_sec` to the project's frame grid and clamps it inside the film.
pub fn snapToFrame(s: *const stage_mod.Stage, t_sec: f64) f64 {
    const fps: f64 = @floatFromInt(@max(@as(u32, 1), s.meta.fps));
    const snapped = @round(t_sec * fps) / fps;
    return std.math.clamp(snapped, 0.0, s.meta.duration_sec);
}

/// Swaps in an edited keyframe list and re-homes the stage so the list may be freed afterwards.
fn commitKeyframes(session: *Session, next: []const Keyframe) !void {
    const prev = session.current.keyframes;
    session.current.keyframes = next;
    session.rebuild() catch |err| {
        session.current.keyframes = prev;
        return err;
    };
    session.markDirty();
}

fn uniqueKeyId(allocator: std.mem.Allocator, kfs: []const Keyframe) ![]u8 {
    var n: usize = kfs.len + 1;
    while (true) : (n += 1) {
        const candidate = try std.fmt.allocPrint(allocator, "key_{d}", .{n});
        var taken = false;
        for (kfs) |kf| {
            if (std.mem.eql(u8, kf.id, candidate)) {
                taken = true;
                break;
            }
        }
        if (!taken) return candidate;
        allocator.free(candidate);
    }
}

/// Builds a keyframe that reproduces exactly what the film shows at `t_sec`, so adding it
/// changes nothing at that instant.
fn captureKeyframe(s: *const stage_mod.Stage, t_sec: f64, plane_aspect: f32, id: []const u8) Keyframe {
    const ev = timeline_mod.evaluate(s, t_sec, 0, plane_aspect);
    const next_idx = neighbourKey(s, t_sec, 1);
    const prev_idx = neighbourKey(s, t_sec, -1);

    var any_fov = false;
    for (s.keyframes) |kf| {
        if (kf.camera.fov_deg != null) any_fov = true;
    }
    const fov: ?f32 = if (any_fov)
        2.0 * std.math.atan(cam_mod.SENSOR_HEIGHT_MM / (2.0 * @max(1.0, ev.focal_length_mm))) * (180.0 / std.math.pi)
    else
        null;

    var ov = stage_mod.KeyframeOverrides{};
    var has_ov = false;
    if (isAnimated(s, .aperture)) {
        ov.aperture_fstop = ev.aperture_fstop;
        has_ov = true;
    }
    if (isAnimated(s, .focus)) {
        ov.focus_distance_m = ev.focus_distance_m;
        has_ov = true;
    }
    if (isAnimated(s, .exposure)) {
        ov.exposure_ev = ev.exposure_ev;
        has_ov = true;
    }
    if (isAnimated(s, .light_pool)) {
        ov.light_pool_intensity = ev.light_pool_intensity;
        ov.light_pool_pos = ev.light_pool_pos;
        has_ov = true;
    }
    var any_bg = false;
    var any_cyc_in = false;
    var any_cyc_out = false;
    var any_bloom = false;
    var any_subpx = false;
    var any_glass = false;
    var any_ca = false;
    var any_axial = false;
    for (s.keyframes) |kf| {
        const kov = kf.overrides orelse continue;
        if (kov.background_color != null) any_bg = true;
        if (kov.cyclorama_inner != null) any_cyc_in = true;
        if (kov.cyclorama_outer != null) any_cyc_out = true;
        if (kov.bloom_intensity != null) any_bloom = true;
        if (kov.subpixel_strength != null) any_subpx = true;
        if (kov.glass_reflectivity != null) any_glass = true;
        if (kov.chromatic_aberration != null) any_ca = true;
        if (kov.axial_ca != null) any_axial = true;
    }
    if (any_bg) {
        ov.background_color = ev.background_color;
        has_ov = true;
    }
    if (any_cyc_in) {
        ov.cyclorama_inner = ev.cyclorama_inner;
        has_ov = true;
    }
    if (any_cyc_out) {
        ov.cyclorama_outer = ev.cyclorama_outer;
        has_ov = true;
    }
    if (any_bloom) {
        ov.bloom_intensity = ev.bloom_intensity;
        has_ov = true;
    }
    if (any_subpx) {
        ov.subpixel_strength = ev.subpixel_strength;
        has_ov = true;
    }
    if (any_glass) {
        ov.glass_reflectivity = ev.glass_reflectivity;
        has_ov = true;
    }
    if (any_ca) {
        ov.chromatic_aberration = ev.chromatic_aberration;
        has_ov = true;
    }
    if (any_axial) {
        ov.axial_ca = ev.axial_ca;
        has_ov = true;
    }

    // The easing on a keyframe shapes the move that arrives at it. Borrow the next keyframe's
    // so the second half of a split move keeps its character.
    const src_idx = next_idx orelse prev_idx;
    const easing: []const u8 = if (src_idx) |i| s.keyframes[i].easing else "ease_in_out";
    const bezier: ?[4]f32 = if (next_idx) |i| s.keyframes[i].bezier else null;

    return .{
        .id = id,
        .t_sec = t_sec,
        .easing = easing,
        .bezier = bezier,
        .camera = .{
            .position = ev.camera_pos,
            .target = ev.camera_target,
            .roll_deg = ev.roll_deg,
            .fov_deg = fov,
        },
        .overrides = if (has_ov) ov else null,
    };
}

/// Adds a keyframe at `t_sec` holding the current view. Returns the index of the keyframe at
/// that time, which is the existing one when the playhead already sits on a keyframe.
pub fn insertKeyAt(session: *Session, t_sec_in: f64) !usize {
    const s = &session.current;
    const t_sec = snapToFrame(s, t_sec_in);
    if (keyIndexAt(s, t_sec)) |existing| return existing;

    const a = session.allocator;
    const id = try uniqueKeyId(a, s.keyframes);
    defer a.free(id);

    var pos: usize = s.keyframes.len;
    for (s.keyframes, 0..) |kf, i| {
        if (kf.t_sec > t_sec) {
            pos = i;
            break;
        }
    }

    const next = try a.alloc(Keyframe, s.keyframes.len + 1);
    defer a.free(next);
    @memcpy(next[0..pos], s.keyframes[0..pos]);
    next[pos] = captureKeyframe(s, t_sec, session.plane_aspect, id);
    @memcpy(next[pos + 1 ..], s.keyframes[pos..]);

    try commitKeyframes(session, next);
    return pos;
}

/// Removes a keyframe. A film needs at least one, so the last keyframe cannot be deleted.
pub fn deleteKey(session: *Session, idx: usize) !void {
    const s = &session.current;
    if (idx >= s.keyframes.len) return error.NoSuchKeyframe;
    if (s.keyframes.len <= 1) return error.LastKeyframe;

    const a = session.allocator;
    const next = try a.alloc(Keyframe, s.keyframes.len - 1);
    defer a.free(next);
    @memcpy(next[0..idx], s.keyframes[0..idx]);
    @memcpy(next[idx..], s.keyframes[idx + 1 ..]);
    try commitKeyframes(session, next);
}

/// Copies a keyframe to the midpoint before the next one (or half a second later at the end
/// of the list). Returns the index of the copy.
pub fn duplicateKey(session: *Session, idx: usize) !usize {
    const s = &session.current;
    if (idx >= s.keyframes.len) return error.NoSuchKeyframe;
    const src = s.keyframes[idx];

    const raw_t: f64 = if (idx + 1 < s.keyframes.len)
        (src.t_sec + s.keyframes[idx + 1].t_sec) * 0.5
    else
        src.t_sec + 0.5;
    const t_sec = snapToFrame(s, raw_t);
    if (keyIndexAt(s, t_sec) != null) return error.NoRoomForKeyframe;

    const a = session.allocator;
    const id = try uniqueKeyId(a, s.keyframes);
    defer a.free(id);

    var pos: usize = s.keyframes.len;
    for (s.keyframes, 0..) |kf, i| {
        if (kf.t_sec > t_sec) {
            pos = i;
            break;
        }
    }

    var copy = src;
    copy.id = id;
    copy.t_sec = t_sec;

    const next = try a.alloc(Keyframe, s.keyframes.len + 1);
    defer a.free(next);
    @memcpy(next[0..pos], s.keyframes[0..pos]);
    next[pos] = copy;
    @memcpy(next[pos + 1 ..], s.keyframes[pos..]);
    try commitKeyframes(session, next);
    return pos;
}

/// Moves a keyframe in time. It stays between its neighbours, at least one frame from each,
/// so keyframes never swap order under the pointer.
pub fn moveKey(session: *Session, idx: usize, t_sec_in: f64) !void {
    const s = &session.current;
    if (idx >= s.keyframes.len) return error.NoSuchKeyframe;
    const frame = 1.0 / @as(f64, @floatFromInt(@max(@as(u32, 1), s.meta.fps)));
    const lo: f64 = if (idx > 0) s.keyframes[idx - 1].t_sec + frame else 0.0;
    const hi: f64 = if (idx + 1 < s.keyframes.len) s.keyframes[idx + 1].t_sec - frame else s.meta.duration_sec;
    if (hi < lo) return;
    const t_sec = std.math.clamp(snapToFrame(s, t_sec_in), lo, hi);
    if (@abs(t_sec - s.keyframes[idx].t_sec) < 1e-9) return;

    const a = session.allocator;
    const next = try a.dupe(Keyframe, s.keyframes);
    defer a.free(next);
    next[idx].t_sec = t_sec;
    try commitKeyframes(session, next);
}

pub const KeyPatch = union(enum) {
    easing: []const u8,
    position: struct { axis: usize, value: f32 },
    target: struct { axis: usize, value: f32 },
    roll_deg: f32,
    focus_uv: struct { axis: usize, value: f32 },
    aperture: f32,
    focus_distance: f32,
    focus_point: [2]f32,
    exposure: f32,
    light_pool: f32,
};

/// Changes one property of an existing keyframe.
pub fn patchKey(session: *Session, idx: usize, patch: KeyPatch) !void {
    const s = &session.current;
    if (idx >= s.keyframes.len) return error.NoSuchKeyframe;

    const a = session.allocator;
    const next = try a.dupe(Keyframe, s.keyframes);
    defer a.free(next);
    const kf = &next[idx];
    var ov = kf.overrides orelse stage_mod.KeyframeOverrides{};

    switch (patch) {
        .easing => |e| {
            _ = try stage_mod.EasingKind.fromString(e);
            kf.easing = e;
            kf.bezier = null;
        },
        .position => |p| kf.camera.position[@min(p.axis, 2)] = p.value,
        .target => |p| kf.camera.target[@min(p.axis, 2)] = p.value,
        .roll_deg => |r| kf.camera.roll_deg = r,
        .focus_uv => |p| {
            var uv = ov.focus_point_uv orelse s.lens.focus_point_uv orelse [2]f32{ 0.5, 0.5 };
            uv[@min(p.axis, 1)] = std.math.clamp(p.value, 0.0, 1.0);
            ov.focus_point_uv = uv;
            ov.focus_distance_m = null;
            kf.overrides = ov;
        },
        .aperture => |v| {
            ov.aperture_fstop = v;
            kf.overrides = ov;
        },
        .focus_distance => |v| {
            // A distance wins over a focus point when both are present, so drop the point.
            ov.focus_distance_m = v;
            ov.focus_point_uv = null;
            kf.overrides = ov;
        },
        .focus_point => |uv| {
            ov.focus_point_uv = uv;
            ov.focus_distance_m = null;
            kf.overrides = ov;
        },
        .exposure => |v| {
            ov.exposure_ev = v;
            kf.overrides = ov;
        },
        .light_pool => |v| {
            ov.light_pool_intensity = v;
            kf.overrides = ov;
        },
    }
    try commitKeyframes(session, next);
}

/// Records `value` for an animated setting at `t_sec`: it updates the keyframe there, or adds
/// one first when the playhead sits between keyframes. This is the rule After Effects, Resolve
/// and Final Cut Pro follow for a setting that already changes over time.
pub fn setAnimatedValue(session: *Session, field: AnimField, t_sec: f64, value: f32) !SetResult {
    const before = session.current.keyframes.len;
    const idx = try insertKeyAt(session, t_sec);
    const inserted = session.current.keyframes.len != before;
    try patchKey(session, idx, switch (field) {
        .aperture => .{ .aperture = value },
        .focus => .{ .focus_distance = value },
        .exposure => .{ .exposure = value },
        .light_pool => .{ .light_pool = value },
    });
    return .{ .key_index = idx, .inserted = inserted };
}

/// Click-to-focus on an animated focus: stores the clicked point on the keyframe at `t_sec`
/// (adding one if needed). Points off the screen plane are stored as a plain distance.
pub fn setAnimatedFocusPoint(session: *Session, t_sec: f64, uv: ?[2]f32, distance_m: f32) !SetResult {
    const before = session.current.keyframes.len;
    const idx = try insertKeyAt(session, t_sec);
    const inserted = session.current.keyframes.len != before;
    if (uv) |point| {
        try patchKey(session, idx, .{ .focus_point = point });
    } else {
        try patchKey(session, idx, .{ .focus_distance = distance_m });
    }
    return .{ .key_index = idx, .inserted = inserted };
}
