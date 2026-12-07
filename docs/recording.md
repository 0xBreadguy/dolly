# Scripted Studio recordings

`dolly open <dir> --record <script.json> --out <film.mp4>` films the real Studio. Nothing about it is simulated: it runs the same `StudioApp` you get from `dolly open`, offscreen on an EGL (Linux) or CGL (macOS) context, on a virtual clock. A JSON script drives it with human input (clicks, drags, keys, typing, wheel) and live MCP calls over Studio's agent socket. Every frame goes straight from the GPU into `ffmpeg`.

Use it for product demos, regression films of the co-director flow, or proof that an agent's edits look right in the UI.

```bash
dolly open my-project --record demo.json --out renders/demo.mp4 --log renders/demo.jsonl
```

## What it writes (and what it never touches)

- **The project's `stage.json` is never written.** Studio and the MCP server run on a private copy in a fresh `0700` temp directory (`/tmp/dolly-rec-<random>/`), which also holds the agent socket and the soundtrack WAV. That directory is deleted on every exit path: success, failure, or Ctrl-C. You can keep editing the project in another Studio window while a recording runs; the recorder never reads your edits back and never writes over them.
- **Output goes only to `--out` and `--log`** (plus the log's `.failed` sibling after a failed run, below). Nothing is written into the project folder (no `out/`, no reports, no frames). Tools that would write files are refused (see [Refused tools](#refused-tools)).
- **The film appears atomically.** ffmpeg writes `<out>.recording-<random>.mp4` (`.mov` for `--codec prores4444`) next to `--out`, and Dolly renames it into place only after ffmpeg exits cleanly. If anything fails, the temp file is deleted and an existing file at `--out` is left exactly as it was. `--out` and `--log` must be regular files or not exist yet; a directory there fails the run before it starts. Missing parent folders are created up front and stay if the run fails.
- **Order of publication:** `--log` is written first, then the film is renamed into place, so a published film always has its log next to it. A failed run never touches `--log`: if it fails after ffmpeg started (including Ctrl-C), the MCP calls it made go to a sibling with `.failed` before the extension (`--log film.jsonl` gives `film.failed.jsonl`), and Dolly prints that path. A run that fails earlier, for example while bouncing the soundtrack, writes no log.

## Flags

| Flag | Meaning |
| :--- | :--- |
| `--record <script.json>` | The script to run (required). |
| `--out <film.mp4>` | Where the film goes (required). `.mov` for ProRes. |
| `--size WxH` | Window size in pixels, `320x240` to `7680x4320`. Overrides the script's `width`/`height`. |
| `--dpr F` | Device pixel ratio, `0.5` to `4`. The UI lays out at `size / dpr`. |
| `--fps 24\|30\|60` | Recording frame rate. Overrides the script's `fps`; `at_sec` times are converted with this rate. |
| `--codec h264\|hevc10\|prores4444` | Encoder (default `h264`). `png-seq` isn't supported here. |
| `--audio` / `--no-audio` | Mux (or don't) the project's soundtrack. Overrides the script's `audio`. |
| `--log <file.jsonl>` | One JSON line per MCP call: `frame`, `t_sec`, `tool`, `ok`, `expect_error` (when set), `error` (when the call never got a response), and `response`: the raw JSON-RPC response as a JSON string (`null` when there was none). |

These flags only work together with `--record`. `dolly open <dir> --out x.mp4` (or `--size`, `--codec h264`, …) without `--record` is an error, not a silently ignored flag. `--out` and `--log` can't point at the project's `stage.json`, the script, or each other.

## Script format

```json
{
  "width": 1600,
  "height": 960,
  "dpr": 1.0,
  "fps": 60,
  "duration_sec": 6.0,
  "audio": false,
  "events": [
    { "at_sec": 0.5, "type": "human_click", "target": "agent.policy" },
    { "at_sec": 1.0, "type": "mcp", "tool": "act", "expect_error": true,
      "args": { "action": "set_param", "param": "film.vignette", "value": 0.6 } },
    { "at_sec": 1.5, "type": "human_click", "target": "agent.policy" },
    { "at_sec": 2.0, "type": "mcp", "tool": "act",
      "args": { "action": "set_param", "param": "film.vignette", "value": 0.6 } },
    { "at_sec": 3.0, "type": "human_drag", "target": "stage.viewport",
      "from": [0.4, 0.5], "to": [0.6, 0.45], "duration_sec": 0.5 },
    { "at_sec": 4.0, "type": "human_key", "key": "z", "mods": ["ctrl"] }
  ]
}
```

Parsing is strict. A field with the wrong type, a fractional frame count, an unknown field, or an out-of-range value fails the run before anything is created, with a message that names the event (`events[3] (human_click): use pos or target, not both`). Keys that start with `_` are ignored, so `"_note": "..."` works as a comment.

### Top level

| Field | Default | Meaning |
| :--- | :--- | :--- |
| `width`, `height` | `1600`, `960` | Window size in pixels (whole numbers, 320–7680 × 240–4320). |
| `dpr` | `1.0` | Device pixel ratio, 0.5–4. |
| `fps` | `60` | 24, 30 or 60. |
| `duration_sec` | see below | Film length, greater than 0 and at most 600. |
| `audio` | `false` | Mux the soundtrack (see [Audio](#audio)). |
| `events` | `[]` | The script, in any order. Events on the same frame run in array order. |

Without `duration_sec`, the film lasts as long as the stage (`meta.duration_sec`) or until 0.5 s after the last event, whichever is longer, capped at 600 s.

### Timing (every event)

| Field | Meaning |
| :--- | :--- |
| `at_sec` or `at_frame` | When the event starts (default `0`). Use one, not both. `at_sec` is 0–600 and rounds to the nearest frame; `at_frame` is a whole number. |
| `duration_sec` or `duration_frames` | Only for `human_drag` and `human_move`. Same limits. |

Every event has to fit inside the film, including the last frame of a drag (where the pointer is released): the film has `round(duration_sec × fps)` frames, numbered from 0, so an event must start (and a drag end) before frame `round(duration_sec × fps)`. With `duration_sec: 1.0` at 24 fps, `at_sec: 0.98` rounds to frame 24 and is rejected. An event past the end is an error, not a silently dropped event. A `human_drag` always lasts at least one frame (default 0.4 s), so its pointer-up never lands on the same frame as its pointer-down. A pointer gesture that lasts more than one frame (a drag, or a move with a duration) can't overlap another pointer event (`human_click`, `human_move`, `human_drag`, `human_wheel`).

### Events

| `type` | Fields | What happens |
| :--- | :--- | :--- |
| `mcp` | `tool`, `args` (object, default `{}`), `expect_error` | A real MCP `tools/call` through Dolly's MCP server, attached to this Studio over its private socket. |
| `human_click` | `target` + optional `uv`, or `pos`; `mods` | Pointer move, press and release at one point. A `target` inside the scrolled settings panel is scrolled into view first. |
| `human_move` | `target` + optional `uv`, or `pos`; `duration_*` | Moves the pointer, instantly or over the duration. |
| `human_drag` | `target` + optional `from`/`to`, or `from` + `to`; `mods`; `duration_*` | Press at `from`, move linearly every frame, release at `to` on the last frame. |
| `human_key` | `key`, `mods` | Key down and up on the focused control. `key` takes chords like `"ctrl+shift+z"`, `"enter"`, `"left"`, `"z"`. |
| `human_text` | `text` | Types text into the focused control. |
| `human_wheel` | `target` + optional `uv`, or `pos`; `dx`, `dy`; `mods` | One wheel event. |

Positions:

- `target` is a Studio semantic id or label (the same names `kiln_snapshot` lists, like `stage.viewport`, `agent.policy`, `export.render`). It is resolved against the UI as it is on that frame, after earlier events on the same frame. It must exist, match exactly one control, and be visible, not covered by a dialog, and enabled. Otherwise the run fails before anything is dispatched (`UnknownTarget`, `AmbiguousTarget`, `TargetNotUsable`). There is no silent fallback to the window center.
- `uv` (with `target`) is a point inside the target, `[0, 0]` top-left to `[1, 1]` bottom-right; default `[0.5, 0.5]`. For `human_drag` with a `target`, `from` and `to` are `uv` points too.
- `pos` (and `from`/`to` without a target) are window coordinates in logical pixels, hit-tested against the UI as it is on that frame, after earlier events on the same frame. `pos` and `target` can't be combined.
- `human_wheel` `dx`/`dy` are scroll amounts between -1e6 and 1e6.
- `human_key` and `human_text` don't take a `target`: click the control first.
- `mods` is a list of `ctrl`, `shift`, `alt` (or `option`), `super` (or `cmd`, `meta`).

### MCP calls and `expect_error`

`tool` is one of `get_stage`, `snapshot`, `act`, `seek`, `render`, `verify_cues`, `kiln_snapshot`, `kiln_act`, `kiln_seek`, `kiln_resize`, `kiln_export_frame` (anything else is a script error). See [mcp.md](mcp.md) for their arguments.

A call fails when the response is a JSON-RPC error, when the MCP result has `isError: true`, or when the tool's own JSON says `"ok": false` (for example `action_refused` while a human is dragging or the Policy Pill is on Inspect). **A failed call fails the recording**, unless the event sets `"expect_error": true`. That's how you film a refusal on purpose. `expect_error` is an assertion both ways: if the call succeeds, the recording fails too.

Transport problems (no response, a malformed response, the wrong response id, Studio's socket not answering) and cancellation always fail the recording, even with `expect_error`. A call that hasn't finished after 120 s also fails the recording.

### Refused tools

A recording writes only `--out` and `--log`, so these calls are refused. Use `expect_error` to show a refusal on purpose. The first two groups return `{"ok":false,"error":"action_refused","reason":"recording"}`. Export starts come back as Studio's own `action_refused` error, without the `recording` reason:

- `render` (every mode, including `bounce` and `sound`) and `verify_cues`.
- `snapshot` with `png_path`, `kiln_snapshot` with `png`, and `kiln_export_frame`.
- Starting an export: `kiln_act` with `export_start`, or `kiln_act` clicks on `export.render` / `export.retry`. A scripted human click on the Render button or `Enter` in the export panel shows Studio's "Exports are off while recording a script." notice instead of exporting.

`get_stage`, `act`, `seek`, telemetry-only `snapshot`, semantic-only `kiln_snapshot`, `kiln_seek` and `kiln_act` all work. `kiln_resize` is refused by Studio itself (the window size is fixed by `--size`).

## Audio

`--audio` (or `"audio": true`) muxes the project's soundtrack under the film. It is the **initial** stage's mix: Dolly bounces it before the script runs, so script edits to the sound don't change what you hear. The WAV is trimmed or padded with silence to exactly the film's length (`frames × 48000 / fps` samples), so the audio never outlasts the video. A project without a soundtrack records silently.

## Failure and cancellation

Any failure exits non-zero and prints the reason, for example:

```text
Recording failed (McpCallFailed): frame 24: events[3] MCP 'act' returned an error: {"ok":false,"error":"action_refused","reason":"inspect_mode"}
```

Ctrl-C (SIGINT) or SIGTERM stops the recording cleanly and exits with status 130 (143 for SIGTERM). Dolly stops dispatching, closes its socket, asks ffmpeg to stop (SIGTERM to ffmpeg's process group, then SIGKILL after 2 s), reaps it, and deletes the temp film and the private directory. ffmpeg runs in its own process group, so a terminal Ctrl-C reaches only Dolly, which shuts ffmpeg down in order. If ffmpeg stops reading input for 120 s, the recording fails instead of hanging.

The signal is checked between frames, between MCP pump iterations, and while writing to or waiting on ffmpeg. It can't interrupt a frame that is already rendering or an MCP handler that is already running, so on a very slow software renderer the stop can take one frame's worth of time. A repeat signal within 1 s of the first counts as the same request, because tools like `timeout`, systemd and CI cancels often deliver it twice (to Dolly and to its process group), so the clean shutdown carries on. Pressing Ctrl-C again after that quits immediately: ffmpeg is killed, and Dolly deletes the temp film and the private directory's known files on the way out, though an unexpected leftover is possible. The project's `stage.json` is safe either way, because it is never opened for writing.

Determinism: the same script, project, and flags give the same frames. The recorder reads no wall clock for output: time comes from the frame index, and wall-clock time is used only for the timeouts above.
