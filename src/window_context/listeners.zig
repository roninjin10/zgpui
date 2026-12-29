//! Window-aware entity callbacks. Native Zig rewrite of
//! crates/gpui/src/app/context.rs and app.rs under Apache-2.0.
const std = @import("std");
const e = @import("../entity.zig");
const app = @import("../app.zig");
const App = app.App;
const Window = @import("../window.zig").Window;
const WindowId = @import("../platform_types.zig").WindowId;
const Subscription = @import("../subscription.zig").Subscription;
const wc = @import("../window_context.zig");
const capture = @import("callback.zig").capture;
const common = @import("../element/common.zig");
const Allocator = std.mem.Allocator;

/// The next-frame closure holds the entity strongly through the callback or
/// window destruction, even if the caller releases its last external handle.
pub fn onNextFrameIn(context: anytype, window: *Window, f: anytype) !void {
    if (context.app != window.app) return error.WrongContext;
    var pin = try context.entity();
    errdefer pin.deinit();
    const cb = capture(f);
    const Frame = struct {
        entity: @TypeOf(pin),
        callback: @TypeOf(cb),
        pub fn call(self: *@This(), w: *Window, cx: *App) !void {
            try invokeIn(&self.entity, w, cx, &self.callback);
        }
        pub fn deinit(self: *@This(), a: Allocator) void {
            self.callback.deinit(a);
            self.entity.deinit();
        }
    };
    try window.onNextFrame(Frame{ .entity = pin, .callback = cb });
}

fn invokeIn(entity: anytype, window: *Window, cx: *App, callback: anytype) anyerror!void {
    var lease = try cx.entities.tryLease(entity);
    defer cx.entities.endLease(&lease);
    var context = app.Context(@TypeOf(entity.*).Value){ .app = cx, .handle = entity };
    try common.unwrap(callback.runOwned(.{ lease.getMut(), window, &context }));
}

const Kind = enum { deferred, observe, subscribe, global, release };

/// Context's existing listener storage owns the weak references and handles
/// delayed activation, failed registration and unsubscribe during dispatch.
fn Handler(comptime kind: Kind, comptime T: type, comptime U: type, comptime E: type, comptime Cb: type) type {
    return struct {
        const Self = @This();
        id: WindowId,
        callback: Cb,

        pub fn deinit(self: *Self, a: Allocator) void {
            self.callback.deinit(a);
        }

        pub const call = switch (kind) {
            .deferred, .global => basic,
            .observe => observe,
            .subscribe => subscribe,
            .release => release,
        };

        fn basic(self: *Self, value: *T, context: *app.Context(T)) !void {
            return self.deliver(value, .{}, context);
        }

        fn observe(self: *Self, value: *T, other: *const e.Entity(U), context: *app.Context(T)) !void {
            return self.deliver(value, .{other}, context);
        }

        fn subscribe(self: *Self, value: *T, other: *const e.Entity(U), event: *const E, context: *app.Context(T)) !void {
            return self.deliver(value, .{ other, event }, context);
        }

        fn release(self: *Self, value: *T, other: *U, context: *app.Context(T)) !void {
            return self.deliver(value, .{other}, context);
        }

        fn deliver(self: *Self, value: *T, args: anytype, context: *app.Context(T)) !void {
            const Job = struct {
                callback: *Cb,
                value: *T,
                args: @TypeOf(args),
                context: *app.Context(T),
                pub fn call(job: @This(), window: *Window, _: *App) anyerror!void {
                    try common.unwrap(job.callback.runOwned(.{job.value} ++ job.args ++ .{ window, job.context }));
                }
            };
            const job = Job{ .callback = &self.callback, .value = value, .args = args, .context = context };
            if (kind == .global or kind == .release) {
                try fixed(context.app, self.id, job);
            } else {
                if (wc.withWindow(context.app, context.entityId(), job)) |result| try result;
            }
        }
    };
}

fn handler(comptime kind: Kind, context: anytype, window: *const Window, comptime U: type, comptime E: type, f: anytype) !Handler(kind, @TypeOf(context.handle.*).Value, U, E, @TypeOf(capture(f))) {
    if (window.app != context.app) return error.WrongContext;
    const host = window.host orelse return error.NoPlatformWindow;
    if (kind != .global and kind != .release) try wc.ensureWindow(context.app, context.entityId(), host.id);
    return .{ .id = host.id, .callback = capture(f) };
}

/// Run once after the current update, resolving the entity's window then.
pub fn deferIn(context: anytype, window: *const Window, f: anytype) !void {
    try context.deferCallback(try handler(.deferred, context, window, void, void, f));
}

/// Observe changes in the owner's current window. A temporarily missing
/// window skips this delivery and keeps the subscription active.
pub fn observeIn(context: anytype, other: anytype, window: *const Window, f: anytype) !Subscription {
    return context.observe(other, try handler(.observe, context, window, @TypeOf(other.*).Value, void, f));
}

