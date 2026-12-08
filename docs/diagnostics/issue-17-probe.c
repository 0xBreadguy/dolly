// macOS-only investigation probe for issue #17. Not linked into Dolly.
// See ../issue-17-investigation.md for commands, scope, and limitations.
#include <OpenGL/OpenGL.h>
#include <OpenGL/CGLRenderers.h>
#include <OpenGL/gl3.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct { float v[4]; } Vertex;

static float clip_distance(Vertex v, int axis, int sign, const float *view,
                           const float *proj, const float *plane) {
    float wpos[4] = {v.v[0] * plane[0], v.v[1] * plane[1], 0, 1};
    float eye[4] = {0}, clip[4] = {0};
    for (int r=0; r<4; ++r) for (int c=0; c<4; ++c) eye[r] += view[c*4+r]*wpos[c];
    for (int r=0; r<4; ++r) for (int c=0; c<4; ++c) clip[r] += proj[c*4+r]*eye[c];
    return clip[3] * 0.9999f + sign * clip[axis];
}

static GLsizei cpu_clip(GLint first, GLsizei count) {
    GLint prog;
    glGetIntegerv(GL_CURRENT_PROGRAM, &prog);
    GLint plane_loc=glGetUniformLocation(prog,"uPlaneSize");
    GLint view_loc=glGetUniformLocation(prog,"uView");
    GLint proj_loc=glGetUniformLocation(prog,"uProj");
    if (plane_loc<0 || view_loc<0 || proj_loc<0 || count>9 || count<=0 || count%3 || first) return count;
    float plane[2], view[16], proj[16];
    glGetUniformfv(prog,plane_loc,plane);
    glGetUniformfv(prog,view_loc,view);
    glGetUniformfv(prog,proj_loc,proj);
    Vertex input[9], output[128];
    int out_count=0;
    glGetBufferSubData(GL_ARRAY_BUFFER,0,count*sizeof(Vertex),input);
    for (int tri=0; tri<count; tri+=3) {
        Vertex poly[32], next[32];
        memcpy(poly,input+tri,3*sizeof(Vertex));
        int n=3;
        for (int p=0; p<6 && n; ++p) {
            int axis=p/2, sign=(p%2) ? 1 : -1, nn=0;
            for (int i=0; i<n; ++i) {
                Vertex a=poly[i], b=poly[(i+1)%n];
                float da=clip_distance(a,axis,sign,view,proj,plane);
                float db=clip_distance(b,axis,sign,view,proj,plane);
                if (da>=0) next[nn++]=a;
                if ((da>=0)!=(db>=0)) {
                    float t=da/(da-db);
                    Vertex v;
                    for(int k=0;k<4;++k) v.v[k]=a.v[k]+t*(b.v[k]-a.v[k]);
                    next[nn++]=v;
                }
            }
            n=nn;
            memcpy(poly,next,n*sizeof(Vertex));
        }
        for (int i=1;i+1<n;++i) {
            output[out_count++]=poly[0];
            output[out_count++]=poly[i];
            output[out_count++]=poly[i+1];
        }
    }
    glBufferData(GL_ARRAY_BUFFER,sizeof(output),NULL,GL_DYNAMIC_DRAW);
    glBufferSubData(GL_ARRAY_BUFFER,0,out_count*sizeof(Vertex),output);
    return out_count;
}

static CGLError force_software(const CGLPixelFormatAttribute *attrs,
                              CGLPixelFormatObj *pix, GLint *npix) {
    (void)attrs;
    fprintf(stderr, "[issue17] forcing Apple Software Renderer\n");
    const CGLPixelFormatAttribute software[] = {
        kCGLPFAOpenGLProfile, (CGLPixelFormatAttribute)kCGLOGLPVersion_3_2_Core,
        kCGLPFARendererID, (CGLPixelFormatAttribute)kCGLRendererGenericFloatID,
        kCGLPFAAllowOfflineRenderers,
        kCGLPFAColorSize, (CGLPixelFormatAttribute)24,
        kCGLPFAAlphaSize, (CGLPixelFormatAttribute)8, 0
    };
    return CGLChoosePixelFormat(software, pix, npix);
}

__attribute__((used)) static struct {
    const void *replacement;
    const void *original;
} interpose_choose __attribute__((section("__DATA,__interpose"))) = {
    (const void *)force_software, (const void *)CGLChoosePixelFormat
};

static void draw_arrays(GLenum mode, GLint first, GLsizei count) {
    int is_window = mode==GL_TRIANGLES && count>3;
    if (getenv("ISSUE17_CLIP") && mode==GL_TRIANGLES && count>3) count=cpu_clip(first,count);
    glDrawArrays(mode, first, count);
    GLenum err = glGetError();
    if (err) fprintf(stderr, "[issue17] GL error after draw: %x\n", err);
    if (getenv("ISSUE17_CAPTURE") && is_window) {
        static int frame=0;
        if (frame++ == 13) {
            GLint viewport[4], pack;
            glGetIntegerv(GL_VIEWPORT,viewport);
            glGetIntegerv(GL_PIXEL_PACK_BUFFER_BINDING,&pack);
            glBindBuffer(GL_PIXEL_PACK_BUFFER,0);
            size_t size=(size_t)viewport[2]*viewport[3]*4;
            void *pixels=malloc(size);
            if (!pixels) {
                fprintf(stderr, "[issue17] capture allocation failed\n");
                glBindBuffer(GL_PIXEL_PACK_BUFFER,pack);
                return;
            }
            glReadPixels(0,0,viewport[2],viewport[3],GL_RGBA,GL_UNSIGNED_BYTE,pixels);
            FILE *fp=fopen(getenv("ISSUE17_CAPTURE"),"wb");
            if (fp) { fwrite(pixels,1,size,fp); fclose(fp); }
            free(pixels);
            glBindBuffer(GL_PIXEL_PACK_BUFFER,pack);
        }
    }
}

__attribute__((used)) static struct {
    const void *replacement;
    const void *original;
} interpose_draw __attribute__((section("__DATA,__interpose"))) = {
    (const void *)draw_arrays, (const void *)glDrawArrays
};
