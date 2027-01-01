//! Batchable `.retained` Kiln `CustomPass` renderers and filmstrip thumbnail sync for Dolly Studio.
//!
//! Replaces staircase Clay rects (`diamond`, `triangle`, `waveform`, `areaChart`) with two
//! instanced GLES 3.0 / OpenGL 4.1 Core shaders so worst-case Studio layout stays under 450 Clay
//! elements while delivering HiDPI-antialiased vector glyphs, waveforms, and smooth curves.
const std = @import("std");
const builtin = @import("builtin");
const kiln = @import("kiln");
const gl_mod = kiln.gfx.gl;
const gl = gl_mod.c;
const shaders = kiln.gfx.shaders;
const pass_mod = kiln.gfx.pass;
const renderer_mod = kiln.gfx.renderer;
const textures_mod = kiln.gfx.textures;
const viewport_mod = kiln.gfx.viewport;

const stage_mod = @import("../project/stage.zig");
const png_io = @import("../renderer/png_io.zig");
const video_source = @import("../renderer/video_source.zig");

pub const MAX_GRAPH_ROWS: usize = 32;
pub const GRAPH_BINS: usize = 96;
/// Matches Kiln's 8-unit instanced image batch (`shaders.IMAGE_TEXTURE_SLOTS`).
pub const MAX_THUMBS: usize = shaders.IMAGE_TEXTURE_SLOTS;

pub const GlyphKind = enum(u8) {
    diamond_filled = 0,
    diamond_hollow = 1,
    tri_right = 2,
    tri_left = 3,
    tri_down = 4,
    tri_up = 5,
};

pub const GlyphPayload = struct {
    kind: GlyphKind,
    color: [4]f32,
    stroke_px: f32 = 1.6,
};

pub const GraphMode = enum(u8) {
    waveform = 0,
    area_curve = 1,
};

pub const GraphPayload = struct {
    row: u16,
    mode: GraphMode,
    color: [4]f32,
};

pub const ReticlePayload = struct {
    alpha: f32,
    color: [4]f32,
    pulse: f32 = 0.0,
};

const pipe_mod = @import("../renderer/pipeline.zig");

pub const LoupePayload = struct {
    /// Live viewport pipeline pointer (queried at `drawLoupe` time after `GpuViewport.prepare()`
    /// so resizes never sample deleted texture names or stale dimensions).
    pipeline: ?*const pipe_mod.Pipeline = null,
    pipeline_ready: ?*const bool = null,
    scene_tex: gl.GLuint = 0,
    final_tex: gl.GLuint = 0,
    sample_uv: [2]f32,
    tex_size: [2]f32,
    zoom: f32 = 6.0,
    coc_px: f32 = 0.0,
    subpixel_vis: f32 = 0.0,
};

const GlyphInstance = extern struct {
    rect: [4]f32, // logical x, y, w, h
    color: [4]f32, // straight-alpha RGBA 0..1
    params: [4]f32, // x = kind, y = stroke_px, z = dpr, w = 0
};

const GraphInstance = extern struct {
    rect: [4]f32, // logical x, y, w, h
    color: [4]f32, // straight-alpha RGBA 0..1
    params: [4]f32, // x = row_v, y = mode (0=waveform, 1=area), z = bins, w = dpr
};

const ReticleInstance = extern struct {
    rect: [4]f32, // logical x, y, w, h
    color: [4]f32, // straight-alpha RGBA 0..1
    params: [4]f32, // x = alpha, y = pulse, z = dpr, w = 0
};

const LoupeInstance = extern struct {
    rect: [4]f32, // logical x, y, w, h
    sample: [4]f32, // xy = sample_uv (top-left), zw = tex_size
    params: [4]f32, // x = zoom, y = coc_px, z = subpixel_vis, w = dpr
};

comptime {
    if (@sizeOf(GlyphInstance) != 48) @compileError("GlyphInstance must be 48 bytes");
    if (@sizeOf(GraphInstance) != 48) @compileError("GraphInstance must be 48 bytes");
    if (@sizeOf(ReticleInstance) != 48) @compileError("ReticleInstance must be 48 bytes");
    if (@sizeOf(LoupeInstance) != 48) @compileError("LoupeInstance must be 48 bytes");
}

// ---------------------------------------------------------------------------
// Shaders (#version 300 es — Kiln translates automatically to GL 4.1 Core on macOS)
// ---------------------------------------------------------------------------

const GLYPH_VERT_SRC =
    \\#version 300 es
    \\precision highp float;
    \\
    \\layout(location = 0) in vec4 aRect;
    \\layout(location = 1) in vec4 aColor;
    \\layout(location = 2) in vec4 aParams;
    \\
    \\uniform vec2 uVirtualRes;
    \\
    \\out vec2 vLocalPx;
    \\flat out vec2 vHalfSize;
    \\flat out vec4 vColor;
    \\flat out vec4 vParams;
    \\
    \\const vec2 CORNER[6] = vec2[](vec2(0,0), vec2(1,0), vec2(1,1), vec2(0,0), vec2(1,1), vec2(0,1));
    \\
    \\void main() {
    \\    const float pad = 1.5;
    \\    vec2 c = CORNER[gl_VertexID];
    \\    vec2 size = aRect.zw + vec2(pad * 2.0);
    \\    vec2 local = c * size;
    \\    vec2 px = (aRect.xy - vec2(pad)) + local;
    \\    gl_Position = vec4(
    \\        (px.x / uVirtualRes.x) * 2.0 - 1.0,
    \\        1.0 - (px.y / uVirtualRes.y) * 2.0,
    \\        0.0,
    \\        1.0
    \\    );
    \\    vHalfSize = aRect.zw * 0.5;
    \\    vLocalPx = local - vec2(pad) - vHalfSize;
    \\    vColor = aColor;
    \\    vParams = aParams;
    \\}
;

