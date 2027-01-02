//! Adobe/Resolve `.cube` 3D LUTs: a strict CPU parser, and the `GL_TEXTURE_3D` that Pass 4 samples.

const std = @import("std");
const safe_fs = @import("../project/safe_fs.zig");
const stage_mod = @import("../project/stage.zig");
const gl = @import("gl.zig").c;

pub const MIN_SIZE: u32 = 2;
pub const MAX_SIZE: u32 = 65;
/// A 65-point cube is 274,625 lines. This leaves over 100 bytes for each.
pub const MAX_FILE_BYTES: usize = 32 * 1024 * 1024;
/// Largest finite half float, the texture's component type.
const MAX_VALUE: f32 = 65504.0;

const GL_TEXTURE_3D: gl.GLenum = 0x806F;
const GL_TEXTURE_WRAP_R: gl.GLenum = 0x8072;
const GL_RGB16F: gl.GLint = 0x881B;

// Core in both OpenGL 4.1 and GLES 3.0, but missing from Kiln's bindings.
extern "c" fn glTexImage3D(
    target: gl.GLenum,
    level: gl.GLint,
    internalformat: gl.GLint,
    width: gl.GLsizei,
    height: gl.GLsizei,
    depth: gl.GLsizei,
    border: gl.GLint,
    format: gl.GLenum,
    @"type": gl.GLenum,
    pixels: ?*const anyopaque,
) void;

pub const Cube = struct {
    size: u32,
    domain_min: [3]f32 = .{ 0.0, 0.0, 0.0 },
    domain_max: [3]f32 = .{ 1.0, 1.0, 1.0 },
    /// `size^3` entries with red varying fastest, as in the file and in `glTexImage3D`.
    rgb: [][3]f32,

    pub fn deinit(self: *Cube, allocator: std.mem.Allocator) void {
        allocator.free(self.rgb);
        self.* = undefined;
    }
};

const Tokens = std.mem.TokenIterator(u8, .any);

/// Plain decimal only. `parseFloat` alone would also take hex and `1_0`.
fn parseNumber(tok: []const u8) !f32 {
    const v = std.fmt.parseFloat(f32, tok) catch return error.InvalidLutNumber;
    if (!std.math.isFinite(v) or @abs(v) > MAX_VALUE) return error.NonFiniteLutValue;
    for (tok) |ch| switch (ch) {
        '0'...'9', '+', '-', '.', 'e', 'E' => {},
        else => return error.InvalidLutNumber,
    };
    return v;
}

/// The next `n` numbers of a line, which must hold nothing else.
fn parseNumbers(comptime n: usize, toks: *Tokens) ![n]f32 {
    var out: [n]f32 = undefined;
    for (&out) |*v| v.* = try parseNumber(toks.next() orelse return error.InvalidLutLine);
    if (toks.next() != null) return error.InvalidLutLine;
    return out;
}

/// Parses `.cube` text. Comments, blank lines and `TITLE` are ignored; 1D LUTs, unknown keywords,
/// keywords after the table, non-finite values and a wrong number of entries are errors.
pub fn parse(allocator: std.mem.Allocator, text: []const u8) !Cube {
    var cube = Cube{ .size = 0, .rgb = &.{} };
    errdefer allocator.free(cube.rgb);
    var filled: usize = 0;

    const body = if (std.mem.startsWith(u8, text, "\xEF\xBB\xBF")) text[3..] else text;
    var lines = std.mem.tokenizeAny(u8, body, "\r\n");
    while (lines.next()) |line| {
        var toks = std.mem.tokenizeAny(u8, line, " \t");
        const first = toks.peek() orelse continue;
        if (first[0] == '#') continue;
        if (!std.ascii.isAlphabetic(first[0])) {
            if (cube.size == 0) return error.MissingLutSize;
            if (filled == cube.rgb.len) return error.LutEntryCountMismatch;
            cube.rgb[filled] = try parseNumbers(3, &toks);
            filled += 1;
            continue;
        }
        if (filled > 0) return error.InvalidLutLine;
        _ = toks.next();
        if (std.mem.eql(u8, first, "TITLE")) {
            continue;
        } else if (std.mem.eql(u8, first, "LUT_3D_SIZE")) {
            if (cube.size != 0) return error.InvalidLutLine;
            const n = stage_mod.parseStrictUnsigned(u32, toks.next() orelse "") orelse return error.InvalidLutSize;
            if (toks.next() != null or n < MIN_SIZE or n > MAX_SIZE) return error.InvalidLutSize;
            cube.rgb = try allocator.alloc([3]f32, @as(usize, n) * n * n);
            cube.size = n;
        } else if (std.mem.eql(u8, first, "DOMAIN_MIN")) {
            cube.domain_min = try parseNumbers(3, &toks);
        } else if (std.mem.eql(u8, first, "DOMAIN_MAX")) {
            cube.domain_max = try parseNumbers(3, &toks);
        } else if (std.mem.eql(u8, first, "LUT_3D_INPUT_RANGE")) {
            // DaVinci Resolve's spelling of the domain, one range for all channels.
            const range = try parseNumbers(2, &toks);
            cube.domain_min = @splat(range[0]);
            cube.domain_max = @splat(range[1]);
        } else if (std.mem.eql(u8, first, "LUT_1D_SIZE")) {
            return error.Unsupported1dLut;
        } else {
            return error.InvalidLutLine;
        }
    }
    if (cube.size == 0) return error.MissingLutSize;
    if (filled != cube.rgb.len) return error.LutEntryCountMismatch;
    for (cube.domain_min, cube.domain_max) |lo, hi| if (!(hi > lo)) return error.InvalidLutDomain;
    return cube;
}

