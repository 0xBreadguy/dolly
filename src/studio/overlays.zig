//! Everything that floats above the layout: the labels over the picture, the notice that
//! follows a change, the presets and easing menus, and the export panel.
const std = @import("std");
const kiln = @import("kiln");
const clay_mod = kiln.layout.clay;
const clay = clay_mod.c;

const app_mod = @import("app.zig");
const ui_mod = @import("ui.zig");
const passes_mod = @import("passes.zig");
const edit_mod = @import("../project/edit.zig");
const stage_mod = @import("../project/stage.zig");
const export_job_mod = @import("export_job.zig");

const StudioApp = app_mod.StudioApp;
const Metrics = app_mod.Metrics;
const Ui = ui_mod.Ui;
const col = ui_mod.col;
const grow = ui_mod.grow;
const fixed = ui_mod.fixed;
const fit = ui_mod.fit;

fn small(s: []const u8, color: ui_mod.Color) void {
    ui_mod.text(s, ui_mod.FONT_UI, 12, color);
}

fn dot(color: ui_mod.Color) void {
    ui_mod.open(.{
        .layout = .{ .sizing = .{ .width = fixed(6), .height = fixed(6) } },
        .backgroundColor = color,
        .cornerRadius = clay_mod.cornerRadius(3),
    });
    ui_mod.close();
}

/// A dark label that sits on the picture.
fn chipOpen(f: clay.Clay_FloatingElementConfig) void {
    ui_mod.open(.{
        .layout = .{
            .sizing = .{ .width = fit(), .height = fixed(24) },
            .padding = .{ .left = 9, .right = 9, .top = 0, .bottom = 0 },
            .childGap = 8,
            .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
        },
        .backgroundColor = ui_mod.alpha(col.ground, 214),
        .cornerRadius = clay_mod.cornerRadius(5),
        .floating = f,
    });
}

// ---------------------------------------------------------------------------
// Labels over the picture
// ---------------------------------------------------------------------------

const PASS_TILES = [_]struct { name: []const u8, about: []const u8 }{
    .{ .name = "Scene", .about = "the screen, lit, before the lens" },
    .{ .name = "Depth", .about = "how far each point is from the camera" },
    .{ .name = "Blur amount", .about = "how blurred each point will be" },
    .{ .name = "Lens blur", .about = "the scene through the lens" },
    .{ .name = "Glow", .about = "light bleeding from bright areas" },
    .{ .name = "Final", .about = "the finished frame" },
};

