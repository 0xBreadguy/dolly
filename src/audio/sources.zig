const std = @import("std");
const stage_mod = @import("../project/stage.zig");
const wav_mod = @import("wav.zig");
const dsp_mod = @import("dsp.zig");

const TWO_PI: f64 = 2.0 * std.math.pi;

/// Stable FNV-1a 64-bit hash so stem PRNG seeds depend on `meta.seed ^ hash(stem.id)`,
/// never on the stem's array index.
pub fn stemSeed(meta_seed: u32, stem_id: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (stem_id) |b| {
        h ^= b;
        h *%= 0x100000001b3;
    }
    return @as(u64, meta_seed) ^ h;
}

/// Parses scientific pitch notation (`"A0"`, `"A1"`, `"E2"`, `"C#3"`, `"Bb2"`, `"C4"`) into Hz.
pub fn parseNoteHz(note: []const u8) f64 {
    if (note.len < 2) return 55.0;
    const base_semi: i32 = switch (std.ascii.toUpper(note[0])) {
        'C' => 0,
        'D' => 2,
        'E' => 4,
        'F' => 5,
        'G' => 7,
        'A' => 9,
        'B' => 11,
        else => return 55.0,
    };
    var idx: usize = 1;
    var acc: i32 = 0;
    if (idx < note.len and (note[idx] == '#' or note[idx] == 'b')) {
        acc = if (note[idx] == '#') 1 else -1;
        idx += 1;
    }
    const octave = std.fmt.parseInt(i32, note[idx..], 10) catch 1;
    const midi = (octave + 1) * 12 + base_semi + acc;
    return 440.0 * std.math.pow(f64, 2.0, @as(f64, @floatFromInt(midi - 69)) / 12.0);
}

pub const RenderedSource = struct {
    buf: wav_mod.StereoBuffer,
    hit_times_sec: []f64,

    pub fn deinit(self: *RenderedSource, allocator: std.mem.Allocator) void {
        self.buf.deinit(allocator);
        allocator.free(self.hit_times_sec);
        self.hit_times_sec = &.{};
    }
};

/// Renders a single stem source into an exact-length 48 kHz f32 StereoBuffer.
pub fn renderSource(
    allocator: std.mem.Allocator,
    s: *const stage_mod.Stage,
    project_dir: []const u8,
    stem: *const stage_mod.AudioStem,
    total_frames: usize,
    allow_ffmpeg_fallback: bool,
) !RenderedSource {
    const seed = stemSeed(s.meta.seed, stem.id);
    return switch (stem.source) {
        .wav => |w| .{
            .buf = try renderWav(allocator, project_dir, &w, total_frames, allow_ffmpeg_fallback),
            .hit_times_sec = try allocator.alloc(f64, 0),
        },
        .hit => |h| try renderHits(allocator, s, project_dir, &h, total_frames, seed),
        .tone => |t| .{
            .buf = try renderTone(allocator, s, &t, total_frames, seed),
            .hit_times_sec = try allocator.alloc(f64, 0),
        },
        .noise => |n| .{
            .buf = try renderNoise(allocator, s, &n, total_frames, seed),
            .hit_times_sec = try allocator.alloc(f64, 0),
        },
    };
}

fn resolveWavPath(w: *const stage_mod.WavSource) []const u8 {
    if (w.active_take) |tid| {
        for (w.takes) |tk| {
            if (std.mem.eql(u8, tk.id, tid)) return tk.path;
        }
    }
    return w.path;
}

