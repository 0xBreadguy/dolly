//! Shared drawing helpers for the studio: palette, typography, single-element CustomPass
//! vector shapes/graphs, buttons, and SemanticTree-backed action mapping.
//!
//! Visual direction: neutral dark grey with no colour cast (so the interface never tints how the
//! picture reads), one warm accent that means "this changes over time" and nothing else, and one
//! white button for the main action.
const std = @import("std");
const kiln = @import("kiln");
pub const clay_mod = kiln.layout.clay;
pub const clay = clay_mod.c;
pub const custom = kiln.layout.custom;
pub const semantics = kiln.layout.semantics;
const stage_mod = @import("../project/stage.zig");
const pipe_mod = @import("../renderer/pipeline.zig");
const params_mod = @import("params.zig");
const passes_mod = @import("passes.zig");

pub const Color = clay.Clay_Color;

fn rgb(r: f32, g: f32, b: f32) Color {
    return .{ .r = r, .g = g, .b = b, .a = 255 };
}

pub fn alpha(c: Color, a: f32) Color {
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = a };
}

pub fn colorF32(c: Color) [4]f32 {
    return .{ c.r / 255.0, c.g / 255.0, c.b / 255.0, c.a / 255.0 };
}

pub fn colorU8(c: Color) [4]u8 {
    return .{
        @intFromFloat(std.math.clamp(@round(c.r), 0.0, 255.0)),
        @intFromFloat(std.math.clamp(@round(c.g), 0.0, 255.0)),
        @intFromFloat(std.math.clamp(@round(c.b), 0.0, 255.0)),
        @intFromFloat(std.math.clamp(@round(c.a), 0.0, 255.0)),
    };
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
    /// Selection highlight inside TextEdit numeric inputs.
    pub const sel_bg = Color{ .r = 233, .g = 180, .b = 76, .a = 96 };
    /// Default stem colours, used when a stem does not name its own.
    pub const stems = [_]Color{ rgb(200, 208, 220), rgb(224, 122, 61), rgb(126, 163, 150), rgb(154, 154, 166) };
};

pub const FONT_UI: u16 = 0;
pub const FONT_BOLD: u16 = 1;
pub const FONT_MONO: u16 = 2;

// ---------------------------------------------------------------------------
// Actions & semantic ID mapping (single truth via Kiln SemanticTree v1)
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

