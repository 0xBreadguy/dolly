const std = @import("std");
const safe_fs = @import("../project/safe_fs.zig");
const stage_mod = @import("../project/stage.zig");
const wav_mod = @import("wav.zig");
const dsp_mod = @import("dsp.zig");
const mod_mod = @import("modulation.zig");
const png_io = @import("../renderer/png_io.zig");

/// Exact ITU-R BS.1770-4 K-weighting 2-stage biquad filter at 48 kHz.
const KWeightFilter = struct {
    // Stage 1: high-shelf pre-filter
    s1_z1_l: f64 = 0.0,
    s1_z2_l: f64 = 0.0,
    s1_z1_r: f64 = 0.0,
    s1_z2_r: f64 = 0.0,
    // Stage 2: RLB high-pass
    s2_z1_l: f64 = 0.0,
    s2_z2_l: f64 = 0.0,
    s2_z1_r: f64 = 0.0,
    s2_z2_r: f64 = 0.0,

    const S1_B0: f64 = 1.53512485958697;
    const S1_B1: f64 = -2.69169618940638;
    const S1_B2: f64 = 1.19839281085285;
    const S1_A1: f64 = -1.69065929318241;
    const S1_A2: f64 = 0.73248077421585;

    const S2_B0: f64 = 1.0;
    const S2_B1: f64 = -2.0;
    const S2_B2: f64 = 1.0;
    const S2_A1: f64 = -1.99004745483398;
    const S2_A2: f64 = 0.99007225036621;

    inline fn process(self: *KWeightFilter, in_l: f64, in_r: f64) [2]f64 {
        const y1_l = S1_B0 * in_l + self.s1_z1_l;
        self.s1_z1_l = S1_B1 * in_l - S1_A1 * y1_l + self.s1_z2_l;
        self.s1_z2_l = S1_B2 * in_l - S1_A2 * y1_l;

        const y2_l = S2_B0 * y1_l + self.s2_z1_l;
        self.s2_z1_l = S2_B1 * y1_l - S2_A1 * y2_l + self.s2_z2_l;
        self.s2_z2_l = S2_B2 * y1_l - S2_A2 * y2_l;

        const y1_r = S1_B0 * in_r + self.s1_z1_r;
        self.s1_z1_r = S1_B1 * in_r - S1_A1 * y1_r + self.s1_z2_r;
        self.s1_z2_r = S1_B2 * in_r - S1_A2 * y1_r;

        const y2_r = S2_B0 * y1_r + self.s2_z1_r;
        self.s2_z1_r = S2_B1 * y1_r - S2_A1 * y2_r + self.s2_z2_r;
        self.s2_z2_r = S2_B2 * y1_r - S2_A2 * y2_r;

        return .{ y2_l, y2_r };
    }
};

pub const BandEnergyDb = struct {
    sub_db: f32 = -120.0, // < 60 Hz
    low_db: f32 = -120.0, // 60 - 250 Hz
    mid_db: f32 = -120.0, // 250 - 2000 Hz
    high_db: f32 = -120.0, // 2000 - 8000 Hz
    air_db: f32 = -120.0, // > 8000 Hz
};

pub const LoudnessMetrics = struct {
    integrated_lufs: f32 = -70.0,
    momentary_max_lufs: f32 = -70.0,
    short_term_max_lufs: f32 = -70.0,
    lra_lu: f32 = 0.0,
    true_peak_dbtp: f32 = -120.0,
    sample_peak_dbfs: f32 = -120.0,
    rms_dbfs: f32 = -120.0,
    crest_factor_db: f32 = 0.0,
    clipped_samples: u64 = 0,
    tail_last_100ms_dbfs: f32 = -120.0,
    bands: BandEnergyDb = .{},
};

pub const RideReport = struct {
    param: []const u8,
    from: []const u8,
    mode: []const u8 = "absolute",
    enabled: bool,
    min_val: f32,
    max_val: f32,
    pct_clamped: f32,
};

pub const HitSalience = struct {
    t_sec: f64,
    stem_rms_db: f32,
    mix_other_rms_db: f32,
    salience_db: f32,
};

pub const StemReport = struct {
    id: []const u8,
    label: []const u8,
    mute: bool,
    metrics: LoudnessMetrics,
    rides: []RideReport,
    hit_salience: []HitSalience,

    pub fn deinit(self: *StemReport, allocator: std.mem.Allocator) void {
        allocator.free(self.rides);
        allocator.free(self.hit_salience);
    }
};

pub const BounceDelta = struct {
    prev_integrated_lufs: f32,
    integrated_lufs_delta: f32,
    prev_true_peak_dbtp: f32,
    true_peak_dbtp_delta: f32,
};

pub const DETERMINISM_EPOCH: []const u8 = "zig-0.17.1-kiln-1.0";

