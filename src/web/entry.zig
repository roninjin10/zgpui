//! Browser ABI for a single WebPlatform. Exports are linked only when the
//! executable explicitly calls exportHost at comptime.
const std = @import("std");
const h = @import("host.zig");
const T = @import("platform.zig").WebPlatform;
pub const allocator = @import("heap.zig").allocator;
const a = allocator;
var active: ?*T = null;
/// Borrow the active browser host for the lifetime of its application.
/// Use this for callbacks or direct access to the native browser services.
pub fn current() ?*T {
    return active;
}
pub fn bind(platform: ?*T) void {
    active = platform;
}
pub fn exportHost() void {
    @import("threads.zig").exportHost();
    if (@import("threads.zig").enabled) @export(&alive, .{ .name = "gpui_request_live" });
    @export(&allocate, .{ .name = "gpui_allocate" });
    @export(&release, .{ .name = "gpui_release" });
    @export(&event, .{ .name = "gpui_event" });
}
fn alive(id: u32) callconv(.c) u32 {
    const platform = active orelse return 0;
    return @intFromBool(platform.hub.contains(id));
}
fn allocate(len: usize) callconv(.c) usize {
    if (len == 0) return 0;
    return @intFromPtr((a.alloc(u8, len) catch return 0).ptr);
}
fn release(ptr: usize, len: usize) callconv(.c) void {
    if (len != 0 and ptr != 0) a.free(@as([*]u8, @ptrFromInt(ptr))[0..len]);
}
fn event(code: u32, id: u32, flags: u32, x: f64, y: f64, w: f64, height: f64, time: f64, extra: f64, ptr: usize, n: usize, m: usize) callconv(.c) u32 {
    const platform = active orelse return 0;
    const op = std.enums.fromInt(h.Event, code) orelse return 0;
    const bytes: []const u8 = if (n == 0 and m == 0) "" else @as([*]const u8, @ptrFromInt(ptr))[0 .. n + m];
    return @intFromBool(platform.deliver(op, .{ .id = id, .flags = flags, .x = x, .y = y, .w = w, .h = height, .time = time, .extra = extra, .text = bytes[0..n], .data = bytes[n..] }) catch |err| {
        std.log.err("Browser callback {s} failed ({s})", .{ @tagName(op), @errorName(err) });
        return 0;
    });
}
pub fn io() std.Io {
    const V = struct {
        fn now(_: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            return h.timestamp((h.Host{}).call(.now, .{ .flags = @intFromBool(clock == .real) }));
        }
        fn random(_: ?*anyopaque, bytes: []u8) void {
            (h.Host{}).send(.random, .{ .out = bytes });
        }
        const table = blk: {
            var dispatch_table = std.Io.failing.vtable.*;
            @import("threads.zig").install(&dispatch_table);
            dispatch_table.now = now;
            dispatch_table.random = random;
            break :blk dispatch_table;
        };
    };
    return .{ .userdata = null, .vtable = &V.table };
}
