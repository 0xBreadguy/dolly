//! The settings panel on the right, and the sound levels panel that sits beside the picture
//! while the sound rows are open.
//!
//! The panel always leads with what is selected: a sound, a keyframe, or nothing (in which
//! case it is the look of the whole film).
const std = @import("std");
const kiln = @import("kiln");
const clay_mod = kiln.layout.clay;
const clay = clay_mod.c;

const app_mod = @import("app.zig");
const ui_mod = @import("ui.zig");
const params = @import("params.zig");
const edit_mod = @import("../project/edit.zig");
const stage_mod = @import("../project/stage.zig");
const live_mix_mod = @import("../audio/live_mix.zig");

const StudioApp = app_mod.StudioApp;
const Ui = ui_mod.Ui;
const Param = ui_mod.Param;
const col = ui_mod.col;
const grow = ui_mod.grow;
const fixed = ui_mod.fixed;
const fit = ui_mod.fit;

const PAD: u16 = 16;
/// Width of a slider: the panel minus its side padding.
const TRACK_W: f32 = app_mod.INSPECTOR_W - 2.0 * @as(f32, PAD);
const KNOB: f32 = 10;

// ---------------------------------------------------------------------------
// Building blocks
// ---------------------------------------------------------------------------

const NumberOpts = struct {
    /// Draw a box around the number even when it is not being edited.
    boxed: bool = false,
    width: f32 = 0,
    color: ui_mod.Color = col.text,
    /// When true, this field carries the primary `sp.sem_id` (for standalone number rows).
    /// When false, it carries `"num." ++ sp.sem_id` beside its paired slider.
    announce: bool = false,
};

/// A number you can drag sideways to change, or click to type via `kiln-behaviors.TextEdit`.
fn numberField(app: *StudioApp, ui: *Ui, p: Param, o: NumberOpts) void {
    const sp = app.spec(p);
    const sem_id = if (o.announce) sp.sem_id else ui.fmt("num.{s}", .{sp.sem_id});
    const eid = clay_mod.id(if (o.announce) sp.sem_id else sem_id);
    const editing = if (app.edit) |*e| e.param.eql(p) else false;
    const focused = editing or ui.isFocused(sem_id);
    const ring = editing or ui.showFocusRing(sem_id);
    const hot = ui.hovered(eid);

    ui_mod.open(.{
        .id = eid,
        .layout = .{
            .sizing = .{ .width = if (o.width > 0) fixed(o.width) else fit(), .height = fixed(22) },
            .padding = .{ .left = 6, .right = 6, .top = 0, .bottom = 0 },
            .childGap = 0,
            .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_RIGHT, .y = clay.CLAY_ALIGN_Y_CENTER },
        },
        .backgroundColor = if (editing) col.ground else if (hot) col.hover else if (o.boxed) col.raised else col.transparent,
        .cornerRadius = clay_mod.cornerRadius(4),
        .border = .{
            .color = if (ring) col.white else if (o.boxed) col.line else col.transparent,
            .width = clay_mod.borderAll(1),
        },
    });
    var buf: [32]u8 = undefined;
    const shown = params.formatValue(&buf, sp, app.paramGet(p));
    const shown_kept = ui.fmt("{s}", .{shown});
    if (editing) {
        const ed = &app.edit.?.ed;
        const txt = ed.text();
        if (ed.hasSelection()) {
            const r = ed.selectedRange();
            if (r.start > 0) ui_mod.text(ui.fmt("{s}", .{txt[0..r.start]}), ui_mod.FONT_MONO, 12, col.text);
            ui_mod.open(.{
                .layout = .{ .sizing = .{ .width = fit(), .height = fixed(16) }, .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER } },
                .backgroundColor = col.sel_bg,
                .cornerRadius = clay_mod.cornerRadius(2),
            });
            ui_mod.text(ui.fmt("{s}", .{txt[r.start..r.end]}), ui_mod.FONT_MONO, 12, col.white);
            ui_mod.close();
            if (r.end < txt.len) ui_mod.text(ui.fmt("{s}", .{txt[r.end..]}), ui_mod.FONT_MONO, 12, col.text);
        } else {
            const cpos = @min(ed.cursor, txt.len);
            if (cpos > 0) ui_mod.text(ui.fmt("{s}", .{txt[0..cpos]}), ui_mod.FONT_MONO, 12, col.text);
            ui_mod.open(.{ .layout = .{ .sizing = .{ .width = fixed(1), .height = fixed(13) } }, .backgroundColor = col.white });
            ui_mod.close();
            if (cpos < txt.len) ui_mod.text(ui.fmt("{s}", .{txt[cpos..]}), ui_mod.FONT_MONO, 12, col.text);
        }
    } else {
        ui_mod.text(shown_kept, ui_mod.FONT_MONO, 12, o.color);
        const suffix = sp.unit.suffix();
        if (suffix.len > 0) {
            ui_mod.gapW(3);
            ui_mod.text(suffix, ui_mod.FONT_UI, 12, col.faint);
        }
    }
    ui_mod.close();

    ui.sem.annotate(eid, .{
        .id = sem_id,
        .role = .input,
        .label = if (o.announce) sp.label else ui.fmt("{s} value", .{sp.label}),
        .value = if (editing) ui.fmt("{s}", .{app.edit.?.text()}) else shown_kept,
        .focused = focused,
        .actions = .{ .click = true, .adjust = true, .drag = true, .text = true, .focus = true },
    });
}

