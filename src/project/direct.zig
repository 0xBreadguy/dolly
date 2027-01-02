//! `dolly direct`: compiles shots that name cues and UI subjects into ordinary `stage.json`
//! camera and object keyframes.
//!
//! A shot says "0.25 s after this click, frame that button at 55% of the picture height". The
//! compiler looks up when the cue is and where the button is right now, and solves the camera for
//! it. When a re-capture moves either one, running the same `shots.json` again lands on the new
//! time and place. The result is plain keyframes: nothing here runs at render time.
//!
//! Inputs: `stage.json`, the `.events.json` files written next to captured clips
//! (docs/capture-bundle.md) and `shots.json`, or `--auto` to plan the shots from the interactions.
const std = @import("std");
const stage_mod = @import("stage.zig");
const safe_fs = @import("safe_fs.zig");
const timeline_mod = @import("timeline.zig");
const edit_mod = @import("edit.zig");
const sample_assets = @import("sample_assets.zig");
const cam_mod = @import("../renderer/camera.zig");
const video_source = @import("../renderer/video_source.zig");
const audio_mod = @import("../audio/modulation.zig");

const Allocator = std.mem.Allocator;
const Vec3 = cam_mod.Vec3;
const Stage = stage_mod.Stage;
const StageObject = stage_mod.StageObject;
const EasingKind = stage_mod.EasingKind;

/// Subject name for the whole primary panel.
pub const WHOLE_FRAME = "@frame";
pub const DEFAULT_FILL: f32 = 0.55;
/// Object keyframes with this id prefix belong to the compiler and are rebuilt on every run.
const OWNED_PREFIX = "direct.";
/// Separates a captured keyframe's own id from the values an action replaced (see `Restored`).
const WAS_MARK = "@was:";

// ---------------------------------------------------------------------------
// Options and results
// ---------------------------------------------------------------------------

pub const DirectOptions = struct {
    project_dir: []const u8 = ".",
    script_path: ?[]const u8 = null,
    auto: bool = false,
    /// Explicit manifest; otherwise `<state source stem>.events.json` is looked up per state.
    events_path: ?[]const u8 = null,
    /// Where to write the stage (default `<project_dir>/stage.json`).
    out_stage_path: ?[]const u8 = null,
    dry_run: bool = false,
    /// Capture Bundle directory to import before directing.
    bundle_dir: ?[]const u8 = null,
    /// Stage time where an imported clip starts (see `importBundle` for the default).
    bundle_at_sec: ?f64 = null,
    /// Receives the explanation when `runDirect` fails. Without it, the message is logged.
    diag: ?*Diagnostics = null,
};

/// Human-readable explanation of the last failure.
pub const Diagnostics = struct {
    buf: [768]u8 = undefined,
    len: usize = 0,

    pub fn message(self: *const Diagnostics) []const u8 {
        return self.buf[0..self.len];
    }

    fn set(self: *Diagnostics, comptime fmt: []const u8, args: anytype) void {
        var w: std.Io.Writer = .fixed(&self.buf);
        w.print(fmt, args) catch {};
        self.len = w.end;
    }
};

pub const DirectResult = struct {
    arena: std.heap.ArenaAllocator,
    stage_path: []const u8,
    shots: usize = 0,
    keyframes: usize = 0,
    object_keyframes: usize = 0,
    imported_clip: ?[]const u8 = null,
    warnings: []const []const u8 = &.{},
    /// The compiled `stage.json`, which `--dry-run` returns instead of writing.
    stage_json: []const u8 = "",

    pub fn deinit(self: *DirectResult) void {
        self.arena.deinit();
    }
};

/// Parses the arguments after `dolly direct`.
pub fn parseCliArgs(args: []const []const u8) !DirectOptions {
    var opts = DirectOptions{};
    var have_dir = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--auto")) {
            opts.auto = true;
        } else if (std.mem.eql(u8, arg, "--dry-run")) {
            opts.dry_run = true;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            const Flag = enum { @"--script", @"--events", @"--out-stage", @"--bundle", @"--at" };
            const flag = std.meta.stringToEnum(Flag, arg) orelse return error.UnknownFlag;
            i += 1;
            if (i >= args.len or args[i].len == 0) return error.MissingFlagValue;
            switch (flag) {
                .@"--script" => opts.script_path = args[i],
                .@"--events" => opts.events_path = args[i],
                .@"--out-stage" => opts.out_stage_path = args[i],
                .@"--bundle" => opts.bundle_dir = args[i],
                .@"--at" => opts.bundle_at_sec = stage_mod.parseStrictDecimal(args[i]) orelse return error.InvalidAt,
            }
        } else {
            if (have_dir) return error.UnexpectedArgument;
            opts.project_dir = arg;
            have_dir = true;
        }
    }
    if (!have_dir) return error.MissingProjectDir;
    try validateOptions(&opts);
    return opts;
}

fn validateOptions(opts: *const DirectOptions) !void {
    if (opts.script_path != null and opts.auto) return error.ScriptAndAuto;
    if (opts.script_path == null and !opts.auto and opts.bundle_dir == null) return error.NothingToDirect;
    if (opts.bundle_at_sec) |t| {
        if (opts.bundle_dir == null) return error.AtNeedsBundle;
        if (!std.math.isFinite(t) or t < 0.0) return error.InvalidAt;
    }
    // Directing reads the imported media, which a dry run doesn't copy into the project.
    if (opts.dry_run and opts.bundle_dir != null and (opts.auto or opts.script_path != null)) {
        return error.DryRunNeedsImportedBundle;
    }
}

// ---------------------------------------------------------------------------
// shots.json
// ---------------------------------------------------------------------------

pub const TimeRef = union(enum) {
    sec: f64,
    /// `"<cue id>"`, `"<cue id>+0.25"` or `"<cue id>-0.1"`.
    cue: []const u8,
};

pub const Framing = struct {
    /// Subject height as a fraction of the picture height. `height_fraction` is the same thing.
    fill: ?f32 = null,
    height_fraction: ?f32 = null,
    /// Camera angle around the subject, measured from head-on to its panel. Positive yaw moves
    /// the camera right, positive pitch moves it up.
    yaw_deg: f32 = 0.0,
    pitch_deg: f32 = 0.0,
    roll_deg: f32 = 0.0,
    fov_deg: ?f32 = null,
    /// Camera distance. With `fill` as well, the field of view is solved instead.
    distance_m: ?f32 = null,
    /// Backs the camera off when the subject would be wider than this fraction of the picture.
    max_width_fraction: ?f32 = null,
};

pub const Move = enum { hold, push, pull, orbit, rack_focus };

pub const ObjectAction = struct {
    id: []const u8,
    z_m: ?f32 = null,
    position: ?[3]f32 = null,
    rotation_deg: ?[3]f32 = null,
    opacity: ?f32 = null,
    easing: []const u8 = "ease_in_out",
    /// `0` switches instantly on the shot's first frame. Default: 0.3 s (`0` with easing `hold`).
    duration_frames: ?u32 = null,
};

pub const Shot = struct {
    id: []const u8,
    at: ?TimeRef = null,
    at_cue: ?[]const u8 = null,
    offset_frames: ?i32 = null,
    offset_sec: ?f64 = null,
    duration_sec: ?f64 = null,
    duration_frames: ?u32 = null,
    hold_sec: ?f64 = null,
    hold_frames: ?u32 = null,
    cut: bool = false,
    easing: []const u8 = "ease_in_out",
    subject: ?[]const u8 = null,
    framing: ?Framing = null,
    move: Move = .hold,
    amount: ?f32 = null,
    end_fill: ?f32 = null,
    delta_yaw_deg: ?f32 = null,
    focus_subject: ?[]const u8 = null,
    focus_object: ?[]const u8 = null,
    focus_uv: ?[2]f32 = null,
    focus_distance_m: ?f32 = null,
    objects: []const ObjectAction = &.{},
    look: ?[]const u8 = null,
};

pub const ShotScript = struct {
    looks: []const stage_mod.NamedLook = &.{},
    shots: []const Shot,
};

/// Parses `shots.json`. Unknown fields and wrong types fail with the offending path in `diag`.
/// Keys starting with `_` are comments.
pub fn parseShotScript(arena: Allocator, bytes: []const u8, diag: *Diagnostics) !ShotScript {
    return decodeJson(ShotScript, error.InvalidShotScript, arena, bytes, "shots.json", true, diag);
}

// ---------------------------------------------------------------------------
// .events.json (docs/capture-bundle.md)
// ---------------------------------------------------------------------------

pub const CaptureEvent = struct {
    id: []const u8,
    kind: []const u8 = "mark",
    label: ?[]const u8 = null,
    /// Clip frame where the event happens.
    frame: u32,
    visible_frame: ?u32 = null,
    /// Stage time at capture. Only used when no state shows the clip.
    t_sec: ?f64 = null,
    uv: ?[2]f32 = null,
    /// `[u0, v0, u1, v1]` of the element, `v = 0` at the top.
    bounds: ?[4]f32 = null,
};

pub const SubjectFrame = struct {
    frame: u32,
    visible: bool = true,
    bounds: ?[4]f32 = null,
};

pub const CaptureSubject = struct {
    id: []const u8,
    selector: ?[]const u8 = null,
    /// `"rgba"` when the subject is its own isolated image, whose UVs aren't the page's.
    mode: ?[]const u8 = null,
    bounds: ?[4]f32 = null,
    /// Bounds over time; each entry holds until the next one.
    frames: []const SubjectFrame = &.{},
};

pub const BundleLayer = struct {
    id: []const u8,
    label: ?[]const u8 = null,
    file: []const u8,
    bounds: [4]f32,
    z_lift_m: f32 = 0.0,
};

pub const EventsManifest = struct {
    version: u32,
    clip_id: []const u8,
    label: ?[]const u8 = null,
    file: []const u8,
    fps: f64,
    frames: u32,
    size: ?[2]u32 = null,
    logical: ?[2]u32 = null,
    events: []const CaptureEvent = &.{},
    subjects: []const CaptureSubject = &.{},
    layers: []const BundleLayer = &.{},
};

pub const MAX_MANIFEST_VERSION: u32 = 2;

/// Parses and checks a manifest. Fields Dolly doesn't know are ignored, so producers can add
/// their own; a newer `version` is refused.
pub fn parseEventsManifest(arena: Allocator, bytes: []const u8, name: []const u8, diag: *Diagnostics) !EventsManifest {
    const E = error.InvalidEventsManifest;
    const m = try decodeJson(EventsManifest, error.InvalidEventsManifest, arena, bytes, name, false, diag);
    if (m.version < 1 or m.version > MAX_MANIFEST_VERSION) {
        diag.set("{s}: version {d} is not supported (this Dolly reads 1 to {d})", .{ name, m.version, MAX_MANIFEST_VERSION });
        return E;
    }
    if (m.fps <= 0.0 or m.fps > 1000.0 or m.frames == 0) {
        diag.set("{s}: fps must be in (0, 1000] and frames at least 1", .{name});
        return E;
    }
    for (m.events, 0..) |ev, i| {
        if (ev.id.len == 0) {
            diag.set("{s}: events[{d}]: id is empty", .{ name, i });
            return E;
        }
        for (m.events[0..i]) |prev| {
            if (std.mem.eql(u8, prev.id, ev.id)) {
                diag.set("{s}: events[{d}]: duplicate id \"{s}\"", .{ name, i, ev.id });
                return E;
            }
        }
        // A trailing event can sit one frame past the last captured frame.
        if (ev.frame > m.frames) {
            diag.set("{s}: event \"{s}\": frame {d} is past the clip's {d} frames", .{ name, ev.id, ev.frame, m.frames });
            return E;
        }
        if (ev.bounds) |b| try checkBounds(name, ev.id, b, diag);
    }
    for (m.subjects, 0..) |sub, i| {
        for (m.subjects[0..i]) |prev| {
            if (std.mem.eql(u8, prev.id, sub.id)) {
                diag.set("{s}: subjects[{d}]: duplicate id \"{s}\"", .{ name, i, sub.id });
                return E;
            }
        }
        if (sub.id.len == 0) {
            diag.set("{s}: subjects[{d}]: id is empty", .{ name, i });
            return E;
        }
        if (sub.bounds) |b| try checkBounds(name, sub.id, b, diag);
        for (sub.frames, 0..) |fr, k| {
            if (k > 0 and fr.frame <= sub.frames[k - 1].frame) {
                diag.set("{s}: subject \"{s}\": frames must be in increasing order", .{ name, sub.id });
                return E;
            }
            if (fr.visible) {
                if (fr.bounds) |b| try checkBounds(name, sub.id, b, diag);
            }
        }
    }
    return m;
}

fn checkBounds(name: []const u8, id: []const u8, b: [4]f32, diag: *Diagnostics) !void {
    if (b[2] > b[0] and b[3] > b[1]) return;
    diag.set("{s}: \"{s}\": bounds must be [u0, v0, u1, v1] with u1 > u0 and v1 > v0", .{ name, id });
    return error.InvalidEventsManifest;
}

// ---------------------------------------------------------------------------
// Strict JSON decoding with readable errors
// ---------------------------------------------------------------------------

fn decodeJson(
    comptime T: type,
    comptime failure: anyerror,
    arena: Allocator,
    bytes: []const u8,
    name: []const u8,
    strict: bool,
    diag: *Diagnostics,
) !T {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{ .allocate = .alloc_always }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        diag.set("{s}: not valid JSON ({s})", .{ name, @errorName(err) });
        return failure;
    };
    var d = Decoder{ .arena = arena, .diag = diag, .name = name, .strict = strict };
    return d.decode(T, root, "") catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadValue => failure,
    };
}

