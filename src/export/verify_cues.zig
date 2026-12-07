const std = @import("std");
const stage_mod = @import("../project/stage.zig");
const safe_fs = @import("../project/safe_fs.zig");

pub const StreamInfo = struct {
    width: u32 = 0,
    height: u32 = 0,
    fps: f64 = 0.0,
    duration_sec: f64 = 0.0,
    nb_frames: u64 = 0,
    has_audio: bool = false,
    fps_mismatch: bool = false,
    color_space: []const u8 = "unknown",
    codec_name: []const u8 = "unknown",
    audio_codec: []const u8 = "none",

    pub fn deinit(self: *StreamInfo, allocator: std.mem.Allocator) void {
        freeIfOwned(allocator, self.color_space, "unknown");
        freeIfOwned(allocator, self.codec_name, "unknown");
        freeIfOwned(allocator, self.audio_codec, "none");
        self.color_space = "unknown";
        self.codec_name = "unknown";
        self.audio_codec = "none";
    }

    fn freeIfOwned(allocator: std.mem.Allocator, s: []const u8, sentinel: []const u8) void {
        if (s.len > 0 and !std.mem.eql(u8, s, sentinel)) {
            allocator.free(s);
        }
    }
};

pub const CueResult = struct {
    id: []const u8,
    kind: []const u8,
    expected_t_sec: f64,
    expected_peak_t_sec: f64,
    measured_t_sec: ?f64 = null,
    delta_ms: ?f64 = null,
    tol_ms: f64,
    peak_signal: f64 = 0.0,
    baseline_signal: f64 = 0.0,
    passed: bool = false,
    reason: []const u8 = "ok",
};

pub const LoudnessReport = struct {
    integrated_lufs: f64,
    lra_lu: f64,
    true_peak_dbtp: f64,
    target_lufs: ?f32 = null,
    ceiling_dbtp: ?f32 = null,
    gated: bool = false,
    passed: bool = true,
    reason: []const u8 = "ok",
};

pub const VerifyReport = struct {
    ok: bool,
    media_path: []const u8,
    stream: StreamInfo,
    loudness: ?LoudnessReport = null,
    total_cues: usize,
    passed_cues: usize,
    failed_cues: usize,
    max_abs_delta_ms: f64,
    cues: []CueResult,

    pub fn deinit(self: *VerifyReport, allocator: std.mem.Allocator) void {
        self.stream.deinit(allocator);
        allocator.free(self.cues);
    }

    pub fn writeJson(self: *const VerifyReport, writer: *std.Io.Writer) !void {
        try std.json.Stringify.value(self.*, .{ .whitespace = .indent_2, .emit_null_optional_fields = false }, writer);
    }

    pub fn saveAtomic(self: *const VerifyReport, allocator: std.mem.Allocator, out_path: []const u8) !void {
        if (std.Io.Dir.path.dirname(out_path)) |dir| {
            if (dir.len > 0) try safe_fs.ensureDirPath(dir);
        }
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try self.writeJson(&out.writer);
        try out.writer.writeByte('\n');
        try stage_mod.writeBytesAtomic(out_path, out.written());
    }
};

/// Exact BT.709 / sRGB-like 8-bit luma -> linear light LUT so dark->bright and bright->dark
/// crossfades have symmetric frame-to-frame derivative peaks at u = 0.50.
const LINEAR_LUMA_LUT: [256]f64 = blk: {
    @setEvalBranchQuota(100_000);
    var lut: [256]f64 = undefined;
    for (0..256) |i| {
        const v = @as(f64, @floatFromInt(i)) / 255.0;
        lut[i] = if (v <= 0.04045) v / 12.92 else std.math.pow(f64, (v + 0.055) / 1.055, 2.4);
    }
    break :blk lut;
};

