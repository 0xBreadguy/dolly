const std = @import("std");
const gl_mod = @import("gl.zig");
const tex_mod = @import("textures.zig");
const safe_fs = @import("../project/safe_fs.zig");
const stage_mod = @import("../project/stage.zig");
const timeline_mod = @import("../project/timeline.zig");

/// Metadata probed from a video state source via `ffprobe`.
pub const VideoInfo = struct {
    width: u32,
    height: u32,
    fps: f64,
    duration_sec: f64,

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

/// Probes dimensions, frame rate, and duration of a video clip via `ffprobe -of json`.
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
            "stream=width,height,r_frame_rate,avg_frame_rate,duration:format=duration",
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
    };
}

/// Convenience helper for `StageSession.refreshAssetMetadata` (aspect ratio before EGL init).
pub fn probeVideoAspect(allocator: std.mem.Allocator, path: []const u8) ?f32 {
    const info = probeVideo(allocator, path) catch return null;
    return info.aspect();
}

/// Decodes a single frame at `local_t_sec` into `out_rgba` (top-down RGBA8) via frame-exact `ffmpeg` seek.
/// Used for `--still`, MCP `snapshot`, and interactive timeline scrubbing.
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

/// Deterministic sequential frame decoder for full `dolly render` exports.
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

    fn spawn(self: *VideoStream) !void {
        const io = safe_fs.defaultIo();
        self.closeChild();
        var vf_buf: [48]u8 = undefined;
        const vf_str = try std.fmt.bufPrint(&vf_buf, "fps={d}", .{self.stream_fps});

        self.child = try std.process.spawn(io, .{
            .argv = &.{
                "ffmpeg",
                "-v",
                "error",
                "-i",
                self.path,
                "-vf",
                vf_str,
                "-f",
                "rawvideo",
                "-pix_fmt",
                "rgba",
                "-",
            },
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        self.has_frame = false;
        self.current_frame_idx = 0;
        self.eof = false;
    }

    /// Advances the stream to the deterministic frame matching `local_t_sec` at `stream_fps`.
    /// Holds the final decoded frame cleanly if `local_t_sec` extends beyond the clip duration.
    pub fn frameForLocalTime(self: *VideoStream, local_t_sec: f64) ![]const u8 {
        const target_idx = videoFrameIndex(local_t_sec, @floatFromInt(self.stream_fps));

        if (self.has_frame) {
            if (target_idx == self.current_frame_idx) return self.frame_buf;
            if (self.eof and target_idx > self.current_frame_idx) return self.frame_buf;
            if (target_idx < self.current_frame_idx) {
                // Non-monotonic seek: reset stream cleanly
                try self.spawn();
            }
        } else if (self.child == null) {
            try self.spawn();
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
                return error.VideoDecodeFailed;
            }
            if (!self.has_frame) {
                self.has_frame = true;
                self.current_frame_idx = 0;
            } else {
                self.current_frame_idx += 1;
            }
        }
    }
};

const VideoStateSlot = struct {
    path: []u8,
    info: VideoInfo,
    streaming: bool,
    stream: ?VideoStream = null,
    scratch_buf: ?[]u8 = null,
    last_uploaded_frame: ?u64 = null,

    fn deinit(self: *VideoStateSlot, allocator: std.mem.Allocator) void {
        if (self.stream) |*st| st.deinit();
        if (self.scratch_buf) |b| allocator.free(b);
        allocator.free(self.path);
    }
};

