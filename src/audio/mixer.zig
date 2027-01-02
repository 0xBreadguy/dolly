const std = @import("std");
const stage_mod = @import("../project/stage.zig");
const safe_fs = @import("../project/safe_fs.zig");
const timeline_mod = @import("../project/timeline.zig");
const wav_mod = @import("wav.zig");
const dsp_mod = @import("dsp.zig");
const mod_mod = @import("modulation.zig");
const sources_mod = @import("sources.zig");
const loudness_mod = @import("loudness.zig");

pub const StemBounce = struct {
    id: []const u8,
    label: []const u8,
    color: ?[]const u8,
    mute: bool,
    dry: wav_mod.StereoBuffer,
    rides: []mod_mod.BakedRide,
    hit_times_sec: []f64,

    pub fn deinit(self: *StemBounce, allocator: std.mem.Allocator) void {
        self.dry.deinit(allocator);
        for (self.rides) |*r| r.deinit(allocator);
        allocator.free(self.rides);
        allocator.free(self.hit_times_sec);
    }
};

pub const BounceResult = struct {
    master: wav_mod.StereoBuffer,
    pre_master: wav_mod.StereoBuffer,
    reverb_return: wav_mod.StereoBuffer,
    stems: []StemBounce,
    telemetry: mod_mod.TelemetryTrack,
    report: loudness_mod.AudioReport,

    pub fn deinit(self: *BounceResult, allocator: std.mem.Allocator) void {
        self.master.deinit(allocator);
        self.pre_master.deinit(allocator);
        self.reverb_return.deinit(allocator);
        for (self.stems) |*st| st.deinit(allocator);
        allocator.free(self.stems);
        self.telemetry.deinit(allocator);
        self.report.deinit(allocator);
    }
};