/// What an interaction with a semantic control does.
pub const Action = union(enum) {
    none,
    /// Swallows the click so it does not fall through to whatever is underneath.
    block,
    set_view: pipe_mod.RenderMode,
    loupe_toggle,
    agent_policy_toggle,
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

/// Maps any Studio semantic node ID back to its `Action` with zero allocations.
/// Both human clicks (`SemanticTree.hitTest`) and agent `act` share this single table.
pub fn actionFromSemId(id: []const u8) Action {
    if (id.len == 0) return .none;

    // Top bar
    if (std.mem.eql(u8, id, "mode.film")) return .{ .set_view = .film };
    if (std.mem.eql(u8, id, "mode.stage")) return .{ .set_view = .stage };
    if (std.mem.eql(u8, id, "mode.passes")) return .{ .set_view = .passes };
    if (std.mem.eql(u8, id, "view.loupe")) return .loupe_toggle;
    if (std.mem.eql(u8, id, "agent.policy")) return .agent_policy_toggle;
    if (std.mem.eql(u8, id, "history.undo")) return .undo;
    if (std.mem.eql(u8, id, "history.redo")) return .redo;
    if (std.mem.eql(u8, id, "export.button")) return .export_toggle;

    // Transport
    if (std.mem.eql(u8, id, "transport.start")) return .to_start;
    if (std.mem.eql(u8, id, "transport.back")) return .{ .step = -1 };
    if (std.mem.eql(u8, id, "transport.play")) return .play_toggle;
    if (std.mem.eql(u8, id, "transport.forward")) return .{ .step = 1 };
    if (std.mem.eql(u8, id, "transport.mute")) return .mute_toggle;
    if (std.mem.eql(u8, id, "transport.loop")) return .loop_toggle;

    // Timeline controls & lanes
    if (std.mem.eql(u8, id, "timeline.camera")) return .camera_toggle;
    if (std.mem.eql(u8, id, "camera.presets")) return .presets_toggle;
    if (std.mem.eql(u8, id, "camera.add_key")) return .add_key;
    if (std.mem.eql(u8, id, "timeline.audio")) return .audio_toggle;
    if (std.mem.eql(u8, id, "audio.add_score")) return .add_score;

    if (std.mem.startsWith(u8, id, "timeline.key.")) {
        const idx = std.fmt.parseUnsigned(usize, id["timeline.key.".len..], 10) catch return .none;
        return .{ .select_key = idx };
    }
    if (std.mem.startsWith(u8, id, "sound.stem.")) {
        const rest = id["sound.stem.".len..];
        if (std.fmt.parseUnsigned(usize, rest, 10)) |idx| return .{ .stem_select = idx } else |_| {}
    }
    if (std.mem.startsWith(u8, id, "stem.mute.")) {
        const idx = std.fmt.parseUnsigned(usize, id["stem.mute.".len..], 10) catch return .none;
        return .{ .stem_mute = idx };
    }
    if (std.mem.startsWith(u8, id, "stem.solo.")) {
        const idx = std.fmt.parseUnsigned(usize, id["stem.solo.".len..], 10) catch return .none;
        return .{ .stem_solo = idx };
    }
    if (std.mem.eql(u8, id, "timeline.ruler") or
        std.mem.eql(u8, id, "timeline.screens") or
        std.mem.startsWith(u8, id, "timeline.screen.") or
        std.mem.eql(u8, id, "timeline.camera.lane") or
        std.mem.startsWith(u8, id, "timeline.curve.") or
        std.mem.eql(u8, id, "timeline.audio.lane") or
        std.mem.eql(u8, id, "timeline.stem.ride") or
        std.mem.eql(u8, id, "timeline.stem.legacy") or
        std.mem.eql(u8, id, "timeline.audio.room") or
        std.mem.eql(u8, id, "timeline.audio.mix"))
    {
        return .scrub;
    }

    // Inspector sections & discrete buttons
    if (std.mem.eql(u8, id, "section.lens")) return .{ .section_toggle = .lens };
    if (std.mem.eql(u8, id, "section.surface")) return .{ .section_toggle = .surface };
    if (std.mem.eql(u8, id, "section.film")) return .{ .section_toggle = .film };
    if (std.mem.eql(u8, id, "surface.pixels.rgb")) return .{ .subpixel = 0 };
    if (std.mem.eql(u8, id, "surface.pixels.oled")) return .{ .subpixel = 1 };
    if (std.mem.eql(u8, id, "surface.pixels.none")) return .{ .subpixel = 2 };
    if (std.mem.eql(u8, id, "key.easing")) return .easing_menu_toggle;
    if (std.mem.eql(u8, id, "key.duplicate")) return .key_duplicate;
    if (std.mem.eql(u8, id, "key.delete")) return .key_delete;
    if (std.mem.eql(u8, id, "sound.ride")) return .ride_toggle;

    // Overlays & menus
    if (std.mem.eql(u8, id, "presets.menu") or
        std.mem.eql(u8, id, "easing.menu") or
        std.mem.eql(u8, id, "export.panel") or
        std.mem.eql(u8, id, "notice"))
    {
        return .block;
    }
    if (std.mem.startsWith(u8, id, "preset.")) {
        const kind = stage_mod.PresetKind.fromString(id["preset.".len..]) catch return .none;
        return .{ .preset_apply = kind };
    }
    if (std.mem.startsWith(u8, id, "easing.")) {
        const kind = stage_mod.EasingKind.fromString(id["easing.".len..]) catch return .none;
        return .{ .easing_pick = kind };
    }
    if (std.mem.eql(u8, id, "export.close") or std.mem.eql(u8, id, "export.hide")) return .export_toggle;
    if (std.mem.eql(u8, id, "export.render") or std.mem.eql(u8, id, "export.retry")) return .export_start;
    if (std.mem.eql(u8, id, "export.cancel")) return .export_cancel;
    if (std.mem.eql(u8, id, "export.done") or std.mem.eql(u8, id, "export.dismiss")) return .export_close;
    if (std.mem.eql(u8, id, "export.reveal")) return .export_reveal;
    if (std.mem.eql(u8, id, "notice.undo")) return .notice_undo;
    if (std.mem.eql(u8, id, "notice.dismiss")) return .notice_dismiss;

    // Inspector parameter sub-controls (paired with slider / number / reset / keyframe cluster)
    if (std.mem.startsWith(u8, id, "num.")) {
        if (params_mod.fromSemId(id["num.".len..])) |p| return .{ .number = p };
        return .none;
    }
    if (std.mem.startsWith(u8, id, "reset.")) {
        if (params_mod.fromSemId(id["reset.".len..])) |p| return .{ .reset = p };
        return .none;
    }
    if (std.mem.startsWith(u8, id, "keyframe.")) {
        if (params_mod.fromSemId(id["keyframe.".len..])) |p| return .{ .anim_key = p };
        return .none;
    }
    if (std.mem.startsWith(u8, id, "kp.")) return .{ .key_jump = -1 };
    if (std.mem.startsWith(u8, id, "kn.")) return .{ .key_jump = 1 };

    // Primary parameter semantic IDs: sliders for look/stem, number inputs for key.* fields.
    if (params_mod.fromSemId(id)) |p| {
        return switch (p) {
            .look, .stem => .{ .slider = p },
            .key_time, .key_pos, .key_target, .key_roll, .key_focus_u, .key_focus_v => .{ .number = p },
        };
    }

    return .none;
}

pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    pub fn fromBounds(b: semantics.Bounds) Rect {
        return .{ .x = b.x, .y = b.y, .w = b.w, .h = b.h };
    }

    pub fn contains(self: Rect, px: f32, py: f32) bool {
        return px >= self.x and px <= self.x + self.w and py >= self.y and py <= self.y + self.h;
    }

    pub fn fracX(self: Rect, px: f32) f32 {
        if (self.w <= 0.0) return 0.0;
        return std.math.clamp((px - self.x) / self.w, 0.0, 1.0);
    }
};

