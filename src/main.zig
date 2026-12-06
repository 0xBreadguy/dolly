const std = @import("std");
const kiln = @import("kiln");
const stage_mod = @import("project/stage.zig");
const sample_assets = @import("project/sample_assets.zig");
const render_4k = @import("export/render_4k.zig");
const pipe_mod = @import("renderer/pipeline.zig");
const gl_mod = @import("renderer/gl.zig");
const studio_app = @import("studio/app.zig");

const USAGE =
    \\dolly — 3D UI Cinema Stage & Deterministic 4K Renderer (v0.1)
    \\
    \\Usage:
    \\  dolly init <dir> [--preset macro_reveal|cinematic_orbit|focus_rack|hero_tilt]
    \\  dolly open <dir> [--verify-studio <out_dir>]
    \\  dolly render <dir> [--4k | --1080p | --size WxH] [--mode film|stage|passes]
    \\                     [--still <sec> | --frame <N>] [--taps <1..256>]
    \\                     [--codec h264|prores4444] [--transparent] [--out <path>]
    \\  dolly inspect <dir>
    \\
    \\Upcoming Milestone 3:
    \\  dolly mcp <dir>       (Semantic snapshot/act/seek/render/verify-cues MCP)
    \\  dolly capture <url>   (Scripted @4x Playwright state capture)
    \\
;

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    const stdout = std.io.getStdOut().writer();
    const stderr = std.io.getStdErr().writer();

    if (args.len < 2) {
        try stdout.writeAll(USAGE);
        return;
    }

    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "-h") or std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "help")) {
        try stdout.writeAll(USAGE);
        return;
    } else if (std.mem.eql(u8, cmd, "init")) {
        try cmdInit(allocator, args[2..], stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "open")) {
        try cmdOpen(allocator, args[2..], stderr);
    } else if (std.mem.eql(u8, cmd, "render")) {
        try cmdRender(allocator, args[2..], stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "inspect")) {
        try cmdInspect(allocator, args[2..], stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "mcp") or std.mem.eql(u8, cmd, "capture")) {
        try stderr.print("`dolly {s}` is scheduled for Milestone 3 (see ARCHITECTURE.md).\n", .{cmd});
        std.process.exit(2);
    } else {
        try stderr.print("Unknown command '{s}'.\n\n{s}", .{ cmd, USAGE });
        std.process.exit(1);
    }
}

fn cmdOpen(allocator: std.mem.Allocator, args: []const []const u8, stderr: anytype) !void {
    if (args.len < 1) {
        try stderr.writeAll("Usage: dolly open <dir> [--verify-studio <out_dir>]\n");
        std.process.exit(1);
    }
    const dir = args[0];
    var verify_out: ?[]const u8 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--verify-studio") and i + 1 < args.len) {
            i += 1;
            verify_out = args[i];
        } else {
            try stderr.print("Unknown flag '{s}' for `dolly open`.\n", .{args[i]});
            std.process.exit(1);
        }
    }

    if (verify_out) |out_dir| {
        try studio_app.verifyStudioHeadless(allocator, dir, out_dir);
    } else {
        try studio_app.runInteractive(allocator, dir);
    }
}

fn cmdInit(allocator: std.mem.Allocator, args: []const []const u8, stdout: anytype, stderr: anytype) !void {
    if (args.len < 1) {
        try stderr.writeAll("Usage: dolly init <dir> [--preset macro_reveal|cinematic_orbit|focus_rack|hero_tilt]\n");
        std.process.exit(1);
    }
    const dir = args[0];
    var preset: stage_mod.PresetKind = .macro_reveal;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--preset") and i + 1 < args.len) {
            i += 1;
            preset = try stage_mod.PresetKind.fromString(args[i]);
        } else {
            try stderr.print("Unknown flag '{s}' for `dolly init`.\n", .{args[i]});
            std.process.exit(1);
        }
    }

    const frames_dir = try std.fs.path.join(allocator, &.{ dir, "frames" });
    defer allocator.free(frames_dir);
    const out_dir = try std.fs.path.join(allocator, &.{ dir, "out" });
    defer allocator.free(out_dir);
    const stage_path = try std.fs.path.join(allocator, &.{ dir, "stage.json" });
    defer allocator.free(stage_path);

    try std.fs.cwd().makePath(frames_dir);
    try std.fs.cwd().makePath(out_dir);

    const project_name = std.fs.path.basename(dir);
    const s = stage_mod.makePreset(project_name, preset);
    try stage_mod.saveAtomic(allocator, stage_path, &s);
    try sample_assets.generateSampleFrames(allocator, frames_dir);

    try stdout.print("Initialized Dolly project in {s}\n", .{dir});
    try stdout.print("  stage:  {s} (preset={s})\n", .{ stage_path, @tagName(preset) });
    try stdout.print("  frames: {s}/01-studio.png, 02-command-palette.png (3840x2160 @4x)\n", .{frames_dir});
}

