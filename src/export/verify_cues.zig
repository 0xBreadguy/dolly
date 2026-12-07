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
    // Camera speed can only jump at keyframes, so they are the only places the crossfade
    // baseline may step (see `measureCrossfadeCentroid`).
    const kf_times = try allocator.alloc(f64, s.keyframes.len);
    defer allocator.free(kf_times);
    for (s.keyframes, kf_times) |kf, *t| t.* = kf.t_sec;
    return verifyVisualCue(allocator, media_path, fps, cue, expected_peak, crossfade_dur, min_delta, tol_ms, kf_times);
}

/// Analysis thumbnail size: every visual cue is measured on a 160x90 linear-light luma copy.
const THUMB_W: usize = 160;
const THUMB_H: usize = 90;
/// Crossfade timing uses 10x10 block means of the thumbnail (16x9 blocks). A crossfade changes
/// whole regions in one direction, while camera motion mostly moves edges back and forth inside a
/// block, so block means keep the crossfade and drop most of the camera texture.
const BLOCK_PX: usize = 10;
const BLOCKS_X: usize = THUMB_W / BLOCK_PX;
const BLOCKS_Y: usize = THUMB_H / BLOCK_PX;
/// Frames of slack on each side of the expected crossfade span `[t, t + dur]`.
pub const CROSSFADE_SPAN_MARGIN_FRAMES: usize = 1;
/// Frame intervals on each side of the span used for the local baselines.
pub const CROSSFADE_FLANK_FRAMES: usize = 4;

pub const CrossfadeMeasure = struct {
    /// Excess-weighted centroid of the transition, comparable to `t + 0.5 * dur`.
    center_t_sec: f64,
    peak_excess: f64,
    baseline_pre: f64,
    baseline_post: f64,
};

/// Measures where a crossfade sits from a series of frame-difference energies.
///
/// `deltas[j]` is the difference between frames `first_frame + j` and `first_frame + j + 1`
/// (midpoint time `(first_frame + j + 0.5) / fps`). Only intervals inside the expected span
/// `[start_t, start_t + dur]` widened by `CROSSFADE_SPAN_MARGIN_FRAMES` are weighted, so camera
/// motion before or after the transition never pulls the centroid. Each side gets its own local
/// baseline (median of `CROSSFADE_FLANK_FRAMES` intervals just outside the span). If a keyframe
/// lies inside the span the baseline steps from the pre to the post level there, because camera
/// speed may jump at a keyframe (the starter presets start a `cubic_out` move exactly at the
/// palette cue); otherwise it is interpolated linearly. Returns null when nothing in the span
/// rises above the baseline.
pub fn measureCrossfadeCentroid(
    deltas: []const f64,
    first_frame: u64,
    fps: f64,
    start_t_sec: f64,
    dur_sec: f64,
    keyframe_times: []const f64,
) ?CrossfadeMeasure {
    const n = deltas.len;
    if (n == 0 or !(fps > 0.0) or !(dur_sec > 0.0) or !std.math.isFinite(start_t_sec)) return null;
    const first: i64 = @intCast(first_frame);
    const n_i: i64 = @intCast(n);

    // The mix is 0 at `start_t` and reaches 1 at `start_t + dur`, so the first changed interval
    // starts at the last frame <= start_t and the last one ends at the first frame >= start_t + dur.
    const js: i64 = @as(i64, @intFromFloat(@floor(start_t_sec * fps + 1e-6))) - first;
    const je: i64 = @as(i64, @intFromFloat(@ceil((start_t_sec + dur_sec) * fps - 1e-6))) - 1 - first;
    const margin: i64 = @intCast(CROSSFADE_SPAN_MARGIN_FRAMES);
    const lo: i64 = @max(0, js - margin);
    const hi: i64 = @min(n_i - 1, @max(js, je) + margin);
    if (hi < lo) return null;

    const flank: i64 = @intCast(CROSSFADE_FLANK_FRAMES);
    var pre_buf: [CROSSFADE_FLANK_FRAMES]f64 = undefined;
    var post_buf: [CROSSFADE_FLANK_FRAMES]f64 = undefined;
    const pre_lo: usize = @intCast(@max(0, lo - flank));
    const pre = deltas[pre_lo..@intCast(lo)];
    const post_hi: usize = @intCast(@min(n_i, hi + 1 + flank));
    const post = deltas[@intCast(hi + 1)..post_hi];
    const pre_med = medianSmall(pre, &pre_buf);
    const post_med = medianSmall(post, &post_buf);
    const base_pre: f64 = pre_med orelse post_med orelse 0.0;
    const base_post: f64 = post_med orelse base_pre;

    const t_lo = @as(f64, @floatFromInt(first + lo)) / fps;
    const t_hi = @as(f64, @floatFromInt(first + hi + 1)) / fps;
    var kink: ?f64 = null;
    for (keyframe_times) |k| {
        if (k > t_lo and k < t_hi) {
            kink = k;
            break;
        }
    }

    var w_sum: f64 = 0.0;
    var t_sum: f64 = 0.0;
    var peak: f64 = 0.0;
    const span_len: f64 = @floatFromInt(@max(@as(i64, 1), hi - lo));
    var j: i64 = lo;
    while (j <= hi) : (j += 1) {
        const t_mid = (@as(f64, @floatFromInt(first + j)) + 0.5) / fps;
        const base = if (kink) |k|
            (if (t_mid < k) base_pre else base_post)
        else
            base_pre + (base_post - base_pre) * (@as(f64, @floatFromInt(j - lo)) / span_len);
        const ex = @max(0.0, deltas[@intCast(j)] - base);
        w_sum += ex;
        t_sum += ex * t_mid;
        peak = @max(peak, ex);
    }
    if (w_sum <= 1e-12) return null;
    return .{
        .center_t_sec = t_sum / w_sum,
        .peak_excess = peak,
        .baseline_pre = base_pre,
        .baseline_post = base_post,
    };
}

