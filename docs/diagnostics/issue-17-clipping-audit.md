# Issue #17 Independent Geometry & OpenGL Correctness Audit

Audit of [docs/issue-17-investigation.md](../issue-17-investigation.md), [docs/diagnostics/issue-17-probe.c](issue-17-probe.c), and the proposed full-frustum CPU clipping fix for [Dolly #17](https://github.com/0xBreadguy/dolly/issues/17).

- **Audited HEAD:** `e925726` (`docs(render): diagnose Apple software renderer clipping failure`)
- **Host environment:** Apple M4 Pro, macOS, Zig `0.17.1`, `Apple Software Renderer` (`4.1 APPLE-24.0.2`) via `kCGLRendererGenericFloatID`.
- **Scope:** Read-only verification + standalone OpenGL/numerical checks; no production files modified.

---

## Executive Verdict

1. **Diagnosis confirmed — and now independently proved without Dolly code.** A 100-line standalone OpenGL 4.1 Core C reproducer (`RGBA8`, 1 FBO, no depth buffer, no MRT, no textures, no `fwidth`/`discard`, `outColor = vec4(1.0)`) on `Apple Software Renderer` (`4.1 APPLE-24.0.2`) deterministically drops entire triangles when vertices lie outside `[-w, +w]` (`18/48` frames on the moving-cut trajectory; `7/10,000` trials even at `|ndc| = 1.0001`; `385/500` random macro cameras). Control probes ruled out GL sync (`glGetBufferSubData`), VBO resizing/orphaning, draw order, winding reversal, and diagonal flip as alternative explanations for the prototype's success.
2. **Proposed direction approved with conditions.** Extending `clipQuadToNearPlane` in [src/renderer/pipeline.zig](../../src/renderer/pipeline.zig) to full-frustum CPU clipping of the 4-vertex `BASE_PLANE_QUAD` is geometrically sound and preserves pixel parity on hardware GPUs (4K M4 Pro `mean_rgb_diff = 0.0044..0.0065`, `0` missing border pixels; bit-identical `diff = 0` when wholly inside).
3. **Critical defects found in the prototype's naive formulation** that must NOT be copied verbatim into production:
   - Uniform `0.9999 * w ± z` shrinks the far plane by **20 m** (`100.0 m -> 80.0 m`) and shrinks the near-plane safety margin **100×** (`1e-4 m -> 1e-6 m`).
   - Using `1e-4` (`0.9999`) on XY leaves dangerously thin headroom at 8K (`0.384 px` inset vs `0.5 px` outer pixel center), risking a multi-pixel DoF/alpha border halo if quantization nudges vertices inward.
   - Missing `d_curr != 0 && d_next != 0` guard in the probe emits duplicate vertices and zero-area degenerate triangles when a vertex lands on a clip plane; clipping triangle-by-triangle instead of the 4-vertex quad inflates vertex count and creates internal T-junction risk.
   - `GL_LINES` in Stage mode (`GizmoBatch`) also drops clipped lines on Apple Software Renderer (`162/500` standalone clipped lines).

---

## Ranked Findings & Approval Conditions

### F1 (High — Blocker): Do NOT use uniform `m * w ± z` for Z planes; clip view depth first with explicit near/far bounds

In [issue-17-probe.c](issue-17-probe.c#L18), `clip[3] * 0.9999f + sign * clip[axis]` applies `0.9999` uniformly to X, Y, and Z, and clips X/Y before Z.

- **Concrete counterexample (far plane):** With `NEAR_PLANE_M = 0.02`, `FAR_PLANE_M = 100.0`, `proj[10] = -1.00040008`, `proj[14] = -0.0400080016`:
  - `0.9999 * w - z >= 0` solves to `depth <= 80.0032 m`. A valid camera at `(0, 0, 85.0)` looking at `(0, 0, 0)` evaluates `probe_far_d = -0.002498 < 0` and **culls the entire visible UI plane** even though `85 m < 100 m`.
- **Concrete counterexample (near plane):** `0.9999 * w + z >= 0` solves to `depth >= 0.0200010 m` (`+1e-6 m` inward), **100× thinner** than the existing `NEAR_CLIP_DEPTH_M = NEAR_PLANE_M + 1e-4` (`0.0201 m`) in [pipeline.zig](../../src/renderer/pipeline.zig#L51).
- **Plane ordering & positive `w`:** Clip `view_depth >= NEAR_CLIP_DEPTH_M` (`0.0201 m`) **first** so every surviving vertex is strictly guaranteed `clip.w = view_depth >= 0.0201 > 0` before any XY or far-plane test runs (avoiding `w <= 0` sign flips and cancellation). Clip far depth second at `view_depth <= FAR_PLANE_M - 0.5` (`99.50 m`, `~13` float32 ULPs of `w - z` headroom) or `FAR_PLANE_M - 0.25` (`99.75 m`, `~6.5` float32 ULPs). Note that `FAR_PLANE_M - 0.01` (`99.99 m`) leaves only `~0.5` float32 ULPs (`7.6e-6`) and can round to `gl_Position.z > gl_Position.w`.

### F2 (High — Blocker): Choose XY inward epsilon `5e-5` (`m = 0.99995`), computed in `f64`, to clear both float32 shader rounding and 4K/8K outer pixel centers

There is a two-sided numerical constraint on the XY inward margin `eps` (`|clip.x|, |clip.y| <= (1 - eps) * clip.w`):

- **Lower bound (float32 vertex quantization + FMA/non-FMA shader divergence):** `WINDOW_VERT` evaluates `uProj * (uView * vec4(worldPos, 1.0))` in `f32`, whereas CPU `PlaneVert` stores `f32` `(x, y)` that is amplified by `f * plane_h / depth` into NDC (e.g., `317×` at `85 mm, 0.02 m` -> `9.5e-6` NDC per half-ULP; `746×` at `200 mm, 0.02 m` -> `2.2e-5` NDC). Across 100,000 random cameras (`focal 8..308 mm`, `depth 0.025..100 m`, `aspect 0.5..3.0`, arbitrary roll) evaluated under both non-FMA and FMA `WINDOW_VERT` math:
  - `eps = 0.0`: `122,973` (non-FMA) / `120,935` (FMA) vertices spilled past `|clip| > w` (max overshoot `3.90e-5`).
  - `eps = 1e-5`: `17` / `12` spills (max `2.32e-5`).
  - `eps = 2e-5`: `2` / `1` spills (max `6.21e-6`).
  - **`eps = 5e-5` (`m = 0.99995`)**: **`0` / `0` spills** across all 100,000 cameras.
- **Upper bound (4K/8K border pixel coverage & DoF/transparent halo prevention):** The outermost pixel center sits at `|ndc| = 1 - 1/W` (`1 - 2.604e-4` at 4K `3840`, `1 - 1.302e-4` at 8K `7680`, the max output width in [render_4k.zig](../../src/export/render_4k.zig#L408)). Empirical GL tests on `GLRendererFloat` confirm:
  - 4K (`3840 px`): `S = 0.99980` covers 100% of left/right columns; `S = 0.99970` drops **100%** of both border columns.
  - 8K (`7680 px`): `S = 0.99990` covers 100%; `S = 0.99986` drops **100%** of both border columns.
  - Dropping the outermost pixel row/column is NOT a benign 1px crop: `scene_tex` falls back to backdrop depth (`20..100 m`) and `scene_cov_tex = 0`, which causes `DOF_TILE_BUILD_FRAG` + `DOF_FRAG` (`clamp(sampleUv, 0.0005, 0.9995)`) to bleed a dark or transparent halo up to `max_coc_px` wide inward around all 4 edges.
  - `eps = 1e-4` (`0.9999`) sits at `0.384 px` inset at 8K (only `3.02e-5` NDC headroom before dropping border pixels). **`eps = 5e-5` (`0.99995`)** sits at `0.096 px` at 4K (5.2× margin), `0.192 px` at 8K (2.6× margin), and still `< 0.5 px` at 16K (`0.384 px`).

### F3 (Medium — Required): Clip the 4-vertex `BASE_PLANE_QUAD` directly in `f64`, guard exact-on-plane/degenerate vertices, and bound polygon/VBO capacity defensively

- **Clip the quad, not individual triangles:** Clipping `BASE_PLANE_QUAD` (4-gon) against 6 half-spaces produces a convex polygon with at most `4 + 6 = 10` vertices (`8` fan triangles = `24` vertices), avoiding triangle-by-triangle splitting (`issue-17-probe.c` can emit up to `42–63` vertices) and internal T-junctions. Note that while typical `plane_width_m = 1.6` reached at most 8 polygon vertices across 100k random cameras, `stage.validate()` does not cap `plane_width_m`, so a large plane can intersect all 6 frustum planes and achieve 10 vertices.
- **Bounds & FP non-convexity guard:** Floating-point collinearity near a clip plane can theoretically oscillate `da >= 0` more than twice; use `[16]PlaneVert64` intermediate scratch buffers with explicit `nn < 16` bounds checks, guard `a_in != b_in and da != 0.0 and db != 0.0` (preventing exact-on-plane duplicate vertices that `issue-17-probe.c` currently emits), deduplicate consecutive coincident `f32` vertices after casting back to `PlaneVert`, skip exact zero-area fan triangles, and size `ClippedPlaneTris.verts` and `plane_vbo` to at least **24** vertices (or `30` if keeping headroom above 10-gon).
- **UV / local interpolation & perspective correctness:** Because `BASE_PLANE_QUAD` is planar (`z = 0`) and `u = x + 0.5`, `v = 0.5 - y` is affine in `(x, y)`, and `clip = proj * view * world(x, y)` is affine in `(x, y)`, linear interpolation `p = a + t * (b - a)` with `t = da / (da - db)` in `f64` produces the exact 3D intersection and perspective-correct rasterized attributes. Computing `u = nx + 0.5, v = 0.5 - ny` directly (instead of accumulating 6 sequential `f32` lerps) cuts UV drift from `1.94e-7` to `<= 0.5 ULP` (`5.96e-8`).
- **Exact original geometry fast path:** Check whether all 4 corners of `BASE_PLANE_QUAD` satisfy all 6 inward-margin half-spaces (`depth in [near_d, far_d]` and `|clip.x|, |clip.y| <= (1 - xy_eps) * clip.w`). When true, emit the exact unclipped 6-vertex `BASE_PLANE_QUAD` fan bit-for-bit. (Do NOT check against un-margined `1.0 * w`, or a corner at `0.9999999` could round above `1.0` in the shader.) Note that the existing unit test `pipeline clipQuadToNearPlane...` at [src/tests.zig](../../src/tests.zig#L1524-L1558) uses `front_view` at `z = 2.0 m` with no `proj`; under `85 mm` focal length, `z = 2.0 m` is outside the side planes (`|ndc| = 1.64`), so the updated unit test must use a framing where all 4 corners sit inside the full frustum (e.g., `z = 4.0 m` at `85 mm` or `fov = 45°` at `z = 2.0 m`).

### F4 (Medium — Required): Segment-cache invalidation & shared consumer review

- **Segment cache (`dolly-seg-cache-v2`):** Confirmed in [src/export/render_4k.zig](../../src/export/render_4k.zig#L1441). Bumping to `"dolly-seg-cache-v3"` is required so previously cached corrupted software-rendered segments cannot be reused after the geometry fix. `Pipeline.computeFrameOpticalHashes` in [pipeline.zig](../../src/renderer/pipeline.zig#L359-L518) already hashes every input to `view`, `proj`, `plane_w`, and `plane_h` (`width`, `height`, `plane_width_m`, `state_textures[0]` dims, `camera_pos/target`, `roll_deg`, `focal_length_mm`, `half_tan_y`, basis vectors), so Held-Time 4K (`pass13`) invalidation remains sound without extra fields.
- **Hardware GPU & transparent / still / Stage parity:**
  - 4K M4 Pro hardware stills (`macro_reveal`, `t = 0.0, 1.0, 2.0`): `mean_rgb_diff = 0.0044..0.0065` out of 255, `border_max <= 6` (0 missing border pixels). Isolated single-pixel diffs up to `135..180` (`2..8` pixels out of `8,294,400`) occur strictly on magnified `floor(px)` / `fract(px)` subpixel-emitter boundaries in `WINDOW_FRAG` line 263 due to 1-ULP barycentric rounding across the fan triangulation — visually imperceptible and not an edge/seam defect.
  - Wholly-inside frame (`macro_reveal` `t = 4.0`, 1080p HW): **`0 / 2,073,600` differing pixels** (bit-identical).
  - Transparent mode (`--transparent`, `t = 0.0`, 1080p HW): `mean_rgb_diff = 0.0048`, `max = 36`, `0` pixels `> 50`.
  - Stage mode (`--mode stage`, default `distance = 4.2 m`): UI plane takes the wholly-inside fast path (`0` diff between SW base and SW clip); zoomed-in Stage views (`distance = 0.55 m`) share `renderFrameWithStageCam` and benefit from full-frustum clipping.
- **New shared-consumer finding (Low — Informative, non-blocking for #17):** In standalone testing on `Apple Software Renderer`, **`GL_LINES` clipped against the frustum also dropped (`162 / 500` clipped segments)**. Stage mode's `GizmoBatch` ([src/renderer/gizmos.zig](../../src/renderer/gizmos.zig#L250-L280)) submits unclipped 3D `GL_LINES` (ground grid, frustum, spline). This does not affect Film/Passes exports or `--verify-studio` checks today, but is worth noting if Stage-mode software rendering is ever visually asserted under zoomed orbits.
- **Fullscreen pass triangle (`FULLSCREEN_VERT`):** Tested `(-1,-1), (3,-1), (-1,3)` (`w = 1, z = 0`) on `Apple Software Renderer`: `0 / 100` failures (deterministic fixed coordinates). However, constant `w = 1.0` with arbitrary off-screen coordinates at `S = 2.5` still failed `3 / 500` in standalone testing (`vary_w = 0`), confirming the driver bug is not exclusively triggered by varying `w`.

---

## Recommended Production Bounds & Parameters

| Parameter | Recommended Value | Backing Evidence |
| :--- | :--- | :--- |
| Clipping precision | `f64` intermediate, cast to `PlaneVert` (`f32`) at emit | Zero `f32` drift across 6 passes; UV drift `<= 5.96e-8` |
| Plane order | 1. Near depth, 2. Far depth, 3–6. `-X, +X, -Y, +Y` | Guarantees `w >= 0.0201 > 0` before XY/far tests |
| Near depth bound | `NEAR_PLANE_M + 1e-4` (`0.0201 m`) | Matches existing `NEAR_CLIP_DEPTH_M`; `w + z ≈ +2.0e-4` |
| Far depth bound | `FAR_PLANE_M - 0.5` (`99.50 m`) or `FAR_PLANE_M - 0.25` (`99.75 m`) | Preserves `99.5–99.75%` of far range (vs probe's `80 m`); `6.5–13` f32 ULPs of `w - z` |
| XY inward margin | `1.0 - 5e-5` (`0.99995`) | `0 / 100,000` FMA/non-FMA shader spills; `0.096 px` inset at 4K, `0.192 px` at 8K (`< 0.5 px`) |
| Scratch / output capacity | Scratch `[16]PlaneVert64` (guarded); output `[24]PlaneVert` (`8` tris) or `[30]` | Exact 4-gon + 6-plane convex max is 10 verts = 8 tris = 24 verts; guard prevents FP oscillation panic |
| Segment cache epoch | Bump `"dolly-seg-cache-v2"` -> `"dolly-seg-cache-v3"` | Prevents reuse of pre-fix corrupted software-rendered segments |

---

## Exact Commands & Exit Codes

All scratch binaries were compiled and executed under `.zig-cache/audit/` (removed after verification) without modifying production files:

| Experiment | Command Summary | Exit Code | Key Result |
| :--- | :--- | :---: | :--- |
| Release build | `zig build -Doptimize=ReleaseFast` | `0` | Built `./zig-out/bin/dolly` |
| Control probes on moving-cut fixture (SW) | `env DYLD_INSERT_LIBRARIES=.../audit_probe.dylib AUDIT_MODE={baseline,sync_orphan_copy,swap_tris,flip_diag,reverse_winding} AUDIT_STATS=1 ./zig-out/bin/dolly render ...` | `0` | Baseline, `sync_orphan_copy`, `swap_tris`, `reverse_winding`: identical `19/48` frames missing Pass 1 triangles (`cues: FAIL`). `flip_diag`: `14/48` missing (`cues: PASS`, proving cue checks alone miss corrupted frames). |
| Margin & plane-mask sweep on moving-cut fixture (SW) | `env DYLD_INSERT_LIBRARIES=.../audit_probe.dylib AUDIT_MODE=clip AUDIT_MARGIN={0.9999..2.0} AUDIT_PLANES={0x3F,0x03,0x0C,0x0F,0x30} AUDIT_STATS=1 ./zig-out/bin/dolly render ...` | `0` | `0.9999..1.01`: `0/48` bad; `1.1`: `4/48` bad; `1.5`: `12/48` bad; `2.0`: `17/48` bad. `PLANES=0x0F` (XY only): `0/48`; `0x03` (X only): `19/48`; `0x0C` (Y only): `15/48`; `0x30` (Z only): `19/48`. |
| Standalone minimal GL 4.1 Core reproducer (zero Dolly code) | `clang -Wall -Wextra -Werror ... standalone_repro.c -framework OpenGL -lm -o standalone_repro && ./standalone_repro` | `0` | `18/48` frames dropped triangles on `Apple Software Renderer` (`4.1 APPLE-24.0.2`). |
| Standalone threshold, `w`, Z, 4K/8K edge sweeps | `./standalone_sweep` & `./standalone_exact_threshold` & `./standalone_deep` | `0` | `S <= 1.00001`: `0/10,000` fails; `S = 1.0001`: `7/10,000`; `S = 1.001`: `59/10,000`; `vary_w=0` at `S=2.5`: `3/500`; `w2 < 0`: `500/500`; repeat identical draw: 100% deterministic (`1152` missing 5/5 times); 4K edge drops between `0.9998` and `0.9997`; 8K edge drops between `0.9999` and `0.99986`. |
| 100k-camera clipping math & FMA/non-FMA fuzzer | `clang -O2 -Wall -Wextra -Werror clip_math_audit.c -lm -o clip_math_audit && ./clip_math_audit` | `0` | `eps = 5e-5` in `f64` near/far+XY mode: `0/100,000` shader spills (both FMA and non-FMA), `0` `neg_w`, `0` `bad_wind`, `uv_drift <= 5.96e-8`. |
| Recommended clipper + `GL_LINES` + `z=85m` on SW renderer | `./standalone_verify_algo` | `0` | 500 random macro cameras: unclipped dropped `385/500`, recommended clipper missed `0/500`. Clipped `GL_LINES`: `162/500` dropped. Camera `z = 85 m`: recommended kept `6` verts; probe `0.9999` wrongly culled (`d = -0.002498`). |
| 4K/1080p M4 Pro hardware GPU parity & Stage check | `env DYLD_INSERT_LIBRARIES=.../hw_clip_probe.dylib AUDIT_HW_CLIP=1 AUDIT_EPS={5e-5,1e-4} ./zig-out/bin/dolly render ...` + `diff_inspect` | `0` | 4K `t=0,1,2`: `mean_rgb_diff = 0.0044..0.0065`, `0` dropped border pixels. `t=4.0` wholly inside: `0` diff. `--transparent` `t=0.0`: `mean_rgb_diff = 0.0048`, `max = 36`. Stage `t=0.0`: `0` diff SW base vs SW clip. |

---

## What Remains Unverified

- Actual production Zig implementation (being implemented in a separate swarm lane) has not yet been reviewed or run against the full `DOLLY_TEST_STRICT=1 zig build test --summary all` suite without `filmFramesMustPass` or `ISSUE17_CLIP`.
- GitHub's `macos-15` CI host (`Apple Software Renderer` build version may differ from local macOS `4.1 APPLE-24.0.2`), Linux Mesa/llvmpipe, and Intel/AMD Macs have not been tested in this audit.
- Extreme unvalidated parameters (`focal_length_mm > 350 mm` at `depth ≈ 0.0201 m`, where `PlaneVert` half-ULP quantization can exceed `5e-5` NDC) are theoretically possible because `stage.validate()` has no upper bound on `focal_length_mm` or `plane_width_m`; if needed, an optional post-cast `f32` check or capping `focal_length_mm` in validation would close that tail.
- `dolly open --verify-studio` under forced software renderer was not re-run here and should be part of the production fix's verification pass.

## Retained standalone reproducer and parent verification

The reduced [driver-only reproducer](issue-17-driver-repro.c) is retained from this audit's recorded source. It creates one RGBA8 FBO, uses constant-white fragment output, and moves a screen-filling quad through the 48-frame camera trajectory. It has no Dolly or Kiln dependency. The retained version adds setup/GL error checks, an accelerated-renderer control, and meaningful exit codes: `0` means every frame covered the viewport, `1` means missing pixels were observed, and `2` means setup or GL execution failed.

```sh
mkdir -p .zig-cache/issue17-driver-repro
clang -Wall -Wextra -Werror -Wno-deprecated-declarations \
  docs/diagnostics/issue-17-driver-repro.c -framework OpenGL -lm \
  -o .zig-cache/issue17-driver-repro/repro
./.zig-cache/issue17-driver-repro/repro
./.zig-cache/issue17-driver-repro/repro --hardware
```

Parent recheck on 2026-12-08: compilation exited `0`; `Apple Software Renderer / 4.1 APPLE-24.0.2` lost triangles in `18/48` frames and exited `1`; the identical program on `Apple M4 Pro / 4.1 Metal - 91.7` had `0/48` bad frames and exited `0`. No GL errors occurred. This reproduces the underlying driver failure; it does not validate the forthcoming production clipper.
