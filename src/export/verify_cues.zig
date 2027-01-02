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
    /// Video frames are not evenly spaced on the `1/fps` grid from the file's start (variable
    /// frame rate, dropped or duplicated timestamps, or a fractional-frame offset). Visual timing
    /// is measured by frame index, so it cannot be trusted and every visual cue fails.
    nonuniform_timing: bool = false,
    /// Where the first video frame and the first audio sample sit relative to the file's start.
    /// A stream that starts late (muxed with an offset) plays late: visual cues count frames from
    /// `video_start_sec`, and audio is decoded on its own timestamps (padded with silence before
    /// it starts), so neither is quietly realigned to 0.
    video_start_sec: f64 = 0.0,
    audio_start_sec: f64 = 0.0,
    /// The file's own start time (what `-ss` offsets from), in container time.
    file_start_sec: f64 = 0.0,
    color_transfer: []const u8 = "unknown",
    color_space: []const u8 = "unknown",
    codec_name: []const u8 = "unknown",
    audio_codec: []const u8 = "none",

    pub fn deinit(self: *StreamInfo, allocator: std.mem.Allocator) void {
        freeIfOwned(allocator, self.color_transfer, "unknown");
        freeIfOwned(allocator, self.color_space, "unknown");
        freeIfOwned(allocator, self.codec_name, "unknown");
        freeIfOwned(allocator, self.audio_codec, "none");
        self.color_transfer = "unknown";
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

/// Keep cue thresholds in multiples of paper white. The delivered stream can
/// override the stage transfer, so use its tag for every comparison in the window.
fn lumaLut(transfer: []const u8, paper_white: f64) [256]f64 {
    const pq = std.mem.eql(u8, transfer, "smpte2084");
    if (!pq and !std.mem.eql(u8, transfer, "arib-std-b67")) return LINEAR_LUMA_LUT;
    var lut: [256]f64 = undefined;
    for (&lut, 0..) |*entry, i| {
        const v = @as(f64, @floatFromInt(i)) / 255.0;
        if (pq) {
            // ST 2084 EOTF. The black code falls below C1.
            const p = std.math.pow(f64, v, 4096.0 / (2523.0 * 128.0));
            const ratio = @max(p - 3424.0 / 4096.0, 0.0) / ((2413.0 - 2392.0 * p) * 32.0 / 4096.0);
            entry.* = std.math.pow(f64, ratio, 16384.0 / 2610.0) * 10000.0 / paper_white;
        } else {
            // BT.2100 inverse HLG OETF and nominal 1000-nit display OOTF.
            const scene = if (v <= 0.5) v * v / 3.0 else (@exp((v - 0.55991073) / 0.17883277) + 0.28466892) / 12.0;
            entry.* = std.math.pow(f64, @min(scene, 1.0), 1.2) * 1000.0 / paper_white;
        }
    }
    return lut;
}

const LumaFrames = struct {
    bytes: []const u8,
    lut: *const [256]f64,
};

/// Returns true when the video stream in `media_path` has at least one frame and every
/// presentation timestamp lands tightly on the uniform `1 / expected_fps` grid from the file start
/// (within 5% of a frame, rejecting subtle VFR/displaced-frame cadence while tolerating container
/// timebase rounding).
pub fn videoOnFrameGrid(allocator: std.mem.Allocator, media_path: []const u8, expected_fps: f64) !bool {
    if (!(expected_fps > 0.0)) return false;
    var stream = try probeStream(allocator, media_path);
    defer stream.deinit(allocator);
    if (stream.width == 0) return false;
    const pts = try probeVideoPts(allocator, media_path);
    defer allocator.free(pts);
    if (pts.len == 0) return false;
    const tol = 0.05 / expected_fps;
    for (pts, 0..) |t, i| {
        const rel = t - stream.file_start_sec;
        const expected = @as(f64, @floatFromInt(i)) / expected_fps;
        if (@abs(rel - expected) > tol) return false;
    }
    return true;
}

/// Independently probes a delivered media file (MP4/MOV) via `ffprobe` and `ffmpeg`
/// against the cues defined in `stage.json` (catching off-by-one state cuts, dropped
/// frames, silent transitions, fps mismatches, and AAC priming/padding audio drift).
pub fn verifyMedia(
    allocator: std.mem.Allocator,
    s: *const stage_mod.Stage,
    media_path: []const u8,
) !VerifyReport {
    return verifyMediaRange(allocator, s, media_path, 0, s.totalFrames());
}

/// Like `verifyMedia`, scoped to a rendered timeline frame range `[range_start_frame, range_end_frame)`.
/// Cues outside the clip (or right on its boundary) are skipped; in-range cues are shifted into clip time;
/// full-timeline integrated LUFS gating is relaxed on sub-ranges while true-peak ceiling stays enforced.
pub fn verifyMediaRange(
    allocator: std.mem.Allocator,
    s: *const stage_mod.Stage,
    media_path: []const u8,
    range_start_frame: u64,
    range_end_frame: u64,
) !VerifyReport {
    var stream = try probeStream(allocator, media_path);
    errdefer stream.deinit(allocator);

    // Video presentation times relative to the file start, so a stream muxed with an offset
    // counts as late and a fractional-frame offset fails the grid on its first frame.
    const pts: []f64 = if (stream.width > 0) try probeVideoPts(allocator, media_path) else try allocator.alloc(f64, 0);
    defer allocator.free(pts);
    for (pts) |*t| t.* -= stream.file_start_sec;

    // The frame cadence decides the rate: frames that start on the stage's `1/fps` grid are that
    // rate, whatever the averaged rate says (a held last frame drags the average down while every
    // frame still starts on time). Only a file off that grid is judged by its averaged rate.
    const expected_fps = @as(f64, @floatFromInt(s.meta.fps));
    const on_stage_cadence = pts.len >= 2 and ptsOnFrameGrid(pts, expected_fps);
    if (!on_stage_cadence and stream.fps > 1.0 and @abs(stream.fps - expected_fps) > 0.5) {
        stream.fps_mismatch = true;
    }
    const fps = if (stream.fps_mismatch) stream.fps else expected_fps;
    if (stream.width > 0) stream.nonuniform_timing = !ptsOnFrameGrid(pts, fps);

    const total_frames = s.totalFrames();
    const is_range = range_start_frame > 0 or range_end_frame < total_frames;
    const offset_sec: f64 = @as(f64, @floatFromInt(range_start_frame)) / expected_fps;
    const end_sec: f64 = @as(f64, @floatFromInt(range_end_frame)) / expected_fps;
    const half_frame_sec: f64 = 0.5 / expected_fps;

    // Build list of cues to check: explicit stage.cues[], or auto-derived state transitions if empty
    var cue_specs: std.ArrayList(stage_mod.Cue) = .empty;
    defer cue_specs.deinit(allocator);

    if (s.cues.len > 0) {
        for (s.cues) |cue| {
            if (is_range) {
                const is_marker = std.mem.eql(u8, cue.kind, "marker") or (std.mem.eql(u8, cue.kind, "custom") and cue.expect == null);
                if (is_marker) {
                    if (cue.t_sec < offset_sec - 1e-6 or cue.t_sec >= end_sec - 1e-6) continue;
                } else {
                    if (cue.t_sec <= offset_sec + half_frame_sec or cue.t_sec >= end_sec - half_frame_sec) continue;
                }
            }
            try cue_specs.append(allocator, cue);
        }
    } else if (s.primaryStates().len > 1) {
        for (s.primaryStates()[1..]) |st| {
            if (is_range and (st.t_sec <= offset_sec + half_frame_sec or st.t_sec >= end_sec - half_frame_sec)) continue;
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

    const lut = lumaLut(stream.color_transfer, s.film.effectiveHdrPaperWhiteNits());
    for (cue_specs.items, 0..) |cue, i| {
        var res = try evaluateSingleCue(allocator, s, media_path, stream, &lut, fps, pts, cue, offset_sec);
        if (stream.nonuniform_timing and isFrameTimedCue(cue.kind) and !std.mem.eql(u8, res.reason, "marker")) {
            res.passed = false;
            res.reason = "nonuniform_frame_timing";
        }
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
                    // Integrated LUFS target is normalized over the full timeline, not an arbitrary sub-range.
                    const lufs_ok = is_range or (!m.normalize) or (@abs(eb.integrated_lufs - @as(f64, m.target_lufs)) <= lufs_tol);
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
        .ok = (failed_count == 0 and !stream.fps_mismatch and !stream.nonuniform_timing and loudness_ok),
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

/// Cues timed from decoded video frames (everything except audio beats; markers never measure).
fn isFrameTimedCue(kind: []const u8) bool {
    return !std.mem.eql(u8, kind, "audio_beat");
}

/// Presentation times of the first video stream's packets, sorted. Reads packet headers only,
/// so it is cheap even for long films.
fn probeVideoPts(allocator: std.mem.Allocator, media_path: []const u8) ![]f64 {
    const res = try std.process.run(allocator, safe_fs.defaultIo(), .{
        .argv = &.{
            "ffprobe",
            "-v",
            "error",
            "-select_streams",
            "v:0",
            "-show_entries",
            "packet=pts_time",
            "-of",
            "csv=p=0",
            media_path,
        },
        .stdout_limit = .limited(64 * 1024 * 1024),
        .stderr_limit = .limited(256 * 1024),
    });
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) return error.FfprobeFailed;

    var list: std.ArrayList(f64) = .empty;
    errdefer list.deinit(allocator);
    var lines = std.mem.tokenizeAny(u8, res.stdout, "\r\n");
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t,");
        const v = std.fmt.parseFloat(f64, line) catch continue; // "N/A"
        if (std.math.isFinite(v)) try list.append(allocator, v);
    }
    const out = try list.toOwnedSlice(allocator);
    std.mem.sort(f64, out, {}, std.sort.asc(f64));
    return out;
}

/// True when sorted presentation times sit on the `k / fps` grid, at most a quarter frame off:
/// what the frame-index timing in `verifyVisualCue` assumes. A file with no timestamps passes
/// (there is nothing to contradict the assumption).
pub fn ptsOnFrameGrid(pts_sorted: []const f64, fps: f64) bool {
    if (!(fps > 0.0)) return false;
    const period = 1.0 / fps;
    const slack = 0.25 * period;
    for (pts_sorted, 0..) |t, i| {
        if (@abs(t * fps - @round(t * fps)) * period > slack) return false;
        if (i > 0 and @abs((t - pts_sorted[i - 1]) - period) > slack) return false;
    }
    return true;
}

fn cueStates(s: *const stage_mod.Stage, state_id: ?[]const u8) []const stage_mod.UiState {
    if (state_id) |id| {
        for (s.states) |st| if (std.mem.eql(u8, st.id, id)) return s.states;
        for (s.objects orelse &.{}) |obj| {
            for (obj.states) |st| if (std.mem.eql(u8, st.id, id)) return obj.states;
        }
    }
    return s.primaryStates();
}

fn evaluateSingleCue(
    allocator: std.mem.Allocator,
    s: *const stage_mod.Stage,
    media_path: []const u8,
    stream: StreamInfo,
    lut: *const [256]f64,
    fps: f64,
    pts: []const f64,
    cue: stage_mod.Cue,
    time_offset_sec: f64,
) !CueResult {
    const expect = cue.expect orelse stage_mod.CueExpect{};
    const tol_ms = expect.tol_ms;
    var clip_cue = cue;
    clip_cue.t_sec = cue.t_sec - time_offset_sec;

    if (std.mem.eql(u8, cue.kind, "marker") or (std.mem.eql(u8, cue.kind, "custom") and cue.expect == null)) {
        return .{
            .id = cue.id,
            .kind = cue.kind,
            .expected_t_sec = clip_cue.t_sec,
            .expected_peak_t_sec = clip_cue.t_sec,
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
                .expected_t_sec = clip_cue.t_sec,
                .expected_peak_t_sec = clip_cue.t_sec,
                .tol_ms = tol_ms,
                .passed = false,
                .reason = "no_audio_stream_in_media",
            };
        }
        // Always measure the delivered file. A stem WAV lying next to it (`expect.stem_id`) is
        // not evidence: it can be stale or missing from the mix, so it never certifies a beat.
        return verifyAudioBeat(allocator, media_path, clip_cue, tol_ms);
    }

    if (std.mem.eql(u8, cue.kind, "camera_hit") or std.mem.eql(u8, cue.kind, "focus_lock")) {
        return .{
            .id = cue.id,
            .kind = cue.kind,
            .expected_t_sec = clip_cue.t_sec,
            .expected_peak_t_sec = clip_cue.t_sec,
            .tol_ms = tol_ms,
            .passed = false,
            .reason = "unsupported_visual_cue_kind",
        };
    }

    // The state this cue verifies: the one it names, else the nearest one in time. Its crossfade
    // length sets the expectation (only when the cue names it or sits within 50 ms of it).
    // Neighbours and fade spans only have meaning within the owning object's timeline.
    const states = cueStates(s, expect.state_id);
    var named: ?usize = null;
    if (expect.state_id) |sid| {
        for (states, 0..) |st, i| {
            if (std.mem.eql(u8, st.id, sid)) {
                named = i;
                break;
            }
        }
    }
    var nearest: ?usize = null;
    for (states, 0..) |st, i| {
        if (nearest == null or @abs(st.t_sec - cue.t_sec) < @abs(states[nearest.?].t_sec - cue.t_sec)) nearest = i;
    }
    var crossfade_dur: f64 = 0.0;
    if (std.mem.eql(u8, cue.kind, "state_cut")) {
        const match: ?usize = if (expect.state_id != null)
            named
        else if (nearest) |i| (if (@abs(states[i].t_sec - cue.t_sec) < 0.05) i else null) else null;
        if (match) |i| {
            if (std.mem.eql(u8, states[i].transition.type, "crossfade")) crossfade_dur = states[i].transition.duration_sec;
        }
    }
    if (crossfade_dur <= 1e-6) crossfade_dur = 0.0;
    // The renderer's state timeline on the frame grid (`Drawing`), shifted into clip time when
    // verifying a sub-range render so every transition is measured as it is drawn.
    const marks = try allocator.alloc(Mark, states.len);
    defer allocator.free(marks);
    for (states, marks) |st, *m| m.* = .{ .t_sec = st.t_sec - time_offset_sec, .fade_sec = renderedCrossfadeSec(st) };
    const first_buf = try allocator.alloc(i64, marks.len);
    defer allocator.free(first_buf);
    const end_buf = try allocator.alloc(i64, marks.len);
    defer allocator.free(end_buf);
    const stage_drawing = Drawing.init(marks, first_buf, end_buf, fps);
    // A cue on the first state (which has no transition) or on no state at all is measured as a
    // lone change at its own time.
    const lone_marks = [2]Mark{ .{ .t_sec = 0.0, .fade_sec = 0.0 }, .{ .t_sec = clip_cue.t_sec, .fade_sec = crossfade_dur } };
    var lone_first: [2]i64 = undefined;
    var lone_end: [2]i64 = undefined;
    const lone_drawing = Drawing.init(&lone_marks, &lone_first, &lone_end, fps);

    const own_state = named orelse nearest;
    // The named or nearest state as drawn, on its own clock (so whether it shows at all doesn't
    // depend on the cue's time), expected on the cue's. A cue naming a state the stage doesn't
    // have keeps to its own time too.
    const named_missing = expect.state_id != null and named == null;
    const own: Transition = if (own_state != null and own_state.? > 0 and !named_missing)
        .{ .drawing = &stage_drawing, .state = own_state.?, .shift_sec = cue.t_sec - states[own_state.?].t_sec }
    else
        .{ .drawing = &lone_drawing, .state = 1 };
    if (own.drawing == &stage_drawing and stage_drawing.span(own.state) == null) {
        return .{
            .id = cue.id,
            .kind = cue.kind,
            .expected_t_sec = clip_cue.t_sec,
            .expected_peak_t_sec = clip_cue.t_sec,
            .tol_ms = tol_ms,
            .passed = false,
            .reason = "state_hidden_by_next_state",
        };
    }
    const neighbours = try allocator.alloc(usize, states.len);
    defer allocator.free(neighbours);
    var n_neighbours: usize = 0;
    for (1..@max(1, states.len)) |j| {
        if (own_state != null and j == own_state.?) continue;
        neighbours[n_neighbours] = j;
        n_neighbours += 1;
    }
    // Where the change is expected, on the frame grid the renderer draws it on, moved onto the
    // cue's clock: a cut on the first frame that shows the state (a cut between frames can only
    // appear on the next one), a crossfade where its drawn change is centred.
    const expected_peak = if (crossfade_dur > 0.0) blk: {
        const p = own.drawing.profile(own.state) orelse break :blk clip_cue.t_sec + 0.5 * crossfade_dur;
        break :blk p.center_t_sec + own.shift_sec;
    } else if (own.drawing.span(own.state)) |sp|
        @as(f64, @floatFromInt(sp.first + 1)) / fps + own.shift_sec
    else
        clip_cue.t_sec;
    // Camera speed can only jump at keyframes, so they are the only places the crossfade
    // baseline may step (see `regionExcess`).
    const kf_times = try allocator.alloc(f64, s.keyframes.len);
    defer allocator.free(kf_times);
    for (s.keyframes, kf_times) |kf, *t| t.* = kf.t_sec - time_offset_sec;
    return verifyVisualCue(allocator, media_path, lut, fps, clip_cue, .{
        .expected_peak = expected_peak,
        .crossfade_dur = crossfade_dur,
        .own = own,
        .min_delta = expect.luma_delta_min orelse 0.010,
        .tol_ms = tol_ms,
        .keyframe_times = kf_times,
        .stage = &stage_drawing,
        .neighbours = neighbours[0..n_neighbours],
        .video_start_sec = stream.video_start_sec,
        .pts = pts,
    });
}

/// Delta intervals (interval `k` is the change from frame `k` to frame `k + 1`, absolute indices).
pub const FrameSpan = struct {
    first: i64,
    last: i64,
};

/// Frame-index arithmetic on stage times. Fade lengths are only required to be finite, so clamp
/// before converting: a 1e20 s fade on some other state must not overflow the cast.
fn frameIndex(x: f64) i64 {
    if (!std.math.isFinite(x)) return if (x > 0) FRAME_INDEX_LIMIT else -FRAME_INDEX_LIMIT;
    return @intFromFloat(std.math.clamp(x, -@as(f64, @floatFromInt(FRAME_INDEX_LIMIT)), @as(f64, @floatFromInt(FRAME_INDEX_LIMIT))));
}
const FRAME_INDEX_LIMIT: i64 = 1 << 40;

/// A state change as `timeline.zig` takes it: the state is current from `t_sec`, and a crossfade
/// (`fade_sec > 0`; the first state never fades) mixes over from the previous state for `fade_sec`.
pub const Mark = struct {
    t_sec: f64,
    fade_sec: f64,
};

const FrameTest = enum { at, faded };

/// `timeline.zig`'s own comparisons on frame `k`'s time `k / fps` (`timeSecForFrame`): whether
/// the state at `t` is due (`time_sec >= st.t_sec`), or its crossfade of `d` is over
/// (`!(elapsed < d)`).
fn frameTest(which: FrameTest, k: i64, t: f64, d: f64, fps: f64) bool {
    const tk = @as(f64, @floatFromInt(k)) / fps;
    return switch (which) {
        .at => tk >= t,
        .faded => tk - t >= d,
    };
}

/// The first frame `k >= 0` that passes `frameTest`, which stays passed from there on. Exact
/// against the renderer: `ceil` of the product only guesses, and can be a frame off at an edge.
fn firstFrame(which: FrameTest, t: f64, d: f64, fps: f64) i64 {
    const guess = switch (which) {
        .at => t * fps,
        .faded => (t + d) * fps,
    };
    var k = std.math.clamp(frameIndex(@ceil(guess)), 0, FRAME_INDEX_LIMIT);
    var steps: usize = 0;
    while (k > 0 and steps < 4 and frameTest(which, k - 1, t, d, fps)) : (steps += 1) k -= 1;
    steps = 0;
    while (k < FRAME_INDEX_LIMIT and steps < 4 and !frameTest(which, k, t, d, fps)) : (steps += 1) k += 1;
    return k;
}

fn smoothstep01(u: f64) f64 {
    const x = std.math.clamp(u, 0.0, 1.0);
    return x * x * (3.0 - 2.0 * x);
}

/// The renderer's state timeline sampled on the frame grid, exactly as `timeline.zig` evaluates
/// it: state `i` is current from its first frame `first[i]` until a later state's, and while it
/// crossfades (until `fade_end[i]`) the picture is the previous state mixed into it by a
/// smoothstep. Only the current state and the one before it are ever on screen, so a fade still
/// running when the next state starts is cut off there, and a state can show only as the start
/// of the next one's fade, or not at all.
pub const Drawing = struct {
    marks: []const Mark,
    first: []const i64,
    fade_end: []const i64,
    fps: f64,

    /// Fills `first` and `fade_end` (one per mark; marks sorted by time, as stages are) and
    /// returns the drawing over them.
    pub fn init(marks: []const Mark, first: []i64, fade_end: []i64, fps: f64) Drawing {
        for (marks, first, fade_end, 0..) |m, *f, *e, i| {
            f.* = firstFrame(.at, m.t_sec, 0.0, fps);
            e.* = if (i > 0 and m.fade_sec > 0.0) @max(f.*, firstFrame(.faded, m.t_sec, m.fade_sec, fps)) else f.*;
        }
        return .{ .marks = marks, .first = first, .fade_end = fade_end, .fps = fps };
    }

    /// The state current on frame `k`: the last one whose first frame has come (the first state
    /// before then).
    fn current(self: Drawing, k: i64) usize {
        var lo: usize = 0;
        var hi: usize = self.first.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.first[mid] <= k) lo = mid + 1 else hi = mid;
        }
        return if (lo == 0) 0 else lo - 1;
    }

    fn fadingOn(self: Drawing, i: usize, k: i64) bool {
        return i > 0 and k >= self.first[i] and k < self.fade_end[i];
    }

    fn mixOn(self: Drawing, i: usize, k: i64) f64 {
        const m = self.marks[i];
        return smoothstep01((@as(f64, @floatFromInt(k)) / self.fps - m.t_sec) / m.fade_sec);
    }

    /// How much of frame `k` is state `i`, from 0 to 1.
    pub fn presence(self: Drawing, i: usize, k: i64) f64 {
        const c = self.current(k);
        if (c == i) return if (self.fadingOn(i, k)) self.mixOn(i, k) else 1.0;
        if (c == i + 1 and self.fadingOn(i + 1, k)) return 1.0 - self.mixOn(i + 1, k);
        return 0.0;
    }

    /// How much more of frame `k + 1` than of frame `k` is state `i` (interval `k`).
    pub fn rise(self: Drawing, i: usize, k: i64) f64 {
        return self.presence(i, k + 1) - self.presence(i, k);
    }

    /// The intervals state `i` rises over, before an interval it shares with a neighbour is given
    /// to one of them. From the interval into its first frame to the one into its fade's end or
    /// the next state's first frame, trimmed of ends that don't raise it: a fade starting on a
    /// frame is still the previous state there, and one the next state cuts off may fall into it.
    fn risingSpan(self: Drawing, i: usize) ?FrameSpan {
        if (i == 0 or i >= self.marks.len) return null;
        const next_first = if (i + 1 < self.marks.len) self.first[i + 1] else FRAME_INDEX_LIMIT;
        var lo = @max(self.first[i] - 1, 0);
        var hi = @min(self.fade_end[i], next_first) - 1;
        var steps: usize = 0;
        while (lo <= hi and steps < 3 and self.rise(i, lo) <= 0.0) : (steps += 1) lo += 1;
        steps = 0;
        while (hi >= lo and steps < 3 and self.rise(i, hi) <= 0.0) : (steps += 1) hi -= 1;
        return if (hi >= lo) .{ .first = lo, .last = hi } else null;
    }

    /// The intervals over which state `i` comes onto the screen, or null when it never does (a
    /// later state takes over on the same frame). Only neighbouring states can rise over the same
    /// interval (a fade still running when the next one starts between frames); it goes to the
    /// one that rises more, the earlier on a tie.
    pub fn span(self: Drawing, i: usize) ?FrameSpan {
        var sp = self.risingSpan(i) orelse return null;
        if (i > 1) {
            if (self.risingSpan(i - 1)) |prev| {
                if (prev.last == sp.first and self.rise(i - 1, sp.first) >= self.rise(i, sp.first)) sp.first += 1;
            }
        }
        if (self.risingSpan(i + 1)) |next| {
            if (next.first == sp.last and self.rise(i + 1, sp.last) > self.rise(i, sp.last)) sp.last -= 1;
        }
        return if (sp.last >= sp.first) sp else null;
    }

    pub const Profile = struct {
        /// The rise-weighted mean of the span's interval midpoints, on the frame grid.
        center_t_sec: f64,
        /// The range that mean can take when an interval shared with a neighbouring state (see
        /// below) carries anywhere from none to all of both states' rise.
        center_lo_t_sec: f64,
        center_hi_t_sec: f64,
        /// The largest single interval's share of the rise (1.0 for a cut).
        peak_share: f64,
        /// The most that share can be over the same range.
        peak_share_max: f64,
    };

    /// Where state `i`'s drawn change is centred and how concentrated it is; null when it never
    /// shows or is too long to sample (no window that long can be decoded anyway).
    ///
    /// At an end of the span the neighbouring state may rise too (a fade starting between frames
    /// while the previous one still runs). What that interval does to the picture depends on the
    /// two states' images: the changes can add up, or cancel when a fade returns to an earlier
    /// look. So that interval is allowed any weight from none to both rises together.
    pub fn profile(self: Drawing, i: usize) ?Profile {
        const sp = self.span(i) orelse return null;
        if (sp.last - sp.first > PROFILE_MAX_INTERVALS) return null;
        const mid = struct {
            fn at(k: i64, fps: f64) f64 {
                return (@as(f64, @floatFromInt(k)) + 0.5) / fps;
            }
        }.at;
        // Interior intervals, then the shared ends with their drawn rise and their cap.
        var sum: f64 = 0.0;
        var t_sum: f64 = 0.0;
        var peak: f64 = 0.0;
        var e_a: f64 = 0.0;
        var cap_a: f64 = 0.0;
        var e_b: f64 = 0.0;
        var cap_b: f64 = 0.0;
        const other_a: f64 = if (i > 1) @max(0.0, self.rise(i - 1, sp.first)) else 0.0;
        const other_b: f64 = if (i + 1 < self.marks.len) @max(0.0, self.rise(i + 1, sp.last)) else 0.0;
        var k = sp.first;
        while (k <= sp.last) : (k += 1) {
            const e = @max(0.0, self.rise(i, k));
            if (k == sp.first and other_a > 0.0) {
                e_a = e;
                cap_a = e + other_a;
            } else if (k == sp.last and other_b > 0.0) {
                e_b = e;
                cap_b = e + other_b;
            } else {
                sum += e;
                t_sum += e * mid(k, self.fps);
                peak = @max(peak, e);
            }
        }
        const t_a = mid(sp.first, self.fps);
        const t_b = mid(sp.last, self.fps);
        const fallback = @as(f64, @floatFromInt(sp.first + sp.last + 1)) * 0.5 / self.fps;
        const Weighted = struct {
            sum: f64,
            t_sum: f64,
            peak: f64,
            fn with(base: @This(), w: f64, t: f64) @This() {
                return .{ .sum = base.sum + w, .t_sum = base.t_sum + w * t, .peak = @max(base.peak, w) };
            }
            fn center(self_: @This()) ?f64 {
                return if (self_.sum > 1e-12) self_.t_sum / self_.sum else null;
            }
            fn share(self_: @This()) ?f64 {
                return if (self_.sum > 1e-12) self_.peak / self_.sum else null;
            }
        };
        const interior = Weighted{ .sum = sum, .t_sum = t_sum, .peak = peak };
        const drawn = interior.with(e_a, t_a).with(e_b, t_b);
        const center = drawn.center() orelse fallback;
        // The centroid falls as the early end's weight grows and rises with the late end's.
        const lo = interior.with(cap_a, t_a).center() orelse center;
        const hi = interior.with(cap_b, t_b).center() orelse center;
        var share_max: f64 = drawn.share() orelse 1.0;
        for ([_]f64{ 0.0, cap_a }) |wa| {
            for ([_]f64{ 0.0, cap_b }) |wb| {
                if (interior.with(wa, t_a).with(wb, t_b).share()) |s| share_max = @max(share_max, s);
            }
        }
        return .{
            .center_t_sec = center,
            .center_lo_t_sec = @min(lo, center),
            .center_hi_t_sec = @max(hi, center),
            .peak_share = drawn.share() orelse 1.0,
            .peak_share_max = share_max,
        };
    }
};

