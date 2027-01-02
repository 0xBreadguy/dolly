//! Shared Dolly domain operations for `get_stage`, `snapshot` telemetry, `act`, and `seek`.
//!
//! Used by BOTH:
//! - Live Studio (`LiveStudioHost` in `src/agent/bridge.zig`) mutating Studio's authoritative
//!   `StageSession` + `DollyViewport` in-process with provenance-tagged coalesced undo.
//! - Headless `dolly mcp` (`src/mcp/server.zig`) when no Studio window is open or `--headless` is set.
const std = @import("std");
const stage_mod = @import("../project/stage.zig");
const timeline_mod = @import("../project/timeline.zig");
const watcher_mod = @import("../project/watcher.zig");
const edit_mod = @import("../project/edit.zig");
const audio_mod = @import("../audio/modulation.zig");
const pipe_mod = @import("../renderer/pipeline.zig");
const gizmos_mod = @import("../renderer/gizmos.zig");
const video_source = @import("../renderer/video_source.zig");
const vp_bridge = @import("../studio/viewport_bridge.zig");

pub const MCP_INSTRUCTIONS =
    "Call get_stage or snapshot first to inspect the 3D stage and optics. " ++
    "Use seek and act (set_param, click_to_focus with uv or virtual_px, set_loupe, edit objects, states, keyframes, looks and cues, apply_preset) to direct the shot. " ++
    "Call render for cut_sheet, 4K/1080p stills or video (which automatically runs FFmpeg cue verification). " ++
    "Built-in kiln_* tools (kiln_snapshot, kiln_act, kiln_seek, kiln_resize, kiln_export_frame) inspect and drive the live Studio UI semantic tree.";

pub const SCHEMA_GET_STAGE = "{\"type\":\"object\",\"properties\":{}}";
pub const SCHEMA_SNAPSHOT =
    "{\"type\":\"object\",\"properties\":{" ++
    "\"png_path\":{\"type\":\"string\",\"description\":\"Optional output path to render a still PNG of the current frame or sound sheet.\"}," ++
    "\"mode\":{\"type\":\"string\",\"enum\":[\"film\",\"stage\",\"passes\",\"sound\"]}," ++
    "\"width\":{\"type\":\"integer\",\"minimum\":160,\"maximum\":3840}," ++
    "\"height\":{\"type\":\"integer\",\"minimum\":90,\"maximum\":2160}," ++
    "\"dof_taps\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":256}}}";
pub const SCHEMA_ACT =
    "{\"type\":\"object\",\"required\":[\"action\"],\"properties\":{" ++
    "\"action\":{\"type\":\"string\",\"enum\":[\"set_param\",\"click_to_focus\",\"set_loupe\",\"apply_preset\",\"set_mode\",\"orbit_stage\",\"upsert_keyframe\",\"upsert_cue\",\"upsert_object\",\"delete_object\",\"upsert_object_keyframe\",\"delete_object_keyframe\",\"upsert_state\",\"delete_state\",\"delete_keyframe\",\"delete_cue\",\"upsert_look\",\"delete_look\",\"set_meta\",\"set_stem_param\",\"set_audio_master\"]}," ++
    "\"param\":{\"type\":\"string\",\"description\":\"Dotted parameter name (see get_stage).\"}," ++
    "\"value\":{\"description\":\"Numeric, boolean, string, or null value for set_param / set_stem_param.\"}," ++
    "\"apply_to_keyframes\":{\"type\":\"boolean\",\"description\":\"When true (default for click_to_focus), clears conflicting keyframe overrides (and overrides the value on keyframes whose look sets it) so the change takes immediate effect.\"}," ++
    "\"enabled\":{\"type\":\"boolean\",\"description\":\"Enable or disable the 6x Glass Witness optical subpixel loupe for set_loupe.\"}," ++
    "\"uv\":{\"type\":\"array\",\"items\":{\"type\":\"number\"},\"minItems\":2,\"maxItems\":2,\"description\":\"Viewport-normalized [u, v] in [0..1] for click_to_focus or set_loupe.\"}," ++
    "\"virtual_px\":{\"type\":\"array\",\"items\":{\"type\":\"number\"},\"minItems\":2,\"maxItems\":2,\"description\":\"UI-plane pixel coordinates [x, y] in surface.virtual_resolution space for click_to_focus or set_loupe (camera-framing independent).\"}," ++
    "\"preset\":{\"type\":\"string\",\"enum\":[\"macro_reveal\",\"cinematic_orbit\",\"focus_rack\",\"hero_tilt\"]}," ++
    "\"mode\":{\"type\":\"string\",\"enum\":[\"film\",\"stage\",\"passes\"]}," ++
    "\"yaw_deg\":{\"type\":\"number\"}," ++
    "\"pitch_deg\":{\"type\":\"number\"}," ++
    "\"distance\":{\"type\":\"number\"}," ++
    "\"id\":{\"type\":\"string\"}," ++
    "\"label\":{\"type\":\"string\"}," ++
    "\"object_id\":{\"type\":\"string\",\"description\":\"Object for pose keys or states. Omit for root states.\"}," ++
    "\"state_source\":{\"type\":\"string\",\"description\":\"Required on object creation. Sets the source of its single state.\"}," ++
    "\"source\":{\"type\":\"string\"}," ++
    "\"rotation_deg\":{\"type\":\"array\",\"items\":{\"type\":\"number\"},\"minItems\":3,\"maxItems\":3}," ++
    "\"plane_width_m\":{\"type\":\"number\"}," ++
    "\"corner_radius_px\":{\"type\":\"number\"}," ++
    "\"bezel_mm\":{\"type\":\"number\"}," ++
    "\"thickness_mm\":{\"type\":[\"number\",\"null\"],\"minimum\":0,\"maximum\":50,\"description\":\"upsert_object: slab thickness. Pass null to use stage.thickness_mm.\"}," ++
    "\"glass_depth_mm\":{\"type\":[\"number\",\"null\"],\"minimum\":0,\"maximum\":15,\"description\":\"upsert_object: cover-glass depth. Pass null to use stage.glass_depth_mm.\"}," ++
    "\"alpha_mode\":{\"enum\":[\"opaque\",\"texture_alpha\",null]}," ++
    "\"mask\":{\"type\":[\"string\",\"null\"]}," ++
    "\"uv_rect\":{\"type\":[\"array\",\"null\"],\"items\":{\"type\":\"number\"},\"minItems\":4,\"maxItems\":4}," ++
    "\"opacity\":{\"type\":[\"number\",\"null\"],\"minimum\":0,\"maximum\":1}," ++
    "\"space\":{\"enum\":[\"world\",\"screen\"]}," ++
    "\"in_sec\":{\"type\":[\"number\",\"null\"],\"minimum\":0}," ++
    "\"rate\":{\"type\":[\"number\",\"null\"],\"exclusiveMinimum\":0,\"maximum\":16}," ++
    "\"transition_type\":{\"enum\":[\"cut\",\"crossfade\"]}," ++
    "\"transition_duration_sec\":{\"type\":\"number\",\"minimum\":0}," ++
    "\"look\":{\"type\":[\"string\",\"null\"],\"description\":\"Keyframe look id. Pass null to clear.\"}," ++
    "\"focus_object\":{\"type\":[\"string\",\"null\"],\"description\":\"World object id. Pass null to clear.\"}," ++
    "\"force\":{\"type\":\"boolean\",\"description\":\"Clear keyframe references when deleting a look.\"}," ++
    "\"stem_id\":{\"type\":\"string\"}," ++
    "\"t_sec\":{\"type\":\"number\",\"minimum\":0}," ++
    "\"easing\":{\"type\":\"string\",\"enum\":[\"linear\",\"ease_in_out\",\"cubic_out\",\"expo_out\",\"spring\",\"hold\"]}," ++
    "\"position\":{\"type\":\"array\",\"items\":{\"type\":\"number\"},\"minItems\":3,\"maxItems\":3}," ++
    "\"target\":{\"type\":\"array\",\"items\":{\"type\":\"number\"},\"minItems\":3,\"maxItems\":3}," ++
    "\"roll_deg\":{\"type\":\"number\"}," ++
    "\"fov_deg\":{\"type\":\"number\"}," ++
    "\"arc\":{\"type\":[\"boolean\",\"null\"],\"description\":\"upsert_keyframe: orbit around the target into this keyframe instead of moving in a straight line.\"}," ++
    "\"through\":{\"type\":[\"boolean\",\"null\"],\"description\":\"Carry camera speed through this keyframe between moving, non-orbit segments.\"}," ++
    "\"focus_window\":{\"type\":[\"array\",\"null\"],\"items\":{\"type\":\"number\",\"minimum\":0,\"maximum\":1},\"minItems\":2,\"maxItems\":2,\"description\":\"Focus pull interval [start, end] on the segment arriving at this keyframe.\"}," ++
    "\"aperture_fstop\":{\"type\":\"number\"}," ++
    "\"focus_distance_m\":{\"type\":\"number\"}," ++
    "\"focus_point_uv\":{\"type\":\"array\",\"items\":{\"type\":\"number\"},\"minItems\":2,\"maxItems\":2,\"description\":\"Optional UI-plane focus UV [u, v] in [0..1] for upsert_keyframe.\"}," ++
    "\"exposure_ev\":{\"type\":[\"number\",\"null\"],\"description\":\"Film exposure for keyframes and looks (-4..4). On upsert_object and upsert_object_keyframe, the panel's own brightness in stops (-8..8); null clears it.\"}," ++
    "\"light_pool_intensity\":{\"type\":\"number\"}," ++
    "\"light_pool_pos\":{\"type\":\"array\",\"items\":{\"type\":\"number\"},\"minItems\":3,\"maxItems\":3}," ++
    "\"light_pool_color\":{\"type\":[\"array\",\"null\"],\"items\":{\"type\":\"number\",\"minimum\":0},\"minItems\":3,\"maxItems\":3}," ++
    "\"light_pool_spread\":{\"type\":[\"array\",\"null\"],\"items\":{\"type\":\"number\",\"exclusiveMinimum\":0},\"minItems\":2,\"maxItems\":2}," ++
    "\"background_color\":{\"type\":\"array\",\"items\":{\"type\":\"number\"},\"minItems\":3,\"maxItems\":3}," ++
    "\"cyclorama_inner\":{\"type\":\"array\",\"items\":{\"type\":\"number\"},\"minItems\":3,\"maxItems\":3}," ++
    "\"cyclorama_outer\":{\"type\":\"array\",\"items\":{\"type\":\"number\"},\"minItems\":3,\"maxItems\":3}," ++
    "\"bloom_intensity\":{\"type\":\"number\"}," ++
    "\"subpixel_strength\":{\"type\":\"number\"}," ++
    "\"glass_reflectivity\":{\"type\":\"number\"}," ++
    "\"chromatic_aberration\":{\"type\":\"number\"}," ++
    "\"axial_ca\":{\"type\":\"number\"}," ++
    "\"kind\":{\"type\":\"string\"}," ++
    "\"tol_ms\":{\"type\":\"number\"}," ++
    "\"state_id\":{\"type\":\"string\"}," ++
    "\"duration_sec\":{\"type\":\"number\"}," ++
    "\"fps\":{\"type\":\"integer\",\"enum\":[24,30,60]}," ++
    "\"normalize\":{\"type\":\"boolean\"}," ++
    "\"target_lufs\":{\"type\":\"number\"}," ++
    "\"gain_db\":{\"type\":\"number\"}," ++
    "\"ceiling_dbtp\":{\"type\":\"number\"}," ++
    "\"highpass_hz\":{\"type\":\"number\"}," ++
    "\"fade_out_sec\":{\"type\":\"number\"}}}";