const GLYPH_FRAG_SRC =
    "#version 300 es\nprecision highp float;\n" ++
    shaders.DITHER_GLSL ++
    \\in vec2 vLocalPx;
    \\flat in vec2 vHalfSize;
    \\flat in vec4 vColor;
    \\flat in vec4 vParams;
    \\
    \\out vec4 fragColor;
    \\
    \\float sdTriangle(vec2 p, vec2 p0, vec2 p1, vec2 p2) {
    \\    vec2 e0 = p1 - p0, e1 = p2 - p1, e2 = p0 - p2;
    \\    vec2 v0 = p - p0, v1 = p - p1, v2 = p - p2;
    \\    vec2 pq0 = v0 - e0 * clamp(dot(v0, e0) / max(dot(e0, e0), 1e-6), 0.0, 1.0);
    \\    vec2 pq1 = v1 - e1 * clamp(dot(v1, e1) / max(dot(e1, e1), 1e-6), 0.0, 1.0);
    \\    vec2 pq2 = v2 - e2 * clamp(dot(v2, e2) / max(dot(e2, e2), 1e-6), 0.0, 1.0);
    \\    float s = sign(e0.x * e2.y - e0.y * e2.x);
    \\    vec2 d = min(
    \\        min(
    \\            vec2(dot(pq0, pq0), s * (v0.x * e0.y - v0.y * e0.x)),
    \\            vec2(dot(pq1, pq1), s * (v1.x * e1.y - v1.y * e1.x))
    \\        ),
    \\        vec2(dot(pq2, pq2), s * (v2.x * e2.y - v2.y * e2.x))
    \\    );
    \\    return -sqrt(d.x) * sign(d.y);
    \\}
    \\
    \\void main() {
    \\    int kind = int(vParams.x + 0.5);
    \\    float d = 100.0;
    \\    vec2 h = vHalfSize;
    \\    if (kind == 0 || kind == 1) {
    \\        float r = min(h.x, h.y);
    \\        d = (abs(vLocalPx.x) + abs(vLocalPx.y) - r) * 0.70710678;
    \\        if (kind == 1) {
    \\            float stroke = max(vParams.y, 1.0);
    \\            d = abs(d + stroke * 0.5) - stroke * 0.5;
    \\        }
    \\    } else if (kind == 2) {
    \\        d = sdTriangle(vLocalPx, vec2(-h.x, -h.y), vec2(h.x, 0.0), vec2(-h.x, h.y));
    \\    } else if (kind == 3) {
    \\        d = sdTriangle(vLocalPx, vec2(h.x, -h.y), vec2(-h.x, 0.0), vec2(h.x, h.y));
    \\    } else if (kind == 4) {
    \\        d = sdTriangle(vLocalPx, vec2(-h.x, -h.y), vec2(h.x, -h.y), vec2(0.0, h.y));
    \\    } else {
    \\        d = sdTriangle(vLocalPx, vec2(-h.x, h.y), vec2(h.x, h.y), vec2(0.0, -h.y));
    \\    }
    \\
    \\    float aa = 0.55 / max(vParams.z, 1.0);
    \\    float cov = 1.0 - smoothstep(-aa, aa, d);
    \\    float a = vColor.a * cov;
    \\    if (a < 0.002) discard;
    \\    fragColor = vec4(dither8(vColor.rgb), a);
    \\}
    ;

const GRAPH_VERT_SRC =
    \\#version 300 es
    \\precision highp float;
    \\
    \\layout(location = 0) in vec4 aRect;
    \\layout(location = 1) in vec4 aColor;
    \\layout(location = 2) in vec4 aParams;
    \\
    \\uniform vec2 uVirtualRes;
    \\
    \\out vec2 vUv;
    \\out vec2 vLocalPx;
    \\flat out vec2 vSize;
    \\flat out vec4 vColor;
    \\flat out vec4 vParams;
    \\
    \\const vec2 CORNER[6] = vec2[](vec2(0,0), vec2(1,0), vec2(1,1), vec2(0,0), vec2(1,1), vec2(0,1));
    \\
    \\void main() {
    \\    vec2 c = CORNER[gl_VertexID];
    \\    vUv = c;
    \\    vSize = aRect.zw;
    \\    vLocalPx = c * aRect.zw;
    \\    vec2 px = aRect.xy + vLocalPx;
    \\    gl_Position = vec4(
    \\        (px.x / uVirtualRes.x) * 2.0 - 1.0,
    \\        1.0 - (px.y / uVirtualRes.y) * 2.0,
    \\        0.0,
    \\        1.0
    \\    );
    \\    vColor = aColor;
    \\    vParams = aParams;
    \\}
;

const GRAPH_FRAG_SRC =
    "#version 300 es\nprecision highp float;\n" ++
    shaders.DITHER_GLSL ++
    shaders.SD_ROUNDED_BOX_GLSL ++
    \\in vec2 vUv;
    \\in vec2 vLocalPx;
    \\flat in vec2 vSize;
    \\flat in vec4 vColor;
    \\flat in vec4 vParams;
    \\
    \\uniform sampler2D uData;
    \\
    \\out vec4 fragColor;
    \\
    \\float sampleBin(float idx, float bins, float rowV) {
    \\    float clamped = clamp(idx, 0.0, bins - 1.0);
    \\    return texture(uData, vec2((clamped + 0.5) / bins, rowV)).r;
    \\}
    \\
    \\float sampleSmooth(float u, float bins, float rowV) {
    \\    float s = clamp(u, 0.0, 1.0) * (bins - 1.0);
    \\    float i0 = floor(s);
    \\    float i1 = min(i0 + 1.0, bins - 1.0);
    \\    return mix(sampleBin(i0, bins, rowV), sampleBin(i1, bins, rowV), fract(s));
    \\}
    \\
    \\void main() {
    \\    float rowV = vParams.x;
    \\    float mode = vParams.y;
    \\    float bins = vParams.z;
    \\    float aa = 0.55 / max(vParams.w, 1.0);
    \\
    \\    if (mode < 0.5) {
    \\        // Waveform: symmetric rounded vertical bars per bin.
    \\        float u = clamp(vUv.x, 0.0, 0.9999);
    \\        float pos = u * bins;
    \\        float idx = floor(pos);
    \\        float frac = fract(pos);
    \\        float peak = sampleBin(idx, bins, rowV);
    \\        float cellW = vSize.x / bins;
    \\        float gap = clamp(cellW * 0.22, 0.6, 1.4);
    \\        float halfW = max(0.65, (cellW - gap) * 0.5);
    \\        float halfH = max(0.75, peak * (vSize.y - 2.0) * 0.5);
    \\        vec2 p = vec2((frac - 0.5) * cellW, vLocalPx.y - vSize.y * 0.5);
    \\        float rad = min(halfW, 1.25);
    \\        float d = sdRoundedBox(p, vec2(halfW, halfH), vec4(rad));
    \\        float cov = 1.0 - smoothstep(-aa, aa, d);
    \\        float a = vColor.a * cov;
    \\        if (a < 0.002) discard;
    \\        fragColor = vec4(dither8(vColor.rgb), a);
    \\    } else {
    \\        // Area curve: smooth anti-aliased top stroke + subtle vertical gradient fill.
    \\        float du = 1.0 / max(vSize.x, 1.0);
    \\        float val = sampleSmooth(vUv.x, bins, rowV);
    \\        float valL = sampleSmooth(vUv.x - du, bins, rowV);
    \\        float valR = sampleSmooth(vUv.x + du, bins, rowV);
    \\        float avail = max(1.0, vSize.y - 3.0);
    \\        float curveY = vSize.y - (val * avail + 1.5);
    \\        float dyDx = ((valL - valR) * avail) * 0.5;
    \\        float perpScale = inversesqrt(1.0 + dyDx * dyDx);
    \\        // Positive below curve (inside fill), negative above curve.
    \\        float signedPx = (vLocalPx.y - curveY) * perpScale;
    \\        float fillCov = smoothstep(-aa, aa, signedPx);
    \\        float strokeDist = abs(signedPx) - 0.75;
    \\        float strokeCov = 1.0 - smoothstep(-aa, aa, strokeDist);
    \\
    \\        float depthFade = mix(0.85, 0.28, clamp((vLocalPx.y - curveY) / max(vSize.y - curveY, 1.0), 0.0, 1.0));
    \\        float fillA = vColor.a * fillCov * depthFade;
    \\        float strokeA = min(1.0, vColor.a * 2.4 + 0.35) * strokeCov;
    \\        float outA = max(fillA, strokeA);
    \\        if (outA < 0.002) discard;
    \\        vec3 outRgb = mix(vColor.rgb, min(vec3(1.0), vColor.rgb * 1.22 + vec3(0.06)), strokeCov);
    \\        fragColor = vec4(dither8(outRgb), outA);
    \\    }
    \\}
    ;

