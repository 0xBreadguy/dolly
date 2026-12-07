//! The numbers the studio lets you change: what each is called, its range, how it reads on
//! screen, and how a value typed or dragged in the interface reaches the stage.
const std = @import("std");
const stage_mod = @import("../project/stage.zig");
const edit_mod = @import("../project/edit.zig");
const watcher_mod = @import("../project/watcher.zig");
const ui_mod = @import("ui.zig");

pub const Param = ui_mod.Param;
pub const LookId = ui_mod.LookId;
pub const StemParam = ui_mod.StemParam;

pub const Unit = enum {
    mm,
    fstop,
    metres,
    px,
    /// Stored 0..1, shown as a whole percentage.
    percent,
    /// Stored 0..1, shown as a percentage with one decimal (film grain is tiny).
    percent1,
    times,
    plain,
    ev,
    db,
    hz,
    lufs,
    dbtp,
    seconds,
    pan,
    degrees,
    coord,

    /// What the stored value is multiplied by for display and typing.
    pub fn scale(self: Unit) f32 {
        return switch (self) {
            .percent, .percent1 => 100.0,
            else => 1.0,
        };
    }

    pub fn suffix(self: Unit) []const u8 {
        return switch (self) {
            .mm => "mm",
            .fstop => "",
            .metres => "m",
            .px => "px",
            .percent, .percent1 => "%",
            .times => "\u{00D7}",
            .plain, .coord, .pan => "",
            .ev => "EV",
            .db => "dB",
            .hz => "Hz",
            .lufs => "LUFS",
            .dbtp => "dBTP",
            .seconds => "s",
            .degrees => "\u{00B0}",
        };
    }
};

pub const Spec = struct {
    label: []const u8,
    sem_id: []const u8,
    unit: Unit,
    min: f32,
    max: f32,
    default: f32,
    /// Sliders for ranges that span octaves (aperture, filter frequencies) move in equal ratios.
    log: bool = false,
    /// Set for settings a keyframe can carry, which is what lets them change over time.
    anim: ?edit_mod.AnimField = null,
};

const LOOK_SPECS = [_]Spec{
    .{ .label = "Focal length", .sem_id = "lens.focal_length", .unit = .mm, .min = 24.0, .max = 150.0, .default = 85.0 },
    .{ .label = "Aperture", .sem_id = "lens.aperture", .unit = .fstop, .min = 1.0, .max = 16.0, .default = 1.8, .log = true, .anim = .aperture },
    .{ .label = "Focus distance", .sem_id = "lens.focus_dist", .unit = .metres, .min = 0.20, .max = 5.0, .default = 0.72, .anim = .focus },
    .{ .label = "Blur limit", .sem_id = "lens.max_coc", .unit = .px, .min = 0.0, .max = 72.0, .default = 46.0 },
    .{ .label = "Pixel grid strength", .sem_id = "surface.subpixel_strength", .unit = .percent, .min = 0.0, .max = 1.0, .default = 0.90 },
    .{ .label = "Pixel grid peak", .sem_id = "surface.subpixel_peak", .unit = .times, .min = 1.05, .max = 3.5, .default = 1.28 },
    .{ .label = "Glass sheen", .sem_id = "surface.glass_reflectivity", .unit = .percent, .min = 0.0, .max = 0.8, .default = 0.24 },
    .{ .label = "Light pool", .sem_id = "surface.light_pool_intensity", .unit = .plain, .min = 0.0, .max = 1.8, .default = 0.50, .anim = .light_pool },
    .{ .label = "Bloom", .sem_id = "film.bloom_intensity", .unit = .plain, .min = 0.0, .max = 0.8, .default = 0.20 },
    .{ .label = "Exposure", .sem_id = "film.exposure_ev", .unit = .ev, .min = -2.0, .max = 2.0, .default = 0.05, .anim = .exposure },
    .{ .label = "Vignette", .sem_id = "film.vignette", .unit = .percent, .min = 0.0, .max = 0.8, .default = 0.28 },
    .{ .label = "Film grain", .sem_id = "film.grain_amount", .unit = .percent1, .min = 0.0, .max = 0.12, .default = 0.022 },
};

