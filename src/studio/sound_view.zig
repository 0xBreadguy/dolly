const std = @import("std");
const kiln = @import("kiln");
const clay_mod = kiln.layout.clay;
const clay = clay_mod.c;
const semantics_mod = kiln.layout.semantics;
const viewport_mod = kiln.gfx.viewport;

const stage_mod = @import("../project/stage.zig");
const watcher_mod = @import("../project/watcher.zig");
const live_mix_mod = @import("../audio/live_mix.zig");
const mod_mod = @import("../audio/modulation.zig");

const COL_BG = clay_mod.rgba(11, 12, 16, 255);
const COL_SURFACE = clay_mod.rgba(18, 20, 26, 255);
const COL_SURFACE_ALT = clay_mod.rgba(24, 27, 35, 255);
const COL_BORDER = clay_mod.rgba(40, 44, 56, 255);
const COL_TEXT = clay_mod.rgba(238, 241, 247, 255);
const COL_TEXT_MUTED = clay_mod.rgba(148, 156, 174, 255);
const COL_TEXT_DIM = clay_mod.rgba(104, 112, 130, 255);
const COL_ACCENT_BLUE = clay_mod.rgba(58, 152, 248, 255);
const COL_ACCENT_ORANGE = clay_mod.rgba(224, 122, 61, 255);
const COL_ACCENT_AMBER = clay_mod.rgba(242, 176, 62, 255);
const COL_ACCENT_EMERALD = clay_mod.rgba(50, 208, 144, 255);
const COL_ACCENT_ROSE = clay_mod.rgba(238, 108, 168, 255);
const COL_ACCENT_VIOLET = clay_mod.rgba(142, 148, 212, 255);

pub const HitRect = struct {
    rect: viewport_mod.LogicalRect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    valid: bool = false,

    pub fn contains(self: HitRect, x: f32, y: f32) bool {
        return self.valid and viewport_mod.mapPointerToViewport(self.rect, x, y) != null;
    }

    pub fn fracX(self: HitRect, x: f32) f32 {
        if (!self.valid or self.rect.w <= 1.0) return 0.0;
        return std.math.clamp((x - self.rect.x) / self.rect.w, 0.0, 1.0);
    }
};

pub const SoundSliderId = enum(usize) {
    stem_gain = 0,
    stem_pan = 1,
    stem_send = 2,
    stem_lowpass = 3,
    stem_highpass = 4,
    master_lufs = 5,
    master_ceiling = 6,
    master_fade = 7,
};

const SoundSliderSpec = struct {
    id: SoundSliderId,
    sem_id: []const u8,
    label: []const u8,
    unit: []const u8,
    min: f32,
    max: f32,
    color: clay.Clay_Color,
    ride_param: ?mod_mod.RideParam = null,
};

const SOUND_SLIDERS = [_]SoundSliderSpec{
    .{ .id = .stem_gain, .sem_id = "sound.stem.gain", .label = "Gain", .unit = "dB", .min = -36.0, .max = 6.0, .color = COL_ACCENT_ORANGE, .ride_param = .gain_db },
    .{ .id = .stem_pan, .sem_id = "sound.stem.pan", .label = "Pan", .unit = "", .min = -1.0, .max = 1.0, .color = COL_ACCENT_BLUE, .ride_param = .pan },
    .{ .id = .stem_send, .sem_id = "sound.stem.send", .label = "Room Send", .unit = "%", .min = 0.0, .max = 1.0, .color = COL_ACCENT_VIOLET, .ride_param = .send },
    .{ .id = .stem_lowpass, .sem_id = "sound.stem.lowpass", .label = "Lowpass", .unit = "Hz", .min = 60.0, .max = 16000.0, .color = COL_ACCENT_ORANGE, .ride_param = .lowpass_hz },
    .{ .id = .stem_highpass, .sem_id = "sound.stem.highpass", .label = "Highpass", .unit = "Hz", .min = 20.0, .max = 4000.0, .color = COL_ACCENT_EMERALD, .ride_param = .highpass_hz },
    .{ .id = .master_lufs, .sem_id = "sound.master.lufs", .label = "Target LUFS", .unit = "LUFS", .min = -24.0, .max = -10.0, .color = COL_ACCENT_AMBER },
    .{ .id = .master_ceiling, .sem_id = "sound.master.ceiling", .label = "Ceiling", .unit = "dBTP", .min = -3.0, .max = -0.3, .color = COL_ACCENT_ROSE },
    .{ .id = .master_fade, .sem_id = "sound.master.fade", .label = "Fade Out", .unit = "s", .min = 0.0, .max = 2.0, .color = COL_ACCENT_BLUE },
};

