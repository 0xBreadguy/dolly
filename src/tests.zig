const std = @import("std");
const kiln = @import("kiln");
const stage_mod = @import("project/stage.zig");
const timeline_mod = @import("project/timeline.zig");
const watcher_mod = @import("project/watcher.zig");
const cam_mod = @import("renderer/camera.zig");
const gl_mod = @import("renderer/gl.zig");
const pipe_mod = @import("renderer/pipeline.zig");
const tex_mod = @import("renderer/textures.zig");
const video_source = @import("renderer/video_source.zig");
const mcp_server = @import("mcp/server.zig");
const capture_mod = @import("capture/capture.zig");
const render_4k = @import("export/render_4k.zig");
const studio_app = @import("studio/app.zig");
const verify_cues = @import("export/verify_cues.zig");
const audio_wav = @import("audio/wav.zig");
const audio_dsp = @import("audio/dsp.zig");
const audio_mod = @import("audio/modulation.zig");
const audio_loud = @import("audio/loudness.zig");
const audio_mixer = @import("audio/mixer.zig");
const audio_live = @import("audio/live_mix.zig");

test "stage preset save, reload, and sorted-timestamp validation" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(dir_path);
    const stage_path = try std.fs.path.join(allocator, &.{ dir_path, "stage.json" });
    defer allocator.free(stage_path);

    const preset = stage_mod.makePreset("unit-test-stage", .macro_reveal);
    try stage_mod.saveAtomic(allocator, stage_path, &preset);

    var loaded = try stage_mod.loadFromFile(allocator, stage_path);
    defer loaded.deinit();

    try std.testing.expectEqualStrings("0.1", loaded.stage().schema_version);
    try std.testing.expectEqualStrings("unit-test-stage", loaded.stage().meta.name);
    try std.testing.expectEqual(@as(u32, 60), loaded.stage().meta.fps);

    var bad = preset;
    const bad_kfs = [_]stage_mod.Keyframe{
        .{ .id = "b", .t_sec = 2.0, .camera = .{ .position = .{ 0, 0, 1 }, .target = .{ 0, 0, 0 } } },
        .{ .id = "a", .t_sec = 1.0, .camera = .{ .position = .{ 0, 0, 2 }, .target = .{ 0, 0, 0 } } },
    };
    bad.keyframes = &bad_kfs;
    try std.testing.expectError(error.UnsortedKeyframes, bad.validate());
}

test "two-way StageSession save-back and external edit hot-reload" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(dir_path);
    const stage_path = try std.fs.path.join(allocator, &.{ dir_path, "stage.json" });
    defer allocator.free(stage_path);

    const preset = stage_mod.makePreset("sync-test", .macro_reveal);
    try stage_mod.saveAtomic(allocator, stage_path, &preset);

    var sess = try watcher_mod.StageSession.init(allocator, dir_path);
    defer sess.deinit();

    // 1. UI mutation -> atomic save
    sess.current.film.bloom_intensity = 0.42;
    sess.markDirty();
    try sess.flushSave();
    try std.testing.expect(!sess.dirty);

    // 2. External edit (agent/human modifies stage.json with different content & bumped mtime)
    var ext = sess.current;
    ext.lens.focal_length_mm = 105.0;
    try stage_mod.saveAtomic(allocator, stage_path, &ext);
    // Ensure mtime differs even on fast filesystems
    sess.last_seen_mtime -= 1_000_000_000;
    const reloaded = sess.pollExternalReload();
    try std.testing.expect(reloaded);
    try std.testing.expectApproxEqAbs(@as(f32, 105.0), sess.current.lens.focal_length_mm, 1e-4);
}

test "timeline state crossfade and carried-forward focus continuity" {
    const preset = stage_mod.makePreset("t", .macro_reveal);

    const f0 = timeline_mod.evaluate(&preset, 0.0, 0, 16.0 / 9.0);
    try std.testing.expectEqual(@as(usize, 0), f0.curr_state_idx);
    try std.testing.expectEqual(@as(f32, 0.0), f0.transition_mix);
    try std.testing.expect(f0.focus_distance_m > 0.2 and f0.focus_distance_m < 0.8);

    const f_mid = timeline_mod.evaluate(&preset, 2.1, 126, 16.0 / 9.0);
    try std.testing.expectEqual(@as(usize, 0), f_mid.curr_state_idx);
    try std.testing.expectEqual(@as(usize, 1), f_mid.next_state_idx);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), f_mid.transition_mix, 0.01);

    var mixed = preset;
    const kfs = [_]stage_mod.Keyframe{
        .{ .id = "k0", .t_sec = 0.0, .camera = .{ .position = .{ 0, 0, 1.0 }, .target = .{ 0, 0, 0 } }, .overrides = .{ .focus_point_uv = .{ 0.5, 0.5 } } },
        .{ .id = "k1", .t_sec = 1.0, .camera = .{ .position = .{ 0, 0, 2.0 }, .target = .{ 0, 0, 0 } } },
        .{ .id = "k2", .t_sec = 2.0, .camera = .{ .position = .{ 0, 0, 3.0 }, .target = .{ 0, 0, 0 } } },
    };
    mixed.keyframes = &kfs;
    const before_k1 = timeline_mod.evaluate(&mixed, 0.999, 59, 16.0 / 9.0);
    const after_k1 = timeline_mod.evaluate(&mixed, 1.001, 60, 16.0 / 9.0);
    try std.testing.expectApproxEqAbs(before_k1.focus_distance_m, after_k1.focus_distance_m, 0.02);
}

test "click-to-focus raycast hits plane center cleanly" {
    const hit = cam_mod.raycastUiPlane(
        .{ 0.0, 0.0, 1.5 },
        .{ 0.0, 0.0, 0.0 },
        0.0,
        85.0,
        16.0 / 9.0,
        .{ 0.5, 0.5 },
        1.6,
        0.9,
    ) orelse return error.ExpectedHit;

    try std.testing.expect(hit.inside_plane);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), hit.distance_m, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), hit.plane_uv[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), hit.plane_uv[1], 1e-4);
}

