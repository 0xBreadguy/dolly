const std = @import("std");
const build_options = @import("build_options");
const kiln = @import("kiln");
const stage_mod = @import("project/stage.zig");
const safe_fs = @import("project/safe_fs.zig");
const sample_assets = @import("project/sample_assets.zig");
const render_4k = @import("export/render_4k.zig");
const verify_cues = @import("export/verify_cues.zig");
const pipe_mod = @import("renderer/pipeline.zig");
const gl_mod = @import("renderer/gl.zig");
const studio_app = @import("studio/app.zig");
const mcp_server = @import("mcp/server.zig");
const capture_mod = @import("capture/capture.zig");
const audio_mixer = @import("audio/mixer.zig");
const audio_wav = @import("audio/wav.zig");

const USAGE =
    "dolly — 3D UI Cinema Stage & Deterministic 4K Renderer (v" ++ build_options.version ++ ")\n" ++
    \\
    \\Usage:
    \\  dolly init <dir> [--preset macro_reveal|cinematic_orbit|focus_rack|hero_tilt] [--scored]
    \\  dolly capture <url> --dir <project_dir> [--scale 3|4] [--size WxH] [--script capture.json] [--wait-ms N] [--gpu]
    \\  dolly open <dir> [--verify-studio <out_dir>]
    \\  dolly render <dir> [--4k | --1080p | --size WxH] [--mode film|stage|passes|sound]
    \\                     [--still <sec> | --frame <N>] [--taps <1..256>]
    \\                     [--codec h264|prores4444] [--transparent] [--stems]
    \\                     [--remux <existing_video>]
    \\                     [--verify-cues | --no-verify-cues] [--out <path>]
    \\                     [--stage-file <path>] [--progress]
    \\  dolly bounce <dir> [--stems] [--sound-sheet <png>] [--out <master.wav>]
    \\  dolly audio import <file> --into <dir> [--stem <id>] [--prompt "..."] [--tool "..."]
    \\  dolly verify-cues <dir> <media_path> [--out verify-cues.json]
    \\  dolly mcp <dir>
    \\  dolly inspect <dir>
    \\  dolly --version
    \\
    ;

pub fn main() !void {
    // Before any GL context exists: deterministic shaders on Apple's Software Renderer.
    gl_mod.preferSyncSoftwareJit();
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
    } else if (std.mem.eql(u8, cmd, "-V") or std.mem.eql(u8, cmd, "--version") or std.mem.eql(u8, cmd, "version")) {
        try stdout.print("dolly {s}\n", .{build_options.version});
        return;
    } else if (std.mem.eql(u8, cmd, "init")) {
        try cmdInit(allocator, args[2..], stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "capture")) {
        try cmdCapture(allocator, args[2..], stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "open")) {
        try cmdOpen(allocator, args[2..], stderr);
    } else if (std.mem.eql(u8, cmd, "render")) {
        try cmdRender(allocator, args[2..], stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "bounce")) {
        try cmdBounce(allocator, args[2..], stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "audio")) {
        try cmdAudio(allocator, args[2..], stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "verify-cues")) {
        try cmdVerifyCues(allocator, args[2..], stdout, stderr);
    } else if (std.mem.eql(u8, cmd, "mcp")) {
        try cmdMcp(allocator, args[2..], stderr);
    } else if (std.mem.eql(u8, cmd, "inspect")) {
        try cmdInspect(allocator, args[2..], stdout, stderr);
    } else {
        try stderr.print("Unknown command '{s}'.\n\n{s}", .{ cmd, USAGE });
        std.process.exit(1);
    }
}

fn cmdMcp(allocator: std.mem.Allocator, args: []const []const u8, stderr: anytype) !void {
    if (args.len < 1) {
        try stderr.writeAll("Usage: dolly mcp <dir>\n");
        std.process.exit(1);
    }
    var srv = try mcp_server.McpServer.init(allocator, args[0]);
    defer srv.deinit();
    try srv.runStdio();
}

