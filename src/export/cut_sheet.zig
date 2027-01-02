//! Film contact sheet. One headless context and one media set for all sampled frames.
const std = @import("std");
const kiln = @import("kiln");
const stage = @import("../project/stage.zig");
const timeline = @import("../project/timeline.zig");
const safe_fs = @import("../project/safe_fs.zig");
const gl = @import("../renderer/gl.zig");
const pipeline = @import("../renderer/pipeline.zig");
const video = @import("../renderer/video_source.zig");
const png = @import("../renderer/png_io.zig");
const render_4k = @import("render_4k.zig");
const viewport = @import("../studio/viewport_bridge.zig");

pub const CutSheetOptions = struct {
    out_path: []const u8,
    report_path: ?[]const u8 = null,
    stage_path: ?[]const u8 = null,
    tile_width: u32 = 480,
    tile_height: u32 = 270,
    max_tiles: u32 = 16,
    dof_taps: u32 = 32,
};

const Reason = enum { hard_cut_before, hard_cut_after, state_cut, cue, sample };
const Tile = struct {
    frame: u64,
    reason: Reason,
    label: []const u8,
    t_sec: f64 = 0,
    focus_distance_m: f32 = 0,
    focus_object: ?[]const u8 = null,
    camera_speed: f32 = 0,
    visible_objects: usize = 0,
    center_coc_px: f32 = 0,

    fn earlier(_: void, a: Tile, b: Tile) bool {
        return a.frame < b.frame;
    }
};

// Select by priority, then display in film order. Never spend the last slot on half a cut.
const Selection = struct {
    buf: []Tile,
    len: usize = 0,
    total: u64,
    fps: u32,

    fn contains(self: Selection, frame: u64) bool {
        for (self.buf[0..self.len]) |t| if (t.frame == frame) return true;
        return false;
    }

    fn add(self: *Selection, frame: u64, reason: Reason, label: []const u8) void {
        if (self.len == self.buf.len or frame >= self.total or self.contains(frame)) return;
        self.buf[self.len] = .{ .frame = frame, .reason = reason, .label = label };
        self.len += 1;
    }

    // Compare against the actual export clock, including fractional-frame timestamps.
    fn firstFrame(self: Selection, sec: f64) u64 {
        if (sec > timeline.timeSecForFrame(self.total - 1, self.fps)) return self.total;
        const f: u64 = @intFromFloat(@floor(sec * @as(f64, @floatFromInt(self.fps))));
        return if (timeline.timeSecForFrame(f, self.fps) < sec) f + 1 else f;
    }

    fn pair(self: *Selection, start: f64, end: f64, camera: bool, label: []const u8) void {
        const cut = self.firstFrame(start);
        if (cut == 0 or cut >= self.total) return;
        const before = cut - 1;
        const after = @min(self.total - 1, self.firstFrame(end));
        const needed = @as(usize, @intFromBool(!self.contains(before))) + @intFromBool(!self.contains(after));
        if (needed > self.buf.len - self.len) return;
        self.add(before, if (camera) .hard_cut_before else .state_cut, if (camera) "CUT BEFORE" else "STATE BEFORE");
        self.add(after, if (camera) .hard_cut_after else .state_cut, label);
    }

    fn states(self: *Selection, list: []const stage.UiState) void {
        for (list, 0..) |st, i| {
            if (i == 0) continue;
            // At fade onset mix is still zero. Show the incoming image after the fade,
            // stopping before a later state can replace it.
            var end = st.t_sec;
            if (std.mem.eql(u8, st.transition.type, "crossfade")) end += st.transition.duration_sec;
            if (i + 1 < list.len) {
                const next = self.firstFrame(list[i + 1].t_sec);
                if (next <= self.firstFrame(st.t_sec)) continue;
                end = @min(end, timeline.timeSecForFrame(next - 1, self.fps));
            }
            self.pair(st.t_sec, end, false, st.label orelse st.id);
        }
    }

    fn collect(self: *Selection, s: *const stage.Stage) []Tile {
        for (s.keyframes, 0..) |kf, i| {
            if (i == 0) continue;
            if (std.mem.eql(u8, kf.easing, "hold") or @abs(kf.t_sec - s.keyframes[i - 1].t_sec) <= 1e-9)
                self.pair(kf.t_sec, kf.t_sec, true, "CUT AFTER");
        }
        self.states(s.states);
        for (s.objects orelse &.{}) |obj| self.states(obj.states);
        for (s.cues) |cue| {
            if (std.mem.startsWith(u8, cue.id, "ix.") or std.mem.eql(u8, cue.kind, "marker"))
                self.add(self.firstFrame(cue.t_sec), .cue, cue.label orelse cue.id);
        }
        self.add(0, .sample, "START");
        self.add(self.total / 2, .sample, "MIDPOINT");
        self.add(self.total - 1, .sample, "END");
        const tiles = self.buf[0..self.len];
        std.mem.sort(Tile, tiles, {}, Tile.earlier);
        return tiles;
    }
};