pub const AudioReport = struct {
    determinism_epoch: []const u8 = DETERMINISM_EPOCH,
    sample_rate: u32 = wav_mod.SAMPLE_RATE,
    total_samples: usize = 0,
    duration_sec: f64 = 0.0,
    master_sha256: [64]u8 = @splat('0'),
    master: LoudnessMetrics = .{},
    reverb_return_lufs: f32 = -70.0,
    short_term_10hz_lufs: []f32 = &.{},
    telemetry_percentiles: mod_mod.TelemetryPercentiles = .{},
    stems: []StemReport = &.{},
    lint_flags: [][]const u8 = &.{},
    delta: ?BounceDelta = null,

    pub fn deinit(self: *AudioReport, allocator: std.mem.Allocator) void {
        allocator.free(self.short_term_10hz_lufs);
        for (self.stems) |*sr| sr.deinit(allocator);
        allocator.free(self.stems);
        for (self.lint_flags) |f| allocator.free(f);
        allocator.free(self.lint_flags);
    }

    pub fn saveAtomic(self: *const AudioReport, allocator: std.mem.Allocator, out_path: []const u8) !void {
        if (std.Io.Dir.path.dirname(out_path)) |dir| {
            if (dir.len > 0) try safe_fs.ensureDirPath(dir);
        }
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try std.json.Stringify.value(self.*, .{ .whitespace = .indent_2, .emit_null_optional_fields = false }, &out.writer);
        try out.writer.writeByte('\n');
        try stage_mod.writeBytesAtomic(out_path, out.written());
    }
};

pub const MeasureResult = struct {
    metrics: LoudnessMetrics,
    short_term_10hz: []f32,
};

/// Measures ITU-R BS.1770-4 Integrated/Momentary/Short-Term LUFS, LRA, 4x True Peak,
/// sample peak/RMS/crest, tail energy, and 5-band spectral energy on a 48 kHz StereoBuffer.
pub fn measureBuffer(
    allocator: std.mem.Allocator,
    buf: *const wav_mod.StereoBuffer,
    include_series: bool,
) !MeasureResult {
    const n = buf.frames;
    if (n == 0) {
        return .{
            .metrics = .{},
            .short_term_10hz = try allocator.alloc(f32, 0),
        };
    }

    // 1. Sample stats + K-weighted squared energy prefix sum (O(N))
    var kw = KWeightFilter{};
    const kw_prefix = try allocator.alloc(f64, n + 1);
    defer allocator.free(kw_prefix);
    kw_prefix[0] = 0.0;

    var sample_peak: f64 = 0.0;
    var sum_sq: f64 = 0.0;
    var clipped: u64 = 0;

    for (0..n) |i| {
        const l: f64 = buf.getL(i);
        const r: f64 = buf.getR(i);
        const al = @abs(l);
        const ar = @abs(r);
        if (al > sample_peak) sample_peak = al;
        if (ar > sample_peak) sample_peak = ar;
        if (al >= 1.0 or ar >= 1.0) clipped += 1;
        sum_sq += 0.5 * (l * l + r * r);

        const y = kw.process(l, r);
        kw_prefix[i + 1] = kw_prefix[i] + (y[0] * y[0] + y[1] * y[1]);
    }

    const rms_lin = @sqrt(sum_sq / @as(f64, @floatFromInt(n)));
    const rms_db = dsp_mod.linearToDb(rms_lin);
    const sp_db = dsp_mod.linearToDb(sample_peak);
    const tp_lin = dsp_mod.measureTruePeakLinear(buf);
    const tp_db = dsp_mod.linearToDb(tp_lin);

    // Tail energy in final 100 ms (4800 samples)
    const tail_samples = @min(n, 4800);
    var tail_sq: f64 = 0.0;
    for (n - tail_samples..n) |i| {
        const l: f64 = buf.getL(i);
        const r: f64 = buf.getR(i);
        tail_sq += 0.5 * (l * l + r * r);
    }
    const tail_db = dsp_mod.linearToDb(@sqrt(tail_sq / @as(f64, @floatFromInt(tail_samples))));

    // 2. Momentary blocks (400 ms = 19200 samples, 100 ms = 4800 hop) -> Integrated LUFS
    const m_win: usize = 19_200;
    const hop: usize = 4_800;
    var m_energies: std.ArrayList(f64) = .empty;
    defer m_energies.deinit(allocator);

    var mom_max: f64 = -70.0;
    if (n >= m_win) {
        var start: usize = 0;
        while (start + m_win <= n) : (start += hop) {
            const z = (kw_prefix[start + m_win] - kw_prefix[start]) / @as(f64, @floatFromInt(m_win));
            try m_energies.append(allocator, z);
            const lk = if (z > 1e-12) -0.691 + 10.0 * @log10(z) else -70.0;
            if (lk > mom_max) mom_max = lk;
        }
    } else {
        const z = kw_prefix[n] / @as(f64, @floatFromInt(n));
        try m_energies.append(allocator, z);
        mom_max = if (z > 1e-12) -0.691 + 10.0 * @log10(z) else -70.0;
    }

    const integrated = computeIntegratedLufs(m_energies.items);

    // 3. Short-term blocks (3.0 s = 144000 samples trailing window ending at `pos`, 100 ms hop)
    const st_win: usize = 144_000;
    var st_list: std.ArrayList(f32) = .empty;
    errdefer st_list.deinit(allocator);
    var st_energies: std.ArrayList(f64) = .empty;
    defer st_energies.deinit(allocator);

    var st_max: f64 = -70.0;
    var pos: usize = hop;
    while (pos <= n) : (pos += hop) {
        const start = if (pos > st_win) pos - st_win else 0;
        const win_len = @max(@as(usize, 1), pos - start);
        const z = (kw_prefix[pos] - kw_prefix[start]) / @as(f64, @floatFromInt(win_len));
        const lk = if (z > 1e-12) -0.691 + 10.0 * @log10(z) else -70.0;
        if (win_len >= st_win or n < st_win) {
            try st_energies.append(allocator, z);
            if (lk > st_max) st_max = lk;
        }
        if (include_series) try st_list.append(allocator, @floatCast(lk));
    }

    const lra = try computeLra(allocator, st_energies.items);
    const bands = try compute5BandEnergy(allocator, buf);

    return .{
        .metrics = .{
            .integrated_lufs = @floatCast(integrated),
            .momentary_max_lufs = @floatCast(mom_max),
            .short_term_max_lufs = @floatCast(st_max),
            .lra_lu = @floatCast(lra),
            .true_peak_dbtp = @floatCast(tp_db),
            .sample_peak_dbfs = @floatCast(sp_db),
            .rms_dbfs = @floatCast(rms_db),
            .crest_factor_db = @floatCast(@max(0.0, sp_db - rms_db)),
            .clipped_samples = clipped,
            .tail_last_100ms_dbfs = @floatCast(tail_db),
            .bands = bands,
        },
        .short_term_10hz = if (include_series) try st_list.toOwnedSlice(allocator) else blk: {
            st_list.deinit(allocator);
            break :blk try allocator.alloc(f32, 0);
        },
    };
}

