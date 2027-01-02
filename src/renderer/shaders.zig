const std = @import("std");
const gl_mod = @import("gl.zig");
const gl = gl_mod.c;

/// Target-appropriate GLSL header: Desktop OpenGL 4.1 Core on macOS, GLSL ES 3.00 on Linux/GLES.
pub const GLSL_HEADER = if (gl_mod.is_macos)
    "#version 410 core\n"
else
    "#version 300 es\nprecision highp float;\nprecision highp int;\n";

pub const FULLSCREEN_VERT = GLSL_HEADER ++
    \\out vec2 vUv;
    \\void main() {
    \\    vec2 pos = vec2((gl_VertexID == 1) ? 3.0 : -1.0, (gl_VertexID == 2) ? 3.0 : -1.0);
    \\    vUv = pos * 0.5 + 0.5;
    \\    gl_Position = vec4(pos, 0.0, 1.0);
    \\}
;

/// Opt-in lighting shared by `BG_FRAG_FX` and `WINDOW_FRAG_FX`: analytic panel shadows (#46) and the
/// screen-lit cyclorama (#48). Both shaders light the wall through `fxLightWall`, so the backdrop
/// drawn by Pass 1a and the one `evalBackdrop` puts behind antialiased panel edges can't drift apart.
/// The plain programs never contain this code, which keeps older stages byte-identical.
const SCENE_FX_GLSL =
    \\const int FX_MAX_CASTERS = 8;     // stage.MAX_SHADOW_CASTERS
    \\const float FX_SHADOW_DEPTH = 0.62;
    \\uniform int uCasterCount;
    \\uniform vec4 uCasterCenter[FX_MAX_CASTERS]; // world centre, opacity
    \\uniform vec4 uCasterX[FX_MAX_CASTERS];      // world +X axis, half width
    \\uniform vec4 uCasterY[FX_MAX_CASTERS];      // world +Y axis, half height
    \\uniform vec4 uCasterN[FX_MAX_CASTERS];      // world normal, corner radius
    \\uniform vec3 uShadowLightPos;
    \\uniform float uShadowLightRadius;
    \\
    \\uniform sampler2D uBounceCurr;
    \\uniform sampler2D uBounceNext;
    \\uniform float uBounceMix;
    \\uniform float uScreenBounce;      // includes the panel's opacity and exposure; 0 = off
    \\uniform vec2 uBounceLod;          // mip of each texture where the crop is about 8 texels wide
    \\uniform vec4 uBounceUvRect;
    \\uniform vec2 uBounceInset;        // half a texel of that mip in panel uv
    \\uniform int uBounceUseAlpha;
    \\uniform vec3 uBounceCenter;
    \\uniform vec4 uBounceX;            // world +X axis, half width
    \\uniform vec4 uBounceY;            // world +Y axis, half height
    \\uniform vec3 uBounceN;
    \\
    \\float fxRoundedBox(vec2 p, vec2 b, float r) {
    \\    vec2 q = abs(p) - b + vec2(r);
    \\    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
    \\}
    \\
    \\// Light reaching world point P from the primary light, 1.0 = unshadowed. `self` is the
    \\// receiver's own caster slot (-1 = none).
    \\float fxShadow(vec3 P, int self) {
    \\    vec3 toLight = uShadowLightPos - P;
    \\    float lightDist = length(toLight);
    \\    float vis = 1.0;
    \\    for (int i = 0; i < FX_MAX_CASTERS; ++i) {
    \\        if (i >= uCasterCount) break;
    \\        if (i == self) continue;
    \\        vec3 N = uCasterN[i].xyz;
    \\        vec3 rel = uCasterCenter[i].xyz - P;
    \\        float denom = dot(toLight, N);
    \\        if (abs(denom) < 1e-5) continue;
    \\        float s = dot(rel, N) / denom;             // 0 at the receiver, 1 at the light
    \\        float gap = s * lightDist;
    \\        if (gap <= 0.0005 || s >= 1.0) continue;
    \\        vec3 onPlane = toLight * s - rel;
    \\        vec2 p = vec2(dot(onPlane, uCasterX[i].xyz), dot(onPlane, uCasterY[i].xyz));
    \\        vec2 halfSize = vec2(uCasterX[i].w, uCasterY[i].w);
    \\        // Seen from P, the area light covers a disc of this radius on the caster's plane, so the
    \\        // penumbra is crisp at contact and widens in proportion to the gap.
    \\        float pen = max(uShadowLightRadius * s, 0.0008);
    \\        // Blur rounds corners too; without this the box distance leaves a mitred crease in them.
    \\        float corner = min(max(uCasterN[i].w, pen), min(halfSize.x, halfSize.y));
    \\        float cover = 1.0 - smoothstep(-pen, pen, fxRoundedBox(p, halfSize, corner));
    \\        // A card smaller than that disc can only hide part of the light.
    \\        cover *= min(1.0, halfSize.x / pen) * min(1.0, halfSize.y / pen);
    \\        // Contact shadows are deepest: studio fill reaches in as the card lifts away.
    \\        float depth = mix(0.72, 1.0, exp(-gap / 0.12));
    \\        vis *= 1.0 - cover * depth * uCasterCenter[i].w;
    \\    }
    \\    return mix(1.0 - FX_SHADOW_DEPTH, 1.0, vis);
    \\}
    \\
    \\// Glow of the primary panel's own picture on the wall point `hit`.
    \\vec3 fxBounce(vec3 hit) {
    \\    vec3 rel = hit - uBounceCenter;
    \\    vec2 p = vec2(dot(rel, uBounceX.xyz), dot(rel, uBounceY.xyz));
    \\    vec2 halfSize = vec2(uBounceX.w, uBounceY.w);
    \\    vec2 uv = vec2(0.5) + vec2(p.x, -p.y) / (2.0 * halfSize);
    \\    // Inset, so a cropped panel doesn't glow with the colors around its crop.
    \\    vec2 wallUv = mix(uBounceUvRect.xy, uBounceUvRect.zw, clamp(uv, uBounceInset, vec2(1.0) - uBounceInset));
    \\    vec4 c0 = textureLod(uBounceCurr, wallUv, uBounceLod.x);
    \\    vec4 c1 = (uBounceMix > 0.001) ? textureLod(uBounceNext, wallUv, uBounceLod.y) : c0;
    \\    if (uBounceUseAlpha != 0) { c0.rgb *= c0.a; c1.rgb *= c1.a; }
    \\    // The same light spreads wider, and so thinner, the further the panel is from the wall.
    \\    vec2 reach = halfSize + vec2(0.10 + abs(dot(rel, uBounceN)));
    \\    vec2 q = p / reach;
    \\    float falloff = exp(-dot(q, q)) * (halfSize.x * halfSize.y) / (reach.x * reach.y);
    \\    return mix(c0.rgb, c1.rgb, uBounceMix) * (0.40 * uScreenBounce * falloff);
    \\}
    \\
    \\vec3 fxLightWall(vec3 col, vec3 hit) {
    \\    if (uCasterCount > 0) col *= fxShadow(hit, -1);
    \\    if (uScreenBounce > 0.0) col += fxBounce(hit);
    \\    return col;
    \\}
    \\
;

const BG_FRAG_BODY =
    \\in vec2 vUv;
    \\
    \\uniform int uBgMode;          // 0=void, 1=cyclorama, 2=transparent
    \\uniform vec3 uBgColor;
    \\uniform vec3 uCycInner;
    \\uniform vec3 uCycOuter;
    \\uniform float uAspect;
    \\uniform float uHalfTanY;
    \\uniform vec3 uCamPos;
    \\uniform vec3 uCamRight;
    \\uniform vec3 uCamUp;
    \\uniform vec3 uCamFwd;
    \\uniform vec2 uPlaneSize;
    \\uniform float uCornerRadiusM;
    \\uniform vec3 uLightPoolPos;
    \\uniform int uShowShadow;
    \\
    \\layout(location = 0) out vec4 outScene;
    \\layout(location = 1) out vec4 outCoverage;
    \\layout(location = 2) out vec4 outGather;
    \\
    \\const float WALL_Z = -0.35;
    \\
    \\float sdRoundedBox(vec2 p, vec2 b, float r) {
    \\    vec2 q = abs(p) - b + vec2(r);
    \\    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
    \\}
    \\
    \\void main() {
    \\    if (uBgMode == 2) {
    \\        outScene = vec4(0.0, 0.0, 0.0, 100.0);
    \\        outGather = vec4(0.0);
    \\        outCoverage = vec4(0.0);
    \\        return;
    \\    }
    \\    vec2 ndc = vUv * 2.0 - 1.0;
    \\    vec3 rd = normalize(uCamFwd + uCamRight * (ndc.x * uHalfTanY * uAspect) + uCamUp * (ndc.y * uHalfTanY));
    \\
    \\    vec3 col = (uBgMode == 0) ? uBgColor : uCycOuter;
    \\    float wallDepth = 20.0;
    \\    if (rd.z < -1e-4) {
    \\        float t = (WALL_Z - uCamPos.z) / rd.z;
    \\        if (t > 0.05) {
    \\            vec3 hit = uCamPos + rd * t;
    \\            wallDepth = max(0.05, dot(hit - uCamPos, uCamFwd));
    \\            if (uBgMode == 1) {
    \\                // World-space studio cyclorama + 3D parallax soft drop shadow behind the glass plane
    \\                float wallRad = length(hit.xy - vec2(0.0, 0.08));
    \\                col = mix(uCycInner, uCycOuter, smoothstep(0.0, 1.85, wallRad));
    \\                if (uShowShadow != 0) {
    \\                    vec2 shadowOff = vec2(-uLightPoolPos.x * 0.07, -0.055 - uLightPoolPos.y * 0.05);
    \\                    float sd = sdRoundedBox(hit.xy - shadowOff, 0.5 * uPlaneSize, uCornerRadiusM);
    \\                    float shadow = 1.0 - smoothstep(-0.08, 0.24, sd);
    \\                    col *= (1.0 - 0.62 * shadow);
    \\                }
    \\#if SCENE_FX
    \\                col = fxLightWall(col, hit);
    \\#endif
    \\            }
    \\        }
    \\    }
    \\    outScene = vec4(col, wallDepth);
    \\    outGather = vec4(col, 1.0);
    \\    outCoverage = vec4(0.0);
    \\}
;

pub const BG_FRAG = GLSL_HEADER ++ "#define SCENE_FX 0\n" ++ BG_FRAG_BODY;
/// `BG_FRAG` with panel shadows and screen bounce on the cyclorama.
pub const BG_FRAG_FX = GLSL_HEADER ++ "#define SCENE_FX 1\n" ++ SCENE_FX_GLSL ++ BG_FRAG_BODY;

const WINDOW_VERT_BODY =
    \\layout(location = 0) in vec2 aPos; // Inflated [-0.515 .. +0.515] so straight edges get full AA ramp
    \\layout(location = 1) in vec2 aUv;  // [-0.015 .. +1.015], v=0 top
    \\uniform vec2 uPlaneSize;           // world width, height in meters
    \\#if WINDOW_MULTI
    \\uniform mat4 uModel;               // rigid local-to-world transform (identity for legacy plane)
    \\uniform mat4 uModelView;           // precomposed f32 (view * model), shared with CPU frustum clipper
    \\#else
    \\uniform mat4 uView;
    \\#endif
    \\uniform mat4 uProj;
    \\out vec2 vUv;
    \\out vec3 vWorldPos;
    \\out float vViewDepth;
    \\void main() {
    \\#if WINDOW_MULTI
    \\    vec4 localPos = vec4(aPos.x * uPlaneSize.x, aPos.y * uPlaneSize.y, 0.0, 1.0);
    \\    vec4 viewPos = uModelView * localPos;
    \\    vWorldPos = (uModel * localPos).xyz;
    \\#else
    \\    vec3 worldPos = vec3(aPos.x * uPlaneSize.x, aPos.y * uPlaneSize.y, 0.0);
    \\    vec4 viewPos = uView * vec4(worldPos, 1.0);
    \\    vWorldPos = worldPos;
    \\#endif
    \\    vUv = aUv;
    \\    vViewDepth = -viewPos.z;
    \\    gl_Position = uProj * viewPos;
    \\}
;

pub const WINDOW_VERT = GLSL_HEADER ++ "#define WINDOW_MULTI 0\n" ++ WINDOW_VERT_BODY;
pub const WINDOW_VERT_MULTI = GLSL_HEADER ++ "#define WINDOW_MULTI 1\n" ++ WINDOW_VERT_BODY;

