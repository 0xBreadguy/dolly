const std = @import("std");
const png_io = @import("../renderer/png_io.zig");
const safe_fs = @import("safe_fs.zig");

pub const SAMPLE_STUDIO_FILE = "01-studio.png";
pub const SAMPLE_PALETTE_FILE = "02-command-palette.png";
pub const SAMPLE_STUDIO_REL = "frames/" ++ SAMPLE_STUDIO_FILE;
pub const SAMPLE_PALETTE_REL = "frames/" ++ SAMPLE_PALETTE_FILE;

/// SHA-256 of the decoded RGBA8 pixels of the unmodified starter frames that `dolly init` writes.
/// `removeIfUnmodifiedSampleFrame` compares against these instead of re-rasterising 4K frames;
/// the "v0.3.0 review fixes: WS-C" tests regenerate the frames and check the digests still match.
pub const SAMPLE_STUDIO_RGBA_SHA256 = "65b40e5f145c2ec859cf9b7f02da5c2ef0227e80ce26e5d79265cd4e94d5189b";
pub const SAMPLE_PALETTE_RGBA_SHA256 = "edc3db264ab5dc4d7e9ebb027d35fcb2f9ee9550bfa3e4be4e811bd8cad14045";
pub const SAMPLE_WIDTH: u32 = 3840;
pub const SAMPLE_HEIGHT: u32 = 2160;

/// Lowercase hex SHA-256 of `bytes`.
pub fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// Reads width/height from a PNG's IHDR (the first 24 bytes) without decoding it.
fn readPngSize(path: []const u8) ?[2]u32 {
    const io = safe_fs.defaultIo();
    var f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer f.close(io);
    var hdr: [24]u8 = undefined;
    const n = f.readPositionalAll(io, &hdr, 0) catch return null;
    if (n < 24) return null;
    const sig = [_]u8{ 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A };
    if (!std.mem.eql(u8, hdr[0..8], &sig) or !std.mem.eql(u8, hdr[12..16], "IHDR")) return null;
    return .{ std.mem.readInt(u32, hdr[16..20], .big), std.mem.readInt(u32, hdr[20..24], .big) };
}

/// Removes `<project_dir>/frames/<file_name>` ONLY if it is a regular (non-symlink) file whose
/// decoded RGBA pixels match Dolly's unmodified procedural starter sample frame bit-for-bit
/// (by SHA-256). Any other size is rejected from the PNG header before decoding.
/// Returns `true` if the unmodified starter file was removed, `false` if absent or user-modified.
pub fn removeIfUnmodifiedSampleFrame(
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    file_name: []const u8,
) !bool {
    const is_studio = std.mem.eql(u8, file_name, SAMPLE_STUDIO_FILE);
    const is_palette = std.mem.eql(u8, file_name, SAMPLE_PALETTE_FILE);
    if (!is_studio and !is_palette) return false;

    const frames_dir = try std.Io.Dir.path.join(allocator, &.{ project_dir, "frames" });
    defer allocator.free(frames_dir);
    safe_fs.rejectSymlinkPath(frames_dir) catch return false;

    const full_path = try std.Io.Dir.path.join(allocator, &.{ frames_dir, file_name });
    defer allocator.free(full_path);
    safe_fs.rejectSymlinkPath(full_path) catch return false;

    const io = safe_fs.defaultIo();
    const st = std.Io.Dir.cwd().statFile(io, full_path, .{ .follow_symlinks = false }) catch return false;
    if (st.kind != .file) return false;

    const size = readPngSize(full_path) orelse return false;
    if (size[0] != SAMPLE_WIDTH or size[1] != SAMPLE_HEIGHT) return false;

    var decoded = png_io.loadPng(allocator, full_path) catch return false;
    defer decoded.deinit(allocator);
    if (decoded.width != SAMPLE_WIDTH or decoded.height != SAMPLE_HEIGHT) return false;

    const expected = if (is_palette) SAMPLE_PALETTE_RGBA_SHA256 else SAMPLE_STUDIO_RGBA_SHA256;
    const actual = sha256Hex(decoded.pixels);
    if (!std.mem.eql(u8, &actual, expected)) return false;

    std.Io.Dir.cwd().deleteFile(io, full_path) catch return false;
    return true;
}

const Rgba = [4]u8;