const STEM_SPECS = [_]Spec{
    .{ .label = "Low cut", .sem_id = "sound.stem.highpass", .unit = .hz, .min = 20.0, .max = 4000.0, .default = 20.0, .log = true },
    .{ .label = "High cut", .sem_id = "sound.stem.lowpass", .unit = .hz, .min = 60.0, .max = 16000.0, .default = 16000.0, .log = true },
    .{ .label = "Room send", .sem_id = "sound.stem.send", .unit = .percent, .min = 0.0, .max = 1.0, .default = 0.0 },
    .{ .label = "Pan", .sem_id = "sound.stem.pan", .unit = .pan, .min = -1.0, .max = 1.0, .default = 0.0 },
    .{ .label = "Gain", .sem_id = "sound.stem.gain", .unit = .db, .min = -36.0, .max = 6.0, .default = 0.0 },
    .{ .label = "Target loudness", .sem_id = "sound.master.lufs", .unit = .lufs, .min = -24.0, .max = -10.0, .default = -16.0 },
    .{ .label = "Ceiling", .sem_id = "sound.master.ceiling", .unit = .dbtp, .min = -3.0, .max = -0.3, .default = -1.5 },
    .{ .label = "Fade out", .sem_id = "sound.master.fade", .unit = .seconds, .min = 0.0, .max = 2.0, .default = 0.0 },
};

const KEY_TIME = Spec{ .label = "Time", .sem_id = "key.time", .unit = .seconds, .min = 0.0, .max = 600.0, .default = 0.0 };
const KEY_POS = [_]Spec{
    .{ .label = "Camera x", .sem_id = "key.camera.x", .unit = .coord, .min = -6.0, .max = 6.0, .default = 0.0 },
    .{ .label = "Camera y", .sem_id = "key.camera.y", .unit = .coord, .min = -6.0, .max = 6.0, .default = 0.0 },
    .{ .label = "Camera z", .sem_id = "key.camera.z", .unit = .coord, .min = 0.05, .max = 12.0, .default = 1.0 },
};
const KEY_TARGET = [_]Spec{
    .{ .label = "Looks at x", .sem_id = "key.target.x", .unit = .coord, .min = -6.0, .max = 6.0, .default = 0.0 },
    .{ .label = "Looks at y", .sem_id = "key.target.y", .unit = .coord, .min = -6.0, .max = 6.0, .default = 0.0 },
    .{ .label = "Looks at z", .sem_id = "key.target.z", .unit = .coord, .min = -6.0, .max = 6.0, .default = 0.0 },
};
const KEY_ROLL = Spec{ .label = "Roll", .sem_id = "key.roll", .unit = .degrees, .min = -45.0, .max = 45.0, .default = 0.0 };
const KEY_FOCUS_U = Spec{ .label = "Focus point across", .sem_id = "key.focus.u", .unit = .percent, .min = 0.0, .max = 1.0, .default = 0.5 };
const KEY_FOCUS_V = Spec{ .label = "Focus point down", .sem_id = "key.focus.v", .unit = .percent, .min = 0.0, .max = 1.0, .default = 0.5 };

pub fn spec(p: Param) Spec {
    return switch (p) {
        .look => |id| LOOK_SPECS[@backingInt(id)],
        .stem => |id| STEM_SPECS[@backingInt(id)],
        .key_time => KEY_TIME,
        .key_pos => |axis| KEY_POS[@min(axis, 2)],
        .key_target => |axis| KEY_TARGET[@min(axis, 2)],
        .key_roll => KEY_ROLL,
        .key_focus_u => KEY_FOCUS_U,
        .key_focus_v => KEY_FOCUS_V,
    };
}

/// Resolves a semantic node ID (`spec(p).sem_id`) back to its `Param`, if any.
pub fn fromSemId(sem_id: []const u8) ?Param {
    for (LOOK_SPECS, 0..) |sp, i| {
        if (std.mem.eql(u8, sp.sem_id, sem_id)) return .{ .look = @fromBackingInt(@as(@typeInfo(LookId).@"enum".tag_type, @intCast(i))) };
    }
    for (STEM_SPECS, 0..) |sp, i| {
        if (std.mem.eql(u8, sp.sem_id, sem_id)) return .{ .stem = @fromBackingInt(@as(@typeInfo(StemParam).@"enum".tag_type, @intCast(i))) };
    }
    if (std.mem.eql(u8, KEY_TIME.sem_id, sem_id)) return .key_time;
    for (KEY_POS, 0..) |sp, i| {
        if (std.mem.eql(u8, sp.sem_id, sem_id)) return .{ .key_pos = @intCast(i) };
    }
    for (KEY_TARGET, 0..) |sp, i| {
        if (std.mem.eql(u8, sp.sem_id, sem_id)) return .{ .key_target = @intCast(i) };
    }
    if (std.mem.eql(u8, KEY_ROLL.sem_id, sem_id)) return .key_roll;
    if (std.mem.eql(u8, KEY_FOCUS_U.sem_id, sem_id)) return .key_focus_u;
    if (std.mem.eql(u8, KEY_FOCUS_V.sem_id, sem_id)) return .key_focus_v;
    return null;
}

