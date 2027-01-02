const std = @import("std");
const safe_fs = @import("safe_fs.zig");

pub const SCHEMA_VERSION = "0.1";
pub const SCHEMA_VERSION_V2 = "0.2";
pub const SCHEMA_VERSION_V3 = "0.3";
pub const SCHEMA_VERSION_V4 = "0.4";
pub const SCHEMA_VERSION_V5 = "0.5";
pub const MAX_OBJECTS: usize = 256;

/// Upper bound for `UiState.rate` (clip playback speed multiplier).
pub const MAX_STATE_RATE: f64 = 16.0;
/// Objects at or below this opacity are not drawn at all (no color, coverage or depth).
pub const MIN_VISIBLE_OPACITY: f32 = 0.0005;
/// Per-object `exposure_ev` is limited to +/- this many stops.
pub const MAX_OBJECT_EXPOSURE_EV: f32 = 8.0;
/// Upper bound for `HitSource.sync_ms`.
pub const MAX_HIT_SYNC_MS: f32 = 1500.0;
/// Whole-texture `uv_rect` (`[u0, v0, u1, v1]`, `v = 0` at the top).
pub const FULL_UV_RECT: [4]f32 = .{ 0.0, 0.0, 1.0, 1.0 };

pub fn isFullUvRect(r: [4]f32) bool {
    return r[0] == 0.0 and r[1] == 0.0 and r[2] == 1.0 and r[3] == 1.0;
}

/// Width/height of a panel showing `uv_rect` of a texture with aspect `tex_aspect`.
/// Returns `tex_aspect` bit-exactly for the full rectangle.
pub fn croppedAspect(tex_aspect: f32, uv_rect: [4]f32) f32 {
    if (isFullUvRect(uv_rect)) return tex_aspect;
    return tex_aspect * ((uv_rect[2] - uv_rect[0]) / (uv_rect[3] - uv_rect[1]));
}

/// Where an object lives: in the 3D scene, or as a flat plate composited over the graded film.
pub const ObjectSpace = enum {
    world,
    screen,

    pub fn fromString(s: []const u8) !ObjectSpace {
        if (std.mem.eql(u8, s, "world")) return .world;
        if (std.mem.eql(u8, s, "screen")) return .screen;
        return error.InvalidObjectSpace;
    }

    pub fn toString(self: ObjectSpace) []const u8 {
        return switch (self) {
            .world => "world",
            .screen => "screen",
        };
    }
};

pub const AlphaMode = enum {
    opaque_mode,
    texture_alpha,

    pub fn fromString(s: []const u8) !AlphaMode {
        if (std.mem.eql(u8, s, "opaque")) return .opaque_mode;
        if (std.mem.eql(u8, s, "texture_alpha")) return .texture_alpha;
        return error.InvalidAlphaMode;
    }

    pub fn toString(self: AlphaMode) []const u8 {
        return switch (self) {
            .opaque_mode => "opaque",
            .texture_alpha => "texture_alpha",
        };
    }
};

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

/// v0.4: what `FilmSettings.bloom_radius` is measured in.
pub const BloomScaleMode = enum {
    /// Bloom texels, so the glow covers a smaller share of a taller frame.
    texel,
    /// 1080p-equivalent texels, so the glow covers the same share of the frame at every size.
    physical,

    pub fn fromString(s: []const u8) !BloomScaleMode {
        if (std.mem.eql(u8, s, "texel")) return .texel;
        if (std.mem.eql(u8, s, "physical")) return .physical;
        return error.InvalidBloomScaleMode;
    }
};

/// v0.5: the space a focus pull is interpolated in.
pub const FocusInterp = enum {
    /// Linear in distance.
    meters,
    /// Linear in `1/distance`, like turning a real lens barrel: blur changes evenly through the pull.
    diopter,

    pub fn fromString(s: []const u8) !FocusInterp {
        if (std.mem.eql(u8, s, "meters")) return .meters;
        if (std.mem.eql(u8, s, "diopter")) return .diopter;
        return error.InvalidFocusInterp;
    }

    pub fn toString(self: FocusInterp) []const u8 {
        return switch (self) {
            .meters => "meters",
            .diopter => "diopter",
        };
    }
};

/// v0.5: how the highlight shoulder compresses bright colors.
pub const ShoulderMode = enum {
    /// Each RGB channel on its own, so very bright colors drift towards white.
    channel,
    /// All channels together, keeping their hue.
    hue_preserving,

    pub fn fromString(s: []const u8) !ShoulderMode {
        if (std.mem.eql(u8, s, "channel")) return .channel;
        if (std.mem.eql(u8, s, "hue_preserving")) return .hue_preserving;
        return error.InvalidShoulderMode;
    }

    pub fn toString(self: ShoulderMode) []const u8 {
        return switch (self) {
            .channel => "channel",
            .hue_preserving => "hue_preserving",
        };
    }
};

/// v0.5: transfer function of the delivered picture.
pub const HdrTransfer = enum {
    sdr,
    pq,
    hlg,

    pub fn fromString(s: []const u8) !HdrTransfer {
        if (std.mem.eql(u8, s, "sdr")) return .sdr;
        if (std.mem.eql(u8, s, "pq")) return .pq;
        if (std.mem.eql(u8, s, "hlg")) return .hlg;
        return error.InvalidHdrTransfer;
    }

    pub fn toString(self: HdrTransfer) []const u8 {
        return switch (self) {
            .sdr => "sdr",
            .pq => "pq",
            .hlg => "hlg",
        };
    }
};

/// Finite and inside `[lo, hi]`, for optional fields where `null` means unset.
fn validateOptRange(v: ?f32, lo: f32, hi: f32, err: anytype) (error{NonFiniteParameter} || @TypeOf(err))!void {
    const x = v orelse return;
    if (!std.math.isFinite(x)) return error.NonFiniteParameter;
    if (x < lo or x > hi) return err;
}

/// v0.5: a `[t0, t1]` slice of a segment with `0 <= t0 < t1 <= 1`.
fn validateFocusWindow(window: ?[2]f32) !void {
    const fw = window orelse return;
    if (!std.math.isFinite(fw[0]) or !std.math.isFinite(fw[1])) return error.NonFiniteParameter;
    if (fw[0] < 0.0 or fw[1] > 1.0 or fw[0] >= fw[1]) return error.InvalidFocusWindow;
}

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
    hold,

    pub fn fromString(s: []const u8) !EasingKind {
        if (std.mem.eql(u8, s, "linear")) return .linear;
        if (std.mem.eql(u8, s, "ease_in_out")) return .ease_in_out;
        if (std.mem.eql(u8, s, "cubic_out")) return .cubic_out;
        if (std.mem.eql(u8, s, "expo_out")) return .expo_out;
        if (std.mem.eql(u8, s, "spring")) return .spring;
        if (std.mem.eql(u8, s, "hold")) return .hold;
        return error.InvalidEasingKind;
    }

    pub fn toString(self: EasingKind) []const u8 {
        return switch (self) {
            .linear => "linear",
            .ease_in_out => "ease_in_out",
            .cubic_out => "cubic_out",
            .expo_out => "expo_out",
            .spring => "spring",
            .hold => "hold",
        };
    }
};

