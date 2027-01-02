const std = @import("std");
const build_options = @import("build_options");
const kiln = @import("kiln");
const stage_mod = @import("project/stage.zig");
const safe_fs = @import("project/safe_fs.zig");
const sample_assets = @import("project/sample_assets.zig");
const render_4k = @import("export/render_4k.zig");
const verify_cues = @import("export/verify_cues.zig");
const cut_sheet_mod = @import("export/cut_sheet.zig");
const otio = @import("export/otio.zig");
const deliver_mod = @import("export/deliver.zig");
const direct_mod = @import("project/direct.zig");
const diagnostics_mod = @import("project/diagnostics.zig");
const pipe_mod = @import("renderer/pipeline.zig");
const gl_mod = @import("renderer/gl.zig");
const studio_app = @import("studio/app.zig");
const studio_recorder = @import("studio/recorder.zig");
const mcp_server = @import("mcp/server.zig");
const capture_mod = @import("capture/capture.zig");
const agent_bridge = @import("agent/bridge.zig");
const audio_mixer = @import("audio/mixer.zig");
const audio_wav = @import("audio/wav.zig");

const USAGE =
    "dolly — 3D UI Cinema Stage & Deterministic 4K Renderer (v" ++ build_options.version ++ ")\n" ++
    \\
    \\Usage:
    \\  dolly init <dir> [--preset macro_reveal|cinematic_orbit|focus_rack|hero_tilt] [--scored]
    \\                   [--duration <sec, 2..600; scored 2..300>] [--fps 24|30|60]
    \\  dolly meta <dir> [--duration <sec>] [--fps 24|30|60] [--seed <N>] [--name <str>] [--json]
    \\  dolly capture <url|file.html> --dir <project_dir> [--scale 3|4] [--size WxH] [--script capture.json]
    \\                    [--clip <id>] [--fps 24|30|60] [--cursor] [--foley]
    \\                    [--clock virtual|realtime] [--clip-codec png|libx264rgb] [--wait-ms N] [--gpu]
    \\                    [--storage-state <json>] [--color-scheme light|dark] [--locale <tag>] [--timezone <tz>]
    \\                    [--transparent] [--object <id>] [--layer <id:sel[:z[:crop|rgba]]>] [--mask <sel[=#hex]>]
    \\  dolly retake <dir> [--url <url>] [--storage-state <json>] [--clip <id>] [--object <id>] [--gpu]
    \\  dolly card --text <str> --out <png> [--subtitle <str>] [--font sans|mono|serif|<css>]
    \\             [--color <#hex>] [--bg transparent|<#hex>] [--font-size <px>] [--size WxH] [--scale 3|4]
    \\             [--into <dir> [--id <obj_id>] [--at <sec>] [--duration <sec>]]
    \\  dolly direct <dir> [--script shots.json | --auto] [--bundle <dir> [--at <sec>]]
    \\               [--events <events.json>] [--out-stage <path>] [--dry-run]
    \\  dolly open <dir> [--verify-studio <out_dir>]
    \\                   [--record <script.json> --out <film.mp4> [--size WxH] [--dpr F] [--fps 24|30|60]
    \\                    [--codec h264|hevc10|prores4444] [--audio | --no-audio] [--log <mcp-log.jsonl>]]
    \\  dolly render <dir> [--4k | --1080p | --size WxH] [--mode film|stage|passes|sound|cut_sheet]
    \\                     [--still <sec> | --frame <N> | --frames <a..b>] [--taps <1..256>]
    \\                     [--codec h264|hevc10|prores4444|png-seq] [--transparent] [--stems]
    \\                     [--hdr sdr|pq|hlg] [--otio <path>] [--otio-file-urls]
    \\                     [--cache] [--cache-dir <path>] [--remux <existing_video>]
    \\                     [--cut-sheet <png>] [--cut-sheet-report <json>] [--manifest <path>]
    \\                     [--verify-cues | --no-verify-cues] [--publish-on-verify-fail] [--out <path>]
    \\                     [--stage-file <path>] [--progress]
    \\  dolly otio <dir> <video_path> [--out <path>] [--stems] [--master-audio <wav>]
    \\                     [--frames <a..b>] [--audio-range full|trimmed] [--file-urls] [--stage-file <path>]
    \\  dolly deliver <dir> --spec <deliverables.json> [--only <id1,id2>] [--json] [--dry-run]
    \\  dolly bounce <dir> [--stems] [--sound-sheet <png>] [--out <master.wav>]
    \\  dolly audio import <file> --into <dir> [--stem <id>] [--prompt "..."] [--tool "..."]
    \\                     [--seed <N>] [--take <id> [--activate]]
    \\  dolly verify-cues <dir> <media_path> [--frames <a..b>] [--out verify-cues.json]
    \\  dolly validate <dir> [--strict] [--json]
    \\  dolly doctor [--capture] [--json]
    \\  dolly mcp <dir> [--attach | --headless] [--gpu]
    \\  dolly inspect <dir> [--gpu] [--json]
    \\  dolly --version
    \\
    ;

pub fn main(init: std.process.Init) !void {
    // Before any GL context exists: deterministic shaders on Apple's Software Renderer.
    gl_mod.preferSyncSoftwareJit();
    safe_fs.setProcessIo(init.io);
    const allocator = init.gpa;
    const arena = init.arena.allocator();

    const raw_args = try init.minimal.args.toSlice(arena);
    const args = try arena.alloc([]const u8, raw_args.len);
    for (raw_args, 0..) |a, i| args[i] = a;

    var stdout_buf: [8192]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writerStreaming(init.io, &stdout_buf);
    const stdout = &stdout_w.interface;
    defer stdout.flush() catch {};

    var stderr_buf: [4096]u8 = undefined;
    var stderr_w = std.Io.File.stderr().writerStreaming(init.io, &stderr_buf);
    const stderr = &stderr_w.interface;
    defer stderr.flush() catch {};

    if (args.len < 2) {
        try stdout.writeAll(USAGE);
        return;
    }

    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "-h") or std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "help")) {
        try stdout.writeAll(USAGE);
        return;
    } else if (std.mem.eql(u8, cmd, "-V") or std.mem.eql(u8, cmd, "--version") or std.mem.eql(u8, cmd, "version")) {
        try stdout.print("dolly {s}\n", .{build_options.version});
        return;
    } else if (std.mem.eql(u8, cmd, "init")) {
        try cmdInit(allocator, args[2..], stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "meta")) {
        try cmdMeta(allocator, args[2..], stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "capture")) {
        try cmdCapture(allocator, args[2..], stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "retake")) {
        try cmdRetake(allocator, args[2..], stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "card")) {
        try cmdCard(allocator, args[2..], stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "direct")) {
        try cmdDirect(allocator, args[2..], stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "open")) {
        try cmdOpen(allocator, args[2..], stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "render")) {
        try cmdRender(allocator, args[2..], stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "otio")) {
        const summary = runOtioCli(allocator, args[2..]) catch |err| switch (err) {
            error.MissingAudioRangeMode => failExit(stderr, "For a subrange with audio, specify --audio-range full or trimmed.\n", .{}),
            else => failExit(stderr, "OTIO export failed ({s}). Usage: dolly otio <dir> <video_path> [--out <path>] [--stems] [--master-audio <wav>] [--frames <a..b>] [--audio-range full|trimmed] [--file-urls] [--stage-file <path>]\n", .{@errorName(err)}),
        };
        defer summary.deinit(allocator);
        try stdout.print("Exported {d} frames, {d} audio tracks and {d} markers -> {s}\n", .{ summary.frame_count, summary.audio_tracks, summary.marker_count, summary.out_path });
    } else if (std.mem.eql(u8, cmd, "deliver")) {
        try cmdDeliver(allocator, args[2..], stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "bounce")) {
        try cmdBounce(allocator, args[2..], stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "audio")) {
        try cmdAudio(allocator, args[2..], stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "verify-cues")) {
        try cmdVerifyCues(allocator, args[2..], stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "validate")) {
        try cmdValidate(allocator, args[2..], stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "doctor")) {
        try cmdDoctor(allocator, args[2..], stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "mcp")) {
        stdout.flush() catch {};
        stderr.flush() catch {};
        try cmdMcp(allocator, args[2..], stderr);
    } else if (std.mem.eql(u8, cmd, "inspect")) {
        try cmdInspect(allocator, args[2..], stdout, stderr);
    } else {
        failExit(stderr, "Unknown command '{s}'.\n\n{s}", .{ cmd, USAGE });
    }
}

