const std = @import("std");

pub const SCHEMA_VERSION = "0.1";

pub const BackgroundMode = enum {
    void,
    cyclorama,
    transparent,

    pub fn fromString(s: []const u8) !BackgroundMode {
        if (std.mem.eql(u8, s, "void")) return .void;
        if (std.mem.eql(u8, s, "cyclorama")) return .cyclorama;
        if (std.mem.eql(u8, s, "transparent")) return .transparent;
        return error.InvalidBackgroundMode;
    }

    pub fn toString(self: BackgroundMode) []const u8 {
        return switch (self) {
            .void => "void",
            .cyclorama => "cyclorama",
            .transparent => "transparent",
        };
    }
};

pub const SubpixelLayout = enum(u32) {
    none = 0,
    rgb_stripe = 1,
    bgr_stripe = 2,
    oled_stripe = 3,

    pub fn fromString(s: []const u8) !SubpixelLayout {
        if (std.mem.eql(u8, s, "none")) return .none;
        if (std.mem.eql(u8, s, "rgb_stripe")) return .rgb_stripe;
        if (std.mem.eql(u8, s, "bgr_stripe")) return .bgr_stripe;
        if (std.mem.eql(u8, s, "oled_stripe")) return .oled_stripe;
        return error.InvalidSubpixelLayout;
    }

    pub fn toString(self: SubpixelLayout) []const u8 {
        return switch (self) {
            .none => "none",
            .rgb_stripe => "rgb_stripe",
            .bgr_stripe => "bgr_stripe",
            .oled_stripe => "oled_stripe",
        };
    }
};

pub const TransitionKind = enum {
    cut,
    crossfade,

    pub fn fromString(s: []const u8) !TransitionKind {
        if (std.mem.eql(u8, s, "cut")) return .cut;
        if (std.mem.eql(u8, s, "crossfade")) return .crossfade;
        return error.InvalidTransitionKind;
    }
};

pub const EasingKind = enum {
    linear,
    ease_in_out,
    cubic_out,
    expo_out,
    spring,

    pub fn fromString(s: []const u8) !EasingKind {
        if (std.mem.eql(u8, s, "linear")) return .linear;
        if (std.mem.eql(u8, s, "ease_in_out")) return .ease_in_out;
        if (std.mem.eql(u8, s, "cubic_out")) return .cubic_out;
        if (std.mem.eql(u8, s, "expo_out")) return .expo_out;
        if (std.mem.eql(u8, s, "spring")) return .spring;
        return error.InvalidEasingKind;
    }

    pub fn toString(self: EasingKind) []const u8 {
        return switch (self) {
            .linear => "linear",
            .ease_in_out => "ease_in_out",
            .cubic_out => "cubic_out",
            .expo_out => "expo_out",
            .spring => "spring",
        };
    }
};

pub const PresetKind = enum {
    macro_reveal,
    cinematic_orbit,
    focus_rack,
    hero_tilt,

    pub fn fromString(s: []const u8) !PresetKind {
        if (std.mem.eql(u8, s, "macro_reveal")) return .macro_reveal;
        if (std.mem.eql(u8, s, "cinematic_orbit")) return .cinematic_orbit;
        if (std.mem.eql(u8, s, "focus_rack")) return .focus_rack;
        if (std.mem.eql(u8, s, "hero_tilt")) return .hero_tilt;
        return error.UnknownPreset;
    }
};

pub const Meta = struct {
    name: []const u8 = "dolly-stage",
    fps: u32 = 60,
    duration_sec: f64 = 4.0,
    resolution: [2]u32 = .{ 3840, 2160 },
    seed: u32 = 1337,
};

pub const StageSettings = struct {
    background_mode: []const u8 = "cyclorama",
    background_color: [3]f32 = .{ 0.01, 0.01, 0.012 },
    cyclorama_inner: [3]f32 = .{ 0.072, 0.076, 0.092 },
    cyclorama_outer: [3]f32 = .{ 0.008, 0.009, 0.013 },
    plane_width_m: f32 = 1.6,
    corner_radius_px: f32 = 24.0,
    bezel_mm: f32 = 6.0,
};

pub const LensSettings = struct {
    focal_length_mm: f32 = 85.0,
    aperture_fstop: f32 = 1.8,
    focus_distance_m: f32 = 0.72,
    focus_point_uv: ?[2]f32 = null,
    max_coc_px: f32 = 46.0,
};