fn renderWav(
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    w: *const stage_mod.WavSource,
    total_frames: usize,
    allow_ffmpeg_fallback: bool,
) !wav_mod.StereoBuffer {
    var out = try wav_mod.StereoBuffer.initZero(allocator, total_frames);
    errdefer out.deinit(allocator);

    const rel_path = resolveWavPath(w);
    const full_path = try std.Io.Dir.path.join(allocator, &.{ project_dir, rel_path });
    defer allocator.free(full_path);

    var src = wav_mod.readWavStereo48k(allocator, full_path) catch |err| blk: {
        if (allow_ffmpeg_fallback and (err == error.UnsupportedSampleRate or err == error.InvalidWavHeader or err == error.UnsupportedWavFormat)) {
            break :blk try wav_mod.decodeViaFfmpeg48k(allocator, full_path);
        }
        return err;
    };
    defer src.deinit(allocator);

    if (src.frames == 0) return out;
    if (!std.math.isFinite(w.offset_sec) or @abs(w.offset_sec) > 3600.0) return error.InvalidAudioOffset;

    const offset_samples: isize = @intFromFloat(@round(w.offset_sec * wav_mod.SAMPLE_RATE_F64));
    for (0..total_frames) |i| {
        const src_pos: isize = @as(isize, @intCast(i)) - offset_samples;
        if (src_pos < 0) continue;
        const u_pos: usize = @intCast(src_pos);
        const s_idx: usize = if (w.loop)
            u_pos % src.frames
        else if (u_pos < src.frames)
            u_pos
        else
            continue;
        out.set(i, src.getL(s_idx), src.getR(s_idx));
    }
    return out;
}

/// Resolves trigger specs (`cue:<id>`, `state:<id>`, `state:*`, `t:<sec>`, `every:<sec>`)
/// into sorted, deduplicated timestamps within `[0, duration_sec)`.
fn resolveHitTimes(
    allocator: std.mem.Allocator,
    s: *const stage_mod.Stage,
    at: []const []const u8,
) ![]f64 {
    var list: std.ArrayList(f64) = .empty;
    defer list.deinit(allocator);

    const dur = s.meta.duration_sec;
    for (at) |spec| {
        if (std.mem.eql(u8, spec, "state:*") or std.mem.eql(u8, spec, "states")) {
            for (s.states) |st| {
                if (st.t_sec >= 0.0 and st.t_sec < dur) try list.append(allocator, st.t_sec);
            }
        } else if (std.mem.startsWith(u8, spec, "state:")) {
            const target = spec["state:".len..];
            for (s.states) |st| {
                if (std.mem.eql(u8, st.id, target) and st.t_sec >= 0.0 and st.t_sec < dur) {
                    try list.append(allocator, st.t_sec);
                }
            }
        } else if (std.mem.startsWith(u8, spec, "cue:")) {
            const target = spec["cue:".len..];
            for (s.cues) |c| {
                if (std.mem.eql(u8, c.id, target) and c.t_sec >= 0.0 and c.t_sec < dur) {
                    try list.append(allocator, c.t_sec);
                }
            }
        } else if (std.mem.startsWith(u8, spec, "t:")) {
            const t_val = std.fmt.parseFloat(f64, spec["t:".len..]) catch continue;
            if (std.math.isFinite(t_val) and t_val >= 0.0 and t_val < dur) {
                try list.append(allocator, t_val);
            }
        } else if (std.mem.startsWith(u8, spec, "every:")) {
            const step = std.fmt.parseFloat(f64, spec["every:".len..]) catch continue;
            if (std.math.isFinite(step) and step >= 0.05) {
                var k: usize = 0;
                while (true) : (k += 1) {
                    const t_val = @as(f64, @floatFromInt(k)) * step;
                    if (t_val >= dur - 1e-6) break;
                    try list.append(allocator, t_val);
                }
            }
        }
    }

    std.mem.sort(f64, list.items, {}, std.sort.asc(f64));
    // Deduplicate timestamps within 1 ms so overlapping triggers (e.g. every:0.5 + cue:2.0) don't double-fire
    var dedup: std.ArrayList(f64) = .empty;
    defer dedup.deinit(allocator);
    for (list.items) |t| {
        if (dedup.items.len == 0 or (t - dedup.items[dedup.items.len - 1]) > 0.001) {
            try dedup.append(allocator, t);
        }
    }
    return try dedup.toOwnedSlice(allocator);
}