pub const SCHEMA_SEEK =
    "{\"type\":\"object\",\"properties\":{" ++
    "\"t_sec\":{\"type\":\"number\",\"minimum\":0}," ++
    "\"frame\":{\"type\":\"integer\",\"minimum\":0}," ++
    "\"state_id\":{\"type\":\"string\"}," ++
    "\"keyframe_id\":{\"type\":\"string\"}," ++
    "\"cue_id\":{\"type\":\"string\"}}}";
pub const SCHEMA_RENDER =
    "{\"type\":\"object\",\"required\":[\"out_path\"],\"properties\":{" ++
    "\"out_path\":{\"type\":\"string\"}," ++
    "\"width\":{\"type\":\"integer\",\"minimum\":64,\"maximum\":7680}," ++
    "\"height\":{\"type\":\"integer\",\"minimum\":64,\"maximum\":4320}," ++
    "\"mode\":{\"type\":\"string\",\"enum\":[\"film\",\"stage\",\"passes\",\"sound\",\"bounce\",\"cut_sheet\"]}," ++
    "\"max_tiles\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":64}," ++
    "\"report_path\":{\"type\":\"string\",\"description\":\"Optional cut sheet JSON. Width and height set tile size (default 480x270).\"}," ++
    "\"still_sec\":{\"type\":\"number\",\"minimum\":0}," ++
    "\"frame\":{\"type\":\"integer\",\"minimum\":0}," ++
    "\"frame_start\":{\"type\":\"integer\",\"minimum\":0,\"description\":\"Optional inclusive start frame for a sub-range video render (half-open [frame_start, frame_end)).\"}," ++
    "\"frame_end\":{\"type\":\"integer\",\"minimum\":1,\"description\":\"Optional exclusive end frame for a sub-range video render (defaults to stage total frames).\"}," ++
    "\"dof_taps\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":256}," ++
    "\"codec\":{\"type\":\"string\",\"enum\":[\"h264\",\"hevc10\",\"prores4444\"]}," ++
    "\"transparent\":{\"type\":\"boolean\"}," ++
    "\"stems\":{\"type\":\"boolean\"}," ++
    "\"verify_cues\":{\"type\":\"boolean\"}}}";
pub const SCHEMA_VERIFY_CUES =
    "{\"type\":\"object\",\"required\":[\"media_path\"],\"properties\":{" ++
    "\"media_path\":{\"type\":\"string\"}," ++
    "\"report_path\":{\"type\":\"string\",\"description\":\"Optional path to write verify-cues.json.\"}}}";

pub const ParamSpec = struct {
    name: []const u8,
    kind: []const u8,
    min: ?f32 = null,
    max: ?f32 = null,
};

pub const PARAM_SPECS = [_]ParamSpec{
    .{ .name = "lens.focal_length_mm", .kind = "number", .min = 18.0, .max = 200.0 },
    .{ .name = "lens.aperture_fstop", .kind = "number", .min = 0.95, .max = 22.0 },
    .{ .name = "lens.focus_distance_m", .kind = "number", .min = 0.05, .max = 50.0 },
    .{ .name = "lens.focus_object", .kind = "string|null" },
    .{ .name = "lens.focus_interp", .kind = "enum(meters|diopter)" },
    .{ .name = "lens.handheld_amount", .kind = "number", .min = 0.0, .max = 1.0 },
    .{ .name = "lens.handheld_freq_hz", .kind = "number", .min = 0.1, .max = 4.0 },
    .{ .name = "lens.tilt_align_object", .kind = "number", .min = 0.0, .max = 1.0 },
    .{ .name = "lens.bokeh_anamorphic", .kind = "number", .min = 0.5, .max = 2.0 },
    .{ .name = "lens.iris_blades", .kind = "enum(0|5|6|7|8|9)" },
    .{ .name = "lens.iris_rotation_deg", .kind = "number", .min = -180.0, .max = 180.0 },
    .{ .name = "lens.cats_eye", .kind = "number", .min = 0.0, .max = 1.0 },
    .{ .name = "lens.max_coc_px", .kind = "number", .min = 0.0, .max = 96.0 },
    .{ .name = "lens.overscan_px", .kind = "number|auto", .min = 0.0, .max = 96.0 },
    .{ .name = "surface.subpixel_layout", .kind = "enum(none|rgb_stripe|bgr_stripe|oled_stripe)" },
    .{ .name = "surface.subpixel_strength", .kind = "number", .min = 0.0, .max = 1.0 },
    .{ .name = "surface.subpixel_peak", .kind = "number", .min = 1.05, .max = 6.0 },
    .{ .name = "surface.pixel_gap", .kind = "number", .min = 0.0, .max = 0.45 },
    .{ .name = "surface.glass_reflectivity", .kind = "number", .min = 0.0, .max = 1.0 },
    .{ .name = "surface.glass_roughness", .kind = "number", .min = 0.02, .max = 1.0 },
    .{ .name = "surface.light_pool_intensity", .kind = "number", .min = 0.0, .max = 4.0 },
    .{ .name = "surface.light_pool_roll_deg", .kind = "number", .min = -180.0, .max = 180.0 },
    .{ .name = "film.bloom_intensity", .kind = "number", .min = 0.0, .max = 2.0 },
    .{ .name = "film.bloom_threshold", .kind = "number", .min = 0.0, .max = 4.0 },
    .{ .name = "film.bloom_scale_mode", .kind = "enum(texel|physical)" },
    .{ .name = "film.exposure_ev", .kind = "number", .min = -4.0, .max = 4.0 },
    .{ .name = "film.highlight_shoulder", .kind = "number", .min = 0.5, .max = 1.0 },
    .{ .name = "film.shoulder_mode", .kind = "enum(channel|hue_preserving)" },
    .{ .name = "film.hdr_transfer", .kind = "enum(sdr|pq|hlg)" },
    .{ .name = "film.hdr_paper_white_nits", .kind = "number", .min = 80.0, .max = 400.0 },
    .{ .name = "film.vignette", .kind = "number", .min = 0.0, .max = 1.0 },
    .{ .name = "film.grain_amount", .kind = "number", .min = 0.0, .max = 0.25 },
    .{ .name = "film.chromatic_aberration", .kind = "number", .min = 0.0, .max = 1.0 },
    .{ .name = "film.axial_ca", .kind = "number", .min = 0.0, .max = 0.3 },
    .{ .name = "film.shutter_angle_deg", .kind = "number", .min = 0.0, .max = 360.0 },
    .{ .name = "film.shutter_samples", .kind = "number", .min = 1.0, .max = 16.0 },
    .{ .name = "film.lut_path", .kind = "string|null" },
    .{ .name = "film.lut_strength", .kind = "number", .min = 0.0, .max = 1.0 },
    .{ .name = "stage.background_mode", .kind = "enum(void|cyclorama|transparent)" },
    .{ .name = "stage.bezel_mm", .kind = "number", .min = 0.0, .max = 50.0 },
    .{ .name = "stage.corner_radius_px", .kind = "number", .min = 0.0, .max = 256.0 },
    .{ .name = "stage.cast_shadows", .kind = "boolean" },
    .{ .name = "stage.screen_bounce", .kind = "number", .min = 0.0, .max = 2.0 },
    .{ .name = "stage.thickness_mm", .kind = "number", .min = 0.0, .max = 50.0 },
    .{ .name = "stage.glass_depth_mm", .kind = "number", .min = 0.0, .max = 15.0 },
};

pub const LoupeState = struct {
    enabled: bool = false,
    uv: [2]f32 = .{ 0.5, 0.5 },
    /// Aspect (w/h) of the viewport `uv` is measured in. Live Studio passes its picture aspect
    /// (`vp.last_vp_aspect`) so loupe aim, the `virtual_px` reticle and `loupe` telemetry agree
    /// with Studio's `stage.loupe` node; null (headless) means the film aspect (`meta.resolution`).
    /// Session-only, never persisted.
    view_aspect: ?f32 = null,

    fn viewAspect(self: LoupeState, s: *const stage_mod.Stage) f32 {
        return self.view_aspect orelse vp_bridge.filmAspect(s);
    }
};

pub const LoupeTelemetry = struct {
    enabled: bool,
    uv: [2]f32,
    virtual_px: [2]f32,
    subpixel_vis: f32,
    coc_px: f32,
    depth_m: f32,
    hit_plane: bool,
};

pub const ActWarning = struct {
    code: []const u8,
    detail: []const u8,
    keyframe_id: ?[]const u8 = null,
    /// Static machine-readable sub-codes, written as the additive `warnings` array (`set_meta`).
    items: [4][]const u8 = undefined,
    items_len: u8 = 0,
};

pub const ActResult = struct {
    mutated_stage: bool = false,
    focus_uv: ?[2]f32 = null,
    focus_distance_m: ?f32 = null,
    warning: ?ActWarning = null,
};

pub fn writeGetStageJson(session: *const watcher_mod.StageSession, writer: *std.Io.Writer) !void {
    try writer.writeAll("{\"ok\":true,\"stage\":");
    try std.json.Stringify.value(session.current, .{ .emit_null_optional_fields = false }, writer);
    try writer.writeAll(",\"parameters\":");
    try std.json.Stringify.value(&PARAM_SPECS, .{ .emit_null_optional_fields = false }, writer);
    try writer.writeByte('}');
}

pub fn evalAt(session: *const watcher_mod.StageSession, playhead_sec: f64) timeline_mod.EvaluatedFrame {
    return evalWithMedia(session, playhead_sec, null);
}

