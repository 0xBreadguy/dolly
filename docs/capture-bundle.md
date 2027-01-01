# Capture Bundles

A Capture Bundle is a folder with one recorded clip and one JSON file that says what happened in it and where. Any tool that can write those two files can feed Dolly: a terminal recorder, a mobile simulator, a native screen recorder, or a layered artwork kit. Dolly doesn't need to know the tool.

```text
my-bundle/
  term.mov            the recording
  term.events.json    what happened, when, and where
  menu.png            optional: an element delivered as its own layer
```

Import it, then direct it:

```bash
dolly direct film --bundle my-bundle            # add the clip, cues, anchors and layers to film/stage.json
dolly direct film --auto                        # plan a film around the interactions
dolly direct film --script shots.json           # or write the shots yourself
```

`dolly capture` writes the same `.events.json` next to its clips, so captured and imported clips work alike.

## The recording

| | |
| :--- | :--- |
| **Best** | PNG-in-MOV: lossless, every frame a keyframe, decoded in process. |
| **Also read** | `.mov`, `.mp4`, `.mkv`, `.webm`, `.m4v` in any codec your `ffmpeg` decodes, or one `.png` for a still screen. |
| **Resolution** | 3 or 4 device pixels per logical pixel. Close-ups show individual UI pixels. |
| **Frame rate** | Constant. 24, 30 or 60 fps matches Dolly's film rates. |
| **Color** | sRGB, RGB rather than 4:2:0. Chroma subsampling bleeds color around small text. |

Pack a numbered PNG sequence into PNG-in-MOV without re-encoding:

```bash
ffmpeg -framerate 60 -i frame_%05d.png -c:v copy -video_track_timescale 60000 term.mov
```

## `<clip>.events.json`, version 2

A bundle has exactly one `.events.json`. Import one clip per bundle.

```json
{
  "version": 2,
  "clip_id": "term",
  "label": "Terminal session",
  "file": "term.mov",
  "fps": 60,
  "frames": 360,
  "size": [3840, 2160],
  "logical": [1280, 720],
  "events": [
    { "id": "run", "kind": "press", "label": "Press Enter", "frame": 90, "visible_frame": 91,
      "uv": [0.12, 0.84], "bounds": [0.02, 0.82, 0.98, 0.86] }
  ],
  "subjects": [
    { "id": "prompt", "bounds": [0.02, 0.82, 0.98, 0.86] },
    { "id": "result", "frames": [
      { "frame": 0, "visible": false },
      { "frame": 120, "visible": true, "bounds": [0.02, 0.30, 0.60, 0.48] },
      { "frame": 180, "visible": true, "bounds": [0.02, 0.24, 0.60, 0.42] }
    ] }
  ],
  "layers": [
    { "id": "menu", "file": "menu.png", "bounds": [0.50, 0.25, 0.75, 0.50], "z_lift_m": 0.05 }
  ]
}
```

**Coordinates.** `uv` is `[u, v]` and `bounds` is `[u0, v0, u1, v1]`. Both are fractions of the full recorded picture, with `0, 0` at the top left and `1, 1` at the bottom right. `bounds` needs `u1 > u0` and `v1 > v0`.

**Time.** `frame` counts frames of the recording from 0. Dolly works out film time from the frame, the clip's `fps` and where the clip sits in the film, so retiming a clip (`in_sec`, `rate`) needs no change here.

### Top level

| Field | Required | Meaning |
| :--- | :---: | :--- |
| `version` | yes | `2`. Version `1` files still load. Dolly refuses versions newer than it knows. |
| `clip_id` | yes | Name of the clip: letters, digits, `_` and `-`. Becomes the state id. |
| `file` | yes | The recording's file name, inside the bundle folder. No subfolders. |
| `fps`, `frames` | yes | Frame rate and frame count of the recording. For a `.png`, how long to show it (at least 2 s). |
| `logical` | no | UI size in logical pixels. Sets the pixel grid that close-ups show on a new stage. |
| `label`, `size` | no | For people and tools. |
| `events`, `subjects`, `layers` | no | See below. |

Dolly ignores fields it doesn't know, so a producer can add its own. They are not kept in the copy that import writes to `frames/`.

### `events[]`: things that happened

| Field | Required | Meaning |
| :--- | :---: | :--- |
| `id` | yes | Unique in the file. `run` with kind `press` becomes the cue `ix.term.press.run`. An id that already starts with `ix.<clip_id>.` is kept. |
| `frame` | yes | Frame of the action. |
| `kind` | no | `click`, `press`, `key`, `hover`, `scroll` or `mark` (the default). Other names work too. Sound stems match on it (`cue:ix.term.key.*`), and `--auto` follows `click`, `press` and `key`. |
| `uv` | no | The point that was hit. |
| `bounds` | no | The element that was hit. Without it, Dolly frames a button-sized box around `uv`. |
| `visible_frame` | no | First frame where the picture shows the result. |
| `label` | no | Shown on the timeline. |

### `subjects[]`: things worth looking at

A subject is a named region that shots can frame, whether or not anyone clicked it.