/// Independently probes a delivered media file (MP4/MOV) via `ffprobe` and `ffmpeg`
/// against the cues defined in `stage.json` (catching off-by-one state cuts, dropped
/// frames, silent transitions, fps mismatches, and AAC priming/padding audio drift).
pub fn verifyMedia(
    allocator: std.mem.Allocator,
    s: *const stage_mod.Stage,
    media_path: []const u8,
) !VerifyReport {
    var stream = try probeStream(allocator, media_path);
    errdefer stream.deinit(allocator);

    const expected_fps = @as(f64, @floatFromInt(s.meta.fps));
    const fps = if (stream.fps > 1.0) stream.fps else expected_fps;
    if (stream.fps > 1.0 and @abs(stream.fps - expected_fps) > 0.5) {
        stream.fps_mismatch = true;
    }

    // Build list of cues to check: explicit stage.cues[], or auto-derived state transitions if empty
    var cue_specs: std.ArrayList(stage_mod.Cue) = .empty;
    defer cue_specs.deinit(allocator);

    if (s.cues.len > 0) {
        try cue_specs.appendSlice(allocator, s.cues);
    } else if (s.states.len > 1) {
        for (s.states[1..]) |st| {
            try cue_specs.append(allocator, .{
                .id = st.id,
                .t_sec = st.t_sec,
                .kind = "state_cut",
                .expect = .{
                    .state_id = st.id,
                    .luma_delta_min = 0.012,
                    .tol_ms = 34.0,
                },
            });
        }
    }

    var results = try allocator.alloc(CueResult, cue_specs.items.len);
    errdefer allocator.free(results);

    var passed_count: usize = 0;
    var failed_count: usize = 0;
    var max_abs_delta: f64 = 0.0;

    for (cue_specs.items, 0..) |cue, i| {
        const res = try evaluateSingleCue(allocator, s, media_path, stream, fps, cue);
        results[i] = res;
        if (res.passed) {
            passed_count += 1;
        } else {
            failed_count += 1;
        }
        if (res.delta_ms) |dms| {
            max_abs_delta = @max(max_abs_delta, @abs(dms));
        }
    }

    var loudness: ?LoudnessReport = null;
    if (stream.has_audio) {
        if (probeLoudnessEbur128(allocator, media_path)) |eb| {
            var lr = LoudnessReport{
                .integrated_lufs = eb.integrated_lufs,
                .lra_lu = eb.lra_lu,
                .true_peak_dbtp = eb.true_peak_dbtp,
            };
            if (s.audio) |aud| {
                if (aud.master) |m| {
                    lr.target_lufs = m.target_lufs;
                    lr.ceiling_dbtp = m.ceiling_dbtp;
                    lr.gated = true;
                    const is_lossy = std.mem.eql(u8, stream.audio_codec, "aac") or std.mem.eql(u8, stream.audio_codec, "mp3");
                    const lufs_tol: f64 = if (is_lossy) 1.0 else 0.5;
                    const tp_ceiling: f64 = if (is_lossy) @max(-1.0, @as(f64, m.ceiling_dbtp) + 0.55) else @as(f64, m.ceiling_dbtp) + 0.1;
                    const lufs_ok = (!m.normalize) or (@abs(eb.integrated_lufs - @as(f64, m.target_lufs)) <= lufs_tol);
                    const tp_ok = eb.true_peak_dbtp <= tp_ceiling;
                    lr.passed = lufs_ok and tp_ok;
                    lr.reason = if (!tp_ok)
                        "true_peak_exceeds_ceiling"
                    else if (!lufs_ok)
                        "integrated_lufs_out_of_target"
                    else
                        "ok";
                }
            }
            loudness = lr;
        } else |_| {}
    }

    const loudness_ok = if (loudness) |l| (!l.gated or l.passed) else true;

    return .{
        .ok = (failed_count == 0 and !stream.fps_mismatch and loudness_ok),
        .media_path = media_path,
        .stream = stream,
        .loudness = loudness,
        .total_cues = results.len,
        .passed_cues = passed_count,
        .failed_cues = failed_count,
        .max_abs_delta_ms = max_abs_delta,
        .cues = results,
    };
}

