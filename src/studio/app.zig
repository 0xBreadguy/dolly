//! Dolly Studio (`dolly open <dir>`): one window with the picture, a settings panel on the
//! right, and one timeline along the bottom.
//!
//! Layout and behaviour:
//! - The right panel shows whatever is selected: the look of the film, a keyframe, or a sound.
//! - Sound lives in the timeline as rows under the picture's rows; there is no separate screen.
//! - A setting that changes over time carries an amber diamond. Changing it records the new
//!   value at the playhead: on the keyframe there, or on a new keyframe added for it.
//! - Every change can be undone (Ctrl+Z). Presets apply on one click and offer Undo.
//! - Export runs in the background (`export_job.zig`) and ends with the film's sync checks.
//!
//! Interaction model: unified on Kiln `SemanticTree` v1 (`hitTest`, `visible_bounds`, `.modal`)
//! and `kiln-behaviors` (`TextEdit`, `SliderState`, `ScrollState`, `ListNav`, `TabFocusOrder`) so
//! human desktop interaction, `CpuDriver` tests, and live `kiln-agent` actuation share one truth.
const std = @import("std");
const builtin = @import("builtin");
const kiln = @import("kiln");
const behaviors = @import("kiln-behaviors");
const clay_mod = kiln.layout.clay;
const clay = clay_mod.c;
const custom = kiln.layout.custom;
const semantics_mod = kiln.layout.semantics;
const host_types = kiln.host.types;

const stage_mod = @import("../project/stage.zig");
const safe_fs = @import("../project/safe_fs.zig");
const timeline_mod = @import("../project/timeline.zig");
const watcher_mod = @import("../project/watcher.zig");
const edit_mod = @import("../project/edit.zig");
const vp_bridge = @import("viewport_bridge.zig");
const cam_mod = @import("../renderer/camera.zig");
const pipe_mod = @import("../renderer/pipeline.zig");
const gl_mod = @import("../renderer/gl.zig");
const wav_mod = @import("../audio/wav.zig");
const live_mix_mod = @import("../audio/live_mix.zig");
const audio_playback = @import("../audio/playback.zig");
const export_job_mod = @import("export_job.zig");
const macos_activity = @import("macos_activity.zig");
const params = @import("params.zig");
const passes_mod = @import("passes.zig");
const ui_mod = @import("ui.zig");
const inspector = @import("inspector.zig");
const dock = @import("dock.zig");
const overlays = @import("overlays.zig");
const agent_bridge = @import("../agent/bridge.zig");

const STUDIO_ATLAS = @embedFile("studio_atlas");

const Ui = ui_mod.Ui;
const Action = ui_mod.Action;
const Param = ui_mod.Param;
const col = ui_mod.col;

pub const TOPBAR_H: f32 = 44;
pub const INSPECTOR_W: f32 = 312;
pub const LEVELS_W: f32 = 296;
/// Width of the label column at the left of every timeline row.
pub const GUT: f32 = 224;
/// Space kept clear at both ends of a timeline lane so the first and last keyframes are whole.
pub const INSET: f32 = 14;
pub const EXPORT_FILE = "film-4k.mp4";

pub const CLEAR_COLOR: [4]f32 = .{ 11.0 / 255.0, 11.0 / 255.0, 12.0 / 255.0, 1.0 };

pub const Menu = enum { none, presets, easing };

pub const AgentPolicy = enum {
    co_direct,
    inspect,

    pub fn label(self: AgentPolicy) []const u8 {
        return switch (self) {
            .co_direct => "Agent: Co-Direct",
            .inspect => "Agent: Inspect",
        };
    }

    pub fn value(self: AgentPolicy) []const u8 {
        return switch (self) {
            .co_direct => "co_direct",
            .inspect => "inspect",
        };
    }
};

pub const Notice = struct {
    buf: [200]u8 = undefined,
    len: usize = 0,
    /// Offer an Undo link next to the message.
    undo: bool = false,
    shown_sec: f64 = 0.0,
    life_sec: f32 = 7.0,

    pub fn text(self: *const Notice) []const u8 {
        return self.buf[0..self.len];
    }
};

/// Active numeric input backed by `kiln-behaviors.TextEdit` (caret, selection, paste, validation).
pub const NumericEdit = struct {
    param: Param,
    ed: behaviors.TextEdit = .{ .max_bytes = 24 },

    pub fn text(self: *const NumericEdit) []const u8 {
        return self.ed.text();
    }

    pub fn deinit(self: *NumericEdit, allocator: std.mem.Allocator) void {
        self.ed.deinit(allocator);
    }
};

const Drag = union(enum) {
    none,
    slider: struct {
        param: Param,
        state: behaviors.SliderState,
        track_x: f32,
        track_w: f32,
        last_x: f32,
        used_fine: bool = false,
        expected_undo_len: usize = 0,
    },
    number: struct {
        param: Param,
        start_x: f32,
        last_x: f32,
        value: f32,
        moved: bool = false,
        expected_undo_len: usize = 0,
    },
    scrub,
    key_move: struct { idx: usize, start_x: f32, moved: bool = false, expected_undo_len: usize = 0 },
};

/// Cached 96-bin normalized camera curves keyed by `(stage.revision, duration, lane_w, plane_aspect,
/// object aspects)`.
pub const CurveCache = struct {
    valid: bool = false,
    revision: u64 = 0,
    duration_sec: f64 = 0.0,
    lane_w: f32 = 0.0,
    plane_aspect: f32 = 0.0,
    object_aspects_hash: u64 = 0,
    eval_rebuilds: u64 = 0,
    dist: [passes_mod.GRAPH_BINS]f32 = @splat(0.45),
    aper: [passes_mod.GRAPH_BINS]f32 = @splat(0.45),
    focus: [passes_mod.GRAPH_BINS]f32 = @splat(0.45),
};

/// Sizes worked out once per frame from the window size and what is open.
pub const Metrics = struct {
    w: f32,
    h: f32,
    dock_h: f32,
    levels_w: f32,
    viewer_w: f32,
    viewer_h: f32,
    /// The 16:9 picture inside the viewer, relative to the viewer's top-left corner.
    pic_x: f32,
    pic_y: f32,
    pic_w: f32,
    pic_h: f32,
    /// Width of a timeline lane (the window minus the label column).
    lane_w: f32,
};

pub const PresetInfo = struct {
    kind: stage_mod.PresetKind,
    name: []const u8,
    about: []const u8,
    keys: usize,
};

pub const PRESETS = [_]PresetInfo{
    .{ .kind = .macro_reveal, .name = "Macro", .about = "Starts very close on a detail, then pulls back to show the whole screen.", .keys = 3 },
    .{ .kind = .cinematic_orbit, .name = "Orbit", .about = "Swings around the screen from left to right.", .keys = 3 },
    .{ .kind = .focus_rack, .name = "Rack", .about = "Stays close and shifts focus from the left side to the right.", .keys = 2 },
    .{ .kind = .hero_tilt, .name = "Tilt", .about = "Starts low looking up, then rises to face the screen.", .keys = 2 },
};

pub fn easingName(kind: stage_mod.EasingKind) []const u8 {
    return switch (kind) {
        .linear => "Steady",
        .ease_in_out => "Ease in and out",
        .cubic_out => "Slow to a stop",
        .expo_out => "Fast, then settle",
        .spring => "Spring",
        .hold => "Hold (cut)",
    };
}

pub const EASINGS = [_]stage_mod.EasingKind{ .linear, .ease_in_out, .cubic_out, .expo_out, .spring, .hold };

