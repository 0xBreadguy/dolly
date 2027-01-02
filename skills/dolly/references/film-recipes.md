# Dolly Film Recipes & Directing Workflow

Companion craft guide to `SKILL.md` for directing multi-shot Dolly v0.7 films (schema `0.5`) without wasted renders.

## 1. Workflow that prevents wasted renders

1. **Pick a frame-aligned tempo before capturing.** Choose a BPM whose beat is a whole number of frames (at 60 fps, `112.5 BPM` = 32 frames and `120 BPM` = 30). Time clicks, typing (`interval_frames: 4, jitter_frames: 0`), and cuts to that grid.
2. **Capture with layers, then inspect the raw clip.** Extract 5–6 frames from `frames/*.mov` and check layout, type, and cursor path before building on it. Put `layers`, `subjects`, and `masks` in the script so `dolly retake` can repeat them.
3. **Direct from a file.** Start with `dolly direct film --auto`, then write `shots.json` with named `looks`. Keep hand edits in that file, because every run replaces the camera keyframes.
4. **Validate.** `dolly validate film --strict` catches missing media, broken references, and items past the end in seconds, with no GPU.
5. **Read the cut sheet.** `dolly render film --cut-sheet film/out/cut-sheet.png` shows both sides of each cut plus key cues. It stops at 16 tiles, so check late titles with `--still`. While blocking, keep `film.shutter_angle_deg: 0`.
6. **Test shutter blur only on fast moves.** Set `shutter_angle_deg: 180` and render a 1–2 s slice with `--frames a..b`.
7. **Bounce and read telemetry, not just lint.** In `out/audio/report.json`, tune `hit_salience` near `0 dB` (scaffolded keys at `-7 dB` often sit too quiet under a bed; `-2.5` to `-1.5 dB` usually works). Set ride `in` ranges from the reported `max`, not P90, which holds drag down.
8. **Deliver every size from one spec.** Check a vertical still first (`--size 1080x1920 --still S`), run `dolly deliver film --spec deliverables.json --dry-run`, then run it for real. Judge it by its exit code, unpiped. Each target gets its own `<name>.verify-cues.json`. Watch and listen to the result.

## 2. Bland-shot checklist

Before locking a film, check:
- Is there something in front of the UI *and* something behind it (lifted layers, cutouts, cyclorama)?
- Does focus move at least once for a story reason?
- Do neighboring hard-cut shots differ in **size, angle, and lighting**?
- Does the stage lighting react to something happening in the UI?
- Does every cut land on an intentional sound?
- Is there at least one visual moment the viewer didn't expect from a UI product video?

## 3. Full recipes

### Exploded UI from a live app

Dolly records the panel and the clean page behind it in one pass, so there's nothing to crop or blank by hand.

```bash
dolly capture https://your.app --dir film --clip ui --script clip.json --cursor --foley
dolly direct film --script shots.json
```

1. In `clip.json`, give each floating element a layer: `{ "id": "modal", "selector": "#modal", "z_lift_m": 0.06, "mode": "crop" }`. Use `rgba` for odd shapes or soft shadows. End on a `hold` long enough for the shot you want.
2. In `shots.json`, cut just after the click that opens it, focus on the layer, and lift it further on the beat. Stagger several layers with separate shots, or different `duration_frames`:

```json
{ "shots": [
  { "id": "click", "at": 0, "subject": "ix.ui.click.run", "move": "push", "end_fill": 0.12,
    "framing": { "fill": 0.08, "yaw_deg": -16, "pitch_deg": 8 } },
  { "id": "lift", "at": "ix.ui.click.run+0.1", "cut": true, "subject": "modal", "move": "orbit", "delta_yaw_deg": -14, "duration_sec": 1.2,
    "framing": { "fill": 0.5, "yaw_deg": 22, "pitch_deg": 6 },
    "objects": [{ "id": "modal", "z_m": 0.16, "duration_frames": 24 }] }
] }
```

3. When the app changes, run `dolly retake film` and the same `dolly direct` line. New positions and timing flow into the same shots. Check the cut sheet again, because a layout change can still hurt a composition.

### Cut to black with a title card

A dark macro shot cuts to black, the sound rings out, and centered type fades in over the tail. The type is a screen plate, so blur, bloom, and grading never touch it.

1. Add the card first, because it extends the film to make room for the black. Start it 0.4 s after the cut, so the eye gets a beat of nothing:

```bash
dolly card --text "Ship it." --subtitle "your.app" --font serif --out card.png --into film --id title --at 5.4 --duration 2.4
```

2. In `shots.json`, add a black look and a last shot that switches every world object off on the cut. Cards have their own fades, so leave them out:

```json
{ "looks": [{ "id": "black", "exposure_ev": -4, "light_pool_intensity": 0, "bloom_intensity": 0, "cyclorama_inner": [0, 0, 0], "cyclorama_outer": [0, 0, 0] }],
  "shots": [
    { "id": "pullback", "at": 3.5, "cut": true, "subject": "modal", "move": "pull", "framing": { "fill": 0.6, "yaw_deg": 12 } },
    { "id": "black", "at": 5.0, "cut": true, "subject": "@frame", "look": "black", "move": "hold",
      "objects": [{ "id": "page", "opacity": 0, "duration_frames": 0 }, { "id": "modal", "opacity": 0, "duration_frames": 0 }] }
] }
```

3. In `stage.json`, stop the bed dead on the cut, hit it with one low impact, and send both to a long reverb:

```json
"audio": {
  "master": { "fade_out_sec": 0.4 },
  "reverb": { "ir": { "noise": { "rt60_sec": 3.5, "predelay_ms": 20, "damping_hz": 5200 } }, "return_db": -4 },
  "stems": [
    { "id": "bed", "source": { "tone": { "wave": "saw", "notes": ["D2", "A2"], "end_notes": ["D2", "F2"], "end_sec": 5.0, "attack_sec": 0.5, "release_sec": 0.05 } }, "lowpass_hz": 640, "gain_db": -13, "send": 0.6 },
    { "id": "impact", "source": { "hit": { "at": ["t:5.0"], "voice": "knock", "decay_ms": 300, "pitch_hz": 70, "pitch_end_hz": 60 } }, "gain_db": -2, "send": 1.0 }
  ] }
```

4. Check `--still 5.1` (pure black) and `--still 6.4` (title). On the sound sheet, the reverb lane should carry past the cut while the bed lane stops.

### Spotlight a modal by dimming the page

Dim only the page, and the modal becomes the light source. `exposure_ev` on an object changes that panel's own light, so focus, glass, and the other panels stay as they were.

1. Lift the modal as a layer, then add these to `stage.json`. Time `dim` to the moment it appears:

```json
"stage": { "cast_shadows": true, "screen_bounce": 0.6 },
"objects": [{ "id": "page", "keyframes": [
  { "id": "lit", "t_sec": 2.0, "pose": { "position": [0, 0, -0.0002], "exposure_ev": 0 } },
  { "id": "dim", "t_sec": 2.6, "easing": "ease_in_out", "pose": { "position": [0, 0, -0.0002], "exposure_ev": -2.2 } }
] }]
```

   Merge these into the existing `page` object. Keep the `-0.0002`, which is the small gap capture leaves so a flush layer doesn't flicker against the page.

2. Rack focus to the modal in the same beat with `"focus_object": "modal"`.
3. `-1.5` to `-2.5` EV reads as a spotlight. Past `-3` the page is nearly gone. `cast_shadows` adds weight on light pages and the cyclorama, but hardly shows on dark UI. `screen_bounce` follows the **page's** picture, so the backdrop glow falls as the page dims.
4. Over MCP, this is two `upsert_object_keyframe` calls with `object_id: "page"`.

### Cinema glide with a dioptre rack (v0.7, schema `0.5`)

One continuous move past the UI: the camera glides through a waypoint without easing to a stop, focus lands on the modal before the camera does, and the lens reads as cinema glass instead of a perfect disc.

1. In `stage.json`, set `"schema_version": "0.5"`, then the lens and film. (Studio, MCP, and `dolly direct` promote the version for you when they write a v0.5 field.)

```json
"lens": { "aperture_fstop": 1.4, "focus_interp": "diopter", "handheld_amount": 0.12, "handheld_freq_hz": 0.45,
  "tilt_deg": [0, -10], "bokeh_anamorphic": 1.35, "iris_blades": 7, "iris_rotation_deg": 12, "cats_eye": 0.35 },
"film": { "shoulder_mode": "hue_preserving" },
"keyframes": [
  { "id": "start", "t_sec": 0.0, "look": "day", "camera": { "position": [-0.5, 0.1, 1.4], "target": [0, 0, 0], "fov_deg": 30 },
    "overrides": { "focus_object": "page" } },
  { "id": "glide", "t_sec": 1.4, "look": "day", "camera": { "position": [0, 0.05, 1.1], "target": [0.05, 0, 0], "fov_deg": 30, "through": true } },
  { "id": "land", "t_sec": 2.8, "look": "day", "camera": { "position": [0.35, 0, 0.9], "target": [0.1, -0.05, 0], "fov_deg": 30 },
    "overrides": { "focus_object": "modal", "focus_window": [0.0, 0.55], "light_pool_color": [1.0, 0.86, 0.72] } }
]
```