/// Last named target on the timeline. Explicit distance takes precedence until the next UV/target.
fn focusTarget(s: *const stage.Stage, t: f64) ?[]const u8 {
    var target = s.lens.focus_object;
    var manual = false;
    for (s.keyframes, 0..) |kf, i| {
        if (i > 0 and kf.t_sec > t) break;
        const ov = kf.overrides orelse continue;
        if (ov.focus_object) |id| target = id;
        if (ov.focus_object != null or ov.focus_point_uv != null) manual = false;
        if (ov.focus_distance_m != null) manual = true;
    }
    return if (manual) null else target;
}

/// Signed CoC radius at view depth `depth_m` with focus at `focus_m`, in 1080p pixels (same lens model
/// as `viewport.probeAtUv`).
fn cocPx(s: *const stage.Stage, eval: *const timeline.EvaluatedFrame, focus_m: f32, depth_m: f32) f32 {
    const f_m = eval.focal_length_mm * 0.001;
    const denom = @max(0.01, eval.aperture_fstop * @max(0.02, focus_m - f_m));
    const diam_m = (f_m * f_m / denom) * ((depth_m - focus_m) / depth_m);
    return std.math.clamp(0.5 * diam_m * (1080.0 / 0.024), -s.lens.max_coc_px, s.lens.max_coc_px);
}

const margin = 12;
const header = 42;
const Color = [4]u8;
const Canvas = struct {
    pixels: []Color,
    width: usize,

    fn rect(self: Canvas, x: usize, y: usize, w: usize, h: usize, color: Color) void {
        for (y..y + h) |row| @memset(self.pixels[row * self.width + x ..][0..w], color);
    }

    fn text(self: Canvas, x: usize, y: usize, width: usize, str: []const u8, color: Color, scale: usize) void {
        for (str, 0..) |c, i| {
            if ((i + 1) * 6 * scale > width) break;
            const rows = glyph(std.ascii.toUpper(c));
            for (rows, 0..) |bits, row| {
                for (0..5) |col| {
                    if (bits & (@as(u8, 16) >> @intCast(col)) != 0)
                        self.rect(x + (i * 6 + col) * scale, y + row * scale, scale, scale, color);
                }
            }
        }
    }

    fn draw(self: Canvas, x: usize, y: usize, w: usize, h: usize, tile: Tile, raw: []const u8) !void {
        self.rect(x, y, w + 2, h + header + 2, .{ 54, 60, 70, 255 });
        self.rect(x + 1, y + 1, w, header, .{ 26, 30, 37, 255 });
        const accent: Color = switch (tile.reason) {
            .hard_cut_after, .hard_cut_before => .{ 255, 188, 112, 255 },
            .state_cut => .{ 120, 218, 211, 255 },
            .cue => .{ 161, 193, 255, 255 },
            .sample => .{ 224, 229, 237, 255 },
        };
        self.text(x + 7, y + 6, w - 12, tile.label, accent, if (w >= 216) 2 else 1);
        var buf: [128]u8 = undefined;
        const clock = try std.fmt.bufPrint(&buf, "#{d}  {d:.3}S", .{ tile.frame, tile.t_sec });
        const ink: Color = .{ 201, 210, 222, 255 };
        self.text(x + 7, y + (if (w < 280) @as(usize, 22) else 26), w - 12, clock, ink, 1);
        const coc = if (@abs(tile.center_coc_px) < 0.05) 0 else tile.center_coc_px;
        const optics = try std.fmt.bufPrint(&buf, "FOCUS {d:.3}M  COC {d:.1}PX", .{ tile.focus_distance_m, coc });
        if (w >= 18 + (clock.len + optics.len) * 6) {
            self.text(x + w - 6 - optics.len * 6, y + 26, optics.len * 6, optics, ink, 1);
        } else {
            self.text(x + 7, y + 34, w - 12, optics, ink, 1);
        }
        for (0..h) |row| {
            const dst = self.pixels[(y + 1 + header + row) * self.width + x + 1 ..][0..w];
            @memcpy(std.mem.sliceAsBytes(dst), raw[(h - 1 - row) * w * 4 ..][0 .. w * 4]);
        }
    }
};

