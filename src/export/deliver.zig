//! Named container exports from one validated, immutable stage. A dry run performs
//! the same planning and collision checks without creating directories or a GPU.
const std = @import("std");
const render = @import("render_4k.zig");
const otio = @import("otio.zig");
const stage_mod = @import("../project/stage.zig");
const safe_fs = @import("../project/safe_fs.zig");
const paths = std.Io.Dir.path;
const Allocator = std.mem.Allocator;

pub const DeliverOptions = struct {
    project_dir: []const u8,
    spec_path: []const u8,
    only: ?[]const u8 = null,
    json: bool = false,
    dry_run: bool = false,
};

pub const DeliverSpec = struct {
    targets: []const DeliverTarget,
};

pub const DeliverTarget = struct {
    id: []const u8,
    out: []const u8,
    size: ?[]const u8 = null,
    width: ?u32 = null,
    height: ?u32 = null,
    codec: []const u8 = "h264",
    hdr_transfer: ?[]const u8 = null,
    dof_taps: u32 = 256,
    transparent: bool = false,
    frames: ?[]const u8 = null,
    verify_cues: ?bool = null,
    manifest: ?[]const u8 = null,
    poster_frame: ?u64 = null,
    poster_out: ?[]const u8 = null,
    otio: ?bool = null,
};

pub const TargetResult = struct {
    id: []const u8,
    ok: bool = true,
    out_path: []const u8,
    width: u32,
    height: u32,
    sha256: ?[]const u8 = null,
    manifest_path: ?[]const u8,
    poster_out: ?[]const u8,
    report_path: ?[]const u8,
    otio_path: ?[]const u8 = null,
    verification_passed: ?bool = null,
    @"error": ?[]const u8 = null,
};

pub const DeliverSummary = struct {
    arena: std.heap.ArenaAllocator,
    ok: bool = true,
    dry_run: bool,
    targets: []TargetResult,

    pub fn deinit(self: *DeliverSummary) void {
        self.arena.deinit();
    }

    pub fn write(self: *const DeliverSummary, writer: *std.Io.Writer, json: bool) !void {
        if (json) {
            try std.json.Stringify.value(.{ .ok = self.ok, .dry_run = self.dry_run, .targets = self.targets }, .{}, writer);
            try writer.writeByte('\n');
            return;
        }
        for (self.targets) |t| {
            const status: []const u8 = if (self.dry_run) "PLAN" else if (t.ok) "PASS" else "FAIL";
            try writer.print("{s} {s} {d}x{d} -> {s}", .{ status, t.id, t.width, t.height, t.out_path });
            if (t.sha256) |sha| try writer.print(" sha256={s}", .{sha});
            if (t.otio_path) |path| try writer.print(" otio={s}", .{path});
            if (t.verification_passed) |ok| try writer.print(" cues={s}", .{if (ok) "PASS" else "FAIL"});
            if (t.@"error") |err| try writer.print(" ({s})", .{err});
            try writer.writeByte('\n');
        }
    }
};

pub fn parseCliArgs(args: []const []const u8) !DeliverOptions {
    if (args.len == 0 or args[0].len == 0 or std.mem.startsWith(u8, args[0], "--")) return error.MissingProjectDir;
    var opts = DeliverOptions{ .project_dir = args[0], .spec_path = "" };
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--json")) {
            if (opts.json) return error.DuplicateFlag;
            opts.json = true;
        } else if (std.mem.eql(u8, arg, "--dry-run")) {
            if (opts.dry_run) return error.DuplicateFlag;
            opts.dry_run = true;
        } else if (std.mem.eql(u8, arg, "--spec") or std.mem.eql(u8, arg, "--only")) {
            i += 1;
            if (i == args.len or args[i].len == 0 or std.mem.startsWith(u8, args[i], "--")) return error.MissingFlagValue;
            if (std.mem.eql(u8, arg, "--spec")) {
                if (opts.spec_path.len != 0) return error.DuplicateFlag;
                opts.spec_path = args[i];
            } else {
                if (opts.only != null) return error.DuplicateFlag;
                opts.only = args[i];
            }
        } else return error.UnknownFlag;
    }
    if (opts.spec_path.len == 0) return error.MissingSpec;
    return opts;
}

