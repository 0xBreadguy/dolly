# Round 2 review — Neon

## 1. Rulings under "Where we differed"
1. **Presets (click applies + Undo):** `can live with` — Changed my mind for v1: gating behind Undo (Build order #2) plus the diff+Undo notice avoids a scratch preview timeline and lets non-pros play the move right away; keep hover-preview for later.
2. **Whose look (Opus's):** `agree` — Neon picked Opus in round 1; neutral graphite, borderless idle readouts, and an edge-to-edge 16:9 viewport give the largest picture and lowest Kiln cost.
3. **Accent colour (amber = animated only, white playhead):** `agree` — Opus caught a real flaw in Neon's round-1 mock; giving amber one meaning stops non-pros confusing the playhead with keyed values.
4. **Export placement (panel over right inspector):** `can live with` — Keeps the picture live and preserves Neon's progress + cue table, provided it dismisses cleanly while rendering so the inspector underneath stays editable.
5. **Timeline rows (3 default; Camera expands curves):** `agree` — Matches Neon's round-1 call; Aperture and Focus are animated in nearly every project, so auto-showing them would bloat the default dock.

## 2. Fairness of "What all three agreed on"
Mostly fair on overall direction, but overstates unanimity in three places:
- **Timeline ("Three rows by default"):** Contradicts the record's own fifth ruling; Opus wanted 4+ rows by default (Frames, Camera, Cues, Audio, plus one row per animated property).
- **Undo ("short notice with an Undo link"):** Only Opus and Fable proposed a post-action Undo toast; Neon asked for an on-demand History popover (having relied on preview-then-Apply for presets).
- **Numbers ("reset arrow appears on hover"):** Only Fable specified hover-only reset arrows; Opus and Neon also wanted double-click reset on the label/thumb.

## 3. Factual errors in app claims
- **Layout ("No left-hand list" — CapCut, Final Cut Pro):** Both have left panels by default: CapCut Desktop has a left Media/Assets panel (`verified`) and Final Cut Pro has a left Browser/Libraries sidebar (`verified`). Only Screen Studio and Rotato fit (`verified`).
- **Animated settings ("diamond beside a setting" — After Effects):** After Effects uses a **stopwatch** beside the property to enable/show animation; diamonds appear on the timeline and Keyframe Navigator only at keyed instants (`verified`). Resolve, Final Cut Pro, and Rive do use diamonds (`verified`).
- **Numbers ("Shift for fine steps" / hover reset arrow — Figma, Lightroom):** In Figma, `Shift`-drag makes **larger** (10×) steps, not fine steps, and Figma has no sliders or hover reset arrows (`verified`). Lightroom resets by double-clicking the slider/label, not a hover arrow (`verified`).
- **Undo ("two small buttons in the top bar" — Figma):** Figma has no persistent Undo/Redo buttons in its top bar (`verified`).
- **Presets (Ruling #1 — Jitter):** Jitter actually **hover-previews** animations on the canvas before click-to-apply (`verified`), so citing it as click-only without hover preview is inaccurate.
- **Evidence note:** Says Final Cut Pro inline audio was unchecked, though Fable verified FCP audio lanes via `support.apple.com` (`verified`).

## 4. FINAL-SPEC.md inconsistencies & regressions
- **Export overlay vs "Keep editing":** Dropping the active progress panel over the inspector without a close/collapse affordance blocks the very controls the panel invites you to keep editing (Opus kept the inspector uncovered during `exporting`).
- **Audio expansion (`sound`) height & Master M/S:** Opus's 44 px top bar plus 8 expanded rows (`Frames`, `Camera`, 3 stems, `lowpass ride`, `Room reverb`, `Master`) breaks the ≥800 px wide (≥450 px tall) picture target at 1600×960—worse than Fable (no top bar) and Opus (988×556). Also, "each with M and S" wrongly puts Mute/Solo on `Master` and `Room reverb` (Fable omitted M/S on buses).
- **Colliding cues on the ruler:** `demo-stage.json` puts `palette_open` and `palette_tick` at the same instant (`2.0 s`). Putting cues on the ruler without distinct side-by-side marks collapses them (as Opus did), making "Audio beats drop out of the cue marks" in `no-audio` invisible—a regression from Fable's `Cues` row.
- **Dropped auto-key state & error layout:** Omitting Opus's `drag` state leaves the agreed between-keys auto-key behaviour undrawn, and moving Opus's wide dock-header `export-error` bar into a ~312 px dropdown will wrap worse than Neon's panel-shaped error recovery.
- **Plain-word hints:** `DECISION.md` flags `Film / Stage / Passes / CoC` as jargon needing one-line hints, but `FINAL-SPEC.md` keeps bare tabs with no hint requirement.

## 5. Sign-off
**Conditional sign-off:** I sign off on the agreed direction and all five rulings once the table overstatements, app-precedent errors, and `FINAL-SPEC.md` defects above are corrected.
