const std = @import("std");
const otio = @import("otio.zig");
const verify = @import("verify_cues.zig");
const build_options = @import("build_options");
const paths = std.Io.Dir.path;
const kiln = @import("kiln");
const stage_mod = @import("../project/stage.zig");
const safe_fs = @import("../project/safe_fs.zig");
const timeline_mod = @import("../project/timeline.zig");
const gl_mod = @import("../renderer/gl.zig");
const pipe_mod = @import("../renderer/pipeline.zig");
const png_io = @import("../renderer/png_io.zig");
const video_source = @import("../renderer/video_source.zig");
const audio_mixer = @import("../audio/mixer.zig");
const audio_loud = @import("../audio/loudness.zig");
const audio_wav = @import("../audio/wav.zig");

pub const VideoCodec = enum {
    h264,
    hevc10,
    prores4444,
    png_seq,
};

pub const ReadbackPath = enum {
    still_png,
    png_seq,
    nv12_gpu,
    p010_gpu,
    rgba16_gpu,
    rgba16_cpu,
    rgba8_cpu,
};

pub const DEFAULT_X265_PARAMS: []const u8 =
    "log-level=error:colorprim=bt709:transfer=bt709:colormatrix=bt709:range=limited";

fn transferTag(transfer: stage_mod.HdrTransfer) []const u8 {
    return switch (transfer) {
        .sdr => "bt709",
        .pq => "smpte2084",
        .hlg => "arib-std-b67",
    };
}

// The shader already encoded BT.2020 RGB. Convert only the matrix and range.
// ProRes reads frame properties, so set them as well as the muxer tags.
fn hdrFilter(comptime transfer: stage_mod.HdrTransfer, pad: bool) []const u8 {
    const filter = comptime "scale=out_color_matrix=bt2020:out_range=tv,setparams=color_primaries=bt2020:color_trc=" ++
        transferTag(transfer) ++ ":colorspace=bt2020nc:range=tv";
    return if (pad) "pad=ceil(iw/2)*2:ceil(ih/2)*2," ++ filter else filter;
}

fn x265Params(transfer: stage_mod.HdrTransfer) []const u8 {
    return switch (transfer) {
        .sdr => DEFAULT_X265_PARAMS,
        .pq => "log-level=error:hdr-opt=1:repeat-headers=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:" ++
            "master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1)",
        .hlg => "log-level=error:colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc:repeat-headers=1",
    };
}

pub fn desiredReadbackFormat(codec: VideoCodec, width: u32, height: u32) kiln.headless.readback.PixelFormat {
    return switch (codec) {
        .h264 => if ((width & 3) == 0 and (height & 1) == 0) .nv12 else .rgba8,
        .hevc10 => if ((width & 1) == 0 and (height & 1) == 0) .p010 else .rgba16_from_half_float,
        .prores4444 => .rgba16_from_half_float,
        .png_seq => .rgba8,
    };
}

pub const FfmpegArgsConfig = struct {
    hdr_transfer: stage_mod.HdrTransfer = .sdr,
    readback_path: ReadbackPath,
    codec: VideoCodec,
    transparent: bool,
    size_str: []const u8,
    fps_str: []const u8,
    audio_master_wav: ?[]const u8 = null,
    out_path: []const u8,
    /// When true (odd-dimension `hevc10` fallback), pads output by 1px to even dimensions for `yuv420p10le`.
    pad_even: bool = false,
    /// Optional closed-GOP keyframe interval string (e.g. `"60"` for 1s segments at 60fps).
    closed_gop_str: ?[]const u8 = null,
    /// Optional `-x265-params` string for `hevc10` (defaults depend on the transfer).
    x265_params_str: ?[]const u8 = null,
    /// Optional `-video_track_timescale` string (e.g. `"60000"`) for exact concat timing.
    track_timescale_str: ?[]const u8 = null,
};

pub fn appendFfmpegArgs(allocator: std.mem.Allocator, argv: *std.ArrayList([]const u8), cfg: FfmpegArgsConfig) !void {
    if (cfg.codec == .png_seq) return error.FfmpegUnsupportedForPngSequence;

    try argv.appendSlice(allocator, &.{
        "ffmpeg",
        "-y",
        "-loglevel",
        "error",
        "-f",
        "rawvideo",
    });

    const hdr = cfg.hdr_transfer != .sdr;
    if (hdr) {
        try argv.appendSlice(allocator, &.{ "-pix_fmt", "rgb48le" });
    } else switch (cfg.readback_path) {
        .nv12_gpu => {
            try argv.appendSlice(allocator, &.{
                "-pix_fmt",         "nv12",
                "-color_range",     "tv",
                "-colorspace",      "bt709",
                "-color_primaries", "bt709",
                "-color_trc",       "bt709",
            });
        },
        .p010_gpu => {
            try argv.appendSlice(allocator, &.{
                "-pix_fmt",         "p010le",
                "-color_range",     "tv",
                "-colorspace",      "bt709",
                "-color_primaries", "bt709",
                "-color_trc",       "bt709",
            });
        },
        .rgba16_gpu, .rgba16_cpu => {
            try argv.appendSlice(allocator, &.{ "-pix_fmt", "rgba64le" });
        },
        .rgba8_cpu, .still_png, .png_seq => {
            try argv.appendSlice(allocator, &.{ "-pix_fmt", "rgba" });
        },
    }

    try argv.appendSlice(allocator, &.{
        "-s", cfg.size_str,
        "-r", cfg.fps_str,
        "-i", "pipe:0",
    });

    if (cfg.audio_master_wav) |aud_p| {
        try argv.appendSlice(allocator, &.{ "-i", aud_p });
    }

    // SDR uses explicit BT.709 color/VUI tags so UI brand colors never shift.
    // - nv12_gpu / p010_gpu: already top-down BT.709 studio-range from GPU shader -> zero vflip, zero swscale RGB->YUV!
    // - rgba16_gpu / rgba16_cpu: already top-down rgba64le from Kiln ReadbackRing -> zero vflip!
    // - rgba8_cpu fallback: bottom-up OpenGL RGBA8 -> vflip + BT.709 RGB->YUV.
    const vf_str: []const u8 = switch (cfg.hdr_transfer) {
        .pq => hdrFilter(.pq, cfg.pad_even),
        .hlg => hdrFilter(.hlg, cfg.pad_even),
        .sdr => switch (cfg.readback_path) {
            .nv12_gpu, .p010_gpu => "setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=tv",
            .rgba16_gpu, .rgba16_cpu => if (cfg.pad_even)
                "pad=ceil(iw/2)*2:ceil(ih/2)*2,scale=out_color_matrix=bt709:out_range=tv,setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=tv"
            else
                "scale=out_color_matrix=bt709:out_range=tv,setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=tv",
            .rgba8_cpu, .still_png, .png_seq => if (cfg.pad_even)
                "vflip,pad=ceil(iw/2)*2:ceil(ih/2)*2,scale=out_color_matrix=bt709:out_range=tv,setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=tv"
            else
                "vflip,scale=out_color_matrix=bt709:out_range=tv,setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=tv",
        },
    };

    try argv.appendSlice(allocator, &.{
        "-vf",              vf_str,
        "-colorspace",      if (hdr) "bt2020nc" else "bt709",
        "-color_primaries", if (hdr) "bt2020" else "bt709",
        "-color_trc",       transferTag(cfg.hdr_transfer),
        "-color_range",     "tv",
    });

    switch (cfg.codec) {
        .h264 => {
            try argv.appendSlice(allocator, &.{
                "-c:v",     "libx264",
                "-preset",  "medium",
                "-crf",     "16",
                "-pix_fmt", "yuv420p",
            });
            if (cfg.closed_gop_str) |gop| {
                try argv.appendSlice(allocator, &.{
                    "-g",            gop,
                    "-keyint_min",   gop,
                    "-sc_threshold", "0",
                    "-bf",           "0",
                    "-flags",        "+cgop",
                });
            }
            if (cfg.track_timescale_str) |ts| {
                try argv.appendSlice(allocator, &.{ "-video_track_timescale", ts });
            }
            try argv.appendSlice(allocator, &.{ "-movflags", "+faststart" });
        },
        .hevc10 => {
            try argv.appendSlice(allocator, &.{
                "-c:v",     "libx265",
                "-preset",  "medium",
                "-crf",     "16",
                "-pix_fmt", "yuv420p10le",
                "-tag:v",   "hvc1",
            });
            if (cfg.closed_gop_str) |gop| {
                try argv.appendSlice(allocator, &.{
                    "-g",            gop,
                    "-keyint_min",   gop,
                    "-sc_threshold", "0",
                    "-bf",           "0",
                });
            }
            try argv.appendSlice(allocator, &.{
                "-x265-params",
                cfg.x265_params_str orelse x265Params(cfg.hdr_transfer),
            });
            if (cfg.track_timescale_str) |ts| {
                try argv.appendSlice(allocator, &.{ "-video_track_timescale", ts });
            }
            try argv.appendSlice(allocator, &.{ "-movflags", "+faststart" });
        },
        .prores4444 => {
            try argv.appendSlice(allocator, &.{
                "-c:v",       "prores_ks",
                "-profile:v", "4",
                "-vendor",    "apl0",
                "-pix_fmt",   if (cfg.transparent) "yuva444p10le" else "yuv444p10le",
            });
            if (cfg.track_timescale_str) |ts| {
                try argv.appendSlice(allocator, &.{ "-video_track_timescale", ts });
            }
        },
        .png_seq => unreachable,
    }

    if (cfg.audio_master_wav != null) {
        try argv.appendSlice(allocator, &.{ "-map", "0:v:0", "-map", "1:a:0", "-ar", "48000" });
        switch (cfg.codec) {
            .h264, .hevc10 => try argv.appendSlice(allocator, &.{ "-c:a", "aac", "-b:a", "256k" }),
            .prores4444 => try argv.appendSlice(allocator, &.{ "-c:a", "pcm_s24le" }),
            .png_seq => unreachable,
        }
    } else {
        try argv.append(allocator, "-an");
    }

    try argv.append(allocator, cfg.out_path);
}

pub const FrameRange = struct {
    /// Inclusive first timeline frame index to render (becomes output frame 0).
    start: u64 = 0,
    /// Exclusive end timeline frame index (`null` means `stage.totalFrames()`).
    end: ?u64 = null,
};

pub const ResolvedFrameRange = struct {
    start: u64,
    end: u64,

    pub fn count(self: ResolvedFrameRange) u64 {
        return self.end - self.start;
    }
};

/// Parses `--frames` range specs: `a..b` (half-open `[a, b)`), `a..=b` (inclusive `[a, b]`),
/// `a..` (`[a, total)`), `..b` (`[0, b)`), or `..=b` (`[0, b]`).
pub fn parseFrameRange(spec: []const u8) !FrameRange {
    const sep = std.mem.find(u8, spec, "..") orelse return error.InvalidFrameRange;
    const lhs = spec[0..sep];
    const rhs_raw = spec[sep + 2 ..];
    const inclusive = std.mem.startsWith(u8, rhs_raw, "=");
    const rhs = if (inclusive) rhs_raw[1..] else rhs_raw;

    if (lhs.len == 0 and rhs.len == 0) return error.InvalidFrameRange;
    if (inclusive and rhs.len == 0) return error.InvalidFrameRange;

    const start: u64 = if (lhs.len > 0)
        stage_mod.parseStrictUnsigned(u64, lhs) orelse return error.InvalidFrameRange
    else
        0;
    const end: ?u64 = if (rhs.len > 0) blk: {
        const parsed = stage_mod.parseStrictUnsigned(u64, rhs) orelse return error.InvalidFrameRange;
        if (inclusive) {
            break :blk std.math.add(u64, parsed, 1) catch return error.InvalidFrameRange;
        }
        break :blk parsed;
    } else null;

    if (end) |e| {
        if (start >= e) return error.InvalidFrameRange;
    }
    return .{ .start = start, .end = end };
}

pub fn resolveFrameRange(range: ?FrameRange, total_frames: u64) !ResolvedFrameRange {
    const r = range orelse return .{ .start = 0, .end = total_frames };
    const end = r.end orelse total_frames;
    if (r.start >= end or end > total_frames) return error.InvalidFrameRange;
    return .{ .start = r.start, .end = end };
}

pub const RenderOptions = struct {
    project_dir: []const u8,
    out_path: []const u8,
    width: ?u32 = null,
    height: ?u32 = null,
    mode: pipe_mod.RenderMode = .film,
    dof_taps: u32 = 256,
    still_sec: ?f64 = null,
    still_frame: ?u64 = null,
    /// Optional sub-range of timeline frames to render (`frame_range.start` becomes output frame 0).
    frame_range: ?FrameRange = null,
    codec: VideoCodec = .h264,
    hdr_transfer_override: ?stage_mod.HdrTransfer = null,
    otio_path: ?[]const u8 = null,
    otio_use_file_urls: bool = false,
    transparent: bool = false,
    write_stems: bool = false,
    /// Enable Held-Time 4K optimization (skip Passes 1–3 when optical inputs are identical,
    /// and reuse readback frame bytes when `grain_amount == 0` and Pass 4 is also identical).
    held_time_opt: bool = true,
    /// Enable 1-second closed-GOP content-addressed segment cache for video exports.
    use_cache: bool = false,
    /// Optional segment cache directory (default: `<project_dir>/out/.seg-cache`).
    cache_dir: ?[]const u8 = null,
    /// Stage file to render instead of `<project_dir>/stage.json`. The studio passes a snapshot
    /// here so an export keeps rendering the project as it was when Export was pressed.
    stage_path: ?[]const u8 = null,
    /// null follows the CLI default (explicit cues or audio).
    verify_cues: ?bool = null,
    verify_report_path: ?[]const u8 = null,
    /// Keep the film at `out_path` even when it misses a cue. The render still returns
    /// `error.CueVerificationFailed`; by default the previous file is left in place instead.
    publish_on_verify_fail: bool = false,
    /// Receives the same JSON saved to disk, even on error.CueVerificationFailed.
    verification_writer: ?*std.Io.Writer = null,
    manifest_path: ?[]const u8 = null,
    audio_out_dir: ?[]const u8 = null,
    hash_output: bool = false,
    /// Optional progress callback, called from the render loop.
    progress: ?ProgressSink = null,

    fn transfer(self: RenderOptions, s: *const stage_mod.Stage) stage_mod.HdrTransfer {
        return self.hdr_transfer_override orelse if (self.still_frame != null or self.still_sec != null) .sdr else s.film.effectiveHdrTransfer();
    }
};