fn evaluateSingleCue(
    allocator: std.mem.Allocator,
    s: *const stage_mod.Stage,
    media_path: []const u8,
    stream: StreamInfo,
    fps: f64,
    cue: stage_mod.Cue,
) !CueResult {
    const expect = cue.expect orelse stage_mod.CueExpect{};
    const tol_ms = expect.tol_ms;

    if (std.mem.eql(u8, cue.kind, "marker") or (std.mem.eql(u8, cue.kind, "custom") and cue.expect == null)) {
        return .{
            .id = cue.id,
            .kind = cue.kind,
            .expected_t_sec = cue.t_sec,
            .expected_peak_t_sec = cue.t_sec,
            .tol_ms = tol_ms,
            .passed = true,
            .reason = "marker",
        };
    }

    if (std.mem.eql(u8, cue.kind, "audio_beat")) {
        if (!stream.has_audio) {
            return .{
                .id = cue.id,
                .kind = cue.kind,
                .expected_t_sec = cue.t_sec,
                .expected_peak_t_sec = cue.t_sec,
                .tol_ms = tol_ms,
                .passed = false,
                .reason = "no_audio_stream_in_media",
            };
        }
        // If `expect.stem_id` is set and the printed stem WAV sits beside the delivered media,
        // verify onset cleanly on the isolated stem (zero music/reverb bleed).
        if (expect.stem_id) |sid| {
            if (safe_fs.isSafePathSegment(sid)) {
                const media_dir = std.Io.Dir.path.dirname(media_path) orelse ".";
                const stem_fname = try std.fmt.allocPrint(allocator, "{s}.wav", .{sid});
                defer allocator.free(stem_fname);
                const stem_path = try std.Io.Dir.path.join(allocator, &.{ media_dir, "audio", "stems", stem_fname });
                defer allocator.free(stem_path);
                if (std.Io.Dir.cwd().statFile(safe_fs.defaultIo(), stem_path, .{})) |_| {
                    return verifyAudioBeat(allocator, stem_path, cue, tol_ms);
                } else |_| {}
            }
        }
        return verifyAudioBeat(allocator, media_path, cue, tol_ms);
    }

    if (std.mem.eql(u8, cue.kind, "camera_hit") or std.mem.eql(u8, cue.kind, "focus_lock")) {
        return .{
            .id = cue.id,
            .kind = cue.kind,
            .expected_t_sec = cue.t_sec,
            .expected_peak_t_sec = cue.t_sec,
            .tol_ms = tol_ms,
            .passed = false,
            .reason = "unsupported_visual_cue_kind",
        };
    }

    // Look up matching state transition duration (linear-light smoothstep crossfade peaks at t + 0.5 * dur)
    var crossfade_dur: f64 = 0.0;
    if (std.mem.eql(u8, cue.kind, "state_cut")) {
        for (s.states) |st| {
            const match_id = if (expect.state_id) |sid| std.mem.eql(u8, st.id, sid) else (@abs(st.t_sec - cue.t_sec) < 0.05);
            if (match_id and std.mem.eql(u8, st.transition.type, "crossfade")) {
                crossfade_dur = st.transition.duration_sec;
                break;
            }
        }
    }
    const expected_peak = cue.t_sec + crossfade_dur * 0.5;
    const min_delta: f64 = expect.luma_delta_min orelse 0.010;
    return verifyVisualCue(allocator, media_path, fps, cue, expected_peak, crossfade_dur, min_delta, tol_ms);
}