const Canvas = struct {
    w: u32,
    h: u32,
    px: []u8,

    fn fill(self: *Canvas, c: Rgba) void {
        var i: usize = 0;
        while (i < self.px.len) : (i += 4) {
            self.px[i + 0] = c[0];
            self.px[i + 1] = c[1];
            self.px[i + 2] = c[2];
            self.px[i + 3] = c[3];
        }
    }

    fn blendPixel(self: *Canvas, x: i32, y: i32, c: Rgba, alpha_mul: f32) void {
        if (x < 0 or y < 0 or x >= @as(i32, @intCast(self.w)) or y >= @as(i32, @intCast(self.h))) return;
        const a = (@as(f32, @floatFromInt(c[3])) / 255.0) * alpha_mul;
        if (a <= 0.001) return;
        const idx: usize = (@as(usize, @intCast(y)) * @as(usize, self.w) + @as(usize, @intCast(x))) * 4;
        if (a >= 0.999) {
            self.px[idx + 0] = c[0];
            self.px[idx + 1] = c[1];
            self.px[idx + 2] = c[2];
            self.px[idx + 3] = 255;
            return;
        }
        const inv = 1.0 - a;
        self.px[idx + 0] = @intFromFloat(@as(f32, @floatFromInt(c[0])) * a + @as(f32, @floatFromInt(self.px[idx + 0])) * inv);
        self.px[idx + 1] = @intFromFloat(@as(f32, @floatFromInt(c[1])) * a + @as(f32, @floatFromInt(self.px[idx + 1])) * inv);
        self.px[idx + 2] = @intFromFloat(@as(f32, @floatFromInt(c[2])) * a + @as(f32, @floatFromInt(self.px[idx + 2])) * inv);
        self.px[idx + 3] = 255;
    }

    fn fillRect(self: *Canvas, x0: i32, y0: i32, w: i32, h: i32, c: Rgba) void {
        const sx = @max(0, x0);
        const sy = @max(0, y0);
        const ex = @min(@as(i32, @intCast(self.w)), x0 + w);
        const ey = @min(@as(i32, @intCast(self.h)), y0 + h);
        var y = sy;
        while (y < ey) : (y += 1) {
            var x = sx;
            while (x < ex) : (x += 1) {
                self.blendPixel(x, y, c, 1.0);
            }
        }
    }

    fn fillRoundRect(self: *Canvas, x0: i32, y0: i32, w: i32, h: i32, r: f32, fill_col: Rgba, border_col: ?Rgba, border_w: f32) void {
        const sx = @max(0, x0 - 2);
        const sy = @max(0, y0 - 2);
        const ex = @min(@as(i32, @intCast(self.w)), x0 + w + 2);
        const ey = @min(@as(i32, @intCast(self.h)), y0 + h + 2);
        const cx = @as(f32, @floatFromInt(x0)) + @as(f32, @floatFromInt(w)) * 0.5;
        const cy = @as(f32, @floatFromInt(y0)) + @as(f32, @floatFromInt(h)) * 0.5;
        const hx = @as(f32, @floatFromInt(w)) * 0.5 - r;
        const hy = @as(f32, @floatFromInt(h)) * 0.5 - r;

        var y = sy;
        while (y < ey) : (y += 1) {
            const dy = @abs(@as(f32, @floatFromInt(y)) + 0.5 - cy) - hy;
            var x = sx;
            while (x < ex) : (x += 1) {
                const dx = @abs(@as(f32, @floatFromInt(x)) + 0.5 - cx) - hx;
                const qx = @max(dx, 0.0);
                const qy = @max(dy, 0.0);
                const d = @sqrt(qx * qx + qy * qy) + @min(@max(dx, dy), 0.0) - r;
                if (d > 1.5) continue;
                const cov = std.math.clamp(0.5 - d, 0.0, 1.0);
                if (cov <= 0.001) continue;
                self.blendPixel(x, y, fill_col, cov);
                if (border_col) |bc| {
                    if (d > -border_w - 1.0) {
                        const bcov = std.math.clamp(0.5 - @abs(d + border_w * 0.5) + border_w * 0.5, 0.0, 1.0) * cov;
                        self.blendPixel(x, y, bc, bcov);
                    }
                }
            }
        }
    }

    fn fillCircle(self: *Canvas, cx: f32, cy: f32, r: f32, col: Rgba) void {
        const sx = @max(0, @as(i32, @intFromFloat(@floor(cx - r - 2.0))));
        const sy = @max(0, @as(i32, @intFromFloat(@floor(cy - r - 2.0))));
        const ex = @min(@as(i32, @intCast(self.w)), @as(i32, @intFromFloat(@ceil(cx + r + 2.0))));
        const ey = @min(@as(i32, @intCast(self.h)), @as(i32, @intFromFloat(@ceil(cy + r + 2.0))));
        var y = sy;
        while (y < ey) : (y += 1) {
            const dy = @as(f32, @floatFromInt(y)) + 0.5 - cy;
            var x = sx;
            while (x < ex) : (x += 1) {
                const dx = @as(f32, @floatFromInt(x)) + 0.5 - cx;
                const d = @sqrt(dx * dx + dy * dy) - r;
                const cov = std.math.clamp(0.5 - d, 0.0, 1.0);
                if (cov > 0.001) self.blendPixel(x, y, col, cov);
            }
        }
    }

    fn addRadialGlow(self: *Canvas, cx: f32, cy: f32, radius: f32, col: [3]f32, strength: f32) void {
        const sx = @max(0, @as(i32, @intFromFloat(@floor(cx - radius))));
        const sy = @max(0, @as(i32, @intFromFloat(@floor(cy - radius))));
        const ex = @min(@as(i32, @intCast(self.w)), @as(i32, @intFromFloat(@ceil(cx + radius))));
        const ey = @min(@as(i32, @intCast(self.h)), @as(i32, @intFromFloat(@ceil(cy + radius))));
        const inv_r2 = 1.0 / (radius * radius);
        var y = sy;
        while (y < ey) : (y += 1) {
            const dy = @as(f32, @floatFromInt(y)) - cy;
            var x = sx;
            while (x < ex) : (x += 1) {
                const dx = @as(f32, @floatFromInt(x)) - cx;
                const d2 = (dx * dx + dy * dy) * inv_r2;
                if (d2 >= 1.0) continue;
                const f = (1.0 - d2) * (1.0 - d2) * strength;
                const idx: usize = (@as(usize, @intCast(y)) * @as(usize, self.w) + @as(usize, @intCast(x))) * 4;
                self.px[idx + 0] = @intFromFloat(@min(255.0, @as(f32, @floatFromInt(self.px[idx + 0])) + col[0] * f));
                self.px[idx + 1] = @intFromFloat(@min(255.0, @as(f32, @floatFromInt(self.px[idx + 1])) + col[1] * f));
                self.px[idx + 2] = @intFromFloat(@min(255.0, @as(f32, @floatFromInt(self.px[idx + 2])) + col[2] * f));
            }
        }
    }

    fn drawText(self: *Canvas, x0: i32, y0: i32, scale: i32, text: []const u8, col: Rgba) void {
        var cx = x0;
        for (text) |ch| {
            const bits = glyph5x7(ch);
            for (0..7) |row| {
                const row_bits = bits[row];
                for (0..5) |col_i| {
                    if ((row_bits & (@as(u8, 1) << @intCast(4 - col_i))) != 0) {
                        self.fillRect(
                            cx + @as(i32, @intCast(col_i)) * scale,
                            y0 + @as(i32, @intCast(row)) * scale,
                            scale,
                            scale,
                            col,
                        );
                    }
                }
            }
            cx += 6 * scale;
        }
    }
};