const RETICLE_VERT_SRC =
    \\#version 300 es
    \\precision highp float;
    \\
    \\layout(location = 0) in vec4 aRect;
    \\layout(location = 1) in vec4 aColor;
    \\layout(location = 2) in vec4 aParams;
    \\
    \\uniform vec2 uVirtualRes;
    \\
    \\out vec2 vLocalPx;
    \\flat out float vRadius;
    \\flat out vec4 vColor;
    \\flat out vec4 vParams;
    \\
    \\const vec2 CORNER[6] = vec2[](vec2(0,0), vec2(1,0), vec2(1,1), vec2(0,0), vec2(1,1), vec2(0,1));
    \\
    \\void main() {
    \\    vec2 c = CORNER[gl_VertexID];
    \\    vec2 local = c * aRect.zw;
    \\    vec2 px = aRect.xy + local;
    \\    gl_Position = vec4(
    \\        (px.x / uVirtualRes.x) * 2.0 - 1.0,
    \\        1.0 - (px.y / uVirtualRes.y) * 2.0,
    \\        0.0,
    \\        1.0
    \\    );
    \\    vLocalPx = local - aRect.zw * 0.5;
    \\    vRadius = min(aRect.z, aRect.w) * 0.5;
    \\    vColor = aColor;
    \\    vParams = aParams;
    \\}
;

const RETICLE_FRAG_SRC =
    "#version 300 es\nprecision highp float;\n" ++
    shaders.DITHER_GLSL ++
    \\in vec2 vLocalPx;
    \\flat in float vRadius;
    \\flat in vec4 vColor;
    \\flat in vec4 vParams;
    \\
    \\out vec4 fragColor;
    \\
    \\void main() {
    \\    float alpha = vParams.x;
    \\    float pulse = vParams.y;
    \\    float aa = 0.7 / max(vParams.z, 1.0);
    \\    float r = length(vLocalPx);
    \\
    \\    // Outer crisp focus ring (expands gently on arrival).
    \\    float ringR = (vRadius - 4.0) * mix(1.0, 1.12, pulse);
    \\    float dRing = abs(r - ringR) - 0.85;
    \\    float ringCov = 1.0 - smoothstep(-aa, aa, dRing);
    \\
    \\    // Subtle outer halo ring.
    \\    float dHalo = abs(r - ringR) - 3.5;
    \\    float haloCov = (1.0 - smoothstep(-aa, 3.0, dHalo)) * 0.22;
    \\
    \\    // Four hairline ticks around the focus ring.
    \\    vec2 ap = abs(vLocalPx);
    \\    float tickLen = 5.5;
    \\    float onHoriz = step(ringR - 3.0, ap.x) * step(ap.x, ringR + tickLen) * (1.0 - smoothstep(0.65 - aa, 0.65 + aa, ap.y));
    \\    float onVert = step(ringR - 3.0, ap.y) * step(ap.y, ringR + tickLen) * (1.0 - smoothstep(0.65 - aa, 0.65 + aa, ap.x));
    \\    float tickCov = max(onHoriz, onVert) * 0.85;
    \\
    \\    // Crisp center pip.
    \\    float pipCov = 1.0 - smoothstep(1.8 - aa, 1.8 + aa, r);
    \\
    \\    float cov = clamp(max(max(ringCov, tickCov), max(pipCov, haloCov)), 0.0, 1.0);
    \\    float outA = vColor.a * alpha * cov;
    \\    if (outA < 0.002) discard;
    \\    fragColor = vec4(dither8(vColor.rgb), outA);
    \\}
    ;

const LOUPE_VERT_SRC =
    \\#version 300 es
    \\precision highp float;
    \\
    \\layout(location = 0) in vec4 aRect;
    \\layout(location = 1) in vec4 aSample;
    \\layout(location = 2) in vec4 aParams;
    \\
    \\uniform vec2 uVirtualRes;
    \\
    \\out vec2 vLocalPx;
    \\flat out float vRadius;
    \\flat out vec4 vSample;
    \\flat out vec4 vParams;
    \\
    \\const vec2 CORNER[6] = vec2[](vec2(0,0), vec2(1,0), vec2(1,1), vec2(0,0), vec2(1,1), vec2(0,1));
    \\
    \\void main() {
    \\    const float shadowPad = 10.0;
    \\    vec2 c = CORNER[gl_VertexID];
    \\    vec2 size = aRect.zw + vec2(shadowPad * 2.0);
    \\    vec2 local = c * size;
    \\    vec2 px = (aRect.xy - vec2(shadowPad)) + local;
    \\    gl_Position = vec4(
    \\        (px.x / uVirtualRes.x) * 2.0 - 1.0,
    \\        1.0 - (px.y / uVirtualRes.y) * 2.0,
    \\        0.0,
    \\        1.0
    \\    );
    \\    vLocalPx = local - vec2(shadowPad) - aRect.zw * 0.5;
    \\    vRadius = min(aRect.z, aRect.w) * 0.5;
    \\    vSample = aSample;
    \\    vParams = aParams;
    \\}
;