fn renderHits(
    allocator: std.mem.Allocator,
    s: *const stage_mod.Stage,
    project_dir: []const u8,
    h: *const stage_mod.HitSource,
    total_frames: usize,
    seed: u64,
) !RenderedSource {
    var out = try wav_mod.StereoBuffer.initZero(allocator, total_frames);
    errdefer out.deinit(allocator);

    const times = try resolveHitTimes(allocator, s, h.at);
    errdefer allocator.free(times);

    var sample_wav: ?wav_mod.StereoBuffer = null;
    defer if (sample_wav) |*sw| sw.deinit(allocator);
    if (h.wav_path) |wp| {
        const full = try std.Io.Dir.path.join(allocator, &.{ project_dir, wp });
        defer allocator.free(full);
        sample_wav = try wav_mod.readWavStereo48k(allocator, full);
    }

    const decay_sec = std.math.clamp(@as(f64, h.decay_ms) * 0.001, 0.005, 0.500);
    const hit_len: usize = @intFromFloat(@round(@min(0.6, decay_sec * 4.5) * wav_mod.SAMPLE_RATE_F64));
    const f_start = std.math.clamp(@as(f64, h.pitch_hz), 60.0, 8000.0);
    const f_end = std.math.clamp(@as(f64, h.pitch_end_hz), 40.0, 6000.0);

    const is_knock = std.mem.eql(u8, h.voice, "knock");
    const is_tick = std.mem.eql(u8, h.voice, "tick");

    var rng = dsp_mod.SplitMix64.init(seed ^ 0x4849_5453_0001);

    for (times) |t_sec| {
        const start_idx: usize = @intFromFloat(@round(t_sec * wav_mod.SAMPLE_RATE_F64));
        if (start_idx >= total_frames) continue;

        if (sample_wav) |sw| {
            const n = @min(sw.frames, total_frames - start_idx);
            for (0..n) |k| {
                out.add(start_idx + k, sw.getL(k), sw.getR(k));
            }
            continue;
        }

        // Built-in deterministic transient voice (`click`, `knock`, or `tick` = burst + knock)
        var bp_l = dsp_mod.TptSvf{};
        var bp_r = dsp_mod.TptSvf{};
        var phase: f64 = 0.0;
        const n = @min(hit_len, total_frames - start_idx);

        for (0..n) |k| {
            const t = @as(f64, @floatFromInt(k)) / wav_mod.SAMPLE_RATE_F64;
            const env_noise = @exp(-t / (decay_sec * 0.38));
            const env_body = @exp(-t / decay_sec);

            const n_l = bp_l.process(rng.nextBipolar(), 2600.0, 3.2, .bandpass) * env_noise;
            const n_r = bp_r.process(rng.nextBipolar(), 2800.0, 3.2, .bandpass) * env_noise;

            const pitch_t = @exp(-t / @max(0.008, decay_sec * 0.55));
            const freq = f_end + (f_start - f_end) * pitch_t;
            phase += TWO_PI * freq / wav_mod.SAMPLE_RATE_F64;
            const body = @sin(phase) * env_body;

            const sig_l: f64 = if (is_knock)
                body * 0.72 + n_l * 0.25
            else if (is_tick)
                n_l * 0.58 + body * 0.48
            else
                n_l * 0.85 + body * 0.15;

            const sig_r: f64 = if (is_knock)
                body * 0.72 + n_r * 0.25
            else if (is_tick)
                n_r * 0.58 + body * 0.48
            else
                n_r * 0.85 + body * 0.15;

            out.add(start_idx + k, @floatCast(sig_l), @floatCast(sig_r));
        }
    }

    return .{
        .buf = out,
        .hit_times_sec = times,
    };
}

/// PolyBLEP residual for anti-aliased sawtooth generation in pure f64.
inline fn polyBlep(t: f64, dt: f64) f64 {
    if (t < dt) {
        const x = t / dt;
        return x + x - x * x - 1.0;
    } else if (t > 1.0 - dt) {
        const x = (t - 1.0) / dt;
        return x * x + x + x + 1.0;
    }
    return 0.0;
}

