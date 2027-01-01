//! The bottom of the studio: the transport and one timeline for the whole film.
//!
//! Every row shares one time axis and one playhead: the ruler with its sync cues, the screens
//! the film shows (with filmstrip thumbnails), the camera's keyframes, and the sound. Waveforms,
//! camera curves, and keyframe diamonds render via batchable `.retained` Kiln `CustomPass`es.
const std = @import("std");
const builtin = @import("builtin");
const kiln = @import("kiln");
const clay_mod = kiln.layout.clay;
const clay = clay_mod.c;
const custom = kiln.layout.custom;

const app_mod = @import("app.zig");
const ui_mod = @import("ui.zig");
const passes_mod = @import("passes.zig");
const edit_mod = @import("../project/edit.zig");
const stage_mod = @import("../project/stage.zig");
const live_mix_mod = @import("../audio/live_mix.zig");
const video_source = @import("../renderer/video_source.zig");

const StudioApp = app_mod.StudioApp;
const Metrics = app_mod.Metrics;
const Ui = ui_mod.Ui;
const col = ui_mod.col;
const grow = ui_mod.grow;
const fixed = ui_mod.fixed;
const fit = ui_mod.fit;

const GUT = app_mod.GUT;
const INSET = app_mod.INSET;

const TRANSPORT_H: f32 = 38;
const RULER_H: f32 = 40;
const FRAMES_H: f32 = 38;
const CAMERA_H: f32 = 38;
const CURVE_H: f32 = 36;
const AUDIO_H: f32 = 38;
const STEM_H: f32 = 34;
const RIDE_H: f32 = 28;
/// Left indent that lines plain row names up with the names beside a disclosure arrow.
const NAME_INDENT: f32 = 17;

fn stageStems(app: *const StudioApp) []const stage_mod.AudioStem {
    const aud = app.session.current.audio orelse return &.{};
    return aud.stems orelse &.{};
}

/// True when the selected sound has a camera ride that is switched on.
fn selectedRideOn(app: *const StudioApp) bool {
    const si = app.selected_stem orelse return false;
    const stems = stageStems(app);
    if (si >= stems.len or stems[si].rides.len == 0) return false;
    return stems[si].rides[0].enabled;
}

/// The height the timeline wants, given what is open.
pub fn height(app: *const StudioApp) f32 {
    var h: f32 = 1 + TRANSPORT_H + 1 + RULER_H + 1 + FRAMES_H + 1 + CAMERA_H + 1 + AUDIO_H;
    if (app.camera_open) h += 3 * (CURVE_H + 1);
    if (app.audio_open and app.live_mix.hasAudio()) {
        const n = @max(@as(usize, 1), @min(stageStems(app).len, live_mix_mod.MAX_STUDIO_STEMS));
        h += @as(f32, @floatFromInt(n + 2)) * (STEM_H + 1);
        if (selectedRideOn(app)) h += RIDE_H + 1;
    }
    return h;
}

/// Where time `t` sits across a lane, in pixels from the lane's left edge.
fn tx(m: Metrics, t: f64, dur: f64) f32 {
    const frac: f32 = @floatCast(std.math.clamp(t / @max(1e-6, dur), 0.0, 1.0));
    return @round(INSET + frac * (m.lane_w - INSET * 2.0));
}

fn small(s: []const u8, color: ui_mod.Color) void {
    ui_mod.text(s, ui_mod.FONT_UI, 12, color);
}

fn bar(w: f32, h: f32, color: ui_mod.Color) void {
    ui_mod.open(.{ .layout = .{ .sizing = .{ .width = fixed(w), .height = fixed(h) } }, .backgroundColor = color });
    ui_mod.close();
}

// ---------------------------------------------------------------------------
// Row scaffolding
// ---------------------------------------------------------------------------

fn rowOpen(h: f32) void {
    ui_mod.open(.{ .layout = .{
        .sizing = .{ .width = grow(), .height = fixed(h) },
        .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
    } });
}

fn rowOpenRuled(h: f32) void {
    ui_mod.open(.{
        .layout = .{
            .sizing = .{ .width = grow(), .height = fixed(h + 1) },
            .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
        },
        .border = .{ .color = col.rule, .width = .{ .top = 1 } },
    });
}

fn gutterOpen(bg: ui_mod.Color, indent: f32) void {
    const pad_left: u16 = 16 + @as(u16, @intFromFloat(@max(0.0, indent)));
    ui_mod.open(.{
        .layout = .{
            .sizing = .{ .width = fixed(GUT), .height = grow() },
            .padding = .{ .left = pad_left, .right = 8, .top = 0, .bottom = 0 },
            .childGap = 6,
            .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
        },
        .backgroundColor = bg,
        .border = .{ .color = col.line, .width = .{ .right = 1 } },
    });
}