fn cmdRender(allocator: std.mem.Allocator, args: []const []const u8, stdout: anytype, stderr: anytype) !void {
    if (args.len < 1) {
        try stderr.writeAll("Usage: dolly render <dir> [--4k|--1080p|--size WxH] [--mode film|stage|passes] [--still <sec>] [--out <path>]\n");
        std.process.exit(1);
    }
    const dir = args[0];
    var width: ?u32 = null;
    var height: ?u32 = null;
    var mode: pipe_mod.RenderMode = .film;
    var dof_taps: u32 = 256;
    var still_sec: ?f64 = null;
    var still_frame: ?u64 = null;
    var codec: render_4k.VideoCodec = .h264;
    var transparent = false;
    var out_path_opt: ?[]const u8 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--4k")) {
            width = 3840;
            height = 2160;
        } else if (std.mem.eql(u8, arg, "--1080p")) {
            width = 1920;
            height = 1080;
        } else if (std.mem.eql(u8, arg, "--size") and i + 1 < args.len) {
            i += 1;
            var it = std.mem.splitScalar(u8, args[i], 'x');
            const ws = it.next() orelse return error.InvalidSize;
            const hs = it.next() orelse return error.InvalidSize;
            width = try std.fmt.parseInt(u32, ws, 10);
            height = try std.fmt.parseInt(u32, hs, 10);
        } else if (std.mem.eql(u8, arg, "--mode") and i + 1 < args.len) {
            i += 1;
            if (std.mem.eql(u8, args[i], "film")) {
                mode = .film;
            } else if (std.mem.eql(u8, args[i], "stage")) {
                mode = .stage;
            } else if (std.mem.eql(u8, args[i], "passes")) {
                mode = .passes;
            } else {
                try stderr.print("Invalid mode '{s}' (expected film, stage, or passes).\n", .{args[i]});
                std.process.exit(1);
            }
        } else if (std.mem.eql(u8, arg, "--still") and i + 1 < args.len) {
            i += 1;
            still_sec = try std.fmt.parseFloat(f64, args[i]);
        } else if (std.mem.eql(u8, arg, "--frame") and i + 1 < args.len) {
            i += 1;
            still_frame = try std.fmt.parseInt(u64, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--taps") and i + 1 < args.len) {
            i += 1;
            dof_taps = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--codec") and i + 1 < args.len) {
            i += 1;
            if (std.mem.eql(u8, args[i], "h264")) {
                codec = .h264;
            } else if (std.mem.eql(u8, args[i], "prores4444")) {
                codec = .prores4444;
            } else {
                try stderr.print("Invalid codec '{s}' (expected h264 or prores4444).\n", .{args[i]});
                std.process.exit(1);
            }
        } else if (std.mem.eql(u8, arg, "--transparent")) {
            transparent = true;
        } else if (std.mem.eql(u8, arg, "--out") and i + 1 < args.len) {
            i += 1;
            out_path_opt = args[i];
        } else {
            try stderr.print("Unknown flag '{s}' for `dolly render`.\n", .{arg});
            std.process.exit(1);
        }
    }

    var default_out: ?[]u8 = null;
    defer if (default_out) |p| allocator.free(p);
    const out_path = out_path_opt orelse blk: {
        const is_still = still_sec != null or still_frame != null;
        const fname = if (is_still)
            (switch (mode) {
                .film => "still.png",
                .stage => "stage.png",
                .passes => "passes.png",
            })
        else
            (if (codec == .prores4444) "film.mov" else "film.mp4");
        default_out = try std.fs.path.join(allocator, &.{ dir, "out", fname });
        break :blk default_out.?;
    };

    const summary = try render_4k.run(allocator, .{
        .project_dir = dir,
        .out_path = out_path,
        .width = width,
        .height = height,
        .mode = mode,
        .dof_taps = dof_taps,
        .still_sec = still_sec,
        .still_frame = still_frame,
        .codec = codec,
        .transparent = transparent,
    });

    const ms_per_frame = summary.elapsed_ms / @as(f64, @floatFromInt(@max(@as(u64, 1), summary.frames_rendered)));
    try stdout.print("Rendered {d} frame(s) @ {d}x{d} ({s}, {d}-tap DoF) -> {s}\n", .{
        summary.frames_rendered,
        summary.width,
        summary.height,
        @tagName(mode),
        dof_taps,
        out_path,
    });
    try stdout.print("  gpu:   {s}\n", .{summary.gpuRenderer()});
    try stdout.print("  time:  {d:.1} ms total ({d:.2} ms/frame)\n", .{ summary.elapsed_ms, ms_per_frame });
}

fn cmdInspect(allocator: std.mem.Allocator, args: []const []const u8, stdout: anytype, stderr: anytype) !void {
    if (args.len < 1) {
        try stderr.writeAll("Usage: dolly inspect <dir>\n");
        std.process.exit(1);
    }
    const stage_path = try std.fs.path.join(allocator, &.{ args[0], "stage.json" });
    defer allocator.free(stage_path);

    var loaded = try stage_mod.loadFromFile(allocator, stage_path);
    defer loaded.deinit();
    const s = loaded.stage();

    var egl = try kiln.headless.egl.EglHeadless.init(.{ .width = 16, .height = 16, .format = .rgba8 });
    defer egl.deinit();
    const caps = gl_mod.GlCaps.queryLive();

    try stdout.print("Dolly Stage: {s} (schema v{s})\n", .{ s.meta.name, s.schema_version });
    try stdout.print("  output:  {d}x{d} @ {d}fps ({d:.2}s = {d} frames)\n", .{
        s.meta.resolution[0],
        s.meta.resolution[1],
        s.meta.fps,
        s.meta.duration_sec,
        s.totalFrames(),
    });
    try stdout.print("  surface: {d}x{d} virtual px, layout={s}, peak={d:.2}x\n", .{
        s.surface.virtual_resolution[0],
        s.surface.virtual_resolution[1],
        s.surface.subpixel_layout,
        s.surface.subpixel_peak,
    });
    try stdout.print("  tracks:  {d} state(s), {d} keyframe(s), {d} cue(s)\n", .{
        s.states.len,
        s.keyframes.len,
        s.cues.len,
    });
    try stdout.print("  gpu:     {s} ({s}) | RGBA16F={} | aniso={d:.0}x | max_tex={d}\n", .{
        caps.renderer,
        caps.version,
        caps.has_color_buffer_float,
        caps.max_anisotropy,
        caps.max_texture_size,
    });
}
