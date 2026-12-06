const std = @import("std");
const gl_mod = @import("gl.zig");
const gl = gl_mod.c;

pub const FULLSCREEN_VERT =
    \\#version 300 es
    \\precision highp float;
    \\out vec2 vUv;
    \\void main() {
    \\    vec2 pos = vec2((gl_VertexID == 1) ? 3.0 : -1.0, (gl_VertexID == 2) ? 3.0 : -1.0);
    \\    vUv = pos * 0.5 + 0.5;
    \\    gl_Position = vec4(pos, 0.0, 1.0);
    \\}
;

pub const BG_FRAG =
    \\#version 300 es
    \\precision highp float;
    \\in vec2 vUv;
    \\uniform int uBgMode;          // 0=void, 1=cyclorama, 2=transparent
    \\uniform vec3 uBgColor;
    \\uniform vec3 uCycInner;
    \\uniform vec3 uCycOuter;
    \\uniform float uAspect;
    \\layout(location = 0) out vec4 outScene;
    \\layout(location = 1) out float outCoverage;
    \\void main() {
    \\    vec3 col = uBgColor;
    \\    if (uBgMode == 1) {
    \\        vec2 p = (vUv - vec2(0.5, 0.44)) * vec2(uAspect, 1.0);
    \\        float r = length(p);
    \\        float t = smoothstep(0.0, 1.05, r);
    \\        col = mix(uCycInner, uCycOuter, t);
    \\    } else if (uBgMode == 2) {
    \\        col = vec3(0.0);
    \\    }
    \\    // Alpha stores camera-space linear depth in meters (far sentinel for backdrop)
    \\    outScene = vec4(col, 1000.0);
    \\    outCoverage = 0.0;
    \\}
;

pub const WINDOW_VERT =
    \\#version 300 es
    \\precision highp float;
    \\layout(location = 0) in vec2 aPos; // [-0.5 .. +0.5]
    \\layout(location = 1) in vec2 aUv;  // [0..1], v=0 top
    \\uniform vec2 uPlaneSize;           // world width, height in meters
    \\uniform mat4 uView;
    \\uniform mat4 uProj;
    \\out vec2 vUv;
    \\out vec3 vWorldPos;
    \\out float vViewDepth;
    \\void main() {
    \\    vec3 worldPos = vec3(aPos.x * uPlaneSize.x, aPos.y * uPlaneSize.y, 0.0);
    \\    vec4 viewPos = uView * vec4(worldPos, 1.0);
    \\    vUv = aUv;
    \\    vWorldPos = worldPos;
    \\    vViewDepth = -viewPos.z;
    \\    gl_Position = uProj * viewPos;
    \\}
;

