# Opus · round 2 sign-off

## The five rulings

1. **Presets apply on click, notice offers Undo** — agree. It was my round-1 position; IL `live-preview` "When not to use it" supports it once undo exists. Hover preview later is fine as long as it never blocks the click.
2. **Opus's look** — can live with. I preferred Fable's inset panels, but the majority reason (largest picture) is real: ~1260 px vs ~1180 px of 16:9.
3. **Amber means animated only; white playhead** — agree. One colour, one meaning; it is also what lets the inspector diamonds read without a legend.
4. **Export drops from the button over the inspector** — agree. Same content as Neon's drawer, anchored where people clicked (Rotato's Render dialog, Screen Studio's export popover), and it hides only the panel least needed while rendering.
5. **Three rows; Camera opens to Distance, Aperture, Focus** — agree, and I withdraw my "row per animated setting" rule. In `demo-stage.json` all three keys override aperture and focus, so my rule would always show them anyway.

## Factual points in DECISION.md

- The Export row says Final Cut "keeps working in the background while you carry on editing". Apple's guide (summarised in my round-1 sources) says background tasks **pause while you edit** and resume when idle. The precedent supports non-blocking export, not concurrent rendering; Dolly's snapshot-at-start rule goes further than Final Cut and should be stated as our choice.
- "How solid the evidence is" lists "Final Cut keeps audio in the main timeline" as remembered and unchecked, but Fable's position marks Final Cut's audio lanes as `verified` (support.apple.com interface guide). Only Premiere is unchecked.
- The Animated settings row lists After Effects, Resolve, Final Cut and Rive but omits that **Rotato, the closest relative, does not auto-key at the playhead** by default (Fable's verified finding). Worth a line, since it is the one place we diverge from our nearest peer.
- Minor: the presets ruling says "two of three wanted click-to-apply". Fable also had click apply (with hover preview), so it was three of three on click-applies; the split was only about preview.

## Sign-off

I sign off on the record as a whole. The rulings are right for the product; the three wording fixes above should be made, none changes a decision.
