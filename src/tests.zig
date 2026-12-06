const std = @import("std");
const stage_mod = @import("project/stage.zig");
const timeline_mod = @import("project/timeline.zig");
const cam_mod = @import("renderer/camera.zig");
const egl_mod = @import("renderer/egl_headless.zig");
const pipe_mod = @import("renderer/pipeline.zig");
const tex_mod = @import("renderer/textures.zig");

test "stage preset save and reload round-trip" {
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
    try std.testing.expectEqual(@as(usize, 2), loaded.stage().states.len);
    try std.testing.expectEqual(@as(usize, 3), loaded.stage().keyframes.len);
}

test "timeline state crossfade and camera focus-point view-depth resolution" {
    const preset = stage_mod.makePreset("t", .macro_reveal);

    // At t=0: state 0, mix 0
    const f0 = timeline_mod.evaluate(&preset, 0.0, 0, 16.0 / 9.0);
    try std.testing.expectEqual(@as(usize, 0), f0.curr_state_idx);
    try std.testing.expectEqual(@as(f32, 0.0), f0.transition_mix);
    try std.testing.expect(f0.focus_distance_m > 0.2 and f0.focus_distance_m < 0.8);

    // Mid-crossfade at t=2.1 (state 1 starts at 2.0 with 0.20s crossfade)
    const f_mid = timeline_mod.evaluate(&preset, 2.1, 126, 16.0 / 9.0);
    try std.testing.expectEqual(@as(usize, 0), f_mid.curr_state_idx);
    try std.testing.expectEqual(@as(usize, 1), f_mid.next_state_idx);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), f_mid.transition_mix, 0.01);

    // After crossfade settles
    const f_after = timeline_mod.evaluate(&preset, 2.5, 150, 16.0 / 9.0);
    try std.testing.expectEqual(@as(usize, 1), f_after.curr_state_idx);
    try std.testing.expectEqual(@as(f32, 0.0), f_after.transition_mix);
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

test "headless EGL 5-pass pipeline produces byte-identical deterministic frames" {
    const allocator = std.testing.allocator;
    var egl = try egl_mod.EglHeadless.init();
    defer egl.deinit();

    var pipeline = try pipe_mod.Pipeline.init(egl.caps, 320, 180);
    defer pipeline.deinit();

    // Synthetic crisp high-contrast checkerboard UI texture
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

    var ui_tex = try tex_mod.UiTexture.uploadRgbaLinearMips(allocator, tw, th, tex_px, egl.caps);
    defer ui_tex.deinit();
    const state_textures = [_]tex_mod.UiTexture{ ui_tex, ui_tex };

    const s = stage_mod.makePreset("det-test", .macro_reveal);
    const eval = timeline_mod.evaluate(&s, 0.0, 0, 16.0 / 9.0);

    const buf_a = try allocator.alloc(u8, 320 * 180 * 4);
    defer allocator.free(buf_a);
    const buf_b = try allocator.alloc(u8, 320 * 180 * 4);
    defer allocator.free(buf_b);

    const fbo_a = pipeline.renderFrame(&s, &eval, &state_textures, .film, .{ .dof_taps = 64 }, false);
    pipeline.readbackRgba8(fbo_a, buf_a);

    const fbo_b = pipeline.renderFrame(&s, &eval, &state_textures, .film, .{ .dof_taps = 64 }, false);
    pipeline.readbackRgba8(fbo_b, buf_b);

    // Determinism invariant: identical inputs produce byte-identical output pixels
    try std.testing.expectEqualSlices(u8, buf_a, buf_b);

    // Non-blank sanity check: ensure UI light + subpixels actually rendered
    var max_luma: u8 = 0;
    var i: usize = 0;
    while (i < buf_a.len) : (i += 4) {
        max_luma = @max(max_luma, @max(buf_a[i], @max(buf_a[i + 1], buf_a[i + 2])));
    }
    try std.testing.expect(max_luma > 100);
}