/// Opens the part of a row that runs along time.
fn laneOpen(name: []const u8, padded: bool, bg: ui_mod.Color) clay.Clay_ElementId {
    const eid = clay_mod.id(name);
    const pad: u16 = if (padded) @intFromFloat(INSET) else 0;
    ui_mod.open(.{
        .id = eid,
        .layout = .{
            .sizing = .{ .width = grow(), .height = grow() },
            .padding = .{ .left = pad, .right = pad, .top = 0, .bottom = 0 },
            .childGap = 10,
            .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
        },
        .backgroundColor = bg,
    });
    return eid;
}

/// A row name with an arrow that opens or closes the rows beneath it.
fn discloseButton(ui: *Ui, name: []const u8, caption: []const u8, is_open: bool) void {
    const eid = clay_mod.id(name);
    const hot = ui.hovered(eid);
    const focused = ui.isFocused(name);
    const ring = ui.showFocusRing(name);
    ui_mod.open(.{
        .id = eid,
        .layout = .{
            .sizing = .{ .width = fit(), .height = fixed(24) },
            .padding = .{ .left = 2, .right = 6, .top = 0, .bottom = 0 },
            .childGap = 8,
            .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
        },
        .cornerRadius = clay_mod.cornerRadius(4),
        .border = .{ .color = if (ring) col.white else col.transparent, .width = clay_mod.borderAll(if (ring) 1 else 0) },
    });
    ui_mod.open(.{ .layout = .{
        .sizing = .{ .width = fixed(9), .height = fixed(9) },
        .childAlignment = .{ .x = clay.CLAY_ALIGN_X_CENTER, .y = clay.CLAY_ALIGN_Y_CENTER },
    } });
    ui_mod.triangle(ui, if (is_open) .down else .right, 7, if (hot) col.text else col.faint);
    ui_mod.close();
    ui_mod.label(caption, if (hot) col.white else col.text);
    ui_mod.close();
    ui.sem.annotate(eid, .{
        .id = name,
        .role = .toggle,
        .label = caption,
        .value = if (is_open) "open" else "closed",
        .focused = focused,
        .actions = .{ .click = true, .focus = true },
    });
}

// ---------------------------------------------------------------------------
// Transport
// ---------------------------------------------------------------------------

const Icon = enum { play, pause, start, back, forward };

fn iconButton(ui: *Ui, name: []const u8, what: []const u8, icon: Icon) void {
    const eid = clay_mod.id(name);
    const hot = ui.hovered(eid);
    const focused = ui.isFocused(name);
    const ring = ui.showFocusRing(name);
    ui_mod.open(.{
        .id = eid,
        .layout = .{
            .sizing = .{ .width = fixed(30), .height = fixed(26) },
            .childGap = 1,
            .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_CENTER, .y = clay.CLAY_ALIGN_Y_CENTER },
        },
        .backgroundColor = if (hot) col.hover else col.transparent,
        .cornerRadius = clay_mod.cornerRadius(5),
        .border = .{ .color = if (ring) col.white else col.transparent, .width = clay_mod.borderAll(if (ring) 1 else 0) },
    });
    const c = if (hot) col.white else col.ink2;
    switch (icon) {
        .play => ui_mod.triangle(ui, .right, 11, c),
        .pause => {
            bar(3, 11, c);
            ui_mod.gapW(2);
            bar(3, 11, c);
        },
        .start => {
            bar(2, 9, c);
            ui_mod.triangle(ui, .left, 9, c);
        },
        .back => {
            ui_mod.triangle(ui, .left, 9, c);
            bar(2, 9, c);
        },
        .forward => {
            bar(2, 9, c);
            ui_mod.triangle(ui, .right, 9, c);
        },
    }
    ui_mod.close();
    ui.sem.annotate(eid, .{
        .id = name,
        .role = .button,
        .label = what,
        .focused = focused,
        .actions = .{ .click = true, .focus = true },
    });
}