const WINDOW_FRAG_BODY =
    \\in vec2 vUv;
    \\in vec3 vWorldPos;
    \\in float vViewDepth;
    \\
    \\uniform sampler2D uFrameCurr;     // GL_SRGB8_ALPHA8 -> hardware linear filtering!
    \\uniform sampler2D uFrameNext;
    \\uniform float uTransitionMix;
    \\#if WINDOW_MULTI
    \\uniform sampler2D uMaskTex;       // Optional linear GL_R8 cutout mask
    \\uniform int uUseTextureAlpha;     // 0=opaque, 1=texture_alpha
    \\uniform int uHasMask;             // 0=none, 1=multiply coverage by uMaskTex.r
    \\uniform vec4 uUvRect;             // Source crop (u0, v0, u1, v1); (0, 0, 1, 1) = whole texture
    \\uniform vec2 uUvInset;            // Half a source texel in panel uv when cropped, else 0
    \\uniform float uOpacity;
    \\uniform float uObjExposureEv;     // Panel exposure in stops
    \\uniform int uPass;                // 0=single-object legacy, 1=multi interior depth, 2=multi over color, 3=multi edge depth
    \\uniform int uShowShadow;
    \\uniform vec3 uPlaneNormal;        // world-space plane normal (unit vector)
    \\#endif
    \\#if SCENE_FX
    \\const int FX_MAX_LIGHTS = 4;      // stage.MAX_STUDIO_LIGHTS
    \\uniform int uCasterSelf;          // this panel's own caster slot, or -1
    \\uniform int uLightCount;          // 1..4
    \\uniform vec4 uLightPos[FX_MAX_LIGHTS];    // world position, intensity
    \\uniform vec4 uLightShape[FX_MAX_LIGHTS];  // spread.xy, cos(roll), sin(roll)
    \\uniform vec3 uLightColor[FX_MAX_LIGHTS];
    \\#endif
    \\#if SLAB
    \\uniform mat4 uModel;              // rigid panel (or edge facet) frame
    \\uniform float uGlassDepthM;       // cover glass between the face and the pixels; 0 = none
    \\uniform int uEdge;                // 1 = drawing one facet of the slab's side instead of its face
    \\uniform vec2 uEdgeSize;           // facet length along the outline, slab thickness
    \\uniform vec4 uEdgeQuad;           // drawn quad: length, height, padding before the facet, padding in front
    \\uniform ivec2 uEdgeAa;            // facet start/end is part of the silhouette
    \\uniform vec3 uEdgeN0;             // outward normals at the facet's start and end
    \\uniform vec3 uEdgeN1;
    \\#endif
    \\
    \\uniform vec2 uPlaneSize;
    \\uniform vec2 uVirtualRes;
    \\uniform int uSubpixelLayout;      // 0=none, 1=rgb_stripe, 2=bgr_stripe, 3=oled_stripe
    \\uniform float uSubpixelStrength;
    \\uniform float uSubpixelPeak;      // Energy-preserving peak pedestal (linear units, default 1.28)
    \\uniform float uPixelGap;
    \\
    \\uniform vec3 uCamPos;
    \\uniform vec3 uCamRight;
    \\uniform vec3 uCamUp;
    \\uniform vec3 uCamFwd;
    \\uniform float uHalfTanY;
    \\uniform float uGlassReflectivity;
    \\uniform float uGlassRoughness;
    \\uniform float uLightPoolIntensity;
    \\uniform vec3 uLightPoolPos;
    \\uniform vec2 uLightPoolSpread;
    \\uniform vec3 uLightPoolColor;
    \\uniform float uCornerRadiusNorm;
    \\uniform float uCornerRadiusM;
    \\uniform float uBezelNorm;
    \\
    \\uniform int uBgMode;
    \\uniform vec3 uBgColor;
    \\uniform vec3 uCycInner;
    \\uniform vec3 uCycOuter;
    \\uniform vec2 uViewportRes;
    \\
    \\layout(location = 0) out vec4 outScene;
    \\#if WINDOW_MULTI
    \\layout(location = 1) out vec4 outCoverage;
    \\#else
    \\layout(location = 1) out float outCoverage;
    \\#endif
    \\layout(location = 2) out vec4 outGather;
    \\
    \\const float WALL_Z = -0.35;
    \\const float PI = 3.14159265359;
    \\
    \\float sdRoundedBox(vec2 p, vec2 b, float r) {
    \\    vec2 q = abs(p) - b + vec2(r);
    \\    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
    \\}
    \\
    \\// Precision-safe periodic box-pulse integral (works in local fract() space to prevent
    \\// high-coordinate cancellation even at 3840+ virtual resolution).
    \\float pulseIntegralLocal(float f, float lo, float hi) {
    \\    float n = floor(f);
    \\    float fr = f - n;
    \\    return n * (hi - lo) + clamp(fr - lo, 0.0, hi - lo);
    \\}
    \\
    \\float filteredPulse(float x, float fw, float lo, float hi) {
    \\    float f = fract(x);
    \\    float halfW = clamp(fw * 0.5, 0.002, 0.5);
    \\    return (pulseIntegralLocal(f + halfW, lo, hi) - pulseIntegralLocal(f - halfW, lo, hi)) / (2.0 * halfW);
    \\}
    \\
    \\// Evaluates subpixel mask AND outputs exact analytical per-channel mean duty cycle.
    \\vec3 evalSubpixelMask(vec2 px, vec2 fw, int layoutMode, float gap, out vec3 meanMask) {
    \\    if (layoutMode == 0) {
    \\        meanMask = vec3(1.0);
    \\        return vec3(1.0);
    \\    }
    \\    if (layoutMode == 3) {
    \\        // True Diamond PenTile OLED: green ovals centered in cell, alternating R/B diamonds at corners
    \\        float aa = clamp(max(fw.x, fw.y) * 0.65, 0.015, 0.22);
    \\        vec2 c = fract(px) - 0.5;
    \\        float g = 1.0 - smoothstep(-aa, aa, length(c * vec2(1.0, 0.72)) - 0.19);
    \\        vec2 k = fract(px + 0.5) - 0.5;
    \\        float rb = 1.0 - smoothstep(-aa, aa, abs(k.x) + abs(k.y) - 0.27);
    \\        float par = mod(floor(px.x + 0.5) + floor(px.y + 0.5), 2.0);
    \\        // Exact analytical per-channel areas (eliminates OLED green tint completely)
    \\        float meanG = PI * 0.19 * 0.19 / 0.72;
    \\        float meanRB = 0.27 * 0.27;
    \\        meanMask = vec3(meanRB, meanG, meanRB);
    \\        return vec3(rb * (1.0 - par), g, rb * par);
    \\    }
    \\
    \\    float gY = clamp(gap * 0.5, 0.0, 0.35);
    \\    float yMask = filteredPulse(px.y, fw.y, gY, 1.0 - gY);
    \\    float yDuty = max(0.05, 1.0 - 2.0 * gY);
    \\
    \\    float gX = clamp(gap * 0.22, 0.0, 0.10);
    \\    float xDuty = max(0.05, (1.0 / 3.0) - 2.0 * gX);
    \\    float s0 = filteredPulse(px.x, fw.x, 0.0000 + gX, 0.3333 - gX);
    \\    float s1 = filteredPulse(px.x, fw.x, 0.3333 + gX, 0.6667 - gX);
    \\    float s2 = filteredPulse(px.x, fw.x, 0.6667 + gX, 1.0000 - gX);
    \\
    \\    meanMask = vec3(xDuty * yDuty);
    \\    if (layoutMode == 1) {
    \\        return vec3(s0, s1, s2) * yMask;
    \\    } else {
    \\        return vec3(s2, s1, s0) * yMask;
    \\    }
    \\}
    \\
    \\// View-dependent ray-intersected overhead studio softbox reflection:
    \\// glides smoothly across the glass as the camera orbits without lifting UI blacks into haze.
    \\vec3 softboxRefl(vec3 P, vec3 R, float rough) {
    \\    if (R.z <= 0.001) return vec3(0.0);
    \\    float t = (uLightPoolPos.z - P.z) / R.z;
    \\    if (t <= 0.0) return vec3(0.0);
    \\    vec2 hit = (P + R * t).xy;
    \\    vec2 halfSpread = max(uLightPoolSpread * 0.5, vec2(0.05));
    \\    vec2 q = abs(hit - uLightPoolPos.xy) - halfSpread;
    \\    float sd = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0);
    \\    float pen = mix(0.05, 0.45, rough) * t;
    \\    vec2 qn = (hit - uLightPoolPos.xy) / halfSpread;
    \\    float hotspot = mix(0.45, 1.0, exp(-dot(qn, qn) * 0.9));
    \\    return uLightPoolColor * hotspot * (1.0 - smoothstep(-pen, pen, sd));
    \\}
    \\
    \\#if SCENE_FX
    \\// `softboxRefl` and the diffuse pool of `main` for one rig light, turned by its roll.
    \\vec3 rigLight(int i, vec3 P, vec3 R, float rough, float fresnel) {
    \\    vec3 lightPos = uLightPos[i].xyz;
    \\    float intensity = uLightPos[i].w;
    \\    vec2 spread = uLightShape[i].xy;
    \\    vec2 cs = uLightShape[i].zw;
    \\    vec2 dp = P.xy - lightPos.xy;
    \\    vec2 pd = vec2(cs.x * dp.x + cs.y * dp.y, cs.x * dp.y - cs.y * dp.x) / max(vec2(0.05), spread);
    \\    vec3 outCol = uLightColor[i] * intensity * exp(-dot(pd, pd)) * (0.008 + 0.12 * fresnel);
    \\    float t = (R.z > 0.001) ? (lightPos.z - P.z) / R.z : 0.0;
    \\    if (t > 0.0) {
    \\        vec2 dh = (P + R * t).xy - lightPos.xy;
    \\        vec2 h = vec2(cs.x * dh.x + cs.y * dh.y, cs.x * dh.y - cs.y * dh.x);
    \\        vec2 halfSpread = max(spread * 0.5, vec2(0.05));
    \\        vec2 q = abs(h) - halfSpread;
    \\        float sd = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0);
    \\        float pen = mix(0.05, 0.45, rough) * t;
    \\        vec2 qn = h / halfSpread;
    \\        float hotspot = mix(0.45, 1.0, exp(-dot(qn, qn) * 0.9));
    \\        outCol += uLightColor[i] * hotspot * (1.0 - smoothstep(-pen, pen, sd)) * intensity * 1.85 * fresnel;
    \\    }
    \\    return outCol;
    \\}
    \\#endif
    \\
    \\vec3 sampleStudioEnv(vec3 R, float roughness) {
    \\    float overhead = smoothstep(0.05 - roughness * 0.2, 0.85, R.y);
    \\    float softboxDelta = R.x * (2.0 - roughness * 0.9);
    \\    float softboxX = exp(-softboxDelta * softboxDelta);
    \\    vec3 keyCol = vec3(0.95, 0.97, 1.04) * overhead * (0.25 + 0.75 * softboxX) * 0.45;
    \\    vec3 horizon = vec3(0.04, 0.05, 0.065) * exp(-abs(R.y) * 4.5);
    \\    return keyCol + horizon;
    \\}
    \\
    \\vec3 evalBackdrop(vec2 screenUv) {
    \\    if (uBgMode == 2) return vec3(0.0);
    \\    if (uBgMode == 0) return uBgColor;
    \\    float asp = uViewportRes.x / max(1.0, uViewportRes.y);
    \\    vec2 ndc = screenUv * 2.0 - 1.0;
    \\    vec3 rd = normalize(uCamFwd + uCamRight * (ndc.x * uHalfTanY * asp) + uCamUp * (ndc.y * uHalfTanY));
    \\    if (rd.z < -1e-4) {
    \\        float t = (WALL_Z - uCamPos.z) / rd.z;
    \\        if (t > 0.05) {
    \\            vec3 hit = uCamPos + rd * t;
    \\            float wallRad = length(hit.xy - vec2(0.0, 0.08));
    \\            vec3 col = mix(uCycInner, uCycOuter, smoothstep(0.0, 1.85, wallRad));
    \\#if WINDOW_MULTI
    \\            if (uShowShadow != 0) {
    \\                vec2 shadowOff = vec2(-uLightPoolPos.x * 0.07, -0.055 - uLightPoolPos.y * 0.05);
    \\                float sd = sdRoundedBox(hit.xy - shadowOff, 0.5 * uPlaneSize, uCornerRadiusM);
    \\                float shadow = 1.0 - smoothstep(-0.08, 0.24, sd);
    \\                col *= (1.0 - 0.62 * shadow);
    \\            }
    \\#else
    \\            vec2 shadowOff = vec2(-uLightPoolPos.x * 0.07, -0.055 - uLightPoolPos.y * 0.05);
    \\            float sd = sdRoundedBox(hit.xy - shadowOff, 0.5 * uPlaneSize, uCornerRadiusM);
    \\            float shadow = 1.0 - smoothstep(-0.08, 0.24, sd);
    \\            col *= (1.0 - 0.62 * shadow);
    \\#endif
    \\#if SCENE_FX
    \\            col = fxLightWall(col, hit);
    \\#endif
    \\            return col;
    \\        }
    \\    }
    \\    return uCycOuter;
    \\}
    \\
    \\#if SLAB
    \\// Shift, in panel uv, from a point on the glass to the pixel seen through it: the view ray bent by
    \\// Snell's law (IOR 1.5) and followed down to the display `uGlassDepthM` below.
    \\vec2 glassParallax() {
    \\    vec3 V = normalize(uCamPos - vWorldPos);
    \\    if (uGlassDepthM <= 0.0 || dot(uPlaneNormal, V) <= 0.0) return vec2(0.0);
    \\    vec3 T = refract(-V, uPlaneNormal, 1.0 / 1.5);
    \\    vec3 hit = T * (uGlassDepthM / -dot(T, uPlaneNormal));
    \\    return vec2(dot(hit, uModel[0].xyz), -dot(hit, uModel[1].xyz)) / uPlaneSize;
    \\}
    \\
    \\// Bead-blasted aluminum: too rough to mirror the softboxes, so each one gives a broad sheen.
    \\vec3 edgeMetal(vec3 n, vec3 V) {
    \\    vec3 light = vec3(0.075, 0.080, 0.090) + sampleStudioEnv(reflect(-V, n), 0.6);
    \\    for (int i = 0; i < FX_MAX_LIGHTS; ++i) {
    \\        if (i >= uLightCount) break;
    \\        vec3 toLight = normalize(uLightPos[i].xyz - vWorldPos);
    \\        float wrap = max(0.0, (dot(n, toLight) + 0.3) / 1.3);
    \\        float sheen = pow(max(0.0, dot(n, normalize(toLight + V))), 24.0);
    \\        light += uLightColor[i] * (uLightPos[i].w * wrap * (0.9 * wrap + 1.8 * sheen));
    \\    }
    \\    return light * vec3(0.56, 0.57, 0.59);
    \\}
    \\
    \\void drawEdge() {
    \\    float along = vUv.x * uEdgeQuad.x - uEdgeQuad.z;  // metres from the facet's start
    \\    float down = vUv.y * uEdgeQuad.y - uEdgeQuad.w;   // metres behind the face
    \\    float pxAlong = max(fwidth(along), 1e-7);
    \\    float pxDown = max(fwidth(down), 1e-7);
    \\    // In front the facet runs on under the face's antialiased rim. Where it meets a visible
    \\    // neighbour it overlaps by half a pixel, so only the silhouette is antialiased.
    \\    float cover = step(-pxDown, down) * smoothstep(-0.5, 0.5, (uEdgeSize.y - down) / pxDown);
    \\    vec2 ends = vec2(along, uEdgeSize.x - along) / pxAlong;
    \\    cover *= (uEdgeAa.x != 0) ? smoothstep(-0.5, 0.5, ends.x) : step(-0.5, ends.x);
    \\    cover *= (uEdgeAa.y != 0) ? smoothstep(-0.5, 0.5, ends.y) : step(-0.5, ends.y);
    \\    cover *= uOpacity;
    \\
    \\    if (uPass != 2) {
    \\        // Depth passes, as in main(). The run under the face must not hide the face.
    \\        bool keep = (uPass == 1) ? cover >= 0.998 : (cover >= 0.5 && cover < 0.998);
    \\        if (!keep || down < 0.0) discard;
    \\        outScene = vec4(0.0, 0.0, 0.0, vViewDepth);
    \\        outGather = vec4(0.0);
    \\        outCoverage = vec4(cover, 0.0, 0.0, cover);
    \\        return;
    \\    }
    \\    if (cover <= 0.002) discard;
    \\
    \\    // Polished 45 degree chamfers along the front and back rims catch the light.
    \\    vec3 V = normalize(uCamPos - vWorldPos);
    \\    vec3 side = normalize(mix(uEdgeN0, uEdgeN1, clamp(along / uEdgeSize.x, 0.0, 1.0)));
    \\    float chamfer = min(0.0012, 0.2 * uEdgeSize.y);
    \\    float front = 1.0 - smoothstep(-0.5, 0.5, (down - chamfer) / pxDown);
    \\    float back = smoothstep(-0.5, 0.5, (down - uEdgeSize.y + chamfer) / pxDown);
    \\    vec3 col = edgeMetal(side, V) * (1.0 - front - back);
    \\    col += edgeMetal(normalize(side + uPlaneNormal), V) * (1.6 * front);
    \\    col += edgeMetal(normalize(side - uPlaneNormal), V) * (1.6 * back);
    \\    if (uCasterCount > 0) col *= fxShadow(vWorldPos, uCasterSelf);
    \\    outScene = vec4(col * cover, cover);
    \\    outGather = vec4(col * cover, cover);
    \\    outCoverage = vec4(cover, 0.0, 0.0, cover);
    \\}
    \\
    \\// The picture is sampled where the ray meets the display, everything on the glass stays at vUv.
    \\#define UI_UV uiUv
    \\#else
    \\#define UI_UV vUv
    \\#endif
    \\
    \\void main() {
    \\#if SLAB
    \\    if (uEdge != 0) {
    \\        drawEdge();
    \\        return;
    \\    }
    \\    vec2 uiUv = vUv + glassParallax();
    \\#endif
    \\    float planeAspect = uPlaneSize.x / max(0.001, uPlaneSize.y);
    \\    vec2 boxP = vec2((vUv.x - 0.5) * planeAspect, vUv.y - 0.5);
    \\    vec2 halfExt = vec2(0.5 * planeAspect, 0.5);
    \\    float d = sdRoundedBox(boxP, halfExt, uCornerRadiusNorm);
    \\    float aa = max(fwidth(d), 0.0005);
    \\    float rectAlpha = 1.0 - smoothstep(-aa * 0.5, aa * 0.5, d);
    \\
    \\    // Virtual display pixel grid + anti-shimmer pullback fade (derivatives strictly above discard)
    \\    vec2 px = UI_UV * uVirtualRes;
    \\    vec2 fw = max(fwidth(px), vec2(0.0005));
    \\    vec2 dUdx = dFdx(UI_UV);
    \\    vec2 dUdy = dFdy(UI_UV);
    \\
    \\#if WINDOW_MULTI
    \\    // Corners, mask and the subpixel grid stay in panel uv; only source sampling is cropped.
    \\    vec2 uvLo = max(vec2(0.0002), uUvInset);
    \\    vec2 uvHi = min(vec2(0.9998), vec2(1.0) - uUvInset);
    \\    vec2 uvSpan = uUvRect.zw - uUvRect.xy;
    \\    vec2 dTdx = dUdx * uvSpan;
    \\    vec2 dTdy = dUdy * uvSpan;
    \\    vec2 clampedUv = mix(uUvRect.xy, uUvRect.zw, clamp(UI_UV, uvLo, uvHi));
    \\    float texAlpha = 1.0;
    \\    if (uUseTextureAlpha != 0) {
    \\        float a0 = textureGrad(uFrameCurr, clampedUv, dTdx, dTdy).a;
    \\        float a1 = (uTransitionMix > 0.001) ? textureGrad(uFrameNext, clampedUv, dTdx, dTdy).a : a0;
    \\        texAlpha = mix(a0, a1, uTransitionMix);
    \\    }
    \\    float maskVal = (uHasMask != 0) ? textureGrad(uMaskTex, clamp(vUv, vec2(0.0002), vec2(0.9998)), dUdx, dUdy).r : 1.0;
    \\    float edgeAlpha = rectAlpha * texAlpha * maskVal * uOpacity;
    \\
    \\    // Multi-object depth-only prepass / edge-depth passes skip full surface shading.
    \\    if (uPass == 1) {
    \\        if (edgeAlpha < 0.998) discard;
    \\        outScene = vec4(0.0, 0.0, 0.0, vViewDepth);
    \\        outGather = vec4(0.0);
    \\        outCoverage = vec4(1.0);
    \\        return;
    \\    }
    \\    if (uPass == 3) {
    \\        if (edgeAlpha < 0.5 || edgeAlpha >= 0.998) discard;
    \\        outScene = vec4(0.0, 0.0, 0.0, vViewDepth);
    \\        outGather = vec4(0.0);
    \\        outCoverage = vec4(edgeAlpha, 0.0, 0.0, edgeAlpha);
    \\        return;
    \\    }
    \\#else
    \\    float edgeAlpha = rectAlpha;
    \\#endif
    \\
    \\    if (edgeAlpha <= 0.002) discard;
    \\    float pxFootprint = max(fw.x, fw.y);
    \\    float subpixelVis = 1.0 - smoothstep(0.10, 0.30, pxFootprint);
    \\
    \\    // Snap sampling toward virtual pixel centers when magnified so each emitter cell is crisp
    \\    // while keeping continuous derivatives for clean hardware trilinear + anisotropic mip selection.
    \\    vec2 snappedUv = (floor(px) + 0.5) / uVirtualRes;
    \\#if WINDOW_MULTI
    \\    vec2 sampleUv = mix(uUvRect.xy, uUvRect.zw, clamp(mix(UI_UV, snappedUv, subpixelVis * 0.85), uvLo, uvHi));
    \\    vec4 tex0 = textureGrad(uFrameCurr, sampleUv, dTdx, dTdy);
    \\    vec4 tex1 = (uTransitionMix > 0.001) ? textureGrad(uFrameNext, sampleUv, dTdx, dTdy) : tex0;
    \\    vec3 rawLin;
    \\    if (uUseTextureAlpha != 0 && uTransitionMix > 0.001) {
    \\        float aMix = mix(tex0.a, tex1.a, uTransitionMix);
    \\        vec3 premul = mix(tex0.rgb * tex0.a, tex1.rgb * tex1.a, uTransitionMix);
    \\        rawLin = (aMix > 1e-4) ? (premul / aMix) : vec3(0.0);
    \\    } else {
    \\        rawLin = mix(tex0.rgb, tex1.rgb, uTransitionMix);
    \\    }
    \\#else
    \\    vec2 sampleUv = clamp(mix(vUv, snappedUv, subpixelVis * 0.85), vec2(0.0002), vec2(0.9998));
    \\    vec3 lin0 = textureGrad(uFrameCurr, sampleUv, dUdx, dUdy).rgb;
    \\    vec3 lin1 = (uTransitionMix > 0.001) ? textureGrad(uFrameNext, sampleUv, dUdx, dUdy).rgb : lin0;
    \\    vec3 rawLin = mix(lin0, lin1, uTransitionMix);
    \\#endif
    \\
    \\    // Per-channel energy-conserving subpixel mask + peak pedestal:
    \\    // mean(maskedLin) == rawLin at every brightness & zoom level (zero focal seam, zero OLED tint).
    \\    vec3 meanMask;
    \\    vec3 mask = evalSubpixelMask(px, fw, uSubpixelLayout, uPixelGap, meanMask);
    \\    vec3 unit = mask / max(meanMask, vec3(1e-4));
    \\    vec3 peak = rawLin / max(meanMask, vec3(1e-4));
    \\    vec3 ped = clamp((peak - vec3(uSubpixelPeak)) / max(peak - rawLin, vec3(1e-4)), 0.0, 1.0);
    \\    vec3 maskedLin = rawLin * mix(unit, vec3(1.0), ped);
    \\    vec3 panelLin = mix(rawLin, maskedLin, subpixelVis * uSubpixelStrength);
    \\#if WINDOW_MULTI
    \\    // Only the panel's own light: bezel and glass reflections below keep their level. The guard
    \\    // keeps 0 EV exact, since exp2(0.0) may be off by an ulp on some drivers.
    \\    if (uObjExposureEv != 0.0) panelLin *= exp2(uObjExposureEv);
    \\#endif
    \\#if SLAB
    \\    if (uGlassDepthM > 0.0) {
    \\        // Past the display's own edge the glass shows the black frame around it.
    \\        vec2 uiP = vec2((uiUv.x - 0.5) * planeAspect, uiUv.y - 0.5);
    \\        float uiD = sdRoundedBox(uiP, halfExt, uCornerRadiusNorm);
    \\        float uiAa = max(fwidth(uiD), 0.0005);
    \\        panelLin *= 1.0 - smoothstep(-uiAa * 0.5, uiAa * 0.5, uiD);
    \\    }
    \\#endif
    \\
    \\    // Anodized glass bezel + overhead directional chamfer catchlight (strictly ascending smoothstep)
    \\    if (uBezelNorm > 0.0001) {
    \\        float bezelMask = smoothstep(-uBezelNorm - aa, -uBezelNorm + aa, d);
    \\        float rimDist = (d + uBezelNorm * 0.42) / max(aa * 1.4, uBezelNorm * 0.22);
    \\        float innerRim = exp(-rimDist * rimDist);
    \\        float topCatch = (1.0 - smoothstep(-0.45, 0.35, boxP.y)) * 0.16 + 0.04;
    \\        vec3 bezelCol = vec3(0.026, 0.029, 0.036) + vec3(innerRim * topCatch) * uLightPoolColor;
    \\        panelLin = mix(panelLin, bezelCol, bezelMask * 0.92);
    \\    }
    \\
    \\    // View-dependent studio softbox reflection + Schlick Fresnel glass sheen
    \\#if WINDOW_MULTI
    \\    vec3 N = normalize(uPlaneNormal);
    \\    vec3 V = normalize(uCamPos - vWorldPos);
    \\    if (dot(N, V) < 0.0) N = -N;
    \\#else
    \\    vec3 N = vec3(0.0, 0.0, 1.0);
    \\    vec3 V = normalize(uCamPos - vWorldPos);
    \\#endif
    \\    float ndotv = clamp(dot(N, V), 0.0, 1.0);
    \\    float om = 1.0 - ndotv;
    \\    float om2 = om * om;
    \\    float fresnel = 0.04 + 0.96 * (om2 * om2 * om);
    \\    vec3 R = reflect(-V, N);
    \\
    \\#if SCENE_FX
    \\    vec3 envRefl = sampleStudioEnv(R, uGlassRoughness) * uGlassReflectivity * fresnel;
    \\    vec3 glassGlow = vec3(0.0);
    \\    for (int i = 0; i < FX_MAX_LIGHTS; ++i) {
    \\        if (i >= uLightCount) break;
    \\        glassGlow += rigLight(i, vWorldPos, R, uGlassRoughness, fresnel);
    \\    }
    \\#else
    \\    vec2 poolDelta = (vWorldPos.xy - uLightPoolPos.xy) / max(vec2(0.05), uLightPoolSpread);
    \\    float lightPool = exp(-dot(poolDelta, poolDelta));
    \\    vec3 sbox = softboxRefl(vWorldPos, R, uGlassRoughness);
    \\    vec3 envRefl = sampleStudioEnv(R, uGlassRoughness) * uGlassReflectivity * fresnel;
    \\    // Crisp view-dependent softbox reflection + whisper-quiet diffuse ambient (keeps blacks deep!)
    \\    vec3 glassGlow = sbox * uLightPoolIntensity * 1.85 * fresnel +
    \\                     uLightPoolColor * uLightPoolIntensity * lightPool * (0.008 + 0.12 * fresnel);
    \\#endif
    \\
    \\    vec3 radiance = panelLin + envRefl + glassGlow;
    \\#if SCENE_FX
    \\    if (uCasterCount > 0) radiance *= fxShadow(vWorldPos, uCasterSelf);
    \\#endif
    \\
    \\#if WINDOW_MULTI
    \\    if (uPass == 2) {
    \\        // Multi-object premultiplied Porter-Duff OVER blend (RGB only; scene.a depth masked off).
    \\        outScene = vec4(radiance * edgeAlpha, edgeAlpha);
    \\        outGather = vec4(radiance * edgeAlpha, edgeAlpha);
    \\        outCoverage = vec4(edgeAlpha, 0.0, 0.0, edgeAlpha);
    \\        return;
    \\    }
    \\#endif
    \\
    \\    if (edgeAlpha < 0.998 && uBgMode != 2) {
    \\        vec3 bg = evalBackdrop(gl_FragCoord.xy / uViewportRes);
    \\        radiance = mix(bg, radiance, edgeAlpha);
    \\    } else if (uBgMode == 2) {
    \\        radiance *= edgeAlpha;
    \\    }
    \\
    \\    outScene = vec4(radiance, vViewDepth);
    \\    outGather = vec4(radiance, 1.0);
    \\#if WINDOW_MULTI
    \\    outCoverage = vec4(edgeAlpha, 0.0, 0.0, edgeAlpha);
    \\#else
    \\    outCoverage = edgeAlpha;
    \\#endif
    \\}
