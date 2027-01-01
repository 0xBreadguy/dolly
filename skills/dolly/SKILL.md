---
name: dolly
description: Direct, score, capture, render, record, and verify 3D macro UI product films with Dolly (CLI, native Studio, and MCP server). Use when turning UI screenshots, live web pages, or interactive virtual-clock browser clips into 3D close-up product videos; building multi-object 3D stages or shaped cutouts (v0.3); controlling depth of field, frame-edge overscan, RGB/OLED subpixels, hard camera cuts, animatable look overrides, or shutter motion blur; scoring synced 48 kHz procedural/imported audio rides and tactile UI foley; filming scripted Studio demos; or driving Dolly over `dolly mcp` (live co-directing inside `dolly open` or headless GPU/CPU rendering).
---

# Dolly

Dolly turns crisp `@3x`/`@4x` UI screenshots, deterministic interactive browser clips, or layered 3D cutouts into deterministic 4K 60fps macro product films with shallow depth of field, visible RGB/OLED subpixels, glass sheen, bloom, shutter motion blur, and a deterministic 48 kHz soundtrack.

Everything lives in one plain project folder (`stage.json`, `frames/`, `audio/`, `out/`). `dolly open` and `dolly render` run the same 5-pass `RGBA16F` shader pipeline and the same offline audio mixer.

## When to use (and not use)

- **Use Dolly** for macro 3D product hero shots, focus racks, multi-shot camera edits (`easing: "hold"`), orbits over real screenshots or virtual-clock interactive live-UI captures, multi-object 3D UI scenes and shaped cutouts (`v0.3`), synced procedural/imported 48 kHz stems with camera rides and tactile UI foley, scripted Studio demos (`--record`), transparent overlay plates (`--transparent`), and deterministic headless CI/agent renders.
- **Do not use Dolly** as a general-purpose DAW, MIDI sequencer, arbitrary node-graph compositor, or in-app AI generator — those are deliberate non-goals.

## 1. Check installation

```bash
dolly --version
```

If `dolly` is not on `PATH`, install via Homebrew on macOS (Apple Silicon) or Linux:

```bash
brew install 0xBreadguy/tap/dolly
```

