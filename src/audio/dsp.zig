const std = @import("std");
const wav_mod = @import("wav.zig");
const stage_mod = @import("../project/stage.zig");

const PI: f64 = std.math.pi;
const TWO_PI: f64 = 2.0 * std.math.pi;

pub fn dbToLinear(db: f64) f64 {
    return std.math.pow(f64, 10.0, db / 20.0);
}

pub fn linearToDb(lin: f64) f64 {
    if (lin <= 1e-12) return -120.0;
    return 20.0 * @log10(lin);
}

/// Zavalishin TPT (Topology-Preserving Transform) State-Variable Filter.
/// Unconditionally stable under fast per-sample cutoff modulation (no zipper clicks or blowups).
pub const TptSvf = struct {
    ic1eq: f64 = 0.0,
    ic2eq: f64 = 0.0,

    pub const Mode = enum { lowpass, highpass, bandpass };

    pub inline fn process(self: *TptSvf, x: f64, cutoff_hz: f64, q: f64, mode: Mode) f64 {
        const fc = std.math.clamp(cutoff_hz, 12.0, 21_500.0);
        const q_clamped = std.math.clamp(q, 0.25, 18.0);
        const g = @tan(PI * fc / wav_mod.SAMPLE_RATE_F64);
        const k = 1.0 / q_clamped;
        const a1 = 1.0 / (1.0 + g * (g + k));
        const a2 = g * a1;
        const a3 = g * a2;

        const v3 = x - self.ic2eq;
        const v1 = a1 * self.ic1eq + a2 * v3;
        const v2 = self.ic2eq + a2 * self.ic1eq + a3 * v3;
        self.ic1eq = 2.0 * v1 - self.ic1eq;
        self.ic2eq = 2.0 * v2 - self.ic2eq;

        return switch (mode) {
            .lowpass => v2,
            .bandpass => v1,
            .highpass => x - k * v1 - v2,
        };
    }
};

pub const StereoSvf = struct {
    l: TptSvf = .{},
    r: TptSvf = .{},

    pub inline fn process(self: *StereoSvf, in_l: f64, in_r: f64, cutoff_hz: f64, q: f64, mode: TptSvf.Mode) [2]f64 {
        return .{
            self.l.process(in_l, cutoff_hz, q, mode),
            self.r.process(in_r, cutoff_hz, q, mode),
        };
    }
};

/// Static 2nd-order Audio EQ Cookbook biquad (peak / low_shelf / high_shelf — never modulated).
pub const StaticBiquad = struct {
    b0: f64 = 1.0,
    b1: f64 = 0.0,
    b2: f64 = 0.0,
    a1: f64 = 0.0,
    a2: f64 = 0.0,
    z1_l: f64 = 0.0,
    z2_l: f64 = 0.0,
    z1_r: f64 = 0.0,
    z2_r: f64 = 0.0,

    pub fn fromEqBand(band: stage_mod.EqBand) StaticBiquad {
        const fc = std.math.clamp(@as(f64, band.freq_hz), 20.0, 20_000.0);
        const q = std.math.clamp(@as(f64, band.q), 0.25, 16.0);
        const gain_db = std.math.clamp(@as(f64, band.gain_db), -24.0, 24.0);
        if (@abs(gain_db) < 1e-4) return .{};

        const A = std.math.pow(f64, 10.0, gain_db / 40.0);
        const w0 = TWO_PI * fc / wav_mod.SAMPLE_RATE_F64;
        const cos_w0 = @cos(w0);
        const sin_w0 = @sin(w0);
        const alpha = sin_w0 / (2.0 * q);

        var b0: f64 = 1.0;
        var b1: f64 = 0.0;
        var b2: f64 = 0.0;
        var a0: f64 = 1.0;
        var a1: f64 = 0.0;
        var a2: f64 = 0.0;

        if (std.mem.eql(u8, band.kind, "low_shelf")) {
            const sq = 2.0 * @sqrt(A) * alpha;
            b0 = A * ((A + 1.0) - (A - 1.0) * cos_w0 + sq);
            b1 = 2.0 * A * ((A - 1.0) - (A + 1.0) * cos_w0);
            b2 = A * ((A + 1.0) - (A - 1.0) * cos_w0 - sq);
            a0 = (A + 1.0) + (A - 1.0) * cos_w0 + sq;
            a1 = -2.0 * ((A - 1.0) + (A + 1.0) * cos_w0);
            a2 = (A + 1.0) + (A - 1.0) * cos_w0 - sq;
        } else if (std.mem.eql(u8, band.kind, "high_shelf")) {
            const sq = 2.0 * @sqrt(A) * alpha;
            b0 = A * ((A + 1.0) + (A - 1.0) * cos_w0 + sq);
            b1 = -2.0 * A * ((A - 1.0) + (A + 1.0) * cos_w0);
            b2 = A * ((A + 1.0) + (A - 1.0) * cos_w0 - sq);
            a0 = (A + 1.0) - (A - 1.0) * cos_w0 + sq;
            a1 = 2.0 * ((A - 1.0) - (A + 1.0) * cos_w0);
            a2 = (A + 1.0) - (A - 1.0) * cos_w0 - sq;
        } else {
            // Peaking EQ
            b0 = 1.0 + alpha * A;
            b1 = -2.0 * cos_w0;
            b2 = 1.0 - alpha * A;
            a0 = 1.0 + alpha / A;
            a1 = -2.0 * cos_w0;
            a2 = 1.0 - alpha / A;
        }

        return .{
            .b0 = b0 / a0,
            .b1 = b1 / a0,
            .b2 = b2 / a0,
            .a1 = a1 / a0,
            .a2 = a2 / a0,
        };
    }

    pub inline fn processStereo(self: *StaticBiquad, in_l: f64, in_r: f64) [2]f64 {
        const out_l = self.b0 * in_l + self.z1_l;
        self.z1_l = self.b1 * in_l - self.a1 * out_l + self.z2_l;
        self.z2_l = self.b2 * in_l - self.a2 * out_l;

        const out_r = self.b0 * in_r + self.z1_r;
        self.z1_r = self.b1 * in_r - self.a1 * out_r + self.z2_r;
        self.z2_r = self.b2 * in_r - self.a2 * out_r;

        return .{ out_l, out_r };
    }
};