/// Drawn inside the viewer, so positions are relative to its top-left corner.
pub fn pictureOverlays(app: *StudioApp, ui: *Ui, m: Metrics) void {
    const s = &app.session.current;
    const x0 = m.pic_x;
    const y0 = m.pic_y;

    switch (app.vp.mode) {
        .film => {
            chipOpen(ui_mod.floatAt(x0 + 12, y0 + 12, 2));
            small("Film", col.text);
            small("the finished picture. Click it to focus there.", col.muted);
            ui_mod.close();
        },
        .stage => {
            chipOpen(ui_mod.floatAt(x0 + 12, y0 + 12, 2));
            small("Stage", col.text);
            small("where the camera is. Drag to look around, scroll to zoom.", col.muted);
            ui_mod.close();

            var f = ui_mod.floatAt(x0 + m.pic_w - 12, y0 + 12, 2);
            f.attachPoints.element = clay.CLAY_ATTACH_POINT_RIGHT_TOP;
            chipOpen(f);
            const legend = [_]struct { name: []const u8, color: ui_mod.Color }{
                .{ .name = "Camera", .color = .{ .r = 77, .g = 199, .b = 250, .a = 255 } },
                .{ .name = "In focus", .color = .{ .r = 61, .g = 235, .b = 153, .a = 255 } },
                .{ .name = "Camera path", .color = .{ .r = 250, .g = 189, .b = 66, .a = 255 } },
            };
            for (legend) |item| {
                ui_mod.open(.{ .layout = .{ .sizing = .{ .width = fixed(10), .height = fixed(2) } }, .backgroundColor = item.color });
                ui_mod.close();
                small(item.name, col.ink2);
                ui_mod.gapW(2);
            }
            ui_mod.close();
        },
        .passes => {
            const tw = m.pic_w / 3.0;
            const th = m.pic_h / 2.0;
            for (PASS_TILES, 0..) |tile, i| {
                const cx: f32 = @floatFromInt(i % 3);
                const cy: f32 = @floatFromInt(i / 3);
                chipOpen(ui_mod.floatAt(@round(x0 + cx * tw) + 10, @round(y0 + cy * th) + 10, 2));
                small(ui.fmt("{d}  {s}", .{ i + 1, tile.name }), col.text);
                if (tw > 380.0) small(tile.about, col.muted);
                ui_mod.close();
            }
        },
    }

    if (app.vp.mode != .passes) {
        var f = ui_mod.floatAt(x0 + 12, y0 + m.pic_h - 12, 2);
        f.attachPoints.element = clay.CLAY_ATTACH_POINT_LEFT_BOTTOM;
        chipOpen(f);
        ui_mod.mono(ui.fmt("{d:.0} mm", .{app.eval.focal_length_mm}), col.ink2);
        ui_mod.mono(ui.fmt("f/{d:.1}", .{app.eval.aperture_fstop}), if (edit_mod.isAnimated(s, .aperture)) col.anim else col.ink2);
        ui_mod.mono(ui.fmt("focus {d:.2} m", .{app.paramGet(.{ .look = .focus_dist })}), if (edit_mod.isAnimated(s, .focus)) col.anim else col.ink2);
        ui_mod.close();
    }

    // Phase 4: Ghost Reticle (`InputSource.agent` focus-rack / viewport target feedback)
    if (app.vp.ghost_reticle_active and app.vp.ghost_reticle_alpha > 0.005 and app.vp.mode == .film) {
        const ret_sz: f32 = 52.0;
        const gx = std.math.clamp(app.vp.ghost_reticle_x.value, 0.0, 1.0);
        const gy = std.math.clamp(app.vp.ghost_reticle_y.value, 0.0, 1.0);
        const rx = @round(x0 + gx * m.pic_w - ret_sz * 0.5);
        const ry = @round(y0 + gy * m.pic_h - ret_sz * 0.5);
        const pulse = std.math.clamp(1.0 - app.vp.ghost_reticle_alpha, 0.0, 1.0);
        const payload = ui.layout.allocCustom(passes_mod.ReticlePayload{
            .alpha = app.vp.ghost_reticle_alpha,
            .color = .{ 77.0 / 255.0, 214.0 / 255.0, 152.0 / 255.0, 0.92 },
            .pulse = pulse,
        });
        const elem = ui.layout.allocCustom(ui_mod.custom.CustomElement.customPass(&ui.passes.reticle_pass, payload));
        ui_mod.open(.{
            .id = clay_mod.id("stage.ghost_reticle"),
            .layout = .{ .sizing = .{ .width = fixed(ret_sz), .height = fixed(ret_sz) } },
            .custom = .{ .customData = elem },
            .floating = ui_mod.floatAt(rx, ry, 5),
        });
        ui_mod.close();
    }

    // Phase 4: The Glass Witness live optical subpixel loupe
    if (app.vp.loupe_enabled and app.vp.mode == .film) {
        const loupe_sz: f32 = 168.0;
        const probe = app.vp.currentLoupeProbe();
        const uv = probe.uv;
        // Anchor in bottom-right of the picture unless the inspected point is in that corner.
        const in_br = uv[0] > 0.68 and uv[1] > 0.55;
        const lx = @round(x0 + m.pic_w - loupe_sz - 16.0);
        const ly = @round(if (in_br) y0 + 16.0 else y0 + m.pic_h - loupe_sz - 38.0);
        const tex_w: f32 = if (app.vp.pipeline_ready and app.vp.pipeline.width > 0) @floatFromInt(app.vp.pipeline.width) else @max(16.0, m.pic_w);
        const tex_h: f32 = if (app.vp.pipeline_ready and app.vp.pipeline.height > 0) @floatFromInt(app.vp.pipeline.height) else @max(16.0, m.pic_h);
        const payload = ui.layout.allocCustom(passes_mod.LoupePayload{
            .pipeline = &app.vp.pipeline,
            .pipeline_ready = &app.vp.pipeline_ready,
            .scene_tex = if (app.vp.pipeline_ready) app.vp.pipeline.scene_tex else 0,
            .final_tex = if (app.vp.pipeline_ready) app.vp.pipeline.final_tex else 0,
            .sample_uv = uv,
            .tex_size = .{ tex_w, tex_h },
            .zoom = app.vp.loupe_zoom,
            .coc_px = probe.coc_px,
            .subpixel_vis = probe.subpixel_vis,
        });
        const elem = ui.layout.allocCustom(ui_mod.custom.CustomElement.customPass(&ui.passes.loupe_pass, payload));
        ui_mod.open(.{
            .id = clay_mod.id("glass.witness.lens"),
            .layout = .{ .sizing = .{ .width = fixed(loupe_sz), .height = fixed(loupe_sz) } },
            .custom = .{ .customData = elem },
            .floating = ui_mod.floatAt(lx, ly, 6),
        });
        ui_mod.close();

        var cf = ui_mod.floatAt(lx + loupe_sz * 0.5, ly + loupe_sz + 8.0, 6);
        cf.attachPoints.element = clay.CLAY_ATTACH_POINT_CENTER_TOP;
        chipOpen(cf);
        const sharp = @abs(probe.coc_px) < 0.75;
        dot(if (sharp) col.positive else col.anim);
        ui_mod.mono(ui.fmt("{d:.0}x", .{app.vp.loupe_zoom}), col.text);
        ui_mod.mono(ui.fmt("CoC {d:.1}px", .{probe.coc_px}), if (sharp) col.ink2 else col.anim);
        ui_mod.mono(ui.fmt("subpx {d:.0}%", .{probe.subpixel_vis * 100.0}), col.muted);
        ui_mod.close();
    }
}

