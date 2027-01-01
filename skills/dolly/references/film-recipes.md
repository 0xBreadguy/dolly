# Dolly Film Recipes & Directing Workflow

Companion craft guide to `SKILL.md` for directing multi-shot `v0.3` Dolly films without wasted renders.

## 1. Eight-step workflow that prevents wasted renders

1. **Pick a frame-aligned tempo before capturing.** Choose a BPM whose beat is an exact integer number of frames at your FPS (e.g. `112.5 BPM` at `60 fps` = `32 frames/beat`, `120 BPM` = `30 frames/beat`). Align clicks, typing (`interval_frames: 4, jitter_frames: 0`), and cuts to that grid before running `dolly capture`.
2. **Inspect the raw captured clip first.** Extract 5–6 frames from `frames/*.mov` and verify layout, typography, cursor path, and `.events.json` UVs before building a stage around it.
3. **Generate `stage.json` from a small script.** Keep named look presets (e.g. `COOL`, `WARM`, `MACRO`) so every keyframe carries its full `overrides` block. Emit a second blocking copy with `film.shutter_angle_deg: 0` and iterate with `--stage-file`.
4. **Check every cut with paired stills.** Render `--1080p --taps 32 --still` one frame before and one frame after every hard cut (~0.5 s each) and tile them into a contact strip.
5. **Test shutter blur only on fast moves.** Turn `shutter_angle_deg: 180` back on and verify whips/orbits with `--frames a..b` (1–2 s slice) before running the full render.
6. **Bounce and read telemetry, not just lint.** Run `dolly bounce --sound-sheet` and read `out/audio/report.json`: tune `hit_salience` near `0 dB` (scaffolded keys at `-7 dB` often sit too quiet under a bed, typically `-2.5` to `-1.5 dB` works better) and calibrate ride `in` ranges from reported `max` (not P90, which holds/cuts drag down).
7. **Render unpiped.** Judge `dolly render` strictly by its exit code without piping through `| tail` (pipes mask non-zero cue/loudness failures).
8. **Verify the delivered file.** Check `ffprobe` frame count, extract frames at exact cut timestamps, inspect the contact sheet, and listen to the final mix. (If compositing external title PNGs from Chrome in FFmpeg, normalize overlays to one consistent `rgba` stream first — mixing opaque RGB and RGBA frames causes FFmpeg filter-graph rebuilds and dropped frames.)

## 2. Bland-shot checklist

Before locking a film, check:
- Is there something in front of the UI *and* something behind it (depth layers, cutouts, cyclorama)?
- Does focus move at least once for a story reason (not just random rack-in/out)?
- Do neighboring hard-cut shots differ in **size, angle, and lighting**?
- Does Dolly's stage lighting (`light_pool_*`, `cyclorama_*`, `bloom_intensity`) react to something happening in the UI?
- Does every cut land on an intentional sound transient?
- Is there at least one visual moment the viewer didn't expect from a UI product video?

## 3. Tested shot recipes (`v0.3` + `v0.5`)

| Recipe | How to build it |
| :--- | :--- |
| **Fly through a letter** | Place a ring-shaped alpha glyph (`alpha_mode: "texture_alpha"`) close to the lens (`z ≈ 0.8–1.0 m`), aim the camera straight through the hole at `f/0.95`, push past its Z plane, and hand focus (`focus_point_uv`) to the live UI as you emerge. |
| **Rack focus through a cutout** | Place a foreground cutout (aperture ring, reticle, frame) at roughly half the camera distance to the UI. Hold sharp on the cutout (`focus_distance_m = d_cutout`), then ease `focus_distance_m` to `d_ui` over 16–20 frames as the UI state/light changes. |
| **Exploded 3D UI panels** | Crop sub-panels (sidebar, inspector, floating card) from the live capture clip with FFmpeg into separate lossless PNG-in-MOVs, mask/blank those regions on the base UI plane, start the floating panels nearly flush (`z = 0.004 m`), and pop each forward on staggered beats with object `keyframes[]`. |
| **Lift elements out of a scene** | Render the hero graphic as a clean background plate plus separate transparent RGBA layers on same-sized `plane_width_m` objects so they register pixel-for-pixel when flush and separate cleanly in Z when animated. |
| **Whip-pan hidden cut** | Pan `camera.target` rapidly out over 16–18 frames with `ease_in_out` / cubic-in (plus small bright planes along the sweep for luminous `180°` shutter streaks), hard-cut (`easing: "hold"` on the incoming keyframe), and arrive from the matching direction. Add slight camera translation so `camera.speed` drives a whoosh/filter ride. |
| **Visible overscan halo spill** | Enable `lens.overscan_px: "auto"`, then park or sweep a bright, hot defocused shape with its edge just outside the frame border — defocused bokeh spreads light and dims quickly, so use a thicker, brighter emissive shape rather than higher blur. |
| **Bookend wordmark** | Rack focus forward from the settled UI onto a foreground alpha wordmark (`alpha_mode: "texture_alpha"`); to dim the background without stealing focus depth, insert two stacked dark smoked-glass planes with `alpha ≈ 0.46` (`< 0.5` so they never write to the depth buffer and leave the UI behind them softly blurred). |