fn medianSmall(values: []const f64, buf: []f64) ?f64 {
    if (values.len == 0) return null;
    const k = @min(values.len, buf.len);
    @memcpy(buf[0..k], values[0..k]);
    std.mem.sort(f64, buf[0..k], {}, std.sort.asc(f64));
    return if (k % 2 == 1) buf[k / 2] else 0.5 * (buf[k / 2 - 1] + buf[k / 2]);
}

/// Mean absolute change of the 16x9 linear-light block means between consecutive 160x90 frames.
pub fn blockMeanDeltas(allocator: std.mem.Allocator, pixels: []const u8, n_frames: usize) ![]f64 {
    const frame_bytes = THUMB_W * THUMB_H;
    const n_blocks = BLOCKS_X * BLOCKS_Y;
    std.debug.assert(n_frames >= 1 and pixels.len >= n_frames * frame_bytes);
    const means = try allocator.alloc(f64, n_frames * n_blocks);
    defer allocator.free(means);
    const inv_area = 1.0 / @as(f64, @floatFromInt(BLOCK_PX * BLOCK_PX));
    for (0..n_frames) |k| {
        const frame = pixels[k * frame_bytes ..][0..frame_bytes];
        for (0..BLOCKS_Y) |by| {
            for (0..BLOCKS_X) |bx| {
                var sum: f64 = 0.0;
                for (0..BLOCK_PX) |yy| {
                    const row = (by * BLOCK_PX + yy) * THUMB_W + bx * BLOCK_PX;
                    for (frame[row..][0..BLOCK_PX]) |v| sum += LINEAR_LUMA_LUT[v];
                }
                means[k * n_blocks + by * BLOCKS_X + bx] = sum * inv_area;
            }
        }
    }
    const out = try allocator.alloc(f64, n_frames - 1);
    for (1..n_frames) |k| {
        var sum: f64 = 0.0;
        for (0..n_blocks) |b| sum += @abs(means[k * n_blocks + b] - means[(k - 1) * n_blocks + b]);
        out[k - 1] = sum / @as(f64, @floatFromInt(n_blocks));
    }
    return out;
}