fn glyph5x7(ch_raw: u8) [7]u8 {
    const ch = std.ascii.toUpper(ch_raw);
    return switch (ch) {
        'A' => .{ 0b01110, 0b10001, 0b10001, 0b11111, 0b10001, 0b10001, 0b10001 },
        'B' => .{ 0b11110, 0b10001, 0b10001, 0b11110, 0b10001, 0b10001, 0b11110 },
        'C' => .{ 0b01110, 0b10001, 0b10000, 0b10000, 0b10000, 0b10001, 0b01110 },
        'D' => .{ 0b11100, 0b10010, 0b10001, 0b10001, 0b10001, 0b10010, 0b11100 },
        'E' => .{ 0b11111, 0b10000, 0b10000, 0b11110, 0b10000, 0b10000, 0b11111 },
        'F' => .{ 0b11111, 0b10000, 0b10000, 0b11110, 0b10000, 0b10000, 0b10000 },
        'G' => .{ 0b01110, 0b10001, 0b10000, 0b10111, 0b10001, 0b10001, 0b01111 },
        'H' => .{ 0b10001, 0b10001, 0b10001, 0b11111, 0b10001, 0b10001, 0b10001 },
        'I' => .{ 0b01110, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110 },
        'J' => .{ 0b00111, 0b00010, 0b00010, 0b00010, 0b10010, 0b10010, 0b01100 },
        'K' => .{ 0b10001, 0b10010, 0b10100, 0b11000, 0b10100, 0b10010, 0b10001 },
        'L' => .{ 0b10000, 0b10000, 0b10000, 0b10000, 0b10000, 0b10000, 0b11111 },
        'M' => .{ 0b10001, 0b11011, 0b10101, 0b10101, 0b10001, 0b10001, 0b10001 },
        'N' => .{ 0b10001, 0b11001, 0b10101, 0b10011, 0b10001, 0b10001, 0b10001 },
        'O' => .{ 0b01110, 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b01110 },
        'P' => .{ 0b11110, 0b10001, 0b10001, 0b11110, 0b10000, 0b10000, 0b10000 },
        'Q' => .{ 0b01110, 0b10001, 0b10001, 0b10001, 0b10101, 0b10010, 0b01101 },
        'R' => .{ 0b11110, 0b10001, 0b10001, 0b11110, 0b10100, 0b10010, 0b10001 },
        'S' => .{ 0b01111, 0b10000, 0b10000, 0b01110, 0b00001, 0b00001, 0b11110 },
        'T' => .{ 0b11111, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100 },
        'U' => .{ 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b01110 },
        'V' => .{ 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b01010, 0b00100 },
        'W' => .{ 0b10001, 0b10001, 0b10001, 0b10101, 0b10101, 0b11011, 0b10001 },
        'X' => .{ 0b10001, 0b10001, 0b01010, 0b00100, 0b01010, 0b10001, 0b10001 },
        'Y' => .{ 0b10001, 0b10001, 0b01010, 0b00100, 0b00100, 0b00100, 0b00100 },
        'Z' => .{ 0b11111, 0b00001, 0b00010, 0b00100, 0b01000, 0b10000, 0b11111 },
        '0' => .{ 0b01110, 0b10011, 0b10101, 0b10101, 0b11001, 0b10001, 0b01110 },
        '1' => .{ 0b00100, 0b01100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110 },
        '2' => .{ 0b01110, 0b10001, 0b00001, 0b00110, 0b01000, 0b10000, 0b11111 },
        '3' => .{ 0b11110, 0b00001, 0b00001, 0b01110, 0b00001, 0b00001, 0b11110 },
        '4' => .{ 0b00010, 0b00110, 0b01010, 0b10010, 0b11111, 0b00010, 0b00010 },
        '5' => .{ 0b11111, 0b10000, 0b11110, 0b00001, 0b00001, 0b10001, 0b01110 },
        '6' => .{ 0b01110, 0b10000, 0b11110, 0b10001, 0b10001, 0b10001, 0b01110 },
        '7' => .{ 0b11111, 0b00001, 0b00010, 0b00100, 0b01000, 0b01000, 0b01000 },
        '8' => .{ 0b01110, 0b10001, 0b10001, 0b01110, 0b10001, 0b10001, 0b01110 },
        '9' => .{ 0b01110, 0b10001, 0b10001, 0b01111, 0b00001, 0b00010, 0b01100 },
        '.' => .{ 0b00000, 0b00000, 0b00000, 0b00000, 0b00000, 0b01100, 0b01100 },
        ',' => .{ 0b00000, 0b00000, 0b00000, 0b00000, 0b00100, 0b00100, 0b01000 },
        '@' => .{ 0b01110, 0b10001, 0b10111, 0b10101, 0b10111, 0b10000, 0b01110 },
        ':' => .{ 0b00000, 0b01100, 0b01100, 0b00000, 0b01100, 0b01100, 0b00000 },
        '-' => .{ 0b00000, 0b00000, 0b00000, 0b11111, 0b00000, 0b00000, 0b00000 },
        '/' => .{ 0b00001, 0b00010, 0b00010, 0b00100, 0b01000, 0b01000, 0b10000 },
        '_' => .{ 0b00000, 0b00000, 0b00000, 0b00000, 0b00000, 0b00000, 0b11111 },
        '+' => .{ 0b00000, 0b00100, 0b00100, 0b11111, 0b00100, 0b00100, 0b00000 },
        '>' => .{ 0b10000, 0b01000, 0b00100, 0b00010, 0b00100, 0b01000, 0b10000 },
        '(' => .{ 0b00010, 0b00100, 0b01000, 0b01000, 0b01000, 0b00100, 0b00010 },
        ')' => .{ 0b01000, 0b00100, 0b00010, 0b00010, 0b00010, 0b00100, 0b01000 },
        '%' => .{ 0b11001, 0b11010, 0b00010, 0b00100, 0b01000, 0b01011, 0b10011 },
        '[' => .{ 0b01110, 0b01000, 0b01000, 0b01000, 0b01000, 0b01000, 0b01110 },
        ']' => .{ 0b01110, 0b00010, 0b00010, 0b00010, 0b00010, 0b00010, 0b01110 },
        else => .{ 0, 0, 0, 0, 0, 0, 0 },
    };
}