pub fn toFrac(s: Spec, val: f32) f32 {
    if (s.log) {
        const lo = @log2(@max(1e-3, s.min));
        const hi = @log2(@max(s.min * 1.001, s.max));
        return std.math.clamp((@log2(@max(1e-3, val)) - lo) / @max(1e-5, hi - lo), 0.0, 1.0);
    }
    return std.math.clamp((val - s.min) / @max(1e-5, s.max - s.min), 0.0, 1.0);
}

pub fn fromFrac(s: Spec, frac_in: f32) f32 {
    const f = std.math.clamp(frac_in, 0.0, 1.0);
    if (s.log) {
        const lo = @log2(@max(1e-3, s.min));
        const hi = @log2(@max(s.min * 1.001, s.max));
        return std.math.pow(f32, 2.0, lo + (hi - lo) * f);
    }
    return s.min + (s.max - s.min) * f;
}

/// How far a value moves per pixel when its number is dragged sideways.
pub fn dragStep(s: Spec) f32 {
    return switch (s.unit) {
        .coord => 0.004,
        .degrees => 0.1,
        .seconds => 1.0 / 120.0,
        else => (s.max - s.min) / 360.0,
    };
}

/// The number as shown, without its unit ("2.18", "f/2.4", "90").
pub fn formatValue(buf: []u8, s: Spec, val: f32) []const u8 {
    const shown = val * s.unit.scale();
    return switch (s.unit) {
        .mm, .px, .percent, .hz => std.fmt.bufPrint(buf, "{d}", .{@as(i32, @intFromFloat(@round(shown)))}),
        .fstop => std.fmt.bufPrint(buf, "f/{d:.1}", .{shown}),
        .percent1, .db, .lufs, .dbtp, .degrees => std.fmt.bufPrint(buf, "{d:.1}", .{shown}),
        .ev => if (shown >= 0.0) std.fmt.bufPrint(buf, "+{d:.2}", .{shown}) else std.fmt.bufPrint(buf, "{d:.2}", .{shown}),
        .pan => blk: {
            const pct: i32 = @intFromFloat(@round(@abs(shown) * 100.0));
            if (pct == 0) break :blk std.fmt.bufPrint(buf, "Center", .{});
            break :blk if (shown < 0.0) std.fmt.bufPrint(buf, "L {d}", .{pct}) else std.fmt.bufPrint(buf, "R {d}", .{pct});
        },
        .seconds => std.fmt.bufPrint(buf, "{d:.3}", .{shown}),
        .metres, .times, .plain, .coord => std.fmt.bufPrint(buf, "{d:.2}", .{shown}),
    } catch "";
}

/// The text a number field starts with when you click it to type: digits only, no unit.
pub fn formatForEdit(buf: []u8, s: Spec, val: f32) []const u8 {
    const shown = val * s.unit.scale();
    return switch (s.unit) {
        .mm, .px, .percent, .hz => std.fmt.bufPrint(buf, "{d}", .{@as(i32, @intFromFloat(@round(shown)))}),
        .fstop, .percent1, .db, .lufs, .dbtp, .degrees => std.fmt.bufPrint(buf, "{d:.1}", .{shown}),
        .seconds => std.fmt.bufPrint(buf, "{d:.3}", .{shown}),
        else => std.fmt.bufPrint(buf, "{d:.2}", .{shown}),
    } catch "";
}

/// Turns typed text back into a stored value, clamped to the setting's range.
/// Accepts a comma as the decimal mark and ignores a leading "f/".
pub fn parseTyped(s: Spec, typed: []const u8) ?f32 {
    var buf: [32]u8 = undefined;
    var n: usize = 0;
    for (typed) |ch| {
        if (n >= buf.len) break;
        switch (ch) {
            '0'...'9', '-', '.' => {
                buf[n] = ch;
                n += 1;
            },
            ',' => {
                buf[n] = '.';
                n += 1;
            },
            else => {},
        }
    }
    if (n == 0) return null;
    const shown = std.fmt.parseFloat(f32, buf[0..n]) catch return null;
    if (!std.math.isFinite(shown)) return null;
    return std.math.clamp(shown / s.unit.scale(), s.min, s.max);
}