pub const SoundViewState = struct {
    selected_stem: usize = 0,
    active_slider: ?SoundSliderId = null,
    scrubbing_wave: bool = false,

    // Cached hit-test rects updated on each layout pass
    stem_rows: [live_mix_mod.MAX_STUDIO_STEMS]HitRect = [_]HitRect{.{}} ** live_mix_mod.MAX_STUDIO_STEMS,
    stem_mute_btns: [live_mix_mod.MAX_STUDIO_STEMS]HitRect = [_]HitRect{.{}} ** live_mix_mod.MAX_STUDIO_STEMS,
    stem_solo_btns: [live_mix_mod.MAX_STUDIO_STEMS]HitRect = [_]HitRect{.{}} ** live_mix_mod.MAX_STUDIO_STEMS,
    marker_btns: [16]HitRect = [_]HitRect{.{}} ** 16,
    slider_rects: [SOUND_SLIDERS.len]HitRect = [_]HitRect{.{}} ** SOUND_SLIDERS.len,
    ride_toggle_btn: HitRect = .{},
    rebounce_btn: HitRect = .{},
    add_scored_btn: HitRect = .{},
    wave_scrub_rect: HitRect = .{},

    /// Returns true if the pointer click was consumed by the Sound view.
    pub fn handlePointerDown(
        self: *SoundViewState,
        x: f32,
        y: f32,
        session: *watcher_mod.StageSession,
        mix: *live_mix_mod.LiveMix,
        playhead_sec: *f64,
        playing: *bool,
        audio_seek_requested: *bool,
    ) bool {
        const s = &session.current;

        if (self.add_scored_btn.contains(x, y)) {
            const scored = stage_mod.makeScoredPreset(s.meta.name, .macro_reveal);
            session.current.schema_version = stage_mod.SCHEMA_VERSION_V2;
            session.current.audio = scored.audio;
            session.forceSaveAndReload() catch {};
            _ = mix.tick(&session.current, session.project_dir, session.plane_aspect, session.revision, true);
            return true;
        }

        if (self.rebounce_btn.contains(x, y)) {
            _ = mix.tick(&session.current, session.project_dir, session.plane_aspect, session.revision, true);
            audio_seek_requested.* = true;
            return true;
        }

        // Story markers
        const m_count = @min(s.cues.len, self.marker_btns.len);
        for (0..m_count) |i| {
            if (self.marker_btns[i].contains(x, y)) {
                playing.* = false;
                playhead_sec.* = std.math.clamp(s.cues[i].t_sec, 0.0, s.meta.duration_sec);
                audio_seek_requested.* = true;
                return true;
            }
        }

        // Stem Mute (persisted) & Solo (session-only — NEVER persisted!)
        if (s.audio) |aud| {
            if (aud.stems) |stems| {
                const sc = @min(stems.len, live_mix_mod.MAX_STUDIO_STEMS);
                for (0..sc) |i| {
                    if (self.stem_mute_btns[i].contains(x, y)) {
                        toggleStemMute(session, i) catch {};
                        return true;
                    }
                    if (self.stem_solo_btns[i].contains(x, y)) {
                        mix.toggleSolo(i);
                        audio_seek_requested.* = true;
                        return true;
                    }
                    if (self.stem_rows[i].contains(x, y)) {
                        self.selected_stem = i;
                        // Also allow clicking inside the waveform half to scrub playhead
                        if (self.wave_scrub_rect.contains(x, y)) {
                            self.scrubbing_wave = true;
                            playing.* = false;
                            playhead_sec.* = self.wave_scrub_rect.fracX(x) * s.meta.duration_sec;
                            audio_seek_requested.* = true;
                        }
                        return true;
                    }
                }
            }
        }

        if (self.ride_toggle_btn.contains(x, y)) {
            toggleSelectedRide(session, self.selected_stem) catch {};
            return true;
        }

        // Right-hand Sound Inspector sliders
        for (SOUND_SLIDERS, 0..) |spec, i| {
            if (self.slider_rects[i].contains(x, y)) {
                self.active_slider = spec.id;
                self.applySliderX(spec.id, x, session);
                return true;
            }
        }

        if (self.wave_scrub_rect.contains(x, y)) {
            self.scrubbing_wave = true;
            playing.* = false;
            playhead_sec.* = self.wave_scrub_rect.fracX(x) * s.meta.duration_sec;
            audio_seek_requested.* = true;
            return true;
        }

        return false;
    }

    pub fn handlePointerMove(
        self: *SoundViewState,
        x: f32,
        session: *watcher_mod.StageSession,
        playhead_sec: *f64,
        audio_seek_requested: *bool,
    ) bool {
        if (self.active_slider) |sid| {
            self.applySliderX(sid, x, session);
            return true;
        }
        if (self.scrubbing_wave) {
            playhead_sec.* = self.wave_scrub_rect.fracX(x) * session.current.meta.duration_sec;
            audio_seek_requested.* = true;
            return true;
        }
        return false;
    }

    pub fn handlePointerUp(self: *SoundViewState) void {
        self.active_slider = null;
        self.scrubbing_wave = false;
    }

    fn applySliderX(self: *SoundViewState, id: SoundSliderId, x: f32, session: *watcher_mod.StageSession) void {
        const idx = @intFromEnum(id);
        const spec = SOUND_SLIDERS[idx];
        const frac = self.slider_rects[idx].fracX(x);
        const val = fracToVal(spec, frac);
        setSoundSliderVal(session, self.selected_stem, id, val) catch {};
    }

    /// Renders the full Sound workspace row (Left/Center scored-to-picture lanes + Right Stem/Master Inspector).
    pub fn layoutWorkspace(
        self: *SoundViewState,
        layout: *clay_mod.LayoutContext,
        sem: *semantics_mod.SemanticTree,
        session: *const watcher_mod.StageSession,
        mix: *const live_mix_mod.LiveMix,
        playhead_sec: f64,
    ) void {
        const s = &session.current;
        const dur_safe = @max(0.01, s.meta.duration_sec);
        const play_frac: f32 = @floatCast(std.math.clamp(playhead_sec / dur_safe, 0.0, 1.0));

        // Reset dynamic hit rects
        for (0..self.stem_rows.len) |i| {
            self.stem_rows[i] = .{};
            self.stem_mute_btns[i] = .{};
            self.stem_solo_btns[i] = .{};
        }
        for (0..self.marker_btns.len) |i| self.marker_btns[i] = .{};
        for (0..self.slider_rects.len) |i| self.slider_rects[i] = .{};
        self.ride_toggle_btn = .{};
        self.rebounce_btn = .{};
        self.add_scored_btn = .{};
        self.wave_scrub_rect = .{};

        clay_mod.openElement(.{
            .id = clay_mod.id("sound.workspace"),
            .layout = .{
                .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingGrow() },
                .childGap = 10,
                .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
            },
        });

        // ---------------------------------------------------------------
        // LEFT/CENTER: SCORED-TO-PICTURE LANES + PLAYHEAD METERS & EBU R128
        // ---------------------------------------------------------------
        clay_mod.openElement(.{
            .id = clay_mod.id("sound.main_col"),
            .layout = .{
                .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingGrow() },
                .childGap = 8,
                .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
            },
        });

        // Top Card: Markers + Stem Waveform Lanes + Camera Ride Lanes
        clay_mod.openElement(.{
            .id = clay_mod.id("sound.tracks_card"),
            .layout = .{
                .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingGrow() },
                .padding = .{ .left = 12, .right = 12, .top = 10, .bottom = 10 },
                .childGap = 6,
                .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
            },
            .backgroundColor = COL_SURFACE,
            .cornerRadius = clay_mod.cornerRadius(12),
            .border = .{ .color = COL_BORDER, .width = clay_mod.borderAll(1) },
        });

        // Markers row
        var marker_ids: [16]clay.Clay_ElementId = undefined;
        const m_count = @min(s.cues.len, marker_ids.len);
        clay_mod.openElement(.{
            .id = clay_mod.id("sound.markers_row"),
            .layout = .{
                .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(26) },
                .childGap = 6,
                .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
            },
        });
        clay_mod.openElement(.{
            .id = clay_mod.id("sound.markers_lbl"),
            .layout = .{ .sizing = .{ .width = clay_mod.sizingFixed(196), .height = clay_mod.sizingGrow() }, .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER } },
        });
        clay_mod.text("STORY MARKERS", .{ .textColor = COL_TEXT_DIM, .fontId = 2, .fontSize = 12 });
        clay_mod.closeElement();

        for (0..m_count) |mi| {
            const cue = s.cues[mi];
            const mcol = if (std.mem.eql(u8, cue.kind, "audio_beat"))
                COL_ACCENT_ORANGE
            else if (std.mem.eql(u8, cue.kind, "state_cut"))
                COL_ACCENT_BLUE
            else
                COL_TEXT_MUTED;
            marker_ids[mi] = clay_mod.idIndexed("sound.marker", @intCast(mi));
            clay_mod.openElement(.{
                .id = marker_ids[mi],
                .layout = .{
                    .sizing = .{ .width = clay_mod.sizingFit(), .height = clay_mod.sizingFixed(22) },
                    .padding = .{ .left = 8, .right = 8, .top = 2, .bottom = 2 },
                    .childAlignment = .{ .x = clay.CLAY_ALIGN_X_CENTER, .y = clay.CLAY_ALIGN_Y_CENTER },
                },
                .backgroundColor = COL_SURFACE_ALT,
                .cornerRadius = clay_mod.cornerRadius(5),
                .border = .{ .color = mcol, .width = clay_mod.borderAll(1) },
            });
            clay_mod.text(
                layout.fmt("{s} · {d:.1}s", .{ cue.label orelse cue.id, cue.t_sec }),
                .{ .textColor = mcol, .fontId = 2, .fontSize = 11 },
            );
            clay_mod.closeElement();
        }
        clay_mod.closeElement(); // sound.markers_row

        var stem_row_ids: [live_mix_mod.MAX_STUDIO_STEMS]clay.Clay_ElementId = undefined;
        var mute_btn_ids: [live_mix_mod.MAX_STUDIO_STEMS]clay.Clay_ElementId = undefined;
        var solo_btn_ids: [live_mix_mod.MAX_STUDIO_STEMS]clay.Clay_ElementId = undefined;
        var rendered_stems: usize = 0;
        var id_add_scored: ?clay.Clay_ElementId = null;
        var id_wave_ref: ?clay.Clay_ElementId = null;

        if (mix.bounced) |*b| {
            const sc = @min(b.stems.len, 6);
            rendered_stems = sc;
            if (self.selected_stem >= sc and sc > 0) self.selected_stem = 0;

            for (0..sc) |si| {
                const st = &b.stems[si];
                const is_sel = (self.selected_stem == si);
                const is_solo = mix.isSolo(si);
                const stem_col = parseClayHex(st.color) orelse COL_ACCENT_BLUE;

                stem_row_ids[si] = clay_mod.idIndexed("sound.stem_row", @intCast(si));
                clay_mod.openElement(.{
                    .id = stem_row_ids[si],
                    .layout = .{
                        .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(52) },
                        .childGap = 8,
                        .padding = .{ .left = 6, .right = 8, .top = 4, .bottom = 4 },
                        .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                        .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
                    },
                    .backgroundColor = if (is_sel) clay_mod.rgba(25, 29, 39, 255) else COL_BG,
                    .cornerRadius = clay_mod.cornerRadius(8),
                    .border = .{ .color = if (is_sel) stem_col else COL_BORDER, .width = clay_mod.borderAll(1) },
                });

                // Color indicator bar
                clay_mod.openElement(.{
                    .id = clay_mod.idIndexed("sound.st_bar", @intCast(si)),
                    .layout = .{ .sizing = .{ .width = clay_mod.sizingFixed(4), .height = clay_mod.sizingGrow() } },
                    .backgroundColor = stem_col,
                    .cornerRadius = clay_mod.cornerRadius(2),
                });
                clay_mod.closeElement();

                // Left gutter: label + Mute (persisted) + Solo (session-only)
                clay_mod.openElement(.{
                    .id = clay_mod.idIndexed("sound.st_hdr", @intCast(si)),
                    .layout = .{
                        .sizing = .{ .width = clay_mod.sizingFixed(184), .height = clay_mod.sizingGrow() },
                        .childGap = 6,
                        .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                        .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
                    },
                });
                clay_mod.openElement(.{
                    .id = clay_mod.idIndexed("sound.st_txt", @intCast(si)),
                    .layout = .{
                        .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingGrow() },
                        .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
                        .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
                    },
                });
                clay_mod.text(st.label, .{ .textColor = if (st.mute) COL_TEXT_DIM else COL_TEXT, .fontId = 1, .fontSize = 13 });
                const st_lufs = if (si < b.report.stems.len) b.report.stems[si].metrics.integrated_lufs else -70.0;
                clay_mod.text(layout.fmt("{d:.1} LUFS", .{st_lufs}), .{ .textColor = COL_TEXT_DIM, .fontId = 2, .fontSize = 11 });
                clay_mod.closeElement();

                // [M] Mute button
                mute_btn_ids[si] = clay_mod.idIndexed("sound.stem.mute", @intCast(si));
                clay_mod.openElement(.{
                    .id = mute_btn_ids[si],
                    .layout = .{
                        .sizing = .{ .width = clay_mod.sizingFixed(24), .height = clay_mod.sizingFixed(24) },
                        .childAlignment = .{ .x = clay.CLAY_ALIGN_X_CENTER, .y = clay.CLAY_ALIGN_Y_CENTER },
                    },
                    .backgroundColor = if (st.mute) COL_ACCENT_ROSE else COL_SURFACE_ALT,
                    .cornerRadius = clay_mod.cornerRadius(4),
                });
                clay_mod.text("M", .{ .textColor = if (st.mute) COL_BG else COL_TEXT_MUTED, .fontId = 2, .fontSize = 12 });
                sem.annotate(mute_btn_ids[si], .{
                    .id = layout.fmt("sound.stem.{s}.mute", .{st.id}),
                    .role = .button,
                    .label = layout.fmt("Mute {s}", .{st.label}),
                    .value = if (st.mute) "muted" else "active",
                    .actions = .{ .click = true },
                });
                clay_mod.closeElement();

                // [S] Solo button (session-only!)
                solo_btn_ids[si] = clay_mod.idIndexed("sound.stem.solo", @intCast(si));
                clay_mod.openElement(.{
                    .id = solo_btn_ids[si],
                    .layout = .{
                        .sizing = .{ .width = clay_mod.sizingFixed(24), .height = clay_mod.sizingFixed(24) },
                        .childAlignment = .{ .x = clay.CLAY_ALIGN_X_CENTER, .y = clay.CLAY_ALIGN_Y_CENTER },
                    },
                    .backgroundColor = if (is_solo) COL_ACCENT_AMBER else COL_SURFACE_ALT,
                    .cornerRadius = clay_mod.cornerRadius(4),
                });
                clay_mod.text("S", .{ .textColor = if (is_solo) COL_BG else COL_TEXT_MUTED, .fontId = 2, .fontSize = 12 });
                sem.annotate(solo_btn_ids[si], .{
                    .id = layout.fmt("sound.stem.{s}.solo", .{st.id}),
                    .role = .button,
                    .label = layout.fmt("Solo {s} (session only)", .{st.label}),
                    .value = if (is_solo) "solo" else "off",
                    .actions = .{ .click = true },
                });
                clay_mod.closeElement();

                clay_mod.closeElement(); // st_hdr

                // Waveform bar lane (64 min/max peak columns)
                const wave_id = clay_mod.idIndexed("sound.st_wave", @intCast(si));
                if (id_wave_ref == null) id_wave_ref = wave_id;
                drawWaveformStrip(wave_id, &mix.stem_peaks[si], stem_col, play_frac, 40.0, st.mute);

                sem.annotate(stem_row_ids[si], .{
                    .id = layout.fmt("sound.stem.{s}", .{st.id}),
                    .role = .button,
                    .label = st.label,
                    .value = if (is_sel) "selected" else "stem",
                    .actions = .{ .click = true },
                });
                clay_mod.closeElement(); // stem_row

                // Camera-Ride Sub-Lane (`f RIDES THE CAMERA`) beneath modulated stems
                for (st.rides) |*ride| {
                    if (!ride.enabled) continue;
                    const live_v = mix.liveRideValue(si, ride.param, playhead_sec) orelse ride.min_val;
                    clay_mod.openElement(.{
                        .id = clay_mod.idIndexed("sound.ride_row", @intCast(si)),
                        .layout = .{
                            .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(32) },
                            .childGap = 8,
                            .padding = .{ .left = 6, .right = 8, .top = 3, .bottom = 3 },
                            .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
                        },
                        .backgroundColor = clay_mod.rgba(26, 20, 17, 255),
                        .cornerRadius = clay_mod.cornerRadius(6),
                        .border = .{ .color = clay_mod.rgba(110, 62, 34, 255), .width = clay_mod.borderAll(1) },
                    });
                    clay_mod.openElement(.{
                        .id = clay_mod.idIndexed("sound.rd_lbl", @intCast(si)),
                        .layout = .{
                            .sizing = .{ .width = clay_mod.sizingFixed(192), .height = clay_mod.sizingGrow() },
                            .childGap = 6,
                            .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
                        },
                    });
                    clay_mod.text("f", .{ .textColor = COL_ACCENT_ORANGE, .fontId = 2, .fontSize = 13 });
                    clay_mod.text(
                        layout.fmt("{s} · {d}", .{ ride.param_name, @as(i32, @intFromFloat(@round(live_v))) }),
                        .{ .textColor = COL_TEXT_MUTED, .fontId = 2, .fontSize = 11 },
                    );
                    clay_mod.closeElement();
                    drawRideStrip(clay_mod.idIndexed("sound.rd_curve", @intCast(si)), &mix.ride_bins[si], play_frac, 22.0);
                    clay_mod.closeElement();
                    break;
                }
            }

            // Shared Convolution Reverb Return Lane
            clay_mod.openElement(.{
                .id = clay_mod.id("sound.reverb_row"),
                .layout = .{
                    .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(44) },
                    .childGap = 8,
                    .padding = .{ .left = 6, .right = 8, .top = 4, .bottom = 4 },
                    .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                    .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
                },
                .backgroundColor = COL_BG,
                .cornerRadius = clay_mod.cornerRadius(8),
                .border = .{ .color = COL_BORDER, .width = clay_mod.borderAll(1) },
            });
            clay_mod.openElement(.{
                .id = clay_mod.id("sound.rev_bar"),
                .layout = .{ .sizing = .{ .width = clay_mod.sizingFixed(4), .height = clay_mod.sizingGrow() } },
                .backgroundColor = COL_ACCENT_VIOLET,
                .cornerRadius = clay_mod.cornerRadius(2),
            });
            clay_mod.closeElement();
            clay_mod.openElement(.{
                .id = clay_mod.id("sound.rev_hdr"),
                .layout = .{
                    .sizing = .{ .width = clay_mod.sizingFixed(184), .height = clay_mod.sizingGrow() },
                    .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
                    .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
                },
            });
            clay_mod.text("Room Reverb", .{ .textColor = COL_TEXT_MUTED, .fontId = 1, .fontSize = 13 });
            clay_mod.text(layout.fmt("FFT bus · {d:.1} LUFS", .{b.report.reverb_return_lufs}), .{ .textColor = COL_TEXT_DIM, .fontId = 2, .fontSize = 11 });
            clay_mod.closeElement();
            drawWaveformStrip(clay_mod.id("sound.rev_wave"), &mix.reverb_peaks, COL_ACCENT_VIOLET, play_frac, 32.0, mix.solo_mask != 0);
            clay_mod.closeElement();
        } else {
            // Empty state for projects without `stage.audio`
            clay_mod.openElement(.{
                .id = clay_mod.id("sound.empty"),
                .layout = .{
                    .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingGrow() },
                    .childGap = 10,
                    .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
                    .childAlignment = .{ .x = clay.CLAY_ALIGN_X_CENTER, .y = clay.CLAY_ALIGN_Y_CENTER },
                },
            });
            clay_mod.text("No soundtrack configured in stage.json", .{ .textColor = COL_TEXT_MUTED, .fontId = 1, .fontSize = 16 });
            clay_mod.text("Add procedural camera-ridden stems or run `dolly audio import <wav>`", .{ .textColor = COL_TEXT_DIM, .fontId = 0, .fontSize = 13 });
            const eid = clay_mod.id("sound.add_scored");
            id_add_scored = eid;
            clay_mod.openElement(.{
                .id = eid,
                .layout = .{
                    .sizing = .{ .width = clay_mod.sizingFit(), .height = clay_mod.sizingFixed(32) },
                    .padding = .{ .left = 14, .right = 14, .top = 6, .bottom = 6 },
                    .childAlignment = .{ .x = clay.CLAY_ALIGN_X_CENTER, .y = clay.CLAY_ALIGN_Y_CENTER },
                },
                .backgroundColor = COL_ACCENT_ORANGE,
                .cornerRadius = clay_mod.cornerRadius(6),
            });
            clay_mod.text("+ ADD SCORED PRESET", .{ .textColor = COL_BG, .fontId = 1, .fontSize = 13 });
            sem.annotate(eid, .{ .id = "sound.add_scored", .role = .button, .label = "Add Scored Preset", .actions = .{ .click = true } });
            clay_mod.closeElement();
            clay_mod.closeElement();
        }

        clay_mod.closeElement(); // sound.tracks_card

        // Bottom Analytics Row: Playhead Levels (left) + EBU R128 Loudness (right)
        clay_mod.openElement(.{
            .id = clay_mod.id("sound.analytics_row"),
            .layout = .{
                .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(152) },
                .childGap = 8,
                .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
            },
        });

        // Left Card: Levels at Playhead
        clay_mod.openElement(.{
            .id = clay_mod.id("sound.levels_card"),
            .layout = .{
                .sizing = .{ .width = clay_mod.sizingPercent(0.48), .height = clay_mod.sizingGrow() },
                .padding = .{ .left = 12, .right = 12, .top = 10, .bottom = 10 },
                .childGap = 5,
                .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
            },
            .backgroundColor = COL_SURFACE,
            .cornerRadius = clay_mod.cornerRadius(12),
            .border = .{ .color = COL_BORDER, .width = clay_mod.borderAll(1) },
        });
        clay_mod.text("LEVELS AT PLAYHEAD · DBFS", .{ .textColor = COL_TEXT_DIM, .fontId = 2, .fontSize = 11 });
        const levels = mix.levelsAt(playhead_sec);
        if (mix.bounced) |*b| {
            const sc = @min(levels.stem_count, 4);
            for (0..sc) |si| {
                const col = parseClayHex(b.stems[si].color) orelse COL_ACCENT_BLUE;
                drawMeterRow(layout, clay_mod.idIndexed("sound.mtr", @intCast(si)), b.stems[si].label, levels.stem_db[si], col);
            }
            drawMeterRow(layout, clay_mod.id("sound.mtr_rev"), "Reverb", levels.reverb_db, COL_ACCENT_VIOLET);
            drawMeterRow(layout, clay_mod.id("sound.mtr_mst"), "Master", levels.master_db, COL_TEXT);
        } else {
            clay_mod.text("Idle — add audio to meter playhead levels", .{ .textColor = COL_TEXT_DIM, .fontId = 0, .fontSize = 12 });
        }
        clay_mod.closeElement(); // sound.levels_card

        // Right Card: EBU R128 Loudness Panel + Rolling Short-Term Graph
        const lufs_card_id = clay_mod.id("sound.loudness");
        clay_mod.openElement(.{
            .id = lufs_card_id,
            .layout = .{
                .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingGrow() },
                .padding = .{ .left = 12, .right = 12, .top = 10, .bottom = 10 },
                .childGap = 6,
                .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
            },
            .backgroundColor = COL_SURFACE,
            .cornerRadius = clay_mod.cornerRadius(12),
            .border = .{ .color = COL_BORDER, .width = clay_mod.borderAll(1) },
        });
        if (mix.bounced) |*b| {
            const m = b.report.master;
            clay_mod.openElement(.{
                .id = clay_mod.id("sound.lufs_hdr"),
                .layout = .{
                    .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(20) },
                    .childGap = 14,
                    .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                    .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
                },
            });
            clay_mod.text("LOUDNESS · EBU R128", .{ .textColor = COL_TEXT_DIM, .fontId = 2, .fontSize = 11 });
            clay_mod.text(layout.fmt("INT {d:.1} LUFS", .{m.integrated_lufs}), .{ .textColor = COL_ACCENT_ORANGE, .fontId = 2, .fontSize = 12 });
            clay_mod.text(layout.fmt("TP {d:.1} dBTP", .{m.true_peak_dbtp}), .{ .textColor = COL_ACCENT_EMERALD, .fontId = 2, .fontSize = 12 });
            clay_mod.text(layout.fmt("LRA {d:.1} LU", .{m.lra_lu}), .{ .textColor = COL_TEXT_MUTED, .fontId = 2, .fontSize = 12 });
            clay_mod.closeElement();

            // Rolling short-term LUFS sparkline (40 bars)
            clay_mod.openElement(.{
                .id = clay_mod.id("sound.lufs_graph"),
                .layout = .{
                    .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingGrow() },
                    .padding = .{ .left = 4, .right = 4, .top = 6, .bottom = 4 },
                    .childGap = 2,
                    .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                    .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_BOTTOM },
                },
                .backgroundColor = COL_BG,
                .cornerRadius = clay_mod.cornerRadius(6),
                .border = .{ .color = COL_BORDER, .width = clay_mod.borderAll(1) },
            });
            const series = b.report.short_term_10hz_lufs;
            const n_bars: usize = 40;
            const play_bar: usize = @min(n_bars - 1, @as(usize, @intFromFloat(@round(play_frac * @as(f32, @floatFromInt(n_bars - 1))))));
            for (0..n_bars) |bi| {
                const lufs_val: f32 = if (series.len > 0) blk: {
                    const idx = @min(series.len - 1, (bi * series.len) / n_bars);
                    break :blk series[idx];
                } else -48.0;
                const norm = std.math.clamp((lufs_val - (-48.0)) / 48.0, 0.05, 1.0);
                const bh = @max(@as(f32, 3.0), norm * 84.0);
                clay_mod.openElement(.{
                    .id = clay_mod.idIndexed("sound.lb", @intCast(bi)),
                    .layout = .{ .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(bh) } },
                    .backgroundColor = if (bi == play_bar) COL_ACCENT_ORANGE else clay_mod.rgba(182, 192, 210, 195),
                    .cornerRadius = clay_mod.cornerRadius(1),
                });
                clay_mod.closeElement();
            }
            clay_mod.closeElement();

            sem.annotate(lufs_card_id, .{
                .id = "sound.loudness",
                .role = .panel,
                .label = "EBU R128 Loudness",
                .value = layout.fmt("{d:.1} LUFS / {d:.1} dBTP", .{ m.integrated_lufs, m.true_peak_dbtp }),
            });
        } else {
            clay_mod.text("LOUDNESS · EBU R128", .{ .textColor = COL_TEXT_DIM, .fontId = 2, .fontSize = 11 });
            clay_mod.text("Bounce audio to inspect Integrated LUFS, True Peak, and LRA.", .{ .textColor = COL_TEXT_DIM, .fontId = 0, .fontSize = 12 });
        }
        clay_mod.closeElement(); // sound.loudness

        clay_mod.closeElement(); // sound.analytics_row
        clay_mod.closeElement(); // sound.main_col

        // ---------------------------------------------------------------
        // RIGHT-HAND INSPECTOR (312px — Horizontal Sliders + Orange `f` Badges)
        // ---------------------------------------------------------------
        clay_mod.openElement(.{
            .id = clay_mod.id("sound.inspector"),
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

        var sl_ids: [SOUND_SLIDERS.len]?clay.Clay_ElementId = .{null} ** SOUND_SLIDERS.len;
        var id_ride_toggle: ?clay.Clay_ElementId = null;
        var id_rebounce: ?clay.Clay_ElementId = null;

        if (s.audio) |aud| {
            if (aud.stems) |stems| {
                if (stems.len > 0) {
                    const si = @min(self.selected_stem, stems.len - 1);
                    const st = stems[si];
                    drawMiniHeader(layout.fmt("STEM · {s}", .{st.label orelse st.id}));

                    for (0..5) |i| {
                        const spec = SOUND_SLIDERS[i];
                        const live_ridden = if (spec.ride_param) |rp| mix.liveRideValue(si, rp, playhead_sec) else null;
                        const val = live_ridden orelse getSoundSliderVal(s, si, spec.id);
                        sl_ids[i] = drawSoundSlider(layout, sem, spec, val, live_ridden != null);
                    }

                    // Camera Ride toggle row if stem has a ride
                    if (st.rides.len > 0) {
                        const r = st.rides[0];
                        drawMiniHeader("CAMERA RIDE (f)");
                        clay_mod.openElement(.{
                            .id = clay_mod.id("sound.ride_card"),
                            .layout = .{
                                .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(48) },
                                .padding = .{ .left = 10, .right = 10, .top = 6, .bottom = 6 },
                                .childGap = 6,
                                .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                                .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
                            },
                            .backgroundColor = COL_BG,
                            .cornerRadius = clay_mod.cornerRadius(8),
                            .border = .{ .color = if (r.enabled) COL_ACCENT_ORANGE else COL_BORDER, .width = clay_mod.borderAll(1) },
                        });
                        clay_mod.openElement(.{
                            .id = clay_mod.id("sound.ride_info"),
                            .layout = .{ .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingGrow() }, .layoutDirection = clay.CLAY_TOP_TO_BOTTOM, .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER } },
                        });
                        clay_mod.text(layout.fmt("f {s} <- {s}", .{ r.param, r.from }), .{ .textColor = COL_ACCENT_ORANGE, .fontId = 2, .fontSize = 11 });
                        clay_mod.text(layout.fmt("{d}..{d} ({s})", .{ @as(i32, @intFromFloat(@round(r.out[0]))), @as(i32, @intFromFloat(@round(r.out[1]))), r.curve }), .{ .textColor = COL_TEXT_DIM, .fontId = 2, .fontSize = 11 });
                        clay_mod.closeElement();

                        const rt_id = clay_mod.id("sound.ride.toggle");
                        id_ride_toggle = rt_id;
                        clay_mod.openElement(.{
                            .id = rt_id,
                            .layout = .{
                                .sizing = .{ .width = clay_mod.sizingFixed(46), .height = clay_mod.sizingFixed(24) },
                                .childAlignment = .{ .x = clay.CLAY_ALIGN_X_CENTER, .y = clay.CLAY_ALIGN_Y_CENTER },
                            },
                            .backgroundColor = if (r.enabled) COL_ACCENT_ORANGE else COL_SURFACE_ALT,
                            .cornerRadius = clay_mod.cornerRadius(5),
                        });
                        clay_mod.text(if (r.enabled) "READ" else "OFF", .{ .textColor = if (r.enabled) COL_BG else COL_TEXT_MUTED, .fontId = 2, .fontSize = 11 });
                        sem.annotate(rt_id, .{ .id = "sound.ride.toggle", .role = .button, .label = "Toggle Camera Ride", .value = if (r.enabled) "read" else "off", .actions = .{ .click = true } });
                        clay_mod.closeElement();
                        clay_mod.closeElement();
                    }
                }
            }

            drawMiniHeader("MASTER BUS (48 KHZ)");
            for (5..8) |i| {
                const spec = SOUND_SLIDERS[i];
                const val = getSoundSliderVal(s, self.selected_stem, spec.id);
                sl_ids[i] = drawSoundSlider(layout, sem, spec, val, false);
            }

            // Re-bounce action button + latency readout
            const rb_id = clay_mod.id("sound.rebounce");
            id_rebounce = rb_id;
            clay_mod.openElement(.{
                .id = rb_id,
                .layout = .{
                    .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(30) },
                    .childAlignment = .{ .x = clay.CLAY_ALIGN_X_CENTER, .y = clay.CLAY_ALIGN_Y_CENTER },
                },
                .backgroundColor = COL_SURFACE_ALT,
                .cornerRadius = clay_mod.cornerRadius(6),
                .border = .{ .color = COL_BORDER, .width = clay_mod.borderAll(1) },
            });
            clay_mod.text(layout.fmt("RE-BOUNCE · {s} ({d}ms)", .{ mix.status, @as(i32, @intFromFloat(@round(mix.last_bounce_ms))) }), .{ .textColor = COL_TEXT, .fontId = 2, .fontSize = 12 });
            sem.annotate(rb_id, .{ .id = "sound.rebounce", .role = .button, .label = "Re-bounce Audio", .value = mix.status, .actions = .{ .click = true } });
            clay_mod.closeElement();
        } else {
            drawMiniHeader("DOLLY SOUND");
            clay_mod.text("Fixed 48 kHz f32 stem strip, camera rides (f), offline FFT room reverb, and EBU R128 mastering.", .{ .textColor = COL_TEXT_DIM, .fontId = 0, .fontSize = 12 });
        }

        clay_mod.closeElement(); // sound.inspector
        clay_mod.closeElement(); // sound.workspace

        // Capture layout hit rects
        for (0..m_count) |mi| self.marker_btns[mi] = fetchRect(layout, marker_ids[mi]);
        for (0..rendered_stems) |si| {
            self.stem_rows[si] = fetchRect(layout, stem_row_ids[si]);
            self.stem_mute_btns[si] = fetchRect(layout, mute_btn_ids[si]);
            self.stem_solo_btns[si] = fetchRect(layout, solo_btn_ids[si]);
        }
        for (0..SOUND_SLIDERS.len) |i| {
            if (sl_ids[i]) |eid| self.slider_rects[i] = fetchRect(layout, eid);
        }
        if (id_ride_toggle) |eid| self.ride_toggle_btn = fetchRect(layout, eid);
        if (id_rebounce) |eid| self.rebounce_btn = fetchRect(layout, eid);
        if (id_add_scored) |eid| self.add_scored_btn = fetchRect(layout, eid);
        if (id_wave_ref) |eid| self.wave_scrub_rect = fetchRect(layout, eid);
    }
};

