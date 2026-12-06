# Fable · Cutting room (timeline-first)

**Thesis.** Time is the spine. One truthful multi-lane timeline (frames, dolly move, aperture, focus, cues, sound) with a single playhead through every lane. The inspector follows whatever you selected, and sound lives in the timeline against the picture instead of in a mode that hides it.

**The screen's one question.** *What does the film look and sound like at this instant, and what makes it so?*

Views and states: `index.html?view=film|stage|passes|sound&state=default|keyframe|preset|exporting|no-audio&chrome=0`. Captures are in `shots/` (re-run `./shoot.sh`). Everything drawn in the timeline is computed in the page from `stage.json` with Dolly's own maths (destination-key easing, focus distance from the plane UV, the camera-speed follower for the lowpass ride). Waveforms and loudness come from a real `dolly bounce --stems` of the demo project (`data.js`).

## What changed, and why

| Change | Baseline fact it answers |
| --- | --- |
| **No top bar.** Identity, sync status and undo move to the head of the inspector. The viewport gets the height back and shows the film as a 16:9 gate, so framing is judged at the delivered aspect. | Viewport cropped by window shape; 48px bar holding five things |
| **Lanes that are true to time.** Frames are spans with the crossfade drawn as a wedge of its real length. The Dolly lane draws camera distance as the eased curve, with diamonds at the key instants and the easing named on the segment it shapes. Aperture and Focus each get a lane. | Keyframe and state widths were clamped; `hero_pullback` did not sit at 4.0 s |
| **One playhead through every lane**, with the timecode riding on it. The transport strip repeats the numbers the lanes cross at that instant (85 mm, f/2.4, 2.18 m, −16.0 LUFS). | Playhead only existed on the ruler row |
| **Selection-following inspector.** Click a key: the inspector leads with that keyframe (time, arrives-with easing, camera, look-at, roll, focus point as typeable fields) and the lens rows it owns turn amber. Click a stem: it leads with the stem in signal order. Nothing selected: Lens, Display surface, Film. | A keyed value looked identical to a global one |
| **Sound lanes instead of a Sound mode.** "Sound lanes" expands the mix lane into stems on the same x-scale as the picture lanes. The picture stays, levels and R128 numbers sit beside it, and the lowpass ride is drawn under the stem it drives. | Sound hid the picture and ran a second timeline on another scale |
| **Moves (presets) preview before they commit.** They live on the lane they rewrite, away from Play. Picking one draws its curve as a ghost over the current one and says so on the picture; Enter applies, Esc keeps, and History shows it can be undone. | A preset click silently overwrote keyframes, next to Play |
| **Export is a place, not a freeze.** Output settings sit above the button. While rendering: frame counter in the footer, the ruler fills to the rendered frame, the transport says what is happening and how to cancel, Look is locked with the reason stated. | Export blocked the UI; Esc quit the app |
| **Neutral chrome, one accent.** Greys carry no hue, so the UI does not tint the judgement of the picture. Amber means playhead, selection, or "a keyframe owns this". Stem colours stay on waveforms. The primary action is a white button. | Six accent hues on chrome |
| **Sliders with a second channel.** Every row is label, track, value field. The field is typeable and shows focus (see the Aperture row in `keyframe`). | No exact entry, no hover or focus state |
| **Passes as one large pass plus a contact strip**, with a sentence on what the pass shows and a labelled legend. **Stage** gets a labelled legend of its gizmos. | Six unlabelled letterboxed tiles; unlabelled gizmos |
| **No soundtrack keeps the frame.** The mix lane stays, dashed, with one sentence, one action and the CLI equivalent. Audio beats drop out of the cue lane and the export summary says two cues. | Sound-empty state replaced the whole view |

## Skills checked and what each changed

- **design-direction (engine):** record `studio-alt-fable`. The question, the one-accent rule and the exclusion list were written before any markup, and the build was held to them. Evidence and review are registered; see the record for status.
- **design-taste-frontend, `references/app-screens.md`:** colour on data and not chrome; one question per screen; neutral darks with no navy; sentence-case labels; tabular mono figures; honest empty state that keeps its frame; no KPI tiles except the three R128 numbers, which are the answer in Sound.
- **emil-design-eng:** the product spec in the record says no animation on scrub, view keys or nudges, and press feedback only on pointer buttons. The mock itself has no motion at all.
- **better-interface:** used as the checklist for the audit. Triggers checked: accessible names (one unnamed switch found and fixed), visible focus rule, contrast (lowest measured pair 5.17:1), colour-only meaning (every amber value also carries a diamond; every legend colour a label), destructive action without undo (Moves previews and History exists).
- **interface-detail-recipes:** recipe 3, the Moves trigger stays visibly active from `aria-expanded` while its menu is open.
- **juice:** one generation from a generic brief, kept as a taste reference in `../juice/`. Borrowed: neutral graphite chrome and the track-plus-value-field row. Not borrowed: its invented facts and its 90px preset card row.
- **Interface Lineage:** `timeline-scrubber` (preview the destination before committing), `track-and-thumb-slider` (exact values need a second channel), `dont-mode-me-in` (Sound stops being a mode), `daw-channel-strip` (stem inspector in signal order), `compress-the-boring-expand-the-alive` (read, not applied: cue sync is verified in milliseconds, so the ruler stays one-to-one).
- **Sibling projects:** the Velvet lesson in shared coding memory (pre-baked glyph atlas, headless pixel-exact screenshots, Clay guardrails) is why this uses only the three atlas faces and why every control keeps a semantic id for the headless driver.

## Needs new Kiln or Dolly capability

- **Kiln:** a text input widget (value fields); a small SDF glyph set (play, step, home, diamond, chevron, undo, redo); polyline and dashed strokes for lane curves; one shadow, on the floating Moves menu only. No blur, glass or gradients.
- **Dolly:** an undo stack over `stage.json` edits; export off the UI thread with frame progress and cancel; a preview timeline for Moves; the camera-speed follower evaluated per frame for the ride lane (the maths exists in `audio/modulation.zig`).

## Honest limits

- The History rows are sample data. Nothing else on screen is invented.
- This spends the most vertical space on time: the timeline is about 250px in Film and about 450px with sound lanes open, so the picture is 1114×627 in Film and smaller in Sound.
- Three lanes of curves is a lot of drawing for Kiln. It is the most expensive of the three directions to build.
- The Moves menu covers the view tabs while it is open.
- Checked by script: names, contrast, frame overflow, focus rule, and that tabs, number keys and the Moves trigger navigate (`checks/audit.json`). Not checked: real Tab traversal with a screen reader, and anything that needs the Zig build.

## Open questions for the group

1. Is a 250px timeline worth it for a 4 s film, or should lens lanes collapse until a key is selected?
2. Should Sound lanes be a toggle (shown here) or always open at a short height?
3. Does dragging a keyed value edit the key at the playhead, or add one?
4. Lock Look during export (shown here), or snapshot `stage.json` at start and keep editing?
