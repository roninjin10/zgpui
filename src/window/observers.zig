//! Window observers and synchronous close vetoes, ported from GPUI's
//! crates/gpui/src/window.rs at 8033604e6b36 under Apache-2.0.
const std = @import("std");
const Window = @import("../window.zig").Window;
const sub = @import("../subscription.zig");
const common = @import("../element/common.zig");
const p = @import("../platform.zig");
const t = p.types;
const invoke = @import("../entity.zig").invoke;

const Event = union(enum) {
    visibility: t.WindowVisibility,
    appearance,
    button_layout,
    display,
    insets: t.WindowInsets,
};
const Kind = std.meta.Tag(Event);
const Handler = p.Callback(fn (*Window, Event) void);
const Veto = p.Callback(fn (*Window) bool);
const Set = sub.SubscriberSet(Kind, Handler);
const Delivery = struct {
    w: *Window,
    event: Event,
    fn visit(self: Delivery, cb: *Handler) bool {
        cb.invoke(.{ self.w, self.event });
        return true;
    }
};
pub const Observers = struct {
    listeners: ?Set = null,
    close: p.Slot(Veto) = .{},

    pub fn deinit(self: *Observers) void {
        self.close.deinit();
        if (self.listeners) |*set| set.deinit();
    }
    pub fn send(self: *Observers, w: *Window, event: Event) void {
        const listeners = self.listeners orelse return;
        listeners.retain(std.meta.activeTag(event), Delivery{ .w = w, .event = event }, Delivery.visit) catch |err| w.app.recordEffectError(err);
    }
};

fn observe(w: *Window, comptime kind: Kind, callback: anytype) !sub.Subscription {
    const host = w.host orelse return error.NoPlatformWindow;
    const observers = &host.observers;
    const a = w.allocator;
    if (observers.listeners == null) observers.listeners = try Set.init(a);
    const F = @TypeOf(callback);
    const C = if (@typeInfo(F) == .@"fn") *const F else F;
    const HandlerState = struct {
        value: C,
        allocator: std.mem.Allocator,
        fn call(self: *@This(), window: *Window, event: Event) void {
            const cb = if (@typeInfo(C) == .pointer) self.value else &self.value;
            const arg = switch (kind) {
                .visibility => .{event.visibility},
                .insets => .{event.insets},
                else => .{},
            };
            common.unwrap(invoke(cb, arg ++ .{ window, window.app })) catch |err| window.app.recordEffectError(err);
        }
        fn release(raw: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            common.drop(self.allocator, &self.value);
            self.allocator.destroy(self);
        }
    };
    const state = try a.create(HandlerState);
    state.* = .{ .value = callback, .allocator = a };
    errdefer a.destroy(state);
    var handler = Handler.init(state, HandlerState.call);
    handler.release = HandlerState.release;
    const result = try observers.listeners.?.insert(kind, handler);
    return result;
}

pub fn observeWindowVisibility(w: *Window, callback: anytype) !sub.Subscription {
    return observe(w, .visibility, callback);
}
pub fn observeWindowAppearance(w: *Window, callback: anytype) !sub.Subscription {
    return observe(w, .appearance, callback);
}
pub fn observeButtonLayoutChanged(w: *Window, callback: anytype) !sub.Subscription {
    return observe(w, .button_layout, callback);
}
pub fn observeWindowDisplay(w: *Window, callback: anytype) !sub.Subscription {
    return observe(w, .display, callback);
}
pub fn observeInsets(w: *Window, callback: anytype) !sub.Subscription {
    return observe(w, .insets, callback);
}

/// Replace the veto callback. A failed check preserves the window and
/// stores the error for Application.check(). Direct removal bypasses it.
pub fn onWindowShouldClose(w: *Window, callback: anytype) !void {
    const host = w.host orelse return error.NoPlatformWindow;
    const F = @TypeOf(callback);
    const C = if (@typeInfo(F) == .@"fn") *const F else F;
    const Capture = struct {
        value: C,
        pub fn deinit(self: *@This(), a: std.mem.Allocator) void {
            common.drop(a, &self.value);
        }
        fn call(self: *@This(), window: *Window) bool {
            const cb = if (@typeInfo(C) == .pointer) self.value else &self.value;
            return common.unwrap(invoke(cb, .{ window, window.app })) catch |err| {
                window.app.recordEffectError(err);
                return false;
            };
        }
    };
    const first = host.observers.close.value == null;
    host.observers.close.replace(try Veto.initOwned(w.allocator, Capture{ .value = callback }, Capture.call));
    if (first) host.installCloseVeto();
}
