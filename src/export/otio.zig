//! Flattened OpenTimelineIO handoff. The movie is already cut to the delivered
//! range, while Dolly's persistent bounce files start at timeline frame zero.
const std = @import("std");
const render = @import("render_4k.zig");
const stage = @import("../project/stage.zig");
const timeline = @import("../project/timeline.zig");
const safe_fs = @import("../project/safe_fs.zig");
const Allocator = std.mem.Allocator;
const paths = std.Io.Dir.path;

pub const AudioRangeMode = enum { full_timeline, trimmed_to_range };
pub const AudioMode = enum { stems, master, video_only };
pub const StemPath = struct { id: []const u8, path: []const u8 };

/// Paths are filesystem paths relative to the working directory or absolute.
/// Only the serialized URLs are relative to the sidecar.
pub const OtioOptions = struct {
    out_path: []const u8,
    video_path: []const u8,
    stage_path: ?[]const u8 = null,
    frame_range: ?render.FrameRange = null,
    master_audio_path: ?[]const u8 = null,
    /// Explicit locations take precedence over discovery. Per-id overrides
    /// can be combined with stems_dir for the rest of the active stems.
    stems_dir: ?[]const u8 = null,
    stem_paths: []const StemPath = &.{},
    /// Discover a complete bounce in <audio_dir>/stems. Defaults to the
    /// master WAV's directory, then the sidecar's isolated bounce or legacy audio/.
    include_stems: bool = false,
    audio_dir: ?[]const u8 = null,
    /// Discover this render's files before publication, keeping final paths in URLs.
    staged_audio_dir: ?[]const u8 = null,
    /// Required for external audio with a nonzero start. For 'dolly render'
    /// use full_timeline even when the muxed movie is a subrange.
    audio_range_mode: ?AudioRangeMode = null,
    has_embedded_audio: ?bool = null,
    use_file_urls: bool = false,
};

pub const OtioSummary = struct {
    out_path: []const u8,
    video_url: []const u8,
    audio_mode: AudioMode,
    audio_tracks: usize,
    marker_count: usize,
    frame_count: u64,
    fps: u32,

    pub fn deinit(self: OtioSummary, allocator: Allocator) void {
        allocator.free(self.out_path);
        allocator.free(self.video_url);
    }
};

pub const StemUrl = struct { id: []const u8, url: []const u8 };
/// Already encoded URLs. Supply only active stems in stage order.
pub const ResolvedPaths = struct {
    video_url: []const u8,
    master_audio_url: ?[]const u8 = null,
    stem_urls: []const StemUrl = &.{},

    fn mode(self: ResolvedPaths) AudioMode {
        if (self.stem_urls.len != 0) return .stems;
        return if (self.master_audio_url != null) .master else .video_only;
    }
};

const RationalTime = struct {
    OTIO_SCHEMA: []const u8 = "RationalTime.1",
    value: u64,
    rate: u32,
};

const TimeRange = struct {
    OTIO_SCHEMA: []const u8 = "TimeRange.1",
    start_time: RationalTime,
    duration: RationalTime,

    fn init(start: u64, duration: u64, fps: u32) TimeRange {
        return .{
            .start_time = .{ .value = start, .rate = fps },
            .duration = .{ .value = duration, .rate = fps },
        };
    }
};

const Marker = struct {
    OTIO_SCHEMA: []const u8 = "Marker.1",
    name: []const u8,
    comment: []const u8,
    color: []const u8,
    // OTIO's v1 -> v2 upgrade overwrites marked_range from the legacy range.
    // Keep both spellings for readers that consume marked_range directly.
    range: TimeRange,
    marked_range: TimeRange,
    metadata: struct { dolly: struct { cue_id: []const u8, kind: []const u8, t_sec: f64 } },
};

fn markerColor(kind: []const u8) []const u8 {
    if (std.mem.eql(u8, kind, "state_cut")) return "CYAN";
    if (std.mem.eql(u8, kind, "audio_beat")) return "RED";
    if (std.mem.eql(u8, kind, "camera_hit")) return "GREEN";
    if (std.mem.eql(u8, kind, "focus_lock")) return "BLUE";
    if (std.mem.eql(u8, kind, "marker")) return "YELLOW";
    return "WHITE";
}

const ExternalReference = struct {
    OTIO_SCHEMA: []const u8 = "ExternalReference.1",
    metadata: struct {} = .{},
    name: []const u8 = "",
    target_url: []const u8,
    available_range: TimeRange,
};

