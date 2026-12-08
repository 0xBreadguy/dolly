![Dolly — Turn UI screenshots into macro 3D product films](docs/images/dolly-banner.svg)

# Dolly

[![CI](https://github.com/0xBreadguy/dolly/actions/workflows/ci.yml/badge.svg)](https://github.com/0xBreadguy/dolly/actions/workflows/ci.yml)
![Zig 0.17.1](https://img.shields.io/badge/zig-0.17.1-f7a41d?style=flat-square)
[![Kiln v1.1.0](https://img.shields.io/badge/kiln-v1.1.0-8a5cf6?style=flat-square)](https://github.com/0xBreadguy/kiln/releases/tag/v1.1.0)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue?style=flat-square)](LICENSE)

**Turn flat screenshots of your app into close-up 3D product films.**

Drop in crisp `@2x`/`@4x` frames of your interface (or short screen recordings), and Dolly mounts them on a virtual display and shoots it up close with a real camera lens. You get shallow depth of field, visible RGB LCD or OLED subpixels, subtle glass sheen, bloom, and a synced soundtrack that moves with the camera — rendered deterministically at 4K 60fps.

Direct shots in the native desktop studio or let an AI agent frame, render, and verify them over MCP. Everything runs locally on your own GPU, lives in a plain folder you can commit to Git (`stage.json` plus your frames), and exports through your own `ffmpeg`.

<p align="center">
  <img src="docs/images/dolly-preview.webp" alt="Dolly 3D macro reveal render preview" width="840" />
  <br />
  <sub>Rendered directly by <code>dolly render</code> from the built-in <code>macro_reveal</code> preset: RGB subpixel close-up pulling back into a shallow-DoF focus rack.</sub>
</p>

## Why Dolly?

- **Real macro optics, not CSS card tilts.** A 5-pass `RGBA16F` HDR shader pipeline renders real lens blur, anti-shimmer RGB LCD or OLED subpixels, glass sheen, bloom, and filmic grading with zero block compression on UI text.
- **One-window 60fps studio.** Frame your shot live, click anywhere on the picture to pull focus, edit camera keyframes and sound in one unified timeline, undo anything, and export 4K video in the background while you keep working.
- **Sound built into the project.** Stems, hits, and camera-driven filter rides live alongside your keyframes, bounced by a deterministic 48 kHz Zig audio engine with EBU R128 loudness leveling and cue-sync verification.
- **Scriptable, headless, and agent-ready.** Capture `@4x` screens straight from a live URL (`dolly capture`), render headlessly over SSH or in CI, verify every cut and audio onset with FFmpeg, or drive the whole loop from Claude Code or Codex over `dolly mcp`.

## Inside the studio

`dolly open <dir>` puts the picture, the settings panel, and one timeline for screens, camera keyframes, and sound in a single native window.

<p align="center">
  <img src="docs/images/studio-audio.webp" alt="Dolly Studio with unified timeline, sound rows, live level meters and EBU R128 loudness readout" width="100%" />
  <br />
  <sub>The one-timeline studio with sound rows expanded, real-time meters beside the picture, camera-ride modulation, and live EBU R128 loudness targets.</sub>
</p>

| | |
| :---: | :---: |
| ![Dolly Studio Film view with macro lens controls](docs/images/studio-film.webp)<br />**Film view** — Live 60fps preview with click-to-focus and Lens, Screen surface, and Film look controls. | ![Dolly Studio 3D Stage view with camera frustum and path](docs/images/studio-stage.webp)<br />**3D Stage view** — Orbit the virtual display to inspect the camera frustum, focus plane, and amber keyframe path. |
| ![Dolly Studio keyframe editor and camera curves](docs/images/studio-key.webp)<br />**Keyframe & curve editing** — Edit keyframe timing, easing, exact coordinates, and animated camera curves. | ![Dolly Studio 6-up shader pass breakdown](docs/images/studio-passes.webp)<br />**6-up Passes view** — Inspect every step of the render pipeline live: Scene, Depth, Blur amount, Lens blur, Glow, and Final. |

## What comes out

| | |
| :---: | :---: |
| ![Macro 3D render still showing RGB LCD subpixels and shallow depth of field](docs/images/render-macro.webp)<br />**4K macro stills & 60fps films** — Lossless UI planes, physical RGB subpixel stripes, and smooth optical bokeh. | ![Deterministic Dolly Sound Sheet showing waveforms, cues, camera ride and loudness](docs/images/sound-sheet.png)<br />**Inspectable Sound Sheet** — `dolly bounce --sound-sheet` draws every stem waveform, sync cue, camera-ride curve, and loudness trace so you (or an agent) can review the mix without listening. |

## Quickstart

Dolly runs natively on **Linux** (EGL + GLES 3.x) and **macOS** (OpenGL 4.1 Core + CGL; tested on Apple Silicon in CI, with `/usr/local` Homebrew paths wired for Intel).

### Option 1: Prebuilt binary (no Zig required)

Download the archive for your platform (`macos-arm64`, `linux-x86_64`, or `linux-aarch64`) from [GitHub Releases](https://github.com/0xBreadguy/dolly/releases). Archives bundle `SDL3` (and `libpng` on macOS), so you only need `ffmpeg` on your `PATH` (plus standard Mesa EGL/GLES3 and `libpng16` on Linux):

```bash
# Example (macOS Apple Silicon — swap the archive name for linux-x86_64 / linux-aarch64)
tar -xzf dolly-v0.3.0-macos-arm64.tar.gz
cd dolly-v0.3.0-macos-arm64
./bin/dolly --version
```

Each release also generates a Homebrew formula (`dolly.rb`) and Arch AUR `dolly-bin` `PKGBUILD`/`.SRCINFO`; see [`packaging/README.md`](packaging/README.md).

### Option 2: Build from source

You'll need:

- Zig `0.17.1` from [ziglang.org/download](https://ziglang.org/download/), or run `mise install` (the repo has a `mise.toml`)
- **Linux:** Mesa EGL + GLES3 (`libEGL`, `libGLESv2`), `libpng16`, zlib, and SDL3 (for the desktop binary and `dolly open`)
- **macOS:** Xcode Command Line Tools (`OpenGL.framework` is built in) plus `brew install libpng sdl3 ffmpeg`.
- `ffmpeg` and `ffprobe` on your `PATH`
- Node 26 + Chromium or Chrome, only if you want `dolly capture` (set `DOLLY_BROWSER` if your browser isn't in standard system paths or on `PATH`)

[Kiln](https://github.com/0xBreadguy/kiln) (the UI and GPU host) is pinned in `build.zig.zon`, so Zig fetches it on the first build.

```bash
# Build from source (skip if using a prebuilt binary above)
zig build -Doptimize=ReleaseFast

# Scaffold a project with built-in @4x sample frames and a starter score
./zig-out/bin/dolly init demo --scored

# Open the live studio and frame the shot by hand
./zig-out/bin/dolly open demo

# Or render straight from the CLI: 4K macro still + 6-up shader breakdown
./zig-out/bin/dolly render demo --4k --still 0.0 --out demo/out/macro-4k.png
./zig-out/bin/dolly render demo --4k --mode passes --still 0.0 --out demo/out/passes-4k.png

# Full 4K 60fps film with the bounced soundtrack, cue sync checked automatically
./zig-out/bin/dolly render demo --4k --out demo/out/film-4k.mp4
```

Rendering doesn't need a display. `dolly render`, `bounce` and `mcp` all run headless via CGL on macOS or EGL on Linux (including over SSH on Linux or in CI on Mesa's software renderer with `LIBGL_ALWAYS_SOFTWARE=1 EGL_PLATFORM=surfaceless`).

## Commands

| Command | What it does |
| :--- | :--- |
| `dolly init <dir>` | Scaffolds `stage.json` and sample `@4x` frames. `--preset` picks a starting shot (`macro_reveal`, `cinematic_orbit`, `focus_rack`, `hero_tilt`); `--scored` adds a procedural soundtrack; `--duration <sec>` (2–600, or 2–300 with `--scored`; plain decimal) and `--fps 24\|30\|60` scale keyframes, cues, and starter stem envelopes to length, snapped to the frame grid. |
| `dolly meta <dir>` | Reads or atomically updates `stage.json` metadata (`--duration <sec>`, `--fps 24\|30\|60`, `--seed <N>`, `--name <str>`) without touching keyframes or styles. It only writes when a value changes, and warns on stderr when a new `--duration` or `--fps` leaves keyframes, states, cues or stem envelopes past the end (judged on the rendered frame grid of `round(duration × fps)` frames; an audio beat only needs to fall before the film's last sample). |
| `dolly capture <url> --dir <dir>` | Captures a live URL at `@3x`/`@4x` through headless Chromium, optionally running a multi-state `--script`, and writes the frames and states into the project. `--gpu` turns on GPU rasterization for WebGL-heavy pages. When capturing into a freshly initialized project, unmodified starter sample frames (`01-studio.png`, `02-command-palette.png`) are cleaned out automatically (user-modified frames are never deleted). |
| `dolly open <dir>` | The 60fps studio: the picture (Film, Stage or Passes), a settings panel, and one timeline for screens, camera keyframes and sound. Click the picture to focus, drag keyframes, undo anything, and export in the background. Edits sync both ways with `stage.json`, and the live agent socket keeps serving while the window is occluded, minimized, or hidden (on macOS Dolly also opts out of App Nap while the socket is up; real screen-lock behaviour hasn't been soak-tested yet). `--verify-studio <out>` screenshots each studio state headlessly; `--record <script.json> --out <film.mp4>` runs the real Studio offscreen on a virtual clock with scripted human input and live MCP calls straight into `ffmpeg`. See [The studio](#the-studio). |
| `dolly render <dir>` | Deterministic virtual-clock render. Stills (`--still`, `--frame`) or film, `--4k`/`--1080p`/`--size`, `--mode film\|stage\|passes\|sound`, `--codec h264\|hevc10\|prores4444\|png-seq` (`hevc10` uses 10-bit GPU `P010` readback into `libx265` `hvc1`; `png-seq` writes `frame_%06d.png` via Kiln's damage-reusing `PngStreamEncoder`; `--transparent` preserves alpha on `prores4444` and `png-seq`), `--cache` / `--cache-dir <path>` for 1-second closed-GOP content-addressed segment caching, `--stems`, `--remux`. Held-Time 4K automatically skips Passes 1–3 on held frames (still running Pass 4 when film grain is enabled) and reuses readback bytes when grain is zero. When the stage has cues, sync is checked after export (`--verify-cues`/`--no-verify-cues` override that). `--stage-file <path>` renders a stage file other than `<dir>/stage.json` against the project's assets, and `--progress` prints one machine-readable progress line per step; the studio's Export uses both. |
| `dolly bounce <dir>` | Bounces the score to a 48 kHz `master.wav` with an EBU R128 loudness report. Add `--stems` for per-stem WAVs and `--sound-sheet` for a PNG you can read without listening. |
| `dolly audio import <file> --into <dir>` | Converts any audio file to a 48 kHz stem under `audio/stems/` and records its SHA-256 and provenance (`--prompt`, `--tool`). |
| `dolly verify-cues <dir> <media>` | Checks a delivered video independently with FFmpeg: visual cuts and crossfades, audio onsets in the delivered mix, and loudness against the stage's cues. Visual cues need evenly spaced frame timestamps, so variable-frame-rate files fail them; a stream muxed with an offset is measured as late as it plays, and a flash where a cut or fade belongs fails. Transitions are checked frame by frame as the renderer draws them, including fades the next state cuts short and cuts that fall between frames. A transition smaller than the camera's own frame-to-frame motion can't be timed and fails, so keep state changes where the camera is still or slow. Writes `verify-cues.json` and exits non-zero on a miss. |
| `dolly mcp <dir> [--attach \| --headless] [--gpu]` | Stdio MCP server (`get_stage`, `snapshot`, `act`, `seek`, `render`, `verify_cues` plus Kiln's `kiln_*` UI tools). Auto-attaches live to an open `dolly open <dir>` Studio window (with Policy Pill, drag protection, Ghost Reticle, and coalesced Undo) or falls back cleanly to headless mode (`--gpu` enables offscreen EGL/CGL Studio rendering for `kiln_snapshot` PNGs and `kiln_export_frame`). |
| `dolly inspect <dir>` | Prints the stage summary and the GPU capabilities Dolly sees. |

Run `dolly` with no arguments for the full flag list.

## The studio

`dolly open <dir>` is one window: the picture, a settings panel on the right, and a timeline along the bottom.

- **The picture** shows Film (the finished frame), Stage (where the camera is, in 3D) or Passes (the six steps that build a frame). In Film, click anywhere to focus there, or press `L` to open **The Glass Witness** (a live 6× circular optical subpixel loupe showing RGB subpixels and focus sharpness).
- **Live Co-Director:** When `dolly mcp <dir>` attaches to your open studio window, the topbar **Policy Pill** (`Agent: Co-Direct` / `Agent: Inspect`) controls whether connected agents can edit alongside you. Agent batches coalesce into one labeled `Undo` step, focus pulls animate a translucent **Ghost Reticle**, and edits are automatically paused while you are dragging.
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
| `L` / `Shift+L` | Glass Witness optical loupe on or off / Loop on or off |
| `M` | Speakers on or off |
| `Ctrl+Z` / `Cmd+Z`, `Shift` to redo | Undo, redo |
| `Ctrl+E` / `Cmd+E` | Open the export panel |
| `Esc` | Close a menu or panel, or clear the selection |
| `Ctrl+Q` / `Cmd+Q` | Quit |

Numbers can be dragged sideways or clicked and typed. Hold `Shift` while dragging for fine steps, and double-click a setting's name to put it back to its default.

### Scripted recordings

`dolly open <dir> --record <script.json> --out <film.mp4>` films the real Studio offscreen on a virtual clock. A JSON script drives it with human input (clicks, drags, keys, typing, wheel on named controls) and live MCP calls, and every frame goes straight from the GPU into `ffmpeg`.

```bash
dolly open my-project --record demo.json --out renders/demo.mp4 --log renders/demo.jsonl --audio
```

| Flag | Does |
| :--- | :--- |
| `--size WxH`, `--dpr F`, `--fps 24\|30\|60` | Window size, pixel ratio and frame rate (override the script) |
| `--codec h264\|hevc10\|prores4444` | Encoder, `h264` by default |
| `--audio` / `--no-audio` | Mux the project's soundtrack, trimmed or padded to the film's exact length |
| `--log <file.jsonl>` | One line per MCP call, with the raw response. A failed run writes `<file>.failed.jsonl` instead and leaves `--log` alone |

The recording runs on a private copy, so your `stage.json` is never written. It writes only `--out` and `--log` (log first, then the film is renamed into place), and refuses tools that would write other files. A failed MCP call fails the run unless the event says `"expect_error": true`, and a missing, ambiguous or covered target always does. Ctrl-C stops cleanly with exit status 130 and leaves an existing `--out` (and its `--log`) untouched. These flags are errors without `--record`. [docs/recording.md](docs/recording.md) has the script format.

## Using Dolly from an agent

`dolly mcp <dir> [--attach | --headless] [--gpu]` gives an agent the whole loop: inspect the shot, change it live inside an open Studio window (or headlessly with no display — add `--gpu` for offscreen GPU Studio PNG captures), render, and check the delivered file, all saved back to `stage.json`. [docs/mcp.md](docs/mcp.md) has setup for Claude Code, Codex and other MCP clients, the tool reference, and the mistakes agents tend to make.

For Claude Code, Codex, Cursor, or any Agent Skills client, install the bundled skill from [`skills/dolly/SKILL.md`](skills/dolly/SKILL.md):

```bash
npx skills add 0xBreadguy/dolly
```

## Contributing

```bash
zig build test                          # whole suite (src/tests.zig)
zig build test -Dtest-filter=M4a        # only tests whose names contain "M4a"
DOLLY_TEST_STRICT=1 zig build test      # fail, don't skip, when GPU context or ffmpeg is missing
zig build -Doptimize=ReleaseFast        # desktop binary (needs SDL3)
zig fmt --check build.zig build.zig.zon src
```

GPU tests skip without a headless EGL/CGL stack, and ffmpeg tests skip without `ffmpeg`/`ffprobe` on `PATH`. CI runs the suite in strict mode on Linux (Mesa llvmpipe) and macOS (`macos-15` arm64), checks formatting, then builds the release binary and smoke-tests `init`, `bounce`, a 1080p still render, `--verify-studio`, and a scripted `--record` run. [CONTRIBUTING.md](CONTRIBUTING.md) covers setup and the PR flow. If you're working with a coding agent, [AGENTS.md](AGENTS.md) has the rules it needs. Codex, Cursor, Copilot and Antigravity read it directly, and Claude Code and Gemini CLI load it through `CLAUDE.md` and `GEMINI.md`. Security reports go through [SECURITY.md](SECURITY.md).

## Learn more

- [ARCHITECTURE.md](ARCHITECTURE.md) covers the 5-pass `RGBA16F` shader pipeline, the Kiln `GpuViewport` contract, the Dolly Sound engine and the milestone plan.
- [`schemas/stage.v0.2.schema.json`](schemas/stage.v0.2.schema.json) is the current `stage.json` format. Projects written as [v0.1](schemas/stage.v0.schema.json) still load.

## License

[MIT](LICENSE). Bundled fonts and vendored code are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