fn drawWaveformStrip(
    eid: clay.Clay_ElementId,
    bins: *const [live_mix_mod.WAVE_BINS]f32,
    col: clay.Clay_Color,
    play_frac: f32,
    max_h: f32,
    dimmed: bool,
) void {
    clay_mod.openElement(.{
        .id = eid,
        .layout = .{
            .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingGrow() },
            .padding = .{ .left = 4, .right = 4, .top = 2, .bottom = 2 },
            .childGap = 2,
            .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
        },
        .backgroundColor = clay_mod.rgba(14, 16, 21, 255),
        .cornerRadius = clay_mod.cornerRadius(5),
    });
    const play_bin: usize = @min(live_mix_mod.WAVE_BINS - 1, @as(usize, @intFromFloat(@round(play_frac * @as(f32, @floatFromInt(live_mix_mod.WAVE_BINS - 1))))));
    const bar_col = if (dimmed) clay_mod.rgba(col.r, col.g, col.b, 60) else col;
    for (0..live_mix_mod.WAVE_BINS) |bi| {
        const amp = bins[bi];
        const bh = @max(@as(f32, 2.0), amp * max_h);
        const is_ph = (bi == play_bin);
        clay_mod.openElement(.{
            .id = clay_mod.idIndexed("sw.b", @intCast(eid.id ^ @as(u32, @intCast(bi * 31)))),
            .layout = .{ .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(if (is_ph) max_h else bh) } },
            .backgroundColor = if (is_ph) COL_ACCENT_ORANGE else bar_col,
            .cornerRadius = clay_mod.cornerRadius(1),
        });
        clay_mod.closeElement();
    }
    clay_mod.closeElement();
}