pub const HitVoice = enum {
    click,
    knock,
    tick,
    tap,
    key,
    chime,

    pub fn fromString(s: []const u8) !HitVoice {
        if (std.mem.eql(u8, s, "click")) return .click;
        if (std.mem.eql(u8, s, "knock")) return .knock;
        if (std.mem.eql(u8, s, "tick")) return .tick;
        if (std.mem.eql(u8, s, "tap")) return .tap;
        if (std.mem.eql(u8, s, "key")) return .key;
        if (std.mem.eql(u8, s, "chime")) return .chime;
        return error.InvalidHitVoice;
    }

    pub fn toString(self: HitVoice) []const u8 {
        return switch (self) {
            .click => "click",
            .knock => "knock",
            .tick => "tick",
            .tap => "tap",
            .key => "key",
            .chime => "chime",
        };
    }

    pub fn isLegacy(self: HitVoice) bool {
        return switch (self) {
            .click, .knock, .tick => true,
            .tap, .key, .chime => false,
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

/// Longest film a stage may describe (`meta.duration_sec`); `dolly meta` and MCP `set_meta` accept
/// any duration in `(0, MAX_DURATION_SEC]`.
pub const MAX_DURATION_SEC: f64 = 600.0;

/// Shortest `dolly init --duration`. Shorter starters squeeze the palette crossfade into the
/// fastest part of the camera pull-back, where `render`'s cue check can no longer measure it
/// reliably (a 1.5 s macro_reveal measures ~31 ms early against a 34 ms tolerance; 2 s ~21 ms).
pub const MIN_INIT_DURATION_SEC: f64 = 2.0;

pub fn isValidFps(fps: i64) bool {
    return fps == 24 or fps == 30 or fps == 60;
}

/// Shared `meta.fps` check for `init`, `meta`, MCP `set_meta` and stage validation.
pub fn validateFps(fps: i64) !u32 {
    if (!isValidFps(fps)) return error.InvalidFps;
    return @intCast(fps);
}

/// Shared `meta.duration_sec` check for `meta`, MCP `set_meta` and stage validation.
pub fn validateDuration(duration_sec: f64) !void {
    if (!std.math.isFinite(duration_sec) or duration_sec <= 0.0 or duration_sec > MAX_DURATION_SEC) {
        return error.InvalidDuration;
    }
}

/// Longest `dolly init --scored` starter. The mixer bounces the whole soundtrack in memory and
/// refuses more than 1 GiB of stereo f32 buffers (`audio/mixer.zig`, `stems + 4` buffers), which
/// the 3-stem scored starter reaches at about 399 s; 300 s leaves headroom for added stems.
pub const MAX_SCORED_INIT_DURATION_SEC: f64 = 300.0;

/// `validateDuration` plus the `dolly init` limits: at least `MIN_INIT_DURATION_SEC`, and at most
/// `MAX_SCORED_INIT_DURATION_SEC` for a scored starter (`error.ScoredDurationTooLong`).
pub fn validateInitDuration(duration_sec: f64, scored: bool) !void {
    try validateDuration(duration_sec);
    if (duration_sec < MIN_INIT_DURATION_SEC) return error.InvalidDuration;
    if (scored and duration_sec > MAX_SCORED_INIT_DURATION_SEC) return error.ScoredDurationTooLong;
}

/// Strict decimal for CLI values such as `--duration`: ASCII digits with at most one `.`
/// ("12", "1.5", ".5", "5."). Rejects what `std.fmt.parseFloat` would also take: signs,
/// exponents, hex (`0x10`), digit separators (`1_0`), `inf`/`nan` and whitespace.
pub fn parseStrictDecimal(s: []const u8) ?f64 {
    if (s.len == 0 or s.len > 32) return null;
    var digits: usize = 0;
    var dots: usize = 0;
    for (s) |c| {
        if (c >= '0' and c <= '9') {
            digits += 1;
        } else if (c == '.') {
            dots += 1;
        } else {
            return null;
        }
    }
    if (digits == 0 or dots > 1) return null;
    return std.fmt.parseFloat(f64, s) catch null;
}

/// Strict unsigned integer for CLI values such as `--fps` and `--seed`: ASCII digits only, so
/// `+5`, `0x10`, `1_0` and the like (all accepted by `std.fmt.parseInt`) are rejected.
pub fn parseStrictUnsigned(comptime T: type, s: []const u8) ?T {
    if (s.len == 0) return null;
    for (s) |c| {
        if (c < '0' or c > '9') return null;
    }
    return std.fmt.parseInt(T, s, 10) catch null;
}

/// Strict `WxH` size for CLI values such as `dolly capture --size`: two strict unsigned integers
/// (see `parseStrictUnsigned`) joined by one `x`, both non-zero, with nothing before or after.
pub fn parseStrictSize(s: []const u8) ?[2]u32 {
    const x = std.mem.indexOfScalar(u8, s, 'x') orelse return null;
    const w = parseStrictUnsigned(u32, s[0..x]) orelse return null;
    const h = parseStrictUnsigned(u32, s[x + 1 ..]) orelse return null;
    if (w == 0 or h == 0) return null;
    return .{ w, h };
}

pub const Meta = struct {
    name: []const u8 = "dolly-stage",
    fps: u32 = 60,
    duration_sec: f64 = 4.0,
    resolution: [2]u32 = .{ 3840, 2160 },
    seed: u32 = 1337,
};

/// v0.4: most softboxes in `StageSettings.lights`.
pub const MAX_STUDIO_LIGHTS: usize = 4;
/// v0.4: most panels that cast analytic shadows when `StageSettings.cast_shadows` is on.
pub const MAX_SHADOW_CASTERS: usize = 8;
/// v0.4: panels at or below this opacity cast no shadow.
pub const MIN_CASTER_OPACITY: f32 = 0.01;
/// v0.4: upper bound of `StageSettings.screen_bounce`.
pub const MAX_SCREEN_BOUNCE: f32 = 2.0;

/// v0.4: upper bound of `thickness_mm`.
pub const MAX_THICKNESS_MM: f32 = 50.0;
/// v0.4: upper bound of `glass_depth_mm`.
pub const MAX_GLASS_DEPTH_MM: f32 = 15.0;

fn validateSlab(thickness_mm: ?f32, glass_depth_mm: ?f32) !void {
    if (thickness_mm) |v| {
        if (!std.math.isFinite(v)) return error.NonFiniteParameter;
        if (v < 0.0 or v > MAX_THICKNESS_MM) return error.InvalidThickness;
    }
    if (glass_depth_mm) |v| {
        if (!std.math.isFinite(v)) return error.NonFiniteParameter;
        if (v < 0.0 or v > MAX_GLASS_DEPTH_MM) return error.InvalidGlassDepth;
    }
}

/// True for a relative path that names something below the project directory: no root, drive,
/// backslash, query or `..` segment.
pub fn isProjectRelativePath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/' or std.mem.findAny(u8, path, ":\\?\x00") != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return false;
    return true;
}

/// v0.4: one rectangular softbox of the studio light rig. Defaults match the `light_pool_*` key.
pub const StudioLight = struct {
    position: [3]f32 = .{ 0.12, 0.45, 0.85 },
    spread: [2]f32 = .{ 0.80, 0.50 },
    /// Counter-clockwise turn of the softbox in its own XY plane, so a narrow `spread` becomes a
    /// diagonal strip light.
    roll_deg: f32 = 0.0,
    color: [3]f32 = .{ 1.0, 0.97, 0.93 },
    intensity: f32 = 0.50,
};

pub const StageSettings = struct {
    background_mode: []const u8 = "cyclorama",
    background_color: [3]f32 = .{ 0.01, 0.01, 0.012 },
    cyclorama_inner: [3]f32 = .{ 0.072, 0.076, 0.092 },
    cyclorama_outer: [3]f32 = .{ 0.008, 0.009, 0.013 },
    plane_width_m: f32 = 1.6,
    corner_radius_px: f32 = 24.0,
    bezel_mm: f32 = 6.0,
    /// v0.4: world-space objects shadow the cyclorama and each other (multi-object stages only).
    cast_shadows: ?bool = null,
    /// v0.4: 1 to `MAX_STUDIO_LIGHTS` softboxes that replace the `surface.light_pool_*` key light.
    /// The first one is the primary light, which casts the shadows.
    lights: ?[]const StudioLight = null,
    /// v0.4: how strongly the primary panel's picture glows on the cyclorama, `0` (off) to `2`.
    screen_bounce: ?f32 = null,
    /// v0.4: how deep the panel's metal edge goes behind its face, `0` (flat, the default) to `50`.
    /// Shaped panels (`alpha_mode` or `mask`) stay flat, and so does any panel seen from behind.
    thickness_mm: ?f32 = null,
    /// v0.4: cover glass between the panel's face and its pixels, `0` (none, the default) to `15`.
    /// Off on shaped panels.
    glass_depth_mm: ?f32 = null,

    /// `thickness_mm` of the single root panel.
    pub fn effectiveThicknessMm(self: StageSettings, surface: SurfaceSettings) f32 {
        return if (surface.isShaped()) 0.0 else self.thickness_mm orelse 0.0;
    }

    /// `glass_depth_mm` of the single root panel.
    pub fn effectiveGlassDepthMm(self: StageSettings, surface: SurfaceSettings) f32 {
        return if (surface.isShaped()) 0.0 else self.glass_depth_mm orelse 0.0;
    }

    pub fn effectiveScreenBounce(self: StageSettings) f32 {
        const v = self.screen_bounce orelse return 0.0;
        return if (v > 0.0001) v else 0.0;
    }

    fn validateLighting(self: *const StageSettings) !void {
        if (self.screen_bounce) |v| {
            if (!std.math.isFinite(v)) return error.NonFiniteParameter;
            if (v < 0.0 or v > MAX_SCREEN_BOUNCE) return error.InvalidScreenBounce;
        }
        const lights = self.lights orelse return;
        if (lights.len == 0) return error.EmptyLights;
        if (lights.len > MAX_STUDIO_LIGHTS) return error.TooManyLights;
        for (lights) |*l| {
            if (!Stage.isFiniteVec3(l.position) or !Stage.isFiniteVec2(l.spread) or
                !std.math.isFinite(l.roll_deg) or !Stage.isFiniteVec3(l.color) or !std.math.isFinite(l.intensity))
            {
                return error.NonFiniteParameter;
            }
            if (l.spread[0] <= 0.0 or l.spread[1] <= 0.0) return error.InvalidLightSpread;
            if (l.intensity < 0.0) return error.InvalidLightIntensity;
        }
    }
};

pub const OverscanSpec = union(enum) {
    auto,
    px: f32,

    pub fn eql(a: OverscanSpec, b: OverscanSpec) bool {
        return switch (a) {
            .auto => b == .auto,
            .px => |va| switch (b) {
                .px => |vb| va == vb,
                .auto => false,
            },
        };
    }

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) std.json.ParseError(@TypeOf(source.*))!OverscanSpec {
        const token = try source.nextAllocMax(allocator, .alloc_if_needed, options.max_value_len.?);
        defer switch (token) {
            .allocated_string, .allocated_number => |slice| allocator.free(slice),
            else => {},
        };
        return switch (token) {
            .string, .allocated_string => |s| {
                if (std.mem.eql(u8, s, "auto")) return .auto;
                return error.InvalidEnumTag;
            },
            .number, .allocated_number => |s| {
                const v = std.fmt.parseFloat(f32, s) catch return error.InvalidNumber;
                if (!std.math.isFinite(v)) return error.InvalidNumber;
                return .{ .px = v };
            },
            else => error.UnexpectedToken,
        };
    }

    pub fn jsonParseFromValue(
        _: std.mem.Allocator,
        source: std.json.Value,
        _: std.json.ParseOptions,
    ) std.json.ParseFromValueError!OverscanSpec {
        return switch (source) {
            .string => |s| if (std.mem.eql(u8, s, "auto")) .auto else error.InvalidEnumTag,
            .integer => |i| .{ .px = @floatFromInt(i) },
            .float => |f| if (std.math.isFinite(f)) .{ .px = @floatCast(f) } else error.InvalidNumber,
            .number_string => |s| blk: {
                const v = std.fmt.parseFloat(f32, s) catch return error.InvalidNumber;
                if (!std.math.isFinite(v)) return error.InvalidNumber;
                break :blk .{ .px = v };
            },
            else => error.UnexpectedToken,
        };
    }

    pub fn jsonStringify(self: OverscanSpec, jw: anytype) !void {
        switch (self) {
            .auto => try jw.write("auto"),
            .px => |v| try jw.write(v),
        }
    }
};

pub const LensSettings = struct {
    focal_length_mm: f32 = 85.0,
    aperture_fstop: f32 = 1.8,
    focus_distance_m: f32 = 0.72,
    focus_point_uv: ?[2]f32 = null,
    /// v0.4: `StageObject.id` that `focus_point_uv` is measured on (default: the primary plane).
    /// Without a `focus_point_uv`, focus tracks the object's centre.
    focus_object: ?[]const u8 = null,
    max_coc_px: f32 = 46.0,
    /// Optional render overscan margin in 1080p height-scaled pixels (`0..96`) or `"auto"`
    /// (matches `max_coc_px * (1 + |axial_ca|)`). Omitted when unset/0 so default stages
    /// remain byte-identical and zero-cost.
    overscan_px: ?OverscanSpec = null,
    /// v0.5: part `[t0, t1]` of every keyframe segment in which focus pulls happen (`0..1`), so focus
    /// can land before the camera does. A keyframe's own `focus_window` wins.
    focus_window: ?[2]f32 = null,
    /// v0.5: `"meters"` (default) or `"diopter"`; see `FocusInterp`.
    focus_interp: ?[]const u8 = null,
    /// v0.5: seeded handheld camera drift, `0` (locked off, the default) to `1`.
    handheld_amount: ?f32 = null,
    /// v0.5: base frequency of the handheld drift in Hz, `0.1` to `4`.
    handheld_freq_hz: ?f32 = null,
    /// v0.5: tilt `[pitch_deg, yaw_deg]` of the plane of focus, each `[-30, 30]`.
    tilt_deg: ?[2]f32 = null,
    /// v0.5: how far the plane of focus turns to lie along the focused panel, `0` to `1`.
    tilt_align_object: ?f32 = null,
    /// v0.5: horizontal/vertical stretch of out-of-focus highlights, `0.5` to `2`.
    bokeh_anamorphic: ?f32 = null,
    /// v0.5: aperture blades: `0` (round, the default) or `5` to `9`.
    iris_blades: ?u32 = null,
    /// v0.5: turn of the bladed aperture, `[-180, 180]`.
    iris_rotation_deg: ?f32 = null,
    /// v0.5: mechanical vignetting of the blur discs towards the frame edges, `0` to `1`.
    cats_eye: ?f32 = null,

    pub const DEFAULT_HANDHELD_FREQ_HZ: f32 = 0.45;

    pub fn effectiveFocusInterp(self: LensSettings) FocusInterp {
        return FocusInterp.fromString(self.focus_interp orelse return .meters) catch .meters;
    }

    pub fn effectiveHandheldAmount(self: LensSettings) f32 {
        const v = self.handheld_amount orelse return 0.0;
        return if (std.math.isFinite(v)) std.math.clamp(v, 0.0, 1.0) else 0.0;
    }

    pub fn effectiveHandheldFreqHz(self: LensSettings) f32 {
        const v = self.handheld_freq_hz orelse return DEFAULT_HANDHELD_FREQ_HZ;
        return if (std.math.isFinite(v)) std.math.clamp(v, 0.1, 4.0) else DEFAULT_HANDHELD_FREQ_HZ;
    }

    pub fn effectiveTiltDeg(self: LensSettings) [2]f32 {
        return self.tilt_deg orelse .{ 0.0, 0.0 };
    }

    pub fn effectiveTiltAlignObject(self: LensSettings) f32 {
        return self.tilt_align_object orelse 0.0;
    }

    pub fn effectiveBokehAnamorphic(self: LensSettings) f32 {
        return self.bokeh_anamorphic orelse 1.0;
    }

    pub fn effectiveIrisBlades(self: LensSettings) u32 {
        return self.iris_blades orelse 0;
    }

    pub fn effectiveIrisRotationDeg(self: LensSettings) f32 {
        return self.iris_rotation_deg orelse 0.0;
    }

    pub fn effectiveCatsEye(self: LensSettings) f32 {
        return self.cats_eye orelse 0.0;
    }

    fn validateV5(self: *const LensSettings) !void {
        try validateFocusWindow(self.focus_window);
        if (self.focus_interp) |m| _ = try FocusInterp.fromString(m);
        try validateOptRange(self.handheld_amount, 0.0, 1.0, error.InvalidHandheldAmount);
        try validateOptRange(self.handheld_freq_hz, 0.1, 4.0, error.InvalidHandheldFreq);
        if (self.tilt_deg) |tilt| {
            for (tilt) |v| try validateOptRange(v, -30.0, 30.0, error.InvalidLensTilt);
        }
        try validateOptRange(self.tilt_align_object, 0.0, 1.0, error.InvalidTiltAlign);
        try validateOptRange(self.bokeh_anamorphic, 0.5, 2.0, error.InvalidBokehAnamorphic);
        if (self.iris_blades) |n| {
            if (n != 0 and (n < 5 or n > 9)) return error.InvalidIrisBlades;
        }
        try validateOptRange(self.iris_rotation_deg, -180.0, 180.0, error.InvalidIrisRotation);
        try validateOptRange(self.cats_eye, 0.0, 1.0, error.InvalidCatsEye);
    }

    /// Effective overscan margin in 1080p height-scaled pixels (`0` when unset or `0`).
    pub fn effectiveOverscan1080p(self: LensSettings, axial_ca: f32) f32 {
        const spec = self.overscan_px orelse return 0.0;
        return switch (spec) {
            .auto => if (!std.math.isFinite(self.max_coc_px) or self.max_coc_px <= 0.0)
                0.0
            else
                std.math.clamp(self.max_coc_px * (1.0 + @abs(axial_ca)), 0.0, 128.0),
            .px => |v| if (!std.math.isFinite(v) or v <= 0.0) 0.0 else std.math.clamp(v, 0.0, 96.0),
        };
    }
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
    /// v0.4: counter-clockwise turn of the key softbox (see `StudioLight.roll_deg`).
    light_pool_roll_deg: ?f32 = null,
    /// Optional shaped-object coverage mode (`"opaque"` when omitted, or `"texture_alpha"`).
    /// Kept optional so untouched v0.1/v0.2 stages stay byte-identical when re-serialized.
    alpha_mode: ?[]const u8 = null,
    /// Optional relative path to a static mask PNG multiplying surface coverage.
    mask: ?[]const u8 = null,

    pub fn effectiveAlphaMode(self: SurfaceSettings) AlphaMode {
        if (self.alpha_mode) |m| {
            return AlphaMode.fromString(m) catch .opaque_mode;
        }
        return .opaque_mode;
    }

    pub fn isShaped(self: SurfaceSettings) bool {
        return self.effectiveAlphaMode() == .texture_alpha or self.mask != null;
    }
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
    shutter_angle_deg: ?f32 = null,
    shutter_samples: ?u32 = null,
    /// v0.4: `"texel"` (default) or `"physical"`; see `BloomScaleMode`.
    bloom_scale_mode: ?[]const u8 = null,
    /// v0.4: project-relative Adobe `.cube` 3D LUT applied to the graded sRGB picture, before grain
    /// and screen plates.
    lut_path: ?[]const u8 = null,
    /// v0.4: blend between the ungraded (`0`) and the LUT-graded picture (`1`, the default).
    lut_strength: ?f32 = null,
    /// v0.5: `"channel"` (default) or `"hue_preserving"`; see `ShoulderMode`.
    shoulder_mode: ?[]const u8 = null,
    /// v0.5: `"sdr"` (default), `"pq"` or `"hlg"`; see `HdrTransfer`.
    hdr_transfer: ?[]const u8 = null,
    /// v0.5: brightness of SDR white in an HDR delivery, `80` to `400` nits.
    hdr_paper_white_nits: ?f32 = null,

    pub const DEFAULT_HDR_PAPER_WHITE_NITS: f32 = 203.0;

    pub fn effectiveShoulderMode(self: FilmSettings) ShoulderMode {
        return ShoulderMode.fromString(self.shoulder_mode orelse return .channel) catch .channel;
    }

    pub fn effectiveHdrTransfer(self: FilmSettings) HdrTransfer {
        return HdrTransfer.fromString(self.hdr_transfer orelse return .sdr) catch .sdr;
    }

    pub fn effectiveHdrPaperWhiteNits(self: FilmSettings) f32 {
        return self.hdr_paper_white_nits orelse DEFAULT_HDR_PAPER_WHITE_NITS;
    }

    fn validateV5(self: *const FilmSettings) !void {
        if (self.shoulder_mode) |m| _ = try ShoulderMode.fromString(m);
        if (self.hdr_transfer) |m| _ = try HdrTransfer.fromString(m);
        try validateOptRange(self.hdr_paper_white_nits, 80.0, 400.0, error.InvalidHdrPaperWhite);
    }

    pub fn effectiveBloomScaleMode(self: FilmSettings) BloomScaleMode {
        return BloomScaleMode.fromString(self.bloom_scale_mode orelse return .texel) catch .texel;
    }

    /// `0` without a `lut_path`.
    pub fn effectiveLutStrength(self: FilmSettings) f32 {
        if (self.lut_path == null) return 0.0;
        return std.math.clamp(self.lut_strength orelse 1.0, 0.0, 1.0);
    }

    fn validateV4(self: *const FilmSettings) !void {
        if (self.bloom_scale_mode) |m| _ = try BloomScaleMode.fromString(m);
        if (self.lut_path) |p| {
            if (!isProjectRelativePath(p)) return error.InvalidLutPath;
        }
        if (self.lut_strength) |v| {
            if (!std.math.isFinite(v)) return error.NonFiniteParameter;
            if (v < 0.0 or v > 1.0) return error.InvalidLutStrength;
        }
    }

    pub const DEFAULT_SHUTTER_SAMPLES: u32 = 8;
    pub const MAX_SHUTTER_SAMPLES: u32 = 16;

    pub fn effectiveShutterAngleDeg(self: FilmSettings) f32 {
        return std.math.clamp(self.shutter_angle_deg orelse 0.0, 0.0, 360.0);
    }

    pub fn effectiveShutterSamples(self: FilmSettings) u32 {
        const angle = self.effectiveShutterAngleDeg();
        if (angle <= 0.0) return 1;
        return std.math.clamp(self.shutter_samples orelse DEFAULT_SHUTTER_SAMPLES, 1, MAX_SHUTTER_SAMPLES);
    }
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
    /// v0.4: clip time (seconds) shown when the state starts. Ignored for still images.
    in_sec: ?f64 = null,
    /// v0.4: clip playback speed multiplier. Ignored for still images.
    rate: ?f64 = null,

    pub fn effectiveInSec(self: UiState) f64 {
        return self.in_sec orelse 0.0;
    }

    pub fn effectiveRate(self: UiState) f64 {
        return self.rate orelse 1.0;
    }
};

pub const CameraPose = struct {
    position: [3]f32,
    target: [3]f32,
    roll_deg: f32 = 0.0,
    fov_deg: ?f32 = null,
    /// v0.4: `true` orbits into this keyframe: the camera swings around the moving target by the
    /// shortest angle instead of cutting straight across. Ignored on `hold` cuts.
    arc: ?bool = null,
    /// v0.5: `true` moves through this keyframe without stopping: position and target follow a
    /// smooth curve whose speed carries over from the previous segment to the next. Needs a moving
    /// segment on both sides; no effect at the ends of a shot or next to an `arc` move.
    through: ?bool = null,
};

pub const KeyframeOverrides = struct {
    focus_distance_m: ?f32 = null,
    focus_point_uv: ?[2]f32 = null,
    aperture_fstop: ?f32 = null,
    exposure_ev: ?f32 = null,
    light_pool_intensity: ?f32 = null,
    light_pool_pos: ?[3]f32 = null,
    background_color: ?[3]f32 = null,
    cyclorama_inner: ?[3]f32 = null,
    cyclorama_outer: ?[3]f32 = null,
    bloom_intensity: ?f32 = null,
    subpixel_strength: ?f32 = null,
    glass_reflectivity: ?f32 = null,
    chromatic_aberration: ?f32 = null,
    axial_ca: ?f32 = null,
    /// v0.4: racks focus onto this `StageObject.id`; carried forward like `focus_point_uv`.
    focus_object: ?[]const u8 = null,
    /// v0.5: key softbox color and size.
    light_pool_color: ?[3]f32 = null,
    light_pool_spread: ?[2]f32 = null,
    /// v0.5: replaces `lens.focus_window` on the segment that arrives at this keyframe.
    focus_window: ?[2]f32 = null,
};

/// Fields a `NamedLook` shares with `KeyframeOverrides` (same names and types in both).
const LOOK_FIELDS = .{
    "aperture_fstop",    "exposure_ev",        "light_pool_intensity", "light_pool_pos",
    "background_color",  "cyclorama_inner",    "cyclorama_outer",      "bloom_intensity",
    "subpixel_strength", "glass_reflectivity", "chromatic_aberration", "axial_ca",
    "light_pool_color",  "light_pool_spread",
};

/// v0.4: a reusable grade/lighting preset that keyframes reference by id (`Keyframe.look`).
/// Layering: base stage settings, then the named look, then the keyframe's own `overrides`.
pub const NamedLook = struct {
    id: []const u8,
    aperture_fstop: ?f32 = null,
    exposure_ev: ?f32 = null,
    light_pool_intensity: ?f32 = null,
    light_pool_pos: ?[3]f32 = null,
    background_color: ?[3]f32 = null,
    cyclorama_inner: ?[3]f32 = null,
    cyclorama_outer: ?[3]f32 = null,
    bloom_intensity: ?f32 = null,
    subpixel_strength: ?f32 = null,
    glass_reflectivity: ?f32 = null,
    chromatic_aberration: ?f32 = null,
    axial_ca: ?f32 = null,
    /// v0.5: key softbox color and size.
    light_pool_color: ?[3]f32 = null,
    light_pool_spread: ?[2]f32 = null,
};

pub const Keyframe = struct {
    id: []const u8,
    t_sec: f64,
    easing: []const u8 = "ease_in_out",
    bezier: ?[4]f32 = null,
    camera: CameraPose,
    overrides: ?KeyframeOverrides = null,
    /// v0.4: id of a `Stage.looks` entry applied underneath `overrides`.
    look: ?[]const u8 = null,
};

pub const ObjectPose = struct {
    position: [3]f32 = .{ 0.0, 0.0, 0.0 },
    /// Right-handed Euler angles in degrees `[rx, ry, rz]` (pitch X, yaw Y, roll Z),
    /// composed as `M = T(position) * Ry(ry) * Rx(rx) * Rz(rz)`.
    rotation_deg: [3]f32 = .{ 0.0, 0.0, 0.0 },
    /// v0.4: sub-rectangle `[u0, v0, u1, v1]` of the source shown on the panel.
    uv_rect: ?[4]f32 = null,
    /// v0.4: surface coverage multiplier in `[0, 1]`.
    opacity: ?f32 = null,
    /// v0.4: brightness of the panel's own light in stops, `[-8, 8]`. Glass reflections and the
    /// bezel keep their level. World-space objects only.
    exposure_ev: ?f32 = null,
};

pub const ObjectKeyframe = struct {
    id: []const u8,
    t_sec: f64,
    easing: []const u8 = "ease_in_out",
    bezier: ?[4]f32 = null,
    pose: ObjectPose,
};

pub const ObjectSurfaceOverrides = struct {
    virtual_resolution: ?[2]u32 = null,
    subpixel_layout: ?[]const u8 = null,
    subpixel_strength: ?f32 = null,
    subpixel_peak: ?f32 = null,
    pixel_gap: ?f32 = null,
    glass_reflectivity: ?f32 = null,
    glass_roughness: ?f32 = null,
    light_pool_intensity: ?f32 = null,
    alpha_mode: ?[]const u8 = null,
    mask: ?[]const u8 = null,
};

pub const StageObject = struct {
    id: []const u8,
    label: ?[]const u8 = null,
    pose: ObjectPose = .{},
    plane_width_m: ?f32 = null,
    corner_radius_px: ?f32 = null,
    bezel_mm: ?f32 = null,
    alpha_mode: ?[]const u8 = null,
    mask: ?[]const u8 = null,
    states: []const UiState = &.{},
    keyframes: []const ObjectKeyframe = &.{},
    surface: ?ObjectSurfaceOverrides = null,
    /// v0.4: default crop `[u0, v0, u1, v1]` when neither a keyframe nor `pose` sets one.
    uv_rect: ?[4]f32 = null,
    /// v0.4: default opacity when neither a keyframe nor `pose` sets one.
    opacity: ?f32 = null,
    /// v0.4: default panel exposure when neither a keyframe nor `pose` sets one.
    exposure_ev: ?f32 = null,
    /// v0.4: overrides `stage.thickness_mm`. World-space, unshaped objects only.
    thickness_mm: ?f32 = null,
    /// v0.4: overrides `stage.glass_depth_mm`. World-space, unshaped objects only.
    glass_depth_mm: ?f32 = null,
    /// v0.4: `"world"` (default) or `"screen"`. Screen plates skip the 3D passes, DoF, bloom and
    /// grade: `pose.position` is `[cx, cy, z_order]` in viewport units (`0,0` centre, `+x` right,
    /// `+y` up, `1.0` = half the viewport), `plane_width_m` is a fraction of the viewport width
    /// (default `1.0`), and `pose.rotation_deg[2]` is a 2D roll.
    space: ?[]const u8 = null,

    pub fn effectiveSpace(self: *const StageObject) ObjectSpace {
        const sp = self.space orelse return .world;
        return ObjectSpace.fromString(sp) catch .world;
    }

    /// Screen plates default to `texture_alpha` so an RGBA overlay works without extra settings.
    pub fn effectiveAlphaMode(self: *const StageObject, base_surface: SurfaceSettings) AlphaMode {
        if (self.alpha_mode) |m| return AlphaMode.fromString(m) catch .opaque_mode;
        if (self.surface) |ov| {
            if (ov.alpha_mode) |m| return AlphaMode.fromString(m) catch .opaque_mode;
        }
        if (self.effectiveSpace() == .screen) return .texture_alpha;
        return base_surface.effectiveAlphaMode();
    }

    pub fn effectiveMask(self: *const StageObject, base_surface: SurfaceSettings) ?[]const u8 {
        if (self.mask) |m| return m;
        if (self.surface) |ov| {
            if (ov.mask) |m| return m;
        }
        // `surface.mask` cuts out the 3D panel; it never applies to screen plates.
        if (self.effectiveSpace() == .screen) return null;
        return base_surface.mask;
    }

    pub fn isShaped(self: *const StageObject, base_surface: SurfaceSettings) bool {
        return self.effectiveAlphaMode(base_surface) == .texture_alpha or self.effectiveMask(base_surface) != null;
    }

    pub fn effectivePlaneWidth(self: *const StageObject, base_stage: StageSettings) f32 {
        return self.plane_width_m orelse switch (self.effectiveSpace()) {
            .world => base_stage.plane_width_m,
            .screen => 1.0,
        };
    }

    /// Shaped objects and screen plates default to `0` corner radius unless explicitly specified
    /// on the object, so logos/glyphs aren't forced into a rounded rectangle.
    pub fn effectiveCornerRadiusPx(self: *const StageObject, base_stage: StageSettings, base_surface: SurfaceSettings) f32 {
        if (self.corner_radius_px) |cr| return cr;
        if (self.isShaped(base_surface) or self.effectiveSpace() == .screen) return 0.0;
        return base_stage.corner_radius_px;
    }

    /// Shaped objects default to `0` bezel unless explicitly specified on the object.
    pub fn effectiveBezelMm(self: *const StageObject, base_stage: StageSettings, base_surface: SurfaceSettings) f32 {
        if (self.bezel_mm) |bz| return bz;
        if (self.isShaped(base_surface)) return 0.0;
        return base_stage.bezel_mm;
    }

    fn canBeSlab(self: *const StageObject, base_surface: SurfaceSettings) bool {
        return self.effectiveSpace() == .world and !self.isShaped(base_surface);
    }

    pub fn effectiveThicknessMm(self: *const StageObject, base_stage: StageSettings, base_surface: SurfaceSettings) f32 {
        if (!self.canBeSlab(base_surface)) return 0.0;
        return self.thickness_mm orelse base_stage.thickness_mm orelse 0.0;
    }

    pub fn effectiveGlassDepthMm(self: *const StageObject, base_stage: StageSettings, base_surface: SurfaceSettings) f32 {
        if (!self.canBeSlab(base_surface)) return 0.0;
        return self.glass_depth_mm orelse base_stage.glass_depth_mm orelse 0.0;
    }

    pub fn effectiveSurface(self: *const StageObject, base: SurfaceSettings) SurfaceSettings {
        var out = base;
        if (self.surface) |ov| {
            if (ov.virtual_resolution) |v| out.virtual_resolution = v;
            if (ov.subpixel_layout) |v| out.subpixel_layout = v;
            if (ov.subpixel_strength) |v| out.subpixel_strength = v;
            if (ov.subpixel_peak) |v| out.subpixel_peak = v;
            if (ov.pixel_gap) |v| out.pixel_gap = v;
            if (ov.glass_reflectivity) |v| out.glass_reflectivity = v;
            if (ov.glass_roughness) |v| out.glass_roughness = v;
            if (ov.light_pool_intensity) |v| out.light_pool_intensity = v;
            if (ov.alpha_mode) |v| out.alpha_mode = v;
            if (ov.mask) |v| out.mask = v;
        }
        if (self.alpha_mode) |v| out.alpha_mode = v;
        if (self.mask) |v| out.mask = v;
        return out;
    }
};

pub const AudioProvenance = struct {
    tool: ?[]const u8 = null,
    prompt: ?[]const u8 = null,
    seed: ?u64 = null,
    sha256: ?[]const u8 = null,
};

pub const AudioTake = struct {
    id: []const u8,
    path: []const u8,
    provenance: ?AudioProvenance = null,
};

pub const WavSource = struct {
    path: []const u8,
    offset_sec: f64 = 0.0,
    loop: bool = false,
    takes: []const AudioTake = &.{},
    active_take: ?[]const u8 = null,
    provenance: ?AudioProvenance = null,
};

pub const HitVariation = struct {
    /// Uniform per-hit pitch jitter in +/- cents (`[0, 300]`).
    pitch_cents: f32 = 0.0,
    /// Uniform per-hit gain jitter in +/- dB (`[0, 6]`).
    gain_db: f32 = 0.0,
    /// Uniform per-hit stereo pan spread in +/- pan (`[0, 0.5]`, constant-power).
    pan: f32 = 0.0,
    /// Uniform per-hit decay jitter in +/- percent (`[0, 50]`).
    decay_pct: f32 = 0.0,
};

pub const HitSource = struct {
    at: []const []const u8 = &.{},
    voice: []const u8 = "click",
    wav_path: ?[]const u8 = null,
    decay_ms: f32 = 30.0,
    pitch_hz: f32 = 600.0,
    pitch_end_hz: f32 = 180.0,
    /// Optional deterministic seeded per-hit variation; omitted when null so existing stages stay byte-identical.
    variation: ?HitVariation = null,
    /// v0.4: starts each hit this many milliseconds early (`[0, 1500]`) so a riser or reverse swell
    /// peaks on its trigger. A hit that would start before the film starts at sample 0 instead.
    /// Reported hit times stay on the trigger.
    sync_ms: ?f32 = null,
};

pub const ToneSource = struct {
    wave: []const u8 = "saw",
    notes: []const []const u8 = &.{"A1"},
    /// v0.4: one target per entry of `notes`. Each voice glides from `notes[i]` to `end_notes[i]`
    /// over the tone's length, evenly in pitch.
    end_notes: ?[]const []const u8 = null,
    detune_cents: f32 = 6.0,
    start_sec: f64 = 0.0,
    end_sec: ?f64 = null,
    attack_sec: f32 = 0.25,
    release_sec: f32 = 1.2,
};

pub const NoiseSource = struct {
    color: []const u8 = "pink",
    start_sec: f64 = 0.0,
    end_sec: ?f64 = null,
    attack_sec: f32 = 0.15,
    release_sec: f32 = 0.5,
};

pub const AudioSource = union(enum) {
    wav: WavSource,
    hit: HitSource,
    tone: ToneSource,
    noise: NoiseSource,
};

pub const EqBand = struct {
    kind: []const u8 = "peak",
    freq_hz: f32 = 1000.0,
    gain_db: f32 = 0.0,
    q: f32 = 1.0,
};

pub const AudioRide = struct {
    param: []const u8,
    from: []const u8,
    /// Optional ride mode (`"absolute"` when omitted, or `"offset"`). Kept optional so existing
    /// v0.2 stages stay byte-identical when re-serialized without an explicit `"mode"` field.
    mode: ?[]const u8 = null,
    enabled: bool = true,
    in: [2]f32,
    out: [2]f32,
    curve: []const u8 = "lin",
    attack_sec: f32 = 0.15,
    release_sec: f32 = 0.60,

    pub fn effectiveMode(self: AudioRide) []const u8 {
        return self.mode orelse "absolute";
    }
};

pub const AudioStem = struct {
    id: []const u8,
    label: ?[]const u8 = null,
    color: ?[]const u8 = null,
    source: AudioSource,
    highpass_hz: ?f32 = null,
    lowpass_hz: ?f32 = null,
    lowpass_q: f32 = 0.707,
    eq: []const EqBand = &.{},
    gain_db: f32 = 0.0,
    pan: f32 = 0.0,
    send: f32 = 0.0,
    mute: bool = false,
    rides: []const AudioRide = &.{},
};

pub const NoiseIrSpec = struct {
    rt60_sec: f32 = 5.5,
    predelay_ms: f32 = 12.0,
    damping_hz: f32 = 4500.0,
};

pub const ReverbIr = union(enum) {
    noise: NoiseIrSpec,
    wav: []const u8,
};

pub const AudioReverb = struct {
    ir: ReverbIr = .{ .noise = .{} },
    return_db: f32 = -3.0,
};

pub const AudioMaster = struct {
    normalize: bool = true,
    target_lufs: f32 = -16.0,
    gain_db: f32 = 0.0,
    ceiling_dbtp: f32 = -1.5,
    highpass_hz: f32 = 22.0,
    fade_out_sec: f32 = 0.0,
};

pub const AudioSpec = struct {
    // Legacy v0.1 single-bed fields (preserved verbatim for v0.1 round-trip)
    path: ?[]const u8 = null,
    offset_sec: ?f64 = null,
    gain_db: ?f32 = null,
    beats_sec: ?[]const f64 = null,

    // v0.2 multi-stem fields
    master: ?AudioMaster = null,
    reverb: ?AudioReverb = null,
    stems: ?[]const AudioStem = null,

    pub fn isMultiStem(self: *const AudioSpec) bool {
        return self.stems != null;
    }

    pub fn legacyOffsetSec(self: *const AudioSpec) f64 {
        return self.offset_sec orelse 0.0;
    }

    pub fn legacyGainDb(self: *const AudioSpec) f32 {
        return self.gain_db orelse 0.0;
    }

    pub fn legacyBeats(self: *const AudioSpec) []const f64 {
        return self.beats_sec orelse &.{};
    }
};

pub const CueExpect = struct {
    state_id: ?[]const u8 = null,
    stem_id: ?[]const u8 = null,
    focus_uv: ?[2]f32 = null,
    luma_delta_min: ?f32 = null,
    tol_ms: f64 = 34.0,
};

pub const Cue = struct {
    id: []const u8,
    label: ?[]const u8 = null,
    t_sec: f64,
    kind: []const u8,
    expect: ?CueExpect = null,
};

/// One element captured as its own layer by `dolly capture` / `dolly retake`.
pub const CaptureLayerSpec = struct {
    id: []const u8,
    selector: []const u8,
    z_lift_m: f32 = 0.06,
    /// `"crop"` (sub-rectangle of the page) or `"rgba"` (isolated transparent capture).
    mode: ?[]const u8 = null,
};

/// v0.4: how the stage's media was captured, so `dolly retake` can repeat it.
/// Holds recipe settings only. Never add cookies, tokens, headers or storage-state contents here:
/// `stage.json` is committed to git. Validation rejects URLs with embedded credentials.
pub const CaptureSpec = struct {
    url: []const u8,
    script: ?[]const u8 = null,
    clip_id: ?[]const u8 = null,
    width: u32 = 1280,
    height: u32 = 720,
    scale: u32 = 3,
    wait_ms: ?u32 = null,
    fps: ?u32 = null,
    cursor: bool = false,
    foley: bool = false,
    clock: []const u8 = "virtual",
    clip_codec: []const u8 = "png",
    use_gpu: bool = false,
    color_scheme: ?[]const u8 = null,
    locale: ?[]const u8 = null,
    timezone: ?[]const u8 = null,
    transparent: bool = false,
    layers: ?[]const CaptureLayerSpec = null,
};

/// v0.4: a named region of captured UI (usually a DOM element's box) in source texture UVs.
pub const StageAnchor = struct {
    id: []const u8,
    object_id: ?[]const u8 = null,
    selector: ?[]const u8 = null,
    /// `[u0, v0, u1, v1]` in `[0, 1]`, `v = 0` at the top.
    uv_bounds: [4]f32,
    t_sec: ?f64 = null,
};

pub const Stage = struct {
    schema_version: []const u8 = SCHEMA_VERSION,
    meta: Meta = .{},
    stage: StageSettings = .{},
    lens: LensSettings = .{},
    surface: SurfaceSettings = .{},
    film: FilmSettings = .{},
    states: []const UiState = &.{},
    /// Optional v0.3 multi-object scene list. Kept optional (`null` by default) so untouched
    /// v0.1/v0.2 single-plane stages stay byte-identical on re-serialization.
    objects: ?[]const StageObject = null,
    keyframes: []const Keyframe = &.{},
    audio: ?AudioSpec = null,
    cues: []const Cue = &.{},
    /// Optional v0.4 sections. Like `objects`, omitted from older stages on re-serialization.
    looks: ?[]const NamedLook = null,
    capture: ?CaptureSpec = null,
    anchors: ?[]const StageAnchor = null,

    pub fn findObjectIndex(self: *const Stage, id: []const u8) ?usize {
        const objs = self.objects orelse return null;
        for (objs, 0..) |*obj, i| {
            if (std.mem.eql(u8, obj.id, id)) return i;
        }
        return null;
    }

    pub fn findLook(self: *const Stage, id: []const u8) ?*const NamedLook {
        const looks = self.looks orelse return null;
        for (looks) |*lk| {
            if (std.mem.eql(u8, lk.id, id)) return lk;
        }
        return null;
    }

    /// The keyframe's `overrides` with every unset look field filled from its named look.
    /// Returns plain `overrides` when the keyframe references no look.
    pub fn effectiveOverrides(self: *const Stage, kf: *const Keyframe) KeyframeOverrides {
        var ov = kf.overrides orelse KeyframeOverrides{};
        const look = self.findLook(kf.look orelse return ov) orelse return ov;
        inline for (LOOK_FIELDS) |name| {
            if (@field(ov, name) == null) @field(ov, name) = @field(look, name);
        }
        return ov;
    }

    pub fn hasObjects(self: *const Stage) bool {
        return if (self.objects) |objs| objs.len > 0 else false;
    }

    /// Returns the primary object's state list: top-level `states` when non-empty, otherwise
    /// `objects[0].states` for multi-object stages that omit root `states`.
    pub fn primaryStates(self: *const Stage) []const UiState {
        if (self.states.len > 0) return self.states;
        if (self.objects) |objs| {
            if (objs.len > 0) return objs[0].states;
        }
        return &.{};
    }

    fn schemaVersionRank(v: []const u8) u8 {
        if (std.mem.eql(u8, v, SCHEMA_VERSION_V5)) return 5;
        if (std.mem.eql(u8, v, SCHEMA_VERSION_V4)) return 4;
        if (std.mem.eql(u8, v, SCHEMA_VERSION_V3)) return 3;
        if (std.mem.eql(u8, v, SCHEMA_VERSION_V2)) return 2;
        return 1;
    }

    /// Monotonically upgrades `schema_version` to at least `min_version` without ever downgrading
    /// a newer stage (e.g. an audio edit on a v0.3 multi-object stage stays v0.3).
    pub fn promoteSchemaVersion(self: *Stage, min_version: []const u8) void {
        if (schemaVersionRank(self.schema_version) < schemaVersionRank(min_version)) {
            self.schema_version = min_version;
        }
    }

    /// True when any field that only schema v0.5 defines is set.
    pub fn usesV5Fields(self: *const Stage) bool {
        const lens = &self.lens;
        if (lens.focus_window != null or lens.focus_interp != null or lens.handheld_amount != null or
            lens.handheld_freq_hz != null or lens.tilt_deg != null or lens.tilt_align_object != null or
            lens.bokeh_anamorphic != null or lens.iris_blades != null or lens.iris_rotation_deg != null or
            lens.cats_eye != null) return true;
        const film = &self.film;
        if (film.shoulder_mode != null or film.hdr_transfer != null or film.hdr_paper_white_nits != null) return true;
        for (self.looks orelse &.{}) |*lk| {
            if (lk.light_pool_color != null or lk.light_pool_spread != null) return true;
        }
        for (self.keyframes) |*kf| {
            if (kf.camera.through != null) return true;
            const ov = kf.overrides orelse continue;
            if (ov.light_pool_color != null or ov.light_pool_spread != null or ov.focus_window != null) return true;
        }
        return false;
    }

    /// Promotes to v0.5 when the stage uses a v0.5 field, and otherwise leaves the version alone.
    /// Call it after an edit, never on load or on a plain save.
    pub fn ensureV5(self: *Stage) void {
        if (self.usesV5Fields()) self.promoteSchemaVersion(SCHEMA_VERSION_V5);
    }

    fn isFiniteVec2(v: [2]f32) bool {
        return std.math.isFinite(v[0]) and std.math.isFinite(v[1]);
    }

    fn isFiniteVec3(v: [3]f32) bool {
        return std.math.isFinite(v[0]) and std.math.isFinite(v[1]) and std.math.isFinite(v[2]);
    }

    fn isFiniteOptF32(v: ?f32) bool {
        return if (v) |x| std.math.isFinite(x) else true;
    }

    fn isFiniteOptF64(v: ?f64) bool {
        return if (v) |x| std.math.isFinite(x) else true;
    }

    fn validateUvRect(r: [4]f32) !void {
        for (r) |v| {
            if (!std.math.isFinite(v)) return error.NonFiniteParameter;
            if (v < 0.0 or v > 1.0) return error.InvalidUvRect;
        }
        if (r[2] <= r[0] or r[3] <= r[1]) return error.InvalidUvRect;
    }

    fn validateCropAndOpacity(uv_rect: ?[4]f32, opacity: ?f32) !void {
        if (uv_rect) |r| try validateUvRect(r);
        if (opacity) |o| {
            if (!std.math.isFinite(o)) return error.NonFiniteParameter;
            if (o < 0.0 or o > 1.0) return error.InvalidOpacity;
        }
    }

    fn validateObjectExposure(ev: ?f32) !void {
        const v = ev orelse return;
        if (!std.math.isFinite(v)) return error.NonFiniteParameter;
        if (@abs(v) > MAX_OBJECT_EXPOSURE_EV) return error.InvalidObjectExposure;
    }

    /// Strict scientific pitch notation: `A`-`G`, optional `#`/`b`, octave `-1`..`9`, MIDI 0..127.
    /// (`audio/sources.parseNoteHz` maps anything it can't read to 55 Hz.)
    pub fn isValidNote(note: []const u8) bool {
        if (note.len < 2) return false;
        const semi: i32 = switch (std.ascii.toUpper(note[0])) {
            'C' => 0,
            'D' => 2,
            'E' => 4,
            'F' => 5,
            'G' => 7,
            'A' => 9,
            'B' => 11,
            else => return false,
        };
        const acc: i32 = switch (note[1]) {
            '#' => 1,
            'b' => -1,
            else => 0,
        };
        const oct = note[if (acc == 0) 1 else 2..];
        const octave: i32 = if (std.mem.eql(u8, oct, "-1"))
            -1
        else if (oct.len == 1 and std.ascii.isDigit(oct[0]))
            oct[0] - '0'
        else
            return false;
        const midi = (octave + 1) * 12 + semi + acc;
        return midi >= 0 and midi <= 127;
    }

    fn validateStates(states: []const UiState) !void {
        for (states, 0..) |st, i| {
            _ = try TransitionKind.fromString(st.transition.type);
            if (!std.math.isFinite(st.transition.duration_sec) or st.transition.duration_sec < 0.0) return error.NonFiniteParameter;
            if (!std.math.isFinite(st.t_sec) or st.t_sec < 0.0) return error.NegativeTimestamp;
            if (i > 0 and st.t_sec < states[i - 1].t_sec) return error.UnsortedStates;
            if (!isFiniteOptF64(st.in_sec) or !isFiniteOptF64(st.rate)) return error.NonFiniteParameter;
            if (st.in_sec) |v| if (v < 0.0) return error.InvalidStateInSec;
            if (st.rate) |v| if (v <= 0.0 or v > MAX_STATE_RATE) return error.InvalidStateRate;
        }
    }

    /// Focus needs a depth, so it can only target an object in the 3D scene.
    fn validateFocusObject(self: *const Stage, focus_object: ?[]const u8) !void {
        const id = focus_object orelse return;
        const idx = self.findObjectIndex(id) orelse return error.UnknownFocusObject;
        if (self.objects.?[idx].effectiveSpace() == .screen) return error.FocusObjectIsScreenSpace;
    }

    /// Shared check for `NamedLook` and the same fields of `KeyframeOverrides`.
    fn validateLookFields(v: anytype) !void {
        inline for (LOOK_FIELDS) |name| {
            if (@field(v, name)) |val| {
                const ok = switch (@TypeOf(val)) {
                    [3]f32 => isFiniteVec3(val),
                    [2]f32 => isFiniteVec2(val),
                    else => std.math.isFinite(val),
                };
                if (!ok) return error.NonFiniteParameter;
            }
        }
        if (v.light_pool_color) |c| {
            if (c[0] < 0.0 or c[1] < 0.0 or c[2] < 0.0) return error.InvalidLightColor;
        }
        if (v.light_pool_spread) |sp| {
            if (sp[0] <= 0.0 or sp[1] <= 0.0) return error.InvalidLightSpread;
        }
    }

    fn validateCapture(cap: *const CaptureSpec) !void {
        if (cap.url.len == 0) return error.InvalidCaptureUrl;
        // `scheme://user:pass@host` would commit a credential to git.
        if (std.mem.find(u8, cap.url, "://")) |sep| {
            const rest = cap.url[sep + 3 ..];
            const end = std.mem.findAny(u8, rest, "/?#") orelse rest.len;
            if (std.mem.findScalar(u8, rest[0..end], '@') != null) return error.CaptureUrlHasCredentials;
        }
        if (cap.width == 0 or cap.height == 0) return error.InvalidCaptureSize;
        if (cap.fps) |f| _ = try validateFps(f);
        if (!std.mem.eql(u8, cap.clock, "virtual") and !std.mem.eql(u8, cap.clock, "realtime")) return error.InvalidClock;
        if (!std.mem.eql(u8, cap.clip_codec, "png") and !std.mem.eql(u8, cap.clip_codec, "libx264rgb")) return error.InvalidClipCodec;
        if (cap.layers) |layers| {
            for (layers, 0..) |*ly, i| {
                if (ly.id.len == 0) return error.EmptyCaptureLayerId;
                if (ly.selector.len == 0) return error.EmptyCaptureLayerSelector;
                for (layers[0..i]) |*prev| {
                    if (std.mem.eql(u8, prev.id, ly.id)) return error.DuplicateCaptureLayerId;
                }
                if (!std.math.isFinite(ly.z_lift_m)) return error.NonFiniteParameter;
                if (ly.mode) |m| {
                    if (!std.mem.eql(u8, m, "crop") and !std.mem.eql(u8, m, "rgba")) return error.InvalidCaptureLayerMode;
                }
            }
        }
    }

    fn validateAnchors(self: *const Stage, anchors: []const StageAnchor) !void {
        for (anchors, 0..) |*an, i| {
            if (an.id.len == 0) return error.EmptyAnchorId;
            for (anchors[0..i]) |*prev| {
                if (std.mem.eql(u8, prev.id, an.id)) return error.DuplicateAnchorId;
            }
            if (an.object_id) |oid| {
                if (self.findObjectIndex(oid) == null) return error.UnknownAnchorObject;
            }
            try validateUvRect(an.uv_bounds);
            if (an.t_sec) |t| {
                if (!std.math.isFinite(t) or t < 0.0) return error.NegativeTimestamp;
            }
        }
    }

    pub fn validate(self: *const Stage) !void {
        if (!std.mem.eql(u8, self.schema_version, SCHEMA_VERSION) and
            !std.mem.eql(u8, self.schema_version, SCHEMA_VERSION_V2) and
            !std.mem.eql(u8, self.schema_version, SCHEMA_VERSION_V3) and
            !std.mem.eql(u8, self.schema_version, SCHEMA_VERSION_V4) and
            !std.mem.eql(u8, self.schema_version, SCHEMA_VERSION_V5))
        {
            return error.UnsupportedSchemaVersion;
        }
        _ = try validateFps(self.meta.fps);
        try validateDuration(self.meta.duration_sec);
        if (self.meta.resolution[0] < 320 or self.meta.resolution[1] < 240) {
            return error.InvalidResolution;
        }
        if (!isFiniteVec3(self.stage.background_color) or !isFiniteVec3(self.stage.cyclorama_inner) or
            !isFiniteVec3(self.stage.cyclorama_outer) or !std.math.isFinite(self.stage.plane_width_m) or
            self.stage.plane_width_m <= 0.0 or !std.math.isFinite(self.stage.bezel_mm) or
            !std.math.isFinite(self.stage.corner_radius_px) or
            !std.math.isFinite(self.lens.focal_length_mm) or !std.math.isFinite(self.lens.aperture_fstop) or
            !std.math.isFinite(self.lens.focus_distance_m) or !std.math.isFinite(self.lens.max_coc_px) or
            !std.math.isFinite(self.surface.subpixel_strength) or !std.math.isFinite(self.surface.subpixel_peak) or
            !std.math.isFinite(self.surface.pixel_gap) or !std.math.isFinite(self.surface.glass_reflectivity) or
            !std.math.isFinite(self.surface.glass_roughness) or !std.math.isFinite(self.surface.light_pool_intensity) or
            !isFiniteVec3(self.surface.light_pool_pos) or !isFiniteVec2(self.surface.light_pool_spread) or
            !isFiniteVec3(self.surface.light_pool_color) or
            !std.math.isFinite(self.film.bloom_intensity) or !std.math.isFinite(self.film.bloom_threshold) or
            !std.math.isFinite(self.film.bloom_radius) or !std.math.isFinite(self.film.exposure_ev) or
            !std.math.isFinite(self.film.highlight_shoulder) or !std.math.isFinite(self.film.vignette) or
            !std.math.isFinite(self.film.grain_amount) or !std.math.isFinite(self.film.grain_size) or
            !std.math.isFinite(self.film.chromatic_aberration) or !std.math.isFinite(self.film.axial_ca))
        {
            return error.NonFiniteParameter;
        }
        if (!isFiniteOptF32(self.film.shutter_angle_deg) or !isFiniteOptF32(self.surface.light_pool_roll_deg)) {
            return error.NonFiniteParameter;
        }
        try self.stage.validateLighting();
        try validateSlab(self.stage.thickness_mm, self.stage.glass_depth_mm);
        try self.film.validateV4();
        try self.film.validateV5();
        try self.lens.validateV5();
        if (self.film.shutter_angle_deg) |angle| {
            if (angle < 0.0 or angle > 360.0) return error.InvalidShutterAngle;
        }
        if (self.film.shutter_samples) |samples| {
            if (samples < 1 or samples > FilmSettings.MAX_SHUTTER_SAMPLES) return error.InvalidShutterSamples;
        }
        _ = try BackgroundMode.fromString(self.stage.background_mode);
        _ = try SubpixelLayout.fromString(self.surface.subpixel_layout);
        if (self.lens.overscan_px) |ov| {
            switch (ov) {
                .auto => {},
                .px => |v| {
                    if (!std.math.isFinite(v)) return error.NonFiniteParameter;
                    if (v < 0.0 or v > 96.0) return error.InvalidOverscan;
                },
            }
        }
        if (self.surface.alpha_mode) |am| _ = try AlphaMode.fromString(am);
        if (self.surface.mask) |m| {
            if (m.len == 0) return error.InvalidMaskPath;
        }
        if (self.objects) |objs| {
            if (objs.len == 0) return error.EmptyObjects;
            if (objs.len > MAX_OBJECTS) return error.TooManyObjects;
            for (objs, 0..) |obj, oi| {
                if (obj.id.len == 0) return error.EmptyObjectId;
                for (objs[0..oi]) |prev| {
                    if (std.mem.eql(u8, prev.id, obj.id)) return error.DuplicateObjectId;
                }
                if (!isFiniteVec3(obj.pose.position) or !isFiniteVec3(obj.pose.rotation_deg)) {
                    return error.NonFiniteParameter;
                }
                if (obj.plane_width_m) |pw| {
                    if (!std.math.isFinite(pw) or pw <= 0.0) return error.InvalidObjectSize;
                }
                if (obj.corner_radius_px) |cr| {
                    if (!std.math.isFinite(cr) or cr < 0.0) return error.NonFiniteParameter;
                }
                if (obj.bezel_mm) |bz| {
                    if (!std.math.isFinite(bz) or bz < 0.0) return error.NonFiniteParameter;
                }
                try validateSlab(obj.thickness_mm, obj.glass_depth_mm);
                if (obj.space) |sp| _ = try ObjectSpace.fromString(sp);
                try validateCropAndOpacity(obj.uv_rect, obj.opacity);
                try validateCropAndOpacity(obj.pose.uv_rect, obj.pose.opacity);
                try validateObjectExposure(obj.exposure_ev);
                try validateObjectExposure(obj.pose.exposure_ev);
                if (obj.alpha_mode) |am| _ = try AlphaMode.fromString(am);
                if (obj.mask) |m| {
                    if (m.len == 0) return error.InvalidMaskPath;
                }
                if (obj.surface) |ov| {
                    if (ov.virtual_resolution) |vr| {
                        if (vr[0] == 0 or vr[1] == 0) return error.InvalidResolution;
                    }
                    if (ov.subpixel_layout) |sl| _ = try SubpixelLayout.fromString(sl);
                    if (ov.alpha_mode) |am| _ = try AlphaMode.fromString(am);
                    if (ov.mask) |m| {
                        if (m.len == 0) return error.InvalidMaskPath;
                    }
                    if (!isFiniteOptF32(ov.subpixel_strength) or !isFiniteOptF32(ov.subpixel_peak) or
                        !isFiniteOptF32(ov.pixel_gap) or !isFiniteOptF32(ov.glass_reflectivity) or
                        !isFiniteOptF32(ov.glass_roughness) or !isFiniteOptF32(ov.light_pool_intensity))
                    {
                        return error.NonFiniteParameter;
                    }
                }
                if (obj.states.len == 0) return error.NoStates;
                try validateStates(obj.states);
                for (obj.keyframes, 0..) |okf, ki| {
                    if (okf.id.len == 0) return error.EmptyKeyframeId;
                    for (obj.keyframes[0..ki]) |prev_kf| {
                        if (std.mem.eql(u8, prev_kf.id, okf.id)) return error.DuplicateKeyframeId;
                    }
                    _ = try EasingKind.fromString(okf.easing);
                    if (!std.math.isFinite(okf.t_sec) or okf.t_sec < 0.0) return error.NegativeTimestamp;
                    if (ki > 0 and okf.t_sec < obj.keyframes[ki - 1].t_sec) return error.UnsortedKeyframes;
                    if (!isFiniteVec3(okf.pose.position) or !isFiniteVec3(okf.pose.rotation_deg)) {
                        return error.NonFiniteParameter;
                    }
                    try validateCropAndOpacity(okf.pose.uv_rect, okf.pose.opacity);
                    try validateObjectExposure(okf.pose.exposure_ev);
                    if (okf.bezier) |bz| {
                        for (bz) |v| if (!std.math.isFinite(v)) return error.NonFiniteParameter;
                    }
                }
            }
        } else if (self.states.len == 0) {
            return error.NoStates;
        }
        if (self.keyframes.len == 0) return error.NoKeyframes;
        try validateStates(self.states);
        try self.validateFocusObject(self.lens.focus_object);
        if (self.looks) |looks| {
            for (looks, 0..) |*lk, i| {
                if (lk.id.len == 0) return error.EmptyLookId;
                for (looks[0..i]) |*prev| {
                    if (std.mem.eql(u8, prev.id, lk.id)) return error.DuplicateLookId;
                }
                try validateLookFields(lk);
            }
        }
        if (self.capture) |*cap| try validateCapture(cap);
        if (self.anchors) |anchors| try self.validateAnchors(anchors);
        for (self.keyframes, 0..) |kf, i| {
            const ease_kind = try EasingKind.fromString(kf.easing);
            if (!std.math.isFinite(kf.t_sec) or kf.t_sec < 0.0) return error.NegativeTimestamp;
            if (i > 0 and kf.t_sec < self.keyframes[i - 1].t_sec) return error.UnsortedKeyframes;
            if (!isFiniteVec3(kf.camera.position) or !isFiniteVec3(kf.camera.target) or
                !std.math.isFinite(kf.camera.roll_deg) or !isFiniteOptF32(kf.camera.fov_deg))
            {
                return error.NonFiniteParameter;
            }
            if (kf.bezier) |bz| {
                if (ease_kind == .hold) return error.BezierOnHold;
                for (bz) |v| if (!std.math.isFinite(v)) return error.NonFiniteParameter;
            }
            if (kf.look) |id| {
                if (self.findLook(id) == null) return error.UnknownLookId;
            }
            if (kf.overrides) |ov| {
                if (!isFiniteOptF32(ov.focus_distance_m)) return error.NonFiniteParameter;
                if (ov.focus_point_uv) |uv| if (!isFiniteVec2(uv)) return error.NonFiniteParameter;
                try validateLookFields(ov);
                try self.validateFocusObject(ov.focus_object);
                try validateFocusWindow(ov.focus_window);
            }
        }
        for (self.cues) |cue| {
            if (!std.math.isFinite(cue.t_sec) or cue.t_sec < 0.0) return error.NegativeTimestamp;
            if (cue.expect) |ex| {
                if (!std.math.isFinite(ex.tol_ms) or ex.tol_ms < 0.0 or !isFiniteOptF32(ex.luma_delta_min)) {
                    return error.NonFiniteParameter;
                }
                if (ex.focus_uv) |uv| if (!isFiniteVec2(uv)) return error.NonFiniteParameter;
            }
        }
        if (self.audio) |aud| {
            try validateAudio(&aud);
            for (aud.stems orelse &.{}) |stem| {
                for (stem.rides) |ride| {
                    const src = try @import("../audio/modulation.zig").RideSource.fromString(ride.from);
                    if (src == .object and self.findObjectIndex(src.object.id) == null) return error.UnknownRideObject;
                }
            }
        }
    }

    fn validateAudio(aud: *const AudioSpec) !void {
        if (!isFiniteOptF64(aud.offset_sec) or !isFiniteOptF32(aud.gain_db)) {
            return error.NonFiniteParameter;
        }
        if (aud.offset_sec) |off| {
            if (@abs(off) > 3600.0) return error.NonFiniteParameter;
        }
        if (aud.beats_sec) |beats| {
            for (beats) |b| if (!std.math.isFinite(b) or b < 0.0) return error.NonFiniteParameter;
        }
        if (aud.reverb) |rev| {
            if (!std.math.isFinite(rev.return_db)) return error.NonFiniteParameter;
            switch (rev.ir) {
                .noise => |n| {
                    if (!std.math.isFinite(n.rt60_sec) or n.rt60_sec <= 0.0 or
                        !std.math.isFinite(n.predelay_ms) or n.predelay_ms < 0.0 or
                        !std.math.isFinite(n.damping_hz) or n.damping_hz <= 0.0)
                    {
                        return error.NonFiniteParameter;
                    }
                },
                .wav => {},
            }
        }
        if (aud.stems) |stems| {
            if (stems.len > 16) return error.TooManyAudioStems;
            for (stems) |st| {
                if (st.id.len == 0) return error.EmptyStemId;
                if (!std.math.isFinite(st.gain_db) or !std.math.isFinite(st.pan) or !std.math.isFinite(st.send) or
                    !isFiniteOptF32(st.highpass_hz) or !isFiniteOptF32(st.lowpass_hz) or !std.math.isFinite(st.lowpass_q))
                {
                    return error.NonFiniteParameter;
                }
                if (st.eq.len > 3) return error.TooManyEqBands;
                for (st.eq) |band| {
                    if (!std.math.isFinite(band.freq_hz) or !std.math.isFinite(band.gain_db) or !std.math.isFinite(band.q)) {
                        return error.NonFiniteParameter;
                    }
                }
                switch (st.source) {
                    .wav => |w| {
                        if (!std.math.isFinite(w.offset_sec) or @abs(w.offset_sec) > 3600.0) return error.NonFiniteParameter;
                        if (w.takes.len > 8) return error.TooManyAudioTakes;
                    },
                    .hit => |h| {
                        _ = try HitVoice.fromString(h.voice);
                        if (!std.math.isFinite(h.decay_ms) or h.decay_ms <= 0.0 or
                            !std.math.isFinite(h.pitch_hz) or !std.math.isFinite(h.pitch_end_hz))
                        {
                            return error.NonFiniteParameter;
                        }
                        if (h.sync_ms) |ms| {
                            if (!std.math.isFinite(ms)) return error.NonFiniteParameter;
                            if (ms < 0.0 or ms > MAX_HIT_SYNC_MS) return error.InvalidHitSync;
                        }
                        if (h.variation) |v| {
                            if (!std.math.isFinite(v.pitch_cents) or v.pitch_cents < 0.0 or v.pitch_cents > 300.0 or
                                !std.math.isFinite(v.gain_db) or v.gain_db < 0.0 or v.gain_db > 6.0 or
                                !std.math.isFinite(v.pan) or v.pan < 0.0 or v.pan > 0.5 or
                                !std.math.isFinite(v.decay_pct) or v.decay_pct < 0.0 or v.decay_pct > 50.0)
                            {
                                return error.InvalidHitVariation;
                            }
                        }
                    },
                    .tone => |t| {
                        if (!std.math.isFinite(t.detune_cents) or !std.math.isFinite(t.start_sec) or
                            !isFiniteOptF64(t.end_sec) or !std.math.isFinite(t.attack_sec) or
                            !std.math.isFinite(t.release_sec) or t.attack_sec < 0.0 or t.release_sec < 0.0)
                        {
                            return error.NonFiniteParameter;
                        }
                        if (t.end_notes) |ends| {
                            if (ends.len != t.notes.len) return error.EndNotesLengthMismatch;
                            for (t.notes, ends) |from, to| {
                                if (!isValidNote(from) or !isValidNote(to)) return error.InvalidNote;
                            }
                        }
                    },
                    .noise => |n| {
                        if (!std.math.isFinite(n.start_sec) or !isFiniteOptF64(n.end_sec) or
                            !std.math.isFinite(n.attack_sec) or !std.math.isFinite(n.release_sec) or
                            n.attack_sec < 0.0 or n.release_sec < 0.0)
                        {
                            return error.NonFiniteParameter;
                        }
                    },
                }
                for (st.rides) |r| {
                    if (!isValidRideParam(r.param)) return error.InvalidRideParam;
                    if (!isValidRideSource(r.from)) return error.InvalidRideSource;
                    if (!isValidRideMode(r.effectiveMode())) return error.InvalidRideMode;
                    if (!isValidRideCurve(r.curve)) return error.InvalidRideCurve;
                    if (!std.math.isFinite(r.in[0]) or !std.math.isFinite(r.in[1]) or
                        !std.math.isFinite(r.out[0]) or !std.math.isFinite(r.out[1]) or
                        !std.math.isFinite(r.attack_sec) or !std.math.isFinite(r.release_sec))
                    {
                        return error.NonFiniteParameter;
                    }
                    if (std.mem.eql(u8, r.curve, "exp") and (r.out[0] <= 0.0 or r.out[1] <= 0.0)) {
                        return error.InvalidExpRideRange;
                    }
                }
            }
        } else if (aud.path == null) {
            return error.InvalidAudioSpec;
        }
        if (aud.master) |m| {
            if (!std.math.isFinite(m.target_lufs) or !std.math.isFinite(m.gain_db) or
                !std.math.isFinite(m.ceiling_dbtp) or !std.math.isFinite(m.highpass_hz) or
                !std.math.isFinite(m.fade_out_sec) or m.fade_out_sec < 0.0)
            {
                return error.InvalidAudioMaster;
            }
        }
    }

    pub fn isValidRideMode(m: []const u8) bool {
        return std.mem.eql(u8, m, "absolute") or std.mem.eql(u8, m, "offset");
    }

    pub fn isValidRideParam(p: []const u8) bool {
        return std.mem.eql(u8, p, "lowpass_hz") or
            std.mem.eql(u8, p, "highpass_hz") or
            std.mem.eql(u8, p, "gain_db") or
            std.mem.eql(u8, p, "pan") or
            std.mem.eql(u8, p, "send");
    }

    pub fn isValidRideSource(src: []const u8) bool {
        _ = @import("../audio/modulation.zig").RideSource.fromString(src) catch return false;
        return true;
    }

    pub fn isValidRideCurve(c: []const u8) bool {
        return std.mem.eql(u8, c, "lin") or
            std.mem.eql(u8, c, "exp") or
            std.mem.eql(u8, c, "db");
    }

    pub fn totalFrames(self: *const Stage) u64 {
        return totalFramesFor(self.meta.duration_sec, self.meta.fps);
    }

    /// Peak `|axial_ca|` across base `film.axial_ca`, keyframe overrides and the looks keyframes
    /// reference, so `"auto"` overscan covers the full timeline without mid-render FBO reallocation.
    pub fn maxAxialCa(self: *const Stage) f32 {
        var peak: f32 = if (std.math.isFinite(self.film.axial_ca)) @abs(self.film.axial_ca) else 0.0;
        for (self.keyframes) |*kf| {
            if (self.effectiveOverrides(kf).axial_ca) |a| {
                if (std.math.isFinite(a)) peak = @max(peak, @abs(a));
            }
        }
        return peak;
    }
};

/// Frames a film of `duration_sec` at `fps` renders: indices `0..<total`, frame `k` shown at
/// `k / fps`. Export, recording and the audio length (`wav.samplesForStage`) all derive from this.
pub fn totalFramesFor(duration_sec: f64, fps: u32) u64 {
    const raw = @round(duration_sec * @as(f64, @floatFromInt(fps)));
    return @max(@as(u64, 1), @as(u64, @intFromFloat(raw)));
}

/// Index of the first rendered frame whose time is at or after `t_sec` (the frame on which a
/// state switch or cue at `t_sec` first appears). The tolerance absorbs float noise in times
/// that sit exactly on a frame, such as 47/24.
fn firstFrameAtOrAfter(t_sec: f64, fps: u32) f64 {
    return @ceil(t_sec * @as(f64, @floatFromInt(fps)) - 1e-6);
}

/// Timeline items a duration would leave unplayable. Changing `meta.duration_sec` never retimes
/// anything, so `dolly meta` and MCP `set_meta` report these instead of silently dropping them.
pub const PastEnd = struct {
    /// Keyframes after the end (a keyframe exactly at the end is the normal terminal pose).
    keyframes: usize = 0,
    /// States (after the first) starting at or after the end: their frames are never drawn.
    states: usize = 0,
    /// Cues at or after the end: nothing can play or be verified there. Visual cues need a rendered
    /// frame; audio beats only need to fall before the audio ends (`film_end`).
    cues: usize = 0,
    /// Tone/noise stems ending after the end, or WAV/tone/noise stems starting at or after it.
    stem_ends: usize = 0,

    pub fn any(self: PastEnd) bool {
        return self.keyframes + self.states + self.cues + self.stem_ends > 0;
    }

    /// Stable machine-readable codes, one per non-empty category, in a fixed order.
    pub fn codes(self: PastEnd, buf: *[4][]const u8) []const []const u8 {
        var n: usize = 0;
        if (self.keyframes > 0) {
            buf[n] = "keyframes_past_end";
            n += 1;
        }
        if (self.states > 0) {
            buf[n] = "states_past_end";
            n += 1;
        }
        if (self.cues > 0) {
            buf[n] = "cues_past_end";
            n += 1;
        }
        if (self.stem_ends > 0) {
            buf[n] = "stem_ends_past_end";
            n += 1;
        }
        return buf[0..n];
    }
};

/// What a film of `duration_sec` at `fps` leaves unplayable, judged on the frame grid the renderer
/// uses (`totalFramesFor`): an item is past the end when no rendered frame reaches it, even if its
/// time is below `duration_sec`. Shared by `dolly meta` and MCP `set_meta`.
pub fn pastEnd(s: *const Stage, duration_sec: f64, fps: u32) PastEnd {
    const eps = 1e-9;
    const total: f64 = @floatFromInt(totalFramesFor(duration_sec, fps));
    // The rendered film (and its audio) ends at `total / fps`. Terminal items (the last keyframe,
    // a stem envelope's end) may sit at the declared duration even when rounding ends the film a
    // fraction of a frame earlier.
    const film_end = total / @as(f64, @floatFromInt(fps));
    const terminal_end = @max(duration_sec, film_end);
    var r = PastEnd{};
    for (s.keyframes) |kf| {
        if (kf.t_sec > terminal_end + eps) r.keyframes += 1;
    }
    for (s.states, 0..) |st, i| {
        if (i > 0 and firstFrameAtOrAfter(st.t_sec, fps) >= total) r.states += 1;
    }
    if (s.objects) |objs| {
        for (objs) |obj| {
            for (obj.states, 0..) |st, i| {
                if (i > 0 and firstFrameAtOrAfter(st.t_sec, fps) >= total) r.states += 1;
            }
            for (obj.keyframes) |okf| {
                if (okf.t_sec > terminal_end + eps) r.keyframes += 1;
            }
        }
    }
    for (s.cues) |c| {
        // An audio beat plays on the sample clock, which runs right up to `film_end`; every other
        // cue needs a rendered frame.
        const past = if (std.mem.eql(u8, c.kind, "audio_beat"))
            c.t_sec >= film_end - eps
        else
            firstFrameAtOrAfter(c.t_sec, fps) >= total;
        if (c.t_sec > 0.0 and past) r.cues += 1;
    }
    if (s.audio) |aud| {
        if (aud.stems) |stems| {
            for (stems) |st| {
                const late = switch (st.source) {
                    .tone => |tn| tn.start_sec >= film_end - eps or (if (tn.end_sec) |e| e > terminal_end + eps else false),
                    .noise => |ns| ns.start_sec >= film_end - eps or (if (ns.end_sec) |e| e > terminal_end + eps else false),
                    .wav => |wv| wv.offset_sec >= film_end - eps,
                    else => false,
                };
                if (late) r.stem_ends += 1;
            }
        }
    }
    return r;
}

/// `dolly meta` edits. Null fields are left alone.
pub const MetaEdit = struct {
    duration_sec: ?f64 = null,
    fps: ?u32 = null,
    seed: ?u32 = null,
    name: ?[]const u8 = null,
};

/// Applies `edit` to `s.meta` and returns whether any value actually changed. Callers save only
/// on `true`, so re-setting current values leaves `stage.json` (and an older schema) untouched.
pub fn applyMetaEdit(s: *Stage, edit: MetaEdit) bool {
    var changed = false;
    if (edit.duration_sec) |d| {
        if (d != s.meta.duration_sec) {
            s.meta.duration_sec = d;
            changed = true;
        }
    }
    if (edit.fps) |f| {
        if (f != s.meta.fps) {
            s.meta.fps = f;
            changed = true;
        }
    }
    if (edit.seed) |sd| {
        if (sd != s.meta.seed) {
            s.meta.seed = sd;
            changed = true;
        }
    }
    if (edit.name) |n| {
        if (!std.mem.eql(u8, n, s.meta.name)) {
            s.meta.name = n;
            changed = true;
        }
    }
    return changed;
}

pub const LoadedStage = struct {
    parsed: std.json.Parsed(Stage),

    pub fn stage(self: *const LoadedStage) *const Stage {
        return &self.parsed.value;
    }

    pub fn deinit(self: *LoadedStage) void {
        self.parsed.deinit();
    }
};

/// Every reader of `stage.json` stops here. `std.Io.Dir.readFileAlloc` refuses a file that reaches
/// its limit, so the largest stage Dolly can open is one byte smaller.
pub const MAX_STAGE_JSON_BYTES: usize = 8 * 1024 * 1024;

pub fn loadFromFile(allocator: std.mem.Allocator, path: []const u8) !LoadedStage {
    const io = safe_fs.defaultIo();
    const data = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(MAX_STAGE_JSON_BYTES));
    defer allocator.free(data);
    return loadFromSlice(allocator, data);
}