/// Fast integrated-only BS.1770-4 measurement for 2-pass normalization.
pub fn measureIntegratedLufsFast(allocator: std.mem.Allocator, buf: *const wav_mod.StereoBuffer) !f64 {
    const n = buf.frames;
    if (n == 0) return -70.0;
    var kw = KWeightFilter{};
    const kw_prefix = try allocator.alloc(f64, n + 1);
    defer allocator.free(kw_prefix);
    kw_prefix[0] = 0.0;
    for (0..n) |i| {
        const y = kw.process(buf.getL(i), buf.getR(i));
        kw_prefix[i + 1] = kw_prefix[i] + (y[0] * y[0] + y[1] * y[1]);
    }
    const m_win: usize = 19_200;
    const hop: usize = 4_800;
    var m_energies: std.ArrayList(f64) = .empty;
    defer m_energies.deinit(allocator);
    if (n >= m_win) {
        var start: usize = 0;
        while (start + m_win <= n) : (start += hop) {
            try m_energies.append(allocator, (kw_prefix[start + m_win] - kw_prefix[start]) / @as(f64, @floatFromInt(m_win)));
        }
    } else {
        try m_energies.append(allocator, kw_prefix[n] / @as(f64, @floatFromInt(n)));
    }
    return computeIntegratedLufs(m_energies.items);
}

fn computeIntegratedLufs(energies: []const f64) f64 {
    if (energies.len == 0) return -70.0;
    // Absolute gate: -70 LUFS -> z > 10^((-70 + 0.691)/10)
    const abs_thresh = std.math.pow(f64, 10.0, (-70.0 + 0.691) / 10.0);
    var abs_sum: f64 = 0.0;
    var abs_cnt: usize = 0;
    for (energies) |z| {
        if (z > abs_thresh) {
            abs_sum += z;
            abs_cnt += 1;
        }
    }
    if (abs_cnt == 0) return -70.0;
    const mean_abs = abs_sum / @as(f64, @floatFromInt(abs_cnt));
    // Relative gate: -10 LU below ungated mean (linear factor 0.1)
    const rel_thresh = mean_abs * 0.1;

    var rel_sum: f64 = 0.0;
    var rel_cnt: usize = 0;
    for (energies) |z| {
        if (z > abs_thresh and z > rel_thresh) {
            rel_sum += z;
            rel_cnt += 1;
        }
    }
    if (rel_cnt == 0) return -70.0;
    const mean_rel = rel_sum / @as(f64, @floatFromInt(rel_cnt));
    return -0.691 + 10.0 * @log10(mean_rel);
}

