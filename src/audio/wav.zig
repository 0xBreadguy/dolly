const std = @import("std");
const safe_fs = @import("../project/safe_fs.zig");
const stage_mod = @import("../project/stage.zig");

pub const SAMPLE_RATE: u32 = 48_000;
pub const SAMPLE_RATE_F64: f64 = 48_000.0;
pub const CHANNELS: u32 = 2;

/// Exact integer audio sample count for a stage (`fps ∈ {24, 30, 60}` divides 48000 cleanly).
pub fn samplesForStage(s: *const stage_mod.Stage) usize {
    const spf: u64 = @as(u64, SAMPLE_RATE) / @as(u64, s.meta.fps);
    return @intCast(s.totalFrames() * spf);
}

pub const StereoBuffer = struct {
    /// Interleaved L, R float32 samples (`len == frames * 2`).
    samples: []f32,
    frames: usize,
    sample_rate: u32 = SAMPLE_RATE,

    pub fn initZero(allocator: std.mem.Allocator, frames: usize) !StereoBuffer {
        const samples = try allocator.alloc(f32, frames * 2);
        @memset(samples, 0.0);
        return .{ .samples = samples, .frames = frames };
    }

    pub fn deinit(self: *StereoBuffer, allocator: std.mem.Allocator) void {
        allocator.free(self.samples);
        self.samples = &.{};
        self.frames = 0;
    }

    pub inline fn getL(self: *const StereoBuffer, idx: usize) f32 {
        return self.samples[idx * 2];
    }

    pub inline fn getR(self: *const StereoBuffer, idx: usize) f32 {
        return self.samples[idx * 2 + 1];
    }

    pub inline fn set(self: *StereoBuffer, idx: usize, l: f32, r: f32) void {
        self.samples[idx * 2] = l;
        self.samples[idx * 2 + 1] = r;
    }

    pub inline fn add(self: *StereoBuffer, idx: usize, l: f32, r: f32) void {
        self.samples[idx * 2] += l;
        self.samples[idx * 2 + 1] += r;
    }

    pub fn sha256Hex(self: *const StereoBuffer) [64]u8 {
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        for (self.samples) |v| {
            const bits: u32 = @bitCast(v);
            var le: [4]u8 = undefined;
            std.mem.writeInt(u32, &le, bits, .little);
            h.update(&le);
        }
        var digest: [32]u8 = undefined;
        h.final(&digest);
        return std.fmt.bytesToHex(digest, .lower);
    }
};

/// Writes a canonical 48 kHz stereo IEEE 32-bit float RIFF/WAVE file atomically.
pub fn writeWavF32(allocator: std.mem.Allocator, path: []const u8, buf: *const StereoBuffer) !void {
    if (std.Io.Dir.path.dirname(path)) |dir| {
        if (dir.len > 0) try safe_fs.ensureDirPath(dir);
    }
    const data_bytes: u32 = @intCast(buf.frames * CHANNELS * 4);
    const total_size: usize = 44 + data_bytes;
    var out = try allocator.alloc(u8, total_size);
    defer allocator.free(out);

    // RIFF header
    @memcpy(out[0..4], "RIFF");
    std.mem.writeInt(u32, out[4..8], 36 + data_bytes, .little);
    @memcpy(out[8..12], "WAVE");

    // fmt chunk (IEEE float = 3)
    @memcpy(out[12..16], "fmt ");
    std.mem.writeInt(u32, out[16..20], 16, .little);
    std.mem.writeInt(u16, out[20..22], 3, .little); // WAVE_FORMAT_IEEE_FLOAT
    std.mem.writeInt(u16, out[22..24], @intCast(CHANNELS), .little);
    std.mem.writeInt(u32, out[24..28], buf.sample_rate, .little);
    std.mem.writeInt(u32, out[28..32], buf.sample_rate * CHANNELS * 4, .little);
    std.mem.writeInt(u16, out[32..34], @intCast(CHANNELS * 4), .little);
    std.mem.writeInt(u16, out[34..36], 32, .little);

    // data chunk
    @memcpy(out[36..40], "data");
    std.mem.writeInt(u32, out[40..44], data_bytes, .little);

    var off: usize = 44;
    for (buf.samples) |s| {
        const clean: f32 = if (std.math.isFinite(s)) s else 0.0;
        const bits: u32 = @bitCast(clean);
        std.mem.writeInt(u32, out[off..][0..4], bits, .little);
        off += 4;
    }

    try stage_mod.writeBytesAtomic(path, out);
}

