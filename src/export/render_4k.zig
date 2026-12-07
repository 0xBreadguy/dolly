const std = @import("std");
const kiln = @import("kiln");
const stage_mod = @import("../project/stage.zig");
const safe_fs = @import("../project/safe_fs.zig");
const timeline_mod = @import("../project/timeline.zig");
const gl_mod = @import("../renderer/gl.zig");
const pipe_mod = @import("../renderer/pipeline.zig");
const video_source = @import("../renderer/video_source.zig");
const audio_mixer = @import("../audio/mixer.zig");

pub const VideoCodec = enum {
    h264,
    prores4444,
};

pub const ReadbackPath = enum {
    still_png,
    nv12_gpu,
    rgba16_gpu,
    rgba16_cpu,
    rgba8_cpu,
};

pub fn desiredReadbackFormat(codec: VideoCodec, width: u32, height: u32) kiln.headless.readback.PixelFormat {
    return switch (codec) {
        .h264 => if ((width & 3) == 0 and (height & 1) == 0) .nv12 else .rgba8,
        .prores4444 => .rgba16_from_half_float,
    };
}

pub const FfmpegArgsConfig = struct {
    readback_path: ReadbackPath,
    codec: VideoCodec,
    transparent: bool,
    size_str: []const u8,
    fps_str: []const u8,
    audio_master_wav: ?[]const u8 = null,
    out_path: []const u8,
};

