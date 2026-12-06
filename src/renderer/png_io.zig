const std = @import("std");

const c = @cImport({
    @cInclude("png.h");
    @cInclude("stdio.h");
});

pub const ImageRgba = struct {
    width: u32,
    height: u32,
    /// Top-down tightly packed RGBA8 pixels (width * height * 4 bytes).
    pixels: []u8,

    pub fn deinit(self: *ImageRgba, allocator: std.mem.Allocator) void {
        allocator.free(self.pixels);
        self.pixels = &.{};
    }
};

pub fn loadPng(allocator: std.mem.Allocator, path: []const u8) !ImageRgba {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);

    var image: c.png_image = std.mem.zeroes(c.png_image);
    image.version = c.PNG_IMAGE_VERSION;

    if (c.png_image_begin_read_from_file(&image, path_z.ptr) == 0) {
        return error.PngReadHeaderFailed;
    }
    defer c.png_image_free(&image);

    image.format = c.PNG_FORMAT_RGBA;
    const width: u32 = image.width;
    const height: u32 = image.height;
    const byte_len: usize = @as(usize, width) * @as(usize, height) * 4;
    const pixels = try allocator.alloc(u8, byte_len);
    errdefer allocator.free(pixels);

    if (c.png_image_finish_read(&image, null, pixels.ptr, 0, null) == 0) {
        return error.PngDecodeFailed;
    }

    return .{
        .width = width,
        .height = height,
        .pixels = pixels,
    };
}

/// Write top-down RGBA8 buffer to a lossless PNG file (atomic .tmp + rename).
pub fn savePng(
    allocator: std.mem.Allocator,
    path: []const u8,
    width: u32,
    height: u32,
    rgba: []const u8,
    flip_y: bool,
) !void {
    const row_bytes: usize = @as(usize, width) * 4;
    if (rgba.len < row_bytes * @as(usize, height)) return error.BufferTooSmall;

    const tmp_path = try std.fmt.allocPrintZ(allocator, "{s}.tmp", .{path});
    defer allocator.free(tmp_path);

    var write_buf: []const u8 = rgba;
    var flipped: ?[]u8 = null;
    defer if (flipped) |f| allocator.free(f);

    if (flip_y) {
        const buf = try allocator.alloc(u8, row_bytes * @as(usize, height));
        flipped = buf;
        for (0..height) |y| {
            const src_row = rgba[(height - 1 - y) * row_bytes ..][0..row_bytes];
            const dst_row = buf[y * row_bytes ..][0..row_bytes];
            @memcpy(dst_row, src_row);
        }
        write_buf = buf;
    }

    var image: c.png_image = std.mem.zeroes(c.png_image);
    image.version = c.PNG_IMAGE_VERSION;
    image.width = width;
    image.height = height;
    image.format = c.PNG_FORMAT_RGBA;

    if (c.png_image_write_to_file(&image, tmp_path.ptr, 0, write_buf.ptr, 0, null) == 0) {
        return error.PngWriteFailed;
    }

    try std.fs.cwd().rename(tmp_path[0..tmp_path.len], path);
}
