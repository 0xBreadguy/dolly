const std = @import("std");
const stage_mod = @import("../project/stage.zig");
const timeline_mod = @import("../project/timeline.zig");
const video_source = @import("../renderer/video_source.zig");
const wav_mod = @import("wav.zig");

/// Control-rate block size: 64 samples @ 48 kHz = 750 Hz exact control rate,
/// completely independent of picture `meta.fps`.
pub const CONTROL_BLOCK: usize = 64;
pub const CONTROL_RATE_HZ: f64 = wav_mod.SAMPLE_RATE_F64 / @as(f64, @floatFromInt(CONTROL_BLOCK));
pub const CONTROL_DT: f64 = 1.0 / CONTROL_RATE_HZ;

pub const RideParam = enum {
    lowpass_hz,
    highpass_hz,
    gain_db,
    pan,
    send,

    pub fn fromString(s: []const u8) !RideParam {
        if (std.mem.eql(u8, s, "lowpass_hz")) return .lowpass_hz;
        if (std.mem.eql(u8, s, "highpass_hz")) return .highpass_hz;
        if (std.mem.eql(u8, s, "gain_db")) return .gain_db;
        if (std.mem.eql(u8, s, "pan")) return .pan;
        if (std.mem.eql(u8, s, "send")) return .send;
        return error.InvalidRideParam;
    }
};

pub const RideSource = enum {
    camera_speed,
    camera_distance_m,
    lens_focus_distance_m,
    lens_aperture_fstop,
    state_transition_mix,

    pub fn fromString(s: []const u8) !RideSource {
        if (std.mem.eql(u8, s, "camera.speed")) return .camera_speed;
        if (std.mem.eql(u8, s, "camera.distance_m")) return .camera_distance_m;
        if (std.mem.eql(u8, s, "lens.focus_distance_m")) return .lens_focus_distance_m;
        if (std.mem.eql(u8, s, "lens.aperture_fstop")) return .lens_aperture_fstop;
        if (std.mem.eql(u8, s, "state.transition_mix")) return .state_transition_mix;
        return error.InvalidRideSource;
    }
};

pub const RideCurve = enum {
    lin,
    exp,
    db,

    pub fn fromString(s: []const u8) !RideCurve {
        if (std.mem.eql(u8, s, "lin")) return .lin;
        if (std.mem.eql(u8, s, "exp")) return .exp;
        if (std.mem.eql(u8, s, "db")) return .db;
        return error.InvalidRideCurve;
    }
};

pub const RideMode = enum {
    absolute,
    offset,

    pub fn fromString(s: []const u8) !RideMode {
        if (std.mem.eql(u8, s, "absolute")) return .absolute;
        if (std.mem.eql(u8, s, "offset")) return .offset;
        return error.InvalidRideMode;
    }
};

pub const SignalPercentiles = struct {
    min: f32 = 0.0,
    p50: f32 = 0.0,
    p90: f32 = 0.0,
    max: f32 = 0.0,
};

pub const TelemetryPercentiles = struct {
    camera_speed: SignalPercentiles = .{},
    camera_distance_m: SignalPercentiles = .{},
    focus_distance_m: SignalPercentiles = .{},
    aperture_fstop: SignalPercentiles = .{},
    transition_mix: SignalPercentiles = .{},
};

/// True when some focus target sits on an object other than `objects[0]`. Only then does camera
/// evaluation depend on the other objects' source aspects.
pub fn focusNeedsObjectAspects(s: *const stage_mod.Stage) bool {
    const objs = s.objects orelse return false;
    // Unnamed focus points use the first world-space object.
    if (objs.len > 0 and objs[0].effectiveSpace() == .screen) return true;
    if (s.lens.focus_object) |id| {
        if ((s.findObjectIndex(id) orelse 0) != 0) return true;
    }
    for (s.keyframes) |kf| {
        const ov = kf.overrides orelse continue;
        const id = ov.focus_object orelse continue;
        if ((s.findObjectIndex(id) orelse 0) != 0) return true;
    }
    return false;
}

