const std = @import("std");
const gl_mod = @import("gl.zig");
const lut_mod = @import("lut.zig");
const tex_mod = @import("textures.zig");
const png_io = @import("png_io.zig");
const safe_fs = @import("../project/safe_fs.zig");
const stage_mod = @import("../project/stage.zig");
const timeline_mod = @import("../project/timeline.zig");

/// Metadata probed from a video state source via `ffprobe`.
pub const VideoInfo = struct {
    width: u32,
    height: u32,
    fps: f64,
    duration_sec: f64,
    is_png_codec: bool = false,

    pub fn frameBytes(self: VideoInfo) usize {
        return @as(usize, self.width) * @as(usize, self.height) * 4;
    }

    pub fn aspect(self: VideoInfo) f32 {
        return @as(f32, @floatFromInt(self.width)) / @max(1.0, @as(f32, @floatFromInt(self.height)));
    }
};

/// Returns true if `path` has a supported video container extension (`.mp4`, `.webm`, `.mov`, `.m4v`, `.mkv`).
pub fn isVideoPath(path: []const u8) bool {
    const ext = std.Io.Dir.path.extension(path);
    return std.ascii.eqlIgnoreCase(ext, ".mp4") or
        std.ascii.eqlIgnoreCase(ext, ".webm") or
        std.ascii.eqlIgnoreCase(ext, ".mov") or
        std.ascii.eqlIgnoreCase(ext, ".m4v") or
        std.ascii.eqlIgnoreCase(ext, ".mkv");
}

/// Computes deterministic state-local playback time `max(0, t - state.t_sec)`.
pub fn stateLocalTime(stage_t_sec: f64, state_t_sec: f64) f64 {
    return @max(0.0, stage_t_sec - state_t_sec);
}

/// Clip time shown by `st` at stage time `stage_t_sec`: `in_sec + max(0, t - t_sec) * rate`.
pub fn stateLocalTimeForState(stage_t_sec: f64, st: *const stage_mod.UiState) f64 {
    return st.effectiveInSec() + stateLocalTime(stage_t_sec, st.t_sec) * st.effectiveRate();
}

/// Converts a state-local timestamp into a deterministic 0-based frame index at `target_fps`.
pub fn videoFrameIndex(local_t_sec: f64, target_fps: f64) u64 {
    const fps = @max(1.0, target_fps);
    const t = @max(0.0, local_t_sec);
    return @intFromFloat(@floor(t * fps + 1e-6));
}

pub fn parseFraction(raw: []const u8) f64 {
    if (std.mem.findScalar(u8, raw, '/')) |slash| {
        const num = std.fmt.parseFloat(f64, raw[0..slash]) catch return 0.0;
        const den = std.fmt.parseFloat(f64, raw[slash + 1 ..]) catch return 0.0;
        if (den <= 0.0) return 0.0;
        return num / den;
    }
    return std.fmt.parseFloat(f64, raw) catch 0.0;
}

/// Probes dimensions, frame rate, duration, and codec of a video clip via `ffprobe -of json`.
pub fn probeVideo(allocator: std.mem.Allocator, path: []const u8) !VideoInfo {
    const io = safe_fs.defaultIo();
    const res = try std.process.run(allocator, io, .{
        .argv = &.{
            "ffprobe",
            "-v",
            "error",
            "-select_streams",
            "v:0",
            "-show_entries",
            "stream=width,height,r_frame_rate,avg_frame_rate,duration,codec_name:format=duration",
            "-of",
            "json",
            path,
        },
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);

    switch (res.term) {
        .exited => |code| if (code != 0) return error.VideoProbeFailed,
        else => return error.VideoProbeFailed,
    }

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, res.stdout, .{});
    defer parsed.deinit();

    const root = switch (parsed.value) {
        .object => |o| o,
        else => return error.VideoProbeFailed,
    };

    var width: u32 = 0;
    var height: u32 = 0;
    var fps: f64 = 0.0;
    var duration_sec: f64 = 0.0;
    var is_png_codec = false;

    if (root.get("streams")) |streams_val| {
        if (streams_val == .array and streams_val.array.items.len > 0) {
            if (streams_val.array.items[0] == .object) {
                const st = streams_val.array.items[0].object;
                if (st.get("width")) |v| {
                    if (v == .integer and v.integer > 0) width = @intCast(v.integer);
                }
                if (st.get("height")) |v| {
                    if (v == .integer and v.integer > 0) height = @intCast(v.integer);
                }
                if (st.get("codec_name")) |v| {
                    if (v == .string) is_png_codec = std.ascii.eqlIgnoreCase(v.string, "png");
                }
                if (st.get("avg_frame_rate")) |v| {
                    if (v == .string) fps = parseFraction(v.string);
                }
                if (fps <= 0.0) {
                    if (st.get("r_frame_rate")) |v| {
                        if (v == .string) fps = parseFraction(v.string);
                    }
                }
                if (st.get("duration")) |v| {
                    if (v == .string) duration_sec = std.fmt.parseFloat(f64, v.string) catch 0.0;
                }
            }
        }
    }

    if (duration_sec <= 0.0) {
        if (root.get("format")) |fmt_val| {
            if (fmt_val == .object) {
                if (fmt_val.object.get("duration")) |v| {
                    if (v == .string) duration_sec = std.fmt.parseFloat(f64, v.string) catch 0.0;
                }
            }
        }
    }

    if (width == 0 or height == 0) return error.InvalidVideoDimensions;
    if (fps <= 0.0 or !std.math.isFinite(fps)) fps = 30.0;
    if (!std.math.isFinite(duration_sec) or duration_sec < 0.0) duration_sec = 0.0;

    return .{
        .width = width,
        .height = height,
        .fps = fps,
        .duration_sec = duration_sec,
        .is_png_codec = is_png_codec,
    };
}

