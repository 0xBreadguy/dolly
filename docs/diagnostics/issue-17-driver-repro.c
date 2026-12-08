// Standalone reproducer for Apple's software OpenGL clipping failure (Dolly #17).
// Reduced independently by the Gemini audit; retained from its recorded source.
// No Dolly, Kiln, textures sampled by shaders, depth buffer, or ffmpeg dependency.
#include <OpenGL/OpenGL.h>
#include <OpenGL/CGLRenderers.h>
#include <OpenGL/gl3.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

static GLuint make_prog(const char *vs_src, const char *fs_src) {
    GLuint vs = glCreateShader(GL_VERTEX_SHADER);
    glShaderSource(vs, 1, &vs_src, NULL);
    glCompileShader(vs);
    GLint ok = 0; glGetShaderiv(vs, GL_COMPILE_STATUS, &ok);
    if (!ok) { char log[1024]; glGetShaderInfoLog(vs, sizeof(log), NULL, log); fprintf(stderr, "VS err: %s\n", log); exit(1); }
    GLuint fs = glCreateShader(GL_FRAGMENT_SHADER);
    glShaderSource(fs, 1, &fs_src, NULL);
    glCompileShader(fs);
    glGetShaderiv(fs, GL_COMPILE_STATUS, &ok);
    if (!ok) { char log[1024]; glGetShaderInfoLog(fs, sizeof(log), NULL, log); fprintf(stderr, "FS err: %s\n", log); exit(1); }
    GLuint p = glCreateProgram();
    glAttachShader(p, vs); glAttachShader(p, fs);
    glLinkProgram(p);
    glGetProgramiv(p, GL_LINK_STATUS, &ok);
    if (!ok) { char log[1024]; glGetProgramInfoLog(p, sizeof(log), NULL, log); fprintf(stderr, "Link err: %s\n", log); exit(1); }
    return p;
}

static void perspective(float m[16], float fov_y, float aspect, float near, float far) {
    memset(m, 0, 16 * sizeof(float));
    float f = 1.0f / tanf(fov_y * 0.5f);
    float nf = 1.0f / (near - far);
    m[0] = f / aspect;
    m[5] = f;
    m[10] = (far + near) * nf;
    m[11] = -1.0f;
    m[14] = 2.0f * far * near * nf;
}

static void look_at(float m[16], const float eye[3], const float target[3]) {
    float fwd[3] = {target[0]-eye[0], target[1]-eye[1], target[2]-eye[2]};
    float fl = sqrtf(fwd[0]*fwd[0]+fwd[1]*fwd[1]+fwd[2]*fwd[2]);
    for(int i=0;i<3;i++) fwd[i]/=fl;
    float up0[3] = {0,1,0};
    float right[3] = {fwd[1]*up0[2]-fwd[2]*up0[1], fwd[2]*up0[0]-fwd[0]*up0[2], fwd[0]*up0[1]-fwd[1]*up0[0]};
    float rl = sqrtf(right[0]*right[0]+right[1]*right[1]+right[2]*right[2]);
    for(int i=0;i<3;i++) right[i]/=rl;
    float up[3] = {right[1]*fwd[2]-right[2]*fwd[1], right[2]*fwd[0]-right[0]*fwd[2], right[0]*fwd[1]-right[1]*fwd[0]};
    m[0]=right[0]; m[1]=up[0]; m[2]=-fwd[0]; m[3]=0;
    m[4]=right[1]; m[5]=up[1]; m[6]=-fwd[1]; m[7]=0;
    m[8]=right[2]; m[9]=up[2]; m[10]=-fwd[2]; m[11]=0;
    m[12]=-(right[0]*eye[0]+right[1]*eye[1]+right[2]*eye[2]);
    m[13]=-(up[0]*eye[0]+up[1]*eye[1]+up[2]*eye[2]);
    m[14]= (fwd[0]*eye[0]+fwd[1]*eye[1]+fwd[2]*eye[2]);
    m[15]=1;
}

static float ease_in_out(double u) {
    return (float)(u < 0.5 ? 4.0*u*u*u : 1.0 - pow(-2.0*u + 2.0, 3.0)/2.0);
}