const Decoder = struct {
    arena: Allocator,
    diag: *Diagnostics,
    name: []const u8,
    strict: bool,

    const Error = error{ OutOfMemory, BadValue };

    fn bad(self: *Decoder, path: []const u8, comptime fmt: []const u8, args: anytype) Error {
        self.diag.set("{s}: {s}{s}" ++ fmt, .{ self.name, path, if (path.len > 0) ": " else "" } ++ args);
        return error.BadValue;
    }

    fn join(self: *Decoder, path: []const u8, field: []const u8) ![]const u8 {
        if (path.len == 0) return field;
        return std.fmt.allocPrint(self.arena, "{s}.{s}", .{ path, field });
    }

    fn decode(self: *Decoder, comptime T: type, v: std.json.Value, path: []const u8) Error!T {
        if (T == TimeRef) return switch (v) {
            .string => |s| .{ .cue = s },
            .integer, .float => .{ .sec = try self.decode(f64, v, path) },
            else => self.bad(path, "expected seconds or a cue id string", .{}),
        };
        switch (@typeInfo(T)) {
            .optional => |o| return if (v == .null) null else try self.decode(o.child, v, path),
            .bool => return if (v == .bool) v.bool else self.bad(path, "expected true or false", .{}),
            .float => {
                const n: T = switch (v) {
                    .integer => |n| @floatFromInt(n),
                    .float => |n| @floatCast(n),
                    else => return self.bad(path, "expected a number", .{}),
                };
                if (!std.math.isFinite(n)) return self.bad(path, "number is out of range", .{});
                return n;
            },
            .int => {
                const n: i64 = switch (v) {
                    .integer => |n| n,
                    // JavaScript producers can write 60.0 for a whole number.
                    .float => |n| if (@floor(n) == n and @abs(n) < 1e15) @intFromFloat(n) else return self.bad(path, "expected a whole number", .{}),
                    else => return self.bad(path, "expected a whole number", .{}),
                };
                return std.math.cast(T, n) orelse self.bad(path, "{d} is out of range", .{n});
            },
            .@"enum" => {
                if (v == .string) {
                    if (std.meta.stringToEnum(T, v.string)) |e| return e;
                }
                var names: std.ArrayList(u8) = .empty;
                for (std.enums.values(T), 0..) |e, i| {
                    if (i > 0) try names.appendSlice(self.arena, ", ");
                    try names.appendSlice(self.arena, @tagName(e));
                }
                return self.bad(path, "expected one of: {s}", .{names.items});
            },
            .array => |a| {
                if (v != .array or v.array.items.len != a.len) return self.bad(path, "expected an array of {d} numbers", .{a.len});
                var out: T = undefined;
                for (v.array.items, 0..) |item, i| out[i] = try self.decode(a.child, item, path);
                return out;
            },
            .pointer => |p| {
                if (p.child == u8) return if (v == .string) v.string else self.bad(path, "expected a string", .{});
                if (v != .array) return self.bad(path, "expected an array", .{});
                const out = try self.arena.alloc(p.child, v.array.items.len);
                for (v.array.items, out, 0..) |item, *slot, i| {
                    slot.* = try self.decode(p.child, item, try std.fmt.allocPrint(self.arena, "{s}[{d}]", .{ path, i }));
                }
                return out;
            },
            .@"struct" => |info| {
                if (v != .object) return self.bad(path, "expected an object", .{});
                const at = try self.itemPath(path, v);
                if (self.strict) {
                    var it = v.object.iterator();
                    keys: while (it.next()) |entry| {
                        const key = entry.key_ptr.*;
                        if (std.mem.startsWith(u8, key, "_")) continue;
                        inline for (info.field_names) |fname| {
                            if (std.mem.eql(u8, fname, key)) continue :keys;
                        }
                        return self.bad(at, "unknown field \"{s}\"", .{key});
                    }
                }
                var out: T = undefined;
                inline for (info.field_names, info.field_types, info.field_attrs) |fname, ftype, fattrs| {
                    if (v.object.get(fname)) |fv| {
                        @field(out, fname) = try self.decode(ftype, fv, try self.join(at, fname));
                    } else if (fattrs.defaultValue(ftype)) |default| {
                        @field(out, fname) = default;
                    } else {
                        return self.bad(at, "missing \"{s}\"", .{fname});
                    }
                }
                return out;
            },
            else => comptime unreachable,
        }
    }

    /// `shots[2]` becomes `shots[2] ("hero")` when the item has an id.
    fn itemPath(self: *Decoder, path: []const u8, v: std.json.Value) ![]const u8 {
        if (!std.mem.endsWith(u8, path, "]")) return path;
        const id = v.object.get("id") orelse return path;
        if (id != .string) return path;
        return std.fmt.allocPrint(self.arena, "{s} (\"{s}\")", .{ path, id.string });
    }
};

// ---------------------------------------------------------------------------
// Framing math
// ---------------------------------------------------------------------------

/// A subject placed in the scene at one moment.
pub const PlacedSubject = struct {
    /// Index into `Stage.objects` (`null` on single-plane stages).
    object: ?usize,
    corners: [4]Vec3,
    center: Vec3,
    right: Vec3,
    up: Vec3,
    normal: Vec3,
    /// Centre of the subject on its panel, for `focus_point_uv`.
    panel_uv: [2]f32,
};

/// Size of a projected subject as fractions of the picture height and width.
pub const ProjectedExtent = struct { height: f32, width: f32 };

/// Projects the corners through a camera. `null` when a corner is at or behind the near plane.
pub fn projectedExtent(corners: [4]Vec3, pose: stage_mod.CameraPose, half_tan_y: f32, film_aspect: f32) ?ProjectedExtent {
    const view = cam_mod.lookAtWithRoll(pose.position, pose.target, pose.roll_deg);
    var lo = [2]f32{ std.math.inf(f32), std.math.inf(f32) };
    var hi = [2]f32{ -std.math.inf(f32), -std.math.inf(f32) };
    for (corners) |p| {
        const e = cam_mod.transformPoint(view, p);
        const depth = -e[2];
        if (!(depth > 0.021)) return null;
        for (0..2) |k| {
            const ndc = e[k] / (depth * half_tan_y);
            lo[k] = @min(lo[k], ndc);
            hi[k] = @max(hi[k], ndc);
        }
    }
    return .{ .height = (hi[1] - lo[1]) * 0.5, .width = (hi[0] - lo[0]) * 0.5 / film_aspect };
}

/// How big the subject should be. `Framing` after its combinations have been checked.
const Sizing = struct {
    fill: ?f32,
    distance_m: ?f32,
    fov_deg: ?f32,
    max_width: f32 = std.math.inf(f32),

    /// Changes the apparent size by `k` for push and pull moves, keeping the lens.
    fn scaled(self: Sizing, k: f32) Sizing {
        var out = self;
        if (self.fill) |f| out.fill = f * k else out.distance_m = self.distance_m.? / k;
        return out;
    }
};

fn halfTan(fov_deg: ?f32, lens_mm: f32) f32 {
    if (fov_deg) |f| return @tan(f * (std.math.pi / 360.0));
    return cam_mod.SENSOR_HEIGHT_MM / (2.0 * @max(8.0, lens_mm));
}

const SolveError = error{ SubjectTooSmall, FovOutOfRange, CameraInsideSubject };

/// Aims at the subject's centre from the requested angle and finds the distance (or field of
/// view) at which it has the requested size in the picture.
fn solveCamera(
    subject: *const PlacedSubject,
    yaw_deg: f32,
    pitch_deg: f32,
    roll_deg: f32,
    sizing: Sizing,
    lens_mm: f32,
    film_aspect: f32,
) SolveError!stage_mod.CameraPose {
    const yaw = yaw_deg * (std.math.pi / 180.0);
    const pitch = pitch_deg * (std.math.pi / 180.0);
    const dir = cam_mod.normalize(cam_mod.add(
        cam_mod.scale(subject.normal, @cos(pitch) * @cos(yaw)),
        cam_mod.add(cam_mod.scale(subject.right, @cos(pitch) * @sin(yaw)), cam_mod.scale(subject.up, @sin(pitch))),
    ));
    const S = struct {
        fn pose(c: Vec3, d: Vec3, dist: f32, roll: f32, fov: ?f32) stage_mod.CameraPose {
            return .{ .position = cam_mod.add(c, cam_mod.scale(d, dist)), .target = c, .roll_deg = roll, .fov_deg = fov };
        }
    };

    if (sizing.distance_m) |dist| {
        var out = S.pose(subject.center, dir, dist, roll_deg, sizing.fov_deg);
        const unit = projectedExtent(subject.corners, out, 1.0, film_aspect) orelse return error.CameraInsideSubject;
        if (sizing.fill) |fill| {
            // Projected size is proportional to 1 / tan(fov / 2).
            const half_tan = @max(unit.height / fill, unit.width / sizing.max_width);
            const fov = std.math.atan(half_tan) * (360.0 / std.math.pi);
            if (fov < 8.0 or fov > 110.0) return error.FovOutOfRange;
            out.fov_deg = fov;
        }
        return out;
    }

    const half_tan = halfTan(sizing.fov_deg, lens_mm);
    const fill = sizing.fill.?;
    const tooBig = struct {
        fn f(sub: *const PlacedSubject, p: stage_mod.CameraPose, ht: f32, aspect: f32, want: f32, max_w: f32) bool {
            const ext = projectedExtent(sub.corners, p, ht, aspect) orelse return true;
            return ext.height > want or ext.width > max_w;
        }
    }.f;
    var lo: f32 = 0.0;
    var hi: f32 = 0.05;
    while (tooBig(subject, S.pose(subject.center, dir, hi, roll_deg, sizing.fov_deg), half_tan, film_aspect, fill, sizing.max_width)) {
        lo = hi;
        hi *= 2.0;
        if (hi > 90.0) return error.SubjectTooSmall;
    }
    for (0..40) |_| {
        const mid = 0.5 * (lo + hi);
        if (tooBig(subject, S.pose(subject.center, dir, mid, roll_deg, sizing.fov_deg), half_tan, film_aspect, fill, sizing.max_width)) lo = mid else hi = mid;
    }
    return S.pose(subject.center, dir, hi, roll_deg, sizing.fov_deg);
}

// ---------------------------------------------------------------------------
// Object tracks
// ---------------------------------------------------------------------------

/// One scripted change of an object's pose, in film frames.
const TrackAction = struct {
    f0: u32,
    f1: u32,
    easing: []const u8,
    shot: []const u8,
    position: [3]?f32 = .{ null, null, null },
    rotation: ?[3]f32 = null,
    opacity: ?f32 = null,

    /// Progress at `t`: 0 before the action, 1 after it.
    fn weight(self: *const TrackAction, t: f64, fps: u32) f32 {
        const t0 = timeline_mod.timeSecForFrame(self.f0, fps);
        const t1 = timeline_mod.timeSecForFrame(self.f1, fps);
        if (t < t0) return 0.0;
        if (t >= t1) return 1.0;
        const kind = EasingKind.fromString(self.easing) catch .ease_in_out;
        return @floatCast(timeline_mod.evalEasing(kind, null, (t - t0) / (t1 - t0)));
    }
};

const PosedState = struct {
    position: [3]f32,
    rotation: [3]f32,
    opacity: f32,
    exposure_ev: f32,
    uv_rect: [4]f32,
};

