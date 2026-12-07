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
//! Interaction model: the layout pass records a list of clickable regions (`ui.HitList`); the
//! event handler looks the pointer up in that list and runs the region's `ui.Action`.
const std = @import("std");
const kiln = @import("kiln");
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
const pipe_mod = @import("../renderer/pipeline.zig");
const gl_mod = @import("../renderer/gl.zig");
const live_mix_mod = @import("../audio/live_mix.zig");
const audio_playback = @import("../audio/playback.zig");
const export_job_mod = @import("export_job.zig");
const params = @import("params.zig");
const ui_mod = @import("ui.zig");
const inspector = @import("inspector.zig");
const dock = @import("dock.zig");
const overlays = @import("overlays.zig");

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

pub const Menu = enum { none, presets, easing };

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

pub const TextEdit = struct {
    param: Param,
    buf: [24]u8 = undefined,
    len: usize = 0,
    /// The field still shows its starting value; the first keystroke replaces it.
    fresh: bool = true,

    pub fn text(self: *const TextEdit) []const u8 {
        return self.buf[0..self.len];
    }
};

const Drag = union(enum) {
    none,
    slider: struct { param: Param, frac: f32, last_x: f32, width: f32 },
    number: struct { param: Param, start_x: f32, last_x: f32, value: f32, moved: bool = false },
    scrub,
    key_move: struct { idx: usize, start_x: f32, moved: bool = false },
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
    };
}

pub const EASINGS = [_]stage_mod.EasingKind{ .linear, .ease_in_out, .cubic_out, .expo_out, .spring };