/// Reads `rel_path` below `project_dir`, refusing paths and symlinks that lead out of it.
pub fn readProjectFile(allocator: std.mem.Allocator, project_dir: []const u8, rel_path: []const u8) ![]u8 {
    if (!stage_mod.isProjectRelativePath(rel_path)) return error.InvalidLutPath;
    const full = try std.Io.Dir.path.join(allocator, &.{ project_dir, rel_path });
    defer allocator.free(full);
    try safe_fs.assertNoSymlinkUnderProject(allocator, project_dir, full);
    return std.Io.Dir.cwd().readFileAlloc(safe_fs.defaultIo(), full, allocator, .limited(MAX_FILE_BYTES));
}

/// A parsed LUT on the GPU, plus what the render caches need to recognize it.
pub const LutTexture = struct {
    id: gl.GLuint,
    size: u32,
    domain_min: [3]f32,
    domain_max: [3]f32,
    /// SHA-256 of the `.cube` file.
    sha256: [32]u8,

    pub fn load(allocator: std.mem.Allocator, project_dir: []const u8, rel_path: []const u8) !LutTexture {
        return loadFile(allocator, project_dir, rel_path) catch |err| {
            std.log.warn("Can't use film LUT '{s}': {s}", .{ rel_path, @errorName(err) });
            return err;
        };
    }

    fn loadFile(allocator: std.mem.Allocator, project_dir: []const u8, rel_path: []const u8) !LutTexture {
        const text = try readProjectFile(allocator, project_dir, rel_path);
        defer allocator.free(text);
        var cube = try parse(allocator, text);
        defer cube.deinit(allocator);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
        return upload(&cube, digest);
    }

    fn upload(cube: *const Cube, sha256: [32]u8) LutTexture {
        const n: gl.GLsizei = @intCast(cube.size);
        var id: gl.GLuint = 0;
        gl.glGenTextures(1, &id);
        gl.glBindTexture(GL_TEXTURE_3D, id);
        gl.glPixelStorei(gl.GL_UNPACK_ALIGNMENT, 4);
        glTexImage3D(GL_TEXTURE_3D, 0, GL_RGB16F, n, n, n, 0, gl.GL_RGB, gl.GL_FLOAT, cube.rgb.ptr);
        gl.glTexParameteri(GL_TEXTURE_3D, gl.GL_TEXTURE_MIN_FILTER, gl.GL_LINEAR);
        gl.glTexParameteri(GL_TEXTURE_3D, gl.GL_TEXTURE_MAG_FILTER, gl.GL_LINEAR);
        for ([_]gl.GLenum{ gl.GL_TEXTURE_WRAP_S, gl.GL_TEXTURE_WRAP_T, GL_TEXTURE_WRAP_R }) |axis| {
            gl.glTexParameteri(GL_TEXTURE_3D, axis, gl.GL_CLAMP_TO_EDGE);
        }
        gl.glBindTexture(GL_TEXTURE_3D, 0);
        return .{
            .id = id,
            .size = cube.size,
            .domain_min = cube.domain_min,
            .domain_max = cube.domain_max,
            .sha256 = sha256,
        };
    }

    pub fn bind(self: *const LutTexture, unit: u32) void {
        gl.glActiveTexture(@intCast(gl.GL_TEXTURE0 + unit));
        gl.glBindTexture(GL_TEXTURE_3D, self.id);
    }

    pub fn unbind(unit: u32) void {
        gl.glActiveTexture(@intCast(gl.GL_TEXTURE0 + unit));
        gl.glBindTexture(GL_TEXTURE_3D, 0);
        gl.glActiveTexture(gl.GL_TEXTURE0);
    }

    pub fn deinit(self: *LutTexture) void {
        gl.glDeleteTextures(1, &self.id);
        self.* = undefined;
    }
};
