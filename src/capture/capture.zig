const std = @import("std");
const stage_mod = @import("../project/stage.zig");
const safe_fs = @import("../project/safe_fs.zig");
const sample_assets = @import("../project/sample_assets.zig");
const video_source = @import("../renderer/video_source.zig");

pub const CaptureClock = enum {
    virtual,
    realtime,

    pub fn fromString(s: []const u8) !CaptureClock {
        if (std.mem.eql(u8, s, "virtual")) return .virtual;
        if (std.mem.eql(u8, s, "realtime")) return .realtime;
        return error.InvalidClock;
    }

    pub fn toString(self: CaptureClock) []const u8 {
        return switch (self) {
            .virtual => "virtual",
            .realtime => "realtime",
        };
    }
};

pub const CaptureClipCodec = enum {
    png,
    libx264rgb,

    pub fn fromString(s: []const u8) !CaptureClipCodec {
        if (std.mem.eql(u8, s, "png")) return .png;
        if (std.mem.eql(u8, s, "libx264rgb")) return .libx264rgb;
        return error.InvalidClipCodec;
    }

    pub fn toString(self: CaptureClipCodec) []const u8 {
        return switch (self) {
            .png => "png",
            .libx264rgb => "libx264rgb",
        };
    }
};

const Layer = stage_mod.CaptureLayerSpec;
fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub const CaptureMask = struct {
    selector: []const u8,
    color: []const u8 = "#12141a",
    radius_px: ?f64 = null,
    required: bool = true,

    fn validate(self: CaptureMask) !void {
        if (std.mem.trim(u8, self.selector, " \r\n\t\x0c").len == 0) return error.EmptyMaskSelector;
        // Only opaque CSS hex literals. Never let an invalid CSS declaration fall
        // back to a transparent background, or resolve a page-controlled variable.
        if ((self.color.len != 4 and self.color.len != 7) or self.color[0] != '#') return error.InvalidMaskColor;
        for (self.color[1..]) |c| if (!std.ascii.isHex(c)) return error.InvalidMaskColor;
        if (self.radius_px) |r| if (!std.math.isFinite(r) or r < 0) return error.InvalidMaskRadius;
    }
};

fn parseMask(raw: []const u8) !CaptureMask {
    var mask = CaptureMask{ .selector = raw };
    // Leave attribute selectors like [name="email"] intact.
    if (std.mem.findScalarLast(u8, raw, '=')) |i| {
        const suffix = raw[i + 1 ..];
        if (std.mem.findScalar(u8, suffix, ']') == null and (i == 0 or raw[i - 1] != '\\')) {
            mask.selector = raw[0..i];
            mask.color = suffix;
        }
    }
    try mask.validate();
    return mask;
}

/// Parse only the redaction policy. The returned masks borrow the script and arena.
pub fn parseScriptMasks(arena: std.mem.Allocator, script: []const u8) ![]const CaptureMask {
    const doc = std.json.parseFromSliceLeaky(struct { masks: []const std.json.Value = &.{} }, arena, script, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.UnexpectedToken => return error.InvalidCaptureMasks,
        else => return err,
    };
    const masks = try arena.alloc(CaptureMask, doc.masks.len);
    for (doc.masks, masks) |v, *mask| {
        mask.* = switch (v) {
            .string => .{ .selector = v.string },
            .object => blk: {
                // The standard decoder also accepts byte arrays and quoted numbers.
                for ([_][]const u8{ "selector", "color" }) |key| {
                    if (v.object.get(key)) |value| if (value != .string) return error.InvalidCaptureMask;
                }
                if (v.object.get("radius_px")) |r| {
                    if (r != .integer and r != .float) return error.InvalidMaskRadius;
                }
                break :blk std.json.parseFromValueLeaky(CaptureMask, arena, v, .{}) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => return error.InvalidCaptureMask,
                };
            },
            else => return error.InvalidCaptureMask,
        };
        try mask.validate();
    }
    return masks;
}

pub const CaptureOptions = struct {
    storage_state: ?[]const u8 = null,
    color_scheme: ?[]const u8 = null,
    locale: ?[]const u8 = null,
    timezone: ?[]const u8 = null,
    transparent: bool = false,
    object_id: ?[]const u8 = null,
    // Keep parseCliArgs allocation-free and movable. One object slot belongs to the plate.
    layers: [stage_mod.MAX_OBJECTS - 1]Layer = undefined,
    layer_count: usize = 0,
    masks: [64]CaptureMask = undefined,
    mask_count: usize = 0,

    url: []const u8,
    project_dir: []const u8 = ".",
    width: u32 = 1280,
    height: u32 = 720,
    scale: u32 = 3, // 1280x720 @3x -> 3840x2160 crisp 4K; @4x -> 5120x2880
    wait_ms: u32 = 800,
    script_path: ?[]const u8 = null,
    /// Optional CLI shorthand to record top-level script steps as one interactive clip state with this ID.
    clip_id: ?[]const u8 = null,
    retake_clip: ?struct { file: []const u8, t_sec: f64 } = null,
    /// Optional explicit clip FPS (`24`, `30`, or `60`). Defaults to existing stage FPS or `60`.
    fps: ?u32 = null,
    /// Inject a high-DPI deterministic SVG cursor overlay into captured clips.
    cursor: bool = false,
    /// Scaffold grouped tactile UI foley stems (`ui_keys`, `ui_taps`, `ui_confirm`) wired to emitted `ix.*` cues.
    foley: bool = false,
    /// Virtual-clock stepping (default, deterministic) vs best-effort realtime pacing.
    clock: CaptureClock = .virtual,
    /// Clip encoding: `png` (all-intra lossless PNG-in-MOV, zero transcode, O(1) indexed libpng decode)
    /// or `libx264rgb` (lossless RGB short-GOP MP4).
    clip_codec: CaptureClipCodec = .png,
    state_interval_sec: f64 = 2.0,
    update_stage: bool = true,
    use_gpu: bool = false,
    /// Keep unmodified starter sample frames even when captured states replace them.
    keep_starter_frames: bool = false,
    /// Asked immediately before starter frames are deleted; `true` keeps them. The CLI passes a
    /// live-Studio probe: a `dolly open` Studio's undo history can restore a stage that still
    /// references the starter frames, and a Studio may start while the browser capture runs.
    live_studio_probe: ?LiveStudioProbe = null,

    pub fn addLayer(self: *CaptureOptions, layer: Layer) !void {
        if (self.layer_count >= self.layers.len) return error.TooManyObjects;
        if (layer.id.len == 0) return error.EmptyCaptureLayerId;
        if (layer.selector.len == 0) return error.EmptyCaptureLayerSelector;
        for (self.layers[0..self.layer_count]) |prev| if (eq(prev.id, layer.id)) return error.DuplicateCaptureLayerId;
        self.layers[self.layer_count] = layer;
        self.layer_count += 1;
    }
};

/// Callback that reports whether a live Studio serves `project_dir`. Lets the CLI inject the
/// agent-bridge socket probe without this module importing the agent or Kiln layers.
pub const LiveStudioProbe = struct {
    ctx: ?*const anyopaque = null,
    func: *const fn (ctx: ?*const anyopaque, allocator: std.mem.Allocator, project_dir: []const u8) bool,

    pub fn serving(self: LiveStudioProbe, allocator: std.mem.Allocator, project_dir: []const u8) bool {
        return self.func(self.ctx, allocator, project_dir);
    }
};

/// When starter sample frames must survive a capture sync.
pub const StarterFrameGuard = struct {
    keep: bool = false,
    live_studio_probe: ?LiveStudioProbe = null,

    /// Evaluated at cleanup time, never cached, so a Studio that started mid-capture still counts.
    pub fn shouldKeep(self: StarterFrameGuard, allocator: std.mem.Allocator, project_dir: []const u8) bool {
        if (self.keep) return true;
        const probe = self.live_studio_probe orelse return false;
        return probe.serving(allocator, project_dir);
    }
};

// Consume optional suffixes from the right, leaving CSS pseudo-selectors intact.
fn parseLayer(raw: []const u8) !Layer {
    const sep = std.mem.findScalar(u8, raw, ':') orelse return error.InvalidLayer;
    var layer = Layer{ .id = raw[0..sep], .selector = raw[sep + 1 ..], .mode = "crop" };
    if (std.mem.findScalarLast(u8, layer.selector, ':')) |i| {
        const suffix = layer.selector[i + 1 ..];
        if (eq(suffix, "rgba") or eq(suffix, "crop")) {
            layer.mode = suffix;
            layer.selector = layer.selector[0..i];
            if (std.mem.endsWith(u8, layer.selector, ":")) {
                layer.selector = layer.selector[0 .. layer.selector.len - 1];
                return layer;
            }
        } else if (suffix.len == 0) return error.InvalidLayer;
    }
    if (std.mem.findScalarLast(u8, layer.selector, ':')) |i| {
        const z = layer.selector[i + 1 ..];
        if (stage_mod.parseStrictDecimal(z)) |v| {
            layer.z_lift_m = @floatCast(v);
            layer.selector = layer.selector[0..i];
        } else {
            if (z.len == 0 or std.ascii.isDigit(z[0]) or z[0] == '-' or z[0] == '.') return error.InvalidLayer;
            if (std.mem.findScalarLast(u8, layer.selector[0..i], ':')) |j| {
                if (stage_mod.parseStrictDecimal(layer.selector[j + 1 .. i]) != null) return error.InvalidCaptureLayerMode;
            }
        }
    }
    return layer;
}

pub fn parseCliArgs(args: []const []const u8) !CaptureOptions {
    if (args.len < 1) return error.MissingUrl;
    var opts = CaptureOptions{
        .url = args[0],
    };

    const value_flags = [_][]const u8{
        "--dir", "--out", "--scale", "--wait-ms", "--script", "--size", "--clip", "--fps", "--clock", "--clip-codec", "--storage-state", "--color-scheme", "--locale", "--timezone", "--object", "--layer", "--mask",
    };
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (i + 1 >= args.len) {
            for (value_flags) |vf| {
                if (std.mem.eql(u8, arg, vf)) return error.MissingFlagValue;
            }
        }
        if ((std.mem.eql(u8, arg, "--dir") or std.mem.eql(u8, arg, "--out")) and i + 1 < args.len) {
            i += 1;
            opts.project_dir = args[i];
        } else if (std.mem.eql(u8, arg, "--scale") and i + 1 < args.len) {
            i += 1;
            // Recommended `--scale 3|4` (1280x720 -> 4K or 5K). Any whole number goes to
            // Chromium's `deviceScaleFactor` as it did in v0.2.0 (0 keeps the browser's own
            // scale); digits only, like `init`/`meta`.
            opts.scale = stage_mod.parseStrictUnsigned(u32, args[i]) orelse return error.InvalidScale;
        } else if (std.mem.eql(u8, arg, "--wait-ms") and i + 1 < args.len) {
            i += 1;
            opts.wait_ms = stage_mod.parseStrictUnsigned(u32, args[i]) orelse return error.InvalidWaitMs;
        } else if (std.mem.eql(u8, arg, "--script") and i + 1 < args.len) {
            i += 1;
            opts.script_path = args[i];
        } else if (std.mem.eql(u8, arg, "--clip") and i + 1 < args.len) {
            i += 1;
            if (args[i].len == 0) return error.InvalidClipId;
            opts.clip_id = args[i];
        } else if (std.mem.eql(u8, arg, "--fps") and i + 1 < args.len) {
            i += 1;
            const raw_fps = stage_mod.parseStrictUnsigned(u32, args[i]) orelse return error.InvalidFps;
            opts.fps = try stage_mod.validateFps(raw_fps);
        } else if (std.mem.eql(u8, arg, "--clock") and i + 1 < args.len) {
            i += 1;
            opts.clock = try CaptureClock.fromString(args[i]);
        } else if (std.mem.eql(u8, arg, "--clip-codec") and i + 1 < args.len) {
            i += 1;
            opts.clip_codec = try CaptureClipCodec.fromString(args[i]);
        } else if (eq(arg, "--transparent")) {
            opts.transparent = true;
        } else if (eq(arg, "--storage-state")) {
            i += 1;
            opts.storage_state = args[i];
        } else if (eq(arg, "--locale")) {
            i += 1;
            opts.locale = args[i];
        } else if (eq(arg, "--timezone")) {
            i += 1;
            opts.timezone = args[i];
        } else if (eq(arg, "--object")) {
            i += 1;
            if (args[i].len == 0) return error.InvalidObjectId;
            opts.object_id = args[i];
        } else if (eq(arg, "--layer")) {
            i += 1;
            try opts.addLayer(try parseLayer(args[i]));
        } else if (eq(arg, "--mask")) {
            i += 1;
            if (args[i].len == 0 or std.mem.startsWith(u8, args[i], "--")) return error.MissingFlagValue;
            if (opts.mask_count == opts.masks.len) return error.TooManyCaptureMasks;
            opts.masks[opts.mask_count] = try parseMask(args[i]);
            opts.mask_count += 1;
        } else if (eq(arg, "--color-scheme")) {
            i += 1;
            if (!eq(args[i], "light") and !eq(args[i], "dark")) return error.InvalidColorScheme;
            opts.color_scheme = args[i];
        } else if (std.mem.eql(u8, arg, "--cursor")) {
            opts.cursor = true;
        } else if (std.mem.eql(u8, arg, "--foley")) {
            opts.foley = true;
        } else if (std.mem.eql(u8, arg, "--gpu")) {
            opts.use_gpu = true;
        } else if (std.mem.eql(u8, arg, "--size") and i + 1 < args.len) {
            i += 1;
            const size = stage_mod.parseStrictSize(args[i]) orelse return error.InvalidSize;
            opts.width = size[0];
            opts.height = size[1];
        } else {
            return error.UnknownFlag;
        }
    }
    return opts;
}

pub fn serializeConfigJson(allocator: std.mem.Allocator, opts: CaptureOptions, frames_dir: []const u8) ![]u8 {
    return serializeConfigJsonWithStage(allocator, opts, frames_dir, opts.fps orelse 60, 1337, false);
}

fn serializeConfigJsonWithStage(
    allocator: std.mem.Allocator,
    opts: CaptureOptions,
    frames_dir: []const u8,
    effective_fps: u32,
    stage_seed: u32,
    retake: bool,
) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cli_masks = opts.masks[0..opts.mask_count];
    for (cli_masks) |mask| try mask.validate();
    // Validate and execute the same bytes even if the script is edited during capture.
    const script = if (opts.script_path) |p| try std.Io.Dir.cwd().readFileAlloc(safe_fs.defaultIo(), p, a, .unlimited) else null;
    const script_masks = if (script) |bytes| try parseScriptMasks(a, bytes) else &.{};
    const cfg = .{
        .url = opts.url,
        .storageState = opts.storage_state,
        .objectId = opts.object_id,
        .retake = retake,
        .retakeClip = opts.retake_clip,
        .colorScheme = opts.color_scheme,
        .locale = opts.locale,
        .timezone = opts.timezone,
        .transparent = opts.transparent,
        .layers = opts.layers[0..opts.layer_count],
        .masks = try std.mem.concat(a, CaptureMask, &.{ script_masks, cli_masks }),
        .framesDir = frames_dir,
        .width = opts.width,
        .height = opts.height,
        .scale = opts.scale,
        .waitMs = opts.wait_ms,
        .script = script,
        .clipId = opts.clip_id,
        .fps = effective_fps,
        .seed = stage_seed,
        .cursor = opts.cursor,
        .clock = opts.clock.toString(),
        .clipCodec = opts.clip_codec.toString(),
        .stateIntervalSec = opts.state_interval_sec,
        .useGpu = opts.use_gpu,
    };
    var cfg_buf: std.Io.Writer.Allocating = .init(allocator);
    errdefer cfg_buf.deinit();
    try std.json.Stringify.value(cfg, .{}, &cfg_buf.writer);
    return try cfg_buf.toOwnedSlice();
}

pub const SubjectFrame = struct {
    frame: u32,
    t_sec: f64,
    visible: bool,
    bounds: ?[4]f32 = null,
    corner_radius_px: f32 = 0,
};

pub const Subject = struct {
    id: []const u8,
    selector: []const u8,
    mode: []const u8 = "anchor",
    z_lift_m: f32 = 0.06,
    pad_px: f32 = 0,
    rel_path: ?[]const u8 = null,
    frames: []const SubjectFrame,

    fn representative(self: Subject) ?SubjectFrame {
        for (self.frames) |f| if (f.visible and f.bounds != null) return f;
        return null;
    }
};

pub const CapturedState = struct {
    subjects: []const Subject = &.{},
    id: []const u8,
    label: []const u8,
    rel_path: []const u8,
    t_sec: f64,
    duration_sec: ?f64 = null,
    is_clip: bool = false,
};

pub const CapturedCue = struct {
    id: []const u8,
    label: []const u8,
    t_sec: f64,
    kind: []const u8 = "marker",
    action_kind: []const u8 = "mark",
    clip_id: []const u8 = "",
};