| Field | Required | Meaning |
| :--- | :---: | :--- |
| `id` | yes | The name shots use. |
| `bounds` | one of these | Where it is, if it stays put. |
| `frames[]` | one of these | Where it is over time: `{ frame, visible, bounds }`, in frame order. Each entry holds until the next, so list only the changes. |
| `selector` | no | How the producer found it. Stored with the anchor. |
| `mode` | no | `"rgba"` if the subject was also captured as an isolated image. |

Each subject becomes a `Stage.anchors[]` entry. An anchor holds one box. When `frames[]` shows the subject moving, shots use its position at the time of the shot instead.

### `layers[]`: elements delivered separately

A layer is an image or clip of one element with a transparent background, cut to its `bounds`. Import places it exactly over its spot on the page as its own object, so a shot can lift it off the glass.

| Field | Required | Meaning |
| :--- | :---: | :--- |
| `id` | yes | Object id: letters, digits, `_` and `-`. |
| `file` | yes | File name inside the bundle. |
| `bounds` | yes | Where it sits on the page. The image's shape has to match within 3%. |
| `z_lift_m` | no | Height above the page in meters. Default `0`. |
| `label` | no | For people. |

Record the page *without* the element underneath. Otherwise a lifted layer leaves a copy of itself behind.

## What import does

- Copies the media to `frames/<clip_id>.<ext>` (layers to `frames/<clip_id>-<layer>.<ext>`) and writes `frames/<clip_id>.events.json`.
- Adds a state for the clip. A new or untouched starter project starts with it at 0 s. Otherwise it goes at the end of the film, or at `--at <sec>`. The film gets longer if the clip needs it.
- Adds one `ix.*` cue per event and one anchor per subject.
- With layers, turns a single-plane stage into an object stage: the page becomes the object `page`, and each layer becomes its own.
- Leaves the camera, sound, looks and everything else alone.

Importing the same `clip_id` again replaces what it added before and keeps its place in the film. Everything is checked before any file is written.

## Shots

`shots.json` refers to the names above, so the same file keeps working after a new recording moves things:

```json
{
  "looks": [{ "id": "night", "exposure_ev": -0.8 }],
  "shots": [
    { "id": "typing", "at": 0, "subject": "prompt",
      "framing": { "fill": 0.08, "yaw_deg": -18, "pitch_deg": 8 }, "move": "push", "end_fill": 0.1 },
    { "id": "answer", "at": "ix.term.press.run+0.25", "cut": true, "subject": "result", "look": "night",
      "framing": { "fill": 0.5, "yaw_deg": 20 }, "move": "orbit", "delta_yaw_deg": -12 },
    { "id": "menu", "at_cue": "ix.term.press.run", "offset_frames": 120, "subject": "menu",
      "objects": [{ "id": "menu", "z_m": 0.15, "duration_frames": 24 }] },
    { "id": "wide", "at": 4.5, "subject": "@frame", "framing": { "fill": 0.8 }, "duration_sec": 1.2 }
  ]
}
```

Keys that start with `_` are comments. Any other unknown field is an error.

**When.** `at` is seconds, a cue (`"ix.term.press.run"`) or a cue with an offset in seconds (`"...+0.25"`, `"...-0.1"`). `at_cue` with `offset_frames` or `offset_sec` says the same thing. Without either, a shot starts when the one before it ends (`duration` plus `hold`). Shots are listed in film order, and times land on whole frames.

**Cut or move.** With `"cut": true` the shot is on screen from its first frame, and `move` plays over its `duration` (by default, until the next shot). Without it, the camera travels from the previous shot, taking `duration` (0.8 s by default) to arrive, and lands on the final view. A move that runs into the next shot is shortened with a warning.

**Where.** `subject` is looked up in this order: `@frame` (the whole panel), anchors, subjects, events, then objects. `framing` takes:

| Field | Meaning |
| :--- | :--- |
| `fill` or `height_fraction` | Height of the subject as a fraction of the picture. Default `0.55`. |
| `yaw_deg`, `pitch_deg` | Camera angle from head-on: positive is right and up. |
| `roll_deg` | Camera roll. |
| `fov_deg` | Field of view. Default: the stage's lens. |
| `distance_m` | Camera distance. With `fill`, the field of view is solved instead. |
| `max_width_fraction` | Backs off if the subject would be wider than this part of the picture. |

**Move.** `hold`, `push` and `pull` (`amount`, default `0.25`, or `end_fill`), `orbit` (`delta_yaw_deg`, default `18`, at most `60`), or `rack_focus` (from the subject to the focus target).

**Focus.** On the subject, unless you set `focus_subject`, `focus_object` and/or `focus_uv`, or `focus_distance_m`.

**Objects.** `objects[]` changes an object from the start of the shot: `z_m` or `position`, `rotation_deg`, `opacity`. It takes `duration_frames` (default 0.3 s; `0` switches instantly). `"opacity": 0` with `"duration_frames": 0` is a cut to nothing. Captured crop and visibility animation underneath is kept.

**Look.** `look` names an entry in `looks[]`, here or already in the stage. A shot without one uses the stage's own settings.

Running `dolly direct` replaces the camera keyframes and its own earlier object keyframes, and nothing else. Use `--dry-run` to see the result first, or `--out-stage <path>` to write it somewhere else.