fn computeLra(allocator: std.mem.Allocator, energies: []const f64) !f64 {
    if (energies.len < 2) return 0.0;
    const abs_thresh = std.math.pow(f64, 10.0, (-70.0 + 0.691) / 10.0);
    var abs_sum: f64 = 0.0;
    var abs_cnt: usize = 0;
    for (energies) |z| {
        if (z > abs_thresh) {
            abs_sum += z;
            abs_cnt += 1;
        }
    }
    if (abs_cnt < 2) return 0.0;
    // EBU Tech 3342 LRA relative gate is -20 LU (factor 0.01)
    const rel_thresh = (abs_sum / @as(f64, @floatFromInt(abs_cnt))) * 0.01;

    var gated: std.ArrayList(f64) = .empty;
    defer gated.deinit(allocator);
    for (energies) |z| {
        if (z > abs_thresh and z > rel_thresh) {
            try gated.append(allocator, -0.691 + 10.0 * @log10(z));
        }
    }
    if (gated.items.len < 2) return 0.0;
    std.mem.sort(f64, gated.items, {}, std.sort.asc(f64));
    const n = gated.items.len;
    const p10 = gated.items[((n - 1) * 10) / 100];
    const p95 = gated.items[((n - 1) * 95) / 100];
    return @max(0.0, p95 - p10);
}

fn compute5BandEnergy(allocator: std.mem.Allocator, buf: *const wav_mod.StereoBuffer) !BandEnergyDb {
    const N: usize = 2048;
    const hop: usize = 2048;
    if (buf.frames < 64) return .{};

    const fft_buf = try allocator.alloc(dsp_mod.Complex, N);
    defer allocator.free(fft_buf);

    var sums: [5]f64 = @splat(0.0);
    var blocks: usize = 0;
    var pos: usize = 0;
    while (pos < buf.frames) : (pos += hop) {
        const count = @min(N, buf.frames - pos);
        for (0..N) |k| {
            if (k < count) {
                const win = 0.5 * (1.0 - @cos(2.0 * std.math.pi * @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(N))));
                const mono = 0.5 * (@as(f64, buf.getL(pos + k)) + @as(f64, buf.getR(pos + k)));
                fft_buf[k] = .{ .re = mono * win, .im = 0.0 };
            } else {
                fft_buf[k] = .{ .re = 0.0, .im = 0.0 };
            }
        }
        dsp_mod.fftInPlace(fft_buf, false);

        const bin_hz = wav_mod.SAMPLE_RATE_F64 / @as(f64, @floatFromInt(N));
        const scale = 2.0 / (@as(f64, @floatFromInt(N)) * @as(f64, @floatFromInt(N)) * 0.375);
        for (1..N / 2) |k| {
            const hz = @as(f64, @floatFromInt(k)) * bin_hz;
            const pwr = (fft_buf[k].re * fft_buf[k].re + fft_buf[k].im * fft_buf[k].im) * scale;
            const b: usize = if (hz < 60.0) 0 else if (hz < 250.0) 1 else if (hz < 2000.0) 2 else if (hz < 8000.0) 3 else 4;
            sums[b] += pwr;
        }
        blocks += 1;
    }

    if (blocks == 0) return .{};
    const inv_b = 1.0 / @as(f64, @floatFromInt(blocks));
    return .{
        .sub_db = @floatCast(dsp_mod.linearToDb(@sqrt(sums[0] * inv_b))),
        .low_db = @floatCast(dsp_mod.linearToDb(@sqrt(sums[1] * inv_b))),
        .mid_db = @floatCast(dsp_mod.linearToDb(@sqrt(sums[2] * inv_b))),
        .high_db = @floatCast(dsp_mod.linearToDb(@sqrt(sums[3] * inv_b))),
        .air_db = @floatCast(dsp_mod.linearToDb(@sqrt(sums[4] * inv_b))),
    };
}

/// Reads the previous `report.json` (if present) to compute bounce-to-bounce LUFS / dBTP delta.
pub fn readPrevBounceDelta(
    allocator: std.mem.Allocator,
    prev_report_path: []const u8,
    cur_lufs: f32,
    cur_tp: f32,
) ?BounceDelta {
    const io = safe_fs.defaultIo();
    const raw = std.Io.Dir.cwd().readFileAlloc(io, prev_report_path, allocator, .limited(4 * 1024 * 1024)) catch return null;
    defer allocator.free(raw);
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{}) catch return null;
    defer parsed.deinit();

    const root = switch (parsed.value) {
        .object => |o| o,
        else => return null,
    };
    const m_obj = switch (root.get("master") orelse return null) {
        .object => |o| o,
        else => return null,
    };
    const prev_lufs = jsonNumF32(m_obj.get("integrated_lufs") orelse return null) orelse return null;
    const prev_tp = jsonNumF32(m_obj.get("true_peak_dbtp") orelse return null) orelse return null;

    return .{
        .prev_integrated_lufs = prev_lufs,
        .integrated_lufs_delta = cur_lufs - prev_lufs,
        .prev_true_peak_dbtp = prev_tp,
        .true_peak_dbtp_delta = cur_tp - prev_tp,
    };
}