pub fn evalWithMedia(session: *const watcher_mod.StageSession, playhead_sec: f64, media: ?*const video_source.SceneMediaSet) timeline_mod.EvaluatedFrame {
    const s = &session.current;
    const fidx: u64 = @intFromFloat(@round(playhead_sec * @as(f64, @floatFromInt(s.meta.fps))));
    if (media) |m| return timeline_mod.evaluateWithAspects(s, playhead_sec, fidx, m.planeAspect(), m.object_aspects);

    // With no GPU, StageSession knows the first source. Probe at most the two
    // endpoints of this focus rack, even on a long timeline of video clips.
    const objs = s.objects orelse &.{};
    var aspects: [stage_mod.MAX_OBJECTS]f32 = @splat(session.plane_aspect);
    var target: ?usize = null;
    for (objs, 0..) |*obj, i| {
        if (obj.effectiveSpace() == .world) {
            target = i;
            break;
        }
    }
    if (s.lens.focus_object) |id| target = s.findObjectIndex(id);
    var incoming: ?usize = null;
    for (s.keyframes, 0..) |kf, i| {
        const ov = kf.overrides orelse stage_mod.KeyframeOverrides{};
        if (i > 0 and kf.t_sec > playhead_sec) {
            if (ov.focus_object) |id| incoming = s.findObjectIndex(id);
            break;
        }
        if (ov.focus_object) |id| target = s.findObjectIndex(id);
    }
    for (objs, 0..) |obj, idx| {
        if (idx == 0 or (idx != target and idx != incoming) or obj.states.len == 0) continue;
        const src = obj.states[0].source;
        const full = std.Io.Dir.path.join(session.allocator, &.{ session.project_dir, src }) catch continue;
        defer session.allocator.free(full);
        const aspect = if (video_source.isVideoPath(src)) video_source.probeVideoAspect(session.allocator, full) else timeline_mod.readPngAspect(full);
        aspects[idx] = aspect orelse continue;
    }
    return timeline_mod.evaluateWithAspects(s, playhead_sec, fidx, session.plane_aspect, aspects[0..objs.len]);
}

/// `set_param` names that a keyframe's `overrides` or its named look can also set, as
/// `{ stage section, field }`. The field has the same name in both places.
const LOOK_PARAMS = .{
    .{ "lens", "aperture_fstop" },
    .{ "film", "exposure_ev" },
    .{ "surface", "light_pool_intensity" },
    .{ "film", "bloom_intensity" },
    .{ "surface", "subpixel_strength" },
    .{ "surface", "glass_reflectivity" },
    .{ "film", "chromatic_aberration" },
    .{ "film", "axial_ca" },
};

/// An override equal to the base value hides nothing.
fn differs(override: ?f32, base: f32) bool {
    return if (override) |v| v != base else false;
}

pub fn findShadowingKeyframe(s: *const stage_mod.Stage) ?[]const u8 {
    for (s.keyframes) |*kf| {
        const ov = s.effectiveOverrides(kf);
        if (differs(ov.aperture_fstop, s.lens.aperture_fstop) or ov.focus_distance_m != null or ov.focus_object != null or ov.focus_point_uv != null) {
            return kf.id;
        }
    }
    return null;
}

/// First keyframe that hides the base value of `param`, through its own overrides or its named look.
pub fn findOverridingKeyframeForParam(s: *const stage_mod.Stage, param: []const u8) ?[]const u8 {
    const is_target = std.mem.eql(u8, param, "lens.focus_object");
    const is_foc = std.mem.eql(u8, param, "lens.focus_distance_m");
    const is_fl = std.mem.eql(u8, param, "lens.focal_length_mm");
    for (s.keyframes) |*kf| {
        const ov = s.effectiveOverrides(kf);
        if (is_fl and kf.camera.fov_deg != null) return kf.id;
        if ((is_foc or is_target) and (ov.focus_distance_m != null or ov.focus_object != null)) return kf.id;
        if (is_foc and ov.focus_point_uv != null) return kf.id;
        inline for (LOOK_PARAMS) |p| {
            if (std.mem.eql(u8, param, p[0] ++ "." ++ p[1]) and
                differs(@field(ov, p[1]), @field(@field(s, p[0]), p[1]))) return kf.id;
        }
    }
    return null;
}

pub fn writeTelemetryJson(
    session: *const watcher_mod.StageSession,
    playhead_sec: f64,
    mode: pipe_mod.RenderMode,
    png_path: ?[]const u8,
    render_ms: f64,
    writer: *std.Io.Writer,
) !void {
    return writeTelemetryJsonFull(session, playhead_sec, mode, .{}, png_path, render_ms, null, writer);
}

pub fn writeTelemetryJsonWithWarning(
    session: *const watcher_mod.StageSession,
    playhead_sec: f64,
    mode: pipe_mod.RenderMode,
    png_path: ?[]const u8,
    render_ms: f64,
    warning: ?ActWarning,
    writer: *std.Io.Writer,
) !void {
    return writeTelemetryJsonFull(session, playhead_sec, mode, .{}, png_path, render_ms, warning, writer);
}

pub fn writeTelemetryJsonFull(
    session: *const watcher_mod.StageSession,
    playhead_sec: f64,
    mode: pipe_mod.RenderMode,
    loupe: LoupeState,
    png_path: ?[]const u8,
    render_ms: f64,
    warning: ?ActWarning,
    writer: *std.Io.Writer,
) !void {
    return writeTelemetryWithMedia(session, playhead_sec, mode, loupe, png_path, render_ms, warning, null, writer);
}

pub fn writeTelemetryWithMedia(
    session: *const watcher_mod.StageSession,
    playhead_sec: f64,
    mode: pipe_mod.RenderMode,
    loupe: LoupeState,
    png_path: ?[]const u8,
    render_ms: f64,
    warning: ?ActWarning,
    media: ?*const video_source.SceneMediaSet,
    writer: *std.Io.Writer,
) !void {
    const s = &session.current;
    const eval = evalWithMedia(session, playhead_sec, media);
    var tel = timeline_mod.telemetry(s, eval.time_sec, session.plane_aspect);
    tel.focus_distance_m = eval.focus_distance_m;
    const fr = vp_bridge.computeFraming(s, &eval, session.plane_aspect);
    const loupe_tel: ?LoupeTelemetry = if (loupe.enabled) blk: {
        const pr = vp_bridge.probeAtUv(s, &eval, session.plane_aspect, loupe.viewAspect(s), loupe.uv);
        break :blk .{
            .enabled = true,
            .uv = pr.uv,
            .virtual_px = pr.virtual_px,
            .subpixel_vis = pr.subpixel_vis,
            .coc_px = pr.coc_px,
            .depth_m = pr.depth_m,
            .hit_plane = pr.hit_plane,
        };
    } else null;
    const primary_states = s.primaryStates();
    const state_id = if (eval.curr_state_idx < primary_states.len) primary_states[eval.curr_state_idx].id else "";
    const stem_count: usize = if (s.audio) |a| (if (a.stems) |st| st.len else if (a.path != null) 1 else 0) else 0;

    var warn_items: [4][]const u8 = undefined;
    var warn_len: usize = 0;
    if (warning) |w| {
        warn_len = w.items_len;
        @memcpy(warn_items[0..warn_len], w.items[0..warn_len]);
    }

    const SnapshotPayload = struct {
        ok: bool = true,
        warning: ?[]const u8 = null,
        warning_detail: ?[]const u8 = null,
        warnings: ?[]const []const u8 = null,
        overridden_by_keyframe: ?[]const u8 = null,
        project: []const u8,
        mode: []const u8,
        playhead_sec: f64,
        frame_index: u64,
        fps: u32,
        duration_sec: f64,
        active_state_id: []const u8,
        transition_mix: f32,
        camera: struct {
            position: [3]f32,
            target: [3]f32,
            roll_deg: f32,
            focal_length_mm: f32,
        },
        telemetry: timeline_mod.Telemetry,
        optics: struct {
            aperture_fstop: f32,
            focus_distance_m: f32,
            focus_point_uv: ?[2]f32,
            max_coc_px: f32,
            overscan_px: ?stage_mod.OverscanSpec = null,
            center_coc_px: f32,
            subpixel_layout: []const u8,
            subpixel_visibility: f32,
            subpixel_peak: f32,
            shadowed_by_keyframe: ?[]const u8 = null,
        },
        loupe: ?LoupeTelemetry = null,
        framing: vp_bridge.FramingStats,
        png_path: ?[]const u8 = null,
        render_ms: ?f64 = null,
        counts: struct {
            states: usize,
            keyframes: usize,
            cues: usize,
            stems: usize,
        },
    };

    const body = SnapshotPayload{
        .warning = if (warning) |w| w.code else null,
        .warning_detail = if (warning) |w| w.detail else null,
        .warnings = if (warn_len > 0) warn_items[0..warn_len] else null,
        .overridden_by_keyframe = if (warning) |w| w.keyframe_id else null,
        .project = s.meta.name,
        .mode = @tagName(mode),
        .playhead_sec = eval.time_sec,
        .frame_index = eval.frame_index,
        .fps = s.meta.fps,
        .duration_sec = s.meta.duration_sec,
        .active_state_id = state_id,
        .transition_mix = eval.transition_mix,
        .camera = .{
            .position = eval.camera_pos,
            .target = eval.camera_target,
            .roll_deg = eval.roll_deg,
            .focal_length_mm = eval.focal_length_mm,
        },
        .telemetry = tel,
        .optics = .{
            .aperture_fstop = eval.aperture_fstop,
            .focus_distance_m = eval.focus_distance_m,
            .focus_point_uv = s.lens.focus_point_uv,
            .max_coc_px = s.lens.max_coc_px,
            .overscan_px = s.lens.overscan_px,
            .center_coc_px = fr.center_coc_px,
            .subpixel_layout = s.surface.subpixel_layout,
            .subpixel_visibility = fr.subpixel_visibility,
            .subpixel_peak = s.surface.subpixel_peak,
            .shadowed_by_keyframe = findShadowingKeyframe(s),
        },
        .loupe = loupe_tel,
        .framing = fr,
        .png_path = png_path,
        .render_ms = if (png_path != null) render_ms else null,
        .counts = .{
            .states = primary_states.len,
            .keyframes = s.keyframes.len,
            .cues = s.cues.len,
            .stems = stem_count,
        },
    };
    try std.json.Stringify.value(body, .{ .emit_null_optional_fields = false }, writer);
}

pub fn resolveSeekTarget(session: *const watcher_mod.StageSession, args: ?std.json.ObjectMap) !f64 {
    const s = &session.current;
    if (getFloat(args, "t_sec")) |t| {
        return std.math.clamp(t, 0.0, s.meta.duration_sec);
    }
    if (getInt(args, "frame")) |f| {
        if (f < 0) return error.InvalidArgument;
        const t = timeline_mod.timeSecForFrame(@intCast(f), s.meta.fps);
        return std.math.clamp(t, 0.0, s.meta.duration_sec);
    }
    if (getStr(args, "state_id")) |sid| {
        for (s.primaryStates()) |st| {
            if (std.mem.eql(u8, st.id, sid)) return st.t_sec;
        }
        if (s.objects) |objs| {
            for (objs) |obj| {
                for (obj.states) |st| {
                    if (std.mem.eql(u8, st.id, sid)) return st.t_sec;
                }
            }
        }
        return error.StateNotFound;
    }
    if (getStr(args, "keyframe_id")) |kid| {
        for (s.keyframes) |kf| {
            if (std.mem.eql(u8, kf.id, kid)) return kf.t_sec;
        }
        return error.KeyframeNotFound;
    }
    if (getStr(args, "cue_id")) |cid| {
        for (s.cues) |c| {
            if (std.mem.eql(u8, c.id, cid)) return c.t_sec;
        }
        return error.CueNotFound;
    }
    return error.MissingSeekTarget;
}

