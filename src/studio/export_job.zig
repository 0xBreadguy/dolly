//! Background export for the studio.
//!
//! Pressing Export must not freeze the window, so the render does not run in the studio's
//! process at all: this starts `dolly render` as a child process, reads its progress lines,
//! and reports the result. A separate process gets its own GL context, can be cancelled by
//! signalling it, and renders from a snapshot of the stage taken when Export was pressed, so
//! edits made while it runs never reach the file being written.
//!
//! The file is rendered under a temporary name and only moved to its final name when the
//! render succeeds. A failed or cancelled export leaves any earlier export untouched.
const std = @import("std");
const safe_fs = @import("../project/safe_fs.zig");

pub const PROGRESS_PREFIX = "@@dolly-export ";

pub const Phase = enum(u8) {
    idle,
    starting,
    audio,
    frames,
    encode,
    verify,
    done,
    failed,
    cancelled,

    pub fn isRunning(self: Phase) bool {
        return switch (self) {
            .starting, .audio, .frames, .encode, .verify => true,
            .idle, .done, .failed, .cancelled => false,
        };
    }
};

pub const CueLine = struct {
    id_buf: [48]u8 = undefined,
    id_len: usize = 0,
    kind_buf: [24]u8 = undefined,
    kind_len: usize = 0,
    delta_ms: ?f64 = null,
    tol_ms: f64 = 0.0,
    passed: bool = false,

    pub fn id(self: *const CueLine) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    pub fn kind(self: *const CueLine) []const u8 {
        return self.kind_buf[0..self.kind_len];
    }
};

pub const MAX_CUES: usize = 16;

pub const Result = struct {
    /// True when a cue report was produced (the project has cues).
    has_report: bool = false,
    all_passed: bool = true,
    cues: [MAX_CUES]CueLine = @splat(.{}),
    cue_count: usize = 0,
    has_loudness: bool = false,
    integrated_lufs: f64 = 0.0,
    true_peak_dbtp: f64 = 0.0,
    loudness_passed: bool = true,
};

/// The parts of `verify-cues.json` the export panel shows.
const ReportJson = struct {
    ok: bool = false,
    loudness: ?struct {
        integrated_lufs: f64 = 0.0,
        true_peak_dbtp: f64 = 0.0,
        passed: bool = true,
    } = null,
    cues: []const struct {
        id: []const u8 = "",
        kind: []const u8 = "",
        delta_ms: ?f64 = null,
        tol_ms: f64 = 0.0,
        passed: bool = false,
    } = &.{},
};

/// Reads one progress line. Returns null for anything that is not a progress line.
pub fn parseProgressLine(line: []const u8) ?struct { phase: Phase, frame: u64, total: u64 } {
    if (!std.mem.startsWith(u8, line, PROGRESS_PREFIX)) return null;
    var phase: ?Phase = null;
    var frame: u64 = 0;
    var total: u64 = 0;
    var it = std.mem.tokenizeScalar(u8, line[PROGRESS_PREFIX.len..], ' ');
    while (it.next()) |tok| {
        const eq = std.mem.findScalar(u8, tok, '=') orelse continue;
        const key = tok[0..eq];
        const val = std.mem.trim(u8, tok[eq + 1 ..], "\r\n");
        if (std.mem.eql(u8, key, "stage")) {
            phase = std.meta.stringToEnum(Phase, val);
        } else if (std.mem.eql(u8, key, "frame")) {
            frame = std.fmt.parseInt(u64, val, 10) catch 0;
        } else if (std.mem.eql(u8, key, "total")) {
            total = std.fmt.parseInt(u64, val, 10) catch 0;
        }
    }
    const p = phase orelse return null;
    return .{ .phase = p, .frame = frame, .total = total };
}