const Clip = struct {
    OTIO_SCHEMA: []const u8 = "Clip.1",
    metadata: struct {} = .{},
    name: []const u8,
    source_range: TimeRange,
    media_reference: ExternalReference,
    effects: [0]struct {} = .{},
    markers: []const Marker = &.{},
};

const Track = struct {
    OTIO_SCHEMA: []const u8 = "Track.1",
    metadata: struct {} = .{},
    name: []const u8,
    kind: enum { Video, Audio },
    source_range: ?TimeRange = null,
    effects: [0]struct {} = .{},
    markers: []const Marker = &.{},
    children: [1]Clip,
};

const Document = struct {
    bytes: []u8,
    marker_count: usize,
    audio_tracks: usize,
    frame_count: u64,
};

fn buildDocument(allocator: Allocator, s: *const stage.Stage, resolved: ResolvedPaths, opts: OtioOptions) !Document {
    const fps = try stage.validateFps(s.meta.fps);
    try stage.validateDuration(s.meta.duration_sec);
    const total = s.totalFrames();
    const range = try render.resolveFrameRange(opts.frame_range, total);
    const count = range.count();
    const mode = resolved.mode();
    if (mode != .video_only and range.start != 0 and opts.audio_range_mode == null)
        return error.MissingAudioRangeMode;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var markers: std.ArrayList(Marker) = .empty;
    const start_sec = timeline.timeSecForFrame(range.start, fps);
    const end_sec = timeline.timeSecForFrame(range.end, fps);
    for (s.cues) |cue| {
        if (!std.math.isFinite(cue.t_sec)) return error.NonFiniteParameter;
        if (cue.t_sec < start_sec or cue.t_sec >= end_sec) continue;
        const frame: u64 = @intFromFloat(@round(cue.t_sec * @as(f64, @floatFromInt(fps))));
        const local = TimeRange.init(@min(frame -| range.start, count - 1), 0, fps);
        try markers.append(a, .{
            .name = cue.label orelse cue.id,
            .comment = try std.fmt.allocPrint(a, "id={s} kind={s}", .{ cue.id, cue.kind }),
            .color = markerColor(cue.kind),
            .range = local,
            .marked_range = local,
            .metadata = .{ .dolly = .{ .cue_id = cue.id, .kind = cue.kind, .t_sec = cue.t_sec } },
        });
    }

    const movie = TimeRange.init(0, count, fps);
    const audio_tracks = if (mode == .master) 1 else resolved.stem_urls.len;
    const tracks = try a.alloc(Track, 1 + audio_tracks);
    tracks[0] = .{
        .kind = .Video,
        .name = "V1 — Dolly Video",
        .children = .{.{
            .name = s.meta.name,
            .source_range = movie,
            .media_reference = .{ .target_url = resolved.video_url, .available_range = movie },
            .markers = markers.items,
        }},
    };

    const full = (opts.audio_range_mode orelse .full_timeline) == .full_timeline;
    for (tracks[1..], 0..) |*track, i| {
        const id = if (mode == .master) "Master Mix" else resolved.stem_urls[i].id;
        const name = if (std.mem.eql(u8, id, "_reverb")) "Reverb Return" else id;
        const url = if (mode == .master) resolved.master_audio_url.? else resolved.stem_urls[i].url;
        track.* = .{
            .kind = .Audio,
            .name = try std.fmt.allocPrint(a, "A{d} — {s}", .{ i + 1, name }),
            .children = .{.{
                .name = name,
                .source_range = TimeRange.init(if (full) range.start else 0, count, fps),
                .media_reference = .{
                    .target_url = url,
                    .available_range = TimeRange.init(0, if (full) total else count, fps),
                },
            }},
        };
    }

    const note = mode != .video_only and (opts.has_embedded_audio orelse (s.audio != null));
    const bytes = try std.json.Stringify.valueAlloc(allocator, .{
        .OTIO_SCHEMA = "Timeline.1",
        .name = s.meta.name,
        .global_start_time = RationalTime{ .value = range.start, .rate = fps },
        .metadata = .{ .dolly = .{
            .schema_version = s.schema_version,
            .stage_name = s.meta.name,
            .fps = fps,
            .seed = s.meta.seed,
            .frame_range = range,
            .audio_mode = mode,
            .stems_pre_master = mode == .stems,
            .has_embedded_audio_note = note,
            .embedded_audio_note = if (note) @as([]const u8, "Use the external audio tracks and mute the movie's embedded mix.") else null,
        } },
        .tracks = .{
            .OTIO_SCHEMA = "Stack.1",
            .metadata = struct {}{},
            .name = "tracks",
            .source_range = @as(?TimeRange, null),
            .effects = [0]struct {}{},
            .markers = [0]Marker{},
            .children = tracks,
        },
    }, .{ .whitespace = .indent_2 });
    return .{ .bytes = bytes, .marker_count = markers.items.len, .audio_tracks = audio_tracks, .frame_count = count };
}