fn transport(app: *StudioApp, ui: *Ui) void {
    const s = &app.session.current;
    const t = app.vp.playhead_sec;
    const fps: f64 = @floatFromInt(@max(@as(u32, 1), s.meta.fps));

    ui_mod.open(.{
        .id = clay_mod.id("transport"),
        .layout = .{
            .sizing = .{ .width = grow(), .height = fixed(TRANSPORT_H) },
            .padding = .{ .left = 12, .right = 12, .top = 0, .bottom = 0 },
            .childGap = 2,
            .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
        },
        .backgroundColor = col.surface,
    });

    iconButton(ui, "transport.start", "Back to the start", .start);
    iconButton(ui, "transport.back", "Back one frame", .back);
    iconButton(ui, "transport.play", if (app.vp.playing) "Pause" else "Play", if (app.vp.playing) .pause else .play);
    iconButton(ui, "transport.forward", "Forward one frame", .forward);
    ui_mod.gapW(10);

    const whole: u64 = @intFromFloat(@floor(@max(0.0, t)));
    const ms: u64 = @intFromFloat(@floor((@max(0.0, t) - @floor(@max(0.0, t))) * 1000.0 + 0.5));
    const time_id = clay_mod.id("transport.time");
    ui_mod.open(.{ .id = time_id, .layout = .{
        .sizing = .{ .width = fit(), .height = fit() },
        .childGap = 12,
        .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
        .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
    } });
    const clock = ui.fmt("{d:0>2}:{d:0>2}.{d:0>3}", .{ whole / 60, whole % 60, @min(ms, 999) });
    ui_mod.text(clock, ui_mod.FONT_MONO, 14, col.text);
    const frame: u64 = @intFromFloat(@round(@max(0.0, t) * fps));
    ui_mod.mono(ui.fmt("frame {d} of {d}", .{ frame, s.totalFrames() }), col.muted);
    ui_mod.close();
    ui.sem.annotate(time_id, .{ .id = "transport.time", .role = .text, .label = "Playhead", .value = clock });

    ui_mod.gapW(10);
    small(ui.fmt("{d:.1} s \u{00B7} {d} fps", .{ s.meta.duration_sec, s.meta.fps }), col.faint);

    ui_mod.spacer();

    if (app.live_mix.bounced) |*b| {
        const levels = app.live_mix.levelsAt(t);
        small("Mix", col.muted);
        ui_mod.gapW(6);
        const frac = if (app.muted) 0.0 else live_mix_mod.dbToMeterFrac(levels.master_db);
        ui_mod.meterBar(ui, clay_mod.id("meter.mix.bar"), 84, 4, 2, frac, col.track, col.ink2);
        ui_mod.gapW(8);
        ui_mod.mono(ui.fmt("{d:.1} LUFS", .{b.report.master.integrated_lufs}), col.muted);
        ui_mod.gapW(12);
        _ = ui_mod.button(ui, "transport.mute", if (app.muted) "Sound off" else "Sound on", .{
            .style = .ghost,
            .role = .toggle,
            .active = app.muted,
            .hint = "M",
            .size = 12,
        });
    }
    _ = ui_mod.button(ui, "transport.loop", "Loop", .{ .style = .ghost, .role = .toggle, .active = app.vp.loop, .hint = "Shift+L", .size = 12 });

    ui_mod.close();
}

// ---------------------------------------------------------------------------
// Time and cues
// ---------------------------------------------------------------------------

fn majorStep(dur: f64) f64 {
    const steps = [_]f64{ 1, 2, 5, 10, 15, 30, 60, 120, 300 };
    for (steps) |st| {
        if (dur / st <= 8.0) return st;
    }
    return 600;
}

fn rulerRow(app: *StudioApp, ui: *Ui, m: Metrics) void {
    const s = &app.session.current;
    const dur = s.meta.duration_sec;

    rowOpen(RULER_H);
    gutterOpen(col.surface, NAME_INDENT);
    ui_mod.label("Time and cues", col.ink2);
    ui_mod.close();

    const lane_id = laneOpen("tl.ruler.lane", false, col.ground);
    ui.sem.annotate(lane_id, .{
        .id = "timeline.ruler",
        .role = .slider,
        .label = "Time ruler",
        .value = ui.fmt("{d:.2} s", .{app.vp.playhead_sec}),
        .actions = .{ .click = true, .drag = true },
    });

    const major = majorStep(dur);
    const minor = major / 2.0;
    var k: usize = 0;
    while (@as(f64, @floatFromInt(k)) * minor <= dur + 1e-9 and k < 64) : (k += 1) {
        const t = @as(f64, @floatFromInt(k)) * minor;
        const x = tx(m, t, dur);
        const is_major = k % 2 == 0;
        ui_mod.open(.{
            .layout = .{ .sizing = .{ .width = fixed(1), .height = fixed(if (is_major) 9 else 5) } },
            .backgroundColor = col.control,
            .floating = ui_mod.floatAt(x, 0, 1),
        });
        ui_mod.close();
        if (is_major) {
            const at_end = x > m.lane_w - 40.0;
            var lf = ui_mod.floatAt(if (at_end) x - 5 else x + 5, 3, 1);
            if (at_end) lf.attachPoints.element = clay.CLAY_ATTACH_POINT_RIGHT_TOP;
            ui_mod.open(.{
                .layout = .{ .sizing = .{ .width = fit(), .height = fit() } },
                .floating = lf,
            });
            ui_mod.text(ui.fmt("{d:.0}s", .{t}), ui_mod.FONT_MONO, 11, col.faint);
            ui_mod.close();
        }
    }

    var next_free: f32 = 0;
    for (s.cues, 0..) |cue, ci| {
        if (ci >= 24) break;
        if (s.audio == null) {
            if (cue.expect) |ex| {
                if (ex.stem_id != null) continue;
            }
        }
        const x = tx(m, cue.t_sec, dur);
        ui_mod.open(.{
            .layout = .{ .sizing = .{ .width = fixed(1), .height = fixed(13) } },
            .backgroundColor = col.muted,
            .floating = ui_mod.floatAt(x, RULER_H - 16, 1),
        });
        ui_mod.close();
        const name = cue.label orelse cue.id;
        const lx = @max(x + 5, next_free);
        const cue_id = clay_mod.idIndexed("tl.cue", @intCast(ci));
        ui_mod.open(.{
            .id = cue_id,
            .layout = .{ .sizing = .{ .width = fit(), .height = fit() } },
            .floating = ui_mod.floatAt(lx, RULER_H - 17, 1),
        });
        ui_mod.text(name, ui_mod.FONT_UI, 11, col.muted);
        ui_mod.close();
        ui.sem.annotate(cue_id, .{
            .id = ui.fmt("timeline.cue.{s}", .{cue.id}),
            .role = .list_item,
            .label = name,
            .value = ui.fmt("{d:.2} s", .{cue.t_sec}),
        });
        next_free = lx + @as(f32, @floatFromInt(name.len)) * 6.2 + 12.0;
    }

    const ef = app.export_job.frameFraction();
    if (app.export_job.isRunning() and ef > 0.0) {
        ui_mod.open(.{
            .layout = .{ .sizing = .{ .width = fixed(@max(1.0, @round(ef * (m.lane_w - INSET * 2.0)))), .height = fixed(2) } },
            .backgroundColor = col.white,
            .floating = ui_mod.floatAt(INSET, RULER_H - 2, 2),
        });
        ui_mod.close();
    }

    ui_mod.close();
    ui_mod.close();
}

