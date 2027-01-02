---
name: dolly
description: Direct, score, capture, render, record, deliver, and verify 3D macro UI product films with Dolly v0.7 (CLI, native Studio, MCP server, and GitHub Action). Use when turning live web pages, UI screenshots, or virtual-clock browser clips into 3D close-up product videos; lifting real DOM panels into 3D with Live Layers; directing shots by element and cue with `dolly direct`, or reshooting after a UI change with `dolly retake`; making title cards; controlling depth of field, tilted focus, anamorphic or bladed bokeh, subpixels, lighting, shadows, LUTs, looks, hard cuts, pass-through camera moves, dioptre focus racks, handheld drift, or shutter blur; scoring synced 48 kHz sound that follows the camera or an object; filming scripted Studio demos; exporting multiple aspect ratios, HDR10/HLG 10-bit video, or OpenTimelineIO (`.otio`) timelines for DaVinci Resolve; rendering films in GitHub Actions CI; importing recordings as Capture Bundles; or driving Dolly over `dolly mcp` (live co-directing in `dolly open` or headless).
---

# Dolly

Dolly turns live web pages, `@3x`/`@4x` UI screenshots, and browser clips into deterministic 4K 60fps macro product films with real lens blur, visible RGB/OLED subpixels, studio lighting, and a 48 kHz soundtrack.

Everything lives in one project folder (`stage.json`, `frames/`, `audio/`, `out/`). Studio and CLI share one shader pipeline and one offline audio mixer. For shot recipes, beat-grid workflow, and a bland-shot checklist, read `references/film-recipes.md`.

**Use it** for macro product shots, multi-shot edits, exploded UI panels, scripted Studio demos, transparent overlay plates, and headless CI renders. **Don't use it** as a DAW, MIDI sequencer, node compositor, or AI generator; those are deliberate non-goals.

## 1. Check installation

```bash
dolly --version            # this skill covers v0.7 and schema_version "0.5" (v0.1–v0.4 still load)
dolly doctor --capture     # GPU, ffmpeg encoders, Node 26, Chromium; prints a fix per failure (--json)
```

