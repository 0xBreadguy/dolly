//! Single-node tear v4 CPU-only host for Dolly's Co-Director & MCP invariants.
//!
//! Exercises Dolly's real `McpServer`, `LiveStudioHost` (Unix-domain socket, `renderer = null`),
//! `StudioApp`, `CpuDriver`, `StageSession`, and on-disk `stage.json` without creating any
//! EGL/CGL GPU context or SDL3 window.
const std = @import("std");
const kiln = @import("kiln");
const dolly = @import("dolly");
const clay = kiln.layout.clay;
const stage_mod = dolly.stage;
const safe_fs = dolly.safe_fs;
const studio_app = dolly.studio_app;
const agent_bridge = dolly.agent_bridge;
const mcp_server = dolly.mcp_server;
const watcher_mod = dolly.watcher;
const json = std.json;
const allocator = std.heap.c_allocator;

var trial_seq: std.atomic.Value(u64) = .init(0);

fn measureStub(str: []const u8, _: u16, size: u16, _: u16, _: ?*anyopaque) clay.c.Clay_Dimensions {
    return .{
        .width = @as(f32, @floatFromInt(str.len)) * @as(f32, @floatFromInt(size)) * 0.55,
        .height = @floatFromInt(size),
    };
}

/// Runs one JSON-RPC 2.0 line through an attached `McpServer` while pumping `live_host.pollOnce()`
/// on the caller thread until the Unix-socket round-trip completes.
fn runSocketClientRpc(
    srv: *mcp_server.McpServer,
    live_host: *agent_bridge.LiveStudioHost,
    req_line: []const u8,
) ![]u8 {
    const Job = struct {
        mcp: *mcp_server.McpServer,
        line: []const u8,
        out: ?[]u8 = null,
        err: ?anyerror = null,
        done: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            defer self.done.store(true, .release);
            var w: std.Io.Writer.Allocating = .init(allocator);
            self.mcp.handleJsonLine(self.line, &w.writer) catch |e| {
                w.deinit();
                self.err = e;
                return;
            };
            self.out = w.toOwnedSlice() catch |e| {
                w.deinit();
                self.err = e;
                return;
            };
        }
    };

    var job = Job{ .mcp = srv, .line = req_line };
    var thr = try std.Thread.spawn(.{}, Job.run, .{&job});

    const timer = safe_fs.Timer.start();
    while (!job.done.load(.acquire) and timer.readMs() < 15_000.0) {
        const n = live_host.pollOnce();
        if (n == 0 and !job.done.load(.acquire)) {
            if (live_host.listenFd()) |lfd| {
                var pfd = [1]std.c.pollfd{.{ .fd = lfd, .events = std.posix.POLL.IN, .revents = 0 }};
                _ = std.c.poll(&pfd, 1, 1);
            } else {
                std.Thread.yield() catch {};
            }
        }
    }
    thr.join();
    if (job.err) |e| return e;
    return job.out orelse error.RpcTimeout;
}

/// Extracts the inner tool text JSON + `isError` from a JSON-RPC 2.0 `tools/call` response.
const ToolCallReply = struct {
    is_error: bool,
    payload: json.Value,
};

fn unwrapMcpToolReply(arena: std.mem.Allocator, raw_rpc: []const u8) !ToolCallReply {
    const trimmed = std.mem.trim(u8, raw_rpc, " \t\r\n");
    const parsed = try json.parseFromSliceLeaky(json.Value, arena, trimmed, .{});
    if (parsed != .object) return error.MalformedRpc;
    if (parsed.object.get("error")) |rpc_err| {
        return .{ .is_error = true, .payload = rpc_err };
    }
    const result = parsed.object.get("result") orelse return error.MissingRpcResult;
    if (result != .object) return error.MalformedRpc;
    const is_err = if (result.object.get("isError")) |v| v == .bool and v.bool else false;
    const content = result.object.get("content") orelse return error.MissingRpcContent;
    if (content != .array or content.array.items.len == 0) return error.MissingRpcContent;
    const text_val = content.array.items[0].object.get("text") orelse return error.MissingRpcText;
    if (text_val != .string) return error.MissingRpcText;
    const inner_trimmed = std.mem.trim(u8, text_val.string, " \t\r\n");
    const inner = json.parseFromSliceLeaky(json.Value, arena, inner_trimmed, .{}) catch json.Value{ .string = inner_trimmed };
    return .{ .is_error = is_err, .payload = inner };
}

