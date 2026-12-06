const std = @import("std");
const kiln = @import("kiln");

pub const c = kiln.gfx.gl.c;
pub const GL_TEXTURE_MAX_ANISOTROPY_EXT = kiln.gfx.gl.GL_TEXTURE_MAX_ANISOTROPY_EXT;
pub const GL_MAX_TEXTURE_MAX_ANISOTROPY_EXT = kiln.gfx.gl.GL_MAX_TEXTURE_MAX_ANISOTROPY_EXT;
pub const GL_RGBA16F: c.GLint = @intCast(kiln.gfx.gl.GL_RGBA16F);
pub const GL_HALF_FLOAT: c.GLenum = kiln.gfx.gl.GL_HALF_FLOAT;
pub const GL_R8: c.GLint = 0x8229;
pub const GL_SRGB8_ALPHA8: c.GLint = 0x8C43;

pub const GlCaps = struct {
    vendor: []const u8 = "unknown",
    renderer: []const u8 = "unknown",
    version: []const u8 = "unknown",
    gl_major: i32 = 3,
    gl_minor: i32 = 0,
    has_color_buffer_float: bool = true,
    has_anisotropy: bool = false,
    max_anisotropy: f32 = 1.0,
    max_texture_size: i32 = 4096,

    pub fn fromKiln(k: kiln.gfx.gl.GlCaps) GlCaps {
        // Inside `zig test`, Kiln's `GlCaps.probe()` returns a stub; query the live EGL context instead.
        if (@import("builtin").is_test) return queryLive();
        const vendor = kiln.gfx.gl.getString(c.GL_VENDOR);
        const renderer = kiln.gfx.gl.getString(c.GL_RENDERER);
        const version = kiln.gfx.gl.getString(c.GL_VERSION);
        const cbf = k.ext_color_buffer_float or (k.gl_major > 3) or (k.gl_major == 3 and k.gl_minor >= 2);
        return .{
            .vendor = vendor,
            .renderer = renderer,
            .version = version,
            .gl_major = k.gl_major,
            .gl_minor = k.gl_minor,
            .has_color_buffer_float = cbf,
            .has_anisotropy = k.ext_texture_filter_anisotropic,
            .max_anisotropy = @min(k.max_anisotropy, 16.0),
            .max_texture_size = k.max_texture_size,
        };
    }

    /// Direct live GL query (works even inside `zig test` where Kiln's probe short-circuits).
    pub fn queryLive() GlCaps {
        const vendor = kiln.gfx.gl.getString(c.GL_VENDOR);
        const renderer = kiln.gfx.gl.getString(c.GL_RENDERER);
        const version = kiln.gfx.gl.getString(c.GL_VERSION);

        var major: c.GLint = 3;
        var minor: c.GLint = 0;
        c.glGetIntegerv(c.GL_MAJOR_VERSION, &major);
        c.glGetIntegerv(c.GL_MINOR_VERSION, &minor);

        var num_exts: c.GLint = 0;
        c.glGetIntegerv(c.GL_NUM_EXTENSIONS, &num_exts);

        var has_cbf = (major > 3) or (major == 3 and minor >= 2);
        var has_aniso = false;
        var i: c.GLint = 0;
        while (i < num_exts) : (i += 1) {
            const ext_ptr = c.glGetStringi(c.GL_EXTENSIONS, @intCast(i));
            if (ext_ptr == null) continue;
            const ext = std.mem.span(@as([*:0]const u8, @ptrCast(ext_ptr)));
            if (std.mem.eql(u8, ext, "GL_EXT_color_buffer_float") or
                std.mem.eql(u8, ext, "GL_EXT_color_buffer_half_float") or
                std.mem.eql(u8, ext, "GL_ARB_color_buffer_float"))
            {
                has_cbf = true;
            } else if (std.mem.eql(u8, ext, "GL_EXT_texture_filter_anisotropic") or
                std.mem.eql(u8, ext, "GL_ARB_texture_filter_anisotropic"))
            {
                has_aniso = true;
            }
        }

        var max_aniso: f32 = 1.0;
        if (has_aniso) {
            c.glGetFloatv(GL_MAX_TEXTURE_MAX_ANISOTROPY_EXT, &max_aniso);
        }

        var max_tex: c.GLint = 4096;
        c.glGetIntegerv(c.GL_MAX_TEXTURE_SIZE, &max_tex);

        return .{
            .vendor = vendor,
            .renderer = renderer,
            .version = version,
            .gl_major = major,
            .gl_minor = minor,
            .has_color_buffer_float = has_cbf,
            .has_anisotropy = has_aniso,
            .max_anisotropy = @min(max_aniso, 16.0),
            .max_texture_size = max_tex,
        };
    }
};