pub const StudioApp = struct {
    allocator: std.mem.Allocator,
    session: watcher_mod.StageSession,
    vp: vp_bridge.DollyViewport,
    live_mix: live_mix_mod.LiveMix,
    export_job: export_job_mod.ExportJob,
    passes: passes_mod.StudioPasses = undefined,

    // What is selected and what is open.
    selected_key: ?usize = null,
    selected_stem: ?usize = null,
    camera_open: bool = false,
    audio_open: bool = false,
    export_open: bool = false,
    menu: Menu = .none,
    /// Sections the user folded or unfolded by hand; null means "follow the selection".
    section_user: [3]?bool = .{ null, null, null },
    inspector_scroll: behaviors.ScrollState = .{},

    muted: bool = false,
    audio_seek_requested: bool = false,
    /// True while an attached MCP client owns an active export for this project.
    external_export_active: bool = false,
    /// When true (headless `--verify-studio` / pure-CPU MCP), disables wall-clock watcher
    /// debounce and async background bounces so every virtual frame is 100% deterministic.
    deterministic_headless: bool = false,
    /// Set by the headless MCP server (`dolly mcp --headless`), whose loupe telemetry measures
    /// `uv` in the film's aspect rather than Studio's picture. The Studio `set_loupe virtual_px`
    /// action aims in the same aspect so its result matches that telemetry.
    loupe_in_film_aspect: bool = false,
    /// True only under `dolly open --record`: exports are refused (button, Enter, `export_start`,
    /// agent clicks on `export.render` / `export.retry`) so a scripted film never writes to the project.
    recording: bool = false,

    // Pointer, focus, menu navigation, and keyboard state.
    drag: Drag = .none,
    drag_source: host_types.InputSource = .user,
    picture_drag: bool = false,
    agent_policy: AgentPolicy = .co_direct,
    active_input_source: host_types.InputSource = .user,
    shift_down: bool = false,
    edit: ?NumericEdit = null,
    menu_nav: behaviors.ListNav = .{ .wrap = true },
    typeahead_buf: [16]u8 = undefined,
    typeahead_len: usize = 0,
    typeahead_last_sec: f64 = -10.0,
    focused_id_buf: [64]u8 = undefined,
    focused_id_len: usize = 0,
    focus_visible: bool = false,
    copied_pose: ?stage_mod.CameraPose = null,

    /// Monotonic simulation clock driven by `AppCallbacks.update`'s `time_secs` (VirtualClock when headless).
    clock_sec: f64 = 0.0,
    last_down_sec: f64 = -1.0,
    last_down_hash: u64 = 0,
    notice: ?Notice = null,

    // Rebuilt or updated by every layout pass.
    layout_ptr: ?*clay_mod.LayoutContext = null,
    sem_ptr: ?*const semantics_mod.SemanticTree = null,
    eval: timeline_mod.EvaluatedFrame = undefined,
    metrics: Metrics = undefined,
    curve_cache: CurveCache = .{},
    /// Set whenever interactive state changes so `runInteractive` knows when to rebuild layout vs replay.
    ui_dirty: bool = true,

    pub fn init(allocator: std.mem.Allocator, project_dir: []const u8) !*StudioApp {
        return initInner(allocator, project_dir, null);
    }

    /// `dolly open --record`: runs Studio on a private `stage.json` copy at `stage_path` so saves
    /// never touch `<project_dir>/stage.json`. Assets still resolve against `project_dir`.
    pub fn initWithStagePath(allocator: std.mem.Allocator, project_dir: []const u8, stage_path: []const u8) !*StudioApp {
        return initInner(allocator, project_dir, stage_path);
    }

    fn initInner(allocator: std.mem.Allocator, project_dir: []const u8, stage_path: ?[]const u8) !*StudioApp {
        const self = try allocator.create(StudioApp);
        errdefer allocator.destroy(self);

        const session = if (stage_path) |sp|
            try watcher_mod.StageSession.initWithStagePath(allocator, project_dir, sp)
        else
            try watcher_mod.StageSession.init(allocator, project_dir);
        self.* = .{
            .allocator = allocator,
            .session = session,
            .vp = undefined,
            .live_mix = live_mix_mod.LiveMix.init(allocator),
            .export_job = export_job_mod.ExportJob.init(allocator),
        };
        self.passes.init(allocator);
        self.vp = vp_bridge.DollyViewport.init(allocator, &self.session);
        self.vp.pointer_blocked_ctx = self;
        self.vp.pointer_blocked_fn = viewportPointerBlockedCb;
        self.eval = self.vp.currentEval();
        if (self.session.current.audio != null) {
            _ = self.live_mix.tick(&self.session.current, self.session.project_dir, self.session.plane_aspect, self.session.revision, true);
        }
        return self;
    }

    pub fn deinit(self: *StudioApp) void {
        self.cancelEdit();
        self.export_job.deinit();
        self.live_mix.deinit();
        self.passes.releaseGl(false);
        self.vp.deinit();
        self.session.deinit();
        self.allocator.destroy(self);
    }

    pub fn callbacks(self: *StudioApp) kiln.headless.driver.AppCallbacks {
        return .{
            .ctx = self,
            .update = updateCb,
            .layout = layoutCb,
            .on_event = onEventCb,
            .on_action = onActionCb,
            .on_batch_begin = onBatchBeginCb,
            .on_batch_end = onBatchEndCb,
        };
    }

    fn onBatchBeginCb(raw: *anyopaque, batch: kiln.headless.session.BatchBegin) void {
        const self: *StudioApp = @ptrCast(@alignCast(raw));
        if (batch.source == .agent) {
            self.beginAgentBatch("Studio batch");
        }
    }

    fn onBatchEndCb(raw: *anyopaque, batch: kiln.headless.session.BatchEnd) void {
        const self: *StudioApp = @ptrCast(@alignCast(raw));
        if (batch.source == .agent) {
            self.endAgentBatch();
        }
    }

    pub fn beginAgentBatch(self: *StudioApp, label: []const u8) void {
        self.session.beginAgentBatch(label);
    }

    pub fn endAgentBatch(self: *StudioApp) void {
        if (self.session.endAgentBatch()) |lbl| {
            self.setNotice(true, "{s}", .{lbl});
            self.ui_dirty = true;
        }
    }

    pub fn rollbackAgentBatch(self: *StudioApp) bool {
        if (self.session.rollbackAgentBatch()) {
            self.afterHistory();
            self.ui_dirty = true;
            return true;
        }
        return false;
    }

    pub fn isAnyExportRunning(self: *const StudioApp) bool {
        return self.export_job.isRunning() or self.external_export_active;
    }

    /// Kiln `AgentSession.AllowFn` policy gate for live co-directing:
    /// - Refuses mutating agent actions while the human is dragging a control or the 3D viewport.
    /// - In `Inspect` mode, refuses all mutating `act` calls (including toggling `agent.policy`).
    /// - Even in `Co-Direct` mode, refuses starting a second export while `ExportJob` or an
    ///   attached MCP export is active.
    pub fn policyAllowCb(raw: ?*anyopaque, act_in: kiln.headless.session.PolicyAction) bool {
        const self: *StudioApp = @ptrCast(@alignCast(raw orelse return false));
        if (self.isUserDragging()) return false;
        if (self.agent_policy == .inspect) return false;
        if ((std.mem.eql(u8, act_in.action, "export_start") or
            std.mem.eql(u8, act_in.target_id, "export.render") or
            std.mem.eql(u8, act_in.target_id, "export.retry")) and (self.recording or self.isAnyExportRunning()))
        {
            return false;
        }
        return true;
    }

    // -----------------------------------------------------------------------
    // Focus & curve cache helpers
    // -----------------------------------------------------------------------

    pub fn focusedId(self: *const StudioApp) ?[]const u8 {
        if (self.focused_id_len == 0) return null;
        return self.focused_id_buf[0..self.focused_id_len];
    }

    pub fn setFocusedId(self: *StudioApp, id_opt: ?[]const u8) void {
        if (id_opt) |id| {
            const n = @min(id.len, self.focused_id_buf.len);
            @memcpy(self.focused_id_buf[0..n], id[0..n]);
            self.focused_id_len = n;
        } else {
            self.focused_id_len = 0;
        }
        self.ui_dirty = true;
    }

    fn ensureFocusedVisible(self: *StudioApp) void {
        const fid = self.focusedId() orelse return;
        const sem = self.sem_ptr orelse return;
        _ = self.scrollInspectorTargetIntoView(sem, fid);
    }

    /// If `target_id` resolves to a non-occluded, non-disabled node inside the scrollable
    /// inspector that is clipped outside the visible viewport rect, scrolls it cleanly into view
    /// and returns `true` so callers can re-layout before dispatching `kiln_act`.
    pub fn viewportLogicalRect(self: *const StudioApp) kiln.gfx.viewport.LogicalRect {
        if (self.layout_ptr) |layout| {
            if (ui_mod.rectOf(layout, clay_mod.id("stage.viewport"))) |r| {
                return .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
            }
        }
        return .{
            .x = self.metrics.pic_x,
            .y = TOPBAR_H + 1.0 + self.metrics.pic_y,
            .w = self.metrics.pic_w,
            .h = self.metrics.pic_h,
        };
    }

    pub fn scrollInspectorTargetIntoView(
        self: *StudioApp,
        sem: *const semantics_mod.SemanticTree,
        target_id: []const u8,
    ) bool {
        const layout = self.layout_ptr orelse return false;
        const node = switch (sem.resolveTarget(target_id)) {
            .found => |n| n,
            .not_found, .ambiguous => return false,
        };
        if (node.visible or node.occluded or node.disabled) return false;
        const panel = ui_mod.rectOf(layout, clay_mod.id("inspector")) orelse return false;
        const content = ui_mod.rectOf(layout, clay_mod.id("inspector.content")) orelse return false;
        // Only auto-scroll if the target node lies inside the inspector's horizontal column.
        if (node.bounds.x + node.bounds.w < panel.x or node.bounds.x > panel.x + panel.w) return false;
        self.inspector_scroll.setExtents(panel.w, panel.h, content.w, content.h);
        if (!self.inspector_scroll.canScrollY()) return false;
        const rel_y = node.bounds.y - content.y;
        const changed = self.inspector_scroll.ensureVisibleY(rel_y, node.bounds.h, 16.0);
        self.inspector_scroll.velocity = .{ 0.0, 0.0 };
        if (changed) self.ui_dirty = true;
        return changed;
    }

    pub fn cachedCurves(self: *StudioApp, lane_w: f32) *const CurveCache {
        const s = &self.session.current;
        const dur = s.meta.duration_sec;
        const rev = self.session.revision;
        const asp = self.session.plane_aspect;
        const object_aspects = self.vp.objectAspects();
        const oa_hash = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(object_aspects));
        const c = &self.curve_cache;
        if (c.valid and c.revision == rev and c.duration_sec == dur and c.lane_w == lane_w and c.plane_aspect == asp and
            c.object_aspects_hash == oa_hash)
        {
            return c;
        }
        const fps: f64 = @floatFromInt(@max(@as(u32, 1), s.meta.fps));
        for (0..passes_mod.GRAPH_BINS) |i| {
            const t = dur * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(passes_mod.GRAPH_BINS - 1));
            const ev = timeline_mod.evaluateWithAspects(s, t, @intFromFloat(@round(t * fps)), asp, object_aspects);
            const dx = ev.camera_pos[0] - ev.camera_target[0];
            const dy = ev.camera_pos[1] - ev.camera_target[1];
            const dz = ev.camera_pos[2] - ev.camera_target[2];
            c.dist[i] = @sqrt(dx * dx + dy * dy + dz * dz);
            c.aper[i] = ev.aperture_fstop;
            c.focus[i] = ev.focus_distance_m;
        }
        normalizeCurve(&c.dist);
        normalizeCurve(&c.aper);
        normalizeCurve(&c.focus);
        c.valid = true;
        c.revision = rev;
        c.duration_sec = dur;
        c.lane_w = lane_w;
        c.plane_aspect = asp;
        c.object_aspects_hash = oa_hash;
        c.eval_rebuilds += 1;
        return c;
    }

    fn normalizeCurve(values: *[passes_mod.GRAPH_BINS]f32) void {
        var lo: f32 = values[0];
        var hi: f32 = values[0];
        for (values) |v| {
            lo = @min(lo, v);
            hi = @max(hi, v);
        }
        const range = hi - lo;
        for (values) |*v| {
            v.* = if (range < 1e-4) 0.45 else 0.12 + 0.88 * (v.* - lo) / range;
        }
    }

    // -----------------------------------------------------------------------
    // Values
    // -----------------------------------------------------------------------

    pub fn stage(self: *StudioApp) *stage_mod.Stage {
        return &self.session.current;
    }

    pub fn duration(self: *const StudioApp) f64 {
        return self.session.current.meta.duration_sec;
    }

    /// The selected keyframe, or null when the selection no longer exists.
    pub fn selectedKey(self: *const StudioApp) ?stage_mod.Keyframe {
        const i = self.selected_key orelse return null;
        if (i >= self.session.current.keyframes.len) return null;
        return self.session.current.keyframes[i];
    }

    pub fn spec(self: *const StudioApp, p: Param) params.Spec {
        var s = params.spec(p);
        if (p == .key_time) s.max = @floatCast(self.duration());
        return s;
    }

    /// True when the setting changes over time (at least one keyframe carries a value for it).
    pub fn isAnimated(self: *const StudioApp, p: Param) bool {
        const field = params.spec(p).anim orelse return false;
        return edit_mod.isAnimated(&self.session.current, field);
    }

    pub fn paramGet(self: *const StudioApp, p: Param) f32 {
        const s = &self.session.current;
        switch (p) {
            .look => |id| return switch (id) {
                .focal => s.lens.focal_length_mm,
                .aperture => self.eval.aperture_fstop,
                .focus_dist => if (self.vp.focus_override_active) self.vp.focus_spring.value else self.eval.focus_distance_m,
                .max_coc => s.lens.max_coc_px,
                .subpixel_str => s.surface.subpixel_strength,
                .subpixel_peak => s.surface.subpixel_peak,
                .glass_sheen => s.surface.glass_reflectivity,
                .light_pool => self.eval.light_pool_intensity,
                .bloom => s.film.bloom_intensity,
                .exposure => self.eval.exposure_ev,
                .vignette => s.film.vignette,
                .grain => s.film.grain_amount,
            },
            .stem => |id| return params.stemValue(s, self.selected_stem orelse 0, id),
            else => {},
        }
        const kf = self.selectedKey() orelse return 0.0;
        return switch (p) {
            .key_time => @floatCast(kf.t_sec),
            .key_pos => |axis| kf.camera.position[@min(axis, 2)],
            .key_target => |axis| kf.camera.target[@min(axis, 2)],
            .key_roll => kf.camera.roll_deg,
            .key_focus_u, .key_focus_v => blk: {
                const ov = kf.overrides orelse stage_mod.KeyframeOverrides{};
                const uv = ov.focus_point_uv orelse s.lens.focus_point_uv orelse [2]f32{ 0.5, 0.5 };
                break :blk uv[if (p == .key_focus_u) 0 else 1];
            },
            else => 0.0,
        };
    }

    /// Writes a value. For a setting that changes over time this records it at the playhead.
    /// Returns true when a keyframe had to be added to hold it.
    pub fn paramSet(self: *StudioApp, p: Param, v_in: f32) bool {
        self.ui_dirty = true;
        const sp = self.spec(p);
        const v = std.math.clamp(v_in, sp.min, sp.max);
        const s = &self.session.current;
        switch (p) {
            .look => |id| {
                if (sp.anim) |field| {
                    if (edit_mod.isAnimated(s, field)) {
                        const res = edit_mod.setAnimatedValue(&self.session, field, self.vp.playhead_sec, v) catch return false;
                        if (field == .focus) self.vp.focus_override_active = false;
                        if (res.inserted) self.selected_key = res.key_index;
                        return res.inserted;
                    }
                }
                switch (id) {
                    .focal => s.lens.focal_length_mm = v,
                    .aperture => s.lens.aperture_fstop = v,
                    .focus_dist => {
                        s.lens.focus_distance_m = v;
                        s.lens.focus_point_uv = null;
                        // A named object without a point means its centre, which would win.
                        s.lens.focus_object = null;
                        self.vp.focus_override_active = false;
                    },
                    .max_coc => s.lens.max_coc_px = v,
                    .subpixel_str => s.surface.subpixel_strength = v,
                    .subpixel_peak => s.surface.subpixel_peak = v,
                    .glass_sheen => s.surface.glass_reflectivity = v,
                    .light_pool => s.surface.light_pool_intensity = v,
                    .bloom => s.film.bloom_intensity = v,
                    .exposure => s.film.exposure_ev = v,
                    .vignette => s.film.vignette = v,
                    .grain => s.film.grain_amount = v,
                }
                self.session.markDirty();
            },
            .stem => |id| params.setStemValue(&self.session, self.selected_stem orelse 0, id, v) catch {},
            .key_time => if (self.selected_key) |i| {
                edit_mod.moveKey(&self.session, i, v) catch {};
                if (self.selectedKey()) |kf| self.seek(kf.t_sec);
            },
            .key_pos => |axis| self.patchSelected(.{ .position = .{ .axis = axis, .value = v } }),
            .key_target => |axis| self.patchSelected(.{ .target = .{ .axis = axis, .value = v } }),
            .key_roll => self.patchSelected(.{ .roll_deg = v }),
            .key_focus_u => self.patchSelected(.{ .focus_uv = .{ .axis = 0, .value = v } }),
            .key_focus_v => self.patchSelected(.{ .focus_uv = .{ .axis = 1, .value = v } }),
        }
        return false;
    }

    fn patchSelected(self: *StudioApp, patch: edit_mod.KeyPatch) void {
        const i = self.selected_key orelse return;
        edit_mod.patchKey(&self.session, i, patch) catch {};
    }

    // -----------------------------------------------------------------------
    // Actions
    // -----------------------------------------------------------------------

    pub fn setNotice(self: *StudioApp, undo: bool, comptime format: []const u8, args: anytype) void {
        var n = Notice{ .undo = undo, .shown_sec = self.clock_sec, .life_sec = if (undo) 9.0 else 4.0 };
        const out = std.fmt.bufPrint(&n.buf, format, args) catch n.buf[0..0];
        n.len = out.len;
        self.notice = n;
        self.ui_dirty = true;
    }

    pub fn seek(self: *StudioApp, t_sec: f64) void {
        self.vp.seekTo(t_sec);
        self.audio_seek_requested = true;
        self.ui_dirty = true;
    }

    fn snappedTime(self: *const StudioApp, t_sec: f64) f64 {
        return edit_mod.snapToFrame(&self.session.current, t_sec);
    }

    fn stepFrames(self: *StudioApp, frames: i32) void {
        const fps: f64 = @floatFromInt(@max(@as(u32, 1), self.session.current.meta.fps));
        self.vp.playing = false;
        self.seek(self.snappedTime(self.vp.playhead_sec + @as(f64, @floatFromInt(frames)) / fps));
    }

    fn afterHistory(self: *StudioApp) void {
        const s = &self.session.current;
        if (self.selected_key) |i| {
            if (i >= s.keyframes.len) self.selected_key = null;
        }
        if (self.selected_stem) |i| {
            const n = if (s.audio) |a| (if (a.stems) |st| st.len else 0) else 0;
            if (i >= n) self.selected_stem = null;
        }
        self.vp.focus_override_active = false;
        self.vp.seekTo(@min(self.vp.playhead_sec, s.meta.duration_sec));
        self.audio_seek_requested = true;
        self.cancelEdit();
        self.ui_dirty = true;
    }

    fn doUndo(self: *StudioApp) void {
        if (self.session.undo()) |what| {
            self.afterHistory();
            self.setNotice(false, "Undid: {s}", .{what});
        }
    }

    fn doRedo(self: *StudioApp) void {
        if (self.session.redo()) |what| {
            self.afterHistory();
            self.setNotice(false, "Redid: {s}", .{what});
        }
    }

    fn openMenu(self: *StudioApp, next: Menu) void {
        self.menu = next;
        self.typeahead_len = 0;
        self.menu_nav = .{ .wrap = true };
        switch (next) {
            .none => {},
            .presets => {
                self.menu_nav.setCount(PRESETS.len);
                _ = self.menu_nav.first();
            },
            .easing => {
                self.menu_nav.setCount(EASINGS.len);
                if (self.selectedKey()) |kf| {
                    const cur = stage_mod.EasingKind.fromString(kf.easing) catch .ease_in_out;
                    for (EASINGS, 0..) |ek, i| {
                        if (ek == cur) {
                            self.menu_nav.active = i;
                            self.menu_nav.selected = i;
                            break;
                        }
                    }
                }
                if (self.menu_nav.active == null) _ = self.menu_nav.first();
            },
        }
        self.ui_dirty = true;
    }

    fn applyPreset(self: *StudioApp, kind: stage_mod.PresetKind) void {
        var info = PRESETS[0];
        for (PRESETS) |p| {
            if (p.kind == kind) info = p;
        }
        const replaced = self.session.current.keyframes.len;
        self.session.checkpoint(switch (kind) {
            .macro_reveal => "Apply Macro",
            .cinematic_orbit => "Apply Orbit",
            .focus_rack => "Apply Rack",
            .hero_tilt => "Apply Tilt",
        });
        self.session.applyPreset(kind);
        self.menu = .none;
        self.selected_key = null;
        self.vp.playing = false;
        self.seek(0.0);
        self.setNotice(true, "{s} applied \u{00B7} replaced {d} keyframe{s} and the lens, kept screens and sound", .{
            info.name,
            replaced,
            if (replaced == 1) "" else "s",
        });
    }

    fn addKey(self: *StudioApp) void {
        const before = self.session.current.keyframes.len;
        self.session.checkpoint("Add keyframe");
        const idx = edit_mod.insertKeyAt(&self.session, self.vp.playhead_sec) catch {
            self.session.discardCheckpoint();
            return;
        };
        if (self.session.current.keyframes.len == before) self.session.discardCheckpoint();
        self.selected_key = idx;
        self.selected_stem = null;
        self.seek(self.session.current.keyframes[idx].t_sec);
    }

    fn selectKey(self: *StudioApp, idx: usize) void {
        if (idx >= self.session.current.keyframes.len) return;
        self.selected_key = idx;
        self.selected_stem = null;
        self.vp.playing = false;
        self.seek(self.session.current.keyframes[idx].t_sec);
    }

    fn revealExport(self: *StudioApp) void {
        const io = safe_fs.defaultIo();
        const out_dir = std.Io.Dir.path.join(self.allocator, &.{ self.session.project_dir, "out" }) catch return;
        defer self.allocator.free(out_dir);
        const abs_out = std.Io.Dir.cwd().realPathFileAlloc(io, out_dir, self.allocator) catch return;
        defer self.allocator.free(abs_out);
        const opener: []const u8 = if (builtin.os.tag == .macos) "open" else "xdg-open";
        _ = std.process.spawn(io, .{
            .argv = &.{ opener, abs_out },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch {
            self.setNotice(false, "The film is in {s}", .{out_dir});
            return;
        };
    }

    fn startExport(self: *StudioApp) void {
        if (self.recording) {
            self.setNotice(false, "Exports are off while recording a script.", .{});
            return;
        }
        if (self.isAnyExportRunning()) {
            self.setNotice(false, "An export is already running.", .{});
            return;
        }
        self.session.current.validate() catch {
            self.setNotice(false, "This project has a problem and cannot be exported yet.", .{});
            return;
        };
        const bytes = stage_mod.serializeAlloc(self.allocator, &self.session.current) catch return;
        defer self.allocator.free(bytes);
        self.export_job.start(self.session.project_dir, EXPORT_FILE, bytes) catch {
            self.setNotice(false, "Could not start the export.", .{});
        };
        self.ui_dirty = true;
    }

    /// Runs one discrete action. Drags (sliders, numbers, scrubbing) start in `pointerDown`.
    pub fn perform(self: *StudioApp, action: Action) void {
        self.ui_dirty = true;
        const s = &self.session.current;
        switch (action) {
            .none, .block, .scrub, .slider, .number => {},
            .set_view => |m| self.vp.mode = m,
            .loupe_toggle => {
                self.vp.loupe_enabled = !self.vp.loupe_enabled;
                if (self.vp.loupe_enabled and self.vp.mode != .film) {
                    self.vp.mode = .film;
                }
            },
            .agent_policy_toggle => {
                self.agent_policy = if (self.agent_policy == .co_direct) .inspect else .co_direct;
                self.setNotice(false, "{s}", .{switch (self.agent_policy) {
                    .co_direct => "Co-Direct enabled: connected agents can edit with Undo",
                    .inspect => "Inspect only: agents can observe, edits are blocked",
                }});
            },
            .undo => self.doUndo(),
            .redo => self.doRedo(),
            .play_toggle => {
                self.vp.playing = !self.vp.playing;
                if (self.vp.playing and self.vp.playhead_sec >= s.meta.duration_sec - 1e-6) self.vp.seekTo(0.0);
                self.audio_seek_requested = true;
            },
            .to_start => {
                self.vp.playing = false;
                self.seek(0.0);
            },
            .step => |d| self.stepFrames(d),
            .loop_toggle => self.vp.loop = !self.vp.loop,
            .mute_toggle => self.muted = !self.muted,
            .select_key => |i| self.selectKey(i),
            .deselect => {
                self.selected_key = null;
                self.selected_stem = null;
            },
            .camera_toggle => self.camera_open = !self.camera_open,
            .audio_toggle => {
                self.audio_open = !self.audio_open;
                if (!self.audio_open) self.selected_stem = null;
            },
            .presets_toggle => self.openMenu(if (self.menu == .presets) .none else .presets),
            .preset_apply => |k| self.applyPreset(k),
            .add_key => self.addKey(),
            .key_duplicate => if (self.selected_key) |i| {
                self.session.checkpoint("Duplicate keyframe");
                if (edit_mod.duplicateKey(&self.session, i)) |copy| {
                    self.selectKey(copy);
                } else |_| {
                    self.session.discardCheckpoint();
                    self.setNotice(false, "There is no room for another keyframe after this one.", .{});
                }
            },
            .key_delete => if (self.selected_key) |i| {
                self.session.checkpoint("Delete keyframe");
                if (edit_mod.deleteKey(&self.session, i)) |_| {
                    self.selected_key = null;
                } else |_| {
                    self.session.discardCheckpoint();
                    self.setNotice(false, "A film needs at least one keyframe.", .{});
                }
            },
            .easing_menu_toggle => self.openMenu(if (self.menu == .easing) .none else .easing),
            .easing_pick => |kind| {
                self.menu = .none;
                if (self.selected_key != null) {
                    self.session.checkpoint("Change how the camera arrives");
                    self.patchSelected(.{ .easing = kind.toString() });
                }
            },
            .key_jump => |d| if (edit_mod.neighbourKey(s, self.vp.playhead_sec, d)) |i| {
                self.vp.playing = false;
                self.seek(s.keyframes[i].t_sec);
                if (self.selected_key != null) self.selected_key = i;
            },
            .reset => |p| {
                self.session.checkpoint("Reset to default");
                _ = self.paramSet(p, self.spec(p).default);
            },
            .anim_key => |p| if (params.spec(p).anim) |field| {
                const was_animated = edit_mod.isAnimated(s, field);
                self.session.checkpoint("Store a value on a keyframe");
                if (edit_mod.setAnimatedValue(&self.session, field, self.vp.playhead_sec, self.paramGet(p))) |res| {
                    self.selected_key = res.key_index;
                    self.selected_stem = null;
                    if (!was_animated) {
                        self.setNotice(true, "{s} now changes over time. Each keyframe can hold its own value", .{params.spec(p).label});
                    } else if (res.inserted) {
                        self.noticeKeyAdded();
                    }
                } else |_| {
                    self.session.discardCheckpoint();
                }
            },
            .section_toggle => |sec| {
                const i = @backingInt(sec);
                self.section_user[i] = !self.sectionOpen(sec);
            },
            .subpixel => |which| {
                const name: []const u8 = switch (which) {
                    0 => "rgb_stripe",
                    1 => "oled_stripe",
                    else => "none",
                };
                if (!std.mem.eql(u8, s.surface.subpixel_layout, name)) {
                    self.session.checkpoint("Change pixel layout");
                    s.surface.subpixel_layout = name;
                    self.session.markDirty();
                }
            },
            .stem_select => |i| {
                self.selected_stem = i;
                self.selected_key = null;
            },
            .stem_mute => |i| {
                self.session.checkpoint("Mute or unmute a sound");
                params.toggleStemMute(&self.session, i) catch self.session.discardCheckpoint();
            },
            .stem_solo => |i| {
                // Solo is for listening only. It is never saved and never reaches the export.
                self.live_mix.toggleSolo(i);
                self.audio_seek_requested = true;
            },
            .ride_toggle => if (self.selected_stem) |i| {
                self.session.checkpoint("Turn camera ride on or off");
                params.toggleRide(&self.session, i) catch self.session.discardCheckpoint();
            },
            .add_score => {
                self.session.checkpoint("Add a soundtrack");
                const scored = stage_mod.makeScoredPreset(s.meta.name, .macro_reveal);
                s.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V2);
                s.audio = scored.audio;
                self.session.rebuild() catch {};
                self.session.markDirty();
                _ = self.live_mix.tick(&self.session.current, self.session.project_dir, self.session.plane_aspect, self.session.revision, true);
                self.audio_open = true;
                self.audio_seek_requested = true;
            },
            .export_toggle => {
                self.export_open = !self.export_open;
                self.menu = .none;
            },
            .export_start => self.startExport(),
            .export_cancel => self.export_job.cancel(),
            .export_close => {
                self.export_open = false;
                self.export_job.reset();
            },
            .export_reveal => self.revealExport(),
            .notice_undo => {
                self.notice = null;
                self.doUndo();
            },
            .notice_dismiss => self.notice = null,
        }
    }

    /// Whether an inspector section is unfolded. A keyframe or a sound takes the top of the
    /// panel when selected, so the sections it pushes down fold unless opened by hand.
    pub fn sectionOpen(self: *const StudioApp, sec: ui_mod.Section) bool {
        if (self.section_user[@backingInt(sec)]) |v| return v;
        if (self.selected_stem != null and self.audio_open) return false;
        if (self.selected_key != null) return sec == .lens;
        return true;
    }

    // -----------------------------------------------------------------------
    // Typing a number (`kiln-behaviors.TextEdit`)
    // -----------------------------------------------------------------------

    pub fn beginEdit(self: *StudioApp, p: Param) void {
        self.cancelEdit();
        var e = NumericEdit{ .param = p };
        var tmp: [32]u8 = undefined;
        const txt = params.formatForEdit(&tmp, self.spec(p), self.paramGet(p));
        e.ed.setText(self.allocator, txt) catch return;
        e.ed.selectAll();
        self.edit = e;
        self.ui_dirty = true;
    }

    pub fn cancelEdit(self: *StudioApp) void {
        if (self.edit) |*e| {
            e.deinit(self.allocator);
            self.edit = null;
            self.ui_dirty = true;
        }
    }

    pub fn commitEdit(self: *StudioApp) void {
        var e = self.edit orelse return;
        self.edit = null;
        defer e.deinit(self.allocator);
        self.ui_dirty = true;

        const sp = self.spec(e.param);
        const v = params.parseTyped(sp, e.text()) orelse return;
        if (@abs(v - self.paramGet(e.param)) < 1e-6) return;
        self.session.checkpoint("Type a value");
        const inserted = self.paramSet(e.param, v);
        if (inserted) self.noticeKeyAdded();
    }

    /// Filters UTF-8 text or paste payloads down to characters accepted by numeric fields
    /// and inserts them through `kiln-behaviors.TextEdit` (preserving caret & selection semantics).
    pub fn typeText(self: *StudioApp, bytes: []const u8) void {
        const e = &(self.edit orelse return);
        var filtered: [64]u8 = undefined;
        var n: usize = 0;
        for (bytes) |ch| {
            if (n >= filtered.len) break;
            switch (ch) {
                '0'...'9', '.', '-' => {
                    filtered[n] = ch;
                    n += 1;
                },
                ',' => {
                    filtered[n] = '.';
                    n += 1;
                },
                else => {},
            }
        }
        if (n == 0) return;
        _ = e.ed.insertText(self.allocator, filtered[0..n]) catch return;
        self.ui_dirty = true;
    }

    fn noticeKeyAdded(self: *StudioApp) void {
        const t = self.snappedTime(self.vp.playhead_sec);
        self.setNotice(true, "Added a keyframe at {d:.2} s to hold that change", .{t});
    }

    // -----------------------------------------------------------------------
    // Clipboard camera-pose copy/paste (`Ctrl+C` / `Ctrl+V`)
    // -----------------------------------------------------------------------

    const ClipboardPosePayload = struct {
        dolly_camera_pose: stage_mod.CameraPose,
    };

    /// Copies the selected keyframe's camera pose into internal state and returns JSON for OS clipboard.
    pub fn copyCameraPoseAlloc(self: *StudioApp, allocator: std.mem.Allocator) ?[]u8 {
        const kf = self.selectedKey() orelse return null;
        self.copied_pose = kf.camera;
        self.setNotice(false, "Copied camera pose from {s}", .{kf.id});
        const payload = ClipboardPosePayload{ .dolly_camera_pose = kf.camera };
        return std.json.Stringify.valueAlloc(allocator, payload, .{}) catch null;
    }

    /// Pastes a camera pose (from OS clipboard JSON or internal copy) onto the selected keyframe.
    pub fn pasteCameraPose(self: *StudioApp, clipboard_text: ?[]const u8) bool {
        const idx = self.selected_key orelse return false;
        const s = &self.session.current;
        if (idx >= s.keyframes.len) return false;

        var pose_opt: ?stage_mod.CameraPose = null;
        if (clipboard_text) |txt| {
            if (std.json.parseFromSlice(ClipboardPosePayload, self.allocator, txt, .{ .ignore_unknown_fields = true })) |parsed| {
                defer parsed.deinit();
                const cam = parsed.value.dolly_camera_pose;
                if (isFiniteVec3(cam.position) and isFiniteVec3(cam.target) and std.math.isFinite(cam.roll_deg)) {
                    pose_opt = cam;
                }
            } else |_| {}
            if (pose_opt == null) return false;
        }
        const pose = pose_opt orelse self.copied_pose orelse return false;

        self.session.checkpoint("Paste camera pose");
        const next = self.allocator.dupe(stage_mod.Keyframe, s.keyframes) catch {
            self.session.discardCheckpoint();
            return false;
        };
        defer self.allocator.free(next);
        next[idx].camera = pose;
        const prev = s.keyframes;
        s.keyframes = next;
        self.session.rebuild() catch {
            s.keyframes = prev;
            self.session.discardCheckpoint();
            return false;
        };
        self.session.markDirty();
        self.setNotice(true, "Pasted camera pose onto {s}", .{self.session.current.keyframes[idx].id});
        return true;
    }

    fn isFiniteVec3(v: [3]f32) bool {
        return std.math.isFinite(v[0]) and std.math.isFinite(v[1]) and std.math.isFinite(v[2]);
    }

    // -----------------------------------------------------------------------
    // Context-aware drag-and-drop (`Event.file_drop`)
    // -----------------------------------------------------------------------

    const DropKind = enum { image, video, audio, unsupported };

    fn classifyDropPath(path: []const u8) DropKind {
        const ext = std.Io.Dir.path.extension(path);
        if (std.ascii.eqlIgnoreCase(ext, ".png")) return .image;
        if (std.ascii.eqlIgnoreCase(ext, ".mp4") or
            std.ascii.eqlIgnoreCase(ext, ".mov") or
            std.ascii.eqlIgnoreCase(ext, ".m4v") or
            std.ascii.eqlIgnoreCase(ext, ".mkv") or
            std.ascii.eqlIgnoreCase(ext, ".webm")) return .video;
        if (std.ascii.eqlIgnoreCase(ext, ".wav") or
            std.ascii.eqlIgnoreCase(ext, ".mp3") or
            std.ascii.eqlIgnoreCase(ext, ".flac") or
            std.ascii.eqlIgnoreCase(ext, ".ogg") or
            std.ascii.eqlIgnoreCase(ext, ".m4a") or
            std.ascii.eqlIgnoreCase(ext, ".aac")) return .audio;
        return .unsupported;
    }

    fn deleteOrphanAsset(self: *const StudioApp, rel_path: []const u8) void {
        const io = safe_fs.defaultIo();
        const full = std.Io.Dir.path.join(self.allocator, &.{ self.session.project_dir, rel_path }) catch return;
        defer self.allocator.free(full);
        std.Io.Dir.cwd().deleteFile(io, full) catch {};
    }

    fn sanitizeStemName(buf: []u8, raw: []const u8) []const u8 {
        var n: usize = 0;
        for (raw) |ch| {
            if (n >= buf.len) break;
            if ((ch >= 'a' and ch <= 'z') or (ch >= '0' and ch <= '9') or ch == '_' or ch == '-') {
                buf[n] = ch;
                n += 1;
            } else if (ch >= 'A' and ch <= 'Z') {
                buf[n] = ch + 32;
                n += 1;
            } else if (ch == ' ' or ch == '.') {
                buf[n] = '_';
                n += 1;
            }
        }
        if (n == 0) {
            const fallback = "drop";
            @memcpy(buf[0..fallback.len], fallback);
            return buf[0..fallback.len];
        }
        return buf[0..n];
    }

    fn copyDroppedAssetIntoProject(self: *StudioApp, subdir: []const u8, src_path: []const u8, ext: []const u8) ![]u8 {
        const io = safe_fs.defaultIo();
        var sub = try safe_fs.ensureSubdirNoSymlink(self.session.project_dir, &.{subdir});
        defer sub.close(io);

        const base = std.Io.Dir.path.stem(src_path);
        var clean_buf: [48]u8 = undefined;
        const clean = sanitizeStemName(&clean_buf, base);

        // Pick a unique destination filename inside `<project>/<subdir>/`.
        var idx: usize = 0;
        var rel_path: []u8 = undefined;
        while (true) : (idx += 1) {
            const fname = if (idx == 0)
                try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ clean, ext })
            else
                try std.fmt.allocPrint(self.allocator, "{s}_{d}{s}", .{ clean, idx, ext });
            defer self.allocator.free(fname);
            const exists = if (sub.statFile(io, fname, .{ .follow_symlinks = false })) |_| true else |_| false;
            if (!exists) {
                rel_path = try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ subdir, fname });
                break;
            }
        }
        errdefer self.allocator.free(rel_path);

        const dst_full = try std.Io.Dir.path.join(self.allocator, &.{ self.session.project_dir, rel_path });
        defer self.allocator.free(dst_full);
        try safe_fs.ensureParentUnderProjectNoSymlink(self.allocator, self.session.project_dir, dst_full);

        const raw = try std.Io.Dir.cwd().readFileAlloc(io, src_path, self.allocator, .limited(256 * 1024 * 1024));
        defer self.allocator.free(raw);
        try stage_mod.writeBytesAtomic(dst_full, raw);
        return rel_path;
    }

    fn importDroppedAudio(self: *StudioApp, src_path: []const u8) ![]u8 {
        const io = safe_fs.defaultIo();
        var sub = try safe_fs.ensureSubdirNoSymlink(self.session.project_dir, &.{"audio"});
        defer sub.close(io);

        const base = std.Io.Dir.path.stem(src_path);
        var clean_buf: [48]u8 = undefined;
        const clean = sanitizeStemName(&clean_buf, base);

        var idx: usize = 0;
        var rel_path: []u8 = undefined;
        while (true) : (idx += 1) {
            const fname = if (idx == 0)
                try std.fmt.allocPrint(self.allocator, "{s}.wav", .{clean})
            else
                try std.fmt.allocPrint(self.allocator, "{s}_{d}.wav", .{ clean, idx });
            defer self.allocator.free(fname);
            const exists = if (sub.statFile(io, fname, .{ .follow_symlinks = false })) |_| true else |_| false;
            if (!exists) {
                rel_path = try std.fmt.allocPrint(self.allocator, "audio/{s}", .{fname});
                break;
            }
        }
        errdefer self.allocator.free(rel_path);

        const dst_full = try std.Io.Dir.path.join(self.allocator, &.{ self.session.project_dir, rel_path });
        defer self.allocator.free(dst_full);
        try safe_fs.ensureParentUnderProjectNoSymlink(self.allocator, self.session.project_dir, dst_full);

        // Native 48 kHz WAVs normalize straight to canonical 48 kHz f32 WAV without requiring ffmpeg;
        // MP3/FLAC/OGG/44.1 kHz files go through Dolly's ffmpeg 48 kHz f32 WAV import pipeline.
        if (wav_mod.readWavStereo48k(self.allocator, src_path)) |buf_val| {
            var buf = buf_val;
            defer buf.deinit(self.allocator);
            try wav_mod.writeWavF32(self.allocator, dst_full, &buf);
        } else |_| {
            _ = try wav_mod.importWithFfmpeg(self.allocator, src_path, dst_full);
        }
        return rel_path;
    }

    /// Context-aware file drop handler:
    /// - PNG/MP4 onto Picture (`stage.viewport`) -> replace active state's frame cleanly.
    /// - PNG/MP4 onto Screens lane -> copy into `frames/` and insert a `UiState` at `timeAtX(x)`.
    /// - WAV/MP3/FLAC onto Audio lane -> import via 48 kHz f32 WAV pipeline and append stem.
    pub fn handleFileDrop(self: *StudioApp, path: []const u8, x: f32, y: f32) void {
        const kind = classifyDropPath(path);
        if (kind == .unsupported) {
            self.setNotice(false, "Unsupported file type. Drop PNG/MP4 for screens or WAV/MP3/FLAC for sound.", .{});
            return;
        }

        const on_viewport = if (self.sem_ptr) |sem| blk: {
            if (sem.find("stage.viewport")) |vp_node| {
                break :blk vp_node.visible_bounds.containsPoint(x, y);
            }
            break :blk false;
        } else false;

        if (kind == .audio) {
            const rel = self.importDroppedAudio(path) catch {
                self.setNotice(false, "Could not import audio file.", .{});
                return;
            };
            defer self.allocator.free(rel);

            self.session.checkpoint("Import audio stem");
            const s = &self.session.current;
            const prev_schema = s.schema_version;
            const prev_audio = s.audio;
            var aud = s.audio orelse stage_mod.AudioSpec{ .master = .{} };
            const prev_stems = aud.stems orelse &.{};

            const stem_base = std.Io.Dir.path.stem(path);
            var id_buf: [48]u8 = undefined;
            const clean_id = sanitizeStemName(&id_buf, stem_base);
            const unique_id = self.uniqueStemId(prev_stems, clean_id) catch {
                self.session.discardCheckpoint();
                self.deleteOrphanAsset(rel);
                self.setNotice(false, "Could not add audio stem.", .{});
                return;
            };
            defer self.allocator.free(unique_id);

            const next_stems = self.allocator.alloc(stage_mod.AudioStem, prev_stems.len + 1) catch {
                self.session.discardCheckpoint();
                self.deleteOrphanAsset(rel);
                self.setNotice(false, "Could not add audio stem.", .{});
                return;
            };
            defer self.allocator.free(next_stems);
            @memcpy(next_stems[0..prev_stems.len], prev_stems);
            next_stems[prev_stems.len] = .{
                .id = unique_id,
                .label = stem_base,
                .source = .{ .wav = .{ .path = rel, .offset_sec = 0.0, .loop = false } },
            };
            s.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V2);
            aud.stems = next_stems;
            s.audio = aud;
            self.session.rebuild() catch {
                s.schema_version = prev_schema;
                s.audio = prev_audio;
                self.session.discardCheckpoint();
                self.deleteOrphanAsset(rel);
                self.setNotice(false, "Could not add audio stem (maximum 16 stems).", .{});
                return;
            };
            self.session.markDirty();
            self.session.flushSave() catch {};
            self.audio_open = true;
            self.selected_stem = self.session.current.audio.?.stems.?.len - 1;
            self.selected_key = null;
            self.setNotice(true, "Added audio stem {s}", .{stem_base});
            return;
        }

        // Image or video drop: copy into `<project>/frames/`.
        const ext = std.Io.Dir.path.extension(path);
        const rel = self.copyDroppedAssetIntoProject("frames", path, ext) catch {
            self.setNotice(false, "Could not copy dropped screen into frames/.", .{});
            return;
        };
        defer self.allocator.free(rel);

        const s = &self.session.current;
        if (on_viewport and s.states.len > 0) {
            const active_idx = @min(self.eval.next_state_idx, s.states.len - 1);
            self.session.checkpoint("Replace screen");
            const next_states = self.allocator.dupe(stage_mod.UiState, s.states) catch {
                self.session.discardCheckpoint();
                self.deleteOrphanAsset(rel);
                self.setNotice(false, "Could not replace screen.", .{});
                return;
            };
            defer self.allocator.free(next_states);
            next_states[active_idx].source = rel;
            const prev = s.states;
            s.states = next_states;
            self.session.rebuild() catch {
                s.states = prev;
                self.session.discardCheckpoint();
                self.deleteOrphanAsset(rel);
                self.setNotice(false, "Could not replace screen.", .{});
                return;
            };
            self.session.markDirty();
            self.session.flushSave() catch {};
            self.setNotice(true, "Replaced screen {s}", .{self.session.current.states[active_idx].id});
            return;
        }

        // Insert a new UiState at `timeAtX(x)` (or playhead if dropped outside timeline).
        const on_timeline = if (self.layout_ptr) |layout| blk: {
            if (ui_mod.rectOf(layout, clay_mod.id("tl.ruler.lane"))) |lane| {
                break :blk x >= lane.x and x <= lane.x + lane.w;
            }
            break :blk false;
        } else false;
        const drop_t = if (on_timeline) self.snappedTime(self.timeAtX(x)) else self.snappedTime(self.vp.playhead_sec);

        self.session.checkpoint("Add screen");
        const state_base = std.Io.Dir.path.stem(path);
        var sid_buf: [48]u8 = undefined;
        const clean_sid = sanitizeStemName(&sid_buf, state_base);
        const unique_sid = self.uniqueStateId(s.states, clean_sid) catch {
            self.session.discardCheckpoint();
            self.deleteOrphanAsset(rel);
            self.setNotice(false, "Could not add screen.", .{});
            return;
        };
        defer self.allocator.free(unique_sid);

        var insert_pos: usize = s.states.len;
        for (s.states, 0..) |st, i| {
            if (st.t_sec > drop_t) {
                insert_pos = i;
                break;
            }
        }
        const next_states = self.allocator.alloc(stage_mod.UiState, s.states.len + 1) catch {
            self.session.discardCheckpoint();
            self.deleteOrphanAsset(rel);
            self.setNotice(false, "Could not add screen.", .{});
            return;
        };
        defer self.allocator.free(next_states);
        @memcpy(next_states[0..insert_pos], s.states[0..insert_pos]);
        next_states[insert_pos] = .{
            .id = unique_sid,
            .label = state_base,
            .t_sec = drop_t,
            .source = rel,
        };
        @memcpy(next_states[insert_pos + 1 ..], s.states[insert_pos..]);
        const prev = s.states;
        s.states = next_states;
        self.session.rebuild() catch {
            s.states = prev;
            self.session.discardCheckpoint();
            self.deleteOrphanAsset(rel);
            self.setNotice(false, "Could not add screen.", .{});
            return;
        };
        self.session.markDirty();
        self.session.flushSave() catch {};
        self.setNotice(true, "Added screen {s} at {d:.2} s", .{ state_base, drop_t });
    }

    fn uniqueStateId(self: *StudioApp, states: []const stage_mod.UiState, base: []const u8) ![]u8 {
        var n: usize = 0;
        while (true) : (n += 1) {
            const cand = if (n == 0)
                try self.allocator.dupe(u8, base)
            else
                try std.fmt.allocPrint(self.allocator, "{s}_{d}", .{ base, n });
            var taken = false;
            for (states) |st| {
                if (std.mem.eql(u8, st.id, cand)) {
                    taken = true;
                    break;
                }
            }
            if (!taken) return cand;
            self.allocator.free(cand);
        }
    }

    fn uniqueStemId(self: *StudioApp, stems: []const stage_mod.AudioStem, base: []const u8) ![]u8 {
        var n: usize = 0;
        while (true) : (n += 1) {
            const cand = if (n == 0)
                try self.allocator.dupe(u8, base)
            else
                try std.fmt.allocPrint(self.allocator, "{s}_{d}", .{ base, n });
            var taken = false;
            for (stems) |st| {
                if (std.mem.eql(u8, st.id, cand)) {
                    taken = true;
                    break;
                }
            }
            if (!taken) return cand;
            self.allocator.free(cand);
        }
    }

    // -----------------------------------------------------------------------
    // Pointer, cursor, and keyboard (unified on SemanticTree v1)
    // -----------------------------------------------------------------------

    fn isViewportNode(id: []const u8) bool {
        return std.mem.eql(u8, id, "stage.viewport") or
            std.mem.eql(u8, id, "stage.camera_focus") or
            std.mem.eql(u8, id, "stage.loupe");
    }

    /// Topmost interactive semantic node at `(x, y)`, respecting scroll clipping, paint rank,
    /// and modal barriers (Kiln's `SemanticWriter` rotates `viewport_object` nodes to their owning
    /// viewport's paint rank and marks nodes behind modals occluded).
    fn hitInteractiveNode(self: *const StudioApp, x: f32, y: f32) ?*const semantics_mod.ResolvedNode {
        const sem = self.sem_ptr orelse return null;
        return sem.hitTest(x, y);
    }

    fn pointInsideOverlay(self: *const StudioApp, x: f32, y: f32) bool {
        const sem = self.sem_ptr orelse return false;
        const overlay_ids = [_][]const u8{ "presets.menu", "easing.menu", "export.panel", "notice" };
        for (overlay_ids) |oid| {
            if (sem.find(oid)) |node| {
                if (node.visible and !node.occluded and node.visible_bounds.containsPoint(x, y)) return true;
            }
        }
        return false;
    }

    fn viewportPointerBlockedCb(raw: *anyopaque, x: f32, y: f32) bool {
        const self: *StudioApp = @ptrCast(@alignCast(raw));
        return self.wantsPointer(x, y);
    }

    /// True when the studio's own controls should get this pointer press, rather than the
    /// picture underneath (click to focus, orbit).
    pub fn wantsPointer(self: *const StudioApp, x: f32, y: f32) bool {
        if (self.menu != .none or self.export_open or self.edit != null) return true;
        if (self.pointInsideOverlay(x, y)) return true;
        const node = self.hitInteractiveNode(x, y) orelse return false;
        if (isViewportNode(node.id)) return false;
        return ui_mod.actionFromSemId(node.id) != .none;
    }

    /// Cursor shape hint for `DesktopWindow.setCursor(...)` per hovered semantic role.
    pub fn desiredCursor(self: *const StudioApp, x: f32, y: f32) host_types.CursorShape {
        switch (self.drag) {
            .slider, .number, .scrub, .key_move => return .ew_resize,
            .none => {},
        }
        if (self.vp.dragging_orbit) return .grab;

        const node = self.hitInteractiveNode(x, y) orelse return .default;
        if (isViewportNode(node.id)) {
            return switch (self.vp.mode) {
                .film => .crosshair,
                .stage => .grab,
                .passes => .default,
            };
        }
        if (node.role == .input) {
            if (self.edit) |*e| {
                const act_target = ui_mod.actionFromSemId(node.id);
                if (act_target == .number and act_target.number.eql(e.param)) return .text;
            }
            return .text;
        }
        const action = ui_mod.actionFromSemId(node.id);
        return switch (action) {
            .slider, .scrub, .select_key => .ew_resize,
            .number => .text,
            .none, .block => .default,
            else => .pointer,
        };
    }

    pub fn isDragging(self: *const StudioApp) bool {
        return self.drag != .none;
    }

    pub fn isUserDragging(self: *const StudioApp) bool {
        return (self.drag != .none and self.drag_source == .user) or
            self.picture_drag or
            (self.vp.dragging_orbit and self.vp.orbit_source == .user);
    }

    fn timeAtX(self: *StudioApp, x: f32) f64 {
        const layout = self.layout_ptr orelse return 0.0;
        const lane = ui_mod.rectOf(layout, clay_mod.id("tl.ruler.lane")) orelse return 0.0;
        const span = @max(1.0, lane.w - INSET * 2.0);
        const frac = std.math.clamp((x - lane.x - INSET) / span, 0.0, 1.0);
        return @as(f64, frac) * self.duration();
    }

    fn scrubTo(self: *StudioApp, x: f32) void {
        var t = self.snappedTime(self.timeAtX(x));
        const layout = self.layout_ptr orelse return;
        if (ui_mod.rectOf(layout, clay_mod.id("tl.ruler.lane"))) |lane| {
            const span = @max(1.0, lane.w - INSET * 2.0);
            const px_per_sec = span / @as(f32, @floatCast(@max(1e-6, self.duration())));
            for (self.session.current.keyframes) |kf| {
                const dx = @abs(@as(f32, @floatCast(kf.t_sec - self.timeAtX(x))) * px_per_sec);
                if (dx <= 5.0) t = kf.t_sec;
            }
        }
        self.vp.playing = false;
        self.seek(t);
    }

    fn pointerDown(self: *StudioApp, x: f32, y: f32, mods: host_types.Modifiers) void {
        self.shift_down = mods.shift;
        self.ui_dirty = true;

        const hit_node = self.hitInteractiveNode(x, y);
        const hit_action: Action = if (hit_node) |n| (if (isViewportNode(n.id)) .none else ui_mod.actionFromSemId(n.id)) else .none;

        // A click anywhere outside the active numeric field commits typing.
        if (self.edit) |*e| {
            const same_field = (hit_action == .number and hit_action.number.eql(e.param));
            if (same_field) return;
            self.commitEdit();
        }

        // Open modal menus/panels close on any click outside them, swallowing the click.
        if (self.menu != .none) {
            if (!self.pointInsideOverlay(x, y)) {
                self.menu = .none;
                return;
            }
        }
        if (self.export_open) {
            if (!self.pointInsideOverlay(x, y)) {
                self.export_open = false;
                return;
            }
        }

        const node = hit_node orelse return;
        if (isViewportNode(node.id)) return;
        const action = ui_mod.actionFromSemId(node.id);
        if (action == .none or action == .block) return;

        // Only assign focus on mouse click for non-slider controls so clicking a slider does not
        // hijack Left/Right frame stepping; keyboard Tab / semantic focus still focuses sliders.
        if (node.actions.focus and action != .slider) {
            self.setFocusedId(node.id);
            self.focus_visible = false;
        }

        const now = self.clock_sec;
        const id_hash = std.hash.Wyhash.hash(0xD011_C11C, node.id);
        const double = id_hash == self.last_down_hash and now >= self.last_down_sec and (now - self.last_down_sec) < 0.4;
        self.last_down_hash = id_hash;
        self.last_down_sec = now;

        const full_rect = ui_mod.Rect.fromBounds(node.bounds);
        switch (action) {
            .slider => |p| {
                const sp = self.spec(p);
                const cur_frac = params.toFrac(sp, self.paramGet(p));
                var st = behaviors.SliderState.init(0.0, 1.0, cur_frac, 0.0);
                const before_undo = self.session.undo_stack.items.len;
                self.session.checkpointWithSource("Change a setting", self.active_input_source);
                const expected_undo = if (self.session.undo_stack.items.len > before_undo or before_undo == watcher_mod.StageSession.HISTORY_MAX)
                    self.session.undo_stack.items.len
                else
                    0;
                _ = st.beginDrag(x, full_rect.x, @max(1.0, full_rect.w));
                const inserted = self.paramSet(p, params.fromFrac(sp, st.value));
                if (inserted) self.noticeKeyAdded();
                self.drag_source = self.active_input_source;
                self.drag = .{ .slider = .{
                    .param = p,
                    .state = st,
                    .track_x = full_rect.x,
                    .track_w = @max(1.0, full_rect.w),
                    .last_x = x,
                    .used_fine = false,
                    .expected_undo_len = expected_undo,
                } };
            },
            .number => |p| {
                self.drag_source = self.active_input_source;
                self.drag = .{ .number = .{ .param = p, .start_x = x, .last_x = x, .value = self.paramGet(p) } };
            },
            .reset => |p| if (double) self.perform(.{ .reset = p }),
            .scrub => {
                self.drag_source = self.active_input_source;
                self.drag = .scrub;
                self.scrubTo(x);
            },
            .select_key => |i| {
                self.selectKey(i);
                self.drag_source = self.active_input_source;
                self.drag = .{ .key_move = .{ .idx = i, .start_x = x } };
            },
            .stem_select => |i| {
                self.perform(.{ .stem_select = i });
                self.drag_source = self.active_input_source;
                self.drag = .scrub;
                self.scrubTo(x);
            },
            else => |a| self.perform(a),
        }
    }

    fn pointerMove(self: *StudioApp, x: f32) void {
        switch (self.drag) {
            .none => {},
            .slider => |*d| {
                if (self.shift_down) {
                    d.used_fine = true;
                    const dx_norm = (x - d.last_x) / d.track_w;
                    // Continuous SliderState.nudge uses 1% of span / fine_divisor(10), so *100 gives 1/10th tracking.
                    _ = d.state.nudge(dx_norm * 100.0, true);
                } else if (d.used_fine) {
                    const dx_norm = (x - d.last_x) / d.track_w;
                    _ = d.state.setNormalized(d.state.value + dx_norm);
                } else {
                    _ = d.state.updateDrag(x, d.track_x, d.track_w);
                }
                d.last_x = x;
                const inserted = self.paramSet(d.param, params.fromFrac(self.spec(d.param), d.state.value));
                if (inserted) self.noticeKeyAdded();
            },
            .number => |*d| {
                if (!d.moved and @abs(x - d.start_x) < 3.0) return;
                if (!d.moved) {
                    d.moved = true;
                    d.last_x = x;
                    const before_undo = self.session.undo_stack.items.len;
                    self.session.checkpoint("Change a setting");
                    d.expected_undo_len = if (self.session.undo_stack.items.len > before_undo or before_undo == watcher_mod.StageSession.HISTORY_MAX)
                        self.session.undo_stack.items.len
                    else
                        0;
                }
                const sp = self.spec(d.param);
                const gear: f32 = if (self.shift_down) 0.1 else 1.0;
                d.value = std.math.clamp(d.value + (x - d.last_x) * params.dragStep(sp) * gear, sp.min, sp.max);
                d.last_x = x;
                const inserted = self.paramSet(d.param, d.value);
                if (inserted) self.noticeKeyAdded();
            },
            .scrub => self.scrubTo(x),
            .key_move => |*d| {
                if (!d.moved and @abs(x - d.start_x) < 4.0) return;
                if (!d.moved) {
                    d.moved = true;
                    const before_undo = self.session.undo_stack.items.len;
                    self.session.checkpoint("Move keyframe");
                    d.expected_undo_len = if (self.session.undo_stack.items.len > before_undo or before_undo == watcher_mod.StageSession.HISTORY_MAX)
                        self.session.undo_stack.items.len
                    else
                        0;
                }
                edit_mod.moveKey(&self.session, d.idx, self.timeAtX(x)) catch {};
                if (d.idx < self.session.current.keyframes.len) self.seek(self.session.current.keyframes[d.idx].t_sec);
            },
        }
    }

    fn pointerUp(self: *StudioApp) void {
        const was = self.drag;
        self.drag = .none;
        switch (was) {
            .slider => |d_in| {
                var d = d_in;
                d.state.endDrag();
            },
            // A click on a number without dragging opens it for typing.
            .number => |d| if (!d.moved) self.beginEdit(d.param),
            else => {},
        }
    }

    /// Cancels an active drag (e.g. Escape while dragging a slider) and restores pre-drag state cleanly.
    fn cancelDrag(self: *StudioApp) bool {
        switch (self.drag) {
            .none => return false,
            .slider => |*d| {
                const expected = d.expected_undo_len;
                _ = d.state.cancelDrag();
                self.drag = .none;
                self.rollbackDragCheckpoint(expected);
                return true;
            },
            .number => |d| {
                self.drag = .none;
                if (d.moved) self.rollbackDragCheckpoint(d.expected_undo_len);
                return true;
            },
            .key_move => |d| {
                self.drag = .none;
                if (d.moved) self.rollbackDragCheckpoint(d.expected_undo_len);
                return true;
            },
            .scrub => {
                self.drag = .none;
                return true;
            },
        }
    }

    fn rollbackDragCheckpoint(self: *StudioApp, expected_undo_len: usize) void {
        if (expected_undo_len == 0 or self.session.undo_stack.items.len != expected_undo_len) return;
        if (self.session.undo() != null) {
            if (self.session.redo_stack.pop()) |e| self.allocator.free(e.bytes);
            self.afterHistory();
        }
    }

    fn stepTabFocus(self: *StudioApp, reverse: bool) void {
        const sem = self.sem_ptr orelse return;
        // Start from the active modal barrier so large timelines can never push modals past the ring cap.
        const start_idx = sem.modal_barrier_index orelse 0;
        var ring_buf: [256]behaviors.FocusItem = undefined;
        var len: usize = 0;
        for (sem.nodes.items[start_idx..]) |node| {
            if (len >= ring_buf.len) break;
            if (node.modal and node.visible) {
                ring_buf[len] = .{ .id = node.id, .focusable = false, .modal = true };
                len += 1;
            } else if (node.actions.focus and !isViewportNode(node.id)) {
                ring_buf[len] = .{ .id = node.id, .focusable = true, .disabled = node.disabled };
                len += 1;
            }
        }
        if (behaviors.TabFocusOrder.step(ring_buf[0..len], self.focusedId(), reverse)) |next_id| {
            self.setFocusedId(next_id);
            self.focus_visible = true;
            self.ensureFocusedVisible();
        }
    }

    fn handleMenuKey(self: *StudioApp, key: host_types.Key) void {
        switch (key) {
            .escape => {
                self.menu = .none;
                self.ui_dirty = true;
            },
            .up => {
                _ = self.menu_nav.move(-1);
                self.ui_dirty = true;
            },
            .down => {
                _ = self.menu_nav.move(1);
                self.ui_dirty = true;
            },
            .home => {
                _ = self.menu_nav.first();
                self.ui_dirty = true;
            },
            .end => {
                _ = self.menu_nav.last();
                self.ui_dirty = true;
            },
            .enter, .space => {
                if (self.menu_nav.commitActive()) |idx| {
                    switch (self.menu) {
                        .presets => if (idx < PRESETS.len) self.applyPreset(PRESETS[idx].kind),
                        .easing => if (idx < EASINGS.len) self.perform(.{ .easing_pick = EASINGS[idx] }),
                        .none => {},
                    }
                }
            },
            else => {
                // Letter typeahead through `kiln-behaviors.ListNav.typeahead`.
                const ki = @backingInt(key);
                if (ki >= @backingInt(host_types.Key.a) and ki <= @backingInt(host_types.Key.z)) {
                    const ch: u8 = @intCast('a' + (ki - @backingInt(host_types.Key.a)));
                    if (self.clock_sec - self.typeahead_last_sec > 0.8 or self.typeahead_len >= self.typeahead_buf.len) {
                        self.typeahead_len = 0;
                    }
                    self.typeahead_buf[self.typeahead_len] = ch;
                    self.typeahead_len += 1;
                    self.typeahead_last_sec = self.clock_sec;
                    const prefix = self.typeahead_buf[0..self.typeahead_len];
                    switch (self.menu) {
                        .presets => {
                            var labels: [PRESETS.len][]const u8 = undefined;
                            for (PRESETS, 0..) |p, i| labels[i] = p.name;
                            _ = self.menu_nav.typeahead(&labels, prefix);
                            self.ui_dirty = true;
                        },
                        .easing => {
                            var labels: [EASINGS.len][]const u8 = undefined;
                            for (EASINGS, 0..) |ek, i| labels[i] = easingName(ek);
                            _ = self.menu_nav.typeahead(&labels, prefix);
                            self.ui_dirty = true;
                        },
                        .none => {},
                    }
                }
            },
        }
    }

    fn escape(self: *StudioApp) void {
        if (self.cancelDrag()) return;
        if (self.menu != .none) {
            self.menu = .none;
        } else if (self.export_open) {
            self.export_open = false;
        } else if (self.notice != null) {
            self.notice = null;
        } else if (self.focused_id_len > 0) {
            self.setFocusedId(null);
        } else {
            self.selected_key = null;
            self.selected_stem = null;
        }
        self.ui_dirty = true;
    }

    fn keyDown(self: *StudioApp, key: host_types.Key, mods: host_types.Modifiers) void {
        self.shift_down = mods.shift;
        self.ui_dirty = true;

        // Active `kiln-behaviors.TextEdit` numeric input owns keys until Enter/Tab/Escape.
        if (self.edit) |*e| {
            if (mods.ctrl or mods.super) {
                switch (key) {
                    .a => e.ed.selectAll(),
                    else => {},
                }
                return;
            }
            switch (key) {
                .enter => self.commitEdit(),
                .tab => {
                    self.commitEdit();
                    self.stepTabFocus(mods.shift);
                },
                .escape => self.cancelEdit(),
                .backspace => _ = e.ed.backspace(),
                .delete => _ = e.ed.deleteForward(),
                .left => e.ed.moveLeft(mods.shift),
                .right => e.ed.moveRight(mods.shift),
                .home => e.ed.moveHome(mods.shift),
                .end => e.ed.moveEnd(mods.shift),
                else => {},
            }
            return;
        }

        // While dragging, only Escape (cancel drag) is allowed; swallow other shortcuts so undo/redo
        // history can never diverge from the active drag checkpoint.
        if (self.drag != .none) {
            if (key == .escape) _ = self.cancelDrag();
            return;
        }

        // Open Presets / Easing menus route navigation to `ListNav` (and Tab inside modal).
        if (self.menu != .none) {
            if (key == .tab) {
                self.stepTabFocus(mods.shift);
                return;
            }
            self.handleMenuKey(key);
            return;
        }

        // Tab / Shift+Tab focus ring (`TabFocusOrder`, honoring modal barriers).
        if (key == .tab) {
            self.stepTabFocus(mods.shift);
            return;
        }

        if (mods.ctrl or mods.super) {
            switch (key) {
                .z => if (mods.shift) self.doRedo() else self.doUndo(),
                .y => self.doRedo(),
                .e => self.perform(.export_toggle),
                .c => if (self.copyCameraPoseAlloc(self.allocator)) |tmp| self.allocator.free(tmp),
                .v => _ = self.pasteCameraPose(null),
                else => {},
            }
            return;
        }

        // Focused control keyboard handling: verify the node is still visible, unoccluded, and enabled.
        if (self.focusedId()) |fid| {
            const live_focused = if (self.sem_ptr) |sem| blk: {
                const n = sem.find(fid) orelse break :blk false;
                break :blk n.visible and !n.occluded and !n.disabled;
            } else false;
            if (!live_focused) {
                self.setFocusedId(null);
            } else {
                const focused_act = ui_mod.actionFromSemId(fid);
                if (focused_act == .slider and (key == .left or key == .right or key == .minus or key == .equals)) {
                    const p = focused_act.slider;
                    const sp = self.spec(p);
                    var st = behaviors.SliderState.init(0.0, 1.0, params.toFrac(sp, self.paramGet(p)), 0.0);
                    const dir: f32 = if (key == .right or key == .equals) 1.0 else -1.0;
                    if (st.nudge(dir * 2.0, mods.shift)) {
                        self.session.checkpoint("Change a setting");
                        const inserted = self.paramSet(p, params.fromFrac(sp, st.value));
                        if (inserted) self.noticeKeyAdded();
                    }
                    return;
                }
                if (key == .enter and !self.export_open) {
                    switch (focused_act) {
                        .number => |p| {
                            self.beginEdit(p);
                            return;
                        },
                        .none, .block, .slider, .scrub => {},
                        else => {
                            self.perform(focused_act);
                            return;
                        },
                    }
                }
            }
        }

        switch (key) {
            .escape => self.escape(),
            .space, .media_play_pause => self.perform(.play_toggle),
            .media_play => if (!self.vp.playing) self.perform(.play_toggle),
            .media_pause => if (self.vp.playing) self.perform(.play_toggle),
            .media_stop => self.perform(.to_start),
            .media_rewind => self.stepFrames(-10),
            .media_fast_forward => self.stepFrames(10),
            .num1 => self.vp.mode = .film,
            .num2 => self.vp.mode = .stage,
            .num3 => self.vp.mode = .passes,
            .num4 => self.perform(.audio_toggle),
            .left, .comma => self.stepFrames(if (mods.shift) -10 else -1),
            .right, .period => self.stepFrames(if (mods.shift) 10 else 1),
            .home => self.perform(.to_start),
            .end => {
                self.vp.playing = false;
                self.seek(self.duration());
            },
            .up, .page_up, .left_bracket => self.perform(.{ .key_jump = -1 }),
            .down, .page_down, .right_bracket => self.perform(.{ .key_jump = 1 }),
            .delete, .backspace => self.perform(.key_delete),
            .k => self.perform(.add_key),
            .l => if (mods.shift) self.perform(.loop_toggle) else self.perform(.loupe_toggle),
            .m => self.perform(.mute_toggle),
            .enter => if (self.export_open and !self.export_job.isRunning()) self.perform(.export_start),
            else => {},
        }
    }

    /// Wheel over the settings panel scrolls it via `kiln-behaviors.ScrollState`.
    /// Returns false when the wheel is not ours.
    pub fn wheel(self: *StudioApp, x: f32, y: f32, dy: f32) bool {
        const layout = self.layout_ptr orelse return false;
        const panel = ui_mod.rectOf(layout, clay_mod.id("inspector")) orelse return false;
        if (!panel.contains(x, y)) return false;
        const content = ui_mod.rectOf(layout, clay_mod.id("inspector.content")) orelse return true;
        self.inspector_scroll.setExtents(panel.w, panel.h, content.w, content.h);
        _ = self.inspector_scroll.scrollBy(0.0, -dy * 24.0);
        self.inspector_scroll.addImpulse(0.0, -dy * 140.0);
        self.ui_dirty = true;
        return true;
    }

    // -----------------------------------------------------------------------
    // Unified `AppCallbacks.on_action` (CpuDriver & future Phase 4 kiln-agent)
    // -----------------------------------------------------------------------

    fn paramFromActionTarget(target: []const u8) ?Param {
        if (std.mem.startsWith(u8, target, "num.")) return params.fromSemId(target["num.".len..]);
        return params.fromSemId(target);
    }

    fn paramActionTargetAvailable(self: *const StudioApp, p: Param) ?[]const u8 {
        return switch (p) {
            .look => null,
            .stem => |id| switch (id) {
                .master_lufs, .master_ceiling, .master_fade => if (self.session.current.audio != null) null else "no_audio",
                else => if (self.selected_stem != null) null else "no_stem_selected",
            },
            .key_time, .key_pos, .key_target, .key_roll, .key_focus_u, .key_focus_v => if (self.selectedKey() != null) null else "no_keyframe_selected",
        };
    }

    fn parseBoundedIndex(act_in: kiln.headless.driver.SemanticAction, max_exclusive: usize) ?usize {
        if (act_in.value) |v| {
            const idx = std.fmt.parseUnsigned(usize, v, 10) catch return null;
            return if (idx < max_exclusive) idx else null;
        }
        if (act_in.delta) |d| {
            if (!std.math.isFinite(d) or d < 0.0) return null;
            const rounded = @round(d);
            if (rounded >= @as(f32, @floatFromInt(max_exclusive))) return null;
            return @intFromFloat(rounded);
        }
        return null;
    }

    fn onActionCb(raw: *anyopaque, act_in: kiln.headless.driver.SemanticAction) kiln.headless.driver.ActionResult {
        const self: *StudioApp = @ptrCast(@alignCast(raw));
        if (act_in.source == .agent and self.isUserDragging()) {
            return .{ .err = "action_refused" };
        }
        const prev_source = self.active_input_source;
        self.active_input_source = act_in.source;
        defer self.active_input_source = prev_source;
        self.ui_dirty = true;

        // Standard semantic verbs
        if (std.mem.eql(u8, act_in.action, "focus")) {
            if (act_in.target.len == 0) return .{ .err = "missing_target" };
            self.setFocusedId(act_in.target);
            self.focus_visible = true;
            self.ensureFocusedVisible();
            return .ok;
        }
        if (std.mem.eql(u8, act_in.action, "click")) {
            const action = ui_mod.actionFromSemId(act_in.target);
            if (action == .none) return .{ .err = "unknown_target" };
            self.perform(action);
            return .ok;
        }
        if (std.mem.eql(u8, act_in.action, "text")) {
            const p = paramFromActionTarget(act_in.target) orelse return .{ .err = "unknown_target" };
            if (self.paramActionTargetAvailable(p)) |err_code| return .{ .err = err_code };
            const txt = act_in.value orelse return .{ .err = "missing_text" };
            const sp = self.spec(p);
            // Parse & validate payload directly first so non-numeric strings fail cleanly instead
            // of keeping the pre-filled TextEdit value.
            const v = params.parseTyped(sp, txt) orelse return .{ .err = "invalid_number" };
            self.cancelEdit();
            if (@abs(v - self.paramGet(p)) >= 1e-6) {
                self.session.checkpointWithSource("Type a value", act_in.source);
                const inserted = self.paramSet(p, v);
                if (inserted) self.noticeKeyAdded();
            }
            return .ok;
        }
        if (std.mem.eql(u8, act_in.action, "adjust")) {
            const p = paramFromActionTarget(act_in.target) orelse return .{ .err = "unknown_target" };
            if (self.paramActionTargetAvailable(p)) |err_code| return .{ .err = err_code };
            const sp = self.spec(p);
            const next_val: f32 = if (act_in.value) |txt|
                params.parseTyped(sp, txt) orelse return .{ .err = "invalid_number" }
            else if (act_in.delta) |d| blk: {
                if (!std.math.isFinite(d)) return .{ .err = "invalid_delta" };
                var st = behaviors.SliderState.init(sp.min, sp.max, self.paramGet(p), 0.0);
                _ = st.setValue(st.value + d);
                break :blk st.value;
            } else return .{ .err = "missing_delta" };
            if (@abs(next_val - self.paramGet(p)) >= 1e-6) {
                self.session.checkpointWithSource("Change a setting", act_in.source);
                const inserted = self.paramSet(p, next_val);
                if (inserted) self.noticeKeyAdded();
            }
            return .ok;
        }

        // Core Studio domain actions (shared by CpuDriver & Phase 4 kiln-agent)
        if (std.mem.eql(u8, act_in.action, "seek")) {
            const t_sec: f64 = if (act_in.value) |txt|
                std.fmt.parseFloat(f64, txt) catch return .{ .err = "invalid_time" }
            else if (act_in.delta) |d|
                @as(f64, d)
            else
                return .{ .err = "missing_time" };
            if (!std.math.isFinite(t_sec)) return .{ .err = "invalid_time" };
            self.vp.playing = false;
            self.seek(t_sec);
            return .ok;
        }
        if (std.mem.eql(u8, act_in.action, "play")) {
            if (!self.vp.playing) self.perform(.play_toggle);
            return .ok;
        }
        if (std.mem.eql(u8, act_in.action, "pause")) {
            if (self.vp.playing) self.perform(.play_toggle);
            return .ok;
        }
        if (std.mem.eql(u8, act_in.action, "toggle_play")) {
            self.perform(.play_toggle);
            return .ok;
        }
        if (std.mem.eql(u8, act_in.action, "undo")) {
            self.doUndo();
            return .ok;
        }
        if (std.mem.eql(u8, act_in.action, "redo")) {
            self.doRedo();
            return .ok;
        }
        if (std.mem.eql(u8, act_in.action, "add_key")) {
            self.perform(.add_key);
            return .ok;
        }
        if (std.mem.eql(u8, act_in.action, "delete_key")) {
            self.perform(.key_delete);
            return .ok;
        }
        if (std.mem.eql(u8, act_in.action, "duplicate_key")) {
            self.perform(.key_duplicate);
            return .ok;
        }
        if (std.mem.eql(u8, act_in.action, "select_key")) {
            if (act_in.value == null and act_in.delta == null) return .{ .err = "missing_index" };
            const idx = parseBoundedIndex(act_in, self.session.current.keyframes.len) orelse return .{ .err = "invalid_index" };
            self.selectKey(idx);
            return .ok;
        }
        if (std.mem.eql(u8, act_in.action, "apply_preset")) {
            const name = act_in.value orelse return .{ .err = "missing_preset" };
            const kind = stage_mod.PresetKind.fromString(name) catch return .{ .err = "unknown_preset" };
            self.applyPreset(kind);
            return .ok;
        }
        if (std.mem.eql(u8, act_in.action, "set_mode")) {
            const name = act_in.value orelse return .{ .err = "missing_mode" };
            const mode = std.meta.stringToEnum(pipe_mod.RenderMode, name) orelse return .{ .err = "unknown_mode" };
            self.perform(.{ .set_view = mode });
            return .ok;
        }
        if (std.mem.eql(u8, act_in.action, "toggle_camera")) {
            self.perform(.camera_toggle);
            return .ok;
        }
        if (std.mem.eql(u8, act_in.action, "toggle_audio")) {
            self.perform(.audio_toggle);
            return .ok;
        }
        if (std.mem.eql(u8, act_in.action, "toggle_loop")) {
            self.perform(.loop_toggle);
            return .ok;
        }
        if (std.mem.eql(u8, act_in.action, "toggle_mute")) {
            self.perform(.mute_toggle);
            return .ok;
        }
        if (std.mem.eql(u8, act_in.action, "select_stem") or
            std.mem.eql(u8, act_in.action, "mute_stem") or
            std.mem.eql(u8, act_in.action, "solo_stem"))
        {
            if (act_in.value == null and act_in.delta == null) return .{ .err = "missing_index" };
            const stem_count = if (self.session.current.audio) |a| (if (a.stems) |st| st.len else 0) else 0;
            const idx = parseBoundedIndex(act_in, @min(stem_count, live_mix_mod.MAX_STUDIO_STEMS)) orelse return .{ .err = "invalid_index" };
            if (std.mem.eql(u8, act_in.action, "select_stem")) {
                self.perform(.{ .stem_select = idx });
            } else if (std.mem.eql(u8, act_in.action, "mute_stem")) {
                self.perform(.{ .stem_mute = idx });
            } else {
                self.perform(.{ .stem_solo = idx });
            }
            return .ok;
        }
        if (std.mem.eql(u8, act_in.action, "toggle_loupe")) {
            self.perform(.loupe_toggle);
            return .ok;
        }
        if (std.mem.eql(u8, act_in.action, "set_loupe")) {
            if (act_in.value) |txt| {
                const trimmed = std.mem.trim(u8, txt, " \t");
                if (std.ascii.eqlIgnoreCase(trimmed, "false") or std.ascii.eqlIgnoreCase(trimmed, "off")) {
                    self.vp.loupe_enabled = false;
                    return .ok;
                }
                if (std.ascii.eqlIgnoreCase(trimmed, "true") or std.ascii.eqlIgnoreCase(trimmed, "on")) {
                    self.vp.loupe_enabled = true;
                    self.vp.mode = .film;
                    return .ok;
                }
            }
            // Validate the whole request before committing anything: agent-batch rollback restores
            // the stage, not `vp.loupe_enabled` / `vp.mode`, so a refused aim must change nothing.
            var next_uv: ?[2]f32 = null;
            if (act_in.args.len >= 3 and std.mem.eql(u8, act_in.args[0], "virtual_px")) {
                const vx = std.fmt.parseFloat(f32, act_in.args[1]) catch return .{ .err = "invalid_virtual_px" };
                const vy = std.fmt.parseFloat(f32, act_in.args[2]) catch return .{ .err = "invalid_virtual_px" };
                const eval = self.vp.currentEval();
                // Aim in the aspect the loupe telemetry measures: Studio's picture live (and in
                // `--record`), the film's `meta.resolution` under `dolly mcp --headless`.
                const aim_aspect = if (self.loupe_in_film_aspect) vp_bridge.filmAspect(&self.session.current) else self.vp.last_vp_aspect;
                const proj = vp_bridge.projectVirtualPx(
                    &self.session.current,
                    &eval,
                    self.vp.plane_aspect,
                    aim_aspect,
                    .{ vx, vy },
                ) catch |err| return .{ .err = switch (err) {
                    error.InvalidVirtualPx => "invalid_virtual_px",
                    error.VirtualPxOutOfBounds => "virtual_px_out_of_bounds",
                    error.TargetBehindCamera => "target_behind_camera",
                } };
                if (!proj.in_viewport) return .{ .err = "target_out_of_frame" };
                next_uv = proj.viewport_uv;
            } else if (act_in.args.len >= 2) {
                next_uv = parseLoupeUv(act_in.args[0], act_in.args[1]) catch |err| return .{ .err = loupeUvErrCode(err) };
            } else if (act_in.value) |txt| {
                var it = std.mem.splitScalar(u8, txt, ',');
                const us = it.next() orelse return .{ .err = "invalid_uv" };
                const vs = it.next() orelse return .{ .err = "invalid_uv" };
                next_uv = parseLoupeUv(us, vs) catch |err| return .{ .err = loupeUvErrCode(err) };
            }
            self.vp.loupe_enabled = true;
            self.vp.mode = .film;
            if (next_uv) |uv| self.vp.loupe_uv = uv;
            return .ok;
        }
        if (std.mem.eql(u8, act_in.action, "export_start")) {
            if (self.recording or self.isAnyExportRunning()) return .{ .err = "action_refused" };
            self.perform(.export_start);
            return .ok;
        }
        if (std.mem.eql(u8, act_in.action, "export_cancel")) {
            self.perform(.export_cancel);
            return .ok;
        }

        return .{ .err = "action_not_handled" };
    }

    /// Parses a `set_loupe` viewport UV. Out-of-range values are an error, never clamped.
    fn parseLoupeUv(us: []const u8, vs: []const u8) error{ InvalidUv, UvOutOfBounds }![2]f32 {
        const u = std.fmt.parseFloat(f32, std.mem.trim(u8, us, " ")) catch return error.InvalidUv;
        const v = std.fmt.parseFloat(f32, std.mem.trim(u8, vs, " ")) catch return error.InvalidUv;
        if (!std.math.isFinite(u) or !std.math.isFinite(v)) return error.InvalidUv;
        if (u < 0.0 or u > 1.0 or v < 0.0 or v > 1.0) return error.UvOutOfBounds;
        return .{ u, v };
    }

    fn loupeUvErrCode(err: error{ InvalidUv, UvOutOfBounds }) []const u8 {
        return switch (err) {
            error.InvalidUv => "invalid_uv",
            error.UvOutOfBounds => "uv_out_of_bounds",
        };
    }

    fn eventSource(ev: host_types.Event) host_types.InputSource {
        return switch (ev) {
            .pointer_move => |p| p.source,
            .pointer_down => |p| p.source,
            .pointer_up => |p| p.source,
            .wheel => |w| w.source,
            .key_down => |k| k.source,
            .key_up => |k| k.source,
            .text_input => |t| t.source,
            .paste => |p| p.source,
            else => .user,
        };
    }

    fn onEventCb(raw: *anyopaque, ev: host_types.Event) void {
        const self: *StudioApp = @ptrCast(@alignCast(raw));
        const src = eventSource(ev);
        if (src == .agent and self.isUserDragging()) return;
        const prev_src = self.active_input_source;
        self.active_input_source = src;
        defer self.active_input_source = prev_src;
        switch (ev) {
            .quit, .resize => {},
            .file_drop => |fd| self.handleFileDrop(fd.path, fd.x, fd.y),
            .window_focus => |wf| {
                if (!wf.focused) {
                    self.shift_down = false;
                    self.drag = .none;
                    self.picture_drag = false;
                    self.vp.dragging_orbit = false;
                }
            },
            .pointer_down => |p| self.pointerDown(p.x, p.y, p.mods),
            .pointer_move => |p| self.pointerMove(p.x),
            .pointer_up => self.pointerUp(),
            .key_down => |k| self.keyDown(k.key, k.mods),
            .key_up => |k| self.shift_down = k.mods.shift,
            .wheel => |w| _ = self.wheel(w.x, w.y, w.dy),
            .text_input => |ti| self.typeText(ti.text),
            .paste => |pa| {
                if (self.edit != null) {
                    self.typeText(pa.text);
                } else {
                    _ = self.pasteCameraPose(pa.text);
                }
            },
        }
    }

    // -----------------------------------------------------------------------
    // Per-frame update
    // -----------------------------------------------------------------------

    pub fn updateCb(raw: *anyopaque, dt: f32, time_secs: f64, _: u64) bool {
        const self: *StudioApp = @ptrCast(@alignCast(raw));
        self.clock_sec = time_secs;
        const reloaded = if (self.deterministic_headless) false else self.session.tick(false);
        if (reloaded) self.afterHistory();
        const bounced = self.live_mix.tickAt(&self.session.current, self.session.project_dir, self.session.plane_aspect, self.session.revision, time_secs, false);
        if (bounced) self.audio_seek_requested = true;
        const moving = self.vp.update(dt);
        const scrolling = self.inspector_scroll.step(dt);

        if (self.vp.focus_edit) |res| {
            self.vp.focus_edit = null;
            if (res.inserted) {
                self.selected_key = res.key_index;
                self.noticeKeyAdded();
            }
            self.ui_dirty = true;
        }

        const export_ended = self.export_job.poll();
        if (export_ended and self.export_job.getPhase() != .cancelled) self.export_open = true;

        var notice_live = false;
        if (self.notice) |*n| {
            if (time_secs < n.shown_sec) n.shown_sec = time_secs;
            const age = time_secs - n.shown_sec;
            if (age > n.life_sec) {
                self.notice = null;
                self.ui_dirty = true;
            } else {
                notice_live = true;
            }
        }

        if (moving or scrolling or reloaded or bounced or export_ended) self.ui_dirty = true;

        return moving or scrolling or reloaded or bounced or self.live_mix.dirty_bounce or
            self.live_mix.isBouncingAsync() or self.drag != .none or self.vp.dragging_orbit or
            self.export_job.isRunning() or export_ended or notice_live or self.edit != null;
    }

    // -----------------------------------------------------------------------
    // Layout
    // -----------------------------------------------------------------------

    fn computeMetrics(self: *StudioApp, w: f32, h: f32) Metrics {
        const want_dock = dock.height(self);
        const dock_h = @min(want_dock, @max(120.0, h - TOPBAR_H - 1.0 - 240.0));
        const show_levels = self.audio_open and self.live_mix.hasAudio() and w >= 1200.0;
        const levels_w: f32 = if (show_levels) LEVELS_W else 0.0;
        const viewer_w = @max(64.0, w - INSPECTOR_W - 1.0 - levels_w);
        const viewer_h = @max(64.0, h - TOPBAR_H - 1.0 - dock_h);

        var pic_w = viewer_w;
        var pic_h = @floor(pic_w * 9.0 / 16.0);
        if (pic_h > viewer_h) {
            pic_h = viewer_h;
            pic_w = @floor(pic_h * 16.0 / 9.0);
        }
        return .{
            .w = w,
            .h = h,
            .dock_h = dock_h,
            .levels_w = levels_w,
            .viewer_w = viewer_w,
            .viewer_h = viewer_h,
            .pic_x = @floor((viewer_w - pic_w) * 0.5),
            .pic_y = @floor((viewer_h - pic_h) * 0.5),
            .pic_w = pic_w,
            .pic_h = pic_h,
            .lane_w = @max(64.0, w - GUT),
        };
    }

    fn statusLine(self: *const StudioApp) struct { text: []const u8, color: ui_mod.Color } {
        const st = self.session.status_label;
        if (std.mem.eql(u8, st, "SYNCED")) return .{ .text = "Saved", .color = col.positive };
        if (std.mem.eql(u8, st, "EDITING")) return .{ .text = "Saving\u{2026}", .color = col.faint };
        if (std.mem.eql(u8, st, "RELOADED")) return .{ .text = "Reloaded: the file changed on disk", .color = col.positive };
        if (std.mem.eql(u8, st, "CONFLICT")) return .{ .text = "The file changed on disk, so that version was loaded", .color = col.anim };
        if (std.mem.eql(u8, st, "JSON ERR")) return .{ .text = "stage.json has a mistake in it. Showing the last good version", .color = col.negative };
        if (std.mem.eql(u8, st, "SAVE ERR")) return .{ .text = "Could not save", .color = col.negative };
        return .{ .text = st, .color = col.faint };
    }

    fn drawTopBar(self: *StudioApp, ui: *Ui, m: Metrics) void {
        const s = &self.session.current;
        const compact = m.w < 960.0;
        const very_narrow = m.w < 760.0;
        ui_mod.open(.{
            .id = clay_mod.id("topbar"),
            .layout = .{
                .sizing = .{ .width = ui_mod.fixed(m.w), .height = ui_mod.fixed(TOPBAR_H) },
                .padding = .{ .left = if (compact) 10 else 16, .right = if (compact) 8 else 12, .top = 0, .bottom = 0 },
                .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
            },
            .backgroundColor = col.surface,
        });

        ui_mod.open(.{ .layout = .{
            .sizing = .{ .width = ui_mod.grow(), .height = ui_mod.fit() },
            .childGap = if (compact) 6 else 9,
            .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
        } });
        clay_mod.text("DOLLY", .{ .textColor = col.text, .fontId = ui_mod.FONT_BOLD, .fontSize = 13, .letterSpacing = 1, .wrapMode = clay.CLAY_TEXT_WRAP_NONE });
        if (!compact) {
            ui_mod.label("/", col.faint);
            ui_mod.label(s.meta.name, col.ink2);
            ui_mod.gapW(6);
        }
        const status = self.statusLine();
        const status_id = clay_mod.id("project.status");
        ui_mod.open(.{
            .id = status_id,
            .layout = .{
                .sizing = .{ .width = ui_mod.fit(), .height = ui_mod.fit() },
                .childGap = 6,
                .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
            },
        });
        ui_mod.open(.{
            .layout = .{ .sizing = .{ .width = ui_mod.fixed(6), .height = ui_mod.fixed(6) } },
            .backgroundColor = status.color,
            .cornerRadius = clay_mod.cornerRadius(3),
        });
        ui_mod.close();
        if (!very_narrow) {
            ui_mod.label(status.text, col.muted);
        }
        ui_mod.close();
        ui.sem.annotate(status_id, .{ .id = "project.status", .role = .text, .label = "Project file", .value = status.text });
        ui_mod.close();

        const tabs_id = clay_mod.id("view.tabs");
        ui_mod.open(.{
            .id = tabs_id,
            .layout = .{
                .sizing = .{ .width = ui_mod.fit(), .height = ui_mod.fit() },
                .padding = clay_mod.paddingAll(2),
                .childGap = 2,
                .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
            },
            .backgroundColor = col.ground,
            .cornerRadius = clay_mod.cornerRadius(7),
            .border = .{ .color = col.line, .width = clay_mod.borderAll(1) },
        });
        _ = ui_mod.button(ui, "mode.film", "Film", .{ .style = .ghost, .role = .tab, .active = self.vp.mode == .film, .hint = "1", .pad_x = 11 });
        _ = ui_mod.button(ui, "mode.stage", "Stage", .{ .style = .ghost, .role = .tab, .active = self.vp.mode == .stage, .hint = "2", .pad_x = 11 });
        _ = ui_mod.button(ui, "mode.passes", "Passes", .{ .style = .ghost, .role = .tab, .active = self.vp.mode == .passes, .hint = "3", .pad_x = 11 });
        ui_mod.close();
        ui_mod.gapW(6);
        _ = ui_mod.button(ui, "view.loupe", "Loupe", .{
            .style = .plain,
            .role = .toggle,
            .active = self.vp.loupe_enabled,
            .hint = "L",
            .height = 26,
            .pad_x = 9,
            .sem_label = "Glass Witness Optical Loupe",
        });

        ui_mod.open(.{ .layout = .{
            .sizing = .{ .width = ui_mod.grow(), .height = ui_mod.fit() },
            .childGap = 4,
            .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_RIGHT, .y = clay.CLAY_ALIGN_Y_CENTER },
        } });
        self.drawAgentPolicyPill(ui);
        ui_mod.gapW(4);
        _ = ui_mod.button(ui, "history.undo", "Undo", .{ .style = .ghost, .disabled = !self.session.canUndo(), .height = 28 });
        _ = ui_mod.button(ui, "history.redo", "Redo", .{ .style = .ghost, .disabled = !self.session.canRedo(), .height = 28 });
        ui_mod.gapW(8);
        overlays.exportButton(self, ui);
        ui_mod.close();

        ui_mod.close();
        ui_mod.hrule(col.line);
    }

    fn drawAgentPolicyPill(self: *StudioApp, ui: *Ui) void {
        const eid = clay_mod.id("agent.policy");
        const hot = ui.hovered(eid);
        const focused = ui.isFocused("agent.policy");
        const ring = ui.showFocusRing("agent.policy");
        const is_co = self.agent_policy == .co_direct;
        ui_mod.open(.{
            .id = eid,
            .layout = .{
                .sizing = .{ .width = ui_mod.fit(), .height = ui_mod.fixed(26) },
                .padding = .{ .left = 9, .right = 9, .top = 0, .bottom = 0 },
                .childGap = 6,
                .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                .childAlignment = .{ .x = clay.CLAY_ALIGN_X_CENTER, .y = clay.CLAY_ALIGN_Y_CENTER },
            },
            .backgroundColor = if (hot) col.hover else col.ground,
            .cornerRadius = clay_mod.cornerRadius(13),
            .border = .{
                .color = if (ring) col.white else if (is_co) col.line else col.anim_dim,
                .width = clay_mod.borderAll(1),
            },
        });
        ui_mod.open(.{
            .layout = .{ .sizing = .{ .width = ui_mod.fixed(6), .height = ui_mod.fixed(6) } },
            .backgroundColor = if (is_co) col.positive else col.anim,
            .cornerRadius = clay_mod.cornerRadius(3),
        });
        ui_mod.close();
        ui_mod.text(self.agent_policy.label(), ui_mod.FONT_UI, 12, if (is_co) col.ink2 else col.anim);
        ui_mod.close();
        ui.sem.annotate(eid, .{
            .id = "agent.policy",
            .role = .toggle,
            .label = self.agent_policy.label(),
            .value = self.agent_policy.value(),
            .focused = focused,
            .actions = .{ .click = true, .focus = true },
        });
    }

    fn drawViewer(self: *StudioApp, ui: *Ui, m: Metrics) void {
        ui_mod.open(.{
            .id = clay_mod.id("viewer"),
            .layout = .{
                .sizing = .{ .width = ui_mod.fixed(m.viewer_w), .height = ui_mod.fixed(m.viewer_h) },
                .childAlignment = .{ .x = clay.CLAY_ALIGN_X_CENTER, .y = clay.CLAY_ALIGN_Y_CENTER },
            },
            .backgroundColor = col.ground,
        });

        const vp_id = clay_mod.id("stage.viewport");
        // Keep Ghost Reticle `CustomPass` `.dynamic` ONLY while visible so paused idle replay stays intact.
        // Do NOT include `ghost_reticle_active` in 3D `is_animating` so the 3D viewport stays `.keyed`!
        self.passes.reticle_pass.retention = if (self.vp.ghost_reticle_active) .dynamic else .retained;
        const is_animating = self.vp.playing or self.vp.dragging_orbit or self.vp.focus_override_active;
        const vp_elem = ui.layout.allocCustom(custom.CustomElement.gpuViewport(.{
            .id = 1,
            .hooks = self.vp.hooks(),
            .retention = if (is_animating) .dynamic else .{ .keyed = self.vp.contentKey() },
        }));
        ui_mod.open(.{
            .id = vp_id,
            .layout = .{ .sizing = .{ .width = ui_mod.fixed(m.pic_w), .height = ui_mod.fixed(m.pic_h) } },
            .custom = .{ .customData = vp_elem },
        });
        ui.sem.annotate(vp_id, .{
            .id = "stage.viewport",
            .role = .viewport,
            .label = "The picture",
            .value = @tagName(self.vp.mode),
            .actions = .{ .click = true, .drag = true },
        });
        ui_mod.close();

        overlays.pictureOverlays(self, ui, m);
        ui_mod.close();
    }

    pub fn layoutCb(raw: *anyopaque, layout: *clay_mod.LayoutContext, sem: *semantics_mod.SemanticTree) void {
        const self: *StudioApp = @ptrCast(@alignCast(raw));
        self.layout_ptr = layout;
        self.sem_ptr = sem;
        self.eval = self.vp.currentEval();
        if (self.selected_key) |i| {
            if (i >= self.session.current.keyframes.len) self.selected_key = null;
        }
        self.passes.beginLayout(self.session.project_dir, self.session.current.primaryStates(), self.session.sources_hash);

        const m = self.computeMetrics(layout.logical_w, layout.logical_h);
        self.metrics = m;
        var ui = Ui{
            .layout = layout,
            .sem = sem,
            .passes = &self.passes,
            .focused_id = self.focusedId(),
            .focus_visible = self.focus_visible,
        };

        ui_mod.open(.{
            .id = clay_mod.id("studio.root"),
            .layout = .{
                .sizing = .{ .width = ui_mod.fixed(m.w), .height = ui_mod.fixed(m.h) },
                .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
            },
            .backgroundColor = col.ground,
        });

        self.drawTopBar(&ui, m);

        ui_mod.open(.{
            .id = clay_mod.id("studio.main"),
            .layout = .{
                .sizing = .{ .width = ui_mod.fixed(m.w), .height = ui_mod.fixed(m.viewer_h) },
                .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
            },
        });
        self.drawViewer(&ui, m);
        if (m.levels_w > 0.0) inspector.drawLevels(self, &ui);
        inspector.draw(self, &ui);
        ui_mod.close();

        dock.draw(self, &ui, m);

        // Floating modal layers last so they draw and occlude above everything else.
        overlays.draw(self, &ui, m);

        ui_mod.close();
    }

    /// Attempts O(1) `replayPatched()` for meter / export progress updates when layout geometry
    /// is stable and `renderer.retainedFrameValid()`. Returns true if patched slots were updated.
    fn patchLiveProgressMeters(self: *const StudioApp, renderer: *kiln.gfx.renderer.Renderer) bool {
        var patched = false;
        if (self.live_mix.hasAudio()) {
            const levels = self.live_mix.levelsAt(self.vp.playhead_sec);
            const master_frac = if (self.muted) 0.0 else live_mix_mod.dbToMeterFrac(levels.master_db);
            if (renderer.findRectSlot(clay_mod.id("meter.mix.bar").id)) |slot| {
                renderer.patchRectFillFraction(slot, master_frac, ui_mod.colorU8(col.ink2));
                patched = true;
            }
            if (self.audio_open) {
                if (self.live_mix.bounced) |*b| {
                    const n = @min(levels.stem_count, b.stems.len);
                    var id_buf: [32]u8 = undefined;
                    for (0..n) |i| {
                        const sid = std.fmt.bufPrint(&id_buf, "meter.stem.{d}", .{i}) catch continue;
                        if (renderer.findRectSlot(clay_mod.id(sid).id)) |slot| {
                            const c = ui_mod.parseHex(b.stems[i].color) orelse col.stems[i % col.stems.len];
                            renderer.patchRectFillFraction(slot, live_mix_mod.dbToMeterFrac(levels.stem_db[i]), ui_mod.colorU8(c));
                            patched = true;
                        }
                    }
                    if (renderer.findRectSlot(clay_mod.id("meter.room").id)) |slot| {
                        renderer.patchRectFillFraction(slot, live_mix_mod.dbToMeterFrac(levels.reverb_db), ui_mod.colorU8(col.stems[3]));
                        patched = true;
                    }
                    if (renderer.findRectSlot(clay_mod.id("meter.master").id)) |slot| {
                        renderer.patchRectFillFraction(slot, live_mix_mod.dbToMeterFrac(levels.master_db), ui_mod.colorU8(col.white));
                        patched = true;
                    }
                }
            }
        }
        if (self.export_job.isRunning()) {
            const frac = self.export_job.fraction();
            if (renderer.findRectSlot(clay_mod.id("export.btn.progress").id)) |slot| {
                renderer.patchRectFillFraction(slot, frac, ui_mod.colorU8(col.white));
                patched = true;
            }
            if (renderer.findRectSlot(clay_mod.id("export.panel.progress").id)) |slot| {
                renderer.patchRectFillFraction(slot, frac, ui_mod.colorU8(col.white));
                patched = true;
            }
        }
        return patched;
    }
};