// ---------------------------------------------------------------------------
// Frames: which screen the film is showing (with filmstrip thumbnails)
// ---------------------------------------------------------------------------

fn framesRow(app: *StudioApp, ui: *Ui, m: Metrics) void {
    const s = &app.session.current;
    const dur = s.meta.duration_sec;

    const states = s.primaryStates();
    rowOpen(FRAMES_H);
    gutterOpen(col.surface, NAME_INDENT);
    ui_mod.label("Screens", col.ink2);
    ui_mod.spacer();
    small(ui.fmt("{d}", .{states.len}), col.faint);
    ui_mod.close();

    const lane_id = laneOpen("tl.frames.lane", false, col.ground);
    ui.sem.annotate(lane_id, .{
        .id = "timeline.screens",
        .role = .panel,
        .label = "Screens lane",
        .value = ui.fmt("{d} screens", .{states.len}),
        .actions = .{ .click = true, .drag = true },
    });

    // Zero-size emit-only hook that lazily uploads up to 8 RGBA8 filmstrip thumbnails when
    // `sources_hash` changes (before the `custom.Image` clips below draw on the same frame).
    if (comptime builtin.target.os.tag != .macos) {
        const sync_elem = ui.layout.allocCustom(custom.CustomElement.customPass(&app.passes.thumb_pass, null));
        ui_mod.open(.{
            .layout = .{ .sizing = .{ .width = fixed(1), .height = fixed(1) } },
            .custom = .{ .customData = sync_elem },
            .floating = ui_mod.floatAt(0, 0, 0),
        });
        ui_mod.close();
    }

    const showing = app.eval.next_state_idx;
    for (states, 0..) |st, i| {
        if (i >= 24) break;
        const x0 = tx(m, st.t_sec, dur);
        const x1 = if (i + 1 < states.len) tx(m, states[i + 1].t_sec, dur) else tx(m, dur, dur);
        const w = @max(4.0, x1 - x0 - 2.0);
        const span_id = clay_mod.idIndexed("tl.frame", @intCast(i));
        const show_thumb = (comptime builtin.target.os.tag != .macos) and
            i < passes_mod.MAX_THUMBS and
            w >= 64.0 and
            !video_source.isVideoPath(st.source);
        ui_mod.open(.{
            .id = span_id,
            .layout = .{
                .sizing = .{ .width = fixed(w), .height = fixed(FRAMES_H - 10) },
                .padding = .{ .left = if (show_thumb) 4 else 9, .right = 4, .top = 0, .bottom = 0 },
                .childGap = 7,
                .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
            },
            .backgroundColor = if (i == showing) col.active else col.raised,
            .cornerRadius = clay_mod.cornerRadius(4),
            .border = .{ .color = if (i == showing) col.control else col.line, .width = clay_mod.borderAll(1) },
            .floating = ui_mod.floatAt(x0, 5, 1),
            .clip = .{ .horizontal = true },
        });
        if (show_thumb) {
            const thumb_key = ui.fmt("dolly/thumb/{d}", .{i});
            const img_data = ui.layout.allocCustom(custom.Image{ .key = thumb_key });
            ui_mod.open(.{
                .layout = .{ .sizing = .{ .width = fixed(36), .height = fixed(20) } },
                .cornerRadius = clay_mod.cornerRadius(2),
                .image = .{ .imageData = img_data },
            });
            ui_mod.close();
        }
        const name = st.label orelse st.id;
        small(name, if (i == showing) col.text else col.ink2);
        ui_mod.close();
        ui.sem.annotate(span_id, .{
            .id = ui.fmt("timeline.screen.{d}", .{i}),
            .role = .list_item,
            .label = name,
            .value = ui.fmt("from {d:.2} s", .{st.t_sec}),
            .actions = .{ .click = true, .drag = true },
        });

        // Crossfade indicator along the bottom edge of the clip (single element).
        const kind = stage_mod.TransitionKind.fromString(st.transition.type) catch .cut;
        if (i > 0 and kind == .crossfade and st.transition.duration_sec > 1e-6) {
            const xe = tx(m, @min(dur, st.t_sec + st.transition.duration_sec), dur);
            const fw = xe - x0;
            if (fw >= 2.0) {
                ui_mod.open(.{
                    .layout = .{ .sizing = .{ .width = fixed(@ceil(fw)), .height = fixed(2) } },
                    .backgroundColor = ui_mod.alpha(col.ink2, 110),
                    .floating = ui_mod.floatAt(x0, FRAMES_H - 5, 2),
                });
                ui_mod.close();
            }
        }
    }
    ui_mod.close();
    ui_mod.close();
}