fn renderTone(
    allocator: std.mem.Allocator,
    s: *const stage_mod.Stage,
    t_spec: *const stage_mod.ToneSource,
    total_frames: usize,
    seed: u64,
) !wav_mod.StereoBuffer {
    var out = try wav_mod.StereoBuffer.initZero(allocator, total_frames);
    errdefer out.deinit(allocator);

    if (t_spec.notes.len == 0) return out;

    const start_sec = @max(0.0, t_spec.start_sec);
    const end_sec = @min(s.meta.duration_sec, t_spec.end_sec orelse s.meta.duration_sec);
    if (end_sec <= start_sec) return out;

    const start_idx: usize = @min(total_frames, @as(usize, @intFromFloat(@round(start_sec * wav_mod.SAMPLE_RATE_F64))));
    const end_idx: usize = @min(total_frames, @as(usize, @intFromFloat(@round(end_sec * wav_mod.SAMPLE_RATE_F64))));
    const atk_sec = @max(0.002, @as(f64, t_spec.attack_sec));
    const rel_sec = @max(0.002, @as(f64, t_spec.release_sec));

    const wave_saw = std.mem.eql(u8, t_spec.wave, "saw");
    const wave_tri = std.mem.eql(u8, t_spec.wave, "triangle");
    const detune_ratio = std.math.pow(f64, 2.0, @as(f64, t_spec.detune_cents) / 1200.0);

    var rng = dsp_mod.SplitMix64.init(seed ^ 0x544F_4E45_0001);
    const max_voices: usize = @min(t_spec.notes.len, 8);
    var phase_l: [8]f64 = @splat(0.0);
    var phase_r: [8]f64 = @splat(0.0);
    var freq_l: [8]f64 = @splat(0.0);
    var freq_r: [8]f64 = @splat(0.0);

    for (0..max_voices) |v| {
        const f0 = parseNoteHz(t_spec.notes[v]);
        freq_l[v] = f0 / detune_ratio;
        freq_r[v] = f0 * detune_ratio;
        // Seeded deterministic initial phases avoid unnatural unison spike at sample 0
        phase_l[v] = (rng.nextBipolar() + 1.0) * 0.5;
        phase_r[v] = (rng.nextBipolar() + 1.0) * 0.5;
    }

    const norm = 0.55 / @sqrt(@as(f64, @floatFromInt(max_voices)));

    for (start_idx..end_idx) |i| {
        const t = @as(f64, @floatFromInt(i)) / wav_mod.SAMPLE_RATE_F64;
        const from_start = t - start_sec;
        const to_end = end_sec - t;
        const env_a = @min(1.0, from_start / atk_sec);
        const env_r = @min(1.0, to_end / rel_sec);
        // Smooth cosine-shaped attack/release envelope
        const env = (0.5 - 0.5 * @cos(std.math.pi * env_a)) * (0.5 - 0.5 * @cos(std.math.pi * env_r));

        var acc_l: f64 = 0.0;
        var acc_r: f64 = 0.0;

        for (0..max_voices) |v| {
            const dt_l = freq_l[v] / wav_mod.SAMPLE_RATE_F64;
            const dt_r = freq_r[v] / wav_mod.SAMPLE_RATE_F64;

            const sl: f64 = if (wave_saw)
                (2.0 * phase_l[v] - 1.0) - polyBlep(phase_l[v], dt_l)
            else if (wave_tri)
                4.0 * @abs(phase_l[v] - 0.5) - 1.0
            else
                @sin(TWO_PI * phase_l[v]);

            const sr: f64 = if (wave_saw)
                (2.0 * phase_r[v] - 1.0) - polyBlep(phase_r[v], dt_r)
            else if (wave_tri)
                4.0 * @abs(phase_r[v] - 0.5) - 1.0
            else
                @sin(TWO_PI * phase_r[v]);

            acc_l += sl;
            acc_r += sr;

            phase_l[v] += dt_l;
            if (phase_l[v] >= 1.0) phase_l[v] -= 1.0;
            phase_r[v] += dt_r;
            if (phase_r[v] >= 1.0) phase_r[v] -= 1.0;
        }

        out.set(i, @floatCast(acc_l * norm * env), @floatCast(acc_r * norm * env));
    }

    return out;
}