/// An object's own animation plus the script's actions on it. The actions replace only the
/// channels they name, so lifting a captured layer keeps its per-frame crop and visibility.
const Track = struct {
    /// The object without compiler keyframes.
    base: StageObject,
    actions: std.ArrayList(TrackAction) = .empty,

    fn at(self: *const Track, t: f64, fps: u32) PosedState {
        const oe = timeline_mod.evaluateObject(&self.base, t);
        var out = PosedState{
            .position = oe.pose.position,
            .rotation = oe.pose.rotation_deg,
            .opacity = oe.opacity,
            .exposure_ev = oe.exposure_ev,
            .uv_rect = oe.uv_rect,
        };
        for (self.actions.items) |*a| {
            const w = a.weight(t, fps);
            if (w == 0.0) continue;
            for (&out.position, a.position) |*v, target| {
                if (target) |x| v.* = mix(v.*, x, w);
            }
            if (a.rotation) |r| {
                for (&out.rotation, r) |*v, x| v.* = mix(v.*, x, w);
            }
            if (a.opacity) |o| out.opacity = std.math.clamp(mix(out.opacity, o, w), 0.0, 1.0);
        }
        return out;
    }

    fn mix(a: f32, b: f32, w: f32) f32 {
        if (w == 1.0) return b;
        return a + (b - a) * w;
    }

    fn touchesOpacity(self: *const Track) bool {
        for (self.actions.items) |a| if (a.opacity != null) return true;
        return false;
    }

    fn keyframes(self: *const Track, arena: Allocator, fps: u32) ![]stage_mod.ObjectKeyframe {
        if (self.base.keyframes.len == 0) return self.sparseKeyframes(arena, fps);
        return self.bakedKeyframes(arena, fps);
    }

    /// Without captured animation underneath, each action is one eased move.
    fn sparseKeyframes(self: *const Track, arena: Allocator, fps: u32) ![]stage_mod.ObjectKeyframe {
        var out: std.ArrayList(stage_mod.ObjectKeyframe) = .empty;
        const with_opacity = self.touchesOpacity();
        var partial = Track{ .base = self.base };
        for (self.actions.items, 0..) |a, i| {
            const t0 = timeline_mod.timeSecForFrame(a.f0, fps);
            const t1 = timeline_mod.timeSecForFrame(a.f1, fps);
            partial.actions.items = self.actions.items[0..i];
            // The pose at rest until the action starts. Frame 0 has no "before" to hold.
            const rest_needed = (a.f1 > 0) and (out.items.len == 0 or out.items[out.items.len - 1].t_sec < t0);
            if (rest_needed) {
                try out.append(arena, try self.makeKey(arena, out.items.len, t0, "linear", partial.at(t0, fps), with_opacity, false));
            }
            partial.actions.items = self.actions.items[0 .. i + 1];
            const easing: []const u8 = if (a.f1 == a.f0) "hold" else a.easing;
            try out.append(arena, try self.makeKey(arena, out.items.len, t1, easing, partial.at(t1, fps), with_opacity, false));
        }
        return out.items;
    }

    /// On top of captured animation, frames inside an action are written out one by one, and
    /// later captured keyframes get the action's final values. Exact on every film frame.
    fn bakedKeyframes(self: *const Track, arena: Allocator, fps: u32) ![]stage_mod.ObjectKeyframe {
        const src = self.base.keyframes;
        var any_uv = false;
        var any_opacity = self.touchesOpacity();
        for (src) |kf| {
            if (kf.pose.uv_rect != null) any_uv = true;
            if (kf.pose.opacity != null) any_opacity = true;
        }

        var frames: std.ArrayList(u32) = .empty;
        for (self.actions.items) |a| {
            for (a.f0..a.f1 + 1) |f| try frames.append(arena, @intCast(f));
        }
        // Splitting an eased segment would change its curve, so write out the rest of it too.
        for (src[1..], src[0 .. src.len - 1]) |b, a| {
            const kind = EasingKind.fromString(b.easing) catch .ease_in_out;
            if (b.bezier == null and (kind == .linear or kind == .hold)) continue;
            const fa: u32 = @intFromFloat(@ceil(a.t_sec * @as(f64, @floatFromInt(fps))));
            const fb: u32 = @intFromFloat(@floor(b.t_sec * @as(f64, @floatFromInt(fps))));
            const split = for (self.actions.items) |act| {
                if (act.f0 < fb and act.f1 > fa) break true;
            } else false;
            if (!split) continue;
            for (fa..fb + 1) |f| try frames.append(arena, @intCast(f));
        }
        std.mem.sort(u32, frames.items, {}, std.sort.asc(u32));

        var out: std.ArrayList(stage_mod.ObjectKeyframe) = .empty;
        var si: usize = 0;
        var prev_frame: ?u32 = null;
        for (frames.items) |f| {
            if (prev_frame == f) continue;
            prev_frame = f;
            const t = timeline_mod.timeSecForFrame(f, fps);
            while (si < src.len and src[si].t_sec < t - 1e-6) : (si += 1) {
                try out.append(arena, try self.overridden(arena, src[si], fps));
            }
            const on_key = si < src.len and @abs(src[si].t_sec - t) <= 1e-6;
            const instant = for (self.actions.items) |a| {
                if (a.f0 == f and a.f1 == f) break true;
            } else false;
            if (instant and f > 0) {
                // Hold the old pose right up to this frame.
                const before = std.math.nextAfter(f64, if (on_key) @min(t, src[si].t_sec) else t, 0.0);
                var key = try self.makeKey(arena, out.items.len, t, "linear", self.at(before, fps), any_opacity, any_uv);
                if (on_key) key.t_sec = src[si].t_sec;
                try out.append(arena, key);
            }
            if (on_key) {
                while (si < src.len and @abs(src[si].t_sec - t) <= 1e-6) : (si += 1) {
                    try out.append(arena, try self.overridden(arena, src[si], fps));
                }
                continue;
            }
            const easing: []const u8 = if (instant) "hold" else "linear";
            try out.append(arena, try self.makeKey(arena, out.items.len, t, easing, self.at(t, fps), any_opacity, any_uv));
        }
        while (si < src.len) : (si += 1) try out.append(arena, try self.overridden(arena, src[si], fps));
        return out.items;
    }

    fn makeKey(
        self: *const Track,
        arena: Allocator,
        n: usize,
        t: f64,
        easing: []const u8,
        p: PosedState,
        with_opacity: bool,
        with_uv: bool,
    ) !stage_mod.ObjectKeyframe {
        return .{
            .id = try std.fmt.allocPrint(arena, OWNED_PREFIX ++ "{d}", .{n}),
            .t_sec = t,
            .easing = easing,
            .pose = .{
                .position = p.position,
                .rotation_deg = p.rotation,
                .opacity = if (with_opacity) p.opacity else null,
                .exposure_ev = if (p.exposure_ev == (self.base.pose.exposure_ev orelse self.base.exposure_ev orelse 0)) null else p.exposure_ev,
                .uv_rect = if (with_uv) p.uv_rect else null,
            },
        };
    }

    /// A captured keyframe with the action values that apply at its time. The values it had go
    /// into its id, so the next run starts from the capture and not from this result.
    fn overridden(self: *const Track, arena: Allocator, kf: stage_mod.ObjectKeyframe, fps: u32) !stage_mod.ObjectKeyframe {
        var pos = false;
        var rot = false;
        var opa = false;
        for (self.actions.items) |*a| {
            // Tolerate capture times that are a rounding error below the frame time.
            if (kf.t_sec < timeline_mod.timeSecForFrame(a.f0, fps) - 1e-6) continue;
            for (a.position) |p| pos = pos or p != null;
            rot = rot or a.rotation != null;
            opa = opa or a.opacity != null;
        }
        if (!pos and !rot and !opa) return kf;
        const fps_f: f64 = @floatFromInt(fps);
        const nearest = @round(kf.t_sec * fps_f) / fps_f;
        const p = self.at(if (@abs(nearest - kf.t_sec) <= 1e-6) nearest else kf.t_sec, fps);
        var out = kf;
        var id: std.Io.Writer.Allocating = .init(arena);
        try id.writer.print("{s}" ++ WAS_MARK, .{kf.id});
        if (pos) {
            try id.writer.print("p{d},{d},{d};", .{ kf.pose.position[0], kf.pose.position[1], kf.pose.position[2] });
            out.pose.position = p.position;
        }
        if (rot) {
            try id.writer.print("r{d},{d},{d};", .{ kf.pose.rotation_deg[0], kf.pose.rotation_deg[1], kf.pose.rotation_deg[2] });
            out.pose.rotation_deg = p.rotation;
        }
        if (opa) {
            if (kf.pose.opacity) |o| try id.writer.print("o{d};", .{o}) else try id.writer.writeAll("o;");
            out.pose.opacity = p.opacity;
        }
        out.id = id.written();
        return out;
    }
};

/// Undoes an earlier run: drops compiler keyframes and restores captured ones.
fn stripOwnedKeyframes(arena: Allocator, kfs: []const stage_mod.ObjectKeyframe) ![]const stage_mod.ObjectKeyframe {
    var out: std.ArrayList(stage_mod.ObjectKeyframe) = .empty;
    for (kfs) |kf| {
        if (std.mem.startsWith(u8, kf.id, OWNED_PREFIX)) continue;
        var clean = kf;
        if (std.mem.findLast(u8, kf.id, WAS_MARK)) |mark| {
            clean.id = kf.id[0..mark];
            var parts = std.mem.splitScalar(u8, kf.id[mark + WAS_MARK.len ..], ';');
            while (parts.next()) |part| {
                if (part.len == 0) continue;
                switch (part[0]) {
                    'p' => clean.pose.position = parseVec3(part[1..]) orelse clean.pose.position,
                    'r' => clean.pose.rotation_deg = parseVec3(part[1..]) orelse clean.pose.rotation_deg,
                    'o' => clean.pose.opacity = if (part.len == 1) null else std.fmt.parseFloat(f32, part[1..]) catch null,
                    else => {},
                }
            }
        }
        try out.append(arena, clean);
    }
    return out.items;
}

fn parseVec3(s: []const u8) ?[3]f32 {
    var out: [3]f32 = undefined;
    var it = std.mem.splitScalar(u8, s, ',');
    for (&out) |*v| v.* = std.fmt.parseFloat(f32, it.next() orelse return null) catch return null;
    return out;
}

// ---------------------------------------------------------------------------
// Compiler
// ---------------------------------------------------------------------------

pub const CompileInput = struct {
    stage: *const Stage,
    manifests: []const EventsManifest = &.{},
    /// Width/height of the primary source, and of each object's source.
    plane_aspect: f32 = 16.0 / 9.0,
    object_aspects: []const f32 = &.{},
};

pub const CompiledStage = struct {
    stage: Stage,
    object_keyframes: usize,
    warnings: []const []const u8,
};

const Focus = struct {
    object: ?[]const u8 = null,
    uv: ?[2]f32 = null,
    distance_m: ?f32 = null,
};

/// Everything a camera keyframe holds.
const View = struct {
    camera: stage_mod.CameraPose,
    focus: Focus,
    look: ?[]const u8,
};

/// Where a named subject is, before the panel's pose is applied.
const Located = struct {
    object: ?usize,
    /// Region in the object's source texture, or `null` for the object's whole visible panel.
    source_uv: ?[4]f32,
};

/// A state that shows a clip, and the time it stops showing it.
const ClipUse = struct { state: *const stage_mod.UiState, object: ?usize, end_sec: f64 };