/// Paths resolve against cwd, as for render. The PNG and optional JSON are each replaced atomically.
pub fn renderCutSheet(allocator: std.mem.Allocator, project_dir: []const u8, s: *const stage.Stage, opts: CutSheetOptions) !void {
    try s.validate();
    const w: usize = opts.tile_width;
    const h: usize = opts.tile_height;
    if (opts.max_tiles == 0 or opts.max_tiles > 64 or w < 160 or h < 64 or w > 7680 or h > 4320 or opts.dof_taps == 0 or opts.dof_taps > 256) return error.InvalidCutSheetOptions;
    var storage: [64]Tile = undefined;
    var selection = Selection{ .buf = storage[0..opts.max_tiles], .total = s.totalFrames(), .fps = s.meta.fps };
    const tiles = selection.collect(s);
    var cols: usize = 1;
    while (cols * cols < tiles.len) cols += 1;
    const rows = (tiles.len + cols - 1) / cols;
    const width = margin + cols * (w + 2 + margin);
    const height = margin + rows * (h + header + 2 + margin);
    if (width > png.MAX_PNG_DIM or height > png.MAX_PNG_DIM or width * height > png.MAX_PNG_PIXELS) return error.PngDimensionsTooLarge;

    const cwd = try std.Io.Dir.cwd().realPathFileAlloc(safe_fs.defaultIo(), ".", allocator);
    defer allocator.free(cwd);
    const path = try std.Io.Dir.path.resolve(allocator, &.{ cwd, opts.out_path });
    defer allocator.free(path);
    try safe_fs.ensureParentUnderProjectNoSymlink(allocator, project_dir, path);
    const report = if (opts.report_path) |rp| try std.Io.Dir.path.resolve(allocator, &.{ cwd, rp }) else null;
    defer if (report) |rp| allocator.free(rp);
    if (report) |rp| {
        if (std.mem.eql(u8, path, rp)) return error.ConflictingOutputPaths;
        try safe_fs.ensureParentUnderProjectNoSymlink(allocator, project_dir, rp);
    }
    const protected_outs: []const []const u8 = if (report) |rp| &.{ path, rp } else &.{path};
    try render_4k.checkProtectedOutputs(allocator, project_dir, s, opts.stage_path, protected_outs);

    gl.preferSyncSoftwareJit();
    var egl = try kiln.headless.egl.EglHeadless.init(.{ .width = 16, .height = 16, .format = .rgba8 });
    defer egl.deinit();
    const caps = gl.GlCaps.queryLive();
    var cache = kiln.gfx.shaders.ProgramCache.init(allocator, kiln.gfx.gl.GlCaps.probe());
    defer cache.deinit(true);
    var pipe = try pipeline.Pipeline.initWithCache(caps, &cache, opts.tile_width, opts.tile_height);
    defer pipe.deinit();
    var media = try video.SceneMediaSet.init(allocator, project_dir, s, caps, false);
    defer media.deinit(true);
    const aspect = media.planeAspect();
    const canvas = Canvas{ .pixels = try allocator.alloc(Color, width * height), .width = width };
    defer allocator.free(canvas.pixels);
    @memset(canvas.pixels, .{ 12, 14, 18, 255 });
    const raw = try allocator.alloc(u8, w * h * 4);
    defer allocator.free(raw);
    for (tiles, 0..) |*tile, i| {
        const t = timeline.timeSecForFrame(tile.frame, s.meta.fps);
        const eval = timeline.evaluateWithAspects(s, t, tile.frame, aspect, media.object_aspects);
        try media.updateForEval(s, &eval);
        const out = pipe.renderScene(s, &eval, &media, .film, .{ .dof_taps = opts.dof_taps }, false);
        if (out.fbo == 0) return error.RenderFailed;
        pipe.readbackRgba8(out.fbo, raw);
        tile.t_sec = t;
        tile.focus_distance_m = eval.focus_distance_m;
        tile.focus_object = focusTarget(s, t);
        tile.camera_speed = timeline.telemetry(s, t, aspect).camera_speed;
        // The frontmost object under the centre, wherever it sits in depth (not the z=0 plane).
        const center = viewport.pickFocus(s, &eval, aspect, media.object_aspects, viewport.filmAspect(s), .{ 0.5, 0.5 });
        tile.center_coc_px = if (center) |hit| cocPx(s, &eval, pipeline.resolveFocusPlaneDistanceAtCenter(s, &eval, &media), hit.distance_m) else 0;
        if (s.objects) |objs| {
            for (objs) |*obj| tile.visible_objects += @intFromBool(timeline.evaluateObject(obj, t).isVisible());
        } else tile.visible_objects = 1;
        try canvas.draw(margin + (i % cols) * (w + 2 + margin), margin + (i / cols) * (h + header + 2 + margin), w, h, tile.*, raw);
    }
    // savePng uses Kiln encodePng for top-down RGBA and Dolly's atomic no-symlink writer.
    try png.savePng(allocator, path, @intCast(width), @intCast(height), std.mem.sliceAsBytes(canvas.pixels), false);
    if (report) |rp| {
        var json: std.Io.Writer.Allocating = .init(allocator);
        defer json.deinit();
        try std.json.Stringify.value(.{ .fps = s.meta.fps, .columns = cols, .tiles = tiles }, .{ .whitespace = .indent_2 }, &json.writer);
        try stage.writeBytesAtomic(rp, json.written());
    }
}