/// Convenience helper for `StageSession.refreshAssetMetadata` and `timeline.resolveProjectPlaneAspect`.
pub fn probeVideoAspect(allocator: std.mem.Allocator, path: []const u8) ?f32 {
    const info = probeVideo(allocator, path) catch return null;
    return info.aspect();
}

/// Decodes a single frame at `local_t_sec` into `out_rgba` (top-down RGBA8) via frame-exact `ffmpeg` seek.
/// Used for `--still`, MCP `snapshot`, and random-access fallback.
pub fn decodeFrameAt(
    allocator: std.mem.Allocator,
    path: []const u8,
    info: VideoInfo,
    local_t_sec: f64,
    out_rgba: []u8,
) !void {
    const expected = info.frameBytes();
    if (out_rgba.len < expected) return error.InvalidTextureBuffer;

    const frame_step = 1.0 / @max(1.0, info.fps);
    var seek_t = @max(0.0, local_t_sec);
    if (info.duration_sec > frame_step) {
        seek_t = @min(seek_t, info.duration_sec - frame_step * 0.5);
    }

    if (try tryDecodeSingleFrame(allocator, path, seek_t, out_rgba[0..expected])) {
        return;
    }

    // Fallback if clamping landed right past the last decodable PTS on a VFR clip
    const fallback_t = @max(0.0, seek_t - frame_step * 2.0);
    if (try tryDecodeSingleFrame(allocator, path, fallback_t, out_rgba[0..expected])) {
        return;
    }

    if (try tryDecodeSingleFrame(allocator, path, 0.0, out_rgba[0..expected])) {
        return;
    }
    return error.VideoDecodeFailed;
}

fn tryDecodeSingleFrame(
    allocator: std.mem.Allocator,
    path: []const u8,
    seek_t: f64,
    dst: []u8,
) !bool {
    const io = safe_fs.defaultIo();
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);

    var ss_buf: [48]u8 = undefined;
    try argv.appendSlice(allocator, &.{ "ffmpeg", "-v", "error" });
    if (seek_t > 0.0001) {
        const ss_str = try std.fmt.bufPrint(&ss_buf, "{d:.6}", .{seek_t});
        try argv.appendSlice(allocator, &.{ "-ss", ss_str });
    }
    try argv.appendSlice(allocator, &.{
        "-i",        path,
        "-frames:v", "1",
        "-f",        "rawvideo",
        "-pix_fmt",  "rgba",
        "-",
    });

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    var reaped = false;
    errdefer if (!reaped) {
        if (child.stdout) |out| {
            out.close(io);
            child.stdout = null;
        }
        child.kill(io);
    };

    const got = try readExact(io, child.stdout.?, dst);
    child.stdout.?.close(io);
    child.stdout = null;

    const term = try child.wait(io);
    reaped = true;
    const ok_exit = switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
    return ok_exit and got == dst.len;
}

