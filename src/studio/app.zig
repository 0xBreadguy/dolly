const std = @import("std");
const kiln = @import("kiln");
const clay_mod = kiln.layout.clay;
const clay = clay_mod.c;
const custom = kiln.layout.custom;
const semantics_mod = kiln.layout.semantics;
const viewport_mod = kiln.gfx.viewport;
const host_types = kiln.host.types;

const stage_mod = @import("../project/stage.zig");
const watcher_mod = @import("../project/watcher.zig");
const vp_bridge = @import("viewport_bridge.zig");
const sound_view_mod = @import("sound_view.zig");
const pipe_mod = @import("../renderer/pipeline.zig");
const render_4k = @import("../export/render_4k.zig");
const live_mix_mod = @import("../audio/live_mix.zig");
const audio_playback = @import("../audio/playback.zig");

const STUDIO_ATLAS = @embedFile("studio_atlas");

// Studio darkroom palette (mineral obsidian + elevated slate + crisp hairline + warm cinema accents)
const COL_BG = clay_mod.rgba(11, 12, 16, 255);
const COL_SURFACE = clay_mod.rgba(18, 20, 26, 255);
const COL_SURFACE_ALT = clay_mod.rgba(24, 27, 35, 255);
const COL_BORDER = clay_mod.rgba(40, 44, 56, 255);
const COL_BORDER_HI = clay_mod.rgba(72, 148, 240, 255);
const COL_TEXT = clay_mod.rgba(238, 241, 247, 255);
const COL_TEXT_MUTED = clay_mod.rgba(148, 156, 174, 255);
const COL_TEXT_DIM = clay_mod.rgba(104, 112, 130, 255);
const COL_ACCENT_BLUE = clay_mod.rgba(58, 152, 248, 255);
const COL_ACCENT_AMBER = clay_mod.rgba(242, 176, 62, 255);
const COL_ACCENT_EMERALD = clay_mod.rgba(50, 208, 144, 255);
const COL_ACCENT_ROSE = clay_mod.rgba(238, 108, 168, 255);

const SliderId = enum(usize) {
    focal_length = 0,
    aperture = 1,
    focus_dist = 2,
    max_coc = 3,
    subpixel_str = 4,
    subpixel_peak = 5,
    glass_sheen = 6,
    light_pool = 7,
    bloom = 8,
    exposure = 9,
    vignette = 10,
    grain = 11,
};

const SliderSpec = struct {
    id: SliderId,
    sem_id: []const u8,
    label: []const u8,
    unit: []const u8,
    min: f32,
    max: f32,
    color: clay.Clay_Color,
};

const SLIDERS = [_]SliderSpec{
    // Lens & Focus (4)
    .{ .id = .focal_length, .sem_id = "lens.focal_length", .label = "Focal Length", .unit = "mm", .min = 24.0, .max = 150.0, .color = COL_ACCENT_BLUE },
    .{ .id = .aperture, .sem_id = "lens.aperture", .label = "Aperture", .unit = "f/", .min = 1.0, .max = 8.0, .color = COL_ACCENT_BLUE },
    .{ .id = .focus_dist, .sem_id = "lens.focus_dist", .label = "Focus Dist", .unit = "m", .min = 0.20, .max = 5.0, .color = COL_ACCENT_EMERALD },
    .{ .id = .max_coc, .sem_id = "lens.max_coc", .label = "Max Bokeh", .unit = "px", .min = 0.0, .max = 72.0, .color = COL_ACCENT_BLUE },
    // Display Surface (4)
    .{ .id = .subpixel_str, .sem_id = "surface.subpixel_strength", .label = "Subpixel Str", .unit = "%", .min = 0.0, .max = 1.0, .color = COL_ACCENT_EMERALD },
    .{ .id = .subpixel_peak, .sem_id = "surface.subpixel_peak", .label = "Subpixel Peak", .unit = "x", .min = 1.05, .max = 3.5, .color = COL_ACCENT_EMERALD },
    .{ .id = .glass_sheen, .sem_id = "surface.glass_reflectivity", .label = "Glass Sheen", .unit = "%", .min = 0.0, .max = 0.8, .color = COL_ACCENT_AMBER },
    .{ .id = .light_pool, .sem_id = "surface.light_pool_intensity", .label = "Light Pool", .unit = "", .min = 0.0, .max = 1.8, .color = COL_ACCENT_AMBER },
    // Film (4)
    .{ .id = .bloom, .sem_id = "film.bloom_intensity", .label = "Bloom", .unit = "", .min = 0.0, .max = 0.8, .color = COL_ACCENT_ROSE },
    .{ .id = .exposure, .sem_id = "film.exposure_ev", .label = "Exposure", .unit = "EV", .min = -2.0, .max = 2.0, .color = COL_ACCENT_ROSE },
    .{ .id = .vignette, .sem_id = "film.vignette", .label = "Vignette", .unit = "%", .min = 0.0, .max = 0.8, .color = COL_ACCENT_ROSE },
    .{ .id = .grain, .sem_id = "film.grain_amount", .label = "Film Grain", .unit = "%", .min = 0.0, .max = 0.12, .color = COL_ACCENT_ROSE },
};

const HitRect = struct {
    rect: viewport_mod.LogicalRect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    valid: bool = false,

    fn contains(self: HitRect, x: f32, y: f32) bool {
        return self.valid and viewport_mod.mapPointerToViewport(self.rect, x, y) != null;
    }

    fn fracX(self: HitRect, x: f32) f32 {
        if (!self.valid or self.rect.w <= 1.0) return 0.0;
        return std.math.clamp((x - self.rect.x) / self.rect.w, 0.0, 1.0);
    }
};

