//! macOS App Nap opt-out for the live co-director socket.
//!
//! While `dolly open` is hidden, minimized, fully occluded, or behind a locked screen, the live
//! MCP socket is only serviced when `SDL_WaitEventTimeout` wakes the main thread. macOS App Nap
//! may coalesce those timers to seconds for a non-visible app, which would stall agents. Holding
//! an `NSProcessInfo` activity assertion (user-initiated, still allowing idle system sleep) while
//! the listener is bound keeps the socket cadence intact. Everywhere else this is a no-op.

const std = @import("std");
const builtin = @import("builtin");

const is_macos = builtin.os.tag == .macos;

/// `NSActivityUserInitiatedAllowingIdleSystemSleep` (0x00EFFFFF) with the
/// `NSActivitySuddenTerminationDisabled` (1 << 14) and `NSActivityAutomaticTerminationDisabled`
/// (1 << 15) bits masked out: a long-lived activity must not block logout/shutdown.
pub const activity_options: u64 = 0x00EFFFFF & ~@as(u64, (1 << 14) | (1 << 15));

pub const Activity = struct {
    /// Retained `id<NSObject>` token from `beginActivityWithOptions:reason:` (null when inactive).
    token: ?*anyopaque = null,

    /// Begins the activity. Returns an inactive `Activity` on non-macOS targets or if the
    /// Objective-C runtime refuses (never fails the caller).
    pub fn begin(reason: [*:0]const u8) Activity {
        if (comptime !is_macos) return .{};
        // NSProcessInfo raises NSInvalidArgumentException on an empty reason.
        if (reason[0] == 0) return .{};
        return .{ .token = objc.beginActivity(reason) };
    }

    pub fn isActive(self: *const Activity) bool {
        return self.token != null;
    }

    /// Ends the activity (idempotent).
    pub fn end(self: *Activity) void {
        if (comptime is_macos) {
            if (self.token) |t| objc.endActivity(t);
        }
        self.token = null;
    }
};

const objc = if (is_macos) struct {
    const Id = ?*anyopaque;
    const Sel = ?*anyopaque;

    extern fn objc_getClass(name: [*:0]const u8) Id;
    extern fn sel_registerName(name: [*:0]const u8) Sel;
    extern fn objc_msgSend() void;
    extern fn objc_autoreleasePoolPush() ?*anyopaque;
    extern fn objc_autoreleasePoolPop(pool: ?*anyopaque) void;

    // `objc_msgSend` must be called through a fixed-arity prototype matching each selector
    // (variadic calls are ABI-incorrect on arm64).
    const MsgId = *const fn (Id, Sel) callconv(.c) Id;
    const MsgVoid = *const fn (Id, Sel) callconv(.c) void;
    const MsgCStr = *const fn (Id, Sel, [*:0]const u8) callconv(.c) Id;
    const MsgBegin = *const fn (Id, Sel, u64, Id) callconv(.c) Id;
    const MsgEnd = *const fn (Id, Sel, Id) callconv(.c) void;

    fn send(comptime T: type) T {
        return @ptrCast(&objc_msgSend);
    }

    fn processInfo() Id {
        const cls = objc_getClass("NSProcessInfo") orelse return null;
        return send(MsgId)(cls, sel_registerName("processInfo"));
    }

    fn beginActivity(reason: [*:0]const u8) ?*anyopaque {
        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);

        const info = processInfo() orelse return null;
        const string_cls = objc_getClass("NSString") orelse return null;
        const ns_reason = send(MsgCStr)(string_cls, sel_registerName("stringWithUTF8String:"), reason) orelse return null;
        const token = send(MsgBegin)(info, sel_registerName("beginActivityWithOptions:reason:"), activity_options, ns_reason) orelse return null;
        // The token is autoreleased; retain it past the pool so `endActivity:` can use it.
        return send(MsgId)(token, sel_registerName("retain"));
    }

    fn endActivity(token: *anyopaque) void {
        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);
        if (processInfo()) |info| {
            send(MsgEnd)(info, sel_registerName("endActivity:"), token);
        }
        send(MsgVoid)(token, sel_registerName("release"));
    }
} else struct {};