test "Kiln headless EGL pipeline produces byte-identical frames for Film, Stage gizmos, OLED, and straight alpha" {
    const allocator = std.testing.allocator;
    var egl = try kiln.headless.egl.EglHeadless.init(.{ .width = 16, .height = 16, .format = .rgba8 });
    defer egl.deinit();
    const caps = gl_mod.GlCaps.queryLive();

    var pipeline = try pipe_mod.Pipeline.init(caps, 320, 180);
    defer pipeline.deinit();

    const tw: u32 = 256;
    const th: u32 = 144;
    const tex_px = try allocator.alloc(u8, tw * th * 4);
    defer allocator.free(tex_px);
    for (0..th) |y| {
        for (0..tw) |x| {
            const idx = (y * tw + x) * 4;
            const bright = ((x / 16) + (y / 16)) % 2 == 0;
            tex_px[idx + 0] = if (bright) 245 else 24;
            tex_px[idx + 1] = if (bright) 210 else 32;
            tex_px[idx + 2] = if (bright) 140 else 48;
            tex_px[idx + 3] = 255;
        }
    }

    var ui_tex = try tex_mod.UiTexture.uploadRgbaLinearMips(allocator, tw, th, tex_px, caps);
    defer ui_tex.deinit();
    const state_textures = [_]tex_mod.UiTexture{ ui_tex, ui_tex };

    var s = stage_mod.makePreset("det-test", .macro_reveal);
    s.surface.virtual_resolution = .{ 128, 72 };
    const eval = timeline_mod.evaluate(&s, 0.0, 0, 16.0 / 9.0);

    const buf_a = try allocator.alloc(u8, 320 * 180 * 4);
    defer allocator.free(buf_a);
    const buf_b = try allocator.alloc(u8, 320 * 180 * 4);
    defer allocator.free(buf_b);

    // 1. Film LCD RGB determinism
    const out_a = pipeline.renderFrame(&s, &eval, &state_textures, .film, .{ .dof_taps = 64 }, false);
    pipeline.readbackRgba8(out_a.fbo, buf_a);
    const out_b = pipeline.renderFrame(&s, &eval, &state_textures, .film, .{ .dof_taps = 64 }, false);
    pipeline.readbackRgba8(out_b.fbo, buf_b);
    try std.testing.expectEqualSlices(u8, buf_a, buf_b);

    // 2. Stage 3D Director View + Gizmos renders cleanly
    const out_stage = pipeline.renderFrame(&s, &eval, &state_textures, .stage, .{ .dof_taps = 64 }, false);
    pipeline.readbackRgba8(out_stage.fbo, buf_b);
    try std.testing.expect(!std.mem.eql(u8, buf_a, buf_b));

    // 3. OLED Diamond PenTile mode differs from LCD
    s.surface.subpixel_layout = "oled_stripe";
    const out_oled = pipeline.renderFrame(&s, &eval, &state_textures, .film, .{ .dof_taps = 64 }, false);
    pipeline.readbackRgba8(out_oled.fbo, buf_b);
    try std.testing.expect(!std.mem.eql(u8, buf_a, buf_b));

    // 4. Straight-alpha transparent hero pullback: corner alpha == 0, center alpha == 255
    const eval_hero = timeline_mod.evaluate(&s, 4.0, 240, 16.0 / 9.0);
    const out_alpha = pipeline.renderFrame(&s, &eval_hero, &state_textures, .film, .{ .dof_taps = 64 }, true);
    pipeline.readbackRgba8(out_alpha.fbo, buf_b);
    try std.testing.expectEqual(@as(u8, 0), buf_b[3]);
    const center_idx = (90 * 320 + 160) * 4;
    try std.testing.expectEqual(@as(u8, 255), buf_b[center_idx + 3]);
}

fn expectValidSingleLineRpc(allocator: std.mem.Allocator, raw: []const u8) !std.json.Parsed(std.json.Value) {
    try std.testing.expect(std.mem.indexOfScalar(u8, raw, '\n') == null);
    return try std.json.parseFromSlice(std.json.Value, allocator, raw, .{});
}