/// Formats a concise human-readable undo label for an incoming Dolly `act` request.
pub fn formatActUndoLabel(buf: []u8, args: ?std.json.ObjectMap) []const u8 {
    const action = getStr(args, "action") orelse "edit";
    if (std.mem.eql(u8, action, "set_param")) {
        if (getStr(args, "param")) |p| {
            return std.fmt.bufPrint(buf, "set {s}", .{p}) catch action;
        }
    } else if (std.mem.eql(u8, action, "apply_preset")) {
        if (getStr(args, "preset")) |p| {
            return std.fmt.bufPrint(buf, "apply {s}", .{p}) catch action;
        }
    } else if (std.mem.eql(u8, action, "click_to_focus")) {
        return "click to focus";
    } else if (std.mem.eql(u8, action, "set_loupe")) {
        return "aim loupe";
    } else if (std.mem.eql(u8, action, "upsert_keyframe")) {
        return "edit keyframe";
    } else if (std.mem.eql(u8, action, "upsert_cue")) {
        return "edit cue";
    } else if (std.mem.eql(u8, action, "set_stem_param")) {
        return "edit audio stem";
    } else if (std.mem.eql(u8, action, "set_audio_master")) {
        return "edit audio master";
    }
    return action;
}

/// Executes a Dolly `act` mutation against `session`, `mode`, `stage_cam`, and `loupe`.
/// When `record_checkpoint` is true (live Studio mode), records a provenance-tagged `.agent`
/// checkpoint before mutating the stage so the human can `Ctrl+Z` cleanly.
pub fn executeAct(
    allocator: std.mem.Allocator,
    session: *watcher_mod.StageSession,
    playhead_sec: f64,
    mode: *pipe_mod.RenderMode,
    stage_cam: *gizmos_mod.StageCamera,
    loupe: *LoupeState,
    args: ?std.json.ObjectMap,
    record_checkpoint: bool,
) !ActResult {
    const action = getStr(args, "action") orelse return error.MissingAction;
    const s = &session.current;

    if (std.meta.stringToEnum(EditAction, action)) |edit| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var next = s.*;
        try editStage(arena.allocator(), &next, edit, args.?, playhead_sec);
        var label: [64]u8 = undefined;
        try saveEdit(session, next, record_checkpoint, formatActUndoLabel(&label, args));
        return .{ .mutated_stage = true };
    }

    if (std.mem.eql(u8, action, "set_param")) {
        const param = getStr(args, "param") orelse return error.MissingParam;
        const val = if (args) |a| (a.get("value") orelse return error.MissingValue) else return error.MissingValue;
        if (std.mem.eql(u8, param, "film.lut_path")) {
            // The path borrows the JSON argument, which is freed after the RPC; saveEdit copies it.
            var next = s.*;
            try applyStageParam(&next, param, val);
            var lut_lbl: [64]u8 = undefined;
            try saveEdit(session, next, record_checkpoint, formatActUndoLabel(&lut_lbl, args));
            return .{ .mutated_stage = true };
        }
        // Validate before taking a checkpoint so invalid inputs never pollute undo history.
        var probe_stage = s.*;
        try applyStageParam(&probe_stage, param, val);
        if (record_checkpoint) {
            var lbl_buf: [64]u8 = undefined;
            session.checkpointWithSource(formatActUndoLabel(&lbl_buf, args), .agent);
        }
        const prev_lens = s.lens;
        const prev_schema = s.schema_version;
        const prev_surface = s.surface;
        const prev_film = s.film;
        const prev_stage = s.stage;
        const prev_dirty = session.dirty;
        const prev_status = session.status_label;
        const prev_revision = session.revision;
        errdefer {
            s.lens = prev_lens;
            s.schema_version = prev_schema;
            s.surface = prev_surface;
            s.film = prev_film;
            s.stage = prev_stage;
            session.dirty = prev_dirty;
            session.status_label = prev_status;
            session.revision = prev_revision;
        }
        try applyStageParam(s, param, val);
        const apply_to_kfs = getBool(args, "apply_to_keyframes") orelse false;
        var warning: ?ActWarning = null;
        if (apply_to_kfs) {
            try clearConflictingKeyframeOverrides(allocator, session, param);
        } else {
            session.markDirty();
            try session.flushSave();
            if (findOverridingKeyframeForParam(&session.current, param)) |kf_id| {
                warning = .{
                    .code = "overridden_by_keyframes",
                    .detail = "Base parameter updated, but keyframes override this value; pass apply_to_keyframes: true to clear conflicting keyframe overrides.",
                    .keyframe_id = kf_id,
                };
            }
        }
        return .{ .mutated_stage = true, .warning = warning };
    }

    if (std.mem.eql(u8, action, "click_to_focus")) {
        const has_uv = hasKey(args, "uv");
        const has_vpx = hasKey(args, "virtual_px");
        if (has_uv and has_vpx) return error.AmbiguousFocusTarget;

        const eval = evalAt(session, playhead_sec);
        var focus_dist: f32 = 0.0;
        var focus_plane_uv: ?[2]f32 = null;
        var focus_object: ?[]const u8 = null;
        var reticle_uv: ?[2]f32 = null;

        if (has_vpx) {
            const vpx = getVec2(args, "virtual_px") orelse return error.InvalidVirtualPx;
            // What gets saved (distance, plane UV) is aspect-independent; only the reticle UV is
            // projected into the viewport the agent sees (Studio's picture when live).
            const proj = try vp_bridge.projectVirtualPx(s, &eval, session.plane_aspect, loupe.viewAspect(s), vpx);
            focus_dist = proj.distance_m;
            focus_plane_uv = proj.plane_uv;
            if (proj.in_viewport) reticle_uv = proj.viewport_uv;
        } else {
            const uv = getVec2(args, "uv") orelse return error.MissingUv;
            const film_aspect = vp_bridge.filmAspect(s);
            const object_aspects = try audio_mod.resolveObjectAspects(allocator, session.project_dir, s, session.plane_aspect);
            defer allocator.free(object_aspects);
            const pick = vp_bridge.pickFocus(s, &eval, session.plane_aspect, object_aspects, film_aspect, uv) orelse return error.RaycastMissedPlane;
            focus_dist = pick.distance_m;
            focus_plane_uv = pick.uv;
            // Like a Studio click, the primary object is the default target and stays un-named.
            if (pick.object) |oi| {
                if (edit_mod.primaryFocusObject(s) != oi) focus_object = s.objects.?[oi].id;
            }
            // `uv` is in the film frame. Live, the reticle and loupe live in Studio's picture
            // (`view_aspect`), which shares the film's vertical field of view, so only the
            // horizontal position changes.
            const view_u = 0.5 + (uv[0] - 0.5) * film_aspect / @max(0.1, loupe.viewAspect(s));
            reticle_uv = if (pick.uv == null)
                uv
            else if (view_u >= 0.0 and view_u <= 1.0)
                .{ view_u, uv[1] }
            else
                null;
        }

        if (record_checkpoint) session.checkpointWithSource("click to focus", .agent);
        const prev_lens = s.lens;
        const prev_schema = s.schema_version;
        const prev_dirty = session.dirty;
        const prev_status = session.status_label;
        const prev_revision = session.revision;
        errdefer {
            s.lens = prev_lens;
            s.schema_version = prev_schema;
            session.dirty = prev_dirty;
            session.status_label = prev_status;
            session.revision = prev_revision;
        }
        s.lens.focus_distance_m = focus_dist;
        s.lens.focus_point_uv = focus_plane_uv;
        s.lens.focus_object = focus_object;
        if (focus_object != null) s.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V4);
        if (getBool(args, "apply_to_keyframes") orelse true) {
            try clearConflictingKeyframeOverrides(allocator, session, "lens.focus_distance_m");
        } else {
            session.markDirty();
            try session.flushSave();
        }
        return .{ .mutated_stage = true, .focus_uv = reticle_uv, .focus_distance_m = focus_dist };
    }

    if (std.mem.eql(u8, action, "set_loupe")) {
        const has_uv = hasKey(args, "uv");
        const has_vpx = hasKey(args, "virtual_px");
        if (has_uv and has_vpx) return error.AmbiguousLoupeTarget;
        const explicit_enabled: ?bool = if (hasKey(args, "enabled"))
            (getBool(args, "enabled") orelse return error.InvalidArgument)
        else
            null;

        // Validate everything before touching `loupe` / `mode`: a refused aim changes nothing.
        var next_uv = loupe.uv;
        if (has_uv) {
            const uv = getVec2(args, "uv") orelse return error.InvalidUv;
            if (uv[0] < 0.0 or uv[0] > 1.0 or uv[1] < 0.0 or uv[1] > 1.0) return error.UvOutOfBounds;
            next_uv = uv;
        } else if (has_vpx) {
            const vpx = getVec2(args, "virtual_px") orelse return error.InvalidVirtualPx;
            const eval = evalAt(session, playhead_sec);
            const proj = try vp_bridge.projectVirtualPx(s, &eval, session.plane_aspect, loupe.viewAspect(s), vpx);
            if (!proj.in_viewport) return error.TargetOutOfFrame;
            next_uv = proj.viewport_uv;
        }

        const next_enabled = explicit_enabled orelse (if (has_uv or has_vpx) true else !loupe.enabled);
        loupe.enabled = next_enabled;
        loupe.uv = next_uv;
        if (next_enabled and mode.* != .film) {
            mode.* = .film;
        }
        return .{ .mutated_stage = false };
    }

    if (std.mem.eql(u8, action, "apply_preset")) {
        const pstr = getStr(args, "preset") orelse return error.MissingPreset;
        const preset = try stage_mod.PresetKind.fromString(pstr);
        if (record_checkpoint) {
            var lbl_buf: [64]u8 = undefined;
            session.checkpointWithSource(formatActUndoLabel(&lbl_buf, args), .agent);
        }
        session.applyPreset(preset);
        try session.forceSaveAndReload();
        return .{ .mutated_stage = true };
    }

    if (std.mem.eql(u8, action, "set_mode")) {
        const mstr = getStr(args, "mode") orelse return error.MissingMode;
        mode.* = try parseMode(mstr);
        return .{ .mutated_stage = false };
    }

    if (std.mem.eql(u8, action, "orbit_stage")) {
        if (getFloat(args, "yaw_deg")) |v| stage_cam.yaw_deg = @floatCast(v);
        if (getFloat(args, "pitch_deg")) |v| stage_cam.pitch_deg = std.math.clamp(@as(f32, @floatCast(v)), -80.0, 80.0);
        if (getFloat(args, "distance")) |v| stage_cam.distance = std.math.clamp(@as(f32, @floatCast(v)), 0.55, 14.0);
        return .{ .mutated_stage = false };
    }

    if (std.mem.eql(u8, action, "upsert_keyframe")) {
        try actUpsertKeyframe(allocator, session, playhead_sec, args, record_checkpoint);
        return .{ .mutated_stage = true };
    }

    if (std.mem.eql(u8, action, "upsert_cue")) {
        try actUpsertCue(allocator, session, playhead_sec, args, record_checkpoint);
        return .{ .mutated_stage = true };
    }

    if (std.mem.eql(u8, action, "set_meta")) {
        var next_dur = s.meta.duration_sec;
        var next_fps = s.meta.fps;
        // Validate every supplied value before touching the stage, so a rejected call writes nothing.
        const dur_arg = try strictMetaNumber(args, "duration_sec");
        if (dur_arg) |d| {
            try stage_mod.validateDuration(d);
            next_dur = d;
        }
        const fps_arg = try strictMetaNumber(args, "fps");
        if (fps_arg) |f| {
            // 24.0 is 24; 24.9 is not silently truncated.
            if (@trunc(f) != f or f < 0.0 or f > 1000.0) return error.InvalidFps;
            next_fps = try stage_mod.validateFps(@intFromFloat(f));
        }

        // `set_meta` never retimes the timeline; say what a new duration or frame grid leaves
        // unplayable.
        var warning: ?ActWarning = null;
        if (dur_arg != null or fps_arg != null) {
            const past = stage_mod.pastEnd(s, next_dur, next_fps);
            if (past.any()) {
                var w = ActWarning{
                    .code = "timeline_past_duration",
                    .detail = "The new duration leaves keyframes, states, cues or stem envelopes past the end. They are kept but will not play; retime them or extend duration_sec.",
                };
                w.items_len = @intCast(past.codes(&w.items).len);
                warning = w;
            }
        }

        // A no-op leaves stage.json byte-identical and records no undo step.
        if (next_dur == s.meta.duration_sec and next_fps == s.meta.fps) {
            return .{ .mutated_stage = false, .warning = warning };
        }
        if (record_checkpoint) session.checkpointWithSource("set_meta", .agent);
        const prev_dur = s.meta.duration_sec;
        const prev_fps = s.meta.fps;
        const prev_dirty = session.dirty;
        const prev_status = session.status_label;
        const prev_revision = session.revision;
        errdefer {
            s.meta.duration_sec = prev_dur;
            s.meta.fps = prev_fps;
            session.dirty = prev_dirty;
            session.status_label = prev_status;
            session.revision = prev_revision;
        }
        s.meta.duration_sec = next_dur;
        s.meta.fps = next_fps;
        session.markDirty();
        try session.flushSave();
        return .{ .mutated_stage = true, .warning = warning };
    }

    if (std.mem.eql(u8, action, "set_stem_param")) {
        try actSetStemParam(allocator, session, args, record_checkpoint);
        return .{ .mutated_stage = true };
    }

    if (std.mem.eql(u8, action, "set_audio_master")) {
        try actSetAudioMaster(session, args, record_checkpoint);
        return .{ .mutated_stage = true };
    }

    return error.UnknownAction;
}

