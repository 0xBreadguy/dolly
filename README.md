```text
     __      ____
 ___/ /___  / / /_ __
/ _  / _ \/ / / // /
\_,_/\___/_/_/\_, /
             /___/
```

# Dolly

[![CI](https://github.com/0xBreadguy/dolly/actions/workflows/ci.yml/badge.svg)](https://github.com/0xBreadguy/dolly/actions/workflows/ci.yml)
![Zig 0.14.1](https://img.shields.io/badge/zig-0.14.1-f7a41d?style=flat-square)
[![Kiln v0.4.0](https://img.shields.io/badge/kiln-v0.4.0-8a5cf6?style=flat-square)](https://github.com/0xBreadguy/kiln/releases/tag/v0.4.0)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue?style=flat-square)](LICENSE)

Dolly turns UI screenshots into macro 3D product films. You give it `@2x`/`@4x` frames of your app (or short screen recordings), and it puts them on a virtual display, then shoots that display up close with real depth of field. You get visible RGB LCD or OLED subpixels, glass sheen, bloom and a filmic grade, rendered deterministically at 4K.

Everything runs locally. A project is just a folder you can commit (`stage.json` plus the frames and clips it points at). Rendering uses a native GLES 3.1/3.2 HDR shader pipeline, and output goes through your own `ffmpeg`. Sound is part of the project too: stems, hits and camera-driven modulation get bounced to 48 kHz by a deterministic Zig engine and muxed into the film.

## Quickstart

Dolly is Linux-only for now. Headless rendering goes through EGL and the shaders are GLES 3.x, so macOS and Windows would need a port.

You'll need:

- Zig `0.14.1` exactly. Newer Zig releases won't build it yet, so grab 0.14.1 from [ziglang.org/download](https://ziglang.org/download/), or run `mise install` (the repo has a `mise.toml`)
- Mesa EGL + GLES3 (`libEGL`, `libGLESv2`), `libpng16` and zlib
- `ffmpeg` and `ffprobe` on your `PATH`
- SDL3, for the desktop binary and `dolly open`
- Node 26 + Chromium or Chrome, only if you want `dolly capture` (set `DOLLY_BROWSER` if your browser isn't on `PATH` as `chromium` or `google-chrome`)

[Kiln](https://github.com/0xBreadguy/kiln) (the UI and GPU host) is pinned in `build.zig.zon`, so Zig fetches it on the first build.

```bash
# Build
zig build -Doptimize=ReleaseFast

# Scaffold a project with built-in @4x sample frames and a starter score
./zig-out/bin/dolly init demo --scored

# 4K macro still, plus the 6-up shader breakdown
./zig-out/bin/dolly render demo --4k --still 0.0 --out demo/out/macro-4k.png
./zig-out/bin/dolly render demo --4k --mode passes --still 0.0 --out demo/out/passes-4k.png

# Full 4K 60fps film with the bounced soundtrack, cue sync checked automatically
./zig-out/bin/dolly render demo --4k --out demo/out/film-4k.mp4

# Or open the live studio and frame it by hand
./zig-out/bin/dolly open demo
```

Rendering doesn't need a display. `dolly render`, `bounce` and `mcp` all run headless, so they work fine over SSH or in CI on Mesa's software renderer (`LIBGL_ALWAYS_SOFTWARE=1 EGL_PLATFORM=surfaceless`).

## Commands

| Command | What it does |
| :--- | :--- |
| `dolly init <dir>` | Scaffolds `stage.json` and sample `@4x` frames. `--preset` picks a starting shot (`macro_reveal`, `cinematic_orbit`, `focus_rack`, `hero_tilt`); `--scored` adds a procedural soundtrack. |
| `dolly capture <url> --dir <dir>` | Captures a live URL at `@3x`/`@4x` through headless Chromium, optionally running a multi-state `--script`, and writes the frames and states into the project. `--gpu` turns on GPU rasterization for WebGL-heavy pages. |
| `dolly open <dir>` | The 60fps studio: the picture (Film, Stage or Passes), a settings panel, and one timeline for screens, camera keyframes and sound. Click the picture to focus, drag keyframes, undo anything, and export in the background. Edits sync both ways with `stage.json`. `--verify-studio <out>` screenshots each studio state headlessly. See [The studio](#the-studio). |
| `dolly render <dir>` | Deterministic virtual-clock render. Stills (`--still`, `--frame`) or film, `--4k`/`--1080p`/`--size`, `--mode film\|stage\|passes\|sound`, H.264 or ProRes 4444 (`--transparent` for alpha), `--stems`, `--remux`. When the stage has cues, sync is checked after export (`--verify-cues`/`--no-verify-cues` override that). `--stage-file <path>` renders a stage file other than `<dir>/stage.json` against the project's assets, and `--progress` prints one machine-readable progress line per step; the studio's Export uses both. |
| `dolly bounce <dir>` | Bounces the score to a 48 kHz `master.wav` with an EBU R128 loudness report. Add `--stems` for per-stem WAVs and `--sound-sheet` for a PNG you can read without listening. |
| `dolly audio import <file> --into <dir>` | Converts any audio file to a 48 kHz stem under `audio/stems/` and records its SHA-256 and provenance (`--prompt`, `--tool`). |
| `dolly verify-cues <dir> <media>` | Checks a delivered video independently with FFmpeg: visual cuts, audio onsets and loudness against the stage's cues. Writes `verify-cues.json` and exits non-zero on a miss. |
| `dolly mcp <dir>` | Stdio MCP server (`get_stage`, `snapshot`, `act`, `seek`, `render`, `verify_cues`), so an agent can frame, render and verify shots in a loop. |
| `dolly inspect <dir>` | Prints the stage summary and the GPU capabilities Dolly sees. |

Run `dolly` with no arguments for the full flag list.

## The studio

`dolly open <dir>` is one window: the picture, a settings panel on the right, and a timeline along the bottom.

- **The picture** shows Film (the finished frame), Stage (where the camera is, in 3D) or Passes (the six steps that build a frame). In Film, click anywhere to focus there.
- **The settings panel** shows whatever is selected. Nothing selected: the look of the whole film. A keyframe: its time, camera position and how the camera arrives. A sound: its level, filters and camera ride.
- **The timeline** has one playhead for everything: time and sync cues, the screens the film shows, the camera's keyframes, and the sound. Open the Camera row for curves, and the Audio row for one row per sound with levels beside the picture.
- **Amber means "this changes over time".** A setting with an amber diamond is stored on keyframes. Changing it records the new value at the playhead, on the keyframe there or on a new one. Click a grey diamond to start storing a setting on keyframes.
- **Everything can be undone.** Presets apply on one click and offer Undo.
- **Export** renders in the background from the film as it was when you pressed Render, so you can keep editing. It shows progress and time left, can be cancelled, never replaces your last export until the new one is finished, and ends with the sync-cue and loudness results.

| Key | Does |
| :--- | :--- |
| `Space` | Play or pause |
| `1` `2` `3` | Film, Stage, Passes |
| `4` | Open or close the sound rows |
| `←` `→` | Back or forward one frame (`Shift` for ten) |
| `↑` `↓` or `PageUp` `PageDown` | Previous or next keyframe |
| `Home` `End` | Start or end of the film |
| `K` | Add a keyframe at the playhead |
| `Delete` | Delete the selected keyframe |
| `L` `M` | Loop on or off, speakers on or off |
| `Ctrl+Z`, `Ctrl+Shift+Z` | Undo, redo |
| `Ctrl+E` | Open the export panel |
| `Esc` | Close a menu or panel, or clear the selection |
| `Ctrl+Q` | Quit |

Numbers can be dragged sideways or clicked and typed. Hold `Shift` while dragging for fine steps, and double-click a setting's name to put it back to its default.

## Using Dolly from an agent

`dolly mcp <dir>` gives an agent the whole loop: inspect the shot, change it, render, and check the delivered file, all saved back to `stage.json`. [docs/mcp.md](docs/mcp.md) has setup for Claude Code, Codex and other MCP clients, the tool reference, and the mistakes agents tend to make.

## Contributing

```bash
zig build test                          # whole suite (src/tests.zig)
zig build test -Dtest-filter=M4a        # only tests whose names contain "M4a"
DOLLY_TEST_STRICT=1 zig build test      # fail, don't skip, when EGL or ffmpeg is missing
zig build -Doptimize=ReleaseFast        # desktop binary (needs SDL3)
zig fmt --check build.zig build.zig.zon src
```

GPU tests skip without a headless EGL/GLES stack, and ffmpeg tests skip without `ffmpeg`/`ffprobe` on `PATH`. CI runs the suite in strict mode on Mesa llvmpipe, checks formatting, then builds the release binary and smoke-tests `init`, `bounce` and a 1080p still render. [CONTRIBUTING.md](CONTRIBUTING.md) covers setup and the PR flow. If you're working with a coding agent, [AGENTS.md](AGENTS.md) has the rules it needs. Codex, Cursor, Copilot and Antigravity read it directly, and Claude Code and Gemini CLI load it through `CLAUDE.md` and `GEMINI.md`. Security reports go through [SECURITY.md](SECURITY.md).

## Learn more

- [ARCHITECTURE.md](ARCHITECTURE.md) covers the 5-pass `RGBA16F` shader pipeline, the Kiln `GpuViewport` contract, the Dolly Sound engine and the milestone plan.
- [`schemas/stage.v0.2.schema.json`](schemas/stage.v0.2.schema.json) is the current `stage.json` format. Projects written as [v0.1](schemas/stage.v0.schema.json) still load.

## License

[MIT](LICENSE). Bundled fonts and vendored code are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