fn jsonNumF32(v: std.json.Value) ?f32 {
    return switch (v) {
        .float => |f| @floatCast(f),
        .integer => |i| @floatFromInt(i),
        else => null,
    };
}

// ---------------------------------------------------------------------------
// Headless Sound Sheet PNG (`--mode sound` — audio counterpart to `--mode passes`)
// ---------------------------------------------------------------------------

pub const SoundSheetStem = struct {
    id: []const u8,
    color_hex: ?[]const u8,
    dry: *const wav_mod.StereoBuffer,
    rides: []const mod_mod.BakedRide,
};

/// Renders a crisp, GPU-free dark-studio Sound Sheet PNG showing aligned cue markers,
/// per-stem min/max waveforms, camera-ride modulation curves (`f`), reverb return, and
/// the rolling short-term LUFS graph against the target ceiling.
pub fn renderSoundSheetPng(
    allocator: std.mem.Allocator,
    s: *const stage_mod.Stage,
    stems: []const SoundSheetStem,
    reverb_return: *const wav_mod.StereoBuffer,
    report: *const AudioReport,
    out_path: []const u8,
) !void {
    if (std.Io.Dir.path.dirname(out_path)) |dir| {
        if (dir.len > 0) try safe_fs.ensureDirPath(dir);
    }

    const W: u32 = 1600;
    const H: u32 = 900;
    const rgba = try allocator.alloc(u8, @as(usize, W) * @as(usize, H) * 4);
    defer allocator.free(rgba);

    // Background dark obsidian fill (#0B0D11)
    fillRect(rgba, W, H, 0, 0, W, H, .{ 11, 13, 17, 255 });

    const left_gutter: u32 = 160;
    const right_margin: u32 = 32;
    const plot_x: u32 = left_gutter;
    const plot_w: u32 = W - left_gutter - right_margin;

    // Header bar
    fillRect(rgba, W, H, 0, 0, W, 52, .{ 16, 19, 25, 255 });
    fillRect(rgba, W, H, 0, 52, W, 1, .{ 38, 44, 56, 255 });
    drawTinyText(rgba, W, H, 20, 18, "DOLLY SOUND SHEET", .{ 232, 236, 244, 255 });

    var hdr_buf: [160]u8 = undefined;
    const hdr = std.fmt.bufPrint(&hdr_buf, "48KHZ F32   INT {d:.1} LUFS   TP {d:.1} DBTP   LRA {d:.1} LU   DUR {d:.2}S", .{
        report.master.integrated_lufs,
        report.master.true_peak_dbtp,
        report.master.lra_lu,
        report.duration_sec,
    }) catch "";
    drawTinyText(rgba, W, H, 260, 18, hdr, .{ 168, 178, 196, 255 });

    // Vertical time grid + cue markers
    const dur = @max(0.01, s.meta.duration_sec);
    const sec_step: f64 = if (dur <= 6.0) 0.5 else if (dur <= 20.0) 1.0 else 2.0;
    var t_tick: f64 = 0.0;
    while (t_tick <= dur + 1e-6) : (t_tick += sec_step) {
        const x = plot_x + @as(u32, @intFromFloat(@round(std.math.clamp(t_tick / dur, 0.0, 1.0) * @as(f64, @floatFromInt(plot_w - 1)))));
        fillRect(rgba, W, H, x, 56, 1, H - 72, .{ 26, 31, 40, 255 });
    }

    // Cue/marker strip at y = 56..90 (two staggered text rows so co-located visual/audio cues never collide)
    fillRect(rgba, W, H, 0, 56, W, 34, .{ 14, 17, 22, 255 });
    drawTinyText(rgba, W, H, 16, 68, "MARKERS", .{ 130, 140, 158, 255 });
    var row0_right_x: u32 = 0;
    for (s.cues) |cue| {
        const x = plot_x + @as(u32, @intFromFloat(@round(std.math.clamp(cue.t_sec / dur, 0.0, 1.0) * @as(f64, @floatFromInt(plot_w - 1)))));
        const col: [4]u8 = if (std.mem.eql(u8, cue.kind, "audio_beat"))
            .{ 224, 122, 61, 255 }
        else if (std.mem.eql(u8, cue.kind, "state_cut"))
            .{ 92, 168, 245, 255 }
        else
            .{ 165, 175, 192, 255 };
        fillRect(rgba, W, H, x, 58, 2, H - 74, .{ col[0], col[1], col[2], 90 });
        fillRect(rgba, W, H, x, 58, 2, 30, col);
        const lbl = cue.label orelse cue.id;
        const lbl_w: u32 = @intCast(lbl.len * 6 + 10);
        const label_y: u32 = if (x + 5 < row0_right_x) 77 else blk: {
            row0_right_x = x + 5 + lbl_w;
            break :blk 62;
        };
        drawTinyText(rgba, W, H, x + 5, label_y, lbl, col);
    }

    // Count total lanes: stems + ride lanes + reverb return + loudness graph
    var ride_lanes: usize = 0;
    for (stems) |st| {
        for (st.rides) |r| {
            if (r.enabled) ride_lanes += 1;
        }
    }
    const n_audio_lanes = stems.len + 1; // +1 for Reverb return
    const loudness_h: u32 = 150;
    const avail_h: u32 = H - 96 - loudness_h - 24;
    const total_units: usize = @max(@as(usize, 1), n_audio_lanes * 2 + ride_lanes);
    const unit_h: u32 = @max(@as(u32, 24), avail_h / @as(u32, @intCast(total_units)));

    var cur_y: u32 = 94;
    for (stems) |st| {
        const lane_h = unit_h * 2 - 6;
        const col = parseHexColor(st.color_hex) orelse [4]u8{ 140, 178, 214, 255 };
        drawWaveformLane(rgba, W, H, plot_x, cur_y, plot_w, lane_h, st.id, st.dry, col);
        cur_y += unit_h * 2;

        for (st.rides) |r| {
            if (!r.enabled) continue;
            const rh = unit_h - 4;
            drawRideLane(rgba, W, H, plot_x, cur_y, plot_w, rh, &r);
            cur_y += unit_h;
        }
    }

    // Reverb return lane
    drawWaveformLane(rgba, W, H, plot_x, cur_y, plot_w, unit_h * 2 - 6, "REVERB", reverb_return, .{ 132, 138, 198, 255 });

    // Bottom EBU R128 Short-Term Loudness graph
    const lufs_y = H - loudness_h - 14;
    fillRect(rgba, W, H, 12, lufs_y, W - 24, loudness_h, .{ 15, 18, 24, 255 });
    fillRect(rgba, W, H, plot_x, lufs_y + 1, plot_w, 1, .{ 38, 44, 56, 255 });
    drawTinyText(rgba, W, H, 18, lufs_y + 14, "LOUDNESS", .{ 224, 122, 61, 255 });
    drawTinyText(rgba, W, H, 18, lufs_y + 30, "EBU R128", .{ 130, 140, 158, 255 });

    // Target LUFS reference line (range -48..0 LUFS)
    const target_lufs: f32 = if (s.audio) |a| (if (a.master) |m| m.target_lufs else -16.0) else -16.0;
    const ty = lufsToY(target_lufs, lufs_y + 10, loudness_h - 20);
    fillRect(rgba, W, H, plot_x, ty, plot_w, 1, .{ 224, 122, 61, 180 });

    if (report.short_term_10hz_lufs.len > 1) {
        const series = report.short_term_10hz_lufs;
        var prev_y: u32 = lufsToY(series[0], lufs_y + 10, loudness_h - 20);
        for (0..plot_w) |px| {
            const frac = @as(f64, @floatFromInt(px)) / @as(f64, @floatFromInt(@max(@as(u32, 1), plot_w - 1)));
            const idx: usize = @min(series.len - 1, @as(usize, @intFromFloat(@round(frac * @as(f64, @floatFromInt(series.len - 1))))));
            const cy = lufsToY(series[idx], lufs_y + 10, loudness_h - 20);
            const y0 = @min(prev_y, cy);
            const y1 = @max(prev_y, cy);
            fillRect(rgba, W, H, plot_x + @as(u32, @intCast(px)), y0, 2, (y1 - y0) + 2, .{ 235, 240, 248, 255 });
            prev_y = cy;
        }
    }

    try png_io.savePng(allocator, out_path, W, H, rgba, false);
}