fn drawRideStrip(
    eid: clay.Clay_ElementId,
    bins: *const [live_mix_mod.WAVE_BINS]f32,
    play_frac: f32,
    max_h: f32,
) void {
    clay_mod.openElement(.{
        .id = eid,
        .layout = .{
            .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingGrow() },
            .padding = .{ .left = 4, .right = 4, .top = 2, .bottom = 2 },
            .childGap = 2,
            .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_BOTTOM },
        },
        .backgroundColor = clay_mod.rgba(18, 15, 14, 255),
        .cornerRadius = clay_mod.cornerRadius(4),
    });
    const play_bin: usize = @min(live_mix_mod.WAVE_BINS - 1, @as(usize, @intFromFloat(@round(play_frac * @as(f32, @floatFromInt(live_mix_mod.WAVE_BINS - 1))))));
    for (0..live_mix_mod.WAVE_BINS) |bi| {
        const bh = @max(@as(f32, 2.0), bins[bi] * max_h);
        const is_ph = (bi == play_bin);
        clay_mod.openElement(.{
            .id = clay_mod.idIndexed("sr.b", @intCast(eid.id ^ @as(u32, @intCast(bi * 37)))),
            .layout = .{ .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(bh) } },
            .backgroundColor = if (is_ph) COL_TEXT else COL_ACCENT_ORANGE,
            .cornerRadius = clay_mod.cornerRadius(1),
        });
        clay_mod.closeElement();
    }
    clay_mod.closeElement();
}

