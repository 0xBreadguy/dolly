//! Shared drawing helpers for the studio: the palette, text, small shapes, buttons, and the
//! list of clickable regions each frame produces.
//!
//! The look follows `design/mockups/consensus/DECISION.md`: neutral dark grey with no colour
//! cast (so the interface never tints how the picture reads), one warm accent that means
//! "this changes over time" and nothing else, and one white button for the main action.
const std = @import("std");
const kiln = @import("kiln");
pub const clay_mod = kiln.layout.clay;
pub const clay = clay_mod.c;
pub const semantics = kiln.layout.semantics;
const stage_mod = @import("../project/stage.zig");
const pipe_mod = @import("../renderer/pipeline.zig");

pub const Color = clay.Clay_Color;

fn rgb(r: f32, g: f32, b: f32) Color {
    return .{ .r = r, .g = g, .b = b, .a = 255 };
}

pub fn alpha(c: Color, a: f32) Color {
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = a };
}

pub const col = struct {
    pub const ground = rgb(11, 11, 12);
    pub const surface = rgb(17, 17, 19);
    pub const raised = rgb(24, 24, 27);
    pub const hover = rgb(30, 30, 34);
    pub const active = rgb(38, 38, 43);
    pub const line = rgb(34, 34, 38);
    pub const rule = rgb(26, 26, 29);
    pub const control = rgb(58, 58, 64);
    pub const track = rgb(44, 44, 49);
    pub const text = rgb(236, 236, 236);
    pub const ink2 = rgb(207, 207, 212);
    pub const muted = rgb(169, 169, 174);
    pub const faint = rgb(139, 139, 145);
    pub const white = rgb(244, 244, 245);
    /// The one accent. It marks settings that change over time, and their keyframes.
    pub const anim = rgb(233, 180, 76);
    pub const anim_dim = Color{ .r = 233, .g = 180, .b = 76, .a = 82 };
    pub const positive = rgb(63, 192, 122);
    pub const negative = rgb(229, 86, 111);
    pub const transparent = Color{ .r = 0, .g = 0, .b = 0, .a = 0 };
    /// Default stem colours, used when a stem does not name its own.
    pub const stems = [_]Color{ rgb(200, 208, 220), rgb(224, 122, 61), rgb(126, 163, 150), rgb(154, 154, 166) };
};

pub const FONT_UI: u16 = 0;
pub const FONT_BOLD: u16 = 1;
pub const FONT_MONO: u16 = 2;

// ---------------------------------------------------------------------------
// Clickable regions
// ---------------------------------------------------------------------------

/// Every numeric value the studio can show in a slider or a number field.
pub const Param = union(enum) {
    look: LookId,
    stem: StemParam,
    key_time,
    key_pos: u2,
    key_target: u2,
    key_roll,
    key_focus_u,
    key_focus_v,

    pub fn eql(a: Param, b: Param) bool {
        return std.meta.eql(a, b);
    }
};

pub const LookId = enum(u8) {
    focal,
    aperture,
    focus_dist,
    max_coc,
    subpixel_str,
    subpixel_peak,
    glass_sheen,
    light_pool,
    bloom,
    exposure,
    vignette,
    grain,
};

pub const StemParam = enum(u8) {
    highpass,
    lowpass,
    send,
    pan,
    gain,
    master_lufs,
    master_ceiling,
    master_fade,
};

pub const Section = enum(u8) { lens, surface, film };

/// What a click on a region does. The layout pass records these; the event handler runs them.
pub const Action = union(enum) {
    none,
    /// Swallows the click so it does not fall through to whatever is underneath.
    block,
    set_view: pipe_mod.RenderMode,
    undo,
    redo,
    play_toggle,
    to_start,
    step: i8,
    loop_toggle,
    mute_toggle,
    /// Drag along the timeline to move the playhead.
    scrub,
    select_key: usize,
    deselect,
    camera_toggle,
    audio_toggle,
    presets_toggle,
    preset_apply: stage_mod.PresetKind,
    add_key,
    key_duplicate,
    key_delete,
    easing_menu_toggle,
    easing_pick: stage_mod.EasingKind,
    /// Jump the playhead to the previous (-1) or next (+1) keyframe.
    key_jump: i8,
    slider: Param,
    number: Param,
    /// Double-click target: puts a setting back to its default.
    reset: Param,
    /// Stores this setting's present value on a keyframe at the playhead, which is what makes
    /// a setting change over time.
    anim_key: Param,
    section_toggle: Section,
    subpixel: u8,
    stem_select: usize,
    stem_mute: usize,
    stem_solo: usize,
    ride_toggle,
    add_score,
    export_toggle,
    export_start,
    export_cancel,
    export_close,
    export_reveal,
    notice_undo,
    notice_dismiss,
};