/// Longer than any decodable window (`GRAY_DECODE_LIMIT`), short enough to sample quickly.
const PROFILE_MAX_INTERVALS: i64 = 1 << 16;

/// A transition to measure: state `state` of `drawing`, expected `shift_sec` later than drawn (a
/// cue a little off its state's time keeps its own clock).
const Transition = struct {
    drawing: *const Drawing,
    state: usize,
    shift_sec: f64 = 0.0,
};

/// The crossfade length the renderer actually draws for a state (`timeline.zig`): 0 for a cut,
/// an unknown transition type, or a zero-length fade.
fn renderedCrossfadeSec(st: stage_mod.UiState) f64 {
    const kind = stage_mod.TransitionKind.fromString(st.transition.type) catch .cut;
    return if (kind == .crossfade and st.transition.duration_sec > 1e-6) st.transition.duration_sec else 0.0;
}

fn inSpans(interval: i64, spans: []const FrameSpan) bool {
    for (spans) |sp| {
        if (interval >= sp.first and interval <= sp.last) return true;
    }
    return false;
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
/// Frames of slack on each side of a candidate crossfade span.
pub const CROSSFADE_SPAN_MARGIN_FRAMES: usize = 1;
/// Frame intervals on each side of a candidate span used for its local baselines.
pub const CROSSFADE_FLANK_FRAMES: usize = 4;
/// A placement further from the expected span must carry this much more excess (relative) to win,
/// so camera residue doesn't nudge an on-time fade a frame over. A fade a frame or two off can then
/// lose a tail interval worth under this share of its energy, which moves the centroid by at most
/// a couple of milliseconds; anything later shifts the winning placement and is measured whole.
pub const CROSSFADE_SHIFT_HYSTERESIS: f64 = 0.05;

/// A drawn change with at least this share outside its largest interval can be told from a hard
/// cut.
const HARD_CUT_MIN_SPREAD: f64 = 0.02;

pub const CrossfadeMeasure = struct {
    /// Excess-weighted centroid of the located transition, each interval at the midpoint of its
    /// frames' delivered times when those are known, else on the frame grid.
    center_t_sec: f64,
    /// The same centroid of the drawn change on the frame grid (`Drawing.profile`): where
    /// `center_t_sec` should land. Equals `t + 0.5 * dur` for a frame-aligned, uninterrupted fade.
    expected_center_t_sec: f64,
    /// Where it may land when an interval is shared with a neighbouring state
    /// (`Drawing.Profile`); both equal `expected_center_t_sec` otherwise.
    expected_lo_t_sec: f64,
    expected_hi_t_sec: f64,
    /// Frames between the expected span and the located one (negative = early).
    shift_frames: i64,
    peak_excess: f64,
    /// The two largest intervals' excess together.
    top2_excess: f64,
    total_excess: f64,
    /// The largest single interval's share of `total_excess` (about 1.0 for a hard cut).
    peak_share: f64,
    /// The most concentrated the drawn change can be (`Drawing.Profile.peak_share_max`).
    expected_peak_share: f64,
    /// Delta indices `[lo, hi]` (relative to `first_frame`) the transition was measured over.
    lo: usize,
    hi: usize,
    baseline_pre: f64,
    baseline_post: f64,

    /// A single-interval jump where a fade spread over several intervals was expected: the
    /// measured peak share sits closer to a hard cut (1.0) than to the expected profile. A drawn
    /// change almost all in one interval (a long fade the next state cuts off just after it
    /// starts) is itself a jump.
    pub fn looksLikeHardCut(self: CrossfadeMeasure) bool {
        const spread = 1.0 - self.expected_peak_share;
        return spread >= HARD_CUT_MIN_SPREAD and self.peak_share > self.expected_peak_share + 0.5 * spread;
    }

    /// The expected centre nearest `t`.
    pub fn expectedNear(self: CrossfadeMeasure, t: f64) f64 {
        return std.math.clamp(t, self.expected_lo_t_sec, self.expected_hi_t_sec);
    }
};

const RegionExcess = struct {
    sum: f64,
    t_sum: f64,
    peak: f64,
    peak2: f64,
    base_pre: f64,
    base_post: f64,
};

/// Positive excess of `deltas[lo..hi]` over local baselines: the median of up to
/// `CROSSFADE_FLANK_FRAMES` intervals on each side. Camera speed may jump at a keyframe (the
/// starter presets start a `cubic_out` move exactly at the palette cue), so a flank never reaches
/// across a keyframe to the far side of the region's edge, and if a keyframe lies inside the
/// region the baseline steps from the pre to the post level there; otherwise it is interpolated
/// linearly. Flanks also stop at other states' transitions (`masked`), which are not camera motion.
/// The centroid weights each interval by the delivered times of its two frames (`times`, one per
/// frame of `deltas`) when given.
fn regionExcess(deltas: []const f64, first: i64, fps: f64, times: ?[]const f64, lo: i64, hi: i64, keyframe_times: []const f64, masked: []const FrameSpan) RegionExcess {
    const n_i: i64 = @intCast(deltas.len);
    const flank: i64 = @intCast(CROSSFADE_FLANK_FRAMES);
    const t_lo = @as(f64, @floatFromInt(first + lo)) / fps;
    const t_hi = @as(f64, @floatFromInt(first + hi + 1)) / fps;
    // Frame-index bounds the flanks may not cross: the last keyframe at or before the region's
    // start, and the first one at or after its end.
    var pre_floor: i64 = lo - flank;
    var post_ceil: i64 = hi + 1 + flank;
    for (keyframe_times) |k| {
        const kf = frameIndex(@ceil(k * fps - 1e-6));
        if (k <= t_lo + 1e-9) pre_floor = @max(pre_floor, kf - first);
        const kc = frameIndex(@floor(k * fps + 1e-6));
        if (k >= t_hi - 1e-9) post_ceil = @min(post_ceil, kc - first);
    }
    for (masked) |sp| {
        if (sp.last - first < lo) pre_floor = @max(pre_floor, sp.last - first + 1);
        if (sp.first - first > hi) post_ceil = @min(post_ceil, sp.first - first);
    }
    var pre_buf: [CROSSFADE_FLANK_FRAMES]f64 = undefined;
    var post_buf: [CROSSFADE_FLANK_FRAMES]f64 = undefined;
    const pre_lo: usize = @intCast(std.math.clamp(pre_floor, 0, lo));
    const pre = deltas[pre_lo..@intCast(lo)];
    const post_hi: usize = @intCast(std.math.clamp(post_ceil, hi + 1, n_i));
    const post = deltas[@intCast(hi + 1)..post_hi];
    const pre_med = medianSmall(pre, &pre_buf);
    const post_med = medianSmall(post, &post_buf);
    const base_pre: f64 = pre_med orelse post_med orelse 0.0;
    const base_post: f64 = post_med orelse base_pre;

    var kink: ?f64 = null;
    for (keyframe_times) |k| {
        if (k > t_lo and k < t_hi) {
            kink = k;
            break;
        }
    }

    var out = RegionExcess{ .sum = 0.0, .t_sum = 0.0, .peak = 0.0, .peak2 = 0.0, .base_pre = base_pre, .base_post = base_post };
    const span_len: f64 = @floatFromInt(@max(@as(i64, 1), hi - lo));
    var j: i64 = lo;
    while (j <= hi) : (j += 1) {
        const t_grid = (@as(f64, @floatFromInt(first + j)) + 0.5) / fps;
        const base = if (kink) |k|
            (if (t_grid < k) base_pre else base_post)
        else
            base_pre + (base_post - base_pre) * (@as(f64, @floatFromInt(j - lo)) / span_len);
        const ex = @max(0.0, deltas[@intCast(j)] - base);
        const t_mid = if (times) |ts| 0.5 * (ts[@intCast(j)] + ts[@intCast(j + 1)]) else t_grid;
        out.sum += ex;
        out.t_sum += ex * t_mid;
        if (ex > out.peak) {
            out.peak2 = out.peak;
            out.peak = ex;
        } else out.peak2 = @max(out.peak2, ex);
    }
    return out;
}

/// Locates a drawn transition in a series of frame-difference energies and measures where it sits.
///
/// `deltas[j]` is the difference between frames `first_frame + j` and `first_frame + j + 1`. The
/// expected span covers the intervals over which `t`'s state comes onto the screen
/// (`Drawing.span`); it is slid across the whole series (widened by
/// `CROSSFADE_SPAN_MARGIN_FRAMES`) and the placement with the most excess over its local baselines
/// (see `regionExcess`) is the transition, near-ties going to the placement nearest the expected
/// one, the drawn span moved by `t.shift_sec` (`CROSSFADE_SHIFT_HYSTERESIS`). Measuring the whole located transition, not just the part that
/// overlaps the expected span, keeps a late or early fade from being clipped towards the expected
/// time, and a stronger change elsewhere in the window wins over a small blip on the span. The
/// centroid of that placement is compared with the same centroid of the drawn change
/// (`Drawing.profile`), so the two use one convention whatever the fade's length, phase or
/// interruption. Other states' transitions set aside (`masked`: the ones known to have happened,
/// or every other drawn span when judging a neighbour) are never part of the measurement: no
/// placement may overlap one, the measured region is clipped short of them, and the baselines stop
/// at them. Returns null when nothing rises above the baselines, when every placement overlaps a
/// masked transition, or when the span is far longer than the series (it can't be placed there).
fn measureDrawnFade(
    deltas: []const f64,
    first_frame: u64,
    times: ?[]const f64,
    t: Transition,
    keyframe_times: []const f64,
    masked: []const FrameSpan,
    bounds: ?FrameSpan,
) ?CrossfadeMeasure {
    const n = deltas.len;
    const fps = t.drawing.fps;
    if (n == 0 or !(fps > 0.0)) return null;
    const first: i64 = @intCast(first_frame);
    const n_i: i64 = @intCast(n);

    const span = t.drawing.span(t.state) orelse return null;
    if (span.last - span.first > 4 * n_i + 64) return null;
    const prof = t.drawing.profile(t.state) orelse return null;

    const js = span.first - first;
    const je = span.last - first;
    const margin: i64 = @intCast(CROSSFADE_SPAN_MARGIN_FRAMES);
    // Where the span is expected: as drawn, moved onto the cue's clock (`shift_sec`, clamped so a
    // state far off the film can't overflow it).
    const s_exp: i64 = blk: {
        const x = @round(t.shift_sec * fps);
        const lim: f64 = @floatFromInt(2 * FRAME_INDEX_LIMIT);
        break :blk if (std.math.isFinite(x)) @intFromFloat(std.math.clamp(x, -lim, lim)) else 0;
    };
    // Shifts that keep the whole expected span inside the series (and inside `bounds`, absolute
    // intervals, when given); the expected shift is always tried, even when the window clips it,
    // so a short window still measures what it has. Only placements that reach the series are
    // tried at all, so the search stays within the decoded frames however far the span is drawn
    // from them.
    var s_min: i64 = @min(s_exp, -js);
    var s_max: i64 = @max(s_exp, (n_i - 1) - je);
    if (bounds) |bd| {
        s_min = @min(s_exp, @max(s_min, (bd.first - first) - js));
        s_max = @max(s_exp, @min(s_max, (bd.last - first) - je));
    }
    s_min = @max(s_min, -je - margin);
    s_max = @min(s_max, (n_i - 1) - js + margin);
    if (s_min > s_max) return null;
    const s_c = std.math.clamp(s_exp, s_min, s_max);

    var best: ?RegionExcess = null;
    var best_shift: i64 = 0;
    var best_lo: i64 = 0;
    var best_hi: i64 = 0;
    const reach: i64 = @max(s_c - s_min, s_max - s_c);
    var r: i64 = 0;
    while (r <= reach) : (r += 1) {
        for ([_]i64{ s_c - r, s_c + r }, 0..) |s, side| {
            if (r == 0 and side == 1) continue;
            if (s < s_min or s > s_max) continue;
            var lo = @max(0, js + s - margin);
            var hi = @min(n_i - 1, je + s + margin);
            var on_masked = false;
            for (masked) |sp| {
                const a = sp.first - first;
                const b = sp.last - first;
                if (b < js + s) {
                    lo = @max(lo, b + 1);
                } else if (a > je + s) {
                    hi = @min(hi, a - 1);
                } else on_masked = true;
            }
            if (on_masked or hi < lo) continue;
            const reg = regionExcess(deltas, first, fps, times, lo, hi, keyframe_times, masked);
            const beats = if (best) |b| reg.sum > b.sum * (1.0 + CROSSFADE_SHIFT_HYSTERESIS) + 1e-15 else true;
            if (beats) {
                best = reg;
                best_shift = s;
                best_lo = lo;
                best_hi = hi;
            }
        }
    }
    const reg = best orelse return null;
    if (reg.sum <= 1e-12) return null;
    return .{
        .center_t_sec = reg.t_sum / reg.sum,
        .expected_center_t_sec = prof.center_t_sec,
        .expected_lo_t_sec = prof.center_lo_t_sec,
        .expected_hi_t_sec = prof.center_hi_t_sec,
        .shift_frames = best_shift,
        .peak_excess = reg.peak,
        .top2_excess = reg.peak + reg.peak2,
        .total_excess = reg.sum,
        .peak_share = reg.peak / reg.sum,
        .expected_peak_share = prof.peak_share_max,
        .lo = @intCast(best_lo),
        .hi = @intCast(best_hi),
        .baseline_pre = reg.base_pre,
        .baseline_post = reg.base_post,
    };
}

/// `measureDrawnFade` for a lone smoothstep crossfade of `dur_sec` starting at `start_t_sec`, on
/// the frame grid.
pub fn measureCrossfade(
    deltas: []const f64,
    first_frame: u64,
    fps: f64,
    start_t_sec: f64,
    dur_sec: f64,
    keyframe_times: []const f64,
    masked: []const FrameSpan,
) ?CrossfadeMeasure {
    if (!(fps > 0.0) or !std.math.isFinite(start_t_sec) or !std.math.isFinite(dur_sec) or !(dur_sec > 0.0)) return null;
    const marks = [2]Mark{ .{ .t_sec = 0.0, .fade_sec = 0.0 }, .{ .t_sec = start_t_sec, .fade_sec = dur_sec } };
    var first: [2]i64 = undefined;
    var fade_end: [2]i64 = undefined;
    const drawing = Drawing.init(&marks, &first, &fade_end, fps);
    return measureDrawnFade(deltas, first_frame, null, .{ .drawing = &drawing, .state = 1 }, keyframe_times, masked, null);
}

fn medianSmall(values: []const f64, buf: []f64) ?f64 {
    if (values.len == 0) return null;
    const k = @min(values.len, buf.len);
    @memcpy(buf[0..k], values[0..k]);
    std.mem.sort(f64, buf[0..k], {}, std.sort.asc(f64));
    return if (k % 2 == 1) buf[k / 2] else 0.5 * (buf[k / 2 - 1] + buf[k / 2]);
}

const N_BLOCKS: usize = BLOCKS_X * BLOCKS_Y;

/// Mean absolute difference of the 16x9 linear-light block means between frames `a` and `b`.
fn blockMeanChange(means: []const f64, a: usize, b: usize) f64 {
    var sum: f64 = 0.0;
    for (0..N_BLOCKS) |k| sum += @abs(means[b * N_BLOCKS + k] - means[a * N_BLOCKS + k]);
    return sum / @as(f64, @floatFromInt(N_BLOCKS));
}

/// Mean absolute per-pixel linear-light difference between two 160x90 gray frames.
fn pixelChange(pixels: LumaFrames, a: usize, b: usize) f64 {
    const frame_bytes = THUMB_W * THUMB_H;
    const fa = pixels.bytes[a * frame_bytes ..][0..frame_bytes];
    const fb = pixels.bytes[b * frame_bytes ..][0..frame_bytes];
    var sum: f64 = 0.0;
    for (fa, fb) |va, vb| sum += @abs(pixels.lut[vb] - pixels.lut[va]);
    return sum / @as(f64, @floatFromInt(frame_bytes));
}

/// A transition must leave the picture changed. Per pixel, the frame after it must differ from the
/// frame before it by at least this share of the most any frame in between differs (for a hard
/// cut, the jump itself). A state change moves each pixel one way, so its endpoint is the most
/// changed frame; a flash (a frame or two of something else, then back) differs hugely in the
/// middle and barely at the end. Per pixel rather than per block: two states can share block means
/// (inverse patterns, swapped text) and still be completely different pictures.
///
///
/// Where block means carry most of a crossfade's change (`BLOCK_CHANGE_SHOWS_RATIO`), its net
/// block change must also be this share of its two largest intervals' excess
/// (`CrossfadeMeasure.top2_excess`). A spread fade's net change dwarfs them; an overshoot (a jump
/// well past the new state, then partway back) is made of them, yet can keep half its per-pixel
/// peak. Block means, not pixels, so camera texture moving through the fade doesn't count, and
/// only the two largest intervals, so camera residue doesn't add up over a long one.
pub const NET_CHANGE_MIN_RATIO: f64 = 0.5;
/// The block-mean check applies when the largest block-mean change is at least this share of the
/// largest per-pixel one. Below that the change is mostly fine detail (text, patterns), whose
/// block means can rise and fall while every pixel moves one way, so the per-pixel check decides.
const BLOCK_CHANGE_SHOWS_RATIO: f64 = 0.5;
/// Frames after a hard cut's jump at which its net change is read (a flash of up to two frames
/// has reverted by then).
const CUT_NET_LOOKAHEAD_FRAMES: usize = 3;

/// Whether a located crossfade failed to leave the picture changed (`NET_CHANGE_MIN_RATIO`).
fn fadeIsFlash(pixels: LumaFrames, means: []const f64, m: CrossfadeMeasure) bool {
    var pixel_peak: f64 = 0.0;
    var block_peak: f64 = 0.0;
    var k = m.lo + 1;
    while (k <= m.hi + 1) : (k += 1) {
        pixel_peak = @max(pixel_peak, pixelChange(pixels, m.lo, k));
        block_peak = @max(block_peak, blockMeanChange(means, m.lo, k));
    }
    if (pixelChange(pixels, m.lo, m.hi + 1) < NET_CHANGE_MIN_RATIO * pixel_peak) return true;
    return block_peak >= BLOCK_CHANGE_SHOWS_RATIO * pixel_peak and
        blockMeanChange(means, m.lo, m.hi + 1) < NET_CHANGE_MIN_RATIO * m.top2_excess;
}

/// Whether a hard cut's jump of `jump` over interval `idx` (relative to `first`) has reverted
/// `CUT_NET_LOOKAHEAD_FRAMES` on. The net change is never read past the start of another drawn
/// transition (`spans`, absolute intervals), which changes the picture on purpose.
fn cutIsFlash(pixels: LumaFrames, n_frames: usize, first: i64, idx: usize, jump: f64, spans: []const FrameSpan) bool {
    var end = @min(idx + CUT_NET_LOOKAHEAD_FRAMES, n_frames - 1);
    for (spans) |sp| {
        const a = sp.first - first;
        if (a > @as(i64, @intCast(idx))) end = @min(end, @as(usize, @intCast(a)));
    }
    return pixelChange(pixels, idx, end) < NET_CHANGE_MIN_RATIO * jump;
}

/// The 16x9 linear-light block means of each 160x90 frame, `N_BLOCKS` per frame. Caller owns it.
pub fn blockMeans(allocator: std.mem.Allocator, pixels: []const u8, n_frames: usize) ![]f64 {
    return linearBlockMeans(allocator, .{ .bytes = pixels, .lut = &LINEAR_LUMA_LUT }, n_frames);
}

fn linearBlockMeans(allocator: std.mem.Allocator, pixels: LumaFrames, n_frames: usize) ![]f64 {
    const frame_bytes = THUMB_W * THUMB_H;
    const n_blocks = N_BLOCKS;
    std.debug.assert(n_frames >= 1 and pixels.bytes.len >= n_frames * frame_bytes);
    const means = try allocator.alloc(f64, n_frames * n_blocks);
    errdefer allocator.free(means);
    const inv_area = 1.0 / @as(f64, @floatFromInt(BLOCK_PX * BLOCK_PX));
    for (0..n_frames) |k| {
        const frame = pixels.bytes[k * frame_bytes ..][0..frame_bytes];
        for (0..BLOCKS_Y) |by| {
            for (0..BLOCKS_X) |bx| {
                var sum: f64 = 0.0;
                for (0..BLOCK_PX) |yy| {
                    const row = (by * BLOCK_PX + yy) * THUMB_W + bx * BLOCK_PX;
                    for (frame[row..][0..BLOCK_PX]) |v| sum += pixels.lut[v];
                }
                means[k * n_blocks + by * BLOCKS_X + bx] = sum * inv_area;
            }
        }
    }
    return means;
}

/// Mean absolute change of the 16x9 linear-light block means between consecutive frames, from
/// `blockMeans`. Caller owns it.
pub fn blockMeanDeltas(allocator: std.mem.Allocator, means: []const f64, n_frames: usize) ![]f64 {
    const out = try allocator.alloc(f64, n_frames - 1);
    for (1..n_frames) |k| out[k - 1] = blockMeanChange(means, k - 1, k);
    return out;
}

/// The most bytes a window decode may return (`GRAY_DECODE_LIMIT / (160 * 90)` frames). A window
/// that needs more is refused before decoding (`transition_too_long_to_verify`).
const GRAY_DECODE_LIMIT: usize = 64 * 1024 * 1024;

/// Decodes `[seek_t, seek_t + win_len)` as 160x90 gray rawvideo. `-fps_mode passthrough` keeps
/// exactly the decoded frames: with the default constant-frame-rate muxing, ffmpeg duplicates the
/// first frame of a half-frame-offset seek, which used to label every delta one frame late.
/// ffmpeg < 5.1 has no `-fps_mode`, so fall back to the older `-vsync passthrough` spelling.
/// Returns `error.StreamTooLong` when the output passes `GRAY_DECODE_LIMIT`.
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
            .stdout_limit = .limited(GRAY_DECODE_LIMIT),
            .stderr_limit = .limited(4 * 1024 * 1024),
        });
        allocator.free(res.stderr);
        if (res.term == .exited and res.term.exited == 0) return res.stdout;
        allocator.free(res.stdout);
    }
    return null;
}