// ---------------------------------------------------------------------------
// Deterministic Pure-Zig Radix-2 FFT + Offline Partitioned Overlap-Add Reverb
// ---------------------------------------------------------------------------

pub const Complex = struct {
    re: f64,
    im: f64,
};

/// In-place iterative Cooley-Tukey radix-2 FFT (`n` must be a power of 2).
pub fn fftInPlace(buf: []Complex, inverse: bool) void {
    const n = buf.len;
    if (n <= 1) return;

    // Bit-reversal permutation
    var j: usize = 0;
    for (1..n) |i| {
        var bit = n >> 1;
        while ((j & bit) != 0) : (bit >>= 1) {
            j ^= bit;
        }
        j ^= bit;
        if (i < j) {
            const tmp = buf[i];
            buf[i] = buf[j];
            buf[j] = tmp;
        }
    }

    var len: usize = 2;
    while (len <= n) : (len <<= 1) {
        const half = len >> 1;
        const sign: f64 = if (inverse) 1.0 else -1.0;
        const ang = sign * TWO_PI / @as(f64, @floatFromInt(len));
        const wlen_re = @cos(ang);
        const wlen_im = @sin(ang);

        var start: usize = 0;
        while (start < n) : (start += len) {
            var w_re: f64 = 1.0;
            var w_im: f64 = 0.0;
            for (0..half) |k| {
                const u = buf[start + k];
                const v = buf[start + k + half];
                const t_re = v.re * w_re - v.im * w_im;
                const t_im = v.re * w_im + v.im * w_re;
                buf[start + k] = .{ .re = u.re + t_re, .im = u.im + t_im };
                buf[start + k + half] = .{ .re = u.re - t_re, .im = u.im - t_im };

                const next_re = w_re * wlen_re - w_im * wlen_im;
                const next_im = w_re * wlen_im + w_im * wlen_re;
                w_re = next_re;
                w_im = next_im;
            }
        }
    }

    if (inverse) {
        const inv_n = 1.0 / @as(f64, @floatFromInt(n));
        for (buf) |*c| {
            c.re *= inv_n;
            c.im *= inv_n;
        }
    }
}