test "MCP server JSON-RPC 2.0 compliance, get_stage, snapshot, act, seek, and error paths" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(dir_path);
    const stage_path = try std.fs.path.join(allocator, &.{ dir_path, "stage.json" });
    defer allocator.free(stage_path);

    const preset = stage_mod.makePreset("mcp-test", .macro_reveal);
    try stage_mod.saveAtomic(allocator, stage_path, &preset);

    var srv = try mcp_server.McpServer.init(allocator, dir_path);
    defer srv.deinit();

    var out = std.ArrayList(u8).init(allocator);
    defer out.deinit();

    // 1. initialize (valid single-line JSON + instructions)
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}", out.writer());
    {
        var p = try expectValidSingleLineRpc(allocator, out.items);
        defer p.deinit();
        try std.testing.expect(p.value.object.get("result").?.object.get("instructions") != null);
    }

    // 2. tools/list exposes all 6 MCP tools on a single NDJSON line
    out.clearRetainingCapacity();
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}", out.writer());
    {
        var p = try expectValidSingleLineRpc(allocator, out.items);
        defer p.deinit();
        const tools = p.value.object.get("result").?.object.get("tools").?.array.items;
        try std.testing.expectEqual(@as(usize, 6), tools.len);
    }

    // 3. get_stage returns stage + parameter catalog
    out.clearRetainingCapacity();
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"get_stage\",\"arguments\":{}}}", out.writer());
    {
        var p = try expectValidSingleLineRpc(allocator, out.items);
        defer p.deinit();
        const res = p.value.object.get("result").?.object;
        try std.testing.expectEqual(false, res.get("isError").?.bool);
        const inner = res.get("content").?.array.items[0].object.get("text").?.string;
        try std.testing.expect(std.mem.indexOf(u8, inner, "\"parameters\":[") != null);
    }

    // 4. semantic snapshot returns raycasted framing & optics telemetry without GPU init
    out.clearRetainingCapacity();
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"snapshot\",\"arguments\":{}}}", out.writer());
    {
        var p = try expectValidSingleLineRpc(allocator, out.items);
        defer p.deinit();
        const inner = p.value.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
        var sp = try std.json.parseFromSlice(std.json.Value, allocator, inner, .{});
        defer sp.deinit();
        const cov = sp.value.object.get("framing").?.object.get("screen_coverage").?.float;
        try std.testing.expect(cov > 0.2 and cov <= 1.0);
        try std.testing.expect(!srv.egl_ready);
    }

    // 5. act: set_param + upsert_keyframe + upsert_cue persist atomically to stage.json
    out.clearRetainingCapacity();
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"set_param\",\"param\":\"surface.subpixel_layout\",\"value\":\"oled_stripe\"}}}", out.writer());
    {
        var p = try expectValidSingleLineRpc(allocator, out.items);
        defer p.deinit();
        try std.testing.expectEqual(false, p.value.object.get("result").?.object.get("isError").?.bool);
    }
    out.clearRetainingCapacity();
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"upsert_keyframe\",\"id\":\"mid_beat\",\"t_sec\":1.5,\"aperture_fstop\":1.8}}}", out.writer());
    {
        var p = try expectValidSingleLineRpc(allocator, out.items);
        defer p.deinit();
        try std.testing.expectEqual(false, p.value.object.get("result").?.object.get("isError").?.bool);
    }
    var disk = try stage_mod.loadFromFile(allocator, stage_path);
    defer disk.deinit();
    try std.testing.expectEqualStrings("oled_stripe", disk.stage().surface.subpixel_layout);
    try std.testing.expectEqual(@as(usize, 4), disk.stage().keyframes.len);

    // 6. seek by cue_id moves playhead to exact cue timestamp (2.0s)
    out.clearRetainingCapacity();
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"seek\",\"arguments\":{\"cue_id\":\"palette_open\"}}}", out.writer());
    {
        var p = try expectValidSingleLineRpc(allocator, out.items);
        defer p.deinit();
        try std.testing.expectApproxEqAbs(@as(f64, 2.0), srv.playhead_sec, 1e-6);
    }

    // 7. Error paths: negative width (no panic!), unknown tool (-32602), missing method with id (-32600)
    out.clearRetainingCapacity();
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/call\",\"params\":{\"name\":\"snapshot\",\"arguments\":{\"png_path\":\"/tmp/never.png\",\"width\":-50}}}", out.writer());
    {
        var p = try expectValidSingleLineRpc(allocator, out.items);
        defer p.deinit();
        try std.testing.expectEqual(true, p.value.object.get("result").?.object.get("isError").?.bool);
    }
    out.clearRetainingCapacity();
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"name\":\"bogus_tool\",\"arguments\":{}}}", out.writer());
    {
        var p = try expectValidSingleLineRpc(allocator, out.items);
        defer p.deinit();
        try std.testing.expectEqual(@as(i64, -32602), p.value.object.get("error").?.object.get("code").?.integer);
    }
    out.clearRetainingCapacity();
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":\"req-10\"}", out.writer());
    {
        var p = try expectValidSingleLineRpc(allocator, out.items);
        defer p.deinit();
        try std.testing.expectEqual(@as(i64, -32600), p.value.object.get("error").?.object.get("code").?.integer);
    }
}

test "verify_cues fraction parsing and stage finiteness validation" {
    try std.testing.expectApproxEqAbs(@as(f64, 59.94005994), verify_cues.parseFraction("60000/1001"), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f64, 60.0), verify_cues.parseFraction("60/1"), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 24.0), verify_cues.parseFraction("24"), 1e-6);

    var bad = stage_mod.makePreset("nan-check", .macro_reveal);
    bad.lens.aperture_fstop = std.math.nan(f32);
    try std.testing.expectError(error.NonFiniteParameter, bad.validate());
}

test "M4a: scored v0.2 bounce determinism, FPS independence, exact length, and stem null <= -120 dBFS" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(dir_path);

    const s60 = stage_mod.makeScoredPreset("scored-test", .macro_reveal);
    const stage_path = try std.fs.path.join(allocator, &.{ dir_path, "stage.json" });
    defer allocator.free(stage_path);
    try stage_mod.saveAtomic(allocator, stage_path, &s60);

    // Round-trip v0.2 JSON load + verify `solo` never appears in serialized JSON
    const raw_json = try std.fs.cwd().readFileAlloc(allocator, stage_path, 4 * 1024 * 1024);
    defer allocator.free(raw_json);
    try std.testing.expect(std.mem.indexOf(u8, raw_json, "\"solo\"") == null);

    var loaded = try stage_mod.loadFromFile(allocator, stage_path);
    defer loaded.deinit();
    try std.testing.expectEqualStrings("0.2", loaded.stage().schema_version);

    // 1. Two independent bounces produce bit-identical SHA-256
    var b1 = try audio_mixer.bounce(allocator, loaded.stage(), dir_path, 16.0 / 9.0, null);
    defer b1.deinit(allocator);
    var b2 = try audio_mixer.bounce(allocator, loaded.stage(), dir_path, 16.0 / 9.0, null);
    defer b2.deinit(allocator);

    try std.testing.expectEqualStrings(&b1.report.master_sha256, &b2.report.master_sha256);

    // 2. Exact integer sample count: 4.0s * 60fps * (48000/60) = 192000 samples
    try std.testing.expectEqual(@as(usize, 192_000), b1.master.frames);

    // 3. FPS independence: 24 fps produces exact same sample count & identical audio SHA-256
    var s24 = loaded.stage().*;
    s24.meta.fps = 24;
    var b24 = try audio_mixer.bounce(allocator, &s24, dir_path, 16.0 / 9.0, null);
    defer b24.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 192_000), b24.master.frames);
    try std.testing.expectEqualStrings(&b1.report.master_sha256, &b24.report.master_sha256);

    // 4. Stem null test: sum(dry stems) + reverb_return nulls against pre_master at <= -120 dBFS
    var max_err: f64 = 0.0;
    for (0..b1.pre_master.frames) |i| {
        var sum_l: f32 = 0.0;
        var sum_r: f32 = 0.0;
        for (b1.stems) |st| {
            if (!st.mute) {
                sum_l += st.dry.getL(i);
                sum_r += st.dry.getR(i);
            }
        }
        sum_l += b1.reverb_return.getL(i);
        sum_r += b1.reverb_return.getR(i);
        const err_l = @abs(@as(f64, sum_l) - @as(f64, b1.pre_master.getL(i)));
        const err_r = @abs(@as(f64, sum_r) - @as(f64, b1.pre_master.getR(i)));
        max_err = @max(max_err, @max(err_l, err_r));
    }
    try std.testing.expect(audio_dsp.linearToDb(max_err) <= -120.0);

    // 5. Camera ride actually moved smoothly on macro_reveal and hit salience was recorded
    try std.testing.expect(b1.report.telemetry_percentiles.camera_speed.max > 1.0);
    try std.testing.expect(b1.stems[1].rides.len == 1);
    try std.testing.expect(b1.stems[1].rides[0].max_val > b1.stems[1].rides[0].min_val + 100.0);
    try std.testing.expect(b1.report.stems[0].hit_salience.len >= 4);

    // 6. Sound Sheet PNG renders cleanly without EGL/GPU
    const sheet_path = try std.fs.path.join(allocator, &.{ dir_path, "out", "sound-sheet.png" });
    defer allocator.free(sheet_path);
    try audio_mixer.renderSoundSheet(allocator, loaded.stage(), &b1, sheet_path);
    const stat = try std.fs.cwd().statFile(sheet_path);
    try std.testing.expect(stat.size > 4096);
}

