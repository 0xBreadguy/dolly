const std = @import("std");
const posix = std.posix;

var tmp_counter = std.atomic.Value(u64).init(0);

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
    const st = posix.fstatat(posix.AT.FDCWD, path, posix.AT.SYMLINK_NOFOLLOW) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (posix.S.ISLNK(st.mode)) return error.SymlinkNotAllowed;
}

fn openDirNoFollowOrCreate(parent_fd: posix.fd_t, seg: []const u8) !posix.fd_t {
    const flags: posix.O = .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    };
    return posix.openat(parent_fd, seg, flags, 0) catch |err| switch (err) {
        error.FileNotFound => {
            posix.mkdirat(parent_fd, seg, 0o755) catch |mk_err| switch (mk_err) {
                error.PathAlreadyExists => {},
                else => return mk_err,
            };
            return posix.openat(parent_fd, seg, flags, 0) catch |re_err| switch (re_err) {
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
pub fn ensureSubdirNoSymlink(root_dir: []const u8, sub_parts: []const []const u8) !std.fs.Dir {
    var cur = try std.fs.cwd().openDir(root_dir, .{});
    errdefer cur.close();

    for (sub_parts) |seg| {
        if (!isSafePathSegment(seg)) return error.UnsafePathSegment;
        const next_fd = try openDirNoFollowOrCreate(cur.fd, seg);
        cur.close();
        cur = .{ .fd = next_fd };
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
    try rejectSymlinkPath(target_path);

    const proj_real = std.fs.cwd().realpathAlloc(allocator, project_dir) catch null;
    defer if (proj_real) |pr| allocator.free(pr);

    const rel_opt: ?[]const u8 = stripPrefixPath(target_path, project_dir) orelse
        (if (proj_real) |pr| stripPrefixPath(target_path, pr) else null);
    const rel = rel_opt orelse return;

    var segs = std.ArrayList([]const u8).init(allocator);
    defer segs.deinit();
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) return error.UnsafePathSegment;
        try segs.append(seg);
    }
    if (segs.items.len == 0) return;

    var cur = try std.fs.cwd().openDir(project_dir, .{});
    defer cur.close();

    for (segs.items[0 .. segs.items.len - 1]) |seg| {
        const st = posix.fstatat(cur.fd, seg, posix.AT.SYMLINK_NOFOLLOW) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        if (posix.S.ISLNK(st.mode)) return error.SymlinkNotAllowed;
        if (!posix.S.ISDIR(st.mode)) return error.NotDir;
        const next_fd = posix.openat(cur.fd, seg, .{
            .ACCMODE = .RDONLY,
            .DIRECTORY = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        }, 0) catch |err| switch (err) {
            error.SymLinkLoop, error.NotDir => return error.SymlinkNotAllowed,
            else => return err,
        };
        cur.close();
        cur = .{ .fd = next_fd };
    }

    const leaf = segs.items[segs.items.len - 1];
    const leaf_st = posix.fstatat(cur.fd, leaf, posix.AT.SYMLINK_NOFOLLOW) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (posix.S.ISLNK(leaf_st.mode)) return error.SymlinkNotAllowed;
}

/// Ensures `target_path`'s parent directory exists without traversing any symlink
/// under `project_dir`, and verifies `target_path` itself is not a symlink.
pub fn ensureParentUnderProjectNoSymlink(
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    target_path: []const u8,
) !void {
    try assertNoSymlinkUnderProject(allocator, project_dir, target_path);

    const proj_real = std.fs.cwd().realpathAlloc(allocator, project_dir) catch null;
    defer if (proj_real) |pr| allocator.free(pr);

    const rel_opt: ?[]const u8 = stripPrefixPath(target_path, project_dir) orelse
        (if (proj_real) |pr| stripPrefixPath(target_path, pr) else null);

    if (rel_opt) |rel| {
        var segs = std.ArrayList([]const u8).init(allocator);
        defer segs.deinit();
        var it = std.mem.splitScalar(u8, rel, '/');
        while (it.next()) |seg| {
            if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
            if (std.mem.eql(u8, seg, "..")) return error.UnsafePathSegment;
            try segs.append(seg);
        }
        if (segs.items.len > 1) {
            var d = try ensureSubdirNoSymlink(project_dir, segs.items[0 .. segs.items.len - 1]);
            d.close();
        }
        return;
    }

    if (std.fs.path.dirname(target_path)) |dir| {
        if (dir.len > 0) try std.fs.cwd().makePath(dir);
    }
}

/// Generates a unique temp filename inside `dir` and opens it exclusively (`O_CREAT | O_EXCL | O_NOFOLLOW`).
pub const ExclusiveTempFile = struct {
    dir: std.fs.Dir,
    file: std.fs.File,
    tmp_name_buf: [96]u8 = undefined,
    tmp_name_len: usize = 0,

    pub fn tmpName(self: *const ExclusiveTempFile) []const u8 {
        return self.tmp_name_buf[0..self.tmp_name_len];
    }

    pub fn cleanupUnfinished(self: *ExclusiveTempFile) void {
        self.file.close();
        posix.unlinkat(self.dir.fd, self.tmpName(), 0) catch {};
        self.dir.close();
    }

    pub fn commitRename(self: *ExclusiveTempFile, final_base: []const u8) !void {
        self.file.close();
        errdefer {
            posix.unlinkat(self.dir.fd, self.tmpName(), 0) catch {};
            self.dir.close();
        }
        try posix.renameat(self.dir.fd, self.tmpName(), self.dir.fd, final_base);
        self.dir.close();
    }
};

/// Opens a unique, exclusively created temp file (`O_CREAT | O_EXCL | O_NOFOLLOW`) in `path`'s
/// parent directory after verifying that `path` itself is not a symlink.
pub fn openExclusiveTempForPath(path: []const u8) !ExclusiveTempFile {
    try rejectSymlinkPath(path);

    const dir_name = std.fs.path.dirname(path) orelse ".";
    const base_name = std.fs.path.basename(path);
    if (!isSafePathSegment(base_name)) return error.UnsafePathSegment;

    var dir = try std.fs.cwd().openDir(dir_name, .{});
    errdefer dir.close();

    // Also verify `base_name` inside `dir` is not a symlink.
    if (posix.fstatat(dir.fd, base_name, posix.AT.SYMLINK_NOFOLLOW)) |st| {
        if (posix.S.ISLNK(st.mode)) return error.SymlinkNotAllowed;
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
        std.crypto.random.bytes(&rand_bytes);
        const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);
        const name = std.fmt.bufPrint(&res.tmp_name_buf, ".dolly-tmp-{x}-{s}", .{ seq, rand_hex }) catch unreachable;
        res.tmp_name_len = name.len;

        const fd = posix.openat(dir.fd, name, .{
            .ACCMODE = .WRONLY,
            .CREAT = true,
            .EXCL = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        }, 0o644) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        res.file = .{ .handle = fd };
        return res;
    }
    return error.TempFileCollision;
}

/// Atomically writes `bytes` to `path` via an exclusively created temp file (`O_EXCL | O_NOFOLLOW`),
/// rejecting any existing symlink at `path`.
pub fn writeFileAtomicNoSymlink(path: []const u8, bytes: []const u8) !void {
    const base_name = std.fs.path.basename(path);
    var tmp = try openExclusiveTempForPath(path);
    var committed = false;
    errdefer if (!committed) tmp.cleanupUnfinished();

    try tmp.file.writeAll(bytes);
    try tmp.commitRename(base_name);
    committed = true;
}

/// Generates an unpredictable filename stem suffix (`16` random hex chars) for temp paths
/// handed to external tools (`ffmpeg`, background export snapshots).
pub fn randomHex16() [16]u8 {
    var rand_bytes: [8]u8 = undefined;
    std.crypto.random.bytes(&rand_bytes);
    return std.fmt.bytesToHex(rand_bytes, .lower);
}