/// The keyframe controls beside a setting that can change over time: a diamond that shows
/// (and sets) whether the playhead is on a keyframe for it, with arrows to the neighbours.
fn keyCluster(app: *StudioApp, ui: *Ui, p: Param, animated: bool) void {
    const sp = app.spec(p);
    const field = sp.anim orelse return;
    const s = &app.session.current;
    const on_key = if (edit_mod.keyIndexAt(s, app.vp.playhead_sec)) |ki| edit_mod.keyHasValue(s, ki, field) else false;

    ui_mod.open(.{ .layout = .{
        .sizing = .{ .width = fit(), .height = fixed(22) },
        .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
        .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
    } });

    if (animated) arrow(ui, ui.fmt("kp.{s}", .{sp.sem_id}), .left, ui.fmt("Previous keyframe ({s})", .{sp.label}));

    const sem_id = ui.fmt("keyframe.{s}", .{sp.sem_id});
    const did = clay_mod.id(sem_id);
    const hot = ui.hovered(did);
    const focused = ui.isFocused(sem_id);
    const ring = ui.showFocusRing(sem_id);
    ui_mod.open(.{
        .id = did,
        .layout = .{
            .sizing = .{ .width = fixed(20), .height = fixed(22) },
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_CENTER, .y = clay.CLAY_ALIGN_Y_CENTER },
        },
        .backgroundColor = if (hot) col.hover else col.transparent,
        .cornerRadius = clay_mod.cornerRadius(4),
        .border = .{ .color = if (ring) col.white else col.transparent, .width = clay_mod.borderAll(if (ring) 1 else 0) },
    });
    if (on_key) {
        ui_mod.diamond(ui, 9, col.anim, false);
    } else {
        ui_mod.diamond(ui, 9, if (animated) col.anim else if (hot) col.muted else col.control, true);
    }
    ui_mod.close();
    ui.sem.annotate(did, .{
        .id = sem_id,
        .role = .toggle,
        .label = ui.fmt("Keyframe for {s}", .{sp.label}),
        .value = if (on_key) "on a keyframe" else if (animated) "changes over time" else "fixed",
        .focused = focused,
        .actions = .{ .click = true, .focus = true },
    });

    if (animated) arrow(ui, ui.fmt("kn.{s}", .{sp.sem_id}), .right, ui.fmt("Next keyframe ({s})", .{sp.label}));
    ui_mod.close();
}

fn arrow(ui: *Ui, name: []const u8, dir: ui_mod.Dir, what: []const u8) void {
    const eid = clay_mod.id(name);
    const hot = ui.hovered(eid);
    const focused = ui.isFocused(name);
    const ring = ui.showFocusRing(name);
    ui_mod.open(.{
        .id = eid,
        .layout = .{
            .sizing = .{ .width = fixed(16), .height = fixed(22) },
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_CENTER, .y = clay.CLAY_ALIGN_Y_CENTER },
        },
        .backgroundColor = if (hot) col.hover else col.transparent,
        .cornerRadius = clay_mod.cornerRadius(4),
        .border = .{ .color = if (ring) col.white else col.transparent, .width = clay_mod.borderAll(if (ring) 1 else 0) },
    });
    ui_mod.triangle(ui, dir, 7, if (hot) col.text else col.faint);
    ui_mod.close();
    ui.sem.annotate(eid, .{
        .id = name,
        .role = .button,
        .label = what,
        .focused = focused,
        .actions = .{ .click = true, .focus = true },
    });
}

