const std = @import("std");
const stage_mod = @import("../project/stage.zig");
const wav_mod = @import("wav.zig");
const dsp_mod = @import("dsp.zig");
const mod_mod = @import("modulation.zig");
const mixer_mod = @import("mixer.zig");

pub const WAVE_BINS: usize = 64;
pub const MAX_STUDIO_STEMS: usize = 16;

pub const PlayheadLevels = struct {
    stem_db: [MAX_STUDIO_STEMS]f32 = .{-120.0} ** MAX_STUDIO_STEMS,
    reverb_db: f32 = -120.0,
    master_db: f32 = -120.0,
    stem_count: usize = 0,
};

/// Studio-side cached audio bounce + session-only solo mixer + waveform/ride preview bins.
/// Invariant: `solo_mask` is strictly session-local and NEVER persisted to `stage.json`.
pub const LiveMix = struct {
    allocator: std.mem.Allocator,
    bounced: ?mixer_mod.BounceResult = null,
    /// When `solo_mask != 0`, holds the instant live sum of soloed dry stems (+ reverb if sent);
    /// when `solo_mask == 0`, playback reads `bounced.master` directly (byte-identical to offline export!).
    solo_buf: ?wav_mod.StereoBuffer = null,

    solo_mask: u16 = 0,
    bounced_revision: u64 = 0,
    pending_revision: u64 = 0,
    pending_since_ns: i128 = 0,
    dirty_bounce: bool = false,
    last_bounce_ms: f64 = 0.0,
    status: []const u8 = "IDLE",

    /// 64-bin normalized [0..1] waveform peaks computed once per bounce.
    master_peaks: [WAVE_BINS]f32 = .{0.0} ** WAVE_BINS,
    reverb_peaks: [WAVE_BINS]f32 = .{0.0} ** WAVE_BINS,
    stem_peaks: [MAX_STUDIO_STEMS][WAVE_BINS]f32 = [_][WAVE_BINS]f32{.{0.0} ** WAVE_BINS} ** MAX_STUDIO_STEMS,
    /// 64-bin normalized [0..1] preview of each stem's first active camera ride.
    ride_bins: [MAX_STUDIO_STEMS][WAVE_BINS]f32 = [_][WAVE_BINS]f32{.{0.0} ** WAVE_BINS} ** MAX_STUDIO_STEMS,

    pub fn init(allocator: std.mem.Allocator) LiveMix {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *LiveMix) void {
        if (self.solo_buf) |*sb| sb.deinit(self.allocator);
        if (self.bounced) |*b| b.deinit(self.allocator);
        self.solo_buf = null;
        self.bounced = null;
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

    /// Marks that `stage` changed; schedules a 150 ms debounced re-bounce.
    pub fn notifyStageRevision(self: *LiveMix, revision: u64, has_audio: bool) void {
        if (!has_audio) {
            if (self.bounced != null) {
                self.deinit();
                self.solo_mask = 0;
            }
            self.bounced_revision = revision;
            self.dirty_bounce = false;
            self.status = "NO AUDIO";
            return;
        }
        if (revision != self.bounced_revision and revision != self.pending_revision) {
            self.pending_revision = revision;
            self.pending_since_ns = std.time.nanoTimestamp();
            self.dirty_bounce = true;
            self.status = "BOUNCING";
        }
    }

    /// Executes the debounced bounce once 150 ms have elapsed (or immediately if `force == true`).
    /// Returns true if a new bounce landed.
    pub fn tick(
        self: *LiveMix,
        s: *const stage_mod.Stage,
        project_dir: []const u8,
        plane_aspect: f32,
        revision: u64,
        force: bool,
    ) bool {
        self.notifyStageRevision(revision, s.audio != null);
        if (s.audio == null) return false;
        if (!self.dirty_bounce and self.bounced != null and !force) return false;

        const now = std.time.nanoTimestamp();
        if (!force and self.bounced != null and (now - self.pending_since_ns) < 150 * std.time.ns_per_ms) {
            return false;
        }

        self.rebounceNow(s, project_dir, plane_aspect, revision) catch |err| {
            std.log.warn("Dolly Studio audio bounce failed: {}", .{err});
            self.dirty_bounce = false;
            self.bounced_revision = revision;
            self.status = "ERR";
            return false;
        };
        return true;
    }

    pub fn rebounceNow(
        self: *LiveMix,
        s: *const stage_mod.Stage,
        project_dir: []const u8,
        plane_aspect: f32,
        revision: u64,
    ) !void {
        if (s.audio == null) return;
        var timer = try std.time.Timer.start();
        var next = try mixer_mod.bounce(self.allocator, s, project_dir, plane_aspect, null);
        errdefer next.deinit(self.allocator);

        if (self.bounced) |*old| old.deinit(self.allocator);
        self.bounced = next;
        self.bounced_revision = revision;
        self.pending_revision = revision;
        self.dirty_bounce = false;
        self.last_bounce_ms = @as(f64, @floatFromInt(timer.read())) / 1_000_000.0;
        self.status = "SYNCED";

        // Clear any solo bits beyond new stem count
        const sc = self.bounced.?.stems.len;
        if (sc < MAX_STUDIO_STEMS) {
            const valid_mask: u16 = (@as(u16, 1) << @intCast(sc)) - 1;
            self.solo_mask &= valid_mask;
        }

        self.computePreviewBins();
        try self.rebuildSoloBuffer();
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
        if (self.solo_buf) |*old| old.deinit(self.allocator);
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
