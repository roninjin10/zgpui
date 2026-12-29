//! Test subscriptions share the application's real lifecycle routes and
//! shutdown queue. Zig rewrite of app/test_context.rs under Apache-2.0.
const std = @import("std");
const App = @import("../app.zig").App;
const events = @import("../application/events.zig");
const Subscription = @import("../subscription.zig").Subscription;
const common = @import("../element/common.zig");
const invoke = @import("../entity.zig").invoke;

pub const Kind = enum { quit, displays, memory, lifecycle, reopen, urls, response };

/// Register directly with the application so events raised by real platform
/// callbacks and test simulation follow the same order and shutdown contract.
pub fn listen(cx: *App, comptime kind: Kind, callback: anytype) !Subscription {
    return switch (kind) {
        .quit => cx.onAppQuit(callback),
        .memory => cx.onMemoryWarning(callback),
        .displays => cx.observeDisplays(callback),
        .lifecycle => cx.onAppLifecycle(callback),
        .response => cx.onSystemNotificationResponse(callback),
        .reopen => events.listen(cx, .reopen, callback),
        .urls => blk: {
            const F = @TypeOf(callback);
            const Adapter = struct {
                app: *App,
                value: if (@typeInfo(F) == .@"fn") *const F else F,
                pub fn call(self: *@This(), urls: []const []const u8) !void {
                    const cb = if (@typeInfo(@TypeOf(self.value)) == .pointer) self.value else &self.value;
                    try common.unwrap(invoke(cb, .{ urls, self.app }));
                }
                pub fn deinit(self: *@This(), a: std.mem.Allocator) void {
                    common.drop(a, &self.value);
                }
            };
            break :blk events.listen(cx, .urls, Adapter{ .app = cx, .value = callback });
        },
    };
}

/// TestAppContext's replacement APIs each retain a single active subscription.
/// Install before cancelling so a failed registration leaves the previous one live.
pub const Slots = struct {
    reopen: Subscription = .{},
    urls: Subscription = .{},
    response: Subscription = .{},
    pub fn replace(self: *Slots, comptime kind: Kind, value: Subscription) void {
        const slot = &@field(self, @tagName(kind));
        var old = slot.*;
        slot.* = value;
        old.deinit();
    }
    pub fn deinit(self: *Slots) void {
        self.reopen.deinit();
        self.urls.deinit();
        self.response.deinit();
    }
};
