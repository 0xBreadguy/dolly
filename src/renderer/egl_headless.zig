const std = @import("std");
const gl_mod = @import("gl.zig");
const egl = gl_mod.egl;

/// Surfaceless EGL GLES 3.1/3.2 context for headless 4K rendering.
/// Matches Kiln's `kiln.headless.EglHeadless` lifecycle so M2 swaps straight onto Kiln.
pub const EglHeadless = struct {
    display: egl.EGLDisplay,
    context: egl.EGLContext,
    surface: egl.EGLSurface,
    caps: gl_mod.GlCaps,

    pub fn init() !EglHeadless {
        var display = egl.eglGetPlatformDisplay(egl.EGL_PLATFORM_SURFACELESS_MESA, egl.EGL_DEFAULT_DISPLAY, null);
        if (display == egl.EGL_NO_DISPLAY) {
            display = egl.eglGetDisplay(egl.EGL_DEFAULT_DISPLAY);
        }
        if (display == egl.EGL_NO_DISPLAY) return error.EglNoDisplay;

        var major: egl.EGLint = 0;
        var minor: egl.EGLint = 0;
        if (egl.eglInitialize(display, &major, &minor) == egl.EGL_FALSE) return error.EglInitFailed;
        errdefer _ = egl.eglTerminate(display);

        if (egl.eglBindAPI(egl.EGL_OPENGL_ES_API) == egl.EGL_FALSE) return error.EglBindApiFailed;

        const cfg_attribs = [_]egl.EGLint{
            egl.EGL_SURFACE_TYPE,    egl.EGL_PBUFFER_BIT,
            egl.EGL_RENDERABLE_TYPE, egl.EGL_OPENGL_ES3_BIT,
            egl.EGL_RED_SIZE,        8,
            egl.EGL_GREEN_SIZE,      8,
            egl.EGL_BLUE_SIZE,       8,
            egl.EGL_ALPHA_SIZE,      8,
            egl.EGL_NONE,
        };
        var config: egl.EGLConfig = null;
        var num_cfg: egl.EGLint = 0;
        if (egl.eglChooseConfig(display, &cfg_attribs, &config, 1, &num_cfg) == egl.EGL_FALSE or num_cfg < 1) {
            const sl_attribs = [_]egl.EGLint{
                egl.EGL_RENDERABLE_TYPE, egl.EGL_OPENGL_ES3_BIT,
                egl.EGL_RED_SIZE,        8,
                egl.EGL_GREEN_SIZE,      8,
                egl.EGL_BLUE_SIZE,       8,
                egl.EGL_ALPHA_SIZE,      8,
                egl.EGL_NONE,
            };
            if (egl.eglChooseConfig(display, &sl_attribs, &config, 1, &num_cfg) == egl.EGL_FALSE or num_cfg < 1) {
                return error.EglChooseConfigFailed;
            }
        }

        // Tiny 16x16 dummy pbuffer (or EGL_NO_SURFACE); all actual rendering targets Dolly's FBOs.
        const pbuf_attribs = [_]egl.EGLint{
            egl.EGL_WIDTH,  16,
            egl.EGL_HEIGHT, 16,
            egl.EGL_NONE,
        };
        const surface = egl.eglCreatePbufferSurface(display, config, &pbuf_attribs);

        const ctx_attribs = [_]egl.EGLint{
            egl.EGL_CONTEXT_CLIENT_VERSION, 3,
            egl.EGL_NONE,
        };
        const context = egl.eglCreateContext(display, config, egl.EGL_NO_CONTEXT, &ctx_attribs);
        if (context == egl.EGL_NO_CONTEXT) {
            if (surface != egl.EGL_NO_SURFACE) _ = egl.eglDestroySurface(display, surface);
            return error.EglCreateContextFailed;
        }
        errdefer _ = egl.eglDestroyContext(display, context);

        if (egl.eglMakeCurrent(display, surface, surface, context) == egl.EGL_FALSE) {
            // Try surfaceless makeCurrent (EGL_KHR_surfaceless_context)
            if (egl.eglMakeCurrent(display, egl.EGL_NO_SURFACE, egl.EGL_NO_SURFACE, context) == egl.EGL_FALSE) {
                return error.EglMakeCurrentFailed;
            }
        }

        const caps = gl_mod.GlCaps.query();
        return .{
            .display = display,
            .context = context,
            .surface = surface,
            .caps = caps,
        };
    }

    pub fn deinit(self: *EglHeadless) void {
        _ = egl.eglMakeCurrent(self.display, egl.EGL_NO_SURFACE, egl.EGL_NO_SURFACE, egl.EGL_NO_CONTEXT);
        if (self.context != egl.EGL_NO_CONTEXT) _ = egl.eglDestroyContext(self.display, self.context);
        if (self.surface != egl.EGL_NO_SURFACE) _ = egl.eglDestroySurface(self.display, self.surface);
        _ = egl.eglTerminate(self.display);
    }
};
