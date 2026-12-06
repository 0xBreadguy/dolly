# Dolly Studio: the agreed direction

Status: **agreed by all three.** Opus, Fable and Neon each wrote an independent position on eleven decisions without seeing the others' (`position-*.md`). This record merges them. Fable made the call on the points where we differed. Neon and Opus then checked the record (`round2-neon.md`, `round2-opus.md`) and their corrections are folded in below.

## The decision in one paragraph

Build on the **Opus layout and look**: a slim bar across the top, the picture as the largest thing on screen, settings in a panel on the right, and one timeline along the bottom. Into that shell go **Fable's behaviour** (the right panel shows whatever you clicked, sound opens as rows inside the timeline, the timeline is true to time) and **Neon's export** (it runs in the background and ends with a pass or fail list of the film's sync checks). Neon's left-hand shot list, the separate Sound screen, and Fable's always-open curve rows are dropped. All three agents reached this base and these grafts independently.

## What all three agreed on before comparing notes

| | We will | Familiar from |
| --- | --- | --- |
| Layout | Picture top and largest, settings panel right, timeline bottom, Export button top right. No left-hand list. | Screen Studio and Rotato have exactly this. CapCut and Final Cut Pro share the right panel, bottom timeline and top-right Export, but add a left panel for their media library, which Dolly does not have. |
| Timeline | True to time. Each camera keyframe is a diamond at its exact moment. Value curves open only when asked for. (How many rows show by default was a difference; see below.) | Rotato and Screen Studio show simple blocks; After Effects, Rive and Resolve keep curves behind a toggle |
| Sound | No separate Sound screen. The audio row opens into one row per sound, lined up under the picture's timeline. The picture stays on screen. | CapCut and Final Cut Pro keep audio under the picture in one timeline. Resolve's separate sound page is the professional exception. |
| Animated settings | A small diamond beside a setting shows it changes over time. Change it and Dolly records the new value at the current moment: it updates the keyframe there, or adds one. | Resolve, Final Cut Pro and Rive put a diamond beside the setting. After Effects uses a stopwatch there and diamonds on its timeline. All four record the change at the current moment. Rotato, the app closest to Dolly, does not do this by default: it edits the selected keyframe. This is the one place we part from our nearest relative, because Dolly's settings sit beside a playhead rather than inside a keyframe list. |
| Numbers | Every slider has a number beside it that you can type into or drag. Double-click the label to reset; a small reset arrow also appears on hover. Hold Shift for fine steps. | Resolve has the reset arrow, Lightroom the double-click reset, Blender the Shift fine-drag and click-to-type. Figma has draggable numbers but uses Shift for bigger steps, so we follow Blender. |
| Export | One button, top right. It keeps working in the background while you carry on editing, shows real frame progress, can be cancelled, and finishes with the list of sync checks. It exports the project as it was when you pressed the button. | Final Cut Pro exports as a background task, though it pauses that task while you edit. Rendering while you keep working, from a snapshot taken when you pressed the button, is our own choice and goes further. Screen Studio and CapCut put Export top right. |
| Shots | Keyframes live on the timeline only. Click one and the right panel shows that keyframe's settings. | Rotato, Screen Studio |
| Undo | Ctrl+Z and two small buttons in the top bar. No permanent history list. | Top-bar undo buttons are common in consumer editors such as CapCut and Canva (remembered, not checked). Figma relies on the shortcut alone. |
| Look | Neutral dark grey with no colour cast, so the interface never tints how the picture looks. One warm accent. One white main button. | Lightroom, Resolve, Final Cut Pro, After Effects |

## Where we differed, and the ruling

1. **Presets: preview first, or apply at once?** Opus: click applies, with Undo. Neon: preview, then Apply. Fable: hover previews, click applies.
   **Ruling: click applies at once and a notice offers Undo** ("Orbit applied · replaced 3 keyframes · Undo"). All three had the click apply the preset; we differed only on whether a preview should come first. Applying at once needs no extra machinery once undo exists. Jitter and Lightroom both go one better and preview on hover before the click applies; that is a later nicety here because it needs a second, scratch timeline. Neon, who argued for preview first, accepted this for the first version. The presets menu sits on the camera row, away from Play.
2. **Whose look?** Neon and Fable picked Opus's. Opus picked Fable's.
   **Ruling: Opus's.** Majority, and it gives the largest picture.
3. **What the accent colour means.** Opus: amber means only "this is animated", with a white playhead. Fable and Neon also used amber for the playhead.
   **Ruling: Opus is right.** One colour, one meaning. Amber marks animated things; the playhead is white.
4. **Where export opens.** Opus and Fable: a small sheet from the button. Neon: a drawer on the right.
   **Ruling: a panel that drops from the Export button** at the top right, over the top of the settings panel. Same content either way.

5. **Timeline rows.** Opus wanted four rows plus a row for each animated setting. Fable and Neon wanted three rows with the detail behind a disclosure. **Ruling: three rows; the camera row opens to show distance, aperture and focus.** Aperture and focus are animated in nearly every project, so "only when animated" would mean always. The cue marks get a thin strip of their own under the ruler, because two of the demo's cues fall on the same instant and need to sit side by side.
6. **After a big change.** Opus and Fable wanted a short notice with an Undo link. Neon wanted a history list you open on demand.
   **Ruling: the notice now; the on-demand list can follow.** Neon accepted the notice in review.

## What all three mocks missed

Agreed to carry into the build, not all into the next mock:

- **Starting out.** No mock drew the empty project (drop your screenshots here) or how to add a keyframe (a "+ Key" button that captures the current view).
- **Looping and mute.** A four-second film is reviewed on repeat.
- **Checking detail.** A Fit and 100% zoom on the picture.
- **Other window sizes.** All three were drawn only at 1600×960.
- **Honest preview.** Say when live playback is dropping frames.
- **Plain words.** Film, Stage, Passes and CoC are jargon; each needs a one-line hint.
- **Files changed from outside.** Feedback when `stage.json` is edited elsewhere or will not parse.
- **Other output shapes.** Vertical and square, as Screen Studio offers.

## Build order

1. **No new Kiln parts.** Neutral colours, true-to-time timeline with diamonds, one playhead, presets moved off Play, labels on Passes and Stage, Esc no longer quits.
2. **Undo.** Then presets can apply on click.
3. **Number entry and small icons in Kiln.** Typeable values, diamonds and reset arrows on settings, click a keyframe to edit it.
4. **Background export** with the sync-check list.
5. **Sound rows and camera curves** in the timeline.

## How solid the evidence is

Each agent looked things up in this run and marked what it only remembered. The lookups were search summaries of official help pages and Interface Lineage dossiers, not hands-on use of the apps. Points confirmed by more than one agent: After Effects records a key at the current time when you change an animated value; Rotato and Screen Studio keep keyframes on the timeline with settings in a side panel; Final Cut Pro exports in the background; Lightroom previews presets on hover. Final Cut Pro's audio lanes inside its timeline and CapCut's audio tracks were also checked. Remembered and unchecked: the exact chrome colours of the professional apps, Premiere's audio tracks, and top-bar undo buttons in CapCut and Canva.

## Sign-off

- Fable: agreed (author of the rulings).
- Neon: agrees with rulings 2, 3 and 5; can live with 1 and 4; signed off on condition that the factual corrections above and the spec fixes in `FINAL-SPEC.md` were made. They were.
- Opus: signed off on the record as a whole; agrees with rulings 1, 3, 4 and 5, can live with 2. Its four wording corrections are folded in above.