/// Single deterministic pure-CPU offline 48 kHz f32 bounce engine.
/// Handles both v0.2 multi-stem `stage.audio` and legacy v0.1 single-file `audio.path`.
pub fn bounce(
    allocator: std.mem.Allocator,
    s: *const stage_mod.Stage,
    project_dir: []const u8,
    plane_aspect_opt: ?f32,
    prev_report_path: ?[]const u8,
) !BounceResult {
    const total_samples = wav_mod.samplesForStage(s);

    // Resolve effective stem list + master + reverb config (upgrading legacy v0.1 single-bed in memory)
    const aud = s.audio orelse return error.NoAudioConfigured;
    var legacy_stem_storage: [1]stage_mod.AudioStem = undefined;
    var is_legacy = false;

    const stems_spec: []const stage_mod.AudioStem = if (aud.stems) |st| st else blk: {
        const p = aud.path orelse return error.InvalidAudioSpec;
        is_legacy = true;
        legacy_stem_storage[0] = .{
            .id = "bed",
            .label = "Bed",
            .color = "#8BB2D6",
            .source = .{ .wav = .{
                .path = p,
                .offset_sec = aud.legacyOffsetSec(),
            } },
            .gain_db = aud.legacyGainDb(),
        };
        break :blk legacy_stem_storage[0..1];
    };

    const master_cfg: stage_mod.AudioMaster = aud.master orelse if (is_legacy)
        stage_mod.AudioMaster{
            .normalize = false,
            .target_lufs = -16.0,
            .gain_db = 0.0,
            .ceiling_dbtp = -0.1,
            .highpass_hz = 0.0,
            .fade_out_sec = 0.0,
        }
    else
        stage_mod.AudioMaster{};

    // Cap total stereo f32 bounce memory (stems + reverb send/return + pre_master + master) to 1 GiB.
    const max_bounce_bytes: usize = 1024 * 1024 * 1024;
    const stereo_buf_bytes = std.math.mul(usize, total_samples, 2 * @sizeOf(f32)) catch return error.AudioMemoryBudgetExceeded;
    const est_total_bytes = std.math.mul(usize, stereo_buf_bytes, stems_spec.len + 4) catch return error.AudioMemoryBudgetExceeded;
    if (est_total_bytes > max_bounce_bytes) return error.AudioMemoryBudgetExceeded;

    const plane_aspect = plane_aspect_opt orelse timeline_mod.resolveProjectPlaneAspect(allocator, project_dir, s);

    // Probing sources can spawn `ffprobe`, so skip it when focus never leaves the primary object.
    const object_aspects: []const f32 = if (mod_mod.focusNeedsObjectAspects(s))
        try mod_mod.resolveObjectAspects(allocator, project_dir, s, plane_aspect)
    else
        &.{};
    defer allocator.free(object_aspects);

    var tel_track = try mod_mod.TelemetryTrack.bakeWithAspects(allocator, s, total_samples, plane_aspect, object_aspects);
    errdefer tel_track.deinit(allocator);

    var stem_bounces = try allocator.alloc(StemBounce, stems_spec.len);
    var built_stems: usize = 0;
    errdefer {
        for (stem_bounces[0..built_stems]) |*sb| sb.deinit(allocator);
        allocator.free(stem_bounces);
    }

    var reverb_send_bus = try wav_mod.StereoBuffer.initZero(allocator, total_samples);
    defer reverb_send_bus.deinit(allocator);
    var any_reverb_send = false;

    var pre_master = try wav_mod.StereoBuffer.initZero(allocator, total_samples);
    errdefer pre_master.deinit(allocator);

    // 1. Render every stem source -> fixed TPT-SVF + static EQ + gain/pan/send strip
    for (stems_spec, 0..) |st, si| {
        var rendered = try sources_mod.renderSource(allocator, s, project_dir, &st, total_samples, is_legacy);
        errdefer rendered.deinit(allocator);

        var baked_rides = try allocator.alloc(mod_mod.BakedRide, st.rides.len);
        var built_rides: usize = 0;
        errdefer {
            for (baked_rides[0..built_rides]) |*r| r.deinit(allocator);
            allocator.free(baked_rides);
        }
        for (st.rides, 0..) |rspec, ri| {
            baked_rides[ri] = try mod_mod.bakeRideForStem(allocator, &tel_track, rspec, &st);
            built_rides += 1;
        }

        // Identify enabled rides per target parameter (last enabled wins)
        var ride_lp: ?*const mod_mod.BakedRide = null;
        var ride_hp: ?*const mod_mod.BakedRide = null;
        var ride_gain: ?*const mod_mod.BakedRide = null;
        var ride_pan: ?*const mod_mod.BakedRide = null;
        var ride_send: ?*const mod_mod.BakedRide = null;
        for (baked_rides) |*br| {
            if (!br.enabled) continue;
            switch (br.param) {
                .lowpass_hz => ride_lp = br,
                .highpass_hz => ride_hp = br,
                .gain_db => ride_gain = br,
                .pan => ride_pan = br,
                .send => ride_send = br,
            }
        }

        const use_hp = (st.highpass_hz != null) or (ride_hp != null);
        const use_lp = (st.lowpass_hz != null) or (ride_lp != null);
        const base_hp: f64 = st.highpass_hz orelse 20.0;
        const base_lp: f64 = st.lowpass_hz orelse 20_000.0;
        const lp_q: f64 = st.lowpass_q;

        var hp_svf = dsp_mod.StereoSvf{};
        var lp_svf = dsp_mod.StereoSvf{};
        var eq_filters: [3]dsp_mod.StaticBiquad = .{ .{}, .{}, .{} };
        const eq_len = @min(st.eq.len, 3);
        for (0..eq_len) |ei| {
            eq_filters[ei] = dsp_mod.StaticBiquad.fromEqBand(st.eq[ei]);
        }

        var dry = try wav_mod.StereoBuffer.initZero(allocator, total_samples);
        errdefer dry.deinit(allocator);

        for (0..total_samples) |i| {
            var sl: f64 = rendered.buf.getL(i);
            var sr: f64 = rendered.buf.getR(i);

            if (use_hp) {
                const fc = if (ride_hp) |r| r.sampleAt(i) else base_hp;
                const y = hp_svf.process(sl, sr, fc, 0.7071, .highpass);
                sl = y[0];
                sr = y[1];
            }
            if (use_lp) {
                const fc = if (ride_lp) |r| r.sampleAt(i) else base_lp;
                const y = lp_svf.process(sl, sr, fc, lp_q, .lowpass);
                sl = y[0];
                sr = y[1];
            }
            for (0..eq_len) |ei| {
                const y = eq_filters[ei].processStereo(sl, sr);
                sl = y[0];
                sr = y[1];
            }

            const gain_db = if (ride_gain) |r| r.sampleAt(i) else @as(f64, st.gain_db);
            const g = dsp_mod.dbToLinear(gain_db);
            const pan = std.math.clamp(if (ride_pan) |r| r.sampleAt(i) else @as(f64, st.pan), -1.0, 1.0);
            // Constant-power balance pan (center = 1.0, 1.0)
            const angle = (pan + 1.0) * 0.25 * std.math.pi;
            const pan_l = @cos(angle) * std.math.sqrt2;
            const pan_r = @sin(angle) * std.math.sqrt2;

            const out_l: f32 = @floatCast(sl * g * pan_l);
            const out_r: f32 = @floatCast(sr * g * pan_r);
            dry.set(i, out_l, out_r);

            if (!st.mute) {
                pre_master.add(i, out_l, out_r);
                const send_amt = std.math.clamp(if (ride_send) |r| r.sampleAt(i) else @as(f64, st.send), 0.0, 2.0);
                if (send_amt > 1e-6) {
                    any_reverb_send = true;
                    reverb_send_bus.add(i, @floatCast(@as(f64, out_l) * send_amt), @floatCast(@as(f64, out_r) * send_amt));
                }
            }
        }

        rendered.buf.deinit(allocator);

        stem_bounces[si] = .{
            .id = st.id,
            .label = st.label orelse st.id,
            .color = st.color,
            .mute = st.mute,
            .dry = dry,
            .rides = baked_rides,
            .hit_times_sec = rendered.hit_times_sec,
        };
        built_stems += 1;
    }

    // 2. Single shared offline FFT convolution room bus
    var reverb_return = blk: {
        if (any_reverb_send) {
            const rev_cfg = aud.reverb orelse stage_mod.AudioReverb{};
            var ir = switch (rev_cfg.ir) {
                .noise => |ns| try dsp_mod.generateRoomIr(allocator, ns, s.meta.seed),
                .wav => |wp| b: {
                    const full = try std.Io.Dir.path.join(allocator, &.{ project_dir, wp });
                    defer allocator.free(full);
                    break :b try wav_mod.readWavStereo48k(allocator, full);
                },
            };
            defer ir.deinit(allocator);

            const conv = try dsp_mod.convolveStereo(allocator, &reverb_send_bus, &ir);
            const ret_gain: f32 = @floatCast(dsp_mod.dbToLinear(rev_cfg.return_db));
            for (conv.samples) |*v| v.* *= ret_gain;
            break :blk conv;
        } else {
            break :blk try wav_mod.StereoBuffer.initZero(allocator, total_samples);
        }
    };
    errdefer reverb_return.deinit(allocator);

    // Sum reverb return into pre_master (exact fixed summation order for stem-null invariant)
    for (0..total_samples) |i| {
        pre_master.add(i, reverb_return.getL(i), reverb_return.getR(i));
    }

    // 3. Master chain: HP -> 2-pass loudness normalize (or explicit gain_db) -> 4x true-peak limiter -> fade_out
    var master = try wav_mod.StereoBuffer.initZero(allocator, total_samples);
    errdefer master.deinit(allocator);
    @memcpy(master.samples, pre_master.samples);

    if (master_cfg.highpass_hz > 1.0) {
        var m_hp = dsp_mod.StereoSvf{};
        for (0..total_samples) |i| {
            const y = m_hp.process(master.getL(i), master.getR(i), master_cfg.highpass_hz, 0.7071, .highpass);
            master.set(i, @floatCast(y[0]), @floatCast(y[1]));
        }
    }

    if (master_cfg.normalize) {
        const cur_lufs = try loudness_mod.measureIntegratedLufsFast(allocator, &master);
        if (cur_lufs > -68.0) {
            const delta_db = std.math.clamp(@as(f64, master_cfg.target_lufs) - cur_lufs, -24.0, 24.0);
            const gain: f32 = @floatCast(dsp_mod.dbToLinear(delta_db + master_cfg.gain_db));
            for (master.samples) |*v| v.* *= gain;
        }
    } else if (@abs(master_cfg.gain_db) > 1e-4) {
        const gain: f32 = @floatCast(dsp_mod.dbToLinear(master_cfg.gain_db));
        for (master.samples) |*v| v.* *= gain;
    }

    // Apply fade-out before limiter or after limiter — applying before final true-peak measure guarantees clean zero end
    if (master_cfg.fade_out_sec > 1e-4) {
        const fade_n: usize = @min(total_samples, @as(usize, @intFromFloat(@round(@as(f64, master_cfg.fade_out_sec) * wav_mod.SAMPLE_RATE_F64))));
        if (fade_n > 0) {
            const start = total_samples - fade_n;
            for (0..fade_n) |k| {
                const frac = @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(fade_n));
                const w: f32 = @floatCast(0.5 * (1.0 + @cos(std.math.pi * frac)));
                master.samples[(start + k) * 2] *= w;
                master.samples[(start + k) * 2 + 1] *= w;
            }
        }
    }

    if (!is_legacy) {
        try dsp_mod.applyTruePeakLimiter(allocator, &master, master_cfg.ceiling_dbtp);
        // One refinement pass if limiter pushed integrated LUFS noticeably off target (only downward or within ceiling)
        if (master_cfg.normalize) {
            const post_lufs = try loudness_mod.measureIntegratedLufsFast(allocator, &master);
            if (post_lufs > -68.0 and @abs(post_lufs - master_cfg.target_lufs) > 0.25) {
                const corr_db = std.math.clamp(@as(f64, master_cfg.target_lufs) - post_lufs, -6.0, 6.0);
                const g2: f32 = @floatCast(dsp_mod.dbToLinear(corr_db));
                for (master.samples) |*v| v.* *= g2;
                try dsp_mod.applyTruePeakLimiter(allocator, &master, master_cfg.ceiling_dbtp);
            }
        }
    }

    // 4. Build comprehensive AudioReport (BS.1770-4, 5-band energy, hit salience, lint flags, delta)
    var report = try buildAudioReport(
        allocator,
        &master,
        &pre_master,
        &reverb_return,
        stem_bounces,
        &tel_track,
        master_cfg,
        prev_report_path,
    );
    errdefer report.deinit(allocator);

    return .{
        .master = master,
        .pre_master = pre_master,
        .reverb_return = reverb_return,
        .stems = stem_bounces,
        .telemetry = tel_track,
        .report = report,
    };
}