/// Generates crisp @4x (3840x2160) dark-mode studio UI sample frames so `dolly init`
/// immediately showcases macro RGB subpixels, physical DoF, specular sheen, bloom, and state crossfades.
pub fn generateSampleFrames(allocator: std.mem.Allocator, frames_dir: []const u8) !void {
    const w: u32 = 3840;
    const h: u32 = 2160;
    const pixels = try allocator.alloc(u8, @as(usize, w) * @as(usize, h) * 4);
    defer allocator.free(pixels);

    var canvas = Canvas{ .w = w, .h = h, .px = pixels };

    // Frame 1: Base dark cinema/dev studio UI
    drawStudioBase(&canvas);
    const p1 = try std.Io.Dir.path.join(allocator, &.{ frames_dir, "01-studio.png" });
    defer allocator.free(p1);
    try png_io.savePng(allocator, p1, w, h, pixels, false);

    // Frame 2: Command Palette state overlay
    drawCommandPaletteOverlay(&canvas);
    const p2 = try std.Io.Dir.path.join(allocator, &.{ frames_dir, "02-command-palette.png" });
    defer allocator.free(p2);
    try png_io.savePng(allocator, p2, w, h, pixels, false);
}

/// SHA-256 digests (studio, palette) of freshly rasterised starter frame pixels. The WS-C tests
/// compare these with `SAMPLE_*_RGBA_SHA256` so a drawing change can't silently stop capture from
/// recognising (and cleaning up) unmodified starter frames.
pub fn computeSampleDigests(allocator: std.mem.Allocator) ![2][64]u8 {
    const pixels = try allocator.alloc(u8, @as(usize, SAMPLE_WIDTH) * @as(usize, SAMPLE_HEIGHT) * 4);
    defer allocator.free(pixels);
    var canvas = Canvas{ .w = SAMPLE_WIDTH, .h = SAMPLE_HEIGHT, .px = pixels };
    drawStudioBase(&canvas);
    const studio = sha256Hex(pixels);
    drawCommandPaletteOverlay(&canvas);
    return .{ studio, sha256Hex(pixels) };
}