fn failExit(stderr: *std.Io.Writer, comptime fmt: []const u8, args: anytype) noreturn {
    stderr.print(fmt, args) catch {};
    stderr.flush() catch {};
    std.process.exit(1);
}

fn cmdMcp(allocator: std.mem.Allocator, args: []const []const u8, stderr: *std.Io.Writer) !void {
    if (args.len < 1) failExit(stderr, "Usage: dolly mcp <dir> [--attach | --headless] [--gpu]\n", .{});
    const dir = args[0];
    var attach_mode: mcp_server.AttachMode = .auto;
    var headless_gpu = false;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--attach")) {
            if (attach_mode == .headless) failExit(stderr, "Cannot combine --attach and --headless.\n", .{});
            attach_mode = .attach;
        } else if (std.mem.eql(u8, args[i], "--headless")) {
            if (attach_mode == .attach) failExit(stderr, "Cannot combine --attach and --headless.\n", .{});
            attach_mode = .headless;
        } else if (std.mem.eql(u8, args[i], "--gpu")) {
            headless_gpu = true;
        } else {
            failExit(stderr, "Unknown flag '{s}' for `dolly mcp`.\n", .{args[i]});
        }
    }
    if (attach_mode == .attach and headless_gpu) {
        failExit(stderr, "Cannot combine --attach and --gpu (live Studio already uses its GPU).\n", .{});
    }

    var srv = mcp_server.McpServer.initWithOptions(allocator, dir, .{
        .attach_mode = attach_mode,
        .headless_gpu = headless_gpu,
    }) catch |err| {
        if (err == error.NoLiveStudioSocket) {
            failExit(stderr, "No live `dolly open` Studio window found for '{s}' (--attach requires a running Studio).\n", .{dir});
        }
        return err;
    };
    defer srv.deinit();
    try srv.runStdio();
}

fn cmdCapture(allocator: std.mem.Allocator, args: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    if (args.len < 1) {
        failExit(stderr, "Usage: dolly capture <url> --dir <project_dir> [--scale 3|4] [--size WxH] [--script capture.json] [--clip <id>] [--fps 24|30|60] [--cursor] [--foley] [--clock virtual|realtime] [--clip-codec png|libx264rgb] [--wait-ms N] [--gpu]\n", .{});
    }
    var opts = capture_mod.parseCliArgs(args) catch |err| {
        if (err == error.MissingFlagValue) {
            failExit(stderr, "Missing value for {s} in `dolly capture`.\n", .{args[args.len - 1]});
        }
        switch (err) {
            error.InvalidScale => failExit(stderr, "Invalid --scale: expected a whole number (3 or 4 recommended).\n", .{}),
            error.InvalidWaitMs => failExit(stderr, "Invalid --wait-ms: expected a whole number of milliseconds (digits only).\n", .{}),
            error.InvalidSize => failExit(stderr, "Invalid --size: expected WxH with non-zero whole numbers (e.g. 1280x720).\n", .{}),
            error.InvalidFps => failExit(stderr, "Invalid --fps: expected 24, 30, or 60.\n", .{}),
            error.InvalidClock => failExit(stderr, "Invalid --clock: expected 'virtual' or 'realtime'.\n", .{}),
            error.InvalidClipCodec => failExit(stderr, "Invalid --clip-codec: expected 'png' or 'libx264rgb'.\n", .{}),
            error.InvalidClipId => failExit(stderr, "Invalid --clip: expected a non-empty state ID.\n", .{}),
            else => {},
        }
        failExit(stderr, "Invalid `dolly capture` arguments: {s}\n", .{@errorName(err)});
    };
    // A live Studio's undo history can restore a stage that still references the starter frames,
    // so leave them on disk while one serves this project. The probe runs right before cleanup,
    // after the browser capture, so a Studio opened mid-capture counts too.
    opts.live_studio_probe = .{ .func = agent_bridge.liveStudioServing };

    const count = try capture_mod.run(allocator, opts);
    try stdout.print("Captured {d} state(s) from {s} @ {d}x{d} (@{d}x -> {d}x{d}px{s}) into {s}/frames\n", .{
        count,
        opts.url,
        opts.width,
        opts.height,
        opts.scale,
        opts.width * opts.scale,
        opts.height * opts.scale,
        if (opts.use_gpu) ", gpu" else "",
        opts.project_dir,
    });
}

fn cmdRetake(allocator: std.mem.Allocator, args: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    if (args.len < 1) {
        failExit(stderr, "Usage: dolly retake <dir> [--url <url>] [--storage-state <json>] [--clip <id>] [--object <id>] [--gpu]\n", .{});
    }
    const opts = capture_mod.parseRetakeArgs(args) catch |err| {
        failExit(stderr, "Invalid `dolly retake` arguments: {s}\n", .{@errorName(err)});
    };
    var summary = capture_mod.runRetake(allocator, opts) catch |err| switch (err) {
        error.NoCaptureMetadata => failExit(stderr, "No saved capture metadata in '{s}/stage.json'. Run `dolly capture` first.\n", .{opts.project_dir}),
        else => return err,
    };
    defer summary.deinit(allocator);

    try stdout.print("Retook {d} state(s) into {s}/frames\n", .{ summary.captured, opts.project_dir });
    if (summary.missing_selectors.len > 0) {
        try stderr.writeAll("warning: missing selector(s) during retake:");
        for (summary.missing_selectors, 0..) |sel, idx| {
            try stderr.print("{s}{s}", .{ if (idx == 0) " " else ", ", sel });
        }
        try stderr.writeByte('\n');
        try stderr.flush();
    }
}

fn cmdCard(allocator: std.mem.Allocator, args: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    if (args.len < 1) {
        failExit(stderr, "Usage: dolly card --text <str> --out <png> [--subtitle <str>] [--font sans|mono|serif|<css>] [--color <#hex>] [--bg transparent|<#hex>] [--font-size <px>] [--size WxH] [--scale 3|4] [--into <dir> [--id <obj_id>] [--at <sec>] [--duration <sec>]]\n", .{});
    }
    const opts = capture_mod.parseCardArgs(args) catch |err| {
        failExit(stderr, "Invalid `dolly card` arguments: {s}\n", .{@errorName(err)});
    };
    try capture_mod.runCard(allocator, opts);
    try stdout.print("Rendered card ({d}x{d} @{d}x) -> {s}", .{ opts.width, opts.height, opts.scale, opts.out });
    if (opts.into) |dir| {
        try stdout.print(" (wired screen plate '{s}' into {s}/stage.json @ {d:.2}s..{d:.2}s)", .{ opts.id, dir, opts.at, opts.at + opts.duration });
    }
    try stdout.writeByte('\n');
}