/// Parses and validates a `stage.json` document held in memory. The result owns every slice it
/// references, so `data` may be freed as soon as this returns.
pub fn loadFromSlice(allocator: std.mem.Allocator, data: []const u8) !LoadedStage {
    var parsed = try std.json.parseFromSlice(Stage, allocator, data, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = false,
    });
    errdefer parsed.deinit();
    try parsed.value.validate();
    return .{ .parsed = parsed };
}

/// Cross-process-safe atomic write using an exclusively created temp file (`O_EXCL | O_NOFOLLOW`),
/// rejecting existing symlink targets.
pub fn writeBytesAtomic(path: []const u8, bytes: []const u8) !void {
    try safe_fs.writeFileAtomicNoSymlink(path, bytes);
}

/// Serialises `s` exactly as `saveAtomic` writes it (caller owns the bytes). Does not validate,
/// so it is safe for undo snapshots of a stage that is mid-edit.
pub fn serializeAlloc(allocator: std.mem.Allocator, s: *const Stage) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();

    try std.json.Stringify.value(s.*, .{
        .whitespace = .indent_2,
        .emit_null_optional_fields = false,
    }, &out.writer);
    try out.writer.writeByte('\n');
    return try out.toOwnedSlice();
}

/// Never replaces `path` with a stage `loadFromFile` would refuse: an invalid one, or one that is
/// too big (`error.StageTooLarge`).
pub fn saveAtomic(allocator: std.mem.Allocator, path: []const u8, s: *const Stage) !void {
    try s.validate();
    if (std.Io.Dir.path.dirname(path)) |dir| {
        if (dir.len > 0) try safe_fs.ensureDirPath(dir);
    }
    const bytes = try serializeAlloc(allocator, s);
    defer allocator.free(bytes);
    if (bytes.len >= MAX_STAGE_JSON_BYTES) return error.StageTooLarge;
    try writeBytesAtomic(path, bytes);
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

const DEFAULT_SCORED_HITS_AT = [_][]const u8{ "every:0.5", "cue:palette_open" };
const DEFAULT_PULL_NOTES = [_][]const u8{ "A1", "A0" };
const DEFAULT_PULL_RIDES = [_]AudioRide{
    .{
        .param = "lowpass_hz",
        .from = "camera.speed",
        .enabled = true,
        .in = .{ 0.0, 2.5 },
        .out = .{ 75.0, 480.0 },
        .curve = "exp",
        .attack_sec = 0.28,
        .release_sec = 1.6,
    },
};

const DEFAULT_SCORED_STEMS = [_]AudioStem{
    .{
        .id = "ticks",
        .label = "Ticks",
        .color = "#C8D0DC",
        .source = .{ .hit = .{
            .at = &DEFAULT_SCORED_HITS_AT,
            .voice = "tick",
            .decay_ms = 32.0,
            .pitch_hz = 620.0,
            .pitch_end_hz = 180.0,
        } },
        .highpass_hz = 450.0,
        .gain_db = -8.0,
        .pan = 0.0,
        .send = 0.35,
    },
    .{
        .id = "pull",
        .label = "Pull",
        .color = "#E07A3D",
        .source = .{ .tone = .{
            .wave = "saw",
            .notes = &DEFAULT_PULL_NOTES,
            .detune_cents = 6.5,
            .start_sec = 0.0,
            .end_sec = 3.6,
            .attack_sec = 0.45,
            .release_sec = 1.2,
        } },
        .lowpass_hz = 90.0,
        .lowpass_q = 2.2,
        .gain_db = -5.5,
        .pan = 0.0,
        .send = 0.45,
        .rides = &DEFAULT_PULL_RIDES,
    },
    .{
        .id = "room_tone",
        .label = "Room Tone",
        .color = "#7EA396",
        .source = .{ .noise = .{
            .color = "pink",
            .start_sec = 0.0,
            .end_sec = 3.65,
            .attack_sec = 0.25,
            .release_sec = 0.5,
        } },
        .lowpass_hz = 320.0,
        .lowpass_q = 0.707,
        .gain_db = -22.0,
        .pan = 0.0,
        .send = 0.15,
    },
};

const DEFAULT_SCORED_CUES = [_]Cue{
    .{
        .id = "macro_entry",
        .label = "Macro Entry",
        .t_sec = 0.0,
        .kind = "marker",
    },
    .{
        .id = "palette_open",
        .label = "Command Palette",
        .t_sec = 2.0,
        .kind = "state_cut",
        .expect = .{
            .state_id = "palette",
            .luma_delta_min = 0.015,
            .tol_ms = 34.0,
        },
    },
    .{
        .id = "palette_tick",
        .label = "Palette Hit",
        .t_sec = 2.0,
        .kind = "audio_beat",
        .expect = .{
            .stem_id = "ticks",
            .tol_ms = 34.0,
        },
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

/// Generates a v0.2 preset complete with deterministic procedural stems (cue-locked ticks,
/// camera-ridden saw/sub pull, filtered room tone, and seeded room reverb) — zero binary WAVs.
pub fn makeScoredPreset(name: []const u8, preset: PresetKind) Stage {
    var s = makePreset(name, preset);
    s.schema_version = SCHEMA_VERSION_V2;
    s.cues = &DEFAULT_SCORED_CUES;
    s.audio = .{
        .master = .{
            .normalize = true,
            .target_lufs = -16.0,
            .gain_db = 0.0,
            .ceiling_dbtp = -1.5,
            .highpass_hz = 22.0,
            .fade_out_sec = 0.35,
        },
        .reverb = .{
            .ir = .{ .noise = .{
                .rt60_sec = 3.2,
                .predelay_ms = 12.0,
                .damping_hz = 4500.0,
            } },
            .return_db = -5.0,
        },
        .stems = &DEFAULT_SCORED_STEMS,
    };
    return s;
}

/// Rounds `t_sec` to the nearest frame boundary (`@round(t * fps) / fps`), like the studio's
/// keyframe snapping.
pub fn snapToFrameGrid(t_sec: f64, fps: f64) f64 {
    return @round(t_sec * fps) / fps;
}

pub const OwnedPresetStage = struct {
    arena: std.heap.ArenaAllocator,
    stage: Stage,

    pub fn deinit(self: *OwnedPresetStage) void {
        self.arena.deinit();
    }
};

/// Builds a preset (optionally scored) with an explicit `duration_sec` and/or `fps`, scaling
/// keyframe, state, cue, and procedural stem envelope times proportionally from the 4.0s default.
///
/// Scaled state, keyframe and cue times are snapped to the `fps` frame grid. Equal source times
/// (the palette state, `palette_rack`, `palette_open` and `palette_tick` all sit at 2.0 s) snap
/// identically, so the tick and the crossfade stay together. The terminal keyframe stays exactly
/// at `duration_sec`. `duration_sec` must be in `[MIN_INIT_DURATION_SEC, MAX_DURATION_SEC]`
/// (`MAX_SCORED_INIT_DURATION_SEC` when scored).
/// Without an explicit duration nothing is rescaled, so the default starter is byte-identical to
/// earlier releases.
pub fn makePresetWithOptions(
    allocator: std.mem.Allocator,
    name: []const u8,
    preset: PresetKind,
    scored: bool,
    duration_sec: ?f64,
    fps: ?u32,
) !OwnedPresetStage {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    var s = if (scored) makeScoredPreset(name, preset) else makePreset(name, preset);
    if (fps) |f| s.meta.fps = try validateFps(f);

    if (duration_sec) |dur| {
        try validateInitDuration(dur, scored);
        const base_dur = s.meta.duration_sec;
        if (@abs(dur - base_dur) > 1e-9) {
            const scale = dur / base_dur;
            const fps_f: f64 = @floatFromInt(s.meta.fps);
            const frame = 1.0 / fps_f;
            s.meta.duration_sec = dur;

            const states_copy = try a.dupe(UiState, s.states);
            for (states_copy, 0..) |*st, idx| {
                if (st.t_sec > 0.0) st.t_sec = @min(dur, snapToFrameGrid(st.t_sec * scale, fps_f));
                // Snapping must never stack two states on one frame.
                if (idx > 0 and st.t_sec <= states_copy[idx - 1].t_sec) st.t_sec = states_copy[idx - 1].t_sec + frame;
                if (st.t_sec >= dur) return error.InvalidDuration;
            }
            s.states = states_copy;

            const kfs_copy = try a.dupe(Keyframe, s.keyframes);
            for (kfs_copy, 0..) |*kf, idx| {
                const terminal = idx + 1 == kfs_copy.len and @abs(kf.t_sec - base_dur) < 1e-6;
                if (terminal) {
                    kf.t_sec = dur;
                } else if (kf.t_sec > 0.0) {
                    kf.t_sec = @min(dur, snapToFrameGrid(kf.t_sec * scale, fps_f));
                }
                if (idx > 0 and kf.t_sec <= kfs_copy[idx - 1].t_sec) {
                    if (terminal) return error.InvalidDuration;
                    kf.t_sec = kfs_copy[idx - 1].t_sec + frame;
                }
                if (kf.t_sec > dur) return error.InvalidDuration;
            }
            s.keyframes = kfs_copy;

            const cues_copy = try a.dupe(Cue, s.cues);
            for (cues_copy) |*c| {
                if (c.t_sec > 0.0) c.t_sec = @min(dur, snapToFrameGrid(c.t_sec * scale, fps_f));
            }
            s.cues = cues_copy;

            if (s.audio) |*aud| {
                if (aud.stems) |orig_stems| {
                    const stems_copy = try a.dupe(AudioStem, orig_stems);
                    for (stems_copy) |*st| {
                        switch (st.source) {
                            .tone => |*tn| {
                                if (tn.end_sec) |orig_end| {
                                    const tail_margin = @max(0.0, base_dur - orig_end);
                                    tn.end_sec = if (dur > tail_margin + 0.2) dur - tail_margin else orig_end * scale;
                                }
                            },
                            .noise => |*ns| {
                                if (ns.end_sec) |orig_end| {
                                    const tail_margin = @max(0.0, base_dur - orig_end);
                                    ns.end_sec = if (dur > tail_margin + 0.2) dur - tail_margin else orig_end * scale;
                                }
                            },
                            else => {},
                        }
                    }
                    aud.stems = stems_copy;
                }
            }
        }
    }

    try s.validate();
    return .{ .arena = arena, .stage = s };
}