const VisualCueSpec = struct {
    /// Where the transition should be: the cue's time for a cut, the drawn fade's centroid on the
    /// cue's clock for a crossfade.
    expected_peak: f64,
    crossfade_dur: f64,
    /// This cue's transition as drawn.
    own: Transition,
    min_delta: f64,
    tol_ms: f64,
    keyframe_times: []const f64,
    /// The stage as drawn, and the states whose transitions are the cue's neighbours there. Only
    /// the ones that visibly happened are masked.
    stage: *const Drawing,
    neighbours: []const usize,
    /// Where the video stream starts, relative to the file start (`StreamInfo.video_start_sec`).
    video_start_sec: f64,
    /// Video presentation times relative to the file start, sorted.
    pts: []const f64,
};

fn visualFail(cue: stage_mod.Cue, spec: VisualCueSpec, reason: []const u8) CueResult {
    return .{
        .id = cue.id,
        .kind = cue.kind,
        .expected_t_sec = cue.t_sec,
        .expected_peak_t_sec = spec.expected_peak,
        .tol_ms = spec.tol_ms,
        .passed = false,
        .reason = reason,
    };
}

/// The smallest per-pixel linear-light delta that counts as a visual change. Linear-light deltas
/// on dark UIs are small, and a crossfade spreads its change over `dur * fps` frames, so the
/// threshold scales down with the fade length.
fn effMinDelta(min_delta: f64, fade_sec: f64, fps: f64) f64 {
    const lin_min = min_delta * 0.35;
    return if (fade_sec > 0.05) @max(0.0008, lin_min / @max(1.0, fade_sec * fps * 0.35)) else lin_min;
}