;

pub const WINDOW_FRAG = GLSL_HEADER ++ "#define WINDOW_MULTI 0\n#define SCENE_FX 0\n#define SLAB 0\n" ++ WINDOW_FRAG_BODY;
pub const WINDOW_FRAG_MULTI = GLSL_HEADER ++ "#define WINDOW_MULTI 1\n#define SCENE_FX 0\n#define SLAB 0\n" ++ WINDOW_FRAG_BODY;
/// `WINDOW_FRAG_MULTI` with the softbox rig, panel shadows and the matching `evalBackdrop`.
pub const WINDOW_FRAG_FX = GLSL_HEADER ++ "#define WINDOW_MULTI 1\n#define SCENE_FX 1\n#define SLAB 0\n" ++ SCENE_FX_GLSL ++ WINDOW_FRAG_BODY;
/// `WINDOW_FRAG_FX` with cover-glass parallax and the slab's metal side (`thickness_mm`, `glass_depth_mm`).
pub const WINDOW_FRAG_SLAB = GLSL_HEADER ++ "#define WINDOW_MULTI 1\n#define SCENE_FX 1\n#define SLAB 1\n" ++ SCENE_FX_GLSL ++ WINDOW_FRAG_BODY;

// Pass 2a (level 1): 4x4 depth/coverage reduction -> { minDepth, maxDepth, maxCoverage, minCoverage }.
// Signed CoC is monotonic in depth, so per-tile CoC bounds follow exactly from depth bounds.
pub const DOF_TILE_REDUCE_FRAG = GLSL_HEADER ++
    \\uniform sampler2D uSceneTex;
    \\uniform sampler2D uCoverageTex;
    \\uniform ivec2 uSceneSize;
    \\out vec4 outReduce;
    \\void main() {
    \\    ivec2 base = ivec2(gl_FragCoord.xy) * 4;
    \\    float minD = 100.0;
    \\    float maxD = 0.0;
    \\    float maxCov = 0.0;
    \\    float minCov = 1.0;
    \\    for (int y = 0; y < 4; ++y) {
    \\        int py = min(base.y + y, uSceneSize.y - 1);
    \\        for (int x = 0; x < 4; ++x) {
    \\            int px = min(base.x + x, uSceneSize.x - 1);
    \\            float depth = texelFetch(uSceneTex, ivec2(px, py), 0).a;
    \\            if (depth < 99.0) {
    \\                minD = min(minD, depth);
    \\                maxD = max(maxD, depth);
    \\            }
    \\            float cov = texelFetch(uCoverageTex, ivec2(px, py), 0).r;
    \\            maxCov = max(maxCov, cov);
    \\            minCov = min(minCov, cov);
    \\        }
    \\    }
    \\    outReduce = vec4(minD, maxD, maxCov, minCov);
    \\}
;

/// v0.5 tilted focus plane, shared by the `DOF_OPTICS` variants of Pass 2a and 2c so a tile's blur
/// bound and the gather agree. The plain programs never contain this code.
const DOF_OPTICS_GLSL =
    \\#define DOF_OPTICS 1
    \\uniform vec4 uFocusPlane; // Camera space: dot(xyz, P) = -w, xyz facing the camera
    \\uniform vec2 uTanHalf;    // Tangents of the scene target's half angles (overscan included)
    \\uniform vec4 uOpticsLens; // Focal length (m), f-stop, sensor-to-pixel scale (px/m), max CoC (px)
    \\
    \\// View depth at which the ray through `uv` is in focus.
    \\float opticsFocusM(vec2 uv) {
    \\    vec2 ray = (uv * 2.0 - 1.0) * uTanHalf;
    \\    return uFocusPlane.w / max(0.05, uFocusPlane.z - dot(uFocusPlane.xy, ray));
    \\}
    \\
    \\float opticsCocPx(float depthM, float focusM) {
    \\    float d = max(0.05, depthM);
    \\    float denom = max(0.01, uOpticsLens.y * max(0.02, focusM - uOpticsLens.x));
    \\    float cocDiamM = (uOpticsLens.x * uOpticsLens.x / denom) * ((d - focusM) / d);
    \\    return clamp(0.5 * cocDiamM * uOpticsLens.z, -uOpticsLens.w, uOpticsLens.w);
    \\}
    \\
;

