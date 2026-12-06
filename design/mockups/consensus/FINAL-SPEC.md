# Spec: the agreed mock (`design/mockups/final/`)

One static HTML mock that shows the direction recorded in `DECISION.md`. Same rules as round one (`design/mockups/BRIEF.md`): exactly 1600x960, no network, shared fonts and renders from `../shared/`, real project values, `&chrome=0` hides any dev switcher.

## Start from

Copy `design/mockups/opus/index.html` to `design/mockups/final/index.html` and change it. Keep Opus's tokens, type, slider rows, top bar, viewer and dock structure. Do not edit anything under `opus/`, `fable/` or `neon/`.

Borrow, by reading the source:
- From `fable/index.html`: the timeline maths (`evalAt`, `speedAt`, `bakeRide`, the `X(t)` mapping), the keyframe inspector section, the stem inspector section, the stem lanes and the honest no-audio lane, the crossfade wedge of true length.
- From `fable/data.js`: the real stem peaks and loudness numbers (load it with a relative script tag or copy it to `final/data.js`).
- From `neon/index.html`: the export content (destination, format line, stages, cue verification rows, verified state) and the preset diff wording.

## The screen

- **Top bar.** Left: `DOLLY / demo-stage` and sync status. Centre: what the viewer shows, `Film 1 · Stage 2 · Passes 3`. Sound is no longer a view. Right: undo, redo, then the white `Export 4K` button.
- **Viewer.** As Opus. Keep the 16:9 picture as large as the layout allows. HUD line on the picture. Add a small `Fit · 100%` control in the HUD.
- **Transport.** As Opus, with a visible loop toggle and a master mute.
- **Inspector (right, about 312px).** Nothing selected: Lens & focus, Display surface, Film. **No History list.** A key selected: a Keyframe section leads (name, time, arrives-with easing, camera x y z, look-at, roll, focus point, Duplicate, Delete), then the rest. A stem selected: a Stem section leads in signal order (source, highpass, lowpass, room send, pan, gain), then Camera ride, then Master; the look sections collapse to their headers.
- **Animated settings.** A diamond beside the label: filled amber when the playhead is on a key, hollow amber when animated elsewhere, none when static. Keyed rows get `‹ ◆ ›` jump-to-key arrows. Amber is used for nothing else.
- **Timeline (about 190px by default).** Ruler with the three cue marks on it. Three rows: **Frames** (two spans, crossfade wedge of true 0.2 s width), **Camera** (three diamonds at 0.0, 2.0 and 4.0 s, easing named on the segment it shapes; row header holds a `Presets` menu, a `+ Key` button and a disclosure chevron), **Audio** (the mix waveform; row header shows `-16.0 LUFS`, `3 stems` and a disclosure chevron). **One white playhead through every row.**
- **Camera row opened.** Three extra rows appear under it: Distance, Aperture, Focus, each a real curve computed from `stage.json` with the key values labelled. Focus distance at 2.2 s is 2.18 m (the Opus mock's 0.52 m was a placeholder; use the computed value everywhere).
- **Audio row opened (key 4).** Rows for Ticks, Pull (with its lowpass ride drawn beneath), Room tone, Room reverb and Master, on the same time axis as the rows above, each with M and S. The viewer gives up height but the picture stays at least half the window wide, with levels at the playhead and the three loudness numbers beside it.
- **Presets.** The menu on the Camera row lists Macro, Orbit, Rack, Tilt with a small curve, key count and one line each. **Clicking one applies it at once.** A notice appears on the picture: `Orbit applied · replaced 3 keyframes, frames and audio kept · Undo`. No Apply or Cancel buttons, no ghost preview.
- **Export.** `Export 4K` opens a panel that drops from the button over the top of the inspector: destination `out/film-4k.mp4`, a format line (3840x2160, 60 fps, H.264, AAC), and a `Render` button. While rendering: the button shows progress, the panel shows `frame 151 of 240`, the stage list (render, mux audio, verify cues), `Cancel`, and the line `Exporting the project as it was at 14:31. Keep editing.` The ruler fills to the rendered frame. When done: the cue list with pass or fail per cue and its delta, the loudness line, `Reveal file`. Keep Opus's failure state.
- **No soundtrack.** The Audio row stays, dashed, with one sentence and `Add scored preset`. Audio beats drop out of the cue marks.

## States to draw

`?view=film|stage|passes` and `&state=`:

| state | shows |
| --- | --- |
| `default` | nothing selected, three rows |
| `key` | `palette_rack` selected at 2.0 s, Keyframe section leading, Aperture and Focus diamonds filled |
| `curves` | Camera row opened |
| `sound` | Audio row opened, Pull stem selected |
| `presets` | the Presets menu open |
| `preset-applied` | Orbit applied, Undo notice on the picture |
| `export-open` | the panel before rendering |
| `exporting` | mid-render |
| `export-done` | cue list, all passed |
| `export-error` | Opus's failure state inside the panel |
| `no-audio` | no soundtrack |

Capture `film` in every state, plus `stage-default` and `passes-default`, into `final/shots/<view>-<state>.png` at 1600x960 with:

```
chromium --headless --hide-scrollbars --window-size=1600,960 --virtual-time-budget=3000 --screenshot=shots/<view>-<state>.png "file://$PWD/index.html?view=<view>&state=<state>&chrome=0"
```

## Quality bar

- Open every capture and fix what you see: overlaps, clipped text, anything cut off at the 960px edge, labels drawn over waveforms.
- Every control has an accessible name. A `:focus-visible` rule exists. No text under 11px. Text contrast at least 4.5:1, including on hover and selected backgrounds.
- Sample data is allowed only for: export frame count and time, cue deltas, the clock time in the export line. List them in the notes. Everything else is computed from `../shared/demo-stage.json` or `fable/data.js`.
- Sentence-case labels. Plain words in notices.
- No new colours on chrome beyond Opus's graphite, amber, the white button, and status green and red.

## Deliverables

`final/index.html`, `final/shots/*.png`, and `final/NOTES.md` (short: what was taken from each mock, what is sample data, what you could not make work, Kiln and Dolly capabilities this needs).

## Addendum after Neon's review (`round2-neon.md`)

These override the text above where they differ.

1. **Export panel must not trap the inspector.** The panel has a close control and closes on Esc or a click outside. While rendering with the panel closed, progress stays in the Export button and the ruler fill. Add a state `exporting-min` that shows this: panel closed, inspector fully usable.
2. **Failure state.** Draw `export-error` in the panel's own shape (Neon's): what failed and at which frame, that nothing was written, `Retry` and `Show log`. Do not squeeze Opus's wide status bar into the panel.
3. **Cue marks.** A thin strip directly under the ruler, not on the ruler itself. `palette_open` and `palette_tick` share 2.0 s, so draw them side by side with their own marks and labels, as Fable's cue lane does. In `no-audio` the audio beat is absent from this strip.
4. **Sound rows.** No M and S on Room reverb or Master; those are buses. Keep stem rows compact (about 40px) so that with the Audio row opened the picture is still at least 800px wide.
5. **Draw the between-keys edit.** Add a state `drag`: the playhead between keys at 2.2 s, Aperture mid-drag, the row saying `Adds a keyframe at 2.20 s` before release, and a new hollow diamond ghosted on the Camera row.
6. **Plain words.** Each view tab carries a one-line hint, shown in the viewer's HUD line: Film, "the finished picture"; Stage, "where the camera is"; Passes, "how the picture is built". The Passes legend spells out circle of confusion as "how blurred each point is".