const LOUPE_FRAG_SRC =
    "#version 300 es\nprecision highp float;\n" ++
    shaders.DITHER_GLSL ++
    \\in vec2 vLocalPx;
    \\flat in float vRadius;
    \\flat in vec4 vSample;
    \\flat in vec4 vParams;
    \\
    \\uniform sampler2D uSceneTex;
    \\uniform sampler2D uFinalTex;
    \\uniform vec2 uTexSize;
    \\uniform float uHasScene;
    \\uniform float uHasFinal;
    \\uniform float uOverscanPx;
    \\
    \\out vec4 fragColor;
    \\
    \\vec3 linearToSrgb(vec3 c) {
    \\    vec3 lo = c * 12.92;
    \\    vec3 hi = 1.055 * pow(max(c, vec3(0.0)), vec3(1.0 / 2.4)) - 0.055;
    \\    return mix(lo, hi, step(vec3(0.0031308), c));
    \\}
    \\
    \\void main() {
    \\    float zoom = max(1.0, vParams.x);
    \\    float absCoc = abs(vParams.y);
    \\    float dpr = max(vParams.w, 1.0);
    \\    float aa = 0.65 / dpr;
    \\    float r = length(vLocalPx);
    \\    float outerR = vRadius;
    \\    float lensR = outerR - 2.0;
    \\
    \\    // Soft outer drop shadow around the circular loupe.
    \\    float shadowCov = (1.0 - smoothstep(outerR - 1.0, outerR + 9.0, r)) * 0.55;
    \\
    \\    // Lens interior sampling live Final + RGBA16F Scene textures with nearest-texel clarity.
    \\    float insideLens = 1.0 - smoothstep(lensR - aa, lensR + aa, r);
    \\    vec3 lensRgb = vec3(0.055, 0.055, 0.062);
    \\    if (insideLens > 0.001) {
    \\        vec2 texSize = max(uTexSize.x > 0.5 ? uTexSize : vSample.zw, vec2(16.0));
    \\        vec2 centerGlUv = vec2(vSample.x, 1.0 - vSample.y);
    \\        vec2 deltaPx = vec2(vLocalPx.x, -vLocalPx.y) * (dpr / zoom);
    \\        vec2 uv = clamp(centerGlUv + deltaPx / texSize, vec2(0.0), vec2(1.0));
    \\        // Quantize to exact texel centers so RGB subpixels and DoF bokeh read crisply without bilinear haze.
    \\        vec2 pxCoord = min(floor(uv * texSize), texSize - vec2(1.0));
    \\        vec2 qUv = (pxCoord + vec2(0.5)) / texSize;
    \\        vec2 sceneSize = texSize + vec2(2.0 * uOverscanPx);
    \\        vec2 qSceneUv = (pxCoord + vec2(uOverscanPx + 0.5)) / sceneSize;
    \\        vec3 finalRgb = uHasFinal > 0.5 ? texture(uFinalTex, qUv).rgb : vec3(0.0);
    \\        vec3 sceneHdr = uHasScene > 0.5 ? texture(uSceneTex, qSceneUv).rgb : vec3(0.0);
    \\        vec3 sceneMapped = linearToSrgb(sceneHdr / (vec3(1.0) + max(sceneHdr, vec3(0.0))));
    \\        lensRgb = uHasFinal > 0.5 ? finalRgb : sceneMapped;
    \\        // Subtle glass rim reflection along top edge.
    \\        float rimLight = smoothstep(lensR * 0.55, lensR, -vLocalPx.y) * 0.06;
    \\        lensRgb = clamp(lensRgb + vec3(rimLight), 0.0, 1.0);
    \\
    \\        // Center optical crosshair (open center window so target subpixel stays visible).
    \\        vec2 ap = abs(vLocalPx);
    \\        float chH = step(6.0, ap.x) * step(ap.x, 16.0) * (1.0 - smoothstep(0.5 - aa, 0.5 + aa, ap.y));
    \\        float chV = step(6.0, ap.y) * step(ap.y, 16.0) * (1.0 - smoothstep(0.5 - aa, 0.5 + aa, ap.x));
    \\        float chCov = max(chH, chV) * 0.65;
    \\        lensRgb = mix(lensRgb, vec3(0.96, 0.97, 0.99), chCov);
    \\    }
    \\
    \\    // Machined bezel ring: crisp emerald when sharp (|CoC| < 0.75 px), warm amber when defocusing.
    \\    vec3 focusTint = mix(vec3(0.25, 0.78, 0.52), vec3(0.91, 0.71, 0.30), smoothstep(0.35, 1.5, absCoc));
    \\    float dBezel = abs(r - (outerR - 1.0)) - 1.1;
    \\    float bezelCov = 1.0 - smoothstep(-aa, aa, dBezel);
    \\    float dInnerEdge = abs(r - (lensR - 0.5)) - 0.55;
    \\    float innerEdgeCov = (1.0 - smoothstep(-aa, aa, dInnerEdge)) * 0.35;
    \\
    \\    vec3 outRgb = vec3(0.0);
    \\    float outA = shadowCov;
    \\    outRgb = mix(outRgb, lensRgb, insideLens);
    \\    outA = max(outA, insideLens);
    \\    outRgb = mix(outRgb, vec3(0.08, 0.08, 0.09), innerEdgeCov);
    \\    outRgb = mix(outRgb, focusTint, bezelCov);
    \\    outA = max(outA, bezelCov);
    \\    if (outA < 0.002) discard;
    \\    fragColor = vec4(dither8(outRgb), outA);
    \\}
    ;

// ---------------------------------------------------------------------------
// StudioPasses: owns GlyphPass, GraphPass, and ThumbSyncPass
// ---------------------------------------------------------------------------

