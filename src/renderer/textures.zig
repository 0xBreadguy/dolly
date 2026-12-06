const std = @import("std");
const gl_mod = @import("gl.zig");
const gl = gl_mod.c;
const png_io = @import("png_io.zig");

/// Lossless uncompressed UI texture with CPU linear-light mipmap pyramid.
/// Strictly avoids lossy block compression (ETC2/BCn) so 1px text & cursors never ring.
pub const UiTexture = struct {
    id: gl.GLuint,
    width: u32,
    height: u32,

    pub fn uploadFromPng(allocator: std.mem.Allocator, path: []const u8, caps: gl_mod.GlCaps) !UiTexture {
        var img = try png_io.loadPng(allocator, path);
        defer img.deinit(allocator);
        return uploadRgbaLinearMips(allocator, img.width, img.height, img.pixels, caps);
    }

    pub fn uploadRgbaLinearMips(
        allocator: std.mem.Allocator,
        width: u32,
        height: u32,
        rgba_top_down: []const u8,
        caps: gl_mod.GlCaps,
    ) !UiTexture {
        if (width == 0 or height == 0) return error.InvalidTextureDimensions;
        const w_i32 = std.math.cast(i32, width) orelse return error.TextureExceedsGpuLimit;
        const h_i32 = std.math.cast(i32, height) orelse return error.TextureExceedsGpuLimit;
        if (w_i32 > caps.max_texture_size or h_i32 > caps.max_texture_size) {
            return error.TextureExceedsGpuLimit;
        }
        const pixel_count = std.math.mul(usize, @as(usize, width), @as(usize, height)) catch return error.TextureExceedsGpuLimit;
        const expected = std.math.mul(usize, pixel_count, 4) catch return error.TextureExceedsGpuLimit;
        if (rgba_top_down.len < expected) return error.InvalidTextureBuffer;

        // Precompute sRGB [0..255] -> linear f32 LUT for fast linear-light mip downsampling
        var srgb_to_lin: [256]f32 = undefined;
        for (0..256) |i| {
            const s: f32 = @as(f32, @floatFromInt(i)) / 255.0;
            srgb_to_lin[i] = if (s <= 0.04045) s / 12.92 else std.math.pow(f32, (s + 0.055) / 1.055, 2.4);
        }

        const levels = mipLevelCount(width, height);
        var tex: gl.GLuint = 0;
        gl.glGenTextures(1, &tex);
        gl.glBindTexture(gl.GL_TEXTURE_2D, tex);
        gl.glPixelStorei(gl.GL_UNPACK_ALIGNMENT, 4);

        // Uncompressed SRGB8_ALPHA8 storage (zero ETC2/BCn ringing + hardware linear
        // filtering across bilinear, trilinear, and 16x anisotropic taps).
        // Immutable glTexStorage2D on GLES 3.x; mutable glTexImage2D per mip on macOS GL 4.1 Core.
        if (comptime gl_mod.has_tex_storage) {
            gl.glTexStorage2D(gl.GL_TEXTURE_2D, @intCast(levels), @intCast(gl_mod.GL_SRGB8_ALPHA8), @intCast(width), @intCast(height));
            // Level 0 upload (top-down: v=0 is top of UI window)
            gl.glTexSubImage2D(
                gl.GL_TEXTURE_2D,
                0,
                0,
                0,
                @intCast(width),
                @intCast(height),
                gl.GL_RGBA,
                gl.GL_UNSIGNED_BYTE,
                rgba_top_down.ptr,
            );
        } else {
            gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_BASE_LEVEL, 0);
            gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MAX_LEVEL, @intCast(levels - 1));
            gl.glTexImage2D(
                gl.GL_TEXTURE_2D,
                0,
                gl_mod.GL_SRGB8_ALPHA8,
                @intCast(width),
                @intCast(height),
                0,
                gl.GL_RGBA,
                gl.GL_UNSIGNED_BYTE,
                rgba_top_down.ptr,
            );
        }

        // Build linear-light mip pyramid so thin white/colored text strokes don't darken on pullback
        if (levels > 1) {
            var curr_w: u32 = width;
            var curr_h: u32 = height;
            var curr_lin = try allocator.alloc(f32, @as(usize, width) * @as(usize, height) * 4);
            defer allocator.free(curr_lin);

            for (0..@as(usize, width) * @as(usize, height)) |p| {
                const idx = p * 4;
                curr_lin[idx + 0] = srgb_to_lin[rgba_top_down[idx + 0]];
                curr_lin[idx + 1] = srgb_to_lin[rgba_top_down[idx + 1]];
                curr_lin[idx + 2] = srgb_to_lin[rgba_top_down[idx + 2]];
                curr_lin[idx + 3] = @as(f32, @floatFromInt(rgba_top_down[idx + 3])) / 255.0;
            }

            var next_lin = try allocator.alloc(f32, (@as(usize, @max(1, width / 2)) * @as(usize, @max(1, height / 2))) * 4);
            defer allocator.free(next_lin);
            var level_u8 = try allocator.alloc(u8, (@as(usize, @max(1, width / 2)) * @as(usize, @max(1, height / 2))) * 4);
            defer allocator.free(level_u8);

            var lvl: u32 = 1;
            while (lvl < levels) : (lvl += 1) {
                const nw = @max(@as(u32, 1), curr_w / 2);
                const nh = @max(@as(u32, 1), curr_h / 2);

                for (0..nh) |y| {
                    const y0 = @min(y * 2, curr_h - 1);
                    const y1 = @min(y0 + 1, curr_h - 1);
                    for (0..nw) |x| {
                        const x0 = @min(x * 2, curr_w - 1);
                        const x1 = @min(x0 + 1, curr_w - 1);

                        const idx00 = (y0 * curr_w + x0) * 4;
                        const idx10 = (y0 * curr_w + x1) * 4;
                        const idx01 = (y1 * curr_w + x0) * 4;
                        const idx11 = (y1 * curr_w + x1) * 4;

                        const dst = (y * nw + x) * 4;
                        const r = 0.25 * (curr_lin[idx00 + 0] + curr_lin[idx10 + 0] + curr_lin[idx01 + 0] + curr_lin[idx11 + 0]);
                        const g = 0.25 * (curr_lin[idx00 + 1] + curr_lin[idx10 + 1] + curr_lin[idx01 + 1] + curr_lin[idx11 + 1]);
                        const b = 0.25 * (curr_lin[idx00 + 2] + curr_lin[idx10 + 2] + curr_lin[idx01 + 2] + curr_lin[idx11 + 2]);
                        const a = 0.25 * (curr_lin[idx00 + 3] + curr_lin[idx10 + 3] + curr_lin[idx01 + 3] + curr_lin[idx11 + 3]);

                        next_lin[dst + 0] = r;
                        next_lin[dst + 1] = g;
                        next_lin[dst + 2] = b;
                        next_lin[dst + 3] = a;

                        level_u8[dst + 0] = linearToSrgbU8(r);
                        level_u8[dst + 1] = linearToSrgbU8(g);
                        level_u8[dst + 2] = linearToSrgbU8(b);
                        level_u8[dst + 3] = @intFromFloat(std.math.clamp(a * 255.0 + 0.5, 0.0, 255.0));
                    }
                }

                if (comptime gl_mod.has_tex_storage) {
                    gl.glTexSubImage2D(
                        gl.GL_TEXTURE_2D,
                        @intCast(lvl),
                        0,
                        0,
                        @intCast(nw),
                        @intCast(nh),
                        gl.GL_RGBA,
                        gl.GL_UNSIGNED_BYTE,
                        level_u8.ptr,
                    );
                } else {
                    gl.glTexImage2D(
                        gl.GL_TEXTURE_2D,
                        @intCast(lvl),
                        gl_mod.GL_SRGB8_ALPHA8,
                        @intCast(nw),
                        @intCast(nh),
                        0,
                        gl.GL_RGBA,
                        gl.GL_UNSIGNED_BYTE,
                        level_u8.ptr,
                    );
                }

                // Copy next_lin into curr_lin for next mip step
                const count = @as(usize, nw) * @as(usize, nh) * 4;
                @memcpy(curr_lin[0..count], next_lin[0..count]);
                curr_w = nw;
                curr_h = nh;
            }
        }

        gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MIN_FILTER, gl.GL_LINEAR_MIPMAP_LINEAR);
        gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MAG_FILTER, gl.GL_LINEAR);
        gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_WRAP_S, gl.GL_CLAMP_TO_EDGE);
        gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_WRAP_T, gl.GL_CLAMP_TO_EDGE);
        if (caps.has_anisotropy and caps.max_anisotropy > 1.0) {
            gl.glTexParameterf(gl.GL_TEXTURE_2D, gl_mod.GL_TEXTURE_MAX_ANISOTROPY_EXT, caps.max_anisotropy);
        }

        return .{
            .id = tex,
            .width = width,
            .height = height,
        };
    }

    /// Allocates uncompressed `GL_SRGB8_ALPHA8` texture storage + mip chain without initial pixel upload
    /// (used for animated video UI states updated in-place via `updateRgba`).
    pub fn initStorage(width: u32, height: u32, caps: gl_mod.GlCaps) !UiTexture {
        if (width == 0 or height == 0) return error.InvalidTextureDimensions;
        if (@as(i32, @intCast(width)) > caps.max_texture_size or @as(i32, @intCast(height)) > caps.max_texture_size) {
            return error.TextureExceedsGpuLimit;
        }

        const levels = mipLevelCount(width, height);
        var tex: gl.GLuint = 0;
        gl.glGenTextures(1, &tex);
        gl.glBindTexture(gl.GL_TEXTURE_2D, tex);
        if (comptime gl_mod.has_tex_storage) {
            gl.glTexStorage2D(gl.GL_TEXTURE_2D, @intCast(levels), @intCast(gl_mod.GL_SRGB8_ALPHA8), @intCast(width), @intCast(height));
        } else {
            gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_BASE_LEVEL, 0);
            gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MAX_LEVEL, @intCast(levels - 1));
            var mw: u32 = width;
            var mh: u32 = height;
            var lvl: u32 = 0;
            while (lvl < levels) : (lvl += 1) {
                gl.glTexImage2D(
                    gl.GL_TEXTURE_2D,
                    @intCast(lvl),
                    gl_mod.GL_SRGB8_ALPHA8,
                    @intCast(mw),
                    @intCast(mh),
                    0,
                    gl.GL_RGBA,
                    gl.GL_UNSIGNED_BYTE,
                    null,
                );
                mw = @max(@as(u32, 1), mw / 2);
                mh = @max(@as(u32, 1), mh / 2);
            }
        }
        gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MIN_FILTER, gl.GL_LINEAR_MIPMAP_LINEAR);
        gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MAG_FILTER, gl.GL_LINEAR);
        gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_WRAP_S, gl.GL_CLAMP_TO_EDGE);
        gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_WRAP_T, gl.GL_CLAMP_TO_EDGE);
        if (caps.has_anisotropy and caps.max_anisotropy > 1.0) {
            gl.glTexParameterf(gl.GL_TEXTURE_2D, gl_mod.GL_TEXTURE_MAX_ANISOTROPY_EXT, caps.max_anisotropy);
        }

        return .{
            .id = tex,
            .width = width,
            .height = height,
        };
    }

    /// Updates an existing `UiTexture` in-place with top-down RGBA8 pixels and regenerates its mip chain on GPU.
    pub fn updateRgba(self: *UiTexture, rgba_top_down: []const u8) !void {
        const expected = @as(usize, self.width) * @as(usize, self.height) * 4;
        if (rgba_top_down.len < expected) return error.InvalidTextureBuffer;
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.id);
        gl.glPixelStorei(gl.GL_UNPACK_ALIGNMENT, 4);
        gl.glTexSubImage2D(
            gl.GL_TEXTURE_2D,
            0,
            0,
            0,
            @intCast(self.width),
            @intCast(self.height),
            gl.GL_RGBA,
            gl.GL_UNSIGNED_BYTE,
            rgba_top_down.ptr,
        );
        gl.glGenerateMipmap(gl.GL_TEXTURE_2D);
    }

    pub fn deinit(self: *UiTexture) void {
        if (self.id != 0) {
            gl.glDeleteTextures(1, &self.id);
            self.id = 0;
        }
    }
};

fn mipLevelCount(w: u32, h: u32) u32 {
    var m = @max(w, h);
    var levels: u32 = 1;
    while (m > 1) : (m >>= 1) {
        levels += 1;
    }
    return levels;
}

fn linearToSrgbU8(lin: f32) u8 {
    const c = std.math.clamp(lin, 0.0, 1.0);
    const s = if (c <= 0.0031308) c * 12.92 else 1.055 * std.math.pow(f32, c, 1.0 / 2.4) - 0.055;
    return @intFromFloat(std.math.clamp(s * 255.0 + 0.5, 0.0, 255.0));
}