// ---------------------------------------------------------------------------
// Stem edits
// ---------------------------------------------------------------------------

pub fn stemValue(s: *const stage_mod.Stage, stem_idx: usize, id: StemParam) f32 {
    const aud = s.audio orelse return STEM_SPECS[@backingInt(id)].default;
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
    // While the camera rides this setting, the slider is the top of the ride's range.
    if (activeRide(s, stem_idx, id)) |ri| return st.rides[ri].out[1];
    return switch (id) {
        .gain => st.gain_db,
        .pan => st.pan,
        .send => st.send,
        .lowpass => st.lowpass_hz orelse 16000.0,
        .highpass => st.highpass_hz orelse 20.0,
        else => 0.0,
    };
}

fn rideParamName(id: StemParam) ?[]const u8 {
    return switch (id) {
        .gain => "gain_db",
        .pan => "pan",
        .send => "send",
        .lowpass => "lowpass_hz",
        .highpass => "highpass_hz",
        else => null,
    };
}

/// Index of the enabled camera ride that drives `id` on this stem, if any.
pub fn activeRide(s: *const stage_mod.Stage, stem_idx: usize, id: StemParam) ?usize {
    const name = rideParamName(id) orelse return null;
    const aud = s.audio orelse return null;
    const stems = aud.stems orelse return null;
    if (stem_idx >= stems.len) return null;
    for (stems[stem_idx].rides, 0..) |r, ri| {
        if (r.enabled and std.mem.eql(u8, r.param, name)) return ri;
    }
    return null;
}

/// Swaps in an edited stem list and re-homes the stage so the temporary list can be freed.
fn commitStems(session: *watcher_mod.StageSession, next: []const stage_mod.AudioStem) !void {
    const prev = session.current.audio.?.stems;
    session.current.audio.?.stems = next;
    session.rebuild() catch |err| {
        session.current.audio.?.stems = prev;
        return err;
    };
    session.markDirty();
}

pub fn setStemValue(session: *watcher_mod.StageSession, stem_idx: usize, id: StemParam, val: f32) !void {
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
    const a = session.allocator;
    const copy = try a.dupe(stage_mod.AudioStem, orig);
    defer a.free(copy);

    // When the camera is riding this setting, the slider sets the top of the ride's range.
    if (activeRide(&session.current, stem_idx, id)) |ri| {
        const rides_copy = try a.dupe(stage_mod.AudioRide, copy[stem_idx].rides);
        defer a.free(rides_copy);
        rides_copy[ri].out[1] = @max(rides_copy[ri].out[0] + 1.0, val);
        copy[stem_idx].rides = rides_copy;
        try commitStems(session, copy);
        return;
    }

    switch (id) {
        .gain => copy[stem_idx].gain_db = val,
        .pan => copy[stem_idx].pan = val,
        .send => copy[stem_idx].send = val,
        .lowpass => copy[stem_idx].lowpass_hz = val,
        .highpass => copy[stem_idx].highpass_hz = val,
        else => {},
    }
    try commitStems(session, copy);
}

pub fn toggleStemMute(session: *watcher_mod.StageSession, stem_idx: usize) !void {
    if (session.current.audio == null) return;
    const orig = session.current.audio.?.stems orelse return;
    if (stem_idx >= orig.len) return;
    const a = session.allocator;
    const copy = try a.dupe(stage_mod.AudioStem, orig);
    defer a.free(copy);
    copy[stem_idx].mute = !copy[stem_idx].mute;
    try commitStems(session, copy);
}

/// Turns the stem's first camera ride on or off.
pub fn toggleRide(session: *watcher_mod.StageSession, stem_idx: usize) !void {
    if (session.current.audio == null) return;
    const orig = session.current.audio.?.stems orelse return;
    if (stem_idx >= orig.len or orig[stem_idx].rides.len == 0) return;
    const a = session.allocator;
    const copy = try a.dupe(stage_mod.AudioStem, orig);
    defer a.free(copy);
    const rides_copy = try a.dupe(stage_mod.AudioRide, orig[stem_idx].rides);
    defer a.free(rides_copy);
    rides_copy[0].enabled = !rides_copy[0].enabled;
    copy[stem_idx].rides = rides_copy;
    try commitStems(session, copy);
}
