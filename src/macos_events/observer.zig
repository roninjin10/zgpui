//! Keyboard selection notifications. Zig rewrite under Apache-2.0 of the
//! keyboard observer in zed-industries/gpui crates/gpui_platform_macos/src/platform.rs
//! at 8033604e6b36262fd4548998ff5d0091d824ff37.

const std = @import("std");
const ns = @import("native.zig");
const Allocator = std.mem.Allocator;

/// Observe AppKit's process-local keyboard selection changes on the main
/// thread. The callback may refresh MacKeyboardLayout, replace itself or
/// deinit this registration. Its context is borrowed until removal.
/// Move the handle, never copy it. deinit is idempotent on the same handle.
pub const KeyboardSourceObserver = struct {
    state: ?*State,

    pub const Callback = struct {
        context: ?*anyopaque = null,
        call: *const fn (?*anyopaque) void,
    };

    const State = struct {
        allocator: Allocator,
        callback: Callback,
        running: bool = false,
        removed: bool = false,
    };

    pub fn init(allocator: Allocator, callback: Callback) !KeyboardSourceObserver {
        if (!ns.onMainThread()) return error.NotMainThread;
        const state = try allocator.create(State);
        state.* = .{ .allocator = allocator, .callback = callback };
        // The local CF center shares NSNotificationCenter.defaultCenter.
        ns.CFNotificationCenterAddObserver(ns.CFNotificationCenterGetLocalCenter(), state, receive, ns.NSTextInputContextKeyboardSelectionDidChangeNotification, null, 4);
        return .{ .state = state };
    }

    /// Replace the callback for subsequent notifications.
    pub fn setCallback(self: *KeyboardSourceObserver, callback: Callback) void {
        std.debug.assert(ns.onMainThread());
        self.state.?.callback = callback;
    }

    pub fn deinit(self: *KeyboardSourceObserver) void {
        const state = self.state orelse return;
        std.debug.assert(ns.onMainThread());
        self.state = null;
        state.removed = true;
        ns.CFNotificationCenterRemoveObserver(ns.CFNotificationCenterGetLocalCenter(), state, ns.NSTextInputContextKeyboardSelectionDidChangeNotification, null);
        if (!state.running) state.allocator.destroy(state);
    }

    fn receive(_: ns.Object, observer: ns.Object, _: ?ns.Object, _: ?ns.Object, _: ?ns.Object) callconv(.c) void {
        // The local center delivers synchronously on the poster's thread.
        if (!ns.onMainThread()) return;
        const state: *State = @ptrCast(@alignCast(observer));
        if (state.running or state.removed) return;
        state.running = true;
        const callback = state.callback;
        callback.call(callback.context);
        state.running = false;
        if (state.removed) state.allocator.destroy(state);
    }
};

/// Exercise the real Foundation-to-CF bridge without changing the input source.
fn postLocalChange() void {
    const center = ns.get(ns.Object, ns.objc_getClass("NSNotificationCenter").?, "defaultCenter");
    const post: *const fn (ns.Object, ns.Selector, ns.Object, ?ns.Object) callconv(.c) void = @ptrCast(&ns.objc_msgSend);
    post(center, ns.sel_registerName("postNotificationName:object:"), ns.NSTextInputContextKeyboardSelectionDidChangeNotification, null);
}

const testing = std.testing;
test "source observer receives native local notifications, replaces and removes itself" {
    const pool = ns.objc_autoreleasePoolPush();
    defer ns.objc_autoreleasePoolPop(pool);
    const Counter = struct {
        observer: KeyboardSourceObserver = .{ .state = null },
        count: usize = 0,

        fn increment(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.count += 1;
        }
        fn first(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.count += 1;
            self.observer.setCallback(.{ .context = self, .call = last });
            postLocalChange();
        }
        fn last(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.count += 10;
            self.observer.deinit();
        }
    };
    var a = Counter{};
    var b = Counter{};
    a.observer = try .init(testing.allocator, .{ .context = &a, .call = Counter.first });
    defer a.observer.deinit();
    b.observer = try .init(testing.allocator, .{ .context = &b, .call = Counter.increment });
    defer b.observer.deinit();
    postLocalChange();
    try testing.expectEqual(1, a.count);
    try testing.expectEqual(2, b.count);
    postLocalChange();
    try testing.expectEqual(11, a.count);
    postLocalChange();
    try testing.expectEqual(11, a.count);
    try testing.expectEqual(4, b.count);
    b.observer.deinit();
    postLocalChange();
    try testing.expectEqual(4, b.count);
}

test "source observer allocation failure leaves no registration" {
    const noop = struct {
        fn call(_: ?*anyopaque) void {}
    }.call;
    try testing.expectError(error.OutOfMemory, KeyboardSourceObserver.init(testing.failing_allocator, .{ .call = noop }));
}