pub const Hit = struct {
    id: clay.Clay_ElementId,
    action: Action,
    /// Regions on a floating layer (menus, the export panel) are tested before the rest.
    overlay: bool = false,
    /// A scrolling panel this region lives in. Parts scrolled out of it cannot be clicked.
    clip: ?clay.Clay_ElementId = null,
};

pub const HitList = struct {
    items: [768]Hit = undefined,
    len: usize = 0,

    pub fn reset(self: *HitList) void {
        self.len = 0;
    }

    pub fn add(self: *HitList, hit: Hit) void {
        if (self.len >= self.items.len) return;
        self.items[self.len] = hit;
        self.len += 1;
    }
};

pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    pub fn contains(self: Rect, px: f32, py: f32) bool {
        return px >= self.x and px <= self.x + self.w and py >= self.y and py <= self.y + self.h;
    }

    pub fn fracX(self: Rect, px: f32) f32 {
        if (self.w <= 0.0) return 0.0;
        return std.math.clamp((px - self.x) / self.w, 0.0, 1.0);
    }
};

/// One frame's drawing context.
pub const Ui = struct {
    layout: *clay_mod.LayoutContext,
    sem: *semantics.SemanticTree,
    hits: *HitList,
    /// True while the regions being drawn sit on a floating layer.
    overlay: bool = false,
    /// Set while drawing inside a scrolling panel.
    clip: ?clay.Clay_ElementId = null,

    pub fn hit(self: *Ui, id: clay.Clay_ElementId, action: Action) void {
        self.hits.add(.{ .id = id, .action = action, .overlay = self.overlay, .clip = self.clip });
    }

    pub fn hovered(self: *Ui, id: clay.Clay_ElementId) bool {
        return self.layout.pointerOver(id);
    }

    /// Formats text that lives until this frame has been drawn.
    pub fn fmt(self: *Ui, comptime format: []const u8, args: anytype) []const u8 {
        return std.fmt.allocPrint(self.layout.frameAllocator(), format, args) catch "";
    }
};

pub fn rectOf(layout: *clay_mod.LayoutContext, id: clay.Clay_ElementId) ?Rect {
    const d = layout.getElementData(id);
    if (!d.found) return null;
    return .{ .x = d.boundingBox.x, .y = d.boundingBox.y, .w = d.boundingBox.width, .h = d.boundingBox.height };
}

// ---------------------------------------------------------------------------
// Primitives
// ---------------------------------------------------------------------------

pub const grow = clay_mod.sizingGrow;
pub const fixed = clay_mod.sizingFixed;
pub const fit = clay_mod.sizingFit;

pub fn open(decl: clay.Clay_ElementDeclaration) void {
    clay_mod.openElement(decl);
}

pub fn close() void {
    clay_mod.closeElement();
}

pub fn text(s: []const u8, font: u16, size: u16, color: Color) void {
    clay_mod.text(s, .{ .textColor = color, .fontId = font, .fontSize = size, .wrapMode = clay.CLAY_TEXT_WRAP_NONE });
}

/// Text that wraps inside its parent's width.
pub fn paragraph(s: []const u8, font: u16, size: u16, color: Color) void {
    clay_mod.text(s, .{ .textColor = color, .fontId = font, .fontSize = size, .lineHeight = size + 5, .wrapMode = clay.CLAY_TEXT_WRAP_WORDS });
}

pub fn label(s: []const u8, color: Color) void {
    text(s, FONT_UI, 13, color);
}

pub fn mono(s: []const u8, color: Color) void {
    text(s, FONT_MONO, 12, color);
}

pub fn spacer() void {
    open(.{ .layout = .{ .sizing = .{ .width = grow(), .height = fixed(1) } } });
    close();
}

pub fn gapW(w: f32) void {
    open(.{ .layout = .{ .sizing = .{ .width = fixed(w), .height = fixed(1) } } });
    close();
}

pub fn gapH(h: f32) void {
    open(.{ .layout = .{ .sizing = .{ .width = fixed(1), .height = fixed(h) } } });
    close();
}

/// A one pixel horizontal rule across the parent.
pub fn hrule(color: Color) void {
    open(.{ .layout = .{ .sizing = .{ .width = grow(), .height = fixed(1) } }, .backgroundColor = color });
    close();
}