/// One setting: its name, its value, and a slider.
fn sliderRow(app: *StudioApp, ui: *Ui, p: Param, tag: ?[]const u8) void {
    const sp = app.spec(p);
    const val = app.paramGet(p);
    const animated = app.isAnimated(p);

    ui_mod.open(.{ .layout = .{
        .sizing = .{ .width = grow(), .height = fit() },
        .padding = .{ .left = PAD, .right = PAD, .top = 3, .bottom = 4 },
        .childGap = 1,
        .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
    } });

    ui_mod.open(.{ .layout = .{
        .sizing = .{ .width = grow(), .height = fixed(22) },
        .childGap = 4,
        .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
        .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
    } });
    const reset_id = ui.fmt("reset.{s}", .{sp.sem_id});
    const lid = clay_mod.id(reset_id);
    ui_mod.open(.{ .id = lid, .layout = .{ .sizing = .{ .width = fit(), .height = fit() } } });
    ui_mod.label(sp.label, col.ink2);
    ui_mod.close();
    ui.sem.annotate(lid, .{
        .id = reset_id,
        .role = .button,
        .label = ui.fmt("Reset {s}", .{sp.label}),
        .actions = .{ .click = true },
    });
    if (sp.anim != null) keyCluster(app, ui, p, animated);
    if (tag) |words| ui_mod.text(words, ui_mod.FONT_UI, 12, col.anim);
    ui_mod.spacer();
    numberField(app, ui, p, .{ .color = if (animated) col.anim else col.text });
    ui_mod.close();

    const sid = clay_mod.id(sp.sem_id);
    const dragging = switch (app.drag) {
        .slider => |d| d.param.eql(p),
        else => false,
    };
    const focused = ui.isFocused(sp.sem_id);
    const ring = ui.showFocusRing(sp.sem_id);
    const hot = dragging or ring or ui.hovered(sid);
    const frac = params.toFrac(sp, val);
    ui_mod.open(.{
        .id = sid,
        .layout = .{
            .sizing = .{ .width = grow(), .height = fixed(14) },
            .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
        },
        .cornerRadius = clay_mod.cornerRadius(4),
        .border = .{ .color = if (ring) col.white else col.transparent, .width = clay_mod.borderAll(if (ring) 1 else 0) },
    });
    ui_mod.open(.{
        .layout = .{ .sizing = .{ .width = fixed(@round(frac * (TRACK_W - KNOB))), .height = fixed(2) } },
        .backgroundColor = if (animated) col.anim else col.muted,
    });
    ui_mod.close();
    ui_mod.open(.{
        .layout = .{ .sizing = .{ .width = fixed(KNOB), .height = fixed(KNOB) } },
        .backgroundColor = if (hot) col.white else col.ink2,
        .cornerRadius = clay_mod.cornerRadius(KNOB / 2.0),
    });
    ui_mod.close();
    ui_mod.open(.{ .layout = .{ .sizing = .{ .width = grow(), .height = fixed(2) } }, .backgroundColor = col.track });
    ui_mod.close();
    ui_mod.close();

    var buf: [32]u8 = undefined;
    const shown = params.formatValue(&buf, sp, val);
    ui.sem.annotate(sid, .{
        .id = sp.sem_id,
        .role = .slider,
        .label = sp.label,
        .value = ui.fmt("{s}{s}{s}", .{ shown, if (sp.unit.suffix().len > 0) " " else "", sp.unit.suffix() }),
        .focused = focused,
        .actions = .{ .click = true, .adjust = true, .drag = true, .focus = true, .text = true },
    });

    ui_mod.close();
}

/// A name on the left and one or more number boxes on the right.
fn numberRow(app: *StudioApp, ui: *Ui, name: []const u8, fields: []const Param) void {
    ui_mod.open(.{ .layout = .{
        .sizing = .{ .width = grow(), .height = fixed(28) },
        .padding = .{ .left = PAD, .right = PAD, .top = 0, .bottom = 0 },
        .childGap = 6,
        .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
        .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
    } });
    ui_mod.label(name, col.ink2);
    ui_mod.spacer();
    const w: f32 = if (fields.len >= 3) 58 else 74;
    for (fields) |p| numberField(app, ui, p, .{ .boxed = true, .width = w, .announce = true });
    ui_mod.close();
}