/// Makes the base value of `param` show on every keyframe: drops direct overrides, and where a
/// keyframe's named look sets the same field, overrides just that field with the base value.
fn clearConflictingKeyframeOverrides(allocator: std.mem.Allocator, session: *watcher_mod.StageSession, param: []const u8) !void {
    const s = &session.current;
    const is_target = std.mem.eql(u8, param, "lens.focus_object");
    const is_foc = std.mem.eql(u8, param, "lens.focus_distance_m");
    const is_fl = std.mem.eql(u8, param, "lens.focal_length_mm");
    var is_look = false;
    inline for (LOOK_PARAMS) |p| is_look = is_look or std.mem.eql(u8, param, p[0] ++ "." ++ p[1]);
    if (!is_target and !is_foc and !is_fl and !is_look) {
        session.markDirty();
        try session.flushSave();
        return;
    }
    const copy = try allocator.dupe(stage_mod.Keyframe, s.keyframes);
    defer allocator.free(copy);
    for (copy) |*kf| {
        if (is_fl) kf.camera.fov_deg = null;
        if (kf.overrides) |*ov| {
            if (is_foc) ov.focus_point_uv = null;
            if (is_foc or is_target) {
                ov.focus_distance_m = null;
                ov.focus_object = null;
            }
        }
        inline for (LOOK_PARAMS) |p| {
            if (std.mem.eql(u8, param, p[0] ++ "." ++ p[1])) {
                if (kf.overrides) |*ov| @field(ov, p[1]) = null;
                if (@field(s.effectiveOverrides(kf), p[1]) != null) {
                    if (kf.overrides == null) kf.overrides = .{};
                    @field(kf.overrides.?, p[1]) = @field(@field(s, p[0]), p[1]);
                }
            }
        }
    }
    const prev = session.current.keyframes;
    session.current.keyframes = copy;
    session.forceSaveAndReload() catch |err| {
        session.current.keyframes = prev;
        return err;
    };
}

fn clampRgbNonNeg(v: [3]f32) [3]f32 {
    return .{ @max(0.0, v[0]), @max(0.0, v[1]), @max(0.0, v[2]) };
}

fn actUpsertKeyframe(
    allocator: std.mem.Allocator,
    session: *watcher_mod.StageSession,
    playhead_sec: f64,
    args: ?std.json.ObjectMap,
    record_checkpoint: bool,
) !void {
    const s = &session.current;
    const explicit_t = getFloat(args, "t_sec");
    var id_buf: [64]u8 = undefined;
    const fallback_t = std.math.clamp(explicit_t orelse playhead_sec, 0.0, s.meta.duration_sec);
    const id = getStr(args, "id") orelse try std.fmt.bufPrint(&id_buf, "kf_{d}", .{@as(u64, @intFromFloat(@round(fallback_t * 1000.0)))});

    // If patching an existing keyframe ID, preserve omitted fields cleanly instead of resetting them.
    const existing_opt = if (indexById(s.keyframes, id)) |i| s.keyframes[i] else null;

    const t_sec = if (explicit_t) |tv|
        std.math.clamp(tv, 0.0, s.meta.duration_sec)
    else if (existing_opt) |ex|
        ex.t_sec
    else
        fallback_t;

    const easing = getStr(args, "easing") orelse if (existing_opt) |ex| ex.easing else "ease_in_out";
    const ease_kind = try stage_mod.EasingKind.fromString(easing);

    var ov = if (existing_opt) |ex| (ex.overrides orelse stage_mod.KeyframeOverrides{}) else stage_mod.KeyframeOverrides{};
    var has_ov = existing_opt != null and existing_opt.?.overrides != null;
    if (args.?.get("focus_object")) |val| {
        ov.focus_object = try focusObjectId(s, val);
        if (ov.focus_object != null) {
            // A kept distance would win over the new target. One given in this call is set below.
            ov.focus_distance_m = null;
            has_ov = true;
        }
    }
    const look = if (args.?.get("look")) |val| try optionalId(val) else if (existing_opt) |ex| ex.look else null;
    if (getFloat(args, "aperture_fstop")) |a| {
        ov.aperture_fstop = std.math.clamp(@as(f32, @floatCast(a)), 0.95, 22.0);
        has_ov = true;
    }
    if (getFloat(args, "focus_distance_m")) |fd| {
        ov.focus_distance_m = std.math.clamp(@as(f32, @floatCast(fd)), 0.05, 50.0);
        ov.focus_point_uv = null;
        has_ov = true;
    }
    if (getVec2(args, "focus_point_uv")) |fuv| {
        ov.focus_point_uv = .{ std.math.clamp(fuv[0], 0.0, 1.0), std.math.clamp(fuv[1], 0.0, 1.0) };
        ov.focus_distance_m = null;
        has_ov = true;
    }
    if (getFloat(args, "exposure_ev")) |ev| {
        ov.exposure_ev = std.math.clamp(@as(f32, @floatCast(ev)), -4.0, 4.0);
        has_ov = true;
    }
    if (getFloat(args, "light_pool_intensity")) |lp| {
        ov.light_pool_intensity = std.math.clamp(@as(f32, @floatCast(lp)), 0.0, 4.0);
        has_ov = true;
    }
    if (getVec3(args, "light_pool_pos")) |lpp| {
        ov.light_pool_pos = lpp;
        has_ov = true;
    }
    try patchFields(&ov, args.?, .{ "focus_window", "light_pool_color", "light_pool_spread" });
    if (ov.focus_window != null or ov.light_pool_color != null or ov.light_pool_spread != null) has_ov = true;
    if (getVec3(args, "background_color")) |bg| {
        ov.background_color = clampRgbNonNeg(bg);
        has_ov = true;
    }
    if (getVec3(args, "cyclorama_inner")) |ci| {
        ov.cyclorama_inner = clampRgbNonNeg(ci);
        has_ov = true;
    }
    if (getVec3(args, "cyclorama_outer")) |co| {
        ov.cyclorama_outer = clampRgbNonNeg(co);
        has_ov = true;
    }
    if (getFloat(args, "bloom_intensity")) |bi| {
        ov.bloom_intensity = std.math.clamp(@as(f32, @floatCast(bi)), 0.0, 2.0);
        has_ov = true;
    }
    if (getFloat(args, "subpixel_strength")) |ss| {
        ov.subpixel_strength = std.math.clamp(@as(f32, @floatCast(ss)), 0.0, 1.0);
        has_ov = true;
    }
    if (getFloat(args, "glass_reflectivity")) |gr| {
        ov.glass_reflectivity = std.math.clamp(@as(f32, @floatCast(gr)), 0.0, 1.0);
        has_ov = true;
    }
    if (getFloat(args, "chromatic_aberration")) |ca| {
        ov.chromatic_aberration = std.math.clamp(@as(f32, @floatCast(ca)), 0.0, 1.0);
        has_ov = true;
    }
    if (getFloat(args, "axial_ca")) |aca| {
        ov.axial_ca = std.math.clamp(@as(f32, @floatCast(aca)), 0.0, 0.3);
        has_ov = true;
    }

    var camera = if (existing_opt) |ex| ex.camera else blk: {
        // Sample only the directed pose. Playback applies handheld drift once.
        const eval = timeline_mod.evaluateForTelemetry(s, t_sec, session.plane_aspect, &.{});
        break :blk stage_mod.CameraPose{ .position = eval.camera_pos, .target = eval.camera_target, .roll_deg = eval.roll_deg };
    };
    if (getVec3(args, "position")) |p| camera.position = p;
    if (getVec3(args, "target")) |p| camera.target = p;
    if (getFloat(args, "roll_deg")) |r| camera.roll_deg = @floatCast(r);
    if (getFloat(args, "fov_deg")) |fv| camera.fov_deg = std.math.clamp(@as(f32, @floatCast(fv)), 10.0, 120.0);
    if (args.?.get("arc")) |v| camera.arc = try readArc(v);
    try patchFields(&camera, args.?, .{"through"});

    const new_kf = stage_mod.Keyframe{
        .id = id,
        .t_sec = t_sec,
        .easing = easing,
        .bezier = if (ease_kind == .hold) null else if (existing_opt) |ex| ex.bezier else null,
        .camera = camera,
        .overrides = if (has_ov) ov else null,
        .look = look,
    };

    var next = s.*;
    next.keyframes = try upsert(stage_mod.Keyframe, allocator, s.keyframes, new_kf);
    defer allocator.free(next.keyframes);
    if (look != null or ov.focus_object != null or new_kf.camera.arc != null) next.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V4);
    next.ensureV5();
    try saveEdit(session, next, record_checkpoint, "edit keyframe");
}

