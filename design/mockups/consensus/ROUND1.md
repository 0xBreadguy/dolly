# Consensus round 1: independent positions

Three agents (Opus, Fable, Neon) each mocked a direction for the Dolly Studio UI. The owner now wants **one agreed direction**. They have no background in film or media tools and can only judge the result by how it looks, so they have asked us to lean on **what popular, well-regarded applications already do** and to agree among ourselves. Fable has the final say after hearing all three positions.

This round is independent. Write your own position before you see anyone else's.

## Read first

- `design/mockups/BRIEF.md`: the product, the baseline facts, Kiln's limits.
- All three mocks and their notes: `design/mockups/{opus,fable,neon}/index.html` and `NOTES.md`. Open each in the states its notes list (`?view=...&state=...&chrome=0`), at 1600x960. Look at the rendered pages, not only the source.
- `design/mockups/baseline/*.jpg`: what ships today.
- **Do not open `design/mockups/compare/index.html` until your position is written.** It contains the coordinator's current lean and you should not be anchored by it.

## What Dolly is, for choosing precedents

A native desktop tool where one person turns two or three UI screenshots into a 4 to 20 second product film: a virtual camera moves over a screen-like plane with depth of field, a handful of camera keyframes, a small look panel (lens, display surface, film), a generated soundtrack of a few stems, and a 4K export whose cues are verified. It is closer to a product-shot or motion tool than to a long-form editor. Films are short, keyframes are few (often three), and the user is usually not a film professional.

Pick precedents accordingly. Candidates worth checking, among others: DaVinci Resolve, Final Cut Pro, Premiere Pro, After Effects, CapCut, Screen Studio, Rotato, Jitter, Rive, Cavalry, Blender, Figma, Logic Pro, Ableton Live, Lightroom. Say which ones genuinely match this product's scale and user, and which are overkill.

## Decisions to take a position on

For each one: your position in one or two sentences, the precedent (which apps do it this way, and which notably do not), and your confidence (high, medium, low).

1. **Layout.** Where do the viewer, the inspector and the timeline go? Top bar or none? Is there a left rail?
2. **Timeline depth.** Which lanes are visible by default for a 4 to 20 second film with about three keyframes? Keys only (a dope sheet), or value curves (a graph editor)? Always, or on demand?
3. **Sound.** A separate view or page, or lanes inside the one timeline? How big should the picture stay while mixing?
4. **Camera presets.** Where do they live, and what is the convention for previewing and applying a preset that replaces existing keyframes?
5. **Changing an animated value.** When a slider's value is owned by keyframes and the user drags it: add a key at the playhead, edit the nearest or selected key, or offset the whole curve? What do popular tools do, and how do they show that a value is animated?
6. **Numeric controls.** Slider plus field, scrubbable number, or both? Reset and fine-adjust conventions.
7. **Export.** Where does it live (button, dialog, page, queue)? What is shown while it runs? Can the user keep editing? Where should Dolly's cue verification results appear?
8. **Shots as objects.** Should camera keyframes also appear as cards or a list (Neon's shot list), or only on the timeline?
9. **The look.** Chrome colour, the accent and what it means, type, density, radius. The owner will judge this by eye, so say which of the three mocks looks most like a tool people already trust, and why.
10. **Undo and history.** Buttons, a history list, or only the shortcut?
11. Anything important that all three mocks got wrong or left out.

## Rules for the evidence

- Name real applications and describe what they actually do. **Mark every precedent as `verified` (you looked it up in this run: say where) or `recalled` (from memory).** Do not present recalled detail as verified. If you are unsure how an app behaves, say so.
- Interface Lineage is the first source for interface history when its tools are available to you (`interface-lineage` MCP: `search`, then `fetch`). Web search and official documentation are fine for current app behaviour.
- Convention is a reason, not a verdict. Where Dolly's small scale or non-professional user should override a professional convention, say that and why.
- Weigh cost: Kiln has no text input, icon set, blur, shadows or gradients yet (see the brief). A convention that needs a new Kiln primitive is still allowed, but call the cost.
- Be willing to argue against your own mock. The goal is the right answer, not a win.

## Deliverable

One file: `design/mockups/consensus/position-<opus|neon>.md`, at most about 120 lines.

1. A table: decision, your position, precedent with `verified` or `recalled`, confidence.
2. **The three things you would fight for**, and **the three things from your own mock you would drop**.
3. One paragraph: which mock should be the base, and what gets grafted from the other two.
4. Sources you actually opened in this run.

Do not edit any mock, do not touch files outside your position file, make no git changes, and do not start other agents. End your reply with a five-line summary of your position.