// ---------------------------------------------------------------------------
// Camera: keyframes, and the cached curves they make
// ---------------------------------------------------------------------------

fn cameraRow(app: *StudioApp, ui: *Ui, m: Metrics) void {
    const s = &app.session.current;
    const dur = s.meta.duration_sec;
    const kfs = s.keyframes;

    rowOpen(CAMERA_H);
    gutterOpen(col.surface, 0);
    discloseButton(ui, "timeline.camera", "Camera", app.camera_open);
    ui_mod.spacer();
    _ = ui_mod.button(ui, "camera.presets", "Presets", .{ .active = app.menu == .presets, .height = 22, .pad_x = 7, .size = 12 });
    _ = ui_mod.button(ui, "camera.add_key", "+ Key", .{ .height = 22, .pad_x = 7, .size = 12, .sem_label = "Add a keyframe at the playhead" });
    ui_mod.close();

    const cam_lane = laneOpen("tl.camera.lane", false, col.ground);
    ui.sem.annotate(cam_lane, .{
        .id = "timeline.camera.lane",
        .role = .panel,
        .label = "Camera timeline",
        .actions = .{ .click = true, .drag = true },
    });

    const mid = CAMERA_H / 2.0;
    if (kfs.len >= 2) {
        const xa = tx(m, kfs[0].t_sec, dur);
        const xb = tx(m, kfs[kfs.len - 1].t_sec, dur);
        ui_mod.open(.{
            .layout = .{ .sizing = .{ .width = fixed(@max(1.0, xb - xa)), .height = fixed(1) } },
            .backgroundColor = col.control,
            .floating = ui_mod.floatAt(xa, @floor(mid), 1),
        });
        ui_mod.close();
    }

    const at_playhead = edit_mod.keyIndexAt(s, app.vp.playhead_sec);
    for (kfs, 0..) |kf, i| {
        if (i >= 48) break;
        const x = tx(m, kf.t_sec, dur);
        const next_x = if (i + 1 < kfs.len) tx(m, kfs[i + 1].t_sec, dur) else m.lane_w;
        const selected = app.selected_key == i;

        const name_w = @as(f32, @floatFromInt(kf.id.len)) * 6.4 + 10.0;
        const room = next_x - x - 14.0;
        if (room > name_w + 8.0) {
            ui_mod.open(.{
                .layout = .{
                    .sizing = .{ .width = fit(), .height = fixed(16) },
                    .padding = .{ .left = 5, .right = 5, .top = 0, .bottom = 0 },
                    .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
                },
                .backgroundColor = col.ground,
                .floating = ui_mod.floatAt(x + 9, @floor(mid) - 8, 2),
            });
            ui_mod.text(kf.id, ui_mod.FONT_UI, 11, if (selected) col.text else col.muted);
            ui_mod.close();
        }
        if (i + 1 < kfs.len) {
            const kind = stage_mod.EasingKind.fromString(kfs[i + 1].easing) catch .ease_in_out;
            const words = app_mod.easingName(kind);
            const words_w = @as(f32, @floatFromInt(words.len)) * 6.0 + 12.0;
            if (room > name_w + words_w + 90.0) {
                var f = ui_mod.floatAt(@round((x + name_w + next_x) / 2.0), @floor(mid) - 8, 2);
                f.attachPoints.element = clay.CLAY_ATTACH_POINT_CENTER_TOP;
                ui_mod.open(.{
                    .layout = .{
                        .sizing = .{ .width = fit(), .height = fixed(16) },
                        .padding = .{ .left = 6, .right = 6, .top = 0, .bottom = 0 },
                        .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
                    },
                    .backgroundColor = col.ground,
                    .floating = f,
                });
                ui_mod.text(words, ui_mod.FONT_UI, 11, col.faint);
                ui_mod.close();
            }
        }

        const sem_id = ui.fmt("timeline.key.{d}", .{i});
        const kid = clay_mod.idIndexed("tl.key", @intCast(i));
        const hot = ui.hovered(kid);
        const focused = ui.isFocused(sem_id);
        const ring = ui.showFocusRing(sem_id);
        ui_mod.open(.{
            .id = kid,
            .layout = .{
                .sizing = .{ .width = fixed(20), .height = fixed(CAMERA_H - 8) },
                .childAlignment = .{ .x = clay.CLAY_ALIGN_X_CENTER, .y = clay.CLAY_ALIGN_Y_CENTER },
            },
            .cornerRadius = clay_mod.cornerRadius(4),
            .border = .{ .color = if (ring) col.white else col.transparent, .width = clay_mod.borderAll(if (ring) 1 else 0) },
            .floating = ui_mod.floatAt(x - 10, 4, 3),
        });
        if (selected) {
            ui_mod.diamond(ui, 13, col.white, false);
        } else if (hot or at_playhead == i) {
            ui_mod.diamond(ui, 13, col.anim, false);
        } else {
            ui_mod.diamond(ui, 11, col.anim, false);
        }
        ui_mod.close();
        ui.sem.annotate(kid, .{
            .id = sem_id,
            .role = .list_item,
            .label = kf.id,
            .value = ui.fmt("{d:.2} s{s}", .{ kf.t_sec, if (selected) ", selected" else "" }),
            .focused = focused,
            .actions = .{ .click = true, .drag = true, .focus = true },
        });
    }
    ui_mod.close();
    ui_mod.close();
}