test "M4a: native BS.1770-4 meter agrees with FFmpeg ebur128 within 0.1 LU and enforces true-peak ceiling" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(dir_path);

    // 1. Synthetic 1 kHz stereo sine @ -20 dBFS (4 seconds @ 48 kHz)
    const frames: usize = 48_000 * 4;
    var sine = try audio_wav.StereoBuffer.initZero(allocator, frames);
    defer sine.deinit(allocator);
    const amp: f64 = audio_dsp.dbToLinear(-20.0);
    for (0..frames) |i| {
        const v: f32 = @floatCast(amp * @sin(2.0 * std.math.pi * 1000.0 * @as(f64, @floatFromInt(i)) / 48_000.0));
        sine.set(i, v, v);
    }
    const sine_path = try std.fs.path.join(allocator, &.{ dir_path, "sine.wav" });
    defer allocator.free(sine_path);
    try audio_wav.writeWavF32(allocator, sine_path, &sine);

    const native_sine = try audio_loud.measureBuffer(allocator, &sine, false);
    allocator.free(native_sine.short_term_10hz);
    const ff_sine = try verify_cues.probeLoudnessEbur128(allocator, sine_path);
    try std.testing.expectApproxEqAbs(ff_sine.integrated_lufs, @as(f64, native_sine.metrics.integrated_lufs), 0.1);

    // 2. Scored preset bounce normalized to -16 LUFS / -1.5 dBTP ceiling
    const s = stage_mod.makeScoredPreset("lufs-test", .macro_reveal);
    var b = try audio_mixer.bounce(allocator, &s, dir_path, 16.0 / 9.0, null);
    defer b.deinit(allocator);

    const audio_out = try std.fs.path.join(allocator, &.{ dir_path, "out", "audio" });
    defer allocator.free(audio_out);
    const master_wav = try audio_mixer.writeBounceOutputs(allocator, &b, audio_out, null, true);
    defer allocator.free(master_wav);

    const ff_master = try verify_cues.probeLoudnessEbur128(allocator, master_wav);
    try std.testing.expectApproxEqAbs(ff_master.integrated_lufs, @as(f64, b.report.master.integrated_lufs), 0.1);
    try std.testing.expectApproxEqAbs(@as(f64, -16.0), ff_master.integrated_lufs, 0.5);
    try std.testing.expect(ff_master.true_peak_dbtp <= -1.4);

    // 3. Cue-locked hit onset on printed ticks stem lands within +/- 1 ms of 2.000 s
    const ticks_wav = try std.fs.path.join(allocator, &.{ audio_out, "stems", "ticks.wav" });
    defer allocator.free(ticks_wav);
    var ticks_buf = try audio_wav.readWavStereo48k(allocator, ticks_wav);
    defer ticks_buf.deinit(allocator);
    // Look around sample 96000 (2.000 s) +/- 96 samples (2 ms)
    var peak_idx: usize = 96_000;
    var peak_val: f32 = 0.0;
    for (95_900..96_480) |idx| {
        const v = @max(@abs(ticks_buf.getL(idx)), @abs(ticks_buf.getR(idx)));
        if (v > peak_val) {
            peak_val = v;
            peak_idx = idx;
        }
    }
    try std.testing.expect(peak_val > 0.05);
    // Onset energy starts right at 96000 (within 1 ms = 48 samples of transient start)
    var first_onset: usize = 96_480;
    for (95_900..96_480) |idx| {
        const v = @max(@abs(ticks_buf.getL(idx)), @abs(ticks_buf.getR(idx)));
        if (v > peak_val * 0.15) {
            first_onset = idx;
            break;
        }
    }
    const diff_samples: isize = @as(isize, @intCast(first_onset)) - 96_000;
    try std.testing.expect(@abs(diff_samples) <= 48);
}

test "M4a: legacy v0.1 single-path bed honors offset_sec & gain_db and round-trips as v0.1" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(dir_path);

    // Write a short 48 kHz impulse WAV bed
    var bed = try audio_wav.StereoBuffer.initZero(allocator, 48_000 * 2);
    defer bed.deinit(allocator);
    for (0..240) |i| {
        bed.set(i, 0.8, 0.8);
    }
    const bed_path = try std.fs.path.join(allocator, &.{ dir_path, "bed.wav" });
    defer allocator.free(bed_path);
    try audio_wav.writeWavF32(allocator, bed_path, &bed);

    var s = stage_mod.makePreset("legacy-bed", .macro_reveal);
    s.meta.duration_sec = 2.0;
    s.audio = .{
        .path = "bed.wav",
        .offset_sec = 0.5,
        .gain_db = -6.0,
    };
    const stage_path = try std.fs.path.join(allocator, &.{ dir_path, "stage.json" });
    defer allocator.free(stage_path);
    try stage_mod.saveAtomic(allocator, stage_path, &s);

    var loaded = try stage_mod.loadFromFile(allocator, stage_path);
    defer loaded.deinit();
    try std.testing.expectEqualStrings("0.1", loaded.stage().schema_version);
    try std.testing.expect(loaded.stage().audio.?.stems == null);

    var b = try audio_mixer.bounce(allocator, loaded.stage(), dir_path, 16.0 / 9.0, null);
    defer b.deinit(allocator);
    // Before 0.5 s (sample 24000) should be silent; at 0.5 s amplitude should be ~0.8 * 10^(-6/20) ≈ 0.40
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), b.master.getL(100), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.40095), b.master.getL(24_010), 0.01);
}