pub fn validateHdr(s: *const stage_mod.Stage, transfer: stage_mod.HdrTransfer, codec: VideoCodec, transparent: bool) !void {
    if (transfer == .sdr) return;
    if (transparent or std.mem.eql(u8, s.stage.background_mode, "transparent")) return error.HdrTransparentUnsupported;
    switch (codec) {
        .png_seq => return error.HdrRequiresVideoCodec,
        .h264 => return error.HdrRequires10BitCodec,
        .hevc10, .prores4444 => {},
    }
}

pub const ProgressStage = enum {
    /// Bouncing the soundtrack before the first frame.
    audio,
    /// Rendering frame `frame` of `total`.
    frames,
    /// All frames sent; waiting for ffmpeg to finish the file.
    encode,
    /// Checking the finished file against the project's cues.
    verify,
    done,
};

pub const ProgressSink = struct {
    ctx: ?*anyopaque = null,
    report: *const fn (ctx: ?*anyopaque, stage: ProgressStage, frame: u64, total: u64) void,

    pub fn emit(self: ProgressSink, stage: ProgressStage, frame: u64, total: u64) void {
        self.report(self.ctx, stage, frame, total);
    }
};

pub const RenderSummary = struct {
    width: u32,
    height: u32,
    frames_rendered: u64,
    elapsed_ms: f64,
    readback_path: ReadbackPath = .still_png,
    hdr_transfer: stage_mod.HdrTransfer = .sdr,
    held_passes_skipped: u64 = 0,
    held_full_reused: u64 = 0,
    segments_rendered: u64 = 0,
    segments_cached: u64 = 0,
    audio_master_sha256: ?[64]u8 = null,
    output_sha256: ?[64]u8 = null,
    verified: bool = false,
    gpu_renderer_buf: [160]u8 = @splat(0),
    gpu_renderer_len: usize = 0,

    pub fn gpuRenderer(self: *const RenderSummary) []const u8 {
        return self.gpu_renderer_buf[0..self.gpu_renderer_len];
    }

    fn init(
        width: u32,
        height: u32,
        frames: u64,
        elapsed_ms: f64,
        readback_path: ReadbackPath,
        gpu_name: []const u8,
    ) RenderSummary {
        var s = RenderSummary{
            .width = width,
            .height = height,
            .frames_rendered = frames,
            .elapsed_ms = elapsed_ms,
            .readback_path = readback_path,
        };
        const n = @min(gpu_name.len, s.gpu_renderer_buf.len);
        @memcpy(s.gpu_renderer_buf[0..n], gpu_name[0..n]);
        s.gpu_renderer_len = n;
        return s;
    }
};

const RingSetup = struct {
    ring: kiln.headless.readback.ReadbackRing,
    readback_path: ReadbackPath,
};

// HDR reads the RGBA16F target on the CPU and packs RGB48 directly,
// bypassing every BT.709 conversion and staging buffer.
const VideoReadback = union(enum) {
    sdr: RingSetup,
    hdr: []u16,

    fn path(self: *const VideoReadback) ReadbackPath {
        return switch (self.*) {
            .sdr => |*setup| setup.readback_path,
            .hdr => .rgba16_cpu,
        };
    }

    fn deinit(self: *VideoReadback, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .sdr => |*setup| setup.ring.deinit(),
            .hdr => |rgb| allocator.free(rgb),
        }
    }
};

fn initVideoReadbackRing(
    allocator: std.mem.Allocator,
    codec: VideoCodec,
    width: u32,
    height: u32,
) !RingSetup {
    const desired_fmt = desiredReadbackFormat(codec, width, height);
    switch (desired_fmt) {
        .nv12 => {
            if (kiln.headless.readback.ReadbackRing.init(allocator, @intCast(width), @intCast(height), .nv12)) |ring_val| {
                var ring = ring_val;
                ring.setFlipY(true);
                if (ring.enableGpuQuantPack()) {
                    return .{ .ring = ring, .readback_path = .nv12_gpu };
                }
                ring.deinit();
            } else |_| {}
            var fallback = try kiln.headless.readback.ReadbackRing.init(allocator, @intCast(width), @intCast(height), .rgba8);
            fallback.setFlipY(false);
            return .{ .ring = fallback, .readback_path = .rgba8_cpu };
        },
        .p010 => {
            if (kiln.headless.readback.ReadbackRing.init(allocator, @intCast(width), @intCast(height), .p010)) |ring_val| {
                var ring = ring_val;
                ring.setFlipY(true);
                if (ring.enableGpuQuantPack()) {
                    return .{ .ring = ring, .readback_path = .p010_gpu };
                }
                ring.deinit();
            } else |_| {}
            // Graceful fallback to 16-bit RGBA64LE when GPU p010 pack init/self-test fails.
            var fallback = try kiln.headless.readback.ReadbackRing.init(allocator, @intCast(width), @intCast(height), .rgba16_from_half_float);
            fallback.setFlipY(true);
            const path: ReadbackPath = if (fallback.enableGpuQuantPack()) .rgba16_gpu else .rgba16_cpu;
            return .{ .ring = fallback, .readback_path = path };
        },
        .rgba16_from_half_float => {
            var ring = try kiln.headless.readback.ReadbackRing.init(allocator, @intCast(width), @intCast(height), .rgba16_from_half_float);
            ring.setFlipY(true);
            const path: ReadbackPath = if (ring.enableGpuQuantPack()) .rgba16_gpu else .rgba16_cpu;
            return .{ .ring = ring, .readback_path = path };
        },
        .rgba8 => {
            var ring = try kiln.headless.readback.ReadbackRing.init(allocator, @intCast(width), @intCast(height), .rgba8);
            ring.setFlipY(false);
            return .{ .ring = ring, .readback_path = if (codec == .png_seq) .png_seq else .rgba8_cpu };
        },
    }
}

fn videoFrameKeysForEval(
    media: *const video_source.SceneMediaSet,
    eval: *const timeline_mod.EvaluatedFrame,
) pipe_mod.VideoFrameKeys {
    if (media.legacy) |*leg| {
        return .{
            .curr_frame = leg.states.videoFrameForState(eval.curr_state_idx),
            .next_frame = if (eval.transition_mix > 0.001) leg.states.videoFrameForState(eval.next_state_idx) else null,
        };
    }
    return .{};
}

const ObjectFileHashes = struct {
    states: [][32]u8,
    mask: ?[32]u8 = null,
};

const SceneFileHashes = struct {
    legacy_states: [][32]u8 = &.{},
    legacy_mask: ?[32]u8 = null,
    objects: []ObjectFileHashes = &.{},
    lut: ?[32]u8 = null,

    fn compute(allocator: std.mem.Allocator, io: std.Io, project_dir: []const u8, s: *const stage_mod.Stage) !SceneFileHashes {
        var lut_h: ?[32]u8 = null;
        if (s.film.lut_path) |rel| {
            const full = try std.Io.Dir.path.join(allocator, &.{ project_dir, rel });
            defer allocator.free(full);
            lut_h = try hashFileSha256(io, full);
        }
        if (s.objects) |objs| {
            var arr = try allocator.alloc(ObjectFileHashes, objs.len);
            var built: usize = 0;
            errdefer {
                for (arr[0..built]) |oh| allocator.free(oh.states);
                allocator.free(arr);
            }
            for (objs, 0..) |*obj, oi| {
                const st_hashes = try allocator.alloc([32]u8, obj.states.len);
                errdefer allocator.free(st_hashes);
                for (obj.states, 0..) |st, si| {
                    const full = try std.Io.Dir.path.join(allocator, &.{ project_dir, st.source });
                    defer allocator.free(full);
                    st_hashes[si] = try hashFileSha256(io, full);
                }
                var mask_h: ?[32]u8 = null;
                if (obj.effectiveMask(s.surface)) |mrel| {
                    const full_m = try std.Io.Dir.path.join(allocator, &.{ project_dir, mrel });
                    defer allocator.free(full_m);
                    mask_h = try hashFileSha256(io, full_m);
                }
                arr[oi] = .{ .states = st_hashes, .mask = mask_h };
                built += 1;
            }
            return .{ .objects = arr, .lut = lut_h };
        }

        const st_hashes = try allocator.alloc([32]u8, s.states.len);
        errdefer allocator.free(st_hashes);
        for (s.states, 0..) |st, idx| {
            const full = try std.Io.Dir.path.join(allocator, &.{ project_dir, st.source });
            defer allocator.free(full);
            st_hashes[idx] = try hashFileSha256(io, full);
        }
        var mask_h: ?[32]u8 = null;
        if (s.surface.mask) |mrel| {
            const full_m = try std.Io.Dir.path.join(allocator, &.{ project_dir, mrel });
            defer allocator.free(full_m);
            mask_h = try hashFileSha256(io, full_m);
        }
        return .{ .legacy_states = st_hashes, .legacy_mask = mask_h, .lut = lut_h };
    }

    fn eql(self: *const SceneFileHashes, other: *const SceneFileHashes) bool {
        if (!std.meta.eql(self.lut, other.lut)) return false;
        if (self.legacy_states.len != other.legacy_states.len) return false;
        for (self.legacy_states, other.legacy_states) |a, b| {
            if (!std.mem.eql(u8, &a, &b)) return false;
        }
        if ((self.legacy_mask == null) != (other.legacy_mask == null)) return false;
        if (self.legacy_mask) |a| {
            if (!std.mem.eql(u8, &a, &other.legacy_mask.?)) return false;
        }
        if (self.objects.len != other.objects.len) return false;
        for (self.objects, other.objects) |oa, ob| {
            if (oa.states.len != ob.states.len) return false;
            for (oa.states, ob.states) |a, b| {
                if (!std.mem.eql(u8, &a, &b)) return false;
            }
            if ((oa.mask == null) != (ob.mask == null)) return false;
            if (oa.mask) |a| {
                if (!std.mem.eql(u8, &a, &ob.mask.?)) return false;
            }
        }
        return true;
    }

    fn deinit(self: *SceneFileHashes, allocator: std.mem.Allocator) void {
        if (self.legacy_states.len > 0) allocator.free(self.legacy_states);
        for (self.objects) |oh| allocator.free(oh.states);
        if (self.objects.len > 0) allocator.free(self.objects);
        self.* = .{};
    }
};

/// Lexically resolves relative target paths against the current working directory so
/// `safe_fs` project-prefix symlink checks work consistently even when `project_dir == "."`
/// and `target_path == "out/..."`.
fn resolveTargetForSymlinkCheck(allocator: std.mem.Allocator, io: std.Io, target_path: []const u8) ![]u8 {
    if (std.Io.Dir.path.isAbsolute(target_path)) {
        return allocator.dupe(u8, target_path);
    }
    const cwd_real = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator);
    defer allocator.free(cwd_real);
    return std.Io.Dir.path.resolve(allocator, &.{ cwd_real, target_path });
}

fn ensureSafeProjectOutputPath(allocator: std.mem.Allocator, io: std.Io, project_dir: []const u8, target_path: []const u8) !void {
    const resolved = try resolveTargetForSymlinkCheck(allocator, io, target_path);
    defer allocator.free(resolved);
    try safe_fs.ensureParentUnderProjectNoSymlink(allocator, project_dir, resolved);
}

fn ensureSafeProjectDir(allocator: std.mem.Allocator, io: std.Io, project_dir: []const u8, dir_path: []const u8) !void {
    const resolved = try resolveTargetForSymlinkCheck(allocator, io, dir_path);
    defer allocator.free(resolved);
    try safe_fs.ensureParentUnderProjectNoSymlink(allocator, project_dir, resolved);
    try safe_fs.assertNoSymlinkUnderProject(allocator, project_dir, resolved);
    try safe_fs.ensureDirPath(resolved);
}

pub fn run(allocator: std.mem.Allocator, opts: RenderOptions) !RenderSummary {
    const default_stage_path = try std.Io.Dir.path.join(allocator, &.{ opts.project_dir, "stage.json" });
    defer allocator.free(default_stage_path);
    const stage_path = opts.stage_path orelse default_stage_path;

    var loaded = try stage_mod.loadFromFile(allocator, stage_path);
    defer loaded.deinit();
    return renderFrozen(allocator, loaded.stage(), opts, null);
}

/// Batch and MCP callers can keep a single immutable stage alive across exports.
pub fn renderVideo(allocator: std.mem.Allocator, s: *const stage_mod.Stage, opts: RenderOptions) !RenderSummary {
    if (opts.still_sec != null or opts.still_frame != null or opts.codec == .png_seq) return error.ExpectedVideo;
    return renderFrozen(allocator, s, opts, null);
}

pub fn renderStill(allocator: std.mem.Allocator, s: *const stage_mod.Stage, opts: RenderOptions) !RenderSummary {
    if (opts.still_sec == null and opts.still_frame == null) return error.ExpectedStill;
    return renderFrozen(allocator, s, opts, null);
}

