const std = @import("std");
const stage_mod = @import("../project/stage.zig");
const timeline_mod = @import("../project/timeline.zig");
const egl_mod = @import("../renderer/egl_headless.zig");
const pipe_mod = @import("../renderer/pipeline.zig");
const tex_mod = @import("../renderer/textures.zig");
const png_io = @import("../renderer/png_io.zig");

pub const VideoCodec = enum {
    h264,
    prores4444,
};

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
};

pub const RenderSummary = struct {
    width: u32,
    height: u32,
    frames_rendered: u64,
    elapsed_ms: f64,
    gpu_renderer_buf: [160]u8 = .{0} ** 160,
    gpu_renderer_len: usize = 0,

    pub fn gpuRenderer(self: *const RenderSummary) []const u8 {
        return self.gpu_renderer_buf[0..self.gpu_renderer_len];
    }

    fn init(width: u32, height: u32, frames: u64, elapsed_ms: f64, gpu_name: []const u8) RenderSummary {
        var s = RenderSummary{
            .width = width,
            .height = height,
            .frames_rendered = frames,
            .elapsed_ms = elapsed_ms,
        };
        const n = @min(gpu_name.len, s.gpu_renderer_buf.len);
        @memcpy(s.gpu_renderer_buf[0..n], gpu_name[0..n]);
        s.gpu_renderer_len = n;
        return s;
    }
};

