![Dolly — Turn UI screenshots into macro 3D product films](docs/images/dolly-banner.svg)

# Dolly

[![CI](https://github.com/0xBreadguy/dolly/actions/workflows/ci.yml/badge.svg)](https://github.com/0xBreadguy/dolly/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/0xBreadguy/dolly?style=flat-square&color=e9b44c)](https://github.com/0xBreadguy/dolly/releases/latest)
![Zig 0.17.1](https://img.shields.io/badge/zig-0.17.1-f7a41d?style=flat-square)
[![Kiln v1.2.0](https://img.shields.io/badge/kiln-v1.2.0-8a5cf6?style=flat-square)](https://github.com/0xBreadguy/kiln/releases/tag/v1.2.0)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue?style=flat-square)](LICENSE)

**Turn flat screenshots of your app into close-up 3D product films.**

Drop in crisp `@2x`/`@4x` frames of your interface (or short screen recordings), and Dolly mounts them on a virtual display and shoots them up close with a real camera lens. You get shallow depth of field, visible RGB LCD or OLED subpixels, subtle glass sheen, bloom, and a synced soundtrack that moves with the camera — rendered deterministically at 4K 60fps.

Direct shots in the native desktop studio or let an AI agent frame, render, and verify them over MCP. Everything runs locally on your own GPU, lives in a plain folder you can commit to Git (`stage.json` plus your frames), and exports through your own `ffmpeg`.

<p align="center">
  <img src="docs/images/dolly-preview.webp" alt="Dolly 3D macro reveal render preview" width="840" />
  <br />
  <sub>Rendered directly by <code>dolly render</code> from the built-in <code>macro_reveal</code> preset: RGB subpixel close-up pulling back into a shallow-DoF focus rack.</sub>
</p>

## Why Dolly?

- **Real macro optics, not CSS card tilts.** A 5-pass `RGBA16F` HDR shader pipeline renders real lens blur, anti-shimmer RGB LCD or OLED subpixels, multi-object 3D stages with pose keyframes and alpha/mask-shaped cutouts, glass sheen, bloom, and filmic grading with zero block compression on UI text.
- **One-window 60fps studio.** Frame your shot live, click anywhere to pull focus, inspect subpixels through the 6× Glass Witness loupe, edit keyframes and sound on one timeline, undo anything, and export 4K video in the background while you keep working.
- **Sound built into the project.** Stems, hits, and camera-driven filter rides live alongside your keyframes, bounced by a deterministic 48 kHz Zig audio engine with EBU R128 loudness leveling and cue-sync verification.
- **Scriptable, headless, and agent-ready.** Capture `@4x` frames straight from a live URL (`dolly capture`), film scripted Studio walkthroughs offscreen (`--record`), render headlessly over SSH or CI, verify every cut and audio onset with FFmpeg, or co-direct live from Claude Code or Codex over `dolly mcp`.

## Inside the studio

`dolly open <dir>` puts the picture, the settings panel, and one timeline for screens, camera keyframes, and sound in a single native window.

<p align="center">
  <img src="docs/images/studio-audio.webp" alt="Dolly Studio with unified timeline, sound rows, live level meters and EBU R128 loudness readout" width="100%" />
  <br />
  <sub>The one-timeline studio with sound rows expanded, real-time meters beside the picture, camera-ride modulation, and live EBU R128 loudness targets.</sub>
</p>

| | |
| :---: | :---: |
| ![Dolly Studio Film view with macro lens controls and Glass Witness loupe](docs/images/studio-film.webp)<br />**Film view & Glass Witness** — Live 60fps preview with click-to-focus, 6× optical subpixel loupe (`L`), Live Co-Director Policy Pill, and lens/surface controls. | ![Dolly Studio 3D Stage view with camera frustum and path](docs/images/studio-stage.webp)<br />**3D Stage view** — Orbit the virtual display to inspect the camera frustum, focus plane, and amber keyframe path. |
| ![Dolly Studio keyframe editor and camera curves](docs/images/studio-key.webp)<br />**Keyframe & curve editing** — Edit keyframe timing, easing, exact coordinates, and animated camera curves. | ![Dolly Studio 6-up shader pass breakdown](docs/images/studio-passes.webp)<br />**6-up Passes view** — Inspect every step of the render pipeline live: Scene, Depth, Blur amount, Lens blur, Glow, and Final. |

## What comes out

| | |
| :---: | :---: |
| ![Macro 3D render still showing RGB LCD subpixels and shallow depth of field](docs/images/render-macro.webp)<br />**4K macro stills & 60fps films** — Lossless UI planes, physical RGB subpixel stripes, and smooth optical bokeh. | ![Deterministic Dolly Sound Sheet showing waveforms, cues, camera ride and loudness](docs/images/sound-sheet.png)<br />**Inspectable Sound Sheet** — `dolly bounce --sound-sheet` draws every stem waveform, sync cue, camera-ride curve, and loudness trace so you (or an agent) can review the mix without listening. |

## Quickstart

Dolly runs natively on **macOS** (OpenGL 4.1 Core + CGL) and **Linux** (EGL + GLES 3.x). Prebuilt binaries and Homebrew cover **Apple Silicon macOS** and **Linux (`x86_64` / `aarch64`)**; Intel Macs build from source.

### Option 1: Install with Homebrew or a prebuilt archive (no Zig required)

On **macOS (Apple Silicon)** or **Linux** with Homebrew:

```bash
brew install 0xBreadguy/tap/dolly
```

That installs `dolly` (with bundled `SDL3`, `libpng` on macOS, and the agent skill) alongside `ffmpeg`.

Or download a standalone tarball (`macos-arm64`, `linux-x86_64`, or `linux-aarch64`) from [GitHub Releases](https://github.com/0xBreadguy/dolly/releases) — you only need `ffmpeg` on `PATH` (plus standard Mesa EGL/GLES3 and `libpng16` on Linux):

```bash
tar -xzf dolly-v0.5.1-macos-arm64.tar.gz
./dolly-v0.5.1-macos-arm64/bin/dolly --version
```

Each release also generates a Homebrew formula (`dolly.rb`) and Arch AUR `dolly-bin` `PKGBUILD`/`SRCINFO`; see [`packaging/README.md`](packaging/README.md).

### Option 2: Build from source (Intel Macs or hacking on Dolly)

You'll need:

- Zig `0.17.1` from [ziglang.org/download](https://ziglang.org/download/), or `mise install` (pinned in [`mise.toml`](mise.toml))
- **macOS:** Xcode Command Line Tools (`OpenGL.framework` is built in) plus `brew install libpng sdl3 ffmpeg` (both `/opt/homebrew` and Intel `/usr/local` paths are wired in `build.zig`)
- **Linux:** Mesa EGL + GLES3 (`libEGL`, `libGLESv2`), `libpng16`, `zlib`, `SDL3`, and `ffmpeg`
- **Optional (`dolly capture` only):** Node 26 + Chromium or Chrome (set `DOLLY_BROWSER` if it isn't on `PATH` or in standard system paths)

[Kiln](https://github.com/0xBreadguy/kiln) (the UI and GPU host) is pinned in `build.zig.zon`, so Zig fetches it automatically on the first build:

```bash
zig build -Doptimize=ReleaseFast
```

### Make your first film

```bash
# If you built from source instead of Homebrew, swap `dolly` for `./zig-out/bin/dolly`

# Scaffold a project with built-in @4x sample frames and a starter score
dolly init demo --scored

# Open the live studio and frame the shot by hand
dolly open demo

# Or render straight from the CLI: 4K macro still + 6-up shader breakdown
dolly render demo --4k --still 0.0 --out demo/out/macro-4k.png
dolly render demo --4k --mode passes --still 0.0 --out demo/out/passes-4k.png

# Full 4K 60fps film with the bounced soundtrack, cue sync checked automatically
dolly render demo --4k --out demo/out/film-4k.mp4
```

Rendering doesn't need a display. `dolly render`, `bounce`, and `mcp` all run headless via CGL on macOS or EGL on Linux (including over SSH on Linux or in CI on Mesa's software renderer with `LIBGL_ALWAYS_SOFTWARE=1 EGL_PLATFORM=surfaceless`).

## Commands

| Command | What it does |
| :--- | :--- |
| `dolly init <dir>` | Scaffolds `stage.json` and sample `@4x` frames. Supports `--preset` (`macro_reveal`, `cinematic_orbit`, `focus_rack`, `hero_tilt`), `--scored`, `--duration <sec>` (`2–600`, or `2–300` with `--scored`), and `--fps 24\|30\|60`, scaling keyframes, cues, and starter stems onto the frame grid. |
| `dolly meta <dir>` | Reads or atomically updates `stage.json` metadata (`--duration`, `--fps 24\|30\|60`, `--seed`, `--name`) without touching keyframes or styles, warning on stderr if timeline items fall past the new end. |
| `dolly capture <url> --dir <dir>` | Captures a live URL at `@3x`/`@4x` (`--scale`, `--size`, `--wait-ms`, `--gpu`) through headless Chromium—either still states or deterministic virtual-clock interactive UI clips (`--clip <id>`, `--fps 24\|30\|60`, `--cursor`, `--foley`, `--clock virtual\|realtime`, `--clip-codec png\|libx264rgb`, `--script`) with auto-emitted frame-grid interaction cues (`ix.*`) and sibling `.events.json` UV manifests. Unmodified starter sample frames are cleaned up automatically; user-edited frames are never touched. |
| `dolly open <dir>` | Opens the 60fps native Studio with two-way `stage.json` sync and an occlusion-safe live MCP socket (plus an App Nap opt-out on macOS). Also supports `--verify-studio <out>` for headless Studio screenshots and `--record <script.json> --out <film.mp4>` for scripted offscreen recordings. |
| `dolly render <dir>` | Deterministic virtual-clock render for stills (`--still`, `--frame`), frame ranges (`--frames a..b` or `a..=b`), or full video at `--4k`/`--1080p`/`--size`, `--taps <1..256>`, `--mode film\|stage\|passes\|sound`, `--codec h264\|hevc10\|prores4444\|png-seq` (`--transparent` on `prores4444`/`png-seq`), `--cache`/`--cache-dir`, `--stems`, `--remux`, `--stage-file`, and `--progress`. Runs cue verification automatically when cues exist (`--verify-cues`/`--no-verify-cues`). |
| `dolly bounce <dir>` | Bounces the soundtrack to a deterministic 48 kHz `master.wav` (`--out`) with an EBU R128 loudness report. Add `--stems` for per-stem WAVs and `--sound-sheet <png>` for a visual waveform and camera-ride sheet. |
| `dolly audio import <file> --into <dir>` | Converts any audio file to a 48 kHz stem under `audio/stems/` (`--stem`, `--prompt`, `--tool`, `--seed`) or appends a take to an existing stem (`--take <id> [--activate]`, up to 8 takes). |
| `dolly verify-cues <dir> <media>` | Independently checks a delivered constant-frame-rate MP4/MOV with FFmpeg against the stage's visual cuts/fades, audio onsets, and loudness targets. Writes `verify-cues.json` (`--out`) and exits non-zero on a miss. |
| `dolly mcp <dir> [--attach \| --headless] [--gpu]` | Stdio MCP server (6 Dolly domain tools + 5 Kiln `kiln_*` UI tools). Auto-attaches live to an open `dolly open <dir>` window or falls back cleanly to headless mode (`--gpu` enables offscreen EGL/CGL Studio PNG captures). |
| `dolly inspect <dir>` | Prints the stage summary and the GPU capabilities Dolly sees. |

Run `dolly` with no arguments for the full flag list.

## The studio

`dolly open <dir>` is one window: the picture, a settings panel on the right, and a timeline along the bottom.

- **The picture** shows Film (the finished frame), Stage (where the camera is, in 3D), or Passes (the six steps that build a frame). In Film, click anywhere to focus there, or press `L` for **The Glass Witness** (a live 6× circular optical subpixel loupe showing RGB subpixels and focus sharpness).
- **Live Co-Director:** When `dolly mcp <dir>` attaches to your open studio window, the topbar **Policy Pill** (`Agent: Co-Direct` / `Agent: Inspect`) controls whether connected agents can edit alongside you. Agent batches coalesce into one labeled `Undo` step, focus pulls animate a translucent **Ghost Reticle**, and edits pause cleanly while you drag.
- **The settings panel** shows whatever is selected. Nothing selected: the look of the whole film. A keyframe: its time, camera position, and easing. A sound: its level, filters, and camera ride.
- **The timeline** has one playhead for everything: time and sync cues, the screens the film shows, the camera's keyframes, and the sound. Expand Camera for curves, or Audio for per-stem rows with live meters beside the picture.
- **Amber means "this changes over time".** A setting with an amber diamond is stored on keyframes. Changing it records the new value at the playhead, on the keyframe there or on a new one. Click a grey diamond to start keyframing a setting.
- **Everything can be undone.** Presets apply in one click and offer Undo.
- **Background export** renders from a snapshot taken when you press Export, so you can keep editing. It tracks progress and ETA, can be cancelled, swaps the output atomically on finish, and reports cue-sync and loudness results.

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

Drag numbers sideways or click to type. Hold `Shift` while dragging for fine steps, and double-click a setting's name to reset it.

### Scripted recordings

`dolly open <dir> --record <script.json> --out <film.mp4>` films the real Studio offscreen on a virtual clock. A JSON script drives human input (clicks, drags, keys, typing, wheel on named controls) alongside live MCP calls, piping frames straight from the GPU into `ffmpeg`:

```bash
dolly open my-project --record demo.json --out renders/demo.mp4 --log renders/demo.jsonl --audio
```

| Flag | Does |
| :--- | :--- |
| `--size WxH`, `--dpr F`, `--fps 24\|30\|60` | Window size, pixel ratio, and frame rate (override the script) |
| `--codec h264\|hevc10\|prores4444` | Encoder (`h264` by default) |
| `--audio` / `--no-audio` | Mux the project's soundtrack, trimmed or padded to exact film length |
| `--log <file.jsonl>` | One line per MCP call with the raw response (writes `<file>.failed.jsonl` on failure) |

Recordings run on an isolated private copy so your `stage.json` is never touched, publish `--log` and `--out` atomically, and fail cleanly on unexpected MCP errors (unless an event sets `"expect_error": true`). See [docs/recording.md](docs/recording.md) for the script format and guardrails.

## Using Dolly from an agent

`dolly mcp <dir> [--attach | --headless] [--gpu]` gives an agent the full directing loop: inspect the shot, edit live inside an open Studio window (or headlessly — add `--gpu` for offscreen GPU Studio PNG captures), render, and verify the delivered file. [docs/mcp.md](docs/mcp.md) has setup for Claude Code, Codex, and Cursor, the full tool reference, and common agent pitfalls.

For Claude Code, Codex, Cursor, or any Agent Skills client, install the bundled skill from [`skills/dolly/SKILL.md`](skills/dolly/SKILL.md) (also bundled in Homebrew installs under `$(brew --prefix dolly)/share/dolly/skills/dolly/SKILL.md`):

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

GPU tests skip without a headless EGL/CGL stack, and ffmpeg tests skip without `ffmpeg`/`ffprobe` on `PATH`. CI runs the suite in strict mode on Linux (Mesa llvmpipe) and macOS (`macos-15` arm64), checks formatting, then builds the release binary and smoke-tests `init`, `bounce`, a 1080p still render, `--verify-studio`, and a scripted `--record` run. [CONTRIBUTING.md](CONTRIBUTING.md) covers setup and the PR flow. If you're working with a coding agent, [AGENTS.md](AGENTS.md) has the project invariants (loaded via `CLAUDE.md` and `GEMINI.md` too). Security reports go through [SECURITY.md](SECURITY.md).

## Learn more

- [ARCHITECTURE.md](ARCHITECTURE.md) covers the 5-pass `RGBA16F` shader pipeline, the Kiln `GpuViewport` contract, the Dolly Sound engine, and the milestone plan.
- [`docs/mcp.md`](docs/mcp.md) covers MCP client configuration, live Co-Director controls, and tool schemas.
- [`docs/recording.md`](docs/recording.md) covers scripted offscreen Studio recording (`--record`).
- [`packaging/README.md`](packaging/README.md) covers release tarballs, Homebrew, and Arch AUR packaging.
- [`schemas/stage.v0.3.schema.json`](schemas/stage.v0.3.schema.json) is the current `stage.json` format (adds multi-object `objects[]`, per-object pose keyframes, and shaped objects via `alpha_mode` / `mask`; projects written as [v0.1](schemas/stage.v0.schema.json) and [v0.2](schemas/stage.v0.2.schema.json) still load and stay untouched).

## License

[MIT](LICENSE). Bundled fonts and vendored code are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