/// How long a fade's change is spread over as drawn: its length, or less when the next state cuts
/// it short.
fn drawnFadeSec(fade_sec: f64, span: FrameSpan, fps: f64) f64 {
    return @min(fade_sec, @as(f64, @floatFromInt(span.last - span.first + 1)) / fps);
}

/// When decoded frame `label` is presented: its own timestamp when the file has one on that grid
/// slot, else `label / fps`. Frames are numbered on the grid, so this restores any sub-frame offset
/// the grid check tolerates.
fn frameTimeSec(pts: []const f64, fps: f64, label: i64) f64 {
    const t = @as(f64, @floatFromInt(label)) / fps;
    var lo: usize = 0;
    var hi: usize = pts.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (pts[mid] < t) lo = mid + 1 else hi = mid;
    }
    var best: ?f64 = null;
    for ([_]usize{ lo -% 1, lo }) |i| {
        if (i < pts.len and (best == null or @abs(pts[i] - t) < @abs(best.? - t))) best = pts[i];
    }
    if (best) |p| {
        if (@abs(p - t) * fps <= 0.5) return p;
    }
    return t;
}

/// Decoded frames and their differences for one cue's window.
const Window = struct {
    deltas: []const f64,
    block_deltas: []const f64,
    pixels: LumaFrames,
    means: []const f64,
    first_frame: u64,
    n_frames: usize,
};

