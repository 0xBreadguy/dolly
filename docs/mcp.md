# Driving Dolly from an agent (MCP)

`dolly mcp <dir> [--attach | --headless] [--gpu]` starts a stdio [MCP](https://modelcontextprotocol.io) server for one project. An agent can inspect the shot, change it, render stills or a full film, and check the delivered file — either **live inside an open `dolly open <dir>` Studio window** (co-directing alongside you) or **headlessly** with no display or audio device required.

- **Auto-attach (default):** probes for a running `dolly open <dir>` Studio window via its per-user, project-hash-scoped Unix-domain socket (`dolly-<8hex>`) and re-probes dynamically per request if Studio opens or closes later. When found, Dolly domain edits (`act`, `seek`, `get_stage`, `snapshot`) and built-in `kiln_*` UI tools route straight into Studio's authoritative in-memory `StageSession` — never mutating competing copies of `stage.json`.
- **`--attach`:** requires an already-running `dolly open <dir>` Studio window and exits with an error if none is found.
- **`--headless`:** skips live socket attachment and runs headlessly with lazy GPU initialization (pure-CPU semantics for `kiln_*` by default). Add **`--gpu`** (`dolly mcp <dir> --headless --gpu`) to run headless `kiln_*` tools on Kiln's offscreen EGL/CGL `HeadlessDriver` so `kiln_export_frame` and PNG `kiln_snapshot` render full Studio UI frames without an interactive window. If a live Studio window is open for `<dir>`, mutating `--headless` calls are refused (`live_studio_running`) so Studio's Policy Pill, drag protection, and undo history cannot be bypassed.

Every stage change persists atomically to `stage.json` (`solo` is never persisted). The server speaks JSON-RPC 2.0, one message per line, MCP protocol version `2024-11-05`, backed by Kiln's `kiln-agent` MCP server isolated behind `src/agent/bridge.zig`. There are **zero LLMs inside Dolly** — Dolly is a shared deterministic multiplayer stage driven by you and whatever external agent connects over MCP.

## Hook it up

Install Dolly first — via Homebrew (`brew install 0xBreadguy/tap/dolly` on Apple Silicon macOS or Linux), a prebuilt archive from [GitHub Releases](https://github.com/0xBreadguy/dolly/releases), or building from source (`zig build -Doptimize=ReleaseFast`). Use an absolute path for your stage directory below.

**Claude Code**

```bash
claude mcp add dolly -- dolly mcp /path/to/my-stage
```

Add `-s project` to write it to a shared `.mcp.json` instead of your user config.

**Any client that takes an `mcpServers` JSON block** (`.mcp.json`, Cursor, and others):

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

**Codex** (`~/.codex/config.toml`):

```toml
[mcp_servers.dolly]
command = "dolly"
args = ["mcp", "/path/to/my-stage"]
```

If a GUI MCP client doesn't inherit your shell `PATH`, replace `"dolly"` with the full binary path (for example `/opt/homebrew/bin/dolly` on Apple Silicon Homebrew, `/home/linuxbrew/.linuxbrew/bin/dolly` on Linuxbrew, or `/path/to/dolly/zig-out/bin/dolly` from a source build).

On Linux without a GPU, add `LIBGL_ALWAYS_SOFTWARE=1` and `EGL_PLATFORM=surfaceless` to the server's environment (`-e` in `claude mcp add`, an `env` object/table in the configs above).

## The loop

The server's own instructions say the same thing: look first, then direct, then render and verify.

1. **Look.** `get_stage` returns the full `stage.json` plus every settable parameter with its range and current value. `snapshot` returns camera and framing telemetry, and with `png_path` it also renders a still you can open.
2. **Direct.** `seek` to a moment, then `act` to change it: set a parameter, click-to-focus on part of the UI, add keyframes or cues, apply a preset, or adjust the mix.
3. **Check the frame.** `snapshot` again with a `png_path` and actually look at the image. Use `mode: "passes"` to see Depth/CoC/DoF/Bloom separately, or `mode: "stage"` for the 3D overview.
4. **Render and verify.** `render` a still or the full film. Video renders from MCP run the cue verifier automatically (pass `verify_cues: false` to skip it), and you can call `verify_cues` on any file yourself.

## Tools

Dolly exposes its 6 domain tools alongside Kiln's 5 built-in semantic UI tools (`kiln_*`):

| Tool | Use it to | Key arguments |
| :--- | :--- | :--- |
| `get_stage` | Read the whole project and the parameter catalog | none |
| `snapshot` | Read telemetry at the playhead, optionally render a PNG | `png_path`, `mode` (`film`/`stage`/`passes`/`sound`), `width`, `height`, `dof_taps` |
| `act` | Change the stage (saved to `stage.json`, coalesced into an `Agent:` undo step when live) | `action` plus the arguments for it, below |
| `seek` | Move the playhead (pauses live playback cleanly when attached) | one of `t_sec`, `frame`, `state_id`, `keyframe_id`, `cue_id` |
| `render` | Still, sound sheet, audio bounce, or full/sub-range video | `out_path` (required), `mode` (`film`/`stage`/`passes`/`sound`/`bounce`), `still_sec` or `frame`, `frame_start`, `frame_end`, `width`, `height`, `dof_taps`, `codec` (`h264`/`hevc10`/`prores4444`), `transparent`, `stems`, `verify_cues` |
| `verify_cues` | Check a delivered MP4/MOV against the stage's cues and loudness targets | `media_path` (required), `report_path` |
| `kiln_snapshot` | Inspect the Studio semantic tree (including `stage.camera_focus` and `stage.loupe` `meta` JSON in both live and headless modes) and optional jailed PNG (live Studio or `--headless --gpu`) | `include_hidden`, `png`, `probe` |
| `kiln_act` | Click/adjust/type/key or atomic batch `steps` against Studio semantic controls (auto-scrolls valid inspector controls into view and answers in Kiln's own response shape; partially failed batches roll back stage edits and scroll state cleanly) | `action`, `target`, `value`, `delta`, `key`, `steps`, `include_snapshot`, `include_hidden` |
| `kiln_seek` | Step or settle Studio simulation/springs or seek by `time_ms` | `frames`, `time_ms`, `settle`, `max_frames` |
| `kiln_resize` | Resize headless viewport dimensions (safely refused in live windowed Studio) | `width`, `height`, `dpr` |
| `kiln_export_frame` | Capture an offscreen-FBO PNG of live Studio or `--headless --gpu` Studio relative to `<dir>/out` (returns `capture_unsupported` in pure-CPU `--headless` mode) | `png` |

## Live Co-Director Controls in Studio

When `dolly open <dir>` is running alongside an attached MCP agent:

- **Policy Pill (`agent.policy`):** Toggle between **`Agent: Co-Direct`** (agents can edit with provenance-tagged Undo; second concurrent exports and `solo` persistence remain blocked) and **`Agent: Inspect`** (strictly read-only: `get_stage`, `snapshot`, and `kiln_snapshot` succeed while all mutating `act` / `kiln_act` and `seek` / `kiln_seek` calls are refused with `{"ok":false,"error":"action_refused","reason":"inspect_mode"}`).
- **Drag Protection:** While you are dragging a slider, timeline handle, or 3D viewport orbit, mutating agent actions and seeks (`act`, `seek`, `kiln_act`, `kiln_seek`) are automatically refused with `{"ok":false,"error":"action_refused","reason":"user_dragging"}`. Nothing changes; retry once the drag ends.
- **Occlusion & Lock-Screen Resilience:** When the Studio window is occluded, minimized, hidden, or behind a locked screen, `dolly open` stops presenting frames (so it never blocks on display vsync) and keeps polling and draining the live socket on a timer, so MCP calls keep answering. It restores presentation when the window is visible again. On macOS, Dolly holds an App Nap opt-out while the socket is up so the system can't throttle those timers. Known limit: this is covered by tests that simulate occlusion but hasn't been soak-tested against a real macOS screen lock, and a lock that lands mid-swap could hold that one frame until unlock.
- **Live Interactive Guardrails:** In live-attach mode, synchronous `snapshot` PNG captures are capped at `1920×1080` and `64` DoF taps so Studio stays responsive (use `render` for 4K / 256-tap stills and video, which run out-of-process in `dolly mcp`), `kiln_seek` / `kiln_act` step budgets are capped at 16 steps per RPC, and `kiln_export_frame` refuses `time_ms` (use `seek` to move Studio's authoritative playhead first). Budget refusals are `batch_budget_exceeded` (more than 16 `steps`), `drag_budget_exceeded` (a drag `steps` count over 16) and `seek_budget_exceeded` (`frames` over 16, or `settle` with `max_frames` over 16). Any JSON number counts, including floats such as `1000.0`, and `settle` without a valid `max_frames` counts as Kiln's 180-frame default, so pass `max_frames` of 16 or less.
- **Coalesced Agent Undo & Ghost Reticle:** Multi-step agent batches collapse into a single `Agent: ...` undo checkpoint with a one-click `Undo` notice (`Ctrl+Z` rolls the whole batch back). Agent focus-rack / viewport actions animate a translucent **Ghost Reticle** gliding to the target UV and fading out.
- **The Glass Witness (`L`, `view.loupe`, or `act set_loupe`):** Toggles and aims a live circular 6× optical subpixel loupe sampling the live HDR scene/final frame at either viewport `uv` or camera-independent UI-plane `virtual_px`, and publishes both `loupe` telemetry in `snapshot`/`act` responses and a `stage.loupe` `viewport_object` semantic node (`meta`: `uv`, `virtual_px`, `subpixel_vis`, `coc_px`, `depth_m`) in live and headless modes. Live, `uv` is measured in Studio's picture (always 16:9), so aim, telemetry and the node agree even when the film's `meta.resolution` is another shape.

With a visual mode, `render` makes a still PNG when you pass `still_sec` or `frame`, and the full film (`.mp4` or `.mov`) when you pass neither.

### `act` actions

| `action` | Arguments | Notes |
| :--- | :--- | :--- |
| `set_param` | `param`, `value`, `apply_to_keyframes` | `param` is a dotted name from `get_stage`, such as `lens.aperture_fstop`, `film.bloom_intensity`, `film.shutter_angle_deg`, or `film.shutter_samples` |
| `click_to_focus` | `uv` (`[u, v]` in 0..1) **or** `virtual_px` (`[x, y]` in UI-plane virtual pixels), `apply_to_keyframes` | Focuses onto the UI plane by UV in the film frame (`meta.resolution` aspect) or framing-independent UI pixel coordinates. Live Studio puts the Ghost Reticle and loupe on the focused point in its own picture. A `virtual_px` that is on the UI plane but outside the current frame still sets focus; live Studio just shows no Ghost Reticle for it |
| `set_loupe` | `enabled` (bool), `uv` (`[u, v]`) **or** `virtual_px` (`[x, y]`) | Enables/disables and aims the 6× Glass Witness loupe deterministically without modifying `stage.json`; returns `loupe` optical telemetry. With no arguments it toggles. Enabling switches to `film` mode. Ranges are strict: `uv` outside 0..1 fails with `UvOutOfBounds`, `virtual_px` outside `surface.virtual_resolution` with `VirtualPxOutOfBounds`, and an on-plane point outside the frame with `TargetOutOfFrame`. A failed call changes nothing |
| `apply_preset` | `preset` | `macro_reveal`, `cinematic_orbit`, `focus_rack`, `hero_tilt` |
| `upsert_keyframe` | `id`, `t_sec`, `position`, `target`, `roll_deg`, `fov_deg`, `aperture_fstop`, `focus_distance_m`, `focus_point_uv`, `exposure_ev`, `light_pool_intensity`, `light_pool_pos`, `background_color`, `cyclorama_inner`, `cyclorama_outer`, `bloom_intensity`, `subpixel_strength`, `glass_reflectivity`, `chromatic_aberration`, `axial_ca`, `easing` | `easing`: `linear`, `ease_in_out`, `cubic_out`, `expo_out`, `spring`, `hold` (hard camera cut — goes on the **incoming** keyframe at the cut time). Updating an existing `id` patches only the provided fields and preserves omitted camera/override fields |
| `upsert_cue` | `id`, `t_sec`, `kind`, `label`, `tol_ms`, `state_id`, `stem_id` | `kind` defaults to `state_cut`; `verify-cues` verifies `state_cut` and `audio_beat`, passes `marker` unchecked, and rejects `camera_hit`/`focus_lock` (`unsupported_visual_cue_kind`) — use `marker` for camera/foley triggers. `stem_id` labels which stem should make an `audio_beat`; the verifier always measures the delivered file's mix |
| `set_meta` | `duration_sec`, `fps` | Both must be JSON numbers (a string such as `"3"` is rejected). `fps` must be a whole number, 24, 30 or 60 (`24.0` is accepted, `24.9` is rejected); `duration_sec` in (0, 600]. A rejected call writes nothing. Setting the current values is a no-op that leaves `stage.json` untouched. A duration or fps that leaves timeline items past the end still applies, and returns `"warning": "timeline_past_duration"` plus a `warnings` array (`keyframes_past_end`, `states_past_end`, `cues_past_end`, `stem_ends_past_end`). "Past the end" is judged on the rendered frame grid: the film has `round(duration_sec × fps)` frames, so a state or cue whose first frame is that index or later never appears. An `audio_beat` cue plays on the audio clock, so it is past the end only at or after the film's end time (`frames / fps`) |
| `set_stem_param` | `stem_id`, `param`, `value` | `param`: `gain_db`, `pan`, `send`, `highpass_hz`, `lowpass_hz`, `lowpass_q`, `mute`, `active_take`. `solo` is rejected because it's never saved |
| `set_audio_master` | `normalize`, `target_lufs`, `gain_db`, `ceiling_dbtp`, `highpass_hz`, `fade_out_sec` | |
| `set_mode` | `mode` | `film`, `stage`, `passes`; session only, not saved |
| `orbit_stage` | `yaw_deg`, `pitch_deg`, `distance` | Moves the Stage-view director camera; session only |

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

- **Path rules differ between Dolly and `kiln_*` tools.** Dolly's `snapshot`, `render`, and `verify_cues` resolve `png_path`, `out_path`, and `report_path` against the MCP server's working directory (pass absolute paths). Kiln's `kiln_snapshot` (`png`) and `kiln_export_frame` (`png`) are jailed to relative paths under `<dir>/out`.
- **Headless `--gpu` enables Studio UI PNG capture without a window.** Plain `--headless` runs Studio on Kiln's CPU driver (`draws: 0`), where `kiln_export_frame` and PNG `kiln_snapshot` return `capture_unsupported`. Pass `--headless --gpu` to run Kiln's offscreen EGL/CGL `HeadlessDriver` for full Studio PNG captures, or use Dolly's `snapshot` (`png_path`) / `render` for pure 3D frames. If the GPU driver can't start (no EGL/CGL display), the server logs it once to stderr and keeps going on the CPU driver: semantic `kiln_*` calls work, and PNG calls return `capture_unsupported` with `"reason":"gpu_init_failed:<error>"`. If the driver never started, it doesn't retry for the rest of the session. If it ran earlier and a later restart fails (for example after `render` released it), only that call falls back and the next call retries.
- **Auto-scroll and atomic batch rollback.** Valid controls scrolled outside the inspector's visible clip rect (such as `film.bloom_intensity` at `1440×810`) are scrolled into view right before the `kiln_act` step that targets them, so you don't get `target_clipped` for a control that is merely scrolled out. After a successful call the inspector stays scrolled where it ended. The response has exactly the shape Kiln's `act` returns, batches included: `changes`, `hit_pos` (from the last step that had one), `steps_executed`, `settled`, and, on failure, Kiln's raw `error` string plus `failed_step`. If any step in a multi-step `kiln_act` batch genuinely fails, Dolly rolls back the entire batch's stage changes, undo checkpoint (your redo history survives), and inspector scroll position. Studio mode, the loupe, and keyboard focus changed by earlier steps stay as they are. On `ok:false`, `changes` and `snapshot` describe the UI before that rollback, so take a fresh `kiln_snapshot` rather than applying them. A single auto-scrolled step reports `changes` after its scroll; a batch reports them from before step 0's scroll, so it can include `visible` flips.
- **Check for JSON-RPC errors before reading the tool result.** Kiln validates `kiln_*` arguments before dispatch. For example, `"delta": null` in `kiln_act` returns `{"code":-32602,"message":"Invalid tool arguments"}` in the top-level `error` field and leaves the stage unchanged in both live and headless modes. Studio refusals appear in the tool result, with a `reason` such as `user_dragging` or `inspect_mode`.
- **`studio_unresponsive`.** When live Studio doesn't answer on its socket in time, every tool returns `{"ok":false,"error":"studio_unresponsive","reason":"<socket error>","hint":"..."}`. Studio may be busy with a large synchronous snapshot, stalled, or suspended by the OS. Bring the window forward and retry, or close Studio and use `--headless` (headless edits are refused while Studio is open).
- **Headless loupe aspect.** Headless `loupe` telemetry measures `uv` in the film's `meta.resolution` aspect, and headless `kiln_act set_loupe` with `virtual_px` aims in that same aspect, while the headless `stage.loupe` node is laid out in Studio's 16:9 picture. For a non-16:9 film the two can disagree headlessly; trust the telemetry (its `virtual_px` is the UI pixel actually sampled). Live Studio uses its picture aspect for both.
- **Target UI landmarks in `virtual_px` to stay framing-independent.** Both `click_to_focus` and `set_loupe` accept `virtual_px` (`[x, y]` in `surface.virtual_resolution` pixel coordinates) in addition to viewport `uv`, removing probe-render guesswork as the camera moves.
- **Keyframes win over base values.** If the shot has lens keyframes, `set_param` on `lens.aperture_fstop`, `lens.focus_distance_m`, or `lens.focal_length_mm` updates the base value and returns `"warning": "overridden_by_keyframes"` while the keyframes keep overriding it. Pass `"apply_to_keyframes": true` to clear the conflicting overrides (`click_to_focus` does this by default).
- **Calibrate camera rides from data.** The audio report (`render` with `mode: "bounce"` or `"sound"`) includes percentiles for `camera.speed`, `camera.distance_m` and the other telemetry signals. Use them to set a ride's input range instead of guessing.
- **Look at what you render.** Telemetry tells you the focus distance and coverage, but only the PNG tells you whether the shot reads. Open the stills and sound sheets.

The full `stage.json` format is in [`schemas/stage.v0.2.schema.json`](../schemas/stage.v0.2.schema.json), and the tool schemas are the `SCHEMA_*` JSON strings at the top of [`src/agent/domain.zig`](../src/agent/domain.zig).
