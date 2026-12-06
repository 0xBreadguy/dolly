# Contributing to Dolly

Thanks for wanting to help. Bug reports, fixes, new shots and presets, docs, and ports to other platforms are all welcome.

## Before you start

- For anything bigger than a bug fix, open an issue first so we can agree on the shape before you sink time into it.
- Skim [AGENTS.md](AGENTS.md). It's written for coding agents, but it's also the shortest list of the rules that keep Dolly deterministic (one render graph, no wall-clock time, lossless UI textures, schema migrations).
- Check the non-goals in [ARCHITECTURE.md](ARCHITECTURE.md) §6.5. Dolly deliberately isn't a DAW or a node-graph compositor.

## Setup

Dolly runs natively on Linux and macOS and needs **Zig 0.14.1 exactly**. If you use [mise](https://mise.jdx.dev), run `mise install` in the repo (it'll ask you to `mise trust` the config the first time). Otherwise download 0.14.1 from [ziglang.org](https://ziglang.org/download/).

System packages:

```bash
# macOS (Homebrew)
brew install libpng sdl3 ffmpeg

# Arch
sudo pacman -S mesa libpng zlib ffmpeg sdl3

# Debian / Ubuntu
sudo apt install libegl1-mesa-dev libgles2-mesa-dev libgl1-mesa-dri libpng-dev zlib1g-dev ffmpeg pkg-config
```

SDL3 is only needed for the desktop binary and `dolly open`. Debian 13 and Ubuntu 25.04+ package it as `libsdl3-dev`; on Ubuntu 24.04, build it from source the way [CI does](.github/workflows/ci.yml). On macOS, Xcode Command Line Tools provide `OpenGL.framework` (OpenGL 4.1 Core + CGL); note that Zig 0.14.1's Mach-O linker expects `arm64-macos` entries in SDK `.tbd` stubs (present in macOS 13–15 SDKs / Xcode 16). For `dolly capture` you'll also want Node 26 and Chromium or Chrome.

## Build, test, format

```bash
zig build test                                # no display needed
zig build test -Dtest-filter=M4a              # just the tests whose names match
DOLLY_TEST_STRICT=1 zig build test            # fail instead of skipping GPU/ffmpeg tests
zig build -Doptimize=ReleaseFast              # desktop binary
zig fmt build.zig build.zig.zon src           # CI checks formatting
```

GPU tests skip when there's no headless EGL/CGL context and ffmpeg tests skip without `ffmpeg` on `PATH`, so use strict mode when you change rendering or audio. On Linux without a GPU, `export LIBGL_ALWAYS_SOFTWARE=1 EGL_PLATFORM=surfaceless` runs everything on Mesa's software renderer, which is what Linux CI does.

## Making a change

1. Branch from `master`.
2. Add or update a test in `src/tests.zig` for the behaviour you changed. Tests that check outcomes (hashes, loudness, cue timing, round-trips) are the most useful.
3. If the output changes, render before/after stills or a sound sheet and attach them to the PR.
4. Update the docs that describe what you touched: `README.md` for CLI flags, `docs/mcp.md` for MCP tools, `schemas/` and `ARCHITECTURE.md` for `stage.json`.
5. Use conventional commit messages scoped by area or milestone, like `fix(render): ...` or `feat(sound): ...`.
6. Open a PR and fill in the template. CI runs formatting, the tests, a release build and a smoke render.

## Using AI agents

Totally fine. Most agents read [AGENTS.md](AGENTS.md) on their own; Claude Code and Gemini CLI pick it up through `CLAUDE.md` and `GEMINI.md`. Review what your agent wrote, and make sure the checks in the PR template were actually run. You're responsible for the change either way.

## Assets and licensing

By contributing you agree your work is released under the [MIT license](LICENSE). If you add fonts, images, audio or vendored code, they need a compatible license, and they go in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). Sample content should be original rather than screenshots of real products.

## Security

Please don't file security problems as public issues. See [SECURITY.md](SECURITY.md).