test "M4a: MCP telemetry snapshot, sound-sheet render, audio act, and solo rejection" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(dir_path);
    const stage_path = try std.fs.path.join(allocator, &.{ dir_path, "stage.json" });
    defer allocator.free(stage_path);

    const scored = stage_mod.makeScoredPreset("mcp-sound", .macro_reveal);
    try stage_mod.saveAtomic(allocator, stage_path, &scored);

    var srv = try mcp_server.McpServer.init(allocator, dir_path);
    defer srv.deinit();

    var out = std.ArrayList(u8).init(allocator);
    defer out.deinit();

    // 1. snapshot includes camera telemetry and stem count without GPU init
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"snapshot\",\"arguments\":{}}}", out.writer());
    {
        var p = try expectValidSingleLineRpc(allocator, out.items);
        defer p.deinit();
        const inner = p.value.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
        var sp = try std.json.parseFromSlice(std.json.Value, allocator, inner, .{});
        defer sp.deinit();
        try std.testing.expect(sp.value.object.get("telemetry") != null);
        try std.testing.expectEqual(@as(i64, 3), sp.value.object.get("counts").?.object.get("stems").?.integer);
        try std.testing.expect(!srv.egl_ready);
    }

    // 2. act set_stem_param updates gain_db and rejects persisting `solo`
    out.clearRetainingCapacity();
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"set_stem_param\",\"stem_id\":\"pull\",\"param\":\"gain_db\",\"value\":-3.5}}}", out.writer());
    {
        var p = try expectValidSingleLineRpc(allocator, out.items);
        defer p.deinit();
        try std.testing.expectEqual(false, p.value.object.get("result").?.object.get("isError").?.bool);
    }
    out.clearRetainingCapacity();
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"set_stem_param\",\"stem_id\":\"pull\",\"param\":\"solo\",\"value\":true}}}", out.writer());
    {
        var p = try expectValidSingleLineRpc(allocator, out.items);
        defer p.deinit();
        try std.testing.expectEqual(true, p.value.object.get("result").?.object.get("isError").?.bool);
    }

    // 3. render mode=bounce returns audio_report without EGL
    const wav_out = try std.fs.path.join(allocator, &.{ dir_path, "out", "audio", "master.wav" });
    defer allocator.free(wav_out);
    const req = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{{\"name\":\"render\",\"arguments\":{{\"mode\":\"bounce\",\"out_path\":{}}}}}}}", .{std.json.fmt(wav_out, .{})});
    defer allocator.free(req);
    out.clearRetainingCapacity();
    try srv.handleJsonLine(req, out.writer());
    {
        var p = try expectValidSingleLineRpc(allocator, out.items);
        defer p.deinit();
        try std.testing.expectEqual(false, p.value.object.get("result").?.object.get("isError").?.bool);
        try std.testing.expect(!srv.egl_ready);
    }
}

test "M4a: stepped camera-speed modulation through TPT SVF stays smooth and click-free" {
    const allocator = std.testing.allocator;
    // Construct a stage with an abrupt velocity step at t = 1.0 s (stationary -> fast linear jump)
    var s = stage_mod.makeScoredPreset("step-test", .macro_reveal);
    s.meta.duration_sec = 2.0;
    const kfs = [_]stage_mod.Keyframe{
        .{ .id = "hold0", .t_sec = 0.0, .easing = "linear", .camera = .{ .position = .{ 0, 0, 1.0 }, .target = .{ 0, 0, 0 } } },
        .{ .id = "hold1", .t_sec = 1.0, .easing = "linear", .camera = .{ .position = .{ 0, 0, 1.0 }, .target = .{ 0, 0, 0 } } },
        .{ .id = "jump", .t_sec = 2.0, .easing = "linear", .camera = .{ .position = .{ 0, 0, 5.0 }, .target = .{ 0, 0, 0 } } },
    };
    s.keyframes = &kfs;

    var track = try audio_mod.TelemetryTrack.bake(allocator, &s, 48_000 * 2, 16.0 / 9.0);
    defer track.deinit(allocator);

    var ride = try audio_mod.bakeRide(allocator, &track, .{
        .param = "lowpass_hz",
        .from = "camera.speed",
        .in = .{ 0.0, 4.0 },
        .out = .{ 100.0, 2000.0 },
        .curve = "exp",
        .attack_sec = 0.25,
        .release_sec = 1.0,
    });
    defer ride.deinit(allocator);

    // Feed a constant 220 Hz sine through the camera-modulated TPT SVF and verify zero spikes/clicks
    var svf = audio_dsp.TptSvf{};
    var prev: f64 = 0.0;
    var max_step: f64 = 0.0;
    for (0..96_000) |i| {
        const fc = ride.sampleAt(i);
        const x = 0.4 * @sin(2.0 * std.math.pi * 220.0 * @as(f64, @floatFromInt(i)) / 48_000.0);
        const y = svf.process(x, fc, 2.0, .lowpass);
        try std.testing.expect(std.math.isFinite(y));
        if (i > 100) {
            max_step = @max(max_step, @abs(y - prev));
        }
        prev = y;
    }
    // Smooth 220 Hz sine through stable SVF should have small sample-to-sample derivative (no clicks)
    try std.testing.expect(max_step < 0.06);
}