fn cmdDirect(allocator: std.mem.Allocator, args: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    if (args.len < 1) {
        failExit(stderr, "Usage: dolly direct <dir> [--script shots.json | --auto] [--bundle <dir> [--at <sec>]] [--events <events.json>] [--out-stage <path>] [--dry-run]\n", .{});
    }
    var opts = direct_mod.parseCliArgs(args) catch |err| {
        failExit(stderr, "Invalid `dolly direct` arguments: {s}\n", .{@errorName(err)});
    };
    var diag = direct_mod.Diagnostics{};
    opts.diag = &diag;
    var res = direct_mod.runDirect(allocator, opts) catch |err| {
        if (diag.len > 0) {
            failExit(stderr, "dolly direct failed: {s}\n", .{diag.message()});
        }
        failExit(stderr, "dolly direct failed: {s}\n", .{@errorName(err)});
    };
    defer res.deinit();

    for (res.warnings) |w| {
        try stderr.print("warning: {s}\n", .{w});
    }
    if (res.warnings.len > 0) try stderr.flush();

    if (opts.dry_run) {
        try stdout.writeAll(res.stage_json);
        if (res.stage_json.len == 0 or res.stage_json[res.stage_json.len - 1] != '\n') try stdout.writeByte('\n');
        return;
    }
    if (res.imported_clip) |cid| {
        try stdout.print("Imported Capture Bundle clip '{s}' into {s}\n", .{ cid, res.stage_path });
    }
    if (res.shots > 0 or res.keyframes > 0) {
        try stdout.print("Compiled {d} shot(s) -> {d} camera keyframe(s), {d} object keyframe(s) in {s}\n", .{
            res.shots,
            res.keyframes,
            res.object_keyframes,
            res.stage_path,
        });
    }
}

fn cmdDeliver(allocator: std.mem.Allocator, args: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    if (args.len < 1) {
        failExit(stderr, "Usage: dolly deliver <dir> --spec <deliverables.json> [--only <id1,id2>] [--json] [--dry-run]\n", .{});
    }
    const opts = deliver_mod.parseCliArgs(args) catch |err| {
        failExit(stderr, "Invalid `dolly deliver` arguments: {s}\n", .{@errorName(err)});
    };
    var summary = deliver_mod.runDeliver(allocator, opts) catch |err| switch (err) {
        error.OutputPathCollision => failExit(stderr, "dolly deliver aborted: two or more target outputs/reports collide.\n", .{}),
        else => return err,
    };
    defer summary.deinit();
    try summary.write(stdout, opts.json);
    try stdout.flush();
    if (!summary.ok) std.process.exit(1);
}

fn cmdValidate(allocator: std.mem.Allocator, args: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    if (args.len < 1) {
        failExit(stderr, "Usage: dolly validate <dir> [--strict] [--json]\n", .{});
    }
    const dir = args[0];
    var opts = diagnostics_mod.ValidateOptions{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--strict")) {
            opts.strict = true;
        } else if (std.mem.eql(u8, args[i], "--json")) {
            opts.json = true;
        } else {
            failExit(stderr, "Unknown flag '{s}' for `dolly validate`.\n", .{args[i]});
        }
    }
    const ok = try diagnostics_mod.runValidate(allocator, dir, opts, stdout);
    try stdout.flush();
    if (!ok) std.process.exit(1);
}

fn cmdDoctor(allocator: std.mem.Allocator, args: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    var opts = diagnostics_mod.DoctorOptions{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--capture")) {
            opts.check_capture = true;
        } else if (std.mem.eql(u8, args[i], "--json")) {
            opts.json = true;
        } else {
            failExit(stderr, "Unknown flag '{s}' for `dolly doctor`.\n", .{args[i]});
        }
    }
    const ok = try diagnostics_mod.runDoctor(allocator, opts, stdout);
    try stdout.flush();
    if (!ok) std.process.exit(1);
}

fn cmdVerifyCues(allocator: std.mem.Allocator, args: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    if (args.len < 2) {
        failExit(stderr, "Usage: dolly verify-cues <dir> <media_path> [--frames <a..b>] [--out verify-cues.json]\n", .{});
    }
    const dir = args[0];
    const media_path = args[1];
    var out_json: ?[]const u8 = null;
    var frame_range: ?render_4k.FrameRange = null;

    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--out")) {
            out_json = flagValue(args, &i, "verify-cues", stderr);
        } else if (std.mem.eql(u8, args[i], "--frames")) {
            const v = flagValue(args, &i, "verify-cues", stderr);
            frame_range = render_4k.parseFrameRange(v) catch
                failExit(stderr, "Invalid --frames '{s}': expected a..b (half-open), a..=b (inclusive), a.., or ..b.\n", .{v});
        } else {
            failExit(stderr, "Unknown flag '{s}' for `dolly verify-cues`.\n", .{args[i]});
        }
    }

    const stage_path = try std.Io.Dir.path.join(allocator, &.{ dir, "stage.json" });
    defer allocator.free(stage_path);
    var loaded = try stage_mod.loadFromFile(allocator, stage_path);
    defer loaded.deinit();

    var report = if (frame_range != null) blk: {
        const vr = render_4k.resolveFrameRange(frame_range, loaded.stage().totalFrames()) catch
            failExit(stderr, "Invalid --frames range for this stage's total frame count.\n", .{});
        break :blk try verify_cues.verifyMediaRange(allocator, loaded.stage(), media_path, vr.start, vr.end);
    } else try verify_cues.verifyMedia(allocator, loaded.stage(), media_path);
    defer report.deinit(allocator);

    if (out_json) |p| {
        try report.saveAtomic(allocator, p);
    }

    try report.writeJson(stdout);
    try stdout.writeByte('\n');
    try stdout.flush();
    if (!report.ok) std.process.exit(1);
}

fn cmdOpen(allocator: std.mem.Allocator, args: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    if (args.len < 1) {
        failExit(stderr, "Usage: dolly open <dir> [--verify-studio <out_dir>] [--record <script.json> --out <film.mp4> ...]\n", .{});
    }
    const dir = args[0];
    var verify_out: ?[]const u8 = null;
    var record_script: ?[]const u8 = null;
    var record_out: ?[]const u8 = null;
    var record_log: ?[]const u8 = null;
    var record_w: ?u32 = null;
    var record_h: ?u32 = null;
    var record_dpr: ?f32 = null;
    var record_fps: ?u32 = null;
    var record_codec: render_4k.VideoCodec = .h264;
    var record_audio: ?bool = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--verify-studio") and i + 1 < args.len) {
            i += 1;
            verify_out = args[i];
        } else if (std.mem.eql(u8, args[i], "--record") and i + 1 < args.len) {
            i += 1;
            record_script = args[i];
        } else if (std.mem.eql(u8, args[i], "--out") and i + 1 < args.len) {
            i += 1;
            record_out = args[i];
        } else if (std.mem.eql(u8, args[i], "--log") and i + 1 < args.len) {
            i += 1;
            record_log = args[i];
        } else if (std.mem.eql(u8, args[i], "--size") and i + 1 < args.len) {
            i += 1;
            var it = std.mem.splitScalar(u8, args[i], 'x');
            const ws = it.next() orelse failExit(stderr, "Invalid --size '{s}'.\n", .{args[i]});
            const hs = it.next() orelse failExit(stderr, "Invalid --size '{s}'.\n", .{args[i]});
            record_w = std.fmt.parseInt(u32, ws, 10) catch failExit(stderr, "Invalid --size '{s}'.\n", .{args[i]});
            record_h = std.fmt.parseInt(u32, hs, 10) catch failExit(stderr, "Invalid --size '{s}'.\n", .{args[i]});
        } else if (std.mem.eql(u8, args[i], "--dpr") and i + 1 < args.len) {
            i += 1;
            record_dpr = std.fmt.parseFloat(f32, args[i]) catch failExit(stderr, "Invalid --dpr '{s}'.\n", .{args[i]});
        } else if (std.mem.eql(u8, args[i], "--fps") and i + 1 < args.len) {
            i += 1;
            record_fps = std.fmt.parseInt(u32, args[i], 10) catch failExit(stderr, "Invalid --fps '{s}'.\n", .{args[i]});
        } else if (std.mem.eql(u8, args[i], "--codec") and i + 1 < args.len) {
            i += 1;
            if (std.mem.eql(u8, args[i], "h264")) {
                record_codec = .h264;
            } else if (std.mem.eql(u8, args[i], "hevc10")) {
                record_codec = .hevc10;
            } else if (std.mem.eql(u8, args[i], "prores4444")) {
                record_codec = .prores4444;
            } else {
                failExit(stderr, "Invalid --codec '{s}' for `dolly open --record` (expected h264, hevc10, or prores4444).\n", .{args[i]});
            }
        } else if (std.mem.eql(u8, args[i], "--audio")) {
            record_audio = true;
        } else if (std.mem.eql(u8, args[i], "--no-audio")) {
            record_audio = false;
        } else {
            failExit(stderr, "Unknown flag '{s}' for `dolly open`.\n", .{args[i]});
        }
    }

    if (verify_out != null and record_script != null) {
        failExit(stderr, "Cannot combine --verify-studio and --record.\n", .{});
    }
    // Checked before the desktop window or `--verify-studio` starts (v0.2.0 rejected a stray `--out` too).
    if (studio_recorder.strayRecordOnlyFlag(args[1..])) |f| {
        failExit(stderr, "{s} only works with `dolly open <dir> --record <script.json> --out <film.mp4>`.\n", .{f});
    }

    if (record_script) |script_path| {
        const out_path = record_out orelse failExit(stderr, "`dolly open --record` requires --out <film.mp4>.\n", .{});
        var failure: studio_recorder.RecordFailure = .{};
        const summary = studio_recorder.run(allocator, .{
            .project_dir = dir,
            .script_path = script_path,
            .out_path = out_path,
            .width = record_w,
            .height = record_h,
            .dpr = record_dpr,
            .fps = record_fps,
            .codec = record_codec,
            .audio = record_audio,
            .log_path = record_log,
            .failure = &failure,
        }) catch |err| {
            // Nothing was published and the project's stage.json was never written.
            const reason = if (failure.len > 0) failure.message() else @errorName(err);
            if (err == error.Interrupted) {
                stderr.print("Recording interrupted; {s} was left untouched.\n", .{out_path}) catch {};
            } else {
                stderr.print("Recording failed ({s}): {s}\n", .{ @errorName(err), reason }) catch {};
            }
            if (failure.partialLog().len > 0) {
                stderr.print("The MCP calls made before it stopped are in {s}\n", .{failure.partialLog()}) catch {};
            }
            stderr.flush() catch {};
            std.process.exit(if (err == error.Interrupted) studio_recorder.interruptExitCode() else 1);
        };
        try stdout.print("Recorded Studio session -> {s} ({d}x{d} @ {d}fps, {d} frames, {d} MCP call(s), {d} human event(s), {s}, {d:.1} ms)\n", .{
            out_path,
            summary.width,
            summary.height,
            summary.fps,
            summary.frames_recorded,
            summary.mcp_calls,
            summary.human_events,
            @tagName(summary.readback_path),
            summary.elapsed_ms,
        });
        return;
    }

    if (verify_out) |out_dir| {
        try studio_app.verifyStudioHeadless(allocator, dir, out_dir);
    } else {
        try studio_app.runInteractive(allocator, dir);
    }
}

