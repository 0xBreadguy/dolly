# AGENTS.md

Working notes for coding agents (and humans) changing Dolly. Read this before editing. [ARCHITECTURE.md](ARCHITECTURE.md) has the full spec; this file is the short version plus the rules that are easy to break by accident.

If you want to *use* Dolly to make a film from an agent rather than change its code, see [docs/mcp.md](docs/mcp.md).

## What this is

Dolly turns UI screenshots into macro 3D product films. It's a Zig CLI plus a native studio app. It renders with a fixed GLES 3.x / OpenGL 4.1 Core HDR pipeline, mixes audio with a deterministic pure-CPU 48 kHz engine, and hands encoding to an external `ffmpeg`. The UI and GPU host is [Kiln](https://github.com/0xBreadguy/kiln) (`v1.2.0`), a separate repo pinned in `build.zig.zon`.

Supports **Linux** (EGL + GLES 3.x) and **macOS** (CGL + OpenGL 4.1 Core; tested on Apple Silicon arm64 in CI).

## Toolchain

- **Zig 0.17.1.** `mise install` picks it up from `mise.toml`, or download it from ziglang.org. Don't "fix" errors that come from a different Zig version by rewriting build code; check `zig version` first.
- System libraries:
  - **Linux:** EGL, GLESv2, libpng16 and zlib for everything; SDL3 only for the desktop binary.
  - **macOS:** `OpenGL.framework` (from Xcode Command Line Tools), `libpng` and `zlib` for everything; `sdl3` for the desktop binary (`brew install libpng sdl3 ffmpeg`).
- Runtime tools: `ffmpeg` and `ffprobe` (the tests use them too); Node 26 + Chromium/Chrome only for `dolly capture`.

## Commands

```bash
zig build test                    # all tests (src/tests.zig), no display needed
zig build test -Dtest-filter=M4a  # only tests whose names contain "M4a"
DOLLY_TEST_STRICT=1 zig build test --summary all   # what CI runs: missing GPU context or ffmpeg fails instead of skipping
zig build -Doptimize=ReleaseFast  # desktop binary at zig-out/bin/dolly (needs SDL3)
zig build tear-host && tear test test/tear/dolly_mcp.tear.ts  # opt-in CPU-only Co-Director MCP model test (requires `tear` + Bun)
zig fmt --check build.zig build.zig.zon src   # CI fails on unformatted code
```

No GPU or display? Use Mesa's software renderer, same as CI:

```bash
export LIBGL_ALWAYS_SOFTWARE=1 EGL_PLATFORM=surfaceless
```

Quick end-to-end smoke after building:

```bash
./zig-out/bin/dolly init /tmp/stage --scored
./zig-out/bin/dolly bounce /tmp/stage --sound-sheet /tmp/stage/out/sound-sheet.png
./zig-out/bin/dolly render /tmp/stage --1080p --still 0.0 --taps 32 --out /tmp/stage/out/still.png
./zig-out/bin/dolly open /tmp/stage --verify-studio /tmp/stage/out/studio   # headless studio screenshots
```

## Where things live

| Path | What's there |
| :--- | :--- |
| `src/main.zig` | CLI parsing and dispatch for every subcommand |
| `src/project/` | `stage.json` model and schema upgrades (`stage.zig`), timeline evaluation (`timeline.zig`), two-way file sync (`watcher.zig`) |
| `src/renderer/` | The fixed 5-pass pipeline, shaders, lens math, gizmos, textures, video-as-state decoding |
| `src/studio/` | `dolly open`: app state, input and the occlusion-aware window loop (`app.zig`), settings panel, timeline, floating panels, background export (`export_job.zig`), viewport bridge, `--verify-studio`, scripted offscreen recording (`recorder.zig`, `--record`), macOS App Nap guard (`macos_activity.zig`) |
| `src/audio/` | Sources, DSP, camera-ride modulation, the offline mixer, BS.1770-4 loudness, SDL3 playback |
| `src/export/` | Headless render loop, GPU readback into `ffmpeg`, audio mux, post-export cue verifier |
| `src/capture/` | Embedded Node CDP script for `dolly capture` |
| `src/agent/` | Isolated `kiln-agent` adapter (`bridge.zig`, live Unix-socket Studio bridge) and shared domain commands (`domain.zig`) |
| `src/mcp/server.zig` | Unified stdio MCP server on `kiln-agent.McpServer` (6 Dolly `CustomTool`s + 5 built-in `kiln_*` tools, live auto-attach + headless fallback) |
| `src/tests.zig` | Every test, plus the `TestProject` temp-dir helper. There are no separate test files or golden-image directories |
| `schemas/` | JSON Schemas for `stage.json` v0.1 and v0.2 |

## Rules that matter

These are the project's invariants. Breaking one usually passes the compiler and fails much later, so treat them as hard constraints.