const Compiler = struct {
    arena: Allocator,
    in: CompileInput,
    diag: *Diagnostics,
    stage: Stage,
    objects: []StageObject,
    tracks: []Track,
    warnings: std.ArrayList([]const u8) = .empty,
    keys: std.ArrayList(stage_mod.Keyframe) = .empty,
    fps: u32,
    film_frames: u32,
    film_aspect: f32,

    fn init(arena: Allocator, in: CompileInput, diag: *Diagnostics) !Compiler {
        var stage = in.stage.*;
        const objects = try arena.dupe(StageObject, stage.objects orelse &.{});
        const tracks = try arena.alloc(Track, objects.len);
        for (objects, tracks) |*obj, *track| {
            obj.keyframes = try stripOwnedKeyframes(arena, obj.keyframes);
            track.* = .{ .base = obj.* };
        }
        if (stage.objects != null) stage.objects = objects;
        return .{
            .arena = arena,
            .in = in,
            .diag = diag,
            .stage = stage,
            .objects = objects,
            .tracks = tracks,
            .fps = stage.meta.fps,
            .film_frames = @intCast(stage.totalFrames()),
            .film_aspect = @as(f32, @floatFromInt(stage.meta.resolution[0])) / @as(f32, @floatFromInt(@max(1, stage.meta.resolution[1]))),
        };
    }

    fn fail(self: *Compiler, comptime fmt: []const u8, args: anytype) error{InvalidShotScript} {
        self.diag.set(fmt, args);
        return error.InvalidShotScript;
    }

    fn warn(self: *Compiler, comptime fmt: []const u8, args: anytype) !void {
        try self.warnings.append(self.arena, try std.fmt.allocPrint(self.arena, fmt, args));
    }

    fn time(self: *const Compiler, frame: u32) f64 {
        return timeline_mod.timeSecForFrame(frame, self.fps);
    }

    /// First film frame at or after `sec`, the frame on which a cue at `sec` shows.
    fn frameAt(self: *const Compiler, sec: f64) i64 {
        return @intFromFloat(@ceil(std.math.clamp(sec, -1e6, 1e6) * @as(f64, @floatFromInt(self.fps)) - 1e-6));
    }

    fn framesIn(self: *const Compiler, sec: f64) u32 {
        return @intFromFloat(@round(std.math.clamp(sec, 0.0, stage_mod.MAX_DURATION_SEC) * @as(f64, @floatFromInt(self.fps))));
    }

    // -- clips -------------------------------------------------------------

    /// The state that shows clip time `clip_sec`, else the first state that uses the clip at all.
    fn clipUseForClipTime(self: *const Compiler, m: *const EventsManifest, clip_sec: f64) ?ClipUse {
        var first: ?ClipUse = null;
        var it = ClipUses{ .c = self, .m = m };
        while (it.next()) |use| {
            if (first == null) first = use;
            if (clip_sec >= use.state.effectiveInSec() - 1e-6 and stageTimeFor(use.state, clip_sec) < use.end_sec) return use;
        }
        return first;
    }

    /// The state that shows the clip at film time `t`, else the first state that uses it.
    fn clipUseAt(self: *const Compiler, m: *const EventsManifest, t: f64) ?ClipUse {
        var first: ?ClipUse = null;
        var it = ClipUses{ .c = self, .m = m };
        while (it.next()) |use| {
            if (first == null) first = use;
            if (t >= use.state.t_sec - 1e-6 and t < use.end_sec) return use;
        }
        return first;
    }

    const ClipUses = struct {
        c: *const Compiler,
        m: *const EventsManifest,
        list: usize = 0,
        idx: usize = 0,

        fn next(self: *ClipUses) ?ClipUse {
            while (self.list <= self.c.objects.len) {
                const states = if (self.list == 0) self.c.stage.states else self.c.objects[self.list - 1].states;
                while (self.idx < states.len) {
                    const i = self.idx;
                    self.idx += 1;
                    const st = &states[i];
                    const same_file = std.mem.eql(u8, std.Io.Dir.path.basename(st.source), std.Io.Dir.path.basename(self.m.file));
                    if (!same_file) continue;
                    return .{
                        .state = st,
                        .object = if (self.list == 0) null else self.list - 1,
                        .end_sec = if (i + 1 < states.len) states[i + 1].t_sec else std.math.inf(f64),
                    };
                }
                self.list += 1;
                self.idx = 0;
            }
            return null;
        }
    };

    fn stageTimeFor(st: *const stage_mod.UiState, clip_sec: f64) f64 {
        return st.t_sec + (clip_sec - st.effectiveInSec()) / st.effectiveRate();
    }

    fn eventTime(self: *const Compiler, m: *const EventsManifest, ev: *const CaptureEvent) f64 {
        const clip_sec = @as(f64, @floatFromInt(ev.frame)) / m.fps;
        const use = self.clipUseForClipTime(m, clip_sec) orelse return ev.t_sec orelse clip_sec;
        return stageTimeFor(use.state, clip_sec);
    }

    // -- cues --------------------------------------------------------------

    fn cueTime(self: *const Compiler, id: []const u8) ?f64 {
        // Capture markers record the original take. The active state may have moved or been trimmed.
        const saved = for (self.stage.cues) |cue| {
            if (std.mem.eql(u8, cue.id, id)) break cue.t_sec;
        } else null;
        if (saved != null and !std.mem.startsWith(u8, id, "ix.")) return saved;
        for (self.in.manifests) |*m| {
            for (m.events) |*ev| {
                if (std.mem.eql(u8, ev.id, id)) return self.eventTime(m, ev);
            }
        }
        return saved;
    }

    fn resolveCue(self: *Compiler, shot: *const Shot, ref: []const u8) !f64 {
        // Ids may contain "-" and digits, so an exact match always wins over an offset.
        if (self.cueTime(ref)) |t| return t;
        if (std.mem.findLastAny(u8, ref, "+-")) |cut| {
            if (cut > 0) {
                if (stage_mod.parseStrictDecimal(ref[cut + 1 ..])) |off| {
                    if (self.cueTime(std.mem.trim(u8, ref[0..cut], " "))) |t| {
                        return if (ref[cut] == '-') t - off else t + off;
                    }
                }
            }
        }
        var known: std.ArrayList([]const u8) = .empty;
        for (self.stage.cues) |cue| try known.append(self.arena, cue.id);
        for (self.in.manifests) |m| for (m.events) |ev| try appendUnique(self.arena, &known, ev.id);
        return self.fail("shot \"{s}\": no cue \"{s}\" (known: {s})", .{ shot.id, ref, try self.listNames(known.items) });
    }

    fn appendUnique(arena: Allocator, list: *std.ArrayList([]const u8), name: []const u8) !void {
        for (list.items) |have| if (std.mem.eql(u8, have, name)) return;
        try list.append(arena, name);
    }

    fn listNames(self: *Compiler, names: []const []const u8) ![]const u8 {
        if (names.len == 0) return "none";
        const shown = names[0..@min(names.len, 8)];
        const joined = try std.mem.join(self.arena, ", ", shown);
        if (shown.len == names.len) return joined;
        return std.fmt.allocPrint(self.arena, "{s} and {d} more", .{ joined, names.len - shown.len });
    }

    fn shotStart(self: *Compiler, shot: *const Shot) !?i64 {
        if (shot.at != null and shot.at_cue != null) return self.fail("shot \"{s}\": use at or at_cue, not both", .{shot.id});
        if (shot.at_cue == null and (shot.offset_frames != null or shot.offset_sec != null)) {
            return self.fail("shot \"{s}\": offset_frames and offset_sec need at_cue", .{shot.id});
        }
        if (shot.offset_frames != null and shot.offset_sec != null) {
            return self.fail("shot \"{s}\": use offset_frames or offset_sec, not both", .{shot.id});
        }
        if (shot.at_cue) |cue| {
            const t = self.cueTime(cue) orelse try self.resolveCue(shot, cue);
            return self.frameAt(t + (shot.offset_sec orelse 0.0)) + (shot.offset_frames orelse 0);
        }
        return switch (shot.at orelse return null) {
            .sec => |t| self.frameAt(t),
            .cue => |ref| self.frameAt(try self.resolveCue(shot, ref)),
        };
    }

    // -- subjects ----------------------------------------------------------

    /// Finds a subject by name at film time `t`. Order: `@frame`, a subject the manifest saw
    /// moving, `Stage.anchors`, manifest subjects, manifest events, then whole objects.
    fn locate(self: *Compiler, name: []const u8, t: f64) !?Located {
        const primary = edit_mod.primaryFocusObject(&self.stage);
        if (std.mem.eql(u8, name, WHOLE_FRAME)) return .{ .object = primary, .source_uv = null };
        const own_object = self.stage.findObjectIndex(name);

        var anchor: ?*const stage_mod.StageAnchor = null;
        if (self.stage.anchors) |anchors| {
            for (anchors) |*an| {
                if (std.mem.eql(u8, an.id, name)) anchor = an;
            }
        }
        for (self.in.manifests) |*m| {
            for (m.subjects) |*sub| {
                if (!std.mem.eql(u8, sub.id, name)) continue;
                // An isolated layer's texture is the subject, so page bounds don't apply to it.
                if (own_object != null and sub.mode != null and std.mem.eql(u8, sub.mode.?, "rgba")) {
                    return .{ .object = own_object, .source_uv = null };
                }
                // An anchor is one representative box; prefer the box at this moment if it moves.
                if (anchor != null and !moves(sub)) break;
                const on = if (anchor != null and anchor.?.object_id != null)
                    self.stage.findObjectIndex(anchor.?.object_id.?)
                else
                    own_object;
                const bounds = self.subjectBoundsAt(m, sub, t) orelse break;
                return .{ .object = on orelse self.pageObject(m, t), .source_uv = bounds };
            }
        }
        if (anchor) |an| {
            const on = if (an.object_id) |oid| self.stage.findObjectIndex(oid) else primary;
            return .{ .object = on orelse primary, .source_uv = an.uv_bounds };
        }
        for (self.in.manifests) |*m| {
            for (m.events) |*ev| {
                if (!std.mem.eql(u8, ev.id, name)) continue;
                const bounds = ev.bounds orelse self.boxAround(ev.uv orelse continue);
                return .{ .object = self.pageObject(m, t), .source_uv = bounds };
            }
        }
        if (own_object) |oi| return .{ .object = oi, .source_uv = null };
        return null;
    }

    /// v1 manifests only know the click point; treat it as the middle of a button-sized box.
    fn boxAround(self: *const Compiler, uv: [2]f32) [4]f32 {
        const half_v: f32 = 0.05;
        const half_u = 2.5 * half_v / @max(0.1, self.in.plane_aspect);
        return .{ uv[0] - half_u, uv[1] - half_v, uv[0] + half_u, uv[1] + half_v };
    }

    fn moves(sub: *const CaptureSubject) bool {
        var first: ?[4]f32 = null;
        for (sub.frames) |fr| {
            const b = if (fr.visible) fr.bounds orelse continue else continue;
            const f = first orelse {
                first = b;
                continue;
            };
            for (b, f) |x, y| if (@abs(x - y) > 1e-3) return true;
        }
        return false;
    }

    /// The object that shows the whole captured page: the one playing the clip uncropped, or the
    /// primary object when only cropped layers play it (Live Layers keep a clean plate there).
    fn pageObject(self: *Compiler, m: *const EventsManifest, t: f64) ?usize {
        var it = ClipUses{ .c = self, .m = m };
        while (it.next()) |use| {
            const oi = use.object orelse continue;
            if (self.objects[oi].effectiveSpace() == .screen) continue;
            if (stage_mod.isFullUvRect(timeline_mod.evaluateObject(&self.objects[oi], t).uv_rect)) return oi;
        }
        return edit_mod.primaryFocusObject(&self.stage);
    }

    fn subjectBoundsAt(self: *const Compiler, m: *const EventsManifest, sub: *const CaptureSubject, t: f64) ?[4]f32 {
        if (sub.frames.len == 0) return sub.bounds;
        const clip_sec = if (self.clipUseAt(m, t)) |use| video_source.stateLocalTimeForState(t, use.state) else t;
        const frame = @round(clip_sec * m.fps);
        // The entry in force, or the nearest one where the subject is on screen.
        var best: ?[4]f32 = null;
        var best_gap: f64 = std.math.inf(f64);
        for (sub.frames, 0..) |fr, i| {
            const b = if (fr.visible) fr.bounds orelse continue else continue;
            const from: f64 = @floatFromInt(fr.frame);
            const to: f64 = if (i + 1 < sub.frames.len) @floatFromInt(sub.frames[i + 1].frame - 1) else std.math.inf(f64);
            const gap = if (frame < from) from - frame else if (frame > to) frame - to else 0.0;
            if (gap < best_gap) {
                best_gap = gap;
                best = b;
            }
        }
        return best orelse sub.bounds;
    }

    fn place(self: *Compiler, shot: *const Shot, name: []const u8, t: f64) !PlacedSubject {
        const loc = try self.locate(name, t) orelse {
            var known: std.ArrayList([]const u8) = .empty;
            for (self.stage.anchors orelse &.{}) |an| try appendUnique(self.arena, &known, an.id);
            for (self.in.manifests) |m| {
                for (m.subjects) |sub| try appendUnique(self.arena, &known, sub.id);
                for (m.events) |ev| {
                    if (ev.uv != null or ev.bounds != null) try appendUnique(self.arena, &known, ev.id);
                }
            }
            for (self.objects) |obj| try appendUnique(self.arena, &known, obj.id);
            return self.fail("shot \"{s}\": no subject \"{s}\" (known: {s})", .{ shot.id, name, try self.listNames(known.items) });
        };

        var model = cam_mod.identityMat4();
        var rect = stage_mod.FULL_UV_RECT;
        var plane_w = self.stage.stage.plane_width_m;
        var aspect = @max(0.1, self.in.plane_aspect);
        if (loc.object) |oi| {
            const obj = &self.objects[oi];
            if (obj.effectiveSpace() == .screen) {
                return self.fail("shot \"{s}\": subject \"{s}\" is on screen plate \"{s}\", which the camera doesn't see", .{ shot.id, name, obj.id });
            }
            const oe = timeline_mod.evaluateObject(obj, t);
            model = oe.model;
            rect = oe.uv_rect;
            plane_w = obj.effectivePlaneWidth(self.stage.stage);
            if (oi < self.in.object_aspects.len) aspect = @max(0.1, self.in.object_aspects[oi]);
            aspect = stage_mod.croppedAspect(aspect, rect);
        }
        const plane_h = plane_w / aspect;

        // Source texture UV -> UV on the (possibly cropped) panel.
        var uv = [4]f32{ 0.0, 0.0, 1.0, 1.0 };
        if (loc.source_uv) |b| {
            const su = rect[2] - rect[0];
            const sv = rect[3] - rect[1];
            uv = .{ (b[0] - rect[0]) / su, (b[1] - rect[1]) / sv, (b[2] - rect[0]) / su, (b[3] - rect[1]) / sv };
            if (uv[2] <= 0.0 or uv[0] >= 1.0 or uv[3] <= 0.0 or uv[1] >= 1.0) {
                return self.fail("shot \"{s}\": subject \"{s}\" is outside the part of the capture that \"{s}\" shows at {d:.3} s", .{
                    shot.id, name, if (loc.object) |oi| self.objects[oi].id else "the stage", t,
                });
            }
        }
        const mid = [2]f32{ 0.5 * (uv[0] + uv[2]), 0.5 * (uv[1] + uv[3]) };
        var out = PlacedSubject{
            .object = loc.object,
            .corners = undefined,
            .center = cam_mod.transformPoint(model, cam_mod.planePointFromUv(mid, plane_w, plane_h)),
            .right = .{ model[0], model[1], model[2] },
            .up = .{ model[4], model[5], model[6] },
            .normal = cam_mod.planeNormalFromModel(model),
            .panel_uv = .{ std.math.clamp(mid[0], 0.0, 1.0), std.math.clamp(mid[1], 0.0, 1.0) },
        };
        const corner_uvs = [4][2]f32{ .{ uv[0], uv[1] }, .{ uv[2], uv[1] }, .{ uv[2], uv[3] }, .{ uv[0], uv[3] } };
        for (corner_uvs, &out.corners) |cuv, *c| {
            c.* = cam_mod.transformPoint(model, cam_mod.planePointFromUv(cuv, plane_w, plane_h));
        }
        return out;
    }

    // -- shots -------------------------------------------------------------

    fn checkShot(self: *Compiler, script: *const ShotScript, i: usize) !void {
        const shot = &script.shots[i];
        if (shot.id.len == 0) return self.fail("shots[{d}]: id is empty", .{i});
        for (shot.id) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') {
                return self.fail("shot \"{s}\": ids use letters, digits, \"_\" and \"-\"", .{shot.id});
            }
        }
        for (script.shots[0..i]) |prev| {
            if (std.mem.eql(u8, prev.id, shot.id)) return self.fail("shot \"{s}\": duplicate id", .{shot.id});
        }
        _ = EasingKind.fromString(shot.easing) catch return self.fail("shot \"{s}\": unknown easing \"{s}\"", .{ shot.id, shot.easing });
        if (shot.duration_sec != null and shot.duration_frames != null) {
            return self.fail("shot \"{s}\": use duration_sec or duration_frames, not both", .{shot.id});
        }
        if (shot.hold_sec != null and shot.hold_frames != null) {
            return self.fail("shot \"{s}\": use hold_sec or hold_frames, not both", .{shot.id});
        }
        if ((shot.duration_sec orelse 1.0) <= 0.0 or (shot.duration_frames orelse 1) == 0) {
            return self.fail("shot \"{s}\": duration must be positive", .{shot.id});
        }
        if ((shot.hold_sec orelse 0.0) < 0.0) return self.fail("shot \"{s}\": hold_sec can't be negative", .{shot.id});
        if (shot.look) |id| {
            if (self.stage.findLook(id) == null) return self.fail("shot \"{s}\": no look \"{s}\"", .{ shot.id, id });
        }

        if (shot.subject == null) {
            if (shot.framing != null) return self.fail("shot \"{s}\": framing needs a subject", .{shot.id});
            if (i == 0) return self.fail("shot \"{s}\": the first shot needs a subject", .{shot.id});
            if (shot.move != .hold and shot.move != .rack_focus) {
                return self.fail("shot \"{s}\": {s} needs a subject", .{ shot.id, @tagName(shot.move) });
            }
        }
        const zooms = shot.move == .push or shot.move == .pull;
        if (shot.amount != null and !zooms) return self.fail("shot \"{s}\": amount is for push and pull", .{shot.id});
        if (shot.end_fill != null and !zooms) return self.fail("shot \"{s}\": end_fill is for push and pull", .{shot.id});
        if (shot.amount != null and shot.end_fill != null) return self.fail("shot \"{s}\": use amount or end_fill, not both", .{shot.id});
        if (shot.delta_yaw_deg != null and shot.move != .orbit) return self.fail("shot \"{s}\": delta_yaw_deg is for orbit", .{shot.id});
        if (shot.delta_yaw_deg) |d| {
            if (@abs(d) > 60.0) return self.fail("shot \"{s}\": delta_yaw_deg is limited to 60 degrees per shot; chain orbits for more", .{shot.id});
        }
        if (shot.amount) |a| {
            if (a <= 0.0 or a > 4.0 or (shot.move == .pull and a >= 1.0)) {
                return self.fail("shot \"{s}\": amount must be in (0, 4] for push and (0, 1) for pull", .{shot.id});
            }
        }

        const named = @as(u8, @intFromBool(shot.focus_subject != null)) +
            @intFromBool(shot.focus_object != null or shot.focus_uv != null) +
            @intFromBool(shot.focus_distance_m != null);
        if (named > 1) {
            return self.fail("shot \"{s}\": use one of focus_subject, focus_object/focus_uv or focus_distance_m", .{shot.id});
        }
        if (shot.focus_distance_m) |d| {
            if (d < 0.05) return self.fail("shot \"{s}\": focus_distance_m must be at least 0.05", .{shot.id});
        }
        if (shot.focus_uv) |uv| {
            for (uv) |x| if (x < 0.0 or x > 1.0) return self.fail("shot \"{s}\": focus_uv must be in [0, 1]", .{shot.id});
        }
        if (shot.focus_object) |id| {
            const oi = self.stage.findObjectIndex(id) orelse return self.fail("shot \"{s}\": no object \"{s}\" to focus on", .{ shot.id, id });
            if (self.objects[oi].effectiveSpace() == .screen) {
                return self.fail("shot \"{s}\": \"{s}\" is a screen plate, which has no focus depth", .{ shot.id, id });
            }
        }
        if (shot.move == .rack_focus and named == 0 and shot.subject == null) {
            return self.fail("shot \"{s}\": rack_focus needs something to focus on", .{shot.id});
        }

        const fr = shot.framing orelse Framing{};
        if (fr.fill != null and fr.height_fraction != null) {
            return self.fail("shot \"{s}\": fill and height_fraction mean the same; use one", .{shot.id});
        }
        for ([_]?f32{ fr.fill, fr.height_fraction, shot.end_fill }) |f| {
            if (f) |x| if (x <= 0.0 or x > 20.0) return self.fail("shot \"{s}\": fill must be in (0, 20]", .{shot.id});
        }
        if (@abs(fr.yaw_deg) > 80.0 or @abs(fr.pitch_deg) > 80.0 or @abs(fr.yaw_deg + (shot.delta_yaw_deg orelse 0.0)) > 80.0) {
            return self.fail("shot \"{s}\": yaw and pitch must stay within 80 degrees of head-on", .{shot.id});
        }
        if (fr.fov_deg) |f| if (f < 8.0 or f > 110.0) return self.fail("shot \"{s}\": fov_deg must be in [8, 110]", .{shot.id});
        if (fr.distance_m) |d| if (d < 0.05 or d > 90.0) return self.fail("shot \"{s}\": distance_m must be in [0.05, 90]", .{shot.id});
        if (fr.max_width_fraction) |w| if (w <= 0.0) return self.fail("shot \"{s}\": max_width_fraction must be positive", .{shot.id});
        if (fr.distance_m != null and fr.fov_deg != null and (fr.fill orelse fr.height_fraction) != null) {
            return self.fail("shot \"{s}\": distance_m, fov_deg and fill can't all be set; drop one and it is solved", .{shot.id});
        }

        for (shot.objects, 0..) |a, k| {
            if (self.stage.findObjectIndex(a.id) == null) return self.fail("shot \"{s}\": no object \"{s}\" to move", .{ shot.id, a.id });
            for (shot.objects[0..k]) |prev| {
                if (std.mem.eql(u8, prev.id, a.id)) return self.fail("shot \"{s}\": object \"{s}\" is listed twice", .{ shot.id, a.id });
            }
            _ = EasingKind.fromString(a.easing) catch return self.fail("shot \"{s}\": object \"{s}\": unknown easing \"{s}\"", .{ shot.id, a.id, a.easing });
            if (a.z_m == null and a.position == null and a.rotation_deg == null and a.opacity == null) {
                return self.fail("shot \"{s}\": object \"{s}\": set z_m, position, rotation_deg or opacity", .{ shot.id, a.id });
            }
            if (a.z_m != null and a.position != null) return self.fail("shot \"{s}\": object \"{s}\": use z_m or position, not both", .{ shot.id, a.id });
            if (a.opacity) |o| if (o < 0.0 or o > 1.0) return self.fail("shot \"{s}\": object \"{s}\": opacity must be in [0, 1]", .{ shot.id, a.id });
        }
    }

    fn applyActions(self: *Compiler, shot: *const Shot, start: u32) !void {
        for (shot.objects) |a| {
            const oi = self.stage.findObjectIndex(a.id).?;
            const track = &self.tracks[oi];
            const is_hold = (EasingKind.fromString(a.easing) catch unreachable) == .hold;
            const wanted = a.duration_frames orelse if (is_hold) 0 else self.framesIn(0.3);
            const end = @min(start + wanted, @max(start, self.film_frames));
            if (track.actions.items.len > 0) {
                const last = &track.actions.items[track.actions.items.len - 1];
                if (last.f1 > start) {
                    try self.warn("object \"{s}\": the move from shot \"{s}\" is cut short by shot \"{s}\"", .{ a.id, last.shot, shot.id });
                    last.f1 = start;
                }
            }
            try track.actions.append(self.arena, .{
                .f0 = start,
                .f1 = end,
                .easing = a.easing,
                .shot = shot.id,
                .position = if (a.position) |p| .{ p[0], p[1], p[2] } else .{ null, null, a.z_m },
                .rotation = a.rotation_deg,
                .opacity = a.opacity,
            });
            self.objects[oi].keyframes = try track.keyframes(self.arena, self.fps);
        }
    }

    fn focusOn(self: *const Compiler, placed: *const PlacedSubject) Focus {
        return .{ .object = if (placed.object) |oi| self.objects[oi].id else null, .uv = placed.panel_uv };
    }

    /// The focus target the shot names, or `null` when it leaves focus on its subject.
    fn namedFocus(self: *Compiler, shot: *const Shot, t: f64) !?Focus {
        if (shot.focus_distance_m) |d| return .{ .distance_m = d };
        if (shot.focus_subject) |name| return self.focusOn(&try self.place(shot, name, t));
        if (shot.focus_object) |id| return .{ .object = id, .uv = shot.focus_uv orelse .{ 0.5, 0.5 } };
        if (shot.focus_uv) |uv| {
            const on = if (shot.subject) |name|
                (try self.place(shot, name, t)).object
            else
                edit_mod.primaryFocusObject(&self.stage);
            return .{ .object = if (on) |oi| self.objects[oi].id else null, .uv = uv };
        }
        return null;
    }

    fn frameSubject(self: *Compiler, shot: *const Shot, placed: *const PlacedSubject, yaw: f32, sizing: Sizing) !stage_mod.CameraPose {
        const fr = shot.framing orelse Framing{};
        return solveCamera(placed, yaw, fr.pitch_deg, fr.roll_deg, sizing, self.stage.lens.focal_length_mm, self.film_aspect) catch |err| switch (err) {
            error.SubjectTooSmall => self.fail("shot \"{s}\": subject \"{s}\" can't be that small in the picture", .{ shot.id, shot.subject.? }),
            error.FovOutOfRange => self.fail("shot \"{s}\": that fill at that distance needs a field of view outside 8 to 110 degrees", .{shot.id}),
            error.CameraInsideSubject => self.fail("shot \"{s}\": distance_m puts the camera inside subject \"{s}\"", .{ shot.id, shot.subject.? }),
        };
    }

    const ShotViews = struct { start: View, end: View, moves: bool };

    /// Solves the shot's first and last view. `t0`/`t1` are when those views are on screen, so a
    /// subject on a moving object is framed where it will be.
    fn solveShot(self: *Compiler, shot: *const Shot, prev: ?View, t0: f64, t1: f64) !ShotViews {
        const named0 = try self.namedFocus(shot, t0);
        const named1 = try self.namedFocus(shot, t1);
        const name = shot.subject orelse {
            const before = prev.?;
            const racks = shot.move == .rack_focus;
            return .{
                .start = .{ .camera = before.camera, .focus = if (racks) before.focus else named0 orelse before.focus, .look = shot.look },
                .end = .{ .camera = before.camera, .focus = named1 orelse before.focus, .look = shot.look },
                .moves = racks,
            };
        };

        const placed0 = try self.place(shot, name, t0);
        const placed1 = try self.place(shot, name, t1);
        const fr = shot.framing orelse Framing{};
        var size0 = Sizing{
            .fill = fr.fill orelse fr.height_fraction,
            .distance_m = fr.distance_m,
            .fov_deg = fr.fov_deg,
            .max_width = fr.max_width_fraction orelse std.math.inf(f32),
        };
        if (size0.fill == null and size0.distance_m == null) size0.fill = DEFAULT_FILL;

        const cam0 = try self.frameSubject(shot, &placed0, fr.yaw_deg, size0);
        var size1 = size0;
        var yaw1 = fr.yaw_deg;
        switch (shot.move) {
            .hold, .rack_focus => {},
            .orbit => yaw1 += shot.delta_yaw_deg orelse 18.0,
            .push, .pull => {
                // Keep the lens the first view ended up with, and move the camera.
                if (size0.fill != null and size0.distance_m != null) size1 = .{ .fill = size0.fill, .distance_m = null, .fov_deg = cam0.fov_deg, .max_width = size0.max_width };
                if (shot.end_fill) |f| {
                    if (size0.fill) |from| {
                        if ((shot.move == .push) != (f > from)) {
                            return self.fail("shot \"{s}\": {s} from fill {d} to end_fill {d} goes the wrong way", .{ shot.id, @tagName(shot.move), from, f });
                        }
                    }
                    size1.fill = f;
                    size1.distance_m = null;
                } else {
                    const amount = shot.amount orelse 0.25;
                    size1 = size1.scaled(if (shot.move == .push) 1.0 + amount else 1.0 - amount);
                }
                // The width limit applies to the wider end; past it a push would stand still.
                if (shot.move == .push and size1.max_width < std.math.inf(f32)) {
                    if (size1.fill) |to| size1.max_width *= @max(1.0, to / (size0.fill orelse to));
                }
            },
        }
        const cam1 = try self.frameSubject(shot, &placed1, yaw1, size1);

        const moving = shot.move != .hold;
        const focus0 = if (shot.move == .rack_focus) self.focusOn(&placed0) else named0 orelse self.focusOn(&placed0);
        const end = View{ .camera = cam1, .focus = named1 orelse self.focusOn(&placed1), .look = shot.look };
        return .{
            // A held shot is one view, framed where its subject comes to rest.
            .start = if (moving) .{ .camera = cam0, .focus = focus0, .look = shot.look } else end,
            .end = end,
            .moves = moving,
        };
    }

    fn pushKey(self: *Compiler, id: []const u8, suffix: []const u8, frame: u32, easing: []const u8, view: View) !void {
        try self.keys.append(self.arena, .{
            .id = try std.fmt.allocPrint(self.arena, "{s}{s}", .{ id, suffix }),
            .t_sec = self.time(frame),
            .easing = easing,
            .camera = view.camera,
            .overrides = .{
                .focus_object = view.focus.object,
                .focus_point_uv = view.focus.uv,
                .focus_distance_m = view.focus.distance_m,
            },
            .look = view.look,
        });
    }

    fn compile(self: *Compiler, script: *const ShotScript) !void {
        if (script.shots.len == 0) return self.fail("shots is empty", .{});
        try self.mergeLooks(script.looks);
        for (0..script.shots.len) |i| try self.checkShot(script, i);

        // When each shot starts, then how long it has before the next one.
        const starts = try self.arena.alloc(u32, script.shots.len);
        var next_free: i64 = 0;
        for (script.shots, starts, 0..) |*shot, *start, i| {
            const f = try self.shotStart(shot) orelse next_free;
            if (f < 0) return self.fail("shot \"{s}\" starts before the film does", .{shot.id});
            if (f >= self.film_frames) {
                return self.fail("shot \"{s}\" starts at {d:.3} s, but the film ends at {d:.3} s", .{ shot.id, self.time(@intCast(f)), self.stage.meta.duration_sec });
            }
            if (i > 0 and f <= starts[i - 1]) {
                return self.fail("shot \"{s}\" ({d:.3} s) must start after \"{s}\" ({d:.3} s)", .{ shot.id, self.time(@intCast(f)), script.shots[i - 1].id, self.time(starts[i - 1]) });
            }
            start.* = @intCast(f);
            next_free = f + (self.shotFrames(shot) orelse self.framesIn(1.0)) + (shot.hold_frames orelse self.framesIn(shot.hold_sec orelse 0.0));
        }

        var prev: ?View = null;
        for (script.shots, starts, 0..) |*shot, start, i| {
            const until = if (i + 1 < starts.len) starts[i + 1] else self.film_frames;
            const room = until - start;
            const is_cut = i == 0 or shot.cut;
            // A cut shot moves for its whole length; a continuous one travels, then rests.
            const wanted = self.shotFrames(shot) orelse if (is_cut) room else @min(room, self.framesIn(0.8));
            if (wanted > room) {
                try self.warn("shot \"{s}\": {d} frames don't fit before {s}; shortened to {d}", .{ shot.id, wanted, if (i + 1 < starts.len) script.shots[i + 1].id else "the end of the film", room });
            }
            const end = start + @max(1, @min(wanted, room));

            try self.applyActions(shot, start);
            // A still cut shows its subject right away, or once the shot's own object moves finish.
            var settled = end;
            if (is_cut and shot.move == .hold) {
                settled = start;
                for (shot.objects) |a| {
                    const acts = self.tracks[self.stage.findObjectIndex(a.id).?].actions.items;
                    settled = @max(settled, @min(acts[acts.len - 1].f1, until - 1));
                }
            }
            const views = try self.solveShot(shot, prev, self.time(start), self.time(settled));

            if (prev) |rest| {
                // Keep the last view still until this shot starts.
                if (self.keys.items[self.keys.items.len - 1].t_sec < self.time(start)) {
                    if (is_cut) {
                        try self.pushKey(script.shots[i - 1].id, ".out", start, "linear", rest);
                    } else {
                        try self.pushKey(shot.id, ".from", start, "linear", rest);
                    }
                }
            }
            if (is_cut) {
                try self.pushKey(shot.id, "", start, if (i == 0) "linear" else "hold", views.start);
                if (views.moves) try self.pushKey(shot.id, ".end", end, shot.easing, views.end);
            } else {
                try self.pushKey(shot.id, "", end, shot.easing, views.end);
            }
            if (shot.move == .orbit) self.keys.items[self.keys.items.len - 1].camera.arc = true;
            prev = views.end;
        }
        try self.keepAuthoredKeys();
        self.stage.keyframes = self.keys.items;
        self.promoteSchema();
    }

    /// The shot language doesn't author through, focus windows or key light overrides.
    /// Keep those edits by stable shot key id, and retain hand-inserted keys carrying them. A key
    /// that an earlier compile made for a shot or move that is gone is dropped. Both are reported.
    fn keepAuthoredKeys(self: *Compiler) !void {
        const generated = self.keys.items.len;
        var by_id: std.StringHashMapUnmanaged(usize) = .empty;
        for (self.stage.keyframes) |old| {
            const ov = old.overrides orelse stage_mod.KeyframeOverrides{};
            if (old.camera.through == null and ov.focus_window == null and
                ov.light_pool_color == null and ov.light_pool_spread == null) continue;
            if (by_id.count() == 0) {
                for (self.keys.items, 0..) |key, i| try by_id.put(self.arena, key.id, i);
            }
            if (by_id.get(old.id)) |i| {
                const key = &self.keys.items[i];
                key.camera.through = old.camera.through;
                key.overrides.?.focus_window = ov.focus_window;
                key.overrides.?.light_pool_color = ov.light_pool_color;
                key.overrides.?.light_pool_spread = ov.light_pool_spread;
            } else if (self.isStaleShotKey(old.id, &by_id)) {
                try self.warn("keyframe \"{s}\" ({d:.3} s) belonged to a shot or move that is no longer in the script; dropped it with its through, focus window and key light edits", .{ old.id, old.t_sec });
            } else {
                try self.warn("keyframe \"{s}\" ({d:.3} s) matches no shot; kept it because it has through, focus window or key light edits. Delete it if it's left over from an earlier script", .{ old.id, old.t_sec });
                try self.keys.append(self.arena, old);
            }
        }
        // The last key at a time owns that frame. Preserve cut order and let the script land.
        if (self.keys.items.len != generated) std.mem.sort(stage_mod.Keyframe, self.keys.items, &by_id, struct {
            fn earlier(ids: *const std.StringHashMapUnmanaged(usize), a: stage_mod.Keyframe, b: stage_mod.Keyframe) bool {
                if (a.t_sec != b.t_sec) return a.t_sec < b.t_sec;
                return !ids.contains(a.id) and ids.contains(b.id);
            }
        }.earlier);
    }

    /// True when `id`, which the script didn't produce, can only come from an earlier compile. `pushKey`
    /// writes `<shot>.out`, `.from` and `.end` only next to a plain `<shot>` key, so a pair in the old
    /// stage, or a suffix on a current shot, gives it away. A lone key could be anyone's.
    fn isStaleShotKey(self: *const Compiler, id: []const u8, by_id: *const std.StringHashMapUnmanaged(usize)) bool {
        for ([_][]const u8{ ".out", ".from", ".end" }) |suffix| {
            if (std.mem.endsWith(u8, id, suffix)) {
                const shot = id[0 .. id.len - suffix.len];
                if (by_id.contains(shot)) return true;
                for (self.stage.keyframes) |kf| if (std.mem.eql(u8, kf.id, shot)) return true;
            }
            for (self.stage.keyframes) |kf| {
                if (kf.id.len == id.len + suffix.len and std.mem.startsWith(u8, kf.id, id) and std.mem.endsWith(u8, kf.id, suffix)) return true;
            }
        }
        return false;
    }

    fn shotFrames(self: *const Compiler, shot: *const Shot) ?u32 {
        if (shot.duration_frames) |f| return f;
        return @max(1, self.framesIn(shot.duration_sec orelse return null));
    }

    fn mergeLooks(self: *Compiler, looks: []const stage_mod.NamedLook) !void {
        if (looks.len == 0) return;
        var merged: std.ArrayList(stage_mod.NamedLook) = .empty;
        try merged.appendSlice(self.arena, self.stage.looks orelse &.{});
        next: for (looks, 0..) |lk, i| {
            if (lk.id.len == 0) return self.fail("looks[{d}]: id is empty", .{i});
            for (looks[0..i]) |prev| {
                if (std.mem.eql(u8, prev.id, lk.id)) return self.fail("looks[{d}]: duplicate id \"{s}\"", .{ i, lk.id });
            }
            for (merged.items) |*have| {
                if (std.mem.eql(u8, have.id, lk.id)) {
                    have.* = lk;
                    continue :next;
                }
            }
            try merged.append(self.arena, lk);
        }
        self.stage.looks = merged.items;
    }

    /// Raises `schema_version` only as far as what was written needs.
    fn promoteSchema(self: *Compiler) void {
        self.stage.ensureV5();
        if (self.stage.looks != null or self.stage.anchors != null or self.stage.objects != null) {
            self.stage.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V4);
            return;
        }
        for (self.stage.keyframes) |kf| {
            if (kf.camera.arc orelse false) self.stage.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V4);
            if (std.mem.eql(u8, kf.easing, "hold")) self.stage.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V2);
        }
    }

    // -- auto --------------------------------------------------------------

    const Beat = struct { t: f64, subject: []const u8, center: Vec3 };

    /// Interactions worth showing, in film order: clicks, presses, the start of each typing run,
    /// and the moments anchored elements appear.
    fn collectBeats(self: *Compiler) ![]Beat {
        var beats: std.ArrayList(Beat) = .empty;
        for (self.in.manifests) |*m| {
            var last_key: ?*const CaptureEvent = null;
            for (m.events) |*ev| {
                const is_key = std.mem.eql(u8, ev.kind, "key");
                if (!is_key and !std.mem.eql(u8, ev.kind, "click") and !std.mem.eql(u8, ev.kind, "press")) continue;
                if (is_key) {
                    defer last_key = ev;
                    if (last_key) |k| {
                        if (@as(f64, @floatFromInt(ev.frame -| k.frame)) < m.fps and std.meta.eql(k.uv, ev.uv)) continue;
                    }
                }
                try self.addBeat(&beats, self.cueTime(ev.id).?, ev.id);
            }
            for (m.subjects) |sub| {
                for (sub.frames, 0..) |fr, k| {
                    if (!fr.visible or fr.bounds == null) continue;
                    if (k == 0 and fr.frame == 0) break;
                    const clip_sec = @as(f64, @floatFromInt(fr.frame)) / m.fps;
                    const use = self.clipUseForClipTime(m, clip_sec);
                    try self.addBeat(&beats, if (use) |u| stageTimeFor(u.state, clip_sec) else clip_sec, sub.id);
                    break;
                }
            }
        }
        for (self.stage.anchors orelse &.{}) |an| {
            if (an.t_sec) |t| {
                if (t > 0.0) try self.addBeat(&beats, t, an.id);
            }
        }
        if (beats.items.len == 0) {
            // Nothing has a time, so visit the named elements (or extra panels) at an even pace.
            var names: std.ArrayList([]const u8) = .empty;
            for (self.stage.anchors orelse &.{}) |an| try names.append(self.arena, an.id);
            if (names.items.len == 0) {
                const primary = edit_mod.primaryFocusObject(&self.stage);
                for (self.objects, 0..) |*obj, oi| {
                    if (oi != primary and obj.effectiveSpace() == .world) try names.append(self.arena, obj.id);
                }
            }
            for (names.items, 0..) |name, i| {
                const u = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(names.items.len));
                try self.addBeat(&beats, self.stage.meta.duration_sec * (0.1 + 0.5 * u), name);
            }
        }
        std.mem.sort(Beat, beats.items, {}, struct {
            fn lessThan(_: void, a: Beat, b: Beat) bool {
                return a.t < b.t;
            }
        }.lessThan);
        return beats.items;
    }

    fn addBeat(self: *Compiler, beats: *std.ArrayList(Beat), t: f64, subject: []const u8) !void {
        if (t < 0.0 or t >= self.stage.meta.duration_sec) return;
        if (try self.locate(subject, t) == null) return;
        // Something off-panel or on a screen plate just isn't worth a shot here.
        const placed = self.place(&.{ .id = "auto" }, subject, t) catch |err| switch (err) {
            error.InvalidShotScript => return,
            else => return err,
        };
        if (placed.object) |oi| {
            if (!timeline_mod.evaluateObject(&self.objects[oi], t).isVisible()) return;
        }
        try beats.append(self.arena, .{ .t = t, .subject = subject, .center = placed.center });
    }

    /// Plans the film: a close push on the first interaction, a focus rack to each next one that
    /// lands as it happens, then a pull back that settles on the whole panel.
    fn planAuto(self: *Compiler) !ShotScript {
        const film = self.stage.meta.duration_sec;
        const hero_sec = @min(1.6, film * 0.35);
        const hero_latest = film - hero_sec - @min(0.6, film * 0.12);

        const all = try self.collectBeats();
        var beats: std.ArrayList(Beat) = .empty;
        for (all) |b| {
            if (b.t > hero_latest - 0.3 and beats.items.len > 0) break;
            if (beats.items.len > 0) {
                const last = beats.items[beats.items.len - 1];
                if (b.t - last.t < 1.0) continue;
                if (cam_mod.length(cam_mod.sub(b.center, last.center)) < 0.03 * self.stage.stage.plane_width_m) continue;
            }
            try beats.append(self.arena, b);
        }
        // More than five moves reads as restless; keep the first and spread the rest.
        const MAX_BEATS = 5;
        if (beats.items.len > MAX_BEATS) {
            for (1..MAX_BEATS) |i| beats.items[i] = beats.items[i * (beats.items.len - 1) / (MAX_BEATS - 1)];
            beats.items.len = MAX_BEATS;
        }

        const travel: f64 = 0.7;
        const last_t = if (beats.items.len > 0) beats.items[beats.items.len - 1].t else 0.0;
        const hero_start = std.math.clamp(@max(last_t + 0.6, film * 0.6), @min(hero_latest, film * 0.3), hero_latest);

        var shots: std.ArrayList(Shot) = .empty;
        const opening = if (beats.items.len > 0) beats.items[0].subject else WHOLE_FRAME;
        const first_move = if (beats.items.len > 1) beats.items[1].t - travel else hero_start;
        const open_fill: f32 = if (beats.items.len > 0) try self.autoFill(opening, beats.items[0].t) else 1.5;
        try shots.append(self.arena, .{
            .id = "open",
            .at = .{ .sec = 0.0 },
            .duration_sec = if (beats.items.len > 0) std.math.clamp(beats.items[0].t + 0.3, @min(0.8, first_move), first_move) else first_move,
            .easing = "cubic_out",
            .subject = opening,
            .framing = .{ .fill = open_fill, .yaw_deg = -14.0, .pitch_deg = 7.0, .max_width_fraction = if (beats.items.len > 0) 0.7 else null },
            .move = .push,
            .amount = 0.2,
        });
        for (beats.items[@min(1, beats.items.len)..], 1..) |b, i| {
            const side: f32 = if (i % 2 == 1) 12.0 else -12.0;
            try shots.append(self.arena, .{
                .id = try std.fmt.allocPrint(self.arena, "beat_{d}", .{i}),
                .at = .{ .sec = b.t - travel },
                .duration_sec = travel,
                .subject = b.subject,
                .framing = .{ .fill = try self.autoFill(b.subject, b.t), .yaw_deg = side, .pitch_deg = 5.0, .max_width_fraction = 0.75 },
                .move = .rack_focus,
            });
        }
        try shots.append(self.arena, .{
            .id = "hero",
            .at = .{ .sec = hero_start },
            .duration_sec = hero_sec,
            .subject = WHOLE_FRAME,
            .framing = .{ .fill = 0.84, .yaw_deg = 3.0, .pitch_deg = 2.0, .max_width_fraction = 0.88 },
        });
        return .{ .shots = shots.items };
    }

    /// Fill that shows about a third of the panel's height, so a small button keeps its context.
    fn autoFill(self: *Compiler, subject: []const u8, t: f64) !f32 {
        const sub = try self.place(&.{ .id = "auto" }, subject, t);
        const whole = try self.place(&.{ .id = "auto" }, WHOLE_FRAME, t);
        const h = cam_mod.length(cam_mod.sub(sub.corners[0], sub.corners[3]));
        const panel_h = cam_mod.length(cam_mod.sub(whole.corners[0], whole.corners[3]));
        return std.math.clamp(h / (0.34 * panel_h), 0.06, 0.55);
    }
};