test "M4b: LiveMix unmodified playback matches offline bounce byte-for-byte, session-only solo isolates stems" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(dir_path);

    const s = stage_mod.makeScoredPreset("livemix-test", .macro_reveal);
    var mix = audio_live.LiveMix.init(allocator);
    defer mix.deinit();

    const bounced = mix.tick(&s, dir_path, 16.0 / 9.0, 1, true);
    try std.testing.expect(bounced);
    try std.testing.expect(mix.hasAudio());

    // 1. Unmodified playback buffer is identical to offline bounce master
    var offline = try audio_mixer.bounce(allocator, &s, dir_path, 16.0 / 9.0, null);
    defer offline.deinit(allocator);
    const pb = mix.playbackBuffer() orelse return error.MissingPlaybackBuffer;
    try std.testing.expectEqualSlices(f32, offline.master.samples, pb.samples);

    // 2. Live camera ride readout at t = 2.2 s is above base cutoff (camera moving fast)
    const live_lp = mix.liveRideValue(1, .lowpass_hz, 2.2) orelse return error.MissingRideValue;
    try std.testing.expect(live_lp > 150.0);

    // 3. Session-only solo isolates stem 0 (`ticks`) and mutes other stems in playhead metering
    mix.toggleSolo(0);
    try std.testing.expect(mix.isSolo(0));
    const lv_solo = mix.levelsAt(2.0);
    try std.testing.expect(lv_solo.stem_db[0] > -30.0);
    try std.testing.expect(lv_solo.stem_db[1] <= -119.0);
    try std.testing.expect(lv_solo.reverb_db <= -119.0);

    mix.clearSolo();
    try std.testing.expect(!mix.isSolo(0));
    const lv_full = mix.levelsAt(2.0);
    try std.testing.expect(lv_full.stem_db[1] > -30.0);
    try std.testing.expect(lv_full.reverb_db > -45.0);
}

test "capture CLI flags default use_gpu=false and enable --gpu cleanly" {
    const allocator = std.testing.allocator;

    const default_args = [_][]const u8{ "https://example.com", "--dir", "/tmp/d", "--scale", "3", "--wait-ms", "1500" };
    const d_opts = try capture_mod.parseCliArgs(&default_args);
    try std.testing.expectEqual(false, d_opts.use_gpu);
    try std.testing.expectEqual(@as(u32, 3), d_opts.scale);
    try std.testing.expectEqual(@as(u32, 1500), d_opts.wait_ms);
    const d_json = try capture_mod.serializeConfigJson(allocator, d_opts, "/tmp/d/frames");
    defer allocator.free(d_json);
    try std.testing.expect(std.mem.indexOf(u8, d_json, "\"useGpu\":false") != null);

    const gpu_args = [_][]const u8{ "https://variant.com/", "--dir", "/tmp/v", "--gpu", "--size", "1440x900", "--scale", "4" };
    const g_opts = try capture_mod.parseCliArgs(&gpu_args);
    try std.testing.expectEqual(true, g_opts.use_gpu);
    try std.testing.expectEqual(@as(u32, 1440), g_opts.width);
    try std.testing.expectEqual(@as(u32, 900), g_opts.height);
    try std.testing.expectEqual(@as(u32, 4), g_opts.scale);
    const g_json = try capture_mod.serializeConfigJson(allocator, g_opts, "/tmp/v/frames");
    defer allocator.free(g_json);
    try std.testing.expect(std.mem.indexOf(u8, g_json, "\"useGpu\":true") != null);

    const bad_args = [_][]const u8{ "https://example.com", "--bogus" };
    try std.testing.expectError(error.UnknownFlag, capture_mod.parseCliArgs(&bad_args));
}

fn argvContainsPair(argv: []const []const u8, flag: []const u8, val: []const u8) bool {
    var i: usize = 0;
    while (i + 1 < argv.len) : (i += 1) {
        if (std.mem.eql(u8, argv[i], flag) and std.mem.eql(u8, argv[i + 1], val)) return true;
    }
    return false;
}

fn argvValueAfter(argv: []const []const u8, flag: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i + 1 < argv.len) : (i += 1) {
        if (std.mem.eql(u8, argv[i], flag)) return argv[i + 1];
    }
    return null;
}