/// The span of a neighbouring state's transition when it visibly happened where and how it was
/// drawn, else null. Every other transition's drawn span is set aside (`others`), so an adjacent
/// change can't stand in for it or hide it. A fade is measured where it was drawn (no sliding):
/// it has to sit within a frame of its expected centroid, spread like a fade and clear the signal
/// threshold. A cut has to be a peak above it. Either way the picture has to stay changed
/// afterwards: a flash where a transition was drawn is not that transition. A neighbour that
/// didn't happen is never masked, so a late transition of the cue's own that lands on it is
/// still found.
fn neighbourHappened(dr: *const Drawing, j: usize, w: Window, keyframe_times: []const f64, others: []const FrameSpan) ?FrameSpan {
    const span = dr.span(j) orelse return null;
    const fps = dr.fps;
    const first: i64 = @intCast(w.first_frame);
    const n: i64 = @intCast(w.deltas.len);
    if (span.last - first < 0 or span.first - first > n - 1) return null;
    if (span.last > span.first) {
        const m = measureDrawnFade(w.block_deltas, w.first_frame, null, .{ .drawing = dr, .state = j }, keyframe_times, others, span) orelse return null;
        if (@abs(m.center_t_sec - m.expectedNear(m.center_t_sec)) > 1.0 / fps or m.looksLikeHardCut()) return null;
        var peak: f64 = 0.0;
        for (w.deltas[m.lo .. m.hi + 1]) |d| peak = @max(peak, d);
        if (peak < effMinDelta(0.010, drawnFadeSec(dr.marks[j].fade_sec, span, fps), fps)) return null;
        if (fadeIsFlash(w.pixels, w.means, m)) return null;
        return span;
    }
    // A cut, or a fade drawn over a single interval.
    const c = span.first - first;
    if (c < 0 or c > n - 1) return null;
    const ci: usize = @intCast(c);
    const v = w.deltas[ci];
    if (v < effMinDelta(0.010, 0.0, fps)) return null;
    if (ci > 0 and !inSpans(span.first - 1, others) and w.deltas[ci - 1] > v) return null;
    if (ci + 1 < w.deltas.len and !inSpans(span.first + 1, others) and w.deltas[ci + 1] > v) return null;
    if (cutIsFlash(w.pixels, w.n_frames, first, ci, v, others)) return null;
    return span;
}