fn cmdCapture(allocator: std.mem.Allocator, args: []const []const u8, stdout: anytype, stderr: anytype) !void {
    if (args.len < 1) {
        try stderr.writeAll("Usage: dolly capture <url> --dir <project_dir> [--scale 3|4] [--size WxH] [--script capture.json] [--wait-ms N] [--gpu]\n");
        std.process.exit(1);
    }
    const opts = capture_mod.parseCliArgs(args) catch |err| {
        try stderr.print("Invalid `dolly capture` arguments: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };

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

fn cmdVerifyCues(allocator: std.mem.Allocator, args: []const []const u8, stdout: anytype, stderr: anytype) !void {
    if (args.len < 2) {
        try stderr.writeAll("Usage: dolly verify-cues <dir> <media_path> [--out verify-cues.json]\n");
        std.process.exit(1);
    }
    const dir = args[0];
    const media_path = args[1];
    var out_json: ?[]const u8 = null;

    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--out") and i + 1 < args.len) {
            i += 1;
            out_json = args[i];
        } else {
            try stderr.print("Unknown flag '{s}' for `dolly verify-cues`.\n", .{args[i]});
            std.process.exit(1);
        }
    }

    const stage_path = try std.fs.path.join(allocator, &.{ dir, "stage.json" });
    defer allocator.free(stage_path);
    var loaded = try stage_mod.loadFromFile(allocator, stage_path);
    defer loaded.deinit();

    var report = try verify_cues.verifyMedia(allocator, loaded.stage(), media_path);
    defer report.deinit(allocator);

    if (out_json) |p| {
        try report.saveAtomic(allocator, p);
    }

    try report.writeJson(stdout);
    try stdout.writeByte('\n');
    if (!report.ok) std.process.exit(1);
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
        try stderr.writeAll("Usage: dolly init <dir> [--preset macro_reveal|cinematic_orbit|focus_rack|hero_tilt] [--scored]\n");
        std.process.exit(1);
    }
    const dir = args[0];
    var preset: stage_mod.PresetKind = .macro_reveal;
    var scored = false;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--preset") and i + 1 < args.len) {
            i += 1;
            preset = try stage_mod.PresetKind.fromString(args[i]);
        } else if (std.mem.eql(u8, args[i], "--scored")) {
            scored = true;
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
    const s = if (scored) stage_mod.makeScoredPreset(project_name, preset) else stage_mod.makePreset(project_name, preset);
    try stage_mod.saveAtomic(allocator, stage_path, &s);
    try sample_assets.generateSampleFrames(allocator, frames_dir);

    try stdout.print("Initialized Dolly project in {s}\n", .{dir});
    try stdout.print("  stage:  {s} (preset={s}, schema=v{s}{s})\n", .{ stage_path, @tagName(preset), s.schema_version, if (scored) ", scored" else "" });
    try stdout.print("  frames: {s}/01-studio.png, 02-command-palette.png (3840x2160 @4x)\n", .{frames_dir});
}

fn cmdBounce(allocator: std.mem.Allocator, args: []const []const u8, stdout: anytype, stderr: anytype) !void {
    if (args.len < 1) {
        try stderr.writeAll("Usage: dolly bounce <dir> [--stems] [--sound-sheet <png>] [--out <master.wav>]\n");
        std.process.exit(1);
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
            try stderr.print("Unknown flag '{s}' for `dolly bounce`.\n", .{args[i]});
            std.process.exit(1);
        }
    }

    const stage_path = try std.fs.path.join(allocator, &.{ dir, "stage.json" });
    defer allocator.free(stage_path);
    var loaded = try stage_mod.loadFromFile(allocator, stage_path);
    defer loaded.deinit();
    const s = loaded.stage();

    const audio_out_dir = try std.fs.path.join(allocator, &.{ dir, "out", "audio" });
    defer allocator.free(audio_out_dir);
    const prev_rep = try std.fs.path.join(allocator, &.{ audio_out_dir, "report.json" });
    defer allocator.free(prev_rep);

    var timer = try std.time.Timer.start();
    var bounced = try audio_mixer.bounce(allocator, s, dir, null, prev_rep);
    defer bounced.deinit(allocator);
    const master_path = try audio_mixer.writeBounceOutputs(allocator, &bounced, audio_out_dir, out_wav, write_stems);
    defer allocator.free(master_path);

    if (sheet_png) |sp| {
        try audio_mixer.renderSoundSheet(allocator, s, &bounced, sp);
    }
    const elapsed_ms = @as(f64, @floatFromInt(timer.read())) / 1_000_000.0;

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
    if (sheet_png) |sp| {
        try stdout.print("  sheet:    {s}\n", .{sp});
    }
}