fn parseSpec(a: Allocator, bytes: []const u8) !DeliverSpec {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
    if (value != .object) return error.InvalidDeliverSpec;
    const targets = value.object.get("targets") orelse return error.MissingField;
    if (targets != .array or targets.array.items.len == 0) return error.InvalidTargets;
    // Zig's typed JSON parser also accepts quoted numbers and integral floats.
    // Enforce JSON token types before checking mandatory and unknown fields.
    for (targets.array.items) |target| {
        if (target != .object) return error.InvalidTarget;
        const info = @typeInfo(DeliverTarget).@"struct";
        inline for (info.field_names, info.field_types) |name, field_type| {
            if (target.object.get(name)) |v| {
                const T = switch (@typeInfo(field_type)) {
                    .optional => |opt| opt.child,
                    else => field_type,
                };
                const valid = switch (@typeInfo(T)) {
                    .int => v == .integer,
                    .bool => v == .bool,
                    .pointer => v == .string,
                    else => unreachable,
                };
                if (!valid) return error.InvalidTargetField;
            }
        }
    }
    return std.json.parseFromValueLeaky(DeliverSpec, a, value, .{});
}

const Destinations = struct {
    arena: Allocator,
    root: []const u8,
    reserved: std.ArrayList([]const u8) = .empty,

    fn reserve(self: *Destinations, dest: []const u8) ![]const u8 {
        if (dest.len == 0 or dest[dest.len - 1] == '/' or !safe_fs.isSafePathSegment(paths.basename(dest)) or
            std.mem.findAny(u8, dest, "\\\x00") != null) return error.UnsafeOutputPath;
        const abs = try paths.resolve(self.arena, &.{ self.root, dest });
        if (abs.len <= self.root.len or !std.mem.startsWith(u8, abs, self.root) or
            (self.root.len != 1 and abs[self.root.len] != '/')) return error.UnsafeOutputPath;
        for (self.reserved.items) |other| {
            if (render.pathsOverlap(abs, other)) return error.OutputPathCollision;
        }
        try self.reserved.append(self.arena, abs);
        return abs;
    }
};

const Plan = struct {
    opts: render.RenderOptions,
    poster_frame: ?u64,
    result: TargetResult,

    fn init(dest: *Destinations, s: *const stage_mod.Stage, target: DeliverTarget) !Plan {
        const size = if (target.size) |size| blk: {
            if (target.width != null or target.height != null) return error.ConflictingSize;
            break :blk stage_mod.parseStrictSize(size) orelse return error.InvalidOutputResolution;
        } else if (target.width == null and target.height == null) s.meta.resolution else [2]u32{ target.width orelse return error.MissingWidth, target.height orelse return error.MissingHeight };
        if (size[0] < 64 or size[1] < 64 or size[0] > 7680 or size[1] > 4320) return error.InvalidOutputResolution;
        const codec = std.meta.stringToEnum(render.VideoCodec, target.codec) orelse return error.InvalidCodec;
        const transfer = if (target.hdr_transfer) |name| try stage_mod.HdrTransfer.fromString(name) else null;
        try render.validateHdr(s, transfer orelse s.film.effectiveHdrTransfer(), codec, target.transparent);
        if (codec == .png_seq) return error.InvalidCodec;
        if (codec == .h264 and (size[0] % 2 != 0 or size[1] % 2 != 0)) return error.OddVideoDimensions;
        if (target.transparent and codec != .prores4444) return error.InvalidTransparency;
        if (target.dof_taps == 0 or target.dof_taps > 256) return error.InvalidDofTaps;
        const frames = if (target.frames) |spec| try render.parseFrameRange(spec) else null;
        _ = try render.resolveFrameRange(frames, s.totalFrames());
        if ((target.poster_frame == null) != (target.poster_out == null)) return error.IncompletePoster;
        if (target.poster_frame) |frame| if (frame >= s.totalFrames()) return error.InvalidPosterFrame;

        const out = try dest.reserve(target.out);
        const poster = if (target.poster_out) |p| try dest.reserve(p) else null;
        const manifest = if (target.manifest) |m| try dest.reserve(m) else null;
        const stem = out[0 .. out.len - paths.extension(out).len];
        const sidecar = if (target.otio orelse false) blk: {
            try otio.validateStemIds(dest.arena, s);
            const path = try dest.reserve(try std.fmt.allocPrint(dest.arena, "{s}.otio", .{stem}));
            if (std.Io.Dir.cwd().statFile(safe_fs.defaultIo(), path, .{ .follow_symlinks = false })) |st| {
                if (st.kind == .sym_link) return error.SymlinkNotAllowed;
                if (st.kind != .file) return error.InvalidOutputPath;
            } else |err| if (err != error.FileNotFound) return err;
            break :blk path;
        } else null;
        const verify = target.verify_cues orelse (s.cues.len > 0 or s.audio != null);
        const report = if (verify) try dest.reserve(try std.fmt.allocPrint(dest.arena, "{s}.verify-cues.json", .{stem})) else null;
        const audio = if (s.audio != null) try dest.reserve(try std.fmt.allocPrint(dest.arena, "{s}.audio", .{stem})) else null;
        const ext = paths.extension(out);
        if (!std.ascii.eqlIgnoreCase(ext, ".mov") and (codec == .prores4444 or !std.ascii.eqlIgnoreCase(ext, ".mp4"))) return error.InvalidContainer;
        if (poster) |p| if (!std.ascii.eqlIgnoreCase(paths.extension(p), ".png")) return error.InvalidPosterPath;
        return .{
            .opts = .{
                .project_dir = dest.root,
                .out_path = out,
                .width = size[0],
                .height = size[1],
                .codec = codec,
                .hdr_transfer_override = transfer,
                .otio_path = sidecar,
                .dof_taps = target.dof_taps,
                .transparent = target.transparent,
                .frame_range = frames,
                .verify_cues = verify,
                .verify_report_path = report,
                .manifest_path = manifest,
                .audio_out_dir = audio,
                .hash_output = true,
            },
            .poster_frame = target.poster_frame,
            .result = .{
                .id = target.id,
                .out_path = out,
                .width = size[0],
                .height = size[1],
                .manifest_path = manifest,
                .poster_out = poster,
                .report_path = report,
                .otio_path = sidecar,
            },
        };
    }

    fn execute(self: Plan, allocator: Allocator, a: Allocator, s: *const stage_mod.Stage, result: *TargetResult) !void {
        const film = try render.renderVideo(allocator, s, self.opts);
        if (film.verified) result.verification_passed = true;
        result.sha256 = try a.dupe(u8, &film.output_sha256.?);
        if (result.poster_out) |poster| {
            _ = try render.renderStill(allocator, s, .{
                .project_dir = self.opts.project_dir,
                .out_path = poster,
                .still_frame = self.poster_frame,
                .hdr_transfer_override = .sdr, // Posters are always SDR PNGs.
                .width = self.opts.width,
                .height = self.opts.height,
                .dof_taps = self.opts.dof_taps,
                .transparent = self.opts.transparent,
            });
        }
    }
};