fn sectionHeader(app: *StudioApp, ui: *Ui, sec: ui_mod.Section, name: []const u8, title: []const u8) bool {
    const is_open = app.sectionOpen(sec);
    const eid = clay_mod.id(name);
    const hot = ui.hovered(eid);
    const focused = ui.isFocused(name);
    const ring = ui.showFocusRing(name);
    ui_mod.open(.{
        .id = eid,
        .layout = .{
            .sizing = .{ .width = grow(), .height = fixed(34) },
            .padding = .{ .left = PAD, .right = PAD, .top = 0, .bottom = 0 },
            .childGap = 8,
            .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
        },
        .backgroundColor = if (hot) col.raised else col.transparent,
        .border = .{ .color = if (ring) col.white else col.transparent, .width = clay_mod.borderAll(if (ring) 1 else 0) },
    });
    ui_mod.open(.{ .layout = .{
        .sizing = .{ .width = fixed(9), .height = fixed(9) },
        .childAlignment = .{ .x = clay.CLAY_ALIGN_X_CENTER, .y = clay.CLAY_ALIGN_Y_CENTER },
    } });
    ui_mod.triangle(ui, if (is_open) .down else .right, 7, col.faint);
    ui_mod.close();
    ui_mod.text(title, ui_mod.FONT_BOLD, 13, col.text);
    ui_mod.close();
    ui.sem.annotate(eid, .{
        .id = name,
        .role = .toggle,
        .label = title,
        .value = if (is_open) "open" else "closed",
        .focused = focused,
        .actions = .{ .click = true, .focus = true },
    });
    return is_open;
}

fn heading(title: []const u8) void {
    ui_mod.open(.{ .layout = .{
        .sizing = .{ .width = grow(), .height = fixed(34) },
        .padding = .{ .left = PAD, .right = PAD, .top = 0, .bottom = 0 },
        .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
    } });
    ui_mod.text(title, ui_mod.FONT_BOLD, 13, col.text);
    ui_mod.close();
}

fn note(body: []const u8) void {
    ui_mod.open(.{ .layout = .{
        .sizing = .{ .width = grow(), .height = fit() },
        .padding = .{ .left = PAD, .right = PAD, .top = 2, .bottom = 8 },
    } });
    ui_mod.paragraph(body, ui_mod.FONT_UI, 12, col.muted);
    ui_mod.close();
}

// ---------------------------------------------------------------------------
// Sections
// ---------------------------------------------------------------------------

fn keyframeSection(app: *StudioApp, ui: *Ui) void {
    const idx = app.selected_key orelse return;
    const kf = app.selectedKey() orelse return;
    const count = app.session.current.keyframes.len;

    ui_mod.open(.{ .layout = .{
        .sizing = .{ .width = grow(), .height = fixed(38) },
        .padding = .{ .left = PAD, .right = PAD, .top = 0, .bottom = 0 },
        .childGap = 8,
        .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
        .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
    } });
    ui_mod.diamond(ui, 9, col.anim, false);
    ui_mod.text("Keyframe", ui_mod.FONT_BOLD, 13, col.text);
    ui_mod.mono(kf.id, col.muted);
    ui_mod.spacer();
    ui_mod.text(ui.fmt("{d} of {d}", .{ idx + 1, count }), ui_mod.FONT_UI, 12, col.faint);
    ui_mod.close();

    numberRow(app, ui, "Time", &.{.key_time});

    // How the camera travels into this keyframe. The first keyframe has nothing before it.
    ui_mod.open(.{ .layout = .{
        .sizing = .{ .width = grow(), .height = fixed(30) },
        .padding = .{ .left = PAD, .right = PAD, .top = 0, .bottom = 0 },
        .childGap = 6,
        .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
        .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
    } });
    ui_mod.label("Arrives with", col.ink2);
    ui_mod.spacer();
    if (idx == 0) {
        ui_mod.text("The film starts here", ui_mod.FONT_UI, 12, col.faint);
    } else {
        const kind = stage_mod.EasingKind.fromString(kf.easing) catch .ease_in_out;
        easingButton(app, ui, app_mod.easingName(kind));
    }
    ui_mod.close();

    numberRow(app, ui, "Camera", &.{ .{ .key_pos = 0 }, .{ .key_pos = 1 }, .{ .key_pos = 2 } });
    numberRow(app, ui, "Looks at", &.{ .{ .key_target = 0 }, .{ .key_target = 1 }, .{ .key_target = 2 } });
    numberRow(app, ui, "Roll", &.{.key_roll});
    numberRow(app, ui, "Focus point", &.{ .key_focus_u, .key_focus_v });
    note("Camera and Looks at are left-right, up-down, and distance from the screen, in metres. Focus point is across and down the screen.");

    ui_mod.open(.{ .layout = .{
        .sizing = .{ .width = grow(), .height = fixed(36) },
        .padding = .{ .left = PAD, .right = PAD, .top = 0, .bottom = 8 },
        .childGap = 8,
        .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
        .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
    } });
    _ = ui_mod.button(ui, "key.duplicate", "Duplicate", .{});
    ui_mod.spacer();
    _ = ui_mod.button(ui, "key.delete", "Delete keyframe", .{ .style = .danger, .disabled = count <= 1 });
    ui_mod.close();
    ui_mod.hrule(col.line);
}