/// Compiles `script` against a stage and returns the new stage, allocated in `arena` (it also
/// borrows from `in` and `script`). Camera keys are replaced except for the edits described in
/// `keepAuthoredKeys`. Objects named by actions get their keyframes rebuilt. States, audio,
/// cues, capture settings and other objects are untouched.
/// Running it again on its own output gives the same result.
pub fn compileShots(arena: Allocator, in: CompileInput, script: *const ShotScript, diag: *Diagnostics) !CompiledStage {
    var c = try Compiler.init(arena, in, diag);
    try c.compile(script);
    c.stage.validate() catch |err| {
        diag.set("the compiled stage is invalid: {s}", .{@errorName(err)});
        return error.InvalidShotScript;
    };
    var object_keyframes: usize = 0;
    for (c.tracks, c.objects) |*track, obj| {
        if (track.actions.items.len > 0) object_keyframes += obj.keyframes.len;
    }
    return .{ .stage = c.stage, .object_keyframes = object_keyframes, .warnings = c.warnings.items };
}

/// Plans a multi-beat film from the stage's interactions and anchors. Same input, same plan.
pub fn planAutoScript(arena: Allocator, in: CompileInput, diag: *Diagnostics) !ShotScript {
    var c = try Compiler.init(arena, in, diag);
    return c.planAuto();
}