fn verifyVisualCue(
    allocator: std.mem.Allocator,
    media_path: []const u8,
    fps: f64,
    cue: stage_mod.Cue,
    expected_peak: f64,
    crossfade_dur: f64,
    min_delta: f64,
    tol_ms: f64,
) !CueResult {
    // Search window around expected peak (wide enough to catch 200ms+ regressions)
    const half_win: f64 = @max(0.35, crossfade_dur * 0.75 + 0.28);
    const win_start_frame: u64 = if (expected_peak > half_win)
        @intFromFloat(@floor((expected_peak - half_win) * fps))
    else
        0;
    // Subtract half a frame period so decimal rounding in `-ss` never skips `win_start_frame`.
    const seek_t: f64 = if (win_start_frame > 0)
        @max(0.0, (@as(f64, @floatFromInt(win_start_frame)) - 0.5) / fps)
    else
        0.0;
    const win_len: f64 = half_win * 2.0 + (1.5 / fps);

    const thumb_w: usize = 160;
    const thumb_h: usize = 90;
    const frame_bytes: usize = thumb_w * thumb_h;

    const ss_str = try std.fmt.allocPrint(allocator, "{d:.6}", .{seek_t});
    defer allocator.free(ss_str);
    const t_str = try std.fmt.allocPrint(allocator, "{d:.6}", .{win_len});
    defer allocator.free(t_str);

    // Fast accurate input seek (-ss BEFORE -i decodes from preceding keyframe and trims accurately to seek_t)
    const res = try std.process.run(allocator, safe_fs.defaultIo(), .{
        .argv = &.{
            "ffmpeg",
            "-v",
            "error",
            "-ss",
            ss_str,
            "-i",
            media_path,
            "-t",
            t_str,
            "-an",
            "-vf",
            "scale=160:90:flags=area,format=gray",
            "-f",
            "rawvideo",
            "pipe:1",
        },
        .stdout_limit = .limited(64 * 1024 * 1024),
        .stderr_limit = .limited(4 * 1024 * 1024),
    });
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);

    if (res.term != .exited or res.term.exited != 0) {
        return .{
            .id = cue.id,
            .kind = cue.kind,
            .expected_t_sec = cue.t_sec,
            .expected_peak_t_sec = expected_peak,
            .tol_ms = tol_ms,
            .passed = false,
            .reason = "ffmpeg_decode_failed",
        };
    }

    const n_frames = res.stdout.len / frame_bytes;
    if (n_frames < 3) {
        return .{
            .id = cue.id,
            .kind = cue.kind,
            .expected_t_sec = cue.t_sec,
            .expected_peak_t_sec = expected_peak,
            .tol_ms = tol_ms,
            .passed = false,
            .reason = "insufficient_frames_in_window",
        };
    }

    var deltas = try allocator.alloc(f64, n_frames - 1);
    defer allocator.free(deltas);

    for (1..n_frames) |k| {
        const prev = res.stdout[(k - 1) * frame_bytes ..][0..frame_bytes];
        const cur = res.stdout[k * frame_bytes ..][0..frame_bytes];
        var sum: f64 = 0.0;
        for (0..frame_bytes) |p| {
            sum += @abs(LINEAR_LUMA_LUT[cur[p]] - LINEAR_LUMA_LUT[prev[p]]);
        }
        deltas[k - 1] = sum / @as(f64, @floatFromInt(frame_bytes));
    }

    // Compute robust baseline (median of deltas across the window) to separate state cuts from camera motion
    const sorted = try allocator.dupe(f64, deltas);
    defer allocator.free(sorted);
    std.mem.sort(f64, sorted, {}, std.sort.asc(f64));
    const baseline = sorted[sorted.len / 2];

    var best_idx: usize = 0;
    var best_val: f64 = -1.0;
    for (deltas, 0..) |d, idx| {
        if (d > best_val) {
            best_val = d;
            best_idx = idx;
        }
    }

    // Measure transition timestamp:
    // - For hard cuts: exact frame boundary of max delta.
    // - For crossfades: excess-weighted centroid around the peak so linear ramps center cleanly on t + 0.5*dur.
    const measured_t: f64 = blk: {
        if (crossfade_dur > 0.05) {
            const half_span: usize = @max(@as(usize, 2), @as(usize, @intFromFloat(@ceil(crossfade_dur * fps * 0.65))));
            const lo: usize = if (best_idx > half_span) best_idx - half_span else 0;
            const hi: usize = @min(deltas.len, best_idx + half_span + 1);
            var w_sum: f64 = 0.0;
            var t_sum: f64 = 0.0;
            for (lo..hi) |idx| {
                const ex = @max(0.0, deltas[idx] - baseline * 1.15);
                const t_mid = (@as(f64, @floatFromInt(win_start_frame + idx)) + 0.5) / fps;
                w_sum += ex;
                t_sum += ex * t_mid;
            }
            if (w_sum > 1e-6) break :blk t_sum / w_sum;
        }
        break :blk @as(f64, @floatFromInt(win_start_frame + best_idx + 1)) / fps;
    };

    const delta_ms = (measured_t - expected_peak) * 1000.0;
    const excess = best_val - baseline;

    // Linear-light deltas on dark UIs are smaller in numeric amplitude than sRGB, and crossfades spread
    // luminance change over `dur * fps` frames — scale threshold accordingly while keeping excess check strict.
    const lin_min = min_delta * 0.35;
    const eff_min_delta = if (crossfade_dur > 0.05)
        @max(0.0008, lin_min / @max(1.0, crossfade_dur * fps * 0.35))
    else
        lin_min;

    const signal_ok = (best_val >= eff_min_delta) and (excess >= eff_min_delta * 0.35 or best_val >= lin_min * 1.5);
    const timing_ok = @abs(delta_ms) <= tol_ms;

    return .{
        .id = cue.id,
        .kind = cue.kind,
        .expected_t_sec = cue.t_sec,
        .expected_peak_t_sec = expected_peak,
        .measured_t_sec = measured_t,
        .delta_ms = delta_ms,
        .tol_ms = tol_ms,
        .peak_signal = best_val,
        .baseline_signal = baseline,
        .passed = signal_ok and timing_ok,
        .reason = if (!signal_ok) "visual_delta_below_threshold" else if (!timing_ok) "timing_out_of_tolerance" else "ok",
    };
}