test "Kiln v0.3.0 readback format selection and ffmpeg arg generation (NV12, RGBA16 ProRes, RGBA8 fallback)" {
    const allocator = std.testing.allocator;

    // 1. Format selection
    try std.testing.expectEqual(kiln.headless.readback.PixelFormat.nv12, render_4k.desiredReadbackFormat(.h264, 3840, 2160));
    try std.testing.expectEqual(kiln.headless.readback.PixelFormat.nv12, render_4k.desiredReadbackFormat(.h264, 1920, 1080));
    // Non-multiple-of-4 width cleanly falls back to rgba8 for H.264
    try std.testing.expectEqual(kiln.headless.readback.PixelFormat.rgba8, render_4k.desiredReadbackFormat(.h264, 1922, 1080));
    try std.testing.expectEqual(kiln.headless.readback.PixelFormat.rgba16_from_half_float, render_4k.desiredReadbackFormat(.prores4444, 3840, 2160));

    // 2. H.264 GPU NV12: raw nv12 input, BT.709 setparams, NO vflip, NO software RGB->YUV scale
    {
        var argv = std.ArrayList([]const u8).init(allocator);
        defer argv.deinit();
        try render_4k.appendFfmpegArgs(&argv, .{
            .readback_path = .nv12_gpu,
            .codec = .h264,
            .transparent = false,
            .size_str = "3840x2160",
            .fps_str = "60",
            .audio_master_wav = "/tmp/master.wav",
            .out_path = "/tmp/out.mp4",
        });
        try std.testing.expect(argvContainsPair(argv.items, "-pix_fmt", "nv12"));
        try std.testing.expect(argvContainsPair(argv.items, "-pix_fmt", "yuv420p"));
        try std.testing.expect(argvContainsPair(argv.items, "-colorspace", "bt709"));
        try std.testing.expect(argvContainsPair(argv.items, "-c:a", "aac"));
        const vf = argvValueAfter(argv.items, "-vf") orelse return error.MissingVf;
        try std.testing.expect(std.mem.indexOf(u8, vf, "vflip") == null);
        try std.testing.expect(std.mem.indexOf(u8, vf, "scale=") == null);
        try std.testing.expect(std.mem.indexOf(u8, vf, "setparams=") != null);
    }

    // 3. ProRes 4444 transparent (rgba16_gpu): raw rgba64le input, yuva444p10le output, pcm_s24le audio, NO vflip
    {
        var argv = std.ArrayList([]const u8).init(allocator);
        defer argv.deinit();
        try render_4k.appendFfmpegArgs(&argv, .{
            .readback_path = .rgba16_gpu,
            .codec = .prores4444,
            .transparent = true,
            .size_str = "1920x1080",
            .fps_str = "60",
            .audio_master_wav = "/tmp/master.wav",
            .out_path = "/tmp/out.mov",
        });
        try std.testing.expect(argvContainsPair(argv.items, "-pix_fmt", "rgba64le"));
        try std.testing.expect(argvContainsPair(argv.items, "-pix_fmt", "yuva444p10le"));
        try std.testing.expect(argvContainsPair(argv.items, "-c:a", "pcm_s24le"));
        const vf = argvValueAfter(argv.items, "-vf") orelse return error.MissingVf;
        try std.testing.expect(std.mem.indexOf(u8, vf, "vflip") == null);
        try std.testing.expect(std.mem.indexOf(u8, vf, "scale=out_color_matrix=bt709") != null);
    }

    // 4. ProRes 4444 opaque: yuv444p10le output
    {
        var argv = std.ArrayList([]const u8).init(allocator);
        defer argv.deinit();
        try render_4k.appendFfmpegArgs(&argv, .{
            .readback_path = .rgba16_gpu,
            .codec = .prores4444,
            .transparent = false,
            .size_str = "1920x1080",
            .fps_str = "60",
            .out_path = "/tmp/out.mov",
        });
        try std.testing.expect(argvContainsPair(argv.items, "-pix_fmt", "yuv444p10le"));
    }

    // 5. H.264 RGBA8 fallback still keeps vflip + scale
    {
        var argv = std.ArrayList([]const u8).init(allocator);
        defer argv.deinit();
        try render_4k.appendFfmpegArgs(&argv, .{
            .readback_path = .rgba8_cpu,
            .codec = .h264,
            .transparent = false,
            .size_str = "1922x1080",
            .fps_str = "60",
            .out_path = "/tmp/out.mp4",
        });
        try std.testing.expect(argvContainsPair(argv.items, "-pix_fmt", "rgba"));
        const vf = argvValueAfter(argv.items, "-vf") orelse return error.MissingVf;
        try std.testing.expect(std.mem.indexOf(u8, vf, "vflip,") != null);
    }
}