pub const StudioPasses = struct {
    allocator: std.mem.Allocator,

    // GlyphPass state
    glyph_pass: pass_mod.CustomPass = undefined,
    glyph_prog: gl.GLuint = 0,
    glyph_vao: gl.GLuint = 0,
    glyph_loc_res: gl.GLint = -1,
    glyph_gl_gen: u32 = 0,

    // GraphPass state
    graph_pass: pass_mod.CustomPass = undefined,
    graph_prog: gl.GLuint = 0,
    graph_vao: gl.GLuint = 0,
    graph_tex: gl.GLuint = 0,
    graph_loc_res: gl.GLint = -1,
    graph_loc_data: gl.GLint = -1,
    graph_gl_gen: u32 = 0,
    graph_rows: [MAX_GRAPH_ROWS][GRAPH_BINS]u8 = @splat(@splat(0)),
    graph_row_count: u16 = 0,
    graph_tex_dirty: bool = true,

    // Ghost Reticle CustomPass state (`retention = .dynamic` only while visible)
    reticle_pass: pass_mod.CustomPass = undefined,
    reticle_prog: gl.GLuint = 0,
    reticle_vao: gl.GLuint = 0,
    reticle_loc_res: gl.GLint = -1,
    reticle_gl_gen: u32 = 0,

    // Glass Witness Optical Subpixel Loupe CustomPass state
    loupe_pass: pass_mod.CustomPass = undefined,
    loupe_prog: gl.GLuint = 0,
    loupe_vao: gl.GLuint = 0,
    loupe_loc_res: gl.GLint = -1,
    loupe_loc_scene: gl.GLint = -1,
    loupe_loc_final: gl.GLint = -1,
    loupe_loc_tex_size: gl.GLint = -1,
    loupe_loc_has_scene: gl.GLint = -1,
    loupe_loc_has_final: gl.GLint = -1,
    loupe_loc_overscan: gl.GLint = -1,
    loupe_gl_gen: u32 = 0,
    loupe_pipeline: ?*const pipe_mod.Pipeline = null,
    loupe_pipeline_ready: ?*const bool = null,
    loupe_scene_tex: gl.GLuint = 0,
    loupe_final_tex: gl.GLuint = 0,
    loupe_tex_size: [2]f32 = .{ 0.0, 0.0 },

    // Screens lane filmstrip thumbnail sync state (up to MAX_THUMBS = 8 slots)
    thumb_pass: pass_mod.CustomPass = undefined,
    thumb_sources_hash: u64 = 0,
    thumb_ready: [MAX_THUMBS]bool = @splat(false),
    /// Borrowed per-frame slice for lazy sync inside `thumb_pass.emit` (used by HeadlessDriver).
    pending_project_dir: []const u8 = "",
    pending_states: []const stage_mod.UiState = &.{},
    pending_sources_hash: u64 = 0,

    pub fn init(self: *StudioPasses, allocator: std.mem.Allocator) void {
        self.* = .{ .allocator = allocator };
        self.glyph_pass = .{
            .ctx = self,
            .instance_stride = @sizeOf(GlyphInstance),
            .emit = emitGlyph,
            .draw = drawGlyphs,
            .retention = .retained,
        };
        self.graph_pass = .{
            .ctx = self,
            .instance_stride = @sizeOf(GraphInstance),
            .emit = emitGraph,
            .draw = drawGraphs,
            .retention = .retained,
        };
        self.thumb_pass = .{
            .ctx = self,
            .instance_stride = 0,
            .emit = emitThumbSync,
            .draw = null,
            .retention = .retained,
        };
        self.reticle_pass = .{
            .ctx = self,
            .instance_stride = @sizeOf(ReticleInstance),
            .emit = emitReticle,
            .draw = drawReticle,
            .retention = .retained,
        };
        self.loupe_pass = .{
            .ctx = self,
            .instance_stride = @sizeOf(LoupeInstance),
            .emit = emitLoupe,
            .draw = drawLoupe,
            .retention = .retained,
        };
    }

    pub fn releaseGl(self: *StudioPasses, gl_valid: bool) void {
        if (gl_valid) {
            if (self.glyph_prog != 0) gl.glDeleteProgram(self.glyph_prog);
            if (self.glyph_vao != 0) gl.glDeleteVertexArrays(1, &self.glyph_vao);
            if (self.graph_prog != 0) gl.glDeleteProgram(self.graph_prog);
            if (self.graph_vao != 0) gl.glDeleteVertexArrays(1, &self.graph_vao);
            if (self.graph_tex != 0) gl.glDeleteTextures(1, &self.graph_tex);
            if (self.reticle_prog != 0) gl.glDeleteProgram(self.reticle_prog);
            if (self.reticle_vao != 0) gl.glDeleteVertexArrays(1, &self.reticle_vao);
            if (self.loupe_prog != 0) gl.glDeleteProgram(self.loupe_prog);
            if (self.loupe_vao != 0) gl.glDeleteVertexArrays(1, &self.loupe_vao);
        }
        self.glyph_prog = 0;
        self.glyph_vao = 0;
        self.glyph_gl_gen = 0;
        self.graph_prog = 0;
        self.graph_vao = 0;
        self.graph_tex = 0;
        self.graph_gl_gen = 0;
        self.graph_tex_dirty = true;
        self.reticle_prog = 0;
        self.reticle_vao = 0;
        self.reticle_gl_gen = 0;
        self.loupe_prog = 0;
        self.loupe_vao = 0;
        self.loupe_gl_gen = 0;
        self.loupe_scene_tex = 0;
        self.loupe_final_tex = 0;
    }

    pub fn beginLayout(self: *StudioPasses, project_dir: []const u8, states: []const stage_mod.UiState, sources_hash: u64) void {
        self.graph_row_count = 0;
        self.pending_project_dir = project_dir;
        self.pending_states = states;
        self.pending_sources_hash = sources_hash;
    }

    /// Quantizes `values` (0..1) into a reusable row of the 96x32 GL_R8 graph texture.
    /// Sets `graph_tex_dirty` only when a byte actually changed.
    pub fn allocGraphRow(self: *StudioPasses, values: []const f32) u16 {
        const row: u16 = if (self.graph_row_count < MAX_GRAPH_ROWS) blk: {
            const r = self.graph_row_count;
            self.graph_row_count += 1;
            break :blk r;
        } else @intCast(MAX_GRAPH_ROWS - 1);

        var dst = &self.graph_rows[row];
        var changed = false;
        if (values.len == GRAPH_BINS) {
            for (values, 0..) |v, i| {
                const q: u8 = @intFromFloat(@round(std.math.clamp(v, 0.0, 1.0) * 255.0));
                if (dst[i] != q) {
                    dst[i] = q;
                    changed = true;
                }
            }
        } else if (values.len == 0) {
            for (dst) |*b| {
                if (b.* != 0) {
                    b.* = 0;
                    changed = true;
                }
            }
        } else {
            const max_src: f32 = @floatFromInt(values.len - 1);
            for (0..GRAPH_BINS) |i| {
                const frac = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(GRAPH_BINS - 1));
                const si: usize = @min(values.len - 1, @as(usize, @intFromFloat(@round(frac * max_src))));
                const q: u8 = @intFromFloat(@round(std.math.clamp(values[si], 0.0, 1.0) * 255.0));
                if (dst[i] != q) {
                    dst[i] = q;
                    changed = true;
                }
            }
        }
        if (changed) self.graph_tex_dirty = true;
        return row;
    }

    pub fn thumbKey(buf: []u8, index: usize) []const u8 {
        return std.fmt.bufPrint(buf, "dolly/thumb/{d}", .{index}) catch "";
    }

    pub fn hasThumb(self: *const StudioPasses, index: usize) bool {
        if (index >= MAX_THUMBS) return false;
        return self.thumb_ready[index];
    }

    /// Computes a fast fingerprint of `sources_hash` + current `states[].source` paths so
    /// undo/redo immediately updates thumbnails even before `flushSave` refreshes file mtimes.
    pub fn thumbFingerprint(states: []const stage_mod.UiState, sources_hash: u64) u64 {
        var h = std.hash.Wyhash.init(0xD011_7B01);
        h.update(std.mem.asBytes(&sources_hash));
        const count = @min(states.len, MAX_THUMBS);
        for (states[0..count]) |st| {
            h.update(st.source);
            h.update(&.{0});
        }
        return h.final();
    }

    /// Uploads compact RGBA8 filmstrip thumbnails into Kiln's `TextureCache` using
    /// `uploadRgbaSubRect`, ONLY when the thumbnail fingerprint changes (or an entry was LRU-evicted)
    /// so retained replay stays valid on steady frames.
    pub fn syncThumbnails(
        self: *StudioPasses,
        textures: *textures_mod.TextureCache,
        project_dir: []const u8,
        states: []const stage_mod.UiState,
        sources_hash: u64,
    ) void {
        const fp = thumbFingerprint(states, sources_hash);
        if (self.thumb_sources_hash == fp and fp != 0) {
            // Re-verify none of our active thumbnail slots were LRU-evicted from TextureCache.
            var all_present = true;
            var kbuf: [32]u8 = undefined;
            for (0..MAX_THUMBS) |i| {
                if (self.thumb_ready[i] and textures.lookup(thumbKey(&kbuf, i)) == null) {
                    all_present = false;
                    break;
                }
            }
            if (all_present) return;
        }

        // Local guard (https://github.com/0xBreadguy/kiln/issues/30): Kiln's TextureCache.uploadRgbaSubRect
        // unconditionally calls glTexStorage2D on macOS OpenGL 4.1 Core.
        if (comptime builtin.target.os.tag == .macos) {
            self.thumb_ready = @splat(false);
            self.thumb_sources_hash = fp;
            return;
        }

        const count = @min(states.len, MAX_THUMBS);
        var key_buf: [32]u8 = undefined;
        for (0..MAX_THUMBS) |i| {
            const key = thumbKey(&key_buf, i);
            if (i >= count) {
                if (self.thumb_ready[i]) {
                    textures.remove(key, true);
                    self.thumb_ready[i] = false;
                }
                continue;
            }
            const src_rel = states[i].source;
            if (video_source.isVideoPath(src_rel)) {
                if (self.thumb_ready[i]) {
                    textures.remove(key, true);
                    self.thumb_ready[i] = false;
                }
                continue;
            }
            const full_path = std.Io.Dir.path.join(self.allocator, &.{ project_dir, src_rel }) catch {
                self.thumb_ready[i] = false;
                continue;
            };
            defer self.allocator.free(full_path);

            var img = png_io.loadPng(self.allocator, full_path) catch {
                self.thumb_ready[i] = false;
                continue;
            };
            defer img.deinit(self.allocator);

            const uploaded = self.uploadThumbRgba(textures, key, &img);
            self.thumb_ready[i] = uploaded;
        }
        self.thumb_sources_hash = fp;
    }

    fn uploadThumbRgba(self: *StudioPasses, textures: *textures_mod.TextureCache, key: []const u8, img: *const png_io.ImageRgba) bool {
        if (img.width == 0 or img.height == 0 or img.width > 8192 or img.height > 8192) return false;
        const sw: i32 = @intCast(img.width);
        const sh: i32 = @intCast(img.height);

        // Center-crop to 16:9 when wider/taller so the filmstrip tile fills cleanly without distortion.
        var crop_w: i32 = sw;
        var crop_h: i32 = sh;
        if (sw * 9 > sh * 16) {
            crop_w = @max(1, @divTrunc(sh * 16, 9));
        } else if (sh * 16 > sw * 9) {
            crop_h = @max(1, @divTrunc(sw * 9, 16));
        }
        const crop_x = @divTrunc(sw - crop_w, 2);
        const crop_y = @divTrunc(sh - crop_h, 2);

        // Small images upload directly via uploadRgbaSubRect with zero staging copy.
        if (crop_w <= 256 and crop_h <= 144) {
            _ = textures.uploadRgbaSubRect(
                key,
                sw,
                sh,
                .{ .x = crop_x, .y = crop_y, .w = crop_w, .h = crop_h },
                img.pixels,
                .{ .mipmaps = true },
            ) catch return false;
            return true;
        }

        // Larger UI frames downsample to 160x90 RGBA8 studio chrome thumbnails so VRAM stays tiny.
        const tw: i32 = 160;
        const th: i32 = 90;
        const dst = self.allocator.alloc(u8, @as(usize, @intCast(tw)) * @as(usize, @intCast(th)) * 4) catch return false;
        defer self.allocator.free(dst);

        const src_w_u: usize = @intCast(img.width);
        for (0..@intCast(th)) |dy| {
            const sy0: usize = @intCast(crop_y + @divTrunc(@as(i32, @intCast(dy)) * crop_h, th));
            const sy1: usize = @max(sy0 + 1, @as(usize, @intCast(crop_y + @divTrunc(@as(i32, @intCast(dy + 1)) * crop_h, th))));
            const sy_mid = @min(@as(usize, img.height) - 1, (sy0 + sy1) / 2);
            const sy_lo = @min(@as(usize, img.height) - 1, sy0);
            for (0..@intCast(tw)) |dx| {
                const sx0: usize = @intCast(crop_x + @divTrunc(@as(i32, @intCast(dx)) * crop_w, tw));
                const sx1: usize = @max(sx0 + 1, @as(usize, @intCast(crop_x + @divTrunc(@as(i32, @intCast(dx + 1)) * crop_w, tw))));
                const sx_mid = @min(src_w_u - 1, (sx0 + sx1) / 2);
                const sx_lo = @min(src_w_u - 1, sx0);

                // 2x2 box sample inside the target pixel footprint for clean downscaling.
                const p00 = (sy_lo * src_w_u + sx_lo) * 4;
                const p10 = (sy_lo * src_w_u + sx_mid) * 4;
                const p01 = (sy_mid * src_w_u + sx_lo) * 4;
                const p11 = (sy_mid * src_w_u + sx_mid) * 4;
                const out_off = (dy * @as(usize, @intCast(tw)) + dx) * 4;
                inline for (0..4) |c| {
                    const sum: u32 = @as(u32, img.pixels[p00 + c]) +
                        @as(u32, img.pixels[p10 + c]) +
                        @as(u32, img.pixels[p01 + c]) +
                        @as(u32, img.pixels[p11 + c]);
                    dst[out_off + c] = @intCast((sum + 2) >> 2);
                }
            }
        }
        _ = textures.uploadRgbaSubRect(
            key,
            tw,
            th,
            .{ .x = 0, .y = 0, .w = tw, .h = th },
            dst,
            .{ .mipmaps = true },
        ) catch return false;
        return true;
    }

    // -----------------------------------------------------------------------
    // CustomPass callbacks
    // -----------------------------------------------------------------------

    fn emitThumbSync(
        raw: *anyopaque,
        r: *renderer_mod.Renderer,
        _: viewport_mod.LogicalRect,
        _: u32,
        _: ?*const anyopaque,
        _: *const pass_mod.PassFrame,
    ) void {
        const self: *StudioPasses = @ptrCast(@alignCast(raw));
        self.syncThumbnails(&r.textures, self.pending_project_dir, self.pending_states, self.pending_sources_hash);
    }

    fn emitGlyph(
        raw: *anyopaque,
        r: *renderer_mod.Renderer,
        box: viewport_mod.LogicalRect,
        _: u32,
        data: ?*const anyopaque,
        frame: *const pass_mod.PassFrame,
    ) void {
        const self: *StudioPasses = @ptrCast(@alignCast(raw));
        const p: *const GlyphPayload = @ptrCast(@alignCast(data orelse return));
        const inst = GlyphInstance{
            .rect = .{ box.x, box.y, box.w, box.h },
            .color = p.color,
            .params = .{ @floatFromInt(@backingInt(p.kind)), p.stroke_px, frame.dpr, 0.0 },
        };
        const pad_box = viewport_mod.LogicalRect{
            .x = box.x - 1.5,
            .y = box.y - 1.5,
            .w = box.w + 3.0,
            .h = box.h + 3.0,
        };
        r.queuePassInstance(&self.glyph_pass, pad_box, std.mem.asBytes(&inst));
    }

    fn drawGlyphs(raw: *anyopaque, run: pass_mod.PassRun, frame: *const pass_mod.PassFrame) void {
        const self: *StudioPasses = @ptrCast(@alignCast(raw));
        if (self.glyph_gl_gen != frame.gl_generation) {
            self.glyph_prog = 0;
            self.glyph_vao = 0;
            self.glyph_gl_gen = frame.gl_generation;
        }
        if (self.glyph_prog == 0) {
            self.glyph_prog = frame.program_cache.link(GLYPH_VERT_SRC, GLYPH_FRAG_SRC) catch return;
            self.glyph_loc_res = gl.glGetUniformLocation(self.glyph_prog, "uVirtualRes");
            gl.glGenVertexArrays(1, &self.glyph_vao);
        }

        gl.glUseProgram(self.glyph_prog);
        gl.glUniform2f(self.glyph_loc_res, frame.logical_w, frame.logical_h);
        gl.glBindVertexArray(self.glyph_vao);
        gl.glBindBuffer(gl.GL_ARRAY_BUFFER, run.vbo);
        const stride: gl.GLsizei = @sizeOf(GlyphInstance);
        inline for (.{ "rect", "color", "params" }, 0..) |field, loc| {
            gl.glEnableVertexAttribArray(loc);
            gl.glVertexAttribPointer(
                loc,
                4,
                gl.GL_FLOAT,
                gl.GL_FALSE,
                stride,
                @ptrFromInt(run.byte_offset + @offsetOf(GlyphInstance, field)),
            );
            gl.glVertexAttribDivisor(loc, 1);
        }
        gl.glDrawArraysInstanced(gl.GL_TRIANGLES, 0, 6, @intCast(run.instance_count));
    }

    fn emitGraph(
        raw: *anyopaque,
        r: *renderer_mod.Renderer,
        box: viewport_mod.LogicalRect,
        _: u32,
        data: ?*const anyopaque,
        frame: *const pass_mod.PassFrame,
    ) void {
        const self: *StudioPasses = @ptrCast(@alignCast(raw));
        const p: *const GraphPayload = @ptrCast(@alignCast(data orelse return));
        const row_v = (@as(f32, @floatFromInt(p.row)) + 0.5) / @as(f32, @floatFromInt(MAX_GRAPH_ROWS));
        const inst = GraphInstance{
            .rect = .{ box.x, box.y, box.w, box.h },
            .color = p.color,
            .params = .{ row_v, @floatFromInt(@backingInt(p.mode)), @floatFromInt(GRAPH_BINS), frame.dpr },
        };
        r.queuePassInstance(&self.graph_pass, box, std.mem.asBytes(&inst));
    }

    fn drawGraphs(raw: *anyopaque, run: pass_mod.PassRun, frame: *const pass_mod.PassFrame) void {
        const self: *StudioPasses = @ptrCast(@alignCast(raw));
        if (self.graph_gl_gen != frame.gl_generation) {
            self.graph_prog = 0;
            self.graph_vao = 0;
            self.graph_tex = 0;
            self.graph_tex_dirty = true;
            self.graph_gl_gen = frame.gl_generation;
        }
        if (self.graph_prog == 0) {
            self.graph_prog = frame.program_cache.link(GRAPH_VERT_SRC, GRAPH_FRAG_SRC) catch return;
            self.graph_loc_res = gl.glGetUniformLocation(self.graph_prog, "uVirtualRes");
            self.graph_loc_data = gl.glGetUniformLocation(self.graph_prog, "uData");
            gl.glGenVertexArrays(1, &self.graph_vao);
        }
        if (self.graph_tex == 0) {
            gl.glGenTextures(1, &self.graph_tex);
            gl.glActiveTexture(gl.GL_TEXTURE0);
            gl.glBindTexture(gl.GL_TEXTURE_2D, self.graph_tex);
            gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MIN_FILTER, gl.GL_NEAREST);
            gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_MAG_FILTER, gl.GL_NEAREST);
            gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_WRAP_S, gl.GL_CLAMP_TO_EDGE);
            gl.glTexParameteri(gl.GL_TEXTURE_2D, gl.GL_TEXTURE_WRAP_T, gl.GL_CLAMP_TO_EDGE);
            gl.glPixelStorei(gl.GL_UNPACK_ALIGNMENT, 1);
            // Mutable glTexImage2D (not glTexStorage2D) keeps GLES 3.0 and macOS GL 4.1 Core portable.
            gl.glTexImage2D(
                gl.GL_TEXTURE_2D,
                0,
                gl.GL_R8,
                @intCast(GRAPH_BINS),
                @intCast(MAX_GRAPH_ROWS),
                0,
                gl.GL_RED,
                gl.GL_UNSIGNED_BYTE,
                &self.graph_rows,
            );
            gl.glPixelStorei(gl.GL_UNPACK_ALIGNMENT, 4);
            self.graph_tex_dirty = false;
        } else {
            gl.glActiveTexture(gl.GL_TEXTURE0);
            gl.glBindTexture(gl.GL_TEXTURE_2D, self.graph_tex);
            if (self.graph_tex_dirty and !frame.replay) {
                gl.glPixelStorei(gl.GL_UNPACK_ALIGNMENT, 1);
                gl.glTexSubImage2D(
                    gl.GL_TEXTURE_2D,
                    0,
                    0,
                    0,
                    @intCast(GRAPH_BINS),
                    @intCast(MAX_GRAPH_ROWS),
                    gl.GL_RED,
                    gl.GL_UNSIGNED_BYTE,
                    &self.graph_rows,
                );
                gl.glPixelStorei(gl.GL_UNPACK_ALIGNMENT, 4);
                self.graph_tex_dirty = false;
            }
        }

        gl.glUseProgram(self.graph_prog);
        gl.glUniform2f(self.graph_loc_res, frame.logical_w, frame.logical_h);
        gl.glUniform1i(self.graph_loc_data, 0);
        gl.glBindVertexArray(self.graph_vao);
        gl.glBindBuffer(gl.GL_ARRAY_BUFFER, run.vbo);
        const stride: gl.GLsizei = @sizeOf(GraphInstance);
        inline for (.{ "rect", "color", "params" }, 0..) |field, loc| {
            gl.glEnableVertexAttribArray(loc);
            gl.glVertexAttribPointer(
                loc,
                4,
                gl.GL_FLOAT,
                gl.GL_FALSE,
                stride,
                @ptrFromInt(run.byte_offset + @offsetOf(GraphInstance, field)),
            );
            gl.glVertexAttribDivisor(loc, 1);
        }
        gl.glDrawArraysInstanced(gl.GL_TRIANGLES, 0, 6, @intCast(run.instance_count));
    }

    fn emitReticle(
        raw: *anyopaque,
        r: *renderer_mod.Renderer,
        box: viewport_mod.LogicalRect,
        _: u32,
        data: ?*const anyopaque,
        frame: *const pass_mod.PassFrame,
    ) void {
        const self: *StudioPasses = @ptrCast(@alignCast(raw));
        const p: *const ReticlePayload = @ptrCast(@alignCast(data orelse return));
        const inst = ReticleInstance{
            .rect = .{ box.x, box.y, box.w, box.h },
            .color = p.color,
            .params = .{ p.alpha, p.pulse, frame.dpr, 0.0 },
        };
        r.queuePassInstance(&self.reticle_pass, box, std.mem.asBytes(&inst));
    }

    fn drawReticle(raw: *anyopaque, run: pass_mod.PassRun, frame: *const pass_mod.PassFrame) void {
        const self: *StudioPasses = @ptrCast(@alignCast(raw));
        if (self.reticle_gl_gen != frame.gl_generation) {
            self.reticle_prog = 0;
            self.reticle_vao = 0;
            self.reticle_gl_gen = frame.gl_generation;
        }
        if (self.reticle_prog == 0) {
            self.reticle_prog = frame.program_cache.link(RETICLE_VERT_SRC, RETICLE_FRAG_SRC) catch return;
            self.reticle_loc_res = gl.glGetUniformLocation(self.reticle_prog, "uVirtualRes");
            gl.glGenVertexArrays(1, &self.reticle_vao);
        }

        gl.glUseProgram(self.reticle_prog);
        gl.glUniform2f(self.reticle_loc_res, frame.logical_w, frame.logical_h);
        gl.glBindVertexArray(self.reticle_vao);
        gl.glBindBuffer(gl.GL_ARRAY_BUFFER, run.vbo);
        const stride: gl.GLsizei = @sizeOf(ReticleInstance);
        inline for (.{ "rect", "color", "params" }, 0..) |field, loc| {
            gl.glEnableVertexAttribArray(loc);
            gl.glVertexAttribPointer(
                loc,
                4,
                gl.GL_FLOAT,
                gl.GL_FALSE,
                stride,
                @ptrFromInt(run.byte_offset + @offsetOf(ReticleInstance, field)),
            );
            gl.glVertexAttribDivisor(loc, 1);
        }
        gl.glDrawArraysInstanced(gl.GL_TRIANGLES, 0, 6, @intCast(run.instance_count));
    }

    fn emitLoupe(
        raw: *anyopaque,
        r: *renderer_mod.Renderer,
        box: viewport_mod.LogicalRect,
        _: u32,
        data: ?*const anyopaque,
        frame: *const pass_mod.PassFrame,
    ) void {
        const self: *StudioPasses = @ptrCast(@alignCast(raw));
        const p: *const LoupePayload = @ptrCast(@alignCast(data orelse return));
        self.loupe_pipeline = p.pipeline;
        self.loupe_pipeline_ready = p.pipeline_ready;
        self.loupe_scene_tex = p.scene_tex;
        self.loupe_final_tex = p.final_tex;
        self.loupe_tex_size = p.tex_size;
        const inst = LoupeInstance{
            .rect = .{ box.x, box.y, box.w, box.h },
            .sample = .{ p.sample_uv[0], p.sample_uv[1], p.tex_size[0], p.tex_size[1] },
            .params = .{ p.zoom, p.coc_px, p.subpixel_vis, frame.dpr },
        };
        const pad_box = viewport_mod.LogicalRect{
            .x = box.x - 10.0,
            .y = box.y - 10.0,
            .w = box.w + 20.0,
            .h = box.h + 20.0,
        };
        r.queuePassInstance(&self.loupe_pass, pad_box, std.mem.asBytes(&inst));
    }

    fn drawLoupe(raw: *anyopaque, run: pass_mod.PassRun, frame: *const pass_mod.PassFrame) void {
        const self: *StudioPasses = @ptrCast(@alignCast(raw));
        if (self.loupe_gl_gen != frame.gl_generation) {
            self.loupe_prog = 0;
            self.loupe_vao = 0;
            self.loupe_gl_gen = frame.gl_generation;
        }
        if (self.loupe_prog == 0) {
            self.loupe_prog = frame.program_cache.link(LOUPE_VERT_SRC, LOUPE_FRAG_SRC) catch return;
            self.loupe_loc_res = gl.glGetUniformLocation(self.loupe_prog, "uVirtualRes");
            self.loupe_loc_scene = gl.glGetUniformLocation(self.loupe_prog, "uSceneTex");
            self.loupe_loc_final = gl.glGetUniformLocation(self.loupe_prog, "uFinalTex");
            self.loupe_loc_tex_size = gl.glGetUniformLocation(self.loupe_prog, "uTexSize");
            self.loupe_loc_has_scene = gl.glGetUniformLocation(self.loupe_prog, "uHasScene");
            self.loupe_loc_has_final = gl.glGetUniformLocation(self.loupe_prog, "uHasFinal");
            self.loupe_loc_overscan = gl.glGetUniformLocation(self.loupe_prog, "uOverscanPx");
            gl.glGenVertexArrays(1, &self.loupe_vao);
        }

        // Resolve live post-`prepare()` texture IDs and dimensions so resizes never sample stale FBOs.
        var scene_tex = self.loupe_scene_tex;
        var final_tex = self.loupe_final_tex;
        var tex_w = self.loupe_tex_size[0];
        var tex_h = self.loupe_tex_size[1];
        var overscan_px: f32 = 0.0;
        if (self.loupe_pipeline) |pipe| {
            const ready = if (self.loupe_pipeline_ready) |r| r.* else true;
            if (ready) {
                scene_tex = pipe.scene_tex;
                final_tex = pipe.final_tex;
                if (pipe.width > 0 and pipe.height > 0) {
                    tex_w = @floatFromInt(pipe.width);
                    tex_h = @floatFromInt(pipe.height);
                }
                overscan_px = @floatFromInt(pipe.overscan_px);
            } else {
                scene_tex = 0;
                final_tex = 0;
            }
        }

        gl.glActiveTexture(gl.GL_TEXTURE0);
        gl.glBindTexture(gl.GL_TEXTURE_2D, scene_tex);
        gl.glActiveTexture(gl.GL_TEXTURE1);
        gl.glBindTexture(gl.GL_TEXTURE_2D, final_tex);

        gl.glUseProgram(self.loupe_prog);
        gl.glUniform2f(self.loupe_loc_res, frame.logical_w, frame.logical_h);
        gl.glUniform1i(self.loupe_loc_scene, 0);
        gl.glUniform1i(self.loupe_loc_final, 1);
        gl.glUniform2f(self.loupe_loc_tex_size, tex_w, tex_h);
        gl.glUniform1f(self.loupe_loc_has_scene, if (scene_tex != 0) 1.0 else 0.0);
        gl.glUniform1f(self.loupe_loc_has_final, if (final_tex != 0) 1.0 else 0.0);
        gl.glUniform1f(self.loupe_loc_overscan, overscan_px);

        gl.glBindVertexArray(self.loupe_vao);
        gl.glBindBuffer(gl.GL_ARRAY_BUFFER, run.vbo);
        const stride: gl.GLsizei = @sizeOf(LoupeInstance);
        inline for (.{ "rect", "sample", "params" }, 0..) |field, loc| {
            gl.glEnableVertexAttribArray(loc);
            gl.glVertexAttribPointer(
                loc,
                4,
                gl.GL_FLOAT,
                gl.GL_FALSE,
                stride,
                @ptrFromInt(run.byte_offset + @offsetOf(LoupeInstance, field)),
            );
            gl.glVertexAttribDivisor(loc, 1);
        }
        gl.glDrawArraysInstanced(gl.GL_TRIANGLES, 0, 6, @intCast(run.instance_count));
        gl.glActiveTexture(gl.GL_TEXTURE0);
    }
};