/// Fills `out` from the text of a `verify-cues.json` report.
pub fn parseReport(allocator: std.mem.Allocator, json_text: []const u8, out: *Result) !void {
    const parsed = try std.json.parseFromSlice(ReportJson, allocator, json_text, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const rep = parsed.value;

    out.has_report = true;
    out.all_passed = rep.ok;
    out.cue_count = @min(rep.cues.len, MAX_CUES);
    for (0..out.cue_count) |i| {
        const src = rep.cues[i];
        var line = CueLine{ .delta_ms = src.delta_ms, .tol_ms = src.tol_ms, .passed = src.passed };
        line.id_len = @min(src.id.len, line.id_buf.len);
        @memcpy(line.id_buf[0..line.id_len], src.id[0..line.id_len]);
        line.kind_len = @min(src.kind.len, line.kind_buf.len);
        @memcpy(line.kind_buf[0..line.kind_len], src.kind[0..line.kind_len]);
        out.cues[i] = line;
    }
    if (rep.loudness) |l| {
        out.has_loudness = true;
        out.integrated_lufs = l.integrated_lufs;
        out.true_peak_dbtp = l.true_peak_dbtp;
        out.loudness_passed = l.passed;
    }
}

pub const ExportJob = struct {
    allocator: std.mem.Allocator,

    phase: std.atomic.Value(u8) = std.atomic.Value(u8).init(@backingInt(Phase.idle)),
    frame: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    total: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    child_pid: std.atomic.Value(i32) = std.atomic.Value(i32).init(0),
    cancel_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Set by the worker when it has finished; the UI thread then joins it in `poll`.
    worker_finished: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    thread: ?std.Thread = null,
    /// Program to run instead of this executable. Tests set it, because their own isn't `dolly`.
    renderer_exe: ?[]const u8 = null,

    // Owned paths for the running or last export.
    project_dir: ?[]u8 = null,
    out_path: ?[]u8 = null,
    tmp_path: ?[]u8 = null,
    snapshot_path: ?[]u8 = null,
    report_path: ?[]u8 = null,

    /// Wall-clock time Export was pressed (seconds since the epoch), for "as it was at 14:31".
    started_epoch_sec: i64 = 0,
    /// Monotonic start of the frame phase, for the time-left estimate.
    frames_started_ns: i128 = 0,
    first_frame_seen: u64 = 0,

    mutex: std.Io.Mutex = .init,
    /// Last lines the child wrote to stderr, shown when an export fails.
    err_buf: [512]u8 = undefined,
    err_len: usize = 0,
    /// The frame the render had reached when it failed.
    failed_frame: u64 = 0,

    result: Result = .{},

    pub fn init(allocator: std.mem.Allocator) ExportJob {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ExportJob) void {
        self.cancel();
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        self.freePaths();
    }

    fn freePaths(self: *ExportJob) void {
        inline for (.{ "project_dir", "out_path", "tmp_path", "snapshot_path", "report_path" }) |name| {
            if (@field(self, name)) |p| self.allocator.free(p);
            @field(self, name) = null;
        }
    }

    pub fn getPhase(self: *const ExportJob) Phase {
        return @fromBackingInt(@intCast(self.phase.load(.acquire)));
    }

    fn setPhase(self: *ExportJob, p: Phase) void {
        self.phase.store(@backingInt(p), .release);
    }

    pub fn isRunning(self: *const ExportJob) bool {
        return self.getPhase().isRunning();
    }

    /// 0..1 across the whole export. Frames are nearly all of the time, so they get 96%.
    pub fn fraction(self: *const ExportJob) f32 {
        return switch (self.getPhase()) {
            .idle, .starting, .audio => 0.0,
            .frames => blk: {
                const t = self.total.load(.acquire);
                if (t == 0) break :blk 0.0;
                const f = @as(f32, @floatFromInt(self.frame.load(.acquire))) / @as(f32, @floatFromInt(t));
                break :blk std.math.clamp(f, 0.0, 1.0) * 0.96;
            },
            .encode => 0.97,
            .verify => 0.985,
            .done => 1.0,
            .failed, .cancelled => 0.0,
        };
    }

    /// Fraction of the frames rendered so far (0..1), for the fill along the timeline ruler.
    pub fn frameFraction(self: *const ExportJob) f32 {
        const t = self.total.load(.acquire);
        if (t == 0) return 0.0;
        return switch (self.getPhase()) {
            .frames => std.math.clamp(@as(f32, @floatFromInt(self.frame.load(.acquire))) / @as(f32, @floatFromInt(t)), 0.0, 1.0),
            .encode, .verify, .done => 1.0,
            else => 0.0,
        };
    }

    /// Seconds left in the frame phase, estimated from the frames rendered so far.
    pub fn secondsLeft(self: *const ExportJob) ?f64 {
        if (self.getPhase() != .frames) return null;
        const f = self.frame.load(.acquire);
        const t = self.total.load(.acquire);
        if (f <= self.first_frame_seen + 4 or t == 0 or self.frames_started_ns == 0) return null;
        const elapsed = @as(f64, @floatFromInt(safe_fs.nowNs() - self.frames_started_ns)) / 1e9;
        const done_frames: f64 = @floatFromInt(f - self.first_frame_seen);
        if (done_frames < 1.0 or elapsed <= 0.0) return null;
        const per_frame = elapsed / done_frames;
        return per_frame * @as(f64, @floatFromInt(t - @min(t, f)));
    }

    pub fn errorText(self: *ExportJob, buf: []u8) []const u8 {
        const io = safe_fs.defaultIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const n = @min(buf.len, self.err_len);
        @memcpy(buf[0..n], self.err_buf[0..n]);
        return buf[0..n];
    }

    /// Starts an export of `stage_json` (the stage as it is right now) to `<project>/out/<file_name>`.
    pub fn start(self: *ExportJob, project_dir: []const u8, file_name: []const u8, stage_json: []const u8) !void {
        if (self.isRunning()) return error.ExportAlreadyRunning;
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        self.freePaths();

        const io = safe_fs.defaultIo();
        const a = self.allocator;
        if (!safe_fs.isSafePathSegment(file_name)) return error.UnsafePathSegment;
        var out_dir_handle = try safe_fs.ensureSubdirNoSymlink(project_dir, &.{"out"});
        out_dir_handle.close(io);
        const out_dir = try std.Io.Dir.path.join(a, &.{ project_dir, "out" });
        defer a.free(out_dir);

        self.project_dir = try a.dupe(u8, project_dir);
        self.out_path = try std.Io.Dir.path.join(a, &.{ out_dir, file_name });
        const ext = std.Io.Dir.path.extension(file_name);
        const stem = file_name[0 .. file_name.len - ext.len];
        const rand_hex = safe_fs.randomHex16();
        const tmp_name = try std.fmt.allocPrint(a, "{s}.rendering-{s}{s}", .{ stem, rand_hex, ext });
        defer a.free(tmp_name);
        self.tmp_path = try std.Io.Dir.path.join(a, &.{ out_dir, tmp_name });
        const snap_name = try std.fmt.allocPrint(a, ".export-stage-{s}.json", .{rand_hex});
        defer a.free(snap_name);
        self.snapshot_path = try std.Io.Dir.path.join(a, &.{ out_dir, snap_name });
        self.report_path = try std.Io.Dir.path.join(a, &.{ out_dir, "verify-cues.json" });

        try safe_fs.rejectSymlinkPath(self.out_path.?);
        try safe_fs.rejectSymlinkPath(self.report_path.?);
        try safe_fs.rejectSymlinkPath(self.tmp_path.?);
        try safe_fs.rejectSymlinkPath(self.snapshot_path.?);

        // A stale report from an earlier export must not be read back as this one's result.
        std.Io.Dir.cwd().deleteFile(io, self.report_path.?) catch {};
        std.Io.Dir.cwd().deleteFile(io, self.tmp_path.?) catch {};
        try safe_fs.writeFileAtomicNoSymlink(self.snapshot_path.?, stage_json);

        self.result = .{};
        self.err_len = 0;
        self.failed_frame = 0;
        self.frame.store(0, .release);
        self.total.store(0, .release);
        self.child_pid.store(0, .release);
        self.cancel_requested.store(false, .release);
        self.worker_finished.store(false, .release);
        self.frames_started_ns = 0;
        self.first_frame_seen = 0;
        self.started_epoch_sec = safe_fs.epochSec();
        self.setPhase(.starting);

        self.thread = std.Thread.spawn(.{}, workerMain, .{self}) catch |err| {
            self.setPhase(.failed);
            self.setError("Could not start the export.");
            return err;
        };
    }

    /// True between pressing Cancel and the export actually stopping.
    pub fn isCancelling(self: *const ExportJob) bool {
        return self.isRunning() and self.cancel_requested.load(.acquire);
    }

    /// Asks a running export to stop. Returns at once; `poll` reports `.cancelled` when it has.
    pub fn cancel(self: *ExportJob) void {
        if (!self.isRunning()) return;
        self.cancel_requested.store(true, .release);
        const pid = self.child_pid.load(.acquire);
        if (pid > 0) std.posix.kill(@intCast(pid), .TERM) catch {};
    }

    /// Call once per UI frame. Joins the worker when it has finished and loads the cue report.
    /// Returns true on the frame the export reaches an end state.
    pub fn poll(self: *ExportJob) bool {
        if (!self.worker_finished.load(.acquire)) return false;
        const t = self.thread orelse return false;
        t.join();
        self.thread = null;
        self.worker_finished.store(false, .release);

        if (self.getPhase() == .done) self.loadReport();
        return true;
    }

    /// Clears a finished, failed or cancelled export back to idle.
    pub fn reset(self: *ExportJob) void {
        if (self.isRunning()) return;
        self.setPhase(.idle);
    }

    fn loadReport(self: *ExportJob) void {
        const path = self.report_path orelse return;
        const text = std.Io.Dir.cwd().readFileAlloc(safe_fs.defaultIo(), path, self.allocator, .limited(4 * 1024 * 1024)) catch return;
        defer self.allocator.free(text);
        parseReport(self.allocator, text, &self.result) catch {};
    }

    fn setError(self: *ExportJob, msg: []const u8) void {
        const io = safe_fs.defaultIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const n = @min(msg.len, self.err_buf.len);
        @memcpy(self.err_buf[0..n], msg[0..n]);
        self.err_len = n;
    }

    /// Keeps the tail of the child's stderr: the last complete line is the useful one.
    fn appendStderr(self: *ExportJob, chunk: []const u8) void {
        const io = safe_fs.defaultIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (chunk.len >= self.err_buf.len) {
            @memcpy(self.err_buf[0..], chunk[chunk.len - self.err_buf.len ..]);
            self.err_len = self.err_buf.len;
            return;
        }
        if (self.err_len + chunk.len > self.err_buf.len) {
            const drop = self.err_len + chunk.len - self.err_buf.len;
            std.mem.copyForwards(u8, self.err_buf[0 .. self.err_len - drop], self.err_buf[drop..self.err_len]);
            self.err_len -= drop;
        }
        @memcpy(self.err_buf[self.err_len .. self.err_len + chunk.len], chunk);
        self.err_len += chunk.len;
    }

    fn handleLine(self: *ExportJob, line: []const u8) void {
        const p = parseProgressLine(line) orelse return;
        switch (p.phase) {
            .frames => {
                if (self.frames_started_ns == 0) {
                    self.frames_started_ns = safe_fs.nowNs();
                    self.first_frame_seen = p.frame;
                }
                self.total.store(p.total, .release);
                self.frame.store(p.frame, .release);
                self.setPhase(.frames);
            },
            .audio, .encode, .verify => {
                if (p.total > 0) self.total.store(p.total, .release);
                self.setPhase(p.phase);
            },
            // `done` is confirmed by the exit code, not by this line.
            else => {},
        }
    }

    fn workerMain(self: *ExportJob) void {
        const io = safe_fs.defaultIo();
        defer self.worker_finished.store(true, .release);
        self.runChild() catch |err| {
            if (self.cancel_requested.load(.acquire)) {
                self.setPhase(.cancelled);
            } else {
                var buf: [96]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, "Could not run the export ({s}).", .{@errorName(err)}) catch "Could not run the export.";
                if (self.err_len == 0) self.setError(msg);
                self.failed_frame = self.frame.load(.acquire);
                self.setPhase(.failed);
            }
            if (self.tmp_path) |p| std.Io.Dir.cwd().deleteFile(io, p) catch {};
        };
        if (self.snapshot_path) |p| std.Io.Dir.cwd().deleteFile(io, p) catch {};
    }

    /// The checks ran on the temporary file, so the saved report names it. Now that the film
    /// has its real name, make the report name that instead.
    fn pointReportAtFinalFile(self: *ExportJob, a: std.mem.Allocator) void {
        const path = self.report_path orelse return;
        const text = std.Io.Dir.cwd().readFileAlloc(safe_fs.defaultIo(), path, a, .limited(4 * 1024 * 1024)) catch return;
        const fixed = std.mem.replaceOwned(u8, a, text, self.tmp_path.?, self.out_path.?) catch return;
        if (std.mem.eql(u8, text, fixed)) return;
        safe_fs.writeFileAtomicNoSymlink(path, fixed) catch {};
    }

    fn runChild(self: *ExportJob) !void {
        const io = safe_fs.defaultIo();
        // The worker allocates from its own arena so it never shares the UI thread's allocator.
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const exe = self.renderer_exe orelse try std.process.executablePathAlloc(io, a);
        const argv = [_][]const u8{
            exe,                "render",
            self.project_dir.?, "--4k",
            "--out",            self.tmp_path.?,
            "--stage-file",     self.snapshot_path.?,
            // `--out` is private to this job, so a film that misses a cue can still be offered.
            "--progress",       "--publish-on-verify-fail",
        };

        var child = try std.process.spawn(io, .{
            .argv = &argv,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        if (child.id) |pid| {
            self.child_pid.store(@intCast(pid), .release);
            // Cancel may have been pressed before the child existed.
            if (self.cancel_requested.load(.acquire)) std.posix.kill(pid, .TERM) catch {};
        }

        var fds = [_]std.posix.pollfd{
            .{ .fd = child.stdout.?.handle, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = child.stderr.?.handle, .events = std.posix.POLL.IN, .revents = 0 },
        };
        var line_buf: [512]u8 = undefined;
        var line_len: usize = 0;
        var open_count: usize = 2;
        var read_buf: [1024]u8 = undefined;

        while (open_count > 0) {
            // Once cancelled, stop listening. The encoder the renderer started can hold these
            // pipes open for a few more seconds while it winds down, and there is nothing
            // left to hear.
            if (self.cancel_requested.load(.acquire)) break;
            _ = std.posix.poll(&fds, 250) catch break;
            for (&fds, 0..) |*pfd, which| {
                if (pfd.fd < 0) continue;
                if (pfd.revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR) == 0) continue;
                const n = std.posix.read(pfd.fd, &read_buf) catch 0;
                if (n == 0) {
                    pfd.fd = -1;
                    open_count -= 1;
                    continue;
                }
                if (which == 1) {
                    self.appendStderr(read_buf[0..n]);
                    continue;
                }
                for (read_buf[0..n]) |ch| {
                    if (ch == '\n') {
                        self.handleLine(line_buf[0..line_len]);
                        line_len = 0;
                    } else if (line_len < line_buf.len) {
                        line_buf[line_len] = ch;
                        line_len += 1;
                    }
                }
            }
        }

        const term = try child.wait(io);
        self.child_pid.store(0, .release);

        if (self.cancel_requested.load(.acquire)) {
            std.Io.Dir.cwd().deleteFile(io, self.tmp_path.?) catch {};
            self.setPhase(.cancelled);
            return;
        }

        const code: u32 = switch (term) {
            .exited => |c| c,
            else => 255,
        };
        // Exit code 1 with a cue report means the film was written but a cue missed its mark.
        const report_exists = if (std.Io.Dir.cwd().access(io, self.report_path.?, .{})) |_| true else |_| false;
        const film_exists = if (std.Io.Dir.cwd().access(io, self.tmp_path.?, .{})) |_| true else |_| false;
        if (film_exists and (code == 0 or (code == 1 and report_exists))) {
            try std.Io.Dir.cwd().rename(self.tmp_path.?, std.Io.Dir.cwd(), self.out_path.?, io);
            if (report_exists) self.pointReportAtFinalFile(a);
            self.setPhase(.done);
            return;
        }

        self.failed_frame = self.frame.load(.acquire);
        if (self.err_len == 0) self.setError("The renderer stopped without saying why.");
        std.Io.Dir.cwd().deleteFile(io, self.tmp_path.?) catch {};
        self.setPhase(.failed);
    }
};