/// Returns the value after a value-taking flag, or exits with "Missing value for --flag" instead of
/// letting the flag fall through to "Unknown flag".
fn flagValue(args: []const []const u8, i: *usize, cmd: []const u8, stderr: *std.Io.Writer) []const u8 {
    if (i.* + 1 >= args.len) failExit(stderr, "Missing value for {s} in `dolly {s}`.\n", .{ args[i.*], cmd });
    i.* += 1;
    return args[i.*];
}

fn parseFpsArg(value: []const u8, stderr: *std.Io.Writer) u32 {
    const f = stage_mod.parseStrictUnsigned(u32, value) orelse failExit(stderr, "Invalid --fps '{s}': must be 24, 30, or 60.\n", .{value});
    return stage_mod.validateFps(f) catch failExit(stderr, "Invalid --fps '{s}': must be 24, 30, or 60.\n", .{value});
}

fn cmdInit(allocator: std.mem.Allocator, args: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    if (args.len < 1) {
        failExit(stderr, "Usage: dolly init <dir> [--preset macro_reveal|cinematic_orbit|focus_rack|hero_tilt] [--scored] [--duration <sec>] [--fps 24|30|60]\n", .{});
    }
    const dir = args[0];
    var preset: stage_mod.PresetKind = .macro_reveal;
    var scored = false;
    var duration_sec: ?f64 = null;
    var fps: ?u32 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--preset")) {
            const v = flagValue(args, &i, "init", stderr);
            preset = stage_mod.PresetKind.fromString(v) catch
                failExit(stderr, "Invalid --preset '{s}' (expected macro_reveal, cinematic_orbit, focus_rack, or hero_tilt).\n", .{v});
        } else if (std.mem.eql(u8, arg, "--scored")) {
            scored = true;
        } else if (std.mem.eql(u8, arg, "--duration")) {
            const v = flagValue(args, &i, "init", stderr);
            const d = stage_mod.parseStrictDecimal(v) orelse failExit(stderr, "Invalid --duration '{s}': expected seconds as a plain decimal (e.g. 6 or 7.5).\n", .{v});
            duration_sec = d;
        } else if (std.mem.eql(u8, arg, "--fps")) {
            fps = parseFpsArg(flagValue(args, &i, "init", stderr), stderr);
        } else {
            failExit(stderr, "Unknown flag '{s}' for `dolly init`.\n", .{arg});
        }
    }
    // Checked after parsing because `--scored` may come after `--duration`.
    if (duration_sec) |d| {
        stage_mod.validateInitDuration(d, scored) catch |err| switch (err) {
            error.ScoredDurationTooLong => failExit(stderr, "Invalid --duration '{d}': scored starters support up to {d} seconds (the soundtrack is bounced in memory). Use a shorter --duration or drop --scored.\n", .{
                d,
                stage_mod.MAX_SCORED_INIT_DURATION_SEC,
            }),
            else => failExit(stderr, "Invalid --duration '{d}': must be between {d} and {d} seconds.\n", .{
                d,
                stage_mod.MIN_INIT_DURATION_SEC,
                stage_mod.MAX_DURATION_SEC,
            }),
        };
    }

    const frames_dir = try std.Io.Dir.path.join(allocator, &.{ dir, "frames" });
    defer allocator.free(frames_dir);
    const out_dir = try std.Io.Dir.path.join(allocator, &.{ dir, "out" });
    defer allocator.free(out_dir);
    const stage_path = try std.Io.Dir.path.join(allocator, &.{ dir, "stage.json" });
    defer allocator.free(stage_path);

    try safe_fs.ensureDirPath(frames_dir);
    try safe_fs.ensureDirPath(out_dir);

    const project_name = std.Io.Dir.path.basename(dir);
    var built = try stage_mod.makePresetWithOptions(allocator, project_name, preset, scored, duration_sec, fps);
    defer built.deinit();
    try stage_mod.saveAtomic(allocator, stage_path, &built.stage);
    try sample_assets.generateSampleFrames(allocator, frames_dir);

    try stdout.print("Initialized Dolly project in {s}\n", .{dir});
    try stdout.print("  stage:  {s} (preset={s}, duration={d:.2}s @ {d}fps, schema=v{s}{s})\n", .{
        stage_path,
        @tagName(preset),
        built.stage.meta.duration_sec,
        built.stage.meta.fps,
        built.stage.schema_version,
        if (scored) ", scored" else "",
    });
    try stdout.print("  frames: {s}/01-studio.png, 02-command-palette.png (3840x2160 @4x)\n", .{frames_dir});
}