/// Source width/height of every `s.objects[i]`, read from the files on disk without a GL context.
/// Equals `SceneMediaSet.object_aspects`, so headless audio and CPU-only hosts evaluate focus
/// exactly like export. Each distinct source is probed once. Caller frees the slice.
pub fn resolveObjectAspects(
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    s: *const stage_mod.Stage,
    plane_aspect: f32,
) ![]f32 {
    const objs = s.objects orelse return allocator.alloc(f32, 0);
    const out = try allocator.alloc(f32, objs.len);
    errdefer allocator.free(out);
    next: for (objs, 0..) |*obj, i| {
        out[i] = plane_aspect;
        if (i == 0 or obj.states.len == 0) continue;
        const src = obj.states[0].source;
        for (objs[0..i], 0..) |*prev, j| {
            if (prev.states.len > 0 and std.mem.eql(u8, prev.states[0].source, src)) {
                out[i] = out[j];
                continue :next;
            }
        }
        const full = try std.Io.Dir.path.join(allocator, &.{ project_dir, src });
        defer allocator.free(full);
        const probed = if (video_source.isVideoPath(src))
            video_source.probeVideoAspect(allocator, full)
        else
            timeline_mod.readPngAspect(full);
        if (probed) |asp| {
            out[i] = asp;
        } else if (obj.surface) |ov| {
            if (ov.virtual_resolution) |vr| {
                out[i] = @as(f32, @floatFromInt(vr[0])) / @max(1.0, @as(f32, @floatFromInt(vr[1])));
            }
        }
    }
    return out;
}

/// Precomputed 750 Hz camera/lens telemetry track over `[0, duration]` baked from `t = 0`.
pub const TelemetryTrack = struct {
    n_points: usize,
    camera_speed: []f32,
    camera_distance_m: []f32,
    focus_distance_m: []f32,
    aperture_fstop: []f32,
    transition_mix: []f32,
    percentiles: TelemetryPercentiles,

    pub fn bake(
        allocator: std.mem.Allocator,
        s: *const stage_mod.Stage,
        total_audio_samples: usize,
        plane_aspect: f32,
    ) !TelemetryTrack {
        return bakeWithAspects(allocator, s, total_audio_samples, plane_aspect, &.{});
    }

    /// `object_aspects` makes `lens.focus_distance_m` rides follow the focus plane export draws
    /// when focus sits on a secondary object (see `timeline.evaluateWithAspects`).
    pub fn bakeWithAspects(
        allocator: std.mem.Allocator,
        s: *const stage_mod.Stage,
        total_audio_samples: usize,
        plane_aspect: f32,
        object_aspects: []const f32,
    ) !TelemetryTrack {
        const n_blocks = (total_audio_samples + CONTROL_BLOCK - 1) / CONTROL_BLOCK;
        const n_points = n_blocks + 1;

        const speed = try allocator.alloc(f32, n_points);
        errdefer allocator.free(speed);
        const dist = try allocator.alloc(f32, n_points);
        errdefer allocator.free(dist);
        const focus = try allocator.alloc(f32, n_points);
        errdefer allocator.free(focus);
        const ap = try allocator.alloc(f32, n_points);
        errdefer allocator.free(ap);
        const mix = try allocator.alloc(f32, n_points);
        errdefer allocator.free(mix);

        for (0..n_points) |i| {
            const t = @as(f64, @floatFromInt(i * CONTROL_BLOCK)) / wav_mod.SAMPLE_RATE_F64;
            const tel = timeline_mod.telemetry(s, t, plane_aspect);
            speed[i] = tel.camera_speed;
            dist[i] = tel.camera_distance_m;
            // Of the telemetry signals, only focus depends on object aspects.
            focus[i] = if (object_aspects.len == 0)
                tel.focus_distance_m
            else
                timeline_mod.evaluateWithAspects(s, tel.time_sec, 0, plane_aspect, object_aspects).focus_distance_m;
            ap[i] = tel.aperture_fstop;
            mix[i] = tel.transition_mix;
        }

        const pct = TelemetryPercentiles{
            .camera_speed = try computePercentiles(allocator, speed),
            .camera_distance_m = try computePercentiles(allocator, dist),
            .focus_distance_m = try computePercentiles(allocator, focus),
            .aperture_fstop = try computePercentiles(allocator, ap),
            .transition_mix = try computePercentiles(allocator, mix),
        };

        return .{
            .n_points = n_points,
            .camera_speed = speed,
            .camera_distance_m = dist,
            .focus_distance_m = focus,
            .aperture_fstop = ap,
            .transition_mix = mix,
            .percentiles = pct,
        };
    }

    pub fn deinit(self: *TelemetryTrack, allocator: std.mem.Allocator) void {
        allocator.free(self.camera_speed);
        allocator.free(self.camera_distance_m);
        allocator.free(self.focus_distance_m);
        allocator.free(self.aperture_fstop);
        allocator.free(self.transition_mix);
        self.n_points = 0;
    }

    pub fn series(self: *const TelemetryTrack, src: RideSource) []const f32 {
        return switch (src) {
            .camera_speed => self.camera_speed,
            .camera_distance_m => self.camera_distance_m,
            .lens_focus_distance_m => self.focus_distance_m,
            .lens_aperture_fstop => self.aperture_fstop,
            .state_transition_mix => self.transition_mix,
        };
    }
};