fn drawMeterRow(
    layout: *clay_mod.LayoutContext,
    eid: clay.Clay_ElementId,
    label: []const u8,
    db: f32,
    col: clay.Clay_Color,
) void {
    const frac = live_mix_mod.dbToMeterFrac(db);
    clay_mod.openElement(.{
        .id = eid,
        .layout = .{
            .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(16) },
            .childGap = 8,
            .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
        },
    });
    clay_mod.openElement(.{
        .id = clay_mod.idIndexed("ml.n", eid.id),
        .layout = .{ .sizing = .{ .width = clay_mod.sizingFixed(74), .height = clay_mod.sizingGrow() }, .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER } },
    });
    clay_mod.text(label, .{ .textColor = COL_TEXT_MUTED, .fontId = 0, .fontSize = 11 });
    clay_mod.closeElement();

    clay_mod.openElement(.{
        .id = clay_mod.idIndexed("ml.t", eid.id),
        .layout = .{
            .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(7) },
            .padding = clay_mod.paddingAll(1),
            .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
        },
        .backgroundColor = COL_BG,
        .cornerRadius = clay_mod.cornerRadius(3),
    });
    if (frac > 0.01) {
        clay_mod.openElement(.{
            .id = clay_mod.idIndexed("ml.f", eid.id),
            .layout = .{ .sizing = .{ .width = clay_mod.sizingPercent(frac), .height = clay_mod.sizingGrow() } },
            .backgroundColor = col,
            .cornerRadius = clay_mod.cornerRadius(2),
        });
        clay_mod.closeElement();
    }
    clay_mod.closeElement();

    clay_mod.openElement(.{
        .id = clay_mod.idIndexed("ml.v", eid.id),
        .layout = .{ .sizing = .{ .width = clay_mod.sizingFixed(42), .height = clay_mod.sizingGrow() }, .childAlignment = .{ .x = clay.CLAY_ALIGN_X_RIGHT, .y = clay.CLAY_ALIGN_Y_CENTER } },
    });
    const db_str = if (db <= -90.0) "-inf" else layout.fmt("{d:.1}", .{db});
    clay_mod.text(db_str, .{ .textColor = COL_TEXT_DIM, .fontId = 2, .fontSize = 11 });
    clay_mod.closeElement();
    clay_mod.closeElement();
}