/// Decodes `[seek_t, seek_t + win_len)` as 160x90 gray rawvideo. `-fps_mode passthrough` keeps
/// exactly the decoded frames: with the default constant-frame-rate muxing, ffmpeg duplicates the
/// first frame of a half-frame-offset seek, which used to label every delta one frame late.
/// ffmpeg < 5.1 has no `-fps_mode`, so fall back to the older `-vsync passthrough` spelling.
fn decodeGrayWindow(allocator: std.mem.Allocator, media_path: []const u8, ss_str: []const u8, t_str: []const u8) !?[]u8 {
    const vsync_flags = [_][2][]const u8{ .{ "-fps_mode", "passthrough" }, .{ "-vsync", "passthrough" } };
    for (vsync_flags) |flag| {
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
                flag[0],
                flag[1],
                "-vf",
                "scale=160:90:flags=area,format=gray",
                "-f",
                "rawvideo",
                "pipe:1",
            },
            .stdout_limit = .limited(64 * 1024 * 1024),
            .stderr_limit = .limited(4 * 1024 * 1024),
        });
        allocator.free(res.stderr);
        if (res.term == .exited and res.term.exited == 0) return res.stdout;
        allocator.free(res.stdout);
    }
    return null;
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
    keyframe_times: []const f64,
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

    const frame_bytes: usize = THUMB_W * THUMB_H;

    const ss_str = try std.fmt.allocPrint(allocator, "{d:.6}", .{seek_t});
    defer allocator.free(ss_str);
    const t_str = try std.fmt.allocPrint(allocator, "{d:.6}", .{win_len});
    defer allocator.free(t_str);

    // Fast accurate input seek (-ss BEFORE -i decodes from preceding keyframe and trims accurately
    // to seek_t), so the first decoded frame is `win_start_frame`.
    const pixels = (try decodeGrayWindow(allocator, media_path, ss_str, t_str)) orelse {
        return .{
            .id = cue.id,
            .kind = cue.kind,
            .expected_t_sec = cue.t_sec,
            .expected_peak_t_sec = expected_peak,
            .tol_ms = tol_ms,
            .passed = false,
            .reason = "ffmpeg_decode_failed",
        };
    };
    defer allocator.free(pixels);

    const n_frames = pixels.len / frame_bytes;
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
        const prev = pixels[(k - 1) * frame_bytes ..][0..frame_bytes];
        const cur = pixels[k * frame_bytes ..][0..frame_bytes];
        var sum: f64 = 0.0;
        for (0..frame_bytes) |p| {
            sum += @abs(LINEAR_LUMA_LUT[cur[p]] - LINEAR_LUMA_LUT[prev[p]]);
        }
        deltas[k - 1] = sum / @as(f64, @floatFromInt(frame_bytes));
    }

    // Robust baseline (median of per-pixel deltas across the window) for the signal check.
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
    // - For hard cuts: exact frame boundary of max delta (a full-frame cut dominates any camera move).
    // - For crossfades: block-mean centroid restricted to the expected span (`measureCrossfadeCentroid`).
    const is_crossfade = crossfade_dur > 0.05;
    const measured_opt: ?f64 = blk: {
        if (is_crossfade) {
            const block_deltas = try blockMeanDeltas(allocator, pixels, n_frames);
            defer allocator.free(block_deltas);
            const m = measureCrossfadeCentroid(block_deltas, win_start_frame, fps, cue.t_sec, crossfade_dur, keyframe_times) orelse break :blk null;
            break :blk m.center_t_sec;
        }
        break :blk @as(f64, @floatFromInt(win_start_frame + best_idx + 1)) / fps;
    };
    const measured_t = measured_opt orelse {
        return .{
            .id = cue.id,
            .kind = cue.kind,
            .expected_t_sec = cue.t_sec,
            .expected_peak_t_sec = expected_peak,
            .tol_ms = tol_ms,
            .peak_signal = best_val,
            .baseline_signal = baseline,
            .passed = false,
            .reason = "crossfade_not_found_near_cue",
        };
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
    const samples = try allocator.alloc(f32, n_samples);
    defer allocator.free(samples);
    for (samples, 0..) |*v, j| {
        v.* = @bitCast(std.mem.readInt(u32, res.stdout[j * 4 ..][0..4], .little));
    }

    const onset = (try pickAudioOnset(allocator, samples, sample_rate, win_start, cue.t_sec)) orelse {
        return .{
            .id = cue.id,
            .kind = cue.kind,
            .expected_t_sec = cue.t_sec,
            .expected_peak_t_sec = cue.t_sec,
            .tol_ms = tol_ms,
            .passed = false,
            .reason = "insufficient_audio_samples",
        };
    };

    const measured_t: ?f64 = if (onset.found) onset.t_sec else null;
    const delta_ms: ?f64 = if (measured_t) |mt| (mt - cue.t_sec) * 1000.0 else null;
    const signal_ok = onset.found and onset.flux >= onset.floor;
    const timing_ok = if (delta_ms) |dms| @abs(dms) <= tol_ms else false;

    return .{
        .id = cue.id,
        .kind = cue.kind,
        .expected_t_sec = cue.t_sec,
        .expected_peak_t_sec = cue.t_sec,
        .measured_t_sec = measured_t,
        .delta_ms = delta_ms,
        .tol_ms = tol_ms,
        .peak_signal = onset.flux,
        .baseline_signal = onset.median_rms,
        .passed = signal_ok and timing_ok,
        .reason = if (!signal_ok) "audio_onset_below_threshold" else if (!timing_ok) "audio_sync_drift_exceeds_tol" else "ok",
    };
}