pub const BakedRide = struct {
    param: RideParam,
    param_name: []const u8,
    from_name: []const u8,
    mode: RideMode = .absolute,
    mode_name: []const u8 = "absolute",
    enabled: bool,
    overrides_base: bool = false,
    values: []f32,
    min_val: f32,
    max_val: f32,
    pct_clamped: f32,

    pub fn deinit(self: *BakedRide, allocator: std.mem.Allocator) void {
        allocator.free(self.values);
        self.values = &.{};
    }

    /// Linearly interpolates the 750 Hz baked ride table at exact audio sample index `sample_idx`,
    /// eliminating control-rate staircasing and zipper noise.
    pub inline fn sampleAt(self: *const BakedRide, sample_idx: usize) f64 {
        const blk = sample_idx / CONTROL_BLOCK;
        const rem = sample_idx % CONTROL_BLOCK;
        if (blk + 1 >= self.values.len) {
            return @as(f64, self.values[self.values.len - 1]);
        }
        const frac = @as(f64, @floatFromInt(rem)) / @as(f64, @floatFromInt(CONTROL_BLOCK));
        const a: f64 = self.values[blk];
        const b: f64 = self.values[blk + 1];
        return a + (b - a) * frac;
    }
};

/// Bakes one camera-ride automation curve deterministically from `t = 0`:
/// 1. Normalizes raw telemetry `x` against `in: [lo, hi]` and tracks clamping.
/// 2. Smooths in normalized `[0, 1]` space via an asymmetric one-pole follower (`attack_sec` up,
///    `release_sec` down, defined as 10–90% step times with `tau = t / ln(9)`).
/// 3. Maps the smoothed normalized value into `out: [lo, hi]` using `lin`, `exp` (log-Hz), or `db`.
pub fn bakeRide(
    allocator: std.mem.Allocator,
    track: *const TelemetryTrack,
    spec: stage_mod.AudioRide,
) !BakedRide {
    return bakeRideForStem(allocator, track, spec, null);
}