fn drawSoundSlider(
    layout: *clay_mod.LayoutContext,
    sem: *semantics_mod.SemanticTree,
    spec: SoundSliderSpec,
    val: f32,
    is_ridden: bool,
) clay.Clay_ElementId {
    const frac = valToFrac(spec, val);
    const row_id = clay_mod.id(spec.sem_id);
    const sid_u32: u32 = @intCast(@intFromEnum(spec.id));

    clay_mod.openElement(.{
        .id = row_id,
        .layout = .{
            .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(32) },
            .childGap = 4,
            .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
        },
    });
    clay_mod.openElement(.{
        .id = clay_mod.idIndexed("ssl.hdr", sid_u32),
        .layout = .{
            .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(16) },
            .childGap = 6,
            .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_BOTTOM },
        },
    });
    clay_mod.text(spec.label, .{ .textColor = COL_TEXT_MUTED, .fontId = 0, .fontSize = 13 });
    if (is_ridden) {
        clay_mod.text("f", .{ .textColor = COL_ACCENT_ORANGE, .fontId = 2, .fontSize = 12 });
    }
    clay_mod.openElement(.{
        .id = clay_mod.idIndexed("ssl.sp", sid_u32),
        .layout = .{ .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(1) } },
    });
    clay_mod.closeElement();

    const val_str = if (std.mem.eql(u8, spec.unit, "%"))
        layout.fmt("{d}%", .{@as(i32, @intFromFloat(@round(val * 100.0)))})
    else if (std.mem.eql(u8, spec.unit, "Hz"))
        layout.fmt("{d} Hz", .{@as(i32, @intFromFloat(@round(val)))})
    else if (spec.unit.len > 0)
        layout.fmt("{d:.1} {s}", .{ val, spec.unit })
    else
        layout.fmt("{d:.2}", .{val});
    clay_mod.text(val_str, .{ .textColor = if (is_ridden) COL_ACCENT_ORANGE else COL_TEXT, .fontId = 2, .fontSize = 12 });
    clay_mod.closeElement();

    clay_mod.openElement(.{
        .id = clay_mod.idIndexed("ssl.trk", sid_u32),
        .layout = .{
            .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(9) },
            .padding = clay_mod.paddingAll(1),
            .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
        },
        .backgroundColor = COL_BG,
        .cornerRadius = clay_mod.cornerRadius(4),
        .border = .{ .color = if (is_ridden) COL_ACCENT_ORANGE else COL_BORDER, .width = clay_mod.borderAll(1) },
    });
    if (frac > 0.004) {
        clay_mod.openElement(.{
            .id = clay_mod.idIndexed("ssl.fil", sid_u32),
            .layout = .{ .sizing = .{ .width = clay_mod.sizingPercent(frac), .height = clay_mod.sizingGrow() } },
            .backgroundColor = if (is_ridden) COL_ACCENT_ORANGE else spec.color,
            .cornerRadius = clay_mod.cornerRadius(3),
        });
        clay_mod.closeElement();
    }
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