pub const SurfaceSettings = struct {
    virtual_resolution: [2]u32 = .{ 1280, 720 },
    subpixel_layout: []const u8 = "rgb_stripe",
    subpixel_strength: f32 = 0.90,
    /// Artistic peak clamp (in linear UI units) for energy-conserving subpixel pedestal.
    /// Values >= 3.4 let raw subpixels peak freely; ~1.25–1.45 keeps bright whites seam-free.
    subpixel_peak: f32 = 1.28,
    /// Legacy/calibrated multiplier kept for backward-compat with stage.json v0.1 files.
    subpixel_gain: f32 = 3.4,
    pixel_gap: f32 = 0.14,
    glass_reflectivity: f32 = 0.24,
    glass_roughness: f32 = 0.18,
    light_pool_intensity: f32 = 0.50,
    light_pool_pos: [3]f32 = .{ 0.12, 0.45, 0.85 },
    light_pool_spread: [2]f32 = .{ 0.80, 0.50 },
    light_pool_color: [3]f32 = .{ 1.0, 0.97, 0.93 },
};

pub const FilmSettings = struct {
    bloom_intensity: f32 = 0.20,
    bloom_threshold: f32 = 0.88,
    bloom_radius: f32 = 1.25,
    exposure_ev: f32 = 0.05,
    highlight_shoulder: f32 = 0.85,
    vignette: f32 = 0.28,
    grain_amount: f32 = 0.022,
    grain_size: f32 = 1.0,
    chromatic_aberration: f32 = 0.12,
    axial_ca: f32 = 0.06,
};

pub const Transition = struct {
    type: []const u8 = "cut",
    duration_sec: f64 = 0.0,
};

pub const UiState = struct {
    id: []const u8,
    label: ?[]const u8 = null,
    t_sec: f64,
    source: []const u8,
    transition: Transition = .{},
};

pub const CameraPose = struct {
    position: [3]f32,
    target: [3]f32,
    roll_deg: f32 = 0.0,
    fov_deg: ?f32 = null,
};

pub const KeyframeOverrides = struct {
    focus_distance_m: ?f32 = null,
    focus_point_uv: ?[2]f32 = null,
    aperture_fstop: ?f32 = null,
    exposure_ev: ?f32 = null,
    light_pool_intensity: ?f32 = null,
    light_pool_pos: ?[3]f32 = null,
};

pub const Keyframe = struct {
    id: []const u8,
    t_sec: f64,
    easing: []const u8 = "ease_in_out",
    bezier: ?[4]f32 = null,
    camera: CameraPose,
    overrides: ?KeyframeOverrides = null,
};

pub const AudioSpec = struct {
    path: []const u8,
    offset_sec: f64 = 0.0,
    gain_db: f32 = 0.0,
    beats_sec: []const f64 = &.{},
};

pub const CueExpect = struct {
    state_id: ?[]const u8 = null,
    focus_uv: ?[2]f32 = null,
    luma_delta_min: ?f32 = null,
    tol_ms: f64 = 34.0,
};

pub const Cue = struct {
    id: []const u8,
    t_sec: f64,
    kind: []const u8,
    expect: ?CueExpect = null,
};

pub const Stage = struct {
    schema_version: []const u8 = SCHEMA_VERSION,
    meta: Meta = .{},
    stage: StageSettings = .{},
    lens: LensSettings = .{},
    surface: SurfaceSettings = .{},
    film: FilmSettings = .{},
    states: []const UiState = &.{},
    keyframes: []const Keyframe = &.{},
    audio: ?AudioSpec = null,
    cues: []const Cue = &.{},

    pub fn validate(self: *const Stage) !void {
        if (!std.mem.eql(u8, self.schema_version, SCHEMA_VERSION)) {
            return error.UnsupportedSchemaVersion;
        }
        if (self.meta.fps != 24 and self.meta.fps != 30 and self.meta.fps != 60) {
            return error.InvalidFps;
        }
        if (!std.math.isFinite(self.meta.duration_sec) or self.meta.duration_sec <= 0.0 or self.meta.duration_sec > 600.0) {
            return error.InvalidDuration;
        }
        if (self.meta.resolution[0] < 320 or self.meta.resolution[1] < 240) {
            return error.InvalidResolution;
        }
        if (!std.math.isFinite(self.lens.focal_length_mm) or !std.math.isFinite(self.lens.aperture_fstop) or
            !std.math.isFinite(self.lens.focus_distance_m) or !std.math.isFinite(self.lens.max_coc_px) or
            !std.math.isFinite(self.surface.subpixel_strength) or !std.math.isFinite(self.surface.subpixel_peak) or
            !std.math.isFinite(self.film.exposure_ev) or !std.math.isFinite(self.film.bloom_intensity))
        {
            return error.NonFiniteParameter;
        }
        _ = try BackgroundMode.fromString(self.stage.background_mode);
        _ = try SubpixelLayout.fromString(self.surface.subpixel_layout);
        if (self.states.len == 0) return error.NoStates;
        if (self.keyframes.len == 0) return error.NoKeyframes;
        for (self.states, 0..) |st, i| {
            _ = try TransitionKind.fromString(st.transition.type);
            if (!std.math.isFinite(st.t_sec) or st.t_sec < 0.0) return error.NegativeTimestamp;
            if (i > 0 and st.t_sec < self.states[i - 1].t_sec) return error.UnsortedStates;
        }
        for (self.keyframes, 0..) |kf, i| {
            _ = try EasingKind.fromString(kf.easing);
            if (!std.math.isFinite(kf.t_sec) or kf.t_sec < 0.0) return error.NegativeTimestamp;
            if (i > 0 and kf.t_sec < self.keyframes[i - 1].t_sec) return error.UnsortedKeyframes;
        }
    }

    pub fn totalFrames(self: *const Stage) u64 {
        const raw = @round(self.meta.duration_sec * @as(f64, @floatFromInt(self.meta.fps)));
        return @max(@as(u64, 1), @as(u64, @intFromFloat(raw)));
    }
};