/// Embedded zero-dependency Node 26 CDP (Chrome DevTools Protocol) capture harness.
/// Only static source goes on argv. Pipe the config and validated script snapshot over stdin.
/// Drives local `chromium` / `google-chrome-stable` with isolated `--user-data-dir`,
/// `Emulation.setDeviceMetricsOverride` (@3x/@4x HiDPI), `--force-color-profile=srgb`,
/// `--disable-lcd-text`, optional page-side deterministic virtual clock + WAAPI seeking,
/// top-layer SVG cursor overlay, lossless all-intra PNG-in-MOV (or `libx264rgb`) clip capture,
/// exact frame-grid interaction cues + UV event manifests, and progress-watchdog cleanup.
const CDP_CAPTURE_MJS =
    \\import { pathToFileURL } from 'node:url';
    \\import { spawn } from 'node:child_process';
    \\import { createHash, randomBytes } from 'node:crypto';
    \\import { mkdtempSync, rmSync, readFileSync, mkdirSync, lstatSync, openSync, writeSync, closeSync, renameSync, unlinkSync } from 'node:fs';
    \\import { homedir, tmpdir } from 'node:os';
    \\import { join, resolve, sep } from 'node:path';
    \\
    \\const cfg = JSON.parse(readFileSync(0, 'utf8'));
    \\const home = homedir();
    \\const browserBins = [
    \\  process.env.DOLLY_BROWSER,
    \\  'chromium',
    \\  'google-chrome-stable',
    \\  'google-chrome',
    \\  '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    \\  join(home, 'Applications/Google Chrome.app/Contents/MacOS/Google Chrome'),
    \\  '/Applications/Chromium.app/Contents/MacOS/Chromium',
    \\  join(home, 'Applications/Chromium.app/Contents/MacOS/Chromium'),
    \\  '/Applications/Brave Browser.app/Contents/MacOS/Brave Browser',
    \\  '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge',
    \\].filter(Boolean);
    \\
    \\const profileDir = mkdtempSync(join(tmpdir(), 'dolly-cdp-'));
    \\let chrome = null;
    \\let ws = null;
    \\const encoders = new Set();
    \\let cleaned = false;
    \\let lastProgressMs = Date.now();
    \\
    \\function touchProgress() { lastProgressMs = Date.now(); }
    \\
    \\function cleanup() {
    \\  if (cleaned) return;
    \\  cleaned = true;
    \\  for (const ff of encoders) try { ff.kill('SIGKILL'); } catch {}
    \\  try { ws?.close(); } catch {}
    \\  try { chrome?.kill('SIGKILL'); } catch {}
    \\  try { rmSync(profileDir, { recursive: true, force: true }); } catch {}
    \\}
    \\process.on('exit', cleanup);
    \\for (const sig of ['SIGINT', 'SIGTERM', 'SIGHUP']) {
    \\  process.on(sig, () => { cleanup(); process.exit(130); });
    \\}
    \\
    \\function excMsg(details, fallback) {
    \\  // An exception thrown by a page or eval step may contain a field value.
    \\  if (cfg.masks?.length) return fallback;
    \\  return details?.exception?.description || details?.text || fallback;
    \\}
    \\
    \\function fnv1a32(str) {
    \\  let h = 0x811c9dc5;
    \\  for (let i = 0; i < str.length; i++) {
    \\    h ^= str.charCodeAt(i);
    \\    h = Math.imul(h, 0x01000193);
    \\  }
    \\  return h >>> 0;
    \\}
    \\
    \\function mulberry32(seed) {
    \\  let a = seed >>> 0;
    \\  return () => {
    \\    a = (a + 0x6D2B79F5) >>> 0;
    \\    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    \\    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    \\    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    \\  };
    \\}
    \\
    \\function evalEase(name, u) {
    \\  const t = Math.max(0, Math.min(1, u));
    \\  if (name === 'linear') return t;
    \\  if (name === 'cubic_out') return 1 - Math.pow(1 - t, 3);
    \\  if (name === 'expo_out') return t >= 1 ? 1 : 1 - Math.pow(2, -10 * t);
    \\  return t < 0.5 ? 4 * t * t * t : 1 - Math.pow(-2 * t + 2, 3) / 2;
    \\}
    \\
    \\function sanitizeIdSegment(raw) {
    \\  const s = String(raw || '').replace(/[^A-Za-z0-9_-]+/g, '_').replace(/^_+|_+$/g, '');
    \\  return s || 'ev';
    \\}
    \\
    \\function validateOutputFile(framesDir, file) {
    \\  if (typeof file !== 'string' || !file || file === '.' || file === '..' || file.includes('/') || file.includes('\\') || file.includes('\0')) {
    \\    throw new Error(`Unsafe capture output filename: ${JSON.stringify(file)}`);
    \\  }
    \\  const framesRoot = resolve(framesDir);
    \\  if (lstatSync(framesRoot).isSymbolicLink()) {
    \\    throw new Error(`Refusing to write into symlinked frames directory: ${framesRoot}`);
    \\  }
    \\  const outFile = resolve(framesRoot, file);
    \\  if (!outFile.startsWith(framesRoot + sep)) {
    \\    throw new Error(`Capture output escapes frames directory: ${JSON.stringify(file)}`);
    \\  }
    \\  try {
    \\    if (lstatSync(outFile).isSymbolicLink()) {
    \\      throw new Error(`Refusing to overwrite symlink capture output: ${outFile}`);
    \\    }
    \\  } catch (e) {
    \\    if (e && e.code !== 'ENOENT') throw e;
    \\  }
    \\  return { framesRoot, outFile };
    \\}
    \\
    \\// A stage can have two different states pointing at the same default filename.
    \\// Allocate an alternate name before writing any bytes belonging to another state.
    \\const claims = new Map();
    \\const previousTargets = new Map();
    \\function reserveMedia() {
    \\  let stage;
    \\  try { stage = JSON.parse(readFileSync(join(cfg.framesDir, '..', 'stage.json'), 'utf8')); }
    \\  catch (e) { if (e.code === 'ENOENT') return; throw e; }
    \\  const target = cfg.objectId ?? stage.objects?.[0]?.id;
    \\  const owners = [{states:stage.states}, ...(stage.objects ?? [])];
    \\  for (const owner of owners) for (const state of owner.states ?? []) {
    \\    if (cfg.retake && owner.id && !stage.capture?.layers?.some(l => l.id === owner.id)) {
    \\      if (!previousTargets.has(state.id)) previousTargets.set(state.id, new Set());
    \\      previousTargets.get(state.id).add(owner.id);
    \\    }
    \\    const name = resolve(cfg.framesDir, '..', state.source);
    \\    const ids = claims.get(name) ?? [];
    \\    ids.push({id:state.id, owner:owner.id, target:owner.id === target});
    \\    claims.set(name,ids);
    \\  }
    \\}
    \\
    \\function mediaName(file, id, layers = []) {
    \\  validateOutputFile(cfg.framesDir, file);
    \\  const previous = previousTargets.get(id);
    \\  if (!cfg.objectId && previous?.size > 1) throw new Error('Ambiguous retake target for ' + id + '. Specify --object.');
    \\  const target = cfg.objectId ?? previous?.values().next().value;
    \\  for (let i=0; ; i++) {
    \\    const candidate = i ? i + '-' + file : file;
    \\    const path = resolve(cfg.framesDir, candidate);
    \\    const owners = claims.get(path) ?? [];
    \\    if (owners.every(o => o.id === id && ((target ? o.owner === target : o.target) || layers.some(l => l.id === o.owner)))) {
    \\      claims.set(path,[{id:null}]);
    \\      return candidate;
    \\    }
    \\  }
    \\}
    \\
    \\function writeAtomicFile(framesRoot, outFile, buf) {
    \\  const tmpFile = join(framesRoot, `.dolly-cap-${randomBytes(8).toString('hex')}.tmp`);
    \\  const fd = openSync(tmpFile, 'wx', 0o644);
    \\  try {
    \\    let off = 0;
    \\    while (off < buf.length) off += writeSync(fd, buf, off, buf.length - off);
    \\  } catch (e) {
    \\    try { closeSync(fd); } catch {}
    \\    try { unlinkSync(tmpFile); } catch {}
    \\    throw e;
    \\  }
    \\  closeSync(fd);
    \\  renameSync(tmpFile, outFile);
    \\}
    \\
    \\// Page-side deterministic virtual clock + WAAPI seeker. Installed before document scripts run,
    \\// starts inactive so initial navigation/network/fonts boot normally, then activates cleanly for clips.
    \\const VIRTUAL_CLOCK_PRELOAD = `(() => {
    \\  if (window.__dollyClock) return;
    \\  const native = {
    \\    setTimeout: window.setTimeout.bind(window),
    \\    clearTimeout: window.clearTimeout.bind(window),
    \\    setInterval: window.setInterval.bind(window),
    \\    clearInterval: window.clearInterval.bind(window),
    \\    rAF: window.requestAnimationFrame.bind(window),
    \\    cAF: window.cancelAnimationFrame.bind(window),
    \\    perfNow: performance.now.bind(performance),
    \\    Date: window.Date,
    \\    random: Math.random,
    \\  };
    \\  window.__dollyNative = native;
    \\  let active = false;
    \\  let nowMs = 0;
    \\  let basePerf, baseDate;
    \\  let perfOffset = 0;
    \\  let dateOffset = 0;
    \\  let nextId = 1;
    \\  const timers = new Map();
    \\  const rafs = new Map();
    \\  const animStarts = new WeakMap();
    \\
    \\  const OrigDate = native.Date;
    \\  class VirtualDate extends OrigDate {
    \\    constructor(...args) {
    \\      if (args.length === 0) super(active ? (baseDate + nowMs) : (OrigDate.now() + dateOffset));
    \\      else super(...args);
    \\    }
    \\    static now() { return active ? Math.floor(baseDate + nowMs) : Math.floor(OrigDate.now() + dateOffset); }
    \\  }
    \\  Object.defineProperty(VirtualDate, 'parse', { value: OrigDate.parse });
    \\  Object.defineProperty(VirtualDate, 'UTC', { value: OrigDate.UTC });
    \\  window.Date = VirtualDate;
    \\
    \\  const origPerfNow = native.perfNow;
    \\  performance.now = () => active ? (basePerf + nowMs) : (origPerfNow() + perfOffset);
    \\
    \\  window.setTimeout = (fn, delay = 0, ...args) => {
    \\    if (!active) return native.setTimeout(fn, delay, ...args);
    \\    const id = nextId++;
    \\    timers.set(id, { id, fn, args, due: nowMs + Math.max(0, Number(delay) || 0), interval: null });
    \\    return id;
    \\  };
    \\  window.clearTimeout = (id) => {
    \\    if (timers.has(id)) timers.delete(id);
    \\    else native.clearTimeout(id);
    \\  };
    \\  window.setInterval = (fn, delay = 0, ...args) => {
    \\    if (!active) return native.setInterval(fn, delay, ...args);
    \\    const id = nextId++;
    \\    const step = Math.max(1, Number(delay) || 1);
    \\    timers.set(id, { id, fn, args, due: nowMs + step, interval: step });
    \\    return id;
    \\  };
    \\  window.clearInterval = (id) => {
    \\    if (timers.has(id)) timers.delete(id);
    \\    else native.clearInterval(id);
    \\  };
    \\  window.requestAnimationFrame = (cb) => {
    \\    if (!active) return native.rAF(cb);
    \\    const id = nextId++;
    \\    rafs.set(id, cb);
    \\    return id;
    \\  };
    \\  window.cancelAnimationFrame = (id) => {
    \\    if (rafs.has(id)) rafs.delete(id);
    \\    else native.cAF(id);
    \\  };
    \\
    \\  function syncAnimations() {
    \\    if (typeof document.getAnimations !== 'function') return;
    \\    const anims = document.getAnimations({ subtree: true });
    \\    for (const a of anims) {
    \\      if (!animStarts.has(a)) {
    \\        const existing = typeof a.currentTime === 'number' && Number.isFinite(a.currentTime) ? a.currentTime : 0;
    \\        animStarts.set(a, nowMs - existing);
    \\      }
    \\      try {
    \\        a.pause();
    \\        const start = animStarts.get(a) ?? 0;
    \\        a.currentTime = Math.max(0, nowMs - start);
    \\      } catch {}
    \\    }
    \\  }
    \\
    \\  window.__dollyClock = {
    \\    activate() {
    \\      basePerf = origPerfNow() + perfOffset;
    \\      baseDate = OrigDate.now() + dateOffset;
    \\      Math.random = (${mulberry32.toString()})(${cfg.seed});
    \\      nowMs = 0;
    \\      timers.clear();
    \\      rafs.clear();
    \\      active = true;
    \\      if (!document.getElementById('__dolly_capture_style')) {
    \\        const st = document.createElement('style');
    \\        st.id = '__dolly_capture_style';
    \\        st.textContent = 'html,body,*{scroll-behavior:auto!important;}';
    \\        (document.head || document.documentElement).appendChild(st);
    \\      }
    \\      syncAnimations();
    \\    },
    \\    advanceTo(targetMs) {
    \\      if (!active) return;
    \\      nowMs = Math.max(nowMs, targetMs);
    \\      let guard = 0;
    \\      while (guard++ < 500) {
    \\        let earliest = null;
    \\        for (const t of timers.values()) {
    \\          if (t.due <= nowMs + 1e-6 && (!earliest || t.due < earliest.due || (t.due === earliest.due && t.id < earliest.id))) {
    \\            earliest = t;
    \\          }
    \\        }
    \\        if (!earliest) break;
    \\        if (earliest.interval !== null) earliest.due += earliest.interval;
    \\        else timers.delete(earliest.id);
    \\        try {
    \\          if (typeof earliest.fn === 'function') earliest.fn(...earliest.args);
    \\        } catch {}
    \\      }
    \\      const pendingRafs = Array.from(rafs.entries());
    \\      rafs.clear();
    \\      const ts = basePerf + nowMs;
    \\      for (const [, cb] of pendingRafs) {
    \\        try { cb(ts); } catch {}
    \\      }
    \\      syncAnimations();
    \\    },
    \\    syncAnimations,
    \\    deactivate() {
    \\      if (active) {
    \\        perfOffset = Math.max(perfOffset, (basePerf + nowMs) - origPerfNow());
    \\        dateOffset = Math.max(dateOffset, (baseDate + nowMs) - OrigDate.now());
    \\      }
    \\      active = false;
    \\      Math.random = native.random;
    \\      timers.clear();
    \\      rafs.clear();
    \\    },
    \\  };
    \\})();`;
    \\
    \\async function launchChrome() {
    \\  const needNoSandbox = (typeof process.getuid === 'function' && process.getuid() === 0) || process.env.DOLLY_NO_SANDBOX === '1';
    \\  const gpuFlags = cfg.useGpu
    \\    ? (process.platform === 'linux'
    \\        ? ['--use-gl=angle', '--use-angle=gl-egl', '--enable-webgl', '--ignore-gpu-blocklist']
    \\        : ['--enable-webgl', '--ignore-gpu-blocklist'])
    \\    : ['--disable-gpu'];
    \\  for (const bin of browserBins) {
    \\    let child = null;
    \\    try {
    \\      const flags = [
    \\        '--headless=new',
    \\        `--window-size=${cfg.width},${cfg.height}`,
    \\        ...(needNoSandbox ? ['--no-sandbox'] : []),
    \\        ...gpuFlags,
    \\        '--force-color-profile=srgb',
    \\        '--disable-lcd-text',
    \\        '--disable-smooth-scrolling',
    \\        '--disable-background-timer-throttling',
    \\        '--disable-renderer-backgrounding',
    \\        '--disable-backgrounding-occluded-windows',
    \\        '--disable-dev-shm-usage',
    \\        '--hide-scrollbars',
    \\        '--no-first-run',
    \\        '--no-default-browser-check',
    \\        '--remote-debugging-port=0',
    \\        `--user-data-dir=${profileDir}`,
    \\        'about:blank',
    \\      ];
    \\      child = spawn(bin, flags, { stdio: ['ignore', 'ignore', 'pipe'] });
    \\
    \\      const wsUrl = await new Promise((resolve, reject) => {
    \\        const timer = setTimeout(() => reject(new Error('CDP launch timeout')), 12000);
    \\        let errBuf = '';
    \\        child.on('error', (e) => { clearTimeout(timer); reject(e); });
    \\        child.on('exit', (c) => { clearTimeout(timer); reject(new Error(`Browser exited ${c}: ${errBuf}`)); });
    \\        child.stderr.on('data', (chunk) => {
    \\          errBuf += chunk.toString();
    \\          const m = errBuf.match(/DevTools listening on (ws:\/\/[^\s]+)/);
    \\          if (m) { clearTimeout(timer); resolve(m[1]); }
    \\        });
    \\      });
    \\      return { child, wsUrl };
    \\    } catch {
    \\      try { child?.kill('SIGKILL'); } catch {}
    \\    }
    \\  }
    \\  throw new Error('No Chromium/Chrome binary found. Set DOLLY_BROWSER or install chromium.');
    \\}
    \\
    \\function createCdpClient(wsUrl) {
    \\  return new Promise((resolve, reject) => {
    \\    const sock = new WebSocket(wsUrl);
    \\    let nextId = 1;
    \\    const pending = new Map();
    \\    const listeners = new Map();
    \\    sock.addEventListener('open', () => resolve({
    \\      sock,
    \\      send(method, params = {}, sessionId = undefined) {
    \\        const id = nextId++;
    \\        const msg = sessionId ? { id, method, params, sessionId } : { id, method, params };
    \\        return new Promise((res, rej) => {
    \\          const t = setTimeout(() => { pending.delete(id); rej(new Error(`CDP timeout: ${method}`)); }, 30000);
    \\          pending.set(id, { res: (v) => { clearTimeout(t); res(v); }, rej: (e) => { clearTimeout(t); rej(e); } });
    \\          sock.send(JSON.stringify(msg));
    \\        });
    \\      },
    \\      waitEvent(method, timeoutMs) {
    \\        return new Promise(resolve => {
    \\          const onEvent = () => { clearTimeout(timer); resolve(true); };
    \\          const timer = setTimeout(() => {
    \\            if (listeners.get(method) === onEvent) listeners.delete(method);
    \\            resolve(false);
    \\          }, timeoutMs);
    \\          listeners.set(method, onEvent);
    \\        });
    \\      },
    \\    }));
    \\    sock.addEventListener('error', reject);
    \\    sock.addEventListener('message', (ev) => {
    \\      const m = JSON.parse(ev.data.toString());
    \\      if (m.id && pending.has(m.id)) {
    \\        const p = pending.get(m.id);
    \\        pending.delete(m.id);
    \\        if (m.error) p.rej(new Error(m.error.message || JSON.stringify(m.error)));
    \\        else p.res(m.result);
    \\      } else if (m.method && listeners.has(m.method)) {
    \\        listeners.get(m.method)();
    \\        listeners.delete(m.method);
    \\      }
    \\    });
    \\  });
    \\}
    \\
    \\async function evaluate(cdp, sessionId, fn, ...args) {
    \\  const expression = '(' + fn.toString() + ')(...' + JSON.stringify(args) + ')';
    \\  const r = await cdp.send('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true }, sessionId);
    \\  if (r.exceptionDetails) throw new Error(excMsg(r.exceptionDetails, 'Page evaluation failed'));
    \\  return r.result.value;
    \\}
    \\
    \\async function navigate(cdp, sessionId, input) {
    \\  const url = !/^[a-z][\w+.-]*:/i.test(input) && /\.html?$/i.test(input) ? pathToFileURL(input).href : input;
    \\  const load = cdp.waitEvent('Page.loadEventFired', 15000);
    \\  const nav = await cdp.send('Page.navigate', { url }, sessionId);
    \\  if (nav.errorText) throw new Error('Navigation failed: ' + nav.errorText);
    \\  if (nav.loaderId && !await load) throw new Error('Navigation timeout waiting for Page.loadEventFired (15000 ms)');
    \\  await sleep(cfg.waitMs);
    \\  await settlePaint(cdp, sessionId, true);
    \\  return url;
    \\}
    \\
    \\// Poll from Node. A wait observes the current page, never ticks the clip clock.
    \\async function waitFor(cdp, sessionId, step, index) {
    \\  const {selector, timeout_ms: ms = 5000} = step;
    \\  const context = `wait_for step ${index} selector ${JSON.stringify(selector)} (timeout_ms=${ms})`;
    \\  if (!Number.isFinite(ms) || ms < 0 || ms > 2147483647) throw new Error(context + ': invalid timeout');
    \\  if (typeof selector !== 'string' || !selector.trim()) throw new Error(context + ': invalid CSS selector');
    \\  const deadline = performance.now() + ms;
    \\  const timeout = new Error(context + ': timeout waiting for a visible element');
    \\  function isVisible(sel) {
    \\    let matches;
    \\    try { matches = document.querySelectorAll(sel); } catch { return null; }
    \\    return [...matches].some(el => {
    \\      const r = el.getBoundingClientRect();
    \\      return r.width > 0 && r.height > 0 && el.checkVisibility({opacityProperty:true, visibilityProperty:true});
    \\    });
    \\  }
    \\  // Include a blocked renderer in the deadline. Zero requests one immediate probe.
    \\  let timer;
    \\  const expired = new Promise((_, reject) => {
    \\    if (ms) timer = setTimeout(() => reject(timeout), ms);
    \\  });
    \\  try {
    \\    do {
    \\      touchProgress();
    \\      const visible = await Promise.race([evaluate(cdp, sessionId, isVisible, selector), expired]);
    \\      if (visible === null) throw new Error(context + ': invalid CSS selector');
    \\      if (visible && (!ms || performance.now() <= deadline)) return;
    \\      await sleep(Math.min(25, Math.max(0, deadline - performance.now())));
    \\    } while (performance.now() < deadline);
    \\    throw timeout;
    \\  } finally {
    \\    clearTimeout(timer);
    \\  }
    \\}
    \\
    \\const transparentBg = { color: { r: 0, g: 0, b: 0, a: 0 } };
    \\
    \\async function configurePage(cdp, sessionId) {
    \\  const send = (method, params) => cdp.send(method, params, sessionId);
    \\  if (cfg.colorScheme) await send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: cfg.colorScheme }] });
    \\  if (cfg.locale) await send('Emulation.setLocaleOverride', { locale: cfg.locale });
    \\  if (cfg.timezone) await send('Emulation.setTimezoneOverride', { timezoneId: cfg.timezone });
    \\  if (cfg.transparent) await send('Emulation.setDefaultBackgroundColorOverride', transparentBg);
    \\  if (!cfg.storageState) return;
    \\  // Never serialize auth in a manifest, driver result, diagnostic or recipe.
    \\  try {
    \\    const state = JSON.parse(readFileSync(cfg.storageState, 'utf8'));
    \\    for (const {name,value,domain,path,expires,httpOnly,secure,sameSite} of state.cookies ?? []) {
    \\      const result = await send('Network.setCookie', {name,value,domain,path,expires: expires < 0 ? undefined : expires,httpOnly,secure,sameSite});
    \\      if (!result.success) throw new Error();
    \\    }
    \\    for (const { origin, localStorage } of state.origins ?? []) {
    \\      if (!localStorage?.length || origin === 'null') continue;
    \\      const source = 'if (location.origin === ' + JSON.stringify(origin) + ') { for (const {name,value} of ' +
    \\        JSON.stringify(localStorage) + ') window.localStorage.setItem(name,value); }';
    \\      await send('Page.addScriptToEvaluateOnNewDocument', { source });
    \\    }
    \\  } catch { throw new Error('Unable to import browser storage state'); }
    \\}
    \\
    \\const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
    \\
    \\async function settlePaint(cdp, sessionId, waitFonts = true) {
    \\  await cdp.send('Runtime.evaluate', {
    \\    expression: `(async () => {
    \\      const n = window.__dollyNative;
    \\      const rAF = n ? n.rAF : window.requestAnimationFrame.bind(window);
    \\      const sTO = n ? n.setTimeout : window.setTimeout.bind(window);
    \\      if (${waitFonts ? 'true' : 'false'} && document.fonts && document.fonts.ready) {
    \\        try { await Promise.race([document.fonts.ready, new Promise((r) => sTO(r, 4000))]); } catch {}
    \\      }
    \\      await new Promise((r) => {
    \\        let done = false;
    \\        const fin = () => { if (!done) { done = true; r(); } };
    \\        sTO(fin, 1500);
    \\        rAF(() => rAF(fin));
    \\      });
    \\      return true;
    \\    })()`,
    \\    awaitPromise: true,
    \\  }, sessionId);
    \\}
    \\
    \\const KEY_DEFS = {
    \\  Enter:      { key: 'Enter', code: 'Enter', vk: 13, text: '\r' },
    \\  Tab:        { key: 'Tab', code: 'Tab', vk: 9 },
    \\  Escape:     { key: 'Escape', code: 'Escape', vk: 27 },
    \\  Backspace:  { key: 'Backspace', code: 'Backspace', vk: 8 },
    \\  Delete:     { key: 'Delete', code: 'Delete', vk: 46 },
    \\  Space:      { key: ' ', code: 'Space', vk: 32, text: ' ' },
    \\  ' ':        { key: ' ', code: 'Space', vk: 32, text: ' ' },
    \\  ArrowUp:    { key: 'ArrowUp', code: 'ArrowUp', vk: 38 },
    \\  ArrowDown:  { key: 'ArrowDown', code: 'ArrowDown', vk: 40 },
    \\  ArrowLeft:  { key: 'ArrowLeft', code: 'ArrowLeft', vk: 37 },
    \\  ArrowRight: { key: 'ArrowRight', code: 'ArrowRight', vk: 39 },
    \\  Home:       { key: 'Home', code: 'Home', vk: 36 },
    \\  End:        { key: 'End', code: 'End', vk: 35 },
    \\  PageUp:     { key: 'PageUp', code: 'PageUp', vk: 33 },
    \\  PageDown:   { key: 'PageDown', code: 'PageDown', vk: 34 },
    \\};
    \\
    \\function keyDefFor(k) {
    \\  if (KEY_DEFS[k]) return KEY_DEFS[k];
    \\  if (typeof k === 'string' && k.length === 1) {
    \\    const ch = k;
    \\    const up = ch.toUpperCase();
    \\    const code = (up >= 'A' && up <= 'Z') ? `Key${up}` : (ch >= '0' && ch <= '9') ? `Digit${ch}` : '';
    \\    return { key: ch, code, vk: up.charCodeAt(0), text: ch };
    \\  }
    \\  return { key: String(k), code: '', vk: 0 };
    \\}
    \\
    \\function modifierMask(mods) {
    \\  if (!Array.isArray(mods)) return 0;
    \\  let m = 0;
    \\  for (const name of mods) {
    \\    const l = String(name).toLowerCase();
    \\    if (l === 'alt' || l === 'option') m |= 1;
    \\    else if (l === 'control' || l === 'ctrl') m |= 2;
    \\    else if (l === 'meta' || l === 'cmd' || l === 'command') m |= 4;
    \\    else if (l === 'shift') m |= 8;
    \\  }
    \\  return m;
    \\}
    \\
    \\async function dispatchKeyPress(cdp, sessionId, keyName, modifiers = 0) {
    \\  const def = keyDefFor(keyName);
    \\  const isPrintable = Boolean(def.text) && (modifiers & (1 | 2 | 4)) === 0;
    \\  await cdp.send('Input.dispatchKeyEvent', {
    \\    type: isPrintable ? 'keyDown' : 'rawKeyDown',
    \\    key: def.key,
    \\    code: def.code || undefined,
    \\    windowsVirtualKeyCode: def.vk || undefined,
    \\    nativeVirtualKeyCode: def.vk || undefined,
    \\    text: isPrintable ? def.text : undefined,
    \\    unmodifiedText: isPrintable ? def.text : undefined,
    \\    modifiers,
    \\  }, sessionId);
    \\  await cdp.send('Input.dispatchKeyEvent', {
    \\    type: 'keyUp',
    \\    key: def.key,
    \\    code: def.code || undefined,
    \\    windowsVirtualKeyCode: def.vk || undefined,
    \\    nativeVirtualKeyCode: def.vk || undefined,
    \\    modifiers,
    \\  }, sessionId);
    \\}
    \\
    \\async function dispatchGrapheme(cdp, sessionId, g) {
    \\  if (g.length === 1 && g.charCodeAt(0) >= 32 && g.charCodeAt(0) <= 126) {
    \\    await dispatchKeyPress(cdp, sessionId, g, 0);
    \\  } else {
    \\    await cdp.send('Input.insertText', { text: g }, sessionId);
    \\  }
    \\}
    \\
    \\async function ensureCursorOverlay(cdp, sessionId, enabled) {
    \\  if (!enabled) return;
    \\  await cdp.send('Runtime.evaluate', {
    \\    expression: `(() => {
    \\      if (window.__dollyCursor) return true;
    \\      const host = document.createElement('div');
    \\      host.id = '__dolly_cursor_host';
    \\      host.style.cssText = 'position:fixed;left:0;top:0;width:0;height:0;margin:0;padding:0;border:0;background:transparent;overflow:visible;pointer-events:none;z-index:2147483647;';
    \\      try { host.setAttribute('popover', 'manual'); } catch {}
    \\      const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
    \\      svg.setAttribute('width', '28');
    \\      svg.setAttribute('height', '28');
    \\      svg.setAttribute('viewBox', '0 0 28 28');
    \\      svg.style.cssText = 'position:fixed;left:-100px;top:-100px;pointer-events:none;overflow:visible;filter:drop-shadow(0 1.5px 2.5px rgba(0,0,0,0.38));';
    \\      const arrowPath = document.createElementNS('http://www.w3.org/2000/svg', 'path');
    \\      arrowPath.setAttribute('d', 'M2 2 L2 21.5 L7.2 16.6 L11.4 24.5 L14.4 23 L10.2 15.2 L17 14.8 Z');
    \\      arrowPath.setAttribute('fill', '#111318');
    \\      arrowPath.setAttribute('stroke', '#FFFFFF');
    \\      arrowPath.setAttribute('stroke-width', '1.6');
    \\      arrowPath.setAttribute('stroke-linejoin', 'round');
    \\      svg.appendChild(arrowPath);
    \\      host.appendChild(svg);
    \\      document.documentElement.appendChild(host);
    \\      try { if (typeof host.showPopover === 'function') host.showPopover(); } catch {}
    \\      window.__dollyCursor = {
    \\        move(x, y, pressed) {
    \\          try { if (typeof host.showPopover === 'function' && !host.matches(':popover-open')) host.showPopover(); } catch {}
    \\          svg.style.left = (x - 2) + 'px';
    \\          svg.style.top = (y - 2) + 'px';
    \\          svg.style.transform = pressed ? 'scale(0.92)' : 'scale(1)';
    \\          svg.style.transformOrigin = '2px 2px';
    \\        },
    \\      };
    \\      return true;
    \\    })()`,
    \\  }, sessionId);
    \\}
    \\
    \\async function updateCursorOverlay(cdp, sessionId, enabled, x, y, pressed = false) {
    \\  if (!enabled) return;
    \\  await cdp.send('Runtime.evaluate', {
    \\    expression: `window.__dollyCursor && window.__dollyCursor.move(${x}, ${y}, ${pressed ? 'true' : 'false'})`,
    \\  }, sessionId);
    \\}
    \\
    \\async function resolveElementCenter(cdp, sessionId, selector, allowScrollIntoView = false) {
    \\  const expr = `(() => {
    \\    const el = document.querySelector(${JSON.stringify(selector)});
    \\    if (!el) throw new Error('Selector not found: ' + ${JSON.stringify(selector)});
    \\    if (${allowScrollIntoView ? 'true' : 'false'}) el.scrollIntoView({ block: 'center', inline: 'center' });
    \\    const r = el.getBoundingClientRect();
    \\    if (r.width <= 0 || r.height <= 0) throw new Error('Element has zero size: ' + ${JSON.stringify(selector)});
    \\    return { x: r.left + r.width / 2, y: r.top + r.height / 2, w: r.width, h: r.height };
    \\  })()`;
    \\  const r = await cdp.send('Runtime.evaluate', { expression: expr, returnByValue: true }, sessionId);
    \\  if (r.exceptionDetails) throw new Error(excMsg(r.exceptionDetails, `resolve failed for ${selector}`));
    \\  return r.result.value;
    \\}
    \\
    \\function spawnClipEncoder(tmpVideoPath, fps, codec) {
    \\  const args = codec === 'libx264rgb'
    \\    ? [
    \\        '-y', '-v', 'error',
    \\        '-f', 'image2pipe', '-framerate', String(fps), '-c:v', 'png', '-i', 'pipe:0',
    \\        '-map', '0:v:0', '-an',
    \\        '-c:v', 'libx264rgb', '-pix_fmt', 'rgb24', '-qp', '0', '-preset', 'ultrafast',
    \\        '-g', '15', '-keyint_min', '15', '-bf', '0', '-sc_threshold', '0',
    \\        '-video_track_timescale', '60000',
    \\        '-movflags', '+faststart',
    \\        '-f', 'mp4', tmpVideoPath,
    \\      ]
    \\    : [
    \\        '-y', '-v', 'error',
    \\        '-f', 'image2pipe', '-framerate', String(fps), '-c:v', 'png', '-i', 'pipe:0',
    \\        '-map', '0:v:0', '-an',
    \\        '-c:v', 'copy',
    \\        '-video_track_timescale', '60000',
    \\        '-f', 'mov', tmpVideoPath,
    \\      ];
    \\  const ff = spawn('ffmpeg', args, { stdio: ['pipe', 'ignore', 'pipe'] });
    \\  encoders.add(ff);
    \\  let errBuf = '';
    \\  ff.stderr.on('data', (c) => { errBuf += c.toString(); });
    \\  const done = new Promise((res, rej) => {
    \\    ff.on('error', rej);
    \\    ff.on('close', (code) => {
    \\      encoders.delete(ff);
    \\      if (code === 0) res();
    \\      else rej(new Error(`ffmpeg clip mux failed (exit ${code}): ${errBuf}`));
    \\    });
    \\  });
    \\  // The first encoder may fail before the last pipe gets its first frame.
    \\  done.catch(() => {});
    \\  ff.stdin.on('error', () => {}); // reported by done
    \\  return { ff, done };
    \\}
    \\
    \\async function writePipeChunk(stream, buf) {
    \\  await new Promise((res, rej) => stream.write(buf, e => e ? rej(e) : res()));
    \\}
    \\
    \\function subjectSpecs(step) {
    \\  const specs = new Map();
    \\  for (const {id, selector} of [...(cfg.subjects ?? []), ...(step.subjects ?? [])]) {
    \\    if (!id || !selector || specs.has(id)) throw new Error('Invalid or duplicate subject: ' + id);
    \\    specs.set(id, {id, selector, mode: 'anchor'});
    \\  }
    \\  for (const layer of [...cfg.layers, ...(step.layers ?? [])]) {
    \\    const {id, selector, mode = 'crop', z_lift_m = 0.06, pad_px = 0} = layer;
    \\    if (!id || !selector || specs.has(id) || !['crop','rgba'].includes(mode ?? 'crop') ||
    \\        !Number.isFinite(z_lift_m) || !Number.isFinite(pad_px) || pad_px < 0)
    \\      throw new Error('Invalid or duplicate layer: ' + id);
    \\    specs.set(id, {id, selector, mode: mode ?? 'crop', z_lift_m, pad_px});
    \\  }
    \\  return [...specs.values()];
    \\}
    \\
    \\// Runs inside Chromium at a fixed virtual instant. A missing target is a hidden frame,
    \\// so entrances, exits and retake diagnostics don't require placeholder DOM nodes.
    \\function measureSubjects(specs) {
    \\  return specs.map(({selector, mode, pad_px: pad = 0}) => {
    \\    const matches = document.querySelectorAll(selector);
    \\    if (matches.length > 1) throw new Error('Ambiguous selector: ' + selector);
    \\    const el = matches[0];
    \\    const hidden = {visible:false, bounds:null, corner_radius_px:0};
    \\    if (!el || !el.checkVisibility({opacityProperty:true, visibilityProperty:true})) return hidden;
    \\    const r = el.getBoundingClientRect();
    \\    if (!r.width || !r.height || r.right <= 0 || r.bottom <= 0 || r.left >= innerWidth || r.top >= innerHeight) return hidden;
    \\    if (mode === 'rgba') {
    \\      for (const node of [el, ...el.querySelectorAll('*')]) {
    \\        if (getComputedStyle(node).backdropFilter !== 'none') throw new Error('RGBA cannot isolate backdrop-filter: ' + selector);
    \\      }
    \\    }
    \\    const d = devicePixelRatio, w = innerWidth*d, h = innerHeight*d;
    \\    const bounds = [Math.max(0, Math.floor((r.left-pad)*d)/w), Math.max(0, Math.floor((r.top-pad)*d)/h),
    \\                    Math.min(1, Math.ceil((r.right+pad)*d)/w), Math.min(1, Math.ceil((r.bottom+pad)*d)/h)];
    \\    const radius = getComputedStyle(el).borderTopLeftRadius;
    \\    const px = (parseFloat(radius) || 0) * (radius.endsWith('%') ? Math.min(r.width,r.height)/100 : 1);
    \\    return {visible:true, bounds, corner_radius_px:px};
    \\  });
    \\}
    \\
    \\function maskPage(selectors, isolate) {
    \\  const effects = [], scroll = new Map(), focus = document.activeElement;
    \\  const remember = el => {
    \\    for (let n = el; n; n = n.parentElement) scroll.set(n, [n.scrollLeft,n.scrollTop]);
    \\  };
    \\  remember(document.scrollingElement);
    \\  remember(focus);
    \\  window.__dollyUnmask = () => {
    \\    delete window.__dollyUnmask;
    \\    for (const effect of effects.reverse()) effect.cancel();
    \\    if (focus !== document.activeElement || [...scroll].some(([n,[x,y]]) => n.scrollLeft !== x || n.scrollTop !== y))
    \\      throw new Error('Layer extraction changed focus or scroll');
    \\  };
    \\  const pause = (node, values) => {
    \\    const effect = node.animate([values,values], {duration:1, fill:'both'});
    \\    effects.push(effect);
    \\    effect.pause();
    \\    effect.currentTime = 0;
    \\  };
    \\  const hide = node => {
    \\    if (getComputedStyle(node).display === 'none') return;
    \\    pause(node, {clipPath:'inset(100%)'});
    \\    if (getComputedStyle(node).clipPath !== 'inset(100%)') throw new Error('Layer mask lost clip-path cascade: ' + node.tagName);
    \\  };
    \\  for (const selector of selectors) {
    \\    const el = document.querySelector(selector);
    \\    if (!el) throw new Error('Layer detached: ' + selector);
    \\    remember(el);
    \\    if (!isolate) { hide(el); continue; }
    \\    for (let child = el; child.parentElement; child = child.parentElement) {
    \\      const parent = child.parentElement;
    \\      for (const sibling of parent.children) if (sibling !== child) hide(sibling);
    \\      if (getComputedStyle(parent).backdropFilter !== 'none') throw new Error('RGBA cannot isolate ancestor backdrop-filter');
    \\      pause(parent, {backgroundColor:'transparent', backgroundImage:'none', borderColor:'transparent', boxShadow:'none'});
    \\      const style = getComputedStyle(parent);
    \\      if (style.backgroundImage !== 'none' || style.backgroundColor !== 'rgba(0, 0, 0, 0)')
    \\        throw new Error('Cannot remove RGBA ancestor background');
    \\    }
    \\  }
    \\  if (isolate && !selectors.length) {
    \\    // Chrome propagates the body's background to the canvas, outside the root clip.
    \\    for (const node of [document.documentElement, document.body]) {
    \\      if (node) pause(node, {backgroundColor:'transparent', backgroundImage:'none'});
    \\    }
    \\    hide(document.documentElement);
    \\  }
    \\}
    \\
    \\// Run after any WAAPI layer isolation, so its sibling walk never hides the
    \\// overlay. Only geometry and styles are needed. Never read text or form values.
    \\function coverMasks(masks) {
    \\  const host = document.createElement('div');
    \\  const shadow = host.attachShadow({mode:'closed'});
    \\  host.popover = 'manual';
    \\  for (const [key,value] of Object.entries({
    \\    all:'initial', position:'fixed', inset:'0', 'pointer-events':'none', 'z-index':'2147483647',
    \\  })) host.style.setProperty(key, value, 'important');
    \\  const measure = () => {
    \\    const boxes = [];
    \\    for (const [index, mask] of masks.entries()) {
    \\      let matches;
    \\      try { matches = [...document.querySelectorAll(mask.selector)].filter(el => el !== host); }
    \\      catch { return `Mask ${index}: invalid CSS selector ${JSON.stringify(mask.selector)}`; }
    \\      if (!matches.length && mask.required)
    \\        return `Required mask ${index} matched no elements: ${JSON.stringify(mask.selector)}`;
    \\      for (const el of matches) {
    \\        const r = el.getBoundingClientRect();
    \\        const style = getComputedStyle(el);
    \\        if (style.display === 'contents') return `Mask ${index}: display:contents has no box. Select its children instead.`;
    \\        if (!r.width || !r.height) continue;
    \\        const d = devicePixelRatio;
    \\        const x = Math.floor(r.left*d)/d, y = Math.floor(r.top*d)/d;
    \\        boxes.push({
    \\          position:'fixed', pointerEvents:'none', backgroundColor:mask.color,
    \\          left:x+'px', top:y+'px', width:(Math.ceil(r.right*d)/d-x)+'px', height:(Math.ceil(r.bottom*d)/d-y)+'px',
    \\          borderRadius:mask.radius_px == null ? style.borderRadius : mask.radius_px+'px',
    \\        });
    \\      }
    \\    }
    \\    return boxes;
    \\  };
    \\  const boxes = measure();
    \\  if (typeof boxes === 'string') return boxes;
    \\  for (const box of boxes) {
    \\    const cover = document.createElement('div');
    \\    Object.assign(cover.style, box);
    \\    shadow.appendChild(cover);
    \\  }
    \\  document.documentElement.appendChild(host);
    \\  try {
    \\    host.showPopover();
    \\    if (!host.matches(':popover-open')) throw new Error();
    \\  } catch {
    \\    host.remove();
    \\    return 'Cannot install redaction masks in the top layer';
    \\  }
    \\  window.__dollyFinishMasks = () => {
    \\    try {
    \\      // Discard the in-memory PNG if a navigation, page mutation or asynchronous
    \\      // scroll invalidated coverage while Chrome was taking the screenshot.
    \\      return host.matches(':popover-open') && JSON.stringify(measure()) === JSON.stringify(boxes);
    \\    } finally {
    \\      host.remove();
    \\      delete window.__dollyFinishMasks;
    \\    }
    \\  };
    \\  return null;
    \\}
    \\
    \\async function screenshot(cdp, sessionId, optimizeForSpeed = true) {
    \\  const masked = cfg.masks?.length > 0;
    \\  if (masked) {
    \\    const issue = await evaluate(cdp, sessionId, coverMasks, cfg.masks);
    \\    if (issue !== null) throw new Error(issue || 'Cannot install redaction masks');
    \\  }
    \\  try {
    \\    const shot = await cdp.send('Page.captureScreenshot', {format:'png', fromSurface:true, optimizeForSpeed}, sessionId);
    \\    return Buffer.from(shot.data, 'base64');
    \\  } finally {
    \\    if (masked && !await evaluate(cdp, sessionId, () => window.__dollyFinishMasks?.()))
    \\      throw new Error('Redaction masks changed during screenshot. Wait for a stable layout.');
    \\  }
    \\}
    \\
    \\async function maskedFrame(cdp, sessionId, selectors, isolate) {
    \\  const background = params => cdp.send('Emulation.setDefaultBackgroundColorOverride', params, sessionId);
    \\  try {
    \\    if (isolate && !cfg.transparent) await background(transparentBg);
    \\    await evaluate(cdp, sessionId, maskPage, selectors, isolate);
    \\    await settlePaint(cdp, sessionId, false);
    \\    return await screenshot(cdp, sessionId);
    \\  } finally {
    \\    try {
    \\      await evaluate(cdp, sessionId, () => { window.__dollyUnmask?.(); });
    \\    } finally {
    \\      if (isolate && !cfg.transparent) await background({});
    \\      await settlePaint(cdp, sessionId, false);
    \\    }
    \\  }
    \\}
    \\
    \\async function recordClip(cdp, sessionId, clipStep, clipStateIdx, stateStartSec) {
    \\  const clipId = sanitizeIdSegment(clipStep.id || `clip_${clipStateIdx}`);
    \\  const fps = Number(clipStep.fps || cfg.fps || 60);
    \\  if (![24, 30, 60].includes(fps)) throw new Error(`Unsupported clip fps: ${fps}`);
    \\  const codec = cfg.transparent ? 'png' : (clipStep.codec || cfg.clipCodec || 'png');
    \\  const specs = subjectSpecs(clipStep);
    \\  const subjects = specs.map(s => ({...s, frames:[]}));
    \\  const layers = subjects.filter(s => s.mode !== 'anchor');
    \\  const needFull = !layers.length || layers.some(s => s.mode === 'crop');
    \\  const ext = codec === 'libx264rgb' ? 'mp4' : 'mov';
    \\  // A crop's page state names the clean plate, while its sidecar and full frame share a stem.
    \\  const prior = cfg.retakeClip?.file;
    \\  if (prior) clipStep.file = layers.length && needFull ? prior.replace(/\.plate(\.[^.]+)$/, '$1') : prior;
    \\  const file = mediaName(clipStep.file || `${String(clipStateIdx).padStart(2, '0')}-${clipId}.${ext}`, clipId, layers);
    \\  const { framesRoot } = validateOutputFile(cfg.framesDir, file);
    \\  const eventsFile = file.replace(/\.[^.]+$/, '') + '.events.json';
    \\  const { outFile: outEventsFile } = validateOutputFile(cfg.framesDir, eventsFile);
    \\
    \\  const useVirtualClock = (clipStep.clock || cfg.clock || 'virtual') === 'virtual';
    \\  const showCursor = clipStep.cursor !== undefined ? Boolean(clipStep.cursor) : Boolean(cfg.cursor);
    \\  const rng = mulberry32((Number(cfg.seed ?? 1337) ^ fnv1a32(clipId)) >>> 0);
    \\  const segmenter = new Intl.Segmenter(undefined, { granularity: 'grapheme' });
    \\
    \\  if (layers.length && !useVirtualClock) throw new Error('Live Layers require the virtual clock');
    \\  const outputs = [];
    \\  function output(name, format) {
    \\    const {outFile} = validateOutputFile(cfg.framesDir, name);
    \\    const tmp = join(framesRoot, '.dolly-clip-' + randomBytes(8).toString('hex'));
    \\    const stream = {tmp, outFile, ...spawnClipEncoder(tmp, fps, format)};
    \\    outputs.push(stream);
    \\    return stream.ff.stdin;
    \\  }
    \\  const stem = file.replace(/\.[^.]+$/, '');
    \\  const baseFile = layers.length && needFull ? mediaName(stem + '.plate.' + ext, clipId) : file;
    \\  const base = output(baseFile, codec);
    \\  const full = layers.length && needFull ? output(file, codec) : null;
    \\  const isolated = new Map();
    \\  for (const [i, layer] of layers.entries()) {
    \\    let media = file;
    \\    if (layer.mode === 'rgba') {
    \\      media = mediaName(stem + '.' + i + '-' + sanitizeIdSegment(layer.id) + '.mov', clipId, [layer]);
    \\      isolated.set(layer, output(media, 'png'));
    \\    }
    \\    layer.rel_path = 'frames/' + media;
    \\  }
    \\
    \\  let frameIdx = 0;
    \\  let cursorX = cfg.width * 0.5;
    \\  let cursorY = cfg.height * 0.5;
    \\  let lastPngHash = null;
    \\  const events = [];
    \\  const emittedCues = [];
    \\  const pendingVisible = [];
    \\  const kindCounts = {};
    \\
    \\  if (useVirtualClock) {
    \\    try { await cdp.send('Animation.enable', {}, sessionId); await cdp.send('Animation.setPlaybackRate', { playbackRate: 0 }, sessionId); } catch {}
    \\    await cdp.send('Runtime.evaluate', { expression: 'window.__dollyClock && window.__dollyClock.activate()' }, sessionId);
    \\  }
    \\  await ensureCursorOverlay(cdp, sessionId, showCursor);
    \\
    \\  async function captureOneFrame() {
    \\    touchProgress();
    \\    const tMs = (frameIdx * 1000) / fps;
    \\    if (useVirtualClock) {
    \\      await cdp.send('Runtime.evaluate', { expression: `window.__dollyClock && window.__dollyClock.advanceTo(${tMs})` }, sessionId);
    \\      await settlePaint(cdp, sessionId, false);
    \\    } else {
    \\      await sleep(Math.max(1, Math.round(1000 / fps)));
    \\      await settlePaint(cdp, sessionId, false);
    \\    }
    \\    if (subjects.length) {
    \\      const readings = await evaluate(cdp, sessionId, measureSubjects, specs);
    \\      readings.forEach((r,i) => subjects[i].frames.push({frame:frameIdx, t_sec:stateStartSec+frameIdx/fps, ...r}));
    \\    }
    \\    const original = needFull ? await screenshot(cdp, sessionId) : null;
    \\    const visible = layers.filter(s => s.frames.at(-1).visible).map(s => s.selector);
    \\    const plate = visible.length ? await maskedFrame(cdp, sessionId, visible, false) : original ?? await screenshot(cdp, sessionId);
    \\    if (full) await writePipeChunk(full, original);
    \\    await writePipeChunk(base, plate);
    \\    const pngBuf = original ?? plate;
    \\    const hash = createHash('sha256').update(pngBuf);
    \\    for (const [layer, pipe] of isolated) {
    \\      const png = await maskedFrame(cdp, sessionId, layer.frames.at(-1).visible ? [layer.selector] : [], true);
    \\      await writePipeChunk(pipe, png);
    \\      if (!original) hash.update(png);
    \\    }
    \\    const h = hash.digest('hex').slice(0, 16);
    \\    if (lastPngHash !== null && h !== lastPngHash && pendingVisible.length > 0) {
    \\      for (const ev of pendingVisible) {
    \\        if (ev.visible_frame === null) ev.visible_frame = frameIdx;
    \\      }
    \\      pendingVisible.length = 0;
    \\    }
    \\    lastPngHash = h;
    \\    frameIdx++;
    \\  }
    \\
    \\  function recordInteraction(kind, customId, label, pt) {
    \\    kindCounts[kind] = (kindCounts[kind] || 0) + 1;
    \\    const seq = String(kindCounts[kind]).padStart(3, '0');
    \\    const suffix = customId ? sanitizeIdSegment(customId) : seq;
    \\    const id = `ix.${clipId}.${kind}.${suffix}`;
    \\    const tSec = stateStartSec + (frameIdx / fps);
    \\    const uv = pt ? [
    \\      Math.max(0, Math.min(1, Number((pt.x / cfg.width).toFixed(5)))),
    \\      Math.max(0, Math.min(1, Number((pt.y / cfg.height).toFixed(5)))),
    \\    ] : null;
    \\    const clamp = v => Math.min(1, Math.max(0, v));
    \\    const bounds = pt?.w ? [clamp((pt.x-pt.w/2)/cfg.width),clamp((pt.y-pt.h/2)/cfg.height),
    \\                            clamp((pt.x+pt.w/2)/cfg.width),clamp((pt.y+pt.h/2)/cfg.height)] : null;
    \\    const ev = { id, kind, frame: frameIdx, visible_frame: null, t_sec: tSec, uv, bounds, label };
    \\    events.push(ev);
    \\    pendingVisible.push(ev);
    \\    emittedCues.push({ id, label, t_sec: tSec, kind: 'marker', action_kind: kind, clip_id: clipId });
    \\  }
    \\
    \\  async function movePointer(tx, ty, nFrames, easeName) {
    \\    const sx = cursorX, sy = cursorY;
    \\    const stepsN = Math.max(1, nFrames);
    \\    for (let k = 1; k <= stepsN; k++) {
    \\      const w = evalEase(easeName || 'ease_in_out', k / stepsN);
    \\      cursorX = sx + (tx - sx) * w;
    \\      cursorY = sy + (ty - sy) * w;
    \\      await cdp.send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: cursorX, y: cursorY }, sessionId);
    \\      await updateCursorOverlay(cdp, sessionId, showCursor, cursorX, cursorY, false);
    \\      await captureOneFrame();
    \\    }
    \\  }
    \\
    \\  try {
    \\    const subSteps = Array.isArray(clipStep.steps) ? clipStep.steps : [];
    \\    // Capture initial frame if no steps exist
    \\    if (subSteps.length === 0) {
    \\      const holdN = Math.max(1, Number(clipStep.frames || fps));
    \\      for (let k = 0; k < holdN; k++) await captureOneFrame();
    \\    }
    \\    for (const [stepIndex, s] of subSteps.entries()) {
    \\      touchProgress();
    \\      const act = s.action;
    \\      if (act === 'goto') {
    \\        await navigate(cdp, sessionId, s.url);
    \\        if (useVirtualClock) await evaluate(cdp, sessionId, () => window.__dollyClock.activate());
    \\        await ensureCursorOverlay(cdp, sessionId, showCursor);
    \\      } else if (act === 'hold' || act === 'wait_frames' || act === 'wait_ms') {
    \\        const n = typeof s.frames === 'number'
    \\          ? Math.max(1, Math.round(s.frames))
    \\          : Math.max(1, Math.round(((s.ms ?? 300) * fps) / 1000));
    \\        for (let k = 0; k < n; k++) await captureOneFrame();
    \\      } else if (act === 'wait_for') {
    \\        await waitFor(cdp, sessionId, s, stepIndex);
    \\      } else if (act === 'move' || act === 'hover') {
    \\        const pt = s.selector ? await resolveElementCenter(cdp, sessionId, s.selector, Boolean(s.scroll_into_view)) : { x: Number(s.x ?? cursorX), y: Number(s.y ?? cursorY) };
    \\        const n = typeof s.frames === 'number'
    \\          ? Math.max(1, Math.round(s.frames))
    \\          : Math.max(1, Math.round(((s.ms ?? s.duration_ms ?? 250) * fps) / 1000));
    \\        await movePointer(pt.x, pt.y, n, s.ease || 'ease_in_out');
    \\        if (act === 'hover' || s.cue) {
    \\          recordInteraction('hover', s.id || (typeof s.cue === 'string' ? s.cue : null), s.label || `Hover ${s.selector || ''}`.trim(), pt);
    \\        }
    \\      } else if (act === 'click') {
    \\        const pt = s.selector ? await resolveElementCenter(cdp, sessionId, s.selector, Boolean(s.scroll_into_view)) : { x: Number(s.x ?? cursorX), y: Number(s.y ?? cursorY) };
    \\        const dist = Math.hypot(pt.x - cursorX, pt.y - cursorY);
    \\        const moveMs = s.move_ms ?? (dist > 2 ? 220 : 0);
    \\        if (moveMs > 0) {
    \\          const moveN = Math.max(1, Math.round((moveMs * fps) / 1000));
    \\          await movePointer(pt.x, pt.y, moveN, s.ease || 'ease_in_out');
    \\        } else {
    \\          cursorX = pt.x; cursorY = pt.y;
    \\          await cdp.send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: cursorX, y: cursorY }, sessionId);
    \\        }
    \\        const btn = s.button || 'left';
    \\        await cdp.send('Input.dispatchMouseEvent', { type: 'mousePressed', x: cursorX, y: cursorY, button: btn, clickCount: 1 }, sessionId);
    \\        await updateCursorOverlay(cdp, sessionId, showCursor, cursorX, cursorY, true);
    \\        if (s.cue !== false) {
    \\          recordInteraction('click', s.id || (typeof s.cue === 'string' ? s.cue : null), s.label || `Click ${s.selector || ''}`.trim(), pt);
    \\        }
    \\        const holdN = typeof s.hold_frames === 'number'
    \\          ? Math.max(1, Math.round(s.hold_frames))
    \\          : Math.max(1, Math.round(((s.hold_ms ?? 60) * fps) / 1000));
    \\        for (let k = 0; k < holdN; k++) await captureOneFrame();
    \\        await cdp.send('Input.dispatchMouseEvent', { type: 'mouseReleased', x: cursorX, y: cursorY, button: btn, clickCount: 1 }, sessionId);
    \\        await updateCursorOverlay(cdp, sessionId, showCursor, cursorX, cursorY, false);
    \\        const afterN = Math.max(1, Math.round(((s.wait_ms ?? 34) * fps) / 1000));
    \\        for (let k = 0; k < afterN; k++) await captureOneFrame();
    \\      } else if (act === 'type') {
    \\        let pt = null;
    \\        if (s.selector) {
    \\          pt = await resolveElementCenter(cdp, sessionId, s.selector, Boolean(s.scroll_into_view));
    \\          const r = await cdp.send('Runtime.evaluate', {
    \\            expression: `(() => { const el = document.querySelector(${JSON.stringify(s.selector)}); if (el) el.focus(); return true; })()`,
    \\          }, sessionId);
    \\          if (r.exceptionDetails) throw new Error(excMsg(r.exceptionDetails, 'type focus failed'));
    \\        }
    \\        const text = String(s.text ?? '');
    \\        const graphemes = Array.from(segmenter.segment(text), (seg) => seg.segment);
    \\        const baseFrames = typeof s.interval_frames === 'number'
    \\          ? Math.max(1, Math.round(s.interval_frames))
    \\          : typeof s.cps === 'number' && s.cps > 0
    \\            ? Math.max(1, Math.round(fps / s.cps))
    \\            : Math.max(1, Math.round(((s.cadence_ms ?? 75) * fps) / 1000));
    \\        const jitterFrames = typeof s.jitter_frames === 'number'
    \\          ? Math.max(0, s.jitter_frames)
    \\          : typeof s.jitter === 'number'
    \\            ? Math.max(0, baseFrames * s.jitter)
    \\            : Math.max(0, ((s.jitter_ms ?? 15) * fps) / 1000);
    \\        for (let gi = 0; gi < graphemes.length; gi++) {
    \\          await dispatchGrapheme(cdp, sessionId, graphemes[gi]);
    \\          if (s.cue !== false) {
    \\            const customKey = s.id ? `${sanitizeIdSegment(s.id)}_${String(gi + 1).padStart(3, '0')}` : null;
    \\            recordInteraction('key', customKey, `Key ${gi + 1}`, pt);
    \\          }
    \\          const jitterDelta = jitterFrames > 0 ? Math.round((rng() * 2 - 1) * jitterFrames) : 0;
    \\          const stepFrames = Math.max(1, baseFrames + jitterDelta);
    \\          for (let k = 0; k < stepFrames; k++) await captureOneFrame();
    \\        }
    \\      } else if (act === 'press') {
    \\        const pt = s.selector ? await resolveElementCenter(cdp, sessionId, s.selector, Boolean(s.scroll_into_view)) : null;
    \\        if (s.selector) {
    \\          await cdp.send('Runtime.evaluate', { expression: `document.querySelector(${JSON.stringify(s.selector)})?.focus()` }, sessionId);
    \\        }
    \\        const mods = modifierMask(s.modifiers);
    \\        await dispatchKeyPress(cdp, sessionId, s.key || 'Enter', mods);
    \\        if (s.cue !== false) {
    \\          const label = cfg.masks.length && s.key?.length === 1 ? 'Key press' : `Press ${s.key || 'Enter'}`;
    \\          recordInteraction('press', s.id || (typeof s.cue === 'string' ? s.cue : null), s.label || label, pt);
    \\        }
    \\        const afterN = Math.max(1, Math.round(((s.wait_ms ?? 80) * fps) / 1000));
    \\        for (let k = 0; k < afterN; k++) await captureOneFrame();
    \\      } else if (act === 'scroll') {
    \\        const pt = s.selector
    \\          ? await resolveElementCenter(cdp, sessionId, s.selector, false)
    \\          : { x: cfg.width * 0.5, y: cfg.height * 0.5 };
    \\        cursorX = pt.x; cursorY = pt.y;
    \\        await cdp.send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: cursorX, y: cursorY }, sessionId);
    \\        await updateCursorOverlay(cdp, sessionId, showCursor, cursorX, cursorY, false);
    \\        const n = typeof s.frames === 'number'
    \\          ? Math.max(1, Math.round(s.frames))
    \\          : Math.max(1, Math.round(((s.ms ?? s.duration_ms ?? 350) * fps) / 1000));
    \\        if (s.cue !== false) {
    \\          recordInteraction('scroll', s.id || (typeof s.cue === 'string' ? s.cue : null), s.label || `Scroll ${s.selector || ''}`.trim(), pt);
    \\        }
    \\        const totalDx = Number(s.dx ?? 0);
    \\        const totalDy = Number(s.dy ?? 0);
    \\        let accX = 0, accY = 0;
    \\        for (let k = 1; k <= n; k++) {
    \\          const w = evalEase(s.ease || 'cubic_out', k / n);
    \\          const nextX = Math.round(totalDx * w);
    \\          const nextY = Math.round(totalDy * w);
    \\          const ddx = nextX - accX;
    \\          const ddy = nextY - accY;
    \\          accX = nextX; accY = nextY;
    \\          if (ddx !== 0 || ddy !== 0) {
    \\            await cdp.send('Input.dispatchMouseEvent', {
    \\              type: 'mouseWheel',
    \\              x: cursorX,
    \\              y: cursorY,
    \\              deltaX: ddx,
    \\              deltaY: ddy,
    \\            }, sessionId);
    \\          }
    \\          await captureOneFrame();
    \\        }
    \\      } else if (act === 'screenshot') {
    \\        await captureOneFrame();
    \\      } else if (act === 'mark') {
    \\        const pt = s.selector ? await resolveElementCenter(cdp, sessionId, s.selector, false) : null;
    \\        recordInteraction('mark', s.id || null, s.label || s.id || 'Mark', pt);
    \\      } else if (act === 'eval') {
    \\        const r = await cdp.send('Runtime.evaluate', { expression: s.js, awaitPromise: true }, sessionId);
    \\        if (r.exceptionDetails) throw new Error(excMsg(r.exceptionDetails, 'eval failed'));
    \\      } else {
    \\        throw new Error(`Unknown clip step action: ${JSON.stringify(act)}`);
    \\      }
    \\    }
    \\    if (frameIdx === 0) await captureOneFrame();
    \\    // Finalize any pending visible_frame markers to their trigger frame
    \\    for (const ev of events) {
    \\      if (ev.visible_frame === null) ev.visible_frame = Math.min(ev.frame, frameIdx - 1);
    \\    }
    \\    for (const {ff} of outputs) ff.stdin.end();
    \\    await Promise.all(outputs.map(o => o.done));
    \\    for (const o of outputs) renameSync(o.tmp, o.outFile);
    \\  } catch (e) {
    \\    for (const {ff,tmp} of outputs) {
    \\      try { ff.kill('SIGKILL'); } catch {}
    \\      try { unlinkSync(tmp); } catch {}
    \\    }
    \\    throw e;
    \\  } finally {
    \\    if (useVirtualClock) {
    \\      try { await cdp.send('Runtime.evaluate', { expression: 'window.__dollyClock && window.__dollyClock.deactivate()' }, sessionId); } catch {}
    \\      try { await cdp.send('Animation.setPlaybackRate', { playbackRate: 1 }, sessionId); } catch {}
    \\    }
    \\  }
    \\
    \\  const durationSec = frameIdx / fps;
    \\  const manifest = {
    \\    version: 2,
    \\    subjects,
    \\    plate_file: layers.length ? baseFile : undefined,
    \\    clip_id: clipId,
    \\    file,
    \\    fps,
    \\    frames: frameIdx,
    \\    duration_sec: durationSec,
    \\    size: [cfg.width * cfg.scale, cfg.height * cfg.scale],
    \\    logical: [cfg.width, cfg.height],
    \\    scale: cfg.scale,
    \\    clock: useVirtualClock ? 'virtual' : 'realtime',
    \\    codec,
    \\    events,
    \\  };
    \\  writeAtomicFile(framesRoot, outEventsFile, Buffer.from(JSON.stringify(manifest, null, 2) + '\n', 'utf8'));
    \\
    \\  return {
    \\    state: {
    \\      id: clipId,
    \\      label: clipStep.label || clipStep.id || `Clip ${clipStateIdx}`,
    \\      rel_path: `frames/${baseFile}`,
    \\      subjects,
    \\      t_sec: stateStartSec,
    \\      duration_sec: durationSec,
    \\      is_clip: true,
    \\    },
    \\    cues: emittedCues,
    \\  };
    \\}
    \\
    \\async function renderCard(cdp, sessionId) {
    \\  await evaluate(cdp, sessionId, ({text, subtitle, font, font_size, color, bg}) => {
    \\    const family = new Map([['sans','system-ui, sans-serif'],['mono','ui-monospace, monospace'],['serif','Georgia, serif']]).get(font) ?? font;
    \\    if (!CSS.supports('font-family', family) || !CSS.supports('color',color) || !CSS.supports('color',bg))
    \\      throw new Error('Invalid card font or color');
    \\    // DOM properties, never user-supplied markup. Keep a single centred type block.
    \\    Object.assign(document.body.style, {margin:0, height:'100vh', display:'grid', placeItems:'center',
    \\      textAlign:'center', whiteSpace:'pre-wrap', fontFamily:family, color, backgroundColor:bg});
    \\    const block = document.createElement('div');
    \\    Object.assign(block.style, {fontSize:font_size+'px', fontWeight:'600', letterSpacing:'-0.035em', lineHeight:'1.12'});
    \\    block.textContent = text;
    \\    if (subtitle) {
    \\      const sub = document.createElement('div');
    \\      Object.assign(sub.style, {fontSize:'0.44em',fontWeight:'400',letterSpacing:'normal',marginTop:'0.65em',opacity:'0.8'});
    \\      sub.textContent = subtitle;
    \\      block.appendChild(sub);
    \\    }
    \\    document.body.appendChild(block);
    \\  }, cfg.card);
    \\  await settlePaint(cdp, sessionId);
    \\  const {framesRoot, outFile} = validateOutputFile(cfg.framesDir, cfg.file);
    \\  writeAtomicFile(framesRoot, outFile, await screenshot(cdp, sessionId));
    \\  cleanup();
    \\}
    \\
    \\async function main() {
    \\  // Progress watchdog: fails only if no step or frame makes progress for 45s (never kills valid long 4K clips).
    \\  const watchdog = setInterval(() => {
    \\    if (Date.now() - lastProgressMs > 45000) {
    \\      process.stderr.write('dolly capture error: capture stalled (no progress for 45s)\n');
    \\      cleanup();
    \\      process.exit(1);
    \\    }
    \\  }, 2000);
    \\  watchdog.unref();
    \\
    \\  mkdirSync(cfg.framesDir, { recursive: true });
    \\  const scriptDoc = cfg.script == null ? null : JSON.parse(cfg.script);
    \\  let steps = scriptDoc ? scriptDoc.steps : [{ action: 'screenshot', id: 'state_01', label: 'Captured UI', file: '01-capture.png' }];
    \\  cfg.subjects = scriptDoc?.subjects ?? [];
    \\  // A saved recipe also contains the script's layers. Read padding and selectors
    \\  // from the current script on retake, and retain CLI-only layers.
    \\  const scriptLayers = scriptDoc?.layers ?? [];
    \\  const declared = [...scriptLayers, ...(steps ?? []).flatMap(s => s.layers ?? [])];
    \\  cfg.layers = [...scriptLayers, ...(cfg.layers ?? []).filter(l => !declared.some(s => s.id === l.id))];
    \\  const explicitClip = Boolean(cfg.clipId);
    \\  if (!cfg.clipId && (cfg.layers.length || cfg.subjects.length) && !steps?.some(s => s.action === 'clip'))
    \\    cfg.clipId = 'capture';
    \\  if (cfg.clipId) {
    \\    // CLI `--clip <id>` shorthand wraps top-level steps into one clip step unless already a clip step
    \\    const alreadyClip = Array.isArray(steps) && steps.length === 1 && steps[0]?.action === 'clip';
    \\    if (alreadyClip) steps[0].id = cfg.clipId;
    \\    else if (steps?.some(s => s.action === 'clip')) {
    \\      if (!steps.some(s => s.action === 'clip' && s.id === cfg.clipId)) throw new Error('Clip not found: ' + cfg.clipId);
    \\      steps = steps.filter(s => s.action === 'clip' ? s.id === cfg.clipId : !cfg.retake || s.action !== 'screenshot');
    \\    }
    \\    else {
    \\      steps = [{
    \\        action: 'clip',
    \\        id: cfg.clipId,
    \\        label: scriptDoc?.label || cfg.clipId,
    \\        fps: scriptDoc?.fps || cfg.fps,
    \\        frames: scriptDoc?.frames,
    \\        cursor: scriptDoc?.cursor ?? cfg.cursor,
    \\        clock: scriptDoc?.clock || cfg.clock,
    \\        codec: scriptDoc?.codec || cfg.clipCodec,
    \\        steps: scriptDoc ? (scriptDoc.steps || []) : [{ action: 'hold', frames: explicitClip ? Number(cfg.fps || 60) : 1 }],
    \\      }];
    \\    }
    \\  }
    \\  if (!Array.isArray(steps) || steps.length === 0) {
    \\    throw new Error('capture script must contain a non-empty `steps` array');
    \\  }
    \\  const hasClips = steps.some((s) => s.action === 'clip');
    \\
    \\  const launched = await launchChrome();
    \\  chrome = launched.child;
    \\  const cdp = await createCdpClient(launched.wsUrl);
    \\  ws = cdp.sock;
    \\  touchProgress();
    \\
    \\  const { targetId } = await cdp.send('Target.createTarget', { url: 'about:blank' });
    \\  const { sessionId } = await cdp.send('Target.attachToTarget', { targetId, flatten: true });
    \\
    \\  await cdp.send('Page.enable', {}, sessionId);
    \\  await cdp.send('Runtime.enable', {}, sessionId);
    \\  if (hasClips) {
    \\    await cdp.send('Page.addScriptToEvaluateOnNewDocument', { source: VIRTUAL_CLOCK_PRELOAD }, sessionId);
    \\  }
    \\  await cdp.send('Emulation.setDeviceMetricsOverride', {
    \\    width: cfg.width,
    \\    height: cfg.height,
    \\    deviceScaleFactor: cfg.scale,
    \\    mobile: false,
    \\  }, sessionId);
    \\
    \\  await configurePage(cdp, sessionId);
    \\  if (cfg.card) {
    \\    await renderCard(cdp, sessionId);
    \\    process.exit(0);
    \\  }
    \\  reserveMedia();
    \\  await navigate(cdp, sessionId, cfg.url);
    \\  touchProgress();
    \\
    \\  const captured = [];
    \\  const cues = [];
    \\  let idx = 0;
    \\  let nextAutoT = 0;
    \\
    \\  for (const [stepIndex, step] of steps.entries()) {
    \\    touchProgress();
    \\    if (step.action === 'goto') {
    \\      await navigate(cdp, sessionId, step.url);
    \\    } else if (step.action === 'wait_for') {
    \\      await waitFor(cdp, sessionId, step, stepIndex);
    \\    } else if (step.action === 'wait_ms') {
    \\      await sleep(step.ms || 300);
    \\    } else if (step.action === 'click') {
    \\      const expr = `(() => {
    \\        const el = document.querySelector(${JSON.stringify(step.selector)});
    \\        if (!el) throw new Error('Selector not found: ' + ${JSON.stringify(step.selector)});
    \\        el.scrollIntoView({ block: 'center', inline: 'center' });
    \\        const r = el.getBoundingClientRect();
    \\        if (r.width > 0 && r.height > 0) return { x: r.left + r.width / 2, y: r.top + r.height / 2 };
    \\        el.click();
    \\        return null;
    \\      })()`;
    \\      const r = await cdp.send('Runtime.evaluate', { expression: expr, returnByValue: true, awaitPromise: true }, sessionId);
    \\      if (r.exceptionDetails) throw new Error(excMsg(r.exceptionDetails, 'click failed'));
    \\      const pt = r.result?.value;
    \\      if (pt && typeof pt.x === 'number' && typeof pt.y === 'number') {
    \\        await cdp.send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: pt.x, y: pt.y }, sessionId);
    \\        await cdp.send('Input.dispatchMouseEvent', { type: 'mousePressed', x: pt.x, y: pt.y, button: 'left', clickCount: 1 }, sessionId);
    \\        await cdp.send('Input.dispatchMouseEvent', { type: 'mouseReleased', x: pt.x, y: pt.y, button: 'left', clickCount: 1 }, sessionId);
    \\      }
    \\      await sleep(step.wait_ms ?? 250);
    \\    } else if (step.action === 'fill') {
    \\      const expr = `(() => {
    \\        const el = document.querySelector(${JSON.stringify(step.selector)});
    \\        if (!el) throw new Error('Selector not found: ' + ${JSON.stringify(step.selector)});
    \\        el.focus();
    \\        const proto = el.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
    \\        const setter = Object.getOwnPropertyDescriptor(proto, 'value')?.set;
    \\        if (setter) setter.call(el, ${JSON.stringify(step.value ?? '')});
    \\        else el.value = ${JSON.stringify(step.value ?? '')};
    \\        el.dispatchEvent(new Event('input', { bubbles: true }));
    \\        el.dispatchEvent(new Event('change', { bubbles: true }));
    \\        return true;
    \\      })()`;
    \\      const r = await cdp.send('Runtime.evaluate', { expression: expr }, sessionId);
    \\      if (r.exceptionDetails) throw new Error(excMsg(r.exceptionDetails, 'fill failed'));
    \\      await sleep(step.wait_ms ?? 150);
    \\    } else if (step.action === 'eval') {
    \\      const r = await cdp.send('Runtime.evaluate', { expression: step.js, awaitPromise: true }, sessionId);
    \\      if (r.exceptionDetails) throw new Error(excMsg(r.exceptionDetails, 'eval failed'));
    \\      await sleep(step.wait_ms ?? 150);
    \\    } else if (step.action === 'screenshot') {
    \\      await settlePaint(cdp, sessionId, true);
    \\      idx++;
    \\      const file = mediaName(step.file || `${String(idx).padStart(2, '0')}-${step.id || 'state'}.png`, step.id || `state_${idx}`);
    \\      const { framesRoot, outFile } = validateOutputFile(cfg.framesDir, file);
    \\      writeAtomicFile(framesRoot, outFile, await screenshot(cdp, sessionId, false));
    \\      const tSec = typeof step.t_sec === 'number' ? step.t_sec : nextAutoT;
    \\      captured.push({
    \\        id: step.id || `state_${idx}`,
    \\        label: step.label || step.id || `State ${idx}`,
    \\        rel_path: `frames/${file}`,
    \\        t_sec: tSec,
    \\        duration_sec: null,
    \\        is_clip: false,
    \\      });
    \\      nextAutoT = Math.max(nextAutoT, tSec + cfg.stateIntervalSec);
    \\    } else if (step.action === 'clip') {
    \\      idx++;
    \\      const tSec = cfg.retakeClip?.t_sec ?? (typeof step.t_sec === 'number' ? step.t_sec : nextAutoT);
    \\      const res = await recordClip(cdp, sessionId, step, idx, tSec);
    \\      captured.push(res.state);
    \\      for (const c of res.cues) cues.push(c);
    \\      nextAutoT = Math.max(nextAutoT, tSec + res.state.duration_sec);
    \\    } else {
    \\      throw new Error(`Unknown capture step action: ${JSON.stringify(step.action)}`);
    \\    }
    \\  }
    \\
    \\  // Keep every frame in the sidecar, but send only changes across stdout.
    \\  for (const state of captured) for (const subject of state.subjects ?? []) {
    \\    subject.frames = subject.frames.filter((f,i,a) => !i || f.visible !== a[i-1].visible ||
    \\      f.corner_radius_px !== a[i-1].corner_radius_px || String(f.bounds) !== String(a[i-1].bounds));
    \\  }
    \\  await new Promise(r => process.stdout.write(JSON.stringify({ ok: true, captured, cues }) + '\n', r));
    \\  cleanup();
    \\  process.exit(0);
    \\}
    \\
    \\main().catch((err) => {
    \\  process.stderr.write(`dolly capture error: ${err?.message || err}\n`);
    \\  cleanup();
    \\  process.exit(1);
    \\});