fn drawMiniHeader(title: []const u8) void {
    clay_mod.openElement(.{
        .id = clay_mod.id(title),
        .layout = .{
            .sizing = .{ .width = clay_mod.sizingGrow(), .height = clay_mod.sizingFixed(22) },
            .padding = .{ .left = 0, .right = 0, .top = 6, .bottom = 0 },
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_BOTTOM },
        },
    });
    clay_mod.text(title, .{ .textColor = COL_TEXT_MUTED, .fontId = 1, .fontSize = 12 });
    clay_mod.closeElement();
}

fn valToFrac(spec: SoundSliderSpec, val: f32) f32 {
    if (std.mem.eql(u8, spec.unit, "Hz")) {
        const lo = @log2(@max(10.0, spec.min));
        const hi = @log2(@max(spec.min + 1.0, spec.max));
        return std.math.clamp((@log2(@max(10.0, val)) - lo) / @max(1e-5, hi - lo), 0.0, 1.0);
    }
    return std.math.clamp((val - spec.min) / @max(1e-5, spec.max - spec.min), 0.0, 1.0);
}

fn fracToVal(spec: SoundSliderSpec, frac: f32) f32 {
    const f = std.math.clamp(frac, 0.0, 1.0);
    if (std.mem.eql(u8, spec.unit, "Hz")) {
        const lo = @log2(@max(10.0, spec.min));
        const hi = @log2(@max(spec.min + 1.0, spec.max));
        return std.math.pow(f32, 2.0, lo + (hi - lo) * f);
    }
    return spec.min + (spec.max - spec.min) * f;
}

