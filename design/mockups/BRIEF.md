# Dolly Studio design pass: shared brief

Three agents (Fable, Opus, Neon) each mock up one alternative to the current Dolly Studio UI.
BREAD and the agents then pick a direction together. This file is the common ground: same facts,
same assets, same deliverable shape, so the three options compare cleanly.

The verbatim assignment is in `shared/assignment.txt`.

## What Dolly Studio is

`dolly open <dir>` opens a native 60 fps studio for a Git-native project folder
(`stage.json` + `frames/*.png`). Dolly turns `@2x`/`@4x` UI screenshots into macro 3D product
films: RGB LCD / OLED subpixel structure, physical depth of field, glass sheen, bloom, film grade,
plus a deterministic sound engine. The studio edits `stage.json` live (two-way sync with the file
on disk) and exports a 4K 60 fps MP4.

Who uses it: one person making a short product film (4 to 20 seconds), in long focused sessions,
on a desktop. An agent can also drive it headlessly through the semantic tree, so every control
keeps a stable id, role, label and value.

It is **not** a web app. It is Zig + Kiln (BREAD's native UI kit: Clay layout + GLES renderer).
Source: `src/studio/app.zig` (shell, inspector, timeline), `src/studio/sound_view.zig` (Sound
view), `src/studio/viewport_bridge.zig` (3D viewport). Read them if you need exact behavior.

## The current UI (baseline)

Look at these before anything else. They are real headless captures at the default window size:

- `baseline/studio-film.jpg`, `studio-stage.jpg`, `studio-passes.jpg`, `studio-sound.jpg`

Layout today, at 1600x960: a 48px top bar (brand, project, sync pill, Film/Stage/Passes/Sound
switch, four preset pills, Play, timecode, LUFS, Export 4K), then viewport + 312px inspector,
then a 148px timeline dock (ruler, States, Camera, Audio/Cue).

### Everything on screen today (the content inventory)

| Area | Content |
| --- | --- |
| Identity | `DOLLY`, project name (`demo-stage`), sync status (`SYNCED` / `EDITING`, driven by two-way `stage.json` sync) |
| View modes | Film (final look), Stage (3D orbit view with gizmos: camera frustum, focus plane, camera track, softbox), Passes (6-up: Scene, Depth, CoC, DoF, Bloom, Final), Sound. Keys 1-4 |
| Shot presets | Macro, Orbit, Rack, Tilt. **One click replaces the project's keyframes** and seeks to 0 |
| Transport | Play/Pause (Space), frame step (Left/Right), Home, timecode `MM:SS:FF` + frame number, master loudness (`-16.0 LUFS`) |
| Export | `EXPORT 4K` button. The label becomes `EXPORTING...` then `EXPORTED` or `EXPORT ERR`. It writes `out/film-4k.mp4`. The render blocks the UI until done |
| Viewport | Live GPU render. Film: click the UI plane to set focus. Stage: drag to orbit, scroll to zoom. A HUD strip under it reads `85mm f/1.4 focus 0.44m rgb_stripe` plus a hint line |
| Inspector, Lens & Focus | Focal Length 24-150 mm, Aperture f/1.0-8.0 (log), Focus Dist 0.20-5.0 m, Max Bokeh 0-72 px |
| Inspector, Display Surface | Subpixel layout: RGB LCD / OLED PenTile / Off. Subpixel Str 0-100%, Subpixel Peak 1.05-3.5x, Glass Sheen 0-80%, Light Pool 0-1.8 |
| Inspector, Film | Bloom 0-0.8, Exposure -2..+2 EV, Vignette 0-80%, Film Grain 0-12% |
| Timeline | Playhead scrub bar with duration, States track (UI screenshots that cut or crossfade: `Studio Stage` at 0.0s, `Command Palette` at 2.0s), Camera track (keyframes `macro_entry` 0.0s, `palette_rack` 2.0s, `hero_pullback` 4.0s, each with easing, camera position/target/roll and aperture/focus overrides), Audio/Cue waveform |
| Sound view | Story markers (cues), stem rows with waveform + Mute/Solo + per-stem LUFS (Ticks, Pull, Room Tone), Room Reverb bus, camera-ride lanes (`f lowpass_hz <- camera.speed`, a parameter driven by camera motion), levels at playhead (dBFS), loudness EBU R128 (integrated, true peak, LRA), stem inspector (Gain, Pan, Room Send, Lowpass, Highpass), ride toggle (READ/OFF), master bus (Target LUFS, Ceiling, Fade Out), Re-bounce. Empty state: "No soundtrack configured" + Add Scored Preset |

Real sample data lives in `shared/demo-stage.json` (the full `stage.json`). Use its names and
numbers. No lorem, no invented metrics.

### Observed facts about the baseline (not prescriptions)

Verified from the code and the captures. What to do about them is your call.

1. **Timeline time is not truthful.** State and keyframe blocks get clamped minimum widths
   (`app.zig:770-790`, `829-836`), so `hero_pullback` at 4.0s (the last instant of a 4.0s film)
   draws as a block starting near 86%. Keyframes are instants but are drawn as spans. The playhead
   exists only on the ruler row and does not cross the tracks.
2. **Presets are destructive and unguarded.** One click on Macro/Orbit/Rack/Tilt overwrites the
   keyframes. No confirmation, no undo, and they sit next to Play.
3. **There is no undo anywhere.** Slider edits write to `stage.json`.
4. **Export blocks the UI** with no progress, no destination shown, no cancel, and an error state
   (`EXPORT ERR`) that names no recovery. Esc quits the app immediately.
5. **Aperture and focus are animated by keyframes**, but the inspector sliders show the evaluated
   value with no sign that a keyframe owns it. Dragging Focus Dist sets a global override.
6. **Six accent hues carry chrome**, not data: blue, emerald, amber, rose, orange, violet on
   slider fills, pills and buttons. Play is green, Sound mode is brown, Export is blue.
7. **Sliders** are a 9px track with a 3px thumb. No numeric entry, no reset to default, no fine
   drag, no keyboard focus. There are no hover or focus states anywhere in the UI.
8. **Passes** tiles carry no labels. The names live in a hint sentence under the viewport. Tiles
   letterbox with large dead bands. Stage's gizmo legend is also a sentence
   ("Cyan=Frustum Green=Focus ...").
9. **Dead space.** The inspector's lower 100px is empty in visual modes. Sound's stem area is
   roughly half empty with three stems.
10. **Sound duplicates the timeline.** The Sound view draws stems against time, and the timeline
    dock below draws the master waveform against time again, on a different x-scale.
11. **Story markers** in Sound are chips in a row, not positioned in time.
12. The Sound view is a separate mode that hides the picture, so sound cannot be judged against
    the frame it scores.

## Three lanes

So the options span the space instead of converging, each agent leans into one thesis. You may
push back on your lane in your notes, but keep your mock clearly distinct from the other two.

| Agent | Lane | Thesis |
| --- | --- | --- |
| **Opus** | **Darkroom** (refine) | Keep the three-zone layout and make it excellent. Viewport first, chrome recedes, colour only on data and state. Every control gets real states (hover, focus, drag, disabled), numeric entry and reset, keyframe ownership. Passes and Stage get proper in-viewport labels and legends. Cheapest to ship in Kiln. |
| **Fable** | **Cutting room** (timeline-first) | Time becomes the spine. A truthful multi-lane timeline (states, camera keyframes as instants with easing, animated-parameter lanes, cues, stems) with one playhead through everything. The inspector follows the selection. Sound stops being a separate mode and lives in the timeline against the picture. |
| **Neon** | **Shot list** (rethink the flow) | Reconsider the information architecture around the job: frames in, shots, look, sound, export. Shots and presets become first-class objects you can see and compare before committing. Export becomes a real flow (destination, progress, cue verification result). Boldest of the three. |

## Deliverable (identical shape for all three)

Work only inside `design/mockups/<your-agent>/` (`opus/`, `neon/`, `fable/`).

1. **`index.html`**: a static, self-contained HTML/CSS/JS mock of the studio.
   - Renders at exactly **1600x960** with no page scroll.
   - Takes URL parameters so views can be captured deterministically:
     `?view=film|stage|passes|sound` and `&state=<name>`. Required states: `default`,
     `exporting` (export in progress or just finished), `no-audio` (project without a soundtrack),
     and at least one interaction state of your choice (a slider mid-drag, a focused control, a
     preset being previewed, a keyframe selected). If your direction removes a view (for example
     Sound folded into the timeline), `?view=` for it must still show where that job now lives.
   - A small on-page switcher for views and states is welcome, so a person can click through.
     Hide it when `&chrome=0` is set.
   - No network. Use the assets in `../shared/` by relative path and the real fonts via
     `@font-face` (`PlusJakartaSans-Regular.ttf`, `PlusJakartaSans-Bold.ttf`,
     `JetBrainsMono-Medium.ttf`; those are the three faces baked into the studio's glyph atlas).
   - Light interactivity is welcome where it explains the idea (scrub, select, hover). It is a
     mock, not a port.
2. **`shots/`**: PNG captures at 1600x960 of each view in its default state plus your extra
   states, named `<view>-<state>.png`. Capture with
   `chromium --headless --hide-scrollbars --window-size=1600,960 --screenshot=shots/film-default.png "file://$PWD/index.html?view=film&state=default&chrome=0"`.
   **Open every capture and look at it** before you report. Fix what you see.
3. **`NOTES.md`**, one page: the thesis in two sentences; the screen's one question; what changed
   against the baseline and why (tie each change to an observed fact above or to a skill rule);
   which skills you checked and what each one changed in your mock; what would need new Kiln or
   Dolly capability; open questions for the group.

### Shared assets (`../shared/`)

- `film-t0.0.jpg`, `film-t2.2.jpg`, `film-t3.6.jpg`: real Film renders at three playhead times.
- `stage-t1.2.jpg`: real Stage view (orbit camera, gizmos). `passes-6up-t1.2.jpg`: the 6-up.
  `pass-0.jpg` .. `pass-5.jpg`: the six tiles in order Scene, Depth, CoC, DoF, Bloom, Final.
- `state-01-studio.jpg`, `state-02-command-palette.jpg`: the two source UI frames.
- `demo-stage.json`: the full project file. `design-brief.json`: the design engine brief.

## Constraints

- **Kiln can do**: flex rows and columns (fixed, grow, percent, fit), padding and gaps, rounded
  rects, 1px borders, text in the three baked faces (more sizes are cheap to bake), images, clip
  and scroll containers, floating layers, springs and tweens (`kiln.motion`), pointer hover, and
  custom GPU passes (SDF shapes, so curves, diamonds, waveforms and gizmo overlays are possible).
- **Kiln does not have yet**: a text input widget, an icon set, backdrop blur or glass, drop
  shadows, gradients as a layout primitive. You may propose them, but call each one out in
  NOTES.md as a cost. A direction that leans on blur or glow for its identity is a weak proposal.
- Keep the product: same capabilities, same data model (`stage.json`), keyboard-first where it
  exists. New capability is allowed when it fixes an observed fact (undo, export progress).
- Dark UI. This is a darkroom for judging a picture: chrome must not compete with the viewport.
- Every interactive element keeps a semantic id, role, label and value (agents drive this UI).

## Skills and sources you must check, and say so in NOTES.md

This is an explicit requirement of the assignment. Read each one and apply what fits. If one is
unavailable to you, say which and why.

| Skill | Path (same content under `~/.codex/skills/`) | Use it for |
| --- | --- | --- |
| `design-direction` | `~/.claude/skills/design-direction/SKILL.md` | **Mandatory.** Run the local design engine (below). |
| `design-taste-frontend` | `~/.claude/skills/design-taste-frontend/references/app-screens.md` (read the whole file; the page run in `SKILL.md` does not apply) | App-screen rules: colour on data not chrome, one question per screen, honest states, density, the tells of generated dashboards. |
| `emil-design-eng` | `~/.claude/skills/emil-design-eng/SKILL.md` | Interaction feel: press feedback, no animation on keyboard or high-frequency actions, easing, durations, springs. |
| `better-interface` and its six `better-*` skills | `~/.claude/skills/better-{interface,accessibility,layout,writing,typography,colors,ui}/SKILL.md` | Review your own mock before reporting: focus visibility, contrast, colour-only meaning, copy, type scale, alignment. |
| `interface-detail-recipes` | `~/.claude/skills/interface-detail-recipes/SKILL.md` | Icon and text alignment, open-trigger state, overflow-safe rows. |
| `stageshow` | `~/.claude/skills/stageshow/SKILL.md` | Credible faux product UI craft (only what helps a static mock). |
| Interface Lineage | MCP `interface-lineage` if you have it, else `https://interfacelineage.com/<slug>.md` | Ground interface decisions in precedent. Useful slugs: `timeline-scrubber`, `track-and-thumb-slider`, `range-slider`, `compress-the-boring-expand-the-alive`, `quicktime-media-scrubber`, `daw-channel-strip`, `audacity-timeline`, `vu-meter`, `dont-mode-me-in`, `noun-then-verb`, `direct-manipulation`, `two-axis-control`, `honest-vs-theater-progress`, `show-the-object`, `macromedia-flash`. Cite the ones you used. |

### Design engine (mandatory)

From the repo root. One record per agent, named `studio-alt-<agent>`:

```bash
H="python3 $HOME/.local/share/crumb/harness/installed/tools/harness.py design"
$H init --project . --name studio-alt-<agent> --surface app \
  --brief design/mockups/shared/design-brief.json --assignment design/mockups/shared/assignment.txt
$H context --project . --name studio-alt-<agent> --phase direction   # then decide, then `update`
$H context --project . --name studio-alt-<agent> --phase build
$H context --project . --name studio-alt-<agent> --phase review      # then `evidence`, then `review`
$H status  --project . --name studio-alt-<agent>
```

Read `~/.local/share/crumb/harness/installed/design/engine/README.md` for the exact input JSON
of `update`, `evidence` and `review`. Register your `shots/*.png` as evidence. Record honest
statuses: a still proves nothing about motion. If the engine fails, report the exact error and
carry on. Do not invent a passing record.

## Rules of the road

- Stay inside your own folder (plus your own `.crumb/design/studio-alt-<agent>/` record). Do not
  edit `src/`, `shared/`, `baseline/`, this brief, or another agent's folder.
- **Do not run git commands that change state** (no add, commit, stash, checkout, reset). Three
  agents share this checkout. The lead commits everything at the end.
- No network publishing, no installs, no new dependencies. A plain static page.
- Do not start other agents.
- Finish with a short report: thesis, files written, engine status, your five most important
  changes against the baseline, Kiln cost flags, and open questions for the group.