/// The button that opens the list of ways the camera can arrive at a keyframe.
fn easingButton(app: *StudioApp, ui: *Ui, caption: []const u8) void {
    const eid = clay_mod.id("key.easing");
    const is_open = app.menu == .easing;
    const hot = ui.hovered(eid);
    const focused = ui.isFocused("key.easing");
    const ring = ui.showFocusRing("key.easing");
    ui_mod.open(.{
        .id = eid,
        .layout = .{
            .sizing = .{ .width = fit(), .height = fixed(24) },
            .padding = .{ .left = 9, .right = 8, .top = 0, .bottom = 0 },
            .childGap = 8,
            .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
        },
        .backgroundColor = if (is_open) col.active else if (hot) col.hover else col.raised,
        .cornerRadius = clay_mod.cornerRadius(5),
        .border = .{ .color = if (ring) col.white else col.control, .width = clay_mod.borderAll(1) },
    });
    ui_mod.label(caption, col.text);
    ui_mod.triangle(ui, .down, 7, col.muted);
    ui_mod.close();
    ui.sem.annotate(eid, .{
        .id = "key.easing",
        .role = .button,
        .label = "How the camera arrives",
        .value = caption,
        .focused = focused,
        .actions = .{ .click = true, .focus = true },
    });
}

fn rideSourceWords(from: []const u8) []const u8 {
    if (std.mem.eql(u8, from, "camera.speed")) return "how fast the camera moves";
    if (std.mem.eql(u8, from, "camera.distance_m")) return "how far the camera is from the screen";
    if (std.mem.eql(u8, from, "lens.focus_distance_m")) return "where the lens is focused";
    if (std.mem.eql(u8, from, "lens.aperture_fstop")) return "the aperture";
    if (std.mem.eql(u8, from, "state.transition_mix")) return "the change from one screen to the next";
    return from;
}

fn rideParamWords(param: []const u8) []const u8 {
    if (std.mem.eql(u8, param, "lowpass_hz")) return "high cut";
    if (std.mem.eql(u8, param, "highpass_hz")) return "low cut";
    if (std.mem.eql(u8, param, "gain_db")) return "gain";
    if (std.mem.eql(u8, param, "pan")) return "pan";
    if (std.mem.eql(u8, param, "send")) return "room send";
    return param;
}