fn hashStage(s: *const stage_mod.Stage) u64 {
    const bytes = stage_mod.serializeAlloc(allocator, s) catch return 0;
    defer allocator.free(bytes);
    return std.hash.Wyhash.hash(0xD011_57A6, bytes);
}

fn hashHistoryStack(stack: []const watcher_mod.StageSession.HistoryEntry) u64 {
    var h = std.hash.Wyhash.init(0xD011_4157);
    const len: u64 = stack.len;
    h.update(std.mem.asBytes(&len));
    for (stack) |entry| {
        const src: u8 = @backingInt(entry.source);
        h.update(&[_]u8{src});
        const lbl = entry.label();
        const l_len: u64 = lbl.len;
        h.update(std.mem.asBytes(&l_len));
        h.update(lbl);
        const b_len: u64 = entry.bytes.len;
        h.update(std.mem.asBytes(&b_len));
        h.update(entry.bytes);
    }
    return h.final();
}

const DiskStageInfo = struct {
    has_solo: bool,
    schema_version: []const u8,
    focal_length_mm: f32,
};

fn inspectDiskStage(arena: std.mem.Allocator, stage_path: []const u8) !DiskStageInfo {
    const io = safe_fs.defaultIo();
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, stage_path, arena, .limited(4 * 1024 * 1024));
    const has_solo = std.mem.find(u8, raw, "\"solo\"") != null;
    var loaded = try stage_mod.loadFromSlice(allocator, raw);
    defer loaded.deinit();
    const ver = try arena.dupe(u8, loaded.stage().schema_version);
    return .{
        .has_solo = has_solo,
        .schema_version = ver,
        .focal_length_mm = loaded.stage().lens.focal_length_mm,
    };
}