// Pass 2a (level 2): Classify each 16x16 tile -> { maxAbsCoc, maxNearCoc, minCov, hasPlane + 2*hasGeom }
const DOF_TILE_BUILD_BODY =
    \\uniform sampler2D uReduceTex;
    \\uniform ivec2 uReduceSize;
    \\uniform float uViewportHeight;
    \\uniform float uFocalLengthM;
    \\uniform float uApertureFstop;
    \\uniform float uFocusDistanceM;
    \\uniform float uMaxCocPx;
    \\#ifdef DOF_OPTICS
    \\uniform vec2 uSceneSize;
    \\#endif
    \\out vec4 outTile;
    \\
    \\const float SENSOR_HEIGHT_M = 0.024;
    \\
    \\float computeSignedCocRadiusPx(float depthM) {
    \\    float d = max(0.05, depthM);
    \\    float denom = max(0.01, uApertureFstop * max(0.02, uFocusDistanceM - uFocalLengthM));
    \\    float cocDiamM = (uFocalLengthM * uFocalLengthM / denom) * ((d - uFocusDistanceM) / d);
    \\    // Physical radius = 0.5 * thin-lens diameter
    \\    float cocRadPx = 0.5 * cocDiamM * (uViewportHeight / SENSOR_HEIGHT_M);
    \\    return clamp(cocRadPx, -uMaxCocPx, uMaxCocPx);
    \\}
    \\
    \\void main() {
    \\    ivec2 base = ivec2(gl_FragCoord.xy) * 4;
    \\    float minD = 100.0;
    \\    float maxD = 0.0;
    \\    float maxCov = 0.0;
    \\    float minCov = 1.0;
    \\#ifdef DOF_OPTICS
    \\    float cocLo = 1e4;
    \\    float cocHi = -1e4;
    \\#endif
    \\    for (int y = 0; y < 4; ++y) {
    \\        int py = min(base.y + y, uReduceSize.y - 1);
    \\        for (int x = 0; x < 4; ++x) {
    \\            int px = min(base.x + x, uReduceSize.x - 1);
    \\            vec4 r = texelFetch(uReduceTex, ivec2(px, py), 0);
    \\            if (r.y > 0.0) {
    \\                minD = min(minD, r.x);
    \\                maxD = max(maxD, r.y);
    \\#ifdef DOF_OPTICS
    \\                // Focus distance changes monotonically along any line across the frame, so its
    \\                // extremes over a 4x4 cell sit in the corners, and the CoC's in the corners of
    \\                // {depth} x {focus}. Half a pixel more covers bilinear taps. Bounding cells rather
    \\                // than the tile keeps a panel lying in the focus plane from looking blurred.
    \\                vec2 lo = (vec2(px, py) * 4.0 - 0.5) / uSceneSize;
    \\                vec2 hi = lo + 5.0 / uSceneSize;
    \\                vec4 f = vec4(opticsFocusM(lo), opticsFocusM(vec2(hi.x, lo.y)), opticsFocusM(vec2(lo.x, hi.y)), opticsFocusM(hi));
    \\                float fMin = min(min(f.x, f.y), min(f.z, f.w));
    \\                float fMax = max(max(f.x, f.y), max(f.z, f.w));
    \\                vec4 coc = vec4(opticsCocPx(r.x, fMin), opticsCocPx(r.x, fMax), opticsCocPx(r.y, fMin), opticsCocPx(r.y, fMax));
    \\                cocLo = min(cocLo, min(min(coc.x, coc.y), min(coc.z, coc.w)));
    \\                cocHi = max(cocHi, max(max(coc.x, coc.y), max(coc.z, coc.w)));
    \\#endif
    \\            }
    \\            maxCov = max(maxCov, r.z);
    \\            minCov = min(minCov, r.w);
    \\        }
    \\    }
    \\    float maxAbs = 0.0;
    \\    float maxNear = 0.0;
    \\    if (maxD > 0.0) {
    \\#ifdef DOF_OPTICS
    \\        maxAbs = max(abs(cocLo), abs(cocHi));
    \\        maxNear = max(0.0, -cocLo);
    \\#else
    \\        float cocNear = computeSignedCocRadiusPx(minD);
    \\        float cocFar = computeSignedCocRadiusPx(maxD);
    \\        maxAbs = max(abs(cocNear), abs(cocFar));
    \\        maxNear = max(0.0, -cocNear);
    \\#endif
    \\    }
    \\    // w = plane-coverage bit + 2 * any-geometry bit (transparent backdrop depth is 100)
    \\    float hasPlane = ((maxCov > 0.001) ? 1.0 : 0.0) + ((maxD > 0.0) ? 2.0 : 0.0);
    \\    outTile = vec4(maxAbs, maxNear, minCov, hasPlane);
    \\}
;

pub const DOF_TILE_BUILD_FRAG = GLSL_HEADER ++ DOF_TILE_BUILD_BODY;
/// Bounds the blur of each tile against a tilted focus plane.
pub const DOF_TILE_BUILD_OPTICS_FRAG = GLSL_HEADER ++ DOF_OPTICS_GLSL ++ DOF_TILE_BUILD_BODY;

// Pass 2b: Dilate tile bounds by ceil(maxCoc / 16) so foreground bokeh bleed is never clipped
// (separable max: one horizontal + one vertical pass of the same square neighbourhood).
pub const DOF_TILE_DILATE_FRAG = GLSL_HEADER ++
    \\uniform sampler2D uTileSrc;
    \\uniform ivec2 uTileSize;
    \\uniform int uTileRadius;
    \\uniform int uFlagRadius;      // min-dilation radius of the plane-interior coverage flag (z)
    \\uniform ivec2 uDir;
    \\out vec4 outTile;
    \\void main() {
    \\    ivec2 tc = ivec2(gl_FragCoord.xy);
    \\    float maxAbs = 0.0;
    \\    float maxNear = 0.0;
    \\    float hasPlane = 0.0;
    \\    float hasGeom = 0.0;
    \\    float minCov = 1.0;
    \\    int r = min(uTileRadius, 16);
    \\    int rf = min(uFlagRadius, 16);
    \\    for (int d = -16; d <= 16; ++d) {
    \\        if (d < -max(r, rf) || d > max(r, rf)) continue;
    \\        ivec2 t = clamp(tc + uDir * d, ivec2(0), uTileSize - ivec2(1));
    \\        vec4 v = texelFetch(uTileSrc, t, 0);
    \\        if (d >= -r && d <= r) {
    \\            maxAbs = max(maxAbs, v.x);
    \\            maxNear = max(maxNear, v.y);
    \\            hasPlane = max(hasPlane, (fract(v.w * 0.5) > 0.25) ? 1.0 : 0.0);
    \\        }
    \\        if (d >= -rf && d <= rf) {
    \\            minCov = min(minCov, v.z);
    \\            hasGeom = max(hasGeom, (v.w >= 2.0) ? 1.0 : 0.0);
    \\        }
    \\    }
    \\    outTile = vec4(maxAbs, maxNear, minCov, hasPlane + 2.0 * hasGeom);
    \\}
;

