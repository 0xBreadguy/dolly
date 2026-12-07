const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

var tmp_counter = std.atomic.Value(u64).init(0);
var process_io: ?std.Io = null;

pub fn setProcessIo(io: std.Io) void {
    process_io = io;
}

pub fn defaultIo() std.Io {
    if (comptime builtin.is_test) return std.testing.io;
    return process_io orelse std.Io.Threaded.global_single_threaded.io();
}

pub fn nowNs() i128 {
    return @intCast(std.Io.Clock.awake.now(defaultIo()).nanoseconds);
}

pub fn epochSec() i64 {
    return @intCast(@divFloor(std.Io.Clock.real.now(defaultIo()).nanoseconds, std.time.ns_per_s));
}

pub const Timer = struct {
    start_ts: std.Io.Timestamp,

    pub fn start() Timer {
        return .{ .start_ts = std.Io.Clock.awake.now(defaultIo()) };
    }

    pub fn readNs(self: *const Timer) u64 {
        const now_ts = std.Io.Clock.awake.now(defaultIo());
        const ns = self.start_ts.durationTo(now_ts).nanoseconds;
        return if (ns > 0) @intCast(ns) else 0;
    }

    pub fn readMs(self: *const Timer) f64 {
        return @as(f64, @floatFromInt(self.readNs())) / 1_000_000.0;
    }

    pub fn lapNs(self: *Timer) u64 {
        const now_ts = std.Io.Clock.awake.now(defaultIo());
        const ns = self.start_ts.durationTo(now_ts).nanoseconds;
        self.start_ts = now_ts;
        return if (ns > 0) @intCast(ns) else 0;
    }
};

/// Creates `path` and any missing parent directories, following existing symlinked
/// directory ancestors (such as macOS `/tmp -> private/tmp`) that make `createDirPath`
/// fail with `error.NotDir`.
pub fn ensureDirPath(path: []const u8) !void {
    if (path.len == 0 or std.mem.eql(u8, path, ".")) return;
    const io = defaultIo();
    if (std.Io.Dir.cwd().openDir(io, path, .{})) |dir_val| {
        var dir = dir_val;
        dir.close(io);
        return;
    } else |_| {}

    std.Io.Dir.cwd().createDirPath(io, path) catch |err| switch (err) {
        error.NotDir => {
            if (std.Io.Dir.path.dirname(path)) |parent| {
                if (parent.len > 0 and parent.len < path.len) {
                    try ensureDirPath(parent);
                }
            }
            std.Io.Dir.cwd().createDir(io, path, .default_dir) catch |mk_err| switch (mk_err) {
                error.PathAlreadyExists => {
                    var dir = try std.Io.Dir.cwd().openDir(io, path, .{});
                    dir.close(io);
                },
                else => return mk_err,
            };
        },
        else => return err,
    };
}

/// Returns true if `name` is safe as a single filename or directory segment
/// (non-empty, not `.` or `..`, and contains no path separators or NUL bytes).
pub fn isSafePathSegment(name: []const u8) bool {
    if (name.len == 0) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |c| {
        if (c == '/' or c == '\\' or c == 0) return false;
    }
    return true;
}

/// Returns `error.SymlinkNotAllowed` if `path` exists as a symbolic link (via lstat).
/// Succeeds if `path` is a regular file/directory or does not exist yet.
pub fn rejectSymlinkPath(path: []const u8) !void {
    const io = defaultIo();
    const st = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (st.kind == .sym_link) return error.SymlinkNotAllowed;
}

fn openDirNoFollowOrCreate(parent: std.Io.Dir, io: std.Io, seg: []const u8) !std.Io.Dir {
    return parent.openDir(io, seg, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => {
            parent.createDir(io, seg, .default_dir) catch |mk_err| switch (mk_err) {
                error.PathAlreadyExists => {},
                else => return mk_err,
            };
            return parent.openDir(io, seg, .{ .follow_symlinks = false }) catch |re_err| switch (re_err) {
                error.SymLinkLoop, error.NotDir => return error.SymlinkNotAllowed,
                else => return re_err,
            };
        },
        error.SymLinkLoop, error.NotDir => return error.SymlinkNotAllowed,
        else => return err,
    };
}

