const std = @import("std");
const stage_mod = @import("../project/stage.zig");
const safe_fs = @import("../project/safe_fs.zig");
const sample_assets = @import("../project/sample_assets.zig");

pub const CaptureOptions = struct {
    url: []const u8,
    project_dir: []const u8 = ".",
    width: u32 = 1280,
    height: u32 = 720,
    scale: u32 = 3, // 1280x720 @3x -> 3840x2160 crisp 4K; @4x -> 5120x2880
    wait_ms: u32 = 800,
    script_path: ?[]const u8 = null,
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

/// Largest `--scale` (Chromium device scale factor) `dolly capture` accepts.
pub const MAX_CAPTURE_SCALE: u32 = 8;

pub fn parseCliArgs(args: []const []const u8) !CaptureOptions {
    if (args.len < 1) return error.MissingUrl;
    var opts = CaptureOptions{
        .url = args[0],
    };

    const value_flags = [_][]const u8{ "--dir", "--out", "--scale", "--wait-ms", "--script", "--size" };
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
            // Recommended `--scale 3|4` (1280x720 -> 4K or 5K), but any whole device scale factor
            // from 1 to `MAX_CAPTURE_SCALE` keeps working as it did in v0.2.0; digits only, like
            // `init`/`meta`.
            const sc = stage_mod.parseStrictUnsigned(u32, args[i]) orelse return error.InvalidScale;
            if (sc < 1 or sc > MAX_CAPTURE_SCALE) return error.InvalidScale;
            opts.scale = sc;
        } else if (std.mem.eql(u8, arg, "--wait-ms") and i + 1 < args.len) {
            i += 1;
            opts.wait_ms = stage_mod.parseStrictUnsigned(u32, args[i]) orelse return error.InvalidWaitMs;
        } else if (std.mem.eql(u8, arg, "--script") and i + 1 < args.len) {
            i += 1;
            opts.script_path = args[i];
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
    const cfg = .{
        .url = opts.url,
        .framesDir = frames_dir,
        .width = opts.width,
        .height = opts.height,
        .scale = opts.scale,
        .waitMs = opts.wait_ms,
        .scriptPath = opts.script_path,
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
};

/// Embedded zero-dependency Node 26 CDP (Chrome DevTools Protocol) capture harness.
/// Piped directly into `node --input-type=module -` (no temp driver file collision).
/// Drives local `chromium` / `google-chrome-stable` with isolated `--user-data-dir`,
/// `Emulation.setDeviceMetricsOverride` (@3x/@4x HiDPI), `document.fonts.ready` + 2 rAF settle,
/// real CDP `Input.dispatchMouseEvent` clicks (Radix/shadcn-safe), React-safe native input setter,
/// signal cleanup, and hard per-step timeouts so it never hangs or orphans Chromium.
const CDP_CAPTURE_MJS =
    \\import { spawn } from 'node:child_process';
    \\import { randomBytes } from 'node:crypto';
    \\import { mkdtempSync, rmSync, writeFileSync, readFileSync, mkdirSync, lstatSync, openSync, writeSync, closeSync, renameSync, unlinkSync } from 'node:fs';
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
    \\let cleaned = false;
    \\
    \\function cleanup() {
    \\  if (cleaned) return;
    \\  cleaned = true;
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
    \\async function settlePaint(cdp, sessionId) {
    \\  await cdp.send('Runtime.evaluate', {
    \\    expression: `(async () => {
    \\      if (document.fonts && document.fonts.ready) {
    \\        try { await Promise.race([document.fonts.ready, new Promise((r) => setTimeout(r, 4000))]); } catch {}
    \\      }
    \\      await new Promise((r) => {
    \\        let done = false;
    \\        const fin = () => { if (!done) { done = true; r(); } };
    \\        setTimeout(fin, 1500);
    \\        requestAnimationFrame(() => requestAnimationFrame(fin));
    \\      });
    \\      return true;
    \\    })()`,
    \\    awaitPromise: true,
    \\  }, sessionId);
    \\}
    \\
    \\async function main() {
    \\  const overallGuard = setTimeout(() => {
    \\    process.stderr.write('dolly capture error: overall capture timeout (90s)\n');
    \\    cleanup();
    \\    process.exit(1);
    \\  }, 90000);
    \\  overallGuard.unref();
    \\
    \\  mkdirSync(cfg.framesDir, { recursive: true });
    \\  const launched = await launchChrome();
    \\  chrome = launched.child;
    \\  const cdp = await createCdpClient(launched.wsUrl);
    \\  ws = cdp.sock;
    \\
    \\  const { targetId } = await cdp.send('Target.createTarget', { url: 'about:blank' });
    \\  const { sessionId } = await cdp.send('Target.attachToTarget', { targetId, flatten: true });
    \\
    \\  await cdp.send('Page.enable', {}, sessionId);
    \\  await cdp.send('Runtime.enable', {}, sessionId);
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
    \\  await settlePaint(cdp, sessionId);
    \\
    \\  const steps = cfg.scriptPath
    \\    ? JSON.parse(readFileSync(cfg.scriptPath, 'utf8')).steps
    \\    : [{ action: 'screenshot', id: 'state_01', label: 'Captured UI', file: '01-capture.png' }];
    \\  if (!Array.isArray(steps) || steps.length === 0) {
    \\    throw new Error('capture script must contain a non-empty `steps` array');
    \\  }
    \\
    \\  const captured = [];
    \\  let idx = 0;
    \\  for (const step of steps) {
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
    \\      await settlePaint(cdp, sessionId);
    \\      idx++;
    \\      const file = step.file || `${String(idx).padStart(2, '0')}-${step.id || 'state'}.png`;
    \\      if (typeof file !== 'string' || !file || file === '.' || file === '..' || file.includes('/') || file.includes('\\') || file.includes('\0')) {
    \\        throw new Error(`Unsafe capture output filename: ${JSON.stringify(file)}`);
    \\      }
    \\      const framesRoot = resolve(cfg.framesDir);
    \\      if (lstatSync(framesRoot).isSymbolicLink()) {
    \\        throw new Error(`Refusing to write into symlinked frames directory: ${framesRoot}`);
    \\      }
    \\      const outFile = resolve(framesRoot, file);
    \\      if (!outFile.startsWith(framesRoot + sep)) {
    \\        throw new Error(`Capture output escapes frames directory: ${JSON.stringify(file)}`);
    \\      }
    \\      try {
    \\        if (lstatSync(outFile).isSymbolicLink()) {
    \\          throw new Error(`Refusing to overwrite symlink capture output: ${outFile}`);
    \\        }
    \\      } catch (e) {
    \\        if (e && e.code !== 'ENOENT') throw e;
    \\      }
    \\      const shot = await cdp.send('Page.captureScreenshot', { format: 'png', fromSurface: true }, sessionId);
    \\      const tmpFile = join(framesRoot, `.dolly-cap-${randomBytes(8).toString('hex')}.tmp`);
    \\      const fd = openSync(tmpFile, 'wx', 0o644);
    \\      try {
    \\        const buf = Buffer.from(shot.data, 'base64');
    \\        let off = 0;
    \\        while (off < buf.length) off += writeSync(fd, buf, off, buf.length - off);
    \\      } catch (e) {
    \\        try { closeSync(fd); } catch {}
    \\        try { unlinkSync(tmpFile); } catch {}
    \\        throw e;
    \\      }
    \\      closeSync(fd);
    \\      renameSync(tmpFile, outFile);
    \\      captured.push({
    \\        id: step.id || `state_${idx}`,
    \\        label: step.label || step.id || `State ${idx}`,
    \\        rel_path: `frames/${file}`,
    \\        t_sec: typeof step.t_sec === 'number' ? step.t_sec : (captured.length * cfg.stateIntervalSec),
    \\      });
    \\    } else {
    \\      throw new Error(`Unknown capture step action: ${JSON.stringify(step.action)}`);
    \\    }
    \\  }
    \\
    \\  process.stdout.write(JSON.stringify({ ok: true, captured }) + '\n');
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
};

pub fn run(allocator: std.mem.Allocator, opts: CaptureOptions) !usize {
    const io = safe_fs.defaultIo();
    var frames_handle = try safe_fs.ensureSubdirNoSymlink(opts.project_dir, &.{"frames"});
    frames_handle.close(io);
    const frames_dir = try std.Io.Dir.path.join(allocator, &.{ opts.project_dir, "frames" });
    defer allocator.free(frames_dir);

    const cfg_json = try serializeConfigJson(allocator, opts, frames_dir);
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
        if (mr.reader(0).bufferedLen() > 4 * 1024 * 1024 or mr.reader(1).bufferedLen() > 4 * 1024 * 1024) {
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

    var parsed = try std.json.parseFromSlice(CaptureOutput, allocator, std.mem.trim(u8, stdout_bytes, " \r\n\t"), .{});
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
        try syncCapturedStatesIntoStageGuarded(allocator, opts.project_dir, opts.width, opts.height, captured, .{
            .keep = opts.keep_starter_frames,
            .live_studio_probe = opts.live_studio_probe,
        });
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
    return syncCapturedStatesIntoStageGuarded(allocator, project_dir, logical_w, logical_h, captured, .{ .keep = keep_starter_frames });
}

pub fn syncCapturedStatesIntoStageGuarded(
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    logical_w: u32,
    logical_h: u32,
    captured: []const CapturedState,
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

    // Preserve existing non-state_cut cues (e.g., audio_beat, camera_hit, custom)
    for (s.cues) |existing| {
        if (!std.mem.eql(u8, existing.kind, "state_cut")) {
            try new_cues.append(allocator, existing);
        }
    }

    var max_state_t: f64 = 0.0;
    var new_uses_studio = false;
    var new_uses_palette = false;
    for (captured, 0..) |cap, i| {
        max_state_t = @max(max_state_t, cap.t_sec);
        if (std.mem.eql(u8, cap.rel_path, sample_assets.SAMPLE_STUDIO_REL)) new_uses_studio = true;
        if (std.mem.eql(u8, cap.rel_path, sample_assets.SAMPLE_PALETTE_REL)) new_uses_palette = true;
        new_states[i] = .{
            .id = cap.id,
            .label = cap.label,
            .t_sec = cap.t_sec,
            .source = cap.rel_path,
            .transition = if (i == 0)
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

    std.mem.sort(stage_mod.Cue, new_cues.items, {}, struct {
        fn lessThan(_: void, a: stage_mod.Cue, b: stage_mod.Cue) bool {
            return a.t_sec < b.t_sec;
        }
    }.lessThan);

    if (max_state_t + 1.0 > s.meta.duration_sec) {
        s.meta.duration_sec = max_state_t + 2.0;
    }

    s.states = new_states;
    s.cues = new_cues.items;
    s.surface.virtual_resolution = .{ logical_w, logical_h };
    try stage_mod.saveAtomic(allocator, stage_path, &s);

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