fn lufsToY(lufs: f32, top: u32, height: u32) u32 {
    const norm = std.math.clamp((lufs - (-48.0)) / 48.0, 0.0, 1.0);
    const inv = 1.0 - norm;
    return top + @as(u32, @intFromFloat(@round(inv * @as(f32, @floatFromInt(height)))));
}

fn drawWaveformLane(
    rgba: []u8,
    W: u32,
    H: u32,
    plot_x: u32,
    y: u32,
    plot_w: u32,
    lane_h: u32,
    label: []const u8,
    buf: *const wav_mod.StereoBuffer,
    color: [4]u8,
) void {
    if (y + lane_h >= H) return;
    fillRect(rgba, W, H, 12, y, W - 24, lane_h, .{ 17, 20, 27, 255 });
    fillRect(rgba, W, H, 12, y, 4, lane_h, color);
    drawTinyText(rgba, W, H, 22, y + @min(@as(u32, 10), lane_h / 3), label, .{ 220, 226, 236, 255 });

    const mid_y = y + lane_h / 2;
    fillRect(rgba, W, H, plot_x, mid_y, plot_w, 1, .{ 36, 42, 54, 255 });
    if (buf.frames == 0) return;

    const half_h = @as(f32, @floatFromInt(lane_h / 2 - 3));
    const samples_per_px = @max(@as(usize, 1), buf.frames / @as(usize, plot_w));
    for (0..plot_w) |px| {
        const s0 = px * samples_per_px;
        if (s0 >= buf.frames) break;
        const s1 = @min(buf.frames, s0 + samples_per_px);
        var peak: f32 = 0.0;
        for (s0..s1) |k| {
            const v = @max(@abs(buf.getL(k)), @abs(buf.getR(k)));
            if (v > peak) peak = v;
        }
        const bar = @as(u32, @intFromFloat(@round(std.math.clamp(peak, 0.0, 1.0) * half_h)));
        if (bar > 0) {
            fillRect(rgba, W, H, plot_x + @as(u32, @intCast(px)), mid_y - bar, 1, bar * 2, color);
        }
    }
}

