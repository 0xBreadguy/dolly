const std = @import("std");
const safe_fs = @import("../project/safe_fs.zig");
const stage_mod = @import("../project/stage.zig");
const wav_mod = @import("wav.zig");
const dsp_mod = @import("dsp.zig");
const mod_mod = @import("modulation.zig");
const mixer_mod = @import("mixer.zig");

pub const WAVE_BINS: usize = 96;
pub const MAX_STUDIO_STEMS: usize = 16;

pub const PlayheadLevels = struct {
    stem_db: [MAX_STUDIO_STEMS]f32 = @splat(-120.0),
    reverb_db: f32 = -120.0,
    master_db: f32 = -120.0,
    stem_count: usize = 0,
};

/// Immutable background bounce job owned on the heap so the worker thread never
/// aliases `LiveMix` or `StageSession` memory during slider drags.
const BounceJob = struct {
    allocator: std.mem.Allocator,
    stage_json: []u8,
    project_dir: []u8,
    plane_aspect: f32,
    revision: u64,

    cancelled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Keeps the parsed `Stage` arena alive alongside `result` because `mixer.BounceResult`
    /// borrows stem `id`/`label`/`color` slices from the stage passed to `mixer.bounce()`.
    loaded: ?stage_mod.LoadedStage = null,
    result: ?mixer_mod.BounceResult = null,
    elapsed_ms: f64 = 0.0,
    failed: bool = false,

    fn destroy(self: *BounceJob) void {
        const a = self.allocator;
        if (self.result) |*r| r.deinit(a);
        if (self.loaded) |*ld| ld.deinit();
        a.free(self.stage_json);
        a.free(self.project_dir);
        a.destroy(self);
    }
};

fn bounceWorkerMain(job: *BounceJob) void {
    defer job.done.store(true, .release);
    if (job.cancelled.load(.acquire)) return;
    var timer = safe_fs.Timer.start();
    var loaded = stage_mod.loadFromSlice(job.allocator, job.stage_json) catch |err| {
        std.log.warn("Dolly Studio async audio bounce snapshot parse failed: {}", .{err});
        job.failed = true;
        return;
    };
    if (job.cancelled.load(.acquire)) {
        loaded.deinit();
        return;
    }

    const bounced = mixer_mod.bounce(job.allocator, loaded.stage(), job.project_dir, job.plane_aspect, null) catch |err| {
        loaded.deinit();
        std.log.warn("Dolly Studio async audio bounce failed: {}", .{err});
        job.failed = true;
        return;
    };
    job.loaded = loaded;
    job.result = bounced;
    job.elapsed_ms = timer.readMs();
}