fn buildAudioReport(
    allocator: std.mem.Allocator,
    master: *const wav_mod.StereoBuffer,
    pre_master: *const wav_mod.StereoBuffer,
    reverb_return: *const wav_mod.StereoBuffer,
    stems: []const StemBounce,
    tel: *const mod_mod.TelemetryTrack,
    master_cfg: stage_mod.AudioMaster,
    prev_report_path: ?[]const u8,
) !loudness_mod.AudioReport {
    const m_res = try loudness_mod.measureBuffer(allocator, master, true);
    errdefer allocator.free(m_res.short_term_10hz);

    const rev_lufs = try loudness_mod.measureIntegratedLufsFast(allocator, reverb_return);

    var stem_reports = try allocator.alloc(loudness_mod.StemReport, stems.len);
    var built: usize = 0;
    errdefer {
        for (stem_reports[0..built]) |*sr| sr.deinit(allocator);
        allocator.free(stem_reports);
    }

    var lint: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (lint.items) |f| allocator.free(f);
        lint.deinit(allocator);
    }

    var dry_max_lufs: f32 = -70.0;

    for (stems, 0..) |st, si| {
        const s_res = try loudness_mod.measureBuffer(allocator, &st.dry, false);
        allocator.free(s_res.short_term_10hz);
        if (!st.mute and s_res.metrics.integrated_lufs > dry_max_lufs) {
            dry_max_lufs = s_res.metrics.integrated_lufs;
        }

        const r_reps = try allocator.alloc(loudness_mod.RideReport, st.rides.len);
        errdefer allocator.free(r_reps);
        for (st.rides, 0..) |br, ri| {
            r_reps[ri] = .{
                .param = br.param_name,
                .from = br.from_name,
                .mode = br.mode_name,
                .enabled = br.enabled,
                .min_val = br.min_val,
                .max_val = br.max_val,
                .pct_clamped = br.pct_clamped,
            };
            if (br.enabled and @abs(br.max_val - br.min_val) < 1e-4) {
                try lint.append(allocator, try std.fmt.allocPrint(allocator, "ride_stuck:{s}.{s}", .{ st.id, br.param_name }));
            }
            if (br.overrides_base) {
                try lint.append(allocator, try std.fmt.allocPrint(allocator, "ride_overrides_base:{s}.{s}", .{ st.id, br.param_name }));
            }
        }

        // Hit salience: compare stem RMS vs rest-of-mix RMS in a 30 ms window at each hit timestamp
        const sal = try allocator.alloc(loudness_mod.HitSalience, st.hit_times_sec.len);
        errdefer allocator.free(sal);
        const win_n: usize = 1440; // 30 ms @ 48 kHz
        for (st.hit_times_sec, 0..) |ht, hi| {
            const s0: usize = @min(st.dry.frames, @as(usize, @intFromFloat(@round(ht * wav_mod.SAMPLE_RATE_F64))));
            const s1 = @min(st.dry.frames, s0 + win_n);
            var st_sq: f64 = 0.0;
            var oth_sq: f64 = 0.0;
            const cnt = @max(@as(usize, 1), s1 - s0);
            for (s0..s1) |k| {
                const sl: f64 = st.dry.getL(k);
                const sr: f64 = st.dry.getR(k);
                const ol: f64 = @as(f64, pre_master.getL(k)) - sl;
                const or_: f64 = @as(f64, pre_master.getR(k)) - sr;
                st_sq += 0.5 * (sl * sl + sr * sr);
                oth_sq += 0.5 * (ol * ol + or_ * or_);
            }
            const st_db = dsp_mod.linearToDb(@sqrt(st_sq / @as(f64, @floatFromInt(cnt))));
            const oth_db = dsp_mod.linearToDb(@sqrt(oth_sq / @as(f64, @floatFromInt(cnt))));
            sal[hi] = .{
                .t_sec = ht,
                .stem_rms_db = @floatCast(st_db),
                .mix_other_rms_db = @floatCast(oth_db),
                .salience_db = @floatCast(st_db - oth_db),
            };
        }

        if (!st.mute and s_res.metrics.sample_peak_dbfs < -60.0) {
            try lint.append(allocator, try std.fmt.allocPrint(allocator, "inaudible_stem:{s}", .{st.id}));
        }

        stem_reports[si] = .{
            .id = st.id,
            .label = st.label,
            .mute = st.mute,
            .metrics = s_res.metrics,
            .rides = r_reps,
            .hit_salience = sal,
        };
        built += 1;
    }

    if (m_res.metrics.clipped_samples > 0) {
        try lint.append(allocator, try allocator.dupe(u8, "clipping"));
    }
    if (master_cfg.fade_out_sec < 1e-4 and m_res.metrics.tail_last_100ms_dbfs > -50.0) {
        try lint.append(allocator, try allocator.dupe(u8, "tail_truncated"));
    }
    if (rev_lufs > -68.0 and dry_max_lufs > -68.0 and rev_lufs > @as(f64, dry_max_lufs) + 1.0) {
        try lint.append(allocator, try allocator.dupe(u8, "reverb_louder_than_dry"));
    }

    const delta = if (prev_report_path) |pp|
        loudness_mod.readPrevBounceDelta(allocator, pp, m_res.metrics.integrated_lufs, m_res.metrics.true_peak_dbtp)
    else
        null;

    return .{
        .sample_rate = wav_mod.SAMPLE_RATE,
        .total_samples = master.frames,
        .duration_sec = @as(f64, @floatFromInt(master.frames)) / wav_mod.SAMPLE_RATE_F64,
        .master_sha256 = master.sha256Hex(),
        .master = m_res.metrics,
        .reverb_return_lufs = @floatCast(rev_lufs),
        .short_term_10hz_lufs = m_res.short_term_10hz,
        .telemetry_percentiles = tel.percentiles,
        .stems = stem_reports,
        .lint_flags = try lint.toOwnedSlice(allocator),
        .delta = delta,
    };
}