fn verifyAudioBeat(
    allocator: std.mem.Allocator,
    media_path: []const u8,
    cue: stage_mod.Cue,
    tol_ms: f64,
) !CueResult {
    const sample_rate: f64 = 16000.0;
    const half_win: f64 = 0.35;
    const win_start = @max(0.0, cue.t_sec - half_win);
    const win_len = (cue.t_sec + half_win) - win_start;

    const ss_str = try std.fmt.allocPrint(allocator, "{d:.6}", .{win_start});
    defer allocator.free(ss_str);
    const t_str = try std.fmt.allocPrint(allocator, "{d:.6}", .{win_len});
    defer allocator.free(t_str);

    const res = try std.process.run(allocator, safe_fs.defaultIo(), .{
        .argv = &.{
            "ffmpeg",
            "-v",
            "error",
            "-ss",
            ss_str,
            "-i",
            media_path,
            "-t",
            t_str,
            "-vn",
            "-ac",
            "1",
            "-ar",
            "16000",
            "-f",
            "f32le",
            "pipe:1",
        },
        .stdout_limit = .limited(16 * 1024 * 1024),
        .stderr_limit = .limited(4 * 1024 * 1024),
    });
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);

    if (res.term != .exited or res.term.exited != 0) {
        return .{
            .id = cue.id,
            .kind = cue.kind,
            .expected_t_sec = cue.t_sec,
            .expected_peak_t_sec = cue.t_sec,
            .tol_ms = tol_ms,
            .passed = false,
            .reason = "ffmpeg_audio_decode_failed",
        };
    }

    const n_samples = res.stdout.len / 4;
    const win_samples: usize = 256; // 16 ms sliding RMS window avoids bass-cycle ripple
    const hop: usize = 40; // 2.5 ms hop preserves tight AAC priming detection
    if (n_samples < win_samples + hop * 4) {
        return .{
            .id = cue.id,
            .kind = cue.kind,
            .expected_t_sec = cue.t_sec,
            .expected_peak_t_sec = cue.t_sec,
            .tol_ms = tol_ms,
            .passed = false,
            .reason = "insufficient_audio_samples",
        };
    }

    const n_hops = (n_samples - win_samples) / hop + 1;
    var rms = try allocator.alloc(f64, n_hops);
    defer allocator.free(rms);

    // Prefix sum of squares for O(N) sliding-window RMS
    var prefix_sq = try allocator.alloc(f64, n_samples + 1);
    defer allocator.free(prefix_sq);
    prefix_sq[0] = 0.0;
    for (0..n_samples) |j| {
        const off = j * 4;
        const bits = std.mem.readInt(u32, res.stdout[off..][0..4], .little);
        const v: f32 = @bitCast(bits);
        prefix_sq[j + 1] = prefix_sq[j] + @as(f64, v) * @as(f64, v);
    }

    for (0..n_hops) |h| {
        const start = h * hop;
        const sq = prefix_sq[start + win_samples] - prefix_sq[start];
        rms[h] = @sqrt(@max(0.0, sq) / @as(f64, @floatFromInt(win_samples)));
    }

    const sorted_rms = try allocator.dupe(f64, rms);
    defer allocator.free(sorted_rms);
    std.mem.sort(f64, sorted_rms, {}, std.sort.asc(f64));
    const median_rms = sorted_rms[sorted_rms.len / 2];

    var flux = try allocator.alloc(f64, n_hops);
    defer allocator.free(flux);
    flux[0] = 0.0;
    var max_flux: f64 = 0.0;
    for (1..n_hops) |h| {
        const f = @max(0.0, rms[h] - rms[h - 1]);
        flux[h] = f;
        if (f > max_flux) max_flux = f;
    }

    // Relative noise floor works for both loud clicks and quiet beats; among strong local onset peaks
    // (>= 50% of window max), pick the one closest to `cue.t_sec` so nearby 8th-notes/hi-hats don't steal it.
    const floor = @max(0.004, median_rms * 0.25);
    const peak_thresh = @max(floor, max_flux * 0.50);

    var chosen_hop: usize = 0;
    var chosen_flux: f64 = 0.0;
    var chosen_dist: f64 = std.math.inf(f64);
    var found_peak = false;

    for (1..n_hops) |h| {
        const prev = flux[h - 1];
        const next = if (h + 1 < n_hops) flux[h + 1] else 0.0;
        if (flux[h] >= peak_thresh and flux[h] >= prev and flux[h] >= next) {
            // An impulse at sample S enters the right edge of the window `[start, start+win_samples)`
            // at `start ≈ S - win_samples + hop`, so recover `S ≈ h*hop + win_samples - hop`.
            const onset_sample = @as(f64, @floatFromInt(h * hop + win_samples - hop));
            const t_cand = win_start + (onset_sample / sample_rate);
            const dist = @abs(t_cand - cue.t_sec);
            if (!found_peak or dist < chosen_dist) {
                found_peak = true;
                chosen_dist = dist;
                chosen_hop = h;
                chosen_flux = flux[h];
            }
        }
    }

    const onset_sample = if (found_peak)
        @as(f64, @floatFromInt(chosen_hop * hop + win_samples - hop))
    else
        0.0;
    const measured_t: ?f64 = if (found_peak) win_start + (onset_sample / sample_rate) else null;
    const delta_ms: ?f64 = if (measured_t) |mt| (mt - cue.t_sec) * 1000.0 else null;
    const signal_ok = found_peak and chosen_flux >= floor;
    const timing_ok = if (delta_ms) |dms| @abs(dms) <= tol_ms else false;

    return .{
        .id = cue.id,
        .kind = cue.kind,
        .expected_t_sec = cue.t_sec,
        .expected_peak_t_sec = cue.t_sec,
        .measured_t_sec = measured_t,
        .delta_ms = delta_ms,
        .tol_ms = tol_ms,
        .peak_signal = chosen_flux,
        .baseline_signal = median_rms,
        .passed = signal_ok and timing_ok,
        .reason = if (!signal_ok) "audio_onset_below_threshold" else if (!timing_ok) "audio_sync_drift_exceeds_tol" else "ok",
    };
}