pub fn row(gap: u16) clay.Clay_LayoutConfig {
    return .{
        .sizing = .{ .width = grow(), .height = fit() },
        .childGap = gap,
        .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
        .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
    };
}

/// Floating placement relative to the parent's top-left corner.
pub fn floatAt(x: f32, y: f32, z: i16) clay.Clay_FloatingElementConfig {
    return .{
        .offset = .{ .x = x, .y = y },
        .zIndex = z,
        .attachPoints = .{ .element = clay.CLAY_ATTACH_POINT_LEFT_TOP, .parent = clay.CLAY_ATTACH_POINT_LEFT_TOP },
        .pointerCaptureMode = clay.CLAY_POINTER_CAPTURE_MODE_PASSTHROUGH,
        .attachTo = clay.CLAY_ATTACH_TO_PARENT,
    };
}

/// Floating placement relative to the window's top-left corner.
pub fn floatRoot(x: f32, y: f32, z: i16) clay.Clay_FloatingElementConfig {
    var f = floatAt(x, y, z);
    f.attachTo = clay.CLAY_ATTACH_TO_ROOT;
    return f;
}

/// A keyframe diamond, built from one bar per row because the renderer has no rotation.
/// `size` should be odd. A hollow diamond is a filled one with a smaller hole in `hole`.
pub fn diamond(size: u16, color: Color, hole: ?Color) void {
    const n: usize = size;
    open(.{ .layout = .{
        .sizing = .{ .width = fixed(@floatFromInt(size)), .height = fixed(@floatFromInt(size)) },
        .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
        .childAlignment = .{ .x = clay.CLAY_ALIGN_X_CENTER, .y = clay.CLAY_ALIGN_Y_TOP },
    } });
    const mid = n / 2;
    for (0..n) |r| {
        const dist = if (r <= mid) mid - r else r - mid;
        const w: f32 = @floatFromInt(n - 2 * dist);
        if (hole) |hc| {
            // Outline: a coloured bar with the middle cut out, except at the tips.
            const inner: f32 = w - 4.0;
            open(.{
                .layout = .{
                    .sizing = .{ .width = fixed(w), .height = fixed(1) },
                    .childAlignment = .{ .x = clay.CLAY_ALIGN_X_CENTER, .y = clay.CLAY_ALIGN_Y_CENTER },
                },
                .backgroundColor = color,
            });
            if (inner > 0.0 and dist + 2 <= mid) {
                open(.{ .layout = .{ .sizing = .{ .width = fixed(inner), .height = fixed(1) } }, .backgroundColor = hc });
                close();
            }
            close();
        } else {
            open(.{ .layout = .{ .sizing = .{ .width = fixed(w), .height = fixed(1) } }, .backgroundColor = color });
            close();
        }
    }
    close();
}

pub const Dir = enum { left, right, down, up };

/// A small solid triangle, used for play, step and disclosure arrows.
pub fn triangle(dir: Dir, size: u16, color: Color) void {
    const n: usize = size;
    switch (dir) {
        .left, .right => {
            // `size` rows tall, about half as wide.
            const half = n / 2;
            open(.{ .layout = .{
                .sizing = .{ .width = fixed(@floatFromInt(half + 1)), .height = fixed(@floatFromInt(size)) },
                .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
                .childAlignment = .{ .x = if (dir == .right) clay.CLAY_ALIGN_X_LEFT else clay.CLAY_ALIGN_X_RIGHT, .y = clay.CLAY_ALIGN_Y_TOP },
            } });
            for (0..n) |r| {
                const dist = if (r <= half) half - r else r - half;
                const w: f32 = @floatFromInt(half + 1 - dist);
                open(.{ .layout = .{ .sizing = .{ .width = fixed(w), .height = fixed(1) } }, .backgroundColor = color });
                close();
            }
            close();
        },
        .down, .up => {
            const rows = n / 2 + 1;
            open(.{ .layout = .{
                .sizing = .{ .width = fixed(@floatFromInt(size)), .height = fixed(@floatFromInt(rows)) },
                .layoutDirection = clay.CLAY_TOP_TO_BOTTOM,
                .childAlignment = .{ .x = clay.CLAY_ALIGN_X_CENTER, .y = clay.CLAY_ALIGN_Y_TOP },
            } });
            for (0..rows) |r| {
                const k = if (dir == .down) r else rows - 1 - r;
                const w: f32 = @floatFromInt(n - 2 * k);
                open(.{ .layout = .{ .sizing = .{ .width = fixed(@max(1.0, w)), .height = fixed(1) } }, .backgroundColor = color });
                close();
            }
            close();
        },
    }
}