pub fn run(allocator: std.mem.Allocator, opts: RenderOptions) !RenderSummary {
    const stage_path = try std.fs.path.join(allocator, &.{ opts.project_dir, "stage.json" });
    defer allocator.free(stage_path);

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

    if (std.fs.path.dirname(opts.out_path)) |dir| {
        if (dir.len > 0) try std.fs.cwd().makePath(dir);
    }

    var egl = try egl_mod.EglHeadless.init();
    defer egl.deinit();

    var pipeline = try pipe_mod.Pipeline.init(egl.caps, width, height);
    defer pipeline.deinit();

    var state_textures = try allocator.alloc(tex_mod.UiTexture, s.states.len);
    var uploaded_count: usize = 0;
    defer {
        for (state_textures[0..uploaded_count]) |*t| t.deinit();
        allocator.free(state_textures);
    }

    for (s.states, 0..) |st, i| {
        const img_path = try std.fs.path.join(allocator, &.{ opts.project_dir, st.source });
        defer allocator.free(img_path);
        state_textures[i] = try tex_mod.UiTexture.uploadFromPng(allocator, img_path, egl.caps);
        uploaded_count += 1;
        if (i > 0 and (state_textures[i].width != state_textures[0].width or state_textures[i].height != state_textures[0].height)) {
            std.log.err("State '{s}' dimensions ({d}x{d}) do not match state 0 ({d}x{d}).", .{
                st.id,
                state_textures[i].width,
                state_textures[i].height,
                state_textures[0].width,
                state_textures[0].height,
            });
            return error.MismatchedStateDimensions;
        }
    }

    const plane_aspect: f32 = @as(f32, @floatFromInt(state_textures[0].width)) /
        @max(1.0, @as(f32, @floatFromInt(state_textures[0].height)));

    const frame_bytes: usize = @as(usize, width) * @as(usize, height) * 4;
    const rgba_buf = try allocator.alloc(u8, frame_bytes);
    defer allocator.free(rgba_buf);

    const quality = pipe_mod.RenderQuality{
        .dof_taps = opts.dof_taps,
    };

    var timer = try std.time.Timer.start();

    // Still PNG export path
    if (is_still) {
        const frame_idx: u64 = if (opts.still_frame) |f|
            f
        else
            @intFromFloat(@round(@max(0.0, opts.still_sec.?) * @as(f64, @floatFromInt(s.meta.fps))));
        const time_sec: f64 = opts.still_sec orelse timeline_mod.timeSecForFrame(frame_idx, s.meta.fps);

        const eval = timeline_mod.evaluate(s, time_sec, frame_idx, plane_aspect);
        const out = pipeline.renderFrame(s, &eval, state_textures, opts.mode, quality, opts.transparent);
        pipeline.readbackRgba8(out.fbo, rgba_buf);
        try png_io.savePng(allocator, opts.out_path, width, height, rgba_buf, true);

        return RenderSummary.init(
            width,
            height,
            1,
            @as(f64, @floatFromInt(timer.read())) / 1_000_000.0,
            egl.caps.renderer,
        );
    }

    // Full deterministic video export piped straight into native ffmpeg with exact BT.709 color tags
    const total_frames = s.totalFrames();
    const size_str = try std.fmt.allocPrint(allocator, "{d}x{d}", .{ width, height });
    defer allocator.free(size_str);
    const fps_str = try std.fmt.allocPrint(allocator, "{d}", .{s.meta.fps});
    defer allocator.free(fps_str);

    var argv = std.ArrayList([]const u8).init(allocator);
    defer argv.deinit();

    try argv.appendSlice(&.{
        "ffmpeg",
        "-y",
        "-loglevel",
        "error",
        "-f",
        "rawvideo",
        "-pix_fmt",
        "rgba",
        "-s",
        size_str,
        "-r",
        fps_str,
        "-i",
        "pipe:0",
    });

    var audio_full_path: ?[]u8 = null;
    defer if (audio_full_path) |p| allocator.free(p);
    if (s.audio) |aud| {
        audio_full_path = try std.fs.path.join(allocator, &.{ opts.project_dir, aud.path });
        try argv.appendSlice(&.{ "-i", audio_full_path.? });
    }

    // Explicit BT.709 RGB->YUV conversion + VUI/container color tags so UI brand colors never shift
    try argv.appendSlice(&.{
        "-vf",
        "vflip,scale=out_color_matrix=bt709:out_range=tv,setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=tv",
        "-colorspace",
        "bt709",
        "-color_primaries",
        "bt709",
        "-color_trc",
        "bt709",
        "-color_range",
        "tv",
    });

    switch (opts.codec) {
        .h264 => {
            try argv.appendSlice(&.{
                "-c:v",      "libx264",
                "-preset",   "medium",
                "-crf",      "16",
                "-pix_fmt",  "yuv420p",
                "-movflags", "+faststart",
            });
        },
        .prores4444 => {
            try argv.appendSlice(&.{
                "-c:v",       "prores_ks",
                "-profile:v", "4",
                "-vendor",    "apl0",
                "-pix_fmt",   if (opts.transparent) "yuva444p10le" else "yuv444p10le",
            });
        },
    }

    if (s.audio != null) {
        try argv.appendSlice(&.{ "-c:a", "aac", "-b:a", "256k", "-shortest" });
    } else {
        try argv.append("-an");
    }

    try argv.append(opts.out_path);

    var child = std.process.Child.init(argv.items, allocator);
    child.stdin_behavior = .Pipe;
    child.stdout_behavior = .Inherit;
    child.stderr_behavior = .Inherit;

    try child.spawn();
    errdefer _ = child.kill() catch {};

    const stdin_file = child.stdin.?;
    var frame_idx: u64 = 0;
    while (frame_idx < total_frames) : (frame_idx += 1) {
        const t = timeline_mod.timeSecForFrame(frame_idx, s.meta.fps);
        const eval = timeline_mod.evaluate(s, t, frame_idx, plane_aspect);
        const out = pipeline.renderFrame(s, &eval, state_textures, opts.mode, quality, opts.transparent);
        pipeline.readbackRgba8(out.fbo, rgba_buf);
        try stdin_file.writeAll(rgba_buf);
    }

    stdin_file.close();
    child.stdin = null;

    const term = try child.wait();
    switch (term) {
        .Exited => |code| {
            if (code != 0) return error.FfmpegFailed;
        },
        else => return error.FfmpegTerminated,
    }

    return RenderSummary.init(
        width,
        height,
        total_frames,
        @as(f64, @floatFromInt(timer.read())) / 1_000_000.0,
        egl.caps.renderer,
    );
}