/// Deterministic SplitMix64 PRNG for seeded IRs and procedural noise/hits.
pub const SplitMix64 = struct {
    state: u64,

    pub fn init(seed: u64) SplitMix64 {
        return .{ .state = if (seed == 0) 0x9E37_79B9_7F4A_7C15 else seed };
    }

    pub inline fn nextU64(self: *SplitMix64) u64 {
        self.state +%= 0x9E37_79B9_7F4A_7C15;
        var z = self.state;
        z = (z ^ (z >> 30)) *% 0xBF58_476D_1CE4_E5B9;
        z = (z ^ (z >> 27)) *% 0x94D0_49BB_1331_11EB;
        return z ^ (z >> 31);
    }

    /// Uniform float in [-1.0, 1.0).
    pub inline fn nextBipolar(self: *SplitMix64) f64 {
        const u = self.nextU64() >> 11; // 53 bits of precision
        return (@as(f64, @floatFromInt(u)) * (1.0 / 9007199254740992.0)) * 2.0 - 1.0;
    }
};

/// Generates a deterministic, decorrelated stereo room impulse response from `NoiseIrSpec`.
/// Normalized to unit RMS energy so `return_db` stays predictable regardless of `rt60_sec`.
pub fn generateRoomIr(
    allocator: std.mem.Allocator,
    spec: stage_mod.NoiseIrSpec,
    seed: u32,
) !wav_mod.StereoBuffer {
    const rt60 = std.math.clamp(@as(f64, spec.rt60_sec), 0.1, 12.0);
    const predelay_ms = std.math.clamp(@as(f64, spec.predelay_ms), 0.0, 200.0);
    const damp_hz = std.math.clamp(@as(f64, spec.damping_hz), 400.0, 20_000.0);

    const predelay_samples: usize = @intFromFloat(@round(predelay_ms * 0.001 * wav_mod.SAMPLE_RATE_F64));
    const decay_samples: usize = @intFromFloat(@round(rt60 * wav_mod.SAMPLE_RATE_F64));
    const total_frames = predelay_samples + decay_samples;

    var ir = try wav_mod.StereoBuffer.initZero(allocator, total_frames);
    errdefer ir.deinit(allocator);

    var rng = SplitMix64.init(@as(u64, seed) ^ 0x524F_4F4D_4952_0001);
    // Exponential decay to -60 dB at rt60: exp(-ln(1000) * t / rt60)
    const decay_k = 6.907755278982137 / rt60;
    const damp_alpha = 1.0 - @exp(-TWO_PI * damp_hz / wav_mod.SAMPLE_RATE_F64);

    var lp_l: f64 = 0.0;
    var lp_r: f64 = 0.0;
    var energy_l: f64 = 0.0;
    var energy_r: f64 = 0.0;

    for (0..decay_samples) |i| {
        const t = @as(f64, @floatFromInt(i)) / wav_mod.SAMPLE_RATE_F64;
        // 8 ms soft attack prevents harsh impulse click at predelay boundary
        const atk = @min(1.0, t / 0.008);
        const env = atk * @exp(-decay_k * t);

        const nl = rng.nextBipolar() * env;
        const nr = rng.nextBipolar() * env;
        lp_l += (nl - lp_l) * damp_alpha;
        lp_r += (nr - lp_r) * damp_alpha;

        const idx = predelay_samples + i;
        ir.set(idx, @floatCast(lp_l), @floatCast(lp_r));
        energy_l += lp_l * lp_l;
        energy_r += lp_r * lp_r;
    }

    const norm = 1.0 / @sqrt(@max(1e-12, 0.5 * (energy_l + energy_r)));
    for (ir.samples) |*s| {
        s.* = @floatCast(@as(f64, s.*) * norm);
    }
    return ir;
}