pub const LoadedStage = struct {
    parsed: std.json.Parsed(Stage),

    pub fn stage(self: *const LoadedStage) *const Stage {
        return &self.parsed.value;
    }

    pub fn deinit(self: *LoadedStage) void {
        self.parsed.deinit();
    }
};

pub fn loadFromFile(allocator: std.mem.Allocator, path: []const u8) !LoadedStage {
    const data = try std.fs.cwd().readFileAlloc(allocator, path, 8 * 1024 * 1024);
    defer allocator.free(data);

    var parsed = try std.json.parseFromSlice(Stage, allocator, data, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = false,
    });
    errdefer parsed.deinit();
    try parsed.value.validate();
    return .{ .parsed = parsed };
}

/// Cross-process-safe atomic write using a unique random temp file in the target directory.
pub fn writeBytesAtomic(path: []const u8, bytes: []const u8) !void {
    const dir_name = std.fs.path.dirname(path) orelse ".";
    const base_name = std.fs.path.basename(path);
    var dir = try std.fs.cwd().openDir(dir_name, .{});
    defer dir.close();

    var af = try dir.atomicFile(base_name, .{});
    defer af.deinit();
    try af.file.writeAll(bytes);
    try af.finish();
}

pub fn saveAtomic(allocator: std.mem.Allocator, path: []const u8, s: *const Stage) !void {
    try s.validate();

    var buf = std.ArrayList(u8).init(allocator);
    defer buf.deinit();

    try std.json.stringify(s.*, .{
        .whitespace = .indent_2,
        .emit_null_optional_fields = false,
    }, buf.writer());
    try buf.append('\n');

    try writeBytesAtomic(path, buf.items);
}

// ---------------------------------------------------------------------------
// Built-in Shot Presets
// ---------------------------------------------------------------------------

const DEFAULT_STATES = [_]UiState{
    .{
        .id = "studio",
        .label = "Studio Stage",
        .t_sec = 0.0,
        .source = "frames/01-studio.png",
        .transition = .{ .type = "cut", .duration_sec = 0.0 },
    },
    .{
        .id = "palette",
        .label = "Command Palette",
        .t_sec = 2.0,
        .source = "frames/02-command-palette.png",
        .transition = .{ .type = "crossfade", .duration_sec = 0.20 },
    },
};

const DEFAULT_CUES = [_]Cue{
    .{
        .id = "palette_open",
        .t_sec = 2.0,
        .kind = "state_cut",
        .expect = .{
            .state_id = "palette",
            .luma_delta_min = 0.015,
            .tol_ms = 34.0,
        },
    },
};

const KF_MACRO_REVEAL = [_]Keyframe{
    .{
        .id = "macro_entry",
        .t_sec = 0.0,
        .easing = "expo_out",
        // Extreme macro oblique glide right across the illuminated UI pixels
        .camera = .{
            .position = .{ -0.34, -0.10, 0.34 },
            .target = .{ -0.08, 0.03, 0.0 },
            .roll_deg = -2.2,
        },
        .overrides = .{
            .focus_point_uv = .{ 0.45, 0.48 },
            .aperture_fstop = 1.4,
        },
    },
    .{
        .id = "palette_rack",
        .t_sec = 2.0,
        .easing = "ease_in_out",
        .camera = .{
            .position = .{ 0.28, -0.06, 1.55 },
            .target = .{ 0.0, 0.02, 0.0 },
            .roll_deg = 0.8,
        },
        .overrides = .{
            .focus_point_uv = .{ 0.50, 0.46 },
            .aperture_fstop = 1.8,
        },
    },
    .{
        .id = "hero_pullback",
        .t_sec = 4.0,
        .easing = "cubic_out",
        .camera = .{
            .position = .{ 0.0, 0.04, 3.85 },
            .target = .{ 0.0, 0.0, 0.0 },
            .roll_deg = 0.0,
        },
        .overrides = .{
            .focus_point_uv = .{ 0.50, 0.50 },
            .aperture_fstop = 4.0,
        },
    },
};