fn readExact(io: std.Io, file: std.Io.File, dst: []u8) !usize {
    var total: usize = 0;
    while (total < dst.len) {
        const n = file.readStreaming(io, &.{dst[total..]}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        total += n;
    }
    return total;
}

/// O(1) indexed lossless PNG-in-MOV / PNG-in-MKV reader.
/// Indexes packet byte offsets once via `ffprobe -show_packets`, then reads & decodes any frame
/// in-process via positional `pread` + `libpng` (`png_image_begin_read_from_memory`) with zero
/// `ffmpeg` subprocess spawns and packet-hash deduplication for held UI frames.
pub const PngMovIndex = struct {
    pub const Packet = struct {
        pts_sec: f64,
        pos: u64,
        size: u32,
    };

    pub const DecodeResult = struct {
        content_key: u64,
        /// True when the PNG packet bytes matched the previously decoded frame (caller may skip GL upload).
        reused_previous: bool,
    };

    allocator: std.mem.Allocator,
    info: VideoInfo,
    file: std.Io.File,
    packets: []Packet,
    raw_buf: []u8,
    last_decoded_hash: ?u64 = null,

    pub fn init(allocator: std.mem.Allocator, path: []const u8, info: VideoInfo) !PngMovIndex {
        const io = safe_fs.defaultIo();
        const res = try std.process.run(allocator, io, .{
            .argv = &.{
                "ffprobe",
                "-v",
                "error",
                "-select_streams",
                "v:0",
                "-show_entries",
                "packet=pts_time,pos,size",
                "-of",
                "json",
                path,
            },
            .stdout_limit = .limited(32 * 1024 * 1024),
            .stderr_limit = .limited(64 * 1024),
        });
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);

        switch (res.term) {
            .exited => |code| if (code != 0) return error.VideoProbeFailed,
            else => return error.VideoProbeFailed,
        }

        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, res.stdout, .{});
        defer parsed.deinit();
        const root = switch (parsed.value) {
            .object => |o| o,
            else => return error.VideoProbeFailed,
        };
        const pkts_val = root.get("packets") orelse return error.VideoProbeFailed;
        if (pkts_val != .array or pkts_val.array.items.len == 0) return error.VideoProbeFailed;

        var file = try std.Io.Dir.cwd().openFile(io, path, .{});
        errdefer file.close(io);
        const fstat = try file.stat(io);
        const file_size: u64 = fstat.size;

        var list: std.ArrayList(Packet) = .empty;
        errdefer list.deinit(allocator);
        var max_pkt_size: usize = 0;

        for (pkts_val.array.items, 0..) |item, i| {
            if (item != .object) return error.VideoProbeFailed;
            const obj = item.object;
            const pos_val = obj.get("pos") orelse return error.VideoProbeFailed;
            const size_val = obj.get("size") orelse return error.VideoProbeFailed;
            const pos_u64: u64 = switch (pos_val) {
                .string => |s| std.fmt.parseInt(u64, s, 10) catch return error.VideoProbeFailed,
                .integer => |n| if (n >= 0) @intCast(n) else return error.VideoProbeFailed,
                else => return error.VideoProbeFailed,
            };
            const size_u32: u32 = switch (size_val) {
                .string => |s| std.fmt.parseInt(u32, s, 10) catch return error.VideoProbeFailed,
                .integer => |n| if (n > 0) @intCast(n) else return error.VideoProbeFailed,
                else => return error.VideoProbeFailed,
            };
            if (size_u32 == 0 or size_u32 > 64 * 1024 * 1024) return error.VideoProbeFailed;
            if (pos_u64 + @as(u64, size_u32) > file_size) return error.VideoProbeFailed;

            var pts_sec: f64 = @as(f64, @floatFromInt(i)) / @max(1.0, info.fps);
            if (obj.get("pts_time")) |pv| {
                const parsed_pts: ?f64 = switch (pv) {
                    .string => |s| std.fmt.parseFloat(f64, s) catch null,
                    .float => |f| f,
                    .integer => |n| @floatFromInt(n),
                    else => null,
                };
                if (parsed_pts) |p| {
                    if (std.math.isFinite(p) and p >= 0.0) pts_sec = p;
                }
            }

            try list.append(allocator, .{
                .pts_sec = pts_sec,
                .pos = pos_u64,
                .size = size_u32,
            });
            if (size_u32 > max_pkt_size) max_pkt_size = size_u32;
        }

        const packets = try list.toOwnedSlice(allocator);
        errdefer allocator.free(packets);
        // Ensure monotonic PTS ordering
        std.mem.sort(Packet, packets, {}, struct {
            fn lessThan(_: void, a: Packet, b: Packet) bool {
                if (a.pts_sec != b.pts_sec) return a.pts_sec < b.pts_sec;
                return a.pos < b.pos;
            }
        }.lessThan);

        const raw_buf = try allocator.alloc(u8, max_pkt_size);
        errdefer allocator.free(raw_buf);

        return .{
            .allocator = allocator,
            .info = info,
            .file = file,
            .packets = packets,
            .raw_buf = raw_buf,
        };
    }

    pub fn deinit(self: *PngMovIndex) void {
        self.file.close(safe_fs.defaultIo());
        self.allocator.free(self.packets);
        self.allocator.free(self.raw_buf);
        self.packets = &.{};
        self.raw_buf = &.{};
    }

    /// Resolves deterministic packet index clamped cleanly to `[0, packets.len - 1]`.
    pub fn packetIndexForLocalTime(self: *const PngMovIndex, local_t_sec: f64) usize {
        if (self.packets.len <= 1 or local_t_sec <= 0.0) return 0;
        const t = local_t_sec + 1e-6;
        // Binary search for the last packet with pts_sec <= t
        var lo: usize = 0;
        var hi: usize = self.packets.len;
        while (lo + 1 < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.packets[mid].pts_sec <= t) {
                lo = mid;
            } else {
                hi = mid;
            }
        }
        return lo;
    }

    pub fn decodePacketInto(self: *PngMovIndex, pkt_idx: usize, dst_rgba: []u8, allow_skip_same: bool) !DecodeResult {
        const idx = @min(pkt_idx, self.packets.len - 1);
        const pkt = self.packets[idx];
        const slice = self.raw_buf[0..pkt.size];
        const n = try self.file.readPositionalAll(safe_fs.defaultIo(), slice, pkt.pos);
        if (n != pkt.size) return error.VideoDecodeFailed;

        const pkt_hash = std.hash.Wyhash.hash(0x504E_474D_4F56_0001, slice);
        if (allow_skip_same and self.last_decoded_hash == pkt_hash) {
            return .{ .content_key = pkt_hash, .reused_previous = true };
        }
        // Cleared first: a failed decode may leave `dst_rgba` partly overwritten.
        self.last_decoded_hash = null;
        try png_io.loadPngFromMemoryInto(slice, self.info.width, self.info.height, dst_rgba);
        self.last_decoded_hash = pkt_hash;
        return .{ .content_key = pkt_hash, .reused_previous = false };
    }
};

/// Byte-bounded CPU LRU cache of decoded RGBA8 frames for snappy interactive Studio scrubbing.
pub const FrameLruCache = struct {
    pub const MAX_BYTES: usize = 128 * 1024 * 1024; // 128 MiB per clip (~4 4K frames, ~16 1080p frames)
    pub const MAX_ENTRIES: usize = 32;

    pub const Entry = struct {
        frame_idx: u64 = 0,
        content_key: u64 = 0,
        last_used: u64 = 0,
        pixels: []u8 = &.{},
        occupied: bool = false,
    };

    allocator: std.mem.Allocator,
    frame_bytes: usize,
    capacity: usize,
    clock: u64 = 0,
    entries: [MAX_ENTRIES]Entry = @splat(.{}),

    pub fn init(allocator: std.mem.Allocator, frame_bytes: usize) FrameLruCache {
        const cap = if (frame_bytes == 0)
            0
        else
            @min(MAX_ENTRIES, @max(@as(usize, 1), MAX_BYTES / frame_bytes));
        return .{
            .allocator = allocator,
            .frame_bytes = frame_bytes,
            .capacity = cap,
        };
    }

    pub fn deinit(self: *FrameLruCache) void {
        for (&self.entries) |*e| {
            if (e.pixels.len > 0) {
                self.allocator.free(e.pixels);
                e.pixels = &.{};
            }
            e.occupied = false;
        }
    }

    pub fn get(self: *FrameLruCache, frame_idx: u64) ?*const Entry {
        for (self.entries[0..self.capacity]) |*e| {
            if (e.occupied and e.frame_idx == frame_idx) {
                self.clock += 1;
                e.last_used = self.clock;
                return e;
            }
        }
        return null;
    }

    pub fn put(self: *FrameLruCache, frame_idx: u64, content_key: u64, rgba: []const u8) !void {
        if (self.capacity == 0 or rgba.len < self.frame_bytes) return;
        self.clock += 1;

        var victim_idx: usize = 0;
        var oldest: u64 = std.math.maxInt(u64);
        for (self.entries[0..self.capacity], 0..) |*e, i| {
            if (e.occupied and e.frame_idx == frame_idx) {
                @memcpy(e.pixels[0..self.frame_bytes], rgba[0..self.frame_bytes]);
                e.content_key = content_key;
                e.last_used = self.clock;
                return;
            }
            if (!e.occupied) {
                victim_idx = i;
                break;
            }
            if (e.last_used < oldest) {
                oldest = e.last_used;
                victim_idx = i;
            }
        }

        var slot = &self.entries[victim_idx];
        if (slot.pixels.len == 0) {
            slot.pixels = try self.allocator.alloc(u8, self.frame_bytes);
        }
        @memcpy(slot.pixels[0..self.frame_bytes], rgba[0..self.frame_bytes]);
        slot.frame_idx = frame_idx;
        slot.content_key = content_key;
        slot.last_used = self.clock;
        slot.occupied = true;
    }
};

