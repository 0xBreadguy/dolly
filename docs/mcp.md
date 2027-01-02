# Driving Dolly from an agent (MCP)

In Dolly v0.7.0, `dolly mcp <dir> [--attach | --headless] [--gpu]` starts a stdio [MCP](https://modelcontextprotocol.io) server for one project. An agent can work in an open Studio window or headlessly. Both modes support editing and verifying the delivered film.

- **Auto-attach (default).** On each request Dolly checks for a running `dolly open <dir>` through its per-user project socket (`dolly-<8hex>`). When Studio is open, `act`, `seek`, `get_stage`, `snapshot` and the `kiln_*` UI tools use its in-memory `StageSession`.
- **`--attach`:** requires an already-running `dolly open <dir>` Studio window and exits with an error if none is found.
- **`--headless`:** skips live socket attachment and runs headlessly with lazy GPU initialization (pure-CPU semantics for `kiln_*` by default). Add **`--gpu`** (`dolly mcp <dir> --headless --gpu`) to run headless `kiln_*` tools on Kiln's offscreen EGL/CGL `HeadlessDriver` so `kiln_export_frame` and PNG `kiln_snapshot` render full Studio UI frames without an interactive window. If a live Studio window is open for `<dir>`, mutating `--headless` calls are refused (`live_studio_running`) so Studio's Policy Pill, drag protection, and undo history cannot be bypassed.

Every stage change persists atomically to `stage.json` (`solo` is never persisted). The server speaks JSON-RPC 2.0, one message per line, MCP protocol version `2024-11-05`, backed by Kiln's `kiln-agent` MCP server isolated behind `src/agent/bridge.zig`.

## Hook it up

Install Dolly via Homebrew (`brew install 0xBreadguy/tap/dolly` on Apple Silicon macOS or Linux), a prebuilt archive from [GitHub Releases](https://github.com/0xBreadguy/dolly/releases), or a source build (`zig build -Doptimize=ReleaseFast`). Use an absolute path for your stage directory below.

For clients that read an `mcpServers` JSON block, add this entry to your configuration.

```json
{
  "mcpServers": {
    "dolly": {
      "command": "dolly",
      "args": ["mcp", "/path/to/my-stage"]
    }
  }
}
```

For clients that use an `mcp_servers` TOML table, use the same command and arguments.

```toml
[mcp_servers.dolly]
command = "dolly"
args = ["mcp", "/path/to/my-stage"]
```

If a GUI MCP client doesn't inherit your shell `PATH`, replace `"dolly"` with the full binary path (for example `/opt/homebrew/bin/dolly` on Apple Silicon Homebrew, `/home/linuxbrew/.linuxbrew/bin/dolly` on Linuxbrew, or `/path/to/dolly/zig-out/bin/dolly` from a source build).

On Linux without a GPU, add `LIBGL_ALWAYS_SOFTWARE=1` and `EGL_PLATFORM=surfaceless` to the server's environment in the client configuration.

## The loop

1. **Look.** `get_stage` returns current values in `stage` and lists parameter names, types and ranges in `parameters`. `snapshot` returns camera and framing telemetry, and with `png_path` it also renders a still you can open.
2. **Direct.** `seek` to a moment, then `act` to change it: set a parameter, click-to-focus on part of the UI, add keyframes or cues, apply a preset, or adjust the mix.
3. **Check the frame.** `snapshot` again with a `png_path` and actually look at the image. Use `mode: "passes"` to see Depth/CoC/DoF/Bloom separately, or `mode: "stage"` for the 3D overview.
4. **Render and verify.** `render` a still or the full film. Check `ok` before using the output. You can also call `verify_cues` independently on a full film.

## Tools

Dolly exposes its 6 domain tools alongside Kiln's 5 built-in semantic UI tools (`kiln_*`):

| Tool | Use it to | Key arguments |
| :--- | :--- | :--- |
| `get_stage` | Read the whole project and the parameter catalog | none |
| `snapshot` | Read telemetry at the playhead, optionally render a PNG | `png_path`, `mode` (`film`/`stage`/`passes`/`sound`), `width`, `height`, `dof_taps` |
| `act` | Change the stage (saved to `stage.json`, coalesced into an `Agent:` undo step when live) | `action` plus the arguments for it, below |
| `seek` | Move the playhead (pauses live playback cleanly when attached) | one of `t_sec`, `frame`, `state_id`, `keyframe_id`, `cue_id` |
| `render` | Render a still, contact sheet, sound sheet, audio bounce, full film or excerpt | `out_path` (required), `mode` (`film`/`stage`/`passes`/`sound`/`bounce`/`cut_sheet`), `still_sec` or `frame`, `frame_start`, `frame_end`, `width`, `height`, `dof_taps`, `max_tiles`, `report_path`, `manifest_path`, `codec` (`h264`/`hevc10`/`prores4444`), `transparent`, `stems`, `verify_cues` |
| `verify_cues` | Check a delivered MP4/MOV against the stage's cues and loudness targets | `media_path` (required), `report_path` |
| `kiln_snapshot` | Inspect the Studio semantic tree (including `stage.camera_focus` and `stage.loupe` `meta` JSON in both live and headless modes) and optional jailed PNG (live Studio or `--headless --gpu`) | `include_hidden`, `png`, `probe` |
| `kiln_act` | Click/adjust/type/key or atomic batch `steps` against Studio semantic controls (auto-scrolls valid inspector controls into view and answers in Kiln's own response shape; partially failed batches roll back stage edits and scroll state cleanly) | `action`, `target`, `value`, `delta`, `key`, `steps`, `include_snapshot`, `include_hidden` |
| `kiln_seek` | Step or settle Studio simulation/springs or seek by `time_ms` | `frames`, `time_ms`, `settle`, `max_frames` |
| `kiln_resize` | Resize headless viewport dimensions (safely refused in live windowed Studio) | `width`, `height`, `dpr` |
| `kiln_export_frame` | Capture an offscreen-FBO PNG of live Studio or `--headless --gpu` Studio relative to `<dir>/out` (returns `capture_unsupported` in pure-CPU `--headless` mode) | `png` |

For visual PNG snapshots, live Studio and both headless rendering paths check the framebuffer before readback. If the renderer returns `fbo == 0`, the call fails with `RenderShaderFailed` before writing a PNG. A file already at `png_path` could be from an earlier call.

### Render and verify

Video inherits `film.hdr_transfer`. For PQ or HLG, use opaque `film` mode and choose `hevc10` or `prores4444`. Stills and Studio previews stay SDR. The CLI offers per-render `--hdr` and `--otio` flags. Neither is an MCP `render` argument.

For `film`, `stage` and `passes`, pass `still_sec` or `frame` for one PNG. Omit both to render video. Use `frame_start` (inclusive, default 0) and `frame_end` (exclusive, default total frames) for an excerpt. The automatic verifier uses that range. The standalone `verify_cues` tool expects the full timeline.

- **Cut sheet.** `mode: "cut_sheet"` writes a PNG to `out_path`. It prioritizes pairs around hard cuts and state transitions, then interaction and marker cues, then start, midpoint and end. `width` and `height` set tile size (default 480×270). `max_tiles` defaults to 16 (1–64) and `dof_taps` to 32. Add `report_path` for per-tile JSON with frame, time, selection reason, focus, camera speed, visible object count and center CoC.
- **Manifest.** For a visual still or video, set `manifest_path` to a separate JSON path. Dolly records the stage and asset hashes, render settings, frame range, output bytes and SHA-256, audio master hash when available, and verification status. A successful response echoes the path.
- **Video verification.** By default MCP verifies when the stage has cues, audio or more than one primary state (root states when present, otherwise the first object's states). Set `verify_cues` to `true` or `false` to override. The response includes the report under both `verify_cues` and `cue_verification` when available.
- **Atomic publication.** Dolly encodes video to a temporary file beside the destination, runs enabled checks and writes any requested manifest before renaming the video into place. A failed check returns `{"ok":false,"error":"cue_verification_failed","out_path":"…"}` with the report. The previous destination stays intact. Treat `out_path` as the requested path until `ok` is true.

## Live Co-Director Controls in Studio

When `dolly open <dir>` is running alongside an attached MCP agent:

- **Policy Pill (`agent.policy`):** Toggle between **`Agent: Co-Direct`** (agents can edit with provenance-tagged Undo; second concurrent exports and `solo` persistence remain blocked) and **`Agent: Inspect`** (strictly read-only: `get_stage`, `snapshot`, and `kiln_snapshot` succeed while all mutating `act` / `kiln_act` and `seek` / `kiln_seek` calls are refused with `{"ok":false,"error":"action_refused","reason":"inspect_mode"}`).
- **Drag Protection:** While you are dragging a slider, timeline handle, or 3D viewport orbit, mutating agent actions and seeks (`act`, `seek`, `kiln_act`, `kiln_seek`) are automatically refused with `{"ok":false,"error":"action_refused","reason":"user_dragging"}`. Nothing changes; retry once the drag ends.
- **Occlusion & Lock-Screen Resilience:** When the Studio window is occluded, minimized, hidden, or behind a locked screen, `dolly open` stops presenting frames (so it never blocks on display vsync) and keeps polling and draining the live socket on a timer, so MCP calls keep answering. It restores presentation when the window is visible again. On macOS, Dolly holds an App Nap opt-out while the socket is up so the system can't throttle those timers. Known limit: this is covered by tests that simulate occlusion but hasn't been soak-tested against a real macOS screen lock, and a lock that lands mid-swap could hold that one frame until unlock.
- **Snapshots after media edits.** A live visual `snapshot` with `png_path` checks the loaded sources against the current stage. After an object or source edit, Studio reloads stale media before drawing the still, even while occluded or minimized. If loading fails, the request reports the error and the viewport keeps its previous media.
- **Live Interactive Guardrails:** In live-attach mode, synchronous `snapshot` PNG captures are capped at `1920×1080` and `64` DoF taps so Studio stays responsive (use `render` for 4K / 256-tap stills and video, which run out-of-process in `dolly mcp`), `kiln_seek` / `kiln_act` step budgets are capped at 16 steps per RPC, and `kiln_export_frame` refuses `time_ms` (use `seek` to move Studio's authoritative playhead first). Budget refusals are `batch_budget_exceeded` (more than 16 `steps`), `drag_budget_exceeded` (a drag `steps` count over 16) and `seek_budget_exceeded` (`frames` over 16, or `settle` with `max_frames` over 16). Any JSON number counts, including floats such as `1000.0`, and `settle` without a valid `max_frames` counts as Kiln's 180-frame default, so pass `max_frames` of 16 or less.
- **Coalesced Agent Undo & Ghost Reticle:** Multi-step agent batches collapse into a single `Agent: ...` undo checkpoint with a one-click `Undo` notice (`Ctrl+Z` rolls the whole batch back). Agent focus-rack / viewport actions animate a translucent **Ghost Reticle** gliding to the target UV and fading out.
- **The Glass Witness (`L`, `view.loupe`, or `act set_loupe`):** Toggles and aims a live circular 6× optical subpixel loupe sampling the live HDR scene/final frame at either viewport `uv` or camera-independent UI-plane `virtual_px`, and publishes both `loupe` telemetry in `snapshot`/`act` responses and a `stage.loupe` `viewport_object` semantic node (`meta`: `uv`, `virtual_px`, `subpixel_vis`, `coc_px`, `depth_m`) in live and headless modes. Live, `uv` is measured in Studio's picture (always 16:9), so aim, telemetry and the node agree even when the film's `meta.resolution` is another shape.

## `act` actions

Pass arguments beside `action` in the tool call. Object, state, look and keyframe upserts patch existing IDs. New states and object keys default to the playhead. Dolly validates the resulting stage before saving an edit.

| `action` | Arguments | Notes |
| :--- | :--- | :--- |
| `set_param` | `param`, `value`, `apply_to_keyframes` | Use a dotted name from `get_stage`. See the parameter table below for all 45 names and how to override a named look. |
| `click_to_focus` | `uv` (`[u, v]` in 0..1) **or** `virtual_px` (`[x, y]` in UI-plane virtual pixels), `apply_to_keyframes` | Viewport `uv` picks a world panel in the film frame (`meta.resolution` aspect). `virtual_px` targets the primary panel in UI coordinates. Live Studio puts the Ghost Reticle and loupe on the focused point in its own picture. A `virtual_px` that is on the UI plane but outside the current frame still sets focus; live Studio just shows no Ghost Reticle for it |
| `set_loupe` | `enabled` (bool), `uv` (`[u, v]`) **or** `virtual_px` (`[x, y]`) | Enables/disables and aims the 6× Glass Witness loupe deterministically without modifying `stage.json`; returns `loupe` optical telemetry. With no arguments it toggles. Enabling switches to `film` mode. Ranges are strict: `uv` outside 0..1 fails with `UvOutOfBounds`, `virtual_px` outside `surface.virtual_resolution` with `VirtualPxOutOfBounds`, and an on-plane point outside the frame with `TargetOutOfFrame`. A failed call changes nothing |
| `apply_preset` | `preset` | `macro_reveal`, `cinematic_orbit`, `focus_rack`, `hero_tilt` |
| `upsert_object` | `id`, `label`, `state_source`, `position`, `rotation_deg`, `plane_width_m`, `corner_radius_px`, `bezel_mm`, `thickness_mm`, `glass_depth_mm`, `alpha_mode`, `mask`, `uv_rect`, `opacity`, `exposure_ev`, `space` | Creation requires `state_source` and makes one state with the object's ID at 0 s. On a single-state object this updates the source. For multiple states use `upsert_state`. The first object on a single-plane stage moves the original states to an underlying `"page"` object unless the new object itself is named `"page"`. |
| `delete_object` | `id` | Removing the last object requires root states. Clear lens, keyframe, anchor and audio ride references first. |
| `upsert_object_keyframe` | `object_id`, `id`, `t_sec`, `easing`, `position`, `rotation_deg`, `uv_rect`, `opacity`, `exposure_ev` | A new key starts from the object's base pose. Pass `null` for crop, opacity or exposure to resume inheritance. |
| `delete_object_keyframe` | `object_id`, `id` | Removes the pose key from this object only. |
| `upsert_state` | `id`, `object_id`, `label`, `t_sec`, `source`, `in_sec`, `rate`, `transition_type`, `transition_duration_sec` | Omit `object_id` for root states. New states require `source`. For clips, `in_sec` is the nonnegative starting offset and `rate` is the playback multiplier (greater than 0 through 16). Pass `null` to restore defaults of 0 and 1 respectively. Transitions are `cut` or `crossfade`. |
| `delete_state` | `id`, `object_id` | Omit `object_id` for root states. Keep at least one state on each object or on a single-plane stage. |
| `upsert_look` | `id`, `aperture_fstop`, `exposure_ev`, `light_pool_intensity`, `light_pool_pos`, `light_pool_color`, `light_pool_spread`, `background_color`, `cyclorama_inner`, `cyclorama_outer`, `bloom_intensity`, `subpixel_strength`, `glass_reflectivity`, `chromatic_aberration`, `axial_ca` | Set reusable lighting and grade fields. A keyframe applies its named look over base settings and then applies its own overrides. |
| `delete_look` | `id`, `force` | A referenced look returns `LookInUse`. With `force: true`, Dolly clears the keyframe references and removes the look. |
| `upsert_keyframe` | `id`, `t_sec`, `position`, `target`, `roll_deg`, `fov_deg`, `arc`, `through`, `focus_window`, `look`, `focus_object`, `focus_distance_m`, `focus_point_uv`, `aperture_fstop`, `exposure_ev`, `light_pool_intensity`, `light_pool_pos`, `light_pool_color`, `light_pool_spread`, `background_color`, `cyclorama_inner`, `cyclorama_outer`, `bloom_intensity`, `subpixel_strength`, `glass_reflectivity`, `chromatic_aberration`, `axial_ca`, `easing` | `look` names a preset in `looks[]`. `focus_object` names a world object and clears a previous fixed distance. Pass `null` to clear either reference. `arc: true` orbits the target into this key. Set it to `false` or `null` for straight travel. |
| `delete_keyframe` | `id` | Removes a camera keyframe. At least one must remain. |
| `upsert_cue` | `id`, `t_sec`, `kind`, `label`, `tol_ms`, `state_id`, `stem_id` | `kind` defaults to `state_cut`. The verifier checks `state_cut` and `audio_beat` against the delivered media. `stem_id` is informational. Use `marker` for unchecked triggers. `camera_hit` and `focus_lock` fail with `unsupported_visual_cue_kind`. |
| `delete_cue` | `id` | Removes the cue with this ID. |
| `set_meta` | `duration_sec`, `fps` | Both must be JSON numbers (a string such as `"3"` is rejected). `fps` must be a whole number, 24, 30 or 60 (`24.0` is accepted, `24.9` is rejected); `duration_sec` in (0, 600]. A rejected call writes nothing. Setting the current values is a no-op that leaves `stage.json` untouched. A duration or fps that leaves timeline items past the end still applies, and returns `"warning": "timeline_past_duration"` plus a `warnings` array (`keyframes_past_end`, `states_past_end`, `cues_past_end`, `stem_ends_past_end`). "Past the end" is judged on the rendered frame grid: the film has `round(duration_sec × fps)` frames, so a state or cue whose first frame is that index or later never appears. An `audio_beat` cue plays on the audio clock, so it is past the end only at or after the film's end time (`frames / fps`) |
| `set_stem_param` | `stem_id`, `param`, `value` | `param`: `gain_db`, `pan`, `send`, `highpass_hz`, `lowpass_hz`, `lowpass_q`, `mute`, `active_take`. `solo` is rejected because it's never saved |
| `set_audio_master` | `normalize`, `target_lufs`, `gain_db`, `ceiling_dbtp`, `highpass_hz`, `fade_out_sec` | |
| `set_mode` | `mode` | `film`, `stage`, `passes`; session only, not saved |
| `orbit_stage` | `yaw_deg`, `pitch_deg`, `distance` | Moves the Stage-view director camera; session only |

### Object and camera edits

`space` defaults to `"world"`. Use `"screen"` for a plate over the graded picture. Its `position` is `[cx, cy, z_order]` with (0, 0) at the center, +1 at the right or top edge and higher Z on top. `plane_width_m` is a fraction of viewport width, and `rotation_deg[2]` controls roll. Plates default to `alpha_mode: "texture_alpha"`.

`uv_rect` is `[u0, v0, u1, v1]` in normalized source coordinates measured from the top left. `opacity` runs from 0 to 1. Object `exposure_ev` adjusts world panel emission (−8 to 8 stops). Look and camera keyframe exposure adjusts the film (−4 to 4). Set `thickness_mm` or `glass_depth_mm` to `null` to inherit stage settings.

Camera and object keys accept `linear`, `ease_in_out`, `cubic_out`, `expo_out`, `spring` and `hold` easing. Put `hold` on the incoming key for a hard cut. It takes precedence over `arc`.

### Camera and look patches in schema v0.5

Pass these fields directly beside `action` and `id`. Omit a field to keep its value or pass `null` to clear it.

- **`upsert_keyframe` only.** `through: true` carries position and target velocity through an interior key. It has no effect beside an orbit, a hold or a same-time cut, or at a shot boundary. `focus_window: [start, end]` replaces the lens window for the incoming segment. Use `0 <= start < end <= 1`. For example, `[0.25, 0.75]` runs the eased focus pull in the middle half of the move. A hold still cuts at the key.
- **`upsert_keyframe` and `upsert_look`.** `light_pool_color` takes three nonnegative linear RGB numbers. `light_pool_spread` takes two strictly positive numbers. Dolly interpolates the resolved values between keys. A `stage.lights` rig replaces the single pool.

A new MCP key samples the directed position, target and roll at `t_sec` (default playhead). Playback adds seeded handheld drift once. Supply `through` explicitly for a new MCP key. Studio's [`captureKeyframe`](../src/project/edit.zig) also samples the drift-free pose and sets `through: true` only when the segment being split actually uses a pass-through curve.

### `set_param` reference

Use the exact dotted name and a JSON `value`. Numeric ranges are inclusive. Dolly clamps finite numbers to the listed bounds and rejects invalid enum values. The 11 rows marked **v0.5** promote older stages to schema `0.5` even when you explicitly set the default. A non-null v0.5 camera or look patch also promotes the stage, including `through: false`. Clearing fields never downgrades it. Reading an older stage leaves its file alone.

The lens arrays `lens.tilt_deg` and `lens.focus_window` are stage-file settings outside this catalog. Use `upsert_keyframe` for an individual focus window.

| `param` | JSON value | Behavior |
| :--- | :--- | :--- |
| `lens.focal_length_mm` | number 18 to 200 |  |
| `lens.aperture_fstop` | number 0.95 to 22 |  |
| `lens.focus_distance_m` | number 0.05 to 50 | Clears base focus UV and object. |
| `lens.focus_object` | string or null | World object ID or `null` to clear. |
| `lens.focus_interp` | `"meters"`, `"diopter"` | **v0.5** Linear distance in meters or reciprocal distance. |
| `lens.handheld_amount` | number 0 to 1 | **v0.5** 0 locks the camera. Audio rides ignore drift. |
| `lens.handheld_freq_hz` | number 0.1 to 4 | **v0.5** Base frequency in Hz, default 0.45. |
| `lens.tilt_align_object` | number 0 to 1 | **v0.5** 1 aligns focus to the panel. |
| `lens.bokeh_anamorphic` | number 0.5 to 2 | **v0.5** 1 is round. |
| `lens.iris_blades` | `0`, `5`, `6`, `7`, `8`, `9` | **v0.5** 0 is circular. Other values select a polygon. |
| `lens.iris_rotation_deg` | number -180 to 180 | **v0.5** Degrees. |
| `lens.cats_eye` | number 0 to 1 | **v0.5** Narrows blur near the edges. |
| `lens.max_coc_px` | number 0 to 96 |  |
| `lens.overscan_px` | number 0 to 96 or `"auto"` | 0 or `null` clears the margin. |
| `surface.subpixel_layout` | `"none"`, `"rgb_stripe"`, `"bgr_stripe"`, `"oled_stripe"` |  |
| `surface.subpixel_strength` | number 0 to 1 |  |
| `surface.subpixel_peak` | number 1.05 to 6 |  |
| `surface.pixel_gap` | number 0 to 0.45 |  |
| `surface.glass_reflectivity` | number 0 to 1 |  |
| `surface.glass_roughness` | number 0.02 to 1 |  |
| `surface.light_pool_intensity` | number 0 to 4 |  |
| `surface.light_pool_roll_deg` | number -180 to 180 | Counterclockwise degrees. |
| `film.bloom_intensity` | number 0 to 2 |  |
| `film.bloom_threshold` | number 0 to 4 |  |
| `film.bloom_scale_mode` | `"texel"`, `"physical"` | Physical spread scales with output height. |
| `film.exposure_ev` | number -4 to 4 |  |
| `film.highlight_shoulder` | number 0.5 to 1 |  |
| `film.shoulder_mode` | `"channel"`, `"hue_preserving"` | **v0.5** SDR highlight compression. |
| `film.hdr_transfer` | `"sdr"`, `"pq"`, `"hlg"` | **v0.5** Video output transfer. |
| `film.hdr_paper_white_nits` | number 80 to 400 | **v0.5** SDR white in HDR, default 203 nits. |
| `film.vignette` | number 0 to 1 |  |
| `film.grain_amount` | number 0 to 0.25 |  |
| `film.chromatic_aberration` | number 0 to 1 |  |
| `film.axial_ca` | number 0 to 0.3 |  |
| `film.shutter_angle_deg` | number 0 to 360 |  |
| `film.shutter_samples` | number 1 to 16 | Rounded to a whole number. |
| `film.lut_path` | string or null | Project-relative `.cube` path or `null` to clear. |
| `film.lut_strength` | number 0 to 1 |  |
| `stage.background_mode` | `"void"`, `"cyclorama"`, `"transparent"` |  |
| `stage.bezel_mm` | number 0 to 50 |  |
| `stage.corner_radius_px` | number 0 to 256 |  |
| `stage.cast_shadows` | boolean | Requires world objects. |
| `stage.screen_bounce` | number 0 to 2 | Primary panel light on the cyclorama. |
| `stage.thickness_mm` | number 0 to 50 | Slab depth in mm. |
| `stage.glass_depth_mm` | number 0 to 15 | Gap from glass to pixels in mm. |

By default, `set_param` edits the base value. A conflicting keyframe or named look can trigger `"warning": "overridden_by_keyframes"` with a keyframe ID. Pass `apply_to_keyframes: true` to clear conflicting overrides. For a field supplied by a named look, Dolly writes the new value directly on each affected keyframe and leaves the shared `looks[]` entry intact.

Setting focal length across keyframes clears their `fov_deg`. Setting focus distance across keyframes clears distance, target and UV overrides. Setting `lens.focus_object` across keyframes clears distance and target overrides while preserving UVs. `click_to_focus` defaults to applying focus across keyframes.

## Example

These are real requests and work as-is against a project made with `dolly init my-stage --scored`:

```json
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"me","version":"0"}}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"seek","arguments":{"t_sec":1.5}}}
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"act","arguments":{"action":"set_param","param":"lens.aperture_fstop","value":2.0,"apply_to_keyframes":true}}}
{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"snapshot","arguments":{"png_path":"/tmp/shot.png","width":960,"height":540}}}
{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"render","arguments":{"out_path":"/tmp/sheet.png","mode":"sound"}}}
```

`seek`, `act` and `snapshot` all reply with the same telemetry block (playhead, active state, camera pose and speed, focus, coverage, CoC). `render` with `mode: "sound"` also returns the full audio report.

## Things that trip agents up

- **Path rules differ between Dolly and `kiln_*` tools.** Dolly's `snapshot`, `render`, and `verify_cues` resolve `png_path`, `out_path`, `media_path`, `manifest_path` and `report_path` against the MCP server's working directory (pass absolute paths). Kiln's `kiln_snapshot` (`png`) and `kiln_export_frame` (`png`) are jailed to relative paths under `<dir>/out`.
- **Headless `--gpu` enables Studio UI PNG capture without a window.** Plain `--headless` runs Studio on Kiln's CPU driver (`draws: 0`), where `kiln_export_frame` and PNG `kiln_snapshot` return `capture_unsupported`. Pass `--headless --gpu` to run Kiln's offscreen EGL/CGL `HeadlessDriver` for full Studio PNG captures, or use Dolly's `snapshot` (`png_path`) / `render` for pure 3D frames. If the GPU driver can't start (no EGL/CGL display), the server logs it once to stderr and keeps going on the CPU driver: semantic `kiln_*` calls work, and PNG calls return `capture_unsupported` with `"reason":"gpu_init_failed:<error>"`. If the driver never started, it doesn't retry for the rest of the session. If it ran earlier and a later restart fails (for example after `render` released it), only that call falls back and the next call retries.
- **Auto-scroll and atomic batch rollback.** Valid controls scrolled outside the inspector's visible clip rect (such as `film.bloom_intensity` at `1440×810`) are scrolled into view right before the `kiln_act` step that targets them, so you don't get `target_clipped` for a control that is merely scrolled out. After a successful call the inspector stays scrolled where it ended. The response has exactly the shape Kiln's `act` returns, batches included: `changes`, `hit_pos` (from the last step that had one), `steps_executed`, `settled`, and, on failure, Kiln's raw `error` string plus `failed_step`. If any step in a multi-step `kiln_act` batch genuinely fails, Dolly rolls back the entire batch's stage changes, undo checkpoint (your redo history survives), and inspector scroll position. Studio mode, the loupe, and keyboard focus changed by earlier steps stay as they are. On `ok:false`, `changes` and `snapshot` describe the UI before that rollback, so take a fresh `kiln_snapshot` rather than applying them. A single auto-scrolled step reports `changes` after its scroll; a batch reports them from before step 0's scroll, so it can include `visible` flips.
- **Check for JSON-RPC errors before reading the tool result.** Kiln validates `kiln_*` arguments before dispatch. For example, `"delta": null` in `kiln_act` returns `{"code":-32602,"message":"Invalid tool arguments"}` in the top-level `error` field and leaves the stage unchanged in both live and headless modes. Studio refusals appear in the tool result, with a `reason` such as `user_dragging` or `inspect_mode`.
- **`studio_unresponsive`.** When live Studio doesn't answer on its socket in time, every tool returns `{"ok":false,"error":"studio_unresponsive","reason":"<socket error>","hint":"..."}`. Studio may be busy with a large synchronous snapshot, stalled, or suspended by the OS. Bring the window forward and retry, or close Studio and use `--headless` (headless edits are refused while Studio is open).
- **Headless loupe aspect.** Headless `loupe` telemetry measures `uv` in the film's `meta.resolution` aspect, and headless `kiln_act set_loupe` with `virtual_px` aims in that same aspect, while the headless `stage.loupe` node is laid out in Studio's 16:9 picture. For a non-16:9 film the two can disagree headlessly; trust the telemetry (its `virtual_px` is the UI pixel actually sampled). Live Studio uses its picture aspect for both.
- **Target UI landmarks in `virtual_px` to stay framing-independent.** Both `click_to_focus` and `set_loupe` accept `virtual_px` (`[x, y]` in `surface.virtual_resolution` pixel coordinates) in addition to viewport `uv`, removing probe-render guesswork as the camera moves.
- **Calibrate camera rides from data.** The audio report (`render` with `mode: "bounce"` or `"sound"`) includes percentiles for `camera.speed`, `camera.distance_m` and the other telemetry signals. Use them to set a ride's input range instead of guessing.
- **Look at what you render.** Telemetry tells you the focus distance and coverage, but only the PNG tells you whether the shot reads. Open the stills and sound sheets.

See the [v0.5 stage schema](../schemas/stage.v0.5.schema.json) for the project format. [The domain module](../src/agent/domain.zig) defines the base tool schemas. [The MCP server](../src/mcp/server.zig) adds `manifest_path` to the registered `render` schema.