/// No filesystem access. Caller owns the returned bytes.
pub fn renderOtioJson(allocator: Allocator, s: *const stage.Stage, resolved: ResolvedPaths, opts: OtioOptions) ![]u8 {
    try validateStemIds(allocator, s);
    try validateIds(allocator, resolved.stem_urls);
    return (try buildDocument(allocator, s, resolved, opts)).bytes;
}

pub fn isolatedAudioDir(a: Allocator, sidecar: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}.audio", .{sidecar[0 .. sidecar.len - paths.extension(sidecar).len]});
}

fn normalizeStemIdKey(a: Allocator, id: []const u8) ![]const u8 {
    if (comptime @import("builtin").os.tag != .macos) return id;
    const lowered = try a.alloc(u8, id.len);
    for (id, 0..) |c, i| lowered[i] = std.ascii.toLower(c);
    return lowered;
}

fn validateIds(a: Allocator, stems: anytype) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    var seen = std.StringHashMap(void).init(scratch);
    for (stems) |stem| {
        const key = try normalizeStemIdKey(scratch, stem.id);
        if (std.mem.eql(u8, key, "_reverb")) return error.ReservedStemId;
        if ((try seen.getOrPut(key)).found_existing) return error.DuplicateStemId;
    }
}

pub fn validateStemIds(a: Allocator, s: *const stage.Stage) !void {
    const audio = s.audio orelse return;
    try validateIds(a, audio.stems orelse return);
}

fn stemExists(path: []const u8) !bool {
    const stat = std.Io.Dir.cwd().statFile(safe_fs.defaultIo(), path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    if (stat.kind != .file) return error.InvalidMediaPath;
    return true;
}

const Resolver = struct {
    a: Allocator,
    cwd: []const u8,
    out: []const u8,
    existing_out: ?[]const u8,
    file_urls: bool,

    fn existingPath(a: Allocator, path: []const u8) !?[]const u8 {
        return std.Io.Dir.cwd().realPathFileAlloc(safe_fs.defaultIo(), path, a) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
    }

    fn mediaUrl(self: Resolver, path: []const u8) ![]const u8 {
        if (path.len == 0) return error.InvalidMediaPath;
        const absolute = try paths.resolve(self.a, &.{ self.cwd, path });
        if (render.pathsOverlap(self.out, absolute)) return error.OutputPathCollision;
        // Keep aliases in portable URLs, but never replace the media behind one.
        if (self.existing_out) |out| {
            if (try existingPath(self.a, path)) |media| {
                if (render.pathsOverlap(out, media)) return error.OutputPathCollision;
            }
        }
        const raw = if (self.file_urls) absolute else try paths.relativeAllocPosix(self.a, self.cwd, paths.dirname(self.out).?, absolute);
        var encoded: std.ArrayList(u8) = .empty;
        if (self.file_urls) try encoded.appendSlice(self.a, "file://");
        const hex = "0123456789ABCDEF";
        for (raw) |c| switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '.', '_', '~', '/' => try encoded.append(self.a, c),
            else => try encoded.appendSlice(self.a, &.{ '%', hex[c >> 4], hex[c & 15] }),
        };
        return encoded.items;
    }

    fn stems(self: Resolver, s: *const stage.Stage, opts: OtioOptions) ![]const StemUrl {
        try validateIds(self.a, opts.stem_paths);
        const audio = s.audio orelse stage.AudioSpec{};
        const explicit = opts.stems_dir != null or opts.stem_paths.len != 0;
        if (!explicit and !opts.include_stems) return &.{};
        var ids: std.ArrayList([]const u8) = .empty;
        if (audio.stems) |list| {
            for (list) |stem| if (!stem.mute) {
                try ids.append(self.a, stem.id);
            };
        } else if (audio.path != null) {
            // mixer.bounce upgrades a legacy single WAV to this stem.
            try ids.append(self.a, "bed");
        }
        const audio_dir = opts.audio_dir orelse if (opts.master_audio_path) |wav|
            paths.dirname(wav) orelse "."
        else blk: {
            const isolated = try isolatedAudioDir(self.a, opts.out_path);
            const isolated_probe = if (opts.include_stems)
                try paths.join(self.a, &.{ isolated, "stems" })
            else
                isolated;
            if (try existingPath(self.a, isolated_probe) != null) break :blk isolated;
            break :blk try paths.join(self.a, &.{ paths.dirname(opts.video_path) orelse ".", "audio" });
        };
        const dir = opts.stems_dir orelse try paths.join(self.a, &.{ audio_dir, "stems" });
        const scan_dir = if (opts.staged_audio_dir) |tmp| try paths.join(self.a, &.{ tmp, "stems" }) else dir;
        var urls: std.ArrayList(StemUrl) = .empty;
        for (ids.items) |id| {
            if (!safe_fs.isSafePathSegment(id)) return error.UnsafeStemId;
            const path = for (opts.stem_paths) |item| {
                if (std.mem.eql(u8, item.id, id)) {
                    if (opts.include_stems and !try stemExists(item.path)) return error.IncompleteStemSet;
                    break item.path;
                }
            } else blk: {
                if (explicit and opts.stems_dir == null) return error.IncompleteStemSet;
                const name = try std.fmt.allocPrint(self.a, "{s}.wav", .{id});
                if (!try stemExists(try paths.join(self.a, &.{ scan_dir, name }))) continue;
                break :blk try paths.join(self.a, &.{ dir, name });
            };
            try urls.append(self.a, .{ .id = id, .url = try self.mediaUrl(path) });
        }
        // A partial discovery would silently drop part of the score.
        if (urls.items.len == 0 and !explicit and opts.master_audio_path != null) return &.{};
        if (urls.items.len != ids.items.len or urls.items.len == 0) return error.IncompleteStemSet;
        if ((opts.include_stems or opts.stems_dir != null) and try stemExists(try paths.join(self.a, &.{ scan_dir, "_reverb.wav" }))) {
            try urls.append(self.a, .{
                .id = "_reverb",
                .url = try self.mediaUrl(try paths.join(self.a, &.{ dir, "_reverb.wav" })),
            });
        }
        return urls.items;
    }
};