fn drawRideLane(
    rgba: []u8,
    W: u32,
    H: u32,
    plot_x: u32,
    y: u32,
    plot_w: u32,
    lane_h: u32,
    ride: *const mod_mod.BakedRide,
) void {
    if (y + lane_h >= H or ride.values.len < 2) return;
    fillRect(rgba, W, H, 12, y, W - 24, lane_h, .{ 22, 19, 17, 255 });
    fillRect(rgba, W, H, 12, y, 4, lane_h, .{ 224, 122, 61, 255 });
    drawTinyText(rgba, W, H, 22, y + 6, "F RIDE", .{ 224, 122, 61, 255 });

    const lo = ride.min_val;
    const span = @max(1e-5, ride.max_val - lo);
    var prev_y: u32 = y + lane_h - 3;
    for (0..plot_w) |px| {
        const frac = @as(f64, @floatFromInt(px)) / @as(f64, @floatFromInt(@max(@as(u32, 1), plot_w - 1)));
        const idx = @min(ride.values.len - 1, @as(usize, @intFromFloat(@round(frac * @as(f64, @floatFromInt(ride.values.len - 1))))));
        const norm = std.math.clamp((ride.values[idx] - lo) / span, 0.0, 1.0);
        const cy = y + lane_h - 3 - @as(u32, @intFromFloat(@round(norm * @as(f32, @floatFromInt(lane_h - 6)))));
        if (px == 0) prev_y = cy;
        const y0 = @min(prev_y, cy);
        const y1 = @max(prev_y, cy);
        fillRect(rgba, W, H, plot_x + @as(u32, @intCast(px)), y0, 2, (y1 - y0) + 2, .{ 235, 132, 66, 255 });
        prev_y = cy;
    }
}

fn fillRect(rgba: []u8, W: u32, H: u32, x0: u32, y0: u32, rw: u32, rh: u32, col: [4]u8) void {
    const x1 = @min(W, x0 + rw);
    const y1 = @min(H, y0 + rh);
    const alpha: u32 = col[3];
    for (y0..y1) |y| {
        for (x0..x1) |x| {
            const off = (y * W + x) * 4;
            if (alpha == 255) {
                rgba[off + 0] = col[0];
                rgba[off + 1] = col[1];
                rgba[off + 2] = col[2];
                rgba[off + 3] = 255;
            } else {
                const inv = 255 - alpha;
                rgba[off + 0] = @intCast((@as(u32, col[0]) * alpha + @as(u32, rgba[off + 0]) * inv) / 255);
                rgba[off + 1] = @intCast((@as(u32, col[1]) * alpha + @as(u32, rgba[off + 1]) * inv) / 255);
                rgba[off + 2] = @intCast((@as(u32, col[2]) * alpha + @as(u32, rgba[off + 2]) * inv) / 255);
                rgba[off + 3] = 255;
            }
        }
    }
}

fn parseHexColor(hex_opt: ?[]const u8) ?[4]u8 {
    const hex = hex_opt orelse return null;
    const s = if (hex.len == 7 and hex[0] == '#') hex[1..] else if (hex.len == 6) hex else return null;
    const r = std.fmt.parseInt(u8, s[0..2], 16) catch return null;
    const g = std.fmt.parseInt(u8, s[2..4], 16) catch return null;
    const b = std.fmt.parseInt(u8, s[4..6], 16) catch return null;
    return .{ r, g, b, 255 };
}

/// Minimal crisp 5x7 uppercase bitmap font for headless Sound Sheet labels (zero font deps).
fn drawTinyText(rgba: []u8, W: u32, H: u32, x0: u32, y0: u32, text: []const u8, col: [4]u8) void {
    var cx = x0;
    for (text) |raw_ch| {
        if (cx + 6 >= W) break;
        const ch = std.ascii.toUpper(raw_ch);
        const rows = glyph5x7(ch);
        for (0..7) |ry| {
            const bits = rows[ry];
            for (0..5) |rx| {
                if (((bits >> @intCast(4 - rx)) & 1) != 0) {
                    fillRect(rgba, W, H, cx + @as(u32, @intCast(rx)), y0 + @as(u32, @intCast(ry)), 1, 1, col);
                }
            }
        }
        cx += 6;
    }
}