const Trial = struct {
    trial_dir: []u8,
    sock_dir: []u8,
    live_dir: []u8,
    headless_dir: []u8,
    headless_stage_path: []u8,
    headless_backing_path: []u8,
    headless_save_fail: bool = false,

    // Live Co-Director Studio (v0.2 scored stage) + attached McpServer over real Unix socket
    live_app: *studio_app.StudioApp,
    live_layout: *clay.LayoutContext,
    live_host: *agent_bridge.LiveStudioHost,
    live_mcp: mcp_server.McpServer,

    // Headless CPU-only McpServer (v0.1 stage, lazy CpuDriver) for v0.1 preservation & save-failure rollback
    headless_mcp: mcp_server.McpServer,

    rpc_id: u64 = 0,
    user_edit_seq: u32 = 0,

    fn open(data_dir: []const u8) !Trial {
        const io = safe_fs.defaultIo();
        const seq = trial_seq.fetchAdd(1, .monotonic);
        const pid = std.c.getpid();

        const trial_dir = if (data_dir.len > 0)
            try allocator.dupe(u8, data_dir)
        else
            try std.fmt.allocPrint(allocator, "/tmp/dolly-tear-data-{d}-{d}", .{ pid, seq });
        errdefer allocator.free(trial_dir);
        try safe_fs.ensureDirPath(trial_dir);

        // Keep Unix socket path short so macOS sockaddr_un (104-byte cap) never overflows.
        const sock_dir = try std.fmt.allocPrint(allocator, "/tmp/dth-{d}-{d}", .{ pid, seq });
        errdefer {
            std.Io.Dir.cwd().deleteTree(io, sock_dir) catch {};
            allocator.free(sock_dir);
        }
        try safe_fs.ensureDirPath(sock_dir);

        const live_dir = try std.Io.Dir.path.join(allocator, &.{ trial_dir, "live" });
        errdefer allocator.free(live_dir);
        try safe_fs.ensureDirPath(live_dir);

        const headless_dir = try std.Io.Dir.path.join(allocator, &.{ trial_dir, "headless-v1" });
        errdefer allocator.free(headless_dir);
        try safe_fs.ensureDirPath(headless_dir);

        // 1. Write v0.2 scored stage for live Co-Director Studio (reverb disabled for fast CPU open).
        var scored = stage_mod.makeScoredPreset("tear-live", .macro_reveal);
        scored.meta.duration_sec = 2.0;
        if (scored.audio) |*aud| aud.reverb = null;
        const live_stage_path = try std.Io.Dir.path.join(allocator, &.{ live_dir, "stage.json" });
        defer allocator.free(live_stage_path);
        try stage_mod.saveAtomic(allocator, live_stage_path, &scored);

        // 2. Write v0.1 stage for headless MCP (v0.1 preservation + save-failure rollback).
        var v1 = stage_mod.makePreset("tear-v1", .macro_reveal);
        v1.meta.duration_sec = 4.0;
        const headless_stage_path = try std.Io.Dir.path.join(allocator, &.{ headless_dir, "stage.json" });
        errdefer allocator.free(headless_stage_path);
        try stage_mod.saveAtomic(allocator, headless_stage_path, &v1);

        const headless_backing_path = try std.Io.Dir.path.join(allocator, &.{ headless_dir, "stage-backing.json" });
        errdefer allocator.free(headless_backing_path);

        // 3. Spin up Live StudioApp + Clay layout (1440x810 so film.bloom_intensity starts clipped
        //    and exercises auto-scroll + rollback) + LiveStudioHost (renderer = null, CPU-only).
        const live_app = try studio_app.StudioApp.init(allocator, live_dir);
        errdefer live_app.deinit();
        live_app.deterministic_headless = true;
        live_app.live_mix.async_enabled = false;

        const live_layout = try clay.LayoutContext.init(
            allocator,
            .{ .width = 1440, .height = 810, .max_elements = 4096 },
            measureStub,
            null,
        );
        errdefer live_layout.deinit();

        const live_host = try agent_bridge.LiveStudioHost.init(allocator, live_app, live_layout, .{
            .dir_override = sock_dir,
            .resilient = false,
            .renderer = null,
            .fb_w = 1440,
            .fb_h = 810,
            .logical_w = 1440,
            .logical_h = 810,
        });
        errdefer live_host.deinit();
        live_host.agent_session.renderCurrent(live_host.backendHooks());

        var live_mcp = try mcp_server.McpServer.initWithOptions(allocator, live_dir, .{
            .attach_mode = .attach,
            .socket_dir_override = sock_dir,
            .socket_timeout_ms = 15_000,
        });
        errdefer live_mcp.deinit();

        // 4. Spin up Headless CPU-only McpServer (zero EGL, CpuDriver) and warm up cpu_app.
        var headless_mcp = try mcp_server.McpServer.initWithOptions(allocator, headless_dir, .{
            .attach_mode = .headless,
            .headless_gpu = false,
        });
        errdefer headless_mcp.deinit();
        {
            var warm: std.Io.Writer.Allocating = .init(allocator);
            defer warm.deinit();
            try headless_mcp.handleJsonLine(
                "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"tools/call\",\"params\":{\"name\":\"kiln_snapshot\",\"arguments\":{}}}",
                &warm.writer,
            );
        }

        return .{
            .trial_dir = trial_dir,
            .sock_dir = sock_dir,
            .live_dir = live_dir,
            .headless_dir = headless_dir,
            .headless_stage_path = headless_stage_path,
            .headless_backing_path = headless_backing_path,
            .live_app = live_app,
            .live_layout = live_layout,
            .live_host = live_host,
            .live_mcp = live_mcp,
            .headless_mcp = headless_mcp,
        };
    }

    fn setHeadlessSaveFail(self: *Trial, enable: bool) !void {
        if (self.headless_save_fail == enable) return;
        const io = safe_fs.defaultIo();
        if (enable) {
            // Move stage.json to stage-backing.json and replace stage.json with a relative symlink.
            // `pollExternalReload` reads identical bytes (no reload), while `saveAtomic` rejects the
            // symlink deterministically with `error.SymlinkNotAllowed` (even when running as root).
            try std.Io.Dir.cwd().rename(self.headless_stage_path, std.Io.Dir.cwd(), self.headless_backing_path, io);
            try std.Io.Dir.cwd().symLink(io, "stage-backing.json", self.headless_stage_path, .{});
            self.headless_save_fail = true;
        } else {
            // Restore stage.json as a regular file atomically.
            try std.Io.Dir.cwd().deleteFile(io, self.headless_stage_path);
            try std.Io.Dir.cwd().rename(self.headless_backing_path, std.Io.Dir.cwd(), self.headless_stage_path, io);
            self.headless_save_fail = false;
        }
    }

    fn close(self: *Trial) void {
        self.setHeadlessSaveFail(false) catch {};
        self.headless_mcp.deinit();
        self.live_mcp.deinit();
        self.live_host.deinit();
        self.live_layout.deinit();
        self.live_app.deinit();
        const io = safe_fs.defaultIo();
        std.Io.Dir.cwd().deleteTree(io, self.sock_dir) catch {};
        allocator.free(self.headless_backing_path);
        allocator.free(self.headless_stage_path);
        allocator.free(self.headless_dir);
        allocator.free(self.live_dir);
        allocator.free(self.sock_dir);
        allocator.free(self.trial_dir);
    }

    fn callMcp(self: *Trial, arena: std.mem.Allocator, target: []const u8, tool: []const u8, args: json.Value) ![]const u8 {
        self.rpc_id += 1;
        const args_json = try json.Stringify.valueAlloc(arena, args, .{});
        const req_line = try std.fmt.allocPrint(
            arena,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/call\",\"params\":{{\"name\":{f},\"arguments\":{s}}}}}",
            .{ self.rpc_id, std.json.fmt(tool, .{}), args_json },
        );

        const raw_rpc = if (std.mem.eql(u8, target, "live")) blk: {
            const resp = try runSocketClientRpc(&self.live_mcp, self.live_host, req_line);
            defer allocator.free(resp);
            break :blk try arena.dupe(u8, resp);
        } else if (std.mem.eql(u8, target, "headless")) blk: {
            var w: std.Io.Writer.Allocating = .init(arena);
            try self.headless_mcp.handleJsonLine(req_line, &w.writer);
            break :blk w.written();
        } else return error.UnknownTarget;

        const unwrapped = try unwrapMcpToolReply(arena, raw_rpc);
        var out: std.Io.Writer.Allocating = .init(arena);
        try out.writer.writeAll("{\"is_error\":");
        try out.writer.writeAll(if (unwrapped.is_error) "true" else "false");
        try out.writer.writeAll(",\"payload\":");
        try json.Stringify.value(unwrapped.payload, .{}, &out.writer);
        try out.writer.writeByte('}');
        return out.written();
    }

    fn act(self: *Trial, arena: std.mem.Allocator, command: json.Value) ![]const u8 {
        if (command != .object) return error.InvalidCommand;
        const op_val = command.object.get("op") orelse return error.InvalidCommand;
        if (op_val != .string) return error.InvalidCommand;
        const op = op_val.string;

        if (std.mem.eql(u8, op, "mcp")) {
            const target = (command.object.get("target") orelse return error.MissingTarget).string;
            const tool = (command.object.get("tool") orelse return error.MissingTool).string;
            const args = command.object.get("args") orelse json.Value{ .object = json.ObjectMap.empty };
            return try self.callMcp(arena, target, tool, args);
        }

        if (std.mem.eql(u8, op, "live_socket")) {
            const payload = command.object.get("payload") orelse return error.InvalidCommand;
            const line = try json.Stringify.valueAlloc(arena, payload, .{});
            var w: std.Io.Writer.Allocating = .init(arena);
            try self.live_host.handleCommandJson(line, &w.writer);
            const trimmed = std.mem.trim(u8, w.written(), " \t\r\n");
            const inner = json.parseFromSliceLeaky(json.Value, arena, trimmed, .{}) catch json.Value{ .string = trimmed };
            const is_err = agent_bridge.responseIsError(arena, trimmed);
            var out: std.Io.Writer.Allocating = .init(arena);
            try out.writer.writeAll("{\"is_error\":");
            try out.writer.writeAll(if (is_err) "true" else "false");
            try out.writer.writeAll(",\"payload\":");
            try json.Stringify.value(inner, .{}, &out.writer);
            try out.writer.writeByte('}');
            return out.written();
        }

        if (std.mem.eql(u8, op, "human_toggle_policy")) {
            self.live_app.perform(.agent_policy_toggle);
            self.live_host.agent_session.renderCurrent(self.live_host.backendHooks());
            return json.Stringify.valueAlloc(arena, .{
                .ok = true,
                .policy = self.live_app.agent_policy.value(),
            }, .{});
        }

        if (std.mem.eql(u8, op, "human_set_dragging")) {
            const dragging = (command.object.get("dragging") orelse return error.InvalidCommand).bool;
            const kind_val = command.object.get("kind");
            const use_scrub = kind_val != null and kind_val.? == .string and std.mem.eql(u8, kind_val.?.string, "scrub");
            if (dragging) {
                if (use_scrub) {
                    self.live_app.drag = .scrub;
                    self.live_app.drag_source = .user;
                    self.live_app.picture_drag = false;
                } else {
                    self.live_app.picture_drag = true;
                    self.live_app.drag = .none;
                }
            } else {
                self.live_app.picture_drag = false;
                self.live_app.drag = .none;
            }
            return json.Stringify.valueAlloc(arena, .{
                .ok = true,
                .user_dragging = self.live_app.isUserDragging(),
            }, .{});
        }

        if (std.mem.eql(u8, op, "human_user_edit")) {
            const delta_val = command.object.get("delta") orelse return error.InvalidCommand;
            const delta: f32 = switch (delta_val) {
                .float => |f| @floatCast(f),
                .integer => |i| @floatFromInt(i),
                else => return error.InvalidCommand,
            };
            self.user_edit_seq += 1;
            var lbl_buf: [32]u8 = undefined;
            const lbl = std.fmt.bufPrint(&lbl_buf, "user edit {d}", .{self.user_edit_seq}) catch "user edit";
            self.live_app.session.checkpointWithSource(lbl, .user);
            const cur = self.live_app.session.current.lens.focal_length_mm;
            self.live_app.session.current.lens.focal_length_mm = std.math.clamp(cur + delta, 18.0, 200.0);
            self.live_app.session.markDirty();
            try self.live_app.session.flushSave();
            self.live_host.agent_session.renderCurrent(self.live_host.backendHooks());
            return json.Stringify.valueAlloc(arena, .{
                .ok = true,
                .focal_length_mm = self.live_app.session.current.lens.focal_length_mm,
            }, .{});
        }

        if (std.mem.eql(u8, op, "human_undo")) {
            const had = self.live_app.session.canUndo();
            if (had) {
                self.live_app.perform(.undo);
                try self.live_app.session.flushSave();
                self.live_host.agent_session.renderCurrent(self.live_host.backendHooks());
            }
            return json.Stringify.valueAlloc(arena, .{ .ok = true, .applied = had }, .{});
        }

        if (std.mem.eql(u8, op, "human_redo")) {
            const had = self.live_app.session.canRedo();
            if (had) {
                self.live_app.perform(.redo);
                try self.live_app.session.flushSave();
                self.live_host.agent_session.renderCurrent(self.live_host.backendHooks());
            }
            return json.Stringify.valueAlloc(arena, .{ .ok = true, .applied = had }, .{});
        }

        if (std.mem.eql(u8, op, "live_flush_disk")) {
            try self.live_app.session.flushSave();
            return "{\"ok\":true}";
        }

        if (std.mem.eql(u8, op, "set_headless_save_fail")) {
            const enabled = (command.object.get("enabled") orelse return error.InvalidCommand).bool;
            try self.setHeadlessSaveFail(enabled);
            return json.Stringify.valueAlloc(arena, .{
                .ok = true,
                .headless_save_fail = self.headless_save_fail,
            }, .{});
        }

        return error.UnknownCommand;
    }

    fn observe(self: *Trial, arena: std.mem.Allocator) ![]const u8 {
        const live_disk = try inspectDiskStage(arena, self.live_app.session.stage_path);
        const hl_disk = try inspectDiskStage(arena, self.headless_stage_path);
        const hl_app = self.headless_mcp.cpu_app.?;

        const live_stage_hash = hashStage(&self.live_app.session.current);
        const live_undo_hash = hashHistoryStack(self.live_app.session.undo_stack.items);
        const live_redo_hash = hashHistoryStack(self.live_app.session.redo_stack.items);
        const hl_stage_hash = hashStage(&self.headless_mcp.session.current);
        const hl_app_stage_hash = hashStage(&hl_app.session.current);

        return json.Stringify.valueAlloc(arena, .{
            .live = .{
                .policy = self.live_app.agent_policy.value(),
                .user_dragging = self.live_app.isUserDragging(),
                .focal_length_mm = self.live_app.session.current.lens.focal_length_mm,
                .aperture_fstop = self.live_app.session.current.lens.aperture_fstop,
                .bloom_intensity = self.live_app.session.current.film.bloom_intensity,
                .playhead_sec = self.live_app.vp.playhead_sec,
                .frame = self.live_host.agent_session.clock.frame_index,
                .stage_hash = try std.fmt.allocPrint(arena, "{x:0>16}", .{live_stage_hash}),
                .undo_len = self.live_app.session.undo_stack.items.len,
                .redo_len = self.live_app.session.redo_stack.items.len,
                .undo_hash = try std.fmt.allocPrint(arena, "{x:0>16}", .{live_undo_hash}),
                .redo_hash = try std.fmt.allocPrint(arena, "{x:0>16}", .{live_redo_hash}),
                .last_undo_source = if (self.live_app.session.lastUndoSource()) |src| @tagName(src) else null,
                .batch_depth = self.live_app.session.agent_batch_depth,
                .scroll_y = self.live_app.inspector_scroll.offset[1],
                .dirty = self.live_app.session.dirty,
                .has_bloom_node = self.live_host.agent_session.semantics.find("film.bloom_intensity") != null,
                .disk_has_solo = live_disk.has_solo,
                .disk_schema_version = live_disk.schema_version,
            },
            .headless = .{
                .save_fail = self.headless_save_fail,
                .focal_length_mm = self.headless_mcp.session.current.lens.focal_length_mm,
                .app_focal_length_mm = hl_app.session.current.lens.focal_length_mm,
                .duration_sec = self.headless_mcp.session.current.meta.duration_sec,
                .stage_hash = try std.fmt.allocPrint(arena, "{x:0>16}", .{hl_stage_hash}),
                .app_stage_hash = try std.fmt.allocPrint(arena, "{x:0>16}", .{hl_app_stage_hash}),
                .dirty = self.headless_mcp.session.dirty,
                .app_dirty = hl_app.session.dirty,
                .app_undo_len = hl_app.session.undo_stack.items.len,
                .app_redo_len = hl_app.session.redo_stack.items.len,
                .app_batch_depth = hl_app.session.agent_batch_depth,
                .schema_version = self.headless_mcp.session.current.schema_version,
                .disk_schema_version = hl_disk.schema_version,
                .disk_has_solo = hl_disk.has_solo,
                .disk_focal_length_mm = hl_disk.focal_length_mm,
            },
        }, .{});
    }
};