fn getSoundSliderVal(s: *const stage_mod.Stage, stem_idx: usize, id: SoundSliderId) f32 {
    const aud = s.audio orelse return 0.0;
    const m = aud.master orelse stage_mod.AudioMaster{};
    switch (id) {
        .master_lufs => return m.target_lufs,
        .master_ceiling => return m.ceiling_dbtp,
        .master_fade => return m.fade_out_sec,
        else => {},
    }
    const stems = aud.stems orelse return 0.0;
    if (stem_idx >= stems.len) return 0.0;
    const st = stems[stem_idx];
    return switch (id) {
        .stem_gain => st.gain_db,
        .stem_pan => st.pan,
        .stem_send => st.send,
        .stem_lowpass => st.lowpass_hz orelse 16000.0,
        .stem_highpass => st.highpass_hz orelse 20.0,
        else => 0.0,
    };
}

fn setSoundSliderVal(session: *watcher_mod.StageSession, stem_idx: usize, id: SoundSliderId, val: f32) !void {
    if (session.current.audio == null) return;
    switch (id) {
        .master_lufs, .master_ceiling, .master_fade => {
            var m = session.current.audio.?.master orelse stage_mod.AudioMaster{};
            switch (id) {
                .master_lufs => m.target_lufs = val,
                .master_ceiling => m.ceiling_dbtp = val,
                .master_fade => m.fade_out_sec = val,
                else => {},
            }
            session.current.audio.?.master = m;
            session.markDirty();
            return;
        },
        else => {},
    }
    const orig = session.current.audio.?.stems orelse return;
    if (stem_idx >= orig.len) return;
    const copy = try session.allocator.dupe(stage_mod.AudioStem, orig);
    defer session.allocator.free(copy);

    const spec = SOUND_SLIDERS[@intFromEnum(id)];
    // If this parameter is driven by an active camera ride, dragging edits the ride's upper bound (`out[1]`).
    if (spec.ride_param != null and copy[stem_idx].rides.len > 0) {
        const param_name = @tagName(spec.ride_param.?);
        for (copy[stem_idx].rides, 0..) |r, ri| {
            if (r.enabled and std.mem.eql(u8, r.param, param_name)) {
                const rides_copy = try session.allocator.dupe(stage_mod.AudioRide, copy[stem_idx].rides);
                defer session.allocator.free(rides_copy);
                rides_copy[ri].out[1] = @max(rides_copy[ri].out[0] + 1.0, val);
                copy[stem_idx].rides = rides_copy;
                session.current.audio.?.stems = copy;
                try session.forceSaveAndReload();
                return;
            }
        }
    }

    switch (id) {
        .stem_gain => copy[stem_idx].gain_db = val,
        .stem_pan => copy[stem_idx].pan = val,
        .stem_send => copy[stem_idx].send = val,
        .stem_lowpass => copy[stem_idx].lowpass_hz = val,
        .stem_highpass => copy[stem_idx].highpass_hz = val,
        else => {},
    }
    session.current.audio.?.stems = copy;
    try session.forceSaveAndReload();
}

fn toggleStemMute(session: *watcher_mod.StageSession, stem_idx: usize) !void {
    if (session.current.audio == null) return;
    const orig = session.current.audio.?.stems orelse return;
    if (stem_idx >= orig.len) return;
    const copy = try session.allocator.dupe(stage_mod.AudioStem, orig);
    defer session.allocator.free(copy);
    copy[stem_idx].mute = !copy[stem_idx].mute;
    session.current.audio.?.stems = copy;
    try session.forceSaveAndReload();
}

fn toggleSelectedRide(session: *watcher_mod.StageSession, stem_idx: usize) !void {
    if (session.current.audio == null) return;
    const orig_stems = session.current.audio.?.stems orelse return;
    if (stem_idx >= orig_stems.len or orig_stems[stem_idx].rides.len == 0) return;

    const stems_copy = try session.allocator.dupe(stage_mod.AudioStem, orig_stems);
    defer session.allocator.free(stems_copy);
    const rides_copy = try session.allocator.dupe(stage_mod.AudioRide, orig_stems[stem_idx].rides);
    defer session.allocator.free(rides_copy);
    rides_copy[0].enabled = !rides_copy[0].enabled;
    stems_copy[stem_idx].rides = rides_copy;
    session.current.audio.?.stems = stems_copy;
    try session.forceSaveAndReload();
}

fn parseClayHex(hex_opt: ?[]const u8) ?clay.Clay_Color {
    const hex = hex_opt orelse return null;
    const s = if (hex.len == 7 and hex[0] == '#') hex[1..] else if (hex.len == 6) hex else return null;
    const r = std.fmt.parseInt(u8, s[0..2], 16) catch return null;
    const g = std.fmt.parseInt(u8, s[2..4], 16) catch return null;
    const b = std.fmt.parseInt(u8, s[4..6], 16) catch return null;
    return clay_mod.rgba(@floatFromInt(r), @floatFromInt(g), @floatFromInt(b), 255.0);
}

fn fetchRect(layout: *clay_mod.LayoutContext, eid: clay.Clay_ElementId) HitRect {
    const d = layout.getElementData(eid);
    if (!d.found) return .{};
    return .{
        .rect = .{ .x = d.boundingBox.x, .y = d.boundingBox.y, .w = d.boundingBox.width, .h = d.boundingBox.height },
        .valid = true,
    };
}
