const std = @import("std");
const safe_fs = @import("../project/safe_fs.zig");

const PNG_IMAGE_VERSION: u32 = 1;
const PNG_FORMAT_RGBA: u32 = 0x03;

const png_image = extern struct {
    opaque_ptr: ?*anyopaque = null,
    version: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    format: u32 = 0,
    flags: u32 = 0,
    colormap_entries: u32 = 0,
    warning_or_error: u32 = 0,
    message: [64]u8 = @splat(0),
};
comptime {
    std.debug.assert(@sizeOf(png_image) == std.mem.alignForward(usize, @sizeOf(?*anyopaque) + 28 + 64, @alignOf(?*anyopaque)));
    std.debug.assert(@offsetOf(png_image, "version") == @sizeOf(?*anyopaque));
    std.debug.assert(@offsetOf(png_image, "message") == @sizeOf(?*anyopaque) + 28);
}

extern "c" fn png_image_begin_read_from_file(image: *png_image, file_name: [*:0]const u8) c_int;
extern "c" fn png_image_finish_read(image: *png_image, background: ?*const anyopaque, buffer: [*]u8, row_stride: i32, colormap: ?*anyopaque) c_int;
extern "c" fn png_image_write_to_stdio(image: *png_image, file: *std.c.FILE, convert_to_8bit: c_int, buffer: [*]const u8, row_stride: i32, colormap: ?*const anyopaque) c_int;
extern "c" fn png_image_free(image: *png_image) void;
extern "c" fn fdopen(fd: c_int, mode: [*:0]const u8) ?*std.c.FILE;

pub const MAX_PNG_DIM: u32 = 16384;
/// Maximum decoded pixel count (64M pixels = 256 MiB RGBA8) to block allocation bombs.
pub const MAX_PNG_PIXELS: usize = 64 * 1024 * 1024;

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
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);

    var image: png_image = .{ .version = PNG_IMAGE_VERSION };

    if (png_image_begin_read_from_file(&image, path_z.ptr) == 0) {
        return error.PngReadHeaderFailed;
    }
    defer png_image_free(&image);

    image.format = PNG_FORMAT_RGBA;
    const width: u32 = image.width;
    const height: u32 = image.height;
    if (width == 0 or height == 0 or width > MAX_PNG_DIM or height > MAX_PNG_DIM) {
        return error.PngDimensionsTooLarge;
    }
    const pixel_count = std.math.mul(usize, @as(usize, width), @as(usize, height)) catch return error.PngDimensionsTooLarge;
    if (pixel_count > MAX_PNG_PIXELS) return error.PngDimensionsTooLarge;
    const byte_len = std.math.mul(usize, pixel_count, 4) catch return error.PngDimensionsTooLarge;
    const pixels = try allocator.alloc(u8, byte_len);
    errdefer allocator.free(pixels);

    if (png_image_finish_read(&image, null, pixels.ptr, 0, null) == 0) {
        return error.PngDecodeFailed;
    }

    return .{
        .width = width,
        .height = height,
        .pixels = pixels,
    };
}

/// Write top-down RGBA8 buffer to a lossless PNG file via an exclusively created
/// temp file (`O_EXCL | O_NOFOLLOW`) and atomic rename, rejecting symlink targets.
pub fn savePng(
    allocator: std.mem.Allocator,
    path: []const u8,
    width: u32,
    height: u32,
    rgba: []const u8,
    flip_y: bool,
) !void {
    if (width == 0 or height == 0 or width > MAX_PNG_DIM or height > MAX_PNG_DIM) {
        return error.PngDimensionsTooLarge;
    }
    const row_bytes = std.math.mul(usize, @as(usize, width), 4) catch return error.PngDimensionsTooLarge;
    const total_bytes = std.math.mul(usize, row_bytes, @as(usize, height)) catch return error.PngDimensionsTooLarge;
    if (rgba.len < total_bytes) return error.BufferTooSmall;

    var write_buf: []const u8 = rgba;
    var flipped: ?[]u8 = null;
    defer if (flipped) |f| allocator.free(f);

    if (flip_y) {
        const buf = try allocator.alloc(u8, total_bytes);
        flipped = buf;
        for (0..height) |y| {
            const src_row = rgba[(height - 1 - y) * row_bytes ..][0..row_bytes];
            const dst_row = buf[y * row_bytes ..][0..row_bytes];
            @memcpy(dst_row, src_row);
        }
        write_buf = buf;
    }

    var image: png_image = .{
        .version = PNG_IMAGE_VERSION,
        .width = width,
        .height = height,
        .format = PNG_FORMAT_RGBA,
    };

    const io = safe_fs.defaultIo();
    const base_name = std.Io.Dir.path.basename(path);
    var tmp = try safe_fs.openExclusiveTempForPath(path);
    var fd_owned_by_fp = false;
    var committed = false;
    errdefer {
        if (!committed) {
            if (!fd_owned_by_fp) {
                tmp.cleanupUnfinished();
            } else {
                tmp.dir.deleteFile(io, tmp.tmpName()) catch {};
                tmp.dir.close(io);
            }
        }
    }

    const fp = fdopen(tmp.file.handle, "wb") orelse return error.PngWriteFailed;
    fd_owned_by_fp = true;

    const ok = png_image_write_to_stdio(&image, fp, 0, write_buf.ptr, 0, null);
    const close_rc = std.c.fclose(fp);
    if (ok == 0 or close_rc != 0) return error.PngWriteFailed;

    try tmp.dir.rename(tmp.tmpName(), tmp.dir, base_name, io);
    tmp.dir.close(io);
    committed = true;
}
