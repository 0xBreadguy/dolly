# Dolly — v0.1 Architecture & Shader Pass Specification

**Dolly** is a local **3D UI Cinema Stage & Deterministic 4K Renderer** that turns crisp `@2x`/`@4x` UI screenshots (or scripted `@4x` URL captures) into Rex-style macro 3D product films—with realistic RGB LCD/OLED subpixel structure, physical depth of field, overhead glass reflections, separable bloom, filmic grading, and agent-verifiable timelines.

- **Stack:** Zig `0.14.1` + **Kiln** (`../kiln`, Zig + Clay v0.14 + instanced GLES 3.1/3.2 + EGL) + native `ffmpeg` (`MP4` / `ProRes 4444`).
- **Flagship Role:** External desktop consumer #2 of Kiln (co-designed in parallel alongside Kiln v0.1, no hosted SaaS required).
- **Project Format:** Git-native folder (`stage.json` + `frames/*.png` + optional audio), two-way synced between the live Kiln UI and disk.

---

## 1. Repository & System Architecture

```text
dolly/
├── build.zig / build.zig.zon      # Path dep on ../kiln during v0.1 co-dev
├── ARCHITECTURE.md                # This spec
├── schemas/
│   └── stage.v0.schema.json       # Formal JSON Schema for stage.json v0.1
├── src/
│   ├── main.zig                   # CLI dispatcher (init, capture, open, render, mcp)
│   ├── project/
│   │   ├── stage.zig              # stage.json v0.1 model, validation, presets, atomic save
│   │   ├── loader.zig             # Streaming JSON loader (reusing Kiln json_cursor) + hot-reload watcher
│   │   ├── timeline.zig           # Keyframe interpolation (easing/bezier/spring), state lookup, cue clock
│   │   └── sample_assets.zig      # Embedded @4x synthetic sample UI generator for `dolly init`
│   ├── renderer/
│   │   ├── pipeline.zig           # Fixed 5-pass GLES 3.1/3.2 HDR render graph (Scene -> DoF -> Bloom -> Composite -> Mode)
│   │   ├── shaders.zig            # GLSL ES 3.00 sources + Kiln glProgramBinary cache integration
│   │   ├── camera.zig             # Physical lens math (focal length, f-stop, CoC, raycast click-to-focus)
│   │   ├── gizmos.zig             # Stage-mode 3D overlays (frustum, focus ring, spline, light pool)
│   │   └── textures.zig           # Lossless RGBA/sRGB @4x frame upload + linear mip generation (NO ETC2)
│   ├── studio/
│   │   ├── app.zig                # Kiln desktop app: Film / Stage / Passes viewports
│   │   ├── inspector.zig          # Right-hand 12-slider inspector (Lens & Focus, Display Surface, Film)
│   │   └── timeline_ui.zig        # States, Camera Keyframes, Cue markers, optional Audio Waveform
│   ├── export/
│   │   ├── render_4k.zig          # Headless EGL virtual-clock loop + async PBO readback -> ffmpeg stdin pipe
│   │   └── verify_cues.zig        # Post-export FFmpeg media probe & cue-sync verifier
│   ├── capture/
│   │   └── playwright.zig         # Optional `@4x` scripted URL state capture driver
│   └── mcp/
│       └── server.zig             # Stdio JSON-RPC MCP server (snapshot, act, seek, render, verify-cues)
└── tests/
    ├── golden/                    # Deterministic reference frames + checksums
    └── fixtures/                  # Sample stage.json projects & cue verification fixtures
```