/// Returns true if `name` is safe to interpolate as a single filename segment
/// (non-empty, not `.` or `..`, and contains no path separators or NUL bytes).
pub fn isSafePathSegment(name: []const u8) bool {
    if (name.len == 0) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |c| {
        if (c == '/' or c == '\\' or c == 0) return false;
    }
    return true;
}

/// Writes `master.wav`, `report.json`, and optional `stems/<id>.wav` + `reverb.wav` under `audio_out_dir`.
pub fn writeBounceOutputs(
    allocator: std.mem.Allocator,
    res: *const BounceResult,
    audio_out_dir: []const u8,
    master_wav_override: ?[]const u8,
    write_stems: bool,
) ![]u8 {
    try safe_fs.rejectSymlinkPath(audio_out_dir);
    try safe_fs.ensureDirPath(audio_out_dir);

    const master_path = if (master_wav_override) |p|
        try allocator.dupe(u8, p)
    else
        try std.Io.Dir.path.join(allocator, &.{ audio_out_dir, "master.wav" });
    errdefer allocator.free(master_path);
    try safe_fs.rejectSymlinkPath(master_path);

    try wav_mod.writeWavF32(allocator, master_path, &res.master);

    const report_path = try std.Io.Dir.path.join(allocator, &.{ audio_out_dir, "report.json" });
    defer allocator.free(report_path);
    try safe_fs.rejectSymlinkPath(report_path);
    try res.report.saveAtomic(allocator, report_path);

    if (write_stems) {
        var stems_handle = try safe_fs.ensureSubdirNoSymlink(audio_out_dir, &.{"stems"});
        stems_handle.close(safe_fs.defaultIo());
        const stems_dir = try std.Io.Dir.path.join(allocator, &.{ audio_out_dir, "stems" });
        defer allocator.free(stems_dir);
        for (res.stems) |st| {
            if (!isSafePathSegment(st.id)) return error.UnsafeStemId;
            const fname = try std.fmt.allocPrint(allocator, "{s}.wav", .{st.id});
            defer allocator.free(fname);
            const sp = try std.Io.Dir.path.join(allocator, &.{ stems_dir, fname });
            defer allocator.free(sp);
            try safe_fs.rejectSymlinkPath(sp);
            try wav_mod.writeWavF32(allocator, sp, &st.dry);
        }
        const rev_path = try std.Io.Dir.path.join(allocator, &.{ stems_dir, "_reverb.wav" });
        defer allocator.free(rev_path);
        try safe_fs.rejectSymlinkPath(rev_path);
        try wav_mod.writeWavF32(allocator, rev_path, &res.reverb_return);
    }

    return master_path;
}