/// Reads a 48 kHz mono or stereo WAV (PCM16, PCM24, or IEEE Float32) into a StereoBuffer.
/// Rejects non-48 kHz files with `error.UnsupportedSampleRate` (use `dolly audio import`).
pub fn readWavStereo48k(allocator: std.mem.Allocator, path: []const u8) !StereoBuffer {
    const io = safe_fs.defaultIo();
    const data = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(256 * 1024 * 1024));
    defer allocator.free(data);

    if (data.len < 44 or !std.mem.eql(u8, data[0..4], "RIFF") or !std.mem.eql(u8, data[8..12], "WAVE")) {
        return error.InvalidWavHeader;
    }

    var audio_format: u16 = 0;
    var num_channels: u16 = 0;
    var sample_rate: u32 = 0;
    var bits_per_sample: u16 = 0;
    var pcm_data: ?[]const u8 = null;

    var pos: usize = 12;
    while (pos + 8 <= data.len) {
        const chunk_id = data[pos .. pos + 4];
        const chunk_sz = std.mem.readInt(u32, data[pos + 4 ..][0..4], .little);
        pos += 8;
        if (pos + chunk_sz > data.len) break;

        if (std.mem.eql(u8, chunk_id, "fmt ") and chunk_sz >= 16) {
            audio_format = std.mem.readInt(u16, data[pos..][0..2], .little);
            num_channels = std.mem.readInt(u16, data[pos + 2 ..][0..2], .little);
            sample_rate = std.mem.readInt(u32, data[pos + 4 ..][0..4], .little);
            bits_per_sample = std.mem.readInt(u16, data[pos + 14 ..][0..2], .little);
            // Handle WAVE_FORMAT_EXTENSIBLE (0xFFFE): subformat tag sits at offset 24
            if (audio_format == 0xFFFE and chunk_sz >= 40) {
                audio_format = std.mem.readInt(u16, data[pos + 24 ..][0..2], .little);
            }
        } else if (std.mem.eql(u8, chunk_id, "data")) {
            pcm_data = data[pos .. pos + chunk_sz];
        }
        pos += chunk_sz + (chunk_sz & 1);
    }

    if (sample_rate != SAMPLE_RATE) {
        std.log.err("WAV '{s}' has sample rate {d} Hz; Dolly requires 48000 Hz. Run `dolly audio import` first.", .{ path, sample_rate });
        return error.UnsupportedSampleRate;
    }
    if (num_channels != 1 and num_channels != 2) return error.UnsupportedChannelCount;
    const raw = pcm_data orelse return error.MissingWavDataChunk;

    const bytes_per_sample: usize = @as(usize, bits_per_sample) / 8;
    if (bytes_per_sample == 0) return error.UnsupportedBitDepth;
    const frame_bytes = bytes_per_sample * @as(usize, num_channels);
    const total_frames = raw.len / frame_bytes;
    // Cap decoded stereo f32 frames to 600s (~230 MiB) so crafted PCM16 mono files can't OOM.
    if (total_frames > @as(usize, SAMPLE_RATE) * 600) return error.AudioTooLong;

    var buf = try StereoBuffer.initZero(allocator, total_frames);
    errdefer buf.deinit(allocator);

    for (0..total_frames) |i| {
        const base = i * frame_bytes;
        const l = try decodeSample(raw[base .. base + bytes_per_sample], audio_format, bits_per_sample);
        const r = if (num_channels == 2)
            try decodeSample(raw[base + bytes_per_sample .. base + frame_bytes], audio_format, bits_per_sample)
        else
            l;
        buf.set(i, l, r);
    }

    return buf;
}