pub const WINDOW_FRAG =
    \\#version 300 es
    \\precision highp float;
    \\in vec2 vUv;
    \\in vec3 vWorldPos;
    \\in float vViewDepth;
    \\
    \\uniform sampler2D uFrameCurr;
    \\uniform sampler2D uFrameNext;
    \\uniform float uTransitionMix;
    \\
    \\uniform vec2 uPlaneSize;
    \\uniform vec2 uVirtualRes;
    \\uniform int uSubpixelLayout;    // 0=none, 1=rgb, 2=bgr, 3=oled
    \\uniform float uSubpixelStrength;
    \\uniform float uSubpixelGain;
    \\uniform float uPixelGap;
    \\
    \\uniform vec3 uCameraPos;
    \\uniform float uGlassReflectivity;
    \\uniform float uGlassRoughness;
    \\uniform float uLightPoolIntensity;
    \\uniform vec3 uLightPoolPos;
    \\uniform vec2 uLightPoolSpread;
    \\uniform vec3 uLightPoolColor;
    \\uniform float uCornerRadiusNorm; // radius relative to plane height
    \\uniform float uBezelNorm;        // anodized rim width relative to plane height
    \\
    \\uniform int uBgMode;
    \\uniform vec3 uBgColor;
    \\uniform vec3 uCycInner;
    \\uniform vec3 uCycOuter;
    \\uniform vec2 uViewportRes;
    \\
    \\layout(location = 0) out vec4 outScene;
    \\layout(location = 1) out float outCoverage;
    \\
    \\vec3 srgbToLinear(vec3 s) {
    \\    vec3 lo = s / 12.92;
    \\    vec3 hi = pow((s + 0.055) / 1.055, vec3(2.4));
    \\    return mix(lo, hi, step(vec3(0.04045), s));
    \\}
    \\
    \\float sdRoundedBox(vec2 p, vec2 b, float r) {
    \\    vec2 q = abs(p) - b + vec2(r);
    \\    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
    \\}
    \\
    \\float pulseIntegral(float x, float lo, float hi) {
    \\    float n = floor(x);
    \\    float f = fract(x);
    \\    return n * (hi - lo) + clamp(f - lo, 0.0, hi - lo);
    \\}
    \\
    \\// Exact 1D box-filtered periodic pulse integral: zero Moire aliasing at any zoom level.
    \\float filteredPulse(float x, float fw, float lo, float hi) {
    \\    float halfW = clamp(fw * 0.5, 0.002, 0.5);
    \\    return (pulseIntegral(x + halfW, lo, hi) - pulseIntegral(x - halfW, lo, hi)) / (2.0 * halfW);
    \\}
    \\
    \\vec3 evalSubpixelMask(vec2 px, vec2 fw, int layoutMode, float gap) {
    \\    if (layoutMode == 0) return vec3(1.0);
    \\    float gY = clamp(gap * 0.5, 0.0, 0.35);
    \\    float yMask = filteredPulse(px.y, fw.y, gY, 1.0 - gY);
    \\
    \\    float gX = clamp(gap * 0.22, 0.0, 0.10);
    \\    float s0 = filteredPulse(px.x, fw.x, 0.0000 + gX, 0.3333 - gX);
    \\    float s1 = filteredPulse(px.x, fw.x, 0.3333 + gX, 0.6667 - gX);
    \\    float s2 = filteredPulse(px.x, fw.x, 0.6667 + gX, 1.0000 - gX);
    \\
    \\    if (layoutMode == 1) {
    \\        // LCD RGB vertical stripes
    \\        return vec3(s0, s1, s2) * yMask;
    \\    } else if (layoutMode == 2) {
    \\        // LCD BGR vertical stripes
    \\        return vec3(s2, s1, s0) * yMask;
    \\    } else {
    \\        // OLED subpixels: deeper black matrix & slightly wider green emitter aperture
    \\        float oy = clamp(gap * 0.72 + 0.06, 0.06, 0.38);
    \\        float oR = filteredPulse(px.x, fw.x, 0.04, 0.28) * filteredPulse(px.y, fw.y, oy, 1.0 - oy);
    \\        float oG = filteredPulse(px.x, fw.x, 0.36, 0.64) * filteredPulse(px.y, fw.y, oy * 0.85, 1.0 - oy * 0.85) * 1.06;
    \\        float oB = filteredPulse(px.x, fw.x, 0.72, 0.96) * filteredPulse(px.y, fw.y, oy, 1.0 - oy);
    \\        return vec3(oR, oG, oB);
    \\    }
    \\}
    \\
    \\vec3 sampleStudioEnv(vec3 R, float roughness) {
    \\    // Analytic darkroom softbox reflection: soft overhead strip + cool side falloff
    \\    float overhead = smoothstep(0.10 - roughness * 0.25, 0.85, R.y);
    \\    float softboxX = exp(-pow(R.x * (2.2 - roughness * 1.1), 2.0));
    \\    float softbox = overhead * (0.28 + 0.72 * softboxX);
    \\    vec3 keyCol = vec3(0.95, 0.97, 1.04) * softbox * 0.75;
    \\    vec3 horizon = vec3(0.06, 0.07, 0.09) * exp(-abs(R.y) * 4.0);
    \\    return keyCol + horizon;
    \\}
    \\
    \\vec3 evalBackdrop(vec2 screenUv) {
    \\    if (uBgMode == 2) return vec3(0.0);
    \\    if (uBgMode == 0) return uBgColor;
    \\    float asp = uViewportRes.x / max(1.0, uViewportRes.y);
    \\    vec2 p = (screenUv - vec2(0.5, 0.44)) * vec2(asp, 1.0);
    \\    return mix(uCycInner, uCycOuter, smoothstep(0.0, 1.05, length(p)));
    \\}
    \\
    \\void main() {
    \\    // Rounded-corner SDF in aspect-corrected plane space (height = 1.0)
    \\    float planeAspect = uPlaneSize.x / max(0.001, uPlaneSize.y);
    \\    vec2 boxP = vec2((vUv.x - 0.5) * planeAspect, vUv.y - 0.5);
    \\    vec2 halfExt = vec2(0.5 * planeAspect, 0.5);
    \\    float d = sdRoundedBox(boxP, halfExt, uCornerRadiusNorm);
    \\    float aa = max(fwidth(d), 0.0005);
    \\    float edgeAlpha = 1.0 - smoothstep(-aa * 0.5, aa * 0.5, d);
    \\    if (edgeAlpha <= 0.002) discard;
    \\
    \\    // Sample @4x uncompressed UI frame(s) and decode to linear light
    \\    vec3 s0 = texture(uFrameCurr, vUv).rgb;
    \\    vec3 s1 = (uTransitionMix > 0.001) ? texture(uFrameNext, vUv).rgb : s0;
    \\    vec3 rawLin = mix(srgbToLinear(s0), srgbToLinear(s1), uTransitionMix);
    \\
    \\    // Virtual display pixel grid + analytically box-filtered RGB/OLED subpixel mask
    \\    vec2 px = vUv * uVirtualRes;
    \\    vec2 fw = max(fwidth(px), vec2(0.0005));
    \\    float pxFootprint = max(fw.x, fw.y);
    \\    // Anti-shimmer fade on pullback (zero Moire shimmer at every distance)
    \\    float subpixelVis = 1.0 - smoothstep(0.10, 0.30, pxFootprint);
    \\
    \\    vec3 mask = evalSubpixelMask(px, fw, uSubpixelLayout, uPixelGap);
    \\    vec3 maskedLin = rawLin * mask * uSubpixelGain;
    \\    vec3 panelLin = mix(rawLin, maskedLin, subpixelVis * uSubpixelStrength);
    \\
    \\    // Crisp anodized glass bezel + directional overhead chamfer catchlight
    \\    if (uBezelNorm > 0.0001) {
    \\        float bezelMask = smoothstep(-uBezelNorm - aa, -uBezelNorm + aa, d);
    \\        float innerRim = exp(-pow((d + uBezelNorm * 0.45) / max(aa * 1.4, uBezelNorm * 0.22), 2.0));
    \\        float topCatch = smoothstep(0.35, -0.45, boxP.y) * 0.14 + 0.04;
    \\        vec3 bezelCol = vec3(0.032, 0.036, 0.044) + vec3(innerRim * topCatch) * uLightPoolColor;
    \\        panelLin = mix(panelLin, bezelCol, bezelMask * 0.90);
    \\    }
    \\
    \\    // Glass surface shading: Gaussian overhead light pool + Schlick Fresnel sheen
    \\    vec3 N = vec3(0.0, 0.0, 1.0);
    \\    vec3 V = normalize(uCameraPos - vWorldPos);
    \\    float ndotv = max(dot(N, V), 0.0);
    \\    float fresnel = 0.04 + 0.96 * pow(1.0 - ndotv, 5.0);
    \\    vec3 R = reflect(-V, N);
    \\
    \\    // Analytic Gaussian overhead light pool projected onto the display glass
    \\    vec2 poolDelta = (vWorldPos.xy - uLightPoolPos.xy) / max(vec2(0.05), uLightPoolSpread);
    \\    float lightPool = exp(-dot(poolDelta, poolDelta));
    \\    // Specular highlight component from overhead light position
    \\    vec3 L = normalize(uLightPoolPos - vWorldPos);
    \\    vec3 H = normalize(L + V);
    \\    float specPow = mix(96.0, 14.0, uGlassRoughness);
    \\    float spec = pow(max(dot(N, H), 0.0), specPow) * (0.25 + 0.75 * fresnel);
    \\
    \\    vec3 envRefl = sampleStudioEnv(R, uGlassRoughness) * uGlassReflectivity * fresnel;
    \\    vec3 overheadGlow = uLightPoolColor * uLightPoolIntensity * (lightPool * (0.045 + 0.28 * fresnel) + spec * 0.35);
    \\
    \\    vec3 radiance = panelLin + envRefl + overheadGlow;
    \\
    \\    // Anti-alias rounded outer corners cleanly against backdrop without corrupting depth alpha
    \\    if (edgeAlpha < 0.998 && uBgMode != 2) {
    \\        vec3 bg = evalBackdrop(gl_FragCoord.xy / uViewportRes);
    \\        radiance = mix(bg, radiance, edgeAlpha);
    \\    } else if (uBgMode == 2) {
    \\        radiance *= edgeAlpha;
    \\    }
    \\
    \\    outScene = vec4(radiance, vViewDepth);
    \\    outCoverage = edgeAlpha;
    \\}
