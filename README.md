![Dolly — Turn UI screenshots into macro 3D product films](docs/images/dolly-banner.svg)

# Dolly

[![CI](https://github.com/0xBreadguy/dolly/actions/workflows/ci.yml/badge.svg)](https://github.com/0xBreadguy/dolly/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/0xBreadguy/dolly?style=flat-square&color=e9b44c)](https://github.com/0xBreadguy/dolly/releases/latest)
![Zig 0.17.1](https://img.shields.io/badge/zig-0.17.1-f7a41d?style=flat-square)
[![Kiln v1.2.0](https://img.shields.io/badge/kiln-v1.2.0-8a5cf6?style=flat-square)](https://github.com/0xBreadguy/kiln/releases/tag/v1.2.0)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue?style=flat-square)](LICENSE)

**Turn your app into a close-up 3D product film.**

Point Dolly at a live page or drop in crisp `@3x`/`@4x` screenshots. It puts your UI on a virtual display and films it up close with a real camera lens and a synced soundtrack.
Direct it by hand in the native studio or hand it to an AI agent. It all runs on your own GPU and exports deterministic 4K 60fps video.

[How it works](#how-it-works) · [Inside the studio](#inside-the-studio) · [Install](#install) · [Commands](#commands) · [MCP](#mcp)

<p align="center">
  <img src="docs/images/dolly-preview.webp" alt="Dolly 3D macro reveal render preview" width="840" />
  <br />
  <sub>Rendered directly by <code>dolly render</code> from the built-in <code>macro_reveal</code> preset: RGB subpixel close-up pulling back into a shallow-focus rack.</sub>
</p>

## How it works

A Dolly film starts with your real product. Capture a page, and Dolly can lift its panels off the glass as separate 3D objects, aim the camera at named buttons and dialogs, and cut on the clicks that happened.

```bash
# Record the page, and lift its dialog out as a real 3D layer
dolly capture https://your.app --dir film --clip ui --script clip.json --cursor --foley --layer 'dialog:#dialog:0.1'

# Plan the camera around the clicks and keystrokes
dolly direct film --auto

# Check the whole edit in one image, then render it
dolly render film --cut-sheet film/out/cut-sheet.png
dolly render film --4k --out film/out/film.mp4
```

When the app's layout changes next month, `dolly retake film` records it again with the same settings. Run `dolly direct` again and the camera finds the same elements in their new places, as long as your selectors still match.

The project is a plain folder you can commit to Git: `stage.json`, your frames, and your audio. Recorded clips are lossless and large, so you'll probably want those in `.gitignore`.

## Why Dolly?

<p align="center">
  <img src="docs/images/render-layers.webp" alt="Dolly Live 3D Layer lifted off a clean page with contact shadow, metallic slab edge, softbox sheen, and tilted Scheimpflug focus" width="840" />
  <br />
  <sub>Captured with <code>dolly capture --layer</code> and rendered at 4K: a lifted UI panel with metallic slab thickness, cover glass, contact shadow on the clean page behind it, a three-softbox rig, tilted focus, and 7-blade anamorphic bokeh.</sub>
</p>

### Real panels, lifted off a live app

- **Live 3D layers.** `--layer` records a dialog or sidebar as its own 3D object. For each frame, Dolly briefly hides the element through the browser's Web Animations API and photographs the clean page behind it, so a lifted panel doesn't leave a copy of itself behind.
- **Direction that follows your UI.** Shots in `dolly direct` name elements and moments ("frame the dialog 0.1 s after the Run click") instead of coordinates. `dolly retake` refreshes the footage and its timing, and the same shot list still applies.
- **Full 3D scenes.** A stage holds up to 256 planes (`objects[]`), each with its own position, rotation, and keyframes. Use `alpha_mode` or a `mask` image for logos and other shaped cutouts.
- **Any recorder can join in.** Terminal, simulator, and native recordings import as a [Capture Bundle](docs/capture-bundle.md): one clip and one JSON file that says what happened and where.

### Optics and light that hold up at macro distance

- **A physical lens.** Shallow depth of field, visible RGB LCD or OLED subpixels, glass sheen, and shutter blur. Turn on physical bloom and the glow matches at 1080p and 4K. UI textures are never block-compressed, so small text stays clean.
- **Cinema glass.** Tilt the plane of focus (`tilt_deg`, or `tilt_align_object` to lay it along a panel) so a whole row of UI stays sharp at an angle. Stretch bokeh into anamorphic ovals (`bokeh_anamorphic`), shape it with 5–9 iris blades (`iris_blades`, `iris_rotation_deg`), and pinch it into cat's eyes toward the corners (`cats_eye`). `shoulder_mode: "hue_preserving"` rolls off bright highlights without bleaching saturated color to white.
- **A camera that moves like one.** `through` keyframes carry speed through a waypoint instead of stopping there. `focus_window` lands a focus pull before the camera arrives, and `focus_interp: "diopter"` racks in `1/distance` like a real focus barrel, so blur changes evenly. The key light's color and spread can animate per keyframe, and seeded handheld breathing (`handheld_amount`) adds life that renders the same every time.
- **A small photo studio.** Light the set with up to four softboxes, then add contact shadows and screen glow on the backdrop. Panels can have real edge thickness and a layer of cover glass. Finish with a `.cube` film LUT (a color grade file from tools like Resolve).
- **Sharp titles.** `dolly card` makes title cards that sit flat on top of the finished picture. Lens blur, bloom, and grading never touch the type.

### Sound, checks, and delivery

- **Sound that moves with the picture.** Filters and panning can follow the camera, or a single object as it crosses the frame. The 48 kHz mix is deterministic and leveled to EBU R128, the broadcast loudness standard.
- **The whole edit at a glance.** `--cut-sheet` renders both sides of each cut and the key interactions into one contact sheet, up to 16 frames.
- **Exports you can trust.** When a project has cues or sound, a new video replaces the old file only after its timing and loudness checks pass. `--manifest` records hashes of the stage, every source file, and the output.
- **Every size from one project.** `dolly deliver` renders widescreen, vertical, and square versions, with posters, from one spec. `dolly validate` catches broken projects before you render, and `dolly doctor` checks the machine.

When the film leaves Dolly, it can go further than an MP4. `--hdr pq` (HDR10) or `--hdr hlg` delivers 10-bit BT.2020 video as `hevc10` or `prores4444`, and the cue checks read the picture in its own transfer. Stills and posters stay SDR PNGs, so one HDR stage still gives you a normal thumbnail. `--otio` writes an OpenTimelineIO (`.otio`) timeline next to the film, with the master or separate stems on their own tracks and your cues as markers, so you can keep editing in DaVinci Resolve. And the `0xBreadguy/dolly@v0.7.0` GitHub Action validates, renders, cut-sheets, and cue-checks a stage on every pull request, then uploads the results ([docs/github-action.md](docs/github-action.md)).

## Inside the studio

`dolly open <dir>` puts the picture, the settings panel, and one timeline for screens, camera keyframes, and sound in a single native window.

<p align="center">
  <img src="docs/images/studio-audio.webp" alt="Dolly Studio with unified timeline, sound rows, live level meters and EBU R128 loudness readout" width="100%" />
  <br />
  <sub>The one-timeline studio with sound rows expanded, real-time meters beside the picture, camera-ride modulation, and live EBU R128 loudness targets.</sub>
</p>

| | |
| :---: | :---: |
| ![Dolly Studio Film view with macro lens controls and Glass Witness loupe](docs/images/studio-film.webp)<br />**Film view and Glass Witness:** live 60fps preview with click-to-focus, 6× optical subpixel loupe (`L`), Live Co-Director Policy Pill, and lens/surface controls. | ![Dolly Studio 3D Stage view with camera frustum and path](docs/images/studio-stage.webp)<br />**3D Stage view:** orbit the virtual display to inspect the camera frustum, focus plane, and amber keyframe path. |
| ![Dolly Studio keyframe editor and camera curves](docs/images/studio-key.webp)<br />**Keyframe and curve editing:** edit keyframe timing, easing, exact coordinates, and animated camera curves. | ![Dolly Studio 6-up shader pass breakdown](docs/images/studio-passes.webp)<br />**6-up Passes view:** inspect every step of the render pipeline live: Scene, Depth, Blur amount, Lens blur, Glow, and Final. |

## What comes out

| | |
| :---: | :---: |
| ![Macro 3D render still showing RGB LCD subpixels and shallow depth of field](docs/images/render-macro.webp)<br />**4K macro stills and 60fps films:** lossless UI planes, physical RGB subpixel stripes, and smooth optical bokeh. | ![Deterministic Dolly Sound Sheet showing waveforms, cues, camera ride and loudness](docs/images/sound-sheet.png)<br />**Inspectable Sound Sheet:** `dolly bounce --sound-sheet` draws every stem waveform, sync cue, camera-ride curve, and loudness trace so you (or an agent) can review the mix without listening. |

## Install

Dolly runs natively on **macOS** (OpenGL 4.1 Core + CGL) and **Linux** (EGL + GLES 3.x). Prebuilt binaries and Homebrew cover **Apple Silicon macOS** and **Linux (`x86_64` / `aarch64`)**; Intel Macs build from source.

```bash
brew install 0xBreadguy/tap/dolly
dolly doctor --capture
```

Homebrew installs `dolly` (with bundled `SDL3`, `libpng` on macOS, and the agent skill) alongside `ffmpeg`. `dolly doctor` checks the GPU and `ffmpeg`, and `--capture` also checks for the Node 26 and Chromium or Chrome that `dolly capture`, `retake`, and `card` need. Set `DOLLY_BROWSER` if your browser isn't on `PATH` or in a standard location.

### Let your agent set it up

Paste this into Claude Code, Codex, or Cursor:

```text
Install Dolly (https://github.com/0xBreadguy/dolly) with `brew install 0xBreadguy/tap/dolly`
and its skill with `npx skills add 0xBreadguy/dolly`. Run `dolly doctor --capture` and fix
anything it reports. Then read the Dolly skill, ask me which page of my app to film, and make
a 10-second film of it. Show me the cut sheet before you render the final video.
```

<details>
<summary><strong>Prebuilt archives (no Homebrew)</strong></summary>

Download a standalone tarball (`macos-arm64`, `linux-x86_64`, or `linux-aarch64`) from [GitHub Releases](https://github.com/0xBreadguy/dolly/releases), and swap `vX.Y.Z` for the version you downloaded. You only need `ffmpeg` on `PATH` (plus standard Mesa EGL/GLES3 and `libpng16` on Linux):

```bash
tar -xzf dolly-vX.Y.Z-macos-arm64.tar.gz
./dolly-vX.Y.Z-macos-arm64/bin/dolly --version
```

Each release also generates a Homebrew formula (`dolly.rb`) and Arch AUR `dolly-bin` `PKGBUILD`/`SRCINFO`; see [`packaging/README.md`](packaging/README.md).

</details>

<details>
<summary><strong>Build from source (Intel Macs or hacking on Dolly)</strong></summary>

You'll need:

- Zig `0.17.1` from [ziglang.org/download](https://ziglang.org/download/), or `mise install` (pinned in [`mise.toml`](mise.toml))
- **macOS:** Xcode Command Line Tools (`OpenGL.framework` is built in) plus `brew install libpng sdl3 ffmpeg` (both `/opt/homebrew` and Intel `/usr/local` paths are wired in `build.zig`)
- **Linux:** Mesa EGL + GLES3 (`libEGL`, `libGLESv2`), `libpng16`, `zlib`, `SDL3`, and `ffmpeg`
- **Optional (browser capture and cards):** Node 26 + Chromium or Chrome

[Kiln](https://github.com/0xBreadguy/kiln) (the UI and GPU host) is pinned in `build.zig.zon`, so Zig fetches it automatically on the first build:

```bash
zig build -Doptimize=ReleaseFast
```

The binary lands at `./zig-out/bin/dolly`.

</details>

### Make your first film

You don't need an app to try it. The starter project comes with sample frames and a score:

```bash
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

Rendering doesn't need a display. `dolly render`, `deliver`, `bounce`, and `mcp` all run headless via CGL on macOS or EGL on Linux (including over SSH on Linux or in CI on Mesa's software renderer with `LIBGL_ALWAYS_SOFTWARE=1 EGL_PLATFORM=surfaceless`).

## Commands

**Get footage in**

| Command | What it does |
| :--- | :--- |
| `dolly init <dir>` | Scaffolds `stage.json` and sample `@4x` frames. Supports `--preset` (`macro_reveal`, `cinematic_orbit`, `focus_rack`, `hero_tilt`), `--scored`, `--duration <sec>` (`2–600`, or `2–300` with `--scored`), and `--fps 24\|30\|60`, scaling keyframes, cues, and starter stems onto the frame grid. |
| `dolly capture <url\|file.html> --dir <dir>` | Captures a page through headless Chromium (`--scale 3\|4`, `--size WxH`, `--wait-ms`, `--gpu`) as stills or a deterministic virtual-clock clip (`--script`, `--clip <id>`, `--fps 24\|30\|60`, `--cursor`, `--foley`, `--clock virtual\|realtime`, `--clip-codec png\|libx264rgb`). Clips come with frame-exact interaction cues (`ix.*`) and an `.events.json` file of element positions. It merges into an existing project, or into one object with `--object <id>`, and never touches frames you edited. |
| ↳ layers and privacy | `--layer <id:selector[:lift_m[:crop\|rgba]]>` records an element as its own 3D object. `--mask <selector[=#hex]>` covers private UI before each picture is taken. `--transparent` keeps the page background clear. |
| ↳ page setup | `--storage-state <json>` loads a saved login, and `--color-scheme light\|dark`, `--locale <tag>`, and `--timezone <tz>` set what the page sees. Logins are never written to the project. |
| `dolly retake <dir>` | Repeats the saved capture after the app changes and keeps your camera, sound, and looks. Options: `--url`, `--storage-state`, `--clip <id>`, `--object <id>`, `--gpu`. Put masks in the capture script if you plan to retake, because a capture that used `--mask` doesn't save its recipe. |
| `dolly card --text <str> --out <png>` | Renders a title card (`--subtitle`, `--font sans\|mono\|serif\|<css>`, `--color`, `--bg transparent\|<#hex>`, `--font-size`, `--size`, `--scale 3\|4`). Add `--into <dir>` with `--id`, `--at <sec>`, and `--duration <sec>` to place it in a film with fades. |
| `dolly audio import <file> --into <dir>` | Converts any audio file to a 48 kHz stem under `audio/stems/` (`--stem`, `--prompt`, `--tool`, `--seed`) or appends a take to an existing stem (`--take <id> [--activate]`, up to 8 takes). |

**Direct**

| Command | What it does |
| :--- | :--- |
| `dolly open <dir>` | Opens the 60fps native Studio with two-way `stage.json` sync and an occlusion-safe live MCP socket (plus an App Nap opt-out on macOS). Also supports `--verify-studio <out>` for headless Studio screenshots and `--record <script.json> --out <film.mp4>` for scripted offscreen recordings. |
| `dolly direct <dir>` | Writes camera keyframes from a shot list (`--script shots.json`) or plans them from the recorded interactions (`--auto`). `--bundle <dir> [--at <sec>]` imports a [Capture Bundle](docs/capture-bundle.md) first, and `--events <events.json>` picks a specific events file. It replaces existing camera keyframes, so preview with `--dry-run` or write elsewhere with `--out-stage <path>`. |
| `dolly meta <dir>` | Reads or atomically updates `stage.json` metadata (`--duration`, `--fps 24\|30\|60`, `--seed`, `--name`, `--json`) without touching keyframes or styles, warning on stderr if timeline items fall past the new end. |
| `dolly mcp <dir> [--attach \| --headless] [--gpu]` | Stdio MCP server (6 Dolly domain tools + 5 Kiln `kiln_*` UI tools). Auto-attaches live to an open `dolly open <dir>` window or falls back cleanly to headless mode (`--gpu` enables offscreen EGL/CGL Studio PNG captures). |

**Render and deliver**

| Command | What it does |
| :--- | :--- |
| `dolly render <dir>` | Renders stills (`--still`, `--frame`), frame ranges (`--frames a..b` or `a..=b`), or full video at `--4k`/`--1080p`/`--size`, with `--taps <1..256>`, `--mode film\|stage\|passes\|sound\|cut_sheet`, `--codec h264\|hevc10\|prores4444\|png-seq` (`--transparent` on `prores4444`/`png-seq`), `--cache`/`--cache-dir`, `--stems`, `--remux`, `--stage-file`, and `--progress`. |
| ↳ HDR and handoff | `--hdr sdr\|pq\|hlg` picks the transfer (overriding `film.hdr_transfer`). PQ and HLG need `--codec hevc10` or `prores4444` and an opaque background. `--otio <path>` writes an OpenTimelineIO timeline for the video (with stems when you pass `--stems`), and `--otio-file-urls` writes absolute `file://` URLs instead of relative paths. |
| ↳ review and proof | `--cut-sheet <png>` draws the contact sheet, and `--cut-sheet-report <json>` adds focus, speed, and timing for each tile. `--manifest <path>` records hashes, settings, and check results for a still or video. |
| ↳ safe publishing | Cue and loudness checks run automatically when the stage has cues or audio (`--verify-cues`/`--no-verify-cues`). A failed check leaves the previous file alone unless you pass `--publish-on-verify-fail`, and still exits non-zero. |
| `dolly otio <dir> <video>` | Writes an `.otio` timeline for a film you already rendered (`--out`, default `<video>.otio`). Options: `--stems`, `--master-audio <wav>`, `--frames <a..b>`, `--audio-range full\|trimmed`, `--file-urls`, `--stage-file`. |
| `dolly deliver <dir> --spec <deliverables.json>` | Renders every target in a spec: size, codec, HDR transfer, frame range, poster, manifest, and `.otio` timeline. Output paths are checked for collisions before anything renders. Options: `--only <id1,id2>`, `--dry-run`, `--json`. |
| `dolly bounce <dir>` | Bounces the soundtrack to a deterministic 48 kHz `master.wav` (`--out`) with an EBU R128 loudness report. Add `--stems` for per-stem WAVs and `--sound-sheet <png>` for a visual waveform and camera-ride sheet. |

**Check**

| Command | What it does |
| :--- | :--- |
| `dolly validate <dir>` | Checks `stage.json` and every file it uses, without a GPU: missing media, mismatched shapes, bad LUTs or WAVs, broken references, and items past the end. `--strict` fails on warnings too, and `--json` is for scripts. |
| `dolly verify-cues <dir> <media>` | Independently checks a delivered constant-frame-rate MP4/MOV with FFmpeg against the stage's visual cuts/fades, audio onsets, and loudness targets. Use `--frames <a..b>` for a partial render. Writes `verify-cues.json` (`--out`) and exits non-zero on a miss. |
| `dolly doctor` | Checks that this machine can render and encode, with a fix for each failure. Add `--capture` for the browser tools and `--json` for scripts. |
| `dolly inspect <dir>` | Prints the stage summary and the GPU capabilities Dolly sees. `--json` prints the stage summary as JSON (add `--gpu` to include GPU details). |

A deliverables spec is short. Every target renders again from the stage instead of being cropped from another export. A vertical frame sees less of the sides, so check a still at that size first:

```json
{ "targets": [
  { "id": "wide", "out": "out/film.mp4", "size": "3840x2160", "manifest": "out/film.manifest.json",
    "poster_frame": 120, "poster_out": "out/poster.png" },
  { "id": "vertical", "out": "out/film-vertical.mp4", "size": "1080x1920" },
  { "id": "hdr", "out": "out/film-hdr.mov", "size": "3840x2160", "codec": "prores4444",
    "hdr_transfer": "pq", "otio": true }
] }
```

`"otio": true` writes `film-hdr.otio` next to that target's video.

Run `dolly` with no arguments for the full flag list.

## Studio controls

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

## MCP

`dolly mcp <dir> [--attach | --headless] [--gpu]` gives an agent the full directing loop. It can look at the shot, edit it live in your open Studio window or headlessly, render a cut sheet or a film, and check the delivered file. Agents can add, change, and delete objects, clips, keyframes, looks, and cues. Live edits are undoable. Headless, add `--gpu` for offscreen Studio PNG captures.

```bash
claude mcp add dolly -- dolly mcp /path/to/my-stage
```

[docs/mcp.md](docs/mcp.md) has setup for Claude Code, Codex, and Cursor, the tool reference, and common agent pitfalls.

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
- [`docs/capture-bundle.md`](docs/capture-bundle.md) covers importing recordings from other tools, and the `shots.json` format for `dolly direct`.
- [`docs/github-action.md`](docs/github-action.md) covers the GitHub Action for headless review films and multi-target delivery in CI.
- [`schemas/stage.v0.5.schema.json`](schemas/stage.v0.5.schema.json) is the current `stage.json` format. Projects written as [v0.1](schemas/stage.v0.schema.json), [v0.2](schemas/stage.v0.2.schema.json), [v0.3](schemas/stage.v0.3.schema.json), and [v0.4](schemas/stage.v0.4.schema.json) still load, and Dolly leaves their version alone until you use a newer feature.

## License

[MIT](LICENSE). Bundled fonts and vendored code are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