/// Studio-side cached audio bounce + session-only solo mixer + waveform/ride preview bins.
/// Invariant: `solo_mask` is strictly session-local and NEVER persisted to `stage.json`.
pub const LiveMix = struct {
    allocator: std.mem.Allocator,
    /// Backing stage arena for `bounced` so `bounced.stems[*].{id,label,color}` remain valid
    /// across `StageSession` undo/redo/rebuild and off-thread bounces.
    bounced_stage: ?stage_mod.LoadedStage = null,
    bounced: ?mixer_mod.BounceResult = null,
    /// When `solo_mask != 0`, holds the instant live sum of soloed dry stems (+ reverb if sent);
    /// when `solo_mask == 0`, playback reads `bounced.master` directly (byte-identical to offline export!).
    solo_buf: ?wav_mod.StereoBuffer = null,

    solo_mask: u16 = 0,
    bounced_revision: u64 = 0,
    pending_revision: u64 = 0,
    /// Debounce timestamp in monotonic simulation seconds (virtual clock in headless/tests, elapsed in desktop).
    pending_since_sec: f64 = 0.0,
    dirty_bounce: bool = false,
    last_bounce_ms: f64 = 0.0,
    status: []const u8 = "IDLE",

    /// When true (interactive desktop Studio), debounced re-bounces run on a background worker thread
    /// so slider drags never stall the 60 fps loop. Headless/CpuDriver sessions leave this false for
    /// 100% deterministic, zero-wall-clock execution.
    async_enabled: bool = false,
    worker_thread: ?std.Thread = null,
    worker_job: ?*BounceJob = null,

    /// Normalized [0..1] waveform peaks computed once per bounce.
    master_peaks: [WAVE_BINS]f32 = @splat(0.0),
    reverb_peaks: [WAVE_BINS]f32 = @splat(0.0),
    stem_peaks: [MAX_STUDIO_STEMS][WAVE_BINS]f32 = @splat(@splat(0.0)),
    /// Normalized [0..1] preview of each stem's first active camera ride.
    ride_bins: [MAX_STUDIO_STEMS][WAVE_BINS]f32 = @splat(@splat(0.0)),

    pub fn init(allocator: std.mem.Allocator) LiveMix {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *LiveMix) void {
        self.joinAndDiscardWorker();
        if (self.solo_buf) |*sb| {
            sb.deinit(self.allocator);
            self.solo_buf = null;
        }
        if (self.bounced) |*b| {
            b.deinit(self.allocator);
            self.bounced = null;
        }
        if (self.bounced_stage) |*ld| {
            ld.deinit();
            self.bounced_stage = null;
        }
    }

    fn cancelActiveWorker(self: *LiveMix) void {
        if (self.worker_job) |job| {
            job.cancelled.store(true, .release);
        }
    }

    fn joinAndDiscardWorker(self: *LiveMix) void {
        self.cancelActiveWorker();
        if (self.worker_thread) |t| {
            t.join();
            self.worker_thread = null;
        }
        if (self.worker_job) |job| {
            job.destroy();
            self.worker_job = null;
        }
    }

    pub fn isBouncingAsync(self: *const LiveMix) bool {
        const job = self.worker_job orelse return false;
        return !job.cancelled.load(.acquire);
    }

    pub fn hasAudio(self: *const LiveMix) bool {
        return self.bounced != null;
    }

    /// Returns the active 48 kHz f32 stereo buffer for playback (offline master when un-soloed,
    /// instant solo sum when session-solo is active).
    pub fn playbackBuffer(self: *const LiveMix) ?*const wav_mod.StereoBuffer {
        if (self.solo_mask != 0) {
            if (self.solo_buf) |*sb| return sb;
        }
        if (self.bounced) |*b| return &b.master;
        return null;
    }

    pub fn isSolo(self: *const LiveMix, stem_idx: usize) bool {
        if (stem_idx >= MAX_STUDIO_STEMS) return false;
        return ((self.solo_mask >> @intCast(stem_idx)) & 1) != 0;
    }

    pub fn toggleSolo(self: *LiveMix, stem_idx: usize) void {
        if (stem_idx >= MAX_STUDIO_STEMS) return;
        self.solo_mask ^= (@as(u16, 1) << @intCast(stem_idx));
        self.rebuildSoloBuffer() catch {};
    }

    pub fn clearSolo(self: *LiveMix) void {
        self.solo_mask = 0;
    }

    /// Marks that `stage` changed; schedules a 150 ms debounced re-bounce on `clock_sec`.
    pub fn notifyStageRevisionAt(self: *LiveMix, revision: u64, has_audio: bool, clock_sec: f64) void {
        if (!has_audio) {
            // Cancel any in-flight worker without blocking the UI thread; it will be reaped when done.
            self.cancelActiveWorker();
            if (self.solo_buf) |*sb| {
                sb.deinit(self.allocator);
                self.solo_buf = null;
            }
            if (self.bounced) |*b| {
                b.deinit(self.allocator);
                self.bounced = null;
            }
            if (self.bounced_stage) |*ld| {
                ld.deinit();
                self.bounced_stage = null;
            }
            self.solo_mask = 0;
            self.bounced_revision = revision;
            self.pending_revision = revision;
            self.dirty_bounce = false;
            self.status = "NO AUDIO";
            return;
        }
        if (revision != self.bounced_revision and revision != self.pending_revision) {
            self.pending_revision = revision;
            self.pending_since_sec = clock_sec;
            self.dirty_bounce = true;
            self.status = "BOUNCING";
        }
    }

    /// Legacy convenience wrapper using monotonic wall clock.
    pub fn notifyStageRevision(self: *LiveMix, revision: u64, has_audio: bool) void {
        const sec = @as(f64, @floatFromInt(safe_fs.nowNs())) / 1_000_000_000.0;
        self.notifyStageRevisionAt(revision, has_audio, sec);
    }

    /// Reaps a finished worker thread and atomically publishes its buffers unless cancelled.
    fn pollCompletedWorker(self: *LiveMix) bool {
        const job = self.worker_job orelse return false;
        if (!job.done.load(.acquire)) return false;

        if (self.worker_thread) |t| {
            t.join();
            self.worker_thread = null;
        }
        self.worker_job = null;
        defer job.destroy();

        if (job.cancelled.load(.acquire)) return false;

        if (job.failed or job.result == null or job.loaded == null) {
            self.bounced_revision = job.revision;
            if (self.pending_revision == job.revision) self.dirty_bounce = false;
            self.status = "ERR";
            return false;
        }

        const next = job.result.?;
        job.result = null;
        const next_stage = job.loaded.?;
        job.loaded = null;
        self.publishBounce(next, next_stage, job.revision, job.elapsed_ms);
        return true;
    }

    fn publishBounce(
        self: *LiveMix,
        next: mixer_mod.BounceResult,
        next_stage: stage_mod.LoadedStage,
        revision: u64,
        elapsed_ms: f64,
    ) void {
        if (self.bounced) |*old| old.deinit(self.allocator);
        if (self.bounced_stage) |*old_st| old_st.deinit();
        self.bounced = next;
        self.bounced_stage = next_stage;
        self.bounced_revision = revision;
        if (self.pending_revision == revision) {
            self.dirty_bounce = false;
            self.status = "SYNCED";
        } else {
            self.dirty_bounce = true;
            self.status = "BOUNCING";
        }
        self.last_bounce_ms = elapsed_ms;

        const sc = self.bounced.?.stems.len;
        if (sc < MAX_STUDIO_STEMS) {
            const valid_mask: u16 = (@as(u16, 1) << @intCast(sc)) - 1;
            self.solo_mask &= valid_mask;
        }

        self.computePreviewBins();
        self.rebuildSoloBuffer() catch {};
    }

    fn startAsyncBounce(
        self: *LiveMix,
        s: *const stage_mod.Stage,
        project_dir: []const u8,
        plane_aspect: f32,
        revision: u64,
    ) !void {
        const stage_json = try stage_mod.serializeAlloc(self.allocator, s);
        errdefer self.allocator.free(stage_json);
        const dir_copy = try self.allocator.dupe(u8, project_dir);
        errdefer self.allocator.free(dir_copy);

        const job = try self.allocator.create(BounceJob);
        errdefer self.allocator.destroy(job);
        job.* = .{
            .allocator = self.allocator,
            .stage_json = stage_json,
            .project_dir = dir_copy,
            .plane_aspect = plane_aspect,
            .revision = revision,
        };

        const thread = try std.Thread.spawn(.{}, bounceWorkerMain, .{job});
        self.worker_job = job;
        self.worker_thread = thread;
        self.status = "BOUNCING";
    }

    /// Executes or polls the debounced bounce using caller-supplied `clock_sec` (deterministic VirtualClock
    /// in headless/tests, monotonic elapsed seconds in interactive desktop).
    pub fn tickAt(
        self: *LiveMix,
        s: *const stage_mod.Stage,
        project_dir: []const u8,
        plane_aspect: f32,
        revision: u64,
        clock_sec: f64,
        force: bool,
    ) bool {
        self.notifyStageRevisionAt(revision, s.audio != null, clock_sec);
        const landed = self.pollCompletedWorker();
        if (s.audio == null) return false;

        if (force) {
            self.joinAndDiscardWorker();
            if (!self.dirty_bounce and self.bounced != null and self.bounced_revision == revision) return landed;
            self.rebounceNow(s, project_dir, plane_aspect, revision) catch |err| {
                std.log.warn("Dolly Studio audio bounce failed: {}", .{err});
                self.dirty_bounce = false;
                self.bounced_revision = revision;
                self.status = "ERR";
                return landed;
            };
            return true;
        }

        if (self.worker_job != null) return landed;
        if (!self.dirty_bounce and self.bounced != null) return landed;

        if (self.bounced != null and (clock_sec - self.pending_since_sec) < 0.15) {
            return landed;
        }

        if (self.async_enabled) {
            self.startAsyncBounce(s, project_dir, plane_aspect, revision) catch |err| {
                std.log.warn("Dolly Studio async audio bounce spawn failed, falling back sync: {}", .{err});
                self.rebounceNow(s, project_dir, plane_aspect, revision) catch |sync_err| {
                    std.log.warn("Dolly Studio audio bounce failed: {}", .{sync_err});
                    self.dirty_bounce = false;
                    self.bounced_revision = revision;
                    self.status = "ERR";
                    return landed;
                };
                return true;
            };
            return landed;
        }

        self.rebounceNow(s, project_dir, plane_aspect, revision) catch |err| {
            std.log.warn("Dolly Studio audio bounce failed: {}", .{err});
            self.dirty_bounce = false;
            self.bounced_revision = revision;
            self.status = "ERR";
            return landed;
        };
        return true;
    }

    /// Backwards-compatible wrapper using monotonic wall clock.
    pub fn tick(
        self: *LiveMix,
        s: *const stage_mod.Stage,
        project_dir: []const u8,
        plane_aspect: f32,
        revision: u64,
        force: bool,
    ) bool {
        const sec = @as(f64, @floatFromInt(safe_fs.nowNs())) / 1_000_000_000.0;
        return self.tickAt(s, project_dir, plane_aspect, revision, sec, force);
    }

    pub fn rebounceNow(
        self: *LiveMix,
        s: *const stage_mod.Stage,
        project_dir: []const u8,
        plane_aspect: f32,
        revision: u64,
    ) !void {
        if (s.audio == null) return;
        self.joinAndDiscardWorker();
        var timer = safe_fs.Timer.start();
        const stage_json = try stage_mod.serializeAlloc(self.allocator, s);
        defer self.allocator.free(stage_json);
        var loaded = try stage_mod.loadFromSlice(self.allocator, stage_json);
        errdefer loaded.deinit();
        var next = try mixer_mod.bounce(self.allocator, loaded.stage(), project_dir, plane_aspect, null);
        errdefer next.deinit(self.allocator);
        self.pending_revision = revision;
        self.publishBounce(next, loaded, revision, timer.readMs());
    }

    fn computePreviewBins(self: *LiveMix) void {
        const b = &(self.bounced orelse return);
        fillPeakBins(&b.master, &self.master_peaks);
        fillPeakBins(&b.reverb_return, &self.reverb_peaks);

        const n_stems = @min(b.stems.len, MAX_STUDIO_STEMS);
        for (0..n_stems) |si| {
            fillPeakBins(&b.stems[si].dry, &self.stem_peaks[si]);
            @memset(&self.ride_bins[si], 0.0);
            for (b.stems[si].rides) |r| {
                if (!r.enabled or r.values.len == 0) continue;
                const span = @max(1e-5, r.max_val - r.min_val);
                for (0..WAVE_BINS) |bin| {
                    const frac = @as(f64, @floatFromInt(bin)) / @as(f64, @floatFromInt(WAVE_BINS - 1));
                    const idx = @min(r.values.len - 1, @as(usize, @intFromFloat(@round(frac * @as(f64, @floatFromInt(r.values.len - 1))))));
                    self.ride_bins[si][bin] = std.math.clamp((r.values[idx] - r.min_val) / span, 0.0, 1.0);
                }
                break;
            }
        }
    }

    /// Rebuilds the instant session-solo buffer from cached dry stems + master limiter without re-running DSP/FFT.
    pub fn rebuildSoloBuffer(self: *LiveMix) !void {
        if (self.solo_mask == 0) return;
        const b = &(self.bounced orelse return);
        const n = b.master.frames;
        if (self.solo_buf) |*old| {
            old.deinit(self.allocator);
            self.solo_buf = null;
        }
        var buf = try wav_mod.StereoBuffer.initZero(self.allocator, n);
        errdefer buf.deinit(self.allocator);

        const n_stems = @min(b.stems.len, MAX_STUDIO_STEMS);
        for (0..n_stems) |si| {
            if (!self.isSolo(si)) continue;
            const dry = &b.stems[si].dry;
            const frames = @min(n, dry.frames);
            for (0..frames) |i| {
                buf.add(i, dry.getL(i), dry.getR(i));
            }
        }
        try dsp_mod.applyTruePeakLimiter(self.allocator, &buf, -1.0);
        self.solo_buf = buf;
    }

    /// Computes instantaneous 25 ms peak dBFS levels at `t_sec` for every stem, reverb, and master.
    pub fn levelsAt(self: *const LiveMix, t_sec: f64) PlayheadLevels {
        var out = PlayheadLevels{};
        const b = &(self.bounced orelse return out);
        const center: usize = @intFromFloat(@round(@max(0.0, t_sec) * wav_mod.SAMPLE_RATE_F64));
        const win: usize = 1200; // 25 ms @ 48 kHz

        const n_stems = @min(b.stems.len, MAX_STUDIO_STEMS);
        out.stem_count = n_stems;
        for (0..n_stems) |si| {
            const audible = if (self.solo_mask != 0) self.isSolo(si) else !b.stems[si].mute;
            out.stem_db[si] = if (audible) windowPeakDb(&b.stems[si].dry, center, win) else -120.0;
        }
        out.reverb_db = if (self.solo_mask == 0) windowPeakDb(&b.reverb_return, center, win) else -120.0;
        const pb = self.playbackBuffer() orelse &b.master;
        out.master_db = windowPeakDb(pb, center, win);
        return out;
    }

    /// Evaluates the live value of a stem's ride for `param` at `t_sec` (null if not ridden).
    pub fn liveRideValue(self: *const LiveMix, stem_idx: usize, param: mod_mod.RideParam, t_sec: f64) ?f32 {
        const b = &(self.bounced orelse return null);
        if (stem_idx >= b.stems.len) return null;
        const sample_idx: usize = @intFromFloat(@round(@max(0.0, t_sec) * wav_mod.SAMPLE_RATE_F64));
        for (b.stems[stem_idx].rides) |*r| {
            if (r.enabled and r.param == param) {
                return @floatCast(r.sampleAt(sample_idx));
            }
        }
        return null;
    }
};

