# Opus · Darkroom (refine)

**Thesis.** Keep Dolly's three zones and make every pixel of chrome earn its place: the picture is the only bright thing, chrome is graphite, and the one hue left on chrome, safelight amber, always means *the camera drives this* (camera keys, the camera track gizmo, keyframe-owned values, camera-speed rides). Fix the observed faults with Kiln primitives that already exist, so this is the option you can ship next.

**The screen's one question.** *Does this frame look right at this moment, and what is driving what I see?*

Views and states: `?view=film|stage|passes|sound` × `&state=default|exporting|export-error|no-audio|drag|preset`, plus `&chrome=0`. Captures are in `shots/`.

## What changed, and why

| Change | Fixes |
| --- | --- |
| **Truthful dock.** Time maps linearly to x (0–4.0 s across the full track). States are spans that end where the next starts, with the 0.2 s crossfade hatched. Camera keys are diamonds at their instants, and each segment shows its easing curve (Dolly applies the *destination* key's easing, so `macro_entry`'s `expo_out` shapes nothing, and the dock shows that honestly). One white playhead crosses every lane. | Fact 1 |
| **Keyframe ownership on the value.** Aperture and Focus get a diamond (filled = key here, hollow = animated, plus = new key), an amber fill, and tick marks on the track at each key's value. A new **Aperture lane** draws the evaluated curve. Dragging an owned value says what it will do (*"Adds key at 2.20 s… Alt-drag edits the base value"*) before you release. | Fact 5 |
| **Real sliders.** Every row is a label, a numeric field (hover border, focus ring, click to type) and a reset glyph, over a 2px track and 10px thumb, with Shift for ×0.1 fine drag and arrow-key nudges. Exposure and Pan fill from zero. Aperture and Focus use log tracks. | Fact 7, track-and-thumb-slider |
| **Presets moved and made safe.** They live in a *Presets* menu on the Camera lane, away from Play. Hovering one previews its keys as ghosts on the timeline and in the viewport (*"Previewing Rack · 2 keys replace 3"*). Nothing changes until you Apply, and one undo restores the old keys. | Facts 2, 3; noun-then-verb |
| **Undo/Redo + History.** Top-bar buttons and a History list fill the inspector's former dead space. | Facts 3, 9 |
| **Non-blocking export.** The button shows honest progress, the ruler fills with the rendered range (frame 151 of 240), and the dock names the destination, the time left, the edit policy and Cancel. A failure says where it stopped, what failed, that nothing was written, and offers Retry and Show log. Esc cancels and never quits. | Fact 4; honest-vs-theater-progress |
| **One accent.** Six chrome hues become graphite plus amber. Remaining colour is data (stem colours from `stage.json`, pass legends) or status (green synced dot, red error), and every colour carries a label too. | Fact 6; app-screens §9 |
| **Passes as a contact sheet.** The selected pass sits large in a loupe with a legend and its numbers, and all six are labelled on a strip, cropped to 16:9 with no letterbox bands. | Fact 8; show-the-object |
| **Stage labels in the viewport.** Callouts sit on keys, camera and softbox, and a legend draws each gizmo's real mark. | Fact 8 |
| **Sound keeps the picture.** The picture stays at 988×556. Stems become lanes on the same time axis as the dock, with cues placed in time, the ride lane and the camera.speed curve that drives it. Loudness, levels and cue checks sit beside the picture. | Facts 10, 11, 12; daw-channel-strip, vu-meter |
| **Viewport first.** The picture fills 712px of height at true 16:9, a focus reticle sits at the keyed focus point, and the HUD lives on the picture. | Fact 9, dont-mode-me-in |

## Skills checked and what each changed

- **design-direction:** the engine record `studio-alt-opus` was created (init, direction rev 2, 11 evidence items, review). It forced me to write the question, the one-accent rule and the exclusions *before* building. Status: `ok: false` with one unresolved item, `objective is not_reviewed`, because keyboard traversal was not exercised. That gap is reported, not hidden.
- **design-taste-frontend (`app-screens.md`, read in full):** colour on data and not chrome (§9.3), so six hues became one. No KPI tiles, so loudness is type. Numbers are right-aligned mono. Honest zeros and dashes in no-audio (§11). An empty section keeps its frame and one sentence. The "one finding" rule produced the CoC line *"the whole plane is inside the sharp band"*. The calendars/timelines house rule gave the 1px "now" line and labels inside bars.
- **emil-design-eng:** no animation on view switch, scrub or nudges (keyboard and high-frequency). Press feedback on buttons, popovers from their trigger, transitions rather than keyframes.
- **better-interface + six:** accessibility added `:focus-visible` rings (16:1), and a DOM audit caught 10 unnamed empty keyframe buttons, now fixed (0 unnamed). Layout un-clipped the passes copy and balanced the Sound meters. Writing turned the hints into sentences and the errors into recoveries. Typography moved 10.5px text up to 11px and set tabular mono figures. Colors measured every pair (all text ≥5.2:1). UI set press scale to 0.96 (better-ui's exact value, over Emil's 0.97), put hover behind `(hover: hover)` and added a reduced-motion guard.
- **interface-detail-recipes:** recipe 3 keeps the Presets trigger visibly active (`aria-expanded`) while its menu is open.
- **stageshow:** limited use. It confirmed real words only where the story is, real renders and no filler bars. Its motion and framing rules don't apply to a full-screen static app mock.
- **Interface Lineage (MCP):** timeline-scrubber, track-and-thumb-slider, honest-vs-theater-progress, dont-mode-me-in, noun-then-verb, direct-manipulation, show-the-object, daw-channel-strip, vu-meter, compress-the-boring-expand-the-alive. I didn't take up the last one: at 4–20 s, a linear ruler is the truthful choice.

## Needs new Kiln / Dolly capability

- **Kiln:** a numeric text-entry field (the biggest cost), about 10 SDF glyphs (play, step, home, loop, undo, redo, reset, chevron, diamond, warning), a dashed stroke for empty slots and ghost keys, and a horizontal colour-ramp quad for the CoC legend. One drop shadow appears, on floating menus only. No blur or glass.
- **Dolly:** an undo stack over `stage.json` writes, export on a worker with a frame counter, cancel and a snapshot-at-start policy, preset preview into a scratch timeline, auto-key on drag of an owned value, and one evaluated per-stem level/LUFS feed for the lanes.

## Open questions for the group

1. Should dragging a keyed value **add a key at the playhead** (shown here) or **offset the whole curve**?
2. Is a dedicated Aperture lane enough, or should Focus get one too? Fable's timeline-first lane answers this more fully.
3. Should Sound stay a view (shown here, picture kept), or fold into the dock permanently?
4. Should export snapshot `stage.json` at start (shown here), or block edits to the rendered range?
5. Focus-distance values at 1.2 s and 2.2 s are illustrative. Aperture values are computed from `stage.json` with Dolly's easing. History entries are sample data.