/// Offline uniform-partitioned FFT overlap-add stereo convolution (`B = 4096`, `N = 8192`).
/// Truncates cleanly to `input.frames` (canonical duration invariant).
pub fn convolveStereo(
    allocator: std.mem.Allocator,
    input: *const wav_mod.StereoBuffer,
    ir: *const wav_mod.StereoBuffer,
) !wav_mod.StereoBuffer {
    var out = try wav_mod.StereoBuffer.initZero(allocator, input.frames);
    errdefer out.deinit(allocator);
    if (input.frames == 0 or ir.frames == 0) return out;

    const B: usize = 4096;
    const N: usize = B * 2;
    const n_in_blocks = (input.frames + B - 1) / B;
    const n_ir_blocks = (ir.frames + B - 1) / B;

    // Pre-FFT IR partitions (L and R)
    const ir_fft_l = try allocator.alloc(Complex, n_ir_blocks * N);
    defer allocator.free(ir_fft_l);
    const ir_fft_r = try allocator.alloc(Complex, n_ir_blocks * N);
    defer allocator.free(ir_fft_r);

    for (0..n_ir_blocks) |p| {
        const sl_l = ir_fft_l[p * N .. (p + 1) * N];
        const sl_r = ir_fft_r[p * N .. (p + 1) * N];
        @memset(sl_l, .{ .re = 0.0, .im = 0.0 });
        @memset(sl_r, .{ .re = 0.0, .im = 0.0 });
        const base = p * B;
        const count = @min(B, ir.frames - base);
        for (0..count) |k| {
            sl_l[k].re = ir.getL(base + k);
            sl_r[k].re = ir.getR(base + k);
        }
        fftInPlace(sl_l, false);
        fftInPlace(sl_r, false);
    }

    // Pre-FFT input partitions (L and R)
    const in_fft_l = try allocator.alloc(Complex, n_in_blocks * N);
    defer allocator.free(in_fft_l);
    const in_fft_r = try allocator.alloc(Complex, n_in_blocks * N);
    defer allocator.free(in_fft_r);

    for (0..n_in_blocks) |b| {
        const sl_l = in_fft_l[b * N .. (b + 1) * N];
        const sl_r = in_fft_r[b * N .. (b + 1) * N];
        @memset(sl_l, .{ .re = 0.0, .im = 0.0 });
        @memset(sl_r, .{ .re = 0.0, .im = 0.0 });
        const base = b * B;
        const count = @min(B, input.frames - base);
        for (0..count) |k| {
            sl_l[k].re = input.getL(base + k);
            sl_r[k].re = input.getR(base + k);
        }
        fftInPlace(sl_l, false);
        fftInPlace(sl_r, false);
    }

    const acc_l = try allocator.alloc(Complex, N);
    defer allocator.free(acc_l);
    const acc_r = try allocator.alloc(Complex, N);
    defer allocator.free(acc_r);

    // Convolve each output block `m = b + p` in frequency domain and overlap-add into `out`
    for (0..n_in_blocks) |m| {
        @memset(acc_l, .{ .re = 0.0, .im = 0.0 });
        @memset(acc_r, .{ .re = 0.0, .im = 0.0 });

        const p_max = @min(m + 1, n_ir_blocks);
        for (0..p_max) |p| {
            const b = m - p;
            const xl = in_fft_l[b * N .. (b + 1) * N];
            const xr = in_fft_r[b * N .. (b + 1) * N];
            const hl = ir_fft_l[p * N .. (p + 1) * N];
            const hr = ir_fft_r[p * N .. (p + 1) * N];
            for (0..N) |k| {
                acc_l[k].re += xl[k].re * hl[k].re - xl[k].im * hl[k].im;
                acc_l[k].im += xl[k].re * hl[k].im + xl[k].im * hl[k].re;
                acc_r[k].re += xr[k].re * hr[k].re - xr[k].im * hr[k].im;
                acc_r[k].im += xr[k].re * hr[k].im + xr[k].im * hr[k].re;
            }
        }

        fftInPlace(acc_l, true);
        fftInPlace(acc_r, true);

        const out_base = m * B;
        const copy_len = @min(N, input.frames - out_base);
        for (0..copy_len) |k| {
            out.add(out_base + k, @floatCast(acc_l[k].re), @floatCast(acc_r[k].re));
        }
    }

    return out;
}

// ---------------------------------------------------------------------------
// 4x Oversampled Windowed-Sinc True-Peak Measurement & Lookahead Limiter
// ---------------------------------------------------------------------------

const TP_TAPS: usize = 12;
const TP_HALF: usize = TP_TAPS / 2;

/// 4-phase 12-tap Hann-windowed sinc polyphase bank (exact ITU-R BS.1770 4x interpolation).
const TP_COEFFS: [4][TP_TAPS]f64 = blk: {
    @setEvalBranchQuota(50_000);
    var table: [4][TP_TAPS]f64 = undefined;
    for (0..4) |phase| {
        const frac: f64 = @as(f64, @floatFromInt(phase)) * 0.25;
        var sum: f64 = 0.0;
        for (0..TP_TAPS) |k| {
            const x = @as(f64, @floatFromInt(k)) - (@as(f64, @floatFromInt(TP_HALF)) - 1.0) - frac;
            const sinc = if (@abs(x) < 1e-12) 1.0 else @sin(PI * x) / (PI * x);
            const win = 0.5 * (1.0 - @cos(TWO_PI * (@as(f64, @floatFromInt(k)) + 0.5) / @as(f64, @floatFromInt(TP_TAPS))));
            table[phase][k] = sinc * win;
            sum += table[phase][k];
        }
        for (0..TP_TAPS) |k| {
            table[phase][k] /= sum;
        }
    }
    break :blk table;
};

