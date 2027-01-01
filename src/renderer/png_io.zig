const std = @import("std");
const kiln = @import("kiln");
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
extern "c" fn png_image_begin_read_from_memory(image: *png_image, memory: *const anyopaque, size: usize) c_int;
extern "c" fn png_image_finish_read(image: *png_image, background: ?*const anyopaque, buffer: [*]u8, row_stride: i32, colormap: ?*anyopaque) c_int;
extern "c" fn png_image_free(image: *png_image) void;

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

/// Decodes an in-memory PNG payload directly into a pre-allocated RGBA8 buffer of exact dimensions
/// `expected_w x expected_h`. Used by indexed PNG-in-MOV video playback for zero-spawn O(1) frame decode.
pub fn loadPngFromMemoryInto(
    png_bytes: []const u8,
    expected_w: u32,
    expected_h: u32,
    dst_rgba: []u8,
) !void {
    if (png_bytes.len == 0) return error.PngReadHeaderFailed;
    const expected_bytes = std.math.mul(usize, std.math.mul(usize, @as(usize, expected_w), @as(usize, expected_h)) catch return error.PngDimensionsTooLarge, 4) catch return error.PngDimensionsTooLarge;
    if (dst_rgba.len < expected_bytes) return error.BufferTooSmall;

    var image: png_image = .{ .version = PNG_IMAGE_VERSION };
    if (png_image_begin_read_from_memory(&image, png_bytes.ptr, png_bytes.len) == 0) {
        return error.PngReadHeaderFailed;
    }
    defer png_image_free(&image);

    if (image.width != expected_w or image.height != expected_h) {
        return error.PngDimensionsMismatch;
    }
    image.format = PNG_FORMAT_RGBA;
    if (png_image_finish_read(&image, null, dst_rgba.ptr, 0, null) == 0) {
        return error.PngDecodeFailed;
    }
}

/// Write RGBA8 buffer to a lossless PNG file using Kiln's pure-Zig parallel SIMD encoder
/// (`kiln.headless.png`) via an exclusively created temp file (`O_EXCL | O_NOFOLLOW`) and
/// atomic rename, rejecting symlink targets. When `flip_y` is true, encodes bottom-up
/// OpenGL pixels directly via `encodePngBottomUp` with zero flip-buffer copy.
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

    // Fail fast on symlink or directory targets before spending CPU encoding a 4K PNG.
    try safe_fs.rejectSymlinkPath(path);
    if (std.Io.Dir.cwd().statFile(safe_fs.defaultIo(), path, .{ .follow_symlinks = false })) |st| {
        if (st.kind == .directory) return error.IsDir;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    const png_bytes = if (flip_y)
        try kiln.headless.png.encodePngBottomUp(allocator, @intCast(width), @intCast(height), rgba[0..total_bytes])
    else
        try kiln.headless.png.encodePng(allocator, @intCast(width), @intCast(height), rgba[0..total_bytes]);
    defer allocator.free(png_bytes);

    try safe_fs.writeFileAtomicNoSymlink(path, png_bytes);
}