/// Bakes one camera-ride automation curve for an optional `stem`, applying `mode: "offset"`
/// relative to the stem's base value (additive for gain_db/pan/send and linear Hz filters;
/// multiplicative ratio for `curve: "exp"` Hz filters) and flagging `"absolute"` rides that
/// shadow a non-default base value on the stem.
pub fn bakeRideForStem(
    allocator: std.mem.Allocator,
    track: *const TelemetryTrack,
    spec: stage_mod.AudioRide,
    stem: ?*const stage_mod.AudioStem,
) !BakedRide {
    const param = try RideParam.fromString(spec.param);
    const src = try RideSource.fromString(spec.from);
    const mode_name = spec.effectiveMode();
    const mode = try RideMode.fromString(mode_name);
    const curve = try RideCurve.fromString(spec.curve);
    const raw = track.series(src);
    const values = try allocator.alloc(f32, raw.len);
    errdefer allocator.free(values);

    const overrides_base: bool = if (stem) |st| blk: {
        if (!spec.enabled or mode != .absolute) break :blk false;
        break :blk switch (param) {
            .gain_db => @abs(st.gain_db) > 1e-4,
            .pan => @abs(st.pan) > 1e-4,
            .send => @abs(st.send) > 1e-4,
            .highpass_hz => st.highpass_hz != null,
            .lowpass_hz => st.lowpass_hz != null,
        };
    } else false;

    const in_lo: f64 = spec.in[0];
    const in_hi: f64 = spec.in[1];
    const in_span = in_hi - in_lo;
    const out_lo: f64 = spec.out[0];
    const out_hi: f64 = spec.out[1];

    // 10% -> 90% step time corresponds to ln(9) ≈ 2.1972245773362196 time constants
    const LN9: f64 = 2.1972245773362196;
    const tau_atk = @max(1e-4, @as(f64, spec.attack_sec) / LN9);
    const tau_rel = @max(1e-4, @as(f64, spec.release_sec) / LN9);
    const alpha_atk = 1.0 - @exp(-CONTROL_DT / tau_atk);
    const alpha_rel = 1.0 - @exp(-CONTROL_DT / tau_rel);

    var y: f64 = 0.0;
    var clamped_count: usize = 0;
    var min_v: f64 = std.math.inf(f64);
    var max_v: f64 = -std.math.inf(f64);

    for (raw, 0..) |x_f32, i| {
        const x: f64 = x_f32;
        const norm_unclamped: f64 = if (@abs(in_span) > 1e-9) (x - in_lo) / in_span else 0.0;
        if (norm_unclamped < 0.0 or norm_unclamped > 1.0) clamped_count += 1;
        const norm = std.math.clamp(norm_unclamped, 0.0, 1.0);

        if (i == 0) {
            y = norm;
        } else {
            const alpha = if (norm >= y) alpha_atk else alpha_rel;
            y += (norm - y) * alpha;
        }

        const raw_mapped: f64 = switch (curve) {
            .lin, .db => out_lo + (out_hi - out_lo) * y,
            .exp => out_lo * std.math.pow(f64, out_hi / out_lo, y),
        };
        const mapped: f64 = if (mode == .offset and stem != null) blk: {
            const st = stem.?;
            break :blk switch (param) {
                .gain_db => @as(f64, st.gain_db) + raw_mapped,
                .pan => std.math.clamp(@as(f64, st.pan) + raw_mapped, -1.0, 1.0),
                .send => std.math.clamp(@as(f64, st.send) + raw_mapped, 0.0, 2.0),
                .lowpass_hz => {
                    const base: f64 = st.lowpass_hz orelse 20_000.0;
                    const eff = if (curve == .exp) base * raw_mapped else base + raw_mapped;
                    break :blk std.math.clamp(eff, 20.0, 20_000.0);
                },
                .highpass_hz => {
                    const base: f64 = st.highpass_hz orelse 20.0;
                    const eff = if (curve == .exp) base * raw_mapped else base + raw_mapped;
                    break :blk std.math.clamp(eff, 20.0, 20_000.0);
                },
            };
        } else raw_mapped;

        values[i] = @floatCast(mapped);
        if (mapped < min_v) min_v = mapped;
        if (mapped > max_v) max_v = mapped;
    }

    const pct_clamped: f32 = if (raw.len > 0)
        @floatCast(100.0 * @as(f64, @floatFromInt(clamped_count)) / @as(f64, @floatFromInt(raw.len)))
    else
        0.0;

    return .{
        .param = param,
        .param_name = spec.param,
        .from_name = spec.from,
        .mode = mode,
        .mode_name = mode_name,
        .enabled = spec.enabled,
        .overrides_base = overrides_base,
        .values = values,
        .min_val = if (raw.len > 0) @floatCast(min_v) else 0.0,
        .max_val = if (raw.len > 0) @floatCast(max_v) else 0.0,
        .pct_clamped = pct_clamped,
    };
}

fn computePercentiles(allocator: std.mem.Allocator, data: []const f32) !SignalPercentiles {
    if (data.len == 0) return .{};
    const sorted = try allocator.dupe(f32, data);
    defer allocator.free(sorted);
    std.mem.sort(f32, sorted, {}, std.sort.asc(f32));
    const n = sorted.len;
    return .{
        .min = sorted[0],
        .p50 = sorted[(n - 1) / 2],
        .p90 = sorted[((n - 1) * 90) / 100],
        .max = sorted[n - 1],
    };
}