/// Shared human/scripted input router bridging `kiln.host.types.Event` into Clay pointer state,
/// `Renderer.routeViewportInputCheckedWithSource`, Glass Witness loupe tracking, and `StudioApp`.
/// Used identically by interactive `dolly open` and headless scripted `dolly open --record`.
pub const StudioInputRouter = struct {
    picture_drag: bool = false,
    last_mouse_x: f32 = 0.0,
    last_mouse_y: f32 = 0.0,

    pub fn dispatch(
        self: *StudioInputRouter,
        app: *StudioApp,
        layout: *clay_mod.LayoutContext,
        sem: *const semantics_mod.SemanticTree,
        renderer: *kiln.gfx.renderer.Renderer,
        ev: host_types.Event,
    ) void {
        switch (ev) {
            .quit => {},
            .resize => |r| {
                layout.setDimensions(r.logical_w, r.logical_h);
                app.ui_dirty = true;
            },
            .window_focus => |wf| {
                if (!wf.focused) {
                    self.picture_drag = false;
                    app.picture_drag = false;
                }
                StudioApp.onEventCb(app, ev);
                app.ui_dirty = true;
            },
            .pointer_move => |p| {
                self.last_mouse_x = p.x;
                self.last_mouse_y = p.y;
                layout.setPointerState(p.x, p.y, app.isDragging() or self.picture_drag);
                if (app.isDragging()) {
                    StudioApp.onEventCb(app, ev);
                    app.ui_dirty = true;
                } else if (renderer.routeViewportInputCheckedWithSource(layout, sem, .pointer_move, p.x, p.y, .{ p.dx, p.dy }, 0, 0, p.source)) {
                    app.ui_dirty = true;
                } else if (app.vp.loupe_enabled and app.vp.mode == .film) {
                    if (kiln.gfx.viewport.mapPointerToViewport(app.vp.last_logical, p.x, p.y)) |uv| {
                        app.vp.loupe_uv = uv;
                        app.ui_dirty = true;
                    }
                }
            },
            .pointer_down => |p| {
                self.last_mouse_x = p.x;
                self.last_mouse_y = p.y;
                layout.setPointerState(p.x, p.y, true);
                if (app.wantsPointer(p.x, p.y)) {
                    StudioApp.onEventCb(app, ev);
                } else {
                    StudioApp.onEventCb(app, ev);
                    if (renderer.routeViewportInputCheckedWithSource(layout, sem, .pointer_down, p.x, p.y, .{ 0, 0 }, @backingInt(p.button), @bitCast(p.mods), p.source)) {
                        self.picture_drag = true;
                        app.picture_drag = true;
                    }
                }
                app.ui_dirty = true;
            },
            .pointer_up => |p| {
                self.last_mouse_x = p.x;
                self.last_mouse_y = p.y;
                layout.setPointerState(p.x, p.y, false);
                if (self.picture_drag) {
                    _ = renderer.routeViewportInputCheckedWithSource(layout, sem, .pointer_up, p.x, p.y, .{ 0, 0 }, @backingInt(p.button), @bitCast(p.mods), p.source);
                    self.picture_drag = false;
                    app.picture_drag = false;
                }
                StudioApp.onEventCb(app, ev);
                app.ui_dirty = true;
            },
            .wheel => |w| {
                if (!app.wheel(w.x, w.y, w.dy)) {
                    _ = renderer.routeViewportInputCheckedWithSource(layout, sem, .wheel, w.x, w.y, .{ w.dx, w.dy }, 0, @bitCast(w.mods), w.source);
                }
                app.ui_dirty = true;
            },
            .key_down, .key_up, .text_input, .paste, .file_drop => {
                StudioApp.onEventCb(app, ev);
                app.ui_dirty = true;
            },
        }
    }
};