### Core Architectural Invariants
1. **Single Render Graph, Two Hosts:** Interactive 60fps (`dolly open`) and headless 4K (`dolly render --4k`) execute the **exact same** `renderer/pipeline.zig` shader graph. The only differences between preview and final export are output resolution, DoF tap count (`56` interactive vs. `256` final), and virtual-clock stepping.
2. **Deterministic Pixels & Time:** All animation, transitions, camera motion, and film grain are pure functions of `(stage_state, frame_index, fps, meta.seed)`. Wall-clock time never enters shaders or timeline evaluation.
3. **Lossless UI Input Textures:** UI captures are uploaded as uncompressed 8-bit `GL_RGBA8` (explicit linear decode + linear-light mip generation) or `GL_SRGB8_ALPHA8`. Lossy 4×4 block compression (`ETC2`/`BCn`) is **prohibited** on UI planes to avoid ringing on 1px typography, hairlines, and subpixel cursors.
4. **Two-Way Sync Without Fighting:** In `dolly open`, dragging a slider mutates in-memory `Stage` immediately at 60fps and debounces (~150ms) an atomic `.tmp` + rename write to `stage.json` tagged with an internal write-epoch. An OS file watcher reloads external edits (from a human editor or coding agent) whenever the file's content hash differs from the last written hash.

---

## 2. Fixed Multi-Pass Shader Pipeline (`GLES 3.1/3.2` / `#version 300 es`)

Dolly ships a **fixed, opinionated cinema pipeline** (no arbitrary node-graph compiler in v1). Every pass runs in linear light inside half-float `GL_RGBA16F` render targets (requiring `GL_EXT_color_buffer_float`; startup verifies capability and reports a clear error if missing).

```text
[@4x UI PNGs (Linear RGBA)]
           │
           ▼
┌─────────────────────────────────────────────────────────────────────────┐
│ PASS 1: Window & Stage Scene Pass  (Full Res -> RGBA16F + Depth24)      │
│  • 3D UI plane (rounded-corner SDF + optional bezel)                    │
│  • Virtual display pixel grid + RGB/OLED subpixel stripe mask (~3.4x)   │
│  • Anti-shimmer pullback fade: 1.0 - smoothstep(0.1, 0.3, fwidth(px))   │
│  • Analytic Gaussian overhead light pool + Schlick Fresnel glass sheen  │
│  • Output: RGB = Linear HDR radiance, A = Linear camera-space depth (m) │
│  • Optional MRT1 (R8): coverage alpha when background == "transparent"  │
└───────────────────────────────────┬─────────────────────────────────────┘
                                    │
           ┌────────────────────────┴────────────────────────┐
           ▼                                                 │ (for Passes view)
┌─────────────────────────────────────────────────┐          │
│ PASS 2: Golden-Angle Spiral DoF (Full Res)      │          │
│  • Signed CoC from tex.a vs focus_distance_m    │          │
│  • Interactive: 48–64 taps (default 56)         │          │
│  • Final 4K:   256 golden-angle spiral taps     │          │
│  • Foreground-bleed-aware gather weighting      │          │
│  • Output: RGBA16F (RGB = DoF HDR, A = CoC)     │          │
└────────────────────────┬────────────────────────┘          │
                         │                                   │
           ┌─────────────┴─────────────┐                     │
           ▼                           ▼                     │
┌─────────────────────────────┐        │                     │
│ PASS 3: Quarter-Res Bloom   │        │                     │
│  • 3a: 1/4-res Karis-avg    │        │                     │
│        soft-knee prefilter  │        │                     │
│  • 3b: Separable H/V        │        │                     │
│        Gaussian ping-pong   │        │                     │
│        (2–3 passes, RGBA16F)│        │                     │
└──────────────┬──────────────┘        │                     │
               └──────────┬────────────┘                     │
                          ▼                                  │
┌─────────────────────────────────────────────────┐          │
│ PASS 4: Filmic Composite & Grade (Full Res)     │          │
│  • Additive bloom combine                       │          │
│  • Exposure (2^EV) + highlight shoulder rolloff │          │
│  • Radial lens vignette                         │          │
│  • Exact linear -> sRGB transfer                │          │
│  • Deterministic frame-seeded subtle film grain │          │
│  • Output: RGBA8 (or RGBA16 for ProRes 4444)    │          │
└────────────────────────┬────────────────────────┘          │
                         ▼                                   ▼
┌─────────────────────────────────────────────────────────────────────────┐
│ PASS 5: Viewport Mode Router                                            │
│  • Film:   Direct Pass 4 composite into Kiln viewport rect              │
│  • Stage:  3D director orbit view + frustum/focus-ring/light gizmos     │
│  • Passes: 3x2 breakdown (Scene | Depth | CoC | DoF | Bloom | Final)    │
└─────────────────────────────────────────────────────────────────────────┘
```