/// Atomically publish the sidecar. Call summary.deinit(allocator) when done.
pub fn exportOtio(allocator: Allocator, project_dir: []const u8, s: *const stage.Stage, opts: OtioOptions) !OtioSummary {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try validateStemIds(a, s);
    const cwd = try std.Io.Dir.cwd().realPathFileAlloc(safe_fs.defaultIo(), ".", a);
    if (!safe_fs.isSafePathSegment(paths.basename(opts.out_path))) return error.UnsafePathSegment;
    const out = try paths.resolve(a, &.{ cwd, opts.out_path });
    if (opts.staged_audio_dir != null and opts.master_audio_path != null) {
        const final_audio = paths.dirname(opts.master_audio_path.?) orelse ".";
        try render.checkProtectedOutputs(a, project_dir, s, opts.stage_path, &.{ out, final_audio });
    } else {
        try render.checkProtectedOutputs(a, project_dir, s, opts.stage_path, &.{out});
    }
    const resolver = Resolver{
        .a = a,
        .cwd = cwd,
        .out = out,
        .existing_out = try Resolver.existingPath(a, out),
        .file_urls = opts.use_file_urls,
    };
    const resolved = ResolvedPaths{
        .video_url = try resolver.mediaUrl(opts.video_path),
        .master_audio_url = if (opts.master_audio_path) |wav| try resolver.mediaUrl(wav) else null,
        .stem_urls = try resolver.stems(s, opts),
    };
    const doc = try buildDocument(a, s, resolved, opts);
    const path = try allocator.dupe(u8, opts.out_path);
    errdefer allocator.free(path);
    const url = try allocator.dupe(u8, resolved.video_url);
    errdefer allocator.free(url);
    try safe_fs.ensureParentUnderProjectNoSymlink(a, project_dir, out);
    try safe_fs.writeFileAtomicNoSymlink(out, doc.bytes);
    return .{
        .out_path = path,
        .video_url = url,
        .audio_mode = resolved.mode(),
        .audio_tracks = doc.audio_tracks,
        .marker_count = doc.marker_count,
        .frame_count = doc.frame_count,
        .fps = s.meta.fps,
    };
}