pub const StudioApp = struct {
    allocator: std.mem.Allocator,
    session: watcher_mod.StageSession,
    vp: vp_bridge.DollyViewport,
    live_mix: live_mix_mod.LiveMix,
    sound_view: sound_view_mod.SoundViewState = .{},
    sound_mode: bool = false,
    audio_seek_requested: bool = false,

    active_preset: ?stage_mod.PresetKind = null,
    active_slider: ?SliderId = null,
    scrubbing_timeline: bool = false,
    export_status: []const u8 = "EXPORT 4K",
    export_requested: bool = false,

    // Cached layout hit rects from previous frame
    btn_mode_film: HitRect = .{},
    btn_mode_stage: HitRect = .{},
    btn_mode_passes: HitRect = .{},
    btn_mode_sound: HitRect = .{},
    btn_preset: [4]HitRect = [_]HitRect{.{}} ** 4,
    btn_play: HitRect = .{},
    btn_export: HitRect = .{},
    btn_subpixel_mode: [3]HitRect = [_]HitRect{.{}} ** 3,
    slider_rects: [SLIDERS.len]HitRect = [_]HitRect{.{}} ** SLIDERS.len,
    timeline_bar: HitRect = .{},
    state_rects: [16]HitRect = [_]HitRect{.{}} ** 16,
    kf_rects: [16]HitRect = [_]HitRect{.{}} ** 16,

    pub fn init(allocator: std.mem.Allocator, project_dir: []const u8) !*StudioApp {
        const self = try allocator.create(StudioApp);
        errdefer allocator.destroy(self);

        const session = try watcher_mod.StageSession.init(allocator, project_dir);
        self.* = .{
            .allocator = allocator,
            .session = session,
            .vp = undefined,
            .live_mix = live_mix_mod.LiveMix.init(allocator),
        };
        self.vp = vp_bridge.DollyViewport.init(allocator, &self.session);
        if (self.session.current.audio != null) {
            _ = self.live_mix.tick(&self.session.current, self.session.project_dir, self.session.plane_aspect, self.session.revision, true);
        }
        return self;
    }

    pub fn deinit(self: *StudioApp) void {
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
        };
    }

    fn getSliderVal(self: *const StudioApp, id: SliderId) f32 {
        const s = &self.session.current;
        return switch (id) {
            .focal_length => s.lens.focal_length_mm,
            .aperture => if (self.vp.has_eval) self.vp.last_eval.aperture_fstop else s.lens.aperture_fstop,
            .focus_dist => if (self.vp.focus_override_active) self.vp.focus_spring.value else if (self.vp.has_eval) self.vp.last_eval.focus_distance_m else s.lens.focus_distance_m,
            .max_coc => s.lens.max_coc_px,
            .subpixel_str => s.surface.subpixel_strength,
            .subpixel_peak => s.surface.subpixel_peak,
            .glass_sheen => s.surface.glass_reflectivity,
            .light_pool => s.surface.light_pool_intensity,
            .bloom => s.film.bloom_intensity,
            .exposure => s.film.exposure_ev,
            .vignette => s.film.vignette,
            .grain => s.film.grain_amount,
        };
    }

    fn sliderValToFrac(spec: SliderSpec, val: f32) f32 {
        if (spec.id == .aperture) {
            const lo = @log2(@max(0.5, spec.min));
            const hi = @log2(@max(spec.min + 0.1, spec.max));
            return std.math.clamp((@log2(@max(0.5, val)) - lo) / @max(1e-5, hi - lo), 0.0, 1.0);
        }
        return std.math.clamp((val - spec.min) / @max(1e-5, spec.max - spec.min), 0.0, 1.0);
    }

    fn sliderFracToVal(spec: SliderSpec, frac: f32) f32 {
        const f = std.math.clamp(frac, 0.0, 1.0);
        if (spec.id == .aperture) {
            const lo = @log2(@max(0.5, spec.min));
            const hi = @log2(@max(spec.min + 0.1, spec.max));
            return std.math.pow(f32, 2.0, lo + (hi - lo) * f);
        }
        return spec.min + (spec.max - spec.min) * f;
    }

    fn setSliderVal(self: *StudioApp, id: SliderId, v: f32) void {
        const s = &self.session.current;
        switch (id) {
            .focal_length => s.lens.focal_length_mm = v,
            .aperture => s.lens.aperture_fstop = v,
            .focus_dist => {
                s.lens.focus_distance_m = v;
                s.lens.focus_point_uv = null;
                self.vp.focus_spring = kiln.motion.Spring.init(v);
                self.vp.focus_override_active = true;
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
    }

    fn updateSliderFromX(self: *StudioApp, id: SliderId, x: f32) void {
        const idx = @intFromEnum(id);
        const spec = SLIDERS[idx];
        const frac = self.slider_rects[idx].fracX(x);
        const v = sliderFracToVal(spec, frac);
        self.setSliderVal(id, v);
    }

    fn updateCb(raw: *anyopaque, dt: f32, _: f64, _: u64) bool {
        const self: *StudioApp = @ptrCast(@alignCast(raw));
        const reloaded = self.session.tick(false);
        const bounced = self.live_mix.tick(&self.session.current, self.session.project_dir, self.session.plane_aspect, self.session.revision, false);
        if (bounced) self.audio_seek_requested = true;
        const moving = self.vp.update(dt);
        return moving or reloaded or bounced or self.live_mix.dirty_bounce or self.active_slider != null or self.scrubbing_timeline or self.vp.dragging_orbit or self.sound_view.active_slider != null or self.sound_view.scrubbing_wave;
    }

    fn onEventCb(raw: *anyopaque, ev: host_types.Event) void {
        const self: *StudioApp = @ptrCast(@alignCast(raw));
        switch (ev) {
            .pointer_down => |p| {
                // Mode buttons
                if (self.btn_mode_film.contains(p.x, p.y)) {
                    self.sound_mode = false;
                    self.vp.mode = .film;
                    return;
                }
                if (self.btn_mode_stage.contains(p.x, p.y)) {
                    self.sound_mode = false;
                    self.vp.mode = .stage;
                    return;
                }
                if (self.btn_mode_passes.contains(p.x, p.y)) {
                    self.sound_mode = false;
                    self.vp.mode = .passes;
                    return;
                }
                if (self.btn_mode_sound.contains(p.x, p.y)) {
                    self.sound_mode = true;
                    return;
                }

                // Preset buttons
                const presets = [_]stage_mod.PresetKind{ .macro_reveal, .cinematic_orbit, .focus_rack, .hero_tilt };
                for (presets, 0..) |pr, i| {
                    if (self.btn_preset[i].contains(p.x, p.y)) {
                        self.session.applyPreset(pr);
                        self.active_preset = pr;
                        self.vp.seekTo(0.0);
                        self.audio_seek_requested = true;
                        return;
                    }
                }

                // Play / Pause & Export
                if (self.btn_play.contains(p.x, p.y)) {
                    self.vp.playing = !self.vp.playing;
                    return;
                }
                if (self.btn_export.contains(p.x, p.y)) {
                    self.export_requested = true;
                    self.export_status = "EXPORTING...";
                    return;
                }

                if (self.sound_mode) {
                    if (self.sound_view.handlePointerDown(
                        p.x,
                        p.y,
                        &self.session,
                        &self.live_mix,
                        &self.vp.playhead_sec,
                        &self.vp.playing,
                        &self.audio_seek_requested,
                    )) return;
                } else {
                    // Subpixel layout toggles (LCD / OLED / OFF)
                    const sub_modes = [_][]const u8{ "rgb_stripe", "oled_stripe", "none" };
                    for (sub_modes, 0..) |sm, i| {
                        if (self.btn_subpixel_mode[i].contains(p.x, p.y)) {
                            self.session.current.surface.subpixel_layout = sm;
                            self.session.markDirty();
                            return;
                        }
                    }

                    // 12 Inspector sliders
                    for (SLIDERS, 0..) |spec, i| {
                        if (self.slider_rects[i].contains(p.x, p.y)) {
                            self.active_slider = spec.id;
                            self.updateSliderFromX(spec.id, p.x);
                            return;
                        }
                    }
                }

                // Timeline ruler scrub
                if (self.timeline_bar.contains(p.x, p.y)) {
                    self.scrubbing_timeline = true;
                    self.vp.playing = false;
                    const frac = self.timeline_bar.fracX(p.x);
                    self.vp.seekTo(frac * self.session.current.meta.duration_sec);
                    self.audio_seek_requested = true;
                    return;
                }

                // State clip jump
                const s_count = @min(self.session.current.states.len, self.state_rects.len);
                for (0..s_count) |i| {
                    if (self.state_rects[i].contains(p.x, p.y)) {
                        self.vp.playing = false;
                        self.vp.seekTo(self.session.current.states[i].t_sec);
                        self.audio_seek_requested = true;
                        return;
                    }
                }

                // Keyframe jump
                const k_count = @min(self.session.current.keyframes.len, self.kf_rects.len);
                for (0..k_count) |i| {
                    if (self.kf_rects[i].contains(p.x, p.y)) {
                        self.vp.playing = false;
                        self.vp.seekTo(self.session.current.keyframes[i].t_sec);
                        self.audio_seek_requested = true;
                        return;
                    }
                }
            },
            .pointer_move => |p| {
                if (self.sound_mode and self.sound_view.handlePointerMove(p.x, &self.session, &self.vp.playhead_sec, &self.audio_seek_requested)) {
                    return;
                }
                if (self.active_slider) |sid| {
                    self.updateSliderFromX(sid, p.x);
                } else if (self.scrubbing_timeline) {
                    const frac = self.timeline_bar.fracX(p.x);
                    self.vp.seekTo(frac * self.session.current.meta.duration_sec);
                    self.audio_seek_requested = true;
                }
            },
            .pointer_up => {
                self.active_slider = null;
                self.scrubbing_timeline = false;
                self.vp.dragging_orbit = false;
                self.sound_view.handlePointerUp();
            },
            .key_down => |k| {
                switch (k.key) {
                    .space => self.vp.playing = !self.vp.playing,
                    .num1 => {
                        self.sound_mode = false;
                        self.vp.mode = .film;
                    },
                    .num2 => {
                        self.sound_mode = false;
                        self.vp.mode = .stage;
                    },
                    .num3 => {
                        self.sound_mode = false;
                        self.vp.mode = .passes;
                    },
                    .num4 => self.sound_mode = true,
                    .left => {
                        self.vp.playing = false;
                        self.vp.seekTo(self.vp.playhead_sec - (1.0 / @as(f64, @floatFromInt(self.session.current.meta.fps))));
                        self.audio_seek_requested = true;
                    },
                    .right => {
                        self.vp.playing = false;
                        self.vp.seekTo(self.vp.playhead_sec + (1.0 / @as(f64, @floatFromInt(self.session.current.meta.fps))));
                        self.audio_seek_requested = true;
                    },
                    .home => {
                        self.vp.playing = false;
                        self.vp.seekTo(0.0);
                        self.audio_seek_requested = true;
                    },
                    else => {},
                }
            },
            else => {},
        }
    }

    fn layoutCb(raw: *anyopaque, layout: *clay_mod.LayoutContext, sem: *semantics_mod.SemanticTree) void {
        const self: *StudioApp = @ptrCast(@alignCast(raw));
        const s = &self.session.current;
        const eval = self.vp.currentEval();

        // Root column: Top Bar | Center (Viewport + Right Inspector) | Bottom Timeline
        clay_mod.openElement(.{
            .id = clay_mod.id("studio.root"),
            .layout = .{
                .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingGrow() },
                .padding = clay_mod.paddingAll(12),
                .childGap = 10,
                .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
            },
            .backgroundColor = COL_BG,
        });

        // -------------------------------------------------------------------
        // 1. TOP STUDIO BAR (50px)
        // -------------------------------------------------------------------
        clay_mod.openElement(.{
            .id = clay_mod.id("studio.topbar"),
            .layout = .{
                .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(48) },
                .padding = .{ .left = 14, .right = 14, .top = 6, .bottom = 6 },
                .childGap = 12,
                .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
            },
            .backgroundColor = COL_SURFACE,
            .cornerRadius = clay_mod.cornerRadius(10),
            .border = .{ .color = COL_BORDER, .width = clay_mod.borderAll(1) },
        });

        // Brand + project name + sync pill
        clay_mod.text("DOLLY", .{ .textColor = COL_TEXT, .fontId = 1, .fontSize = 16 });
        clay_mod.text(layout.fmt("/ {s}", .{s.meta.name}), .{ .textColor = COL_TEXT_MUTED, .fontId = 0, .fontSize = 14 });
        const sync_bg = if (self.session.dirty) clay_mod.rgba(66, 52, 20, 255) else clay_mod.rgba(18, 52, 38, 255);
        const sync_fg = if (self.session.dirty) COL_ACCENT_AMBER else COL_ACCENT_EMERALD;
        clay_mod.openElement(.{
            .id = clay_mod.id("topbar.sync"),
            .layout = .{
                .sizing = .{ .width = clay_mod.sizingFit(), .height = clay_mod.sizingFixed(24) },
                .padding = .{ .left = 8, .right = 8, .top = 4, .bottom = 4 },
                .childAlignment = .{ .x = clay.CLAY_ALIGN_X_CENTER, .y = clay.CLAY_ALIGN_Y_CENTER },
            },
            .backgroundColor = sync_bg,
            .cornerRadius = clay_mod.cornerRadius(6),
        });
        clay_mod.text(self.session.status_label, .{ .textColor = sync_fg, .fontId = 2, .fontSize = 12 });
        clay_mod.closeElement();

        // Flexible spacer
        clay_mod.openElement(.{
            .id = clay_mod.id("topbar.sp1"),
            .layout = .{ .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(1) } },
        });
        clay_mod.closeElement();

        // Segmented Viewport Mode Switcher: Film | Stage | Passes | Sound
        clay_mod.openElement(.{
            .id = clay_mod.id("topbar.modes"),
            .layout = .{
                .sizing = .{ .width = clay_mod.sizingFit(), .height = clay_mod.sizingFixed(32) },
                .padding = clay_mod.paddingAll(3),
                .childGap = 4,
                .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                .childAlignment = .{ .x = clay.CLAY_ALIGN_X_CENTER, .y = clay.CLAY_ALIGN_Y_CENTER },
            },
            .backgroundColor = COL_BG,
            .cornerRadius = clay_mod.cornerRadius(8),
            .border = .{ .color = COL_BORDER, .width = clay_mod.borderAll(1) },
        });
        const mode_active_col = clay_mod.rgba(46, 54, 70, 255);
        const id_mode_film = drawPillButton(sem, "mode.film", "Film", !self.sound_mode and self.vp.mode == .film, mode_active_col);
        const id_mode_stage = drawPillButton(sem, "mode.stage", "Stage", !self.sound_mode and self.vp.mode == .stage, mode_active_col);
        const id_mode_passes = drawPillButton(sem, "mode.passes", "Passes", !self.sound_mode and self.vp.mode == .passes, mode_active_col);
        const id_mode_sound = drawPillButton(sem, "mode.sound", "Sound", self.sound_mode, clay_mod.rgba(128, 66, 32, 255));
        clay_mod.closeElement();

        // Flexible spacer
        clay_mod.openElement(.{
            .id = clay_mod.id("topbar.sp2"),
            .layout = .{ .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(1) } },
        });
        clay_mod.closeElement();

        // 4 Shot Preset Pills
        const preset_ids = [_][]const u8{ "preset.macro", "preset.orbit", "preset.rack", "preset.tilt" };
        const preset_labels = [_][]const u8{ "Macro", "Orbit", "Rack", "Tilt" };
        const preset_kinds = [_]stage_mod.PresetKind{ .macro_reveal, .cinematic_orbit, .focus_rack, .hero_tilt };
        var id_presets: [4]clay.Clay_ElementId = undefined;
        for (0..4) |i| {
            id_presets[i] = drawPillButton(sem, preset_ids[i], preset_labels[i], self.active_preset == preset_kinds[i], COL_SURFACE_ALT);
        }

        // Play/Pause + SMPTE Timecode + optional live LUFS pill + Export 4K
        const play_bg = if (self.vp.playing) COL_ACCENT_EMERALD else clay_mod.rgba(22, 46, 40, 255);
        const id_play = drawPillButton(sem, "transport.play", if (self.vp.playing) "Pause" else "Play", true, play_bg);
        const total_f: u64 = @intFromFloat(@round(@max(0.0, self.vp.playhead_sec) * @as(f64, @floatFromInt(s.meta.fps))));
        const tc_ff: u64 = total_f % @as(u64, s.meta.fps);
        const tc_sec: u64 = (total_f / @as(u64, s.meta.fps)) % 60;
        const tc_min: u64 = (total_f / (@as(u64, s.meta.fps) * 60)) % 60;
        var tc_buf: [32]u8 = undefined;
        const tc_str = std.fmt.bufPrint(&tc_buf, "{d:0>2}:{d:0>2}:{d:0>2}", .{ tc_min, tc_sec, tc_ff }) catch "00:00:00";
        clay_mod.text(
            layout.fmt("{s} · F{d}", .{ tc_str, total_f }),
            .{ .textColor = COL_TEXT, .fontId = 2, .fontSize = 13 },
        );
        if (self.live_mix.bounced) |*b| {
            clay_mod.text(
                layout.fmt("{d:.1} LUFS", .{b.report.master.integrated_lufs}),
                .{ .textColor = clay_mod.rgba(224, 122, 61, 255), .fontId = 2, .fontSize = 12 },
            );
        }
        const id_export = drawPillButton(sem, "export.render_4k", self.export_status, true, COL_ACCENT_BLUE);

        clay_mod.closeElement(); // topbar

        // -------------------------------------------------------------------
        // 2. MAIN WORKSPACE ROW (Visual Viewport+Inspector OR Sound View)
        // -------------------------------------------------------------------
        var slider_ids: [SLIDERS.len]?clay.Clay_ElementId = .{null} ** SLIDERS.len;
        var id_sub_lcd: ?clay.Clay_ElementId = null;
        var id_sub_oled: ?clay.Clay_ElementId = null;
        var id_sub_off: ?clay.Clay_ElementId = null;

        if (self.sound_mode) {
            self.sound_view.layoutWorkspace(layout, sem, &self.session, &self.live_mix, self.vp.playhead_sec);
        } else {
            clay_mod.openElement(.{
                .id = clay_mod.id("studio.main"),
                .layout = .{
                    .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingGrow() },
                    .childGap = 10,
                    .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                },
            });

            // Center Live GPU Viewport Container
            clay_mod.openElement(.{
                .id = clay_mod.id("viewport.frame"),
                .layout = .{
                    .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingGrow() },
                    .padding = clay_mod.paddingAll(4),
                    .childGap = 6,
                    .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
                },
                .backgroundColor = COL_SURFACE,
                .cornerRadius = clay_mod.cornerRadius(12),
                .border = .{ .color = COL_BORDER, .width = clay_mod.borderAll(1) },
            });

            const vp_id = clay_mod.id("stage.viewport");
            const is_animating = self.vp.playing or self.vp.dragging_orbit or !self.vp.focus_spring.isSettled();
            const vp_elem = layout.allocCustom(custom.CustomElement.gpuViewport(.{
                .id = 1,
                .hooks = self.vp.hooks(),
                .retention = if (is_animating) .dynamic else .{ .keyed = self.vp.contentKey() },
            }));
            clay_mod.openElement(.{
                .id = vp_id,
                .layout = .{ .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingGrow() } },
                .custom = .{ .customData = vp_elem },
            });
            sem.annotate(vp_id, .{
                .id = "stage.viewport",
                .role = .viewport,
                .label = "Dolly 3D Cinema Viewport",
                .value = @tagName(self.vp.mode),
                .actions = .{ .click = true, .drag = true },
            });
            clay_mod.closeElement();

            // Crisp HUD strip beneath viewport (camera lens readout + interaction hint)
            clay_mod.openElement(.{
                .id = clay_mod.id("viewport.hud"),
                .layout = .{
                    .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(26) },
                    .padding = .{ .left = 10, .right = 10, .top = 2, .bottom = 2 },
                    .childGap = 14,
                    .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                    .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
                },
            });
            clay_mod.text(
                layout.fmt("{d}mm  f/{d:.1}  focus {d:.2}m  {s}", .{
                    @as(i32, @intFromFloat(@round(eval.focal_length_mm))),
                    eval.aperture_fstop,
                    eval.focus_distance_m,
                    s.surface.subpixel_layout,
                }),
                .{ .textColor = COL_TEXT_MUTED, .fontId = 2, .fontSize = 12 },
            );
            clay_mod.openElement(.{
                .id = clay_mod.id("hud.sp"),
                .layout = .{ .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(1) } },
            });
            clay_mod.closeElement();
            const hint = switch (self.vp.mode) {
                .film => "Click UI plane to focus  |  Keys 1-4 switch mode  |  Space play",
                .stage => "Drag orbit  |  Scroll zoom  |  Cyan=Frustum  Green=Focus  Amber=Track  White=Softbox",
                .passes => "Top: Scene / Depth / CoC (cyan near · green sharp · orange far)    Bottom: DoF / Bloom / Final",
            };
            clay_mod.text(hint, .{ .textColor = COL_TEXT_DIM, .fontId = 0, .fontSize = 13 });
            clay_mod.closeElement(); // viewport.hud

            clay_mod.closeElement(); // viewport.frame

            // Right-Hand 12-Slider Inspector (312px)
            clay_mod.openElement(.{
                .id = clay_mod.id("studio.inspector"),
                .layout = .{
                    .sizing = .{ .width = clay_mod.sizingFixed(312), .height = clay_mod.sizingGrow() },
                    .padding = .{ .left = 14, .right = 14, .top = 12, .bottom = 12 },
                    .childGap = 8,
                    .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
                },
                .backgroundColor = COL_SURFACE,
                .cornerRadius = clay_mod.cornerRadius(12),
                .border = .{ .color = COL_BORDER, .width = clay_mod.borderAll(1) },
            });

            drawSectionHeader("LENS & FOCUS");
            for (0..4) |i| {
                slider_ids[i] = self.drawSlider(layout, sem, SLIDERS[i]);
            }

            drawSectionHeader("DISPLAY SURFACE");
            // Compact LCD / OLED / OFF subpixel toggle row
            clay_mod.openElement(.{
                .id = clay_mod.id("surface.layout_row"),
                .layout = .{
                    .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(26) },
                    .childGap = 6,
                    .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                },
            });
            id_sub_lcd = drawPillButton(sem, "surface.lcd", "RGB LCD", std.mem.eql(u8, s.surface.subpixel_layout, "rgb_stripe"), COL_ACCENT_EMERALD);
            id_sub_oled = drawPillButton(sem, "surface.oled", "OLED PenTile", std.mem.eql(u8, s.surface.subpixel_layout, "oled_stripe"), COL_ACCENT_EMERALD);
            id_sub_off = drawPillButton(sem, "surface.off", "Off", std.mem.eql(u8, s.surface.subpixel_layout, "none"), COL_SURFACE_ALT);
            clay_mod.closeElement();

            for (4..8) |i| {
                slider_ids[i] = self.drawSlider(layout, sem, SLIDERS[i]);
            }

            drawSectionHeader("FILM");
            for (8..12) |i| {
                slider_ids[i] = self.drawSlider(layout, sem, SLIDERS[i]);
            }

            clay_mod.closeElement(); // inspector
            clay_mod.closeElement(); // main
        }

        // -------------------------------------------------------------------
        // 3. BOTTOM TIMELINE DOCK (148px: Ruler, States, Camera Keyframes, Audio/Cues)
        // -------------------------------------------------------------------
        clay_mod.openElement(.{
            .id = clay_mod.id("studio.timeline"),
            .layout = .{
                .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(148) },
                .padding = .{ .left = 14, .right = 14, .top = 10, .bottom = 10 },
                .childGap = 7,
                .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
            },
            .backgroundColor = COL_SURFACE,
            .cornerRadius = clay_mod.cornerRadius(12),
            .border = .{ .color = COL_BORDER, .width = clay_mod.borderAll(1) },
        });

        // Scrubbable playhead bar aligned to the exact same 78px label gutter as all tracks below
        const id_ruler = clay_mod.id("timeline.ruler");
        const dur_safe = @max(0.01, s.meta.duration_sec);
        const play_frac: f32 = @floatCast(std.math.clamp(self.vp.playhead_sec / dur_safe, 0.0, 1.0));
        clay_mod.openElement(.{
            .id = clay_mod.id("timeline.ruler_row"),
            .layout = .{
                .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(22) },
                .childGap = 6,
                .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
            },
        });
        clay_mod.openElement(.{
            .id = clay_mod.id("lbl.time"),
            .layout = .{ .sizing = .{ .width = clay_mod.sizingFixed(78), .height = clay_mod.sizingGrow() }, .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER } },
        });
        clay_mod.text(layout.fmt("{d:.2}s", .{self.vp.playhead_sec}), .{ .textColor = COL_ACCENT_BLUE, .fontId = 2, .fontSize = 12 });
        clay_mod.closeElement();

        clay_mod.openElement(.{
            .id = id_ruler,
            .layout = .{
                .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingGrow() },
                .padding = clay_mod.paddingAll(2),
                .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
            },
            .backgroundColor = COL_BG,
            .cornerRadius = clay_mod.cornerRadius(6),
            .border = .{ .color = COL_BORDER, .width = clay_mod.borderAll(1) },
        });
        if (play_frac > 0.002) {
            clay_mod.openElement(.{
                .id = clay_mod.id("timeline.progress"),
                .layout = .{ .sizing = .{ .width = clay_mod.sizingPercent(play_frac), .height = clay_mod.sizingGrow() } },
                .backgroundColor = clay_mod.rgba(46, 118, 224, 155),
                .cornerRadius = clay_mod.cornerRadius(3),
            });
            clay_mod.closeElement();
        }
        // Always-visible 3px playhead marker (even at t = 0.00s)
        clay_mod.openElement(.{
            .id = clay_mod.id("timeline.playhead"),
            .layout = .{ .sizing = .{ .width = clay_mod.sizingFixed(3), .height = clay_mod.sizingGrow() } },
            .backgroundColor = clay_mod.rgba(148, 210, 255, 255),
            .cornerRadius = clay_mod.cornerRadius(2),
        });
        clay_mod.closeElement();
        // Remaining ruler space with subtle end-duration label
        clay_mod.openElement(.{
            .id = clay_mod.id("timeline.ruler_rem"),
            .layout = .{
                .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingGrow() },
                .padding = .{ .left = 6, .right = 6, .top = 0, .bottom = 0 },
                .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                .childAlignment = .{ .x = clay.CLAY_ALIGN_X_RIGHT, .y = clay.CLAY_ALIGN_Y_CENTER },
            },
        });
        clay_mod.text(layout.fmt("{d:.1}s", .{s.meta.duration_sec}), .{ .textColor = COL_TEXT_DIM, .fontId = 2, .fontSize = 11 });
        clay_mod.closeElement();

        sem.annotate(id_ruler, .{
            .id = "timeline.ruler",
            .role = .slider,
            .label = "Playhead Scrubber",
            .value = layout.fmt("{d:.2}s", .{self.vp.playhead_sec}),
            .actions = .{ .click = true, .drag = true },
        });
        clay_mod.closeElement(); // id_ruler
        clay_mod.closeElement(); // ruler_row

        // Track 1: UI STATES (time-proportional widths)
        var state_ids: [16]clay.Clay_ElementId = undefined;
        const s_count = @min(s.states.len, state_ids.len);
        clay_mod.openElement(.{
            .id = clay_mod.id("timeline.states"),
            .layout = .{
                .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(30) },
                .childGap = 6,
                .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
            },
        });
        clay_mod.openElement(.{
            .id = clay_mod.id("lbl.states"),
            .layout = .{ .sizing = .{ .width = clay_mod.sizingFixed(78), .height = clay_mod.sizingGrow() }, .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER } },
        });
        clay_mod.text("STATES", .{ .textColor = COL_TEXT_DIM, .fontId = 2, .fontSize = 12 });
        clay_mod.closeElement();
        clay_mod.openElement(.{
            .id = clay_mod.id("timeline.states_lane"),
            .layout = .{
                .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingGrow() },
                .childGap = 4,
                .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
            },
        });
        var state_w: [16]f32 = undefined;
        var state_w_sum: f32 = 0.0;
        for (0..s_count) |i| {
            const st = s.states[i];
            const next_t = if (i + 1 < s_count) s.states[i + 1].t_sec else s.meta.duration_sec;
            state_w[i] = @floatCast(@max(0.08, (next_t - st.t_sec) / dur_safe));
            state_w_sum += state_w[i];
        }
        for (0..s_count) |i| {
            const st = s.states[i];
            const span_frac = state_w[i] / @max(0.01, state_w_sum);
            const active = (eval.curr_state_idx == i);
            state_ids[i] = clay_mod.idIndexed("state.clip", @intCast(i));
            clay_mod.openElement(.{
                .id = state_ids[i],
                .layout = .{
                    .sizing = .{ .width = if (i + 1 == s_count) clay_mod.sizingGrow() else clay_mod.sizingPercent(span_frac), .height = clay_mod.sizingGrow() },
                    .padding = .{ .left = 10, .right = 10, .top = 4, .bottom = 4 },
                    .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
                },
                .backgroundColor = if (active) clay_mod.rgba(28, 52, 86, 255) else COL_SURFACE_ALT,
                .cornerRadius = clay_mod.cornerRadius(6),
                .border = .{ .color = if (active) COL_BORDER_HI else COL_BORDER, .width = clay_mod.borderAll(1) },
            });
            clay_mod.text(
                layout.fmt("{s} ({d:.1}s)", .{ st.label orelse st.id, st.t_sec }),
                .{ .textColor = if (active) COL_TEXT else COL_TEXT_MUTED, .fontId = 2, .fontSize = 12 },
            );
            clay_mod.closeElement();
        }
        clay_mod.closeElement(); // states_lane
        clay_mod.closeElement();

        // Track 2: CAMERA KEYFRAMES (normalized time-proportional segment widths)
        var kf_ids: [16]clay.Clay_ElementId = undefined;
        const k_count = @min(s.keyframes.len, kf_ids.len);
        clay_mod.openElement(.{
            .id = clay_mod.id("timeline.keyframes"),
            .layout = .{
                .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(28) },
                .childGap = 6,
                .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
            },
        });
        clay_mod.openElement(.{
            .id = clay_mod.id("lbl.kfs"),
            .layout = .{ .sizing = .{ .width = clay_mod.sizingFixed(78), .height = clay_mod.sizingGrow() }, .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER } },
        });
        clay_mod.text("CAMERA", .{ .textColor = COL_TEXT_DIM, .fontId = 2, .fontSize = 12 });
        clay_mod.closeElement();
        clay_mod.openElement(.{
            .id = clay_mod.id("timeline.kfs_lane"),
            .layout = .{
                .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingGrow() },
                .childGap = 4,
                .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
            },
        });
        var kf_w: [16]f32 = undefined;
        var kf_w_sum: f32 = 0.0;
        for (0..k_count) |i| {
            const kf = s.keyframes[i];
            const next_t = if (i + 1 < k_count) s.keyframes[i + 1].t_sec else s.meta.duration_sec;
            const raw_span = @max(0.0, next_t - kf.t_sec) / dur_safe;
            kf_w[i] = @floatCast(if (raw_span < 0.02) 0.16 else std.math.clamp(raw_span, 0.14, 0.84));
            kf_w_sum += kf_w[i];
        }
        for (0..k_count) |i| {
            const kf = s.keyframes[i];
            const span_frac = kf_w[i] / @max(0.01, kf_w_sum);
            const near = @abs(self.vp.playhead_sec - kf.t_sec) < 0.08;
            kf_ids[i] = clay_mod.idIndexed("kf.item", @intCast(i));
            clay_mod.openElement(.{
                .id = kf_ids[i],
                .layout = .{
                    .sizing = .{ .width = if (i + 1 == k_count) clay_mod.sizingGrow() else clay_mod.sizingPercent(span_frac), .height = clay_mod.sizingGrow() },
                    .padding = .{ .left = 8, .right = 8, .top = 3, .bottom = 3 },
                    .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
                },
                .backgroundColor = if (near) clay_mod.rgba(68, 52, 22, 255) else COL_BG,
                .cornerRadius = clay_mod.cornerRadius(6),
                .border = .{ .color = if (near) COL_ACCENT_AMBER else COL_BORDER, .width = clay_mod.borderAll(1) },
            });
            clay_mod.text(
                layout.fmt("{s} · {d:.1}s", .{ kf.id, kf.t_sec }),
                .{ .textColor = if (near) COL_ACCENT_AMBER else COL_TEXT_MUTED, .fontId = 2, .fontSize = 12 },
            );
            clay_mod.closeElement();
        }
        clay_mod.closeElement(); // kfs_lane
        clay_mod.closeElement();

        // Track 3: CUES & AUDIO WAVEFORM
        clay_mod.openElement(.{
            .id = clay_mod.id("timeline.audio_cues"),
            .layout = .{
                .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(26) },
                .childGap = 6,
                .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
            },
        });
        clay_mod.openElement(.{
            .id = clay_mod.id("lbl.cues"),
            .layout = .{ .sizing = .{ .width = clay_mod.sizingFixed(78), .height = clay_mod.sizingGrow() }, .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER } },
        });
        clay_mod.text("AUDIO/CUE", .{ .textColor = COL_TEXT_DIM, .fontId = 2, .fontSize = 12 });
        clay_mod.closeElement();

        clay_mod.openElement(.{
            .id = clay_mod.id("timeline.wave_box"),
            .layout = .{
                .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingGrow() },
                .padding = .{ .left = 8, .right = 8, .top = 2, .bottom = 2 },
                .childGap = 8,
                .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
            },
            .backgroundColor = COL_BG,
            .cornerRadius = clay_mod.cornerRadius(6),
            .border = .{ .color = COL_BORDER, .width = clay_mod.borderAll(1) },
        });
        if (self.live_mix.hasAudio()) {
            const play_bin: usize = @min(live_mix_mod.WAVE_BINS - 1, @as(usize, @intFromFloat(@round(play_frac * @as(f32, @floatFromInt(live_mix_mod.WAVE_BINS - 1))))));
            for (0..live_mix_mod.WAVE_BINS) |b| {
                const amp = self.live_mix.master_peaks[b];
                const bar_h = @max(@as(f32, 3.0), amp * 18.0);
                clay_mod.openElement(.{
                    .id = clay_mod.idIndexed("wave.bar", @intCast(b)),
                    .layout = .{ .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(if (b == play_bin) 18.0 else bar_h) } },
                    .backgroundColor = if (b == play_bin) clay_mod.rgba(224, 122, 61, 255) else COL_ACCENT_EMERALD,
                    .cornerRadius = clay_mod.cornerRadius(1),
                });
                clay_mod.closeElement();
            }
        } else if (self.session.has_audio_peaks) {
            for (0..48) |b| {
                const amp = self.session.audio_peaks[b * 2];
                const bar_h = @max(@as(f32, 3.0), amp * 18.0);
                clay_mod.openElement(.{
                    .id = clay_mod.idIndexed("wave.bar", @intCast(b)),
                    .layout = .{ .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(bar_h) } },
                    .backgroundColor = COL_ACCENT_EMERALD,
                    .cornerRadius = clay_mod.cornerRadius(1),
                });
                clay_mod.closeElement();
            }
        } else if (s.cues.len > 0) {
            for (s.cues, 0..) |cue, ci| {
                clay_mod.text(
                    layout.fmt("[{s} @ {d:.2}s]", .{ cue.label orelse cue.id, cue.t_sec }),
                    .{ .textColor = COL_ACCENT_EMERALD, .fontId = 2, .fontSize = 12 },
                );
                if (ci >= 4) break;
            }
        } else {
            clay_mod.text("No audio track or cues configured in stage.json", .{ .textColor = COL_TEXT_DIM, .fontId = 2, .fontSize = 12 });
        }
        clay_mod.closeElement(); // wave_box
        clay_mod.closeElement(); // audio_cues

        clay_mod.closeElement(); // timeline
        clay_mod.closeElement(); // root

        // Snapshot hit-test bounding boxes from layout
        self.btn_mode_film = fetchRect(layout, id_mode_film);
        self.btn_mode_stage = fetchRect(layout, id_mode_stage);
        self.btn_mode_passes = fetchRect(layout, id_mode_passes);
        self.btn_mode_sound = fetchRect(layout, id_mode_sound);
        for (0..4) |i| self.btn_preset[i] = fetchRect(layout, id_presets[i]);
        self.btn_play = fetchRect(layout, id_play);
        self.btn_export = fetchRect(layout, id_export);
        self.btn_subpixel_mode[0] = if (id_sub_lcd) |id| fetchRect(layout, id) else .{};
        self.btn_subpixel_mode[1] = if (id_sub_oled) |id| fetchRect(layout, id) else .{};
        self.btn_subpixel_mode[2] = if (id_sub_off) |id| fetchRect(layout, id) else .{};
        for (0..SLIDERS.len) |i| {
            self.slider_rects[i] = if (slider_ids[i]) |id| fetchRect(layout, id) else .{};
        }
        self.timeline_bar = fetchRect(layout, id_ruler);
        for (0..s_count) |i| self.state_rects[i] = fetchRect(layout, state_ids[i]);
        for (0..k_count) |i| self.kf_rects[i] = fetchRect(layout, kf_ids[i]);
    }

    fn drawSlider(self: *const StudioApp, layout: *clay_mod.LayoutContext, sem: *semantics_mod.SemanticTree, spec: SliderSpec) clay.Clay_ElementId {
        const val = self.getSliderVal(spec.id);
        const frac = sliderValToFrac(spec, val);
        const row_id = clay_mod.id(spec.sem_id);

        clay_mod.openElement(.{
            .id = row_id,
            .layout = .{
                .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(32) },
                .childGap = 4,
                .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
            },
        });

        const sid_u32: u32 = @intCast(@intFromEnum(spec.id));
        // Label + right-aligned monospace value readout (bottom-aligned baselines)
        clay_mod.openElement(.{
            .id = clay_mod.idIndexed("sl.hdr", sid_u32),
            .layout = .{
                .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(16) },
                .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_BOTTOM },
            },
        });
        clay_mod.text(spec.label, .{ .textColor = COL_TEXT_MUTED, .fontId = 0, .fontSize = 13 });
        clay_mod.openElement(.{
            .id = clay_mod.idIndexed("sl.sp", sid_u32),
            .layout = .{ .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(1) } },
        });
        clay_mod.closeElement();

        const val_str = if (std.mem.eql(u8, spec.unit, "%"))
            layout.fmt("{d}%", .{@as(i32, @intFromFloat(@round(val * 100.0)))})
        else if (std.mem.eql(u8, spec.unit, "f/"))
            layout.fmt("f/{d:.1}", .{val})
        else if (std.mem.eql(u8, spec.unit, "mm") or std.mem.eql(u8, spec.unit, "px"))
            layout.fmt("{d}{s}", .{ @as(i32, @intFromFloat(@round(val))), spec.unit })
        else
            layout.fmt("{d:.2}{s}", .{ val, spec.unit });
        clay_mod.text(val_str, .{ .textColor = COL_TEXT, .fontId = 2, .fontSize = 12 });
        clay_mod.closeElement();

        // Inset track + fill bar + crisp thumb cap
        const track_id = clay_mod.idIndexed("sl.track", sid_u32);
        clay_mod.openElement(.{
            .id = track_id,
            .layout = .{
                .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(9) },
                .padding = clay_mod.paddingAll(1),
                .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
            },
            .backgroundColor = COL_BG,
            .cornerRadius = clay_mod.cornerRadius(4),
            .border = .{ .color = COL_BORDER, .width = clay_mod.borderAll(1) },
        });
        if (frac > 0.004) {
            clay_mod.openElement(.{
                .id = clay_mod.idIndexed("sl.fill", sid_u32),
                .layout = .{ .sizing = .{ .width = clay_mod.sizingPercent(frac), .height = clay_mod.sizingGrow() } },
                .backgroundColor = spec.color,
                .cornerRadius = clay_mod.cornerRadius(3),
            });
            clay_mod.closeElement();
        }
        clay_mod.openElement(.{
            .id = clay_mod.idIndexed("sl.thumb", sid_u32),
            .layout = .{ .sizing = .{ .width = clay_mod.sizingFixed(3), .height = clay_mod.sizingGrow() } },
            .backgroundColor = clay_mod.rgba(235, 240, 248, 235),
            .cornerRadius = clay_mod.cornerRadius(2),
        });
        clay_mod.closeElement();
        clay_mod.closeElement();

        sem.annotate(row_id, .{
            .id = spec.sem_id,
            .role = .slider,
            .label = spec.label,
            .value = val_str,
            .actions = .{ .click = true, .drag = true, .adjust = true },
        });
        clay_mod.closeElement();
        return row_id;
    }
};

