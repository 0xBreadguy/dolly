---
name: dolly
description: Direct, score, capture, render, record, and verify 3D macro UI product films with Dolly (CLI, native Studio, and MCP server). Use when turning UI screenshots, live web pages, or interactive virtual-clock browser clips into 3D close-up product videos; building multi-object 3D stages or shaped cutouts (v0.3); controlling depth of field, frame-edge overscan, RGB/OLED subpixels, hard camera cuts, animatable look overrides, or shutter motion blur; scoring synced 48 kHz procedural/imported audio rides and tactile UI foley; filming scripted Studio demos; or driving Dolly over `dolly mcp` (live co-directing inside `dolly open` or headless GPU/CPU rendering).
---

# Dolly

Dolly turns crisp `@3x`/`@4x` UI screenshots, deterministic interactive browser clips, or layered 3D cutouts into deterministic 4K 60fps macro product films with shallow depth of field, visible RGB/OLED subpixels, glass sheen, bloom, shutter motion blur, and a deterministic 48 kHz soundtrack.

Everything lives in one plain project folder (`stage.json`, `frames/`, `audio/`, `out/`). `dolly open` and `dolly render` run the same 5-pass `RGBA16F` shader pipeline and the same offline audio mixer. For shot recipes, beat-grid workflow, and a bland-shot checklist, read `references/film-recipes.md`.

## When to use (and not use)

- **Use Dolly** for macro 3D product hero shots, focus racks, multi-shot edits (`easing: "hold"`), orbits over screenshots or virtual-clock interactive captures, multi-object 3D stages and shaped cutouts (`v0.3`), synced 48 kHz stems with camera rides and tactile UI foley, scripted Studio demos (`--record`), transparent overlay plates (`--transparent`), and headless CI/agent renders.
- **Do not use Dolly** as a general-purpose DAW, MIDI sequencer, arbitrary node-graph compositor, or in-app AI generator — those are deliberate non-goals.

## 1. Check installation

```bash
dolly --version
```

If `dolly` is not on `PATH`, install via Homebrew on macOS (Apple Silicon) or Linux:

```bash
brew install 0xBreadguy/tap/dolly
```

