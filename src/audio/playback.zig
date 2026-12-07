const std = @import("std");
const kiln = @import("kiln");
const sdl = kiln.host.sdl3.sdl;
const wav_mod = @import("wav.zig");

// Local shim (https://github.com/0xBreadguy/kiln/issues/33): `kiln.host.sdl3.sdl` omits `SDL_SetAudioStreamGain`.
extern "c" fn SDL_SetAudioStreamGain(stream: ?*sdl.SDL_AudioStream, gain: f32) bool;

/// Thin SDL3 audio stream bridge for `dolly open` interactive desktop playback ONLY.
/// Never referenced by `dolly render`, `dolly bounce`, `dolly mcp`, or headless tests.
/// During playback, the audio device's consumed sample count is the master playhead clock.
pub const AudioPlayer = struct {
    stream: ?*sdl.SDL_AudioStream = null,
    active: bool = false,
    playing: bool = false,
    muted: bool = false,
    /// Sample index in the cached 48 kHz buffer that has been pushed into SDL's queue.
    pushed_sample: usize = 0,
    total_samples: usize = 0,

    pub fn init() AudioPlayer {
        if (!sdl.SDL_InitSubSystem(sdl.SDL_INIT_AUDIO)) {
            std.log.warn("SDL3 audio unavailable ({s}); continuing silent.", .{sdl.SDL_GetError()});
            return .{};
        }
        const spec = sdl.SDL_AudioSpec{
            .format = sdl.SDL_AUDIO_F32,
            .channels = @intCast(wav_mod.CHANNELS),
            .freq = @intCast(wav_mod.SAMPLE_RATE),
        };
        const stream = sdl.SDL_OpenAudioDeviceStream(sdl.SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK, &spec, null, null);
        if (stream == null) {
            std.log.warn("SDL3 audio device open failed ({s}); continuing silent.", .{sdl.SDL_GetError()});
            return .{};
        }
        return .{
            .stream = stream,
            .active = true,
        };
    }

    pub fn deinit(self: *AudioPlayer) void {
        if (self.stream) |st| {
            _ = sdl.SDL_PauseAudioStreamDevice(st);
            sdl.SDL_DestroyAudioStream(st);
            self.stream = null;
        }
        if (self.active) {
            sdl.SDL_QuitSubSystem(sdl.SDL_INIT_AUDIO);
            self.active = false;
        }
    }

    /// Silences or restores the speakers without touching the film's sound or the export.
    pub fn setMuted(self: *AudioPlayer, muted: bool) void {
        const st = self.stream orelse return;
        if (muted == self.muted) return;
        self.muted = muted;
        _ = SDL_SetAudioStreamGain(st, if (muted) 0.0 else 1.0);
    }

    pub fn setPlaying(self: *AudioPlayer, want_play: bool, playhead_sec: f64, total_samples: usize) void {
        const st = self.stream orelse return;
        self.total_samples = total_samples;
        if (want_play and !self.playing) {
            self.seek(playhead_sec, total_samples);
            _ = sdl.SDL_ResumeAudioStreamDevice(st);
            self.playing = true;
        } else if (!want_play and self.playing) {
            _ = sdl.SDL_PauseAudioStreamDevice(st);
            _ = sdl.SDL_ClearAudioStream(st);
            self.playing = false;
        }
    }

    pub fn seek(self: *AudioPlayer, playhead_sec: f64, total_samples: usize) void {
        const st = self.stream orelse return;
        _ = sdl.SDL_ClearAudioStream(st);
        self.total_samples = total_samples;
        if (total_samples == 0) {
            self.pushed_sample = 0;
            return;
        }
        const s: usize = @intFromFloat(@round(@max(0.0, playhead_sec) * wav_mod.SAMPLE_RATE_F64));
        self.pushed_sample = s % total_samples;
    }

    /// Tops up SDL's audio queue (~120 ms ahead) from the cached 48 kHz f32 stereo buffer
    /// and returns the exact audible playhead time driven by the audio hardware clock.
    pub fn pumpAndClockSec(self: *AudioPlayer, buf: *const wav_mod.StereoBuffer) ?f64 {
        const st = self.stream orelse return null;
        if (!self.playing or buf.frames == 0) return null;

        self.total_samples = buf.frames;
        const target_queued_bytes: c_int = @intCast((wav_mod.SAMPLE_RATE / 8) * wav_mod.CHANNELS * 4); // ~125 ms
        var queued = sdl.SDL_GetAudioStreamQueued(st);
        if (queued < 0) return null;

        while (queued < target_queued_bytes) {
            const need_frames: usize = @min(2048, buf.frames - self.pushed_sample);
            if (need_frames == 0) {
                self.pushed_sample = 0;
                continue;
            }
            const slice = buf.samples[self.pushed_sample * 2 .. (self.pushed_sample + need_frames) * 2];
            const byte_len: c_int = @intCast(slice.len * @sizeOf(f32));
            if (!sdl.SDL_PutAudioStreamData(st, slice.ptr, byte_len)) break;
            self.pushed_sample += need_frames;
            if (self.pushed_sample >= buf.frames) self.pushed_sample = 0;
            queued += byte_len;
        }

        const final_queued = sdl.SDL_GetAudioStreamQueued(st);
        if (final_queued < 0) return null;
        const queued_frames: usize = @intCast(@divTrunc(final_queued, @as(c_int, wav_mod.CHANNELS * 4)));
        const played: usize = if (self.pushed_sample >= queued_frames)
            self.pushed_sample - queued_frames
        else
            (buf.frames + self.pushed_sample - (queued_frames % buf.frames)) % buf.frames;

        return @as(f64, @floatFromInt(played)) / wav_mod.SAMPLE_RATE_F64;
    }
};