const FfprobeStreamJson = struct {
    codec_type: ?[]const u8 = null,
    codec_name: ?[]const u8 = null,
    width: ?u32 = null,
    height: ?u32 = null,
    avg_frame_rate: ?[]const u8 = null,
    r_frame_rate: ?[]const u8 = null,
    nb_frames: ?[]const u8 = null,
    color_space: ?[]const u8 = null,
};

const FfprobeFormatJson = struct {
    duration: ?[]const u8 = null,
};

const FfprobeOutputJson = struct {
    streams: []const FfprobeStreamJson = &.{},
    format: ?FfprobeFormatJson = null,
};

fn probeStream(allocator: std.mem.Allocator, media_path: []const u8) !StreamInfo {
    const res = try std.process.run(allocator, safe_fs.defaultIo(), .{
        .argv = &.{
            "ffprobe",
            "-v",
            "error",
            "-show_entries",
            "stream=codec_type,codec_name,width,height,avg_frame_rate,r_frame_rate,nb_frames,color_space:format=duration",
            "-of",
            "json",
            media_path,
        },
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(256 * 1024),
    });
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);

    if (res.term != .exited or res.term.exited != 0) return error.FfprobeFailed;

    var parsed = try std.json.parseFromSlice(FfprobeOutputJson, allocator, res.stdout, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    var info = StreamInfo{};
    errdefer info.deinit(allocator);

    if (parsed.value.format) |fmt| {
        if (fmt.duration) |d| {
            info.duration_sec = std.fmt.parseFloat(f64, d) catch 0.0;
        }
    }

    var got_video = false;
    for (parsed.value.streams) |st| {
        const ct = st.codec_type orelse continue;
        if (std.mem.eql(u8, ct, "video") and !got_video) {
            got_video = true;
            info.width = st.width orelse 0;
            info.height = st.height orelse 0;
            if (st.nb_frames) |nf| info.nb_frames = std.fmt.parseInt(u64, nf, 10) catch 0;
            // Prefer avg_frame_rate; fall back to r_frame_rate
            const avg_fps = if (st.avg_frame_rate) |af| parseFraction(af) else 0.0;
            const r_fps = if (st.r_frame_rate) |rf| parseFraction(rf) else 0.0;
            info.fps = if (avg_fps > 0.5) avg_fps else r_fps;
            if (st.color_space) |cs| {
                if (cs.len > 0 and !std.mem.eql(u8, cs, "unknown")) {
                    info.color_space = try allocator.dupe(u8, cs);
                }
            }
            if (st.codec_name) |cn| {
                if (cn.len > 0 and !std.mem.eql(u8, cn, "unknown")) {
                    info.codec_name = try allocator.dupe(u8, cn);
                }
            }
        } else if (std.mem.eql(u8, ct, "audio")) {
            info.has_audio = true;
            if (std.mem.eql(u8, info.audio_codec, "none")) {
                if (st.codec_name) |cn| {
                    if (cn.len > 0 and !std.mem.eql(u8, cn, "none")) {
                        info.audio_codec = try allocator.dupe(u8, cn);
                    }
                }
            }
        }
    }
    return info;
}