fn encode(allocator: std.mem.Allocator, s: *const stage_mod.Stage, opts: RenderOptions, previous_audio_dir: ?[]const u8) !RenderSummary {
    const io = safe_fs.defaultIo();
    const width = opts.width orelse s.meta.resolution[0];
    const height = opts.height orelse s.meta.resolution[1];
    if (width < 64 or height < 64 or width > 7680 or height > 4320) {
        return error.InvalidOutputResolution;
    }
    const is_still = opts.still_sec != null or opts.still_frame != null;
    if (is_still and opts.frame_range != null) {
        return error.InvalidFrameRange;
    }
    if (!is_still and opts.frame_range != null and opts.use_cache) {
        return error.FrameRangeIncompatibleWithCache;
    }
    const total_frames = s.totalFrames();
    const resolved_range = if (is_still)
        ResolvedFrameRange{ .start = 0, .end = total_frames }
    else
        try resolveFrameRange(opts.frame_range, total_frames);
    if (!is_still and opts.codec == .h264 and ((width & 1) != 0 or (height & 1) != 0)) {
        std.log.err("H.264 yuv420p requires even output dimensions (got {d}x{d}).", .{ width, height });
        return error.OddVideoDimensions;
    }
    const pad_even = !is_still and opts.codec == .hevc10 and ((width & 1) != 0 or (height & 1) != 0);

    try ensureSafeProjectOutputPath(allocator, io, opts.project_dir, opts.out_path);
    if (!is_still and opts.codec == .png_seq) {
        try ensureSafeProjectDir(allocator, io, opts.project_dir, opts.out_path);
    }

    // Use Kiln's cross-platform headless EGL/CGL host (16x16 dummy surface; Dolly owns 4K FBOs)
    gl_mod.preferSyncSoftwareJit();
    var egl = try kiln.headless.egl.EglHeadless.init(.{ .width = 16, .height = 16, .format = .rgba8 });
    defer egl.deinit();

    const caps = gl_mod.GlCaps.queryLive();
    var prog_cache = kiln.gfx.shaders.ProgramCache.init(allocator, kiln.gfx.gl.GlCaps.probe());
    defer prog_cache.deinit(true);

    const high_precision_output = !is_still and (opts.codec == .prores4444 or opts.codec == .hevc10);
    var pipeline = try pipe_mod.Pipeline.initWithCacheAndPrecision(caps, &prog_cache, width, height, high_precision_output);
    defer pipeline.deinit();

    // When segment caching is active, hash all scene media & mask files immediately around
    // `SceneMediaSet.init` so the cache keys are guaranteed to match the exact decoded texture snapshot.
    const want_cache_hashes = !is_still and opts.use_cache and opts.codec != .png_seq;
    var scene_file_hashes: ?SceneFileHashes = null;
    defer if (scene_file_hashes) |*h| h.deinit(allocator);
    if (want_cache_hashes) {
        scene_file_hashes = try SceneFileHashes.compute(allocator, io, opts.project_dir, s);
    }

    var media = try video_source.SceneMediaSet.init(allocator, opts.project_dir, s, caps, !is_still);
    defer media.deinit(true);

    if (scene_file_hashes) |*hashes| {
        var after = try SceneFileHashes.compute(allocator, io, opts.project_dir, s);
        defer after.deinit(allocator);
        if (!hashes.eql(&after)) {
            return error.MediaModifiedDuringExport;
        }
    }

    const plane_aspect = media.planeAspect();

    var timer = safe_fs.Timer.start();

    // Still PNG export path via PBO ReadbackRing + Kiln parallel pure-Zig PNG encoder (`encodePngBottomUp`)
    // written atomically and symlink-safely via `png_io.savePng`.
    if (is_still) {
        const frame_idx: u64 = if (opts.still_frame) |f|
            f
        else
            @intFromFloat(@round(@max(0.0, opts.still_sec.?) * @as(f64, @floatFromInt(s.meta.fps))));
        const time_sec: f64 = opts.still_sec orelse timeline_mod.timeSecForFrame(frame_idx, s.meta.fps);

        const eval = timeline_mod.evaluateWithAspects(s, time_sec, frame_idx, plane_aspect, media.object_aspects);
        try media.updateForEval(s, &eval);
        const out = pipeline.renderScene(
            s,
            &eval,
            &media,
            opts.mode,
            .{ .dof_taps = opts.dof_taps },
            opts.transparent,
        );

        if (out.fbo == 0) return error.RenderShaderFailed;
        var still_ring = try kiln.headless.readback.ReadbackRing.init(allocator, @intCast(width), @intCast(height), .rgba8);
        defer still_ring.deinit();
        still_ring.setFlipY(false);
        _ = try still_ring.pushAndPop(out.fbo);
        const raw_bottom_up = (try still_ring.flushLast()) orelse return error.PboReadbackEmpty;
        try png_io.savePng(allocator, opts.out_path, width, height, raw_bottom_up, true);

        return RenderSummary.init(
            width,
            height,
            1,
            timer.readMs(),
            .still_png,
            caps.renderer,
        );
    }

    const start_frame = resolved_range.start;
    const end_frame = resolved_range.end;
    const frame_count = resolved_range.count();
    const is_subrange = start_frame > 0 or end_frame < total_frames;

    // Deterministic audio bounce (48 kHz f32) shared across single-pass, cached-segment, and png-seq exports.
    // For sub-range video renders, bounce the full timeline from t=0 (preserving reverb tails, camera-ride
    // follower state, and master loudness) and mux the exact sample slice matching [start_frame, end_frame).
    var master_hash: ?[64]u8 = null;
    var audio_master_wav: ?[]u8 = null;
    defer if (audio_master_wav) |p| allocator.free(p);
    var temp_audio_slice_wav: ?[]u8 = null;
    defer if (temp_audio_slice_wav) |p| {
        std.Io.Dir.cwd().deleteFile(io, p) catch {};
        allocator.free(p);
    };
    if (s.audio != null) {
        if (opts.progress) |p| p.emit(.audio, 0, frame_count);
        const out_dir = std.Io.Dir.path.dirname(opts.out_path) orelse ".";
        const audio_out_dir = if (opts.audio_out_dir) |dir| try allocator.dupe(u8, dir) else try paths.join(allocator, &.{ out_dir, "audio" });
        defer allocator.free(audio_out_dir);
        const prev_rep = try std.Io.Dir.path.join(allocator, &.{ previous_audio_dir orelse audio_out_dir, "report.json" });
        defer allocator.free(prev_rep);

        var bounced = try audio_mixer.bounce(allocator, s, opts.project_dir, plane_aspect, prev_rep);
        defer bounced.deinit(allocator);

        master_hash = bounced.report.master_sha256;
        audio_master_wav = try audio_mixer.writeBounceOutputs(allocator, &bounced, audio_out_dir, null, opts.write_stems);
        if (is_subrange and opts.codec != .png_seq) {
            const s0: usize = @min(
                bounced.master.frames,
                @as(usize, @intFromFloat(@round(timeline_mod.timeSecForFrame(start_frame, s.meta.fps) * audio_wav.SAMPLE_RATE_F64))),
            );
            const s1: usize = @min(
                bounced.master.frames,
                @max(s0, @as(usize, @intFromFloat(@round(timeline_mod.timeSecForFrame(end_frame, s.meta.fps) * audio_wav.SAMPLE_RATE_F64)))),
            );
            const slice_frames = s1 - s0;
            var slice_buf = try audio_wav.StereoBuffer.initZero(allocator, slice_frames);
            defer slice_buf.deinit(allocator);
            if (slice_frames > 0) {
                @memcpy(slice_buf.samples, bounced.master.samples[s0 * 2 .. s1 * 2]);
            }
            const slice_name = try std.fmt.allocPrint(allocator, ".range-audio-{s}.wav", .{safe_fs.randomHex16()});
            defer allocator.free(slice_name);
            const slice_path = try std.Io.Dir.path.join(allocator, &.{ audio_out_dir, slice_name });
            errdefer allocator.free(slice_path);
            try audio_wav.writeWavF32(allocator, slice_path, &slice_buf);
            temp_audio_slice_wav = slice_path;
        }
    }

    // PNG sequence export using Kiln's stateful `PngStreamEncoder` (16-row damage band reuse).
    if (opts.codec == .png_seq) {
        var held_passes_skipped: u64 = 0;
        var held_full_reused: u64 = 0;
        try renderPngSequence(
            allocator,
            s,
            &pipeline,
            &media,
            opts,
            width,
            height,
            start_frame,
            end_frame,
            plane_aspect,
            &held_passes_skipped,
            &held_full_reused,
        );
        var summary = RenderSummary.init(
            width,
            height,
            frame_count,
            timer.readMs(),
            .png_seq,
            caps.renderer,
        );
        summary.held_passes_skipped = held_passes_skipped;
        summary.held_full_reused = held_full_reused;
        return summary;
    }

    // SDR video export via Kiln async double-PBO ReadbackRing -> native ffmpeg.
    // - H.264:      GPU-native BT.709 NV12 (1.5 B/px, -81% BW) with RGBA8 fallback.
    // - HEVC10:     GPU-native BT.709 P010 (3 B/px, -62.5% BW) with RGBA16 (`rgba64le`) fallback.
    // - ProRes4444: GPU 16-bit RGBA16 quant pack from RGBA16F (`rgba64le`) with CPU half-float fallback.
    const transfer = opts.transfer(s);
    var readback: VideoReadback = if (transfer == .sdr)
        .{ .sdr = try initVideoReadbackRing(allocator, opts.codec, width, height) }
    else
        .{ .hdr = try allocator.alloc(u16, @as(usize, width) * height * 3) };
    defer readback.deinit(allocator);

    const size_str = try std.fmt.allocPrint(allocator, "{d}x{d}", .{ width, height });
    defer allocator.free(size_str);
    const fps_str = try std.fmt.allocPrint(allocator, "{d}", .{s.meta.fps});
    defer allocator.free(fps_str);

    var held_passes_skipped: u64 = 0;
    var held_full_reused: u64 = 0;
    var segments_rendered: u64 = 0;
    var segments_cached: u64 = 0;

    if (opts.use_cache) {
        try runCachedSegments(
            allocator,
            io,
            s,
            caps,
            &pipeline,
            &media,
            &scene_file_hashes.?,
            &readback,
            opts,
            width,
            height,
            pad_even,
            total_frames,
            plane_aspect,
            size_str,
            fps_str,
            audio_master_wav,
            &held_passes_skipped,
            &held_full_reused,
            &segments_rendered,
            &segments_cached,
        );
    } else {
        const mux_audio_wav: ?[]const u8 = temp_audio_slice_wav orelse audio_master_wav;
        try renderSingleVideoStream(
            allocator,
            io,
            s,
            &pipeline,
            &media,
            &readback,
            opts,
            pad_even,
            start_frame,
            end_frame,
            frame_count,
            plane_aspect,
            size_str,
            fps_str,
            mux_audio_wav,
            opts.out_path,
            null,
            null,
            null,
            &held_passes_skipped,
            &held_full_reused,
            true,
        );
    }

    var summary = RenderSummary.init(
        width,
        height,
        frame_count,
        timer.readMs(),
        readback.path(),
        caps.renderer,
    );
    summary.hdr_transfer = transfer;
    summary.held_passes_skipped = held_passes_skipped;
    summary.held_full_reused = held_full_reused;
    summary.audio_master_sha256 = master_hash;
    summary.segments_rendered = segments_rendered;
    summary.segments_cached = segments_cached;
    return summary;
}

fn renderSingleVideoStream(
    allocator: std.mem.Allocator,
    io: std.Io,
    s: *const stage_mod.Stage,
    pipeline: *pipe_mod.Pipeline,
    media: *video_source.SceneMediaSet,
    readback: *VideoReadback,
    opts: RenderOptions,
    pad_even: bool,
    start_frame: u64,
    end_frame: u64,
    total_frames: u64,
    plane_aspect: f32,
    size_str: []const u8,
    fps_str: []const u8,
    audio_master_wav: ?[]const u8,
    out_path: []const u8,
    closed_gop_str: ?[]const u8,
    x265_params_str: ?[]const u8,
    track_timescale_str: ?[]const u8,
    held_passes_skipped: *u64,
    held_full_reused: *u64,
    emit_encode_stage: bool,
) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try appendFfmpegArgs(allocator, &argv, .{
        .readback_path = readback.path(),
        .hdr_transfer = opts.transfer(s),
        .codec = opts.codec,
        .transparent = opts.transparent,
        .size_str = size_str,
        .fps_str = fps_str,
        .audio_master_wav = audio_master_wav,
        .out_path = out_path,
        .pad_even = pad_even,
        .closed_gop_str = closed_gop_str,
        .x265_params_str = x265_params_str,
        .track_timescale_str = track_timescale_str,
    });

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .inherit,
    });
    var reaped = false;
    errdefer if (!reaped) {
        if (child.stdin) |in| {
            in.close(io);
            child.stdin = null;
        }
        child.kill(io);
    };

    const stdin_file = child.stdin.?;
    try renderFrameRangeToPipe(
        io,
        s,
        pipeline,
        media,
        readback,
        opts.transfer(s),
        opts.mode,
        opts.dof_taps,
        opts.transparent,
        opts.held_time_opt,
        plane_aspect,
        start_frame,
        end_frame,
        total_frames,
        opts.progress,
        stdin_file,
        held_passes_skipped,
        held_full_reused,
    );

    stdin_file.close(io);
    child.stdin = null;
    if (emit_encode_stage) {
        if (opts.progress) |p| p.emit(.encode, total_frames, total_frames);
    }

    const term = try child.wait(io);
    reaped = true;
    switch (term) {
        .exited => |code| {
            if (code != 0) return error.FfmpegFailed;
        },
        else => return error.FfmpegTerminated,
    }
}

