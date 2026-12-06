const std = @import("std");
const kiln = @import("kiln");
const stage_mod = @import("project/stage.zig");
const timeline_mod = @import("project/timeline.zig");
const watcher_mod = @import("project/watcher.zig");
const cam_mod = @import("renderer/camera.zig");
const gl_mod = @import("renderer/gl.zig");
const pipe_mod = @import("renderer/pipeline.zig");
const tex_mod = @import("renderer/textures.zig");
const mcp_server = @import("mcp/server.zig");
const verify_cues = @import("export/verify_cues.zig");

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
