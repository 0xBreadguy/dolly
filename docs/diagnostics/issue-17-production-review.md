# Issue #17 Production Fix Independent Review

Independent review and empirical validation of the integrated Dolly issue #17 production fix at `312e985` (`fix(render): clip the UI plane to the full frustum on the CPU (#17)`).

**Follow-up:** the parent reproduced F1/F2 with production regression tests and addressed F1–F3; see [Review follow-up](../issue-17-investigation.md#review-follow-up) for the corrected algorithm and final checks. The review below remains the historical assessment of `312e985`.

- **Reviewed HEAD:** `312e985e643e3bf91884fd4096c449cb32b279d5`
- **Host environment:** Apple M4 Pro (macOS), Zig `0.17.1`, Kiln `v1.1.0`
- **Verified renderers:**
  - Hardware GPU: `Apple M4 Pro` (`4.1 Metal - 91.7`)
  - Forced software (via `DYLD_INSERT_LIBRARIES` with `docs/diagnostics/issue-17-probe.c`, `ISSUE17_CLIP` **unset**): `Apple Software Renderer` (`4.1 APPLE-24.0.2`)
- **Scope:** Read-only code & math review, independent execution of tests/renders/Studio verification, and minimal standalone diagnostic reproducer (`docs/diagnostics/issue-17-clipper-edge-repro.zig`). No production source files were modified.

---

## Executive Verdict

**Conditionally approved (solid for #17 on normal presets & CI; two concrete non-preset edge-case bugs identified with minimal fixes).**

1. **Core #17 fix is verified and sound for standard Dolly workloads.** Across `200,000` random normal/macro cameras (`focal_length_mm` in `18..200`, `plane_width_m` in `0.3..4.0`, `z` in `0.0201..100 m`, both FMA and non-FMA `WINDOW_VERT` math), `clipPlaneQuadToFrustum` produced **`0` GL clip-volume spills, `0` safety-loop invocations, and `0` inverted triangles**. All material validation claims reproduce cleanly without `ISSUE17_CLIP`: `zig fmt --check` exits `0`, `ReleaseFast` builds cleanly, `--verify-studio` renders all 10 states cleanly on forced `Apple Software Renderer`, the 6 s/24 fps scored repro passes `verify-cues` (`3/3`, `max |delta| = 9.8 ms` SW vs `9.9 ms` HW; `mean_abs_rgb8 = 1.6798`, `min_psnr = 36.89 dB`), and the full strict test suite passes with `filmFramesMustPass` removed.
2. **Two concrete residual defects found and empirically reproduced** (neither breaks starter presets or current CI, so they do not require reverting `312e985`, but both should be fixed in a small follow-up):
   - **F1 (Medium):** The post-cast 64-step lockstep `nextAfter(x, cx32); nextAfter(y, cy32)` loop (`src/renderer/pipeline.zig:342-345`) is **reachable on valid `stage.validate()` parameters** (including `fl = 949.1 mm, pw = 1.6 m, z = 0.0364 m` inside `src/tests.zig`'s own `200..1000 mm` range, and normal `fl = 110.9..190.3 mm` with `pw >= 41 m`). Worse, stepping `x` and `y` in lockstep by 1 ULP each diverges sharply from the ray toward `(cx32, cy32)` whenever `|x| != |y|` or the centroid offset is non-45°: across `50,000` unvalidated extreme cameras, **all `4,346` emitted GL clip-volume spills started `glSafe = true` before stepping and were actively pushed outside `[-w, +w]` by the 64-step loop**, then emitted despite `!insideAll(&safety, x, y)`.
   - **F2 (Medium):** `clipRowF32ErrorBound` (`src/renderer/pipeline.zig:124-134`) uses `16.0 / 16777216.0` (~4× larger than the actual float32 error of `WINDOW_VERT`, where `proj` rows 0, 1, 3 each have only 1 non-zero entry and `world.z = 0`). On real `16:9` exports with **default `plane_width_m = 1.6` and in-range Studio lenses (`85–200 mm`)**, `slack / w` exceeds `0.5 px` and **drops 100% of both outermost pixel columns** in real `./zig-out/bin/dolly render` runs (`8K` at default `85 mm, z = 0.05 m, pan (0.6, 0.3)`: `4320/4320` dropped; `4K` at `200 mm, z = 0.05 m, pan (0.6, 0.3)`: `2160/2160` dropped, producing `alpha = 0` in `--transparent` and a magenta `(247, 0, 247)` 1 px border in sharp opaque renders with CA; `1080p` at `200 mm, z = 0.025 m`: `1080/1080` dropped). The new 8K border test (`src/tests.zig:1915-1976`) missed this because its `7680x64` strip yields `aspect = 120.0`, shrinking `proj[0] = f / aspect` (and `slack`) by **67.5×** compared to real `16:9` `7680x4320`.
   - **F3 (Low):** Fan triangulation checks `if (area == 0.0) continue;` (`src/renderer/pipeline.zig:363`) instead of `if (area <= 0.0) continue;`, allowing post-cast negative-area (inverted-winding) slivers through (`97 / 200,000` in extreme sweep; `4 / 50,000` in the retained reproducer).

---

## Ranked Findings

### F1 (Medium): Post-cast 64-step lockstep `nextAfter` loop actively pushes `glSafe` vertices outside `[-w, +w]` and fails open

- **Location:** [`src/renderer/pipeline.zig:341-348`](../../src/renderer/pipeline.zig#L341-L348)
- **Root cause:**
  1. `x = std.math.nextAfter(f32, x, cx32); y = std.math.nextAfter(f32, y, cy32);` steps both axes by 1 ULP per iteration in lockstep. When `|x|` and `|y|` sit in different float32 binades (e.g., `|x| = 0.279` has ULP `2.98e-8` while `|y| = 0.1036` has ULP `7.45e-9`, a 4× ratio) or when `(cx - x, cy - y)` is not along 45°, lockstep stepping walks diagonally off the ray toward `(cx32, cy32)` — and right out of the clipped polygon and GL clip volume.
  2. When the loop exhausts `steps == 64` with `!insideAll(&safety, x, y)` still true, it emits `(x, y)` anyway (fail-open).
  3. Because `stage.validate()` imposes no upper bound on `focal_length_mm` or `plane_width_m`, this path is reachable on valid `stage.json` inputs:
     - **Telephoto at default `plane_width_m = 1.6 m`** (inside `src/tests.zig:1792`'s `200..1000 mm` test range): `fl = 949.1 mm, z = 0.0364 m, eye = (0.426, 0.024, 0.0364), roll = -37.8°` -> hits `steps == 64`, emits `!insideAll(&safety)`, and spills `|clip.y| >= clip.w` (`32 / 50,000` cases in `fl = 400..1000 mm, pw = 1.6 m`; `tests.zig`'s 1,500-trial sweep got lucky).
     - **Normal lens on large plane:** `fl = 110.9 mm, pw = 1367.32 m, z = 0.0236 m, roll = -38.9°`:
       - Before stepping: `(-0.27906010, +0.10360067)` -> `insideSafety = false`, **`glSafe = true`**
       - After 64 lockstep steps: `(-0.27906200, +0.10360020)` -> `insideSafety = false`, **`glSafe = false`** (spilled!)
       - Centroid `(cx32, cy32)`: `(-0.27906597, +0.10354890)` -> `insideSafety = true`, `glSafe = true`
     - Across `50,000` extreme valid cameras in [`docs/diagnostics/issue-17-clipper-edge-repro.zig`](issue-17-clipper-edge-repro.zig): `fail_safety = 16,410`, `gl_spill = 4,346`, of which **`4,346 / 4,346` (100%) were `glSafe = true` before stepping and broken by the loop**.
- **Minimal safe fix:**
  1. Verify `if (!insideAll(&safety, cx32, cy32)) return out;` before emitting.
  2. When a cast vertex `(x, y)` fails `insideAll(&safety, x, y)`, run a bounded 24–32 step binary search along the exact convex ray `p + t * (c - p)` (`t in [0, 1]`), falling back to `(cx32, cy32)` if the boundary falls between representable floats. Because the ray stays inside the convex polygon, it preserves convexity and is guaranteed to reach `(cx32, cy32)` inside `safety`.
  3. Fail closed (`if (!insideAll(&safety, x, y)) return out;`) so an unsafe vertex is never submitted to GL.
  - Verified on the same `50,000` extreme cameras: `fail_safety = 0`, `gl_spill = 0`, `neg_area = 0`.

### F2 (Medium): Over-conservative 16-ULP `slack` drops outermost pixel columns at 8K/4K/1080p on real 16:9 close-macro shots (and 8K strip test masks it)

- **Location:** [`src/renderer/pipeline.zig:124-134`](../../src/renderer/pipeline.zig#L124-L134), [`src/tests.zig:1934-1938`](../../src/tests.zig#L1934-L1938)
- **Root cause:** `clipRowF32ErrorBound` multiplies worst-case `eye_mag` by `16.0 / 16777216.0` (16 float32 unit roundoffs). In `WINDOW_VERT`, `worldPos.z = 0`, `worldPos.w = 1`, `proj` rows 0 and 1 each have **one** non-zero entry (`proj[0]`, `proj[5]`), and `proj` row 3 is exact negation (`-viewPos.z`), so the true worst-case error (unfused or FMA) is `<= 4.0 / 16777216.0` (`0.5 u` world mul + `2.5 u` 3-term view dot + `1.0 u` proj mul). Because `slack` is subtracted in clip space, its NDC inset is `slack / w`, which grows inversely with depth `z` and linearly with focal length and camera pan `|view[12]|`.
- **Empirical reproduction on real `./zig-out/bin/dolly render` (default `plane_width_m = 1.6`, 16:9, solid white UI over black/transparent backdrop):**

| Real 16:9 Case (`plane_w = 1.6`) | Prod Inset (16 ULP) | Real `dolly render` Result | With 4-ULP Slack |
| :--- | :--- | :--- | :--- |
| `8K (7680x4320)`, **85 mm** (default), `z = 0.05 m`, pan `(0.6, 0.3)` | `0.61 px` (`1.60e-4`) | `--transparent` (`coc=0`): **`4320/4320` L & R cols `alpha = 0`**; opaque DoF: L/R cols shifted to `(248, 244/243, 248)` | `0.30 px` (covered) |
| `4K (3840x2160)`, **200 mm**, `z = 0.05 m`, pan `(0.6, 0.3)` | `0.59 px` (`3.07e-4`) | `--transparent`: **`2160/2160` L & R cols `alpha = 0`**; sharp opaque with CA: **bright magenta `(247, 0, 247)` 1 px L & R border** | `0.20 px` (`0.41 px` @ 8K, covered) |
| `4K (3840x2160)`, **200 mm**, `z = 0.025 m`, pan `(0.6, 0.3)` | `1.08 px` (`5.64e-4`) | `--transparent`: **all 4 borders dropped** (`L/R = 2160/2160`, `T/B = 3840/3840`) | `0.35 px` (covered at 4K) |
| `1080p (1920x1080)`, **200 mm**, `z = 0.025 m`, pan `(0.6, 0.3)` | `0.54 px` (`5.64e-4`) | `--transparent`: **`1080/1080` L & R cols `alpha = 0`** | `0.17 px` (covered) |

- **Why the new 8K test missed it:** `src/tests.zig:1936` uses a `7680x64` strip (`aspect = 120.0`), which divides `proj[0] = f / aspect` by `120` instead of `16/9 = 1.778` — shrinking `slack` on X by **67.5×**! It also tests only `50 mm` centered (and `z = 1.0 m` on the `64x4320` vertical strip).
- **Minimal safe fix:** Tighten `16.0 / 16777216.0` to `4.0 / 16777216.0` (or `5.0 / 16777216.0` for extra margin on non-standard `proj`) in `clipRowF32ErrorBound` (verified `0` GL spills across `50,000` extreme + `200,000` normal cameras when paired with F1's bisection), and add a realistic `16:9` close-macro border coverage test (e.g., `3840x2160` at `200 mm, z = 0.05 m` and `7680x4320` or CPU NDC assertion at `85 mm, z = 0.05 m` with off-center pan).

### F3 (Low): Zero-area filter does not reject negative-area (inverted-winding) triangles

- **Location:** [`src/renderer/pipeline.zig:362-363`](../../src/renderer/pipeline.zig#L362-L363)
- **Detail:** Because `BASE_PLANE_QUAD` is strictly CCW in local `(x, y)` space, every valid fan triangle has `area > 0.0` (viewing from `-Z` only reverses projected NDC winding, never local `(x, y)` winding). Using `if (area == 0.0) continue;` allows post-cast inverted-winding slivers (`area < 0.0`, e.g. `minA = -2.02e-10`) to be emitted (`97 / 200,000` extreme cases).
- **Minimal safe fix:** Change `if (area == 0.0) continue;` to `if (area <= 0.0) continue;`.

### F4 (Informative — Acceptable Tradeoff): `FAR_CLIP_DEPTH_M = 99.5 m` excludes the last 0.5 m of `[0.02, 100.0]`

- **Location:** [`src/renderer/pipeline.zig:90`](../../src/renderer/pipeline.zig#L90)
- **Assessment:** **Justified numerical guard, not an avoidable regression.** Near `FAR_PLANE_M = 100.0`, `w - z ≈ 4e-4 * (100 - d)` and `ulp(100.0) = 7.629e-6`:
  - `z = 99.999 m`: `min(w - z) = 0.0` (`4000/4000` spills past `z < w`)
  - `z = 99.980..99.995 m`: `min(w - z) = 7.629e-6` (1 ULP — unsafe under tilt/cancellation)
  - `z = 99.900 m`: `3.815e-5` (5 ULPs)
  - `z = 99.750 m`: `9.918e-5` (13 ULPs; used as half-margin `safety`)
  - `z = 99.500 m`: `1.984e-4` (26 ULPs)
- At `z = 99.4 m` (`50 mm`, `plane_w = 1.6 m`, `320x180`), the entire UI plane is only `24 / 57,600` pixels (`~6×4 px`); at `99.6 m` it is culled cleanly (`0 / 57,600`). Preserving 99.5% of the depth range (vs the prototype's 80 m) with 26 ULPs of `w - z` headroom is an appropriate engineering tradeoff.

### F5 (Informative — Known Non-Blocking Limits)

- **Uncapped `stage.validate()`:** `focal_length_mm` and `plane_width_m` still have no upper bounds in `src/project/stage.zig`. Near/far clip planes (`planes[0]`, `planes[1]`) do not subtract `w_err`, which is harmless for realistic scenes (`plane_w` up to hundreds of meters) but can spill if someone authors astronomical `plane_width_m > 4000 m`.
- **Stage-mode `GL_LINES` gizmos:** Unclipped (`GizmoBatch`), already documented as out of scope in `docs/issue-17-investigation.md:117`.
- **Unobserved platforms:** GitHub `macos-15` CI runner, Linux/Mesa, and Intel/AMD Macs were not tested locally.

---

## Verified Invariants (Pass)

- **Clip algorithm & geometry:** Full-quad `f64` Sutherland-Hodgman clips near (`0.0201 m`) first (guaranteeing `w > 0`), far (`99.5 m`) second, then `-X/+X/-Y/+Y`; surviving original corners emit bit-exact; wholly-inside fast path tests against full inset `planes` and emits the exact 6-vertex `BASE_PLANE_QUAD` fan; `PLANE_UV_MAP` computes exact affine UVs with zero multi-pass drift; non-finite inputs and scratch overflow (`MAX_CLIPPED_PLANE_POLY = 16`, `MAX_CLIPPED_PLANE_VERTS = 42`, matching `plane_vbo` allocation) fail closed to `count = 0`.
- **Single shared render path:** Confirmed via `rg` that Film export, Stage mode, Passes mode, Studio preview, Agent bridge, and MCP all share `Pipeline.renderFrameWithStageCam` -> `clipPlaneQuadToFrustum` -> `plane_vbo`.
- **Caches & waivers:** Segment cache epoch bumped to `dolly-seg-cache-v3` (`src/export/render_4k.zig:1441`); `Pipeline.computeFrameOpticalHashes` hashes every input to `view`, `proj`, `plane_w`, and `plane_h` (Held-Time 4K bit-identical on forced SW); `filmFramesMustPass` completely removed from `src/tests.zig` and docs.

---

## Independent Verification Record

Every software-renderer run below used `DYLD_INSERT_LIBRARIES="$PWD/.zig-cache/issue17-review/probe.dylib"` with `ISSUE17_CLIP` **unset**, running compiled binaries directly where Zig's test cache could otherwise mask env changes.

| Check | Exact Command | Renderer | Exit Code | Result |
| :--- | :--- | :--- | :---: | :--- |
| Format check | `zig fmt --check build.zig build.zig.zon src` | N/A | `0` | Clean |
| Probe compile | `clang -Wall -Wextra -Werror -Wno-deprecated-declarations -dynamiclib docs/diagnostics/issue-17-probe.c -framework OpenGL -o .zig-cache/issue17-review/probe.dylib` | N/A | `0` | Clean |
| ReleaseFast build | `crumb-check -- zig build -Doptimize=ReleaseFast` | N/A | `0` | Built `./zig-out/bin/dolly` |
| Driver-only repro (SW) | `./.zig-cache/issue17-review/driver-repro` | `Apple Software Renderer / 4.1 APPLE-24.0.2` | `1` | Reproduces driver bug: `18/48` frames missing triangles |
| Driver-only repro (HW) | `./.zig-cache/issue17-review/driver-repro --hardware` | `Apple M4 Pro / 4.1 Metal - 91.7` | `0` | `0/48` bad frames |
| Focused issue #17 tests (HW) | `crumb-check -- env DOLLY_TEST_STRICT=1 zig build test -Dtest-filter="issue #17" --summary all` | `Apple M4 Pro` | `0` | `3/3` passed |
| Full strict suite (HW) | `crumb-check -- env DOLLY_TEST_STRICT=1 zig build test --summary all` | `Apple M4 Pro` | `0` | **`116/116` passed** |
| Full strict suite (forced SW, direct binary) | `crumb-check -- env DOLLY_TEST_STRICT=1 DYLD_INSERT_LIBRARIES="$PWD/.zig-cache/issue17-review/probe.dylib" .zig-cache/o/68edb89768e23938c7d9d9973cf6f50d/test` | `Apple Software Renderer` | `0` | **`116/116` passed** (`474.49 s`, no skips, `filmFramesMustPass` removed, `ISSUE17_CLIP` unset) |
| `--verify-studio` (forced SW) | `crumb-check -- env DYLD_INSERT_LIBRARIES="$PWD/.zig-cache/issue17-review/probe.dylib" ./zig-out/bin/dolly open .zig-cache/issue17-review/repro6s --verify-studio .zig-cache/issue17-review/studio-sw` | `Apple Software Renderer` | `0` | `PASS: 10 studio states rendered`; visually inspected `studio-film.png`, `studio-passes.png`, `studio-stage.png`, `studio-loupe.png` (clean, no dropped triangles) |
| 6 s/24 fps scored repro (HW) | `crumb-check -- ./zig-out/bin/dolly render .zig-cache/issue17-review/repro6s-film --size 320x180 --taps 8 --out .zig-cache/issue17-review/film-hw.mp4` | `Apple M4 Pro` | `0` | `cues: PASS (3/3 passed, max \|delta\|=9.9 ms)` |
| 6 s/24 fps scored repro (forced SW) | `crumb-check -- env DYLD_INSERT_LIBRARIES="$PWD/.zig-cache/issue17-review/probe.dylib" ./zig-out/bin/dolly render .zig-cache/issue17-review/repro6s-film --size 320x180 --taps 8 --out .zig-cache/issue17-review/film-sw.mp4` | `Apple Software Renderer` | `0` | `cues: PASS (3/3 passed, max \|delta\|=9.8 ms)`; decoded RGB8 vs HW across 144 frames: `mean_abs_rgb8 = 1.6798`, `min_psnr = 36.89 dB` (frame 42) |
| Retained edge-case reproducer | `zig fmt --check docs/diagnostics/issue-17-clipper-edge-repro.zig && zig run -OReleaseFast docs/diagnostics/issue-17-clipper-edge-repro.zig` | CPU math | `0` | Reproduces F1 (`4,346` lockstep spills), F2 (`0.61–2.17 px` @ 8K, `0.59–1.08 px` @ 4K), F3 (`4` neg-area), and verifies proposed fix (`0/0/0`) |
| Real 16:9 8K/4K/1080p border probe | `./zig-out/bin/dolly render` (`--transparent` & opaque `void`) | `Apple M4 Pro` | `0` | Reproduces F2: `4320/4320` dropped at 8K (`85 mm, z = 0.05 m`), `2160/2160` dropped / magenta border at 4K (`200 mm, z = 0.05 m`), `1080/1080` dropped at 1080p (`200 mm, z = 0.025 m`) |