/// Walks `sub_parts` beneath `root_dir`, creating missing directories and
/// opening each component with `O_DIRECTORY | O_NOFOLLOW` so a project-controlled
/// symlink directory (e.g. `out -> /tmp`, `frames -> ../../.ssh`) is rejected.
pub fn ensureSubdirNoSymlink(root_dir: []const u8, sub_parts: []const []const u8) !std.Io.Dir {
    const io = defaultIo();
    var cur = try std.Io.Dir.cwd().openDir(io, root_dir, .{});
    errdefer cur.close(io);

    for (sub_parts) |seg| {
        if (!isSafePathSegment(seg)) return error.UnsafePathSegment;
        const next = try openDirNoFollowOrCreate(cur, io, seg);
        cur.close(io);
        cur = next;
    }
    return cur;
}

fn stripPrefixPath(path: []const u8, prefix: []const u8) ?[]const u8 {
    var p = prefix;
    while (p.len > 1 and p[p.len - 1] == '/') : (p.len -= 1) {}
    if (p.len == 0) return null;
    if (!std.mem.startsWith(u8, path, p)) return null;
    if (path.len == p.len) return "";
    if (path[p.len] == '/') return path[p.len + 1 ..];
    if (p.len == 1 and p[0] == '/') return path[1..];
    return null;
}

