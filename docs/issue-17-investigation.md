# Issue #17: missing UI triangles on Apple's software renderer

Investigation and proposed resolution for [#17](https://github.com/0xBreadguy/dolly/issues/17), 2026-12-08.
Source revision: `2afd4b831db1ddd33a8df25f56eb5b2aad77031c` (v0.3.1).

**Recommendation:** extend Dolly's CPU geometry clipping from the near plane to the full camera frustum. A diagnostic prototype fixes both affected film tests on the locally forced Apple Software Renderer. This document and its probe are investigation artifacts; the production renderer and test exceptions are unchanged.

**Status:** fixed by full-frustum CPU clipping in `renderer/pipeline.zig`; see [Production fix validation](#production-fix-validation) at the end. The sections up to it are the original investigation record.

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

## Production fix validation

Added after the fix, 2026-12-08. The production clipper differs from the probe on purpose, following an independent geometry audit:

- `clipPlaneQuadToFrustum` clips the 4-vertex quad (not individual triangles) in float64: near view depth first (`NEAR_CLIP_DEPTH_M`, unchanged), then far view depth `FAR_CLIP_DEPTH_M = FAR_PLANE_M - 0.5`, then the four side planes. The probe's uniform `0.9999 * w ± z` would have culled every plane farther than about 80 m and thinned the near margin 100x.
- Side planes use `|x|, |y| <= (1 - 5e-5) * w - slack`. The 5e-5 inset is 0.19 px at the 7680 px export limit. `slack` bounds the shader's own float32 error, computed per camera; on the starter presets the total edge inset stays at or below 6.1e-5 NDC (0.23 px at 7680 px). It only grows for very long lenses within a few centimetres of the near plane.
- Surviving corners are emitted bit-exact, and the wholly-inside case emits the original quad. UVs come from the quad's exact affine map. A new vertex that float32 rounding pushes outside half the margin is stepped inward one ulp at a time. Coincident vertices and zero-area triangles are dropped. Scratch holds 16 vertices (theoretical maximum 10, so 24 fan vertices), and overflow is guarded.
- The segment-cache epoch is now `dolly-seg-cache-v3`, so segments rendered before the fix are never reused.

Validation, without `ISSUE17_CLIP` (forced software here means only `DYLD_INSERT_LIBRARIES` pointed at the probe, with the compiled test binary run directly):

| Check | Result |
| --- | --- |
| New CPU test (3000-camera sweep, long lenses, far, grazing and outside cases; float32 shader emulation with and without FMA) | Pass |
| New GPU test: moving full-frame solid UI, coverage MRT read after Pass 1 on all 48 frames | Pass on M4 Pro and on forced software. With near-only clipping restored as a mutation, it fails on software (19/48 frames lose one or both triangles) and passes on hardware |
| New GPU test: outermost pixel columns and rows at 7680 and 4320 px | Pass. A 2e-4 inset mutation leaves both 8K border columns uncovered |
| Segment cache and WS-C film tests with `filmFramesMustPass` removed | Pass on forced software |
| `DOLLY_TEST_STRICT=1 zig build test --summary all` | 116/116 on M4 Pro; same binary 116/116 on forced software |
| `--verify-studio` on forced software | PASS, 10 states |
| `dolly render` of the repro above, forced software | Old binary: cues FAIL (2/3, 196.7 ms), min frame PSNR 18.7 dB against hardware. Fixed: cues PASS (3/3), min 41.1 dB (hardware re-render: 42.2 dB) |
| 4K hardware stills, old vs fixed, `macro_reveal` t = 0, 1, 2 s | Mean abs RGB8 difference 0.004 to 0.006, border max 8, a handful of isolated subpixel-emitter pixels; t = 4 s (wholly inside) bit-identical |

With the fix in place, leave `ISSUE17_CLIP` unset: the probe still forces the software renderer, and its experimental clipping is no longer needed.

Not covered: GitHub's macOS-15 runner, Linux/Mesa, Intel or AMD Macs. Stage-mode gizmo `GL_LINES` are not clipped by this fix and may still drop on Apple's software renderer.

### Parent integration checks

The implementation was integrated as `312e985` from `42971b2`; comparison of the renderer, export, tests, and AGENTS files showed identical source, so the implementation lane's full-suite results above remain applicable. The parent also independently rebuilt and checked the integrated source on the same Mac:

- `zig fmt --check build.zig build.zig.zon src`: exit `0`.
- `zig build -Doptimize=ReleaseFast --summary all`: exit `0`.
- `DOLLY_TEST_STRICT=1 zig build test -Dtest-filter='issue #17:' --summary all`: `3/3`, exit `0` on hardware.
- The same focused test binary, run directly under the software-forcing probe with `ISSUE17_CLIP` explicitly unset: `3/3`, exit `0`.
- Fresh scored 6 s / 24 fps export at 320×180, 8 DoF taps, forced `Apple Software Renderer`, `ISSUE17_CLIP` explicitly unset: `144` frames, all `3/3` cues pass, maximum timing delta `9.829 ms`, exit `0`. The delivered file also reports valid timing and a passing loudness check (`−16 LUFS`, `−2.3 dBTP`).
- Repeating that production export also exits `0`; both films decode to identical RGB frames, SHA-256 `17e96d801ed0be125817f73d635d5f77a39838d18e0389c3ecece97d4574eea4`.

The implementation's [before](images/issue-17-film-before.png) and [after](images/issue-17-film-after.png) contact sheets retain all 144 frames, and the [production pass breakdown](images/issue-17-production-passes.png) is retained for visual review. The parent inspected these plus the software Studio Film and Stage screenshots; the film's diagonal gaps are gone. The separate Stage gizmo-line limitation remains visible and is outside this film fix.

Numerical tradeoffs: the conservative far-depth guard culls geometry beyond `99.5 m` rather than the projection's nominal `100 m`. With extreme long lenses very close to the near plane, the adaptive error guard can inset the frame by more than a pixel. These are documented limits, not claims of coverage over arbitrary camera parameters.

### Review follow-up

The [independent production review](diagnostics/issue-17-production-review.md) confirmed the core fix and found two additional edge cases in the initial implementation. Before making corrections, the parent added production tests that failed in three places: an emitted vertex outside the GL clip volume, uncovered real-aspect 4K/8K border pixel centres, and `2160` uncovered pixels in the actual 1920×1080 close-macro coverage buffer. These are regression tests against the renderer itself; the retained standalone reproducer remains a historical demonstration of the earlier algorithm.

- **Rounding correction:** replaced lockstep per-axis `nextAfter` with a bounded search along a single ray toward the rounded polygon centroid. Every accepted endpoint is checked, the centroid must itself be safe, and an unrepresentable safe result emits no geometry. This prevents rounding correction from pushing an initially valid vertex across another clip plane.
- **Border preservation:** tightened the error calculation for the sparse perspective projection rows used by the shader. Position terms use `gamma_5` and translation uses `gamma_3`, where `gamma_n = n*u/(1-n*u)` and `u = 2^-24`; dense custom projection rows retain the previous conservative fallback. Unlike a uniform 16-roundoff multiplier, these separate bounds account for the shorter translation path and retain coverage in panned close macros without assuming fused multiply-adds.
- **Winding:** reject negative-area slivers as well as zero-area triangles.
- **Regression coverage:** added a deterministic 50,000-camera telephoto/large-plane sweep against both fused and unfused shader arithmetic, real 16:9 border-centre assertions at 8K/4K/1080p, and a panned 200 mm / 2.5 cm full 1080p GPU coverage case. The thin-strip tests remain, with the real-projection cases closing their aspect-ratio blind spot.

After these corrections, all five focused issue #17 tests pass on hardware and forced software, and the expanded strict hardware suite passes `118/118` (exit `0`). Format checking and the ReleaseFast build also exit `0`. Real 16:9 transparent exports on the M4 Pro at 4K (`200 mm`, depth `0.05 m`, pan `0.6, 0.3`) and 8K (`85 mm`, same depth/pan) have alpha `255` on every pixel, including all four outer borders.

Final source validation for `e323c80` (subsequent changes are documentation only):

| Check | Final result |
| --- | --- |
| Full strict hardware suite | `118/118`, no skips, exit `0` |
| Same compiled full test binary under forced Apple Software Renderer, `ISSUE17_CLIP` explicitly unset | `118/118`, no skips, exit `0` |
| Focused geometry/border tests on both renderers | `5/5` each, exit `0` |
| Format check and ReleaseFast build | Exit `0` each |
| Full-size 4K close-macro transparent export on Apple Software Renderer | Exit `0`; alpha `255` everywhere, no uncovered border pixels |
| Full-size 4K and 8K close-macro transparent exports on M4 Pro | Exit `0`; alpha `255` everywhere, no uncovered border pixels |

The full suite includes export cue verification, audio and film determinism, shared Studio consumers, and the new rounding/coverage regressions. The provider review is preserved as a historical assessment of its reviewed source; F1–F3 were resolved by the parent and verified against the actual production renderer. No branch was pushed or PR opened. The previously listed platform gaps and far-plane/Stage-gizmo limits remain.