int main(int argc, char **argv) {
    int hardware = argc == 2 && strcmp(argv[1], "--hardware") == 0;
    if (argc != 1 && !hardware) {
        fprintf(stderr, "Usage: %s [--hardware]\n", argv[0]);
        return 2;
    }
    setenv("GLLLVM_SYNC_JIT", "1", 0);
    const CGLPixelFormatAttribute software_attrs[] = {
        kCGLPFAOpenGLProfile, (CGLPixelFormatAttribute)kCGLOGLPVersion_3_2_Core,
        kCGLPFARendererID, (CGLPixelFormatAttribute)kCGLRendererGenericFloatID,
        kCGLPFAAllowOfflineRenderers,
        kCGLPFAColorSize, (CGLPixelFormatAttribute)24,
        kCGLPFAAlphaSize, (CGLPixelFormatAttribute)8, 0
    };
    const CGLPixelFormatAttribute hardware_attrs[] = {
        kCGLPFAOpenGLProfile, (CGLPixelFormatAttribute)kCGLOGLPVersion_3_2_Core,
        kCGLPFAAccelerated, kCGLPFAAllowOfflineRenderers,
        kCGLPFAColorSize, (CGLPixelFormatAttribute)24,
        kCGLPFAAlphaSize, (CGLPixelFormatAttribute)8, 0
    };
    CGLPixelFormatObj pix = NULL; GLint npix = 0;
    CGLError err = CGLChoosePixelFormat(hardware ? hardware_attrs : software_attrs, &pix, &npix);
    if (err || !pix || !npix) {
        fprintf(stderr, "CGLChoosePixelFormat failed: %d\n", err);
        return 2;
    }
    CGLContextObj ctx = NULL;
    err = CGLCreateContext(pix, NULL, &ctx);
    CGLDestroyPixelFormat(pix);
    if (err || !ctx) {
        fprintf(stderr, "CGLCreateContext failed: %d\n", err);
        return 2;
    }
    err = CGLSetCurrentContext(ctx);
    if (err) {
        fprintf(stderr, "CGLSetCurrentContext failed: %d\n", err);
        CGLDestroyContext(ctx);
        return 2;
    }
    printf("Renderer: %s | Version: %s\n", glGetString(GL_RENDERER), glGetString(GL_VERSION));

    const int W = 256, H = 144;
    GLuint fbo, tex;
    glGenTextures(1, &tex);
    glBindTexture(GL_TEXTURE_2D, tex);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, W, H, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    glGenFramebuffers(1, &fbo);
    glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, tex, 0);
    if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) {
        fprintf(stderr, "Incomplete framebuffer\n");
        return 2;
    }
    glViewport(0, 0, W, H);

    const char *vs =
        "#version 410 core\n"
        "layout(location = 0) in vec2 aPos;\n"
        "uniform vec2 uPlaneSize;\n"
        "uniform mat4 uView;\n"
        "uniform mat4 uProj;\n"
        "void main() {\n"
        "  vec4 wp = vec4(aPos.x * uPlaneSize.x, aPos.y * uPlaneSize.y, 0.0, 1.0);\n"
        "  gl_Position = uProj * (uView * wp);\n"
        "}\n";
    const char *fs =
        "#version 410 core\n"
        "out vec4 outColor;\n"
        "void main() { outColor = vec4(1.0, 1.0, 1.0, 1.0); }\n";
    GLuint prog = make_prog(vs, fs);

    float lo = -0.515f, hi = 0.515f;
    float verts[12] = { lo,lo, hi,lo, hi,hi,  lo,lo, hi,hi, lo,hi };
    GLuint vao, vbo;
    glGenVertexArrays(1, &vao);
    glGenBuffers(1, &vbo);
    glBindVertexArray(vao);
    glBindBuffer(GL_ARRAY_BUFFER, vbo);
    glBufferData(GL_ARRAY_BUFFER, sizeof(verts), verts, GL_STATIC_DRAW);
    glEnableVertexAttribArray(0);
    glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 2*sizeof(float), 0);

    float proj[16];
    float fov_y = 2.0f * atanf(24.0f / (2.0f * 85.0f));
    perspective(proj, fov_y, (float)W / (float)H, 0.02f, 100.0f);

    float k0[3] = {-0.1f, 0.0f, 1.3f}, k1[3] = {0.0f, 0.0f, 1.4f}, k2[3] = {0.15f, 0.04f, 1.55f};
    float target[3] = {0,0,0};
    unsigned char *px = malloc((size_t)W*H*4);
    if (!px) {
        fprintf(stderr, "Pixel allocation failed\n");
        return 2;
    }
    int bad = 0;

    glUseProgram(prog);
    glUniform2f(glGetUniformLocation(prog, "uPlaneSize"), 1.6f, 0.9f);
    glUniformMatrix4fv(glGetUniformLocation(prog, "uProj"), 1, GL_FALSE, proj);

    for (int f = 0; f < 48; ++f) {
        double t = (double)f / 24.0;
        float pos[3];
        if (t <= 1.0) {
            float u = ease_in_out(t);
            for(int i=0;i<3;i++) pos[i] = k0[i] + (k1[i]-k0[i])*u;
        } else {
            float u = ease_in_out(t - 1.0);
            for(int i=0;i<3;i++) pos[i] = k1[i] + (k2[i]-k1[i])*u;
        }
        float view[16];
        look_at(view, pos, target);
        glUniformMatrix4fv(glGetUniformLocation(prog, "uView"), 1, GL_FALSE, view);
        glClearColor(0, 0, 0, 1);
        glClear(GL_COLOR_BUFFER_BIT);
        glDrawArrays(GL_TRIANGLES, 0, 6);
        glReadPixels(0, 0, W, H, GL_RGBA, GL_UNSIGNED_BYTE, px);
        GLenum gl_err = glGetError();
        if (gl_err) {
            fprintf(stderr, "GL error at frame %d: 0x%x\n", f, gl_err);
            free(px);
            return 2;
        }
        int black = 0;
        for (int i = 0; i < W*H; ++i) if (px[i*4] == 0) black++;
        if (black > 0) {
            printf("  frame %02d: MISSING %d / %d pixels!\n", f, black, W*H);
            bad++;
        }
    }
    printf("Standalone minimal GL reproducer: %d / 48 frames had missing triangles!\n", bad);
    free(px);
    glDeleteBuffers(1, &vbo);
    glDeleteVertexArrays(1, &vao);
    glDeleteProgram(prog);
    glDeleteFramebuffers(1, &fbo);
    glDeleteTextures(1, &tex);
    CGLSetCurrentContext(NULL);
    CGLDestroyContext(ctx);
    // Affected software renderers deliberately return 1: the reproduction failed
    // to cover the viewport. An environment/setup failure returns 2 above.
    return bad ? 1 : 0;
}