// Same 5x7 uppercase glyphs as the Sound Sheet. Each byte is a row, MSB at the left.
fn glyph(c: u8) [7]u8 {
    return switch (c) {
        'A' => .{ 14, 17, 17, 31, 17, 17, 17 },
        'B' => .{ 30, 17, 17, 30, 17, 17, 30 },
        'C' => .{ 14, 17, 16, 16, 16, 17, 14 },
        'D' => .{ 28, 18, 17, 17, 17, 18, 28 },
        'E' => .{ 31, 16, 16, 30, 16, 16, 31 },
        'F' => .{ 31, 16, 16, 30, 16, 16, 16 },
        'G' => .{ 14, 17, 16, 23, 17, 17, 15 },
        'H' => .{ 17, 17, 17, 31, 17, 17, 17 },
        'I' => .{ 14, 4, 4, 4, 4, 4, 14 },
        'J' => .{ 7, 2, 2, 2, 18, 18, 12 },
        'K' => .{ 17, 18, 20, 24, 20, 18, 17 },
        'L' => .{ 16, 16, 16, 16, 16, 16, 31 },
        'M' => .{ 17, 27, 21, 21, 17, 17, 17 },
        'N' => .{ 17, 25, 21, 19, 17, 17, 17 },
        'O' => .{ 14, 17, 17, 17, 17, 17, 14 },
        'P' => .{ 30, 17, 17, 30, 16, 16, 16 },
        'Q' => .{ 14, 17, 17, 17, 21, 18, 13 },
        'R' => .{ 30, 17, 17, 30, 20, 18, 17 },
        'S' => .{ 15, 16, 16, 14, 1, 1, 30 },
        'T' => .{ 31, 4, 4, 4, 4, 4, 4 },
        'U' => .{ 17, 17, 17, 17, 17, 17, 14 },
        'V' => .{ 17, 17, 17, 17, 17, 10, 4 },
        'W' => .{ 17, 17, 17, 21, 21, 27, 17 },
        'X' => .{ 17, 17, 10, 4, 10, 17, 17 },
        'Y' => .{ 17, 17, 10, 4, 4, 4, 4 },
        'Z' => .{ 31, 1, 2, 4, 8, 16, 31 },
        '0' => .{ 14, 17, 19, 21, 25, 17, 14 },
        '1' => .{ 4, 12, 4, 4, 4, 4, 14 },
        '2' => .{ 14, 17, 1, 6, 8, 16, 31 },
        '3' => .{ 30, 1, 1, 14, 1, 1, 30 },
        '4' => .{ 2, 6, 10, 18, 31, 2, 2 },
        '5' => .{ 31, 16, 30, 1, 1, 17, 14 },
        '6' => .{ 14, 16, 30, 17, 17, 17, 14 },
        '7' => .{ 31, 1, 2, 4, 8, 8, 8 },
        '8' => .{ 14, 17, 17, 14, 17, 17, 14 },
        '9' => .{ 14, 17, 17, 15, 1, 1, 14 },
        '-' => .{ 0, 0, 0, 31, 0, 0, 0 },
        '.' => .{ 0, 0, 0, 0, 0, 12, 12 },
        ':' => .{ 0, 12, 12, 0, 12, 12, 0 },
        '_' => .{ 0, 0, 0, 0, 0, 0, 31 },
        '#' => .{ 10, 10, 31, 10, 31, 10, 10 },
        else => @splat(0),
    };
}