/// High-pass corner for audio onset analysis. The scored starter's `pull` stem sits on A0/A1
/// (27.5/55 Hz, periods of 36/18 ms), longer than the RMS window, so full-band flux carries a
/// bass ripple (modulated by the camera-speed low-pass ride) whose bumps beat the tick.
pub const AUDIO_ONSET_HIGHPASS_HZ: f64 = 200.0;

pub const AudioOnset = struct {
    found: bool,
    t_sec: f64 = 0.0,
    flux: f64 = 0.0,
    median_rms: f64 = 0.0,
    floor: f64 = 0.0,
    /// False when the high-passed signal had no onset and the full-band fallback was used.
    highpassed: bool = true,
};

/// Finds the transient onset nearest `cue_t_sec` in mono `samples` that start at `win_start_sec`.
///
/// The signal is first high-passed (two cascaded 2nd-order Butterworth sections at
/// `AUDIO_ONSET_HIGHPASS_HZ`), then a 16 ms sliding RMS with a 2.5 ms hop gives a positive flux
/// curve. Among local flux peaks at least 50% of the window maximum and above a relative noise
/// floor, the one nearest the cue wins, so neighbouring beats don't steal it. A beat with no
/// energy above the corner (a pure sub kick) falls back to the full-band signal. Returns null when
/// there are too few samples for the analysis window.
pub fn pickAudioOnset(
    allocator: std.mem.Allocator,
    samples: []const f32,
    sample_rate: f64,
    win_start_sec: f64,
    cue_t_sec: f64,
) !?AudioOnset {
    const win_samples: usize = @intFromFloat(@round(0.016 * sample_rate));
    const hop: usize = @max(1, @as(usize, @intFromFloat(@round(0.0025 * sample_rate))));
    if (win_samples == 0 or samples.len < win_samples + hop * 4) return null;

    const sig = try allocator.alloc(f64, samples.len);
    defer allocator.free(sig);
    for (sig, samples) |*d, v| d.* = v;
    highpassButterworth(sig, AUDIO_ONSET_HIGHPASS_HZ, sample_rate);
    highpassButterworth(sig, AUDIO_ONSET_HIGHPASS_HZ, sample_rate);

    const hp = try onsetFromSignal(allocator, sig, sample_rate, win_samples, hop, win_start_sec, cue_t_sec);
    if (hp.found and hp.flux >= hp.floor) return hp;

    for (sig, samples) |*d, v| d.* = v;
    var full = try onsetFromSignal(allocator, sig, sample_rate, win_samples, hop, win_start_sec, cue_t_sec);
    full.highpassed = false;
    return if (full.found and full.flux >= full.floor) full else hp;
}