// ---------------------------------------------------------------------------
// Export button (in the top bar)
// ---------------------------------------------------------------------------

pub fn exportButton(app: *StudioApp, ui: *Ui) void {
    const phase = app.export_job.getPhase();
    if (!phase.isRunning() and phase != .done and phase != .failed) {
        _ = ui_mod.button(ui, "export.button", "Export 4K MP4", .{
            .style = .primary,
            .height = 28,
            .pad_x = 13,
            .active = app.export_open,
        });
        return;
    }

    const eid = clay_mod.id("export.button");
    const hot = ui.hovered(eid);
    const focused = ui.isFocused("export.button");
    const ring = ui.showFocusRing("export.button");
    const caption: []const u8 = switch (phase) {
        .done => "Exported",
        .failed => "Export failed",
        else => if (app.export_job.isCancelling())
            "Cancelling\u{2026}"
        else
            ui.fmt("Exporting {d}%", .{@as(u32, @intFromFloat(@round(app.export_job.fraction() * 100.0)))}),
    };
    ui_mod.open(.{
        .id = eid,
        .layout = .{
            .sizing = .{ .width = fixed(148), .height = fixed(28) },
            .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
        },
        .backgroundColor = if (app.export_open) col.active else if (hot) col.hover else col.raised,
        .cornerRadius = clay_mod.cornerRadius(5),
        .border = .{ .color = if (ring) col.white else col.control, .width = clay_mod.borderAll(1) },
        .clip = .{ .horizontal = true, .vertical = true },
    });
    ui_mod.open(.{ .layout = .{
        .sizing = .{ .width = grow(), .height = grow() },
        .childGap = 7,
        .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
        .childAlignment = .{ .x = clay.CLAY_ALIGN_X_CENTER, .y = clay.CLAY_ALIGN_Y_CENTER },
    } });
    switch (phase) {
        .done => dot(if (app.export_job.result.all_passed) col.positive else col.anim),
        .failed => dot(col.negative),
        else => {},
    }
    ui_mod.label(caption, col.text);
    ui_mod.close();
    if (phase.isRunning()) {
        ui_mod.meterBar(ui, clay_mod.id("export.btn.progress"), 148, 2, 0, app.export_job.fraction(), col.track, col.white);
    }
    ui_mod.close();
    ui.sem.annotate(eid, .{
        .id = "export.button",
        .role = .button,
        .label = "Export",
        .value = caption,
        .focused = focused,
        .actions = .{ .click = true, .focus = true },
    });
}