test "animated video UI states: probe, deterministic seek/stream decode, and 3D GPU motion" {
    const allocator = std.testing.allocator;

    // Extension & timing helpers
    try std.testing.expect(video_source.isVideoPath("frames/demo.mp4"));
    try std.testing.expect(video_source.isVideoPath("frames/CLIP.MOV"));
    try std.testing.expect(video_source.isVideoPath("frames/screen.webm"));
    try std.testing.expect(!video_source.isVideoPath("frames/01-studio.png"));
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), video_source.stateLocalTime(0.5, 1.0), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.75), video_source.stateLocalTime(1.75, 1.0), 1e-9);
    try std.testing.expectEqual(@as(u64, 15), video_source.videoFrameIndex(0.5, 30.0));

    // Generate a tiny deterministic 1-second animated MP4 via ffmpeg:
    // Moving bright cyan bar sweeping left->right across a dark UI background at 30fps (320x180).
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(dir_path);
    const frames_dir = try std.fs.path.join(allocator, &.{ dir_path, "frames" });
    defer allocator.free(frames_dir);
    try std.fs.cwd().makePath(frames_dir);
    const clip_path = try std.fs.path.join(allocator, &.{ frames_dir, "ui-anim.mp4" });
    defer allocator.free(clip_path);

    const gen = try std.process.Child.run(.{
        .allocator = allocator,
        .argv = &.{
            "ffmpeg",
            "-y",
            "-v",
            "error",
            "-f",
            "lavfi",
            "-i",
            "color=c=#101828:s=320x180:r=30:d=1.0",
            "-f",
            "lavfi",
            "-i",
            "color=c=#38bdf8:s=60x120:r=30:d=1.0",
            "-filter_complex",
            "[0:v][1:v]overlay=x='t*240':y=30",
            "-c:v",
            "libx264",
            "-pix_fmt",
            "yuv420p",
            clip_path,
        },
        .max_output_bytes = 64 * 1024,
    });
    defer allocator.free(gen.stdout);
    defer allocator.free(gen.stderr);
    try std.testing.expect(gen.term == .Exited and gen.term.Exited == 0);

    // 1. ffprobe dimensions, fps, duration, and pre-EGL aspect ratio
    const info = try video_source.probeVideo(allocator, clip_path);
    try std.testing.expectEqual(@as(u32, 320), info.width);
    try std.testing.expectEqual(@as(u32, 180), info.height);
    try std.testing.expectApproxEqAbs(@as(f64, 30.0), info.fps, 0.5);
    try std.testing.expect(info.duration_sec >= 0.9);
    try std.testing.expectApproxEqAbs(@as(f32, 16.0 / 9.0), info.aspect(), 0.01);

    // 2. Frame-exact single-frame decode shows clear pixel motion between t=0.05s and t=0.65s
    const px0 = try allocator.alloc(u8, info.frameBytes());
    defer allocator.free(px0);
    const px1 = try allocator.alloc(u8, info.frameBytes());
    defer allocator.free(px1);
    try video_source.decodeFrameAt(allocator, clip_path, info, 0.05, px0);
    try video_source.decodeFrameAt(allocator, clip_path, info, 0.65, px1);
    try std.testing.expect(!std.mem.eql(u8, px0, px1));

    // 3. Sequential VideoStream advances deterministically and holds last frame past EOF
    var vs = try video_source.VideoStream.init(allocator, clip_path, info, 30);
    defer vs.deinit();
    const s0 = try allocator.dupe(u8, try vs.frameForLocalTime(0.0));
    defer allocator.free(s0);
    const s1 = try allocator.dupe(u8, try vs.frameForLocalTime(0.6));
    defer allocator.free(s1);
    try std.testing.expect(!std.mem.eql(u8, s0, s1));
    const s_eof = try vs.frameForLocalTime(2.5);
    try std.testing.expectEqual(info.frameBytes(), s_eof.len);

    // 4. End-to-end 3D GPU pipeline with StateMediaSet: fixed camera, video moves inside UI plane
    var s = stage_mod.makePreset("video-state-test", .hero_tilt);
    s.meta.fps = 30;
    s.meta.duration_sec = 1.0;
    const states = [_]stage_mod.UiState{
        .{ .id = "anim", .label = "Animated UI", .t_sec = 0.0, .source = "frames/ui-anim.mp4" },
    };
    const kfs = [_]stage_mod.Keyframe{
        .{ .id = "fixed", .t_sec = 0.0, .camera = .{ .position = .{ 0.0, 0.0, 1.5 }, .target = .{ 0.0, 0.0, 0.0 } } },
    };
    s.states = &states;
    s.keyframes = &kfs;
    s.cues = &.{};
    s.film.grain_amount = 0.0; // zero grain so only UI video motion changes pixels

    const stage_path = try std.fs.path.join(allocator, &.{ dir_path, "stage.json" });
    defer allocator.free(stage_path);
    try stage_mod.saveAtomic(allocator, stage_path, &s);

    // StageSession discovers video aspect cleanly before EGL init
    var sess = try watcher_mod.StageSession.init(allocator, dir_path);
    defer sess.deinit();
    try std.testing.expectApproxEqAbs(@as(f32, 16.0 / 9.0), sess.plane_aspect, 0.01);

    var egl = try kiln.headless.egl.EglHeadless.init(.{ .width = 16, .height = 16, .format = .rgba8 });
    defer egl.deinit();
    const caps = gl_mod.GlCaps.queryLive();
    var pipeline = try pipe_mod.Pipeline.init(caps, 320, 180);
    defer pipeline.deinit();

    var media = try video_source.StateMediaSet.init(allocator, dir_path, s.states, caps, s.meta.fps, true);
    defer media.deinit(true);
    try std.testing.expect(media.hasVideoStates());

    const out_a = try allocator.alloc(u8, 320 * 180 * 4);
    defer allocator.free(out_a);
    const out_b = try allocator.alloc(u8, 320 * 180 * 4);
    defer allocator.free(out_b);

    const eval0 = timeline_mod.evaluate(&s, 0.0, 0, media.planeAspect());
    try media.updateForEval(s.states, &eval0);
    const r0 = pipeline.renderFrame(&s, &eval0, media.textures, .film, .{ .dof_taps = 32 }, false);
    pipeline.readbackRgba8(r0.fbo, out_a);

    const eval1 = timeline_mod.evaluate(&s, 0.6, 18, media.planeAspect());
    try media.updateForEval(s.states, &eval1);
    const r1 = pipeline.renderFrame(&s, &eval1, media.textures, .film, .{ .dof_taps = 32 }, false);
    pipeline.readbackRgba8(r1.fbo, out_b);

    // Measure actual pixel difference inside the rendered 3D UI plane (must be substantial!)
    var diff_pixels: usize = 0;
    var p_i: usize = 0;
    while (p_i < 320 * 180) : (p_i += 1) {
        const idx = p_i * 4;
        const dr = @abs(@as(i32, out_a[idx + 0]) - @as(i32, out_b[idx + 0]));
        const dg = @abs(@as(i32, out_a[idx + 1]) - @as(i32, out_b[idx + 1]));
        const db = @abs(@as(i32, out_a[idx + 2]) - @as(i32, out_b[idx + 2]));
        if (dr + dg + db > 40) diff_pixels += 1;
    }
    try std.testing.expect(diff_pixels > 1500);
}

test "Kiln v0.4.0 verifyStudioHeadless passes KILN-01 output_dir confinement for Film, Stage, Passes, and Sound" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(dir_path);
    const frames_dir = try std.fs.path.join(allocator, &.{ dir_path, "frames" });
    defer allocator.free(frames_dir);
    try std.fs.cwd().makePath(frames_dir);

    // Create two fast synthetic 320x180 PNG frames for the scored preset
    const tw: u32 = 320;
    const th: u32 = 180;
    const px = try allocator.alloc(u8, tw * th * 4);
    defer allocator.free(px);
    for (0..th) |y| {
        for (0..tw) |x| {
            const idx = (y * tw + x) * 4;
            px[idx + 0] = @intCast((x * 255) / tw);
            px[idx + 1] = @intCast((y * 255) / th);
            px[idx + 2] = 180;
            px[idx + 3] = 255;
        }
    }
    const f1 = try std.fs.path.join(allocator, &.{ frames_dir, "01-studio.png" });
    defer allocator.free(f1);
    const f2 = try std.fs.path.join(allocator, &.{ frames_dir, "02-command-palette.png" });
    defer allocator.free(f2);
    try kiln.headless.png.writePng(allocator, f1, @intCast(tw), @intCast(th), px);
    try kiln.headless.png.writePng(allocator, f2, @intCast(tw), @intCast(th), px);

    const scored = stage_mod.makeScoredPreset("studio-v040-test", .macro_reveal);
    const stage_path = try std.fs.path.join(allocator, &.{ dir_path, "stage.json" });
    defer allocator.free(stage_path);
    try stage_mod.saveAtomic(allocator, stage_path, &scored);

    const verify_dir = try std.fs.path.join(allocator, &.{ dir_path, "verify-out" });
    defer allocator.free(verify_dir);

    const summary = try studio_app.verifyStudioHeadlessQuiet(allocator, dir_path, verify_dir);
    try std.testing.expect(summary.prepare_calls > 0);
    try std.testing.expectEqual(@as(u64, 1), summary.focus_clicks);

    for ([_][]const u8{ "studio-film.png", "studio-stage.png", "studio-passes.png", "studio-sound.png" }) |name| {
        const p = try std.fs.path.join(allocator, &.{ verify_dir, name });
        defer allocator.free(p);
        const st = try std.fs.cwd().statFile(p);
        try std.testing.expect(st.size > 4096);
    }
}