/// In-place RBJ biquad high-pass (Q = 1/sqrt(2)), f64 state, fixed sample order. The state starts
/// as if the first sample had been held forever, so a DC offset doesn't ring at the window start.
fn highpassButterworth(x: []f64, fc: f64, sample_rate: f64) void {
    if (x.len == 0) return;
    const w0 = 2.0 * std.math.pi * fc / sample_rate;
    const cos_w = @cos(w0);
    const alpha = @sin(w0) / (2.0 * std.math.sqrt1_2);
    const a0 = 1.0 + alpha;
    const b0 = (1.0 + cos_w) / 2.0 / a0;
    const b1 = -(1.0 + cos_w) / a0;
    const b2 = b0;
    const a1 = -2.0 * cos_w / a0;
    const a2 = (1.0 - alpha) / a0;
    var x1 = x[0];
    var x2 = x[0];
    var y1: f64 = 0.0;
    var y2: f64 = 0.0;
    for (x) |*v| {
        const in = v.*;
        const out = b0 * in + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2;
        x2 = x1;
        x1 = in;
        y2 = y1;
        y1 = out;
        v.* = out;
    }
}

fn onsetFromSignal(
    allocator: std.mem.Allocator,
    sig: []const f64,
    sample_rate: f64,
    win_samples: usize,
    hop: usize,
    win_start_sec: f64,
    cue_t_sec: f64,
) !AudioOnset {
    const n_samples = sig.len;
    const n_hops = (n_samples - win_samples) / hop + 1;
    const rms = try allocator.alloc(f64, n_hops);
    defer allocator.free(rms);

    // Prefix sum of squares for O(N) sliding-window RMS
    const prefix_sq = try allocator.alloc(f64, n_samples + 1);
    defer allocator.free(prefix_sq);
    prefix_sq[0] = 0.0;
    for (sig, 0..) |v, j| prefix_sq[j + 1] = prefix_sq[j] + v * v;

    for (0..n_hops) |h| {
        const start = h * hop;
        const sq = prefix_sq[start + win_samples] - prefix_sq[start];
        rms[h] = @sqrt(@max(0.0, sq) / @as(f64, @floatFromInt(win_samples)));
    }

    const sorted_rms = try allocator.dupe(f64, rms);
    defer allocator.free(sorted_rms);
    std.mem.sort(f64, sorted_rms, {}, std.sort.asc(f64));
    const median_rms = sorted_rms[sorted_rms.len / 2];

    const flux = try allocator.alloc(f64, n_hops);
    defer allocator.free(flux);
    flux[0] = 0.0;
    var max_flux: f64 = 0.0;
    for (1..n_hops) |h| {
        const f = @max(0.0, rms[h] - rms[h - 1]);
        flux[h] = f;
        if (f > max_flux) max_flux = f;
    }

    // Relative noise floor works for both loud clicks and quiet beats; among strong local onset peaks
    // (>= 50% of window max), pick the one closest to the cue so nearby 8th-notes/hi-hats don't steal it.
    const floor = @max(0.004, median_rms * 0.25);
    const peak_thresh = @max(floor, max_flux * 0.50);

    var out = AudioOnset{ .found = false, .median_rms = median_rms, .floor = floor };
    var chosen_dist: f64 = std.math.inf(f64);
    for (1..n_hops) |h| {
        const prev = flux[h - 1];
        const next = if (h + 1 < n_hops) flux[h + 1] else 0.0;
        if (flux[h] >= peak_thresh and flux[h] >= prev and flux[h] >= next) {
            // An impulse at sample S enters the right edge of the window `[start, start+win_samples)`
            // at `start ≈ S - win_samples + hop`, so recover `S ≈ h*hop + win_samples - hop`.
            const onset_sample = @as(f64, @floatFromInt(h * hop + win_samples - hop));
            const t_cand = win_start_sec + (onset_sample / sample_rate);
            const dist = @abs(t_cand - cue_t_sec);
            if (!out.found or dist < chosen_dist) {
                out.found = true;
                chosen_dist = dist;
                out.t_sec = t_cand;
                out.flux = flux[h];
            }
        }
    }
    return out;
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