// Pass 2c: Tile-accelerated golden-angle spiral DoF with IGN angle+radius jitter & axial CA
const DOF_FRAG_BODY =
    \\in vec2 vUv;
    \\
    \\uniform sampler2D uSceneTex;     // RGB = linear HDR, A = view depth (m)
    \\uniform sampler2D uCoverageTex;  // R = plane coverage
    \\uniform sampler2D uTileTex;      // dilated 16x16 tile { maxAbs, maxNear, minCov, hasPlane + 2*hasGeom }
    \\uniform ivec2 uTileSize;
    \\uniform vec2 uTexelSize;
    \\uniform float uViewportHeight;
    \\uniform float uFocalLengthM;
    \\uniform float uApertureFstop;
    \\uniform float uFocusDistanceM;
    \\uniform float uMaxCocPx;
    \\uniform int uTapCount;
    \\uniform float uAxialCA;
    \\uniform float uOverscanPx;
    \\uniform sampler2D uGatherTex;  // R11G11B10F radiance copy (fast path)
    \\uniform vec3 uInvZ;            // plane 1/depth = dot(uv, xy) + z
    \\uniform int uFastPath;
    \\
    \\layout(location = 0) out vec4 outDof; // RGB = DoF HDR, A = normalized signed CoC [-1..1]
    \\layout(location = 1) out float outDofCov;
    \\
    \\const float GOLDEN_ANGLE = 2.399963229728653;
    \\const float SENSOR_HEIGHT_M = 0.024;
    \\
    \\#ifdef DOF_OPTICS
    \\uniform vec2 uFrameNdc;     // vUv - 0.5 to frame-height units: +/-1 at the output frame's top edge
    \\uniform vec2 uBokehStretch; // Anamorphic stretch of the blur disc, each >= 1
    \\uniform vec3 uIris;         // Blades (0 = round), rotation (rad), radius that matches a disc's area
    \\uniform float uCatsEye;
    \\vec3 gCatsEye = vec3(0.0);  // Radial direction, and the share of the disc's reach to remove along it
    \\
    \\float computeSignedCocRadiusPx(float depthM) {
    \\    return opticsCocPx(depthM, opticsFocusM(vUv));
    \\}
    \\
    \\// Outline of the aperture at `theta`, in units of a round aperture's radius. Taps are spread over
    \\// this shape while their weights keep using the round radius, so the same CoC test bounds both.
    \\vec2 apertureEdge(float theta) {
    \\    vec2 e = vec2(cos(theta), sin(theta));
    \\    if (uIris.x > 4.5) {
    \\        float sector = 6.28318530718 / uIris.x;
    \\        e *= uIris.z / cos(mod(theta - uIris.y, sector) - 0.5 * sector);
    \\    }
    \\    e *= uBokehStretch;
    \\    return e - gCatsEye.xy * (dot(e, gCatsEye.xy) * gCatsEye.z);
    \\}
    \\#else
    \\float computeSignedCocRadiusPx(float depthM) {
    \\    float d = max(0.05, depthM);
    \\    float denom = max(0.01, uApertureFstop * max(0.02, uFocusDistanceM - uFocalLengthM));
    \\    float cocDiamM = (uFocalLengthM * uFocalLengthM / denom) * ((d - uFocusDistanceM) / d);
    \\    float cocRadPx = 0.5 * cocDiamM * (uViewportHeight / SENSOR_HEIGHT_M);
    \\    return clamp(cocRadPx, -uMaxCocPx, uMaxCocPx);
    \\}
    \\#endif
    \\
    \\// Deterministic Interleaved Gradient Noise (Jimenez)
    \\float ign(vec2 p) {
    \\    return fract(52.9829189 * fract(dot(p, vec2(0.06711056, 0.00583715))));
    \\}
    \\
    \\#if DOF_FAST_PATH
    \\const int M_ALIGN[128] = int[128](
    \\    0, 0, 13, 13, 13, 13, -8, -8, -8, 5, 5, 5, 5, -16, -16, -16,
    \\    -3, -3, -3, -3, -3, 10, 10, 10, -11, -11, -11, -11, 2, 2, 2, 2,
    \\    15, 15, 15, 15, -6, -6, -6, -6, 7, 7, 7, -14, -14, -14, -14, -1,
    \\    -1, -1, -1, 12, 12, 12, 12, -9, -9, -9, 4, 4, 4, 4, -17, -17,
    \\    -17, -4, -4, -4, -4, -4, 9, 9, 9, -12, -12, -12, -12, 1, 1, 1,
    \\    1, 14, 14, 14, 14, -7, -7, -7, 6, 6, 6, 6, -15, -15, -15, -15,
    \\    -2, -2, -2, -2, 11, 11, 11, 11, -10, -10, -10, 3, 3, 3, 3, 3,
    \\    16, 16, 16, -5, -5, -5, -5, 8, 8, 8, -13, -13, -13, -13, 0, 0
    \\);
    \\#endif
    \\
    \\// Exact golden-angle spiral tap i: (sampleUv, rPx)
    \\vec3 dofTapPos(int i, float radJitter, float fTaps, float maxRadius, float angleJitter) {
    \\    float fi = float(i);
    \\    float rNorm = sqrt((fi + radJitter) / fTaps);
    \\    float rPx = rNorm * maxRadius;
    \\    float theta = (fi + 0.5) * GOLDEN_ANGLE + angleJitter;
    \\#ifdef DOF_OPTICS
    \\    vec2 offset = apertureEdge(theta) * rPx * uTexelSize;
    \\#else
    \\    vec2 offset = vec2(cos(theta), sin(theta)) * rPx * uTexelSize;
    \\#endif
    \\    return vec3(clamp(vUv + offset, vec2(0.0005), vec2(0.9995)), rPx);
    \\}
    \\
    \\// smoothstep(r - 1.5, r + 1.5, x) == S(clamp(x / 3 + 0.5 - r / 3)), S(t) = t*t*(3-2t).
    \\#if DOF_MULTI_FG
    \\void dofAccum(vec4 s, vec3 p, float cocK, float cocKF, vec2 caS3, vec2 cReach3, float nearA, float frontA,
    \\              float maxRadius, float fTaps, bool centerEmpty,
    \\              inout vec3 acc, inout vec2 totalW, inout float accCov, inout float totalCovW,
    \\              inout vec3 fgAcc, inout vec2 fgW, inout vec2 fgArea, inout float fgCovAcc, inout float fgCovW) {
    \\    float rP3 = p.z * (1.0 / 3.0);
    \\    vec2 tc = clamp(cReach3 - rP3, 0.0, 1.0);
    \\    vec2 centerReach = tc * tc * (3.0 - 2.0 * tc);
    \\    if (DOF_TRANSPARENT != 0 && s.a >= 99.0) {
    \\        acc += s.rgb * centerReach.xyx;
    \\        totalW += centerReach;
    \\        if (centerReach.y > 0.0001) {
    \\            accCov += textureLod(uCoverageTex, p.xy, 0.0).r * centerReach.y;
    \\            totalCovW += centerReach.y;
    \\        }
    \\        return;
    \\    }
    \\#ifdef DOF_OPTICS
    \\    float sCoc = opticsCocPx(s.a, opticsFocusM(p.xy));
    \\#else
    \\    float sCoc = clamp(cocK - cocKF / max(0.05, s.a), -uMaxCocPx, uMaxCocPx);
    \\#endif
    \\    vec2 ts = clamp(caS3 * sCoc + (abs(sCoc) * (1.0 / 3.0) + 0.5 - rP3), 0.0, 1.0);
    \\    vec2 sampleReach = ts * ts * (3.0 - 2.0 * ts);
    \\    if (DOF_TRANSPARENT != 0 && centerEmpty) {
    \\        acc += s.rgb * sampleReach.xyx;
    \\        totalW += sampleReach;
    \\        if (sampleReach.y > 0.0001) {
    \\            accCov += textureLod(uCoverageTex, p.xy, 0.0).r * sampleReach.y;
    \\            totalCovW += sampleReach.y;
    \\        }
    \\        return;
    \\    }
    \\    if (sCoc < -0.5 && s.a < nearA) {
    \\        // Near-field defocused foreground bleed: gather separately normalized by foreground CoC
    \\        // disk area so bokeh transitions smoothly across silhouettes over sharp far planes.
    \\        vec2 sRad = max(vec2(1.0), abs(sCoc) * (vec2(1.0) + uAxialCA * vec2(1.0, -1.0)));
    \\        vec2 ratio = min(vec2(maxRadius) / sRad, vec2(4.0));
    \\        vec2 areaScale = (ratio * ratio) / fTaps;
    \\        fgAcc += s.rgb * sampleReach.xyx;
    \\        fgW += sampleReach;
    \\        fgArea += sampleReach * areaScale;
    \\        if (DOF_TRANSPARENT != 0 && sampleReach.y > 0.0001) {
    \\            fgCovAcc += textureLod(uCoverageTex, p.xy, 0.0).r * sampleReach.y;
    \\            fgCovW += sampleReach.y;
    \\        }
    \\        return;
    \\    }
    \\    vec2 w = (s.a < frontA) ? (centerReach * sampleReach) : centerReach;
    \\    acc += s.rgb * w.xyx;
    \\    totalW += w;
    \\    if (DOF_TRANSPARENT != 0 && w.y > 0.0001) {
    \\        accCov += textureLod(uCoverageTex, p.xy, 0.0).r * w.y;
    \\        totalCovW += w.y;
    \\    }
    \\}
    \\#else
    \\void dofAccum(vec4 s, vec3 p, float cocK, float cocKF, vec2 caS3, vec2 cReach3, float nearA, float frontA,
    \\              bool centerEmpty, inout vec3 acc, inout vec2 totalW, inout float accCov, inout float totalCovW) {
    \\    float rP3 = p.z * (1.0 / 3.0);
    \\    vec2 tc = clamp(cReach3 - rP3, 0.0, 1.0);
    \\    vec2 centerReach = tc * tc * (3.0 - 2.0 * tc);
    \\    vec2 w;
    \\    if (DOF_TRANSPARENT != 0 && s.a >= 99.0) {
    \\        w = centerReach;
    \\    } else {
    \\#ifdef DOF_OPTICS
    \\        float sCoc = opticsCocPx(s.a, opticsFocusM(p.xy));
    \\#else
    \\        float sCoc = clamp(cocK - cocKF / max(0.05, s.a), -uMaxCocPx, uMaxCocPx);
    \\#endif
    \\        vec2 ts = clamp(caS3 * sCoc + (abs(sCoc) * (1.0 / 3.0) + 0.5 - rP3), 0.0, 1.0);
    \\        vec2 sampleReach = ts * ts * (3.0 - 2.0 * ts);
    \\        if (DOF_TRANSPARENT != 0 && centerEmpty) {
    \\            w = sampleReach;
    \\        } else {
    \\            w = (sCoc < -0.5 && s.a < nearA) ? sampleReach
    \\              : ((s.a < frontA) ? centerReach * sampleReach : centerReach);
    \\        }
    \\    }
    \\    acc += s.rgb * w.xyx;
    \\    totalW += w;
    \\    if (DOF_TRANSPARENT != 0) {
    \\        float wg = w.y;
    \\        if (wg > 0.0001) {
    \\            accCov += textureLod(uCoverageTex, p.xy, 0.0).r * wg;
    \\            totalCovW += wg;
    \\        }
    \\    }
    \\}
    \\#endif
    \\
    \\#if DOF_FAST_PATH
    \\const vec2 GA_ROT = vec2(-0.7373688780783197, 0.6754902942615238);
    \\
    \\// Plane-interior fast taps: every texel the bilinear footprint can touch was written by the
    \\// UI plane, whose view depth is analytic (1/depth is affine in screen uv), so only the compact
    \\// R11G11B10F radiance copy is fetched. The texel-scaled spiral direction advances by a constant
    \\// (anisotropically scaled) golden-angle rotation M; q = tap index + radial jitter.
    \\// Per-pixel weight specialisations from the plane's 1/depth bound over the tap disk:
    \\//   S: neither near-field nor in-front branch can fire -> purely radial weight
    \\//   Y: only the near-field (sampleReach) branch can fire
    \\//   M: only the in-front (centerReach * sampleReach) branch can fire
    \\//   F: general
    \\// Far taps (> 24 px) read the half-resolution level.
    \\void dofTapS(inout float q, inout vec2 d, vec2 d0, float qEnd, float fTaps, vec3 M, float r3Scale, float lod, vec2 cReach3,
    \\        inout vec3 acc, inout vec2 totalW) {
    \\    float sq = sqrt(q);
    \\    vec2 uv = clamp(vUv + d * sq, vec2(0.0005), vec2(0.9995));
    \\    float rP3 = sq * r3Scale;
    \\    vec3 c = textureLod(uGatherTex, uv, lod).rgb;
    \\    vec2 tc = clamp(cReach3 - rP3, 0.0, 1.0);
    \\    vec2 w = tc * tc * (3.0 - 2.0 * tc);
    \\    acc += c * w.xyx;
    \\    totalW += w;
    \\    q += 1.0;
    \\    d = vec2(M.x * d.x - M.y * d.y, M.z * d.x + M.x * d.y);
    \\    if (q >= qEnd) { q -= fTaps; d = d0; }
    \\}
    \\
    \\void dofTapY(inout float q, inout vec2 d, vec2 d0, float qEnd, float fTaps, vec3 M, float r3Scale, float lod, vec2 cReach3, vec3 rawP, float T1, vec2 kN,
    \\        inout vec3 acc, inout vec2 totalW) {
    \\    float sq = sqrt(q);
    \\    vec2 uv = clamp(vUv + d * sq, vec2(0.0005), vec2(0.9995));
    \\    float rP3 = sq * r3Scale;
    \\    vec3 c = textureLod(uGatherTex, uv, lod).rgb;
    \\    // Only the near-field branch can fire; there sCoc < -0.5 so |sCoc| = -sCoc.
    \\    float raw = dot(uv, rawP.xy) + rawP.z;
    \\    float sCoc = max(raw, -uMaxCocPx);
    \\    vec2 t = clamp((raw < T1) ? (kN * sCoc + (0.5 - rP3)) : (cReach3 - rP3), 0.0, 1.0);
    \\    vec2 w = t * t * (3.0 - 2.0 * t);
    \\    acc += c * w.xyx;
    \\    totalW += w;
    \\    q += 1.0;
    \\    d = vec2(M.x * d.x - M.y * d.y, M.z * d.x + M.x * d.y);
    \\    if (q >= qEnd) { q -= fTaps; d = d0; }
    \\}
    \\
    \\void dofTapM(inout float q, inout vec2 d, vec2 d0, float qEnd, float fTaps, vec3 M, float r3Scale, float lod, vec2 cReach3, vec3 rawP, float T2, vec2 caS3,
    \\        inout vec3 acc, inout vec2 totalW) {
    \\    float sq = sqrt(q);
    \\    vec2 uv = clamp(vUv + d * sq, vec2(0.0005), vec2(0.9995));
    \\    float rP3 = sq * r3Scale;
    \\    vec3 c = textureLod(uGatherTex, uv, lod).rgb;
    \\    // Only the in-front branch can fire: w = centerReach * (c2 ? sampleReach : 1).
    \\    float raw = dot(uv, rawP.xy) + rawP.z;
    \\    float sCoc = clamp(raw, -uMaxCocPx, uMaxCocPx);
    \\    vec2 ts = (raw < T2) ? clamp(caS3 * sCoc + (abs(sCoc) * (1.0 / 3.0) + 0.5 - rP3), 0.0, 1.0) : vec2(1.0);
    \\    vec2 tc = clamp(cReach3 - rP3, 0.0, 1.0);
    \\    vec2 w = (tc * tc * (3.0 - 2.0 * tc)) * (ts * ts * (3.0 - 2.0 * ts));
    \\    acc += c * w.xyx;
    \\    totalW += w;
    \\    q += 1.0;
    \\    d = vec2(M.x * d.x - M.y * d.y, M.z * d.x + M.x * d.y);
    \\    if (q >= qEnd) { q -= fTaps; d = d0; }
    \\}
    \\
    \\void dofTapF(inout float q, inout vec2 d, vec2 d0, float qEnd, float fTaps, vec3 M, float r3Scale, float lod, float cocK, float cocKF, vec2 caS3, vec2 cReach3, float izNear, float izFront,
    \\        inout vec3 acc, inout vec2 totalW) {
    \\    float sq = sqrt(q);
    \\    vec2 uv = clamp(vUv + d * sq, vec2(0.0005), vec2(0.9995));
    \\    float rP3 = sq * r3Scale;
    \\    vec3 c = textureLod(uGatherTex, uv, lod).rgb;
    \\    float iz = dot(uv, uInvZ.xy) + uInvZ.z;
    \\    float sCoc = clamp(cocK - cocKF * min(iz, 20.0), -uMaxCocPx, uMaxCocPx);
    \\    vec2 ts = clamp(caS3 * sCoc + (abs(sCoc) * (1.0 / 3.0) + 0.5 - rP3), 0.0, 1.0);
    \\    vec2 sampleReach = ts * ts * (3.0 - 2.0 * ts);
    \\    vec2 tc = clamp(cReach3 - rP3, 0.0, 1.0);
    \\    vec2 centerReach = tc * tc * (3.0 - 2.0 * tc);
    \\    vec2 w = (sCoc < -0.5 && iz > izNear) ? sampleReach
    \\           : ((iz > izFront) ? centerReach * sampleReach : centerReach);
    \\    acc += c * w.xyx;
    \\    totalW += w;
    \\    q += 1.0;
    \\    d = vec2(M.x * d.x - M.y * d.y, M.z * d.x + M.x * d.y);
    \\    if (q >= qEnd) { q -= fTaps; d = d0; }
    \\}
    \\#endif
    \\
    \\void main() {
    \\#ifdef DOF_OPTICS
    \\    vec2 ndc = (vUv - 0.5) * uFrameNdc;
    \\    float ndcLen = length(ndc);
    \\    gCatsEye = vec3(ndc / max(ndcLen, 1e-4), uCatsEye * 0.55 * smoothstep(0.15, 1.2, ndcLen));
    \\#endif
    \\    vec4 center = texture(uSceneTex, vUv);
    \\    float centerCov = (DOF_TRANSPARENT != 0) ? texture(uCoverageTex, vUv).r : 1.0;
    \\    bool centerEmpty = (DOF_TRANSPARENT != 0) && (center.a >= 99.0);
    \\    float centerCoc = centerEmpty ? 0.0 : computeSignedCocRadiusPx(center.a);
    \\    float absCenterCoc = abs(centerCoc);
    \\    float normCoc = (uMaxCocPx > 0.001) ? (centerCoc / uMaxCocPx) : 0.0;
    \\
    \\    ivec2 tileCoord = clamp(ivec2(gl_FragCoord.xy) / 16, ivec2(0), uTileSize - ivec2(1));
    \\    vec4 tile = texelFetch(uTileTex, tileCoord, 0);
    \\    float tileMaxAbs = tile.x;
    \\    float tileMaxNear = tile.y;
    \\    float tileHasPlane = (fract(tile.w * 0.5) > 0.25) ? 1.0 : 0.0;
    \\    // Transparent backdrop with no geometry anywhere in reach: every tap is exactly zero.
    \\    // Guarded by uFastPath != 0 so clamped flag dilation (> 16 tiles) never skips distant geometry.
    \\    if (DOF_TRANSPARENT != 0 && uFastPath != 0 && tile.w < 0.5) {
    \\        outDof = vec4(0.0, 0.0, 0.0, normCoc);
    \\        outDofCov = 0.0;
    \\        return;
    \\    }
    \\
    \\    if (centerEmpty) {
    \\        // Empty transparent space has no physical surface at depth=100; evaluate the plane's
    \\        // analytic CoC at vUv (bounded to actual geometry CoC in reach) so coverage and color
    \\        // weights stay continuous across the plane's silhouette edge for near and far blur.
    \\        float planeInvZ = dot(vUv, uInvZ.xy) + uInvZ.z;
    \\        float bgAbsCoc = tileMaxAbs;
    \\        float bgSign = (tileMaxNear > 0.0) ? -1.0 : 1.0;
    \\        if (dot(uInvZ, uInvZ) > 0.0 && planeInvZ > 0.01) {
    \\            float planeCoc = computeSignedCocRadiusPx(1.0 / planeInvZ);
    \\            bgAbsCoc = clamp(abs(planeCoc), tileMaxNear, tileMaxAbs);
    \\            bgSign = (planeCoc < 0.0) ? -1.0 : 1.0;
    \\        }
    \\        centerCoc = bgSign * bgAbsCoc;
    \\        absCenterCoc = bgAbsCoc;
    \\        normCoc = (uMaxCocPx > 0.001) ? (centerCoc / uMaxCocPx) : 0.0;
    \\    }
    \\
    \\    // Tile-safe early-out:
    \\    // 1. Pure smooth cyclorama background with zero UI plane inside blur radius
    \\    // 2. Sharp region with zero near-field bokeh bleed possible
    \\    float maxRadius = centerEmpty
    \\        ? (tileMaxAbs * (1.0 + uAxialCA))
    \\        : max(absCenterCoc * (1.0 + uAxialCA), tileMaxNear * (1.0 + uAxialCA));
    \\    if (uMaxCocPx < 0.25 || uTapCount <= 1 || maxRadius < 0.35 || (tileHasPlane < 0.5 && DOF_TRANSPARENT == 0)) {
    \\        outDof = vec4(center.rgb, normCoc);
    \\        outDofCov = centerCov;
    \\        return;
    \\    }
    \\
    \\    // Adaptive tap count proportional to actual search radius (eliminates transition-band
    \\    // undersampling while accelerating tight-blur tiles).
    \\    float radFrac = clamp(maxRadius / max(1.0, uMaxCocPx * 0.45), 0.14, 1.0);
    \\    int localTaps = clamp(int(ceil(float(uTapCount) * radFrac)), min(24, uTapCount), uTapCount);
    \\    float fTaps = float(localTaps);
    \\
    \\    // Jitter BOTH angle and radial step deterministically to eliminate pixel-grid crawling.
    \\    // Subtract overscan margin so interior output pixels receive the exact same IGN sequence.
    \\    vec2 fragBase = gl_FragCoord.xy - vec2(uOverscanPx);
    \\    float angleJitter = ign(fragBase) * 6.2831853;
    \\    float radJitter = ign(fragBase + vec2(17.3, 9.1));
    \\
    \\    // Fast macro lens axial CA: magenta in front of focus, subtle green behind focus.
    \\    // R and B share the same CA scale, so reach & weights are tracked as (rb, g) pairs.
    \\    const float K3 = 1.0 / 3.0;
    \\    float cSgn = sign(centerCoc);
    \\    vec2 cReach3 = vec2(absCenterCoc) * (vec2(1.0) + uAxialCA * vec2(-cSgn, cSgn)) * K3 + 0.5;
    \\    vec2 caS3 = vec2(-uAxialCA, uAxialCA) * K3;
    \\
    \\    // Thin-lens CoC as cocK - cocKF / depth
    \\    float denomL = max(0.01, uApertureFstop * max(0.02, uFocusDistanceM - uFocalLengthM));
    \\    float cocK = 0.5 * (uFocalLengthM * uFocalLengthM / denomL) * (uViewportHeight / SENSOR_HEIGHT_M);
    \\    float cocKF = cocK * uFocusDistanceM;
    \\
    \\    float frontA = center.a - 0.015;
    \\    float nearA = center.a - 0.005;
    \\
    \\    vec3 acc = center.rgb;
    \\    vec2 totalW = vec2(1.0);
    \\    float accCov = centerCov;
    \\    float totalCovW = 1.0;
    \\#if DOF_MULTI_FG
    \\    vec3 fgAcc = vec3(0.0);
    \\    vec2 fgW = vec2(0.0);
    \\    vec2 fgArea = vec2(0.0);
    \\    float fgCovAcc = 0.0;
    \\    float fgCovW = 0.0;
    \\#endif
    \\
    \\#if DOF_FAST_PATH
    \\    // Coherence-ordered traversal: start the golden-angle spiral at index m so that every
    \\    // lane of a SIMD group fetches tap k near the same absolute angle. The tap set (and each
    \\    // tap's exact position/weight) is unchanged; only the summation order differs.
    \\    // M_ALIGN[b] = argmin_{|m| <= 17} |wrap(m * GOLDEN_ANGLE + angleJitter)| for jitter bin b.
    \\    int mBest = M_ALIGN[clamp(int(angleJitter * (128.0 / 6.2831853)), 0, 127)];
    \\    int i = mBest - localTaps * int(floor(float(mBest) / fTaps));
    \\    if (i < 0) i += localTaps;
    \\    if (i >= localTaps) i -= localTaps;
    \\    int k = 0;
    \\    float jA = angleJitter;
    \\
    \\    // Plane-interior tiles (dilated min coverage: > 0 opaque, == 1 transparent) take the fast path.
    \\    bool fastPath = uFastPath != 0 && tile.z > ((DOF_TRANSPARENT != 0) ? 0.999 : 0.001);
    \\    if (fastPath) {
    \\        float rScale = maxRadius * inversesqrt(fTaps);
    \\        vec2 uvScale = rScale * uTexelSize;
    \\        float r3Scale = rScale * K3;
    \\        float th0 = 0.5 * GOLDEN_ANGLE + jA;
    \\        vec2 d0 = vec2(cos(th0), sin(th0)) * uvScale;
    \\        float thS = (float(i) + 0.5) * GOLDEN_ANGLE + jA;
    \\        vec2 d = vec2(cos(thS), sin(thS)) * uvScale;
    \\        float aspT = uTexelSize.x / uTexelSize.y;
    \\        vec3 M = vec3(GA_ROT.x, GA_ROT.y * aspT, GA_ROT.y / aspT);
    \\        float q = float(i) + radJitter;
    \\        float qEnd = fTaps + radJitter - 0.5;
    \\        float qLod = 64.0 / (r3Scale * r3Scale);  // far taps (rPx > 24) read mip 1
    \\        float izNear = (nearA > 0.0) ? 1.0 / nearA : 1e30;
    \\        float izFront = (frontA > 0.0) ? 1.0 / frontA : 1e30;
    \\        // Bounds of the tap disk (+ bilinear footprint): edge clamping and plane 1/depth maximum.
    \\        vec2 hExt = (maxRadius + 1.0) * uTexelSize;
    \\        bool inside = all(greaterThanEqual(vUv - hExt, vec2(0.0005))) && all(lessThanEqual(vUv + hExt, vec2(0.9995)));
    \\        float izMax;
    \\        if (inside) {
    \\            izMax = dot(vUv, uInvZ.xy) + uInvZ.z + (maxRadius + 1.0) * length(uInvZ.xy * uTexelSize);
    \\        } else {
    \\            vec2 lo = clamp(vUv - hExt, vec2(0.0005), vec2(0.9995));
    \\            vec2 hi = clamp(vUv + hExt, vec2(0.0005), vec2(0.9995));
    \\            izMax = uInvZ.z + max(uInvZ.x * lo.x, uInvZ.x * hi.x) + max(uInvZ.y * lo.y, uInvZ.y * hi.y);
    \\        }
    \\        izMax = izMax * 1.0001 + 1e-6;
    \\        bool c2Possible = izMax >= izFront;
    \\        bool c1Possible = izMax >= izNear && cocK - cocKF * min(izMax, 20.0) <= -0.4999;
    \\        // Specialised modes drop the 20 m^-1 depth floor, exact when it would clamp to -maxCoc anyway.
    \\        bool noFloor = cocK - 20.0 * cocKF <= -uMaxCocPx;
    \\        vec3 rawP = vec3(-cocKF * uInvZ.xy, cocK - cocKF * uInvZ.z);
    \\        float T1 = (uMaxCocPx > 0.5) ? min(-0.5, cocK - cocKF * izNear) : -1e30;
    \\        float T2 = cocK - cocKF * izFront;
    \\        vec2 kN = caS3 - vec2(K3);
    \\        if (!c1Possible && !c2Possible) {
    \\            for (int it = 0; it < 64; ++it) {
    \\                if (k + 4 > localTaps) break;
    \\                float lod = (q > qLod) ? 1.0 : 0.0;
    \\                dofTapS(q, d, d0, qEnd, fTaps, M, r3Scale, lod, cReach3, acc, totalW);
    \\                dofTapS(q, d, d0, qEnd, fTaps, M, r3Scale, lod, cReach3, acc, totalW);
    \\                dofTapS(q, d, d0, qEnd, fTaps, M, r3Scale, lod, cReach3, acc, totalW);
    \\                dofTapS(q, d, d0, qEnd, fTaps, M, r3Scale, lod, cReach3, acc, totalW);
    \\                k += 4;
    \\            }
    \\            for (int r = 0; r < 4; ++r) {
    \\                if (k >= localTaps) break;
    \\                float lod = (q > qLod) ? 1.0 : 0.0;
    \\                dofTapS(q, d, d0, qEnd, fTaps, M, r3Scale, lod, cReach3, acc, totalW);
    \\                k++;
    \\            }
    \\        } else if (noFloor && !c2Possible) {
    \\            for (int it = 0; it < 64; ++it) {
    \\                if (k + 4 > localTaps) break;
    \\                float lod = (q > qLod) ? 1.0 : 0.0;
    \\                dofTapY(q, d, d0, qEnd, fTaps, M, r3Scale, lod, cReach3, rawP, T1, kN, acc, totalW);
    \\                dofTapY(q, d, d0, qEnd, fTaps, M, r3Scale, lod, cReach3, rawP, T1, kN, acc, totalW);
    \\                dofTapY(q, d, d0, qEnd, fTaps, M, r3Scale, lod, cReach3, rawP, T1, kN, acc, totalW);
    \\                dofTapY(q, d, d0, qEnd, fTaps, M, r3Scale, lod, cReach3, rawP, T1, kN, acc, totalW);
    \\                k += 4;
    \\            }
    \\            for (int r = 0; r < 4; ++r) {
    \\                if (k >= localTaps) break;
    \\                float lod = (q > qLod) ? 1.0 : 0.0;
    \\                dofTapY(q, d, d0, qEnd, fTaps, M, r3Scale, lod, cReach3, rawP, T1, kN, acc, totalW);
    \\                k++;
    \\            }
    \\        } else if (noFloor && !c1Possible) {
    \\            for (int it = 0; it < 64; ++it) {
    \\                if (k + 4 > localTaps) break;
    \\                float lod = (q > qLod) ? 1.0 : 0.0;
    \\                dofTapM(q, d, d0, qEnd, fTaps, M, r3Scale, lod, cReach3, rawP, T2, caS3, acc, totalW);
    \\                dofTapM(q, d, d0, qEnd, fTaps, M, r3Scale, lod, cReach3, rawP, T2, caS3, acc, totalW);
    \\                dofTapM(q, d, d0, qEnd, fTaps, M, r3Scale, lod, cReach3, rawP, T2, caS3, acc, totalW);
    \\                dofTapM(q, d, d0, qEnd, fTaps, M, r3Scale, lod, cReach3, rawP, T2, caS3, acc, totalW);
    \\                k += 4;
    \\            }
    \\            for (int r = 0; r < 4; ++r) {
    \\                if (k >= localTaps) break;
    \\                float lod = (q > qLod) ? 1.0 : 0.0;
    \\                dofTapM(q, d, d0, qEnd, fTaps, M, r3Scale, lod, cReach3, rawP, T2, caS3, acc, totalW);
    \\                k++;
    \\            }
    \\        } else {
    \\            for (int it = 0; it < 64; ++it) {
    \\                if (k + 4 > localTaps) break;
    \\                float lod = (q > qLod) ? 1.0 : 0.0;
    \\                dofTapF(q, d, d0, qEnd, fTaps, M, r3Scale, lod, cocK, cocKF, caS3, cReach3, izNear, izFront, acc, totalW);
    \\                dofTapF(q, d, d0, qEnd, fTaps, M, r3Scale, lod, cocK, cocKF, caS3, cReach3, izNear, izFront, acc, totalW);
    \\                dofTapF(q, d, d0, qEnd, fTaps, M, r3Scale, lod, cocK, cocKF, caS3, cReach3, izNear, izFront, acc, totalW);
    \\                dofTapF(q, d, d0, qEnd, fTaps, M, r3Scale, lod, cocK, cocKF, caS3, cReach3, izNear, izFront, acc, totalW);
    \\                k += 4;
    \\            }
    \\            for (int r = 0; r < 4; ++r) {
    \\                if (k >= localTaps) break;
    \\                float lod = (q > qLod) ? 1.0 : 0.0;
    \\                dofTapF(q, d, d0, qEnd, fTaps, M, r3Scale, lod, cocK, cocKF, caS3, cReach3, izNear, izFront, acc, totalW);
    \\                k++;
    \\            }
    \\        }
    \\        outDof = vec4(acc / totalW.xyx, normCoc);
    \\        outDofCov = 1.0;
    \\        return;
    \\    }
    \\
    \\    for (int it = 0; it < 64; ++it) {
    \\        if (k + 4 > localTaps) break;
    \\        int i0 = i;
    \\        int i1 = i0 + 1; if (i1 >= localTaps) i1 = 0;
    \\        int i2 = i1 + 1; if (i2 >= localTaps) i2 = 0;
    \\        int i3 = i2 + 1; if (i3 >= localTaps) i3 = 0;
    \\        vec3 p0 = dofTapPos(i0, radJitter, fTaps, maxRadius, jA);
    \\        vec3 p1 = dofTapPos(i1, radJitter, fTaps, maxRadius, jA);
    \\        vec3 p2 = dofTapPos(i2, radJitter, fTaps, maxRadius, jA);
    \\        vec3 p3 = dofTapPos(i3, radJitter, fTaps, maxRadius, jA);
    \\        vec4 s0 = textureLod(uSceneTex, p0.xy, 0.0);
    \\        vec4 s1 = textureLod(uSceneTex, p1.xy, 0.0);
    \\        vec4 s2 = textureLod(uSceneTex, p2.xy, 0.0);
    \\        vec4 s3 = textureLod(uSceneTex, p3.xy, 0.0);
    \\#if DOF_MULTI_FG
    \\        dofAccum(s0, p0, cocK, cocKF, caS3, cReach3, nearA, frontA, maxRadius, fTaps, centerEmpty, acc, totalW, accCov, totalCovW, fgAcc, fgW, fgArea, fgCovAcc, fgCovW);
    \\        dofAccum(s1, p1, cocK, cocKF, caS3, cReach3, nearA, frontA, maxRadius, fTaps, centerEmpty, acc, totalW, accCov, totalCovW, fgAcc, fgW, fgArea, fgCovAcc, fgCovW);
    \\        dofAccum(s2, p2, cocK, cocKF, caS3, cReach3, nearA, frontA, maxRadius, fTaps, centerEmpty, acc, totalW, accCov, totalCovW, fgAcc, fgW, fgArea, fgCovAcc, fgCovW);
    \\        dofAccum(s3, p3, cocK, cocKF, caS3, cReach3, nearA, frontA, maxRadius, fTaps, centerEmpty, acc, totalW, accCov, totalCovW, fgAcc, fgW, fgArea, fgCovAcc, fgCovW);
    \\#else
    \\        dofAccum(s0, p0, cocK, cocKF, caS3, cReach3, nearA, frontA, centerEmpty, acc, totalW, accCov, totalCovW);
    \\        dofAccum(s1, p1, cocK, cocKF, caS3, cReach3, nearA, frontA, centerEmpty, acc, totalW, accCov, totalCovW);
    \\        dofAccum(s2, p2, cocK, cocKF, caS3, cReach3, nearA, frontA, centerEmpty, acc, totalW, accCov, totalCovW);
    \\        dofAccum(s3, p3, cocK, cocKF, caS3, cReach3, nearA, frontA, centerEmpty, acc, totalW, accCov, totalCovW);
    \\#endif
    \\        i = i3 + 1; if (i >= localTaps) i = 0;
    \\        k += 4;
    \\    }
    \\    for (int r = 0; r < 4; ++r) {
    \\        if (k >= localTaps) break;
    \\        vec3 p0 = dofTapPos(i, radJitter, fTaps, maxRadius, jA);
    \\        vec4 s0 = textureLod(uSceneTex, p0.xy, 0.0);
    \\#if DOF_MULTI_FG
    \\        dofAccum(s0, p0, cocK, cocKF, caS3, cReach3, nearA, frontA, maxRadius, fTaps, centerEmpty, acc, totalW, accCov, totalCovW, fgAcc, fgW, fgArea, fgCovAcc, fgCovW);
    \\#else
    \\        dofAccum(s0, p0, cocK, cocKF, caS3, cReach3, nearA, frontA, centerEmpty, acc, totalW, accCov, totalCovW);
    \\#endif
    \\        i++; if (i >= localTaps) i = 0;
    \\        k++;
    \\    }
    \\#else
    \\    for (int idx = 0; idx < 256; ++idx) {
    \\        if (idx >= localTaps) break;
    \\        vec3 p0 = dofTapPos(idx, radJitter, fTaps, maxRadius, angleJitter);
    \\        vec4 s0 = textureLod(uSceneTex, p0.xy, 0.0);
    \\#if DOF_MULTI_FG
    \\        dofAccum(s0, p0, cocK, cocKF, caS3, cReach3, nearA, frontA, maxRadius, fTaps, centerEmpty, acc, totalW, accCov, totalCovW, fgAcc, fgW, fgArea, fgCovAcc, fgCovW);
    \\#else
    \\        dofAccum(s0, p0, cocK, cocKF, caS3, cReach3, nearA, frontA, centerEmpty, acc, totalW, accCov, totalCovW);
    \\#endif
    \\    }
    \\#endif
    \\
    \\#if DOF_MULTI_FG
    \\    vec3 bgCol = acc / totalW.xyx;
    \\    vec2 fgAlpha = clamp(fgArea, vec2(0.0), vec2(1.0));
    \\    vec3 fgCol = fgAcc / max(fgW.xyx, vec3(1e-5));
    \\    outDof = vec4(mix(bgCol, fgCol, fgAlpha.xyx), normCoc);
    \\    if (DOF_TRANSPARENT != 0) {
    \\        float bgCov = accCov / totalCovW;
    \\        float fgCov = (fgCovW > 1e-5) ? (fgCovAcc / fgCovW) : bgCov;
    \\        outDofCov = mix(bgCov, fgCov, fgAlpha.y);
    \\    } else {
    \\        outDofCov = 1.0;
    \\    }
    \\#else
    \\    outDof = vec4(acc / totalW.xyx, normCoc);
    \\    outDofCov = (DOF_TRANSPARENT != 0) ? (accCov / totalCovW) : 1.0;
    \\#endif
    \\}