fn renderFrameRangeToPipe(
    io: std.Io,
    s: *const stage_mod.Stage,
    pipeline: *pipe_mod.Pipeline,
    media: *video_source.SceneMediaSet,
    readback: *VideoReadback,
    transfer: stage_mod.HdrTransfer,
    mode: pipe_mod.RenderMode,
    dof_taps: u32,
    transparent: bool,
    held_time_opt: bool,
    plane_aspect: f32,
    start_frame: u64,
    end_frame: u64,
    total_frames: u64,
    progress: ?ProgressSink,
    stdin_file: std.Io.File,
    held_passes_skipped: *u64,
    held_full_reused: *u64,
) !void {
    var last_pass4_hash: ?[32]u8 = null;
    var held_frame_bytes: ?[]const u8 = null;

    var frame_idx: u64 = start_frame;
    while (frame_idx < end_frame) : (frame_idx += 1) {
        if (progress) |p| p.emit(.frames, frame_idx - start_frame, total_frames);
        const t = timeline_mod.timeSecForFrame(frame_idx, s.meta.fps);
        const eval = timeline_mod.evaluateWithAspects(s, t, frame_idx, plane_aspect, media.object_aspects);
        try media.updateForEval(s, &eval);

        const vkeys = videoFrameKeysForEval(media, &eval);
        const quality = pipe_mod.RenderQuality{
            .dof_taps = dof_taps,
            .enable_held_skip = held_time_opt,
            .video_keys = vkeys,
        };

        if (readback.* == .hdr) {
            const out = pipeline.renderSceneHdr(s, &eval, media, quality, transfer);
            if (out.fbo == 0) return error.HdrRenderFailed;
            if (out.passes13_skipped) held_passes_skipped.* += 1;
            pipeline.readbackRgb16(out.fbo, readback.hdr);
            try stdin_file.writeStreamingAll(io, std.mem.sliceAsBytes(readback.hdr));
            continue;
        }
        const ring = &readback.sdr.ring;
        if (held_time_opt and mode == .film) {
            const hashes = pipeline.computeSceneOpticalHashes(s, &eval, media, mode, quality, transparent);
            if (!hashes.has_grain and last_pass4_hash != null and std.mem.eql(u8, &last_pass4_hash.?, &hashes.pass4)) {
                // Full-frame reuse (grain == 0 & Passes 1-4 identical): ZERO GPU work!
                if (held_frame_bytes == null) {
                    if (try ring.flushLast()) |flushed| {
                        try stdin_file.writeStreamingAll(io, flushed);
                        held_frame_bytes = flushed;
                    }
                }
                if (held_frame_bytes) |reused| {
                    try stdin_file.writeStreamingAll(io, reused);
                    held_full_reused.* += 1;
                    continue;
                }
            }
            last_pass4_hash = hashes.pass4;
        } else {
            last_pass4_hash = null;
        }

        // Non-reused frame: invalidate any slice into `ring.flipped_buf` before pushing.
        held_frame_bytes = null;
        const out = pipeline.renderScene(s, &eval, media, mode, quality, transparent);
        if (out.fbo == 0) return error.RenderShaderFailed;
        if (out.passes13_skipped) {
            held_passes_skipped.* += 1;
        }
        switch (readback.sdr.readback_path) {
            .nv12_gpu, .p010_gpu, .rgba16_gpu => {
                if (try ring.pushTextureAndMap(out.tex)) |mapped| {
                    defer mapped.release();
                    try stdin_file.writeStreamingAll(io, mapped.bytes);
                }
            },
            .rgba16_cpu, .rgba8_cpu, .still_png, .png_seq => {
                if (try ring.pushAndPop(out.fbo)) |ready_bytes| {
                    try stdin_file.writeStreamingAll(io, ready_bytes);
                }
            },
        }
    }

    if (readback.* == .hdr) return;
    if (try readback.sdr.ring.flushLast()) |last_bytes| {
        try stdin_file.writeStreamingAll(io, last_bytes);
    }
}

fn renderPngSequence(
    allocator: std.mem.Allocator,
    s: *const stage_mod.Stage,
    pipeline: *pipe_mod.Pipeline,
    media: *video_source.SceneMediaSet,
    opts: RenderOptions,
    width: u32,
    height: u32,
    start_frame: u64,
    end_frame: u64,
    plane_aspect: f32,
    held_passes_skipped: *u64,
    held_full_reused: *u64,
) !void {
    const frame_count = end_frame - start_frame;
    const io = safe_fs.defaultIo();
    var out_dir = try std.Io.Dir.cwd().openDir(io, opts.out_path, .{ .iterate = true, .follow_symlinks = false });
    defer out_dir.close(io);

    // Stage all sequence frames into an isolated sibling temp directory under `out_dir` so
    // an interrupted export never leaves mixed old+new frames and shorter re-renders prune stale tail frames.
    const stage_dir_name = try std.fmt.allocPrint(allocator, ".staging-{s}", .{safe_fs.randomHex16()});
    defer allocator.free(stage_dir_name);
    try out_dir.createDir(io, stage_dir_name, .default_dir);
    var stage_dir = try out_dir.openDir(io, stage_dir_name, .{ .iterate = true, .follow_symlinks = false });
    var stage_open = true;
    defer {
        if (stage_open) stage_dir.close(io);
        out_dir.deleteTree(io, stage_dir_name) catch {};
    }

    const stage_path = try std.Io.Dir.path.join(allocator, &.{ opts.out_path, stage_dir_name });
    defer allocator.free(stage_path);

    var ring = try kiln.headless.readback.ReadbackRing.init(allocator, @intCast(width), @intCast(height), .rgba8);
    defer ring.deinit();
    ring.setFlipY(false);

    var png_stream = kiln.headless.png.PngStreamEncoder.init(allocator);
    defer png_stream.deinit();

    var last_pass4_hash: ?[32]u8 = null;
    var pending_out_idx: ?u64 = null;
    var held_png: ?[]u8 = null;
    defer if (held_png) |b| allocator.free(b);

    var frame_idx: u64 = start_frame;
    while (frame_idx < end_frame) : (frame_idx += 1) {
        const out_idx = frame_idx - start_frame;
        if (opts.progress) |p| p.emit(.frames, out_idx, frame_count);
        const t = timeline_mod.timeSecForFrame(frame_idx, s.meta.fps);
        const eval = timeline_mod.evaluateWithAspects(s, t, frame_idx, plane_aspect, media.object_aspects);
        try media.updateForEval(s, &eval);

        const vkeys = videoFrameKeysForEval(media, &eval);
        const quality = pipe_mod.RenderQuality{
            .dof_taps = opts.dof_taps,
            .enable_held_skip = opts.held_time_opt,
            .video_keys = vkeys,
        };

        if (opts.held_time_opt and opts.mode == .film) {
            const hashes = pipeline.computeSceneOpticalHashes(s, &eval, media, opts.mode, quality, opts.transparent);
            if (!hashes.has_grain and last_pass4_hash != null and std.mem.eql(u8, &last_pass4_hash.?, &hashes.pass4)) {
                if (held_png == null) {
                    if (try ring.flushLast()) |flushed| {
                        const prev_idx = pending_out_idx.?;
                        const png_bytes = try png_stream.encodeBottomUp(allocator, @intCast(width), @intCast(height), flushed);
                        errdefer allocator.free(png_bytes);
                        try writeSequenceFramePng(allocator, stage_path, prev_idx, png_bytes);
                        pending_out_idx = null;
                        held_png = png_bytes;
                    }
                }
                if (held_png) |cached_png| {
                    try writeSequenceFramePng(allocator, stage_path, out_idx, cached_png);
                    held_full_reused.* += 1;
                    continue;
                }
            }
            last_pass4_hash = hashes.pass4;
        } else {
            last_pass4_hash = null;
        }

        if (held_png) |b| {
            allocator.free(b);
            held_png = null;
        }

        const out = pipeline.renderScene(s, &eval, media, opts.mode, quality, opts.transparent);
        if (out.fbo == 0) return error.RenderShaderFailed;
        if (out.passes13_skipped) {
            held_passes_skipped.* += 1;
        }
        if (try ring.pushAndPop(out.fbo)) |ready_bytes| {
            const prev_idx = pending_out_idx.?;
            const png_bytes = try png_stream.encodeBottomUp(allocator, @intCast(width), @intCast(height), ready_bytes);
            defer allocator.free(png_bytes);
            try writeSequenceFramePng(allocator, stage_path, prev_idx, png_bytes);
        }
        pending_out_idx = out_idx;
    }

    if (try ring.flushLast()) |last_bytes| {
        const last_idx = pending_out_idx.?;
        const png_bytes = try png_stream.encodeBottomUp(allocator, @intCast(width), @intCast(height), last_bytes);
        defer allocator.free(png_bytes);
        try writeSequenceFramePng(allocator, stage_path, last_idx, png_bytes);
    }

    // Pre-validate ALL destination paths BEFORE modifying `out_dir` so a symlink or directory
    // collision at a later frame can never leave a half-replaced previous delivery.
    var check_idx: u64 = 0;
    while (check_idx < frame_count) : (check_idx += 1) {
        var name_buf: [32]u8 = undefined;
        const fname = try std.fmt.bufPrint(&name_buf, "frame_{d:0>6}.png", .{check_idx});
        if (out_dir.statFile(io, fname, .{ .follow_symlinks = false })) |st| {
            if (st.kind == .sym_link) return error.SymlinkNotAllowed;
            if (st.kind == .directory) return error.IsDir;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
    }

    // Back up any existing `frame_DDDDDD.png` files into a temporary sibling backup dir so if any
    // rename fails mid-publish, we roll back the previous delivery cleanly instead of mixing runs.
    var backup_name_buf: [64]u8 = undefined;
    const backup_dir_name = try std.fmt.bufPrint(&backup_name_buf, ".dolly-png-backup-{d}", .{safe_fs.nowNs()});
    try out_dir.createDir(io, backup_dir_name, .default_dir);
    var backup_dir = try out_dir.openDir(io, backup_dir_name, .{ .iterate = true });
    var backup_open = true;
    var backed_up: std.ArrayList([]u8) = .empty;
    defer {
        for (backed_up.items) |n| allocator.free(n);
        backed_up.deinit(allocator);
        if (backup_open) backup_dir.close(io);
        out_dir.deleteTree(io, backup_dir_name) catch {};
    }

    var pub_idx: u64 = 0;
    var published_count: u64 = 0;
    errdefer {
        // Best-effort rollback: remove any newly published frames and restore all backed-up frames.
        var ri: u64 = 0;
        while (ri < published_count) : (ri += 1) {
            var rb_buf: [32]u8 = undefined;
            if (std.fmt.bufPrint(&rb_buf, "frame_{d:0>6}.png", .{ri})) |rfname| {
                out_dir.deleteFile(io, rfname) catch {};
            } else |_| {}
        }
        for (backed_up.items) |bname| {
            backup_dir.rename(bname, out_dir, bname, io) catch {};
        }
    }

    while (pub_idx < frame_count) : (pub_idx += 1) {
        var name_buf: [32]u8 = undefined;
        const fname = try std.fmt.bufPrint(&name_buf, "frame_{d:0>6}.png", .{pub_idx});
        if (out_dir.statFile(io, fname, .{ .follow_symlinks = false })) |_| {
            try out_dir.rename(fname, backup_dir, fname, io);
            try backed_up.append(allocator, try allocator.dupe(u8, fname));
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        try stage_dir.rename(fname, out_dir, fname, io);
        published_count = pub_idx + 1;
    }

    // Prune stale `frame_DDDDDD.png` files with index >= frame_count (preserve all unrelated files).
    var stale_names: std.ArrayList([]u8) = .empty;
    defer {
        for (stale_names.items) |n| allocator.free(n);
        stale_names.deinit(allocator);
    }
    var it = out_dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (parseSequenceFrameIndex(entry.name)) |idx| {
            if (idx >= frame_count) {
                try stale_names.append(allocator, try allocator.dupe(u8, entry.name));
            }
        }
    }
    for (stale_names.items) |stale| {
        out_dir.deleteFile(io, stale) catch {};
    }

    backup_dir.close(io);
    backup_open = false;
    out_dir.deleteTree(io, backup_dir_name) catch {};
    stage_dir.close(io);
    stage_open = false;
    out_dir.deleteTree(io, stage_dir_name) catch {};
    if (opts.progress) |p| p.emit(.encode, frame_count, frame_count);
}

fn parseSequenceFrameIndex(name: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, name, "frame_") or !std.mem.endsWith(u8, name, ".png")) return null;
    const digits = name["frame_".len .. name.len - ".png".len];
    if (digits.len < 6) return null;
    for (digits) |ch| {
        if (ch < '0' or ch > '9') return null;
    }
    return std.fmt.parseInt(u64, digits, 10) catch null;
}

fn writeSequenceFramePng(
    allocator: std.mem.Allocator,
    out_dir: []const u8,
    frame_idx: u64,
    png_bytes: []const u8,
) !void {
    var name_buf: [32]u8 = undefined;
    const fname = try std.fmt.bufPrint(&name_buf, "frame_{d:0>6}.png", .{frame_idx});
    const full_path = try std.Io.Dir.path.join(allocator, &.{ out_dir, fname });
    defer allocator.free(full_path);
    try safe_fs.writeFileAtomicNoSymlink(full_path, png_bytes);
}