/// Evaluates the 4x oversampled true peak magnitude at frame `idx` (max of L and R across 4 phases).
pub fn truePeakAtFrame(buf: *const wav_mod.StereoBuffer, idx: usize) f64 {
    var peak: f64 = 0.0;
    for (0..4) |phase| {
        var acc_l: f64 = 0.0;
        var acc_r: f64 = 0.0;
        for (0..TP_TAPS) |k| {
            const rel: isize = @as(isize, @intCast(idx)) + @as(isize, @intCast(k)) - @as(isize, @intCast(TP_HALF - 1));
            if (rel >= 0 and rel < @as(isize, @intCast(buf.frames))) {
                const u: usize = @intCast(rel);
                const c = TP_COEFFS[phase][k];
                acc_l += @as(f64, buf.getL(u)) * c;
                acc_r += @as(f64, buf.getR(u)) * c;
            }
        }
        peak = @max(peak, @max(@abs(acc_l), @abs(acc_r)));
    }
    return peak;
}

/// Computes overall 4x oversampled true peak (linear amplitude) across the entire stereo buffer.
pub fn measureTruePeakLinear(buf: *const wav_mod.StereoBuffer) f64 {
    var peak: f64 = 0.0;
    for (0..buf.frames) |i| {
        const p = truePeakAtFrame(buf, i);
        if (p > peak) peak = p;
    }
    return peak;
}

/// Offline 4x-oversampled true-peak lookahead limiter with smooth zero-overshoot gain envelope.
/// Clamps inter-sample peaks strictly at `ceiling_dbtp` without hard-clipping distortion.
pub fn applyTruePeakLimiter(allocator: std.mem.Allocator, buf: *wav_mod.StereoBuffer, ceiling_dbtp: f64) !void {
    if (buf.frames == 0) return;
    const ceiling = dbToLinear(ceiling_dbtp);
    if (ceiling <= 0.0) return;

    const n = buf.frames;
    const raw_gain = try allocator.alloc(f32, n);
    defer allocator.free(raw_gain);

    // 1. Instantaneous required gain at every frame from 4x true-peak envelope
    var any_over = false;
    for (0..n) |i| {
        const tp = truePeakAtFrame(buf, i);
        if (tp > ceiling) {
            raw_gain[i] = @floatCast(ceiling / tp);
            any_over = true;
        } else {
            raw_gain[i] = 1.0;
        }
    }
    if (!any_over) return;

    // 2. Sliding-window minimum over a 5 ms lookahead neighborhood (`radius = 120` samples)
    //    so gain dips smoothly ahead of transients.
    const radius: usize = 120;
    const smooth_gain = try allocator.alloc(f32, n);
    defer allocator.free(smooth_gain);

    // Forward release + backward attack envelope passes (O(N), monotonic, guaranteed <= raw_gain[i])
    const rel_coeff = @exp(-1.0 / (0.060 * wav_mod.SAMPLE_RATE_F64));
    const atk_coeff = @exp(-1.0 / (@as(f64, @floatFromInt(radius)) * 0.5));

    // Backward pass prepares smooth lookahead ramp down before peaks
    var g: f64 = 1.0;
    var i: usize = n;
    while (i > 0) {
        i -= 1;
        const req: f64 = raw_gain[i];
        if (req < g) {
            g = req;
        } else {
            g = 1.0 - (1.0 - g) * atk_coeff;
            if (req < g) g = req;
        }
        smooth_gain[i] = @floatCast(g);
    }

    // Forward pass applies smooth 60 ms release after peaks
    g = 1.0;
    for (0..n) |idx| {
        const req: f64 = smooth_gain[idx];
        if (req < g) {
            g = req;
        } else {
            g = 1.0 - (1.0 - g) * rel_coeff;
            if (req < g) g = req;
        }
        smooth_gain[idx] = @floatCast(g);
    }

    // 3. Apply smoothed gain envelope
    for (0..n) |idx| {
        const gain = smooth_gain[idx];
        buf.samples[idx * 2] *= gain;
        buf.samples[idx * 2 + 1] *= gain;
    }

    // 4. Final safety verification pass (catches any tiny residual from filter ringing after gain change)
    const final_tp = measureTruePeakLinear(buf);
    if (final_tp > ceiling) {
        const trim: f32 = @floatCast((ceiling * 0.999) / final_tp);
        for (buf.samples) |*s| s.* *= trim;
    }
}