;

/// Opaque-background DoF (coverage gather compiled out).
pub const DOF_FRAG = GLSL_HEADER ++ "#define DOF_TRANSPARENT 0\n#define DOF_FAST_PATH 1\n#define DOF_MULTI_FG 0\n" ++ DOF_FRAG_BODY;
/// Transparent-background DoF (also gathers straight-alpha plane coverage).
pub const DOF_FRAG_TRANSPARENT = GLSL_HEADER ++ "#define DOF_TRANSPARENT 1\n#define DOF_FAST_PATH 1\n#define DOF_MULTI_FG 0\n" ++ DOF_FRAG_BODY;
/// Multi-object foreground-bleed-separated DoF variants (lazily linked only for multi-object stages).
pub const DOF_FRAG_MULTI = GLSL_HEADER ++ "#define DOF_TRANSPARENT 0\n#define DOF_FAST_PATH 0\n#define DOF_MULTI_FG 1\n" ++ DOF_FRAG_BODY;
pub const DOF_FRAG_MULTI_TRANSPARENT = GLSL_HEADER ++ "#define DOF_TRANSPARENT 1\n#define DOF_FAST_PATH 0\n#define DOF_MULTI_FG 1\n" ++ DOF_FRAG_BODY;
/// Compact single-loop DoF variants for Apple Software Renderer (avoids multi-second GLVM sync-JIT).
pub const DOF_FRAG_COMPACT = GLSL_HEADER ++ "#define DOF_TRANSPARENT 0\n#define DOF_FAST_PATH 0\n#define DOF_MULTI_FG 0\n" ++ DOF_FRAG_BODY;
pub const DOF_FRAG_TRANSPARENT_COMPACT = GLSL_HEADER ++ "#define DOF_TRANSPARENT 1\n#define DOF_FAST_PATH 0\n#define DOF_MULTI_FG 0\n" ++ DOF_FRAG_BODY;
/// v0.5 optics: tilted focus plane, anamorphic and bladed bokeh, cat's-eye vignetting. Linked only for
/// stages that use one of them. Always the exact single-loop gather: the fast path assumes a round
/// aperture and a focus distance that is constant across the frame.
/// Indexed by [multi-object][transparent].
pub const DOF_FRAG_OPTICS = [2][2][]const u8{
    .{ dofOptics("0", "0"), dofOptics("1", "0") },
    .{ dofOptics("0", "1"), dofOptics("1", "1") },
};

fn dofOptics(comptime transparent: []const u8, comptime multi: []const u8) []const u8 {
    return GLSL_HEADER ++ "#define DOF_TRANSPARENT " ++ transparent ++ "\n#define DOF_FAST_PATH 0\n#define DOF_MULTI_FG " ++ multi ++ "\n" ++
        DOF_OPTICS_GLSL ++ DOF_FRAG_BODY;
}

/// Deterministic linear HDR + coverage subframe accumulator for shutter motion blur.
/// Runs only when `film.shutter_angle_deg > 0` and `shutter_samples > 1` on moving frames.
pub const SHUTTER_ACCUM_FRAG = GLSL_HEADER ++
    \\in vec2 vUv;
    \\uniform sampler2D uPrevDof;
    \\uniform sampler2D uPrevCov;
    \\uniform sampler2D uCurrDof;
    \\uniform sampler2D uCurrCov;
    \\uniform int uFirst;
    \\uniform float uScale;
    \\layout(location = 0) out vec4 outDof;
    \\layout(location = 1) out float outCov;
    \\void main() {
    \\    vec4 curDof = textureLod(uCurrDof, vUv, 0.0);
    \\    float curCov = textureLod(uCurrCov, vUv, 0.0).r;
    \\    if (uFirst != 0) {
    \\        outDof = curDof * uScale;
    \\        outCov = curCov * uScale;
    \\    } else {
    \\        vec4 prevDof = textureLod(uPrevDof, vUv, 0.0);
    \\        float prevCov = textureLod(uPrevCov, vUv, 0.0).r;
    \\        outDof = (prevDof + curDof) * uScale;
    \\        outCov = (prevCov + curCov) * uScale;
    \\    }
    \\}