const CurveKind = enum { distance, aperture, focus };

fn curveRows(app: *StudioApp, ui: *Ui, m: Metrics) void {
    const s = &app.session.current;
    const dur = s.meta.duration_sec;
    const span = m.lane_w - INSET * 2.0;

    // Cached against (stage.revision, duration, lane_w, plane_aspect) so unchanged frames do zero timeline evals.
    const cached = app.cachedCurves(m.lane_w);
    const now = app.eval;
    const ndx = now.camera_pos[0] - now.camera_target[0];
    const ndy = now.camera_pos[1] - now.camera_target[1];
    const ndz = now.camera_pos[2] - now.camera_target[2];
    const now_dist = @sqrt(ndx * ndx + ndy * ndy + ndz * ndz);

    const rows = [_]struct { kind: CurveKind, name: []const u8, lane: []const u8 }{
        .{ .kind = .distance, .name = "Distance from screen", .lane = "tl.curve.distance" },
        .{ .kind = .aperture, .name = "Aperture", .lane = "tl.curve.aperture" },
        .{ .kind = .focus, .name = "Focus distance", .lane = "tl.curve.focus" },
    };
    for (rows) |row| {
        const values: []const f32 = switch (row.kind) {
            .distance => &cached.dist,
            .aperture => &cached.aper,
            .focus => &cached.focus,
        };
        const moving = switch (row.kind) {
            .distance => s.keyframes.len > 1,
            .aperture => edit_mod.isAnimated(s, .aperture),
            .focus => edit_mod.isAnimated(s, .focus),
        };

        rowOpenRuled(CURVE_H);
        gutterOpen(col.surface, NAME_INDENT);
        small(row.name, col.muted);
        ui_mod.spacer();
        const value_text = switch (row.kind) {
            .distance => ui.fmt("{d:.2} m", .{now_dist}),
            .aperture => ui.fmt("f/{d:.1}", .{now.aperture_fstop}),
            .focus => ui.fmt("{d:.2} m", .{now.focus_distance_m}),
        };
        ui_mod.mono(value_text, if (moving) col.anim else col.muted);
        ui_mod.close();

        const lane_id = laneOpen(row.lane, true, col.ground);
        ui_mod.areaChart(ui, values, span, CURVE_H - 8, if (moving) col.anim_dim else col.track);
        for (s.keyframes, 0..) |kf, ki| {
            if (ki >= 48) break;
            const holds = switch (row.kind) {
                .distance => true,
                .aperture => edit_mod.keyHasValue(s, ki, .aperture),
                .focus => edit_mod.keyHasValue(s, ki, .focus),
            };
            if (!holds) continue;
            ui_mod.diamondFloat(ui, 5, col.anim, false, ui_mod.floatAt(tx(m, kf.t_sec, dur) - 2, 3, 2));
        }
        ui_mod.close();
        ui.sem.annotate(lane_id, .{
            .id = ui.fmt("timeline.curve.{s}", .{@tagName(row.kind)}),
            .role = .custom,
            .label = row.name,
            .value = ui.fmt("{s} at the playhead, {s}", .{ value_text, if (moving) "changes over time" else "fixed" }),
            .actions = .{ .click = true, .drag = true },
        });
        ui_mod.close();
    }
}