/// Convenience helper to render the headless Sound Sheet PNG from a BounceResult.
pub fn renderSoundSheet(
    allocator: std.mem.Allocator,
    s: *const stage_mod.Stage,
    res: *const BounceResult,
    out_path: []const u8,
) !void {
    const items = try allocator.alloc(loudness_mod.SoundSheetStem, res.stems.len);
    defer allocator.free(items);
    for (res.stems, 0..) |*st, i| {
        items[i] = .{
            .id = st.id,
            .color_hex = st.color,
            .dry = &st.dry,
            .rides = st.rides,
        };
    }
    try loudness_mod.renderSoundSheetPng(allocator, s, items, &res.reverb_return, &res.report, out_path);
}

pub const AudioImportOptions = struct {
    src_file: []const u8,
    project_dir: []const u8,
    stem_id: ?[]const u8 = null,
    prompt: ?[]const u8 = null,
    tool: ?[]const u8 = null,
    seed: ?u64 = null,
    take_id: ?[]const u8 = null,
    activate: bool = false,
};

pub const AudioImportResult = struct {
    stem_id: []u8,
    take_id: ?[]u8,
    rel_wav: []u8,
    dst_wav: []u8,
    sha256_hex: [64]u8,
    activated: bool,

    pub fn deinit(self: *AudioImportResult, allocator: std.mem.Allocator) void {
        allocator.free(self.stem_id);
        if (self.take_id) |t| allocator.free(t);
        allocator.free(self.rel_wav);
        allocator.free(self.dst_wav);
    }
};