fn cmdMeta(allocator: std.mem.Allocator, args: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    if (args.len < 1) {
        failExit(stderr, "Usage: dolly meta <dir> [--duration <sec>] [--fps 24|30|60] [--seed <N>] [--name <str>] [--json]\n", .{});
    }
    const dir = args[0];
    var duration_sec: ?f64 = null;
    var fps: ?u32 = null;
    var seed: ?u32 = null;
    var name: ?[]const u8 = null;
    var json_out = false;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--duration")) {
            const v = flagValue(args, &i, "meta", stderr);
            const d = stage_mod.parseStrictDecimal(v) orelse failExit(stderr, "Invalid --duration '{s}': expected seconds as a plain decimal (e.g. 6 or 7.5).\n", .{v});
            stage_mod.validateDuration(d) catch failExit(stderr, "Invalid --duration '{s}': must be in (0, {d}] seconds.\n", .{ v, stage_mod.MAX_DURATION_SEC });
            duration_sec = d;
        } else if (std.mem.eql(u8, arg, "--fps")) {
            fps = parseFpsArg(flagValue(args, &i, "meta", stderr), stderr);
        } else if (std.mem.eql(u8, arg, "--seed")) {
            const v = flagValue(args, &i, "meta", stderr);
            seed = stage_mod.parseStrictUnsigned(u32, v) orelse failExit(stderr, "Invalid --seed '{s}': expected a whole number from 0 to 4294967295.\n", .{v});
        } else if (std.mem.eql(u8, arg, "--name")) {
            const v = flagValue(args, &i, "meta", stderr);
            if (v.len == 0) failExit(stderr, "Invalid --name: must be non-empty.\n", .{});
            name = v;
        } else if (std.mem.eql(u8, arg, "--json")) {
            json_out = true;
        } else {
            failExit(stderr, "Unknown flag '{s}' for `dolly meta`.\n", .{arg});
        }
    }

    const stage_path = try std.Io.Dir.path.join(allocator, &.{ dir, "stage.json" });
    defer allocator.free(stage_path);
    var loaded = stage_mod.loadFromFile(allocator, stage_path) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => failExit(stderr, "No Dolly project at '{s}' ({s} not found). Run `dolly init {s}` first.\n", .{ dir, stage_path, dir }),
        else => return err,
    };
    defer loaded.deinit();

    // Only write when a value actually changes, so a no-op leaves stage.json byte-identical (and an
    // older schema version untouched).
    var s = loaded.stage().*;
    const changed = stage_mod.applyMetaEdit(&s, .{ .duration_sec = duration_sec, .fps = fps, .seed = seed, .name = name });
    if (changed) {
        try stage_mod.saveAtomic(allocator, stage_path, &s);
    }

    if (json_out) {
        try diagnostics_mod.writeMetaJson(&s, changed, stdout);
        return;
    }

    // A new fps moves the frame grid too, so it can strand items just like a new duration.
    if (duration_sec != null or fps != null) {
        const past = stage_mod.pastEnd(&s, s.meta.duration_sec, s.meta.fps);
        if (past.any()) {
            try stderr.print("warning: duration {d:.2}s at {d} fps leaves", .{ s.meta.duration_sec, s.meta.fps });
            var sep: []const u8 = " ";
            if (past.keyframes > 0) {
                try stderr.print("{s}{d} keyframe(s)", .{ sep, past.keyframes });
                sep = ", ";
            }
            if (past.states > 0) {
                try stderr.print("{s}{d} state(s)", .{ sep, past.states });
                sep = ", ";
            }
            if (past.cues > 0) {
                try stderr.print("{s}{d} cue(s)", .{ sep, past.cues });
                sep = ", ";
            }
            if (past.stem_ends > 0) {
                try stderr.print("{s}{d} stem envelope(s)", .{ sep, past.stem_ends });
            }
            try stderr.writeAll(" past the end. They are kept but will not play; retime them or extend --duration.\n");
            try stderr.flush();
        }
    }

    try stdout.print("Meta ({s}): name={s} duration={d:.2}s fps={d} resolution={d}x{d} seed={d}{s}\n", .{
        stage_path,
        s.meta.name,
        s.meta.duration_sec,
        s.meta.fps,
        s.meta.resolution[0],
        s.meta.resolution[1],
        s.meta.seed,
        if (changed) "" else " (unchanged)",
    });
}

fn cmdBounce(allocator: std.mem.Allocator, args: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    if (args.len < 1) {
        failExit(stderr, "Usage: dolly bounce <dir> [--stems] [--sound-sheet <png>] [--out <master.wav>]\n", .{});
    }
    const dir = args[0];
    var write_stems = false;
    var out_wav: ?[]const u8 = null;
    var sheet_png: ?[]const u8 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--stems")) {
            write_stems = true;
        } else if (std.mem.eql(u8, args[i], "--out") and i + 1 < args.len) {
            i += 1;
            out_wav = args[i];
        } else if (std.mem.eql(u8, args[i], "--sound-sheet") and i + 1 < args.len) {
            i += 1;
            sheet_png = args[i];
        } else {
            failExit(stderr, "Unknown flag '{s}' for `dolly bounce`.\n", .{args[i]});
        }
    }

    const stage_path = try std.Io.Dir.path.join(allocator, &.{ dir, "stage.json" });
    defer allocator.free(stage_path);
    var loaded = try stage_mod.loadFromFile(allocator, stage_path);
    defer loaded.deinit();
    const s = loaded.stage();

    const audio_out_dir = try std.Io.Dir.path.join(allocator, &.{ dir, "out", "audio" });
    defer allocator.free(audio_out_dir);
    const prev_rep = try std.Io.Dir.path.join(allocator, &.{ audio_out_dir, "report.json" });
    defer allocator.free(prev_rep);

    var timer = safe_fs.Timer.start();
    var bounced = try audio_mixer.bounce(allocator, s, dir, null, prev_rep);
    defer bounced.deinit(allocator);
    const master_path = try audio_mixer.writeBounceOutputs(allocator, &bounced, audio_out_dir, out_wav, write_stems);
    defer allocator.free(master_path);

    if (sheet_png) |sp| {
        try audio_mixer.renderSoundSheet(allocator, s, &bounced, sp);
    }
    const elapsed_ms = timer.readMs();

    try stdout.print("Bounced {d} samples ({d:.2}s @ 48 kHz f32) -> {s}\n", .{
        bounced.master.frames,
        bounced.report.duration_sec,
        master_path,
    });
    try stdout.print("  loudness: {d:.2} LUFS | TP {d:.2} dBTP | LRA {d:.1} LU | sha256={s}\n", .{
        bounced.report.master.integrated_lufs,
        bounced.report.master.true_peak_dbtp,
        bounced.report.master.lra_lu,
        bounced.report.master_sha256[0..12],
    });
    try stdout.print("  report:   {s}/report.json ({d:.1} ms)\n", .{ audio_out_dir, elapsed_ms });
    if (bounced.report.lint_flags.len > 0) {
        try stdout.writeAll("  lint:    ");
        for (bounced.report.lint_flags, 0..) |flag, fi| {
            try stdout.print("{s}{s}", .{ if (fi == 0) " " else ", ", flag });
        }
        try stdout.writeByte('\n');
    }
    if (sheet_png) |sp| {
        try stdout.print("  sheet:    {s}\n", .{sp});
    }
}