pub const StudioApp = struct {
    allocator: std.mem.Allocator,
    session: watcher_mod.StageSession,
    vp: vp_bridge.DollyViewport,
    live_mix: live_mix_mod.LiveMix,
    export_job: export_job_mod.ExportJob,

    // What is selected and what is open.
    selected_key: ?usize = null,
    selected_stem: ?usize = null,
    camera_open: bool = false,
    audio_open: bool = false,
    export_open: bool = false,
    menu: Menu = .none,
    /// Sections the user folded or unfolded by hand; null means "follow the selection".
    section_user: [3]?bool = .{ null, null, null },
    inspector_scroll: f32 = 0.0,

    muted: bool = false,
    audio_seek_requested: bool = false,

    // Pointer and keyboard state.
    drag: Drag = .none,
    shift_down: bool = false,
    edit: ?TextEdit = null,
    /// True in the desktop window, where typed characters arrive through SDL directly.
    text_from_watch: bool = false,
    /// Monotonic simulation clock driven by `AppCallbacks.update`'s `time_secs` (VirtualClock when headless).
    clock_sec: f64 = 0.0,
    last_down_sec: f64 = -1.0,
    last_down_id: u32 = 0,
    notice: ?Notice = null,

    // Rebuilt by every layout pass.
    hits: ui_mod.HitList = .{},
    layout_ptr: ?*clay_mod.LayoutContext = null,
    eval: timeline_mod.EvaluatedFrame = undefined,
    metrics: Metrics = undefined,

    pub fn init(allocator: std.mem.Allocator, project_dir: []const u8) !*StudioApp {
        const self = try allocator.create(StudioApp);
        errdefer allocator.destroy(self);

        const session = try watcher_mod.StageSession.init(allocator, project_dir);
        self.* = .{
            .allocator = allocator,
            .session = session,
            .vp = undefined,
            .live_mix = live_mix_mod.LiveMix.init(allocator),
            .export_job = export_job_mod.ExportJob.init(allocator),
        };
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
        self.export_job.deinit();
        self.live_mix.deinit();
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
        };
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
    }

    pub fn seek(self: *StudioApp, t_sec: f64) void {
        self.vp.seekTo(t_sec);
        self.audio_seek_requested = true;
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
        self.edit = null;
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
        const opener: []const u8 = if (@import("builtin").os.tag == .macos) "open" else "xdg-open";
        _ = std.process.spawn(io, .{
            .argv = &.{ opener, abs_out },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch {
            self.setNotice(false, "The film is in {s}", .{out_dir});
            return;
        };
        // Not waited on: the file manager outlives this click.
    }

    fn startExport(self: *StudioApp) void {
        self.session.current.validate() catch {
            self.setNotice(false, "This project has a problem and cannot be exported yet.", .{});
            return;
        };
        const bytes = stage_mod.serializeAlloc(self.allocator, &self.session.current) catch return;
        defer self.allocator.free(bytes);
        self.export_job.start(self.session.project_dir, EXPORT_FILE, bytes) catch {
            self.setNotice(false, "Could not start the export.", .{});
        };
    }

    /// Runs one discrete action. Drags (sliders, numbers, scrubbing) start in `pointerDown`.
    pub fn perform(self: *StudioApp, action: Action) void {
        const s = &self.session.current;
        switch (action) {
            .none, .block, .scrub, .slider, .number => {},
            .set_view => |m| self.vp.mode = m,
            .undo => self.doUndo(),
            .redo => self.doRedo(),
            .play_toggle => {
                self.vp.playing = !self.vp.playing;
                // Play from the top when the playhead is parked on the last frame.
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
            .presets_toggle => self.menu = if (self.menu == .presets) .none else .presets,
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
            .easing_menu_toggle => self.menu = if (self.menu == .easing) .none else .easing,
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
                s.schema_version = stage_mod.SCHEMA_VERSION_V2;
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
    // Typing a number
    // -----------------------------------------------------------------------

    fn beginEdit(self: *StudioApp, p: Param) void {
        var e = TextEdit{ .param = p };
        const txt = params.formatForEdit(&e.buf, self.spec(p), self.paramGet(p));
        e.len = txt.len;
        self.edit = e;
    }

    fn commitEdit(self: *StudioApp) void {
        const e = self.edit orelse return;
        self.edit = null;
        const sp = self.spec(e.param);
        const v = params.parseTyped(sp, e.text()) orelse return;
        if (@abs(v - self.paramGet(e.param)) < 1e-6) return;
        self.session.checkpoint("Type a value");
        const inserted = self.paramSet(e.param, v);
        if (inserted) self.noticeKeyAdded();
    }

    /// One typed character for the open number field. Called from the window's key watcher.
    pub fn typeChar(self: *StudioApp, ch: u8) void {
        const e = &(self.edit orelse return);
        if (e.fresh) {
            e.len = 0;
            e.fresh = false;
        }
        if (e.len < e.buf.len) {
            e.buf[e.len] = ch;
            e.len += 1;
        }
    }

    /// Filters UTF-8 text or paste payloads down to characters accepted by numeric fields.
    pub fn typeText(self: *StudioApp, bytes: []const u8) void {
        if (self.edit == null) return;
        for (bytes) |ch| {
            switch (ch) {
                '0'...'9', '.', '-' => self.typeChar(ch),
                ',' => self.typeChar('.'),
                else => {},
            }
        }
    }

    fn noticeKeyAdded(self: *StudioApp) void {
        const t = self.snappedTime(self.vp.playhead_sec);
        self.setNotice(true, "Added a keyframe at {d:.2} s to hold that change", .{t});
    }

    // -----------------------------------------------------------------------
    // Pointer and keyboard
    // -----------------------------------------------------------------------

    const Found = struct { hit: ui_mod.Hit, rect: ui_mod.Rect };

    /// The topmost clickable region under the pointer. Floating layers win, then later-drawn
    /// regions win over earlier ones.
    pub fn hitAt(self: *StudioApp, x: f32, y: f32) ?Found {
        const layout = self.layout_ptr orelse return null;
        for ([_]bool{ true, false }) |want_overlay| {
            var i = self.hits.len;
            while (i > 0) {
                i -= 1;
                const h = self.hits.items[i];
                if (h.overlay != want_overlay) continue;
                const r = ui_mod.rectOf(layout, h.id) orelse continue;
                if (!r.contains(x, y)) continue;
                if (h.clip) |clip_id| {
                    const cr = ui_mod.rectOf(layout, clip_id) orelse continue;
                    if (!cr.contains(x, y)) continue;
                }
                return .{ .hit = h, .rect = r };
            }
        }
        return null;
    }

    fn viewportPointerBlockedCb(raw: *anyopaque, x: f32, y: f32) bool {
        const self: *StudioApp = @ptrCast(@alignCast(raw));
        return self.wantsPointer(x, y);
    }

    /// True when the studio's own controls should get this pointer press, rather than the
    /// picture underneath (click to focus, orbit).
    pub fn wantsPointer(self: *StudioApp, x: f32, y: f32) bool {
        if (self.menu != .none or self.edit != null) return true;
        return self.hitAt(x, y) != null;
    }

    pub fn isDragging(self: *const StudioApp) bool {
        return self.drag != .none;
    }

    fn timeAtX(self: *StudioApp, x: f32) f64 {
        const layout = self.layout_ptr orelse return 0.0;
        const lane = ui_mod.rectOf(layout, clay_mod.id("tl.ruler.lane")) orelse return 0.0;
        const span = @max(1.0, lane.w - INSET * 2.0);
        const frac = std.math.clamp((x - lane.x - INSET) / span, 0.0, 1.0);
        return @as(f64, frac) * self.duration();
    }

    /// Moves the playhead to the pointer. It lands on whole frames, and on a keyframe when
    /// the pointer is within a few pixels of one, so "on a keyframe" is easy to hit.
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
        const found = self.hitAt(x, y);

        // A click anywhere else finishes typing.
        if (self.edit) |e| {
            const same_field = if (found) |f| (f.hit.action == .number and f.hit.action.number.eql(e.param)) else false;
            if (same_field) return;
            self.commitEdit();
        }

        // An open menu closes on any click outside it, and that click does nothing else.
        if (self.menu != .none) {
            const inside = if (found) |f| f.hit.overlay else false;
            if (!inside) {
                self.menu = .none;
                return;
            }
        }
        // The export panel is not modal: a click outside closes it and still lands.
        if (self.export_open) {
            const inside = if (found) |f| f.hit.overlay else false;
            if (!inside) self.export_open = false;
        }

        const f = found orelse return;
        const now = self.clock_sec;
        const double = f.hit.id.id == self.last_down_id and now >= self.last_down_sec and (now - self.last_down_sec) < 0.4;
        self.last_down_id = f.hit.id.id;
        self.last_down_sec = now;

        switch (f.hit.action) {
            .slider => |p| {
                self.session.checkpoint("Change a setting");
                const frac = f.rect.fracX(x);
                const inserted = self.paramSet(p, params.fromFrac(self.spec(p), frac));
                if (inserted) self.noticeKeyAdded();
                self.drag = .{ .slider = .{ .param = p, .frac = frac, .last_x = x, .width = @max(1.0, f.rect.w) } };
            },
            .number => |p| {
                self.drag = .{ .number = .{ .param = p, .start_x = x, .last_x = x, .value = self.paramGet(p) } };
            },
            .reset => |p| if (double) self.perform(.{ .reset = p }),
            .scrub => {
                self.drag = .scrub;
                self.scrubTo(x);
            },
            .select_key => |i| {
                self.selectKey(i);
                self.drag = .{ .key_move = .{ .idx = i, .start_x = x } };
            },
            .stem_select => |i| {
                self.perform(.{ .stem_select = i });
                // The sound rows share the timeline, so a press on one also moves the playhead.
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
                // Hold Shift for fine steps: the value moves a tenth as far as the pointer.
                const gear: f32 = if (self.shift_down) 0.1 else 1.0;
                d.frac = std.math.clamp(d.frac + (x - d.last_x) / d.width * gear, 0.0, 1.0);
                d.last_x = x;
                const inserted = self.paramSet(d.param, params.fromFrac(self.spec(d.param), d.frac));
                if (inserted) self.noticeKeyAdded();
            },
            .number => |*d| {
                if (!d.moved and @abs(x - d.start_x) < 3.0) return;
                if (!d.moved) {
                    d.moved = true;
                    d.last_x = x;
                    self.session.checkpoint("Change a setting");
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
                    self.session.checkpoint("Move keyframe");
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
            // A click on a number without dragging opens it for typing.
            .number => |d| if (!d.moved) self.beginEdit(d.param),
            else => {},
        }
    }

    fn escape(self: *StudioApp) void {
        if (self.menu != .none) {
            self.menu = .none;
        } else if (self.export_open) {
            self.export_open = false;
        } else if (self.notice != null) {
            self.notice = null;
        } else {
            self.selected_key = null;
            self.selected_stem = null;
        }
    }

    fn keyDown(self: *StudioApp, key: host_types.Key, mods: host_types.Modifiers) void {
        self.shift_down = mods.shift;

        if (self.edit) |*e| {
            switch (key) {
                .enter, .tab => self.commitEdit(),
                .escape => self.edit = null,
                .backspace, .delete => {
                    if (e.fresh) {
                        e.len = 0;
                        e.fresh = false;
                    } else if (e.len > 0) {
                        e.len -= 1;
                    }
                },
                .num0, .num1, .num2, .num3, .num4, .num5, .num6, .num7, .num8, .num9 => {
                    // In the desktop window digits come from the key watcher, with "." and "-".
                    if (!self.text_from_watch) {
                        const digit: u8 = @intCast(@backingInt(key) - @backingInt(host_types.Key.num0));
                        self.typeChar('0' + digit);
                    }
                },
                .minus => if (!self.text_from_watch) self.typeChar('-'),
                .period, .comma => if (!self.text_from_watch) self.typeChar('.'),
                else => {},
            }
            return;
        }

        if (mods.ctrl or mods.super) {
            switch (key) {
                .z => if (mods.shift) self.doRedo() else self.doUndo(),
                .y => self.doRedo(),
                .e => self.perform(.export_toggle),
                else => {},
            }
            return;
        }

        switch (key) {
            .escape => self.escape(),
            .space => self.perform(.play_toggle),
            .num1 => self.vp.mode = .film,
            .num2 => self.vp.mode = .stage,
            .num3 => self.vp.mode = .passes,
            .num4 => self.perform(.audio_toggle),
            .left => self.stepFrames(if (mods.shift) -10 else -1),
            .right => self.stepFrames(if (mods.shift) 10 else 1),
            .home => self.perform(.to_start),
            .end => {
                self.vp.playing = false;
                self.seek(self.duration());
            },
            .up, .page_up => self.perform(.{ .key_jump = -1 }),
            .down, .page_down => self.perform(.{ .key_jump = 1 }),
            .delete, .backspace => self.perform(.key_delete),
            .k => self.perform(.add_key),
            .l => self.perform(.loop_toggle),
            .m => self.perform(.mute_toggle),
            .enter => if (self.export_open and !self.export_job.isRunning()) self.perform(.export_start),
            else => {},
        }
    }

    /// Wheel over the settings panel scrolls it. Returns false when the wheel is not ours.
    pub fn wheel(self: *StudioApp, x: f32, y: f32, dy: f32) bool {
        const layout = self.layout_ptr orelse return false;
        const panel = ui_mod.rectOf(layout, clay_mod.id("inspector")) orelse return false;
        if (!panel.contains(x, y)) return false;
        const content = ui_mod.rectOf(layout, clay_mod.id("inspector.content")) orelse return true;
        const max_scroll = @max(0.0, content.h - panel.h);
        self.inspector_scroll = std.math.clamp(self.inspector_scroll - dy * 36.0, 0.0, max_scroll);
        return true;
    }

    fn onActionCb(raw: *anyopaque, act_in: kiln.headless.driver.SemanticAction) kiln.headless.driver.ActionResult {
        const self: *StudioApp = @ptrCast(@alignCast(raw));
        const p = params.fromSemId(act_in.target) orelse return .{ .err = "unknown_target" };
        const sp = self.spec(p);
        if (std.mem.eql(u8, act_in.action, "text")) {
            const txt = act_in.value orelse return .{ .err = "missing_text" };
            const v = params.parseTyped(sp, txt) orelse return .{ .err = "invalid_number" };
            self.edit = null;
            if (@abs(v - self.paramGet(p)) >= 1e-6) {
                self.session.checkpoint("Type a value");
                const inserted = self.paramSet(p, v);
                if (inserted) self.noticeKeyAdded();
            }
            return .ok;
        }
        if (std.mem.eql(u8, act_in.action, "adjust")) {
            const next_val: f32 = if (act_in.value) |txt|
                params.parseTyped(sp, txt) orelse return .{ .err = "invalid_number" }
            else if (act_in.delta) |d| blk: {
                if (!std.math.isFinite(d)) return .{ .err = "invalid_delta" };
                break :blk std.math.clamp(self.paramGet(p) + d, sp.min, sp.max);
            } else return .{ .err = "missing_delta" };
            if (@abs(next_val - self.paramGet(p)) >= 1e-6) {
                self.session.checkpoint("Change a setting");
                const inserted = self.paramSet(p, next_val);
                if (inserted) self.noticeKeyAdded();
            }
            return .ok;
        }
        return .{ .err = "action_not_handled" };
    }

    fn onEventCb(raw: *anyopaque, ev: host_types.Event) void {
        const self: *StudioApp = @ptrCast(@alignCast(raw));
        switch (ev) {
            .quit, .resize, .file_drop => {},
            .window_focus => |wf| {
                if (!wf.focused) {
                    self.shift_down = false;
                    self.drag = .none;
                    self.vp.dragging_orbit = false;
                }
            },
            .pointer_down => |p| self.pointerDown(p.x, p.y, p.mods),
            .pointer_move => |p| self.pointerMove(p.x),
            .pointer_up => self.pointerUp(),
            .key_down => |k| self.keyDown(k.key, k.mods),
            .key_up => |k| self.shift_down = k.mods.shift,
            .wheel => |w| _ = self.wheel(w.x, w.y, w.dy),
            .text_input => |ti| {
                if (!self.text_from_watch) self.typeText(ti.text);
            },
            .paste => |pa| self.typeText(pa.text),
        }
    }

    // -----------------------------------------------------------------------
    // Per-frame update
    // -----------------------------------------------------------------------

    fn updateCb(raw: *anyopaque, dt: f32, time_secs: f64, _: u64) bool {
        const self: *StudioApp = @ptrCast(@alignCast(raw));
        self.clock_sec = time_secs;
        const reloaded = self.session.tick(false);
        if (reloaded) self.afterHistory();
        const bounced = self.live_mix.tick(&self.session.current, self.session.project_dir, self.session.plane_aspect, self.session.revision, false);
        if (bounced) self.audio_seek_requested = true;
        const moving = self.vp.update(dt);

        if (self.vp.focus_edit) |res| {
            self.vp.focus_edit = null;
            if (res.inserted) {
                self.selected_key = res.key_index;
                self.noticeKeyAdded();
            }
        }

        const export_ended = self.export_job.poll();
        if (export_ended and self.export_job.getPhase() != .cancelled) self.export_open = true;

        var notice_live = false;
        if (self.notice) |*n| {
            if (time_secs < n.shown_sec) n.shown_sec = time_secs;
            const age = time_secs - n.shown_sec;
            if (age > n.life_sec) self.notice = null else notice_live = true;
        }

        return moving or reloaded or bounced or self.live_mix.dirty_bounce or self.drag != .none or
            self.vp.dragging_orbit or self.export_job.isRunning() or export_ended or notice_live or self.edit != null;
    }

    // -----------------------------------------------------------------------
    // Layout
    // -----------------------------------------------------------------------

    fn computeMetrics(self: *StudioApp, w: f32, h: f32) Metrics {
        const want_dock = dock.height(self);
        // The picture always keeps at least 240 px of height; a very tall timeline is clipped.
        const dock_h = @min(want_dock, @max(120.0, h - TOPBAR_H - 1.0 - 240.0));
        const show_levels = self.audio_open and self.live_mix.hasAudio() and w >= 1200.0;
        const levels_w: f32 = if (show_levels) LEVELS_W else 0.0;
        const viewer_w = @max(64.0, w - INSPECTOR_W - 1.0 - levels_w);
        const viewer_h = @max(64.0, h - TOPBAR_H - 1.0 - dock_h);

        // Fit a 16:9 picture: the export is 16:9, so the preview shows the same framing.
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

    fn drawTopBar(self: *StudioApp, ui: *Ui) void {
        const s = &self.session.current;
        ui_mod.open(.{
            .id = clay_mod.id("topbar"),
            .layout = .{
                .sizing = .{ .width = ui_mod.grow(), .height = ui_mod.fixed(TOPBAR_H) },
                .padding = .{ .left = 16, .right = 12, .top = 0, .bottom = 0 },
                .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
            },
            .backgroundColor = col.surface,
        });

        // Left: which project, and whether it is saved.
        ui_mod.open(.{ .layout = .{
            .sizing = .{ .width = ui_mod.grow(), .height = ui_mod.fit() },
            .childGap = 9,
            .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
        } });
        clay_mod.text("DOLLY", .{ .textColor = col.text, .fontId = ui_mod.FONT_BOLD, .fontSize = 13, .letterSpacing = 1, .wrapMode = clay.CLAY_TEXT_WRAP_NONE });
        ui_mod.label("/", col.faint);
        ui_mod.label(s.meta.name, col.ink2);
        ui_mod.gapW(6);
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
        ui_mod.label(status.text, col.muted);
        ui_mod.close();
        ui.sem.annotate(status_id, .{ .id = "project.status", .role = .text, .label = "Project file", .value = status.text });
        ui_mod.close();

        // Centre: what the picture area shows.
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
        _ = ui_mod.button(ui, "mode.film", "Film", .{ .set_view = .film }, .{ .style = .ghost, .active = self.vp.mode == .film, .hint = "1", .pad_x = 11 });
        _ = ui_mod.button(ui, "mode.stage", "Stage", .{ .set_view = .stage }, .{ .style = .ghost, .active = self.vp.mode == .stage, .hint = "2", .pad_x = 11 });
        _ = ui_mod.button(ui, "mode.passes", "Passes", .{ .set_view = .passes }, .{ .style = .ghost, .active = self.vp.mode == .passes, .hint = "3", .pad_x = 11 });
        ui_mod.close();

        // Right: undo, redo, export.
        ui_mod.open(.{ .layout = .{
            .sizing = .{ .width = ui_mod.grow(), .height = ui_mod.fit() },
            .childGap = 4,
            .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_RIGHT, .y = clay.CLAY_ALIGN_Y_CENTER },
        } });
        _ = ui_mod.button(ui, "history.undo", "Undo", .undo, .{ .style = .ghost, .disabled = !self.session.canUndo(), .height = 28 });
        _ = ui_mod.button(ui, "history.redo", "Redo", .redo, .{ .style = .ghost, .disabled = !self.session.canRedo(), .height = 28 });
        ui_mod.gapW(8);
        overlays.exportButton(self, ui);
        ui_mod.close();

        ui_mod.close();
        ui_mod.hrule(col.line);
    }

    fn drawViewer(self: *StudioApp, ui: *Ui, m: Metrics) void {
        ui_mod.open(.{
            .id = clay_mod.id("viewer"),
            .layout = .{
                .sizing = .{ .width = ui_mod.grow(), .height = ui_mod.grow() },
                .childAlignment = .{ .x = clay.CLAY_ALIGN_X_CENTER, .y = clay.CLAY_ALIGN_Y_CENTER },
            },
            .backgroundColor = col.ground,
        });

        const vp_id = clay_mod.id("stage.viewport");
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

    fn layoutCb(raw: *anyopaque, layout: *clay_mod.LayoutContext, sem: *semantics_mod.SemanticTree) void {
        const self: *StudioApp = @ptrCast(@alignCast(raw));
        self.layout_ptr = layout;
        self.hits.reset();
        self.eval = self.vp.currentEval();
        if (self.selected_key) |i| {
            if (i >= self.session.current.keyframes.len) self.selected_key = null;
        }

        const m = self.computeMetrics(layout.logical_w, layout.logical_h);
        self.metrics = m;
        var ui = Ui{ .layout = layout, .sem = sem, .hits = &self.hits };

        ui_mod.open(.{
            .id = clay_mod.id("studio.root"),
            .layout = .{
                .sizing = .{ .width = ui_mod.grow(), .height = ui_mod.grow() },
                .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
            },
            .backgroundColor = col.ground,
        });

        self.drawTopBar(&ui);

        ui_mod.open(.{
            .id = clay_mod.id("studio.main"),
            .layout = .{
                .sizing = .{ .width = ui_mod.grow(), .height = ui_mod.grow() },
                .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
            },
        });
        self.drawViewer(&ui, m);
        if (m.levels_w > 0.0) inspector.drawLevels(self, &ui);
        inspector.draw(self, &ui);
        ui_mod.close();

        dock.draw(self, &ui, m);

        // Floating layers last, so they draw and hit-test above everything else.
        ui.overlay = true;
        overlays.draw(self, &ui, m);
        ui.overlay = false;

        ui_mod.close();
    }
};

// ---------------------------------------------------------------------------
// Desktop window (`dolly open <dir>`)
// ---------------------------------------------------------------------------

const sdl = kiln.host.sdl3.sdl;

const SdlEventFilter = *const fn (userdata: ?*anyopaque, event: [*c]sdl.SDL_Event) callconv(.c) bool;
// Local shim (https://github.com/0xBreadguy/kiln/issues/33): `kiln.host.sdl3.sdl` omits `SDL_SetWindowMinimumSize`.
extern "c" fn SDL_SetWindowMinimumSize(window: ?*sdl.SDL_Window, min_w: c_int, min_h: c_int) bool;
// Temporary desktop text watcher; Phase 2 replaces this with Kiln 1.0 `startTextInput()` + `.text_input`.
extern "c" fn SDL_AddEventWatch(filter: SdlEventFilter, userdata: ?*anyopaque) bool;
extern "c" fn SDL_RemoveEventWatch(filter: SdlEventFilter, userdata: ?*anyopaque) void;

// SDL keycodes for the characters a number field accepts. Kiln's key enum covers letters,
// top-row digits and navigation, so "." and "-" and the number pad are read here instead.
const SDLK_COMMA: u32 = 0x2c;
const SDLK_MINUS: u32 = 0x2d;
const SDLK_PERIOD: u32 = 0x2e;
const SDLK_KP_MINUS: u32 = 0x40000056;
const SDLK_KP_1: u32 = 0x40000059;
const SDLK_KP_9: u32 = 0x40000061;
const SDLK_KP_0: u32 = 0x40000062;
const SDLK_KP_PERIOD: u32 = 0x40000063;

fn charForKeycode(k: u32) ?u8 {
    return switch (k) {
        '0'...'9' => @intCast(k),
        SDLK_PERIOD, SDLK_KP_PERIOD, SDLK_COMMA => '.',
        SDLK_MINUS, SDLK_KP_MINUS => '-',
        SDLK_KP_0 => '0',
        SDLK_KP_1...SDLK_KP_9 => @intCast('1' + (k - SDLK_KP_1)),
        else => null,
    };
}

fn textWatch(userdata: ?*anyopaque, event: [*c]sdl.SDL_Event) callconv(.c) bool {
    const app: *StudioApp = @ptrCast(@alignCast(userdata orelse return true));
    if (event.*.type == sdl.SDL_EVENT_KEY_DOWN and app.edit != null) {
        if (charForKeycode(@intCast(event.*.key.key))) |ch| app.typeChar(ch);
    }
    return true;
}

pub fn runInteractive(allocator: std.mem.Allocator, project_dir: []const u8) !void {
    const app = try StudioApp.init(allocator, project_dir);
    defer app.deinit();
    app.text_from_watch = true;

    const title = try std.fmt.allocPrintSentinel(allocator, "Dolly Studio \u{2014} {s}", .{app.session.current.meta.name}, 0);
    defer allocator.free(title);

    gl_mod.preferSyncSoftwareJit();
    var win = try kiln.host.sdl3.DesktopWindow.init(.{
        .title = title,
        .width = 1600,
        .height = 960,
        .resizable = true,
        .high_dpi = true,
        .vsync = true,
    });
    defer win.deinit();
    // Below this the timeline's label column and the settings panel leave no room for the picture.
    _ = SDL_SetWindowMinimumSize(win.window, 1100, 680);

    _ = SDL_AddEventWatch(textWatch, app);
    defer SDL_RemoveEventWatch(textWatch, app);

    const renderer = try kiln.gfx.renderer.Renderer.init(allocator, .{
        .fb_width = win.fb_w,
        .fb_height = win.fb_h,
        .logical_width = win.logical_w,
        .logical_height = win.logical_h,
    }, STUDIO_ATLAS);
    defer renderer.deinit();

    const layout = try clay_mod.LayoutContext.init(
        allocator,
        .{ .width = win.logical_w, .height = win.logical_h, .max_elements = 8192 },
        kiln.text.atlas.TextAtlas.measureCallback,
        renderer.text_atlas,
    );
    defer layout.deinit();

    var sem = semantics_mod.SemanticTree.init(allocator);
    defer sem.deinit();
    var pacer = kiln.loop.FramePacer{};

    var audio_player = audio_playback.AudioPlayer.init();
    defer audio_player.deinit();

    var running = true;
    var timer = safe_fs.Timer.start();
    var elapsed: f64 = 0.0;
    var frame_idx: u64 = 0;
    // Presses that started on the picture keep going to the picture until release.
    var picture_drag = false;

    while (running) {
        const wait_ms = pacer.status.waitTimeoutMs();
        if (win.nextEvent(wait_ms)) |first_ev| {
            var ev: ?host_types.Event = first_ev;
            while (ev) |cur| : (ev = win.pollEvent()) {
                // Keep event-time clock fresh across 4 Hz idle waits so double-click detection stays accurate.
                app.clock_sec = elapsed + @as(f64, @floatFromInt(timer.readNs())) / 1_000_000_000.0;
                pacer.invalidate();
                switch (cur) {
                    .quit => running = false,
                    .resize => |r| layout.setDimensions(r.logical_w, r.logical_h),
                    .window_focus => |wf| {
                        if (!wf.focused) picture_drag = false;
                        StudioApp.onEventCb(app, cur);
                    },
                    .pointer_move => |p| {
                        app.shift_down = (sdl.SDL_GetModState() & sdl.SDL_KMOD_SHIFT) != 0;
                        layout.setPointerState(p.x, p.y, app.isDragging() or picture_drag);
                        if (app.isDragging()) {
                            StudioApp.onEventCb(app, cur);
                        } else {
                            _ = renderer.routeViewportInput(.pointer_move, p.x, p.y, .{ p.dx, p.dy }, 0, 0);
                        }
                    },
                    .pointer_down => |p| {
                        layout.setPointerState(p.x, p.y, true);
                        if (app.wantsPointer(p.x, p.y)) {
                            StudioApp.onEventCb(app, cur);
                        } else {
                            // Finish any typing and close the export panel before the picture
                            // takes the press.
                            StudioApp.onEventCb(app, cur);
                            if (renderer.routeViewportInput(.pointer_down, p.x, p.y, .{ 0, 0 }, @backingInt(p.button), @bitCast(p.mods))) {
                                picture_drag = true;
                            }
                        }
                    },
                    .pointer_up => |p| {
                        layout.setPointerState(p.x, p.y, false);
                        if (picture_drag) {
                            _ = renderer.routeViewportInput(.pointer_up, p.x, p.y, .{ 0, 0 }, @backingInt(p.button), @bitCast(p.mods));
                            picture_drag = false;
                        }
                        StudioApp.onEventCb(app, cur);
                    },
                    .wheel => |w| {
                        if (!app.wheel(w.x, w.y, w.dy)) {
                            _ = renderer.routeViewportInput(.wheel, w.x, w.y, .{ w.dx, w.dy }, 0, @bitCast(w.mods));
                        }
                    },
                    .key_down => |k| {
                        // Esc closes a menu or panel, or clears the selection. It never quits:
                        // close the window, or press Ctrl+Q.
                        if (k.key == .q and (k.mods.ctrl or k.mods.super)) running = false else StudioApp.onEventCb(app, cur);
                    },
                    .key_up => StudioApp.onEventCb(app, cur),
                    .text_input, .paste => StudioApp.onEventCb(app, cur),
                    .file_drop => {},
                }
            }
        }
        if (!running) break;

        const raw_dt: f32 = @floatCast(@as(f64, @floatFromInt(timer.lapNs())) / 1_000_000_000.0);
        const dt = pacer.motionDt(raw_dt);
        elapsed += raw_dt;

        const playhead_before = app.vp.playhead_sec;
        const moving = StudioApp.updateCb(app, dt, elapsed, frame_idx);

        // When there is a soundtrack, the sound card's clock drives the playhead during playback.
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
                        // The sound wrapped back to the start: with Loop off, stop on the last frame.
                        app.vp.playing = false;
                        app.vp.playhead_sec = dur;
                        audio_player.setPlaying(false, dur, pb.frames);
                    } else {
                        app.vp.playhead_sec = std.math.clamp(audio_t, 0.0, dur);
                    }
                }
            }
        } else {
            audio_player.setPlaying(false, 0.0, 0);
        }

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
            .time_secs = elapsed,
            .dt_secs = dt,
            .frame_index = frame_idx,
            .headless = false,
            .semantics = &sem,
        });
        win.swapBuffers();
        frame_idx += 1;
        _ = pacer.finishFrame(false, null, moving, true, false, false);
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
};

pub const VERIFY_SHOTS = [_][]const u8{
    "studio-film.png",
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
    try stdout.print("[dolly-studio-verify] PASS: {d} studio states rendered ({d} prepares, {d} focus click, undo and two-way stage.json verified)\n", .{
        VERIFY_SHOTS.len,
        summary.prepare_calls,
        summary.focus_clicks,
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

/// Kiln's headless layout currently hardcodes 2048 elements (https://github.com/0xBreadguy/kiln/issues/34);
/// staying under it keeps every state drawable.
const HEADLESS_ELEMENT_BUDGET: i32 = 2000;

fn snapshot(driver: *kiln.headless.driver.HeadlessDriver, resp: *std.Io.Writer.Allocating, comptime name: []const u8) !void {
    // The driver only draws when it is stepped, so step it to pick up whatever just changed.
    // Twice, because a few sizes (the scroll thumb) are read back from the frame before.
    driver.stepOne();
    driver.stepOne();
    resp.clearRetainingCapacity();
    try driver.handleCommandJson("{\"op\":\"snapshot\",\"png\":\"" ++ name ++ "\"}", &resp.writer);
    if (std.mem.find(u8, resp.written(), "\"ok\":true") == null) return error.StudioSnapshotFailed;
    if (driver.layout_ctx.elementCount() > HEADLESS_ELEMENT_BUDGET) return error.StudioLayoutTooLarge;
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

    gl_mod.preferSyncSoftwareJit();
    var driver = try kiln.headless.driver.HeadlessDriver.init(allocator, .{
        .width = 1600,
        .height = 960,
        .dpr = 1.0,
        .output_dir = out_dir,
    }, STUDIO_ATLAS, app.callbacks());
    defer driver.deinit();

    var resp: std.Io.Writer.Allocating = .init(allocator);
    defer resp.deinit();

    // 1. Film, nothing selected. File names are relative: Kiln confines writes to `output_dir`.
    try snapshot(&driver, &resp, "studio-film.png");
    if (std.mem.find(u8, resp.written(), "\"id\":\"stage.camera_focus\"") == null) return error.Missing3DSemantics;
    if (std.mem.find(u8, resp.written(), "\"id\":\"lens.aperture\"") == null) return error.MissingInspectorSemantics;
    if (std.mem.find(u8, resp.written(), "\"id\":\"timeline.camera\"") == null) return error.MissingTimelineSemantics;
    // Keep the list of named controls beside the screenshots, so the studio can be checked
    // (and driven) by reading as well as by looking.
    {
        const nodes_path = try std.Io.Dir.path.join(allocator, &.{ out_dir, "studio-film.json" });
        defer allocator.free(nodes_path);
        try safe_fs.writeFileAtomicNoSymlink(nodes_path, resp.written());
    }

    // 2. Click the picture to set focus, then let the focus pull settle.
    const before_click = try stage_mod.serializeAlloc(allocator, &app.session.current);
    defer allocator.free(before_click);
    try act(&driver, &resp, "{\"op\":\"act\",\"action\":\"click\",\"target\":\"stage.viewport\",\"from\":[0.55,0.45]}");
    if (app.vp.focus_clicks != 1) return error.FocusClickDidNotFire;
    resp.clearRetainingCapacity();
    try driver.handleCommandJson("{\"op\":\"seek\",\"settle\":true,\"max_frames\":90}", &resp.writer);

    // 3. Undo takes the focus click back, byte for byte; redo restores it. (On a project
    //    this check has already run on, the click lands on the focus it set last time, so
    //    the two states can be equal; what must hold is that each step is exact.)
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
    try snapshot(&driver, &resp, "studio-key.png");
    if (std.mem.find(u8, resp.written(), "\"id\":\"key.time\"") == null) return error.MissingKeyframeInspector;
    if (app.selected_key != mid_key) return error.KeySelectFailed;

    // 5. The presets menu (modal: background controls report occluded), then apply one and undo it.
    app.perform(.camera_toggle);
    app.perform(.deselect);
    app.perform(.presets_toggle);
    try snapshot(&driver, &resp, "studio-presets.png");
    {
        // Background controls must be blocked by the modal presets menu under Kiln 1.0 semantics.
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
    try snapshot(&driver, &resp, "studio-stage.png");
    try act(&driver, &resp, "{\"op\":\"act\",\"action\":\"click\",\"target\":\"mode.passes\"}");
    if (app.vp.mode != .passes) return error.PassesModeSwitchFailed;
    try snapshot(&driver, &resp, "studio-passes.png");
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
    try snapshot(&driver, &resp, "studio-audio.png");
    if (app.vp.mode != .film) return error.PictureLeftTheScreen;
    if (app.live_mix.hasAudio()) {
        if (std.mem.find(u8, resp.written(), "\"id\":\"sound.loudness\"") == null) return error.MissingLoudnessSemantics;
    }

    // 8. The export panel: before rendering, then as it looks part-way through. The second
    //    one sets the progress by hand, because a real 4K render is far too slow for a check.
    app.perform(.audio_toggle);
    app.perform(.export_toggle);
    try snapshot(&driver, &resp, "studio-export.png");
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
        try snapshot(&driver, &resp, "studio-exporting.png");
        if (std.mem.find(u8, resp.written(), "\"id\":\"export.cancel\"") == null) return error.MissingExportCancel;
    }
    app.perform(.export_toggle);

    // 9. A film with no soundtrack says so and offers one. Taking the sound away is an edit
    //    like any other, so undo brings it back exactly.
    if (app.session.current.audio != null) {
        const with_sound = try stage_mod.serializeAlloc(allocator, &app.session.current);
        defer allocator.free(with_sound);
        app.session.checkpoint("Remove the soundtrack");
        app.session.current.audio = null;
        app.session.markDirty();
        app.vp.seekTo(0.0);
        try snapshot(&driver, &resp, "studio-no-audio.png");
        if (std.mem.find(u8, resp.written(), "\"id\":\"audio.add_score\"") == null) return error.MissingAddSoundtrack;
        if (app.session.undo() == null) return error.UndoDidNothing;
        const back = try stage_mod.serializeAlloc(allocator, &app.session.current);
        defer allocator.free(back);
        if (!std.mem.eql(u8, with_sound, back)) return error.SoundtrackUndoMismatch;
        _ = app.live_mix.tick(&app.session.current, app.session.project_dir, app.session.plane_aspect, app.session.revision, true);
    } else {
        try snapshot(&driver, &resp, "studio-no-audio.png");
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
    };
}