fn glyph5x7(ch: u8) [7]u8 {
    return switch (ch) {
        'A' => .{ 0b01110, 0b10001, 0b10001, 0b11111, 0b10001, 0b10001, 0b10001 },
        'B' => .{ 0b11110, 0b10001, 0b10001, 0b11110, 0b10001, 0b10001, 0b11110 },
        'C' => .{ 0b01110, 0b10001, 0b10000, 0b10000, 0b10000, 0b10001, 0b01110 },
        'D' => .{ 0b11100, 0b10010, 0b10001, 0b10001, 0b10001, 0b10010, 0b11100 },
        'E' => .{ 0b11111, 0b10000, 0b10000, 0b11110, 0b10000, 0b10000, 0b11111 },
        'F' => .{ 0b11111, 0b10000, 0b10000, 0b11110, 0b10000, 0b10000, 0b10000 },
        'G' => .{ 0b01110, 0b10001, 0b10000, 0b10111, 0b10001, 0b10001, 0b01111 },
        'H' => .{ 0b10001, 0b10001, 0b10001, 0b11111, 0b10001, 0b10001, 0b10001 },
        'I' => .{ 0b01110, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110 },
        'J' => .{ 0b00111, 0b00010, 0b00010, 0b00010, 0b10010, 0b10010, 0b01100 },
        'K' => .{ 0b10001, 0b10010, 0b10100, 0b11000, 0b10100, 0b10010, 0b10001 },
        'L' => .{ 0b10000, 0b10000, 0b10000, 0b10000, 0b10000, 0b10000, 0b11111 },
        'M' => .{ 0b10001, 0b11011, 0b10101, 0b10101, 0b10001, 0b10001, 0b10001 },
        'N' => .{ 0b10001, 0b11001, 0b10101, 0b10011, 0b10001, 0b10001, 0b10001 },
        'O' => .{ 0b01110, 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b01110 },
        'P' => .{ 0b11110, 0b10001, 0b10001, 0b11110, 0b10000, 0b10000, 0b10000 },
        'Q' => .{ 0b01110, 0b10001, 0b10001, 0b10001, 0b10101, 0b10010, 0b01101 },
        'R' => .{ 0b11110, 0b10001, 0b10001, 0b11110, 0b10100, 0b10010, 0b10001 },
        'S' => .{ 0b01111, 0b10000, 0b10000, 0b01110, 0b00001, 0b00001, 0b11110 },
        'T' => .{ 0b11111, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100 },
        'U' => .{ 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b01110 },
        'V' => .{ 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b01010, 0b00100 },
        'W' => .{ 0b10001, 0b10001, 0b10001, 0b10101, 0b10101, 0b11011, 0b10001 },
        'X' => .{ 0b10001, 0b10001, 0b01010, 0b00100, 0b01010, 0b10001, 0b10001 },
        'Y' => .{ 0b10001, 0b10001, 0b01010, 0b00100, 0b00100, 0b00100, 0b00100 },
        'Z' => .{ 0b11111, 0b00001, 0b00010, 0b00100, 0b01000, 0b10000, 0b11111 },
        '0' => .{ 0b01110, 0b10001, 0b10011, 0b10101, 0b11001, 0b10001, 0b01110 },
        '1' => .{ 0b00100, 0b01100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110 },
        '2' => .{ 0b01110, 0b10001, 0b00001, 0b00110, 0b01000, 0b10000, 0b11111 },
        '3' => .{ 0b11110, 0b00001, 0b00001, 0b01110, 0b00001, 0b00001, 0b11110 },
        '4' => .{ 0b00010, 0b00110, 0b01010, 0b10010, 0b11111, 0b00010, 0b00010 },
        '5' => .{ 0b11111, 0b10000, 0b11110, 0b00001, 0b00001, 0b10001, 0b01110 },
        '6' => .{ 0b01110, 0b10000, 0b11110, 0b10001, 0b10001, 0b10001, 0b01110 },
        '7' => .{ 0b11111, 0b00001, 0b00010, 0b00100, 0b01000, 0b01000, 0b01000 },
        '8' => .{ 0b01110, 0b10001, 0b10001, 0b01110, 0b10001, 0b10001, 0b01110 },
        '9' => .{ 0b01110, 0b10001, 0b10001, 0b01111, 0b00001, 0b00001, 0b01110 },
        '-' => .{ 0b00000, 0b00000, 0b00000, 0b11111, 0b00000, 0b00000, 0b00000 },
        '.' => .{ 0b00000, 0b00000, 0b00000, 0b00000, 0b00000, 0b01100, 0b01100 },
        ':' => .{ 0b00000, 0b01100, 0b01100, 0b00000, 0b01100, 0b01100, 0b00000 },
        '_' => .{ 0b00000, 0b00000, 0b00000, 0b00000, 0b00000, 0b00000, 0b11111 },
        else => .{ 0, 0, 0, 0, 0, 0, 0 },
    };
}