fn renderNoise(
    allocator: std.mem.Allocator,
    s: *const stage_mod.Stage,
    n_spec: *const stage_mod.NoiseSource,
    total_frames: usize,
    seed: u64,
) !wav_mod.StereoBuffer {
    var out = try wav_mod.StereoBuffer.initZero(allocator, total_frames);
    errdefer out.deinit(allocator);

    const start_sec = @max(0.0, n_spec.start_sec);
    const end_sec = @min(s.meta.duration_sec, n_spec.end_sec orelse s.meta.duration_sec);
    if (end_sec <= start_sec) return out;

    const start_idx: usize = @min(total_frames, @as(usize, @intFromFloat(@round(start_sec * wav_mod.SAMPLE_RATE_F64))));
    const end_idx: usize = @min(total_frames, @as(usize, @intFromFloat(@round(end_sec * wav_mod.SAMPLE_RATE_F64))));
    const atk_sec = @max(0.002, @as(f64, n_spec.attack_sec));
    const rel_sec = @max(0.002, @as(f64, n_spec.release_sec));

    const is_pink = std.mem.eql(u8, n_spec.color, "pink");
    const is_brown = std.mem.eql(u8, n_spec.color, "brown");

    var rng = dsp_mod.SplitMix64.init(seed ^ 0x4E4F_4953_0001);
    // Paul Kellet pink-noise filter state per channel
    var b0_l: f64 = 0.0;
    var b1_l: f64 = 0.0;
    var b2_l: f64 = 0.0;
    var b3_l: f64 = 0.0;
    var b4_l: f64 = 0.0;
    var b5_l: f64 = 0.0;
    var b6_l: f64 = 0.0;
    var b0_r: f64 = 0.0;
    var b1_r: f64 = 0.0;
    var b2_r: f64 = 0.0;
    var b3_r: f64 = 0.0;
    var b4_r: f64 = 0.0;
    var b5_r: f64 = 0.0;
    var b6_r: f64 = 0.0;
    var brown_l: f64 = 0.0;
    var brown_r: f64 = 0.0;

    for (start_idx..end_idx) |i| {
        const t = @as(f64, @floatFromInt(i)) / wav_mod.SAMPLE_RATE_F64;
        const env_a = @min(1.0, (t - start_sec) / atk_sec);
        const env_r = @min(1.0, (end_sec - t) / rel_sec);
        const env = env_a * env_r;

        const wl = rng.nextBipolar();
        const wr = rng.nextBipolar();

        var sl: f64 = wl * 0.45;
        var sr: f64 = wr * 0.45;

        if (is_pink) {
            b0_l = 0.99886 * b0_l + wl * 0.0555179;
            b1_l = 0.99332 * b1_l + wl * 0.0750759;
            b2_l = 0.96900 * b2_l + wl * 0.1538520;
            b3_l = 0.86650 * b3_l + wl * 0.3104856;
            b4_l = 0.55000 * b4_l + wl * 0.5329522;
            b5_l = -0.7616 * b5_l - wl * 0.0168980;
            sl = (b0_l + b1_l + b2_l + b3_l + b4_l + b5_l + b6_l + wl * 0.5362) * 0.11;
            b6_l = wl * 0.115926;

            b0_r = 0.99886 * b0_r + wr * 0.0555179;
            b1_r = 0.99332 * b1_r + wr * 0.0750759;
            b2_r = 0.96900 * b2_r + wr * 0.1538520;
            b3_r = 0.86650 * b3_r + wr * 0.3104856;
            b4_r = 0.55000 * b4_r + wr * 0.5329522;
            b5_r = -0.7616 * b5_r - wr * 0.0168980;
            sr = (b0_r + b1_r + b2_r + b3_r + b4_r + b5_r + b6_r + wr * 0.5362) * 0.11;
            b6_r = wr * 0.115926;
        } else if (is_brown) {
            brown_l = (brown_l + 0.02 * wl) / 1.02;
            brown_r = (brown_r + 0.02 * wr) / 1.02;
            sl = brown_l * 2.4;
            sr = brown_r * 2.4;
        }

        out.set(i, @floatCast(sl * env), @floatCast(sr * env));
    }

    return out;
}