// ---------------------------------------------------------------------------
// Capture Bundle import
// ---------------------------------------------------------------------------

pub const ImportOptions = struct {
    project_dir: []const u8,
    bundle_dir: []const u8,
    /// Stage time where the clip starts. Default: where a state with the same clip id already is,
    /// else 0 for a new or untouched starter project, else the end of the film.
    at_sec: ?f64 = null,
};

pub const ImportSummary = struct {
    clip_id: []const u8,
    at_sec: f64,
    cues: usize,
    anchors: usize,
    layers: usize,
};

const FileCopy = struct { from: []const u8, to: []const u8 };

const Imported = struct {
    stage: Stage,
    summary: ImportSummary,
    /// `from` is a path, `to` a name under `frames/`.
    copies: []const FileCopy,
    manifest_name: []const u8,
    manifest_bytes: []const u8,

    fn writeFiles(self: *const Imported, arena: Allocator, project_dir: []const u8) !void {
        const io = safe_fs.defaultIo();
        try safe_fs.ensureDirPath(project_dir);
        var frames_dir = try safe_fs.ensureSubdirNoSymlink(project_dir, &.{"frames"});
        defer frames_dir.close(io);
        for (self.copies) |c| {
            try safe_fs.rejectSymlinkPath(try std.Io.Dir.path.join(arena, &.{ project_dir, "frames", c.to }));
            try std.Io.Dir.cwd().copyFile(c.from, frames_dir, c.to, io, .{});
        }
        const manifest_path = try std.Io.Dir.path.join(arena, &.{ project_dir, "frames", self.manifest_name });
        try safe_fs.writeFileAtomicNoSymlink(manifest_path, self.manifest_bytes);
    }
};