const Host = struct {
    instance: ?Trial = null,

    const Request = struct {
        v: u8,
        id: u64,
        op: enum { describe, open, act, settle, observe, close },
        dataDir: []const u8 = "",
        action: json.Value = .null,
    };

    fn close(self: *Host) void {
        if (self.instance) |*t| t.close();
        self.instance = null;
    }

    fn dispatch(self: *Host, arena: std.mem.Allocator, req: Request) !?[]const u8 {
        if (req.v != 4) return error.UnsupportedVersion;
        switch (req.op) {
            .describe => return "{\"tests\":[]}",
            .open => {
                self.close();
                self.instance = try Trial.open(req.dataDir);
            },
            .act => if (self.instance) |*t| return try t.act(arena, req.action) else return error.NotOpen,
            .settle, .observe => if (self.instance) |*t| return try t.observe(arena) else return error.NotOpen,
            .close => self.close(),
        }
        return null;
    }

    fn handle(self: *Host, line: []const u8, writer: *std.Io.Writer) !void {
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const req = try json.parseFromSliceLeaky(Request, arena, line, .{ .ignore_unknown_fields = true });
        const result = self.dispatch(arena, req);
        try writer.print("{{\"v\":4,\"id\":{d}", .{req.id});
        if (result) |value| {
            try writer.writeAll(",\"ok\":true");
            if (value) |r| try writer.print(",\"result\":{s}", .{std.mem.trim(u8, r, "\r\n")});
        } else |err| {
            const kind = if (err == error.NotOpen) "not-open" else "defect";
            try writer.print(",\"ok\":false,\"error\":{{\"kind\":\"{s}\",\"message\":\"{s}\"}}", .{ kind, @errorName(err) });
        }
        try writer.writeAll(",\"timers\":");
        try writer.writeAll(if (self.instance != null) "{\"dolly\":null}" else "{}");
        try writer.writeAll(
            \\,"idle":true,"nextTimerNs":null,"out":[],"events":[],"done":[],"nodes":[],"decisions":{"platform":{"decisions":[],"forced":0},"runtime":{"decisions":[],"forced":0}}}
            \\
        );
    }
};

pub fn main() !void {
    const io = safe_fs.defaultIo();
    var in_buf: [64 * 1024]u8 = undefined;
    var out_buf: [64 * 1024]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(io, &in_buf);
    var output = std.Io.File.stdout().writerStreaming(io, &out_buf);
    var host = Host{};
    defer host.close();
    try kiln.headless.driver.processNdjsonStream(allocator, &input.interface, &output.interface, &host, Host.handle);
}