fn runCachedSegments(
    allocator: std.mem.Allocator,
    io: std.Io,
    s: *const stage_mod.Stage,
    caps: gl_mod.GlCaps,
    pipeline: *pipe_mod.Pipeline,
    media: *video_source.SceneMediaSet,
    scene_file_hashes: *const SceneFileHashes,
    readback: *VideoReadback,
    opts: RenderOptions,
    width: u32,
    height: u32,
    pad_even: bool,
    total_frames: u64,
    plane_aspect: f32,
    size_str: []const u8,
    fps_str: []const u8,
    audio_master_wav: ?[]const u8,
    held_passes_skipped: *u64,
    held_full_reused: *u64,
    segments_rendered: *u64,
    segments_cached: *u64,
) !void {
    const default_cache_dir = try std.Io.Dir.path.join(allocator, &.{ opts.project_dir, "out", ".seg-cache" });
    defer allocator.free(default_cache_dir);
    const cache_dir = opts.cache_dir orelse default_cache_dir;

    try ensureSafeProjectDir(allocator, io, opts.project_dir, cache_dir);

    const cache_dir_real = try std.Io.Dir.cwd().realPathFileAlloc(io, cache_dir, allocator);
    defer allocator.free(cache_dir_real);

    const seg_len: u64 = @max(@as(u64, 1), @as(u64, s.meta.fps));
    const num_segments: u64 = @max(@as(u64, 1), (total_frames + seg_len - 1) / seg_len);
    const seg_ext: []const u8 = if (opts.codec == .prores4444) "mov" else "mp4";
    const expected_w: u32 = if (pad_even and (width & 1) != 0) width + 1 else width;
    const expected_h: u32 = if (pad_even and (height & 1) != 0) height + 1 else height;

    var timescale_buf: [24]u8 = undefined;
    const timescale_val: u64 = @as(u64, @max(@as(u32, 1), s.meta.fps)) * 1000;
    const timescale_str = try std.fmt.bufPrint(&timescale_buf, "{d}", .{timescale_val});

    var seg_fnames: std.ArrayList([]u8) = .empty;
    defer {
        for (seg_fnames.items) |p| allocator.free(p);
        seg_fnames.deinit(allocator);
    }

    var seg_idx: u64 = 0;
    while (seg_idx < num_segments) : (seg_idx += 1) {
        const seg_start = seg_idx * seg_len;
        const seg_end = @min(total_frames, seg_start + seg_len);
        const seg_count = seg_end - seg_start;
        if (seg_count == 0) break;

        const key_digest = try computeSegmentCacheKey(
            allocator,
            s,
            caps,
            media,
            scene_file_hashes,
            plane_aspect,
            width,
            height,
            pad_even,
            opts.dof_taps,
            opts.codec,
            opts.transparent,
            opts.mode,
            readback.path(),
            opts.transfer(s),
            seg_start,
            seg_end,
        );
        const key_hex = std.fmt.bytesToHex(key_digest, .lower);
        const seg_fname = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ key_hex, seg_ext });
        errdefer allocator.free(seg_fname);
        const seg_path = try std.Io.Dir.path.join(allocator, &.{ cache_dir_real, seg_fname });
        defer allocator.free(seg_path);

        if (probeSegmentValid(allocator, io, seg_path, opts.codec, opts.transfer(s), expected_w, expected_h, seg_count)) {
            segments_cached.* += 1;
            if (opts.progress) |p| p.emit(.frames, seg_end, total_frames);
            try seg_fnames.append(allocator, seg_fname);
            continue;
        } else {
            // Remove any corrupt or truncated cache entry before regenerating.
            if (std.Io.Dir.cwd().statFile(io, seg_path, .{ .follow_symlinks = false })) |st| {
                if (st.kind == .file) {
                    std.log.warn("Regenerating invalid cached segment {s}", .{seg_fname});
                    std.Io.Dir.cwd().deleteFile(io, seg_path) catch {};
                }
            } else |_| {}
        }

        segments_rendered.* += 1;
        // Render each segment independently so cached segments never leak GPU FBO state.
        pipeline.invalidateHeldCache();

        const tmp_fname = try std.fmt.allocPrint(allocator, ".seg-{s}.{s}", .{ safe_fs.randomHex16(), seg_ext });
        defer allocator.free(tmp_fname);
        const tmp_path = try std.Io.Dir.path.join(allocator, &.{ cache_dir_real, tmp_fname });
        defer allocator.free(tmp_path);
        try safe_fs.rejectSymlinkPath(tmp_path);
        errdefer std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};

        var gop_buf: [24]u8 = undefined;
        const gop_str = try std.fmt.bufPrint(&gop_buf, "{d}", .{seg_count});

        var x265_buf: [512]u8 = undefined;
        const x265_str: ?[]const u8 = if (opts.codec == .hevc10)
            try std.fmt.bufPrint(
                &x265_buf,
                "{s}:open-gop=0:bframes=0:keyint={d}:min-keyint={d}:scenecut=0",
                .{ x265Params(opts.transfer(s)), seg_count, seg_count },
            )
        else
            null;

        try renderSingleVideoStream(
            allocator,
            io,
            s,
            pipeline,
            media,
            readback,
            opts,
            pad_even,
            seg_start,
            seg_end,
            total_frames,
            plane_aspect,
            size_str,
            fps_str,
            null,
            tmp_path,
            gop_str,
            x265_str,
            timescale_str,
            held_passes_skipped,
            held_full_reused,
            false,
        );

        try safe_fs.rejectSymlinkPath(seg_path);
        try std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), seg_path, io);
        try seg_fnames.append(allocator, seg_fname);
    }

    // Write ffmpeg concat demuxer list using pure relative hex basenames (`<64-hex>.<ext>`)
    // located beside the manifest inside `cache_dir_real` (immune to path newlines/quoting; `-safe 1` safe).
    const concat_fname = try std.fmt.allocPrint(allocator, ".concat-{s}.txt", .{safe_fs.randomHex16()});
    defer allocator.free(concat_fname);
    const concat_path = try std.Io.Dir.path.join(allocator, &.{ cache_dir_real, concat_fname });
    defer allocator.free(concat_path);
    defer std.Io.Dir.cwd().deleteFile(io, concat_path) catch {};

    var list_buf: std.ArrayList(u8) = .empty;
    defer list_buf.deinit(allocator);
    for (seg_fnames.items) |fname| {
        try list_buf.appendSlice(allocator, "file '");
        try list_buf.appendSlice(allocator, fname);
        try list_buf.appendSlice(allocator, "'\n");
    }
    try safe_fs.writeFileAtomicNoSymlink(concat_path, list_buf.items);

    if (opts.progress) |p| p.emit(.encode, total_frames, total_frames);

    // The caller owns the staged destination and publishes only after all checks.
    const tmp_out_path = opts.out_path;
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{
        "ffmpeg", "-y",        "-loglevel", "error",
        "-f",     "concat",    "-safe",     "1",
        "-i",     concat_path,
    });
    if (audio_master_wav) |aud_p| {
        try argv.appendSlice(allocator, &.{ "-i", aud_p });
    }
    if (audio_master_wav != null) {
        try argv.appendSlice(allocator, &.{ "-map", "0:v:0", "-map", "1:a:0" });
    } else {
        try argv.appendSlice(allocator, &.{ "-map", "0:v:0" });
    }
    try argv.appendSlice(allocator, &.{ "-c:v", "copy", "-video_track_timescale", timescale_str });
    const transfer = opts.transfer(s);
    if (transfer != .sdr) {
        try argv.appendSlice(allocator, &.{
            "-colorspace",      "bt2020nc",
            "-color_primaries", "bt2020",
            "-color_trc",       transferTag(transfer),
            "-color_range",     "tv",
        });
    }
    if (opts.codec == .hevc10) {
        try argv.appendSlice(allocator, &.{ "-tag:v", "hvc1" });
    }
    if (audio_master_wav != null) {
        try argv.appendSlice(allocator, &.{ "-ar", "48000" });
        switch (opts.codec) {
            .h264, .hevc10 => try argv.appendSlice(allocator, &.{ "-c:a", "aac", "-b:a", "256k" }),
            .prores4444 => try argv.appendSlice(allocator, &.{ "-c:a", "pcm_s24le" }),
            .png_seq => unreachable,
        }
    } else {
        try argv.append(allocator, "-an");
    }
    if (opts.codec == .h264 or opts.codec == .hevc10) {
        try argv.appendSlice(allocator, &.{ "-movflags", "+faststart" });
    }
    try argv.append(allocator, tmp_out_path);

    const res = try std.process.run(allocator, io, .{
        .argv = argv.items,
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(256 * 1024),
    });
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) {
        if (res.stderr.len > 0) std.log.err("ffmpeg concat failed: {s}", .{res.stderr});
        return error.FfmpegConcatFailed;
    }

    if (!probeSegmentValid(allocator, io, tmp_out_path, opts.codec, opts.transfer(s), expected_w, expected_h, total_frames)) {
        std.log.err("Stitched output failed integrity probe (expected {d} frames @ {d}x{d}).", .{
            total_frames,
            expected_w,
            expected_h,
        });
        return error.FfmpegConcatTruncated;
    }
}

const ProbeStreamJson = struct {
    color_transfer: ?[]const u8 = null,
    color_range: ?[]const u8 = null,
    color_space: ?[]const u8 = null,
    color_primaries: ?[]const u8 = null,
    pix_fmt: ?[]const u8 = null,
    codec_name: ?[]const u8 = null,
    width: ?u32 = null,
    height: ?u32 = null,
    nb_frames: ?[]const u8 = null,
    avg_frame_rate: ?[]const u8 = null,
    r_frame_rate: ?[]const u8 = null,
};

const ProbeOutputJson = struct {
    streams: []const ProbeStreamJson = &.{},
};

/// The video stream a remux delivered. It was copied from someone else's file, so neither the stage
/// nor the render flags describe it.
const DeliveredVideo = struct {
    transfer: stage_mod.HdrTransfer,
    codec_name: []const u8,
    width: u32,
    height: u32,
    fps: f64,
    frames: u64,
};

fn probeDeliveredVideo(a: std.mem.Allocator, path: []const u8) !DeliveredVideo {
    const res = try std.process.run(a, safe_fs.defaultIo(), .{
        .argv = &.{
            "ffprobe",
            "-v",
            "error",
            "-select_streams",
            "v:0",
            "-show_entries",
            "stream=codec_name,width,height,nb_frames,avg_frame_rate,r_frame_rate,color_transfer",
            "-of",
            "json",
            path,
        },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    if (res.term != .exited or res.term.exited != 0) return error.VideoProbeFailed;
    const probe = try std.json.parseFromSliceLeaky(ProbeOutputJson, a, res.stdout, .{ .ignore_unknown_fields = true });
    if (probe.streams.len == 0) return error.VideoProbeFailed;
    const v = probe.streams[0];
    var fps = video_source.parseFraction(v.avg_frame_rate orelse "0");
    if (fps <= 0) fps = video_source.parseFraction(v.r_frame_rate orelse "0");
    if (!std.math.isFinite(fps) or fps <= 0) return error.VideoProbeFailed;
    return .{
        .transfer = if (std.mem.eql(u8, v.color_transfer orelse "", transferTag(.pq))) .pq else if (std.mem.eql(u8, v.color_transfer orelse "", transferTag(.hlg))) .hlg else .sdr,
        .codec_name = v.codec_name orelse return error.VideoProbeFailed,
        .width = v.width orelse return error.VideoProbeFailed,
        .height = v.height orelse return error.VideoProbeFailed,
        .fps = fps,
        // Remuxes are always staged as MP4 or MOV, which store the frame count.
        .frames = std.fmt.parseInt(u64, v.nb_frames orelse return error.VideoProbeFailed, 10) catch return error.VideoProbeFailed,
    };
}

fn expectedCodecName(codec: VideoCodec) []const u8 {
    return switch (codec) {
        .h264 => "h264",
        .hevc10 => "hevc",
        .prores4444 => "prores",
        .png_seq => "png",
    };
}

fn probeSegmentValid(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    codec: VideoCodec,
    transfer: stage_mod.HdrTransfer,
    expected_w: u32,
    expected_h: u32,
    expected_frames: u64,
) bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    if (st.kind != .file or st.size == 0) return false;

    const res = std.process.run(allocator, io, .{
        .argv = &.{
            "ffprobe",
            "-v",
            "error",
            "-select_streams",
            "v:0",
            "-show_entries",
            "stream=codec_name,width,height,nb_frames,color_transfer,color_space,color_primaries,color_range,pix_fmt",
            "-of",
            "json",
            path,
        },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch return false;
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) return false;

    var parsed = std.json.parseFromSlice(ProbeOutputJson, allocator, res.stdout, .{
        .ignore_unknown_fields = true,
    }) catch return false;
    defer parsed.deinit();

    if (parsed.value.streams.len == 0) return false;
    const vs = parsed.value.streams[0];
    const cname = vs.codec_name orelse return false;
    if (!std.mem.eql(u8, cname, expectedCodecName(codec))) return false;
    if (transfer != .sdr) {
        const range = vs.color_range orelse "";
        // QuickTime MOV `nclc` `colr` atoms carry primaries/transfer/matrix without a range flag,
        // so older FFmpeg (6.x) leaves `color_range` unset/unknown on ProRes while 7+ reports `tv`.
        const range_ok = std.mem.eql(u8, range, "tv") or
            (codec == .prores4444 and (range.len == 0 or std.mem.eql(u8, range, "unknown")));
        if (!std.mem.eql(u8, vs.color_transfer orelse "", transferTag(transfer)) or
            !range_ok or
            !std.mem.eql(u8, vs.color_space orelse "", "bt2020nc") or
            !std.mem.eql(u8, vs.color_primaries orelse "", "bt2020")) return false;
        const fmt = vs.pix_fmt orelse return false;
        if (codec == .hevc10 and !std.mem.eql(u8, fmt, "yuv420p10le")) return false;
        // FFmpeg decodes ProRes profile 4 to 12 bits even with 10-bit encoder input.
        if (codec == .prores4444 and !std.mem.eql(u8, fmt, "yuv444p10le") and !std.mem.eql(u8, fmt, "yuv444p12le")) return false;
    }
    if ((vs.width orelse 0) != expected_w or (vs.height orelse 0) != expected_h) return false;
    const nf_str = vs.nb_frames orelse return false;
    const nf = std.fmt.parseInt(u64, nf_str, 10) catch return false;
    return nf == expected_frames;
}

fn hashFileSha256(io: std.Io, path: []const u8) ![32]u8 {
    return (try fileDigest(io, path)).digest;
}

fn fileDigest(io: std.Io, path: []const u8) !struct { digest: [32]u8, bytes: u64 } {
    var f = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [65536]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const n = try f.readPositional(io, &.{&buf}, offset);
        if (n == 0) break;
        h.update(buf[0..n]);
        offset += n;
    }
    return .{ .digest = h.finalResult(), .bytes = offset };
}

const CacheHasher = struct {
    h: std.crypto.hash.sha2.Sha256,

    fn init() CacheHasher {
        return .{ .h = std.crypto.hash.sha2.Sha256.init(.{}) };
    }

    fn putStr(self: *CacheHasher, s: []const u8) void {
        self.putU64(s.len);
        self.h.update(s);
    }

    fn putBytes(self: *CacheHasher, b: []const u8) void {
        self.h.update(b);
    }

    fn putBool(self: *CacheHasher, v: bool) void {
        const b = [1]u8{@intFromBool(v)};
        self.h.update(&b);
    }

    fn putU32(self: *CacheHasher, v: u32) void {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, v, .little);
        self.h.update(&buf);
    }

    fn putU64(self: *CacheHasher, v: u64) void {
        var buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &buf, v, .little);
        self.h.update(&buf);
    }

    fn putF32(self: *CacheHasher, v: f32) void {
        const bits: u32 = if (v == 0.0) 0 else @bitCast(v);
        self.putU32(bits);
    }

    fn putF64(self: *CacheHasher, v: f64) void {
        const bits: u64 = if (v == 0.0) 0 else @bitCast(v);
        self.putU64(bits);
    }

    fn putVec2(self: *CacheHasher, v: [2]f32) void {
        self.putF32(v[0]);
        self.putF32(v[1]);
    }

    fn putVec3(self: *CacheHasher, v: [3]f32) void {
        self.putF32(v[0]);
        self.putF32(v[1]);
        self.putF32(v[2]);
    }

    fn final(self: *CacheHasher) [32]u8 {
        return self.h.finalResult();
    }
};

