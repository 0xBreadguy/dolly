# Fable · round 1 position

Written before reading the Opus and Neon positions. `verified` means looked up in this run (source listed at the end); `recalled` means from memory.

Scale check first. Dolly makes 4 to 20 second films with about three keyframes for someone who is not a film professional. The closest relatives are **Rotato, Screen Studio and Jitter** (product-shot and motion tools), then **Final Cut Pro, CapCut and Lightroom** (approachable, single-window). **Resolve, Premiere and After Effects** set the keyframe conventions people already know, but their page-per-task structure and graph editors are sized for work a hundred times longer.

| # | Decision | Position | Precedent | Conf. |
| --- | --- | --- | --- | --- |
| 1 | Layout | Viewer top centre, inspector right, timeline full width along the bottom. A thin top bar: project left, what the viewer shows in the middle, Export top right. No left rail. | Final Cut Pro's areas are browser, viewer, timeline, sidebar, inspector (`verified`). Jitter: top toolbar holds export, layer list left, timeline bottom (`verified`). Export or Share at top right in CapCut, Final Cut, Figma (`recalled`). | High |
| 2 | Timeline depth | Keys on lanes by default (states, camera, audio). Value curves open on demand under the camera lane. | After Effects shows layer bars and keys by default with the Graph Editor as a toggle (`recalled`). Resolve has a keyframe track with a curve editor you open (`verified`, partly). Rotato and Screen Studio show blocks and keys, no curves (`verified` for blocks). | Medium-high |
| 3 | Sound | Audio lives in the one timeline: one mix row by default, expandable into stems. Selecting a stem puts its controls in the inspector. The viewer never gives up the picture to sound. | Final Cut sorts audio into lanes inside the timeline (`verified`). CapCut and Premiere keep audio tracks under the picture tracks (`recalled`). Resolve's separate Fairlight page is the professional exception (`recalled`). | High |
| 4 | Camera presets | They belong with the camera, away from Play. Hover previews, click applies, undo takes it back. No Apply and Cancel pair once undo exists. | Lightroom previews a preset on the photo as you hover (`verified`). Jitter presets apply in one click and are then customised (`verified`). Interface Lineage, Live Preview: "Where the commit is easy to reverse, change the thing itself" (`verified`). | Medium-high |
| 5 | Changing an animated value | A diamond beside the value shows it is animated and lights up when the playhead sits on a key. Changing the value writes a key at the playhead: it edits the key if one is there, otherwise adds one. The playhead snaps to keys so most edits land on an existing key. | After Effects: with the stopwatch on, changing a value "sets or changes a keyframe for the property at the current time" (`verified`). Resolve: diamond beside each parameter, orange on a key; once keyed, changing the value elsewhere creates a key (`verified`). Rotato, the closest relative, differs: edits go to the selected keyframe, changes with none selected are a temporary preview, and playhead auto-keying is an opt-in setting (`verified`). | Medium |
| 6 | Numeric controls | Slider with a number beside it that can be typed or dragged. A small reset arrow appears on hover. Shift for fine steps. | Resolve resets with an arrow beside the control's name (`verified`). Draggable numbers in After Effects, Figma, Blender (`recalled`). | High |
| 7 | Export | One button, top right. It opens a small sheet (where, what format), then runs in the background with progress in the button. Editing continues; the export uses the project as it was when it started. Cue checks appear in the same sheet when it finishes, and stay reachable from the button. | Final Cut: sharing runs as a background task with a progress window and "you can continue to work" (`verified`). Screen Studio: choose format and quality, then "Export to file" (`verified`). Premiere and Resolve use a whole export page or queue, which is heavy for one output (`recalled`). | Medium-high |
| 8 | Shots as objects | Timeline only. Selecting a key shows its fields in the inspector. Add a list when films routinely have more keys than fit comfortably. | Rotato edits the selected keyframe (`verified`). Jitter's left list is for many layers, which Dolly does not have (`verified` for the list). | Medium-high |
| 9 | The look | Neutral dark grey chrome with no hue, the picture as the only colour, one warm accent for the playhead and keyed things, one white primary button. Opus's mock looks most like tools people already trust. | Resolve, Final Cut, Premiere and After Effects all use neutral dark grey so the UI does not bias colour judgement (`recalled`). Resolve's keyframe diamonds turn orange (`verified`). | High |
| 10 | Undo | Shortcut plus two small buttons in the top bar, and a brief "Applied Orbit · Undo" notice after big changes. A history list is optional and can come later. | Undo and redo buttons at the top in CapCut and Canva (`recalled`). History panels are a Photoshop and Lightroom habit (`recalled`). | Medium |
| 11 | Missed by all three | (a) The words. Film, Stage, Passes, Dolly, CoC are jargon to this owner and to most users; labels need plain names or a one-line hint. (b) The start. None of us drew the empty project: drop screenshots here. (c) Output shape. Vertical and square outputs are a standard choice in Screen Studio (`verified`) and none of us offered it. (d) Passes is a diagnostic for experts and may not deserve a top-level tab. | | Medium |