fn cmdAudio(allocator: std.mem.Allocator, args: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    if (args.len < 2 or !std.mem.eql(u8, args[0], "import")) {
        failExit(stderr, "Usage: dolly audio import <file> --into <dir> [--stem <id>] [--prompt \"...\"] [--tool \"...\"] [--seed <N>] [--take <id> [--activate]]\n", .{});
    }
    const src_file = args[1];
    var project_dir: ?[]const u8 = null;
    var stem_id: ?[]const u8 = null;
    var prompt_txt: ?[]const u8 = null;
    var tool_name: ?[]const u8 = null;
    var seed_val: ?u64 = null;
    var take_id: ?[]const u8 = null;
    var activate = false;

    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--into") or std.mem.eql(u8, args[i], "--dir")) {
            project_dir = flagValue(args, &i, "audio import", stderr);
        } else if (std.mem.eql(u8, args[i], "--stem")) {
            stem_id = flagValue(args, &i, "audio import", stderr);
        } else if (std.mem.eql(u8, args[i], "--prompt")) {
            prompt_txt = flagValue(args, &i, "audio import", stderr);
        } else if (std.mem.eql(u8, args[i], "--tool")) {
            tool_name = flagValue(args, &i, "audio import", stderr);
        } else if (std.mem.eql(u8, args[i], "--seed")) {
            const v = flagValue(args, &i, "audio import", stderr);
            seed_val = stage_mod.parseStrictUnsigned(u64, v) orelse
                failExit(stderr, "Invalid --seed '{s}': expected a non-negative integer.\n", .{v});
        } else if (std.mem.eql(u8, args[i], "--take")) {
            take_id = flagValue(args, &i, "audio import", stderr);
        } else if (std.mem.eql(u8, args[i], "--activate")) {
            activate = true;
        } else {
            failExit(stderr, "Unknown flag '{s}' for `dolly audio import`.\n", .{args[i]});
        }
    }
    const dir = project_dir orelse {
        failExit(stderr, "Missing --into <dir> for `dolly audio import`.\n", .{});
    };
    if (activate and take_id == null) {
        failExit(stderr, "`--activate` requires `--take <id>` in `dolly audio import`.\n", .{});
    }
    if (take_id != null and stem_id == null) {
        failExit(stderr, "`--take <id>` requires `--stem <existing_stem_id>` in `dolly audio import`.\n", .{});
    }

    var res = audio_mixer.importAudioIntoProject(allocator, .{
        .src_file = src_file,
        .project_dir = dir,
        .stem_id = stem_id,
        .prompt = prompt_txt,
        .tool = tool_name,
        .seed = seed_val,
        .take_id = take_id,
        .activate = activate,
    }) catch |err| switch (err) {
        error.InvalidStemId => failExit(stderr, "Invalid stem id: must be a single path segment without '/', '\\', or '..'.\n", .{}),
        error.InvalidTakeId => failExit(stderr, "Invalid take id: must be a single path segment without '/', '\\', or '..'.\n", .{}),
        error.StemNotFound => failExit(stderr, "Stem '{s}' not found in {s}/stage.json; import the base stem first.\n", .{ stem_id orelse "", dir }),
        error.StemNotWav => failExit(stderr, "Stem '{s}' is not a wav stem and cannot hold audio takes.\n", .{stem_id orelse ""}),
        error.TooManyAudioTakes => failExit(stderr, "Stem '{s}' already has 8 takes (maximum allowed).\n", .{stem_id orelse ""}),
        else => return err,
    };
    defer res.deinit(allocator);

    if (res.take_id) |tid| {
        try stdout.print("Imported 48 kHz f32 WAV take '{s}' on stem '{s}'{s} -> {s} (sha256={s})\n", .{
            tid,
            res.stem_id,
            if (res.activated) " (active)" else "",
            res.dst_wav,
            res.sha256_hex[0..12],
        });
    } else {
        try stdout.print("Imported 48 kHz f32 WAV stem '{s}' -> {s} (sha256={s})\n", .{
            res.stem_id,
            res.dst_wav,
            res.sha256_hex[0..12],
        });
    }
}

pub fn runOtioCli(allocator: std.mem.Allocator, args: []const []const u8) !otio.OtioSummary {
    if (args.len < 2 or std.mem.startsWith(u8, args[0], "--") or std.mem.startsWith(u8, args[1], "--")) return error.MissingArgument;
    const dir = args[0];
    const video = args[1];
    var opts = otio.OtioOptions{ .video_path = video, .out_path = "" };
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--stems")) {
            opts.include_stems = true;
        } else if (std.mem.eql(u8, arg, "--file-urls")) {
            opts.use_file_urls = true;
        } else {
            i += 1;
            if (i == args.len or args[i].len == 0 or std.mem.startsWith(u8, args[i], "--")) return error.MissingFlagValue;
            const value = args[i];
            if (std.mem.eql(u8, arg, "--out")) {
                opts.out_path = value;
            } else if (std.mem.eql(u8, arg, "--stage-file")) {
                opts.stage_path = value;
            } else if (std.mem.eql(u8, arg, "--master-audio")) {
                opts.master_audio_path = value;
            } else if (std.mem.eql(u8, arg, "--frames")) {
                opts.frame_range = try render_4k.parseFrameRange(value);
            } else if (std.mem.eql(u8, arg, "--audio-range")) {
                opts.audio_range_mode = if (std.mem.eql(u8, value, "full")) .full_timeline else if (std.mem.eql(u8, value, "trimmed")) .trimmed_to_range else return error.InvalidAudioRange;
            } else return error.UnknownFlag;
        }
    }
    const paths = std.Io.Dir.path;
    const default_stage = try paths.join(allocator, &.{ dir, "stage.json" });
    defer allocator.free(default_stage);
    var loaded = try stage_mod.loadFromFile(allocator, opts.stage_path orelse default_stage);
    defer loaded.deinit();
    const default_out = try std.fmt.allocPrint(allocator, "{s}.otio", .{video[0 .. video.len - paths.extension(video).len]});
    defer allocator.free(default_out);
    if (opts.out_path.len == 0) opts.out_path = default_out;
    return otio.exportOtio(allocator, dir, loaded.stage(), opts);
}