// ---------------------------------------------------------------------------
// Desktop window (`dolly open <dir>`) + occlusion-resilient loop policy
// ---------------------------------------------------------------------------

pub const SDL_WINDOW_OCCLUDED: u64 = 0x0000000000000004;
pub const SDL_WINDOW_HIDDEN: u64 = 0x0000000000000008;
pub const SDL_WINDOW_MINIMIZED: u64 = 0x0000000000000040;

/// Pure state machine governing `dolly open`'s frame pacing and swap suppression while the
/// window is occluded, minimized, hidden, or behind a locked screen. Skipping `swapBuffers()`
/// while occluded prevents macOS/Wayland vsync stalls from starving `LiveStudioHost.pollDrain()`.
pub const WindowLoopPolicy = struct {
    occluded: bool = false,
    last_present_sec: f64 = -1.0,
    /// When visible and idle, refresh at 4 Hz so exposed window regions never stay stale.
    idle_heartbeat_sec: f64 = 0.25,

    pub const OcclusionTransition = enum {
        unchanged,
        entered_occluded,
        became_visible,
    };

    pub fn isFlagsOccluded(flags: u64) bool {
        return (flags & (SDL_WINDOW_OCCLUDED | SDL_WINDOW_HIDDEN | SDL_WINDOW_MINIMIZED)) != 0;
    }

    pub fn updateOcclusion(self: *WindowLoopPolicy, next_occluded: bool) OcclusionTransition {
        if (next_occluded == self.occluded) return .unchanged;
        self.occluded = next_occluded;
        return if (next_occluded) .entered_occluded else .became_visible;
    }

    /// The pacer's wait, except that a visible window with a paint pending (the first frame,
    /// or just made visible again) never waits. The pacer's status can still be the settled
    /// `-1` from an occluded iteration, which would otherwise block in `SDL_WaitEvent` (no
    /// socket) or delay the paint by the 50 ms socket cap. A visible iteration with
    /// `!has_rendered or ui_dirty` always does a full render and clears both, so this can't spin.
    pub fn pacerWaitMs(self: *const WindowLoopPolicy, pacer_wait_ms: i32, has_rendered: bool, ui_dirty: bool) i32 {
        if (!self.occluded and (!has_rendered or ui_dirty)) return 0;
        return pacer_wait_ms;
    }

    pub fn waitTimeoutMs(
        self: *const WindowLoopPolicy,
        has_server: bool,
        has_clients: bool,
        has_pending_writes: bool,
        raw_wait_ms: i32,
    ) i32 {
        if (has_pending_writes) return 1;
        if (self.occluded) {
            if (has_clients) return 4;
            // While the pacer still reports motion (`raw_wait_ms == 0`: playback, springs,
            // scroll momentum) keep a 16 ms cadence; once settled, wake no more often than a
            // visible idle Studio does.
            if (has_server) return if (raw_wait_ms == 0) 16 else 50;
            return 50;
        }
        if (!has_server) return raw_wait_ms;
        const socket_cap_ms: i32 = if (has_clients) 8 else 50;
        return if (raw_wait_ms < 0) socket_cap_ms else @min(raw_wait_ms, socket_cap_ms);
    }

    pub fn shouldPresent(
        self: *const WindowLoopPolicy,
        has_rendered: bool,
        ui_dirty: bool,
        moving: bool,
        saw_event: bool,
        agent_cmds: usize,
        elapsed_sec: f64,
    ) bool {
        if (self.occluded) return false;
        if (!has_rendered or ui_dirty or moving or saw_event or agent_cmds > 0) return true;
        return (elapsed_sec - self.last_present_sec) >= self.idle_heartbeat_sec;
    }

    /// Settles the frame pacer at the end of EVERY loop iteration, presented or not. Skipping
    /// this on a visible, non-presented iteration leaves `pacer.status.moving` latched from the
    /// last animated frame, so `waitTimeoutMs()` keeps returning 0 and the loop busy-polls a
    /// core until the idle heartbeat presents. Visible frames ask for the low-rate (4 Hz) idle
    /// cadence; occluded frames don't (their wait is governed by `waitTimeoutMs`).
    pub fn finishIteration(self: *const WindowLoopPolicy, pacer: *kiln.loop.FramePacer, moving: bool) kiln.loop.FrameStatus {
        return pacer.finishFrame(false, null, moving, !self.occluded, false, false);
    }
};