/// Imports a Capture Bundle (docs/capture-bundle.md) into `<project_dir>/stage.json`: copies the
/// media into `frames/` and adds the clip's state, `ix.*` cues, anchors and layers. Re-importing a
/// clip replaces what it added before. Camera, audio and everything else stay as they are.
pub fn importBundle(arena: Allocator, opts: ImportOptions, diag: *Diagnostics) !ImportSummary {
    const stage_path = try std.Io.Dir.path.join(arena, &.{ opts.project_dir, "stage.json" });
    var loaded: ?stage_mod.LoadedStage = stage_mod.loadFromFile(arena, stage_path) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    const imported = try prepareImport(arena, opts, if (loaded) |*l| l.stage() else null, diag);
    try imported.writeFiles(arena, opts.project_dir);
    try stage_mod.saveAtomic(arena, stage_path, &imported.stage);
    return imported.summary;
}

fn isSafeId(id: []const u8) bool {
    if (id.len == 0) return false;
    for (id) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return false;
    return true;
}

fn bundleFail(diag: *Diagnostics, comptime fmt: []const u8, args: anytype) error{InvalidBundle} {
    diag.set("capture bundle: " ++ fmt, args);
    return error.InvalidBundle;
}

/// `<bundle>/<file>` after checking that it is a plain file name of a supported, existing type.
fn bundleMedia(arena: Allocator, bundle_dir: []const u8, file: []const u8, diag: *Diagnostics) ![]const u8 {
    if (!safe_fs.isSafePathSegment(file)) return bundleFail(diag, "\"{s}\" must be a file name inside the bundle, without folders", .{file});
    const ext = std.Io.Dir.path.extension(file);
    if (!video_source.isVideoPath(file) and !std.ascii.eqlIgnoreCase(ext, ".png")) {
        return bundleFail(diag, "\"{s}\" is not a .mov, .mp4, .mkv, .webm, .m4v or .png file", .{file});
    }
    const full = try std.Io.Dir.path.join(arena, &.{ bundle_dir, file });
    const st = std.Io.Dir.cwd().statFile(safe_fs.defaultIo(), full, .{ .follow_symlinks = false }) catch
        return bundleFail(diag, "\"{s}\" is missing", .{file});
    if (st.kind != .file) return bundleFail(diag, "\"{s}\" is not a regular file", .{file});
    return full;
}

fn mediaAspect(arena: Allocator, path: []const u8) ?f32 {
    return if (video_source.isVideoPath(path)) video_source.probeVideoAspect(arena, path) else timeline_mod.readPngAspect(path);
}

fn baseKeyId(id: []const u8) []const u8 {
    return if (std.mem.find(u8, id, WAS_MARK)) |cut| id[0..cut] else id;
}

fn filesByteEqual(path_a: []const u8, path_b: []const u8) !bool {
    const io = safe_fs.defaultIo();
    const cwd = std.Io.Dir.cwd();
    const sa = cwd.statFile(io, path_a, .{ .follow_symlinks = false }) catch return false;
    const sb = cwd.statFile(io, path_b, .{ .follow_symlinks = false }) catch return false;
    if (sa.kind != .file or sb.kind != .file or sa.size != sb.size) return false;
    var fa = cwd.openFile(io, path_a, .{}) catch return false;
    defer fa.close(io);
    var fb = cwd.openFile(io, path_b, .{}) catch return false;
    defer fb.close(io);
    var ba: [64 * 1024]u8 = undefined;
    var bb: [64 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (offset < sa.size) {
        const want: usize = @intCast(@min(@as(u64, ba.len), sa.size - offset));
        const na = fa.readPositionalAll(io, ba[0..want], offset) catch return false;
        const nb = fb.readPositionalAll(io, bb[0..want], offset) catch return false;
        if (na != want or nb != want or !std.mem.eql(u8, ba[0..na], bb[0..nb])) return false;
        offset += want;
    }
    return true;
}

fn fileBytesEqual(arena: Allocator, path: []const u8, expected: []const u8) bool {
    const io = safe_fs.defaultIo();
    const st = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    if (st.kind != .file or st.size != expected.len) return false;
    const got = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(MAX_JSON_BYTES)) catch return false;
    return std.mem.eql(u8, got, expected);
}

// Preflight every destination against the original stage, including shared
// references and files on disk that no state claims.
fn checkDestination(
    arena: Allocator,
    dir: []const u8,
    existing: ?*const Stage,
    file: []const u8,
    owner: ?*const stage_mod.UiState,
    expected_src_path: ?[]const u8,
    expected_bytes: ?[]const u8,
    diag: *Diagnostics,
) !void {
    const rel = try std.mem.concat(arena, u8, &.{ "frames/", file });
    if (existing) |s| {
        const objects = s.objects orelse &.{};
        for (0..objects.len + 1) |i| {
            for (if (i == 0) s.states else objects[i - 1].states) |*st| {
                if (st != owner and std.mem.eql(u8, st.source, rel))
                    return bundleFail(diag, "{s} belongs to another state", .{rel});
            }
        }
    }
    const path = try std.Io.Dir.path.join(arena, &.{ dir, rel });
    const stat = std.Io.Dir.cwd().statFile(safe_fs.defaultIo(), path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (stat.kind == .file) {
        if (owner) |st| {
            if (std.mem.eql(u8, st.source, rel)) return;
            if (std.mem.endsWith(u8, file, ".events.json")) {
                const previous = try readManifest(arena, path, diag);
                if (std.mem.eql(u8, previous.clip_id, st.id) and std.mem.eql(u8, previous.file, std.Io.Dir.path.basename(st.source))) return;
            }
        }
        // Allow idempotent retries (e.g. after a failed script or repeated `--out-stage`) when the
        // unclaimed file on disk is already byte-identical to what this import would write.
        if (expected_src_path) |src_p| {
            if (try filesByteEqual(path, src_p)) return;
        }
        if (expected_bytes) |exp| {
            if (fileBytesEqual(arena, path, exp)) return;
        }
    }
    return bundleFail(diag, "refusing to overwrite unrelated file {s}", .{rel});
}

fn prepareImport(arena: Allocator, opts: ImportOptions, existing: ?*const Stage, diag: *Diagnostics) !Imported {
    const manifest_path = try findBundleManifest(arena, opts.bundle_dir, diag);
    var m = try readManifest(arena, manifest_path, diag);
    if (!isSafeId(m.clip_id)) return bundleFail(diag, "clip_id \"{s}\" must use letters, digits, \"_\" and \"-\"", .{m.clip_id});

    var copies: std.ArrayList(FileCopy) = .empty;
    const media = try bundleMedia(arena, opts.bundle_dir, m.file, diag);
    const page_aspect = mediaAspect(arena, media) orelse return bundleFail(diag, "can't read the size of \"{s}\"", .{m.file});
    const clip_file = try std.fmt.allocPrint(arena, "{s}{s}", .{ m.clip_id, std.Io.Dir.path.extension(m.file) });
    try copies.append(arena, .{ .from = media, .to = clip_file });
    m.file = clip_file;

    // Cue ids get the same `ix.<clip>.<kind>.<name>` form `dolly capture` uses, so foley globs and
    // re-imports work for every producer.
    const ix_prefix = try std.fmt.allocPrint(arena, "ix.{s}.", .{m.clip_id});
    const events = try arena.dupe(CaptureEvent, m.events);
    for (events, 0..) |*ev, i| {
        if (!std.mem.startsWith(u8, ev.id, ix_prefix)) {
            if (!isSafeId(ev.kind) or !isSafeId(ev.id)) {
                return bundleFail(diag, "event \"{s}\" ({s}): use letters, digits, \"_\" and \"-\", or a full \"{s}<kind>.<name>\" id", .{ ev.id, ev.kind, ix_prefix });
            }
            ev.id = try std.fmt.allocPrint(arena, "{s}{s}.{s}", .{ ix_prefix, ev.kind, ev.id });
        }
        for (events[0..i]) |prev| {
            if (std.mem.eql(u8, prev.id, ev.id)) return bundleFail(diag, "two events end up with the id \"{s}\"", .{ev.id});
        }
    }
    m.events = events;

    var s: Stage = if (existing) |e| e.* else blk: {
        var fresh = stage_mod.makePreset(std.Io.Dir.path.basename(opts.project_dir), .macro_reveal);
        if (fresh.meta.name.len == 0 or std.mem.eql(u8, fresh.meta.name, ".")) fresh.meta.name = m.clip_id;
        break :blk fresh;
    };
    const is_still = !video_source.isVideoPath(clip_file);
    const clip_sec: f64 = @as(f64, @floatFromInt(m.frames)) / m.fps;

    // Object that shows the page: `null` while the stage is a single plane.
    const page_idx = edit_mod.primaryFocusObject(&s);
    if (s.objects != null and page_idx == null) return bundleFail(diag, "the stage only has screen plates, so there is no panel for the clip", .{});
    const old_states = if (page_idx) |oi| s.objects.?[oi].states else s.states;
    const old_clip = for (old_states) |*st| {
        if (std.mem.eql(u8, st.id, m.clip_id)) break st;
    } else null;
    const manifest_name = try std.fmt.allocPrint(arena, "{s}.events.json", .{m.clip_id});
    try checkDestination(arena, opts.project_dir, existing, clip_file, old_clip, media, null, diag);
    const prev_manifest: ?EventsManifest = if (old_clip) |oc| blk_pm: {
        const ext = std.Io.Dir.path.extension(oc.source);
        const rel = try std.fmt.allocPrint(arena, "{s}.events.json", .{oc.source[0 .. oc.source.len - ext.len]});
        const full = try std.Io.Dir.path.join(arena, &.{ opts.project_dir, rel });
        var tmp_diag = Diagnostics{};
        break :blk_pm readManifest(arena, full, &tmp_diag) catch null;
    } else null;

    var only_starters = old_states.len > 0;
    for (old_states) |st| {
        if (!std.mem.eql(u8, st.source, sample_assets.SAMPLE_STUDIO_REL) and
            !std.mem.eql(u8, st.source, sample_assets.SAMPLE_PALETTE_REL)) only_starters = false;
    }
    const at_sec = opts.at_sec orelse blk: {
        if (only_starters) break :blk 0.0;
        for (old_states) |st| if (std.mem.eql(u8, st.id, m.clip_id)) break :blk st.t_sec;
        break :blk stage_mod.snapToFrameGrid(s.meta.duration_sec, @floatFromInt(s.meta.fps));
    };

    // State: replaces the same clip and untouched starter frames.
    var states: std.ArrayList(stage_mod.UiState) = .empty;
    for (old_states) |st| {
        if (only_starters or std.mem.eql(u8, st.id, m.clip_id)) continue;
        try states.append(arena, st);
    }
    try states.append(arena, .{
        .id = m.clip_id,
        .label = m.label,
        .t_sec = at_sec,
        .source = try std.fmt.allocPrint(arena, "frames/{s}", .{clip_file}),
    });
    std.mem.sort(stage_mod.UiState, states.items, {}, struct {
        fn lessThan(_: void, a: stage_mod.UiState, b: stage_mod.UiState) bool {
            return a.t_sec < b.t_sec;
        }
    }.lessThan);

    // Cues: keep everything that isn't from this clip or about a removed state.
    var cues: std.ArrayList(stage_mod.Cue) = .empty;
    for (s.cues) |cue| {
        if (std.mem.startsWith(u8, cue.id, ix_prefix)) continue;
        if (only_starters) {
            if (std.mem.eql(u8, cue.id, "palette_open") or std.mem.eql(u8, cue.id, "palette_tick")) continue;
        }
        try cues.append(arena, cue);
    }
    for (events) |*ev| {
        ev.t_sec = at_sec + @as(f64, @floatFromInt(ev.frame)) / m.fps;
        try cues.append(arena, .{ .id = ev.id, .label = ev.label, .t_sec = ev.t_sec.?, .kind = "marker" });
    }
    std.mem.sort(stage_mod.Cue, cues.items, {}, struct {
        fn lessThan(_: void, a: stage_mod.Cue, b: stage_mod.Cue) bool {
            return a.t_sec < b.t_sec;
        }
    }.lessThan);
    s.cues = cues.items;

    const clip_end = at_sec + if (is_still) @max(2.0, clip_sec) else clip_sec;
    if (only_starters or existing == null) {
        s.meta.duration_sec = @max(0.25, clip_end);
        if (m.logical) |l| s.surface.virtual_resolution = l;
    } else {
        s.meta.duration_sec = @max(s.meta.duration_sec, clip_end);
    }

    // Layers turn a single-plane stage into an object stage with the page underneath.
    const layers = try arena.dupe(BundleLayer, m.layers);
    var page_id: ?[]const u8 = if (page_idx) |oi| s.objects.?[oi].id else null;
    if (layers.len > 0 or page_idx != null) {
        var objects: std.ArrayList(StageObject) = .empty;
        if (page_idx) |oi| {
            try objects.appendSlice(arena, s.objects.?);
            objects.items[oi].states = states.items;
        } else {
            page_id = "page";
            try objects.append(arena, .{ .id = "page", .states = states.items });
        }
        var page = objects.items[page_idx orelse 0];
        if (layers.len > 0 and page.keyframes.len == 0 and (page.pose.position[2] == 0 or page.pose.position[2] == -0.0002)) {
            objects.items[page_idx orelse 0].pose.position[2] = -0.0002;
            page.pose.position[2] = 0; // Keep the layer flush on re-import as well.
        }
        const next_cut = for (states.items) |st| {
            if (st.t_sec > at_sec) break st.t_sec;
        } else null;
        const page_w = page.effectivePlaneWidth(s.stage);
        const page_h = page_w / page_aspect;
        for (layers, 0..) |*ly, i| {
            if (!isSafeId(ly.id) or std.mem.eql(u8, ly.id, page.id)) return bundleFail(diag, "layer id \"{s}\" is empty, taken or has characters other than letters, digits, \"_\" and \"-\"", .{ly.id});
            for (layers[0..i]) |prev| {
                if (std.mem.eql(u8, prev.id, ly.id)) return bundleFail(diag, "duplicate layer \"{s}\"", .{ly.id});
            }
            checkBounds("capture bundle", ly.id, ly.bounds, diag) catch return error.InvalidBundle;
            const layer_media = try bundleMedia(arena, opts.bundle_dir, ly.file, diag);
            const layer_aspect = mediaAspect(arena, layer_media) orelse return bundleFail(diag, "can't read the size of \"{s}\"", .{ly.file});
            const b = ly.bounds;
            const want = (b[2] - b[0]) / (b[3] - b[1]) * page_aspect;
            if (@abs(layer_aspect / want - 1.0) > 0.03) {
                return bundleFail(diag, "layer \"{s}\": the image is {d:.3}:1 but its bounds are {d:.3}:1", .{ ly.id, layer_aspect, want });
            }
            const file = try std.fmt.allocPrint(arena, "{s}-{s}{s}", .{ m.clip_id, ly.id, std.Io.Dir.path.extension(ly.file) });
            const prior = s.findObjectIndex(ly.id);
            if (prior) |oi| {
                const old_obj = s.objects.?[oi];
                const old = old_obj.states;
                const old_base = if (old.len == 1) std.Io.Dir.path.basename(old[0].source) else "";
                const manifest_owns = if (prev_manifest) |pm| blk_mo: {
                    if (!std.mem.eql(u8, pm.clip_id, m.clip_id)) break :blk_mo false;
                    for (pm.layers) |ply| {
                        if (std.mem.eql(u8, ply.id, ly.id) and std.mem.eql(u8, ply.file, old_base)) break :blk_mo true;
                    }
                    break :blk_mo false;
                } else false;
                const has_bundle_start = for (old_obj.keyframes) |okf| {
                    if (std.mem.eql(u8, baseKeyId(okf.id), "bundle.start")) break true;
                } else false;
                if (old_clip == null or (!manifest_owns and !has_bundle_start) or
                    old.len != 1 or !std.mem.eql(u8, std.Io.Dir.path.dirname(old[0].source) orelse "", "frames") or
                    !std.mem.eql(u8, std.Io.Dir.path.stem(old[0].source), std.Io.Dir.path.stem(file)))
                {
                    diag.set("capture bundle: layer \"{s}\" belongs to another object", .{ly.id});
                    return error.ObjectIdCollision;
                }
            }
            try checkDestination(arena, opts.project_dir, existing, file, if (prior) |oi| &s.objects.?[oi].states[0] else null, layer_media, null, diag);
            try copies.append(arena, .{ .from = layer_media, .to = file });
            ly.file = file;

            const st = try arena.alloc(stage_mod.UiState, 1);
            st[0] = .{ .id = ly.id, .t_sec = at_sec, .source = try std.fmt.allocPrint(arena, "frames/{s}", .{file}) };
            const base_pos = page.pose.position;
            var obj = StageObject{
                .id = ly.id,
                .label = ly.label,
                .pose = .{ .position = .{
                    base_pos[0] + (0.5 * (b[0] + b[2]) - 0.5) * page_w,
                    base_pos[1] + (0.5 - 0.5 * (b[1] + b[3])) * page_h,
                    base_pos[2] + ly.z_lift_m,
                } },
                .plane_width_m = (b[2] - b[0]) * page_w,
                .alpha_mode = "texture_alpha",
                .states = st,
            };
            var keys: std.ArrayList(stage_mod.ObjectKeyframe) = .empty;
            var pose = obj.pose;
            pose.opacity = 0;
            if (at_sec > 0) try keys.append(arena, .{ .id = "bundle.pre", .t_sec = 0, .easing = "hold", .pose = pose });
            pose.opacity = 1;
            try keys.append(arena, .{ .id = "bundle.start", .t_sec = at_sec, .easing = "hold", .pose = pose });
            pose.opacity = 0;
            if (next_cut) |t| try keys.append(arena, .{ .id = "bundle.end", .t_sec = t, .easing = "hold", .pose = pose });
            obj.keyframes = keys.items;
            if (prior) |oi| objects.items[oi] = obj else try objects.append(arena, obj);
        }
        // Recompute `bundle.end` for every existing bundle-owned layer so appending a later clip
        // hides earlier clips' layers when the page switches past them (even if `direct` renamed
        // `bundle.start`/`bundle.end` with `@was:` during an earlier scripted compile).
        const page_slot = page_idx orelse 0;
        for (objects.items, 0..) |*obj, oi| {
            if (oi == page_slot) continue;
            const start_kf = for (obj.keyframes) |okf| {
                if (std.mem.eql(u8, baseKeyId(okf.id), "bundle.start")) break okf;
            } else continue;
            const obj_next_cut = for (states.items) |st| {
                if (st.t_sec > start_kf.t_sec) break st.t_sec;
            } else null;
            var rebuilt: std.ArrayList(stage_mod.ObjectKeyframe) = .empty;
            for (obj.keyframes) |okf| {
                if (std.mem.eql(u8, baseKeyId(okf.id), "bundle.end")) continue;
                if (obj_next_cut) |cut_t| {
                    if (std.mem.startsWith(u8, okf.id, OWNED_PREFIX) and okf.t_sec >= cut_t) continue;
                }
                try rebuilt.append(arena, okf);
            }
            if (obj_next_cut) |cut_t| {
                var end_pose = obj.pose;
                end_pose.opacity = 0;
                try rebuilt.append(arena, .{ .id = "bundle.end", .t_sec = cut_t, .easing = "hold", .pose = end_pose });
                std.mem.sort(stage_mod.ObjectKeyframe, rebuilt.items, {}, struct {
                    fn lessThan(_: void, a: stage_mod.ObjectKeyframe, b: stage_mod.ObjectKeyframe) bool {
                        return a.t_sec < b.t_sec;
                    }
                }.lessThan);
            }
            obj.keyframes = rebuilt.items;
        }
        s.objects = objects.items;
        s.states = &.{};
    } else {
        s.states = states.items;
    }
    m.layers = layers;

    var anchors: std.ArrayList(stage_mod.StageAnchor) = .empty;
    try anchors.appendSlice(arena, s.anchors orelse &.{});
    var anchor_count: usize = 0;
    const subjects = try arena.dupe(CaptureSubject, m.subjects);
    m.subjects = subjects;
    for (subjects) |*sub| {
        var t_sec: f64 = at_sec;
        const raw = sub.bounds orelse blk: {
            for (sub.frames) |fr| {
                if (!fr.visible) continue;
                t_sec = at_sec + @as(f64, @floatFromInt(fr.frame)) / m.fps;
                break :blk fr.bounds orelse continue;
            }
            continue;
        };
        const is_layer = for (layers) |ly| {
            if (std.mem.eql(u8, ly.id, sub.id)) break true;
        } else false;
        // A layer's texture holds only the layer, so its anchor is the whole texture.
        if (is_layer) sub.mode = "rgba";
        var bounds = if (is_layer) stage_mod.FULL_UV_RECT else raw;
        for (&bounds) |*v| v.* = std.math.clamp(v.*, 0.0, 1.0);
        if (bounds[2] <= bounds[0] or bounds[3] <= bounds[1]) continue;
        const an = stage_mod.StageAnchor{
            .id = sub.id,
            .object_id = if (is_layer) sub.id else page_id,
            .selector = sub.selector,
            .uv_bounds = bounds,
            .t_sec = t_sec,
        };
        anchor_count += 1;
        for (anchors.items) |*have| {
            if (std.mem.eql(u8, have.id, an.id)) {
                have.* = an;
                break;
            }
        } else try anchors.append(arena, an);
    }
    if (anchors.items.len > 0) s.anchors = anchors.items;
    if (s.anchors != null or s.objects != null) s.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V4);
    s.ensureV5();

    s.validate() catch |err| return bundleFail(diag, "importing it would make the stage invalid: {s}", .{@errorName(err)});

    var out: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(m, .{ .whitespace = .indent_2, .emit_null_optional_fields = false }, &out.writer);
    try out.writer.writeByte('\n');
    try checkDestination(arena, opts.project_dir, existing, manifest_name, old_clip, null, out.written(), diag);
    return .{
        .stage = s,
        .summary = .{ .clip_id = m.clip_id, .at_sec = at_sec, .cues = events.len, .anchors = anchor_count, .layers = layers.len },
        .copies = copies.items,
        .manifest_name = manifest_name,
        .manifest_bytes = out.written(),
    };
}