/// Observe a typed event in the subscriber's current window.
pub fn subscribeIn(context: anytype, other: anytype, comptime E: type, window: *const Window, f: anytype) !Subscription {
    return context.subscribe(other, E, try handler(.subscribe, context, window, @TypeOf(other.*).Value, E, f));
}

/// Global observers and release listeners stay bound to the captured window.
pub fn observeGlobalIn(context: anytype, comptime G: type, window: *const Window, f: anytype) !Subscription {
    return context.observeGlobal(G, try handler(.global, context, window, void, void, f));
}

pub fn observeReleaseIn(context: anytype, other: anytype, window: *const Window, f: anytype) !Subscription {
    return context.observeRelease(other, try handler(.release, context, window, @TypeOf(other.*).Value, void, f));
}

fn fixed(cx: *App, id: WindowId, callback: anytype) !void {
    const rt = cx.runtime orelse return;
    const host = rt.lookup(id) orelse return;
    if (host.busy) return;
    var context = wc.ScopedWindowContext.init(cx, host.handle());
    defer context.deinit();
    try context.update(callback);
}

/// The entity's value is borrowed after its final strong handle was dropped.
pub fn onReleaseIn(context: anytype, window: *const Window, f: anytype) !Subscription {
    if (context.app != window.app) return error.WrongContext;
    const host = window.host orelse return error.NoPlatformWindow;
    const T = @TypeOf(context.handle.*).Value;
    const cb = capture(f);
    const Release = struct {
        id: WindowId,
        callback: @TypeOf(cb),
        pub fn call(self: *@This(), value: *T, cx: *App) !void {
            const Job = struct {
                callback: *@TypeOf(cb),
                value: *T,
                pub fn call(job: @This(), w: *Window, a: *App) anyerror!void {
                    try common.unwrap(job.callback.runOwned(.{ job.value, w, a }));
                }
            };
            try fixed(cx, self.id, Job{ .callback = &self.callback, .value = value });
        }
        pub fn deinit(self: *@This(), a: Allocator) void {
            self.callback.deinit(a);
        }
    };
    return context.onRelease(Release{ .id = host.id, .callback = cb });
}

/// Receive null if the insertion window closed before observer delivery.
pub const observeNew = App.observeNew;

/// A listener holds a weak handle and quietly stops when its owner is gone.
/// A processor keeps a strong one and returns its callback's result.
fn EventHandler(comptime T: type, comptime Cb: type, comptime strong: bool) type {
    return struct {
        entity: if (strong) e.Entity(T) else e.WeakEntity(T),
        callback: Cb,
        allocator: Allocator,

        pub fn call(self: *@This(), event: anytype, window: *Window, cx: *App) anyerror!if (strong) common.Payload(@TypeOf(self.callback.runOwned(.{ @as(*T, undefined), event, window, @as(*app.Context(T), undefined) }))) else void {
            if (window.app != cx) return error.WrongContext;
            var pin = if (strong) try self.entity.clone() else (try self.entity.upgrade()) orelse return;
            defer pin.deinit();
            cx.startUpdate();
            defer cx.finishUpdate();
            var lease = try cx.entities.tryLease(&pin);
            defer cx.entities.endLease(&lease);
            var context = app.Context(T){ .app = cx, .handle = &pin };
            return self.callback.runOwned(.{ lease.getMut(), event, window, &context });
        }

        pub fn deinit(self: *@This()) void {
            self.callback.deinit(self.allocator);
            self.entity.deinit();
        }
    };
}

pub fn listener(context: anytype, f: anytype) EventHandler(@TypeOf(context.handle.*).Value, @TypeOf(capture(f)), false) {
    return .{ .entity = context.weakEntity(), .callback = capture(f), .allocator = context.app.allocator };
}

pub fn processor(context: anytype, f: anytype) !EventHandler(@TypeOf(context.handle.*).Value, @TypeOf(capture(f)), true) {
    return .{ .entity = try context.entity(), .callback = capture(f), .allocator = context.app.allocator };
}

/// Focusing a leased view must wait until its update has returned.
pub fn focusSelf(context: anytype, window: *const Window) !void {
    if (context.app != window.app) return error.WrongContext;
    const host = window.host orelse return error.NoPlatformWindow;
    var pin = try context.entity();
    errdefer pin.deinit();
    const Focus = struct {
        id: WindowId,
        entity: @TypeOf(pin),
        pub fn call(self: *@This(), cx: *App) !void {
            const Job = struct {
                view: *const @TypeOf(pin),
                pub fn call(job: @This(), w: *Window, a: *App) !void {
                    try wc.focusView(w, a, job.view);
                }
            };
            try fixed(cx, self.id, Job{ .view = &self.entity });
        }
        pub fn deinit(self: *@This()) void {
            self.entity.deinit();
        }
    };
    try context.app.deferCallback(Focus{ .id = host.id, .entity = pin });
}
