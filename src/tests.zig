const std = @import("std");
const build_options = @import("build_options");
const kiln = @import("kiln");
const stage_mod = @import("project/stage.zig");
const sample_assets = @import("project/sample_assets.zig");
const safe_fs = @import("project/safe_fs.zig");
const timeline_mod = @import("project/timeline.zig");
const watcher_mod = @import("project/watcher.zig");
const cam_mod = @import("renderer/camera.zig");
const gl_mod = @import("renderer/gl.zig");
const shaders_mod = @import("renderer/shaders.zig");
const gizmos_mod = @import("renderer/gizmos.zig");
const pipe_mod = @import("renderer/pipeline.zig");
const png_io = @import("renderer/png_io.zig");
const tex_mod = @import("renderer/textures.zig");
const video_source = @import("renderer/video_source.zig");
const mcp_server = @import("mcp/server.zig");
const agent_bridge = @import("agent/bridge.zig");
const agent_domain = @import("agent/domain.zig");
const capture_mod = @import("capture/capture.zig");
const render_4k = @import("export/render_4k.zig");
const studio_app = @import("studio/app.zig");
const studio_recorder = @import("studio/recorder.zig");
const export_job = @import("studio/export_job.zig");
const edit_mod = @import("project/edit.zig");
const verify_cues = @import("export/verify_cues.zig");
const audio_wav = @import("audio/wav.zig");
const audio_dsp = @import("audio/dsp.zig");
const audio_mod = @import("audio/modulation.zig");
const audio_loud = @import("audio/loudness.zig");
const audio_mixer = @import("audio/mixer.zig");
const audio_live = @import("audio/live_mix.zig");

// ---------------------------------------------------------------------------
// Shared test helpers
// ---------------------------------------------------------------------------

/// Tests that need a GPU (headless EGL) or ffmpeg/ffprobe skip when those are
/// missing. Set DOLLY_TEST_STRICT=1 (CI does) to turn those skips into failures.
fn strictIntegration() bool {
    return std.c.getenv("DOLLY_TEST_STRICT") != null;
}

fn jsonFloat(v: std.json.Value) !f64 {
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => error.ExpectedNumber,
    };
}

/// Headless EGL context, or `error.SkipZigTest` when no EGL/GLES stack is available.
fn initEglOrSkip() !kiln.headless.egl.EglHeadless {
    gl_mod.preferSyncSoftwareJit();
    return kiln.headless.egl.EglHeadless.init(.{ .width = 16, .height = 16, .format = .rgba8 }) catch |err| {
        if (strictIntegration()) return err;
        return error.SkipZigTest;
    };
}

/// Apple's OpenGL Software Renderer: the only GL on GitHub's GPU-less macOS runners.
fn isAppleSoftwareRenderer(renderer: []const u8) bool {
    return gl_mod.is_macos and std.mem.find(u8, renderer, "Software") != null;
}

/// Map "ffmpeg/ffprobe not on PATH" (`error.FileNotFound` from `Child.run`) to a skip.
fn skipIfToolMissing(err: anyerror) anyerror {
    if (err == error.FileNotFound and !strictIntegration()) return error.SkipZigTest;
    return err;
}

/// A temp project directory with `stage.json`, freed with `deinit`.
const TestProject = struct {
    tmp: std.testing.TmpDir,
    dir_path: [:0]const u8,
    stage_path: []const u8,

    fn init(stage: ?*const stage_mod.Stage) !TestProject {
        const allocator = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
        errdefer allocator.free(dir_path);
        const stage_path = try std.Io.Dir.path.join(allocator, &.{ dir_path, "stage.json" });
        errdefer allocator.free(stage_path);
        if (stage) |s| try stage_mod.saveAtomic(allocator, stage_path, s);
        return .{ .tmp = tmp, .dir_path = dir_path, .stage_path = stage_path };
    }

    /// `dir_path` joined with `parts`; caller frees with `std.testing.allocator`.
    fn path(self: *const TestProject, parts: []const []const u8) ![]u8 {
        var buf: [8][]const u8 = undefined;
        buf[0] = self.dir_path;
        @memcpy(buf[1..][0..parts.len], parts);
        return std.Io.Dir.path.join(std.testing.allocator, buf[0 .. parts.len + 1]);
    }

    fn deinit(self: *TestProject) void {
        std.testing.allocator.free(self.stage_path);
        std.testing.allocator.free(self.dir_path);
        self.tmp.cleanup();
    }
};

/// One scored `macro_reveal` bounce shared by tests that only read it.
/// A full bounce (FFT reverb, two-pass loudness, 4x true-peak limiter) is the
/// dominant cost in this suite, so it is computed once per test binary. Audio
/// depends only on `meta.seed`, never on `meta.name` or the project directory.
/// Uses `c_allocator` because it outlives each test's leak-checked allocator.
var shared_scored_bounce: ?audio_mixer.BounceResult = null;

fn sharedScoredBounce() !*const audio_mixer.BounceResult {
    if (shared_scored_bounce == null) {
        const s = stage_mod.makeScoredPreset("shared-scored", .macro_reveal);
        shared_scored_bounce = try audio_mixer.bounce(std.heap.c_allocator, &s, ".", 16.0 / 9.0, null);
    }
    return &shared_scored_bounce.?;
}

// ---------------------------------------------------------------------------
// Stage, timeline, camera
// ---------------------------------------------------------------------------

test "stage preset save, reload, and sorted-timestamp validation" {
    const allocator = std.testing.allocator;
    const preset = stage_mod.makePreset("unit-test-stage", .macro_reveal);
    var proj = try TestProject.init(&preset);
    defer proj.deinit();

    var loaded = try stage_mod.loadFromFile(allocator, proj.stage_path);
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
    const preset = stage_mod.makePreset("sync-test", .macro_reveal);
    var proj = try TestProject.init(&preset);
    defer proj.deinit();

    var sess = try watcher_mod.StageSession.init(allocator, proj.dir_path);
    defer sess.deinit();

    // 1. UI mutation -> atomic save
    sess.current.film.bloom_intensity = 0.42;
    sess.markDirty();
    try sess.flushSave();
    try std.testing.expect(!sess.dirty);

    // 2. External edit (agent/human modifies stage.json with different content & bumped mtime)
    var ext = sess.current;
    ext.lens.focal_length_mm = 105.0;
    try stage_mod.saveAtomic(allocator, proj.stage_path, &ext);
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

// ---------------------------------------------------------------------------
// GPU pipeline (headless EGL; skipped without a GLES stack unless strict)
// ---------------------------------------------------------------------------

test "pipeline renders byte-identical Film frames, distinct Stage/OLED frames, and straight alpha" {
    const allocator = std.testing.allocator;
    var egl = try initEglOrSkip();
    defer egl.deinit();
    const caps = gl_mod.GlCaps.queryLive();
    if (isAppleSoftwareRenderer(caps.renderer)) {
        // Deferred LLVM JIT on Apple's Software Renderer makes identical draws drift by
        // 1 LSB; byte-identical frames need GLLLVM_SYNC_JIT=1 before the first context.
        const v = if (std.c.getenv("GLLLVM_SYNC_JIT")) |p| std.mem.span(p) else "";
        try std.testing.expectEqualStrings("1", v);
    }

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

// ---------------------------------------------------------------------------
// MCP server
// ---------------------------------------------------------------------------

fn expectValidSingleLineRpc(allocator: std.mem.Allocator, raw: []const u8) !std.json.Parsed(std.json.Value) {
    try std.testing.expect(std.mem.findScalar(u8, raw, '\n') == null);
    return try std.json.parseFromSlice(std.json.Value, allocator, raw, .{});
}

test "MCP server JSON-RPC 2.0 compliance, get_stage, snapshot, act, seek, and error paths" {
    const allocator = std.testing.allocator;
    const preset = stage_mod.makePreset("mcp-test", .macro_reveal);
    var proj = try TestProject.init(&preset);
    defer proj.deinit();

    var srv = try mcp_server.McpServer.init(allocator, proj.dir_path);
    defer srv.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    // 1. initialize (valid single-line JSON + instructions)
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}", &out.writer);
    {
        var p = try expectValidSingleLineRpc(allocator, out.written());
        defer p.deinit();
        const result = p.value.object.get("result").?.object;
        try std.testing.expect(result.get("instructions") != null);
        const info = result.get("serverInfo").?.object;
        try std.testing.expectEqualStrings("dolly", info.get("name").?.string);
        try std.testing.expectEqualStrings(build_options.version, info.get("version").?.string);
    }

    // 2. tools/list exposes all 6 Dolly tools + 5 Kiln built-in tools on a single NDJSON line
    out.clearRetainingCapacity();
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}", &out.writer);
    {
        var p = try expectValidSingleLineRpc(allocator, out.written());
        defer p.deinit();
        const tools = p.value.object.get("result").?.object.get("tools").?.array.items;
        try std.testing.expectEqual(@as(usize, 11), tools.len);
        const expected_names = [_][]const u8{
            "get_stage",
            "snapshot",
            "act",
            "seek",
            "render",
            "verify_cues",
            "kiln_snapshot",
            "kiln_act",
            "kiln_seek",
            "kiln_resize",
            "kiln_export_frame",
        };
        for (expected_names) |want| {
            var found = false;
            for (tools) |t| {
                if (std.mem.eql(u8, t.object.get("name").?.string, want)) {
                    found = true;
                    break;
                }
            }
            try std.testing.expect(found);
        }
    }

    // 3. get_stage returns stage + parameter catalog
    out.clearRetainingCapacity();
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"get_stage\",\"arguments\":{}}}", &out.writer);
    {
        var p = try expectValidSingleLineRpc(allocator, out.written());
        defer p.deinit();
        const res = p.value.object.get("result").?.object;
        try std.testing.expectEqual(false, res.get("isError").?.bool);
        const inner = res.get("content").?.array.items[0].object.get("text").?.string;
        try std.testing.expect(std.mem.find(u8, inner, "\"parameters\":[") != null);
    }

    // 4. semantic snapshot returns raycasted framing & optics telemetry without GPU init
    out.clearRetainingCapacity();
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"snapshot\",\"arguments\":{}}}", &out.writer);
    {
        var p = try expectValidSingleLineRpc(allocator, out.written());
        defer p.deinit();
        const inner = p.value.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
        var sp = try std.json.parseFromSlice(std.json.Value, allocator, inner, .{});
        defer sp.deinit();
        const cov = try jsonFloat(sp.value.object.get("framing").?.object.get("screen_coverage").?);
        try std.testing.expect(cov > 0.2 and cov <= 1.0);
        try std.testing.expect(!srv.egl_ready);
    }

    // 5. act: set_param + upsert_keyframe persist atomically to stage.json
    out.clearRetainingCapacity();
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"set_param\",\"param\":\"surface.subpixel_layout\",\"value\":\"oled_stripe\"}}}", &out.writer);
    {
        var p = try expectValidSingleLineRpc(allocator, out.written());
        defer p.deinit();
        try std.testing.expectEqual(false, p.value.object.get("result").?.object.get("isError").?.bool);
    }
    out.clearRetainingCapacity();
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"upsert_keyframe\",\"id\":\"mid_beat\",\"t_sec\":1.5,\"aperture_fstop\":1.8}}}", &out.writer);
    {
        var p = try expectValidSingleLineRpc(allocator, out.written());
        defer p.deinit();
        try std.testing.expectEqual(false, p.value.object.get("result").?.object.get("isError").?.bool);
    }
    var disk = try stage_mod.loadFromFile(allocator, proj.stage_path);
    defer disk.deinit();
    try std.testing.expectEqualStrings("oled_stripe", disk.stage().surface.subpixel_layout);
    try std.testing.expectEqual(@as(usize, 4), disk.stage().keyframes.len);

    // 6. seek by cue_id moves playhead to exact cue timestamp (2.0s)
    out.clearRetainingCapacity();
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"seek\",\"arguments\":{\"cue_id\":\"palette_open\"}}}", &out.writer);
    {
        var p = try expectValidSingleLineRpc(allocator, out.written());
        defer p.deinit();
        try std.testing.expectApproxEqAbs(@as(f64, 2.0), srv.playhead_sec, 1e-6);
    }

    // 7. Error paths: negative width (no panic!), unknown tool (-32602), missing method with id (-32600)
    out.clearRetainingCapacity();
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/call\",\"params\":{\"name\":\"snapshot\",\"arguments\":{\"png_path\":\"/tmp/never.png\",\"width\":-50}}}", &out.writer);
    {
        var p = try expectValidSingleLineRpc(allocator, out.written());
        defer p.deinit();
        try std.testing.expectEqual(true, p.value.object.get("result").?.object.get("isError").?.bool);
    }
    out.clearRetainingCapacity();
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"name\":\"bogus_tool\",\"arguments\":{}}}", &out.writer);
    {
        var p = try expectValidSingleLineRpc(allocator, out.written());
        defer p.deinit();
        try std.testing.expectEqual(@as(i64, -32602), p.value.object.get("error").?.object.get("code").?.integer);
    }
    out.clearRetainingCapacity();
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":\"req-10\"}", &out.writer);
    {
        var p = try expectValidSingleLineRpc(allocator, out.written());
        defer p.deinit();
        try std.testing.expectEqual(@as(i64, -32600), p.value.object.get("error").?.object.get("code").?.integer);
    }
}

test "verify_cues fraction parsing and stage finiteness validation" {
    try std.testing.expectApproxEqAbs(@as(f64, 59.94005994), verify_cues.parseFraction("60000/1001"), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f64, 60.0), verify_cues.parseFraction("60/1"), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 24.0), verify_cues.parseFraction("24"), 1e-6);
    try std.testing.expectEqual(@as(f64, 0.0), verify_cues.parseFraction("30/0"));
    try std.testing.expectEqual(@as(f64, 0.0), verify_cues.parseFraction("garbage"));

    var bad = stage_mod.makePreset("nan-check", .macro_reveal);
    bad.lens.aperture_fstop = std.math.nan(f32);
    try std.testing.expectError(error.NonFiniteParameter, bad.validate());
}

test "ebur128 summary parser reads the final Summary block, not progress lines" {
    const stderr_text =
        \\[Parsed_ebur128_0 @ 0x5581] t: 3.9  TARGET:-23 LUFS    M: -15.8 S: -16.2     I: -17.9 LUFS       LRA:   2.0 LU  TPK: -1.7 -1.8 dBFS
        \\[Parsed_ebur128_0 @ 0x5581] Summary:
        \\
        \\  Integrated loudness:
        \\    I:         -16.0 LUFS
        \\    Threshold: -26.1 LUFS
        \\
        \\  Loudness range:
        \\    LRA:         3.2 LU
        \\    Threshold: -36.2 LUFS
        \\    LRA low:   -18.4 LUFS
        \\    LRA high:  -15.2 LUFS
        \\
        \\  True peak:
        \\    Peak:       -1.6 dBFS
        \\
    ;
    const s = try verify_cues.parseEbur128Summary(stderr_text);
    try std.testing.expectApproxEqAbs(@as(f64, -16.0), s.integrated_lufs, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 3.2), s.lra_lu, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, -1.6), s.true_peak_dbtp, 1e-9);

    try std.testing.expectError(error.MissingEbur128Summary, verify_cues.parseEbur128Summary("no summary here"));
    try std.testing.expectError(error.MissingEbur128Integrated, verify_cues.parseEbur128Summary("Summary:\n  LRA: 1.0 LU\n"));
}

// ---------------------------------------------------------------------------
// Audio (M4a / M4b)
// ---------------------------------------------------------------------------

test "M4a: scored v0.2 bounce determinism, FPS independence, exact length, and stem null <= -120 dBFS" {
    const allocator = std.testing.allocator;
    const s60 = stage_mod.makeScoredPreset("scored-test", .macro_reveal);
    var proj = try TestProject.init(&s60);
    defer proj.deinit();

    // Round-trip v0.2 JSON load + verify `solo` never appears in serialized JSON
    const raw_json = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, proj.stage_path, allocator, .limited(4 * 1024 * 1024));
    defer allocator.free(raw_json);
    try std.testing.expect(std.mem.find(u8, raw_json, "\"solo\"") == null);

    var loaded = try stage_mod.loadFromFile(allocator, proj.stage_path);
    defer loaded.deinit();
    try std.testing.expectEqualStrings("0.2", loaded.stage().schema_version);

    // b1 is bounced from the in-memory preset; b24 is an independent bounce of the
    // JSON round-tripped stage at 24 fps. Matching SHA-256 therefore proves bounce
    // determinism, round-trip fidelity, and FPS independence in one comparison.
    const b1 = try sharedScoredBounce();

    // 1. Exact integer sample count: 4.0s * 60fps * (48000/60) = 192000 samples
    try std.testing.expectEqual(@as(usize, 192_000), b1.master.frames);

    // 2. Determinism + FPS independence: 24 fps gives the same sample count & SHA-256
    var s24 = loaded.stage().*;
    s24.meta.fps = 24;
    var b24 = try audio_mixer.bounce(allocator, &s24, proj.dir_path, 16.0 / 9.0, null);
    defer b24.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 192_000), b24.master.frames);
    try std.testing.expectEqualStrings(&b1.report.master_sha256, &b24.report.master_sha256);

    // 3. Stem null test: sum(dry stems) + reverb_return nulls against pre_master at <= -120 dBFS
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

    // 4. Camera ride actually moved smoothly on macro_reveal and hit salience was recorded
    try std.testing.expect(b1.report.telemetry_percentiles.camera_speed.max > 1.0);
    try std.testing.expect(b1.stems[1].rides.len == 1);
    try std.testing.expect(b1.stems[1].rides[0].max_val > b1.stems[1].rides[0].min_val + 100.0);
    try std.testing.expect(b1.report.stems[0].hit_salience.len >= 4);

    // 5. Sound Sheet PNG renders cleanly without EGL/GPU
    const sheet_path = try proj.path(&.{ "out", "sound-sheet.png" });
    defer allocator.free(sheet_path);
    try audio_mixer.renderSoundSheet(allocator, loaded.stage(), b1, sheet_path);
    const stat = try std.Io.Dir.cwd().statFile(std.testing.io, sheet_path, .{});
    try std.testing.expect(stat.size > 4096);
}

test "M4a: native BS.1770-4 meter reads a stereo sine at its analytic loudness" {
    // BS.1770: a full-scale 1 kHz sine in one channel reads -3.01 LKFS, so the same
    // sine in both channels reads 0 LKFS, and a -20 dBFS stereo sine reads -20 LUFS.
    const allocator = std.testing.allocator;
    const frames: usize = 48_000 * 4;
    var sine = try audio_wav.StereoBuffer.initZero(allocator, frames);
    defer sine.deinit(allocator);
    const amp: f64 = audio_dsp.dbToLinear(-20.0);
    for (0..frames) |i| {
        const v: f32 = @floatCast(amp * @sin(2.0 * std.math.pi * 1000.0 * @as(f64, @floatFromInt(i)) / 48_000.0));
        sine.set(i, v, v);
    }
    const native_sine = try audio_loud.measureBuffer(allocator, &sine, false);
    allocator.free(native_sine.short_term_10hz);
    try std.testing.expectApproxEqAbs(@as(f64, -20.0), @as(f64, native_sine.metrics.integrated_lufs), 0.1);
}

test "M4a: master agrees with FFmpeg ebur128 within 0.1 LU, honors the true-peak ceiling, and locks hits to cues" {
    const allocator = std.testing.allocator;
    var proj = try TestProject.init(null);
    defer proj.deinit();

    // 1. Scored preset bounce normalized to -16 LUFS / -1.5 dBTP ceiling
    const b = try sharedScoredBounce();
    const audio_out = try proj.path(&.{ "out", "audio" });
    defer allocator.free(audio_out);
    const master_wav = try audio_mixer.writeBounceOutputs(allocator, b, audio_out, null, true);
    defer allocator.free(master_wav);

    const ff_master = verify_cues.probeLoudnessEbur128(allocator, master_wav) catch |err| return skipIfToolMissing(err);
    try std.testing.expectApproxEqAbs(ff_master.integrated_lufs, @as(f64, b.report.master.integrated_lufs), 0.1);
    try std.testing.expectApproxEqAbs(@as(f64, -16.0), ff_master.integrated_lufs, 0.5);
    try std.testing.expect(ff_master.true_peak_dbtp <= -1.4);

    // 2. Cue-locked hit onset on printed ticks stem lands within +/- 1 ms of 2.000 s
    const ticks_wav = try std.Io.Dir.path.join(allocator, &.{ audio_out, "stems", "ticks.wav" });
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
    var proj = try TestProject.init(null);
    defer proj.deinit();

    // Write a short 48 kHz impulse WAV bed
    var bed = try audio_wav.StereoBuffer.initZero(allocator, 48_000 * 2);
    defer bed.deinit(allocator);
    for (0..240) |i| {
        bed.set(i, 0.8, 0.8);
    }
    const bed_path = try proj.path(&.{"bed.wav"});
    defer allocator.free(bed_path);
    try audio_wav.writeWavF32(allocator, bed_path, &bed);

    var s = stage_mod.makePreset("legacy-bed", .macro_reveal);
    s.meta.duration_sec = 2.0;
    s.audio = .{
        .path = "bed.wav",
        .offset_sec = 0.5,
        .gain_db = -6.0,
    };
    try stage_mod.saveAtomic(allocator, proj.stage_path, &s);

    // A v0.1 stage with an audio bed must not be upgraded to v0.2 on save
    var loaded = try stage_mod.loadFromFile(allocator, proj.stage_path);
    defer loaded.deinit();
    try std.testing.expectEqualStrings("0.1", loaded.stage().schema_version);
    try std.testing.expect(loaded.stage().audio.?.stems == null);

    var b = try audio_mixer.bounce(allocator, loaded.stage(), proj.dir_path, 16.0 / 9.0, null);
    defer b.deinit(allocator);
    // Before 0.5 s (sample 24000) should be silent; at 0.5 s amplitude should be ~0.8 * 10^(-6/20) ≈ 0.40
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), b.master.getL(100), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.40095), b.master.getL(24_010), 0.01);
}

test "M4a: MCP telemetry snapshot, audio act, solo rejection, and GPU-free bounce render" {
    const allocator = std.testing.allocator;
    var scored = stage_mod.makeScoredPreset("mcp-sound", .macro_reveal);
    // Nothing here depends on length; a short stage keeps the bounce render cheap.
    scored.meta.duration_sec = 1.0;
    var proj = try TestProject.init(&scored);
    defer proj.deinit();

    var srv = try mcp_server.McpServer.init(allocator, proj.dir_path);
    defer srv.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    // 1. snapshot includes camera telemetry and stem count
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"snapshot\",\"arguments\":{}}}", &out.writer);
    {
        var p = try expectValidSingleLineRpc(allocator, out.written());
        defer p.deinit();
        const inner = p.value.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
        var sp = try std.json.parseFromSlice(std.json.Value, allocator, inner, .{});
        defer sp.deinit();
        try std.testing.expect(sp.value.object.get("telemetry") != null);
        try std.testing.expectEqual(@as(i64, 3), sp.value.object.get("counts").?.object.get("stems").?.integer);
    }

    // 2. act set_stem_param updates gain_db and rejects persisting `solo`
    out.clearRetainingCapacity();
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"set_stem_param\",\"stem_id\":\"pull\",\"param\":\"gain_db\",\"value\":-3.5}}}", &out.writer);
    {
        var p = try expectValidSingleLineRpc(allocator, out.written());
        defer p.deinit();
        try std.testing.expectEqual(false, p.value.object.get("result").?.object.get("isError").?.bool);
    }
    out.clearRetainingCapacity();
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"set_stem_param\",\"stem_id\":\"pull\",\"param\":\"solo\",\"value\":true}}}", &out.writer);
    {
        var p = try expectValidSingleLineRpc(allocator, out.written());
        defer p.deinit();
        try std.testing.expectEqual(true, p.value.object.get("result").?.object.get("isError").?.bool);
    }

    // 3. render mode=bounce returns audio_report without EGL
    const wav_out = try proj.path(&.{ "out", "audio", "master.wav" });
    defer allocator.free(wav_out);
    const req = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{{\"name\":\"render\",\"arguments\":{{\"mode\":\"bounce\",\"out_path\":{f}}}}}}}", .{std.json.fmt(wav_out, .{})});
    defer allocator.free(req);
    out.clearRetainingCapacity();
    try srv.handleJsonLine(req, &out.writer);
    {
        var p = try expectValidSingleLineRpc(allocator, out.written());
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

test "M4b: LiveMix plays the offline bounce unmodified, reads rides live, and solo isolates stems per session" {
    const allocator = std.testing.allocator;
    var proj = try TestProject.init(null);
    defer proj.deinit();

    var s = stage_mod.makeScoredPreset("livemix-test", .macro_reveal);
    // Assertions read t <= 2.2 s; the full 4 s bounce adds cost without coverage.
    s.meta.duration_sec = 2.5;
    var mix = audio_live.LiveMix.init(allocator);
    defer mix.deinit();

    const bounced = mix.tick(&s, proj.dir_path, 16.0 / 9.0, 1, true);
    try std.testing.expect(bounced);
    try std.testing.expect(mix.hasAudio());

    // 1. LiveMix stores `mixer.bounce` output directly (bounce determinism is covered
    //    above), so unmodified playback must be that master buffer, not a solo/derived one.
    const pb = mix.playbackBuffer() orelse return error.MissingPlaybackBuffer;
    try std.testing.expect(pb == &mix.bounced.?.master);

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
    try std.testing.expect(std.mem.find(u8, d_json, "\"useGpu\":false") != null);

    const gpu_args = [_][]const u8{ "https://example.org/", "--dir", "/tmp/v", "--gpu", "--size", "1440x900", "--scale", "4" };
    const g_opts = try capture_mod.parseCliArgs(&gpu_args);
    try std.testing.expectEqual(true, g_opts.use_gpu);
    try std.testing.expectEqual(@as(u32, 1440), g_opts.width);
    try std.testing.expectEqual(@as(u32, 900), g_opts.height);
    try std.testing.expectEqual(@as(u32, 4), g_opts.scale);
    const g_json = try capture_mod.serializeConfigJson(allocator, g_opts, "/tmp/v/frames");
    defer allocator.free(g_json);
    try std.testing.expect(std.mem.find(u8, g_json, "\"useGpu\":true") != null);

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

test "export readback format selection and ffmpeg arg generation (NV12, RGBA16 ProRes, RGBA8 fallback)" {
    const allocator = std.testing.allocator;

    // 1. Format selection
    try std.testing.expectEqual(kiln.headless.readback.PixelFormat.nv12, render_4k.desiredReadbackFormat(.h264, 3840, 2160));
    // Non-multiple-of-4 width cleanly falls back to rgba8 for H.264
    try std.testing.expectEqual(kiln.headless.readback.PixelFormat.rgba8, render_4k.desiredReadbackFormat(.h264, 1922, 1080));
    try std.testing.expectEqual(kiln.headless.readback.PixelFormat.rgba16_from_half_float, render_4k.desiredReadbackFormat(.prores4444, 3840, 2160));

    // 2. H.264 GPU NV12: raw nv12 input, BT.709 setparams, NO vflip, NO software RGB->YUV scale
    {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);
        try render_4k.appendFfmpegArgs(allocator, &argv, .{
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
        try std.testing.expect(std.mem.find(u8, vf, "vflip") == null);
        try std.testing.expect(std.mem.find(u8, vf, "scale=") == null);
        try std.testing.expect(std.mem.find(u8, vf, "setparams=") != null);
    }

    // 3. ProRes 4444 transparent (rgba16_gpu): raw rgba64le input, yuva444p10le output, pcm_s24le audio, NO vflip
    {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);
        try render_4k.appendFfmpegArgs(allocator, &argv, .{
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
        try std.testing.expect(std.mem.find(u8, vf, "vflip") == null);
        try std.testing.expect(std.mem.find(u8, vf, "scale=out_color_matrix=bt709") != null);
    }

    // 4. ProRes 4444 opaque: yuv444p10le output
    {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);
        try render_4k.appendFfmpegArgs(allocator, &argv, .{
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
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);
        try render_4k.appendFfmpegArgs(allocator, &argv, .{
            .readback_path = .rgba8_cpu,
            .codec = .h264,
            .transparent = false,
            .size_str = "1922x1080",
            .fps_str = "60",
            .out_path = "/tmp/out.mp4",
        });
        try std.testing.expect(argvContainsPair(argv.items, "-pix_fmt", "rgba"));
        const vf = argvValueAfter(argv.items, "-vf") orelse return error.MissingVf;
        try std.testing.expect(std.mem.find(u8, vf, "vflip,") != null);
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
    // Uses ffmpeg's built-in mpeg4 encoder so minimal ffmpeg builds without libx264 work.
    var proj = try TestProject.init(null);
    defer proj.deinit();
    const frames_dir = try proj.path(&.{"frames"});
    defer allocator.free(frames_dir);
    try safe_fs.ensureDirPath(frames_dir);
    const clip_path = try std.Io.Dir.path.join(allocator, &.{ frames_dir, "ui-anim.mp4" });
    defer allocator.free(clip_path);

    const gen = std.process.run(allocator, std.testing.io, .{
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
            "mpeg4",
            "-q:v",
            "2",
            "-pix_fmt",
            "yuv420p",
            clip_path,
        },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch |err| return skipIfToolMissing(err);
    defer allocator.free(gen.stdout);
    defer allocator.free(gen.stderr);
    try std.testing.expect(gen.term == .exited and gen.term.exited == 0);

    // 1. ffprobe dimensions, fps, duration, and pre-EGL aspect ratio
    const info = video_source.probeVideo(allocator, clip_path) catch |err| return skipIfToolMissing(err);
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

    // 3. Sequential VideoStream holds the final frame past EOF (forward motion through
    //    the stream is exercised by the GPU section below, which streams the clip)
    var vs = try video_source.VideoStream.init(allocator, clip_path, info, 30);
    defer vs.deinit();
    const s_last = try allocator.dupe(u8, try vs.frameForLocalTime(0.98));
    defer allocator.free(s_last);
    const s_eof = try vs.frameForLocalTime(2.5);
    try std.testing.expectEqualSlices(u8, s_last, s_eof);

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

    try stage_mod.saveAtomic(allocator, proj.stage_path, &s);

    // StageSession discovers video aspect cleanly before EGL init
    var sess = try watcher_mod.StageSession.init(allocator, proj.dir_path);
    defer sess.deinit();
    try std.testing.expectApproxEqAbs(@as(f32, 16.0 / 9.0), sess.plane_aspect, 0.01);

    var egl = try initEglOrSkip();
    defer egl.deinit();
    const caps = gl_mod.GlCaps.queryLive();
    var pipeline = try pipe_mod.Pipeline.init(caps, 320, 180);
    defer pipeline.deinit();

    var media = try video_source.StateMediaSet.init(allocator, proj.dir_path, s.states, caps, s.meta.fps, true);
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

test "Studio edit: changing an animated value on a keyframe updates it, between keyframes adds one, and the picture is unchanged at that instant" {
    const allocator = std.testing.allocator;
    var preset = stage_mod.makePreset("edit-test", .macro_reveal);
    var proj = try TestProject.init(&preset);
    defer proj.deinit();

    var session = try watcher_mod.StageSession.init(allocator, proj.dir_path);
    defer session.deinit();
    const aspect = session.plane_aspect;

    try std.testing.expect(edit_mod.isAnimated(&session.current, .aperture));
    const key_count = session.current.keyframes.len;
    const first_t = session.current.keyframes[0].t_sec;

    // On a keyframe: the value lands on that keyframe and no keyframe is added.
    const on_key = try edit_mod.setAnimatedValue(&session, .aperture, first_t, 5.6);
    try std.testing.expect(!on_key.inserted);
    try std.testing.expectEqual(key_count, session.current.keyframes.len);
    try std.testing.expectApproxEqAbs(@as(f32, 5.6), session.current.keyframes[0].overrides.?.aperture_fstop.?, 1e-5);

    // Between keyframes: capture what the film shows there, add a keyframe, then change it.
    const mid_t = edit_mod.snapToFrame(&session.current, (session.current.keyframes[0].t_sec + session.current.keyframes[1].t_sec) * 0.5);
    try std.testing.expect(edit_mod.keyIndexAt(&session.current, mid_t) == null);
    const before = timeline_mod.evaluate(&session.current, mid_t, 0, aspect);

    const added_idx = try edit_mod.insertKeyAt(&session, mid_t);
    try std.testing.expectEqual(key_count + 1, session.current.keyframes.len);
    const after = timeline_mod.evaluate(&session.current, mid_t, 0, aspect);
    for (0..3) |axis| {
        try std.testing.expectApproxEqAbs(before.camera_pos[axis], after.camera_pos[axis], 1e-4);
        try std.testing.expectApproxEqAbs(before.camera_target[axis], after.camera_target[axis], 1e-4);
    }
    try std.testing.expectApproxEqAbs(before.aperture_fstop, after.aperture_fstop, 1e-4);
    try std.testing.expectApproxEqAbs(before.focus_distance_m, after.focus_distance_m, 1e-3);

    const between = try edit_mod.setAnimatedValue(&session, .aperture, mid_t, 8.0);
    try std.testing.expectEqual(added_idx, between.key_index);
    try std.testing.expectApproxEqAbs(@as(f32, 8.0), timeline_mod.evaluate(&session.current, mid_t, 0, aspect).aperture_fstop, 1e-4);

    // Keyframes stay sorted and the edited stage still saves and reloads.
    for (1..session.current.keyframes.len) |i| {
        try std.testing.expect(session.current.keyframes[i].t_sec > session.current.keyframes[i - 1].t_sec);
    }
    try session.flushSave();
    var reloaded = try stage_mod.loadFromFile(allocator, proj.stage_path);
    defer reloaded.deinit();
    try std.testing.expectEqual(key_count + 1, reloaded.stage().keyframes.len);

    // Retiming never lets a keyframe cross its neighbour; the last keyframe cannot be deleted.
    try edit_mod.moveKey(&session, added_idx, 99.0);
    try std.testing.expect(session.current.keyframes[added_idx].t_sec < session.current.keyframes[added_idx + 1].t_sec);
    while (session.current.keyframes.len > 1) try edit_mod.deleteKey(&session, 0);
    try std.testing.expectError(error.LastKeyframe, edit_mod.deleteKey(&session, 0));
}

test "Studio undo: a preset, a slider change and a keyframe edit each undo and redo to the exact bytes" {
    const allocator = std.testing.allocator;
    var preset = stage_mod.makeScoredPreset("undo-test", .macro_reveal);
    var proj = try TestProject.init(&preset);
    defer proj.deinit();

    var session = try watcher_mod.StageSession.init(allocator, proj.dir_path);
    defer session.deinit();

    const original = try stage_mod.serializeAlloc(allocator, &session.current);
    defer allocator.free(original);
    try std.testing.expect(!session.canUndo());

    session.checkpoint("Apply Orbit");
    session.applyPreset(.cinematic_orbit);
    const after_preset = try stage_mod.serializeAlloc(allocator, &session.current);
    defer allocator.free(after_preset);
    try std.testing.expect(!std.mem.eql(u8, original, after_preset));
    // A preset replaces the camera move and leaves the frames and the soundtrack alone.
    try std.testing.expect(session.current.audio != null);
    try std.testing.expectEqual(preset.states.len, session.current.states.len);

    session.checkpoint("Change bloom");
    session.current.film.bloom_intensity = 0.61;
    session.markDirty();

    session.checkpoint("Add keyframe");
    _ = try edit_mod.insertKeyAt(&session, 0.75);
    const final = try stage_mod.serializeAlloc(allocator, &session.current);
    defer allocator.free(final);

    try std.testing.expectEqualStrings("Add keyframe", session.undo().?);
    try std.testing.expectEqualStrings("Change bloom", session.undo().?);
    {
        const now = try stage_mod.serializeAlloc(allocator, &session.current);
        defer allocator.free(now);
        try std.testing.expectEqualStrings(after_preset, now);
    }
    try std.testing.expectEqualStrings("Apply Orbit", session.undo().?);
    {
        const now = try stage_mod.serializeAlloc(allocator, &session.current);
        defer allocator.free(now);
        try std.testing.expectEqualStrings(original, now);
    }
    try std.testing.expect(session.undo() == null);

    try std.testing.expect(session.redo() != null);
    try std.testing.expect(session.redo() != null);
    try std.testing.expect(session.redo() != null);
    try std.testing.expect(session.redo() == null);
    {
        const now = try stage_mod.serializeAlloc(allocator, &session.current);
        defer allocator.free(now);
        try std.testing.expectEqualStrings(final, now);
    }

    // A new action after an undo drops what was left to redo.
    _ = session.undo();
    session.checkpoint("Change bloom");
    try std.testing.expect(!session.canRedo());
}

test "Studio export: progress lines and the cue report parse into what the export panel shows" {
    const p = export_job.parseProgressLine(export_job.PROGRESS_PREFIX ++ "stage=frames frame=151 total=240").?;
    try std.testing.expectEqual(export_job.Phase.frames, p.phase);
    try std.testing.expectEqual(@as(u64, 151), p.frame);
    try std.testing.expectEqual(@as(u64, 240), p.total);
    try std.testing.expectEqual(export_job.Phase.verify, export_job.parseProgressLine(export_job.PROGRESS_PREFIX ++ "stage=verify frame=0 total=0").?.phase);
    try std.testing.expect(export_job.parseProgressLine("Rendered 240 frame(s) @ 3840x2160") == null);
    try std.testing.expect(export_job.parseProgressLine(export_job.PROGRESS_PREFIX ++ "stage=nonsense") == null);

    const report =
        \\{ "ok": false, "media_path": "out/film-4k.mp4", "total_cues": 2, "passed_cues": 1,
        \\  "loudness": { "integrated_lufs": -16.02, "lra_lu": 1.1, "true_peak_dbtp": -2.8, "passed": true },
        \\  "cues": [
        \\    { "id": "palette_open", "kind": "state_cut", "expected_t_sec": 2.0, "delta_ms": 3.1, "tol_ms": 34.0, "passed": true },
        \\    { "id": "palette_tick", "kind": "audio_beat", "expected_t_sec": 2.0, "tol_ms": 34.0, "passed": false, "reason": "no_peak" }
        \\  ] }
    ;
    var result = export_job.Result{};
    try export_job.parseReport(std.testing.allocator, report, &result);
    try std.testing.expect(result.has_report);
    try std.testing.expect(!result.all_passed);
    try std.testing.expectEqual(@as(usize, 2), result.cue_count);
    try std.testing.expectEqualStrings("palette_open", result.cues[0].id());
    try std.testing.expect(result.cues[0].passed);
    try std.testing.expectApproxEqAbs(@as(f64, 3.1), result.cues[0].delta_ms.?, 1e-9);
    try std.testing.expectEqualStrings("audio_beat", result.cues[1].kind());
    try std.testing.expect(!result.cues[1].passed);
    try std.testing.expect(result.cues[1].delta_ms == null);
    try std.testing.expect(result.has_loudness);
    try std.testing.expectApproxEqAbs(@as(f64, -16.02), result.integrated_lufs, 1e-9);
}

test "Studio headless verify smoke: every studio state is drawn inside output_dir, and undo, presets and save-back hold" {
    const allocator = std.testing.allocator;
    // The Studio driver creates its own EGL context; probe first so a GPU-less
    // machine skips instead of failing deep inside the driver.
    {
        var probe = try initEglOrSkip();
        probe.deinit();
    }

    // Studio parks at t = 2.2 s for the sound-rows snapshot; a 2.5 s stage keeps its
    // LiveMix bounce short.
    var scored = stage_mod.makeScoredPreset("studio-verify-test", .macro_reveal);
    scored.meta.duration_sec = 2.5;
    var proj = try TestProject.init(&scored);
    defer proj.deinit();

    const frames_dir = try proj.path(&.{"frames"});
    defer allocator.free(frames_dir);
    try safe_fs.ensureDirPath(frames_dir);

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
    const f1 = try std.Io.Dir.path.join(allocator, &.{ frames_dir, "01-studio.png" });
    defer allocator.free(f1);
    const f2 = try std.Io.Dir.path.join(allocator, &.{ frames_dir, "02-command-palette.png" });
    defer allocator.free(f2);
    try kiln.headless.png.writePng(allocator, f1, @intCast(tw), @intCast(th), px);
    try kiln.headless.png.writePng(allocator, f2, @intCast(tw), @intCast(th), px);

    const verify_dir = try proj.path(&.{"verify-out"});
    defer allocator.free(verify_dir);

    // verifyStudioHeadlessQuiet itself fails on a missed focus click or mode switch.
    const summary = try studio_app.verifyStudioHeadlessQuiet(allocator, proj.dir_path, verify_dir);
    try std.testing.expect(summary.prepare_calls > 0);

    for (studio_app.VERIFY_SHOTS) |name| {
        const p = try std.Io.Dir.path.join(allocator, &.{ verify_dir, name });
        defer allocator.free(p);
        const st = try std.Io.Dir.cwd().statFile(std.testing.io, p, .{});
        try std.testing.expect(st.size > 4096);
    }
}

test "release hardening: version build option and safe stem path segments" {
    const allocator = std.testing.allocator;

    try std.testing.expect(build_options.version.len > 0);
    try std.testing.expect(std.mem.findScalar(u8, build_options.version, '.') != null);

    try std.testing.expect(audio_mixer.isSafePathSegment("bed"));
    try std.testing.expect(audio_mixer.isSafePathSegment("ui_clicks-01"));
    try std.testing.expect(!audio_mixer.isSafePathSegment(""));
    try std.testing.expect(!audio_mixer.isSafePathSegment("."));
    try std.testing.expect(!audio_mixer.isSafePathSegment(".."));
    try std.testing.expect(!audio_mixer.isSafePathSegment("../escape"));
    try std.testing.expect(!audio_mixer.isSafePathSegment("sub/stem"));
    try std.testing.expect(!audio_mixer.isSafePathSegment("sub\\stem"));
    try std.testing.expect(!audio_mixer.isSafePathSegment("bad\x00id"));

    var proj = try TestProject.init(null);
    defer proj.deinit();

    var s = stage_mod.makePreset("escape-test", .macro_reveal);
    s.meta.duration_sec = 0.25;
    var bad_stems = [_]stage_mod.AudioStem{
        .{
            .id = "../../escape",
            .label = "Escape",
            .source = .{ .tone = .{} },
        },
    };
    s.audio = .{
        .master = .{},
        .stems = &bad_stems,
    };

    var res = try audio_mixer.bounce(allocator, &s, proj.dir_path, null, null);
    defer res.deinit(allocator);

    const out_audio = try proj.path(&.{ "out", "audio" });
    defer allocator.free(out_audio);
    try std.testing.expectError(error.UnsafeStemId, audio_mixer.writeBounceOutputs(allocator, &res, out_audio, null, true));
}

test "GL4.1/GLES3 portability: target shader headers, GL_NO_ERROR mip textures, and Retina dpr=2 click-to-focus" {
    const allocator = std.testing.allocator;
    const expected_prefix = if (gl_mod.is_macos) "#version 410 core\n" else "#version 300 es\n";
    const all_shaders = [_][]const u8{
        shaders_mod.FULLSCREEN_VERT,
        shaders_mod.BG_FRAG,
        shaders_mod.WINDOW_VERT,
        shaders_mod.WINDOW_FRAG,
        shaders_mod.DOF_TILE_REDUCE_FRAG,
        shaders_mod.DOF_TILE_BUILD_FRAG,
        shaders_mod.DOF_TILE_DILATE_FRAG,
        shaders_mod.DOF_FRAG,
        shaders_mod.DOF_FRAG_TRANSPARENT,
        shaders_mod.DOF_FRAG_COMPACT,
        shaders_mod.DOF_FRAG_TRANSPARENT_COMPACT,
        shaders_mod.BLOOM_PREFILTER_FRAG,
        shaders_mod.BLOOM_DOWN_FRAG,
        shaders_mod.BLOOM_BLUR_FRAG,
        shaders_mod.COMPOSITE_FRAG,
        shaders_mod.PASSES_FRAG,
        gizmos_mod.LINE_VERT,
        gizmos_mod.LINE_FRAG,
    };
    for (all_shaders) |src| {
        try std.testing.expect(std.mem.startsWith(u8, src, expected_prefix));
    }

    // Verify lossless UI texture upload + video storage/update leave zero GL errors on both GLES3 and macOS GL 4.1 Core.
    {
        var egl = try initEglOrSkip();
        defer egl.deinit();
        const caps = gl_mod.GlCaps.queryLive();
        try std.testing.expectEqual(!gl_mod.is_macos, caps.is_gles);
        try std.testing.expect(caps.has_color_buffer_float);

        const gl = gl_mod.c;
        while (gl.glGetError() != gl.GL_NO_ERROR) {}

        const tw: u32 = 64;
        const th: u32 = 36;
        const px = try allocator.alloc(u8, tw * th * 4);
        defer allocator.free(px);
        @memset(px, 200);

        var static_tex = try tex_mod.UiTexture.uploadRgbaLinearMips(allocator, tw, th, px, caps);
        defer static_tex.deinit();
        try std.testing.expectEqual(@as(gl.GLenum, gl.GL_NO_ERROR), gl.glGetError());

        var dyn_tex = try tex_mod.UiTexture.initStorage(tw, th, caps);
        defer dyn_tex.deinit();
        try dyn_tex.updateRgba(px);
        try std.testing.expectEqual(@as(gl.GLenum, gl.GL_NO_ERROR), gl.glGetError());
    }

    // Verify Retina HiDPI (dpr = 2.0) studio rendering and normalized click-to-focus coordinates.
    var preset = stage_mod.makePreset("hidpi-test", .macro_reveal);
    var proj = try TestProject.init(&preset);
    defer proj.deinit();

    const frames_dir = try proj.path(&.{"frames"});
    defer allocator.free(frames_dir);
    try safe_fs.ensureDirPath(frames_dir);

    const px = try allocator.alloc(u8, 160 * 90 * 4);
    defer allocator.free(px);
    @memset(px, 180);
    for ([_][]const u8{ "01-studio.png", "02-command-palette.png" }) |fname| {
        const fp = try std.Io.Dir.path.join(allocator, &.{ frames_dir, fname });
        defer allocator.free(fp);
        try kiln.headless.png.writePng(allocator, fp, 160, 90, px);
    }

    const out_dir = try proj.path(&.{"hidpi-out"});
    defer allocator.free(out_dir);
    try safe_fs.ensureDirPath(out_dir);

    const app = try studio_app.StudioApp.init(allocator, proj.dir_path);
    defer app.deinit();

    gl_mod.preferSyncSoftwareJit();
    var driver = try kiln.headless.driver.HeadlessDriver.init(allocator, .{
        .width = 2400,
        .height = 1440,
        .dpr = 2.0,
        .output_dir = out_dir,
    }, @embedFile("studio_atlas"), app.callbacks());
    defer driver.deinit();

    var resp: std.Io.Writer.Allocating = .init(allocator);
    defer resp.deinit();
    driver.stepOne();
    driver.stepOne();
    try driver.handleCommandJson("{\"op\":\"snapshot\",\"png\":\"hidpi-film.png\"}", &resp.writer);
    try std.testing.expect(std.mem.find(u8, resp.written(), "\"ok\":true") != null);

    resp.clearRetainingCapacity();
    try driver.handleCommandJson("{\"op\":\"act\",\"action\":\"click\",\"target\":\"stage.viewport\",\"from\":[0.5,0.5]}", &resp.writer);
    try std.testing.expect(std.mem.find(u8, resp.written(), "\"ok\":true") != null);
    try std.testing.expectEqual(@as(u64, 1), app.vp.focus_clicks);
    const click_uv = app.vp.last_click_uv orelse return error.ExpectedClickUv;
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), click_uv[0], 0.02);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), click_uv[1], 0.02);
    const eval0 = timeline_mod.evaluate(&preset, 0.0, 0, app.vp.plane_aspect);
    const plane_w = preset.stage.plane_width_m;
    const plane_h = plane_w / @max(0.1, app.vp.plane_aspect);
    const expected_hit = cam_mod.raycastUiPlane(
        eval0.camera_pos,
        eval0.camera_target,
        eval0.roll_deg,
        eval0.focal_length_mm,
        app.vp.last_vp_aspect,
        click_uv,
        plane_w,
        plane_h,
    ) orelse return error.ExpectedHit;
    try std.testing.expectApproxEqAbs(expected_hit.distance_m, app.vp.focus_spring.target, 1e-3);

    const png_path = try std.Io.Dir.path.join(allocator, &.{ out_dir, "hidpi-film.png" });
    defer allocator.free(png_path);
    const st = try std.Io.Dir.cwd().statFile(std.testing.io, png_path, .{});
    try std.testing.expect(st.size > 4096);
}

test "security hardening: symlink overwrites, PNG dimension cap, non-finite floats, and audio budget" {
    const allocator = std.testing.allocator;

    // 1. External sentinel dir + project dir with symlinked `out` and leaf symlinks
    var ext_dir = std.testing.tmpDir(.{});
    defer ext_dir.cleanup();
    const ext_path = try ext_dir.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(ext_path);

    const sentinel_text = "DO_NOT_CLOBBER_SENTINEL";
    const sentinel_path = try std.Io.Dir.path.join(allocator, &.{ ext_path, "sentinel.txt" });
    defer allocator.free(sentinel_path);
    {
        var f = try std.Io.Dir.cwd().createFile(std.testing.io, sentinel_path, .{});
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, sentinel_text);
    }

    var proj = try TestProject.init(null);
    defer proj.deinit();

    // Parent-directory symlink: <proj>/out -> <ext_path>
    const out_link = try proj.path(&.{"out"});
    defer allocator.free(out_link);
    try std.Io.Dir.cwd().symLink(std.testing.io, ext_path, out_link, .{});

    try std.testing.expectError(error.SymlinkNotAllowed, safe_fs.ensureSubdirNoSymlink(proj.dir_path, &.{"out"}));
    const escaped_film = try proj.path(&.{ "out", "sentinel.txt" });
    defer allocator.free(escaped_film);
    try std.testing.expectError(error.SymlinkNotAllowed, safe_fs.ensureParentUnderProjectNoSymlink(allocator, proj.dir_path, escaped_film));

    var job = export_job.ExportJob.init(allocator);
    defer job.deinit();
    try std.testing.expectError(error.SymlinkNotAllowed, job.start(proj.dir_path, "sentinel.txt", "{}"));

    // Leaf symlinks: <proj>/stage.json -> sentinel, <proj>/still.png -> sentinel
    try std.Io.Dir.cwd().symLink(std.testing.io, sentinel_path, proj.stage_path, .{});
    const preset = stage_mod.makePreset("sym-test", .macro_reveal);
    try std.testing.expectError(error.SymlinkNotAllowed, stage_mod.saveAtomic(allocator, proj.stage_path, &preset));

    const png_link = try proj.path(&.{"still.png"});
    defer allocator.free(png_link);
    try std.Io.Dir.cwd().symLink(std.testing.io, sentinel_path, png_link, .{});
    const px = [_]u8{ 255, 0, 0, 255 };
    try std.testing.expectError(error.SymlinkNotAllowed, png_io.savePng(allocator, png_link, 1, 1, &px, false));

    // Sentinel file must remain byte-identical
    const after = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, sentinel_path, allocator, .limited(1024));
    defer allocator.free(after);
    try std.testing.expectEqualStrings(sentinel_text, after);

    // 2. Huge-dimension PNG header rejected before allocation
    const huge_png_path = try proj.path(&.{"huge.png"});
    defer allocator.free(huge_png_path);
    {
        var ihdr: [17]u8 = undefined;
        @memcpy(ihdr[0..4], "IHDR");
        std.mem.writeInt(u32, ihdr[4..8], 65536, .big); // width > MAX_PNG_DIM
        std.mem.writeInt(u32, ihdr[8..12], 65536, .big); // height > MAX_PNG_DIM
        ihdr[12] = 8; // bit depth
        ihdr[13] = 6; // RGBA
        ihdr[14] = 0;
        ihdr[15] = 0;
        ihdr[16] = 0;
        const crc = std.hash.Crc32.hash(&ihdr);
        var f = try std.Io.Dir.cwd().createFile(std.testing.io, huge_png_path, .{});
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\n");
        var len_be: [4]u8 = undefined;
        std.mem.writeInt(u32, &len_be, 13, .big);
        try f.writeStreamingAll(std.testing.io, &len_be);
        try f.writeStreamingAll(std.testing.io, &ihdr);
        var crc_be: [4]u8 = undefined;
        std.mem.writeInt(u32, &crc_be, crc, .big);
        try f.writeStreamingAll(std.testing.io, &crc_be);
    }
    const png_res = png_io.loadPng(allocator, huge_png_path);
    try std.testing.expect(std.meta.isError(png_res));

    // 3. Non-finite / overflow float exponent in stage.json (`offset_sec: 1e999`) rejected cleanly
    const bad_json =
        \\{
        \\  "schema_version": "0.2",
        \\  "meta": { "name": "bad", "duration_sec": 2.0, "fps": 60, "resolution": [1280, 720] },
        \\  "states": [{ "id": "s1", "t_sec": 0.0, "source": "frames/01.png" }],
        \\  "keyframes": [{ "id": "k1", "t_sec": 0.0, "camera": { "position": [0, 0, 1], "target": [0, 0, 0] } }],
        \\  "audio": {
        \\    "stems": [{ "id": "bed", "source": { "wav": { "path": "audio/bed.wav", "offset_sec": 1e999 } } }]
        \\  }
        \\}
    ;
    try std.testing.expectError(error.NonFiniteParameter, stage_mod.loadFromSlice(allocator, bad_json));

    // 4. Excessive audio bounce memory budget (600s x 16 stems -> >4 GiB) rejected cleanly
    var big_stage = stage_mod.makePreset("budget-test", .macro_reveal);
    big_stage.meta.duration_sec = 600.0;
    var stems16: [16]stage_mod.AudioStem = undefined;
    for (&stems16) |*st| {
        st.* = .{ .id = "s", .source = .{ .tone = .{} } };
    }
    big_stage.audio = .{ .master = .{}, .stems = &stems16 };
    try std.testing.expectError(error.AudioMemoryBudgetExceeded, audio_mixer.bounce(allocator, &big_stage, proj.dir_path, null, null));
}

/// `gl_Position` as `WINDOW_VERT` computes it in float32, with separate multiply-adds or
/// fused ones (drivers may contract either way).
fn windowVertClipF32(v: pipe_mod.PlaneVert, plane_w: f32, plane_h: f32, view: *const cam_mod.Mat4, proj: *const cam_mod.Mat4, fused: bool) [4]f32 {
    const world = [4]f32{ v.x * plane_w, v.y * plane_h, 0.0, 1.0 };
    var eye: [4]f32 = @splat(0);
    for (0..4) |r| {
        for (0..4) |k| eye[r] = if (fused) @mulAdd(f32, view[k * 4 + r], world[k], eye[r]) else eye[r] + view[k * 4 + r] * world[k];
    }
    var clip: [4]f32 = @splat(0);
    for (0..4) |r| {
        for (0..4) |k| clip[r] = if (fused) @mulAdd(f32, proj[k * 4 + r], eye[k], clip[r]) else clip[r] + proj[k * 4 + r] * eye[k];
    }
    return clip;
}

/// The same transform in float64, for margin and coverage checks.
fn windowVertClipF64(x: f64, y: f64, plane_w: f32, plane_h: f32, view: *const cam_mod.Mat4, proj: *const cam_mod.Mat4) [4]f64 {
    const world = [4]f64{ x * plane_w, y * plane_h, 0.0, 1.0 };
    var eye: [4]f64 = @splat(0);
    for (0..4) |r| {
        for (0..4) |k| eye[r] += @as(f64, view[k * 4 + r]) * world[k];
    }
    var clip: [4]f64 = @splat(0);
    for (0..4) |r| {
        for (0..4) |k| clip[r] += @as(f64, proj[k * 4 + r]) * eye[k];
    }
    return clip;
}

fn planeVertNdc(v: pipe_mod.PlaneVert, plane_w: f32, plane_h: f32, view: *const cam_mod.Mat4, proj: *const cam_mod.Mat4) [2]f64 {
    const c = windowVertClipF64(v.x, v.y, plane_w, plane_h, view, proj);
    return .{ c[0] / c[3], c[1] / c[3] };
}

fn cross2(o: [2]f64, a: [2]f64, b: [2]f64) f64 {
    return (a[0] - o[0]) * (b[1] - o[1]) - (a[1] - o[1]) * (b[0] - o[0]);
}

fn pointInTri(p: [2]f64, a: [2]f64, b: [2]f64, c: [2]f64) bool {
    const d1 = cross2(a, b, p);
    const d2 = cross2(b, c, p);
    const d3 = cross2(c, a, p);
    const has_neg = d1 < 0 or d2 < 0 or d3 < 0;
    const has_pos = d1 > 0 or d2 > 0 or d3 > 0;
    return !(has_neg and has_pos);
}

fn clippedTrisCover(out: *const pipe_mod.ClippedPlaneTris, p: [2]f64, plane_w: f32, plane_h: f32, view: *const cam_mod.Mat4, proj: *const cam_mod.Mat4) bool {
    var k: usize = 0;
    while (k < out.count) : (k += 3) {
        if (pointInTri(
            p,
            planeVertNdc(out.verts[k], plane_w, plane_h, view, proj),
            planeVertNdc(out.verts[k + 1], plane_w, plane_h, view, proj),
            planeVertNdc(out.verts[k + 2], plane_w, plane_h, view, proj),
        )) return true;
    }
    return false;
}

const ClipSweepStats = struct {
    cases: usize = 0,
    clipped: usize = 0,
    culled: usize = 0,
    coverage_checked: usize = 0,
    max_count: usize = 0,
};

/// Every invariant the frustum clipper promises for one camera. `cam_z` is the camera's
/// world z: the base quad is CCW seen from +Z, so its sign fixes the expected winding.
/// `coverage` samples the frame up to `1 - 3 * FRUSTUM_GUARD_REL`; very long lenses near
/// the near plane legitimately inset further (float32 error slack), so they skip it.
fn expectFrustumClipInvariants(
    plane_w: f32,
    plane_h: f32,
    view: *const cam_mod.Mat4,
    proj: *const cam_mod.Mat4,
    cam_z: f32,
    coverage: bool,
    stats: *ClipSweepStats,
) !void {
    stats.cases += 1;
    const out = pipe_mod.clipPlaneQuadToFrustum(plane_w, plane_h, view, proj);
    const again = pipe_mod.clipPlaneQuadToFrustum(plane_w, plane_h, view, proj);
    try std.testing.expectEqual(out.count, again.count);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(out.verts[0..out.count]), std.mem.sliceAsBytes(again.verts[0..again.count]));

    // A convex quad clipped by six planes is at most a 10-gon: 24 fan vertices.
    try std.testing.expect(out.count % 3 == 0);
    try std.testing.expect(out.count <= (pipe_mod.CONVEX_CLIP_POLY_BOUND - 2) * 3);
    stats.max_count = @max(stats.max_count, out.count);
    if (out.count == 0) {
        stats.culled += 1;
        return;
    }
    const unclipped = out.count == 6 and std.meta.eql(out.verts[1], pipe_mod.BASE_PLANE_QUAD[1]) and
        std.meta.eql(out.verts[2], pipe_mod.BASE_PLANE_QUAD[2]) and std.meta.eql(out.verts[5], pipe_mod.BASE_PLANE_QUAD[3]);
    if (!unclipped) stats.clipped += 1;

    const eps = pipe_mod.FRUSTUM_GUARD_REL;
    for (out.verts[0..out.count]) |v| {
        try std.testing.expect(std.math.isFinite(v.x) and std.math.isFinite(v.y) and std.math.isFinite(v.u) and std.math.isFinite(v.v));
        // UV stays bound to local position (BASE_PLANE_QUAD maps u = x + 0.5, v = 0.5 - y).
        try std.testing.expectApproxEqAbs(@as(f64, v.x) + 0.5, v.u, 1.2e-7);
        try std.testing.expectApproxEqAbs(0.5 - @as(f64, v.y), v.v, 1.2e-7);
        // After WINDOW_VERT's float32 math (fused or not) the vertex is strictly inside the
        // GL clip volume, so the driver never has to clip the UI plane itself.
        for ([_]bool{ false, true }) |fused| {
            const c32 = windowVertClipF32(v, plane_w, plane_h, view, proj, fused);
            try std.testing.expect(c32[3] > 0);
            try std.testing.expect(@abs(c32[0]) < c32[3]);
            try std.testing.expect(@abs(c32[1]) < c32[3]);
            try std.testing.expect(c32[2] > -c32[3] and c32[2] < c32[3]);
        }
        // At least half of every inset survives float32 rounding of the local coordinates.
        const c64 = windowVertClipF64(v.x, v.y, plane_w, plane_h, view, proj);
        try std.testing.expect(@abs(c64[0]) <= (1.0 - 0.5 * eps) * c64[3]);
        try std.testing.expect(@abs(c64[1]) <= (1.0 - 0.5 * eps) * c64[3]);
        try std.testing.expect(c64[3] >= pipe_mod.NEAR_PLANE_M + 0.5e-4);
        try std.testing.expect(c64[3] <= pipe_mod.FAR_PLANE_M - 0.25);
    }

    // Winding matches the original quad as seen by this camera.
    const sign: f64 = if (cam_z >= 0) 1.0 else -1.0;
    var t: usize = 0;
    while (t < out.count) : (t += 3) {
        const a = planeVertNdc(out.verts[t], plane_w, plane_h, view, proj);
        const b = planeVertNdc(out.verts[t + 1], plane_w, plane_h, view, proj);
        const c = planeVertNdc(out.verts[t + 2], plane_w, plane_h, view, proj);
        try std.testing.expect(cross2(a, b, c) * sign >= -1e-9);
    }

    // No missing regions: when the whole quad lies between the near and far bounds, every
    // NDC sample robustly inside its projection (and inside the inset frame) is covered by
    // an output triangle, and no covered sample lies robustly outside it.
    if (!coverage) return;
    for (pipe_mod.BASE_PLANE_QUAD) |corner| {
        const c = windowVertClipF64(corner.x, corner.y, plane_w, plane_h, view, proj);
        if (c[3] < 0.05 or c[3] > pipe_mod.FAR_CLIP_DEPTH_M) return;
    }
    var quad_ndc: [4][2]f64 = undefined;
    for (pipe_mod.BASE_PLANE_QUAD, 0..) |corner, i| quad_ndc[i] = planeVertNdc(corner, plane_w, plane_h, view, proj);
    for (0..4) |e| {
        const a = quad_ndc[e];
        const b = quad_ndc[(e + 1) % 4];
        if (@sqrt((b[0] - a[0]) * (b[0] - a[0]) + (b[1] - a[1]) * (b[1] - a[1])) < 1e-9) return;
    }
    stats.coverage_checked += 1;
    const n_grid: usize = 33;
    const lim: f64 = 1.0 - 3.0 * eps;
    for (0..n_grid) |gy| {
        for (0..n_grid) |gx| {
            const p = [2]f64{
                -lim + 2.0 * lim * @as(f64, @floatFromInt(gx)) / @as(f64, @floatFromInt(n_grid - 1)),
                -lim + 2.0 * lim * @as(f64, @floatFromInt(gy)) / @as(f64, @floatFromInt(n_grid - 1)),
            };
            var min_edge: f64 = std.math.inf(f64);
            for (0..4) |e| {
                const a = quad_ndc[e];
                const b = quad_ndc[(e + 1) % 4];
                const len = @sqrt((b[0] - a[0]) * (b[0] - a[0]) + (b[1] - a[1]) * (b[1] - a[1]));
                min_edge = @min(min_edge, sign * cross2(a, b, p) / len);
            }
            const covered = clippedTrisCover(&out, p, plane_w, plane_h, view, proj);
            if (min_edge > 1e-6) try std.testing.expect(covered);
            if (min_edge < -1e-6) try std.testing.expect(!covered);
        }
    }
}

test "issue #17: clipPlaneQuadToFrustum keeps the exact quad inside, clips all six planes, and culls outside planes" {
    const plane_w: f32 = 1.6;
    const plane_h: f32 = 0.9;
    const aspect: f32 = 16.0 / 9.0;
    const proj50 = cam_mod.perspective(cam_mod.verticalFovRad(50.0), aspect, pipe_mod.NEAR_PLANE_M, pipe_mod.FAR_PLANE_M);
    var stats: ClipSweepStats = .{};

    // The frame-edge inset stays under the half pixel that keeps edge pixel centres
    // covered, up to the 7680 px export width limit.
    try std.testing.expect(pipe_mod.FRUSTUM_GUARD_REL * 7680.0 / 2.0 <= 0.2);
    try std.testing.expectEqual(@as(usize, 24), (pipe_mod.CONVEX_CLIP_POLY_BOUND - 2) * 3);
    try std.testing.expect(pipe_mod.MAX_CLIPPED_PLANE_VERTS >= 24);

    // 1. Wholly inside: the exact original 2-triangle quad, bit for bit.
    {
        const view = cam_mod.lookAtWithRoll(.{ 0, 0, 4.0 }, .{ 0, 0, 0 }, 0.0);
        const out = pipe_mod.clipPlaneQuadToFrustum(plane_w, plane_h, &view, &proj50);
        try std.testing.expectEqual(@as(usize, 6), out.count);
        for ([_]usize{ 0, 1, 2, 0, 2, 3 }, 0..) |bi, i| {
            try std.testing.expectEqual(pipe_mod.BASE_PLANE_QUAD[bi], out.verts[i]);
        }
        try expectFrustumClipInvariants(plane_w, plane_h, &view, &proj50, 4.0, true, &stats);
    }

    // 2. Close head-on: the plane overfills the frame on all four sides. The result is the
    //    inset frame rectangle (a 4-gon), and the inset frame corners are covered.
    {
        const view = cam_mod.lookAtWithRoll(.{ 0.03, -0.02, 0.3 }, .{ 0.03, -0.02, 0 }, 7.0);
        const out = pipe_mod.clipPlaneQuadToFrustum(plane_w, plane_h, &view, &proj50);
        try std.testing.expectEqual(@as(usize, 6), out.count);
        try std.testing.expect(!std.meta.eql(out.verts[0], pipe_mod.BASE_PLANE_QUAD[0]));
        try expectFrustumClipInvariants(plane_w, plane_h, &view, &proj50, 0.3, true, &stats);
        const lim = 1.0 - 2.0 * pipe_mod.FRUSTUM_GUARD_REL;
        for ([_][2]f64{ .{ -lim, -lim }, .{ lim, -lim }, .{ lim, lim }, .{ -lim, lim } }) |p| {
            try std.testing.expect(clippedTrisCover(&out, p, plane_w, plane_h, &view, &proj50));
        }
    }

    // 3. Grazing macro_reveal t=0: one corner behind the near plane, others past the sides.
    {
        const s = stage_mod.makePreset("clip-test", .macro_reveal);
        const eval = timeline_mod.evaluate(&s, 0.0, 0, aspect);
        const view = cam_mod.lookAtWithRoll(eval.camera_pos, eval.camera_target, eval.roll_deg);
        const proj = cam_mod.perspective(cam_mod.verticalFovRad(eval.focal_length_mm), aspect, pipe_mod.NEAR_PLANE_M, pipe_mod.FAR_PLANE_M);
        const pw = s.stage.plane_width_m;
        const before = stats.clipped;
        try expectFrustumClipInvariants(pw, pw / aspect, &view, &proj, eval.camera_pos[2], true, &stats);
        try std.testing.expectEqual(before + 1, stats.clipped);
    }

    // 4. Wholly outside: behind the camera, off to one side, above, and just past the
    //    bottom edge. A non-finite camera draws nothing rather than NaN vertices.
    {
        const away = cam_mod.lookAtWithRoll(.{ 0, 0, 2.0 }, .{ 0, 0, 3.0 }, 0.0);
        try std.testing.expectEqual(@as(usize, 0), pipe_mod.clipPlaneQuadToFrustum(plane_w, plane_h, &away, &proj50).count);
        const sideways = cam_mod.lookAtWithRoll(.{ 0, 0, 1.0 }, .{ 5.0, 0, 1.0 }, 0.0);
        try std.testing.expectEqual(@as(usize, 0), pipe_mod.clipPlaneQuadToFrustum(plane_w, plane_h, &sideways, &proj50).count);
        const above = cam_mod.lookAtWithRoll(.{ 0, 2.0, 1.0 }, .{ 0, 2.0, 0.0 }, 0.0);
        try std.testing.expectEqual(@as(usize, 0), pipe_mod.clipPlaneQuadToFrustum(plane_w, plane_h, &above, &proj50).count);
        // Grazing: the inflated quad's top edge sits 0.1% of the half-height below the frame.
        const half_tan = @tan(cam_mod.verticalFovRad(50.0) * 0.5);
        const top_edge = (0.5 + 0.015) * plane_h;
        const graze_y: f32 = top_edge + 2.0 * half_tan * 1.001;
        const graze = cam_mod.lookAtWithRoll(.{ 0, graze_y, 2.0 }, .{ 0, graze_y, 0.0 }, 0.0);
        try std.testing.expectEqual(@as(usize, 0), pipe_mod.clipPlaneQuadToFrustum(plane_w, plane_h, &graze, &proj50).count);
        // ...and 0.1% inside it: a thin, finite, correctly wound sliver.
        const graze_in_y: f32 = top_edge + 2.0 * half_tan * 0.999;
        const graze_in = cam_mod.lookAtWithRoll(.{ 0, graze_in_y, 2.0 }, .{ 0, graze_in_y, 0.0 }, 0.0);
        try std.testing.expect(pipe_mod.clipPlaneQuadToFrustum(plane_w, plane_h, &graze_in, &proj50).count >= 3);
        try expectFrustumClipInvariants(plane_w, plane_h, &graze_in, &proj50, 2.0, true, &stats);
        var bad = away;
        bad[12] = std.math.nan(f32);
        try std.testing.expectEqual(@as(usize, 0), pipe_mod.clipPlaneQuadToFrustum(plane_w, plane_h, &bad, &proj50).count);
    }

    // 5. Far bound: a plane at 85 m is drawn whole (a uniform `0.9999 * w - z` far test
    //    would cull everything past ~80 m), one past FAR_CLIP_DEPTH_M is culled, and a
    //    tilted plane straddling it is clipped to it.
    {
        const far85 = cam_mod.lookAtWithRoll(.{ 0, 0, 85.0 }, .{ 0, 0, 0 }, 0.0);
        const out85 = pipe_mod.clipPlaneQuadToFrustum(plane_w, plane_h, &far85, &proj50);
        try std.testing.expectEqual(@as(usize, 6), out85.count);
        try std.testing.expectEqual(pipe_mod.BASE_PLANE_QUAD[1], out85.verts[1]);
        try expectFrustumClipInvariants(plane_w, plane_h, &far85, &proj50, 85.0, true, &stats);
        const past = cam_mod.lookAtWithRoll(.{ 0, 0, 99.6 }, .{ 0, 0, 0 }, 0.0);
        try std.testing.expectEqual(@as(usize, 0), pipe_mod.clipPlaneQuadToFrustum(plane_w, plane_h, &past, &proj50).count);
        // Depth along the view ray is ~99.48 + 0.503 * world_y: the top part is past 99.5 m.
        const tilted = cam_mod.lookAtWithRoll(.{ 0, -50.0, 86.0 }, .{ 0, 0, 0 }, 0.0);
        const before = stats.clipped;
        try expectFrustumClipInvariants(plane_w, plane_h, &tilted, &proj50, 86.0, true, &stats);
        try std.testing.expectEqual(before + 1, stats.clipped);
        const out_t = pipe_mod.clipPlaneQuadToFrustum(plane_w, plane_h, &tilted, &proj50);
        try std.testing.expect(out_t.count >= 6);
        var max_depth: f64 = 0;
        for (out_t.verts[0..out_t.count]) |v| max_depth = @max(max_depth, windowVertClipF64(v.x, v.y, plane_w, plane_h, &tilted, &proj50)[3]);
        try std.testing.expectApproxEqAbs(pipe_mod.FAR_CLIP_DEPTH_M, max_depth, 1e-3);
    }

    // 6. Very long lenses right at the near plane, where float32 rounding of the clipped
    //    local coordinates is amplified most (stage validation has no focal-length cap).
    {
        var prng = std.Random.DefaultPrng.init(0x17f0ca1);
        const rnd = prng.random();
        var i: usize = 0;
        while (i < 1500) : (i += 1) {
            const eye_z = 0.0202 + rnd.float(f32) * 0.03;
            const eye = cam_mod.Vec3{ (rnd.float(f32) - 0.5) * 1.4, (rnd.float(f32) - 0.5) * 0.8, eye_z };
            const target = cam_mod.Vec3{ eye[0] + (rnd.float(f32) - 0.5) * 0.4, eye[1] + (rnd.float(f32) - 0.5) * 0.4, 0.0 };
            const focal = 200.0 + rnd.float(f32) * 800.0;
            const pw = 0.5 + rnd.float(f32) * 3.0;
            const view = cam_mod.lookAtWithRoll(eye, target, (rnd.float(f32) - 0.5) * 90.0);
            const proj = cam_mod.perspective(cam_mod.verticalFovRad(focal), aspect, pipe_mod.NEAR_PLANE_M, pipe_mod.FAR_PLANE_M);
            try expectFrustumClipInvariants(pw, pw / aspect, &view, &proj, eye_z, false, &stats);
        }
    }

    // 7. Edge-on plane, back face, and a deterministic random sweep of cameras, lenses,
    //    rolls, aspects and plane sizes.
    {
        const edge_on = cam_mod.lookAtWithRoll(.{ 2.0, 0.1, 0.0 }, .{ 0, 0.1, 0.0 }, 0.0);
        try expectFrustumClipInvariants(plane_w, plane_h, &edge_on, &proj50, 0.0, true, &stats);
        const back = cam_mod.lookAtWithRoll(.{ 0.2, 0.1, -0.5 }, .{ 0, 0, 0 }, 12.0);
        try expectFrustumClipInvariants(plane_w, plane_h, &back, &proj50, -0.5, true, &stats);

        var prng = std.Random.DefaultPrng.init(0x17c11b);
        const rnd = prng.random();
        const aspects = [_]f32{ 16.0 / 9.0, 9.0 / 16.0, 1.0, 2.39 };
        var i: usize = 0;
        while (i < 3000) : (i += 1) {
            const eye = cam_mod.Vec3{
                (rnd.float(f32) - 0.5) * 2.4,
                (rnd.float(f32) - 0.5) * 2.4,
                if (rnd.float(f32) < 0.9) 0.03 + rnd.float(f32) * 2.5 else -(0.03 + rnd.float(f32) * 1.5),
            };
            const target = cam_mod.Vec3{ (rnd.float(f32) - 0.5) * 1.2, (rnd.float(f32) - 0.5) * 1.2, (rnd.float(f32) - 0.5) * 0.6 };
            const roll = (rnd.float(f32) - 0.5) * 60.0;
            const focal = 12.0 + rnd.float(f32) * 188.0;
            const a = aspects[rnd.uintLessThan(usize, aspects.len)];
            const pw = 0.3 + rnd.float(f32) * 1.7;
            const ph = pw / aspects[rnd.uintLessThan(usize, aspects.len)];
            const view = cam_mod.lookAtWithRoll(eye, target, roll);
            const proj = cam_mod.perspective(cam_mod.verticalFovRad(focal), a, pipe_mod.NEAR_PLANE_M, pipe_mod.FAR_PLANE_M);
            try expectFrustumClipInvariants(pw, ph, &view, &proj, eye[2], true, &stats);
        }
    }

    // The sweep exercised every regime it claims to cover.
    try std.testing.expect(stats.clipped > 500);
    try std.testing.expect(stats.culled > 100);
    try std.testing.expect(stats.coverage_checked > 500);
    try std.testing.expect(stats.max_count > 12);
}

test "issue #17: rounding correction keeps telephoto and large-plane vertices inside the clip volume" {
    const aspect: f32 = 16.0 / 9.0;
    var stats: ClipSweepStats = .{};
    var visible_telephoto: usize = 0;
    // Independent review seed: one-ULP steps in both axes walk off the centroid ray
    // when x/y have different float spacing, sometimes breaking an initially safe vertex.
    var prng = std.Random.DefaultPrng.init(0x9999);
    const rnd = prng.random();
    for (0..50_000) |i| {
        const pw: f32 = if (i % 2 == 0) 1.6 else 10.0 + rnd.float(f32) * 2000.0;
        const ph = pw / aspect;
        const focal: f32 = if (i % 2 == 0) 400.0 + rnd.float(f32) * 2600.0 else 50.0 + rnd.float(f32) * 500.0;
        const z = 0.0202 + rnd.float(f32) * 0.04;
        const eye = cam_mod.Vec3{ (rnd.float(f32) - 0.5) * pw * 0.8, (rnd.float(f32) - 0.5) * ph * 0.8, z };
        const target = cam_mod.Vec3{ eye[0] + (rnd.float(f32) - 0.5) * 0.2, eye[1] + (rnd.float(f32) - 0.5) * 0.2, 0.0 };
        const roll = (rnd.float(f32) - 0.5) * 90.0;
        const view = cam_mod.lookAtWithRoll(eye, target, roll);
        const proj = cam_mod.perspective(cam_mod.verticalFovRad(focal), aspect, pipe_mod.NEAR_PLANE_M, pipe_mod.FAR_PLANE_M);
        try expectFrustumClipInvariants(pw, ph, &view, &proj, z, false, &stats);
        const out = pipe_mod.clipPlaneQuadToFrustum(pw, ph, &view, &proj);
        if (i % 2 == 0 and out.count >= 3) visible_telephoto += 1;
        var k: usize = 0;
        while (k < out.count) : (k += 3) {
            const a = out.verts[k];
            const b = out.verts[k + 1];
            const c = out.verts[k + 2];
            const area = (@as(f64, b.x) - a.x) * (@as(f64, c.y) - a.y) - (@as(f64, b.y) - a.y) * (@as(f64, c.x) - a.x);
            try std.testing.expect(area > 0.0);
        }
    }
    try std.testing.expect(stats.clipped > 20_000);
    try std.testing.expect(visible_telephoto > 20_000);
}

test "issue #17: panned close-macro shots cover real 16:9 border pixel centres" {
    const aspect: f32 = 16.0 / 9.0;
    const Case = struct { width: u32, height: u32, focal: f32, z: f32 };
    for ([_]Case{
        .{ .width = 7680, .height = 4320, .focal = 85.0, .z = 0.05 },
        .{ .width = 7680, .height = 4320, .focal = 200.0, .z = 0.05 },
        .{ .width = 3840, .height = 2160, .focal = 200.0, .z = 0.05 },
        .{ .width = 3840, .height = 2160, .focal = 200.0, .z = 0.025 },
        .{ .width = 1920, .height = 1080, .focal = 200.0, .z = 0.025 },
    }) |c| {
        const view = cam_mod.lookAtWithRoll(.{ 0.6, 0.3, c.z }, .{ 0.6, 0.3, 0.0 }, 0.0);
        const proj = cam_mod.perspective(cam_mod.verticalFovRad(c.focal), aspect, pipe_mod.NEAR_PLANE_M, pipe_mod.FAR_PLANE_M);
        const out = pipe_mod.clipPlaneQuadToFrustum(1.6, 0.9, &view, &proj);
        try std.testing.expect(out.count >= 6);
        // The real projection aspect matters: a 7680x64 strip would reduce horizontal
        // projection error by 67.5x and conceal uncovered full-resolution columns.
        const x = 1.0 - 1.0 / @as(f64, @floatFromInt(c.width));
        const y = 1.0 - 1.0 / @as(f64, @floatFromInt(c.height));
        for ([_][2]f64{ .{ -x, -y }, .{ x, -y }, .{ x, y }, .{ -x, y } }) |p| {
            try std.testing.expect(clippedTrisCover(&out, p, 1.6, 0.9, &view, &proj));
        }
    }
}

test "issue #17: a moving full-frame solid UI plane covers every pixel of every Pass 1 frame" {
    const allocator = std.testing.allocator;
    var egl = try initEglOrSkip();
    defer egl.deinit();
    const caps = gl_mod.GlCaps.queryLive();

    // The segment-cache fixture that exposed the bug: three camera keys close enough that
    // the inflated UI plane overfills the frame on every frame, crossing the side planes.
    var s = stage_mod.makeScoredPreset("issue17-coverage", .macro_reveal);
    s.meta.fps = 24;
    s.meta.duration_sec = 2.0;
    const states = [_]stage_mod.UiState{
        .{ .id = "idle", .label = "Idle", .t_sec = 0.0, .source = "frames/01.png" },
        .{ .id = "palette", .label = "Palette", .t_sec = 0.5, .source = "frames/02.png", .transition = .{ .type = "cut", .duration_sec = 0.0 } },
    };
    var kfs = [_]stage_mod.Keyframe{
        .{ .id = "k0", .t_sec = 0.0, .camera = .{ .position = .{ -0.1, 0.0, 1.3 }, .target = .{ 0.0, 0.0, 0.0 } } },
        .{ .id = "k1", .t_sec = 1.0, .camera = .{ .position = .{ 0.0, 0.0, 1.4 }, .target = .{ 0.0, 0.0, 0.0 } } },
        .{ .id = "k2", .t_sec = 2.0, .camera = .{ .position = .{ 0.15, 0.04, 1.55 }, .target = .{ 0.0, 0.0, 0.0 } } },
    };
    s.states = &states;
    s.keyframes = &kfs;
    s.cues = &.{};

    const w: u32 = 256;
    const h: u32 = 144;
    var pipeline = try pipe_mod.Pipeline.init(caps, w, h);
    defer pipeline.deinit();

    const tw: u32 = 256;
    const th: u32 = 144;
    const px = try allocator.alloc(u8, tw * th * 4);
    defer allocator.free(px);
    var textures: [2]tex_mod.UiTexture = undefined;
    for ([_][4]u8{ .{ 20, 26, 36, 255 }, .{ 232, 238, 248, 255 } }, 0..) |rgba, i| {
        for (0..tw * th) |p| @memcpy(px[p * 4 ..][0..4], &rgba);
        textures[i] = try tex_mod.UiTexture.uploadRgbaLinearMips(allocator, tw, th, px, caps);
    }
    defer for (&textures) |*t| t.deinit();

    const buf = try allocator.alloc(u8, w * h * 4);
    defer allocator.free(buf);
    const aspect: f32 = @as(f32, @floatFromInt(w)) / @as(f32, @floatFromInt(h));
    var failures: usize = 0;
    for (0..48) |f| {
        const t_sec = @as(f64, @floatFromInt(f)) / 24.0;
        const eval = timeline_mod.evaluate(&s, t_sec, f, aspect);
        const out = pipeline.renderFrame(&s, &eval, &textures, .film, .{ .dof_taps = 16 }, false);

        // Pass 1 coverage MRT, read straight from the scene FBO: the UI plane writes its
        // edge alpha, the backdrop writes 0. A dropped triangle shows up as 0 here.
        gl_mod.c.glBindFramebuffer(gl_mod.c.GL_FRAMEBUFFER, pipeline.scene_fbo);
        gl_mod.c.glReadBuffer(gl_mod.c.GL_COLOR_ATTACHMENT1);
        gl_mod.c.glPixelStorei(gl_mod.c.GL_PACK_ALIGNMENT, 1);
        gl_mod.c.glReadPixels(0, 0, @intCast(w), @intCast(h), gl_mod.c.GL_RGBA, gl_mod.c.GL_UNSIGNED_BYTE, buf.ptr);
        gl_mod.c.glReadBuffer(gl_mod.c.GL_COLOR_ATTACHMENT0);
        var uncovered: usize = 0;
        for (0..w * h) |p| {
            if (buf[p * 4] < 250) uncovered += 1;
        }

        // The graded film frame: after the cut the whole frame is the bright UI, so no
        // pixel may fall to the dark backdrop.
        pipeline.readbackRgba8(out.fbo, buf);
        var dark: usize = 0;
        if (eval.curr_state_idx == 1) {
            for (0..w * h) |p| {
                if (buf[p * 4] < 120 or buf[p * 4 + 1] < 120 or buf[p * 4 + 2] < 120) dark += 1;
            }
        }
        if (uncovered != 0 or dark != 0) {
            std.debug.print("issue #17 coverage: frame {d} uncovered={d} dark={d} on {s}\n", .{ f, uncovered, dark, caps.renderer });
            failures += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
}

test "issue #17: a frame-filling UI plane still covers the outermost pixels at the 7680x4320 export limit" {
    const allocator = std.testing.allocator;
    var egl = try initEglOrSkip();
    defer egl.deinit();
    const caps = gl_mod.GlCaps.queryLive();

    const tw: u32 = 64;
    const th: u32 = 36;
    const px = try allocator.alloc(u8, tw * th * 4);
    defer allocator.free(px);
    @memset(px, 255);
    var ui_tex = try tex_mod.UiTexture.uploadRgbaLinearMips(allocator, tw, th, px, caps);
    defer ui_tex.deinit();
    const state_textures = [_]tex_mod.UiTexture{ ui_tex, ui_tex };

    // Thin strips with the export limit's full width (and full height) keep the buffers
    // small while the frame edge sits exactly where it does in an 8K render. The camera is
    // close enough that the plane overfills the frame, so every pixel must be covered;
    // too wide an inward clip margin loses the outermost pixel centres first.
    const Strip = struct { w: u32, h: u32, plane_w: f32, cam_z: f32, focal: f32 = 50.0, pan: [2]f32 = .{ 0.01, -0.01 } };
    for ([_]Strip{
        .{ .w = 7680, .h = 64, .plane_w = 8.0, .cam_z = 0.1 },
        .{ .w = 64, .h = 4320, .plane_w = 1.6, .cam_z = 1.0 },
        // Real 16:9 projection and off-centre close macro: this lost both outermost
        // columns with the previous over-conservative float32 error bound.
        .{ .w = 1920, .h = 1080, .plane_w = 1.6, .cam_z = 0.025, .focal = 200.0, .pan = .{ 0.6, 0.3 } },
    }) |strip| {
        var pipeline = try pipe_mod.Pipeline.init(caps, strip.w, strip.h);
        defer pipeline.deinit();

        var s = stage_mod.makePreset("issue17-8k-border", .macro_reveal);
        s.stage.plane_width_m = strip.plane_w;
        s.lens.focal_length_mm = strip.focal;
        s.lens.max_coc_px = 0.0;
        var kfs = [_]stage_mod.Keyframe{.{
            .id = "k0",
            .t_sec = 0.0,
            .camera = .{ .position = .{ strip.pan[0], strip.pan[1], strip.cam_z }, .target = .{ strip.pan[0], strip.pan[1], 0.0 } },
        }};
        s.keyframes = &kfs;
        const aspect = @as(f32, @floatFromInt(strip.w)) / @as(f32, @floatFromInt(strip.h));
        const eval = timeline_mod.evaluate(&s, 0.0, 0, aspect);

        // The plane really does cross the side planes (this is the clipped path).
        const view = cam_mod.lookAtWithRoll(eval.camera_pos, eval.camera_target, eval.roll_deg);
        const proj = cam_mod.perspective(cam_mod.verticalFovRad(eval.focal_length_mm), aspect, pipe_mod.NEAR_PLANE_M, pipe_mod.FAR_PLANE_M);
        const clipped = pipe_mod.clipPlaneQuadToFrustum(strip.plane_w, strip.plane_w * th / tw, &view, &proj);
        try std.testing.expect(clipped.count >= 6);
        try std.testing.expect(!std.meta.eql(clipped.verts[0], pipe_mod.BASE_PLANE_QUAD[0]));

        _ = pipeline.renderFrame(&s, &eval, &state_textures, .film, .{ .dof_taps = 8 }, false);
        const buf = try allocator.alloc(u8, @as(usize, strip.w) * strip.h * 4);
        defer allocator.free(buf);
        gl_mod.c.glBindFramebuffer(gl_mod.c.GL_FRAMEBUFFER, pipeline.scene_fbo);
        gl_mod.c.glReadBuffer(gl_mod.c.GL_COLOR_ATTACHMENT1);
        gl_mod.c.glPixelStorei(gl_mod.c.GL_PACK_ALIGNMENT, 1);
        gl_mod.c.glReadPixels(0, 0, @intCast(strip.w), @intCast(strip.h), gl_mod.c.GL_RGBA, gl_mod.c.GL_UNSIGNED_BYTE, buf.ptr);
        gl_mod.c.glReadBuffer(gl_mod.c.GL_COLOR_ATTACHMENT0);
        var uncovered: usize = 0;
        for (0..@as(usize, strip.w) * strip.h) |p| {
            if (buf[p * 4] < 250) uncovered += 1;
        }
        if (uncovered != 0) std.debug.print("issue #17 8K border: {d}x{d} uncovered={d} on {s}\n", .{ strip.w, strip.h, uncovered, caps.renderer });
        try std.testing.expectEqual(@as(usize, 0), uncovered);
    }
}

test "Kiln 1.0 parity: StudioApp Notice expiration, text_input/paste, and modal occlusion under CpuDriver" {
    const allocator = std.testing.allocator;
    var preset = stage_mod.makePreset("kiln1-cpu", .macro_reveal);
    var proj = try TestProject.init(&preset);
    defer proj.deinit();

    const app = try studio_app.StudioApp.init(allocator, proj.dir_path);
    defer app.deinit();

    var driver = try kiln.headless.cpu_driver.CpuDriver.init(allocator, .{
        .width = 1600,
        .height = 960,
        .dpr = 1.0,
        .fps_num = 60,
        .fps_den = 1,
    }, @embedFile("studio_atlas"), app.callbacks());
    defer driver.deinit();

    driver.stepOne();

    // 1. Notice expires strictly by VirtualClock `time_secs` (not wall-clock time).
    app.setNotice(true, "Applied preset", .{});
    try std.testing.expect(app.notice != null);
    driver.seekFrames(300); // +5.0 s < 9.0 s undo-notice lifetime
    try std.testing.expect(app.notice != null);
    driver.seekFrames(300); // +10.0 s > 9.0 s lifetime -> deterministically expired
    try std.testing.expect(app.notice == null);

    // 2. Semantic `text` & `adjust` actions route through `AppCallbacks.on_action`, and interactive
    //    `text_input` / `paste` events filter numeric characters and commit on Enter.
    app.perform(.{ .select_key = 1 });
    driver.stepOne();
    var resp: std.Io.Writer.Allocating = .init(allocator);
    defer resp.deinit();

    // Direct semantic `text` action on `key.time` (without prior click).
    try driver.handleCommandJson("{\"op\":\"act\",\"action\":\"text\",\"target\":\"key.time\",\"text\":\"2,5x\"}", &resp.writer);
    try std.testing.expect(std.mem.find(u8, resp.written(), "\"ok\":true") != null);
    try std.testing.expectApproxEqAbs(@as(f64, 2.5), app.session.current.keyframes[1].t_sec, 1e-3);

    // Direct semantic `adjust` action on `lens.focal_length`.
    const focal_before = app.session.current.lens.focal_length_mm;
    resp.clearRetainingCapacity();
    try driver.handleCommandJson("{\"op\":\"act\",\"action\":\"adjust\",\"target\":\"lens.focal_length\",\"delta\":5.0}", &resp.writer);
    try std.testing.expect(std.mem.find(u8, resp.written(), "\"ok\":true") != null);
    try std.testing.expectApproxEqAbs(focal_before + 5.0, app.session.current.lens.focal_length_mm, 1e-3);

    // Interactive click -> `text_input` + `paste` -> Enter commit.
    resp.clearRetainingCapacity();
    try driver.handleCommandJson("{\"op\":\"act\",\"action\":\"click\",\"target\":\"key.time\"}", &resp.writer);
    try std.testing.expect(std.mem.find(u8, resp.written(), "\"ok\":true") != null);
    try std.testing.expect(app.edit != null);
    app.callbacks().on_event.?(app, .{ .text_input = .{ .text = "1,2", .source = .agent } });
    app.callbacks().on_event.?(app, .{ .paste = .{ .text = "5abc", .source = .agent } });
    try std.testing.expectEqualStrings("1.25", app.edit.?.text());

    resp.clearRetainingCapacity();
    try driver.handleCommandJson("{\"op\":\"act\",\"action\":\"key\",\"key\":\"Enter\"}", &resp.writer);
    try std.testing.expect(std.mem.find(u8, resp.written(), "\"ok\":true") != null);
    try std.testing.expect(app.edit == null);
    try std.testing.expectApproxEqAbs(@as(f64, 1.25), app.session.current.keyframes[1].t_sec, 1e-3);

    // Focus loss clears active orbit drag and shift state cleanly.
    app.vp.dragging_orbit = true;
    app.shift_down = true;
    app.callbacks().on_event.?(app, .{ .window_focus = .{ .focused = false } });
    try std.testing.expect(!app.vp.dragging_orbit);
    try std.testing.expect(!app.shift_down);

    // 3. Modal presets menu blocks background controls (`target_occluded`) while keeping menu items clickable.
    app.perform(.presets_toggle);
    driver.stepOne();
    resp.clearRetainingCapacity();
    try driver.handleCommandJson("{\"op\":\"act\",\"action\":\"click\",\"target\":\"mode.stage\"}", &resp.writer);
    try std.testing.expect(std.mem.find(u8, resp.written(), "\"target_occluded\"") != null);

    resp.clearRetainingCapacity();
    try driver.handleCommandJson("{\"op\":\"act\",\"action\":\"click\",\"target\":\"preset.hero_tilt\"}", &resp.writer);
    try std.testing.expect(std.mem.find(u8, resp.written(), "\"ok\":true") != null);
    try std.testing.expectEqual(studio_app.Menu.none, app.menu);
}

test "Kiln 1.0 parity: stage.json v0.1/v0.2 round-trip preserves untouched v0.1 and AudioReport writes determinism_epoch" {
    const allocator = std.testing.allocator;

    // 1. Hand-authored legacy v0.1 project (minimal v0.1 fields, no v0.2 audio/cues) loads,
    //    upgrades defaults in memory, and saves without rewriting schema_version to v0.2.
    {
        var proj = try TestProject.init(null);
        defer proj.deinit();

        const raw_v01 =
            \\{
            \\  "schema_version": "0.1",
            \\  "meta": { "name": "hand-v01", "fps": 60, "duration_sec": 2.0, "resolution": [1920, 1080], "seed": 42 },
            \\  "states": [{ "id": "s1", "t_sec": 0.0, "source": "frames/01.png" }],
            \\  "keyframes": [{ "id": "k1", "t_sec": 0.0, "camera": { "position": [0.0, 0.0, 1.2], "target": [0.0, 0.0, 0.0] } }]
            \\}
            \\
        ;
        try stage_mod.writeBytesAtomic(proj.stage_path, raw_v01);

        var loaded = try stage_mod.loadFromFile(allocator, proj.stage_path);
        defer loaded.deinit();
        try std.testing.expectEqualStrings(stage_mod.SCHEMA_VERSION, loaded.stage().schema_version);
        try std.testing.expectEqualStrings("hand-v01", loaded.stage().meta.name);
        try std.testing.expect(loaded.stage().audio == null);
        try stage_mod.saveAtomic(allocator, proj.stage_path, loaded.stage());

        const saved = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, proj.stage_path, allocator, .limited(1024 * 1024));
        defer allocator.free(saved);
        try std.testing.expect(std.mem.find(u8, saved, "\"schema_version\": \"0.1\"") != null);

        var reloaded = try stage_mod.loadFromFile(allocator, proj.stage_path);
        defer reloaded.deinit();
        try std.testing.expectEqualStrings(stage_mod.SCHEMA_VERSION, reloaded.stage().schema_version);
        try std.testing.expectEqual(@as(u32, 42), reloaded.stage().meta.seed);
    }

    // 2. Scored v0.2 project round-trips byte-for-byte and emits `determinism_epoch` in report.json.
    {
        var v2 = stage_mod.makeScoredPreset("v02-scored", .macro_reveal);
        v2.meta.duration_sec = 1.0;
        var proj = try TestProject.init(&v2);
        defer proj.deinit();

        const before = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, proj.stage_path, allocator, .limited(1024 * 1024));
        defer allocator.free(before);
        try std.testing.expect(std.mem.find(u8, before, "\"schema_version\": \"0.2\"") != null);

        var loaded = try stage_mod.loadFromFile(allocator, proj.stage_path);
        defer loaded.deinit();
        try std.testing.expectEqualStrings(stage_mod.SCHEMA_VERSION_V2, loaded.stage().schema_version);
        try stage_mod.saveAtomic(allocator, proj.stage_path, loaded.stage());

        const after = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, proj.stage_path, allocator, .limited(1024 * 1024));
        defer allocator.free(after);
        try std.testing.expectEqualStrings(before, after);

        var bounced = try audio_mixer.bounce(allocator, loaded.stage(), proj.dir_path, 16.0 / 9.0, null);
        defer bounced.deinit(allocator);
        try std.testing.expectEqualStrings(audio_loud.DETERMINISM_EPOCH, bounced.report.determinism_epoch);

        const rep_path = try proj.path(&.{ "out", "audio", "report.json" });
        defer allocator.free(rep_path);
        try bounced.report.saveAtomic(allocator, rep_path);

        const rep_raw = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, rep_path, allocator, .limited(1024 * 1024));
        defer allocator.free(rep_raw);
        try std.testing.expect(std.mem.find(u8, rep_raw, "\"determinism_epoch\": \"" ++ audio_loud.DETERMINISM_EPOCH ++ "\"") != null);
    }
}

// === Phase 3: Export, P010, Held-Time & Cache Tests ===

fn hasFfmpegEncoder(allocator: std.mem.Allocator, encoder_name: []const u8) !bool {
    const res = std.process.run(allocator, std.testing.io, .{
        .argv = &.{ "ffmpeg", "-hide_banner", "-encoders" },
        .stdout_limit = .limited(2 * 1024 * 1024),
        .stderr_limit = .limited(256 * 1024),
    }) catch |err| return skipIfToolMissing(err);
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) return false;
    return std.mem.find(u8, res.stdout, encoder_name) != null;
}

fn writeSolidTestPng(allocator: std.mem.Allocator, path: []const u8, w: u32, h: u32, rgba: [4]u8) !void {
    const px = try allocator.alloc(u8, @as(usize, w) * @as(usize, h) * 4);
    defer allocator.free(px);
    var i: usize = 0;
    while (i < px.len) : (i += 4) {
        px[i + 0] = rgba[0];
        px[i + 1] = rgba[1];
        px[i + 2] = rgba[2];
        px[i + 3] = rgba[3];
    }
    try png_io.savePng(allocator, path, w, h, px, false);
}

test "Phase 3: desiredReadbackFormat and appendFfmpegArgs for hevc10 (p010 + rgba16 fallback) and closed-GOP" {
    const allocator = std.testing.allocator;

    // P010 requires even width & height; odd dims gracefully fall back to rgba16_from_half_float.
    try std.testing.expectEqual(kiln.headless.readback.PixelFormat.p010, render_4k.desiredReadbackFormat(.hevc10, 3840, 2160));
    try std.testing.expectEqual(kiln.headless.readback.PixelFormat.p010, render_4k.desiredReadbackFormat(.hevc10, 1922, 1080));
    try std.testing.expectEqual(kiln.headless.readback.PixelFormat.rgba16_from_half_float, render_4k.desiredReadbackFormat(.hevc10, 1921, 1080));
    try std.testing.expectEqual(kiln.headless.readback.PixelFormat.rgba16_from_half_float, render_4k.desiredReadbackFormat(.hevc10, 1920, 1081));
    try std.testing.expectEqual(kiln.headless.readback.PixelFormat.rgba8, render_4k.desiredReadbackFormat(.png_seq, 1920, 1080));

    // HEVC10 P010 GPU path: p010le input, zero vflip/scale, BT.709 tags, libx265 yuv420p10le hvc1 + AAC 256k.
    {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);
        try render_4k.appendFfmpegArgs(allocator, &argv, .{
            .readback_path = .p010_gpu,
            .codec = .hevc10,
            .transparent = false,
            .size_str = "3840x2160",
            .fps_str = "60",
            .audio_master_wav = "out/audio/master.wav",
            .out_path = "out/film.mp4",
        });
        const joined = try std.mem.join(allocator, " ", argv.items);
        defer allocator.free(joined);
        try std.testing.expect(std.mem.find(u8, joined, "-pix_fmt p010le -color_range tv -colorspace bt709 -color_primaries bt709 -color_trc bt709") != null);
        try std.testing.expect(std.mem.find(u8, joined, "-vf setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=tv") != null);
        try std.testing.expect(std.mem.find(u8, joined, "vflip") == null);
        try std.testing.expect(std.mem.find(u8, joined, "-c:v libx265") != null);
        try std.testing.expect(std.mem.find(u8, joined, "-pix_fmt yuv420p10le") != null);
        try std.testing.expect(std.mem.find(u8, joined, "-tag:v hvc1") != null);
        try std.testing.expect(std.mem.find(u8, joined, "-movflags +faststart") != null);
        try std.testing.expect(std.mem.find(u8, joined, "-c:a aac -b:a 256k") != null);
    }

    // HEVC10 RGBA16 fallback + closed-GOP segment options.
    {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);
        try render_4k.appendFfmpegArgs(allocator, &argv, .{
            .readback_path = .rgba16_gpu,
            .codec = .hevc10,
            .transparent = false,
            .size_str = "1920x1080",
            .fps_str = "30",
            .out_path = "out/.seg-cache/seg.mp4",
            .closed_gop_str = "30",
            .x265_params_str = "log-level=error:open-gop=0:bframes=0:keyint=30:min-keyint=30:scenecut=0",
            .track_timescale_str = "30000",
        });
        const joined = try std.mem.join(allocator, " ", argv.items);
        defer allocator.free(joined);
        try std.testing.expect(std.mem.find(u8, joined, "-pix_fmt rgba64le") != null);
        try std.testing.expect(std.mem.find(u8, joined, "scale=out_color_matrix=bt709:out_range=tv") != null);
        try std.testing.expect(std.mem.find(u8, joined, "-g 30 -keyint_min 30 -sc_threshold 0 -bf 0") != null);
        try std.testing.expect(std.mem.find(u8, joined, "open-gop=0:bframes=0:keyint=30") != null);
        try std.testing.expect(std.mem.find(u8, joined, "-video_track_timescale 30000") != null);
    }

    // H.264 closed-GOP flags.
    {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);
        try render_4k.appendFfmpegArgs(allocator, &argv, .{
            .readback_path = .nv12_gpu,
            .codec = .h264,
            .transparent = false,
            .size_str = "1280x720",
            .fps_str = "24",
            .out_path = "out/.seg-cache/seg.mp4",
            .closed_gop_str = "24",
            .track_timescale_str = "24000",
        });
        const joined = try std.mem.join(allocator, " ", argv.items);
        defer allocator.free(joined);
        try std.testing.expect(std.mem.find(u8, joined, "-g 24 -keyint_min 24 -sc_threshold 0 -bf 0 -flags +cgop") != null);
        try std.testing.expect(std.mem.find(u8, joined, "-video_track_timescale 24000") != null);
    }
}

test "Phase 3: png_io.savePng (kiln.headless.png) round-trip and --codec png-seq PngStreamEncoder" {
    const allocator = std.testing.allocator;

    // 1. Pure-Zig parallel PNG write + libpng read round-trip (both top-down and bottom-up).
    {
        var proj = try TestProject.init(null);
        defer proj.deinit();

        const w: u32 = 160;
        const h: u32 = 96;
        const src = try allocator.alloc(u8, @as(usize, w) * @as(usize, h) * 4);
        defer allocator.free(src);
        for (0..h) |y| {
            for (0..w) |x| {
                const idx = (y * w + x) * 4;
                src[idx + 0] = @intCast((x * 7 + y * 3) & 0xFF);
                src[idx + 1] = @intCast((y * 11 + x) & 0xFF);
                src[idx + 2] = @intCast((x ^ (y * 5)) & 0xFF);
                src[idx + 3] = @intCast(128 + ((x + y) & 0x7F));
            }
        }

        const p_top = try proj.path(&.{"top.png"});
        defer allocator.free(p_top);
        try png_io.savePng(allocator, p_top, w, h, src, false);
        var dec_top = try png_io.loadPng(allocator, p_top);
        defer dec_top.deinit(allocator);
        try std.testing.expectEqual(w, dec_top.width);
        try std.testing.expectEqual(h, dec_top.height);
        try std.testing.expectEqualSlices(u8, src, dec_top.pixels);

        const p_bot = try proj.path(&.{"bot.png"});
        defer allocator.free(p_bot);
        try png_io.savePng(allocator, p_bot, w, h, src, true);
        var dec_bot = try png_io.loadPng(allocator, p_bot);
        defer dec_bot.deinit(allocator);
        const row_bytes = @as(usize, w) * 4;
        for (0..h) |y| {
            const expected_row = src[(h - 1 - y) * row_bytes ..][0..row_bytes];
            const actual_row = dec_bot.pixels[y * row_bytes ..][0..row_bytes];
            try std.testing.expectEqualSlices(u8, expected_row, actual_row);
        }
    }

    // 2. End-to-end `--codec png-seq` export using `PngStreamEncoder` + Held-Time reuse.
    var egl_probe = try initEglOrSkip();
    egl_probe.deinit();

    var s = stage_mod.makePreset("p3-png-seq", .macro_reveal);
    s.meta.fps = 24;
    s.meta.duration_sec = 0.25; // 6 frames: [0..3] state 0, [4..5] state 1
    s.meta.resolution = .{ 640, 360 };
    s.film.grain_amount = 0.0;
    const states = [_]stage_mod.UiState{
        .{ .id = "s1", .label = "Dark", .t_sec = 0.0, .source = "frames/01.png" },
        .{ .id = "s2", .label = "Bright", .t_sec = 0.16, .source = "frames/02.png", .transition = .{ .type = "cut", .duration_sec = 0.0 } },
    };
    const kfs = [_]stage_mod.Keyframe{
        .{ .id = "k0", .t_sec = 0.0, .camera = .{ .position = .{ 0.0, 0.0, 1.4 }, .target = .{ 0.0, 0.0, 0.0 } } },
    };
    s.states = &states;
    s.keyframes = &kfs;
    s.cues = &.{};

    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const frames_dir = try proj.path(&.{"frames"});
    defer allocator.free(frames_dir);
    try safe_fs.ensureDirPath(frames_dir);
    const f1 = try proj.path(&.{ "frames", "01.png" });
    defer allocator.free(f1);
    const f2 = try proj.path(&.{ "frames", "02.png" });
    defer allocator.free(f2);
    try writeSolidTestPng(allocator, f1, 160, 96, .{ 22, 30, 44, 255 });
    try writeSolidTestPng(allocator, f2, 160, 96, .{ 220, 230, 245, 255 });

    const seq_dir = try proj.path(&.{ "out", "seq" });
    defer allocator.free(seq_dir);
    const summary = try render_4k.run(allocator, .{
        .project_dir = proj.dir_path,
        .out_path = seq_dir,
        .width = 160,
        .height = 96,
        .dof_taps = 16,
        .codec = .png_seq,
        .transparent = true,
    });
    try std.testing.expectEqual(render_4k.ReadbackPath.png_seq, summary.readback_path);
    try std.testing.expectEqual(@as(u64, 6), summary.frames_rendered);
    // Frames 0..3 are state 0 (frames 1,2,3 reused); frames 4..5 are state 1 (frame 5 reused) => 4 reused!
    try std.testing.expectEqual(@as(u64, 4), summary.held_full_reused);

    var imgs: [6]png_io.ImageRgba = undefined;
    var loaded_n: usize = 0;
    defer for (imgs[0..loaded_n]) |*im| im.deinit(allocator);
    for (0..6) |idx| {
        const fname = try std.fmt.allocPrint(allocator, "frame_{d:0>6}.png", .{idx});
        defer allocator.free(fname);
        const fpath = try std.Io.Dir.path.join(allocator, &.{ seq_dir, fname });
        defer allocator.free(fpath);
        imgs[idx] = try png_io.loadPng(allocator, fpath);
        loaded_n += 1;
        try std.testing.expectEqual(@as(u32, 160), imgs[idx].width);
        try std.testing.expectEqual(@as(u32, 96), imgs[idx].height);
    }
    try std.testing.expectEqualSlices(u8, imgs[0].pixels, imgs[1].pixels);
    try std.testing.expectEqualSlices(u8, imgs[0].pixels, imgs[3].pixels);
    try std.testing.expect(!std.mem.eql(u8, imgs[3].pixels, imgs[4].pixels));
    try std.testing.expectEqualSlices(u8, imgs[4].pixels, imgs[5].pixels);

    // 3. Re-rendering a shorter sequence over the same directory prunes stale tail frames
    //    while preserving unrelated user files.
    const note_path = try std.Io.Dir.path.join(allocator, &.{ seq_dir, "notes.txt" });
    defer allocator.free(note_path);
    try safe_fs.writeFileAtomicNoSymlink(note_path, "keep me\n");

    s.meta.duration_sec = 0.125; // 3 frames (frames 3..5 must be pruned)
    try stage_mod.saveAtomic(allocator, proj.stage_path, &s);
    const short_sum = try render_4k.run(allocator, .{
        .project_dir = proj.dir_path,
        .out_path = seq_dir,
        .width = 160,
        .height = 96,
        .dof_taps = 16,
        .codec = .png_seq,
        .transparent = true,
    });
    try std.testing.expectEqual(@as(u64, 3), short_sum.frames_rendered);
    const stale_frame = try std.Io.Dir.path.join(allocator, &.{ seq_dir, "frame_000005.png" });
    defer allocator.free(stale_frame);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, stale_frame, .{}));
    const kept_note = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, note_path, allocator, .limited(1024));
    defer allocator.free(kept_note);
    try std.testing.expectEqualStrings("keep me\n", kept_note);
}

test "Phase 3: Held-Time 4K is pixel-identical vs unskipped for grain > 0 and grain == 0" {
    const allocator = std.testing.allocator;

    var s = stage_mod.makePreset("p3-held-time", .macro_reveal);
    s.meta.fps = 24;
    s.meta.duration_sec = 0.5; // 12 frames: [0..5] held s1, [6..11] held s2
    s.meta.resolution = .{ 640, 360 };
    const states = [_]stage_mod.UiState{
        .{ .id = "s1", .label = "State 1", .t_sec = 0.0, .source = "frames/01.png" },
        .{ .id = "s2", .label = "State 2", .t_sec = 0.25, .source = "frames/02.png", .transition = .{ .type = "cut", .duration_sec = 0.0 } },
    };
    const kfs = [_]stage_mod.Keyframe{
        .{ .id = "k0", .t_sec = 0.0, .camera = .{ .position = .{ -0.1, 0.02, 1.2 }, .target = .{ 0.0, 0.0, 0.0 } } },
    };
    s.states = &states;
    s.keyframes = &kfs;
    s.cues = &.{};

    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const frames_dir = try proj.path(&.{"frames"});
    defer allocator.free(frames_dir);
    try safe_fs.ensureDirPath(frames_dir);
    const f1 = try proj.path(&.{ "frames", "01.png" });
    defer allocator.free(f1);
    const f2 = try proj.path(&.{ "frames", "02.png" });
    defer allocator.free(f2);
    try writeSolidTestPng(allocator, f1, 160, 96, .{ 40, 80, 140, 255 });
    try writeSolidTestPng(allocator, f2, 160, 96, .{ 210, 140, 60, 255 });

    // Scope Subtests A & B so EglHeadless/Pipeline/StateMediaSet each deinit exactly once
    // before Subtest C invokes `render_4k.run` (which owns its own EGL/CGL context).
    {
        var egl = try initEglOrSkip();
        defer egl.deinit();

        const caps = gl_mod.GlCaps.queryLive();
        var pipeline = try pipe_mod.Pipeline.init(caps, 160, 96);
        defer pipeline.deinit();
        var media = try video_source.StateMediaSet.init(allocator, proj.dir_path, s.states, caps, s.meta.fps, false);
        defer media.deinit(true);
        const aspect = media.planeAspect();

        // Subtest A: grain_amount > 0 -> Passes 1-3 skipped on held frames, Pass 4 still runs,
        // pixels match unskipped render bit-for-bit AND grain differs across consecutive held frames!
        {
            s.film.grain_amount = 0.045;
            const n_bytes: usize = 160 * 96 * 4;
            const ref_bufs = try allocator.alloc([]u8, 12);
            defer {
                for (ref_bufs) |b| allocator.free(b);
                allocator.free(ref_bufs);
            }
            for (0..12) |fi| {
                ref_bufs[fi] = try allocator.alloc(u8, n_bytes);
                const eval = timeline_mod.evaluate(&s, timeline_mod.timeSecForFrame(fi, s.meta.fps), fi, aspect);
                const out = pipeline.renderFrame(&s, &eval, media.textures, .film, .{ .dof_taps = 24, .enable_held_skip = false }, false);
                try std.testing.expect(!out.passes13_skipped);
                pipeline.readbackRgba8(out.fbo, ref_bufs[fi]);
            }

            // Verify consecutive held frames actually have different grain.
            try std.testing.expect(!std.mem.eql(u8, ref_bufs[1], ref_bufs[2]));

            pipeline.invalidateHeldCache();
            const opt_buf = try allocator.alloc(u8, n_bytes);
            defer allocator.free(opt_buf);
            var skipped_count: usize = 0;
            for (0..12) |fi| {
                const eval = timeline_mod.evaluate(&s, timeline_mod.timeSecForFrame(fi, s.meta.fps), fi, aspect);
                const out = pipeline.renderFrame(&s, &eval, media.textures, .film, .{ .dof_taps = 24, .enable_held_skip = true }, false);
                if (out.passes13_skipped) skipped_count += 1;
                const expect_skip = (fi != 0 and fi != 6);
                try std.testing.expectEqual(expect_skip, out.passes13_skipped);
                pipeline.readbackRgba8(out.fbo, opt_buf);
                try std.testing.expectEqualSlices(u8, ref_bufs[fi], opt_buf);
            }
            try std.testing.expectEqual(@as(usize, 10), skipped_count);
        }

        // Subtest B: Optical hash sensitivity checks (video frame key, transparent flag, axial_ca, exposure_ev).
        {
            const eval_base = timeline_mod.evaluate(&s, 0.0, 0, aspect);
            const h_base = pipeline.computeFrameOpticalHashes(&s, &eval_base, media.textures, .film, .{ .dof_taps = 24 }, false);
            const h_trans = pipeline.computeFrameOpticalHashes(&s, &eval_base, media.textures, .film, .{ .dof_taps = 24 }, true);
            try std.testing.expect(!std.mem.eql(u8, &h_base.pass13, &h_trans.pass13));

            var s_axial = s;
            s_axial.film.axial_ca += 0.05;
            const eval_axial = timeline_mod.evaluate(&s_axial, 0.0, 0, aspect);
            const h_axial = pipeline.computeFrameOpticalHashes(&s_axial, &eval_axial, media.textures, .film, .{ .dof_taps = 24 }, false);
            try std.testing.expect(!std.mem.eql(u8, &h_base.pass13, &h_axial.pass13));

            var eval_exp = eval_base;
            eval_exp.exposure_ev += 0.5;
            const h_exp = pipeline.computeFrameOpticalHashes(&s, &eval_exp, media.textures, .film, .{ .dof_taps = 24 }, false);
            try std.testing.expectEqualSlices(u8, &h_base.pass13, &h_exp.pass13);
            try std.testing.expect(!std.mem.eql(u8, &h_base.pass4, &h_exp.pass4));

            // Video state key increments must bust pass13 hash.
            var s_vid = s;
            const vstates = [_]stage_mod.UiState{
                .{ .id = "v0", .label = "Vid", .t_sec = 0.0, .source = "frames/demo.mp4" },
            };
            s_vid.states = &vstates;
            const h_v0 = pipeline.computeFrameOpticalHashes(&s_vid, &eval_base, media.textures, .film, .{ .dof_taps = 24, .video_keys = .{ .curr_frame = 0 } }, false);
            const h_v1 = pipeline.computeFrameOpticalHashes(&s_vid, &eval_base, media.textures, .film, .{ .dof_taps = 24, .video_keys = .{ .curr_frame = 1 } }, false);
            try std.testing.expect(!std.mem.eql(u8, &h_v0.pass13, &h_v1.pass13));
        }
    }

    // Subtest C: grain_amount == 0.0 end-to-end full-frame reuse matches unskipped render bit-for-bit.
    s.film.grain_amount = 0.0;
    try stage_mod.saveAtomic(allocator, proj.stage_path, &s);

    const ref_dir = try proj.path(&.{ "out", "ref_seq" });
    defer allocator.free(ref_dir);
    const opt_dir = try proj.path(&.{ "out", "opt_seq" });
    defer allocator.free(opt_dir);

    const sum_ref = try render_4k.run(allocator, .{
        .project_dir = proj.dir_path,
        .out_path = ref_dir,
        .width = 160,
        .height = 96,
        .dof_taps = 24,
        .codec = .png_seq,
        .held_time_opt = false,
    });
    try std.testing.expectEqual(@as(u64, 0), sum_ref.held_passes_skipped);
    try std.testing.expectEqual(@as(u64, 0), sum_ref.held_full_reused);

    const sum_opt = try render_4k.run(allocator, .{
        .project_dir = proj.dir_path,
        .out_path = opt_dir,
        .width = 160,
        .height = 96,
        .dof_taps = 24,
        .codec = .png_seq,
        .held_time_opt = true,
    });
    try std.testing.expectEqual(@as(u64, 0), sum_opt.held_passes_skipped);
    try std.testing.expectEqual(@as(u64, 10), sum_opt.held_full_reused);

    for (0..12) |fi| {
        const fname = try std.fmt.allocPrint(allocator, "frame_{d:0>6}.png", .{fi});
        defer allocator.free(fname);
        const rp = try std.Io.Dir.path.join(allocator, &.{ ref_dir, fname });
        defer allocator.free(rp);
        const op = try std.Io.Dir.path.join(allocator, &.{ opt_dir, fname });
        defer allocator.free(op);
        var im_ref = try png_io.loadPng(allocator, rp);
        defer im_ref.deinit(allocator);
        var im_opt = try png_io.loadPng(allocator, op);
        defer im_opt.deinit(allocator);
        try std.testing.expectEqualSlices(u8, im_ref.pixels, im_opt.pixels);
    }
}

test "Phase 3: HEVC10 P010 GPU export reports yuv420p10le + BT.709 tags and passes verify-cues" {
    const allocator = std.testing.allocator;
    var egl_probe = try initEglOrSkip();
    egl_probe.deinit();

    if (!(try hasFfmpegEncoder(allocator, "libx265"))) {
        if (strictIntegration()) return error.MissingLibx265Encoder;
        return error.SkipZigTest;
    }

    var s = stage_mod.makeScoredPreset("p3-hevc10", .macro_reveal);
    s.meta.fps = 24;
    s.meta.duration_sec = 1.5;
    s.meta.resolution = .{ 640, 360 };
    const states = [_]stage_mod.UiState{
        .{ .id = "idle", .label = "Idle", .t_sec = 0.0, .source = "frames/01.png" },
        .{ .id = "palette", .label = "Palette", .t_sec = 0.75, .source = "frames/02.png", .transition = .{ .type = "cut", .duration_sec = 0.0 } },
    };
    const kfs = [_]stage_mod.Keyframe{
        .{ .id = "k0", .t_sec = 0.0, .camera = .{ .position = .{ -0.1, 0.0, 1.3 }, .target = .{ 0.0, 0.0, 0.0 } } },
        .{ .id = "k1", .t_sec = 1.5, .camera = .{ .position = .{ 0.1, 0.0, 1.5 }, .target = .{ 0.0, 0.0, 0.0 } } },
    };
    const cues = [_]stage_mod.Cue{
        .{ .id = "palette_open", .t_sec = 0.75, .kind = "state_cut", .expect = .{ .state_id = "palette", .luma_delta_min = 0.02, .tol_ms = 50.0 } },
    };
    s.states = &states;
    s.keyframes = &kfs;
    s.cues = &cues;

    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const frames_dir = try proj.path(&.{"frames"});
    defer allocator.free(frames_dir);
    try safe_fs.ensureDirPath(frames_dir);
    const f1 = try proj.path(&.{ "frames", "01.png" });
    defer allocator.free(f1);
    const f2 = try proj.path(&.{ "frames", "02.png" });
    defer allocator.free(f2);
    try writeSolidTestPng(allocator, f1, 256, 144, .{ 18, 22, 32, 255 });
    try writeSolidTestPng(allocator, f2, 256, 144, .{ 235, 240, 248, 255 });

    const out_mp4 = try proj.path(&.{ "out", "hevc10.mp4" });
    defer allocator.free(out_mp4);

    const summary = try render_4k.run(allocator, .{
        .project_dir = proj.dir_path,
        .out_path = out_mp4,
        .width = 256,
        .height = 144,
        .dof_taps = 16,
        .codec = .hevc10,
    });
    try std.testing.expectEqual(@as(u64, 36), summary.frames_rendered);
    try std.testing.expect(summary.readback_path == .p010_gpu or summary.readback_path == .rgba16_gpu or summary.readback_path == .rgba16_cpu);

    // Probe stream pixel format, codec tag, and BT.709 color tags with ffprobe.
    const probe = try std.process.run(allocator, std.testing.io, .{
        .argv = &.{
            "ffprobe",
            "-v",
            "error",
            "-select_streams",
            "v:0",
            "-show_entries",
            "stream=codec_name,codec_tag_string,pix_fmt,color_space,color_primaries,color_transfer,color_range,nb_frames",
            "-of",
            "json",
            out_mp4,
        },
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(256 * 1024),
    });
    defer allocator.free(probe.stdout);
    defer allocator.free(probe.stderr);
    try std.testing.expectEqual(@as(u8, 0), probe.term.exited);
    try std.testing.expect(std.mem.find(u8, probe.stdout, "\"codec_name\": \"hevc\"") != null);
    try std.testing.expect(std.mem.find(u8, probe.stdout, "\"codec_tag_string\": \"hvc1\"") != null);
    try std.testing.expect(std.mem.find(u8, probe.stdout, "\"pix_fmt\": \"yuv420p10le\"") != null);
    try std.testing.expect(std.mem.find(u8, probe.stdout, "\"color_space\": \"bt709\"") != null);
    try std.testing.expect(std.mem.find(u8, probe.stdout, "\"color_primaries\": \"bt709\"") != null);
    try std.testing.expect(std.mem.find(u8, probe.stdout, "\"color_transfer\": \"bt709\"") != null);
    try std.testing.expect(std.mem.find(u8, probe.stdout, "\"color_range\": \"tv\"") != null);
    try std.testing.expect(std.mem.find(u8, probe.stdout, "\"nb_frames\": \"36\"") != null);

    var report = try verify_cues.verifyMedia(allocator, &s, out_mp4);
    defer report.deinit(allocator);
    try std.testing.expect(report.ok);
    try std.testing.expect(report.stream.has_audio);

    // Odd-dimension HEVC10 gracefully falls back to `rgba16_from_half_float` (`rgba64le`) + even pad.
    const out_odd = try proj.path(&.{ "out", "hevc10_odd.mp4" });
    defer allocator.free(out_odd);
    const odd_sum = try render_4k.run(allocator, .{
        .project_dir = proj.dir_path,
        .out_path = out_odd,
        .width = 255,
        .height = 143,
        .dof_taps = 16,
        .codec = .hevc10,
    });
    try std.testing.expect(odd_sum.readback_path == .rgba16_gpu or odd_sum.readback_path == .rgba16_cpu);
    var odd_rep = try verify_cues.verifyMedia(allocator, &s, out_odd);
    defer odd_rep.deinit(allocator);
    try std.testing.expect(odd_rep.ok);
    try std.testing.expectEqual(@as(u64, 36), odd_rep.stream.nb_frames);
}

/// Prints the verifier's per-frame block-mean change for frames `[k_from, k_to]` of `media`, so a
/// failing CI run on another platform shows what the film looked like to it.
fn printBlockDeltas(allocator: std.mem.Allocator, label: []const u8, media: []const u8, k_from: usize, k_to: usize) void {
    const res = std.process.run(allocator, std.testing.io, .{
        .argv = &.{ "ffmpeg", "-v", "error", "-i", media, "-an", "-fps_mode", "passthrough", "-vf", "scale=160:90:flags=area,format=gray", "-f", "rawvideo", "pipe:1" },
        .stdout_limit = .limited(256 * 1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    }) catch return;
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    const n = res.stdout.len / (160 * 90);
    if (n < 2) return;
    const means = verify_cues.blockMeans(allocator, res.stdout, n) catch return;
    defer allocator.free(means);
    const deltas = verify_cues.blockMeanDeltas(allocator, means, n) catch return;
    defer allocator.free(deltas);
    std.debug.print("{s}: block deltas (frame k -> k+1):", .{label});
    for (k_from..@min(k_to + 1, deltas.len)) |k| std.debug.print(" {d}:{d:.5}", .{ k, deltas[k] });
    std.debug.print("\n", .{});
}

/// Prints a verify-cues report in full, so a failing CI run shows why a film didn't verify.
fn printVerifyReport(allocator: std.mem.Allocator, label: []const u8, rep: *const verify_cues.VerifyReport) void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    rep.writeJson(&out.writer) catch return;
    std.debug.print("{s}: verify-cues report:\n{s}\n", .{ label, out.written() });
}

test "Phase 3: 1-second closed-GOP segment cache (--cache) hits prefix on tail edit and passes verify-cues" {
    const allocator = std.testing.allocator;
    var egl_probe = try initEglOrSkip();
    egl_probe.deinit();

    if (!(try hasFfmpegEncoder(allocator, "libx264"))) {
        if (strictIntegration()) return error.MissingLibx264Encoder;
        return error.SkipZigTest;
    }

    var s = stage_mod.makeScoredPreset("p3-seg-cache", .macro_reveal);
    s.meta.fps = 24;
    s.meta.duration_sec = 2.0; // 48 frames = 2x 1-second segments
    s.meta.resolution = .{ 640, 360 };
    const states = [_]stage_mod.UiState{
        .{ .id = "idle", .label = "Idle", .t_sec = 0.0, .source = "frames/01.png" },
        .{ .id = "palette", .label = "Palette", .t_sec = 0.5, .source = "frames/02.png", .transition = .{ .type = "cut", .duration_sec = 0.0 } },
    };
    var kfs = [_]stage_mod.Keyframe{
        .{ .id = "k0", .t_sec = 0.0, .camera = .{ .position = .{ -0.1, 0.0, 1.3 }, .target = .{ 0.0, 0.0, 0.0 } } },
        .{ .id = "k1", .t_sec = 1.0, .camera = .{ .position = .{ 0.0, 0.0, 1.4 }, .target = .{ 0.0, 0.0, 0.0 } } },
        .{ .id = "k2", .t_sec = 2.0, .camera = .{ .position = .{ 0.15, 0.04, 1.55 }, .target = .{ 0.0, 0.0, 0.0 } } },
    };
    const cues = [_]stage_mod.Cue{
        .{ .id = "palette_open", .t_sec = 0.5, .kind = "state_cut", .expect = .{ .state_id = "palette", .luma_delta_min = 0.02, .tol_ms = 50.0 } },
    };
    s.states = &states;
    s.keyframes = &kfs;
    s.cues = &cues;

    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const frames_dir = try proj.path(&.{"frames"});
    defer allocator.free(frames_dir);
    try safe_fs.ensureDirPath(frames_dir);
    const f1 = try proj.path(&.{ "frames", "01.png" });
    defer allocator.free(f1);
    const f2 = try proj.path(&.{ "frames", "02.png" });
    defer allocator.free(f2);
    try writeSolidTestPng(allocator, f1, 256, 144, .{ 20, 26, 36, 255 });
    try writeSolidTestPng(allocator, f2, 256, 144, .{ 232, 238, 248, 255 });

    const cache_dir = try proj.path(&.{ "out", ".seg-cache" });
    defer allocator.free(cache_dir);
    const out1 = try proj.path(&.{ "out", "cold.mp4" });
    defer allocator.free(out1);
    const out2 = try proj.path(&.{ "out", "warm_tail.mp4" });
    defer allocator.free(out2);
    const out3 = try proj.path(&.{ "out", "warm_full.mp4" });
    defer allocator.free(out3);

    // 1. Cold `--cache` render populates both 1-second segments and passes verify-cues.
    const sum1 = try render_4k.run(allocator, .{
        .project_dir = proj.dir_path,
        .out_path = out1,
        .width = 256,
        .height = 144,
        .dof_taps = 16,
        .codec = .h264,
        .use_cache = true,
        .cache_dir = cache_dir,
    });
    try std.testing.expectEqual(@as(u64, 2), sum1.segments_rendered);
    try std.testing.expectEqual(@as(u64, 0), sum1.segments_cached);

    {
        var rep1 = try verify_cues.verifyMedia(allocator, &s, out1);
        defer rep1.deinit(allocator);
        if (!rep1.ok) {
            printVerifyReport(allocator, "segment cache (cold)", &rep1);
            printBlockDeltas(allocator, "segment cache (cold)", out1, 0, 47);
        }
        try std.testing.expect(rep1.ok);
        try std.testing.expectEqual(@as(u64, 48), rep1.stream.nb_frames);
        try std.testing.expectApproxEqAbs(@as(f64, 24.0), rep1.stream.fps, 0.1);
        try std.testing.expectApproxEqAbs(@as(f64, 2.0), rep1.stream.duration_sec, 0.06);
    }

    // Record Step 1 segment filenames so Step 4 deterministically targets the newly rendered
    // Segment 1 (never an unused stale Step 1 segment regardless of filesystem readdir order).
    var step1_names: std.ArrayList([]u8) = .empty;
    defer {
        for (step1_names.items) |name| allocator.free(name);
        step1_names.deinit(allocator);
    }
    {
        var cdir = try std.Io.Dir.cwd().openDir(std.testing.io, cache_dir, .{ .iterate = true });
        defer cdir.close(std.testing.io);
        var it = cdir.iterate();
        while (try it.next(std.testing.io)) |entry| {
            if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".mp4")) {
                try step1_names.append(allocator, try allocator.dupe(u8, entry.name));
            }
        }
        try std.testing.expectEqual(@as(usize, 2), step1_names.items.len);
    }

    // 2. Edit ONLY the final keyframe in Segment 1 (t = 2.0s) -> Segment 0 MUST hit cache,
    //    only Segment 1 re-renders!
    kfs[2].camera.position = .{ 0.35, -0.08, 1.75 };
    try stage_mod.saveAtomic(allocator, proj.stage_path, &s);

    const sum2 = try render_4k.run(allocator, .{
        .project_dir = proj.dir_path,
        .out_path = out2,
        .width = 256,
        .height = 144,
        .dof_taps = 16,
        .codec = .h264,
        .use_cache = true,
        .cache_dir = cache_dir,
    });
    try std.testing.expectEqual(@as(u64, 1), sum2.segments_cached);
    try std.testing.expectEqual(@as(u64, 1), sum2.segments_rendered);

    {
        var rep2 = try verify_cues.verifyMedia(allocator, &s, out2);
        defer rep2.deinit(allocator);
        if (!rep2.ok) printVerifyReport(allocator, "segment cache (warm)", &rep2);
        try std.testing.expect(rep2.ok);
        try std.testing.expectEqual(@as(u64, 48), rep2.stream.nb_frames);
        try std.testing.expectApproxEqAbs(@as(f64, 24.0), rep2.stream.fps, 0.1);
        try std.testing.expectApproxEqAbs(@as(f64, 2.0), rep2.stream.duration_sec, 0.06);
    }

    // 3. Re-render unchanged stage -> 100% cache hit (2 cached, 0 rendered).
    const sum3 = try render_4k.run(allocator, .{
        .project_dir = proj.dir_path,
        .out_path = out3,
        .width = 256,
        .height = 144,
        .dof_taps = 16,
        .codec = .h264,
        .use_cache = true,
        .cache_dir = cache_dir,
    });
    try std.testing.expectEqual(@as(u64, 2), sum3.segments_cached);
    try std.testing.expectEqual(@as(u64, 0), sum3.segments_rendered);

    // 4. Corrupt the active newly-rendered Segment 1 `.mp4` -> probe detects corruption,
    //    regenerates ONLY that segment (1 cached, 1 rendered), and delivers an untruncated 48-frame file.
    {
        var cdir = try std.Io.Dir.cwd().openDir(std.testing.io, cache_dir, .{ .iterate = true });
        defer cdir.close(std.testing.io);
        var it = cdir.iterate();
        var corrupted: ?[]u8 = null;
        defer if (corrupted) |p| allocator.free(p);
        while (try it.next(std.testing.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".mp4")) continue;
            var in_step1 = false;
            for (step1_names.items) |prev| {
                if (std.mem.eql(u8, prev, entry.name)) {
                    in_step1 = true;
                    break;
                }
            }
            if (!in_step1) {
                const full = try std.Io.Dir.path.join(allocator, &.{ cache_dir, entry.name });
                try safe_fs.writeFileAtomicNoSymlink(full, "not-a-valid-mp4");
                corrupted = full;
                break;
            }
        }
        try std.testing.expect(corrupted != null);
    }

    const out4 = try proj.path(&.{ "out", "recovered.mp4" });
    defer allocator.free(out4);
    const sum4 = try render_4k.run(allocator, .{
        .project_dir = proj.dir_path,
        .out_path = out4,
        .width = 256,
        .height = 144,
        .dof_taps = 16,
        .codec = .h264,
        .use_cache = true,
        .cache_dir = cache_dir,
    });
    try std.testing.expectEqual(@as(u64, 1), sum4.segments_cached);
    try std.testing.expectEqual(@as(u64, 1), sum4.segments_rendered);
    {
        var rep4 = try verify_cues.verifyMedia(allocator, &s, out4);
        defer rep4.deinit(allocator);
        if (!rep4.ok) printVerifyReport(allocator, "segment cache (recovered)", &rep4);
        try std.testing.expect(rep4.ok);
        try std.testing.expectEqual(@as(u64, 48), rep4.stream.nb_frames);
    }
}

// === Phase 2: Studio & CpuDriver Tests ===

test "Phase 2 CpuDriver: undo/redo parity, preset apply+undo, TextEdit caret/selection/cancel, SliderState Escape-cancel" {
    const allocator = std.testing.allocator;
    var preset = stage_mod.makeScoredPreset("p2-cpu-core", .macro_reveal);
    preset.meta.duration_sec = 4.0;
    var proj = try TestProject.init(&preset);
    defer proj.deinit();

    const app = try studio_app.StudioApp.init(allocator, proj.dir_path);
    defer app.deinit();

    var drv = try kiln.headless.cpu_driver.CpuDriver.init(allocator, .{
        .width = 1600,
        .height = 960,
        .dpr = 1.0,
    }, @embedFile("studio_atlas"), app.callbacks());
    defer drv.deinit();
    drv.stepOne();

    // 1. Undo/redo byte-parity across semantic adjust
    const initial_json = try stage_mod.serializeAlloc(allocator, &app.session.current);
    defer allocator.free(initial_json);
    {
        const r1 = try drv.adjust("lens.focal_length", 15.0);
        defer allocator.free(r1);
        try std.testing.expect(std.mem.find(u8, r1, "\"ok\":true") != null);
        const edited_json = try stage_mod.serializeAlloc(allocator, &app.session.current);
        defer allocator.free(edited_json);
        try std.testing.expect(!std.mem.eql(u8, initial_json, edited_json));

        const r_undo = try drv.click("history.undo");
        defer allocator.free(r_undo);
        const undone_json = try stage_mod.serializeAlloc(allocator, &app.session.current);
        defer allocator.free(undone_json);
        try std.testing.expectEqualStrings(initial_json, undone_json);

        const r_redo = try drv.click("history.redo");
        defer allocator.free(r_redo);
        const redone_json = try stage_mod.serializeAlloc(allocator, &app.session.current);
        defer allocator.free(redone_json);
        try std.testing.expectEqualStrings(edited_json, redone_json);

        // Undo back to clean initial state
        const r_u2 = try drv.click("history.undo");
        defer allocator.free(r_u2);
    }

    // 2. Preset apply + undo via notice.undo restores exact bytes
    {
        const r_open = try drv.click("camera.presets");
        defer allocator.free(r_open);
        try std.testing.expectEqual(studio_app.Menu.presets, app.menu);
        const r_pick = try drv.click("preset.cinematic_orbit");
        defer allocator.free(r_pick);
        try std.testing.expect(std.mem.find(u8, r_pick, "\"ok\":true") != null);
        try std.testing.expectEqual(studio_app.Menu.none, app.menu);
        try std.testing.expect(app.notice != null and app.notice.?.undo);

        const r_nundo = try drv.click("notice.undo");
        defer allocator.free(r_nundo);
        const restored = try stage_mod.serializeAlloc(allocator, &app.session.current);
        defer allocator.free(restored);
        try std.testing.expectEqualStrings(initial_json, restored);
    }

    // 3. TextEdit: typing, caret move, selection replacement, paste, Escape cancel, and Enter commit
    app.perform(.{ .select_key = 1 });
    drv.stepOne();
    const orig_key_t = app.session.current.keyframes[1].t_sec;
    {
        // Click key.time -> begins TextEdit with selectAll()
        const r_click = try drv.click("key.time");
        defer allocator.free(r_click);
        try std.testing.expect(app.edit != null);
        try std.testing.expect(app.edit.?.ed.hasSelection());

        // Typing replaces selection, Left moves caret, paste inserts at caret
        app.callbacks().on_event.?(app, .{ .text_input = .{ .text = "15", .source = .user } });
        try std.testing.expectEqualStrings("15", app.edit.?.text());
        app.callbacks().on_event.?(app, .{ .key_down = .{ .key = .left, .repeat = false, .mods = .{}, .source = .user } });
        app.callbacks().on_event.?(app, .{ .paste = .{ .text = ".2x", .source = .user } });
        try std.testing.expectEqualStrings("1.25", app.edit.?.text());

        // Escape cancels edit without mutating stage
        const r_esc = try drv.key("Escape");
        defer allocator.free(r_esc);
        try std.testing.expect(app.edit == null);
        try std.testing.expectApproxEqAbs(orig_key_t, app.session.current.keyframes[1].t_sec, 1e-6);

        // Re-open, type 1.75, Enter commits
        const r_click2 = try drv.click("key.time");
        defer allocator.free(r_click2);
        app.callbacks().on_event.?(app, .{ .text_input = .{ .text = "1.75", .source = .user } });
        const r_enter = try drv.key("Enter");
        defer allocator.free(r_enter);
        try std.testing.expect(app.edit == null);
        try std.testing.expectApproxEqAbs(@as(f64, 1.75), app.session.current.keyframes[1].t_sec, 1e-3);
    }

    // 4. SliderState drag + Escape-to-cancel restores pre-drag value cleanly
    app.perform(.deselect);
    drv.stepOne();
    const focal_before = app.session.current.lens.focal_length_mm;
    const undo_depth_before = app.session.undo_stack.items.len;
    const slider_node = drv.find("lens.focal_length").?;
    const sx = slider_node.visible_bounds.x + slider_node.visible_bounds.w * 0.1;
    const sy = slider_node.visible_bounds.y + slider_node.visible_bounds.h * 0.5;
    app.callbacks().on_event.?(app, .{ .pointer_down = .{ .x = sx, .y = sy, .button = .left, .mods = .{}, .source = .user } });
    try std.testing.expect(app.isDragging());
    app.callbacks().on_event.?(app, .{ .pointer_move = .{ .x = sx + slider_node.visible_bounds.w * 0.7, .y = sy, .dx = 100, .dy = 0, .source = .user } });
    try std.testing.expect(@abs(app.session.current.lens.focal_length_mm - focal_before) > 10.0);
    // Escape cancels drag and restores exact pre-drag focal length & undo stack depth
    app.callbacks().on_event.?(app, .{ .key_down = .{ .key = .escape, .repeat = false, .mods = .{}, .source = .user } });
    try std.testing.expect(!app.isDragging());
    try std.testing.expectApproxEqAbs(focal_before, app.session.current.lens.focal_length_mm, 1e-4);
    try std.testing.expectEqual(undo_depth_before, app.session.undo_stack.items.len);
}

test "Phase 2 CpuDriver: ScrollState clipping, TabFocusOrder + modal occlusion, ListNav menus, NLE keys & clipboard pose" {
    const allocator = std.testing.allocator;
    var preset = stage_mod.makeScoredPreset("p2-cpu-nav", .macro_reveal);
    preset.meta.duration_sec = 4.0;
    var proj = try TestProject.init(&preset);
    defer proj.deinit();

    const app = try studio_app.StudioApp.init(allocator, proj.dir_path);
    defer app.deinit();

    // Shorter window so the inspector genuinely overflows and tests ScrollState clipping
    var drv = try kiln.headless.cpu_driver.CpuDriver.init(allocator, .{
        .width = 1400,
        .height = 640,
        .dpr = 1.0,
    }, @embedFile("studio_atlas"), app.callbacks());
    defer drv.deinit();
    drv.stepOne();
    drv.stepOne();

    // 1. ScrollState clipping: bottom slider (`film.grain_amount`) starts clipped; wheel + settle reveals it
    const grain_before = drv.find("film.grain_amount").?;
    try std.testing.expect(!grain_before.visible);
    const insp = drv.find("inspector").?;
    app.callbacks().on_event.?(app, .{ .wheel = .{
        .x = insp.visible_bounds.x + 40,
        .y = insp.visible_bounds.y + 40,
        .dx = 0,
        .dy = -12.0,
        .mods = .{},
        .source = .user,
    } });
    _ = drv.settle(120);
    try std.testing.expect(app.inspector_scroll.offset[1] > 100.0);
    try std.testing.expect(!app.inspector_scroll.isMoving());
    try std.testing.expect(drv.find("film.grain_amount").?.visible);

    // 2. TabFocusOrder cycles forward/backward and respects modal occlusion barriers
    const r_tab1 = try drv.key("Tab");
    defer allocator.free(r_tab1);
    const first_focus = try allocator.dupe(u8, app.focusedId().?);
    defer allocator.free(first_focus);
    const r_tab2 = try drv.key("Tab");
    defer allocator.free(r_tab2);
    try std.testing.expect(!std.mem.eql(u8, first_focus, app.focusedId().?));
    const r_stab = try drv.key("shift+Tab");
    defer allocator.free(r_stab);
    try std.testing.expectEqualStrings(first_focus, app.focusedId().?);

    // Modal export.panel occludes background controls AND traps Tab cycling inside the modal
    app.perform(.export_toggle);
    drv.stepOne();
    const r_occ = try drv.click("mode.stage");
    defer allocator.free(r_occ);
    try std.testing.expect(std.mem.find(u8, r_occ, "\"target_occluded\"") != null);
    const r_mtab = try drv.key("Tab");
    defer allocator.free(r_mtab);
    try std.testing.expect(std.mem.startsWith(u8, app.focusedId().?, "export."));
    app.perform(.export_toggle);
    drv.stepOne();

    // 3. ListNav in Presets menu: Down + typeahead ("r" -> Rack) + Enter applies focus_rack
    app.perform(.presets_toggle);
    drv.stepOne();
    try std.testing.expectEqual(@as(?usize, 0), app.menu_nav.active);
    const r_down = try drv.key("Down");
    defer allocator.free(r_down);
    try std.testing.expectEqual(@as(?usize, 1), app.menu_nav.active);
    const r_type = try drv.key("r");
    defer allocator.free(r_type);
    try std.testing.expectEqual(@as(?usize, 2), app.menu_nav.active); // "Rack"
    const r_commit = try drv.key("Enter");
    defer allocator.free(r_commit);
    try std.testing.expectEqual(studio_app.Menu.none, app.menu);
    try std.testing.expectEqual(@as(usize, 2), app.session.current.keyframes.len);

    // 4. ListNav in Easing menu: Down/Up/Enter updates selected keyframe easing
    app.perform(.{ .select_key = 1 });
    drv.stepOne();
    app.perform(.easing_menu_toggle);
    drv.stepOne();
    const r_type_e = try drv.key("s"); // "Steady" or "Spring"
    defer allocator.free(r_type_e);
    const chosen_idx = app.menu_nav.active.?;
    const r_enter_e = try drv.key("Enter");
    defer allocator.free(r_enter_e);
    try std.testing.expectEqual(studio_app.Menu.none, app.menu);
    try std.testing.expectEqualStrings(studio_app.EASINGS[chosen_idx].toString(), app.session.current.keyframes[1].easing);

    // 5. Clipboard camera-pose copy/paste (`Ctrl+C` on key 0 -> `Ctrl+V` on key 1)
    app.perform(.{ .select_key = 0 });
    const src_pos = app.session.current.keyframes[0].camera.position;
    const r_copy = try drv.key("ctrl+c");
    defer allocator.free(r_copy);
    try std.testing.expect(app.copied_pose != null);
    app.perform(.{ .select_key = 1 });
    const r_paste = try drv.key("ctrl+v");
    defer allocator.free(r_paste);
    try std.testing.expectApproxEqAbs(src_pos[0], app.session.current.keyframes[1].camera.position[0], 1e-5);
    try std.testing.expectApproxEqAbs(src_pos[2], app.session.current.keyframes[1].camera.position[2], 1e-5);

    // 6. NLE keys (`.period`, `.comma`, `.left_bracket`, `.right_bracket`, `.media_play_pause`)
    app.seek(0.0);
    const r_fwd = try drv.key("period");
    defer allocator.free(r_fwd);
    try std.testing.expect(app.vp.playhead_sec > 0.0);
    const r_back = try drv.key("comma");
    defer allocator.free(r_back);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), app.vp.playhead_sec, 1e-6);
    const r_next_k = try drv.key("right_bracket");
    defer allocator.free(r_next_k);
    try std.testing.expectApproxEqAbs(app.session.current.keyframes[1].t_sec, app.vp.playhead_sec, 1e-3);
    const r_prev_k = try drv.key("left_bracket");
    defer allocator.free(r_prev_k);
    try std.testing.expectApproxEqAbs(app.session.current.keyframes[0].t_sec, app.vp.playhead_sec, 1e-3);
    const r_pp = try drv.key("media_play_pause");
    defer allocator.free(r_pp);
    try std.testing.expect(app.vp.playing);
    const r_pp2 = try drv.key("media_play_pause");
    defer allocator.free(r_pp2);
    try std.testing.expect(!app.vp.playing);

    // 7. Desired cursor hints per hovered semantic role
    const vp_node = drv.find("stage.viewport").?;
    const vp_c = vp_node.hitCenter();
    app.vp.mode = .film;
    try std.testing.expectEqual(kiln.host.types.CursorShape.crosshair, app.desiredCursor(vp_c[0], vp_c[1]));
    app.vp.mode = .stage;
    try std.testing.expectEqual(kiln.host.types.CursorShape.grab, app.desiredCursor(vp_c[0], vp_c[1]));
    const sl_c = drv.find("lens.focal_length").?.hitCenter();
    try std.testing.expectEqual(kiln.host.types.CursorShape.ew_resize, app.desiredCursor(sl_c[0], sl_c[1]));
    const btn_c = drv.find("mode.film").?.hitCenter();
    try std.testing.expectEqual(kiln.host.types.CursorShape.pointer, app.desiredCursor(btn_c[0], btn_c[1]));
}

test "Phase 2 CpuDriver: file_drop insertion/replace/audio, solo non-persistence, curve cache, and <600 element budget" {
    const allocator = std.testing.allocator;
    var preset = stage_mod.makeScoredPreset("p2-cpu-budget", .macro_reveal);
    preset.meta.duration_sec = 1.0;
    var proj = try TestProject.init(&preset);
    defer proj.deinit();

    // Create external PNG and 48 kHz stereo WAV files for drag-and-drop tests
    const drop_png = try proj.path(&.{"drop_screen.png"});
    defer allocator.free(drop_png);
    {
        var px: [16 * 9 * 4]u8 = undefined;
        for (0..16 * 9) |i| {
            px[i * 4 + 0] = 60;
            px[i * 4 + 1] = 140;
            px[i * 4 + 2] = 220;
            px[i * 4 + 3] = 255;
        }
        try png_io.savePng(allocator, drop_png, 16, 9, &px, false);
    }
    const drop_wav = try proj.path(&.{"drop_chime.wav"});
    defer allocator.free(drop_wav);
    {
        var wbuf = try audio_wav.StereoBuffer.initZero(allocator, 4800); // 0.1 s @ 48 kHz
        defer wbuf.deinit(allocator);
        for (0..wbuf.frames) |i| {
            const s: f32 = @floatCast(0.25 * @sin(2.0 * std.math.pi * 440.0 * @as(f64, @floatFromInt(i)) / 48000.0));
            wbuf.set(i, s, s);
        }
        try audio_wav.writeWavF32(allocator, drop_wav, &wbuf);
    }

    const app = try studio_app.StudioApp.init(allocator, proj.dir_path);
    defer app.deinit();

    var drv = try kiln.headless.cpu_driver.CpuDriver.init(allocator, .{
        .width = 1600,
        .height = 960,
        .dpr = 1.0,
    }, @embedFile("studio_atlas"), app.callbacks());
    defer drv.deinit();

    // 1. Worst-case element-count budget: BOTH camera curves AND multi-stem audio + ride curve open!
    app.perform(.camera_toggle);
    app.perform(.audio_toggle);
    app.perform(.{ .stem_select = 1 }); // camera-ridden stem ("Pull") opens extra ride row
    drv.stepOne();
    drv.stepOne();
    const peak_elems = drv.layout_ctx.elementCount();
    try std.testing.expect(peak_elems < 450);
    // Curve cache hits on unchanged frames (rebuilds stays 1 across repeated stepOne() calls)
    const rebuilds_before = app.curve_cache.eval_rebuilds;
    try std.testing.expect(rebuilds_before >= 1);
    drv.stepOne();
    drv.stepOne();
    try std.testing.expectEqual(rebuilds_before, app.curve_cache.eval_rebuilds);

    // 2. Domain `on_action` verbs (`seek`, `set_mode`, `solo_stem`)
    {
        const r_seek = try drv.commandAlloc(allocator, "{\"op\":\"act\",\"action\":\"seek\",\"value\":\"0.5\"}");
        defer allocator.free(r_seek);
        try std.testing.expect(std.mem.find(u8, r_seek, "\"ok\":true") != null);
        try std.testing.expectApproxEqAbs(@as(f64, 0.5), app.vp.playhead_sec, 1e-4);

        const r_mode = try drv.commandAlloc(allocator, "{\"op\":\"act\",\"action\":\"set_mode\",\"value\":\"stage\"}");
        defer allocator.free(r_mode);
        try std.testing.expectEqual(pipe_mod.RenderMode.stage, app.vp.mode);

        const r_solo = try drv.commandAlloc(allocator, "{\"op\":\"act\",\"action\":\"solo_stem\",\"value\":\"0\"}");
        defer allocator.free(r_solo);
        try std.testing.expect(app.live_mix.isSolo(0));
    }

    // 3. `solo` is strictly session-only and never persisted to stage.json
    try app.session.flushSave();
    const raw_stage = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, app.session.stage_path, allocator, .limited(4 * 1024 * 1024));
    defer allocator.free(raw_stage);
    try std.testing.expect(std.mem.find(u8, raw_stage, "\"solo\"") == null);

    // 4. `Event.file_drop`: PNG onto Screens lane inserts a new state at timeAtX(x)
    const states_before = app.session.current.states.len;
    const screens_lane = drv.find("timeline.screens").?;
    const drop_x = screens_lane.visible_bounds.x + screens_lane.visible_bounds.w * 0.5;
    const drop_y = screens_lane.visible_bounds.y + screens_lane.visible_bounds.h * 0.5;
    app.callbacks().on_event.?(app, .{ .file_drop = .{ .path = drop_png, .x = drop_x, .y = drop_y } });
    try std.testing.expectEqual(states_before + 1, app.session.current.states.len);

    // 5. `Event.file_drop`: PNG onto Picture replaces active state's source and writes frames/ file
    const active_idx = @min(app.eval.next_state_idx, app.session.current.states.len - 1);
    const prev_source = try allocator.dupe(u8, app.session.current.states[active_idx].source);
    defer allocator.free(prev_source);
    const vp_c = drv.find("stage.viewport").?.hitCenter();
    app.callbacks().on_event.?(app, .{ .file_drop = .{ .path = drop_png, .x = vp_c[0], .y = vp_c[1] } });
    try std.testing.expectEqual(states_before + 1, app.session.current.states.len);
    const replaced_source = app.session.current.states[active_idx].source;
    try std.testing.expect(!std.mem.eql(u8, prev_source, replaced_source));
    try std.testing.expect(std.mem.startsWith(u8, replaced_source, "frames/"));
    const replaced_abs = try proj.path(&.{replaced_source});
    defer allocator.free(replaced_abs);
    _ = try std.Io.Dir.cwd().statFile(std.testing.io, replaced_abs, .{});

    // 6. `Event.file_drop`: WAV onto Audio lane imports 48 kHz WAV and appends stem
    const stems_before = app.session.current.audio.?.stems.?.len;
    const audio_c = drv.find("timeline.audio.lane").?.hitCenter();
    app.callbacks().on_event.?(app, .{ .file_drop = .{ .path = drop_wav, .x = audio_c[0], .y = audio_c[1] } });
    try std.testing.expectEqual(stems_before + 1, app.session.current.audio.?.stems.?.len);

    // 7. Off-thread LiveMix async bounce completes without blocking and matches deterministic sync hash
    app.live_mix.async_enabled = true;
    app.session.markDirty();
    app.live_mix.notifyStageRevisionAt(app.session.revision, true, 0.0);
    // Advance virtual clock past 0.15s debounce -> spawns worker thread without blocking UI
    _ = app.live_mix.tickAt(&app.session.current, app.session.project_dir, app.session.plane_aspect, app.session.revision, 0.5, false);
    try std.testing.expect(app.live_mix.isBouncingAsync());
    const wait_timer = safe_fs.Timer.start();
    while (app.live_mix.isBouncingAsync() and wait_timer.readMs() < 5000.0) {
        _ = app.live_mix.tickAt(&app.session.current, app.session.project_dir, app.session.plane_aspect, app.session.revision, 0.6, false);
        std.Thread.yield() catch {};
    }
    try std.testing.expect(!app.live_mix.isBouncingAsync());
    const async_hash = app.live_mix.bounced.?.master.sha256Hex();
    // Force synchronous bounce on exact same revision -> byte-identical master hash!
    try app.live_mix.rebounceNow(&app.session.current, app.session.project_dir, app.session.plane_aspect, app.session.revision);
    const sync_hash = app.live_mix.bounced.?.master.sha256Hex();
    try std.testing.expectEqualStrings(&sync_hash, &async_hash);
}

test "Phase 2 CpuDriver: stress element budget (16 stems, 24 screens, 12 keys) and adversarial regressions" {
    const allocator = std.testing.allocator;
    var preset = stage_mod.makeScoredPreset("p2-stress", .macro_reveal);
    preset.meta.duration_sec = 4.0;

    // Build a maxed-out stage: 24 screens, 12 keyframes, 16 stems (first has camera ride)
    var states: [24]stage_mod.UiState = undefined;
    var state_ids: [24][16]u8 = undefined;
    for (0..24) |i| {
        const id_slice = std.fmt.bufPrint(&state_ids[i], "scr-{d:0>2}", .{i}) catch unreachable;
        states[i] = .{
            .id = id_slice,
            .source = "frames/frame_0001.png",
            .t_sec = @as(f64, @floatFromInt(i)) * (3.8 / 23.0),
        };
    }
    preset.states = &states;

    var kfs: [12]stage_mod.Keyframe = undefined;
    var kf_ids: [12][16]u8 = undefined;
    for (0..12) |i| {
        const kid = std.fmt.bufPrint(&kf_ids[i], "kf-{d:0>2}", .{i}) catch unreachable;
        const frac: f32 = @as(f32, @floatFromInt(i)) / 11.0;
        kfs[i] = .{
            .id = kid,
            .t_sec = @as(f64, frac) * 4.0,
            .camera = .{
                .position = .{ -0.6 + frac * 1.2, 0.15, 1.4 - frac * 0.4 },
                .target = .{ 0.0, 0.0, 0.0 },
                .roll_deg = 0.0,
            },
            .easing = stage_mod.EasingKind.ease_in_out.toString(),
        };
    }
    preset.keyframes = &kfs;

    var stems: [16]stage_mod.AudioStem = undefined;
    var stem_ids: [16][16]u8 = undefined;
    var stem_labels: [16][16]u8 = undefined;
    const base_stems = preset.audio.?.stems.?;
    for (0..16) |i| {
        const sid = std.fmt.bufPrint(&stem_ids[i], "stem-{d:0>2}", .{i}) catch unreachable;
        const slbl = std.fmt.bufPrint(&stem_labels[i], "Stem {d:0>2}", .{i}) catch unreachable;
        stems[i] = base_stems[i % base_stems.len];
        stems[i].id = sid;
        stems[i].label = slbl;
    }
    preset.audio.?.stems = &stems;

    var proj = try TestProject.init(&preset);
    defer proj.deinit();

    // Prepare a valid 48 kHz WAV for the 17th-stem overflow drop test (H1)
    const drop_wav = try proj.path(&.{"overflow_17th.wav"});
    defer allocator.free(drop_wav);
    {
        var wbuf = try audio_wav.StereoBuffer.initZero(allocator, 4800);
        defer wbuf.deinit(allocator);
        try audio_wav.writeWavF32(allocator, drop_wav, &wbuf);
    }

    const app = try studio_app.StudioApp.init(allocator, proj.dir_path);
    defer app.deinit();

    var drv = try kiln.headless.cpu_driver.CpuDriver.init(allocator, .{
        .width = 1600,
        .height = 960,
        .dpr = 1.0,
    }, @embedFile("studio_atlas"), app.callbacks());
    defer drv.deinit();

    // 1. Stress element budget: 16 stems + 24 screens + 12 keyframes + camera curves + audio + ride curve
    //    (Pre-Phase-2 emitted >3,100 Clay elements here; CustomPass keeps it O(rows) < 800.)
    app.perform(.camera_toggle);
    app.perform(.audio_toggle);
    app.perform(.{ .stem_select = 1 });
    drv.stepOne();
    drv.stepOne();
    const stress_elems = drv.layout_ctx.elementCount();
    try std.testing.expect(stress_elems < 800);

    // 2. H1 regression: dropping a 17th WAV onto a 16-stem stage fails cleanly, preserves valid stage, leaves no orphan
    const audio_c = drv.find("timeline.audio.lane").?.hitCenter();
    app.callbacks().on_event.?(app, .{ .file_drop = .{ .path = drop_wav, .x = audio_c[0], .y = audio_c[1] } });
    try std.testing.expectEqual(@as(usize, 16), app.session.current.audio.?.stems.?.len);
    try std.testing.expect(app.notice != null);
    // Stage must remain valid and serializable (no dangling slice pointers!)
    const ser_after_fail = try stage_mod.serializeAlloc(allocator, &app.session.current);
    defer allocator.free(ser_after_fail);
    const orphan_check = try proj.path(&.{ "audio", "overflow_17th.wav" });
    defer allocator.free(orphan_check);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, orphan_check, .{}));

    // 3. H2 regression: non-finite / out-of-range delta on select_key and solo_stem returns invalid_index without crashing
    {
        const r_big_key = try drv.commandAlloc(allocator, "{\"op\":\"act\",\"action\":\"select_key\",\"delta\":1e30}");
        defer allocator.free(r_big_key);
        try std.testing.expect(std.mem.find(u8, r_big_key, "\"invalid_index\"") != null);

        const r_big_stem = try drv.commandAlloc(allocator, "{\"op\":\"act\",\"action\":\"solo_stem\",\"delta\":1e30}");
        defer allocator.free(r_big_stem);
        try std.testing.expect(std.mem.find(u8, r_big_stem, "\"invalid_index\"") != null);

        const r_oob_stem = try drv.commandAlloc(allocator, "{\"op\":\"act\",\"action\":\"mute_stem\",\"value\":\"99\"}");
        defer allocator.free(r_oob_stem);
        try std.testing.expect(std.mem.find(u8, r_oob_stem, "\"invalid_index\"") != null);
    }

    // 4. M5 regression: invalid numeric text returns invalid_number; unselected keyframe target rejects without pushing undo
    {
        app.perform(.deselect);
        drv.stepOne();
        const undo_before = app.session.undo_stack.items.len;

        const r_nan = try drv.text("lens.focal_length", "abc");
        defer allocator.free(r_nan);
        try std.testing.expect(std.mem.find(u8, r_nan, "\"invalid_number\"") != null);

        const r_nokey = try drv.commandAlloc(allocator, "{\"op\":\"act\",\"action\":\"text\",\"target\":\"key.time\",\"value\":\"1.5\"}");
        defer allocator.free(r_nokey);
        try std.testing.expect(std.mem.find(u8, r_nokey, "\"ok\":false") != null);

        // Direct callback guard when no keyframe is selected (defends against stale-tree actions)
        const direct_text = app.callbacks().on_action.?(app, .{ .action = "text", .target = "key.time", .value = "1.5" });
        try std.testing.expectEqualStrings("no_keyframe_selected", direct_text.err);

        const direct_adj = app.callbacks().on_action.?(app, .{ .action = "adjust", .target = "key.time", .delta = 0.5 });
        try std.testing.expectEqualStrings("no_keyframe_selected", direct_adj.err);

        try std.testing.expectEqual(undo_before, app.session.undo_stack.items.len);
    }

    // 5. M1 regression: mid-drag Ctrl+Z is swallowed; subsequent Escape still rolls back exact pre-drag focal length & undo depth
    {
        const focal_before = app.session.current.lens.focal_length_mm;
        const undo_before = app.session.undo_stack.items.len;
        const sl = drv.find("lens.focal_length").?;
        const sx = sl.visible_bounds.x + sl.visible_bounds.w * 0.15;
        const sy = sl.visible_bounds.y + sl.visible_bounds.h * 0.5;
        app.callbacks().on_event.?(app, .{ .pointer_down = .{ .x = sx, .y = sy, .button = .left, .mods = .{}, .source = .user } });
        app.callbacks().on_event.?(app, .{ .pointer_move = .{ .x = sx + sl.visible_bounds.w * 0.6, .y = sy, .dx = 80, .dy = 0, .source = .user } });
        try std.testing.expect(@abs(app.session.current.lens.focal_length_mm - focal_before) > 5.0);
        // Attempt mid-drag Ctrl+Z (must be swallowed!)
        app.callbacks().on_event.?(app, .{ .key_down = .{ .key = .z, .repeat = false, .mods = .{ .ctrl = true }, .source = .user } });
        try std.testing.expect(app.isDragging());
        // Escape cleanly restores pre-drag focal length and undo depth
        app.callbacks().on_event.?(app, .{ .key_down = .{ .key = .escape, .repeat = false, .mods = .{}, .source = .user } });
        try std.testing.expect(!app.isDragging());
        try std.testing.expectApproxEqAbs(focal_before, app.session.current.lens.focal_length_mm, 1e-4);
        try std.testing.expectEqual(undo_before, app.session.undo_stack.items.len);
    }

    // 6. M2 regression: collapsing a focused slider's section clears stale focus instead of mutating hidden control
    {
        const r_foc = try drv.commandAlloc(allocator, "{\"op\":\"act\",\"action\":\"focus\",\"target\":\"lens.focal_length\"}");
        defer allocator.free(r_foc);
        try std.testing.expect(std.mem.find(u8, r_foc, "\"ok\":true") != null);
        const focal_before = app.session.current.lens.focal_length_mm;
        app.perform(.{ .section_toggle = .lens });
        app.seek(0.0);
        drv.stepOne();
        const r_right = try drv.key("Right");
        defer allocator.free(r_right);
        try std.testing.expectApproxEqAbs(focal_before, app.session.current.lens.focal_length_mm, 1e-5);
        try std.testing.expect(app.focusedId() == null);
        try std.testing.expect(app.vp.playhead_sec > 0.0);
        app.perform(.{ .section_toggle = .lens });
    }

    // 7. Clipboard pose JSON: valid `.paste` updates camera pose; invalid/non-finite `.paste` does NOT fall back to stale pose
    {
        app.perform(.{ .select_key = 0 });
        const r_copy = try drv.key("ctrl+c");
        defer allocator.free(r_copy);
        try std.testing.expect(app.copied_pose != null);

        app.perform(.{ .select_key = 2 });
        const good_json = "{\"dolly_camera_pose\":{\"position\":[0.42,-0.15,1.88],\"target\":[0.05,0.02,0.0],\"roll_deg\":3.5}}";
        app.callbacks().on_event.?(app, .{ .paste = .{ .text = good_json, .source = .user } });
        try std.testing.expectApproxEqAbs(@as(f32, 0.42), app.session.current.keyframes[2].camera.position[0], 1e-4);
        try std.testing.expectApproxEqAbs(@as(f32, 3.5), app.session.current.keyframes[2].camera.roll_deg, 1e-4);

        // Invalid JSON paste must NOT overwrite keyframe 2 with stale `copied_pose` from keyframe 0!
        app.callbacks().on_event.?(app, .{ .paste = .{ .text = "not json at all", .source = .user } });
        try std.testing.expectApproxEqAbs(@as(f32, 0.42), app.session.current.keyframes[2].camera.position[0], 1e-4);
    }
}

// === Phase 4: Live Co-Director, kiln-agent & Glass Witness Tests ===

fn makeShortTestSockDir(allocator: std.mem.Allocator, tag: []const u8) ![]u8 {
    const pid = std.c.getpid();
    const path = try std.fmt.allocPrint(allocator, "/tmp/dolly-{s}-{d}", .{ tag, pid });
    errdefer allocator.free(path);
    try safe_fs.ensureDirPath(path);
    return path;
}

fn runSocketClientRpc(
    allocator: std.mem.Allocator,
    srv: *mcp_server.McpServer,
    live_host: *agent_bridge.LiveStudioHost,
    req_line: []const u8,
) ![]u8 {
    const Job = struct {
        alloc: std.mem.Allocator,
        mcp: *mcp_server.McpServer,
        line: []const u8,
        out: ?[]u8 = null,
        err: ?anyerror = null,
        done: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            defer self.done.store(true, .release);
            var w: std.Io.Writer.Allocating = .init(self.alloc);
            self.mcp.handleJsonLine(self.line, &w.writer) catch |e| {
                w.deinit();
                self.err = e;
                return;
            };
            self.out = w.toOwnedSlice() catch |e| {
                w.deinit();
                self.err = e;
                return;
            };
        }
    };

    var job = Job{ .alloc = allocator, .mcp = srv, .line = req_line };
    var thr = try std.Thread.spawn(.{}, Job.run, .{&job});

    const timer = safe_fs.Timer.start();
    // Keep pumping `pollOnce()` until the client finishes reading the full response line:
    // on macOS (`SO_SNDBUF` = 8 KiB), larger non-blocking responses like `kiln_snapshot`
    // drain across multiple `pollOnce()` ticks.
    while (!job.done.load(.acquire) and timer.readMs() < 15_000.0) {
        const n = live_host.pollOnce();
        if (n == 0 and !job.done.load(.acquire)) {
            if (live_host.listenFd()) |lfd| {
                var pfd = [1]std.c.pollfd{.{ .fd = lfd, .events = std.posix.POLL.IN, .revents = 0 }};
                _ = std.c.poll(&pfd, 1, 1);
            } else {
                std.Thread.yield() catch {};
            }
        }
    }
    thr.join();

    if (job.err) |e| return e;
    return job.out orelse error.NoSocketResponse;
}

test "Phase 4: live Unix-socket attach, coalesced agent undo + Ctrl+Z rollback, Ghost Reticle, and drag refusal" {
    const allocator = std.testing.allocator;
    var preset = stage_mod.makeScoredPreset("p4-live-sock", .macro_reveal);
    preset.meta.duration_sec = 4.0;
    var proj = try TestProject.init(&preset);
    defer proj.deinit();

    // Two distinct project directories yield distinct project-hash-scoped `dolly-<8hex>` socket names.
    var proj2 = try TestProject.init(&preset);
    defer proj2.deinit();
    var name1_buf: [32]u8 = undefined;
    var name2_buf: [32]u8 = undefined;
    const name1 = try agent_bridge.projectAppName(allocator, proj.dir_path, &name1_buf);
    const name2 = try agent_bridge.projectAppName(allocator, proj2.dir_path, &name2_buf);
    try std.testing.expect(std.mem.startsWith(u8, name1, "dolly-"));
    try std.testing.expect(!std.mem.eql(u8, name1, name2));

    // Short `/tmp` socket directory avoids long-path fallback in Kiln v1.0.0-rc.1 (issue #37).
    const sock_dir = try makeShortTestSockDir(allocator, "p4live");
    defer {
        std.Io.Dir.cwd().deleteTree(std.testing.io, sock_dir) catch {};
        allocator.free(sock_dir);
    }

    const app = try studio_app.StudioApp.init(allocator, proj.dir_path);
    defer app.deinit();

    const measure = struct {
        fn call(s: []const u8, _: u16, sz: u16, _: u16, _: ?*anyopaque) kiln.layout.clay.c.Clay_Dimensions {
            return .{ .width = @as(f32, @floatFromInt(s.len * sz)) * 0.55, .height = @floatFromInt(sz) };
        }
    }.call;
    const layout_ctx = try kiln.layout.clay.LayoutContext.init(allocator, .{ .width = 1600, .height = 960, .max_elements = 4096 }, measure, null);
    defer layout_ctx.deinit();

    const live_host = try agent_bridge.LiveStudioHost.init(allocator, app, layout_ctx, .{
        .dir_override = sock_dir,
        .resilient = false,
        .write_timeout_ms = agent_bridge.INTERACTIVE_WRITE_TIMEOUT_MS,
    });
    defer live_host.deinit();
    try std.testing.expect(live_host.hasServer());
    live_host.syncFrame(1600, 960, 1600, 960, 1.0, 12.5, 100);

    // Attach `McpServer` over the real Unix socket via `--attach` semantics.
    var srv = try mcp_server.McpServer.initWithOptions(allocator, proj.dir_path, .{
        .attach_mode = .attach,
        .socket_dir_override = sock_dir,
        .socket_timeout_ms = 15_000,
    });
    defer srv.deinit();
    try std.testing.expect(srv.isAttachedLive());

    // 1. `get_stage` reads directly from live Studio's authoritative session.
    {
        const resp = try runSocketClientRpc(allocator, &srv, live_host, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"get_stage\",\"arguments\":{}}}");
        defer allocator.free(resp);
        var p = try expectValidSingleLineRpc(allocator, resp);
        defer p.deinit();
        try std.testing.expectEqual(false, p.value.object.get("result").?.object.get("isError").?.bool);
        const txt = p.value.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
        try std.testing.expect(std.mem.find(u8, txt, "\"p4-live-sock\"") != null);
        try std.testing.expect(std.mem.find(u8, txt, "\"parameters\":[") != null);
    }

    // 2. `snapshot` returns live telemetry without touching disk or EGL.
    {
        const resp = try runSocketClientRpc(allocator, &srv, live_host, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"snapshot\",\"arguments\":{}}}");
        defer allocator.free(resp);
        var p = try expectValidSingleLineRpc(allocator, resp);
        defer p.deinit();
        try std.testing.expectEqual(false, p.value.object.get("result").?.object.get("isError").?.bool);
        const txt = p.value.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
        try std.testing.expect(std.mem.find(u8, txt, "\"framing\":{") != null);
    }

    // 3. `seek` pauses live playback and updates Studio's authoritative playhead.
    app.vp.playing = true;
    {
        const resp = try runSocketClientRpc(allocator, &srv, live_host, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"seek\",\"arguments\":{\"t_sec\":1.25}}}");
        defer allocator.free(resp);
        var p = try expectValidSingleLineRpc(allocator, resp);
        defer p.deinit();
        try std.testing.expectEqual(false, p.value.object.get("result").?.object.get("isError").?.bool);
        try std.testing.expect(!app.vp.playing);
        try std.testing.expectApproxEqAbs(@as(f64, 1.25), app.vp.playhead_sec, 1e-4);
    }

    // 4. `act` (`set_param`) mutates live StudioApp.session, tags `.agent` undo, sets `ui_dirty`, and shows Undo notice.
    const orig_subpixel = try allocator.dupe(u8, app.session.current.surface.subpixel_layout);
    defer allocator.free(orig_subpixel);
    app.ui_dirty = false;
    {
        const resp = try runSocketClientRpc(allocator, &srv, live_host, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"set_param\",\"param\":\"surface.subpixel_layout\",\"value\":\"oled_stripe\"}}}");
        defer allocator.free(resp);
        var p = try expectValidSingleLineRpc(allocator, resp);
        defer p.deinit();
        try std.testing.expectEqual(false, p.value.object.get("result").?.object.get("isError").?.bool);
        try std.testing.expectEqualStrings("oled_stripe", app.session.current.surface.subpixel_layout);
        try std.testing.expect(app.ui_dirty);
        try std.testing.expectEqual(@as(?kiln.host.types.InputSource, .agent), app.session.lastUndoSource());
        try std.testing.expect(std.mem.startsWith(u8, app.session.lastUndoLabel().?, "Agent:"));
        try std.testing.expect(app.notice != null and app.notice.?.undo);
    }

    // 5. `act` (`click_to_focus`) activates the Ghost Reticle gliding to the target UV.
    {
        const resp = try runSocketClientRpc(allocator, &srv, live_host, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"click_to_focus\",\"uv\":[0.42,0.58]}}}");
        defer allocator.free(resp);
        var p = try expectValidSingleLineRpc(allocator, resp);
        defer p.deinit();
        try std.testing.expectEqual(false, p.value.object.get("result").?.object.get("isError").?.bool);
        try std.testing.expect(app.vp.ghost_reticle_active);
        try std.testing.expect(app.vp.ghost_reticle_alpha > 0.5);
    }

    // 6. Multi-step `kiln_act` batch coalesces into ONE `.agent` undo entry, and single Ctrl+Z rolls back ALL steps!
    const undo_depth_before_batch = app.session.undo_stack.items.len;
    const focal_before_batch = app.session.current.lens.focal_length_mm;
    const bloom_before_batch = app.session.current.film.bloom_intensity;
    {
        const batch_req =
            "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"kiln_act\",\"arguments\":{" ++
            "\"steps\":[{\"action\":\"adjust\",\"target\":\"lens.focal_length\",\"delta\":12.0}," ++
            "{\"action\":\"adjust\",\"target\":\"film.bloom_intensity\",\"delta\":0.25}]}}}";
        const resp = try runSocketClientRpc(allocator, &srv, live_host, batch_req);
        defer allocator.free(resp);
        var p = try expectValidSingleLineRpc(allocator, resp);
        defer p.deinit();
        try std.testing.expectEqual(false, p.value.object.get("result").?.object.get("isError").?.bool);
        // Both parameters mutated, yet ONLY ONE undo entry was pushed!
        try std.testing.expect(@abs(app.session.current.lens.focal_length_mm - focal_before_batch) > 5.0);
        try std.testing.expect(@abs(app.session.current.film.bloom_intensity - bloom_before_batch) > 0.1);
        try std.testing.expectEqual(undo_depth_before_batch + 1, app.session.undo_stack.items.len);
        try std.testing.expectEqual(@as(?kiln.host.types.InputSource, .agent), app.session.lastUndoSource());
        // Single Ctrl+Z restores BOTH parameters atomically.
        app.callbacks().on_event.?(app, .{ .key_down = .{ .key = .z, .repeat = false, .mods = .{ .ctrl = true }, .source = .user } });
        try std.testing.expectApproxEqAbs(focal_before_batch, app.session.current.lens.focal_length_mm, 1e-4);
        try std.testing.expectApproxEqAbs(bloom_before_batch, app.session.current.film.bloom_intensity, 1e-4);
        // Live monotonic clock was never rewound by AgentSession.stepOne().
        try std.testing.expect(app.clock_sec >= 12.0);
    }

    // 7. Live windowed `kiln_resize` is safely refused.
    {
        const resp = try runSocketClientRpc(allocator, &srv, live_host, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"kiln_resize\",\"arguments\":{\"width\":640,\"height\":480}}}");
        defer allocator.free(resp);
        var p = try expectValidSingleLineRpc(allocator, resp);
        defer p.deinit();
        try std.testing.expectEqual(true, p.value.object.get("result").?.object.get("isError").?.bool);
    }

    // 8. User-drag protection refuses both Dolly `act` and `kiln_act` with `action_refused`.
    app.picture_drag = true;
    defer app.picture_drag = false;
    const focal_during_drag = app.session.current.lens.focal_length_mm;
    {
        const resp = try runSocketClientRpc(allocator, &srv, live_host, "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"set_param\",\"param\":\"lens.focal_length_mm\",\"value\":120}}}");
        defer allocator.free(resp);
        var p = try expectValidSingleLineRpc(allocator, resp);
        defer p.deinit();
        try std.testing.expectEqual(true, p.value.object.get("result").?.object.get("isError").?.bool);
        const txt = p.value.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
        try std.testing.expect(std.mem.find(u8, txt, "\"action_refused\"") != null);
        try std.testing.expect(std.mem.find(u8, txt, "\"user_dragging\"") != null);
        try std.testing.expectApproxEqAbs(focal_during_drag, app.session.current.lens.focal_length_mm, 1e-4);
    }
    {
        const resp = try runSocketClientRpc(allocator, &srv, live_host, "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"name\":\"kiln_act\",\"arguments\":{\"action\":\"adjust\",\"target\":\"lens.focal_length\",\"delta\":10.0}}}");
        defer allocator.free(resp);
        var p = try expectValidSingleLineRpc(allocator, resp);
        defer p.deinit();
        try std.testing.expectEqual(true, p.value.object.get("result").?.object.get("isError").?.bool);
        const txt = p.value.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
        try std.testing.expect(std.mem.find(u8, txt, "\"action_refused\"") != null);
        try std.testing.expectApproxEqAbs(focal_during_drag, app.session.current.lens.focal_length_mm, 1e-4);
    }
}

test "Phase 4: Policy Pill (Inspect vs Co-Direct), double-export block, and solo non-persistence" {
    const allocator = std.testing.allocator;
    var preset = stage_mod.makeScoredPreset("p4-policy", .macro_reveal);
    preset.meta.duration_sec = 2.0;
    var proj = try TestProject.init(&preset);
    defer proj.deinit();

    const sock_dir = try makeShortTestSockDir(allocator, "p4pol");
    defer {
        std.Io.Dir.cwd().deleteTree(std.testing.io, sock_dir) catch {};
        allocator.free(sock_dir);
    }

    const app = try studio_app.StudioApp.init(allocator, proj.dir_path);
    defer app.deinit();

    const measure = struct {
        fn call(s: []const u8, _: u16, sz: u16, _: u16, _: ?*anyopaque) kiln.layout.clay.c.Clay_Dimensions {
            return .{ .width = @as(f32, @floatFromInt(s.len * sz)) * 0.55, .height = @floatFromInt(sz) };
        }
    }.call;
    const layout_ctx = try kiln.layout.clay.LayoutContext.init(allocator, .{ .width = 1600, .height = 960, .max_elements = 4096 }, measure, null);
    defer layout_ctx.deinit();

    const live_host = try agent_bridge.LiveStudioHost.init(allocator, app, layout_ctx, .{
        .dir_override = sock_dir,
        .resilient = false,
        .write_timeout_ms = agent_bridge.INTERACTIVE_WRITE_TIMEOUT_MS,
    });
    defer live_host.deinit();

    var srv = try mcp_server.McpServer.initWithOptions(allocator, proj.dir_path, .{
        .attach_mode = .attach,
        .socket_dir_override = sock_dir,
        .socket_timeout_ms = 15_000,
    });
    defer srv.deinit();

    // Switch Policy Pill to `Inspect` (human toggle).
    app.perform(.agent_policy_toggle);
    try std.testing.expectEqual(studio_app.AgentPolicy.inspect, app.agent_policy);

    // 1. Reads (`get_stage`, `snapshot`, `kiln_snapshot`) SUCCEED in Inspect mode.
    {
        const r_stage = try runSocketClientRpc(allocator, &srv, live_host, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"get_stage\",\"arguments\":{}}}");
        defer allocator.free(r_stage);
        var p = try expectValidSingleLineRpc(allocator, r_stage);
        defer p.deinit();
        try std.testing.expectEqual(false, p.value.object.get("result").?.object.get("isError").?.bool);

        const r_snap = try runSocketClientRpc(allocator, &srv, live_host, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"snapshot\",\"arguments\":{}}}");
        defer allocator.free(r_snap);
        var ps = try expectValidSingleLineRpc(allocator, r_snap);
        defer ps.deinit();
        try std.testing.expectEqual(false, ps.value.object.get("result").?.object.get("isError").?.bool);

        const r_ksnap = try runSocketClientRpc(allocator, &srv, live_host, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"kiln_snapshot\",\"arguments\":{}}}");
        defer allocator.free(r_ksnap);
        var pk = try expectValidSingleLineRpc(allocator, r_ksnap);
        defer pk.deinit();
        try std.testing.expectEqual(false, pk.value.object.get("result").?.object.get("isError").?.bool);
        const ktxt = pk.value.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
        try std.testing.expect(std.mem.find(u8, ktxt, "\"id\":\"agent.policy\"") != null);
        try std.testing.expect(std.mem.find(u8, ktxt, "\"value\":\"inspect\"") != null);
    }

    // 2. All mutating actions (`act`, `kiln_act`, and self-escalating `agent.policy` click) are REFUSED in Inspect mode.
    const focal_orig = app.session.current.lens.focal_length_mm;
    {
        const r_dact = try runSocketClientRpc(allocator, &srv, live_host, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"set_param\",\"param\":\"lens.focal_length_mm\",\"value\":110}}}");
        defer allocator.free(r_dact);
        var p = try expectValidSingleLineRpc(allocator, r_dact);
        defer p.deinit();
        try std.testing.expectEqual(true, p.value.object.get("result").?.object.get("isError").?.bool);
        const txt = p.value.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
        try std.testing.expect(std.mem.find(u8, txt, "\"action_refused\"") != null);
        try std.testing.expectApproxEqAbs(focal_orig, app.session.current.lens.focal_length_mm, 1e-4);

        const r_escalate = try runSocketClientRpc(allocator, &srv, live_host, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"kiln_act\",\"arguments\":{\"action\":\"click\",\"target\":\"agent.policy\"}}}");
        defer allocator.free(r_escalate);
        var pe = try expectValidSingleLineRpc(allocator, r_escalate);
        defer pe.deinit();
        try std.testing.expectEqual(true, pe.value.object.get("result").?.object.get("isError").?.bool);
        try std.testing.expectEqual(studio_app.AgentPolicy.inspect, app.agent_policy);
    }

    // 3. Switch back to Co-Direct: mutations succeed, double export is refused, and `solo` never persists.
    app.perform(.agent_policy_toggle);
    try std.testing.expectEqual(studio_app.AgentPolicy.co_direct, app.agent_policy);
    {
        const r_ok = try runSocketClientRpc(allocator, &srv, live_host, "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"set_param\",\"param\":\"lens.focal_length_mm\",\"value\":95}}}");
        defer allocator.free(r_ok);
        var p = try expectValidSingleLineRpc(allocator, r_ok);
        defer p.deinit();
        try std.testing.expectEqual(false, p.value.object.get("result").?.object.get("isError").?.bool);
        try std.testing.expectApproxEqAbs(@as(f32, 95.0), app.session.current.lens.focal_length_mm, 1e-3);
    }

    // Simulate an active ExportJob -> both `kiln_act` export_start and `dolly_prepare_render` (`render`) are refused!
    app.export_job.phase.store(@backingInt(export_job.Phase.frames), .release);
    defer app.export_job.phase.store(@backingInt(export_job.Phase.idle), .release);
    {
        const r_exp = try runSocketClientRpc(allocator, &srv, live_host, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"kiln_act\",\"arguments\":{\"action\":\"export_start\"}}}");
        defer allocator.free(r_exp);
        var p = try expectValidSingleLineRpc(allocator, r_exp);
        defer p.deinit();
        try std.testing.expectEqual(true, p.value.object.get("result").?.object.get("isError").?.bool);
        const txt = p.value.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
        try std.testing.expect(std.mem.find(u8, txt, "\"action_refused\"") != null);

        const r_ren = try runSocketClientRpc(allocator, &srv, live_host, "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/call\",\"params\":{\"name\":\"render\",\"arguments\":{\"out_path\":\"/tmp/never.mp4\"}}}");
        defer allocator.free(r_ren);
        var pr = try expectValidSingleLineRpc(allocator, r_ren);
        defer pr.deinit();
        try std.testing.expectEqual(true, pr.value.object.get("result").?.object.get("isError").?.bool);
        const rtxt = pr.value.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
        try std.testing.expect(std.mem.find(u8, rtxt, "\"action_refused\"") != null);
    }

    // `solo` is rejected by `set_stem_param` and never appears on disk.
    {
        const r_solo = try runSocketClientRpc(allocator, &srv, live_host, "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"set_stem_param\",\"stem_id\":\"pull\",\"param\":\"solo\",\"value\":true}}}");
        defer allocator.free(r_solo);
        var ps = try expectValidSingleLineRpc(allocator, r_solo);
        defer ps.deinit();
        try std.testing.expectEqual(true, ps.value.object.get("result").?.object.get("isError").?.bool);
    }
    try app.session.flushSave();
    const raw_disk = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, app.session.stage_path, allocator, .limited(4 * 1024 * 1024));
    defer allocator.free(raw_disk);
    try std.testing.expect(std.mem.find(u8, raw_disk, "\"solo\"") == null);
}

test "Phase 4: headless fallback dolly mcp regression (--headless, --attach failure, and in-process kiln_* tools)" {
    const allocator = std.testing.allocator;
    var scored = stage_mod.makeScoredPreset("p4-headless", .macro_reveal);
    scored.meta.duration_sec = 1.0;
    var proj = try TestProject.init(&scored);
    defer proj.deinit();

    const empty_sock_dir = try makeShortTestSockDir(allocator, "p4empty");
    defer {
        std.Io.Dir.cwd().deleteTree(std.testing.io, empty_sock_dir) catch {};
        allocator.free(empty_sock_dir);
    }

    // Explicit `--attach` fails cleanly when no Studio is open.
    try std.testing.expectError(error.NoLiveStudioSocket, mcp_server.McpServer.initWithOptions(allocator, proj.dir_path, .{
        .attach_mode = .attach,
        .socket_dir_override = empty_sock_dir,
    }));

    // Explicit `--headless` works with zero socket and lazy GPU.
    var srv = try mcp_server.McpServer.initWithOptions(allocator, proj.dir_path, .{
        .attach_mode = .headless,
        .socket_dir_override = empty_sock_dir,
    });
    defer srv.deinit();
    try std.testing.expect(!srv.isAttachedLive());

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    // `kiln_snapshot` + `kiln_act` run in-process via pure-CPU CpuDriver with zero EGL!
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"kiln_snapshot\",\"arguments\":{}}}", &out.writer);
    {
        var p = try expectValidSingleLineRpc(allocator, out.written());
        defer p.deinit();
        try std.testing.expectEqual(false, p.value.object.get("result").?.object.get("isError").?.bool);
        const txt = p.value.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
        try std.testing.expect(std.mem.find(u8, txt, "\"id\":\"agent.policy\"") != null);
        try std.testing.expect(!srv.egl_ready);
    }

    out.clearRetainingCapacity();
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"kiln_act\",\"arguments\":{\"action\":\"set_mode\",\"value\":\"stage\"}}}", &out.writer);
    {
        var p = try expectValidSingleLineRpc(allocator, out.written());
        defer p.deinit();
        try std.testing.expectEqual(false, p.value.object.get("result").?.object.get("isError").?.bool);
        try std.testing.expectEqual(pipe_mod.RenderMode.stage, srv.mode);
    }

    // All 6 Dolly tools remain functional in headless mode.
    out.clearRetainingCapacity();
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"seek\",\"arguments\":{\"t_sec\":0.5}}}", &out.writer);
    {
        var p = try expectValidSingleLineRpc(allocator, out.written());
        defer p.deinit();
        try std.testing.expectApproxEqAbs(@as(f64, 0.5), srv.playhead_sec, 1e-6);
    }
    out.clearRetainingCapacity();
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"set_param\",\"param\":\"lens.focal_length_mm\",\"value\":75}}}", &out.writer);
    {
        var p = try expectValidSingleLineRpc(allocator, out.written());
        defer p.deinit();
        try std.testing.expectEqual(false, p.value.object.get("result").?.object.get("isError").?.bool);
        try std.testing.expectApproxEqAbs(@as(f32, 75.0), srv.session.current.lens.focal_length_mm, 1e-3);
        try std.testing.expect(!srv.egl_ready);
    }
}

test "Phase 4: rich describe() meta_json, Glass Witness stage.loupe semantic node + GPU render, and Ghost Reticle retention" {
    const allocator = std.testing.allocator;
    var egl_probe = try initEglOrSkip();
    egl_probe.deinit();

    var preset = stage_mod.makeScoredPreset("p4-witness", .macro_reveal);
    preset.meta.duration_sec = 2.0;
    var proj = try TestProject.init(&preset);
    defer proj.deinit();

    // Create sample PNG frames so DollyViewport renders a real HDR scene for Glass Witness sampling.
    const frames_dir = try proj.path(&.{"frames"});
    defer allocator.free(frames_dir);
    try safe_fs.ensureDirPath(frames_dir);
    const f1 = try proj.path(&.{ "frames", "01-studio.png" });
    defer allocator.free(f1);
    const f2 = try proj.path(&.{ "frames", "02-command-palette.png" });
    defer allocator.free(f2);
    try writeSolidTestPng(allocator, f1, 256, 144, .{ 44, 128, 212, 255 });
    try writeSolidTestPng(allocator, f2, 256, 144, .{ 212, 96, 64, 255 });

    const out_dir = try proj.path(&.{"out"});
    defer allocator.free(out_dir);
    try safe_fs.ensureDirPath(out_dir);

    const app = try studio_app.StudioApp.init(allocator, proj.dir_path);
    defer app.deinit();

    gl_mod.preferSyncSoftwareJit();
    var driver = try kiln.headless.driver.HeadlessDriver.init(allocator, .{
        .width = 1280,
        .height = 720,
        .dpr = 1.0,
        .output_dir = out_dir,
    }, @embedFile("studio_atlas"), app.callbacks());
    defer driver.deinit();
    defer app.passes.releaseGl(true);

    driver.stepOne();
    driver.stepOne();

    // 1. Verify `stage.camera_focus` publishes structured `meta_json` with all optical telemetry fields.
    const cam_node = driver.semantics().find("stage.camera_focus").?;
    try std.testing.expect(cam_node.meta_json != null);
    {
        var parsed_meta = try std.json.parseFromSlice(std.json.Value, allocator, cam_node.meta_json.?, .{});
        defer parsed_meta.deinit();
        const m = parsed_meta.value.object;
        try std.testing.expectEqualStrings("film", m.get("mode").?.string);
        try std.testing.expect(m.get("focus_distance_m") != null);
        try std.testing.expect(m.get("aperture_fstop") != null);
        try std.testing.expect(m.get("focal_length_mm") != null);
        try std.testing.expect((try jsonFloat(m.get("screen_coverage").?)) > 0.1);
        try std.testing.expect(m.get("center_coc_px") != null);
        try std.testing.expect(m.get("subpixel_vis") != null);
        try std.testing.expect(m.get("playhead_sec") != null);
    }

    // 2. Toggle Glass Witness via `L` key -> renders circular CustomPass loupe + emits `stage.loupe` meta_json.
    var resp: std.Io.Writer.Allocating = .init(allocator);
    defer resp.deinit();
    try driver.handleCommandJson("{\"op\":\"act\",\"action\":\"key\",\"key\":\"l\"}", &resp.writer);
    try std.testing.expect(app.vp.loupe_enabled);

    app.vp.loupe_uv = .{ 0.48, 0.52 };
    driver.stepOne();
    resp.clearRetainingCapacity();
    try driver.handleCommandJson("{\"op\":\"snapshot\",\"png\":\"loupe-check.png\"}", &resp.writer);
    try std.testing.expect(std.mem.find(u8, resp.written(), "\"ok\":true") != null);

    const loupe_node = driver.semantics().find("stage.loupe").?;
    try std.testing.expectEqual(kiln.layout.semantics.Role.viewport_object, loupe_node.role);
    try std.testing.expect(loupe_node.meta_json != null);
    {
        var parsed_l = try std.json.parseFromSlice(std.json.Value, allocator, loupe_node.meta_json.?, .{});
        defer parsed_l.deinit();
        const lm = parsed_l.value.object;
        try std.testing.expectEqual(@as(usize, 2), lm.get("uv").?.array.items.len);
        try std.testing.expectEqual(@as(usize, 2), lm.get("virtual_px").?.array.items.len);
        try std.testing.expect(lm.get("subpixel_vis") != null);
        try std.testing.expect(lm.get("coc_px") != null);
        try std.testing.expect((try jsonFloat(lm.get("depth_m").?)) > 0.05);
    }

    const loupe_png = try std.Io.Dir.path.join(allocator, &.{ out_dir, "loupe-check.png" });
    defer allocator.free(loupe_png);
    const lstat = try std.Io.Dir.cwd().statFile(std.testing.io, loupe_png, .{});
    try std.testing.expect(lstat.size > 4096);

    // 3. Ghost Reticle switches `reticle_pass.retention` to `.dynamic` while animating and reverts to `.retained` when settled.
    try std.testing.expectEqual(kiln.gfx.pass.Retention.retained, app.passes.reticle_pass.retention);
    app.vp.triggerGhostReticle(.{ 0.35, 0.40 });
    driver.stepOne();
    try std.testing.expect(app.vp.ghost_reticle_active);
    try std.testing.expectEqual(kiln.gfx.pass.Retention.dynamic, app.passes.reticle_pass.retention);
    _ = driver.settle(240);
    driver.stepOne();
    try std.testing.expect(!app.vp.ghost_reticle_active);
    try std.testing.expectEqual(kiln.gfx.pass.Retention.retained, app.passes.reticle_pass.retention);
}

test "Phase 4: real GL LiveStudioHost offscreen FBO capture, contentKey invalidation, stale-tree refresh, and dynamic auto-attach" {
    const allocator = std.testing.allocator;
    var egl_probe = try initEglOrSkip();
    egl_probe.deinit();

    var preset = stage_mod.makeScoredPreset("p4-live-gl", .macro_reveal);
    preset.meta.duration_sec = 2.0;
    var proj = try TestProject.init(&preset);
    defer proj.deinit();

    const frames_dir = try proj.path(&.{"frames"});
    defer allocator.free(frames_dir);
    try safe_fs.ensureDirPath(frames_dir);
    const f1 = try proj.path(&.{ "frames", "01-studio.png" });
    defer allocator.free(f1);
    const f2 = try proj.path(&.{ "frames", "02-command-palette.png" });
    defer allocator.free(f2);
    try writeSolidTestPng(allocator, f1, 256, 144, .{ 52, 136, 224, 255 });
    try writeSolidTestPng(allocator, f2, 256, 144, .{ 220, 108, 72, 255 });

    const sock_dir = try makeShortTestSockDir(allocator, "p4gl");
    defer {
        std.Io.Dir.cwd().deleteTree(std.testing.io, sock_dir) catch {};
        allocator.free(sock_dir);
    }

    // 1. Start `McpServer` in `.auto` mode BEFORE Studio opens -> starts headless.
    var auto_srv = try mcp_server.McpServer.initWithOptions(allocator, proj.dir_path, .{
        .attach_mode = .auto,
        .socket_dir_override = sock_dir,
        .socket_timeout_ms = 15_000,
    });
    defer auto_srv.deinit();
    try std.testing.expect(!auto_srv.isAttachedLive());

    // 2. Start a real GL-backed `LiveStudioHost` (exercises offscreen capture FBO, probe, and still render!).
    // Create `app` before `renderer` so `renderer.deinit()` runs viewport teardown while `app.vp` is still alive.
    const app = try studio_app.StudioApp.init(allocator, proj.dir_path);
    defer app.deinit();

    gl_mod.preferSyncSoftwareJit();
    var egl = try kiln.headless.egl.EglHeadless.init(.{ .width = 1280, .height = 720, .format = .rgba8 });
    defer egl.deinit();
    defer app.passes.releaseGl(true);
    const renderer = try kiln.gfx.renderer.Renderer.init(allocator, .{
        .fb_width = 1280,
        .fb_height = 720,
        .logical_width = 1280.0,
        .logical_height = 720.0,
    }, @embedFile("studio_atlas"));
    defer renderer.deinit();
    renderer.setMainFbo(egl.fbo);

    const layout_ctx = try kiln.layout.clay.LayoutContext.init(
        allocator,
        .{ .width = 1280.0, .height = 720.0, .max_elements = 4096 },
        kiln.text.atlas.TextAtlas.measureCallback,
        renderer.text_atlas,
    );
    defer layout_ctx.deinit();

    {
        const live_host = try agent_bridge.LiveStudioHost.init(allocator, app, layout_ctx, .{
            .dir_override = sock_dir,
            .resilient = false,
            .write_timeout_ms = agent_bridge.INTERACTIVE_WRITE_TIMEOUT_MS,
            .renderer = renderer,
            .fb_w = 1280,
            .fb_h = 720,
            .logical_w = 1280.0,
            .logical_h = 720.0,
            .dpr = 1.0,
        });
        defer live_host.deinit();
        defer live_host.releaseGl(true);
        live_host.syncFrame(1280, 720, 1280.0, 720.0, 1.0, 4.2, 10);

        // First call on `auto_srv` dynamically discovers and attaches to live Studio!
        // `kiln_snapshot` with `png` renders into the offscreen capture FBO (not backbuffer 0).
        {
            const resp = try runSocketClientRpc(allocator, &auto_srv, live_host, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"kiln_snapshot\",\"arguments\":{\"png\":\"live-ui.png\"}}}");
            defer allocator.free(resp);
            var p = try expectValidSingleLineRpc(allocator, resp);
            defer p.deinit();
            try std.testing.expect(auto_srv.isAttachedLive());
            if (p.value.object.get("result").?.object.get("isError").?.bool) {
                std.log.err("live kiln_snapshot failed: {s}", .{resp});
            }
            try std.testing.expectEqual(false, p.value.object.get("result").?.object.get("isError").?.bool);
            try std.testing.expect(live_host.cap_fbo != 0);
            const png_abs = try proj.path(&.{ "out", "live-ui.png" });
            defer allocator.free(png_abs);
            const st = try std.Io.Dir.cwd().statFile(std.testing.io, png_abs, .{});
            try std.testing.expect(st.size > 4096);
        }

        // Stale-tree fix: human selects a keyframe -> next `kiln_snapshot` immediately reflects `key.time`.
        app.perform(.{ .select_key = 0 });
        {
            const resp = try runSocketClientRpc(allocator, &auto_srv, live_host, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"kiln_snapshot\",\"arguments\":{}}}");
            defer allocator.free(resp);
            var p = try expectValidSingleLineRpc(allocator, resp);
            defer p.deinit();
            const txt = p.value.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
            try std.testing.expect(std.mem.find(u8, txt, "\"id\":\"key.time\"") != null);
        }

        // Live `dolly_snapshot` with `png_path` renders offscreen still AND bumps `contentKey()`!
        const key_before = app.vp.contentKey();
        const still_abs = try proj.path(&.{ "out", "live-still.png" });
        defer allocator.free(still_abs);
        {
            const req = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{{\"name\":\"snapshot\",\"arguments\":{{\"png_path\":{f},\"mode\":\"passes\",\"width\":640,\"height\":360,\"dof_taps\":16}}}}}}", .{std.json.fmt(still_abs, .{})});
            defer allocator.free(req);
            const resp = try runSocketClientRpc(allocator, &auto_srv, live_host, req);
            defer allocator.free(resp);
            var p = try expectValidSingleLineRpc(allocator, resp);
            defer p.deinit();
            if (p.value.object.get("result").?.object.get("isError").?.bool) {
                std.log.err("live kiln_snapshot failed: {s}", .{resp});
            }
            try std.testing.expectEqual(false, p.value.object.get("result").?.object.get("isError").?.bool);
            try std.testing.expect(app.vp.contentKey() != key_before);
            const st = try std.Io.Dir.cwd().statFile(std.testing.io, still_abs, .{});
            try std.testing.expect(st.size > 2048);
        }

        // Heavy 4K live `snapshot` and `kiln_export_frame` `time_ms` and huge `kiln_seek` are cleanly refused.
        {
            const req_4k = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{{\"name\":\"snapshot\",\"arguments\":{{\"png_path\":{f},\"width\":3840,\"height\":2160,\"dof_taps\":256}}}}}}", .{std.json.fmt(still_abs, .{})});
            defer allocator.free(req_4k);
            const r4k = try runSocketClientRpc(allocator, &auto_srv, live_host, req_4k);
            defer allocator.free(r4k);
            var p4 = try expectValidSingleLineRpc(allocator, r4k);
            defer p4.deinit();
            try std.testing.expectEqual(true, p4.value.object.get("result").?.object.get("isError").?.bool);

            const r_ef = try runSocketClientRpc(allocator, &auto_srv, live_host, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"kiln_export_frame\",\"arguments\":{\"png\":\"bad.png\",\"time_ms\":500}}}");
            defer allocator.free(r_ef);
            var pef = try expectValidSingleLineRpc(allocator, r_ef);
            defer pef.deinit();
            try std.testing.expectEqual(true, pef.value.object.get("result").?.object.get("isError").?.bool);

            const r_sk = try runSocketClientRpc(allocator, &auto_srv, live_host, "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"kiln_seek\",\"arguments\":{\"frames\":120}}}");
            defer allocator.free(r_sk);
            var psk = try expectValidSingleLineRpc(allocator, r_sk);
            defer psk.deinit();
            try std.testing.expectEqual(true, psk.value.object.get("result").?.object.get("isError").?.bool);
        }

        // `Inspect` mode blocks `seek` and `kiln_seek` too!
        app.agent_policy = .inspect;
        {
            const r_is = try runSocketClientRpc(allocator, &auto_srv, live_host, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"seek\",\"arguments\":{\"t_sec\":1.0}}}");
            defer allocator.free(r_is);
            var pis = try expectValidSingleLineRpc(allocator, r_is);
            defer pis.deinit();
            try std.testing.expectEqual(true, pis.value.object.get("result").?.object.get("isError").?.bool);

            const r_iks = try runSocketClientRpc(allocator, &auto_srv, live_host, "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/call\",\"params\":{\"name\":\"kiln_seek\",\"arguments\":{\"time_ms\":1000}}}");
            defer allocator.free(r_iks);
            var piks = try expectValidSingleLineRpc(allocator, r_iks);
            defer piks.deinit();
            try std.testing.expectEqual(true, piks.value.object.get("result").?.object.get("isError").?.bool);
        }
        app.agent_policy = .co_direct;

        // `--headless` server refuses mutations while live Studio is running (no Inspect/drag bypass!).
        var headless_srv = try mcp_server.McpServer.initWithOptions(allocator, proj.dir_path, .{
            .attach_mode = .headless,
            .socket_dir_override = sock_dir,
        });
        defer headless_srv.deinit();
        var hout: std.Io.Writer.Allocating = .init(allocator);
        defer hout.deinit();
        try headless_srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"set_param\",\"param\":\"lens.focal_length_mm\",\"value\":120}}}", &hout.writer);
        var ph = try expectValidSingleLineRpc(allocator, hout.written());
        defer ph.deinit();
        try std.testing.expectEqual(true, ph.value.object.get("result").?.object.get("isError").?.bool);
        const htxt = ph.value.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
        try std.testing.expect(std.mem.find(u8, htxt, "\"live_studio_running\"") != null);
    }

    // 3. After live Studio exits, `auto_srv` detects the dead socket and cleanly falls back to headless!
    var fb_out: std.Io.Writer.Allocating = .init(allocator);
    defer fb_out.deinit();
    try auto_srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\",\"params\":{\"name\":\"get_stage\",\"arguments\":{}}}", &fb_out.writer);
    var pfb = try expectValidSingleLineRpc(allocator, fb_out.written());
    defer pfb.deinit();
    try std.testing.expect(!auto_srv.isAttachedLive());
    try std.testing.expectEqual(false, pfb.value.object.get("result").?.object.get("isError").?.bool);
}

test "Audit fixes: headless kiln_act first click, live export lock, live seek spring stepping, and atomic png-seq preflight" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var preset = stage_mod.makeScoredPreset("audit-regressions", .macro_reveal);
    preset.meta.duration_sec = 0.25;
    preset.meta.fps = 24;
    var proj = try TestProject.init(&preset);
    defer proj.deinit();

    // 1. First-call headless `kiln_act` click must hit a live `CpuDriver` semantic tree (no dangling stack `sem_ptr`).
    {
        var srv = try mcp_server.McpServer.initWithOptions(allocator, proj.dir_path, .{ .attach_mode = .headless });
        defer srv.deinit();

        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try srv.handleJsonLine(
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"kiln_act\",\"arguments\":{\"action\":\"click\",\"target\":\"mode.stage\"}}}",
            &out.writer,
        );
        var p = try expectValidSingleLineRpc(allocator, out.written());
        defer p.deinit();
        const txt = p.value.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
        try std.testing.expect(std.mem.find(u8, txt, "\"ok\":true") != null);
        try std.testing.expectEqual(pipe_mod.RenderMode.stage, srv.cpu_app.?.vp.mode);
    }

    // 2. Live export lock (`dolly_prepare_render` / `dolly_finish_render`) & live `kiln_seek` spring stepping.
    {
        const app = try studio_app.StudioApp.init(allocator, proj.dir_path);
        defer app.deinit();
        const MeasureStub = struct {
            fn measure(str: []const u8, _: u16, size: u16, _: u16, _: ?*anyopaque) kiln.layout.clay.c.Clay_Dimensions {
                return .{ .width = @as(f32, @floatFromInt(str.len)) * @as(f32, @floatFromInt(size)) * 0.55, .height = @floatFromInt(size) };
            }
        };
        const layout = try kiln.layout.clay.LayoutContext.init(allocator, .{
            .width = 1600,
            .height = 960,
            .max_elements = 4096,
        }, MeasureStub.measure, null);
        defer layout.deinit();
        const host = try agent_bridge.LiveStudioHost.init(allocator, app, layout, .{
            .resilient = true,
            .dir_override = null,
            .renderer = null,
        });
        defer host.deinit();

        // Reserve live export lock -> second prepare and policyAllowCb must refuse until `dolly_finish_render`.
        var r1: std.Io.Writer.Allocating = .init(allocator);
        defer r1.deinit();
        try host.handleCommandJson("{\"op\":\"dolly_prepare_render\",\"reserve\":true}", &r1.writer);
        try std.testing.expect(std.mem.find(u8, r1.written(), "\"ok\":true") != null);
        try std.testing.expect(std.mem.find(u8, r1.written(), "\"stage_path\":") != null);
        try std.testing.expect(app.isAnyExportRunning());
        try std.testing.expect(!studio_app.StudioApp.policyAllowCb(app, .{
            .target_id = "export.render",
            .role = .button,
            .label = "Export",
            .action = "click",
        }));

        var r2: std.Io.Writer.Allocating = .init(allocator);
        defer r2.deinit();
        try host.handleCommandJson("{\"op\":\"dolly_prepare_render\",\"reserve\":true}", &r2.writer);
        try std.testing.expect(std.mem.find(u8, r2.written(), "\"export_in_progress\"") != null);

        var r3: std.Io.Writer.Allocating = .init(allocator);
        defer r3.deinit();
        try host.handleCommandJson("{\"op\":\"dolly_finish_render\"}", &r3.writer);
        try std.testing.expect(std.mem.find(u8, r3.written(), "\"ok\":true") != null);
        try std.testing.expect(!app.isAnyExportRunning());

        // Live `kiln_seek` steps Ghost Reticle spring without moving `playhead_sec`.
        app.vp.seekTo(0.10);
        app.vp.triggerGhostReticle(.{ 0.3, 0.4 });
        const alpha_before = app.vp.ghost_reticle_alpha;
        var rs: std.Io.Writer.Allocating = .init(allocator);
        defer rs.deinit();
        try host.handleCommandJson("{\"op\":\"seek\",\"frames\":10}", &rs.writer);
        try std.testing.expect(std.mem.find(u8, rs.written(), "\"ok\":true") != null);
        try std.testing.expect(app.vp.ghost_reticle_alpha < alpha_before);
        try std.testing.expectApproxEqAbs(@as(f64, 0.10), app.vp.playhead_sec, 1e-6);
    }

    // 3. PNG-sequence pre-flight collision must NOT damage an existing `frame_000000.png` delivery.
    {
        const frames_dir = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "frames" });
        defer allocator.free(frames_dir);
        try safe_fs.ensureDirPath(frames_dir);
        for (preset.states) |st| {
            const fp = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, st.source });
            defer allocator.free(fp);
            try writeSolidTestPng(allocator, fp, 160, 90, .{ 40, 80, 120, 255 });
        }
        const seq_dir = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "out", "atomic-seq" });
        defer allocator.free(seq_dir);
        try safe_fs.ensureDirPath(seq_dir);
        const f0 = try std.Io.Dir.path.join(allocator, &.{ seq_dir, "frame_000000.png" });
        defer allocator.free(f0);
        const sentinel = "KEEP-EXISTING-DELIVERY";
        try stage_mod.writeBytesAtomic(f0, sentinel);
        const f1_dir = try std.Io.Dir.path.join(allocator, &.{ seq_dir, "frame_000001.png" });
        defer allocator.free(f1_dir);
        try safe_fs.ensureDirPath(f1_dir);

        const res = render_4k.run(allocator, .{
            .project_dir = proj.dir_path,
            .out_path = seq_dir,
            .width = 160,
            .height = 90,
            .dof_taps = 4,
            .codec = .png_seq,
        });
        try std.testing.expectError(error.IsDir, res);
        const after = try std.Io.Dir.cwd().readFileAlloc(io, f0, allocator, .limited(1024));
        defer allocator.free(after);
        try std.testing.expectEqualStrings(sentinel, after);
    }
}

test "Kiln post-rc.1 upstream APIs: sRGB PNG chunk, live clock sync, batch undo hook, and native MCP errors/instructions" {
    const allocator = std.testing.allocator;
    const io = safe_fs.defaultIo();
    const preset = stage_mod.makePreset("kiln-upstream-apis", .macro_reveal);
    var proj = try TestProject.init(&preset);
    defer proj.deinit();

    // 1. Kiln #46: `png_io.savePng` (via `kiln.headless.png.encodePng`) emits an `sRGB` chunk natively.
    {
        const out_dir = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "out" });
        defer allocator.free(out_dir);
        try safe_fs.ensureDirPath(out_dir);
        const out_png = try std.Io.Dir.path.join(allocator, &.{ out_dir, "srgb-check.png" });
        defer allocator.free(out_png);
        const px = [_]u8{
            200, 100, 50, 255, 200, 100, 50, 255,
            200, 100, 50, 255, 200, 100, 50, 255,
        };
        try png_io.savePng(allocator, out_png, 2, 2, &px, false);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, out_png, allocator, .limited(64 * 1024));
        defer allocator.free(bytes);
        try std.testing.expect(std.mem.find(u8, bytes, "sRGB") != null);
    }

    // 2. Kiln #54 + #55: `McpHost` delegates directly to `kiln-agent` (no string-patching shims)
    //    and produces valid JSON-RPC errors + `initialize.result.instructions`.
    {
        var srv = try mcp_server.McpServer.initWithOptions(allocator, proj.dir_path, .{ .attach_mode = .headless });
        defer srv.deinit();

        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}", &out.writer);
        var init_p = try std.json.parseFromSlice(std.json.Value, allocator, out.written(), .{});
        defer init_p.deinit();
        try std.testing.expect(init_p.value.object.get("result").?.object.get("instructions") != null);

        out.clearRetainingCapacity();
        try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"no_such_method\"}", &out.writer);
        var err_p = try std.json.parseFromSlice(std.json.Value, allocator, out.written(), .{});
        defer err_p.deinit();
        try std.testing.expectEqual(@as(i64, -32601), err_p.value.object.get("error").?.object.get("code").?.integer);
    }

    // 3. Kiln #56: LiveStudioHost `syncFrame` monotonically advances `AgentSession.timeSecs()`
    //    (never rewinding live `app.clock_sec` to 0), and `on_batch_begin`/`on_batch_end` collapse
    //    a multi-step `act.steps[]` batch into a single undo entry.
    {
        const app = try studio_app.StudioApp.init(allocator, proj.dir_path);
        defer app.deinit();
        const MeasureStub = struct {
            fn measure(str: []const u8, _: u16, size: u16, _: u16, _: ?*anyopaque) kiln.layout.clay.c.Clay_Dimensions {
                return .{ .width = @as(f32, @floatFromInt(str.len)) * @as(f32, @floatFromInt(size)) * 0.55, .height = @floatFromInt(size) };
            }
        };
        const layout_ctx = try kiln.layout.clay.LayoutContext.init(
            allocator,
            .{ .width = 1600, .height = 960, .max_elements = 4096 },
            MeasureStub.measure,
            null,
        );
        defer layout_ctx.deinit();

        const sock_dir = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "out", "sock-up" });
        defer allocator.free(sock_dir);
        const host = try agent_bridge.LiveStudioHost.init(allocator, app, layout_ctx, .{
            .dir_override = sock_dir,
            .resilient = false,
            .renderer = null,
        });
        defer host.deinit();

        host.syncFrame(1600, 960, 1600, 960, 1.0, 42.5, 100);
        try std.testing.expect(host.sessionTimeSecs() >= 42.5);

        const undo_before = app.session.undo_stack.items.len;
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try host.handleCommandJson(
            "{\"op\":\"act\",\"steps\":[{\"action\":\"adjust\",\"target\":\"lens.aperture\",\"value\":\"2.8\"},{\"action\":\"adjust\",\"target\":\"film.exposure_ev\",\"value\":\"0.35\"}]}",
            &out.writer,
        );
        try std.testing.expect(std.mem.find(u8, out.written(), "\"ok\":true") != null);
        try std.testing.expect(app.clock_sec >= 42.5);
        try std.testing.expect(host.sessionTimeSecs() >= 42.5);
        try std.testing.expectEqual(undo_before + 1, app.session.undo_stack.items.len);
    }
}

test "Studio narrow tile layout (621x999) keeps viewport aligned with overlays and inspector inside window" {
    const allocator = std.testing.allocator;
    const preset = stage_mod.makePreset("narrow-tile", .macro_reveal);
    var proj = try TestProject.init(&preset);
    defer proj.deinit();

    const app = try studio_app.StudioApp.init(allocator, proj.dir_path);
    defer app.deinit();
    app.deterministic_headless = true;

    var drv = try kiln.headless.cpu_driver.CpuDriver.init(allocator, .{
        .width = 621,
        .height = 999,
        .dpr = 1.0,
        .max_elements = 4096,
    }, @embedFile("studio_atlas"), app.callbacks());
    defer drv.deinit();
    drv.stepOne();

    const vp = drv.session.semantics.find("stage.viewport") orelse return error.MissingViewport;
    try std.testing.expectApproxEqAbs(app.metrics.pic_x, vp.bounds.x, 1.0);
    try std.testing.expectApproxEqAbs(app.metrics.pic_w, vp.bounds.w, 1.0);

    const ap = drv.session.semantics.find("lens.aperture") orelse return error.MissingInspector;
    try std.testing.expect(ap.bounds.x + ap.bounds.w <= 621.0 + 0.5);
}

test "v0.2.0 MCP hardening: atomic kiln_act batch rollback, overridden_by_keyframes warning, and studio_unresponsive" {
    const allocator = std.testing.allocator;
    const preset = stage_mod.makePreset("mcp-v02-hardening", .macro_reveal);
    var proj = try TestProject.init(&preset);
    defer proj.deinit();

    // 1. `act set_param` warns with `overridden_by_keyframes` when keyframes override the param,
    //    and stops warning once `apply_to_keyframes: true` clears the overrides.
    {
        var srv = try mcp_server.McpServer.initWithOptions(allocator, proj.dir_path, .{ .attach_mode = .headless });
        defer srv.deinit();

        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try srv.handleJsonLine(
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"set_param\",\"param\":\"lens.aperture_fstop\",\"value\":4.0}}}",
            &out.writer,
        );
        try std.testing.expect(std.mem.find(u8, out.written(), "overridden_by_keyframes") != null);
        try std.testing.expect(std.mem.find(u8, out.written(), "overridden_by_keyframe") != null);

        out.clearRetainingCapacity();
        try srv.handleJsonLine(
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"set_param\",\"param\":\"lens.aperture_fstop\",\"value\":4.0,\"apply_to_keyframes\":true}}}",
            &out.writer,
        );
        try std.testing.expect(std.mem.find(u8, out.written(), "overridden_by_keyframes") == null);
        try std.testing.expectApproxEqAbs(@as(f32, 4.0), srv.session.current.lens.aperture_fstop, 0.01);
    }

    // 2. Atomic `kiln_act` batch rollback on partial failure (live Studio host):
    //    step 1 mutates `lens.aperture`, step 2 fails on an invalid target -> step 1 is rolled back
    //    and undo history stays completely clean.
    {
        const app = try studio_app.StudioApp.init(allocator, proj.dir_path);
        defer app.deinit();
        const MeasureStub = struct {
            fn measure(str: []const u8, _: u16, size: u16, _: u16, _: ?*anyopaque) kiln.layout.clay.c.Clay_Dimensions {
                return .{ .width = @as(f32, @floatFromInt(str.len)) * @as(f32, @floatFromInt(size)) * 0.55, .height = @floatFromInt(size) };
            }
        };
        const layout_ctx = try kiln.layout.clay.LayoutContext.init(
            allocator,
            .{ .width = 1440, .height = 810, .max_elements = 4096 },
            MeasureStub.measure,
            null,
        );
        defer layout_ctx.deinit();

        const sock_dir = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "out", "sock-v02" });
        defer allocator.free(sock_dir);
        const host = try agent_bridge.LiveStudioHost.init(allocator, app, layout_ctx, .{
            .dir_override = sock_dir,
            .resilient = false,
            .renderer = null,
            .fb_w = 1440,
            .fb_h = 810,
            .logical_w = 1440,
            .logical_h = 810,
        });
        defer host.deinit();

        const ap_before = app.session.current.lens.aperture_fstop;
        try std.testing.expect(@abs(ap_before - 5.6) > 0.1);
        const undo_before = app.session.undo_stack.items.len;
        const redo_before = app.session.redo_stack.items.len;

        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try host.handleCommandJson(
            "{\"op\":\"act\",\"steps\":[{\"action\":\"adjust\",\"target\":\"lens.aperture\",\"value\":\"5.6\"},{\"action\":\"adjust\",\"target\":\"does.not.exist\",\"value\":\"1.0\"}]}",
            &out.writer,
        );
        try std.testing.expect(agent_bridge.responseIsError(allocator, out.written()));
        try std.testing.expectApproxEqAbs(ap_before, app.session.current.lens.aperture_fstop, 0.001);
        try std.testing.expectEqual(undo_before, app.session.undo_stack.items.len);
        try std.testing.expectEqual(redo_before, app.session.redo_stack.items.len);

        // 3. Stalled live Studio (listening socket exists, pollOnce not running — e.g. macOS locked display)
        //    returns `studio_unresponsive` with actionable hint for both Dolly tools and `kiln_*` tools.
        var srv = try mcp_server.McpServer.initWithOptions(allocator, proj.dir_path, .{
            .attach_mode = .attach,
            .socket_dir_override = sock_dir,
            .socket_timeout_ms = 60,
        });
        defer srv.deinit();

        out.clearRetainingCapacity();
        try srv.handleJsonLine(
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"get_stage\",\"arguments\":{}}}",
            &out.writer,
        );
        try std.testing.expect(std.mem.find(u8, out.written(), "studio_unresponsive") != null);
        try std.testing.expect(std.mem.find(u8, out.written(), "--headless") != null);

        out.clearRetainingCapacity();
        try srv.handleJsonLine(
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"kiln_snapshot\",\"arguments\":{}}}",
            &out.writer,
        );
        try std.testing.expect(std.mem.find(u8, out.written(), "studio_unresponsive") != null);
        try std.testing.expect(std.mem.find(u8, out.written(), "--headless") != null);
    }
}

test "v0.3.0: virtual_px click_to_focus, agent-aimable set_loupe, and inspector auto-scroll-into-view" {
    const allocator = std.testing.allocator;
    const preset = stage_mod.makePreset("v03-optics-scroll", .macro_reveal);
    var proj = try TestProject.init(&preset);
    defer proj.deinit();

    // 1. Exact round-trip parity between `projectPlaneUvToViewport` and `raycastUiPlane`
    //    under oblique camera pose and non-zero roll.
    {
        const eye = [3]f32{ -0.34, -0.10, 0.34 };
        const target = [3]f32{ -0.08, 0.03, 0.0 };
        const roll: f32 = -2.2;
        const fl: f32 = 85.0;
        const aspect: f32 = 16.0 / 9.0;
        const plane_w: f32 = 1.6;
        const plane_h: f32 = 0.9;
        const plane_uv = [2]f32{ 0.45, 0.48 };

        const proj_res = cam_mod.projectPlaneUvToViewport(eye, target, roll, fl, aspect, plane_uv, plane_w, plane_h) orelse return error.ExpectedProjection;
        try std.testing.expect(proj_res.in_viewport);
        const ray = cam_mod.raycastUiPlane(eye, target, roll, fl, aspect, proj_res.viewport_uv, plane_w, plane_h) orelse return error.ExpectedRaycast;
        try std.testing.expectApproxEqAbs(proj_res.distance_m, ray.distance_m, 1e-4);
        try std.testing.expectApproxEqAbs(plane_uv[0], ray.plane_uv[0], 1e-4);
        try std.testing.expectApproxEqAbs(plane_uv[1], ray.plane_uv[1], 1e-4);
    }

    // 2. Headless MCP: `click_to_focus` via `virtual_px` (camera-framing independent) + `set_loupe`
    //    with `uv` / `virtual_px` / `enabled: false`, verified in both `snapshot` and `kiln_snapshot`.
    {
        var srv = try mcp_server.McpServer.initWithOptions(allocator, proj.dir_path, .{ .attach_mode = .headless });
        defer srv.deinit();

        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();

        // Seek to hero pullback (t=4.0) where the whole UI plane is centered in frame.
        try srv.handleJsonLine(
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"seek\",\"arguments\":{\"t_sec\":4.0}}}",
            &out.writer,
        );
        try std.testing.expect(std.mem.find(u8, out.written(), "\\\"ok\\\":true") != null);

        // Focus on center UI pixel [640, 360] (virtual_resolution is 1280x720) using `virtual_px`.
        out.clearRetainingCapacity();
        try srv.handleJsonLine(
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"click_to_focus\",\"virtual_px\":[640,360]}}}",
            &out.writer,
        );
        try std.testing.expect(std.mem.find(u8, out.written(), "\\\"ok\\\":true") != null);
        const dist_vpx = srv.session.current.lens.focus_distance_m;
        const fp_uv = srv.session.current.lens.focus_point_uv orelse return error.ExpectedFocusPointUv;
        try std.testing.expectApproxEqAbs(@as(f32, 0.5), fp_uv[0], 1e-3);
        try std.testing.expectApproxEqAbs(@as(f32, 0.5), fp_uv[1], 1e-3);
        try std.testing.expect(dist_vpx > 3.5 and dist_vpx < 4.2);

        // Ambiguous target (`uv` + `virtual_px`) and out-of-bounds `virtual_px` fail cleanly.
        out.clearRetainingCapacity();
        try srv.handleJsonLine(
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"click_to_focus\",\"uv\":[0.5,0.5],\"virtual_px\":[640,360]}}}",
            &out.writer,
        );
        try std.testing.expect(std.mem.find(u8, out.written(), "AmbiguousFocusTarget") != null);

        out.clearRetainingCapacity();
        try srv.handleJsonLine(
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"click_to_focus\",\"virtual_px\":[5000,360]}}}",
            &out.writer,
        );
        try std.testing.expect(std.mem.find(u8, out.written(), "VirtualPxOutOfBounds") != null);

        // Aim Glass Witness loupe via `virtual_px` and verify telemetry in `act`, `snapshot`, and `kiln_snapshot`.
        out.clearRetainingCapacity();
        try srv.handleJsonLine(
            "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"set_loupe\",\"virtual_px\":[480,270]}}}",
            &out.writer,
        );
        try std.testing.expect(std.mem.find(u8, out.written(), "\\\"loupe\\\":{") != null);
        try std.testing.expect(std.mem.find(u8, out.written(), "\\\"subpixel_vis\\\":") != null);
        try std.testing.expect(std.mem.find(u8, out.written(), "\\\"coc_px\\\":") != null);
        try std.testing.expect(std.mem.find(u8, out.written(), "480") != null);
        try std.testing.expect(std.mem.find(u8, out.written(), "270") != null);
        try std.testing.expect(srv.loupe.enabled);

        out.clearRetainingCapacity();
        try srv.handleJsonLine(
            "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"kiln_snapshot\",\"arguments\":{}}}",
            &out.writer,
        );
        try std.testing.expect(std.mem.find(u8, out.written(), "stage.loupe") != null);
        try std.testing.expect(std.mem.find(u8, out.written(), "virtual_px") != null);
        try std.testing.expect(std.mem.find(u8, out.written(), "subpixel_vis") != null);

        // Disable loupe via `enabled: false`.
        out.clearRetainingCapacity();
        try srv.handleJsonLine(
            "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"set_loupe\",\"enabled\":false}}}",
            &out.writer,
        );
        try std.testing.expect(!srv.loupe.enabled);
        try std.testing.expect(std.mem.find(u8, out.written(), "\\\"loupe\\\":") == null);
    }

    // 3. Auto-scroll-into-view for `kiln_act` inspector controls at 1440x810 (live Studio host):
    //    `film.bloom` starts clipped outside the inspector viewport, auto-scrolls into view for
    //    both single-step and multi-step batches, rolls back scroll + stage on failed batch,
    //    and refuses without scrolling in Inspect mode.
    {
        const app = try studio_app.StudioApp.init(allocator, proj.dir_path);
        defer app.deinit();
        const MeasureStub = struct {
            fn measure(str: []const u8, _: u16, size: u16, _: u16, _: ?*anyopaque) kiln.layout.clay.c.Clay_Dimensions {
                return .{ .width = @as(f32, @floatFromInt(str.len)) * @as(f32, @floatFromInt(size)) * 0.55, .height = @floatFromInt(size) };
            }
        };
        const layout_ctx = try kiln.layout.clay.LayoutContext.init(
            allocator,
            .{ .width = 1440, .height = 810, .max_elements = 4096 },
            MeasureStub.measure,
            null,
        );
        defer layout_ctx.deinit();

        const sock_dir = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "out", "sock-v03-scroll" });
        defer allocator.free(sock_dir);
        const host = try agent_bridge.LiveStudioHost.init(allocator, app, layout_ctx, .{
            .dir_override = sock_dir,
            .resilient = false,
            .renderer = null,
            .fb_w = 1440,
            .fb_h = 810,
            .logical_w = 1440,
            .logical_h = 810,
        });
        defer host.deinit();

        // Render initial frame so SemanticTree is populated and verify `film.bloom_intensity` is clipped.
        host.agent_session.renderCurrent(host.backendHooks());
        const bloom_node = host.agent_session.semantics.find("film.bloom_intensity") orelse return error.MissingBloomNode;
        try std.testing.expect(!bloom_node.visible);

        // In Inspect mode, targeting clipped `film.bloom_intensity` must refuse and NOT scroll.
        app.agent_policy = .inspect;
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try host.handleCommandJson(
            "{\"op\":\"act\",\"action\":\"adjust\",\"target\":\"film.bloom_intensity\",\"delta\":0.25}",
            &out.writer,
        );
        try std.testing.expect(std.mem.find(u8, out.written(), "action_refused") != null);
        try std.testing.expectApproxEqAbs(@as(f32, 0.0), app.inspector_scroll.offset[1], 1e-3);
        app.agent_policy = .co_direct;

        // Multi-step batch touching top control (`lens.focal_length`) AND clipped bottom control (`film.bloom_intensity`)
        // must auto-scroll and succeed as one coalesced `Agent:` undo step.
        const focal_before = app.session.current.lens.focal_length_mm;
        const bloom_before = app.session.current.film.bloom_intensity;
        const undo_before = app.session.undo_stack.items.len;

        out.clearRetainingCapacity();
        try host.handleCommandJson(
            "{\"op\":\"act\",\"steps\":[{\"action\":\"adjust\",\"target\":\"lens.focal_length\",\"delta\":12},{\"action\":\"adjust\",\"target\":\"film.bloom_intensity\",\"delta\":0.25}]}",
            &out.writer,
        );
        try std.testing.expect(!agent_bridge.responseIsError(allocator, out.written()));
        try std.testing.expectApproxEqAbs(focal_before + 12.0, app.session.current.lens.focal_length_mm, 0.05);
        try std.testing.expectApproxEqAbs(bloom_before + 0.25, app.session.current.film.bloom_intensity, 0.01);
        try std.testing.expect(app.inspector_scroll.offset[1] > 0.0);
        try std.testing.expectEqual(undo_before + 1, app.session.undo_stack.items.len);

        // Reset scroll to top, then run a batch whose step 1 (`film.bloom_intensity`) auto-scrolls and step 2
        // fails (`does.not.exist`) -> BOTH stage edits AND scroll offset must roll back atomically!
        _ = app.inspector_scroll.scrollTo(0.0, 0.0);
        host.agent_session.renderCurrent(host.backendHooks());
        const bloom_mid = app.session.current.film.bloom_intensity;
        const undo_mid = app.session.undo_stack.items.len;

        out.clearRetainingCapacity();
        try host.handleCommandJson(
            "{\"op\":\"act\",\"steps\":[{\"action\":\"adjust\",\"target\":\"film.bloom_intensity\",\"delta\":0.30},{\"action\":\"adjust\",\"target\":\"does.not.exist\",\"value\":\"1.0\"}]}",
            &out.writer,
        );
        try std.testing.expect(agent_bridge.responseIsError(allocator, out.written()));
        try std.testing.expectApproxEqAbs(bloom_mid, app.session.current.film.bloom_intensity, 0.001);
        try std.testing.expectApproxEqAbs(@as(f32, 0.0), app.inspector_scroll.offset[1], 1e-3);
        try std.testing.expectEqual(undo_mid, app.session.undo_stack.items.len);

        // Live `dolly_act` `set_loupe` aims `app.vp.loupe_uv` and exposes `stage.loupe` in `kiln_snapshot`
        // without adding an undo checkpoint.
        out.clearRetainingCapacity();
        try host.handleCommandJson(
            "{\"op\":\"dolly_act\",\"args\":{\"action\":\"set_loupe\",\"uv\":[0.42,0.58]}}",
            &out.writer,
        );
        try std.testing.expect(!agent_bridge.responseIsError(allocator, out.written()));
        try std.testing.expect(app.vp.loupe_enabled);
        try std.testing.expectApproxEqAbs(@as(f32, 0.42), app.vp.loupe_uv[0], 1e-3);
        try std.testing.expectApproxEqAbs(@as(f32, 0.58), app.vp.loupe_uv[1], 1e-3);
        try std.testing.expectEqual(undo_mid, app.session.undo_stack.items.len);
    }
}

test "v0.3.0: init --duration scaling and capture starter-sample cleanup safety" {
    const allocator = std.testing.allocator;
    const io = safe_fs.defaultIo();

    // 1. `makePresetWithOptions` scales duration, keyframes, states, cues, and scored stem envelopes.
    {
        var built = try stage_mod.makePresetWithOptions(allocator, "long-score", .macro_reveal, true, 12.0, 30);
        defer built.deinit();
        try std.testing.expectApproxEqAbs(@as(f64, 12.0), built.stage.meta.duration_sec, 1e-6);
        try std.testing.expectEqual(@as(u32, 30), built.stage.meta.fps);
        try std.testing.expectEqual(@as(usize, 3), built.stage.keyframes.len);
        try std.testing.expectApproxEqAbs(@as(f64, 0.0), built.stage.keyframes[0].t_sec, 1e-6);
        try std.testing.expectApproxEqAbs(@as(f64, 6.0), built.stage.keyframes[1].t_sec, 1e-6);
        try std.testing.expectApproxEqAbs(@as(f64, 12.0), built.stage.keyframes[2].t_sec, 1e-6);
        try std.testing.expectApproxEqAbs(@as(f64, 6.0), built.stage.states[1].t_sec, 1e-6);
        try std.testing.expectApproxEqAbs(@as(f64, 6.0), built.stage.cues[1].t_sec, 1e-6);

        const stems = built.stage.audio.?.stems.?;
        try std.testing.expectApproxEqAbs(@as(f64, 11.6), stems[1].source.tone.end_sec.?, 1e-6);
        try std.testing.expectApproxEqAbs(@as(f64, 11.65), stems[2].source.noise.end_sec.?, 1e-6);

        try std.testing.expectError(error.InvalidDuration, stage_mod.makePresetWithOptions(allocator, "bad", .macro_reveal, false, 0.0, null));
        try std.testing.expectError(error.InvalidDuration, stage_mod.makePresetWithOptions(allocator, "bad", .macro_reveal, false, 999.0, null));
        try std.testing.expectError(error.InvalidFps, stage_mod.makePresetWithOptions(allocator, "bad", .macro_reveal, false, null, 45));
    }

    // 2. Capturing into a freshly initialized project removes unmodified starter sample frames,
    //    while preserving any user-modified frame even if it shares the starter filename.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        defer allocator.free(dir_path);
        const frames_dir = try std.Io.Dir.path.join(allocator, &.{ dir_path, "frames" });
        defer allocator.free(frames_dir);
        const stage_path = try std.Io.Dir.path.join(allocator, &.{ dir_path, "stage.json" });
        defer allocator.free(stage_path);

        try safe_fs.ensureDirPath(frames_dir);
        const preset = stage_mod.makeScoredPreset("cap-clean", .macro_reveal);
        try stage_mod.saveAtomic(allocator, stage_path, &preset);
        try sample_assets.generateSampleFrames(allocator, frames_dir);

        const p_studio = try std.Io.Dir.path.join(allocator, &.{ frames_dir, "01-studio.png" });
        defer allocator.free(p_studio);
        const p_palette = try std.Io.Dir.path.join(allocator, &.{ frames_dir, "02-command-palette.png" });
        defer allocator.free(p_palette);
        const p_cap = try std.Io.Dir.path.join(allocator, &.{ frames_dir, "01-capture.png" });
        defer allocator.free(p_cap);

        // Write a tiny captured frame and sync captured states into the fresh starter project.
        const px: [64]u8 = @splat(80);
        try png_io.savePng(allocator, p_cap, 4, 4, &px, false);

        const captured = [_]capture_mod.CapturedState{
            .{ .id = "home", .label = "Home", .rel_path = "frames/01-capture.png", .t_sec = 0.0 },
        };
        try capture_mod.syncCapturedStatesIntoStage(allocator, dir_path, 1280, 720, &captured, false);

        // Unmodified starter frames must be cleaned out; captured frame remains.
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, p_studio, .{}));
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, p_palette, .{}));
        _ = try std.Io.Dir.cwd().statFile(io, p_cap, .{});

        // Now reset to starter stage + starter frames, but replace `01-studio.png` with user art!
        try stage_mod.saveAtomic(allocator, stage_path, &preset);
        try sample_assets.generateSampleFrames(allocator, frames_dir);
        try png_io.savePng(allocator, p_studio, 4, 4, &px, false);

        try capture_mod.syncCapturedStatesIntoStage(allocator, dir_path, 1280, 720, &captured, false);

        // User-modified `01-studio.png` MUST be preserved; unmodified `02-command-palette.png` removed.
        _ = try std.Io.Dir.cwd().statFile(io, p_studio, .{});
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, p_palette, .{}));
    }
}

test "v0.3.0: occluded Studio loop policy suppresses swapBuffers while live socket keeps serving MCP" {
    const allocator = std.testing.allocator;

    // 1. Pure `WindowLoopPolicy` transition, wait-cadence, and swap-suppression checks.
    {
        var pol = studio_app.WindowLoopPolicy{};
        try std.testing.expect(!studio_app.WindowLoopPolicy.isFlagsOccluded(0));
        try std.testing.expect(studio_app.WindowLoopPolicy.isFlagsOccluded(studio_app.SDL_WINDOW_OCCLUDED));
        try std.testing.expect(studio_app.WindowLoopPolicy.isFlagsOccluded(studio_app.SDL_WINDOW_MINIMIZED));
        try std.testing.expect(studio_app.WindowLoopPolicy.isFlagsOccluded(studio_app.SDL_WINDOW_HIDDEN));

        // Entering occlusion suppresses `shouldPresent` unconditionally, even when dirty or receiving agent cmds.
        try std.testing.expectEqual(studio_app.WindowLoopPolicy.OcclusionTransition.entered_occluded, pol.updateOcclusion(true));
        try std.testing.expectEqual(studio_app.WindowLoopPolicy.OcclusionTransition.unchanged, pol.updateOcclusion(true));
        try std.testing.expect(!pol.shouldPresent(true, true, true, true, 3, 10.0));
        // Settled + server + no clients: no more wakeups than a visible idle Studio (50 ms);
        // 16 ms only while the pacer still reports motion (`raw_wait_ms == 0`).
        try std.testing.expectEqual(@as(i32, 50), pol.waitTimeoutMs(true, false, false, -1));
        try std.testing.expectEqual(@as(i32, 16), pol.waitTimeoutMs(true, false, false, 0));
        try std.testing.expectEqual(@as(i32, 50), pol.waitTimeoutMs(false, false, false, 0));
        try std.testing.expectEqual(@as(i32, 4), pol.waitTimeoutMs(true, true, false, -1));
        try std.testing.expectEqual(@as(i32, 1), pol.waitTimeoutMs(true, true, true, -1));

        // Returning to visible resumes presentation and honors idle heartbeat gating.
        try std.testing.expectEqual(studio_app.WindowLoopPolicy.OcclusionTransition.became_visible, pol.updateOcclusion(false));
        try std.testing.expect(pol.shouldPresent(true, true, false, false, 0, 10.0));
        pol.last_present_sec = 10.0;
        try std.testing.expect(!pol.shouldPresent(true, false, false, false, 0, 10.05));
        try std.testing.expect(pol.shouldPresent(true, false, false, false, 1, 10.05));
        try std.testing.expect(pol.shouldPresent(true, false, false, false, 0, 10.26));
    }

    // 2. Simulated occluded loop (pumping `pollDrain` with ZERO `swapBuffers`) serves real
    //    `McpServer --attach` RPCs (`get_stage`, `kiln_snapshot`, `act`) over a real Unix socket.
    {
        const preset = stage_mod.makePreset("occluded-mcp-serve", .macro_reveal);
        var proj = try TestProject.init(&preset);
        defer proj.deinit();

        const app = try studio_app.StudioApp.init(allocator, proj.dir_path);
        defer app.deinit();
        const MeasureStub = struct {
            fn measure(str: []const u8, _: u16, size: u16, _: u16, _: ?*anyopaque) kiln.layout.clay.c.Clay_Dimensions {
                return .{ .width = @as(f32, @floatFromInt(str.len)) * @as(f32, @floatFromInt(size)) * 0.55, .height = @floatFromInt(size) };
            }
        };
        const layout_ctx = try kiln.layout.clay.LayoutContext.init(
            allocator,
            .{ .width = 1600, .height = 960, .max_elements = 4096 },
            MeasureStub.measure,
            null,
        );
        defer layout_ctx.deinit();

        const sock_dir = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "out", "sock-occluded" });
        defer allocator.free(sock_dir);
        const host = try agent_bridge.LiveStudioHost.init(allocator, app, layout_ctx, .{
            .dir_override = sock_dir,
            .resilient = false,
            .renderer = null,
            .fb_w = 1600,
            .fb_h = 960,
            .logical_w = 1600,
            .logical_h = 960,
        });
        defer host.deinit();

        var done = std.atomic.Value(bool).init(false);
        var client_ok = std.atomic.Value(bool).init(false);
        const Worker = struct {
            fn run(
                alloc: std.mem.Allocator,
                dir: []const u8,
                sdir: []const u8,
                done_flag: *std.atomic.Value(bool),
                ok_flag: *std.atomic.Value(bool),
            ) void {
                defer done_flag.store(true, .release);
                var srv = mcp_server.McpServer.initWithOptions(alloc, dir, .{
                    .attach_mode = .attach,
                    .socket_dir_override = sdir,
                    .socket_timeout_ms = 2000,
                }) catch return;
                defer srv.deinit();

                var resp: std.Io.Writer.Allocating = .init(alloc);
                defer resp.deinit();

                const calls = [_][]const u8{
                    "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"get_stage\",\"arguments\":{}}}",
                    "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"kiln_snapshot\",\"arguments\":{}}}",
                    "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"set_param\",\"param\":\"film.vignette\",\"value\":0.42}}}",
                };
                for (calls) |line| {
                    resp.clearRetainingCapacity();
                    srv.handleJsonLine(line, &resp.writer) catch return;
                    if (std.mem.find(u8, resp.written(), "studio_unresponsive") != null) return;
                    if (std.mem.find(u8, resp.written(), "\\\"ok\\\":true") == null) return;
                }
                ok_flag.store(true, .release);
            }
        };

        const thr = try std.Thread.spawn(.{}, Worker.run, .{ allocator, proj.dir_path, sock_dir, &done, &client_ok });
        var pump_timer = safe_fs.Timer.start();
        while (!done.load(.acquire) and pump_timer.readMs() < 4000.0) {
            _ = host.pollDrain(8.0);
            var pfd = [1]std.c.pollfd{.{ .fd = host.listenFd().?, .events = std.posix.POLL.IN, .revents = 0 }};
            _ = std.c.poll(&pfd, 1, 2);
        }
        thr.join();

        try std.testing.expect(client_ok.load(.acquire));
        try std.testing.expectApproxEqAbs(@as(f32, 0.42), app.session.current.film.vignette, 1e-3);
    }
}

test "v0.3.0: GPU-backed headless MCP (--headless --gpu) and scripted Studio recording (--record)" {
    const allocator = std.testing.allocator;
    const io = safe_fs.defaultIo();

    // Probe headless EGL availability cleanly (skip unless DOLLY_TEST_STRICT=1).
    {
        gl_mod.preferSyncSoftwareJit();
        var probe = kiln.headless.egl.EglHeadless.init(.{ .width = 16, .height = 16, .format = .rgba8 }) catch |err| {
            if (strictIntegration()) return err;
            return error.SkipZigTest;
        };
        probe.deinit();
    }

    const writeTestFrames = struct {
        fn run(alloc: std.mem.Allocator, proj_dir: []const u8) !void {
            const fdir = try std.Io.Dir.path.join(alloc, &.{ proj_dir, "frames" });
            defer alloc.free(fdir);
            try safe_fs.ensureDirPath(fdir);
            var px1: [64 * 36 * 4]u8 = undefined;
            var px2: [64 * 36 * 4]u8 = undefined;
            for (0..64 * 36) |idx| {
                px1[idx * 4 + 0] = 36;
                px1[idx * 4 + 1] = 88;
                px1[idx * 4 + 2] = 180;
                px1[idx * 4 + 3] = 255;
                px2[idx * 4 + 0] = 190;
                px2[idx * 4 + 1] = 120;
                px2[idx * 4 + 2] = 48;
                px2[idx * 4 + 3] = 255;
            }
            const p1 = try std.Io.Dir.path.join(alloc, &.{ fdir, "01-studio.png" });
            defer alloc.free(p1);
            const p2 = try std.Io.Dir.path.join(alloc, &.{ fdir, "02-command-palette.png" });
            defer alloc.free(p2);
            try png_io.savePng(alloc, p1, 64, 36, &px1, false);
            try png_io.savePng(alloc, p2, 64, 36, &px2, false);
        }
    }.run;

    // 1. `dolly mcp --headless --gpu`: real GPU `kiln_snapshot` PNG, `kiln_export_frame`,
    //    `kiln_resize`, auto-scroll `kiln_act`, Dolly `snapshot` PNG reuse, and post-`render` recovery.
    {
        const preset = stage_mod.makePreset("mcp-headless-gpu", .macro_reveal);
        var proj = try TestProject.init(&preset);
        defer proj.deinit();
        try writeTestFrames(allocator, proj.dir_path);

        var srv = try mcp_server.McpServer.initWithOptions(allocator, proj.dir_path, .{
            .attach_mode = .headless,
            .headless_gpu = true,
        });
        defer srv.deinit();

        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();

        // Enable Glass Witness loupe, then capture GPU `kiln_snapshot` PNG.
        try srv.handleJsonLine(
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"set_loupe\",\"uv\":[0.5,0.5]}}}",
            &out.writer,
        );
        try std.testing.expect(std.mem.find(u8, out.written(), "\\\"ok\\\":true") != null);

        out.clearRetainingCapacity();
        try srv.handleJsonLine(
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"kiln_snapshot\",\"arguments\":{\"png\":\"gpu-snap.png\"}}}",
            &out.writer,
        );
        try std.testing.expect(std.mem.find(u8, out.written(), "capture_unsupported") == null);
        try std.testing.expect(std.mem.find(u8, out.written(), "stage.loupe") != null);
        try std.testing.expect(std.mem.find(u8, out.written(), "\\\"draws\\\":0") == null);

        const snap_path = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "out", "gpu-snap.png" });
        defer allocator.free(snap_path);
        var snap_img = try png_io.loadPng(allocator, snap_path);
        defer snap_img.deinit(allocator);
        try std.testing.expectEqual(@as(u32, 1600), snap_img.width);
        try std.testing.expectEqual(@as(u32, 960), snap_img.height);

        // `kiln_resize` + `kiln_export_frame` produce a real PNG at the new dimensions.
        out.clearRetainingCapacity();
        try srv.handleJsonLine(
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"kiln_resize\",\"arguments\":{\"width\":1280,\"height\":720}}}",
            &out.writer,
        );
        try std.testing.expect(std.mem.find(u8, out.written(), "\\\"ok\\\":true") != null);

        out.clearRetainingCapacity();
        try srv.handleJsonLine(
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"kiln_export_frame\",\"arguments\":{\"png\":\"gpu-export.png\"}}}",
            &out.writer,
        );
        try std.testing.expect(std.mem.find(u8, out.written(), "\\\"ok\\\":true") != null);
        const exp_path = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "out", "gpu-export.png" });
        defer allocator.free(exp_path);
        var exp_img = try png_io.loadPng(allocator, exp_path);
        defer exp_img.deinit(allocator);
        try std.testing.expectEqual(@as(u32, 1280), exp_img.width);
        try std.testing.expectEqual(@as(u32, 720), exp_img.height);

        // Dolly `snapshot` PNG reuses `HeadlessDriver`'s active GL context cleanly.
        const dolly_still = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "out", "dolly-still.png" });
        defer allocator.free(dolly_still);
        var req_w: std.Io.Writer.Allocating = .init(allocator);
        defer req_w.deinit();
        try req_w.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"snapshot\",\"arguments\":{\"png_path\":");
        try std.json.Stringify.encodeJsonString(dolly_still, .{}, &req_w.writer);
        try req_w.writer.writeAll(",\"width\":320,\"height\":180,\"dof_taps\":16}}}");
        out.clearRetainingCapacity();
        try srv.handleJsonLine(req_w.written(), &out.writer);
        try std.testing.expect(std.mem.find(u8, out.written(), "\\\"ok\\\":true") != null);
        var still_img = try png_io.loadPng(allocator, dolly_still);
        defer still_img.deinit(allocator);
        try std.testing.expectEqual(@as(u32, 320), still_img.width);
        try std.testing.expectEqual(@as(u32, 180), still_img.height);

        // Dolly `render` still tears down & cleanly re-initializes `gpu_driver` on subsequent `kiln_export_frame`.
        const render_still = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "out", "render-still.png" });
        defer allocator.free(render_still);
        req_w.clearRetainingCapacity();
        try req_w.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"render\",\"arguments\":{\"out_path\":");
        try std.json.Stringify.encodeJsonString(render_still, .{}, &req_w.writer);
        try req_w.writer.writeAll(",\"still_sec\":0.0,\"width\":320,\"height\":180,\"dof_taps\":16}}}");
        out.clearRetainingCapacity();
        try srv.handleJsonLine(req_w.written(), &out.writer);
        try std.testing.expect(std.mem.find(u8, out.written(), "\\\"ok\\\":true") != null);

        out.clearRetainingCapacity();
        try srv.handleJsonLine(
            "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"kiln_export_frame\",\"arguments\":{\"png\":\"gpu-after-render.png\"}}}",
            &out.writer,
        );
        try std.testing.expect(std.mem.find(u8, out.written(), "\\\"ok\\\":true") != null);
        const after_path = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "out", "gpu-after-render.png" });
        defer allocator.free(after_path);
        var after_img = try png_io.loadPng(allocator, after_path);
        defer after_img.deinit(allocator);
        try std.testing.expectEqual(@as(u32, 1280), after_img.width);
        try std.testing.expectEqual(@as(u32, 720), after_img.height);
    }

    // 2. Scripted offscreen Studio recording (`dolly open --record`): real `StudioApp` + `LiveStudioHost`
    //    + real `McpServer` over Unix socket + scripted human input (Ctrl+Z, mid-drag refusal, policy click).
    {
        const preset = stage_mod.makePreset("studio-record-test", .macro_reveal);
        var proj = try TestProject.init(&preset);
        defer proj.deinit();
        try writeTestFrames(allocator, proj.dir_path);

        const stage_path = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "stage.json" });
        defer allocator.free(stage_path);
        const stage_before = try std.Io.Dir.cwd().readFileAlloc(io, stage_path, allocator, .limited(1024 * 1024));
        defer allocator.free(stage_before);

        const out_dir = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "out" });
        defer allocator.free(out_dir);
        try safe_fs.ensureDirPath(out_dir);
        const script_path = try std.Io.Dir.path.join(allocator, &.{ out_dir, "record-script.json" });
        defer allocator.free(script_path);
        const script_json =
            \\{
            \\  "width": 960,
            \\  "height": 540,
            \\  "dpr": 1.0,
            \\  "fps": 24,
            \\  "duration_sec": 0.5,
            \\  "events": [
            \\    { "at_frame": 1, "type": "mcp", "tool": "act", "args": { "action": "set_param", "param": "film.vignette", "value": 0.55 } },
            \\    { "at_frame": 2, "type": "mcp", "tool": "act", "args": { "action": "set_loupe", "uv": [0.5, 0.5] } },
            \\    { "at_frame": 3, "type": "human_key", "key": "z", "mods": ["ctrl"] },
            \\    { "at_frame": 4, "type": "mcp", "tool": "act", "args": { "action": "set_mode", "mode": "stage" } },
            \\    { "at_frame": 5, "type": "human_drag", "target": "stage.viewport", "from": [0.4, 0.5], "to": [0.6, 0.45], "duration_frames": 3 },
            \\    { "at_frame": 6, "type": "mcp", "tool": "act", "expect_error": true, "args": { "action": "set_param", "param": "film.vignette", "value": 0.7 } },
            \\    { "at_frame": 9, "type": "human_click", "target": "agent.policy" },
            \\    { "at_frame": 10, "type": "mcp", "tool": "act", "expect_error": true, "args": { "action": "set_param", "param": "film.vignette", "value": 0.7 } }
            \\  ]
            \\}
        ;
        try safe_fs.writeFileAtomicNoSymlink(script_path, script_json);

        const out_mp4 = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "out", "studio-rec.mp4" });
        defer allocator.free(out_mp4);
        const log_jsonl = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "out", "studio-rec.jsonl" });
        defer allocator.free(log_jsonl);

        const summary = try studio_recorder.run(allocator, .{
            .project_dir = proj.dir_path,
            .script_path = script_path,
            .out_path = out_mp4,
            .log_path = log_jsonl,
        });
        try std.testing.expectEqual(@as(u32, 960), summary.width);
        try std.testing.expectEqual(@as(u32, 540), summary.height);
        try std.testing.expectEqual(@as(u32, 24), summary.fps);
        try std.testing.expectEqual(@as(u64, 12), summary.frames_recorded);
        try std.testing.expectEqual(@as(u64, 5), summary.mcp_calls);
        try std.testing.expectEqual(@as(u64, 3), summary.human_events);

        // Verify the delivered MP4 has non-zero size and real video stream via ffprobe.
        const st = try std.Io.Dir.cwd().statFile(io, out_mp4, .{});
        try std.testing.expect(st.size > 1024);

        const probe = try std.process.run(allocator, io, .{
            .argv = &.{ "ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height,nb_frames", "-of", "csv=p=0", out_mp4 },
            .stdout_limit = .limited(4096),
            .stderr_limit = .limited(4096),
        });
        defer allocator.free(probe.stdout);
        defer allocator.free(probe.stderr);
        try std.testing.expect(probe.term == .exited and probe.term.exited == 0);
        try std.testing.expect(std.mem.find(u8, probe.stdout, "960,540,12") != null);

        // Verify real MCP log captured both mid-drag (`user_dragging`) and Inspect (`inspect_mode`) refusals.
        const log_raw = try std.Io.Dir.cwd().readFileAlloc(io, log_jsonl, allocator, .limited(256 * 1024));
        defer allocator.free(log_raw);
        try std.testing.expect(std.mem.find(u8, log_raw, "user_dragging") != null);
        try std.testing.expect(std.mem.find(u8, log_raw, "inspect_mode") != null);

        // Verify non-destructive recording restored original `stage.json` byte-for-byte.
        const stage_after = try std.Io.Dir.cwd().readFileAlloc(io, stage_path, allocator, .limited(1024 * 1024));
        defer allocator.free(stage_after);
        try std.testing.expectEqualStrings(stage_before, stage_after);
    }
}

// ---- v0.3.0 review fixes: WS-L ----

const macos_activity = @import("studio/macos_activity.zig");

test "v0.3.0 review: Studio loop settles the frame pacer on idle-skipped frames (no busy-poll after motion stops)" {
    // Visible Studio, live socket up, no clients: the last animated frame presented with `moving`.
    var pol = studio_app.WindowLoopPolicy{};
    var pacer = kiln.loop.FramePacer{};
    _ = pol.finishIteration(&pacer, true);
    try std.testing.expectEqual(@as(i32, 0), pacer.status.waitTimeoutMs());
    try std.testing.expectEqual(@as(i32, 0), pol.waitTimeoutMs(true, false, false, pacer.status.waitTimeoutMs()));

    // Motion stops; nothing is dirty, so the idle heartbeat gate skips presenting this frame.
    pol.last_present_sec = 10.0;
    try std.testing.expect(!pol.shouldPresent(true, false, false, false, 0, 10.016));
    _ = pol.finishIteration(&pacer, false);
    // The next wait must block (4 Hz idle cadence, capped at 50 ms by the socket) instead of
    // returning 0 and spinning until the 250 ms heartbeat presents.
    try std.testing.expectEqual(@as(i32, 250), pacer.status.waitTimeoutMs());
    try std.testing.expectEqual(@as(i32, 50), pol.waitTimeoutMs(true, false, false, pacer.status.waitTimeoutMs()));
    try std.testing.expectEqual(@as(i32, 250), pol.waitTimeoutMs(false, false, false, pacer.status.waitTimeoutMs()));

    // Occluded + settled: the policy cadence governs (no low-rate request from the pacer).
    _ = pol.updateOcclusion(true);
    _ = pol.finishIteration(&pacer, false);
    try std.testing.expectEqual(@as(i32, -1), pacer.status.waitTimeoutMs());
    try std.testing.expectEqual(@as(i32, 50), pol.waitTimeoutMs(true, false, false, pacer.status.waitTimeoutMs()));
    // Occluded + moving (hidden playback): 16 ms with a server, never 0.
    _ = pol.finishIteration(&pacer, true);
    try std.testing.expectEqual(@as(i32, 16), pol.waitTimeoutMs(true, false, false, pacer.status.waitTimeoutMs()));
    try std.testing.expectEqual(@as(i32, 50), pol.waitTimeoutMs(false, false, false, pacer.status.waitTimeoutMs()));
}

test "v0.3.0 review: a window that becomes visible (or the first frame) paints without waiting on the pacer" {
    var pol = studio_app.WindowLoopPolicy{};
    var pacer = kiln.loop.FramePacer{};
    // First frame: the pacer starts settled (-1), but nothing has been drawn yet.
    try std.testing.expectEqual(@as(i32, -1), pacer.status.waitTimeoutMs());
    try std.testing.expectEqual(@as(i32, 0), pol.pacerWaitMs(pacer.status.waitTimeoutMs(), false, true));
    try std.testing.expectEqual(@as(i32, 0), pol.waitTimeoutMs(false, false, false, pol.pacerWaitMs(pacer.status.waitTimeoutMs(), false, true)));

    // Occluded and settled: the pacer still says -1 and the occluded cadence governs, even while dirty.
    _ = pol.updateOcclusion(true);
    _ = pol.finishIteration(&pacer, false);
    try std.testing.expectEqual(@as(i32, -1), pol.pacerWaitMs(pacer.status.waitTimeoutMs(), true, true));
    try std.testing.expectEqual(@as(i32, 50), pol.waitTimeoutMs(false, false, false, pol.pacerWaitMs(pacer.status.waitTimeoutMs(), true, true)));

    // Visible again (the transition dirties the UI) before the pacer has been re-settled:
    // paint now, with or without a socket, instead of blocking in SDL_WaitEvent or capping at 50 ms.
    try std.testing.expectEqual(studio_app.WindowLoopPolicy.OcclusionTransition.became_visible, pol.updateOcclusion(false));
    const raw = pol.pacerWaitMs(pacer.status.waitTimeoutMs(), true, true);
    try std.testing.expectEqual(@as(i32, 0), raw);
    try std.testing.expectEqual(@as(i32, 0), pol.waitTimeoutMs(false, false, false, raw));
    try std.testing.expectEqual(@as(i32, 0), pol.waitTimeoutMs(true, false, false, raw));

    // Once painted (clean), the pacer's own wait is back in charge.
    try std.testing.expectEqual(@as(i32, -1), pol.pacerWaitMs(-1, true, false));
    try std.testing.expectEqual(@as(i32, 250), pol.pacerWaitMs(250, true, false));
}

test "v0.3.0 review: macOS App Nap activity assertion begins and ends (no-op elsewhere)" {
    try std.testing.expectEqual(@as(u64, 0x00EF3FFF), macos_activity.activity_options);
    var act = macos_activity.Activity.begin("Dolly test activity");
    defer act.end();
    if (@import("builtin").os.tag == .macos) {
        try std.testing.expect(act.isActive());
    } else {
        try std.testing.expect(!act.isActive());
    }
    act.end();
    try std.testing.expect(!act.isActive());
    act.end(); // idempotent
    // An empty reason would raise inside NSProcessInfo; it must come back inactive instead.
    var empty = macos_activity.Activity.begin("");
    defer empty.end();
    try std.testing.expect(!empty.isActive());
}

// ---- v0.3.0 review fixes: WS-M ----

/// Pure-CPU Studio rig: a `StudioApp` on Kiln's `CpuDriver`, driven through Dolly's
/// `CpuStudioDriver` adapter exactly like `dolly mcp --headless`. Heap-allocated so the driver's
/// semantic tree never moves after `app.sem_ptr` captures it.
const WsmCpuRig = struct {
    proj: TestProject,
    app: *studio_app.StudioApp,
    drv: kiln.headless.cpu_driver.CpuDriver,

    fn create(name: []const u8, w: i32, h: i32) !*WsmCpuRig {
        const allocator = std.testing.allocator;
        const rig = try allocator.create(WsmCpuRig);
        errdefer allocator.destroy(rig);
        const preset = stage_mod.makePreset(name, .macro_reveal);
        rig.proj = try TestProject.init(&preset);
        errdefer rig.proj.deinit();
        rig.app = try studio_app.StudioApp.init(allocator, rig.proj.dir_path);
        errdefer rig.app.deinit();
        rig.app.deterministic_headless = true;
        rig.app.live_mix.async_enabled = false;
        rig.drv = try kiln.headless.cpu_driver.CpuDriver.init(allocator, .{
            .width = w,
            .height = h,
            .dpr = 1.0,
            .max_elements = 4096,
        }, @embedFile("studio_atlas"), rig.app.callbacks());
        errdefer rig.drv.deinit();
        rig.drv.setPolicyGate(studio_app.StudioApp.policyAllowCb, rig.app);
        var a = rig.adapter();
        a.stepOne();
        return rig;
    }

    fn destroy(self: *WsmCpuRig) void {
        self.drv.deinit();
        self.app.deinit();
        self.proj.deinit();
        std.testing.allocator.destroy(self);
    }

    fn adapter(self: *WsmCpuRig) agent_bridge.CpuStudioDriver {
        return agent_bridge.CpuStudioDriver.init(&self.drv, self.app);
    }

    /// `act` straight into Kiln, inside the agent batch Dolly's callers open around it.
    fn actKilnDirect(self: *WsmCpuRig, line: []const u8, out: *std.Io.Writer.Allocating) !void {
        self.app.beginAgentBatch("Studio action");
        var closed = false;
        defer if (!closed) {
            _ = self.app.rollbackAgentBatch();
        };
        var a = self.adapter();
        try a.handleCommandJson(line, &out.writer);
        if (agent_bridge.responseIsError(std.testing.allocator, out.written())) {
            _ = self.app.rollbackAgentBatch();
        } else {
            self.app.endAgentBatch();
        }
        closed = true;
    }

    /// The same `act` through Dolly's auto-scroll bridge, forced onto the per-step split path.
    fn actForcedSplit(self: *WsmCpuRig, line: []const u8, out: *std.Io.Writer.Allocating) !void {
        self.app.beginAgentBatch("Studio action");
        var closed = false;
        defer if (!closed) {
            _ = self.app.rollbackAgentBatch();
        };
        var a = self.adapter();
        const ok = try agent_bridge.executeKilnActWithAutoScrollOpts(std.testing.allocator, self.app, &a, line, &out.writer, .{ .force_split = true });
        if (ok) {
            self.app.endAgentBatch();
        } else {
            _ = self.app.rollbackAgentBatch();
        }
        closed = true;
    }
};

/// Live Studio rig without a renderer (`LiveStudioHost` + Clay layout), like `dolly open` minus GL.
const WsmLiveRig = struct {
    proj: TestProject,
    app: *studio_app.StudioApp,
    layout_ctx: *kiln.layout.clay.LayoutContext,
    host: *agent_bridge.LiveStudioHost,
    sock_dir: []u8,

    fn measure(str: []const u8, _: u16, size: u16, _: u16, _: ?*anyopaque) kiln.layout.clay.c.Clay_Dimensions {
        return .{ .width = @as(f32, @floatFromInt(str.len)) * @as(f32, @floatFromInt(size)) * 0.55, .height = @floatFromInt(size) };
    }

    fn create(preset: *const stage_mod.Stage, comptime w: comptime_int, comptime h: comptime_int) !*WsmLiveRig {
        const allocator = std.testing.allocator;
        const rig = try allocator.create(WsmLiveRig);
        errdefer allocator.destroy(rig);
        rig.proj = try TestProject.init(preset);
        errdefer rig.proj.deinit();
        rig.app = try studio_app.StudioApp.init(allocator, rig.proj.dir_path);
        errdefer rig.app.deinit();
        rig.layout_ctx = try kiln.layout.clay.LayoutContext.init(allocator, .{ .width = w, .height = h, .max_elements = 4096 }, measure, null);
        errdefer rig.layout_ctx.deinit();
        rig.sock_dir = try std.Io.Dir.path.join(allocator, &.{ rig.proj.dir_path, "out", "sock-wsm" });
        errdefer allocator.free(rig.sock_dir);
        rig.host = try agent_bridge.LiveStudioHost.init(allocator, rig.app, rig.layout_ctx, .{
            .dir_override = rig.sock_dir,
            .resilient = false,
            .renderer = null,
            .fb_w = w,
            .fb_h = h,
            .logical_w = w,
            .logical_h = h,
        });
        rig.host.agent_session.renderCurrent(rig.host.backendHooks());
        return rig;
    }

    fn destroy(self: *WsmLiveRig) void {
        const allocator = std.testing.allocator;
        self.host.deinit();
        allocator.free(self.sock_dir);
        self.layout_ctx.deinit();
        self.app.deinit();
        self.proj.deinit();
        allocator.destroy(self);
    }

    fn send(self: *WsmLiveRig, line: []const u8, out: *std.Io.Writer.Allocating) !void {
        out.clearRetainingCapacity();
        try self.host.handleCommandJson(line, &out.writer);
    }
};

fn wsmParse(text: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, std.testing.allocator, std.mem.trim(u8, text, " \r\n"), .{ .allocate = .alloc_always });
}

const WsmToolResult = struct {
    parsed: std.json.Parsed(std.json.Value),
    text: []const u8,
    is_error: bool,

    fn deinit(self: *WsmToolResult) void {
        self.parsed.deinit();
    }
};

/// One MCP `tools/call` round-trip; returns the tool's text content and `isError`.
fn wsmCallTool(srv: *mcp_server.McpServer, name: []const u8, args_json: []const u8) !WsmToolResult {
    const allocator = std.testing.allocator;
    const line = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{{\"name\":\"{s}\",\"arguments\":{s}}}}}", .{ name, args_json });
    defer allocator.free(line);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try srv.handleJsonLine(line, &out.writer);
    var parsed = try wsmParse(out.written());
    errdefer parsed.deinit();
    const result = parsed.value.object.get("result") orelse return error.MissingRpcResult;
    const text = result.object.get("content").?.array.items[0].object.get("text").?.string;
    const is_error = if (result.object.get("isError")) |v| v == .bool and v.bool else false;
    return .{ .parsed = parsed, .text = text, .is_error = is_error };
}

fn wsmFindNode(snapshot: std.json.Value, id: []const u8) ?std.json.ObjectMap {
    for (snapshot.object.get("nodes").?.array.items) |n| {
        if (std.mem.eql(u8, n.object.get("id").?.string, id)) return n.object;
    }
    return null;
}

fn wsmCountNodes(snapshot: std.json.Value, id: []const u8) usize {
    var count: usize = 0;
    for (snapshot.object.get("nodes").?.array.items) |n| {
        if (std.mem.eql(u8, n.object.get("id").?.string, id)) count += 1;
    }
    return count;
}

fn wsmFindChange(resp: std.json.ObjectMap, id: []const u8) ?std.json.ObjectMap {
    for (resp.get("changes").?.array.items) |c| {
        if (std.mem.eql(u8, c.object.get("id").?.string, id)) return c.object;
    }
    return null;
}

fn wsmExpectVec2(v: std.json.Value, x: f64, y: f64, tol: f64) !void {
    try std.testing.expectEqual(@as(usize, 2), v.array.items.len);
    try std.testing.expectApproxEqAbs(x, try jsonFloat(v.array.items[0]), tol);
    try std.testing.expectApproxEqAbs(y, try jsonFloat(v.array.items[1]), tol);
}

test "WS-M M1: forced split batch answers byte-for-byte what Kiln answers" {
    const allocator = std.testing.allocator;
    const a = try WsmCpuRig.create("wsm-parity", 1600, 960);
    defer a.destroy();
    const b = try WsmCpuRig.create("wsm-parity", 1600, 960);
    defer b.destroy();

    var out_a: std.Io.Writer.Allocating = .init(allocator);
    defer out_a.deinit();
    var out_b: std.Io.Writer.Allocating = .init(allocator);
    defer out_b.deinit();

    const Case = struct {
        line: []const u8,
        ok: bool,
        err: ?[]const u8 = null,
        failed_step: ?i64 = null,
        steps_executed: i64,
        hit_pos: bool,
        focal_delta: f32,
    };
    const cases = [_]Case{
        // Hover steps have no action name. Splitting must preserve the pointer coordinates.
        .{
            .line = "{\"op\":\"act\",\"steps\":[{\"target\":\"mode.stage\",\"move_to\":[0.25,0.5]}]}",
            .ok = true,
            .steps_executed = 1,
            .hit_pos = true,
            .focal_delta = 0.0,
        },
        // Success; `hit_pos` comes from the last step that produced one, and the embedded snapshot
        // honours `include_hidden`.
        .{
            .line = "{\"op\":\"act\",\"steps\":[{\"action\":\"click\",\"target\":\"mode.stage\"},{\"action\":\"click\",\"target\":\"mode.film\"},{\"action\":\"adjust\",\"target\":\"lens.focal_length\",\"delta\":4}],\"include_snapshot\":true,\"include_hidden\":true}",
            .ok = true,
            .steps_executed = 3,
            .hit_pos = true,
            .focal_delta = 4.0,
        },
        // Missing target after a mutating step: raw Kiln error, `failed_step`, no `hit_pos`, rolled back.
        .{
            .line = "{\"op\":\"act\",\"steps\":[{\"action\":\"click\",\"target\":\"mode.film\"},{\"action\":\"adjust\",\"target\":\"lens.focal_length\",\"delta\":3},{\"action\":\"click\",\"target\":\"does.not.exist\"}],\"include_snapshot\":true}",
            .ok = false,
            .err = "target_not_found",
            .failed_step = 2,
            .steps_executed = 2,
            .hit_pos = false,
            .focal_delta = 0.0,
        },
        // A Studio-specific error string passes through untouched (no whitelist).
        .{
            .line = "{\"op\":\"act\",\"steps\":[{\"action\":\"click\",\"target\":\"mode.film\"},{\"action\":\"set_loupe\",\"args\":[\"1.5\",\"0.5\"]}]}",
            .ok = false,
            .err = "uv_out_of_bounds",
            .failed_step = 1,
            .steps_executed = 1,
            .hit_pos = false,
            .focal_delta = 0.0,
        },
        // A nested `steps` array and an unknown `dpr` key inside a step: Kiln ignores both, so only
        // the outer +2 applies.
        .{
            .line = "{\"op\":\"act\",\"steps\":[{\"action\":\"adjust\",\"target\":\"lens.focal_length\",\"delta\":2,\"steps\":[{\"action\":\"adjust\",\"target\":\"lens.focal_length\",\"delta\":30}],\"dpr\":2}]}",
            .ok = true,
            .steps_executed = 1,
            .hit_pos = false,
            .focal_delta = 2.0,
        },
        // Request-level keys inside a step (`op`, `png`, `include_snapshot`, `time_ms`) are not step
        // fields; forwarding them would turn the single-step request into something else.
        .{
            .line = "{\"op\":\"act\",\"steps\":[{\"action\":\"adjust\",\"target\":\"lens.focal_length\",\"delta\":1,\"op\":\"export_frame\",\"png\":\"evil.png\",\"include_snapshot\":true,\"time_ms\":5}]}",
            .ok = true,
            .steps_executed = 1,
            .hit_pos = false,
            .focal_delta = 1.0,
        },
    };

    for (cases) |c| {
        // Start every case from a freshly rendered tree on both rigs, as production does before
        // each call, so one case's failure can't leak into the next case's `changes`.
        var ra = a.adapter();
        ra.renderCurrent();
        var rb = b.adapter();
        rb.renderCurrent();
        const focal_before = b.app.session.current.lens.focal_length_mm;
        out_a.clearRetainingCapacity();
        out_b.clearRetainingCapacity();
        try a.actKilnDirect(c.line, &out_a);
        try b.actForcedSplit(c.line, &out_b);
        try std.testing.expectEqualStrings(out_a.written(), out_b.written());

        try std.testing.expectEqual(a.app.session.current.lens.focal_length_mm, b.app.session.current.lens.focal_length_mm);
        try std.testing.expectApproxEqAbs(focal_before + c.focal_delta, b.app.session.current.lens.focal_length_mm, 0.01);
        try std.testing.expectEqual(a.app.session.undo_stack.items.len, b.app.session.undo_stack.items.len);
        try std.testing.expectEqual(a.drv.session.clock.frame_index, b.drv.session.clock.frame_index);
        try std.testing.expectEqual(a.app.vp.mode, b.app.vp.mode);
        try std.testing.expectEqual(@as(u32, 0), b.app.session.agent_batch_depth);

        // The shapes the parity covers, so "both wrong the same way" can't pass.
        var p = try wsmParse(out_b.written());
        defer p.deinit();
        const o = p.value.object;
        try std.testing.expectEqual(c.ok, o.get("ok").?.bool);
        try std.testing.expectEqual(c.steps_executed, o.get("steps_executed").?.integer);
        try std.testing.expectEqual(c.hit_pos, o.get("hit_pos") != null);
        try std.testing.expect(o.get("changes").? == .array);
        if (c.err) |code| {
            try std.testing.expectEqualStrings(code, o.get("error").?.string);
            try std.testing.expectEqual(c.failed_step.?, o.get("failed_step").?.integer);
        }
        if (c.focal_delta != 0.0) try std.testing.expect(wsmFindChange(o, "lens.focal_length") != null);
    }
}

test "WS-M M1: split-path validation runs Kiln's own parser and fails closed before any step runs" {
    const allocator = std.testing.allocator;
    const rig = try WsmCpuRig.create("wsm-validate", 1600, 960);
    defer rig.destroy();
    var a = rig.adapter();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    const focal0 = rig.app.session.current.lens.focal_length_mm;
    const undo0 = rig.app.session.undo_stack.items.len;
    const frame0 = rig.drv.session.clock.frame_index;

    // Contract guard: Kiln parses the whole request, then refuses the validate op as unknown with
    // no side effects. A Kiln bump that dispatches before parsing (or knows this op) fails here.
    try a.handleCommandJson(
        "{\"op\":\"" ++ agent_bridge.KILN_VALIDATE_OP ++ "\",\"steps\":[{\"action\":\"adjust\",\"target\":\"lens.focal_length\",\"delta\":5}],\"include_snapshot\":true}",
        &out.writer,
    );
    try std.testing.expectEqualStrings("{\"ok\":false,\"error\":\"unknown_op\"}\n", out.written());
    try std.testing.expectEqual(focal0, rig.app.session.current.lens.focal_length_mm);
    try std.testing.expectEqual(undo0, rig.app.session.undo_stack.items.len);
    try std.testing.expectEqual(frame0, rig.drv.session.clock.frame_index);

    // Malformed fields still throw under the validate op, exactly as a real `act` would.
    try std.testing.expectError(error.InvalidActionParam, a.handleCommandJson(
        "{\"op\":\"" ++ agent_bridge.KILN_VALIDATE_OP ++ "\",\"action\":\"adjust\",\"target\":\"lens.focal_length\",\"delta\":null}",
        &out.writer,
    ));
    var big: std.Io.Writer.Allocating = .init(allocator);
    defer big.deinit();
    try big.writer.writeAll("{\"op\":\"" ++ agent_bridge.KILN_VALIDATE_OP ++ "\",\"steps\":[");
    for (0..65) |i| {
        if (i > 0) try big.writer.writeByte(',');
        try big.writer.writeAll("{\"action\":\"adjust\",\"target\":\"lens.focal_length\",\"delta\":1}");
    }
    try big.writer.writeAll("]}");
    try std.testing.expectError(error.TooManySteps, a.handleCommandJson(big.written(), &out.writer));

    // A split batch whose step 2 is malformed throws before step 1 runs: no edit, no undo, no frames.
    out.clearRetainingCapacity();
    rig.app.beginAgentBatch("Studio action");
    try std.testing.expectError(error.InvalidActionParam, agent_bridge.executeKilnActWithAutoScrollOpts(
        allocator,
        rig.app,
        &a,
        "{\"op\":\"act\",\"steps\":[{\"action\":\"adjust\",\"target\":\"lens.focal_length\",\"delta\":5},{\"action\":\"adjust\",\"target\":\"lens.aperture\",\"delta\":null}]}",
        &out.writer,
        .{ .force_split = true },
    ));
    _ = rig.app.rollbackAgentBatch();
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
    try std.testing.expectEqual(focal0, rig.app.session.current.lens.focal_length_mm);
    try std.testing.expectEqual(undo0, rig.app.session.undo_stack.items.len);
    try std.testing.expectEqual(frame0, rig.drv.session.clock.frame_index);
    try std.testing.expectEqual(@as(u32, 0), rig.app.session.agent_batch_depth);
}

test "WS-M M1: live auto-scroll split batch returns changes, hit_pos, include_hidden and raw errors" {
    const allocator = std.testing.allocator;
    const preset = stage_mod.makePreset("wsm-live-split", .macro_reveal);
    const rig = try WsmLiveRig.create(&preset, 1440, 810);
    defer rig.destroy();
    const app = rig.app;
    {
        const bloom = rig.host.agent_session.semantics.find("film.bloom_intensity") orelse return error.MissingBloomNode;
        try std.testing.expect(!bloom.visible);
    }
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    // 1. Success with `include_hidden`: the scrolled-in control reports its value and visibility
    //    change, `hit_pos` survives a later step without one, and clipped nodes are listed.
    // A nullable alias from a socket client must not clear the target used for scrolling.
    try rig.send("{\"op\":\"act\",\"steps\":[{\"action\":\"click\",\"target\":\"mode.film\"},{\"action\":\"adjust\",\"target\":\"film.bloom_intensity\",\"ref\":null,\"delta\":0.1}],\"include_snapshot\":true,\"include_hidden\":true}", &out);
    {
        var p = try wsmParse(out.written());
        defer p.deinit();
        const o = p.value.object;
        try std.testing.expect(o.get("ok").?.bool);
        try std.testing.expectEqual(@as(i64, 2), o.get("steps_executed").?.integer);
        try std.testing.expectEqual(@as(usize, 2), (o.get("hit_pos") orelse return error.MissingHitPos).array.items.len);
        const ch = wsmFindChange(o, "film.bloom_intensity") orelse return error.MissingBloomChange;
        try std.testing.expect(ch.get("value") != null);
        try std.testing.expect(ch.get("visible").?.bool);
        var clipped: usize = 0;
        for (o.get("snapshot").?.object.get("nodes").?.array.items) |n| {
            if (!n.object.get("visible").?.bool) clipped += 1;
        }
        try std.testing.expect(clipped > 0);
    }
    // The scroll that made the step possible persists after success.
    try std.testing.expect(app.inspector_scroll.offset[1] > 0.0);

    // 2. Without `include_hidden`, the embedded snapshot lists visible nodes only; adjusts have no `hit_pos`.
    try rig.send("{\"op\":\"act\",\"steps\":[{\"action\":\"adjust\",\"target\":\"lens.focal_length\",\"delta\":1},{\"action\":\"adjust\",\"target\":\"film.bloom_intensity\",\"delta\":0.05}],\"include_snapshot\":true}", &out);
    {
        var p = try wsmParse(out.written());
        defer p.deinit();
        const o = p.value.object;
        try std.testing.expect(o.get("ok").?.bool);
        try std.testing.expectEqual(@as(i64, 2), o.get("steps_executed").?.integer);
        try std.testing.expect(o.get("hit_pos") == null);
        for (o.get("snapshot").?.object.get("nodes").?.array.items) |n| {
            try std.testing.expect(n.object.get("visible").?.bool);
        }
    }

    // 3. Failure: raw Studio error string and `failed_step`, no `hit_pos` even though a click
    //    produced one; stage, scroll, undo, loupe and mode all end where they started.
    _ = app.inspector_scroll.scrollTo(0.0, 0.0);
    rig.host.agent_session.renderCurrent(rig.host.backendHooks());
    const bloom0 = app.session.current.film.bloom_intensity;
    const undo0 = app.session.undo_stack.items.len;
    const mode0 = app.vp.mode;
    try rig.send("{\"op\":\"act\",\"steps\":[{\"action\":\"click\",\"target\":\"mode.film\"},{\"action\":\"adjust\",\"target\":\"film.bloom_intensity\",\"delta\":0.1},{\"action\":\"set_loupe\",\"args\":[\"1.5\",\"0.5\"]}]}", &out);
    {
        var p = try wsmParse(out.written());
        defer p.deinit();
        const o = p.value.object;
        try std.testing.expect(!o.get("ok").?.bool);
        try std.testing.expectEqualStrings("uv_out_of_bounds", o.get("error").?.string);
        try std.testing.expectEqual(@as(i64, 2), o.get("failed_step").?.integer);
        try std.testing.expectEqual(@as(i64, 2), o.get("steps_executed").?.integer);
        try std.testing.expect(o.get("hit_pos") == null);
        try std.testing.expect(wsmFindChange(o, "film.bloom_intensity") != null);
    }
    try std.testing.expectApproxEqAbs(bloom0, app.session.current.film.bloom_intensity, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), app.inspector_scroll.offset[1], 1e-3);
    try std.testing.expectEqual(undo0, app.session.undo_stack.items.len);
    try std.testing.expect(!app.vp.loupe_enabled);
    try std.testing.expectEqual(mode0, app.vp.mode);
    try std.testing.expectEqual(@as(u32, 0), app.session.agent_batch_depth);
}

test "WS-M M2: thrown errors restore the inspector scroll; callers roll back stage and undo" {
    const allocator = std.testing.allocator;
    const preset = stage_mod.makePreset("wsm-throw", .macro_reveal);
    const rig = try WsmLiveRig.create(&preset, 1440, 810);
    defer rig.destroy();
    const app = rig.app;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    const undo0 = app.session.undo_stack.items.len;
    const bloom0 = app.session.current.film.bloom_intensity;
    const focal0 = app.session.current.lens.focal_length_mm;

    // 1. Live single step that Kiln rejects while parsing, after Dolly scrolled the clipped target in.
    try std.testing.expectError(error.InvalidActionParam, rig.send("{\"op\":\"act\",\"action\":\"adjust\",\"target\":\"film.bloom_intensity\",\"delta\":null}", &out));
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), app.inspector_scroll.offset[1], 1e-3);
    try std.testing.expectEqual(undo0, app.session.undo_stack.items.len);
    try std.testing.expectEqual(@as(u32, 0), app.session.agent_batch_depth);

    // 2. A driver that throws mid-batch, after step 0 scrolled and edited the stage.
    const ThrowingDriver = struct {
        host: *agent_bridge.LiveStudioHost,
        session: *kiln.headless.session.AgentSession,
        calls: usize = 0,
        throw_on_call: usize,

        pub fn stepOne(self: *@This()) void {
            self.session.stepOne(self.host.backendHooks());
        }

        pub fn renderCurrent(self: *@This()) void {
            self.session.renderCurrent(self.host.backendHooks());
        }

        pub fn handleCommandJson(self: *@This(), line: []const u8, w: *std.Io.Writer) !void {
            self.calls += 1;
            if (self.calls == self.throw_on_call) return error.InjectedDriverFailure;
            try self.session.handleCommandJson(self.host.backendHooks(), line, w);
        }
    };
    // Driver calls: 1 = validate, 2 = step 0 (bloom, scrolled into view), 3 = step 1.
    var td = ThrowingDriver{ .host = rig.host, .session = &rig.host.agent_session, .throw_on_call = 3 };
    app.beginAgentBatch("Studio action");
    out.clearRetainingCapacity();
    try std.testing.expectError(error.InjectedDriverFailure, agent_bridge.executeKilnActWithAutoScroll(
        allocator,
        app,
        &td,
        "{\"op\":\"act\",\"steps\":[{\"action\":\"adjust\",\"target\":\"film.bloom_intensity\",\"delta\":0.2},{\"action\":\"adjust\",\"target\":\"lens.focal_length\",\"delta\":3}]}",
        &out.writer,
    ));
    try std.testing.expectEqual(@as(usize, 3), td.calls);
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
    try std.testing.expect(@abs(app.session.current.film.bloom_intensity - bloom0) > 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), app.inspector_scroll.offset[1], 1e-3);
    // Kiln's batch hooks closed their nested batch; the caller's batch is still open for it to roll back.
    try std.testing.expectEqual(@as(u32, 1), app.session.agent_batch_depth);
    _ = app.rollbackAgentBatch();
    try std.testing.expectApproxEqAbs(bloom0, app.session.current.film.bloom_intensity, 1e-6);
    try std.testing.expectApproxEqAbs(focal0, app.session.current.lens.focal_length_mm, 1e-6);
    try std.testing.expectEqual(undo0, app.session.undo_stack.items.len);
    try std.testing.expectEqual(@as(u32, 0), app.session.agent_batch_depth);
}

test "WS-M M3: live kiln_act / kiln_seek budgets count floats, huge numbers and Kiln's settle default" {
    const allocator = std.testing.allocator;
    const preset = stage_mod.makePreset("wsm-budget", .macro_reveal);
    const rig = try WsmLiveRig.create(&preset, 1600, 960);
    defer rig.destroy();
    const app = rig.app;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    const focal0 = app.session.current.lens.focal_length_mm;
    const undo0 = app.session.undo_stack.items.len;
    const frame0 = rig.host.agent_session.clock.frame_index;

    const Refusal = struct { line: []const u8, code: []const u8 };
    const refusals = [_]Refusal{
        .{ .line = "{\"op\":\"act\",\"action\":\"drag\",\"target\":\"lens.focal_length\",\"dx\":10,\"steps\":1000.0}", .code = "drag_budget_exceeded" },
        .{ .line = "{\"op\":\"act\",\"action\":\"drag\",\"target\":\"lens.focal_length\",\"dx\":10,\"steps\":1e30}", .code = "drag_budget_exceeded" },
        .{ .line = "{\"op\":\"act\",\"action\":\"drag\",\"target\":\"lens.focal_length\",\"dx\":10,\"steps\":123456789012345678901234567890}", .code = "drag_budget_exceeded" },
        .{ .line = "{\"op\":\"act\",\"steps\":[{\"action\":\"drag\",\"target\":\"lens.focal_length\",\"dx\":10,\"steps\":16.5}]}", .code = "drag_budget_exceeded" },
        .{ .line = "{\"op\":\"act\",\"steps\":[{\"action\":\"drag\",\"target\":\"lens.focal_length\",\"dx\":10,\"steps\":1e400}]}", .code = "drag_budget_exceeded" },
        .{ .line = "{\"op\":\"seek\",\"frames\":1e30}", .code = "seek_budget_exceeded" },
        .{ .line = "{\"op\":\"seek\",\"frames\":17.0}", .code = "seek_budget_exceeded" },
        .{ .line = "{\"op\":\"seek\",\"settle\":true,\"max_frames\":-1}", .code = "seek_budget_exceeded" },
        .{ .line = "{\"op\":\"seek\",\"settle\":true,\"max_frames\":99999999999999999999999}", .code = "seek_budget_exceeded" },
        .{ .line = "{\"op\":\"seek\",\"settle\":true}", .code = "seek_budget_exceeded" },
    };
    for (refusals) |r| {
        try rig.send(r.line, &out);
        var p = try wsmParse(out.written());
        defer p.deinit();
        try std.testing.expect(!p.value.object.get("ok").?.bool);
        try std.testing.expectEqualStrings(r.code, p.value.object.get("error").?.string);
    }
    try std.testing.expectEqual(focal0, app.session.current.lens.focal_length_mm);
    try std.testing.expectEqual(undo0, app.session.undo_stack.items.len);
    try std.testing.expectEqual(frame0, rig.host.agent_session.clock.frame_index);
    try std.testing.expectEqual(@as(u32, 0), app.session.agent_batch_depth);

    // Within budget still runs.
    try rig.send("{\"op\":\"seek\",\"settle\":true,\"max_frames\":8}", &out);
    try std.testing.expect(!agent_bridge.responseIsError(allocator, out.written()));
    try rig.send("{\"op\":\"act\",\"steps\":[{\"action\":\"adjust\",\"target\":\"lens.focal_length\",\"delta\":2,\"steps\":16}]}", &out);
    try std.testing.expect(!agent_bridge.responseIsError(allocator, out.written()));
    try std.testing.expectApproxEqAbs(focal0 + 2.0, app.session.current.lens.focal_length_mm, 0.01);
}

test "WS-M M4: headless CPU kiln_* keeps stage.camera_focus / stage.loupe across auto-scroll renders" {
    const allocator = std.testing.allocator;
    const preset = stage_mod.makePreset("wsm-m4", .macro_reveal);
    var proj = try TestProject.init(&preset);
    defer proj.deinit();
    var srv = try mcp_server.McpServer.initWithOptions(allocator, proj.dir_path, .{ .attach_mode = .headless });
    defer srv.deinit();

    {
        var r = try wsmCallTool(&srv, "kiln_resize", "{\"width\":1440,\"height\":810}");
        defer r.deinit();
        try std.testing.expect(!r.is_error);
    }
    const bloom0 = srv.session.current.film.bloom_intensity;
    {
        // `film.bloom_intensity` is clipped at 1440x810, so the batch auto-scrolls (re-rendering the
        // tree) before the click on the viewport node.
        var r = try wsmCallTool(&srv, "kiln_act", "{\"steps\":[{\"action\":\"adjust\",\"target\":\"film.bloom_intensity\",\"delta\":0.1},{\"action\":\"click\",\"target\":\"stage.camera_focus\"}],\"include_snapshot\":true}");
        defer r.deinit();
        try std.testing.expect(!r.is_error);
        var p = try wsmParse(r.text);
        defer p.deinit();
        const o = p.value.object;
        try std.testing.expect(o.get("ok").?.bool);
        try std.testing.expectEqual(@as(i64, 2), o.get("steps_executed").?.integer);
        try std.testing.expect(o.get("hit_pos") != null);
        if (wsmFindChange(o, "stage.camera_focus")) |ch| {
            try std.testing.expect(ch.get("removed") == null);
        }
        try std.testing.expect(wsmFindChange(o, "film.bloom_intensity") != null);
        try std.testing.expectEqual(@as(usize, 1), wsmCountNodes(o.get("snapshot").?, "stage.camera_focus"));
    }
    try std.testing.expectApproxEqAbs(bloom0 + 0.1, srv.session.current.film.bloom_intensity, 0.01);

    {
        var r = try wsmCallTool(&srv, "act", "{\"action\":\"set_loupe\",\"uv\":[0.4,0.6]}");
        defer r.deinit();
        try std.testing.expect(!r.is_error);
    }
    {
        var r = try wsmCallTool(&srv, "kiln_act", "{\"action\":\"adjust\",\"target\":\"lens.focal_length\",\"delta\":1,\"include_snapshot\":true}");
        defer r.deinit();
        try std.testing.expect(!r.is_error);
        var p = try wsmParse(r.text);
        defer p.deinit();
        const snap = p.value.object.get("snapshot").?;
        try std.testing.expectEqual(@as(usize, 1), wsmCountNodes(snap, "stage.camera_focus"));
        try std.testing.expectEqual(@as(usize, 1), wsmCountNodes(snap, "stage.loupe"));
    }
    {
        var r = try wsmCallTool(&srv, "kiln_snapshot", "{}");
        defer r.deinit();
        try std.testing.expect(!r.is_error);
        var p = try wsmParse(r.text);
        defer p.deinit();
        try std.testing.expectEqual(@as(usize, 1), wsmCountNodes(p.value, "stage.camera_focus"));
        try std.testing.expectEqual(@as(usize, 1), wsmCountNodes(p.value, "stage.loupe"));
    }
}

test "WS-M M6: a rejected set_loupe changes nothing in Studio's action or Dolly's act" {
    const allocator = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    // 1. Studio semantic action (`kiln_act set_loupe`).
    {
        const rig = try WsmCpuRig.create("wsm-loupe-studio", 1600, 960);
        defer rig.destroy();
        const app = rig.app;
        app.vp.mode = .stage;
        app.vp.loupe_uv = .{ 0.3, 0.7 };
        var a = rig.adapter();
        a.renderCurrent();

        const Bad = struct { line: []const u8, code: []const u8 };
        const bad = [_]Bad{
            .{ .line = "{\"op\":\"act\",\"action\":\"set_loupe\",\"args\":[\"1.5\",\"0.5\"]}", .code = "uv_out_of_bounds" },
            .{ .line = "{\"op\":\"act\",\"action\":\"set_loupe\",\"args\":[\"0.5\",\"-0.01\"]}", .code = "uv_out_of_bounds" },
            .{ .line = "{\"op\":\"act\",\"action\":\"set_loupe\",\"value\":\"1.2,0.5\"}", .code = "uv_out_of_bounds" },
            .{ .line = "{\"op\":\"act\",\"action\":\"set_loupe\",\"args\":[\"virtual_px\",\"99999\",\"5\"]}", .code = "virtual_px_out_of_bounds" },
            .{ .line = "{\"op\":\"act\",\"action\":\"set_loupe\",\"args\":[\"virtual_px\",\"abc\",\"5\"]}", .code = "invalid_virtual_px" },
            .{ .line = "{\"op\":\"act\",\"action\":\"set_loupe\",\"value\":\"garbage\"}", .code = "invalid_uv" },
            .{ .line = "{\"op\":\"act\",\"action\":\"set_loupe\",\"args\":[\"nan\",\"0.5\"]}", .code = "invalid_uv" },
        };
        for (bad) |c| {
            out.clearRetainingCapacity();
            try rig.actKilnDirect(c.line, &out);
            var p = try wsmParse(out.written());
            defer p.deinit();
            try std.testing.expectEqualStrings(c.code, p.value.object.get("error").?.string);
            try std.testing.expect(!app.vp.loupe_enabled);
            try std.testing.expectEqual(pipe_mod.RenderMode.stage, app.vp.mode);
            try std.testing.expectEqual(@as(f32, 0.3), app.vp.loupe_uv[0]);
            try std.testing.expectEqual(@as(f32, 0.7), app.vp.loupe_uv[1]);
        }

        // A valid aim still enables the loupe and switches to film mode.
        out.clearRetainingCapacity();
        try rig.actKilnDirect("{\"op\":\"act\",\"action\":\"set_loupe\",\"args\":[\"0.25\",\"0.75\"]}", &out);
        try std.testing.expect(!agent_bridge.responseIsError(allocator, out.written()));
        try std.testing.expect(app.vp.loupe_enabled);
        try std.testing.expectEqual(pipe_mod.RenderMode.film, app.vp.mode);
        try std.testing.expectEqual(@as(f32, 0.25), app.vp.loupe_uv[0]);
        try std.testing.expectEqual(@as(f32, 0.75), app.vp.loupe_uv[1]);
    }

    // 2. Dolly `act set_loupe` (headless MCP).
    {
        const preset = stage_mod.makePreset("wsm-loupe-act", .macro_reveal);
        var proj = try TestProject.init(&preset);
        defer proj.deinit();
        var srv = try mcp_server.McpServer.initWithOptions(allocator, proj.dir_path, .{ .attach_mode = .headless });
        defer srv.deinit();
        {
            var r = try wsmCallTool(&srv, "act", "{\"action\":\"set_mode\",\"mode\":\"stage\"}");
            defer r.deinit();
            try std.testing.expect(!r.is_error);
        }
        srv.loupe.uv = .{ 0.3, 0.7 };

        const Bad = struct { args: []const u8, code: []const u8 };
        const bad = [_]Bad{
            .{ .args = "{\"action\":\"set_loupe\",\"uv\":[1.5,0.5]}", .code = "UvOutOfBounds" },
            .{ .args = "{\"action\":\"set_loupe\",\"uv\":[0.5,-0.2]}", .code = "UvOutOfBounds" },
            .{ .args = "{\"action\":\"set_loupe\",\"virtual_px\":[99999,5]}", .code = "VirtualPxOutOfBounds" },
            .{ .args = "{\"action\":\"set_loupe\",\"uv\":\"garbage\"}", .code = "InvalidUv" },
            .{ .args = "{\"action\":\"set_loupe\",\"enabled\":\"yes\"}", .code = "InvalidArgument" },
            .{ .args = "{\"action\":\"set_loupe\",\"uv\":[0.5,0.5],\"virtual_px\":[640,360]}", .code = "AmbiguousLoupeTarget" },
        };
        for (bad) |c| {
            var r = try wsmCallTool(&srv, "act", c.args);
            defer r.deinit();
            try std.testing.expect(r.is_error);
            try std.testing.expect(std.mem.find(u8, r.text, c.code) != null);
            try std.testing.expect(!srv.loupe.enabled);
            try std.testing.expectEqual(pipe_mod.RenderMode.stage, srv.mode);
            try std.testing.expectEqual(@as(f32, 0.3), srv.loupe.uv[0]);
            try std.testing.expectEqual(@as(f32, 0.7), srv.loupe.uv[1]);
        }

        var r = try wsmCallTool(&srv, "act", "{\"action\":\"set_loupe\",\"uv\":[0.25,0.75]}");
        defer r.deinit();
        try std.testing.expect(!r.is_error);
        try std.testing.expect(srv.loupe.enabled);
        try std.testing.expectEqual(pipe_mod.RenderMode.film, srv.mode);
    }
}

test "WS-M M7: live loupe telemetry, aim and stage.loupe node agree on a non-16:9 film" {
    const allocator = std.testing.allocator;
    var preset = stage_mod.makePreset("wsm-square", .macro_reveal);
    preset.meta.resolution = .{ 1080, 1080 };
    const rig = try WsmLiveRig.create(&preset, 1440, 810);
    defer rig.destroy();
    const app = rig.app;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    // Studio's picture stays 16:9 whatever the film's aspect is; that is the frame an agent aims in.
    try std.testing.expectApproxEqAbs(@as(f32, 16.0 / 9.0), app.vp.last_vp_aspect, 0.02);

    try rig.send("{\"op\":\"dolly_seek\",\"args\":{\"t_sec\":4.0}}", &out);
    try std.testing.expect(!agent_bridge.responseIsError(allocator, out.written()));

    // 1. `act set_loupe virtual_px` reports the pixel it was given.
    var uv_act: [2]f64 = undefined;
    try rig.send("{\"op\":\"dolly_act\",\"args\":{\"action\":\"set_loupe\",\"virtual_px\":[480,270]}}", &out);
    {
        var p = try wsmParse(out.written());
        defer p.deinit();
        const loupe = (p.value.object.get("loupe") orelse return error.MissingLoupeTelemetry).object;
        try wsmExpectVec2(loupe.get("virtual_px").?, 480.0, 270.0, 1.0);
        uv_act = .{ try jsonFloat(loupe.get("uv").?.array.items[0]), try jsonFloat(loupe.get("uv").?.array.items[1]) };
    }
    try std.testing.expectApproxEqAbs(uv_act[0], @as(f64, app.vp.loupe_uv[0]), 1e-3);
    try std.testing.expectApproxEqAbs(uv_act[1], @as(f64, app.vp.loupe_uv[1]), 1e-3);

    // 2. `snapshot` telemetry agrees.
    try rig.send("{\"op\":\"dolly_snapshot\",\"args\":{}}", &out);
    {
        var p = try wsmParse(out.written());
        defer p.deinit();
        const loupe = (p.value.object.get("loupe") orelse return error.MissingLoupeTelemetry).object;
        try wsmExpectVec2(loupe.get("virtual_px").?, 480.0, 270.0, 1.0);
        try wsmExpectVec2(loupe.get("uv").?, uv_act[0], uv_act[1], 1e-3);
    }

    // 3. The `stage.loupe` semantic node agrees.
    try rig.send("{\"op\":\"snapshot\"}", &out);
    {
        var p = try wsmParse(out.written());
        defer p.deinit();
        const node = wsmFindNode(p.value, "stage.loupe") orelse return error.MissingLoupeNode;
        try wsmExpectVec2(node.get("meta").?.object.get("virtual_px").?, 480.0, 270.0, 1.0);
    }

    // 4. The `click_to_focus virtual_px` reticle lands on the same viewport point.
    try rig.send("{\"op\":\"dolly_act\",\"args\":{\"action\":\"click_to_focus\",\"virtual_px\":[480,270]}}", &out);
    try std.testing.expect(!agent_bridge.responseIsError(allocator, out.written()));
    const click_uv = app.vp.last_click_uv orelse return error.MissingReticle;
    try std.testing.expectApproxEqAbs(uv_act[0], @as(f64, click_uv[0]), 1e-3);
    try std.testing.expectApproxEqAbs(uv_act[1], @as(f64, click_uv[1]), 1e-3);
}

test "WS-M M5: --gpu init failure falls back to the CPU driver; headless thrown errors are JSON" {
    const allocator = std.testing.allocator;
    const preset = stage_mod.makePreset("wsm-gpu-fallback", .macro_reveal);
    var proj = try TestProject.init(&preset);
    defer proj.deinit();
    var srv = try mcp_server.McpServer.initWithOptions(allocator, proj.dir_path, .{
        .attach_mode = .headless,
        .headless_gpu = true,
        .test_fail_gpu_init = true,
    });
    defer srv.deinit();

    // Semantic ops keep working on the CPU driver.
    {
        var r = try wsmCallTool(&srv, "kiln_snapshot", "{}");
        defer r.deinit();
        try std.testing.expect(!r.is_error);
        var p = try wsmParse(r.text);
        defer p.deinit();
        try std.testing.expectEqual(@as(usize, 1), wsmCountNodes(p.value, "stage.camera_focus"));
    }
    try std.testing.expectEqual(@as(?anyerror, error.EglNoDisplay), srv.gpu_init_error);
    try std.testing.expect(srv.gpu_driver == null);
    try std.testing.expect(srv.cpu_driver != null);

    // PNG ops say why they can't capture.
    const png_calls = [_][2][]const u8{
        .{ "kiln_snapshot", "{\"png\":\"wsm-snap.png\"}" },
        .{ "kiln_export_frame", "{\"png\":\"wsm-frame.png\"}" },
    };
    for (png_calls) |call| {
        var r = try wsmCallTool(&srv, call[0], call[1]);
        defer r.deinit();
        try std.testing.expect(r.is_error);
        var p = try wsmParse(r.text);
        defer p.deinit();
        try std.testing.expectEqualStrings("capture_unsupported", p.value.object.get("error").?.string);
        try std.testing.expectEqualStrings("gpu_init_failed:EglNoDisplay", p.value.object.get("reason").?.string);
    }

    // Mutations still run, and the failure stays latched (no per-call EGL retry).
    const focal0 = srv.session.current.lens.focal_length_mm;
    {
        var r = try wsmCallTool(&srv, "kiln_act", "{\"action\":\"adjust\",\"target\":\"lens.focal_length\",\"delta\":2}");
        defer r.deinit();
        try std.testing.expect(!r.is_error);
    }
    try std.testing.expectApproxEqAbs(focal0 + 2.0, srv.session.current.lens.focal_length_mm, 0.01);
    try std.testing.expectEqual(@as(?anyerror, error.EglNoDisplay), srv.gpu_init_error);
    try std.testing.expect(srv.gpu_driver == null);

    // Kiln validates built-in MCP arguments before it dispatches to either backend.
    {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try srv.handleJsonLine(
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"kiln_act","arguments":{"action":"adjust","target":"lens.focal_length","delta":null}}}
        , &out.writer);
        var p = try expectValidSingleLineRpc(allocator, out.written());
        defer p.deinit();
        try std.testing.expect(p.value.object.get("result") == null);
        const rpc_error = p.value.object.get("error").?.object;
        try std.testing.expectEqual(@as(i64, -32602), rpc_error.get("code").?.integer);
        try std.testing.expectEqualStrings("Invalid tool arguments", rpc_error.get("message").?.string);
    }
    // A long escaped action reaches the session parser and exercises Dolly's in-process error reply.
    {
        var r = try wsmCallTool(&srv, "kiln_act", "{\"action\":\"\\u0061ction_name_that_is_longer_than_thirty_two_chars\"}");
        defer r.deinit();
        try std.testing.expect(r.is_error);
        try std.testing.expectEqualStrings("{\"ok\":false,\"error\":\"StringTooLong\"}", std.mem.trim(u8, r.text, " \r\n"));
    }
    try std.testing.expectApproxEqAbs(focal0 + 2.0, srv.session.current.lens.focal_length_mm, 0.01);
}

test "WS-M M5: --headless --gpu snapshot skips the UI frame while media is current and reloads after edits" {
    const allocator = std.testing.allocator;
    const preset = stage_mod.makePreset("wsm-gpu-snapshot", .macro_reveal);
    var proj = try TestProject.init(&preset);
    defer proj.deinit();
    {
        const frames_dir = try proj.path(&.{"frames"});
        defer allocator.free(frames_dir);
        try safe_fs.ensureDirPath(frames_dir);
        const px: [64 * 36 * 4]u8 = @splat(96);
        for ([_][]const u8{ "01-studio.png", "02-command-palette.png" }) |name| {
            const p = try std.Io.Dir.path.join(allocator, &.{ frames_dir, name });
            defer allocator.free(p);
            try png_io.savePng(allocator, p, 64, 36, &px, false);
        }
    }
    var srv = try mcp_server.McpServer.initWithOptions(allocator, proj.dir_path, .{
        .attach_mode = .headless,
        .headless_gpu = true,
    });
    defer srv.deinit();

    {
        var r = try wsmCallTool(&srv, "kiln_snapshot", "{}");
        defer r.deinit();
        if (srv.gpu_init_error) |err| {
            if (strictIntegration()) return err;
            return error.SkipZigTest;
        }
        try std.testing.expect(!r.is_error);
    }
    const app = srv.cpu_app.?;
    try std.testing.expect(app.vp.pipeline_ready and app.vp.media != null);

    const png_a = try proj.path(&.{ "out", "wsm-a.png" });
    defer allocator.free(png_a);
    const png_b = try proj.path(&.{ "out", "wsm-b.png" });
    defer allocator.free(png_b);

    // Media current: the still renders without a full Studio UI frame.
    const prepare0 = app.vp.prepare_calls;
    {
        const args = try std.fmt.allocPrint(allocator, "{{\"png_path\":\"{s}\",\"width\":320,\"height\":180,\"dof_taps\":4}}", .{png_a});
        defer allocator.free(args);
        var r = try wsmCallTool(&srv, "snapshot", args);
        defer r.deinit();
        try std.testing.expect(!r.is_error);
    }
    try std.testing.expectEqual(prepare0, app.vp.prepare_calls);
    _ = try std.Io.Dir.cwd().statFile(std.testing.io, png_a, .{});

    // A stage edit bumps the revision, so the next still reloads through a UI frame.
    {
        var r = try wsmCallTool(&srv, "act", "{\"action\":\"set_param\",\"param\":\"lens.aperture_fstop\",\"value\":4.0}");
        defer r.deinit();
        try std.testing.expect(!r.is_error);
    }
    {
        const args = try std.fmt.allocPrint(allocator, "{{\"png_path\":\"{s}\",\"width\":320,\"height\":180,\"dof_taps\":4}}", .{png_b});
        defer allocator.free(args);
        var r = try wsmCallTool(&srv, "snapshot", args);
        defer r.deinit();
        try std.testing.expect(!r.is_error);
    }
    try std.testing.expect(app.vp.prepare_calls > prepare0);
    try std.testing.expectEqual(app.session.revision, app.vp.loaded_revision);
    _ = try std.Io.Dir.cwd().statFile(std.testing.io, png_b, .{});
}

test "WS-M review: live click_to_focus uv puts the loupe on the focused point for a non-16:9 film" {
    const allocator = std.testing.allocator;
    var preset = stage_mod.makePreset("wsm-sqlive", .cinematic_orbit);
    preset.meta.resolution = .{ 1080, 1080 };
    const rig = try WsmLiveRig.create(&preset, 1440, 810);
    defer rig.destroy();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try rig.send("{\"op\":\"dolly_seek\",\"args\":{\"t_sec\":1.3}}", &out);
    const cases = [_][]const u8{
        "{\"op\":\"dolly_act\",\"args\":{\"action\":\"click_to_focus\",\"uv\":[0.2,0.5]}}",
        "{\"op\":\"dolly_act\",\"args\":{\"action\":\"click_to_focus\",\"uv\":[0.05,0.1]}}",
        "{\"op\":\"dolly_act\",\"args\":{\"action\":\"click_to_focus\",\"uv\":[0.95,0.9]}}",
    };
    for (cases) |c| {
        try rig.send("{\"op\":\"dolly_act\",\"args\":{\"action\":\"set_loupe\",\"enabled\":true}}", &out);
        try rig.send(c, &out);
        var p = try wsmParse(out.written());
        defer p.deinit();
        const l = (p.value.object.get("loupe") orelse return error.NoLoupeTelemetry).object;
        // The loupe samples the plane point that was focused: its depth is the focus distance,
        // so its CoC is ~0 (an off-target loupe on this film read about +/-1.2 px).
        try std.testing.expectApproxEqAbs(@as(f64, rig.app.session.current.lens.focus_distance_m), try jsonFloat(l.get("depth_m").?), 1e-3);
        try std.testing.expect(@abs(try jsonFloat(l.get("coc_px").?)) < 0.05);
    }
}

test "WS-M review: headless kiln_act set_loupe virtual_px lands where loupe telemetry says on a non-16:9 film" {
    const allocator = std.testing.allocator;
    var preset = stage_mod.makePreset("wsm-sq", .macro_reveal);
    preset.meta.resolution = .{ 1080, 1080 };
    var proj = try TestProject.init(&preset);
    defer proj.deinit();
    var srv = try mcp_server.McpServer.initWithOptions(allocator, proj.dir_path, .{ .attach_mode = .headless });
    defer srv.deinit();
    {
        var r = try wsmCallTool(&srv, "seek", "{\"t_sec\":4.0}");
        defer r.deinit();
    }
    {
        var r = try wsmCallTool(&srv, "kiln_act", "{\"action\":\"set_loupe\",\"args\":[\"virtual_px\",\"480\",\"270\"]}");
        defer r.deinit();
        try std.testing.expect(!r.is_error);
    }
    var r = try wsmCallTool(&srv, "snapshot", "{}");
    defer r.deinit();
    var p = try wsmParse(r.text);
    defer p.deinit();
    const vpx = (p.value.object.get("loupe") orelse return error.NoLoupeTelemetry).object.get("virtual_px").?.array.items;
    try std.testing.expectApproxEqAbs(@as(f64, 480.0), try jsonFloat(vpx[0]), 0.5);
    try std.testing.expectApproxEqAbs(@as(f64, 270.0), try jsonFloat(vpx[1]), 0.5);
}

test "WS-M review: a single kiln_act with a numeric steps still auto-scrolls its target" {
    const allocator = std.testing.allocator;
    const preset = stage_mod.makePreset("wsm-drag", .macro_reveal);
    const rig = try WsmLiveRig.create(&preset, 1440, 810);
    defer rig.destroy();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    {
        const bloom = rig.host.agent_session.semantics.find("film.bloom_intensity") orelse return error.MissingBloomNode;
        try std.testing.expect(!bloom.visible);
    }
    try rig.send("{\"op\":\"act\",\"action\":\"drag\",\"target\":\"film.bloom_intensity\",\"dx\":10,\"steps\":2}", &out);
    var p = try wsmParse(out.written());
    defer p.deinit();
    if (p.value.object.get("ok").?.bool != true) {
        std.debug.print("drag with numeric steps: {s}\n", .{out.written()});
        return error.TestUnexpectedResult;
    }
}

test "WS-M review: a failed or no-op agent batch keeps the user's redo history; a committed one clears it" {
    const allocator = std.testing.allocator;
    const preset = stage_mod.makePreset("wsm-redo", .macro_reveal);
    var proj = try TestProject.init(&preset);
    defer proj.deinit();
    var sess = try watcher_mod.StageSession.init(allocator, proj.dir_path);
    defer sess.deinit();

    // The user edits, then undoes: one redo entry.
    const f0 = sess.current.lens.focal_length_mm;
    sess.checkpointWithSource("user edit", .user);
    sess.current.lens.focal_length_mm = f0 + 5.0;
    sess.markDirty();
    _ = sess.undo();
    try std.testing.expectEqual(@as(usize, 1), sess.redo_stack.items.len);

    // A failed agent batch rolls back its edit and leaves the redo entry alone.
    sess.beginAgentBatch("probe");
    sess.checkpoint("adjust");
    sess.current.lens.focal_length_mm = f0 + 1.0;
    sess.markDirty();
    try std.testing.expect(sess.rollbackAgentBatch());
    try std.testing.expectApproxEqAbs(f0, sess.current.lens.focal_length_mm, 1e-4);
    try std.testing.expectEqual(@as(usize, 1), sess.redo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), sess.undo_stack.items.len);

    // So does a batch that checkpointed but changed nothing.
    sess.beginAgentBatch("look");
    sess.checkpoint("look");
    try std.testing.expect(sess.endAgentBatch() == null);
    try std.testing.expectEqual(@as(usize, 1), sess.redo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 0), sess.undo_stack.items.len);

    // Redo still re-applies the user's edit.
    try std.testing.expect(sess.redo() != null);
    try std.testing.expectApproxEqAbs(f0 + 5.0, sess.current.lens.focal_length_mm, 1e-4);
    _ = sess.undo();

    // A committed agent batch is a new action, so it discards redo as usual.
    sess.beginAgentBatch("commit");
    sess.checkpoint("adjust");
    sess.current.lens.focal_length_mm = f0 + 2.0;
    sess.markDirty();
    try std.testing.expect(sess.endAgentBatch() != null);
    try std.testing.expectEqual(@as(usize, 0), sess.redo_stack.items.len);
    try std.testing.expectEqual(watcher_mod.InputSource.agent, sess.lastUndoSource().?);

    // With a full undo stack, a failed batch also gives back the oldest entry its checkpoint trimmed.
    while (sess.undo_stack.items.len < watcher_mod.StageSession.HISTORY_MAX) sess.checkpointWithSource("filler", .user);
    try std.testing.expectEqualStrings("Agent: commit", sess.undo_stack.items[0].label());
    sess.beginAgentBatch("full");
    sess.checkpoint("adjust");
    sess.current.lens.focal_length_mm = f0 + 3.0;
    sess.markDirty();
    try std.testing.expect(sess.rollbackAgentBatch());
    try std.testing.expectEqual(watcher_mod.StageSession.HISTORY_MAX, sess.undo_stack.items.len);
    try std.testing.expectEqualStrings("Agent: commit", sess.undo_stack.items[0].label());
}

test "WS-M review: a --gpu re-init failure after a working GPU session falls back for one call, then recovers" {
    const allocator = std.testing.allocator;
    var egl_probe = try initEglOrSkip();
    egl_probe.deinit();
    const preset = stage_mod.makePreset("wsm-latch", .macro_reveal);
    var proj = try TestProject.init(&preset);
    defer proj.deinit();
    try wsrWriteFrames(allocator, proj.dir_path);
    var srv = try mcp_server.McpServer.initWithOptions(allocator, proj.dir_path, .{ .attach_mode = .headless, .headless_gpu = true });
    defer srv.deinit();
    {
        var r = try wsmCallTool(&srv, "kiln_seek", "{\"frames\":3}");
        defer r.deinit();
        try std.testing.expect(srv.gpu_driver != null);
    }
    // `render` releases the GPU driver; the next kiln_* call has to start it again.
    const out_png = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "out", "wsm-still.png" });
    defer allocator.free(out_png);
    const rargs = try std.fmt.allocPrint(allocator, "{{\"out_path\":\"{s}\",\"still_sec\":1.0,\"width\":320,\"height\":180,\"dof_taps\":4}}", .{out_png});
    defer allocator.free(rargs);
    {
        var r = try wsmCallTool(&srv, "render", rargs);
        defer r.deinit();
        if (r.is_error) std.debug.print("render: {s}\n", .{r.text});
        try std.testing.expect(!r.is_error);
    }
    try std.testing.expect(srv.gpu_driver == null);

    // One transient failure: this call says why, and nothing is latched.
    srv.test_fail_gpu_init = true;
    {
        var r = try wsmCallTool(&srv, "kiln_snapshot", "{\"png\":\"wsm-fail.png\"}");
        defer r.deinit();
        try std.testing.expect(std.mem.find(u8, r.text, "gpu_init_failed:EglNoDisplay") != null);
    }
    try std.testing.expect(srv.gpu_init_error == null);

    // EGL is back: the next call restarts the GPU driver and captures.
    srv.test_fail_gpu_init = false;
    {
        var r = try wsmCallTool(&srv, "kiln_snapshot", "{\"png\":\"wsm-recover.png\"}");
        defer r.deinit();
        if (std.mem.find(u8, r.text, "capture_unsupported") != null) {
            std.debug.print("png after recovery: {s}\n", .{r.text});
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expect(srv.gpu_driver != null);
    const png = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "out", "wsm-recover.png" });
    defer allocator.free(png);
    _ = try std.Io.Dir.cwd().statFile(std.testing.io, png, .{});
}

// ---- v0.3.0 review fixes: WS-R ----
// Scripted recorder (`dolly open --record`): private stage copy, signals, strict scripts, failed
// MCP calls, targets, timing, audio length, refused tools, CLI flags and output aliasing.

fn wsrWriteFrames(alloc: std.mem.Allocator, proj_dir: []const u8) !void {
    const fdir = try std.Io.Dir.path.join(alloc, &.{ proj_dir, "frames" });
    defer alloc.free(fdir);
    try safe_fs.ensureDirPath(fdir);
    var px1: [64 * 36 * 4]u8 = undefined;
    var px2: [64 * 36 * 4]u8 = undefined;
    for (0..64 * 36) |idx| {
        px1[idx * 4 + 0] = 36;
        px1[idx * 4 + 1] = 88;
        px1[idx * 4 + 2] = 180;
        px1[idx * 4 + 3] = 255;
        px2[idx * 4 + 0] = 190;
        px2[idx * 4 + 1] = 120;
        px2[idx * 4 + 2] = 48;
        px2[idx * 4 + 3] = 255;
    }
    const p1 = try std.Io.Dir.path.join(alloc, &.{ fdir, "01-studio.png" });
    defer alloc.free(p1);
    const p2 = try std.Io.Dir.path.join(alloc, &.{ fdir, "02-command-palette.png" });
    defer alloc.free(p2);
    try png_io.savePng(alloc, p1, 64, 36, &px1, false);
    try png_io.savePng(alloc, p2, 64, 36, &px2, false);
}

/// One recorder fixture: a project with frames, a short private `tmp_root` (so the live socket
/// stays under `sockaddr_un` limits), a `renders/` output dir, and the stage's bytes + mtime.
const WsrRec = struct {
    proj: TestProject,
    tmp_root: []u8,
    out_dir: []u8,
    stage_before: []u8,
    stage_mtime: i96,
    failure: studio_recorder.RecordFailure = .{},

    fn init(tag: []const u8, scored: bool) !WsrRec {
        const allocator = std.testing.allocator;
        const io = std.testing.io;
        const preset = if (scored) stage_mod.makeScoredPreset("wsr-rec", .macro_reveal) else stage_mod.makePreset("wsr-rec", .macro_reveal);
        var proj = try TestProject.init(&preset);
        errdefer proj.deinit();
        try wsrWriteFrames(allocator, proj.dir_path);
        const tmp_root = try makeShortTestSockDir(allocator, tag);
        errdefer allocator.free(tmp_root);
        const out_dir = try proj.path(&.{"renders"});
        errdefer allocator.free(out_dir);
        try safe_fs.ensureDirPath(out_dir);
        const stage_before = try std.Io.Dir.cwd().readFileAlloc(io, proj.stage_path, allocator, .limited(1024 * 1024));
        errdefer allocator.free(stage_before);
        const st = try std.Io.Dir.cwd().statFile(io, proj.stage_path, .{});
        return .{
            .proj = proj,
            .tmp_root = tmp_root,
            .out_dir = out_dir,
            .stage_before = stage_before,
            .stage_mtime = st.mtime.nanoseconds,
        };
    }

    fn deinit(self: *WsrRec) void {
        const allocator = std.testing.allocator;
        std.Io.Dir.cwd().deleteTree(std.testing.io, self.tmp_root) catch {};
        allocator.free(self.tmp_root);
        allocator.free(self.out_dir);
        allocator.free(self.stage_before);
        self.proj.deinit();
    }

    fn file(self: *const WsrRec, name: []const u8) ![]u8 {
        return std.Io.Dir.path.join(std.testing.allocator, &.{ self.out_dir, name });
    }

    fn writeScript(self: *const WsrRec, name: []const u8, json: []const u8) ![]u8 {
        const p = try self.file(name);
        errdefer std.testing.allocator.free(p);
        try safe_fs.writeFileAtomicNoSymlink(p, json);
        return p;
    }

    fn opts(self: *WsrRec, script: []const u8, out: []const u8) studio_recorder.RecordOptions {
        self.failure = .{};
        return .{
            .project_dir = self.proj.dir_path,
            .script_path = script,
            .out_path = out,
            .tmp_root = self.tmp_root,
            .failure = &self.failure,
        };
    }

    /// The project's stage.json was never written: same bytes AND same mtime.
    fn expectStageUntouched(self: *const WsrRec) !void {
        const io = std.testing.io;
        const now = try std.Io.Dir.cwd().readFileAlloc(io, self.proj.stage_path, std.testing.allocator, .limited(1024 * 1024));
        defer std.testing.allocator.free(now);
        try std.testing.expectEqualStrings(self.stage_before, now);
        const st = try std.Io.Dir.cwd().statFile(io, self.proj.stage_path, .{});
        try std.testing.expectEqual(self.stage_mtime, st.mtime.nanoseconds);
    }

    /// No private dir, no temp film or temp file beside the outputs, and nothing under `<project>/out`.
    fn expectNoLeftovers(self: *const WsrRec) !void {
        const io = std.testing.io;
        {
            var d = try std.Io.Dir.cwd().openDir(io, self.tmp_root, .{ .iterate = true });
            defer d.close(io);
            var it = d.iterate();
            while (try it.next(io)) |entry| {
                std.debug.print("leftover in recorder tmp_root: {s}\n", .{entry.name});
                return error.TempLeftover;
            }
        }
        {
            var d = try std.Io.Dir.cwd().openDir(io, self.out_dir, .{ .iterate = true });
            defer d.close(io);
            var it = d.iterate();
            while (try it.next(io)) |entry| {
                if (std.mem.find(u8, entry.name, ".recording-") != null or std.mem.startsWith(u8, entry.name, ".dolly-tmp-")) {
                    std.debug.print("leftover beside outputs: {s}\n", .{entry.name});
                    return error.TempLeftover;
                }
            }
        }
        const proj_out = try self.proj.path(&.{"out"});
        defer std.testing.allocator.free(proj_out);
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, proj_out, .{}));
    }

    fn expectFailureContains(self: *const WsrRec, needle: []const u8) !void {
        if (std.mem.find(u8, self.failure.message(), needle) == null) {
            std.debug.print("failure message '{s}' lacks '{s}'\n", .{ self.failure.message(), needle });
            return error.TestUnexpectedResult;
        }
    }
};

fn wsrSha256File(path: []const u8) ![32]u8 {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(256 * 1024 * 1024));
    defer std.testing.allocator.free(bytes);
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return out;
}

fn wsrExpectParseError(raw: []const u8, needle: []const u8) !void {
    var failure: studio_recorder.RecordFailure = .{};
    try std.testing.expectError(error.InvalidRecordScript, studio_recorder.testing.parseScript(std.testing.allocator, raw, null, &failure));
    if (std.mem.find(u8, failure.message(), needle) == null) {
        std.debug.print("parse failure '{s}' lacks '{s}'\n", .{ failure.message(), needle });
        return error.TestUnexpectedResult;
    }
}

fn wsrExpectScheduleError(raw: []const u8, stage_dur: f64, needle: []const u8) !void {
    var failure: studio_recorder.RecordFailure = .{};
    try std.testing.expectError(error.InvalidRecordScript, studio_recorder.testing.scheduleFrames(std.testing.allocator, raw, stage_dur, &failure));
    if (std.mem.find(u8, failure.message(), needle) == null) {
        std.debug.print("schedule failure '{s}' lacks '{s}'\n", .{ failure.message(), needle });
        return error.TestUnexpectedResult;
    }
}

test "WS-R: record scripts parse strictly (types, fractions, pos+target, keys, tools)" {
    const allocator = std.testing.allocator;
    // A well-formed script with comments parses.
    try studio_recorder.testing.parseScript(allocator,
        \\{ "_note": "demo", "width": 960, "height": 540, "fps": 24, "duration_sec": 1.0, "events": [
        \\  { "type": "human_click", "at_frame": 2.0, "target": "agent.policy", "uv": [0.5, 0.5], "_why": "x" },
        \\  { "type": "human_key", "at_sec": 0.25, "key": "ctrl+z" },
        \\  { "type": "mcp", "at_frame": 3, "tool": "kiln_act", "expect_error": true, "args": { "action": "export_start" } }
        \\] }
    , null, null);

    try wsrExpectParseError("{ \"events\": [ { \"type\": \"human_click\", \"target\": \"agent.policy\", \"pos\": [10, 10] } ] }", "use `pos` or `target`, not both");
    try wsrExpectParseError("{ \"events\": [ { \"type\": \"human_key\", \"key\": \"z\", \"target\": \"agent.policy\" } ] }", "`target` isn't supported here");
    try wsrExpectParseError("{ \"events\": [ { \"type\": \"human_text\", \"text\": \"hi\", \"target\": \"agent.policy\" } ] }", "`target` isn't supported here");
    try wsrExpectParseError("{ \"events\": [ { \"type\": \"human_click\", \"at_frame\": 2.5, \"pos\": [1, 1] } ] }", "`at_frame` must be a whole number");
    try wsrExpectParseError("{ \"events\": [ { \"type\": \"human_wheel\", \"pos\": [1, 1], \"dy\": 1e300 } ] }", "`dy` must be between -1e6 and 1e6");
    try wsrExpectParseError("{ \"events\": [ { \"type\": \"human_wheel\", \"pos\": [1, 1], \"dx\": -2e6 } ] }", "`dx` must be between -1e6 and 1e6");
    {
        const a = std.testing.allocator;
        const cases = [_][2][]const u8{ .{ "renders/film.jsonl", "renders/film.failed.jsonl" }, .{ "dir.v2/log", "dir.v2/log.failed" }, .{ "run.log", "run.failed.log" } };
        for (cases) |c| {
            const got = try studio_recorder.failedLogPath(a, c[0]);
            defer a.free(got);
            try std.testing.expectEqualStrings(c[1], got);
        }
    }
    try wsrExpectParseError("{ \"events\": [ { \"type\": \"human_click\", \"at_sec\": \"1\", \"pos\": [1, 1] } ] }", "`at_sec` must be a number");
    try wsrExpectParseError("{ \"events\": [ { \"type\": \"human_click\", \"at_sec\": 1e20, \"pos\": [1, 1] } ] }", "between 0 and 600 seconds");
    try wsrExpectParseError("{ \"events\": [ { \"type\": \"human_click\", \"at_sec\": -0.5, \"pos\": [1, 1] } ] }", "between 0 and 600 seconds");
    try wsrExpectParseError("{ \"events\": [ { \"type\": \"human_click\", \"at_sec\": 1, \"at_frame\": 2, \"pos\": [1, 1] } ] }", "not both");
    try wsrExpectParseError("{ \"events\": [ { \"type\": \"human_drag\", \"from\": [1, 1], \"to\": [2, 2], \"duration_frames\": 1e9 } ] }", "`duration_frames` must be between 0 and");
    try wsrExpectParseError("{ \"events\": [ { \"type\": \"human_click\", \"target\": \"a\", \"uv\": [1.5, 0.5] } ] }", "within [0, 1]");
    try wsrExpectParseError("{ \"events\": [ { \"type\": \"human_click\", \"pos\": [1, 1], \"at_secs\": 2 } ] }", "unknown field `at_secs`");
    try wsrExpectParseError("{ \"events\": [ { \"type\": \"human_click\", \"pos\": [1, 1], \"expect_error\": true } ] }", "`expect_error` only applies to mcp events");
    try wsrExpectParseError("{ \"events\": [ { \"type\": \"human_click\" } ] }", "needs `pos` or `target`");
    try wsrExpectParseError("{ \"events\": [ { \"type\": \"human_key\", \"key\": \"definitely-not-a-key\" } ] }", "unknown key");
    try wsrExpectParseError("{ \"events\": [ { \"type\": \"human_key\", \"key\": \"z\", \"mods\": [\"hyper\"] } ] }", "unknown modifier");
    try wsrExpectParseError("{ \"events\": [ { \"type\": \"mcp\", \"tool\": \"dolly_prepare_render\" } ] }", "unknown MCP tool");
    try wsrExpectParseError("{ \"events\": [ { \"type\": \"mcp\", \"tool\": \"act\", \"args\": [1] } ] }", "`args` must be a JSON object");
    try wsrExpectParseError("{ \"events\": [ { \"type\": \"teleport\" } ] }", "unknown event type");
    try wsrExpectParseError("{ \"width\": 1600.5 }", "`width` must be a whole number");
    try wsrExpectParseError("{ \"fps\": 25 }", "`fps` must be 24, 30 or 60");
    try wsrExpectParseError("{ \"widht\": 1600 }", "unknown field `widht`");
}

test "WS-R: record schedule keeps every event inside the film (drag release, 600 s cap, overlaps)" {
    const allocator = std.testing.allocator;
    // A zero-frame drag still spans one frame, so its pointer-up (frame 3) must fit: 4 frames is enough.
    try std.testing.expectEqual(@as(u64, 4), try studio_recorder.testing.scheduleFrames(allocator,
        \\{ "fps": 24, "_": 0, "duration_sec": 0.1667, "events": [
        \\  { "type": "human_drag", "at_frame": 2, "duration_frames": 0, "from": [10, 10], "to": [20, 10] }
        \\] }
    , 0.1, null));
    // ...but 3 frames is not: the release would be dropped, leaving Studio stuck in "user dragging".
    try wsrExpectScheduleError(
        \\{ "fps": 24, "duration_sec": 0.125, "events": [
        \\  { "type": "human_drag", "at_frame": 2, "duration_frames": 0, "from": [10, 10], "to": [20, 10] }
        \\] }
    , 0.1, "ends at frame 3");
    // An explicit duration shorter than an event is an error, not a silently dropped event.
    try wsrExpectScheduleError(
        \\{ "fps": 30, "duration_sec": 1.0, "events": [ { "type": "mcp", "at_sec": 1.5, "tool": "get_stage" } ] }
    , 4.0, "`duration_sec` only gives frames 0..29");
    // Derived duration is capped at 600 s: an event at exactly 600 s can't fit.
    try wsrExpectScheduleError(
        \\{ "fps": 24, "events": [ { "type": "mcp", "at_sec": 600, "tool": "get_stage" } ] }
    , 4.0, "past the 600 s limit");
    // Derived duration: last event + 0.5 s when that is longer than the stage.
    try std.testing.expectEqual(@as(u64, 60), try studio_recorder.testing.scheduleFrames(allocator,
        \\{ "fps": 24, "events": [ { "type": "mcp", "at_frame": 48, "tool": "get_stage" } ] }
    , 1.0, null));
    // Overlapping drags (and other pointer events inside a drag) are rejected.
    try wsrExpectScheduleError(
        \\{ "fps": 24, "duration_sec": 2, "events": [
        \\  { "type": "human_drag", "at_frame": 2, "duration_frames": 6, "from": [10, 10], "to": [20, 10] },
        \\  { "type": "human_drag", "at_frame": 8, "duration_frames": 2, "from": [10, 10], "to": [20, 10] }
        \\] }
    , 1.0, "pointer gestures can't overlap");
    try wsrExpectScheduleError(
        \\{ "fps": 24, "duration_sec": 2, "events": [
        \\  { "type": "human_drag", "at_frame": 2, "duration_frames": 6, "from": [10, 10], "to": [20, 10] },
        \\  { "type": "human_click", "at_frame": 5, "pos": [5, 5] }
        \\] }
    , 1.0, "pointer gestures can't overlap");
    // MCP calls and keys during a drag are fine (that's the scripted refusal demo).
    _ = try studio_recorder.testing.scheduleFrames(allocator,
        \\{ "fps": 24, "duration_sec": 2, "events": [
        \\  { "type": "human_drag", "at_frame": 2, "duration_frames": 6, "from": [10, 10], "to": [20, 10] },
        \\  { "type": "mcp", "at_frame": 4, "tool": "get_stage" },
        \\  { "type": "human_key", "at_frame": 4, "key": "left" },
        \\  { "type": "human_click", "at_frame": 9, "pos": [5, 5] }
        \\] }
    , 1.0, null);
}

test "WS-R: MCP responses classify JSON-RPC errors, isError, ok:false and transport failures" {
    const allocator = std.testing.allocator;
    const C = studio_recorder.testing;
    const ok = try C.classify(allocator, "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"ok\\\":true}\"}],\"isError\":false}}\n", 7);
    try std.testing.expect(!ok.failed and !ok.transport);
    const rpc_err = try C.classify(allocator, "{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{\"code\":-32602,\"message\":\"Unknown tool\"}}", 7);
    try std.testing.expect(rpc_err.failed and !rpc_err.transport);
    const is_err = try C.classify(allocator, "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"Boom\"}],\"isError\":true}}", 7);
    try std.testing.expect(is_err.failed and !is_err.transport);
    const ok_false = try C.classify(allocator, "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"ok\\\":false,\\\"error\\\":\\\"action_refused\\\"}\"}],\"isError\":false}}", 7);
    try std.testing.expect(ok_false.failed and !ok_false.transport);
    const unresponsive = try C.classify(allocator, "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"ok\\\":false,\\\"error\\\":\\\"studio_unresponsive\\\"}\"}],\"isError\":true}}", 7);
    try std.testing.expect(unresponsive.failed and unresponsive.transport);
    const wrong_id = try C.classify(allocator, "{\"jsonrpc\":\"2.0\",\"id\":8,\"result\":{\"content\":[],\"isError\":false}}", 7);
    try std.testing.expect(wrong_id.failed and wrong_id.transport);
    const garbage = try C.classify(allocator, "not json", 7);
    try std.testing.expect(garbage.failed and garbage.transport);
    const empty = try C.classify(allocator, "", 7);
    try std.testing.expect(empty.failed and empty.transport);
}

test "WS-R: dolly open rejects record-only flags without --record" {
    const R = studio_recorder.strayRecordOnlyFlag;
    try std.testing.expectEqualStrings("--out", R(&.{ "--out", "x.mp4" }).?);
    try std.testing.expectEqualStrings("--codec", R(&.{ "--codec", "h264" }).?);
    try std.testing.expectEqualStrings("--no-audio", R(&.{"--no-audio"}).?);
    try std.testing.expectEqualStrings("--log", R(&.{ "--verify-studio", "shots", "--log", "a.jsonl" }).?);
    try std.testing.expectEqualStrings("--size", R(&.{ "--size", "800x600", "--audio" }).?);
    try std.testing.expect(R(&.{}) == null);
    try std.testing.expect(R(&.{ "--verify-studio", "shots" }) == null);
    // A flag value is not a flag: `--verify-studio --out` names a directory called "--out".
    try std.testing.expect(R(&.{ "--verify-studio", "--out" }) == null);
    try std.testing.expect(R(&.{ "--record", "s.json", "--out", "f.mp4", "--codec", "h264", "--no-audio", "--log", "l.jsonl" }) == null);
}

test "WS-R: --out/--log can't alias stage.json, the script, or each other (nothing created)" {
    const allocator = std.testing.allocator;
    var rec = try WsrRec.init("wsr-alias", false);
    defer rec.deinit();
    const script = try rec.writeScript("alias.json", "{ \"fps\": 24, \"duration_sec\": 0.25 }");
    defer allocator.free(script);

    // `--out <project>/./stage.json` is still the stage.
    const dotted_stage = try rec.proj.path(&.{ ".", "stage.json" });
    defer allocator.free(dotted_stage);
    try std.testing.expectError(error.OutputAliasesInput, studio_recorder.run(allocator, rec.opts(script, dotted_stage)));
    try rec.expectFailureContains("stage.json");

    try std.testing.expectError(error.OutputAliasesInput, studio_recorder.run(allocator, rec.opts(script, script)));
    try rec.expectFailureContains("record script");

    const film = try rec.file("film.mp4");
    defer allocator.free(film);
    var o = rec.opts(script, film);
    o.log_path = film;
    try std.testing.expectError(error.OutputAliasesInput, studio_recorder.run(allocator, o));
    try rec.expectFailureContains("same file");

    var o2 = rec.opts(script, film);
    o2.log_path = rec.proj.stage_path;
    try std.testing.expectError(error.OutputAliasesInput, studio_recorder.run(allocator, o2));

    // A failed run's log sibling (`x.jsonl` -> `x.failed.jsonl`) can't be --out either.
    const sib_out = try rec.file("x.failed.jsonl");
    defer allocator.free(sib_out);
    const sib_log = try rec.file("x.jsonl");
    defer allocator.free(sib_log);
    var o3 = rec.opts(script, sib_out);
    o3.log_path = sib_log;
    try std.testing.expectError(error.OutputAliasesInput, studio_recorder.run(allocator, o3));
    try rec.expectFailureContains("failed run's log");

    // An --out or --log that's an existing directory fails here, not after the whole film renders.
    const dir_path = try rec.file("isdir.mp4");
    defer allocator.free(dir_path);
    try safe_fs.ensureDirPath(dir_path);
    try std.testing.expectError(error.OutputNotAFile, studio_recorder.run(allocator, rec.opts(script, dir_path)));
    try rec.expectFailureContains("--out");
    try rec.expectFailureContains("isn't a regular file");
    var o4 = rec.opts(script, film);
    o4.log_path = dir_path;
    try std.testing.expectError(error.OutputNotAFile, studio_recorder.run(allocator, o4));
    try rec.expectFailureContains("--log");

    // A malformed script also fails before anything exists.
    const bad = try rec.writeScript("bad.json", "{ \"events\": [ { \"type\": \"human_click\", \"pos\": [1, 1], \"target\": \"x\" } ] }");
    defer allocator.free(bad);
    try std.testing.expectError(error.InvalidRecordScript, studio_recorder.run(allocator, rec.opts(bad, film)));

    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, film, .{}));
    try rec.expectStageUntouched();
    try rec.expectNoLeftovers();
}

test "WS-R: recording twice gives identical films; stage.json never written; zero-frame drag releases" {
    const allocator = std.testing.allocator;
    var egl_probe = try initEglOrSkip();
    egl_probe.deinit();
    var rec = try WsrRec.init("wsr-det", false);
    defer rec.deinit();

    // Frame 2: zero-frame drag on the picture (spans one frame, releases on frame 3).
    // Frame 5: an MCP edit that would be refused (`user_dragging`) if the drag never released.
    const script = try rec.writeScript("det.json",
        \\{ "width": 960, "height": 540, "fps": 24, "duration_sec": 0.3,
        \\  "events": [
        \\    { "at_frame": 1, "type": "mcp", "tool": "act", "args": { "action": "set_param", "param": "film.vignette", "value": 0.6 } },
        \\    { "at_frame": 2, "type": "human_drag", "target": "stage.viewport", "from": [0.45, 0.5], "to": [0.55, 0.5], "duration_frames": 0 },
        \\    { "at_frame": 5, "type": "mcp", "tool": "act", "args": { "action": "set_param", "param": "film.vignette", "value": 0.4 } },
        \\    { "at_frame": 6, "type": "mcp", "tool": "get_stage" }
        \\  ] }
    );
    defer allocator.free(script);
    const film_a = try rec.file("a.mp4");
    defer allocator.free(film_a);
    const film_b = try rec.file("b.mp4");
    defer allocator.free(film_b);
    const log_a = try rec.file("a.jsonl");
    defer allocator.free(log_a);

    var oa = rec.opts(script, film_a);
    oa.log_path = log_a;
    const sa = studio_recorder.run(allocator, oa) catch |err| {
        std.debug.print("record failed: {s}\n", .{rec.failure.message()});
        return err;
    };
    try std.testing.expectEqual(@as(u64, 7), sa.frames_recorded);
    try std.testing.expectEqual(@as(u64, 3), sa.mcp_calls);
    try std.testing.expectEqual(@as(u64, 1), sa.human_events);
    try rec.expectStageUntouched();

    const sb = try studio_recorder.run(allocator, rec.opts(script, film_b));
    try std.testing.expectEqual(sa.frames_recorded, sb.frames_recorded);
    try std.testing.expectEqualSlices(u8, &(try wsrSha256File(film_a)), &(try wsrSha256File(film_b)));

    // The script's edits went to the private copy: get_stage saw 0.4, the real stage did not change.
    const log_raw = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, log_a, allocator, .limited(1024 * 1024));
    defer allocator.free(log_raw);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, log_raw, "\n"));
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, log_raw, "\"ok\":true"));
    try std.testing.expect(std.mem.find(u8, log_raw, "user_dragging") == null);
    try rec.expectStageUntouched();
    try rec.expectNoLeftovers();
}

test "WS-R: same-frame MCP calls and human gestures run strictly in array order" {
    const allocator = std.testing.allocator;
    var egl_probe = try initEglOrSkip();
    egl_probe.deinit();
    var rec = try WsrRec.init("wsr-order", false);
    defer rec.deinit();

    // Clicking `agent.policy` toggles Inspect, which refuses `act`. Frame 2 lists the edit
    // first, so it must land before the click; frame 4 lists the click (back to Co-direct)
    // first, so the edit after it must succeed; frame 6 clicks into Inspect first, so the
    // edit after it must be refused.
    const script = try rec.writeScript("order.json",
        \\{ "width": 960, "height": 540, "fps": 24, "duration_sec": 0.4,
        \\  "events": [
        \\    { "at_frame": 2, "type": "mcp", "tool": "act", "args": { "action": "set_param", "param": "film.vignette", "value": 0.6 } },
        \\    { "at_frame": 2, "type": "human_click", "target": "agent.policy" },
        \\    { "at_frame": 4, "type": "human_click", "target": "agent.policy" },
        \\    { "at_frame": 4, "type": "mcp", "tool": "act", "args": { "action": "set_param", "param": "film.vignette", "value": 0.4 } },
        \\    { "at_frame": 6, "type": "human_click", "target": "agent.policy" },
        \\    { "at_frame": 6, "type": "mcp", "tool": "act", "expect_error": true, "args": { "action": "set_param", "param": "film.vignette", "value": 0.2 } }
        \\  ] }
    );
    defer allocator.free(script);
    const film = try rec.file("order.mp4");
    defer allocator.free(film);
    const log = try rec.file("order.jsonl");
    defer allocator.free(log);

    var o = rec.opts(script, film);
    o.log_path = log;
    const s = studio_recorder.run(allocator, o) catch |err| {
        std.debug.print("record failed: {s}\n", .{rec.failure.message()});
        return err;
    };
    try std.testing.expectEqual(@as(u64, 3), s.mcp_calls);
    try std.testing.expectEqual(@as(u64, 3), s.human_events);

    const log_raw = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, log, allocator, .limited(1024 * 1024));
    defer allocator.free(log_raw);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, log_raw, "\n"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, log_raw, "\"ok\":true"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, log_raw, "\"ok\":false"));
    try rec.expectStageUntouched();
    try rec.expectNoLeftovers();
}

test "WS-R: a headless MCP server opened on a private stage copy keeps kiln_* edits in that copy" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const preset = stage_mod.makePreset("wsr-private", .macro_reveal);
    var proj = try TestProject.init(&preset);
    defer proj.deinit();
    const priv_dir = try makeShortTestSockDir(allocator, "wsr-priv");
    defer {
        std.Io.Dir.cwd().deleteTree(io, priv_dir) catch {};
        allocator.free(priv_dir);
    }
    const before = try std.Io.Dir.cwd().readFileAlloc(io, proj.stage_path, allocator, .limited(1024 * 1024));
    defer allocator.free(before);
    const priv_stage = try std.Io.Dir.path.join(allocator, &.{ priv_dir, "stage.json" });
    defer allocator.free(priv_stage);
    try safe_fs.writeFileAtomicNoSymlink(priv_stage, before);

    var srv = try mcp_server.McpServer.initWithOptions(allocator, proj.dir_path, .{
        .attach_mode = .headless,
        .socket_dir_override = priv_dir,
        .stage_path = priv_stage,
    });
    defer srv.deinit();
    const focal_before = srv.session.current.lens.focal_length_mm;

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try srv.handleJsonLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"kiln_act\",\"arguments\":{\"action\":\"adjust\",\"target\":\"lens.focal_length\",\"delta\":10.0}}}", &out.writer);
    {
        var p = try expectValidSingleLineRpc(allocator, out.written());
        defer p.deinit();
        try std.testing.expectEqual(false, p.value.object.get("result").?.object.get("isError").?.bool);
    }
    // The edit reached the server's session and the private file, and the project file is untouched.
    try std.testing.expect(srv.session.current.lens.focal_length_mm > focal_before + 1.0);
    const priv_now = try std.Io.Dir.cwd().readFileAlloc(io, priv_stage, allocator, .limited(1024 * 1024));
    defer allocator.free(priv_now);
    try std.testing.expect(!std.mem.eql(u8, before, priv_now));
    const proj_now = try std.Io.Dir.cwd().readFileAlloc(io, proj.stage_path, allocator, .limited(1024 * 1024));
    defer allocator.free(proj_now);
    try std.testing.expectEqualStrings(before, proj_now);
}

test "WS-R: failed MCP steps and expect_error both fail loudly, write the log, and leave the project alone" {
    const allocator = std.testing.allocator;
    var egl_probe = try initEglOrSkip();
    egl_probe.deinit();
    // Scored: its palette cue is labelled "Command Palette" like the screen, giving an ambiguous target.
    var rec = try WsrRec.init("wsr-fail", true);
    defer rec.deinit();
    const film = try rec.file("film.mp4");
    defer allocator.free(film);
    const log = try rec.file("film.jsonl");
    defer allocator.free(log);

    // An existing film at --out, and the log next to it, must survive a failed recording byte-for-byte.
    try safe_fs.writeFileAtomicNoSymlink(film, "OLD FILM");
    try safe_fs.writeFileAtomicNoSymlink(log, "OLD LOG");
    const failed_log = try rec.file("film.failed.jsonl");
    defer allocator.free(failed_log);

    // 1. An edit, then an unknown param: the second call fails the recording at frame 2.
    const failing = try rec.writeScript("failing.json",
        \\{ "width": 960, "height": 540, "fps": 24, "duration_sec": 0.5, "events": [
        \\  { "at_frame": 1, "type": "mcp", "tool": "act", "args": { "action": "set_param", "param": "film.vignette", "value": 0.7 } },
        \\  { "at_frame": 2, "type": "mcp", "tool": "act", "args": { "action": "set_param", "param": "film.no_such_param", "value": 1 } }
        \\] }
    );
    defer allocator.free(failing);
    var o = rec.opts(failing, film);
    o.log_path = log;
    try std.testing.expectError(error.McpCallFailed, studio_recorder.run(allocator, o));
    try rec.expectFailureContains("frame 2: events[1] MCP 'act' returned an error");
    {
        // The calls made so far went to the `.failed` sibling; `--log` still pairs with the old film.
        try std.testing.expectEqualStrings(failed_log, rec.failure.partialLog());
        const log_raw = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, failed_log, allocator, .limited(1024 * 1024));
        defer allocator.free(log_raw);
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, log_raw, "\n"));
        try std.testing.expect(std.mem.find(u8, log_raw, "\"ok\":false") != null);
        const old_log = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, log, allocator, .limited(1024));
        defer allocator.free(old_log);
        try std.testing.expectEqualStrings("OLD LOG", old_log);
    }
    const kept = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, film, allocator, .limited(1024));
    defer allocator.free(kept);
    try std.testing.expectEqualStrings("OLD FILM", kept);
    try rec.expectStageUntouched();
    try rec.expectNoLeftovers();

    // 2. expect_error on a call that succeeds is itself a failure.
    const unexpected = try rec.writeScript("unexpected.json",
        \\{ "width": 960, "height": 540, "fps": 24, "duration_sec": 0.25, "events": [
        \\  { "at_frame": 1, "type": "mcp", "tool": "get_stage", "expect_error": true }
        \\] }
    );
    defer allocator.free(unexpected);
    try std.testing.expectError(error.McpUnexpectedSuccess, studio_recorder.run(allocator, rec.opts(unexpected, film)));
    try rec.expectFailureContains("expected an error");

    // 3. Targets resolve strictly against the live UI: missing, ambiguous, and disabled all fail
    //    before anything is dispatched (no silent fallback to the window center).
    const targets = [_]struct { json: []const u8, err: anyerror, needle: []const u8 }{
        .{ .json = "{ \"width\": 960, \"height\": 540, \"fps\": 24, \"duration_sec\": 0.25, \"events\": [ { \"at_frame\": 1, \"type\": \"human_click\", \"target\": \"no.such.control\" } ] }", .err = error.UnknownTarget, .needle = "was not found" },
        .{ .json = "{ \"width\": 960, \"height\": 540, \"fps\": 24, \"duration_sec\": 0.25, \"events\": [ { \"at_frame\": 1, \"type\": \"human_click\", \"target\": \"Command Palette\" } ] }", .err = error.AmbiguousTarget, .needle = "more than one control" },
        .{ .json = "{ \"width\": 960, \"height\": 540, \"fps\": 24, \"duration_sec\": 0.25, \"events\": [ { \"at_frame\": 1, \"type\": \"human_click\", \"target\": \"history.undo\" } ] }", .err = error.TargetNotUsable, .needle = "is disabled" },
        .{ .json = "{ \"width\": 960, \"height\": 540, \"fps\": 24, \"duration_sec\": 0.25, \"events\": [ { \"at_frame\": 1, \"type\": \"human_wheel\", \"target\": \"no.such.control\", \"dy\": 1 } ] }", .err = error.UnknownTarget, .needle = "human_wheel" },
    };
    for (targets) |t| {
        const sp = try rec.writeScript("target.json", t.json);
        defer allocator.free(sp);
        try std.testing.expectError(t.err, studio_recorder.run(allocator, rec.opts(sp, film)));
        try rec.expectFailureContains(t.needle);
    }

    const kept2 = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, film, allocator, .limited(1024));
    defer allocator.free(kept2);
    try std.testing.expectEqualStrings("OLD FILM", kept2);
    try rec.expectStageUntouched();
    try rec.expectNoLeftovers();
}

test "WS-R: record mode refuses file-writing tools and exports; --audio matches the video length" {
    const allocator = std.testing.allocator;
    var egl_probe = try initEglOrSkip();
    egl_probe.deinit();
    var rec = try WsrRec.init("wsr-refuse", true);
    defer rec.deinit();
    const film = try rec.file("refused.mp4");
    defer allocator.free(film);
    const log = try rec.file("refused.jsonl");
    defer allocator.free(log);

    const script = try rec.writeScript("refused.json",
        \\{ "width": 960, "height": 540, "fps": 24, "duration_sec": 0.5, "audio": true, "events": [
        \\  { "at_frame": 1, "type": "mcp", "tool": "render", "expect_error": true, "args": { "mode": "bounce" } },
        \\  { "at_frame": 1, "type": "mcp", "tool": "verify_cues", "expect_error": true, "args": { "media_path": "x.mp4" } },
        \\  { "at_frame": 2, "type": "mcp", "tool": "snapshot", "expect_error": true, "args": { "png_path": "shot.png" } },
        \\  { "at_frame": 2, "type": "mcp", "tool": "kiln_snapshot", "expect_error": true, "args": { "png": "shot.png" } },
        \\  { "at_frame": 3, "type": "mcp", "tool": "kiln_export_frame", "expect_error": true, "args": { "png": "f.png" } },
        \\  { "at_frame": 3, "type": "mcp", "tool": "kiln_act", "expect_error": true, "args": { "action": "export_start" } },
        \\  { "at_frame": 4, "type": "mcp", "tool": "snapshot" },
        \\  { "at_frame": 4, "type": "mcp", "tool": "kiln_snapshot" },
        \\  { "at_frame": 5, "type": "human_key", "key": "ctrl+e" },
        \\  { "at_frame": 6, "type": "human_key", "key": "enter" }
        \\] }
    );
    defer allocator.free(script);
    var o = rec.opts(script, film);
    o.log_path = log;
    const summary = studio_recorder.run(allocator, o) catch |err| {
        std.debug.print("record failed: {s}\n", .{rec.failure.message()});
        return err;
    };
    try std.testing.expectEqual(@as(u64, 12), summary.frames_recorded);
    try std.testing.expectEqual(@as(u64, 8), summary.mcp_calls);
    {
        const log_raw = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, log, allocator, .limited(4 * 1024 * 1024));
        defer allocator.free(log_raw);
        // Five synthesized refusals (their hint says "refuses <tool>") plus the export_start policy refusal.
        try std.testing.expectEqual(@as(usize, 5), std.mem.count(u8, log_raw, "refuses "));
        try std.testing.expectEqual(@as(usize, 6), std.mem.count(u8, log_raw, "\"expect_error\":true"));
        try std.testing.expectEqual(@as(usize, 6), std.mem.count(u8, log_raw, "\"ok\":false"));
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, log_raw, "\"ok\":true"));
    }
    // No PNG, report, export or `out/` dir appeared anywhere in the project.
    try rec.expectStageUntouched();
    try rec.expectNoLeftovers();
    const shot = try rec.proj.path(&.{"shot.png"});
    defer allocator.free(shot);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, shot, .{}));

    // --audio: the muxed soundtrack is trimmed to the 0.5 s video (the scored stage is 4 s long).
    const probe = std.process.run(allocator, std.testing.io, .{
        .argv = &.{ "ffprobe", "-v", "error", "-show_entries", "stream=codec_type,duration", "-of", "csv=p=0", film },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch |err| return skipIfToolMissing(err);
    defer allocator.free(probe.stdout);
    defer allocator.free(probe.stderr);
    try std.testing.expect(probe.term == .exited and probe.term.exited == 0);
    var video_dur: ?f64 = null;
    var audio_dur: ?f64 = null;
    var lines = std.mem.tokenizeScalar(u8, probe.stdout, '\n');
    while (lines.next()) |line| {
        var cols = std.mem.splitScalar(u8, std.mem.trim(u8, line, " \r"), ',');
        const kind = cols.next() orelse continue;
        const dur = std.fmt.parseFloat(f64, cols.next() orelse continue) catch continue;
        if (std.mem.eql(u8, kind, "video")) video_dur = dur;
        if (std.mem.eql(u8, kind, "audio")) audio_dur = dur;
    }
    try std.testing.expect(video_dur != null and audio_dur != null);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), video_dur.?, 0.01);
    // AAC frames are 1024 samples (21.3 ms at 48 kHz), so allow priming + one frame of rounding.
    try std.testing.expectApproxEqAbs(video_dur.?, audio_dur.?, 0.05);

    // Without expect_error, a refused tool fails the recording with the refusal reason.
    const plain = try rec.writeScript("plain.json",
        \\{ "width": 960, "height": 540, "fps": 24, "duration_sec": 0.25, "events": [
        \\  { "at_frame": 1, "type": "mcp", "tool": "render", "args": { "mode": "still" } }
        \\] }
    );
    defer allocator.free(plain);
    try std.testing.expectError(error.McpCallFailed, studio_recorder.run(allocator, rec.opts(plain, film)));
    try rec.expectFailureContains("\"reason\":\"recording\"");
    try rec.expectStageUntouched();
    try rec.expectNoLeftovers();
}

test "WS-R: SIGINT/SIGTERM (and a doubled SIGTERM) while a stub encoder blocks: bounded exit, child reaped, nothing published or clobbered" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var egl_probe = try initEglOrSkip();
    egl_probe.deinit();

    const Helper = struct {
        /// Waits for the stub encoder to start, edits the REAL stage.json (a concurrent Studio edit),
        /// then signals this process. Never signals if the stub never started (no handler installed).
        fn run(pidfile: []const u8, stage_path: []const u8, edited: []const u8, sig: std.posix.SIG, twice: bool, sent_at: *?safe_fs.Timer) void {
            var waited = safe_fs.Timer.start();
            while (waited.readMs() < 60_000.0) {
                if (std.Io.Dir.cwd().readFileAlloc(std.testing.io, pidfile, std.testing.allocator, .limited(64))) |b| {
                    defer std.testing.allocator.free(b);
                    if (std.mem.endsWith(u8, b, "\n")) break;
                } else |_| {}
                var none: [0]std.c.pollfd = .{};
                _ = std.c.poll(&none, 0, 20);
            } else return;
            safe_fs.writeFileAtomicNoSymlink(stage_path, edited) catch return;
            // Give the recorder time to fill the pipe and block on the non-reading encoder.
            var none: [0]std.c.pollfd = .{};
            _ = std.c.poll(&none, 0, 400);
            sent_at.* = safe_fs.Timer.start();
            _ = std.c.kill(std.c.getpid(), sig);
            if (twice) {
                // The same stop request delivered again shortly after (as `timeout` or a CI
                // cancel does): it must not take the force-quit path.
                _ = std.c.poll(&none, 0, 50);
                _ = std.c.kill(std.c.getpid(), sig);
            }
        }
    };

    for ([_]std.posix.SIG{ .INT, .TERM }) |sig| {
        var rec = try WsrRec.init(if (sig == .INT) "wsr-sigint" else "wsr-sigterm", false);
        defer rec.deinit();

        const pidfile = try rec.file("stub.pid");
        defer allocator.free(pidfile);
        const stub = try rec.file("fake-ffmpeg.sh");
        defer allocator.free(stub);
        const stub_src = try std.fmt.allocPrint(allocator, "#!/bin/sh\necho $$ > '{s}'\nexec sleep 120\n", .{pidfile});
        defer allocator.free(stub_src);
        try safe_fs.writeFileAtomicNoSymlink(stub, stub_src);
        const stub_z = try allocator.dupeSentinel(u8, stub, 0);
        defer allocator.free(stub_z);
        try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(stub_z, 0o755));

        const film = try rec.file("film.mp4");
        defer allocator.free(film);
        try safe_fs.writeFileAtomicNoSymlink(film, "OLD FILM");
        const script = try rec.writeScript("sig.json",
            \\{ "width": 960, "height": 540, "fps": 24, "duration_sec": 2.0, "events": [
            \\  { "at_frame": 1, "type": "mcp", "tool": "act", "args": { "action": "set_param", "param": "film.vignette", "value": 0.9 } }
            \\] }
        );
        defer allocator.free(script);

        const edited = try std.fmt.allocPrint(allocator, "{s}\n", .{rec.stage_before});
        defer allocator.free(edited);

        var before: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, null, &before);

        // SIGTERM arrives twice and runs with `--log` next to an existing film's log.
        const twice = sig == .TERM;
        const log = try rec.file("film.jsonl");
        defer allocator.free(log);
        if (twice) try safe_fs.writeFileAtomicNoSymlink(log, "OLD LOG");

        var sent_at: ?safe_fs.Timer = null;
        const thr = try std.Thread.spawn(.{}, Helper.run, .{ pidfile, rec.proj.stage_path, edited, sig, twice, &sent_at });
        var o = rec.opts(script, film);
        o.ffmpeg_path = stub;
        if (twice) o.log_path = log;
        const result = studio_recorder.run(allocator, o);
        thr.join();
        try std.testing.expect(sent_at != null);
        const exit_ms = sent_at.?.readMs();
        try std.testing.expectError(error.Interrupted, result);
        try std.testing.expectEqual(@as(u8, if (sig == .INT) 130 else 143), studio_recorder.interruptExitCode());
        // Bounded: SIGTERM grace (2 s) plus teardown, nowhere near the stub's 120 s sleep.
        try std.testing.expect(exit_ms < 15_000.0);

        // The previous handler is back.
        var after: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, null, &after);
        try std.testing.expectEqual(before.handler.handler, after.handler.handler);

        // The stub was reaped (signal 0 on a zombie would still succeed).
        const pid_raw = try std.Io.Dir.cwd().readFileAlloc(io, pidfile, allocator, .limited(64));
        defer allocator.free(pid_raw);
        const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, pid_raw, " \n"), 10);
        const kill_rc = std.c.kill(pid, @fromBackingInt(@intCast(0)));
        const kill_errno = std.c.errno(kill_rc);
        try std.testing.expectEqual(@as(c_int, -1), kill_rc);
        try std.testing.expectEqual(std.c.E.SRCH, kill_errno);

        // The existing film is preserved, the concurrent edit to the real stage survives, and no
        // temp file is left anywhere.
        const kept = try std.Io.Dir.cwd().readFileAlloc(io, film, allocator, .limited(1024));
        defer allocator.free(kept);
        try std.testing.expectEqualStrings("OLD FILM", kept);
        const stage_now = try std.Io.Dir.cwd().readFileAlloc(io, rec.proj.stage_path, allocator, .limited(1024 * 1024));
        defer allocator.free(stage_now);
        try std.testing.expectEqualStrings(edited, stage_now);
        if (twice) {
            const old_log = try std.Io.Dir.cwd().readFileAlloc(io, log, allocator, .limited(1024));
            defer allocator.free(old_log);
            try std.testing.expectEqualStrings("OLD LOG", old_log);
            const failed_log = try rec.file("film.failed.jsonl");
            defer allocator.free(failed_log);
            try std.testing.expectEqualStrings(failed_log, rec.failure.partialLog());
            _ = try std.Io.Dir.cwd().statFile(io, failed_log, .{});
        }
        try rec.expectNoLeftovers();
    }
}

// ---- v0.3.0 review fixes: WS-C ----

test "WS-C: audio onset high-passes away sub-bass ripple and finds the tick on the cue" {
    const allocator = std.testing.allocator;
    const sr: f64 = 16000.0; // what `verifyAudioBeat` decodes at
    const win_start: f64 = 1.65;
    const cue_t: f64 = 2.0;
    const n: usize = @intFromFloat(0.7 * sr);
    const samples = try allocator.alloc(f32, n);
    defer allocator.free(samples);

    // 1. Starter-like bed: band-limited A0/A1 drones (36/18 ms periods, longer than the 16 ms RMS
    //    window, so full-band RMS ripples) swelling with a camera ride, plus a 2.5 kHz tick on the cue.
    for (samples, 0..) |*v, idx| {
        const t = win_start + @as(f64, @floatFromInt(idx)) / sr;
        const ride = 0.6 + 0.4 * @sin(2.0 * std.math.pi * 1.3 * t);
        var bass: f64 = 0.0;
        for (1..7) |k| {
            const kf: f64 = @floatFromInt(k);
            bass += 0.45 * @sin(2.0 * std.math.pi * 27.5 * kf * t) / kf;
            if (k <= 3) bass += 0.3 * @sin(2.0 * std.math.pi * 55.0 * kf * t) / kf;
        }
        var x = ride * bass;
        if (t >= cue_t) {
            const dt = t - cue_t;
            x += 0.12 * @exp(-dt / 0.008) * @sin(2.0 * std.math.pi * 2500.0 * dt);
        }
        v.* = @floatCast(x);
    }
    const onset = (try verify_cues.pickAudioOnset(allocator, samples, sr, win_start, cue_t, 0.034)).?;
    try std.testing.expect(onset.found);
    try std.testing.expect(onset.highpassed);
    try std.testing.expectApproxEqAbs(cue_t, onset.t_sec, 0.005);

    // 2. A pure sub kick has nothing above the corner, so the full-band fallback still finds it.
    for (samples, 0..) |*v, idx| {
        const t = win_start + @as(f64, @floatFromInt(idx)) / sr;
        var x: f64 = 0.0;
        if (t >= cue_t) {
            const dt = t - cue_t;
            const env = @min(1.0, dt / 0.010) * @exp(-dt / 0.25);
            x = 0.5 * env * @sin(2.0 * std.math.pi * 45.0 * dt);
        }
        v.* = @floatCast(x);
    }
    const kick = (try verify_cues.pickAudioOnset(allocator, samples, sr, win_start, cue_t, 0.034)).?;
    try std.testing.expect(kick.found);
    try std.testing.expect(!kick.highpassed);
    try std.testing.expectApproxEqAbs(cue_t, kick.t_sec, 0.025);

    // 3. Too short for one analysis window.
    try std.testing.expect((try verify_cues.pickAudioOnset(allocator, samples[0..100], sr, win_start, cue_t, 0.034)) == null);
}

/// Synthetic frame-difference series at 60 fps for frames `first..first+n`: camera motion from
/// `motion` plus a linear 0.2 s crossfade starting at `xf_t` (constant per-interval change).
fn wscDeltas(buf: []f64, first: u64, fps: f64, xf_t: f64, xf_dur: f64, motion: *const fn (f64) f64) void {
    for (buf, 0..) |*d, j| {
        const a = @as(f64, @floatFromInt(first + j)) / fps;
        const b = @as(f64, @floatFromInt(first + j + 1)) / fps;
        const mix_a = std.math.clamp((a - xf_t) / xf_dur, 0.0, 1.0);
        const mix_b = std.math.clamp((b - xf_t) / xf_dur, 0.0, 1.0);
        d.* = motion((a + b) * 0.5) + 0.12 * (mix_b - mix_a);
    }
}

test "WS-C: crossfade centroid stays on the span through camera steps, peaks and smooth motion" {
    const fps: f64 = 60.0;
    const first: u64 = 100; // window starts at 1.667 s
    var deltas: [60]f64 = undefined;
    const expected_center: f64 = 2.1; // 0.2 s crossfade at 2.0 s

    // 1. macro_reveal/cinematic_orbit shape: camera speed steps from slow to peak exactly at the cue
    //    (a `cubic_out` segment starts at the palette keyframe), then decays.
    const step = struct {
        fn f(t: f64) f64 {
            if (t < 2.0) return 0.002;
            const u = @min(1.0, (t - 2.0) / 2.0);
            return 0.02 * (1.0 - u) * (1.0 - u);
        }
    }.f;
    wscDeltas(&deltas, first, fps, 2.0, 0.2, &step);
    const kfs = [_]f64{ 0.0, 2.0, 4.0 };
    const m1 = verify_cues.measureCrossfade(&deltas, first, fps, 2.0, 0.2, &kfs, &.{}).?;
    try std.testing.expectApproxEqAbs(expected_center, m1.center_t_sec, 0.005);
    try std.testing.expect(m1.baseline_post > m1.baseline_pre);

    try std.testing.expectApproxEqAbs(expected_center, m1.expected_center_t_sec, 1e-9);
    try std.testing.expect(!m1.looksLikeHardCut());

    // 2. A camera blip after the span that is weaker than the fade (what the old whole-window
    //    centroid locked onto) neither moves the centroid nor becomes the transition.
    deltas[45] += 0.03;
    const m2 = verify_cues.measureCrossfade(&deltas, first, fps, 2.0, 0.2, &kfs, &.{}).?;
    try std.testing.expectEqual(m1.center_t_sec, m2.center_t_sec);
    try std.testing.expectEqual(@as(i64, 0), m2.shift_frames);

    // 3. focus_rack/hero_tilt shape: smooth motion through the cue, no keyframe in the span.
    const ramp = struct {
        fn f(t: f64) f64 {
            return 0.004 + 0.01 * (t - 1.6);
        }
    }.f;
    wscDeltas(&deltas, first, fps, 2.0, 0.2, &ramp);
    const no_kfs = [_]f64{ 0.0, 4.0 };
    const m3 = verify_cues.measureCrossfade(&deltas, first, fps, 2.0, 0.2, &no_kfs, &.{}).?;
    try std.testing.expectApproxEqAbs(expected_center, m3.center_t_sec, 0.002);

    // 4. Off-grid start (a 24 fps frame grid around 2.05 s) still centres on t + dur/2.
    var d24: [24]f64 = undefined;
    const flat = struct {
        fn f(_: f64) f64 {
            return 0.003;
        }
    }.f;
    wscDeltas(&d24, 40, 24.0, 2.05, 0.2, &flat);
    const m4 = verify_cues.measureCrossfade(&d24, 40, 24.0, 2.05, 0.2, &no_kfs, &.{}).?;
    try std.testing.expectApproxEqAbs(@as(f64, 2.15), m4.center_t_sec, 0.005);

    // 5. No change in the span (missing crossfade) or no data: nothing to measure.
    for (&deltas) |*d| d.* = 0.003;
    try std.testing.expect(verify_cues.measureCrossfade(&deltas, first, fps, 2.0, 0.2, &kfs, &.{}) == null);
    try std.testing.expect(verify_cues.measureCrossfade(deltas[0..0], first, fps, 2.0, 0.2, &kfs, &.{}) == null);
}

fn wscSmooth(t: f64, t0: f64, dur: f64) f64 {
    const u = std.math.clamp((t - t0) / dur, 0.0, 1.0);
    return u * u * (3.0 - 2.0 * u);
}

/// Frame-difference series for frames `first..first+buf.len`: a flat `level` plus a frame-sampled
/// smoothstep crossfade (what `timeline.zig` renders) of total change `amp`.
fn wscSmoothDeltas(buf: []f64, first: u64, fps: f64, xf_t: f64, xf_dur: f64, amp: f64, level: f64) void {
    for (buf, 0..) |*d, j| {
        const f: f64 = @floatFromInt(first + j);
        d.* = level + amp * (wscSmooth((f + 1.0) / fps, xf_t, xf_dur) - wscSmooth(f / fps, xf_t, xf_dur));
    }
}

test "WS-C review: the crossfade verifier measures the transition that actually happened" {
    const fps: f64 = 60.0;
    const first: u64 = 40; // window starts at 0.667 s
    var d: [50]f64 = undefined;
    const no_kfs = [_]f64{};
    const t0: f64 = 1.0;
    const dur: f64 = 0.1; // a 6-frame fade centred on 1.05 s

    // 0. The fade the stage asks for: on time and spread over its frames.
    wscSmoothDeltas(&d, first, fps, t0, dur, 0.1, 0.002);
    const ok = verify_cues.measureCrossfade(&d, first, fps, t0, dur, &no_kfs, &.{}).?;
    try std.testing.expectApproxEqAbs(@as(f64, 1.05), ok.expected_center_t_sec, 1e-9);
    try std.testing.expectApproxEqAbs(ok.expected_center_t_sec, ok.center_t_sec, 1e-6);
    try std.testing.expect(!ok.looksLikeHardCut());

    // 1. A hard cut at frame 63, inside the span and close to the expected time, is not a crossfade.
    @memset(&d, 0.002);
    d[62 - first] += 0.1; // frames 62 -> 63
    const cut = verify_cues.measureCrossfade(&d, first, fps, t0, dur, &no_kfs, &.{}).?;
    try std.testing.expect(cut.looksLikeHardCut());

    // 2. A one-code-value blip on the span plus a real cut 12 frames later: the cut is the
    //    transition, so timing is measured on it instead of on the blip.
    @memset(&d, 0.002);
    d[62 - first] += 0.004;
    d[63 - first] += 0.004;
    d[74 - first] += 0.1;
    const late = verify_cues.measureCrossfade(&d, first, fps, t0, dur, &no_kfs, &.{}).?;
    try std.testing.expectApproxEqAbs(@as(f64, 74.5 / 60.0), late.center_t_sec, 1e-6);
    try std.testing.expect(late.center_t_sec - late.expected_center_t_sec > 0.15);

    // 3. A 4-frame fade three frames late is measured whole (+50 ms), not clipped back to the span.
    const dur4: f64 = 4.0 / 60.0;
    wscSmoothDeltas(&d, first, fps, t0 + 3.0 / 60.0, dur4, 0.1, 0.002);
    const shifted = verify_cues.measureCrossfade(&d, first, fps, t0, dur4, &no_kfs, &.{}).?;
    try std.testing.expectApproxEqAbs(@as(f64, 0.05), shifted.center_t_sec - shifted.expected_center_t_sec, 1e-6);
    try std.testing.expect(!shifted.looksLikeHardCut());

    // 3b. A 0.2 s fade two frames late. Its last interval is tiny, so the on-time placement keeps
    //     the lead inside the hysteresis and clips it, but that costs only ~2 ms of the 33 ms shift.
    var d12: [60]f64 = undefined;
    wscSmoothDeltas(&d12, first, fps, t0 + 2.0 / 60.0, 0.2, 0.1, 0.002);
    const tail = verify_cues.measureCrossfade(&d12, first, fps, t0, 0.2, &no_kfs, &.{}).?;
    try std.testing.expectApproxEqAbs(2.0 / 60.0, tail.center_t_sec - tail.expected_center_t_sec, 0.0025);

    // 4. A one-frame fade at 24 fps changes in exactly one interval. Expected and measured use the
    //    same midpoint convention (no 20.8 ms half-frame gap), and it isn't mistaken for a cut.
    var d24: [24]f64 = undefined;
    wscSmoothDeltas(&d24, 12, 24.0, 1.0, 1.0 / 24.0, 0.1, 0.002);
    const one = verify_cues.measureCrossfade(&d24, 12, 24.0, 1.0, 1.0 / 24.0, &no_kfs, &.{}).?;
    try std.testing.expectApproxEqAbs(1.0 + 0.5 / 24.0, one.expected_center_t_sec, 1e-9);
    try std.testing.expectApproxEqAbs(one.expected_center_t_sec, one.center_t_sec, 1e-6);
    try std.testing.expect(!one.looksLikeHardCut());
}

/// The scored starter's bed: band-limited A0/A1 drones (36/18 ms periods, longer than the 16 ms
/// RMS window) swelling with a camera ride.
fn wscDrone(t: f64) f64 {
    const ride = 0.6 + 0.4 * @sin(2.0 * std.math.pi * 1.3 * t);
    var bass: f64 = 0.0;
    for (1..7) |k| {
        const kf: f64 = @floatFromInt(k);
        bass += 0.45 * @sin(2.0 * std.math.pi * 27.5 * kf * t) / kf;
        if (k <= 3) bass += 0.3 * @sin(2.0 * std.math.pi * 55.0 * kf * t) / kf;
    }
    return ride * bass;
}

fn wscTick(t: f64, at: f64) f64 {
    if (t < at) return 0.0;
    const dt = t - at;
    return 0.12 * @exp(-dt / 0.008) * @sin(2.0 * std.math.pi * 2500.0 * dt);
}

test "WS-C review: audio onsets are measured near the cue, on prominent hits, with a lead-in" {
    const allocator = std.testing.allocator;
    const sr: f64 = 16000.0;
    const tol: f64 = 0.034;
    const win_start: f64 = 1.65;
    const cue_t: f64 = 2.0;
    const samples = try allocator.alloc(f32, @intFromFloat(0.7 * sr));
    defer allocator.free(samples);

    // 1. A 48 Hz kick on the cue and a treble hat 120 ms later. The high-pass only sees the hat,
    //    so the prominent full-band kick is used instead of failing on the hat.
    for (samples, 0..) |*v, idx| {
        const t = win_start + @as(f64, @floatFromInt(idx)) / sr;
        var x: f64 = 0.0;
        if (t >= cue_t) {
            const dt = t - cue_t;
            x += 0.5 * @min(1.0, dt / 0.002) * @exp(-dt / 0.2) * @sin(2.0 * std.math.pi * 48.0 * dt);
        }
        if (t >= cue_t + 0.12) {
            const dt = t - cue_t - 0.12;
            x += 0.15 * @exp(-dt / 0.01) * @sin(2.0 * std.math.pi * 6000.0 * dt);
        }
        v.* = @floatCast(x);
    }
    const kick = (try verify_cues.pickAudioOnset(allocator, samples, sr, win_start, cue_t, tol)).?;
    try std.testing.expect(kick.found and kick.flux >= kick.floor);
    try std.testing.expect(!kick.highpassed);
    try std.testing.expectApproxEqAbs(cue_t, kick.t_sec, 0.015);

    // 2. The drone with the tick 80 ms late: full-band ripple bumps sit near the cue but none is
    //    prominent, so the late tick is reported and the cue fails its tolerance.
    for (samples, 0..) |*v, idx| {
        const t = win_start + @as(f64, @floatFromInt(idx)) / sr;
        v.* = @floatCast(wscDrone(t) + wscTick(t, cue_t + 0.08));
    }
    const late = (try verify_cues.pickAudioOnset(allocator, samples, sr, win_start, cue_t, tol)).?;
    try std.testing.expect(late.found and late.flux >= late.floor);
    try std.testing.expectApproxEqAbs(cue_t + 0.08, late.t_sec, 0.005);

    // 3. The drone with no tick at all: the full-band fallback is consulted (nothing high-passed
    //    lands within tolerance), but no ripple bump next to the cue may stand in for the tick.
    for (samples, 0..) |*v, idx| {
        const t = win_start + @as(f64, @floatFromInt(idx)) / sr;
        v.* = @floatCast(wscDrone(t));
    }
    const none = (try verify_cues.pickAudioOnset(allocator, samples, sr, win_start, cue_t, tol)).?;
    try std.testing.expect(!(none.found and none.flux >= none.floor and @abs(none.t_sec - cue_t) <= tol));

    // 4. A tick at 0.0 s: the decode is clamped at the start, so the window gets a silent lead-in
    //    and the tick is found on the cue. Without it, the tick starts inside the first RMS window.
    const decoded = try allocator.alloc(f32, @intFromFloat(0.35 * sr));
    defer allocator.free(decoded);
    for (decoded, 0..) |*v, idx| v.* = @floatCast(wscTick(@as(f64, @floatFromInt(idx)) / sr, 0.0));
    const bare = (try verify_cues.pickAudioOnset(allocator, decoded, sr, 0.0, 0.0, tol)).?;
    try std.testing.expect(!(bare.found and bare.flux >= bare.floor and @abs(bare.t_sec) <= tol));
    const w0 = try verify_cues.leadInWindow(allocator, decoded, sr, 0.0, -0.35);
    defer allocator.free(w0.samples);
    try std.testing.expectApproxEqAbs(@as(f64, -0.35), w0.start_sec, 1.0 / sr);
    try std.testing.expectEqual(decoded.len * 2, w0.samples.len);
    for (w0.samples[0..decoded.len]) |v| try std.testing.expectEqual(@as(f32, 0.0), v);
    const at0 = (try verify_cues.pickAudioOnset(allocator, w0.samples, sr, w0.start_sec, 0.0, tol)).?;
    try std.testing.expect(at0.found and at0.flux >= at0.floor);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), at0.t_sec, 0.005);

    // 5. The drone already playing at 0.0 s. Silence plays before the film, so the bed really does
    //    start at 0.0 s, and that is where a 0.0 s cue finds it; never before the film.
    const decoded2 = try allocator.alloc(f32, @intFromFloat(0.45 * sr));
    defer allocator.free(decoded2);
    for (decoded2, 0..) |*v, idx| v.* = @floatCast(wscDrone(@as(f64, @floatFromInt(idx)) / sr));
    const w1 = try verify_cues.leadInWindow(allocator, decoded2[0..@intFromFloat(0.35 * sr)], sr, 0.0, -0.35);
    defer allocator.free(w1.samples);
    const bed = (try verify_cues.pickAudioOnset(allocator, w1.samples, sr, w1.start_sec, 0.0, tol)).?;
    try std.testing.expect(bed.found and bed.flux >= bed.floor);
    try std.testing.expect(bed.t_sec >= -0.0025 and bed.t_sec <= tol);
    //    A short tone over the first 20 ms is timed at the film's start, not before it (a mirrored
    //    lead-in put a copy of it at -20 ms and measured -21 ms).
    const burst = try allocator.alloc(f32, @intFromFloat(0.35 * sr));
    defer allocator.free(burst);
    for (burst, 0..) |*v, idx| {
        const t = @as(f64, @floatFromInt(idx)) / sr;
        v.* = if (t < 0.02) @floatCast(0.3 * @sin(2.0 * std.math.pi * 1000.0 * t)) else 0.0;
    }
    const wb = try verify_cues.leadInWindow(allocator, burst, sr, 0.0, -0.35);
    defer allocator.free(wb.samples);
    const tone = (try verify_cues.pickAudioOnset(allocator, wb.samples, sr, wb.start_sec, 0.0, tol)).?;
    try std.testing.expect(tone.found and tone.flux >= tone.floor);
    try std.testing.expect(tone.t_sec >= -0.0025 and tone.t_sec <= 0.005);
    //    And a clear tick 0.1 s in is found on its cue over the same bed.
    for (decoded2, 0..) |*v, idx| {
        const t = @as(f64, @floatFromInt(idx)) / sr;
        v.* += @floatCast(3.0 * wscTick(t, 0.1));
    }
    const w1b = try verify_cues.leadInWindow(allocator, decoded2, sr, 0.0, 0.1 - 0.35);
    defer allocator.free(w1b.samples);
    const at01 = (try verify_cues.pickAudioOnset(allocator, w1b.samples, sr, w1b.start_sec, 0.1, tol)).?;
    try std.testing.expect(at01.found and at01.flux >= at01.floor);
    try std.testing.expectApproxEqAbs(@as(f64, 0.1), at01.t_sec, 0.005);

    // 6. A window that already has its lead-in is copied unchanged.
    const w2 = try verify_cues.leadInWindow(allocator, decoded2, sr, 1.0, 1.0);
    defer allocator.free(w2.samples);
    try std.testing.expectEqual(@as(f64, 1.0), w2.start_sec);
    try std.testing.expectEqualSlices(f32, decoded2, w2.samples);
}

test "WS-C review: frame timing must sit on the 1/fps grid" {
    var pts: [48]f64 = undefined;
    for (&pts, 0..) |*t, k| t.* = @as(f64, @floatFromInt(k)) / 24.0;
    try std.testing.expect(verify_cues.ptsOnFrameGrid(&pts, 24.0));
    try std.testing.expect(verify_cues.ptsOnFrameGrid(pts[0..0], 24.0));
    // B-frame pre-roll on the grid before 0 and an offset start that is a whole number of frames.
    var shifted = pts;
    for (&shifted) |*t| t.* -= 2.0 / 24.0;
    try std.testing.expect(verify_cues.ptsOnFrameGrid(&shifted, 24.0));
    // Six-decimal rounding in ffprobe's output stays well inside the slack.
    var rounded = pts;
    for (&rounded) |*t| t.* = @round(t.* * 1e6) / 1e6;
    try std.testing.expect(verify_cues.ptsOnFrameGrid(&rounded, 24.0));

    // A dropped frame (gap), a duplicated timestamp, half-frame-offset timing, a different rate.
    var gap: [47]f64 = undefined;
    @memcpy(gap[0..10], pts[0..10]);
    @memcpy(gap[10..], pts[11..]);
    try std.testing.expect(!verify_cues.ptsOnFrameGrid(&gap, 24.0));
    var dup = pts;
    dup[11] = dup[10];
    try std.testing.expect(!verify_cues.ptsOnFrameGrid(&dup, 24.0));
    var half = pts;
    for (&half) |*t| t.* += 0.5 / 24.0;
    try std.testing.expect(!verify_cues.ptsOnFrameGrid(&half, 24.0));
    try std.testing.expect(!verify_cues.ptsOnFrameGrid(&pts, 30.0));
    try std.testing.expect(!verify_cues.ptsOnFrameGrid(&pts, 0.0));
}

test "WS-C review: verify-cues fails visual cues on a variable-frame-rate file" {
    const allocator = std.testing.allocator;
    var s = stage_mod.makeScoredPreset("wsc-vfr", .macro_reveal);
    s.meta.fps = 24;
    s.meta.duration_sec = 2.0;
    s.meta.resolution = .{ 640, 360 };
    const states = [_]stage_mod.UiState{
        .{ .id = "idle", .label = "Idle", .t_sec = 0.0, .source = "frames/01.png" },
        .{ .id = "palette", .label = "Palette", .t_sec = 1.0, .source = "frames/02.png", .transition = .{ .type = "cut", .duration_sec = 0.0 } },
    };
    const cues = [_]stage_mod.Cue{
        .{ .id = "cut", .t_sec = 1.0, .kind = "state_cut", .expect = .{ .state_id = "palette", .luma_delta_min = 0.02, .tol_ms = 25.0 } },
    };
    s.states = &states;
    s.cues = &cues;
    var proj = try TestProject.init(&s);
    defer proj.deinit();

    const cfr = try proj.path(&.{ "out", "cfr.mkv" });
    defer allocator.free(cfr);
    const vfr = try proj.path(&.{ "out", "vfr.mkv" });
    defer allocator.free(vfr);
    try safe_fs.ensureDirPath(std.Io.Dir.path.dirname(cfr).?);

    // 1. A hard cut on the cue at a constant 24 fps passes (Matroska keeps the timestamps given).
    const mk = std.process.run(allocator, std.testing.io, .{
        .argv = &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "color=c=0x202020:s=160x90:r=24:d=1", "-f", "lavfi", "-i", "color=c=0xE0E0E0:s=160x90:r=24:d=1", "-filter_complex", "[0:v][1:v]concat=n=2:v=1:a=0,format=yuv420p[v]", "-map", "[v]", "-c:v", "mpeg4", "-q:v", "2", cfr },
    }) catch |err| return skipIfToolMissing(err);
    defer allocator.free(mk.stdout);
    defer allocator.free(mk.stderr);
    try std.testing.expectEqual(@as(u8, 0), mk.term.exited);
    var rep_cfr = try verify_cues.verifyMedia(allocator, &s, cfr);
    defer rep_cfr.deinit(allocator);
    try std.testing.expect(!rep_cfr.stream.nonuniform_timing);
    try std.testing.expect(rep_cfr.ok);

    // 2. The cut three frames late (1.125 s), with three frames dropped just before it inside the
    //    analysis window but every remaining timestamp kept. Counting decoded frames puts the late
    //    cut right back on 1.0 s, so the verifier must refuse to time it.
    const mk2 = try std.process.run(allocator, std.testing.io, .{
        .argv = &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "color=c=0x202020:s=160x90:r=24:d=1.125", "-f", "lavfi", "-i", "color=c=0xE0E0E0:s=160x90:r=24:d=0.875", "-filter_complex", "[0:v][1:v]concat=n=2:v=1:a=0,select='not(between(n\\,20\\,22))',format=yuv420p[v]", "-map", "[v]", "-c:v", "mpeg4", "-q:v", "2", vfr },
    });
    defer allocator.free(mk2.stdout);
    defer allocator.free(mk2.stderr);
    try std.testing.expectEqual(@as(u8, 0), mk2.term.exited);
    var rep_vfr = try verify_cues.verifyMedia(allocator, &s, vfr);
    defer rep_vfr.deinit(allocator);
    try std.testing.expect(rep_vfr.stream.nonuniform_timing);
    try std.testing.expect(!rep_vfr.ok);
    try std.testing.expect(!rep_vfr.cues[0].passed);
    try std.testing.expectEqualStrings("nonuniform_frame_timing", rep_vfr.cues[0].reason);
}

test "WS-C review: a one-frame crossfade is timed on the same convention as its expectation" {
    const allocator = std.testing.allocator;
    var s = stage_mod.makeScoredPreset("wsc-xf1", .macro_reveal);
    s.meta.fps = 24;
    s.meta.duration_sec = 2.0;
    s.meta.resolution = .{ 640, 360 };
    const states = [_]stage_mod.UiState{
        .{ .id = "idle", .label = "Idle", .t_sec = 0.0, .source = "frames/01.png" },
        .{ .id = "palette", .label = "Palette", .t_sec = 1.0, .source = "frames/02.png", .transition = .{ .type = "crossfade", .duration_sec = 1.0 / 24.0 } },
    };
    const cues = [_]stage_mod.Cue{
        .{ .id = "xf", .t_sec = 1.0, .kind = "state_cut", .expect = .{ .state_id = "palette", .luma_delta_min = 0.02, .tol_ms = 10.0 } },
    };
    s.states = &states;
    s.cues = &cues;
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const media = try proj.path(&.{ "out", "xf1.mkv" });
    defer allocator.free(media);
    try safe_fs.ensureDirPath(std.Io.Dir.path.dirname(media).?);

    // What the renderer draws for a one-frame smoothstep at 1.0 s: frame 24 still shows the old
    // state (mix 0) and frame 25 the new one (mix 1), so the only change is frames 24 -> 25.
    const mk = std.process.run(allocator, std.testing.io, .{
        .argv = &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "color=c=0x202020:s=160x90:r=24:d=1.041666667", "-f", "lavfi", "-i", "color=c=0xE0E0E0:s=160x90:r=24:d=0.958333333", "-filter_complex", "[0:v][1:v]concat=n=2:v=1:a=0,format=yuv420p[v]", "-map", "[v]", "-c:v", "mpeg4", "-q:v", "2", media },
    }) catch |err| return skipIfToolMissing(err);
    defer allocator.free(mk.stdout);
    defer allocator.free(mk.stderr);
    try std.testing.expectEqual(@as(u8, 0), mk.term.exited);

    var rep = try verify_cues.verifyMedia(allocator, &s, media);
    defer rep.deinit(allocator);
    try std.testing.expectEqualStrings("ok", rep.cues[0].reason);
    try std.testing.expect(rep.cues[0].passed);
    try std.testing.expectApproxEqAbs(1.0 + 0.5 / 24.0, rep.cues[0].expected_peak_t_sec, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), rep.cues[0].delta_ms.?, 1.0);
}

test "WS-C review: a stale stem WAV beside the media never certifies an audio beat" {
    const allocator = std.testing.allocator;
    var s = stage_mod.makeScoredPreset("wsc-stem", .macro_reveal);
    s.meta.fps = 24;
    s.meta.duration_sec = 2.0;
    s.meta.resolution = .{ 640, 360 };
    const states = [_]stage_mod.UiState{
        .{ .id = "idle", .label = "Idle", .t_sec = 0.0, .source = "frames/01.png" },
    };
    const cues = [_]stage_mod.Cue{
        .{ .id = "tick", .t_sec = 1.0, .kind = "audio_beat", .expect = .{ .stem_id = "ticks", .tol_ms = 34.0 } },
    };
    s.states = &states;
    s.cues = &cues;
    if (s.audio) |*aud| aud.master = null; // no loudness gate on the synthetic mix
    var proj = try TestProject.init(&s);
    defer proj.deinit();

    const media = try proj.path(&.{ "out", "late.mkv" });
    defer allocator.free(media);
    const stem = try proj.path(&.{ "out", "audio", "stems", "ticks.wav" });
    defer allocator.free(stem);
    try safe_fs.ensureDirPath(std.Io.Dir.path.dirname(stem).?);

    // The delivered mix has the tick 100 ms late; the stem WAV left beside it has it on time.
    const tick_late = "aevalsrc=0.5*sin(2*PI*2500*t)*exp(-(t-1.1)/0.008)*gte(t\\,1.1):s=48000:d=2";
    const tick_on = "aevalsrc=0.5*sin(2*PI*2500*t)*exp(-(t-1.0)/0.008)*gte(t\\,1.0):s=48000:d=2";
    const mk = std.process.run(allocator, std.testing.io, .{
        .argv = &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "color=c=0x202020:s=160x90:r=24:d=2", "-f", "lavfi", "-i", tick_late, "-c:v", "mpeg4", "-c:a", "pcm_s16le", "-shortest", media },
    }) catch |err| return skipIfToolMissing(err);
    defer allocator.free(mk.stdout);
    defer allocator.free(mk.stderr);
    try std.testing.expectEqual(@as(u8, 0), mk.term.exited);
    const mk2 = try std.process.run(allocator, std.testing.io, .{
        .argv = &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", tick_on, "-c:a", "pcm_f32le", stem },
    });
    defer allocator.free(mk2.stdout);
    defer allocator.free(mk2.stderr);
    try std.testing.expectEqual(@as(u8, 0), mk2.term.exited);

    var rep = try verify_cues.verifyMedia(allocator, &s, media);
    defer rep.deinit(allocator);
    try std.testing.expect(!rep.ok);
    try std.testing.expect(!rep.cues[0].passed);
    try std.testing.expectEqualStrings("audio_sync_drift_exceeds_tol", rep.cues[0].reason);
    try std.testing.expectApproxEqAbs(@as(f64, 1.1), rep.cues[0].measured_t_sec.?, 0.005);
}

/// Runs one ffmpeg command for a test fixture; a non-zero exit fails the test with its stderr.
fn wscMake(allocator: std.mem.Allocator, argv: []const []const u8) !void {
    const r = try std.process.run(allocator, std.testing.io, .{ .argv = argv });
    defer allocator.free(r.stdout);
    defer allocator.free(r.stderr);
    if (r.term != .exited or r.term.exited != 0) {
        std.debug.print("fixture command failed: {s}\n", .{r.stderr});
        return error.TestUnexpectedResult;
    }
}

/// A 640x360 scored stage at `fps` with the given length, states and cues, and no loudness gate.
fn wscStage(name: []const u8, fps: u32, duration_sec: f64, states: []const stage_mod.UiState, cues: []const stage_mod.Cue) stage_mod.Stage {
    var s = stage_mod.makeScoredPreset(name, .macro_reveal);
    s.meta.fps = fps;
    s.meta.duration_sec = duration_sec;
    s.meta.resolution = .{ 640, 360 };
    s.states = states;
    s.cues = cues;
    if (s.audio) |*aud| aud.master = null;
    return s;
}

test "WS-C review: a flash is not a transition" {
    const allocator = std.testing.allocator;
    const states = [_]stage_mod.UiState{
        .{ .id = "idle", .t_sec = 0.0, .source = "frames/01.png" },
        .{ .id = "fade", .t_sec = 1.0, .source = "frames/02.png", .transition = .{ .type = "crossfade", .duration_sec = 0.4 } },
    };
    const cues = [_]stage_mod.Cue{
        .{ .id = "fade", .t_sec = 1.0, .kind = "state_cut", .expect = .{ .state_id = "fade", .luma_delta_min = 0.02, .tol_ms = 25.0 } },
    };
    var s = wscStage("wsc-flash", 24, 2.0, &states, &cues);
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const media = try proj.path(&.{ "out", "flash.mkv" });
    defer allocator.free(media);
    try safe_fs.ensureDirPath(std.Io.Dir.path.dirname(media).?);

    // 1. One white frame on the fade's centre (1.2 s, frame 29) and nothing else: it sums up like a
    //    fade and sits on the right time, but the picture is unchanged afterwards.
    wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "color=c=0x202020:s=160x90:r=24:d=2,drawbox=x=0:y=0:w=iw:h=ih:color=0xE0E0E0:t=fill:enable='eq(n\\,29)',format=yuv420p", "-c:v", "mpeg4", "-q:v", "2", media }) catch |err| return skipIfToolMissing(err);
    var rep = try verify_cues.verifyMedia(allocator, &s, media);
    defer rep.deinit(allocator);
    try std.testing.expect(!rep.ok);
    try std.testing.expectEqualStrings("flash_where_transition_expected", rep.cues[0].reason);

    // 1b. One frame of fine stripes instead: block means barely move, so only per-pixel evidence
    //     shows the picture came back.
    try wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "color=c=black:s=160x90:r=24:d=2,format=gray,geq=lum='255*pow(if(eq(N\\,29)\\,if(lt(mod(X\\,10)\\,5)\\,0.05\\,0.45)\\,0.2)\\,1/2.4)',format=yuv420p", "-c:v", "mpeg4", "-q:v", "2", media });
    var rep1b = try verify_cues.verifyMedia(allocator, &s, media);
    defer rep1b.deinit(allocator);
    try std.testing.expectEqualStrings("flash_where_transition_expected", rep1b.cues[0].reason);

    // 2. The same flash where a hard cut is expected (frame 24, on the cue).
    const cut_states = [_]stage_mod.UiState{ states[0], .{ .id = "fade", .t_sec = 1.0, .source = "frames/02.png" } };
    s.states = &cut_states;
    try wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "color=c=0x202020:s=160x90:r=24:d=2,drawbox=x=0:y=0:w=iw:h=ih:color=0xE0E0E0:t=fill:enable='eq(n\\,24)',format=yuv420p", "-c:v", "mpeg4", "-q:v", "2", media });
    var rep2 = try verify_cues.verifyMedia(allocator, &s, media);
    defer rep2.deinit(allocator);
    try std.testing.expect(!rep2.ok);
    try std.testing.expectEqualStrings("flash_where_transition_expected", rep2.cues[0].reason);

    // 3. A real cut on the same frame passes.
    try wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "color=c=0x202020:s=160x90:r=24:d=2,drawbox=x=0:y=0:w=iw:h=ih:color=0xE0E0E0:t=fill:enable='gte(n\\,24)',format=yuv420p", "-c:v", "mpeg4", "-q:v", "2", media });
    var rep3 = try verify_cues.verifyMedia(allocator, &s, media);
    defer rep3.deinit(allocator);
    try std.testing.expectEqualStrings("ok", rep3.cues[0].reason);

    // 4. A real fade between two inverse 5 px stripe patterns (smoothstep in linear light, then a
    //    compressive tone curve). Every 10x10 block keeps its mean, so only per-pixel evidence can
    //    tell it from a flash: the picture ends somewhere new.
    s.states = &states;
    const x = "clip((T-1)/0.4\\,0\\,1)";
    const ss = "(" ++ x ++ "*" ++ x ++ "*(3-2*" ++ x ++ "))";
    const light = "(0.01+2*if(lt(mod(X\\,10)\\,5)\\," ++ ss ++ "\\,1-" ++ ss ++ "))";
    const pattern = "color=c=black:s=160x90:r=24:d=2,format=gray,geq=lum='255*pow(" ++ light ++ "/(1+" ++ light ++ ")\\,1/2.4)',format=yuv420p";
    try wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", pattern, "-c:v", "mpeg4", "-q:v", "2", media });
    var rep4 = try verify_cues.verifyMedia(allocator, &s, media);
    defer rep4.deinit(allocator);
    try std.testing.expectEqualStrings("ok", rep4.cues[0].reason);

    // 5. An overshoot: a three-frame fade that jumps well past the new state, then comes partway
    //    back. It keeps over half its per-pixel peak, but its net change is a fraction of its two
    //    big steps.
    const os_states = [_]stage_mod.UiState{ states[0], .{ .id = "fade", .t_sec = 1.0, .source = "frames/02.png", .transition = .{ .type = "crossfade", .duration_sec = 0.125 } } };
    s.states = &os_states;
    try wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "color=c=black:s=160x90:r=24:d=2,format=gray,geq=lum='255*pow(if(lt(N\\,25)\\,.05\\,if(lt(N\\,27)\\,.80\\,.47))\\,1/2.4)',format=yuv420p", "-c:v", "mpeg4", "-q:v", "2", media });
    var rep5 = try verify_cues.verifyMedia(allocator, &s, media);
    defer rep5.deinit(allocator);
    try std.testing.expectEqualStrings("flash_where_transition_expected", rep5.cues[0].reason);
}

test "WS-C review: stream start offsets are part of the timing" {
    const allocator = std.testing.allocator;
    const states = [_]stage_mod.UiState{
        .{ .id = "idle", .t_sec = 0.0, .source = "frames/01.png" },
        .{ .id = "palette", .t_sec = 0.2, .source = "frames/02.png" },
    };
    const cues = [_]stage_mod.Cue{
        .{ .id = "cut", .t_sec = 0.2, .kind = "state_cut", .expect = .{ .state_id = "palette", .luma_delta_min = 0.02, .tol_ms = 25.0 } },
        .{ .id = "tick", .t_sec = 0.2, .kind = "audio_beat", .expect = .{ .tol_ms = 34.0 } },
    };
    var s = wscStage("wsc-offset", 30, 2.0, &states, &cues);
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const video = try proj.path(&.{ "out", "v.mkv" });
    defer allocator.free(video);
    const on_time = try proj.path(&.{ "out", "on.mkv" });
    defer allocator.free(on_time);
    const v_late = try proj.path(&.{ "out", "vlate.mkv" });
    defer allocator.free(v_late);
    const a_late = try proj.path(&.{ "out", "alate.mkv" });
    defer allocator.free(a_late);
    try safe_fs.ensureDirPath(std.Io.Dir.path.dirname(video).?);

    // The cut on frame 6 (0.2 s at 30 fps) and a tick at 0.2 s, both on time in their streams.
    wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "color=c=0x202020:s=160x90:r=30:d=2,drawbox=x=0:y=0:w=iw:h=ih:color=0xE0E0E0:t=fill:enable='gte(n\\,6)',format=yuv420p", "-c:v", "mpeg4", "-q:v", "2", video }) catch |err| return skipIfToolMissing(err);
    const tick = "aevalsrc=0.5*sin(2*PI*2500*t)*exp(-(t-0.2)/0.008)*gte(t\\,0.2):s=48000:d=2";

    // 1. Both streams from 0.0 s: everything passes.
    try wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-i", video, "-f", "lavfi", "-i", tick, "-map", "0:v", "-map", "1:a", "-c:v", "copy", "-c:a", "pcm_s16le", on_time });
    var rep = try verify_cues.verifyMedia(allocator, &s, on_time);
    defer rep.deinit(allocator);
    try std.testing.expectEqualStrings("ok", rep.cues[0].reason);
    try std.testing.expectEqualStrings("ok", rep.cues[1].reason);
    try std.testing.expect(rep.ok);

    // 2. The video stream starts 0.2 s (6 frames) after the audio: the picture plays 200 ms late.
    //    The analysis window starts at 0.0 s, before the video does, so counting decoded frames
    //    from the window start would put the cut right back on 0.2 s.
    try wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-itsoffset", "0.2", "-i", video, "-f", "lavfi", "-i", tick, "-map", "0:v", "-map", "1:a", "-c:v", "copy", "-c:a", "pcm_s16le", v_late });
    var rep_v = try verify_cues.verifyMedia(allocator, &s, v_late);
    defer rep_v.deinit(allocator);
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), rep_v.stream.video_start_sec, 1e-6);
    try std.testing.expect(!rep_v.stream.nonuniform_timing);
    try std.testing.expectEqualStrings("timing_out_of_tolerance", rep_v.cues[0].reason);
    try std.testing.expectApproxEqAbs(@as(f64, 0.4), rep_v.cues[0].measured_t_sec.?, 1e-6);
    //    The tick is still on time. (Seeking this Matroska file to 0.0 s lands on the delayed first
    //    keyframe and drops the audio before it, so a window at the start decodes without a seek.)
    try std.testing.expectEqualStrings("ok", rep_v.cues[1].reason);
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), rep_v.cues[1].measured_t_sec.?, 0.005);

    // 3. The audio stream starts 0.1 s after the video: the tick plays at 0.3 s.
    try wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-i", video, "-itsoffset", "0.1", "-f", "lavfi", "-i", tick, "-map", "0:v", "-map", "1:a", "-c:v", "copy", "-c:a", "pcm_s16le", a_late });
    var rep_a = try verify_cues.verifyMedia(allocator, &s, a_late);
    defer rep_a.deinit(allocator);
    try std.testing.expectApproxEqAbs(@as(f64, 0.1), rep_a.stream.audio_start_sec, 1e-6);
    try std.testing.expectEqualStrings("ok", rep_a.cues[0].reason);
    try std.testing.expectEqualStrings("audio_sync_drift_exceeds_tol", rep_a.cues[1].reason);
    try std.testing.expectApproxEqAbs(@as(f64, 0.3), rep_a.cues[1].measured_t_sec.?, 0.005);
}

test "WS-C review: a neighbouring transition never stands in for a cue's own" {
    const allocator = std.testing.allocator;
    // A weak fade at 0.85 s runs straight into a strong one at 1.12 s (adjacent frame spans at
    // 24 fps); then a weak cut at 1.625 s and a strong one at 1.875 s (frames 39 and 45), inside
    // each other's windows.
    const states = [_]stage_mod.UiState{
        .{ .id = "idle", .t_sec = 0.0, .source = "frames/01.png" },
        .{ .id = "a", .t_sec = 0.85, .source = "frames/02.png", .transition = .{ .type = "crossfade", .duration_sec = 0.2 } },
        .{ .id = "b", .t_sec = 1.12, .source = "frames/01.png", .transition = .{ .type = "crossfade", .duration_sec = 0.2 } },
        .{ .id = "c", .t_sec = 1.625, .source = "frames/02.png" },
        .{ .id = "d", .t_sec = 1.875, .source = "frames/01.png" },
    };
    const cues = [_]stage_mod.Cue{
        .{ .id = "a", .t_sec = 0.85, .kind = "state_cut", .expect = .{ .state_id = "a", .luma_delta_min = 0.02, .tol_ms = 20.0 } },
        .{ .id = "b", .t_sec = 1.12, .kind = "state_cut", .expect = .{ .state_id = "b", .luma_delta_min = 0.02, .tol_ms = 20.0 } },
        .{ .id = "c", .t_sec = 1.625, .kind = "state_cut", .expect = .{ .state_id = "c", .luma_delta_min = 0.02, .tol_ms = 20.0 } },
        .{ .id = "d", .t_sec = 1.875, .kind = "state_cut", .expect = .{ .state_id = "d", .luma_delta_min = 0.02, .tol_ms = 20.0 } },
    };
    var s = wscStage("wsc-neighbours", 24, 2.5, &states, &cues);
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const media = try proj.path(&.{ "out", "n.mkv" });
    defer allocator.free(media);
    try safe_fs.ensureDirPath(std.Io.Dir.path.dirname(media).?);

    // Linear-light levels with the renderer's smoothstep, encoded to 8-bit gray.
    const ss_a = "(clip((T-0.85)/0.2\\,0\\,1)*clip((T-0.85)/0.2\\,0\\,1)*(3-2*clip((T-0.85)/0.2\\,0\\,1)))";
    const ss_b = "(clip((T-1.12)/0.2\\,0\\,1)*clip((T-1.12)/0.2\\,0\\,1)*(3-2*clip((T-1.12)/0.2\\,0\\,1)))";
    const vf = try std.fmt.allocPrint(allocator, "color=c=black:s=160x90:r=24:d=2.5,format=gray,geq=lum='255*pow(0.02+0.04*{s}+0.4*{s}+0.03*gte(T\\,1.625)+0.2*gte(T\\,1.875)\\,1/2.4)',format=yuv420p", .{ ss_a, ss_b });
    defer allocator.free(vf);
    wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", vf, "-c:v", "mpeg4", "-q:v", "2", media }) catch |err| return skipIfToolMissing(err);

    var rep = try verify_cues.verifyMedia(allocator, &s, media);
    defer rep.deinit(allocator);
    for (rep.cues) |c| {
        if (!c.passed) std.debug.print("cue {s}: {s} delta_ms={?d}\n", .{ c.id, c.reason, c.delta_ms });
        try std.testing.expectEqualStrings("ok", c.reason);
    }
    try std.testing.expect(rep.ok);
}

test "WS-C review: a held last frame keeps the nominal frame grid" {
    const allocator = std.testing.allocator;
    const states = [_]stage_mod.UiState{
        .{ .id = "idle", .t_sec = 0.0, .source = "frames/01.png" },
        .{ .id = "palette", .t_sec = 1.0, .source = "frames/02.png" },
    };
    const cues = [_]stage_mod.Cue{
        .{ .id = "cut", .t_sec = 1.0, .kind = "state_cut", .expect = .{ .state_id = "palette", .luma_delta_min = 0.02, .tol_ms = 25.0 } },
    };
    var s = wscStage("wsc-tail", 24, 5.0, &states, &cues);
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const plain = try proj.path(&.{ "out", "plain.mov" });
    defer allocator.free(plain);
    const held = try proj.path(&.{ "out", "held.mov" });
    defer allocator.free(held);
    try safe_fs.ensureDirPath(std.Io.Dir.path.dirname(plain).?);

    // The last packet held for five frames (as a tail hold would): every frame start is unchanged,
    // but the averaged rate drops to 720/31 (about 23.2), more than half a frame per second off.
    // The packets still sit on the stage's 24 fps cadence, so that is the grid.
    wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "color=c=0x202020:s=160x90:r=24:d=5,drawbox=x=0:y=0:w=iw:h=ih:color=0xE0E0E0:t=fill:enable='gte(n\\,24)',format=yuv420p", "-c:v", "mpeg4", "-q:v", "2", plain }) catch |err| return skipIfToolMissing(err);
    try wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-i", plain, "-c", "copy", "-bsf:v", "setts=duration=if(eq(N\\,119)\\,DURATION*5\\,DURATION)", held });
    var rep = try verify_cues.verifyMedia(allocator, &s, held);
    defer rep.deinit(allocator);
    try std.testing.expect(@abs(rep.stream.fps - 24.0) > 0.5);
    try std.testing.expect(!rep.stream.fps_mismatch);
    try std.testing.expect(!rep.stream.nonuniform_timing);
    try std.testing.expectEqualStrings("ok", rep.cues[0].reason);
    try std.testing.expect(rep.ok);
}

test "WS-C review: a transition too long to decode is refused, not attempted" {
    const allocator = std.testing.allocator;
    // 200 s of fade at 24 fps needs ~4,800 analysis frames, more than the 64 MiB decode limit.
    const states = [_]stage_mod.UiState{
        .{ .id = "idle", .t_sec = 0.0, .source = "frames/01.png" },
        .{ .id = "slow", .t_sec = 1.0, .source = "frames/02.png", .transition = .{ .type = "crossfade", .duration_sec = 200.0 } },
    };
    const cues = [_]stage_mod.Cue{
        .{ .id = "slow", .t_sec = 1.0, .kind = "state_cut", .expect = .{ .state_id = "slow" } },
    };
    var s = wscStage("wsc-long", 24, 2.0, &states, &cues);
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const media = try proj.path(&.{ "out", "long.mkv" });
    defer allocator.free(media);
    try safe_fs.ensureDirPath(std.Io.Dir.path.dirname(media).?);
    wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "color=c=0x202020:s=160x90:r=24:d=2,format=yuv420p", "-c:v", "mpeg4", "-q:v", "2", media }) catch |err| return skipIfToolMissing(err);
    var rep = try verify_cues.verifyMedia(allocator, &s, media);
    defer rep.deinit(allocator);
    try std.testing.expect(!rep.ok);
    try std.testing.expectEqualStrings("transition_too_long_to_verify", rep.cues[0].reason);
}

test "WS-C review: only neighbouring transitions the film shows are set aside" {
    const allocator = std.testing.allocator;
    var proj = try TestProject.init(null);
    defer proj.deinit();
    const media = try proj.path(&.{ "out", "m.mkv" });
    defer allocator.free(media);
    try safe_fs.ensureDirPath(std.Io.Dir.path.dirname(media).?);

    // 1. A cut at 1.0 s and a fade planned at 1.2 s. The film shows a small step on the cut and the
    //    big change as a hard cut at 1.25 s (frame 30). That is not the planned fade, so its frames
    //    are not set aside and the cut is timed on the big change.
    {
        const states = [_]stage_mod.UiState{
            .{ .id = "idle", .t_sec = 0.0, .source = "frames/01.png" },
            .{ .id = "cut", .t_sec = 1.0, .source = "frames/02.png" },
            .{ .id = "next", .t_sec = 1.2, .source = "frames/01.png", .transition = .{ .type = "crossfade", .duration_sec = 0.2 } },
        };
        const cues = [_]stage_mod.Cue{
            .{ .id = "cut", .t_sec = 1.0, .kind = "state_cut", .expect = .{ .state_id = "cut", .luma_delta_min = 0.01, .tol_ms = 20.0 } },
        };
        var s = wscStage("wsc-masked", 24, 2.0, &states, &cues);
        wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "color=c=black:s=160x90:r=24:d=2,format=gray,geq=lum='32+20*gte(N\\,24)+175*gte(N\\,30)',format=yuv420p", "-c:v", "mpeg4", "-q:v", "2", media }) catch |err| return skipIfToolMissing(err);
        var rep = try verify_cues.verifyMedia(allocator, &s, media);
        defer rep.deinit(allocator);
        try std.testing.expectEqualStrings("timing_out_of_tolerance", rep.cues[0].reason);
        try std.testing.expectApproxEqAbs(@as(f64, 1.25), rep.cues[0].measured_t_sec.?, 1e-6);
    }

    // 2. Two fades one frame apart, and the film shows only the second. The first is still owed its
    //    own change (the renderer would step to it before the second fade starts): the second fade
    //    stands in for neither.
    {
        const t2 = 1.0 + 1.0 / 24.0;
        const states = [_]stage_mod.UiState{
            .{ .id = "idle", .t_sec = 0.0, .source = "frames/01.png" },
            .{ .id = "missing", .t_sec = 1.0, .source = "frames/02.png", .transition = .{ .type = "crossfade", .duration_sec = 0.4 } },
            .{ .id = "only", .t_sec = t2, .source = "frames/01.png", .transition = .{ .type = "crossfade", .duration_sec = 0.4 } },
        };
        const cues = [_]stage_mod.Cue{
            .{ .id = "missing", .t_sec = 1.0, .kind = "state_cut", .expect = .{ .state_id = "missing", .luma_delta_min = 0.01, .tol_ms = 55.0 } },
            .{ .id = "only", .t_sec = t2, .kind = "state_cut", .expect = .{ .state_id = "only", .luma_delta_min = 0.01, .tol_ms = 55.0 } },
        };
        var s = wscStage("wsc-steal", 24, 2.0, &states, &cues);
        const xx = "clip((T-25/24)/0.4\\,0\\,1)";
        const vf = "color=c=black:s=160x90:r=24:d=2,format=gray,geq=lum='255*pow(0.02+0.6*" ++ xx ++ "*" ++ xx ++ "*(3-2*" ++ xx ++ ")\\,1/2.4)',format=yuv420p";
        try wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", vf, "-c:v", "mpeg4", "-q:v", "2", media });
        var rep = try verify_cues.verifyMedia(allocator, &s, media);
        defer rep.deinit(allocator);
        try std.testing.expect(!rep.cues[0].passed);
        try std.testing.expectEqualStrings("crossfade_not_found_near_cue", rep.cues[0].reason);
        try std.testing.expectEqualStrings("ok", rep.cues[1].reason);
    }

    // 3. A fade on time, then a fade planned at 1.6 s that the film shows as a hard cut at 1.71 s
    //    (frame 41). That neighbour didn't happen as drawn, so it isn't set aside, but it lies past
    //    the cue's own window: the much stronger cut is decoded (to judge the neighbour) and still
    //    never taken for the cue's fade.
    {
        const states = [_]stage_mod.UiState{
            .{ .id = "idle", .t_sec = 0.0, .source = "frames/01.png" },
            .{ .id = "fade", .t_sec = 1.0, .source = "frames/02.png", .transition = .{ .type = "crossfade", .duration_sec = 0.2 } },
            .{ .id = "next", .t_sec = 1.6, .source = "frames/01.png", .transition = .{ .type = "crossfade", .duration_sec = 0.4 } },
        };
        const cues = [_]stage_mod.Cue{
            .{ .id = "fade", .t_sec = 1.0, .kind = "state_cut", .expect = .{ .state_id = "fade", .luma_delta_min = 0.01, .tol_ms = 20.0 } },
        };
        var s = wscStage("wsc-window", 24, 2.5, &states, &cues);
        const xx = "clip((T-1)/0.2\\,0\\,1)";
        const vf = "color=c=black:s=160x90:r=24:d=2.5,format=gray,geq=lum='255*pow(0.02+0.1*" ++ xx ++ "*" ++ xx ++ "*(3-2*" ++ xx ++ ")+0.5*gte(N\\,41)\\,1/2.4)',format=yuv420p";
        try wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", vf, "-c:v", "mpeg4", "-q:v", "2", media });
        var rep = try verify_cues.verifyMedia(allocator, &s, media);
        defer rep.deinit(allocator);
        try std.testing.expectEqualStrings("ok", rep.cues[0].reason);
    }

    // 4. A weak cut at 1.0 s, a fade at 1.2 s exactly as drawn, and a big unplanned step at 1.54 s
    //    (frame 37, camera-like: no state). The fade is judged where it was drawn, so the step just
    //    past it can't talk it out of having happened, and its frames stay set aside from the cut.
    {
        const states = [_]stage_mod.UiState{
            .{ .id = "idle", .t_sec = 0.0, .source = "frames/01.png" },
            .{ .id = "cut", .t_sec = 1.0, .source = "frames/02.png" },
            .{ .id = "next", .t_sec = 1.2, .source = "frames/01.png", .transition = .{ .type = "crossfade", .duration_sec = 0.2 } },
        };
        const cues = [_]stage_mod.Cue{
            .{ .id = "cut", .t_sec = 1.0, .kind = "state_cut", .expect = .{ .state_id = "cut", .luma_delta_min = 0.01, .tol_ms = 20.0 } },
        };
        var s = wscStage("wsc-in-place", 24, 2.5, &states, &cues);
        const xx = "clip((T-1.2)/0.2\\,0\\,1)";
        const vf = "color=c=black:s=160x90:r=24:d=2.5,format=gray,geq=lum='255*pow(0.02+0.03*gte(N\\,24)+0.15*" ++ xx ++ "*" ++ xx ++ "*(3-2*" ++ xx ++ ")+0.4*gte(N\\,37)\\,1/2.4)',format=yuv420p";
        try wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", vf, "-c:v", "mpeg4", "-q:v", "2", media });
        var rep = try verify_cues.verifyMedia(allocator, &s, media);
        defer rep.deinit(allocator);
        try std.testing.expectEqualStrings("ok", rep.cues[0].reason);
    }

    // 5. A neighbour with an absurd fade length (1e20 s) is clamped, not a panic.
    {
        const states = [_]stage_mod.UiState{
            .{ .id = "idle", .t_sec = 0.0, .source = "frames/01.png" },
            .{ .id = "cut", .t_sec = 1.0, .source = "frames/02.png" },
            .{ .id = "huge", .t_sec = 2.0, .source = "frames/01.png", .transition = .{ .type = "crossfade", .duration_sec = 1e20 } },
        };
        const cues = [_]stage_mod.Cue{
            .{ .id = "cut", .t_sec = 1.0, .kind = "state_cut", .expect = .{ .state_id = "cut", .luma_delta_min = 0.01, .tol_ms = 20.0 } },
        };
        var s = wscStage("wsc-huge", 24, 3.0, &states, &cues);
        try wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "color=c=black:s=160x90:r=24:d=3,format=gray,geq=lum='32+175*gte(N\\,24)',format=yuv420p", "-c:v", "mpeg4", "-q:v", "2", media });
        var rep = try verify_cues.verifyMedia(allocator, &s, media);
        defer rep.deinit(allocator);
        try std.testing.expectEqualStrings("ok", rep.cues[0].reason);
    }
}

test "WS-C review: a fade cut short by the next state is checked as the renderer draws it" {
    const allocator = std.testing.allocator;
    var proj = try TestProject.init(null);
    defer proj.deinit();
    const media = try proj.path(&.{ "out", "i.mkv" });
    defer allocator.free(media);
    try safe_fs.ensureDirPath(std.Io.Dir.path.dirname(media).?);

    // 1. A 1.1 s fade from 0.5 s, cut off by a cut at 1.0 s (frame 24) about 40% of the way in.
    //    The fade is judged on the part that was drawn and the cut on its own step.
    const states = [_]stage_mod.UiState{
        .{ .id = "idle", .t_sec = 0.0, .source = "frames/01.png" },
        .{ .id = "fade", .t_sec = 0.5, .source = "frames/02.png", .transition = .{ .type = "crossfade", .duration_sec = 1.1 } },
        .{ .id = "cut", .t_sec = 1.0, .source = "frames/01.png" },
    };
    const cues = [_]stage_mod.Cue{
        .{ .id = "fade", .t_sec = 0.5, .kind = "state_cut", .expect = .{ .state_id = "fade", .luma_delta_min = 0.01, .tol_ms = 20.0 } },
        .{ .id = "cut", .t_sec = 1.0, .kind = "state_cut", .expect = .{ .state_id = "cut", .luma_delta_min = 0.01, .tol_ms = 20.0 } },
    };
    var s = wscStage("wsc-interrupted", 24, 2.0, &states, &cues);
    const xx = "clip((T-0.5)/1.1\\,0\\,1)";
    const vf = "color=c=black:s=160x90:r=24:d=2,format=gray,geq=lum='255*pow(if(lt(T\\,1)\\,0.02+0.3*" ++ xx ++ "*" ++ xx ++ "*(3-2*" ++ xx ++ ")\\,0.5)\\,1/2.4)',format=yuv420p";
    wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", vf, "-c:v", "mpeg4", "-q:v", "2", media }) catch |err| return skipIfToolMissing(err);
    var rep = try verify_cues.verifyMedia(allocator, &s, media);
    defer rep.deinit(allocator);
    for (rep.cues) |c| {
        if (!c.passed) std.debug.print("cue {s}: {s} delta_ms={?d}\n", .{ c.id, c.reason, c.delta_ms });
        try std.testing.expectEqualStrings("ok", c.reason);
    }
    //    The same film with a fade also planned at 1.0 s, before the cut: the cut hides it, and the
    //    first fade still ends where the cut starts, not where the hidden fade would have.
    const hm_states = [_]stage_mod.UiState{
        states[0],
        states[1],
        .{ .id = "hidden", .t_sec = 1.0, .source = "frames/02.png", .transition = .{ .type = "crossfade", .duration_sec = 0.4 } },
        states[2],
    };
    s.states = &hm_states;
    var rep_hm = try verify_cues.verifyMedia(allocator, &s, media);
    defer rep_hm.deinit(allocator);
    for (rep_hm.cues) |c| {
        if (!c.passed) std.debug.print("hidden-middle cue {s}: {s} delta_ms={?d}\n", .{ c.id, c.reason, c.delta_ms });
        try std.testing.expectEqualStrings("ok", c.reason);
    }

    // 2. The same fade cut short by a 0.4 s fade instead, on frame 24 and between frames 24 and 25.
    //    The second fade starts from the first at full, so the first jumps the rest of the way into
    //    the second's first frame: that step is part of the first fade as drawn, even when the
    //    second fade's own first step shares the interval.
    for ([_]f64{ 1.0, 1.02 }) |t_next| {
        const ff_states = [_]stage_mod.UiState{
            states[0],
            states[1],
            .{ .id = "next", .t_sec = t_next, .source = "frames/01.png", .transition = .{ .type = "crossfade", .duration_sec = 0.4 } },
        };
        const ff_cues = [_]stage_mod.Cue{
            cues[0],
            .{ .id = "next", .t_sec = t_next, .kind = "state_cut", .expect = .{ .state_id = "next", .luma_delta_min = 0.01, .tol_ms = 20.0 } },
        };
        s.states = &ff_states;
        s.cues = &ff_cues;
        const yy = try std.fmt.allocPrint(allocator, "clip((T-{d})/0.4\\,0\\,1)", .{t_next});
        defer allocator.free(yy);
        const ff_vf = try std.fmt.allocPrint(allocator, "color=c=black:s=160x90:r=24:d=2,format=gray,geq=lum='255*pow(if(lt(T\\,{d})\\,0.02+0.3*" ++ xx ++ "*" ++ xx ++ "*(3-2*" ++ xx ++ ")\\,0.32+0.4*{s}*{s}*(3-2*{s}))\\,1/2.4)',format=yuv420p", .{ t_next, yy, yy, yy });
        defer allocator.free(ff_vf);
        try wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", ff_vf, "-c:v", "mpeg4", "-q:v", "2", media });
        var rep_ff = try verify_cues.verifyMedia(allocator, &s, media);
        defer rep_ff.deinit(allocator);
        for (rep_ff.cues) |c| {
            if (!c.passed) std.debug.print("fade-fade at {d}: cue {s}: {s} delta_ms={?d}\n", .{ t_next, c.id, c.reason, c.delta_ms });
            try std.testing.expectEqualStrings("ok", c.reason);
        }
    }

    // 3. Two cuts 20 ms apart land on the same frame: the first is never on screen, and the report
    //    says so instead of timing the second cut against it.
    const hidden_states = [_]stage_mod.UiState{
        .{ .id = "idle", .t_sec = 0.0, .source = "frames/01.png" },
        .{ .id = "blink", .t_sec = 1.01, .source = "frames/02.png" },
        .{ .id = "after", .t_sec = 1.03, .source = "frames/01.png" },
    };
    const hidden_cues = [_]stage_mod.Cue{
        .{ .id = "blink", .t_sec = 1.01, .kind = "state_cut", .expect = .{ .state_id = "blink", .luma_delta_min = 0.01, .tol_ms = 20.0 } },
    };
    s.states = &hidden_states;
    s.cues = &hidden_cues;
    var rep2 = try verify_cues.verifyMedia(allocator, &s, media);
    defer rep2.deinit(allocator);
    try std.testing.expect(!rep2.ok);
    try std.testing.expectEqualStrings("state_hidden_by_next_state", rep2.cues[0].reason);
}

test "WS-C review: a rendered fade cut short by a cut passes verify-cues" {
    const allocator = std.testing.allocator;
    var egl_probe = try initEglOrSkip();
    egl_probe.deinit();
    if (!(try hasFfmpegEncoder(allocator, "libx264"))) {
        if (strictIntegration()) return error.MissingLibx264Encoder;
        return error.SkipZigTest;
    }
    // The renderer's own drawing of an interrupted fade: a fade to the light frame from 0.5 s for
    // 1.1 s, and a cut back to the dark one at 1.0 s that ends it early.
    var s = stage_mod.makeScoredPreset("wsc-render-interrupted", .macro_reveal);
    s.meta.fps = 24;
    s.meta.duration_sec = 2.0;
    s.meta.resolution = .{ 640, 360 };
    const states = [_]stage_mod.UiState{
        .{ .id = "idle", .t_sec = 0.0, .source = "frames/01.png" },
        .{ .id = "fade", .t_sec = 0.5, .source = "frames/02.png", .transition = .{ .type = "crossfade", .duration_sec = 1.1 } },
        .{ .id = "cut", .t_sec = 1.0, .source = "frames/01.png" },
    };
    const kfs = [_]stage_mod.Keyframe{
        .{ .id = "k0", .t_sec = 0.0, .camera = .{ .position = .{ 0.0, 0.0, 1.4 }, .target = .{ 0.0, 0.0, 0.0 } } },
        .{ .id = "k1", .t_sec = 2.0, .camera = .{ .position = .{ 0.0, 0.0, 1.4 }, .target = .{ 0.0, 0.0, 0.0 } } },
    };
    const cues = [_]stage_mod.Cue{
        .{ .id = "fade", .t_sec = 0.5, .kind = "state_cut", .expect = .{ .state_id = "fade", .luma_delta_min = 0.01, .tol_ms = 34.0 } },
        .{ .id = "cut", .t_sec = 1.0, .kind = "state_cut", .expect = .{ .state_id = "cut", .luma_delta_min = 0.01, .tol_ms = 34.0 } },
    };
    s.states = &states;
    s.keyframes = &kfs;
    s.cues = &cues;
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const frames_dir = try proj.path(&.{"frames"});
    defer allocator.free(frames_dir);
    try safe_fs.ensureDirPath(frames_dir);
    const f1 = try proj.path(&.{ "frames", "01.png" });
    defer allocator.free(f1);
    const f2 = try proj.path(&.{ "frames", "02.png" });
    defer allocator.free(f2);
    try writeSolidTestPng(allocator, f1, 256, 144, .{ 20, 26, 36, 255 });
    try writeSolidTestPng(allocator, f2, 256, 144, .{ 232, 238, 248, 255 });
    const out = try proj.path(&.{ "out", "interrupted.mp4" });
    defer allocator.free(out);
    _ = try render_4k.run(allocator, .{ .project_dir = proj.dir_path, .out_path = out, .width = 256, .height = 144, .dof_taps = 8, .codec = .h264 });
    var rep = try verify_cues.verifyMedia(allocator, &s, out);
    defer rep.deinit(allocator);
    for (rep.cues) |c| {
        if (!c.passed) std.debug.print("cue {s}: {s} delta_ms={?d}\n", .{ c.id, c.reason, c.delta_ms });
        try std.testing.expectEqualStrings("ok", c.reason);
    }
}

test "WS-C review: frame times come from the delivered timestamps" {
    const allocator = std.testing.allocator;
    // A 60 fps cut on frame 60 with a 1 ms tolerance, in a file whose video starts 3 ms late:
    // the cut is shown at 1.003 s, not on frame 60's nominal 1.000 s.
    const states = [_]stage_mod.UiState{
        .{ .id = "idle", .t_sec = 0.0, .source = "frames/01.png" },
        .{ .id = "cut", .t_sec = 1.0, .source = "frames/02.png" },
    };
    const cues = [_]stage_mod.Cue{
        .{ .id = "cut", .t_sec = 1.0, .kind = "state_cut", .expect = .{ .state_id = "cut", .luma_delta_min = 0.01, .tol_ms = 1.0 } },
    };
    var s = wscStage("wsc-subframe", 60, 2.0, &states, &cues);
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const video = try proj.path(&.{ "out", "v.mkv" });
    defer allocator.free(video);
    const late = try proj.path(&.{ "out", "late.mkv" });
    defer allocator.free(late);
    try safe_fs.ensureDirPath(std.Io.Dir.path.dirname(video).?);
    wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "color=c=black:s=160x90:r=60:d=2,format=gray,geq=lum='32+175*gte(N\\,60)',format=yuv420p", "-c:v", "mpeg4", "-q:v", "2", video }) catch |err| return skipIfToolMissing(err);
    try wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-itsoffset", "0.003", "-i", video, "-f", "lavfi", "-i", "anullsrc=r=48000:cl=mono:d=2", "-map", "0:v", "-map", "1:a", "-c:v", "copy", "-c:a", "pcm_s16le", late });
    var rep = try verify_cues.verifyMedia(allocator, &s, late);
    defer rep.deinit(allocator);
    try std.testing.expectEqualStrings("timing_out_of_tolerance", rep.cues[0].reason);
    try std.testing.expectApproxEqAbs(@as(f64, 1.003), rep.cues[0].measured_t_sec.?, 1e-4);
}

test "WS-C review: a gap in the audio stream keeps later audio on its timestamps" {
    const allocator = std.testing.allocator;
    // A tick at 0.2 s after 64 ms of audio frames (0.043-0.107 s) are missing from the stream.
    // Read back to back the samples would put the tick on the 0.136 s beat; on their timestamps it
    // plays at 0.2 s.
    const cues = [_]stage_mod.Cue{
        .{ .id = "beat", .t_sec = 0.136, .kind = "audio_beat", .expect = .{ .tol_ms = 20.0 } },
    };
    var s = wscStage("wsc-gap", 30, 2.0, &.{.{ .id = "idle", .t_sec = 0.0, .source = "frames/01.png" }}, &cues);
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const video = try proj.path(&.{ "out", "v.mkv" });
    defer allocator.free(video);
    const gap = try proj.path(&.{ "out", "gap.mkv" });
    defer allocator.free(gap);
    try safe_fs.ensureDirPath(std.Io.Dir.path.dirname(video).?);
    wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "color=c=0x202020:s=160x90:r=30:d=2,format=yuv420p", "-c:v", "mpeg4", "-q:v", "2", video }) catch |err| return skipIfToolMissing(err);
    try wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-i", video, "-f", "lavfi", "-i", "aevalsrc=0.5*sin(2*PI*2500*t)*exp(-(t-0.2)/0.008)*gte(t\\,0.2):s=48000:d=2", "-map", "0:v", "-map", "1:a", "-af", "aselect='not(between(t,0.042,0.09))'", "-c:v", "copy", "-c:a", "pcm_s16le", gap });
    var rep = try verify_cues.verifyMedia(allocator, &s, gap);
    defer rep.deinit(allocator);
    try std.testing.expectEqualStrings("audio_sync_drift_exceeds_tol", rep.cues[0].reason);
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), rep.cues[0].measured_t_sec.?, 0.005);
}

/// How much of an evaluated frame is state `i`, from `timeline.zig`'s current/next/mix.
fn wscEvalPresence(e: timeline_mod.EvaluatedFrame, i: usize) f64 {
    const mix: f64 = e.transition_mix;
    if (e.curr_state_idx == e.next_state_idx) return if (i == e.curr_state_idx) 1.0 else 0.0;
    if (i == e.next_state_idx) return mix;
    if (i == e.curr_state_idx) return 1.0 - mix;
    return 0.0;
}

fn wscDrawing(marks: []const verify_cues.Mark, first: []i64, fade_end: []i64, fps: f64) verify_cues.Drawing {
    return verify_cues.Drawing.init(marks, first[0..marks.len], fade_end[0..marks.len], fps);
}

test "WS-C review: the verifier draws every state exactly as the renderer does" {
    // Random stages (equal times, times on and between frames or 20 ns apart, cuts, short, long
    // and whole-frame fades) at every supported rate: on every frame the verifier's drawing must
    // put each state on screen exactly as `timeline.evaluate` does.
    var prng = std.Random.DefaultPrng.init(0x5eed_d011);
    const r = prng.random();
    var states_buf: [6]stage_mod.UiState = undefined;
    var marks: [6]verify_cues.Mark = undefined;
    var first: [6]i64 = undefined;
    var fade_end: [6]i64 = undefined;
    for (0..300) |_| {
        const fps: u32 = ([_]u32{ 24, 30, 60 })[r.uintLessThan(usize, 3)];
        const fps_f: f64 = @floatFromInt(fps);
        const n = 2 + r.uintLessThan(usize, 5);
        var t: f64 = 0.0;
        for (0..n) |i| {
            if (i > 0) t += switch (r.uintLessThan(u32, 5)) {
                0 => 0.0,
                1 => @as(f64, @floatFromInt(1 + r.uintLessThan(u32, 12))) / fps_f,
                2 => 2e-8,
                else => r.float(f64) * 0.4,
            };
            const fade: f64 = if (i == 0) 0.0 else switch (r.uintLessThan(u32, 5)) {
                0 => 0.0,
                1 => @as(f64, @floatFromInt(1 + r.uintLessThan(u32, 6))) / fps_f,
                2 => 200.0,
                else => 0.01 + r.float(f64) * 0.8,
            };
            states_buf[i] = .{ .id = "s", .t_sec = t, .source = "frames/01.png", .transition = .{ .type = if (fade > 0.0) "crossfade" else "cut", .duration_sec = fade } };
            marks[i] = .{ .t_sec = t, .fade_sec = fade };
        }
        const s = wscStage("wsc-draw", fps, t + 2.0, states_buf[0..n], &.{});
        const dr = wscDrawing(marks[0..n], &first, &fade_end, fps_f);
        const last_frame: u64 = @intFromFloat(@ceil((t + 1.5) * fps_f));
        var k: u64 = 0;
        while (k <= last_frame) : (k += 1) {
            const e = timeline_mod.evaluate(&s, timeline_mod.timeSecForFrame(k, fps), k, 16.0 / 9.0);
            for (0..n) |i| try std.testing.expectApproxEqAbs(wscEvalPresence(e, i), dr.presence(i, @intCast(k)), 1e-6);
        }
        // Transitions never overlap, and each holds every interval its state makes up most of
        // the picture's change over.
        var spans: [6]?verify_cues.FrameSpan = undefined;
        for (0..n) |i| spans[i] = dr.span(i);
        for (1..n) |i| {
            const a = spans[i] orelse continue;
            for (i + 1..n) |j| {
                const b = spans[j] orelse continue;
                try std.testing.expect(a.last < b.first or b.last < a.first);
            }
        }
        var iv: i64 = 0;
        while (iv < last_frame) : (iv += 1) {
            for (1..n) |i| {
                if (dr.rise(i, iv) <= 0.5) continue;
                const sp = spans[i] orelse return error.TestUnexpectedResult;
                try std.testing.expect(iv >= sp.first and iv <= sp.last);
            }
        }
    }

    // A state at exactly frame k's time lands on frame k, also where `k / fps * fps` rounds up past
    // k (k = 31 at 30 fps).
    for ([_]f64{ 24.0, 30.0, 60.0 }) |fps_f| {
        for (0..2000) |kk| {
            const m = [_]verify_cues.Mark{ .{ .t_sec = 0.0, .fade_sec = 0.0 }, .{ .t_sec = @as(f64, @floatFromInt(kk)) / fps_f, .fade_sec = 0.0 } };
            const dr = wscDrawing(&m, &first, &fade_end, fps_f);
            try std.testing.expectEqual(@as(i64, @intCast(kk)), dr.first[1]);
        }
    }

    // The cases an approximate model got wrong, at 24 fps.
    const Span = verify_cues.FrameSpan;
    // Cuts at 1.0 s and 20 ns later land on frames 24 and 25: the renderer compares exactly.
    {
        const m = [_]verify_cues.Mark{ .{ .t_sec = 0.0, .fade_sec = 0.0 }, .{ .t_sec = 1.0, .fade_sec = 0.0 }, .{ .t_sec = 1.00000002, .fade_sec = 0.0 } };
        const dr = wscDrawing(&m, &first, &fade_end, 24.0);
        try std.testing.expectEqual(Span{ .first = 23, .last = 23 }, dr.span(1).?);
        try std.testing.expectEqual(Span{ .first = 24, .last = 24 }, dr.span(2).?);
    }
    // Two cuts on the same frame: the earlier never shows.
    {
        const m = [_]verify_cues.Mark{ .{ .t_sec = 0.0, .fade_sec = 0.0 }, .{ .t_sec = 1.01, .fade_sec = 0.0 }, .{ .t_sec = 1.03, .fade_sec = 0.0 } };
        const dr = wscDrawing(&m, &first, &fade_end, 24.0);
        try std.testing.expect(dr.span(1) == null);
    }
    // A cut at 1.02 s and a fade from 1.03 s both start on frame 25. The cut shows as the start
    // of the fade and keeps the interval they share; two fades at the same time do the same.
    {
        const m = [_]verify_cues.Mark{ .{ .t_sec = 0.0, .fade_sec = 0.0 }, .{ .t_sec = 1.02, .fade_sec = 0.0 }, .{ .t_sec = 1.03, .fade_sec = 0.4 } };
        const dr = wscDrawing(&m, &first, &fade_end, 24.0);
        try std.testing.expectEqual(Span{ .first = 24, .last = 24 }, dr.span(1).?);
        try std.testing.expectEqual(@as(i64, 25), dr.span(2).?.first);
        const m2 = [_]verify_cues.Mark{ .{ .t_sec = 0.0, .fade_sec = 0.0 }, .{ .t_sec = 1.0, .fade_sec = 1.0 }, .{ .t_sec = 1.0, .fade_sec = 0.4 } };
        const dr2 = wscDrawing(&m2, &first, &fade_end, 24.0);
        try std.testing.expectEqual(Span{ .first = 23, .last = 23 }, dr2.span(1).?);
        try std.testing.expectEqual(Span{ .first = 24, .last = 33 }, dr2.span(2).?);
    }
    // A short fade back to the first look, starting between frames while the first fade still
    // runs. It takes the interval they share, which may carry anything from none to both rises
    // (the two changes cancel in the picture when the looks match).
    {
        const m = [_]verify_cues.Mark{ .{ .t_sec = 0.0, .fade_sec = 0.0 }, .{ .t_sec = 0.5, .fade_sec = 1.1 }, .{ .t_sec = 1.02, .fade_sec = 0.04 } };
        const dr = wscDrawing(&m, &first, &fade_end, 24.0);
        try std.testing.expectEqual(@as(i64, 23), dr.span(1).?.last);
        try std.testing.expectEqual(Span{ .first = 24, .last = 25 }, dr.span(2).?);
        const p = dr.profile(2).?;
        try std.testing.expectApproxEqAbs(25.5 / 24.0, p.center_hi_t_sec, 1e-9);
        try std.testing.expect(p.center_lo_t_sec < p.center_t_sec);
        try std.testing.expectEqual(@as(f64, 1.0), p.peak_share_max);
    }
    // A 200 s fade the next state cuts off after half a second is drawn as almost one jump.
    {
        const m = [_]verify_cues.Mark{ .{ .t_sec = 0.0, .fade_sec = 0.0 }, .{ .t_sec = 0.5, .fade_sec = 200.0 }, .{ .t_sec = 1.0, .fade_sec = 0.4 } };
        const dr = wscDrawing(&m, &first, &fade_end, 24.0);
        try std.testing.expectEqual(Span{ .first = 12, .last = 23 }, dr.span(1).?);
        try std.testing.expect(dr.profile(1).?.peak_share > 0.99);
    }
}

/// Encodes `out` (mpeg4) as a uniform-gray film of the stage as `timeline.zig` draws it, with
/// state `i` at linear-light level `levels[i]`: what the renderer shows for flat states and a still
/// camera, without a GPU. `raw_path` holds the frames on the way.
fn wscTimelineFilm(allocator: std.mem.Allocator, s: *const stage_mod.Stage, levels: []const f64, raw_path: []const u8, out: []const u8) !void {
    const fb: usize = 160 * 90;
    const n: usize = @intFromFloat(@round(s.meta.duration_sec * @as(f64, @floatFromInt(s.meta.fps))));
    const raw = try allocator.alloc(u8, n * fb);
    defer allocator.free(raw);
    for (0..n) |k| {
        const e = timeline_mod.evaluate(s, timeline_mod.timeSecForFrame(k, s.meta.fps), k, 16.0 / 9.0);
        const mix: f64 = e.transition_mix;
        const lin = levels[e.curr_state_idx] * (1.0 - mix) + levels[e.next_state_idx] * mix;
        @memset(raw[k * fb ..][0..fb], @intFromFloat(@round(255.0 * std.math.pow(f64, lin, 1.0 / 2.4))));
    }
    try safe_fs.writeFileAtomicNoSymlink(raw_path, raw);
    var rate_buf: [8]u8 = undefined;
    const rate = try std.fmt.bufPrint(&rate_buf, "{d}", .{s.meta.fps});
    try wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "gray", "-s", "160x90", "-r", rate, "-i", raw_path, "-pix_fmt", "yuv420p", "-c:v", "mpeg4", "-q:v", "2", out });
}

test "WS-C review: states drawn into each other pass verify-cues as drawn" {
    const allocator = std.testing.allocator;
    var proj = try TestProject.init(null);
    defer proj.deinit();
    const raw = try proj.path(&.{ "out", "film.gray" });
    defer allocator.free(raw);
    const media = try proj.path(&.{ "out", "film.mkv" });
    defer allocator.free(media);
    try safe_fs.ensureDirPath(std.Io.Dir.path.dirname(media).?);

    const st = struct {
        fn cut(id: []const u8, t: f64) stage_mod.UiState {
            return .{ .id = id, .t_sec = t, .source = "frames/01.png" };
        }
        fn fade(id: []const u8, t: f64, d: f64) stage_mod.UiState {
            return .{ .id = id, .t_sec = t, .source = "frames/01.png", .transition = .{ .type = "crossfade", .duration_sec = d } };
        }
        fn cue(id: []const u8, t: f64, tol: f64) stage_mod.Cue {
            return .{ .id = id, .t_sec = t, .kind = "state_cut", .expect = .{ .state_id = id, .luma_delta_min = 0.01, .tol_ms = tol } };
        }
    };
    const Case = struct {
        name: []const u8,
        states: []const stage_mod.UiState,
        levels: []const f64,
        cues: []const stage_mod.Cue,
        want: []const u8 = "ok",
        /// The first cue's expected timing error.
        delta_ms: ?f64 = null,
        /// A fade's measured centre carries a few ms of tone-curve skew; cuts land on exact frames.
        delta_tol_ms: f64 = 1.5,
    };
    const idle = st.cut("idle", 0.0);
    const cases = [_]Case{
        // Cuts on frames 24 and 25: each is set aside when judging the other.
        .{ .name = "adjacent cuts", .states = &.{ idle, st.cut("bright", 1.0), st.cut("dim", 25.0 / 24.0) }, .levels = &.{ 0.02, 0.8, 0.1 }, .cues = &.{ st.cue("bright", 1.0, 20.0), st.cue("dim", 25.0 / 24.0, 20.0) } },
        // A cue 20 ms after the state it names, with the next state a frame later: the state shows,
        // 20 ms before the cue. A crossfade cue keeps its clock the same way.
        .{ .name = "cue off its state", .states = &.{ idle, st.cut("bright", 1.0), st.cut("dim", 25.0 / 24.0) }, .levels = &.{ 0.02, 0.8, 0.6 }, .cues = &.{st.cue("bright", 1.02, 34.0)}, .delta_ms = -20.0 },
        .{ .name = "fade cue off its state", .states = &.{ idle, st.fade("bright", 1.0, 0.25) }, .levels = &.{ 0.02, 0.8 }, .cues = &.{st.cue("bright", 1.02, 10.0)}, .want = "timing_out_of_tolerance", .delta_ms = -20.0, .delta_tol_ms = 5.0 },
        // A cut between frames (frame 23.1) and one a hair past frame 14 can only show on the next
        // frame: that is where they are expected.
        .{ .name = "cut between frames", .states = &.{ idle, st.cut("bright", 23.1 / 24.0) }, .levels = &.{ 0.02, 0.8 }, .cues = &.{st.cue("bright", 23.1 / 24.0, 20.0)}, .delta_ms = 0.0 },
        .{ .name = "cut just past a frame", .states = &.{ idle, st.cut("bright", 14.0 / 24.0 + 1e-7) }, .levels = &.{ 0.02, 0.8 }, .cues = &.{st.cue("bright", 14.0 / 24.0 + 1e-7, 20.0)}, .delta_ms = 0.0 },
        // A small cut, then a big one and a middling one on the next two frames: the middling cut is
        // set aside although the big one next to it is larger, so the small cut keeps its own step.
        .{ .name = "cut next to a bigger cut", .states = &.{ idle, st.cut("own", 1.0), st.cut("big", 26.0 / 24.0), st.cut("mid", 27.0 / 24.0) }, .levels = &.{ 0.02, 0.07, 0.8, 0.4 }, .cues = &.{st.cue("own", 1.0, 20.0)} },
        // Two fades at the same time: the first shows as a jump, then fades into the second.
        .{ .name = "same-time fades", .states = &.{ idle, st.fade("bright", 1.0, 1.0), st.fade("dim", 1.0, 0.4) }, .levels = &.{ 0.02, 0.8, 0.1 }, .cues = &.{ st.cue("bright", 1.0, 34.0), st.cue("dim", 1.0, 34.0) } },
        // A cut and a fade starting on the same frame.
        .{ .name = "same-frame cut and fade", .states = &.{ idle, st.cut("bright", 1.02), st.fade("dim", 1.03, 0.4) }, .levels = &.{ 0.02, 0.8, 0.1 }, .cues = &.{ st.cue("bright", 1.02, 34.0), st.cue("dim", 1.03, 34.0) } },
        // A short fade back to the first look between frames, cancelling the shared interval.
        .{ .name = "opposed fades", .states = &.{ idle, st.fade("bright", 0.5, 1.1), st.fade("back", 1.02, 0.04) }, .levels = &.{ 0.02, 0.8, 0.02 }, .cues = &.{ st.cue("bright", 0.5, 34.0), st.cue("back", 1.02, 34.0) } },
        // A 200 s fade cut off at 1 s: sized by what was drawn, not refused as too long.
        .{ .name = "long fade cut off", .states = &.{ idle, st.fade("bright", 0.5, 200.0), st.fade("dim", 1.0, 0.4) }, .levels = &.{ 0.02, 0.8, 0.1 }, .cues = &.{ st.cue("bright", 0.5, 34.0), st.cue("dim", 1.0, 34.0) } },
        // Cuts 20 ns apart land on different frames.
        .{ .name = "cuts 20 ns apart", .states = &.{ idle, st.cut("bright", 1.0), st.cut("dim", 1.00000002) }, .levels = &.{ 0.02, 0.8, 0.6 }, .cues = &.{st.cue("bright", 1.0, 20.0)} },
    };
    for (cases, 0..) |c, ci| {
        var s = wscStage("wsc-drawn", 24, 2.0, c.states, c.cues);
        wscTimelineFilm(allocator, &s, c.levels, raw, media) catch |err| {
            if (ci == 0) return skipIfToolMissing(err);
            return err;
        };
        var rep = try verify_cues.verifyMedia(allocator, &s, media);
        defer rep.deinit(allocator);
        for (rep.cues) |cue| {
            if (!std.mem.eql(u8, cue.reason, c.want)) std.debug.print("{s}: cue {s}: {s} delta_ms={?d}\n", .{ c.name, cue.id, cue.reason, cue.delta_ms });
            try std.testing.expectEqualStrings(c.want, cue.reason);
        }
        if (c.delta_ms) |want| try std.testing.expectApproxEqAbs(want, rep.cues[0].delta_ms.?, c.delta_tol_ms);
    }

    // Cuts at 1.01 s and 1.03 s land on the same frame, hiding the first. A cue for it is refused
    // as hidden; a cue naming a state the stage doesn't have is measured at its own time instead
    // of borrowing the nearest state's drawing.
    const hidden_states = [_]stage_mod.UiState{ idle, st.cut("bright", 1.01), st.cut("dim", 1.03) };
    var hidden_cues = [_]stage_mod.Cue{st.cue("bright", 1.01, 34.0)};
    var s = wscStage("wsc-drawn", 24, 2.0, &hidden_states, &hidden_cues);
    try wscTimelineFilm(allocator, &s, &.{ 0.02, 0.8, 0.6 }, raw, media);
    var rep = try verify_cues.verifyMedia(allocator, &s, media);
    defer rep.deinit(allocator);
    try std.testing.expectEqualStrings("state_hidden_by_next_state", rep.cues[0].reason);
    hidden_cues[0].expect.?.state_id = "brigth";
    var rep2 = try verify_cues.verifyMedia(allocator, &s, media);
    defer rep2.deinit(allocator);
    try std.testing.expect(!std.mem.eql(u8, rep2.cues[0].reason, "state_hidden_by_next_state"));
}

test "WS-C review: a flash where a neighbour was drawn is not that neighbour" {
    const allocator = std.testing.allocator;
    // A cut at 1.0 s, then a fade drawn from 28/24 s that the film replaces with a two-frame flash.
    // Only the cut has a cue. The flash isn't the neighbour's transition, so it isn't set aside,
    // and the film doesn't pass.
    const states = [_]stage_mod.UiState{
        .{ .id = "idle", .t_sec = 0.0, .source = "frames/01.png" },
        .{ .id = "own", .t_sec = 1.0, .source = "frames/02.png" },
        .{ .id = "neighbour", .t_sec = 28.0 / 24.0, .source = "frames/01.png", .transition = .{ .type = "crossfade", .duration_sec = 5.0 / 24.0 } },
    };
    const cues = [_]stage_mod.Cue{
        .{ .id = "own", .t_sec = 1.0, .kind = "state_cut", .expect = .{ .state_id = "own", .luma_delta_min = 0.01, .tol_ms = 20.0 } },
    };
    var s = wscStage("wsc-flash-neighbour", 24, 2.0, &states, &cues);
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const media = try proj.path(&.{ "out", "flash.mkv" });
    defer allocator.free(media);
    const raw = try proj.path(&.{ "out", "film.gray" });
    defer allocator.free(raw);
    try safe_fs.ensureDirPath(std.Io.Dir.path.dirname(media).?);
    wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "color=c=black:s=160x90:r=24:d=2,format=gray,geq=lum='255*pow(if(lt(N\\,24)\\,.03\\,if(between(N\\,30\\,31)\\,.82\\,.10))\\,1/2.4)',format=yuv420p", "-c:v", "mpeg4", "-q:v", "2", media }) catch |err| return skipIfToolMissing(err);
    var rep = try verify_cues.verifyMedia(allocator, &s, media);
    defer rep.deinit(allocator);
    try std.testing.expect(!rep.ok);
    try std.testing.expect(!std.mem.eql(u8, rep.cues[0].reason, "ok"));

    // The same cut with the neighbour's fade drawn as staged passes.
    try wscTimelineFilm(allocator, &s, &.{ 0.03, 0.10, 0.82 }, raw, media);
    var rep2 = try verify_cues.verifyMedia(allocator, &s, media);
    defer rep2.deinit(allocator);
    try std.testing.expectEqualStrings("ok", rep2.cues[0].reason);

    // A neighbouring cut drawn at 33/24 s that the film shows as a two-frame flash doesn't count
    // either (its way back lies past the cut's window, so only its jump is there to see).
    const cut_states = [_]stage_mod.UiState{ states[0], states[1], .{ .id = "neighbour", .t_sec = 33.0 / 24.0, .source = "frames/01.png" } };
    s.states = &cut_states;
    try wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "color=c=black:s=160x90:r=24:d=2,format=gray,geq=lum='255*pow(if(lt(N\\,24)\\,.03\\,if(between(N\\,33\\,34)\\,.82\\,.10))\\,1/2.4)',format=yuv420p", "-c:v", "mpeg4", "-q:v", "2", media });
    var rep3 = try verify_cues.verifyMedia(allocator, &s, media);
    defer rep3.deinit(allocator);
    try std.testing.expect(!rep3.ok);
    try std.testing.expect(!std.mem.eql(u8, rep3.cues[0].reason, "ok"));
}

test "WS-C review: a planned neighbour that didn't happen doesn't shorten a cut's flash check" {
    const allocator = std.testing.allocator;
    // A cut at frame 30 and another drawn at frame 31, but the film shows white frames 30 and 31
    // and then black again: the second cut never happened, so the first is a flash.
    const states = [_]stage_mod.UiState{
        .{ .id = "idle", .t_sec = 0.0, .source = "frames/01.png" },
        .{ .id = "own", .t_sec = 1.0, .source = "frames/02.png" },
        .{ .id = "next", .t_sec = 31.0 / 30.0, .source = "frames/02.png" },
    };
    const cues = [_]stage_mod.Cue{
        .{ .id = "own", .t_sec = 1.0, .kind = "state_cut", .expect = .{ .state_id = "own", .luma_delta_min = 0.01, .tol_ms = 20.0 } },
    };
    var s = wscStage("wsc-flash-planned", 30, 2.0, &states, &cues);
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const media = try proj.path(&.{ "out", "flash.mkv" });
    defer allocator.free(media);
    try safe_fs.ensureDirPath(std.Io.Dir.path.dirname(media).?);
    wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "color=c=black:s=160x90:r=30:d=2,format=gray,geq=lum='if(between(N\\,30\\,31)\\,255\\,0)',format=yuv420p", "-c:v", "mpeg4", "-q:v", "2", media }) catch |err| return skipIfToolMissing(err);
    var rep = try verify_cues.verifyMedia(allocator, &s, media);
    defer rep.deinit(allocator);
    try std.testing.expectEqualStrings("flash_where_transition_expected", rep.cues[0].reason);
}

test "WS-C review: a cue naming a state far off the film is measured in its own window" {
    const allocator = std.testing.allocator;
    // The named state's one-second fade is drawn at 1e10 s, the cue at 1.0 s, and the film is a
    // static clip. The fade is searched for around the cue, not across the frames in between, so
    // the check finishes and reports the missing transition.
    const states = [_]stage_mod.UiState{
        .{ .id = "idle", .t_sec = 0.0, .source = "frames/01.png" },
        .{ .id = "far", .t_sec = 1e10, .source = "frames/02.png", .transition = .{ .type = "crossfade", .duration_sec = 1.0 } },
    };
    const cues = [_]stage_mod.Cue{
        .{ .id = "far", .t_sec = 1.0, .kind = "state_cut", .expect = .{ .state_id = "far", .luma_delta_min = 0.01, .tol_ms = 20.0 } },
    };
    var s = wscStage("wsc-far-state", 30, 2.0, &states, &cues);
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const media = try proj.path(&.{ "out", "static.mkv" });
    defer allocator.free(media);
    try safe_fs.ensureDirPath(std.Io.Dir.path.dirname(media).?);
    wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "color=c=gray:s=160x90:r=30:d=2,format=yuv420p", "-c:v", "mpeg4", "-q:v", "2", media }) catch |err| return skipIfToolMissing(err);
    var rep = try verify_cues.verifyMedia(allocator, &s, media);
    defer rep.deinit(allocator);
    try std.testing.expect(!rep.cues[0].passed);
}

test "WS-C review: fade timing uses every frame's delivered time" {
    const allocator = std.testing.allocator;
    // A 250 ms fade from 1.0 s with a 2 ms tolerance. Delaying frames 23-31 except 27 by 8 ms
    // (inside the quarter-frame grid allowance) makes the delivered fade about 4.6 ms late; frame
    // 27, nearest its centre, is on time, so the nearest frame alone would hide it.
    const states = [_]stage_mod.UiState{
        .{ .id = "idle", .t_sec = 0.0, .source = "frames/01.png" },
        .{ .id = "target", .t_sec = 1.0, .source = "frames/02.png", .transition = .{ .type = "crossfade", .duration_sec = 0.25 } },
    };
    const cues = [_]stage_mod.Cue{
        .{ .id = "target", .t_sec = 1.0, .kind = "state_cut", .expect = .{ .state_id = "target", .luma_delta_min = 0.01, .tol_ms = 2.0 } },
    };
    var s = wscStage("wsc-fade-pts", 24, 2.0, &states, &cues);
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const clean = try proj.path(&.{ "out", "clean.mov" });
    defer allocator.free(clean);
    const jitter = try proj.path(&.{ "out", "jitter.mov" });
    defer allocator.free(jitter);
    try safe_fs.ensureDirPath(std.Io.Dir.path.dirname(clean).?);
    const u = "clip((N-24)/6\\,0\\,1)";
    const vf = "color=c=black:s=160x90:r=24:d=2,format=gray,geq=lum='255*pow(.05+.42*(" ++ u ++ ")*(" ++ u ++ ")*(3-2*(" ++ u ++ "))\\,1/2.4)',format=yuv420p";
    wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", vf, "-c:v", "mpeg4", "-q:v", "2", clean }) catch |err| return skipIfToolMissing(err);
    // The MOV time base is 1/12288 s, so 98 ticks are 7.975 ms.
    const shift = "if(between(N\\,23\\,31)*not(eq(N\\,27))\\,98\\,0)";
    try wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-i", clean, "-c", "copy", "-bsf:v", "setts=pts=PTS+" ++ shift ++ ":dts=DTS+" ++ shift, jitter });
    var rep = try verify_cues.verifyMedia(allocator, &s, clean);
    defer rep.deinit(allocator);
    try std.testing.expectEqualStrings("ok", rep.cues[0].reason);
    var rep2 = try verify_cues.verifyMedia(allocator, &s, jitter);
    defer rep2.deinit(allocator);
    try std.testing.expectEqualStrings("timing_out_of_tolerance", rep2.cues[0].reason);
    try std.testing.expectApproxEqAbs(@as(f64, 4.6), rep2.cues[0].delta_ms.?, 0.5);

    // A cut exactly on frame 25 with no tolerance at all: ffprobe prints its 12800/12288 s
    // timestamp to six decimals, which must not fail it.
    const cut_states = [_]stage_mod.UiState{ states[0], .{ .id = "target", .t_sec = 25.0 / 24.0, .source = "frames/02.png" } };
    const cut_cues = [_]stage_mod.Cue{
        .{ .id = "target", .t_sec = 25.0 / 24.0, .kind = "state_cut", .expect = .{ .state_id = "target", .luma_delta_min = 0.01, .tol_ms = 0.0 } },
    };
    s.states = &cut_states;
    s.cues = &cut_cues;
    try wscMake(allocator, &.{ "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "color=c=black:s=160x90:r=24:d=2,format=gray,geq=lum='32+175*gte(N\\,25)',format=yuv420p", "-c:v", "mpeg4", "-q:v", "2", clean });
    var rep3 = try verify_cues.verifyMedia(allocator, &s, clean);
    defer rep3.deinit(allocator);
    try std.testing.expectEqualStrings("ok", rep3.cues[0].reason);
}

test "WS-C: strict CLI numbers and the shared duration/fps validators" {
    const accept = [_]struct { []const u8, f64 }{ .{ "6", 6.0 }, .{ "7.5", 7.5 }, .{ ".5", 0.5 }, .{ "5.", 5.0 }, .{ "600", 600.0 }, .{ "007", 7.0 } };
    for (accept) |c| try std.testing.expectEqual(c[1], stage_mod.parseStrictDecimal(c[0]).?);
    const reject = [_][]const u8{ "", ".", "0x10", "1_0", "+5", "-1", "1e1", "1E1", "inf", "nan", " 6", "6 ", "1.2.3", "6s", "1,5", "0x1p3" };
    for (reject) |r| try std.testing.expect(stage_mod.parseStrictDecimal(r) == null);

    try std.testing.expectEqual(@as(u32, 30), stage_mod.parseStrictUnsigned(u32, "30").?);
    try std.testing.expectEqual(@as(u32, 0), stage_mod.parseStrictUnsigned(u32, "0").?);
    try std.testing.expectEqual(@as(u32, 4294967295), stage_mod.parseStrictUnsigned(u32, "4294967295").?);
    const reject_int = [_][]const u8{ "", "+5", "-0", "0x10", "1_0", "1.0", "30fps", "4294967296", " 30" };
    for (reject_int) |r| try std.testing.expect(stage_mod.parseStrictUnsigned(u32, r) == null);

    for ([_]i64{ 24, 30, 60 }) |f| try std.testing.expectEqual(@as(u32, @intCast(f)), try stage_mod.validateFps(f));
    for ([_]i64{ 0, 25, 59, -24, 120 }) |f| try std.testing.expectError(error.InvalidFps, stage_mod.validateFps(f));

    try stage_mod.validateDuration(0.5);
    try stage_mod.validateDuration(stage_mod.MAX_DURATION_SEC);
    for ([_]f64{ 0.0, -1.0, 600.0001, std.math.inf(f64), std.math.nan(f64) }) |d| {
        try std.testing.expectError(error.InvalidDuration, stage_mod.validateDuration(d));
    }
    try stage_mod.validateInitDuration(stage_mod.MIN_INIT_DURATION_SEC, false);
    try stage_mod.validateInitDuration(stage_mod.MIN_INIT_DURATION_SEC, true);
    try stage_mod.validateInitDuration(stage_mod.MAX_DURATION_SEC, false);
    try stage_mod.validateInitDuration(stage_mod.MAX_SCORED_INIT_DURATION_SEC, true);
    try std.testing.expectError(error.InvalidDuration, stage_mod.validateInitDuration(1.99, false));
    try std.testing.expectError(error.InvalidDuration, stage_mod.validateInitDuration(1.99, true));
    try std.testing.expectError(error.InvalidDuration, stage_mod.validateInitDuration(600.5, false));
    try std.testing.expectError(error.ScoredDurationTooLong, stage_mod.validateInitDuration(300.5, true));
}

test "WS-C: init --duration snaps every preset to the frame grid with the tick on the crossfade" {
    const allocator = std.testing.allocator;
    const presets = [_]stage_mod.PresetKind{ .macro_reveal, .cinematic_orbit, .focus_rack, .hero_tilt };
    const durations = [_]f64{ 2.0, 2.5, 3.0, 5.0, 7.0, 13.37, 300.0, 600.0 };
    const fpss = [_]u32{ 24, 30, 60 };
    for (presets) |p| for ([_]bool{ false, true }) |scored| for (durations) |dur| for (fpss) |fps| {
        if (scored and dur > stage_mod.MAX_SCORED_INIT_DURATION_SEC) {
            try std.testing.expectError(error.ScoredDurationTooLong, stage_mod.makePresetWithOptions(allocator, "long", p, true, dur, fps));
            continue;
        }
        const base = if (scored) stage_mod.makeScoredPreset("b", p) else stage_mod.makePreset("b", p);
        var built = try stage_mod.makePresetWithOptions(allocator, "snap", p, scored, dur, fps);
        defer built.deinit();
        const s = &built.stage;
        const f: f64 = @floatFromInt(fps);
        try std.testing.expectEqual(dur, s.meta.duration_sec);
        try std.testing.expectEqual(fps, s.meta.fps);

        const onGrid = struct {
            fn check(t: f64, fr: f64) !void {
                try std.testing.expectApproxEqAbs(@round(t * fr), t * fr, 1e-6);
            }
        }.check;
        for (s.states, 0..) |st, i| {
            try onGrid(st.t_sec, f);
            try std.testing.expect(st.t_sec < dur);
            if (i > 0) try std.testing.expect(st.t_sec > s.states[i - 1].t_sec);
            // The crossfade finishes inside the film.
            try std.testing.expect(st.t_sec + st.transition.duration_sec <= dur + 1e-9);
        }
        for (s.keyframes, 0..) |kf, i| {
            if (i + 1 == s.keyframes.len) {
                try std.testing.expectEqual(dur, kf.t_sec); // terminal pose exactly at the end
            } else {
                try onGrid(kf.t_sec, f);
            }
            if (i > 0) try std.testing.expect(kf.t_sec > s.keyframes[i - 1].t_sec);
        }
        for (s.cues) |c| {
            try onGrid(c.t_sec, f);
            try std.testing.expect(c.t_sec < dur);
        }
        // Everything that sat on the palette change at 2.0 s still lands on the same frame:
        // the state, its state_cut cue, the scored tick cue, and any keyframe there.
        const palette_t = s.states[1].t_sec;
        for (base.cues, s.cues) |bc, c| {
            if (bc.t_sec == base.states[1].t_sec) try std.testing.expectEqual(palette_t, c.t_sec);
        }
        for (base.keyframes, s.keyframes) |bk, k| {
            if (bk.t_sec == base.states[1].t_sec) try std.testing.expectEqual(palette_t, k.t_sec);
        }
        // Scored hits follow the cue, not a separately scaled time.
        if (scored) try std.testing.expect(s.cues.len >= 2);

        // Round-trips through stage.json.
        const bytes = try stage_mod.serializeAlloc(allocator, s);
        defer allocator.free(bytes);
        var loaded = try stage_mod.loadFromSlice(allocator, bytes);
        defer loaded.deinit();
        try loaded.stage().validate();
    };

    try std.testing.expectError(error.InvalidDuration, stage_mod.makePresetWithOptions(allocator, "short", .macro_reveal, true, 1.5, 30));
    try std.testing.expectError(error.InvalidDuration, stage_mod.makePresetWithOptions(allocator, "short", .hero_tilt, false, 1.0, null));

    // Why scored starters stop at MAX_SCORED_INIT_DURATION_SEC: a 600 s scored starter (what init
    // used to write) can't be bounced, so `render` and `bounce` refused the project.
    var long_scored = stage_mod.makeScoredPreset("too-long", .macro_reveal);
    long_scored.meta.duration_sec = 600.0;
    try std.testing.expectError(error.AudioMemoryBudgetExceeded, audio_mixer.bounce(allocator, &long_scored, ".", null, null));
}

test "WS-C: default init stages stay byte-identical to v0.2.0" {
    const allocator = std.testing.allocator;
    // sha256 of `dolly init demo [--scored]` stage.json from the v0.2.0 release binary.
    const pinned = [_]struct { stage_mod.PresetKind, bool, []const u8 }{
        .{ .macro_reveal, false, "baa6dfe4f7f15722749452cda18ae4b30e03d4b24d1bd17ddadc88172d566cd4" },
        .{ .macro_reveal, true, "fc4ddffe473ad229e0195830a9bc63ac9dc609bc3c46962b3ed61fc0dcf08f69" },
        .{ .cinematic_orbit, false, "45d0a7f43abcdfe004309b60a0b6095af12346d826ef3faca91011daa81c11cf" },
        .{ .cinematic_orbit, true, "f872995c2ab06072c8b3c13e6cf9a65f03f31da290f57dd9ab04737a53aa1dda" },
        .{ .focus_rack, false, "4c0ee1a9172677c5adb108e9066dd06d3714fbd909523d3c8966d94f13d5b367" },
        .{ .focus_rack, true, "be23227af90fe7d135bd502eff0074140042ff46b8a276f3550d3541fb08732b" },
        .{ .hero_tilt, false, "cfeca469e803c182036a3afddfe39618e8840a99e30dee5a64cf9be09058a4cd" },
        .{ .hero_tilt, true, "e7220ab5f1078681705064164ec4e469413517b987645dd18e9a4283827c9a37" },
    };
    for (pinned) |c| {
        // No options, and options equal to the defaults, both leave the starter untouched.
        const variants = [_]struct { ?f64, ?u32 }{ .{ null, null }, .{ 4.0, null }, .{ null, 60 }, .{ 4.0, 60 } };
        for (variants) |v| {
            var built = try stage_mod.makePresetWithOptions(allocator, "demo", c[0], c[1], v[0], v[1]);
            defer built.deinit();
            const bytes = try stage_mod.serializeAlloc(allocator, &built.stage);
            defer allocator.free(bytes);
            try std.testing.expectEqualStrings(c[2], &sample_assets.sha256Hex(bytes));
        }
    }
}

test "WS-C: meta edits write only on change, warn about items past the end, and keep schema 0.1" {
    const allocator = std.testing.allocator;

    // 1. pastEnd counts what a shorter duration strands; the default length strands nothing.
    {
        const scored = stage_mod.makeScoredPreset("past", .macro_reveal);
        try std.testing.expect(!stage_mod.pastEnd(&scored, 4.0, scored.meta.fps).any());
        const short = stage_mod.pastEnd(&scored, 1.5, scored.meta.fps);
        try std.testing.expectEqual(@as(usize, 2), short.keyframes); // palette_rack + terminal
        try std.testing.expectEqual(@as(usize, 1), short.states);
        try std.testing.expectEqual(@as(usize, 2), short.cues); // palette_open + palette_tick
        try std.testing.expectEqual(@as(usize, 2), short.stem_ends); // pad + noise envelopes
        var buf: [4][]const u8 = undefined;
        const codes = short.codes(&buf);
        try std.testing.expectEqual(@as(usize, 4), codes.len);
        try std.testing.expectEqualStrings("keyframes_past_end", codes[0]);
        try std.testing.expectEqualStrings("stem_ends_past_end", codes[3]);
    }

    // 2. applyMetaEdit (used by `dolly meta`) reports a change only when a value differs.
    {
        var s = stage_mod.makePreset("meta", .macro_reveal);
        try std.testing.expect(!stage_mod.applyMetaEdit(&s, .{}));
        try std.testing.expect(!stage_mod.applyMetaEdit(&s, .{ .duration_sec = 4.0, .fps = 60, .seed = s.meta.seed, .name = "meta" }));
        try std.testing.expect(stage_mod.applyMetaEdit(&s, .{ .seed = s.meta.seed +% 1 }));
        try std.testing.expect(stage_mod.applyMetaEdit(&s, .{ .name = "renamed" }));
        try std.testing.expectEqualStrings("renamed", s.meta.name);
    }

    // 3. MCP set_meta on a v0.1 project.
    const preset = stage_mod.makePreset("meta-v01", .macro_reveal);
    try std.testing.expectEqualStrings("0.1", preset.schema_version);
    var proj = try TestProject.init(&preset);
    defer proj.deinit();
    const io = safe_fs.defaultIo();
    const original = try std.Io.Dir.cwd().readFileAlloc(io, proj.stage_path, allocator, .limited(1024 * 1024));
    defer allocator.free(original);

    var srv = try mcp_server.McpServer.init(allocator, proj.dir_path);
    defer srv.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    const callAct = struct {
        fn run(alloc: std.mem.Allocator, server: *mcp_server.McpServer, w: *std.Io.Writer.Allocating, args_json: []const u8) !std.json.Parsed(std.json.Value) {
            w.clearRetainingCapacity();
            const req = try std.fmt.allocPrint(alloc, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{{\"name\":\"act\",\"arguments\":{s}}}}}", .{args_json});
            defer alloc.free(req);
            try server.handleJsonLine(req, &w.writer);
            var p = try expectValidSingleLineRpc(alloc, w.written());
            defer p.deinit();
            const result = p.value.object.get("result").?.object;
            if (result.get("isError").?.bool) return error.ActFailed;
            const inner = result.get("content").?.array.items[0].object.get("text").?.string;
            return std.json.parseFromSlice(std.json.Value, alloc, inner, .{});
        }
    }.run;

    // 3a. Re-setting the current values is a no-op: no write, no warning.
    {
        var r = try callAct(allocator, &srv, &out, "{\"action\":\"set_meta\",\"duration_sec\":4.0,\"fps\":60}");
        defer r.deinit();
        try std.testing.expect(r.value.object.get("warnings") == null);
        const now = try std.Io.Dir.cwd().readFileAlloc(io, proj.stage_path, allocator, .limited(1024 * 1024));
        defer allocator.free(now);
        try std.testing.expectEqualStrings(original, now);
    }

    // 3b. A shorter duration applies, warns with an additive `warnings` array, and keeps schema 0.1
    //     with every other field unchanged.
    {
        var r = try callAct(allocator, &srv, &out, "{\"action\":\"set_meta\",\"duration_sec\":1.5}");
        defer r.deinit();
        try std.testing.expectEqualStrings("timeline_past_duration", r.value.object.get("warning").?.string);
        const warnings = r.value.object.get("warnings").?.array.items;
        try std.testing.expectEqual(@as(usize, 3), warnings.len);
        try std.testing.expectEqualStrings("keyframes_past_end", warnings[0].string);
        try std.testing.expectEqualStrings("states_past_end", warnings[1].string);
        try std.testing.expectEqualStrings("cues_past_end", warnings[2].string);

        var after = try stage_mod.loadFromFile(allocator, proj.stage_path);
        defer after.deinit();
        try std.testing.expectEqualStrings("0.1", after.stage().schema_version);
        try std.testing.expectEqual(@as(f64, 1.5), after.stage().meta.duration_sec);
        var restored = after.stage().*;
        restored.meta.duration_sec = 4.0;
        const bytes = try stage_mod.serializeAlloc(allocator, &restored);
        defer allocator.free(bytes);
        try std.testing.expectEqualStrings(original, bytes);
    }

    // 3c. Repeating it is a no-op that still reports the stranded items.
    {
        const before = try std.Io.Dir.cwd().readFileAlloc(io, proj.stage_path, allocator, .limited(1024 * 1024));
        defer allocator.free(before);
        var r = try callAct(allocator, &srv, &out, "{\"action\":\"set_meta\",\"duration_sec\":1.5}");
        defer r.deinit();
        try std.testing.expect(r.value.object.get("warnings") != null);
        const now = try std.Io.Dir.cwd().readFileAlloc(io, proj.stage_path, allocator, .limited(1024 * 1024));
        defer allocator.free(now);
        try std.testing.expectEqualStrings(before, now);
    }

    // 3d. Out-of-range values are still rejected.
    try std.testing.expectError(error.ActFailed, callAct(allocator, &srv, &out, "{\"action\":\"set_meta\",\"duration_sec\":700}"));
    try std.testing.expectError(error.ActFailed, callAct(allocator, &srv, &out, "{\"action\":\"set_meta\",\"fps\":25}"));
}

test "WS-C: starter frame digests, live-Studio capture keeps starter frames, trailing capture flags" {
    const allocator = std.testing.allocator;
    const io = safe_fs.defaultIo();

    // 1. The hard-coded digests still match the generator.
    const digests = try sample_assets.computeSampleDigests(allocator);
    try std.testing.expectEqualStrings(sample_assets.SAMPLE_STUDIO_RGBA_SHA256, &digests[0]);
    try std.testing.expectEqualStrings(sample_assets.SAMPLE_PALETTE_RGBA_SHA256, &digests[1]);

    // 2. With `keep_starter_frames` (set by `dolly capture` while a live Studio serves the project),
    //    unmodified starter frames survive the sync.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        defer allocator.free(dir_path);
        const frames_dir = try std.Io.Dir.path.join(allocator, &.{ dir_path, "frames" });
        defer allocator.free(frames_dir);
        const stage_path = try std.Io.Dir.path.join(allocator, &.{ dir_path, "stage.json" });
        defer allocator.free(stage_path);
        try safe_fs.ensureDirPath(frames_dir);
        const preset = stage_mod.makePreset("cap-keep", .macro_reveal);
        try stage_mod.saveAtomic(allocator, stage_path, &preset);
        try sample_assets.generateSampleFrames(allocator, frames_dir);

        const p_cap = try std.Io.Dir.path.join(allocator, &.{ frames_dir, "01-capture.png" });
        defer allocator.free(p_cap);
        const px: [64]u8 = @splat(80);
        try png_io.savePng(allocator, p_cap, 4, 4, &px, false);
        const captured = [_]capture_mod.CapturedState{
            .{ .id = "home", .label = "Home", .rel_path = "frames/01-capture.png", .t_sec = 0.0 },
        };
        try capture_mod.syncCapturedStatesIntoStage(allocator, dir_path, 1280, 720, &captured, true);

        for ([_][]const u8{ sample_assets.SAMPLE_STUDIO_FILE, sample_assets.SAMPLE_PALETTE_FILE }) |name| {
            const p = try std.Io.Dir.path.join(allocator, &.{ frames_dir, name });
            defer allocator.free(p);
            _ = try std.Io.Dir.cwd().statFile(io, p, .{});
        }
        var loaded = try stage_mod.loadFromFile(allocator, stage_path);
        defer loaded.deinit();
        try std.testing.expectEqualStrings("frames/01-capture.png", loaded.stage().states[0].source);
    }

    // 3. A value flag at the end is a missing value, not an unknown flag.
    for ([_][]const u8{ "--dir", "--out", "--scale", "--wait-ms", "--script", "--size" }) |flag| {
        const args = [_][]const u8{ "https://example.com", flag };
        try std.testing.expectError(error.MissingFlagValue, capture_mod.parseCliArgs(&args));
    }
}

test "WS-C: hard cuts land on the frame and scaled starters pass verify-cues" {
    const allocator = std.testing.allocator;
    var egl_probe = try initEglOrSkip();
    egl_probe.deinit();
    if (!(try hasFfmpegEncoder(allocator, "libx264"))) {
        if (strictIntegration()) return error.MissingLibx264Encoder;
        return error.SkipZigTest;
    }

    // 1. A hard cut on frame 12 at 24 fps measures 0 ms. Before the CFR-duplicate fix, films with a
    //    soundtrack decoded with a leading duplicate frame, so every visual cue read one frame late.
    {
        var s = stage_mod.makeScoredPreset("wsc-cut", .macro_reveal);
        s.meta.fps = 24;
        s.meta.duration_sec = 1.0;
        s.meta.resolution = .{ 640, 360 };
        const states = [_]stage_mod.UiState{
            .{ .id = "idle", .label = "Idle", .t_sec = 0.0, .source = "frames/01.png" },
            .{ .id = "palette", .label = "Palette", .t_sec = 0.5, .source = "frames/02.png", .transition = .{ .type = "cut", .duration_sec = 0.0 } },
        };
        const kfs = [_]stage_mod.Keyframe{
            .{ .id = "k0", .t_sec = 0.0, .camera = .{ .position = .{ 0.0, 0.0, 1.4 }, .target = .{ 0.0, 0.0, 0.0 } } },
            .{ .id = "k1", .t_sec = 1.0, .camera = .{ .position = .{ 0.0, 0.0, 1.4 }, .target = .{ 0.0, 0.0, 0.0 } } },
        };
        const cues = [_]stage_mod.Cue{
            .{ .id = "palette_open", .t_sec = 0.5, .kind = "state_cut", .expect = .{ .state_id = "palette", .luma_delta_min = 0.02, .tol_ms = 34.0 } },
        };
        s.states = &states;
        s.keyframes = &kfs;
        s.cues = &cues;

        var proj = try TestProject.init(&s);
        defer proj.deinit();
        const frames_dir = try proj.path(&.{"frames"});
        defer allocator.free(frames_dir);
        try safe_fs.ensureDirPath(frames_dir);
        const f1 = try proj.path(&.{ "frames", "01.png" });
        defer allocator.free(f1);
        const f2 = try proj.path(&.{ "frames", "02.png" });
        defer allocator.free(f2);
        try writeSolidTestPng(allocator, f1, 256, 144, .{ 20, 26, 36, 255 });
        try writeSolidTestPng(allocator, f2, 256, 144, .{ 232, 238, 248, 255 });
        const out = try proj.path(&.{ "out", "cut.mp4" });
        defer allocator.free(out);
        _ = try render_4k.run(allocator, .{ .project_dir = proj.dir_path, .out_path = out, .width = 256, .height = 144, .dof_taps = 8, .codec = .h264 });
        var rep = try verify_cues.verifyMedia(allocator, &s, out);
        defer rep.deinit(allocator);
        for (rep.cues) |cr| {
            if (!cr.passed) std.debug.print("WS-C cut: cue {s} delta={?d} reason={s}\n", .{ cr.id, cr.delta_ms, cr.reason });
        }
        if (!rep.ok) printVerifyReport(allocator, "WS-C cut", &rep);
        if (rep.loudness) |l| {
            if (!l.passed) std.debug.print("WS-C cut: loudness {s}\n", .{l.reason});
        }
        const on_frame = if (rep.cues[0].delta_ms) |d| @abs(d) <= 1.0 else false;
        try std.testing.expect(rep.ok);
        try std.testing.expect(on_frame);
    }

    // 2. Reduced sweep of the headline bug: scaled starters (6 s scored was 48-144 ms off and failed
    //    `dolly render`), the 2 s minimum with a camera-speed step at the cue, and an unscored length.
    {
        var proj = try TestProject.init(null);
        defer proj.deinit();
        const frames_dir = try proj.path(&.{"frames"});
        defer allocator.free(frames_dir);
        try safe_fs.ensureDirPath(frames_dir);
        try sample_assets.generateSampleFrames(allocator, frames_dir);

        const combos = [_]struct { stage_mod.PresetKind, bool, f64, u32 }{
            .{ .macro_reveal, true, 6.0, 24 },
            .{ .cinematic_orbit, true, 2.0, 60 },
            .{ .hero_tilt, false, 8.0, 30 },
        };
        for (combos) |c| {
            var built = try stage_mod.makePresetWithOptions(allocator, "wsc-sweep", c[0], c[1], c[2], c[3]);
            defer built.deinit();
            try stage_mod.saveAtomic(allocator, proj.stage_path, &built.stage);
            const out = try proj.path(&.{ "out", "sweep.mp4" });
            defer allocator.free(out);
            _ = try render_4k.run(allocator, .{ .project_dir = proj.dir_path, .out_path = out, .width = 320, .height = 180, .dof_taps = 8, .codec = .h264 });
            var rep = try verify_cues.verifyMedia(allocator, &built.stage, out);
            defer rep.deinit(allocator);
            for (rep.cues) |cr| {
                if (!cr.passed or rep.max_abs_delta_ms > 25.0) {
                    std.debug.print("WS-C sweep {s} scored={} d={d} fps={d}: cue {s} delta={?d} reason={s}\n", .{ @tagName(c[0]), c[1], c[2], c[3], cr.id, cr.delta_ms, cr.reason });
                }
            }
            if (!rep.ok or rep.max_abs_delta_ms > 25.0) {
                printVerifyReport(allocator, @tagName(c[0]), &rep);
                for (rep.cues) |cr| {
                    if (cr.passed or cr.measured_t_sec == null) continue;
                    const fps_f: f64 = @floatFromInt(c[3]);
                    const k0: usize = @intFromFloat(@max(0.0, (cr.expected_t_sec - 0.6) * fps_f));
                    printBlockDeltas(allocator, cr.id, out, k0, k0 + @as(usize, @intFromFloat(1.5 * fps_f)));
                }
            }
            try std.testing.expect(rep.ok);
            try std.testing.expect(rep.max_abs_delta_ms <= 25.0);
        }
    }
}

// ---- v0.3.0 review fixes: WS-C follow-ups ----

/// A project holding Dolly's unmodified starter frames plus one captured frame to replace them.
fn wscStarterProject(allocator: std.mem.Allocator, name: []const u8) !TestProject {
    const preset = stage_mod.makePreset(name, .macro_reveal);
    var proj = try TestProject.init(&preset);
    errdefer proj.deinit();
    const frames_dir = try proj.path(&.{"frames"});
    defer allocator.free(frames_dir);
    try safe_fs.ensureDirPath(frames_dir);
    try sample_assets.generateSampleFrames(allocator, frames_dir);
    const p_cap = try proj.path(&.{ "frames", "01-capture.png" });
    defer allocator.free(p_cap);
    const px: [64]u8 = @splat(80);
    try png_io.savePng(allocator, p_cap, 4, 4, &px, false);
    return proj;
}

fn wscStarterFramesPresent(allocator: std.mem.Allocator, proj: *const TestProject) ![2]bool {
    var present: [2]bool = undefined;
    for ([_][]const u8{ sample_assets.SAMPLE_STUDIO_FILE, sample_assets.SAMPLE_PALETTE_FILE }, 0..) |name, i| {
        const p = try proj.path(&.{ "frames", name });
        defer allocator.free(p);
        present[i] = if (std.Io.Dir.cwd().statFile(std.testing.io, p, .{})) |_| true else |_| false;
    }
    return present;
}

test "WS-C follow-up: capture re-checks for a live Studio right before deleting starter frames" {
    const allocator = std.testing.allocator;
    const captured = [_]capture_mod.CapturedState{
        .{ .id = "home", .label = "Home", .rel_path = "frames/01-capture.png", .t_sec = 0.0 },
    };

    const sock_dir = try makeShortTestSockDir(allocator, "wscprobe");
    defer {
        std.Io.Dir.cwd().deleteTree(std.testing.io, sock_dir) catch {};
        allocator.free(sock_dir);
    }
    const probe = capture_mod.LiveStudioProbe{ .ctx = @ptrCast(&sock_dir), .func = agent_bridge.liveStudioServing };

    // 1. No Studio when the capture starts; one opens before the sync. The start-of-capture answer
    //    (keep = false) is stale, and the cleanup-time probe keeps both starter frames.
    {
        var proj = try wscStarterProject(allocator, "cap-race");
        defer proj.deinit();
        try std.testing.expect(!probe.serving(allocator, proj.dir_path));

        const app = try studio_app.StudioApp.init(allocator, proj.dir_path);
        defer app.deinit();
        const layout_ctx = try kiln.layout.clay.LayoutContext.init(allocator, .{ .width = 640, .height = 360, .max_elements = 4096 }, WsmLiveRig.measure, null);
        defer layout_ctx.deinit();
        const host = try agent_bridge.LiveStudioHost.init(allocator, app, layout_ctx, .{
            .dir_override = sock_dir,
            .resilient = false,
            .renderer = null,
            .fb_w = 640,
            .fb_h = 360,
            .logical_w = 640,
            .logical_h = 360,
        });
        defer host.deinit();
        try std.testing.expect(host.hasServer());
        try std.testing.expect(probe.serving(allocator, proj.dir_path));

        try capture_mod.syncCapturedStatesIntoStageGuarded(allocator, proj.dir_path, 1280, 720, &captured, .{
            .keep = false,
            .live_studio_probe = probe,
        });
        const present = try wscStarterFramesPresent(allocator, &proj);
        try std.testing.expect(present[0] and present[1]);
        var loaded = try stage_mod.loadFromFile(allocator, proj.stage_path);
        defer loaded.deinit();
        try std.testing.expectEqualStrings("frames/01-capture.png", loaded.stage().states[0].source);
    }

    // 2. Control: with no Studio at cleanup time the same probe lets the cleanup run.
    {
        var proj = try wscStarterProject(allocator, "cap-clean");
        defer proj.deinit();
        try capture_mod.syncCapturedStatesIntoStageGuarded(allocator, proj.dir_path, 1280, 720, &captured, .{
            .keep = false,
            .live_studio_probe = probe,
        });
        const present = try wscStarterFramesPresent(allocator, &proj);
        try std.testing.expect(!present[0] and !present[1]);
    }
}

test "WS-C follow-up: capture numeric flags parse strictly" {
    const Case = struct { []const u8, []const u8, anyerror };
    const rejects = [_]Case{
        .{ "--size", "1280x720xBAD", error.InvalidSize },
        .{ "--size", "1280x720x", error.InvalidSize },
        .{ "--size", "1_280x720", error.InvalidSize },
        .{ "--size", "+1280x720", error.InvalidSize },
        .{ "--size", "0x10x720", error.InvalidSize },
        .{ "--size", "1280X720", error.InvalidSize },
        .{ "--size", "1280x", error.InvalidSize },
        .{ "--size", "0x720", error.InvalidSize },
        .{ "--size", "1280 x720", error.InvalidSize },
        .{ "--wait-ms", "1_0", error.InvalidWaitMs },
        .{ "--wait-ms", "+10", error.InvalidWaitMs },
        .{ "--wait-ms", "0x10", error.InvalidWaitMs },
        .{ "--wait-ms", "1e3", error.InvalidWaitMs },
        .{ "--wait-ms", "-1", error.InvalidWaitMs },
        .{ "--scale", "3_", error.InvalidScale },
        .{ "--scale", "+4", error.InvalidScale },
        .{ "--scale", "2.5", error.InvalidScale },
        .{ "--scale", "-1", error.InvalidScale },
        .{ "--scale", "4294967296", error.InvalidScale },
    };
    for (rejects) |c| {
        const args = [_][]const u8{ "https://example.com", c[0], c[1] };
        try std.testing.expectError(c[2], capture_mod.parseCliArgs(&args));
    }

    const ok_args = [_][]const u8{ "https://example.com", "--size", "1440x900", "--scale", "4", "--wait-ms", "0" };
    const opts = try capture_mod.parseCliArgs(&ok_args);
    try std.testing.expectEqual(@as(u32, 1440), opts.width);
    try std.testing.expectEqual(@as(u32, 900), opts.height);
    try std.testing.expectEqual(@as(u32, 4), opts.scale);
    try std.testing.expectEqual(@as(u32, 0), opts.wait_ms);

    // v0.2.0 passed any whole scale straight to Chromium (0 keeps the browser's own); every
    // value that worked still does.
    for ([_][]const u8{ "0", "1", "2", "5", "8", "9", "16", "4294967295" }) |sc| {
        const sc_args = [_][]const u8{ "https://example.com", "--scale", sc };
        const o = try capture_mod.parseCliArgs(&sc_args);
        try std.testing.expectEqual(try std.fmt.parseInt(u32, sc, 10), o.scale);
    }
}

test "WS-C follow-up: past-end warnings follow the rendered frame grid" {
    const allocator = std.testing.allocator;
    const t47: f64 = 47.0 / 24.0; // ≈ 1.9583 s: frame 47, which a 1.96 s film (47 frames) never shows

    var s = stage_mod.makeScoredPreset("grid", .macro_reveal);
    s.meta.fps = 24;
    const states = [_]stage_mod.UiState{
        .{ .id = "idle", .t_sec = 0.0, .source = "frames/01.png" },
        .{ .id = "late", .t_sec = t47, .source = "frames/02.png" },
    };
    const cues = [_]stage_mod.Cue{
        .{ .id = "start", .t_sec = 0.0, .kind = "marker" },
        .{ .id = "late_cut", .t_sec = t47, .kind = "state_cut", .expect = .{ .state_id = "late" } },
    };
    // The terminal keyframe sits at the declared duration, a fraction of a frame after the
    // film's last frame: that is the normal end pose, not a stranded keyframe.
    const kfs = [_]stage_mod.Keyframe{
        .{ .id = "k0", .t_sec = 0.0, .camera = .{ .position = .{ 0.0, 0.0, 1.4 }, .target = .{ 0.0, 0.0, 0.0 } } },
        .{ .id = "k1", .t_sec = 1.96, .camera = .{ .position = .{ 0.0, 0.0, 1.2 }, .target = .{ 0.0, 0.0, 0.0 } } },
    };
    s.states = &states;
    s.cues = &cues;
    s.keyframes = &kfs;
    // A tone that starts on frame 47 is silent (the audio ends with the frames); a noise bed that
    // ends at the declared duration is fine.
    const stems = try allocator.dupe(stage_mod.AudioStem, s.audio.?.stems.?);
    defer allocator.free(stems);
    var stems_out: std.ArrayList(stage_mod.AudioStem) = .empty;
    defer stems_out.deinit(allocator);
    for (stems) |st| {
        var copy = st;
        switch (copy.source) {
            .tone => |*tn| {
                tn.start_sec = t47;
                tn.end_sec = null;
            },
            .noise => |*ns| ns.end_sec = 1.96,
            else => continue, // drop hit stems so only the two envelopes are judged
        }
        try stems_out.append(allocator, copy);
    }
    s.audio.?.stems = stems_out.items;

    // 1. The shared definition: one state, one cue and one stem past the end; the terminal
    //    keyframe and the noise bed ending at 1.96 s are not.
    {
        const past = stage_mod.pastEnd(&s, 1.96, 24);
        try std.testing.expectEqual(@as(usize, 0), past.keyframes);
        try std.testing.expectEqual(@as(usize, 1), past.states);
        try std.testing.expectEqual(@as(usize, 1), past.cues);
        try std.testing.expectEqual(@as(usize, 1), past.stem_ends);
        // One frame longer (48 frames) reaches frame 47: nothing is stranded.
        try std.testing.expect(!stage_mod.pastEnd(&s, 2.0, 24).any());
    }

    // 1b. Audio beats play on the sample clock, which runs to the film's end (47/24 s): a beat
    //     after the last frame but before that end is still heard; one at the end is not.
    {
        var a = s;
        const beats = [_]stage_mod.Cue{
            .{ .id = "heard", .t_sec = 1.95, .kind = "audio_beat" },
            .{ .id = "gone", .t_sec = t47, .kind = "audio_beat" },
        };
        a.cues = &beats;
        try std.testing.expectEqual(@as(usize, 1), stage_mod.pastEnd(&a, 1.96, 24).cues);
        a.cues = beats[0..1];
        try std.testing.expectEqual(@as(usize, 0), stage_mod.pastEnd(&a, 1.96, 24).cues);
        // The same time as a visual cue has no frame left to land on.
        const cut = [_]stage_mod.Cue{.{ .id = "cut", .t_sec = 1.95, .kind = "state_cut" }};
        a.cues = &cut;
        try std.testing.expectEqual(@as(usize, 1), stage_mod.pastEnd(&a, 1.96, 24).cues);
    }

    // 2. MCP `set_meta` uses it: `duration_sec: 1.96` at 24 fps warns about the state and cue.
    {
        var plain = s;
        plain.schema_version = "0.1";
        plain.audio = null;
        var proj = try TestProject.init(&plain);
        defer proj.deinit();
        var srv = try mcp_server.McpServer.init(allocator, proj.dir_path);
        defer srv.deinit();
        var r = try wsmCallTool(&srv, "act", "{\"action\":\"set_meta\",\"duration_sec\":1.96}");
        defer r.deinit();
        try std.testing.expect(!r.is_error);
        var body = try wsmParse(r.text);
        defer body.deinit();
        try std.testing.expectEqualStrings("timeline_past_duration", body.value.object.get("warning").?.string);
        const warnings = body.value.object.get("warnings").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), warnings.len);
        try std.testing.expectEqualStrings("states_past_end", warnings[0].string);
        try std.testing.expectEqualStrings("cues_past_end", warnings[1].string);
    }
}

test "WS-C follow-up: set_meta rejects wrong JSON types and fractional fps without writing" {
    const allocator = std.testing.allocator;
    const preset = stage_mod.makePreset("meta-types", .macro_reveal);
    var proj = try TestProject.init(&preset);
    defer proj.deinit();
    const io = safe_fs.defaultIo();
    const original = try std.Io.Dir.cwd().readFileAlloc(io, proj.stage_path, allocator, .limited(1024 * 1024));
    defer allocator.free(original);

    var srv = try mcp_server.McpServer.init(allocator, proj.dir_path);
    defer srv.deinit();

    const rejected = [_][]const u8{
        "{\"action\":\"set_meta\",\"fps\":24.9}",
        "{\"action\":\"set_meta\",\"fps\":\"24\"}",
        "{\"action\":\"set_meta\",\"fps\":null}",
        "{\"action\":\"set_meta\",\"duration_sec\":\"3\"}",
        "{\"action\":\"set_meta\",\"duration_sec\":true}",
        // A valid value never applies alongside a rejected one.
        "{\"action\":\"set_meta\",\"duration_sec\":3.0,\"fps\":30.5}",
        "{\"action\":\"set_meta\",\"duration_sec\":[3],\"fps\":24}",
    };
    for (rejected) |args| {
        var r = try wsmCallTool(&srv, "act", args);
        defer r.deinit();
        if (!r.is_error) std.debug.print("set_meta accepted {s}: {s}\n", .{ args, r.text });
        try std.testing.expect(r.is_error);
        const now = try std.Io.Dir.cwd().readFileAlloc(io, proj.stage_path, allocator, .limited(1024 * 1024));
        defer allocator.free(now);
        try std.testing.expectEqualStrings(original, now);
    }

    // An integer-valued float is the integer.
    {
        var r = try wsmCallTool(&srv, "act", "{\"action\":\"set_meta\",\"fps\":24.0}");
        defer r.deinit();
        try std.testing.expect(!r.is_error);
        var after = try stage_mod.loadFromFile(allocator, proj.stage_path);
        defer after.deinit();
        try std.testing.expectEqual(@as(u32, 24), after.stage().meta.fps);
        try std.testing.expectEqualStrings("0.1", after.stage().schema_version);
    }
}

test "pipeline normal-incidence Schlick Fresnel produces no NaN black-square bloom artifact (#23)" {
    const allocator = std.testing.allocator;
    var egl = try initEglOrSkip();
    defer egl.deinit();
    const caps = gl_mod.GlCaps.queryLive();

    const w: u32 = 1920;
    const h: u32 = 1080;
    var pipeline = try pipe_mod.Pipeline.init(caps, w, h);
    defer pipeline.deinit();

    const tw: u32 = 256;
    const th: u32 = 144;
    const tex_px = try allocator.alloc(u8, tw * th * 4);
    defer allocator.free(tex_px);
    for (0..tw * th) |i| {
        tex_px[i * 4 + 0] = 240;
        tex_px[i * 4 + 1] = 240;
        tex_px[i * 4 + 2] = 240;
        tex_px[i * 4 + 3] = 255;
    }

    var ui_tex = try tex_mod.UiTexture.uploadRgbaLinearMips(allocator, tw, th, tex_px, caps);
    defer ui_tex.deinit();
    const state_textures = [_]tex_mod.UiTexture{ ui_tex, ui_tex };

    var s = stage_mod.makePreset("fresnel-nan-repro", .macro_reveal);
    s.surface.virtual_resolution = .{ 1440, 810 };
    s.surface.subpixel_layout = "oled_stripe";
    s.lens.focal_length_mm = 85.0;
    // Place camera perpendicularly facing the center of the UI plane so
    // normalize(uCamPos - vWorldPos) hits exact (0, 0, 1) on the plane.
    var kfs = [_]stage_mod.Keyframe{.{
        .id = "normal_incidence",
        .t_sec = 0.0,
        .easing = "linear",
        .camera = .{
            .position = .{ 0.0, 0.01, 3.15 },
            .target = .{ 0.0, 0.0, 0.0 },
            .roll_deg = 0.0,
        },
        .overrides = .{
            .focus_point_uv = .{ 0.48, 0.46 },
            .aperture_fstop = 3.4,
        },
    }};
    s.keyframes = &kfs;

    const buf = try allocator.alloc(u8, w * h * 4);
    defer allocator.free(buf);

    for ([_]f32{ 0.22, 0.0 }) |bloom_intensity| {
        s.film.bloom_intensity = bloom_intensity;
        const eval = timeline_mod.evaluate(&s, 0.0, 0, 16.0 / 9.0);
        const out = pipeline.renderFrame(&s, &eval, &state_textures, .film, .{ .dof_taps = 32 }, false);
        pipeline.readbackRgba8(out.fbo, buf);

        // Every pixel inside the central 50% of the frame lies well inside the uniform bright UI plane.
        var dark_count: usize = 0;
        var y: u32 = h / 4;
        while (y < (h * 3) / 4) : (y += 1) {
            var x: u32 = w / 4;
            while (x < (w * 3) / 4) : (x += 1) {
                const idx = (@as(usize, y) * w + x) * 4;
                if (buf[idx + 0] < 120 or buf[idx + 1] < 120 or buf[idx + 2] < 120) {
                    dark_count += 1;
                }
            }
        }
        try std.testing.expectEqual(@as(usize, 0), dark_count);
    }
}

test "pipeline 4K DoF optimization: odd viewports, resize, transparent/opaque determinism, and RGBA16F gather fallback" {
    const allocator = std.testing.allocator;
    var egl = try initEglOrSkip();
    defer egl.deinit();
    const caps = gl_mod.GlCaps.queryLive();
    const gl = gl_mod.c;

    while (gl.glGetError() != gl.GL_NO_ERROR) {}

    // Exercise odd non-tile-aligned viewport dimensions and resize() transitions (including >24px CoC mip-1 path).
    var pipeline = try pipe_mod.Pipeline.init(caps, 333, 191);
    defer pipeline.deinit();
    try std.testing.expectEqual(@as(gl.GLenum, gl.GL_NO_ERROR), gl.glGetError());

    const tw: u32 = 160;
    const th: u32 = 90;
    const tex_px = try allocator.alloc(u8, tw * th * 4);
    defer allocator.free(tex_px);
    for (0..th) |y| {
        for (0..tw) |x| {
            const idx = (y * tw + x) * 4;
            tex_px[idx + 0] = @intCast((x * 255) / (tw - 1));
            tex_px[idx + 1] = @intCast((y * 255) / (th - 1));
            tex_px[idx + 2] = if (((x / 8) ^ (y / 8)) & 1 == 0) 230 else 45;
            tex_px[idx + 3] = 255;
        }
    }

    var ui_tex = try tex_mod.UiTexture.uploadRgbaLinearMips(allocator, tw, th, tex_px, caps);
    defer ui_tex.deinit();
    const state_textures = [_]tex_mod.UiTexture{ ui_tex, ui_tex };

    var s = stage_mod.makePreset("dof-opt-edge", .focus_rack);
    s.surface.subpixel_layout = "oled_stripe";
    s.lens.max_coc_px = 48.0; // triggers half-res mip-1 far-field sampling (>24px)
    s.film.axial_ca = 0.08;
    const eval = timeline_mod.evaluate(&s, 0.5, 12, 333.0 / 191.0);

    // 1. Opaque + transparent + passes + stage at odd viewport size, verifying determinism & GL_NO_ERROR.
    const buf_a = try allocator.alloc(u8, 333 * 191 * 4);
    defer allocator.free(buf_a);
    const buf_b = try allocator.alloc(u8, 333 * 191 * 4);
    defer allocator.free(buf_b);

    const out_a = pipeline.renderFrame(&s, &eval, &state_textures, .film, .{ .dof_taps = 64, .enable_held_skip = false }, false);
    pipeline.readbackRgba8(out_a.fbo, buf_a);
    const out_b = pipeline.renderFrame(&s, &eval, &state_textures, .film, .{ .dof_taps = 64, .enable_held_skip = false }, false);
    pipeline.readbackRgba8(out_b.fbo, buf_b);
    try std.testing.expectEqualSlices(u8, buf_a, buf_b);

    // Transparent mode on a pulled-back frame must produce straight alpha (both empty backdrop and opaque plane).
    var s_pull = stage_mod.makePreset("dof-opt-pullback", .macro_reveal);
    s_pull.lens.max_coc_px = 48.0;
    const eval_pull = timeline_mod.evaluate(&s_pull, 3.6, 216, 333.0 / 191.0);
    const out_tr = pipeline.renderFrame(&s_pull, &eval_pull, &state_textures, .film, .{ .dof_taps = 64, .enable_held_skip = false }, true);
    pipeline.readbackRgba8(out_tr.fbo, buf_a);
    var zero_alpha: usize = 0;
    var full_alpha: usize = 0;
    for (0..333 * 191) |i| {
        const a = buf_a[i * 4 + 3];
        if (a == 0) zero_alpha += 1;
        if (a == 255) full_alpha += 1;
    }
    try std.testing.expect(zero_alpha > 100);
    try std.testing.expect(full_alpha > 100);

    _ = pipeline.renderFrame(&s, &eval, &state_textures, .passes, .{ .dof_taps = 32, .enable_held_skip = false }, false);
    _ = pipeline.renderFrame(&s, &eval, &state_textures, .stage, .{ .dof_taps = 32, .enable_held_skip = false }, false);
    try std.testing.expectEqual(@as(gl.GLenum, gl.GL_NO_ERROR), gl.glGetError());

    // 2. Resize to another odd size AND verify RGBA16F gather fallback matches R11F within tiny quantization tolerance.
    try pipeline.resize(517, 293);
    const eval2 = timeline_mod.evaluate(&s, 0.5, 12, 517.0 / 293.0);
    const fb_r11f = try allocator.alloc(u8, 517 * 293 * 4);
    defer allocator.free(fb_r11f);
    const fb_f16 = try allocator.alloc(u8, 517 * 293 * 4);
    defer allocator.free(fb_f16);

    const out_r11f = pipeline.renderFrame(&s, &eval2, &state_textures, .film, .{ .dof_taps = 64, .enable_held_skip = false }, false);
    pipeline.readbackRgba8(out_r11f.fbo, fb_r11f);

    // Force RGBA16F fallback path and re-create targets.
    pipeline.gather_uses_r11f = false;
    pipeline.width = 0;
    try pipeline.resize(517, 293);
    const out_f16 = pipeline.renderFrame(&s, &eval2, &state_textures, .film, .{ .dof_taps = 64, .enable_held_skip = false }, false);
    pipeline.readbackRgba8(out_f16.fbo, fb_f16);
    try std.testing.expectEqual(@as(gl.GLenum, gl.GL_NO_ERROR), gl.glGetError());

    var max_diff: u8 = 0;
    for (fb_r11f, fb_f16) |a, b| {
        const d: u8 = if (a >= b) a - b else b - a;
        if (d > max_diff) max_diff = d;
    }
    try std.testing.expect(max_diff <= 2);
}

test "MCP headless kiln_act surfaces flushSave failure and rolls back in-memory mutation" {
    const allocator = std.testing.allocator;
    const preset = stage_mod.makePreset("mcp-save-err", .macro_reveal);
    var proj = try TestProject.init(&preset);
    defer proj.deinit();

    var srv = try mcp_server.McpServer.initWithOptions(allocator, proj.dir_path, .{ .attach_mode = .headless });
    defer srv.deinit();

    // Warm up the headless Studio app and read the initial focal length.
    {
        var r = try wsmCallTool(&srv, "kiln_snapshot", "{}");
        defer r.deinit();
        try std.testing.expect(!r.is_error);
    }
    const app = srv.cpu_app.?;
    const orig_focal = app.session.current.lens.focal_length_mm;

    // Replace stage.json with a symlink to a copy holding identical bytes so `pollExternalReload`
    // sees no external edit while `saveAtomic` (`writeFileAtomicNoSymlink`) fails closed even as root.
    const stage_path = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "stage.json" });
    defer allocator.free(stage_path);
    const backing_path = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "stage-backing.json" });
    defer allocator.free(backing_path);
    const io = safe_fs.defaultIo();
    try std.Io.Dir.cwd().rename(stage_path, std.Io.Dir.cwd(), backing_path, io);
    try std.Io.Dir.cwd().symLink(io, "stage-backing.json", stage_path, .{});

    {
        var r = try wsmCallTool(&srv, "kiln_act", "{\"action\":\"adjust\",\"target\":\"lens.focal_length\",\"delta\":10.0}");
        defer r.deinit();
        try std.testing.expect(std.mem.find(u8, r.text, "\"ok\":false") != null);
        try std.testing.expect(std.mem.find(u8, r.text, "SymlinkNotAllowed") != null);
    }

    // In-memory state must have rolled back cleanly and not stay dirty for subsequent reads.
    try std.testing.expectApproxEqAbs(orig_focal, app.session.current.lens.focal_length_mm, 1e-4);
    try std.testing.expect(!app.session.dirty);
    try std.testing.expectEqual(@as(usize, 0), app.session.undo_stack.items.len);

    // Subsequent read-only snapshot succeeds cleanly without failing on stale dirty state.
    {
        var r = try wsmCallTool(&srv, "kiln_snapshot", "{}");
        defer r.deinit();
        try std.testing.expect(!r.is_error);
        try std.testing.expect(std.mem.find(u8, r.text, "\"ok\":false") == null);
    }

    // Disk stage.json remains untouched.
    var disk = try stage_mod.loadFromFile(allocator, stage_path);
    defer disk.deinit();
    try std.testing.expectApproxEqAbs(orig_focal, disk.stage().lens.focal_length_mm, 1e-4);

    // `act set_param` and `act set_meta` must also roll back in-memory state and clear `dirty`
    // when `flushSave()` fails, leaving subsequent read-only `kiln_snapshot` calls healthy.
    const orig_dur = srv.session.current.meta.duration_sec;
    {
        var r = try wsmCallTool(&srv, "act", "{\"action\":\"set_param\",\"param\":\"lens.focal_length_mm\",\"value\":92}");
        defer r.deinit();
        try std.testing.expect(r.is_error);
        try std.testing.expect(std.mem.find(u8, r.text, "SymlinkNotAllowed") != null);
        try std.testing.expectApproxEqAbs(orig_focal, srv.session.current.lens.focal_length_mm, 1e-4);
        try std.testing.expect(!srv.session.dirty);
    }
    {
        var r = try wsmCallTool(&srv, "act", "{\"action\":\"set_meta\",\"duration_sec\":6.0}");
        defer r.deinit();
        try std.testing.expect(r.is_error);
        try std.testing.expect(std.mem.find(u8, r.text, "SymlinkNotAllowed") != null);
        try std.testing.expectApproxEqAbs(orig_dur, srv.session.current.meta.duration_sec, 1e-4);
        try std.testing.expect(!srv.session.dirty);
    }
    {
        var r = try wsmCallTool(&srv, "kiln_snapshot", "{}");
        defer r.deinit();
        try std.testing.expect(!r.is_error);
        try std.testing.expect(std.mem.find(u8, r.text, "\"ok\":false") == null);
    }
}

test "Issues #27 & #28: 4K DoF halo matches 1080p reach and transparent edge alpha falls off monotonically" {
    const allocator = std.testing.allocator;
    var egl = try initEglOrSkip();
    defer egl.deinit();
    const caps = gl_mod.GlCaps.queryLive();
    const gl = gl_mod.c;

    while (gl.glGetError() != gl.GL_NO_ERROR) {}

    var pipeline = try pipe_mod.Pipeline.init(caps, 1920, 1080);
    defer pipeline.deinit();

    // Solid white UI plane texture matching the #27/#28 repro.
    const tex_w: u32 = 128;
    const tex_h: u32 = 72;
    const white = try allocator.alloc(u8, tex_w * tex_h * 4);
    defer allocator.free(white);
    @memset(white, 255);
    var ui_tex = try tex_mod.UiTexture.uploadRgbaLinearMips(allocator, tex_w, tex_h, white, caps);
    defer ui_tex.deinit();
    const state_textures = [_]tex_mod.UiTexture{ui_tex};

    const states = [_]stage_mod.UiState{.{
        .id = "white",
        .label = "White",
        .t_sec = 0.0,
        .source = "frames/white.png",
        .transition = .{ .type = "cut", .duration_sec = 0.0 },
    }};
    var kfs = [_]stage_mod.Keyframe{.{
        .id = "k",
        .t_sec = 0.0,
        .camera = .{ .position = .{ 0.0, 0.0, 0.6 }, .target = .{ 0.0, 0.0, 0.0 } },
    }};
    var s = stage_mod.makePreset("dof-27-28", .macro_reveal);
    s.stage.background_mode = "void";
    s.stage.background_color = .{ 0.0, 0.0, 0.0 };
    s.stage.plane_width_m = 0.12;
    s.stage.corner_radius_px = 0.0;
    s.stage.bezel_mm = 0.0;
    s.lens.focal_length_mm = 85.0;
    s.lens.aperture_fstop = 1.4;
    s.lens.focus_distance_m = 3.0;
    s.lens.max_coc_px = 96.0;
    s.surface.subpixel_strength = 0.0;
    s.surface.glass_reflectivity = 0.0;
    s.surface.light_pool_intensity = 0.0;
    s.film.bloom_intensity = 0.0;
    s.film.exposure_ev = 0.0;
    s.film.vignette = 0.0;
    s.film.grain_amount = 0.0;
    s.film.chromatic_aberration = 0.0;
    s.film.axial_ca = 0.0;
    s.states = &states;
    s.keyframes = &kfs;

    const Helper = struct {
        fn rowStripMean(buf: []const u8, w: u32, h: u32, x: u32, channel: usize) f32 {
            const cy = h / 2;
            var sum: f32 = 0.0;
            var count: f32 = 0.0;
            var dy: i32 = -2;
            while (dy <= 2) : (dy += 1) {
                const y: u32 = @intCast(@as(i32, @intCast(cy)) + dy);
                sum += @as(f32, @floatFromInt(buf[(y * w + x) * 4 + channel])) / 255.0;
                count += 1.0;
            }
            return sum / count;
        }
    };

    const fb_1080 = try allocator.alloc(u8, 1920 * 1080 * 4);
    defer allocator.free(fb_1080);
    const fb_1080_a = try allocator.alloc(u8, 1920 * 1080 * 4);
    defer allocator.free(fb_1080_a);
    const fb_2160 = try allocator.alloc(u8, 3840 * 2160 * 4);
    defer allocator.free(fb_2160);
    const fb_2160_a = try allocator.alloc(u8, 3840 * 2160 * 4);
    defer allocator.free(fb_2160_a);

    const eval = timeline_mod.evaluate(&s, 0.0, 0, 16.0 / 9.0);
    const q = pipe_mod.RenderQuality{ .dof_taps = 256, .enable_held_skip = false };

    // 1080p opaque + transparent
    const o1 = pipeline.renderFrame(&s, &eval, &state_textures, .film, q, false);
    pipeline.readbackRgba8(o1.fbo, fb_1080);
    const t1 = pipeline.renderFrame(&s, &eval, &state_textures, .film, q, true);
    pipeline.readbackRgba8(t1.fbo, fb_1080_a);

    // 2160p opaque + transparent
    try pipeline.resize(3840, 2160);
    const o2 = pipeline.renderFrame(&s, &eval, &state_textures, .film, q, false);
    pipeline.readbackRgba8(o2.fbo, fb_2160);
    const t2 = pipeline.renderFrame(&s, &eval, &state_textures, .film, q, true);
    pipeline.readbackRgba8(t2.fbo, fb_2160_a);
    try std.testing.expectEqual(@as(gl.GLenum, gl.GL_NO_ERROR), gl.glGetError());

    // #27: 2160p outer halo (x = 496..512 in 1080p units, >128px out at 4K) must not be clipped to 0,
    // and must match 1080p scaled 2x across the entire edge profile (476..640).
    try std.testing.expect(Helper.rowStripMean(fb_2160, 3840, 2160, 500 * 2, 0) > 0.20);
    var x: u32 = 476;
    while (x <= 640) : (x += 4) {
        const l1 = Helper.rowStripMean(fb_1080, 1920, 1080, x, 0);
        const l2 = Helper.rowStripMean(fb_2160, 3840, 2160, x * 2, 0);
        try std.testing.expect(@abs(l1 - l2) <= 0.035);
    }

    // #28 (near-field): transparent alpha must rise monotonically across the plane's left edge
    // at both 1080p and 2160p with no cliff (previously dropped 0.84 -> 0.52 at x ~= 578),
    // and 1080p vs 2160p alpha profiles must match.
    var prev_a1 = Helper.rowStripMean(fb_1080_a, 1920, 1080, 470, 3);
    var prev_a2 = Helper.rowStripMean(fb_2160_a, 3840, 2160, 470 * 2, 3);
    try std.testing.expect(prev_a1 < 0.02);
    try std.testing.expect(prev_a2 < 0.02);
    x = 472;
    while (x <= 680) : (x += 2) {
        const a1 = Helper.rowStripMean(fb_1080_a, 1920, 1080, x, 3);
        const a2 = Helper.rowStripMean(fb_2160_a, 3840, 2160, x * 2, 3);
        try std.testing.expect(a1 >= prev_a1 - 0.02);
        try std.testing.expect(a2 >= prev_a2 - 0.02);
        try std.testing.expect(@abs(a1 - prev_a1) < 0.04);
        try std.testing.expect(@abs(a2 - prev_a2) < 0.04);
        try std.testing.expect(@abs(a1 - a2) <= 0.035);
        prev_a1 = a1;
        prev_a2 = a2;
    }
    try std.testing.expect(prev_a1 > 0.96);
    try std.testing.expect(prev_a2 > 0.96);

    // #28 (far-field): plane behind focus must also fall off smoothly with no edge cliff.
    try pipeline.resize(1920, 1080);
    s.lens.focus_distance_m = 0.28;
    kfs[0].camera.position = .{ 0.0, 0.0, 0.6 };
    const eval_far = timeline_mod.evaluate(&s, 0.0, 0, 16.0 / 9.0);
    const tf = pipeline.renderFrame(&s, &eval_far, &state_textures, .film, q, true);
    pipeline.readbackRgba8(tf.fbo, fb_1080_a);
    try std.testing.expectEqual(@as(gl.GLenum, gl.GL_NO_ERROR), gl.glGetError());

    var prev_af = Helper.rowStripMean(fb_1080_a, 1920, 1080, 470, 3);
    try std.testing.expect(prev_af < 0.02);
    var saw_mid = false;
    x = 472;
    while (x <= 680) : (x += 2) {
        const af = Helper.rowStripMean(fb_1080_a, 1920, 1080, x, 3);
        try std.testing.expect(af >= prev_af - 0.02);
        try std.testing.expect(@abs(af - prev_af) < 0.04);
        if (af > 0.25 and af < 0.75) saw_mid = true;
        prev_af = af;
    }
    try std.testing.expect(saw_mid);
    try std.testing.expect(prev_af > 0.96);
}

test "Issue #30: camera ride offset mode matches equivalent absolute ride and override lint fires cleanly" {
    const allocator = std.testing.allocator;

    // 1. Validation & stage.json round-trip for `mode: "offset"` and invalid mode rejection.
    {
        var s = stage_mod.makeScoredPreset("ride-mode-rt", .macro_reveal);
        const rides = [_]stage_mod.AudioRide{.{
            .param = "gain_db",
            .from = "camera.speed",
            .mode = "offset",
            .in = .{ 0.0, 2.0 },
            .out = .{ 0.0, 6.0 },
            .curve = "lin",
        }};
        const stems = [_]stage_mod.AudioStem{.{
            .id = "drone",
            .source = .{ .tone = .{ .wave = "saw", .notes = &.{"A1"} } },
            .gain_db = -12.0,
            .rides = &rides,
        }};
        s.audio.?.stems = &stems;

        const bytes = try stage_mod.serializeAlloc(allocator, &s);
        defer allocator.free(bytes);
        var loaded = try stage_mod.loadFromSlice(allocator, bytes);
        defer loaded.deinit();
        try std.testing.expectEqualStrings("offset", loaded.stage().audio.?.stems.?[0].rides[0].effectiveMode());

        // Invalid ride mode must be rejected by validate().
        var bad_ride = rides[0];
        bad_ride.mode = "relative";
        const bad_rides = [_]stage_mod.AudioRide{bad_ride};
        var bad_stem = stems[0];
        bad_stem.rides = &bad_rides;
        const bad_stems = [_]stage_mod.AudioStem{bad_stem};
        s.audio.?.stems = &bad_stems;
        try std.testing.expectError(error.InvalidRideMode, s.validate());
    }

    // 2. Offset gain_db (-12 base + [0, 6]) must produce the exact same master_sha256 as absolute [-12, -6]
    //    and emit zero `ride_overrides_base` lint flags; whereas non-default base + absolute ride MUST emit it.
    var s_base = stage_mod.makeScoredPreset("ride-mode-eq", .macro_reveal);
    s_base.audio.?.master.?.normalize = false;
    var proj = try TestProject.init(&s_base);
    defer proj.deinit();

    const offset_rides = [_]stage_mod.AudioRide{
        .{ .param = "gain_db", .from = "camera.speed", .mode = "offset", .in = .{ 0.0, 2.0 }, .out = .{ 0.0, 6.0 }, .curve = "lin" },
        .{ .param = "lowpass_hz", .from = "camera.speed", .mode = "offset", .in = .{ 0.0, 2.0 }, .out = .{ 0.5, 2.0 }, .curve = "exp" },
        .{ .param = "pan", .from = "camera.speed", .mode = "offset", .in = .{ 0.0, 2.0 }, .out = .{ -0.25, 0.25 }, .curve = "lin" },
    };
    const abs_equiv_rides = [_]stage_mod.AudioRide{
        .{ .param = "gain_db", .from = "camera.speed", .mode = "absolute", .in = .{ 0.0, 2.0 }, .out = .{ -12.0, -6.0 }, .curve = "lin" },
        .{ .param = "lowpass_hz", .from = "camera.speed", .mode = "absolute", .in = .{ 0.0, 2.0 }, .out = .{ 500.0, 2000.0 }, .curve = "exp" },
        .{ .param = "pan", .from = "camera.speed", .mode = "absolute", .in = .{ 0.0, 2.0 }, .out = .{ 0.0, 0.5 }, .curve = "lin" },
    };
    const stems_off = [_]stage_mod.AudioStem{.{
        .id = "drone",
        .source = .{ .tone = .{ .wave = "saw", .notes = &.{"A1"} } },
        .gain_db = -12.0,
        .lowpass_hz = 1000.0,
        .pan = 0.25,
        .rides = &offset_rides,
    }};
    const stems_abs = [_]stage_mod.AudioStem{.{
        .id = "drone",
        .source = .{ .tone = .{ .wave = "saw", .notes = &.{"A1"} } },
        .gain_db = 0.0,
        .lowpass_hz = null,
        .pan = 0.0,
        .rides = &abs_equiv_rides,
    }};
    const stems_shadow = [_]stage_mod.AudioStem{.{
        .id = "drone",
        .source = .{ .tone = .{ .wave = "saw", .notes = &.{"A1"} } },
        .gain_db = -12.0,
        .lowpass_hz = 1000.0,
        .pan = 0.25,
        .rides = &abs_equiv_rides,
    }};

    var s_off = s_base;
    s_off.audio.?.stems = &stems_off;
    var b_off = try audio_mixer.bounce(allocator, &s_off, proj.dir_path, null, null);
    defer b_off.deinit(allocator);
    var b_off2 = try audio_mixer.bounce(allocator, &s_off, proj.dir_path, null, null);
    defer b_off2.deinit(allocator);

    var s_abs = s_base;
    s_abs.audio.?.stems = &stems_abs;
    var b_abs = try audio_mixer.bounce(allocator, &s_abs, proj.dir_path, null, null);
    defer b_abs.deinit(allocator);

    var s_shadow = s_base;
    s_shadow.audio.?.stems = &stems_shadow;
    var b_shadow = try audio_mixer.bounce(allocator, &s_shadow, proj.dir_path, null, null);
    defer b_shadow.deinit(allocator);

    // Determinism of offset mode + exact sample equivalence against equivalent absolute ride.
    try std.testing.expectEqualStrings(&b_off.report.master_sha256, &b_off2.report.master_sha256);
    try std.testing.expectEqual(b_abs.master.samples.len, b_off.master.samples.len);
    var max_sample_diff: f32 = 0.0;
    for (b_abs.master.samples, b_off.master.samples) |a, b| {
        const d = @abs(a - b);
        if (d > max_sample_diff) max_sample_diff = d;
    }
    try std.testing.expect(max_sample_diff < 1e-6);
    try std.testing.expectEqualStrings("offset", b_off.report.stems[0].rides[0].mode);
    try std.testing.expectApproxEqAbs(@as(f32, -12.0), b_off.report.stems[0].rides[0].min_val, 0.25);

    // Lint checks: neither `offset` nor default-base `absolute` triggers `ride_overrides_base`;
    // shadowed non-default base + `absolute` triggers it for every shadowed param.
    for (b_off.report.lint_flags) |f| try std.testing.expect(!std.mem.startsWith(u8, f, "ride_overrides_base:"));
    for (b_abs.report.lint_flags) |f| try std.testing.expect(!std.mem.startsWith(u8, f, "ride_overrides_base:"));

    var saw_gain = false;
    var saw_lp = false;
    var saw_pan = false;
    for (b_shadow.report.lint_flags) |f| {
        if (std.mem.eql(u8, f, "ride_overrides_base:drone.gain_db")) saw_gain = true;
        if (std.mem.eql(u8, f, "ride_overrides_base:drone.lowpass_hz")) saw_lp = true;
        if (std.mem.eql(u8, f, "ride_overrides_base:drone.pan")) saw_pan = true;
    }
    try std.testing.expect(saw_gain and saw_lp and saw_pan);
}

test "Issue #31: audio import records seed, appends/activates takes while preserving stem settings, and enforces 8-take cap" {
    const allocator = std.testing.allocator;

    const preset = stage_mod.makePreset("audio-import-31", .macro_reveal);
    var proj = try TestProject.init(&preset);
    defer proj.deinit();

    // Generate two distinct 0.25s stereo 48 kHz WAVs (220 Hz vs 440 Hz).
    const src_a = try proj.path(&.{"src_a.wav"});
    defer allocator.free(src_a);
    const src_b = try proj.path(&.{"src_b.wav"});
    defer allocator.free(src_b);
    {
        var buf_a = try audio_wav.StereoBuffer.initZero(allocator, 12000);
        defer buf_a.deinit(allocator);
        var buf_b = try audio_wav.StereoBuffer.initZero(allocator, 12000);
        defer buf_b.deinit(allocator);
        for (0..12000) |i| {
            const t = @as(f64, @floatFromInt(i)) / audio_wav.SAMPLE_RATE_F64;
            const va: f32 = @floatCast(0.35 * @sin(2.0 * std.math.pi * 220.0 * t));
            const vb: f32 = @floatCast(0.35 * @sin(2.0 * std.math.pi * 440.0 * t));
            buf_a.set(i, va, va);
            buf_b.set(i, vb, vb);
        }
        try audio_wav.writeWavF32(allocator, src_a, &buf_a);
        try audio_wav.writeWavF32(allocator, src_b, &buf_b);
    }

    // 1. Import base stem with --seed.
    {
        var res = audio_mixer.importAudioIntoProject(allocator, .{
            .src_file = src_a,
            .project_dir = proj.dir_path,
            .stem_id = "music",
            .tool = "lyria-4",
            .prompt = "warm analog synth",
            .seed = 4201,
        }) catch |err| return skipIfToolMissing(err);
        defer res.deinit(allocator);
        try std.testing.expectEqualStrings("music", res.stem_id);
        try std.testing.expect(res.take_id == null);
    }

    // Customize stem gain/send so we can prove --take preserves them.
    const stage_path = try proj.path(&.{"stage.json"});
    defer allocator.free(stage_path);
    {
        var loaded = try stage_mod.loadFromFile(allocator, stage_path);
        defer loaded.deinit();
        var s = loaded.stage().*;
        const stems = try allocator.dupe(stage_mod.AudioStem, s.audio.?.stems.?);
        defer allocator.free(stems);
        stems[0].gain_db = -7.5;
        stems[0].send = 0.35;
        s.audio.?.stems = stems;
        try stage_mod.saveAtomic(allocator, stage_path, &s);
    }

    var bounce_base_hash: [64]u8 = undefined;
    {
        var loaded = try stage_mod.loadFromFile(allocator, stage_path);
        defer loaded.deinit();
        try std.testing.expectEqual(@as(?u64, 4201), loaded.stage().audio.?.stems.?[0].source.wav.provenance.?.seed);
        var b = try audio_mixer.bounce(allocator, loaded.stage(), proj.dir_path, null, null);
        defer b.deinit(allocator);
        bounce_base_hash = b.report.master_sha256;
    }

    // 2. Append take t1 (not activated) -> active_take stays null, gain/send preserved.
    {
        var res = try audio_mixer.importAudioIntoProject(allocator, .{
            .src_file = src_b,
            .project_dir = proj.dir_path,
            .stem_id = "music",
            .tool = "lyria-4",
            .prompt = "brighter take",
            .seed = 9001,
            .take_id = "t1",
            .activate = false,
        });
        defer res.deinit(allocator);
        try std.testing.expectEqualStrings("audio/stems/music-t1.wav", res.rel_wav);
    }
    {
        var loaded = try stage_mod.loadFromFile(allocator, stage_path);
        defer loaded.deinit();
        const st = loaded.stage().audio.?.stems.?[0];
        try std.testing.expectApproxEqAbs(@as(f32, -7.5), st.gain_db, 1e-4);
        try std.testing.expectApproxEqAbs(@as(f32, 0.35), st.send, 1e-4);
        try std.testing.expect(st.source.wav.active_take == null);
        try std.testing.expectEqual(@as(usize, 1), st.source.wav.takes.len);
        try std.testing.expectEqual(@as(?u64, 9001), st.source.wav.takes[0].provenance.?.seed);
    }

    // 3. Append take t2 with --activate -> active_take becomes t2, bounce audio actually changes!
    {
        var res = try audio_mixer.importAudioIntoProject(allocator, .{
            .src_file = src_b,
            .project_dir = proj.dir_path,
            .stem_id = "music",
            .seed = 9002,
            .take_id = "t2",
            .activate = true,
        });
        defer res.deinit(allocator);
        try std.testing.expect(res.activated);
    }
    {
        var loaded = try stage_mod.loadFromFile(allocator, stage_path);
        defer loaded.deinit();
        const st = loaded.stage().audio.?.stems.?[0];
        try std.testing.expectEqualStrings("t2", st.source.wav.active_take.?);
        try std.testing.expectEqual(@as(usize, 2), st.source.wav.takes.len);
        var b = try audio_mixer.bounce(allocator, loaded.stage(), proj.dir_path, null, null);
        defer b.deinit(allocator);
        try std.testing.expect(!std.mem.eql(u8, &bounce_base_hash, &b.report.master_sha256));
    }

    // 4. Fill up to 8 takes, verify replacing an existing take id succeeds at 8, and a 9th fails closed.
    for ([_][]const u8{ "t3", "t4", "t5", "t6", "t7", "t8" }) |tid| {
        var res = try audio_mixer.importAudioIntoProject(allocator, .{
            .src_file = src_a,
            .project_dir = proj.dir_path,
            .stem_id = "music",
            .take_id = tid,
        });
        res.deinit(allocator);
    }
    // Re-importing existing take t8 is allowed (replaces in place, still 8 takes).
    {
        var res = try audio_mixer.importAudioIntoProject(allocator, .{
            .src_file = src_b,
            .project_dir = proj.dir_path,
            .stem_id = "music",
            .seed = 8888,
            .take_id = "t8",
        });
        res.deinit(allocator);
    }
    // 9th distinct take fails closed with TooManyAudioTakes and does not create music-t9.wav.
    try std.testing.expectError(error.TooManyAudioTakes, audio_mixer.importAudioIntoProject(allocator, .{
        .src_file = src_a,
        .project_dir = proj.dir_path,
        .stem_id = "music",
        .take_id = "t9",
    }));
    // Error paths: missing stem, unsafe take id, activate without take.
    try std.testing.expectError(error.StemNotFound, audio_mixer.importAudioIntoProject(allocator, .{
        .src_file = src_a,
        .project_dir = proj.dir_path,
        .stem_id = "nonexistent",
        .take_id = "t1",
    }));
    try std.testing.expectError(error.InvalidTakeId, audio_mixer.importAudioIntoProject(allocator, .{
        .src_file = src_a,
        .project_dir = proj.dir_path,
        .stem_id = "music",
        .take_id = "../evil",
    }));
    try std.testing.expectError(error.ActivateRequiresTake, audio_mixer.importAudioIntoProject(allocator, .{
        .src_file = src_a,
        .project_dir = proj.dir_path,
        .stem_id = "music",
        .activate = true,
    }));
}

test "Issue #32: --frames a..b parses ranges, matches mid-crossfade full-render frames, slices audio, and verifies cues" {
    const allocator = std.testing.allocator;

    // 1. Parser & resolver unit tests.
    {
        const r1 = try render_4k.parseFrameRange("600..900");
        try std.testing.expectEqual(@as(u64, 600), r1.start);
        try std.testing.expectEqual(@as(?u64, 900), r1.end);

        const r2 = try render_4k.parseFrameRange("600..=899");
        try std.testing.expectEqual(@as(u64, 600), r2.start);
        try std.testing.expectEqual(@as(?u64, 900), r2.end);

        const r3 = try render_4k.parseFrameRange("10..");
        const res3 = try render_4k.resolveFrameRange(r3, 60);
        try std.testing.expectEqual(@as(u64, 10), res3.start);
        try std.testing.expectEqual(@as(u64, 60), res3.end);

        const r4 = try render_4k.parseFrameRange("..30");
        const res4 = try render_4k.resolveFrameRange(r4, 60);
        try std.testing.expectEqual(@as(u64, 0), res4.start);
        try std.testing.expectEqual(@as(u64, 30), res4.end);

        try std.testing.expectError(error.InvalidFrameRange, render_4k.parseFrameRange(".."));
        try std.testing.expectError(error.InvalidFrameRange, render_4k.parseFrameRange("10..10"));
        try std.testing.expectError(error.InvalidFrameRange, render_4k.parseFrameRange("20..10"));
        try std.testing.expectError(error.InvalidFrameRange, render_4k.parseFrameRange("-5..10"));
        try std.testing.expectError(error.InvalidFrameRange, render_4k.parseFrameRange("10..= "));
        try std.testing.expectError(error.InvalidFrameRange, render_4k.resolveFrameRange(r1, 800));
    }

    var egl = try initEglOrSkip();
    egl.deinit();

    // 2. Mid-crossfade PNG sequence parity: frames 28..44 of a 2.0s @ 30fps stage with a 0.4s crossfade
    //    at t=1.0s (frames 30..42) must match the full render's frames 28..43 byte-for-byte.
    var s = stage_mod.makeScoredPreset("range-32", .macro_reveal);
    s.meta.fps = 30;
    s.meta.duration_sec = 4.0;
    s.meta.resolution = .{ 1280, 720 };
    s.film.grain_amount = 0.0;
    const states = [_]stage_mod.UiState{
        .{ .id = "s0", .label = "S0", .t_sec = 0.0, .source = "frames/01-studio.png", .transition = .{ .type = "cut", .duration_sec = 0.0 } },
        .{ .id = "s1", .label = "S1", .t_sec = 2.0, .source = "frames/02-command-palette.png", .transition = .{ .type = "crossfade", .duration_sec = 0.4 } },
    };
    const cues = [_]stage_mod.Cue{
        .{ .id = "m0", .label = "Start", .t_sec = 0.0, .kind = "marker" },
        .{ .id = "cut_2s", .label = "Fade", .t_sec = 2.0, .kind = "state_cut", .expect = .{ .state_id = "s1", .luma_delta_min = 0.015, .tol_ms = 50.0 } },
        .{ .id = "hit_2s", .label = "Hit", .t_sec = 2.0, .kind = "audio_beat", .expect = .{ .stem_id = "ticks", .tol_ms = 50.0 } },
    };
    s.states = &states;
    s.cues = &cues;
    // Update the starter hit stem to trigger on `cue:hit_2s`.
    var stems_buf: [3]stage_mod.AudioStem = undefined;
    @memcpy(&stems_buf, s.audio.?.stems.?[0..3]);
    const hit_ats = [_][]const u8{"cue:hit_2s"};
    stems_buf[0].source.hit.at = &hit_ats;
    s.audio.?.stems = &stems_buf;

    var proj = try TestProject.init(&s);
    defer proj.deinit();
    // Write two distinct high-contrast frames so crossfade & state_cut delta are unambiguous.
    {
        const fdir = try proj.path(&.{"frames"});
        defer allocator.free(fdir);
        try safe_fs.ensureDirPath(fdir);
        const p1 = try allocator.alloc(u8, 64 * 36 * 4);
        defer allocator.free(p1);
        const p2 = try allocator.alloc(u8, 64 * 36 * 4);
        defer allocator.free(p2);
        for (0..64 * 36) |i| {
            p1[i * 4 + 0] = 20;
            p1[i * 4 + 1] = 35;
            p1[i * 4 + 2] = 60;
            p1[i * 4 + 3] = 255;
            p2[i * 4 + 0] = 235;
            p2[i * 4 + 1] = 225;
            p2[i * 4 + 2] = 210;
            p2[i * 4 + 3] = 255;
        }
        const f1 = try std.Io.Dir.path.join(allocator, &.{ fdir, "01-studio.png" });
        defer allocator.free(f1);
        const f2 = try std.Io.Dir.path.join(allocator, &.{ fdir, "02-command-palette.png" });
        defer allocator.free(f2);
        try png_io.savePng(allocator, f1, 64, 36, p1, false);
        try png_io.savePng(allocator, f2, 64, 36, p2, false);
    }

    // Compare full png-seq frames 63..71 (starting mid-crossfade at t=2.10s!) against --frames 63..71.
    const full_seq_dir = try proj.path(&.{ "out", "seq-full" });
    defer allocator.free(full_seq_dir);
    const sub_seq_dir = try proj.path(&.{ "out", "seq-sub" });
    defer allocator.free(sub_seq_dir);

    // Keep full png-seq fast: render frames 58..74 as reference, then 63..71 as mid-crossfade sub-range!
    const ref_sum = try render_4k.run(allocator, .{
        .project_dir = proj.dir_path,
        .out_path = full_seq_dir,
        .width = 320,
        .height = 180,
        .dof_taps = 8,
        .codec = .png_seq,
        .frame_range = .{ .start = 58, .end = 74 },
    });
    try std.testing.expectEqual(@as(u64, 16), ref_sum.frames_rendered);

    const sub_sum = try render_4k.run(allocator, .{
        .project_dir = proj.dir_path,
        .out_path = sub_seq_dir,
        .width = 320,
        .height = 180,
        .dof_taps = 8,
        .codec = .png_seq,
        .frame_range = .{ .start = 63, .end = 71 },
    });
    try std.testing.expectEqual(@as(u64, 8), sub_sum.frames_rendered);

    for (0..8) |i| {
        const ref_name = try std.fmt.allocPrint(allocator, "frame_{d:0>6}.png", .{i + 5});
        defer allocator.free(ref_name);
        const sub_name = try std.fmt.allocPrint(allocator, "frame_{d:0>6}.png", .{i});
        defer allocator.free(sub_name);
        const ref_p = try std.Io.Dir.path.join(allocator, &.{ full_seq_dir, ref_name });
        defer allocator.free(ref_p);
        const sub_p = try std.Io.Dir.path.join(allocator, &.{ sub_seq_dir, sub_name });
        defer allocator.free(sub_p);
        var ref_img = try png_io.loadPng(allocator, ref_p);
        defer ref_img.deinit(allocator);
        var sub_img = try png_io.loadPng(allocator, sub_p);
        defer sub_img.deinit(allocator);
        try std.testing.expectEqualSlices(u8, ref_img.pixels, sub_img.pixels);
    }

    // 3. Video sub-range (frames 30..105 = 1.0s..3.5s @ 30fps -> 75 frames = 2.5s clip) with sliced audio
    //    and scoped cue verification: cues at t=2.0s appear at clip t=1.0s and pass!
    const clip_mp4 = try proj.path(&.{ "out", "range.mp4" });
    defer allocator.free(clip_mp4);
    const vid_sum = render_4k.run(allocator, .{
        .project_dir = proj.dir_path,
        .out_path = clip_mp4,
        .width = 320,
        .height = 180,
        .dof_taps = 8,
        .codec = .h264,
        .frame_range = .{ .start = 30, .end = 105 },
    }) catch |err| return skipIfToolMissing(err);
    try std.testing.expectEqual(@as(u64, 75), vid_sum.frames_rendered);

    var report = try verify_cues.verifyMediaRange(allocator, &s, clip_mp4, 30, 105);
    defer report.deinit(allocator);
    try std.testing.expect(report.stream.has_audio);
    try std.testing.expectEqual(@as(u64, 75), report.stream.nb_frames);
    try std.testing.expectApproxEqAbs(@as(f64, 2.5), report.stream.duration_sec, 0.12);
    // Out-of-range marker at t=0.0s is skipped; both t=2.0s cues are verified at clip t=1.0s!
    try std.testing.expectEqual(@as(usize, 2), report.total_cues);
    for (report.cues) |c| {
        try std.testing.expectApproxEqAbs(@as(f64, 1.0), c.expected_t_sec, 1e-4);
    }
    try std.testing.expect(report.ok);

    // Reject --frames + --cache cleanly.
    try std.testing.expectError(error.FrameRangeIncompatibleWithCache, render_4k.run(allocator, .{
        .project_dir = proj.dir_path,
        .out_path = clip_mp4,
        .width = 320,
        .height = 180,
        .dof_taps = 8,
        .codec = .h264,
        .use_cache = true,
        .frame_range = .{ .start = 30, .end = 60 },
    }));
}

test "Property: StageSession seeded state-machine preserves schema version, undo/redo, batch rollback, and zero solo persistence" {
    const allocator = std.testing.allocator;

    // Run against both a v0.1 stage and a v0.2 scored stage to prove schema preservation under edits.
    const schemas = [_]bool{ false, true };
    for (schemas) |is_scored| {
        var preset = if (is_scored)
            stage_mod.makeScoredPreset("prop-session", .macro_reveal)
        else
            stage_mod.makePreset("prop-session", .macro_reveal);
        const orig_schema = preset.schema_version;

        var proj = try TestProject.init(&preset);
        defer proj.deinit();
        var sess = try watcher_mod.StageSession.init(allocator, proj.dir_path);
        defer sess.deinit();

        var prng = std.Random.DefaultPrng.init(if (is_scored) 0xD011_4001 else 0xD011_4000);
        const rng = prng.random();

        for (0..60) |step| {
            const action = rng.intRangeAtMost(u8, 0, 5);
            switch (action) {
                0 => {
                    // Direct user lens edit with checkpoint.
                    sess.checkpointWithSource("user lens", .user);
                    sess.current.lens.focal_length_mm = @as(f32, @floatFromInt(rng.intRangeAtMost(u32, 24, 135)));
                    sess.current.lens.aperture_fstop = 1.4 + @as(f32, @floatFromInt(rng.intRangeAtMost(u32, 0, 10))) * 0.4;
                    sess.markDirty();
                },
                1 => {
                    // Committed agent batch coalesces multiple edits into one `.agent` checkpoint.
                    const undo_before = sess.undo_stack.items.len;
                    sess.beginAgentBatch("prop batch");
                    sess.checkpoint("e1");
                    sess.current.film.exposure_ev = -1.0 + @as(f32, @floatFromInt(rng.intRangeAtMost(u32, 0, 20))) * 0.1;
                    sess.markDirty();
                    sess.checkpoint("e2");
                    sess.current.film.bloom_intensity = @as(f32, @floatFromInt(rng.intRangeAtMost(u32, 0, 10))) * 0.1;
                    sess.markDirty();
                    _ = sess.endAgentBatch();
                    try std.testing.expectEqual(watcher_mod.InputSource.agent, sess.lastUndoSource().?);
                    if (undo_before < watcher_mod.StageSession.HISTORY_MAX) {
                        try std.testing.expectEqual(undo_before + 1, sess.undo_stack.items.len);
                    }
                    try std.testing.expectEqual(@as(usize, 0), sess.redo_stack.items.len);
                },
                2 => {
                    // Rolled-back agent batch must restore exact serialized stage AND preserve redo history.
                    const before_bytes = try stage_mod.serializeAlloc(allocator, &sess.current);
                    defer allocator.free(before_bytes);
                    const redo_before = sess.redo_stack.items.len;
                    const undo_before = sess.undo_stack.items.len;

                    sess.beginAgentBatch("rollback probe");
                    sess.checkpoint("tmp");
                    sess.current.lens.focal_length_mm = 199.0;
                    sess.current.film.vignette = 0.99;
                    sess.markDirty();
                    try std.testing.expect(sess.rollbackAgentBatch());

                    const after_bytes = try stage_mod.serializeAlloc(allocator, &sess.current);
                    defer allocator.free(after_bytes);
                    try std.testing.expectEqualStrings(before_bytes, after_bytes);
                    try std.testing.expectEqual(redo_before, sess.redo_stack.items.len);
                    try std.testing.expectEqual(undo_before, sess.undo_stack.items.len);
                },
                3 => {
                    // Undo -> Redo round-trip must reproduce exact serialized stage bytes.
                    if (sess.canUndo()) {
                        const before_undo = try stage_mod.serializeAlloc(allocator, &sess.current);
                        defer allocator.free(before_undo);
                        try std.testing.expect(sess.undo() != null);
                        try std.testing.expect(sess.redo() != null);
                        const after_redo = try stage_mod.serializeAlloc(allocator, &sess.current);
                        defer allocator.free(after_redo);
                        try std.testing.expectEqualStrings(before_undo, after_redo);
                    }
                },
                4 => {
                    // Keep an undo step on the redo stack to stress redo preservation on step 2.
                    if (sess.canUndo()) _ = sess.undo();
                },
                5 => {
                    // Flush to disk and verify round-trip + schema version preservation + zero "solo".
                    try sess.flushSave();
                    const raw = try std.Io.Dir.cwd().readFileAlloc(safe_fs.defaultIo(), sess.stage_path, allocator, .limited(8 * 1024 * 1024));
                    defer allocator.free(raw);
                    try std.testing.expect(std.mem.find(u8, raw, "\"solo\"") == null);
                    var reloaded = try stage_mod.loadFromSlice(allocator, raw);
                    defer reloaded.deinit();
                    try std.testing.expectEqualStrings(orig_schema, reloaded.stage().schema_version);
                    _ = step;
                },
                else => unreachable,
            }
        }
    }
}

test "Property: audio mixer seeded multi-stem invariants (determinism, stem-null, ceiling, seed isolation)" {
    const allocator = std.testing.allocator;
    var base = stage_mod.makeScoredPreset("prop-audio", .macro_reveal);
    base.meta.duration_sec = 0.6;
    base.meta.fps = 30;
    var proj = try TestProject.init(&base);
    defer proj.deinit();

    var prng = std.Random.DefaultPrng.init(0xD011_4002);
    const rng = prng.random();
    const waves = [_][]const u8{ "saw", "sine", "triangle" };
    const noises = [_][]const u8{ "white", "pink", "brown" };

    for (0..6) |case_idx| {
        var s = base;
        s.meta.seed = @intCast(1000 + case_idx * 97);
        const norm = (case_idx % 2) == 0;
        const ceiling: f32 = -1.5;
        s.audio.?.master = .{
            .normalize = norm,
            .target_lufs = -16.0,
            .gain_db = if (norm) 0.0 else -3.0,
            .ceiling_dbtp = ceiling,
            .highpass_hz = 25.0,
            .fade_out_sec = 0.05,
        };

        const ride_mode: ?[]const u8 = if (case_idx % 2 == 0) "offset" else "absolute";
        const r_gain = [_]stage_mod.AudioRide{.{
            .param = "gain_db",
            .from = "camera.speed",
            .mode = ride_mode,
            .in = .{ 0.0, 2.0 },
            .out = if (case_idx % 2 == 0) .{ -2.0, 3.0 } else .{ -10.0, -4.0 },
            .curve = "lin",
        }};
        const r_lp = [_]stage_mod.AudioRide{.{
            .param = "lowpass_hz",
            .from = "camera.distance_m",
            .mode = ride_mode,
            .in = .{ 0.2, 2.0 },
            .out = if (case_idx % 2 == 0) .{ 0.5, 2.0 } else .{ 400.0, 2400.0 },
            .curve = "exp",
        }};

        const gain1: f32 = -12.0 + @as(f32, @floatFromInt(rng.intRangeAtMost(u32, 0, 8)));
        const gain2: f32 = -18.0 + @as(f32, @floatFromInt(rng.intRangeAtMost(u32, 0, 6)));
        const send1: f32 = @as(f32, @floatFromInt(rng.intRangeAtMost(u32, 0, 5))) * 0.1;
        const pan1: f32 = -0.5 + @as(f32, @floatFromInt(rng.intRangeAtMost(u32, 0, 10))) * 0.1;

        const stems_2 = [_]stage_mod.AudioStem{
            .{
                .id = "tone_a",
                .source = .{ .tone = .{ .wave = waves[case_idx % waves.len], .notes = &.{"A1"}, .start_sec = 0.0, .end_sec = 0.5, .attack_sec = 0.05, .release_sec = 0.1 } },
                .lowpass_hz = 900.0,
                .gain_db = gain1,
                .pan = pan1,
                .send = send1,
                .rides = &r_gain,
            },
            .{
                .id = "noise_b",
                .source = .{ .noise = .{ .color = noises[case_idx % noises.len], .start_sec = 0.0, .end_sec = 0.5, .attack_sec = 0.05, .release_sec = 0.1 } },
                .lowpass_hz = 1200.0,
                .gain_db = gain2,
                .send = 0.15,
                .rides = &r_lp,
            },
        };
        s.audio.?.stems = &stems_2;

        var b1 = try audio_mixer.bounce(allocator, &s, proj.dir_path, null, null);
        defer b1.deinit(allocator);
        var b2 = try audio_mixer.bounce(allocator, &s, proj.dir_path, null, null);
        defer b2.deinit(allocator);

        // 1. Determinism: identical master_sha256.
        try std.testing.expectEqualStrings(&b1.report.master_sha256, &b2.report.master_sha256);

        // 2. Finite samples & stem-null invariant (`sum(dry) + reverb == pre_master`).
        for (b1.master.samples) |v| try std.testing.expect(std.math.isFinite(v));
        for (0..b1.pre_master.frames) |fi| {
            var sum_l: f32 = b1.reverb_return.getL(fi);
            var sum_r: f32 = b1.reverb_return.getR(fi);
            for (b1.stems) |st| {
                if (!st.mute) {
                    sum_l += st.dry.getL(fi);
                    sum_r += st.dry.getR(fi);
                }
            }
            try std.testing.expectApproxEqAbs(b1.pre_master.getL(fi), sum_l, 1e-5);
            try std.testing.expectApproxEqAbs(b1.pre_master.getR(fi), sum_r, 1e-5);
        }

        // 3. True-peak ceiling compliance.
        try std.testing.expect(b1.report.master.true_peak_dbtp <= ceiling + 0.15);

        // 4. Per-stem seed isolation: appending an extra muted noise stem must not perturb master or existing stems.
        const stems_3 = [_]stage_mod.AudioStem{
            stems_2[0],
            stems_2[1],
            .{
                .id = "extra_muted",
                .source = .{ .noise = .{ .color = "white", .start_sec = 0.0, .end_sec = 0.5 } },
                .gain_db = -6.0,
                .mute = true,
            },
        };
        var s3 = s;
        s3.audio.?.stems = &stems_3;
        var b3 = try audio_mixer.bounce(allocator, &s3, proj.dir_path, null, null);
        defer b3.deinit(allocator);
        try std.testing.expectEqualStrings(&b1.report.master_sha256, &b3.report.master_sha256);
        try std.testing.expectEqualSlices(f32, b1.stems[1].dry.samples, b3.stems[1].dry.samples);
    }
}

test "Issue #33: animatable look overrides interpolation, fallback, round-trip, and MCP warnings" {
    const allocator = std.testing.allocator;

    var s = stage_mod.makePreset("look-overrides-33", .macro_reveal);
    s.meta.duration_sec = 2.0;
    s.stage.background_color = .{ 0.02, 0.03, 0.04 };
    s.stage.cyclorama_inner = .{ 0.10, 0.11, 0.12 };
    s.stage.cyclorama_outer = .{ 0.01, 0.02, 0.03 };
    s.film.bloom_intensity = 0.20;
    s.surface.subpixel_strength = 0.80;
    s.surface.glass_reflectivity = 0.25;
    s.film.chromatic_aberration = 0.10;
    s.film.axial_ca = 0.05;

    // 3 keyframes: kf0 sets all 8 overrides, kf1 sets all 8 to distinct values, kf2 omits overrides (falls back to base).
    const kfs = [_]stage_mod.Keyframe{
        .{
            .id = "kf0",
            .t_sec = 0.0,
            .easing = "linear",
            .camera = .{ .position = .{ 0.0, 0.0, 2.0 }, .target = .{ 0.0, 0.0, 0.0 } },
            .overrides = .{
                .background_color = .{ 0.0, 0.2, 0.8 },
                .cyclorama_inner = .{ 0.2, 0.3, 0.4 },
                .cyclorama_outer = .{ 0.05, 0.06, 0.07 },
                .bloom_intensity = 0.10,
                .subpixel_strength = 0.20,
                .glass_reflectivity = 0.10,
                .chromatic_aberration = 0.02,
                .axial_ca = 0.01,
            },
        },
        .{
            .id = "kf1",
            .t_sec = 1.0,
            .easing = "linear",
            .camera = .{ .position = .{ 0.0, 0.0, 2.0 }, .target = .{ 0.0, 0.0, 0.0 } },
            .overrides = .{
                .background_color = .{ 0.8, 0.4, 0.0 },
                .cyclorama_inner = .{ 0.6, 0.5, 0.2 },
                .cyclorama_outer = .{ 0.25, 0.16, 0.09 },
                .bloom_intensity = 0.90,
                .subpixel_strength = 1.00,
                .glass_reflectivity = 0.70,
                .chromatic_aberration = 0.42,
                .axial_ca = 0.21,
            },
        },
        .{
            .id = "kf2",
            .t_sec = 2.0,
            .easing = "linear",
            .camera = .{ .position = .{ 0.0, 0.0, 2.0 }, .target = .{ 0.0, 0.0, 0.0 } },
            .overrides = null,
        },
    };
    s.keyframes = &kfs;

    // 1. Midpoint interpolation between kf0 and kf1 (linear t=0.5).
    const e_mid = timeline_mod.evaluate(&s, 0.5, 30, 16.0 / 9.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), e_mid.background_color[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), e_mid.background_color[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), e_mid.background_color[2], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), e_mid.cyclorama_inner[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), e_mid.cyclorama_inner[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), e_mid.cyclorama_inner[2], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.15), e_mid.cyclorama_outer[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.11), e_mid.cyclorama_outer[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.08), e_mid.cyclorama_outer[2], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.50), e_mid.bloom_intensity, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.60), e_mid.subpixel_strength, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.40), e_mid.glass_reflectivity, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.22), e_mid.chromatic_aberration, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.11), e_mid.axial_ca, 1e-5);

    // 2. Fallback to base values at kf2 where overrides are omitted, and smooth transition at t=1.5.
    const e_end = timeline_mod.evaluate(&s, 2.0, 120, 16.0 / 9.0);
    try std.testing.expectApproxEqAbs(s.stage.background_color[0], e_end.background_color[0], 1e-5);
    try std.testing.expectApproxEqAbs(s.stage.cyclorama_inner[0], e_end.cyclorama_inner[0], 1e-5);
    try std.testing.expectApproxEqAbs(s.stage.cyclorama_outer[0], e_end.cyclorama_outer[0], 1e-5);
    try std.testing.expectApproxEqAbs(s.film.bloom_intensity, e_end.bloom_intensity, 1e-5);
    try std.testing.expectApproxEqAbs(s.surface.subpixel_strength, e_end.subpixel_strength, 1e-5);
    try std.testing.expectApproxEqAbs(s.surface.glass_reflectivity, e_end.glass_reflectivity, 1e-5);
    try std.testing.expectApproxEqAbs(s.film.chromatic_aberration, e_end.chromatic_aberration, 1e-5);
    try std.testing.expectApproxEqAbs(s.film.axial_ca, e_end.axial_ca, 1e-5);

    const e_back = timeline_mod.evaluate(&s, 1.5, 90, 16.0 / 9.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.55), e_back.bloom_intensity, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.90), e_back.subpixel_strength, 1e-5);

    // 3. stage.json round-trip preserves all 8 overrides and v0.1 / v0.2 schema versions.
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    var reloaded = try stage_mod.loadFromFile(allocator, proj.stage_path);
    defer reloaded.deinit();
    try std.testing.expectEqualStrings("0.1", reloaded.stage().schema_version);
    const rov = reloaded.stage().keyframes[0].overrides.?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), rov.background_color.?[2], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), rov.cyclorama_inner.?[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.07), rov.cyclorama_outer.?[2], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.10), rov.bloom_intensity.?, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.20), rov.subpixel_strength.?, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.10), rov.glass_reflectivity.?, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.02), rov.chromatic_aberration.?, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.01), rov.axial_ca.?, 1e-5);
    try std.testing.expect(reloaded.stage().keyframes[2].overrides == null);

    // v0.2 preservation with shutter fields
    var s2 = stage_mod.makeScoredPreset("look-v2-33", .macro_reveal);
    s2.film.shutter_angle_deg = 180.0;
    s2.film.shutter_samples = 8;
    const s2_bytes = try stage_mod.serializeAlloc(allocator, &s2);
    defer allocator.free(s2_bytes);
    var s2_loaded = try stage_mod.loadFromSlice(allocator, s2_bytes);
    defer s2_loaded.deinit();
    try std.testing.expectEqualStrings("0.2", s2_loaded.stage().schema_version);
    try std.testing.expectApproxEqAbs(@as(f32, 180.0), s2_loaded.stage().film.shutter_angle_deg.?, 1e-5);
    try std.testing.expectEqual(@as(u32, 8), s2_loaded.stage().film.shutter_samples.?);

    // 4. Validation rejects invalid shutter settings and non-finite look overrides.
    var bad_angle = s2;
    bad_angle.film.shutter_angle_deg = 400.0;
    try std.testing.expectError(error.InvalidShutterAngle, bad_angle.validate());
    bad_angle.film.shutter_angle_deg = -1.0;
    try std.testing.expectError(error.InvalidShutterAngle, bad_angle.validate());
    var bad_samples = s2;
    bad_samples.film.shutter_samples = 0;
    try std.testing.expectError(error.InvalidShutterSamples, bad_samples.validate());
    bad_samples.film.shutter_samples = 17;
    try std.testing.expectError(error.InvalidShutterSamples, bad_samples.validate());

    // 5. MCP `upsert_keyframe` + `set_param` (`overridden_by_keyframes` + `apply_to_keyframes` + `film.shutter_angle_deg`).
    var srv = try mcp_server.McpServer.initWithOptions(allocator, proj.dir_path, .{ .attach_mode = .headless });
    defer srv.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    // `film.bloom_intensity` is overridden on kf0 -> warns overridden_by_keyframes.
    try srv.handleJsonLine(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"set_param\",\"param\":\"film.bloom_intensity\",\"value\":0.45}}}",
        &out.writer,
    );
    try std.testing.expect(std.mem.find(u8, out.written(), "overridden_by_keyframes") != null);

    // Passing apply_to_keyframes: true clears the bloom_intensity overrides and silences the warning.
    out.clearRetainingCapacity();
    try srv.handleJsonLine(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"set_param\",\"param\":\"film.bloom_intensity\",\"value\":0.45,\"apply_to_keyframes\":true}}}",
        &out.writer,
    );
    try std.testing.expect(std.mem.find(u8, out.written(), "overridden_by_keyframes") == null);
    for (srv.session.current.keyframes) |kf| {
        if (kf.overrides) |ov| try std.testing.expect(ov.bloom_intensity == null);
    }

    // `upsert_keyframe` accepts all new look override fields.
    out.clearRetainingCapacity();
    try srv.handleJsonLine(
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"upsert_keyframe\",\"id\":\"kf_look\",\"t_sec\":1.5,\"background_color\":[0.5,0.2,0.1],\"cyclorama_inner\":[0.3,0.2,0.1],\"cyclorama_outer\":[0.04,0.03,0.02],\"bloom_intensity\":0.75,\"subpixel_strength\":0.4,\"glass_reflectivity\":0.6,\"chromatic_aberration\":0.3,\"axial_ca\":0.15}}}",
        &out.writer,
    );
    var found_kf_look = false;
    for (srv.session.current.keyframes) |kf| {
        if (std.mem.eql(u8, kf.id, "kf_look")) {
            found_kf_look = true;
            const ov = kf.overrides.?;
            try std.testing.expectApproxEqAbs(@as(f32, 0.5), ov.background_color.?[0], 1e-4);
            try std.testing.expectApproxEqAbs(@as(f32, 0.75), ov.bloom_intensity.?, 1e-4);
            try std.testing.expectApproxEqAbs(@as(f32, 0.4), ov.subpixel_strength.?, 1e-4);
            try std.testing.expectApproxEqAbs(@as(f32, 0.6), ov.glass_reflectivity.?, 1e-4);
            try std.testing.expectApproxEqAbs(@as(f32, 0.3), ov.chromatic_aberration.?, 1e-4);
            try std.testing.expectApproxEqAbs(@as(f32, 0.15), ov.axial_ca.?, 1e-4);
        }
    }
    try std.testing.expect(found_kf_look);

    // `set_param` supports `film.shutter_angle_deg` and `film.shutter_samples`.
    out.clearRetainingCapacity();
    try srv.handleJsonLine(
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"set_param\",\"param\":\"film.shutter_angle_deg\",\"value\":180}}}",
        &out.writer,
    );
    try std.testing.expectApproxEqAbs(@as(f32, 180.0), srv.session.current.film.effectiveShutterAngleDeg(), 1e-4);
    try std.testing.expectEqual(@as(u32, 8), srv.session.current.film.effectiveShutterSamples());

    out.clearRetainingCapacity();
    try srv.handleJsonLine(
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"act\",\"arguments\":{\"action\":\"set_param\",\"param\":\"film.shutter_samples\",\"value\":12}}}",
        &out.writer,
    );
    try std.testing.expectEqual(@as(u32, 12), srv.session.current.film.effectiveShutterSamples());
}

test "Issue #33: GPU animatable backdrop and look overrides render smoothly and bust held-time hashes" {
    const allocator = std.testing.allocator;
    var egl = try initEglOrSkip();
    defer egl.deinit();

    const caps = gl_mod.GlCaps.queryLive();
    const w: u32 = 160;
    const h: u32 = 96;
    var pipeline = try pipe_mod.Pipeline.init(caps, w, h);
    defer pipeline.deinit();

    var s = stage_mod.makePreset("gpu-look-33", .macro_reveal);
    s.meta.duration_sec = 1.0;
    s.meta.fps = 24;
    s.stage.background_mode = "void";
    s.film.grain_amount = 0.0;
    s.film.vignette = 0.0;
    s.film.exposure_ev = 0.0;
    s.lens.max_coc_px = 0.0;

    // Static camera pulled well back so corners clearly show the void backdrop.
    const kfs = [_]stage_mod.Keyframe{
        .{
            .id = "k0",
            .t_sec = 0.0,
            .easing = "linear",
            .camera = .{ .position = .{ 0.0, 0.0, 4.5 }, .target = .{ 0.0, 0.0, 0.0 } },
            .overrides = .{
                .background_color = .{ 0.02, 0.06, 0.45 },
                .bloom_intensity = 0.0,
                .subpixel_strength = 0.0,
                .glass_reflectivity = 0.0,
                .chromatic_aberration = 0.0,
                .axial_ca = 0.0,
            },
        },
        .{
            .id = "k1",
            .t_sec = 1.0,
            .easing = "linear",
            .camera = .{ .position = .{ 0.0, 0.0, 4.5 }, .target = .{ 0.0, 0.0, 0.0 } },
            .overrides = .{
                .background_color = .{ 0.48, 0.08, 0.02 },
                .bloom_intensity = 0.85,
                .subpixel_strength = 1.0,
                .glass_reflectivity = 0.75,
                .chromatic_aberration = 0.50,
                .axial_ca = 0.20,
            },
        },
    };
    s.keyframes = &kfs;

    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const frames_dir = try proj.path(&.{"frames"});
    defer allocator.free(frames_dir);
    try safe_fs.ensureDirPath(frames_dir);
    const f1 = try proj.path(&.{ "frames", "01-studio.png" });
    defer allocator.free(f1);
    const f2 = try proj.path(&.{ "frames", "02-command-palette.png" });
    defer allocator.free(f2);
    try writeSolidTestPng(allocator, f1, 160, 96, .{ 220, 220, 220, 255 });
    try writeSolidTestPng(allocator, f2, 160, 96, .{ 220, 220, 220, 255 });

    var media = try video_source.StateMediaSet.init(allocator, proj.dir_path, s.states, caps, s.meta.fps, false);
    defer media.deinit(true);
    const aspect = media.planeAspect();

    const buf0 = try allocator.alloc(u8, w * h * 4);
    defer allocator.free(buf0);
    const buf_mid = try allocator.alloc(u8, w * h * 4);
    defer allocator.free(buf_mid);
    const buf1 = try allocator.alloc(u8, w * h * 4);
    defer allocator.free(buf1);

    const e0 = timeline_mod.evaluate(&s, 0.0, 0, aspect);
    const em = timeline_mod.evaluate(&s, 0.5, 12, aspect);
    const e1 = timeline_mod.evaluate(&s, 1.0, 24, aspect);

    // Held-time optical hash must NOT skip frames whose look overrides animate.
    const out0 = pipeline.renderFrame(&s, &e0, media.textures, .film, .{ .dof_taps = 16, .enable_held_skip = true }, false);
    try std.testing.expect(!out0.passes13_skipped);
    pipeline.readbackRgba8(out0.fbo, buf0);

    const outm = pipeline.renderFrame(&s, &em, media.textures, .film, .{ .dof_taps = 16, .enable_held_skip = true }, false);
    try std.testing.expect(!outm.passes13_skipped);
    pipeline.readbackRgba8(outm.fbo, buf_mid);

    const out1 = pipeline.renderFrame(&s, &e1, media.textures, .film, .{ .dof_taps = 16, .enable_held_skip = true }, false);
    try std.testing.expect(!out1.passes13_skipped);
    pipeline.readbackRgba8(out1.fbo, buf1);

    // Corner pixel (4, 4) is pure backdrop: blue-dominant at t=0, blended at t=0.5, red-dominant at t=1.
    const c_idx = (4 * w + 4) * 4;
    try std.testing.expect(buf0[c_idx + 2] > buf0[c_idx + 0] + 80);
    try std.testing.expect(buf1[c_idx + 0] > buf1[c_idx + 2] + 80);
    try std.testing.expect(buf_mid[c_idx + 0] > buf0[c_idx + 0] + 40);
    try std.testing.expect(buf_mid[c_idx + 0] < buf1[c_idx + 0] - 20);
    try std.testing.expect(buf_mid[c_idx + 2] < buf0[c_idx + 2] - 20);
    try std.testing.expect(buf_mid[c_idx + 2] > buf1[c_idx + 2] + 40);

    // Verify pass4-only overrides (bloom_intensity, chromatic_aberration) bust pass4 while keeping pass13 intact.
    var e_bloom = e0;
    e_bloom.bloom_intensity = 0.9;
    const h0 = pipeline.computeFrameOpticalHashes(&s, &e0, media.textures, .film, .{ .dof_taps = 16 }, false);
    const hb = pipeline.computeFrameOpticalHashes(&s, &e_bloom, media.textures, .film, .{ .dof_taps = 16 }, false);
    try std.testing.expectEqualSlices(u8, &h0.pass13, &hb.pass13);
    try std.testing.expect(!std.mem.eql(u8, &h0.pass4, &hb.pass4));

    var e_ca = e0;
    e_ca.chromatic_aberration = 0.8;
    const hca = pipeline.computeFrameOpticalHashes(&s, &e_ca, media.textures, .film, .{ .dof_taps = 16 }, false);
    try std.testing.expectEqualSlices(u8, &h0.pass13, &hca.pass13);
    try std.testing.expect(!std.mem.eql(u8, &h0.pass4, &hca.pass4));
}

test "Issue #33: deterministic shutter motion blur (opaque, transparent alpha, static crispness, held-time)" {
    const allocator = std.testing.allocator;

    // 1. Unit checks on effective shutter defaults & centered subframe timestamps.
    {
        const f_def = stage_mod.FilmSettings{};
        try std.testing.expectApproxEqAbs(@as(f32, 0.0), f_def.effectiveShutterAngleDeg(), 1e-6);
        try std.testing.expectEqual(@as(u32, 1), f_def.effectiveShutterSamples());

        const f_180 = stage_mod.FilmSettings{ .shutter_angle_deg = 180.0 };
        try std.testing.expectApproxEqAbs(@as(f32, 180.0), f_180.effectiveShutterAngleDeg(), 1e-6);
        try std.testing.expectEqual(@as(u32, 8), f_180.effectiveShutterSamples());

        const f_zero_explicit = stage_mod.FilmSettings{ .shutter_angle_deg = 0.0, .shutter_samples = 12 };
        try std.testing.expectEqual(@as(u32, 1), f_zero_explicit.effectiveShutterSamples());

        // Centered around t=0.5 at 24fps, 180 deg -> dt = 0.5/24; mean of 8 subframes == 0.5.
        var sum_t: f64 = 0.0;
        for (0..8) |k| {
            const tk = timeline_mod.shutterSubframeTime(0.5, 24, 2.0, 180.0, @intCast(k), 8);
            sum_t += tk;
        }
        try std.testing.expectApproxEqAbs(@as(f64, 0.5), sum_t / 8.0, 1e-12);
        // Clamped at boundaries.
        try std.testing.expectApproxEqAbs(@as(f64, 0.0), timeline_mod.shutterSubframeTime(0.0, 24, 2.0, 180.0, 0, 8), 1e-12);
        try std.testing.expectApproxEqAbs(@as(f64, 2.0), timeline_mod.shutterSubframeTime(2.0, 24, 2.0, 180.0, 7, 8), 1e-12);
    }

    var egl = try initEglOrSkip();
    defer egl.deinit();

    const caps = gl_mod.GlCaps.queryLive();
    const w: u32 = 256;
    const h: u32 = 144;
    var pipeline = try pipe_mod.Pipeline.init(caps, w, h);
    defer pipeline.deinit();

    var s = stage_mod.makePreset("shutter-blur-33", .macro_reveal);
    s.meta.duration_sec = 1.0;
    s.meta.fps = 24;
    s.stage.background_mode = "void";
    s.stage.background_color = .{ 0.0, 0.0, 0.0 };
    s.stage.corner_radius_px = 0.0;
    s.stage.bezel_mm = 0.0;
    s.surface.subpixel_strength = 0.0;
    s.surface.glass_reflectivity = 0.0;
    s.surface.light_pool_intensity = 0.0;
    s.film.bloom_intensity = 0.0;
    s.film.exposure_ev = 0.0;
    s.film.vignette = 0.0;
    s.film.grain_amount = 0.0;
    s.film.chromatic_aberration = 0.0;
    s.film.axial_ca = 0.0;
    s.lens.max_coc_px = 0.0;

    // Static hold [0.0, 0.5], then rapid horizontal pan [0.5, 1.0] (5 m/s -> ~0.1 m/frame at 24fps 180 deg).
    const kfs = [_]stage_mod.Keyframe{
        .{
            .id = "hold_start",
            .t_sec = 0.0,
            .easing = "linear",
            .camera = .{ .position = .{ -1.2, 0.0, 3.2 }, .target = .{ -1.2, 0.0, 0.0 } },
        },
        .{
            .id = "hold_end",
            .t_sec = 0.5,
            .easing = "linear",
            .camera = .{ .position = .{ -1.2, 0.0, 3.2 }, .target = .{ -1.2, 0.0, 0.0 } },
        },
        .{
            .id = "pan_end",
            .t_sec = 1.0,
            .easing = "linear",
            .camera = .{ .position = .{ 1.8, 0.0, 3.2 }, .target = .{ 1.8, 0.0, 0.0 } },
        },
    };
    s.keyframes = &kfs;

    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const frames_dir = try proj.path(&.{"frames"});
    defer allocator.free(frames_dir);
    try safe_fs.ensureDirPath(frames_dir);
    const f1 = try proj.path(&.{ "frames", "01-studio.png" });
    defer allocator.free(f1);
    const f2 = try proj.path(&.{ "frames", "02-command-palette.png" });
    defer allocator.free(f2);
    // Crisp solid cyan-white UI card so edge blur and transparent straight-alpha are unambiguous.
    try writeSolidTestPng(allocator, f1, 160, 96, .{ 64, 200, 240, 255 });
    try writeSolidTestPng(allocator, f2, 160, 96, .{ 64, 200, 240, 255 });

    var media = try video_source.StateMediaSet.init(allocator, proj.dir_path, s.states, caps, s.meta.fps, false);
    defer media.deinit(true);
    const aspect = media.planeAspect();

    const n_bytes: usize = w * h * 4;
    const sharp_buf = try allocator.alloc(u8, n_bytes);
    defer allocator.free(sharp_buf);
    const blur_a = try allocator.alloc(u8, n_bytes);
    defer allocator.free(blur_a);
    const blur_b = try allocator.alloc(u8, n_bytes);
    defer allocator.free(blur_b);

    // Mid-pan frame (t = 18/24 = 0.75s, camera moving rapidly across the UI card).
    const eval_pan = timeline_mod.evaluate(&s, 0.75, 18, aspect);

    // 2. Sharp baseline (shutter_angle_deg = 0).
    s.film.shutter_angle_deg = 0.0;
    const out_sharp = pipeline.renderFrame(&s, &eval_pan, media.textures, .film, .{ .dof_taps = 16 }, false);
    pipeline.readbackRgba8(out_sharp.fbo, sharp_buf);

    // 3. Motion-blurred render (shutter_angle_deg = 180, shutter_samples = 8) twice -> bit-identical determinism!
    s.film.shutter_angle_deg = 180.0;
    s.film.shutter_samples = 8;
    const out_blur_a = pipeline.renderFrame(&s, &eval_pan, media.textures, .film, .{ .dof_taps = 16 }, false);
    pipeline.readbackRgba8(out_blur_a.fbo, blur_a);
    const out_blur_b = pipeline.renderFrame(&s, &eval_pan, media.textures, .film, .{ .dof_taps = 16 }, false);
    pipeline.readbackRgba8(out_blur_b.fbo, blur_b);
    try std.testing.expectEqualSlices(u8, blur_a, blur_b);

    // Count mid-row horizontal edge transition pixels (15 < B < 220) and max horizontal jump.
    const row_y: usize = h / 2;
    var sharp_mid_px: usize = 0;
    var blur_mid_px: usize = 0;
    var sharp_max_dx: i32 = 0;
    var blur_max_dx: i32 = 0;
    for (1..w) |x| {
        const idx0 = (row_y * w + (x - 1)) * 4 + 2;
        const idx1 = (row_y * w + x) * 4 + 2;
        const sb = sharp_buf[idx1];
        const bb = blur_a[idx1];
        if (sb > 15 and sb < 220) sharp_mid_px += 1;
        if (bb > 15 and bb < 220) blur_mid_px += 1;
        const sdx = @as(i32, sb) - @as(i32, sharp_buf[idx0]);
        const bdx = @as(i32, bb) - @as(i32, blur_a[idx0]);
        sharp_max_dx = @max(sharp_max_dx, if (sdx < 0) -sdx else sdx);
        blur_max_dx = @max(blur_max_dx, if (bdx < 0) -bdx else bdx);
    }
    try std.testing.expect(!std.mem.eql(u8, sharp_buf, blur_a));
    // Shutter blur widens the moving edge transition and softens the single-pixel jump.
    try std.testing.expect(blur_mid_px >= sharp_mid_px + 8);
    try std.testing.expect(blur_max_dx < sharp_max_dx - 30);

    // 4. Transparent alpha (`--transparent`): smooth motion-blurred alpha trail with ZERO dark/bright color fringe!
    const alpha_buf = try allocator.alloc(u8, n_bytes);
    defer allocator.free(alpha_buf);
    const out_alpha = pipeline.renderFrame(&s, &eval_pan, media.textures, .film, .{ .dof_taps = 16 }, true);
    pipeline.readbackRgba8(out_alpha.fbo, alpha_buf);

    var trail_px: usize = 0;
    var interior_r: u8 = 0;
    var interior_g: u8 = 0;
    var interior_b: u8 = 0;
    var found_interior = false;
    for (0..w) |x| {
        const idx = (row_y * w + x) * 4;
        if (alpha_buf[idx + 3] == 255) {
            interior_r = alpha_buf[idx + 0];
            interior_g = alpha_buf[idx + 1];
            interior_b = alpha_buf[idx + 2];
            found_interior = true;
            break;
        }
    }
    try std.testing.expect(found_interior);
    for (0..w) |x| {
        const idx = (row_y * w + x) * 4;
        const a = alpha_buf[idx + 3];
        if (a >= 30 and a <= 225) {
            trail_px += 1;
            // Straight-alpha RGB in the blurred trail must match the solid interior color (no dark fringe!).
            const dr = @abs(@as(i32, alpha_buf[idx + 0]) - @as(i32, interior_r));
            const dg = @abs(@as(i32, alpha_buf[idx + 1]) - @as(i32, interior_g));
            const db = @abs(@as(i32, alpha_buf[idx + 2]) - @as(i32, interior_b));
            try std.testing.expect(dr <= 6);
            try std.testing.expect(dg <= 6);
            try std.testing.expect(db <= 6);
        }
    }
    try std.testing.expect(trail_px >= 8);

    // 5. Static camera stays crisp (bit-identical to shutter_angle_deg = 0).
    const eval_static = timeline_mod.evaluate(&s, 0.25, 6, aspect);
    s.film.shutter_angle_deg = 0.0;
    const out_st0 = pipeline.renderFrame(&s, &eval_static, media.textures, .film, .{ .dof_taps = 16 }, false);
    pipeline.readbackRgba8(out_st0.fbo, sharp_buf);
    s.film.shutter_angle_deg = 180.0;
    s.film.shutter_samples = 8;
    const out_st180 = pipeline.renderFrame(&s, &eval_static, media.textures, .film, .{ .dof_taps = 16 }, false);
    pipeline.readbackRgba8(out_st180.fbo, blur_a);
    try std.testing.expectEqualSlices(u8, sharp_buf, blur_a);

    // 6. Held-time safety with shutter blur: never skips moving frames or boundary frames whose
    //    centered shutter overlaps motion, while matching unskipped renders bit-for-bit.
    pipeline.invalidateHeldCache();
    const opt_buf = try allocator.alloc(u8, n_bytes);
    defer allocator.free(opt_buf);
    const ref_buf = try allocator.alloc(u8, n_bytes);
    defer allocator.free(ref_buf);
    // Walk across the hold -> boundary (frame 12 at t=0.5s) -> moving pan (frames 13..16).
    const check_frames = [_]u64{ 4, 5, 11, 12, 13, 14, 15 };
    for (check_frames) |fi| {
        const ev = timeline_mod.evaluate(&s, timeline_mod.timeSecForFrame(fi, s.meta.fps), fi, aspect);
        const out_opt = pipeline.renderFrame(&s, &ev, media.textures, .film, .{ .dof_taps = 16, .enable_held_skip = true }, false);
        pipeline.readbackRgba8(out_opt.fbo, opt_buf);
        if (fi == 5) {
            // Frame 5 has identical static shutter window to frame 4 -> safe to skip.
            try std.testing.expect(out_opt.passes13_skipped);
        } else if (fi >= 12) {
            // Frame 12 (boundary at t=0.5s) and moving frames 13..15 must NEVER skip!
            try std.testing.expect(!out_opt.passes13_skipped);
        }
        // Verify bit-identical pixels vs unskipped render.
        var ref_pipe = try pipe_mod.Pipeline.init(caps, w, h);
        defer ref_pipe.deinit();
        const out_ref = ref_pipe.renderFrame(&s, &ev, media.textures, .film, .{ .dof_taps = 16, .enable_held_skip = false }, false);
        ref_pipe.readbackRgba8(out_ref.fbo, ref_buf);
        try std.testing.expectEqualSlices(u8, ref_buf, opt_buf);
    }
}

test "Interactive Showcase Pillar 2: hold easing boundary, same-time cuts, BezierOnHold, spike-free telemetry, and MCP upsert_keyframe patch" {
    const allocator = std.testing.allocator;

    // 1. evalEasing(.hold, ...) ignores bezier and returns 0 before 1, 1 at/after 1.
    try std.testing.expectEqual(@as(f64, 0.0), timeline_mod.evalEasing(.hold, .{ 0.2, 0.8, 0.2, 1.0 }, 0.0));
    try std.testing.expectEqual(@as(f64, 0.0), timeline_mod.evalEasing(.hold, .{ 0.2, 0.8, 0.2, 1.0 }, 0.5));
    try std.testing.expectEqual(@as(f64, 0.0), timeline_mod.evalEasing(.hold, .{ 0.2, 0.8, 0.2, 1.0 }, 0.999999));
    try std.testing.expectEqual(@as(f64, 1.0), timeline_mod.evalEasing(.hold, .{ 0.2, 0.8, 0.2, 1.0 }, 1.0));

    // 2. Stage.validate() rejects `bezier` on a `hold` keyframe.
    {
        var s = stage_mod.makePreset("hold-bezier", .macro_reveal);
        const bad_kfs = [_]stage_mod.Keyframe{
            .{ .id = "a", .t_sec = 0.0, .easing = "linear", .camera = .{ .position = .{ 0, 0, 1.0 }, .target = .{ 0, 0, 0 } } },
            .{ .id = "b", .t_sec = 2.0, .easing = "hold", .bezier = .{ 0.4, 0.0, 0.2, 1.0 }, .camera = .{ .position = .{ 0.5, 0, 0.5 }, .target = .{ 0, 0, 0 } } },
        };
        s.keyframes = &bad_kfs;
        try std.testing.expectError(error.BezierOnHold, s.validate());
    }

    // 3. Static-to-static multi-shot `hold` cuts: exact pose before and at cut, zero camera_speed across entire 750 Hz track.
    {
        var s = stage_mod.makeScoredPreset("hold-static-cuts", .macro_reveal);
        s.meta.duration_sec = 3.0;
        const kfs = [_]stage_mod.Keyframe{
            .{
                .id = "shot_a",
                .t_sec = 0.0,
                .easing = "linear",
                .camera = .{ .position = .{ -0.35, 0.10, 0.45 }, .target = .{ -0.15, 0.05, 0.0 } },
                .overrides = .{ .focus_point_uv = .{ 0.30, 0.35 }, .aperture_fstop = 1.6 },
            },
            .{
                .id = "shot_b",
                .t_sec = 1.0,
                .easing = "hold",
                .camera = .{ .position = .{ 0.40, -0.12, 0.52 }, .target = .{ 0.18, -0.04, 0.0 } },
                .overrides = .{ .focus_point_uv = .{ 0.72, 0.62 }, .aperture_fstop = 2.0 },
            },
            .{
                .id = "shot_c",
                .t_sec = 2.0,
                .easing = "hold",
                .camera = .{ .position = .{ 0.0, 0.0, 1.85 }, .target = .{ 0.0, 0.0, 0.0 } },
                .overrides = .{ .focus_point_uv = .{ 0.50, 0.50 }, .aperture_fstop = 4.0 },
            },
        };
        s.keyframes = &kfs;
        try s.validate();

        // Exact pose checks right before and right at both interior cuts.
        const before_b = timeline_mod.evaluate(&s, 0.99999, 59, 16.0 / 9.0);
        try std.testing.expectApproxEqAbs(@as(f32, -0.35), before_b.camera_pos[0], 1e-6);
        try std.testing.expectApproxEqAbs(@as(f32, 1.6), before_b.aperture_fstop, 1e-6);

        const at_b = timeline_mod.evaluate(&s, 1.0, 60, 16.0 / 9.0);
        try std.testing.expectApproxEqAbs(@as(f32, 0.40), at_b.camera_pos[0], 1e-6);
        try std.testing.expectApproxEqAbs(@as(f32, 2.0), at_b.aperture_fstop, 1e-6);

        const before_c = timeline_mod.evaluate(&s, 1.99999, 119, 16.0 / 9.0);
        try std.testing.expectApproxEqAbs(@as(f32, 0.40), before_c.camera_pos[0], 1e-6);

        const at_c = timeline_mod.evaluate(&s, 2.0, 120, 16.0 / 9.0);
        try std.testing.expectApproxEqAbs(@as(f32, 0.0), at_c.camera_pos[0], 1e-6);
        try std.testing.expectApproxEqAbs(@as(f32, 1.85), at_c.camera_pos[2], 1e-6);

        try std.testing.expect(timeline_mod.hasCameraCutIn(&s, 0.9, 1.0));
        try std.testing.expect(!timeline_mod.hasCameraCutIn(&s, 1.0, 1.5));
        try std.testing.expect(timeline_mod.hasCameraCutIn(&s, 1.5, 2.1));

        // 750 Hz telemetry track must report 0.0 m/s everywhere (no 200+ m/s Dirac spike at cuts!).
        var track = try audio_mod.TelemetryTrack.bake(allocator, &s, audio_wav.samplesForStage(&s), 16.0 / 9.0);
        defer track.deinit(allocator);
        try std.testing.expectApproxEqAbs(@as(f32, 0.0), track.percentiles.camera_speed.max, 1e-5);

        // Shutter subframe sampling at a hard cut must stay strictly inside the active shot (zero double-exposure smear).
        for (0..8) |k| {
            const tk_at_b = timeline_mod.shutterSubframeTimeInShot(&s, 1.0, 60, 180.0, @intCast(k), 8);
            try std.testing.expect(tk_at_b >= 1.0 and tk_at_b < 2.0);
            const ev_sub = timeline_mod.evaluate(&s, tk_at_b, 60, 16.0 / 9.0);
            try std.testing.expectApproxEqAbs(@as(f32, 0.40), ev_sub.camera_pos[0], 1e-6);
        }
    }

    // 4. Moving-to-moving same-time pair cut (`A@0 -> B_end@1.5` then `C_start@1.5(hold) -> D@3.0`):
    //    right-continuous pose at T=1.5 is C_start, and camera_speed stays smooth (~1.0 m/s, zero spike!).
    {
        var s = stage_mod.makePreset("hold-moving-cut", .macro_reveal);
        s.meta.duration_sec = 3.0;
        const kfs = [_]stage_mod.Keyframe{
            .{ .id = "a", .t_sec = 0.0, .easing = "linear", .camera = .{ .position = .{ 0.0, 0.0, 1.0 }, .target = .{ 0, 0, 0 } } },
            .{ .id = "b_end", .t_sec = 1.5, .easing = "linear", .camera = .{ .position = .{ 1.5, 0.0, 1.0 }, .target = .{ 0, 0, 0 } } },
            .{ .id = "c_start", .t_sec = 1.5, .easing = "hold", .camera = .{ .position = .{ -1.0, 0.0, 0.5 }, .target = .{ 0, 0, 0 } } },
            .{ .id = "d", .t_sec = 3.0, .easing = "linear", .camera = .{ .position = .{ -1.0, 0.75, 0.5 }, .target = .{ 0, 0, 0 } } },
        };
        s.keyframes = &kfs;
        try s.validate();

        const before_cut = timeline_mod.evaluate(&s, 1.499, 0, 16.0 / 9.0);
        try std.testing.expectApproxEqAbs(@as(f32, 1.499), before_cut.camera_pos[0], 1e-3);
        const at_cut = timeline_mod.evaluate(&s, 1.5, 0, 16.0 / 9.0);
        try std.testing.expectApproxEqAbs(@as(f32, -1.0), at_cut.camera_pos[0], 1e-6);

        var track = try audio_mod.TelemetryTrack.bake(allocator, &s, audio_wav.samplesForStage(&s), 16.0 / 9.0);
        defer track.deinit(allocator);
        // Shot 1 speed is 1.0 m/s, shot 2 speed is 0.5 m/s -> max must never spike above ~1.05 m/s!
        try std.testing.expect(track.percentiles.camera_speed.max <= 1.05);
        try std.testing.expect(track.percentiles.camera_speed.max >= 0.95);
    }

    // 5. MCP `upsert_keyframe` supports `easing: "hold"`, `focus_point_uv`, and patches existing IDs without clobbering omitted fields.
    {
        const preset = stage_mod.makePreset("mcp-hold-patch", .macro_reveal);
        var proj = try TestProject.init(&preset);
        defer proj.deinit();
        var srv = try mcp_server.McpServer.init(allocator, proj.dir_path);
        defer srv.deinit();

        {
            var r = try wsmCallTool(&srv, "act", "{\"action\":\"upsert_keyframe\",\"id\":\"shot_cut\",\"t_sec\":1.5,\"easing\":\"hold\",\"position\":[0.2,0.1,0.6],\"target\":[0.1,0.0,0.0],\"focus_point_uv\":[0.65,0.40],\"aperture_fstop\":1.6}");
            defer r.deinit();
            try std.testing.expect(!r.is_error);
        }
        // Patch ONLY aperture_fstop on `shot_cut`: easing="hold", position, and focus_point_uv must survive!
        {
            var r = try wsmCallTool(&srv, "act", "{\"action\":\"upsert_keyframe\",\"id\":\"shot_cut\",\"aperture_fstop\":2.4}");
            defer r.deinit();
            try std.testing.expect(!r.is_error);
        }
        var loaded = try stage_mod.loadFromFile(allocator, proj.stage_path);
        defer loaded.deinit();
        var found: ?stage_mod.Keyframe = null;
        for (loaded.stage().keyframes) |kf| {
            if (std.mem.eql(u8, kf.id, "shot_cut")) found = kf;
        }
        try std.testing.expect(found != null);
        try std.testing.expectEqualStrings("hold", found.?.easing);
        try std.testing.expectApproxEqAbs(@as(f32, 0.2), found.?.camera.position[0], 1e-5);
        try std.testing.expectApproxEqAbs(@as(f32, 2.4), found.?.overrides.?.aperture_fstop.?, 1e-5);
        try std.testing.expectApproxEqAbs(@as(f32, 0.65), found.?.overrides.?.focus_point_uv.?[0], 1e-5);
    }
}

test "Interactive Showcase Pillar 3: tap/key/chime voices, cue globbing, cue-ID-seeded per-hit variation, and validation" {
    const allocator = std.testing.allocator;

    // 1. Stage.validate() rejects unknown hit voices and out-of-range variation.
    {
        var s = stage_mod.makeScoredPreset("foley-validate", .macro_reveal);
        const bad_voice_stems = [_]stage_mod.AudioStem{.{
            .id = "bad",
            .source = .{ .hit = .{ .at = &.{"t:0.5"}, .voice = "laser_beam" } },
        }};
        s.audio.?.stems = &bad_voice_stems;
        try std.testing.expectError(error.InvalidHitVoice, s.validate());

        const bad_var_stems = [_]stage_mod.AudioStem{.{
            .id = "badv",
            .source = .{ .hit = .{
                .at = &.{"t:0.5"},
                .voice = "key",
                .variation = .{ .pitch_cents = 500.0 },
            } },
        }};
        s.audio.?.stems = &bad_var_stems;
        try std.testing.expectError(error.InvalidHitVariation, s.validate());
    }

    // 2. All three new voices (`tap`, `key`, `chime`) synthesize non-silent, finite, deterministic stereo audio
    //    and honor `cue:<prefix>*` wildcard triggers cleanly.
    var s = stage_mod.makeScoredPreset("foley-voices", .macro_reveal);
    s.meta.duration_sec = 1.5;
    s.meta.fps = 60;
    s.audio.?.master.?.normalize = false;
    const cues = [_]stage_mod.Cue{
        .{ .id = "ix.demo.key.001", .t_sec = 0.20, .kind = "marker" },
        .{ .id = "ix.demo.key.002", .t_sec = 0.45, .kind = "marker" },
        .{ .id = "ix.demo.click.001", .t_sec = 0.80, .kind = "marker" },
        .{ .id = "ix.demo.press.001", .t_sec = 1.10, .kind = "marker" },
    };
    s.cues = &cues;
    const stems = [_]stage_mod.AudioStem{
        .{
            .id = "keys",
            .source = .{ .hit = .{
                .at = &.{"cue:ix.demo.key.*"},
                .voice = "key",
                .decay_ms = 22.0,
                .pitch_hz = 460.0,
                .variation = .{ .pitch_cents = 60.0, .gain_db = 2.0, .pan = 0.30, .decay_pct = 15.0 },
            } },
            .gain_db = -3.0,
        },
        .{
            .id = "taps",
            .source = .{ .hit = .{
                .at = &.{"cue:ix.demo.click.*"},
                .voice = "tap",
                .decay_ms = 24.0,
                .pitch_hz = 920.0,
                .pitch_end_hz = 280.0,
            } },
            .gain_db = -3.0,
        },
        .{
            .id = "confirm",
            .source = .{ .hit = .{
                .at = &.{"cue:ix.demo.press.*"},
                .voice = "chime",
                .decay_ms = 140.0,
                .pitch_hz = 880.0,
            } },
            .gain_db = -4.0,
        },
    };
    s.audio.?.stems = &stems;
    try s.validate();

    var proj = try TestProject.init(&s);
    defer proj.deinit();

    // Schema round-trip preserves `variation` cleanly.
    {
        const bytes = try stage_mod.serializeAlloc(allocator, &s);
        defer allocator.free(bytes);
        var loaded = try stage_mod.loadFromSlice(allocator, bytes);
        defer loaded.deinit();
        const v = loaded.stage().audio.?.stems.?[0].source.hit.variation.?;
        try std.testing.expectApproxEqAbs(@as(f32, 60.0), v.pitch_cents, 1e-4);
        try std.testing.expectApproxEqAbs(@as(f32, 0.30), v.pan, 1e-4);
    }

    var b1 = try audio_mixer.bounce(allocator, &s, proj.dir_path, null, null);
    defer b1.deinit(allocator);
    var b2 = try audio_mixer.bounce(allocator, &s, proj.dir_path, null, null);
    defer b2.deinit(allocator);
    try std.testing.expectEqualStrings(&b1.report.master_sha256, &b2.report.master_sha256);

    // Every stem matched the exact expected cue count and has audible energy.
    try std.testing.expectEqual(@as(usize, 2), b1.report.stems[0].hit_salience.len);
    try std.testing.expectEqual(@as(usize, 1), b1.report.stems[1].hit_salience.len);
    try std.testing.expectEqual(@as(usize, 1), b1.report.stems[2].hit_salience.len);
    for (b1.stems) |st| {
        var peak: f32 = 0.0;
        for (st.dry.samples) |v| {
            try std.testing.expect(std.math.isFinite(v));
            peak = @max(peak, @abs(v));
        }
        try std.testing.expect(peak > 0.02);
    }

    // 3. Cue-ID-seeded per-hit variation isolation:
    //    (a) key.001 and key.002 have genuinely distinct waveforms (organic non-robotic variation).
    //    (b) Inserting a NEW cue `ix.demo.key.000` at t=0.05s BEFORE `ix.demo.key.001` leaves
    //        `ix.demo.key.002`'s rendered stereo PCM slice bit-for-bit identical!
    const k1_start: usize = @intFromFloat(@round(0.20 * audio_wav.SAMPLE_RATE_F64));
    const k2_start: usize = @intFromFloat(@round(0.45 * audio_wav.SAMPLE_RATE_F64));
    const win_len: usize = 2400; // 50 ms
    var diff_k1_k2: f32 = 0.0;
    for (0..win_len) |i| {
        diff_k1_k2 = @max(diff_k1_k2, @abs(b1.stems[0].dry.getL(k1_start + i) - b1.stems[0].dry.getL(k2_start + i)));
    }
    try std.testing.expect(diff_k1_k2 > 0.01);

    const cues_plus = [_]stage_mod.Cue{
        .{ .id = "ix.demo.key.000", .t_sec = 0.05, .kind = "marker" },
        cues[0],
        cues[1],
        cues[2],
        cues[3],
    };
    var s_plus = s;
    s_plus.cues = &cues_plus;
    var b_plus = try audio_mixer.bounce(allocator, &s_plus, proj.dir_path, null, null);
    defer b_plus.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), b_plus.report.stems[0].hit_salience.len);

    // Slice for `ix.demo.key.002` (t=0.45s, well after the new 0.05s hit) must match bit-for-bit!
    try std.testing.expectEqualSlices(
        f32,
        b1.stems[0].dry.samples[k2_start * 2 .. (k2_start + win_len) * 2],
        b_plus.stems[0].dry.samples[k2_start * 2 .. (k2_start + win_len) * 2],
    );
}

test "Interactive Showcase Pillar 1b: PNG-in-MOV indexed libpng decoding, packet deduplication, LRU cache, and video plane aspect" {
    const allocator = std.testing.allocator;
    const io = safe_fs.defaultIo();

    var s = stage_mod.makePreset("png-mov-1b", .macro_reveal);
    var proj = try TestProject.init(&s);
    defer proj.deinit();

    // Build a 3-frame lossless all-intra PNG-in-MOV clip at non-16:9 (160x100, 1.6 aspect) @ 30fps:
    // frames 0 & 1 are identical crisp red, frame 2 is crisp blue.
    const w: u32 = 160;
    const h: u32 = 100;
    const red = try allocator.alloc(u8, w * h * 4);
    defer allocator.free(red);
    const blue = try allocator.alloc(u8, w * h * 4);
    defer allocator.free(blue);
    for (0..w * h) |i| {
        red[i * 4 + 0] = 220;
        red[i * 4 + 1] = 40;
        red[i * 4 + 2] = 30;
        red[i * 4 + 3] = 255;
        blue[i * 4 + 0] = 25;
        blue[i * 4 + 1] = 90;
        blue[i * 4 + 2] = 235;
        blue[i * 4 + 3] = 255;
    }
    const red_png = try kiln.headless.png.encodePng(allocator, w, h, red);
    defer allocator.free(red_png);
    const blue_png = try kiln.headless.png.encodePng(allocator, w, h, blue);
    defer allocator.free(blue_png);

    const frames_dir = try proj.path(&.{"frames"});
    defer allocator.free(frames_dir);
    try safe_fs.ensureDirPath(frames_dir);
    const mov_path = try proj.path(&.{ "frames", "clip.mov" });
    defer allocator.free(mov_path);
    {
        var child = std.process.spawn(io, .{
            .argv = &.{
                "ffmpeg",     "-y",
                "-v",         "error",
                "-f",         "image2pipe",
                "-framerate", "30",
                "-c:v",       "png",
                "-i",         "pipe:0",
                "-map",       "0:v:0",
                "-an",        "-c:v",
                "copy",       "-video_track_timescale",
                "60000",      "-f",
                "mov",        mov_path,
            },
            .stdin = .pipe,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch |err| return skipIfToolMissing(err);
        var reaped = false;
        errdefer if (!reaped) {
            if (child.stdin) |in| {
                in.close(io);
                child.stdin = null;
            }
            child.kill(io);
        };
        try child.stdin.?.writeStreamingAll(io, red_png);
        try child.stdin.?.writeStreamingAll(io, red_png);
        try child.stdin.?.writeStreamingAll(io, blue_png);
        child.stdin.?.close(io);
        child.stdin = null;
        const term = try child.wait(io);
        reaped = true;
        try std.testing.expect(term == .exited and term.exited == 0);
    }

    // 1. probeVideo detects PNG codec & non-16:9 aspect; timeline.resolveProjectPlaneAspect uses it too!
    const info = try video_source.probeVideo(allocator, mov_path);
    try std.testing.expectEqual(w, info.width);
    try std.testing.expectEqual(h, info.height);
    try std.testing.expect(info.is_png_codec);
    const states = [_]stage_mod.UiState{.{
        .id = "clip",
        .t_sec = 0.0,
        .source = "frames/clip.mov",
        .transition = .{ .type = "cut", .duration_sec = 0.0 },
    }};
    s.states = &states;
    try std.testing.expectApproxEqAbs(@as(f32, 1.6), timeline_mod.resolveProjectPlaneAspect(allocator, proj.dir_path, &s), 1e-4);

    // 2. PngMovIndex decodes bit-exact RGBA via in-memory libpng and deduplicates identical consecutive frames.
    var idx = try video_source.PngMovIndex.init(allocator, mov_path, info);
    defer idx.deinit();
    try std.testing.expectEqual(@as(usize, 3), idx.packets.len);
    const dst = try allocator.alloc(u8, info.frameBytes());
    defer allocator.free(dst);

    const d0 = try idx.decodePacketInto(0, dst, true);
    try std.testing.expect(!d0.reused_previous);
    try std.testing.expectEqualSlices(u8, red, dst);

    const d1 = try idx.decodePacketInto(1, dst, true);
    try std.testing.expect(d1.reused_previous);
    try std.testing.expectEqual(d0.content_key, d1.content_key);

    const d2 = try idx.decodePacketInto(2, dst, true);
    try std.testing.expect(!d2.reused_previous);
    try std.testing.expect(d2.content_key != d0.content_key);
    try std.testing.expectEqualSlices(u8, blue, dst);

    // Clamping past EOF always holds the last frame (never falls back to frame 0).
    try std.testing.expectEqual(@as(usize, 2), idx.packetIndexForLocalTime(99.0));

    // 3. FrameLruCache stores, hits, and evicts cleanly.
    var lru = video_source.FrameLruCache.init(allocator, info.frameBytes());
    defer lru.deinit();
    try lru.put(0, d0.content_key, red);
    try lru.put(2, d2.content_key, blue);
    try std.testing.expect(lru.get(0) != null);
    try std.testing.expectEqual(d2.content_key, lru.get(2).?.content_key);

    // 4. StateMediaSet with PNG-in-MOV works in both interactive (LRU) and export (streaming) modes
    //    and reports identical content_key on frames 0 and 1 for Held-Time 4K.
    var egl = try initEglOrSkip();
    defer egl.deinit();
    const caps = gl_mod.GlCaps.queryLive();
    for ([_]bool{ false, true }) |streaming| {
        var media = try video_source.StateMediaSet.init(allocator, proj.dir_path, s.states, caps, 30, streaming);
        defer media.deinit(true);
        const e0 = timeline_mod.evaluate(&s, 0.0, 0, info.aspect());
        try media.updateForEval(s.states, &e0);
        const k0 = media.uploadedContentKey(0).?;

        const e1 = timeline_mod.evaluate(&s, 1.0 / 30.0, 1, info.aspect());
        try media.updateForEval(s.states, &e1);
        const k1 = media.uploadedContentKey(0).?;
        try std.testing.expectEqual(k0, k1);

        const e2 = timeline_mod.evaluate(&s, 2.0 / 30.0, 2, info.aspect());
        try media.updateForEval(s.states, &e2);
        const k2 = media.uploadedContentKey(0).?;
        try std.testing.expect(k2 != k0);
    }
}

test "Interactive Showcase Pillar 1a: capture clip CLI flags, clip sync duration/foley/ix-cue lifecycle, and E2E multi-shot render" {
    const allocator = std.testing.allocator;

    // 1. New CLI flags parse strictly and reject invalid values.
    {
        const ok_args = [_][]const u8{
            "http://127.0.0.1:4173",
            "--dir",
            "/tmp/show",
            "--clip",
            "search",
            "--fps",
            "60",
            "--cursor",
            "--foley",
            "--clock",
            "virtual",
            "--clip-codec",
            "png",
        };
        const opts = try capture_mod.parseCliArgs(&ok_args);
        try std.testing.expectEqualStrings("search", opts.clip_id.?);
        try std.testing.expectEqual(@as(?u32, 60), opts.fps);
        try std.testing.expect(opts.cursor);
        try std.testing.expect(opts.foley);
        try std.testing.expectEqual(capture_mod.CaptureClock.virtual, opts.clock);
        try std.testing.expectEqual(capture_mod.CaptureClipCodec.png, opts.clip_codec);

        const bad_fps = [_][]const u8{ "http://127.0.0.1", "--fps", "45" };
        try std.testing.expectError(error.InvalidFps, capture_mod.parseCliArgs(&bad_fps));
        const bad_clock = [_][]const u8{ "http://127.0.0.1", "--clock", "wall" };
        try std.testing.expectError(error.InvalidClock, capture_mod.parseCliArgs(&bad_clock));
        const bad_codec = [_][]const u8{ "http://127.0.0.1", "--clip-codec", "vp9" };
        try std.testing.expectError(error.InvalidClipCodec, capture_mod.parseCliArgs(&bad_codec));
    }

    // 2. syncCapturedStatesAndCuesIntoStageGuarded extends duration to clip length, preserves user cues,
    //    strips stale `ix.*` cues on recapture, and scaffolds tactile `--foley` stems + isolated `audio_beat`s.
    var preset = stage_mod.makePreset("capture-clip-sync", .macro_reveal);
    const user_cues = [_]stage_mod.Cue{
        .{ .id = "user_note", .label = "Director Note", .t_sec = 0.25, .kind = "marker" },
        .{ .id = "ix.old.key.001", .label = "Stale Key", .t_sec = 0.50, .kind = "marker" },
    };
    preset.cues = &user_cues;
    var proj = try TestProject.init(&preset);
    defer proj.deinit();

    const cap_states = [_]capture_mod.CapturedState{.{
        .id = "search",
        .label = "Search Clip",
        .rel_path = "frames/01-search.mov",
        .t_sec = 0.0,
        .duration_sec = 5.5,
        .is_clip = true,
    }};
    const cap_cues = [_]capture_mod.CapturedCue{
        .{ .id = "ix.search.click.001", .label = "Click #search", .t_sec = 0.50, .action_kind = "click", .clip_id = "search" },
        .{ .id = "ix.search.key.001", .label = "Key 1", .t_sec = 1.00, .action_kind = "key", .clip_id = "search" },
        .{ .id = "ix.search.key.002", .label = "Key 2", .t_sec = 1.08, .action_kind = "key", .clip_id = "search" },
        .{ .id = "ix.search.press.001", .label = "Press Enter", .t_sec = 2.00, .action_kind = "press", .clip_id = "search" },
    };
    try capture_mod.syncCapturedStatesAndCuesIntoStageGuarded(
        allocator,
        proj.dir_path,
        1280,
        720,
        &cap_states,
        &cap_cues,
        60,
        true,
        .{ .keep = true },
    );

    var loaded = try stage_mod.loadFromFile(allocator, proj.stage_path);
    defer loaded.deinit();
    const st = loaded.stage();
    try std.testing.expectEqualStrings("0.2", st.schema_version);
    try std.testing.expectApproxEqAbs(@as(f64, 5.5), st.meta.duration_sec, 1e-6);
    try std.testing.expectEqual(@as(usize, 3), st.audio.?.stems.?.len);

    var saw_user = false;
    var saw_stale = false;
    var saw_new_key = false;
    var beat_count: usize = 0;
    for (st.cues) |c| {
        if (std.mem.eql(u8, c.id, "user_note")) saw_user = true;
        if (std.mem.eql(u8, c.id, "ix.old.key.001")) saw_stale = true;
        if (std.mem.eql(u8, c.id, "ix.search.key.001")) saw_new_key = true;
        if (std.mem.eql(u8, c.kind, "audio_beat")) beat_count += 1;
    }
    try std.testing.expect(saw_user);
    try std.testing.expect(!saw_stale);
    try std.testing.expect(saw_new_key);
    try std.testing.expectEqual(@as(usize, 2), beat_count); // click @ 0.5s and press @ 2.0s are isolated >= 200ms!
}

// ---- Issue #33: Multi-Object Stages, Object Pose Keyframes & Shaped Objects ----

test "issue #33: schema v0.3 multi-object round-trip, validation, monotonic promotion, and pose clipping" {
    const allocator = std.testing.allocator;

    // 1. v0.3 multi-object stage with empty root `states`, object pose keyframes, surface overrides,
    //    texture_alpha and mask round-trips cleanly.
    const obj_states_a = [_]stage_mod.UiState{
        .{ .id = "card_a_0", .t_sec = 0.0, .source = "frames/a.png" },
    };
    const obj_states_b = [_]stage_mod.UiState{
        .{ .id = "logo_b_0", .t_sec = 0.0, .source = "frames/b.png" },
    };
    const obj_kfs_a = [_]stage_mod.ObjectKeyframe{
        .{ .id = "okf0", .t_sec = 0.0, .easing = "linear", .pose = .{ .position = .{ -0.4, 0.0, 0.2 }, .rotation_deg = .{ 0.0, -15.0, 0.0 } } },
        .{ .id = "okf1", .t_sec = 2.0, .easing = "cubic_out", .bezier = .{ 0.25, 0.1, 0.25, 1.0 }, .pose = .{ .position = .{ 0.4, 0.1, 0.5 }, .rotation_deg = .{ 5.0, 15.0, 10.0 } } },
    };
    const objs = [_]stage_mod.StageObject{
        .{
            .id = "card_a",
            .label = "Hero Card",
            .pose = .{ .position = .{ -0.4, 0.0, 0.2 }, .rotation_deg = .{ 0.0, -15.0, 0.0 } },
            .plane_width_m = 1.2,
            .corner_radius_px = 18.0,
            .bezel_mm = 4.0,
            .states = &obj_states_a,
            .keyframes = &obj_kfs_a,
            .surface = .{ .subpixel_layout = "oled_stripe", .glass_reflectivity = 0.35, .light_pool_intensity = 0.6 },
        },
        .{
            .id = "logo_b",
            .pose = .{ .position = .{ 0.0, 0.0, 0.7 }, .rotation_deg = .{ 0.0, 0.0, 0.0 } },
            .plane_width_m = 0.6,
            .alpha_mode = "texture_alpha",
            .mask = "frames/logo-mask.png",
            .states = &obj_states_b,
        },
    };
    var s = stage_mod.makePreset("multi-v3", .macro_reveal);
    s.schema_version = stage_mod.SCHEMA_VERSION_V3;
    s.states = &.{};
    s.objects = &objs;
    try s.validate();

    const json1 = try stage_mod.serializeAlloc(allocator, &s);
    defer allocator.free(json1);
    var parsed = try stage_mod.loadFromSlice(allocator, json1);
    defer parsed.deinit();
    const json2 = try stage_mod.serializeAlloc(allocator, parsed.stage());
    defer allocator.free(json2);
    try std.testing.expectEqualStrings(json1, json2);
    try std.testing.expectEqual(@as(usize, 2), parsed.stage().objects.?.len);
    // Shaped object defaults corner_radius_px & bezel_mm to 0 when omitted.
    try std.testing.expectEqual(@as(f32, 0.0), parsed.stage().objects.?[1].effectiveCornerRadiusPx(s.stage, s.surface));
    try std.testing.expectEqual(@as(f32, 0.0), parsed.stage().objects.?[1].effectiveBezelMm(s.stage, s.surface));

    // 2. Monotonic schema version promotion: v0.3 never downgrades to v0.2!
    var s_prom = parsed.stage().*;
    s_prom.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V2);
    try std.testing.expectEqualStrings(stage_mod.SCHEMA_VERSION_V3, s_prom.schema_version);
    var s_v1 = stage_mod.makePreset("v1", .macro_reveal);
    s_v1.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V2);
    try std.testing.expectEqualStrings(stage_mod.SCHEMA_VERSION_V2, s_v1.schema_version);

    // 3. pastEnd counts object states & object keyframes past duration.
    const pe = stage_mod.pastEnd(&s, 1.0, 60);
    try std.testing.expect(pe.keyframes >= 1);

    // 4. Validation rejects malformed multi-object definitions.
    {
        var bad = s;
        bad.objects = &.{};
        try std.testing.expectError(error.EmptyObjects, bad.validate());
    }
    {
        var bad_objs = objs;
        bad_objs[1].id = "card_a";
        var bad = s;
        bad.objects = &bad_objs;
        try std.testing.expectError(error.DuplicateObjectId, bad.validate());
    }
    {
        var bad_objs = objs;
        bad_objs[0].id = "";
        var bad = s;
        bad.objects = &bad_objs;
        try std.testing.expectError(error.EmptyObjectId, bad.validate());
    }
    {
        var bad_objs = objs;
        bad_objs[0].pose.position[0] = std.math.nan(f32);
        var bad = s;
        bad.objects = &bad_objs;
        try std.testing.expectError(error.NonFiniteParameter, bad.validate());
    }
    {
        var bad_objs = objs;
        bad_objs[0].plane_width_m = 0.0;
        var bad = s;
        bad.objects = &bad_objs;
        try std.testing.expectError(error.InvalidObjectSize, bad.validate());
    }
    {
        var bad_objs = objs;
        bad_objs[0].alpha_mode = "bogus";
        var bad = s;
        bad.objects = &bad_objs;
        try std.testing.expectError(error.InvalidAlphaMode, bad.validate());
    }
    {
        var bad_objs = objs;
        bad_objs[0].mask = "";
        var bad = s;
        bad.objects = &bad_objs;
        try std.testing.expectError(error.InvalidMaskPath, bad.validate());
    }
    {
        var bad_objs = objs;
        bad_objs[0].states = &.{};
        var bad = s;
        bad.objects = &bad_objs;
        try std.testing.expectError(error.NoStates, bad.validate());
    }
    {
        const bad_kfs = [_]stage_mod.ObjectKeyframe{
            .{ .id = "k1", .t_sec = 2.0, .pose = .{} },
            .{ .id = "k2", .t_sec = 1.0, .pose = .{} },
        };
        var bad_objs = objs;
        bad_objs[0].keyframes = &bad_kfs;
        var bad = s;
        bad.objects = &bad_objs;
        try std.testing.expectError(error.UnsortedKeyframes, bad.validate());
    }

    // 5. Object pose evaluation & identity matrix exactness.
    const id_m = cam_mod.modelMatrixFromPose(.{ 0, 0, 0 }, .{ 0, 0, 0 });
    const exact_id = cam_mod.identityMat4();
    try std.testing.expectEqualSlices(f32, &exact_id, &id_m);

    const oe0 = timeline_mod.evaluateObject(&objs[0], 0.0);
    const oe1 = timeline_mod.evaluateObject(&objs[0], 1.0);
    const oe2 = timeline_mod.evaluateObject(&objs[0], 2.0);
    const oe3 = timeline_mod.evaluateObject(&objs[0], 3.5); // held past end
    try std.testing.expectApproxEqAbs(@as(f32, -0.4), oe0.pose.position[0], 1e-5);
    try std.testing.expect(oe1.pose.position[0] > oe0.pose.position[0] and oe1.pose.position[0] < oe2.pose.position[0]);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), oe2.pose.position[0], 1e-5);
    try std.testing.expectApproxEqAbs(oe2.pose.position[0], oe3.pose.position[0], 1e-6);

    // 6. Generalized CPU frustum clipping on rotated & translated 3D objects stays strictly inside GL clip volume.
    const proj = cam_mod.perspective(cam_mod.verticalFovRad(50.0), 16.0 / 9.0, pipe_mod.NEAR_PLANE_M, pipe_mod.FAR_PLANE_M);
    const view = cam_mod.lookAtWithRoll(.{ 0.0, 0.0, 1.2 }, .{ 0.0, 0.0, 0.0 }, 0.0);
    const test_poses = [_]stage_mod.ObjectPose{
        .{ .position = .{ 0.0, 0.0, 1.15 }, .rotation_deg = .{ 25.0, 40.0, -15.0 } }, // straddles near plane
        .{ .position = .{ 0.4, -0.1, 0.4 }, .rotation_deg = .{ -20.0, 45.0, 12.0 } }, // straddles right side plane
        .{ .position = .{ 0.0, 0.0, -0.5 }, .rotation_deg = .{ 0.0, 180.0, 0.0 } }, // back-facing
    };
    for (test_poses) |tp| {
        const m = cam_mod.modelMatrixFromPose(tp.position, tp.rotation_deg);
        const mv = cam_mod.mulMat4F64ToF32(view, m);
        const clipped = pipe_mod.clipPlaneQuadToFrustum(1.6, 0.9, &mv, &proj);
        try std.testing.expect(clipped.count >= 3);
        for (clipped.verts[0..clipped.count]) |v| {
            const lx = v.x * 1.6;
            const ly = v.y * 0.9;
            const vx = mv[0] * lx + mv[4] * ly + mv[12];
            const vy = mv[1] * lx + mv[5] * ly + mv[13];
            const vz = mv[2] * lx + mv[6] * ly + mv[14];
            const vw = mv[3] * lx + mv[7] * ly + mv[15];
            const cx = proj[0] * vx + proj[4] * vy + proj[8] * vz + proj[12] * vw;
            const cy = proj[1] * vx + proj[5] * vy + proj[9] * vz + proj[13] * vw;
            const cz = proj[2] * vx + proj[6] * vy + proj[10] * vz + proj[14] * vw;
            const cw = proj[3] * vx + proj[7] * vy + proj[11] * vz + proj[15] * vw;
            try std.testing.expect(cw > 0.0);
            try std.testing.expect(@abs(cx) <= cw);
            try std.testing.expect(@abs(cy) <= cw);
            try std.testing.expect(cz >= -cw and cz <= cw);
        }
    }
}

test "issue #33: multi-object depth occlusion, crossing planes, near bokeh bleed over sharp far plane, and determinism" {
    const allocator = std.testing.allocator;
    var egl = try initEglOrSkip();
    defer egl.deinit();

    const caps = gl_mod.GlCaps.queryLive();
    var pipeline = try pipe_mod.Pipeline.init(caps, 320, 180);
    defer pipeline.deinit();

    var base = stage_mod.makePreset("multi-occ", .macro_reveal);
    var proj = try TestProject.init(&base);
    defer proj.deinit();

    const frames_dir = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "frames" });
    defer allocator.free(frames_dir);
    try safe_fs.ensureDirPath(frames_dir);

    const red_path = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "frames", "red.png" });
    defer allocator.free(red_path);
    const blue_path = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "frames", "blue.png" });
    defer allocator.free(blue_path);
    const green_path = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "frames", "green.png" });
    defer allocator.free(green_path);
    try writeSolidTestPng(allocator, red_path, 128, 128, .{ 235, 35, 35, 255 });
    try writeSolidTestPng(allocator, blue_path, 128, 128, .{ 35, 90, 240, 255 });
    try writeSolidTestPng(allocator, green_path, 128, 128, .{ 35, 230, 80, 255 });

    const kfs = [_]stage_mod.Keyframe{
        .{
            .id = "cam",
            .t_sec = 0.0,
            .camera = .{ .position = .{ 0.0, 0.0, 2.0 }, .target = .{ 0.0, 0.0, 0.0 }, .roll_deg = 0.0 },
        },
    };
    const st_red = [_]stage_mod.UiState{.{ .id = "r0", .t_sec = 0.0, .source = "frames/red.png" }};
    const st_blue = [_]stage_mod.UiState{.{ .id = "b0", .t_sec = 0.0, .source = "frames/blue.png" }};
    const st_green = [_]stage_mod.UiState{.{ .id = "g0", .t_sec = 0.0, .source = "frames/green.png" }};

    // Far red plane at z=0 (in focus at 2.0m); near blue plane at z=0.8 (depth=1.2m, heavily defocused) on left half.
    const obj_far = stage_mod.StageObject{
        .id = "far_red",
        .pose = .{ .position = .{ 0.0, 0.0, 0.0 } },
        .plane_width_m = 1.6,
        .corner_radius_px = 0.0,
        .bezel_mm = 0.0,
        .states = &st_red,
    };
    const obj_near = stage_mod.StageObject{
        .id = "near_blue",
        .pose = .{ .position = .{ -0.25, 0.0, 0.8 } },
        .plane_width_m = 0.50,
        .corner_radius_px = 0.0,
        .bezel_mm = 0.0,
        .states = &st_blue,
    };

    var s = base;
    s.schema_version = stage_mod.SCHEMA_VERSION_V3;
    s.stage.background_mode = "void";
    s.stage.background_color = .{ 0.0, 0.0, 0.0 };
    s.lens.focal_length_mm = 50.0;
    s.lens.aperture_fstop = 1.2;
    s.lens.focus_distance_m = 2.0;
    s.lens.focus_point_uv = null;
    s.lens.max_coc_px = 36.0;
    s.surface.subpixel_strength = 0.0;
    s.surface.glass_reflectivity = 0.0;
    s.surface.light_pool_intensity = 0.0;
    s.film.bloom_intensity = 0.0;
    s.film.vignette = 0.0;
    s.film.grain_amount = 0.0;
    s.film.chromatic_aberration = 0.0;
    s.film.axial_ca = 0.0;
    s.keyframes = &kfs;
    s.states = &.{};

    const rgba_a = try allocator.alloc(u8, 320 * 180 * 4);
    defer allocator.free(rgba_a);
    const rgba_b = try allocator.alloc(u8, 320 * 180 * 4);
    defer allocator.free(rgba_b);

    // Test BOTH array orders (`[far, near]` and `[near, far]`) to verify hardware depth occlusion is order-independent.
    const orders = [_][2]stage_mod.StageObject{
        .{ obj_far, obj_near },
        .{ obj_near, obj_far },
    };
    for (orders) |ord| {
        s.objects = &ord;
        var media = try video_source.SceneMediaSet.init(allocator, proj.dir_path, &s, caps, false);
        defer media.deinit(true);
        const eval = timeline_mod.evaluate(&s, 0.0, 0, media.planeAspect());
        const out_a = pipeline.renderScene(&s, &eval, &media, .film, .{ .dof_taps = 64 }, false);
        try std.testing.expectEqual(@as(gl_mod.c.GLenum, gl_mod.c.GL_NO_ERROR), gl_mod.c.glGetError());
        pipeline.readbackRgba8(out_a.fbo, rgba_a);

        // Determinism check
        const out_b = pipeline.renderScene(&s, &eval, &media, .film, .{ .dof_taps = 64 }, false);
        pipeline.readbackRgba8(out_b.fbo, rgba_b);
        try std.testing.expectEqualSlices(u8, rgba_a, rgba_b);

        // Center of near blue plane (left of center, x ~ 105, y = 90) must occlude far red plane.
        const near_px = (90 * 320 + 105) * 4;
        try std.testing.expect(@as(i32, rgba_a[near_px + 2]) > @as(i32, rgba_a[near_px + 0]) + 60);

        // Pure far red plane on far right (x = 250, y = 90) must remain red.
        const far_px = (90 * 320 + 250) * 4;
        try std.testing.expect(@as(i32, rgba_a[far_px + 0]) > @as(i32, rgba_a[far_px + 2]) + 80);

        // Right outside the near blue plane's right edge (around x = 160..172, y = 90):
        // defocused near blue bokeh must bleed over the sharp far red plane (lifting B well above pure far red).
        const pure_far_b: i32 = rgba_a[far_px + 2];
        var bleed_found = false;
        for (155..185) |x| {
            const p = (90 * 320 + x) * 4;
            if (rgba_a[p + 0] > 90 and @as(i32, rgba_a[p + 2]) > pure_far_b + 20) {
                bleed_found = true;
                break;
            }
        }
        try std.testing.expect(bleed_found);

        // Stage & Passes modes must also render cleanly with GL_NO_ERROR.
        _ = pipeline.renderScene(&s, &eval, &media, .stage, .{ .dof_taps = 32 }, false);
        _ = pipeline.renderScene(&s, &eval, &media, .passes, .{ .dof_taps = 32 }, false);
        try std.testing.expectEqual(@as(gl_mod.c.GLenum, gl_mod.c.GL_NO_ERROR), gl_mod.c.glGetError());
    }

    // Crossing / intersecting planes: +35 deg yaw (red) vs -35 deg yaw (green) intersecting at x=0!
    // Left half of the screen has red closer; right half has green closer (or vice versa by right-handed Ry).
    const cross_objs = [_]stage_mod.StageObject{
        .{
            .id = "cross_a",
            .pose = .{ .position = .{ 0.0, 0.0, 0.0 }, .rotation_deg = .{ 0.0, 35.0, 0.0 } },
            .plane_width_m = 1.4,
            .corner_radius_px = 0.0,
            .bezel_mm = 0.0,
            .states = &st_red,
        },
        .{
            .id = "cross_b",
            .pose = .{ .position = .{ 0.0, 0.0, 0.0 }, .rotation_deg = .{ 0.0, -35.0, 0.0 } },
            .plane_width_m = 1.4,
            .corner_radius_px = 0.0,
            .bezel_mm = 0.0,
            .states = &st_green,
        },
    };
    s.lens.aperture_fstop = 16.0;
    s.objects = &cross_objs;
    var cross_media = try video_source.SceneMediaSet.init(allocator, proj.dir_path, &s, caps, false);
    defer cross_media.deinit(true);
    const cross_eval = timeline_mod.evaluate(&s, 0.0, 0, cross_media.planeAspect());
    const cross_out = pipeline.renderScene(&s, &cross_eval, &cross_media, .film, .{ .dof_taps = 16 }, false);
    try std.testing.expectEqual(@as(gl_mod.c.GLenum, gl_mod.c.GL_NO_ERROR), gl_mod.c.glGetError());
    pipeline.readbackRgba8(cross_out.fbo, rgba_a);

    const left_px = (90 * 320 + 115) * 4;
    const right_px = (90 * 320 + 205) * 4;
    const left_is_red = @as(i32, rgba_a[left_px + 0]) > @as(i32, rgba_a[left_px + 1]) + 50;
    const left_is_green = @as(i32, rgba_a[left_px + 1]) > @as(i32, rgba_a[left_px + 0]) + 50;
    const right_is_red = @as(i32, rgba_a[right_px + 0]) > @as(i32, rgba_a[right_px + 1]) + 50;
    const right_is_green = @as(i32, rgba_a[right_px + 1]) > @as(i32, rgba_a[right_px + 0]) + 50;
    try std.testing.expect((left_is_red and right_is_green) or (left_is_green and right_is_red));
}

test "issue #33: object pose keyframe animation moves object monotonically with fixed camera" {
    const allocator = std.testing.allocator;
    var egl = try initEglOrSkip();
    defer egl.deinit();

    const caps = gl_mod.GlCaps.queryLive();
    var pipeline = try pipe_mod.Pipeline.init(caps, 320, 180);
    defer pipeline.deinit();

    var base = stage_mod.makePreset("obj-anim", .macro_reveal);
    var proj = try TestProject.init(&base);
    defer proj.deinit();

    const frames_dir = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "frames" });
    defer allocator.free(frames_dir);
    try safe_fs.ensureDirPath(frames_dir);

    const white_path = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "frames", "white.png" });
    defer allocator.free(white_path);
    try writeSolidTestPng(allocator, white_path, 128, 128, .{ 240, 240, 240, 255 });

    const kfs = [_]stage_mod.Keyframe{
        .{ .id = "fixed_cam", .t_sec = 0.0, .camera = .{ .position = .{ 0.0, 0.0, 2.0 }, .target = .{ 0.0, 0.0, 0.0 } } },
    };
    const obj_kfs = [_]stage_mod.ObjectKeyframe{
        .{ .id = "start", .t_sec = 0.0, .easing = "linear", .pose = .{ .position = .{ -0.45, 0.0, 0.0 }, .rotation_deg = .{ 0.0, 0.0, 0.0 } } },
        .{ .id = "end", .t_sec = 1.0, .easing = "linear", .pose = .{ .position = .{ 0.45, 0.0, 0.0 }, .rotation_deg = .{ 0.0, 0.0, 25.0 } } },
    };
    const obj_states = [_]stage_mod.UiState{.{ .id = "w0", .t_sec = 0.0, .source = "frames/white.png" }};
    const objs = [_]stage_mod.StageObject{
        .{
            .id = "mover",
            .plane_width_m = 0.35,
            .corner_radius_px = 0.0,
            .bezel_mm = 0.0,
            .states = &obj_states,
            .keyframes = &obj_kfs,
        },
    };

    var s = base;
    s.schema_version = stage_mod.SCHEMA_VERSION_V3;
    s.meta.duration_sec = 1.0;
    s.stage.background_mode = "void";
    s.stage.background_color = .{ 0.0, 0.0, 0.0 };
    s.lens.focal_length_mm = 50.0;
    s.lens.aperture_fstop = 8.0;
    s.lens.focus_distance_m = 2.0;
    s.lens.focus_point_uv = null;
    s.surface.subpixel_strength = 0.0;
    s.surface.glass_reflectivity = 0.0;
    s.surface.light_pool_intensity = 0.0;
    s.film.bloom_intensity = 0.0;
    s.film.vignette = 0.0;
    s.film.grain_amount = 0.0;
    s.keyframes = &kfs;
    s.states = &.{};
    s.objects = &objs;

    var media = try video_source.SceneMediaSet.init(allocator, proj.dir_path, &s, caps, false);
    defer media.deinit(true);

    const rgba = try allocator.alloc(u8, 320 * 180 * 4);
    defer allocator.free(rgba);
    const rgba_mid2 = try allocator.alloc(u8, 320 * 180 * 4);
    defer allocator.free(rgba_mid2);

    const times = [_]f64{ 0.0, 0.5, 1.0 };
    var centroids: [3]f64 = undefined;
    var hashes: [3][32]u8 = undefined;

    for (times, 0..) |t, ti| {
        const eval = timeline_mod.evaluate(&s, t, ti, media.planeAspect());
        hashes[ti] = pipeline.computeSceneOpticalHashes(&s, &eval, &media, .film, .{ .dof_taps = 16 }, false).pass13;
        const out = pipeline.renderScene(&s, &eval, &media, .film, .{ .dof_taps = 16, .enable_held_skip = true }, false);
        pipeline.readbackRgba8(out.fbo, rgba);
        var sum_w: f64 = 0.0;
        var sum_wx: f64 = 0.0;
        for (0..180) |y| {
            for (0..320) |x| {
                const luma: f64 = @floatFromInt(rgba[(y * 320 + x) * 4]);
                if (luma > 40.0) {
                    sum_w += luma;
                    sum_wx += luma * @as(f64, @floatFromInt(x));
                }
            }
        }
        try std.testing.expect(sum_w > 1000.0);
        centroids[ti] = sum_wx / sum_w;
        if (ti == 1) @memcpy(rgba_mid2, rgba);
    }

    // Monotonic left -> center -> right motion
    try std.testing.expect(centroids[0] < 130.0);
    try std.testing.expect(centroids[1] > centroids[0] + 25.0);
    try std.testing.expect(centroids[2] > centroids[1] + 25.0);
    try std.testing.expect(centroids[2] > 190.0);

    // Held-time hashes must differ across moving frames
    try std.testing.expect(!std.mem.eql(u8, &hashes[0], &hashes[1]));
    try std.testing.expect(!std.mem.eql(u8, &hashes[1], &hashes[2]));

    // Determinism at t=0.5
    const eval_mid = timeline_mod.evaluate(&s, 0.5, 1, media.planeAspect());
    const out_mid = pipeline.renderScene(&s, &eval_mid, &media, .film, .{ .dof_taps = 16 }, false);
    pipeline.readbackRgba8(out_mid.fbo, rgba);
    try std.testing.expectEqualSlices(u8, rgba_mid2, rgba);

    // Deterministic shutter motion blur must also blur moving objects even when the camera is fixed!
    s.meta.fps = 24;
    s.film.shutter_angle_deg = 180.0;
    s.film.shutter_samples = 8;
    const eval_blur = timeline_mod.evaluate(&s, 0.5, 12, media.planeAspect());
    const out_blur_a = pipeline.renderScene(&s, &eval_blur, &media, .film, .{ .dof_taps = 16 }, false);
    pipeline.readbackRgba8(out_blur_a.fbo, rgba);
    try std.testing.expect(!std.mem.eql(u8, rgba_mid2, rgba));
    const rgba_blur_b = try allocator.alloc(u8, 320 * 180 * 4);
    defer allocator.free(rgba_blur_b);
    const out_blur_b = pipeline.renderScene(&s, &eval_blur, &media, .film, .{ .dof_taps = 16 }, false);
    pipeline.readbackRgba8(out_blur_b.fbo, rgba_blur_b);
    try std.testing.expectEqualSlices(u8, rgba, rgba_blur_b);
}

test "issue #33: shaped objects via texture_alpha and mask (cutout holes reveal behind-plane, smooth transparent DoF)" {
    const allocator = std.testing.allocator;
    var egl = try initEglOrSkip();
    defer egl.deinit();

    const caps = gl_mod.GlCaps.queryLive();
    var pipeline = try pipe_mod.Pipeline.init(caps, 320, 180);
    defer pipeline.deinit();

    var base = stage_mod.makePreset("shaped", .macro_reveal);
    var proj = try TestProject.init(&base);
    defer proj.deinit();

    const frames_dir = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "frames" });
    defer allocator.free(frames_dir);
    try safe_fs.ensureDirPath(frames_dir);

    // 1. Solid orange behind-plane texture
    const orange_path = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "frames", "orange.png" });
    defer allocator.free(orange_path);
    try writeSolidTestPng(allocator, orange_path, 128, 128, .{ 240, 130, 20, 255 });

    // 2. Cyan donut RGBA PNG: transparent center hole (r < 0.22), opaque cyan ring (0.22 <= r <= 0.42), transparent outside (r > 0.42)
    const donut_path = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "frames", "donut.png" });
    defer allocator.free(donut_path);
    {
        const sz: u32 = 128;
        const buf = try allocator.alloc(u8, sz * sz * 4);
        defer allocator.free(buf);
        for (0..sz) |y| {
            for (0..sz) |x| {
                const u = (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(sz)) - 0.5;
                const v = (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(sz)) - 0.5;
                const r = @sqrt(u * u + v * v);
                const in_ring = r >= 0.20 and r <= 0.42;
                const p = (y * sz + x) * 4;
                buf[p + 0] = if (in_ring) 30 else 0;
                buf[p + 1] = if (in_ring) 220 else 0;
                buf[p + 2] = if (in_ring) 245 else 0;
                buf[p + 3] = if (in_ring) 255 else 0;
            }
        }
        try png_io.savePng(allocator, donut_path, sz, sz, buf, false);
    }

    // 3. Grayscale circular mask PNG (white circle r <= 0.35 on black background) + opaque purple fill PNG
    const mask_path = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "frames", "circle-mask.png" });
    defer allocator.free(mask_path);
    const purple_path = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "frames", "purple.png" });
    defer allocator.free(purple_path);
    try writeSolidTestPng(allocator, purple_path, 128, 128, .{ 175, 40, 235, 255 });
    {
        const sz: u32 = 128;
        const buf = try allocator.alloc(u8, sz * sz * 4);
        defer allocator.free(buf);
        for (0..sz) |y| {
            for (0..sz) |x| {
                const u = (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(sz)) - 0.5;
                const v = (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(sz)) - 0.5;
                const r = @sqrt(u * u + v * v);
                const lum: u8 = if (r <= 0.35) 255 else 0;
                const p = (y * sz + x) * 4;
                buf[p + 0] = lum;
                buf[p + 1] = lum;
                buf[p + 2] = lum;
                buf[p + 3] = 255;
            }
        }
        try png_io.savePng(allocator, mask_path, sz, sz, buf, false);
    }

    const kfs = [_]stage_mod.Keyframe{
        .{ .id = "cam", .t_sec = 0.0, .camera = .{ .position = .{ 0.0, 0.0, 2.0 }, .target = .{ 0.0, 0.0, 0.0 } } },
    };
    const st_orange = [_]stage_mod.UiState{.{ .id = "bg0", .t_sec = 0.0, .source = "frames/orange.png" }};
    const st_donut = [_]stage_mod.UiState{.{ .id = "fg0", .t_sec = 0.0, .source = "frames/donut.png" }};
    const st_purple = [_]stage_mod.UiState{.{ .id = "mp0", .t_sec = 0.0, .source = "frames/purple.png" }};

    var s = base;
    s.schema_version = stage_mod.SCHEMA_VERSION_V3;
    s.stage.background_mode = "void";
    s.stage.background_color = .{ 0.0, 0.0, 0.0 };
    s.lens.focal_length_mm = 50.0;
    s.lens.aperture_fstop = 8.0;
    s.lens.focus_distance_m = 1.7;
    s.lens.focus_point_uv = null;
    s.surface.subpixel_strength = 0.0;
    s.surface.glass_reflectivity = 0.0;
    s.surface.light_pool_intensity = 0.0;
    s.film.bloom_intensity = 0.0;
    s.film.vignette = 0.0;
    s.film.grain_amount = 0.0;
    s.film.chromatic_aberration = 0.0;
    s.film.axial_ca = 0.0;
    s.keyframes = &kfs;
    s.states = &.{};

    const rgba = try allocator.alloc(u8, 320 * 180 * 4);
    defer allocator.free(rgba);

    // Subtest A: texture_alpha donut in front of orange plane -> center hole AND outside show orange; ring shows cyan!
    {
        const objs = [_]stage_mod.StageObject{
            .{ .id = "behind", .pose = .{ .position = .{ 0.0, 0.0, 0.0 } }, .plane_width_m = 1.6, .corner_radius_px = 0.0, .bezel_mm = 0.0, .states = &st_orange },
            .{ .id = "donut", .pose = .{ .position = .{ 0.0, 0.0, 0.5 } }, .plane_width_m = 0.70, .alpha_mode = "texture_alpha", .states = &st_donut },
        };
        s.objects = &objs;
        var media = try video_source.SceneMediaSet.init(allocator, proj.dir_path, &s, caps, false);
        defer media.deinit(true);
        const eval = timeline_mod.evaluate(&s, 0.0, 0, media.planeAspect());
        const out = pipeline.renderScene(&s, &eval, &media, .film, .{ .dof_taps = 16 }, false);
        try std.testing.expectEqual(@as(gl_mod.c.GLenum, gl_mod.c.GL_NO_ERROR), gl_mod.c.glGetError());
        pipeline.readbackRgba8(out.fbo, rgba);

        // Center (160, 90) is inside the donut hole -> behind orange plane must be visible!
        const center = (90 * 320 + 160) * 4;
        try std.testing.expect(@as(i32, rgba[center + 0]) > @as(i32, rgba[center + 2]) + 80);

        // Ring sample (~30% of donut radius to the right of center: x ~ 190, y = 90) -> foreground cyan!
        var found_cyan = false;
        for (180..205) |x| {
            const p = (90 * 320 + x) * 4;
            if (@as(i32, rgba[p + 2]) > @as(i32, rgba[p + 0]) + 80) {
                found_cyan = true;
                break;
            }
        }
        try std.testing.expect(found_cyan);

        // Corner of donut's bounding quad (inside quad, outside outer radius, over behind orange plane)
        const outside = (50 * 320 + 240) * 4;
        try std.testing.expect(@as(i32, rgba[outside + 0]) > @as(i32, rgba[outside + 2]) + 80);
    }

    // Subtest B: static PNG `mask` on opaque purple plane over orange behind-plane!
    {
        const objs = [_]stage_mod.StageObject{
            .{ .id = "behind", .pose = .{ .position = .{ 0.0, 0.0, 0.0 } }, .plane_width_m = 1.6, .corner_radius_px = 0.0, .bezel_mm = 0.0, .states = &st_orange },
            .{ .id = "masked_circle", .pose = .{ .position = .{ 0.0, 0.0, 0.5 } }, .plane_width_m = 0.70, .mask = "frames/circle-mask.png", .states = &st_purple },
        };
        s.objects = &objs;
        var media = try video_source.SceneMediaSet.init(allocator, proj.dir_path, &s, caps, false);
        defer media.deinit(true);
        const eval = timeline_mod.evaluate(&s, 0.0, 0, media.planeAspect());
        const out = pipeline.renderScene(&s, &eval, &media, .film, .{ .dof_taps = 16 }, false);
        try std.testing.expectEqual(@as(gl_mod.c.GLenum, gl_mod.c.GL_NO_ERROR), gl_mod.c.glGetError());
        pipeline.readbackRgba8(out.fbo, rgba);

        // Center (inside mask circle) -> purple (B > G + 80)
        const center = (90 * 320 + 160) * 4;
        try std.testing.expect(@as(i32, rgba[center + 2]) > @as(i32, rgba[center + 1]) + 80);
        // Outside mask circle (inside quad corner, over behind orange plane) -> orange (R > B + 80)
        const outside = (50 * 320 + 240) * 4;
        try std.testing.expect(@as(i32, rgba[outside + 0]) > @as(i32, rgba[outside + 2]) + 80);
    }

    // Subtest C: defocused donut shaped object in `--transparent` mode -> smooth blurred cutout alpha!
    {
        const objs = [_]stage_mod.StageObject{
            .{ .id = "donut_solo", .pose = .{ .position = .{ 0.0, 0.0, 0.5 } }, .plane_width_m = 0.70, .alpha_mode = "texture_alpha", .states = &st_donut },
        };
        s.objects = &objs;
        s.lens.aperture_fstop = 1.4;
        s.lens.focus_distance_m = 2.6; // defocused!
        s.lens.max_coc_px = 28.0;
        var media = try video_source.SceneMediaSet.init(allocator, proj.dir_path, &s, caps, false);
        defer media.deinit(true);
        const eval = timeline_mod.evaluate(&s, 0.0, 0, media.planeAspect());
        const out = pipeline.renderScene(&s, &eval, &media, .film, .{ .dof_taps = 64 }, true);
        try std.testing.expectEqual(@as(gl_mod.c.GLenum, gl_mod.c.GL_NO_ERROR), gl_mod.c.glGetError());
        pipeline.readbackRgba8(out.fbo, rgba);

        // Far corner (0, 0) must be transparent (alpha == 0)
        try std.testing.expectEqual(@as(u8, 0), rgba[3]);
        // Center hole must have low alpha (well below solid ring peak)
        const center_a = rgba[(90 * 320 + 160) * 4 + 3];
        var peak_a: u8 = 0;
        var soft_edge_px: usize = 0;
        for (160..240) |x| {
            const a = rgba[(90 * 320 + x) * 4 + 3];
            if (a > peak_a) peak_a = a;
            if (a >= 20 and a <= 235) soft_edge_px += 1;
        }
        try std.testing.expect(peak_a >= 200);
        try std.testing.expect(center_a < 140);
        try std.testing.expect(soft_edge_px >= 6);
    }
}

test "issue #33: segment cache v6 caches multi-object render and invalidates on mask change" {
    const allocator = std.testing.allocator;
    {
        var probe = try initEglOrSkip();
        probe.deinit();
    }

    var base = stage_mod.makePreset("seg-multi", .macro_reveal);
    var proj = try TestProject.init(&base);
    defer proj.deinit();

    const frames_dir = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "frames" });
    defer allocator.free(frames_dir);
    try safe_fs.ensureDirPath(frames_dir);

    const a_path = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "frames", "a.png" });
    defer allocator.free(a_path);
    const b_path = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "frames", "b.png" });
    defer allocator.free(b_path);
    const mask_path = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "frames", "mask.png" });
    defer allocator.free(mask_path);
    try writeSolidTestPng(allocator, a_path, 64, 64, .{ 220, 60, 40, 255 });
    try writeSolidTestPng(allocator, b_path, 64, 64, .{ 40, 180, 230, 255 });
    try writeSolidTestPng(allocator, mask_path, 64, 64, .{ 255, 255, 255, 255 });

    const kfs = [_]stage_mod.Keyframe{
        .{ .id = "c0", .t_sec = 0.0, .camera = .{ .position = .{ 0.0, 0.0, 2.0 }, .target = .{ 0.0, 0.0, 0.0 } } },
    };
    const st_a = [_]stage_mod.UiState{.{ .id = "a0", .t_sec = 0.0, .source = "frames/a.png" }};
    const st_b = [_]stage_mod.UiState{.{ .id = "b0", .t_sec = 0.0, .source = "frames/b.png" }};
    const objs = [_]stage_mod.StageObject{
        .{ .id = "back", .pose = .{ .position = .{ 0.0, 0.0, 0.0 } }, .plane_width_m = 1.4, .states = &st_a },
        .{ .id = "front", .pose = .{ .position = .{ 0.0, 0.0, 0.4 } }, .plane_width_m = 0.7, .mask = "frames/mask.png", .states = &st_b },
    };
    var s = base;
    s.schema_version = stage_mod.SCHEMA_VERSION_V3;
    s.meta.fps = 24;
    s.meta.duration_sec = 0.5;
    s.meta.resolution = .{ 480, 270 };
    s.keyframes = &kfs;
    s.states = &.{};
    s.objects = &objs;
    s.cues = &.{};

    const stage_path = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "stage.json" });
    defer allocator.free(stage_path);
    try stage_mod.saveAtomic(allocator, stage_path, &s);

    const out_mp4 = try std.Io.Dir.path.join(allocator, &.{ proj.dir_path, "out", "multi-cache.mp4" });
    defer allocator.free(out_mp4);

    // 1. Cold render -> 1 segment rendered, 0 cached.
    const r1 = render_4k.run(allocator, .{
        .project_dir = proj.dir_path,
        .out_path = out_mp4,
        .width = 320,
        .height = 180,
        .dof_taps = 16,
        .codec = .h264,
        .use_cache = true,
    }) catch |err| return skipIfToolMissing(err);
    try std.testing.expectEqual(@as(u64, 1), r1.segments_rendered);
    try std.testing.expectEqual(@as(u64, 0), r1.segments_cached);

    // 2. Warm render -> 0 rendered, 1 cached.
    const r2 = try render_4k.run(allocator, .{
        .project_dir = proj.dir_path,
        .out_path = out_mp4,
        .width = 320,
        .height = 180,
        .dof_taps = 16,
        .codec = .h264,
        .use_cache = true,
    });
    try std.testing.expectEqual(@as(u64, 0), r2.segments_rendered);
    try std.testing.expectEqual(@as(u64, 1), r2.segments_cached);

    // 3. Modify ONLY the mask PNG -> must invalidate segment cache and re-render!
    try writeSolidTestPng(allocator, mask_path, 64, 64, .{ 64, 64, 64, 255 });
    const r3 = try render_4k.run(allocator, .{
        .project_dir = proj.dir_path,
        .out_path = out_mp4,
        .width = 320,
        .height = 180,
        .dof_taps = 16,
        .codec = .h264,
        .use_cache = true,
    });
    try std.testing.expectEqual(@as(u64, 1), r3.segments_rendered);
    try std.testing.expectEqual(@as(u64, 0), r3.segments_cached);
}

test "Issue #29: lens.overscan_px schema round-trip, validation, and MCP set_param" {
    const allocator = std.testing.allocator;

    // 1. Default omitted overscan_px resolves to 0 and is omitted from serialized JSON.
    {
        const s = stage_mod.makePreset("overscan-default", .macro_reveal);
        try std.testing.expect(s.lens.overscan_px == null);
        try std.testing.expectEqual(@as(f32, 0.0), s.lens.effectiveOverscan1080p(s.film.axial_ca));
        try std.testing.expectEqual(@as(u32, 0), pipe_mod.resolveOverscanPx(&s, 1920, 1080, 16384));
        const bytes = try stage_mod.serializeAlloc(allocator, &s);
        defer allocator.free(bytes);
        try std.testing.expect(std.mem.find(u8, bytes, "overscan_px") == null);
    }

    // 2. Numeric (48) and "auto" round-trip cleanly and resolve height-scaled pixel margins.
    {
        var s = stage_mod.makePreset("overscan-rt", .macro_reveal);
        s.lens.max_coc_px = 48.0;
        s.film.axial_ca = 0.0;
        s.lens.overscan_px = .{ .px = 48.0 };
        const bytes_num = try stage_mod.serializeAlloc(allocator, &s);
        defer allocator.free(bytes_num);
        var loaded_num = try stage_mod.loadFromSlice(allocator, bytes_num);
        defer loaded_num.deinit();
        try std.testing.expect(loaded_num.stage().lens.overscan_px != null);
        try std.testing.expect(stage_mod.OverscanSpec.eql(.{ .px = 48.0 }, loaded_num.stage().lens.overscan_px.?));
        try std.testing.expectEqual(@as(u32, 48), pipe_mod.resolveOverscanPx(loaded_num.stage(), 1920, 1080, 16384));
        try std.testing.expectEqual(@as(u32, 96), pipe_mod.resolveOverscanPx(loaded_num.stage(), 3840, 2160, 16384));

        s.lens.overscan_px = .auto;
        s.film.axial_ca = 0.06;
        const bytes_auto = try stage_mod.serializeAlloc(allocator, &s);
        defer allocator.free(bytes_auto);
        try std.testing.expect(std.mem.find(u8, bytes_auto, "\"overscan_px\": \"auto\"") != null);
        var loaded_auto = try stage_mod.loadFromSlice(allocator, bytes_auto);
        defer loaded_auto.deinit();
        try std.testing.expect(stage_mod.OverscanSpec.eql(.auto, loaded_auto.stage().lens.overscan_px.?));
        // 48 * 1.06 = 50.88 -> ceil(50.88) = 51 at 1080p, ceil(101.76) = 102 at 4K.
        try std.testing.expectEqual(@as(u32, 51), pipe_mod.resolveOverscanPx(loaded_auto.stage(), 1920, 1080, 16384));
        try std.testing.expectEqual(@as(u32, 102), pipe_mod.resolveOverscanPx(loaded_auto.stage(), 3840, 2160, 16384));

        // Explicit 0 parses, validates, and resolves to 0.
        s.lens.overscan_px = .{ .px = 0.0 };
        try s.validate();
        try std.testing.expectEqual(@as(u32, 0), pipe_mod.resolveOverscanPx(&s, 1920, 1080, 16384));

        // Negative or > 96 rejected by validate().
        s.lens.overscan_px = .{ .px = -1.0 };
        try std.testing.expectError(error.InvalidOverscan, s.validate());
        s.lens.overscan_px = .{ .px = 97.0 };
        try std.testing.expectError(error.InvalidOverscan, s.validate());
    }

    // 3. Invalid string token rejected by JSON parser.
    {
        var s = stage_mod.makePreset("overscan-bad-str", .macro_reveal);
        s.lens.overscan_px = .auto;
        const bytes = try stage_mod.serializeAlloc(allocator, &s);
        defer allocator.free(bytes);
        const bad = try std.mem.replaceOwned(u8, allocator, bytes, "\"auto\"", "\"wide\"");
        defer allocator.free(bad);
        try std.testing.expectError(error.InvalidEnumTag, stage_mod.loadFromSlice(allocator, bad));
    }

    // 4. MCP `set_param` supports numeric, "auto", 0 (clears to null), and rejects invalid values.
    {
        var s = stage_mod.makePreset("overscan-mcp", .macro_reveal);
        try agent_domain.applyStageParam(&s, "lens.overscan_px", .{ .string = "auto" });
        try std.testing.expect(stage_mod.OverscanSpec.eql(.auto, s.lens.overscan_px.?));
        try agent_domain.applyStageParam(&s, "lens.overscan_px", .{ .integer = 64 });
        try std.testing.expect(stage_mod.OverscanSpec.eql(.{ .px = 64.0 }, s.lens.overscan_px.?));
        try agent_domain.applyStageParam(&s, "lens.overscan_px", .{ .integer = 0 });
        try std.testing.expect(s.lens.overscan_px == null);
        try std.testing.expectError(error.InvalidOverscan, agent_domain.applyStageParam(&s, "lens.overscan_px", .{ .string = "invalid" }));
        try std.testing.expectError(error.InvalidOverscan, agent_domain.applyStageParam(&s, "lens.overscan_px", .{ .bool = true }));
    }
}

test "Issue #29: render overscan preserves centered framing, keeps off-frame DoF/bloom halos on exit, and stays deterministic across odd resizes" {
    const allocator = std.testing.allocator;
    var egl = try initEglOrSkip();
    defer egl.deinit();
    const caps = gl_mod.GlCaps.queryLive();
    const gl = gl_mod.c;

    while (gl.glGetError() != gl.GL_NO_ERROR) {}

    // Solid white UI plane texture for clean halo measurement + crisp edge checks.
    const tex_w: u32 = 128;
    const tex_h: u32 = 72;
    const white = try allocator.alloc(u8, tex_w * tex_h * 4);
    defer allocator.free(white);
    @memset(white, 255);
    var ui_tex = try tex_mod.UiTexture.uploadRgbaLinearMips(allocator, tex_w, tex_h, white, caps);
    defer ui_tex.deinit();
    const state_textures = [_]tex_mod.UiTexture{ ui_tex, ui_tex };

    const states = [_]stage_mod.UiState{.{
        .id = "white",
        .label = "White",
        .t_sec = 0.0,
        .source = "frames/white.png",
        .transition = .{ .type = "cut", .duration_sec = 0.0 },
    }};
    var kfs = [_]stage_mod.Keyframe{.{
        .id = "k",
        .t_sec = 0.0,
        .camera = .{ .position = .{ 0.0, 0.0, 1.2 }, .target = .{ 0.0, 0.0, 0.0 } },
    }};
    var s = stage_mod.makePreset("overscan-29", .macro_reveal);
    s.stage.background_mode = "void";
    s.stage.background_color = .{ 0.0, 0.0, 0.0 };
    s.stage.plane_width_m = 0.10;
    s.stage.corner_radius_px = 0.0;
    s.stage.bezel_mm = 0.0;
    s.lens.focal_length_mm = 85.0;
    s.lens.aperture_fstop = 1.4;
    s.lens.focus_distance_m = 3.0;
    s.lens.max_coc_px = 96.0;
    s.surface.subpixel_strength = 0.0;
    s.surface.glass_reflectivity = 0.0;
    s.surface.light_pool_intensity = 0.0;
    s.film.bloom_intensity = 0.0;
    s.film.exposure_ev = 0.0;
    s.film.vignette = 0.25;
    s.film.grain_amount = 0.0;
    s.film.chromatic_aberration = 0.15;
    s.film.axial_ca = 0.06;
    s.states = &states;
    s.keyframes = &kfs;

    // 1. Centered object with overscan_px > 0 matches overscan_px == 0 inside the output frame (zero framing shift).
    {
        const w: u32 = 960;
        const h: u32 = 540;
        var pipeline = try pipe_mod.Pipeline.init(caps, w, h);
        defer pipeline.deinit();

        const fb0 = try allocator.alloc(u8, w * h * 4);
        defer allocator.free(fb0);
        const fb_os = try allocator.alloc(u8, w * h * 4);
        defer allocator.free(fb_os);

        const eval = timeline_mod.evaluate(&s, 0.0, 0, 16.0 / 9.0);
        const q = pipe_mod.RenderQuality{ .dof_taps = 64, .enable_held_skip = false };

        // Hash must change when overscan changes.
        s.lens.overscan_px = null;
        const hash_0 = pipeline.computeFrameOpticalHashes(&s, &eval, &state_textures, .film, q, false);
        const out0 = pipeline.renderFrame(&s, &eval, &state_textures, .film, q, false);
        pipeline.readbackRgba8(out0.fbo, fb0);
        try std.testing.expectEqual(@as(u32, 0), pipeline.overscan_px);

        s.lens.overscan_px = .{ .px = 64.0 };
        const hash_os = pipeline.computeFrameOpticalHashes(&s, &eval, &state_textures, .film, q, false);
        try std.testing.expect(!std.mem.eql(u8, &hash_0.pass13, &hash_os.pass13));
        const out_os = pipeline.renderFrame(&s, &eval, &state_textures, .film, q, false);
        pipeline.readbackRgba8(out_os.fbo, fb_os);
        try std.testing.expectEqual(@as(u32, 32), pipeline.overscan_px);
        try std.testing.expectEqual(@as(gl.GLenum, gl.GL_NO_ERROR), gl.glGetError());

        // Compare every pixel inside the frame (the centered plane sits well away from the edges).
        var max_diff: u8 = 0;
        var mean_abs_sum: u64 = 0;
        for (fb0, fb_os) |a, b| {
            const d: u8 = if (a >= b) a - b else b - a;
            if (d > max_diff) max_diff = d;
            mean_abs_sum += d;
        }
        const mean_abs = @as(f64, @floatFromInt(mean_abs_sum)) / @as(f64, @floatFromInt(fb0.len));
        try std.testing.expect(max_diff <= 2);
        try std.testing.expect(mean_abs < 0.05);

        // Also verify sharp centered framing (max_coc_px = 0, vignette = 0, CA = 0) has zero framing shift:
        // sub-millipixel centroid match, near-zero mean diff, and tight linear-light max diff
        // (Apple's Software Renderer subpixel vertex snap can shift a single black-to-white AA edge pixel
        // by ~0.002 linear, which sRGB's 12.92x toe amplifies to ~8 LSB).
        s.lens.max_coc_px = 0.0;
        s.film.vignette = 0.0;
        s.film.chromatic_aberration = 0.0;
        const eval_sharp = timeline_mod.evaluate(&s, 0.0, 0, 16.0 / 9.0);
        s.lens.overscan_px = null;
        const sh0 = pipeline.renderFrame(&s, &eval_sharp, &state_textures, .film, q, false);
        pipeline.readbackRgba8(sh0.fbo, fb0);
        s.lens.overscan_px = .{ .px = 64.0 };
        const sh_os = pipeline.renderFrame(&s, &eval_sharp, &state_textures, .film, q, false);
        pipeline.readbackRgba8(sh_os.fbo, fb_os);

        var sharp_abs_sum: u64 = 0;
        var sharp_max_lin: f32 = 0.0;
        var w0: f64 = 0.0;
        var cx0: f64 = 0.0;
        var cy0: f64 = 0.0;
        var w1: f64 = 0.0;
        var cx1: f64 = 0.0;
        var cy1: f64 = 0.0;
        for (0..h) |py| {
            for (0..w) |px| {
                const idx = (py * w + px) * 4;
                for (0..4) |c| {
                    const a = fb0[idx + c];
                    const b = fb_os[idx + c];
                    sharp_abs_sum += if (a >= b) a - b else b - a;
                }
                const r0 = @as(f32, @floatFromInt(fb0[idx])) / 255.0;
                const r1 = @as(f32, @floatFromInt(fb_os[idx])) / 255.0;
                const l0 = if (r0 <= 0.04045) r0 / 12.92 else std.math.pow(f32, (r0 + 0.055) / 1.055, 2.4);
                const l1 = if (r1 <= 0.04045) r1 / 12.92 else std.math.pow(f32, (r1 + 0.055) / 1.055, 2.4);
                const dl = @abs(l0 - l1);
                if (dl > sharp_max_lin) sharp_max_lin = dl;
                w0 += l0;
                cx0 += l0 * @as(f64, @floatFromInt(px));
                cy0 += l0 * @as(f64, @floatFromInt(py));
                w1 += l1;
                cx1 += l1 * @as(f64, @floatFromInt(px));
                cy1 += l1 * @as(f64, @floatFromInt(py));
            }
        }
        const sharp_mean_abs = @as(f64, @floatFromInt(sharp_abs_sum)) / @as(f64, @floatFromInt(fb0.len));
        try std.testing.expect(sharp_mean_abs < 0.01);
        try std.testing.expect(sharp_max_lin < 0.02);
        try std.testing.expect(w0 > 1000.0 and w1 > 1000.0);
        try std.testing.expect(@abs(cx0 / w0 - cx1 / w1) < 0.01);
        try std.testing.expect(@abs(cy0 / w0 - cy1 / w1) < 0.01);
    }

    // 2. Repro #29: off-frame near-field plane just past the left frame edge at f/1.4 produces a
    //    smooth falling-off bokeh halo into the frame instead of vanishing (both opaque and transparent).
    {
        const w: u32 = 1280;
        const h: u32 = 720;
        var pipeline = try pipe_mod.Pipeline.init(caps, w, h);
        defer pipeline.deinit();

        // At z = 0.25m, 85mm lens (16:9), visible half-width = 0.25 * (24/170) * (16/9) = 0.062745m.
        // Plane right edge is +0.05m -> place camera at x = +0.1136m so the plane sits ~10px outside the left edge.
        kfs[0].camera = .{ .position = .{ 0.1136, 0.0, 0.25 }, .target = .{ 0.1136, 0.0, 0.0 } };
        s.lens.max_coc_px = 96.0;
        s.lens.aperture_fstop = 1.4;
        s.lens.focus_distance_m = 3.0;
        s.film.vignette = 0.0;
        s.film.chromatic_aberration = 0.0;
        s.film.axial_ca = 0.0;
        s.film.bloom_intensity = 0.0;

        const eval = timeline_mod.evaluate(&s, 0.0, 0, 16.0 / 9.0);
        const q = pipe_mod.RenderQuality{ .dof_taps = 128, .enable_held_skip = false };

        const fb_no = try allocator.alloc(u8, w * h * 4);
        defer allocator.free(fb_no);
        const fb_os = try allocator.alloc(u8, w * h * 4);
        defer allocator.free(fb_os);

        const Helper = struct {
            fn stripMean(buf: []const u8, width: u32, height: u32, x: u32, ch: usize) f32 {
                const cy = height / 2;
                var sum: f32 = 0.0;
                var dy: i32 = -3;
                while (dy <= 3) : (dy += 1) {
                    const y: u32 = @intCast(@as(i32, @intCast(cy)) + dy);
                    sum += @as(f32, @floatFromInt(buf[(y * width + x) * 4 + ch])) / 255.0;
                }
                return sum / 7.0;
            }
            fn srgbToLin(c: f32) f32 {
                return if (c <= 0.04045) c / 12.92 else std.math.pow(f32, (c + 0.055) / 1.055, 2.4);
            }

            fn stripLinear(buf: []const u8, width: u32, height: u32, x: u32, ch: usize) f32 {
                const v = stripMean(buf, width, height, x, ch);
                return if (ch == 3) v else srgbToLin(v);
            }
        };

        for ([_]bool{ false, true }) |transparent| {
            // Without overscan: off-frame plane is invisible and halo vanishes completely.
            s.lens.overscan_px = null;
            const o_no = pipeline.renderFrame(&s, &eval, &state_textures, .film, q, transparent);
            pipeline.readbackRgba8(o_no.fbo, fb_no);
            const ch: usize = if (transparent) 3 else 0;
            try std.testing.expect(Helper.stripLinear(fb_no, w, h, 2, ch) < 0.01);

            // With overscan "auto": smooth falling-off near-field bokeh halo enters from the left edge.
            s.lens.overscan_px = .auto;
            const o_os = pipeline.renderFrame(&s, &eval, &state_textures, .film, q, transparent);
            pipeline.readbackRgba8(o_os.fbo, fb_os);
            try std.testing.expectEqual(@as(u32, 64), pipeline.overscan_px);
            try std.testing.expectEqual(@as(gl.GLenum, gl.GL_NO_ERROR), gl.glGetError());

            const edge_val = Helper.stripLinear(fb_os, w, h, 2, ch);
            const mid_val = Helper.stripLinear(fb_os, w, h, 24, ch);
            const far_val = Helper.stripLinear(fb_os, w, h, 96, ch);
            try std.testing.expect(edge_val > 0.25);
            try std.testing.expect(mid_val > 0.05 and mid_val < edge_val);
            try std.testing.expect(far_val < 0.01);

            // Verify smooth monotonic linear falloff across x = 2..80 (no cliffs or pops).
            var prev = edge_val;
            var x: u32 = 4;
            while (x <= 80) : (x += 2) {
                const v = Helper.stripLinear(fb_os, w, h, x, ch);
                try std.testing.expect(v <= prev + 0.015);
                try std.testing.expect(@abs(v - prev) < 0.04);
                prev = v;
            }
        }

        // Also verify off-frame bloom halation spills across the edge when DoF is disabled (max_coc_px = 0).
        s.lens.max_coc_px = 0.0;
        s.film.bloom_intensity = 0.8;
        s.film.bloom_threshold = 0.2;
        s.film.bloom_radius = 1.5;
        const eval_bloom = timeline_mod.evaluate(&s, 0.0, 0, 16.0 / 9.0);

        s.lens.overscan_px = null;
        const b_no = pipeline.renderFrame(&s, &eval_bloom, &state_textures, .film, q, false);
        pipeline.readbackRgba8(b_no.fbo, fb_no);
        try std.testing.expect(Helper.stripMean(fb_no, w, h, 2, 0) < 0.01);

        s.lens.overscan_px = .{ .px = 64.0 };
        const b_os = pipeline.renderFrame(&s, &eval_bloom, &state_textures, .film, q, false);
        pipeline.readbackRgba8(b_os.fbo, fb_os);
        try std.testing.expect(Helper.stripMean(fb_os, w, h, 2, 0) > 0.04);
        try std.testing.expect(Helper.stripMean(fb_os, w, h, 2, 0) > Helper.stripMean(fb_os, w, h, 32, 0));
        try std.testing.expectEqual(@as(gl.GLenum, gl.GL_NO_ERROR), gl.glGetError());
    }

    // 3. Determinism + odd-size resize + passes & stage modes + GL_NO_ERROR.
    {
        var pipeline = try pipe_mod.Pipeline.init(caps, 333, 191);
        defer pipeline.deinit();

        var s_odd = stage_mod.makePreset("overscan-odd", .focus_rack);
        s_odd.lens.max_coc_px = 48.0;
        s_odd.lens.overscan_px = .auto;
        s_odd.film.axial_ca = 0.08;
        const eval1 = timeline_mod.evaluate(&s_odd, 0.5, 12, 333.0 / 191.0);
        const q = pipe_mod.RenderQuality{ .dof_taps = 64, .enable_held_skip = false };

        const a = try allocator.alloc(u8, 333 * 191 * 4);
        defer allocator.free(a);
        const b = try allocator.alloc(u8, 333 * 191 * 4);
        defer allocator.free(b);

        const o1 = pipeline.renderFrame(&s_odd, &eval1, &state_textures, .film, q, false);
        pipeline.readbackRgba8(o1.fbo, a);
        const o2 = pipeline.renderFrame(&s_odd, &eval1, &state_textures, .film, q, false);
        pipeline.readbackRgba8(o2.fbo, b);
        try std.testing.expectEqualSlices(u8, a, b);
        try std.testing.expect(pipeline.overscan_px > 0);

        _ = pipeline.renderFrame(&s_odd, &eval1, &state_textures, .passes, q, false);
        _ = pipeline.renderFrame(&s_odd, &eval1, &state_textures, .stage, q, false);
        try std.testing.expectEqual(@as(gl.GLenum, gl.GL_NO_ERROR), gl.glGetError());

        // Resize to another odd size and toggle overscan off/on.
        try pipeline.resize(517, 293);
        const eval2 = timeline_mod.evaluate(&s_odd, 0.5, 12, 517.0 / 293.0);
        const c = try allocator.alloc(u8, 517 * 293 * 4);
        defer allocator.free(c);
        const d = try allocator.alloc(u8, 517 * 293 * 4);
        defer allocator.free(d);

        const o3 = pipeline.renderFrame(&s_odd, &eval2, &state_textures, .film, q, true);
        pipeline.readbackRgba8(o3.fbo, c);
        const o4 = pipeline.renderFrame(&s_odd, &eval2, &state_textures, .film, q, true);
        pipeline.readbackRgba8(o4.fbo, d);
        try std.testing.expectEqualSlices(u8, c, d);

        // Overscan + shutter motion blur accumulation must stay deterministic with GL_NO_ERROR.
        s_odd.film.shutter_angle_deg = 180.0;
        s_odd.film.shutter_samples = 4;
        const s1 = pipeline.renderFrame(&s_odd, &eval2, &state_textures, .film, q, false);
        pipeline.readbackRgba8(s1.fbo, c);
        const s2 = pipeline.renderFrame(&s_odd, &eval2, &state_textures, .film, q, false);
        pipeline.readbackRgba8(s2.fbo, d);
        try std.testing.expectEqualSlices(u8, c, d);
        try std.testing.expectEqual(@as(gl.GLenum, gl.GL_NO_ERROR), gl.glGetError());

        s_odd.lens.overscan_px = null;
        _ = pipeline.renderFrame(&s_odd, &eval2, &state_textures, .film, q, false);
        try std.testing.expectEqual(@as(u32, 0), pipeline.overscan_px);
        try std.testing.expectEqual(@as(gl.GLenum, gl.GL_NO_ERROR), gl.glGetError());
    }
}

test "v0.5.1: object same-time cuts align on exact cut frame, shutter clamps across object cuts, and capture foley/starter polish" {
    const allocator = std.testing.allocator;

    // 1. Same-time object keyframe pair switches right-continuously on the exact cut timestamp
    //    (matching camera cuts), never one frame late, and shutter subframes clamp to object cuts.
    const obj_states = [_]stage_mod.UiState{
        .{ .id = "card0", .t_sec = 0.0, .source = "frames/card.png" },
    };
    const obj_kfs = [_]stage_mod.ObjectKeyframe{
        .{ .id = "a_in", .t_sec = 0.0, .easing = "linear", .pose = .{ .position = .{ -0.5, 0.0, 0.2 } } },
        .{ .id = "a_out", .t_sec = 1.0, .easing = "linear", .pose = .{ .position = .{ -0.2, 0.0, 0.2 } } },
        .{ .id = "b_in", .t_sec = 1.0, .easing = "hold", .pose = .{ .position = .{ 0.8, 0.4, 0.6 }, .rotation_deg = .{ 0.0, 25.0, 0.0 } } },
        .{ .id = "b_out", .t_sec = 2.0, .easing = "linear", .pose = .{ .position = .{ 1.0, 0.4, 0.6 }, .rotation_deg = .{ 0.0, 30.0, 0.0 } } },
    };
    const objs = [_]stage_mod.StageObject{.{
        .id = "card",
        .states = &obj_states,
        .keyframes = &obj_kfs,
    }};

    const pre_cut = timeline_mod.evaluateObject(&objs[0], 1.0 - 1.0 / 60.0);
    try std.testing.expect(pre_cut.pose.position[0] < 0.0);

    const at_cut = timeline_mod.evaluateObject(&objs[0], 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), at_cut.pose.position[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 25.0), at_cut.pose.rotation_deg[1], 1e-5);

    var s_obj = stage_mod.makePreset("obj-cut-shutter", .macro_reveal);
    s_obj.schema_version = stage_mod.SCHEMA_VERSION_V3;
    s_obj.objects = &objs;
    // Camera has no cuts, only the object cuts at t=1.0: shutter subframes at t=1.0 must stay >= 1.0.
    for (0..8) |si| {
        const st_at = timeline_mod.shutterSubframeTimeInShot(&s_obj, 1.0, 60, 180.0, @intCast(si), 8);
        try std.testing.expect(st_at >= 1.0);
        const st_before = timeline_mod.shutterSubframeTimeInShot(&s_obj, 1.0 - 1.0 / 60.0, 60, 180.0, @intCast(si), 8);
        try std.testing.expect(st_before < 1.0);
    }

    // 2. Capture replacing starter-only states strips starter `palette_tick` and scaffolds
    //    `master.normalize = false` on foley-only stages (preserving `normalize = true` when a bed exists).
    var starter_scored = stage_mod.makeScoredPreset("foley-only-capture", .macro_reveal);
    // Strip the scored bed stems to test a plain foley-only stage with starter `palette_tick`.
    starter_scored.audio = null;
    var proj_foley = try TestProject.init(&starter_scored);
    defer proj_foley.deinit();

    const cap_states = [_]capture_mod.CapturedState{.{
        .id = "ui",
        .label = "UI Clip",
        .rel_path = "frames/01-ui.mov",
        .t_sec = 0.0,
        .duration_sec = 3.0,
        .is_clip = true,
    }};
    const cap_cues = [_]capture_mod.CapturedCue{
        .{ .id = "ix.ui.click.001", .label = "Click", .t_sec = 0.5, .action_kind = "click", .clip_id = "ui" },
    };
    try capture_mod.syncCapturedStatesAndCuesIntoStageGuarded(
        allocator,
        proj_foley.dir_path,
        1280,
        720,
        &cap_states,
        &cap_cues,
        60,
        true,
        .{ .keep = true },
    );

    var loaded_foley = try stage_mod.loadFromFile(allocator, proj_foley.stage_path);
    defer loaded_foley.deinit();
    try std.testing.expectEqual(false, loaded_foley.stage().audio.?.master.?.normalize);
    for (loaded_foley.stage().cues) |c| {
        try std.testing.expect(!std.mem.eql(u8, c.id, "palette_tick"));
    }

    // With an existing bed stem, `--foley` keeps `master.normalize = true`.
    var with_bed = stage_mod.makeScoredPreset("foley-with-bed", .macro_reveal);
    with_bed.audio.?.master = null;
    var proj_bed = try TestProject.init(&with_bed);
    defer proj_bed.deinit();

    try capture_mod.syncCapturedStatesAndCuesIntoStageGuarded(
        allocator,
        proj_bed.dir_path,
        1280,
        720,
        &cap_states,
        &cap_cues,
        60,
        true,
        .{ .keep = true },
    );
    var loaded_bed = try stage_mod.loadFromFile(allocator, proj_bed.stage_path);
    defer loaded_bed.deinit();
    try std.testing.expectEqual(true, loaded_bed.stage().audio.?.master.?.normalize);
}

// ---------------------------------------------------------------------------
// v0.6 foundation: schema v0.4, looks, object focus, crops, plates, shared media
// ---------------------------------------------------------------------------

const V4_STAGE_JSON =
    \\{
    \\  "schema_version": "0.4",
    \\  "meta": { "name": "v4", "fps": 30, "duration_sec": 2.0, "resolution": [1920, 1080] },
    \\  "lens": { "focus_object": "page", "focus_point_uv": [0.4, 0.6], "overscan_px": "auto" },
    \\  "objects": [
    \\    { "id": "page", "states": [
    \\      { "id": "a", "t_sec": 0, "source": "frames/page.mov", "in_sec": 1.5, "rate": 0.5 }
    \\    ] },
    \\    { "id": "card", "uv_rect": [0.1, 0.2, 0.4, 0.5], "opacity": 0.9,
    \\      "pose": { "position": [0, 0, 0.1], "opacity": 0.8 },
    \\      "keyframes": [
    \\        { "id": "k0", "t_sec": 0, "pose": { "uv_rect": [0, 0, 0.5, 0.5], "opacity": 0 } }
    \\      ],
    \\      "states": [ { "id": "a", "t_sec": 0, "source": "frames/page.mov" } ] },
    \\    { "id": "title", "space": "screen", "states": [ { "id": "t", "t_sec": 0, "source": "frames/title.png" } ] }
    \\  ],
    \\  "keyframes": [
    \\    { "id": "k0", "t_sec": 0, "camera": { "position": [0, 0, 2], "target": [0, 0, 0] }, "look": "warm" },
    \\    { "id": "k1", "t_sec": 2, "camera": { "position": [0, 0, 1], "target": [0, 0, 0] },
    \\      "overrides": { "focus_object": "card" } }
    \\  ],
    \\  "looks": [
    \\    { "id": "warm", "exposure_ev": 0.5, "axial_ca": 0.25, "light_pool_pos": [0, 1, 1] },
    \\    { "id": "unused", "axial_ca": 0.3 }
    \\  ],
    \\  "capture": { "url": "http://127.0.0.1:4173/@me", "script": "steps.json", "fps": 30, "color_scheme": "dark",
    \\    "layers": [ { "id": "card", "selector": ".card", "mode": "crop" } ] },
    \\  "anchors": [
    \\    { "id": "cta", "object_id": "page", "selector": "#cta", "uv_bounds": [0.5, 0.5, 0.6, 0.55], "t_sec": 0.5 }
    \\  ]
    \\}
;

test "v0.6: schema v0.4 loads, round-trips, and leaves v0.1-v0.3 stages byte-identical" {
    const allocator = std.testing.allocator;

    var loaded = try stage_mod.loadFromSlice(allocator, V4_STAGE_JSON);
    defer loaded.deinit();
    const s = loaded.stage();
    const json1 = try stage_mod.serializeAlloc(allocator, s);
    defer allocator.free(json1);
    var again = try stage_mod.loadFromSlice(allocator, json1);
    defer again.deinit();
    const json2 = try stage_mod.serializeAlloc(allocator, again.stage());
    defer allocator.free(json2);
    try std.testing.expectEqualStrings(json1, json2);

    const objs = again.stage().objects.?;
    try std.testing.expectEqual(@as(f64, 1.5), objs[0].states[0].effectiveInSec());
    try std.testing.expectEqual(@as(f64, 0.5), objs[0].states[0].effectiveRate());
    try std.testing.expectEqual(@as(f64, 0.0), objs[1].states[0].effectiveInSec());
    try std.testing.expectEqual(@as(f64, 1.0), objs[1].states[0].effectiveRate());
    try std.testing.expectEqual(stage_mod.ObjectSpace.world, objs[1].effectiveSpace());
    try std.testing.expectEqual(stage_mod.ObjectSpace.screen, objs[2].effectiveSpace());
    // A plate defaults to the full viewport width, its own alpha, and no corner radius or bezel.
    try std.testing.expectEqual(@as(f32, 1.0), objs[2].effectivePlaneWidth(s.stage));
    try std.testing.expectEqual(stage_mod.AlphaMode.texture_alpha, objs[2].effectiveAlphaMode(s.surface));
    try std.testing.expectEqual(@as(f32, 0.0), objs[2].effectiveCornerRadiusPx(s.stage, s.surface));

    // "auto" overscan must cover a look's axial_ca, but only looks that keyframes use.
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), s.maxAxialCa(), 1e-6);

    // v0.4 never downgrades, and older stages are not promoted or given new keys on save.
    var prom = s.*;
    prom.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V2);
    try std.testing.expectEqualStrings(stage_mod.SCHEMA_VERSION_V4, prom.schema_version);

    const states = [_]stage_mod.UiState{.{ .id = "a", .t_sec = 0.0, .source = "frames/a.png" }};
    const okfs = [_]stage_mod.ObjectKeyframe{.{ .id = "k", .t_sec = 0.0, .pose = .{ .position = .{ 0.1, 0.0, 0.0 } } }};
    const v3_objs = [_]stage_mod.StageObject{.{ .id = "o", .states = &states, .keyframes = &okfs }};
    var v3 = stage_mod.makePreset("old", .focus_rack);
    v3.schema_version = stage_mod.SCHEMA_VERSION_V3;
    v3.objects = &v3_objs;
    for ([_]stage_mod.Stage{
        stage_mod.makePreset("old", .macro_reveal),
        stage_mod.makeScoredPreset("old", .hero_tilt),
        v3,
    }) |old| {
        const before = try stage_mod.serializeAlloc(allocator, &old);
        defer allocator.free(before);
        for ([_][]const u8{
            "in_sec", "\"rate\"", "focus_object", "uv_rect", "opacity", "\"space\"",
            "\"look", "capture",  "anchors",
        }) |key| {
            try std.testing.expect(std.mem.find(u8, before, key) == null);
        }
        var reloaded = try stage_mod.loadFromSlice(allocator, before);
        defer reloaded.deinit();
        try std.testing.expectEqualStrings(old.schema_version, reloaded.stage().schema_version);
        const after = try stage_mod.serializeAlloc(allocator, reloaded.stage());
        defer allocator.free(after);
        try std.testing.expectEqualStrings(before, after);
    }
}

test "v0.6: schema v0.4 rejects malformed fields and dangling references" {
    const allocator = std.testing.allocator;
    const Case = struct { find: []const u8, put: []const u8, err: anyerror };
    for ([_]Case{
        .{ .find = "\"0.4\"", .put = "\"0.6\"", .err = error.UnsupportedSchemaVersion },
        .{ .find = "\"in_sec\": 1.5", .put = "\"in_sec\": -0.1", .err = error.InvalidStateInSec },
        .{ .find = "\"rate\": 0.5", .put = "\"rate\": 0", .err = error.InvalidStateRate },
        .{ .find = "\"rate\": 0.5", .put = "\"rate\": 16.5", .err = error.InvalidStateRate },
        .{ .find = "\"look\": \"warm\"", .put = "\"look\": \"cold\"", .err = error.UnknownLookId },
        .{ .find = "\"id\": \"unused\"", .put = "\"id\": \"warm\"", .err = error.DuplicateLookId },
        .{ .find = "\"id\": \"unused\"", .put = "\"id\": \"\"", .err = error.EmptyLookId },
        .{ .find = "\"focus_object\": \"page\"", .put = "\"focus_object\": \"nope\"", .err = error.UnknownFocusObject },
        .{ .find = "\"focus_object\": \"card\"", .put = "\"focus_object\": \"nope\"", .err = error.UnknownFocusObject },
        .{ .find = "\"focus_object\": \"card\"", .put = "\"focus_object\": \"title\"", .err = error.FocusObjectIsScreenSpace },
        .{ .find = "[0.1, 0.2, 0.4, 0.5]", .put = "[0.4, 0.2, 0.4, 0.5]", .err = error.InvalidUvRect },
        .{ .find = "[0.1, 0.2, 0.4, 0.5]", .put = "[0.1, 0.2, 0.4, 1.5]", .err = error.InvalidUvRect },
        .{ .find = "\"opacity\": 0.9", .put = "\"opacity\": 1.1", .err = error.InvalidOpacity },
        .{ .find = "\"opacity\": 0 }", .put = "\"opacity\": -1 }", .err = error.InvalidOpacity },
        .{ .find = "\"space\": \"screen\"", .put = "\"space\": \"hud\"", .err = error.InvalidObjectSpace },
        .{ .find = "http://127.0.0.1", .put = "http://user:secret@127.0.0.1", .err = error.CaptureUrlHasCredentials },
        .{ .find = "\"mode\": \"crop\"", .put = "\"mode\": \"mask\"", .err = error.InvalidCaptureLayerMode },
        .{ .find = "\"script\":", .put = "\"cookies\":", .err = error.UnknownField },
        .{ .find = "\"object_id\": \"page\"", .put = "\"object_id\": \"nope\"", .err = error.UnknownAnchorObject },
        .{ .find = "[0.5, 0.5, 0.6, 0.55]", .put = "[0.5, 0.5, 0.6, 0.45]", .err = error.InvalidUvRect },
    }) |case| {
        const at = std.mem.find(u8, V4_STAGE_JSON, case.find) orelse return error.CaseTextNotFound;
        const json = try std.mem.concat(allocator, u8, &.{ V4_STAGE_JSON[0..at], case.put, V4_STAGE_JSON[at + case.find.len ..] });
        defer allocator.free(json);
        if (stage_mod.loadFromSlice(allocator, json)) |ok| {
            var l = ok;
            l.deinit();
            std.debug.print("accepted: {s}\n", .{case.put});
            return error.ExpectedRejection;
        } else |err| {
            std.testing.expectEqual(case.err, err) catch |e| {
                std.debug.print("case: {s}\n", .{case.put});
                return e;
            };
        }
    }

    // JSON cannot spell NaN, but edits in memory can.
    const looks = [_]stage_mod.NamedLook{.{ .id = "bad", .cyclorama_inner = .{ 0.0, std.math.nan(f32), 0.0 } }};
    var s = stage_mod.makePreset("nan", .macro_reveal);
    s.looks = &looks;
    try std.testing.expectError(error.NonFiniteParameter, s.validate());
}

test "v0.6: named looks layer between the base stage and keyframe overrides" {
    const looks = [_]stage_mod.NamedLook{
        .{ .id = "warm", .exposure_ev = 1.0, .bloom_intensity = 0.8, .cyclorama_inner = .{ 0.4, 0.2, 0.1 } },
    };
    const cam = stage_mod.CameraPose{ .position = .{ 0.0, 0.0, 2.0 }, .target = .{ 0.0, 0.0, 0.0 } };
    const kfs = [_]stage_mod.Keyframe{
        .{ .id = "plain", .t_sec = 0.0, .camera = cam },
        .{ .id = "warm", .t_sec = 1.0, .easing = "linear", .camera = cam, .look = "warm", .overrides = .{ .exposure_ev = 3.0 } },
    };
    var s = stage_mod.makePreset("looks", .macro_reveal);
    s.looks = &looks;
    s.keyframes = &kfs;
    s.film.exposure_ev = 0.0;
    s.film.bloom_intensity = 0.2;
    s.film.vignette = 0.0;
    try s.validate();

    const mid = timeline_mod.evaluate(&s, 0.5, 30, 16.0 / 9.0);
    const end = timeline_mod.evaluate(&s, 1.0, 60, 16.0 / 9.0);
    // Override beats look; look beats base; fields the look leaves unset stay at the base value.
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), end.exposure_ev, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), end.bloom_intensity, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), end.cyclorama_inner[0], 1e-6);
    try std.testing.expectEqual(s.lens.aperture_fstop, end.aperture_fstop);
    // Both ends are layered before interpolation.
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), mid.exposure_ev, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), mid.bloom_intensity, 1e-5);
}

test "v0.6: focus_object racks onto a moving, cropped secondary object" {
    const st_a = [_]stage_mod.UiState{.{ .id = "a", .t_sec = 0.0, .source = "frames/a.png" }};
    const st_b = [_]stage_mod.UiState{.{ .id = "b", .t_sec = 0.0, .source = "frames/b.png" }};
    const card_kfs = [_]stage_mod.ObjectKeyframe{
        .{ .id = "0", .t_sec = 0.0, .pose = .{ .position = .{ 0.3, 0.0, 0.2 } } },
        .{ .id = "1", .t_sec = 2.0, .easing = "linear", .pose = .{ .position = .{ 0.5, 0.2, 1.0 } } },
    };
    const card_uv = [4]f32{ 0.0, 0.0, 0.5, 0.25 };
    const objs = [_]stage_mod.StageObject{
        .{ .id = "page", .plane_width_m = 1.6, .states = &st_a },
        .{ .id = "card", .plane_width_m = 0.8, .uv_rect = card_uv, .states = &st_b, .keyframes = &card_kfs },
    };
    // Tilted camera, so the focus point's height on the panel (and so its aspect) changes depth.
    const cam = stage_mod.CameraPose{ .position = .{ 0.0, 1.0, 3.0 }, .target = .{ 0.0, 0.0, 0.0 } };
    const kfs = [_]stage_mod.Keyframe{
        .{ .id = "page", .t_sec = 0.0, .camera = cam, .overrides = .{ .focus_point_uv = .{ 0.5, 0.5 } } },
        .{ .id = "card", .t_sec = 1.0, .easing = "linear", .camera = cam, .overrides = .{ .focus_object = "card", .focus_point_uv = .{ 0.5, 0.1 } } },
        .{ .id = "carried", .t_sec = 2.0, .easing = "linear", .camera = cam },
    };
    var s = stage_mod.makePreset("focus", .macro_reveal);
    s.schema_version = stage_mod.SCHEMA_VERSION_V4;
    s.states = &.{};
    s.cues = &.{};
    s.meta.duration_sec = 2.0;
    s.objects = &objs;
    s.keyframes = &kfs;
    try s.validate();

    const Expected = struct {
        // Independent of the implementation: project the 3D point onto the view axis.
        fn depth(p: [3]f64) f32 {
            const inv_len = 1.0 / @sqrt(@as(f64, 10.0));
            return @floatCast((p[1] - 1.0) * -inv_len + (p[2] - 3.0) * -3.0 * inv_len);
        }
    };
    // card source is 2:1, so its crop is 2 * (0.5 / 0.25) = 4:1 and the 0.8 m panel is 0.2 m tall.
    const aspects = [_]f32{ 16.0 / 9.0, 2.0 };
    const card_point = struct {
        fn at(t: f64) [3]f64 {
            const u = t / 2.0;
            return .{ 0.3 + 0.2 * u, 0.2 * u + (0.5 - 0.1) * 0.2, 0.2 + 0.8 * u };
        }
    };
    const eval0 = timeline_mod.evaluateWithAspects(&s, 0.0, 0, aspects[0], &aspects);
    try std.testing.expectApproxEqAbs(Expected.depth(.{ 0.0, 0.0, 0.0 }), eval0.focus_distance_m, 1e-4);
    // Still tracking the moving card after the rack, with focus carried by a keyframe that sets nothing.
    for ([_]f64{ 1.0, 1.35, 2.0 }) |t| {
        const ev = timeline_mod.evaluateWithAspects(&s, t, 0, aspects[0], &aspects);
        try std.testing.expectApproxEqAbs(Expected.depth(card_point.at(t)), ev.focus_distance_m, 1e-4);
    }
    // Mid-rack sits halfway between both live targets.
    const mid = timeline_mod.evaluateWithAspects(&s, 0.5, 0, aspects[0], &aspects);
    const halfway = 0.5 * (Expected.depth(.{ 0.0, 0.0, 0.0 }) + Expected.depth(card_point.at(0.5)));
    try std.testing.expectApproxEqAbs(halfway, mid.focus_distance_m, 1e-4);

    // Naming the primary object changes nothing, bit for bit.
    var implicit = s;
    implicit.keyframes = kfs[0..1];
    var explicit = implicit;
    explicit.lens.focus_object = "page";
    for ([_]f64{ 0.0, 0.7 }) |t| {
        const a = timeline_mod.evaluate(&implicit, t, 0, 1.6);
        const b = timeline_mod.evaluate(&explicit, t, 0, 1.6);
        try std.testing.expectEqual(@as(u32, @bitCast(a.focus_distance_m)), @as(u32, @bitCast(b.focus_distance_m)));
    }
}

test "v0.6: object uv_rect and opacity interpolate with fallbacks and survive overshoot" {
    const states = [_]stage_mod.UiState{.{ .id = "a", .t_sec = 0.0, .source = "frames/a.png" }};
    const kfs = [_]stage_mod.ObjectKeyframe{
        .{ .id = "0", .t_sec = 0.0, .pose = .{ .opacity = 0.0 } },
        .{ .id = "1", .t_sec = 1.0, .easing = "linear", .pose = .{ .uv_rect = .{ 0.5, 0.5, 1.0, 1.0 } } },
        .{ .id = "2", .t_sec = 2.0, .bezier = .{ 0.3, -2.0, 0.6, 3.0 }, .pose = .{ .uv_rect = .{ 0.0, 0.0, 0.01, 0.01 }, .opacity = 1.0 } },
    };
    var obj = stage_mod.StageObject{ .id = "o", .uv_rect = .{ 0.0, 0.0, 0.5, 0.5 }, .opacity = 0.8, .states = &states };

    const still = timeline_mod.evaluateObject(&obj, 0.0);
    try std.testing.expectEqual([4]f32{ 0.0, 0.0, 0.5, 0.5 }, still.uv_rect);
    try std.testing.expectEqual(@as(f32, 0.8), still.opacity);
    obj.pose = .{ .opacity = 0.4 };
    try std.testing.expectEqual(@as(f32, 0.4), timeline_mod.evaluateObject(&obj, 0.0).opacity);

    obj.keyframes = &kfs;
    try std.testing.expect(!timeline_mod.evaluateObject(&obj, 0.0).isVisible());
    const mid = timeline_mod.evaluateObject(&obj, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), mid.uv_rect[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), mid.uv_rect[2], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), mid.opacity, 1e-6);

    for (0..101) |i| {
        const oe = timeline_mod.evaluateObject(&obj, 1.0 + @as(f64, @floatFromInt(i)) / 100.0);
        const r = oe.uv_rect;
        try std.testing.expect(r[0] >= 0.0 and r[1] >= 0.0 and r[2] <= 1.0 and r[3] <= 1.0);
        try std.testing.expect(r[2] > r[0] and r[3] > r[1]);
        try std.testing.expect(oe.opacity >= 0.0 and oe.opacity <= 1.0);
    }
}

test "v0.6: shutter subframes work for objects without pose keyframes" {
    // Regression: `for (1..0)` underflowed, so release builds looped forever.
    const states = [_]stage_mod.UiState{.{ .id = "a", .t_sec = 0.0, .source = "frames/a.png" }};
    const objs = [_]stage_mod.StageObject{.{ .id = "still", .states = &states }};
    var s = stage_mod.makePreset("shutter", .macro_reveal);
    s.objects = &objs;
    const t = timeline_mod.shutterSubframeTimeInShot(&s, 1.0, 60, 180.0, 0, 8);
    try std.testing.expectEqual(timeline_mod.shutterSubframeTime(1.0, 60, s.meta.duration_sec, 180.0, 0, 8), t);
}

/// Writes a 30 fps clip whose frames are all different.
fn writeTestClip(allocator: std.mem.Allocator, path: []const u8, codec: []const u8) !void {
    const res = std.process.run(allocator, std.testing.io, .{
        .argv = &.{
            "ffmpeg", "-y",    "-v", "error",
            "-f",     "lavfi", "-i", "testsrc2=s=160x90:r=30:d=2",
            "-c:v",   codec,   path,
        },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch |err| return skipIfToolMissing(err);
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    try std.testing.expect(res.term == .exited and res.term.exited == 0);
}

/// World scene settings with no lighting, grain or lens effects, so colors can be asserted.
fn flatTestStage(name: []const u8, kfs: []const stage_mod.Keyframe) stage_mod.Stage {
    var s = stage_mod.makePreset(name, .macro_reveal);
    s.schema_version = stage_mod.SCHEMA_VERSION_V4;
    s.meta.fps = 30;
    s.meta.duration_sec = 1.0;
    s.meta.resolution = .{ 480, 270 };
    s.stage.background_mode = "void";
    s.stage.background_color = .{ 0.0, 0.0, 0.0 };
    s.stage.corner_radius_px = 0.0;
    s.stage.bezel_mm = 0.0;
    s.lens.focal_length_mm = 50.0;
    s.lens.aperture_fstop = 16.0;
    s.lens.focus_distance_m = 2.0;
    s.surface.subpixel_strength = 0.0;
    s.surface.glass_reflectivity = 0.0;
    s.surface.light_pool_intensity = 0.0;
    s.film.bloom_intensity = 0.0;
    s.film.vignette = 0.0;
    s.film.grain_amount = 0.0;
    s.film.chromatic_aberration = 0.0;
    s.film.axial_ca = 0.0;
    s.film.exposure_ev = 0.0;
    s.states = &.{};
    s.cues = &.{};
    s.keyframes = kfs;
    return s;
}

const FLAT_TEST_CAMERA = [_]stage_mod.Keyframe{
    .{ .id = "cam", .t_sec = 0.0, .camera = .{ .position = .{ 0.0, 0.0, 2.0 }, .target = .{ 0.0, 0.0, 0.0 } } },
};

test "v0.6: in_sec and rate pick the exact clip frame, and objects sharing a clip decode it once" {
    const allocator = std.testing.allocator;
    var proj = try TestProject.init(null);
    defer proj.deinit();
    const frames_dir = try proj.path(&.{"frames"});
    defer allocator.free(frames_dir);
    try safe_fs.ensureDirPath(frames_dir);
    const mov = try proj.path(&.{ "frames", "clip.mov" });
    defer allocator.free(mov);
    const mp4 = try proj.path(&.{ "frames", "clip.mp4" });
    defer allocator.free(mp4);
    try writeTestClip(allocator, mov, "png");
    try writeTestClip(allocator, mp4, "mpeg4");

    const offset_state = stage_mod.UiState{ .id = "c", .t_sec = 0.5, .source = "x", .in_sec = 0.25, .rate = 2.0 };
    try std.testing.expectEqual(@as(f64, 0.25), video_source.stateLocalTimeForState(0.1, &offset_state));
    try std.testing.expectEqual(@as(f64, 1.25), video_source.stateLocalTimeForState(1.0, &offset_state));

    var egl = try initEglOrSkip();
    defer egl.deinit();
    const caps = gl_mod.GlCaps.queryLive();
    const info = try video_source.probeVideo(allocator, mov);
    var oracle = try video_source.PngMovIndex.init(allocator, mov, info);
    defer oracle.deinit();
    const px = try allocator.alloc(u8, info.frameBytes());
    defer allocator.free(px);

    for ([_][]const u8{ "frames/clip.mov", "frames/clip.mp4" }) |src| {
        const is_png = std.mem.eql(u8, src, "frames/clip.mov");
        const normal = [_]stage_mod.UiState{.{ .id = "c", .t_sec = 0.0, .source = src }};
        const shifted = [_]stage_mod.UiState{.{ .id = "c", .t_sec = 0.0, .source = src, .in_sec = 0.5, .rate = 2.0 }};
        const objs = [_]stage_mod.StageObject{
            .{ .id = "page", .states = &normal },
            .{ .id = "crop", .uv_rect = .{ 0.0, 0.0, 0.5, 0.5 }, .states = &normal },
            .{ .id = "ahead", .states = &shifted },
            .{ .id = "hidden", .opacity = 0.0, .states = &.{.{ .id = "c", .t_sec = 0.0, .source = src, .in_sec = 1.1 }} },
        };
        var s = flatTestStage("share", &FLAT_TEST_CAMERA);
        s.objects = &objs;
        try s.validate();

        for ([_]bool{ true, false }) |streaming| {
            var media = try video_source.SceneMediaSet.init(allocator, proj.dir_path, &s, caps, streaming);
            defer media.deinit(true);
            const pool = media.pool.?;
            try std.testing.expectEqual(@as(usize, 1), pool.clips.items.len);
            try std.testing.expectEqual(@as(usize, 4), media.object_aspects.len);

            var uploads: u64 = 0;
            for ([_]u64{ 0, 1, 2, 6 }) |f| {
                const ev = timeline_mod.evaluate(&s, timeline_mod.timeSecForFrame(f, 30), f, media.planeAspect());
                try media.updateForEval(&s, &ev);
                const page = &media.objects[0].states;
                const crop = &media.objects[1].states;
                const ahead = &media.objects[2].states;

                // Same file at the same clip time: one texture. Different time: its own texture.
                try std.testing.expectEqual(page.textures[0].id, crop.textures[0].id);
                try std.testing.expect(page.textures[0].id != ahead.textures[0].id);
                // Two distinct frames on screen cost two uploads, not three; the hidden object costs none.
                try std.testing.expectEqual(uploads + 2, pool.upload_count);
                uploads = pool.upload_count;

                // ahead = frame 15 + 2f, in every mode.
                const want = [_]u64{ f, 15 + 2 * f };
                for ([_]*const video_source.StateMediaSet{ page, ahead }, want) |set, frame| {
                    const key = if (is_png) (try oracle.decodePacketInto(@intCast(frame), px, false)).content_key else frame;
                    try std.testing.expectEqual(key, set.uploadedContentKey(0).?);
                }
            }
            try std.testing.expectEqual(@as(usize, 2), pool.clips.items[0].frames.items.len);

            // Updating the same instant again is free.
            const same = timeline_mod.evaluate(&s, timeline_mod.timeSecForFrame(6, 30), 6, media.planeAspect());
            try media.updateForEval(&s, &same);
            try std.testing.expectEqual(uploads, pool.upload_count);

            // Past the clip's end both tracks hold its last frame, so they meet on one texture even
            // though each has its own, and separate again afterwards.
            if (is_png) {
                const page = &media.objects[0].states;
                const ahead = &media.objects[2].states;
                const last = timeline_mod.evaluate(&s, timeline_mod.timeSecForFrame(59, 30), 59, media.planeAspect());
                try media.updateForEval(&s, &last);
                try std.testing.expectEqual(uploads + 1, pool.upload_count);
                try std.testing.expectEqual(page.textures[0].id, ahead.textures[0].id);
                const back = timeline_mod.evaluate(&s, timeline_mod.timeSecForFrame(10, 30), 10, media.planeAspect());
                try media.updateForEval(&s, &back);
                try std.testing.expect(page.textures[0].id != ahead.textures[0].id);
                try std.testing.expectEqual((try oracle.decodePacketInto(10, px, false)).content_key, page.uploadedContentKey(0).?);
                try std.testing.expectEqual((try oracle.decodePacketInto(35, px, false)).content_key, ahead.uploadedContentKey(0).?);
            }
        }
    }

    // Cached frames replace each other correctly when scrubbing back and forth over held content.
    const states = [_]stage_mod.UiState{.{ .id = "c", .t_sec = 0.0, .source = "frames/clip.mov" }};
    var legacy = flatTestStage("scrub", &FLAT_TEST_CAMERA);
    legacy.states = &states;
    var media = try video_source.StateMediaSet.init(allocator, proj.dir_path, legacy.states, caps, 30, false);
    defer media.deinit(true);
    for ([_]u64{ 3, 9, 3, 9, 4, 3 }) |f| {
        const ev = timeline_mod.evaluate(&legacy, timeline_mod.timeSecForFrame(f, 30), f, media.planeAspect());
        try media.updateForEval(legacy.states, &ev);
        const want = try oracle.decodePacketInto(@intCast(f), px, false);
        try std.testing.expectEqual(want.content_key, media.uploadedContentKey(0).?);
    }
}

test "v0.6: uv_rect crops the source, opacity fades it, and opacity 0 leaves no trace" {
    const allocator = std.testing.allocator;
    var egl = try initEglOrSkip();
    defer egl.deinit();
    const caps = gl_mod.GlCaps.queryLive();
    var pipeline = try pipe_mod.Pipeline.init(caps, 320, 180);
    defer pipeline.deinit();

    var proj = try TestProject.init(null);
    defer proj.deinit();
    const frames_dir = try proj.path(&.{"frames"});
    defer allocator.free(frames_dir);
    try safe_fs.ensureDirPath(frames_dir);
    const base_path = try proj.path(&.{ "frames", "base.png" });
    defer allocator.free(base_path);
    try writeSolidTestPng(allocator, base_path, 64, 36, .{ 128, 128, 128, 255 });
    // Red page with a blue block in the lower right quarter.
    const page_path = try proj.path(&.{ "frames", "page.png" });
    defer allocator.free(page_path);
    {
        const px = try allocator.alloc(u8, 128 * 64 * 4);
        defer allocator.free(px);
        for (0..64) |y| {
            for (0..128) |x| {
                const blue = x >= 64 and y >= 32;
                px[(y * 128 + x) * 4 ..][0..4].* = if (blue) .{ 20, 40, 230, 255 } else .{ 230, 30, 20, 255 };
            }
        }
        try png_io.savePng(allocator, page_path, 128, 64, px, false);
    }

    const st_base = [_]stage_mod.UiState{.{ .id = "b", .t_sec = 0.0, .source = "frames/base.png" }};
    const st_page = [_]stage_mod.UiState{.{ .id = "p", .t_sec = 0.0, .source = "frames/page.png" }};
    var objs = [_]stage_mod.StageObject{
        .{ .id = "base", .plane_width_m = 3.0, .states = &st_base },
        .{ .id = "crop", .plane_width_m = 0.4, .pose = .{ .position = .{ 0.0, 0.0, 0.1 } }, .uv_rect = .{ 0.5, 0.5, 1.0, 1.0 }, .states = &st_page },
    };
    var s = flatTestStage("crop", &FLAT_TEST_CAMERA);
    s.objects = &objs;
    try s.validate();
    var media = try video_source.SceneMediaSet.init(allocator, proj.dir_path, &s, caps, false);
    defer media.deinit(true);
    const eval = timeline_mod.evaluate(&s, 0.0, 0, media.planeAspect());
    const quality = pipe_mod.RenderQuality{ .dof_taps = 16 };

    const shot = try allocator.alloc(u8, 320 * 180 * 4);
    defer allocator.free(shot);
    const ref = try allocator.alloc(u8, 320 * 180 * 4);
    defer allocator.free(ref);
    const center = (90 * 320 + 160) * 4;

    pipeline.readbackRgba8(pipeline.renderScene(&s, &eval, &media, .film, quality, false).fbo, shot);
    const h_crop = pipeline.computeSceneOpticalHashes(&s, &eval, &media, .film, quality, false).pass13;
    // The cropped panel is all blue: no red leaks in from across the crop edge.
    var blue_px: usize = 0;
    for (0..320 * 180) |i| {
        const p = shot[i * 4 ..][0..4];
        try std.testing.expect(p[0] <= @as(u16, p[2]) + 6);
        if (p[2] > @as(u16, p[0]) + 120) blue_px += 1;
    }
    // 2:1 source cropped to a 2:1 quarter, so the 0.4 m panel is 0.2 m tall: about 79 x 39 px here.
    try std.testing.expect(blue_px > 2700 and blue_px < 3300);
    const full_blue: i32 = shot[center + 2];

    // Half opacity sits between the panel and what is behind it.
    objs[1].opacity = 0.5;
    pipeline.readbackRgba8(pipeline.renderScene(&s, &eval, &media, .film, quality, false).fbo, shot);
    const half_red: i32 = shot[center];
    const half_blue: i32 = shot[center + 2];
    const h_half = pipeline.computeSceneOpticalHashes(&s, &eval, &media, .film, quality, false).pass13;

    // Zero opacity matches a stage without the object, including depth (Passes view).
    objs[1].opacity = 0.0;
    const h_hidden = pipeline.computeSceneOpticalHashes(&s, &eval, &media, .film, quality, false).pass13;
    for ([_]pipe_mod.RenderMode{ .film, .passes }) |mode| {
        pipeline.readbackRgba8(pipeline.renderScene(&s, &eval, &media, mode, quality, false).fbo, shot);
        var alone = s;
        alone.objects = objs[0..1];
        var alone_media = try video_source.SceneMediaSet.init(allocator, proj.dir_path, &alone, caps, false);
        defer alone_media.deinit(true);
        pipeline.readbackRgba8(pipeline.renderScene(&alone, &eval, &alone_media, mode, quality, false).fbo, ref);
        try std.testing.expectEqualSlices(u8, ref, shot);
        if (mode == .film) {
            try std.testing.expect(half_red < @as(i32, ref[center]) - 10 and half_red > 30);
            try std.testing.expect(half_blue > @as(i32, ref[center + 2]) + 10 and half_blue < full_blue - 10);
        }
    }

    try std.testing.expect(!std.mem.eql(u8, &h_crop, &h_half));
    try std.testing.expect(!std.mem.eql(u8, &h_half, &h_hidden));
    objs[1].opacity = 1.0;
    objs[1].uv_rect = .{ 0.5, 0.5, 1.0, 0.9 };
    const h_recrop = pipeline.computeSceneOpticalHashes(&s, &eval, &media, .film, quality, false).pass13;
    try std.testing.expect(!std.mem.eql(u8, &h_crop, &h_recrop));
    try std.testing.expectEqual(@as(gl_mod.c.GLenum, gl_mod.c.GL_NO_ERROR), gl_mod.c.glGetError());
}

test "v0.6: screen plates composite crisply over the film, skip DoF, and keep output alpha correct" {
    const allocator = std.testing.allocator;
    var egl = try initEglOrSkip();
    defer egl.deinit();
    const caps = gl_mod.GlCaps.queryLive();
    var pipeline = try pipe_mod.Pipeline.init(caps, 320, 180);
    defer pipeline.deinit();

    var proj = try TestProject.init(null);
    defer proj.deinit();
    const frames_dir = try proj.path(&.{"frames"});
    defer allocator.free(frames_dir);
    try safe_fs.ensureDirPath(frames_dir);
    const Plate = struct { name: []const u8, rgba: [4]u8 };
    for ([_]Plate{
        .{ .name = "gray.png", .rgba = .{ 120, 120, 120, 255 } },
        .{ .name = "solid.png", .rgba = .{ 200, 100, 50, 255 } },
        .{ .name = "glass.png", .rgba = .{ 40, 200, 90, 128 } },
    }) |pl| {
        const path = try std.Io.Dir.path.join(allocator, &.{ frames_dir, pl.name });
        defer allocator.free(path);
        try writeSolidTestPng(allocator, path, 80, 40, pl.rgba);
    }

    const st_gray = [_]stage_mod.UiState{.{ .id = "g", .t_sec = 0.0, .source = "frames/gray.png" }};
    const st_solid = [_]stage_mod.UiState{.{ .id = "s", .t_sec = 0.0, .source = "frames/solid.png" }};
    const st_glass = [_]stage_mod.UiState{.{ .id = "l", .t_sec = 0.0, .source = "frames/glass.png" }};
    var objs = [_]stage_mod.StageObject{
        // Listed first but drawn on top, because of its higher z_order.
        .{ .id = "glass", .space = "screen", .plane_width_m = 0.25, .pose = .{ .position = .{ 0.0, 0.0, 2.0 } }, .states = &st_glass },
        .{ .id = "world", .plane_width_m = 0.5, .states = &st_gray },
        // 80x40 output pixels at x 120..200, y 70..110 from the bottom, shifted right by 40 px.
        .{ .id = "solid", .space = "screen", .plane_width_m = 0.25, .pose = .{ .position = .{ 0.25, 0.0, 1.0 } }, .states = &st_solid },
    };
    var s = flatTestStage("plates", &FLAT_TEST_CAMERA);
    // Heavily defocused world: any DoF on the plates would show up as soft edges.
    s.lens.aperture_fstop = 1.0;
    s.lens.focus_distance_m = 0.5;
    s.objects = &objs;
    try s.validate();
    var media = try video_source.SceneMediaSet.init(allocator, proj.dir_path, &s, caps, false);
    defer media.deinit(true);
    const eval = timeline_mod.evaluate(&s, 0.0, 0, media.planeAspect());
    const quality = pipe_mod.RenderQuality{ .dof_taps = 16, .enable_held_skip = true };

    const shot = try allocator.alloc(u8, 320 * 180 * 4);
    defer allocator.free(shot);
    const bare = try allocator.alloc(u8, 320 * 180 * 4);
    defer allocator.free(bare);
    const expectPx = struct {
        fn f(buf: []const u8, x: usize, y: usize, want: [4]u8) !void {
            const got = buf[(y * 320 + x) * 4 ..][0..4];
            for (got, want) |g, w| {
                if (@abs(@as(i32, g) - @as(i32, w)) > 2) {
                    std.debug.print("({d},{d}) got {any} want {any}\n", .{ x, y, got.*, want });
                    return error.TestUnexpectedPixel;
                }
            }
        }
    }.f;
    const solid = [4]u8{ 200, 100, 50, 255 };
    // glass over solid, blended on display values: a = 128/255.
    const glass_on_solid = [4]u8{ 120, 150, 70, 255 };

    for ([_]bool{ false, true }) |transparent| {
        objs[0].opacity = 0.0;
        objs[2].opacity = 0.0;
        pipeline.readbackRgba8(pipeline.renderScene(&s, &eval, &media, .film, quality, transparent).fbo, bare);
        const h_bare = pipeline.computeSceneOpticalHashes(&s, &eval, &media, .film, quality, transparent);
        objs[0].opacity = null;
        objs[2].opacity = null;
        const out = pipeline.renderScene(&s, &eval, &media, .film, quality, transparent);
        // Plates are not part of Passes 1-3, so the held-frame cache stays valid...
        try std.testing.expect(out.passes13_skipped);
        pipeline.readbackRgba8(out.fbo, shot);
        // ...but they do change the finished frame's digest.
        const h_plates = pipeline.computeSceneOpticalHashes(&s, &eval, &media, .film, quality, transparent);
        try std.testing.expectEqualSlices(u8, &h_bare.pass13, &h_plates.pass13);
        try std.testing.expect(!std.mem.eql(u8, &h_bare.pass4, &h_plates.pass4));

        // Exact authored color right up to the last pixel, and untouched film one pixel further out.
        for ([_]usize{ 70, 90, 109 }) |y| {
            try expectPx(shot, 205, y, solid);
            try expectPx(shot, 239, y, solid);
            try expectPx(shot, 165, y, glass_on_solid);
            const beyond = (y * 320 + 240) * 4;
            try std.testing.expectEqualSlices(u8, bare[beyond..][0..4], shot[beyond..][0..4]);
        }
        try std.testing.expectEqualSlices(u8, bare[(69 * 320 + 205) * 4 ..][0..4], shot[(69 * 320 + 205) * 4 ..][0..4]);
        try std.testing.expectEqualSlices(u8, bare[(110 * 320 + 205) * 4 ..][0..4], shot[(110 * 320 + 205) * 4 ..][0..4]);

        // Glass alone over the film (x 120..160).
        const gp = (72 * 320 + 121) * 4;
        const a_s: f32 = 128.0 / 255.0;
        const a_d = @as(f32, @floatFromInt(bare[gp + 3])) / 255.0;
        const a_o = a_s + a_d * (1.0 - a_s);
        var want: [4]u8 = undefined;
        for ([_]f32{ 40.0, 200.0, 90.0 }, 0..) |c, i| {
            want[i] = @intFromFloat(@round((c * a_s + @as(f32, @floatFromInt(bare[gp + i])) * a_d * (1.0 - a_s)) / a_o));
        }
        want[3] = @intFromFloat(@round(a_o * 255.0));
        try expectPx(shot, 121, 72, want);
    }

    // Over empty transparent film the plate keeps its own straight color and alpha.
    objs[0].pose.position = .{ -0.7, 0.7, 2.0 };
    pipeline.readbackRgba8(pipeline.renderScene(&s, &eval, &media, .film, quality, true).fbo, shot);
    try expectPx(shot, 48, 153, .{ 40, 200, 90, 128 });

    // The 3D director view shows neither the plates nor gizmos for them.
    pipeline.readbackRgba8(pipeline.renderScene(&s, &eval, &media, .stage, quality, false).fbo, shot);
    objs[0].pose.position = .{ 0.3, 0.1, 5.0 };
    objs[2].opacity = 0.0;
    pipeline.readbackRgba8(pipeline.renderScene(&s, &eval, &media, .stage, quality, false).fbo, bare);
    try std.testing.expectEqualSlices(u8, bare, shot);
    try std.testing.expectEqual(@as(gl_mod.c.GLenum, gl_mod.c.GL_NO_ERROR), gl_mod.c.glGetError());
}

test "v0.6: segment cache misses when any v0.4 input changes" {
    const allocator = std.testing.allocator;
    {
        var probe = try initEglOrSkip();
        probe.deinit();
    }
    var proj = try TestProject.init(null);
    defer proj.deinit();
    const frames_dir = try proj.path(&.{"frames"});
    defer allocator.free(frames_dir);
    try safe_fs.ensureDirPath(frames_dir);
    const clip = try proj.path(&.{ "frames", "clip.mov" });
    defer allocator.free(clip);
    try writeTestClip(allocator, clip, "png");
    const out_mp4 = try proj.path(&.{ "out", "film.mp4" });
    defer allocator.free(out_mp4);

    var st_clip = [_]stage_mod.UiState{.{ .id = "c", .t_sec = 0.0, .source = "frames/clip.mov" }};
    const st_plate = [_]stage_mod.UiState{.{ .id = "c", .t_sec = 0.0, .source = "frames/clip.mov", .in_sec = 1.0 }};
    var objs = [_]stage_mod.StageObject{
        .{ .id = "page", .states = &st_clip },
        .{ .id = "card", .plane_width_m = 0.4, .pose = .{ .position = .{ 0.0, 0.0, 0.5 } }, .states = &st_plate },
        .{ .id = "plate", .space = "screen", .plane_width_m = 0.2, .states = &st_plate },
    };
    var looks = [_]stage_mod.NamedLook{.{ .id = "l", .exposure_ev = 0.1 }};
    var kfs = FLAT_TEST_CAMERA;
    kfs[0].look = "l";
    var s = flatTestStage("seg", &kfs);
    s.meta.duration_sec = 0.2;
    s.lens.aperture_fstop = 1.4;
    s.objects = &objs;
    s.looks = &looks;

    const H = struct {
        fn cached(st: *const stage_mod.Stage, dir: []const u8, out: []const u8) !u64 {
            const path = try std.Io.Dir.path.join(allocator_, &.{ dir, "stage.json" });
            defer allocator_.free(path);
            try stage_mod.saveAtomic(allocator_, path, st);
            const r = try render_4k.run(allocator_, .{
                .project_dir = dir,
                .out_path = out,
                .width = 320,
                .height = 180,
                .dof_taps = 16,
                .codec = .h264,
                .use_cache = true,
            });
            return r.segments_cached;
        }
        const allocator_ = std.testing.allocator;
    };
    try std.testing.expectEqual(@as(u64, 0), H.cached(&s, proj.dir_path, out_mp4) catch |err| return skipIfToolMissing(err));
    try std.testing.expectEqual(@as(u64, 1), try H.cached(&s, proj.dir_path, out_mp4));

    for (0..8) |change| {
        switch (change) {
            0 => st_clip[0].in_sec = 0.5,
            1 => st_clip[0].rate = 0.5,
            2 => looks[0].exposure_ev = 0.6,
            3 => s.lens.focus_object = "card",
            4 => objs[1].uv_rect = .{ 0.0, 0.0, 0.5, 0.5 },
            5 => objs[1].opacity = 0.5,
            6 => objs[2].pose.position = .{ 0.5, 0.5, 0.0 },
            else => objs[1].space = "screen",
        }
        if (change == 7) s.lens.focus_object = null;
        try std.testing.expectEqual(@as(u64, 0), try H.cached(&s, proj.dir_path, out_mp4));
    }
}

// === Wave 2C: Cut Sheet, v0.4 verify-cues & MCP parity tests ===

test "Wave 2C: film cut sheet pairs hard cuts, brackets fades and deduplicates markers over MCP" {
    const a = std.testing.allocator;
    var egl = try initEglOrSkip();
    egl.deinit();
    const pose = FLAT_TEST_CAMERA[0].camera;
    const s = stage_mod.Stage{
        .schema_version = "0.4",
        .meta = .{ .fps = 24, .duration_sec = 2 },
        .lens = .{ .focus_object = "page" },
        .objects = &.{
            .{ .id = "page", .states = &.{.{ .id = "p", .source = "a.png", .t_sec = 0 }} },
            .{ .id = "plate", .space = "screen", .states = &.{
                .{ .id = "a", .source = "a.png", .t_sec = 0 },
                .{ .id = "b", .source = "b.png", .t_sec = 1.25, .transition = .{ .type = "crossfade", .duration_sec = 0.25 } },
            } },
        },
        .keyframes = &.{
            .{ .id = "a", .camera = pose, .t_sec = 0 },
            .{ .id = "b", .camera = pose, .t_sec = 0.49, .easing = "hold" },
            .{ .id = "c", .camera = pose, .t_sec = 1 },
            .{ .id = "d", .camera = pose, .t_sec = 1 },
        },
        .cues = &.{ .{ .id = "ix.demo.click.1", .kind = "marker", .t_sec = 0.25 }, .{ .id = "dup", .kind = "marker", .t_sec = 1 } },
    };
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const src1 = try proj.path(&.{"a.png"});
    defer a.free(src1);
    const src2 = try proj.path(&.{"b.png"});
    defer a.free(src2);
    try writeSolidTestPng(a, src1, 160, 90, .{ 240, 24, 24, 255 });
    try writeSolidTestPng(a, src2, 160, 90, .{ 24, 24, 240, 255 });
    const sheet = try proj.path(&.{ "out", "sheet.png" });
    defer a.free(sheet);
    const report = try proj.path(&.{ "out", "sheet.json" });
    defer a.free(report);
    var srv = try mcp_server.McpServer.initWithOptions(a, proj.dir_path, .{ .attach_mode = .headless });
    defer srv.deinit();
    const args = try std.fmt.allocPrint(a, "{{\"mode\":\"cut_sheet\",\"out_path\":{f},\"report_path\":{f},\"width\":320,\"height\":180,\"dof_taps\":8}}", .{ std.json.fmt(sheet, .{}), std.json.fmt(report, .{}) });
    defer a.free(args);
    var res = try wsmCallTool(&srv, "render", args);
    defer res.deinit();
    try std.testing.expect(!res.is_error and std.mem.find(u8, res.text, "\"ok\":true") != null);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, report, a, .limited(65536));
    defer a.free(bytes);
    var json = try wsmParse(bytes);
    defer json.deinit();
    const tiles = json.value.object.get("tiles").?.array.items;
    const frames = [_]i64{ 0, 6, 11, 12, 23, 24, 29, 36, 47 };
    try std.testing.expectEqual(frames.len, tiles.len);
    for (tiles, frames) |tile, frame| {
        const fields = tile.object;
        try std.testing.expectEqual(frame, fields.get("frame").?.integer);
        try std.testing.expectEqualStrings("page", fields.get("focus_object").?.string);
        try std.testing.expectEqual(@as(i64, 2), fields.get("visible_objects").?.integer);
        try std.testing.expectEqualStrings(switch (frame) {
            11, 23 => "hard_cut_before",
            12, 24 => "hard_cut_after",
            29, 36 => "state_cut",
            6 => "cue",
            else => "sample",
        }, fields.get("reason").?.string);
    }
    var img = try png_io.loadPng(a, sheet);
    defer img.deinit(a);
    // The screen-space plate covers the tile centres. Check actual rendered pixels across the fade.
    const first = (img.width / 6 + (img.height / 6) * img.width) * 4;
    const last = (img.width / 2 + (5 * img.height / 6) * img.width) * 4;
    try std.testing.expect(img.pixels[first] > img.pixels[first + 2]);
    try std.testing.expect(img.pixels[last] < img.pixels[last + 2]);

    try @import("export/cut_sheet.zig").renderCutSheet(a, proj.dir_path, &s, .{ .out_path = sheet, .report_path = report, .max_tiles = 2 });
    const capped = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, report, a, .limited(65536));
    defer a.free(capped);
    var pair = try wsmParse(capped);
    defer pair.deinit();
    const two = pair.value.object.get("tiles").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), two.len);
    try std.testing.expectEqual(@as(i64, 11), two[0].object.get("frame").?.integer);
    try std.testing.expectEqual(@as(i64, 12), two[1].object.get("frame").?.integer);
}

test "Wave 2C: verify-cues uses the named object's one-frame fade and primary fallback with empty root" {
    const a = std.testing.allocator;
    const states = [_]stage_mod.UiState{
        .{ .id = "a", .source = "a.png", .t_sec = 0 },
        .{ .id = "b", .source = "b.png", .t_sec = 1, .transition = .{ .type = "crossfade", .duration_sec = 1.0 / 24.0 } },
    };
    var s = stage_mod.Stage{
        .schema_version = "0.4",
        .meta = .{ .fps = 24, .duration_sec = 2 },
        .keyframes = &FLAT_TEST_CAMERA,
        .objects = &.{
            .{ .id = "background", .states = states[0..1] },
            .{ .id = "card", .states = &states },
        },
        .cues = &.{.{ .id = "check", .kind = "state_cut", .t_sec = 1, .expect = .{ .state_id = "b", .tol_ms = 10 } }},
    };
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const media = try proj.path(&.{"transition.mkv"});
    defer a.free(media);
    const mk = std.process.run(a, std.testing.io, .{ .argv = &.{
        "ffmpeg", "-v",    "error", "-y",                                           "-f",              "lavfi",                                          "-i",   "color=c=0x202020:s=160x90:r=24:d=1.041666667",
        "-f",     "lavfi", "-i",    "color=c=0xE0E0E0:s=160x90:r=24:d=0.958333333", "-filter_complex", "[0:v][1:v]concat=n=2:v=1:a=0,format=yuv420p[v]", "-map", "[v]",
        "-c:v",   "mpeg4", "-q:v",  "2",                                            media,
    } }) catch |err| return skipIfToolMissing(err);
    defer a.free(mk.stdout);
    defer a.free(mk.stderr);
    try std.testing.expectEqual(@as(u8, 0), mk.term.exited);
    for (0..3) |case| {
        if (case == 1) {
            s.schema_version = "0.3";
            s.objects = s.objects.?[1..];
            s.cues = &.{.{ .id = "unnamed", .kind = "state_cut", .t_sec = 1, .expect = .{ .tol_ms = 10 } }};
        }
        if (case == 2) s.cues = &.{};
        var rep = try verify_cues.verifyMedia(a, &s, media);
        defer rep.deinit(a);
        try std.testing.expectEqual(@as(usize, 1), rep.cues.len);
        try std.testing.expect(rep.ok and rep.cues[0].passed);
        try std.testing.expectApproxEqAbs(1.0 + 0.5 / 24.0, rep.cues[0].expected_peak_t_sec, 1e-9);
    }
}

fn wave2Act(srv: *mcp_server.McpServer, args: []const u8, expected_error: ?[]const u8) !void {
    var res = try wsmCallTool(srv, "act", args);
    defer res.deinit();
    var payload = try wsmParse(res.text);
    defer payload.deinit();
    const obj = payload.value.object;
    if (expected_error) |code| {
        try std.testing.expectEqualStrings(code, obj.get("error").?.string);
    } else {
        try std.testing.expect(!res.is_error and obj.get("ok").?.bool);
    }
}

test "Wave 2C: MCP object, state, pose, look, focus, keyframe and cue edits persist and reject invalid deletes" {
    const a = std.testing.allocator;
    const s = stage_mod.Stage{ .keyframes = &FLAT_TEST_CAMERA, .states = &.{.{ .id = "root", .source = "root.png", .t_sec = 0 }} };
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    var srv = try mcp_server.McpServer.initWithOptions(a, proj.dir_path, .{ .attach_mode = .headless });
    defer srv.deinit();
    const cur = &srv.session.current;
    try wave2Act(&srv,
        \\{"action":"upsert_object","id":"page","state_source":"page.png","position":[0,0,0.25],"alpha_mode":"texture_alpha"}
    , null);
    try std.testing.expectEqualStrings("0.3", cur.schema_version);
    try wave2Act(&srv,
        \\{"action":"upsert_object","id":"page","label":"Hello","opacity":0.75,"uv_rect":[0,0,0.75,1]}
    , null);
    try std.testing.expectEqualStrings("0.4", cur.schema_version);
    try std.testing.expectEqual(@as(f32, 0.25), cur.objects.?[0].pose.position[2]);
    try wave2Act(&srv,
        \\{"action":"upsert_object_keyframe","object_id":"page","id":"move","t_sec":1,"rotation_deg":[0,10,0],"uv_rect":[0,0,1,0.5],"easing":"hold"}
    , null);
    try wave2Act(&srv,
        \\{"action":"upsert_object_keyframe","object_id":"page","id":"move","opacity":0.5}
    , null);
    const key = cur.objects.?[0].keyframes[0];
    try std.testing.expectEqual(@as(f32, 10), key.pose.rotation_deg[1]);
    try std.testing.expectEqual(@as(f32, 0.5), key.pose.uv_rect.?[3]);
    try std.testing.expectEqual(@as(f32, 0.5), key.pose.opacity.?);
    try wave2Act(&srv,
        \\{"action":"upsert_state","object_id":"page","id":"clip","t_sec":1,"source":"clip.mov","in_sec":1.5,"rate":0.5,"transition_type":"crossfade","transition_duration_sec":0.25}
    , null);
    try wave2Act(&srv,
        \\{"action":"upsert_state","object_id":"page","id":"clip","rate":0}
    , "InvalidStateRate");
    const clip = cur.objects.?[0].states[1];
    try std.testing.expectEqual(@as(f64, 1.5), clip.in_sec.?);
    try std.testing.expectEqual(@as(f64, 0.5), clip.rate.?);
    try std.testing.expectEqual(@as(f64, 0.25), clip.transition.duration_sec);
    try wave2Act(&srv,
        \\{"action":"upsert_look","id":"warm","exposure_ev":0.25,"light_pool_pos":[0,1,2]}
    , null);
    try wave2Act(&srv,
        \\{"action":"set_param","param":"lens.focus_object","value":"page"}
    , null);
    try wave2Act(&srv,
        \\{"action":"upsert_keyframe","id":"cut","t_sec":1,"look":"warm","focus_object":"page","easing":"hold"}
    , null);
    try wave2Act(&srv,
        \\{"action":"upsert_keyframe","id":"cut","roll_deg":5}
    , null);
    var disk = try stage_mod.loadFromFile(a, proj.stage_path);
    defer disk.deinit();
    const k = disk.stage().keyframes[1];
    try std.testing.expectEqualStrings("warm", k.look.?);
    try std.testing.expectEqualStrings("page", k.overrides.?.focus_object.?);
    try std.testing.expectEqualStrings("page", disk.stage().lens.focus_object.?);
    try std.testing.expectEqual(@as(f32, 0.25), disk.stage().effectiveOverrides(&k).exposure_ev.?);
    try wave2Act(&srv,
        \\{"action":"delete_look","id":"warm"}
    , "LookInUse");
    try wave2Act(&srv,
        \\{"action":"delete_look","id":"warm","force":true}
    , null);
    try std.testing.expect(cur.looks == null and cur.keyframes[1].look == null);
    try wave2Act(&srv,
        \\{"action":"upsert_keyframe","id":"cut","focus_object":null,"look":null}
    , null);
    try std.testing.expect(cur.keyframes[1].overrides.?.focus_object == null);
    try wave2Act(&srv,
        \\{"action":"set_param","param":"lens.focus_object","value":null}
    , null);
    try wave2Act(&srv,
        \\{"action":"upsert_cue","id":"mark","kind":"marker"}
    , null);
    try wave2Act(&srv,
        \\{"action":"delete_cue","id":"mark"}
    , null);
    try wave2Act(&srv,
        \\{"action":"delete_keyframe","id":"cut"}
    , null);
    try wave2Act(&srv,
        \\{"action":"delete_object_keyframe","object_id":"page","id":"move"}
    , null);
    try wave2Act(&srv,
        \\{"action":"delete_state","object_id":"page","id":"clip"}
    , null);
    try std.testing.expect(cur.objects.?[0].states.len == 1 and cur.objects.?[0].keyframes.len == 0);
    try std.testing.expect(cur.keyframes.len == 1 and cur.cues.len == 0);
    try wave2Act(&srv,
        \\{"action":"delete_state","id":"root"}
    , null);
    try wave2Act(&srv,
        \\{"action":"delete_object","id":"page"}
    , "LastObject");
    try wave2Act(&srv,
        \\{"action":"upsert_state","id":"root","source":"root.png"}
    , null);
    try wave2Act(&srv,
        \\{"action":"delete_object","id":"page"}
    , null);
    try std.testing.expect(cur.objects == null and cur.states.len == 1);
}

test "Wave 2C: MCP snapshot agrees with export for a tilted portrait object behind a landscape primary" {
    const a = std.testing.allocator;
    const s = stage_mod.Stage{
        .schema_version = "0.4",
        .lens = .{ .focus_object = "portrait", .focus_point_uv = .{ 0.5, 0.25 } },
        .keyframes = &FLAT_TEST_CAMERA,
        .objects = &.{
            .{ .id = "wide", .states = &.{.{ .id = "w", .source = "wide.png", .t_sec = 0 }} },
            .{ .id = "portrait", .pose = .{ .rotation_deg = .{ 30, 0, 0 } }, .states = &.{.{ .id = "p", .source = "portrait.png", .t_sec = 0 }} },
        },
    };
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const wide = try proj.path(&.{"wide.png"});
    defer a.free(wide);
    const portrait = try proj.path(&.{"portrait.png"});
    defer a.free(portrait);
    try writeSolidTestPng(a, wide, 160, 80, .{ 255, 0, 0, 255 });
    try writeSolidTestPng(a, portrait, 80, 160, .{ 0, 0, 255, 255 });
    var srv = try mcp_server.McpServer.initWithOptions(a, proj.dir_path, .{ .attach_mode = .headless });
    defer srv.deinit();
    var res = try wsmCallTool(&srv, "snapshot", "{}");
    defer res.deinit();
    var payload = try wsmParse(res.text);
    defer payload.deinit();
    const expected = timeline_mod.evaluateWithAspects(&s, 0, 0, 2, &.{ 2, 0.5 }).focus_distance_m;
    try std.testing.expect(@abs(expected - timeline_mod.evaluate(&s, 0, 0, 2).focus_distance_m) > 0.1);
    for ([_][]const u8{ "telemetry", "optics" }) |section| {
        const actual = try jsonFloat(payload.value.object.get(section).?.object.get("focus_distance_m").?);
        try std.testing.expectApproxEqAbs(@as(f64, expected), actual, 1e-5);
    }
}

test "Wave 2C: live structural edits obey Inspect and dragging, coalesce forced reference cleanup into one Agent undo" {
    const a = std.testing.allocator;
    var loaded = try stage_mod.loadFromSlice(a, V4_STAGE_JSON);
    defer loaded.deinit();
    const rig = try WsmLiveRig.create(loaded.stage(), 1280, 720);
    defer rig.destroy();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const request =
        \\{"op":"dolly_act","args":{"action":"delete_look","id":"warm","force":true}}
    ;
    const session = &rig.app.session;
    const count = session.undo_stack.items.len;
    rig.app.agent_policy = .inspect;
    try rig.send(request, &out);
    try std.testing.expect(std.mem.find(u8, out.written(), "inspect_mode") != null);
    rig.app.agent_policy = .co_direct;
    rig.app.picture_drag = true;
    try rig.send(request, &out);
    try std.testing.expect(std.mem.find(u8, out.written(), "user_dragging") != null);
    rig.app.picture_drag = false;
    try rig.send(
        \\{"op":"dolly_act","args":{"action":"delete_look","id":"warm"}}
    , &out);
    try std.testing.expect(std.mem.find(u8, out.written(), "LookInUse") != null);
    try std.testing.expectEqual(count, session.undo_stack.items.len);
    try rig.send(request, &out);
    try std.testing.expect(!agent_bridge.responseIsError(a, out.written()));
    try std.testing.expectEqual(count + 1, session.undo_stack.items.len);
    try std.testing.expect(session.lastUndoSource().? == .agent);
    try std.testing.expect(session.current.findLook("warm") == null and session.current.keyframes[0].look == null);
    try std.testing.expect(session.undo() != null);
    try std.testing.expect(session.current.findLook("warm") != null);
    try std.testing.expectEqualStrings("warm", session.current.keyframes[0].look.?);
}

// === Wave 2B: Direct shot compiler & v0.4 Studio/Audio integration tests ===

const direct_mod = @import("project/direct.zig");
const vp_bridge = @import("studio/viewport_bridge.zig");

/// Independent check of a compiled camera: projects a world point to viewport UV (y down).
fn w2bProject(ev: *const timeline_mod.EvaluatedFrame, film_aspect: f32, p: [3]f32) [2]f32 {
    const fwd = cam_mod.normalize(cam_mod.sub(ev.camera_target, ev.camera_pos));
    const right = cam_mod.normalize(cam_mod.cross(fwd, .{ 0, 1, 0 }));
    const up = cam_mod.cross(right, fwd);
    const d = cam_mod.sub(p, ev.camera_pos);
    const k = ev.focal_length_mm / 12.0 / cam_mod.dot(d, fwd);
    return .{ 0.5 + 0.5 * cam_mod.dot(d, right) * k / film_aspect, 0.5 - 0.5 * cam_mod.dot(d, up) * k };
}

/// Height in the picture of a region on a flat, unrotated panel.
fn w2bHeight(ev: *const timeline_mod.EvaluatedFrame, film_aspect: f32, panel_pos: [3]f32, w: f32, h: f32, b: [4]f32) f32 {
    var lo: f32 = std.math.inf(f32);
    var hi: f32 = -std.math.inf(f32);
    for ([_][2]f32{ .{ b[0], b[1] }, .{ b[2], b[1] }, .{ b[0], b[3] }, .{ b[2], b[3] } }) |uv| {
        const v = w2bProject(ev, film_aspect, .{ panel_pos[0] + (uv[0] - 0.5) * w, panel_pos[1] + (0.5 - uv[1]) * h, panel_pos[2] })[1];
        lo = @min(lo, v);
        hi = @max(hi, v);
    }
    return hi - lo;
}

const W2B_EVENTS =
    \\{ "version": 2, "clip_id": "ui", "file": "ui.mov", "fps": 60, "frames": 360, "producer_note": "ignored",
    \\  "events": [
    \\    { "id": "ix.ui.click.run", "kind": "click", "frame": 90, "t_sec": 1.5, "uv": [0.7, 0.3], "bounds": [0.65, 0.27, 0.75, 0.33], "label": "Run" },
    \\    { "id": "ix.ui.key.001", "kind": "key", "frame": 180, "uv": [0.3, 0.6], "bounds": [0.2, 0.55, 0.4, 0.65] },
    \\    { "id": "ix.ui.key.002", "kind": "key", "frame": 186, "uv": [0.3, 0.6], "bounds": [0.2, 0.55, 0.4, 0.65] },
    \\    { "id": "ix.ui.hover.nav", "kind": "hover", "frame": 200, "uv": [0.1, 0.1] }
    \\  ],
    \\  "subjects": [
    \\    { "id": "toast", "selector": "#toast", "frames": [
    \\      { "frame": 0, "visible": false },
    \\      { "frame": 240, "visible": true, "bounds": [0.6, 0.8, 0.9, 0.9], "corner_radius_px": 8 },
    \\      { "frame": 300, "visible": true, "bounds": [0.6, 0.7, 0.9, 0.8] } ] }
    \\  ] }
;

fn w2bStage(objects: ?[]const stage_mod.StageObject) stage_mod.Stage {
    const S = struct {
        const states = [_]stage_mod.UiState{.{ .id = "ui", .t_sec = 0.0, .source = "frames/ui.mov" }};
        const cues = [_]stage_mod.Cue{.{ .id = "ix.ui.click.run", .t_sec = 1.5, .kind = "marker" }};
    };
    var s = stage_mod.makePreset("direct", .macro_reveal);
    s.meta.duration_sec = 6.0;
    s.cues = &S.cues;
    s.objects = objects;
    s.states = if (objects == null) &S.states else &.{};
    return s;
}

const W2B_PAGE_STATES = [_]stage_mod.UiState{.{ .id = "ui", .t_sec = 0.0, .source = "frames/ui.mov" }};
const W2B_CARD_STATES = [_]stage_mod.UiState{.{ .id = "card", .t_sec = 0.0, .source = "frames/card.png" }};

test "Wave 2B: cue-relative shots compile to exact cuts, framing, focus, lifts, and looks" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag = direct_mod.Diagnostics{};

    const objs = [_]stage_mod.StageObject{
        .{ .id = "page", .states = &W2B_PAGE_STATES },
        .{ .id = "card", .plane_width_m = 0.4, .pose = .{ .position = .{ 0.3, 0.1, 0.0 } }, .states = &W2B_CARD_STATES },
    };
    var s = w2bStage(&objs);
    s.audio = stage_mod.makeScoredPreset("a", .macro_reveal).audio;
    const manifests = [_]direct_mod.EventsManifest{try direct_mod.parseEventsManifest(arena, W2B_EVENTS, "ui.events.json", &diag)};
    const aspects = [_]f32{ 16.0 / 9.0, 2.0 };
    const in = direct_mod.CompileInput{ .stage = &s, .manifests = &manifests, .plane_aspect = aspects[0], .object_aspects = &aspects };
    const script = try direct_mod.parseShotScript(arena,
        \\{ "looks": [ { "id": "night", "exposure_ev": -1.0 } ],
        \\  "shots": [
        \\    { "id": "button", "at": 0, "subject": "ix.ui.click.run", "framing": { "height_fraction": 0.4, "yaw_deg": -20, "pitch_deg": 10 }, "move": "push", "end_fill": 0.6, "duration_sec": 1.0 },
        \\    { "id": "card", "at": "ix.ui.click.run+0.25", "cut": true, "subject": "card", "framing": { "fill": 0.5, "yaw_deg": 25 }, "look": "night",
        \\      "objects": [ { "id": "card", "z_m": 0.2, "duration_frames": 20 } ] },
        \\    { "id": "black", "at_cue": "ix.ui.click.run", "offset_frames": 120, "focus_distance_m": 1.5,
        \\      "objects": [ { "id": "card", "opacity": 0, "duration_frames": 0 } ] }
        \\  ] }
    , &diag);
    const out = (try direct_mod.compileShots(arena, in, &script, &diag)).stage;
    try std.testing.expectEqualStrings("0.4", out.schema_version);
    try std.testing.expect(out.audio != null);

    const film_aspect: f32 = 16.0 / 9.0;
    const page_h: f32 = 0.9;
    const button = [4]f32{ 0.65, 0.27, 0.75, 0.33 };
    // Push: requested height at both ends, aimed and focused on the button.
    for ([_]f64{ 0.0, 1.0 }, [_]f32{ 0.4, 0.6 }) |t, want| {
        const ev = timeline_mod.evaluateWithAspects(&out, t, 0, aspects[0], &aspects);
        try std.testing.expectApproxEqAbs(want, w2bHeight(&ev, film_aspect, .{ 0, 0, 0 }, 1.6, page_h, button), 2e-3);
        try std.testing.expectApproxEqAbs(@as(f32, 0.2 * 1.6), ev.camera_target[0], 1e-4);
        try std.testing.expectApproxEqAbs(@as(f32, 0.2 * 0.9), ev.camera_target[1], 1e-4);
        const view = cam_mod.sub(ev.camera_pos, ev.camera_target);
        try std.testing.expectApproxEqAbs(cam_mod.length(view), ev.focus_distance_m, 1e-3);
        // 20 degrees to the left, 10 up.
        try std.testing.expectApproxEqAbs(@as(f32, -20.0), std.math.atan2(view[0], view[2]) * (180.0 / std.math.pi), 0.05);
        try std.testing.expectApproxEqAbs(@as(f32, 10.0), std.math.asin(view[1] / cam_mod.length(view)) * (180.0 / std.math.pi), 0.05);
    }

    // The cut is a same-time pair landing exactly 15 frames after the click.
    const cut_t: f64 = 105.0 / 60.0;
    var pair: usize = 0;
    for (out.keyframes) |kf| {
        if (kf.t_sec == cut_t) pair += 1;
        if (std.mem.eql(u8, kf.id, "card")) try std.testing.expectEqualStrings("hold", kf.easing);
    }
    try std.testing.expectEqual(@as(usize, 2), pair);
    const before = timeline_mod.evaluateWithAspects(&out, 104.0 / 60.0, 0, aspects[0], &aspects);
    try std.testing.expectApproxEqAbs(@as(f32, 0.32), before.camera_target[0], 1e-4);
    try std.testing.expectEqual(s.film.exposure_ev, before.exposure_ev);

    // After the lift settles, the card fills half the height where it now is, in focus.
    const card_t: f64 = 125.0 / 60.0;
    const on_card = timeline_mod.evaluateWithAspects(&out, card_t, 0, aspects[0], &aspects);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), w2bHeight(&on_card, film_aspect, .{ 0.3, 0.1, 0.2 }, 0.4, 0.2, .{ 0, 0, 1, 1 }), 2e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), on_card.camera_target[2], 1e-5);
    try std.testing.expectApproxEqAbs(cam_mod.length(cam_mod.sub(on_card.camera_pos, on_card.camera_target)), on_card.focus_distance_m, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), on_card.exposure_ev, 1e-6);
    const card = &out.objects.?[1];
    try std.testing.expectEqual(@as(f32, 0.0), timeline_mod.evaluateObject(card, cut_t).pose.position[2]);
    try std.testing.expectEqual(@as(f32, 0.2), timeline_mod.evaluateObject(card, card_t).pose.position[2]);

    // Opacity switches on one frame and leaves the lift alone.
    const black_f: u64 = 210;
    try std.testing.expectEqual(@as(f32, 1.0), timeline_mod.evaluateObject(card, timeline_mod.timeSecForFrame(black_f - 1, 60)).opacity);
    const gone = timeline_mod.evaluateObject(card, timeline_mod.timeSecForFrame(black_f, 60));
    try std.testing.expectEqual(@as(f32, 0.0), gone.opacity);
    try std.testing.expectEqual(@as(f32, 0.2), gone.pose.position[2]);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), timeline_mod.evaluate(&out, 5.9, 0, aspects[0]).focus_distance_m, 1e-5);

    // Compiling the output again changes nothing.
    var again = in;
    again.stage = &out;
    const twice = (try direct_mod.compileShots(arena, again, &script, &diag)).stage;
    try std.testing.expectEqualStrings(try stage_mod.serializeAlloc(arena, &out), try stage_mod.serializeAlloc(arena, &twice));
}

test "Wave 2B: the same shots.json follows a subject and cue that moved" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag = direct_mod.Diagnostics{};
    const script = try direct_mod.parseShotScript(arena,
        \\{ "shots": [
        \\  { "id": "event", "at": "ix.ui.click.run", "subject": "ix.ui.click.run", "framing": { "fill": 0.45, "yaw_deg": 15 } },
        \\  { "id": "anchor", "at": 4, "cut": true, "subject": "save" } ] }
    , &diag);

    const Case = struct { bounds: [4]f32, frame: u32 };
    for ([_]Case{
        .{ .bounds = .{ 0.65, 0.27, 0.75, 0.33 }, .frame = 90 },
        .{ .bounds = .{ 0.10, 0.70, 0.30, 0.82 }, .frame = 117 },
    }) |case| {
        var m = try direct_mod.parseEventsManifest(arena, W2B_EVENTS, "ui.events.json", &diag);
        const events = try arena.dupe(direct_mod.CaptureEvent, m.events);
        events[0].bounds = case.bounds;
        events[0].frame = case.frame;
        m.events = events;
        var s = w2bStage(null);
        const cues = [_]stage_mod.Cue{.{ .id = "ix.ui.click.run", .t_sec = @as(f64, @floatFromInt(case.frame)) / 60.0, .kind = "marker" }};
        s.cues = &cues;
        const anchors = [_]stage_mod.StageAnchor{.{ .id = "save", .uv_bounds = case.bounds }};
        s.anchors = &anchors;
        const out = (try direct_mod.compileShots(arena, .{ .stage = &s, .manifests = &.{m} }, &script, &diag)).stage;
        try std.testing.expectEqual(cues[0].t_sec, out.keyframes[0].t_sec);
        const center = [3]f32{ (0.5 * (case.bounds[0] + case.bounds[2]) - 0.5) * 1.6, (0.5 - 0.5 * (case.bounds[1] + case.bounds[3])) * 0.9, 0.0 };
        for ([_]f64{ cues[0].t_sec, 4.0 }, [_]f32{ 0.45, 0.55 }) |t, fill| {
            const ev = timeline_mod.evaluate(&out, t, 0, 16.0 / 9.0);
            const mid = w2bProject(&ev, 16.0 / 9.0, center);
            try std.testing.expectApproxEqAbs(@as(f32, 0.5), mid[0], 1e-4);
            try std.testing.expectApproxEqAbs(@as(f32, 0.5), mid[1], 1e-4);
            try std.testing.expectApproxEqAbs(cam_mod.length(cam_mod.sub(center, ev.camera_pos)), ev.focus_distance_m, 1e-3);
            try std.testing.expectApproxEqAbs(fill, w2bHeight(&ev, 16.0 / 9.0, .{ 0, 0, 0 }, 1.6, 0.9, case.bounds), 2e-3);
        }
    }

    // A subject that moves inside one clip is framed where it is during the shot, even though its
    // anchor only records one box. Retiming the state (in_sec, rate) is taken into account.
    const m = try direct_mod.parseEventsManifest(arena, W2B_EVENTS, "ui.events.json", &diag);
    var s = w2bStage(null);
    const late = [_]stage_mod.UiState{.{ .id = "ui", .t_sec = 1.0, .source = "frames/ui.mov", .in_sec = 3.0, .rate = 2.0 }};
    s.states = &late;
    s.anchors = &.{.{ .id = "toast", .uv_bounds = .{ 0.6, 0.8, 0.9, 0.9 } }};
    // Clip frame 270 shows at 1.75 s and frame 330 at 2.25 s.
    const toast = try direct_mod.parseShotScript(arena,
        \\{ "shots": [ { "id": "a", "at": 1.75, "subject": "toast" }, { "id": "b", "at": 2.25, "cut": true, "subject": "toast" },
        \\             { "id": "c", "at": "ix.ui.key.001+1.5", "cut": true, "subject": "toast" } ] }
    , &diag);
    const out = (try direct_mod.compileShots(arena, .{ .stage = &s, .manifests = &.{m} }, &toast, &diag)).stage;
    // The key at clip frame 180 shows at 1.0 s here.
    try std.testing.expectEqual(@as(f64, 2.5), out.keyframes[out.keyframes.len - 1].t_sec);
    try std.testing.expectApproxEqAbs(@as(f32, (0.5 - 0.85) * 0.9), timeline_mod.evaluate(&out, 1.75, 0, 16.0 / 9.0).camera_target[1], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, (0.5 - 0.75) * 0.9), timeline_mod.evaluate(&out, 2.25, 0, 16.0 / 9.0).camera_target[1], 1e-4);
}

test "Wave 2B: shots.json mistakes name the shot and the problem" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const s = w2bStage(null);
    const cases = [_][2][]const u8{
        .{ "{ \"shots\": [ { \"id\": \"a\", \"subjct\": \"x\" } ] }", "shots[0] (\"a\"): unknown field \"subjct\"" },
        .{ "{ \"shots\": [ { \"id\": \"a\", \"move\": \"zoom\" } ] }", "expected one of: hold, push, pull, orbit, rack_focus" },
        .{ "{ \"shots\": [ { \"id\": \"a\", \"at\": true } ] }", "expected seconds or a cue id" },
        .{ "{ \"shots\": [ { \"id\": \"a\", \"subject\": \"@frame\", \"at\": \"ix.nope\" } ] }", "no cue \"ix.nope\" (known: ix.ui.click.run)" },
        .{ "{ \"shots\": [ { \"id\": \"a\", \"subject\": \"ghost\" } ] }", "no subject \"ghost\"" },
        .{ "{ \"shots\": [ { \"id\": \"a\", \"subject\": \"@frame\", \"at\": 9 } ] }", "the film ends at 6.000 s" },
        .{ "{ \"shots\": [ { \"id\": \"a\", \"subject\": \"@frame\", \"look\": \"noir\" } ] }", "no look \"noir\"" },
        .{ "{ \"shots\": [ { \"id\": \"a\", \"subject\": \"@frame\", \"framing\": { \"fill\": 0.5, \"fov_deg\": 20, \"distance_m\": 1 } } ] }", "can't all be set" },
        .{ "{ \"shots\": [ { \"id\": \"a\", \"subject\": \"@frame\", \"at\": 2 }, { \"id\": \"b\", \"subject\": \"@frame\", \"at\": 1 } ] }", "must start after \"a\"" },
        .{ "{ \"shots\": ", "not valid JSON" },
    };
    for (cases) |case| {
        var diag = direct_mod.Diagnostics{};
        const failed = if (direct_mod.parseShotScript(arena, case[0], &diag)) |script|
            std.meta.isError(direct_mod.compileShots(arena, .{ .stage = &s }, &script, &diag))
        else |_|
            true;
        try std.testing.expect(failed);
        if (std.mem.find(u8, diag.message(), case[1]) == null) {
            std.debug.print("expected \"{s}\" in \"{s}\"\n", .{ case[1], diag.message() });
            return error.UnclearMessage;
        }
    }

    const ok = try direct_mod.parseCliArgs(&.{ "film", "--script", "shots.json", "--events", "e.json", "--out-stage", "o.json", "--dry-run" });
    try std.testing.expectEqualStrings("film", ok.project_dir);
    try std.testing.expectEqualStrings("shots.json", ok.script_path.?);
    try std.testing.expect(ok.dry_run and !ok.auto);
    try std.testing.expectError(error.ScriptAndAuto, direct_mod.parseCliArgs(&.{ "film", "--script", "s", "--auto" }));
    try std.testing.expectError(error.NothingToDirect, direct_mod.parseCliArgs(&.{"film"}));
    try std.testing.expectError(error.MissingFlagValue, direct_mod.parseCliArgs(&.{ "film", "--script" }));
    try std.testing.expectError(error.UnknownFlag, direct_mod.parseCliArgs(&.{ "film", "--atuo" }));
    try std.testing.expectError(error.MissingProjectDir, direct_mod.parseCliArgs(&.{"--auto"}));
}

test "Wave 2B: lifting a captured layer keeps its crop and visibility, and a rerun starts from the capture" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag = direct_mod.Diagnostics{};
    // A Live Layers style track: crop and opacity step with the page, plus one eased move.
    const track = [_]stage_mod.ObjectKeyframe{
        .{ .id = "t0", .t_sec = 0.0, .easing = "hold", .pose = .{ .position = .{ 0.2, 0.0, 0.0 }, .uv_rect = .{ 0.5, 0.4, 0.75, 0.6 }, .opacity = 0.0 } },
        .{ .id = "t1", .t_sec = 1.0, .easing = "hold", .pose = .{ .position = .{ 0.2, 0.0, 0.0 }, .uv_rect = .{ 0.5, 0.4, 0.75, 0.6 }, .opacity = 1.0 } },
        .{ .id = "t2", .t_sec = 3.0, .easing = "ease_in_out", .pose = .{ .position = .{ 0.4, 0.1, 0.0 }, .uv_rect = .{ 0.6, 0.3, 0.85, 0.5 }, .opacity = 1.0 } },
        .{ .id = "t3", .t_sec = 4.0, .easing = "hold", .pose = .{ .position = .{ 0.5, 0.1, 0.0 }, .uv_rect = .{ 0.6, 0.3, 0.85, 0.5 } } },
    };
    const objs = [_]stage_mod.StageObject{
        .{ .id = "page", .states = &W2B_PAGE_STATES },
        .{ .id = "menu", .plane_width_m = 0.4, .states = &W2B_PAGE_STATES, .keyframes = &track },
    };
    const s = w2bStage(&objs);
    const script = try direct_mod.parseShotScript(arena,
        \\{ "shots": [ { "id": "a", "at": 0, "subject": "@frame" },
        \\  { "id": "lift", "at": 1.5, "subject": "menu", "objects": [ { "id": "menu", "z_m": 0.3, "duration_frames": 12, "easing": "linear" } ] },
        \\  { "id": "off", "at": 3.5, "subject": "@frame", "objects": [ { "id": "menu", "opacity": 0, "duration_frames": 0 } ] } ] }
    , &diag);
    const in = direct_mod.CompileInput{ .stage = &s };
    const out = (try direct_mod.compileShots(arena, in, &script, &diag)).stage;

    for (0..360) |f| {
        const t = timeline_mod.timeSecForFrame(f, 60);
        const was = timeline_mod.evaluateObject(&objs[1], t);
        const now = timeline_mod.evaluateObject(&out.objects.?[1], t);
        for (was.uv_rect, now.uv_rect) |a, b| try std.testing.expectApproxEqAbs(a, b, 1e-5);
        for (0..2) |k| try std.testing.expectApproxEqAbs(was.pose.position[k], now.pose.position[k], 1e-5);
        const z: f32 = 0.3 * std.math.clamp((@as(f32, @floatFromInt(f)) - 90.0) / 12.0, 0.0, 1.0);
        try std.testing.expectApproxEqAbs(z, now.pose.position[2], 1e-5);
        try std.testing.expectApproxEqAbs(if (f >= 210) 0.0 else was.opacity, now.opacity, 1e-5);
    }

    var again = in;
    again.stage = &out;
    const twice = (try direct_mod.compileShots(arena, again, &script, &diag)).stage;
    try std.testing.expectEqualStrings(try stage_mod.serializeAlloc(arena, &out), try stage_mod.serializeAlloc(arena, &twice));
    // A script without the actions gives the capture back, byte for byte.
    const plain = try direct_mod.parseShotScript(arena, "{ \"shots\": [ { \"id\": \"a\", \"subject\": \"@frame\" } ] }", &diag);
    const restored = (try direct_mod.compileShots(arena, again, &plain, &diag)).stage;
    var original = restored;
    original.objects = &objs;
    try std.testing.expectEqualStrings(try stage_mod.serializeAlloc(arena, &original), try stage_mod.serializeAlloc(arena, &restored));

    // A cropped layer shows part of the page, so an anchor in page UVs lands on the right spot.
    var anchored = s;
    anchored.anchors = &.{.{ .id = "item", .object_id = "menu", .uv_bounds = .{ 0.5, 0.4, 0.625, 0.5 } }};
    const item = try direct_mod.parseShotScript(arena, "{ \"shots\": [ { \"id\": \"a\", \"at\": 1, \"subject\": \"item\" } ] }", &diag);
    const on_item = (try direct_mod.compileShots(arena, .{ .stage = &anchored }, &item, &diag)).stage.keyframes[0];
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), on_item.overrides.?.focus_point_uv.?[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2 - 0.25 * 0.4), on_item.camera.target[0], 1e-5);
}

test "Wave 2B: direct --auto is deterministic, lands on the interactions, and settles wide" {
    const allocator = std.testing.allocator;
    const s = w2bStage(null);
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const frames = try proj.path(&.{"frames"});
    defer allocator.free(frames);
    try safe_fs.ensureDirPath(frames);
    const manifest = try proj.path(&.{ "frames", "ui.events.json" });
    defer allocator.free(manifest);
    try safe_fs.writeFileAtomicNoSymlink(manifest, W2B_EVENTS);

    var diag = direct_mod.Diagnostics{};
    const opts = direct_mod.DirectOptions{ .project_dir = proj.dir_path, .auto = true, .dry_run = true, .diag = &diag };
    var a = try direct_mod.runDirect(allocator, opts);
    defer a.deinit();
    var b = try direct_mod.runDirect(allocator, opts);
    defer b.deinit();
    try std.testing.expectEqualStrings(a.stage_json, b.stage_json);
    try std.testing.expect(a.shots >= 3);
    // Dry run left the file alone.
    {
        var on_disk = try stage_mod.loadFromFile(allocator, proj.stage_path);
        defer on_disk.deinit();
        try std.testing.expectEqual(s.keyframes.len, on_disk.stage().keyframes.len);
    }

    var wet = opts;
    wet.dry_run = false;
    var c = try direct_mod.runDirect(allocator, wet);
    defer c.deinit();
    var loaded = try stage_mod.loadFromFile(allocator, proj.stage_path);
    defer loaded.deinit();
    const out = loaded.stage();
    for (out.keyframes) |kf| {
        const f = kf.t_sec * 60.0;
        try std.testing.expectApproxEqAbs(@round(f), f, 1e-9);
    }
    // At the click the button is centred; when typing starts the camera has arrived on the field.
    const click = timeline_mod.evaluate(out, 1.5, 0, 16.0 / 9.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2 * 1.6), click.camera_target[0], 1e-4);
    const typing = timeline_mod.evaluate(out, 3.0, 0, 16.0 / 9.0);
    try std.testing.expectApproxEqAbs(@as(f32, -0.2 * 1.6), typing.camera_target[0], 1e-4);
    // The ending shows the whole panel inside the picture, and holds still.
    const end = timeline_mod.evaluate(out, 6.0, 0, 16.0 / 9.0);
    for ([_][3]f32{ .{ -0.8, 0.45, 0 }, .{ 0.8, 0.45, 0 }, .{ -0.8, -0.45, 0 }, .{ 0.8, -0.45, 0 } }) |p| {
        for (w2bProject(&end, 16.0 / 9.0, p)) |x| try std.testing.expect(x > 0.02 and x < 0.98);
    }
    try std.testing.expectEqual(end.camera_pos, timeline_mod.evaluate(out, 5.7, 0, 16.0 / 9.0).camera_pos);

    // Nothing to follow still gives a valid film, at any length.
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    for ([_]f64{ 0.25, 1.0, 2.5, 30.0 }) |dur| {
        for ([_]bool{ false, true }) |with_events| {
            var bare = s;
            bare.meta.duration_sec = dur;
            bare.cues = &.{};
            const m = [_]direct_mod.EventsManifest{try direct_mod.parseEventsManifest(arena_state.allocator(), W2B_EVENTS, "e", &diag)};
            const in = direct_mod.CompileInput{ .stage = &bare, .manifests = if (with_events) &m else &.{} };
            const script = try direct_mod.planAutoScript(arena_state.allocator(), in, &diag);
            _ = try direct_mod.compileShots(arena_state.allocator(), in, &script, &diag);
        }
    }
}

test "Wave 2B: a Capture Bundle imports into states, cues, anchors, and layers, and re-imports cleanly" {
    const allocator = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag = direct_mod.Diagnostics{};

    var preset = stage_mod.makeScoredPreset("bundle", .macro_reveal);
    var proj = try TestProject.init(&preset);
    defer proj.deinit();
    const bundle = try proj.path(&.{"bundle"});
    defer allocator.free(bundle);
    try safe_fs.ensureDirPath(bundle);
    const px: [160 * 80 * 4]u8 = @splat(200);
    try kiln.headless.png.writePng(allocator, try std.Io.Dir.path.join(arena, &.{ bundle, "term.png" }), 160, 80, &px);
    try kiln.headless.png.writePng(allocator, try std.Io.Dir.path.join(arena, &.{ bundle, "menu.png" }), 40, 20, px[0 .. 40 * 20 * 4]);
    const manifest_path = try std.Io.Dir.path.join(arena, &.{ bundle, "term.events.json" });
    const manifest =
        \\{ "version": 2, "clip_id": "term", "label": "Terminal", "file": "term.png", "fps": 30, "frames": 90, "logical": [800, 400],
        \\  "events": [ { "id": "enter", "kind": "press", "frame": 30, "uv": [0.5, 0.9], "bounds": [0.0, 0.85, 1.0, 0.95] } ],
        \\  "subjects": [ { "id": "prompt", "bounds": [0.0, 0.85, 1.0, 0.95] }, { "id": "menu", "bounds": [0.5, 0.25, 0.75, 0.5] } ],
        \\  "layers": [ { "id": "menu", "file": "menu.png", "bounds": [0.5, 0.25, 0.75, 0.5], "z_lift_m": 0.05 } ] }
    ;
    try safe_fs.writeFileAtomicNoSymlink(manifest_path, manifest);

    const opts = direct_mod.ImportOptions{ .project_dir = proj.dir_path, .bundle_dir = bundle };
    const sum = try direct_mod.importBundle(arena, opts, &diag);
    try std.testing.expectEqual(@as(usize, 1), sum.cues);
    try std.testing.expectEqual(@as(usize, 2), sum.anchors);
    try std.testing.expectEqual(@as(f64, 0.0), sum.at_sec);
    var loaded = try stage_mod.loadFromFile(arena, proj.stage_path);
    const s = loaded.stage();
    try std.testing.expectEqualStrings("0.4", s.schema_version);
    try std.testing.expectEqual(preset.audio.?.stems.?.len, s.audio.?.stems.?.len);
    try std.testing.expectEqual(@as(f64, 3.0), s.meta.duration_sec);
    // The layer sits exactly over its place on the 1.6 x 0.8 m page.
    const menu = s.objects.?[s.findObjectIndex("menu").?];
    try std.testing.expectApproxEqAbs(@as(f32, 0.125 * 1.6), menu.pose.position[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.125 * 0.8), menu.pose.position[1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), menu.plane_width_m.?, 1e-6);
    var cue_t: ?f64 = null;
    for (s.cues) |cue| {
        if (std.mem.eql(u8, cue.id, "ix.term.press.enter")) cue_t = cue.t_sec;
    }
    try std.testing.expectEqual(@as(?f64, 1.0), cue_t);

    // Importing again replaces the same items.
    const first = try stage_mod.serializeAlloc(arena, s);
    _ = try direct_mod.importBundle(arena, opts, &diag);
    var second = try stage_mod.loadFromFile(arena, proj.stage_path);
    try std.testing.expectEqualStrings(first, try stage_mod.serializeAlloc(arena, second.stage()));

    // The imported names work in a script straight away, through the files written to frames/.
    const script_path = try proj.path(&.{"shots.json"});
    defer allocator.free(script_path);
    try safe_fs.writeFileAtomicNoSymlink(script_path,
        \\{ "shots": [ { "id": "a", "subject": "prompt" }, { "id": "b", "at": "ix.term.press.enter", "cut": true, "subject": "menu" } ] }
    );
    var run = try direct_mod.runDirect(allocator, .{ .project_dir = proj.dir_path, .script_path = script_path, .diag = &diag });
    defer run.deinit();
    var directed = try stage_mod.loadFromFile(arena, proj.stage_path);
    const on_menu = timeline_mod.evaluate(directed.stage(), 1.0, 0, 2.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), on_menu.camera_target[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.05), on_menu.camera_target[2], 1e-5);

    // Paths that leave the bundle and newer versions are refused before anything is written.
    for ([_][2][]const u8{
        .{ "\"term.png\"", "\"../stage.json\"" },
        .{ "\"version\": 2", "\"version\": 3" },
        .{ "0.75, 0.5], \"z_lift_m\"", "0.9, 0.5], \"z_lift_m\"" },
    }) |swap| {
        const broken = try std.mem.replaceOwned(u8, arena, manifest, swap[0], swap[1]);
        try std.testing.expect(!std.mem.eql(u8, broken, manifest));
        try safe_fs.writeFileAtomicNoSymlink(manifest_path, broken);
        try std.testing.expect(std.meta.isError(direct_mod.importBundle(arena, opts, &diag)));
        try std.testing.expect(diag.message().len > 0);
    }
}

test "Wave 2B: inserting a keyframe keeps looks and tracked focus, so nothing pops" {
    const allocator = std.testing.allocator;
    const looks = [_]stage_mod.NamedLook{
        .{ .id = "warm", .exposure_ev = 0.8, .bloom_intensity = 0.7, .aperture_fstop = 2.0, .cyclorama_inner = .{ 0.4, 0.2, 0.1 } },
        .{ .id = "cold", .exposure_ev = -0.5, .subpixel_strength = 0.2, .light_pool_pos = .{ 1.0, 2.0, 3.0 } },
    };
    const card_kfs = [_]stage_mod.ObjectKeyframe{
        .{ .id = "0", .t_sec = 0.0, .pose = .{ .position = .{ 0.2, 0.0, 0.0 } } },
        .{ .id = "1", .t_sec = 4.0, .easing = "linear", .pose = .{ .position = .{ 0.2, 0.0, 0.5 } } },
    };
    const objs = [_]stage_mod.StageObject{
        .{ .id = "page", .states = &W2B_PAGE_STATES },
        .{ .id = "card", .plane_width_m = 0.4, .states = &W2B_CARD_STATES, .keyframes = &card_kfs },
    };
    const cam = stage_mod.CameraPose{ .position = .{ 0.3, 0.4, 2.0 }, .target = .{ 0.0, 0.0, 0.0 } };
    const kfs = [_]stage_mod.Keyframe{
        .{ .id = "a", .t_sec = 0.0, .camera = cam, .look = "warm", .overrides = .{ .focus_object = "card", .focus_point_uv = .{ 0.2, 0.2 } } },
        .{ .id = "b", .t_sec = 2.0, .easing = "linear", .camera = cam, .look = "warm" },
        .{ .id = "c", .t_sec = 4.0, .easing = "linear", .camera = cam, .look = "cold", .overrides = .{ .focus_object = "page" } },
    };
    var s = w2bStage(&objs);
    s.meta.duration_sec = 4.0;
    s.looks = &looks;
    s.keyframes = &kfs;
    s.schema_version = "0.4";

    for ([_]f64{ 1.0, 3.0 }) |t_insert| {
        var proj = try TestProject.init(&s);
        defer proj.deinit();
        var session = try watcher_mod.StageSession.init(allocator, proj.dir_path);
        defer session.deinit();
        const asp = session.plane_aspect;
        const before = timeline_mod.evaluate(&session.current, t_insert, 0, asp);
        var around: [9]timeline_mod.EvaluatedFrame = undefined;
        for (&around, 0..) |*e, i| e.* = timeline_mod.evaluate(&session.current, @as(f64, @floatFromInt(i)) * 0.25, 0, asp);

        const idx = try edit_mod.insertKeyAt(&session, t_insert);
        try std.testing.expectEqualStrings("warm", session.current.keyframes[idx].look.?);
        const after = timeline_mod.evaluate(&session.current, t_insert, 0, asp);
        inline for (@typeInfo(timeline_mod.EvaluatedFrame).@"struct".field_names) |name| {
            const x = @field(before, name);
            const y = @field(after, name);
            switch (@TypeOf(x)) {
                f32 => try std.testing.expectApproxEqAbs(x, y, 1e-5),
                [3]f32 => for (x, y) |p, q| try std.testing.expectApproxEqAbs(p, q, 1e-5),
                else => try std.testing.expectEqual(x, y),
            }
        }
        if (t_insert == 1.0) {
            // Same look on both sides: nothing to override, and focus keeps following the card.
            try std.testing.expect(session.current.keyframes[idx].overrides.?.exposure_ev == null);
            for (around, 0..) |e, i| {
                const now = timeline_mod.evaluate(&session.current, @as(f64, @floatFromInt(i)) * 0.25, 0, asp);
                try std.testing.expectApproxEqAbs(e.focus_distance_m, now.focus_distance_m, 1e-5);
                try std.testing.expectApproxEqAbs(e.exposure_ev, now.exposure_ev, 1e-5);
            }
        }
    }
}

test "Wave 2B: click-to-focus takes the frontmost visible panel and names it" {
    const allocator = std.testing.allocator;
    // The card shows the middle quarter of its image, so its height depends on the crop.
    var objs = [_]stage_mod.StageObject{
        .{ .id = "overlay", .space = "screen", .states = &W2B_CARD_STATES },
        .{ .id = "page", .states = &W2B_PAGE_STATES },
        .{ .id = "card", .plane_width_m = 0.4, .pose = .{ .position = .{ 0.0, 0.0, 0.5 } }, .uv_rect = .{ 0.25, 0.0, 0.75, 1.0 }, .states = &W2B_CARD_STATES },
        .{ .id = "ghost", .plane_width_m = 0.4, .pose = .{ .position = .{ 0.0, 0.0, 0.9 } }, .opacity = 0.0, .states = &W2B_CARD_STATES },
    };
    const cam = stage_mod.CameraPose{ .position = .{ 0.0, 0.0, 2.5 }, .target = .{ 0.0, 0.0, 0.0 } };
    const still = [_]stage_mod.Keyframe{.{ .id = "k", .t_sec = 0.0, .camera = cam }};
    const racked = [_]stage_mod.Keyframe{
        .{ .id = "k", .t_sec = 0.0, .camera = cam, .overrides = .{ .focus_object = "card" } },
        .{ .id = "l", .t_sec = 2.0, .camera = cam, .overrides = .{ .focus_point_uv = .{ 0.1, 0.1 } } },
    };
    var s = w2bStage(&objs);
    s.keyframes = &still;
    s.lens.focus_point_uv = .{ 0.5, 0.5 };

    for ([_]bool{ false, true }) |animated| {
        if (animated) s.keyframes = &racked;
        var proj = try TestProject.init(&s);
        defer proj.deinit();
        const frames = try proj.path(&.{"frames"});
        defer allocator.free(frames);
        try safe_fs.ensureDirPath(frames);
        // 200x100: the crop is 1:1, so the card is 0.4 m tall (0.2 m if the crop were ignored).
        const card_png = try proj.path(&.{ "frames", "card.png" });
        defer allocator.free(card_png);
        const px: [200 * 100 * 4]u8 = @splat(255);
        try kiln.headless.png.writePng(allocator, card_png, 200, 100, &px);

        var session = try watcher_mod.StageSession.init(allocator, proj.dir_path);
        defer session.deinit();
        var vp = vp_bridge.DollyViewport.init(allocator, &session);
        defer vp.deinit();
        const hooks = vp.hooks();

        // 0.15 m above centre at the card's depth: only inside the card because of its crop.
        const half_h: f32 = 2.0 * 12.0 / 85.0;
        const card_uv = [2]f32{ 0.5, 0.5 - 0.5 * 0.15 / half_h };
        try std.testing.expect(hooks.on_input.?(hooks.ctx, .{ .kind = .pointer_down, .uv = card_uv }));
        try std.testing.expectApproxEqAbs(@as(f32, 2.0), vp.focus_spring.target, 1e-4);
        const click = struct {
            fn object(sess: *const watcher_mod.StageSession, anim: bool) ?[]const u8 {
                return if (anim) sess.current.keyframes[0].overrides.?.focus_object else sess.current.lens.focus_object;
            }
            fn uv(sess: *const watcher_mod.StageSession, anim: bool) ?[2]f32 {
                return if (anim) sess.current.keyframes[0].overrides.?.focus_point_uv else sess.current.lens.focus_point_uv;
            }
        };
        try std.testing.expectEqualStrings("card", click.object(&session, animated).?);
        try std.testing.expectApproxEqAbs(@as(f32, 0.125), click.uv(&session, animated).?[1], 1e-3);
        try std.testing.expectEqualStrings("0.4", session.current.schema_version);
        vp.focus_override_active = false;
        try std.testing.expectApproxEqAbs(@as(f32, 2.0), vp.currentEval().focus_distance_m, 1e-4);

        // Beside the card the page takes focus, and the card is no longer named.
        try std.testing.expect(hooks.on_input.?(hooks.ctx, .{ .kind = .pointer_down, .uv = .{ 0.75, 0.5 } }));
        try std.testing.expectApproxEqAbs(@as(f32, 2.5), vp.focus_spring.target, 1e-4);
        try std.testing.expect(click.object(&session, animated) == null);
        vp.focus_override_active = false;
        try std.testing.expectApproxEqAbs(@as(f32, 2.5), vp.currentEval().focus_distance_m, 1e-4);
        if (animated) {
            // The later point was measured on the card and still is.
            try std.testing.expectEqualStrings("card", session.current.keyframes[1].overrides.?.focus_object.?);
        }
        try session.current.validate();
    }
}

test "Wave 2B: Studio preview and audio rides use export's focus on mixed-aspect objects" {
    const allocator = std.testing.allocator;
    const objs = [_]stage_mod.StageObject{
        .{ .id = "page", .states = &W2B_PAGE_STATES },
        .{ .id = "card", .plane_width_m = 0.8, .states = &W2B_CARD_STATES },
    };
    const cam = stage_mod.CameraPose{ .position = .{ 0.0, 1.2, 1.5 }, .target = .{ 0.0, 0.0, 0.0 } };
    const kfs = [_]stage_mod.Keyframe{.{ .id = "k", .t_sec = 0.0, .camera = cam, .overrides = .{ .focus_object = "card", .focus_point_uv = .{ 0.5, 0.0 } } }};
    var s = w2bStage(&objs);
    s.meta.duration_sec = 0.5;
    s.keyframes = &kfs;
    s.cues = &.{};
    s.audio = .{ .stems = &.{.{
        .id = "air",
        .source = .{ .noise = .{} },
        .rides = &.{.{ .param = "gain_db", .from = "lens.focus_distance_m", .in = .{ 0.5, 3.0 }, .out = .{ -12.0, 0.0 } }},
    }} };
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const frames = try proj.path(&.{"frames"});
    defer allocator.free(frames);
    try safe_fs.ensureDirPath(frames);
    const card_png = try proj.path(&.{ "frames", "card.png" });
    defer allocator.free(card_png);
    const px: [50 * 100 * 4]u8 = @splat(255);
    try kiln.headless.png.writePng(allocator, card_png, 50, 100, &px);

    const aspects = [_]f32{ 16.0 / 9.0, 0.5 };
    const exported = timeline_mod.evaluateWithAspects(&s, 0.0, 0, aspects[0], &aspects).focus_distance_m;
    try std.testing.expect(@abs(exported - timeline_mod.evaluate(&s, 0.0, 0, aspects[0]).focus_distance_m) > 0.1);

    var session = try watcher_mod.StageSession.init(allocator, proj.dir_path);
    defer session.deinit();
    var vp = vp_bridge.DollyViewport.init(allocator, &session);
    defer vp.deinit();
    try std.testing.expectEqual(exported, vp.currentEval().focus_distance_m);

    var bounced = try audio_mixer.bounce(allocator, &s, proj.dir_path, aspects[0], null);
    defer bounced.deinit(allocator);
    for (bounced.telemetry.focus_distance_m) |d| try std.testing.expectEqual(exported, d);
}

// === Wave 2A: Capture, Live Layers & Retake tests ===

test "Wave 2A: capture environment and repeatable layers retain CSS selectors" {
    const o = try capture_mod.parseCliArgs(&.{
        "local file.html",      "--storage-state", "auth.json",       "--color-scheme",          "dark",
        "--locale",             "fr-FR",           "--timezone",      "Europe/Paris",            "--transparent",
        "--object",             "main",            "--layer",         "nav:nav > a:first-child", "--layer",
        "item:#btn:0.125:rgba", "--layer",         "tip:.tip:0:crop",
    });
    try std.testing.expectEqualStrings("auth.json", o.storage_state.?);
    try std.testing.expectEqualStrings("dark", o.color_scheme.?);
    try std.testing.expectEqualStrings("fr-FR", o.locale.?);
    try std.testing.expectEqualStrings("Europe/Paris", o.timezone.?);
    try std.testing.expectEqualStrings("main", o.object_id.?);
    try std.testing.expect(o.transparent);
    try std.testing.expectEqual(3, o.layer_count);
    try std.testing.expectEqualStrings("nav > a:first-child", o.layers[0].selector);
    try std.testing.expectEqualStrings("crop", o.layers[0].mode.?);
    try std.testing.expectEqual(@as(f32, 0.06), o.layers[0].z_lift_m);
    try std.testing.expectEqualStrings("rgba", o.layers[1].mode.?);
    try std.testing.expectEqual(@as(f32, 0.125), o.layers[1].z_lift_m);
    try std.testing.expectEqual(@as(f32, 0), o.layers[2].z_lift_m);
    const json = try capture_mod.serializeConfigJson(std.testing.allocator, o, "frames");
    defer std.testing.allocator.free(json);
    for ([_][]const u8{ "auth.json", "Europe/Paris", "#btn", "fr-FR", "dark" }) |word| try std.testing.expect(std.mem.find(u8, json, word) != null);
    try std.testing.expectError(error.InvalidColorScheme, capture_mod.parseCliArgs(&.{ "x", "--color-scheme", "auto" }));
    try std.testing.expectError(error.InvalidCaptureLayerMode, capture_mod.parseCliArgs(&.{ "x", "--layer", "a:#el:0.1:bad" }));
    try std.testing.expectError(error.DuplicateCaptureLayerId, capture_mod.parseCliArgs(&.{ "x", "--layer", "a:#el", "--layer", "a:.other" }));
    try std.testing.expectError(error.EmptyCaptureLayerSelector, capture_mod.parseCliArgs(&.{ "x", "--layer", "a:" }));
    for ([_][]const u8{ "--storage-state", "--color-scheme", "--locale", "--timezone", "--object", "--layer" }) |flag| {
        try std.testing.expectError(error.MissingFlagValue, capture_mod.parseCliArgs(&.{ "x", flag }));
    }
}

test "Wave 2A: card arguments and screen fade preserve the original world plane" {
    const defaults = try capture_mod.parseCardArgs(&.{ "--text", "It's time.", "--out", "title.png" });
    try std.testing.expectEqual(4, defaults.scale);
    try std.testing.expectEqualStrings("#FFFFFF", defaults.color);
    try std.testing.expectEqualStrings("transparent", defaults.bg);
    const o = try capture_mod.parseCardArgs(&.{
        "--text",  "Title", "--subtitle", "Subtitle", "--font",      "Georgia, serif", "--size", "640x360",  "--scale", "3",
        "--color", "#abc",  "--bg",       "#000",     "--font-size", "72.5",           "--out",  "card.png", "--into",  "demo",
        "--id",    "title", "--at",       "3",        "--duration",  "2",
    });
    try std.testing.expectEqualStrings("Georgia, serif", o.font);
    try std.testing.expectEqualStrings("Subtitle", o.subtitle.?);
    try std.testing.expectEqualStrings("demo", o.into.?);
    try std.testing.expectEqual(@as(f64, 72.5), o.font_size);
    try std.testing.expectError(error.InvalidScale, capture_mod.parseCardArgs(&.{ "--text", "t", "--out", "t.png", "--scale", "2" }));
    try std.testing.expectError(error.InvalidDuration, capture_mod.parseCardArgs(&.{ "--text", "t", "--out", "t.png", "--duration", "0" }));
    try std.testing.expectError(error.MissingCardText, capture_mod.parseCardArgs(&.{ "--out", "t.png" }));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var s = stage_mod.makePreset("card", .macro_reveal);
    for (0..2) |_| try capture_mod.mergeCard(arena.allocator(), &s, o, "frames/card-title.png");
    try std.testing.expectEqualStrings("0.4", s.schema_version);
    try std.testing.expectEqual(2, s.objects.?.len);
    try std.testing.expectEqual(2, s.objects.?[0].states.len);
    const card = &s.objects.?[1];
    try std.testing.expectEqual(stage_mod.ObjectSpace.screen, card.effectiveSpace());
    try std.testing.expectEqual([2]u32{ 640, 360 }, card.surface.?.virtual_resolution.?);
    try std.testing.expectEqual(@as(f64, 5), s.meta.duration_sec);
    try std.testing.expect(!timeline_mod.evaluateObject(card, 2.99).isVisible());
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), timeline_mod.evaluateObject(card, 3.125).opacity, 1e-5);
    try std.testing.expectEqual(@as(f32, 1), timeline_mod.evaluateObject(card, 4).opacity);
    try std.testing.expect(!timeline_mod.evaluateObject(card, 5).isVisible());
}

test "Wave 2A: merge replaces the exact clip and keeps unrelated root states, cue prefixes, looks and score" {
    const a = std.testing.allocator;
    var s = stage_mod.makeScoredPreset("clips", .hero_tilt);
    s.schema_version = "0.4";
    s.states = &.{
        .{ .id = "intro", .t_sec = 0, .source = "frames/intro.png" },
        .{ .id = "go", .t_sec = 1, .source = "frames/old.mov" },
        .{ .id = "gone", .t_sec = 3, .source = "frames/other.mov", .in_sec = 1.5, .rate = 2 },
    };
    s.cues = &.{
        .{ .id = "ix.go.click.001", .t_sec = 1, .kind = "marker" },
        .{ .id = "ix_beat.go.1", .t_sec = 1, .kind = "audio_beat" },
        .{ .id = "ix.gone.click.001", .t_sec = 3, .kind = "marker" },
        .{ .id = "ix_beat.gone.1", .t_sec = 3, .kind = "audio_beat" },
        .{ .id = "director", .t_sec = 3, .kind = "state_cut", .expect = .{ .state_id = "gone" } },
    };
    s.looks = &.{.{ .id = "evening", .exposure_ev = 0.5 }};
    s.surface.light_pool_intensity = 0.77;
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const opts = capture_mod.CaptureOptions{ .url = "https://example.invalid", .project_dir = proj.dir_path, .foley = true };
    const caps = [_]capture_mod.CapturedState{.{ .id = "go", .label = "Go", .rel_path = "frames/go.mov", .t_sec = 2, .is_clip = true, .duration_sec = 0.6 }};
    const cues = [_]capture_mod.CapturedCue{.{ .id = "ix.go.click.002", .label = "Go", .action_kind = "click", .clip_id = "go", .t_sec = 2.25 }};
    for (0..2) |_| try capture_mod.syncCapture(a, opts, &caps, &cues, null);
    var loaded = try stage_mod.loadFromFile(a, proj.stage_path);
    defer loaded.deinit();
    const result = loaded.stage();
    try std.testing.expectEqual(3, result.states.len);
    try std.testing.expectEqualStrings("intro", result.states[0].id);
    try std.testing.expectEqualStrings("frames/go.mov", result.states[1].source);
    try std.testing.expectEqual(@as(f64, 1.5), result.states[2].in_sec.?);
    try std.testing.expectEqual(5, result.cues.len);
    for ([_][]const u8{ "ix.gone.click.001", "ix_beat.gone.1", "director", "ix.go.click.002", "ix_beat.go.1" }) |id| {
        for (result.cues) |cue| {
            if (std.mem.eql(u8, id, cue.id)) break;
        } else return error.MissingCue;
    }
    try std.testing.expectEqualDeep(s.keyframes, result.keyframes);
    try std.testing.expectEqualDeep(s.looks, result.looks);
    try std.testing.expectEqual(s.surface.light_pool_intensity, result.surface.light_pool_intensity);
    const stems = s.audio.?.stems.?;
    try std.testing.expectEqualDeep(stems, result.audio.?.stems.?[0..stems.len]);
    try std.testing.expectEqual(stems.len + 1, result.audio.?.stems.?.len);
    try std.testing.expectEqual(1, result.audio.?.stems.?[stems.len].source.hit.at.len);
}

test "Wave 2A: v0.3 objects capture defaults to primary and honors explicit target without writing root states" {
    const a = std.testing.allocator;
    var s = stage_mod.makePreset("objects", .hero_tilt);
    s.schema_version = "0.3";
    s.states = &.{};
    s.objects = &.{
        .{ .id = "main", .states = &.{.{ .id = "hero", .t_sec = 0, .source = "frames/hero.png" }} },
        .{ .id = "side", .states = &.{.{ .id = "side", .t_sec = 1, .source = "frames/side.png" }}, .keyframes = &.{.{ .id = "move", .t_sec = 1, .pose = .{ .position = .{ 1, 2, 3 } } }} },
    };
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    var o = capture_mod.CaptureOptions{ .url = "fixture.html", .project_dir = proj.dir_path, .width = 400, .height = 240, .object_id = "side" };
    const fresh = [_]capture_mod.CapturedState{.{ .id = "new", .label = "New", .t_sec = 0, .rel_path = "frames/new.png" }};
    try capture_mod.syncCapture(a, o, &fresh, &.{}, null);
    var loaded = try stage_mod.loadFromFile(a, proj.stage_path);
    defer loaded.deinit();
    const result = loaded.stage();
    try std.testing.expectEqual(0, result.states.len);
    try std.testing.expectEqualDeep(s.objects.?[0], result.objects.?[0]);
    try std.testing.expectEqualDeep(s.objects.?[1].keyframes, result.objects.?[1].keyframes);
    try std.testing.expectEqualStrings("new", result.objects.?[1].states[0].id);
    try std.testing.expectEqualStrings("side", result.objects.?[1].states[1].id);
    try std.testing.expectEqual([2]u32{ 400, 240 }, result.objects.?[1].surface.?.virtual_resolution.?);
    o.object_id = "unknown";
    try std.testing.expectError(error.UnknownCaptureObject, capture_mod.syncCapture(a, o, &fresh, &.{}, null));
    o.object_id = null;
    try capture_mod.syncCapture(a, o, &fresh, &.{}, null);
    var again = try stage_mod.loadFromFile(a, proj.stage_path);
    defer again.deinit();
    try std.testing.expectEqual(2, again.stage().objects.?[0].states.len);
    try std.testing.expectEqualDeep(result.objects.?[1], again.stage().objects.?[1]);
}

test "Wave 2A: Live Layers use shared crop media, exact geometry, visibility and credential-free recipes" {
    const a = std.testing.allocator;
    var proj = try TestProject.init(null);
    defer proj.deinit();
    const r = [4]f32{ 0.125, 0.25, 0.375, 0.5 };
    const frames = [_]capture_mod.SubjectFrame{
        .{ .frame = 0, .t_sec = 0, .visible = false },
        .{ .frame = 1, .t_sec = 0.5, .visible = true, .bounds = r, .corner_radius_px = 8 },
        .{ .frame = 2, .t_sec = 1, .visible = true, .bounds = .{ 0.25, 0.25, 0.5, 0.5 } },
    };
    const subjects = [_]capture_mod.Subject{
        .{ .id = "a", .selector = "#a", .mode = "crop", .z_lift_m = 0, .frames = &frames, .rel_path = "frames/full.mov" },
        .{ .id = "b", .selector = "#b", .mode = "crop", .frames = &frames, .rel_path = "frames/full.mov" },
        .{ .id = "c", .selector = "#c", .mode = "rgba", .frames = &frames, .rel_path = "frames/c.mov" },
        .{ .id = "title", .selector = "h1", .frames = &frames },
    };
    var caps = [_]capture_mod.CapturedState{.{ .id = "reveal", .label = "Title", .rel_path = "frames/plate.mov", .t_sec = 0, .duration_sec = 2, .is_clip = true, .subjects = &subjects }};
    const o = capture_mod.CaptureOptions{ .url = "file:///fixture.html", .storage_state = "private-auth.json", .project_dir = proj.dir_path, .script_path = "steps.json", .color_scheme = "light", .locale = "en-US", .timezone = "UTC" };
    try capture_mod.syncCapture(a, o, &caps, &.{}, null);
    var loaded = try stage_mod.loadFromFile(a, proj.stage_path);
    defer loaded.deinit();
    const s = loaded.stage();
    try std.testing.expectEqualStrings("0.4", s.schema_version);
    try std.testing.expectEqual(3, s.capture.?.layers.?.len);
    try std.testing.expectEqualStrings("steps.json", s.capture.?.script.?);
    const raw = try stage_mod.serializeAlloc(a, s);
    defer a.free(raw);
    for ([_][]const u8{ "private-auth", "storageState", "storage_state", "cookies" }) |word| try std.testing.expect(std.mem.find(u8, raw, word) == null);
    const objs = s.objects.?;
    try std.testing.expectEqual(4, objs.len);
    try std.testing.expect(objs[0].pose.position[2] < objs[1].pose.position[2]);
    try std.testing.expectEqualStrings("frames/plate.mov", objs[0].states[0].source);
    try std.testing.expectEqualStrings("frames/full.mov", objs[1].states[0].source);
    try std.testing.expectEqualStrings(objs[1].states[0].source, objs[2].states[0].source);
    try std.testing.expectEqualStrings("texture_alpha", objs[3].alpha_mode.?);
    try std.testing.expectEqual([2]u32{ 320, 180 }, objs[1].surface.?.virtual_resolution.?);
    try std.testing.expectEqual(r, objs[1].uv_rect.?);
    try std.testing.expectEqual(@as(f32, 8), objs[1].corner_radius_px.?);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), objs[1].plane_width_m.?, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, -0.4), objs[1].pose.position[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1125), objs[1].pose.position[1], 1e-6);
    try std.testing.expectEqual(@as(f32, 0), objs[1].pose.position[2]);
    try std.testing.expectEqual(@as(f32, 0), timeline_mod.evaluateObject(&objs[1], 0.49).opacity);
    try std.testing.expectEqual(@as(f32, 1), timeline_mod.evaluateObject(&objs[1], 0.5).opacity);
    try std.testing.expectEqual(frames[2].bounds.?, timeline_mod.evaluateObject(&objs[1], 1).uv_rect);
    try std.testing.expectEqual(@as(f32, 0), timeline_mod.evaluateObject(&objs[2], 0.5).pose.position[2]);
    try std.testing.expectApproxEqAbs(@as(f32, 0.06), timeline_mod.evaluateObject(&objs[2], 0.75).pose.position[2], 1e-6);
    try std.testing.expect(timeline_mod.evaluateObject(&objs[1], 2.1).isVisible());
    try std.testing.expectEqual(4, s.anchors.?.len);
    try std.testing.expectEqualStrings("page", s.anchors.?[3].object_id.?);
    try std.testing.expectEqual(r, s.anchors.?[0].uv_bounds);
    var summary = capture_mod.RetakeSummary{};
    defer summary.deinit(a);
    caps[0].subjects = subjects[0..3];
    try capture_mod.syncCapture(a, o, &caps, &.{}, &summary);
    try std.testing.expectEqual(1, summary.missing_selectors.len);
    try std.testing.expectEqualStrings("h1", summary.missing_selectors[0]);
}

test "Wave 2A: retake parses overrides and refuses a stage without a recipe before launching Chrome" {
    const o = try capture_mod.parseRetakeArgs(&.{ "demo", "--url", "next.html", "--clip", "next", "--storage-state", "state.json", "--gpu" });
    try std.testing.expectEqualStrings("demo", o.project_dir);
    try std.testing.expectEqualStrings("next.html", o.url.?);
    try std.testing.expectEqualStrings("next", o.clip_id.?);
    try std.testing.expectEqualStrings("state.json", o.storage_state.?);
    try std.testing.expect(o.use_gpu.?);
    try std.testing.expectError(error.MissingFlagValue, capture_mod.parseRetakeArgs(&.{ "demo", "--clip" }));
    try std.testing.expectError(error.UnknownFlag, capture_mod.parseRetakeArgs(&.{ "demo", "--color" }));
    const stage = stage_mod.makePreset("no capture", .focus_rack);
    var proj = try TestProject.init(&stage);
    defer proj.deinit();
    try std.testing.expectError(error.NoCaptureMetadata, capture_mod.runRetake(std.testing.allocator, .{ .project_dir = proj.dir_path }));
}

// === Wave 3B: Object-driven audio rides & signed velocity (#52) tests ===

fn wave3bStage(rides: []const stage_mod.AudioRide, objects: []const stage_mod.StageObject, stem: *stage_mod.AudioStem) stage_mod.Stage {
    var s = w2bStage(objects);
    s.schema_version = stage_mod.SCHEMA_VERSION_V4;
    s.meta.duration_sec = 1;
    s.meta.resolution = .{ 1920, 1080 };
    s.cues = &.{};
    s.lens = .{ .focal_length_mm = 50, .aperture_fstop = 2, .focus_distance_m = 1, .max_coc_px = 24 };
    s.keyframes = &.{.{ .id = "static", .t_sec = 0, .camera = .{ .position = .{ 0, 0, 1 }, .target = .{ 0, 0, 0 } } }};
    stem.* = .{
        .id = "tone",
        .source = .{ .tone = .{ .wave = "sine", .notes = &.{"A7"}, .attack_sec = 0.01, .release_sec = 0.01 } },
        .rides = rides,
    };
    s.audio = .{ .master = .{ .normalize = false, .fade_out_sec = 0 }, .stems = stem[0..1] };
    return s;
}

fn wave3bEnergy(buf: *const audio_wav.StereoBuffer, start: usize, end: usize) [2]f64 {
    var energy: [2]f64 = .{ 0, 0 };
    for (start..end) |i| {
        const l: f64 = buf.getL(i);
        const r: f64 = buf.getR(i);
        energy[0] += l * l;
        energy[1] += r * r;
    }
    return energy;
}

test "Wave 3B: projected card pans across stereo and bounces identically at 24/30/60 fps" {
    const a = std.testing.allocator;
    const objects = [_]stage_mod.StageObject{
        .{ .id = "page", .states = &W2B_PAGE_STATES },
        .{ .id = "card.front", .states = &W2B_CARD_STATES, .keyframes = &.{
            .{ .id = "left", .t_sec = 0, .pose = .{ .position = .{ -0.8, 0, 0 } } },
            .{ .id = "right", .t_sec = 1, .easing = "linear", .pose = .{ .position = .{ 0.8, 0, 0 } } },
        } },
    };
    var stem: stage_mod.AudioStem = undefined;
    var s = wave3bStage(&.{
        .{ .param = "pan", .from = "object:card.front.screen_x", .in = .{ -1, 1 }, .out = .{ -0.8, 0.8 }, .curve = "lin", .attack_sec = 0.01, .release_sec = 0.01 },
        .{ .param = "gain_db", .from = "camera.velocity_z", .in = .{ -1, 1 }, .out = .{ -9, -3 }, .curve = "lin" },
    }, &objects, &stem);
    // Move the target along the optical axis. Projection stays fixed while distance changes.
    s.keyframes = &.{
        .{ .id = "a", .t_sec = 0, .camera = .{ .position = .{ 0, 0, 1 }, .target = .{ 0, 0, 0 } } },
        .{ .id = "b", .t_sec = 0.5, .easing = "linear", .camera = .{ .position = .{ 0, 0, 1 }, .target = .{ 0, 0, 0.5 } } },
        .{ .id = "c", .t_sec = 1, .easing = "linear", .camera = .{ .position = .{ 0, 0, 1 }, .target = .{ 0, 0, 0 } } },
    };
    s.meta.fps = 24;
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    var loaded = try stage_mod.loadFromFile(a, proj.stage_path);
    defer loaded.deinit();
    var b = try audio_mixer.bounce(a, loaded.stage(), proj.dir_path, 1, null);
    defer b.deinit(a);
    const early = wave3bEnergy(&b.master, 4800, 9600);
    const late = wave3bEnergy(&b.master, 38400, 43200);
    try std.testing.expect(early[0] > 10 * early[1]);
    try std.testing.expect(late[1] > 10 * late[0]);
    const xs = try b.telemetry.series(try audio_mod.RideSource.fromString("object:card.front.screen_x"));
    try std.testing.expectEqual(@as(f32, -1.5), xs[0]);
    try std.testing.expectApproxEqAbs(@as(f32, -0.375), xs[300], 1e-5);
    try std.testing.expectEqual(@as(f32, 1.5), xs[750]);

    const path = try proj.path(&.{"report.json"});
    defer a.free(path);
    try b.report.saveAtomic(a, path);
    const bytes = try proj.tmp.dir.readFileAlloc(std.testing.io, "report.json", a, .limited(65536));
    defer a.free(bytes);
    var parsed = try std.json.parseFromSlice(audio_loud.AudioReport, a, bytes, .{});
    defer parsed.deinit();
    const velocity = parsed.value.telemetry_percentiles.camera_velocity_z;
    try std.testing.expectApproxEqAbs(@as(f32, -1), velocity.min, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1), velocity.max, 0.001);
    const pan = parsed.value.stems[0].rides[0];
    try std.testing.expectEqualStrings("object:card.front.screen_x", pan.from);
    try std.testing.expectEqual(@as(f32, -0.8), pan.min_val);
    try std.testing.expectEqual(@as(f32, 0.8), pan.max_val);
    try std.testing.expectApproxEqAbs(@as(f32, 46.67), pan.pct_clamped, 0.2);
    for ([_]u32{ 30, 60 }) |fps| {
        s.meta.fps = fps;
        var other = try audio_mixer.bounce(a, &s, proj.dir_path, 1, null);
        defer other.deinit(a);
        try std.testing.expectEqual(b.report.master_sha256, other.report.master_sha256);
    }
}

test "Wave 3B: absolute CoC opens a reversed lowpass ride at focus and measures axial depth" {
    const a = std.testing.allocator;
    const objects = [_]stage_mod.StageObject{.{ .id = "card", .states = &W2B_CARD_STATES, .keyframes = &.{
        .{ .id = "near", .t_sec = 0, .pose = .{ .position = .{ 0.2, 0, 0.5 } } },
        .{ .id = "sharp", .t_sec = 0.4, .easing = "hold", .pose = .{ .position = .{ 0.2, 0, 0 } } },
        .{ .id = "far", .t_sec = 0.8, .easing = "hold", .pose = .{ .position = .{ 0.2, 0, -1 } } },
    } }};
    var stem: stage_mod.AudioStem = undefined;
    const s = wave3bStage(&.{
        .{ .param = "lowpass_hz", .from = "object:card.coc", .in = .{ 20, 0 }, .out = .{ 300, 12000 }, .curve = "exp", .attack_sec = 0.01, .release_sec = 0.01 },
        .{ .param = "gain_db", .from = "object:card.distance_m", .in = .{ 0.5, 2 }, .out = .{ -3, -6 }, .curve = "lin" },
    }, &objects, &stem);
    try s.validate();
    var b = try audio_mixer.bounce(a, &s, ".", 1, null);
    defer b.deinit(a);
    const depth = try b.telemetry.series(try audio_mod.RideSource.fromString("object:card.distance_m"));
    try std.testing.expectEqual(@as(f32, 0.5), depth[0]);
    try std.testing.expectEqual(@as(f32, 1), depth[300]);
    try std.testing.expectEqual(@as(f32, 2), depth[600]);
    const coc = try b.telemetry.series(try audio_mod.RideSource.fromString("object:card.coc"));
    try std.testing.expectEqual(@as(f32, 24), coc[0]);
    try std.testing.expectEqual(@as(f32, 0), coc[300]);
    try std.testing.expectApproxEqAbs(@as(f32, 14.80263), coc[600], 1e-4);
    const lp = b.report.stems[0].rides[0];
    try std.testing.expectEqual(@as(f32, 300), lp.min_val);
    try std.testing.expectEqual(@as(f32, 12000), lp.max_val);
    try std.testing.expectApproxEqAbs(@as(f32, 40), lp.pct_clamped, 0.1);
    const blurred = wave3bEnergy(&b.master, 4800, 14400);
    const sharp = wave3bEnergy(&b.master, 24000, 33600);
    try std.testing.expect(sharp[0] > 100 * blurred[0]);
}

test "Wave 3B: signed push and pull stay bounded at hold cuts including the final tick" {
    const a = std.testing.allocator;
    var s = stage_mod.makePreset("velocity", .macro_reveal);
    s.meta.duration_sec = 1;
    s.keyframes = &.{
        .{ .id = "push", .t_sec = 0, .camera = .{ .position = .{ 1, 0, 0 }, .target = .{ 0, 0, 0 } } },
        .{ .id = "end", .t_sec = 0.25, .easing = "linear", .camera = .{ .position = .{ 0.5, 0, 0 }, .target = .{ 0, 0, 0 } } },
        .{ .id = "cut", .t_sec = 0.5, .easing = "hold", .camera = .{ .position = .{ 8, 0, 0 }, .target = .{ 0, 0, 0 } } },
        .{ .id = "pull", .t_sec = 1, .easing = "linear", .camera = .{ .position = .{ 8.5, 0, 0 }, .target = .{ 0, 0, 0 } } },
        .{ .id = "last", .t_sec = 1, .easing = "hold", .camera = .{ .position = .{ 1, 0, 0 }, .target = .{ 0, 0, 0 } } },
    };
    var track = try audio_mod.TelemetryTrack.bake(a, &s, 48_000, 1);
    defer track.deinit(a);
    const v = track.camera_velocity_z;
    try std.testing.expectApproxEqAbs(@as(f32, -2), v[100], 0.001);
    try std.testing.expectEqual(@as(f32, 0), v[374]);
    try std.testing.expectApproxEqAbs(@as(f32, 1), v[375], 0.001);
    try std.testing.expectEqual(@as(f32, 0), v[750]);
    for (v) |speed| try std.testing.expect(speed >= -2.001 and speed <= 1.001);
}

test "Wave 3B: reject missing object IDs and malformed ride sources" {
    const objects = [_]stage_mod.StageObject{.{ .id = "card", .states = &W2B_CARD_STATES }};
    var stem: stage_mod.AudioStem = undefined;
    var rides = [_]stage_mod.AudioRide{.{ .param = "pan", .from = "object:missing.screen_x", .in = .{ -1, 1 }, .out = .{ -1, 1 } }};
    const s = wave3bStage(&rides, &objects, &stem);
    try std.testing.expectError(error.UnknownRideObject, s.validate());
    for ([_][]const u8{ "object:.coc", "object:card", "object:card.blur", "object:card.screen_x.extra", "camera.approach_speed" }) |bad| {
        rides[0].from = bad;
        try std.testing.expectError(error.InvalidRideSource, s.validate());
    }
}

// === Wave 3D: Capture redaction masks & wait_for timeout tests ===

test "Wave 3D: repeatable capture masks preserve CSS attributes and accept only opaque hex colors" {
    const opts = try capture_mod.parseCliArgs(&.{
        "local.html", "--mask", "input[name=email]", "--mask", "[data-id='a=b'] > span:first-child=#AbC123", "--mask", "#card=#abc",
    });
    try std.testing.expectEqual(3, opts.mask_count);
    try std.testing.expectEqualStrings("input[name=email]", opts.masks[0].selector);
    try std.testing.expectEqualStrings("#12141a", opts.masks[0].color);
    try std.testing.expect(opts.masks[0].required);
    try std.testing.expectEqualStrings("[data-id='a=b'] > span:first-child", opts.masks[1].selector);
    try std.testing.expectEqualStrings("#AbC123", opts.masks[1].color);
    try std.testing.expectEqualStrings("#abc", opts.masks[2].color);
    try std.testing.expectError(error.MissingFlagValue, capture_mod.parseCliArgs(&.{ "x", "--mask" }));
    try std.testing.expectError(error.MissingFlagValue, capture_mod.parseCliArgs(&.{ "x", "--mask", "--gpu" }));
    try std.testing.expectError(error.EmptyMaskSelector, capture_mod.parseCliArgs(&.{ "x", "--mask", "=#abc" }));
    for ([_][]const u8{ "#x=#1234", "#x=#ff000000", "#x=#GGG" }) |bad| {
        try std.testing.expectError(error.InvalidMaskColor, capture_mod.parseCliArgs(&.{ "x", "--mask", bad }));
    }
}

test "Wave 3D: script and CLI masks reach the same capture including optional rounded masks" {
    const a = std.testing.allocator;
    var proj = try TestProject.init(null);
    defer proj.deinit();
    const script = try proj.path(&.{"capture.json"});
    defer a.free(script);
    try stage_mod.writeBytesAtomic(script,
        \\{"masks":[".email",{"selector":"#card","required":false,"color":"#999","radius_px":3.5}],"steps":[{"action":"screenshot"}]}
    );
    const opts = try capture_mod.parseCliArgs(&.{ "local.html", "--script", script, "--mask", "input" });
    const config = try capture_mod.serializeConfigJson(a, opts, "frames");
    defer a.free(config);
    var parsed = try std.json.parseFromSlice(struct { masks: []const capture_mod.CaptureMask }, a, config, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const masks = parsed.value.masks;
    try std.testing.expectEqual(3, masks.len);
    try std.testing.expectEqualStrings(".email", masks[0].selector);
    try std.testing.expect(masks[0].required and masks[0].radius_px == null);
    try std.testing.expectEqualStrings("#999", masks[1].color);
    try std.testing.expectEqual(3.5, masks[1].radius_px.?);
    try std.testing.expect(!masks[1].required);
    try std.testing.expectEqualStrings("input", masks[2].selector);
}

test "Wave 3D: reject malformed script redactions before launching the browser" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(0, (try capture_mod.parseScriptMasks(a, "{}")).len);
    try std.testing.expectError(error.InvalidCaptureMasks, capture_mod.parseScriptMasks(a, "{\"masks\":null}"));
    try std.testing.expectError(error.InvalidCaptureMasks, capture_mod.parseScriptMasks(a, "{\"masks\":\".private\"}"));
    try std.testing.expectError(error.EmptyMaskSelector, capture_mod.parseScriptMasks(a, "{\"masks\":[\"  \"]}"));
    for ([_][]const u8{ "null", "{}", "{\"selector\":1}", "{\"selector\":[65]}", "{\"selector\":\"x\",\"required\":\"false\"}" }) |bad| {
        const doc = try std.fmt.allocPrint(a, "{{\"masks\":[{s}]}}", .{bad});
        try std.testing.expectError(error.InvalidCaptureMask, capture_mod.parseScriptMasks(a, doc));
    }
    try std.testing.expectError(error.InvalidMaskColor, capture_mod.parseScriptMasks(a,
        \\{"masks":[{"selector":"input","color":"transparent"}]}
    ));
    for ([_][]const u8{ "-1", "\"2\"", "1e999", "null" }) |bad| {
        const doc = try std.fmt.allocPrint(a, "{{\"masks\":[{{\"selector\":\"x\",\"radius_px\":{s}}}]}}", .{bad});
        try std.testing.expectError(error.InvalidMaskRadius, capture_mod.parseScriptMasks(a, doc));
    }
}

test "Wave 3D: CLI redactions cannot be lost on a later retake" {
    const a = std.testing.allocator;
    var proj = try TestProject.init(null);
    defer proj.deinit();
    var opts = try capture_mod.parseCliArgs(&.{ "https://example.org", "--dir", proj.dir_path, "--mask", "#secret" });
    const states = [_]capture_mod.CapturedState{.{ .id = "a", .label = "Page", .rel_path = "frames/a.png", .t_sec = 0 }};
    opts.mask_count = 0;
    try capture_mod.syncCapture(a, opts, &states, &.{}, null);
    opts.mask_count = 1;
    try capture_mod.syncCapture(a, opts, &states, &.{}, null);
    try std.testing.expectError(error.NoCaptureMetadata, capture_mod.runRetake(a, .{ .project_dir = proj.dir_path }));
}

// === Wave 2D: Cinematography wins, doctor/validate & domain focus parity tests ===

const diagnostics = @import("project/diagnostics.zig");
const audio_sources = @import("audio/sources.zig");

/// Average of one 8-bit channel over a `2r`-wide square in a 320 px wide RGBA frame.
fn w2dMean(px: []const u8, cx: usize, cy: usize, r: usize, channel: usize) f64 {
    var sum: f64 = 0.0;
    for (cy - r..cy + r) |y| {
        for (cx - r..cx + r) |x| sum += @floatFromInt(px[(y * 320 + x) * 4 + channel]);
    }
    return sum / @as(f64, @floatFromInt(4 * r * r));
}

test "Wave 2D: object exposure dims or blooms one panel and leaves its glass and neighbours alone" {
    const allocator = std.testing.allocator;
    var egl = try initEglOrSkip();
    defer egl.deinit();
    const caps = gl_mod.GlCaps.queryLive();
    var pipeline = try pipe_mod.Pipeline.init(caps, 320, 180);
    defer pipeline.deinit();

    var proj = try TestProject.init(null);
    defer proj.deinit();
    const frames_dir = try proj.path(&.{"frames"});
    defer allocator.free(frames_dir);
    try safe_fs.ensureDirPath(frames_dir);
    const page_path = try proj.path(&.{ "frames", "page.png" });
    defer allocator.free(page_path);
    try writeSolidTestPng(allocator, page_path, 64, 36, .{ 90, 90, 90, 255 });
    const card_path = try proj.path(&.{ "frames", "card.png" });
    defer allocator.free(card_path);
    try writeSolidTestPng(allocator, card_path, 64, 64, .{ 170, 170, 170, 255 });

    const st_page = [_]stage_mod.UiState{.{ .id = "p", .t_sec = 0.0, .source = "frames/page.png" }};
    const st_card = [_]stage_mod.UiState{.{ .id = "c", .t_sec = 0.0, .source = "frames/card.png" }};
    var objs = [_]stage_mod.StageObject{
        .{ .id = "page", .plane_width_m = 3.0, .states = &st_page },
        .{ .id = "card", .plane_width_m = 0.3, .pose = .{ .position = .{ 0.0, 0.0, 0.05 } }, .bezel_mm = 0.0, .states = &st_card },
    };
    var s = flatTestStage("object-ev", &FLAT_TEST_CAMERA);
    s.film.bloom_intensity = 0.8;
    s.lens.max_coc_px = 0.0;
    s.objects = &objs;
    try s.validate();
    var media = try video_source.SceneMediaSet.init(allocator, proj.dir_path, &s, caps, false);
    defer media.deinit(true);
    const eval = timeline_mod.evaluate(&s, 0.0, 0, media.planeAspect());

    const Shot = struct {
        fn take(p: *pipe_mod.Pipeline, st: *const stage_mod.Stage, ev: *const timeline_mod.EvaluatedFrame, m: *const video_source.SceneMediaSet, out: []u8) [32]u8 {
            p.readbackRgba8(p.renderScene(st, ev, m, .film, .{ .dof_taps = 16 }, false).fbo, out);
            return p.computeSceneOpticalHashes(st, ev, m, .film, .{ .dof_taps = 16 }, false).pass13;
        }
    };
    const plain = try allocator.alloc(u8, 320 * 180 * 4);
    defer allocator.free(plain);
    const shot = try allocator.alloc(u8, 320 * 180 * 4);
    defer allocator.free(shot);
    const h_plain = Shot.take(&pipeline, &s, &eval, &media, plain);

    // 0 EV is the same frame as no value at all.
    objs[1].exposure_ev = 0.0;
    pipeline.invalidateHeldCache();
    try std.testing.expectEqualSlices(u8, &h_plain, &Shot.take(&pipeline, &s, &eval, &media, shot));
    try std.testing.expectEqualSlices(u8, plain, shot);

    // The card covers about +/-28 px around the centre, so 42 px out is page lit only by bloom.
    const cx = 160;
    const cy = 90;
    const beside = cx + 42;
    objs[1].exposure_ev = 4.0;
    const h_hot = Shot.take(&pipeline, &s, &eval, &media, shot);
    try std.testing.expect(!std.mem.eql(u8, &h_plain, &h_hot));
    try std.testing.expect(w2dMean(shot, cx, cy, 6, 1) > w2dMean(plain, cx, cy, 6, 1) + 40.0);
    try std.testing.expect(w2dMean(shot, beside, cy, 3, 1) > w2dMean(plain, beside, cy, 3, 1) + 4.0);

    // Dimming the page darkens only the page: the card's own light doesn't change.
    objs[1].exposure_ev = null;
    objs[0].exposure_ev = -3.0;
    _ = Shot.take(&pipeline, &s, &eval, &media, shot);
    try std.testing.expect(w2dMean(shot, 40, cy, 6, 1) < 0.6 * w2dMean(plain, 40, cy, 6, 1));
    try std.testing.expectApproxEqAbs(w2dMean(plain, cx, cy, 6, 1), w2dMean(shot, cx, cy, 6, 1), 3.0);

    // A blacked-out panel still shows the light pool on its glass.
    objs[0].exposure_ev = -8.0;
    s.surface.light_pool_pos = .{ 0.0, 0.0, 1.0 };
    s.surface.light_pool_intensity = 4.0;
    const lit_eval = timeline_mod.evaluate(&s, 0.0, 0, media.planeAspect());
    _ = Shot.take(&pipeline, &s, &lit_eval, &media, shot);
    const sheen = w2dMean(shot, 100, cy, 6, 1);
    s.surface.light_pool_intensity = 0.0;
    const unlit_eval = timeline_mod.evaluate(&s, 0.0, 0, media.planeAspect());
    _ = Shot.take(&pipeline, &s, &unlit_eval, &media, shot);
    try std.testing.expect(sheen > w2dMean(shot, 100, cy, 6, 1) + 5.0);
    try std.testing.expectEqual(@as(gl_mod.c.GLenum, gl_mod.c.GL_NO_ERROR), gl_mod.c.glGetError());
}

test "Wave 2D: object exposure animates with fallbacks, round-trips, and misses the segment cache" {
    const allocator = std.testing.allocator;
    const kfs = [_]stage_mod.ObjectKeyframe{
        .{ .id = "a", .t_sec = 0.0, .pose = .{} },
        .{ .id = "b", .t_sec = 1.0, .easing = "linear", .pose = .{ .exposure_ev = 3.0 } },
    };
    var obj = stage_mod.StageObject{ .id = "o", .exposure_ev = -2.0, .keyframes = &kfs, .states = &.{.{ .id = "s", .t_sec = 0.0, .source = "frames/a.png" }} };
    try std.testing.expectEqual(@as(f32, -2.0), timeline_mod.evaluateObject(&obj, 0.0).exposure_ev);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), timeline_mod.evaluateObject(&obj, 0.5).exposure_ev, 1e-6);
    obj.pose.exposure_ev = 1.0;
    try std.testing.expectEqual(@as(f32, 1.0), timeline_mod.evaluateObject(&obj, 0.0).exposure_ev);

    var objs = [_]stage_mod.StageObject{obj};
    var s = flatTestStage("ev", &FLAT_TEST_CAMERA);
    s.schema_version = "0.4";
    s.meta.duration_sec = 0.2;
    s.objects = &objs;
    for ([_]f32{ 8.1, -8.1 }) |bad| {
        objs[0].exposure_ev = bad;
        try std.testing.expectError(error.InvalidObjectExposure, s.validate());
    }
    objs[0].exposure_ev = std.math.nan(f32);
    try std.testing.expectError(error.NonFiniteParameter, s.validate());
    objs[0].exposure_ev = null;
    objs[0].pose.exposure_ev = -8.0;
    const bytes = try stage_mod.serializeAlloc(allocator, &s);
    defer allocator.free(bytes);
    var loaded = try stage_mod.loadFromSlice(allocator, bytes);
    defer loaded.deinit();
    const back = &loaded.stage().objects.?[0];
    try std.testing.expect(back.exposure_ev == null and back.pose.exposure_ev.? == -8.0);
    try std.testing.expectEqual(@as(f32, 3.0), back.keyframes[1].pose.exposure_ev.?);

    {
        var probe = try initEglOrSkip();
        probe.deinit();
    }
    var proj = try TestProject.init(null);
    defer proj.deinit();
    const frames_dir = try proj.path(&.{"frames"});
    defer allocator.free(frames_dir);
    try safe_fs.ensureDirPath(frames_dir);
    const png = try proj.path(&.{ "frames", "a.png" });
    defer allocator.free(png);
    try writeSolidTestPng(allocator, png, 64, 36, .{ 128, 128, 128, 255 });
    const out_mp4 = try proj.path(&.{ "out", "film.mp4" });
    defer allocator.free(out_mp4);
    objs[0].keyframes = &.{};
    const expected = [_]struct { ev: f32, cached: u64 }{ .{ .ev = 0.0, .cached = 0 }, .{ .ev = 0.0, .cached = 1 }, .{ .ev = -2.0, .cached = 0 } };
    for (expected) |e| {
        objs[0].pose.exposure_ev = e.ev;
        try stage_mod.saveAtomic(allocator, proj.stage_path, &s);
        const r = render_4k.run(allocator, .{ .project_dir = proj.dir_path, .out_path = out_mp4, .width = 320, .height = 180, .dof_taps = 16, .codec = .h264, .use_cache = true }) catch |err| return skipIfToolMissing(err);
        try std.testing.expectEqual(e.cached, r.segments_cached);
    }
}

test "Wave 2D: arc keyframes orbit at constant radius where a straight move dips inward" {
    const H = struct {
        fn radius(ev: timeline_mod.EvaluatedFrame) f32 {
            const d = cam_mod.sub(ev.camera_pos, ev.camera_target);
            return @sqrt(cam_mod.dot(d, d));
        }
    };
    // A quarter turn at 0.5 m above a target that itself drifts sideways.
    var kfs = [_]stage_mod.Keyframe{
        .{ .id = "a", .t_sec = 0.0, .camera = .{ .position = .{ 0.0, 0.5, 2.0 }, .target = .{ 0.0, 0.0, 0.0 } } },
        .{ .id = "b", .t_sec = 2.0, .easing = "linear", .camera = .{ .position = .{ 3.0, 0.5, 0.0 }, .target = .{ 1.0, 0.0, 0.0 } } },
    };
    var s = flatTestStage("arc", &kfs);
    s.meta.duration_sec = 2.0;
    const r: f32 = @sqrt(4.25);
    const chord = timeline_mod.evaluate(&s, 1.0, 0, 1.6);
    try std.testing.expect(H.radius(chord) < 0.75 * r);
    // `false` is the same straight move, bit for bit.
    kfs[1].camera.arc = false;
    try std.testing.expectEqual(chord, timeline_mod.evaluate(&s, 1.0, 0, 1.6));

    kfs[1].camera.arc = true;
    for (0..41) |i| {
        const ev = timeline_mod.evaluate(&s, @as(f64, @floatFromInt(i)) * 0.05, 0, 1.6);
        try std.testing.expectApproxEqAbs(r, H.radius(ev), 1e-5);
        try std.testing.expectApproxEqAbs(@as(f32, 0.5), ev.camera_pos[1], 1e-5);
    }
    const mid = timeline_mod.evaluate(&s, 1.0, 0, 1.6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5) + @sqrt(2.0), mid.camera_pos[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, @sqrt(2.0)), mid.camera_pos[2], 1e-5);
    try std.testing.expectEqual(kfs[0].camera.position, timeline_mod.evaluate(&s, 0.0, 0, 1.6).camera_pos);
    try std.testing.expectEqual(kfs[1].camera.position, timeline_mod.evaluate(&s, 2.0, 0, 1.6).camera_pos);

    // Across the back (170 to -170 degrees) it takes the short way, staying behind the target.
    const a = 170.0 * std.math.pi / 180.0;
    kfs[0].camera = .{ .position = .{ @sin(a), 0.0, @cos(a) }, .target = .{ 0.0, 0.0, 0.0 } };
    kfs[1].camera = .{ .position = .{ -@sin(a), 0.0, @cos(a) }, .target = .{ 0.0, 0.0, 0.0 }, .arc = true };
    const back = timeline_mod.evaluate(&s, 1.0, 0, 1.6).camera_pos;
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), back[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), back[2], 1e-5);

    // A half-turn always passes the same side, even when -0.0 flips the sign of the angle.
    for ([_]f32{ 0.0, -0.0 }) |x| {
        kfs[0].camera.position = .{ 0.0, 0.0, 2.0 };
        kfs[1].camera.position = .{ x, 0.0, -2.0 };
        try std.testing.expectApproxEqAbs(@as(f32, 2.0), timeline_mod.evaluate(&s, 1.0, 0, 1.6).camera_pos[0], 1e-5);
    }

    // Straight overhead has no azimuth, and a hold is still a cut.
    kfs[0].camera.position = .{ 0.0, 2.0, 0.0 };
    kfs[1].camera.position = .{ 2.0, 0.0, 0.0 };
    const down = timeline_mod.evaluate(&s, 1.0, 0, 1.6).camera_pos;
    try std.testing.expectApproxEqAbs(@as(f32, @sqrt(2.0)), down[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), down[2], 1e-5);
    kfs[1].easing = "hold";
    try std.testing.expectEqual(kfs[0].camera.position, timeline_mod.evaluate(&s, 1.0, 0, 1.6).camera_pos);
}

test "Wave 2D: sync_ms puts a riser's peak on its cue and keeps reported hit times there" {
    const allocator = std.testing.allocator;
    var proj = try TestProject.init(null);
    defer proj.deinit();
    const wav_path = try proj.path(&.{"riser.wav"});
    defer allocator.free(wav_path);
    const riser_len = 14400; // 300 ms, loudest on its last sample
    {
        var riser = try audio_wav.StereoBuffer.initZero(allocator, riser_len);
        defer riser.deinit(allocator);
        for (0..riser_len) |i| {
            const v = @as(f32, @floatFromInt(i + 1)) / riser_len;
            riser.set(i, v, v);
        }
        try audio_wav.writeWavF32(allocator, wav_path, &riser);
    }
    var s = stage_mod.makePreset("sync", .macro_reveal);
    s.meta.duration_sec = 2.0;
    s.cues = &.{.{ .id = "drop", .t_sec = 1.0, .kind = "audio_beat" }};
    const H = struct {
        fn render(st: *const stage_mod.Stage, dir: []const u8, hit: stage_mod.HitSource) !audio_sources.RenderedSource {
            const stem = stage_mod.AudioStem{ .id = "riser", .source = .{ .hit = hit } };
            return audio_sources.renderSource(std.testing.allocator, st, dir, &stem, 96_000, false);
        }
        fn peak(buf: *const audio_wav.StereoBuffer) usize {
            var best: usize = 0;
            for (0..buf.frames) |i| {
                if (@abs(buf.getL(i)) > @abs(buf.getL(best))) best = i;
            }
            return best;
        }
    };
    const riser = stage_mod.HitSource{ .at = &.{"cue:drop"}, .wav_path = "riser.wav" };
    for ([_]?stage_mod.HitVariation{ null, .{ .gain_db = 1.0 } }) |variation| {
        var hit = riser;
        hit.variation = variation;
        var late = try H.render(&s, proj.dir_path, hit);
        defer late.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 48_000 + riser_len - 1), H.peak(&late.buf));
        hit.sync_ms = 300.0;
        var synced = try H.render(&s, proj.dir_path, hit);
        defer synced.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 48_000 - 1), H.peak(&synced.buf));
        try std.testing.expectEqualSlices(f64, &.{1.0}, synced.hit_times_sec);
    }

    // Built-in voices: 0 ms changes nothing, and a shift moves the same samples.
    const tick = stage_mod.HitSource{ .at = &.{"cue:drop"}, .voice = "tick" };
    var base = try H.render(&s, ".", tick);
    defer base.deinit(allocator);
    var tick0 = tick;
    tick0.sync_ms = 0.0;
    var zero = try H.render(&s, ".", tick0);
    defer zero.deinit(allocator);
    try std.testing.expectEqualSlices(f32, base.buf.samples, zero.buf.samples);
    tick0.sync_ms = 100.0;
    var early = try H.render(&s, ".", tick0);
    defer early.deinit(allocator);
    try std.testing.expectEqualSlices(f32, base.buf.samples[48_000 * 2 ..][0..4096], early.buf.samples[43_200 * 2 ..][0..4096]);

    // A cue sooner than the lead starts the sound with the film.
    s.cues = &.{.{ .id = "drop", .t_sec = 0.05, .kind = "audio_beat" }};
    var clamped = try H.render(&s, ".", tick0);
    defer clamped.deinit(allocator);
    try std.testing.expectEqualSlices(f32, base.buf.samples[48_000 * 2 ..][0..4096], clamped.buf.samples[0..4096]);
    try std.testing.expectEqualSlices(f64, &.{0.05}, clamped.hit_times_sec);
}

test "Wave 2D: end_notes glide evenly in pitch, deterministically, and reject bad targets" {
    const allocator = std.testing.allocator;
    var s = stage_mod.makePreset("glide", .macro_reveal);
    s.meta.duration_sec = 2.0;
    s.cues = &.{};
    const H = struct {
        fn render(st: *const stage_mod.Stage, tone: stage_mod.ToneSource) !audio_sources.RenderedSource {
            const stem = stage_mod.AudioStem{ .id = "riser", .source = .{ .tone = tone } };
            return audio_sources.renderSource(std.testing.allocator, st, ".", &stem, 96_000, false);
        }
        /// Frequency over 100 ms around `t`, from upward zero crossings.
        fn hz(buf: *const audio_wav.StereoBuffer, t: f64) f64 {
            const mid: usize = @intFromFloat(t * 48_000.0);
            var first: ?usize = null;
            var last: usize = 0;
            var n: usize = 0;
            for (mid - 2400..mid + 2400) |i| {
                if (buf.getL(i) < 0.0 and buf.getL(i + 1) >= 0.0) {
                    if (first == null) first = i else n += 1;
                    last = i;
                }
            }
            return @as(f64, @floatFromInt(n)) * 48_000.0 / @as(f64, @floatFromInt(last - first.?));
        }
    };
    const flat = stage_mod.ToneSource{ .wave = "sine", .notes = &.{"C3"}, .detune_cents = 0.0, .attack_sec = 0.01, .release_sec = 0.01 };
    var rise = flat;
    rise.end_notes = &.{"C5"};
    var up = try H.render(&s, rise);
    defer up.deinit(allocator);
    // Two octaves in two seconds: one octave up at the middle (a linear sweep would be at 327 Hz).
    try std.testing.expectApproxEqRel(@as(f64, 130.81), H.hz(&up.buf, 0.06), 0.08);
    try std.testing.expectApproxEqRel(@as(f64, 261.63), H.hz(&up.buf, 1.0), 0.02);
    try std.testing.expectApproxEqRel(@as(f64, 523.25), H.hz(&up.buf, 1.94), 0.08);

    var again = try H.render(&s, rise);
    defer again.deinit(allocator);
    try std.testing.expectEqualSlices(f32, up.buf.samples, again.buf.samples);

    // Gliding to the same note is the plain tone.
    var still = flat;
    still.end_notes = still.notes;
    var a = try H.render(&s, flat);
    defer a.deinit(allocator);
    var b = try H.render(&s, still);
    defer b.deinit(allocator);
    try std.testing.expectEqualSlices(f32, a.buf.samples, b.buf.samples);

    const Case = struct { ends: []const []const u8, err: ?anyerror };
    for ([_]Case{
        .{ .ends = &.{"Bb-1"}, .err = null },
        .{ .ends = &.{"g9"}, .err = null },
        .{ .ends = &.{}, .err = error.EndNotesLengthMismatch },
        .{ .ends = &.{ "C4", "E4" }, .err = error.EndNotesLengthMismatch },
        .{ .ends = &.{"H2"}, .err = error.InvalidNote },
        .{ .ends = &.{"C"}, .err = error.InvalidNote },
        .{ .ends = &.{"Cb-1"}, .err = error.InvalidNote },
        .{ .ends = &.{"A9"}, .err = error.InvalidNote },
    }) |c| {
        var tone = flat;
        tone.end_notes = c.ends;
        s.audio = .{ .stems = &.{.{ .id = "t", .source = .{ .tone = tone } }} };
        if (c.err) |e| try std.testing.expectError(e, s.validate()) else try s.validate();
    }
    for ([_]f32{ -1.0, 1501.0 }) |ms| {
        s.audio = .{ .stems = &.{.{ .id = "h", .source = .{ .hit = .{ .sync_ms = ms } } }} };
        try std.testing.expectError(error.InvalidHitSync, s.validate());
    }
}

test "Wave 2D: MCP click_to_focus names a lifted object and an explicit distance releases it" {
    const allocator = std.testing.allocator;
    const objs = [_]stage_mod.StageObject{
        .{ .id = "overlay", .space = "screen", .states = &W2B_CARD_STATES },
        .{ .id = "page", .states = &W2B_PAGE_STATES },
        .{ .id = "card", .plane_width_m = 0.4, .pose = .{ .position = .{ 0.0, 0.0, 0.5 } }, .states = &W2B_CARD_STATES },
        .{ .id = "ghost", .plane_width_m = 0.4, .pose = .{ .position = .{ 0.0, 0.0, 0.9 } }, .opacity = 0.0, .states = &W2B_CARD_STATES },
    };
    const cam = stage_mod.CameraPose{ .position = .{ 0.0, 0.0, 2.5 }, .target = .{ 0.0, 0.0, 0.0 } };
    const kfs = [_]stage_mod.Keyframe{.{ .id = "k", .t_sec = 0.0, .camera = cam, .overrides = .{ .focus_distance_m = 9.0 } }};
    var s = w2bStage(&objs);
    s.keyframes = &kfs;
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const frames = try proj.path(&.{"frames"});
    defer allocator.free(frames);
    try safe_fs.ensureDirPath(frames);
    // A 1:2 portrait card is 0.8 m tall. Measured with the page's aspect it would be 0.225 m.
    const card_png = try proj.path(&.{ "frames", "card.png" });
    defer allocator.free(card_png);
    try writeSolidTestPng(allocator, card_png, 50, 100, .{ 255, 255, 255, 255 });

    var srv = try mcp_server.McpServer.initWithOptions(allocator, proj.dir_path, .{ .attach_mode = .headless });
    defer srv.deinit();
    const cur = &srv.session.current;

    // 0.2 m above centre at the card's depth, which is only on the card because it is portrait.
    const v = 0.5 - 0.5 * 0.2 / (2.0 * 12.0 / 85.0);
    const click = try std.fmt.allocPrint(allocator, "{{\"action\":\"click_to_focus\",\"uv\":[0.5,{d}]}}", .{v});
    defer allocator.free(click);
    try wave2Act(&srv, click, null);
    try std.testing.expectEqualStrings("card", cur.lens.focus_object.?);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), cur.lens.focus_point_uv.?[1], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), cur.lens.focus_distance_m, 1e-4);
    try std.testing.expect(cur.keyframes[0].overrides.?.focus_distance_m == null);
    try std.testing.expectEqualStrings("0.4", cur.schema_version);
    {
        var snap = try wsmCallTool(&srv, "snapshot", "{}");
        defer snap.deinit();
        var p = try wsmParse(snap.text);
        defer p.deinit();
        try std.testing.expectApproxEqAbs(@as(f64, 2.0), try jsonFloat(p.value.object.get("telemetry").?.object.get("focus_distance_m").?), 1e-4);
    }

    // An explicit distance wins outright, including over a keyframe that racks to the card.
    try wave2Act(&srv,
        \\{"action":"upsert_keyframe","id":"k","focus_object":"card"}
    , null);
    try wave2Act(&srv,
        \\{"action":"set_param","param":"lens.focus_distance_m","value":1.25,"apply_to_keyframes":true}
    , null);
    try std.testing.expect(cur.lens.focus_object == null and cur.lens.focus_point_uv == null);
    try std.testing.expect(cur.keyframes[0].overrides.?.focus_object == null);
    try std.testing.expectEqual(@as(f32, 1.25), agent_domain.evalAt(&srv.session, 0.0).focus_distance_m);

    // The page is the default target, so clicking it clears the name like Studio does.
    try wave2Act(&srv, click, null);
    try std.testing.expect(cur.lens.focus_object != null);
    try wave2Act(&srv,
        \\{"action":"click_to_focus","uv":[0.75,0.5]}
    , null);
    try std.testing.expect(cur.lens.focus_object == null and cur.lens.focus_point_uv != null);
    try std.testing.expectApproxEqAbs(@as(f32, 2.5), agent_domain.evalAt(&srv.session, 0.0).focus_distance_m, 1e-4);

    // The new fields are editable, and a later patch of something else keeps them.
    try wave2Act(&srv,
        \\{"action":"upsert_object","id":"card","exposure_ev":1.5}
    , null);
    try wave2Act(&srv,
        \\{"action":"upsert_object_keyframe","object_id":"card","id":"dim","t_sec":1,"exposure_ev":-4}
    , null);
    try wave2Act(&srv,
        \\{"action":"upsert_object","id":"card","exposure_ev":9}
    , "InvalidObjectExposure");
    try std.testing.expectEqual(@as(f32, 1.5), cur.objects.?[2].exposure_ev.?);
    try std.testing.expectEqual(@as(f32, -4.0), cur.objects.?[2].keyframes[0].pose.exposure_ev.?);
    try wave2Act(&srv,
        \\{"action":"upsert_object","id":"card","exposure_ev":null}
    , null);
    try std.testing.expect(cur.objects.?[2].exposure_ev == null);
    try wave2Act(&srv,
        \\{"action":"upsert_keyframe","id":"k","arc":true}
    , null);
    try wave2Act(&srv,
        \\{"action":"upsert_keyframe","id":"k","roll_deg":2}
    , null);
    try std.testing.expectEqual(@as(?bool, true), cur.keyframes[0].camera.arc);
    try wave2Act(&srv,
        \\{"action":"upsert_keyframe","id":"k","arc":false}
    , null);
    try std.testing.expect(cur.keyframes[0].camera.arc == null);
}

const W2dReport = struct {
    parsed: std.json.Parsed(std.json.Value),
    ok: bool,

    fn run(dir: []const u8, strict: bool) !W2dReport {
        const allocator = std.testing.allocator;
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        const ok = try diagnostics.runValidate(allocator, dir, .{ .strict = strict, .json = true }, &out.writer);
        var parsed = try wsmParse(out.written());
        errdefer parsed.deinit();
        try std.testing.expectEqual(ok, parsed.value.object.get("ok").?.bool);
        return .{ .parsed = parsed, .ok = ok };
    }

    /// Asserts exactly these findings, in order, as `severity code path`.
    fn expect(self: *const W2dReport, want: []const []const u8) !void {
        const items = self.parsed.value.object.get("diagnostics").?.array.items;
        var buf: [256]u8 = undefined;
        for (want, 0..) |w, i| {
            if (i >= items.len) return error.MissingDiagnostic;
            const d = items[i].object;
            try std.testing.expect(d.get("message").?.string.len > 0);
            try std.testing.expectEqualStrings(w, try std.fmt.bufPrint(&buf, "{s} {s} {s}", .{ d.get("severity").?.string, d.get("code").?.string, d.get("path").?.string }));
        }
        try std.testing.expectEqual(want.len, items.len);
    }
};

test "Wave 2D: validate finds missing media, dangling cues and unplayable items without a GPU" {
    const allocator = std.testing.allocator;
    const states = [_]stage_mod.UiState{
        .{ .id = "one", .t_sec = 0.0, .source = "a.png" },
        .{ .id = "two", .t_sec = 0.5, .source = "b.png" },
    };
    var s = flatTestStage("validate", &FLAT_TEST_CAMERA);
    s.meta.duration_sec = 1.0;
    s.states = &states;
    s.cues = &.{.{ .id = "c", .t_sec = 0.5, .kind = "state_cut", .expect = .{ .state_id = "two" } }};
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const a_png = try proj.path(&.{"a.png"});
    defer allocator.free(a_png);
    const b_png = try proj.path(&.{"b.png"});
    defer allocator.free(b_png);
    try writeSolidTestPng(allocator, a_png, 32, 18, .{ 1, 2, 3, 255 });
    try writeSolidTestPng(allocator, b_png, 32, 18, .{ 1, 2, 3, 255 });
    const before = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, proj.stage_path, allocator, .limited(1 << 20));
    defer allocator.free(before);
    {
        var r = try W2dReport.run(proj.dir_path, true);
        defer r.parsed.deinit();
        try std.testing.expect(r.ok);
        try r.expect(&.{});
    }

    // A cue past the end is only a warning: it fails just with --strict.
    s.cues = &.{.{ .id = "late", .t_sec = 5.0, .kind = "marker" }};
    try stage_mod.saveAtomic(allocator, proj.stage_path, &s);
    for ([_]bool{ false, true }) |strict| {
        var r = try W2dReport.run(proj.dir_path, strict);
        defer r.parsed.deinit();
        try std.testing.expectEqual(!strict, r.ok);
        try r.expect(&.{"warning cues_past_end cues"});
    }

    // Broken media and references fail either way, each at its own place in stage.json.
    try stage_mod.writeBytesAtomic(b_png, "not a png");
    const wav_path = try proj.path(&.{"slow.wav"});
    defer allocator.free(wav_path);
    {
        var buf = try audio_wav.StereoBuffer.initZero(allocator, 64);
        defer buf.deinit(allocator);
        try audio_wav.writeWavF32(allocator, wav_path, &buf);
        const raw = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, wav_path, allocator, .limited(1 << 20));
        defer allocator.free(raw);
        std.mem.writeInt(u32, raw[24..28], 44_100, .little);
        try stage_mod.writeBytesAtomic(wav_path, raw);
    }
    s.cues = &.{.{ .id = "c", .t_sec = 0.5, .kind = "audio_beat", .expect = .{ .state_id = "gone", .stem_id = "nope" } }};
    s.surface.mask = "mask.png";
    s.audio = .{
        .stems = &.{
            .{ .id = "bed", .source = .{ .wav = .{ .path = "old.wav", .takes = &.{ .{ .id = "t1", .path = "slow.wav" }, .{ .id = "t2", .path = "t2.wav" } }, .active_take = "t1" } } },
            .{ .id = "hit", .source = .{ .hit = .{ .wav_path = "hit.wav" } } },
        },
        .reverb = .{ .ir = .{ .wav = "room.wav" } },
    };
    try stage_mod.saveAtomic(allocator, proj.stage_path, &s);
    {
        var r = try W2dReport.run(proj.dir_path, false);
        defer r.parsed.deinit();
        try std.testing.expect(!r.ok);
        try r.expect(&.{
            "error invalid_png states[1].source",
            "error missing_asset surface.mask",
            "warning missing_asset audio.stems[0].source.wav.path",
            "error wav_sample_rate audio.stems[0].source.wav.takes[0].path",
            "warning missing_asset audio.stems[0].source.wav.takes[1].path",
            "error missing_asset audio.stems[1].source.hit.wav_path",
            "error missing_asset audio.reverb.ir.wav",
            "error unresolved_state_id cues[0].expect.state_id",
            "error unresolved_stem_id cues[0].expect.stem_id",
        });
    }

    // Object media, including a clip ffprobe can't read and a state of the wrong shape.
    const clip = try proj.path(&.{"clip.mov"});
    defer allocator.free(clip);
    try stage_mod.writeBytesAtomic(clip, "not a clip");
    try writeSolidTestPng(allocator, b_png, 18, 32, .{ 1, 2, 3, 255 });
    s.surface.mask = null;
    s.audio = null;
    s.cues = &.{};
    s.states = &.{};
    s.objects = &.{
        .{ .id = "page", .states = &states },
        .{ .id = "clip", .mask = "cut.png", .states = &.{.{ .id = "v", .t_sec = 0.0, .source = "clip.mov" }} },
    };
    try stage_mod.saveAtomic(allocator, proj.stage_path, &s);
    {
        var r = try W2dReport.run(proj.dir_path, false);
        defer r.parsed.deinit();
        try r.expect(&.{
            "error mismatched_state_aspect objects[0].states[1].source",
            if (r.parsed.value.object.get("errors").?.integer == 3) "error invalid_video objects[1].states[0].source" else "warning ffprobe_missing objects[1].states[0].source",
            "error missing_asset objects[1].mask",
        });
    }

    // Unusable stage files are findings, not crashes, and bad JSON says where.
    try stage_mod.writeBytesAtomic(proj.stage_path, "{\n  \"meta\": nope\n}");
    var human: std.Io.Writer.Allocating = .init(allocator);
    defer human.deinit();
    try std.testing.expect(!try diagnostics.runValidate(allocator, proj.dir_path, .{}, &human.writer));
    try std.testing.expect(std.mem.find(u8, human.written(), "error[stage_parse_error] stage.json: SyntaxError at line 2") != null);
    try std.testing.expect(std.mem.find(u8, human.written(), "FAILED: ") != null);
    try std.Io.Dir.cwd().deleteFile(std.testing.io, proj.stage_path);
    {
        var r = try W2dReport.run(proj.dir_path, false);
        defer r.parsed.deinit();
        try r.expect(&.{"error stage_not_found stage.json"});
    }
}

test "Wave 2D: doctor, inspect and meta JSON are well-formed" {
    const allocator = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    for ([_]bool{ false, true }) |capture| {
        out.clearRetainingCapacity();
        const ok = try diagnostics.runDoctor(allocator, .{ .json = true, .check_capture = capture }, &out.writer);
        var p = try wsmParse(out.written());
        defer p.deinit();
        const root = p.value.object;
        try std.testing.expectEqual(ok, root.get("ok").?.bool);
        var failed: usize = 0;
        var seen: std.ArrayList(u8) = .empty;
        defer seen.deinit(allocator);
        for (root.get("checks").?.array.items) |c| {
            const status = c.object.get("status").?.string;
            if (std.mem.eql(u8, status, "fail")) failed += 1;
            // Every problem comes with something to do about it.
            try std.testing.expectEqual(!std.mem.eql(u8, status, "ok"), c.object.get("fix") != null);
            try seen.print(allocator, "{s} ", .{c.object.get("name").?.string});
        }
        try std.testing.expectEqual(failed == 0, ok);
        if (!capture and strictIntegration()) {
            try std.testing.expect(ok);
            try std.testing.expectEqualStrings("gl_context color_buffer_float max_texture_size ffmpeg ffprobe encoder_libx264 encoder_libx265 encoder_prores_ks filter_ebur128 ", seen.items);
            try std.testing.expect(root.get("gpu").?.object.get("max_texture_size").?.integer >= 4096);
        }
        try std.testing.expectEqual(capture, std.mem.endsWith(u8, seen.items, "node browser "));
    }

    var s = stage_mod.makeScoredPreset("json \"quoted\"", .macro_reveal);
    for ([_]?gl_mod.GlCaps{ null, .{ .renderer = "Test GPU" } }) |caps| {
        out.clearRetainingCapacity();
        try diagnostics.writeInspectJson(&s, caps, &out.writer);
        var p = try wsmParse(out.written());
        defer p.deinit();
        try std.testing.expectEqualStrings("json \"quoted\"", p.value.object.get("name").?.string);
        try std.testing.expectEqual(@as(i64, 240), p.value.object.get("frames").?.integer);
        try std.testing.expectEqual(@as(i64, 3), p.value.object.get("counts").?.object.get("stems").?.integer);
        try std.testing.expectEqual(caps != null, p.value.object.get("gpu") != null);
    }
    s.meta.duration_sec = 1.0;
    out.clearRetainingCapacity();
    try diagnostics.writeMetaJson(&s, true, &out.writer);
    var p = try wsmParse(out.written());
    defer p.deinit();
    try std.testing.expect(p.value.object.get("changed").?.bool);
    try std.testing.expectEqualStrings("keyframes_past_end", p.value.object.get("warnings").?.array.items[0].string);
}

// === Wave 3C: Atomic publication, render manifest (#53) & deliverables (#55) tests ===

const deliver_mod = @import("export/deliver.zig");
const wave3c_previous = "previous published film";

fn wave3cProject(fail: bool) !TestProject {
    var probe = try initEglOrSkip();
    probe.deinit();
    if (!try hasFfmpegEncoder(std.testing.allocator, "libx264")) {
        if (strictIntegration()) return error.MissingLibx264Encoder;
        return error.SkipZigTest;
    }
    var s = flatTestStage("private-stage-label", &FLAT_TEST_CAMERA);
    s.meta.duration_sec = 0.2;
    s.meta.resolution = .{ 480, 270 };
    const states = [_]stage_mod.UiState{
        .{ .id = "a", .source = "z.png", .t_sec = 0 },
        .{ .id = "b", .source = "a.png", .t_sec = 0.1 },
        .{ .id = "c", .source = "z.png", .t_sec = 0.15 },
    };
    s.states = &states;
    const cues = [_]stage_mod.Cue{.{ .id = "beat", .kind = if (fail) "audio_beat" else "marker", .t_sec = 0.1 }};
    s.cues = &cues;
    var proj = try TestProject.init(&s);
    errdefer proj.deinit();
    for ([_][]const u8{ "a.png", "z.png" }, 0..) |name, i| {
        const p = try proj.path(&.{name});
        defer std.testing.allocator.free(p);
        try writeSolidTestPng(std.testing.allocator, p, 96, 54, .{ if (i == 0) 72 else 205, 110, 180, 255 });
    }
    try proj.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "film.mp4", .data = wave3c_previous });
    return proj;
}

fn wave3cRead(a: std.mem.Allocator, path: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, a, .limited(1024 * 1024));
}

fn wave3cCheckFailure(proj: *TestProject) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = proj.tmp.dir;
    try std.testing.expectEqualStrings(wave3c_previous, try dir.readFileAlloc(std.testing.io, "film.mp4", a, .limited(1024)));
    const bytes = try dir.readFileAlloc(std.testing.io, "verify-cues.json", a, .limited(65536));
    const json = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
    try std.testing.expect(!json.object.get("ok").?.bool);
    try std.testing.expectEqual(1, json.object.get("failed_cues").?.integer);
    var scan = try dir.openDir(std.testing.io, ".", .{ .iterate = true });
    defer scan.close(std.testing.io);
    var iter = scan.iterate();
    while (try iter.next(std.testing.io)) |file| try std.testing.expect(std.mem.find(u8, file.name, ".dolly-tmp-") == null);
}

test "Wave 3C: cue failure preserves prior film and report, verified success replaces atomically" {
    const a = std.testing.allocator;
    var proj = try wave3cProject(true);
    defer proj.deinit();
    const out = try proj.path(&.{"film.mp4"});
    defer a.free(out);
    const old = try proj.tmp.dir.openFile(std.testing.io, "film.mp4", .{});
    defer old.close(std.testing.io);
    var opts = render_4k.RenderOptions{ .project_dir = proj.dir_path, .out_path = out, .dof_taps = 4, .verify_cues = true };
    try std.testing.expectError(error.CueVerificationFailed, render_4k.run(a, opts));
    try wave3cCheckFailure(&proj);
    opts.use_cache = true;
    try std.testing.expectError(error.CueVerificationFailed, render_4k.run(a, opts));
    try wave3cCheckFailure(&proj);

    var loaded = try stage_mod.loadFromFile(a, proj.stage_path);
    defer loaded.deinit();
    var fixed = loaded.stage().*;
    fixed.cues = &.{.{ .id = "note", .kind = "marker", .t_sec = 0.1 }};
    try stage_mod.saveAtomic(a, proj.stage_path, &fixed);
    const film = try render_4k.run(a, opts);
    try std.testing.expect(film.verified);
    const info = try video_source.probeVideo(a, out);
    try std.testing.expectEqual(480, info.width);
    var buf: [wave3c_previous.len]u8 = undefined;
    try std.testing.expectEqual(buf.len, try old.readPositional(std.testing.io, &.{&buf}, 0));
    try std.testing.expectEqualStrings(wave3c_previous, &buf);
}

test "Wave 3C: MCP render defaults to verification and returns a structured failure without publishing" {
    const a = std.testing.allocator;
    var proj = try wave3cProject(true);
    defer proj.deinit();
    var srv = try mcp_server.McpServer.initWithOptions(a, proj.dir_path, .{ .attach_mode = .headless });
    defer srv.deinit();
    const out = try proj.path(&.{"film.mp4"});
    defer a.free(out);
    const args = try std.json.Stringify.valueAlloc(a, .{ .out_path = out, .dof_taps = 4 }, .{});
    defer a.free(args);
    var response = try wsmCallTool(&srv, "render", args);
    defer response.deinit();
    var body = try wsmParse(response.text);
    defer body.deinit();
    const result = body.value.object;
    try std.testing.expect(!result.get("ok").?.bool);
    try std.testing.expectEqualStrings("cue_verification_failed", result.get("error").?.string);
    try std.testing.expectEqual(1, result.get("verify_cues").?.object.get("failed_cues").?.integer);
    try wave3cCheckFailure(&proj);
}

test "Wave 3C: reproducible render manifest hashes canonical stage, unique sorted assets and final bytes" {
    const allocator = std.testing.allocator;
    var proj = try wave3cProject(false);
    defer proj.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try std.Io.Dir.path.join(a, &.{ proj.dir_path, "film.mp4" });
    const manifest = try std.Io.Dir.path.join(a, &.{ proj.dir_path, "render-manifest.json" });
    const opts = render_4k.RenderOptions{ .project_dir = proj.dir_path, .out_path = out, .manifest_path = manifest, .dof_taps = 4 };
    _ = try render_4k.run(allocator, opts);
    const bytes = try wave3cRead(a, manifest);
    for ([_][]const u8{ "/Users/", "/home/", proj.dir_path, "dolly-tmp-", "private-stage-label" }) |leak| try std.testing.expect(std.mem.find(u8, bytes, leak) == null);
    const root = (try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{})).object;
    try std.testing.expectEqualStrings("1", root.get("schema_version").?.string);
    try std.testing.expectEqualStrings(build_options.version, root.get("dolly_version").?.string);
    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(try wsrSha256File(proj.stage_path), .lower), root.get("stage_sha256").?.string);
    const assets = root.get("assets").?.array.items;
    try std.testing.expectEqual(2, assets.len);
    for (assets, [_][]const u8{ "a.png", "z.png" }) |asset, name| {
        try std.testing.expectEqualStrings(name, asset.object.get("rel_path").?.string);
        const p = try std.Io.Dir.path.join(a, &.{ proj.dir_path, name });
        try std.testing.expectEqualStrings(&std.fmt.bytesToHex(try wsrSha256File(p), .lower), asset.object.get("sha256").?.string);
        try std.testing.expectEqual(@as(i64, @intCast((try wave3cRead(a, p)).len)), asset.object.get("bytes").?.integer);
    }
    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(try wsrSha256File(out), .lower), root.get("output").?.object.get("sha256").?.string);
    try std.testing.expect(root.get("verification").?.object.get("passed").?.bool);
    try std.testing.expect(root.get("audio_master_sha256").? == .null);
    _ = try render_4k.run(allocator, opts);
    try std.testing.expectEqualStrings(bytes, try wave3cRead(a, manifest));
}

test "Wave 3C: delivery preflight rejects duplicate, normalized, nested and cross-kind destinations" {
    const a = std.testing.allocator;
    const s = stage_mod.makePreset("plan only", .macro_reveal);
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const spec = try proj.path(&.{"deliverables.json"});
    defer a.free(spec);
    const opts = try deliver_mod.parseCliArgs(&.{ proj.dir_path, "--spec", spec });
    const prefix =
        \\{"targets":[{"id":"one","out":"out/one.mp4","verify_cues":true,"poster_out":"out/poster.png","poster_frame":0},
    ;
    for ([_][]const u8{
        prefix ++
            \\{"id":"two","out":"out/nested/../one.mp4"}]}
        ,
        prefix ++
            \\{"id":"two","out":"out/two.mp4","poster_out":"out/./poster.png","poster_frame":1}]}
        ,
        prefix ++
            \\{"id":"two","out":"out/two.mp4","manifest":"out/one.verify-cues.json"}]}
        ,
        prefix ++
            \\{"id":"two","out":"out/one.mp4/two.mp4"}]}
        ,
    }) |bytes| {
        try stage_mod.writeBytesAtomic(spec, bytes);
        try std.testing.expectError(error.OutputPathCollision, deliver_mod.runDeliver(a, opts));
    }
    try stage_mod.writeBytesAtomic(spec,
        \\{"targets":[{"id":"one","out":"out/one.mp4","width":"320","height":180}]}
    );
    try std.testing.expectError(error.InvalidTargetField, deliver_mod.runDeliver(a, opts));
    try std.testing.expectError(error.FileNotFound, proj.tmp.dir.statFile(std.testing.io, "out", .{}));
}

test "Wave 3C: two aspect ratios have separate reports, manifests, film hashes and portrait poster" {
    const a = std.testing.allocator;
    var proj = try wave3cProject(false);
    defer proj.deinit();
    const spec = try proj.path(&.{"deliverables.json"});
    defer a.free(spec);
    try stage_mod.writeBytesAtomic(spec,
        \\{"targets":[
        \\{"id":"landscape","out":"out/wide.mp4","size":"160x90","dof_taps":4,"manifest":"out/wide.json","verify_cues":true},
        \\{"id":"vertical","out":"out/tall.mp4","width":90,"height":160,"codec":"h264","dof_taps":4,"frames":"1..5","manifest":"out/tall.json","poster_frame":2,"poster_out":"out/cover.png"}
        \\]}
    );
    const dry = try deliver_mod.parseCliArgs(&.{ proj.dir_path, "--spec", spec, "--only", "vertical", "--json", "--dry-run" });
    var plan = try deliver_mod.runDeliver(a, dry);
    defer plan.deinit();
    try std.testing.expectEqual(1, plan.targets.len);
    try std.testing.expectEqualStrings("vertical", plan.targets[0].id);
    try std.testing.expectError(error.FileNotFound, proj.tmp.dir.statFile(std.testing.io, "out", .{}));
    var summary = try deliver_mod.runDeliver(a, .{ .project_dir = proj.dir_path, .spec_path = spec });
    defer summary.deinit();
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    try summary.write(&output.writer, dry.json);
    var parsed = try wsmParse(output.written());
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("ok").?.bool);
    try std.testing.expectEqual(2, summary.targets.len);
    for (summary.targets, [_][]const u8{ "wide.verify-cues.json", "tall.verify-cues.json" }, 0..) |t, report, i| {
        try std.testing.expect(t.ok and t.verification_passed == true);
        try std.testing.expectEqualStrings(report, std.Io.Dir.path.basename(t.report_path.?));
        try std.testing.expectEqualStrings(&std.fmt.bytesToHex(try wsrSha256File(t.out_path), .lower), t.sha256.?);
        const bytes = try wave3cRead(a, t.report_path.?);
        defer a.free(bytes);
        var rep = try wsmParse(bytes);
        defer rep.deinit();
        try std.testing.expectEqualStrings(t.out_path, rep.value.object.get("media_path").?.string);
        const stream = rep.value.object.get("stream").?.object;
        try std.testing.expectEqual(@as(i64, if (i == 0) 6 else 4), stream.get("nb_frames").?.integer);
        try std.testing.expectEqual(t.width, stream.get("width").?.integer);
        try std.testing.expectEqual(t.height, stream.get("height").?.integer);
        const manifest = try wave3cRead(a, t.manifest_path.?);
        defer a.free(manifest);
        var m = try wsmParse(manifest);
        defer m.deinit();
        try std.testing.expectEqualStrings(report, m.value.object.get("verification").?.object.get("report_basename").?.string);
    }
    var poster = try png_io.loadPng(a, summary.targets[1].poster_out.?);
    defer poster.deinit(a);
    try std.testing.expectEqual(90, poster.width);
    try std.testing.expectEqual(160, poster.height);
}

test "Wave 3C: remux failure leaves the previous film intact and successful in-place remux fingerprints audio" {
    const allocator = std.testing.allocator;
    var proj = try wave3cProject(false);
    defer proj.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try std.Io.Dir.path.join(a, &.{ proj.dir_path, "film.mp4" });
    const manifest = try std.Io.Dir.path.join(a, &.{ proj.dir_path, "manifest.json" });
    const wav = try std.Io.Dir.path.join(a, &.{ proj.dir_path, "bed.wav" });
    const source = try std.Io.Dir.path.join(a, &.{ proj.dir_path, "source.mp4" });
    _ = try render_4k.run(allocator, .{ .project_dir = proj.dir_path, .out_path = source, .width = 160, .height = 90, .dof_taps = 4 });
    var loaded = try stage_mod.loadFromFile(allocator, proj.stage_path);
    defer loaded.deinit();
    var stage = loaded.stage().*;
    const bed = try audio_wav.StereoBuffer.initZero(a, 9600);
    try audio_wav.writeWavF32(a, wav, &bed);
    stage.audio = .{ .path = "bed.wav" };
    stage.cues = &.{.{ .id = "beat", .kind = "audio_beat", .t_sec = 0.1 }};
    try stage_mod.saveAtomic(allocator, proj.stage_path, &stage);
    try std.testing.expectError(error.FfmpegRemuxFailed, render_4k.remuxAudio(allocator, proj.dir_path, wav, out, .h264, false));
    try std.testing.expectEqualStrings(wave3c_previous, try wave3cRead(a, out));
    try std.testing.expectError(error.CueVerificationFailed, render_4k.remuxAudio(allocator, proj.dir_path, source, out, .h264, false));
    try wave3cCheckFailure(&proj);

    stage.cues = &.{};
    try stage_mod.saveAtomic(allocator, proj.stage_path, &stage);
    _ = try render_4k.remuxAudioWithOptions(allocator, source, .{ .project_dir = proj.dir_path, .out_path = source, .manifest_path = manifest, .verify_cues = false });
    const root = (try std.json.parseFromSliceLeaky(std.json.Value, a, try wave3cRead(a, manifest), .{})).object;
    try std.testing.expectEqualStrings("bed.wav", root.get("assets").?.array.items[1].object.get("rel_path").?.string);
    try std.testing.expectEqualStrings(&bed.sha256Hex(), root.get("audio_master_sha256").?.string);
    try std.testing.expectEqual(160, root.get("settings").?.object.get("width").?.integer);
    try std.testing.expect(!root.get("verification").?.object.get("ran").?.bool);
    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(try wsrSha256File(source), .lower), root.get("output").?.object.get("sha256").?.string);
}

test "Wave 3C: a failed verified target keeps its film while the next target can opt out" {
    const a = std.testing.allocator;
    var proj = try wave3cProject(true);
    defer proj.deinit();
    const spec = try proj.path(&.{"deliverables.json"});
    defer a.free(spec);
    try stage_mod.writeBytesAtomic(spec,
        \\{"targets":[
        \\{"id":"checked","out":"film.mp4","size":"160x90","dof_taps":4,"manifest":"failed.json"},
        \\{"id":"unchecked","out":"out/unchecked.mp4","size":"90x160","dof_taps":4,"verify_cues":false}
        \\]}
    );
    var summary = try deliver_mod.runDeliver(a, .{ .project_dir = proj.dir_path, .spec_path = spec });
    defer summary.deinit();
    try std.testing.expect(!summary.ok);
    const failed = summary.targets[0];
    try std.testing.expect(!failed.ok and failed.verification_passed == false and failed.sha256 == null);
    try std.testing.expectEqualStrings("CueVerificationFailed", failed.@"error".?);
    const prior = try wave3cRead(a, failed.out_path);
    defer a.free(prior);
    try std.testing.expectEqualStrings(wave3c_previous, prior);
    try std.testing.expectError(error.FileNotFound, proj.tmp.dir.statFile(std.testing.io, "failed.json", .{}));
    const passed = summary.targets[1];
    try std.testing.expect(passed.ok and passed.verification_passed == null and passed.sha256 != null);
    var text: std.Io.Writer.Allocating = .init(a);
    defer text.deinit();
    try summary.write(&text.writer, false);
    try std.testing.expect(std.mem.find(u8, text.written(), "FAIL checked") != null);
    try std.testing.expect(std.mem.find(u8, text.written(), "PASS unchecked") != null);
}

// === Wave 3A: Contact shadows (#46), multi-softbox rig (#47) & screen bounce (#48) tests ===

/// A 320x180 pipeline plus a project whose `frames/` the test fills in.
const W3aRig = struct {
    egl: kiln.headless.egl.EglHeadless,
    caps: gl_mod.GlCaps,
    pipeline: pipe_mod.Pipeline,
    proj: TestProject,

    const W = 320;
    const H = 180;
    const Shot = [W * H * 4]u8;
    const quality = pipe_mod.RenderQuality{ .dof_taps = 16 };

    fn init() !W3aRig {
        var egl = try initEglOrSkip();
        errdefer egl.deinit();
        const caps = gl_mod.GlCaps.queryLive();
        var pipeline = try pipe_mod.Pipeline.init(caps, W, H);
        errdefer pipeline.deinit();
        var proj = try TestProject.init(null);
        errdefer proj.deinit();
        const frames_dir = try proj.path(&.{"frames"});
        defer std.testing.allocator.free(frames_dir);
        try safe_fs.ensureDirPath(frames_dir);
        return .{ .egl = egl, .caps = caps, .pipeline = pipeline, .proj = proj };
    }

    fn deinit(self: *W3aRig) void {
        self.proj.deinit();
        self.pipeline.deinit();
        self.egl.deinit();
    }

    /// Writes a 64x36 PNG whose right half may have its own color.
    fn png(self: *W3aRig, name: []const u8, left: [4]u8, right: [4]u8) !void {
        const path = try self.proj.path(&.{ "frames", name });
        defer std.testing.allocator.free(path);
        var px: [64 * 36 * 4]u8 = undefined;
        for (0..64 * 36) |i| px[i * 4 ..][0..4].* = if (i % 64 < 32) left else right;
        try png_io.savePng(std.testing.allocator, path, 64, 36, &px, false);
    }

    /// Renders one film frame and returns its Passes 1-3 digest.
    fn shoot(self: *W3aRig, s: *const stage_mod.Stage, t: f64, out: *Shot) ![32]u8 {
        try s.validate();
        var media = try video_source.SceneMediaSet.init(std.testing.allocator, self.proj.dir_path, s, self.caps, false);
        defer media.deinit(true);
        const eval = timeline_mod.evaluateWithAspects(s, t, 0, media.planeAspect(), media.object_aspects);
        self.pipeline.readbackRgba8(self.pipeline.renderScene(s, &eval, &media, .film, quality, false).fbo, out);
        try std.testing.expectEqual(@as(gl_mod.c.GLenum, gl_mod.c.GL_NO_ERROR), gl_mod.c.glGetError());
        return self.pipeline.computeSceneOpticalHashes(s, &eval, &media, .film, quality, false).pass13;
    }

    /// The opt-in shaders have never been needed, so every frame so far came from the same
    /// programs that render v0.1-v0.3 stages.
    fn onlyPlainPrograms(self: *const W3aRig) bool {
        return self.pipeline.bg_fx_prog == 0 and self.pipeline.win_fx_prog == 0;
    }
};

test "Wave 3A: a lifted card shadows the panel under it, softer with height and lighter with opacity" {
    var rig = try W3aRig.init();
    defer rig.deinit();
    try rig.png("base.png", @splat(200), @splat(200));
    try rig.png("card.png", .{ 40, 60, 200, 255 }, .{ 40, 60, 200, 255 });
    const st_base = [_]stage_mod.UiState{.{ .id = "b", .t_sec = 0.0, .source = "frames/base.png" }};
    const st_card = [_]stage_mod.UiState{.{ .id = "c", .t_sec = 0.0, .source = "frames/card.png" }};
    var objs = [_]stage_mod.StageObject{
        .{ .id = "base", .plane_width_m = 3.0, .states = &st_base },
        .{ .id = "card", .plane_width_m = 0.3, .states = &st_card },
    };
    var s = flatTestStage("shadow", &FLAT_TEST_CAMERA);
    s.surface.light_pool_pos = .{ 0.0, 0.45, 0.85 };
    s.objects = &objs;

    var plain: W3aRig.Shot = undefined;
    var shot: W3aRig.Shot = undefined;
    var steepest: [2]f64 = undefined;
    for ([_]f32{ 0.05, 0.2 }, &steepest) |z, *steep| {
        objs[1].pose.position = .{ 0.0, 0.0, z };
        s.stage.cast_shadows = null;
        const h_null = try rig.shoot(&s, 0.0, &plain);
        s.stage.cast_shadows = false;
        const h_off = try rig.shoot(&s, 0.0, &shot);
        try std.testing.expectEqualSlices(u8, &plain, &shot);
        try std.testing.expectEqualSlices(u8, &h_null, &h_off);
        if (z < 0.1) try std.testing.expect(rig.onlyPlainPrograms());

        s.stage.cast_shadows = true;
        const h_on = try rig.shoot(&s, 0.0, &shot);
        try std.testing.expect(!std.mem.eql(u8, &h_off, &h_on));

        // Walk down from the card's lower edge (rows are bottom-up): dark next to it, clear further out.
        var prev: ?f64 = null;
        var darkest: f64 = 255.0;
        var last: f64 = 0.0;
        steep.* = 0.0;
        var y: usize = 88;
        while (y > 2) : (y -= 1) {
            const ref = w2dMean(&plain, 160, y, 1, 0);
            if (w2dMean(&plain, 160, y, 1, 2) > ref + 4.0) continue; // still on the blue card
            const v = w2dMean(&shot, 160, y, 1, 0);
            if (prev) |p| steep.* = @max(steep.*, v - p);
            prev = v;
            darkest = @min(darkest, v);
            last = v;
        }
        const lit = w2dMean(&plain, 160, 10, 4, 0);
        try std.testing.expect(darkest < lit - 30.0);
        try std.testing.expect(last > lit - 4.0);
        // The light is above, so nothing falls on the panel over the card, and the card never
        // shadows itself.
        try std.testing.expectApproxEqAbs(w2dMean(&plain, 160, 165, 4, 0), w2dMean(&shot, 160, 165, 4, 0), 1.0);
        try std.testing.expectApproxEqAbs(w2dMean(&plain, 160, 90, 4, 2), w2dMean(&shot, 160, 90, 4, 2), 1.0);
    }
    try std.testing.expect(steepest[0] > 2.0 * steepest[1]);

    // A fading card's shadow fades with it, and disappears with it.
    const at = [2]usize{ 160, 50 };
    const lit = w2dMean(&plain, at[0], at[1], 3, 0);
    const full = lit - w2dMean(&shot, at[0], at[1], 3, 0);
    objs[1].opacity = 0.4;
    _ = try rig.shoot(&s, 0.0, &shot);
    const part = lit - w2dMean(&shot, at[0], at[1], 3, 0);
    try std.testing.expect(part > 0.15 * full and part < 0.65 * full);
    objs[1].opacity = 0.0;
    _ = try rig.shoot(&s, 0.0, &shot);
    try std.testing.expectApproxEqAbs(lit, w2dMean(&shot, at[0], at[1], 3, 0), 1.0);
}

test "Wave 3A: the cyclorama behind translucent panels matches the one beside them" {
    var rig = try W3aRig.init();
    defer rig.deinit();
    // The right half is empty in one file, so Pass 1a shows there, and barely covered in the other,
    // so `evalBackdrop` does.
    try rig.png("hole.png", .{ 255, 150, 40, 255 }, .{ 0, 0, 0, 0 });
    try rig.png("veil.png", .{ 255, 150, 40, 255 }, .{ 0, 0, 0, 3 });
    const st_hole = [_]stage_mod.UiState{.{ .id = "h", .t_sec = 0.0, .source = "frames/hole.png" }};
    const st_veil = [_]stage_mod.UiState{.{ .id = "v", .t_sec = 0.0, .source = "frames/veil.png" }};
    var objs = [_]stage_mod.StageObject{.{ .id = "panel", .plane_width_m = 0.8, .alpha_mode = "texture_alpha", .states = &st_hole }};
    var s = flatTestStage("backdrop", &FLAT_TEST_CAMERA);
    s.stage.background_mode = "cyclorama";
    s.stage.cyclorama_inner = .{ 0.3, 0.3, 0.3 };
    s.stage.cyclorama_outer = .{ 0.2, 0.2, 0.2 };
    s.objects = &objs;

    var bare: W3aRig.Shot = undefined;
    _ = try rig.shoot(&s, 0.0, &bare);
    s.stage.cast_shadows = true;
    s.stage.screen_bounce = 1.0;
    var hole: W3aRig.Shot = undefined;
    _ = try rig.shoot(&s, 0.0, &hole);
    objs[0].states = &st_veil;
    var veil: W3aRig.Shot = undefined;
    _ = try rig.shoot(&s, 0.0, &veil);

    var changed: usize = 0;
    for (60..120) |y| {
        for (170..225) |x| {
            const i = (y * W3aRig.W + x) * 4;
            for (0..3) |c| {
                if (@abs(@as(i32, hole[i + c]) - @as(i32, veil[i + c])) > 3) return error.TestUnexpectedPixel;
            }
            if (@as(i32, bare[i + 2]) - @as(i32, hole[i + 2]) > 12) changed += 1;
        }
    }
    try std.testing.expect(changed > 2000);
}

test "Wave 3A: a softbox rig adds colored sheen, and roll turns its strips counter-clockwise" {
    var rig = try W3aRig.init();
    defer rig.deinit();
    try rig.png("black.png", .{ 0, 0, 0, 255 }, .{ 0, 0, 0, 255 });
    const states = [_]stage_mod.UiState{.{ .id = "k", .t_sec = 0.0, .source = "frames/black.png" }};
    // Grazing view up the glass, symmetric in x.
    const camera = [_]stage_mod.Keyframe{.{ .id = "k", .t_sec = 0.0, .camera = .{ .position = .{ 0.0, -1.15, 0.55 }, .target = .{ 0.0, 0.0, 0.0 } } }};
    var s = flatTestStage("rig", &camera);
    s.states = &states;
    s.stage.plane_width_m = 2.4;
    s.lens.focal_length_mm = 30.0;
    s.lens.focus_distance_m = 1.27;
    s.surface.light_pool_intensity = 1.0;

    const key = stage_mod.StudioLight{
        .position = s.surface.light_pool_pos,
        .spread = s.surface.light_pool_spread,
        .color = s.surface.light_pool_color,
        .intensity = 1.0,
    };
    var single: W3aRig.Shot = undefined;
    var shot: W3aRig.Shot = undefined;
    const h_single = try rig.shoot(&s, 0.0, &single);
    s.surface.light_pool_roll_deg = 0.0;
    _ = try rig.shoot(&s, 0.0, &shot);
    try std.testing.expectEqualSlices(u8, &single, &shot);
    try std.testing.expect(rig.onlyPlainPrograms());

    // The pool written out as a rig of one looks the same.
    s.stage.lights = &.{key};
    const h_one = try rig.shoot(&s, 0.0, &shot);
    try std.testing.expect(!std.mem.eql(u8, &h_single, &h_one));
    for (single, shot) |a, b| try std.testing.expect(@abs(@as(i32, a) - @as(i32, b)) <= 1);

    const Sheen = struct {
        blue: f64 = 0.0,
        /// Covariance of x and y weighted by brightness: negative when the strip leans left.
        lean: f64 = 0.0,

        fn of(px: *const W3aRig.Shot, base: *const W3aRig.Shot) @This() {
            var w: f64 = 0.0;
            var m = [3]f64{ 0.0, 0.0, 0.0 };
            // Near glass only, where the softbox reflects. Its diffuse pool lights the far edge.
            for (0..W3aRig.W * W3aRig.H / 2) |i| {
                if (i % W3aRig.W < 90 or i % W3aRig.W >= 230) continue;
                const d = @as(f64, @floatFromInt(px[i * 4 + 2])) - @as(f64, @floatFromInt(base[i * 4 + 2]));
                if (d < 8.0) continue;
                const x: f64 = @floatFromInt(i % W3aRig.W);
                const y: f64 = @floatFromInt(i / W3aRig.W);
                w += d;
                m[0] += d * x;
                m[1] += d * y;
                m[2] += d * x * y;
            }
            if (w == 0.0) return .{};
            return .{ .blue = w, .lean = m[2] / w - (m[0] / w) * (m[1] / w) };
        }
    };
    const rim = stage_mod.StudioLight{ .position = .{ 0.0, 0.9, 0.9 }, .spread = .{ 0.12, 1.4 }, .color = .{ 0.3, 0.6, 1.0 }, .intensity = 4.0 };
    var lean: [2]f64 = undefined;
    for ([_]f32{ 35.0, -35.0 }, &lean) |roll, *l| {
        var tilted = rim;
        tilted.roll_deg = roll;
        s.stage.lights = &.{ key, tilted };
        _ = try rig.shoot(&s, 0.0, &shot);
        const sheen = Sheen.of(&shot, &single);
        try std.testing.expect(sheen.blue > 2000.0);
        l.* = sheen.lean;
    }
    try std.testing.expect(lean[0] < -50.0 and lean[1] > 50.0);

    // Rolling the single default softbox matches a rig of one with the same roll.
    var strip = key;
    strip.spread = .{ 0.12, 1.4 };
    strip.roll_deg = 35.0;
    s.stage.lights = &.{strip};
    _ = try rig.shoot(&s, 0.0, &shot);
    s.stage.lights = null;
    s.surface.light_pool_spread = strip.spread;
    s.surface.light_pool_roll_deg = 35.0;
    var rolled: W3aRig.Shot = undefined;
    _ = try rig.shoot(&s, 0.0, &rolled);
    try std.testing.expectEqualSlices(u8, &shot, &rolled);
    try std.testing.expect(!std.mem.eql(u8, &single, &rolled));
}

test "Wave 3A: the cyclorama glows with the panel's picture, through crops and crossfades" {
    var rig = try W3aRig.init();
    defer rig.deinit();
    const orange = [4]u8{ 255, 120, 20, 255 };
    const blue = [4]u8{ 20, 70, 255, 255 };
    try rig.png("orange.png", orange, orange);
    try rig.png("blue.png", blue, blue);
    try rig.png("split.png", orange, blue);
    const st_orange = [_]stage_mod.UiState{.{ .id = "o", .t_sec = 0.0, .source = "frames/orange.png" }};
    const st_blue = [_]stage_mod.UiState{.{ .id = "b", .t_sec = 0.0, .source = "frames/blue.png" }};
    const st_split = [_]stage_mod.UiState{.{ .id = "s", .t_sec = 0.0, .source = "frames/split.png" }};
    const st_fade = [_]stage_mod.UiState{
        st_orange[0],
        .{ .id = "b", .t_sec = 0.4, .source = "frames/blue.png", .transition = .{ .type = "crossfade", .duration_sec = 0.4 } },
    };
    var s = flatTestStage("bounce", &FLAT_TEST_CAMERA);
    s.stage.background_mode = "cyclorama";
    s.stage.plane_width_m = 0.8;
    s.states = &st_orange;

    // Red minus blue on the wall above the panel.
    const warmth = struct {
        fn f(px: *const W3aRig.Shot) f64 {
            return w2dMean(px, 160, 160, 6, 0) - w2dMean(px, 160, 160, 6, 2);
        }
    }.f;
    var shot: W3aRig.Shot = undefined;
    var off: W3aRig.Shot = undefined;
    const h_null = try rig.shoot(&s, 0.0, &shot);
    s.stage.screen_bounce = 0.0;
    const h_off = try rig.shoot(&s, 0.0, &off);
    try std.testing.expectEqualSlices(u8, &shot, &off);
    try std.testing.expectEqualSlices(u8, &h_null, &h_off);
    try std.testing.expect(rig.onlyPlainPrograms());

    s.stage.screen_bounce = 0.8;
    const h_on = try rig.shoot(&s, 0.0, &shot);
    try std.testing.expect(!std.mem.eql(u8, &h_off, &h_on));
    const warm = warmth(&shot);
    try std.testing.expect(warm > warmth(&off) + 10.0);
    // The panel itself is unchanged.
    try std.testing.expectApproxEqAbs(w2dMean(&off, 160, 90, 6, 0), w2dMean(&shot, 160, 90, 6, 0), 1.0);

    s.states = &st_blue;
    _ = try rig.shoot(&s, 0.0, &shot);
    const cool = warmth(&shot);
    try std.testing.expect(cool < warmth(&off) - 10.0);

    s.states = &st_fade;
    _ = try rig.shoot(&s, 0.6, &shot);
    const mid = warmth(&shot);
    try std.testing.expect(mid < warm - 5.0 and mid > cool + 5.0);

    // Multi-object stages glow with the first 3D object, limited to its crop and dimmed with it.
    var objs = [_]stage_mod.StageObject{
        .{ .id = "overlay", .space = "screen", .plane_width_m = 0.05, .states = &st_blue },
        .{ .id = "panel", .uv_rect = .{ 0.0, 0.0, 0.5, 1.0 }, .plane_width_m = 0.25, .states = &st_split },
    };
    s.states = &.{};
    s.objects = &objs;
    _ = try rig.shoot(&s, 0.0, &shot);
    const left = warmth(&shot);
    try std.testing.expect(left > warmth(&off) + 4.0);
    objs[1].uv_rect = .{ 0.5, 0.0, 1.0, 1.0 };
    _ = try rig.shoot(&s, 0.0, &shot);
    try std.testing.expect(warmth(&shot) < warmth(&off) - 4.0);
    objs[1].opacity = 0.0;
    _ = try rig.shoot(&s, 0.0, &shot);
    try std.testing.expectApproxEqAbs(warmth(&off), warmth(&shot), 1.0);

    // No wall, no glow.
    objs[1].opacity = null;
    s.stage.background_mode = "void";
    _ = try rig.shoot(&s, 0.0, &shot);
    s.stage.screen_bounce = null;
    _ = try rig.shoot(&s, 0.0, &off);
    try std.testing.expectEqualSlices(u8, &off, &shot);
}

test "Wave 3A: lighting settings validate, round-trip, stay out of older stages, and key the optical hash" {
    const allocator = std.testing.allocator;
    const nan = std.math.nan(f32);
    var s = stage_mod.makePreset("light", .macro_reveal);
    const light = stage_mod.StudioLight{};
    const Case = struct { want: ?anyerror, lights: []const stage_mod.StudioLight };
    for ([_]Case{
        .{ .want = null, .lights = &.{ light, light, light, light } },
        .{ .want = error.TooManyLights, .lights = &.{ light, light, light, light, light } },
        .{ .want = error.EmptyLights, .lights = &.{} },
        .{ .want = error.InvalidLightSpread, .lights = &.{ light, .{ .spread = .{ 0.0, 0.5 } } } },
        .{ .want = error.InvalidLightSpread, .lights = &.{.{ .spread = .{ 0.5, -0.1 } }} },
        .{ .want = error.InvalidLightIntensity, .lights = &.{.{ .intensity = -0.1 }} },
        .{ .want = error.NonFiniteParameter, .lights = &.{.{ .position = .{ 0.0, nan, 0.0 } }} },
        .{ .want = error.NonFiniteParameter, .lights = &.{.{ .roll_deg = std.math.inf(f32) }} },
        .{ .want = error.NonFiniteParameter, .lights = &.{.{ .color = .{ nan, 1.0, 1.0 } }} },
    }) |c| {
        s.stage.lights = c.lights;
        if (c.want) |e| try std.testing.expectError(e, s.validate()) else try s.validate();
    }
    s.stage.lights = null;
    for ([_]f32{ -0.01, 2.01 }) |v| {
        s.stage.screen_bounce = v;
        try std.testing.expectError(error.InvalidScreenBounce, s.validate());
    }
    s.stage.screen_bounce = nan;
    try std.testing.expectError(error.NonFiniteParameter, s.validate());
    s.stage.screen_bounce = null;
    s.surface.light_pool_roll_deg = nan;
    try std.testing.expectError(error.NonFiniteParameter, s.validate());
    s.surface.light_pool_roll_deg = null;

    // Older stages never gain the new keys.
    const old = try stage_mod.serializeAlloc(allocator, &s);
    defer allocator.free(old);
    for ([_][]const u8{ "cast_shadows", "lights", "light_pool_roll_deg", "screen_bounce" }) |key| {
        try std.testing.expect(std.mem.find(u8, old, key) == null);
    }

    var seen: [6][32]u8 = undefined;
    for (&seen, 0..) |*digest, i| {
        switch (i) {
            0 => {},
            1 => s.stage.cast_shadows = true,
            2 => s.stage.screen_bounce = 0.8,
            3 => s.surface.light_pool_roll_deg = -20.0,
            4 => s.stage.lights = &.{ light, .{ .spread = .{ 0.1, 1.2 }, .intensity = 2.0 } },
            else => s.stage.lights = &.{ light, .{ .spread = .{ 0.1, 1.2 }, .intensity = 2.0, .roll_deg = 30.0 } },
        }
        digest.* = pipe_mod.stageLightingDigest(&s);
        for (seen[0..i]) |*prev| try std.testing.expect(!std.mem.eql(u8, prev, digest));
    }

    s.schema_version = stage_mod.SCHEMA_VERSION_V4;
    const first = try stage_mod.serializeAlloc(allocator, &s);
    defer allocator.free(first);
    var loaded = try stage_mod.loadFromSlice(allocator, first);
    defer loaded.deinit();
    const got = loaded.stage();
    try std.testing.expectEqual(@as(?bool, true), got.stage.cast_shadows);
    try std.testing.expectEqual(@as(?f32, 0.8), got.stage.screen_bounce);
    try std.testing.expectEqual(@as(?f32, -20.0), got.surface.light_pool_roll_deg);
    try std.testing.expectEqualDeep(s.stage.lights.?, got.stage.lights.?);
    const second = try stage_mod.serializeAlloc(allocator, got);
    defer allocator.free(second);
    try std.testing.expectEqualStrings(first, second);
}

// === Wave 3E: Resolution-independent bloom (#49), physical slab/glass (#50) & .cube LUT (#51) tests ===

const lut_mod = @import("renderer/lut.zig");

/// How far, as a share of the frame height, bloom carries past the top edge of a white panel that
/// fills the lower half of a `w` x `h` frame: where the glow falls to 0.1 linear.
fn w3eBloomReach(rig: *W3aRig, s: *const stage_mod.Stage, w: u32, h: u32) !f64 {
    const allocator = std.testing.allocator;
    try s.validate();
    var pipeline = try pipe_mod.Pipeline.init(rig.caps, w, h);
    defer pipeline.deinit();
    var media = try video_source.SceneMediaSet.init(allocator, rig.proj.dir_path, s, rig.caps, false);
    defer media.deinit(true);
    const eval = timeline_mod.evaluateWithAspects(s, 0.0, 0, media.planeAspect(), media.object_aspects);
    const px = try allocator.alloc(u8, @as(usize, w) * h * 4);
    defer allocator.free(px);
    pipeline.readbackRgba8(pipeline.renderScene(s, &eval, &media, .film, W3aRig.quality, false).fbo, px);
    try std.testing.expectEqual(@as(gl_mod.c.GLenum, gl_mod.c.GL_NO_ERROR), gl_mod.c.glGetError());

    var prev: f64 = 1.0;
    for (h / 2..h) |y| {
        const v = @as(f64, @floatFromInt(px[(y * w + w / 2) * 4])) / 255.0;
        const lin = if (v <= 0.04045) v / 12.92 else std.math.pow(f64, (v + 0.055) / 1.055, 2.4);
        if (lin < 0.1) {
            const edge: f64 = @floatFromInt(y - h / 2);
            return (edge - 0.5 + (prev - 0.1) / (prev - lin)) / @as(f64, @floatFromInt(h));
        }
        prev = lin;
    }
    return error.BloomNeverFades;
}

test "Wave 3E: physical bloom reaches the same share of the frame at every size, texel bloom halves" {
    // The plan alone: never a step that prints ghosts, never a runaway number of passes.
    for ([_]f32{ 16, 180, 540, 720, 1080, 1440, 2160, 2880, 4320, 8640 }) |h| {
        for ([_]f32{ 0.5, 1.25, 1.6 }) |r| {
            const plan = pipe_mod.BloomPlan.init(r, h);
            for ([_]pipe_mod.BloomPlan.Blur{ plan.tight, plan.wide }) |b| {
                try std.testing.expect(b.step >= 0.0 and b.step <= pipe_mod.BloomPlan.MAX_STEP);
                try std.testing.expect(b.passes <= 24);
            }
            if (h <= 1080) try std.testing.expectEqual(@as(u32, 0), plan.level);
        }
    }
    try std.testing.expectEqual(@as(u32, 1), pipe_mod.BloomPlan.init(1.25, 2160).level);

    var rig = try W3aRig.init();
    defer rig.deinit();
    try rig.png("white.png", @splat(255), @splat(255));
    const states = [_]stage_mod.UiState{.{ .id = "w", .t_sec = 0.0, .source = "frames/white.png" }};
    const objs = [_]stage_mod.StageObject{.{ .id = "w", .plane_width_m = 3.2, .pose = .{ .position = .{ 0.0, -0.9, 0.0 } }, .states = &states }};
    var s = flatTestStage("bloom", &FLAT_TEST_CAMERA);
    s.objects = &objs;
    s.film.bloom_intensity = 1.0;
    s.film.bloom_threshold = 0.1;

    const texel_540 = try w3eBloomReach(&rig, &s, 960, 540);
    const texel_1080 = try w3eBloomReach(&rig, &s, 1920, 1080);
    s.film.bloom_scale_mode = "texel";
    try std.testing.expectEqual(texel_540, try w3eBloomReach(&rig, &s, 960, 540));
    s.film.bloom_scale_mode = "physical";
    const phys_540 = try w3eBloomReach(&rig, &s, 960, 540);
    const phys_1080 = try w3eBloomReach(&rig, &s, 1920, 1080);
    // Texel glow covers twice the share at half the size. Physical glow covers the same share, and
    // at 1080p it is the texel glow.
    try std.testing.expect(texel_540 > 1.85 * texel_1080);
    try std.testing.expectApproxEqRel(phys_1080, phys_540, 0.05);
    try std.testing.expectApproxEqRel(texel_1080, phys_1080, 0.01);
    // Only the height matters, so narrow frames cover 4K and 8K, which start further down the pyramid.
    for ([_]u32{ 720, 1440, 2160, 4320 }) |h| {
        try std.testing.expectApproxEqRel(phys_1080, try w3eBloomReach(&rig, &s, 256, h), 0.04);
    }
}

/// A camera `deg` to the right of the panel's normal, two metres away.
fn w3eSideCamera(deg: f32) [1]stage_mod.Keyframe {
    const a = deg * (std.math.pi / 180.0);
    return .{.{ .id = "side", .t_sec = 0.0, .camera = .{ .position = .{ 2.0 * @sin(a), 0.0, 2.0 * @cos(a) }, .target = .{ 0.0, 0.0, 0.0 } } }};
}

test "Wave 3E: a slab shows its metal side past the face at a raking angle, and only from the front" {
    var rig = try W3aRig.init();
    defer rig.deinit();
    const blue = [4]u8{ 0, 0, 230, 255 };
    try rig.png("blue.png", blue, blue);
    const states = [_]stage_mod.UiState{.{ .id = "b", .t_sec = 0.0, .source = "frames/blue.png" }};
    var objs = [_]stage_mod.StageObject{.{ .id = "b", .states = &states }};
    const raking = w3eSideCamera(55.0);
    const behind = w3eSideCamera(125.0);

    for (0..4) |case| {
        var s = flatTestStage("slab", &raking);
        s.stage.plane_width_m = 0.6;
        s.lens.focal_length_mm = 120.0;
        s.stage.corner_radius_px = if (case & 1 == 0) 0.0 else 40.0;
        if (case & 2 == 0) s.states = &states else s.objects = &objs;

        var flat: W3aRig.Shot = undefined;
        var slab: W3aRig.Shot = undefined;
        const h_flat = try rig.shoot(&s, 0.0, &flat);
        s.stage.thickness_mm = 14.0;
        const h_slab = try rig.shoot(&s, 0.0, &slab);
        try std.testing.expect(!std.mem.eql(u8, &h_flat, &h_slab));

        // The face is the only blue thing, and the metal the only thing with red in it.
        var metal: usize = 0;
        var rows: usize = 0;
        var interior: usize = 0;
        for (0..W3aRig.H) |y| {
            var face_end: usize = 0;
            var last_metal: usize = 0;
            for (0..W3aRig.W) |x| {
                const i = (y * W3aRig.W + x) * 4;
                if (flat[i + 2] > 200) {
                    face_end = x;
                    // The face keeps its look up to its antialiased rim.
                    const inside = for ([_]usize{ i - 4, i + 4, i - W3aRig.W * 4, i + W3aRig.W * 4 }) |n| {
                        if (flat[n + 2] < 228) break false;
                    } else true;
                    if (inside) {
                        interior += 1;
                        for (0..3) |c| try std.testing.expect(@abs(@as(i32, flat[i + c]) - @as(i32, slab[i + c])) <= 2);
                    }
                }
                if (slab[i] > 45) {
                    // Only the rim of a rounded corner mixes the two.
                    try std.testing.expect(flat[i + 2] < 225);
                    metal += 1;
                    last_metal = x;
                }
            }
            if (face_end > 0 and last_metal > face_end) rows += 1;
        }
        // 14 mm seen at 55 degrees is 11.5 mm wide, about 5 px, along a side about 150 px tall.
        try std.testing.expect(metal > 500 and metal < 1100);
        try std.testing.expect(rows > 125);
        try std.testing.expect(interior > 15000);

        // From behind the panel is flat: no metal, and the same picture.
        s.keyframes = &behind;
        _ = try rig.shoot(&s, 0.0, &slab);
        s.stage.thickness_mm = null;
        _ = try rig.shoot(&s, 0.0, &flat);
        var light = [2]f64{ 0.0, 0.0 };
        for (0..W3aRig.W * W3aRig.H) |i| {
            try std.testing.expect(slab[i * 4] < 4);
            light[0] += @floatFromInt(flat[i * 4 + 2]);
            light[1] += @floatFromInt(slab[i * 4 + 2]);
        }
        try std.testing.expect(light[0] > 1e6);
        try std.testing.expectApproxEqRel(light[0], light[1], 0.01);
    }

    // Shaped panels have no rectangular side to show.
    var s = flatTestStage("shaped", &raking);
    s.objects = &objs;
    objs[0].alpha_mode = "texture_alpha";
    var plain: W3aRig.Shot = undefined;
    var shot: W3aRig.Shot = undefined;
    _ = try rig.shoot(&s, 0.0, &plain);
    objs[0].thickness_mm = 14.0;
    objs[0].glass_depth_mm = 6.0;
    _ = try rig.shoot(&s, 0.0, &shot);
    try std.testing.expectEqualSlices(u8, &plain, &shot);
}

test "Wave 3E: slab facets stay in front of the camera's clip volume and close around the outline" {
    const model = cam_mod.modelMatrixFromPose(.{ 0.1, -0.2, 0.3 }, .{ 20.0, -35.0, 12.0 });
    var buf: [pipe_mod.MAX_SLAB_FACETS]pipe_mod.SlabFacet = undefined;
    var prng = std.Random.DefaultPrng.init(0x3E50);
    const rnd = prng.random();
    var drawn: usize = 0;
    for (0..400) |_| {
        const eye = [3]f32{ rnd.float(f32) * 3.0 - 1.5, rnd.float(f32) * 3.0 - 1.5, rnd.float(f32) * 3.0 - 1.0 };
        const view = cam_mod.lookAtWithRoll(eye, .{ 0.3, -0.1, 0.3 }, 7.0);
        const proj = cam_mod.perspectiveFromHalfTan(0.24, 16.0 / 9.0, pipe_mod.NEAR_PLANE_M, pipe_mod.FAR_PLANE_M);
        const facets = pipe_mod.buildSlabFacets(&buf, &model, &view, eye, 0.9, 0.5, 0.04, 0.014, 1080.0 / 0.48);
        // Any outline seen from outside has one visible run, so silhouette ends come in pairs.
        var ends: usize = 0;
        for (facets) |*f| {
            ends += @intCast(f.aa[0] + f.aa[1]);
            const clipped = pipe_mod.clipPlaneQuadToFrustum(f.quad[0], f.quad[1], &f.model_view, &proj);
            for (clipped.verts[0..clipped.count]) |v| {
                const clip = windowVertClipF32(v, f.quad[0], f.quad[1], &f.model_view, &proj, false);
                for (clip[0..3]) |c| try std.testing.expect(@abs(c) <= clip[3]);
                drawn += 1;
            }
        }
        try std.testing.expect(ends == 0 or ends == 2);
    }
    try std.testing.expect(drawn > 1000);
}

test "Wave 3E: cover glass shifts the picture towards a raking camera by Snell's law" {
    var rig = try W3aRig.init();
    defer rig.deinit();
    try rig.png("split.png", .{ 255, 0, 0, 255 }, .{ 0, 255, 0, 255 });
    const states = [_]stage_mod.UiState{.{ .id = "s", .t_sec = 0.0, .source = "frames/split.png" }};
    // Where red meets green on the centre row, in pixels.
    const seam = struct {
        fn f(px: *const W3aRig.Shot) !f64 {
            var prev: f64 = 1.0;
            for (60..W3aRig.W) |x| {
                const i = (90 * W3aRig.W + x) * 4;
                const d = @as(f64, @floatFromInt(px[i])) - @as(f64, @floatFromInt(px[i + 1]));
                if (d < 0.0 and prev > 0.0) return @as(f64, @floatFromInt(x)) - 1.0 + prev / (prev - d);
                prev = d;
            }
            return error.NoSeam;
        }
    }.f;

    for ([_]f32{ 0.0, 55.0, -55.0 }) |deg| {
        const camera = w3eSideCamera(deg);
        var s = flatTestStage("glass", &camera);
        s.states = &states;
        s.stage.plane_width_m = 0.3;
        s.lens.focal_length_mm = 200.0;
        var shot: W3aRig.Shot = undefined;
        const h_null = try rig.shoot(&s, 0.0, &shot);
        const bare = try seam(&shot);
        s.stage.glass_depth_mm = 0.0;
        var zero: W3aRig.Shot = undefined;
        const h_zero = try rig.shoot(&s, 0.0, &zero);
        try std.testing.expectEqualSlices(u8, &shot, &zero);
        try std.testing.expectEqualSlices(u8, &h_null, &h_zero);

        // The seam lies under the glass point where the bent ray leaves towards the camera.
        const view_angle: f64 = @as(f64, deg) * (std.math.pi / 180.0);
        const px_per_m = 0.5 * @as(f64, W3aRig.H) / (0.06 * 2.0);
        for ([_]f32{ 6.0, 14.0 }) |mm| {
            s.stage.glass_depth_mm = mm;
            const h_glass = try rig.shoot(&s, 0.0, &shot);
            try std.testing.expect(!std.mem.eql(u8, &h_null, &h_glass));
            const inside = std.math.asin(@sin(view_angle) / 1.5);
            const want = @as(f64, mm) * 0.001 * @tan(inside) * @cos(view_angle) * px_per_m;
            const got = try seam(&shot) - bare;
            try std.testing.expectApproxEqAbs(want, got, 0.12 + 0.05 * @abs(want));
            if (deg != 0.0 and mm == 6.0) try std.testing.expect(@abs(got) > 1.3);
        }
    }
}

/// `.cube` text of `n^3` entries, each computed from its grid position in `0..1`.
fn w3eCube(a: std.mem.Allocator, n: u32, header: []const u8, comptime f: fn ([3]f32) [3]f32) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    try out.writer.print("# made by a test\nTITLE \"w3e\"\n{s}LUT_3D_SIZE {d}\n\n", .{ header, n });
    for (0..n) |b| for (0..n) |g| for (0..n) |r| {
        var p: [3]f32 = undefined;
        for (&p, [_]usize{ r, g, b }) |*v, i| v.* = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n - 1));
        const c = f(p);
        try out.writer.print("{d:.6} {d:.6} {d:.6}\r\n", .{ c[0], c[1], c[2] });
    };
    return out.toOwnedSlice();
}

fn w3eSwap(p: [3]f32) [3]f32 {
    return .{ p[2], p[0], p[1] };
}

fn w3eWarm(p: [3]f32) [3]f32 {
    return .{ 0.2 + 0.8 * p[0], p[1], 0.5 * p[2] };
}

test "Wave 3E: the .cube parser reads domains and order, and rejects everything malformed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_]u32{ 2, 4, 65 }) |n| {
        const cube = try lut_mod.parse(a, try w3eCube(a, n, "DOMAIN_MIN -0.5 0 0.25\nDOMAIN_MAX 1.5 2 1e0\n", w3eSwap));
        try std.testing.expectEqual(n, cube.size);
        try std.testing.expectEqual([3]f32{ -0.5, 0.0, 0.25 }, cube.domain_min);
        try std.testing.expectEqual([3]f32{ 1.5, 2.0, 1.0 }, cube.domain_max);
        // Red varies fastest, and it was swapped into green.
        try std.testing.expectApproxEqAbs(1.0 / @as(f32, @floatFromInt(n - 1)), cube.rgb[1][1], 1e-5);
        try std.testing.expectEqual([3]f32{ 0.0, 0.0, 1.0 }, cube.rgb[n * (n - 1)]);
        try std.testing.expectEqual([3]f32{ 1.0, 0.0, 0.0 }, cube.rgb[n * n * (n - 1)]);
    }
    const plain = try lut_mod.parse(a, try std.mem.concat(a, u8, &.{ "\xEF\xBB\xBF", try w3eCube(a, 2, "", w3eSwap) }));
    try std.testing.expectEqual([3]f32{ 0.0, 0.0, 0.0 }, plain.domain_min);
    try std.testing.expectEqual([3]f32{ 1.0, 1.0, 1.0 }, plain.domain_max);
    const resolve = try lut_mod.parse(a, try w3eCube(a, 2, "LUT_3D_INPUT_RANGE 0.0 2.0\n", w3eSwap));
    try std.testing.expectEqual([3]f32{ 2.0, 2.0, 2.0 }, resolve.domain_max);

    const row = "0 0 0\n";
    const seven = row ++ row ++ row ++ row ++ row ++ row ++ row;
    const eight = seven ++ row;
    for ([_]struct { anyerror, []const u8 }{
        .{ error.MissingLutSize, "" },
        .{ error.MissingLutSize, "TITLE \"x\"\n" },
        .{ error.MissingLutSize, eight },
        .{ error.InvalidLutSize, "LUT_3D_SIZE\n" ++ eight },
        .{ error.InvalidLutSize, "LUT_3D_SIZE 1\n" ++ row },
        .{ error.InvalidLutSize, "LUT_3D_SIZE 66\n" ++ row },
        .{ error.InvalidLutSize, "LUT_3D_SIZE -2\n" ++ eight },
        .{ error.InvalidLutSize, "LUT_3D_SIZE 2 2\n" ++ eight },
        .{ error.InvalidLutSize, "LUT_3D_SIZE 99999999999\n" },
        .{ error.LutEntryCountMismatch, "LUT_3D_SIZE 2\n" ++ seven },
        .{ error.LutEntryCountMismatch, "LUT_3D_SIZE 2\n" ++ eight ++ row },
        .{ error.InvalidLutLine, "LUT_3D_SIZE 2\n" ++ seven ++ "0 0\n" },
        .{ error.InvalidLutLine, "LUT_3D_SIZE 2\n" ++ seven ++ "0 0 0 0\n" },
        .{ error.InvalidLutLine, "LUT_3D_SIZE 2\nLUT_3D_SIZE 2\n" ++ eight },
        .{ error.InvalidLutLine, "LUT_3D_SIZE 2\n" ++ eight ++ "DOMAIN_MAX 2 2 2\n" },
        .{ error.InvalidLutLine, "GAMMA 2.2\nLUT_3D_SIZE 2\n" ++ eight },
        .{ error.InvalidLutLine, "LUT_3D_SIZE 2\nnan 0 0\n" ++ seven },
        .{ error.InvalidLutNumber, "LUT_3D_SIZE 2\n" ++ seven ++ "0 0 0x1\n" },
        .{ error.InvalidLutNumber, "LUT_3D_SIZE 2\n" ++ seven ++ "0 1_0 0\n" },
        .{ error.InvalidLutNumber, "LUT_3D_SIZE 2\n" ++ seven ++ "0 0 zero\n" },
        .{ error.NonFiniteLutValue, "LUT_3D_SIZE 2\n" ++ seven ++ "0 nan 0\n" },
        .{ error.NonFiniteLutValue, "LUT_3D_SIZE 2\n" ++ seven ++ "0 -inf 0\n" },
        .{ error.NonFiniteLutValue, "LUT_3D_SIZE 2\n" ++ seven ++ "0 1e999 0\n" },
        .{ error.InvalidLutDomain, "LUT_3D_SIZE 2\nDOMAIN_MIN 1 0 0\n" ++ eight },
        .{ error.Unsupported1dLut, "LUT_1D_SIZE 2\n0 0 0\n1 1 1\n" },
    }) |case| {
        // `testing.allocator` also proves that a failed parse frees its table.
        try std.testing.expectError(case[0], lut_mod.parse(std.testing.allocator, case[1]));
    }

    // Nothing outside the project is ever opened.
    var s = stage_mod.makePreset("lut", .macro_reveal);
    for ([_][]const u8{ "", "/etc/look.cube", "../look.cube", "luts/../../look.cube", "C:\\look.cube", "luts\\look.cube" }) |bad| {
        s.film.lut_path = bad;
        try std.testing.expectError(error.InvalidLutPath, s.validate());
        try std.testing.expectError(error.InvalidLutPath, lut_mod.readProjectFile(a, ".", bad));
    }
    var proj = try TestProject.init(null);
    defer proj.deinit();
    try proj.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "real.cube", .data = try w3eCube(a, 2, "", w3eSwap) });
    _ = try lut_mod.parse(a, try lut_mod.readProjectFile(a, proj.dir_path, "real.cube"));
    try proj.tmp.dir.symLink(std.testing.io, "real.cube", "link.cube", .{});
    try std.testing.expectError(error.SymlinkNotAllowed, lut_mod.readProjectFile(a, proj.dir_path, "link.cube"));
    try std.testing.expectError(error.FileNotFound, lut_mod.readProjectFile(a, proj.dir_path, "missing.cube"));
}

test "Wave 3E: a film LUT grades the scene by its strength and leaves screen plates alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rig = try W3aRig.init();
    defer rig.deinit();
    try rig.png("scene.png", .{ 200, 100, 40, 255 }, .{ 30, 90, 220, 255 });
    try rig.png("plate.png", .{ 240, 180, 60, 255 }, .{ 240, 180, 60, 255 });
    const dir = rig.proj.tmp.dir;
    try dir.writeFile(std.testing.io, .{ .sub_path = "swap.cube", .data = try w3eCube(a, 2, "", w3eSwap) });
    try dir.writeFile(std.testing.io, .{ .sub_path = "warm.cube", .data = try w3eCube(a, 17, "", w3eWarm) });
    // Grid positions 0..1 now stand for inputs 0..2.
    try dir.writeFile(std.testing.io, .{ .sub_path = "wide.cube", .data = try w3eCube(a, 3, "DOMAIN_MAX 2 2 2\n", w3eSwap) });

    const st_scene = [_]stage_mod.UiState{.{ .id = "s", .t_sec = 0.0, .source = "frames/scene.png" }};
    const st_plate = [_]stage_mod.UiState{.{ .id = "p", .t_sec = 0.0, .source = "frames/plate.png" }};
    const objs = [_]stage_mod.StageObject{
        .{ .id = "scene", .plane_width_m = 1.4, .states = &st_scene },
        .{ .id = "title", .space = "screen", .plane_width_m = 0.25, .pose = .{ .position = .{ 0.0, 0.5, 0.0 } }, .states = &st_plate },
    };
    var s = flatTestStage("lut", &FLAT_TEST_CAMERA);
    s.objects = &objs;

    var bare: W3aRig.Shot = undefined;
    var shot: W3aRig.Shot = undefined;
    _ = try rig.shoot(&s, 0.0, &bare);
    s.film.lut_path = "swap.cube";
    s.film.lut_strength = 0.0;
    _ = try rig.shoot(&s, 0.0, &shot);
    try std.testing.expectEqualSlices(u8, &bare, &shot);
    try std.testing.expectEqual(@as(gl_mod.c.GLuint, 0), rig.pipeline.comp_lut_prog);

    const Look = struct { path: []const u8, strength: ?f32, grade: *const fn ([3]f32) [3]f32 };
    for ([_]Look{
        .{ .path = "swap.cube", .strength = 1.0, .grade = w3eSwap },
        .{ .path = "swap.cube", .strength = null, .grade = w3eSwap },
        .{ .path = "swap.cube", .strength = 0.4, .grade = w3eSwap },
        .{ .path = "warm.cube", .strength = 1.0, .grade = w3eWarm },
        .{ .path = "wide.cube", .strength = 1.0, .grade = struct {
            fn f(p: [3]f32) [3]f32 {
                return .{ 0.5 * p[2], 0.5 * p[0], 0.5 * p[1] };
            }
        }.f },
    }) |look| {
        s.film.lut_path = look.path;
        s.film.lut_strength = look.strength;
        _ = try rig.shoot(&s, 0.0, &shot);
        var graded: usize = 0;
        for (0..W3aRig.W * W3aRig.H) |i| {
            const x = i % W3aRig.W;
            const y = i / W3aRig.W;
            const before = bare[i * 4 ..][0..4];
            const after = shot[i * 4 ..][0..4];
            // The title covers 80 x 45 px around (160, 135).
            if (x >= 120 and x < 200 and y >= 113 and y < 157) {
                try std.testing.expectEqualSlices(u8, before, after);
                continue;
            }
            if (x >= 119 and x <= 200 and y >= 111 and y <= 158) continue; // its antialiased rim
            var in: [3]f32 = undefined;
            for (&in, before[0..3]) |*v, b| v.* = @as(f32, @floatFromInt(b)) / 255.0;
            const out = look.grade(in);
            const k = look.strength orelse 1.0;
            for (0..3) |c| {
                const want = 255.0 * (in[c] + (out[c] - in[c]) * k);
                try std.testing.expectApproxEqAbs(want, @as(f32, @floatFromInt(after[c])), 1.6);
            }
            graded += @intFromBool(before[0] > 20);
        }
        try std.testing.expect(graded > 20000);
    }

    // Only the finished-frame digest follows the LUT's content and strength: Passes 1-3 come before
    // the grade, so held frames reuse them. At strength 0 the content doesn't matter either.
    var media = try video_source.SceneMediaSet.init(std.testing.allocator, rig.proj.dir_path, &s, rig.caps, false);
    defer media.deinit(true);
    const eval = timeline_mod.evaluateWithAspects(&s, 0.0, 0, media.planeAspect(), media.object_aspects);
    var seen: [5]pipe_mod.FrameOpticalHashes = undefined;
    for ([_]f32{ 1.0, 0.5, 0.0, 1.0, 0.0 }, &seen, 0..) |strength, *digest, i| {
        s.film.lut_strength = strength;
        if (i == 3) media.lut.?.sha256[0] ^= 1;
        digest.* = rig.pipeline.computeSceneOpticalHashes(&s, &eval, &media, .film, W3aRig.quality, false);
        try std.testing.expectEqualSlices(u8, &seen[0].pass13, &digest.pass13);
        for (seen[0..i], 0..) |*prev, j| {
            try std.testing.expectEqual(i == 4 and j == 2, std.mem.eql(u8, &prev.pass4, &digest.pass4));
        }
    }
}

test "Wave 3E: segment cache, manifest and live reload follow the LUT file, slab and bloom mode" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var proj = try wave3cProject(false);
    defer proj.deinit();
    const swap = try w3eCube(a, 2, "", w3eSwap);
    try proj.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "look.cube", .data = swap });
    var loaded = try stage_mod.loadFromFile(allocator, proj.stage_path);
    defer loaded.deinit();
    var s = loaded.stage().*;
    s.film.lut_path = "look.cube";
    const opts = render_4k.RenderOptions{
        .project_dir = proj.dir_path,
        .out_path = try std.Io.Dir.path.join(a, &.{ proj.dir_path, "film.mp4" }),
        .manifest_path = try std.Io.Dir.path.join(a, &.{ proj.dir_path, "render-manifest.json" }),
        .dof_taps = 4,
        .use_cache = true,
    };
    try std.testing.expectEqual(@as(u64, 0), (try render_4k.renderVideo(allocator, &s, opts)).segments_cached);
    try std.testing.expectEqual(@as(u64, 1), (try render_4k.renderVideo(allocator, &s, opts)).segments_cached);

    const root = (try std.json.parseFromSliceLeaky(std.json.Value, a, try wave3cRead(a, opts.manifest_path.?), .{})).object;
    const listed = for (root.get("assets").?.array.items) |asset| {
        if (std.mem.eql(u8, asset.object.get("rel_path").?.string, "look.cube")) break asset.object;
    } else return error.LutMissingFromManifest;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(swap, &digest, .{});
    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(digest, .lower), listed.get("sha256").?.string);

    for (0..5) |change| {
        switch (change) {
            0 => try proj.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "look.cube", .data = try w3eCube(a, 2, "", w3eWarm) }),
            1 => s.film.lut_strength = 0.5,
            2 => s.film.bloom_scale_mode = "physical",
            3 => s.stage.thickness_mm = 12.0,
            else => s.stage.glass_depth_mm = 3.0,
        }
        try std.testing.expectEqual(@as(u64, 0), (try render_4k.renderVideo(allocator, &s, opts)).segments_cached);
    }

    // Studio and MCP reload their media when this changes.
    try stage_mod.saveAtomic(allocator, proj.stage_path, &s);
    var session = try watcher_mod.StageSession.init(allocator, proj.dir_path);
    defer session.deinit();
    const before = session.sources_hash;
    try proj.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "look.cube", .data = try w3eCube(a, 3, "", w3eWarm) });
    try std.testing.expect(session.pollExternalReload());
    try std.testing.expect(session.sources_hash != before);

    // A broken LUT fails the export and leaves the last film alone.
    const film = try wsrSha256File(opts.out_path);
    try proj.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "look.cube", .data = "LUT_3D_SIZE 2\n0 0 0\n" });
    try std.testing.expectError(error.LutEntryCountMismatch, render_4k.renderVideo(allocator, &s, opts));
    try std.testing.expectEqualSlices(u8, &film, &try wsrSha256File(opts.out_path));
}

test "Wave 3E: new settings validate, round-trip, and change nothing while unset or at their defaults" {
    const allocator = std.testing.allocator;
    const nan = std.math.nan(f32);
    var s = stage_mod.makePreset("w3e", .macro_reveal);
    const old = try stage_mod.serializeAlloc(allocator, &s);
    defer allocator.free(old);
    for ([_][]const u8{ "thickness_mm", "glass_depth_mm", "bloom_scale_mode", "lut_path", "lut_strength" }) |key| {
        try std.testing.expect(std.mem.find(u8, old, key) == null);
    }

    var objs = [_]stage_mod.StageObject{.{ .id = "o", .states = s.states }};
    s.objects = &objs;
    for ([_]struct { f32, anyerror, anyerror }{
        .{ -0.1, error.InvalidThickness, error.InvalidGlassDepth },
        .{ 50.1, error.InvalidThickness, error.InvalidGlassDepth },
        .{ nan, error.NonFiniteParameter, error.NonFiniteParameter },
    }) |case| {
        inline for (.{ &s.stage, &objs[0] }) |owner| {
            owner.thickness_mm = case[0];
            try std.testing.expectError(case[1], s.validate());
            owner.thickness_mm = null;
            owner.glass_depth_mm = case[0];
            try std.testing.expectError(case[2], s.validate());
            owner.glass_depth_mm = null;
        }
    }
    s.film.bloom_scale_mode = "percent";
    try std.testing.expectError(error.InvalidBloomScaleMode, s.validate());
    s.film.bloom_scale_mode = "physical";
    for ([_]f32{ -0.1, 1.1, nan }) |v| {
        s.film.lut_strength = v;
        try std.testing.expectError(if (std.math.isNan(v)) error.NonFiniteParameter else error.InvalidLutStrength, s.validate());
    }

    s.schema_version = stage_mod.SCHEMA_VERSION_V4;
    s.stage.thickness_mm = 50.0;
    s.stage.glass_depth_mm = 15.0;
    s.film.lut_path = "luts/look.cube";
    s.film.lut_strength = 0.5;
    objs[0].thickness_mm = 0.0;
    objs[0].glass_depth_mm = 2.5;
    const first = try stage_mod.serializeAlloc(allocator, &s);
    defer allocator.free(first);
    var loaded = try stage_mod.loadFromSlice(allocator, first);
    defer loaded.deinit();
    const second = try stage_mod.serializeAlloc(allocator, loaded.stage());
    defer allocator.free(second);
    try std.testing.expectEqualStrings(first, second);
    try std.testing.expect(std.mem.find(u8, first, "\"bloom_scale_mode\": \"physical\"") != null);
    // An object's own 0 turns the stage default off.
    try std.testing.expectEqual(@as(f32, 0.0), objs[0].effectiveThicknessMm(s.stage, s.surface));
    try std.testing.expectEqual(@as(f32, 2.5), objs[0].effectiveGlassDepthMm(s.stage, s.surface));

    // Spelled-out defaults draw the same bytes with the same programs as a stage without the fields.
    var rig = try W3aRig.init();
    defer rig.deinit();
    try rig.png("ui.png", .{ 250, 240, 230, 255 }, .{ 20, 60, 120, 255 });
    const states = [_]stage_mod.UiState{.{ .id = "u", .t_sec = 0.0, .source = "frames/ui.png" }};
    objs[0] = .{ .id = "o", .states = &states };
    for ([_]bool{ false, true }) |multi| {
        var look = stage_mod.makePreset("default-look", .hero_tilt);
        look.schema_version = stage_mod.SCHEMA_VERSION_V4;
        look.states = &states;
        look.cues = &.{};
        if (multi) look.objects = &objs;
        var unset: W3aRig.Shot = undefined;
        var spelled: W3aRig.Shot = undefined;
        const h_unset = try rig.shoot(&look, 0.5, &unset);
        look.stage.thickness_mm = 0.0;
        look.stage.glass_depth_mm = 0.0;
        look.film.bloom_scale_mode = "texel";
        look.film.lut_strength = 1.0;
        const h_spelled = try rig.shoot(&look, 0.5, &spelled);
        try std.testing.expectEqualSlices(u8, &unset, &spelled);
        try std.testing.expectEqualSlices(u8, &h_unset, &h_spelled);
    }
    try std.testing.expect(rig.onlyPlainPrograms());
    try std.testing.expectEqual(@as(gl_mod.c.GLuint, 0), rig.pipeline.win_slab_prog);
    try std.testing.expectEqual(@as(gl_mod.c.GLuint, 0), rig.pipeline.comp_lut_prog);
    try std.testing.expectEqual(@as(gl_mod.c.GLuint, 0), rig.pipeline.facet_vbo);
    for (rig.pipeline.bloom_x_fbo) |level| try std.testing.expectEqual([2]gl_mod.c.GLuint{ 0, 0 }, level);
}

// === Review R1 Fix Batch 3 tests ===

/// Runs an MCP `act` and checks which keyframe (if any) its override warning names.
fn r1b3Warning(srv: *mcp_server.McpServer, args: []const u8, expected_keyframe: ?[]const u8) !void {
    var res = try wsmCallTool(srv, "act", args);
    defer res.deinit();
    try std.testing.expect(!res.is_error);
    var payload = try wsmParse(res.text);
    defer payload.deinit();
    const warning = payload.value.object.get("warning");
    if (expected_keyframe) |id| {
        try std.testing.expectEqualStrings("overridden_by_keyframes", warning.?.string);
        try std.testing.expectEqualStrings(id, payload.value.object.get("overridden_by_keyframe").?.string);
    } else {
        try std.testing.expect(warning == null);
    }
}

test "Review R1 B3: set_param warns about a value a named look sets, and apply_to_keyframes takes effect over it" {
    const cam = FLAT_TEST_CAMERA[0].camera;
    const s = stage_mod.Stage{
        .schema_version = "0.4",
        .states = &.{.{ .id = "root", .source = "root.png", .t_sec = 0 }},
        .looks = &.{.{ .id = "warm", .exposure_ev = 1.5, .aperture_fstop = 1.4, .bloom_intensity = 0.9 }},
        .keyframes = &.{
            .{ .id = "plain", .t_sec = 0, .camera = cam },
            .{ .id = "look", .t_sec = 1, .camera = cam, .look = "warm" },
            .{ .id = "both", .t_sec = 2, .camera = cam, .look = "warm", .overrides = .{ .exposure_ev = 2.0, .axial_ca = 0.2 } },
        },
    };
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    var srv = try mcp_server.McpServer.initWithOptions(std.testing.allocator, proj.dir_path, .{ .attach_mode = .headless });
    defer srv.deinit();
    const cur = &srv.session.current;

    try std.testing.expectEqualStrings("look", agent_domain.findShadowingKeyframe(cur).?);
    try r1b3Warning(&srv,
        \\{"action":"set_param","param":"film.exposure_ev","value":-1,"apply_to_keyframes":false}
    , "look");
    try std.testing.expectEqual(@as(f32, 1.5), agent_domain.evalAt(&srv.session, 1.0).exposure_ev);

    try r1b3Warning(&srv,
        \\{"action":"set_param","param":"film.exposure_ev","value":-1,"apply_to_keyframes":true}
    , null);
    try std.testing.expect(agent_domain.findOverridingKeyframeForParam(cur, "film.exposure_ev") == null);
    for ([_]f64{ 0.0, 0.5, 1.0, 1.5, 2.0 }) |t| {
        const ev = agent_domain.evalAt(&srv.session, t);
        try std.testing.expectEqual(@as(f32, -1.0), ev.exposure_ev);
        // The rest of the look and the other overrides are left alone.
        if (t >= 1.0) try std.testing.expectEqual(@as(f32, 0.9), ev.bloom_intensity);
    }
    try std.testing.expect(cur.keyframes[0].overrides == null);
    try std.testing.expectEqualStrings("warm", cur.keyframes[1].look.?);
    try std.testing.expectEqual(@as(f32, 1.5), cur.findLook("warm").?.exposure_ev.?);
    try std.testing.expectEqual(@as(f32, 0.2), cur.keyframes[2].overrides.?.axial_ca.?);

    // The value written onto the keyframes hides the next base-only change, and says so.
    try r1b3Warning(&srv,
        \\{"action":"set_param","param":"film.exposure_ev","value":0.5}
    , "look");

    try r1b3Warning(&srv,
        \\{"action":"set_param","param":"lens.aperture_fstop","value":8,"apply_to_keyframes":true}
    , null);
    try std.testing.expectEqual(@as(f32, 8.0), agent_domain.evalAt(&srv.session, 1.0).aperture_fstop);
    try std.testing.expect(agent_domain.findShadowingKeyframe(cur) == null);
}

test "Review R1 B3: the first upsert_object on a single-plane stage keeps the root page as an object" {
    const s = stage_mod.Stage{
        .keyframes = &FLAT_TEST_CAMERA,
        .states = &.{
            .{ .id = "a", .source = "a.png", .t_sec = 0 },
            .{ .id = "b", .source = "b.png", .t_sec = 1 },
        },
    };
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    var srv = try mcp_server.McpServer.initWithOptions(std.testing.allocator, proj.dir_path, .{ .attach_mode = .headless });
    defer srv.deinit();
    const cur = &srv.session.current;

    // A refused object leaves the single-plane stage as it was.
    try wave2Act(&srv,
        \\{"action":"upsert_object","id":"card"}
    , "MissingSource");
    try std.testing.expect(cur.objects == null and cur.states.len == 2);

    try wave2Act(&srv,
        \\{"action":"upsert_object","id":"card","state_source":"card.png","position":[0,0,0.5]}
    , null);
    try wave2Act(&srv,
        \\{"action":"upsert_object","id":"badge","state_source":"badge.png"}
    , null);
    var disk = try stage_mod.loadFromFile(std.testing.allocator, proj.stage_path);
    defer disk.deinit();
    for ([_]*const stage_mod.Stage{ cur, disk.stage() }) |got| {
        try std.testing.expectEqual(@as(usize, 0), got.states.len);
        const objs = got.objects.?;
        try std.testing.expectEqual(@as(usize, 3), objs.len);
        for ([_][]const u8{ "page", "card", "badge" }, objs) |id, obj| try std.testing.expectEqualStrings(id, obj.id);
        try std.testing.expectEqual(@as(usize, 2), objs[0].states.len);
        try std.testing.expectEqualStrings("b.png", objs[0].states[1].source);
        try std.testing.expectEqual(@as(f64, 1.0), objs[0].states[1].t_sec);
    }
}

test "Review R1 B3: upsert_keyframe focus_object replaces a kept focus_distance_m, and a failed save leaves no undo entry" {
    const a = std.testing.allocator;
    const s = stage_mod.Stage{
        .schema_version = "0.4",
        .objects = &.{
            .{ .id = "page", .states = &.{.{ .id = "p", .source = "p.png", .t_sec = 0 }} },
            .{ .id = "card", .pose = .{ .position = .{ 0, 0, 0.5 } }, .states = &.{.{ .id = "c", .source = "c.png", .t_sec = 0 }} },
        },
        .keyframes = &.{.{ .id = "k", .t_sec = 0, .camera = FLAT_TEST_CAMERA[0].camera, .overrides = .{ .focus_distance_m = 9.0 } }},
    };
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    var srv = try mcp_server.McpServer.initWithOptions(a, proj.dir_path, .{ .attach_mode = .headless });
    defer srv.deinit();
    const cur = &srv.session.current;

    try wave2Act(&srv,
        \\{"action":"upsert_keyframe","id":"k","focus_object":"card"}
    , null);
    try std.testing.expect(cur.keyframes[0].overrides.?.focus_distance_m == null);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), agent_domain.evalAt(&srv.session, 0.0).focus_distance_m, 1e-4);

    // A distance given in the same call is kept, and clearing the target doesn't drop it.
    try wave2Act(&srv,
        \\{"action":"upsert_keyframe","id":"k","focus_object":"card","focus_distance_m":3}
    , null);
    try wave2Act(&srv,
        \\{"action":"upsert_keyframe","id":"k","focus_object":null}
    , null);
    try std.testing.expectEqual(@as(f32, 3.0), cur.keyframes[0].overrides.?.focus_distance_m.?);

    // Another program changed stage.json, so saveEdit's flush fails after its checkpoint.
    const session = &srv.session;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, proj.stage_path, a, .limited(1 << 20));
    defer a.free(bytes);
    const edited = try std.mem.concat(a, u8, &.{ bytes, "\n\n" });
    defer a.free(edited);
    try std.testing.expect(session.last_seen_mtime != 0);
    try stage_mod.writeBytesAtomic(proj.stage_path, edited);
    const undo_len = session.undo_stack.items.len;
    var args = try wsmParse(
        \\{"action":"delete_object","id":"card"}
    );
    defer args.deinit();
    var mode: pipe_mod.RenderMode = .film;
    var stage_cam: gizmos_mod.StageCamera = .{};
    var loupe: agent_domain.LoupeState = .{};
    try std.testing.expectError(error.ExternalConflict, agent_domain.executeAct(a, session, 0.0, &mode, &stage_cam, &loupe, args.value.object, true));
    try std.testing.expectEqual(undo_len, session.undo_stack.items.len);
    try std.testing.expectEqual(@as(usize, 2), cur.objects.?.len);
}

test "Review R1 B3: MCP edits object slab fields and film.lut_path" {
    const s = stage_mod.Stage{
        .schema_version = "0.3",
        .keyframes = &FLAT_TEST_CAMERA,
        .objects = &.{.{ .id = "page", .states = &.{.{ .id = "p", .source = "p.png", .t_sec = 0 }} }},
    };
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "thickness_mm", "glass_depth_mm" }) |field| {
        try std.testing.expect(std.mem.find(u8, agent_domain.SCHEMA_ACT, field) != null);
        var proj = try TestProject.init(&s);
        defer proj.deinit();
        var srv = try mcp_server.McpServer.initWithOptions(allocator, proj.dir_path, .{ .attach_mode = .headless });
        defer srv.deinit();
        const set = try std.fmt.allocPrint(allocator, "{{\"action\":\"upsert_object\",\"id\":\"page\",\"{s}\":2.5}}", .{field});
        defer allocator.free(set);
        try wave2Act(&srv, set, null);
        const cur = &srv.session.current;
        try std.testing.expectEqualStrings("0.4", cur.schema_version);
        const is_thickness = std.mem.eql(u8, field, "thickness_mm");
        try std.testing.expectEqual(@as(?f32, if (is_thickness) 2.5 else null), cur.objects.?[0].thickness_mm);
        try std.testing.expectEqual(@as(?f32, if (is_thickness) null else 2.5), cur.objects.?[0].glass_depth_mm);
        const too_big = try std.fmt.allocPrint(allocator, "{{\"action\":\"upsert_object\",\"id\":\"page\",\"{s}\":51}}", .{field});
        defer allocator.free(too_big);
        try wave2Act(&srv, too_big, if (is_thickness) "InvalidThickness" else "InvalidGlassDepth");
        const clear = try std.fmt.allocPrint(allocator, "{{\"action\":\"upsert_object\",\"id\":\"page\",\"{s}\":null}}", .{field});
        defer allocator.free(clear);
        try wave2Act(&srv, clear, null);
        try std.testing.expect(cur.objects.?[0].thickness_mm == null and cur.objects.?[0].glass_depth_mm == null);
    }

    var proj = try TestProject.init(&s);
    defer proj.deinit();
    var srv = try mcp_server.McpServer.initWithOptions(allocator, proj.dir_path, .{ .attach_mode = .headless });
    defer srv.deinit();
    const cur = &srv.session.current;
    try wave2Act(&srv,
        \\{"action":"set_param","param":"film.lut_path","value":null}
    , null);
    try std.testing.expectEqualStrings("0.3", cur.schema_version);
    for ([_][]const u8{ "\"\"", "\"/etc/look.cube\"", "\"../look.cube\"", "\"luts/../../look.cube\"" }) |bad| {
        const args = try std.fmt.allocPrint(allocator, "{{\"action\":\"set_param\",\"param\":\"film.lut_path\",\"value\":{s}}}", .{bad});
        defer allocator.free(args);
        try wave2Act(&srv, args, "InvalidLutPath");
    }
    try wave2Act(&srv,
        \\{"action":"set_param","param":"film.lut_path","value":3}
    , "ExpectedString");
    try wave2Act(&srv,
        \\{"action":"set_param","param":"film.lut_path","value":"luts/look.cube"}
    , null);
    // The stage owns its copy: the request it came from is freed by now.
    try std.testing.expectEqualStrings("luts/look.cube", cur.film.lut_path.?);
    try std.testing.expectEqualStrings("0.4", cur.schema_version);
    {
        var disk = try stage_mod.loadFromFile(allocator, proj.stage_path);
        defer disk.deinit();
        try std.testing.expectEqualStrings("luts/look.cube", disk.stage().film.lut_path.?);
    }
    try wave2Act(&srv,
        \\{"action":"set_param","param":"film.lut_path","value":null}
    , null);
    try std.testing.expect(cur.film.lut_path == null);
}

test "Review R1 B3: a live snapshot right after upsert_object renders the new object without a window repaint" {
    const allocator = std.testing.allocator;
    var probe = try initEglOrSkip();
    probe.deinit();

    var s = stage_mod.Stage{ .keyframes = &FLAT_TEST_CAMERA, .states = &.{.{ .id = "root", .source = "root.png", .t_sec = 0 }} };
    s.lens.aperture_fstop = 22.0;
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    for ([_][]const u8{ "root.png", "card.png" }, [_][4]u8{ .{ 30, 60, 230, 255 }, .{ 230, 40, 30, 255 } }) |name, rgba| {
        const p = try proj.path(&.{name});
        defer allocator.free(p);
        try writeSolidTestPng(allocator, p, 160, 90, rgba);
    }
    const sock_dir = try makeShortTestSockDir(allocator, "r1b3");
    defer {
        std.Io.Dir.cwd().deleteTree(std.testing.io, sock_dir) catch {};
        allocator.free(sock_dir);
    }

    const app = try studio_app.StudioApp.init(allocator, proj.dir_path);
    defer app.deinit();
    gl_mod.preferSyncSoftwareJit();
    var egl = try kiln.headless.egl.EglHeadless.init(.{ .width = 1280, .height = 720, .format = .rgba8 });
    defer egl.deinit();
    defer app.passes.releaseGl(true);
    const renderer = try kiln.gfx.renderer.Renderer.init(allocator, .{
        .fb_width = 1280,
        .fb_height = 720,
        .logical_width = 1280.0,
        .logical_height = 720.0,
    }, @embedFile("studio_atlas"));
    defer renderer.deinit();
    renderer.setMainFbo(egl.fbo);
    const layout_ctx = try kiln.layout.clay.LayoutContext.init(
        allocator,
        .{ .width = 1280.0, .height = 720.0, .max_elements = 4096 },
        kiln.text.atlas.TextAtlas.measureCallback,
        renderer.text_atlas,
    );
    defer layout_ctx.deinit();
    const host = try agent_bridge.LiveStudioHost.init(allocator, app, layout_ctx, .{
        .dir_override = sock_dir,
        .resilient = false,
        .renderer = renderer,
        .fb_w = 1280,
        .fb_h = 720,
        .logical_w = 1280.0,
        .logical_h = 720.0,
        .dpr = 1.0,
    });
    defer host.deinit();
    defer host.releaseGl(true);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    // One painted frame, like a window that was visible before it was covered.
    try host.handleCommandJson("{\"op\":\"snapshot\",\"png\":\"ui.png\"}", &out.writer);
    try std.testing.expect(app.vp.pipeline_ready and app.vp.media != null);
    const painted = app.vp.prepare_calls;

    const Shot = struct {
        fn center(h: *agent_bridge.LiveStudioHost, pr: *const TestProject, w: *std.Io.Writer.Allocating, name: []const u8) ![4]u8 {
            const a = std.testing.allocator;
            const png = try pr.path(&.{name});
            defer a.free(png);
            const req = try std.fmt.allocPrint(a, "{{\"op\":\"dolly_snapshot\",\"args\":{{\"png_path\":{f},\"mode\":\"film\",\"width\":320,\"height\":180,\"dof_taps\":4}}}}", .{std.json.fmt(png, .{})});
            defer a.free(req);
            w.clearRetainingCapacity();
            try h.handleCommandJson(req, &w.writer);
            if (agent_bridge.responseIsError(a, w.written())) return error.LiveSnapshotFailed;
            var img = try png_io.loadPng(a, png);
            defer img.deinit(a);
            return img.pixels[(90 * 320 + 160) * 4 ..][0..4].*;
        }
    };
    const before = try Shot.center(host, &proj, &out, "before.png");
    try std.testing.expect(before[2] > before[0]);

    out.clearRetainingCapacity();
    try host.handleCommandJson(
        \\{"op":"dolly_act","args":{"action":"upsert_object","id":"card","state_source":"card.png","plane_width_m":0.4,"position":[0,0,0.3]}}
    , &out.writer);
    try std.testing.expect(!agent_bridge.responseIsError(allocator, out.written()));
    try std.testing.expect(app.vp.loaded_sources_hash != app.session.sources_hash);

    const after = try Shot.center(host, &proj, &out, "after.png");
    try std.testing.expect(after[0] > after[2]);
    try std.testing.expectEqual(app.session.sources_hash, app.vp.loaded_sources_hash);
    try std.testing.expectEqual(@as(usize, 2), app.vp.media.?.objects.len);
    try std.testing.expectEqual(painted, app.vp.prepare_calls);

    // A missing source says so, keeps what was loaded, and the next good edit recovers.
    out.clearRetainingCapacity();
    try host.handleCommandJson(
        \\{"op":"dolly_act","args":{"action":"upsert_object","id":"card","state_source":"missing.png"}}
    , &out.writer);
    try std.testing.expectError(error.LiveSnapshotFailed, Shot.center(host, &proj, &out, "missing-out.png"));
    try std.testing.expect(std.mem.find(u8, out.written(), "LiveGpuNotReady") == null);
    try std.testing.expect(app.vp.media != null);
    out.clearRetainingCapacity();
    try host.handleCommandJson(
        \\{"op":"dolly_act","args":{"action":"upsert_object","id":"card","state_source":"card.png"}}
    , &out.writer);
    const again = try Shot.center(host, &proj, &out, "again.png");
    try std.testing.expectEqualSlices(u8, &after, &again);
}

// === Review R1 Fix Batch 1 tests ===

const cut_sheet_mod = @import("export/cut_sheet.zig");

fn r1Run(a: std.mem.Allocator, argv: []const []const u8) !void {
    const res = std.process.run(a, std.testing.io, .{ .argv = argv }) catch |err| return skipIfToolMissing(err);
    try std.testing.expect(res.term == .exited and res.term.exited == 0);
}

test "Review R1: a film that misses a cue is published on request, and the Studio export offers it with its checks" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var proj = try wave3cProject(true);
    defer proj.deinit();
    const film = try std.Io.Dir.path.join(a, &.{ proj.dir_path, "film.mp4" });
    const manifest = try std.Io.Dir.path.join(a, &.{ proj.dir_path, "manifest.json" });
    const opts = render_4k.RenderOptions{ .project_dir = proj.dir_path, .out_path = film, .manifest_path = manifest, .dof_taps = 4, .publish_on_verify_fail = true };
    try std.testing.expectError(error.CueVerificationFailed, render_4k.run(allocator, opts));
    try std.testing.expectEqual(480, (try video_source.probeVideo(a, film)).width);
    // The manifest describes the published film and says it failed.
    const root = (try std.json.parseFromSliceLeaky(std.json.Value, a, try wave3cRead(a, manifest), .{})).object;
    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(try wsrSha256File(film), .lower), root.get("output").?.object.get("sha256").?.string);
    const verification = root.get("verification").?.object;
    try std.testing.expect(verification.get("ran").?.bool and !verification.get("passed").?.bool);

    // Stands in for `dolly render`: leaves that film and report behind only when asked to publish.
    const stub = try std.Io.Dir.path.join(a, &.{ proj.dir_path, "fake-dolly.sh" });
    try safe_fs.writeFileAtomicNoSymlink(stub,
        \\#!/bin/sh
        \\root="$2"; keep=0
        \\while [ $# -gt 0 ]; do
        \\  case "$1" in --out) out="$2"; shift ;; --publish-on-verify-fail) keep=1 ;; esac
        \\  shift
        \\done
        \\cp "$root/verify-cues.json" "$root/out/verify-cues.json"
        \\[ $keep = 1 ] && cp "$root/film.mp4" "$out"
        \\exit 1
        \\
    );
    try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(try a.dupeSentinel(u8, stub, 0), 0o755));
    var job = export_job.ExportJob.init(allocator);
    defer job.deinit();
    job.renderer_exe = stub;
    try job.start(proj.dir_path, "studio.mp4", try wave3cRead(a, proj.stage_path));
    while (!job.poll()) try std.testing.io.sleep(.fromMilliseconds(5), .awake);
    try std.testing.expectEqual(export_job.Phase.done, job.getPhase());
    try std.testing.expect(job.result.has_report and !job.result.all_passed);
    try std.testing.expectEqual(1, job.result.cue_count);
    try std.testing.expect(!job.result.cues[0].passed);
    try std.testing.expectEqualStrings("beat", job.result.cues[0].id());
    try std.testing.expectEqualSlices(u8, &(try wsrSha256File(film)), &(try wsrSha256File(job.out_path.?)));
}

test "Review R1: no export output may overwrite the stage, its media or a remux source" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = stage_mod.makePreset("collide", .macro_reveal);
    s.schema_version = stage_mod.SCHEMA_VERSION_V4;
    s.states = &.{ .{ .id = "a", .source = "frames/a.png", .t_sec = 0 }, .{ .id = "f", .source = "frames/frame_000000.png", .t_sec = 1 } };
    s.surface.mask = "frames/mask.png";
    s.film.lut_path = "look.cube";
    s.audio = .{ .path = "bed.wav" };
    s.cues = &.{};
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const io = std.testing.io;
    try proj.tmp.dir.createDir(io, "frames", .default_dir);
    try proj.tmp.dir.symLink(io, "frames", "alias", .{});
    const inputs = [_][]const u8{ "frames/a.png", "frames/frame_000000.png", "frames/mask.png", "look.cube", "bed.wav", "snapshot.json", "source.mp4" };
    for (inputs) |name| try proj.tmp.dir.writeFile(io, .{ .sub_path = name, .data = if (std.mem.eql(u8, name, "snapshot.json")) try wave3cRead(a, proj.stage_path) else name });
    const stage_before = try wave3cRead(a, proj.stage_path);
    const root = proj.dir_path;
    const film = try std.Io.Dir.path.join(a, &.{ root, "out", "film.mp4" });
    const snapshot = try std.Io.Dir.path.join(a, &.{ root, "snapshot.json" });

    for (inputs[0..6] ++ [_][]const u8{ "stage.json", "frames/../stage.json", "alias/a.png" }) |name| {
        const target = try std.fmt.allocPrint(a, "{s}/{s}", .{ root, name });
        const base = render_4k.RenderOptions{ .project_dir = root, .out_path = film, .stage_path = snapshot, .dof_taps = 4 };
        var out = base;
        out.out_path = target;
        var still = out;
        still.still_frame = 0;
        var manifest = base;
        manifest.manifest_path = target;
        var report = base;
        report.verify_report_path = target;
        for ([_]render_4k.RenderOptions{ out, still, manifest, report }) |opts|
            try std.testing.expectError(error.OutputPathCollision, render_4k.run(allocator, opts));
    }
    // A sequence replaces `frame_DDDDDD.png`, here a source.
    try std.testing.expectError(error.OutputPathCollision, render_4k.run(allocator, .{
        .project_dir = root,
        .out_path = try std.Io.Dir.path.join(a, &.{ root, "frames" }),
        .codec = .png_seq,
    }));
    // Only the film may replace the clip it was remuxed from.
    const source = try std.Io.Dir.path.join(a, &.{ root, "source.mp4" });
    try std.testing.expectError(error.OutputPathCollision, render_4k.remuxAudioWithOptions(allocator, source, .{ .project_dir = root, .out_path = film, .manifest_path = source }));
    try std.testing.expectError(error.OutputPathCollision, render_4k.remuxAudioWithOptions(allocator, source, .{ .project_dir = root, .out_path = film, .verify_report_path = source }));

    try std.testing.expectEqualStrings(stage_before, try wave3cRead(a, proj.stage_path));
    for (inputs) |name| if (!std.mem.eql(u8, name, "snapshot.json"))
        try std.testing.expectEqualStrings(name, try proj.tmp.dir.readFileAlloc(io, name, a, .limited(1024)));
    try std.testing.expectError(error.FileNotFound, proj.tmp.dir.statFile(io, "out", .{}));
}

test "Review R1: a PNG sequence may still go into a folder that holds other sources" {
    const allocator = std.testing.allocator;
    var proj = try wave3cProject(false);
    defer proj.deinit();
    _ = try render_4k.run(allocator, .{ .project_dir = proj.dir_path, .out_path = proj.dir_path, .codec = .png_seq, .width = 160, .height = 90, .dof_taps = 4 });
    _ = try proj.tmp.dir.statFile(std.testing.io, "frame_000005.png", .{});
}

test "Review R1: saveAtomic never replaces a project with a stage too big to reopen" {
    const allocator = std.testing.allocator;
    var s = stage_mod.makePreset("", .macro_reveal);
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const empty = try stage_mod.serializeAlloc(allocator, &s);
    defer allocator.free(empty);
    const name = try allocator.alloc(u8, stage_mod.MAX_STAGE_JSON_BYTES - empty.len);
    defer allocator.free(name);
    @memset(name, 'n');

    // The largest stage that saves also loads.
    s.meta.name = name[1..];
    try stage_mod.saveAtomic(allocator, proj.stage_path, &s);
    var loaded = try stage_mod.loadFromFile(allocator, proj.stage_path);
    loaded.deinit();
    const before = try wsrSha256File(proj.stage_path);

    s.meta.name = name;
    try std.testing.expectError(error.StageTooLarge, stage_mod.saveAtomic(allocator, proj.stage_path, &s));
    try std.testing.expectEqualSlices(u8, &before, &(try wsrSha256File(proj.stage_path)));
}

test "Review R1: single-plane stages reject focus and anchors that name an object" {
    var s = stage_mod.makePreset("dangling", .macro_reveal);
    s.schema_version = stage_mod.SCHEMA_VERSION_V4;
    try s.validate();
    s.lens.focus_object = "ghost";
    try std.testing.expectError(error.UnknownFocusObject, s.validate());
    s.lens.focus_object = null;
    var kfs = [_]stage_mod.Keyframe{FLAT_TEST_CAMERA[0]};
    kfs[0].overrides = .{ .focus_object = "ghost" };
    const keyframes = s.keyframes;
    s.keyframes = &kfs;
    try std.testing.expectError(error.UnknownFocusObject, s.validate());
    s.keyframes = keyframes;
    s.anchors = &.{.{ .id = "cta", .object_id = "ghost", .uv_bounds = .{ 0.1, 0.1, 0.2, 0.2 } }};
    try std.testing.expectError(error.UnknownAnchorObject, s.validate());
    s.anchors = &.{.{ .id = "cta", .uv_bounds = .{ 0.1, 0.1, 0.2, 0.2 } }};
    try s.validate();
}

test "Review R1: a remux manifest describes the delivered stream, not the flags or the stage" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = flatTestStage("remux", &FLAT_TEST_CAMERA);
    s.cues = &.{};
    s.states = &.{.{ .id = "a", .source = "a.png", .t_sec = 0 }};
    s.audio = .{ .path = "bed.wav" };
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const at = struct {
        fn at(arena_a: std.mem.Allocator, p: *const TestProject, name: []const u8) ![]const u8 {
            return std.Io.Dir.path.join(arena_a, &.{ p.dir_path, name });
        }
    }.at;
    try writeSolidTestPng(allocator, try at(a, &proj, "a.png"), 96, 54, .{ 200, 110, 180, 255 });
    const bed = try audio_wav.StereoBuffer.initZero(a, 48000);
    try audio_wav.writeWavF32(a, try at(a, &proj, "bed.wav"), &bed);
    const manifest = try at(a, &proj, "manifest.json");
    const source = try at(a, &proj, "source.mp4");
    try r1Run(a, &.{ "ffmpeg", "-y", "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=160x90:r=30000/1001", "-frames:v", "20", "-c:v", "mpeg4", source });
    _ = try render_4k.remuxAudioWithOptions(allocator, source, .{
        .project_dir = proj.dir_path,
        .out_path = try at(a, &proj, "film.mp4"),
        .manifest_path = manifest,
        .verify_cues = false,
    });
    const settings = (try std.json.parseFromSliceLeaky(std.json.Value, a, try wave3cRead(a, manifest), .{})).object.get("settings").?.object;
    try std.testing.expect(settings.get("remux").?.bool);
    try std.testing.expectEqualStrings("mpeg4", settings.get("codec").?.string);
    try std.testing.expectEqual(160, settings.get("width").?.integer);
    try std.testing.expectEqual(90, settings.get("height").?.integer);
    try std.testing.expectApproxEqAbs(30000.0 / 1001.0, try jsonFloat(settings.get("fps").?), 1e-3);
    try std.testing.expectEqual(20, settings.get("frame_end").?.integer);
    try std.testing.expect(settings.get("dof_taps").? == .null);
}

test "Review R1: cut sheet measures CoC on the front object, not the z=0 plane" {
    const allocator = std.testing.allocator;
    var egl = try initEglOrSkip();
    egl.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = flatTestStage("lifted", &FLAT_TEST_CAMERA);
    s.cues = &.{};
    s.lens.aperture_fstop = 1.4;
    const still = [_]stage_mod.UiState{.{ .id = "a", .source = "a.png", .t_sec = 0 }};
    s.objects = &.{
        .{ .id = "page", .states = &still },
        .{ .id = "card", .states = &still, .pose = .{ .position = .{ 0, 0, 0.5 } } },
    };
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const png = try std.Io.Dir.path.join(a, &.{ proj.dir_path, "a.png" });
    try writeSolidTestPng(allocator, png, 96, 54, .{ 200, 110, 180, 255 });
    const report = try std.Io.Dir.path.join(a, &.{ proj.dir_path, "sheet.json" });
    var coc: [2]f64 = undefined;
    for ([_][]const u8{ "card", "page" }, &coc) |focus, *out| {
        s.lens.focus_object = focus;
        s.lens.focus_point_uv = .{ 0.5, 0.5 };
        try cut_sheet_mod.renderCutSheet(allocator, proj.dir_path, &s, .{
            .out_path = try std.Io.Dir.path.join(a, &.{ proj.dir_path, "sheet.png" }),
            .report_path = report,
            .max_tiles = 1,
            .tile_width = 160,
            .tile_height = 90,
            .dof_taps = 4,
        });
        const root = (try std.json.parseFromSliceLeaky(std.json.Value, a, try wave3cRead(a, report), .{})).object;
        out.* = try jsonFloat(root.get("tiles").?.array.items[0].object.get("center_coc_px").?);
    }
    // In focus on the card; the card is well in front of focus on the page behind it.
    try std.testing.expectApproxEqAbs(0.0, coc[0], 0.05);
    try std.testing.expect(coc[1] < -1.0);
}

test "Review R1: validate reports later problems after a bad LUT" {
    var s = stage_mod.makePreset("bad-lut", .macro_reveal);
    s.schema_version = stage_mod.SCHEMA_VERSION_V4;
    s.states = &.{.{ .id = "a", .source = "a.png", .t_sec = 0 }};
    s.film.lut_path = "bad.cube";
    s.audio = .{ .path = "gone.wav" };
    s.cues = &.{.{ .id = "late", .kind = "state_cut", .t_sec = s.meta.duration_sec + 1, .expect = .{ .state_id = "nope" } }};
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const png = try proj.path(&.{"a.png"});
    defer std.testing.allocator.free(png);
    try writeSolidTestPng(std.testing.allocator, png, 16, 9, .{ 1, 2, 3, 255 });
    try proj.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bad.cube", .data = "not a lut" });
    var report = try W2dReport.run(proj.dir_path, false);
    defer report.parsed.deinit();
    try report.expect(&.{
        "error invalid_lut film.lut_path",
        "error missing_asset audio.path",
        "error unresolved_state_id cues[0].expect.state_id",
        "warning cues_past_end cues",
    });
}

// === Review R1 Fix Batch 2 tests ===

test "Review R1 Batch 2: capture recipes keep typed paths and waits without persisting URL secrets" {
    const a = std.testing.allocator;
    var proj = try TestProject.init(null);
    defer proj.deinit();
    const cap = [_]capture_mod.CapturedState{.{ .id = "page", .label = "Page", .rel_path = "frames/page.png", .t_sec = 0 }};
    const Case = struct { input: []const u8, stored: ?[]const u8 };
    for ([_]Case{
        .{ .input = "./demo/index.html", .stored = "./demo/index.html" },
        .{ .input = "https://example.test/@me?token=secret#extra", .stored = "https://example.test/@me" },
        .{ .input = "file:///demo.html#access_token=secret", .stored = "file:///demo.html" },
        .{ .input = "about:blank#access_token=secret", .stored = "about:blank" },
        .{ .input = "https://user:secret@example.test/app", .stored = null },
    }) |case| {
        try capture_mod.syncCapture(a, .{ .project_dir = proj.dir_path, .url = case.input, .wait_ms = 37 }, &cap, &.{}, null);
        var loaded = try stage_mod.loadFromFile(a, proj.stage_path);
        defer loaded.deinit();
        const s = loaded.stage();
        const bytes = try stage_mod.serializeAlloc(a, s);
        defer a.free(bytes);
        try std.testing.expect(std.mem.find(u8, bytes, "secret") == null);
        try std.testing.expectEqualStrings("frames/page.png", s.states[0].source);
        if (case.stored) |url| {
            try std.testing.expectEqualStrings(url, s.capture.?.url);
            try std.testing.expectEqual(37, (try capture_mod.retakeOptions(s, .{})).wait_ms);
            var legacy = s.*;
            legacy.capture.?.wait_ms = null;
            try std.testing.expectEqual(800, (try capture_mod.retakeOptions(&legacy, .{})).wait_ms);
        } else try std.testing.expect(s.capture == null);
    }
}

test "Review R1 Batch 2: selecting the second clip keeps its owner, file, cut and stage time" {
    const a = std.testing.allocator;
    const objects = [_]stage_mod.StageObject{
        .{ .id = "page", .states = &W2B_PAGE_STATES },
        .{ .id = "panel", .states = &.{
            .{ .id = "intro", .t_sec = 0, .source = "frames/01-intro.mov" },
            .{ .id = "detail", .t_sec = 2.5, .source = "frames/02-detail.mov" },
        } },
    };
    var s = w2bStage(&objects);
    s.schema_version = "0.4";
    s.capture = .{ .url = "demo.html", .wait_ms = 0 };
    s.cues = &.{.{ .id = "detail", .t_sec = 2.5, .kind = "state_cut", .expect = .{ .state_id = "detail" } }};
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const opts = try capture_mod.retakeOptions(&s, .{ .project_dir = proj.dir_path, .clip_id = "detail" });
    try std.testing.expectEqualStrings("panel", opts.object_id.?);
    const cfg = try capture_mod.serializeConfigJson(a, opts, "frames");
    defer a.free(cfg);
    const json = try std.json.parseFromSlice(std.json.Value, a, cfg, .{});
    defer json.deinit();
    const clip = json.value.object.get("retakeClip").?.object;
    try std.testing.expectEqual(0, json.value.object.get("waitMs").?.integer);
    try std.testing.expectEqualStrings("02-detail.mov", clip.get("file").?.string);
    try std.testing.expectEqual(2.5, clip.get("t_sec").?.float);
    var summary = capture_mod.RetakeSummary{};
    defer summary.deinit(a);
    try capture_mod.syncCapture(a, opts, &.{.{ .id = "detail", .label = "New", .rel_path = "frames/02-detail.mov", .t_sec = 2.5, .is_clip = true }}, &.{}, &summary);
    var loaded = try stage_mod.loadFromFile(a, proj.stage_path);
    defer loaded.deinit();
    const after = loaded.stage();
    try std.testing.expectEqual(1, after.objects.?[0].states.len);
    try std.testing.expectEqualStrings("New", after.objects.?[1].states[1].label.?);
    try std.testing.expectEqualStrings("detail", after.cues[0].id);
    try std.testing.expect(after.capture.?.clip_id == null);
    var single = s;
    single.objects = null;
    single.states = objects[1].states;
    try std.testing.expectError(error.UnknownCaptureObject, capture_mod.retakeOptions(&single, .{ .clip_id = "detail", .object_id = "missing" }));
    const root = try capture_mod.retakeOptions(&single, .{ .clip_id = "detail" });
    try std.testing.expect(root.object_id == null);
    try std.testing.expectEqual(2.5, root.retake_clip.?.t_sec);
}

test "Review R1 Batch 2: resizing crops preserve pixel scale and page alignment at both edges" {
    const a = std.testing.allocator;
    var proj = try TestProject.init(null);
    defer proj.deinit();
    const frames = [_]capture_mod.SubjectFrame{
        .{ .frame = 0, .t_sec = 0, .visible = true, .bounds = .{ 0, 0, 0.125, 0.125 } },
        .{ .frame = 1, .t_sec = 1, .visible = true, .bounds = .{ 0.25, 0.25, 0.75, 0.5 } },
        .{ .frame = 2, .t_sec = 2, .visible = true, .bounds = .{ 0.75, 0.875, 1, 1 } },
    };
    const layer = capture_mod.Subject{ .id = "item", .selector = "#item", .mode = "crop", .frames = frames[0..2], .rel_path = "frames/full.mov", .z_lift_m = 0 };
    var second = layer;
    second.frames = frames[2..];
    second.rel_path = "frames/next.mov";
    const clips = [_]capture_mod.CapturedState{
        .{ .id = "demo", .label = "Demo", .rel_path = "frames/full.plate.mov", .t_sec = 0, .is_clip = true, .subjects = &.{layer} },
        .{ .id = "next", .label = "Next", .rel_path = "frames/next.plate.mov", .t_sec = 2, .is_clip = true, .subjects = &.{second} },
    };
    try capture_mod.syncCapture(a, .{ .project_dir = proj.dir_path, .url = "demo.html" }, &clips, &.{}, null);
    var loaded = try stage_mod.loadFromFile(a, proj.stage_path);
    defer loaded.deinit();
    const opts = try capture_mod.retakeOptions(loaded.stage(), .{ .project_dir = proj.dir_path, .clip_id = "next" });
    try std.testing.expectEqualStrings("page", opts.object_id.?);
    var summary = capture_mod.RetakeSummary{};
    defer summary.deinit(a);
    try capture_mod.syncCapture(a, opts, clips[1..], &.{}, &summary);
    var retaken = try stage_mod.loadFromFile(a, proj.stage_path);
    defer retaken.deinit();
    try std.testing.expectEqual(@as(f64, 0), retaken.stage().anchors.?[0].t_sec.?);
    const obj = retaken.stage().objects.?[1];
    try std.testing.expectEqual(@as(f32, 1), obj.opacity.?);
    try std.testing.expectEqual(loaded.stage().objects.?[1].uv_rect, obj.uv_rect);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), obj.plane_width_m.?, 1e-6);
    for (frames) |frame| {
        const ev = timeline_mod.evaluateObject(&obj, frame.t_sec);
        const uv = ev.uv_rect;
        const b = frame.bounds.?;
        try std.testing.expect(uv[0] <= b[0] and uv[1] <= b[1] and uv[2] >= b[2] and uv[3] >= b[3]);
        try std.testing.expectApproxEqAbs(@as(f32, 0.5), uv[2] - uv[0], 1e-6);
        try std.testing.expectApproxEqAbs(@as(f32, 0.25), uv[3] - uv[1], 1e-6);
        try std.testing.expectApproxEqAbs((uv[0] - 0.5) * 1.6, ev.pose.position[0] - 0.4, 1e-6);
        try std.testing.expectApproxEqAbs((0.5 - uv[1]) * 0.9, ev.pose.position[1] + 0.1125, 1e-6);
    }
}

test "Review R1 Batch 2: bundle collisions precede writes and zero-lift layers show only between cuts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const objects = [_]stage_mod.StageObject{
        .{ .id = "page", .states = &.{
            .{ .id = "intro", .t_sec = 0, .source = "frames/intro.png" },
            .{ .id = "outro", .t_sec = 4, .source = "frames/outro.png" },
        } },
        .{ .id = "card", .states = &W2B_CARD_STATES },
    };
    var s = w2bStage(&objects);
    s.schema_version = "0.4";
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const bundle = try std.Io.Dir.path.join(a, &.{ proj.dir_path, "bundle" });
    try safe_fs.ensureDirPath(bundle);
    const px: [16 * 8 * 4]u8 = @splat(200);
    try kiln.headless.png.writePng(a, try std.Io.Dir.path.join(a, &.{ bundle, "page.png" }), 16, 8, &px);
    try safe_fs.writeFileAtomicNoSymlink(try std.Io.Dir.path.join(a, &.{ bundle, "demo.events.json" }),
        \\{"version":2,"clip_id":"demo","file":"page.png","fps":30,"frames":30,
        \\ "layers":[{"id":"card","file":"page.png","bounds":[0.5,0.25,0.75,0.5]}]}
    );
    const opts = direct_mod.ImportOptions{ .project_dir = proj.dir_path, .bundle_dir = bundle, .at_sec = 2 };
    var diag = direct_mod.Diagnostics{};
    try std.testing.expectError(error.ObjectIdCollision, direct_mod.importBundle(a, opts, &diag));
    try std.testing.expectError(error.FileNotFound, proj.tmp.dir.statFile(std.testing.io, "frames", .{}));
    try std.testing.expectEqualStrings(try stage_mod.serializeAlloc(a, &s), try proj.tmp.dir.readFileAlloc(std.testing.io, "stage.json", a, .unlimited));

    s.objects = objects[0..1];
    try stage_mod.saveAtomic(a, proj.stage_path, &s);
    try proj.tmp.dir.createDir(std.testing.io, "frames", .default_dir);
    const dst = try std.Io.Dir.path.join(a, &.{ proj.dir_path, "frames", "demo-card.png" });
    try safe_fs.writeFileAtomicNoSymlink(dst, "authored");
    try std.testing.expectError(error.InvalidBundle, direct_mod.importBundle(a, opts, &diag));
    try std.testing.expectError(error.FileNotFound, proj.tmp.dir.statFile(std.testing.io, "frames/demo.png", .{}));
    try std.testing.expectEqualStrings("authored", try proj.tmp.dir.readFileAlloc(std.testing.io, "frames/demo-card.png", a, .unlimited));
    try proj.tmp.dir.deleteFile(std.testing.io, "frames/demo-card.png");
    for (0..2) |_| {
        _ = try direct_mod.importBundle(a, opts, &diag);
        var loaded = try stage_mod.loadFromFile(a, proj.stage_path);
        const objs = loaded.stage().objects.?;
        try std.testing.expectEqual(@as(f32, -0.0002), objs[0].pose.position[2]);
        for ([_]f64{ 0, 1.99, 2, 3.99, 4 }, [_]f32{ 0, 0, 1, 1, 0 }) |t, opacity| {
            const ev = timeline_mod.evaluateObject(&objs[1], t);
            try std.testing.expectEqual(opacity, ev.opacity);
            try std.testing.expectEqual(@as(f32, 0), ev.pose.position[2]);
            try std.testing.expectEqual(objs[1].pose.position, ev.pose.position);
        }
    }
}

test "Review R1 Batch 2: orbit starts at the retimed capture event and arcs only into its destination" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag = direct_mod.Diagnostics{};
    var s = w2bStage(null);
    s.states = &.{.{ .id = "ui", .t_sec = 2, .source = "frames/ui.mov", .in_sec = 0.5, .rate = 2 }};
    const m = try direct_mod.parseEventsManifest(a, W2B_EVENTS, "ui.events.json", &diag);
    const script = try direct_mod.parseShotScript(a,
        \\{"shots":[{"id":"turn","at":"ix.ui.click.run","subject":"@frame","move":"orbit","duration_sec":1},
        \\          {"id":"rest","at":4,"subject":"@frame"}]}
    , &diag);
    const out = (try direct_mod.compileShots(a, .{ .stage = &s, .manifests = &.{m} }, &script, &diag)).stage;
    try std.testing.expectEqualStrings("0.4", out.schema_version);
    try std.testing.expectEqual(1.5, s.cues[0].t_sec);
    try std.testing.expectEqual(2.5, out.keyframes[0].t_sec);
    try std.testing.expectEqual(3.5, out.keyframes[1].t_sec);
    for (out.keyframes, 0..) |key, i| try std.testing.expectEqual(i == 1, key.camera.arc orelse false);
}

test "Review R1 Batch 2: a baked lift preserves the object's exposure curve on every frame" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag = direct_mod.Diagnostics{};
    const objects = [_]stage_mod.StageObject{.{
        .id = "page",
        .states = &W2B_PAGE_STATES,
        .keyframes = &.{
            .{ .id = "dark", .t_sec = 0, .pose = .{ .exposure_ev = -1 } },
            .{ .id = "light", .t_sec = 2, .easing = "ease_in_out", .pose = .{ .exposure_ev = 3 } },
        },
    }};
    const s = w2bStage(&objects);
    const script = try direct_mod.parseShotScript(a,
        \\{"shots":[{"id":"up","at":0.5,"subject":"page","objects":[{"id":"page","z_m":0.2,"duration_frames":30}]}]}
    , &diag);
    const out = (try direct_mod.compileShots(a, .{ .stage = &s }, &script, &diag)).stage;
    for (0..121) |f| {
        const t = timeline_mod.timeSecForFrame(f, 60);
        const actual = timeline_mod.evaluateObject(&out.objects.?[0], t);
        try std.testing.expectApproxEqAbs(timeline_mod.evaluateObject(&objects[0], t).exposure_ev, actual.exposure_ev, 1e-5);
        if (f == 60) try std.testing.expectApproxEqAbs(@as(f32, 0.2), actual.pose.position[2], 1e-6);
    }
}

// === Review R2 regression tests ===

test "Review R2: retake --clip rejects non-video screenshot state" {
    const a = std.testing.allocator;
    var s = stage_mod.makePreset("retake-png", .focus_rack);
    s.schema_version = stage_mod.SCHEMA_VERSION_V4;
    s.capture = .{ .url = "https://example.org", .clip_id = "studio" };
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    try std.testing.expectError(error.RetakeClipNotVideo, capture_mod.runRetake(a, .{
        .project_dir = proj.dir_path,
        .clip_id = "studio",
    }));
}

test "Review R2: cut sheet refuses overwriting custom --stage-file" {
    const a = std.testing.allocator;
    const s = stage_mod.makePreset("cs-stage", .focus_rack);
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const custom_stage = try std.Io.Dir.path.join(a, &.{ proj.dir_path, "alt.json" });
    defer a.free(custom_stage);
    try stage_mod.saveAtomic(a, custom_stage, &s);
    const out_png = try std.Io.Dir.path.join(a, &.{ proj.dir_path, "out", "cs.png" });
    defer a.free(out_png);
    try std.testing.expectError(error.OutputPathCollision, cut_sheet_mod.renderCutSheet(a, proj.dir_path, &s, .{
        .out_path = out_png,
        .report_path = custom_stage,
        .stage_path = custom_stage,
    }));
}

test "Review R2: direct bundle allows idempotent retry and hides earlier layers on append" {
    const a = std.testing.allocator;
    var proj = try TestProject.init(null);
    defer proj.deinit();
    const bun_a = try std.Io.Dir.path.join(a, &.{ proj.dir_path, "_bun_a" });
    defer a.free(bun_a);
    const bun_b = try std.Io.Dir.path.join(a, &.{ proj.dir_path, "_bun_b" });
    defer a.free(bun_b);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, bun_a);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, bun_b);

    const png_a = try std.Io.Dir.path.join(a, &.{ bun_a, "page.png" });
    defer a.free(png_a);
    const lay_a = try std.Io.Dir.path.join(a, &.{ bun_a, "panel.png" });
    defer a.free(lay_a);
    const png_b = try std.Io.Dir.path.join(a, &.{ bun_b, "page.png" });
    defer a.free(png_b);
    try writeSolidTestPng(a, png_a, 32, 18, .{ 40, 80, 140, 255 });
    try writeSolidTestPng(a, lay_a, 16, 9, .{ 220, 60, 40, 255 });
    try writeSolidTestPng(a, png_b, 32, 18, .{ 40, 160, 80, 255 });

    const man_a = try std.Io.Dir.path.join(a, &.{ bun_a, "aaa.events.json" });
    defer a.free(man_a);
    try stage_mod.writeBytesAtomic(man_a,
        \\{"version":2,"clip_id":"aaa","file":"page.png","fps":60,"frames":60,"events":[],"layers":[{"id":"panel","file":"panel.png","bounds":[0.25,0.25,0.75,0.75]}],"subjects":[]}
    );
    const man_b = try std.Io.Dir.path.join(a, &.{ bun_b, "bbb.events.json" });
    defer a.free(man_b);
    try stage_mod.writeBytesAtomic(man_b,
        \\{"version":2,"clip_id":"bbb","file":"page.png","fps":60,"frames":60,"events":[],"layers":[],"subjects":[]}
    );

    const alt_stage = try std.Io.Dir.path.join(a, &.{ proj.dir_path, "alt.json" });
    defer a.free(alt_stage);
    // Repeated `--out-stage` (stage.json doesn't claim frames/aaa.png) succeeds on byte-identical retry.
    var r1 = try direct_mod.runDirect(a, .{ .project_dir = proj.dir_path, .bundle_dir = bun_a, .out_stage_path = alt_stage });
    defer r1.deinit();
    var r2 = try direct_mod.runDirect(a, .{ .project_dir = proj.dir_path, .bundle_dir = bun_a, .out_stage_path = alt_stage });
    defer r2.deinit();

    // Importing A then appending B into stage.json hides A's layer once B begins.
    var ra = try direct_mod.runDirect(a, .{ .project_dir = proj.dir_path, .bundle_dir = bun_a, .bundle_at_sec = 0.0 });
    defer ra.deinit();
    var rb = try direct_mod.runDirect(a, .{ .project_dir = proj.dir_path, .bundle_dir = bun_b, .bundle_at_sec = 1.0 });
    defer rb.deinit();

    const sp = try std.Io.Dir.path.join(a, &.{ proj.dir_path, "stage.json" });
    defer a.free(sp);
    var loaded = try stage_mod.loadFromFile(a, sp);
    defer loaded.deinit();
    const panel_idx = loaded.stage().findObjectIndex("panel").?;
    const panel = &loaded.stage().objects.?[panel_idx];
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), timeline_mod.evaluateObject(panel, 0.5).opacity, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), timeline_mod.evaluateObject(panel, 1.0).opacity, 1e-5);

    // Scripted lift starting at frame 0 (renames `bundle.start@was:...`) + append B + repeat B must hide
    // panel at B's start and never collide with DuplicateKeyframeId.
    const lift_script = try std.Io.Dir.path.join(a, &.{ proj.dir_path, "lift.json" });
    defer a.free(lift_script);
    try stage_mod.writeBytesAtomic(lift_script,
        \\{"shots":[{"id":"s0","at":0.0,"subject":"page","objects":[{"id":"panel","z_m":0.15,"duration_frames":18}]}]}
    );
    var ra_s = try direct_mod.runDirect(a, .{ .project_dir = proj.dir_path, .bundle_dir = bun_a, .bundle_at_sec = 0.0, .script_path = lift_script });
    defer ra_s.deinit();
    var rb_s1 = try direct_mod.runDirect(a, .{ .project_dir = proj.dir_path, .bundle_dir = bun_b, .bundle_at_sec = 1.0, .script_path = lift_script });
    defer rb_s1.deinit();
    var rb_s2 = try direct_mod.runDirect(a, .{ .project_dir = proj.dir_path, .bundle_dir = bun_b, .bundle_at_sec = 1.5, .script_path = lift_script });
    defer rb_s2.deinit();
    var loaded2 = try stage_mod.loadFromFile(a, sp);
    defer loaded2.deinit();
    const panel2 = &loaded2.stage().objects.?[loaded2.stage().findObjectIndex("panel").?];
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), timeline_mod.evaluateObject(panel2, 1.5).opacity, 1e-5);
}

const otio = @import("export/otio.zig");

fn otioExpectString(v: std.json.Value, key: []const u8, expected: []const u8) !void {
    try std.testing.expectEqualStrings(expected, (v.object.get(key) orelse return error.MissingField).string);
}

fn otioExpectTime(v: std.json.Value, frame: i64, fps: u32) !void {
    try otioExpectString(v, "OTIO_SCHEMA", "RationalTime.1");
    try std.testing.expectEqual(frame, v.object.get("value").?.integer);
    try std.testing.expectEqual(@as(i64, fps), v.object.get("rate").?.integer);
}

fn otioExpectRange(v: std.json.Value, start: i64, count: i64, fps: u32) !void {
    try otioExpectString(v, "OTIO_SCHEMA", "TimeRange.1");
    try otioExpectTime(v.object.get("start_time").?, start, fps);
    try otioExpectTime(v.object.get("duration").?, count, fps);
}

fn otioClip(track: std.json.Value, kind: []const u8, name: []const u8, url: []const u8) !std.json.Value {
    try otioExpectString(track, "OTIO_SCHEMA", "Track.1");
    try otioExpectString(track, "kind", kind);
    try otioExpectString(track, "name", name);
    const children = track.object.get("children").?.array.items;
    try std.testing.expectEqual(1, children.len);
    const clip = children[0];
    try otioExpectString(clip, "OTIO_SCHEMA", "Clip.1");
    const ref = clip.object.get("media_reference").?;
    try otioExpectString(ref, "OTIO_SCHEMA", "ExternalReference.1");
    try otioExpectString(ref, "target_url", url);
    return clip;
}

test "OTIO: full timeline schemas, marker colors and frame numbers are deterministic at every stage rate" {
    const a = std.testing.allocator;
    var s = stage_mod.Stage{
        .meta = .{ .name = "Film \"A\"", .seed = 99 },
        .cues = &.{
            .{ .id = "cut", .kind = "state_cut", .t_sec = 0, .label = "First frame" },
            .{ .id = "kick", .kind = "audio_hit", .t_sec = 0.25 },
            .{ .id = "move", .kind = "camera_hit", .t_sec = 0.5 },
            .{ .id = "focus", .kind = "focus_lock", .t_sec = 1 },
            .{ .id = "note", .kind = "marker", .t_sec = 2 },
            .{ .id = "other", .kind = "custom", .t_sec = 3.999 },
        },
    };
    const opts = otio.OtioOptions{ .out_path = "film.otio", .video_path = "film.mp4" };
    for ([_]u32{ 24, 30, 60 }) |fps| {
        s.meta.fps = fps;
        const bytes = try otio.renderOtioJson(a, &s, .{ .video_url = "film.mp4" }, opts);
        defer a.free(bytes);
        const again = try otio.renderOtioJson(a, &s, .{ .video_url = "film.mp4" }, opts);
        defer a.free(again);
        try std.testing.expectEqualStrings(bytes, again);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
        defer parsed.deinit();
        const root = parsed.value;
        try otioExpectString(root, "OTIO_SCHEMA", "Timeline.1");
        try otioExpectString(root, "name", s.meta.name);
        try otioExpectTime(root.object.get("global_start_time").?, 0, fps);
        const meta = root.object.get("metadata").?.object.get("dolly").?;
        try otioExpectString(meta, "schema_version", s.schema_version);
        try otioExpectString(meta, "stage_name", s.meta.name);
        try otioExpectString(meta, "audio_mode", "video_only");
        try std.testing.expect(!meta.object.get("has_embedded_audio_note").?.bool);
        try std.testing.expectEqual(99, meta.object.get("seed").?.integer);
        try std.testing.expectEqual(@as(i64, fps), meta.object.get("fps").?.integer);
        const stack = root.object.get("tracks").?;
        try otioExpectString(stack, "OTIO_SCHEMA", "Stack.1");
        const tracks = stack.object.get("children").?.array.items;
        try std.testing.expectEqual(1, tracks.len);
        const clip = try otioClip(tracks[0], "Video", "V1 — Dolly Video", "film.mp4");
        try otioExpectRange(clip.object.get("source_range").?, 0, fps * 4, fps);
        try otioExpectRange(clip.object.get("media_reference").?.object.get("available_range").?, 0, fps * 4, fps);
        const markers = clip.object.get("markers").?.array.items;
        try std.testing.expectEqual(s.cues.len, markers.len);
        const colors = [_][]const u8{ "CYAN", "RED", "GREEN", "BLUE", "YELLOW", "WHITE" };
        const frames = [_]i64{ 0, (fps + 2) / 4, fps / 2, fps, fps * 2, fps * 4 - 1 };
        for (markers, s.cues, colors, frames) |marker, cue, color, frame| {
            try otioExpectString(marker, "OTIO_SCHEMA", "Marker.1");
            try otioExpectString(marker, "name", cue.label orelse cue.id);
            try otioExpectString(marker, "color", color);
            try otioExpectRange(marker.object.get("marked_range").?, frame, 0, fps);
            try otioExpectRange(marker.object.get("range").?, frame, 0, fps);
            const data = marker.object.get("metadata").?.object.get("dolly").?;
            try otioExpectString(data, "cue_id", cue.id);
            try otioExpectString(data, "kind", cue.kind);
            try std.testing.expectEqual(cue.t_sec, try jsonFloat(data.object.get("t_sec").?));
        }
        try otioExpectString(markers[1], "comment", "id=kick kind=audio_hit");
    }
}

test "OTIO: subrange offsets full-length audio only and clips cue times before rounding" {
    const a = std.testing.allocator;
    const s = stage_mod.Stage{ .cues = &.{
        .{ .id = "before", .kind = "marker", .t_sec = 0.999 },
        .{ .id = "first", .kind = "marker", .t_sec = 1 },
        .{ .id = "pulse", .kind = "audio_hit", .t_sec = 1.51 },
        .{ .id = "last", .kind = "camera_hit", .t_sec = 2.999 },
        .{ .id = "end", .kind = "marker", .t_sec = 3 },
    } };
    var opts = otio.OtioOptions{
        .out_path = "film.otio",
        .video_path = "film.mp4",
        .frame_range = try render_4k.parseFrameRange("60..180"),
        .has_embedded_audio = true,
    };
    var resolved = otio.ResolvedPaths{ .video_url = "film.mp4", .master_audio_url = "master.wav" };
    try std.testing.expectError(error.MissingAudioRangeMode, otio.renderOtioJson(a, &s, resolved, opts));
    for ([_]bool{ false, true }) |with_stem| {
        if (with_stem) resolved.stem_urls = &.{.{ .id = "bed", .url = "bed.wav" }};
        for ([_]otio.AudioRangeMode{ .full_timeline, .trimmed_to_range }) |mode| {
            opts.audio_range_mode = mode;
            const bytes = try otio.renderOtioJson(a, &s, resolved, opts);
            defer a.free(bytes);
            const parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
            defer parsed.deinit();
            const root = parsed.value;
            try otioExpectTime(root.object.get("global_start_time").?, 60, 60);
            const meta = root.object.get("metadata").?.object.get("dolly").?;
            try otioExpectString(meta, "audio_mode", if (with_stem) "stems" else "master");
            try std.testing.expect(meta.object.get("has_embedded_audio_note").?.bool);
            const range = meta.object.get("frame_range").?;
            try std.testing.expectEqual(60, range.object.get("start").?.integer);
            try std.testing.expectEqual(180, range.object.get("end").?.integer);
            const tracks = root.object.get("tracks").?.object.get("children").?.array.items;
            try std.testing.expectEqual(2, tracks.len);
            const video = try otioClip(tracks[0], "Video", "V1 — Dolly Video", "film.mp4");
            try otioExpectRange(video.object.get("source_range").?, 0, 120, 60);
            try otioExpectRange(video.object.get("media_reference").?.object.get("available_range").?, 0, 120, 60);
            const markers = video.object.get("markers").?.array.items;
            try std.testing.expectEqual(3, markers.len);
            for (markers, [_][]const u8{ "first", "pulse", "last" }, [_]i64{ 0, 31, 119 }) |marker, id, frame| {
                try otioExpectString(marker, "name", id);
                try otioExpectRange(marker.object.get("marked_range").?, frame, 0, 60);
            }
            const audio = try otioClip(tracks[1], "Audio", if (with_stem) "A1 — bed" else "A1 — Master Mix", if (with_stem) "bed.wav" else "master.wav");
            try otioExpectRange(audio.object.get("source_range").?, if (mode == .full_timeline) 60 else 0, 120, 60);
            try otioExpectRange(audio.object.get("media_reference").?.object.get("available_range").?, 0, if (mode == .full_timeline) 240 else 120, 60);
            try std.testing.expectEqual(0, audio.object.get("markers").?.array.items.len);
        }
    }
    opts.frame_range = .{ .start = 60, .end = 241 };
    try std.testing.expectError(error.InvalidFrameRange, otio.renderOtioJson(a, &s, resolved, opts));
}

test "OTIO: discovery chooses complete active stems or master, never both, and repeat writes are identical" {
    const a = std.testing.allocator;
    var proj = try TestProject.init(null);
    defer proj.deinit();
    const s = stage_mod.Stage{
        .audio = .{ .stems = &.{
            .{ .id = "bed", .source = .{ .wav = .{ .path = "bed-src.wav" } } },
            .{ .id = "muted", .mute = true, .source = .{ .wav = .{ .path = "muted-src.wav" } } },
            .{ .id = "hit", .source = .{ .wav = .{ .path = "hit-src.wav" } } },
        } },
        .cues = &.{.{ .id = "cue", .kind = "marker", .t_sec = 1 }},
    };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const out = try std.Io.Dir.path.join(scratch, &.{ proj.dir_path, "out" });
    const sidecar = try std.Io.Dir.path.join(scratch, &.{ out, "film.otio" });
    const stems = try std.Io.Dir.path.join(scratch, &.{ out, "audio", "stems" });
    var opts = otio.OtioOptions{
        .out_path = sidecar,
        .video_path = try std.Io.Dir.path.join(scratch, &.{ out, "film.mp4" }),
        .master_audio_path = try std.Io.Dir.path.join(scratch, &.{ out, "audio", "master.wav" }),
        .include_stems = true,
    };
    const master = try otio.exportOtio(a, proj.dir_path, &s, opts);
    defer master.deinit(a);
    try std.testing.expectEqual(.master, master.audio_mode);
    try std.testing.expectEqual(1, master.audio_tracks);
    const cwd = std.Io.Dir.cwd();
    const io = std.testing.io;
    const first = try cwd.readFileAlloc(io, sidecar, scratch, .limited(65536));
    const m = try std.json.parseFromSliceLeaky(std.json.Value, scratch, first, .{});
    const master_tracks = m.object.get("tracks").?.object.get("children").?.array.items;
    try std.testing.expectEqual(2, master_tracks.len);
    _ = try otioClip(master_tracks[1], "Audio", "A1 — Master Mix", "audio/master.wav");

    try safe_fs.ensureDirPath(stems);
    try stage_mod.writeBytesAtomic(try std.Io.Dir.path.join(scratch, &.{ stems, "bed.wav" }), "bed");
    try std.testing.expectError(error.IncompleteStemSet, otio.exportOtio(a, proj.dir_path, &s, opts));
    try std.testing.expectEqualStrings(first, try cwd.readFileAlloc(io, sidecar, scratch, .limited(65536)));
    for ([_][]const u8{ "hit.wav", "muted.wav", "_reverb.wav" }) |name| {
        try stage_mod.writeBytesAtomic(try std.Io.Dir.path.join(scratch, &.{ stems, name }), name);
    }
    const summary = try otio.exportOtio(a, proj.dir_path, &s, opts);
    defer summary.deinit(a);
    try std.testing.expectEqualStrings(sidecar, summary.out_path);
    try std.testing.expectEqualStrings("film.mp4", summary.video_url);
    try std.testing.expectEqual(.stems, summary.audio_mode);
    try std.testing.expectEqual(2, summary.audio_tracks);
    try std.testing.expectEqual(1, summary.marker_count);
    try std.testing.expectEqual(240, summary.frame_count);
    try std.testing.expectEqual(60, summary.fps);
    const bytes = try cwd.readFileAlloc(io, sidecar, scratch, .limited(65536));
    const root = try std.json.parseFromSliceLeaky(std.json.Value, scratch, bytes, .{});
    const tracks = root.object.get("tracks").?.object.get("children").?.array.items;
    try std.testing.expectEqual(3, tracks.len);
    _ = try otioClip(tracks[1], "Audio", "A1 — bed", "audio/stems/bed.wav");
    _ = try otioClip(tracks[2], "Audio", "A2 — hit", "audio/stems/hit.wav");
    try std.testing.expect(std.mem.find(u8, bytes, "master.wav") == null);
    opts.include_stems = false;
    opts.stems_dir = stems;
    const repeat = try otio.exportOtio(a, proj.dir_path, &s, opts);
    defer repeat.deinit(a);
    try std.testing.expectEqualStrings(bytes, try cwd.readFileAlloc(io, sidecar, scratch, .limited(65536)));
}

test "OTIO: escaped relative and file URLs, explicit legacy bed, and protected output paths" {
    const a = std.testing.allocator;
    var proj = try TestProject.init(null);
    defer proj.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const s = stage_mod.Stage{
        .states = &.{.{ .id = "one", .source = "source.png", .t_sec = 0 }},
        .audio = .{ .path = "source.wav" },
    };
    const paths = std.Io.Dir.path;
    const sidecar = try paths.join(scratch, &.{ proj.dir_path, "out", "film.otio" });
    const video = try paths.join(scratch, &.{ proj.dir_path, "out", "Film #1? 50%+é.mov" });
    const bed = try paths.join(scratch, &.{ proj.dir_path, "Audio Files", "Bed.wav" });
    const custom = try paths.join(scratch, &.{ proj.dir_path, "alt.json" });
    var opts = otio.OtioOptions{
        .out_path = sidecar,
        .stage_path = custom,
        .video_path = video,
        .stem_paths = &.{.{ .id = "bed", .path = bed }},
    };
    const relative = try otio.exportOtio(a, proj.dir_path, &s, opts);
    defer relative.deinit(a);
    const encoded = "Film%20%231%3F%2050%25%2B%C3%A9.mov";
    try std.testing.expectEqualStrings(encoded, relative.video_url);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, sidecar, scratch, .limited(65536));
    const root = try std.json.parseFromSliceLeaky(std.json.Value, scratch, bytes, .{});
    const tracks = root.object.get("tracks").?.object.get("children").?.array.items;
    _ = try otioClip(tracks[0], "Video", "V1 — Dolly Video", encoded);
    _ = try otioClip(tracks[1], "Audio", "A1 — bed", "../Audio%20Files/Bed.wav");
    opts.use_file_urls = true;
    const absolute = try otio.exportOtio(a, proj.dir_path, &s, opts);
    defer absolute.deinit(a);
    try std.testing.expect(std.mem.startsWith(u8, absolute.video_url, "file:///"));
    try std.testing.expect(std.mem.endsWith(u8, absolute.video_url, "/out/" ++ encoded));

    const png = try paths.join(scratch, &.{ proj.dir_path, "source.png" });
    const wav = try paths.join(scratch, &.{ proj.dir_path, "source.wav" });
    try safe_fs.ensureDirPath(paths.dirname(bed).?);
    for ([_][]const u8{ proj.stage_path, custom, png, wav, video, bed }) |protected| {
        try stage_mod.writeBytesAtomic(protected, "original");
        opts.out_path = protected;
        try std.testing.expectError(error.OutputPathCollision, otio.exportOtio(a, proj.dir_path, &s, opts));
        try std.testing.expectEqualStrings("original", try std.Io.Dir.cwd().readFileAlloc(std.testing.io, protected, scratch, .limited(65536)));
    }
    const alias = try paths.join(scratch, &.{ proj.dir_path, "alias.mov" });
    try std.Io.Dir.cwd().symLink(std.testing.io, video, alias, .{});
    opts.video_path = alias;
    opts.out_path = video;
    try std.testing.expectError(error.OutputPathCollision, otio.exportOtio(a, proj.dir_path, &s, opts));
    try std.testing.expectEqualStrings("original", try std.Io.Dir.cwd().readFileAlloc(std.testing.io, video, scratch, .limited(65536)));
}

// ---------------------------------------------------------------------------
// v0.7 Wave 1A: schema v0.5, camera and focus feel
// ---------------------------------------------------------------------------

/// Every v0.5 field once, at a value its validator accepts.
const V5_STAGE_JSON =
    \\{
    \\  "schema_version": "0.5",
    \\  "meta": { "name": "feel", "fps": 60, "duration_sec": 2, "resolution": [1280, 720], "seed": 7 },
    \\  "lens": {
    \\    "focus_window": [0.1, 0.6], "focus_interp": "diopter", "handheld_amount": 0.5, "handheld_freq_hz": 0.8,
    \\    "tilt_deg": [5, -12.5], "tilt_align_object": 0.75, "bokeh_anamorphic": 1.33, "iris_blades": 7,
    \\    "iris_rotation_deg": 15, "cats_eye": 0.4
    \\  },
    \\  "film": { "shoulder_mode": "hue_preserving", "hdr_transfer": "pq", "hdr_paper_white_nits": 250 },
    \\  "states": [{ "id": "a", "t_sec": 0, "source": "frames/a.png" }],
    \\  "looks": [{ "id": "warm", "light_pool_color": [1, 0.5, 0.25], "light_pool_spread": [0.3, 0.2] }],
    \\  "keyframes": [
    \\    { "id": "k0", "t_sec": 0, "camera": { "position": [0, 0, 2], "target": [0, 0, 0] }, "look": "warm" },
    \\    { "id": "k1", "t_sec": 1, "camera": { "position": [1, 0, 2], "target": [0, 0, 0], "through": true },
    \\      "overrides": { "light_pool_color": [0, 1, 2], "light_pool_spread": [0.9, 0.8], "focus_window": [0, 0.5] } },
    \\    { "id": "k2", "t_sec": 2, "camera": { "position": [2, 0, 2], "target": [0, 0, 0] } }
    \\  ]
    \\}
;

test "v0.7: schema v0.5 round-trips, rejects bad values, and leaves older stages alone" {
    const allocator = std.testing.allocator;

    var loaded = try stage_mod.loadFromSlice(allocator, V5_STAGE_JSON);
    defer loaded.deinit();
    const s = loaded.stage();
    const json1 = try stage_mod.serializeAlloc(allocator, s);
    defer allocator.free(json1);
    var again = try stage_mod.loadFromSlice(allocator, json1);
    defer again.deinit();
    const json2 = try stage_mod.serializeAlloc(allocator, again.stage());
    defer allocator.free(json2);
    try std.testing.expectEqualStrings(json1, json2);

    const lens = again.stage().lens;
    try std.testing.expectEqual([2]f32{ 0.1, 0.6 }, lens.focus_window.?);
    try std.testing.expectEqual(stage_mod.FocusInterp.diopter, lens.effectiveFocusInterp());
    try std.testing.expectEqual(@as(f32, 0.5), lens.effectiveHandheldAmount());
    try std.testing.expectEqual(@as(f32, 0.8), lens.effectiveHandheldFreqHz());
    try std.testing.expectEqual([2]f32{ 5.0, -12.5 }, lens.effectiveTiltDeg());
    try std.testing.expectEqual(@as(f32, 0.75), lens.effectiveTiltAlignObject());
    try std.testing.expectEqual(@as(f32, 1.33), lens.effectiveBokehAnamorphic());
    try std.testing.expectEqual(@as(u32, 7), lens.effectiveIrisBlades());
    try std.testing.expectEqual(@as(f32, 15.0), lens.effectiveIrisRotationDeg());
    try std.testing.expectEqual(@as(f32, 0.4), lens.effectiveCatsEye());
    const film = again.stage().film;
    try std.testing.expectEqual(stage_mod.ShoulderMode.hue_preserving, film.effectiveShoulderMode());
    try std.testing.expectEqual(stage_mod.HdrTransfer.pq, film.effectiveHdrTransfer());
    try std.testing.expectEqual(@as(f32, 250.0), film.effectiveHdrPaperWhiteNits());
    try std.testing.expectEqual(true, again.stage().keyframes[1].camera.through.?);
    try std.testing.expectEqual([2]f32{ 0.0, 0.5 }, again.stage().keyframes[1].overrides.?.focus_window.?);

    const Case = struct { find: []const u8, put: []const u8, err: anyerror };
    for ([_]Case{
        .{ .find = "\"focus_window\": [0.1, 0.6]", .put = "\"focus_window\": [0.6, 0.1]", .err = error.InvalidFocusWindow },
        .{ .find = "\"focus_window\": [0.1, 0.6]", .put = "\"focus_window\": [0.6, 0.6]", .err = error.InvalidFocusWindow },
        .{ .find = "\"focus_window\": [0.1, 0.6]", .put = "\"focus_window\": [0.1, 1.1]", .err = error.InvalidFocusWindow },
        .{ .find = "\"focus_window\": [0, 0.5]", .put = "\"focus_window\": [-0.1, 0.5]", .err = error.InvalidFocusWindow },
        .{ .find = "\"diopter\"", .put = "\"dioptre\"", .err = error.InvalidFocusInterp },
        .{ .find = "\"handheld_amount\": 0.5", .put = "\"handheld_amount\": 1.5", .err = error.InvalidHandheldAmount },
        .{ .find = "\"handheld_freq_hz\": 0.8", .put = "\"handheld_freq_hz\": 0.05", .err = error.InvalidHandheldFreq },
        .{ .find = "[5, -12.5]", .put = "[5, 45]", .err = error.InvalidLensTilt },
        .{ .find = "\"tilt_align_object\": 0.75", .put = "\"tilt_align_object\": 1.1", .err = error.InvalidTiltAlign },
        .{ .find = "\"bokeh_anamorphic\": 1.33", .put = "\"bokeh_anamorphic\": 0.4", .err = error.InvalidBokehAnamorphic },
        .{ .find = "\"iris_blades\": 7", .put = "\"iris_blades\": 3", .err = error.InvalidIrisBlades },
        .{ .find = "\"iris_blades\": 7", .put = "\"iris_blades\": 10", .err = error.InvalidIrisBlades },
        .{ .find = "\"iris_rotation_deg\": 15", .put = "\"iris_rotation_deg\": 181", .err = error.InvalidIrisRotation },
        .{ .find = "\"cats_eye\": 0.4", .put = "\"cats_eye\": -0.1", .err = error.InvalidCatsEye },
        .{ .find = "\"hue_preserving\"", .put = "\"filmic\"", .err = error.InvalidShoulderMode },
        .{ .find = "\"pq\"", .put = "\"hdr10\"", .err = error.InvalidHdrTransfer },
        .{ .find = "\"hdr_paper_white_nits\": 250", .put = "\"hdr_paper_white_nits\": 10", .err = error.InvalidHdrPaperWhite },
        .{ .find = "[1, 0.5, 0.25]", .put = "[1, -0.5, 0.25]", .err = error.InvalidLightColor },
        .{ .find = "[0, 1, 2]", .put = "[0, 1, -2]", .err = error.InvalidLightColor },
        .{ .find = "[0.3, 0.2]", .put = "[0.3, 0]", .err = error.InvalidLightSpread },
        .{ .find = "[0.9, 0.8]", .put = "[-0.9, 0.8]", .err = error.InvalidLightSpread },
    }) |case| {
        const at = std.mem.find(u8, V5_STAGE_JSON, case.find) orelse return error.CaseTextNotFound;
        const json = try std.mem.concat(allocator, u8, &.{ V5_STAGE_JSON[0..at], case.put, V5_STAGE_JSON[at + case.find.len ..] });
        defer allocator.free(json);
        if (stage_mod.loadFromSlice(allocator, json)) |ok| {
            var l = ok;
            l.deinit();
            std.debug.print("accepted: {s}\n", .{case.put});
            return error.ExpectedRejection;
        } else |err| {
            std.testing.expectEqual(case.err, err) catch |e| {
                std.debug.print("case: {s}\n", .{case.put});
                return e;
            };
        }
    }
    var nan = s.*;
    nan.lens.tilt_deg = .{ std.math.nan(f32), 0.0 };
    try std.testing.expectError(error.NonFiniteParameter, nan.validate());

    // Saving a stage without v0.5 fields keeps its version and its exact bytes.
    for ([_][]const u8{ "0.1", "0.2", "0.3", "0.4" }) |version| {
        var old = stage_mod.makePreset("old", .cinematic_orbit);
        old.schema_version = version;
        var proj = try TestProject.init(&old);
        defer proj.deinit();
        const before = try stage_mod.serializeAlloc(allocator, &old);
        defer allocator.free(before);
        var reloaded = try stage_mod.loadFromFile(allocator, proj.stage_path);
        defer reloaded.deinit();
        try stage_mod.saveAtomic(allocator, proj.stage_path, reloaded.stage());
        const after = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, proj.stage_path, allocator, .limited(1 << 20));
        defer allocator.free(after);
        try std.testing.expectEqualStrings(before, after);

        old.ensureV5();
        try std.testing.expectEqualStrings(version, old.schema_version);
        old.lens.cats_eye = 0.2;
        old.ensureV5();
        try std.testing.expectEqualStrings(stage_mod.SCHEMA_VERSION_V5, old.schema_version);
        old.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V4);
        try std.testing.expectEqualStrings(stage_mod.SCHEMA_VERSION_V5, old.schema_version);
    }
}

const V7_ASPECT: f32 = 16.0 / 9.0;

fn v7Cam(x: f32, y: f32, z: f32) stage_mod.CameraPose {
    return .{ .position = .{ x, y, z }, .target = .{ x * 0.2, 0.0, 0.0 } };
}

fn v7Stage(kfs: []const stage_mod.Keyframe) stage_mod.Stage {
    var s = stage_mod.makePreset("v7", .macro_reveal);
    s.meta.duration_sec = kfs[kfs.len - 1].t_sec;
    s.keyframes = kfs;
    return s;
}

/// Camera velocity over the `dt` after `t`.
fn v7Velocity(s: *const stage_mod.Stage, t: f64, dt: f64, comptime field: []const u8) [3]f64 {
    const a = @field(timeline_mod.evaluate(s, t, 0, V7_ASPECT), field);
    const b = @field(timeline_mod.evaluate(s, t + dt, 0, V7_ASPECT), field);
    var v: [3]f64 = undefined;
    for (&v, a, b) |*out, x, y| out.* = (@as(f64, y) - x) / dt;
    return v;
}

fn v7Len(v: [3]f64) f64 {
    return @sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
}

test "v0.7: a pass-through keyframe keeps the camera moving at a continuous speed" {
    var kfs = [_]stage_mod.Keyframe{
        .{ .id = "a", .t_sec = 0.0, .camera = v7Cam(-0.7, 0.1, 1.2) },
        .{ .id = "b", .t_sec = 1.5, .camera = v7Cam(0.0, -0.1, 0.9) },
        .{ .id = "c", .t_sec = 4.0, .easing = "cubic_out", .camera = v7Cam(0.8, 0.2, 1.3) },
    };
    const s = v7Stage(&kfs);
    const dt = 1.0 / 240.0;

    // Without `through`, ease_in_out stops dead on the mark.
    try std.testing.expect(v7Len(v7Velocity(&s, 1.5 - dt, dt, "camera_pos")) < 0.01);

    kfs[1].camera.through = true;
    try s.validate();
    inline for (.{ "camera_pos", "camera_target" }) |field| {
        const in = v7Velocity(&s, 1.5 - dt, dt, field);
        const out = v7Velocity(&s, 1.5, dt, field);
        const speed = v7Len(in);
        try std.testing.expect(speed > 0.05);
        for (in, out) |x, y| try std.testing.expectApproxEqAbs(x, y, 0.03 * speed);
    }
    try std.testing.expect(timeline_mod.telemetry(&s, 1.5, V7_ASPECT).camera_speed > 0.25);
    // Still starts from rest, hits every mark exactly, and settles at the end.
    try std.testing.expect(v7Len(v7Velocity(&s, 0.0, dt, "camera_pos")) < 0.02);
    try std.testing.expect(v7Len(v7Velocity(&s, 4.0 - dt, dt, "camera_pos")) < 0.02);
    for (kfs) |kf| {
        const ev = timeline_mod.evaluate(&s, kf.t_sec, 0, V7_ASPECT);
        try std.testing.expectEqual(kf.camera.position, ev.camera_pos);
        try std.testing.expectEqual(kf.camera.target, ev.camera_target);
    }

    // Next to an arc, or on the ends of a shot, there is no speed to carry: exact legacy motion.
    for ([_]usize{ 0, 1, 2 }) |marked| {
        var legacy = kfs;
        legacy[1].camera.through = null;
        if (marked == 1) legacy[2].camera.arc = true;
        var flagged = legacy;
        flagged[marked].camera.through = true;
        const a = v7Stage(&legacy);
        const b = v7Stage(&flagged);
        for (0..97) |i| {
            const t = @as(f64, @floatFromInt(i)) / 24.0;
            try std.testing.expectEqual(
                timeline_mod.evaluate(&a, t, i, V7_ASPECT),
                timeline_mod.evaluate(&b, t, i, V7_ASPECT),
            );
        }
    }

    // A camera that rests on one side of the mark never runs past it.
    var rest = kfs;
    rest[2].camera = rest[1].camera;
    const r = v7Stage(&rest);
    for (0..97) |i| {
        const ev = timeline_mod.evaluate(&r, @as(f64, @floatFromInt(i)) / 24.0, i, V7_ASPECT);
        try std.testing.expect(ev.camera_pos[0] <= 1e-6);
    }
}

test "v0.7: a pass-through curve never reads across a cut" {
    // Shot 1 is a-b-c, shot 2 starts at c2 (same-time pair) or at a hold keyframe.
    for ([_]bool{ false, true }) |use_hold| {
        var kfs = [_]stage_mod.Keyframe{
            .{ .id = "a", .t_sec = 0.0, .camera = v7Cam(-0.6, 0.0, 1.0) },
            .{ .id = "b", .t_sec = 1.0, .camera = v7Cam(0.0, 0.1, 0.9) },
            .{ .id = "c", .t_sec = 2.0, .camera = v7Cam(0.6, 0.0, 1.0) },
            .{ .id = "c2", .t_sec = if (use_hold) 2.5 else 2.0, .easing = if (use_hold) "hold" else "linear", .camera = v7Cam(0.0, 0.0, 3.0) },
            .{ .id = "d", .t_sec = 3.0, .camera = v7Cam(0.5, 0.0, 3.0) },
            .{ .id = "e", .t_sec = 4.0, .camera = v7Cam(1.0, 0.3, 2.0) },
        };
        for (&kfs) |*kf| kf.camera.through = true;
        const s = v7Stage(&kfs);
        try s.validate();

        // Moving everything on one side of the cut changes nothing on the other.
        var late = kfs;
        for (late[3..]) |*kf| kf.camera.position = .{ -50.0, 40.0, 30.0 };
        const sl = v7Stage(&late);
        var early = kfs;
        for (early[0..3]) |*kf| kf.camera.position = .{ -50.0, 40.0, 30.0 };
        const se = v7Stage(&early);
        const cut = kfs[3].t_sec;
        for (0..241) |i| {
            const t = @as(f64, @floatFromInt(i)) / 60.0;
            const other = if (t < cut) &sl else &se;
            try std.testing.expectEqual(timeline_mod.evaluate(&s, t, i, V7_ASPECT), timeline_mod.evaluate(other, t, i, V7_ASPECT));
        }
        // Both shots do pass through their own middle mark.
        try std.testing.expect(timeline_mod.telemetry(&s, 1.0, V7_ASPECT).camera_speed > 0.2);
        try std.testing.expect(timeline_mod.telemetry(&s, 3.0, V7_ASPECT).camera_speed > 0.2);
    }
}

test "v0.7: focus windows land early and dioptre pulls are even in 1/distance" {
    const ov0 = stage_mod.KeyframeOverrides{ .focus_distance_m = 0.5 };
    const ov1 = stage_mod.KeyframeOverrides{ .focus_distance_m = 1.85 };
    var kfs = [_]stage_mod.Keyframe{
        .{ .id = "a", .t_sec = 0.0, .camera = v7Cam(0.0, 0.0, 0.6), .overrides = ov0 },
        .{ .id = "b", .t_sec = 1.0, .easing = "ease_in_out", .camera = v7Cam(0.0, 0.0, 2.0), .overrides = ov1 },
    };
    var s = v7Stage(&kfs);
    const H = struct {
        fn focus(st: *const stage_mod.Stage, t: f64) f32 {
            return timeline_mod.evaluate(st, t, 0, V7_ASPECT).focus_distance_m;
        }
    };

    try std.testing.expectApproxEqAbs(@as(f32, 1.175), H.focus(&s, 0.5), 1e-5);
    s.lens.focus_interp = "diopter";
    try std.testing.expectApproxEqAbs(@as(f32, 0.787234), H.focus(&s, 0.5), 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), H.focus(&s, 0.0), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.85), H.focus(&s, 1.0), 1e-6);

    // Overshooting curves stay at a usable distance instead of passing through infinity.
    kfs[1].bezier = .{ 0.3, 4.0, 0.6, 4.0 };
    for (0..61) |i| {
        const d = H.focus(&s, @as(f64, @floatFromInt(i)) / 60.0);
        try std.testing.expect(std.math.isFinite(d) and d >= 0.05);
    }
    kfs[1].bezier = null;
    s.lens.focus_interp = null;

    // The pull waits for 0.2, lands at 0.6, and the camera keeps its own timing throughout.
    const plain = s;
    s.lens.focus_window = .{ 0.2, 0.6 };
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), H.focus(&s, 0.2), 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1.175), H.focus(&s, 0.4), 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1.85), H.focus(&s, 0.6), 1e-5);
    const mid = timeline_mod.evaluate(&s, 0.6, 0, V7_ASPECT);
    try std.testing.expect(mid.camera_pos[2] < 1.9);
    try std.testing.expectEqual(timeline_mod.evaluate(&plain, 0.6, 0, V7_ASPECT).camera_pos, mid.camera_pos);

    // The keyframe's own window wins over the lens.
    kfs[1].overrides.?.focus_window = .{ 0.0, 0.3 };
    try std.testing.expectApproxEqAbs(@as(f32, 1.85), H.focus(&s, 0.3), 1e-5);

    // A dioptre slide between two points of an oblique panel is even in 1/depth too.
    for (&kfs) |*kf| kf.camera = .{ .position = .{ -0.5, 0.0, 0.5 }, .target = .{ 0.1, 0.0, 0.0 } };
    kfs[0].overrides = .{ .focus_point_uv = .{ 0.2, 0.5 } };
    kfs[1].overrides = .{ .focus_point_uv = .{ 0.9, 0.5 } };
    s.lens.focus_window = null;
    s.lens.focus_interp = "diopter";
    const d0 = H.focus(&s, 0.0);
    const d1 = H.focus(&s, 1.0);
    try std.testing.expect(d1 > d0 * 1.5);
    try std.testing.expectApproxEqAbs(0.5 * (1.0 / d0 + 1.0 / d1), 1.0 / H.focus(&s, 0.5), 1e-4);
}

test "v0.7: key light color and size animate through looks and overrides" {
    const looks = [_]stage_mod.NamedLook{
        .{ .id = "warm", .light_pool_color = .{ 1.0, 0.5, 0.0 }, .light_pool_spread = .{ 0.2, 0.4 } },
    };
    const cam = v7Cam(0.0, 0.0, 2.0);
    var kfs = [_]stage_mod.Keyframe{
        .{ .id = "base", .t_sec = 0.0, .camera = cam },
        .{ .id = "look", .t_sec = 1.0, .easing = "linear", .camera = cam, .look = "warm" },
        .{ .id = "both", .t_sec = 2.0, .easing = "linear", .camera = cam, .look = "warm", .overrides = .{ .light_pool_color = .{ 0.0, 0.0, 1.0 } } },
    };
    var s = v7Stage(&kfs);
    s.looks = &looks;
    s.surface.light_pool_color = .{ 0.0, 1.0, 1.0 };
    s.surface.light_pool_spread = .{ 1.0, 0.8 };
    try s.validate();

    const Want = struct { t: f64, color: [3]f32, spread: [2]f32 };
    for ([_]Want{
        .{ .t = 0.0, .color = .{ 0.0, 1.0, 1.0 }, .spread = .{ 1.0, 0.8 } },
        .{ .t = 0.5, .color = .{ 0.5, 0.75, 0.5 }, .spread = .{ 0.6, 0.6 } },
        .{ .t = 1.0, .color = .{ 1.0, 0.5, 0.0 }, .spread = .{ 0.2, 0.4 } },
        // The override replaces the look's color; its size still comes from the look.
        .{ .t = 1.5, .color = .{ 0.5, 0.25, 0.5 }, .spread = .{ 0.2, 0.4 } },
        .{ .t = 2.0, .color = .{ 0.0, 0.0, 1.0 }, .spread = .{ 0.2, 0.4 } },
    }) |want| {
        const ev = timeline_mod.evaluate(&s, want.t, 0, V7_ASPECT);
        for (want.color, ev.light_pool_color) |x, y| try std.testing.expectApproxEqAbs(x, y, 1e-6);
        for (want.spread, ev.light_pool_spread) |x, y| try std.testing.expectApproxEqAbs(x, y, 1e-6);
    }

    // Overshoot never makes a light negative or turns its size inside out.
    kfs[1].bezier = .{ 0.3, 4.0, 0.6, 4.0 };
    for (0..61) |i| {
        const ev = timeline_mod.evaluate(&s, @as(f64, @floatFromInt(i)) / 60.0, i, V7_ASPECT);
        for (ev.light_pool_color) |c| try std.testing.expect(c >= 0.0);
        for (ev.light_pool_spread) |c| try std.testing.expect(c > 0.0);
    }
}

test "v0.7: handheld drift is seeded, fps-independent, and silent to audio rides" {
    const allocator = std.testing.allocator;
    const cam = v7Cam(0.4, 0.1, 1.5);
    const kfs = [_]stage_mod.Keyframe{
        .{ .id = "a", .t_sec = 0.0, .camera = cam },
        .{ .id = "b", .t_sec = 4.0, .camera = cam },
    };
    const still = v7Stage(&kfs);
    var s = still;
    s.lens.handheld_amount = 0.0;
    s.lens.handheld_freq_hz = 2.0;
    for (0..97) |i| {
        const t = @as(f64, @floatFromInt(i)) / 24.0;
        try std.testing.expectEqual(timeline_mod.evaluate(&still, t, i, V7_ASPECT), timeline_mod.evaluate(&s, t, i, V7_ASPECT));
    }

    s.lens.handheld_amount = 1.0;
    s.lens.handheld_freq_hz = null;
    var reseeded = s;
    reseeded.meta.seed +%= 1;
    var half = s;
    half.lens.handheld_amount = 0.5;

    var travel: f32 = 0.0;
    var seed_gap: f32 = 0.0;
    for (0..97) |i| {
        // The same instant on the 24, 30 (when it lands there) and 60 fps frame grids.
        const t = timeline_mod.timeSecForFrame(i, 24);
        const ev = timeline_mod.evaluate(&s, t, i, V7_ASPECT);
        try std.testing.expectEqual(ev, timeline_mod.evaluate(&s, t, i, V7_ASPECT));
        for ([_]u32{ 30, 60 }) |fps| {
            if (i * fps % 24 != 0) continue;
            var other = s;
            other.meta.fps = fps;
            const tf = timeline_mod.timeSecForFrame(i * fps / 24, fps);
            const oe = timeline_mod.evaluate(&other, tf, i, V7_ASPECT);
            for (ev.camera_pos, oe.camera_pos) |x, y| try std.testing.expectApproxEqAbs(x, y, 1e-6);
            try std.testing.expectApproxEqAbs(ev.roll_deg, oe.roll_deg, 1e-6);
        }
        const re = timeline_mod.evaluate(&reseeded, t, i, V7_ASPECT);
        const he = timeline_mod.evaluate(&half, t, i, V7_ASPECT);
        for (0..3) |axis| {
            const d = ev.camera_pos[axis] - cam.position[axis];
            travel = @max(travel, @abs(d));
            seed_gap = @max(seed_gap, @abs(re.camera_pos[axis] - ev.camera_pos[axis]));
            try std.testing.expectApproxEqAbs(d * 0.5, he.camera_pos[axis] - cam.position[axis], 1e-6);
        }
        try std.testing.expect(@abs(ev.roll_deg) <= 0.45);
    }
    // Visible but subtle at 1.5 m.
    try std.testing.expect(travel > 0.003 and travel < 0.03);
    try std.testing.expect(seed_gap > 0.003);

    // Every ride input of a static handheld shot equals the locked-off one, and nothing moves.
    try std.testing.expectEqual(@as(f32, 0.0), timeline_mod.telemetry(&s, 1.3, V7_ASPECT).camera_speed);
    const samples = 4 * 48_000;
    var track = try audio_mod.TelemetryTrack.bake(allocator, &s, samples, V7_ASPECT);
    defer track.deinit(allocator);
    var locked = try audio_mod.TelemetryTrack.bake(allocator, &still, samples, V7_ASPECT);
    defer locked.deinit(allocator);
    for (track.camera_speed, track.camera_velocity_z) |speed, vz| {
        try std.testing.expectEqual(@as(f32, 0.0), speed);
        try std.testing.expectEqual(@as(f32, 0.0), vz);
    }
    try std.testing.expectEqualSlices(f32, locked.camera_distance_m, track.camera_distance_m);
    try std.testing.expectEqualSlices(f32, locked.focus_distance_m, track.focus_distance_m);
}

test "v0.7: an inserted keyframe keeps the move passing through and never records handheld drift" {
    const allocator = std.testing.allocator;
    const looks = [_]stage_mod.NamedLook{.{ .id = "warm", .light_pool_color = .{ 1.0, 0.4, 0.1 } }};
    const kfs = [_]stage_mod.Keyframe{
        .{ .id = "a", .t_sec = 0.0, .camera = v7Cam(-0.7, 0.0, 1.0), .overrides = .{ .focus_point_uv = .{ 0.2, 0.5 }, .light_pool_spread = .{ 0.2, 0.2 } } },
        .{ .id = "b", .t_sec = 2.0, .camera = .{ .position = .{ 0.0, 0.1, 0.8 }, .target = .{ 0.0, 0.0, 0.0 }, .through = true }, .look = "warm", .overrides = .{ .focus_point_uv = .{ 0.8, 0.5 }, .focus_window = .{ 0.1, 0.7 } } },
        .{ .id = "c", .t_sec = 4.0, .camera = v7Cam(0.7, 0.0, 1.0) },
    };
    var s = v7Stage(&kfs);
    s.looks = &looks;
    s.schema_version = stage_mod.SCHEMA_VERSION_V4;
    s.lens.focus_interp = "diopter";
    s.lens.handheld_amount = 1.0;

    for ([_]f64{ 0.75, 3.0 }) |t| {
        var proj = try TestProject.init(&s);
        defer proj.deinit();
        var session = try watcher_mod.StageSession.init(allocator, proj.dir_path);
        defer session.deinit();
        const before = timeline_mod.evaluate(&session.current, t, 0, session.plane_aspect);
        const base = timeline_mod.evaluateForTelemetry(&session.current, t, session.plane_aspect, &.{});

        const idx = try edit_mod.insertKeyAt(&session, t);
        const key = &session.current.keyframes[idx];
        try std.testing.expectEqualStrings(stage_mod.SCHEMA_VERSION_V5, session.current.schema_version);
        try std.testing.expectEqual(true, key.camera.through.?);
        try std.testing.expectEqual(base.camera_pos, key.camera.position);
        try std.testing.expectEqual(if (t < 2.0) kfs[1].overrides.?.focus_window else null, key.overrides.?.focus_window);

        const after = timeline_mod.evaluate(&session.current, t, 0, session.plane_aspect);
        for (before.camera_pos, after.camera_pos) |x, y| try std.testing.expectApproxEqAbs(x, y, 1e-6);
        for (before.light_pool_color, after.light_pool_color) |x, y| try std.testing.expectApproxEqAbs(x, y, 1e-6);
        for (before.light_pool_spread, after.light_pool_spread) |x, y| try std.testing.expectApproxEqAbs(x, y, 1e-6);
        try std.testing.expectApproxEqAbs(before.focus_distance_m, after.focus_distance_m, 1e-3);
        try std.testing.expect(timeline_mod.telemetry(&session.current, t, session.plane_aspect).camera_speed > 0.1);

        const copy = try edit_mod.duplicateKey(&session, edit_mod.keyIndexAt(&session.current, 2.0).?);
        try std.testing.expectEqual(true, session.current.keyframes[copy].camera.through.?);
        try std.testing.expectEqual(kfs[1].overrides.?.focus_window, session.current.keyframes[copy].overrides.?.focus_window);
    }
}

test "v0.7 Wave 2B: MCP inserts the directed camera pose and patches v0.5 keyframes losslessly" {
    const a = std.testing.allocator;
    var schema = try wsmParse(agent_domain.SCHEMA_ACT);
    defer schema.deinit();
    for ([_][]const u8{ "through", "focus_window", "light_pool_color", "light_pool_spread" }) |name| {
        try std.testing.expect(schema.value.object.get("properties").?.object.contains(name));
    }
    var s = flatTestStage("keyframe", &FLAT_TEST_CAMERA);
    s.states = &W2B_CARD_STATES;
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    var srv = try mcp_server.McpServer.initWithOptions(a, proj.dir_path, .{ .attach_mode = .headless });
    defer srv.deinit();
    const cur = &srv.session.current;
    try wave2Act(&srv,
        \\{"action":"upsert_keyframe","id":"cam","through":true,"focus_window":[0.25,0.75],"light_pool_color":[1,0.5,0],"light_pool_spread":[2,1]}
    , null);
    try std.testing.expectEqualStrings("0.5", cur.schema_version);
    try wave2Act(&srv,
        \\{"action":"upsert_keyframe","id":"cam","focus_window":[0.7,0.3]}
    , "InvalidFocusWindow");
    try wave2Act(&srv,
        \\{"action":"upsert_keyframe","id":"cam","roll_deg":5}
    , null);
    try wave2Act(&srv,
        \\{"action":"set_param","param":"lens.handheld_amount","value":1}
    , null);
    const base = timeline_mod.evaluateForTelemetry(cur, 0.5, srv.session.plane_aspect, &.{});
    const moving = agent_domain.evalAt(&srv.session, 0.5);
    try std.testing.expect(!std.meta.eql(base.camera_pos, moving.camera_pos));
    try wave2Act(&srv,
        \\{"action":"upsert_keyframe","id":"sample","t_sec":0.5}
    , null);
    var loaded = try stage_mod.loadFromFile(a, proj.stage_path);
    defer loaded.deinit();
    const keys = loaded.stage().keyframes;
    try std.testing.expectEqual(true, keys[0].camera.through.?);
    try std.testing.expectEqual([2]f32{ 0.25, 0.75 }, keys[0].overrides.?.focus_window.?);
    try std.testing.expectEqual([3]f32{ 1, 0.5, 0 }, keys[0].overrides.?.light_pool_color.?);
    try std.testing.expectEqual([2]f32{ 2, 1 }, keys[0].overrides.?.light_pool_spread.?);
    try std.testing.expectEqual(base.camera_pos, keys[1].camera.position);
    try std.testing.expectEqual(base.camera_target, keys[1].camera.target);
    try std.testing.expectEqual(base.roll_deg, keys[1].camera.roll_deg);
}

test "v0.7 Wave 2B: MCP advertises and persists every v0.5 scalar parameter" {
    const a = std.testing.allocator;
    const s = stage_mod.Stage{ .states = &W2B_CARD_STATES, .keyframes = &FLAT_TEST_CAMERA };
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    var srv = try mcp_server.McpServer.initWithOptions(a, proj.dir_path, .{ .attach_mode = .headless });
    defer srv.deinit();
    var get = try wsmCallTool(&srv, "get_stage", "{}");
    defer get.deinit();
    var parsed = try wsmParse(get.text);
    defer parsed.deinit();
    const params = parsed.value.object.get("parameters").?.array.items;
    for ([_][2][]const u8{
        .{ "lens.focus_interp", "\"diopter\"" },
        .{ "lens.handheld_amount", "0.75" },
        .{ "lens.handheld_freq_hz", "1.5" },
        .{ "lens.tilt_align_object", "0.25" },
        .{ "lens.bokeh_anamorphic", "1.25" },
        .{ "lens.iris_blades", "7" },
        .{ "lens.iris_rotation_deg", "-90" },
        .{ "lens.cats_eye", "0.5" },
        .{ "film.shoulder_mode", "\"hue_preserving\"" },
        .{ "film.hdr_transfer", "\"pq\"" },
        .{ "film.hdr_paper_white_nits", "250" },
    }) |pair| {
        for (params) |p| {
            if (std.mem.eql(u8, p.object.get("name").?.string, pair[0])) break;
        } else return error.MissingParameter;
        // Each control must also work as the first v0.5 edit on a legacy stage.
        var probe = s;
        var value = try wsmParse(pair[1]);
        defer value.deinit();
        try agent_domain.applyStageParam(&probe, pair[0], value.value);
        try std.testing.expectEqualStrings("0.5", probe.schema_version);
        var buf: [160]u8 = undefined;
        try wave2Act(&srv, try std.fmt.bufPrint(&buf,
            \\{{"action":"set_param","param":"{s}","value":{s}}}
        , .{ pair[0], pair[1] }), null);
        try std.testing.expectEqualStrings("0.5", srv.session.current.schema_version);
    }
    try wave2Act(&srv,
        \\{"action":"set_param","param":"lens.iris_blades","value":4}
    , "InvalidIrisBlades");
    try wave2Act(&srv,
        \\{"action":"set_param","param":"lens.iris_blades","value":6.5}
    , "InvalidIrisBlades");
    try wave2Act(&srv,
        \\{"action":"set_param","param":"film.hdr_transfer","value":"linear"}
    , "InvalidHdrTransfer");
    var loaded = try stage_mod.loadFromFile(a, proj.stage_path);
    defer loaded.deinit();
    const lens = loaded.stage().lens;
    const film = loaded.stage().film;
    try std.testing.expectEqualStrings("0.5", loaded.stage().schema_version);
    try std.testing.expectEqualStrings("diopter", lens.focus_interp.?);
    try std.testing.expectEqual(0.75, lens.handheld_amount.?);
    try std.testing.expectEqual(1.5, lens.handheld_freq_hz.?);
    try std.testing.expectEqual(0.25, lens.tilt_align_object.?);
    try std.testing.expectEqual(1.25, lens.bokeh_anamorphic.?);
    try std.testing.expectEqual(7, lens.iris_blades.?);
    try std.testing.expectEqual(-90, lens.iris_rotation_deg.?);
    try std.testing.expectEqual(0.5, lens.cats_eye.?);
    try std.testing.expectEqualStrings("hue_preserving", film.shoulder_mode.?);
    try std.testing.expectEqualStrings("pq", film.hdr_transfer.?);
    try std.testing.expectEqual(250, film.hdr_paper_white_nits.?);
}

test "v0.7 Wave 2B: MCP light pool looks independently promote the stage" {
    const a = std.testing.allocator;
    const s = stage_mod.Stage{ .states = &W2B_CARD_STATES, .keyframes = &FLAT_TEST_CAMERA };
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    var srv = try mcp_server.McpServer.initWithOptions(a, proj.dir_path, .{ .attach_mode = .headless });
    defer srv.deinit();
    try wave2Act(&srv,
        \\{"action":"upsert_look","id":"warm","light_pool_color":[1,0.5,0.25],"light_pool_spread":[1,2]}
    , null);
    try wave2Act(&srv,
        \\{"action":"upsert_look","id":"warm","light_pool_spread":[1,0]}
    , "InvalidLightSpread");
    var loaded = try stage_mod.loadFromFile(a, proj.stage_path);
    defer loaded.deinit();
    try std.testing.expectEqualStrings("0.5", loaded.stage().schema_version);
    const look = loaded.stage().findLook("warm").?;
    try std.testing.expectEqual([3]f32{ 1, 0.5, 0.25 }, look.light_pool_color.?);
    try std.testing.expectEqual([2]f32{ 1, 2 }, look.light_pool_spread.?);
}

test "v0.7 Wave 2B: Direct retains authored keys and v0.5 overrides across orbit rewrites" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag = direct_mod.Diagnostics{};
    var s = w2bStage(&.{.{ .id = "page", .states = &W2B_PAGE_STATES }});
    s.schema_version = "0.4";
    const script = try direct_mod.parseShotScript(a,
        \\{"looks":[{"id":"warm","light_pool_color":[1,0.5,0.25],"light_pool_spread":[1,2]}],
        \\ "shots":[{"id":"arc","move":"orbit","subject":"page","look":"warm","duration_sec":2}]}
    , &diag);
    const first = (try direct_mod.compileShots(a, .{ .stage = &s }, &script, &diag)).stage;
    try std.testing.expectEqualStrings("0.5", first.schema_version);
    try std.testing.expectEqual([2]f32{ 1, 2 }, first.findLook("warm").?.light_pool_spread.?);

    const ov = stage_mod.KeyframeOverrides{ .focus_window = .{ 0.25, 0.75 }, .light_pool_color = .{ 1, 0, 0 }, .light_pool_spread = .{ 2, 1 } };
    var camera = v7Cam(0, 0, 3);
    camera.through = true;
    s.keyframes = &.{
        .{ .id = "manual-start", .t_sec = 0, .camera = camera },
        .{ .id = "manual", .t_sec = 1, .camera = camera, .overrides = ov },
        .{ .id = "arc.end", .t_sec = 2, .camera = camera, .overrides = ov },
    };
    const out = (try direct_mod.compileShots(a, .{ .stage = &s }, &script, &diag)).stage;
    try std.testing.expectEqual(4, out.keyframes.len);
    try std.testing.expectEqualStrings("manual-start", out.keyframes[0].id);
    try std.testing.expectEqual(first.keyframes[0].camera.position, timeline_mod.evaluate(&out, 0, 0, V7_ASPECT).camera_pos);
    try std.testing.expectEqualStrings("manual", out.keyframes[2].id);
    try std.testing.expectEqual(camera, out.keyframes[2].camera);
    try std.testing.expectEqual(true, out.keyframes[3].camera.arc.?);
    for (out.keyframes[2..]) |key| {
        try std.testing.expectEqual(true, key.camera.through.?);
        try std.testing.expectEqual(ov.focus_window, key.overrides.?.focus_window);
        try std.testing.expectEqual(ov.light_pool_color, key.overrides.?.light_pool_color);
        try std.testing.expectEqual(ov.light_pool_spread, key.overrides.?.light_pool_spread);
    }
    const again = (try direct_mod.compileShots(a, .{ .stage = &out }, &script, &diag)).stage;
    try std.testing.expectEqualStrings(try stage_mod.serializeAlloc(a, &out), try stage_mod.serializeAlloc(a, &again));
}

test "v0.7 Wave 2B: delivery reserves OTIO paths before any render even with --only" {
    const a = std.testing.allocator;
    var s = flatTestStage("preflight", &FLAT_TEST_CAMERA);
    s.states = &.{.{ .id = "card", .source = "out/asset.otio", .t_sec = 0 }};
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const spec = try proj.path(&.{"deliverables.json"});
    defer a.free(spec);
    const opts = deliver_mod.DeliverOptions{ .project_dir = proj.dir_path, .spec_path = spec, .only = "one" };
    const prefix =
        \\{"targets":[{"id":"one","out":"out/one.mp4","otio":true},
    ;
    for ([_][]const u8{
        prefix ++
            \\{"id":"two","out":"out/one.mov","otio":true}]}
        ,
        prefix ++
            \\{"id":"two","out":"out/two.mp4","manifest":"out/./one.otio"}]}
        ,
        prefix ++
            \\{"id":"two","out":"out/asset.mp4","otio":true}]}
        ,
        prefix ++
            \\{"id":"two","out":"out/one.otio/nested.mp4"}]}
        ,
    }) |bytes| {
        try stage_mod.writeBytesAtomic(spec, bytes);
        try std.testing.expectError(error.OutputPathCollision, deliver_mod.runDeliver(a, opts));
    }
    try std.testing.expectError(error.FileNotFound, proj.tmp.dir.statFile(std.testing.io, "out", .{}));
    try stage_mod.writeBytesAtomic(spec,
        \\{"targets":[{"id":"one","out":"out/one.mp4","otio":true}]}
    );
    try proj.tmp.dir.createDirPath(std.testing.io, "out/one.otio");
    try std.testing.expectError(error.InvalidOutputPath, deliver_mod.runDeliver(a, opts));
    try std.testing.expectError(error.FileNotFound, proj.tmp.dir.statFile(std.testing.io, "out/one.mp4", .{}));
}

test "v0.7 Wave 2B: delivery emits an opt-in OTIO timeline with trimmed video and full-length master" {
    const a = std.testing.allocator;
    var proj = try wave3cProject(false);
    defer proj.deinit();
    var loaded = try stage_mod.loadFromFile(a, proj.stage_path);
    defer loaded.deinit();
    var s = loaded.stage().*;
    const wav = try proj.path(&.{"bed.wav"});
    defer a.free(wav);
    var bed = try audio_wav.StereoBuffer.initZero(a, 9600);
    defer bed.deinit(a);
    try audio_wav.writeWavF32(a, wav, &bed);
    s.audio = .{ .path = "bed.wav" };
    try stage_mod.saveAtomic(a, proj.stage_path, &s);
    const spec = try proj.path(&.{"deliverables.json"});
    defer a.free(spec);
    try stage_mod.writeBytesAtomic(spec,
        \\{"targets":[
        \\{"id":"portrait","out":"out/tall.mp4","otio":true,"size":"90x160","dof_taps":4,"frames":"1..5","verify_cues":false},
        \\{"id":"wide","out":"out/wide.mp4","otio":false,"size":"160x90","dof_taps":4,"verify_cues":false}]}
    );
    var opts = deliver_mod.DeliverOptions{ .project_dir = proj.dir_path, .spec_path = spec, .dry_run = true };
    var plan = try deliver_mod.runDeliver(a, opts);
    defer plan.deinit();
    try std.testing.expectEqualStrings("tall.otio", std.Io.Dir.path.basename(plan.targets[0].otio_path.?));
    try std.testing.expect(plan.targets[1].otio_path == null);
    try std.testing.expectError(error.FileNotFound, proj.tmp.dir.statFile(std.testing.io, "out", .{}));
    opts.dry_run = false;
    var summary = try deliver_mod.runDeliver(a, opts);
    defer summary.deinit();
    try std.testing.expect(summary.ok);
    var json: std.Io.Writer.Allocating = .init(a);
    defer json.deinit();
    try summary.write(&json.writer, true);
    var parsed = try wsmParse(json.written());
    defer parsed.deinit();
    const path = parsed.value.object.get("targets").?.array.items[0].object.get("otio_path").?.string;
    try std.testing.expectEqualStrings(plan.targets[0].otio_path.?, path);
    const bytes = try wave3cRead(a, path);
    defer a.free(bytes);
    var doc = try wsmParse(bytes);
    defer doc.deinit();
    try otioExpectString(doc.value, "OTIO_SCHEMA", "Timeline.1");
    try otioExpectTime(doc.value.object.get("global_start_time").?, 1, 30);
    const tracks = doc.value.object.get("tracks").?.object.get("children").?.array.items;
    try std.testing.expectEqual(2, tracks.len);
    const video = try otioClip(tracks[0], "Video", "V1 — Dolly Video", "tall.mp4");
    try otioExpectRange(video.object.get("source_range").?, 0, 4, 30);
    const markers = video.object.get("markers").?.array.items;
    try std.testing.expectEqual(1, markers.len);
    try otioExpectRange(markers[0].object.get("marked_range").?, 2, 0, 30);
    const audio = try otioClip(tracks[1], "Audio", "A1 — Master Mix", "tall.audio/master.wav");
    try otioExpectRange(audio.object.get("source_range").?, 1, 4, 30);
    _ = try proj.tmp.dir.statFile(std.testing.io, "out/tall.audio/master.wav", .{});
    try std.testing.expectError(error.FileNotFound, proj.tmp.dir.statFile(std.testing.io, "out/wide.otio", .{}));
}

test "v0.7 Wave 2B: inspect shows v0.5 settings and validate flags active HDR conflicts only" {
    const a = std.testing.allocator;
    var s = flatTestStage("HDR", &FLAT_TEST_CAMERA);
    s.states = &.{.{ .id = "card", .source = "card.png", .t_sec = 0 }};
    s.lens.focus_interp = "diopter";
    s.lens.iris_blades = 7;
    s.lens.handheld_amount = 0.5;
    s.film.hdr_transfer = "pq";
    s.film.hdr_paper_white_nits = 250;
    s.film.shoulder_mode = "hue_preserving";
    s.ensureV5();
    var proj = try TestProject.init(&s);
    defer proj.deinit();
    const png = try proj.path(&.{"card.png"});
    defer a.free(png);
    try writeSolidTestPng(a, png, 32, 18, .{ 1, 2, 3, 255 });
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try diagnostics.writeInspectJson(&s, null, &out.writer);
    var parsed = try wsmParse(out.written());
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("0.5", root.get("schema_version").?.string);
    const lens = root.get("lens").?.object;
    const film = root.get("film").?.object;
    try std.testing.expectEqualStrings("diopter", lens.get("focus_interp").?.string);
    try std.testing.expectEqual(7, lens.get("iris_blades").?.integer);
    try std.testing.expectEqual(0.5, try jsonFloat(lens.get("handheld_amount").?));
    try std.testing.expectEqualStrings("pq", film.get("hdr_transfer").?.string);
    try std.testing.expectEqualStrings("hue_preserving", film.get("shoulder_mode").?.string);
    try std.testing.expectEqual(250, try jsonFloat(film.get("hdr_paper_white_nits").?));
    var clean = try W2dReport.run(proj.dir_path, true);
    defer clean.parsed.deinit();
    try std.testing.expect(clean.ok);
    try clean.expect(&.{});

    const cube = try w3eCube(a, 2, "", w3eWarm);
    defer a.free(cube);
    try proj.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "grade.cube", .data = cube });
    s.film.lut_path = "grade.cube";
    s.stage.background_mode = "transparent";
    for ([_][]const u8{ "pq", "hlg", "sdr" }) |mode| {
        s.film.hdr_transfer = mode;
        try stage_mod.saveAtomic(a, proj.stage_path, &s);
        var report = try W2dReport.run(proj.dir_path, true);
        defer report.parsed.deinit();
        const sdr = std.mem.eql(u8, mode, "sdr");
        try std.testing.expectEqual(sdr, report.ok);
        try report.expect(if (sdr) &.{} else &.{
            "warning hdr_display_lut film.lut_path",
            "warning hdr_transparent stage.background_mode",
        });
    }
    s.stage.background_mode = "void";
    s.film.hdr_transfer = "hlg";
    s.film.lut_strength = 0;
    try stage_mod.saveAtomic(a, proj.stage_path, &s);
    var disabled = try W2dReport.run(proj.dir_path, true);
    defer disabled.parsed.deinit();
    try disabled.expect(&.{});
}

// === v0.7 Wave 2A: lens optics, hue-preserving shoulder & HDR output tests ===

const w7a_camera = [_]stage_mod.Keyframe{
    .{ .id = "cam", .t_sec = 0.0, .camera = .{ .position = .{ 0.0, 0.0, 1.0 }, .target = .{ 0.0, 0.0, 0.0 } } },
};

fn w7aFile(rig: *W3aRig, name: []const u8, w: u32, h: u32, ctx: anytype, comptime at: fn (@TypeOf(ctx), usize, usize) [4]u8) !void {
    const a = std.testing.allocator;
    const path = try rig.proj.path(&.{ "frames", name });
    defer a.free(path);
    const px = try a.alloc(u8, @as(usize, w) * h * 4);
    defer a.free(px);
    for (0..h) |y| {
        for (0..w) |x| px[(y * w + x) * 4 ..][0..4].* = at(ctx, x, y);
    }
    try png_io.savePng(a, path, w, h, px, false);
}

fn w7aShot(rig: *W3aRig, s: *const stage_mod.Stage, taps: u32, transparent: bool, out: *W3aRig.Shot) !void {
    try s.validate();
    var media = try video_source.SceneMediaSet.init(std.testing.allocator, rig.proj.dir_path, s, rig.caps, false);
    defer media.deinit(true);
    const eval = timeline_mod.evaluateWithAspects(s, 0.0, 0, media.planeAspect(), media.object_aspects);
    rig.pipeline.readbackRgba8(rig.pipeline.renderScene(s, &eval, &media, .film, .{ .dof_taps = taps }, transparent).fbo, out);
    try std.testing.expectEqual(@as(gl_mod.c.GLenum, gl_mod.c.GL_NO_ERROR), gl_mod.c.glGetError());
}

test "v0.7: an animated key light changes the color and width of the glass sheen" {
    var rig = try W3aRig.init();
    defer rig.deinit();
    try rig.png("black.png", .{ 0, 0, 0, 255 }, .{ 0, 0, 0, 255 });
    const states = [_]stage_mod.UiState{.{ .id = "k", .t_sec = 0.0, .source = "frames/black.png" }};
    const pose = stage_mod.CameraPose{ .position = .{ 0.0, -1.15, 0.55 }, .target = .{ 0.0, 0.0, 0.0 } };
    const red = [3]f32{ 1.0, 0.1, 0.05 };
    const blue = [3]f32{ 0.05, 0.1, 1.0 };
    const kfs = [_]stage_mod.Keyframe{
        .{ .id = "a", .t_sec = 0.0, .camera = pose, .overrides = .{ .light_pool_color = red, .light_pool_spread = .{ 0.15, 0.5 } } },
        .{ .id = "b", .t_sec = 0.9, .easing = "linear", .camera = pose, .overrides = .{ .light_pool_color = blue, .light_pool_spread = .{ 1.0, 0.5 } } },
    };
    var s = flatTestStage("key", &kfs);
    s.schema_version = stage_mod.SCHEMA_VERSION_V5;
    s.states = &states;
    s.stage.plane_width_m = 2.4;
    s.lens.focal_length_mm = 30.0;
    s.lens.focus_distance_m = 1.27;
    s.surface.light_pool_intensity = 4.0;
    s.surface.glass_reflectivity = 0.8;

    const objs = [_]stage_mod.StageObject{.{ .id = "o", .plane_width_m = 2.4, .states = &states }};
    for ([_]bool{ false, true }) |multi| {
        s.objects = if (multi) &objs else null;
        var shots: [3]W3aRig.Shot = undefined;
        var digests: [3][32]u8 = undefined;
        for ([_]f64{ 0.0, 0.45, 0.9 }, &shots, &digests) |t, *shot, *digest| digest.* = try rig.shoot(&s, t, shot);
        try std.testing.expect(!std.mem.eql(u8, &digests[0], &digests[1]));
        try std.testing.expect(!std.mem.eql(u8, &digests[1], &digests[2]));

        // What the softbox adds on the near glass: its color, and how many pixels get at least half as
        // much as the brightest one.
        var dark = s;
        dark.surface.light_pool_intensity = 0.0;
        var unlit: W3aRig.Shot = undefined;
        _ = try rig.shoot(&dark, 0.0, &unlit);
        var total: [3][2]f64 = @splat(.{ 0.0, 0.0 });
        var width: [3]usize = @splat(0);
        for (&shots, &total, &width) |*shot, *sum, *n| {
            var added: [W3aRig.W * 60]f64 = undefined;
            var top: f64 = 0.0;
            for (&added, 0..) |*v, i| {
                const r = @as(f64, @floatFromInt(shot[i * 4])) - @as(f64, @floatFromInt(unlit[i * 4]));
                const b = @as(f64, @floatFromInt(shot[i * 4 + 2])) - @as(f64, @floatFromInt(unlit[i * 4 + 2]));
                sum[0] += r;
                sum[1] += b;
                v.* = @max(r, b);
                top = @max(top, v.*);
            }
            for (added) |v| n.* += @intFromBool(v >= 0.5 * top);
        }
        try std.testing.expect(total[0][0] > 2.0 * total[0][1]);
        try std.testing.expect(total[2][1] > 2.0 * total[2][0]);
        try std.testing.expect(width[2] > 2 * width[0]);

        // The last frame is exactly the stage that has those values as its surface settings.
        var fixed = s;
        fixed.keyframes = &.{.{ .id = "a", .t_sec = 0.0, .camera = pose }};
        fixed.surface.light_pool_color = blue;
        fixed.surface.light_pool_spread = .{ 1.0, 0.5 };
        var still: W3aRig.Shot = undefined;
        _ = try rig.shoot(&fixed, 0.0, &still);
        try std.testing.expectEqualSlices(u8, &still, &shots[2]);
    }
    try std.testing.expect(rig.onlyPlainPrograms());

    // Shutter subframes see the light change too, even with everything else at rest.
    s.film.shutter_angle_deg = 360.0;
    s.film.shutter_samples = 4;
    var blurred: W3aRig.Shot = undefined;
    _ = try rig.shoot(&s, 0.45, &blurred);
    try std.testing.expect(rig.pipeline.shutter_fbo[0] != 0);
}

/// Mean squared step between neighbouring columns around `(cx, 90)`. Blur spreads an edge's step over
/// more pixels, which lowers this at any bar width.
fn w7aDetail(px: *const W3aRig.Shot, cx: usize) f64 {
    var sum: f64 = 0.0;
    for (70..110) |y| {
        for (cx - 16..cx + 16) |x| {
            const i = (y * W3aRig.W + x) * 4;
            const step = @as(f64, @floatFromInt(px[i + 1])) - @as(f64, @floatFromInt(px[i + 5]));
            sum += step * step;
        }
    }
    return sum / (40.0 * 32.0);
}

test "v0.7: a tilted focus plane keeps an angled panel sharp from edge to edge" {
    var rig = try W3aRig.init();
    defer rig.deinit();
    try w7aFile(&rig, "bars.png", 640, 360, {}, struct {
        fn at(_: void, x: usize, _: usize) [4]u8 {
            return if ((x / 10) % 2 == 0) .{ 230, 230, 230, 255 } else .{ 10, 10, 10, 255 };
        }
    }.at);
    const states = [_]stage_mod.UiState{.{ .id = "b", .t_sec = 0.0, .source = "frames/bars.png" }};
    var objs = [_]stage_mod.StageObject{.{ .id = "panel", .plane_width_m = 1.6, .pose = .{ .rotation_deg = .{ 0.0, 35.0, 0.0 } }, .states = &states }};
    var s = flatTestStage("tilt", &w7a_camera);
    s.schema_version = stage_mod.SCHEMA_VERSION_V5;
    s.objects = &objs;
    s.lens.max_coc_px = 60.0;

    const cols = [3]usize{ 50, 160, 270 };
    // Focus in the middle, then near the panel's left edge: the plane turns about the focus point.
    for ([_]f32{ 0.5, 0.15 }) |u| {
        s.lens.focus_point_uv = .{ u, 0.5 };
        s.lens.tilt_align_object = null;
        s.lens.aperture_fstop = 64.0;
        var pinhole: W3aRig.Shot = undefined;
        try w7aShot(&rig, &s, 64, false, &pinhole);
        s.lens.aperture_fstop = 1.2;
        var flat: W3aRig.Shot = undefined;
        try w7aShot(&rig, &s, 64, false, &flat);
        s.lens.tilt_align_object = 1.0;
        var aligned: W3aRig.Shot = undefined;
        try w7aShot(&rig, &s, 64, false, &aligned);
        for (cols) |c| try std.testing.expect(w7aDetail(&aligned, c) > 0.85 * w7aDetail(&pinhole, c));
        try std.testing.expect(w7aDetail(&flat, 270) < 0.5 * w7aDetail(&pinhole, 270));
        if (u == 0.5) try std.testing.expect(w7aDetail(&flat, 50) < 0.5 * w7aDetail(&pinhole, 50));
    }

    // Turning the plane by hand by the panel's own pitch and yaw is the same as aligning it fully.
    s.lens.focus_point_uv = .{ 0.5, 0.5 };
    s.lens.max_coc_px = 200.0;
    var auto: W3aRig.Shot = undefined;
    var manual: W3aRig.Shot = undefined;
    for ([_][2]f32{ .{ 25.0, 0.0 }, .{ 0.0, 25.0 } }) |turn| {
        objs[0].pose.rotation_deg = .{ turn[0], turn[1], 0.0 };
        s.lens.tilt_deg = null;
        s.lens.tilt_align_object = 1.0;
        try w7aShot(&rig, &s, 64, false, &auto);
        s.lens.tilt_align_object = null;
        s.lens.tilt_deg = turn;
        try w7aShot(&rig, &s, 64, false, &manual);
        for (auto, manual) |x, y| try std.testing.expect(@abs(@as(i32, x) - @as(i32, y)) <= 2);
    }
    // The other way it only gets worse.
    s.lens.tilt_deg = .{ 0.0, -25.0 };
    try w7aShot(&rig, &s, 64, false, &manual);
    for ([_]usize{ 50, 270 }) |c| try std.testing.expect(w7aDetail(&manual, c) < 0.4 * w7aDetail(&auto, c));

    // Racking between two panels at the same distance turns the plane, which the held-frame digest
    // has to notice although camera and focus distance stand still.
    const pair = [_]stage_mod.StageObject{
        .{ .id = "left", .plane_width_m = 0.5, .pose = .{ .rotation_deg = .{ 0.0, 30.0, 0.0 } }, .states = &states },
        .{ .id = "right", .plane_width_m = 0.5, .pose = .{ .rotation_deg = .{ 0.0, -30.0, 0.0 } }, .states = &states },
    };
    const rack = [_]stage_mod.Keyframe{
        .{ .id = "l", .t_sec = 0.0, .camera = w7a_camera[0].camera, .overrides = .{ .focus_object = "left" } },
        .{ .id = "r", .t_sec = 0.9, .camera = w7a_camera[0].camera, .overrides = .{ .focus_object = "right" } },
    };
    s.objects = &pair;
    s.keyframes = &rack;
    s.lens.tilt_deg = null;
    for ([_]?f32{ null, 1.0 }) |aligned| {
        s.lens.tilt_align_object = aligned;
        var shot: W3aRig.Shot = undefined;
        const h0 = try rig.shoot(&s, 0.0, &shot);
        const h1 = try rig.shoot(&s, 0.9, &shot);
        try std.testing.expectEqual(aligned == null, std.mem.eql(u8, &h0, &h1));
    }
}

test "v0.7: the hue-preserving shoulder keeps an overexposed brand orange orange" {
    var rig = try W3aRig.init();
    defer rig.deinit();
    const orange = [4]u8{ 0xFF, 0x7A, 0x1A, 255 };
    try rig.png("orange.png", orange, orange);
    const states = [_]stage_mod.UiState{.{ .id = "o", .t_sec = 0.0, .source = "frames/orange.png" }};
    const objs = [_]stage_mod.StageObject{.{ .id = "o", .plane_width_m = 3.0, .states = &states }};
    var s = flatTestStage("hue", &w7a_camera);
    s.schema_version = stage_mod.SCHEMA_VERSION_V5;
    s.objects = &objs;

    const linear = struct {
        fn f(v: f64) f64 {
            const c = v / 255.0;
            return if (c <= 0.04045) c / 12.92 else std.math.pow(f64, (c + 0.055) / 1.055, 2.4);
        }
    }.f;
    const want = linear(0x7A) / linear(0xFF);

    s.film.exposure_ev = 1.5;
    var ratio: [2]f64 = undefined;
    for ([_]?[]const u8{ null, "hue_preserving" }, &ratio) |mode, *r| {
        s.film.shoulder_mode = mode;
        var shot: W3aRig.Shot = undefined;
        try w7aShot(&rig, &s, 8, false, &shot);
        r.* = linear(w2dMean(&shot, 160, 90, 20, 1)) / linear(w2dMean(&shot, 160, 90, 20, 0));
        try std.testing.expect(w2dMean(&shot, 160, 90, 20, 0) > 245.0);
    }
    try std.testing.expectApproxEqAbs(want, ratio[1], 0.02 * want);
    try std.testing.expect(ratio[0] > 2.0 * want);

    // Under the shoulder the modes agree, and a shoulder of 1 leaves white alone.
    s.film.exposure_ev = -1.0;
    var shots: [2]W3aRig.Shot = undefined;
    for ([_]?[]const u8{ "channel", "hue_preserving" }, &shots) |mode, *shot| {
        s.film.shoulder_mode = mode;
        try w7aShot(&rig, &s, 8, false, shot);
    }
    try std.testing.expectEqualSlices(u8, &shots[0], &shots[1]);
    try rig.png("orange.png", @splat(255), @splat(255));
    s.film.exposure_ev = 0.0;
    s.film.highlight_shoulder = 1.0;
    try w7aShot(&rig, &s, 8, false, &shots[1]);
    for (shots[1]) |v| try std.testing.expect(v >= 254);
}

/// Centre, spread along x, y and the diagonals, and bright area of the blur disc near `(cx, cy)`.
const W7aDisc = struct {
    xx: f64 = 0.0,
    yy: f64 = 0.0,
    /// Positive when the disc leans from bottom left to top right.
    xy: f64 = 0.0,
    area: f64 = 0.0,

    fn of(px: *const W3aRig.Shot, cx: usize, cy: usize, r: usize) W7aDisc {
        var w: f64 = 0.0;
        var m = [2]f64{ 0.0, 0.0 };
        var top: f64 = 0.0;
        var d = W7aDisc{};
        for ([_]bool{ false, true }) |second| {
            for (cy - r..cy + r) |y| {
                for (cx - r..cx + r) |x| {
                    const v: f64 = @floatFromInt(px[(y * W3aRig.W + x) * 4 + 1]);
                    const fx: f64 = @floatFromInt(x);
                    const fy: f64 = @floatFromInt(y);
                    if (second) {
                        d.xx += v * (fx - m[0]) * (fx - m[0]) / w;
                        d.yy += v * (fy - m[1]) * (fy - m[1]) / w;
                        d.xy += v * (fx - m[0]) * (fy - m[1]) / w;
                        d.area += @floatFromInt(@intFromBool(v > 0.5 * top));
                    } else {
                        w += v;
                        m[0] += v * fx;
                        m[1] += v * fy;
                        top = @max(top, v);
                    }
                }
            }
            if (!second) {
                m[0] /= w;
                m[1] /= w;
            }
        }
        return d;
    }
};

test "v0.7: bokeh stretches, takes the iris shape and squints towards the corners" {
    var rig = try W3aRig.init();
    defer rig.deinit();
    // Two lights on black: one in the middle of the frame, one towards the top right.
    try w7aFile(&rig, "dots.png", 640, 360, {}, struct {
        fn at(_: void, x: usize, y: usize) [4]u8 {
            const mid = x >= 316 and x < 324 and y >= 176 and y < 184;
            const corner = x >= 556 and x < 564 and y >= 41 and y < 49;
            return if (mid or corner) .{ 255, 255, 255, 255 } else .{ 0, 0, 0, 255 };
        }
    }.at);
    const states = [_]stage_mod.UiState{.{ .id = "d", .t_sec = 0.0, .source = "frames/dots.png" }};
    // Fills the frame exactly, so texture and frame positions match.
    const width = 2.0 * (24.0 / 100.0) * (16.0 / 9.0);
    const objs = [_]stage_mod.StageObject{.{ .id = "d", .plane_width_m = width, .states = &states }};
    var s = flatTestStage("bokeh", &w7a_camera);
    s.schema_version = stage_mod.SCHEMA_VERSION_V5;
    s.objects = &objs;
    s.keyframes = &.{.{ .id = "cam", .t_sec = 0.0, .camera = .{ .position = .{ 0.0, 0.0, 1.0 }, .target = .{ 0.0, 0.0, 0.0 } } }};
    s.stage.plane_width_m = width;
    s.lens.focal_length_mm = 50.0;
    s.lens.focus_distance_m = 0.45;
    s.lens.aperture_fstop = 0.95;
    // Blur radius of 10 px at 180p.
    s.lens.max_coc_px = 60.0;
    s.film.exposure_ev = 5.0;
    s.film.highlight_shoulder = 0.5;

    const mid = [3]usize{ 160, 90, 32 };
    const corner = [3]usize{ 280, 157, 22 };
    const Rig = struct {
        fn disc(r: *W3aRig, st: *const stage_mod.Stage, at: [3]usize) !W7aDisc {
            var shot: W3aRig.Shot = undefined;
            try w7aShot(r, st, 256, false, &shot);
            return W7aDisc.of(&shot, at[0], at[1], at[2]);
        }
    };

    // The single plane goes through other programs than objects do.
    for ([_]bool{ true, false }) |multi| {
        s.objects = if (multi) &objs else null;
        s.states = if (multi) &.{} else &states;
        s.lens.bokeh_anamorphic = null;
        const round = try Rig.disc(&rig, &s, mid);
        try std.testing.expect(round.area > 100.0);
        try std.testing.expectApproxEqRel(round.xx, round.yy, 0.12);
        s.lens.bokeh_anamorphic = 0.5;
        const tall = try Rig.disc(&rig, &s, mid);
        try std.testing.expect(tall.yy > 2.5 * tall.xx);
        try std.testing.expectApproxEqRel(round.xx, tall.xx, 0.25);
        s.lens.bokeh_anamorphic = 2.0;
        const wide = try Rig.disc(&rig, &s, mid);
        try std.testing.expect(wide.xx > 2.5 * wide.yy);
        try std.testing.expectApproxEqRel(tall.yy, wide.xx, 0.12);
    }
    s.lens.bokeh_anamorphic = null;
    s.objects = &objs;
    s.states = &.{};

    // A bladed iris keeps the blur's strength and changes its outline, which turns with the iris.
    var round_px: W3aRig.Shot = undefined;
    try w7aShot(&rig, &s, 256, false, &round_px);
    const round = W7aDisc.of(&round_px, mid[0], mid[1], mid[2]);
    for ([_]u32{ 5, 6, 9 }) |blades| {
        s.lens.iris_blades = blades;
        const poly = try Rig.disc(&rig, &s, mid);
        try std.testing.expectApproxEqRel(round.area, poly.area, 0.15);
    }
    s.lens.iris_blades = 6;
    var hex: [2]W3aRig.Shot = undefined;
    for ([_]f32{ 0.0, 30.0 }, &hex) |deg, *px| {
        s.lens.iris_rotation_deg = deg;
        try w7aShot(&rig, &s, 256, false, px);
    }
    // Corners of the unrotated hexagon point left and right, flats up and down.
    const upright = W7aDisc.of(&hex[0], mid[0], mid[1], mid[2]);
    try std.testing.expect(upright.area > 100.0);
    for ([_][2]*const W3aRig.Shot{ .{ &round_px, &hex[0] }, .{ &hex[0], &hex[1] } }) |pair| {
        var diff: usize = 0;
        for (mid[1] - 20..mid[1] + 20) |y| {
            for (mid[0] - 20..mid[0] + 20) |x| {
                const i = (y * W3aRig.W + x) * 4;
                diff += @intFromBool(@abs(@as(i32, pair[0][i]) - @as(i32, pair[1][i])) > 40);
            }
        }
        try std.testing.expect(diff > 12);
    }
    s.lens.iris_blades = null;
    s.lens.iris_rotation_deg = null;

    // Cat's eye: untouched in the middle, squeezed along the radius (here up and to the right) out at
    // the corner.
    const open = W7aDisc.of(&round_px, corner[0], corner[1], corner[2]);
    s.lens.cats_eye = 0.9;
    var eye_px: W3aRig.Shot = undefined;
    try w7aShot(&rig, &s, 256, false, &eye_px);
    const centre = W7aDisc.of(&eye_px, mid[0], mid[1], mid[2]);
    try std.testing.expectApproxEqRel(round.area, centre.area, 0.05);
    const eye = W7aDisc.of(&eye_px, corner[0], corner[1], corner[2]);
    try std.testing.expect(eye.area < 0.8 * open.area);
    try std.testing.expect(eye.xx < 0.75 * open.xx);
    try std.testing.expect(eye.xy < -0.1 * eye.yy and @abs(open.xy) < 0.1 * open.yy);

    // Overscan adds hidden margins without moving the cat's eyes.
    s.lens.overscan_px = .{ .px = 96.0 };
    var margins: W3aRig.Shot = undefined;
    try w7aShot(&rig, &s, 256, false, &margins);
    const eye_over = W7aDisc.of(&margins, corner[0], corner[1], corner[2]);
    try std.testing.expectApproxEqRel(eye.xx, eye_over.xx, 0.05);
    try std.testing.expectApproxEqRel(eye.yy, eye_over.yy, 0.05);
    s.lens.overscan_px = null;

    // Transparent films shape their edges too, and every program links.
    for ([_]bool{ true, false }) |multi| {
        s.objects = if (multi) &objs else null;
        s.states = if (multi) &.{} else &states;
        try w7aShot(&rig, &s, 64, true, &margins);
        try std.testing.expect(margins[(90 * W3aRig.W + 160) * 4 + 3] == 255);
    }
    try std.testing.expect(rig.pipeline.tile_build_optics_prog != 0);
    for (rig.pipeline.dof_optics_prog) |row| for (row) |prog| try std.testing.expect(prog != 0);
}

test "v0.7: stretched bokeh reaches its full length across tile borders" {
    // At a 240 px reach the blur spans more tiles than one dilation pass covers. Every pixel of the
    // light's disc has to find it, so the stretched disc is as long as the formula says.
    var rig = try W3aRig.init();
    defer rig.deinit();
    try rig.pipeline.resize(1280, 720);
    try w7aFile(&rig, "dot.png", 1280, 720, {}, struct {
        fn at(_: void, x: usize, y: usize) [4]u8 {
            return if (x >= 616 and x < 664 and y >= 336 and y < 384) @splat(255) else .{ 0, 0, 0, 255 };
        }
    }.at);
    const states = [_]stage_mod.UiState{.{ .id = "d", .t_sec = 0.0, .source = "frames/dot.png" }};
    const width = 2.0 * (24.0 / 100.0) * (16.0 / 9.0);
    const objs = [_]stage_mod.StageObject{.{ .id = "d", .plane_width_m = width, .states = &states }};
    var s = flatTestStage("reach", &w7a_camera);
    s.schema_version = stage_mod.SCHEMA_VERSION_V5;
    s.objects = &objs;
    s.lens.focus_distance_m = 0.2;
    s.lens.aperture_fstop = 0.95;
    s.lens.max_coc_px = 225.0; // 150 px here
    s.lens.bokeh_anamorphic = 2.0;
    s.film.exposure_ev = 6.0;
    try s.validate();
    var media = try video_source.SceneMediaSet.init(std.testing.allocator, rig.proj.dir_path, &s, rig.caps, false);
    defer media.deinit(true);
    const eval = timeline_mod.evaluateWithAspects(&s, 0.0, 0, media.planeAspect(), media.object_aspects);
    const px = try std.testing.allocator.alloc(u8, 1280 * 720 * 4);
    defer std.testing.allocator.free(px);
    rig.pipeline.readbackRgba8(rig.pipeline.renderScene(&s, &eval, &media, .film, .{ .dof_taps = 128 }, false).fbo, px);

    var lit = [2]usize{ 0, 0 };
    for (40..600) |d| {
        for ([_]usize{ 640 - d, 640 + d - 1 }, &lit) |x, *n| {
            var any = false;
            for (352..368) |y| any = any or px[(y * 1280 + x) * 4] > 20;
            n.* = if (any) d else n.*;
        }
    }
    // 2 x 150 px plus half the light's width.
    for (lit) |n| try std.testing.expectApproxEqAbs(324.0, @as(f64, @floatFromInt(n)), 16.0);
}

/// Reference PQ and HLG signals of a neutral `linear` value at `white` nits, straight from ST 2084
/// and BT.2100.
fn w7aPq(linear: f64, white: f64) f64 {
    const y = std.math.pow(f64, linear * white / 10000.0, 0.1593017578125);
    return std.math.pow(f64, (0.8359375 + 18.8515625 * y) / (1.0 + 18.6875 * y), 78.84375);
}

fn w7aHlg(linear: f64, white: f64) f64 {
    const e = std.math.pow(f64, linear * white / 1000.0, 1.0 / 1.2);
    return if (e <= 1.0 / 12.0) @sqrt(3.0 * e) else 0.17883277 * @log(12.0 * e - 0.28466892) + 0.55991073;
}

test "v0.7: PQ and HLG frames put white at paper white and keep highlights above it" {
    const a = std.testing.allocator;
    var rig = try W3aRig.init();
    defer rig.deinit();
    try rig.png("white.png", @splat(255), @splat(255));
    // Top half white, bottom half black: catches a flipped readback.
    try w7aFile(&rig, "halves.png", 64, 36, {}, struct {
        fn at(_: void, _: usize, y: usize) [4]u8 {
            return if (y < 18) @splat(255) else .{ 0, 0, 0, 255 };
        }
    }.at);
    try rig.png("orange.png", .{ 0xFF, 0x7A, 0x1A, 255 }, .{ 0xFF, 0x7A, 0x1A, 255 });
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try rig.proj.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "swap.cube", .data = try w3eCube(arena.allocator(), 2, "", w3eSwap) });

    const st_halves = [_]stage_mod.UiState{.{ .id = "h", .t_sec = 0.0, .source = "frames/halves.png" }};
    const st_white = [_]stage_mod.UiState{.{ .id = "w", .t_sec = 0.0, .source = "frames/white.png" }};
    const st_orange = [_]stage_mod.UiState{.{ .id = "o", .t_sec = 0.0, .source = "frames/orange.png" }};
    var objs = [_]stage_mod.StageObject{
        .{ .id = "panel", .plane_width_m = 3.0, .states = &st_halves },
        .{ .id = "title", .space = "screen", .plane_width_m = 0.2, .states = &st_white },
    };
    // The frame shows the middle of the big panel, so its two halves split the picture.
    var s = flatTestStage("hdr", &w7a_camera);
    s.schema_version = stage_mod.SCHEMA_VERSION_V5;
    s.objects = &objs;
    s.film.highlight_shoulder = 0.85;

    const Hdr = struct {
        rig: *W3aRig,
        px: []u16,

        fn shoot(self: *@This(), st: *const stage_mod.Stage, hdr: stage_mod.HdrTransfer, transparent: bool) !void {
            try st.validate();
            var media = try video_source.SceneMediaSet.init(a, self.rig.proj.dir_path, st, self.rig.caps, false);
            defer media.deinit(true);
            const eval = timeline_mod.evaluateWithAspects(st, 0.0, 0, media.planeAspect(), media.object_aspects);
            const p = &self.rig.pipeline;
            const out = p.renderSceneHdr(st, &eval, &media, .{ .dof_taps = 8 }, transparent, hdr);
            try std.testing.expect(out.fbo != 0);
            try std.testing.expectEqual(hdr == .sdr, out.fbo == p.final_fbo);
            p.readbackRgb16(out.fbo, self.px);
            try std.testing.expectEqual(@as(gl_mod.c.GLenum, gl_mod.c.GL_NO_ERROR), gl_mod.c.glGetError());
        }

        /// Mean signal of a 16x16 patch, `y` counted from the top.
        fn at(self: *const @This(), x: usize, y: usize, c: usize) f64 {
            var sum: f64 = 0.0;
            for (y - 8..y + 8) |py| {
                for (x - 8..x + 8) |px| sum += @floatFromInt(std.mem.littleToNative(u16, self.px[(py * W3aRig.W + px) * 3 + c]));
            }
            return sum / (256.0 * 65535.0);
        }
    };
    var shot = Hdr{ .rig = &rig, .px = try a.alloc(u16, W3aRig.W * W3aRig.H * 3) };
    defer a.free(shot.px);

    try std.testing.expectApproxEqAbs(0.5807, w7aPq(1.0, 203.0), 5e-4);
    try std.testing.expectApproxEqAbs(0.75, w7aHlg(1.0, 203.0), 5e-4);
    for ([_]stage_mod.HdrTransfer{ .pq, .hlg }) |hdr| {
        const ref: *const fn (f64, f64) f64 = if (hdr == .pq) w7aPq else w7aHlg;
        for ([_]?f32{ null, 100.0, 400.0 }) |nits| {
            s.film.hdr_paper_white_nits = nits;
            const white = nits orelse 203.0;
            s.film.exposure_ev = 0.0;
            try shot.shoot(&s, hdr, false);
            for (0..3) |c| {
                try std.testing.expectApproxEqAbs(ref(1.0, white), shot.at(40, 30, c), 1.5e-3);
                try std.testing.expectApproxEqAbs(0.0, shot.at(40, 150, c), 1.5e-3);
                try std.testing.expectApproxEqAbs(ref(1.0, white), shot.at(160, 90, c), 1.5e-3);
            }
            // Two stops up the panel passes paper white with room to spare; the title stays put.
            s.film.exposure_ev = 2.0;
            try shot.shoot(&s, hdr, false);
            const hot = shot.at(40, 30, 1);
            try std.testing.expect(hot > ref(1.0, white) + 0.1 and hot < 0.995);
            if (hdr == .pq or white < 205.0) try std.testing.expectApproxEqAbs(ref(4.0, white), hot, 1.5e-3);
            try std.testing.expectApproxEqAbs(ref(1.0, white), shot.at(160, 90, 1), 1.5e-3);
        }
        s.film.hdr_paper_white_nits = null;
        // Three and four stops still differ: HLG rolls off instead of clipping.
        var prev: f64 = 0.0;
        for ([_]f32{ 2.0, 3.0, 4.0 }) |ev| {
            s.film.exposure_ev = ev;
            try shot.shoot(&s, hdr, false);
            try std.testing.expect(shot.at(40, 30, 1) > prev + 2e-3);
            prev = shot.at(40, 30, 1);
        }
        // Plates over a transparent film take the other blending path.
        s.film.exposure_ev = 0.0;
        try shot.shoot(&s, hdr, true);
        try std.testing.expectApproxEqAbs(ref(1.0, 203.0), shot.at(160, 90, 1), 1.5e-3);
    }

    // `renderScene` stays SDR whatever the stage asks for, and so does `.sdr` on the HDR entry.
    var plain: W3aRig.Shot = undefined;
    var asked: W3aRig.Shot = undefined;
    s.film.hdr_transfer = null;
    try w7aShot(&rig, &s, 8, false, &plain);
    s.film.hdr_transfer = "pq";
    s.film.hdr_paper_white_nits = 300.0;
    try w7aShot(&rig, &s, 8, false, &asked);
    try std.testing.expectEqualSlices(u8, &plain, &asked);
    try shot.shoot(&s, .sdr, false);
    try std.testing.expectApproxEqAbs(@as(f64, @floatFromInt(plain[(150 * W3aRig.W + 40) * 4])) / 255.0, shot.at(40, 30, 0), 3e-3);

    // A LUT grades SDR colors as it does in SDR and keeps the intensity of brighter ones. The swap
    // turns (r, g, b) into (b, r, g), so undoing it on the plain frame's light gives the same color.
    s.film.hdr_paper_white_nits = null;
    objs[0].states = &st_orange;
    const Light = struct {
        fn of(sh: *const Hdr) [3]f64 {
            var nits: [3]f64 = undefined;
            for (&nits, 0..) |*n, c| {
                const p = std.math.pow(f64, sh.at(40, 30, c), 1.0 / 78.84375);
                n.* = 1e4 * std.math.pow(f64, @max(0.0, p - 0.8359375) / (18.8515625 - 18.6875 * p), 1.0 / 0.1593017578125);
            }
            // Rec.2020 -> Rec.709
            return .{
                1.660491 * nits[0] - 0.587641 * nits[1] - 0.072850 * nits[2],
                -0.124550 * nits[0] + 1.132900 * nits[1] - 0.008349 * nits[2],
                -0.018151 * nits[0] - 0.100579 * nits[1] + 1.118730 * nits[2],
            };
        }
    };
    for ([_]f32{ 0.0, 2.0 }) |ev| {
        s.film.exposure_ev = ev;
        s.film.lut_path = null;
        try shot.shoot(&s, .pq, false);
        const before = Light.of(&shot);
        try std.testing.expectApproxEqRel(203.0 * std.math.exp2(ev), before[0], 0.02);
        s.film.lut_path = "swap.cube";
        try shot.shoot(&s, .pq, false);
        const after = Light.of(&shot);
        const in: [3]f32 = .{ 0.0, 1.0, 2.0 };
        for (w3eSwap(in), after) |from, got| {
            try std.testing.expectApproxEqAbs(before[@intFromFloat(from)], got, 0.03 * before[0]);
        }
    }
}

test "v0.7: optics and HDR settings key the digests, and older stages never link their programs" {
    var rig = try W3aRig.init();
    defer rig.deinit();
    try rig.png("ui.png", .{ 250, 240, 230, 255 }, .{ 20, 60, 120, 255 });
    const states = [_]stage_mod.UiState{.{ .id = "u", .t_sec = 0.0, .source = "frames/ui.png" }};
    const objs = [_]stage_mod.StageObject{.{ .id = "o", .states = &states }};

    for ([_]bool{ false, true }) |multi| {
        var look = stage_mod.makePreset("default-optics", .hero_tilt);
        look.schema_version = stage_mod.SCHEMA_VERSION_V5;
        look.states = &states;
        look.cues = &.{};
        if (multi) look.objects = &objs;
        var unset: W3aRig.Shot = undefined;
        var spelled: W3aRig.Shot = undefined;
        const h_unset = try rig.shoot(&look, 0.5, &unset);
        const d_unset = pipe_mod.stageV5OpticsDigest(&look);
        look.lens.tilt_deg = .{ 0.0, 0.0 };
        look.lens.tilt_align_object = 0.0;
        look.lens.bokeh_anamorphic = 1.0;
        look.lens.iris_blades = 0;
        look.lens.iris_rotation_deg = 0.0;
        look.lens.cats_eye = 0.0;
        look.film.shoulder_mode = "channel";
        look.film.hdr_transfer = "sdr";
        look.film.hdr_paper_white_nits = 203.0;
        const h_spelled = try rig.shoot(&look, 0.5, &spelled);
        try std.testing.expectEqualSlices(u8, &unset, &spelled);
        try std.testing.expectEqualSlices(u8, &h_unset, &h_spelled);
        try std.testing.expectEqualSlices(u8, &d_unset, &pipe_mod.stageV5OpticsDigest(&look));
    }
    const p = &rig.pipeline;
    try std.testing.expectEqual([2][2]gl_mod.c.GLuint{ .{ 0, 0 }, .{ 0, 0 } }, p.dof_optics_prog);
    try std.testing.expectEqual([2]gl_mod.c.GLuint{ 0, 0 }, p.comp_hue_prog);
    try std.testing.expectEqual([2]gl_mod.c.GLuint{ 0, 0 }, p.comp_hdr_prog);
    for ([_]gl_mod.c.GLuint{ p.tile_build_optics_prog, p.screen_plate_hdr_prog, p.final_hdr_fbo, p.final_hdr_tex }) |id| {
        try std.testing.expectEqual(@as(gl_mod.c.GLuint, 0), id);
    }

    // Each setting changes the stage digest. Lens settings also change Passes 1-3; the shoulder and
    // HDR only change the finished frame, so held frames are reused across them.
    var media: video_source.SceneMediaSet = undefined;
    const kfs = [_]stage_mod.Keyframe{.{ .id = "k", .t_sec = 0.0, .camera = .{ .position = .{ 0.0, 0.0, 1.0 }, .target = .{ 0.0, 0.0, 0.0 } } }};
    const base = blk: {
        var s = flatTestStage("keys", &kfs);
        s.schema_version = stage_mod.SCHEMA_VERSION_V5;
        s.states = &states;
        break :blk s;
    };
    media = try video_source.SceneMediaSet.init(std.testing.allocator, rig.proj.dir_path, &base, rig.caps, false);
    defer media.deinit(true);
    const eval = timeline_mod.evaluateWithAspects(&base, 0.0, 0, media.planeAspect(), media.object_aspects);
    const h_base = p.computeSceneOpticalHashes(&base, &eval, &media, .film, W3aRig.quality, false);
    for (0..9) |i| {
        var s = base;
        switch (i) {
            0 => s.lens.tilt_deg = .{ 0.0, 5.0 },
            1 => s.lens.tilt_align_object = 0.5,
            2 => s.lens.bokeh_anamorphic = 1.5,
            3 => s.lens.iris_blades = 7,
            4 => s.lens.iris_rotation_deg = 10.0,
            5 => s.lens.cats_eye = 0.5,
            6 => s.film.shoulder_mode = "hue_preserving",
            7 => s.film.hdr_transfer = "hlg",
            else => s.film.hdr_paper_white_nits = 300.0,
        }
        const h = p.computeSceneOpticalHashes(&s, &eval, &media, .film, W3aRig.quality, false);
        try std.testing.expectEqual(i >= 6, std.mem.eql(u8, &h_base.pass13, &h.pass13));
        try std.testing.expect(!std.mem.eql(u8, &h_base.pass4, &h.pass4));
        try std.testing.expect(!std.mem.eql(u8, &pipe_mod.stageV5OpticsDigest(&base), &pipe_mod.stageV5OpticsDigest(&s)));
    }
    // So does an animated key light, which exists only in keyframes and looks.
    var lit = base;
    const red = [_]stage_mod.Keyframe{.{ .id = "k", .t_sec = 0.0, .camera = kfs[0].camera, .overrides = .{ .light_pool_color = .{ 1.0, 0.0, 0.0 } } }};
    lit.keyframes = &red;
    try std.testing.expect(!std.mem.eql(u8, &pipe_mod.stageV5OpticsDigest(&base), &pipe_mod.stageV5OpticsDigest(&lit)));
}