fn computeSegmentCacheKey(
    allocator: std.mem.Allocator,
    s: *const stage_mod.Stage,
    caps: gl_mod.GlCaps,
    media: *const video_source.SceneMediaSet,
    scene_file_hashes: *const SceneFileHashes,
    plane_aspect: f32,
    width: u32,
    height: u32,
    pad_even: bool,
    dof_taps: u32,
    codec: VideoCodec,
    transparent: bool,
    mode: pipe_mod.RenderMode,
    readback_path: ReadbackPath,
    transfer: stage_mod.HdrTransfer,
    seg_start: u64,
    seg_end: u64,
) ![32]u8 {
    var h = CacheHasher.init();
    h.putStr("dolly-seg-cache-v13");
    h.putBytes(&pipe_mod.stageV5OpticsDigest(s));
    h.putStr(@tagName(transfer));
    h.putBytes(&pipe_mod.stageLightingDigest(s));
    h.putBytes(&pipe_mod.stageOpticsDigest(s));
    h.putF32(s.film.effectiveLutStrength());
    h.putBool(scene_file_hashes.lut != null);
    if (scene_file_hashes.lut) |*lh| h.putBytes(lh);
    h.putStr(audio_loud.DETERMINISM_EPOCH);

    // GPU/driver environment fingerprint so a shared cache never mixes incompatible renderers/anisotropy.
    h.putStr(caps.vendor);
    h.putStr(caps.renderer);
    h.putStr(caps.version);
    h.putBool(caps.has_anisotropy);
    h.putF32(caps.max_anisotropy);
    h.putU32(@intCast(@max(0, caps.max_texture_size)));

    // Output encoding & pipeline configuration
    h.putU32(width);
    h.putU32(height);
    h.putBool(pad_even);
    h.putU32(s.meta.fps);
    h.putU32(dof_taps);
    h.putStr(@tagName(codec));
    h.putBool(transparent);
    h.putStr(@tagName(mode));
    h.putStr(@tagName(readback_path));
    h.putU32(s.meta.seed);
    h.putU64(seg_start);
    h.putU64(seg_end - seg_start);
    const prim0 = media.primaryTextures()[0];
    h.putU32(prim0.width);
    h.putU32(prim0.height);

    // Static stage, lens, surface, and film settings
    h.putStr(s.stage.background_mode);
    h.putVec3(s.stage.background_color);
    h.putVec3(s.stage.cyclorama_inner);
    h.putVec3(s.stage.cyclorama_outer);
    h.putF32(s.stage.plane_width_m);
    h.putF32(s.stage.corner_radius_px);
    h.putF32(s.stage.bezel_mm);

    h.putF32(s.lens.max_coc_px);
    h.putU32(pipe_mod.resolveOverscanPx(s, width, height, @intCast(@max(0, caps.max_texture_size))));

    h.putU32(s.surface.virtual_resolution[0]);
    h.putU32(s.surface.virtual_resolution[1]);
    h.putStr(s.surface.subpixel_layout);
    h.putF32(s.surface.subpixel_strength);
    h.putF32(s.surface.subpixel_peak);
    h.putF32(s.surface.pixel_gap);
    h.putF32(s.surface.glass_reflectivity);
    h.putF32(s.surface.glass_roughness);
    h.putVec2(s.surface.light_pool_spread);
    h.putVec3(s.surface.light_pool_color);
    h.putStr(s.surface.effectiveAlphaMode().toString());
    if (scene_file_hashes.legacy_mask) |mh| {
        h.putBool(true);
        h.putBytes(&mh);
    } else {
        h.putBool(false);
    }

    h.putF32(s.film.bloom_intensity);
    h.putF32(s.film.bloom_threshold);
    h.putF32(s.film.bloom_radius);
    h.putF32(s.film.highlight_shoulder);
    h.putF32(s.film.vignette);
    h.putF32(s.film.grain_amount);
    h.putF32(s.film.grain_size);
    h.putF32(s.film.chromatic_aberration);
    h.putF32(s.film.axial_ca);
    const shutter_angle = s.film.effectiveShutterAngleDeg();
    const shutter_samples: u32 = if (mode == .stage) 1 else s.film.effectiveShutterSamples();
    h.putF32(shutter_angle);
    h.putU32(shutter_samples);

    if (s.objects) |objs| {
        h.putBool(true);
        h.putU64(objs.len);
        const obj_used = try allocator.alloc([]bool, objs.len);
        var alloc_ok: usize = 0;
        defer {
            for (obj_used[0..alloc_ok]) |u| allocator.free(u);
            allocator.free(obj_used);
        }
        for (objs, 0..) |*obj, oi| {
            obj_used[oi] = try allocator.alloc(bool, obj.states.len);
            @memset(obj_used[oi], false);
            alloc_ok += 1;

            const eff_surf = obj.effectiveSurface(s.surface);
            h.putStr(obj.id);
            h.putStr(obj.effectiveSpace().toString());
            h.putF32(obj.effectivePlaneWidth(s.stage));
            h.putF32(obj.effectiveCornerRadiusPx(s.stage, s.surface));
            h.putF32(obj.effectiveBezelMm(s.stage, s.surface));
            h.putStr(obj.effectiveAlphaMode(s.surface).toString());
            if (scene_file_hashes.objects[oi].mask) |mh| {
                h.putBool(true);
                h.putBytes(&mh);
            } else {
                h.putBool(false);
            }
            const ref_tex = media.objects[oi].states.textures[0];
            h.putU32(ref_tex.width);
            h.putU32(ref_tex.height);
            h.putU32(eff_surf.virtual_resolution[0]);
            h.putU32(eff_surf.virtual_resolution[1]);
            h.putStr(eff_surf.subpixel_layout);
            h.putF32(eff_surf.subpixel_strength);
            h.putF32(eff_surf.subpixel_peak);
            h.putF32(eff_surf.pixel_gap);
            h.putF32(eff_surf.glass_reflectivity);
            h.putF32(eff_surf.glass_roughness);
            h.putBool(obj.surface != null and obj.surface.?.subpixel_strength != null);
            h.putBool(obj.surface != null and obj.surface.?.glass_reflectivity != null);
            h.putBool(obj.surface != null and obj.surface.?.light_pool_intensity != null);
            if (obj.surface) |ov| {
                if (ov.light_pool_intensity) |lpi| h.putF32(lpi);
            }
        }

        var frame_idx = seg_start;
        while (frame_idx < seg_end) : (frame_idx += 1) {
            const t = timeline_mod.timeSecForFrame(frame_idx, s.meta.fps);
            const eval = timeline_mod.evaluateWithAspects(s, t, frame_idx, plane_aspect, media.object_aspects);
            hashEvaluatedFrameBase(&h, &eval);
            hashEvaluatedObjects(&h, objs, t, obj_used);

            if (shutter_samples > 1) {
                for (0..shutter_samples) |k| {
                    const tk = timeline_mod.shutterSubframeTimeInShot(
                        s,
                        t,
                        s.meta.fps,
                        shutter_angle,
                        @intCast(k),
                        shutter_samples,
                    );
                    const sub_eval = timeline_mod.evaluateWithAspects(s, tk, frame_idx, plane_aspect, media.object_aspects);
                    hashEvaluatedFrameBase(&h, &sub_eval);
                    hashEvaluatedObjects(&h, objs, tk, obj_used);
                }
            }
        }

        for (objs, 0..) |*obj, oi| {
            for (obj_used[oi], 0..) |used, si| {
                if (!used) continue;
                h.putU64(oi);
                h.putU64(si);
                h.putBool(video_source.isVideoPath(obj.states[si].source));
                h.putF64(obj.states[si].t_sec);
                h.putF64(obj.states[si].effectiveInSec());
                h.putF64(obj.states[si].effectiveRate());
                h.putBytes(&scene_file_hashes.objects[oi].states[si]);
            }
        }
    } else {
        h.putBool(false);
        // Track which state indices are referenced by any frame (or shutter subframe) in this segment.
        const used_states = try allocator.alloc(bool, s.states.len);
        defer allocator.free(used_states);
        @memset(used_states, false);

        // Hash canonical EvaluatedFrame bytes for every frame in `[seg_start, seg_end)`.
        var frame_idx = seg_start;
        while (frame_idx < seg_end) : (frame_idx += 1) {
            const t = timeline_mod.timeSecForFrame(frame_idx, s.meta.fps);
            const eval = timeline_mod.evaluateWithAspects(s, t, frame_idx, plane_aspect, media.object_aspects);
            hashEvaluatedFrame(&h, &eval, used_states);

            if (shutter_samples > 1) {
                for (0..shutter_samples) |k| {
                    const tk = timeline_mod.shutterSubframeTimeInShot(
                        s,
                        t,
                        s.meta.fps,
                        shutter_angle,
                        @intCast(k),
                        shutter_samples,
                    );
                    const sub_eval = timeline_mod.evaluateWithAspects(s, tk, frame_idx, plane_aspect, media.object_aspects);
                    hashEvaluatedFrame(&h, &sub_eval, used_states);
                }
            }
        }

        // Hash active state media content hashes + video timing (`t_sec`, `in_sec`, `rate`) in deterministic order.
        for (used_states, 0..) |used, idx| {
            if (!used) continue;
            h.putU64(idx);
            h.putBool(video_source.isVideoPath(s.states[idx].source));
            h.putF64(s.states[idx].t_sec);
            h.putF64(s.states[idx].effectiveInSec());
            h.putF64(s.states[idx].effectiveRate());
            h.putBytes(&scene_file_hashes.legacy_states[idx]);
        }
    }

    // In Stage mode, 3D gizmos sample the camera spline (and object paths) across the entire film duration.
    if (mode == .stage) {
        if (s.objects) |objs| {
            for (objs) |*obj| {
                h.putU64(obj.keyframes.len);
                for (obj.keyframes) |okf| {
                    h.putF64(okf.t_sec);
                    h.putStr(okf.easing);
                    if (okf.bezier) |b| {
                        h.putBool(true);
                        for (b) |v| h.putF32(v);
                    } else {
                        h.putBool(false);
                    }
                    h.putVec3(okf.pose.position);
                    h.putVec3(okf.pose.rotation_deg);
                }
            }
        }
        h.putF64(s.meta.duration_sec);
        h.putU32(s.meta.resolution[0]);
        h.putU32(s.meta.resolution[1]);
        h.putF32(s.lens.focal_length_mm);
        h.putF32(s.lens.aperture_fstop);
        h.putF32(s.lens.focus_distance_m);
        if (s.lens.focus_point_uv) |uv| {
            h.putBool(true);
            h.putVec2(uv);
        } else {
            h.putBool(false);
        }
        h.putStr(s.lens.focus_object orelse "");
        h.putU64(s.keyframes.len);
        for (s.keyframes) |*kf| {
            h.putF64(kf.t_sec);
            h.putStr(kf.easing);
            if (kf.bezier) |b| {
                h.putBool(true);
                for (b) |v| h.putF32(v);
            } else {
                h.putBool(false);
            }
            h.putVec3(kf.camera.position);
            h.putVec3(kf.camera.target);
            h.putF32(kf.camera.roll_deg);
            h.putBool(kf.camera.arc orelse false);
            h.putBool(kf.camera.through orelse false);
            if (kf.camera.fov_deg) |fov| {
                h.putBool(true);
                h.putF32(fov);
            } else {
                h.putBool(false);
            }
            // Named looks are hashed by the values they resolve to, not by id.
            if (kf.overrides != null or kf.look != null) {
                const ov = s.effectiveOverrides(kf);
                h.putBool(true);
                h.putStr(ov.focus_object orelse "");
                h.putBool(ov.focus_distance_m != null);
                if (ov.focus_distance_m) |v| h.putF32(v);
                h.putBool(ov.focus_point_uv != null);
                if (ov.focus_point_uv) |v| h.putVec2(v);
                h.putBool(ov.aperture_fstop != null);
                if (ov.aperture_fstop) |v| h.putF32(v);
                h.putBool(ov.exposure_ev != null);
                if (ov.exposure_ev) |v| h.putF32(v);
                h.putBool(ov.light_pool_intensity != null);
                if (ov.light_pool_intensity) |v| h.putF32(v);
                h.putBool(ov.light_pool_pos != null);
                if (ov.light_pool_pos) |v| h.putVec3(v);
                h.putBool(ov.background_color != null);
                if (ov.background_color) |v| h.putVec3(v);
                h.putBool(ov.cyclorama_inner != null);
                if (ov.cyclorama_inner) |v| h.putVec3(v);
                h.putBool(ov.cyclorama_outer != null);
                if (ov.cyclorama_outer) |v| h.putVec3(v);
                h.putBool(ov.bloom_intensity != null);
                if (ov.bloom_intensity) |v| h.putF32(v);
                h.putBool(ov.subpixel_strength != null);
                if (ov.subpixel_strength) |v| h.putF32(v);
                h.putBool(ov.glass_reflectivity != null);
                if (ov.glass_reflectivity) |v| h.putF32(v);
                h.putBool(ov.chromatic_aberration != null);
                if (ov.chromatic_aberration) |v| h.putF32(v);
                h.putBool(ov.axial_ca != null);
                if (ov.axial_ca) |v| h.putF32(v);
            } else {
                h.putBool(false);
            }
        }
    }

    return h.final();
}

fn hashEvaluatedFrameBase(h: *CacheHasher, eval: *const timeline_mod.EvaluatedFrame) void {
    h.putU64(eval.frame_index);
    h.putF64(eval.time_sec);
    h.putVec3(eval.camera_pos);
    h.putVec3(eval.camera_target);
    h.putF32(eval.roll_deg);
    h.putF32(eval.focal_length_mm);
    h.putF32(eval.aperture_fstop);
    h.putF32(eval.focus_distance_m);
    h.putF32(eval.exposure_ev);
    h.putF32(eval.light_pool_intensity);
    h.putVec3(eval.light_pool_pos);
    h.putVec3(eval.light_pool_color);
    h.putVec2(eval.light_pool_spread);
    h.putVec3(eval.background_color);
    h.putVec3(eval.cyclorama_inner);
    h.putVec3(eval.cyclorama_outer);
    h.putF32(eval.bloom_intensity);
    h.putF32(eval.subpixel_strength);
    h.putF32(eval.glass_reflectivity);
    h.putF32(eval.chromatic_aberration);
    h.putF32(eval.axial_ca);
}