### Pass-by-Pass Mathematical Spec

#### Pass 1 — Window Fragment Shader (`window.frag`)
- **Inputs:**
  - `uFrameCurr` / `uFrameNext` (sampler2D, uncompressed RGBA, linear-light mips + anisotropy), `uTransitionMix` (`0..1` for crossfade cuts).
  - `uVirtualRes` (`vec2`, e.g. `1920.0, 1080.0` logical display pixels on the physical glass).
  - `uSubpixelLayout` (`0=none, 1=rgb_stripe, 2=bgr_stripe, 3=oled_stripe`), `uSubpixelStrength`, `uSubpixelGain` (default `3.4`), `uPixelGap`.
  - `uLightPoolPos` (`vec3`), `uLightPoolSpread` (`vec2`), `uLightPoolColor` (`vec3`), `uLightPoolIntensity`.
  - `uGlassReflectivity`, `uGlassRoughness`, `uCornerRadiusUv`.
- **Subpixel & Anti-Shimmer Pullback:**
  ```glsl
  vec2 px = vUv * uVirtualRes;
  vec2 cell = fract(px);
  // Anti-shimmer fade: smoothly vanishes as 1 virtual pixel shrinks below ~3–10 screen pixels
  float pxFootprint = max(fwidth(px.x), fwidth(px.y));
  float subpixelVis = 1.0 - smoothstep(0.1, 0.3, pxFootprint);

  vec3 rawLin = srgbToLinear(sampleUiFrame(vUv));
  vec3 mask = evalSubpixelMask(cell, uSubpixelLayout, uPixelGap); // R:[0..1/3], G:[1/3..2/3], B:[2/3..1]
  vec3 maskedLin = rawLin * mask * uSubpixelGain;
  vec3 panelLin = mix(rawLin, maskedLin, subpixelVis * uSubpixelStrength);
  ```
- **Gaussian Overhead Light Pool & Fresnel Glass Sheen:**
  - World-space delta from `uLightPoolPos` projected onto the plane drives an elliptical Gaussian softbox falloff: `pool = exp(-dot(d / uLightPoolSpread, d / uLightPoolSpread))`.
  - Schlick Fresnel (`F0 = 0.04`): `fresnel = 0.04 + 0.96 * pow(1.0 - max(dot(N, V), 0.0), 5.0)`.
  - Radiance = `panelLin + uGlassReflectivity * fresnel * studioEnv(R, uGlassRoughness) + uLightPoolIntensity * pool * uLightPoolColor * (0.15 + 0.85 * fresnel)`.
- **Output Packing:**
  - `outScene = vec4(radianceLin, linearViewDepthMeters);` written to `GL_RGBA16F`.
  - Background pixels write studio backdrop color (`void` / `cyclorama`) in `RGB` and `depth = 1000.0` in `A`.
  - When `stage.background_mode == "transparent"`, MRT `layout(location = 1) out float outCoverage` writes anti-aliased rounded-plane SDF coverage (`0..1`) for clean ProRes 4444 export.

#### Pass 2 — Golden-Angle Spiral DoF (`dof.frag`)
- **Physical Circle of Confusion (CoC):**
  - Thin-lens formula (with focal length $f$ in meters, f-stop $N$, focus distance $S_1$, fragment depth $S_2$, sensor height $H_s = 0.024\text{ m}$ full-frame 35mm):
    $$\text{CoC}_{\text{signed}} = \frac{f^2}{N \cdot (S_1 - f)} \cdot \frac{S_2 - S_1}{S_2} \cdot \frac{\text{viewportHeightPx}}{H_s}$$
  - Clamped to `[-max_coc_px, +max_coc_px]` where `max_coc_px` scales linearly with `viewportHeightPx / 1080.0` so 1080p preview and 2160p 4K render produce identical blur framing.