fn stemSection(app: *StudioApp, ui: *Ui) void {
    const si = app.selected_stem orelse return;
    const s = &app.session.current;
    const aud = s.audio orelse return;
    const stems = aud.stems orelse return;
    if (si >= stems.len) return;
    const st = stems[si];
    const color = ui_mod.parseHex(st.color) orelse col.stems[si % col.stems.len];

    ui_mod.open(.{ .layout = .{
        .sizing = .{ .width = grow(), .height = fixed(38) },
        .padding = .{ .left = PAD, .right = PAD, .top = 0, .bottom = 0 },
        .childGap = 8,
        .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
        .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
    } });
    ui_mod.open(.{
        .layout = .{ .sizing = .{ .width = fixed(8), .height = fixed(8) } },
        .backgroundColor = color,
        .cornerRadius = clay_mod.cornerRadius(2),
    });
    ui_mod.close();
    ui_mod.text(st.label orelse st.id, ui_mod.FONT_BOLD, 13, col.text);
    ui_mod.spacer();
    if (app.live_mix.bounced) |*b| {
        if (si < b.report.stems.len) {
            ui_mod.mono(ui.fmt("{d:.1} LUFS", .{b.report.stems[si].metrics.integrated_lufs}), col.muted);
        }
    }
    ui_mod.close();

    const ridden = "set by the camera";
    sliderRow(app, ui, .{ .stem = .gain }, if (params.activeRide(s, si, .gain) != null) ridden else null);
    sliderRow(app, ui, .{ .stem = .pan }, if (params.activeRide(s, si, .pan) != null) ridden else null);
    sliderRow(app, ui, .{ .stem = .send }, if (params.activeRide(s, si, .send) != null) ridden else null);
    sliderRow(app, ui, .{ .stem = .highpass }, if (params.activeRide(s, si, .highpass) != null) ridden else null);
    sliderRow(app, ui, .{ .stem = .lowpass }, if (params.activeRide(s, si, .lowpass) != null) ridden else null);

    if (st.rides.len > 0) {
        const r = st.rides[0];
        ui_mod.open(.{ .layout = .{
            .sizing = .{ .width = grow(), .height = fixed(32) },
            .padding = .{ .left = PAD, .right = PAD, .top = 0, .bottom = 0 },
            .childGap = 8,
            .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
        } });
        ui_mod.label("Camera ride", col.ink2);
        ui_mod.spacer();
        _ = ui_mod.button(ui, "sound.ride", if (r.enabled) "On" else "Off", .{
            .role = .toggle,
            .active = r.enabled,
            .sem_label = "Camera ride",
        });
        ui_mod.close();
        note(ui.fmt("This sound's {s} follows {s}, between {d:.0} and {d:.0}. While the ride is on, the slider above sets the top of that range.", .{
            rideParamWords(r.param),
            rideSourceWords(r.from),
            r.out[0],
            r.out[1],
        }));
    }
    ui_mod.hrule(col.line);

    heading("Whole mix");
    sliderRow(app, ui, .{ .stem = .master_lufs }, null);
    sliderRow(app, ui, .{ .stem = .master_ceiling }, null);
    sliderRow(app, ui, .{ .stem = .master_fade }, null);
    ui_mod.hrule(col.line);
}

fn pixelLayoutRow(app: *StudioApp, ui: *Ui) void {
    const current = app.session.current.surface.subpixel_layout;
    ui_mod.open(.{ .layout = .{
        .sizing = .{ .width = grow(), .height = fixed(32) },
        .padding = .{ .left = PAD, .right = PAD, .top = 0, .bottom = 0 },
        .childGap = 4,
        .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
        .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
    } });
    ui_mod.label("Pixel grid", col.ink2);
    ui_mod.spacer();
    _ = ui_mod.button(ui, "surface.pixels.rgb", "LCD", .{ .active = std.mem.eql(u8, current, "rgb_stripe") or std.mem.eql(u8, current, "bgr_stripe") });
    _ = ui_mod.button(ui, "surface.pixels.oled", "OLED", .{ .active = std.mem.eql(u8, current, "oled_stripe") });
    _ = ui_mod.button(ui, "surface.pixels.none", "Off", .{ .active = std.mem.eql(u8, current, "none") });
    ui_mod.close();
}