const sdl = kiln.host.sdl3.sdl;

pub fn runInteractive(allocator: std.mem.Allocator, project_dir: []const u8) !void {
    const SdlWindowExt = struct {
        extern "c" fn SDL_GetWindowFlags(window: ?*sdl.SDL_Window) sdl.SDL_WindowFlags;
    };
    const app = try StudioApp.init(allocator, project_dir);
    defer app.deinit();
    // Interactive Studio runs audio bounces off-thread so dragging never drops frames.
    app.live_mix.async_enabled = true;

    const title = try std.fmt.allocPrintSentinel(allocator, "Dolly Studio \u{2014} {s}", .{app.session.current.meta.name}, 0);
    defer allocator.free(title);

    gl_mod.preferSyncSoftwareJit();
    var win = try kiln.host.sdl3.DesktopWindow.init(.{
        .title = title,
        .width = 1600,
        .height = 960,
        .min_width = 1100,
        .min_height = 680,
        .resizable = true,
        .high_dpi = true,
        .vsync = true,
    });
    defer win.deinit();
    // Release CustomPass GL handles while the GL context is still current.
    defer app.passes.releaseGl(true);

    const renderer = try kiln.gfx.renderer.Renderer.init(allocator, .{
        .fb_width = win.fb_w,
        .fb_height = win.fb_h,
        .logical_width = win.logical_w,
        .logical_height = win.logical_h,
    }, STUDIO_ATLAS);
    defer renderer.deinit();

    const layout = try clay_mod.LayoutContext.init(
        allocator,
        .{ .width = win.logical_w, .height = win.logical_h, .max_elements = 4096 },
        kiln.text.atlas.TextAtlas.measureCallback,
        renderer.text_atlas,
    );
    defer layout.deinit();

    var sem = semantics_mod.SemanticTree.init(allocator);
    defer sem.deinit();
    var pacer = kiln.loop.FramePacer{};

    var audio_player = audio_playback.AudioPlayer.init();
    defer audio_player.deinit();

    // Start project-hash-scoped live agent socket (`dolly-<8hex>`) with short 50ms write timeout.
    // Strictly resilient: if socket bind fails (e.g. restricted sandbox), Studio opens normally.
    const live_host = try agent_bridge.LiveStudioHost.init(allocator, app, layout, .{
        .resilient = true,
        .write_timeout_ms = agent_bridge.INTERACTIVE_WRITE_TIMEOUT_MS,
        .renderer = renderer,
        .fb_w = win.fb_w,
        .fb_h = win.fb_h,
        .logical_w = win.logical_w,
        .logical_h = win.logical_h,
        .dpr = win.dpr,
        .clear_color = CLEAR_COLOR,
    });
    defer live_host.deinit();
    // Release offscreen capture FBO before SDL3 destroys the GL context.
    defer live_host.releaseGl(true);
    // macOS: keep App Nap from stretching socket wakeups while the window is hidden, occluded, or
    // behind a locked screen. Held from listener bind to teardown; a no-op elsewhere.
    var app_nap_guard = if (live_host.hasServer())
        macos_activity.Activity.begin("Dolly Studio live co-director socket")
    else
        macos_activity.Activity{};
    defer app_nap_guard.end();

    var running = true;
    var timer = safe_fs.Timer.start();
    var elapsed: f64 = 0.0;
    var frame_idx: u64 = 0;
    var input_router = StudioInputRouter{};
    var text_input_active = false;
    var last_hover_hash: u64 = 0;
    var last_export_pct: u32 = 999;
    var has_rendered = false;
    var loop_policy = WindowLoopPolicy{};

    while (running) {
        // Check occlusion/minimized/hidden flags before waiting so entering occlusion drops
        // vsync and uses a timer-driven socket cadence without blocking in `swapBuffers()`.
        const pre_occluded = WindowLoopPolicy.isFlagsOccluded(SdlWindowExt.SDL_GetWindowFlags(win.window));
        applyOcclusionTransition(loop_policy.updateOcclusion(pre_occluded), &win, layout, renderer, app, &pacer);

        const raw_wait_ms = loop_policy.pacerWaitMs(pacer.status.waitTimeoutMs(), has_rendered, app.ui_dirty);
        const wait_ms = loop_policy.waitTimeoutMs(
            live_host.hasServer(),
            live_host.hasClients(),
            live_host.hasPendingWrites(),
            raw_wait_ms,
        );
        var pointer_moved = false;
        var saw_event = false;
        if (win.nextEvent(wait_ms)) |first_ev| {
            saw_event = true;
            var ev: ?host_types.Event = first_ev;
            while (ev) |cur| : (ev = win.pollEvent()) {
                app.clock_sec = elapsed + @as(f64, @floatFromInt(timer.readNs())) / 1_000_000_000.0;
                pacer.invalidate();
                switch (cur) {
                    .quit => running = false,
                    .pointer_move => |p| {
                        pointer_moved = true;
                        app.shift_down = (sdl.SDL_GetModState() & sdl.SDL_KMOD_SHIFT) != 0;
                        input_router.dispatch(app, layout, &sem, renderer, cur);
                        win.setCursor(app.desiredCursor(p.x, p.y));
                    },
                    .pointer_down => |p| {
                        input_router.dispatch(app, layout, &sem, renderer, cur);
                        win.setCursor(app.desiredCursor(p.x, p.y));
                    },
                    .pointer_up => |p| {
                        input_router.dispatch(app, layout, &sem, renderer, cur);
                        win.setCursor(app.desiredCursor(p.x, p.y));
                    },
                    .key_down => |k| {
                        if (k.key == .q and (k.mods.ctrl or k.mods.super)) {
                            running = false;
                        } else if ((k.mods.ctrl or k.mods.super) and k.key == .c) {
                            if (app.edit) |*e| {
                                const clip = if (e.ed.hasSelection()) e.ed.selectedText() else e.text();
                                _ = win.setClipboardText(allocator, clip) catch {};
                            } else if (app.copyCameraPoseAlloc(allocator)) |json| {
                                defer allocator.free(json);
                                _ = win.setClipboardText(allocator, json) catch {};
                            }
                            app.ui_dirty = true;
                        } else if ((k.mods.ctrl or k.mods.super) and k.key == .v) {
                            if (win.getClipboardText(allocator) catch null) |clip| {
                                defer allocator.free(clip);
                                input_router.dispatch(app, layout, &sem, renderer, .{ .paste = .{ .text = clip, .source = .user } });
                            } else {
                                input_router.dispatch(app, layout, &sem, renderer, cur);
                            }
                        } else {
                            input_router.dispatch(app, layout, &sem, renderer, cur);
                        }
                        win.setCursor(app.desiredCursor(input_router.last_mouse_x, input_router.last_mouse_y));
                    },
                    else => input_router.dispatch(app, layout, &sem, renderer, cur),
                }
            }
        }
        if (!running) break;

        // Re-check occlusion flags right after draining SDL events so a just-arrived
        // occlusion/minimize/screen-lock transition skips `swapBuffers()` on this very frame.
        const post_occluded = WindowLoopPolicy.isFlagsOccluded(SdlWindowExt.SDL_GetWindowFlags(win.window));
        applyOcclusionTransition(loop_policy.updateOcclusion(post_occluded), &win, layout, renderer, app, &pacer);

        // Sync SDL3 IME / text input lifecycle with `kiln-behaviors.TextEdit`.
        const want_text = app.edit != null;
        if (want_text != text_input_active) {
            if (want_text) win.startTextInput() else win.stopTextInput();
            text_input_active = want_text;
        }

        const raw_dt: f32 = @floatCast(@as(f64, @floatFromInt(timer.lapNs())) / 1_000_000_000.0);
        const dt = pacer.motionDt(raw_dt);
        elapsed += raw_dt;

        // Pump the live agent Unix socket and drain buffered outbound bytes (e.g. large snapshots
        // over macOS's 8 KiB `SO_SNDBUF`), running identically whether visible or occluded.
        live_host.syncFrame(win.fb_w, win.fb_h, win.logical_w, win.logical_h, win.dpr, elapsed, frame_idx);
        const agent_cmds = live_host.pollDrain(if (loop_policy.occluded) 16.0 else 8.0);
        if (agent_cmds > 0) {
            elapsed = @max(elapsed, live_host.sessionTimeSecs());
            pacer.invalidate();
            app.ui_dirty = true;
        }

        const playhead_before = app.vp.playhead_sec;
        const moving = StudioApp.updateCb(app, dt, elapsed, frame_idx);

        if (app.live_mix.playbackBuffer()) |pb| {
            audio_player.setMuted(app.muted);
            if (app.audio_seek_requested) {
                app.audio_seek_requested = false;
                audio_player.seek(app.vp.playhead_sec, pb.frames);
            }
            audio_player.setPlaying(app.vp.playing, app.vp.playhead_sec, pb.frames);
            if (app.vp.playing) {
                if (audio_player.pumpAndClockSec(pb)) |audio_t| {
                    const dur = app.session.current.meta.duration_sec;
                    if (!app.vp.loop and audio_t + 0.25 < playhead_before) {
                        app.vp.playing = false;
                        app.vp.playhead_sec = dur;
                        audio_player.setPlaying(false, dur, pb.frames);
                    } else {
                        app.vp.playhead_sec = std.math.clamp(audio_t, 0.0, dur);
                    }
                    app.ui_dirty = true;
                }
            }
        } else {
            audio_player.setPlaying(false, 0.0, 0);
        }

        // Check whether hover target or integer export percentage changed since the last full frame.
        if (pointer_moved) {
            const cur_hover_hash: u64 = if (app.hitInteractiveNode(input_router.last_mouse_x, input_router.last_mouse_y)) |n|
                std.hash.Wyhash.hash(0, n.id)
            else
                0;
            if (cur_hover_hash != last_hover_hash) {
                last_hover_hash = cur_hover_hash;
                app.ui_dirty = true;
            }
        }
        const cur_export_pct: u32 = if (app.export_job.isRunning())
            @intFromFloat(@round(app.export_job.fraction() * 100.0))
        else
            999;
        const export_pct_changed = cur_export_pct != last_export_pct;
        if (export_pct_changed) {
            last_export_pct = cur_export_pct;
            app.ui_dirty = true;
        }

        // Upload filmstrip thumbnails ONLY when the thumbnail fingerprint changes (before render snapshots revision).
        const thumbs_fp = passes_mod.StudioPasses.thumbFingerprint(app.session.current.primaryStates(), app.session.sources_hash);
        if (app.passes.thumb_sources_hash != thumbs_fp) {
            app.passes.syncThumbnails(&renderer.textures, app.session.project_dir, app.session.current.primaryStates(), app.session.sources_hash);
            app.ui_dirty = true;
        }

        // Never call `swapBuffers()` while occluded/minimized/hidden (or on idle socket-poll wakeups
        // with no visual change): live MCP commands continue executing via `LiveStudioHost`'s
        // offscreen capture FBO without stalling on display vsync.
        if (loop_policy.shouldPresent(has_rendered, app.ui_dirty, moving, saw_event, agent_cmds, elapsed)) {
            // Retained fast paths: skip Clay layout & VBO rebuild when frame geometry is stable.
            const can_replay = has_rendered and !app.ui_dirty and renderer.retainedFrameValid();
            if (can_replay) {
                if (app.export_job.isRunning() and app.patchLiveProgressMeters(renderer)) {
                    renderer.replayPatched(CLEAR_COLOR);
                } else {
                    renderer.replayStable(CLEAR_COLOR);
                }
            } else {
                layout.beginLayout();
                sem.reset();
                StudioApp.layoutCb(app, layout, &sem);
                const cmds = layout.endLayout();
                sem.resolve(layout);

                renderer.render(cmds, .{
                    .logical_w = win.logical_w,
                    .logical_h = win.logical_h,
                    .fb_w = win.fb_w,
                    .fb_h = win.fb_h,
                    .dpr = win.dpr,
                    .clear_color = CLEAR_COLOR,
                    .time_secs = elapsed,
                    .dt_secs = dt,
                    .frame_index = frame_idx,
                    .headless = false,
                    .semantics = &sem,
                });
                app.ui_dirty = false;
                has_rendered = true;
            }

            win.swapBuffers();
            loop_policy.last_present_sec = elapsed;
            frame_idx += 1;
        }
        // Settle pacing on every iteration (presented, idle-skipped, or occluded).
        _ = loop_policy.finishIteration(&pacer, moving);
    }
}