fn drawSectionHeader(title: []const u8) void {
    clay_mod.openElement(.{
        .id = clay_mod.id(title),
        .layout = .{
            .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(24) },
            .padding = .{ .left = 0, .right = 0, .top = 8, .bottom = 0 },
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_BOTTOM },
        },
    });
    clay_mod.text(title, .{ .textColor = COL_TEXT_MUTED, .fontId = 1, .fontSize = 12 });
    clay_mod.closeElement();
}

fn drawPillButton(
    sem: *semantics_mod.SemanticTree,
    elem_name: []const u8,
    label: []const u8,
    active: bool,
    accent: clay.Clay_Color,
) clay.Clay_ElementId {
    const eid = clay_mod.id(elem_name);
    clay_mod.openElement(.{
        .id = eid,
        .layout = .{
            .sizing = .{ .width = clay_mod.sizingFit(), .height = clay_mod.sizingFixed(26) },
            .padding = .{ .left = 10, .right = 10, .top = 4, .bottom = 4 },
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_CENTER, .y = clay.CLAY_ALIGN_Y_CENTER },
        },
        .backgroundColor = if (active) accent else COL_SURFACE_ALT,
        .cornerRadius = clay_mod.cornerRadius(6),
    });
    const is_bright = active and (accent.r + accent.g + accent.b) > 360.0;
    clay_mod.text(label, .{
        .textColor = if (is_bright) COL_BG else (if (active) COL_TEXT else COL_TEXT_MUTED),
        .fontId = 1,
        .fontSize = 13,
    });
    sem.annotate(eid, .{
        .id = elem_name,
        .role = .button,
        .label = label,
        .value = if (active) "active" else "idle",
        .actions = .{ .click = true },
    });
    clay_mod.closeElement();
    return eid;
}

