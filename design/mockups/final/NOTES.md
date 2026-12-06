# Dolly Studio · the agreed mock

Built to `consensus/FINAL-SPEC.md` from `consensus/DECISION.md`. Static, 1600×960, no network. Open `index.html?view=film&state=default` (the switcher at top left lists every state; `&chrome=0` hides it). Captures are in `shots/`: `film-<state>.png` for all eleven states, plus `stage-default.png` and `passes-default.png`.

## What came from where

- **Opus mock (base):** tokens, type, top bar, viewport and HUD, slider rows (number entry, reset on hover, key ticks on the track), transport, Stage callouts and legend, Passes contact sheet, the export failure wording. Removed: the Sound view, the History list, the Aperture lane, the Apply/Cancel preset preview, the camera-lane easing glyphs.
- **Fable mock:** `evalAt`, `speedAt` and `bakeRide` (copied as-is, they mirror `timeline.zig` and `modulation.zig`), the keyframe inspector section, the stem inspector section in signal order, the stem rows with the lowpass ride drawn under Pull, the no-audio lane, the crossfade wedge drawn at its real 0.2 s length. `data.js` is copied unchanged into `final/`.
- **Neon mock:** the export content (destination, format line, three stages, the per-cue pass/fail table with deltas and tolerance, the loudness line, Reveal file) and the preset summary wording, which became the notice text.

## Fixes against the first Opus mock

- Bottom row clear of the 960 px edge: the dock height is worked out from the rows it shows, plus 9 px of padding.
- No labels on any waveform. Cue marks sit on the ruler (flag = marker, two bars = picture cut, dot = sound beat), under the second labels and beside the tick.
- Curve-row value labels sit to the side of their diamond, never on it, and above or below the curve depending on which side has room.
- The camera row names each easing as text on the segment it shapes. No curve glyphs.
- Focus distance comes from `evalAt` everywhere: 2.18 m at 2.2 s, 1.58 m at 2.0 s, 1.25 m at 1.2 s. Aperture is f/2.4 at 2.2 s.
- Ruler labels now sit beside their tick, so the playhead head never covers a second label.

## Sample data (the only values not computed from `shared/demo-stage.json`, `src/project/stage.zig` or `data.js`)

- Export progress: frame 151 of 240, 63 %, "about 41 s left".
- Cue deltas after export: 0.0, +3.1 and −4.2 ms (Neon's numbers).
- The clock time "14:31" in the export line.
- Also not real: the undo tooltip "vignette 22% to 28%" (there is no history yet), the error text "ffmpeg exited with code 1", and the picture in `preset-applied`, which is still the Macro render because no Orbit render exists. Every number in that state (f/1.9, 1.02 m, the reticle position, the key names) is computed from the Orbit keys.

## Could not do, or chose differently

- **Master stem row has no M/S.** The spec says every sound row gets M and S. Solo on the master bus means nothing, and mute is already the master mute in the transport. Ticks, Pull, Room tone and Room reverb have both.
- **Inspector folds sections to fit.** With a key selected, Display surface and Film fold to their headers. When sound is open, all three look sections fold (the spec asks for that). The Opus row height does not leave room for more.
- **The Audio header row in `sound` is empty.** Its waveform moves down to the Master row, so the header holds only the label, loudness and chevron.
- **Preset glyphs are distance over time on one shared scale.** That is honest, but Rack and Tilt draw as nearly flat lines. A top-down camera path might read better.
- **Semantic ids:** controls carry stable `id`s and accessible names, as the Opus mock did. They do not carry the `data-sem` attribute the shared audit counts, so the audit reports 0.
- Shared audit, all 13 states: 0 unnamed controls, 0 contrast failures (lowest 4.9:1), no text under 11 px, a `:focus-visible` rule present. The only flag is the passes thumbnail `img.cropped`, which its tile clips (the Opus mock has the same flag).
- I have looked at stills only. Hover, focus rings in use, and motion have not been seen.

## Kiln and Dolly capabilities this needs

- Kiln: a text input for typeable values and the keyframe fields (the largest new piece); about 12 SDF glyphs (transport, undo/redo, loop, speaker, reset, chevron, diamond, warning); dashed outline for the empty audio lane; a floating layer anchored to a button (Presets menu, Export panel).
- Dolly: an undo stack over `stage.json` (needed before presets can apply on click); background export with frame progress, cancel and a snapshot of the project at start; cue verification results passed back to the UI; per-stem peak data and live levels for the sound rows; jumping to the previous or next keyframe.