fn verifyVisualCue(
    allocator: std.mem.Allocator,
    media_path: []const u8,
    lut: *const [256]f64,
    fps: f64,
    cue: stage_mod.Cue,
    spec: VisualCueSpec,
) !CueResult {
    const is_crossfade = spec.crossfade_dur > 1e-6;
    const own_span = spec.own.drawing.span(spec.own.state);
    // The transition as drawn (a fade the next state cuts short is only as long as it was drawn)
    // plus 0.35 s on each side: room for a 300 ms+ timing regression and for the crossfade
    // baselines.
    var win_mid = spec.expected_peak;
    var half_win: f64 = 0.35;
    if (is_crossfade) {
        if (own_span) |sp| {
            win_mid = @as(f64, @floatFromInt(sp.first + sp.last + 1)) * 0.5 / fps + spec.own.shift_sec;
            half_win += 0.5 * @as(f64, @floatFromInt(sp.last - sp.first + 1)) / fps;
        }
    }
    const win_len: f64 = half_win * 2.0 + (1.5 / fps);

    const frame_bytes: usize = THUMB_W * THUMB_H;
    // Refuse a window that can't fit the decode limit (the stage loader takes fades of any
    // length) instead of failing the whole run partway through.
    const max_frames = @ceil(win_len * fps) + 2.0;
    if (max_frames * @as(f64, @floatFromInt(frame_bytes)) > @as(f64, @floatFromInt(GRAY_DECODE_LIMIT))) {
        return visualFail(cue, spec, "transition_too_long_to_verify");
    }
    const win_start_frame: u64 = if (win_mid > half_win)
        @intCast(@max(0, frameIndex(@floor((win_mid - half_win) * fps))))
    else
        0;
    // This cue's transition is searched for only in its own window (absolute intervals)...
    const win_first: i64 = @intCast(win_start_frame);
    const win_last: i64 = win_first + frameIndex(@ceil(win_len * fps)) - 1;
    const own_bounds = FrameSpan{ .first = win_first, .last = win_last };
    // ...but the decode also takes in every neighbouring transition that reaches into it, whole
    // and with room for baselines, so whether it happened as drawn can be judged
    // (`neighbourHappened`). If that won't fit the decode limit, judge what the window shows.
    // `all_spans[0]` is this cue's own transition as drawn, the rest its neighbours'.
    const all_spans = try allocator.alloc(?FrameSpan, spec.neighbours.len + 1);
    defer allocator.free(all_spans);
    all_spans[0] = own_span;
    for (spec.neighbours, all_spans[1..]) |j, *sp| sp.* = spec.stage.span(j);
    var dec_first = win_first;
    var dec_last = win_last + 1;
    const pad: i64 = @intCast(CROSSFADE_FLANK_FRAMES + CROSSFADE_SPAN_MARGIN_FRAMES + 1);
    for (all_spans[1..]) |maybe| {
        const span = maybe orelse continue;
        if (span.last < win_first or span.first > win_last) continue;
        dec_first = @min(dec_first, @max(0, span.first - pad));
        dec_last = @max(dec_last, span.last + 1 + pad);
    }
    if (@as(f64, @floatFromInt(dec_last - dec_first + 3)) * @as(f64, @floatFromInt(frame_bytes)) > @as(f64, @floatFromInt(GRAY_DECODE_LIMIT))) {
        dec_first = win_first;
        dec_last = win_last + 1;
    }
    // Seek half a frame early so decimal rounding in `-ss` never skips `dec_first`.
    const dec_seek: f64 = if (dec_first > 0) (@as(f64, @floatFromInt(dec_first)) - 0.5) / fps else 0.0;
    const dec_len: f64 = (@as(f64, @floatFromInt(dec_last - dec_first)) + 1.5) / fps;

    const ss_str = try std.fmt.allocPrint(allocator, "{d:.6}", .{dec_seek});
    defer allocator.free(ss_str);
    const t_str = try std.fmt.allocPrint(allocator, "{d:.6}", .{dec_len});
    defer allocator.free(t_str);

    // Fast accurate input seek (-ss BEFORE -i decodes from preceding keyframe and trims accurately
    // to the seek point), so the first decoded frame is `dec_first`...
    const maybe_pixels = decodeGrayWindow(allocator, media_path, ss_str, t_str) catch |err| switch (err) {
        error.StreamTooLong => return visualFail(cue, spec, "transition_too_long_to_verify"),
        else => return err,
    };
    const pixels = LumaFrames{ .bytes = maybe_pixels orelse return visualFail(cue, spec, "ffmpeg_decode_failed"), .lut = lut };
    defer allocator.free(pixels.bytes);
    // ...unless the video stream itself starts later (a muxer offset such as `-itsoffset`): then
    // the first decoded frame is the one at the stream start. Labelling from there keeps a delayed
    // picture late instead of quietly realigning it to the window.
    const first_frame: u64 = if (spec.video_start_sec > dec_seek + 1e-6)
        @intCast(@max(0, frameIndex(@round(spec.video_start_sec * fps))))
    else
        @intCast(dec_first);
    const first_i: i64 = @intCast(first_frame);

    const n_frames = pixels.bytes.len / frame_bytes;
    if (n_frames < 3) return visualFail(cue, spec, "insufficient_frames_in_window");

    var deltas = try allocator.alloc(f64, n_frames - 1);
    defer allocator.free(deltas);
    for (deltas, 0..) |*d, k| d.* = pixelChange(pixels, k, k + 1);
    const means = try linearBlockMeans(allocator, pixels, n_frames);
    defer allocator.free(means);
    const block_deltas = try blockMeanDeltas(allocator, means, n_frames);
    defer allocator.free(block_deltas);
    // When each decoded frame is presented: sub-frame stream offsets live in the timestamps, not
    // the frame numbers.
    const times = try allocator.alloc(f64, n_frames);
    defer allocator.free(times);
    for (times, 0..) |*t, j| t.* = frameTimeSec(spec.pts, fps, first_i + @as(i64, @intCast(j)));
    const w = Window{ .deltas = deltas, .block_deltas = block_deltas, .pixels = pixels, .means = means, .first_frame = first_frame, .n_frames = n_frames };

    // Delta indices of this cue's own window inside the decode.
    const own_lo: usize = @intCast(std.math.clamp(own_bounds.first - first_i, 0, @as(i64, @intCast(deltas.len - 1))));
    const own_hi: usize = @intCast(std.math.clamp(own_bounds.last - first_i, @as(i64, @intCast(own_lo)), @as(i64, @intCast(deltas.len - 1))));

    // Robust baseline (median of per-pixel deltas across the cue's window) for the signal check.
    const sorted = try allocator.dupe(f64, deltas[own_lo .. own_hi + 1]);
    defer allocator.free(sorted);
    std.mem.sort(f64, sorted, {}, std.sort.asc(f64));
    const baseline = sorted[sorted.len / 2];

    // Other states' transitions that visibly happened where they were drawn are masked, so a
    // stronger neighbour can't stand in for this cue's own transition. Each is judged with every
    // other drawn span (this cue's included) set aside.
    const span_buf = try allocator.alloc(FrameSpan, all_spans.len);
    defer allocator.free(span_buf);
    const masked_buf = try allocator.alloc(FrameSpan, spec.neighbours.len);
    defer allocator.free(masked_buf);
    var n_masked: usize = 0;
    for (spec.neighbours, 1..) |j, self_idx| {
        var n_others: usize = 0;
        for (all_spans, 0..) |maybe, k| {
            const sp = maybe orelse continue;
            if (k == self_idx) continue;
            span_buf[n_others] = sp;
            n_others += 1;
        }
        if (neighbourHappened(spec.stage, j, w, spec.keyframe_times, span_buf[0..n_others])) |span| {
            masked_buf[n_masked] = span;
            n_masked += 1;
        }
    }
    const masked = masked_buf[0..n_masked];

    // The strongest change in the cue's window that isn't a masked transition.
    var best_idx: ?usize = null;
    var best_val: f64 = 0.0;
    for (deltas[own_lo .. own_hi + 1], own_lo..) |d, idx| {
        if (inSpans(first_i + @as(i64, @intCast(idx)), masked)) continue;
        if (best_idx == null or d > best_val) {
            best_val = d;
            best_idx = idx;
        }
    }

    // Measure transition timestamp:
    // - For hard cuts: exact frame boundary of max delta (a full-frame cut dominates any camera move).
    // - For crossfades of any length: the located transition's block-mean centroid against the
    //   drawn change's centroid (`measureDrawnFade`), so a one-frame fade, a long one and one the
    //   next state cuts short follow the same convention.
    // Either way the picture must stay changed afterwards (`NET_CHANGE_MIN_RATIO`).
    var expected_t = spec.expected_peak;
    var measured_t: f64 = undefined;
    var signal_peak = best_val;
    var spread_sec = spec.crossfade_dur;
    var hard_cut_instead = false;
    var flash = false;
    if (is_crossfade) {
        const m = measureDrawnFade(block_deltas, first_frame, times, spec.own, spec.keyframe_times, masked, own_bounds) orelse {
            var r = visualFail(cue, spec, "crossfade_not_found_near_cue");
            r.peak_signal = best_val;
            r.baseline_signal = baseline;
            return r;
        };
        measured_t = m.center_t_sec;
        expected_t = m.expectedNear(measured_t - spec.own.shift_sec) + spec.own.shift_sec;
        if (own_span) |sp| spread_sec = drawnFadeSec(spec.crossfade_dur, sp, fps);
        // The signal must come from the located transition itself, not from the strongest change
        // anywhere in the window.
        signal_peak = 0.0;
        for (deltas[m.lo .. m.hi + 1]) |d| signal_peak = @max(signal_peak, d);
        hard_cut_instead = m.looksLikeHardCut();
        flash = fadeIsFlash(pixels, means, m);
    } else if (best_idx) |idx| {
        measured_t = times[idx + 1];
        // Whether the picture stays changed is judged up to the next change the film shows as a
        // neighbour's; a neighbour that was planned but didn't happen doesn't cut it short.
        flash = cutIsFlash(pixels, n_frames, first_i, idx, best_val, masked);
    } else {
        var r = visualFail(cue, spec, "visual_delta_below_threshold");
        r.baseline_signal = baseline;
        return r;
    }

    const delta_ms = (measured_t - expected_t) * 1000.0;
    const excess = signal_peak - baseline;
    const lin_min = spec.min_delta * 0.35;
    const eff_min_delta = effMinDelta(spec.min_delta, spread_sec, fps);
    const signal_ok = (signal_peak >= eff_min_delta) and (excess >= eff_min_delta * 0.35 or signal_peak >= lin_min * 1.5);
    // A microsecond of slack: ffprobe prints timestamps to six decimals.
    const timing_ok = @abs(delta_ms) <= spec.tol_ms + 1e-3;

    return .{
        .id = cue.id,
        .kind = cue.kind,
        .expected_t_sec = cue.t_sec,
        .expected_peak_t_sec = expected_t,
        .measured_t_sec = measured_t,
        .delta_ms = delta_ms,
        .tol_ms = spec.tol_ms,
        .peak_signal = signal_peak,
        .baseline_signal = baseline,
        .passed = signal_ok and !flash and !hard_cut_instead and timing_ok,
        .reason = if (!signal_ok)
            "visual_delta_below_threshold"
        else if (flash)
            "flash_where_transition_expected"
        else if (hard_cut_instead)
            "hard_cut_where_crossfade_expected"
        else if (!timing_ok)
            "timing_out_of_tolerance"
        else
            "ok",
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
    const decode_start = @max(0.0, cue.t_sec - half_win);
    const win_len = (cue.t_sec + half_win) - decode_start;

    const ss_str = try std.fmt.allocPrint(allocator, "{d:.6}", .{decode_start});
    defer allocator.free(ss_str);
    const t_str = try std.fmt.allocPrint(allocator, "{d:.6}", .{win_len});
    defer allocator.free(t_str);

    // Samples are placed by their timestamps: `aresample=async=1:first_pts=0` pads with silence
    // wherever the audio starts after the window does (a stream muxed with an offset plays late),
    // so the first output sample is always `decode_start`, and `min_hard_comp=0.001` fills any
    // timestamp gap over a millisecond with silence (the default only fills gaps over 100 ms). A window at the very start skips `-ss`
    // altogether: Matroska seeks to the first video keyframe, which drops any audio before a
    // delayed picture. For files with neither, the output is byte-identical to a plain decode.
    const tail = [_][]const u8{ "-i", media_path, "-t", t_str, "-vn", "-af", "aresample=async=1:min_hard_comp=0.001:first_pts=0", "-ac", "1", "-ar", "16000", "-f", "f32le", "pipe:1" };
    const head_seek = [_][]const u8{ "ffmpeg", "-v", "error", "-ss", ss_str };
    const head_start = [_][]const u8{ "ffmpeg", "-v", "error" };
    var argv_buf: [head_seek.len + tail.len][]const u8 = undefined;
    const head: []const []const u8 = if (decode_start > 0.0) &head_seek else &head_start;
    @memcpy(argv_buf[0..head.len], head);
    @memcpy(argv_buf[head.len..][0..tail.len], &tail);
    const res = try std.process.run(allocator, safe_fs.defaultIo(), .{
        .argv = argv_buf[0 .. head.len + tail.len],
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

    const decoded = try allocator.alloc(f32, res.stdout.len / 4);
    defer allocator.free(decoded);
    for (decoded, 0..) |*v, j| {
        v.* = @bitCast(std.mem.readInt(u32, res.stdout[j * 4 ..][0..4], .little));
    }
    const window = try leadInWindow(allocator, decoded, sample_rate, decode_start, cue.t_sec - half_win);
    defer allocator.free(window.samples);

    const onset = (try pickAudioOnset(allocator, window.samples, sample_rate, window.start_sec, cue.t_sec, tol_ms / 1000.0)) orelse {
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

pub const LeadInWindow = struct {
    samples: []f32,
    start_sec: f64,
};

/// Copies `decoded` (which starts at `decode_start_sec`) into an analysis window that starts at
/// `want_start_sec`. When the cue sits too close to the start of the film for that (the decode
/// was clamped at 0.0 s) or the audio stream starts late, the missing lead-in is silence, which is
/// what plays before the audio does: a tick at 0.0 s would otherwise start inside the first RMS
/// window with nothing to rise from. A sound already playing at 0.0 s therefore starts there, which
/// is true of the film. Synthesizing anything else before the film (a reflection, say) would invent
/// an onset that never plays. Caller owns `samples`.
pub fn leadInWindow(allocator: std.mem.Allocator, decoded: []const f32, sample_rate: f64, decode_start_sec: f64, want_start_sec: f64) !LeadInWindow {
    const missing = decode_start_sec - want_start_sec;
    const pad: usize = if (missing > 0.0) @intFromFloat(@round(missing * sample_rate)) else 0;
    const samples = try allocator.alloc(f32, pad + decoded.len);
    @memset(samples[0..pad], 0.0);
    @memcpy(samples[pad..], decoded);
    return .{ .samples = samples, .start_sec = decode_start_sec - @as(f64, @floatFromInt(pad)) / sample_rate };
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

/// A full-band fallback onset must start a sustained rise: the mean RMS over the
/// `AUDIO_RISE_WINDOW_SEC` after it must be at least this many times the mean over the same span
/// before it. A sustained bass note's RMS ripples up and down within a period (36 ms for A0), so its
/// bumps average out, while a real hit lifts the level and keeps it there.
pub const AUDIO_FALLBACK_RISE_RATIO: f64 = 2.0;
pub const AUDIO_RISE_WINDOW_SEC: f64 = 0.040;

/// Finds the transient onset nearest `cue_t_sec` in mono `samples` that start at `win_start_sec`.
///
/// The signal is first high-passed (two cascaded 2nd-order Butterworth sections at
/// `AUDIO_ONSET_HIGHPASS_HZ`), then a 16 ms sliding RMS with a 2.5 ms hop gives a positive flux
/// curve. Among local flux peaks at least 50% of the window maximum and above a relative noise
/// floor, the one nearest the cue wins, so neighbouring beats don't steal it. When that leaves no
/// onset within `tol_sec` of the cue, the full-band signal is tried as well, because a beat with no
/// energy above the corner (a sub kick) is invisible to the high-pass, and a later treble hit
/// would otherwise stand in for it. A full-band onset is used only if it starts a sustained rise
/// (see `AUDIO_FALLBACK_RISE_RATIO`) and is nearer the cue than the high-passed one. Returns null when
/// there are too few samples for the analysis window.
pub fn pickAudioOnset(
    allocator: std.mem.Allocator,
    samples: []const f32,
    sample_rate: f64,
    win_start_sec: f64,
    cue_t_sec: f64,
    tol_sec: f64,
) !?AudioOnset {
    const win_samples: usize = @intFromFloat(@round(0.016 * sample_rate));
    const hop: usize = @max(1, @as(usize, @intFromFloat(@round(0.0025 * sample_rate))));
    if (win_samples == 0 or samples.len < win_samples + hop * 4) return null;

    const sig = try allocator.alloc(f64, samples.len);
    defer allocator.free(sig);
    for (sig, samples) |*d, v| d.* = v;
    highpassButterworth(sig, AUDIO_ONSET_HIGHPASS_HZ, sample_rate);
    highpassButterworth(sig, AUDIO_ONSET_HIGHPASS_HZ, sample_rate);

    const hp = try onsetFromSignal(allocator, sig, sample_rate, win_samples, hop, win_start_sec, cue_t_sec, 0.0);
    const hp_ok = hp.found and hp.flux >= hp.floor;
    if (hp_ok and @abs(hp.t_sec - cue_t_sec) <= tol_sec) return hp;

    for (sig, samples) |*d, v| d.* = v;
    var full = try onsetFromSignal(allocator, sig, sample_rate, win_samples, hop, win_start_sec, cue_t_sec, AUDIO_FALLBACK_RISE_RATIO);
    full.highpassed = false;
    const full_ok = full.found and full.flux >= full.floor;
    if (full_ok and (!hp_ok or @abs(full.t_sec - cue_t_sec) < @abs(hp.t_sec - cue_t_sec))) return full;
    return hp;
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
    /// When > 0, a peak must also start a sustained rise of this ratio (see
    /// `AUDIO_FALLBACK_RISE_RATIO`).
    min_rise_ratio: f64,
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
    const rise_hops: usize = @max(1, @as(usize, @intFromFloat(@round(AUDIO_RISE_WINDOW_SEC * sample_rate / @as(f64, @floatFromInt(hop))))));

    var out = AudioOnset{ .found = false, .median_rms = median_rms, .floor = floor };
    var chosen_dist: f64 = std.math.inf(f64);
    for (1..n_hops) |h| {
        const prev = flux[h - 1];
        const next = if (h + 1 < n_hops) flux[h + 1] else 0.0;
        if (flux[h] >= peak_thresh and flux[h] >= prev and flux[h] >= next) {
            if (min_rise_ratio > 0.0 and !sustainedRise(rms, h, rise_hops, min_rise_ratio, floor)) continue;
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

/// True when the mean of `rms` over the `span` hops from `h` is at least `ratio` times the mean
/// over the `span` hops before it and higher by at least `floor`.
fn sustainedRise(rms: []const f64, h: usize, span: usize, ratio: f64, floor: f64) bool {
    const b0 = h -| span;
    const a1 = @min(rms.len, h + span);
    if (b0 >= h or a1 <= h) return false;
    var before: f64 = 0.0;
    for (rms[b0..h]) |v| before += v;
    before /= @floatFromInt(h - b0);
    var after: f64 = 0.0;
    for (rms[h..a1]) |v| after += v;
    after /= @floatFromInt(a1 - h);
    return after >= ratio * before and after - before >= floor;
}

const FfprobeStreamJson = struct {
    codec_type: ?[]const u8 = null,
    codec_name: ?[]const u8 = null,
    width: ?u32 = null,
    height: ?u32 = null,
    avg_frame_rate: ?[]const u8 = null,
    r_frame_rate: ?[]const u8 = null,
    nb_frames: ?[]const u8 = null,
    color_transfer: ?[]const u8 = null,
    color_space: ?[]const u8 = null,
    start_time: ?[]const u8 = null,
};

const FfprobeFormatJson = struct {
    duration: ?[]const u8 = null,
    start_time: ?[]const u8 = null,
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
            "stream=codec_type,codec_name,width,height,avg_frame_rate,r_frame_rate,nb_frames,color_space,color_transfer,start_time:format=duration,start_time",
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

    // `-ss` seeks relative to the file's start time, so stream starts are kept relative to it.
    var file_start: f64 = 0.0;
    if (parsed.value.format) |fmt| {
        if (fmt.duration) |d| {
            info.duration_sec = std.fmt.parseFloat(f64, d) catch 0.0;
        }
        if (fmt.start_time) |st| file_start = parseFinite(st) orelse 0.0;
    }
    info.file_start_sec = file_start;

    var got_video = false;
    var got_audio = false;
    for (parsed.value.streams) |st| {
        const ct = st.codec_type orelse continue;
        if (std.mem.eql(u8, ct, "video") and !got_video) {
            got_video = true;
            info.width = st.width orelse 0;
            info.height = st.height orelse 0;
            if (st.start_time) |t| info.video_start_sec = (parseFinite(t) orelse file_start) - file_start;
            if (st.nb_frames) |nf| info.nb_frames = std.fmt.parseInt(u64, nf, 10) catch 0;
            // Prefer avg_frame_rate; fall back to r_frame_rate
            const avg_fps = if (st.avg_frame_rate) |af| parseFraction(af) else 0.0;
            const r_fps = if (st.r_frame_rate) |rf| parseFraction(rf) else 0.0;
            info.fps = if (avg_fps > 0.5) avg_fps else r_fps;
            if (st.color_transfer) |trc| {
                if (trc.len > 0 and !std.mem.eql(u8, trc, "unknown")) info.color_transfer = try allocator.dupe(u8, trc);
            }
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
            if (!got_audio) {
                got_audio = true;
                if (st.start_time) |t| info.audio_start_sec = (parseFinite(t) orelse file_start) - file_start;
            }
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

fn parseFinite(s: []const u8) ?f64 {
    const v = std.fmt.parseFloat(f64, s) catch return null;
    return if (std.math.isFinite(v)) v else null;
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