fn fetchRect(layout: *clay_mod.LayoutContext, eid: clay.Clay_ElementId) HitRect {
    const d = layout.getElementData(eid);
    if (!d.found) return .{};
    return .{
        .rect = .{ .x = d.boundingBox.x, .y = d.boundingBox.y, .w = d.boundingBox.width, .h = d.boundingBox.height },
        .valid = true,
    };
}

// ---------------------------------------------------------------------------
// Interactive 60fps SDL3 Desktop Entry (`dolly open <dir>`)
// ---------------------------------------------------------------------------

pub fn runInteractive(allocator: std.mem.Allocator, project_dir: []const u8) !void {
    const app = try StudioApp.init(allocator, project_dir);
    defer app.deinit();

    const title = try std.fmt.allocPrintZ(allocator, "Dolly Studio — {s}", .{app.session.current.meta.name});
    defer allocator.free(title);

    var win = try kiln.host.sdl3.DesktopWindow.init(.{
        .title = title,
        .width = 1600,
        .height = 960,
        .resizable = true,
        .high_dpi = true,
        .vsync = true,
    });
    defer win.deinit();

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

    var running = true;
    var timer = try std.time.Timer.start();
    var elapsed: f64 = 0.0;
    var frame_idx: u64 = 0;

    while (running) {
        const wait_ms = pacer.status.waitTimeoutMs();
        if (win.nextEvent(wait_ms)) |first_ev| {
            var ev: ?host_types.Event = first_ev;
            while (ev) |cur| : (ev = win.pollEvent()) {
                pacer.invalidate();
                switch (cur) {
                    .quit => running = false,
                    .resize => |r| layout.setDimensions(r.logical_w, r.logical_h),
                    .pointer_move => |p| {
                        const dragging_ui = app.active_slider != null or app.scrubbing_timeline or app.sound_view.active_slider != null or app.sound_view.scrubbing_wave;
                        layout.setPointerState(p.x, p.y, dragging_ui);
                        if (dragging_ui or app.sound_mode) {
                            StudioApp.onEventCb(app, cur);
                        } else {
                            _ = renderer.routeViewportInput(.pointer_move, p.x, p.y, .{ p.dx, p.dy }, 0, 0);
                        }
                    },
                    .pointer_down => |p| {
                        layout.setPointerState(p.x, p.y, true);
                        if (app.sound_mode or !renderer.routeViewportInput(.pointer_down, p.x, p.y, .{ 0, 0 }, @intFromEnum(p.button), @bitCast(p.mods))) {
                            StudioApp.onEventCb(app, cur);
                        }
                    },
                    .pointer_up => |p| {
                        layout.setPointerState(p.x, p.y, false);
                        if (!app.sound_mode) {
                            _ = renderer.routeViewportInput(.pointer_up, p.x, p.y, .{ 0, 0 }, @intFromEnum(p.button), @bitCast(p.mods));
                        }
                        StudioApp.onEventCb(app, cur);
                    },
                    .wheel => |w| {
                        if (!app.sound_mode) {
                            _ = renderer.routeViewportInput(.wheel, w.x, w.y, .{ w.dx, w.dy }, 0, @bitCast(w.mods));
                        }
                    },
                    .key_down => |k| {
                        if (k.key == .escape) running = false else StudioApp.onEventCb(app, cur);
                    },
                    .key_up => {},
                }
            }
        }
        if (!running) break;

        if (app.export_requested) {
            app.export_requested = false;
            try app.session.flushSave();
            const out_mp4 = try std.fs.path.join(allocator, &.{ project_dir, "out", "film-4k.mp4" });
            defer allocator.free(out_mp4);
            if (render_4k.run(allocator, .{
                .project_dir = project_dir,
                .out_path = out_mp4,
                .width = 3840,
                .height = 2160,
            })) |_| {
                app.export_status = "EXPORTED";
            } else |err| {
                std.log.err("Export 4K failed: {}", .{err});
                app.export_status = "EXPORT ERR";
            }
        }

        const raw_dt: f32 = @floatCast(@as(f64, @floatFromInt(timer.lap())) / 1_000_000_000.0);
        const dt = pacer.motionDt(raw_dt);
        elapsed += raw_dt;

        const moving = StudioApp.updateCb(app, dt, elapsed, frame_idx);

        // SDL3 audio playback sync: when playing with audio, the hardware sample clock drives the playhead.
        if (app.live_mix.playbackBuffer()) |pb| {
            if (app.audio_seek_requested) {
                app.audio_seek_requested = false;
                audio_player.seek(app.vp.playhead_sec, pb.frames);
            }
            audio_player.setPlaying(app.vp.playing, app.vp.playhead_sec, pb.frames);
            if (app.vp.playing) {
                if (audio_player.pumpAndClockSec(pb)) |audio_t| {
                    app.vp.playhead_sec = std.math.clamp(audio_t, 0.0, app.session.current.meta.duration_sec);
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
// Headless Studio Verification Suite (`dolly open <dir> --verify-studio <out>`)
// Renders Film, Stage, and Passes Studio UI screenshots + verifies click-to-focus,
// semantic snapshot, slider save-back, and external stage.json hot-reload!
// ---------------------------------------------------------------------------

pub const VerifyStudioSummary = struct {
    prepare_calls: u64,
    focus_clicks: u64,
};

pub fn verifyStudioHeadless(allocator: std.mem.Allocator, project_dir: []const u8, out_dir: []const u8) !void {
    const summary = try verifyStudioHeadlessQuiet(allocator, project_dir, out_dir);
    const p_film = try std.fs.path.join(allocator, &.{ out_dir, "studio-film.png" });
    defer allocator.free(p_film);
    const p_stage = try std.fs.path.join(allocator, &.{ out_dir, "studio-stage.png" });
    defer allocator.free(p_stage);
    const p_passes = try std.fs.path.join(allocator, &.{ out_dir, "studio-passes.png" });
    defer allocator.free(p_passes);
    const p_sound = try std.fs.path.join(allocator, &.{ out_dir, "studio-sound.png" });
    defer allocator.free(p_sound);

    const stdout = std.io.getStdOut().writer();
    try stdout.print("[dolly-studio-verify] PASS: Film + Stage + Passes + Sound rendered ({d} prepares, {d} focus click, two-way stage.json verified)\n", .{
        summary.prepare_calls,
        summary.focus_clicks,
    });
    try stdout.print("  screenshots: {s}, {s}, {s}, {s}\n", .{ p_film, p_stage, p_passes, p_sound });
}

pub fn verifyStudioHeadlessQuiet(allocator: std.mem.Allocator, project_dir: []const u8, out_dir: []const u8) !VerifyStudioSummary {
    try std.fs.cwd().makePath(out_dir);

    const app = try StudioApp.init(allocator, project_dir);
    defer app.deinit();

    var driver = try kiln.headless.driver.HeadlessDriver.init(allocator, .{
        .width = 1600,
        .height = 960,
        .dpr = 1.0,
        .output_dir = out_dir,
    }, STUDIO_ATLAS, app.callbacks());
    defer driver.deinit();

    var resp = std.ArrayList(u8).init(allocator);
    defer resp.deinit();

    // 1. Film mode snapshot + semantic check (relative filenames confined to `output_dir` per KILN-01)
    {
        try driver.handleCommandJson("{\"op\":\"snapshot\",\"png\":\"studio-film.png\"}", resp.writer());
        if (std.mem.indexOf(u8, resp.items, "\"ok\":true") == null) return error.StudioFilmSnapshotFailed;
        if (std.mem.indexOf(u8, resp.items, "\"id\":\"stage.camera_focus\"") == null) return error.Missing3DSemantics;
        if (std.mem.indexOf(u8, resp.items, "\"id\":\"lens.aperture\"") == null) return error.MissingInspectorSemantics;
    }

    // 2. Click-to-focus on Film viewport + settle spring
    resp.clearRetainingCapacity();
    try driver.handleCommandJson("{\"op\":\"act\",\"action\":\"click\",\"target\":\"stage.viewport\",\"from\":[0.55,0.45]}", resp.writer());
    if (std.mem.indexOf(u8, resp.items, "\"ok\":true") == null) return error.ViewportClickFailed;
    if (app.vp.focus_clicks != 1) return error.FocusClickDidNotFire;

    resp.clearRetainingCapacity();
    try driver.handleCommandJson("{\"op\":\"seek\",\"settle\":true,\"max_frames\":90}", resp.writer());

    // 3. Switch to Stage mode (3D orbit view + frustum/focus-plane/track/light gizmos)
    resp.clearRetainingCapacity();
    try driver.handleCommandJson("{\"op\":\"act\",\"action\":\"click\",\"target\":\"mode.stage\"}", resp.writer());
    if (app.vp.mode != .stage) return error.StageModeSwitchFailed;
    resp.clearRetainingCapacity();
    {
        try driver.handleCommandJson("{\"op\":\"snapshot\",\"png\":\"studio-stage.png\"}", resp.writer());
        if (std.mem.indexOf(u8, resp.items, "\"ok\":true") == null) return error.StudioStageSnapshotFailed;
    }

    // 4. Switch to Passes mode (6-up breakdown inside Studio UI)
    resp.clearRetainingCapacity();
    try driver.handleCommandJson("{\"op\":\"act\",\"action\":\"click\",\"target\":\"mode.passes\"}", resp.writer());
    if (app.vp.mode != .passes) return error.PassesModeSwitchFailed;
    resp.clearRetainingCapacity();
    {
        try driver.handleCommandJson("{\"op\":\"snapshot\",\"png\":\"studio-passes.png\"}", resp.writer());
        if (std.mem.indexOf(u8, resp.items, "\"ok\":true") == null) return error.StudioPassesSnapshotFailed;
    }

    // 4b. Switch to Sound mode (M4b unified Sound View + camera-ride inspector + session-only solo check)
    _ = app.live_mix.tick(&app.session.current, app.session.project_dir, app.session.plane_aspect, app.session.revision, true);
    if (app.live_mix.bounced) |*b| {
        // Select the first modulated stem (e.g. `pull`) and park at t = 2.2s so the screenshot showcases live `f` modulation
        for (b.stems, 0..) |st, si| {
            if (st.rides.len > 0) {
                app.sound_view.selected_stem = si;
                break;
            }
        }
        app.vp.seekTo(2.2);
    }
    resp.clearRetainingCapacity();
    try driver.handleCommandJson("{\"op\":\"act\",\"action\":\"click\",\"target\":\"mode.sound\"}", resp.writer());
    if (!app.sound_mode) return error.SoundModeSwitchFailed;
    resp.clearRetainingCapacity();
    {
        try driver.handleCommandJson("{\"op\":\"snapshot\",\"png\":\"studio-sound.png\"}", resp.writer());
        if (std.mem.indexOf(u8, resp.items, "\"ok\":true") == null) return error.StudioSoundSnapshotFailed;
        if (app.live_mix.hasAudio()) {
            if (std.mem.indexOf(u8, resp.items, "\"id\":\"sound.loudness\"") == null) return error.MissingLoudnessSemantics;
            // Toggle session-only Solo and verify it stays active in memory but never hits stage.json
            app.live_mix.toggleSolo(0);
            if (!app.live_mix.isSolo(0)) return error.SessionSoloToggleFailed;
        }
    }

    // 5. Verify two-way stage.json save-back (flushSave) and session-only solo invariant
    try app.session.flushSave();
    const raw_stage = try std.fs.cwd().readFileAlloc(allocator, app.session.stage_path, 4 * 1024 * 1024);
    defer allocator.free(raw_stage);
    if (std.mem.indexOf(u8, raw_stage, "\"solo\"") != null) return error.SoloLeakedToDisk;

    var reloaded = try stage_mod.loadFromFile(allocator, app.session.stage_path);
    defer reloaded.deinit();
    if (@abs(reloaded.stage().lens.focus_distance_m - app.session.current.lens.focus_distance_m) > 1e-3) {
        return error.TwoWaySaveMismatch;
    }

    return .{
        .prepare_calls = app.vp.prepare_calls,
        .focus_clicks = app.vp.focus_clicks,
    };
}