fn actUpsertCue(
    allocator: std.mem.Allocator,
    session: *watcher_mod.StageSession,
    playhead_sec: f64,
    args: ?std.json.ObjectMap,
    record_checkpoint: bool,
) !void {
    const s = &session.current;
    const id = getStr(args, "id") orelse return error.MissingCueId;
    const t_sec = std.math.clamp(getFloat(args, "t_sec") orelse playhead_sec, 0.0, s.meta.duration_sec);
    const kind = getStr(args, "kind") orelse "state_cut";
    const tol_ms = std.math.clamp(getFloat(args, "tol_ms") orelse 34.0, 1.0, 500.0);
    const is_marker = std.mem.eql(u8, kind, "marker");

    const new_cue = stage_mod.Cue{
        .id = id,
        .label = getStr(args, "label"),
        .t_sec = t_sec,
        .kind = kind,
        .expect = if (is_marker) null else .{
            .state_id = getStr(args, "state_id"),
            .stem_id = getStr(args, "stem_id"),
            .tol_ms = tol_ms,
        },
    };

    var next = s.*;
    next.cues = try upsert(stage_mod.Cue, allocator, s.cues, new_cue);
    defer allocator.free(next.cues);
    try saveEdit(session, next, record_checkpoint, "edit cue");
}

fn actSetStemParam(
    allocator: std.mem.Allocator,
    session: *watcher_mod.StageSession,
    args: ?std.json.ObjectMap,
    record_checkpoint: bool,
) !void {
    const stem_id = getStr(args, "stem_id") orelse return error.MissingStemId;
    const param = getStr(args, "param") orelse return error.MissingParam;
    if (std.mem.eql(u8, param, "solo")) return error.SoloCannotBePersisted;
    const val = if (args) |a| (a.get("value") orelse return error.MissingValue) else return error.MissingValue;

    const aud_opt = &session.current.audio;
    if (aud_opt.* == null) return error.NoAudioConfigured;
    const orig_stems = aud_opt.*.?.stems orelse return error.AudioNotMultiStem;

    const copy = try allocator.dupe(stage_mod.AudioStem, orig_stems);
    defer allocator.free(copy);

    var found = false;
    for (copy) |*st| {
        if (!std.mem.eql(u8, st.id, stem_id)) continue;
        found = true;
        if (std.mem.eql(u8, param, "gain_db")) {
            st.gain_db = std.math.clamp(try jsonF32(val), -60.0, 12.0);
        } else if (std.mem.eql(u8, param, "pan")) {
            st.pan = std.math.clamp(try jsonF32(val), -1.0, 1.0);
        } else if (std.mem.eql(u8, param, "send")) {
            st.send = std.math.clamp(try jsonF32(val), 0.0, 2.0);
        } else if (std.mem.eql(u8, param, "lowpass_hz")) {
            st.lowpass_hz = std.math.clamp(try jsonF32(val), 20.0, 20_000.0);
        } else if (std.mem.eql(u8, param, "lowpass_q")) {
            st.lowpass_q = std.math.clamp(try jsonF32(val), 0.25, 18.0);
        } else if (std.mem.eql(u8, param, "highpass_hz")) {
            st.highpass_hz = std.math.clamp(try jsonF32(val), 15.0, 12_000.0);
        } else if (std.mem.eql(u8, param, "mute")) {
            st.mute = switch (val) {
                .bool => |b| b,
                else => return error.InvalidValueType,
            };
        } else if (std.mem.eql(u8, param, "active_take")) {
            switch (st.source) {
                .wav => |*w| {
                    w.active_take = switch (val) {
                        .string => |str| str,
                        .null => null,
                        else => return error.InvalidValueType,
                    };
                },
                else => return error.NotAWavStem,
            }
        } else {
            return error.UnknownStemParam;
        }
        break;
    }
    if (!found) return error.StemNotFound;

    if (record_checkpoint) session.checkpointWithSource("edit audio stem", .agent);
    const prev_schema = session.current.schema_version;
    const prev_stems = aud_opt.*.?.stems;
    session.current.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V2);
    aud_opt.*.?.stems = copy;
    session.forceSaveAndReload() catch |err| {
        session.current.schema_version = prev_schema;
        aud_opt.*.?.stems = prev_stems;
        return err;
    };
}

fn actSetAudioMaster(
    session: *watcher_mod.StageSession,
    args: ?std.json.ObjectMap,
    record_checkpoint: bool,
) !void {
    if (session.current.audio == null) return error.NoAudioConfigured;
    var m = session.current.audio.?.master orelse stage_mod.AudioMaster{};
    if (getBool(args, "normalize")) |b| m.normalize = b;
    if (getFloat(args, "target_lufs")) |v| m.target_lufs = std.math.clamp(@as(f32, @floatCast(v)), -36.0, -6.0);
    if (getFloat(args, "gain_db")) |v| m.gain_db = std.math.clamp(@as(f32, @floatCast(v)), -24.0, 24.0);
    if (getFloat(args, "ceiling_dbtp")) |v| m.ceiling_dbtp = std.math.clamp(@as(f32, @floatCast(v)), -6.0, 0.0);
    if (getFloat(args, "highpass_hz")) |v| m.highpass_hz = std.math.clamp(@as(f32, @floatCast(v)), 0.0, 120.0);
    if (getFloat(args, "fade_out_sec")) |v| m.fade_out_sec = std.math.clamp(@as(f32, @floatCast(v)), 0.0, 10.0);
    if (record_checkpoint) session.checkpointWithSource("edit audio master", .agent);
    const prev_schema = session.current.schema_version;
    const prev_master = session.current.audio.?.master;
    const prev_dirty = session.dirty;
    const prev_status = session.status_label;
    const prev_revision = session.revision;
    errdefer {
        session.current.schema_version = prev_schema;
        session.current.audio.?.master = prev_master;
        session.dirty = prev_dirty;
        session.status_label = prev_status;
        session.revision = prev_revision;
    }
    session.current.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V2);
    session.current.audio.?.master = m;
    session.markDirty();
    try session.flushSave();
}