pub fn parseFraction(s: []const u8) f64 {
    if (std.mem.findScalar(u8, s, '/')) |slash| {
        const num = std.fmt.parseFloat(f64, s[0..slash]) catch return 0.0;
        const den = std.fmt.parseFloat(f64, s[slash + 1 ..]) catch return 1.0;
        return if (den > 0.0) num / den else 0.0;
    }
    return std.fmt.parseFloat(f64, s) catch 0.0;
}

pub const Ebur128Summary = struct {
    integrated_lufs: f64 = -70.0,
    lra_lu: f64 = 0.0,
    true_peak_dbtp: f64 = -120.0,
};

/// Independently measures Integrated LUFS, LRA, and True Peak (`dBTP`) on any delivered
/// media or WAV file via FFmpeg's `ebur128=peak=true` filter.
pub fn probeLoudnessEbur128(allocator: std.mem.Allocator, media_path: []const u8) !Ebur128Summary {
    const res = try std.process.run(allocator, safe_fs.defaultIo(), .{
        .argv = &.{
            "ffmpeg",
            "-nostats",
            "-v",
            "info",
            "-i",
            media_path,
            "-vn",
            "-af",
            "ebur128=peak=true",
            "-f",
            "null",
            "-",
        },
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(2 * 1024 * 1024),
    });
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);

    if (res.term != .exited or res.term.exited != 0) return error.FfmpegEbur128Failed;

    return parseEbur128Summary(res.stderr);
}

pub fn parseEbur128Summary(stderr_text: []const u8) !Ebur128Summary {
    const summary_idx = std.mem.findLast(u8, stderr_text, "Summary:") orelse return error.MissingEbur128Summary;
    const tail = stderr_text[summary_idx..];

    var out = Ebur128Summary{};
    var in_true_peak = false;
    var found_i = false;

    var lines = std.mem.splitScalar(u8, tail, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \r\t");
        if (std.mem.startsWith(u8, line, "True peak:")) {
            in_true_peak = true;
            continue;
        }
        if (std.mem.startsWith(u8, line, "I:")) {
            if (parseFirstFloat(line["I:".len..])) |v| {
                out.integrated_lufs = v;
                found_i = true;
            }
        } else if (std.mem.startsWith(u8, line, "LRA:")) {
            if (parseFirstFloat(line["LRA:".len..])) |v| {
                out.lra_lu = v;
            }
        } else if (in_true_peak and std.mem.startsWith(u8, line, "Peak:")) {
            if (parseFirstFloat(line["Peak:".len..])) |v| {
                out.true_peak_dbtp = v;
            }
        }
    }

    if (!found_i) return error.MissingEbur128Integrated;
    return out;
}

fn parseFirstFloat(s: []const u8) ?f64 {
    const trimmed = std.mem.trimStart(u8, s, " \t");
    var end: usize = 0;
    while (end < trimmed.len) : (end += 1) {
        const ch = trimmed[end];
        if (!((ch >= '0' and ch <= '9') or ch == '-' or ch == '+' or ch == '.')) break;
    }
    if (end == 0) return null;
    return std.fmt.parseFloat(f64, trimmed[0..end]) catch null;
}
