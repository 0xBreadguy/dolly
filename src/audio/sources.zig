const std = @import("std");
const stage_mod = @import("../project/stage.zig");
const wav_mod = @import("wav.zig");
const dsp_mod = @import("dsp.zig");

const TWO_PI: f64 = 2.0 * std.math.pi;

fn fnv1a64(bytes: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (bytes) |b| {
        h ^= b;
        h *%= 0x100000001b3;
    }
    return h;
}

/// Stable FNV-1a 64-bit hash so stem PRNG seeds depend on `meta.seed ^ hash(stem.id)`,
/// never on the stem's array index.
pub fn stemSeed(meta_seed: u32, stem_id: []const u8) u64 {
    return @as(u64, meta_seed) ^ fnv1a64(stem_id);
}

fn mix64(x_in: u64) u64 {
    var z = x_in +% 0x9e3779b97f4a7c15;
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
    return z ^ (z >> 31);
}

/// Maps a mixed 64-bit hash to a deterministic uniform value in `[-1.0, 1.0]`.
fn unitBipolar(h: u64) f64 {
    const mant = @as(f64, @floatFromInt(h >> 11)) * (1.0 / 9007199254740992.0); // [0, 1)
    return mant * 2.0 - 1.0;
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

const HitEvent = struct {
    t_sec: f64,
    trigger_key: u64,
};

fn cueMatchesPattern(cue_id: []const u8, pattern: []const u8) bool {
    if (std.mem.eql(u8, pattern, "*")) return true;
    if (pattern.len > 0 and pattern[pattern.len - 1] == '*') {
        return std.mem.startsWith(u8, cue_id, pattern[0 .. pattern.len - 1]);
    }
    return std.mem.eql(u8, cue_id, pattern);
}

/// Resolves trigger specs (`cue:<id>`, `cue:<prefix>*`, `cue:*`, `state:<id>`, `state:*`,
/// `t:<sec>`, `every:<sec>`) into sorted, deduplicated events within `[0, duration_sec)`.
fn resolveHitEvents(
    allocator: std.mem.Allocator,
    s: *const stage_mod.Stage,
    at: []const []const u8,
) ![]HitEvent {
    var list: std.ArrayList(HitEvent) = .empty;
    defer list.deinit(allocator);

    const dur = s.meta.duration_sec;
    for (at) |spec| {
        if (std.mem.eql(u8, spec, "state:*") or std.mem.eql(u8, spec, "states")) {
            for (s.primaryStates()) |st| {
                if (st.t_sec >= 0.0 and st.t_sec < dur) {
                    try list.append(allocator, .{ .t_sec = st.t_sec, .trigger_key = fnv1a64(st.id) ^ 0x5354_4154_0001 });
                }
            }
        } else if (std.mem.startsWith(u8, spec, "state:")) {
            const target = spec["state:".len..];
            for (s.primaryStates()) |st| {
                if (std.mem.eql(u8, st.id, target) and st.t_sec >= 0.0 and st.t_sec < dur) {
                    try list.append(allocator, .{ .t_sec = st.t_sec, .trigger_key = fnv1a64(st.id) ^ 0x5354_4154_0001 });
                }
            }
            if (s.objects) |objs| {
                for (objs[1..]) |obj| {
                    for (obj.states) |st| {
                        if (std.mem.eql(u8, st.id, target) and st.t_sec >= 0.0 and st.t_sec < dur) {
                            try list.append(allocator, .{ .t_sec = st.t_sec, .trigger_key = fnv1a64(st.id) ^ 0x5354_4154_0001 });
                        }
                    }
                }
            }
        } else if (std.mem.startsWith(u8, spec, "cue:")) {
            const pattern = spec["cue:".len..];
            for (s.cues) |c| {
                if (cueMatchesPattern(c.id, pattern) and c.t_sec >= 0.0 and c.t_sec < dur) {
                    try list.append(allocator, .{ .t_sec = c.t_sec, .trigger_key = fnv1a64(c.id) ^ 0x4355_455F_0002 });
                }
            }
        } else if (std.mem.startsWith(u8, spec, "t:")) {
            const raw = spec["t:".len..];
            const t_val = std.fmt.parseFloat(f64, raw) catch continue;
            if (std.math.isFinite(t_val) and t_val >= 0.0 and t_val < dur) {
                try list.append(allocator, .{ .t_sec = t_val, .trigger_key = fnv1a64(raw) ^ 0x5449_4D45_0003 });
            }
        } else if (std.mem.startsWith(u8, spec, "every:")) {
            const step = std.fmt.parseFloat(f64, spec["every:".len..]) catch continue;
            if (std.math.isFinite(step) and step >= 0.05) {
                var k: usize = 0;
                while (true) : (k += 1) {
                    const t_val = @as(f64, @floatFromInt(k)) * step;
                    if (t_val >= dur - 1e-6) break;
                    try list.append(allocator, .{
                        .t_sec = t_val,
                        .trigger_key = mix64(@as(u64, k) ^ 0x4556_4552_5904),
                    });
                }
            }
        }
    }

    std.mem.sort(HitEvent, list.items, {}, struct {
        fn lessThan(_: void, a: HitEvent, b: HitEvent) bool {
            if (a.t_sec != b.t_sec) return a.t_sec < b.t_sec;
            return a.trigger_key < b.trigger_key;
        }
    }.lessThan);
    // Deduplicate timestamps within 1 ms so overlapping triggers (e.g. every:0.5 + cue:2.0) don't double-fire
    var dedup: std.ArrayList(HitEvent) = .empty;
    defer dedup.deinit(allocator);
    for (list.items) |ev| {
        if (dedup.items.len == 0 or (ev.t_sec - dedup.items[dedup.items.len - 1].t_sec) > 0.001) {
            try dedup.append(allocator, ev);
        }
    }
    return try dedup.toOwnedSlice(allocator);
}

const PerHitParams = struct {
    pitch_ratio: f64 = 1.0,
    gain_scale: f64 = 1.0,
    pan_l: f64 = 1.0,
    pan_r: f64 = 1.0,
    decay_scale: f64 = 1.0,
    noise_rng: dsp_mod.SplitMix64,
};

fn derivePerHitParams(stem_seed: u64, trigger_key: u64, variation: ?stage_mod.HitVariation) PerHitParams {
    const hit_seed = mix64(stem_seed ^ 0x5549_4849_5453_0001 ^ trigger_key);
    var p = PerHitParams{
        .noise_rng = dsp_mod.SplitMix64.init(mix64(hit_seed ^ 0x4E4F_4953_4505)),
    };
    if (variation) |v| {
        const pitch_u = unitBipolar(mix64(hit_seed ^ 0x5049_5443_4801));
        const gain_u = unitBipolar(mix64(hit_seed ^ 0x4741_494E_0002));
        const pan_u = unitBipolar(mix64(hit_seed ^ 0x5041_4E5F_0003));
        const decay_u = unitBipolar(mix64(hit_seed ^ 0x4445_4341_5904));

        if (v.pitch_cents > 0.0) {
            const cents = std.math.clamp(@as(f64, v.pitch_cents), 0.0, 300.0) * pitch_u;
            p.pitch_ratio = std.math.pow(f64, 2.0, cents / 1200.0);
        }
        if (v.gain_db > 0.0) {
            const db = std.math.clamp(@as(f64, v.gain_db), 0.0, 6.0) * gain_u;
            p.gain_scale = std.math.pow(f64, 10.0, db / 20.0);
        }
        if (v.pan > 0.0) {
            const pan = std.math.clamp(@as(f64, v.pan), 0.0, 0.5) * pan_u;
            const theta = (pan + 1.0) * (std.math.pi * 0.25);
            const root2 = @sqrt(@as(f64, 2.0));
            p.pan_l = @cos(theta) * root2;
            p.pan_r = @sin(theta) * root2;
        }
        if (v.decay_pct > 0.0) {
            const pct = std.math.clamp(@as(f64, v.decay_pct), 0.0, 50.0) * 0.01;
            p.decay_scale = std.math.clamp(1.0 + pct * decay_u, 0.5, 1.5);
        }
    }
    return p;
}

/// Renders one tactile procedural UI transient hit (`tap`, `key`, `chime`) or a varied legacy hit
/// with independent per-hit RNG substreams so adding/moving hits never alters neighboring hits.
fn renderSingleVariedOrUiHit(
    out: *wav_mod.StereoBuffer,
    start_idx: usize,
    total_frames: usize,
    voice: stage_mod.HitVoice,
    base_decay_sec: f64,
    base_f_start: f64,
    base_f_end: f64,
    per_hit: *PerHitParams,
) void {
    const max_decay_sec: f64 = if (voice == .chime) 1.5 else 0.5;
    const decay_sec = std.math.clamp(base_decay_sec * per_hit.decay_scale, 0.004, max_decay_sec);
    const max_len_sec: f64 = if (voice == .chime) 2.0 else 0.6;
    const hit_len: usize = @intFromFloat(@round(@min(max_len_sec, decay_sec * 5.0) * wav_mod.SAMPLE_RATE_F64));
    const n = @min(hit_len, total_frames - start_idx);
    if (n == 0) return;

    const f_start = std.math.clamp(base_f_start * per_hit.pitch_ratio, 60.0, 12000.0);
    const f_end = std.math.clamp(base_f_end * per_hit.pitch_ratio, 40.0, 9000.0);
    const gain_l = per_hit.gain_scale * per_hit.pan_l;
    const gain_r = per_hit.gain_scale * per_hit.pan_r;

    const taper_len: usize = @min(n, 64);
    var bp_l = dsp_mod.TptSvf{};
    var bp_r = dsp_mod.TptSvf{};
    var bp2_l = dsp_mod.TptSvf{};
    var bp2_r = dsp_mod.TptSvf{};
    var phase: f64 = 0.0;
    var phase2: f64 = 0.0;
    var phase3: f64 = 0.0;
    var phase_l: f64 = 0.0;
    var phase_r: f64 = 0.0;

    switch (voice) {
        .tap => {
            // Crisp trackpad/glass UI press: 0.3 ms attack, 2.5 ms contact burst, damped resonant pop + warm thump.
            const bp_fc = std.math.clamp(3100.0 * per_hit.pitch_ratio, 900.0, 9500.0);
            const thump_fc = std.math.clamp(150.0 * per_hit.pitch_ratio, 70.0, 320.0);
            const body_tau = @max(0.005, decay_sec * 0.55);
            for (0..n) |k| {
                const t = @as(f64, @floatFromInt(k)) / wav_mod.SAMPLE_RATE_F64;
                const atk = @min(1.0, t / 0.0003);
                const end_taper = if (k + taper_len >= n) @as(f64, @floatFromInt(n - 1 - k)) / @as(f64, @floatFromInt(@max(@as(usize, 1), taper_len))) else 1.0;

                const env_click = @exp(-t / 0.0014);
                const env_body = @exp(-t / body_tau);
                const env_thump = @exp(-t / 0.010);

                const n_l = bp_l.process(per_hit.noise_rng.nextBipolar(), bp_fc, 2.8, .bandpass) * env_click;
                const n_r = bp_r.process(per_hit.noise_rng.nextBipolar(), bp_fc * 1.04, 2.8, .bandpass) * env_click;

                const pitch_t = @exp(-t / @max(0.004, body_tau * 0.65));
                const freq = f_end + (f_start - f_end) * pitch_t;
                phase += TWO_PI * freq / wav_mod.SAMPLE_RATE_F64;
                phase2 += TWO_PI * thump_fc / wav_mod.SAMPLE_RATE_F64;

                const body = @sin(phase) * env_body * 0.52 + @sin(phase2) * env_thump * 0.16;
                const sig_l = (body + n_l * 0.42) * atk * end_taper * gain_l;
                const sig_r = (body + n_r * 0.42) * atk * end_taper * gain_r;
                out.add(start_idx + k, @floatCast(sig_l), @floatCast(sig_r));
            }
        },
        .key => {
            // Tactile mechanical/laptop keystroke: crisp keycap transient + damped plate body + 7.5 ms bottom-out click.
            const top_fc = std.math.clamp(3800.0 * per_hit.pitch_ratio, 1200.0, 10500.0);
            const bot_fc = std.math.clamp(1850.0 * per_hit.pitch_ratio, 600.0, 6500.0);
            const body_tau = @max(0.006, decay_sec * 0.65);
            const rebound_t: f64 = 0.0075;
            for (0..n) |k| {
                const t = @as(f64, @floatFromInt(k)) / wav_mod.SAMPLE_RATE_F64;
                const atk = @min(1.0, t / 0.0002);
                const end_taper = if (k + taper_len >= n) @as(f64, @floatFromInt(n - 1 - k)) / @as(f64, @floatFromInt(@max(@as(usize, 1), taper_len))) else 1.0;

                const env_top = @exp(-t / 0.0011);
                const env_body = @exp(-t / body_tau);
                const n_top_l = bp_l.process(per_hit.noise_rng.nextBipolar(), top_fc, 2.6, .bandpass) * env_top;
                const n_top_r = bp_r.process(per_hit.noise_rng.nextBipolar(), top_fc * 1.03, 2.6, .bandpass) * env_top;

                var n_bot_l: f64 = 0.0;
                var n_bot_r: f64 = 0.0;
                if (t >= rebound_t) {
                    const tr = t - rebound_t;
                    const env_bot = @exp(-tr / 0.0018);
                    n_bot_l = bp2_l.process(per_hit.noise_rng.nextBipolar(), bot_fc, 2.4, .bandpass) * env_bot;
                    n_bot_r = bp2_r.process(per_hit.noise_rng.nextBipolar(), bot_fc * 1.03, 2.4, .bandpass) * env_bot;
                }

                const freq = f_start * (0.86 + 0.14 * @exp(-t / 0.006));
                phase += TWO_PI * freq / wav_mod.SAMPLE_RATE_F64;
                const body = @sin(phase) * env_body * 0.44;

                const sig_l = (n_top_l * 0.62 + body + n_bot_l * 0.36) * atk * end_taper * gain_l;
                const sig_r = (n_top_r * 0.62 + body + n_bot_r * 0.36) * atk * end_taper * gain_r;
                out.add(start_idx + k, @floatCast(sig_l), @floatCast(sig_r));
            }
        },
        .chime => {
            // Clean harmonic UI confirmation chime: 2.5 ms raised-cosine attack, 3 partials with subtle +/-3 cent stereo shimmer.
            const detune = std.math.pow(f64, 2.0, 3.0 / 1200.0);
            const f1_l = f_start / detune;
            const f1_r = f_start * detune;
            const f2 = std.math.clamp(f_start * 2.0, 120.0, 16000.0);
            const f3 = std.math.clamp(f_start * 2.76, 160.0, 18000.0);
            const atk_sec: f64 = 0.0025;
            for (0..n) |k| {
                const t = @as(f64, @floatFromInt(k)) / wav_mod.SAMPLE_RATE_F64;
                const atk = if (t < atk_sec) 0.5 - 0.5 * @cos(std.math.pi * (t / atk_sec)) else 1.0;
                const end_taper = if (k + taper_len >= n) @as(f64, @floatFromInt(n - 1 - k)) / @as(f64, @floatFromInt(@max(@as(usize, 1), taper_len))) else 1.0;

                const env1 = @exp(-t / decay_sec);
                const env2 = @exp(-t / (decay_sec * 0.55));
                const env3 = @exp(-t / (decay_sec * 0.30));

                phase_l += TWO_PI * f1_l / wav_mod.SAMPLE_RATE_F64;
                phase_r += TWO_PI * f1_r / wav_mod.SAMPLE_RATE_F64;
                phase2 += TWO_PI * f2 / wav_mod.SAMPLE_RATE_F64;
                phase3 += TWO_PI * f3 / wav_mod.SAMPLE_RATE_F64;

                const upper = @sin(phase2) * env2 * 0.28 + @sin(phase3) * env3 * 0.09;
                const sig_l = (@sin(phase_l) * env1 * 0.62 + upper) * atk * end_taper * gain_l;
                const sig_r = (@sin(phase_r) * env1 * 0.62 + upper) * atk * end_taper * gain_r;
                out.add(start_idx + k, @floatCast(sig_l), @floatCast(sig_r));
            }
        },
        .click, .knock, .tick => {
            const is_knock = voice == .knock;
            const is_tick = voice == .tick;
            const bp_fc_l = std.math.clamp(2600.0 * per_hit.pitch_ratio, 400.0, 11000.0);
            const bp_fc_r = std.math.clamp(2800.0 * per_hit.pitch_ratio, 400.0, 11000.0);
            for (0..n) |k| {
                const t = @as(f64, @floatFromInt(k)) / wav_mod.SAMPLE_RATE_F64;
                const env_noise = @exp(-t / (decay_sec * 0.38));
                const env_body = @exp(-t / decay_sec);

                const n_l = bp_l.process(per_hit.noise_rng.nextBipolar(), bp_fc_l, 3.2, .bandpass) * env_noise;
                const n_r = bp_r.process(per_hit.noise_rng.nextBipolar(), bp_fc_r, 3.2, .bandpass) * env_noise;

                const pitch_t = @exp(-t / @max(0.008, decay_sec * 0.55));
                const freq = f_end + (f_start - f_end) * pitch_t;
                phase += TWO_PI * freq / wav_mod.SAMPLE_RATE_F64;
                const body = @sin(phase) * env_body;

                const sig_l: f64 = (if (is_knock)
                    body * 0.72 + n_l * 0.25
                else if (is_tick)
                    n_l * 0.58 + body * 0.48
                else
                    n_l * 0.85 + body * 0.15) * gain_l;

                const sig_r: f64 = (if (is_knock)
                    body * 0.72 + n_r * 0.25
                else if (is_tick)
                    n_r * 0.58 + body * 0.48
                else
                    n_r * 0.85 + body * 0.15) * gain_r;

                out.add(start_idx + k, @floatCast(sig_l), @floatCast(sig_r));
            }
        },
    }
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

    const events = try resolveHitEvents(allocator, s, h.at);
    defer allocator.free(events);

    const times = try allocator.alloc(f64, events.len);
    errdefer allocator.free(times);
    for (events, 0..) |ev, i| times[i] = ev.t_sec;

    var sample_wav: ?wav_mod.StereoBuffer = null;
    defer if (sample_wav) |*sw| sw.deinit(allocator);
    if (h.wav_path) |wp| {
        const full = try std.Io.Dir.path.join(allocator, &.{ project_dir, wp });
        defer allocator.free(full);
        sample_wav = try wav_mod.readWavStereo48k(allocator, full);
    }

    // Only the sound moves earlier; `times` stays on the trigger for reports and cue checks.
    const lead: usize = @intFromFloat(@round(@as(f64, h.sync_ms orelse 0.0) * 0.001 * wav_mod.SAMPLE_RATE_F64));

    const voice = stage_mod.HitVoice.fromString(h.voice) catch .click;
    const max_decay: f64 = if (voice == .chime) 1.500 else 0.500;
    const decay_sec = std.math.clamp(@as(f64, h.decay_ms) * 0.001, 0.005, max_decay);
    const f_start = std.math.clamp(@as(f64, h.pitch_hz), 60.0, 8000.0);
    const f_end = std.math.clamp(@as(f64, h.pitch_end_hz), 40.0, 6000.0);

    // Preserve bit-exact legacy RNG/DSP loop for click/knock/tick and unvaried WAV hits.
    const use_legacy_loop = h.variation == null and (sample_wav != null or voice.isLegacy());
    if (use_legacy_loop) {
        const hit_len: usize = @intFromFloat(@round(@min(0.6, decay_sec * 4.5) * wav_mod.SAMPLE_RATE_F64));
        const is_knock = voice == .knock;
        const is_tick = voice == .tick;
        var rng = dsp_mod.SplitMix64.init(seed ^ 0x4849_5453_0001);

        for (events) |ev| {
            const start_idx: usize = @as(usize, @intFromFloat(@round(ev.t_sec * wav_mod.SAMPLE_RATE_F64))) -| lead;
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
    } else {
        for (events) |ev| {
            const start_idx: usize = @as(usize, @intFromFloat(@round(ev.t_sec * wav_mod.SAMPLE_RATE_F64))) -| lead;
            if (start_idx >= total_frames) continue;

            var per_hit = derivePerHitParams(seed, ev.trigger_key, h.variation);
            if (sample_wav) |sw| {
                const gain_l = per_hit.gain_scale * per_hit.pan_l;
                const gain_r = per_hit.gain_scale * per_hit.pan_r;
                if (sw.frames == 0) continue;
                var k: usize = 0;
                while (start_idx + k < total_frames) : (k += 1) {
                    const src_pos = @as(f64, @floatFromInt(k)) * per_hit.pitch_ratio;
                    const idx0: usize = @intFromFloat(@floor(src_pos));
                    if (idx0 >= sw.frames) break;
                    const frac = src_pos - @as(f64, @floatFromInt(idx0));
                    const idx1 = @min(idx0 + 1, sw.frames - 1);
                    const l = (@as(f64, sw.getL(idx0)) * (1.0 - frac) + @as(f64, sw.getL(idx1)) * frac) * gain_l;
                    const r = (@as(f64, sw.getR(idx0)) * (1.0 - frac) + @as(f64, sw.getR(idx1)) * frac) * gain_r;
                    out.add(start_idx + k, @floatCast(l), @floatCast(r));
                }
                continue;
            }

            renderSingleVariedOrUiHit(&out, start_idx, total_frames, voice, decay_sec, f_start, f_end, &per_hit);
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
    // Glide per voice as ln(end / start), so equal times cover equal musical intervals.
    const glide = t_spec.end_notes != null;
    var ln_ratio: [8]f64 = @splat(0.0);

    for (0..max_voices) |v| {
        const f0 = parseNoteHz(t_spec.notes[v]);
        freq_l[v] = f0 / detune_ratio;
        freq_r[v] = f0 * detune_ratio;
        if (t_spec.end_notes) |ends| {
            if (v < ends.len) ln_ratio[v] = @log(parseNoteHz(ends[v]) / f0);
        }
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

        const glide_pos = std.math.clamp(from_start / (end_sec - start_sec), 0.0, 1.0);

        var acc_l: f64 = 0.0;
        var acc_r: f64 = 0.0;

        for (0..max_voices) |v| {
            const bend: f64 = if (glide) @exp(ln_ratio[v] * glide_pos) else 1.0;
            const dt_l = freq_l[v] * bend / wav_mod.SAMPLE_RATE_F64;
            const dt_r = freq_r[v] * bend / wav_mod.SAMPLE_RATE_F64;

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