/// --spec is a CLI file path. Target filenames are resolved from the project root.
/// Validation covers the whole spec even when --only selects a subset.
pub fn runDeliver(allocator: Allocator, opts: DeliverOptions) !DeliverSummary {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const io = safe_fs.defaultIo();
    const root = try cwd.realPathFileAlloc(io, opts.project_dir, a);
    const spec_path = try cwd.realPathFileAlloc(io, opts.spec_path, a);
    const spec = try parseSpec(a, try cwd.readFileAlloc(io, spec_path, a, .limited(4 * 1024 * 1024)));
    const stage_path = try paths.join(a, &.{ root, "stage.json" });
    var loaded = try stage_mod.loadFromFile(allocator, stage_path);
    defer loaded.deinit();
    const s = loaded.stage();

    var selected: std.StringHashMapUnmanaged(void) = .empty;
    if (opts.only) |only| {
        var iter = std.mem.splitScalar(u8, only, ',');
        while (iter.next()) |id| {
            if (id.len == 0 or (try selected.getOrPut(a, id)).found_existing) return error.InvalidSelection;
        }
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var plans: std.ArrayList(Plan) = .empty;
    var dest = Destinations{ .arena = a, .root = root };
    try dest.reserved.appendSlice(a, &.{ stage_path, spec_path });
    for (try render.assetReferences(a, s)) |ref| {
        try dest.reserved.append(a, try paths.resolve(a, &.{ root, ref }));
    }
    const first_output = dest.reserved.items.len;
    for (spec.targets) |target| {
        if (target.id.len == 0) return error.InvalidTargetId;
        for (target.id) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return error.InvalidTargetId;
        if ((try seen.getOrPut(a, target.id)).found_existing) return error.DuplicateTargetId;
        const plan = try Plan.init(&dest, s, target);
        if (opts.only == null or selected.remove(target.id)) try plans.append(a, plan);
    }
    if (selected.count() != 0) return error.UnknownTarget;
    // Check stage and media aliases before rendering any target, including in dry runs.
    try render.checkProtectedOutputs(a, root, s, null, dest.reserved.items[first_output..]);
    for (dest.reserved.items[first_output..]) |p| try safe_fs.assertNoSymlinkUnderProject(a, root, p);

    for (plans.items) |plan| {
        if (plan.opts.otio_path != null) {
            if (plan.opts.audio_out_dir) |ad| try render.checkBounceDirectory(a, io, ad);
        }
    }

    const results = try a.alloc(TargetResult, plans.items.len);
    var ok = true;
    for (plans.items, results) |plan, *result| {
        result.* = plan.result;
        if (opts.dry_run) continue;
        plan.execute(allocator, a, s, result) catch |err| {
            ok = false;
            result.ok = false;
            result.@"error" = @errorName(err);
            if (err == error.CueVerificationFailed) result.verification_passed = false;
        };
    }
    return .{ .arena = arena, .ok = ok, .dry_run = opts.dry_run, .targets = results };
}