// ---------------------------------------------------------------------------
// Floating layers (SemanticTree modal occlusion truth)
// ---------------------------------------------------------------------------

fn anchored(target: []const u8, element_point: c_uint, parent_point: c_uint, dx: f32, dy: f32) clay.Clay_FloatingElementConfig {
    return .{
        .offset = .{ .x = dx, .y = dy },
        .parentId = clay_mod.id(target).id,
        .zIndex = 40,
        .attachPoints = .{ .element = @intCast(element_point), .parent = @intCast(parent_point) },
        .pointerCaptureMode = clay.CLAY_POINTER_CAPTURE_MODE_PASSTHROUGH,
        .attachTo = clay.CLAY_ATTACH_TO_ELEMENT_WITH_ID,
    };
}

fn panelOpen(name: []const u8, width: f32, f: clay.Clay_FloatingElementConfig) clay.Clay_ElementId {
    const eid = clay_mod.id(name);
    ui_mod.open(.{
        .id = eid,
        .layout = .{
            .sizing = .{ .width = fixed(width), .height = fit() },
            .padding = clay_mod.paddingAll(6),
            .childGap = 2,
            .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
        },
        .backgroundColor = col.raised,
        .cornerRadius = clay_mod.cornerRadius(8),
        .border = .{ .color = col.control, .width = clay_mod.borderAll(1) },
        .floating = f,
    });
    return eid;
}

fn notice(app: *StudioApp, ui: *Ui, m: Metrics) void {
    const n = app.notice orelse return;
    var f = ui_mod.floatRoot(@round(m.pic_x + m.pic_w / 2.0), app_mod.TOPBAR_H + 1 + m.pic_y + 12, 30);
    f.attachPoints.element = clay.CLAY_ATTACH_POINT_CENTER_TOP;
    const eid = clay_mod.id("notice");
    ui_mod.open(.{
        .id = eid,
        .layout = .{
            .sizing = .{ .width = fit(), .height = fixed(32) },
            .padding = .{ .left = 12, .right = 6, .top = 0, .bottom = 0 },
            .childGap = 10,
            .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
        },
        .backgroundColor = col.raised,
        .cornerRadius = clay_mod.cornerRadius(7),
        .border = .{ .color = col.control, .width = clay_mod.borderAll(1) },
        .floating = f,
    });
    const body = ui.fmt("{s}", .{n.text()});
    ui.sem.annotate(eid, .{ .id = "notice", .role = .panel, .label = "Notice", .value = body });
    ui_mod.label(body, col.text);
    if (n.undo) {
        _ = ui_mod.button(ui, "notice.undo", "Undo", .{ .height = 22, .pad_x = 8, .sem_label = "Undo last action" });
    }
    _ = ui_mod.button(ui, "notice.dismiss", "\u{00D7}", .{ .style = .ghost, .height = 22, .pad_x = 6, .sem_label = "Dismiss" });
    ui_mod.close();
}