/// Verifies that `target_path` itself is not a symlink, and if `target_path` lies
/// beneath `project_dir`, walks every existing parent component from `project_dir`
/// with `O_NOFOLLOW` so symlinked project directories cannot redirect writes outside.
pub fn assertNoSymlinkUnderProject(
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    target_path: []const u8,
) !void {
    const io = defaultIo();
    try rejectSymlinkPath(target_path);

    const proj_real = std.Io.Dir.cwd().realPathFileAlloc(io, project_dir, allocator) catch null;
    defer if (proj_real) |pr| allocator.free(pr);

    const rel_opt: ?[]const u8 = stripPrefixPath(target_path, project_dir) orelse
        (if (proj_real) |pr| stripPrefixPath(target_path, pr) else null);
    const rel = rel_opt orelse return;

    var segs: std.ArrayList([]const u8) = .empty;
    defer segs.deinit(allocator);
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) return error.UnsafePathSegment;
        try segs.append(allocator, seg);
    }
    if (segs.items.len == 0) return;

    var cur = try std.Io.Dir.cwd().openDir(io, project_dir, .{});
    defer cur.close(io);

    for (segs.items[0 .. segs.items.len - 1]) |seg| {
        const st = cur.statFile(io, seg, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        if (st.kind == .sym_link) return error.SymlinkNotAllowed;
        if (st.kind != .directory) return error.NotDir;
        const next = cur.openDir(io, seg, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.SymLinkLoop, error.NotDir => return error.SymlinkNotAllowed,
            else => return err,
        };
        cur.close(io);
        cur = next;
    }

    const leaf = segs.items[segs.items.len - 1];
    const leaf_st = cur.statFile(io, leaf, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (leaf_st.kind == .sym_link) return error.SymlinkNotAllowed;
}

/// Ensures `target_path`'s parent directory exists without traversing any symlink
/// under `project_dir`, and verifies `target_path` itself is not a symlink.
pub fn ensureParentUnderProjectNoSymlink(
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    target_path: []const u8,
) !void {
    const io = defaultIo();
    try assertNoSymlinkUnderProject(allocator, project_dir, target_path);

    const proj_real = std.Io.Dir.cwd().realPathFileAlloc(io, project_dir, allocator) catch null;
    defer if (proj_real) |pr| allocator.free(pr);

    const rel_opt: ?[]const u8 = stripPrefixPath(target_path, project_dir) orelse
        (if (proj_real) |pr| stripPrefixPath(target_path, pr) else null);

    if (rel_opt) |rel| {
        var segs: std.ArrayList([]const u8) = .empty;
        defer segs.deinit(allocator);
        var it = std.mem.splitScalar(u8, rel, '/');
        while (it.next()) |seg| {
            if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
            if (std.mem.eql(u8, seg, "..")) return error.UnsafePathSegment;
            try segs.append(allocator, seg);
        }
        if (segs.items.len > 1) {
            var d = try ensureSubdirNoSymlink(project_dir, segs.items[0 .. segs.items.len - 1]);
            d.close(io);
        }
        return;
    }

    if (std.Io.Dir.path.dirname(target_path)) |dir| {
        try ensureDirPath(dir);
    }
}

/// Generates a unique temp filename inside `dir` and opens it exclusively (`O_CREAT | O_EXCL | O_NOFOLLOW`).
pub const ExclusiveTempFile = struct {
    dir: std.Io.Dir,
    file: std.Io.File,
    tmp_name_buf: [96]u8 = undefined,
    tmp_name_len: usize = 0,

    pub fn tmpName(self: *const ExclusiveTempFile) []const u8 {
        return self.tmp_name_buf[0..self.tmp_name_len];
    }

    pub fn cleanupUnfinished(self: *ExclusiveTempFile) void {
        const io = defaultIo();
        self.file.close(io);
        self.dir.deleteFile(io, self.tmpName()) catch {};
        self.dir.close(io);
    }

    pub fn commitRename(self: *ExclusiveTempFile, final_base: []const u8) !void {
        const io = defaultIo();
        self.file.close(io);
        errdefer {
            self.dir.deleteFile(io, self.tmpName()) catch {};
            self.dir.close(io);
        }
        try self.dir.rename(self.tmpName(), self.dir, final_base, io);
        self.dir.close(io);
    }
};

/// Opens a unique, exclusively created temp file (`O_CREAT | O_EXCL | O_NOFOLLOW`) in `path`'s
/// parent directory after verifying that `path` itself is not a symlink.
pub fn openExclusiveTempForPath(path: []const u8) !ExclusiveTempFile {
    const io = defaultIo();
    try rejectSymlinkPath(path);

    const dir_name = std.Io.Dir.path.dirname(path) orelse ".";
    const base_name = std.Io.Dir.path.basename(path);
    if (!isSafePathSegment(base_name)) return error.UnsafePathSegment;

    var dir = try std.Io.Dir.cwd().openDir(io, dir_name, .{});
    errdefer dir.close(io);

    // Also verify `base_name` inside `dir` is not a symlink.
    if (dir.statFile(io, base_name, .{ .follow_symlinks = false })) |st| {
        if (st.kind == .sym_link) return error.SymlinkNotAllowed;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    var res = ExclusiveTempFile{
        .dir = dir,
        .file = undefined,
    };

    var attempt: usize = 0;
    while (attempt < 32) : (attempt += 1) {
        const seq = tmp_counter.fetchAdd(1, .monotonic);
        var rand_bytes: [8]u8 = undefined;
        io.random(&rand_bytes);
        const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);
        const name = std.fmt.bufPrint(&res.tmp_name_buf, ".dolly-tmp-{x}-{s}", .{ seq, rand_hex }) catch unreachable;
        res.tmp_name_len = name.len;

        const fd = posix.openat(dir.handle, name, .{
            .ACCMODE = .WRONLY,
            .CREAT = true,
            .EXCL = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        }, 0o644) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        res.file = .{ .handle = fd, .flags = .{ .nonblocking = false } };
        return res;
    }
    return error.TempFileCollision;
}

/// Atomically writes `bytes` to `path` via an exclusively created temp file (`O_EXCL | O_NOFOLLOW`),
/// rejecting any existing symlink at `path`.
pub fn writeFileAtomicNoSymlink(path: []const u8, bytes: []const u8) !void {
    const io = defaultIo();
    const base_name = std.Io.Dir.path.basename(path);
    var tmp = try openExclusiveTempForPath(path);
    var committed = false;
    errdefer if (!committed) tmp.cleanupUnfinished();

    try tmp.file.writeStreamingAll(io, bytes);
    try tmp.commitRename(base_name);
    committed = true;
}

/// Generates an unpredictable filename stem suffix (`16` random hex chars) for temp paths
/// handed to external tools (`ffmpeg`, background export snapshots).
pub fn randomHex16() [16]u8 {
    var rand_bytes: [8]u8 = undefined;
    defaultIo().random(&rand_bytes);
    return std.fmt.bytesToHex(rand_bytes, .lower);
}