// ---------------------------------------------------------------------------
// Audio
// ---------------------------------------------------------------------------

fn smallToggle(ui: *Ui, name: []const u8, caption: []const u8, what: []const u8, on: bool, on_color: ui_mod.Color) void {
    const eid = clay_mod.id(name);
    const hot = ui.hovered(eid);
    const focused = ui.isFocused(name);
    const ring = ui.showFocusRing(name);
    ui_mod.open(.{
        .id = eid,
        .layout = .{
            .sizing = .{ .width = fixed(22), .height = fixed(20) },
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_CENTER, .y = clay.CLAY_ALIGN_Y_CENTER },
        },
        .backgroundColor = if (on) on_color else if (hot) col.hover else col.transparent,
        .cornerRadius = clay_mod.cornerRadius(4),
        .border = .{ .color = if (ring) col.white else if (on) col.transparent else col.control, .width = clay_mod.borderAll(1) },
    });
    ui_mod.text(caption, ui_mod.FONT_BOLD, 12, if (on) col.ground else col.ink2);
    ui_mod.close();
    ui.sem.annotate(eid, .{
        .id = name,
        .role = .toggle,
        .label = what,
        .value = if (on) "on" else "off",
        .focused = focused,
        .actions = .{ .click = true, .focus = true },
    });
}

fn audioRows(app: *StudioApp, ui: *Ui, m: Metrics) void {
    const s = &app.session.current;
    const stems = stageStems(app);
    const has_bounce = app.live_mix.hasAudio();
    const span = m.lane_w - INSET * 2.0;

    rowOpen(AUDIO_H);
    gutterOpen(col.surface, 0);
    discloseButton(ui, "timeline.audio", "Audio", app.audio_open);
    ui_mod.spacer();
    if (has_bounce) {
        if (stems.len > 0) small(ui.fmt("{d} sound{s}", .{ stems.len, if (stems.len == 1) "" else "s" }), col.faint);
    }
    ui_mod.close();

    const audio_lane = laneOpen("tl.audio.lane", true, col.ground);
    ui.sem.annotate(audio_lane, .{
        .id = "timeline.audio.lane",
        .role = .panel,
        .label = "Audio timeline",
        .actions = .{ .click = true, .drag = true },
    });
    if (s.audio == null) {
        small("No soundtrack yet.", col.muted);
        _ = ui_mod.button(ui, "audio.add_score", "Add a scored soundtrack", .{ .height = 22, .size = 12 });
        small("A ready-made set of sounds that follow the camera. You can undo it.", col.faint);
    } else if (!has_bounce) {
        small("Preparing the sound\u{2026}", col.muted);
    } else if (app.audio_open) {
        small("One row per sound. M leaves a sound out of the film. S plays it alone, for listening only.", col.faint);
    } else {
        ui_mod.waveform(ui, &app.live_mix.master_peaks, AUDIO_H - 12, col.muted);
    }
    ui_mod.close();
    ui_mod.close();

    if (!(app.audio_open and has_bounce)) return;

    const any_solo = app.live_mix.solo_mask != 0;
    if (stems.len == 0) {
        rowOpenRuled(STEM_H);
        gutterOpen(col.surface, NAME_INDENT);
        small("Soundtrack", col.ink2);
        ui_mod.close();
        const leg_lane = laneOpen("tl.stem.legacy", true, col.ground);
        ui.sem.annotate(leg_lane, .{
            .id = "timeline.stem.legacy",
            .role = .panel,
            .label = "Soundtrack",
            .actions = .{ .click = true, .drag = true },
        });
        ui_mod.waveform(ui, &app.live_mix.master_peaks, STEM_H - 10, col.stems[0]);
        ui_mod.close();
        ui_mod.close();
    }
    for (stems, 0..) |st, i| {
        if (i >= live_mix_mod.MAX_STUDIO_STEMS) break;
        const selected = app.selected_stem == i;
        const solo = app.live_mix.isSolo(i);
        const heard = if (any_solo) solo else !st.mute;
        const base = ui_mod.parseHex(st.color) orelse col.stems[i % col.stems.len];
        const name = st.label orelse st.id;

        rowOpenRuled(STEM_H);
        gutterOpen(if (selected) col.active else col.surface, NAME_INDENT);
        ui_mod.open(.{
            .layout = .{ .sizing = .{ .width = fixed(8), .height = fixed(8) } },
            .backgroundColor = if (heard) base else ui_mod.alpha(base, 90),
            .cornerRadius = clay_mod.cornerRadius(2),
        });
        ui_mod.close();
        ui_mod.open(.{ .layout = .{ .sizing = .{ .width = grow(), .height = fit() } }, .clip = .{ .horizontal = true } });
        small(name, if (selected) col.white else if (heard) col.ink2 else col.faint);
        ui_mod.close();
        smallToggle(ui, ui.fmt("stem.mute.{d}", .{i}), "M", ui.fmt("Leave {s} out of the film", .{name}), st.mute, col.negative);
        smallToggle(ui, ui.fmt("stem.solo.{d}", .{i}), "S", ui.fmt("Listen to {s} alone", .{name}), solo, col.white);
        ui_mod.close();

        const lane_id = laneOpen(ui.fmt("tl.stem.{d}", .{i}), true, if (selected) col.raised else col.ground);
        ui_mod.waveform(ui, &app.live_mix.stem_peaks[i], STEM_H - 10, if (heard) base else ui_mod.alpha(base, 70));
        ui_mod.close();
        ui.sem.annotate(lane_id, .{
            .id = ui.fmt("sound.stem.{d}", .{i}),
            .role = .list_item,
            .label = name,
            .value = if (st.mute) "left out of the film" else if (selected) "selected" else "in the film",
            .actions = .{ .click = true, .drag = true },
        });
        ui_mod.close();

        if (selected and st.rides.len > 0 and st.rides[0].enabled) {
            rowOpenRuled(RIDE_H);
            gutterOpen(col.active, NAME_INDENT + 14);
            small("Camera ride", col.anim);
            ui_mod.close();
            const ride_lane = laneOpen("tl.stem.ride", true, col.raised);
            ui.sem.annotate(ride_lane, .{
                .id = "timeline.stem.ride",
                .role = .custom,
                .label = "Camera ride curve",
                .actions = .{ .click = true, .drag = true },
            });
            ui_mod.areaChart(ui, &app.live_mix.ride_bins[i], span, RIDE_H - 8, col.anim_dim);
            ui_mod.close();
            ui_mod.close();
        }
    }

    const extras = [_]struct { name: []const u8, about: []const u8, lane: []const u8, sem_id: []const u8, color: ui_mod.Color, peaks: *const [live_mix_mod.WAVE_BINS]f32 }{
        .{ .name = "Room", .about = "shared echo", .lane = "tl.audio.room", .sem_id = "timeline.audio.room", .color = col.stems[3], .peaks = &app.live_mix.reverb_peaks },
        .{ .name = "Mix", .about = "what the film plays", .lane = "tl.audio.mix", .sem_id = "timeline.audio.mix", .color = col.ink2, .peaks = &app.live_mix.master_peaks },
    };
    for (extras) |ex| {
        rowOpenRuled(STEM_H);
        gutterOpen(col.surface, NAME_INDENT);
        ui_mod.open(.{
            .layout = .{ .sizing = .{ .width = fixed(8), .height = fixed(8) } },
            .backgroundColor = ex.color,
            .cornerRadius = clay_mod.cornerRadius(2),
        });
        ui_mod.close();
        small(ex.name, col.ink2);
        small(ex.about, col.faint);
        ui_mod.close();
        const ex_lane = laneOpen(ex.lane, true, col.ground);
        ui.sem.annotate(ex_lane, .{
            .id = ex.sem_id,
            .role = .panel,
            .label = ex.name,
            .actions = .{ .click = true, .drag = true },
        });
        ui_mod.waveform(ui, ex.peaks, STEM_H - 10, if (any_solo) ui_mod.alpha(ex.color, 70) else ex.color);
        ui_mod.close();
        ui_mod.close();
    }
}

