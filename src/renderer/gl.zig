const std = @import("std");

pub const c = @cImport({
    @cInclude("GLES3/gl31.h");
    @cInclude("GLES3/gl3ext.h");
});

pub const egl = @cImport({
    @cInclude("EGL/egl.h");
    @cInclude("EGL/eglext.h");
});

// Extension & format constants not always exposed in base gl31.h
pub const GL_TEXTURE_MAX_ANISOTROPY_EXT: c.GLenum = 0x84FE;
pub const GL_MAX_TEXTURE_MAX_ANISOTROPY_EXT: c.GLenum = 0x84FF;
pub const GL_RGBA16F: c.GLint = 0x881A;
pub const GL_R8: c.GLint = 0x8229;
pub const GL_SRGB8_ALPHA8: c.GLint = 0x8C43;

pub const GlCaps = struct {
    vendor: []const u8,
    renderer: []const u8,
    version: []const u8,
    gl_major: i32,
    gl_minor: i32,
    has_color_buffer_float: bool,
    has_anisotropy: bool,
    max_anisotropy: f32,
    max_texture_size: i32,

    pub fn query() GlCaps {
        const vendor_ptr = c.glGetString(c.GL_VENDOR);
        const renderer_ptr = c.glGetString(c.GL_RENDERER);
        const version_ptr = c.glGetString(c.GL_VERSION);

        const vendor = if (vendor_ptr != null) std.mem.span(@as([*:0]const u8, @ptrCast(vendor_ptr))) else "unknown";
        const renderer = if (renderer_ptr != null) std.mem.span(@as([*:0]const u8, @ptrCast(renderer_ptr))) else "unknown";
        const version = if (version_ptr != null) std.mem.span(@as([*:0]const u8, @ptrCast(version_ptr))) else "unknown";

        var major: c.GLint = 3;
        var minor: c.GLint = 0;
        c.glGetIntegerv(c.GL_MAJOR_VERSION, &major);
        c.glGetIntegerv(c.GL_MINOR_VERSION, &minor);

        var num_exts: c.GLint = 0;
        c.glGetIntegerv(c.GL_NUM_EXTENSIONS, &num_exts);

        var has_cbf = false;
        var has_aniso = false;
        var i: c.GLint = 0;
        while (i < num_exts) : (i += 1) {
            const ext_ptr = c.glGetStringi(c.GL_EXTENSIONS, @intCast(i));
            if (ext_ptr == null) continue;
            const ext = std.mem.span(@as([*:0]const u8, @ptrCast(ext_ptr)));
            if (std.mem.eql(u8, ext, "GL_EXT_color_buffer_float") or
                std.mem.eql(u8, ext, "GL_EXT_color_buffer_half_float"))
            {
                has_cbf = true;
            } else if (std.mem.eql(u8, ext, "GL_EXT_texture_filter_anisotropic")) {
                has_aniso = true;
            }
        }

        // GLES 3.2 guarantees RGBA16F color-renderability cleanly via major/minor integers
        if (!has_cbf and (major > 3 or (major == 3 and minor >= 2))) {
            has_cbf = true;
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