const KF_CINEMATIC_ORBIT = [_]Keyframe{
    .{
        .id = "orbit_left",
        .t_sec = 0.0,
        .easing = "ease_in_out",
        .camera = .{
            .position = .{ -0.68, 0.14, 1.15 },
            .target = .{ 0.0, 0.0, 0.0 },
            .roll_deg = -1.5,
        },
        .overrides = .{ .focus_point_uv = .{ 0.42, 0.50 }, .aperture_fstop = 2.0 },
    },
    .{
        .id = "orbit_center",
        .t_sec = 2.0,
        .easing = "ease_in_out",
        .camera = .{
            .position = .{ 0.0, -0.06, 0.92 },
            .target = .{ 0.0, 0.0, 0.0 },
            .roll_deg = 0.0,
        },
        .overrides = .{ .focus_point_uv = .{ 0.50, 0.48 }, .aperture_fstop = 1.8 },
    },
    .{
        .id = "orbit_right",
        .t_sec = 4.0,
        .easing = "cubic_out",
        .camera = .{
            .position = .{ 0.68, 0.12, 1.25 },
            .target = .{ 0.0, 0.0, 0.0 },
            .roll_deg = 1.5,
        },
        .overrides = .{ .focus_point_uv = .{ 0.58, 0.50 }, .aperture_fstop = 2.2 },
    },
};

const KF_FOCUS_RACK = [_]Keyframe{
    .{
        .id = "rack_near",
        .t_sec = 0.0,
        .easing = "ease_in_out",
        .camera = .{
            .position = .{ -0.52, -0.08, 0.52 },
            .target = .{ 0.06, 0.02, 0.0 },
            .roll_deg = -1.8,
        },
        .overrides = .{ .focus_point_uv = .{ 0.25, 0.50 }, .aperture_fstop = 1.2 },
    },
    .{
        .id = "rack_far",
        .t_sec = 4.0,
        .easing = "cubic_out",
        .camera = .{
            .position = .{ -0.44, -0.05, 0.58 },
            .target = .{ 0.12, 0.02, 0.0 },
            .roll_deg = -1.2,
        },
        .overrides = .{ .focus_point_uv = .{ 0.72, 0.46 }, .aperture_fstop = 1.4 },
    },
};

const KF_HERO_TILT = [_]Keyframe{
    .{
        .id = "tilt_low",
        .t_sec = 0.0,
        .easing = "expo_out",
        .camera = .{
            .position = .{ 0.0, -0.58, 0.88 },
            .target = .{ 0.0, 0.04, 0.0 },
            .roll_deg = 0.0,
        },
        .overrides = .{ .focus_point_uv = .{ 0.50, 0.42 }, .aperture_fstop = 1.8 },
    },
    .{
        .id = "tilt_level",
        .t_sec = 4.0,
        .easing = "cubic_out",
        .camera = .{
            .position = .{ 0.0, 0.0, 1.72 },
            .target = .{ 0.0, 0.0, 0.0 },
            .roll_deg = 0.0,
        },
        .overrides = .{ .focus_point_uv = .{ 0.50, 0.50 }, .aperture_fstop = 3.5 },
    },
};

pub fn makePreset(name: []const u8, preset: PresetKind) Stage {
    const kfs: []const Keyframe = switch (preset) {
        .macro_reveal => &KF_MACRO_REVEAL,
        .cinematic_orbit => &KF_CINEMATIC_ORBIT,
        .focus_rack => &KF_FOCUS_RACK,
        .hero_tilt => &KF_HERO_TILT,
    };
    return .{
        .schema_version = SCHEMA_VERSION,
        .meta = .{
            .name = name,
            .fps = 60,
            .duration_sec = 4.0,
            .resolution = .{ 3840, 2160 },
            .seed = 1337,
        },
        .stage = .{},
        .lens = .{},
        .surface = .{},
        .film = .{},
        .states = &DEFAULT_STATES,
        .keyframes = kfs,
        .audio = null,
        .cues = &DEFAULT_CUES,
    };
}