pub fn draw(app: *StudioApp, ui: *Ui) void {
    const panel_id = clay_mod.id("inspector");
    const content_id = clay_mod.id("inspector.content");

    // Synchronize ScrollState extents from previous frame's layout before opening the clip container.
    if (ui_mod.rectOf(ui.layout, panel_id)) |panel| {
        if (ui_mod.rectOf(ui.layout, content_id)) |content| {
            app.inspector_scroll.setExtents(panel.w, panel.h, content.w, content.h);
        }
    }

    ui_mod.open(.{
        .id = panel_id,
        .layout = .{
            .sizing = .{ .width = fixed(app_mod.INSPECTOR_W), .height = grow() },
            .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
        },
        .backgroundColor = col.surface,
        .clip = .{ .vertical = true, .childOffset = .{ .x = 0, .y = -app.inspector_scroll.offset[1] } },
        .border = .{ .color = col.line, .width = .{ .left = 1 } },
    });
    ui.sem.annotate(panel_id, .{ .id = "inspector", .role = .panel, .label = "Settings" });

    ui_mod.open(.{
        .id = content_id,
        .layout = .{
            .sizing = .{ .width = grow(), .height = fit() },
            .padding = .{ .left = 0, .right = 0, .top = 4, .bottom = 16 },
            .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
        },
    });

    if (app.selected_stem != null and app.audio_open) {
        stemSection(app, ui);
    } else if (app.selected_key != null) {
        keyframeSection(app, ui);
    }

    if (sectionHeader(app, ui, .lens, "section.lens", "Lens")) {
        sliderRow(app, ui, .{ .look = .focal }, null);
        sliderRow(app, ui, .{ .look = .aperture }, null);
        sliderRow(app, ui, .{ .look = .focus_dist }, null);
        sliderRow(app, ui, .{ .look = .max_coc }, null);
        ui_mod.gapH(6);
    }
    ui_mod.hrule(col.line);
    if (sectionHeader(app, ui, .surface, "section.surface", "Screen surface")) {
        pixelLayoutRow(app, ui);
        sliderRow(app, ui, .{ .look = .subpixel_str }, null);
        sliderRow(app, ui, .{ .look = .subpixel_peak }, null);
        sliderRow(app, ui, .{ .look = .glass_sheen }, null);
        sliderRow(app, ui, .{ .look = .light_pool }, null);
        ui_mod.gapH(6);
    }
    ui_mod.hrule(col.line);
    if (sectionHeader(app, ui, .film, "section.film", "Film look")) {
        sliderRow(app, ui, .{ .look = .exposure }, null);
        sliderRow(app, ui, .{ .look = .bloom }, null);
        sliderRow(app, ui, .{ .look = .vignette }, null);
        sliderRow(app, ui, .{ .look = .grain }, null);
        ui_mod.gapH(6);
    }
    ui_mod.hrule(col.line);
    ui_mod.gapH(8);
    note("Drag a number to change it, or click it to type. Hold Shift for fine steps. Double-click a name to put it back to its default. A diamond stores the value on a keyframe.");

    ui_mod.close();

    // When the settings run past the bottom, a thumb on the right edge shows scroll progress.
    if (app.inspector_scroll.canScrollY()) {
        const panel_h = app.inspector_scroll.viewport[1];
        const content_h = app.inspector_scroll.content[1];
        const thumb_h = @max(24.0, @round(panel_h * panel_h / @max(1.0, content_h)));
        const travel = @max(0.0, panel_h - thumb_h - 4.0);
        const norm_y = app.inspector_scroll.normalized()[1];
        ui_mod.open(.{
            .layout = .{ .sizing = .{ .width = fixed(3), .height = fixed(thumb_h) } },
            .backgroundColor = col.control,
            .cornerRadius = clay_mod.cornerRadius(2),
            .floating = ui_mod.floatAt(app_mod.INSPECTOR_W - 6, 2 + @round(travel * norm_y), 3),
        });
        ui_mod.close();
    }
    ui_mod.close();
}

// ---------------------------------------------------------------------------
// Sound levels, beside the picture while the sound rows are open
// ---------------------------------------------------------------------------

fn meterRow(ui: *Ui, elem_name: []const u8, name: []const u8, color: ui_mod.Color, db: f32) void {
    ui_mod.open(.{ .layout = .{
        .sizing = .{ .width = grow(), .height = fixed(22) },
        .childGap = 8,
        .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
        .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
    } });
    ui_mod.open(.{ .layout = .{ .sizing = .{ .width = fixed(78), .height = fit() } }, .clip = .{ .horizontal = true } });
    ui_mod.text(name, ui_mod.FONT_UI, 12, col.ink2);
    ui_mod.close();

    const bar_w: f32 = 122;
    const frac = live_mix_mod.dbToMeterFrac(db);
    ui_mod.meterBar(ui, clay_mod.id(elem_name), bar_w, 4, 2, frac, col.track, color);

    ui_mod.spacer();
    if (db <= -119.0) {
        ui_mod.mono("silent", col.faint);
    } else {
        ui_mod.mono(ui.fmt("{d:.0} dB", .{db}), col.muted);
    }
    ui_mod.close();
}

fn factRow(ui: *Ui, name: []const u8, value: []const u8, verdict: ?[]const u8, good: bool) void {
    ui_mod.open(.{ .layout = .{
        .sizing = .{ .width = grow(), .height = fixed(22) },
        .childGap = 8,
        .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
        .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
    } });
    ui_mod.text(name, ui_mod.FONT_UI, 12, col.ink2);
    ui_mod.spacer();
    if (verdict) |v| ui_mod.text(v, ui_mod.FONT_UI, 12, if (good) col.positive else col.anim);
    ui_mod.mono(value, col.text);
    _ = ui;
    ui_mod.close();
}