;

pub const BLOOM_PREFILTER_FRAG = GLSL_HEADER ++
    \\in vec2 vUv;
    \\uniform sampler2D uDofTex;
    \\uniform vec2 uSrcTexelSize;
    \\uniform float uThreshold;
    \\out vec4 outBloom;
    \\
    \\float luma(vec3 c) { return dot(c, vec3(0.2126, 0.7152, 0.0722)); }
    \\
    \\float safeFinite1(float x) {
    \\    return (isnan(x) || isinf(x)) ? 0.0 : x;
    \\}
    \\
    \\vec3 safeFinite(vec3 c) {
    \\    return vec3(safeFinite1(c.x), safeFinite1(c.y), safeFinite1(c.z));
    \\}
    \\
    \\vec3 softThreshold(vec3 c, float thresh) {
    \\    float br = max(c.r, max(c.g, c.b));
    \\    float knee = max(0.001, thresh * 0.38);
    \\    float soft = clamp(br - thresh + knee, 0.0, 2.0 * knee);
    \\    soft = (soft * soft) / (4.0 * knee);
    \\    float contrib = max(soft, br - thresh) / max(br, 0.0001);
    \\    return c * max(contrib, 0.0);
    \\}
    \\
    \\void main() {
    \\    vec2 o = uSrcTexelSize;
    \\    vec3 c0 = max(safeFinite(texture(uDofTex, vUv + vec2(-o.x, -o.y)).rgb), vec3(0.0));
    \\    vec3 c1 = max(safeFinite(texture(uDofTex, vUv + vec2( o.x, -o.y)).rgb), vec3(0.0));
    \\    vec3 c2 = max(safeFinite(texture(uDofTex, vUv + vec2(-o.x,  o.y)).rgb), vec3(0.0));
    \\    vec3 c3 = max(safeFinite(texture(uDofTex, vUv + vec2( o.x,  o.y)).rgb), vec3(0.0));
    \\
    \\    float w0 = 1.0 / (1.0 + luma(c0));
    \\    float w1 = 1.0 / (1.0 + luma(c1));
    \\    float w2 = 1.0 / (1.0 + luma(c2));
    \\    float w3 = 1.0 / (1.0 + luma(c3));
    \\    vec3 avg = (c0 * w0 + c1 * w1 + c2 * w2 + c3 * w3) / (w0 + w1 + w2 + w3);
    \\
    \\    outBloom = vec4(softThreshold(avg, uThreshold), 1.0);
    \\}
;

pub const BLOOM_DOWN_FRAG = GLSL_HEADER ++
    \\in vec2 vUv;
    \\uniform sampler2D uSrcTex;
    \\uniform vec2 uSrcTexelSize;
    \\out vec4 outColor;
    \\void main() {
    \\    vec2 o = uSrcTexelSize * 0.5;
    \\    vec3 s = 0.25 * (
    \\        texture(uSrcTex, vUv + vec2(-o.x, -o.y)).rgb +
    \\        texture(uSrcTex, vUv + vec2( o.x, -o.y)).rgb +
    \\        texture(uSrcTex, vUv + vec2(-o.x,  o.y)).rgb +
    \\        texture(uSrcTex, vUv + vec2( o.x,  o.y)).rgb
    \\    );
    \\    outColor = vec4(s, 1.0);
    \\}
;

pub const BLOOM_BLUR_FRAG = GLSL_HEADER ++
    \\in vec2 vUv;
    \\uniform sampler2D uSrcTex;
    \\uniform vec2 uDirection;
    \\out vec4 outColor;
    \\void main() {
    \\    // 9-tap bilinear-optimized Gaussian kernel (kept <= 1.6 texels/step to prevent ghosting)
    \\    vec3 sum = texture(uSrcTex, vUv).rgb * 0.2270270270;
    \\    sum += texture(uSrcTex, vUv + uDirection * 1.3846153846).rgb * 0.3162162162;
    \\    sum += texture(uSrcTex, vUv - uDirection * 1.3846153846).rgb * 0.3162162162;
    \\    sum += texture(uSrcTex, vUv + uDirection * 3.2307692308).rgb * 0.0702702703;
    \\    sum += texture(uSrcTex, vUv - uDirection * 3.2307692308).rgb * 0.0702702703;
    \\    outColor = vec4(sum, 1.0);
    \\}
;

/// v0.5 HDR10 (PQ) and HLG encoding of linear Rec.709, where 1.0 is SDR white. Shared by Pass 4 and 4b
/// so title cards land on the same paper white as the scene.
const HDR_GLSL =
    \\#define HDR_MODE 1
    \\uniform int uHdrTransfer;      // 1 = PQ (SMPTE ST 2084), 2 = HLG (ITU-R BT.2100)
    \\uniform float uPaperWhiteNits; // Display light of linear 1.0
    \\
    \\vec3 hdrEncode(vec3 lin) {
    \\    vec3 rec2020 = vec3(dot(lin, vec3(0.6274040, 0.3292820, 0.0433136)),
    \\                        dot(lin, vec3(0.0690970, 0.9195400, 0.0113612)),
    \\                        dot(lin, vec3(0.0163916, 0.0880132, 0.8955950)));
    \\    vec3 nits = max(rec2020, vec3(0.0)) * uPaperWhiteNits;
    \\    if (uHdrTransfer == 1) {
    \\        // Delivery declares a 1000-nit mastering display. Above 800 nits all channels roll off
    \\        // together towards that peak; everything below keeps its exact light level.
    \\        float peakNits = max(nits.r, max(nits.g, nits.b));
    \\        if (peakNits > 800.0) {
    \\            float over = peakNits - 800.0;
    \\            nits *= (800.0 + 200.0 * (over / (over + 200.0))) / peakNits;
    \\        }
    \\        const float M1 = 2610.0 / 16384.0;
    \\        const float M2 = 2523.0 / 4096.0 * 128.0;
    \\        const float C1 = 3424.0 / 4096.0;
    \\        const float C2 = 2413.0 / 4096.0 * 32.0;
    \\        const float C3 = 2392.0 / 4096.0 * 32.0;
    \\        vec3 p = pow(clamp(nits / 10000.0, 0.0, 1.0), vec3(M1));
    \\        return pow((C1 + C2 * p) / (1.0 + C3 * p), vec3(M2));
    \\    }
    \\    // HLG carries scene light. Undo the nominal 1000-nit display's system gamma of 1.2, so the
    \\    // picture shows at the same brightness as the PQ version and 203 nits is 75% signal (BT.2408).
    \\    vec3 disp = nits / 1000.0;
    \\    float y = dot(disp, vec3(0.2627, 0.6780, 0.0593));
    \\    vec3 e = disp * pow(max(y, 1e-6), -1.0 / 6.0);
    \\    // Above about 820 nits all channels roll off together towards the format's peak.
    \\    const float KNEE = 0.85;
    \\    float peak = max(e.r, max(e.g, e.b));
    \\    if (peak > KNEE) {
    \\        float over = peak - KNEE;
    \\        e *= (KNEE + (1.0 - KNEE) * (over / (over + 1.0 - KNEE))) / peak;
    \\    }
    \\    vec3 lo = sqrt(3.0 * e);
    \\    vec3 hi = 0.17883277 * log(max(12.0 * e - 0.28466892, vec3(1e-4))) + 0.55991073;
    \\    return clamp(mix(lo, hi, step(vec3(1.0 / 12.0), e)), 0.0, 1.0);
    \\}
    \\
;

const COMPOSITE_FRAG_BODY =
    \\in vec2 vUv;
    \\
    \\uniform sampler2D uDofTex;
    \\uniform sampler2D uDofCovTex;
    \\uniform sampler2D uBloomTightTex; // 1/4 res crisp UI glow
    \\uniform sampler2D uBloomWideTex;  // 1/8 res wide emissive halation
    \\uniform float uBloomIntensity;
    \\uniform float uExposureEv;
    \\uniform float uHighlightShoulder;
    \\uniform float uVignette;
    \\uniform float uGrainAmount;
    \\uniform float uGrainSize;
    \\uniform float uChromaticAberration;
    \\uniform uint uFrameIndex;
    \\uniform uint uSeed;
    \\uniform int uTransparentBg;
    \\uniform float uAspect;
    \\uniform vec2 uCropScale;
    \\uniform vec2 uCropOffset;
    \\#if FILM_LUT
    \\uniform highp sampler3D uLutTex;  // sRGB in, sRGB out; red along x
    \\uniform float uLutSize;
    \\uniform float uLutStrength;
    \\uniform vec3 uLutMin;
    \\uniform vec3 uLutMax;
    \\#endif
    \\
    \\out vec4 outColor;
    \\
    \\vec3 uiHighlightShoulder(vec3 x, float knee) {
    \\    vec3 over = max(x - vec3(knee), vec3(0.0));
    \\    float headroom = max(0.05, 1.0 - knee);
    \\    vec3 compressed = vec3(knee) + headroom * (over / (over + vec3(headroom)));
    \\    return mix(x, compressed, step(vec3(knee), x));
    \\}
    \\
    \\#ifdef HUE_SHOULDER
    \\// Same roll-off driven by the brightest channel and applied to all three, so colors keep their hue.
    \\vec3 uiHighlightShoulderHuePreserving(vec3 hdr, float shoulder) {
    \\    float peak = max(hdr.r, max(hdr.g, hdr.b));
    \\    if (peak <= shoulder || shoulder >= 0.999) return hdr;
    \\    float over = peak - shoulder;
    \\    float cPeak = shoulder + (1.0 - shoulder) * (over / (over + 1.0 - shoulder));
    \\    return hdr * (cPeak / peak);
    \\}
    \\#endif
    \\
    \\vec3 linearToSrgb(vec3 lin) {
    \\    vec3 c = clamp(lin, 0.0, 1.0);
    \\    vec3 lo = c * 12.92;
    \\    vec3 hi = 1.055 * pow(max(c, vec3(0.0031308)), vec3(1.0 / 2.4)) - 0.055;
    \\    return mix(lo, hi, step(vec3(0.0031308), c));
    \\}
    \\
    \\#ifdef HDR_MODE
    \\vec3 srgbToLinear(vec3 c) {
    \\    return mix(c / 12.92, pow((c + 0.055) / 1.055, vec3(2.4)), step(vec3(0.04045), c));
    \\}
    \\#endif
    \\
    \\float pcgHash(uvec2 p, uint frameIdx, uint seed) {
    \\    uint h = p.x * 374761393u + p.y * 668265263u + frameIdx * 2246822519u + seed * 3266489917u;
    \\    h = (h ^ (h >> 13u)) * 1274126177u;
    \\    h = h ^ (h >> 16u);
    \\    return float(h) * (1.0 / 4294967295.0);
    \\}
    \\
    \\// Smooth triangular-distributed value noise (non-blocky above grain_size 1.0)
    \\float filmGrain(vec2 fragCoord, float grainSize, uint frameIdx, uint seed) {
    \\    vec2 p = fragCoord / max(0.5, grainSize);
    \\    vec2 ip = floor(p);
    \\    vec2 fp = fract(p);
    \\    fp = fp * fp * (3.0 - 2.0 * fp);
    \\    uvec2 u0 = uvec2(max(ip, vec2(0.0)));
    \\    float n00 = pcgHash(u0, frameIdx, seed);
    \\    float n10 = pcgHash(u0 + uvec2(1u, 0u), frameIdx, seed);
    \\    float n01 = pcgHash(u0 + uvec2(0u, 1u), frameIdx, seed);
    \\    float n11 = pcgHash(u0 + uvec2(1u, 1u), frameIdx, seed);
    \\    float v1 = mix(mix(n00, n10, fp.x), mix(n01, n11, fp.x), fp.y);
    \\    float v2 = pcgHash(u0 + uvec2(31u, 17u), frameIdx ^ 0x9e3779b9u, seed);
    \\    return (v1 + v2) - 1.0; // triangular [-1..+1], zero mean
    \\}
    \\
    \\void main() {
    \\    vec2 sceneUv = vUv * uCropScale + uCropOffset;
    \\    vec3 dof;
    \\    if (uChromaticAberration > 0.0005) {
    \\        vec2 radial = vUv - 0.5;
    \\        float r2 = dot(radial, radial);
    \\        vec2 caShift = radial * r2 * uChromaticAberration * 0.012 * uCropScale;
    \\        dof.r = texture(uDofTex, clamp(sceneUv + caShift, vec2(0.0005), vec2(0.9995))).r;
    \\        dof.g = texture(uDofTex, sceneUv).g;
    \\        dof.b = texture(uDofTex, clamp(sceneUv - caShift, vec2(0.0005), vec2(0.9995))).b;
    \\    } else {
    \\        dof = texture(uDofTex, sceneUv).rgb;
    \\    }
    \\
    \\    vec3 bloom = vec3(0.0);
    \\    if (uBloomIntensity > 0.0001) {
    \\        vec3 bloomTight = texture(uBloomTightTex, sceneUv).rgb;
    \\        vec3 bloomWide = texture(uBloomWideTex, sceneUv).rgb;
    \\        bloom = (bloomTight * 0.65 + bloomWide * 0.55) * uBloomIntensity;
    \\    }
    \\
    \\    float alpha = 1.0;
    \\    vec3 hdr;
    \\    if (uTransparentBg != 0) {
    \\        // Un-premultiply before shoulder & sRGB encode -> true straight RGBA for PNG/ProRes 4444
    \\        float cov = texture(uDofCovTex, sceneUv).r;
    \\        float bloomAlpha = clamp(max(bloom.r, max(bloom.g, bloom.b)) * 0.85, 0.0, 1.0);
    \\        alpha = clamp(cov + bloomAlpha * (1.0 - cov), 0.0, 1.0);
    \\        hdr = (alpha > 1e-4) ? ((dof + bloom) / alpha) * exp2(uExposureEv) : vec3(0.0);
    \\    } else {
    \\        hdr = (dof + bloom) * exp2(uExposureEv);
    \\        vec2 centered = (vUv - 0.5) * vec2(min(uAspect, 1.8) * 0.78, 1.0);
    \\        float vig = 1.0 - uVignette * clamp(dot(centered, centered) * 1.45, 0.0, 0.92);
    \\        hdr *= vig;
    \\    }
    \\
    \\#ifdef HDR_MODE
    \\    // No highlight shoulder: it exists to fit highlights under SDR white, and here they have room.
    \\    vec3 scene = clamp(hdr, 0.0, 1e4);
    \\#if FILM_LUT
    \\    // A .cube maps SDR display values. Colors up to white go through it unchanged from SDR; brighter
    \\    // ones are graded at the brightest SDR version of their hue and get their intensity back after.
    \\    float headroom = max(1.0, max(scene.r, max(scene.g, scene.b)));
    \\    vec3 sdr = linearToSrgb(scene / headroom);
    \\    vec3 lutPos = clamp((sdr - uLutMin) / (uLutMax - uLutMin), 0.0, 1.0);
    \\    vec3 lutCol = textureLod(uLutTex, (lutPos * (uLutSize - 1.0) + 0.5) / uLutSize, 0.0).rgb;
    \\    scene = srgbToLinear(clamp(mix(sdr, lutCol, uLutStrength), 0.0, 1.0)) * headroom;
    \\#endif
    \\    vec3 signal = hdrEncode(scene);
    \\    if (uGrainAmount > 0.0001) {
    \\        // The SDR grain, measured against paper white's share of the signal range.
    \\        float paper = hdrEncode(vec3(1.0)).g;
    \\        float g = filmGrain(gl_FragCoord.xy, max(1.0, uGrainSize), uFrameIndex, uSeed);
    \\        float luma = dot(signal, vec3(0.2627, 0.6780, 0.0593)) / paper;
    \\        float weight = mix(0.85, 0.25, smoothstep(0.2, 0.95, luma));
    \\        signal += vec3(g * uGrainAmount * 0.55 * weight * paper);
    \\    } else {
    \\        // +/-0.5 LSB of the 10-bit delivery
    \\        signal += vec3((pcgHash(uvec2(gl_FragCoord.xy), uFrameIndex, uSeed) - 0.5) / 1023.0);
    \\    }
    \\    outColor = vec4(clamp(signal, 0.0, 1.0), alpha);
    \\#else
    \\#ifdef HUE_SHOULDER
    \\    vec3 graded = uiHighlightShoulderHuePreserving(max(hdr, vec3(0.0)), uHighlightShoulder);
    \\#else
    \\    vec3 graded = uiHighlightShoulder(max(hdr, vec3(0.0)), uHighlightShoulder);
    \\#endif
    \\    vec3 srgb = linearToSrgb(graded);
    \\#if FILM_LUT
    \\    // The first and last LUT entries sit on texel centres, half a texel in from the texture's edge.
    \\    vec3 lutPos = clamp((srgb - uLutMin) / (uLutMax - uLutMin), 0.0, 1.0);
    \\    vec3 lutCol = textureLod(uLutTex, (lutPos * (uLutSize - 1.0) + 0.5) / uLutSize, 0.0).rgb;
    \\    srgb = clamp(mix(srgb, lutCol, uLutStrength), 0.0, 1.0);
    \\#endif
    \\
    \\    if (uGrainAmount > 0.0001) {
    \\        float g = filmGrain(gl_FragCoord.xy, max(1.0, uGrainSize), uFrameIndex, uSeed);
    \\        float luma = dot(srgb, vec3(0.2126, 0.7152, 0.0722));
    \\        // Film grain reads strongest in shadows/midtones, cleanly disappears in peak whites
    \\        float weight = mix(0.85, 0.25, smoothstep(0.2, 0.95, luma));
    \\        srgb = clamp(srgb + vec3(g * uGrainAmount * 0.55 * weight), 0.0, 1.0);
    \\    } else {
    \\        // Subtle +/-0.5 LSB dither prevents 8-bit cyclorama banding when grain is disabled
    \\        float d = (pcgHash(uvec2(gl_FragCoord.xy), uFrameIndex, uSeed) - 0.5) / 255.0;
    \\        srgb = clamp(srgb + vec3(d), 0.0, 1.0);
    \\    }
    \\
    \\    outColor = vec4(srgb, alpha);
    \\#endif
    \\}
