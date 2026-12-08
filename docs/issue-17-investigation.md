# Issue #17: missing UI triangles on Apple's software renderer

Investigation and proposed resolution for [#17](https://github.com/0xBreadguy/dolly/issues/17), 2026-12-08.
Source revision: `2afd4b831db1ddd33a8df25f56eb5b2aad77031c` (v0.3.1).

**Recommendation:** extend Dolly's CPU geometry clipping from the near plane to the full camera frustum. A diagnostic prototype fixes both affected film tests on the locally forced Apple Software Renderer. This document and its probe are investigation artifacts; the production renderer and test exceptions are unchanged.

## Finding

The observed corruption starts in Pass 1: a UI triangle disappears and exposes the backdrop. It is already visible in a synchronous CPU `glReadPixels` capture immediately after the UI draw, before DoF, bloom, film grading, PBO readback, or ffmpeg. The apparent stale frames are therefore not solely an export/readback problem.

The current `clipQuadToNearPlane` in [pipeline.zig](../src/renderer/pipeline.zig) clips only the near plane. Moving macro shots still submit triangles crossing the side planes of the clip volume. CPU clipping those submitted triangles against all six planes, with a small inward margin, removes the missing regions. This strongly localizes the problem to the software renderer's handling of clipped UI geometry. A standalone driver-only reproducer has not yet been reduced, so the exact internal driver defect remains unproven.

Frame 13 of the same moving-camera hard-cut fixture, before and after prototype clipping:

| Original | Clipping prototype |
| --- | --- |
| ![Original frame: a dark diagonal region replaces half of the bright UI plane](images/issue-17-before.png) | ![Prototype frame: the bright UI plane covers the full view](images/issue-17-after.png) |

The separate [raw Pass 1 capture](images/issue-17-scene.png) shows the same missing triangle before post-processing.

## Controlled evidence

Local environment: Apple M4 Pro, macOS 27.2.1 (26B131), Zig 0.17.1, Kiln v1.1.0. A process-local CGL interposer selects `kCGLRendererGenericFloatID`; the resulting context reports `Apple Software Renderer`, `4.1 APPLE-24.0.2`. No system renderer settings or dependency sources were changed.

The moving-cut fixture follows the segment-cache test: 48 frames at 24 fps, 256×144 output, 16 DoF taps, dark and bright solid UI textures, a cut at 0.5 s, and three camera positions from `(-0.1, 0, 1.3)` to `(0.15, 0.04, 1.55)`. The standalone export omits audio; the existing segment-cache test retains it.

| Experiment | Result |
| --- | --- |
| Original pipeline, Apple software renderer | Reproduces the CI frame-change sequence, including `0.77661 → 0.38801 → 0.71832` around the cut; `flash_where_transition_expected` |
| `glFinish` before and after every draw | Same decoded RGB SHA-256 as the broken baseline |
| Orphan VBO storage before each `glBufferSubData` | Same decoded RGB SHA-256 as the broken baseline |
| Submit each UI triangle as a separate draw | Same decoded RGB SHA-256 as the broken baseline |
| Synchronous capture after the UI draw | Missing triangle already present in the scene FBO |
| Full CPU frustum clipping | Cut passes at 0 ms; no missing diagonal region in inspected frames |
| Repeat clipped software export | Identical decoded RGB frames |
| Original pipeline, M4 Pro hardware renderer | Cut passes at 0 ms |

The baseline and three ineffective interventions decode to SHA-256 `75b6234bca3209f4500e44c6850457e643aeaed4bf21212fc0d9507bbd2dda53`. The clipped software output decodes to `0cc4588a3b5594e64549b00cc6d905449467d580978a442af60e8f52a84af244`.

Across all 48 frames, clipped software versus original hardware has a mean absolute RGB8 channel difference of 0.375 and a maximum of 6. These are fixture-specific cross-renderer comparisons, not a proposed universal image tolerance.

Both affected test binaries were also run directly with `DOLLY_TEST_STRICT=1`, the forced software renderer, and the clipping prototype. Both exited 0 with no skips:

- `Phase 3: 1-second closed-GOP segment cache ...`: cold, warm, and corrupt-segment recovery checks pass without frame-exception messages.
- `WS-C: hard cuts land on the frame and scaled starters pass verify-cues`: the stationary cut and the `macro_reveal` 6 s/24 fps, `cinematic_orbit` 2 s/60 fps, and `hero_tilt` 8 s/30 fps sweep pass without frame-exception messages.

The unmodified software sweep prints failed frame checks under the existing exemption. Its exit code is still 0; that exempted result is not evidence of correctness.

The release binary built successfully. The retained probe also compiled with `-Wall -Wextra -Werror` (framework deprecation warnings disabled).

## Proposed production change

1. Replace or extend `clipQuadToNearPlane` with full-frustum clipping in the shared `renderer/pipeline.zig` geometry path. Keep the same render graph, shaders, textures, and readback. Interpolate local position and UV together at every intersection, preserve winding, and retain exact original vertices when wholly inside. Determine a small float32-safe inward margin; the prototype uses `0.9999 * w ± clip_component >= 0`, which is evidence for the approach, not a finalized tolerance.
2. Increase clipping scratch space and the plane VBO capacity. The present 9-vertex limit only covers one-plane clipping. A quad clipped against six planes has a conservative bound of 10 polygon vertices, or 24 vertices after fan triangulation. Guard all append bounds and fully clipped geometry.
3. Add regression coverage in `src/tests.zig`: finite clip coordinates inside each frustum plane, preserved UV mapping/winding, grazing and fully outside cases, and a moving solid UI plane that must remain visible in every frame. Inspect direct scene pixels as well as encoded output; cue timing alone does not prove every frame is sound.
4. Bump the segment-cache render epoch (`dolly-seg-cache-v2` in `export/render_4k.zig`) or include an equivalent renderer revision. Existing cache entries are validated structurally and could otherwise reuse previously corrupted films after the geometry fix.
5. Run the affected tests without `filmFramesMustPass`, then remove that exemption and its obsolete guidance after the production change passes strict Linux and macOS checks. Keep explicit software-renderer coverage on a GPU Mac so this remains reproducible outside CI. Verify shared Studio, Stage, still, and film consumers; also run the full strict suite, format check, release build, and smoke output review before delivery of the actual fix.

## Reproduce without changing production code

The [macOS-only probe](diagnostics/issue-17-probe.c) forces software CGL. `ISSUE17_CLIP=1` adds experimental clipping of Dolly's submitted UI triangles; `ISSUE17_CAPTURE=/absolute/path/scene13.rgba` captures the fourteenth UI draw to bottom-up RGBA8. It assumes the current four-float `PlaneVert` layout and shader uniform names. It is not a supported renderer option or a production implementation.

From the repository root:

```sh
mkdir -p .zig-cache/issue17
clang -Wall -Wextra -Werror -Wno-deprecated-declarations -dynamiclib \
  docs/diagnostics/issue-17-probe.c -framework OpenGL \
  -o .zig-cache/issue17/probe.dylib
zig build -Doptimize=ReleaseFast
./zig-out/bin/dolly init .zig-cache/issue17/repro --scored --duration 6 --fps 24

# Expected to report bad visual cues with the original pipeline.
env DYLD_INSERT_LIBRARIES="$PWD/.zig-cache/issue17/probe.dylib" \
  ./zig-out/bin/dolly render .zig-cache/issue17/repro \
  --size 320x180 --taps 8 --out .zig-cache/issue17/broken.mp4

# Same stage and pipeline, with only the diagnostic geometry intervention.
env DYLD_INSERT_LIBRARIES="$PWD/.zig-cache/issue17/probe.dylib" ISSUE17_CLIP=1 \
  ./zig-out/bin/dolly render .zig-cache/issue17/repro \
  --size 320x180 --taps 8 --out .zig-cache/issue17/clipped.mp4
```

For focused tests, build each filter normally and run the resulting compiled `test` binary directly with `DOLLY_TEST_STRICT=1` and the same probe environment. Zig can cache the test run despite changed `DYLD_INSERT_LIBRARIES`; a cached run does not exercise the intervention. When using `crumb-check`, put `env DYLD_INSERT_LIBRARIES=...` after `--`, so macOS does not discard the variable while starting the wrapper's interpreter.

## Limits

This proves a local workaround on Apple's software renderer and narrows the failure to scene geometry. It is not a shipped fix. The prototype has not been run on the original macOS-15 CI host, Linux, Intel/AMD Macs, or the full Studio/render suite. The production clipper's exact margin, pixel parity at frame edges, capacity bounds, and compatibility with all grazing-camera cases still need validation. No full-suite claim is made for this investigation.