fn cmdRender(allocator: std.mem.Allocator, args: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    if (args.len < 1) {
        failExit(stderr, "Usage: dolly render <dir> [--4k|--1080p|--size WxH] [--mode film|stage|passes|sound|cut_sheet] [--still <sec>|--frame <N>|--frames <a..b>] [--taps <1..256>] [--codec h264|hevc10|prores4444|png-seq] [--transparent] [--stems] [--hdr sdr|pq|hlg] [--otio <path>] [--otio-file-urls] [--cache] [--cache-dir <path>] [--remux <existing_video>] [--cut-sheet <png>] [--cut-sheet-report <json>] [--manifest <path>] [--verify-cues|--no-verify-cues] [--publish-on-verify-fail] [--out <path>] [--stage-file <path>] [--progress]\n", .{});
    }
    const dir = args[0];
    var width: ?u32 = null;
    var height: ?u32 = null;
    var mode: pipe_mod.RenderMode = .film;
    var sound_sheet_mode = false;
    var cut_sheet_mode = false;
    var cut_sheet_out: ?[]const u8 = null;
    var cut_sheet_report: ?[]const u8 = null;
    var manifest_path: ?[]const u8 = null;
    var hdr_transfer: ?stage_mod.HdrTransfer = null;
    var otio_path: ?[]const u8 = null;
    var otio_file_urls = false;
    var dof_taps: u32 = 256;
    var still_sec: ?f64 = null;
    var still_frame: ?u64 = null;
    var frame_range: ?render_4k.FrameRange = null;
    var codec: render_4k.VideoCodec = .h264;
    var transparent = false;
    var write_stems = false;
    var use_cache = false;
    var cache_dir: ?[]const u8 = null;
    var remux_src: ?[]const u8 = null;
    var verify_override: ?bool = null;
    var publish_on_verify_fail = false;
    var out_path_opt: ?[]const u8 = null;
    var stage_file: ?[]const u8 = null;
    var report_progress = false;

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
            } else if (std.mem.eql(u8, args[i], "sound")) {
                sound_sheet_mode = true;
            } else if (std.mem.eql(u8, args[i], "cut_sheet")) {
                cut_sheet_mode = true;
            } else {
                failExit(stderr, "Invalid mode '{s}' (expected film, stage, passes, sound, or cut_sheet).\n", .{args[i]});
            }
        } else if (std.mem.eql(u8, arg, "--cut-sheet")) {
            cut_sheet_mode = true;
            cut_sheet_out = flagValue(args, &i, "render", stderr);
        } else if (std.mem.eql(u8, arg, "--cut-sheet-report")) {
            cut_sheet_report = flagValue(args, &i, "render", stderr);
        } else if (std.mem.eql(u8, arg, "--manifest")) {
            manifest_path = flagValue(args, &i, "render", stderr);
        } else if (std.mem.eql(u8, arg, "--hdr")) {
            hdr_transfer = stage_mod.HdrTransfer.fromString(flagValue(args, &i, "render", stderr)) catch
                failExit(stderr, "Invalid --hdr transfer. Use sdr, pq or hlg.\n", .{});
        } else if (std.mem.eql(u8, arg, "--otio")) {
            otio_path = flagValue(args, &i, "render", stderr);
            if (otio_path.?.len == 0 or std.mem.startsWith(u8, otio_path.?, "--")) failExit(stderr, "Missing --otio path.\n", .{});
        } else if (std.mem.eql(u8, arg, "--otio-file-urls")) {
            otio_file_urls = true;
        } else if (std.mem.eql(u8, arg, "--still") and i + 1 < args.len) {
            i += 1;
            still_sec = try std.fmt.parseFloat(f64, args[i]);
        } else if (std.mem.eql(u8, arg, "--frame") and i + 1 < args.len) {
            i += 1;
            still_frame = try std.fmt.parseInt(u64, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--frames")) {
            const v = flagValue(args, &i, "render", stderr);
            frame_range = render_4k.parseFrameRange(v) catch
                failExit(stderr, "Invalid --frames '{s}': expected a..b (half-open), a..=b (inclusive), a.., or ..b with non-negative integers.\n", .{v});
        } else if (std.mem.eql(u8, arg, "--taps") and i + 1 < args.len) {
            i += 1;
            dof_taps = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--codec") and i + 1 < args.len) {
            i += 1;
            if (std.mem.eql(u8, args[i], "h264")) {
                codec = .h264;
            } else if (std.mem.eql(u8, args[i], "hevc10")) {
                codec = .hevc10;
            } else if (std.mem.eql(u8, args[i], "prores4444")) {
                codec = .prores4444;
            } else if (std.mem.eql(u8, args[i], "png-seq")) {
                codec = .png_seq;
            } else {
                failExit(stderr, "Invalid codec '{s}' (expected h264, hevc10, prores4444, or png-seq).\n", .{args[i]});
            }
        } else if (std.mem.eql(u8, arg, "--transparent")) {
            transparent = true;
        } else if (std.mem.eql(u8, arg, "--stems")) {
            write_stems = true;
        } else if (std.mem.eql(u8, arg, "--cache")) {
            use_cache = true;
        } else if (std.mem.eql(u8, arg, "--cache-dir")) {
            if (i + 1 >= args.len or args[i + 1].len == 0 or args[i + 1][0] == '-') {
                failExit(stderr, "Missing directory path after `--cache-dir`.\n", .{});
            }
            i += 1;
            use_cache = true;
            cache_dir = args[i];
        } else if (std.mem.eql(u8, arg, "--remux") and i + 1 < args.len) {
            i += 1;
            remux_src = args[i];
        } else if (std.mem.eql(u8, arg, "--verify-cues")) {
            verify_override = true;
        } else if (std.mem.eql(u8, arg, "--no-verify-cues")) {
            verify_override = false;
        } else if (std.mem.eql(u8, arg, "--publish-on-verify-fail")) {
            publish_on_verify_fail = true;
        } else if (std.mem.eql(u8, arg, "--out") and i + 1 < args.len) {
            i += 1;
            out_path_opt = args[i];
        } else if (std.mem.eql(u8, arg, "--stage-file") and i + 1 < args.len) {
            i += 1;
            stage_file = args[i];
        } else if (std.mem.eql(u8, arg, "--progress")) {
            report_progress = true;
        } else {
            failExit(stderr, "Unknown flag '{s}' for `dolly render`.\n", .{arg});
        }
    }

    if (otio_file_urls and otio_path == null) failExit(stderr, "--otio-file-urls requires --otio <path>.\n", .{});
    if (otio_path != null and (still_sec != null or still_frame != null or sound_sheet_mode or cut_sheet_mode or codec == .png_seq))
        failExit(stderr, "--otio requires a video export.\n", .{});
    if (hdr_transfer != null and (sound_sheet_mode or cut_sheet_mode or remux_src != null))
        failExit(stderr, "--hdr cannot change a sheet or a stream-copy remux.\n", .{});
    if (cut_sheet_report != null and !cut_sheet_mode) {
        failExit(stderr, "--cut-sheet-report requires --cut-sheet <png> or --mode cut_sheet.\n", .{});
    }
    if (frame_range != null) {
        if (sound_sheet_mode or cut_sheet_mode) failExit(stderr, "Cannot combine --frames with --mode sound or cut_sheet.\n", .{});
        if (still_sec != null or still_frame != null) failExit(stderr, "Cannot combine --frames with --still or --frame.\n", .{});
        if (remux_src != null) failExit(stderr, "Cannot combine --frames with --remux.\n", .{});
        if (use_cache) failExit(stderr, "Cannot combine --frames with --cache or --cache-dir.\n", .{});
    }

    if (cut_sheet_mode) {
        var default_cs: ?[]u8 = null;
        defer if (default_cs) |p| allocator.free(p);
        const cs_path = cut_sheet_out orelse out_path_opt orelse blk: {
            default_cs = try std.Io.Dir.path.join(allocator, &.{ dir, "out", "cut-sheet.png" });
            break :blk default_cs.?;
        };
        const default_stage = try std.Io.Dir.path.join(allocator, &.{ dir, "stage.json" });
        defer allocator.free(default_stage);
        var loaded = try stage_mod.loadFromFile(allocator, stage_file orelse default_stage);
        defer loaded.deinit();
        var timer = safe_fs.Timer.start();
        try cut_sheet_mod.renderCutSheet(allocator, dir, loaded.stage(), .{
            .out_path = cs_path,
            .report_path = cut_sheet_report,
            .stage_path = stage_file,
            .tile_width = width orelse 480,
            .tile_height = height orelse 270,
            .dof_taps = @min(dof_taps, 64),
        });
        const ms = timer.readMs();
        try stdout.print("Rendered Film Cut Sheet -> {s} ({d:.1} ms)\n", .{ cs_path, ms });
        if (cut_sheet_report) |rp| try stdout.print("  report: {s}\n", .{rp});
        return;
    }

    if (sound_sheet_mode) {
        var default_sheet: ?[]u8 = null;
        defer if (default_sheet) |p| allocator.free(p);
        const sheet_path = out_path_opt orelse blk: {
            default_sheet = try std.Io.Dir.path.join(allocator, &.{ dir, "out", "sound-sheet.png" });
            break :blk default_sheet.?;
        };
        const stage_path = try std.Io.Dir.path.join(allocator, &.{ dir, "stage.json" });
        defer allocator.free(stage_path);
        var loaded = try stage_mod.loadFromFile(allocator, stage_path);
        defer loaded.deinit();
        var timer = safe_fs.Timer.start();
        var bounced = try audio_mixer.bounce(allocator, loaded.stage(), dir, null, null);
        defer bounced.deinit(allocator);
        try audio_mixer.renderSoundSheet(allocator, loaded.stage(), &bounced, sheet_path);
        const ms = timer.readMs();
        try stdout.print("Rendered Sound Sheet (1600x900, {d:.2} LUFS / {d:.2} dBTP) -> {s} ({d:.1} ms)\n", .{
            bounced.report.master.integrated_lufs,
            bounced.report.master.true_peak_dbtp,
            sheet_path,
            ms,
        });
        return;
    }

    if (remux_src) |src_vid| {
        var default_remux: ?[]u8 = null;
        defer if (default_remux) |p| allocator.free(p);
        const out_remux = out_path_opt orelse blk: {
            default_remux = try allocator.dupe(u8, src_vid);
            break :blk default_remux.?;
        };
        const ms = render_4k.remuxAudioWithOptions(allocator, src_vid, .{
            .project_dir = dir,
            .out_path = out_remux,
            .codec = codec,
            .write_stems = write_stems,
            .stage_path = stage_file,
            .verify_cues = verify_override,
            .publish_on_verify_fail = publish_on_verify_fail,
            .manifest_path = manifest_path,
            .otio_path = otio_path,
            .otio_use_file_urls = otio_file_urls,
        }) catch |err| switch (err) {
            error.CueVerificationFailed => if (publish_on_verify_fail)
                failExit(stderr, "Remux failed cue/loudness verification (written to '{s}' anyway).\n", .{out_remux})
            else
                failExit(stderr, "Remux aborted: cue/loudness verification failed (existing file at '{s}' preserved).\n", .{out_remux}),
            else => return err,
        };
        try stdout.print("Remuxed deterministic 48 kHz audio onto {s} -> {s} ({d:.1} ms)\n", .{ src_vid, out_remux, ms });
        return;
    }

    const is_still = still_sec != null or still_frame != null;
    var default_out: ?[]u8 = null;
    defer if (default_out) |p| allocator.free(p);
    const out_path = out_path_opt orelse blk: {
        const fname = if (is_still)
            (switch (mode) {
                .film => "still.png",
                .stage => "stage.png",
                .passes => "passes.png",
            })
        else switch (codec) {
            .prores4444 => "film.mov",
            .png_seq => "frames",
            .h264, .hevc10 => "film.mp4",
        };
        default_out = try std.Io.Dir.path.join(allocator, &.{ dir, "out", fname });
        break :blk default_out.?;
    };

    if (!is_still and codec == .png_seq and verify_override == true) {
        failExit(stderr, "--verify-cues requires a video container (h264, hevc10, or prores4444), not png-seq.\n", .{});
    }

    const summary = render_4k.run(allocator, .{
        .project_dir = dir,
        .out_path = out_path,
        .width = width,
        .height = height,
        .mode = mode,
        .dof_taps = dof_taps,
        .still_sec = still_sec,
        .still_frame = still_frame,
        .frame_range = frame_range,
        .codec = codec,
        .transparent = transparent,
        .write_stems = write_stems,
        .use_cache = use_cache,
        .cache_dir = cache_dir,
        .stage_path = stage_file,
        .verify_cues = verify_override,
        .publish_on_verify_fail = publish_on_verify_fail,
        .manifest_path = manifest_path,
        .hdr_transfer_override = hdr_transfer,
        .otio_path = otio_path,
        .otio_use_file_urls = otio_file_urls,
        .progress = if (report_progress) .{ .report = printExportProgress } else null,
    }) catch |err| switch (err) {
        error.HdrRequires10BitCodec, error.HdrRequiresVideoCodec => failExit(stderr, "HDR requires video with --codec hevc10 or --codec prores4444. Use --hdr sdr for stills or H.264.\n", .{}),
        error.HdrTransparentUnsupported => failExit(stderr, "HDR requires an opaque background. Remove --transparent or use --hdr sdr.\n", .{}),
        error.HdrRequiresFilmMode => failExit(stderr, "HDR requires --mode film.\n", .{}),
        error.InvalidFrameRange => failExit(stderr, "Invalid --frames range for this stage's total frame count.\n", .{}),
        error.CueVerificationFailed => {
            if (report_progress) printExportProgress(null, .done, 0, 0);
            const out_dir = std.Io.Dir.path.dirname(out_path) orelse ".";
            failExit(stderr, "Render failed cue/loudness verification (see {s}/verify-cues.json; destination '{s}' {s}).\n", .{
                out_dir,
                out_path,
                if (publish_on_verify_fail) "written anyway" else "not overwritten",
            });
        },
        else => return err,
    };

    const ms_per_frame = summary.elapsed_ms / @as(f64, @floatFromInt(@max(@as(u64, 1), summary.frames_rendered)));
    try stdout.print("Rendered {d} frame(s) @ {d}x{d} ({s}, {d}-tap DoF) -> {s}\n", .{
        summary.frames_rendered,
        summary.width,
        summary.height,
        @tagName(mode),
        dof_taps,
        out_path,
    });
    try stdout.print("  gpu:   {s} (readback={s})\n", .{ summary.gpuRenderer(), if (summary.hdr_transfer != .sdr) "rgb48le" else @tagName(summary.readback_path) });
    if (summary.held_passes_skipped > 0 or summary.held_full_reused > 0) {
        try stdout.print("  held:  {d} pass1-3 skipped, {d} full-frame reused\n", .{
            summary.held_passes_skipped,
            summary.held_full_reused,
        });
    }
    if (summary.segments_rendered > 0 or summary.segments_cached > 0) {
        try stdout.print("  cache: {d} segment(s) cached, {d} rendered\n", .{
            summary.segments_cached,
            summary.segments_rendered,
        });
    }
    try stdout.print("  time:  {d:.1} ms total ({d:.2} ms/frame)\n", .{ summary.elapsed_ms, ms_per_frame });
    if (summary.verified) {
        const out_dir = std.Io.Dir.path.dirname(out_path) orelse ".";
        try stdout.print("  cues:  PASS -> {s}/verify-cues.json\n", .{out_dir});
    }
    if (otio_path) |path| try stdout.print("  OTIO:  {s}\n", .{path});
    if (manifest_path) |mp| {
        try stdout.print("  manifest: {s}\n", .{mp});
    }
    if (report_progress) printExportProgress(null, .done, 0, 0);
}