/// Side effects of an occlusion transition: drop vsync while hidden so `swapBuffers()` can never
/// block the socket-pumping thread, and on becoming visible restore vsync, pick up any resize or
/// DPI change that happened while hidden, and force a full redraw.
fn applyOcclusionTransition(
    transition: WindowLoopPolicy.OcclusionTransition,
    win: *kiln.host.sdl3.DesktopWindow,
    layout: anytype,
    renderer: anytype,
    app: *StudioApp,
    pacer: *kiln.loop.FramePacer,
) void {
    switch (transition) {
        .unchanged => {},
        .entered_occluded => {
            _ = sdl.SDL_GL_SetSwapInterval(0);
        },
        .became_visible => {
            _ = sdl.SDL_GL_SetSwapInterval(1);
            win.refreshSizes();
            layout.setDimensions(win.logical_w, win.logical_h);
            renderer.invalidateRetained();
            app.ui_dirty = true;
            pacer.invalidate();
        },
    }
}

// ---------------------------------------------------------------------------
// Headless check (`dolly open <dir> --verify-studio <out_dir>`)
//
// Drives the studio without a window, saves a screenshot of each main state, and fails if a
// click, an undo, or a save-back does not do what it should.
// ---------------------------------------------------------------------------

pub const VerifyStudioSummary = struct {
    prepare_calls: u64,
    focus_clicks: u64,
    peak_elements: i32,
};