pub const ButtonStyle = enum {
    /// Quiet outlined button.
    plain,
    /// No outline until hovered; for toolbars.
    ghost,
    /// The one white button on screen.
    primary,
    /// A destructive action.
    danger,
};

pub const ButtonOpts = struct {
    style: ButtonStyle = .plain,
    active: bool = false,
    disabled: bool = false,
    height: f32 = 24,
    pad_x: u16 = 9,
    font: u16 = FONT_UI,
    size: u16 = 13,
    /// Text for assistive readers and the headless driver when it differs from the label.
    sem_label: ?[]const u8 = null,
    /// A dim keyboard hint shown after the label.
    hint: ?[]const u8 = null,
};

/// A text button. `name` is its stable id, also used by the headless driver.
pub fn button(ui: *Ui, name: []const u8, caption: []const u8, action: Action, o: ButtonOpts) clay.Clay_ElementId {
    const eid = clay_mod.id(name);
    const hot = !o.disabled and ui.hovered(eid);
    const bg: Color = switch (o.style) {
        .primary => if (o.disabled) col.control else if (hot) rgb(255, 255, 255) else col.white,
        .danger => if (hot) rgb(52, 26, 31) else col.transparent,
        .plain => if (o.active) col.active else if (hot) col.hover else col.transparent,
        .ghost => if (o.active) col.active else if (hot) col.hover else col.transparent,
    };
    const fg: Color = switch (o.style) {
        .primary => if (o.disabled) col.faint else col.ground,
        .danger => col.negative,
        .plain, .ghost => if (o.disabled) rgb(96, 96, 102) else if (o.active) col.text else col.ink2,
    };
    const border_col: Color = switch (o.style) {
        .plain => col.control,
        .danger => rgb(92, 44, 54),
        .ghost, .primary => col.transparent,
    };
    open(.{
        .id = eid,
        .layout = .{
            .sizing = .{ .width = fit(), .height = fixed(o.height) },
            .padding = .{ .left = o.pad_x, .right = o.pad_x, .top = 0, .bottom = 0 },
            .childGap = 6,
            .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
            .childAlignment = .{ .x = clay.CLAY_ALIGN_X_CENTER, .y = clay.CLAY_ALIGN_Y_CENTER },
        },
        .backgroundColor = bg,
        .cornerRadius = clay_mod.cornerRadius(5),
        .border = .{ .color = border_col, .width = clay_mod.borderAll(if (border_col.a > 0) 1 else 0) },
    });
    text(caption, if (o.style == .primary) FONT_BOLD else o.font, o.size, fg);
    if (o.hint) |h| text(h, FONT_MONO, 11, if (o.style == .primary) rgb(84, 84, 90) else col.faint);
    close();

    if (!o.disabled) ui.hit(eid, action);
    ui.sem.annotate(eid, .{
        .id = name,
        .role = .button,
        .label = o.sem_label orelse caption,
        .value = if (o.active) "active" else "idle",
        .disabled = o.disabled,
        .actions = .{ .click = !o.disabled },
    });
    return eid;
}

/// A bar chart of `peaks` (0..1) filling the parent, used for every waveform.
pub fn waveform(peaks: []const f32, height: f32, color: Color) void {
    open(.{ .layout = .{
        .sizing = .{ .width = grow(), .height = fixed(height) },
        .childGap = 1,
        .layoutDirection = clay.CLAY_LEFT_TO_RIGHT,
        .childAlignment = .{ .x = clay.CLAY_ALIGN_X_LEFT, .y = clay.CLAY_ALIGN_Y_CENTER },
    } });
    for (peaks) |p| {
        const h = @max(1.0, @round(std.math.clamp(p, 0.0, 1.0) * (height - 2.0)));
        open(.{
            .layout = .{ .sizing = .{ .width = grow(), .height = fixed(h) } },
            .backgroundColor = color,
            .cornerRadius = clay_mod.cornerRadius(1),
        });
        close();
    }
    close();
}

/// Parses a stem's "#rrggbb" colour.
pub fn parseHex(hex_opt: ?[]const u8) ?Color {
    const hex = hex_opt orelse return null;
    if (hex.len != 7 or hex[0] != '#') return null;
    const r = std.fmt.parseInt(u8, hex[1..3], 16) catch return null;
    const g = std.fmt.parseInt(u8, hex[3..5], 16) catch return null;
    const b = std.fmt.parseInt(u8, hex[5..7], 16) catch return null;
    return rgb(@floatFromInt(r), @floatFromInt(g), @floatFromInt(b));
}