/// `dolly render --progress`: one machine-readable line per step on stdout, which the studio's
/// background export reads. The prefix keeps these apart from the human summary lines.
pub const EXPORT_PROGRESS_PREFIX = "@@dolly-export ";

fn printExportProgress(_: ?*anyopaque, stage: render_4k.ProgressStage, frame: u64, total: u64) void {
    const io = safe_fs.defaultIo();
    var buf: [256]u8 = undefined;
    var w = std.Io.File.stdout().writerStreaming(io, &buf);
    w.interface.print(EXPORT_PROGRESS_PREFIX ++ "stage={s} frame={d} total={d}\n", .{ @tagName(stage), frame, total }) catch {};
    w.interface.flush() catch {};
}

fn cmdInspect(allocator: std.mem.Allocator, args: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    if (args.len < 1) {
        failExit(stderr, "Usage: dolly inspect <dir> [--gpu] [--json]\n", .{});
    }
    const dir = args[0];
    var json_out = false;
    var want_gpu = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--json")) {
            json_out = true;
        } else if (std.mem.eql(u8, args[i], "--gpu")) {
            want_gpu = true;
        } else {
            failExit(stderr, "Unknown flag '{s}' for `dolly inspect`.\n", .{args[i]});
        }
    }

    const stage_path = try std.Io.Dir.path.join(allocator, &.{ dir, "stage.json" });
    defer allocator.free(stage_path);

    var loaded = try stage_mod.loadFromFile(allocator, stage_path);
    defer loaded.deinit();
    const s = loaded.stage();

    var egl_opt: ?kiln.headless.egl.EglHeadless = null;
    defer if (egl_opt) |*e| e.deinit();
    var caps_opt: ?gl_mod.GlCaps = null;
    if (want_gpu or !json_out) {
        egl_opt = try kiln.headless.egl.EglHeadless.init(.{ .width = 16, .height = 16, .format = .rgba8 });
        caps_opt = gl_mod.GlCaps.queryLive();
    }

    if (json_out) {
        try diagnostics_mod.writeInspectJson(s, caps_opt, stdout);
        return;
    }

    const caps = caps_opt.?;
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
    if (s.objects) |objs| {
        try stdout.print("  tracks:  {d} object(s), {d} keyframe(s), {d} cue(s)\n", .{
            objs.len,
            s.keyframes.len,
            s.cues.len,
        });
    } else {
        try stdout.print("  tracks:  {d} state(s), {d} keyframe(s), {d} cue(s)\n", .{
            s.states.len,
            s.keyframes.len,
            s.cues.len,
        });
    }
    try stdout.print("  gpu:     {s} ({s}) | RGBA16F={} | aniso={d:.0}x | max_tex={d}\n", .{
        caps.renderer,
        caps.version,
        caps.has_color_buffer_float,
        caps.max_anisotropy,
        caps.max_texture_size,
    });
}