;

const CaptureOutput = struct {
    ok: bool,
    captured: []CapturedState,
    cues: []CapturedCue = &.{},
};

pub fn run(allocator: std.mem.Allocator, opts: CaptureOptions) !usize {
    return runCapture(allocator, opts, null);
}

fn runCapture(allocator: std.mem.Allocator, opts: CaptureOptions, summary: ?*RetakeSummary) !usize {
    const io = safe_fs.defaultIo();
    if (opts.url.len == 0) return error.MissingUrl;
    try safe_fs.ensureDirPath(opts.project_dir);
    var frames_handle = try safe_fs.ensureSubdirNoSymlink(opts.project_dir, &.{"frames"});
    frames_handle.close(io);
    const frames_dir = try std.Io.Dir.path.join(allocator, &.{ opts.project_dir, "frames" });
    defer allocator.free(frames_dir);

    // Inherit existing stage FPS & seed unless explicitly overridden on the CLI.
    var effective_fps: u32 = opts.fps orelse 60;
    var stage_seed: u32 = 1337;
    {
        const stage_path = try std.Io.Dir.path.join(allocator, &.{ opts.project_dir, "stage.json" });
        defer allocator.free(stage_path);
        if (stage_mod.loadFromFile(allocator, stage_path)) |loaded_val| {
            var loaded = loaded_val;
            defer loaded.deinit();
            if (opts.fps == null) effective_fps = loaded.stage().meta.fps;
            stage_seed = loaded.stage().meta.seed;
            if (opts.object_id) |id| {
                if (loaded.stage().findObjectIndex(id) == null) return error.UnknownCaptureObject;
            }
        } else |err| {
            if (err != error.FileNotFound) return err;
            if (opts.object_id != null) return error.UnknownCaptureObject;
        }
    }

    const cfg_json = try serializeConfigJsonWithStage(allocator, opts, frames_dir, effective_fps, stage_seed, summary != null);
    defer allocator.free(cfg_json);

    const stdout_bytes = try runDriver(allocator, cfg_json);
    defer allocator.free(stdout_bytes);
    var parsed = try std.json.parseFromSlice(CaptureOutput, allocator, std.mem.trim(u8, stdout_bytes, " \r\n\t"), .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    const captured = parsed.value.captured;
    if (captured.len == 0) return error.NoFramesCaptured;

    // Validate unique IDs and non-decreasing timestamps
    for (captured, 0..) |cap, i| {
        if (cap.t_sec < 0.0 or !std.math.isFinite(cap.t_sec)) return error.InvalidCaptureTimestamp;
        if (i > 0 and cap.t_sec < captured[i - 1].t_sec) return error.UnsortedCaptureStates;
        for (captured[0..i]) |prev| {
            if (std.mem.eql(u8, prev.id, cap.id)) return error.DuplicateCaptureStateId;
        }
    }

    if (opts.update_stage) try syncCapture(allocator, opts, captured, parsed.value.cues, summary);
    return captured.len;
}

fn runDriver(allocator: std.mem.Allocator, cfg_json: []const u8) ![]u8 {
    const io = safe_fs.defaultIo();
    var child = try std.process.spawn(io, .{
        .argv = &.{ "node", "--input-type=module", "-e", CDP_CAPTURE_MJS },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    var reaped = false;
    errdefer if (!reaped) {
        if (child.stdin) |in| {
            in.close(io);
            child.stdin = null;
        }
        if (child.stdout) |out| {
            out.close(io);
            child.stdout = null;
        }
        if (child.stderr) |err_f| {
            err_f.close(io);
            child.stderr = null;
        }
        child.kill(io);
    };

    if (child.stdin) |stdin_file| {
        try stdin_file.writeStreamingAll(io, cfg_json);
        stdin_file.close(io);
        child.stdin = null;
    }

    var mr_buf: std.Io.File.MultiReader.Buffer(2) = undefined;
    var mr: std.Io.File.MultiReader = undefined;
    mr.init(allocator, io, mr_buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer mr.deinit();

    while (mr.fill(64, .none)) |_| {
        if (mr.reader(0).bufferedLen() > 8 * 1024 * 1024 or mr.reader(1).bufferedLen() > 4 * 1024 * 1024) {
            return error.StreamTooLong;
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => return err,
    }
    try mr.checkAnyError();

    const stdout_bytes = try mr.toOwnedSlice(0);
    errdefer allocator.free(stdout_bytes);
    const stderr_bytes = try mr.toOwnedSlice(1);
    defer allocator.free(stderr_bytes);

    const term = try child.wait(io);
    reaped = true;
    if (term != .exited or term.exited != 0) {
        std.log.err("{s}", .{stderr_bytes});
        return error.CaptureFailed;
    }

    return stdout_bytes;
}

pub const CardOptions = struct {
    text: []const u8 = "",
    subtitle: ?[]const u8 = null,
    font: []const u8 = "sans",
    width: u32 = 1280,
    height: u32 = 720,
    scale: u32 = 4,
    color: []const u8 = "#FFFFFF",
    bg: []const u8 = "transparent",
    font_size: f64 = 96,
    out: []const u8 = "",
    into: ?[]const u8 = null,
    id: []const u8 = "card",
    at: f64 = 0,
    duration: f64 = 2,

    fn validate(o: CardOptions) !void {
        if (o.text.len == 0) return error.MissingCardText;
        if (!std.mem.endsWith(u8, o.out, ".png")) return error.InvalidCardOutput;
        if (o.scale != 3 and o.scale != 4) return error.InvalidScale;
        if (o.width == 0 or o.height == 0) return error.InvalidSize;
        if (!safe_fs.isSafePathSegment(o.id)) return error.InvalidObjectId;
        if (o.font_size <= 0 or !std.math.isFinite(o.font_size)) return error.InvalidFontSize;
        if (o.at < 0 or o.duration <= 0) return error.InvalidDuration;
        try stage_mod.validateDuration(o.at + o.duration);
    }
};

pub fn parseCardArgs(args: []const []const u8) !CardOptions {
    var o = CardOptions{};
    var i: usize = 0;
    while (i < args.len) : (i += 2) {
        const flag = args[i];
        if (i + 1 >= args.len or args[i + 1].len == 0) return error.MissingFlagValue;
        const v = args[i + 1];
        if (eq(flag, "--text")) {
            o.text = v;
        } else if (eq(flag, "--subtitle")) {
            o.subtitle = v;
        } else if (eq(flag, "--font")) {
            o.font = v;
        } else if (eq(flag, "--color")) {
            o.color = v;
        } else if (eq(flag, "--bg")) {
            o.bg = v;
        } else if (eq(flag, "--out")) {
            o.out = v;
        } else if (eq(flag, "--into")) {
            o.into = v;
        } else if (eq(flag, "--id")) {
            o.id = v;
        } else if (eq(flag, "--size")) {
            const size = stage_mod.parseStrictSize(v) orelse return error.InvalidSize;
            o.width = size[0];
            o.height = size[1];
        } else if (eq(flag, "--scale")) {
            o.scale = stage_mod.parseStrictUnsigned(u32, v) orelse return error.InvalidScale;
        } else if (eq(flag, "--font-size")) {
            o.font_size = stage_mod.parseStrictDecimal(v) orelse return error.InvalidFontSize;
        } else if (eq(flag, "--at")) {
            o.at = stage_mod.parseStrictDecimal(v) orelse return error.InvalidTimestamp;
        } else if (eq(flag, "--duration")) {
            o.duration = stage_mod.parseStrictDecimal(v) orelse return error.InvalidDuration;
        } else return error.UnknownFlag;
    }
    try o.validate();
    return o;
}

pub fn runCard(allocator: std.mem.Allocator, opts: CardOptions) !void {
    try opts.validate();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = std.Io.Dir.path;
    const cfg = try std.json.Stringify.valueAlloc(a, .{
        .card = opts,
        .width = opts.width,
        .height = opts.height,
        .scale = opts.scale,
        .framesDir = dir.dirname(opts.out) orelse ".",
        .file = dir.basename(opts.out),
        .transparent = true,
    }, .{});
    _ = try runDriver(a, cfg);
    const project = opts.into orelse return;
    const path = try dir.join(a, &.{ project, "stage.json" });
    var loaded: ?stage_mod.LoadedStage = stage_mod.loadFromFile(a, path) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (loaded) |*l| l.deinit();
    var stage = if (loaded) |*l| l.stage().* else stage_mod.makePreset(dir.basename(project), .macro_reveal);
    if (loaded == null) {
        try safe_fs.ensureDirPath(project);
        stage.states = &.{};
        stage.cues = &.{};
        stage.meta.duration_sec = opts.at + opts.duration;
    }
    const s = &stage;
    const rel = try std.fmt.allocPrint(a, "frames/card-{s}.png", .{opts.id});
    try mergeCard(a, s, opts, rel);
    const io = safe_fs.defaultIo();
    var frames = try safe_fs.ensureSubdirNoSymlink(project, &.{"frames"});
    frames.close(io);
    const dest = try dir.join(a, &.{ project, rel });
    if (!eq(opts.out, dest)) {
        const png = try std.Io.Dir.cwd().readFileAlloc(io, opts.out, a, .limited(256 * 1024 * 1024));
        try stage_mod.writeBytesAtomic(dest, png);
    }
    try stage_mod.saveAtomic(a, path, s);
}

/// The returned stage slices borrow the supplied arena, options and source.
pub fn mergeCard(a: std.mem.Allocator, s: *stage_mod.Stage, opts: CardOptions, rel: []const u8) !void {
    const fade = @min(0.25, opts.duration / 4);
    const end = opts.at + opts.duration;
    const keys = try a.dupe(stage_mod.ObjectKeyframe, &.{
        .{ .id = "in", .t_sec = opts.at, .pose = .{ .opacity = 0 } },
        .{ .id = "show", .t_sec = opts.at + fade, .pose = .{ .opacity = 1 } },
        .{ .id = "hold", .t_sec = end - fade, .pose = .{ .opacity = 1 } },
        .{ .id = "out", .t_sec = end, .pose = .{ .opacity = 0 } },
    });
    var objects: std.ArrayList(stage_mod.StageObject) = .empty;
    if (s.objects) |old| try objects.appendSlice(a, old) else if (s.states.len != 0) {
        try objects.append(a, .{ .id = if (eq(opts.id, "page")) "base" else "page", .states = s.states });
        s.states = &.{};
    }
    const card = stage_mod.StageObject{
        .id = opts.id,
        .label = opts.text,
        .space = "screen",
        .alpha_mode = "texture_alpha",
        .states = try a.dupe(stage_mod.UiState, &.{.{ .id = opts.id, .source = rel, .t_sec = opts.at }}),
        .surface = .{ .virtual_resolution = .{ opts.width, opts.height } },
        .keyframes = keys,
    };
    if (s.findObjectIndex(opts.id)) |i| {
        if (objects.items[i].effectiveSpace() != .screen) return error.DuplicateObjectId;
        objects.items[i] = card;
    } else try objects.append(a, card);
    s.objects = objects.items;
    s.meta.duration_sec = @max(s.meta.duration_sec, end);
    s.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V4);
    try s.validate();
}

pub const RetakeOptions = struct {
    object_id: ?[]const u8 = null,
    project_dir: []const u8 = ".",
    url: ?[]const u8 = null,
    storage_state: ?[]const u8 = null,
    clip_id: ?[]const u8 = null,
    use_gpu: ?bool = null,
    live_studio_probe: ?LiveStudioProbe = null,
};

pub fn parseRetakeArgs(args: []const []const u8) !RetakeOptions {
    var o = RetakeOptions{};
    var i: usize = 0;
    if (args.len > 0 and !std.mem.startsWith(u8, args[0], "--")) {
        o.project_dir = args[0];
        i += 1;
    }
    while (i < args.len) : (i += 1) {
        const flag = args[i];
        if (eq(flag, "--gpu")) {
            o.use_gpu = true;
            continue;
        }
        if (!eq(flag, "--url") and !eq(flag, "--storage-state") and !eq(flag, "--clip") and !eq(flag, "--object") and !eq(flag, "--dir")) return error.UnknownFlag;
        i += 1;
        if (i >= args.len or args[i].len == 0) return error.MissingFlagValue;
        if (eq(flag, "--url")) {
            o.url = args[i];
        } else if (eq(flag, "--storage-state")) {
            o.storage_state = args[i];
        } else if (eq(flag, "--object")) {
            o.object_id = args[i];
        } else if (eq(flag, "--dir")) {
            o.project_dir = args[i];
        } else o.clip_id = args[i];
    }
    return o;
}

pub const RetakeSummary = struct {
    captured: usize = 0,
    missing_selectors: []const []const u8 = &.{},

    pub fn deinit(self: *RetakeSummary, allocator: std.mem.Allocator) void {
        for (self.missing_selectors) |v| allocator.free(v);
        allocator.free(self.missing_selectors);
        self.* = .{};
    }
};

pub fn runRetake(allocator: std.mem.Allocator, opts: RetakeOptions) !RetakeSummary {
    const path = try std.Io.Dir.path.join(allocator, &.{ opts.project_dir, "stage.json" });
    defer allocator.free(path);
    var loaded = try stage_mod.loadFromFile(allocator, path);
    defer loaded.deinit();
    const o = try retakeOptions(loaded.stage(), opts);
    var result = RetakeSummary{};
    errdefer result.deinit(allocator);
    result.captured = try runCapture(allocator, o, &result);
    return result;
}

/// Resolve the selected state before the driver filters the script and renumbers its outputs.
/// Strings borrow the loaded stage and the caller's overrides.
pub fn retakeOptions(s: *const stage_mod.Stage, opts: RetakeOptions) !CaptureOptions {
    const c = s.capture orelse return error.NoCaptureMetadata;
    if (opts.object_id) |id| {
        if (s.findObjectIndex(id) == null) return error.UnknownCaptureObject;
    }
    var o = CaptureOptions{
        .project_dir = opts.project_dir,
        .url = opts.url orelse c.url,
        .object_id = opts.object_id,
        .script_path = c.script,
        .clip_id = opts.clip_id orelse c.clip_id,
        .storage_state = opts.storage_state,
        .width = c.width,
        .height = c.height,
        .scale = c.scale,
        .wait_ms = c.wait_ms orelse 800,
        .fps = c.fps,
        .cursor = c.cursor,
        .foley = c.foley,
        .clock = try CaptureClock.fromString(c.clock),
        .clip_codec = try CaptureClipCodec.fromString(c.clip_codec),
        .use_gpu = opts.use_gpu orelse c.use_gpu,
        .color_scheme = c.color_scheme,
        .locale = c.locale,
        .timezone = c.timezone,
        .transparent = c.transparent,
        .live_studio_probe = opts.live_studio_probe,
    };
    for (c.layers orelse &.{}) |layer| try o.addLayer(layer);
    if (o.clip_id) |id| {
        const objects = s.objects orelse &.{};
        owners: for (0..@max(1, objects.len)) |i| {
            const owner = if (objects.len == 0) null else objects[i].id;
            if (owner) |name| {
                if (opts.object_id) |target| {
                    if (!eq(name, target)) continue;
                } else for (c.layers orelse &.{}) |layer| {
                    if (eq(name, layer.id)) continue :owners;
                }
            }
            for (if (owner == null) s.states else objects[i].states) |st| {
                if (!eq(st.id, id)) continue;
                if (!video_source.isVideoPath(st.source)) return error.RetakeClipNotVideo;
                if (o.retake_clip != null) return error.AmbiguousRetakeTarget;
                o.object_id = owner;
                o.retake_clip = .{ .file = std.Io.Dir.path.basename(st.source), .t_sec = st.t_sec };
            }
        }
    }
    return o;
}

pub fn syncCapturedStatesIntoStage(
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    logical_w: u32,
    logical_h: u32,
    captured: []const CapturedState,
    keep_starter_frames: bool,
) !void {
    return syncCapturedStatesAndCuesIntoStageGuarded(
        allocator,
        project_dir,
        logical_w,
        logical_h,
        captured,
        &.{},
        null,
        false,
        .{ .keep = keep_starter_frames },
    );
}

pub fn syncCapturedStatesIntoStageGuarded(
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    logical_w: u32,
    logical_h: u32,
    captured: []const CapturedState,
    starter_guard: StarterFrameGuard,
) !void {
    return syncCapturedStatesAndCuesIntoStageGuarded(
        allocator,
        project_dir,
        logical_w,
        logical_h,
        captured,
        &.{},
        null,
        false,
        starter_guard,
    );
}

pub fn syncCapturedStatesAndCuesIntoStageGuarded(
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    logical_w: u32,
    logical_h: u32,
    captured: []const CapturedState,
    captured_cues: []const CapturedCue,
    explicit_fps: ?u32,
    scaffold_foley: bool,
    starter_guard: StarterFrameGuard,
) !void {
    return syncCapture(allocator, .{
        .url = "",
        .project_dir = project_dir,
        .width = logical_w,
        .height = logical_h,
        .fps = explicit_fps,
        .foley = scaffold_foley,
        .keep_starter_frames = starter_guard.keep,
        .live_studio_probe = starter_guard.live_studio_probe,
    }, captured, captured_cues, null);
}

/// Merge one completed driver result. No browser or file access to auth state is needed here.
pub fn syncCapture(allocator: std.mem.Allocator, opts: CaptureOptions, captured: []const CapturedState, captured_cues: []const CapturedCue, summary: ?*RetakeSummary) !void {
    if (captured.len == 0) return error.NoFramesCaptured;
    const project_dir = opts.project_dir;
    const starter_guard = StarterFrameGuard{ .keep = opts.keep_starter_frames, .live_studio_probe = opts.live_studio_probe };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stage_path = try std.Io.Dir.path.join(allocator, &.{ project_dir, "stage.json" });
    defer allocator.free(stage_path);

    // Only scaffold a fresh preset if stage.json does not exist; never silently wipe a broken stage.json!
    var loaded_opt: ?stage_mod.LoadedStage = stage_mod.loadFromFile(allocator, stage_path) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (loaded_opt) |*l| l.deinit();

    var s: stage_mod.Stage = if (loaded_opt) |*l|
        l.stage().*
    else
        stage_mod.makePreset(std.Io.Dir.path.basename(project_dir), .macro_reveal);

    if (opts.fps) |f| s.meta.fps = f;
    const target = if (opts.object_id) |id|
        s.findObjectIndex(id) orelse return error.UnknownCaptureObject
    else if (summary != null) retakeTarget(&s, captured) else 0;
    const prior = if (s.objects) |objects| objects[target].states else s.states;

    // Track whether the existing project only contained starter sample states so we can clean out
    // unused, unmodified starter sample PNGs after updating stage.json (never touching user art).
    var had_starter_studio = false;
    var had_starter_palette = false;
    var all_prior_were_starters = prior.len > 0;
    for (prior) |st| {
        if (std.mem.eql(u8, st.source, sample_assets.SAMPLE_STUDIO_REL)) {
            had_starter_studio = true;
        } else if (std.mem.eql(u8, st.source, sample_assets.SAMPLE_PALETTE_REL)) {
            had_starter_palette = true;
        } else {
            all_prior_were_starters = false;
        }
    }

    var new_states = try allocator.alloc(stage_mod.UiState, captured.len);
    defer allocator.free(new_states);
    var new_cues: std.ArrayList(stage_mod.Cue) = .empty;
    defer new_cues.deinit(allocator);

    for (s.cues) |existing| {
        // A filtered retake has no preceding output to regenerate its state-cut cue.
        if (replacedCue(existing, captured) and !(opts.retake_clip != null and eq(existing.kind, "state_cut"))) continue;
        if (all_prior_were_starters and target == 0) {
            if (eq(existing.id, "palette_open") and eq(existing.kind, "state_cut")) continue;
            if (eq(existing.id, "palette_tick") and eq(existing.kind, "audio_beat")) continue;
            // Legacy recipe-less sync of a sample-only root clears orphan interactions.
            // A real capture always has a URL and only replaces the selected clip IDs.
            if (opts.url.len == 0 and s.objects == null and std.mem.startsWith(u8, existing.id, "ix.")) continue;
        }
        try new_cues.append(allocator, existing);
    }

    var max_state_t: f64 = 0.0;
    var max_clip_end: f64 = 0.0;
    var has_any_clip = false;
    for (captured, 0..) |cap, i| {
        max_state_t = @max(max_state_t, cap.t_sec);
        if (cap.duration_sec) |dur| {
            has_any_clip = true;
            max_clip_end = @max(max_clip_end, cap.t_sec + dur);
        }
        new_states[i] = .{
            .id = cap.id,
            .label = cap.label,
            .t_sec = cap.t_sec,
            .source = cap.rel_path,
            .transition = if (i == 0 or cap.is_clip)
                .{ .type = "cut", .duration_sec = 0.0 }
            else
                .{ .type = "crossfade", .duration_sec = 0.16 },
        };
        if (i > 0) {
            try new_cues.append(allocator, .{
                .id = cap.id,
                .t_sec = cap.t_sec,
                .kind = "state_cut",
                .expect = .{
                    .state_id = cap.id,
                    .luma_delta_min = 0.012,
                    .tol_ms = 34.0,
                },
            });
        }
    }

    // Append exact frame-grid interaction cues from captured clips
    var has_keys = false;
    var has_clicks = false;
    var has_presses = false;
    for (captured_cues) |cc| {
        if (!std.math.isFinite(cc.t_sec) or cc.t_sec < 0.0) continue;
        if (std.mem.eql(u8, cc.action_kind, "key")) has_keys = true;
        if (std.mem.eql(u8, cc.action_kind, "click")) has_clicks = true;
        if (std.mem.eql(u8, cc.action_kind, "press")) has_presses = true;
        try new_cues.append(allocator, .{
            .id = cc.id,
            .label = cc.label,
            .t_sec = cc.t_sec,
            .kind = "marker",
        });
    }

    if (has_any_clip) {
        const target_end = @max(max_clip_end, max_state_t + 1.0);
        if (loaded_opt == null or target_end > s.meta.duration_sec) {
            s.meta.duration_sec = @max(0.25, target_end);
        }
    } else if (max_state_t + 1.0 > s.meta.duration_sec) {
        s.meta.duration_sec = max_state_t + 2.0;
    }

    // Optional `--foley`: scaffold grouped tactile UI foley stems wired to emitted `ix.*` cues
    if (opts.foley and (has_keys or has_clicks or has_presses)) {
        const fa = a;
        if (std.mem.eql(u8, s.schema_version, stage_mod.SCHEMA_VERSION)) {
            s.schema_version = stage_mod.SCHEMA_VERSION_V2;
        }
        var stems_list: std.ArrayList(stage_mod.AudioStem) = .empty;
        var had_existing_non_foley = false;
        if (s.audio) |aud| {
            if (aud.stems) |existing_stems| {
                for (existing_stems) |es| {
                    if (!eq(es.id, "ui_keys") and !eq(es.id, "ui_taps") and !eq(es.id, "ui_confirm")) had_existing_non_foley = true;
                    try stems_list.append(fa, es);
                }
            }
        }
        // Build glob patterns per clip that emitted keys/clicks/presses
        var key_pats: std.ArrayList([]const u8) = .empty;
        var click_pats: std.ArrayList([]const u8) = .empty;
        var press_pats: std.ArrayList([]const u8) = .empty;
        for (captured) |cap| {
            if (!cap.is_clip) continue;
            if (has_keys) try key_pats.append(fa, try std.fmt.allocPrint(fa, "cue:ix.{s}.key.*", .{cap.id}));
            if (has_clicks) try click_pats.append(fa, try std.fmt.allocPrint(fa, "cue:ix.{s}.click.*", .{cap.id}));
            if (has_presses) try press_pats.append(fa, try std.fmt.allocPrint(fa, "cue:ix.{s}.press.*", .{cap.id}));
        }
        if (key_pats.items.len > 0) {
            try appendFoley(fa, &stems_list, .{
                .id = "ui_keys",
                .label = "UI Keys",
                .color = "#C8D0DC",
                .source = .{ .hit = .{
                    .at = key_pats.items,
                    .voice = "key",
                    .decay_ms = 20.0,
                    .pitch_hz = 460.0,
                    .pitch_end_hz = 390.0,
                    .variation = .{ .pitch_cents = 55.0, .gain_db = 1.4, .pan = 0.08, .decay_pct = 10.0 },
                } },
                .highpass_hz = 160.0,
                .gain_db = -7.0,
                .send = 0.14,
            });
        }
        if (click_pats.items.len > 0) {
            try appendFoley(fa, &stems_list, .{
                .id = "ui_taps",
                .label = "UI Taps",
                .color = "#E07A3D",
                .source = .{ .hit = .{
                    .at = click_pats.items,
                    .voice = "tap",
                    .decay_ms = 24.0,
                    .pitch_hz = 920.0,
                    .pitch_end_hz = 280.0,
                    .variation = .{ .pitch_cents = 30.0, .gain_db = 0.8, .pan = 0.05, .decay_pct = 8.0 },
                } },
                .highpass_hz = 120.0,
                .gain_db = -5.5,
                .send = 0.18,
            });
        }
        if (press_pats.items.len > 0) {
            try appendFoley(fa, &stems_list, .{
                .id = "ui_confirm",
                .label = "UI Confirm",
                .color = "#7EA396",
                .source = .{ .hit = .{
                    .at = press_pats.items,
                    .voice = "chime",
                    .decay_ms = 110.0,
                    .pitch_hz = 880.0,
                    .pitch_end_hz = 880.0,
                    .variation = .{ .pitch_cents = 15.0, .gain_db = 0.5, .pan = 0.04, .decay_pct = 5.0 },
                } },
                .highpass_hz = 220.0,
                .gain_db = -9.0,
                .send = 0.30,
            });
        }

        const existing_master = if (s.audio) |audio_spec| audio_spec.master else null;
        const existing_reverb = if (s.audio) |audio_spec| audio_spec.reverb else null;
        // Sparse UI clicks/keys alone cannot reach -16 LUFS without slamming the limiter, so
        // scaffold foley-only stages with `normalize = false` until a bed/score stem is added.
        var audio = s.audio orelse stage_mod.AudioSpec{};
        audio.master = existing_master orelse stage_mod.AudioMaster{
            .normalize = had_existing_non_foley,
            .target_lufs = -16.0,
            .ceiling_dbtp = -1.5,
            .highpass_hz = 22.0,
            .fade_out_sec = 0.12,
        };
        audio.reverb = existing_reverb orelse stage_mod.AudioReverb{
            .ir = .{ .noise = .{ .rt60_sec = 1.4, .predelay_ms = 8.0, .damping_hz = 4200.0 } },
            .return_db = -10.0,
        };
        audio.stems = stems_list.items;
        s.audio = audio;

        // Add isolated audio_beat verification cues (>= 200 ms from any neighboring audible interaction cue)
        // for representative click/press accents so `dolly render` automatically verifies foley sync.
        for (captured_cues, 0..) |cc, ci| {
            if (!std.mem.eql(u8, cc.action_kind, "click") and !std.mem.eql(u8, cc.action_kind, "press")) continue;
            if (cc.t_sec < 0.15 or cc.t_sec > s.meta.duration_sec - 0.15) continue;
            var isolated = true;
            for (captured_cues, 0..) |other, oi| {
                if (oi == ci) continue;
                const other_audible = std.mem.eql(u8, other.action_kind, "click") or
                    std.mem.eql(u8, other.action_kind, "press") or
                    std.mem.eql(u8, other.action_kind, "key");
                if (!other_audible) continue;
                if (@abs(other.t_sec - cc.t_sec) < 0.20) {
                    isolated = false;
                    break;
                }
            }
            if (!isolated) continue;
            const beat_id = try std.fmt.allocPrint(fa, "ix_beat.{s}.{d}", .{ cc.clip_id, ci + 1 });
            try new_cues.append(allocator, .{
                .id = beat_id,
                .label = cc.label,
                .t_sec = cc.t_sec,
                .kind = "audio_beat",
                .expect = .{
                    .stem_id = if (std.mem.eql(u8, cc.action_kind, "press")) "ui_confirm" else "ui_taps",
                    .tol_ms = 34.0,
                },
            });
        }
    }

    std.mem.sort(stage_mod.Cue, new_cues.items, {}, struct {
        fn lessThan(_: void, lhs: stage_mod.Cue, rhs: stage_mod.Cue) bool {
            return lhs.t_sec < rhs.t_sec;
        }
    }.lessThan);

    s.cues = new_cues.items;
    const states = try mergeStates(a, if (all_prior_were_starters) &.{} else prior, new_states);
    try applyMedia(a, &s, target, states, opts, captured);
    if (summary) |result| {
        const previous = if (loaded_opt) |*l| l.stage().anchors orelse &.{} else &.{};
        result.missing_selectors = try missingSelectors(allocator, previous, captured);
        result.captured = captured.len;
    }
    try stage_mod.saveAtomic(allocator, stage_path, &s);

    // Clean out unused starter sample frames ONLY when replacing starter sample states, ONLY when
    // the PNG pixels on disk are bit-for-bit identical to Dolly's generated sample frames, and
    // never while a live Studio could undo back to a stage that references them (re-checked here,
    // after the capture, not when it started).
    if (all_prior_were_starters and !starter_guard.shouldKeep(allocator, project_dir)) {
        if (had_starter_studio and !usesSource(&s, sample_assets.SAMPLE_STUDIO_REL)) {
            _ = sample_assets.removeIfUnmodifiedSampleFrame(allocator, project_dir, sample_assets.SAMPLE_STUDIO_FILE) catch {};
        }
        if (had_starter_palette and !usesSource(&s, sample_assets.SAMPLE_PALETTE_REL)) {
            _ = sample_assets.removeIfUnmodifiedSampleFrame(allocator, project_dir, sample_assets.SAMPLE_PALETTE_FILE) catch {};
        }
    }
}

fn appendFoley(a: std.mem.Allocator, stems: *std.ArrayList(stage_mod.AudioStem), next: stage_mod.AudioStem) !void {
    for (stems.items) |*stem| {
        if (!eq(stem.id, next.id)) continue;
        if (stem.source != .hit) return;
        var at: std.ArrayList([]const u8) = .empty;
        try at.appendSlice(a, stem.source.hit.at);
        for (next.source.hit.at) |pattern| {
            for (at.items) |old| {
                if (eq(pattern, old)) break;
            } else try at.append(a, pattern);
        }
        stem.source.hit.at = at.items;
        return;
    }
    try stems.append(a, next);
}

fn usesSource(s: *const stage_mod.Stage, source: []const u8) bool {
    for (s.states) |st| if (eq(st.source, source)) return true;
    for (s.objects orelse &.{}) |obj| {
        for (obj.states) |st| if (eq(st.source, source)) return true;
    }
    return false;
}

fn replacedCue(cue: stage_mod.Cue, captured: []const CapturedState) bool {
    for (captured) |cap| {
        if (eq(cue.kind, "state_cut") and eq(cue.id, cap.id) and cue.expect != null and eq(cue.expect.?.state_id orelse "", cap.id)) return true;
        if (!cap.is_clip) continue;
        for ([_][]const u8{ "ix.", "ix_beat." }) |prefix| {
            if (!std.mem.startsWith(u8, cue.id, prefix)) continue;
            const rest = cue.id[prefix.len..];
            if (rest.len > cap.id.len and rest[cap.id.len] == '.' and eq(rest[0..cap.id.len], cap.id)) return true;
        }
    }
    return false;
}

fn mergeStates(a: std.mem.Allocator, prior: []const stage_mod.UiState, fresh: []const stage_mod.UiState) ![]const stage_mod.UiState {
    var states: std.ArrayList(stage_mod.UiState) = .empty;
    for (prior) |old| {
        for (fresh) |new| {
            if (eq(old.id, new.id)) break;
        } else try states.append(a, old);
    }
    try states.appendSlice(a, fresh);
    std.mem.sort(stage_mod.UiState, states.items, {}, struct {
        fn less(_: void, x: stage_mod.UiState, y: stage_mod.UiState) bool {
            return x.t_sec < y.t_sec;
        }
    }.less);
    return states.items;
}

// The v0.4 recipe has no target field. On retake match the previously captured
// media first (an extracted crop uses a different file from its clean plate).
fn retakeTarget(s: *const stage_mod.Stage, captured: []const CapturedState) usize {
    for (s.objects orelse &.{}, 0..) |obj, i| {
        for (obj.states) |st| {
            for (captured) |cap| if (eq(st.id, cap.id) and eq(st.source, cap.rel_path)) return i;
        }
    }
    return 0;
}

fn missingSelectors(allocator: std.mem.Allocator, old: []const stage_mod.StageAnchor, captured: []const CapturedState) ![]const []const u8 {
    var selectors: std.array_hash_map.String(bool) = .empty;
    defer selectors.deinit(allocator);
    for (old) |anchor| if (anchor.selector) |selector| {
        try selectors.put(allocator, selector, false);
    };
    for (captured) |cap| for (cap.subjects) |subj| {
        const entry = try selectors.getOrPutValue(allocator, subj.selector, false);
        if (subj.representative() != null) entry.value_ptr.* = true;
    };
    var missing: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (missing.items) |v| allocator.free(v);
        missing.deinit(allocator);
    }
    for (selectors.keys(), selectors.values()) |selector, visible| {
        if (visible) continue;
        try missing.ensureUnusedCapacity(allocator, 1);
        missing.appendAssumeCapacity(try allocator.dupe(u8, selector));
    }
    return missing.toOwnedSlice(allocator);
}

fn recipeUrl(url: []const u8) ?[]const u8 {
    const sep = std.mem.findScalar(u8, url, ':') orelse return url;
    const rest = std.mem.trimStart(u8, url[sep + 1 ..], "/\\");
    const end = std.mem.findAny(u8, rest, "/\\?#") orelse rest.len;
    if (std.mem.findScalar(u8, rest[0..end], '@') != null) {
        std.log.warn("capture recipe omitted because the URL includes credentials. Run capture with a clean URL before using retake --url.", .{});
        return null;
    }
    if (std.mem.findAny(u8, url, "?#")) |cut| {
        std.log.warn("omitted the query or fragment from the capture recipe. Retake may need --url.", .{});
        return url[0..cut];
    }
    return url;
}

fn applyMedia(a: std.mem.Allocator, s: *stage_mod.Stage, target: usize, states: []const stage_mod.UiState, opts: CaptureOptions, captured: []const CapturedState) !void {
    var layers: std.ArrayList(Layer) = .empty;
    for (captured) |cap| for (cap.subjects) |subj| {
        if (eq(subj.mode, "anchor")) continue;
        for (layers.items) |layer| {
            if (eq(layer.id, subj.id)) break;
        } else try layers.append(a, .{ .id = subj.id, .selector = subj.selector, .mode = subj.mode, .z_lift_m = subj.z_lift_m });
    };
    var objects: std.ArrayList(stage_mod.StageObject) = .empty;
    const size = [2]u32{ opts.width, opts.height };
    if (s.objects) |old| {
        try objects.appendSlice(a, old);
        const obj = &objects.items[target];
        obj.states = states;
        var surface = obj.surface orelse stage_mod.ObjectSurfaceOverrides{};
        surface.virtual_resolution = size;
        obj.surface = surface;
        if (opts.transparent) obj.alpha_mode = "texture_alpha";
    } else {
        s.surface.virtual_resolution = size;
        if (opts.transparent) s.surface.alpha_mode = "texture_alpha";
        if (layers.items.len == 0) {
            s.states = states;
        } else {
            s.states = &.{};
            var page_id: []const u8 = "page";
            var suffix: usize = 0;
            while (true) {
                for (layers.items) |layer| {
                    if (eq(layer.id, page_id)) break;
                } else break;
                suffix += 1;
                page_id = try std.fmt.allocPrint(a, "page_{d}", .{suffix});
            }
            try objects.append(a, .{ .id = page_id, .states = states });
        }
    }
    if (layers.items.len > 0) {
        // Coplanar geometry z-fights in the depth prepass at oblique angles.
        // Recess just the clean plate by 0.2 mm. The measured layer centres
        // stay at z=0 before lift. Never accumulate offsets on a retake.
        const plate = &objects.items[target];
        if (plate.effectiveSpace() == .world and plate.keyframes.len == 0 and plate.pose.position[2] == 0)
            plate.pose.position[2] = -0.0002;
    }
    const base_id = if (objects.items.len > 0) objects.items[target].id else null;
    for (layers.items) |layer| {
        if (eq(layer.id, base_id.?)) return error.DuplicateObjectId;
        const idx = s.findObjectIndex(layer.id);
        const existing = if (idx) |i| objects.items[i] else null;
        if (existing) |obj| {
            // A newly requested layer cannot silently take over an authored panel.
            for (obj.keyframes) |key| {
                if (std.mem.startsWith(u8, key.id, "live.")) break;
            } else return error.DuplicateObjectId;
        }
        const obj = try buildLayer(a, layer, captured, states, existing, objects.items[target].effectivePlaneWidth(s.stage), size);
        if (idx) |i| objects.items[i] = obj else try objects.append(a, obj);
    }
    if (objects.items.len > 0) s.objects = objects.items;
    if (opts.url.len == 0) return;
    s.promoteSchemaVersion(stage_mod.SCHEMA_VERSION_V4);
    // The stage recipe has no field for CLI masks. Never save a retake
    // that could silently recapture without them. Script masks replay by path.
    const url = recipeUrl(opts.url);
    const recipe = if (opts.retake_clip != null) s.capture else null;
    s.capture = if (opts.mask_count != 0 or url == null) null else .{
        .url = url.?,
        .script = opts.script_path,
        .clip_id = if (recipe) |c| c.clip_id else opts.clip_id,
        .width = opts.width,
        .height = opts.height,
        .scale = opts.scale,
        .wait_ms = opts.wait_ms,
        .fps = opts.fps orelse s.meta.fps,
        .cursor = opts.cursor,
        .foley = opts.foley,
        .clock = opts.clock.toString(),
        .clip_codec = opts.clip_codec.toString(),
        .use_gpu = opts.use_gpu,
        .color_scheme = opts.color_scheme,
        .locale = opts.locale,
        .timezone = opts.timezone,
        .transparent = opts.transparent,
        .layers = if (recipe) |c| c.layers else if (layers.items.len > 0) layers.items else null,
    };
    var anchors: std.ArrayList(stage_mod.StageAnchor) = .empty;
    for (captured) |cap| for (cap.subjects) |subj| {
        const frame = subj.representative() orelse continue;
        for (anchors.items) |an| {
            if (eq(an.id, subj.id)) break;
        } else try anchors.append(a, .{ .id = subj.id, .selector = subj.selector, .object_id = if (eq(subj.mode, "anchor")) base_id else subj.id, .uv_bounds = frame.bounds.?, .t_sec = frame.t_sec });
    };
    for (s.anchors orelse &.{}) |old| {
        for (anchors.items) |*an| {
            if (!eq(an.id, old.id)) continue;
            // The first visible sample can belong to an earlier clip.
            if (opts.retake_clip) |clip| {
                if ((old.t_sec orelse clip.t_sec) < clip.t_sec) an.* = old;
            }
            break;
        } else try anchors.append(a, old);
    }
    if (anchors.items.len > 0) s.anchors = anchors.items;
}

fn layerPosition(bounds: [4]f32, width: f32, height: f32, z: f32) [3]f32 {
    return .{ ((bounds[0] + bounds[2]) * 0.5 - 0.5) * width, (0.5 - (bounds[1] + bounds[3]) * 0.5) * height, z };
}

// A layer has one physical width. Pad smaller crops in page UVs, shifting the
// window at a page edge so its full span and pixel scale stay unchanged.
fn paddedCrop(bounds: [4]f32, span: [2]f32) [4]f32 {
    var rect = bounds;
    for (span, 0..) |size, i| {
        if (size <= bounds[i + 2] - bounds[i]) continue;
        rect[i] = std.math.clamp((bounds[i] + bounds[i + 2] - size) * 0.5, 0, 1 - size);
        rect[i + 2] = rect[i] + size;
    }
    return rect;
}

fn buildLayer(a: std.mem.Allocator, layer: Layer, captured: []const CapturedState, base_states: []const stage_mod.UiState, existing: ?stage_mod.StageObject, width: f32, size: [2]u32) !stage_mod.StageObject {
    var obj = existing orelse stage_mod.StageObject{ .id = layer.id };
    if (existing != null and obj.effectiveSpace() == .screen) return error.DuplicateObjectId;
    var keys: std.ArrayList(stage_mod.ObjectKeyframe) = .empty;
    for (obj.keyframes) |key| {
        for (captured) |cap| {
            if (std.mem.startsWith(u8, key.id, "live.") and std.mem.startsWith(u8, key.id[5..], cap.id) and key.id.len > 5 + cap.id.len and key.id[5 + cap.id.len] == '.') break;
        } else try keys.append(a, key);
    }
    const w: f32 = @floatFromInt(size[0]);
    const h: f32 = @floatFromInt(size[1]);
    const height = width * h / w;
    var reference: ?SubjectFrame = null;
    var padded = false;
    var span: [2]f32 = .{ 0, 0 };
    for (captured) |cap| for (cap.subjects) |subj| {
        if (!eq(subj.id, layer.id)) continue;
        if (reference == null) {
            reference = subj.representative();
            padded = subj.pad_px > 0;
        }
        for (subj.frames) |f| {
            if (!f.visible) continue;
            const b = f.bounds orelse continue;
            for (&span, 0..) |*v, i| v.* = @max(v.*, b[i + 2] - b[i]);
        }
    };
    // Other clips may still use this layer after a single-clip retake.
    for (keys.items) |key| {
        if (!std.mem.startsWith(u8, key.id, "live.")) continue;
        const b = key.pose.uv_rect orelse continue;
        for (&span, 0..) |*v, i| v.* = @max(v.*, b[i + 2] - b[i]);
    }
    for (keys.items) |*key| {
        if (!std.mem.startsWith(u8, key.id, "live.")) continue;
        const b = key.pose.uv_rect orelse continue;
        const uv = paddedCrop(b, span);
        if (std.meta.eql(b, uv)) continue;
        key.pose.uv_rect = uv;
        key.pose.position = layerPosition(uv, width, height, key.pose.position[2]);
    }
    const earlier = keys.items.len > 0 and keys.items[0].t_sec < captured[0].t_sec;
    const bounds = if (!earlier and reference != null) reference.?.bounds.? else obj.uv_rect orelse stage_mod.FULL_UV_RECT;
    const rect = paddedCrop(bounds, span);
    obj.uv_rect = rect;
    if (!earlier) obj.opacity = 0;
    obj.pose.position = layerPosition(rect, width, height, 0);
    obj.plane_width_m = width * (rect[2] - rect[0]);
    obj.bezel_mm = 0;
    const rgba = eq(layer.mode orelse "crop", "rgba");
    obj.alpha_mode = if (rgba) "texture_alpha" else "opaque";
    if (!earlier) obj.corner_radius_px = if (rgba or padded or reference == null) 0 else reference.?.corner_radius_px;
    var surface = obj.surface orelse stage_mod.ObjectSurfaceOverrides{};
    surface.virtual_resolution = .{ @intFromFloat(@max(1, @round(w * (rect[2] - rect[0])))), @intFromFloat(@max(1, @round(h * (rect[3] - rect[1])))) };
    obj.surface = surface;
    for (captured) |cap| for (cap.subjects) |subj| {
        if (!eq(subj.id, layer.id)) continue;
        obj.states = try mergeStates(a, obj.states, &.{.{ .id = cap.id, .source = subj.rel_path orelse return error.MissingLayerMedia, .t_sec = cap.t_sec }});
        const prefix = try std.fmt.allocPrint(a, "live.{s}.", .{cap.id});
        if (cap.t_sec > 0) try keys.append(a, .{ .id = try std.mem.concat(a, u8, &.{ prefix, "pre" }), .t_sec = cap.t_sec, .pose = .{ .opacity = 0 }, .easing = "hold" });
        var next_cut = std.math.inf(f64);
        for (base_states) |state| {
            if (state.t_sec > cap.t_sec) {
                next_cut = state.t_sec;
                break;
            }
        }
        // Start flush. Track the source in discrete frame steps, allowing only
        // the optional Z lift to interpolate during unchanged spans.
        const first = subj.representative();
        const lift_start = if (first) |f| f.t_sec else cap.t_sec;
        const lift_end = lift_start + 0.25;
        for (subj.frames, 0..) |f, fi| {
            const uv = paddedCrop(f.bounds orelse rect, span);
            const progress: f32 = @floatCast(std.math.clamp((f.t_sec - lift_start) / 0.25, 0, 1));
            const pose = stage_mod.ObjectPose{ .position = layerPosition(uv, width, height, layer.z_lift_m * progress), .opacity = if (f.visible) 1 else 0, .uv_rect = uv };
            if (f.t_sec == 0) obj.opacity = pose.opacity;
            try keys.append(a, .{
                .id = try std.fmt.allocPrint(a, "{s}{d}", .{ prefix, f.frame }),
                .t_sec = f.t_sec,
                .easing = "hold",
                .pose = pose,
            });
            const next_t = if (fi + 1 < subj.frames.len) subj.frames[fi + 1].t_sec else std.math.inf(f64);
            if (layer.z_lift_m != 0 and f.visible and f.t_sec < lift_end and @min(next_cut, next_t) > lift_end) {
                var lifted = pose;
                lifted.position[2] = layer.z_lift_m;
                try keys.append(a, .{ .id = try std.mem.concat(a, u8, &.{ prefix, "lift" }), .t_sec = lift_end, .easing = "linear", .pose = lifted });
            }
        }
        // The page holds its final video frame up to the next state cut. Keep
        // single-frame layers visible for that same interval.
        if (std.math.isFinite(next_cut)) try keys.append(a, .{
            .id = try std.mem.concat(a, u8, &.{ prefix, "end" }),
            .t_sec = next_cut,
            .pose = .{ .opacity = 0 },
            .easing = "hold",
        });
    };
    std.mem.sort(stage_mod.ObjectKeyframe, keys.items, {}, struct {
        fn less(_: void, x: stage_mod.ObjectKeyframe, y: stage_mod.ObjectKeyframe) bool {
            return x.t_sec < y.t_sec;
        }
    }.less);
    obj.keyframes = keys.items;
    return obj;
}