;

pub const DOF_FRAG =
    \\#version 300 es
    \\precision highp float;
    \\in vec2 vUv;
    \\
    \\uniform sampler2D uSceneTex;     // RGB = linear HDR, A = view depth (m)
    \\uniform sampler2D uCoverageTex;  // R = plane coverage
    \\uniform vec2 uTexelSize;         // 1.0 / resolution
    \\uniform float uViewportHeight;
    \\uniform float uFocalLengthM;     // focal_length_mm * 0.001
    \\uniform float uApertureFstop;
    \\uniform float uFocusDistanceM;
    \\uniform float uMaxCocPx;         // scaled to current output height
    \\uniform int uTapCount;           // 48-64 interactive, 256 final 4K
    \\
    \\layout(location = 0) out vec4 outDof; // RGB = DoF HDR, A = normalized signed CoC [-1..1]
    \\layout(location = 1) out float outDofCov;
    \\
    \\const float GOLDEN_ANGLE = 2.399963229728653;
    \\const float SENSOR_HEIGHT_M = 0.024;
    \\
    \\float computeSignedCocPx(float depthM) {
    \\    // Background sentinel gets gentle far blur instead of extreme infinity spike
    \\    float d = (depthM > 500.0) ? (uFocusDistanceM * 4.0) : max(0.05, depthM);
    \\    float denom = max(0.01, uApertureFstop * max(0.02, uFocusDistanceM - uFocalLengthM));
    \\    float cocMeters = (uFocalLengthM * uFocalLengthM / denom) * ((d - uFocusDistanceM) / d);
    \\    float cocPx = cocMeters * (uViewportHeight / SENSOR_HEIGHT_M);
    \\    return clamp(cocPx, -uMaxCocPx, uMaxCocPx);
    \\}
    \\
    \\// Deterministic Interleaved Gradient Noise (Jimenez) for artifact-free bokeh disc rotation
    \\float ign(vec2 p) {
    \\    return fract(52.9829189 * fract(dot(p, vec2(0.06711056, 0.00583715))));
    \\}
    \\
    \\void main() {
    \\    vec4 center = texture(uSceneTex, vUv);
    \\    float centerCov = texture(uCoverageTex, vUv).r;
    \\    float centerCoc = computeSignedCocPx(center.a);
    \\    float absCenterCoc = abs(centerCoc);
    \\    float normCoc = (uMaxCocPx > 0.001) ? (centerCoc / uMaxCocPx) : 0.0;
    \\
    \\    if (uMaxCocPx < 0.25 || uTapCount <= 1) {
    \\        outDof = vec4(center.rgb, normCoc);
    \\        outDofCov = centerCov;
    \\        return;
    \\    }
    \\
    \\    vec3 acc = center.rgb;
    \\    float accCov = centerCov;
    \\    float totalW = 1.0;
    \\
    \\    float fTaps = float(uTapCount);
    \\    float maxRadius = max(absCenterCoc, uMaxCocPx * 0.45);
    \\    float angleJitter = ign(gl_FragCoord.xy) * 6.2831853;
    \\
    \\    for (int i = 0; i < 256; ++i) {
    \\        if (i >= uTapCount) break;
    \\        float fi = float(i) + 0.5;
    \\        float rNorm = sqrt(fi / fTaps);
    \\        float rPx = rNorm * maxRadius;
    \\        float theta = fi * GOLDEN_ANGLE + angleJitter;
    \\        vec2 offset = vec2(cos(theta), sin(theta)) * rPx * uTexelSize;
    \\        vec2 sampleUv = clamp(vUv + offset, vec2(0.0005), vec2(0.9995));
    \\
    \\        vec4 s = texture(uSceneTex, sampleUv);
    \\        float sCov = texture(uCoverageTex, sampleUv).r;
    \\        float sCoc = computeSignedCocPx(s.a);
    \\        float absSCoc = abs(sCoc);
    \\
    \\        // Smooth optical disc inclusion (soft Gaussian-edged aperture avoids ring aliasing)
    \\        float sampleReaches = smoothstep(rPx - 1.5, rPx + 1.5, absSCoc);
    \\        float centerReaches = smoothstep(rPx - 1.5, rPx + 1.5, absCenterCoc);
    \\        // Prevent sharp foreground from leaking onto blurred background;
    \\        // only defocused foreground (sCoc < -0.5 && s.a < center.a) bleeds over sharper planes.
    \\        float fgReject = (s.a < center.a - 0.015) ? sampleReaches : 1.0;
    \\        float w = (sCoc < -0.5 && s.a < center.a - 0.005) ? sampleReaches : (centerReaches * fgReject);
    \\
    \\        if (w > 0.0001) {
    \\            acc += s.rgb * w;
    \\            accCov += sCov * w;
    \\            totalW += w;
    \\        }
    \\    }
    \\
    \\    outDof = vec4(acc / totalW, normCoc);
    \\    outDofCov = accCov / totalW;
    \\}