fn cmdAudio(allocator: std.mem.Allocator, args: []const []const u8, stdout: anytype, stderr: anytype) !void {
    if (args.len < 2 or !std.mem.eql(u8, args[0], "import")) {
        try stderr.writeAll("Usage: dolly audio import <file> --into <dir> [--stem <id>] [--prompt \"...\"] [--tool \"...\"]\n");
        std.process.exit(1);
    }
    const src_file = args[1];
    var project_dir: ?[]const u8 = null;
    var stem_id: ?[]const u8 = null;
    var prompt_txt: ?[]const u8 = null;
    var tool_name: ?[]const u8 = null;

    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        if ((std.mem.eql(u8, args[i], "--into") or std.mem.eql(u8, args[i], "--dir")) and i + 1 < args.len) {
            i += 1;
            project_dir = args[i];
        } else if (std.mem.eql(u8, args[i], "--stem") and i + 1 < args.len) {
            i += 1;
            stem_id = args[i];
        } else if (std.mem.eql(u8, args[i], "--prompt") and i + 1 < args.len) {
            i += 1;
            prompt_txt = args[i];
        } else if (std.mem.eql(u8, args[i], "--tool") and i + 1 < args.len) {
            i += 1;
            tool_name = args[i];
        } else {
            try stderr.print("Unknown flag '{s}' for `dolly audio import`.\n", .{args[i]});
            std.process.exit(1);
        }
    }
    const dir = project_dir orelse {
        try stderr.writeAll("Missing --into <dir> for `dolly audio import`.\n");
        std.process.exit(1);
    };

    const base_name = std.fs.path.stem(src_file);
    const id = stem_id orelse base_name;
    if (!audio_mixer.isSafePathSegment(id)) {
        try stderr.print("Invalid stem id '{s}': must be a single path segment without '/', '\\', or '..'.\n", .{id});
        std.process.exit(1);
    }
    var stems_dir_handle = try safe_fs.ensureSubdirNoSymlink(dir, &.{ "audio", "stems" });
    stems_dir_handle.close();
    const rel_wav = try std.fmt.allocPrint(allocator, "audio/stems/{s}.wav", .{id});
    defer allocator.free(rel_wav);
    const dst_wav = try std.fs.path.join(allocator, &.{ dir, rel_wav });
    defer allocator.free(dst_wav);
    try safe_fs.rejectSymlinkPath(dst_wav);

    const sha_hex = try audio_wav.importWithFfmpeg(allocator, src_file, dst_wav);

    const stage_path = try std.fs.path.join(allocator, &.{ dir, "stage.json" });
    defer allocator.free(stage_path);
    var loaded = try stage_mod.loadFromFile(allocator, stage_path);
    defer loaded.deinit();

    var cur = loaded.stage().*;
    cur.schema_version = stage_mod.SCHEMA_VERSION_V2;
    var aud = cur.audio orelse stage_mod.AudioSpec{ .master = .{} };
    if (aud.master == null) aud.master = .{};

    var stems_list = std.ArrayList(stage_mod.AudioStem).init(allocator);
    defer stems_list.deinit();
    if (aud.stems) |existing| {
        try stems_list.appendSlice(existing);
    } else if (aud.path) |legacy_path| {
        try stems_list.append(.{
            .id = "bed",
            .label = "Bed",
            .source = .{ .wav = .{ .path = legacy_path, .offset_sec = aud.legacyOffsetSec() } },
            .gain_db = aud.legacyGainDb(),
        });
        aud.path = null;
        aud.offset_sec = null;
        aud.gain_db = null;
    }

    const new_stem = stage_mod.AudioStem{
        .id = id,
        .label = id,
        .color = "#8BB2D6",
        .source = .{ .wav = .{
            .path = rel_wav,
            .provenance = .{
                .tool = tool_name,
                .prompt = prompt_txt,
                .sha256 = &sha_hex,
            },
        } },
    };

    var replaced = false;
    for (stems_list.items) |*st| {
        if (std.mem.eql(u8, st.id, id)) {
            st.* = new_stem;
            replaced = true;
            break;
        }
    }
    if (!replaced) try stems_list.append(new_stem);

    aud.stems = stems_list.items;
    cur.audio = aud;
    try stage_mod.saveAtomic(allocator, stage_path, &cur);

    try stdout.print("Imported 48 kHz f32 WAV stem '{s}' -> {s} (sha256={s})\n", .{ id, dst_wav, sha_hex[0..12] });
}