fn presetsMenu(app: *StudioApp, ui: *Ui) void {
    const f = anchored("camera.presets", clay.CLAY_ATTACH_POINT_LEFT_BOTTOM, clay.CLAY_ATTACH_POINT_LEFT_TOP, 0, -6);
    const eid = panelOpen("presets.menu", 340, f);
    ui.sem.annotate(eid, .{ .id = "presets.menu", .role = .dialog, .label = "Camera moves", .modal = true });

    ui_mod.open(.{ .layout = .{
        .sizing = .{ .width = grow(), .height = fit() },
        .padding = .{ .left = 8, .right = 8, .top = 6, .bottom = 6 },
        .childGap = 3,
        .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
    } });
    ui_mod.text("Camera moves", ui_mod.FONT_BOLD, 13, col.text);
    ui_mod.paragraph("Picking one replaces the camera keyframes and the lens. Screens and sound stay as they are. You can undo it.", ui_mod.FONT_UI, 12, col.muted);
    ui_mod.close();
    ui_mod.hrule(col.line);

    for (app_mod.PRESETS, 0..) |p, i| {
        const sem_id = ui.fmt("preset.{s}", .{@tagName(p.kind)});
        const item = clay_mod.idIndexed("preset.item", @intCast(i));
        const hot = ui.hovered(item);
        const active = app.menu_nav.active == i or ui.isFocused(sem_id);
        ui_mod.open(.{
            .id = item,
            .layout = .{
                .sizing = .{ .width = grow(), .height = fit() },
                .padding = .{ .left = 8, .right = 8, .top = 7, .bottom = 8 },
                .childGap = 2,
                .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
            },
            .backgroundColor = if (hot or active) col.active else col.transparent,
            .cornerRadius = clay_mod.cornerRadius(5),
            .border = .{ .color = if (active) col.control else col.transparent, .width = clay_mod.borderAll(if (active) 1 else 0) },
        });
        ui_mod.open(.{ .layout = ui_mod.row(8) });
        ui_mod.text(p.name, ui_mod.FONT_BOLD, 13, col.text);
        ui_mod.spacer();
        small(ui.fmt("{d} keyframes", .{p.keys}), col.faint);
        ui_mod.close();
        ui_mod.paragraph(p.about, ui_mod.FONT_UI, 12, col.muted);
        ui_mod.close();
        ui.sem.annotate(item, .{
            .id = sem_id,
            .role = .button,
            .label = p.name,
            .value = p.about,
            .focused = active,
            .actions = .{ .click = true, .focus = true },
        });
    }
    ui_mod.close();
}

fn easingAbout(kind: stage_mod.EasingKind) []const u8 {
    return switch (kind) {
        .linear => "The same speed the whole way.",
        .ease_in_out => "Starts gently and ends gently.",
        .cubic_out => "Starts quickly and eases to a stop.",
        .expo_out => "Most of the move happens early.",
        .spring => "Overshoots a little, then settles.",
        .hold => "Holds the previous pose, then cuts cleanly.",
    };
}