pub const VERIFY_SHOTS = [_][]const u8{
    "studio-film.png",
    "studio-loupe.png",
    "studio-key.png",
    "studio-presets.png",
    "studio-stage.png",
    "studio-passes.png",
    "studio-audio.png",
    "studio-export.png",
    "studio-exporting.png",
    "studio-no-audio.png",
};

pub fn verifyStudioHeadless(allocator: std.mem.Allocator, project_dir: []const u8, out_dir: []const u8) !void {
    const io = safe_fs.defaultIo();
    const summary = try verifyStudioHeadlessQuiet(allocator, project_dir, out_dir);
    var out_buf: [4096]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writerStreaming(io, &out_buf);
    const stdout = &stdout_w.interface;
    try stdout.print("[dolly-studio-verify] PASS: {d} studio states rendered ({d} prepares, {d} focus click, peak {d} elements, undo and two-way stage.json verified)\n", .{
        VERIFY_SHOTS.len,
        summary.prepare_calls,
        summary.focus_clicks,
        summary.peak_elements,
    });
    try stdout.writeAll("  screenshots:");
    for (VERIFY_SHOTS) |name| {
        const p = try std.Io.Dir.path.join(allocator, &.{ out_dir, name });
        defer allocator.free(p);
        try stdout.print(" {s}", .{p});
    }
    try stdout.writeByte('\n');
    try stdout.flush();
}