pub fn applyStageParam(s: *stage_mod.Stage, param: []const u8, val: std.json.Value) !void {
    if (std.mem.eql(u8, param, "lens.focus_object")) {
        s.lens.focus_object = try focusObjectId(s, val);
        if (s.lens.focus_object != null) s.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V4);
        return;
    }
    if (std.mem.eql(u8, param, "film.lut_path")) {
        const path = try readField(?[]const u8, val);
        if (path) |p| {
            if (!stage_mod.isProjectRelativePath(p)) return error.InvalidLutPath;
            s.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V4);
        }
        s.film.lut_path = path;
        return;
    }
    if (std.mem.eql(u8, param, "surface.subpixel_layout")) {
        const str = switch (val) {
            .string => |st| st,
            else => return error.ExpectedString,
        };
        const layout = try stage_mod.SubpixelLayout.fromString(str);
        s.surface.subpixel_layout = layout.toString();
        return;
    }
    if (std.mem.eql(u8, param, "stage.background_mode")) {
        const str = switch (val) {
            .string => |st| st,
            else => return error.ExpectedString,
        };
        const bg = try stage_mod.BackgroundMode.fromString(str);
        s.stage.background_mode = bg.toString();
        return;
    }
    if (std.mem.eql(u8, param, "lens.overscan_px")) {
        switch (val) {
            .string => |str| {
                if (!std.mem.eql(u8, str, "auto")) return error.InvalidOverscan;
                s.lens.overscan_px = .auto;
                return;
            },
            .null => {
                s.lens.overscan_px = null;
                return;
            },
            .float => |f| {
                if (!std.math.isFinite(f)) return error.NonFiniteParameter;
                const clamped = std.math.clamp(@as(f32, @floatCast(f)), 0.0, 96.0);
                s.lens.overscan_px = if (clamped <= 0.0) null else .{ .px = clamped };
                return;
            },
            .integer => |i| {
                const clamped = std.math.clamp(@as(f32, @floatFromInt(i)), 0.0, 96.0);
                s.lens.overscan_px = if (clamped <= 0.0) null else .{ .px = clamped };
                return;
            },
            else => return error.InvalidOverscan,
        }
    }
    if (std.mem.eql(u8, param, "stage.cast_shadows")) {
        if (val != .bool) return error.ExpectedBool;
        s.stage.cast_shadows = val.bool;
        s.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V4);
        return;
    }
    if (std.mem.eql(u8, param, "film.bloom_scale_mode")) {
        if (val != .string) return error.InvalidBloomScaleMode;
        const m = try stage_mod.BloomScaleMode.fromString(val.string);
        s.film.bloom_scale_mode = @tagName(m);
        s.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V4);
        return;
    }
    if (std.mem.eql(u8, param, "lens.focus_interp")) {
        s.lens.focus_interp = (try stage_mod.FocusInterp.fromString(try readField([]const u8, val))).toString();
        s.ensureV5();
        return;
    }
    if (std.mem.eql(u8, param, "film.shoulder_mode")) {
        s.film.shoulder_mode = (try stage_mod.ShoulderMode.fromString(try readField([]const u8, val))).toString();
        s.ensureV5();
        return;
    }
    if (std.mem.eql(u8, param, "film.hdr_transfer")) {
        s.film.hdr_transfer = (try stage_mod.HdrTransfer.fromString(try readField([]const u8, val))).toString();
        s.ensureV5();
        return;
    }

    const num_f64: f64 = switch (val) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => return error.ExpectedNumber,
    };
    if (!std.math.isFinite(num_f64)) return error.NonFiniteParameter;
    const num: f32 = @floatCast(num_f64);

    if (std.mem.eql(u8, param, "lens.focal_length_mm")) {
        s.lens.focal_length_mm = std.math.clamp(num, 18.0, 200.0);
    } else if (std.mem.eql(u8, param, "lens.aperture_fstop")) {
        s.lens.aperture_fstop = std.math.clamp(num, 0.95, 22.0);
    } else if (std.mem.eql(u8, param, "lens.focus_distance_m")) {
        s.lens.focus_distance_m = std.math.clamp(num, 0.05, 50.0);
        s.lens.focus_point_uv = null;
        s.lens.focus_object = null;
    } else if (std.mem.eql(u8, param, "lens.max_coc_px")) {
        s.lens.max_coc_px = std.math.clamp(num, 0.0, 96.0);
    } else if (std.mem.eql(u8, param, "lens.handheld_amount")) {
        s.lens.handheld_amount = std.math.clamp(num, 0.0, 1.0);
    } else if (std.mem.eql(u8, param, "lens.handheld_freq_hz")) {
        s.lens.handheld_freq_hz = std.math.clamp(num, 0.1, 4.0);
    } else if (std.mem.eql(u8, param, "lens.tilt_align_object")) {
        s.lens.tilt_align_object = std.math.clamp(num, 0.0, 1.0);
    } else if (std.mem.eql(u8, param, "lens.bokeh_anamorphic")) {
        s.lens.bokeh_anamorphic = std.math.clamp(num, 0.5, 2.0);
    } else if (std.mem.eql(u8, param, "lens.iris_blades")) {
        if (num_f64 != 0 and (num_f64 < 5 or num_f64 > 9 or @trunc(num_f64) != num_f64)) return error.InvalidIrisBlades;
        s.lens.iris_blades = @intFromFloat(num_f64);
    } else if (std.mem.eql(u8, param, "lens.iris_rotation_deg")) {
        s.lens.iris_rotation_deg = std.math.clamp(num, -180.0, 180.0);
    } else if (std.mem.eql(u8, param, "lens.cats_eye")) {
        s.lens.cats_eye = std.math.clamp(num, 0.0, 1.0);
    } else if (std.mem.eql(u8, param, "surface.subpixel_strength")) {
        s.surface.subpixel_strength = std.math.clamp(num, 0.0, 1.0);
    } else if (std.mem.eql(u8, param, "surface.subpixel_peak")) {
        s.surface.subpixel_peak = std.math.clamp(num, 1.05, 6.0);
    } else if (std.mem.eql(u8, param, "surface.pixel_gap")) {
        s.surface.pixel_gap = std.math.clamp(num, 0.0, 0.45);
    } else if (std.mem.eql(u8, param, "surface.glass_reflectivity")) {
        s.surface.glass_reflectivity = std.math.clamp(num, 0.0, 1.0);
    } else if (std.mem.eql(u8, param, "surface.glass_roughness")) {
        s.surface.glass_roughness = std.math.clamp(num, 0.02, 1.0);
    } else if (std.mem.eql(u8, param, "surface.light_pool_intensity")) {
        s.surface.light_pool_intensity = std.math.clamp(num, 0.0, 4.0);
    } else if (std.mem.eql(u8, param, "surface.light_pool_roll_deg")) {
        s.surface.light_pool_roll_deg = std.math.clamp(num, -180.0, 180.0);
        s.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V4);
    } else if (std.mem.eql(u8, param, "film.bloom_intensity")) {
        s.film.bloom_intensity = std.math.clamp(num, 0.0, 2.0);
    } else if (std.mem.eql(u8, param, "film.bloom_threshold")) {
        s.film.bloom_threshold = std.math.clamp(num, 0.0, 4.0);
    } else if (std.mem.eql(u8, param, "film.exposure_ev")) {
        s.film.exposure_ev = std.math.clamp(num, -4.0, 4.0);
    } else if (std.mem.eql(u8, param, "film.highlight_shoulder")) {
        s.film.highlight_shoulder = std.math.clamp(num, 0.5, 1.0);
    } else if (std.mem.eql(u8, param, "film.hdr_paper_white_nits")) {
        s.film.hdr_paper_white_nits = std.math.clamp(num, 80.0, 400.0);
    } else if (std.mem.eql(u8, param, "film.vignette")) {
        s.film.vignette = std.math.clamp(num, 0.0, 1.0);
    } else if (std.mem.eql(u8, param, "film.grain_amount")) {
        s.film.grain_amount = std.math.clamp(num, 0.0, 0.25);
    } else if (std.mem.eql(u8, param, "film.chromatic_aberration")) {
        s.film.chromatic_aberration = std.math.clamp(num, 0.0, 1.0);
    } else if (std.mem.eql(u8, param, "film.axial_ca")) {
        s.film.axial_ca = std.math.clamp(num, 0.0, 0.3);
    } else if (std.mem.eql(u8, param, "film.shutter_angle_deg")) {
        s.film.shutter_angle_deg = std.math.clamp(num, 0.0, 360.0);
    } else if (std.mem.eql(u8, param, "film.shutter_samples")) {
        s.film.shutter_samples = @intFromFloat(std.math.clamp(@round(num), 1.0, @as(f32, @floatFromInt(stage_mod.FilmSettings.MAX_SHUTTER_SAMPLES))));
    } else if (std.mem.eql(u8, param, "film.lut_strength")) {
        s.film.lut_strength = std.math.clamp(num, 0.0, 1.0);
        s.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V4);
    } else if (std.mem.eql(u8, param, "stage.bezel_mm")) {
        s.stage.bezel_mm = std.math.clamp(num, 0.0, 50.0);
    } else if (std.mem.eql(u8, param, "stage.corner_radius_px")) {
        s.stage.corner_radius_px = std.math.clamp(num, 0.0, 256.0);
    } else if (std.mem.eql(u8, param, "stage.screen_bounce")) {
        s.stage.screen_bounce = std.math.clamp(num, 0.0, 2.0);
        s.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V4);
    } else if (std.mem.eql(u8, param, "stage.thickness_mm")) {
        s.stage.thickness_mm = std.math.clamp(num, 0.0, 50.0);
        s.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V4);
    } else if (std.mem.eql(u8, param, "stage.glass_depth_mm")) {
        s.stage.glass_depth_mm = std.math.clamp(num, 0.0, 15.0);
        s.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V4);
    } else {
        return error.UnknownParameter;
    }
    s.ensureV5();
}

pub fn parseMode(s: []const u8) !pipe_mod.RenderMode {
    if (std.mem.eql(u8, s, "film")) return .film;
    if (std.mem.eql(u8, s, "stage")) return .stage;
    if (std.mem.eql(u8, s, "passes")) return .passes;
    return error.InvalidMode;
}

pub fn hasKey(obj: ?std.json.ObjectMap, key: []const u8) bool {
    const o = obj orelse return false;
    return o.get(key) != null;
}

/// A `set_meta` number: null when the key is absent, `error.ExpectedNumber` when it is present with
/// any other JSON type (string, bool, null, ...) or is not finite.
fn strictMetaNumber(obj: ?std.json.ObjectMap, key: []const u8) !?f64 {
    const o = obj orelse return null;
    const v = o.get(key) orelse return null;
    const f: f64 = switch (v) {
        .float => |x| x,
        .integer => |i| @floatFromInt(i),
        else => return error.ExpectedNumber,
    };
    if (!std.math.isFinite(f)) return error.ExpectedNumber;
    return f;
}