You can also use a local build (`./zig-out/bin/dolly`), download a prebuilt archive (`macos-arm64`, `linux-x86_64`, `linux-aarch64`) from [GitHub Releases](https://github.com/0xBreadguy/dolly/releases), or build from source with Zig `0.17.1` (`zig build -Doptimize=ReleaseFast` — required on Intel Macs). `ffmpeg` and `ffprobe` must be on `PATH` for video export, scripted recording, and cue verification (Homebrew installs `ffmpeg` automatically).

On Linux without a GPU or display server (SSH, containers, CI), set:

```bash
export LIBGL_ALWAYS_SOFTWARE=1 EGL_PLATFORM=surfaceless
```

## 2. Choose the right construction

Pick the simplest stage structure that fits the shot:

- **Single-plane stills (`states[]`, `schema_version: "0.2"`):** Best for macro hero reveals, focus racks, camera orbits, and crisp UI state cuts/crossfades. Capture lossless `@3x`/`@4x` PNGs (`1280×720` @3x = 4K).
- **Interactive virtual-clock UI clips (`dolly capture --clip <id> --cursor --foley`):** Best when the product needs live typing, clicks, hovers, scrolls, or DOM animations without frame jitter. Runs headless Chromium on a virtual clock (`--clock virtual`, default) into lossless all-intra **PNG-in-MOV** (`--clip-codec png`, default — O(1) indexed `libpng` decode + 128 MiB interactive LRU cache, zero 4:2:0 chroma bleed; `libx264rgb` optional). Emits frame-grid `ix.<clip>.<kind>.<seq>` cues, a sibling `<clip>.events.json` with exact element `uv` coordinates (feed directly into `click_to_focus`, `set_loupe`, or keyframe `focus_point_uv`), an optional high-DPI SVG cursor (`--cursor`), and grouped tactile foley stems (`--foley` → `ui_keys`, `ui_taps`, `ui_confirm`). Clip script actions: `hover`/`move`, `click`, `type` (`cadence_ms`/`cps`/`interval_frames` + seeded `jitter`), `press` (`key`, `modifiers`), `scroll` (`dx`, `dy`, `ease`), `wait_for` (`selector`), `hold`/`wait_frames`/`wait_ms`, `mark`, `eval`.
- **Multi-object 3D stages & shaped cutouts (`objects[]`, `schema_version: "0.3"`):** Best for layered cards, floating popovers, multi-screen depth parallax, or non-rectangular logos/glyphs. Define up to `256` planes in `objects[]` rendered through one shared camera, depth buffer, DoF, and bloom pipeline. Each object owns `id`, `pose: { position: [x,y,z], rotation_deg: [rx,ry,rz] }` (right-handed `T * Ry * Rx * Rz`), `plane_width_m`, `corner_radius_px`, `bezel_mm`, `states[]` (images or clips), optional `keyframes[]` animating `pose` (same easing/bezier curves as camera keyframes), and optional `surface` overrides. For cutouts/logos, set `alpha_mode: "texture_alpha"` and/or a static linear PNG `mask` on `surface` or an individual object (`corner_radius_px`/`bezel_mm` default to `0` on shaped objects unless explicitly set; transparent holes discard before depth write so behind-objects show cleanly through cutouts). Omitting `objects` keeps v0.1/v0.2 single-plane stages byte-identical.
- **Transparent overlay plates (`--transparent`):** Use with `--codec prores4444` or `--codec png-seq` (and `stage.background_mode: "transparent"`) to composite Dolly hero shots or shaped cutouts into Remotion, FFmpeg, or Bleed timelines. Pair with `lens.overscan_px` when defocused subjects cross the frame edge so near-field halos stay smooth instead of clipping.

## 3. Project workflow (CLI)

| Step | Command | Purpose |
| :--- | :--- | :--- |
| Scaffold | `dolly init <dir> [--preset macro_reveal\|cinematic_orbit\|focus_rack\|hero_tilt] [--scored] [--duration <sec>] [--fps 24\|30\|60]` | Create `stage.json`, starter `@4x` frames, and optional procedural score (`--duration` 2–600, or 2–300 with `--scored`; scales keyframes, cues, and starter stem envelopes to the frame grid) |
| Metadata | `dolly meta <dir> [--duration <sec>] [--fps 24\|30\|60] [--seed <N>] [--name <str>]` | Read or atomically update `stage.json` metadata without touching keyframes or styles (warns if items fall past the new end) |
| Capture live UI | `dolly capture <url> --dir <dir> [--scale 3\|4] [--size WxH] [--script capture.json] [--clip <id>] [--fps 24\|30\|60] [--cursor] [--foley] [--clock virtual\|realtime] [--clip-codec png\|libx264rgb] [--wait-ms N] [--gpu]` | Capture `@3x`/`@4x` still frames or deterministic virtual-clock interactive UI clips (`--scale` takes plain whole digits; untouched starter sample frames are cleaned up automatically unless live Studio is open; `DOLLY_BROWSER` overrides browser path; `DOLLY_NO_SANDBOX=1` for containers) |
| Studio | `dolly open <dir> [--verify-studio <out_dir>]` | Launch 60fps native Studio (one timeline for screens, keyframes, sound; two-way `stage.json` sync; occlusion-safe live MCP socket) |
| Scripted recording | `dolly open <dir> --record <script.json> --out <film.mp4> [--size WxH] [--dpr F] [--fps 24\|30\|60] [--codec h264\|hevc10\|prores4444] [--audio\|--no-audio] [--log <file.jsonl>]` | Film the real Studio offscreen on a virtual clock driven by scripted human input (`human_click`, `human_drag`, `human_key`, etc.) and live MCP calls (`expect_error` films refusals). Runs on a private stage copy; never mutates `stage.json` (see `docs/recording.md`) |
| Render still | `dolly render <dir> --1080p --still 0.0 --taps 32 --out <dir>/out/still.png` | Fast visual check (`--mode film\|stage\|passes\|sound`; `--4k` for final) |
| Render video | `dolly render <dir> --4k --codec h264 [--frames a..b] --out <dir>/out/film-4k.mp4` | Full film or sub-range (`--frames a..b` half-open, `a..=b` inclusive, `a..`, or `..b`, slicing audio and scoping cue verification; `h264`, `hevc10`, `prores4444`, `png-seq`; `--transparent` on `prores4444`/`png-seq`; `--cache` for 1s closed-GOP segment caching on full renders; `--remux <video>` to swap audio only) |
| Audio bounce | `dolly bounce <dir> [--stems] --sound-sheet <dir>/out/sound-sheet.png` | Deterministic 48 kHz `master.wav`, `out/audio/report.json` (LUFS, true peak, ride percentiles, lint flags), and readable waveform/ride sheet |
| Import stem | `dolly audio import <file> --into <dir> [--stem <id>] [--prompt "..."] [--tool "..."] [--seed <N>] [--take <id> [--activate]]` | Normalize any audio file to 48 kHz WAV under `audio/stems/` with SHA-256/seed provenance, or append/activate a take (max 8) on an existing stem while preserving its mix, EQ, and rides |
| Verify export | `dolly verify-cues <dir> <media_path> [--out verify-cues.json]` | Independent FFmpeg frame-by-frame check of visual cuts/crossfades, audio onsets, and loudness against stage cues (exits non-zero on miss; requires constant-frame-rate video) |
| Inspect | `dolly inspect <dir>` | Print stage summary (states or `objects[]` count) and GPU capabilities |

## 4. Cinema & sound craft best practices

- **Multi-shot hard cuts (`easing: "hold"`):** Put `"easing": "hold"` on the outgoing keyframe (or place same-time cut keyframes) to edit multi-shot films inside one stage. Both `timeline.telemetry()` (audio modulation) and shutter motion blur clamp to shot boundaries automatically, so camera rides never velocity-spike and motion blur never smears across hard cuts.
- **Animatable look overrides on keyframes:** Camera keyframes can animate `focus_distance_m`, `focus_point_uv`, `aperture_fstop`, `exposure_ev`, `light_pool_intensity`, `light_pool_pos`, `background_color`, `cyclorama_inner`, `cyclorama_outer`, `bloom_intensity`, `subpixel_strength`, `glass_reflectivity`, `chromatic_aberration`, and `axial_ca` (with `easing` or custom `bezier: [x1,y1,x2,y2]`). Use these for lighting reveals, light-pool sweeps, or pulling `subpixel_strength` down on wide shots and up on macro push-ins.
- **Opt-in frame-edge overscan (`lens.overscan_px`):** Default is `0`/omitted (zero cost, byte-identical). Set `lens.overscan_px` to `0..96` (1080p height-scaled px) or `"auto"` (`max_coc_px * (1 + |axial_ca|)`) whenever defocused objects or bright highlights enter/exit the frame border so near-field bokeh halos and bloom spill smoothly across edges instead of popping.
- **Deterministic shutter motion blur:** Use `film.shutter_angle_deg` (`180` for natural cinema blur; `0` default/off) and `film.shutter_samples` (`8` default, `1..16`). Keep `film.shutter_angle_deg` at `0` while blocking shots (shutter blur multiplies GPU passes by `shutter_samples`), then test fast pans on a 1–2s `--frames a..b` slice before committing to a full 4K render.
- **Fast iteration with `--frames a..b`:** Re-render just a cut, focus pull, or whip-pan (`--frames 120..240` or `120..=240`, or MCP `render` with `frame_start`/`frame_end`) — audio is sliced to the exact frame range and cue verification scopes to in-range cues. (`--frames` cannot be combined with `--cache`, `--remux`, `--still`, `--frame`, or `--mode sound`.)
- **Tactile UI foley (`HitSource`):** Use `tap`, `key`, and `chime` procedural voices (`decay_ms` up to `1500` on `chime`; legacy `click`, `knock`, `tick` stay byte-identical), wildcard cue triggers (`cue:<prefix>*`, `cue:*`, `state:*`, `t:<sec>`, `every:<sec>`), and deterministic cue-ID-seeded `variation` (`pitch_cents` `0..300`, `gain_db` `0..6`, `pan` `0..0.5`, `decay_pct` `0..50`) so repeated keystrokes and taps feel organic yet bit-exact.
- **Camera rides (`"mode": "offset"` vs `"absolute"`):** Rides default to `"mode": "absolute"` (replacing the stem's base value, which raises `ride_overrides_base` in `report.json` when the base was customized). Set `"mode": "offset"` when you want a ride to add a dB/pan/send/linear-Hz delta (or multiply a `curve: "exp"` filter ratio) on top of the stem's base value. Always calibrate `in` ranges from `report.json` `camera.speed` / `camera.distance_m` percentiles instead of guessing.
- **Auditioning external audio takes:** Pair `dolly audio import` with 48 kHz voice/SFX/music stems (e.g. `bread-media` OpenAI Sound or Lyria 4 `As stems`). Record `--seed <N>`, `--tool`, and `--prompt`, and append alternates onto the same stem with `--stem <id> --take <take_id> [--activate]` (up to 8 takes) so EQ, sends, and camera rides stay intact while comparing takes.

## 5. Co-directing over MCP (`dolly mcp`)

Run `dolly mcp <dir> [--attach | --headless] [--gpu]` as a stdio MCP server:

- **Default (auto-attach):** connects live to a running `dolly open <dir>` window over its project-scoped Unix socket (`dolly-<8hex>`), routing edits straight into Studio's authoritative `StageSession`. Falls back to headless mode if Studio is closed.
- **`--attach`:** requires an open Studio window (fails if none is running).
- **`--headless`:** skips live attach and runs `kiln_*` on Kiln's pure-CPU semantic driver by default. Add **`--gpu`** (`dolly mcp <dir> --headless --gpu`) to run `kiln_*` on Kiln's offscreen EGL/CGL `HeadlessDriver` so `kiln_snapshot` PNGs, `kiln_export_frame`, and `kiln_resize` render full Studio UI frames without a window. Mutating `--headless` calls are still refused with `live_studio_running` if a Studio window is open for `<dir>`.

### The directing loop

Always follow **Look -> Direct -> Check -> Calibrate -> Render & Verify**:

1. **Look first.** Call `get_stage` to read the stage JSON and the full parameter catalog (exact dotted names, ranges, current values). Call `snapshot` with `png_path` and **open the PNG** — telemetry alone does not tell you whether text is legible or framing works.
2. **Direct.** `seek` to the target moment (`t_sec`, `frame`, `state_id`, `keyframe_id`, or `cue_id`), then use `act`:
   - `set_param`: dotted parameter name (`lens.aperture_fstop`, `lens.overscan_px`, `film.bloom_intensity`, `film.shutter_angle_deg`, `film.shutter_samples`, `surface.subpixel_layout`, `surface.pixel_gap`, etc.) + `value` (+ optional `apply_to_keyframes`).
   - `click_to_focus`: `uv: [u, v]` in `0..1` **or** framing-independent `virtual_px: [x, y]` (UI-plane pixels) to focus onto the UI plane.
   - `set_loupe`: `enabled` (bool), `uv: [u, v]` **or** `virtual_px: [x, y]` — toggle and aim the 6× Glass Witness optical subpixel loupe deterministically without touching the stage file, returning `loupe` optical telemetry (`uv`, `virtual_px`, `subpixel_vis`, `coc_px`, `depth_m`).
   - `apply_preset`: `macro_reveal`, `cinematic_orbit`, `focus_rack`, or `hero_tilt`.
   - `upsert_keyframe`: `id`, `t_sec`, `position`, `target`, `roll_deg`, `fov_deg`, `aperture_fstop`, `focus_distance_m`, `focus_point_uv`, `exposure_ev`, `light_pool_intensity`, `light_pool_pos`, `background_color`, `cyclorama_inner`, `cyclorama_outer`, `bloom_intensity`, `subpixel_strength`, `glass_reflectivity`, `chromatic_aberration`, `axial_ca`, `easing` (`linear`, `ease_in_out`, `cubic_out`, `expo_out`, `spring`, `hold`); updating an existing `id` patches only provided fields.
   - `upsert_cue`: `id`, `t_sec`, `kind` (`state_cut`, `camera_hit`, `audio_beat`, `marker`), `label`, `tol_ms`, `state_id`, `stem_id`.
   - `set_meta`: strict JSON numbers `duration_sec` in `(0, 600]` and integer `fps` (`24`, `30`, or `60`); warns `timeline_past_duration` if timeline items fall past the rendered frame grid.
   - `set_stem_param` / `set_audio_master`: adjust mix, EQ, sends, normalization, ceiling.
   - `set_mode` / `orbit_stage`: switch `film`/`stage`/`passes` or orbit the Stage director camera (session-only).
3. **Check every pass.** Take `snapshot` PNGs in `mode: "film"`, `mode: "passes"` (6-up Scene / Depth / CoC / DoF / Bloom / Final), and `mode: "stage"` (3D camera frustum and path).
4. **Calibrate sound from data.** Call `render` with `mode: "sound"` (or `dolly bounce --sound-sheet`). Read `report.json`, clear lint flags (`inaudible_stem`, `ride_stuck`, `ride_overrides_base`, `tail_truncated`, `clipping`), and tune ride `in` ranges from the reported telemetry percentiles.
5. **Render and verify.** Call `render` for a still (`still_sec`/`frame`), a sub-range (`frame_start`/`frame_end`), or the full film, then check the delivered file with `verify_cues`.

### Studio UI tools (`kiln_*`)

Alongside Dolly's 6 domain tools, `dolly mcp` exposes 5 Kiln UI tools: `kiln_snapshot`, `kiln_act`, `kiln_seek`, `kiln_resize`, and `kiln_export_frame`.

- **Auto-scroll & atomic rollback:** `kiln_act` automatically scrolls valid out-of-view inspector controls into view before acting. If any step in a multi-step batch fails, Dolly rolls back the batch's stage edits, undo checkpoint (preserving redo), and inspector scroll position cleanly — take a fresh `kiln_snapshot` after `ok: false`.
- **Policy Pill & drag protection (live):** In `Agent: Inspect`, mutating calls return `action_refused` / `inspect_mode` (read-only tools still work). While the user is dragging, mutating calls return `action_refused` / `user_dragging` — wait for the drag to finish instead of spamming retries.
- **Glass Witness telemetry:** `kiln_snapshot` exposes `stage.camera_focus` and `stage.loupe` (`meta`: `uv`, `virtual_px`, `subpixel_vis`, `coc_px`, `depth_m`) in both live and headless modes.

## 6. Rules and gotchas

- **Keyframes override base lens & look values.** If camera keyframes set `aperture_fstop`, `focus_distance_m`, `fov_deg`, `exposure_ev`, `light_pool_intensity`, `bloom_intensity`, `subpixel_strength`, `glass_reflectivity`, `chromatic_aberration`, or `axial_ca`, base edits warn `overridden_by_keyframes`. Pass `"apply_to_keyframes": true` when you want to override the whole shot (`click_to_focus` does this by default).
- **Prefer `virtual_px` for UI landmarks.** Both `click_to_focus` and `set_loupe` accept `virtual_px` (`[x, y]` in `surface.virtual_resolution`) so focus and loupe aim stay accurate as the camera moves. For captured interactive clips, read exact element UVs from the sibling `.events.json`.
- **Different path rules for Dolly vs `kiln_*` tools.** Dolly's `snapshot` (`png_path`), `render` (`out_path`), and `verify_cues` (`media_path`, `report_path`) resolve relative to the MCP server's working directory — **always pass absolute paths**. Kiln's `kiln_snapshot` (`png`) and `kiln_export_frame` (`png`) are jailed to `<dir>/out` — **always pass relative filenames**.
- **Never write `solo` to `stage.json`.** Solo is session-only; `set_stem_param` rejects it.
- **Live attach caps & budgets.** Attached live `snapshot` PNGs cap at `1920×1080` and `64` DoF taps (use `render` for 4K / 256-tap output), and live `kiln_act` batches, drag steps, and `kiln_seek` (`frames` or `settle.max_frames`) cap at `16` per RPC — always pass `max_frames <= 16` when calling `kiln_seek` with `settle: true` live.
- **Headless PNG capture needs `--gpu`.** Plain `--headless` runs CPU-only semantics where `kiln_export_frame` and PNG `kiln_snapshot` return `capture_unsupported`. Pass `--headless --gpu` for offscreen EGL/CGL Studio PNG captures, or use Dolly's `snapshot` (`png_path`) / `render` for pure 3D frames.
- **Occlusion-safe live Studio.** `dolly open` stops presenting when occluded, minimized, or hidden and keeps draining the live socket on a timer (with an App Nap opt-out on macOS). If a call ever still returns `studio_unresponsive`, bring Studio forward and retry, or close Studio and run `--headless`.
- **Keep state changes on calm camera beats.** `verify-cues` cannot time a state cut/fade whose picture delta is smaller than the camera's own frame-to-frame motion (and `dolly render` exits non-zero when cue verification fails). Place state changes where the camera is still or slow, or verify visually and render with `--no-verify-cues`.
- **Keep UI textures lossless.** Feed Dolly uncompressed PNGs (or lossless `--clip-codec png` / `libx264rgb` captures), never heavily compressed JPEGs or 4:2:0 screen recordings — block artifacts and chroma subsampling become huge under macro subpixel magnification.
- **Inspect outputs visually.** Always open rendered PNGs, 6-up pass breakdowns, and sound sheets before declaring a shot done. For exhaustive schemas and MCP details, see `docs/mcp.md`, `docs/recording.md`, and `schemas/stage.v0.3.schema.json`.