fn drawStudioBase(c: *Canvas) void {
    // Deep charcoal studio backdrop
    c.fill(.{ 13, 15, 20, 255 });

    // Subtle atmospheric accent washes inside the UI
    c.addRadialGlow(1100, 520, 1200, .{ 58, 128, 255 }, 0.14);
    c.addRadialGlow(2950, 1480, 1100, .{ 255, 142, 62 }, 0.11);

    // Top window chrome bar (h=132)
    c.fillRect(0, 0, 3840, 132, .{ 20, 23, 30, 255 });
    c.fillRect(0, 132, 3840, 3, .{ 44, 50, 64, 255 });

    // Traffic lights
    c.fillCircle(84, 66, 18, .{ 255, 95, 87, 255 });
    c.fillCircle(146, 66, 18, .{ 254, 188, 46, 255 });
    c.fillCircle(208, 66, 18, .{ 40, 200, 64, 255 });

    // Window title + status pill
    c.drawText(310, 46, 6, "DOLLY STAGE  //  MACRO 85MM F/1.8", .{ 225, 232, 245, 255 });
    c.fillRoundRect(3060, 32, 340, 68, 34, .{ 22, 62, 46, 255 }, .{ 52, 211, 153, 255 }, 3.0);
    c.fillCircle(3104, 66, 12, .{ 52, 211, 153, 255 });
    c.drawText(3136, 49, 5, "LIVE 60 FPS", .{ 167, 243, 208, 255 });
    c.fillRoundRect(3436, 32, 332, 68, 20, .{ 56, 139, 253, 255 }, .{ 147, 197, 253, 255 }, 3.0);
    c.drawText(3484, 49, 5, "RENDER 4K", .{ 255, 255, 255, 255 });

    // Left sidebar (w=720)
    c.fillRect(0, 135, 720, 2025, .{ 17, 20, 26, 255 });
    c.fillRect(720, 135, 3, 2025, .{ 40, 46, 58, 255 });

    c.drawText(64, 212, 5, "SHOT PRESETS", .{ 126, 138, 160, 255 });
    const nav_items = [_][]const u8{
        "MACRO REVEAL",
        "CINEMATIC ORBIT",
        "FOCUS RACK",
        "HERO TILT",
    };
    for (nav_items, 0..) |item, i| {
        const y: i32 = 292 + @as(i32, @intCast(i)) * 116;
        if (i == 0) {
            c.fillRoundRect(44, y, 632, 92, 22, .{ 33, 46, 72, 255 }, .{ 88, 166, 255, 255 }, 3.0);
            c.fillCircle(88, @floatFromInt(y + 46), 11, .{ 88, 166, 255, 255 });
            c.drawText(124, y + 29, 5, item, .{ 248, 250, 252, 255 });
        } else {
            c.fillRoundRect(44, y, 632, 92, 22, .{ 24, 28, 36, 255 }, .{ 42, 48, 60, 255 }, 2.0);
            c.drawText(92, y + 29, 5, item, .{ 176, 188, 208, 255 });
        }
    }

    // Sidebar Inspector Sliders mockup (high-contrast macro detail!)
    c.drawText(64, 830, 5, "LENS + SURFACE", .{ 126, 138, 160, 255 });
    const sliders = [_]struct { label: []const u8, val: []const u8, frac: f32, col: Rgba }{
        .{ .label = "APERTURE", .val = "F/1.4", .frac = 0.78, .col = .{ 56, 189, 248, 255 } },
        .{ .label = "SUBPIXELS", .val = "3.4X", .frac = 0.88, .col = .{ 52, 211, 153, 255 } },
        .{ .label = "GLASS SHEEN", .val = "24%", .frac = 0.42, .col = .{ 251, 191, 36, 255 } },
        .{ .label = "BLOOM", .val = "0.20", .frac = 0.56, .col = .{ 244, 114, 182, 255 } },
    };
    for (sliders, 0..) |sl, i| {
        const y: i32 = 918 + @as(i32, @intCast(i)) * 190;
        c.drawText(64, y, 4, sl.label, .{ 164, 176, 196, 255 });
        c.drawText(488, y, 4, sl.val, .{ 245, 248, 255, 255 });
        c.fillRoundRect(64, y + 58, 592, 22, 11, .{ 32, 38, 48, 255 }, null, 0);
        const fw: i32 = @intFromFloat(592.0 * sl.frac);
        c.fillRoundRect(64, y + 58, fw, 22, 11, sl.col, null, 0);
        c.fillCircle(64.0 + @as(f32, @floatFromInt(fw)), @floatFromInt(y + 69), 20, .{ 255, 255, 255, 255 });
    }

    // Main workspace: 3 Hero Telemetry Cards across the center-top (prime macro focus zone!)
    const cards = [_]struct { title: []const u8, big: []const u8, sub: []const u8, accent: Rgba }{
        .{ .title = "DOF TAPS", .big = "256", .sub = "GOLDEN SPIRAL", .accent = .{ 56, 189, 248, 255 } },
        .{ .title = "HDR TARGET", .big = "16F", .sub = "DEPTH IN ALPHA", .accent = .{ 52, 211, 153, 255 } },
        .{ .title = "EXPORT GATE", .big = "4K60", .sub = "PRORES / H264", .accent = .{ 251, 146, 60, 255 } },
    };
    for (cards, 0..) |card, i| {
        const cx: i32 = 796 + @as(i32, @intCast(i)) * 994;
        c.fillRoundRect(cx, 206, 944, 412, 34, .{ 22, 26, 35, 255 }, .{ 54, 64, 84, 255 }, 3.0);
        c.fillRoundRect(cx + 48, 254, 16, 86, 8, card.accent, null, 0);
        c.drawText(cx + 92, 266, 5, card.title, .{ 152, 166, 190, 255 });
        c.drawText(cx + 92, 366, 14, card.big, .{ 252, 254, 255, 255 });
        c.drawText(cx + 92, 520, 5, card.sub, card.accent);
    }

    // Center hero panel: Shader Pipeline + Signal Waveform + Crisp Code Lines (center focal target!)
    c.fillRoundRect(796, 672, 2932, 920, 36, .{ 19, 23, 31, 255 }, .{ 58, 70, 92, 255 }, 3.0);
    c.drawText(864, 736, 6, "PASS 01  //  RGB SUBPIXEL + FWIDTH ANTI-SHIMMER", .{ 240, 246, 255, 255 });
    c.fillRoundRect(864, 816, 2796, 3, 1, .{ 44, 52, 68, 255 }, null, 0);

    // Syntax-highlighted GLSL snippet on left half of hero panel
    const code_lines = [_]struct { text: []const u8, col: Rgba }{
        .{ .text = "VEC2 PX = VUV * UVIRTUALRES", .col = .{ 125, 211, 252, 255 } },
        .{ .text = "FLOAT VIS = 1.0 - SMOOTHSTEP(0.1, 0.3, FWIDTH(PX))", .col = .{ 252, 211, 77, 255 } },
        .{ .text = "VEC3 MASK = SUBPIXEL_STRIPE(FRACT(PX)) * 3.4", .col = .{ 110, 231, 183, 255 } },
        .{ .text = "VEC3 GLASS = FRESNEL(N, V) * OVERHEAD_POOL", .col = .{ 244, 114, 182, 255 } },
        .{ .text = "OUTSCENE = VEC4(RADIANCE_HDR, LINEAR_VIEW_DEPTH)", .col = .{ 248, 250, 252, 255 } },
    };
    for (code_lines, 0..) |line, i| {
        const y: i32 = 884 + @as(i32, @intCast(i)) * 124;
        c.fillRoundRect(864, y - 16, 1790, 96, 18, .{ 14, 17, 24, 255 }, .{ 34, 42, 56, 255 }, 2.0);
        c.drawText(900, y + 12, 5, line.text, line.col);
    }

    // Right half: Live Neon Spectrum / Cue Waveform Card (gorgeous bloom + bokeh subject!)
    c.fillRoundRect(2714, 868, 946, 646, 28, .{ 13, 16, 23, 255 }, .{ 52, 64, 86, 255 }, 2.5);
    c.drawText(2764, 916, 5, "OPTICAL SPECTRUM + CUES", .{ 186, 200, 224, 255 });
    for (0..26) |b| {
        const bf: f32 = @floatFromInt(b);
        const wave = 0.28 + 0.62 * @abs(@sin(bf * 0.42 + 0.5) * @cos(bf * 0.17));
        const bar_h: i32 = @intFromFloat(wave * 410.0);
        const bx: i32 = 2766 + @as(i32, @intCast(b)) * 33;
        const by: i32 = 1440 - bar_h;
        const col: Rgba = if (b == 13)
            .{ 255, 255, 255, 255 }
        else if (b < 9)
            .{ 56, 189, 248, 255 }
        else if (b < 18)
            .{ 52, 211, 153, 255 }
        else
            .{ 251, 146, 60, 255 };
        c.fillRoundRect(bx, by, 20, bar_h, 10, col, null, 0);
    }
    // Bright bloom beacon at center cue
    c.addRadialGlow(3205, 1180, 260, .{ 120, 235, 255 }, 0.35);

    // Bottom Timeline Dock
    c.fillRoundRect(796, 1646, 2932, 434, 34, .{ 18, 21, 29, 255 }, .{ 46, 54, 70, 255 }, 3.0);
    c.drawText(864, 1702, 5, "TIMELINE  //  00:00.00  ->  00:04.00  (60 FPS)", .{ 196, 208, 228, 255 });
    // States track
    c.fillRoundRect(864, 1788, 1340, 92, 18, .{ 30, 58, 95, 255 }, .{ 96, 165, 250, 255 }, 3.0);
    c.drawText(908, 1816, 5, "STATE 01: STUDIO STAGE", .{ 239, 246, 255, 255 });
    c.fillRoundRect(2234, 1788, 1426, 92, 18, .{ 36, 68, 56, 255 }, .{ 52, 211, 153, 255 }, 3.0);
    c.drawText(2278, 1816, 5, "STATE 02: COMMAND PALETTE", .{ 209, 250, 229, 255 });
    // Camera keyframes track
    c.fillRoundRect(864, 1916, 2796, 92, 18, .{ 25, 29, 39, 255 }, .{ 48, 56, 72, 255 }, 2.0);
    c.fillCircle(912, 1962, 22, .{ 251, 191, 36, 255 });
    c.fillCircle(2234, 1962, 22, .{ 56, 189, 248, 255 });
    c.fillCircle(3612, 1962, 22, .{ 244, 114, 182, 255 });
    c.drawText(964, 1946, 4, "MACRO ENTRY", .{ 253, 230, 138, 255 });
    c.drawText(2284, 1946, 4, "PALETTE RACK", .{ 186, 230, 253, 255 });
}