/// Phase 2 `CustomPass` timeline collapses worst-case Clay element count well below 600.
const HEADLESS_ELEMENT_BUDGET: i32 = 600;

fn snapshot(driver: *kiln.headless.driver.HeadlessDriver, resp: *std.Io.Writer.Allocating, peak_elements: *i32, comptime name: []const u8) !void {
    driver.stepOne();
    driver.stepOne();
    resp.clearRetainingCapacity();
    try driver.handleCommandJson("{\"op\":\"snapshot\",\"png\":\"" ++ name ++ "\"}", &resp.writer);
    if (std.mem.find(u8, resp.written(), "\"ok\":true") == null) return error.StudioSnapshotFailed;
    const elems = driver.layout_ctx.elementCount();
    if (elems > peak_elements.*) peak_elements.* = elems;
    if (elems > HEADLESS_ELEMENT_BUDGET) return error.StudioLayoutTooLarge;
}

fn act(driver: *kiln.headless.driver.HeadlessDriver, resp: *std.Io.Writer.Allocating, comptime json: []const u8) !void {
    resp.clearRetainingCapacity();
    try driver.handleCommandJson(json, &resp.writer);
    if (std.mem.find(u8, resp.written(), "\"ok\":true") == null) return error.StudioActionFailed;
}

pub fn verifyStudioHeadlessQuiet(allocator: std.mem.Allocator, project_dir: []const u8, out_dir: []const u8) !VerifyStudioSummary {
    const io = safe_fs.defaultIo();
    try safe_fs.ensureDirPath(out_dir);

    const app = try StudioApp.init(allocator, project_dir);
    defer app.deinit();
    // Headless Studio verification stays 100% deterministic (sync bounce, no wall-clock debounce).
    app.deterministic_headless = true;
    app.live_mix.async_enabled = false;

    gl_mod.preferSyncSoftwareJit();
    var driver = try kiln.headless.driver.HeadlessDriver.init(allocator, .{
        .width = 1600,
        .height = 960,
        .dpr = 1.0,
        .output_dir = out_dir,
    }, STUDIO_ATLAS, app.callbacks());
    defer driver.deinit();
    // Release CustomPass GL resources before HeadlessDriver tears down its EGL context.
    defer app.passes.releaseGl(true);

    var resp: std.Io.Writer.Allocating = .init(allocator);
    defer resp.deinit();
    var peak_elements: i32 = 0;

    // 1. Film, nothing selected.
    try snapshot(&driver, &resp, &peak_elements, "studio-film.png");
    if (std.mem.find(u8, resp.written(), "\"id\":\"stage.camera_focus\"") == null) return error.Missing3DSemantics;
    if (std.mem.find(u8, resp.written(), "\"screen_coverage\":") == null) return error.Missing3DMetaJson;
    if (std.mem.find(u8, resp.written(), "\"id\":\"agent.policy\"") == null) return error.MissingAgentPolicyPill;
    if (std.mem.find(u8, resp.written(), "\"id\":\"view.loupe\"") == null) return error.MissingLoupeToggle;
    if (std.mem.find(u8, resp.written(), "\"id\":\"lens.aperture\"") == null) return error.MissingInspectorSemantics;
    if (std.mem.find(u8, resp.written(), "\"id\":\"timeline.camera\"") == null) return error.MissingTimelineSemantics;
    {
        const nodes_path = try std.Io.Dir.path.join(allocator, &.{ out_dir, "studio-film.json" });
        defer allocator.free(nodes_path);
        try safe_fs.writeFileAtomicNoSymlink(nodes_path, resp.written());
    }

    // 1b. Glass Witness optical subpixel loupe toggled via `view.loupe`, emitting `stage.loupe` meta_json.
    try act(&driver, &resp, "{\"op\":\"act\",\"action\":\"click\",\"target\":\"view.loupe\"}");
    if (!app.vp.loupe_enabled) return error.LoupeToggleFailed;
    app.vp.loupe_uv = .{ 0.48, 0.46 };
    try snapshot(&driver, &resp, &peak_elements, "studio-loupe.png");
    if (std.mem.find(u8, resp.written(), "\"id\":\"stage.loupe\"") == null) return error.MissingLoupeSemantics;
    if (std.mem.find(u8, resp.written(), "\"subpixel_vis\":") == null) return error.MissingLoupeMetaJson;
    try act(&driver, &resp, "{\"op\":\"act\",\"action\":\"click\",\"target\":\"view.loupe\"}");
    if (app.vp.loupe_enabled) return error.LoupeUntoggleFailed;

    // 2. Click the picture to set focus, then let the focus pull settle.
    const before_click = try stage_mod.serializeAlloc(allocator, &app.session.current);
    defer allocator.free(before_click);
    try act(&driver, &resp, "{\"op\":\"act\",\"action\":\"click\",\"target\":\"stage.viewport\",\"from\":[0.55,0.45]}");
    if (app.vp.focus_clicks != 1) return error.FocusClickDidNotFire;
    resp.clearRetainingCapacity();
    try driver.handleCommandJson("{\"op\":\"seek\",\"settle\":true,\"max_frames\":90}", &resp.writer);

    // 3. Undo takes the focus click back, byte for byte; redo restores it.
    {
        if (!app.session.canUndo()) return error.FocusClickNotUndoable;
        const after_click = try stage_mod.serializeAlloc(allocator, &app.session.current);
        defer allocator.free(after_click);
        try act(&driver, &resp, "{\"op\":\"act\",\"action\":\"click\",\"target\":\"history.undo\"}");
        const undone = try stage_mod.serializeAlloc(allocator, &app.session.current);
        defer allocator.free(undone);
        if (!std.mem.eql(u8, before_click, undone)) return error.UndoMismatch;
        try act(&driver, &resp, "{\"op\":\"act\",\"action\":\"click\",\"target\":\"history.redo\"}");
        const redone = try stage_mod.serializeAlloc(allocator, &app.session.current);
        defer allocator.free(redone);
        if (!std.mem.eql(u8, after_click, redone)) return error.RedoMismatch;
    }

    // 4. Select the middle keyframe with the camera rows open. The right panel leads with it.
    app.notice = null;
    app.perform(.camera_toggle);
    const mid_key = app.session.current.keyframes.len / 2;
    app.perform(.{ .select_key = mid_key });
    try snapshot(&driver, &resp, &peak_elements, "studio-key.png");
    if (std.mem.find(u8, resp.written(), "\"id\":\"key.time\"") == null) return error.MissingKeyframeInspector;
    if (app.selected_key != mid_key) return error.KeySelectFailed;

    // 5. The presets menu (modal: background controls report occluded), then apply one and undo it.
    app.perform(.camera_toggle);
    app.perform(.deselect);
    app.perform(.presets_toggle);
    try snapshot(&driver, &resp, &peak_elements, "studio-presets.png");
    {
        resp.clearRetainingCapacity();
        try driver.handleCommandJson("{\"op\":\"act\",\"action\":\"click\",\"target\":\"mode.stage\"}", &resp.writer);
        if (std.mem.find(u8, resp.written(), "\"target_occluded\"") == null) return error.ModalOcclusionNotEnforced;

        const before = try stage_mod.serializeAlloc(allocator, &app.session.current);
        defer allocator.free(before);
        try act(&driver, &resp, "{\"op\":\"act\",\"action\":\"click\",\"target\":\"preset.cinematic_orbit\"}");
        if (app.notice == null or !app.notice.?.undo) return error.PresetNoticeMissing;
        const applied = try stage_mod.serializeAlloc(allocator, &app.session.current);
        defer allocator.free(applied);
        if (std.mem.eql(u8, before, applied)) return error.PresetDidNothing;
        try act(&driver, &resp, "{\"op\":\"act\",\"action\":\"click\",\"target\":\"notice.undo\"}");
        const restored = try stage_mod.serializeAlloc(allocator, &app.session.current);
        defer allocator.free(restored);
        if (!std.mem.eql(u8, before, restored)) return error.PresetUndoMismatch;
        app.notice = null;
        driver.stepOne();
    }

    // 6. Stage and Passes views.
    try act(&driver, &resp, "{\"op\":\"act\",\"action\":\"click\",\"target\":\"mode.stage\"}");
    if (app.vp.mode != .stage) return error.StageModeSwitchFailed;
    try snapshot(&driver, &resp, &peak_elements, "studio-stage.png");
    try act(&driver, &resp, "{\"op\":\"act\",\"action\":\"click\",\"target\":\"mode.passes\"}");
    if (app.vp.mode != .passes) return error.PassesModeSwitchFailed;
    try snapshot(&driver, &resp, &peak_elements, "studio-passes.png");
    try act(&driver, &resp, "{\"op\":\"act\",\"action\":\"click\",\"target\":\"mode.film\"}");

    // 7. Sound rows open in the timeline, with the first camera-ridden sound selected.
    _ = app.live_mix.tick(&app.session.current, app.session.project_dir, app.session.plane_aspect, app.session.revision, true);
    try act(&driver, &resp, "{\"op\":\"act\",\"action\":\"click\",\"target\":\"timeline.audio\"}");
    if (!app.audio_open) return error.AudioRowsDidNotOpen;
    if (app.live_mix.bounced) |*b| {
        for (b.stems, 0..) |st, si| {
            if (st.rides.len > 0) {
                app.perform(.{ .stem_select = si });
                break;
            }
        }
        app.vp.seekTo(@min(2.2, app.session.current.meta.duration_sec));
    }
    try snapshot(&driver, &resp, &peak_elements, "studio-audio.png");
    if (app.vp.mode != .film) return error.PictureLeftTheScreen;
    if (app.live_mix.hasAudio()) {
        if (std.mem.find(u8, resp.written(), "\"id\":\"sound.loudness\"") == null) return error.MissingLoudnessSemantics;
    }

    // 8. The export panel (modal): before rendering, then part-way through.
    app.perform(.audio_toggle);
    app.perform(.export_toggle);
    try snapshot(&driver, &resp, &peak_elements, "studio-export.png");
    if (std.mem.find(u8, resp.written(), "\"id\":\"export.render\"") == null) return error.MissingExportPanel;
    {
        const total = app.session.current.totalFrames();
        app.export_job.total.store(total, .release);
        app.export_job.frame.store(total * 55 / 100, .release);
        app.export_job.phase.store(@backingInt(export_job_mod.Phase.frames), .release);
        defer {
            app.export_job.phase.store(@backingInt(export_job_mod.Phase.idle), .release);
            app.export_job.frame.store(0, .release);
            app.export_job.total.store(0, .release);
        }
        try snapshot(&driver, &resp, &peak_elements, "studio-exporting.png");
        if (std.mem.find(u8, resp.written(), "\"id\":\"export.cancel\"") == null) return error.MissingExportCancel;
    }
    app.perform(.export_toggle);

    // 9. A film with no soundtrack says so and offers one.
    if (app.session.current.audio != null) {
        const with_sound = try stage_mod.serializeAlloc(allocator, &app.session.current);
        defer allocator.free(with_sound);
        app.session.checkpoint("Remove the soundtrack");
        app.session.current.audio = null;
        app.session.markDirty();
        app.vp.seekTo(0.0);
        try snapshot(&driver, &resp, &peak_elements, "studio-no-audio.png");
        if (std.mem.find(u8, resp.written(), "\"id\":\"audio.add_score\"") == null) return error.MissingAddSoundtrack;
        if (app.session.undo() == null) return error.UndoDidNothing;
        const back = try stage_mod.serializeAlloc(allocator, &app.session.current);
        defer allocator.free(back);
        if (!std.mem.eql(u8, with_sound, back)) return error.SoundtrackUndoMismatch;
        _ = app.live_mix.tick(&app.session.current, app.session.project_dir, app.session.plane_aspect, app.session.revision, true);
    } else {
        try snapshot(&driver, &resp, &peak_elements, "studio-no-audio.png");
        if (std.mem.find(u8, resp.written(), "\"id\":\"audio.add_score\"") == null) return error.MissingAddSoundtrack;
    }

    // Solo is for listening only: it holds in memory and must never reach stage.json.
    if (app.live_mix.hasAudio()) {
        app.live_mix.toggleSolo(0);
        if (!app.live_mix.isSolo(0)) return error.SessionSoloToggleFailed;
    }

    // 10. What is on screen is what is on disk, and solo never leaks into the file.
    try app.session.flushSave();
    const raw_stage = try std.Io.Dir.cwd().readFileAlloc(io, app.session.stage_path, allocator, .limited(4 * 1024 * 1024));
    defer allocator.free(raw_stage);
    if (std.mem.find(u8, raw_stage, "\"solo\"") != null) return error.SoloLeakedToDisk;

    var reloaded = try stage_mod.loadFromFile(allocator, app.session.stage_path);
    defer reloaded.deinit();
    const on_disk = try stage_mod.serializeAlloc(allocator, reloaded.stage());
    defer allocator.free(on_disk);
    const in_memory = try stage_mod.serializeAlloc(allocator, &app.session.current);
    defer allocator.free(in_memory);
    if (!std.mem.eql(u8, on_disk, in_memory)) return error.TwoWaySaveMismatch;

    return .{
        .prepare_calls = app.vp.prepare_calls,
        .focus_clicks = app.vp.focus_clicks,
        .peak_elements = peak_elements,
    };
}