;

pub const BLOOM_PREFILTER_FRAG =
    \\#version 300 es
    \\precision highp float;
    \\in vec2 vUv;
    \\uniform sampler2D uDofTex;
    \\uniform vec2 uSrcTexelSize;
    \\uniform float uThreshold;
    \\out vec4 outBloom;
    \\
    \\float luma(vec3 c) { return dot(c, vec3(0.2126, 0.7152, 0.0722)); }
    \\
    \\vec3 softThreshold(vec3 c, float thresh) {
    \\    float br = max(c.r, max(c.g, c.b));
    \\    float knee = max(0.001, thresh * 0.5);
    \\    float soft = clamp(br - thresh + knee, 0.0, 2.0 * knee);
    \\    soft = (soft * soft) / (4.0 * knee);
    \\    float contrib = max(soft, br - thresh) / max(br, 0.0001);
    \\    return c * max(contrib, 0.0);
    \\}
    \\
    \\void main() {
    \\    // 4-tap Karis-averaged box downsample eliminates 1px bright text fireflies
    \\    vec2 o = uSrcTexelSize;
    \\    vec3 c0 = texture(uDofTex, vUv + vec2(-o.x, -o.y)).rgb;
    \\    vec3 c1 = texture(uDofTex, vUv + vec2( o.x, -o.y)).rgb;
    \\    vec3 c2 = texture(uDofTex, vUv + vec2(-o.x,  o.y)).rgb;
    \\    vec3 c3 = texture(uDofTex, vUv + vec2( o.x,  o.y)).rgb;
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

pub const BLOOM_BLUR_FRAG =
    \\#version 300 es
    \\precision highp float;
    \\in vec2 vUv;
    \\uniform sampler2D uSrcTex;
    \\uniform vec2 uDirection; // (radius / w, 0) or (0, radius / h)
    \\out vec4 outColor;
    \\void main() {
    \\    // 9-tap bilinear-optimized Gaussian kernel
    \\    vec3 sum = texture(uSrcTex, vUv).rgb * 0.2270270270;
    \\    sum += texture(uSrcTex, vUv + uDirection * 1.3846153846).rgb * 0.3162162162;
    \\    sum += texture(uSrcTex, vUv - uDirection * 1.3846153846).rgb * 0.3162162162;
    \\    sum += texture(uSrcTex, vUv + uDirection * 3.2307692308).rgb * 0.0702702703;
    \\    sum += texture(uSrcTex, vUv - uDirection * 3.2307692308).rgb * 0.0702702703;
    \\    outColor = vec4(sum, 1.0);
    \\}
;

pub const COMPOSITE_FRAG =
    \\#version 300 es
    \\precision highp float;
    \\in vec2 vUv;
    \\
    \\uniform sampler2D uDofTex;
    \\uniform sampler2D uDofCovTex;
    \\uniform sampler2D uBloomTex;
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
    \\
    \\out vec4 outColor;
    \\
    \\vec3 uiHighlightShoulder(vec3 x, float knee) {
    \\    // Linear 1:1 below knee so UI brand colors stay accurate; smooth hyperbolic shoulder above
    \\    vec3 over = max(x - vec3(knee), vec3(0.0));
    \\    float headroom = max(0.05, 1.0 - knee);
    \\    vec3 compressed = vec3(knee) + headroom * (over / (over + vec3(headroom)));
    \\    return mix(x, compressed, step(vec3(knee), x));
    \\}
    \\
    \\vec3 linearToSrgb(vec3 lin) {
    \\    vec3 c = clamp(lin, 0.0, 1.0);
    \\    vec3 lo = c * 12.92;
    \\    vec3 hi = 1.055 * pow(c, vec3(1.0 / 2.4)) - 0.055;
    \\    return mix(lo, hi, step(vec3(0.0031308), c));
    \\}
    \\
    \\// Deterministic integer PCG hash (zero wall-clock dependence)
    \\float filmNoise(uvec2 p, uint frameIdx, uint seed) {
    \\    uint h = p.x * 374761393u + p.y * 668265263u + frameIdx * 2246822519u + seed * 3266489917u;
    \\    h = (h ^ (h >> 13u)) * 1274126177u;
    \\    h = h ^ (h >> 16u);
    \\    return float(h) * (1.0 / 4294967295.0) - 0.5;
    \\}
    \\
    \\void main() {
    \\    vec3 dof;
    \\    if (uChromaticAberration > 0.0005) {
    \\        // Subtle radial lateral CA: zero at optical center, gentle R/B fringe toward corners
    \\        vec2 radial = vUv - 0.5;
    \\        float r2 = dot(radial, radial);
    \\        vec2 caShift = radial * r2 * uChromaticAberration * 0.012;
    \\        dof.r = texture(uDofTex, clamp(vUv + caShift, vec2(0.0005), vec2(0.9995))).r;
    \\        dof.g = texture(uDofTex, vUv).g;
    \\        dof.b = texture(uDofTex, clamp(vUv - caShift, vec2(0.0005), vec2(0.9995))).b;
    \\    } else {
    \\        dof = texture(uDofTex, vUv).rgb;
    \\    }
    \\    vec3 bloom = texture(uBloomTex, vUv).rgb;
    \\    vec3 hdr = (dof + bloom * uBloomIntensity) * exp2(uExposureEv);
    \\
    \\    // Subtle cinema lens vignette
    \\    vec2 centered = (vUv - 0.5) * vec2(min(uAspect, 1.8) * 0.78, 1.0);
    \\    float vig = 1.0 - uVignette * clamp(dot(centered, centered) * 1.45, 0.0, 0.92);
    \\    hdr *= vig;
    \\
    \\    vec3 graded = uiHighlightShoulder(max(hdr, vec3(0.0)), uHighlightShoulder);
    \\    vec3 srgb = linearToSrgb(graded);
    \\
    \\    // Subtle midtone-weighted animated film grain
    \\    if (uGrainAmount > 0.0001) {
    \\        uvec2 gp = uvec2(floor(gl_FragCoord.xy / max(0.5, uGrainSize)));
    \\        float n = filmNoise(gp, uFrameIndex, uSeed);
    \\        float luma = dot(srgb, vec3(0.2126, 0.7152, 0.0722));
    \\        float midWeight = 0.35 + 0.65 * (1.0 - abs(luma * 2.0 - 1.0));
    \\        srgb = clamp(srgb + vec3(n * uGrainAmount * midWeight), 0.0, 1.0);
    \\    }
    \\
    \\    float alpha = 1.0;
    \\    if (uTransparentBg != 0) {
    \\        float cov = texture(uDofCovTex, vUv).r;
    \\        float bloomLum = max(bloom.r, max(bloom.g, bloom.b)) * uBloomIntensity;
    \\        alpha = clamp(cov + bloomLum * 0.65, 0.0, 1.0);
    \\    }
    \\
    \\    outColor = vec4(srgb, alpha);
    \\}
;

pub const PASSES_FRAG =
    \\#version 300 es
    \\precision highp float;
    \\in vec2 vUv;
    \\
    \\uniform sampler2D uSceneTex;
    \\uniform sampler2D uDofTex;
    \\uniform sampler2D uBloomTex;
    \\uniform sampler2D uFinalTex;
    \\uniform float uFocusDistanceM;
    \\uniform vec2 uViewportRes;
    \\
    \\out vec4 outColor;
    \\
    \\vec3 linearToSrgb(vec3 lin) {
    \\    vec3 c = clamp(lin, 0.0, 1.0);
    \\    vec3 lo = c * 12.92;
    \\    vec3 hi = 1.055 * pow(c, vec3(1.0 / 2.4)) - 0.055;
    \\    return mix(lo, hi, step(vec3(0.0031308), c));
    \\}
    \\
    \\vec3 tonemapQuick(vec3 x) {
    \\    return linearToSrgb(x / (1.0 + x * 0.25));
    \\}
    \\
    \\void main() {
    \\    // 3x2 breakdown grid:
    \\    // Top row:    [0] Scene   | [1] Depth | [2] Circle of Confusion
    \\    // Bottom row: [3] DoF     | [4] Bloom | [5] Final
    \\    vec2 grid = vec2(3.0, 2.0);
    \\    // Flip row index so row 0 is top of image (vUv.y in [0.5..1.0])
    \\    float colF = floor(vUv.x * 3.0);
    \\    float rowF = (vUv.y >= 0.5) ? 0.0 : 1.0;
    \\    int cellIdx = int(rowF) * 3 + int(colF);
    \\
    \\    vec2 cellUv = vec2(fract(vUv.x * 3.0), fract(vUv.y * 2.0));
    \\
    \\    // Crisp 2px hairline grid dividers
    \\    vec2 pxInCell = cellUv * (uViewportRes / grid);
    \\    vec2 cellSize = uViewportRes / grid;
    \\    if (pxInCell.x < 1.5 || pxInCell.x > cellSize.x - 1.5 ||
    \\        pxInCell.y < 1.5 || pxInCell.y > cellSize.y - 1.5) {
    \\        outColor = vec4(0.14, 0.15, 0.18, 1.0);
    \\        return;
    \\    }
    \\
    \\    vec3 rgb = vec3(0.0);
    \\    if (cellIdx == 0) {
    \\        // 1. Scene HDR (pre-DoF)
    \\        rgb = tonemapQuick(texture(uSceneTex, cellUv).rgb);
    \\    } else if (cellIdx == 1) {
    \\        // 2. Depth (camera-space meters around focus plane)
    \\        float depth = texture(uSceneTex, cellUv).a;
    \\        if (depth > 500.0) {
    \\            rgb = vec3(0.03, 0.035, 0.045);
    \\        } else {
    \\            float dNear = max(0.05, uFocusDistanceM * 0.45);
    \\            float dFar  = uFocusDistanceM * 1.85;
    \\            float v = 1.0 - clamp((depth - dNear) / max(0.05, dFar - dNear), 0.0, 1.0);
    \\            rgb = vec3(v * 0.92, v * 0.95, v);
    \\        }
    \\    } else if (cellIdx == 2) {
    \\        // 3. Signed Circle of Confusion: cyan=near foreground, obsidian=in-focus plane, amber=far
    \\        float coc = texture(uDofTex, cellUv).a;
    \\        float nearAmt = clamp(-coc, 0.0, 1.0);
    \\        float farAmt  = clamp( coc, 0.0, 1.0);
    \\        float sharpRing = exp(-pow(coc * 18.0, 2.0));
    \\        rgb = vec3(0.10, 0.72, 0.98) * nearAmt +
    \\              vec3(0.98, 0.54, 0.14) * farAmt +
    \\              vec3(0.16, 0.92, 0.56) * sharpRing * 0.55;
    \\    } else if (cellIdx == 3) {
    \\        // 4. DoF (pre-bloom)
    \\        rgb = tonemapQuick(texture(uDofTex, cellUv).rgb);
    \\    } else if (cellIdx == 4) {
    \\        // 5. Isolated Bloom (boosted 2.5x for inspection visibility)
    \\        rgb = linearToSrgb(texture(uBloomTex, cellUv).rgb * 2.5);
    \\    } else {
    \\        // 6. Final graded composite
    \\        rgb = texture(uFinalTex, cellUv).rgb;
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