/// One frame's drawing context (no HitList: every interactive element annotates `sem`).
pub const Ui = struct {
    layout: *clay_mod.LayoutContext,
    sem: *semantics.SemanticTree,
    passes: *passes_mod.StudioPasses,
    focused_id: ?[]const u8 = null,
    focus_visible: bool = false,

    pub fn hovered(self: *Ui, id: clay.Clay_ElementId) bool {
        return self.layout.pointerOver(id);
    }

    pub fn isFocused(self: *const Ui, sem_id: []const u8) bool {
        const fid = self.focused_id orelse return false;
        return std.mem.eql(u8, fid, sem_id);
    }

    pub fn showFocusRing(self: *const Ui, sem_id: []const u8) bool {
        return self.focus_visible and self.isFocused(sem_id);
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

/// Single-element HiDPI-antialiased keyframe diamond rendered via `GlyphPass`.
pub fn diamond(ui: *Ui, size: u16, color: Color, hollow: bool) void {
    diamondFloat(ui, size, color, hollow, null);
}

/// Single-element floating (or inline) diamond rendered via `GlyphPass`.
pub fn diamondFloat(ui: *Ui, size: u16, color: Color, hollow: bool, floating: ?clay.Clay_FloatingElementConfig) void {
    const payload = ui.layout.allocCustom(passes_mod.GlyphPayload{
        .kind = if (hollow) .diamond_hollow else .diamond_filled,
        .color = colorF32(color),
        .stroke_px = 1.6,
    });
    const elem = ui.layout.allocCustom(custom.CustomElement.customPass(&ui.passes.glyph_pass, payload));
    const sz: f32 = @floatFromInt(size);
    var decl: clay.Clay_ElementDeclaration = .{
        .layout = .{ .sizing = .{ .width = fixed(sz), .height = fixed(sz) } },
        .custom = .{ .customData = elem },
    };
    if (floating) |fl| decl.floating = fl;
    open(decl);
    close();
}

pub const Dir = enum { left, right, down, up };

/// Single-element HiDPI-antialiased triangle rendered via `GlyphPass`.
pub fn triangle(ui: *Ui, dir: Dir, size: u16, color: Color) void {
    triangleFloat(ui, dir, size, color, null);
}

/// Single-element floating (or inline) triangle rendered via `GlyphPass`.
pub fn triangleFloat(ui: *Ui, dir: Dir, size: u16, color: Color, floating: ?clay.Clay_FloatingElementConfig) void {
    const n: f32 = @floatFromInt(size);
    const w: f32 = switch (dir) {
        .left, .right => @floor(n * 0.5) + 1.0,
        .down, .up => n,
    };
    const h: f32 = switch (dir) {
        .left, .right => n,
        .down, .up => @floor(n * 0.5) + 1.0,
    };
    const kind: passes_mod.GlyphKind = switch (dir) {
        .right => .tri_right,
        .left => .tri_left,
        .down => .tri_down,
        .up => .tri_up,
    };
    const payload = ui.layout.allocCustom(passes_mod.GlyphPayload{
        .kind = kind,
        .color = colorF32(color),
    });
    const elem = ui.layout.allocCustom(custom.CustomElement.customPass(&ui.passes.glyph_pass, payload));
    var decl: clay.Clay_ElementDeclaration = .{
        .layout = .{ .sizing = .{ .width = fixed(w), .height = fixed(h) } },
        .custom = .{ .customData = elem },
    };
    if (floating) |fl| decl.floating = fl;
    open(decl);
    close();
}

/// Single-element instanced audio waveform rendered via `GraphPass`.
pub fn waveform(ui: *Ui, peaks: []const f32, height: f32, color: Color) void {
    const graph_row = ui.passes.allocGraphRow(peaks);
    const payload = ui.layout.allocCustom(passes_mod.GraphPayload{
        .row = graph_row,
        .mode = .waveform,
        .color = colorF32(color),
    });
    const elem = ui.layout.allocCustom(custom.CustomElement.customPass(&ui.passes.graph_pass, payload));
    open(.{
        .layout = .{ .sizing = .{ .width = grow(), .height = fixed(height) } },
        .custom = .{ .customData = elem },
    });
    close();
}

/// Single-element instanced anti-aliased area curve rendered via `GraphPass`.
pub fn areaChart(ui: *Ui, values: []const f32, span: f32, height: f32, color: Color) void {
    const graph_row = ui.passes.allocGraphRow(values);
    const payload = ui.layout.allocCustom(passes_mod.GraphPayload{
        .row = graph_row,
        .mode = .area_curve,
        .color = colorF32(color),
    });
    const elem = ui.layout.allocCustom(custom.CustomElement.customPass(&ui.passes.graph_pass, payload));
    open(.{
        .layout = .{ .sizing = .{ .width = fixed(span), .height = fixed(height) } },
        .custom = .{ .customData = elem },
    });
    close();
}

/// Single-element SDF fill-fraction bar suitable for O(1) `patchRectFillFraction()` + `replayPatched()`.
pub fn meterBar(ui: *Ui, eid: clay.Clay_ElementId, width: f32, height: f32, radius: f32, frac: f32, track_color: Color, fill_color: Color) void {
    const tc = colorF32(track_color);
    const elem = ui.layout.allocCustom(custom.CustomElement.sdfRect(.{
        .fill_top = tc,
        .fill_bottom = tc,
        .corner_radii = .{ radius, radius, radius, radius },
        .fill_fraction = std.math.clamp(frac, 0.0, 1.0),
        .fill_accent = colorF32(fill_color),
    }));
    open(.{
        .id = eid,
        .layout = .{ .sizing = .{ .width = fixed(width), .height = fixed(height) } },
        .custom = .{ .customData = elem },
    });
    close();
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
    role: semantics.Role = .button,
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

/// A text button. `name` is its stable Clay + SemanticTree ID.
pub fn button(ui: *Ui, name: []const u8, caption: []const u8, o: ButtonOpts) clay.Clay_ElementId {
    const eid = clay_mod.id(name);
    const focused = !o.disabled and ui.isFocused(name);
    const ring = !o.disabled and ui.showFocusRing(name);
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
    const border_col: Color = if (ring)
        col.white
    else switch (o.style) {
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

    ui.sem.annotate(eid, .{
        .id = name,
        .role = o.role,
        .label = o.sem_label orelse caption,
        .value = if (o.active) "active" else "idle",
        .focused = focused,
        .disabled = o.disabled,
        .actions = .{ .click = !o.disabled, .focus = !o.disabled },
    });
    return eid;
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