fn decodeSample(bytes: []const u8, format: u16, bits: u16) !f32 {
    if (format == 3 and bits == 32) {
        const b = std.mem.readInt(u32, bytes[0..4], .little);
        const v: f32 = @bitCast(b);
        return if (std.math.isFinite(v)) v else 0.0;
    }
    if (format == 1 and bits == 16) {
        const v = std.mem.readInt(i16, bytes[0..2], .little);
        return @as(f32, @floatFromInt(v)) / 32768.0;
    }
    if (format == 1 and bits == 24) {
        const u: u32 = @as(u32, bytes[0]) | (@as(u32, bytes[1]) << 8) | (@as(u32, bytes[2]) << 16);
        const signed: i32 = if ((u & 0x800000) != 0) @bitCast(u | 0xFF000000) else @intCast(u);
        return @as(f32, @floatFromInt(signed)) / 8388608.0;
    }
    if (format == 1 and bits == 32) {
        const v = std.mem.readInt(i32, bytes[0..4], .little);
        return @as(f32, @floatFromInt(v)) / 2147483648.0;
    }
    return error.UnsupportedWavFormat;
}

/// Converts any audio file (MP3, OGG, FLAC, 44.1k WAV, etc.) once via `ffmpeg` into a canonical
/// 48 kHz stereo float32 WAV and returns the lowercase hex SHA-256 of the written file.
pub fn importWithFfmpeg(allocator: std.mem.Allocator, src_path: []const u8, dst_wav_path: []const u8) ![64]u8 {
    const io = safe_fs.defaultIo();
    if (std.Io.Dir.path.dirname(dst_wav_path)) |dir| {
        if (dir.len > 0) try safe_fs.ensureDirPath(dir);
    }
    const res = try std.process.run(allocator, io, .{
        .argv = &.{
            "ffmpeg",
            "-y",
            "-v",
            "error",
            "-i",
            src_path,
            "-vn",
            "-ac",
            "2",
            "-ar",
            "48000",
            "-c:a",
            "pcm_f32le",
            dst_wav_path,
        },
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(256 * 1024),
    });
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) {
        return error.FfmpegAudioImportFailed;
    }
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, dst_wav_path, allocator, .limited(256 * 1024 * 1024));
    defer allocator.free(raw);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// Reads an arbitrary audio file via ffmpeg into a 48 kHz StereoBuffer (used as fallback for
/// legacy v0.1 beds that might be 44.1 kHz or MP3/OGG).
pub fn decodeViaFfmpeg48k(allocator: std.mem.Allocator, path: []const u8) !StereoBuffer {
    const io = safe_fs.defaultIo();
    const res = try std.process.run(allocator, io, .{
        .argv = &.{
            "ffmpeg",
            "-v",
            "error",
            "-i",
            path,
            "-vn",
            "-ac",
            "2",
            "-ar",
            "48000",
            "-f",
            "f32le",
            "pipe:1",
        },
        .stdout_limit = .limited(256 * 1024 * 1024),
        .stderr_limit = .limited(256 * 1024),
    });
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) {
        return error.FfmpegAudioDecodeFailed;
    }
    const total_frames = res.stdout.len / 8;
    var buf = try StereoBuffer.initZero(allocator, total_frames);
    errdefer buf.deinit(allocator);
    for (0..total_frames) |i| {
        const off = i * 8;
        const bl = std.mem.readInt(u32, res.stdout[off..][0..4], .little);
        const br = std.mem.readInt(u32, res.stdout[off + 4 ..][0..4], .little);
        const fl: f32 = @bitCast(bl);
        const fr: f32 = @bitCast(br);
        buf.set(i, if (std.math.isFinite(fl)) fl else 0.0, if (std.math.isFinite(fr)) fr else 0.0);
    }
    return buf;
}