pub fn getStr(obj: ?std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const o = obj orelse return null;
    const v = o.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

pub fn getInt(obj: ?std.json.ObjectMap, key: []const u8) ?i64 {
    const o = obj orelse return null;
    const v = o.get(key) orelse return null;
    return switch (v) {
        .integer => |i| i,
        .float => |f| {
            if (!std.math.isFinite(f)) return null;
            if (f < @as(f64, @floatFromInt(std.math.minInt(i64))) or f >= 9223372036854775808.0) return null;
            return @intFromFloat(f);
        },
        else => null,
    };
}

pub fn getClampedU32(obj: ?std.json.ObjectMap, key: []const u8, default_val: u32, min_val: u32, max_val: u32) !u32 {
    if (!hasKey(obj, key)) return default_val;
    const raw = getInt(obj, key) orelse return error.InvalidArgument;
    if (raw < 0) return error.InvalidArgument;
    const cast_val = std.math.cast(u32, raw) orelse return error.InvalidArgument;
    return std.math.clamp(cast_val, min_val, max_val);
}

pub fn jsonF32(v: std.json.Value) !f32 {
    const f: f64 = switch (v) {
        .float => |x| x,
        .integer => |i| @floatFromInt(i),
        else => return error.InvalidValueType,
    };
    if (!std.math.isFinite(f)) return error.NonFiniteParameter;
    return @floatCast(f);
}

pub fn getFloat(obj: ?std.json.ObjectMap, key: []const u8) ?f64 {
    const o = obj orelse return null;
    const v = o.get(key) orelse return null;
    return switch (v) {
        .float => |f| if (std.math.isFinite(f)) f else null,
        .integer => |i| @floatFromInt(i),
        else => null,
    };
}

pub fn getBool(obj: ?std.json.ObjectMap, key: []const u8) ?bool {
    const o = obj orelse return null;
    const v = o.get(key) orelse return null;
    return switch (v) {
        .bool => |b| b,
        else => null,
    };
}

pub fn getVec2(obj: ?std.json.ObjectMap, key: []const u8) ?[2]f32 {
    const o = obj orelse return null;
    const v = o.get(key) orelse return null;
    const arr = switch (v) {
        .array => |a| a,
        else => return null,
    };
    if (arr.items.len < 2) return null;
    const x: f64 = switch (arr.items[0]) {
        .float => |f| if (std.math.isFinite(f)) f else return null,
        .integer => |i| @floatFromInt(i),
        else => return null,
    };
    const y: f64 = switch (arr.items[1]) {
        .float => |f| if (std.math.isFinite(f)) f else return null,
        .integer => |i| @floatFromInt(i),
        else => return null,
    };
    return .{ @floatCast(x), @floatCast(y) };
}

pub fn getVec3(obj: ?std.json.ObjectMap, key: []const u8) ?[3]f32 {
    const o = obj orelse return null;
    const v = o.get(key) orelse return null;
    const arr = switch (v) {
        .array => |a| a,
        else => return null,
    };
    if (arr.items.len < 3) return null;
    var out: [3]f32 = undefined;
    for (0..3) |idx| {
        const val: f64 = switch (arr.items[idx]) {
            .float => |f| if (std.math.isFinite(f)) f else return null,
            .integer => |i| @floatFromInt(i),
            else => return null,
        };
        out[idx] = @floatCast(val);
    }
    return out;
}

const EditAction = enum {
    upsert_object,
    delete_object,
    upsert_object_keyframe,
    delete_object_keyframe,
    upsert_state,
    delete_state,
    delete_keyframe,
    delete_cue,
    upsert_look,
    delete_look,
};

/// Materialize borrowed argument strings and copy-on-write slices before committing. A
/// validation failure must leave both the live arena and its Undo/Redo history intact.
fn saveEdit(session: *watcher_mod.StageSession, next: stage_mod.Stage, checkpoint: bool, label: []const u8) !void {
    try next.validate();
    const bytes = try stage_mod.serializeAlloc(session.allocator, &next);
    defer session.allocator.free(bytes);
    var loaded = try stage_mod.loadFromSlice(session.allocator, bytes);
    errdefer loaded.deinit();
    if (checkpoint) session.checkpointWithSource(label, .agent);
    errdefer if (checkpoint) session.discardCheckpoint();
    const prev = session.current;
    session.current = loaded.stage().*;
    errdefer session.current = prev;
    try session.flushSave();
    session.loaded.deinit();
    session.loaded = loaded;
    session.revision += 1;
    if (session.agent_batch_depth > 0 and session.agent_batch_checkpointed) session.agent_batch_mutated = true;
}

// Return the stage-owned id. The JSON argument is freed after the RPC.
fn focusObjectId(s: *const stage_mod.Stage, val: std.json.Value) !?[]const u8 {
    const target = try optionalId(val) orelse return null;
    const idx = s.findObjectIndex(target) orelse return error.UnknownFocusObject;
    const obj = &s.objects.?[idx];
    if (obj.effectiveSpace() == .screen) return error.FocusObjectIsScreenSpace;
    return obj.id;
}

/// `false` and null both clear the field, so straight moves stay absent from `stage.json`.
fn readArc(val: std.json.Value) !?bool {
    return switch (val) {
        .null => null,
        .bool => |b| if (b) true else null,
        else => error.InvalidArgument,
    };
}

fn optionalId(val: std.json.Value) !?[]const u8 {
    return switch (val) {
        .null => null,
        .string => |id| if (id.len == 0) error.InvalidArgument else id,
        else => error.ExpectedString,
    };
}

fn readField(comptime T: type, value: std.json.Value) !T {
    if (T == []const u8) return if (value == .string) value.string else error.ExpectedString;
    switch (@typeInfo(T)) {
        .optional => |opt| return if (value == .null) null else try readField(opt.child, value),
        .bool => return if (value == .bool) value.bool else error.ExpectedBool,
        .array => |arr| {
            if (value != .array or value.array.items.len != arr.len) return error.InvalidArgument;
            var result: T = undefined;
            for (value.array.items, 0..) |v, i| result[i] = try jsonF32(v);
            return result;
        },
        .float => return switch (value) {
            .integer => |i| @floatFromInt(i),
            .float => |f| @floatCast(f),
            else => error.InvalidValueType,
        },
        else => @compileError("Unsupported patch field"),
    }
}

fn patchFields(dest: anytype, args: std.json.ObjectMap, comptime fields: anytype) !void {
    inline for (fields) |name| {
        if (args.get(name)) |v| @field(dest.*, name) = try readField(@TypeOf(@field(dest.*, name)), v);
    }
}

fn indexById(items: anytype, id: []const u8) ?usize {
    for (items, 0..) |item, i| if (std.mem.eql(u8, item.id, id)) return i;
    return null;
}

fn upsert(comptime T: type, arena: std.mem.Allocator, items: []const T, item: T) ![]const T {
    const idx = indexById(items, item.id) orelse items.len;
    const copy = try arena.alloc(T, @max(items.len, idx + 1));
    @memcpy(copy[0..items.len], items);
    copy[idx] = item;
    if (@hasField(T, "t_sec")) {
        // Stable order at shared timestamps is part of the cut contract.
        std.mem.sort(T, copy, {}, struct {
            fn earlier(_: void, a: T, b: T) bool {
                return a.t_sec < b.t_sec;
            }
        }.earlier);
    }
    return copy;
}

fn removeById(comptime T: type, arena: std.mem.Allocator, items: []const T, id: []const u8) ![]const T {
    const idx = indexById(items, id) orelse return error.IdNotFound;
    const copy = try arena.alloc(T, items.len - 1);
    @memcpy(copy[0..idx], items[0..idx]);
    @memcpy(copy[idx..], items[idx + 1 ..]);
    return copy;
}

fn editObject(arena: std.mem.Allocator, s: *stage_mod.Stage, args: std.json.ObjectMap) !*stage_mod.StageObject {
    const oid = getStr(args, "object_id") orelse return error.MissingObjectId;
    const idx = s.findObjectIndex(oid) orelse return error.ObjectNotFound;
    const objs = try arena.dupe(stage_mod.StageObject, s.objects.?);
    s.objects = objs;
    return &objs[idx];
}

/// Only the slices on the path to the edit are copied. All others remain borrowed until saveEdit.
fn editStage(arena: std.mem.Allocator, s: *stage_mod.Stage, action: EditAction, args: std.json.ObjectMap, playhead: f64) !void {
    const id = getStr(args, "id") orelse return error.MissingId;
    if (id.len == 0) return error.MissingId;
    switch (action) {
        .upsert_object => {
            var obj = if (s.findObjectIndex(id)) |i| s.objects.?[i] else stage_mod.StageObject{ .id = id };
            try patchFields(&obj, args, .{ "label", "plane_width_m", "corner_radius_px", "bezel_mm", "thickness_mm", "glass_depth_mm", "alpha_mode", "mask", "uv_rect", "opacity", "exposure_ev", "space" });
            try patchFields(&obj.pose, args, .{ "position", "rotation_deg" });
            if (args.get("state_source")) |v| {
                const src = try readField([]const u8, v);
                if (src.len == 0) return error.MissingSource;
                if (obj.states.len > 1) return error.MultipleStates;
                var state = if (obj.states.len == 1) obj.states[0] else stage_mod.UiState{ .id = id, .t_sec = 0, .source = src };
                state.source = src;
                obj.states = try upsert(stage_mod.UiState, arena, obj.states, state);
            }
            if (obj.states.len == 0) return error.MissingSource;
            var objs = s.objects orelse &.{};
            // `objects` replaces root `states` on screen, so the first object keeps the page as an
            // object underneath. An object called "page" is the page.
            if (s.objects == null and s.states.len > 0 and !std.mem.eql(u8, id, "page")) {
                objs = try arena.dupe(stage_mod.StageObject, &.{.{ .id = "page", .states = s.states }});
                s.states = &.{};
            }
            s.objects = try upsert(stage_mod.StageObject, arena, objs, obj);
            const v4 = obj.uv_rect != null or obj.opacity != null or obj.exposure_ev != null or obj.space != null or
                obj.thickness_mm != null or obj.glass_depth_mm != null;
            s.promoteSchemaVersion(if (v4) stage_mod.SCHEMA_VERSION_V4 else stage_mod.SCHEMA_VERSION_V3);
        },
        .delete_object => {
            const rest = try removeById(stage_mod.StageObject, arena, s.objects orelse &.{}, id);
            if (rest.len == 0 and s.states.len == 0) return error.LastObject;
            if (std.mem.eql(u8, s.lens.focus_object orelse "", id)) return error.ObjectInUse;
            for (s.keyframes) |key| {
                if (key.overrides) |ov| if (std.mem.eql(u8, ov.focus_object orelse "", id)) return error.ObjectInUse;
            }
            for (s.anchors orelse &.{}) |anchor| if (std.mem.eql(u8, anchor.object_id orelse "", id)) return error.ObjectInUse;
            s.objects = if (rest.len == 0) null else rest;
        },
        .upsert_object_keyframe, .delete_object_keyframe => {
            const obj = try editObject(arena, s, args);
            if (action == .delete_object_keyframe) {
                obj.keyframes = try removeById(stage_mod.ObjectKeyframe, arena, obj.keyframes, id);
                return;
            }
            var key = if (indexById(obj.keyframes, id)) |i| obj.keyframes[i] else stage_mod.ObjectKeyframe{ .id = id, .t_sec = playhead, .pose = obj.pose };
            try patchFields(&key, args, .{ "t_sec", "easing" });
            try patchFields(&key.pose, args, .{ "position", "rotation_deg", "uv_rect", "opacity", "exposure_ev" });
            if (std.mem.eql(u8, key.easing, "hold")) key.bezier = null;
            obj.keyframes = try upsert(stage_mod.ObjectKeyframe, arena, obj.keyframes, key);
            if (key.pose.uv_rect != null or key.pose.opacity != null or key.pose.exposure_ev != null) s.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V4);
        },
        .upsert_state, .delete_state => {
            const states = if (args.contains("object_id")) &(try editObject(arena, s, args)).states else &s.states;
            if (action == .delete_state) {
                states.* = try removeById(stage_mod.UiState, arena, states.*, id);
                return;
            }
            var state = if (indexById(states.*, id)) |i| states.*[i] else stage_mod.UiState{ .id = id, .t_sec = playhead, .source = "" };
            try patchFields(&state, args, .{ "label", "t_sec", "source", "in_sec", "rate" });
            if (state.source.len == 0) return error.MissingSource;
            if (args.get("transition_type")) |v| state.transition.type = try readField([]const u8, v);
            if (args.get("transition_duration_sec")) |v| state.transition.duration_sec = try readField(f64, v);
            states.* = try upsert(stage_mod.UiState, arena, states.*, state);
            if (state.in_sec != null or state.rate != null) s.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V4);
        },
        .delete_keyframe => s.keyframes = try removeById(stage_mod.Keyframe, arena, s.keyframes, id),
        .delete_cue => s.cues = try removeById(stage_mod.Cue, arena, s.cues, id),
        .upsert_look => {
            var look = if (s.findLook(id)) |lk| lk.* else stage_mod.NamedLook{ .id = id };
            inline for (@typeInfo(stage_mod.NamedLook).@"struct".field_names) |field| {
                if (comptime !std.mem.eql(u8, field, "id")) try patchFields(&look, args, .{field});
            }
            s.looks = try upsert(stage_mod.NamedLook, arena, s.looks orelse &.{}, look);
            s.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V4);
            s.ensureV5();
        },
        .delete_look => {
            const rest = try removeById(stage_mod.NamedLook, arena, s.looks orelse &.{}, id);
            const keys = try arena.dupe(stage_mod.Keyframe, s.keyframes);
            for (keys) |*key| {
                if (!std.mem.eql(u8, key.look orelse "", id)) continue;
                if (!(getBool(args, "force") orelse false)) return error.LookInUse;
                key.look = null;
            }
            s.keyframes = keys;
            s.looks = if (rest.len == 0) null else rest;
        },
    }
}