## Three things I would fight for

1. **One timeline that includes sound, and a picture that is never hidden.** At this scale a separate sound page is a professional habit, not a need.
2. **Time is truthful and the inspector follows the selection.** Select a key and its time, easing and camera fields are right there; select a stem and its controls are.
3. **Presets are hover to preview, click to apply, undo to regret.** Lighter than the Apply and Cancel flow all three of us drew, and it is what Lightroom and Jitter users already expect. It depends on undo existing first.

## Three things from my own mock I would drop

1. **No top bar.** Export at top right is where people look. I was wrong to bury it in the inspector footer.
2. **Three always-open curve lanes.** For three keyframes a graph editor on by default is overkill. Keys by default, curves on demand.
3. **Locking Look during export.** Final Cut lets you keep working. Snapshot at start is the kinder rule.

## Base and grafts

Opus's shell should be the base: it has the conventional layout, the largest picture and the most trustworthy look, and it asks least of Kiln. From mine, take the selection-following inspector, the expandable camera lane that draws real distance and focus curves when opened, and audio as lanes in the dock instead of a viewer mode. From Neon, take the export sheet's content (destination, stages, cue checks, the verified state) but present it as a sheet from the Export button, not a permanent tab, and keep the before-and-after summary for presets as the hover preview's caption.

## Sources opened in this run

- Adobe, After Effects help, "Setting, selecting, and deleting keyframes": https://helpx.adobe.com/after-effects/using/setting-selecting-deleting-keyframes.html
- Blackmagic forum threads and Resolve guides on inspector keyframes and reset (via search summary): https://forum.blackmagicdesign.com/viewtopic.php?p=431449 , https://documents.blackmagicdesign.com/jp/SupportNotes/DaVinci_Resolve_17_New_Features_Guide.pdf
- Apple, Final Cut Pro User Guide, sharing and Background Tasks: https://support.apple.com/guide/final-cut-pro/ver1632ec4a/mac ; interface and audio lanes: https://support.apple.com/guide/final-cut-pro/ver92bd100a/mac
- Screen Studio guide: https://www.screen.studio/help , https://screen.studio/guide/adding-editing-zooms
- Jitter help, "A quick tour of the interface": https://help.jitter.video/en/articles/12597029-a-quick-tour-of-the-interface
- Rotato help, animating: https://rotato.app/help/topic/animating
- Adobe, Lightroom Classic, live preset preview in Loupe: https://helpx.adobe.com/lightroom-classic/kb/live-preset-preview-causing-system-slowdown.html
- Interface Lineage, Live Preview: https://interfacelineage.com/live-preview

Limit: these were read as search summaries of the pages, not the pages in full. Layout claims marked `recalled` were not checked.