fn hashEvaluatedObjects(h: *CacheHasher, objs: []const stage_mod.StageObject, t: f64, obj_used: [][]bool) void {
    for (objs, 0..) |*obj, oi| {
        const oe = timeline_mod.evaluateObject(obj, t);
        h.putVec3(oe.pose.position);
        h.putVec3(oe.pose.rotation_deg);
        for (oe.uv_rect) |v| h.putF32(v);
        h.putF32(oe.opacity);
        h.putF32(oe.exposure_ev);
        h.putU64(oe.curr_state_idx);
        h.putU64(oe.next_state_idx);
        h.putF32(oe.transition_mix);
        if (oe.curr_state_idx < obj_used[oi].len) obj_used[oi][oe.curr_state_idx] = true;
        if (oe.transition_mix > 0.001 and oe.next_state_idx < obj_used[oi].len) {
            obj_used[oi][oe.next_state_idx] = true;
        }
    }
}

fn hashEvaluatedFrame(h: *CacheHasher, eval: *const timeline_mod.EvaluatedFrame, used_states: []bool) void {
    hashEvaluatedFrameBase(h, eval);
    h.putU64(eval.curr_state_idx);
    h.putU64(eval.next_state_idx);
    h.putF32(eval.transition_mix);

    if (eval.curr_state_idx < used_states.len) used_states[eval.curr_state_idx] = true;
    if (eval.transition_mix > 0.001 and eval.next_state_idx < used_states.len) {
        used_states[eval.next_state_idx] = true;
    }
}

/// Fast audio-only re-bounce and stream-copy remux (`-c:v copy`) onto an existing rendered video
/// without re-rendering 4K GPU frames.
pub fn remuxAudio(
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    video_path: []const u8,
    out_path: []const u8,
    codec: VideoCodec,
    write_stems: bool,
) !f64 {
    return remuxAudioWithOptions(allocator, video_path, .{
        .project_dir = project_dir,
        .out_path = out_path,
        .codec = codec,
        .write_stems = write_stems,
    });
}

pub fn remuxAudioWithOptions(allocator: std.mem.Allocator, video_path: []const u8, opts: RenderOptions) !f64 {
    if (opts.codec == .png_seq) return error.RemuxUnsupportedForPngSequence;
    if (opts.frame_range != null or opts.still_frame != null or opts.still_sec != null) return error.InvalidFrameRange;
    const stage_path = try paths.join(allocator, &.{ opts.project_dir, "stage.json" });
    defer allocator.free(stage_path);
    var loaded = try stage_mod.loadFromFile(allocator, opts.stage_path orelse stage_path);
    defer loaded.deinit();
    if (loaded.stage().audio == null) return error.NoAudioConfigured;
    const result = try renderFrozen(allocator, loaded.stage(), opts, video_path);
    return result.elapsed_ms;
}

fn remux(allocator: std.mem.Allocator, s: *const stage_mod.Stage, opts: RenderOptions, video_path: []const u8, previous_audio_dir: ?[]const u8) !RenderSummary {
    const io = safe_fs.defaultIo();
    const codec = opts.codec;
    const out_path = opts.out_path;
    const out_dir = std.Io.Dir.path.dirname(out_path) orelse ".";
    const audio_out_dir = if (opts.audio_out_dir) |dir| try allocator.dupe(u8, dir) else try paths.join(allocator, &.{ out_dir, "audio" });
    defer allocator.free(audio_out_dir);
    const prev_rep = try std.Io.Dir.path.join(allocator, &.{ previous_audio_dir orelse audio_out_dir, "report.json" });
    defer allocator.free(prev_rep);

    var bounced = try audio_mixer.bounce(allocator, s, opts.project_dir, null, prev_rep);
    defer bounced.deinit(allocator);
    const master_wav = try audio_mixer.writeBounceOutputs(allocator, &bounced, audio_out_dir, null, opts.write_stems);
    defer allocator.free(master_wav);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{
        "ffmpeg", "-y",       "-loglevel", "error",
        "-i",     video_path, "-i",        master_wav,
        "-map",   "0:v:0",    "-map",      "1:a:0",
        "-c:v",   "copy",     "-ar",       "48000",
    });
    switch (codec) {
        .h264, .hevc10 => try argv.appendSlice(allocator, &.{ "-c:a", "aac", "-b:a", "256k", "-movflags", "+faststart" }),
        .prores4444 => try argv.appendSlice(allocator, &.{ "-c:a", "pcm_s24le" }),
        .png_seq => unreachable,
    }
    if (codec == .hevc10) {
        try argv.appendSlice(allocator, &.{ "-tag:v", "hvc1" });
    }
    try argv.append(allocator, out_path);

    const res = try std.process.run(allocator, io, .{
        .argv = argv.items,
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(256 * 1024),
    });
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) return error.FfmpegRemuxFailed;

    return .{
        .width = s.meta.resolution[0],
        .height = s.meta.resolution[1],
        .frames_rendered = s.totalFrames(),
        .elapsed_ms = 0,
        .audio_master_sha256 = bounced.report.master_sha256,
    };
}

// An OTIO handoff can span several directories. Keep every candidate and
// backup beside its destination so all swaps are same-filesystem renames.
const StagedOutput = struct {
    final: []const u8,
    tmp: []const u8,
    backup: []const u8,
    had_previous: bool = false,
    installed: bool = false,

    fn init(a: std.mem.Allocator, dest: []const u8) !StagedOutput {
        const parent = paths.dirname(dest) orelse ".";
        const name = try std.fmt.allocPrint(a, ".dolly-tmp-{s}", .{safe_fs.randomHex16()});
        const tmp = try paths.join(a, &.{ parent, name });
        return .{ .final = dest, .tmp = tmp, .backup = try std.fmt.allocPrint(a, "{s}.bak", .{tmp}) };
    }
};

/// A directory swap owns the whole previous bounce. Refuse to discard unrelated files, including
/// any `stems/*.wav` not recorded in the previous bounce's `report.json` (plus `_reverb.wav`).
/// Match exact spelling even on macOS so case-sensitive volumes never delete an unrelated file.
pub fn checkBounceDirectory(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !void {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        error.NotDir => return error.InvalidOutputPath,
        else => return err,
    };
    defer dir.close(io);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var recorded_stems: std.ArrayList([]const u8) = .empty;
    var has_valid_report = false;
    if (dir.readFileAlloc(io, "report.json", a, .limited(4 * 1024 * 1024))) |raw| {
        const StemEntry = struct { id: []const u8 };
        const ReportHeader = struct { stems: []const StemEntry = &.{} };
        if (std.json.parseFromSliceLeaky(ReportHeader, a, raw, .{ .ignore_unknown_fields = true })) |rep| {
            has_valid_report = true;
            for (rep.stems) |st| try recorded_stems.append(a, st.id);
        } else |_| {}
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    var entries = dir.iterate();
    while (try entries.next(io)) |item| {
        if (item.kind == .file and (std.mem.eql(u8, item.name, "master.wav") or
            std.mem.eql(u8, item.name, "report.json") or
            std.mem.eql(u8, item.name, ".DS_Store"))) continue;
        if (item.kind != .directory or !std.mem.eql(u8, item.name, "stems")) return error.OutputPathCollision;
        var stems = try dir.openDir(io, "stems", .{ .iterate = true, .follow_symlinks = false });
        defer stems.close(io);
        var files = stems.iterate();
        while (try files.next(io)) |file| {
            if (file.kind == .file and std.mem.eql(u8, file.name, ".DS_Store")) continue;
            if (file.kind != .file or !std.mem.endsWith(u8, file.name, ".wav")) return error.OutputPathCollision;
            if (!has_valid_report) return error.OutputPathCollision;
            const stem_id = file.name[0 .. file.name.len - 4];
            var known = std.mem.eql(u8, stem_id, "_reverb");
            if (!known) {
                for (recorded_stems.items) |rec_id| {
                    if (std.mem.eql(u8, stem_id, rec_id)) {
                        known = true;
                        break;
                    }
                }
            }
            if (!known) return error.OutputPathCollision;
        }
    }
}

/// Install the movie last. A failed rename restores the previous sidecars
/// in reverse order. Keep a backup if the filesystem also refuses rollback.
fn publishOutputs(io: std.Io, extras: []StagedOutput, movie: []const u8, dest: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    errdefer {
        var index = extras.len;
        while (index > 0) {
            index -= 1;
            const output = extras[index];
            if (output.installed) cwd.rename(output.final, cwd, output.tmp, io) catch continue;
            if (output.had_previous) cwd.rename(output.backup, cwd, output.final, io) catch {};
        }
    }
    for (extras) |*output| {
        if (cwd.renamePreserve(output.final, cwd, output.backup, io)) {
            output.had_previous = true;
        } else |err| if (err != error.FileNotFound) return err;
        try cwd.renamePreserve(output.tmp, cwd, output.final, io);
        output.installed = true;
    }
    try cwd.rename(movie, cwd, dest, io);
    for (extras) |output| {
        if (output.had_previous) cwd.deleteTree(io, output.backup) catch {};
    }
}

/// One publication boundary for direct encoding, cached concatenation and stream-copy remux.
fn renderFrozen(allocator: std.mem.Allocator, s: *const stage_mod.Stage, opts: RenderOptions, remux_source: ?[]const u8) !RenderSummary {
    const still = opts.still_frame != null or opts.still_sec != null;
    const sequence = !still and opts.codec == .png_seq;
    if (opts.otio_path != null and (still or sequence)) return error.OtioRequiresVideo;
    if (remux_source != null) {
        if (opts.hdr_transfer_override != null) return error.RemuxCannotChangeTransfer;
    } else if (opts.transfer(s) != .sdr) {
        if (still) return error.HdrRequiresVideoCodec;
        if (opts.mode != .film) return error.HdrRequiresFilmMode;
        try validateHdr(s, opts.transfer(s), opts.codec, opts.transparent);
    }
    if (sequence) {
        if (opts.manifest_path != null) return error.ManifestRequiresSingleFile;
        if (opts.verify_cues == true) return error.ExpectedVideo;
    }

    var timer = safe_fs.Timer.start();
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const io = safe_fs.defaultIo();
    const cwd = std.Io.Dir.cwd();
    const dir = paths.dirname(opts.out_path) orelse ".";
    const should_verify = !still and !sequence and (opts.verify_cues orelse (s.cues.len > 0 or s.audio != null));
    const report_path: ?[]const u8 = if (should_verify)
        opts.verify_report_path orelse try paths.join(a, &.{ dir, "verify-cues.json" })
    else
        null;
    if (opts.write_stems or opts.otio_path != null) try otio.validateStemIds(a, s);
    const audio_dir = if (s.audio != null and opts.otio_path != null)
        opts.audio_out_dir orelse try otio.isolatedAudioDir(a, opts.otio_path.?)
    else
        null;
    try rejectInputCollisions(a, io, s, opts, sequence, report_path, remux_source, audio_dir);
    if (sequence or (still and opts.manifest_path == null)) return encode(allocator, s, opts, null);

    const range = if (still) blk: {
        const frame = opts.still_frame orelse @as(u64, @intFromFloat(@round(@max(0.0, opts.still_sec.?) * @as(f64, @floatFromInt(s.meta.fps)))));
        break :blk ResolvedFrameRange{ .start = frame, .end = std.math.add(u64, frame, 1) catch return error.InvalidFrameRange };
    } else try resolveFrameRange(opts.frame_range, s.totalFrames());

    // A report must never be able to overwrite the previous film, even through a path alias.
    const destinations = [_]?[]const u8{ opts.out_path, report_path, opts.manifest_path, opts.otio_path };
    var resolved: [destinations.len]?[]const u8 = @splat(null);
    for (destinations, 0..) |item, i| {
        const dest = item orelse continue;
        if (!safe_fs.isSafePathSegment(paths.basename(dest))) return error.UnsafePathSegment;
        try ensureSafeProjectOutputPath(a, io, opts.project_dir, dest);
        const parent = try cwd.realPathFileAlloc(io, paths.dirname(dest) orelse ".", a);
        const abs = try paths.join(a, &.{ parent, paths.basename(dest) });
        for (resolved[0..i]) |prev| if (prev) |other| {
            if (pathsOverlap(abs, other)) return error.OutputPathCollision;
        };
        resolved[i] = abs;
        if (cwd.statFile(io, dest, .{ .follow_symlinks = false })) |st| {
            if (st.kind != .file) return error.InvalidOutputPath;
        } else |err| if (err != error.FileNotFound) return err;
    }

    const assets = if (opts.manifest_path != null) try collectAssets(a, opts.project_dir, s) else &.{};
    const ext: []const u8 = if (still) ".png" else if (opts.codec == .prores4444 or std.ascii.eqlIgnoreCase(paths.extension(opts.out_path), ".mov")) ".mov" else ".mp4";
    const name = try std.fmt.allocPrint(a, ".{s}.dolly-tmp-{s}{s}", .{ paths.basename(opts.out_path), safe_fs.randomHex16(), ext });
    const tmp = try paths.join(a, &.{ dir, name });
    const reserved = try cwd.createFile(io, tmp, .{ .exclusive = true });
    reserved.close(io);
    errdefer cwd.deleteFile(io, tmp) catch {};
    var staged = opts;
    staged.out_path = tmp;
    var extras: std.ArrayList(StagedOutput) = .empty;
    defer for (extras.items) |item| cwd.deleteTree(io, item.tmp) catch {};
    if (audio_dir) |ad| {
        try ensureSafeProjectOutputPath(a, io, opts.project_dir, ad);
        try checkBounceDirectory(a, io, ad);
        const bounce = try StagedOutput.init(a, ad);
        try extras.ensureUnusedCapacity(a, 1);
        try cwd.createDir(io, bounce.tmp, .default_dir);
        extras.appendAssumeCapacity(bounce);
        staged.audio_out_dir = bounce.tmp;
    }
    var summary = if (remux_source) |source|
        try remux(allocator, s, staged, source, audio_dir)
    else
        try encode(allocator, s, staged, audio_dir);
    const delivered = if (remux_source != null and (opts.otio_path != null or opts.manifest_path != null))
        try probeDeliveredVideo(a, tmp)
    else
        null;
    if (delivered) |video| {
        if (opts.otio_path != null) {
            const expected_fps = @as(f64, @floatFromInt(s.meta.fps));
            if (video.frames != range.count() or @abs(video.fps - expected_fps) > 1e-6 or
                !(try verify.videoOnFrameGrid(a, tmp, expected_fps)))
                return error.OtioRemuxTimingMismatch;
        }
    }

    if (report_path) |rp| {
        if (opts.progress) |p| p.emit(.verify, range.count(), range.count());
        if (verifyCandidate(allocator, s, opts, tmp, range, rp)) {
            summary.verified = true;
        } else |err| {
            if (err != error.CueVerificationFailed or !opts.publish_on_verify_fail) return err;
        }
    }
    try ensureSafeProjectOutputPath(a, io, opts.project_dir, opts.out_path);
    if (opts.manifest_path != null or opts.hash_output) {
        const output = try fileDigest(io, tmp);
        summary.output_sha256 = std.fmt.bytesToHex(output.digest, .lower);
        if (opts.manifest_path) |manifest| {
            const candidate = try StagedOutput.init(a, manifest);
            try extras.append(a, candidate);
            try writeManifest(a, candidate.tmp, s, opts, &summary, assets, range, output.bytes, report_path, delivered);
        }
    }
    if (opts.otio_path) |path| {
        const candidate = try StagedOutput.init(a, path);
        try extras.append(a, candidate);
        const timeline = try otio.exportOtio(allocator, opts.project_dir, s, .{
            .out_path = candidate.tmp,
            .video_path = opts.out_path,
            .stage_path = opts.stage_path,
            .frame_range = opts.frame_range,
            .master_audio_path = if (audio_dir) |ad| try paths.join(a, &.{ ad, "master.wav" }) else null,
            .staged_audio_dir = staged.audio_out_dir,
            .include_stems = summary.audio_master_sha256 != null and opts.write_stems,
            .audio_range_mode = .full_timeline,
            .use_file_urls = opts.otio_use_file_urls,
        });
        defer timeline.deinit(allocator);
    }
    if (audio_dir) |ad| try checkBounceDirectory(a, io, ad);
    try publishOutputs(io, extras.items, tmp, opts.out_path);
    if (report_path != null and !summary.verified) return error.CueVerificationFailed;
    summary.elapsed_ms = timer.readMs();
    return summary;
}

/// Public guard for sibling exporters (such as `cut_sheet`) so outputs never overwrite the stage
/// or any referenced source asset.
pub fn checkProtectedOutputs(
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    s: *const stage_mod.Stage,
    stage_path: ?[]const u8,
    outputs: []const []const u8,
) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = safe_fs.defaultIo();
    var inputs: std.ArrayList([]const u8) = .empty;
    try appendInput(a, io, &inputs, try paths.join(a, &.{ project_dir, "stage.json" }));
    if (stage_path) |p| try appendInput(a, io, &inputs, p);
    for (try assetReferences(a, s)) |ref| try appendInput(a, io, &inputs, try paths.join(a, &.{ project_dir, ref }));
    for (outputs) |out_p| {
        const dest = try entryPath(a, io, out_p);
        for (inputs.items) |input| if (pathsOverlap(dest, input)) return error.OutputPathCollision;
    }
}

