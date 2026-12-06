# Driving Dolly from an agent (MCP)

`dolly mcp <dir>` starts a stdio [MCP](https://modelcontextprotocol.io) server for one project. An agent can inspect the shot, change it, render stills or a full film, and check the delivered file without anyone watching or listening. Every change it makes is saved to `stage.json`, so you can open the same project in `dolly open` and keep going by hand.

The server speaks JSON-RPC 2.0, one message per line, MCP protocol version `2024-11-05`. It needs a headless GPU context (EGL on Linux, CGL on macOS) for visual tools, with no display or audio device required.

## Hook it up

Build Dolly first (`zig build -Doptimize=ReleaseFast`) and use absolute paths below.

**Claude Code**

```bash
claude mcp add dolly -- /path/to/dolly/zig-out/bin/dolly mcp /path/to/my-stage
```

Add `-s project` to write it to a shared `.mcp.json` instead of your user config.

**Any client that takes an `mcpServers` JSON block** (`.mcp.json`, Cursor, and others):

```json
{
  "mcpServers": {
    "dolly": {
      "command": "/path/to/dolly/zig-out/bin/dolly",
      "args": ["mcp", "/path/to/my-stage"]
    }
  }
}
```

**Codex** (`~/.codex/config.toml`):

```toml
[mcp_servers.dolly]
command = "/path/to/dolly/zig-out/bin/dolly"
args = ["mcp", "/path/to/my-stage"]
```

On Linux without a GPU, add `LIBGL_ALWAYS_SOFTWARE=1` and `EGL_PLATFORM=surfaceless` to the server's environment (`-e` in `claude mcp add`, an `env` object/table in the configs above).

## The loop

The server's own instructions say the same thing: look first, then direct, then render and verify.

1. **Look.** `get_stage` returns the full `stage.json` plus every settable parameter with its range and current value. `snapshot` returns camera and framing telemetry, and with `png_path` it also renders a still you can open.
2. **Direct.** `seek` to a moment, then `act` to change it: set a parameter, click-to-focus on part of the UI, add keyframes or cues, apply a preset, or adjust the mix.
3. **Check the frame.** `snapshot` again with a `png_path` and actually look at the image. Use `mode: "passes"` to see Depth/CoC/DoF/Bloom separately, or `mode: "stage"` for the 3D overview.
4. **Render and verify.** `render` a still or the full film. Video renders from MCP run the cue verifier automatically (pass `verify_cues: false` to skip it), and you can call `verify_cues` on any file yourself.

## Tools

| Tool | Use it to | Key arguments |
| :--- | :--- | :--- |
| `get_stage` | Read the whole project and the parameter catalog | none |
| `snapshot` | Read telemetry at the playhead, optionally render a PNG | `png_path`, `mode` (`film`/`stage`/`passes`/`sound`), `width`, `height`, `dof_taps` |
| `act` | Change the stage (saved to `stage.json`) | `action` plus the arguments for it, below |
| `seek` | Move the playhead | one of `t_sec`, `frame`, `state_id`, `keyframe_id`, `cue_id` |
| `render` | Still, sound sheet, audio bounce or full video | `out_path` (required), `mode` (`film`/`stage`/`passes`/`sound`/`bounce`), `still_sec` or `frame`, `width`, `height`, `dof_taps`, `codec` (`h264`/`prores4444`), `transparent`, `stems`, `verify_cues` |
| `verify_cues` | Check a delivered MP4/MOV against the stage's cues and loudness targets | `media_path` (required), `report_path` |

With a visual mode, `render` makes a still PNG when you pass `still_sec` or `frame`, and the full film (`.mp4` or `.mov`) when you pass neither.

### `act` actions

| `action` | Arguments | Notes |
| :--- | :--- | :--- |
| `set_param` | `param`, `value`, `apply_to_keyframes` | `param` is a dotted name from `get_stage`, such as `lens.aperture_fstop` or `film.bloom_intensity` |
| `click_to_focus` | `uv` (`[u, v]` in 0..1), `apply_to_keyframes` | Raycasts onto the UI plane and sets the focus distance |
| `apply_preset` | `preset` | `macro_reveal`, `cinematic_orbit`, `focus_rack`, `hero_tilt` |
| `upsert_keyframe` | `id`, `t_sec`, `position`, `target`, `roll_deg`, `fov_deg`, `aperture_fstop`, `focus_distance_m`, `easing` | `easing`: `linear`, `ease_in_out`, `cubic_out`, `expo_out`, `spring` |
| `upsert_cue` | `id`, `t_sec`, `kind`, `label`, `tol_ms`, `state_id`, `stem_id` | `kind` defaults to `state_cut`; others include `camera_hit`, `audio_beat`, `marker` |
| `set_meta` | `duration_sec`, `fps` | `fps` must be 24, 30 or 60 |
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

- **Paths are relative to the server's working directory**, not the project folder. Pass absolute paths for `png_path`, `out_path` and `report_path`.
- **Keyframes win over base values.** If the shot has lens keyframes, `set_param` on `lens.aperture_fstop` or `lens.focus_distance_m` changes the base value but the keyframes keep overriding it. Pass `"apply_to_keyframes": true` to clear the conflicting overrides. `click_to_focus` does this by default.
- **Calibrate camera rides from data.** The audio report (`render` with `mode: "bounce"` or `"sound"`) includes percentiles for `camera.speed`, `camera.distance_m` and the other telemetry signals. Use them to set a ride's input range instead of guessing.
- **Look at what you render.** Telemetry tells you the focus distance and coverage, but only the PNG tells you whether the shot reads. Open the stills and sound sheets.

The full `stage.json` format is in [`schemas/stage.v0.2.schema.json`](../schemas/stage.v0.2.schema.json), and the tool schemas are the JSON strings at the top of [`src/mcp/server.zig`](../src/mcp/server.zig).