fn easingMenu(app: *StudioApp, ui: *Ui) void {
    const kf = app.selectedKey() orelse return;
    const current = stage_mod.EasingKind.fromString(kf.easing) catch .ease_in_out;
    const f = anchored("key.easing", clay.CLAY_ATTACH_POINT_RIGHT_TOP, clay.CLAY_ATTACH_POINT_RIGHT_BOTTOM, 0, 6);
    const eid = panelOpen("easing.menu", 268, f);
    ui.sem.annotate(eid, .{ .id = "easing.menu", .role = .dialog, .label = "How the camera arrives", .modal = true });

    for (app_mod.EASINGS, 0..) |kind, i| {
        const sem_id = ui.fmt("easing.{s}", .{@tagName(kind)});
        const item = clay_mod.idIndexed("easing.item", @intCast(i));
        const hot = ui.hovered(item);
        const active = app.menu_nav.active == i or ui.isFocused(sem_id);
        const chosen = kind == current;
        ui_mod.open(.{
            .id = item,
            .layout = .{
                .sizing = .{ .width = grow(), .height = fit() },
                .padding = .{ .left = 8, .right = 8, .top = 6, .bottom = 7 },
                .childGap = 9,
                .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_TOP },
            },
            .backgroundColor = if (hot or active) col.active else col.transparent,
            .cornerRadius = clay_mod.cornerRadius(5),
            .border = .{ .color = if (active) col.control else col.transparent, .width = clay_mod.borderAll(if (active) 1 else 0) },
        });
        ui_mod.open(.{ .layout = .{
            .sizing = .{ .width = fixed(6), .height = fixed(16) },
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_CENTER, .y = clay.CLAY_ALIGN_Y_CENTER },
        } });
        if (chosen) dot(col.white);
        ui_mod.close();
        ui_mod.open(.{ .layout = .{
            .sizing = .{ .width = grow(), .height = fit() },
            .childGap = 1,
            .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
        } });
        ui_mod.label(app_mod.easingName(kind), col.text);
        small(easingAbout(kind), col.muted);
        ui_mod.close();
        ui_mod.close();
        ui.sem.annotate(item, .{
            .id = sem_id,
            .role = .button,
            .label = app_mod.easingName(kind),
            .value = if (chosen) "in use" else "",
            .focused = active,
            .actions = .{ .click = true, .focus = true },
        });
    }
    ui_mod.close();
}

// ---------------------------------------------------------------------------
// Export panel
// ---------------------------------------------------------------------------

fn fact(name: []const u8, value: []const u8) void {
    ui_mod.open(.{ .layout = .{
        .sizing = .{ .width = grow(), .height = fixed(22) },
        .childGap = 8,
        .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
        .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
    } });
    ui_mod.open(.{ .layout = .{ .sizing = .{ .width = fixed(64), .height = fit() } } });
    small(name, col.muted);
    ui_mod.close();
    small(value, col.text);
    ui_mod.close();
}

const StepState = enum { waiting, now, done };

fn stepRow(name: []const u8, state: StepState, detail: []const u8) void {
    ui_mod.open(.{ .layout = .{
        .sizing = .{ .width = grow(), .height = fixed(22) },
        .childGap = 9,
        .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
        .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
    } });
    dot(switch (state) {
        .waiting => col.control,
        .now => col.white,
        .done => col.positive,
    });
    small(name, if (state == .waiting) col.faint else col.text);
    ui_mod.spacer();
    if (detail.len > 0) ui_mod.mono(detail, col.muted);
    ui_mod.close();
}

fn stepState(phase: export_job_mod.Phase, step: export_job_mod.Phase) StepState {
    const p = @backingInt(phase);
    const st = @backingInt(step);
    if (p > st) return .done;
    if (p == st) return .now;
    return .waiting;
}

fn buttonsOpen() void {
    ui_mod.gapH(8);
    ui_mod.open(.{ .layout = .{
        .sizing = .{ .width = grow(), .height = fit() },
        .childGap = 8,
        .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
        .childAlignment = .{ .x = clay.CLAY_ALIGN_X_RIGHT, .y = clay.CLAY_ALIGN_Y_CENTER },
    } });
}

