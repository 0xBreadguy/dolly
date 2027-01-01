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
        return uploadFromPngWithOptions(allocator, path, caps, false);
    }

    /// Loads an uncompressed lossless PNG texture. When `dilate_transparent_rgb` is true
    /// (`alpha_mode == "texture_alpha"`), bleeds adjacent visible RGB into fully transparent
    /// (`a == 0`) texels before upload so hardware bilinear filtering across curved cutout edges
    /// never pulls hidden black/white RGB fringes; every visible texel (`a > 0`) stays untouched.
    pub fn uploadFromPngWithOptions(
        allocator: std.mem.Allocator,
        path: []const u8,
        caps: gl_mod.GlCaps,
        dilate_transparent_rgb: bool,
    ) !UiTexture {
        var img = try png_io.loadPng(allocator, path);
        defer img.deinit(allocator);
        if (dilate_transparent_rgb) {
            try dilateTransparentRgba(allocator, img.width, img.height, img.pixels);
        }
        return uploadRgbaLinearMipsWithOptions(allocator, img.width, img.height, img.pixels, caps, dilate_transparent_rgb);
    }

    /// Loads a static PNG mask into an uncompressed linear `GL_R8` texture with linear mipmaps.
    /// Converts RGB luminance (in linear light) multiplied by PNG alpha into `[0..255]` coverage,
    /// so both white-on-black grayscale masks and alpha-channel masks work seamlessly.
    pub fn uploadMaskFromPng(allocator: std.mem.Allocator, path: []const u8, caps: gl_mod.GlCaps) !UiTexture {
        var img = try png_io.loadPng(allocator, path);
        defer img.deinit(allocator);
        return uploadMaskRgbaLinearMips(allocator, img.width, img.height, img.pixels, caps);
    }

    pub fn uploadRgbaLinearMips(
        allocator: std.mem.Allocator,
        width: u32,
        height: u32,
        rgba_top_down: []const u8,
        caps: gl_mod.GlCaps,
    ) !UiTexture {
        return uploadRgbaLinearMipsWithOptions(allocator, width, height, rgba_top_down, caps, false);
    }

    pub fn uploadRgbaLinearMipsWithOptions(
        allocator: std.mem.Allocator,
        width: u32,
        height: u32,
        rgba_top_down: []const u8,
        caps: gl_mod.GlCaps,
        alpha_weighted_mips: bool,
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

                if (alpha_weighted_mips) {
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
                            const a00 = curr_lin[idx00 + 3];
                            const a10 = curr_lin[idx10 + 3];
                            const a01 = curr_lin[idx01 + 3];
                            const a11 = curr_lin[idx11 + 3];
                            const a_sum = a00 + a10 + a01 + a11;
                            const a = 0.25 * a_sum;
                            var r: f32 = undefined;
                            var g: f32 = undefined;
                            var b: f32 = undefined;
                            if (a_sum > 1e-5 and a_sum < 3.9999) {
                                const inv_a = 1.0 / a_sum;
                                r = (curr_lin[idx00 + 0] * a00 + curr_lin[idx10 + 0] * a10 + curr_lin[idx01 + 0] * a01 + curr_lin[idx11 + 0] * a11) * inv_a;
                                g = (curr_lin[idx00 + 1] * a00 + curr_lin[idx10 + 1] * a10 + curr_lin[idx01 + 1] * a01 + curr_lin[idx11 + 1] * a11) * inv_a;
                                b = (curr_lin[idx00 + 2] * a00 + curr_lin[idx10 + 2] * a10 + curr_lin[idx01 + 2] * a01 + curr_lin[idx11 + 2] * a11) * inv_a;
                            } else {
                                r = 0.25 * (curr_lin[idx00 + 0] + curr_lin[idx10 + 0] + curr_lin[idx01 + 0] + curr_lin[idx11 + 0]);
                                g = 0.25 * (curr_lin[idx00 + 1] + curr_lin[idx10 + 1] + curr_lin[idx01 + 1] + curr_lin[idx11 + 1]);
                                b = 0.25 * (curr_lin[idx00 + 2] + curr_lin[idx10 + 2] + curr_lin[idx01 + 2] + curr_lin[idx11 + 2]);
                            }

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
                } else {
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

    pub fn uploadMaskRgbaLinearMips(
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

        var curr_cov = try allocator.alloc(f32, pixel_count);
        defer allocator.free(curr_cov);
        var level_u8 = try allocator.alloc(u8, pixel_count);
        defer allocator.free(level_u8);

        for (0..pixel_count) |p| {
            const idx = p * 4;
            const r: f32 = @as(f32, @floatFromInt(rgba_top_down[idx + 0])) / 255.0;
            const g: f32 = @as(f32, @floatFromInt(rgba_top_down[idx + 1])) / 255.0;
            const b: f32 = @as(f32, @floatFromInt(rgba_top_down[idx + 2])) / 255.0;
            const a: f32 = @as(f32, @floatFromInt(rgba_top_down[idx + 3])) / 255.0;
            const luma = std.math.clamp((0.2126 * r + 0.7152 * g + 0.0722 * b) * a, 0.0, 1.0);
            curr_cov[p] = luma;
            level_u8[p] = @intFromFloat(std.math.clamp(luma * 255.0 + 0.5, 0.0, 255.0));
        }

        const levels = mipLevelCount(width, height);
        var tex: gl.GLuint = 0;
        gl.glGenTextures(1, &tex);
        gl.glBindTexture(gl.GL_TEXTURE_2D, tex);
        gl.glPixelStorei(gl.GL_UNPACK_ALIGNMENT, 1);

        if (comptime gl_mod.has_tex_storage) {
            gl.glTexStorage2D(gl.GL_TEXTURE_2D, @intCast(levels), @intCast(gl_mod.GL_R8), @intCast(width), @intCast(height));
            gl.glTexSubImage2D(gl.GL_TEXTURE_2D, 0, 0, 0, @intCast(width), @intCast(height), gl.GL_RED, gl.GL_UNSIGNED_BYTE, level_u8.ptr);
        } else {
            gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_BASE_LEVEL, 0);
            gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MAX_LEVEL, @intCast(levels - 1));
            gl.glTexImage2D(gl.GL_TEXTURE_2D, 0, gl_mod.GL_R8, @intCast(width), @intCast(height), 0, gl.GL_RED, gl.GL_UNSIGNED_BYTE, level_u8.ptr);
        }

        if (levels > 1) {
            var curr_w: u32 = width;
            var curr_h: u32 = height;
            var next_cov = try allocator.alloc(f32, @as(usize, @max(1, width / 2)) * @as(usize, @max(1, height / 2)));
            defer allocator.free(next_cov);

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
                        const c = 0.25 * (curr_cov[y0 * curr_w + x0] + curr_cov[y0 * curr_w + x1] +
                            curr_cov[y1 * curr_w + x0] + curr_cov[y1 * curr_w + x1]);
                        next_cov[y * nw + x] = c;
                        level_u8[y * nw + x] = @intFromFloat(std.math.clamp(c * 255.0 + 0.5, 0.0, 255.0));
                    }
                }
                if (comptime gl_mod.has_tex_storage) {
                    gl.glTexSubImage2D(gl.GL_TEXTURE_2D, @intCast(lvl), 0, 0, @intCast(nw), @intCast(nh), gl.GL_RED, gl.GL_UNSIGNED_BYTE, level_u8.ptr);
                } else {
                    gl.glTexImage2D(gl.GL_TEXTURE_2D, @intCast(lvl), gl_mod.GL_R8, @intCast(nw), @intCast(nh), 0, gl.GL_RED, gl.GL_UNSIGNED_BYTE, level_u8.ptr);
                }
                @memcpy(curr_cov[0 .. @as(usize, nw) * @as(usize, nh)], next_cov[0 .. @as(usize, nw) * @as(usize, nh)]);
                curr_w = nw;
                curr_h = nh;
            }
        }

        gl.glPixelStorei(gl.GL_UNPACK_ALIGNMENT, 4);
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

    pub fn deinit(self: *UiTexture) void {
        if (self.id != 0) {
            gl.glDeleteTextures(1, &self.id);
            self.id = 0;
        }
    }
};

