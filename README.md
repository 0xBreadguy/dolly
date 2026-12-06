```text
     __      ____
 ___/ /___  / / /_ __
/ _  / _ \/ / / // /
\_,_/\___/_/_/\_, /
             /___/
```

# Dolly

![Zig 0.14.1](https://img.shields.io/badge/zig-0.14.1-f7a41d?style=flat-square)
![GLES 3.1](https://img.shields.io/badge/GLES-3.1%20HDR-2ea44f?style=flat-square)
![License: MIT](https://img.shields.io/badge/license-MIT-blue?style=flat-square)

Local **3D UI cinema stage & deterministic 4K renderer**—turning `@2x`/`@4x` UI screenshots into macro 3D product films with RGB LCD/OLED subpixel structure, physical depth of field, glass sheen, separable bloom, and filmic grading.

No hosted SaaS. Just a Git-native project folder (`stage.json` + `frames/*.png`), a native GLES 3.1/3.2 HDR shader stack, and native `ffmpeg` output.

## Quickstart

Requires Zig `0.14.1`, `ffmpeg`, SDL3, Mesa/EGL + GLES3 (`libEGL`, `libGLESv2`), `libpng16`, and `node` + Chromium (optional, for `dolly capture`).

```bash
# Build dolly
zig build -Doptimize=ReleaseFast

# Scaffold a project with built-in @4x sample UI frames
./zig-out/bin/dolly init demo-stage

# Render a 4K macro still + 6-up shader breakdown contact sheet
./zig-out/bin/dolly render demo-stage --4k --still 0.0 --out demo-stage/out/macro-4k.png
./zig-out/bin/dolly render demo-stage --4k --mode passes --still 0.0 --out demo-stage/out/passes-4k.png

# Render the full 4K 60fps MP4 via native ffmpeg
./zig-out/bin/dolly render demo-stage --4k --out demo-stage/out/film-4k.mp4
```

## Commands

| Command | Status | What it does |
| :--- | :---: | :--- |
| `dolly init <dir>` | Live | Scaffolds `stage.json` + crisp procedural `@4x` UI sample frames |
| `dolly capture <url>` | Live | Headless `@3x`/`@4x` CDP URL & scripted multi-state UI capture into `frames/` + `stage.json` |
| `dolly open <dir>` | Live | Native 60fps Kiln studio UI (`Film` / `Stage` / `Passes` / `Sound`, 3D Stage gizmos, 12-slider inspector, click-to-focus, SDL3 stem playback, two-way `stage.json` sync) |
| `dolly render <dir>` | Live | Headless deterministic virtual-clock render (`--4k`, `--still`, `--mode film\|stage\|passes`, BT.709 `MP4` / `ProRes 4444`) + auto cue verification |
| `dolly verify-cues <dir> <media>` | Live | Independent FFmpeg post-export visual cut & audio-beat sync verifier (`verify-cues.json`) |
| `dolly mcp <dir>` | Live | Native stdio JSON-RPC 2.0 MCP (`get_stage` / `snapshot` / `act` / `seek` / `render` / `verify_cues`) |
| `dolly bounce <dir>` | Live | Deterministic 48 kHz f32 stem bounce, camera-ridden modulation (`f`), EBU R128 loudness report & `--sound-sheet` |
| `dolly audio import <file>` | Live | Converts any external audio file to 48 kHz f32 WAV under `audio/stems/` with SHA-256 & prompt provenance |

## Tests

```bash
zig build test                              # whole suite (src/tests.zig)
zig build test -Dtest-filter=M4a            # only tests whose names contain "M4a"
DOLLY_TEST_STRICT=1 zig build test          # fail, don't skip, when EGL or ffmpeg is missing
```

GPU tests skip without a headless EGL/GLES stack, and ffmpeg tests skip without `ffmpeg`/`ffprobe` on `PATH`. CI runs the suite in strict mode on Mesa llvmpipe (`LIBGL_ALWAYS_SOFTWARE=1 EGL_PLATFORM=surfaceless`).

## Architecture

See [ARCHITECTURE.md](ARCHITECTURE.md) for the fixed 5-pass `RGBA16F` shader pipeline, Kiln (`../kiln`) `GpuViewport` contract, Milestone 4 **Dolly Sound** engine specification, and [schemas/stage.v0.schema.json](schemas/stage.v0.schema.json) for the `stage.json` v0.1 format.