- **Spiral Gather:**
  - `GOLDEN_ANGLE = 2.399963229728653`
  - Sample radius $r_i = \sqrt{(i + 0.5) / N_{\text{taps}}} \cdot R_{\max}$, angle $\theta_i = i \cdot \text{GOLDEN\_ANGLE}$.
  - Sample count uniform `uTapCount`: `56` (Film interactive), `256` (4K final export).
  - Weighting rejects sharp foreground leaking into out-of-focus background (`sample_coc < center_coc` weighted by `smoothstep`), while preserving soft foreground bokeh bloom over sharp midground.
  - Writes `vec4(dofRgbLin, normalizedSignedCoc)` to `RGBA16F` (preserving CoC in alpha for the **Passes** breakdown view!).

#### Pass 3 — Quarter-Res Separable Bloom (`bloom_prefilter.frag` + `bloom_blur.frag`)
- **3a Prefilter (`W/4 × H/4`, `RGBA16F`):**
  - 4-tap box downsample with Karis luminance weighting `1.0 / (1.0 + luma)` to suppress subpixel/1px specular flicker.
  - Soft-knee brightness threshold (`bloom_threshold`, knee `0.5`).
- **3b Separable Blur:**
  - 2–3 ping-pong passes (9-tap bilinear-optimized Gaussian H + V) controlled by `bloom_radius`.

#### Pass 4 — Filmic Composite & Grade (`composite.frag`)
1. `hdr = dofRgb + bloomRgb * uBloomIntensity`
2. `hdr *= exp2(uExposureEv)`
3. **UI-Friendly Filmic Shoulder:** Preserves accurate UI brand colors and crisp `#FFFFFF` paper whites in the linear `[0..0.85]` range, applying a smooth analytic shoulder rolloff above the knee (`uHighlightShoulder`) so HDR specular reflections & bloom never hard-clip or hue-shift.
4. **Vignette:** Smooth radial falloff `1.0 - uVignette * dot(ndc * aspectScale, ndc * aspectScale)`.
5. **Linear → sRGB:** Exact IEC 61966-2-1 piecewise transfer function.
6. **Deterministic Film Grain:** Hash of `(ivec2(gl_FragCoord.xy / uGrainSize), uFrameIndex, uSeed)` centered at zero, modulated by shadow/midtone luma curve (stronger in midtones, gentle in pure black/white).

#### Pass 5 — Viewport Modes (`Film` / `Stage` / `Passes`)
- **Film:** Displays Pass 4 output directly.
- **Stage:** Renders the 3D UI plane (Pass 1 lit, no DoF) from an independent orbitable director camera + anti-aliased 3D gizmos:
  - Camera frustum wireframe + active lens cone
  - Translucent focus-distance plane & reticle ring intersecting the UI plane
  - Keyframe spline path with clickable keyframe handles
  - Overhead light-pool emitter bounds
- **Passes:** Renders a `3×2` grid inside the viewport sampling the live buffers from the same frame:
  1. `Scene` (Pass 1 RGB, tonemapped)
  2. `Depth` (Pass 1 Alpha mapped over `[near, far]`)
  3. `Circle of Confusion` (Pass 2 Alpha: blue = near/foreground, black = focal plane, amber = far/background)
  4. `DoF` (Pass 2 RGB, tonemapped)
  5. `Bloom` (Pass 3 RGB, amplified for visibility)
  6. `Final` (Pass 4 graded output)

---

## 3. Git-Native Project Format (`stage.json` v0.1)

A Dolly project is a self-contained folder that diffs cleanly in Git:

```text
my-launch-film/
├── stage.json
├── frames/
│   ├── 01-dashboard.png       # @4x lossless PNG
│   ├── 02-command-palette.png
│   └── 03-deployed.png
├── audio/
│   └── bed.wav                # optional
└── out/                       # gitignored renders & verify-cues.json
```

The formal JSON Schema lives at [schemas/stage.v0.schema.json](file:///home/elden/.t3/projects/dolly/schemas/stage.v0.schema.json).

### Minimal Example `stage.json`
```json
{
  "schema_version": "0.1",
  "meta": {
    "name": "hero-macro-reveal",
    "fps": 60,
    "duration_sec": 6.0,
    "resolution": [3840, 2160],
    "seed": 1337
  },
  "stage": {
    "background_mode": "cyclorama",
    "cyclorama_inner": [0.055, 0.058, 0.068],
    "cyclorama_outer": [0.012, 0.013, 0.016],
    "plane_width_m": 1.6,
    "corner_radius_px": 24
  },
  "lens": {
    "focal_length_mm": 85.0,
    "aperture_fstop": 2.0,
    "focus_distance_m": 0.92,
    "max_coc_px": 28.0
  },
  "surface": {
    "virtual_resolution": [1920, 1080],
    "subpixel_layout": "rgb_stripe",
    "subpixel_strength": 0.85,
    "subpixel_gain": 3.4,
    "pixel_gap": 0.14,
    "glass_reflectivity": 0.22,
    "glass_roughness": 0.18,
    "light_pool_intensity": 0.45,
    "light_pool_pos": [0.15, 0.55, 0.9],
    "light_pool_spread": [0.85, 0.55],
    "light_pool_color": [1.0, 0.97, 0.93]
  },
  "film": {
    "bloom_intensity": 0.18,
    "bloom_threshold": 0.92,
    "bloom_radius": 1.25,
    "exposure_ev": 0.0,
    "highlight_shoulder": 0.85,
    "vignette": 0.28,
    "grain_amount": 0.025,
    "grain_size": 1.0
  },
  "states": [
    { "id": "idle", "label": "Dashboard", "t_sec": 0.0, "source": "frames/01-dashboard.png" },
    { "id": "palette", "label": "Command Palette", "t_sec": 2.5, "source": "frames/02-command-palette.png", "transition": { "type": "crossfade", "duration_sec": 0.18 } }
  ],
  "keyframes": [
    { "id": "kf_start", "t_sec": 0.0, "easing": "expo_out", "camera": { "position": [-0.42, -0.14, 0.48], "target": [-0.12, 0.04, 0.0], "roll_deg": -2.5 }, "overrides": { "focus_distance_m": 0.56 } },
    { "id": "kf_rack",  "t_sec": 2.5, "easing": "ease_in_out", "camera": { "position": [0.18, 0.06, 0.88], "target": [0.02, 0.0, 0.0], "roll_deg": 0.0 }, "overrides": { "focus_distance_m": 0.90 } },
    { "id": "kf_hero",  "t_sec": 6.0, "easing": "cubic_out", "camera": { "position": [0.0, 0.0, 1.85], "target": [0.0, 0.0, 0.0], "roll_deg": 0.0 }, "overrides": { "focus_distance_m": 1.85 } }
  ],
  "cues": [
    { "id": "palette_open", "t_sec": 2.5, "kind": "state_cut", "expect": { "state_id": "palette", "luma_delta_min": 0.015, "tol_ms": 34 } }
  ]
}
```

### Right-Hand Inspector Mapping (~12 Primary Sliders)
- **Lens & Focus (4):** Focal Length (`mm`), Aperture (`f/`), Focus Distance (`m`, plus direct click-to-focus on UI plane), Max Bokeh (`px`).
- **Display Surface (4):** Subpixel Strength, Glass Sheen (`glass_reflectivity`), Overhead Light Pool (`light_pool_intensity`), Light Spread.
- **Film (4):** Bloom Intensity, Exposure (`EV`), Vignette, Film Grain.
*(Advanced parameters like `subpixel_layout`, `pixel_gap`, `subpixel_gain`, `bloom_threshold`, `highlight_shoulder`, and `cyclorama` live in a collapsible section or directly in `stage.json`.)*

---

## 4. Kiln GPU Viewport & Headless Contract (`../kiln`)

Dolly depends on Kiln via a local path dependency in `build.zig.zon` (`../kiln`). This section is **aligned directly with Kiln's drafted contract** in [kiln/ARCHITECTURE.md](file:///home/elden/.t3/projects/kiln/ARCHITECTURE.md) (`kiln.gfx.viewport` + `kiln.headless`), plus the small additions Dolly requests for 4K rendering and interactive click-to-focus.

### 4.1 Locked Two-Phase Custom GPU Viewport (`kiln.gfx.viewport`)
Aligned with Kiln's tagged `CustomElement.payload` pattern (preserving the Zig 0.14.1 `ReleaseFast` tagged-union guardrail):

```zig
pub const GpuViewport = struct {
    id: u32,
    hooks: ViewportHooks,
    /// `.dynamic` during playback/scrub/orbit; `.keyed: hash(stage_state, frame)` when paused
    /// so Kiln replays retained frames at 4 Hz idle with zero redundant 3D shader passes.
    retention: union(enum) { dynamic, keyed: u64 } = .dynamic,
};

pub const ViewportHooks = struct {
    ctx: *anyopaque,
    /// Phase 1 — Runs AFTER Clay layout resolves exact PixelRect and BEFORE Kiln clears main_fbo.
    /// Dolly checks `vp.gl_generation` (rebuilding FBOs/shaders on context recreation), runs
    /// Pass 1–4 (`RGBA16F` HDR + depth-in-alpha -> DoF -> Bloom -> Composite), and returns
    /// `.texture` for Kiln to composite in Clay paint order.
    prepare: *const fn (ctx: *anyopaque, vp: ViewportContext) CompositeResult,
    /// Optional Phase 2 escape hatch for direct 1:1 physical-pixel draw in Clay paint order.
    composite: ?*const fn (ctx: *anyopaque, vp: ViewportContext) void = null,
    /// Emits Dolly's 3D telemetry & projected 2D bounds of the UI plane / focus reticle / gizmo
    /// handles into Kiln's semantic snapshot tree (closing the GL canvas blind spot).
    describe: ?*const fn (ctx: *anyopaque, vp: ViewportContext, out: *SemanticWriter) void = null,
};
```

### 4.2 Why Two-Phase `prepare()` -> `.texture` Composite Matters for Dolly
1. **Hard GL State Isolation:** Dolly binds `GL_RGBA16F` FBOs, `GL_DEPTH_TEST`, MRTs, and custom VAOs during `prepare()`. Kiln unconditionally rebinds `main_fbo`, restores `glViewport`/2D blend/scissor state, and calls `renderer.invalidateGlState()`, so custom passes never corrupt Clay UI batches.
2. **Clay Overlays & Clipping Work Automatically:** Floating HUD pills, focus reticles, and rounded viewport corners composite cleanly over the 3D frame.
3. **One Render Path for Studio & Headless 4K:** Interactive `dolly open` uses `.texture` compositing inside Clay; headless `dolly render --4k` drives the exact same `prepare()` pipeline under `kiln.headless` (`fps_num / fps_den` rational virtual clock) and reads back the finished color target straight to `ffmpeg`.

### 4.3 Specific Additions Dolly Requests on Kiln's v0.1 Contract
Kiln's draft already covers `prepare`/`composite`/`describe`, `gl_generation`, `.keyed` retention, rational virtual clock (`fps_num / fps_den`), and `export_frame`. Dolly requests **4 small additions** so v0.1 integration is seamless:

| Requested Addition | Why Dolly Needs It |
| :--- | :--- |
| **`GlCaps` + shared `ProgramCache` handle on `ViewportContext` (or init)** | Dolly must verify `EXT_color_buffer_float` (for `RGBA16F`), anisotropy, and `MAX_TEXTURE_SIZE >= 8192` for `@4x` frames, and share Kiln's `glProgramBinary` disk cache across Dolly's 6 GLSL shaders. |
| **Explicit `teardown(ctx)` hook (before EGL destroy)** | Ensures Dolly cleanly releases `RGBA16F` FBOs, `@4x` UI textures, and VAOs on shutdown or context loss without leaking GPU memory. |
| **Viewport-local pointer/scroll/drag events (`ViewportInput`)** | Click/drag/wheel events delivered with normalized `[0..1, 0..1]` UVs inside the `GpuViewport` box so Dolly can raycast **click-to-focus** onto the 3D UI plane and orbit/pan in **Stage** mode without duplicating window-host hit-testing. |
| **Raw RGBA8 / RGBA16 PBO `ReadbackRing` on `kiln.headless`** | `export_frame` PNGs are great for single stills and MCP; 4K 60fps video export needs non-stalling async PBO readback of raw RGBA8 (`h264`) and RGBA16 (`prores_ks 4444` alpha) frames to pipe directly into `ffmpeg` stdin. |

---

## 5. CLI, Export & Agent MCP Contracts

### 5.1 4-Command CLI + MCP
- `dolly init <dir> [--preset macro_reveal]`
  - Scaffolds `<dir>/stage.json` + generates a crisp, high-contrast procedural `@4x` (`3840×2160`) sample UI PNG (`frames/01-sample.png`) with hairline typography, code/metrics cards, and an accent glow so first launch and first 4K render work immediately out of the box.
- `dolly capture <url> --out <dir>/frames [--script capture.json] [--scale 4]`
  - Optional Playwright-backed `@4x` (`deviceScaleFactor: 4`) state capturer for localhost/staging URLs; writes lossless PNGs and appends/updates `states[]` in `stage.json`.
- `dolly open <dir>`
  - Launches native 60fps Kiln Studio UI with **Film / Stage / Passes** viewports, 4 shot presets, click-to-focus, 12-slider inspector, timeline (States / Keyframes / Cues / Audio Waveform), and live two-way `stage.json` sync.
- `dolly render <dir> [--4k | --1080p] [--codec h264|prores4444] [--transparent] [--out out/film.mp4] [--verify-cues]`
  - Deterministic headless EGL virtual-clock render (`256` golden-angle DoF taps) piped via raw RGBA8 (`-pix_fmt rgba`, `h264`/`yuv420p` high-bitrate) or RGBA16 (`-pix_fmt rgba64le`, `prores_ks -profile:v 4444 -pix_fmt yuva444p10le` for alpha) directly into native `ffmpeg` (optional mux of `stage.audio`).
  - Automatically runs **post-export cue-sync verification** (enabled by default whenever `cues[]` is non-empty) and writes `verify-cues.json`.
- `dolly mcp <dir>`
  - Lightweight native stdio JSON-RPC MCP server (<10ms cold start) exposing:
    - `snapshot` — full semantic stage state + 3D framing metrics (UI plane screen coverage %, focus-plane world/UV intersection, CoC at focus target, active UI state, active cues) + optional PNG render of Film/Stage/Passes.
    - `act` — mutate sliders, apply shot presets, click-to-focus at normalized UV, add/update/delete keyframes or states, switch viewport mode (writes through to `stage.json`).
    - `seek` — set virtual playhead to exact `t_sec` or `frame_index`.
    - `render` — render a single still PNG (at preview or 4K quality, any mode/pass) or full video clip via `ffmpeg`.
    - `verify-cues` — run the independent FFmpeg post-export verifier on any rendered `.mp4`/`.mov` against `stage.json` cues.

### 5.2 Post-Export Cue-Sync Verification (`verify_cues.zig`)
Closes the exported-video-cue gap documented in `crumb-coding`'s `projects/agent-headless-loop-catalog.md`:
1. Probes the **actual delivered media file** (`ffprobe` stream PTS/fps/duration + `ffmpeg` frame/audio analysis—never trusts internal render counters alone).
2. For each `state_cut` / `camera_hit` cue at `t_sec`: measures visual change onset around `[t_sec - 250ms, t_sec + 250ms]` via frame-to-frame normalized pixel delta / `scdet`, recording `actual_t_sec` and `delta_ms`.
3. For each `audio_beat` cue (when audio is muxed): extracts decoded PCM around the window, detects transient onset, and flags AAC priming/padding drift (e.g., Remotion #7099-style 21–46ms shift) exceeding `tol_ms` (default `34 ms`, ~2 frames at 60fps).
4. Outputs structured `verify-cues.json` mapping every failure back to its exact `cue.id` in `stage.json`.

---

## 6. Tight v0.1 → v0.3 Milestone Plan

### Milestone 1 — First Macro Subpixel + DoF 4K Frame *(Proof of Visual Quality)*
**Goal:** Produce a genuine, Rex-grade `3840×2160` macro still & 3-second 60fps MP4 clip on disk—validating the fixed shader pipeline, `RGBA16F` depth-in-alpha CoC DoF (`256` taps), RGB subpixel mask + `fwidth` anti-shimmer pullback, overhead Gaussian light pool, Fresnel sheen, quarter-res bloom, and filmic composite.
- **Deliverables:**
  - `build.zig` + `stage.json` v0.1 parser/serializer + `dolly init` (with crisp procedural `@4x` sample UI frame).
  - Fixed 5-pass GLES 3.1/3.2 pipeline (`renderer/pipeline.zig`, `shaders.zig`, `camera.zig`, `textures.zig`).
  - Headless EGL runner + `dolly render --4k` piping deterministic frames into native `ffmpeg` (`MP4` + `ProRes 4444` alpha).
  - Golden-frame test + 6-up **Passes** diagnostic contact sheet render (`--mode passes`) to visually verify `Scene`, `Depth`, `CoC`, `DoF`, `Bloom`, and `Final`.
- **Kiln Dependency:** Uses Kiln's headless EGL + `ShaderCache` + `json_cursor` (can start immediately even while Kiln's desktop window host is still landing!).

### Milestone 2 — Live Film / Stage / Passes Studio UI (`dolly open`)
**Goal:** Interactive 60fps native desktop cinematography studio built on Kiln's desktop host + `GpuViewport` custom element hook.
- **Deliverables:**
  - Kiln `GpuViewport` integration (`on_render_offscreen` pre-composite hook + viewport-local input routing).
  - All 3 live viewport modes (**Film** @ 56-tap DoF, **Stage** 3D orbit + frustum/focus-ring/light gizmos, **Passes** live 6-up grid).
  - Direct **click-to-focus** raycasting on the 3D UI plane + 4 built-in shot presets (*Macro Reveal*, *Cinematic Orbit*, *Focus Rack*, *Hero Tilt*).
  - Right-hand 12-slider inspector (**Lens & Focus**, **Display Surface**, **Film**) + bottom timeline (**States**, **Camera Keyframes** with easing presets, optional **Audio Waveform** beat-snapping).
  - Two-way `stage.json` live sync (debounced atomic save + external edit hot-reload) + Kiln 4 Hz idle pacing when paused.

### Milestone 3 — `dolly mcp`, FFmpeg Cue Verifier & `@4x` URL Capture
**Goal:** Close the full agentic observe → act → render → verify loop end-to-end.
- **Deliverables:**
  - `dolly mcp` native stdio server (`snapshot`, `act`, `seek`, `render`, `verify-cues`) returning semantic 3D framing/focus/CoC metrics alongside optional stills.
  - Automated post-export FFmpeg cue-sync verifier (`verify_cues.zig`) integrated into `dolly render` and `dolly mcp verify-cues`, validated with synthetic flash/tone + real state-cut fixtures.
  - `dolly capture <url>` Playwright `@4x` state capture CLI feeding directly into `frames/` and `stage.json`.