fn dilateTransparentRgba(allocator: std.mem.Allocator, width: u32, height: u32, rgba: []u8) !void {
    const w: usize = width;
    const h: usize = height;
    if (w == 0 or h == 0) return;
    const count = w * h;
    if (rgba.len < count * 4) return;

    var has_transparent = false;
    for (0..count) |p| {
        if (rgba[p * 4 + 3] == 0) {
            has_transparent = true;
            break;
        }
    }
    if (!has_transparent) return;

    // 2 passes of 8-neighbor RGB bleed into a==0 texels (leaving every a>0 texel bit-exact).
    var valid = try allocator.alloc(bool, count);
    defer allocator.free(valid);
    var next_valid = try allocator.alloc(bool, count);
    defer allocator.free(next_valid);
    var next_rgba = try allocator.alloc(u8, count * 4);
    defer allocator.free(next_rgba);

    for (0..count) |p| valid[p] = rgba[p * 4 + 3] > 0;

    for (0..2) |_| {
        @memcpy(next_rgba, rgba[0 .. count * 4]);
        @memcpy(next_valid, valid);
        var any_filled = false;
        for (0..h) |y| {
            for (0..w) |x| {
                const p = y * w + x;
                if (valid[p]) continue;
                var sr: u32 = 0;
                var sg: u32 = 0;
                var sb: u32 = 0;
                var n: u32 = 0;
                const y0 = if (y > 0) y - 1 else 0;
                const y1 = @min(h - 1, y + 1);
                const x0 = if (x > 0) x - 1 else 0;
                const x1 = @min(w - 1, x + 1);
                var ny = y0;
                while (ny <= y1) : (ny += 1) {
                    var nx = x0;
                    while (nx <= x1) : (nx += 1) {
                        const np = ny * w + nx;
                        if (valid[np]) {
                            sr += rgba[np * 4 + 0];
                            sg += rgba[np * 4 + 1];
                            sb += rgba[np * 4 + 2];
                            n += 1;
                        }
                    }
                }
                if (n > 0) {
                    next_rgba[p * 4 + 0] = @intCast((sr + n / 2) / n);
                    next_rgba[p * 4 + 1] = @intCast((sg + n / 2) / n);
                    next_rgba[p * 4 + 2] = @intCast((sb + n / 2) / n);
                    // Alpha stays 0! Only RGB is dilated to prevent dark bilinear fringes.
                    next_rgba[p * 4 + 3] = 0;
                    next_valid[p] = true;
                    any_filled = true;
                }
            }
        }
        @memcpy(rgba[0 .. count * 4], next_rgba);
        @memcpy(valid, next_valid);
        if (!any_filled) break;
    }
}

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