Missing? `brew install 0xBreadguy/tap/dolly` (Apple Silicon macOS or Linux), a [release archive](https://github.com/0xBreadguy/dolly/releases), or source with Zig `0.17.1` (`zig build -Doptimize=ReleaseFast`, required on Intel Macs). `ffmpeg` and `ffprobe` must be on `PATH`. On headless Linux: `export LIBGL_ALWAYS_SOFTWARE=1 EGL_PLATFORM=surfaceless`.

## 2. The default workflow

```bash
dolly init film
dolly capture https://your.app --dir film --clip ui --script clip.json --cursor --foley --layer 'modal:#modal:0.12'
dolly direct film --script shots.json          # or --auto for a first pass
dolly validate film --strict                   # no GPU needed; exits 1 on any problem
dolly render film --cut-sheet film/out/cut-sheet.png --cut-sheet-report film/out/cut-sheet.json   # OPEN THE PNG
dolly bounce film --sound-sheet film/out/sound-sheet.png
dolly render film --4k --out film/out/film.mp4 --manifest film/out/film.manifest.json
```

After the app changes: `dolly retake film`, then the same `dolly direct` command.

**Pick the construction:**
- **Live page:** a `--clip` capture, plus `--layer` for anything that should leave the glass.
- **Screenshots:** lossless PNGs in root `states[]` (`1280×720` @3x = 4K).
- **Floating cards, cutouts, parallax:** `objects[]`, up to 256 planes sharing one camera, depth buffer, and lens.
- **Titles and logos:** `dolly card`, or any object with `space: "screen"`.
- **Terminal, simulator, or native recordings:** a Capture Bundle (`docs/capture-bundle.md`) through `dolly direct --bundle`.

## 3. CLI (`dolly --help` for full flags)

| Step | Command | Key notes |
| :--- | :--- | :--- |
| Scaffold | `dolly init <dir> [--preset ...] [--scored] [--duration S] [--fps 24\|30\|60]` | Presets: `macro_reveal`, `cinematic_orbit`, `focus_rack`, `hero_tilt` (2–600 s, scored 2–300) |
| Metadata | `dolly meta <dir> [--duration S] [--fps N] [--seed N] [--name S] [--json]` | Never touches tracks |
| Capture | `dolly capture <url\|file.html> --dir <dir> [--script f] [--clip id] [--layer ...] [--mask ...]` | Also `--scale 3\|4`, `--size`, `--fps`, `--cursor`, `--foley`, `--gpu` (WebGL), `--transparent`, `--storage-state <json>` (logged-in pages), `--color-scheme`, `--locale`, `--timezone`. Merges into `states[]` or `objects[0]`; `--object <id>` targets another panel |
| Reshoot | `dolly retake <dir> [--url U] [--storage-state f] [--clip id] [--object id] [--gpu]` | Replays the saved recipe; camera, sound, and looks survive |
| Title card | `dolly card --text S --out p.png [--subtitle S] [--font sans\|mono\|serif\|<css>] [--color #hex] [--bg transparent\|#hex] [--font-size px]` | `--into <dir> --id <obj> --at S --duration S` adds it as a screen plate with fades; the same id replaces it |
| Direct | `dolly direct <dir> --script shots.json \| --auto` | `--bundle <dir> [--at S]`, `--events f`, `--out-stage <path>`, `--dry-run` (prints the stage) |
| Studio | `dolly open <dir> [--verify-studio <out>] [--record s.json --out film.mp4]` | Live MCP socket; `--record` films Studio offscreen (`docs/recording.md`) |
| Render | `dolly render <dir> --1080p\|--4k\|--size WxH [--still S \| --frame N \| --frames a..b] [--taps N] --out <path>` | `--mode film\|stage\|passes\|sound\|cut_sheet`, `--codec h264\|hevc10\|prores4444\|png-seq`, `--transparent`, `--stage-file`, `--cache`, `--remux <video>` (new audio only), `--cut-sheet`, `--manifest`, `--hdr sdr\|pq\|hlg`, `--otio <path>` (+ `--otio-file-urls`) |
| OTIO | `dolly otio <dir> <video> [--out f.otio] [--stems] [--master-audio wav] [--frames a..b] [--audio-range full\|trimmed] [--file-urls] [--stage-file f]` | Timeline for an already-rendered film; default out is `<video>.otio` |
| Deliver | `dolly deliver <dir> --spec d.json [--only a,b] [--dry-run] [--json]` | Renders each size from 3D, with posters, manifests, checks, per-target `hdr_transfer`, and `"otio": true` sidecars |
| Sound | `dolly bounce <dir> [--stems] --sound-sheet <png>` | `master.wav` + `out/audio/report.json` (LUFS, true peak, rides, `lint_flags`) |
| Import audio | `dolly audio import <file> --into <dir> [--stem id] [--take id [--activate]]` | 48 kHz WAV with provenance, up to 8 takes (pairs with `bread-media`) |
| Check | `dolly validate <dir> [--strict] [--json]` · `dolly verify-cues <dir> <media> [--frames a..b]` · `dolly inspect <dir> [--json]` | Project before render · delivered file after render · stage summary |

**HDR10 / HLG.** `--hdr pq` (HDR10) or `--hdr hlg` overrides `film.hdr_transfer` and delivers BT.2020 10-bit video. It needs `--codec hevc10` or `prores4444`, `--mode film`, and an opaque background; `h264`, `png-seq`, `--transparent`, cut sheets, and `--remux` are refused. Stills and deliver posters render as SDR PNGs even when the stage sets `film.hdr_transfer`, but an explicit `--hdr pq\|hlg` on a still is refused. `film.hdr_paper_white_nits` (80–400, default 203) sets SDR white, and `verify-cues` reads the file's transfer tag before measuring.

**OpenTimelineIO.** `--otio <path>` (video only) writes a flattened `.otio` beside the film: the video, the isolated bounce (master, or per-stem tracks with `--stems`) on the full timeline, and cues as markers. URLs are relative to the `.otio` unless `--otio-file-urls`. `dolly otio` does the same for an existing file.

**CI.** `uses: 0xBreadguy/dolly@v0.7.0` runs `doctor`, `validate --strict`, `render` (or `deliver` with `deliver-spec`), the cut sheet, and cue checks on a Linux runner, then uploads everything. Inputs and examples: `docs/github-action.md`.

**Publishing is atomic.** With cues or audio, a video is checked before it replaces `--out`. On a failed check the old file stays, `verify-cues.json` says why, and the exit code is non-zero (`--publish-on-verify-fail` writes it anyway).

## 4. Starter snippets

### A. Capture script with layers (`clip.json`)
```json
{ "layers": [{ "id": "modal", "selector": "#modal", "z_lift_m": 0.12, "mode": "crop" }],
  "subjects": [{ "id": "prompt", "selector": "#inp" }],
  "masks": ["#account-email", { "selector": ".avatar", "color": "#1a1d24", "radius_px": 8 }],
  "steps": [
    { "action": "hold", "frames": 30 },
    { "action": "click", "selector": "#inp", "id": "focus", "move_ms": 400, "wait_ms": 200 },
    { "action": "type", "selector": "#inp", "text": "Ship it", "interval_frames": 4, "jitter_frames": 0 },
    { "action": "click", "selector": "#go", "id": "run", "move_ms": 500, "hold_ms": 90 },
    { "action": "wait_for", "selector": "#modal" },
    { "action": "mark", "id": "done" },
    { "action": "hold", "ms": 1500 }
] }
```
Other clip actions: `hover`/`move`, `press` (`key`, `modifiers`), `scroll` (`dx`, `dy`, `ease`), `wait_frames`/`wait_ms`, `eval` (`js`). Cues land as `ix.ui.click.run`, `ix.ui.key.001`, `ix.ui.mark.done`.

- **`layers`** become objects that track the element, appear when it does, start flush, and rise to `z_lift_m`. The page underneath is a clean plate without them. `crop` cuts the panel from the full picture. `rgba` isolates it with real alpha for odd shapes and soft shadows, but refuses `backdrop-filter`.
- **`subjects`** are named regions `dolly direct` can frame without lifting them.
- CLI shorthand: `--layer id:selector[:lift[:crop|rgba]]`, `--mask 'selector[=#hex]'`.

### B. Shot list (`shots.json`)
```json
{ "looks": [{ "id": "day" }, { "id": "spot", "exposure_ev": -0.2, "cyclorama_inner": [0.012, 0.014, 0.02], "cyclorama_outer": [0.002, 0.002, 0.004] }],
  "shots": [
    { "id": "typing", "at": 0, "subject": "ix.ui.click.focus", "look": "day", "move": "push", "end_fill": 0.13,
      "framing": { "fill": 0.1, "yaw_deg": -16, "pitch_deg": 8, "max_width_fraction": 0.7 } },
    { "id": "modal", "at": "ix.ui.click.run+0.1", "cut": true, "subject": "modal", "look": "spot",
      "framing": { "fill": 0.5, "yaw_deg": 22, "pitch_deg": 6 }, "move": "orbit", "delta_yaw_deg": -14, "duration_sec": 1.2,
      "objects": [{ "id": "modal", "z_m": 0.16, "duration_frames": 24 }] }
] }
```
`subject` is `@frame`, an anchor, a subject, an event, or an object. `fill` is subject height over picture height. Moves: `hold`, `push`, `pull`, `orbit`, `rack_focus`. Every field is in `docs/capture-bundle.md`.

### C. Stage fields by hand (`schema_version: "0.5"`)
```json
"stage": { "cast_shadows": true, "screen_bounce": 0.6, "thickness_mm": 8, "glass_depth_mm": 1.2,
  "lights": [{ "position": [-0.6, 0.9, 1.2], "spread": [0.9, 0.5], "roll_deg": 25, "intensity": 0.7 },
             { "position": [1.1, 0.2, 0.9], "spread": [0.25, 1.0], "color": [0.6, 0.75, 1.0], "intensity": 0.25 }] },
"film": { "bloom_scale_mode": "physical", "lut_path": "luts/film.cube", "lut_strength": 0.7 },
"objects": [
  { "id": "page", "states": [{ "id": "ui", "t_sec": 0, "source": "frames/ui.mov", "in_sec": 1.5, "rate": 1.25 }],
    "keyframes": [{ "id": "lit", "t_sec": 2, "pose": { "exposure_ev": 0 } },
                  { "id": "dim", "t_sec": 2.6, "pose": { "exposure_ev": -2.2 } }] },
  { "id": "card", "plane_width_m": 0.5, "uv_rect": [0.6, 0.1, 0.9, 0.4], "pose": { "position": [0.3, 0.1, 0.1] },
    "surface": { "virtual_resolution": [384, 216] }, "states": [{ "id": "ui", "t_sec": 0, "source": "frames/ui.mov" }] },
  { "id": "logo", "space": "screen", "plane_width_m": 0.2, "pose": { "position": [0.75, -0.8, 1] },
    "states": [{ "id": "logo", "t_sec": 0, "source": "frames/logo.png" }] }
]
```
- **Clips:** `in_sec` is the in-point and `rate` the speed (up to 16). `uv_rect` crops `[u0, v0, u1, v1]`, and can be keyframed in `pose` with `opacity` and `exposure_ev` (`-8..8`, dims one panel).
- **Screen plates:** `position` is `[x, y, order]` with `±1` at the picture edges, and `plane_width_m` is a fraction of picture width. No lens, grade, LUT, or grain touches them.
- **Cutouts:** `alpha_mode: "texture_alpha"` and/or a static `mask` PNG.
- **Camera:** `camera.arc: true` swings into a keyframe around the target instead of cutting the corner. `camera.through: true` keeps moving through a keyframe on a C1 curve (never across a `hold` cut or next to an `arc`).

### C2. Camera feel and cinema optics (v0.5)
```json
"lens": { "focus_interp": "diopter", "focus_window": [0.0, 0.6], "handheld_amount": 0.15, "handheld_freq_hz": 0.45,
  "tilt_deg": [0, -12], "tilt_align_object": 0, "bokeh_anamorphic": 1.4, "iris_blades": 7, "iris_rotation_deg": 10, "cats_eye": 0.4 },
"film": { "shoulder_mode": "hue_preserving", "hdr_transfer": "sdr" },
"keyframes": [{ "id": "mid", "t_sec": 1.2, "camera": { "position": [0.2, 0, 1.2], "target": [0, 0, 0], "through": true },
  "overrides": { "focus_window": [0.2, 0.7], "light_pool_color": [1.0, 0.85, 0.7], "light_pool_spread": [0.6, 0.4] } }]
```
- **`focus_window [t0, t1]`** is the part of each segment where focus moves, so it can land before the camera. A keyframe override replaces it on the segment arriving there. **`"diopter"`** pulls in `1/d`, so blur changes evenly.
- **Handheld** is seeded from `meta.seed`, identical at every fps, and ignored by audio rides. Keep `handheld_amount` low (≈0.1–0.2) on macro subpixel holds.
- **`tilt_deg [pitch, yaw]`** (±30°) tilts the plane of focus; `tilt_align_object` (0–1) turns it to lie along the focused panel. **`iris_blades`** is `0` (round) or 5–9; `bokeh_anamorphic` 1 is round (0.5–2). `cats_eye` (0–1) narrows discs toward the corners.
- **Key light** `light_pool_color` (linear RGB) and `light_pool_spread` animate on keyframes and looks, and sit on `surface` as the base.

### D. Rack focus to an object, then a hard cut
Easing describes the move **into** a keyframe. To cut, end shot A at `t` and start shot B at the **same `t`** with `"easing": "hold"`:
```json
"keyframes": [
  { "id": "a_in",  "t_sec": 0.0, "look": "day", "camera": { "position": [0, 0, 1.8], "target": [0, 0, 0], "fov_deg": 30 },
    "overrides": { "focus_object": "card", "aperture_fstop": 0.95 } },
  { "id": "a_out", "t_sec": 1.0, "look": "day", "camera": { "position": [0.4, 0, 1.75], "target": [0, 0, 0], "fov_deg": 30, "arc": true },
    "overrides": { "focus_object": "page", "focus_point_uv": [0.3, 0.76], "aperture_fstop": 0.95 } },
  { "id": "b_in",  "t_sec": 1.0, "easing": "hold", "look": "spot", "camera": { "position": [-0.3, -0.3, 0.8], "target": [-0.2, -0.2, 0], "fov_deg": 30 } }
]
```
Audio rides and shutter blur stop at shot boundaries, so cuts never smear or spike.

### E. Sound (`audio.stems[]`)
```json
{ "id": "cuts", "source": { "hit": { "at": ["cue:cut.*", "t:0"], "voice": "knock", "decay_ms": 130, "pitch_hz": 82, "pitch_end_hz": 60 } }, "gain_db": 7.5, "send": 0.75 },
{ "id": "riser", "source": { "hit": { "at": ["cue:cut.hero"], "wav_path": "audio/stems/riser.wav", "sync_ms": 900 } } },
{ "id": "bed", "source": { "tone": { "wave": "saw", "notes": ["D2", "A2"], "end_notes": ["D2", "F2"], "start_sec": 0, "end_sec": 8, "attack_sec": 0.5, "release_sec": 1.5 } },
  "lowpass_hz": 640, "gain_db": -13, "send": 0.45,
  "rides": [{ "param": "lowpass_hz", "from": "camera.speed", "mode": "offset", "in": [0.15, 8], "out": [1, 7], "curve": "exp", "attack_sec": 0.05, "release_sec": 0.7 },
            { "param": "pan", "from": "object:card.screen_x", "in": [-1, 1], "out": [-0.5, 0.5] }] }
```
- **Ride sources:** `camera.speed`, `camera.velocity_z` (negative pushes in, positive pulls out), `camera.distance_m`, `lens.focus_distance_m`, `lens.aperture_fstop`, `state.transition_mix`, and `object:<id>.screen_x`, `.distance_m`, or `.coc`. In `"offset"` mode, `out` adds a delta, or multiplies with `curve: "exp"`.
- **`sync_ms`** starts a hit early so its peak lands on the cue. **`end_notes`** glides each note to a target.
- **Voices:** `tap`, `key`, `chime`, `click`, `knock`, `tick`, with optional seeded `variation`. **Triggers:** `cue:<prefix>*`, `state:*`, `t:<sec>`, `every:<sec>`.

### F. Deliverables (`d.json`)
```json
{ "targets": [
  { "id": "wide", "out": "out/film.mp4", "size": "3840x2160", "manifest": "out/film.manifest.json", "poster_frame": 210, "poster_out": "out/poster.png" },
  { "id": "vertical", "out": "out/vertical.mp4", "size": "1080x1920" },
  { "id": "master", "out": "out/master.mov", "size": "3840x2160", "codec": "prores4444" }
] }
```
Targets also take `frames`, `dof_taps`, `transparent`, `verify_cues`, `hdr_transfer` (`sdr`, `pq`, `hlg`; PQ/HLG need `hevc10` or `prores4444`), and `"otio": true` (writes `<out-stem>.otio`). Target paths are relative to the project. All sizes share one vertical field of view, so vertical loses the sides; check `--size 1080x1920 --still` first.

## 5. Co-directing over MCP (`dolly mcp`)

`dolly mcp <dir> [--attach | --headless] [--gpu]` is a stdio server. It attaches to an open `dolly open <dir>` window or runs headless (`--headless --gpu` adds offscreen Studio PNGs). Work in this order:

1. **Look.** `get_stage` (stage JSON + parameter catalog), then `snapshot` with `png_path`. **Open the PNG.**
2. **Direct.** `seek` (`t_sec`, `frame`, `state_id`, `keyframe_id`, `cue_id`), then `act`:

| `action` | Arguments |
| :--- | :--- |
| `set_param` | `param`, `value`, optional `apply_to_keyframes`; names below |
| `click_to_focus` / `set_loupe` | viewport `uv` or framing-independent `virtual_px`. A `uv` click on another panel sets `focus_object`. The loupe is a 6× subpixel inspector and never edits the stage |
| `upsert_keyframe` / `delete_keyframe` | `id`, `t_sec`, `easing`, `position`, `target`, `roll_deg`, `fov_deg`, `arc`, `through`, `look`, `focus_object`, `focus_point_uv`, `focus_distance_m`, `focus_window`, and any look field |
| `upsert_look` / `delete_look` | `id` + `aperture_fstop`, `exposure_ev`, `light_pool_intensity`, `light_pool_pos`, `light_pool_color`, `light_pool_spread`, `background_color`, `cyclorama_inner`, `cyclorama_outer`, `bloom_intensity`, `subpixel_strength`, `glass_reflectivity`, `chromatic_aberration`, `axial_ca`. Deleting a look in use needs `force: true` |
| `upsert_object` / `delete_object` | `id`, `state_source` (required when new), `position`, `rotation_deg`, `plane_width_m`, `corner_radius_px`, `bezel_mm`, `thickness_mm`, `glass_depth_mm`, `alpha_mode`, `mask`, `uv_rect`, `opacity`, `exposure_ev`, `space`. The first object keeps your existing screens as object `page` |
| `upsert_object_keyframe` / `delete_object_keyframe` | `object_id`, `id`, `t_sec`, `easing`, `position`, `rotation_deg`, `uv_rect`, `opacity`, `exposure_ev` |
| `upsert_state` / `delete_state` | `id`, `object_id` (omit for root), `source`, `t_sec`, `in_sec`, `rate`, `transition_type`, `transition_duration_sec` |
| `upsert_cue` / `delete_cue` | `id`, `t_sec`, `kind` (`state_cut`, `audio_beat`, `marker`), `label`, `tol_ms`, `state_id`, `stem_id` |
| Other | `apply_preset`, `set_meta`, `set_stem_param`, `set_audio_master`, `set_mode`, `orbit_stage` |

   Upserts patch only the fields you pass; `null` clears optional ones.

   Every `set_param` name: `lens.focal_length_mm`, `lens.aperture_fstop`, `lens.focus_distance_m`, `lens.focus_object`, `lens.focus_interp`, `lens.handheld_amount`, `lens.handheld_freq_hz`, `lens.tilt_align_object`, `lens.bokeh_anamorphic`, `lens.iris_blades`, `lens.iris_rotation_deg`, `lens.cats_eye`, `lens.max_coc_px`, `lens.overscan_px`, `surface.subpixel_layout`, `surface.subpixel_strength`, `surface.subpixel_peak`, `surface.pixel_gap`, `surface.glass_reflectivity`, `surface.glass_roughness`, `surface.light_pool_intensity`, `surface.light_pool_roll_deg`, `film.bloom_intensity`, `film.bloom_threshold`, `film.bloom_scale_mode`, `film.exposure_ev`, `film.highlight_shoulder`, `film.shoulder_mode`, `film.hdr_transfer`, `film.hdr_paper_white_nits`, `film.vignette`, `film.grain_amount`, `film.chromatic_aberration`, `film.axial_ca`, `film.shutter_angle_deg`, `film.shutter_samples`, `film.lut_path`, `film.lut_strength`, `stage.background_mode`, `stage.bezel_mm`, `stage.corner_radius_px`, `stage.cast_shadows`, `stage.screen_bounce`, `stage.thickness_mm`, `stage.glass_depth_mm`. Enums: `lens.focus_interp` `meters\|diopter`, `lens.iris_blades` `0\|5\|6\|7\|8\|9`, `film.shoulder_mode` `channel\|hue_preserving`, `film.hdr_transfer` `sdr\|pq\|hlg`. Edit the stage file for `lights[]`, the lens tilt and focus window, and ride definitions.

   If keyframes or their looks already set a value, the base edit returns `overridden_by_keyframes`. With `apply_to_keyframes: true`, the new value wins everywhere: direct overrides are cleared, and keyframes whose look sets that field get their own override. The named look itself doesn't change; use `upsert_look` to change every shot that shares it.
3. **Check every pass.** Open `snapshot` PNGs in `film`, `passes` (Scene/Depth/CoC/DoF/Bloom/Final), and `stage` (3D frustum).
4. **Review the edit.** `render` with `mode: "cut_sheet"`, `out_path`, `report_path`, and `max_tiles` (16 by default, up to 64).
5. **Calibrate sound from data.** `render` with `mode: "sound"` or `"bounce"`, clear `lint_flags` (`inaudible_stem`, `ride_stuck`, `ride_overrides_base`, `tail_truncated`, `clipping`), check `hit_salience`, and set ride `in` ranges from telemetry `max`.
6. **Render and verify.** `render` a still (`still_sec`/`frame`), a range (`frame_start`/`frame_end`), or the film, with `manifest_path` for hashes. Then `verify_cues`. (`manifest_path` is for stills and video; `cut_sheet` ignores it.)

Five Kiln UI tools (`kiln_snapshot`, `kiln_act`, `kiln_seek`, `kiln_resize`, `kiln_export_frame`) drive Studio's own controls. A failed `kiln_act` batch rolls back, so take a fresh `kiln_snapshot` after `ok: false`. `inspect_mode` and `user_dragging` refusals mean the user has the wheel; wait and retry.

## 6. Silent traps & rules

- **Looks don't carry forward; focus does.** A keyframe with no `look` or override eases back to the base stage. Put a `look` on every keyframe instead of repeating values. Order: base, then look, then overrides.
- **`dolly direct` replaces every camera keyframe** and its own earlier object keyframes. Put hand edits in `shots.json`, or compile with `--out-stage`. Cards, other objects, and sound are left alone.
- **Retake needs its recipe.** CLI `--mask` deliberately saves none, so put `masks` in the script. The script path and local file URLs are saved as you typed them; run `retake` from the same folder. URL queries and fragments are dropped (pass `--url` if they matter), and logins are never saved (pass `--storage-state` again). Keep that login file out of git.
- **Live Layers need the virtual clock** (the default), and each selector must match exactly one element.
- **`lights[]` replaces the whole `light_pool_*` key light**, including per-object, look, and keyframe values. `lights[0]` casts the shadows.
- **Shadows need `objects[]`** and barely show on dark UI. Use a light page or cyclorama, or dim the page with `exposure_ev`. Thickness and glass depth skip cutouts and screen plates.
- **Space & scale.** Metres, right-handed, camera on `+Z` looking `-Z`; `uv` starts top-left. Picture height at distance `d` is `2 * d * tan(fov/2)` (`0.28 d` at 85 mm, `0.54 d` at `fov_deg: 30`). `rotation_deg` applies as `T * Ry * Rx * Rz`.
- **Focus target.** `focus_point_uv` is measured on `focus_object`, or on the first world object if none is named. Naming a new object focuses its centre. Screen plates can't take focus.
- **Object surfaces.** Set `surface.virtual_resolution` to each object's logical size (the crop's size with `uv_rect`) or corners and subpixels scale wrong. States in one object must share an aspect ratio. Fragments with `alpha < 0.5` write no depth, so keep smoked-glass planes below that. Feather hard cutout edges.
- **Shutter blur.** Keep `film.shutter_angle_deg: 0` while blocking. At `180`, lock the camera on macro subpixel holds, because ~2 px/frame of drift erases the RGB stripes. For whip streaks, animate `camera.target`.
- **Frame edges and bloom.** Set `lens.overscan_px: "auto"` when bright defocused shapes cross the edge. Set `bloom_scale_mode: "physical"` before you judge bloom at 1080p and deliver at 4K.
- **LUTs** are project-relative `.cube` 3D files (size 2–65) for sRGB input, applied after the grade.
- **Cut sheets prioritize cuts, then cues.** Long typing can use up the 16 tiles and push out a late title. Check the card with its own `--still`, or raise MCP `max_tiles`.
- **Cue checks.** `verify-cues` tests `state_cut` and `audio_beat`, passes `marker` unchecked, and **fails `camera_hit` and `focus_lock`**. Use `marker` for camera and foley triggers, and keep `state_cut` on calm camera moments. Foley alone can't reach `-16 LUFS`; set `master.normalize: false` until there's a bed.
- **Audio limits.** 16 stems. Hits clamp to `decay_ms <= 500` (`chime` 1500) and `pitch_hz >= 60`; use `tone` for sub-bass. `sync_ms` is at most 1500. `camera.speed` ignores pure rotation. Never write `solo` to `stage.json`.
- **Media.** Use PNG-in-MOV (default), `libx264rgb`, or lossless PNGs, never JPEG or 4:2:0 recordings. 17 s of 4K PNG-in-MOV can reach ~2.9 GB, and crop layers add a second plate; keep clips out of git.
- **MCP paths and budgets.** Dolly tools resolve paths from the server's working directory, so **pass absolute paths**. `kiln_*` PNGs are jailed to `<dir>/out`, so **pass relative names**. Live `snapshot` caps at `1920×1080` / 64 taps; `kiln_act`/`kiln_seek` at 16 steps.
- **Look before you call it done.** Open the cut sheet, stills, passes, and sound sheet, and judge `dolly render` by its unpiped exit code. Full schemas: `schemas/stage.v0.5.schema.json` (v0.1–v0.4 still load), `docs/mcp.md`, `docs/recording.md`, `docs/capture-bundle.md`, `docs/github-action.md`.