/// Normalizes `src_file` to 48 kHz f32 stereo WAV under `<project_dir>/audio/stems/` and updates
/// `stage.json` atomically. When `take_id` is set, adds (or replaces) a take on an existing `wav`
/// stem while preserving its mix/EQ/ride settings, enforces the 8-take cap, and optionally sets
/// `active_take` when `activate` is true.
pub fn importAudioIntoProject(allocator: std.mem.Allocator, opts: AudioImportOptions) !AudioImportResult {
    if (opts.activate and opts.take_id == null) return error.ActivateRequiresTake;

    const base_name = std.Io.Dir.path.stem(opts.src_file);
    const id = opts.stem_id orelse base_name;
    if (!isSafePathSegment(id)) return error.InvalidStemId;
    if (opts.take_id) |tid| {
        if (!isSafePathSegment(tid)) return error.InvalidTakeId;
    }

    const stage_path = try std.Io.Dir.path.join(allocator, &.{ opts.project_dir, "stage.json" });
    defer allocator.free(stage_path);
    var loaded = try stage_mod.loadFromFile(allocator, stage_path);
    defer loaded.deinit();

    var cur = loaded.stage().*;
    cur.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V2);
    var aud = cur.audio orelse stage_mod.AudioSpec{ .master = .{} };
    if (aud.master == null) aud.master = .{};

    var stems_list: std.ArrayList(stage_mod.AudioStem) = .empty;
    defer stems_list.deinit(allocator);
    if (aud.stems) |existing| {
        try stems_list.appendSlice(allocator, existing);
    } else if (aud.path) |legacy_path| {
        try stems_list.append(allocator, .{
            .id = "bed",
            .label = "Bed",
            .source = .{ .wav = .{ .path = legacy_path, .offset_sec = aud.legacyOffsetSec() } },
            .gain_db = aud.legacyGainDb(),
        });
        aud.path = null;
        aud.offset_sec = null;
        aud.gain_db = null;
    }

    // Preflight take-mode invariants before running ffmpeg so errors never leave stray WAVs.
    var target_stem_idx: ?usize = null;
    for (stems_list.items, 0..) |st, idx| {
        if (std.mem.eql(u8, st.id, id)) {
            target_stem_idx = idx;
            break;
        }
    }
    if (opts.take_id) |tid| {
        const idx = target_stem_idx orelse return error.StemNotFound;
        switch (stems_list.items[idx].source) {
            .wav => |w| {
                var existing_take = false;
                for (w.takes) |tk| {
                    if (std.mem.eql(u8, tk.id, tid)) {
                        existing_take = true;
                        break;
                    }
                }
                if (!existing_take and w.takes.len >= 8) return error.TooManyAudioTakes;
            },
            else => return error.StemNotWav,
        }
    }

    var stems_dir_handle = try safe_fs.ensureSubdirNoSymlink(opts.project_dir, &.{ "audio", "stems" });
    stems_dir_handle.close(safe_fs.defaultIo());

    const rel_wav = if (opts.take_id) |tid|
        try std.fmt.allocPrint(allocator, "audio/stems/{s}-{s}.wav", .{ id, tid })
    else
        try std.fmt.allocPrint(allocator, "audio/stems/{s}.wav", .{id});
    errdefer allocator.free(rel_wav);

    const dst_wav = try std.Io.Dir.path.join(allocator, &.{ opts.project_dir, rel_wav });
    errdefer allocator.free(dst_wav);
    try safe_fs.rejectSymlinkPath(dst_wav);

    const sha_hex = try wav_mod.importWithFfmpeg(allocator, opts.src_file, dst_wav);

    const prov = stage_mod.AudioProvenance{
        .tool = opts.tool,
        .prompt = opts.prompt,
        .seed = opts.seed,
        .sha256 = &sha_hex,
    };

    var takes_list: std.ArrayList(stage_mod.AudioTake) = .empty;
    defer takes_list.deinit(allocator);

    if (opts.take_id) |tid| {
        const st = &stems_list.items[target_stem_idx.?];
        var w = st.source.wav;
        try takes_list.appendSlice(allocator, w.takes);
        const new_take = stage_mod.AudioTake{
            .id = tid,
            .path = rel_wav,
            .provenance = prov,
        };
        var replaced_take = false;
        for (takes_list.items) |*tk| {
            if (std.mem.eql(u8, tk.id, tid)) {
                tk.* = new_take;
                replaced_take = true;
                break;
            }
        }
        if (!replaced_take) try takes_list.append(allocator, new_take);
        w.takes = takes_list.items;
        if (opts.activate) w.active_take = tid;
        st.source = .{ .wav = w };
    } else {
        const new_stem = stage_mod.AudioStem{
            .id = id,
            .label = id,
            .color = "#8BB2D6",
            .source = .{ .wav = .{
                .path = rel_wav,
                .provenance = prov,
            } },
        };
        if (target_stem_idx) |idx| {
            stems_list.items[idx] = new_stem;
        } else {
            try stems_list.append(allocator, new_stem);
        }
    }

    aud.stems = stems_list.items;
    cur.audio = aud;
    try stage_mod.saveAtomic(allocator, stage_path, &cur);

    const stem_id_owned = try allocator.dupe(u8, id);
    errdefer allocator.free(stem_id_owned);
    const take_id_owned: ?[]u8 = if (opts.take_id) |tid| try allocator.dupe(u8, tid) else null;

    return .{
        .stem_id = stem_id_owned,
        .take_id = take_id_owned,
        .rel_wav = rel_wav,
        .dst_wav = dst_wav,
        .sha256_hex = sha_hex,
        .activated = opts.activate,
    };
}