pub fn dbToMeterFrac(db: f32) f32 {
    return std.math.clamp((db - (-60.0)) / 60.0, 0.0, 1.0);
}

fn fillPeakBins(buf: *const wav_mod.StereoBuffer, out: *[WAVE_BINS]f32) void {
    @memset(out, 0.0);
    if (buf.frames == 0) return;
    const spb = @max(@as(usize, 1), buf.frames / WAVE_BINS);
    for (0..WAVE_BINS) |bin| {
        const s0 = bin * spb;
        if (s0 >= buf.frames) break;
        const s1 = @min(buf.frames, s0 + spb);
        var peak: f32 = 0.0;
        for (s0..s1) |k| {
            const v = @max(@abs(buf.getL(k)), @abs(buf.getR(k)));
            if (v > peak) peak = v;
        }
        out[bin] = std.math.clamp(peak, 0.0, 1.0);
    }
}

fn windowPeakDb(buf: *const wav_mod.StereoBuffer, center: usize, win: usize) f32 {
    if (buf.frames == 0) return -120.0;
    const s0 = if (center > win / 2) center - win / 2 else 0;
    const s1 = @min(buf.frames, s0 + win);
    var peak: f32 = 0.0;
    for (s0..s1) |k| {
        const v = @max(@abs(buf.getL(k)), @abs(buf.getR(k)));
        if (v > peak) peak = v;
    }
    return @floatCast(dsp_mod.linearToDb(peak));
}