// ---------------------------------------------------------------------------

pub fn draw(app: *StudioApp, ui: *Ui, m: Metrics) void {
    const dur = app.session.current.meta.duration_sec;
    const dock_id = clay_mod.id("dock");
    ui_mod.open(.{
        .id = dock_id,
        .layout = .{
            .sizing = .{ .width = fixed(m.w), .height = fixed(m.dock_h) },
            .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
        },
        .backgroundColor = col.surface,
        .clip = .{ .horizontal = true, .vertical = true },
    });
    ui.sem.annotate(dock_id, .{ .id = "timeline", .role = .panel, .label = "Timeline" });

    ui_mod.hrule(col.line);
    transport(app, ui);
    ui_mod.hrule(col.line);
    rulerRow(app, ui, m);
    ui_mod.hrule(col.rule);
    framesRow(app, ui, m);
    ui_mod.hrule(col.rule);
    cameraRow(app, ui, m);
    if (app.camera_open) curveRows(app, ui, m);
    ui_mod.hrule(col.rule);
    audioRows(app, ui, m);

    // One playhead through every row.
    const top = 1 + TRANSPORT_H + 1;
    const px = GUT + tx(m, app.vp.playhead_sec, dur);
    ui_mod.open(.{
        .layout = .{ .sizing = .{ .width = fixed(1), .height = fixed(@max(1.0, m.dock_h - top)) } },
        .backgroundColor = col.white,
        .floating = ui_mod.floatAt(px, top, 6),
    });
    ui_mod.close();
    ui_mod.triangleFloat(ui, .down, 9, col.white, ui_mod.floatAt(px - 4, top, 6));

    ui_mod.close();
}