pub fn appendFfmpegArgs(allocator: std.mem.Allocator, argv: *std.ArrayList([]const u8), cfg: FfmpegArgsConfig) !void {
    try argv.appendSlice(allocator, &.{
        "ffmpeg",
        "-y",
        "-loglevel",
        "error",
        "-f",
        "rawvideo",
    });

    switch (cfg.readback_path) {
        .nv12_gpu => {
            try argv.appendSlice(allocator, &.{
                "-pix_fmt",         "nv12",
                "-color_range",     "tv",
                "-colorspace",      "bt709",
                "-color_primaries", "bt709",
                "-color_trc",       "bt709",
            });
        },
        .rgba16_gpu, .rgba16_cpu => {
            try argv.appendSlice(allocator, &.{ "-pix_fmt", "rgba64le" });
        },
        .rgba8_cpu, .still_png => {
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

    // Explicit BT.709 color/VUI tags so UI brand colors never shift.
    // - nv12_gpu: already top-down BT.709 studio-range from GPU shader -> zero vflip, zero swscale RGB->YUV!
    // - rgba16_gpu / rgba16_cpu: already top-down rgba64le from Kiln ReadbackRing -> zero vflip!
    // - rgba8_cpu fallback: bottom-up OpenGL RGBA8 -> vflip + BT.709 RGB->YUV.
    const vf_str: []const u8 = switch (cfg.readback_path) {
        .nv12_gpu => "setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=tv",
        .rgba16_gpu, .rgba16_cpu => "scale=out_color_matrix=bt709:out_range=tv,setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=tv",
        .rgba8_cpu, .still_png => "vflip,scale=out_color_matrix=bt709:out_range=tv,setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=tv",
    };

    try argv.appendSlice(allocator, &.{
        "-vf",              vf_str,
        "-colorspace",      "bt709",
        "-color_primaries", "bt709",
        "-color_trc",       "bt709",
        "-color_range",     "tv",
    });

    switch (cfg.codec) {
        .h264 => {
            try argv.appendSlice(allocator, &.{
                "-c:v",      "libx264",
                "-preset",   "medium",
                "-crf",      "16",
                "-pix_fmt",  "yuv420p",
                "-movflags", "+faststart",
            });
        },
        .prores4444 => {
            try argv.appendSlice(allocator, &.{
                "-c:v",       "prores_ks",
                "-profile:v", "4",
                "-vendor",    "apl0",
                "-pix_fmt",   if (cfg.transparent) "yuva444p10le" else "yuv444p10le",
            });
        },
    }

    if (cfg.audio_master_wav != null) {
        try argv.appendSlice(allocator, &.{ "-map", "0:v:0", "-map", "1:a:0", "-ar", "48000" });
        switch (cfg.codec) {
            .h264 => try argv.appendSlice(allocator, &.{ "-c:a", "aac", "-b:a", "256k" }),
            .prores4444 => try argv.appendSlice(allocator, &.{ "-c:a", "pcm_s24le" }),
        }
    } else {
        try argv.append(allocator, "-an");
    }

    try argv.append(allocator, cfg.out_path);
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
    codec: VideoCodec = .h264,
    transparent: bool = false,
    write_stems: bool = false,
    /// Stage file to render instead of `<project_dir>/stage.json`. The studio passes a snapshot
    /// here so an export keeps rendering the project as it was when Export was pressed.
    stage_path: ?[]const u8 = null,
    /// Optional progress callback, called from the render loop.
    progress: ?ProgressSink = null,
};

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
    gpu_renderer_buf: [160]u8 = @splat(0),
    gpu_renderer_len: usize = 0,

    pub fn gpuRenderer(self: *const RenderSummary) []const u8 {
        return self.gpu_renderer_buf[0..self.gpu_renderer_len];
    }

    fn init(width: u32, height: u32, frames: u64, elapsed_ms: f64, readback_path: ReadbackPath, gpu_name: []const u8) RenderSummary {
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

pub fn run(allocator: std.mem.Allocator, opts: RenderOptions) !RenderSummary {
    const io = safe_fs.defaultIo();
    const default_stage_path = try std.Io.Dir.path.join(allocator, &.{ opts.project_dir, "stage.json" });
    defer allocator.free(default_stage_path);
    const stage_path = opts.stage_path orelse default_stage_path;

    var loaded = try stage_mod.loadFromFile(allocator, stage_path);
    defer loaded.deinit();
    const s = loaded.stage();

    const width = opts.width orelse s.meta.resolution[0];
    const height = opts.height orelse s.meta.resolution[1];
    if (width < 64 or height < 64 or width > 7680 or height > 4320) {
        return error.InvalidOutputResolution;
    }
    const is_still = opts.still_sec != null or opts.still_frame != null;
    if (!is_still and opts.codec == .h264 and ((width & 1) != 0 or (height & 1) != 0)) {
        std.log.err("H.264 yuv420p requires even output dimensions (got {d}x{d}).", .{ width, height });
        return error.OddVideoDimensions;
    }

    try safe_fs.ensureParentUnderProjectNoSymlink(allocator, opts.project_dir, opts.out_path);

    // Use Kiln's cross-platform headless EGL/CGL host (16x16 dummy surface; Dolly owns 4K FBOs)
    gl_mod.preferSyncSoftwareJit();
    var egl = try kiln.headless.egl.EglHeadless.init(.{ .width = 16, .height = 16, .format = .rgba8 });
    defer egl.deinit();

    const caps = gl_mod.GlCaps.queryLive();
    var prog_cache = kiln.gfx.shaders.ProgramCache.init(allocator, kiln.gfx.gl.GlCaps.probe());
    defer prog_cache.deinit(true);

    const high_precision_output = !is_still and opts.codec == .prores4444;
    var pipeline = try pipe_mod.Pipeline.initWithCacheAndPrecision(caps, &prog_cache, width, height, high_precision_output);
    defer pipeline.deinit();

    var media = try video_source.StateMediaSet.init(allocator, opts.project_dir, s.states, caps, s.meta.fps, !is_still);
    defer media.deinit(true);

    const plane_aspect = media.planeAspect();

    const quality = pipe_mod.RenderQuality{
        .dof_taps = opts.dof_taps,
    };

    var timer = safe_fs.Timer.start();

    // Still PNG export path using Kiln's parallel pure-Zig PNG encoder (13.2ms @ 4K!)
    if (is_still) {
        const frame_idx: u64 = if (opts.still_frame) |f|
            f
        else
            @intFromFloat(@round(@max(0.0, opts.still_sec.?) * @as(f64, @floatFromInt(s.meta.fps))));
        const time_sec: f64 = opts.still_sec orelse timeline_mod.timeSecForFrame(frame_idx, s.meta.fps);

        const eval = timeline_mod.evaluate(s, time_sec, frame_idx, plane_aspect);
        try media.updateForEval(s.states, &eval);
        const out = pipeline.renderFrame(s, &eval, media.textures, opts.mode, quality, opts.transparent);
        try kiln.headless.png.captureFramebufferPng(allocator, out.fbo, @intCast(width), @intCast(height), opts.out_path);

        return RenderSummary.init(
            width,
            height,
            1,
            timer.readMs(),
            .still_png,
            caps.renderer,
        );
    }

    // Full deterministic video export via Kiln v0.3.0 async double-PBO ReadbackRing -> native ffmpeg.
    // - H.264: GPU-native BT.709 NV12 (1.5 B/px, -81% BW, zero CPU RGB->YUV, GPU Y-flip) with RGBA8 fallback.
    // - ProRes 4444: GPU 16-bit RGBA16 quant pack from RGBA16F target (rgba64le -> yuva444p10le / yuv444p10le)
    //   with persistent-pool CPU half-float fallback.
    const desired_fmt = desiredReadbackFormat(opts.codec, width, height);
    var ring = try kiln.headless.readback.ReadbackRing.init(allocator, @intCast(width), @intCast(height), desired_fmt);
    var readback_path: ReadbackPath = .rgba8_cpu;
    var fallback_to_rgba8 = false;
    switch (desired_fmt) {
        .nv12 => {
            ring.setFlipY(true);
            if (ring.enableGpuQuantPack()) {
                readback_path = .nv12_gpu;
            } else {
                fallback_to_rgba8 = true;
            }
        },
        .rgba16_from_half_float => {
            ring.setFlipY(true);
            readback_path = if (ring.enableGpuQuantPack()) .rgba16_gpu else .rgba16_cpu;
        },
        .rgba8, .p010 => {
            ring.setFlipY(false);
            readback_path = .rgba8_cpu;
        },
    }
    if (fallback_to_rgba8) {
        ring.deinit();
        ring = try kiln.headless.readback.ReadbackRing.init(allocator, @intCast(width), @intCast(height), .rgba8);
        ring.setFlipY(false);
        readback_path = .rgba8_cpu;
    }
    defer ring.deinit();

    const total_frames = s.totalFrames();
    const size_str = try std.fmt.allocPrint(allocator, "{d}x{d}", .{ width, height });
    defer allocator.free(size_str);
    const fps_str = try std.fmt.allocPrint(allocator, "{d}", .{s.meta.fps});
    defer allocator.free(fps_str);

    var audio_master_wav: ?[]u8 = null;
    defer if (audio_master_wav) |p| allocator.free(p);
    if (s.audio != null) {
        if (opts.progress) |p| p.emit(.audio, 0, total_frames);
        const out_dir = std.Io.Dir.path.dirname(opts.out_path) orelse ".";
        const audio_out_dir = try std.Io.Dir.path.join(allocator, &.{ out_dir, "audio" });
        defer allocator.free(audio_out_dir);
        const prev_rep = try std.Io.Dir.path.join(allocator, &.{ audio_out_dir, "report.json" });
        defer allocator.free(prev_rep);

        var bounced = try audio_mixer.bounce(allocator, s, opts.project_dir, plane_aspect, prev_rep);
        defer bounced.deinit(allocator);

        audio_master_wav = try audio_mixer.writeBounceOutputs(allocator, &bounced, audio_out_dir, null, opts.write_stems);
    }

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try appendFfmpegArgs(allocator, &argv, .{
        .readback_path = readback_path,
        .codec = opts.codec,
        .transparent = opts.transparent,
        .size_str = size_str,
        .fps_str = fps_str,
        .audio_master_wav = audio_master_wav,
        .out_path = opts.out_path,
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
    var frame_idx: u64 = 0;
    while (frame_idx < total_frames) : (frame_idx += 1) {
        if (opts.progress) |p| p.emit(.frames, frame_idx, total_frames);
        const t = timeline_mod.timeSecForFrame(frame_idx, s.meta.fps);
        const eval = timeline_mod.evaluate(s, t, frame_idx, plane_aspect);
        try media.updateForEval(s.states, &eval);
        const out = pipeline.renderFrame(s, &eval, media.textures, opts.mode, quality, opts.transparent);
        switch (readback_path) {
            .nv12_gpu, .rgba16_gpu => {
                if (try ring.pushTextureAndMap(out.tex)) |mapped| {
                    defer mapped.release();
                    try stdin_file.writeStreamingAll(io, mapped.bytes);
                }
            },
            .rgba16_cpu, .rgba8_cpu, .still_png => {
                if (try ring.pushAndPop(out.fbo)) |ready_bytes| {
                    try stdin_file.writeStreamingAll(io, ready_bytes);
                }
            },
        }
    }
    if (try ring.flushLast()) |last_bytes| {
        try stdin_file.writeStreamingAll(io, last_bytes);
    }

    stdin_file.close(io);
    child.stdin = null;
    if (opts.progress) |p| p.emit(.encode, total_frames, total_frames);

    const term = try child.wait(io);
    reaped = true;
    switch (term) {
        .exited => |code| {
            if (code != 0) return error.FfmpegFailed;
        },
        else => return error.FfmpegTerminated,
    }

    return RenderSummary.init(
        width,
        height,
        total_frames,
        timer.readMs(),
        readback_path,
        caps.renderer,
    );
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
    const io = safe_fs.defaultIo();
    var timer = safe_fs.Timer.start();

    const stage_path = try std.Io.Dir.path.join(allocator, &.{ project_dir, "stage.json" });
    defer allocator.free(stage_path);
    var loaded = try stage_mod.loadFromFile(allocator, stage_path);
    defer loaded.deinit();
    const s = loaded.stage();
    if (s.audio == null) return error.NoAudioConfigured;

    try safe_fs.ensureParentUnderProjectNoSymlink(allocator, project_dir, out_path);
    const out_dir = std.Io.Dir.path.dirname(out_path) orelse ".";
    const audio_out_dir = try std.Io.Dir.path.join(allocator, &.{ out_dir, "audio" });
    defer allocator.free(audio_out_dir);
    const prev_rep = try std.Io.Dir.path.join(allocator, &.{ audio_out_dir, "report.json" });
    defer allocator.free(prev_rep);

    var bounced = try audio_mixer.bounce(allocator, s, project_dir, null, prev_rep);
    defer bounced.deinit(allocator);
    const master_wav = try audio_mixer.writeBounceOutputs(allocator, &bounced, audio_out_dir, null, write_stems);
    defer allocator.free(master_wav);

    // If remuxing in-place, write to an unpredictable temp sibling then atomically rename
    const same_path = std.mem.eql(u8, video_path, out_path);
    const target_path = if (same_path)
        try std.fmt.allocPrint(allocator, "{s}.remux-{s}.{s}", .{ out_path, safe_fs.randomHex16(), if (codec == .prores4444) "mov" else "mp4" })
    else
        try allocator.dupe(u8, out_path);
    defer allocator.free(target_path);
    try safe_fs.rejectSymlinkPath(target_path);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{
        "ffmpeg", "-y",       "-loglevel", "error",
        "-i",     video_path, "-i",        master_wav,
        "-map",   "0:v:0",    "-map",      "1:a:0",
        "-c:v",   "copy",     "-ar",       "48000",
    });
    switch (codec) {
        .h264 => try argv.appendSlice(allocator, &.{ "-c:a", "aac", "-b:a", "256k", "-movflags", "+faststart" }),
        .prores4444 => try argv.appendSlice(allocator, &.{ "-c:a", "pcm_s24le" }),
    }
    try argv.append(allocator, target_path);

    const res = try std.process.run(allocator, io, .{
        .argv = argv.items,
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(256 * 1024),
    });
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) return error.FfmpegRemuxFailed;

    if (same_path) {
        try std.Io.Dir.cwd().rename(target_path, std.Io.Dir.cwd(), out_path, io);
    }

    return timer.readMs();
}