fn exportPanel(app: *StudioApp, ui: *Ui) void {
    const s = &app.session.current;
    const job = &app.export_job;
    const phase = job.getPhase();
    const f = anchored("export.button", clay.CLAY_ATTACH_POINT_RIGHT_TOP, clay.CLAY_ATTACH_POINT_RIGHT_BOTTOM, 0, 10);

    const eid = clay_mod.id("export.panel");
    ui_mod.open(.{
        .id = eid,
        .layout = .{
            .sizing = .{ .width = fixed(372), .height = fit() },
            .padding = clay_mod.paddingAll(16),
            .childGap = 4,
            .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
        },
        .backgroundColor = col.raised,
        .cornerRadius = clay_mod.cornerRadius(9),
        .border = .{ .color = col.control, .width = clay_mod.borderAll(1) },
        .floating = f,
    });
    ui.sem.annotate(eid, .{ .id = "export.panel", .role = .dialog, .label = "Export", .value = @tagName(phase), .modal = true });

    const file_text = "out/" ++ app_mod.EXPORT_FILE;
    switch (phase) {
        .idle => {
            ui_mod.text("Export the film", ui_mod.FONT_BOLD, 14, col.text);
            ui_mod.gapH(6);
            fact("File", file_text);
            fact("Picture", ui.fmt("3840 \u{00D7} 2160 (4K), {d} fps, {d:.1} s", .{ s.meta.fps, s.meta.duration_sec }));
            fact("Sound", if (s.audio != null) "Included" else "None. The film will be silent.");
            if (s.cues.len > 0) {
                fact("Checks", ui.fmt("{d} sync cue{s}, checked on the finished file", .{ s.cues.len, if (s.cues.len == 1) "" else "s" }));
            }
            ui_mod.gapH(6);
            ui_mod.paragraph("It renders in the background, so you can keep working. An earlier export with this name is replaced only when the new one finishes.", ui_mod.FONT_UI, 12, col.muted);
            buttonsOpen();
            _ = ui_mod.button(ui, "export.close", "Not now", .{ .height = 28 });
            _ = ui_mod.button(ui, "export.render", "Render", .{ .style = .primary, .height = 28, .pad_x = 14, .hint = "Enter" });
            ui_mod.close();
        },
        .starting, .audio, .frames, .encode, .verify => {
            const pct: u32 = @intFromFloat(@round(job.fraction() * 100.0));
            ui_mod.open(.{ .layout = ui_mod.row(8) });
            const stopping = job.isCancelling();
            ui_mod.text(if (stopping) "Cancelling\u{2026}" else "Exporting", ui_mod.FONT_BOLD, 14, col.text);
            ui_mod.spacer();
            ui_mod.text(ui.fmt("{d}%", .{pct}), ui_mod.FONT_MONO, 14, col.text);
            ui_mod.close();
            ui_mod.gapH(6);
            const bar_w: f32 = 372 - 32;
            ui_mod.meterBar(ui, clay_mod.id("export.panel.progress"), bar_w, 4, 2, job.fraction(), col.track, col.white);
            ui_mod.gapH(8);

            const frame = job.frame.load(.acquire);
            const total = job.total.load(.acquire);
            const frames_detail: []const u8 = if (phase == .frames and total > 0) blk: {
                if (job.secondsLeft()) |left| {
                    break :blk ui.fmt("{d} of {d}, about {d:.0} s left", .{ frame, total, @max(1.0, left) });
                }
                break :blk ui.fmt("{d} of {d}", .{ frame, total });
            } else "";
            stepRow("Mix the sound", stepState(phase, .audio), "");
            stepRow("Render the frames", stepState(phase, .frames), frames_detail);
            stepRow("Finish the file", stepState(phase, .encode), "");
            stepRow("Check the sync cues", stepState(phase, .verify), "");
            ui_mod.gapH(6);
            ui_mod.paragraph("This is the film as it was when you pressed Render. Keep editing: changes you make now are not in this file.", ui_mod.FONT_UI, 12, col.muted);
            buttonsOpen();
            _ = ui_mod.button(ui, "export.hide", "Hide", .{ .height = 28 });
            _ = ui_mod.button(ui, "export.cancel", "Cancel export", .{ .style = if (stopping) .plain else .danger, .height = 28, .disabled = stopping });
            ui_mod.close();
        },
        .done => {
            const r = &job.result;
            ui_mod.open(.{ .layout = ui_mod.row(8) });
            dot(if (r.all_passed) col.positive else col.anim);
            ui_mod.text(if (r.all_passed) "Export finished" else "Exported, with a sync cue off", ui_mod.FONT_BOLD, 14, col.text);
            ui_mod.close();
            ui_mod.gapH(6);
            fact("File", file_text);
            if (r.has_loudness) {
                fact("Sound", ui.fmt("{d:.1} LUFS, peak {d:.1} dBTP{s}", .{
                    r.integrated_lufs,
                    r.true_peak_dbtp,
                    if (r.loudness_passed) "" else " (off target)",
                }));
            }
            ui_mod.gapH(4);
            if (r.has_report and r.cue_count > 0) {
                small("Sync cues, measured on the finished file", col.muted);
                for (r.cues[0..r.cue_count]) |*cue| {
                    ui_mod.open(.{ .layout = .{
                        .sizing = .{ .width = grow(), .height = fixed(22) },
                        .childGap = 9,
                        .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
                        .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
                    } });
                    dot(if (cue.passed) col.positive else col.negative);
                    small(ui.fmt("{s}", .{cue.id()}), col.text);
                    ui_mod.spacer();
                    if (cue.delta_ms) |d| {
                        ui_mod.mono(ui.fmt("{s}{d:.0} ms{s}", .{
                            if (d >= 0.0) "+" else "",
                            d,
                            if (cue.passed) "" else ui.fmt(" (limit {d:.0})", .{cue.tol_ms}),
                        }), if (cue.passed) col.muted else col.negative);
                    } else {
                        ui_mod.mono(if (cue.passed) "on time" else "not found", if (cue.passed) col.muted else col.negative);
                    }
                    ui_mod.close();
                }
            } else {
                ui_mod.paragraph("This project has no sync cues, so there was nothing to check.", ui_mod.FONT_UI, 12, col.muted);
            }
            buttonsOpen();
            _ = ui_mod.button(ui, "export.reveal", "Show in folder", .{ .height = 28 });
            _ = ui_mod.button(ui, "export.done", "Done", .{ .style = .primary, .height = 28, .pad_x = 14 });
            ui_mod.close();
        },
        .failed => {
            ui_mod.open(.{ .layout = ui_mod.row(8) });
            dot(col.negative);
            ui_mod.text("Export failed", ui_mod.FONT_BOLD, 14, col.text);
            ui_mod.close();
            ui_mod.gapH(6);
            var buf: [512]u8 = undefined;
            const why = job.errorText(&buf);
            if (job.failed_frame > 0) small(ui.fmt("It stopped at frame {d}.", .{job.failed_frame}), col.text);
            if (why.len > 0) ui_mod.paragraph(ui.fmt("{s}", .{why}), ui_mod.FONT_MONO, 12, col.muted);
            ui_mod.gapH(4);
            ui_mod.paragraph("Nothing was written. Your last export is untouched.", ui_mod.FONT_UI, 12, col.muted);
            buttonsOpen();
            _ = ui_mod.button(ui, "export.dismiss", "Close", .{ .height = 28 });
            _ = ui_mod.button(ui, "export.retry", "Try again", .{ .style = .primary, .height = 28, .pad_x = 14 });
            ui_mod.close();
        },
        .cancelled => {
            ui_mod.text("Export cancelled", ui_mod.FONT_BOLD, 14, col.text);
            ui_mod.gapH(6);
            ui_mod.paragraph("Nothing was written. Your last export is untouched.", ui_mod.FONT_UI, 12, col.muted);
            buttonsOpen();
            _ = ui_mod.button(ui, "export.dismiss", "Close", .{ .height = 28 });
            _ = ui_mod.button(ui, "export.retry", "Export again", .{ .style = .primary, .height = 28, .pad_x = 14 });
            ui_mod.close();
        },
    }
    ui_mod.close();
}

/// Called last in the layout pass, so floating layers draw and hit-test above everything else.
pub fn draw(app: *StudioApp, ui: *Ui, m: Metrics) void {
    switch (app.menu) {
        .none => {},
        .presets => presetsMenu(app, ui),
        .easing => easingMenu(app, ui),
    }
    if (app.export_open) exportPanel(app, ui);
    // Emit the notice after modal panels so notice actions remain clickable above overlays.
    notice(app, ui, m);
}
