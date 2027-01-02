# Dolly — Architecture, Shader Pipeline & Sound Specification

**Dolly** is a local **3D UI Cinema Stage & Deterministic 4K Renderer** that turns crisp `@2x`/`@4x` UI screenshots (or scripted `@4x` URL captures) into macro 3D product films—with realistic RGB LCD/OLED subpixel structure, physical depth of field, overhead glass reflections, separable bloom, filmic grading, camera-coupled stem audio, and agent-verifiable timelines.

- **Stack:** Zig `0.17.1` + **[Kiln](https://github.com/0xBreadguy/kiln)** (pinned `v1.2.0` git dependency; Zig + Clay + instanced GLES 3.1/3.2 + EGL on Linux, OpenGL 4.1 Core + CGL on macOS) + native `ffmpeg` (`MP4` / `ProRes 4444`).
- **Flagship Role:** External desktop consumer #2 of Kiln (co-designed in parallel alongside Kiln v0.1, no hosted SaaS required).
- **Project Format:** Git-native folder (`stage.json` + `frames/*.png` + optional audio), two-way synced between the live Kiln UI and disk.

---

## 1. Repository & System Architecture

```text
dolly/
├── build.zig / build.zig.zon      # Kiln pinned as a git dependency (url + hash)
├── ARCHITECTURE.md                # This spec
├── AGENTS.md                      # Working rules for coding agents
├── docs/mcp.md                    # Driving Dolly from an agent over MCP
├── docs/capture-bundle.md         # Open Capture Bundle format and shot scripts
├── schemas/
│   ├── stage.v0.schema.json       # stage.json v0.1
│   ├── stage.v0.2.schema.json     # stage.json v0.2 (multi-stem audio, labelled cues)
│   ├── stage.v0.3.schema.json     # stage.json v0.3 (objects, pose keyframes, masks)
│   ├── stage.v0.4.schema.json     # stage.json v0.4 (looks, layers, lighting, screen plates, sound)
│   └── stage.v0.5.schema.json     # Camera and lens controls, HDR delivery
└── src/
    ├── main.zig                   # CLI parsing and dispatch for all commands
    ├── tests.zig                  # Whole test suite (`zig build test`); GPU/ffmpeg tests skip unless DOLLY_TEST_STRICT=1
    ├── project/
    │   ├── stage.zig              # stage.json v0.1–v0.5, validation, presets, saveAtomic
    │   ├── direct.zig             # Capture Bundle import and shot compilation
    │   ├── diagnostics.zig        # Project validation, machine checks and JSON summaries
    │   ├── timeline.zig           # Keyframe interpolation, state lookup, camera/lens telemetry at continuous t
    │   ├── watcher.zig            # Two-way stage.json sync (debounced atomic save + external edit hot-reload)
    │   └── sample_assets.zig      # Procedural @4x sample UI frames for `dolly init`
    ├── renderer/
    │   ├── pipeline.zig           # Fixed 5-pass HDR render graph (Scene -> DoF -> Bloom -> Composite -> Mode)
    │   ├── shaders.zig            # GLSL ES 3.00 (Linux) / GLSL 410 Core (macOS) sources
    │   ├── lut.zig                # Adobe .cube parser and 3D texture upload
    │   ├── camera.zig             # Physical lens math (focal length, f-stop, CoC, click-to-focus raycast)
    │   ├── gizmos.zig             # Stage-mode director camera + 3D overlays (frustum, focus ring, light pool)
    │   ├── textures.zig           # Lossless RGBA UI textures + CPU linear-light mip pyramid (no ETC2/BCn)
    │   ├── video_source.zig       # Video files as UI states (ffprobe metadata, deterministic frame decode)
    │   ├── gl.zig                 # Live GL capability queries
    │   └── png_io.zig             # PNG decoding (libpng16) + pure-Zig parallel SIMD PNG writes (`kiln.headless.png`)
    ├── studio/
    │   ├── app.zig                # `dolly open`: state, input (`StudioInputRouter`), actions, undo, occlusion-resilient window loop, --verify-studio
    │   ├── recorder.zig           # `dolly open --record`: offscreen GPU Studio + LiveStudioHost + virtual-clock scripted recording into ffmpeg
    │   ├── ui.zig                 # Palette, drawing helpers, and the per-frame list of clickable regions
    │   ├── params.zig             # Every editable number: name, range, formatting, typed input, stem edits
    │   ├── inspector.zig          # Settings panel (film look / keyframe / sound) and the levels panel
    │   ├── dock.zig               # Transport and the one timeline: cues, screens, camera keyframes + curves, sound rows
    │   ├── overlays.zig           # Labels over the picture, notices, presets and easing menus, export panel
    │   ├── export_job.zig         # Background export: runs `dolly render` as a child process, progress, cancel, cue report
    │   └── viewport_bridge.zig    # Pipeline -> Kiln two-phase GpuViewport bridge + viewport-local input
    ├── audio/                     # Deterministic 48 kHz f32 sound engine (pure CPU)
    │   ├── wav.zig                # WAV I/O + exact sample-count math
    │   ├── sources.zig            # Closed source set: wav, hit, tone, noise (seeded per stem)
    │   ├── dsp.zig                # TPT SVF, static EQ, offline FFT convolution reverb, true-peak limiter
    │   ├── modulation.zig         # 750 Hz camera-ride control tracks + asymmetric one-pole follower
    │   ├── mixer.zig              # The single offline bounce (dry stems + room return + master) + sound sheet
    │   ├── loudness.zig           # Native BS.1770-4 (LUFS / LRA / dBTP) + report.json metrics and lint flags
    │   ├── live_mix.zig           # Studio-side cached bounce, session-only solo, waveform/ride bins
    │   └── playback.zig           # Thin SDL3 audio stream bridge (`dolly open` only)
    ├── export/
    │   ├── render_4k.zig          # Headless EGL/CGL virtual-clock loop, GPU readback -> ffmpeg, audio mux/remux
    │   ├── cut_sheet.zig          # Film contact sheet and per-tile JSON
    │   ├── otio.zig               # Flattened OpenTimelineIO video, audio tracks and markers
    │   ├── deliver.zig            # Plan and render named delivery targets
    │   └── verify_cues.zig        # Post-export ffmpeg probe: cue sync + EBU R128 loudness verifier
    ├── capture/
    │   └── capture.zig            # Embedded Node CDP harness driving headless Chromium for `dolly capture`
    ├── agent/
    │   ├── domain.zig             # Dolly tool schemas, edits and telemetry
    │   └── bridge.zig             # Kiln adapter and live Studio socket
    └── mcp/
        └── server.zig             # Stdio JSON-RPC MCP server (get_stage, snapshot, act, seek, render, verify_cues)
```

### Core Architectural Invariants
1. **One graph for Studio and export.** `dolly open` and `dolly render` share `renderer/pipeline.zig`. Studio always previews SDR. HDR delivery selects a Pass 4 transfer in that same graph. Other differences include resolution, DoF tap count (56 interactive, 256 by default for export) and clock stepping. Both use the same deterministic 48 kHz bounce from `audio/mixer.zig`.
2. **Deterministic Pixels, Audio & Time:** All animation, transitions, camera motion, film grain, procedural stems, and camera-driven audio modulation are pure functions of `(stage_state, frame_index_or_sample_index, fps, meta.seed)`. Wall-clock time never enters shaders, DSP, or timeline evaluation.
3. **Lossless UI Input Textures:** UI captures are uploaded as uncompressed 8-bit `GL_RGBA8` (explicit linear decode + linear-light mip generation) or `GL_SRGB8_ALPHA8`. Lossy 4×4 block compression (`ETC2`/`BCn`) is **prohibited** on UI planes to avoid ringing on 1px typography, hairlines, and subpixel cursors.
4. **Two-Way Sync Without Fighting:** In `dolly open`, dragging a slider mutates in-memory `Stage` immediately at 60fps and debounces (~150ms) an atomic `.tmp` + rename write to `stage.json` tagged with an internal write-epoch. An OS file watcher reloads external edits (from a human editor or coding agent) whenever the file's content hash differs from the last written hash.

---

## 2. Fixed Multi-Pass Shader Pipeline (`GLES 3.1/3.2` / `OpenGL 4.1 Core`)

Studio and export share a fixed render graph. Scene lighting, depth of field and bloom use linear HDR buffers. Pass 4 converts to display space. An optional overlay draws screen plates on the finished picture before the mode router reads it.

```text
[@4x UI PNGs (Linear RGBA)]
           │
           ▼
┌─────────────────────────────────────────────────────────────────────────┐
│ PASS 1: Window & Stage Scene Pass  (Full Res -> RGBA16F + Depth24)      │
│  • World panels, slab edges, cover glass and analytic shadows           │
│  • Virtual display pixel grid + RGB/OLED subpixel stripe mask (~3.4x)   │
│  • Anti-shimmer pullback fade: 1.0 - smoothstep(0.1, 0.3, fwidth(px))   │
│  • Softbox reflections, Fresnel glass sheen and cyclorama bounce        │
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
│ PASS 3: Two-Tier Bloom      │        │                     │
│  • 3a: 1/4-res Karis-avg    │        │                     │
│        soft-knee prefilter  │        │                     │
│  • 3b: Separable H/V        │        │                     │
│        Gaussian ping-pong   │        │                     │
│        tight + wide, RGBA16F│        │                     │
└──────────────┬──────────────┘        │                     │
               └──────────┬────────────┘                     │
                          ▼                                  │
┌─────────────────────────────────────────────────┐          │
│ PASS 4: Filmic Composite & Grade (Full Res)     │          │
│  • Additive bloom combine                       │          │
│  • Exposure (2^EV), vignette on opaque output   │          │
│  • SDR shoulder or HDR transfer                 │          │
│  • Optional display LUT, sRGB or PQ/HLG output  │          │
│  • Deterministic frame-seeded subtle film grain │          │
│  • Composite screen plates over graded frame    │          │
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

#### Pass 1. Window Fragment Shader (`window.frag`)
- **Inputs:**
  - `uFrameCurr` / `uFrameNext` (sampler2D, uncompressed RGBA, linear-light mips + anisotropy), `uTransitionMix` (`0..1` for crossfade cuts).
  - `uVirtualRes` (`vec2`, e.g. `1920.0, 1080.0` logical display pixels on the physical glass).
  - `uSubpixelLayout` (`0=none, 1=rgb_stripe, 2=bgr_stripe, 3=oled_stripe`), `uSubpixelStrength`, `uSubpixelPeak` (default `1.28`), `uPixelGap`.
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
  vec3 maskedLin = rawLin * mask * uSubpixelPeak;
  vec3 panelLin = mix(rawLin, maskedLin, subpixelVis * uSubpixelStrength);
  ```
- **Panels.** Each world object samples its `uv_rect`. Its `exposure_ev` scales panel emission by `2^EV` before bloom, leaving reflections and bezel brightness alone. `opacity` scales coverage. A fully faded object writes no depth.
- **Display construction.** On unshaped world panels, `thickness_mm` extends a metal edge behind the face for oblique views. The slab stays flat from behind. `glass_depth_mm` puts pixels below the reflecting face. The shader refracts the view ray using Snell's law (index 1.5), so the image shifts relative to the edge as the camera moves.
- **Light and shadow.** The default elliptical Gaussian pool rotates by `surface.light_pool_roll_deg`. A rig of up to four softboxes in `stage.lights[]` replaces the pool, including its object and keyframe overrides. The first light drives the bezel and shadows. Without a rig, shadows follow the single pool. With `stage.cast_shadows`, the first eight world objects above 0.01 opacity cast analytic shadows on other panels and the cyclorama, even from outside the frame. The shader uses rounded outlines, ignoring masks and texture alpha. Contact shadows soften as separation grows.
- `stage.screen_bounce` lights the cyclorama with the primary panel's current picture, including its crop, transition, opacity and exposure.
- **Output Packing:**
  - `outScene = vec4(radianceLin, linearViewDepthMeters);` written to `GL_RGBA16F`.
  - Background pixels write studio backdrop color (`void` / `cyclorama`) in `RGB` and `depth = 1000.0` in `A`.
  - When `stage.background_mode == "transparent"`, MRT `layout(location = 1) out float outCoverage` writes anti-aliased rounded-plane SDF coverage (`0..1`) for clean ProRes 4444 export.

#### Pass 2. Golden-Angle Spiral DoF (`dof.frag`)
- **Physical Circle of Confusion (CoC):**
  - Thin-lens formula (with focal length $f$ in meters, f-stop $N$, focus distance $S_1$, fragment depth $S_2$, sensor height $H_s = 0.024\text{ m}$ full-frame 35mm):
    $$\text{CoC}_{\text{signed}} = \frac{f^2}{N \cdot (S_1 - f)} \cdot \frac{S_2 - S_1}{S_2} \cdot \frac{\text{viewportHeightPx}}{H_s}$$
  - The shader uses half this signed diameter as the gather radius, clamped to `[-max_coc_px, +max_coc_px]` where `max_coc_px` scales linearly with `viewportHeightPx / 1080.0` so 1080p preview and 2160p 4K render produce identical blur framing.
- **Tilted focus (Scheimpflug).** Pass 2a (tile bounds) and 2c (gather) share the camera-space plane `dot(n, P) = -d`. Each ray intersects that plane to get its own focus depth. Dolly first turns the plane toward the focused panel about the focus point, then applies manual pitch and yaw. It limits the resulting tilt to about 75°.
- **Bokeh shape.** The optics shader stretches the disc horizontally for anamorphic ratios above 1 and vertically by the reciprocal below 1. It scales a polygonal iris to match the disc's area. Cat's-eye vignetting compresses samples radially by up to 55% at full strength, measured against the visible frame even with overscan.
- **Opt-In Overscan (`lens.overscan_px`):**
  - Default `0` / omitted (zero-cost, byte-identical). When set to `0..96` (1080p height-scaled pixels) or `"auto"` (accounts for maximum axial CA and shaped bokeh reach, capped at 128 reference pixels for extended reach), Passes 1–3 expand their FBOs to `(W + 2m) × (H + 2m)` with a compensated projection frustum (`half_tan_y * (H + 2m) / H`, `aspect = (W + 2m) / (H + 2m)`, CPU-clipped by `clipPlaneQuadToFrustum` against the overscanned frustum) so interior pixels sample identical camera rays, angular pitch, CoC, and IGN jitter, while off-frame near-field geometry and bright highlights spill smooth bokeh halos and bloom across the frame edge instead of popping on exit. Pass 4 (`COMPOSITE_FRAG`), `--mode passes`, `--mode stage`, and the Glass Witness loupe crop cleanly back to the inner `W × H` output frame.
- **Spiral Gather:**
  - `GOLDEN_ANGLE = 2.399963229728653`
  - Sample radius $r_i = \sqrt{(i + 0.5) / N_{\text{taps}}} \cdot R_{\max}$, angle $\theta_i = i \cdot \text{GOLDEN\_ANGLE}$.
  - Sample count uniform `uTapCount`: `56` (Film interactive), `256` (4K final export).
  - Weighting rejects sharp foreground leaking into out-of-focus background (`sample_coc < center_coc` weighted by `smoothstep`), while preserving soft foreground bokeh bloom over sharp midground.
  - Writes `vec4(dofRgbLin, normalizedSignedCoc)` to `RGBA16F` (preserving CoC in alpha for the **Passes** breakdown view!).

#### Pass 3. Two-Tier Separable Bloom (`bloom_prefilter.frag` + `bloom_blur.frag`)
- **3a Prefilter (`W/4 × H/4`, `RGBA16F`):**
  - 4-tap box downsample with Karis luminance weighting `1.0 / (1.0 + luma)` to suppress subpixel/1px specular flicker.
  - Soft-knee brightness threshold (`bloom_threshold`, knee `0.5`).
- **3b Separable blur.** The tight and wide Gaussian passes start at quarter and eighth resolution in the default `"texel"` mode. With `bloom_scale_mode: "physical"` Dolly adjusts the pyramid level, blur step and pass count to keep the 1080p spread of `film.bloom_radius` at the same fraction of frame height.

#### Pass 4. Filmic Composite & Grade (`composite.frag`)
1. Sample the DoF image with optional radial chromatic aberration. Add `(0.65 × tight + 0.55 × wide) × bloom_intensity`.
2. For transparent output, combine DoF coverage and bloom alpha, then recover straight RGB. Apply `2^exposure_ev` to both output types and a radial vignette to opaque output.
3. For SDR, `film.shoulder_mode` defaults to `"channel"`, which compresses channels independently. `"hue_preserving"` compresses the peak above `film.highlight_shoulder` and scales all channels together. Convert to sRGB, then blend the optional display-space `.cube` LUT by `film.lut_strength`.
4. For HDR, `renderSceneHdr` shares Passes 1–3 and bypasses the SDR shoulder. The LUT grades colors above white at the same hue scaled down to SDR range, then restores the intensity. Pass 4 converts linear Rec.709 to BT.2020 and maps linear white to `film.hdr_paper_white_nits`. Screen plates use the same white and transfer.
   - **HDR10 (PQ).** Preserve light levels through 800 nits. For peak excess `x` above 800, scale all channels together to a new peak of `800 + 200 × x / (x + 200)` nits. This smooth roll-off approaches 1000 nits while preserving hue. Encode with SMPTE ST 2084.
   - **HLG (BT.2100).** Undo the nominal 1000-nit display's system gamma of 1.2. Roll the scene peak off above 0.85 (about 820 nits for neutral light) and apply the HLG transfer.
5. Add luminance-weighted grain seeded by frame index and `meta.seed`. With grain off, HDR dithers by ±½ of a 10-bit code step.

**After Pass 4**, the renderer composites visible `space: "screen"` RGBA plates in ascending Z order, preserving object order for ties. Plates sample the frame time directly and bypass the camera, depth test, shutter blur, DoF, bloom, grade, LUT and grain. They appear in Film and the Final tile of Passes.

#### Pass 5. Viewport Modes (`Film` / `Stage` / `Passes`)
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

## 3. Git-Native Project Format (`stage.json` v0.1 / v0.2 / v0.3 / v0.4 / v0.5)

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

Dolly v0.7.0 reads [v0.1](schemas/stage.v0.schema.json), [v0.2](schemas/stage.v0.2.schema.json), [v0.3](schemas/stage.v0.3.schema.json), [v0.4](schemas/stage.v0.4.schema.json) and [v0.5](schemas/stage.v0.5.schema.json). It upgrades older shapes in memory without rewriting untouched files. Every v0.5 addition is optional. Loading or saving an unchanged older stage preserves its schema version. `saveAtomic` validates the stage and serializes it before replacing the file. The serialized JSON must be **smaller than 8 MiB**. At or above that ceiling it returns `StageTooLarge` and leaves the previous file intact.

### Multi-Object Stages, Object Pose Keyframes & Shaped Objects (v0.3)
- **`objects[]`:** Optional array of up to `256` 3D planes rendered in Pass 1 through one shared camera, hardware `GL_DEPTH_TEST` (three-subpass GLES 3.0 / OpenGL 4.1 Core composite: interior depth prepass → back-to-front premultiplied OVER color/coverage → majority-coverage edge depth fill), and one shared DoF + Bloom + Composite pipeline. When `objects` is omitted (`null`), untouched v0.1/v0.2 stages stay byte-identical and take the single-plane fast path.
- **Pose & Keyframes:** Each object owns `pose: { position: [x, y, z], rotation_deg: [rx, ry, rz] }` (right-handed Euler degrees composed in `f64` as `M = T(position) * Ry(ry) * Rx(rx) * Rz(rz)`) and optional `keyframes[]` animating `position` and `rotation_deg` using the same deterministic easing curves (`linear`, `ease_in_out`, `cubic_out`, `expo_out`, `spring`, `hold`) as camera keyframes. A separate four-number `bezier` field can shape the curve. Precomposed `model_view` is clipped on the CPU via `clipPlaneQuadToFrustum` (including float32 near/far error bounds) before GPU rasterization.
- **Shaped Objects:** Optional `alpha_mode: "opaque" | "texture_alpha"` and optional static PNG `mask` on `surface` or per object drive `edgeAlpha` and `outCoverage` from texture alpha and linear `GL_R8` mask luminance (with RGB edge dilation into `alpha == 0` texels and alpha-weighted mipmaps on `texture_alpha` uploads, and `corner_radius_px`/`bezel_mm` defaulting to `0` on shaped objects unless explicitly set). Fully transparent fragments discard before depth write so behind-objects show cleanly through cutouts. Multi-object stages bypass the single-plane analytic `uFastPath` (`uInvZ = 0`) so DoF gathers exact per-pixel depths.

### Clip timing, camera and looks (v0.4)

- **Clip time.** Both root and object `states[]` accept `in_sec` (nonnegative, default 0) and `rate` (greater than 0 through 16, default 1). A clip starts at `in_sec` and advances to `in_sec + max(0, t - t_sec) × rate`. Each side of a crossfade has its own clock. Stills ignore both fields.
- **Camera motion.** Set `keyframes[].camera.arc` to `true` on the destination keyframe to orbit the interpolated target. Dolly interpolates distance, elevation and the shortest azimuth change. The default is straight travel. An incoming `hold` cuts directly to the destination.
- **Object focus.** `lens.focus_object` and `keyframes[].overrides.focus_object` name a world object. A UV without a named target uses the first world object on an object stage. Switching targets starts at the new center unless `focus_point_uv` is supplied. The target carries forward for later UVs. An explicit `focus_distance_m` on the same keyframe wins for that key.
- **Named looks.** Each `looks[]` entry has a unique `id` and any subset of `aperture_fstop`, `exposure_ev`, `light_pool_intensity`, `light_pool_pos`, `background_color`, `cyclorama_inner`, `cyclorama_outer`, `bloom_intensity`, `subpixel_strength`, `glass_reflectivity`, `chromatic_aberration` and `axial_ca`. For each field, Dolly starts with the base settings, applies the look named by `keyframes[].look`, then applies the keyframe's own `overrides`. It interpolates the resolved endpoints with the segment easing.

### Camera motion, focus and light (v0.5)

- **Pass-through keys.** `keyframes[].camera.through` defaults to false. At an interior mark with eligible segments on both sides, position and target follow cubic Hermite curves in raw segment time. They share a time-weighted Catmull–Rom velocity at the mark (C1 continuity), limited to three times the slower neighboring speed. Shot ends, holds, same-time cuts and adjacent arcs prevent pass-through. Roll and other eased values keep their own interpolation.
- **Focus timing.** `lens.focus_window` defaults to the full segment. `keyframes[].overrides.focus_window` replaces it on arrival. Both take `[start, end]` with `0 <= start < end <= 1`. Dolly remaps raw progress into that interval, clamps it and applies the segment easing. A hold still steps at the key. `lens.focus_interp` defaults to `"meters"` for linear distance interpolation. `"diopter"` interpolates reciprocal distance and bounds the result to 0.05–1000 m. With two UV targets on the same object, meters mode interpolates the UV on that panel.
- **Handheld breathing.** `lens.handheld_amount` (0–1, default 0) scales drift in position, target and roll. `lens.handheld_freq_hz` (0.1–4, default 0.45) sets the base frequency. The evaluator samples from `meta.seed` and time in seconds, so the pose at a given time is independent of frame rate. Audio telemetry and keyframe capture use the drift-free move.
- **Animated light pool.** Both `looks[]` and `keyframes[].overrides` accept `light_pool_color` (nonnegative linear RGB) and `light_pool_spread` (two positive numbers). They inherit from `surface` through the look and interpolate component by component. Surface defaults are `[1, 0.97, 0.93]` and `[0.8, 0.5]` respectively.

### Cinema optics and color (v0.5)

| Field | Accepted values | Default |
| :--- | :--- | :--- |
| `lens.tilt_deg` | `[pitch, yaw]`, each −30° to 30° | `[0, 0]` |
| `lens.tilt_align_object` | 0–1 toward the focused panel | 0 |
| `lens.bokeh_anamorphic` | 0.5–2 | 1 (round) |
| `lens.iris_blades` | 0 or an integer from 5 through 9 | 0 (circular) |
| `lens.iris_rotation_deg` | −180° to 180° | 0 |
| `lens.cats_eye` | 0–1 | 0 |
| `film.shoulder_mode` | `"channel"` or `"hue_preserving"` | `"channel"` |
| `film.hdr_transfer` | `"sdr"`, `"pq"` or `"hlg"` | `"sdr"` |
| `film.hdr_paper_white_nits` | 80–400 nits | 203 |

### Panel and plate coordinates (v0.4)

Three optional fields can appear directly on a `StageObject` or in an `ObjectPose`, either the base `pose` or an object keyframe’s `pose`. Each keyframe falls back field by field to the base pose, then the object, then the default below.

| Field | Meaning |
| :--- | :--- |
| `uv_rect` | Source crop `[u0, v0, u1, v1]` in 0–1, origin at top left. Both intervals must increase. The default is the full texture. The panel takes the crop's aspect. Match `surface.virtual_resolution` to the logical crop size for square pixels. A separate `mask` still spans the entire panel. |
| `opacity` | Coverage multiplier from 0 to 1, default 1. |
| `exposure_ev` | World panel emission in stops from −8 to 8, default 0. Film and look exposure use −4 to 4. |

`space` belongs to the object and defaults to `"world"`. With `"screen"`, `pose.position` is `[cx, cy, z_order]`. The center is (0, 0), right and up are positive, and one unit covers half the corresponding viewport dimension. Higher Z draws on top. `plane_width_m` becomes a fraction of viewport width (default 1), and `rotation_deg[2]` sets roll. Plates default to `texture_alpha` with no corner rounding or bezel.

### Lighting, glass and film controls (v0.4)

| Field | Contract |
| :--- | :--- |
| `stage.thickness_mm`, `stage.glass_depth_mm` | Slab depth 0–50 mm and cover glass 0–15 mm, both default 0. Same-named fields on `objects[]` override the stage for individual unshaped world panels. |
| `stage.cast_shadows`, `stage.screen_bounce` | Object shadows require `objects[]` and default to `false`. Cyclorama bounce strength ranges from 0 to 2 and defaults to 0. |
| `stage.lights[]` | Optional array of 1–4 softboxes. Each takes world `position`, positive `spread` [width, height] in meters, counterclockwise `roll_deg`, linear RGB `color` and nonnegative `intensity`. Omit the array to use `surface.light_pool_*`. |
| `surface.light_pool_roll_deg` | Counterclockwise rotation of the single softbox in degrees, default 0. |
| `film.bloom_scale_mode` | `"texel"` (default) or `"physical"`, as described in Pass 3. |
| `film.lut_path`, `film.lut_strength` | Project-relative Adobe `.cube` file with `LUT_3D_SIZE` from 2 to 65 and sRGB display input. Omit the path to disable it. Strength runs from 0 (bypass) to 1 (full, default). |

### Capture metadata (v0.4)

`capture` holds the recipe for `dolly retake`. It requires `url` and can record `script`, `clip_id`, `width`, `height`, `scale`, `wait_ms`, `fps`, `cursor`, `foley`, `clock`, `clip_codec`, `use_gpu`, `color_scheme`, `locale`, `timezone` and `transparent`. Each optional `layers[]` entry has an `id`, CSS `selector`, `z_lift_m` (default 0.06) and `mode` (`crop` by default or `rgba`). Dolly omits URL queries and fragments when recording the recipe. Embedded URL credentials are invalid. Browser storage state stays outside the stage.

Each `anchors[]` entry names a source region with a unique `id` and `uv_bounds` in the same coordinates as `uv_rect`. It may carry an existing `object_id`, a `selector` and a nonnegative `t_sec`. An anchor stores one box. The clip's events file can track a moving subject frame by frame.

### Minimal Example `stage.json`
```json
{
  "schema_version": "0.5",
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
    "focus_interp": "diopter",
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
    { "id": "kf_rack",  "t_sec": 2.5, "easing": "ease_in_out", "camera": { "position": [0.18, 0.06, 0.88], "target": [0.02, 0.0, 0.0], "roll_deg": 0.0, "through": true }, "overrides": { "focus_window": [0.2, 0.8], "focus_distance_m": 0.90 } },
    { "id": "kf_hero",  "t_sec": 6.0, "easing": "cubic_out", "camera": { "position": [0.0, 0.0, 1.85], "target": [0.0, 0.0, 0.0], "roll_deg": 0.0 }, "overrides": { "focus_distance_m": 1.85 } }
  ],
  "cues": [
    { "id": "palette_open", "t_sec": 2.5, "kind": "state_cut", "expect": { "state_id": "palette", "luma_delta_min": 0.015, "tol_ms": 34 } }
  ]
}
```

### Shutter motion blur
- **Deterministic Shutter Motion Blur (`film.shutter_angle_deg`, `film.shutter_samples`):** Optional `shutter_angle_deg` in `[0, 360]` (default effective `0.0`, zero extra passes) and `shutter_samples` in `[1, 16]` (default effective `8` when `shutter_angle_deg > 0`, `1` when `0`). When enabled on moving frames, the shared render graph evaluates the timeline at deterministic centered subframe timestamps `t + ((k + 0.5) / N - 0.5) * (shutter_angle_deg / 360) / fps` (clamped to `[0, duration_sec]`), accumulates linear HDR DoF radiance and straight-alpha coverage across all `N` subframes before Bloom and final Filmic Composite/Grade, and feeds the exact same path in both Studio and export. Held-Time 4K and the 1-second segment cache hash every subframe evaluation and all look overrides so moving shutter frames and animated look changes are never wrongly skipped or mis-cached.

### Right-Hand Inspector Mapping (~12 Primary Sliders)
- **Lens & Focus (4):** Focal Length (`mm`), Aperture (`f/`), Focus Distance (`m`, plus direct click-to-focus on UI plane), Max Bokeh (`px`).
- **Display Surface (4):** Subpixel Strength, Glass Sheen (`glass_reflectivity`), Overhead Light Pool (`light_pool_intensity`), Light Spread.
- **Film (4):** Bloom Intensity, Exposure (`EV`), Vignette, Film Grain.
*(Advanced parameters like `subpixel_layout`, `pixel_gap`, `subpixel_gain`, `bloom_threshold`, `highlight_shoulder`, and `cyclorama` live in a collapsible section or directly in `stage.json`.)*

---

## 4. Kiln GPU Viewport & Headless Contract

Dolly depends on [Kiln](https://github.com/0xBreadguy/kiln) as a pinned git dependency in `build.zig.zon` (currently `v1.2.0`). This section is **aligned directly with Kiln's contract** in [kiln/ARCHITECTURE.md](https://github.com/0xBreadguy/kiln/blob/v1.2.0/ARCHITECTURE.md) (`kiln.gfx.viewport` + `kiln.headless`), plus the small additions Dolly requests for 4K rendering and interactive click-to-focus.

### 4.1 Locked Two-Phase Custom GPU Viewport (`kiln.gfx.viewport`)
Aligned with Kiln's tagged `CustomElement.payload` pattern (preserving the `ReleaseFast` tagged-union guardrail):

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

### 5.1 CLI + MCP

#### Project setup and diagnostics

- `dolly init <dir> [--preset <name>] [--scored] [--duration <sec>] [--fps 24|30|60]` creates a stage and sample UI frames. `--scored` adds procedural sound.
- `dolly meta <dir> [--duration <sec>] [--fps 24|30|60] [--seed <N>] [--name <str>] [--json]` reads or atomically edits metadata. It leaves timeline items in place. JSON includes `changed` and warnings for items past the end.
- `dolly inspect <dir> [--gpu] [--json]` summarizes timing, surface settings and track counts. Text output probes the GPU. JSON skips that probe unless `--gpu` is set.
- `dolly validate <dir> [--strict] [--json]` checks the stage, references and media without a GPU. Errors fail the command. `--strict` also fails on warnings.
- `dolly doctor [--capture] [--json]` checks the headless graphics environment, `ffmpeg`, encoders and `ffprobe`. Add `--capture` to check Node and the browser.

#### Capture and direction

`dolly capture <url|file.html> --dir <dir>` runs an embedded Node script against Chromium over the DevTools Protocol. `--size WxH` and `--scale 3|4` set logical size and pixel density. `--wait-ms`, `--gpu`, `--color-scheme light|dark`, `--locale` and `--timezone` control the capture environment.

- **Scripted takes.** `--script capture.json` drives screenshots and interaction clips. `--clip <id>` selects a clip and `--object <id>` targets an object. Clips support `--fps 24|30|60`, `--clock virtual|realtime`, `--cursor` and `--clip-codec png|libx264rgb`. The default PNG-in-MOV stores independently decodable frames. Dolly writes `ix.<clip>.<kind>.*` cues and a sibling `<clip>.events.json` with interaction timing and coordinates. `--foley` adds grouped UI sounds and audio cues. The recorded files are the deterministic inputs to rendering.
- **Live Layers.** Repeat `--layer <id:selector[:z[:crop|rgba]]>` to lift elements into separate objects. On each clip frame Dolly measures visibility and bounds, then uses paused Web Animations API (WAAPI) effects to hide the selected elements for a clean plate. It cancels the effects after capture and checks focus and scroll. `crop` animates a crop of the original picture. `rgba` isolates the element against transparency and rejects unsupported backdrop filters.
- **Background and redaction.** `--transparent` clears the browser's default background and forces PNG clips for alpha. Repeat `--mask <selector>` with an optional color (for example `--mask '#email=#222'`) to cover matching boxes before each screenshot, including isolated layers. Each CLI mask must match an element. Using one suppresses the saved capture recipe. For repeatable redaction, put `masks[]` in the script. `--storage-state <json>` supplies browser state for this run only.

#### Retakes, titles and shot scripts

- `dolly retake <dir> [--url <url>] [--storage-state <json>] [--clip <id>] [--object <id>] [--gpu]` reruns the saved `capture` recipe. Supply browser state again if needed. A filtered clip retake keeps the selected clip's place in the film. Missing selectors produce warnings.
- `dolly card --text <str> --out <png>` renders text with optional `--subtitle`, `--font`, `--font-size`, `--color`, `--bg`, `--size` and `--scale`. Add `--into <dir> [--id <id>] [--at <sec>] [--duration <sec>]` to place the card on the timeline as a screen plate.
- `dolly direct <dir> [--script shots.json | --auto] [--events <events.json>] [--bundle <dir> [--at <sec>]] [--out-stage <path>] [--dry-run]` compiles shots into camera and object keyframes. `--auto` frames interactions. `--bundle` imports an [Open Capture Bundle](docs/capture-bundle.md) with one recording, one `.events.json` and optional layers. Import alone adds media, cues and anchors without directing the camera. `--dry-run` prints the proposed stage.

#### Studio and export

- `dolly open <dir> [--verify-studio <out_dir>] [--record <script.json> --out <film.mp4> ...]`
  - Launches the native 60fps Kiln Studio UI: the picture (**Film / Stage / Passes** plus **The Glass Witness** live 6× optical subpixel loupe toggled via `L` / `view.loupe` and aimable via `act set_loupe`), a settings panel that shows what is selected (the film's look, a keyframe, or a sound), and one timeline (cues, screens, camera keyframes with optional curves, sound rows). Click-to-focus, keyframe add / drag / retime / duplicate / delete / easing, 4 shot presets, whole-session provenance-tagged undo, background export with progress, cancel and the cue report, and live two-way `stage.json` sync.
  - **Live Co-Director Socket (`src/agent/bridge.zig`):** Starts a resilient, project-hash-scoped per-user Unix-domain socket (`dolly-<8hex>` via `kiln-agent`'s `LiveSocketServer`, pumped with bounded outbound draining `pollDrain` and occlusion-aware `WindowLoopPolicy` that suppresses `swapBuffers()` while occluded/minimized/screen-locked so MCP calls never stall on display vsync) backed by an `AgentSession` with offscreen-FBO PNG capture, auto-scroll-into-view for scrolled-out inspector controls with atomic batch rollback, a topbar **Policy Pill** (`Agent: Co-Direct` / `Agent: Inspect` wired to `AllowFn`), active user-drag refusal (`action_refused`), coalesced `Agent:` undo batches with one-click Undo notices, a translucent spring-driven **Ghost Reticle** `CustomPass` on agent viewport focus-racks, and structured optical `meta_json` on `stage.camera_focus` and `stage.loupe`. All `kiln-agent` imports stay isolated behind `src/agent/bridge.zig`, and Dolly embeds zero LLMs.
  - **Scripted Offscreen Studio Recording (`src/studio/recorder.zig`):** `--record <script.json> --out <film.mp4>` runs real `StudioApp` + `LiveStudioHost` + an attached `McpServer` offscreen on EGL/CGL under a deterministic virtual clock, injecting scripted human input (`human_click`, `human_move`, `human_drag`, `human_key`, `human_text`, `human_wheel`) through the shared `StudioInputRouter` and streaming GPU `ReadbackRing` frames directly into `ffmpeg` (restoring `stage.json` afterward so recordings are reproducible and non-destructive).
  - Undo is a stack of whole-stage JSON snapshots held by `StageSession` (`checkpoint` once per action or drag). Edits that build new slices re-home the stage through `StageSession.rebuild()` (serialize, parse, swap) so nothing outlives a temporary buffer.
  - Export never renders in the UI process. The studio writes the current stage to `out/.export-stage.json` and runs `dolly render <dir> --4k --stage-file <snapshot> --progress --out out/<name>.rendering.mp4`, renaming the result over the previous export only on success. This keeps one render graph (rule 1) and leaves the studio editable while it runs.
- `dolly render <dir> [--4k | --1080p | --size WxH] [--mode film|stage|passes|sound|cut_sheet] [--taps <1..256>] [--codec h264|hevc10|prores4444|png-seq] [--transparent] [--stems] [--hdr sdr|pq|hlg] [--otio <path>] [--otio-file-urls] [--stage-file <path>] [--out <path>] [--progress]`
  - `--still <sec>` or `--frame <N>` selects a PNG. `--frames <a..b>` exports the half-open range [a, b). It excludes stills, sheets, remux and segment caching.
  - `--cut-sheet <png>` or `--mode cut_sheet --out <png>` renders a contact sheet in film order. Dolly prioritizes pairs around camera cuts and state transitions, then interaction and marker cues, then start, midpoint and end. Up to 16 tiles share one context and media set. `--size` sets tile size (default 480×270). The CLI caps taps at 64. `--cut-sheet-report <json>` adds frame numbers, selection reasons, focus, camera speed, visible object counts and center CoC.
  - `SceneMediaSet` owns a shared `MediaPool`. Objects using the same source path and alpha treatment share still textures or a clip probe and frame index. Crops at the same clip time can share one decode and upload. Retimed states can sample different frames in the same draw.
  - **HDR video.** `--hdr sdr|pq|hlg` overrides `film.hdr_transfer`. PQ and HLG require opaque Film video with `hevc10` or `prores4444`. H.264, PNG sequences and transparent backgrounds require SDR. Stills default to SDR even on HDR stages. Explicit PQ or HLG on a still fails. Sheets and stream-copy remuxes reject `--hdr`.
  - **10-bit encoding.** `readbackRgb16` reads the opaque `RGBA16F` HDR target into top-down `rgb48le`. FFmpeg converts to limited-range 10-bit 4:2:0 HEVC or 4:4:4 ProRes with BT.2020 primaries, `bt2020nc` matrix and `smpte2084` (PQ) or `arib-std-b67` (HLG) transfer metadata. PQ HEVC also carries 1000-nit mastering display metadata. A zero framebuffer fails HDR export.
  - SDR headless EGL/CGL virtual-clock render (`256` golden-angle DoF taps) using Kiln's async double-PBO `ReadbackRing` straight into native `ffmpeg`:
    - `h264`: GPU-packed BT.709 `nv12` (1.5 B/px, −81% bandwidth vs `rgba64le`) into `libx264` (`yuv420p`, `-crf 16`, `+faststart`, AAC 256k), falling back to `rgba` when dimensions aren't mod-4 or GPU pack is unavailable.
    - `hevc10`: GPU-packed 10-bit BT.709 `p010le` (3 B/px, −62.5% bandwidth vs `rgba64le`, `GL_RGBA16F` final target) into `libx265` (`yuv420p10le`, `-crf 16`, `-tag:v hvc1`, `+faststart`, AAC 256k), falling back cleanly to `rgba16_from_half_float` (`rgba64le`) when dimensions are odd or GPU `p010` init fails.
    - `prores4444`: GPU 16-bit `rgba64le` from `GL_RGBA16F` into `prores_ks -profile:v 4` (`yuva444p10le` when `--transparent`, else `yuv444p10le`, `pcm_s24le` audio).
    - `png-seq`: writes lossless `frame_%06d.png` into the output directory via Kiln's stateful `PngStreamEncoder` (16-row damage band reuse across consecutive frames). Still PNGs, `dolly init` sample frames, and `--sound-sheet` use `kiln.headless.png.encodePng`/`encodePngBottomUp` with atomic symlink-safe writes.
  - **Held-Time 4K:** In `.film` mode, `pipeline.zig` hashes every optical input to Passes 1–3 (camera pose/FOV, lens/DoF/`axial_ca`, surface/light pool, bloom threshold/radius, background/transparency, active/next state textures and video frame index). Consecutive held frames skip Passes 1–3 and reuse the HDR DoF + Bloom FBOs; Pass 4 still runs whenever `grain_amount > 0` (so `uFrameIndex`-seeded grain never freezes) or Pass 4 grade inputs change. On the SDR readback path, when `grain_amount == 0` and Pass 4 inputs also match, `render_4k.zig` reuses the previous readback frame bytes directly with zero GPU work, producing bit-identical output.
  - **Segment cache v13.** `--cache` or `--cache-dir <path>` splits video into one-second closed groups of pictures. The `dolly-seg-cache-v13` key covers the GPU and driver, output settings, seed, determinism epoch, evaluated frames and subframes, media and masks, lighting, physical bloom, slab and glass settings, LUT content and strength, tilt and bokeh settings, shoulder mode, paper white and the selected output transfer. Dolly concatenates cached and newly encoded segments by stream copy, then muxes the audio.
  - `--remux <existing_video>` rebounces audio and copies the video stream. Without `--out`, the source video is also the destination.
  - **Atomic publication.** Video renders and remuxes write a temporary sibling, verify it when enabled, then rename it over the destination. The CLI defaults to verification for stages with cues or audio. Override with `--verify-cues` or `--no-verify-cues`. A failed check writes `verify-cues.json` beside the output and preserves the previous film. `--publish-on-verify-fail` publishes that candidate anyway and still exits unsuccessfully. PNG sequences use staged frame replacement with rollback and cannot request cue verification.
  - **Manifest.** `--manifest <path>` on a still, video or remux records the Dolly version, serialized stage and asset hashes, render settings and frame range, output size and SHA-256, optional audio master hash and verification status. Dolly rechecks asset hashes and writes the manifest before renaming the media. The movie publishes last, with rollback for staged sidecars.
- `dolly deliver <dir> --spec <deliverables.json> [--only <id1,id2>] [--json] [--dry-run]` plans named container exports from one stage. Each `targets[]` entry requires `id` and `out` and may set `size` (or `width` and `height`), `codec`, `hdr_transfer`, `dof_taps`, `transparent`, `frames`, `verify_cues`, `manifest` and a `poster_frame` / `poster_out` pair. Each target inherits the stage transfer unless overridden. Posters always use SDR. Output paths stay inside the project. Dolly checks all targets for collisions before rendering. A dry run only plans. Each selected target reports its own result and any failure makes the command exit unsuccessfully.
- `dolly bounce <dir> [--stems] [--sound-sheet <png>] [--out out/audio/master.wav]`
  - Pure-CPU headless audio-only bounce (no EGL/GPU or audio device required): writes 48 kHz f32 `master.wav`, optional per-stem WAVs, and `out/audio/report.json` for fast audio iteration.
- `dolly audio import <file> --into <dir> [--stem <id>] [--prompt "..."] [--tool "..."] [--seed <N>] [--take <id> [--activate]]`
  - Converts any external audio asset once via `ffmpeg` to 48 kHz f32 WAV under `audio/stems/`, records SHA-256 + provenance metadata, and wires it into `stage.json`.

#### Flattened OpenTimelineIO (OTIO) export

[`src/export/otio.zig`](src/export/otio.zig) writes one video clip for the delivered range. Camera moves and cuts are baked into the movie. In-range cues become clip markers rounded to local frames, with the original ID, kind and time in metadata.

- `dolly render <dir> --out film.mov --codec prores4444 --otio film.otio --stems` writes a sidecar and, for a scored stage, an isolated `film.audio/` bounce. The directory follows the sidecar basename (`<target>.audio/`). For a scored stage, omitting `--stems` links the master mix. With stems it links unmuted tracks in stage order plus a Reverb Return for `stems/_reverb.wav` when present. Mute the movie's embedded audio when mixing external tracks.
- Dolly stages the bounce directory, manifest and sidecar beside their destinations. It swaps them by atomic rename, then installs the movie last. If publication fails, it rolls back earlier swaps in reverse order and keeps backups it cannot restore. It refuses to replace a bounce directory containing unrelated files.
- `--remux` with `--otio` checks the copied video even when cue verification is off. Frame count must match, fps must agree within 0.000001 and every presentation timestamp relative to file start must fall within 0.05 frame of `i / fps`. A mismatch fails with `OtioRemuxTimingMismatch`.
- For existing media use `dolly otio <dir> <video_path> [--out <path>] [--stems] [--master-audio <wav>] [--frames <a..b>] [--audio-range full|trimmed] [--file-urls] [--stage-file <path>]`. The default output replaces the video extension with `.otio`. For external audio on a range starting after frame zero, specify `full` to offset into full-length WAVs or `trimmed` to read from zero. Media URLs are relative to the sidecar by default. Use `--file-urls` here or `--otio-file-urls` on render for absolute file URLs.

#### GitHub Action

The [composite action](action.yml) runs headlessly on Linux x86_64 and arm64 with Mesa software rendering. It verifies a pinned release against `SHA256SUMS.txt` before extraction or accepts a preinstalled `dolly-bin`. It runs `doctor` and `validate` before `render` or a multi-target `deliver-spec`. See the [workflow examples](docs/github-action.md) for cue verification, manifests, cut sheets and artifact upload.

#### MCP

`dolly mcp <dir> [--attach | --headless] [--gpu]` serves JSON-RPC over stdio. By default it attaches to Studio's project socket when available and otherwise runs headlessly. `--attach` requires Studio, `--headless` skips attachment, and `--gpu` enables offscreen Studio UI capture. [The MCP guide](docs/mcp.md) covers `get_stage`, `snapshot`, `act`, `seek`, `render`, `verify_cues` and the five built-in Kiln tools.

### 5.2 Post-Export Cue-Sync & Loudness Verification (`verify_cues.zig`)

`dolly verify-cues <dir> <media_path> [--frames <a..b>] [--out <json>]` prints the report and exits 1 on a failed check. For an excerpt, pass the same range used to render it. Both commands accept `a..b` (exclusive end), `a..=b` (inclusive end), `a..` and `..b`. The verifier offsets cues to the excerpt's clock and skips measured cues within half a frame of either boundary. It keeps the true-peak check while relaxing the full-film integrated loudness target. Without explicit cues, it derives state cuts from the primary state list.

For visual deltas, `verify_cues.zig` selects a 256-entry linearizing LUT from the delivered stream's transfer tag. PQ uses the ST 2084 EOTF. HLG uses the inverse BT.2100 signal curve and nominal 1000-nit display response. Both divide by the stage's paper white so cue thresholds remain in multiples of white even with a transfer override.

1. Probes the **actual delivered media file** (`ffprobe` stream PTS/fps/duration + `ffmpeg` frame/audio analysis—never trusts internal render counters alone). Visual timing numbers decoded frames on the stage's `1/fps` grid, so the video packets' timestamps must sit evenly on it, within a quarter frame. When they follow the stage's cadence the averaged frame rate is ignored, so a held last frame doesn't fail it; a variable-frame-rate file (dropped or duplicated timestamps, or an offset of more than a quarter frame) sets `stream.nonuniform_timing` and fails every visual cue with `nonuniform_frame_timing`. Measured times come from the frames' own timestamps, so a smaller sub-frame offset still counts. Times count from the file's start: a video or audio stream muxed with an offset plays late and is measured late (frames are numbered from the video stream's start, reported as `stream.video_start_sec`; audio is decoded on its own timestamps, padded with silence before it starts and across any gap of more than a millisecond, with `stream.audio_start_sec` reported).
2. For each `state_cut` cue at `t_sec`, in a window of the transition plus 0.35 s on each side. The verifier replays `timeline.zig`'s state timeline frame by frame (a test checks it against `timeline.evaluate` on random stages): a state shows from the first frame whose time `k/fps` is at or after its own, a crossfade is a smoothstep, and a later state that switches in before a fade finishes cuts it short (a cut replaces it outright; a fade starts from it at full, so it first jumps the rest of the way). A state's change is the frames where its share of the picture rises. A frame step two states' changes share goes to the larger of the two, and since their pixel changes can cancel or add there, the expected centre becomes a range covering both. A state outweighed by a later one on every frame where it would come on screen (replaced before it shows, or showing only as the start of a bigger change) fails as `state_hidden_by_next_state`. A cue is expected on its own clock: a cue 20 ms after the state it names expects that state's change 20 ms late, and a cue on the first state or naming a state the stage doesn't have is timed as a lone change at its own time. A hard cut is the largest frame-to-frame linear-light delta, expected on the first frame that shows the state (a cut between two frames can only appear on the next one). A crossfade (any length) is located by sliding its drawn profile across the window and taking the placement with the most block-mean excess over keyframe-aware local baselines, so a late fade is measured whole and a stronger change elsewhere wins over a blip on the span; its centroid is compared with the drawn profile's, the signal must come from that transition itself, and a single-frame jump where a multi-frame fade belongs fails as `hard_cut_where_crossfade_expected`. Another state's transition is masked out (never a placement, a baseline or the hard-cut peak) when the film shows it where and how it was drawn and the picture stays changed afterwards, judged in place with every other transition set aside: a stronger neighbour can't stand in for the cue's own, and a planned neighbour that didn't happen hides nothing. Either kind must leave the picture changed, judged per pixel because two states can share block means: a flash (a frame or two of something else, then back) fails as `flash_where_transition_expected`, and so does a fade whose block means overshoot and come most of the way back. A transition too long to decode within the 64 MiB analysis limit is refused as `transition_too_long_to_verify`. Records `measured_t_sec` and `delta_ms`. Known limit: a transition whose picture change is smaller than the camera's own frame-to-frame motion (mid-move in a macro shot, or a crossfade of about a second or more through a fast move) can't be told apart from that motion, and its cue fails, usually as `timing_out_of_tolerance`. Put state changes where the camera is still or slow, or check such a film by eye and render it with `--no-verify-cues`. Pile-ups of several states within a few frames can also fail on a correct render, when a bigger neighbouring change shares a short fade's frames (the model assumes the neighbour's picture change is no larger than the cue's own). Detection limit: a broken render that still puts a change of about the right size near the right time can pass. Fuzzing with deliberately broken renders found these shapes: a cut rendered as a fade of a frame or two or over a neighbour's running fade, and a state dropped or shifted where a neighbouring transition's change fills its place (a neighbour's fade still running, or the jump to full when the next fade starts).
3. For each `audio_beat` cue (when audio is muxed): extracts decoded PCM from the **delivered media only** (a stem WAV beside it is never evidence; `expect.stem_id` is informational), high-passes at 200 Hz to drop sub-bass ripple, and takes the strong onset nearest the cue. If none lands within tolerance, a full-band onset that starts a sustained rise and sits nearer the cue is used instead (a sub kick). Cues within 0.35 s of the start get a silent lead-in: silence is what plays before the audio, and anything synthesized there could invent an onset. Reports AAC priming/padding drift (e.g., Remotion #7099-style 21–46ms shift) against `tol_ms` (default `34 ms`, ~2 frames at 60fps).
4. Runs `ffmpeg ebur128=peak=true` on the decoded delivered audio to verify Integrated LUFS, LRA, and True Peak (`dBTP`) against the applicable `audio.master` targets.
5. Reports `ok`, stream metadata, cue counts, maximum absolute timing error, per-cue results and loudness measurements when available.

---

## 6. Deterministic Sound Engine & Camera Modulation (Dolly Sound)

### 6.1 Core Sound Invariants
1. **One Audio Engine, Two Hosts (Offline Cached Bounce Only):** `src/audio/mixer.zig` renders deterministic **48 kHz 32-bit float stereo** buffers for exactly `totalFrames() * (48000 / fps)` samples (`fps ∈ {24, 30, 60}` divides `48000` cleanly into `2000`, `1600`, or `800` integer samples/frame). Both `dolly render` and `dolly open` consume this exact bounce—never a divergent realtime DSP graph.
   - `mixer.zig` caches per-stem dry buffers + the shared reverb-return buffer. In `dolly open`, Mute/Solo/Gain edits are instant buffer gain-sums through the same master limiter; DSP, source, or keyframe edits trigger a ~150 ms debounced background re-bounce (~50–250 ms for a typical 4–10 s film, < 2 s for 60 s) and crossfade cleanly.
   - **Studio playback backend (`dolly open` only):** Thin **SDL3 audio stream** (`SDL_INIT_AUDIO` + `SDL_AudioStream`) riding on Kiln's existing SDL3 desktop host (PipeWire / PulseAudio / ALSA / CoreAudio with zero new C dependencies). During playback, the audio stream sample counter is the master clock driving the playhead. `dolly render`, `dolly bounce`, and `dolly mcp` never open an audio device.
2. **Fixed Channel Strip & Shared Room Bus:** Mirroring the fixed 5-pass shader pipeline, there are no arbitrary insert chains, plugin hosts, or user buses. Every stem passes through one fixed strip:
   - `Source` → `High-Pass` (TPT SVF) → `Low-Pass` (TPT SVF, `cutoff_hz`, `q`) → optional static 2–3 band EQ → `gain_db` → `pan` (constant-power) → `send` (`0..2`).
   - **TPT State-Variable Filters (Zavalishin):** Mandatory everywhere a parameter can be modulated, preventing the instability and zipper clicks of direct-form RBJ biquads under fast camera motion.
   - **Single Shared Room Reverb:** Summed post-fader sends pass through one **offline overlap-add radix-2 FFT convolution** (~150 lines of pure Zig, no partitioned realtime scheduler needed). Default impulse is seeded procedural decaying noise (`rt60_sec`, `predelay_ms`, `damping_hz`, zero binary assets); an optional custom 48 kHz WAV IR is supported.
   - **Master Bus:** High-pass (default 22 Hz) → optional 2-pass loudness normalize to `target_lufs` (or explicit `gain_db` when `normalize: false`) → **4× oversampled true-peak lookahead limiter** (default ceiling `-1.5 dBTP` to leave ~0.5 dB headroom for AAC overshoot so delivered MP4 stays `≤ -1.0 dBTP`) → optional `fade_out_sec`. No master glue compressor.
3. **Closed Source Set (WAV + 3 Procedural Primitives):**
   - `wav`: 48 kHz f32 WAV on disk (import with `dolly audio import`), with optional `takes[]` + `active_take` (max 8) and `provenance` metadata (`tool`, `prompt`, `seed`, `sha256`) for A/B auditioning. Dolly never executes generative models internally.
   - `hit`: Sample-accurate one-shot transient (WAV sample or built-in deterministic voices: legacy `click`, `knock`, `tick`, plus tactile UI voices `tap`, `key`, `chime`) triggered by `cue:<id>`, `cue:<prefix>*`, `cue:*`, `state:<id>`, `state:*`, `t:<sec>`, or `every:<sec>`. Cue and state triggers follow their timeline entries when retimed. Optional `variation: { pitch_cents, gain_db, pan, decay_pct }` applies cue-ID-seeded per-hit variation from independent parameter substreams so adding or retiming hits never alters neighboring hits.
     `HitSource.sync_ms` advances playback by the specified number of milliseconds, rounded to samples and clamped at sample zero. This lets a swell peak on a trigger. Reports retain the trigger time.
   - `tone` generates saw, sine or triangle voices with detune and an attack/release envelope. With `ToneSource.end_notes`, each voice glides from its starting note to its target over the tone's duration. Frequency changes exponentially so equal times span equal musical intervals.
   - `noise`: Seeded filtered room tone / bed.
   - Per-stem PRNG seeds derive from `meta.seed ^ hash(stem.id)` so adding/reordering stems never perturbs other stems' noise.
4. **Camera and object modulation**
   - Keyframes support `easing: "hold"` (right-continuous at exact cut timestamps `t == kf.t_sec`, rejecting `bezier` on `hold`) for multi-shot hard camera cuts without interpolated travel.
   - Because `timeline.evaluate()` is already a pure function of continuous `f64` time, `modulation.zig` samples camera and object telemetry at **control rate (750 Hz, 1 sample per 64 audio samples)** independent of `meta.fps`:
     - `camera.speed` (central difference of `camera_pos` with fixed `dt = 1/240 s`, in m/s; clamped strictly inside `timeline.shotBoundsAt(s, t)` so hard camera cuts never inject Dirac velocity spikes into speed-driven rides)
     - `camera.distance_m` (`|camera_pos - camera_target|`)
     - `camera.velocity_z` is the signed rate of change of camera-to-target distance in m/s. Negative values push in and positive values pull back. Differences between adjacent control samples stay inside the shot.
     - `object:<id>.screen_x` projects the center onto the horizontal screen axis (−1 left, +1 right), clamped to ±1.5. Screen plates already carry this coordinate.
     - `object:<id>.distance_m` measures center depth along the camera's forward axis, floored at 0.05 m.
     - `object:<id>.coc` gives the unsigned circle-of-confusion radius in 1080p reference pixels, capped by `lens.max_coc_px`. Screen plates return zero.
     - `lens.focus_distance_m`
     - `lens.aperture_fstop`
     - `state.transition_mix`
   - Per-segment keyframe easing (`cubic_out`, `expo_out`, etc.) produces step discontinuities in raw speed at keyframes. Every ride therefore runs a deterministic **asymmetric one-pole envelope follower** (`attack_sec`, `release_sec`, 10–90% times, e.g. `0.33 s` up / `2.0 s` down) in normalized `[0, 1]` space, **always baked from `t = 0`**, before mapping to `out: [lo, hi]` (`lin`, `exp` log-Hz, or `db`).
   - Stems share one pose evaluation per referenced object per control tick. The mixer interpolates baked control values between ticks for each audio sample.
5. **Single Canonical Duration:** `meta.duration_sec` stays the only timeline length (no hidden `tail_sec` video-padding). To let a 5.5 s reverb tail ring out over black or a held frame, extend `meta.duration_sec` (`timeline.evaluate()` already clamps past the last keyframe). The verifier flags `tail_truncated` if energy in the final 100 ms exceeds `-50 dBFS` without `fade_out_sec`.
6. **Determinism Boundary:** Bit-exact SHA-256 parity for identical target + build mode (and identical across `meta.fps ∈ {24, 30, 60}`), using `f64` phase accumulators, no fast-math, and fixed summation order. Cross-architecture verification uses a null-test residual `≤ -100 dBFS`.

### 6.2 Schema Evolution (`stage.json` v0.1 → v0.2 → v0.3 → v0.4 → v0.5)

- **Version policy.** The loader accepts only the five versions in §3. `saveAtomic` preserves the version of an untouched project. Edits promote the version as needed and never downgrade it. v0.2 introduces stem audio and labeled cues. v0.3 adds object tracks and shaped surfaces. v0.4 extends the same stem and ride structures.
- **v0.5 telemetry.** Audio rides follow the directed pass-through curves and timed focus pulls. `evaluateForTelemetry` excludes handheld breathing, so a locked shot still reports zero camera speed. The audio schema stays unchanged. After edits, `ensureV5` promotes stages that use any v0.5 field, including explicit defaults. Loading and plain saves skip this promotion.
- `audio.stems[].source.hit.sync_ms` accepts 0–1500 ms and defaults to 0.
- `audio.stems[].source.tone.end_notes` is optional. Supply exactly one valid target per `notes` entry, for example `"notes": ["A2", "E3"], "end_notes": ["A3", "E4"]`. The glide runs from `start_sec` to `end_sec` (default film end). Omitting the array keeps pitch fixed.
- `audio.stems[].rides[].from` also accepts `camera.velocity_z`, `object:<id>.screen_x`, `object:<id>.distance_m` and `object:<id>.coc`. Replace `<id>` with an existing object ID. All four use the 750 Hz clock in §6.1.
- Use `kind: "marker"` and an optional `label` in `cues[]`. A marker needs no `expect`.
- Each stem saves `mute`. `solo` belongs to the Studio session and never enters `stage.json` or the export.
- **v0.2 audio example.** The mixer treats the legacy `{ path, offset_sec, gain_db }` shape as one WAV stem.
```json
"audio": {
  "master": {
    "normalize": true,
    "target_lufs": -16.0,
    "gain_db": 0.0,
    "ceiling_dbtp": -1.5,
    "highpass_hz": 22.0,
    "fade_out_sec": 0.35
  },
  "reverb": {
    "ir": { "noise": { "rt60_sec": 5.5, "predelay_ms": 12.0, "damping_hz": 4500.0 } },
    "return_db": -3.0
  },
  "stems": [
    {
      "id": "ticks",
      "label": "Ticks",
      "color": "#9AA4B2",
      "source": { "hit": { "at": ["cue:palette_open", "state:*"], "voice": "click", "decay_ms": 30.0 } },
      "highpass_hz": 900.0,
      "gain_db": -9.0,
      "pan": 0.0,
      "send": 0.25,
      "mute": false
    },
    {
      "id": "pull",
      "label": "Pull",
      "color": "#E07A3D",
      "source": { "tone": { "wave": "saw", "notes": ["A1", "A0"], "detune_cents": 7.0, "attack_sec": 0.6, "release_sec": 1.8 } },
      "lowpass_hz": 84.0,
      "lowpass_q": 2.5,
      "gain_db": -6.0,
      "send": 0.45,
      "rides": [
        {
          "param": "lowpass_hz",
          "from": "camera.speed",
          "mode": "absolute",
          "enabled": true,
          "in": [0.0, 2.5],
          "out": [70.0, 450.0],
          "curve": "exp",
          "attack_sec": 0.33,
          "release_sec": 2.0
        }
      ]
    },
    {
      "id": "bed",
      "label": "Music Bed",
      "source": {
        "wav": {
          "path": "audio/stems/bed.wav",
          "offset_sec": 0.0,
          "takes": [
            { "id": "t1", "path": "audio/stems/bed-t1.wav", "provenance": { "tool": "recorder", "prompt": "...", "seed": 42, "sha256": "..." } }
          ],
          "active_take": "t1"
        }
      },
      "gain_db": -4.0,
      "send": 0.0
    }
  ]
}
```

### 6.3 Agent Observability Without Ears (`audio-report.json` + Sound Sheet PNG)
Every `dolly bounce` / `dolly render` writes `out/audio/report.json` containing:
- **Master & Per-Stem Metrics:** Integrated/short-term (10 Hz)/momentary LUFS, true peak (`dBTP`), LRA, crest factor, active ranges, DC/clip counts, and 5-band energy (`sub`, `low`, `mid`, `high`, `air`) per marker segment.
- **Telemetry Percentiles:** Min / P50 / P90 / Max of each camera signal (`camera.speed`, `camera.distance_m`, etc.) so agents calibrate `rides[].in` ranges from real numbers rather than guessing blind.
- **Ride Utilization & Hit Salience:** Per-ride actual `min`/`max`/`pct_clamped`, plus **per-hit salience** (stem energy vs. rest of mix in its dominant band at each onset) as the quantitative check for "are the ticks audible?".
- **Lint Flags & Bounce Delta:** Structured warnings (`inaudible_stem`, `ride_stuck`, `ride_overrides_base`, `tail_truncated`, `clipping`, `reverb_louder_than_dry`) plus `delta` against the previous bounce. Ride `mode` defaults to `"absolute"` (replacing the stem's base value, flagged by `ride_overrides_base:<stem>.<param>` when a non-default base is set); set `"mode": "offset"` to modulate relative to the stem's base value (additive dB/pan/send/linear-Hz delta, or multiplicative ratio for `curve: "exp"` filters).
- **Sound Sheet PNG (`--mode sound`):** Headless composite of aligned waveforms, labelled markers, baked ride curves, and the short-term LUFS curve—the audio counterpart to `--mode passes` for multimodal inspection.

### 6.4 Kiln Studio UI Integration (`dolly open`)
- **Sound Lives In The Timeline (No Separate Mix Desk, No Separate Screen):** Avoid skeuomorphic console knobs, vertical faders, live FFT analyzers, and musical BPM/bar/key grids. The Audio row of the timeline opens into one row per sound; selecting a sound puts its sliders in the settings panel, where a camera-ridden setting is marked "set by the camera" (the slider edits the top of the ride's `out` range). The picture stays on screen the whole time.
- **Timeline & Meters:** Color-coded stem rows with Mute/Solo (`M`/`S`, solo is session-only), a baked camera-ride row under the selected ridden stem, playhead level meters and a loudness panel (integrated LUFS, true peak, loudness range, lint flags) beside the picture while the sound rows are open.
- **Kiln Primitives:** Prototype min/max waveform & ride-curve strips through Kiln's existing `app_custom` hook first (upstreaming a single instanced anti-aliased polyline/data-strip primitive to Kiln once proven).

### 6.5 Explicit Non-Goals (Cut From Scope)
- Web Audio or any browser/JS audio runtime.
- Realtime DSP mixing graph or live seek-state filter replay.
- BPM / bar-beat-tick / musical key / MIDI / piano roll / sequencer.
- Arbitrary per-stem insert chains, VST/LV2/CLAP plugin hosting, user buses, sidechain, or per-stem/master compressors.
- In-app AI audio generation or stem separation (external tools produce WAVs; Dolly tracks provenance & takes).
- 44.1 kHz mixing, live microphone recording, surround sound, or in-engine resampling/codec decoding (convert once at import via `ffmpeg`).
- Rotary knobs, vertical console faders, separate Mix view, live FFT spectrum widget, persisted `solo`, or `tail_sec` video-padding.

---

## 7. Early milestones

### Milestone 1 — First Macro Subpixel + DoF 4K Frame *(Landed — Proof of Visual Quality)*
**Goal:** Produce a genuine, production-grade `3840×2160` macro still & 3-second 60fps MP4 clip on disk—validating the fixed shader pipeline, `RGBA16F` depth-in-alpha CoC DoF (`256` taps), RGB subpixel mask + `fwidth` anti-shimmer pullback, overhead Gaussian light pool, Fresnel sheen, quarter-res bloom, and filmic composite.
- **Deliverables:**
  - `build.zig` + `stage.json` v0.1 parser/serializer + `dolly init` (with crisp procedural `@4x` sample UI frame).
  - Fixed 5-pass GLES 3.1/3.2 pipeline (`renderer/pipeline.zig`, `shaders.zig`, `camera.zig`, `textures.zig`).
  - Headless EGL runner + `dolly render --4k` piping deterministic frames into native `ffmpeg` (`MP4` + `ProRes 4444` alpha).
  - Golden-frame test + 6-up **Passes** diagnostic contact sheet render (`--mode passes`) to visually verify `Scene`, `Depth`, `CoC`, `DoF`, `Bloom`, and `Final`.

### Milestone 2 — Live Film / Stage / Passes Studio UI (`dolly open`) *(Landed)*
**Goal:** Interactive 60fps native desktop cinematography studio built on Kiln's desktop host + `GpuViewport` custom element hook.
- **Deliverables:**
  - Kiln `GpuViewport` integration (`on_render_offscreen` pre-composite hook + viewport-local input routing).
  - All 3 live viewport modes (**Film** @ 56-tap DoF, **Stage** 3D orbit + frustum/focus-ring/light gizmos, **Passes** live 6-up grid).
  - Direct **click-to-focus** raycasting on the 3D UI plane + 4 built-in shot presets (*Macro Reveal*, *Cinematic Orbit*, *Focus Rack*, *Hero Tilt*).
  - Right-hand 12-slider inspector (**Lens & Focus**, **Display Surface**, **Film**) + bottom timeline (**States**, **Camera Keyframes**, **Cue markers**).
  - Two-way `stage.json` live sync (debounced atomic save + external edit hot-reload) + Kiln 4 Hz idle pacing when paused.

### Milestone 3 — `dolly mcp`, FFmpeg Cue Verifier & `@4x` URL Capture *(Landed)*
**Goal:** Close the full agentic observe → act → render → verify loop end-to-end.
- **Deliverables:**
  - `dolly mcp` native stdio JSON-RPC 2.0 server (`get_stage`, `snapshot`, `act`, `seek`, `render`, `verify_cues`) returning semantic 3D framing/focus/CoC metrics alongside optional stills.
  - Automated post-export FFmpeg cue-sync verifier (`verify_cues.zig`) integrated into `dolly render`, `dolly verify-cues`, and `dolly mcp`, validated with synthetic flash/tone + real state-cut fixtures.
  - `dolly capture <url>` headless CDP `@3x`/`@4x` URL & scripted multi-state capture CLI feeding directly into `frames/` and `stage.json`.

### Milestone 4 — Dolly Sound *(Landed — M4a Headless Engine + M4b Studio Sound View & SDL3 Playback)*
**Goal:** Deterministic, camera-coupled stem audio authored in `stage.json`, rendered by one pure-CPU Zig 48 kHz bounce engine, audited without ears via structured reports + sound sheets, and previewed in `dolly open`.
- **Split for clean execution:**
  - **M4a — Headless Engine, Schema, Mux Fixes & Verification *(Landed)*:**
    - Schema & evaluator prep: version-set loader (`0.1` + `0.2`, v0.1 single-`path` round-trip safe), optional `cues[].label` / `kind: "marker"`, PNG-header `plane_aspect` lookup (decoupling `timeline.evaluate()` from GL), and `timeline.telemetry(t)` (`camera.speed`, `camera.distance_m`, `lens.focus_distance_m`, `lens.aperture_fstop`, `state.transition_mix`).
    - Audio mux fixes in `render_4k.zig`: honor `offset_sec` & `gain_db`, drop `-shortest`, lock `-ar 48000`, use `pcm_s24le` for ProRes `.mov`, and route all audio through the deterministic 48 kHz bounce.
    - `src/audio/` pure-CPU engine (`wav`, `sources` [`wav`, `hit`, `tone`, `noise`], `dsp` [TPT SVF, static EQ, offline FFT convolution reverb with seeded procedural or WAV IR, 4× oversampled true-peak lookahead limiter], `modulation` [750 Hz control track + asymmetric one-pole follower baked from `t=0`], `mixer`, `loudness` [native BS.1770-4 + `report.json` with telemetry percentiles, ride stats, hit salience, lint flags, bounce delta]).
    - CLI: `dolly bounce`, `dolly audio import`, `dolly render --remux` / `--stems`, plus scored `dolly init` preset with zero binary audio assets.
    - Verifier & MCP: EBU R128 loudness (`ffmpeg ebur128=peak=true`) + delivered-mix onset gating in `verify_cues.zig`; audio mutations in `act`, sound-sheet PNG in `render` (`--mode sound`), playhead levels/telemetry/rides in `snapshot`.
  - **M4b — Studio Sound & SDL3 Playback (`dolly open`) *(Landed; folded into the single-timeline studio by the studio design pass)*:**
    - Sound rows in the studio timeline: stem rows (`M`/`S` with session-only solo), baked camera-ride row, selected-stem settings, playhead meters, and the master EBU R128 loudness panel.
    - SDL3 audio stream playback from cached dry-stem + reverb buffers (instant live gain/mute/solo sum; ~150 ms debounced re-bounce on DSP/keyframe edits; audio stream sample clock drives playhead).
- **Verification Gates:**
  1. **Determinism & FPS Independence:** Two bounces produce identical `master.wav` SHA-256 on the same target; bouncing the same stage at `24` vs. `60` fps produces an identical audio hash; playback from any `t` matches the offline bounce slice.
  2. **Exact Length:** Sample count equals `totalFrames() * (48000 / fps)` exactly.
  3. **Stem Null Test:** Sum of dry stem WAVs + reverb return nulls against pre-master bus at `≤ -120 dBFS`.
  4. **Loudness & True-Peak Gate:** Native Zig BS.1770-4 agrees with `ffmpeg ebur128` within `±0.1 LU` on `master.wav`; delivered MP4 lands within `±0.5 LU` of `target_lufs` with true peak `≤ -1.0 dBTP` after AAC decode.
  5. **Cue Sync & Modulation Stability:** `hit` onsets land within `±1 ms` in WAV and within `tol_ms` in delivered MP4; stepped camera-speed fixture produces zero clicks and no zipper spur above `-90 dB` at multiples of 750 Hz.
  6. **Legacy & Session Safety:** v0.1 single-`path` projects load and round-trip cleanly; `solo` never appears in `stage.json` written by `saveAtomic`.
  7. **Headless & Performance:** `dolly bounce`, `dolly render`, and `dolly mcp` run with no audio device present; bounce completes in `< 250 ms` for the 4 s init preset and `< 2 s` for a 60 s film.