1. **One render graph.** `dolly open` and `dolly render` run the same `renderer/pipeline.zig`. Preview and final differ only in resolution, DoF tap count and clock stepping. Don't add a preview-only or export-only shading path.
2. **Determinism.** Pixels, audio and timeline are pure functions of `(stage, frame or sample index, fps, meta.seed)`. Never read wall-clock time in shaders, DSP or timeline code. Keep `f64` phase accumulators and fixed summation order, and don't enable fast-math. Per-stem seeds come from `meta.seed ^ hash(stem.id)`; keep it that way so adding a stem doesn't change the others.
3. **One audio engine.** `audio/mixer.zig`'s offline bounce feeds both export and studio playback. No realtime DSP graph, and no audio device in `render`, `bounce` or `mcp`.
4. **Lossless UI textures.** UI planes stay uncompressed RGBA8/sRGB8. Block compression (ETC2/BCn) is banned on them because it rings on 1px text.
5. **Schema changes are migrations.** `stage.zig` loads a fixed version set and upgrades old shapes in memory, and `saveAtomic` must not rewrite an untouched older project into a newer version. If you change the format, update the matching file in `schemas/`, §3/§6.2 of `ARCHITECTURE.md`, and add a round-trip test. `solo` is session-only and must never be written to `stage.json`.
6. **Kiln is pinned.** Bump it with `zig fetch --save=kiln "git+https://github.com/0xBreadguy/kiln#<tag>"`, which rewrites both the `url` and the `hash` in `build.zig.zon`. For local Kiln work you can temporarily use `.path = "../kiln"`, but never commit that. When bumping Kiln, re-check `build.zig`'s macOS `addMacosSearchPaths` assumption (it avoids duplicating `/opt/homebrew` and `/usr/local` already added by `kiln_build.linkDesktop`).
7. **Headless writes go through Kiln's output dir.** Since Kiln v0.4.0, `HeadlessDriver` writes are confined to `SessionConfig.output_dir` and reject absolute paths. Pass the directory and relative file names.
8. **Respect the non-goals.** No Web Audio, plugin hosting, MIDI or BPM grids, arbitrary node graphs, or in-app AI generation. The full list is in `ARCHITECTURE.md` §6.5. If a change needs one of these, raise it before building it.

## Checking your work

Dolly is built so agents can verify output without eyes or ears. Use the artifacts, not just the exit code:

- **Look at the images.** `--mode passes` renders a 6-up breakdown (Scene, Depth, CoC, DoF, Bloom, Final), `--mode stage` shows the 3D gizmos, and `--verify-studio` screenshots ten studio states (film, the Glass Witness subpixel loupe, a selected keyframe, the presets menu, stage, passes, sound rows, the export panel idle and mid-export, and a film with no soundtrack) and fails if undo, a preset or save-back misbehaves. Open the PNGs.
- **Read the audio report.** `dolly bounce` writes `out/audio/report.json` with LUFS, true peak, per-stem energy, ride utilisation, hit salience and lint flags (`inaudible_stem`, `ride_stuck`, `tail_truncated`, `clipping`...). `--sound-sheet` / `--mode sound` draws the waveforms and ride curves.
- **Verify the delivered file.** `dolly verify-cues <dir> <media>` checks the actual MP4/MOV with ffmpeg and writes `verify-cues.json`.
- **Prove determinism when you touch audio or rendering.** Two bounces of the same stage must produce the same `master_sha256`; the existing tests cover this, so keep them green rather than loosening them.

Add a test in `src/tests.zig` for behaviour you change. Name it after the area or milestone, like the existing ones (`"M4a: ..."`, `"capture CLI flags ..."`). Prefer tests that assert outcomes (hashes, loudness, cue timing, round-trips) over tests that restate the implementation.

## Commits and PRs

- Conventional commits, scoped by milestone or area: `feat(m4b): ...`, `fix(render): ...`, `docs(roadmap): ...`, `chore(kiln): ...`.
- Keep `zig build test` (in strict mode) and `zig fmt --check` green; CI runs both, plus a release build and smoke render.
- Fill in the PR template's checklist, and attach stills, sound sheets or reports when output changes.
- Update `README.md` when you add or change a CLI flag, and `docs/mcp.md` when you change an MCP tool.

## Gotchas

- GPU and ffmpeg tests **skip** when a headless EGL/CGL context or `ffmpeg` is missing, so a green local run can hide them. Run with `DOLLY_TEST_STRICT=1` and `--summary all` before claiming a render or audio change passes.
- GitHub's macOS runners have no GPU, so CI renders with Apple's Software Renderer. That renderer can drop perspective-projected UI triangles that cross the clip volume ([#17](https://github.com/0xBreadguy/dolly/issues/17)), so `clipPlaneQuadToFrustum` in `renderer/pipeline.zig` clips the UI plane to the whole camera frustum on the CPU, inset by `FRUSTUM_GUARD_REL`, before it is drawn. Keep new perspective scene geometry inside the clip volume the same way. To reproduce a software-renderer problem on a GPU Mac, use the probe in [docs/issue-17-investigation.md](docs/issue-17-investigation.md) and run the compiled test binary directly.
- On macOS, OpenGL 4.1 Core shaders use `#version 410 core` (via `shaders.GLSL_HEADER`), and `textures.zig` allocates mip chains with `glTexImage2D` instead of `glTexStorage2D` (OpenGL 4.2). Keep every fullscreen draw bound to a VAO, and avoid duplicate `LC_RPATH` entries in `build.zig` (macOS `dyld` aborts on duplicates).
- The first build fetches Kiln (`v1.2.0`) and bakes the studio font atlas. The `[kiln-bake-atlas]` summary line on stdout (from Kiln `v0.5.0+`) is normal output, not an error.
- MCP tool paths (`png_path`, `out_path`, `report_path`) resolve against the server's working directory, not the project folder.
- `dolly capture` adds `--no-sandbox` only when running as root or when `DOLLY_NO_SANDBOX=1` is set; set `DOLLY_BROWSER` if Chromium isn't on `PATH`.