/// Deterministic sequential frame decoder for `dolly render` exports and smooth forward playback.
/// Keeps a single `ffmpeg` process streaming raw RGBA8 frames at `stream_fps` so 60fps
/// video states never pay per-frame process spawn overhead, holding the last frame cleanly on EOF.
pub const VideoStream = struct {
    allocator: std.mem.Allocator,
    path: []u8,
    info: VideoInfo,
    stream_fps: u32,
    child: ?std.process.Child = null,
    frame_buf: []u8,
    has_frame: bool = false,
    current_frame_idx: u64 = 0,
    base_frame_idx: u64 = 0,
    eof: bool = false,

    pub fn init(allocator: std.mem.Allocator, path: []const u8, info: VideoInfo, stream_fps: u32) !VideoStream {
        const path_copy = try allocator.dupe(u8, path);
        errdefer allocator.free(path_copy);
        const buf = try allocator.alloc(u8, info.frameBytes());
        errdefer allocator.free(buf);
        return .{
            .allocator = allocator,
            .path = path_copy,
            .info = info,
            .stream_fps = @max(@as(u32, 1), stream_fps),
            .frame_buf = buf,
        };
    }

    pub fn deinit(self: *VideoStream) void {
        self.closeChild();
        self.allocator.free(self.frame_buf);
        self.allocator.free(self.path);
    }

    fn closeChild(self: *VideoStream) void {
        const io = safe_fs.defaultIo();
        if (self.child) |*ch| {
            if (ch.stdout) |out| {
                out.close(io);
                ch.stdout = null;
            }
            ch.kill(io);
            self.child = null;
        }
    }

    fn spawnAt(self: *VideoStream, start_frame: u64) !void {
        const io = safe_fs.defaultIo();
        self.closeChild();
        var vf_buf: [48]u8 = undefined;
        const vf_str = try std.fmt.bufPrint(&vf_buf, "fps={d}", .{self.stream_fps});

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        var ss_buf: [48]u8 = undefined;
        try argv.appendSlice(self.allocator, &.{ "ffmpeg", "-v", "error" });
        if (start_frame > 0) {
            const seek_sec = @as(f64, @floatFromInt(start_frame)) / @as(f64, @floatFromInt(self.stream_fps));
            const ss_str = try std.fmt.bufPrint(&ss_buf, "{d:.6}", .{seek_sec});
            try argv.appendSlice(self.allocator, &.{ "-ss", ss_str });
        }
        try argv.appendSlice(self.allocator, &.{
            "-i",       self.path,
            "-vf",      vf_str,
            "-f",       "rawvideo",
            "-pix_fmt", "rgba",
            "-",
        });

        self.child = try std.process.spawn(io, .{
            .argv = argv.items,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        self.has_frame = false;
        self.base_frame_idx = start_frame;
        self.current_frame_idx = start_frame;
        self.eof = false;
    }

    /// Advances the stream to the deterministic frame matching `local_t_sec` at `stream_fps`.
    /// Holds the final decoded frame cleanly if `local_t_sec` extends beyond the clip duration.
    /// When `allow_seek_jump` is true (interactive Studio scrubbing), large jumps or backward seeks
    /// respawn `ffmpeg` directly at `target_idx` instead of decoding from frame 0.
    pub fn frameForLocalTimeEx(self: *VideoStream, local_t_sec: f64, allow_seek_jump: bool) ![]const u8 {
        const target_idx = videoFrameIndex(local_t_sec, @floatFromInt(self.stream_fps));

        if (self.has_frame) {
            if (target_idx == self.current_frame_idx) return self.frame_buf;
            if (self.eof and target_idx > self.current_frame_idx) return self.frame_buf;
            if (target_idx < self.current_frame_idx or (allow_seek_jump and target_idx > self.current_frame_idx + 8)) {
                try self.spawnAt(if (allow_seek_jump) target_idx else 0);
            }
        } else if (self.child == null) {
            try self.spawnAt(if (allow_seek_jump) target_idx else 0);
        }

        while (true) {
            if (self.has_frame and self.current_frame_idx >= target_idx) {
                return self.frame_buf;
            }
            const stdout = self.child.?.stdout orelse {
                self.eof = true;
                if (self.has_frame) return self.frame_buf;
                return error.VideoDecodeFailed;
            };
            const got = try readExact(safe_fs.defaultIo(), stdout, self.frame_buf);
            if (got < self.frame_buf.len) {
                self.eof = true;
                self.closeChild();
                if (self.has_frame) return self.frame_buf;
                // If an interactive seek landed past EOF, hold the true last frame cleanly.
                if (allow_seek_jump and self.base_frame_idx > 0) {
                    try decodeFrameAt(self.allocator, self.path, self.info, local_t_sec, self.frame_buf);
                    self.has_frame = true;
                    self.current_frame_idx = target_idx;
                    return self.frame_buf;
                }
                return error.VideoDecodeFailed;
            }
            if (!self.has_frame) {
                self.has_frame = true;
                self.current_frame_idx = self.base_frame_idx;
            } else {
                self.current_frame_idx += 1;
            }
        }
    }

    pub fn frameForLocalTime(self: *VideoStream, local_t_sec: f64) ![]const u8 {
        return self.frameForLocalTimeEx(local_t_sec, false);
    }
};

/// One GPU texture of a clip, holding one decoded frame.
const ClipFrame = struct {
    tex: tex_mod.UiTexture,
    /// Sequential `ffmpeg` decoder feeding this texture (clips without a `PngMovIndex` only). Each
    /// texture has its own so states playing one clip at different times never fight over a seek.
    stream: ?VideoStream = null,
    uploaded_frame: ?u64 = null,
    content_key: ?u64 = null,
    /// `MediaPool.update_id` that last selected this texture; it must not be overwritten until the
    /// next update because another state draws it in the same frame.
    used_by_update: u64 = 0,
    /// A state decodes into this texture by preference.
    has_home: bool = false,
};

/// One video file, opened once however many states and objects show it.
pub const VideoClip = struct {
    path: []u8,
    dilate_rgb: bool,
    streaming: bool,
    stream_fps: u32,
    caps: gl_mod.GlCaps,
    info: VideoInfo,
    png_index: ?PngMovIndex = null,
    /// Holds the frame `png_index` decoded last.
    scratch_buf: ?[]u8 = null,
    lru: ?FrameLruCache = null,
    /// One texture per distinct frame on screen at once (never empty).
    frames: std.ArrayList(ClipFrame) = .empty,

    fn open(
        allocator: std.mem.Allocator,
        path: []const u8,
        caps: gl_mod.GlCaps,
        stream_fps: u32,
        streaming: bool,
        dilate_rgb: bool,
    ) !*VideoClip {
        const info = try probeVideo(allocator, path);
        const self = try allocator.create(VideoClip);
        errdefer allocator.destroy(self);
        self.* = .{
            .path = try allocator.dupe(u8, path),
            .dilate_rgb = dilate_rgb,
            .streaming = streaming,
            .stream_fps = stream_fps,
            .caps = caps,
            .info = info,
        };
        errdefer self.release(allocator, true);

        // Fast zero-spawn path for lossless all-intra PNG-in-MOV/MKV clips
        if (info.is_png_codec) {
            if (PngMovIndex.init(allocator, path, info)) |idx| {
                self.png_index = idx;
                self.scratch_buf = try allocator.alloc(u8, info.frameBytes());
            } else |_| {}
        }
        if (!streaming) self.lru = FrameLruCache.init(allocator, info.frameBytes());
        _ = try self.addFrame(allocator);
        return self;
    }

    fn release(self: *VideoClip, allocator: std.mem.Allocator, gl_valid: bool) void {
        for (self.frames.items) |*f| {
            if (f.stream) |*st| st.deinit();
            if (gl_valid) f.tex.deinit();
        }
        self.frames.deinit(allocator);
        if (self.png_index) |*pi| pi.deinit();
        if (self.scratch_buf) |b| allocator.free(b);
        if (self.lru) |*c| c.deinit();
        allocator.free(self.path);
    }

    fn addFrame(self: *VideoClip, allocator: std.mem.Allocator) !usize {
        try self.frames.ensureUnusedCapacity(allocator, 1);
        var frame = ClipFrame{ .tex = try tex_mod.UiTexture.initStorage(self.info.width, self.info.height, self.caps) };
        errdefer frame.tex.deinit();
        if (self.png_index == null) {
            frame.stream = try VideoStream.init(allocator, self.path, self.info, self.stream_fps);
        }
        self.frames.appendAssumeCapacity(frame);
        return self.frames.items.len - 1;
    }

    /// Source frame index shown at clip time `local_t`.
    fn targetFrame(self: *const VideoClip, local_t: f64) u64 {
        if (self.png_index) |*pi| return @intCast(pi.packetIndexForLocalTime(local_t));
        return videoFrameIndex(local_t, @floatFromInt(self.stream_fps));
    }
};

fn textureAspect(tex: tex_mod.UiTexture) f32 {
    return @as(f32, @floatFromInt(tex.width)) / @max(1.0, @as(f32, @floatFromInt(tex.height)));
}

/// A state's view of a pooled `VideoClip`.
const VideoStateRef = struct {
    clip: *VideoClip,
    /// Texture this state decodes into when no other texture already holds its frame.
    home: ?usize = null,
    /// Texture holding this state's current frame.
    active: usize = 0,
};

/// Owns every state texture and video decoder of a scene, keyed by file, so objects cropping the
/// same page or clip share one probe, one frame index, one decode and one upload per frame.
/// Heap-allocated by its owner because `StateMediaSet`s hold a pointer to it.
pub const MediaPool = struct {
    const StillImage = struct {
        path: []u8,
        dilate_rgb: bool,
        tex: tex_mod.UiTexture,
    };

    allocator: std.mem.Allocator,
    clips: std.ArrayList(*VideoClip) = .empty,
    images: std.ArrayList(StillImage) = .empty,
    update_id: u64 = 0,
    /// Frames decoded (or read back from the CPU cache) and uploaded to a texture.
    upload_count: u64 = 0,

    fn create(allocator: std.mem.Allocator) !*MediaPool {
        const self = try allocator.create(MediaPool);
        self.* = .{ .allocator = allocator };
        return self;
    }

    fn destroy(self: *MediaPool, gl_valid: bool) void {
        const allocator = self.allocator;
        for (self.clips.items) |clip| {
            clip.release(allocator, gl_valid);
            allocator.destroy(clip);
        }
        self.clips.deinit(allocator);
        for (self.images.items) |*img| {
            if (gl_valid) img.tex.deinit();
            allocator.free(img.path);
        }
        self.images.deinit(allocator);
        allocator.destroy(self);
    }

    /// Starts one frame's worth of state updates. Textures selected before this may be reused.
    fn beginUpdate(self: *MediaPool) void {
        self.update_id += 1;
    }

    fn acquireImage(self: *MediaPool, path: []const u8, caps: gl_mod.GlCaps, dilate_rgb: bool) !tex_mod.UiTexture {
        for (self.images.items) |*img| {
            if (img.dilate_rgb == dilate_rgb and std.mem.eql(u8, img.path, path)) return img.tex;
        }
        try self.images.ensureUnusedCapacity(self.allocator, 1);
        const path_copy = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(path_copy);
        const tex = try tex_mod.UiTexture.uploadFromPngWithOptions(self.allocator, path, caps, dilate_rgb);
        self.images.appendAssumeCapacity(.{ .path = path_copy, .dilate_rgb = dilate_rgb, .tex = tex });
        return tex;
    }

    fn acquireClip(
        self: *MediaPool,
        path: []const u8,
        caps: gl_mod.GlCaps,
        stream_fps: u32,
        streaming: bool,
        dilate_rgb: bool,
    ) !*VideoClip {
        for (self.clips.items) |clip| {
            if (clip.dilate_rgb == dilate_rgb and clip.streaming == streaming and
                clip.stream_fps == stream_fps and std.mem.eql(u8, clip.path, path)) return clip;
        }
        try self.clips.ensureUnusedCapacity(self.allocator, 1);
        const clip = try VideoClip.open(self.allocator, path, caps, stream_fps, streaming, dilate_rgb);
        self.clips.appendAssumeCapacity(clip);
        return clip;
    }

    /// Points `ref` at a texture holding the clip frame for `local_t`, decoding only when no
    /// texture of the clip already holds that frame.
    fn resolveFrame(self: *MediaPool, ref: *VideoStateRef, local_t: f64) !tex_mod.UiTexture {
        const clip = ref.clip;
        const target = clip.targetFrame(local_t);

        // Prefer the state's own texture so an unchanged frame keeps its texture id.
        const own = ref.home orelse ref.active;
        if (clip.frames.items[own].uploaded_frame == target) return self.select(ref, own);
        for (clip.frames.items, 0..) |*f, i| {
            if (f.uploaded_frame == target) return self.select(ref, i);
        }

        const dst = try self.textureForDecode(ref);
        try self.decodeInto(clip, &clip.frames.items[dst], target, local_t);
        return self.select(ref, dst);
    }

    fn select(self: *MediaPool, ref: *VideoStateRef, idx: usize) tex_mod.UiTexture {
        const frame = &ref.clip.frames.items[idx];
        frame.used_by_update = self.update_id;
        ref.active = idx;
        return frame.tex;
    }

    /// The state's own texture unless another state is drawing it this frame; otherwise a texture
    /// nobody owns, or a new one. Bounded by the number of states sharing the clip.
    fn textureForDecode(self: *MediaPool, ref: *VideoStateRef) !usize {
        const clip = ref.clip;
        if (ref.home) |h| {
            if (clip.frames.items[h].used_by_update != self.update_id) return h;
        } else {
            for (clip.frames.items, 0..) |*f, i| {
                if (f.has_home or f.used_by_update == self.update_id) continue;
                f.has_home = true;
                ref.home = i;
                return i;
            }
        }
        // Home is borrowed this frame by a state showing the frame it still holds.
        if (ref.home != null) {
            for (clip.frames.items, 0..) |*f, i| {
                if (!f.has_home and f.used_by_update != self.update_id) return i;
            }
        }
        const added = try clip.addFrame(self.allocator);
        if (ref.home == null) {
            clip.frames.items[added].has_home = true;
            ref.home = added;
        }
        return added;
    }

    fn decodeInto(self: *MediaPool, clip: *VideoClip, frame: *ClipFrame, target: u64, local_t: f64) !void {
        if (clip.lru) |*cache| {
            if (cache.get(target)) |entry| {
                return self.upload(frame, target, entry.content_key, entry.pixels);
            }
        }
        if (clip.png_index) |*pi| {
            const buf = clip.scratch_buf.?;
            const dec = try pi.decodePacketInto(@intCast(target), buf, true);
            try self.upload(frame, target, dec.content_key, buf);
            if (!dec.reused_previous) {
                if (clip.lru) |*cache| cache.put(target, dec.content_key, buf) catch {};
            }
            return;
        }
        const stream = &frame.stream.?;
        const bytes = try stream.frameForLocalTimeEx(local_t, !clip.streaming);
        const content_key = stream.current_frame_idx;
        try self.upload(frame, target, content_key, bytes);
        if (clip.lru) |*cache| cache.put(target, content_key, bytes) catch {};
    }

    /// Uploads unless the texture already shows the same content (held UI frames).
    fn upload(self: *MediaPool, frame: *ClipFrame, target: u64, content_key: u64, rgba: []const u8) !void {
        if (frame.content_key != content_key) {
            frame.uploaded_frame = null;
            frame.content_key = null;
            try frame.tex.updateRgba(rgba);
            self.upload_count += 1;
        }
        frame.uploaded_frame = target;
        frame.content_key = content_key;
    }
};

/// Unified state media manager supporting both lossless static PNGs and animated `.mp4`/`.webm`/`.mov`
/// UI video clips (including zero-spawn indexed PNG-in-MOV captures) across `dolly render`, `dolly mcp`,
/// and `dolly open` (`viewport_bridge`).
pub const StateMediaSet = struct {
    allocator: std.mem.Allocator,
    /// Texture currently shown by each state. Borrowed from `pool`; never delete these directly.
    textures: []tex_mod.UiTexture = &.{},
    videos: []?VideoStateRef = &.{},
    pool: ?*MediaPool = null,
    /// Set when this set was created on its own instead of inside a `SceneMediaSet`.
    owns_pool: bool = false,

    pub fn init(
        allocator: std.mem.Allocator,
        project_dir: []const u8,
        states: []const stage_mod.UiState,
        caps: gl_mod.GlCaps,
        stage_fps: u32,
        streaming: bool,
    ) !StateMediaSet {
        const pool = try MediaPool.create(allocator);
        errdefer pool.destroy(true);
        var self = try initInPool(pool, project_dir, states, caps, stage_fps, streaming, false);
        self.owns_pool = true;
        return self;
    }

    fn initInPool(
        pool: *MediaPool,
        project_dir: []const u8,
        states: []const stage_mod.UiState,
        caps: gl_mod.GlCaps,
        stage_fps: u32,
        streaming: bool,
        dilate_transparent_rgb: bool,
    ) !StateMediaSet {
        const allocator = pool.allocator;
        const textures = try allocator.alloc(tex_mod.UiTexture, states.len);
        errdefer allocator.free(textures);
        const videos = try allocator.alloc(?VideoStateRef, states.len);
        errdefer allocator.free(videos);
        @memset(videos, null);

        for (states, 0..) |st, i| {
            const full_path = try std.Io.Dir.path.join(allocator, &.{ project_dir, st.source });
            defer allocator.free(full_path);

            if (isVideoPath(st.source)) {
                const clip = try pool.acquireClip(full_path, caps, @max(@as(u32, 1), stage_fps), streaming, dilate_transparent_rgb);
                videos[i] = .{ .clip = clip };
                textures[i] = clip.frames.items[0].tex;
            } else {
                textures[i] = try pool.acquireImage(full_path, caps, dilate_transparent_rgb);
            }

            if (i > 0 and @abs(textureAspect(textures[i]) - textureAspect(textures[0])) > 0.02) {
                std.log.err("State '{s}' aspect ({d}x{d}) does not match state 0 ({d}x{d}).", .{
                    st.id,
                    textures[i].width,
                    textures[i].height,
                    textures[0].width,
                    textures[0].height,
                });
                return error.MismatchedStateDimensions;
            }
        }

        return .{ .allocator = allocator, .textures = textures, .videos = videos, .pool = pool };
    }

    pub fn deinit(self: *StateMediaSet, gl_valid: bool) void {
        if (self.textures.len > 0) self.allocator.free(self.textures);
        if (self.videos.len > 0) self.allocator.free(self.videos);
        self.textures = &.{};
        self.videos = &.{};
        if (self.owns_pool) {
            if (self.pool) |pool| pool.destroy(gl_valid);
        }
        self.pool = null;
        self.owns_pool = false;
    }

    pub fn planeAspect(self: *const StateMediaSet) f32 {
        if (self.textures.len == 0) return 16.0 / 9.0;
        return textureAspect(self.textures[0]);
    }

    pub fn hasVideoStates(self: *const StateMediaSet) bool {
        for (self.videos) |v| {
            if (v != null) return true;
        }
        return false;
    }

    /// Stable content key for the currently uploaded frame of video state `idx`.
    /// For PNG-in-MOV clips, identical consecutive frames share the same packet content key so
    /// Held-Time 4K skips Passes 1–3 automatically.
    pub fn uploadedContentKey(self: *const StateMediaSet, idx: usize) ?u64 {
        if (idx >= self.videos.len) return null;
        const ref = self.videos[idx] orelse return null;
        const frame = &ref.clip.frames.items[ref.active];
        return frame.content_key orelse frame.uploaded_frame;
    }

    /// Ensures any video textures referenced by `eval` (`curr_state_idx`, plus `next_state_idx`
    /// during crossfades) hold the exact decoded frame for `eval.time_sec`.
    pub fn updateForEval(
        self: *StateMediaSet,
        states: []const stage_mod.UiState,
        eval: *const timeline_mod.EvaluatedFrame,
    ) !void {
        if (self.owns_pool) self.pool.?.beginUpdate();
        try self.updateForStateSelection(states, eval.curr_state_idx, eval.next_state_idx, eval.transition_mix, eval.time_sec);
    }

    fn updateForStateSelection(
        self: *StateMediaSet,
        states: []const stage_mod.UiState,
        curr_idx: usize,
        next_idx: usize,
        transition_mix: f32,
        stage_t_sec: f64,
    ) !void {
        try self.updateStateIndex(states, curr_idx, stage_t_sec);
        if (next_idx != curr_idx and transition_mix > 0.0001) {
            try self.updateStateIndex(states, next_idx, stage_t_sec);
        }
    }

    pub fn videoFrameForState(self: *const StateMediaSet, idx: usize) ?u64 {
        return self.uploadedContentKey(idx);
    }

    fn updateStateIndex(
        self: *StateMediaSet,
        states: []const stage_mod.UiState,
        idx: usize,
        stage_t_sec: f64,
    ) !void {
        if (idx >= self.videos.len or idx >= states.len) return;
        const ref = &(self.videos[idx] orelse return);
        self.textures[idx] = try self.pool.?.resolveFrame(ref, stateLocalTimeForState(stage_t_sec, &states[idx]));
    }
};

/// Loaded GPU media for one renderable plane (its state textures/video streams + optional linear R8 mask).
pub const ObjectMedia = struct {
    states: StateMediaSet,
    mask: ?tex_mod.UiTexture = null,

    fn init(
        pool: *MediaPool,
        project_dir: []const u8,
        states: []const stage_mod.UiState,
        alpha_mode: stage_mod.AlphaMode,
        mask_rel_path: ?[]const u8,
        caps: gl_mod.GlCaps,
        stage_fps: u32,
        streaming: bool,
    ) !ObjectMedia {
        const allocator = pool.allocator;
        const dilate = alpha_mode == .texture_alpha;
        var st_media = try StateMediaSet.initInPool(pool, project_dir, states, caps, stage_fps, streaming, dilate);
        errdefer st_media.deinit(true);

        var mask_tex: ?tex_mod.UiTexture = null;
        if (mask_rel_path) |mrel| {
            const full_mask = try std.Io.Dir.path.join(allocator, &.{ project_dir, mrel });
            defer allocator.free(full_mask);
            mask_tex = try tex_mod.UiTexture.uploadMaskFromPng(allocator, full_mask, caps);
        }

        return .{
            .states = st_media,
            .mask = mask_tex,
        };
    }

    pub fn deinit(self: *ObjectMedia, gl_valid: bool) void {
        self.states.deinit(gl_valid);
        if (self.mask) |*m| {
            if (gl_valid) m.deinit();
            self.mask = null;
        }
    }
};

/// Scene-wide media manager supporting both legacy single-plane stages (`s.objects == null`)
/// and multi-object stages (`s.objects != null`). All objects share one `MediaPool`.
pub const SceneMediaSet = struct {
    allocator: std.mem.Allocator,
    legacy: ?ObjectMedia = null,
    objects: []ObjectMedia = &.{},
    /// Source width/height per object, for `timeline.evaluateWithAspects`.
    object_aspects: []f32 = &.{},
    pool: ?*MediaPool = null,
    /// `film.lut_path`, loaded whatever `film.lut_strength` is so the strength can change live.
    lut: ?lut_mod.LutTexture = null,

    pub fn init(
        allocator: std.mem.Allocator,
        project_dir: []const u8,
        s: *const stage_mod.Stage,
        caps: gl_mod.GlCaps,
        streaming: bool,
    ) !SceneMediaSet {
        const pool = try MediaPool.create(allocator);
        errdefer pool.destroy(true);
        var lut: ?lut_mod.LutTexture = if (s.film.lut_path) |p| try .load(allocator, project_dir, p) else null;
        errdefer if (lut) |*l| l.deinit();

        if (s.objects) |objs| {
            const aspects = try allocator.alloc(f32, objs.len);
            errdefer allocator.free(aspects);
            var arr = try allocator.alloc(ObjectMedia, objs.len);
            var loaded: usize = 0;
            errdefer {
                for (arr[0..loaded]) |*om| om.deinit(true);
                allocator.free(arr);
            }
            for (objs, 0..) |*obj, i| {
                arr[i] = try ObjectMedia.init(
                    pool,
                    project_dir,
                    obj.states,
                    obj.effectiveAlphaMode(s.surface),
                    obj.effectiveMask(s.surface),
                    caps,
                    s.meta.fps,
                    streaming,
                );
                loaded += 1;
                aspects[i] = arr[i].states.planeAspect();
            }
            return .{
                .allocator = allocator,
                .objects = arr,
                .object_aspects = aspects,
                .pool = pool,
                .lut = lut,
            };
        }

        const leg = try ObjectMedia.init(
            pool,
            project_dir,
            s.states,
            s.surface.effectiveAlphaMode(),
            s.surface.mask,
            caps,
            s.meta.fps,
            streaming,
        );
        return .{
            .allocator = allocator,
            .legacy = leg,
            .pool = pool,
            .lut = lut,
        };
    }

    pub fn deinit(self: *SceneMediaSet, gl_valid: bool) void {
        if (self.lut) |*l| {
            if (gl_valid) l.deinit();
            self.lut = null;
        }
        if (self.legacy) |*leg| {
            leg.deinit(gl_valid);
            self.legacy = null;
        }
        if (self.objects.len > 0) {
            for (self.objects) |*om| om.deinit(gl_valid);
            self.allocator.free(self.objects);
            self.objects = &.{};
        }
        if (self.object_aspects.len > 0) {
            self.allocator.free(self.object_aspects);
            self.object_aspects = &.{};
        }
        if (self.pool) |pool| {
            pool.destroy(gl_valid);
            self.pool = null;
        }
    }

    pub fn planeAspect(self: *const SceneMediaSet) f32 {
        if (self.legacy) |*leg| return leg.states.planeAspect();
        if (self.objects.len > 0) return self.objects[0].states.planeAspect();
        return 16.0 / 9.0;
    }

    pub fn primaryTextures(self: *const SceneMediaSet) []const tex_mod.UiTexture {
        if (self.legacy) |*leg| return leg.states.textures;
        if (self.objects.len > 0) return self.objects[0].states.textures;
        return &.{};
    }

    pub fn hasMedia(self: *const SceneMediaSet) bool {
        if (self.legacy) |*leg| return leg.states.textures.len > 0;
        return self.objects.len > 0 and self.objects[0].states.textures.len > 0;
    }

    pub fn updateForEval(
        self: *SceneMediaSet,
        s: *const stage_mod.Stage,
        eval: *const timeline_mod.EvaluatedFrame,
    ) !void {
        if (self.pool) |pool| pool.beginUpdate();
        if (s.objects) |objs| {
            // Shutter subframes can show an object that is hidden at the frame's own time.
            const skip_hidden = s.film.effectiveShutterSamples() <= 1;
            for (objs, 0..) |*obj, i| {
                if (i >= self.objects.len) break;
                const oe = timeline_mod.evaluateObject(obj, eval.time_sec);
                if (skip_hidden and !oe.isVisible()) continue;
                try self.objects[i].states.updateForStateSelection(
                    obj.states,
                    oe.curr_state_idx,
                    oe.next_state_idx,
                    oe.transition_mix,
                    eval.time_sec,
                );
            }
        } else if (self.legacy) |*leg| {
            try leg.states.updateForEval(s.states, eval);
        }
    }
};