Prebuilt archives (`macos-arm64`, `linux-x86_64`, `linux-aarch64`) also ship on [GitHub Releases](https://github.com/0xBreadguy/dolly/releases), or build from source with Zig `0.17.1` (`zig build -Doptimize=ReleaseFast`, required on Intel Macs). `ffmpeg` and `ffprobe` must be on `PATH`. On headless Linux (SSH/containers/CI), set:

```bash
export LIBGL_ALWAYS_SOFTWARE=1 EGL_PLATFORM=surfaceless
```

## 2. Choose the right construction

- **Single-plane stills (`states[]`, `schema_version: "0.2"`):** Best for hero reveals, focus racks, orbits, and UI crossfades. Feed lossless `@3x`/`@4x` PNGs (`1280×720` @3x = 4K).
- **Interactive virtual-clock clips (`dolly capture --clip <id> --cursor --foley`):** Best for live typing, clicks, hovers, scrolls, and DOM/CSS/WAAPI animations without jitter. Runs headless Chromium on a virtual clock (`--clock virtual`, default) into lossless all-intra **PNG-in-MOV** (`--clip-codec png`, default — O(1) indexed `libpng` decode + 128 MiB LRU cache, zero 4:2:0 subpixel bleed; `libx264rgb` optional). Emits frame-grid `ix.<clip>.<kind>.<seq>` cues, sibling `<clip>.events.json` with exact element UVs (`[u, v]`), optional SVG cursor (`--cursor`), and tactile foley stems (`--foley` → `ui_keys`, `ui_taps`, `ui_confirm`).
- **Multi-object 3D stages & shaped cutouts (`objects[]`, `schema_version: "0.3"`):** Best for floating cards, exploded UI panels, depth parallax, and transparent logos/rings. Up to `256` planes in one shared camera/depth/DoF/bloom pipeline, each with `pose` (`position`, `rotation_deg` right-handed `T * Ry * Rx * Rz`), `plane_width_m`, `states[]`, optional `keyframes[]`, and `surface` overrides. For cutouts, set `alpha_mode: "texture_alpha"` and/or a static linear PNG `mask`. Omitting `objects` keeps v0.1/v0.2 single-plane stages byte-identical.
- **Transparent overlay plates (`--transparent`):** Use with `--codec prores4444` or `--codec png-seq` (and `stage.background_mode: "transparent"`). Pair with `lens.overscan_px` when defocused subjects cross the frame edge.

## 3. CLI workflow (`dolly --help` for full flags)

| Step | Command | Key notes |
| :--- | :--- | :--- |
| Scaffold | `dolly init <dir> [--preset ...] [--scored] [--duration S] [--fps 24\|30\|60]` | Presets: `macro_reveal`, `cinematic_orbit`, `focus_rack`, `hero_tilt` (`--duration` 2–600, scored 2–300) |
| Metadata | `dolly meta <dir> [--duration S] [--fps 24\|30\|60] [--seed N] [--name S]` | Atomically updates `stage.json` metadata without touching tracks |
| Capture | `dolly capture <url> --dir <dir> [--scale 3\|4] [--script clip.json] [--clip <id>] [--cursor] [--foley] [--gpu]` | Captures `@3x`/`@4x` stills or virtual-clock PNG-in-MOV clips (`--gpu` for WebGL/canvas; `DOLLY_BROWSER` overrides Chrome; `DOLLY_NO_SANDBOX=1` for containers). Capture **before** converting a stage to v0.3 `objects[]` (capture writes root `states[]`) |
| Studio | `dolly open <dir> [--verify-studio <out>] [--record <script.json> --out <film.mp4>]` | 60fps native Studio with live MCP socket, or scripted virtual-clock offscreen recording (`docs/recording.md`) |
| Render | `dolly render <dir> --1080p\|--4k [--still S \| --frame N \| --frames a..b] [--taps N] [--codec ...] [--stage-file <path>] --out <path>` | `--mode film\|stage\|passes\|sound`; `--frames a..b` or `a..=b` slices audio and scopes cue checks (`--transparent` on `prores4444`/`png-seq`; `--cache` on full renders; `--remux <video>` swaps audio only) |
| Bounce | `dolly bounce <dir> [--stems] --sound-sheet <dir>/out/sound-sheet.png` | Deterministic 48 kHz `master.wav`, `out/audio/report.json` (LUFS, true peak, ride telemetry, lint flags), and waveform sheet |
| Import audio | `dolly audio import <file> --into <dir> [--stem <id>] [--seed N] [--take <id> [--activate]]` | Normalizes to 48 kHz WAV with SHA-256/seed provenance, or adds/activates takes (max 8) preserving stem EQ/rides (pairs with `bread-media`) |
| Verify / Inspect | `dolly verify-cues <dir> <media> [--out report.json]` · `dolly inspect <dir>` | Independent FFmpeg frame-by-frame cue & loudness check / stage & GPU summary |

## 4. Verified starter snippets

### A. Interactive capture script (`clip.json`)
`dolly capture <url> --dir film --clip ui --script clip.json --cursor --foley --gpu`
```json
{ "steps": [
  { "action": "hold", "frames": 30 },
  { "action": "click", "selector": "#inp", "id": "focus", "move_ms": 400, "wait_ms": 200 },
  { "action": "type", "selector": "#inp", "text": "Ship it", "interval_frames": 4, "jitter_frames": 0 },
  { "action": "click", "selector": "#go", "id": "run", "move_ms": 500, "hold_ms": 90 },
  { "action": "mark", "id": "done" },
  { "action": "hold", "ms": 500 }
] }
```
Other clip actions: `hover`/`move`, `press` (`key`, `modifiers`), `scroll` (`dx`, `dy`, `ease`), `wait_for` (`selector`), `wait_frames`/`wait_ms`, `eval` (`js`). Cues emit as `ix.ui.click.focus`, `ix.ui.key.001`, `ix.ui.click.run`, `ix.ui.mark.done`.

### B. Multi-object `v0.3` stage with a transparent cutout (`objects[]`)
```json
"schema_version": "0.3",
"objects": [
  { "id": "ui", "plane_width_m": 1.6, "corner_radius_px": 18,
    "states": [{ "id": "ui", "t_sec": 0, "source": "frames/01-ui.mov" }] },
  { "id": "ring", "plane_width_m": 0.42, "alpha_mode": "texture_alpha",
    "surface": { "virtual_resolution": [900, 900], "subpixel_layout": "none" },
    "states": [{ "id": "ring", "t_sec": 0, "source": "frames/ring.png" }],
    "keyframes": [
      { "id": "r0", "t_sec": 0, "pose": { "position": [0, 0, 0.9] } },
      { "id": "r1", "t_sec": 1.0, "easing": "hold", "pose": { "position": [-0.5, -0.2, 0.6], "rotation_deg": [0, 18, 0] } }
    ] }
]
```

### C. Rack focus through a cutout, then a hard camera cut
Easing always describes the move **into** a keyframe. To hard-cut, end shot A at `t`, then start shot B at the **same `t`** with `"easing": "hold"` on the **incoming** keyframe:
```json
"keyframes": [
  { "id": "a_in",  "t_sec": 0.0, "camera": { "position": [0, 0, 1.8], "target": [0, 0, 0], "fov_deg": 30 },
    "overrides": { "focus_distance_m": 0.9, "aperture_fstop": 0.95 } },
  { "id": "a_out", "t_sec": 1.0, "easing": "ease_in_out", "camera": { "position": [0.1, 0, 1.8], "target": [0, 0, 0], "fov_deg": 30 },
    "overrides": { "focus_distance_m": 1.8, "aperture_fstop": 0.95 } },
  { "id": "b_in",  "t_sec": 1.0, "easing": "hold", "camera": { "position": [-0.3, -0.3, 0.8], "target": [-0.2, -0.2, 0], "fov_deg": 30 },
    "overrides": { "focus_point_uv": [0.3, 0.76], "aperture_fstop": 1.6 } },
  { "id": "b_out", "t_sec": 2.0, "easing": "linear", "camera": { "position": [-0.25, -0.3, 0.78], "target": [-0.2, -0.2, 0], "fov_deg": 30 },
    "overrides": { "focus_point_uv": [0.3, 0.76], "aperture_fstop": 1.6 } }
]
```
Both `timeline.telemetry()` (audio modulation) and shutter motion blur clamp strictly inside shot bounds so rides never velocity-spike and blur never smears across hard cuts.

### D. Tactile hits, tonal bed, and an `"offset"` camera ride (`audio.stems[]`)
```json
{ "id": "cuts", "source": { "hit": { "at": ["cue:cut.*", "t:0"], "voice": "knock", "decay_ms": 130, "pitch_hz": 82, "pitch_end_hz": 40 } }, "gain_db": 7.5, "send": 0.75 },
{ "id": "bed", "source": { "tone": { "wave": "saw", "notes": ["D2", "A2", "F#3"], "detune_cents": 6, "start_sec": 0, "end_sec": 8, "attack_sec": 0.5, "release_sec": 1.5 } },
  "lowpass_hz": 640, "gain_db": -13, "send": 0.45,
  "rides": [{ "param": "lowpass_hz", "from": "camera.speed", "mode": "offset", "in": [0.15, 8], "out": [1, 7], "curve": "exp", "attack_sec": 0.05, "release_sec": 0.7 }] }
```
In `"mode": "offset"`, `out` adds a delta (dB/pan/send/linear Hz) or acts as a **multiplier** with `curve: "exp"`. Procedural hit voices: `tap`, `key`, `chime` (plus legacy `click`, `knock`, `tick`) with optional cue-ID-seeded `variation` (`pitch_cents`, `gain_db`, `pan`, `decay_pct`) and wildcard triggers (`cue:<prefix>*`, `cue:*`, `state:*`, `t:<sec>`, `every:<sec>`).

## 5. Co-directing over MCP (`dolly mcp`)

Run `dolly mcp <dir> [--attach | --headless] [--gpu]` as a stdio MCP server (auto-attaches live to `dolly open <dir>` over `dolly-<8hex>` or falls back to headless; `--headless --gpu` enables offscreen Studio PNG captures).

Follow **Look -> Direct -> Check -> Calibrate -> Render & Verify**:

1. **Look first.** Call `get_stage` (reads stage JSON + parameter catalog) and `snapshot` with `png_path` — **open the PNG**.
2. **Direct.** `seek` (`t_sec`, `frame`, `state_id`, `keyframe_id`, `cue_id`), then `act`:
   - `set_param`: dotted parameter name (`lens.aperture_fstop`, `lens.overscan_px`, `film.bloom_intensity`, `film.shutter_angle_deg`, `film.shutter_samples`, `surface.subpixel_layout`, `surface.pixel_gap`, etc.) + `value` (+ optional `apply_to_keyframes`).
   - `click_to_focus` / `set_loupe`: accept viewport `uv` (`[u, v]`) **or** framing-independent `virtual_px` (`[x, y]`). `set_loupe` aims the 6× Glass Witness loupe without mutating the stage and returns `loupe` optical telemetry.
   - `apply_preset`: `macro_reveal`, `cinematic_orbit`, `focus_rack`, or `hero_tilt`.
   - `upsert_keyframe`: patches only provided fields when updating an existing `id`; supports `position`, `target`, `roll_deg`, `fov_deg`, `aperture_fstop`, `focus_distance_m`, `focus_point_uv`, `exposure_ev`, `light_pool_intensity`, `light_pool_pos`, `background_color`, `cyclorama_inner`, `cyclorama_outer`, `bloom_intensity`, `subpixel_strength`, `glass_reflectivity`, `chromatic_aberration`, `axial_ca`, and `easing` (`linear`, `ease_in_out`, `cubic_out`, `expo_out`, `spring`, `hold`).
   - `upsert_cue`: `id`, `t_sec`, `kind` (`state_cut`, `audio_beat`, `marker`), `label`, `tol_ms`, `state_id`, `stem_id`.
   - `set_meta`, `set_stem_param`, `set_audio_master`, `set_mode`, `orbit_stage`.
3. **Check every pass.** Open `snapshot` PNGs in `film`, `passes` (6-up Scene/Depth/CoC/DoF/Bloom/Final), and `stage` (3D frustum).
4. **Calibrate sound from data.** Bounce (`mode: "sound"` or `dolly bounce --sound-sheet`), clear lint flags (`inaudible_stem`, `ride_stuck`, `ride_overrides_base`, `tail_truncated`, `clipping`), check `hit_salience`, and calibrate ride `in` ranges from reported telemetry `max` values (cuts/holds drag P90 down).
5. **Render and verify.** Call `render` for stills (`still_sec`/`frame`), sub-ranges (`frame_start`/`frame_end`), or the full film, then verify with `verify_cues`.

Alongside Dolly's 6 domain tools, `dolly mcp` exposes 5 Kiln UI tools (`kiln_snapshot`, `kiln_act`, `kiln_seek`, `kiln_resize`, `kiln_export_frame`) with inspector auto-scroll, atomic batch rollback on failure (take a fresh `kiln_snapshot` after `ok: false`), `Agent: Inspect` / `user_dragging` refusals, and `stage.loupe` telemetry.

## 6. Silent traps & rules

- **Look overrides do not carry forward (only `focus_*` does).** Omitting `bloom_intensity`, `cyclorama_*`, `exposure_ev`, etc. on a keyframe eases it back to the base stage value — write the full look dictionary on every keyframe. Keyframe overrides also win over base values (`overridden_by_keyframes`; pass `"apply_to_keyframes": true` to clear conflicts).
- **Space, scale & cutouts (`v0.3`).** Metres, right-handed, camera on `+Z` looking `-Z`; `uv` is top-left (`x = (u - 0.5) * plane_w`, `y = (0.5 - v) * plane_h`). Frame height at distance `d` is `2 * d * tan(fov/2)` (`0.28 d` at 85 mm, `0.54 d` at `fov_deg: 30`). `focus_point_uv` always targets `objects[0]` (use `focus_distance_m` for other objects). Set `surface.virtual_resolution` on every object so `corner_radius_px` and subpixels scale accurately. `light_pool_*` pos/spread/color are scene-wide; objects only override intensity. Fragments with `alpha < 0.5` do not write depth (keep smoked glass planes `< 0.5` so scenes behind them stay blurred), and feather hard cutout edges to avoid 1 px defocused seams.
- **Shutter blur vs. subpixels & overscan.** Keep `film.shutter_angle_deg: 0` while blocking (use `--stage-file` for a fast zero-shutter copy). With `180°` shutter blur enabled, **lock the camera during macro subpixel holds** — even ~2 virtual px/frame drift blurs out RGB stripes. For whip streaks, animate `camera.target` (orbits barely streak). Set `lens.overscan_px: "auto"` (or `0..96`) when bright defocused shapes sit near or cross the frame edge; it only shows visibly when bright geometry extends outside the frame.
- **Cue verification gotchas.** `verify-cues` verifies `state_cut` and `audio_beat`, passes `marker` unchecked, and **rejects `camera_hit` and `focus_lock`** (`unsupported_visual_cue_kind`) — always use `marker` for camera/foley triggers. Keep `state_cut` transitions on calm camera beats (or use `--no-verify-cues`). Sparse foley-only stages cannot reach `-16 LUFS` without a bed; keep `master.normalize: false` until you add a bed/score.
- **Audio engine limits.** Max 16 stems; sound sheets display up to ~13 lanes (missing lanes aren't missing stems). Non-chime hit voices clamp `decay_ms <= 500` (0.6 s max buffer); `chime` allows `1500 ms`. Hit `pitch_hz` clamps to `>= 60 Hz` — use `tone` for sub-bass. `camera.speed` measures translation only (pure rotation won't drive a ride). Never write `solo` to `stage.json`.
- **Clips & lossless textures.** Clips have no in-point (frame 0 starts at `state.t_sec`; trim with FFmpeg to PNG-in-MOV if starting mid-clip). A 17 s 4K PNG-in-MOV clip is ~2.9 GB — keep clips out of git. Feed lossless PNGs or `--clip-codec png`/`libx264rgb`, never heavily compressed JPEGs or 4:2:0 recordings.
- **MCP path & budget rules.** Dolly tools (`png_path`, `out_path`, `media_path`, `report_path`) resolve against the server's CWD — **pass absolute paths**. `kiln_*` PNG outputs are jailed to `<dir>/out` — **pass relative filenames**. Live attach caps `snapshot` at `1920×1080` / `64` taps and `kiln_act`/`kiln_seek` (`settle.max_frames`) at `16` steps. Headless Studio UI PNGs need `--headless --gpu`.
- **Verify outputs visually.** Always open stills, 6-up `passes`, `stage`, and sound sheets before declaring a shot done (and judge `dolly render` exit code unpiped). Exhaustive schemas live in `docs/mcp.md`, `docs/recording.md`, and `schemas/stage.v0.3.schema.json`.