;

pub const COMPOSITE_FRAG = GLSL_HEADER ++ "#define FILM_LUT 0\n" ++ COMPOSITE_FRAG_BODY;
/// `COMPOSITE_FRAG` with a display-space 3D LUT between the grade and the grain.
pub const COMPOSITE_FRAG_LUT = GLSL_HEADER ++ "#define FILM_LUT 1\n" ++ COMPOSITE_FRAG_BODY;
/// `film.shoulder_mode == "hue_preserving"`, without and with a LUT.
pub const COMPOSITE_FRAG_HUE = [2][]const u8{
    GLSL_HEADER ++ "#define FILM_LUT 0\n#define HUE_SHOULDER 1\n" ++ COMPOSITE_FRAG_BODY,
    GLSL_HEADER ++ "#define FILM_LUT 1\n#define HUE_SHOULDER 1\n" ++ COMPOSITE_FRAG_BODY,
};
/// PQ/HLG output for `Pipeline.renderSceneHdr`, without and with a LUT.
pub const COMPOSITE_FRAG_HDR = [2][]const u8{
    GLSL_HEADER ++ "#define FILM_LUT 0\n" ++ HDR_GLSL ++ COMPOSITE_FRAG_BODY,
    GLSL_HEADER ++ "#define FILM_LUT 1\n" ++ HDR_GLSL ++ COMPOSITE_FRAG_BODY,
};

/// Screen-space plate quad: two triangles from `gl_VertexID`, no vertex buffer.
pub const SCREEN_PLATE_VERT = GLSL_HEADER ++
    \\uniform vec2 uCenter;  // NDC
    \\uniform vec2 uAxisX;   // NDC half-extent vectors (rolled, aspect-corrected)
    \\uniform vec2 uAxisY;
    \\uniform vec2 uInflate; // Extra margin for the anti-aliased edge, as a multiple of each half-extent
    \\out vec2 vUv;          // Panel uv, v = 0 at the top
    \\void main() {
    \\    vec2 corner = vec2((gl_VertexID == 1 || gl_VertexID == 2 || gl_VertexID == 4) ? 1.0 : -1.0,
    \\                       (gl_VertexID == 2 || gl_VertexID == 4 || gl_VertexID == 5) ? 1.0 : -1.0);
    \\    corner *= uInflate;
    \\    vUv = vec2(corner.x * 0.5 + 0.5, 0.5 - corner.y * 0.5);
    \\    gl_Position = vec4(uCenter + uAxisX * corner.x + uAxisY * corner.y, 0.0, 1.0);
    \\}
;

/// Composites one screen-space plate over the graded film, in display (sRGB) space like a design
/// tool would. Opaque films use fixed-function blending; transparent films hold straight alpha,
/// which needs the destination in the shader (`uDstTex`).
pub const SCREEN_PLATE_FRAG = GLSL_HEADER ++ SCREEN_PLATE_BODY;
/// The same over a PQ/HLG frame: the plate's white is paper white, and edges and fades blend in the
/// transfer function's signal space.
pub const SCREEN_PLATE_FRAG_HDR = GLSL_HEADER ++ HDR_GLSL ++ SCREEN_PLATE_BODY;

const SCREEN_PLATE_BODY =
    \\in vec2 vUv;
    \\uniform sampler2D uFrameCurr;
    \\uniform sampler2D uFrameNext;
    \\uniform sampler2D uMaskTex;
    \\uniform sampler2D uDstTex;
    \\uniform float uTransitionMix;
    \\uniform int uUseTextureAlpha;
    \\uniform int uHasMask;
    \\uniform int uStraightDst;
    \\uniform vec4 uUvRect;
    \\uniform vec2 uUvInset;
    \\uniform float uOpacity;
    \\uniform vec2 uPlatePx;       // Plate size in output pixels
    \\uniform float uCornerPx;
    \\out vec4 outColor;
    \\
    \\vec3 linearToSrgb(vec3 lin) {
    \\    vec3 c = clamp(lin, 0.0, 1.0);
    \\    vec3 lo = c * 12.92;
    \\    vec3 hi = 1.055 * pow(max(c, vec3(0.0031308)), vec3(1.0 / 2.4)) - 0.055;
    \\    return mix(lo, hi, step(vec3(0.0031308), c));
    \\}
    \\
    \\void main() {
    \\    vec2 dUdx = dFdx(vUv);
    \\    vec2 dUdy = dFdy(vUv);
    \\    vec2 span = uUvRect.zw - uUvRect.xy;
    \\    vec2 uv = mix(uUvRect.xy, uUvRect.zw, clamp(vUv, uUvInset, vec2(1.0) - uUvInset));
    \\    vec4 tex0 = textureGrad(uFrameCurr, uv, dUdx * span, dUdy * span);
    \\    vec4 tex1 = (uTransitionMix > 0.001) ? textureGrad(uFrameNext, uv, dUdx * span, dUdy * span) : tex0;
    \\    vec3 lin = mix(tex0.rgb, tex1.rgb, uTransitionMix);
    \\    float texAlpha = 1.0;
    \\    if (uUseTextureAlpha != 0) {
    \\        texAlpha = mix(tex0.a, tex1.a, uTransitionMix);
    \\        if (uTransitionMix > 0.001 && texAlpha > 1e-4) {
    \\            lin = mix(tex0.rgb * tex0.a, tex1.rgb * tex1.a, uTransitionMix) / texAlpha;
    \\        }
    \\    }
    \\
    \\    // One-pixel box-filtered edge: pixel-aligned plates stay perfectly sharp.
    \\    float r = min(uCornerPx, 0.5 * min(uPlatePx.x, uPlatePx.y));
    \\    vec2 q = abs((vUv - 0.5) * uPlatePx) - 0.5 * uPlatePx + vec2(r);
    \\    float d = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
    \\    float cov = clamp(0.5 - d, 0.0, 1.0);
    \\    float mask = (uHasMask != 0) ? textureGrad(uMaskTex, clamp(vUv, 0.0, 1.0), dUdx, dUdy).r : 1.0;
    \\    // Discard sub-LSB edge coverage (e.g. ~1e-6 interpolation dust at d == 0.5 on Mesa llvmpipe)
    \\    // so transparent pixels outside the plate are never overwritten with nonzero RGB and 0 alpha.
    \\    float a = clamp(cov * texAlpha * mask * uOpacity, 0.0, 1.0);
    \\    if (a <= 1e-4) discard;
    \\#ifdef HDR_MODE
    \\    vec3 srgb = hdrEncode(lin);
    \\#else
    \\    vec3 srgb = linearToSrgb(lin);
    \\#endif
    \\
    \\    if (uStraightDst != 0) {
    \\        vec4 dst = texelFetch(uDstTex, ivec2(gl_FragCoord.xy), 0);
    \\        float dstA = dst.a * (1.0 - a);
    \\        float outA = a + dstA;
    \\        outColor = (outA > 1e-4) ? vec4((srgb * a + dst.rgb * dstA) / outA, outA) : vec4(0.0);
    \\        return;
    \\    }
    \\    outColor = vec4(srgb, a);
    \\}
;

pub const PASSES_FRAG = GLSL_HEADER ++
    \\in vec2 vUv;
    \\
    \\uniform sampler2D uSceneTex;
    \\uniform sampler2D uDofTex;
    \\uniform sampler2D uBloomTex;
    \\uniform sampler2D uFinalTex;
    \\uniform float uFocusDistanceM;
    \\uniform vec2 uViewportRes;
    \\uniform vec2 uCropScale;
    \\uniform vec2 uCropOffset;
    \\
    \\out vec4 outColor;
    \\
    \\vec3 linearToSrgb(vec3 lin) {
    \\    vec3 c = clamp(lin, 0.0, 1.0);
    \\    vec3 lo = c * 12.92;
    \\    vec3 hi = 1.055 * pow(max(c, vec3(0.0031308)), vec3(1.0 / 2.4)) - 0.055;
    \\    return mix(lo, hi, step(vec3(0.0031308), c));
    \\}
    \\
    \\vec3 tonemapQuick(vec3 x) {
    \\    return linearToSrgb(x / (1.0 + x * 0.25));
    \\}
    \\
    \\void main() {
    \\    vec2 grid = vec2(3.0, 2.0);
    \\    float colF = floor(vUv.x * 3.0);
    \\    float rowF = (vUv.y >= 0.5) ? 0.0 : 1.0;
    \\    int cellIdx = int(rowF) * 3 + int(colF);
    \\
    \\    vec2 cellUv = vec2(fract(vUv.x * 3.0), fract(vUv.y * 2.0));
    \\
    \\    vec2 pxInCell = cellUv * (uViewportRes / grid);
    \\    vec2 cellSize = uViewportRes / grid;
    \\    if (pxInCell.x < 1.5 || pxInCell.x > cellSize.x - 1.5 ||
    \\        pxInCell.y < 1.5 || pxInCell.y > cellSize.y - 1.5) {
    \\        outColor = vec4(0.14, 0.15, 0.18, 1.0);
    \\        return;
    \\    }
    \\
    \\    // Preserve full 16:9 frame aspect inside each 3x2 cell (cell aspect = 2/3 of viewport aspect)
    \\    cellUv.y = (cellUv.y - 0.5) * 1.5 + 0.5;
    \\    if (cellUv.y < 0.0 || cellUv.y > 1.0) {
    \\        outColor = vec4(0.045, 0.050, 0.062, 1.0);
    \\        return;
    \\    }
    \\
    \\    vec2 sceneUv = cellUv * uCropScale + uCropOffset;
    \\    vec3 rgb = vec3(0.0);
    \\    if (cellIdx == 0) {
    \\        rgb = tonemapQuick(textureLod(uSceneTex, sceneUv, 0.0).rgb);
    \\    } else if (cellIdx == 1) {
    \\        float depth = textureLod(uSceneTex, sceneUv, 0.0).a;
    \\        float dNear = max(0.05, uFocusDistanceM * 0.72);
    \\        float dFar  = uFocusDistanceM * 1.38;
    \\        float v = 1.0 - clamp((depth - dNear) / max(0.05, dFar - dNear), 0.0, 1.0);
    \\        rgb = vec3(v * 0.92, v * 0.95, v);
    \\    } else if (cellIdx == 2) {
    \\        float coc = textureLod(uDofTex, sceneUv, 0.0).a;
    \\        float nearAmt = clamp(-coc, 0.0, 1.0);
    \\        float farAmt  = clamp( coc, 0.0, 1.0);
    \\        float cocDist = coc * 18.0;
    \\        float sharpRing = exp(-cocDist * cocDist);
    \\        rgb = vec3(0.10, 0.72, 0.98) * nearAmt +
    \\              vec3(0.98, 0.54, 0.14) * farAmt +
    \\              vec3(0.16, 0.92, 0.56) * sharpRing * 0.55;
    \\    } else if (cellIdx == 3) {
    \\        rgb = tonemapQuick(textureLod(uDofTex, sceneUv, 0.0).rgb);
    \\    } else if (cellIdx == 4) {
    \\        rgb = linearToSrgb(textureLod(uBloomTex, sceneUv, 0.0).rgb * 2.5);
    \\    } else {
    \\        rgb = textureLod(uFinalTex, cellUv, 0.0).rgb;
    \\    }
    \\
    \\    outColor = vec4(rgb, 1.0);
    \\}
;

pub fn compileProgram(vert_src: []const u8, frag_src: []const u8, label: []const u8) !gl.GLuint {
    const vs = try compileStage(gl.GL_VERTEX_SHADER, vert_src, label);
    defer gl.glDeleteShader(vs);
    const fs = try compileStage(gl.GL_FRAGMENT_SHADER, frag_src, label);
    defer gl.glDeleteShader(fs);

    const prog = gl.glCreateProgram();
    gl.glAttachShader(prog, vs);
    gl.glAttachShader(prog, fs);
    gl.glLinkProgram(prog);

    var ok: gl.GLint = 0;
    gl.glGetProgramiv(prog, gl.GL_LINK_STATUS, &ok);
    if (ok == 0) {
        var log_buf: [2048]u8 = undefined;
        var log_len: gl.GLsizei = 0;
        gl.glGetProgramInfoLog(prog, log_buf.len, &log_len, &log_buf);
        std.log.err("GL link error [{s}]: {s}", .{ label, log_buf[0..@intCast(@max(0, log_len))] });
        gl.glDeleteProgram(prog);
        return error.ShaderLinkFailed;
    }
    return prog;
}

fn compileStage(stage_type: gl.GLenum, src: []const u8, label: []const u8) !gl.GLuint {
    const sh = gl.glCreateShader(stage_type);
    const ptr: [*c]const gl.GLchar = @ptrCast(src.ptr);
    const len: gl.GLint = @intCast(src.len);
    gl.glShaderSource(sh, 1, &ptr, &len);
    gl.glCompileShader(sh);

    var ok: gl.GLint = 0;
    gl.glGetShaderiv(sh, gl.GL_COMPILE_STATUS, &ok);
    if (ok == 0) {
        var log_buf: [2048]u8 = undefined;
        var log_len: gl.GLsizei = 0;
        gl.glGetShaderInfoLog(sh, log_buf.len, &log_len, &log_buf);
        const kind_name = if (stage_type == gl.GL_VERTEX_SHADER) "vert" else "frag";
        std.log.err("GL compile error [{s}.{s}]: {s}", .{ label, kind_name, log_buf[0..@intCast(@max(0, log_len))] });
        gl.glDeleteShader(sh);
        return error.ShaderCompileFailed;
    }
    return sh;
}