fn findBundleManifest(arena: Allocator, bundle_dir: []const u8, diag: *Diagnostics) ![]const u8 {
    const io = safe_fs.defaultIo();
    var dir = std.Io.Dir.cwd().openDir(io, bundle_dir, .{ .iterate = true }) catch
        return bundleFail(diag, "can't open folder \"{s}\"", .{bundle_dir});
    defer dir.close(io);
    var found: ?[]const u8 = null;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".events.json")) continue;
        if (found != null) return bundleFail(diag, "\"{s}\" has more than one .events.json; import one clip per bundle", .{bundle_dir});
        found = try std.Io.Dir.path.join(arena, &.{ bundle_dir, entry.name });
    }
    return found orelse bundleFail(diag, "no .events.json in \"{s}\"", .{bundle_dir});
}

// ---------------------------------------------------------------------------
// Command
// ---------------------------------------------------------------------------

const MAX_JSON_BYTES = 64 * 1024 * 1024;

fn readManifest(arena: Allocator, path: []const u8, diag: *Diagnostics) !EventsManifest {
    const bytes = std.Io.Dir.cwd().readFileAlloc(safe_fs.defaultIo(), path, arena, .limited(MAX_JSON_BYTES)) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        diag.set("can't read {s}: {s}", .{ path, @errorName(err) });
        return error.InvalidEventsManifest;
    };
    return parseEventsManifest(arena, bytes, std.Io.Dir.path.basename(path), diag);
}

/// Loads `<dir>/<source without extension>.events.json` for every state that has one.
fn discoverManifests(arena: Allocator, project_dir: []const u8, s: *const Stage, diag: *Diagnostics) ![]EventsManifest {
    var seen: std.ArrayList([]const u8) = .empty;
    var out: std.ArrayList(EventsManifest) = .empty;
    const objs = s.objects orelse &.{};
    for (0..objs.len + 1) |i| {
        const states = if (i == 0) s.states else objs[i - 1].states;
        next: for (states) |st| {
            const ext = std.Io.Dir.path.extension(st.source);
            const rel = try std.fmt.allocPrint(arena, "{s}.events.json", .{st.source[0 .. st.source.len - ext.len]});
            for (seen.items) |have| if (std.mem.eql(u8, have, rel)) continue :next;
            try seen.append(arena, rel);
            const full = try std.Io.Dir.path.join(arena, &.{ project_dir, rel });
            std.Io.Dir.cwd().access(safe_fs.defaultIo(), full, .{}) catch continue;
            try out.append(arena, try readManifest(arena, full, diag));
        }
    }
    return out.items;
}

/// Runs `dolly direct`. On failure the reason is in `opts.diag`, or logged when that is null.
pub fn runDirect(allocator: Allocator, opts: DirectOptions) !DirectResult {
    var local = Diagnostics{};
    const diag = opts.diag orelse &local;
    diag.len = 0;
    return runDirectInner(allocator, opts, diag) catch |err| {
        if (opts.diag == null and local.len > 0) std.log.err("dolly direct: {s}", .{local.message()});
        return err;
    };
}

fn runDirectInner(allocator: Allocator, opts: DirectOptions, diag: *Diagnostics) !DirectResult {
    try validateOptions(&opts);
    var result = DirectResult{ .arena = .init(allocator), .stage_path = "" };
    errdefer result.arena.deinit();
    const arena = result.arena.allocator();

    const src_path = try std.Io.Dir.path.join(arena, &.{ opts.project_dir, "stage.json" });
    result.stage_path = try arena.dupe(u8, opts.out_stage_path orelse src_path);

    var loaded: ?stage_mod.LoadedStage = stage_mod.loadFromFile(arena, src_path) catch |err| blk: {
        if (err == error.FileNotFound and opts.bundle_dir != null) break :blk null;
        diag.set("can't load {s}: {s}", .{ src_path, @errorName(err) });
        return err;
    };

    // Import into memory first; nothing is written until the whole command has succeeded, except
    // the bundle's media, which directing has to read.
    var stage: Stage = undefined;
    if (opts.bundle_dir) |bundle_dir| {
        const imported = try prepareImport(arena, .{
            .project_dir = opts.project_dir,
            .bundle_dir = bundle_dir,
            .at_sec = opts.bundle_at_sec,
        }, if (loaded) |*l| l.stage() else null, diag);
        if (!opts.dry_run) try imported.writeFiles(arena, opts.project_dir);
        stage = imported.stage;
        result.imported_clip = imported.summary.clip_id;
    } else {
        stage = loaded.?.stage().*;
    }

    if (opts.auto or opts.script_path != null) {
        const manifests = if (opts.events_path) |p| blk: {
            const one = try arena.alloc(EventsManifest, 1);
            one[0] = try readManifest(arena, p, diag);
            break :blk one;
        } else try discoverManifests(arena, opts.project_dir, &stage, diag);
        // Object stages draw `objects[0]`, even if leftover root states are still in the file.
        var drawn = stage;
        if (drawn.objects != null) drawn.states = &.{};
        const plane_aspect = timeline_mod.resolveProjectPlaneAspect(arena, opts.project_dir, &drawn);
        const in = CompileInput{
            .stage = &stage,
            .manifests = manifests,
            .plane_aspect = plane_aspect,
            .object_aspects = try audio_mod.resolveObjectAspects(arena, opts.project_dir, &stage, plane_aspect),
        };
        const script = if (opts.script_path) |p| blk: {
            const bytes = std.Io.Dir.cwd().readFileAlloc(safe_fs.defaultIo(), p, arena, .limited(MAX_JSON_BYTES)) catch |err| {
                diag.set("can't read {s}: {s}", .{ p, @errorName(err) });
                return err;
            };
            break :blk try parseShotScript(arena, bytes, diag);
        } else try planAutoScript(arena, in, diag);

        const compiled = try compileShots(arena, in, &script, diag);
        result.shots = script.shots.len;
        result.keyframes = compiled.stage.keyframes.len;
        result.object_keyframes = compiled.object_keyframes;
        result.warnings = compiled.warnings;
        stage = compiled.stage;
    }

    if (opts.dry_run) {
        result.stage_json = try stage_mod.serializeAlloc(arena, &stage);
    } else {
        try stage_mod.saveAtomic(arena, result.stage_path, &stage);
    }
    return result;
}
