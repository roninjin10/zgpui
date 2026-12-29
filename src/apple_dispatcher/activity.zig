//! Zig rewrite under Apache-2.0 of AppleActivity in zed-industries/gpui
//! crates/gpui_platform_apple/src/dispatcher.rs at
//! 8033604e6b36262fd4548998ff5d0091d824ff37.

const std = @import("std");
const objc = @import("../apple_display/native.zig");
const ActivityGuard = @import("../platform_types/services.zig").ActivityGuard;

extern fn CFStringCreateWithBytes(allocator: ?*anyopaque, bytes: [*]const u8, length: isize, encoding: u32, external: u8) ?objc.Object;
extern fn CFRelease(value: objc.Object) void;

/// NSActivityOptions is an open 64-bit bitmask. Custom combinations can be
/// passed directly to AppleActivity.begin.
pub const ActivityOptions = struct {
    pub const idle_display_sleep_disabled: u64 = 1 << 40;
    pub const idle_system_sleep_disabled: u64 = 1 << 20;
    pub const sudden_termination_disabled: u64 = 1 << 14;
    pub const automatic_termination_disabled: u64 = 1 << 15;
    pub const animation_tracking_enabled: u64 = 1 << 45;
    pub const tracking_enabled: u64 = 1 << 46;
    pub const user_initiated: u64 = 0x00ff_ffff;
    pub const user_initiated_allowing_idle_system_sleep: u64 = user_initiated & ~idle_system_sleep_disabled;
    pub const background: u64 = 0xff;
    pub const latency_critical: u64 = 0xff_0000_0000;
    pub const user_interactive: u64 = user_initiated | latency_critical;
};

/// The returned move-only guard owns one retained token. It may be
/// deinitialized on a different thread, including outside an app run loop.
pub const AppleActivity = struct {
    pub fn preventAppNap(reason: []const u8) !ActivityGuard {
        return begin(reason, ActivityOptions.user_initiated_allowing_idle_system_sleep);
    }

    /// Begin an activity for a nonempty UTF-8 reason. Use a length-delimited
    /// CFString (toll-free bridged to NSString) to preserve embedded NULs.
    pub fn begin(reason: []const u8, options: u64) !ActivityGuard {
        if (reason.len == 0) return error.EmptyActivityReason;
        if (!std.unicode.utf8ValidateSlice(reason)) return error.InvalidUtf8;
        const pool = objc.Pool.init();
        defer pool.deinit();
        const description = CFStringCreateWithBytes(null, reason.ptr, @intCast(reason.len), 0x08000100, 0) orelse return error.OutOfMemory;
        defer CFRelease(description);
        const token = objc.send(?objc.Object, processInfo(), "beginActivityWithOptions:reason:", .{ options, description }) orelse return error.ActivityUnavailable;
        return .init(objc.retain(token), end);
    }

    fn processInfo() objc.Object {
        return objc.send(objc.Object, objc.class("NSProcessInfo"), "processInfo", .{});
    }

    fn end(token: objc.Object) void {
        const pool = objc.Pool.init();
        defer pool.deinit();
        defer objc.release(token);
        objc.send(void, processInfo(), "endActivity:", .{token});
    }
};

test "private activity tokens survive autorelease, end on a foreign thread and release once" {
    const t = std.testing;
    try t.expectEqual(0x00ef_ffff, ActivityOptions.user_initiated_allowing_idle_system_sleep);
    try t.expectError(error.InvalidUtf8, AppleActivity.begin("\xff", 0));
    try t.expectError(error.EmptyActivityReason, AppleActivity.preventAppNap(""));
    var guard = try AppleActivity.preventAppNap("GPUI dispatcher test 🔁");
    defer guard.deinit();
    try t.expect(guard.context != null);
    const worker = try std.Thread.spawn(.{}, ActivityGuard.deinit, .{&guard});
    worker.join();
    try t.expect(guard.context == null);
    var other = try AppleActivity.begin("private\x00activity", ActivityOptions.background);
    defer other.deinit();
    try t.expect(other.context != null);
}