pub fn drawLevels(app: *StudioApp, ui: *Ui) void {
    const b = &(app.live_mix.bounced orelse return);
    const s = &app.session.current;
    const levels = app.live_mix.levelsAt(app.vp.playhead_sec);

    ui_mod.open(.{
        .id = clay_mod.id("levels"),
        .layout = .{
            .sizing = .{ .width = fixed(app_mod.LEVELS_W), .height = grow() },
            .padding = .{ .left = PAD, .right = PAD, .top = 12, .bottom = 12 },
            .childGap = 2,
            .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
        },
        .backgroundColor = col.surface,
        .border = .{ .color = col.line, .width = .{ .left = 1 } },
        .clip = .{ .vertical = true },
    });

    ui_mod.text("Levels at the playhead", ui_mod.FONT_BOLD, 13, col.text);
    ui_mod.gapH(6);
    const n = @min(levels.stem_count, b.stems.len);
    for (0..n) |i| {
        const color = ui_mod.parseHex(b.stems[i].color) orelse col.stems[i % col.stems.len];
        meterRow(ui, ui.fmt("meter.stem.{d}", .{i}), b.stems[i].label, color, levels.stem_db[i]);
    }
    meterRow(ui, "meter.room", "Room", col.stems[3], levels.reverb_db);
    meterRow(ui, "meter.master", "Mix", col.white, levels.master_db);

    ui_mod.gapH(10);
    ui_mod.hrule(col.line);
    ui_mod.gapH(10);

    const loud_id = clay_mod.id("sound.loudness");
    ui_mod.open(.{ .id = loud_id, .layout = .{
        .sizing = .{ .width = grow(), .height = fit() },
        .childGap = 2,
        .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
    } });
    ui_mod.text("Loudness of the whole film", ui_mod.FONT_BOLD, 13, col.text);
    ui_mod.gapH(6);
    const master = (s.audio orelse stage_mod.AudioSpec{}).master orelse stage_mod.AudioMaster{};
    const m = b.report.master;
    const on_target = @abs(m.integrated_lufs - master.target_lufs) <= 1.0;
    const under_ceiling = m.true_peak_dbtp <= master.ceiling_dbtp + 0.1;
    factRow(ui, "Overall", ui.fmt("{d:.1} LUFS", .{m.integrated_lufs}), if (on_target) "on target" else "off target", on_target);
    factRow(ui, "Loudest peak", ui.fmt("{d:.1} dBTP", .{m.true_peak_dbtp}), if (under_ceiling) "under the ceiling" else "over the ceiling", under_ceiling);
    factRow(ui, "Quiet to loud", ui.fmt("{d:.1} LU", .{m.lra_lu}), null, true);
    ui_mod.close();
    ui.sem.annotate(loud_id, .{
        .id = "sound.loudness",
        .role = .panel,
        .label = "Loudness of the whole film",
        .value = ui.fmt("{d:.1} LUFS, peak {d:.1} dBTP", .{ m.integrated_lufs, m.true_peak_dbtp }),
    });

    ui_mod.gapH(8);
    if (app.live_mix.dirty_bounce or app.live_mix.isBouncingAsync()) {
        ui_mod.paragraph("Updating the sound\u{2026}", ui_mod.FONT_UI, 12, col.muted);
    } else if (b.report.lint_flags.len == 0) {
        ui_mod.paragraph("No problems found in the mix.", ui_mod.FONT_UI, 12, col.muted);
    } else {
        ui_mod.paragraph("Worth a listen:", ui_mod.FONT_UI, 12, col.anim);
        for (b.report.lint_flags, 0..) |flag, fi| {
            if (fi >= 4) break;
            ui_mod.paragraph(ui.fmt("{s}", .{flag}), ui_mod.FONT_MONO, 12, col.muted);
        }
    }
    if (app.live_mix.solo_mask != 0) {
        ui_mod.gapH(6);
        ui_mod.paragraph("Solo is for listening only. The export always has every sound that is not muted.", ui_mod.FONT_UI, 12, col.muted);
    }

    ui_mod.close();
}