fn cmdRender(allocator: std.mem.Allocator, args: []const []const u8, stdout: anytype, stderr: anytype) !void {
    if (args.len < 1) {
        try stderr.writeAll("Usage: dolly render <dir> [--4k|--1080p|--size WxH] [--mode film|stage|passes|sound] [--still <sec>|--frame <N>] [--taps <1..256>] [--codec h264|prores4444] [--transparent] [--stems] [--remux <existing_video>] [--verify-cues|--no-verify-cues] [--out <path>] [--stage-file <path>] [--progress]\n");
        std.process.exit(1);
    }
    const dir = args[0];
    var width: ?u32 = null;
    var height: ?u32 = null;
    var mode: pipe_mod.RenderMode = .film;
    var sound_sheet_mode = false;
    var dof_taps: u32 = 256;
    var still_sec: ?f64 = null;
    var still_frame: ?u64 = null;
    var codec: render_4k.VideoCodec = .h264;
    var transparent = false;
    var write_stems = false;
    var remux_src: ?[]const u8 = null;
    var verify_override: ?bool = null;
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
            } else {
                try stderr.print("Invalid mode '{s}' (expected film, stage, passes, or sound).\n", .{args[i]});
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
        } else if (std.mem.eql(u8, arg, "--stems")) {
            write_stems = true;
        } else if (std.mem.eql(u8, arg, "--remux") and i + 1 < args.len) {
            i += 1;
            remux_src = args[i];
        } else if (std.mem.eql(u8, arg, "--verify-cues")) {
            verify_override = true;
        } else if (std.mem.eql(u8, arg, "--no-verify-cues")) {
            verify_override = false;
        } else if (std.mem.eql(u8, arg, "--out") and i + 1 < args.len) {
            i += 1;
            out_path_opt = args[i];
        } else if (std.mem.eql(u8, arg, "--stage-file") and i + 1 < args.len) {
            i += 1;
            stage_file = args[i];
        } else if (std.mem.eql(u8, arg, "--progress")) {
            report_progress = true;
        } else {
            try stderr.print("Unknown flag '{s}' for `dolly render`.\n", .{arg});
            std.process.exit(1);
        }
    }

    if (sound_sheet_mode) {
        var default_sheet: ?[]u8 = null;
        defer if (default_sheet) |p| allocator.free(p);
        const sheet_path = out_path_opt orelse blk: {
            default_sheet = try std.fs.path.join(allocator, &.{ dir, "out", "sound-sheet.png" });
            break :blk default_sheet.?;
        };
        const stage_path = try std.fs.path.join(allocator, &.{ dir, "stage.json" });
        defer allocator.free(stage_path);
        var loaded = try stage_mod.loadFromFile(allocator, stage_path);
        defer loaded.deinit();
        var timer = try std.time.Timer.start();
        var bounced = try audio_mixer.bounce(allocator, loaded.stage(), dir, null, null);
        defer bounced.deinit(allocator);
        try audio_mixer.renderSoundSheet(allocator, loaded.stage(), &bounced, sheet_path);
        const ms = @as(f64, @floatFromInt(timer.read())) / 1_000_000.0;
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
        const ms = try render_4k.remuxAudio(allocator, dir, src_vid, out_remux, codec, write_stems);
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
        .write_stems = write_stems,
        .stage_path = stage_file,
        .progress = if (report_progress) .{ .report = printExportProgress } else null,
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
    try stdout.print("  gpu:   {s} (readback={s})\n", .{ summary.gpuRenderer(), @tagName(summary.readback_path) });
    try stdout.print("  time:  {d:.1} ms total ({d:.2} ms/frame)\n", .{ summary.elapsed_ms, ms_per_frame });

    // Automated post-export cue-sync verification for rendered video clips
    if (!is_still) {
        const default_stage_path = try std.fs.path.join(allocator, &.{ dir, "stage.json" });
        defer allocator.free(default_stage_path);
        // Check against the same stage the frames were rendered from.
        var loaded = try stage_mod.loadFromFile(allocator, stage_file orelse default_stage_path);
        defer loaded.deinit();

        const should_verify = verify_override orelse (loaded.stage().cues.len > 0);
        if (should_verify) {
            if (report_progress) printExportProgress(null, .verify, 0, 0);
            var report = try verify_cues.verifyMedia(allocator, loaded.stage(), out_path);
            defer report.deinit(allocator);

            const out_dir = std.fs.path.dirname(out_path) orelse ".";
            const report_path = try std.fs.path.join(allocator, &.{ out_dir, "verify-cues.json" });
            defer allocator.free(report_path);
            try report.saveAtomic(allocator, report_path);

            try stdout.print("  cues:  {s} ({d}/{d} passed, max |delta|={d:.1} ms) -> {s}\n", .{
                if (report.ok) "PASS" else "FAIL",
                report.passed_cues,
                report.total_cues,
                report.max_abs_delta_ms,
                report_path,
            });
            if (report_progress) printExportProgress(null, .done, 0, 0);
            if (!report.ok) std.process.exit(1);
            return;
        }
    }
    if (report_progress) printExportProgress(null, .done, 0, 0);
}

/// `dolly render --progress`: one machine-readable line per step on stdout, which the studio's
/// background export reads. The prefix keeps these apart from the human summary lines.
pub const EXPORT_PROGRESS_PREFIX = "@@dolly-export ";

fn printExportProgress(_: ?*anyopaque, stage: render_4k.ProgressStage, frame: u64, total: u64) void {
    const out = std.io.getStdOut().writer();
    out.print(EXPORT_PROGRESS_PREFIX ++ "stage={s} frame={d} total={d}\n", .{ @tagName(stage), frame, total }) catch {};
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