/// Refuses an export that would write over what it reads: the stage, its media, or a remux source.
/// Only the film itself may replace the remux source (an in-place remux).
fn rejectInputCollisions(
    a: std.mem.Allocator,
    io: std.Io,
    s: *const stage_mod.Stage,
    opts: RenderOptions,
    sequence: bool,
    report_path: ?[]const u8,
    remux_source: ?[]const u8,
    isolated_audio: ?[]const u8,
) !void {
    var inputs: std.ArrayList([]const u8) = .empty;
    try appendInput(a, io, &inputs, try paths.join(a, &.{ opts.project_dir, "stage.json" }));
    if (opts.stage_path) |p| try appendInput(a, io, &inputs, p);
    for (try assetReferences(a, s)) |ref| try appendInput(a, io, &inputs, try paths.join(a, &.{ opts.project_dir, ref }));

    const film = try entryPath(a, io, opts.out_path);
    for (inputs.items) |input| {
        if (pathsOverlap(film, input)) {
            // A sequence goes into a folder and replaces only its own frame files there.
            const inside = sequence and input.len > film.len;
            const replaced = input.len == film.len or (std.mem.findScalarPos(u8, input, film.len + 1, '/') == null and
                parseSequenceFrameIndex(paths.basename(input)) != null);
            if (!inside or replaced) return error.OutputPathCollision;
        }
    }
    if (remux_source) |p| try appendInput(a, io, &inputs, p);
    if (isolated_audio) |ad| {
        const dest = try entryPath(a, io, ad);
        if (pathsOverlap(dest, film)) return error.OutputPathCollision;
        for (inputs.items) |input| if (pathsOverlap(dest, input)) return error.OutputPathCollision;
        // The entire directory is replaced. No sidecar can live below it.
        try inputs.append(a, dest);
    }
    const has_audio_bounce = s.audio != null and (remux_source != null or (opts.still_sec == null and opts.still_frame == null));
    const out_dir = paths.dirname(opts.out_path) orelse ".";
    const audio_dir = if (has_audio_bounce and isolated_audio == null) (opts.audio_out_dir orelse try paths.join(a, &.{ out_dir, "audio" })) else null;
    const audio_master = if (audio_dir) |ad| try paths.join(a, &.{ ad, "master.wav" }) else null;
    const audio_report = if (audio_dir) |ad| try paths.join(a, &.{ ad, "report.json" }) else null;
    const audio_stems = if (audio_dir != null and opts.write_stems) try paths.join(a, &.{ audio_dir.?, "stems" }) else null;
    if (opts.otio_path) |path| {
        const sidecar = try entryPath(a, io, path);
        for (inputs.items) |input| if (pathsOverlap(sidecar, input)) return error.OutputPathCollision;
        if (pathsOverlap(sidecar, film)) return error.OutputPathCollision;
        // Neither the bounce nor a report may replace the sidecar.
        try inputs.append(a, sidecar);
    }
    for ([_]?[]const u8{ opts.manifest_path, report_path, audio_master, audio_report, audio_stems }) |item| {
        const dest = try entryPath(a, io, item orelse continue);
        for (inputs.items) |input| if (pathsOverlap(dest, input)) return error.OutputPathCollision;
    }
}

/// Adds both the directory entry and the file it links to, since a write to either loses the input.
fn appendInput(a: std.mem.Allocator, io: std.Io, inputs: *std.ArrayList([]const u8), path: []const u8) !void {
    try inputs.append(a, try entryPath(a, io, path));
    if (std.Io.Dir.cwd().realPathFileAlloc(io, path, a)) |real| {
        try inputs.append(a, real);
    } else |err| if (err == error.OutOfMemory) return err;
}

/// Absolute path of the directory entry `path` names, with links in its parent resolved.
fn entryPath(a: std.mem.Allocator, io: std.Io, path: []const u8) ![]const u8 {
    const lexical = try resolveTargetForSymlinkCheck(a, io, path);
    const parent = std.Io.Dir.cwd().realPathFileAlloc(io, paths.dirname(path) orelse ".", a) catch |err| switch (err) {
        error.OutOfMemory => return err,
        // No such folder yet, so nothing in it can be overwritten.
        else => return lexical,
    };
    return paths.resolve(a, &.{ parent, paths.basename(path) });
}

/// Compare normalized absolute destinations, including file-versus-directory conflicts.
pub fn pathsOverlap(a: []const u8, b: []const u8) bool {
    const n = @min(a.len, b.len);
    if (a.len != b.len and (if (a.len > n) a[n] else b[n]) != '/') return false;
    return if (@import("builtin").os.tag == .macos)
        std.ascii.eqlIgnoreCase(a[0..n], b[0..n])
    else
        std.mem.eql(u8, a[0..n], b[0..n]);
}

fn verifyCandidate(allocator: std.mem.Allocator, s: *const stage_mod.Stage, opts: RenderOptions, tmp: []const u8, range: ResolvedFrameRange, report_path: []const u8) !void {
    var json: std.Io.Writer.Allocating = .init(allocator);
    defer json.deinit();
    var passed = false;
    if (verify.verifyMediaRange(allocator, s, tmp, range.start, range.end)) |value| {
        var report = value;
        defer report.deinit(allocator);
        // The random sibling is ephemeral. Keep the requested destination in diagnostics.
        report.media_path = opts.out_path;
        passed = report.ok;
        try report.writeJson(&json.writer);
    } else |err| {
        try std.json.Stringify.value(.{ .ok = false, .media_path = opts.out_path, .@"error" = @errorName(err) }, .{}, &json.writer);
    }
    try json.writer.writeByte('\n');
    try stage_mod.writeBytesAtomic(report_path, json.written());
    if (opts.verification_writer) |w| try w.writeAll(json.written());
    if (!passed) return error.CueVerificationFailed;
}

const Asset = struct {
    rel_path: []const u8,
    sha256: []const u8,
    bytes: u64,

    fn less(_: void, lhs: Asset, rhs: Asset) bool {
        return std.mem.lessThan(u8, lhs.rel_path, rhs.rel_path);
    }
};

/// Only explicit media references enter the public inventory. Never serialize stage
/// metadata, audio provenance, ffmpeg arguments, or resolved host paths into it.
pub fn assetReferences(a: std.mem.Allocator, s: *const stage_mod.Stage) ![]const []const u8 {
    var refs: std.ArrayList([]const u8) = .empty;
    for (s.states) |st| try refs.append(a, st.source);
    if (s.surface.mask) |m| try refs.append(a, m);
    if (s.film.lut_path) |p| try refs.append(a, p);
    if (s.objects) |objects| for (objects) |obj| {
        for (obj.states) |st| try refs.append(a, st.source);
        if (obj.mask) |m| try refs.append(a, m);
        if (obj.surface) |surface| if (surface.mask) |m| try refs.append(a, m);
    };
    if (s.audio) |audio| {
        if (audio.path) |p| try refs.append(a, p);
        if (audio.reverb) |r| if (r.ir == .wav) try refs.append(a, r.ir.wav);
        if (audio.stems) |stems| for (stems) |stem| switch (stem.source) {
            .wav => |wav| {
                try refs.append(a, wav.path);
                for (wav.takes) |take| try refs.append(a, take.path);
            },
            .hit => |hit| if (hit.wav_path) |p| try refs.append(a, p),
            .noise, .tone => {},
        };
    }

    return refs.toOwnedSlice(a);
}

fn collectAssets(a: std.mem.Allocator, project_dir: []const u8, s: *const stage_mod.Stage) ![]const Asset {
    const io = safe_fs.defaultIo();
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, project_dir, a);
    var known: std.StringHashMapUnmanaged(void) = .empty;
    var assets: std.ArrayList(Asset) = .empty;
    for (try assetReferences(a, s)) |ref| {
        if (paths.isAbsolute(ref) or std.mem.findAny(u8, ref, ":\\?\x00") != null) return error.UnsafeAssetPath;
        var parts = std.mem.splitScalar(u8, ref, '/');
        while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return error.UnsafeAssetPath;
        const rel = try paths.resolve(a, &.{ref});
        if ((try known.getOrPut(a, rel)).found_existing) continue;
        const full = try paths.join(a, &.{ root, rel });
        try safe_fs.assertNoSymlinkUnderProject(a, root, full);
        const hash = try fileDigest(io, full);
        try assets.append(a, .{ .rel_path = rel, .sha256 = try a.dupe(u8, &std.fmt.bytesToHex(hash.digest, .lower)), .bytes = hash.bytes });
    }
    std.mem.sort(Asset, assets.items, {}, Asset.less);
    return assets.items;
}

fn writeManifest(a: std.mem.Allocator, manifest: []const u8, s: *const stage_mod.Stage, opts: RenderOptions, summary: *const RenderSummary, assets: []const Asset, range: ResolvedFrameRange, bytes: u64, report_path: ?[]const u8, delivered: ?DeliveredVideo) !void {
    // Fail closed if an asset changed while a video decoder or mixer was using it.
    for (assets) |asset| {
        const full = try paths.join(a, &.{ opts.project_dir, asset.rel_path });
        const hash = try hashFileSha256(safe_fs.defaultIo(), full);
        if (!std.mem.eql(u8, asset.sha256, &std.fmt.bytesToHex(hash, .lower))) return error.MediaModifiedDuringExport;
    }
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(try stage_mod.serializeAlloc(a, s), &digest, .{});
    const still = opts.still_frame != null or opts.still_sec != null;
    const fps = if (delivered) |d| d.fps else @as(f64, @floatFromInt(s.meta.fps));
    var json: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(.{
        .schema_version = "1",
        .dolly_version = build_options.version,
        .stage_sha256 = &std.fmt.bytesToHex(digest, .lower),
        .assets = assets,
        .settings = .{
            .remux = delivered != null,
            .width = if (delivered) |d| d.width else summary.width,
            .height = if (delivered) |d| d.height else summary.height,
            // Whole rates stay JSON integers; a remuxed clip can be 29.97.
            .fps = if (@trunc(fps) == fps) std.json.Value{ .integer = @intFromFloat(fps) } else std.json.Value{ .float = fps },
            .codec = if (delivered) |d| d.codec_name else if (still) "png" else @tagName(opts.codec),
            .hdr_transfer = @tagName(if (delivered) |d| d.transfer else summary.hdr_transfer),
            .hdr_paper_white_nits = if (delivered == null and summary.hdr_transfer != .sdr) s.film.effectiveHdrPaperWhiteNits() else null,
            // A remux copies frames rendered earlier, so these are unknown.
            .transparent = if (delivered == null) opts.transparent else null,
            .dof_taps = if (delivered == null) opts.dof_taps else null,
            .frame_start = range.start,
            .frame_end = if (delivered) |d| d.frames else range.end,
            .seed = s.meta.seed,
        },
        .output = .{
            .path_basename = paths.basename(opts.out_path),
            .sha256 = summary.output_sha256.?[0..],
            .bytes = bytes,
            .otio_path = if (opts.otio_path) |p| paths.basename(p) else null,
        },
        .audio_master_sha256 = if (summary.audio_master_sha256) |*hash| hash[0..] else null,
        .verification = .{ .ran = report_path != null, .passed = summary.verified, .report_basename = if (report_path) |rp| paths.basename(rp) else null },
    }, .{ .whitespace = .indent_2 }, &json.writer);
    try json.writer.writeByte('\n');
    try stage_mod.writeBytesAtomic(manifest, json.written());
}
