const std = @import("std");
const stage_mod = @import("../project/stage.zig");
const safe_fs = @import("../project/safe_fs.zig");
const sample_assets = @import("../project/sample_assets.zig");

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

pub const CaptureOptions = struct {
    url: []const u8,
    project_dir: []const u8 = ".",
    width: u32 = 1280,
    height: u32 = 720,
    scale: u32 = 3, // 1280x720 @3x -> 3840x2160 crisp 4K; @4x -> 5120x2880
    wait_ms: u32 = 800,
    script_path: ?[]const u8 = null,
    /// Optional CLI shorthand to record top-level script steps as one interactive clip state with this ID.
    clip_id: ?[]const u8 = null,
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

pub fn parseCliArgs(args: []const []const u8) !CaptureOptions {
    if (args.len < 1) return error.MissingUrl;
    var opts = CaptureOptions{
        .url = args[0],
    };

    const value_flags = [_][]const u8{
        "--dir", "--out", "--scale", "--wait-ms", "--script", "--size", "--clip", "--fps", "--clock", "--clip-codec",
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
    return serializeConfigJsonWithStage(allocator, opts, frames_dir, opts.fps orelse 60, 1337);
}

fn serializeConfigJsonWithStage(
    allocator: std.mem.Allocator,
    opts: CaptureOptions,
    frames_dir: []const u8,
    effective_fps: u32,
    stage_seed: u32,
) ![]u8 {
    const cfg = .{
        .url = opts.url,
        .framesDir = frames_dir,
        .width = opts.width,
        .height = opts.height,
        .scale = opts.scale,
        .waitMs = opts.wait_ms,
        .scriptPath = opts.script_path,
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

pub const CapturedState = struct {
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
/// Piped directly into `node --input-type=module -` (no temp driver file collision).
/// Drives local `chromium` / `google-chrome-stable` with isolated `--user-data-dir`,
/// `Emulation.setDeviceMetricsOverride` (@3x/@4x HiDPI), `--force-color-profile=srgb`,
/// `--disable-lcd-text`, optional page-side deterministic virtual clock + WAAPI seeking,
/// top-layer SVG cursor overlay, lossless all-intra PNG-in-MOV (or `libx264rgb`) clip capture,
/// exact frame-grid interaction cues + UV event manifests, and progress-watchdog cleanup.
const CDP_CAPTURE_MJS =
    \\import { spawn } from 'node:child_process';
    \\import { createHash, randomBytes } from 'node:crypto';
    \\import { mkdtempSync, rmSync, readFileSync, mkdirSync, lstatSync, openSync, writeSync, closeSync, renameSync, unlinkSync } from 'node:fs';
    \\import { homedir, tmpdir } from 'node:os';
    \\import { join, resolve, sep } from 'node:path';
    \\
    \\const cfg = JSON.parse(process.argv[2]);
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
    \\let activeFfmpeg = null;
    \\let cleaned = false;
    \\let lastProgressMs = Date.now();
    \\
    \\function touchProgress() { lastProgressMs = Date.now(); }
    \\
    \\function cleanup() {
    \\  if (cleaned) return;
    \\  cleaned = true;
    \\  try { activeFfmpeg?.kill('SIGKILL'); } catch {}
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
    \\  };
    \\  window.__dollyNative = native;
    \\  let active = false;
    \\  let nowMs = 0;
    \\  let basePerf = 0;
    \\  let baseDate = 0;
    \\  let nextId = 1;
    \\  const timers = new Map();
    \\  const rafs = new Map();
    \\  const animStarts = new WeakMap();
    \\
    \\  const OrigDate = native.Date;
    \\  class VirtualDate extends OrigDate {
    \\    constructor(...args) {
    \\      if (args.length === 0 && active) super(baseDate + nowMs);
    \\      else super(...args);
    \\    }
    \\    static now() { return active ? Math.floor(baseDate + nowMs) : OrigDate.now(); }
    \\  }
    \\  Object.defineProperty(VirtualDate, 'parse', { value: OrigDate.parse });
    \\  Object.defineProperty(VirtualDate, 'UTC', { value: OrigDate.UTC });
    \\  window.Date = VirtualDate;
    \\
    \\  const origPerfNow = native.perfNow;
    \\  performance.now = () => active ? (basePerf + nowMs) : origPerfNow();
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
    \\      basePerf = origPerfNow();
    \\      baseDate = OrigDate.now();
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
    \\      active = false;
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
    \\      waitEvent(method, timeoutMs = 15000) {
    \\        return new Promise((res, rej) => {
    \\          const t = setTimeout(() => rej(new Error(`Event timeout: ${method}`)), timeoutMs);
    \\          const arr = listeners.get(method) || [];
    \\          arr.push((p) => { clearTimeout(t); res(p); });
    \\          listeners.set(method, arr);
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
    \\        const arr = listeners.get(m.method);
    \\        listeners.delete(m.method);
    \\        for (const fn of arr) fn(m.params);
    \\      }
    \\    });
    \\  });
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
    \\  activeFfmpeg = ff;
    \\  let errBuf = '';
    \\  ff.stderr.on('data', (c) => { errBuf += c.toString(); });
    \\  const done = new Promise((res, rej) => {
    \\    ff.on('error', rej);
    \\    ff.on('close', (code) => {
    \\      if (activeFfmpeg === ff) activeFfmpeg = null;
    \\      if (code === 0) res();
    \\      else rej(new Error(`ffmpeg clip mux failed (exit ${code}): ${errBuf}`));
    \\    });
    \\  });
    \\  return { ff, done };
    \\}
    \\
    \\async function writePipeChunk(stream, buf) {
    \\  if (!stream.write(buf)) {
    \\    await new Promise((res, rej) => {
    \\      stream.once('drain', res);
    \\      stream.once('error', rej);
    \\    });
    \\  }
    \\}
    \\
    \\async function recordClip(cdp, sessionId, clipStep, clipStateIdx, stateStartSec) {
    \\  const clipId = sanitizeIdSegment(clipStep.id || `clip_${clipStateIdx}`);
    \\  const fps = Number(clipStep.fps || cfg.fps || 60);
    \\  if (![24, 30, 60].includes(fps)) throw new Error(`Unsupported clip fps: ${fps}`);
    \\  const codec = clipStep.codec || cfg.clipCodec || 'png';
    \\  const ext = codec === 'libx264rgb' ? 'mp4' : 'mov';
    \\  const file = clipStep.file || `${String(clipStateIdx).padStart(2, '0')}-${clipId}.${ext}`;
    \\  const { framesRoot, outFile } = validateOutputFile(cfg.framesDir, file);
    \\  const eventsFile = file.replace(/\.[^.]+$/, '') + '.events.json';
    \\  const { outFile: outEventsFile } = validateOutputFile(cfg.framesDir, eventsFile);
    \\
    \\  const useVirtualClock = (clipStep.clock || cfg.clock || 'virtual') === 'virtual';
    \\  const showCursor = clipStep.cursor !== undefined ? Boolean(clipStep.cursor) : Boolean(cfg.cursor);
    \\  const rng = mulberry32((Number(cfg.seed || 1337) ^ fnv1a32(clipId)) >>> 0);
    \\  const segmenter = new Intl.Segmenter(undefined, { granularity: 'grapheme' });
    \\
    \\  const tmpVideo = join(framesRoot, `.dolly-clip-${randomBytes(8).toString('hex')}.${ext}`);
    \\  const { ff, done: ffDone } = spawnClipEncoder(tmpVideo, fps, codec);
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
    \\    const shot = await cdp.send('Page.captureScreenshot', {
    \\      format: 'png',
    \\      fromSurface: true,
    \\      optimizeForSpeed: true,
    \\    }, sessionId);
    \\    const pngBuf = Buffer.from(shot.data, 'base64');
    \\    const h = createHash('sha256').update(pngBuf).digest('hex').slice(0, 16);
    \\    if (lastPngHash !== null && h !== lastPngHash && pendingVisible.length > 0) {
    \\      for (const ev of pendingVisible) {
    \\        if (ev.visible_frame === null) ev.visible_frame = frameIdx;
    \\      }
    \\      pendingVisible.length = 0;
    \\    }
    \\    lastPngHash = h;
    \\    await writePipeChunk(ff.stdin, pngBuf);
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
    \\    const ev = { id, kind, frame: frameIdx, visible_frame: null, t_sec: tSec, uv, label };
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
    \\    for (const s of subSteps) {
    \\      touchProgress();
    \\      const act = s.action;
    \\      if (act === 'hold' || act === 'wait_frames' || act === 'wait_ms') {
    \\        const n = typeof s.frames === 'number'
    \\          ? Math.max(1, Math.round(s.frames))
    \\          : Math.max(1, Math.round(((s.ms ?? 300) * fps) / 1000));
    \\        for (let k = 0; k < n; k++) await captureOneFrame();
    \\      } else if (act === 'wait_for') {
    \\        const deadline = Date.now() + (s.timeout_ms ?? 5000);
    \\        while (Date.now() < deadline) {
    \\          const r = await cdp.send('Runtime.evaluate', {
    \\            expression: `(() => { const el = document.querySelector(${JSON.stringify(s.selector)}); if (!el) return false; const b = el.getBoundingClientRect(); return b.width > 0 && b.height > 0; })()`,
    \\            returnByValue: true,
    \\          }, sessionId);
    \\          if (r.result?.value === true) break;
    \\          await sleep(25);
    \\        }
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
    \\          recordInteraction('press', s.id || (typeof s.cue === 'string' ? s.cue : null), s.label || `Press ${s.key || 'Enter'}`, pt);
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
    \\    ff.stdin.end();
    \\    await ffDone;
    \\    renameSync(tmpVideo, outFile);
    \\  } catch (e) {
    \\    try { ff.kill('SIGKILL'); } catch {}
    \\    try { unlinkSync(tmpVideo); } catch {}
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
    \\    version: 1,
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
    \\      rel_path: `frames/${file}`,
    \\      t_sec: stateStartSec,
    \\      duration_sec: durationSec,
    \\      is_clip: true,
    \\    },
    \\    cues: emittedCues,
    \\  };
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
    \\  const scriptDoc = cfg.scriptPath ? JSON.parse(readFileSync(cfg.scriptPath, 'utf8')) : null;
    \\  let steps = scriptDoc ? scriptDoc.steps : [{ action: 'screenshot', id: 'state_01', label: 'Captured UI', file: '01-capture.png' }];
    \\  if (cfg.clipId) {
    \\    // CLI `--clip <id>` shorthand wraps top-level steps into one clip step unless already a clip step
    \\    const alreadyClip = Array.isArray(steps) && steps.length === 1 && steps[0]?.action === 'clip';
    \\    if (!alreadyClip) {
    \\      steps = [{
    \\        action: 'clip',
    \\        id: cfg.clipId,
    \\        label: scriptDoc?.label || cfg.clipId,
    \\        fps: scriptDoc?.fps || cfg.fps,
    \\        frames: scriptDoc?.frames,
    \\        cursor: scriptDoc?.cursor ?? cfg.cursor,
    \\        clock: scriptDoc?.clock || cfg.clock,
    \\        codec: scriptDoc?.codec || cfg.clipCodec,
    \\        steps: scriptDoc ? (scriptDoc.steps || []) : [{ action: 'hold', frames: Number(cfg.fps || 60) }],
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
    \\  if (hasClips && cfg.clock === 'virtual') {
    \\    await cdp.send('Page.addScriptToEvaluateOnNewDocument', { source: VIRTUAL_CLOCK_PRELOAD }, sessionId);
    \\  }
    \\  await cdp.send('Emulation.setDeviceMetricsOverride', {
    \\    width: cfg.width,
    \\    height: cfg.height,
    \\    deviceScaleFactor: cfg.scale,
    \\    mobile: false,
    \\  }, sessionId);
    \\
    \\  const loadDone = cdp.waitEvent('Page.loadEventFired', 15000).catch(() => {});
    \\  const nav = await cdp.send('Page.navigate', { url: cfg.url }, sessionId);
    \\  if (nav && nav.errorText) {
    \\    throw new Error(`Navigation failed for ${cfg.url}: ${nav.errorText}`);
    \\  }
    \\  await loadDone;
    \\  await sleep(cfg.waitMs);
    \\  await settlePaint(cdp, sessionId, true);
    \\  touchProgress();
    \\
    \\  const captured = [];
    \\  const cues = [];
    \\  let idx = 0;
    \\  let nextAutoT = 0;
    \\
    \\  for (const step of steps) {
    \\    touchProgress();
    \\    if (step.action === 'wait_ms') {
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
    \\      const file = step.file || `${String(idx).padStart(2, '0')}-${step.id || 'state'}.png`;
    \\      const { framesRoot, outFile } = validateOutputFile(cfg.framesDir, file);
    \\      const shot = await cdp.send('Page.captureScreenshot', { format: 'png', fromSurface: true }, sessionId);
    \\      writeAtomicFile(framesRoot, outFile, Buffer.from(shot.data, 'base64'));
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
    \\      const tSec = typeof step.t_sec === 'number' ? step.t_sec : nextAutoT;
    \\      const res = await recordClip(cdp, sessionId, step, idx, tSec);
    \\      captured.push(res.state);
    \\      for (const c of res.cues) cues.push(c);
    \\      nextAutoT = Math.max(nextAutoT, tSec + res.state.duration_sec);
    \\    } else {
    \\      throw new Error(`Unknown capture step action: ${JSON.stringify(step.action)}`);
    \\    }
    \\  }
    \\
    \\  process.stdout.write(JSON.stringify({ ok: true, captured, cues }) + '\n');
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
    const io = safe_fs.defaultIo();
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
        } else |_| {}
    }

    const cfg_json = try serializeConfigJsonWithStage(allocator, opts, frames_dir, effective_fps, stage_seed);
    defer allocator.free(cfg_json);

    // Pipe embedded ESM driver directly via stdin (`node --input-type=module - <cfg>`) so
    // concurrent captures never collide on a shared temporary driver file.
    var child = try std.process.spawn(io, .{
        .argv = &.{ "node", "--input-type=module", "-", cfg_json },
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
        try stdin_file.writeStreamingAll(io, CDP_CAPTURE_MJS);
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
    defer allocator.free(stdout_bytes);
    const stderr_bytes = try mr.toOwnedSlice(1);
    defer allocator.free(stderr_bytes);

    const term = try child.wait(io);
    reaped = true;
    if (term != .exited or term.exited != 0) {
        std.log.err("{s}", .{stderr_bytes});
        return error.CaptureFailed;
    }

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

    if (opts.update_stage) {
        try syncCapturedStatesAndCuesIntoStageGuarded(
            allocator,
            opts.project_dir,
            opts.width,
            opts.height,
            captured,
            parsed.value.cues,
            opts.fps,
            opts.foley,
            .{
                .keep = opts.keep_starter_frames,
                .live_studio_probe = opts.live_studio_probe,
            },
        );
    }
    return captured.len;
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

    if (explicit_fps) |f| s.meta.fps = f;

    // Track whether the existing project only contained starter sample states so we can clean out
    // unused, unmodified starter sample PNGs after updating stage.json (never touching user art).
    var had_starter_studio = false;
    var had_starter_palette = false;
    var all_prior_were_starters = loaded_opt != null and s.states.len > 0;
    for (s.states) |st| {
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

    // Preserve user-authored cues, stripping only prior auto-generated `state_cut` / `ix.*` cues
    // (and the starter `palette_tick` cue when replacing untouched starter-only sample states).
    for (s.cues) |existing| {
        if (std.mem.eql(u8, existing.kind, "state_cut")) continue;
        if (std.mem.startsWith(u8, existing.id, "ix.")) continue;
        if (std.mem.startsWith(u8, existing.id, "ix_beat.")) continue;
        if (all_prior_were_starters and std.mem.eql(u8, existing.id, "palette_tick") and std.mem.eql(u8, existing.kind, "audio_beat")) continue;
        try new_cues.append(allocator, existing);
    }

    var max_state_t: f64 = 0.0;
    var max_clip_end: f64 = 0.0;
    var has_any_clip = false;
    var new_uses_studio = false;
    var new_uses_palette = false;
    for (captured, 0..) |cap, i| {
        max_state_t = @max(max_state_t, cap.t_sec);
        if (cap.duration_sec) |dur| {
            has_any_clip = true;
            max_clip_end = @max(max_clip_end, cap.t_sec + dur);
        }
        if (std.mem.eql(u8, cap.rel_path, sample_assets.SAMPLE_STUDIO_REL)) new_uses_studio = true;
        if (std.mem.eql(u8, cap.rel_path, sample_assets.SAMPLE_PALETTE_REL)) new_uses_palette = true;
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
        if (loaded_opt == null or all_prior_were_starters or target_end > s.meta.duration_sec) {
            s.meta.duration_sec = @max(0.25, target_end);
        }
    } else if (max_state_t + 1.0 > s.meta.duration_sec) {
        s.meta.duration_sec = max_state_t + 2.0;
    }

    // Optional `--foley`: scaffold grouped tactile UI foley stems wired to emitted `ix.*` cues
    var foley_arena = std.heap.ArenaAllocator.init(allocator);
    defer foley_arena.deinit();
    if (scaffold_foley and (has_keys or has_clicks or has_presses)) {
        const fa = foley_arena.allocator();
        if (std.mem.eql(u8, s.schema_version, stage_mod.SCHEMA_VERSION)) {
            s.schema_version = stage_mod.SCHEMA_VERSION_V2;
        }
        var stems_list: std.ArrayList(stage_mod.AudioStem) = .empty;
        var had_existing_non_foley = false;
        if (s.audio) |aud| {
            if (aud.stems) |existing_stems| {
                for (existing_stems) |es| {
                    if (std.mem.eql(u8, es.id, "ui_keys") or std.mem.eql(u8, es.id, "ui_taps") or std.mem.eql(u8, es.id, "ui_confirm")) continue;
                    had_existing_non_foley = true;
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
            try stems_list.append(fa, .{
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
            try stems_list.append(fa, .{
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
            try stems_list.append(fa, .{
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

        const existing_master = if (s.audio) |a| a.master else null;
        const existing_reverb = if (s.audio) |a| a.reverb else null;
        // Sparse UI clicks/keys alone cannot reach -16 LUFS without slamming the limiter, so
        // scaffold foley-only stages with `normalize = false` until a bed/score stem is added.
        s.audio = .{
            .master = existing_master orelse stage_mod.AudioMaster{
                .normalize = had_existing_non_foley,
                .target_lufs = -16.0,
                .ceiling_dbtp = -1.5,
                .highpass_hz = 22.0,
                .fade_out_sec = 0.12,
            },
            .reverb = existing_reverb orelse stage_mod.AudioReverb{
                .ir = .{ .noise = .{ .rt60_sec = 1.4, .predelay_ms = 8.0, .damping_hz = 4200.0 } },
                .return_db = -10.0,
            },
            .stems = stems_list.items,
        };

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
            const beat_id = try std.fmt.allocPrint(fa, "ix_beat.{d}", .{ci + 1});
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
        fn lessThan(_: void, a: stage_mod.Cue, b: stage_mod.Cue) bool {
            return a.t_sec < b.t_sec;
        }
    }.lessThan);

    s.states = new_states;
    s.cues = new_cues.items;
    s.surface.virtual_resolution = .{ logical_w, logical_h };
    try stage_mod.saveAtomic(allocator, stage_path, &s);

    if (s.objects != null) {
        std.log.warn("dolly capture: stage uses v0.3 objects[]; captured states were written to root states[] (move them into objects[0].states to render them).", .{});
    }

    // Clean out unused starter sample frames ONLY when replacing starter sample states, ONLY when
    // the PNG pixels on disk are bit-for-bit identical to Dolly's generated sample frames, and
    // never while a live Studio could undo back to a stage that references them (re-checked here,
    // after the capture, not when it started).
    if (all_prior_were_starters and !starter_guard.shouldKeep(allocator, project_dir)) {
        if (had_starter_studio and !new_uses_studio) {
            _ = sample_assets.removeIfUnmodifiedSampleFrame(allocator, project_dir, sample_assets.SAMPLE_STUDIO_FILE) catch {};
        }
        if (had_starter_palette and !new_uses_palette) {
            _ = sample_assets.removeIfUnmodifiedSampleFrame(allocator, project_dir, sample_assets.SAMPLE_PALETTE_FILE) catch {};
        }
    }
}