/// Unified state media manager supporting both lossless static PNGs and animated `.mp4`/`.webm`/`.mov`
/// UI video clips across `dolly render`, `dolly mcp`, and `dolly open` (`viewport_bridge`).
pub const StateMediaSet = struct {
    allocator: std.mem.Allocator,
    textures: []tex_mod.UiTexture = &.{},
    videos: []?VideoStateSlot = &.{},
    stream_fps: u32 = 60,

    pub fn init(
        allocator: std.mem.Allocator,
        project_dir: []const u8,
        states: []const stage_mod.UiState,
        caps: gl_mod.GlCaps,
        stage_fps: u32,
        streaming: bool,
    ) !StateMediaSet {
        var self = StateMediaSet{
            .allocator = allocator,
            .textures = try allocator.alloc(tex_mod.UiTexture, states.len),
            .videos = try allocator.alloc(?VideoStateSlot, states.len),
            .stream_fps = @max(@as(u32, 1), stage_fps),
        };
        @memset(self.videos, null);
        var loaded_tex: usize = 0;
        errdefer {
            for (self.textures[0..loaded_tex]) |*t| t.deinit();
            for (self.videos) |*v| {
                if (v.*) |*slot| slot.deinit(allocator);
            }
            allocator.free(self.textures);
            allocator.free(self.videos);
        }

        for (states, 0..) |st, i| {
            const full_path = try std.Io.Dir.path.join(allocator, &.{ project_dir, st.source });
            defer allocator.free(full_path);

            if (isVideoPath(st.source)) {
                const info = try probeVideo(allocator, full_path);
                var tex = try tex_mod.UiTexture.initStorage(info.width, info.height, caps);
                errdefer tex.deinit();

                const path_copy = try allocator.dupe(u8, full_path);
                errdefer allocator.free(path_copy);

                var slot = VideoStateSlot{
                    .path = path_copy,
                    .info = info,
                    .streaming = streaming,
                };
                if (streaming) {
                    slot.stream = try VideoStream.init(allocator, full_path, info, self.stream_fps);
                } else {
                    slot.scratch_buf = try allocator.alloc(u8, info.frameBytes());
                }

                self.textures[i] = tex;
                self.videos[i] = slot;
                loaded_tex += 1;
            } else {
                self.textures[i] = try tex_mod.UiTexture.uploadFromPng(allocator, full_path, caps);
                loaded_tex += 1;
            }

            if (i > 0) {
                const asp0 = @as(f32, @floatFromInt(self.textures[0].width)) /
                    @max(1.0, @as(f32, @floatFromInt(self.textures[0].height)));
                const aspi = @as(f32, @floatFromInt(self.textures[i].width)) /
                    @max(1.0, @as(f32, @floatFromInt(self.textures[i].height)));
                if (@abs(aspi - asp0) > 0.02) {
                    std.log.err("State '{s}' aspect ({d}x{d}) does not match state 0 ({d}x{d}).", .{
                        st.id,
                        self.textures[i].width,
                        self.textures[i].height,
                        self.textures[0].width,
                        self.textures[0].height,
                    });
                    return error.MismatchedStateDimensions;
                }
            }
        }

        return self;
    }

    pub fn deinit(self: *StateMediaSet, gl_valid: bool) void {
        if (self.textures.len > 0) {
            if (gl_valid) {
                for (self.textures) |*t| t.deinit();
            }
            self.allocator.free(self.textures);
            self.textures = &.{};
        }
        if (self.videos.len > 0) {
            for (self.videos) |*v| {
                if (v.*) |*slot| slot.deinit(self.allocator);
            }
            self.allocator.free(self.videos);
            self.videos = &.{};
        }
    }

    pub fn planeAspect(self: *const StateMediaSet) f32 {
        if (self.textures.len == 0) return 16.0 / 9.0;
        return @as(f32, @floatFromInt(self.textures[0].width)) /
            @max(1.0, @as(f32, @floatFromInt(self.textures[0].height)));
    }

    pub fn hasVideoStates(self: *const StateMediaSet) bool {
        for (self.videos) |v| {
            if (v != null) return true;
        }
        return false;
    }

    /// Ensures any video textures referenced by `eval` (`curr_state_idx`, plus `next_state_idx`
    /// during crossfades) hold the exact decoded frame for `eval.time_sec`.
    pub fn updateForEval(
        self: *StateMediaSet,
        states: []const stage_mod.UiState,
        eval: *const timeline_mod.EvaluatedFrame,
    ) !void {
        try self.updateStateIndex(states, eval.curr_state_idx, eval.time_sec);
        if (eval.next_state_idx != eval.curr_state_idx and eval.transition_mix > 0.0001) {
            try self.updateStateIndex(states, eval.next_state_idx, eval.time_sec);
        }
    }

    fn updateStateIndex(
        self: *StateMediaSet,
        states: []const stage_mod.UiState,
        idx: usize,
        stage_t_sec: f64,
    ) !void {
        if (idx >= self.videos.len or idx >= states.len) return;
        const slot = &(self.videos[idx] orelse return);
        const local_t = stateLocalTime(stage_t_sec, states[idx].t_sec);
        const target_fps: f64 = if (slot.streaming) @floatFromInt(self.stream_fps) else slot.info.fps;
        const target_frame = videoFrameIndex(local_t, target_fps);
        if (slot.last_uploaded_frame == target_frame) return;

        if (slot.streaming) {
            const bytes = try slot.stream.?.frameForLocalTime(local_t);
            try self.textures[idx].updateRgba(bytes);
        } else {
            const buf = slot.scratch_buf.?;
            try decodeFrameAt(self.allocator, slot.path, slot.info, local_t, buf);
            try self.textures[idx].updateRgba(buf);
        }
        slot.last_uploaded_frame = target_frame;
    }
};