2. `through` on `glide` carries speed across it, so `start → land` reads as one move. It needs a moving segment on both sides: no `hold`, no same-time cut, and no `arc` next to it.
3. `focus_window: [0.0, 0.55]` finishes the rack to `modal` 55% of the way into the last segment, and `"diopter"` spreads the blur change evenly instead of snapping at the near end. The warm `light_pool_color` eases in over the same segment.
4. `tilt_deg: [0, -10]` swings the focus plane so one edge of an angled panel stays sharp. Use `tilt_align_object: 1` instead to lay it along the focused panel. Check the bokeh at the frame corners in `--mode passes` (cat's eye) and on a bright highlight (7 blades, 1.35× oval). `hue_preserving` keeps saturated highlights from clipping to white.
5. Handheld is seeded from `meta.seed`, so two renders match. Drop it to `0` on any macro subpixel hold, because drift erases the RGB stripes just like shutter blur does.

**Deliver it as HDR10 with a Resolve timeline:**

```json
{ "targets": [
  { "id": "hdr", "out": "out/film-hdr.mov", "size": "3840x2160", "codec": "prores4444", "hdr_transfer": "pq", "otio": true,
    "poster_frame": 90, "poster_out": "out/poster.png" }
] }
```

Or from the CLI: `dolly render film --4k --codec hevc10 --hdr pq --stems --otio film/out/film.otio --out film/out/film-hdr.mp4`. The poster stays an SDR PNG. `verify-cues` reads the PQ tag before measuring cuts, and the `.otio` opens in DaVinci Resolve with the stems on their own tracks and cues as markers. For a film you already rendered without `--otio`, run `dolly bounce film --stems`, then `dolly otio film film/out/film.mp4 --stems` (it finds the stems in `film/out/audio/stems` and writes `film/out/film.otio`).

## 4. Short recipes

| Recipe | How to build it |
| :--- | :--- |
| **Fly through a letter** | Place a ring-shaped alpha glyph (`alpha_mode: "texture_alpha"`) close to the lens (`z ≈ 0.8–1.0 m`), aim through the hole at `f/0.95`, push past its Z plane, and hand focus to the live UI with `focus_object` as you emerge. |
| **Rack focus through a cutout** | Put a foreground cutout at about half the camera distance. Hold with `focus_object` on the cutout, then ease to a keyframe that names the UI over 16–20 frames as the state or light changes. |
| **One clip, several panels** | Point several objects at the same clip and give each its own `uv_rect`. Set each `surface.virtual_resolution` to the crop's logical size. |
| **Speed-ramp a slow step** | Split the clip into states with the same `source`. Each has its own `in_sec`, and the boring one gets `rate: 4`. |
| **Whip-pan hidden cut** | Sweep `camera.target` out over 16–18 frames with `180°` shutter, cut (`easing: "hold"` on the incoming keyframe), and arrive from the matching direction. Add slight camera translation so a `camera.speed` ride drives a whoosh. |
| **Sound that follows a card** | Ride a stem's `pan` from `object:<id>.screen_x` and its `lowpass_hz` from `object:<id>.coc`, so it moves across the stereo field and muffles as it blurs. |
| **Riser into a cut** | Use a `hit` with a `wav_path` riser and set `sync_ms` to the time from file start to peak (up to 1500). |
| **Visible overscan halo spill** | Set `lens.overscan_px: "auto"`, then park or sweep a bright defocused shape just outside the frame. Defocus dims quickly, so use a thicker, brighter shape instead of more blur. |
| **Bookend wordmark in the scene** | For a logo with real depth, rack forward from the UI onto an alpha wordmark and dim the page with `exposure_ev`. For a flat one, use `dolly card`. |
| **Grade the whole film** | Add a `.cube` file with `film.lut_path`, start at `lut_strength: 0.5`, and compare stills. Cards stay ungraded, so match their color by hand. |