fn drawCommandPaletteOverlay(c: *Canvas) void {
    // Dim underlying UI cleanly
    c.fillRect(0, 0, 3840, 2160, .{ 6, 8, 13, 135 });

    // Glowing floating Command Palette modal centered right in the macro frame
    c.addRadialGlow(1920, 960, 1050, .{ 56, 189, 248 }, 0.24);
    c.fillRoundRect(920, 440, 2000, 1180, 48, .{ 22, 27, 38, 255 }, .{ 96, 165, 250, 255 }, 4.0);

    // Search input row
    c.fillRoundRect(984, 512, 1872, 148, 26, .{ 13, 17, 25, 255 }, .{ 56, 189, 248, 255 }, 3.0);
    c.drawText(1048, 562, 7, "> RENDER 4K PRORES 4444", .{ 248, 250, 255, 255 });
    // Glowing cursor bar
    c.fillRect(2044, 548, 12, 76, .{ 56, 189, 248, 255 });

    const actions = [_]struct { label: []const u8, badge: []const u8, active: bool }{
        .{ .label = "EXPORT 4K 60FPS  (256-TAP DOF)", .badge = "ENTER", .active = true },
        .{ .label = "VERIFY EXPORTED CUES VIA FFMPEG", .badge = "CUES", .active = false },
        .{ .label = "SWITCH VIEWPORT: 6-UP PASSES", .badge = "TAB", .active = false },
        .{ .label = "APPLY PRESET: FOCUS RACK", .badge = "F2", .active = false },
        .{ .label = "CAPTURE @4X LOCALHOST STATES", .badge = "URL", .active = false },
    };

    for (actions, 0..) |act, i| {
        const y: i32 = 716 + @as(i32, @intCast(i)) * 164;
        if (act.active) {
            c.fillRoundRect(984, y, 1872, 136, 24, .{ 32, 68, 112, 255 }, .{ 125, 211, 252, 255 }, 3.5);
            c.drawText(1048, y + 48, 6, act.label, .{ 255, 255, 255, 255 });
            c.fillRoundRect(2560, y + 28, 248, 80, 18, .{ 56, 189, 248, 255 }, null, 0);
            c.drawText(2608, y + 51, 5, act.badge, .{ 10, 14, 22, 255 });
        } else {
            c.fillRoundRect(984, y, 1872, 136, 24, .{ 26, 31, 43, 255 }, .{ 46, 54, 72, 255 }, 2.0);
            c.drawText(1048, y + 48, 6, act.label, .{ 198, 210, 228, 255 });
            c.fillRoundRect(2580, y + 32, 228, 72, 16, .{ 36, 43, 58, 255 }, null, 0);
            c.drawText(2628, y + 51, 5, act.badge, .{ 152, 166, 190, 255 });
        }
    }
}
