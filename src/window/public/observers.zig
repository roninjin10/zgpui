//! Zig rewrite under Apache-2.0 of the Window observer, listener_for
//! and handler_for methods in crates/gpui/src/window.rs at 8033604e6b36.
const std = @import("std");
const Window = @import("../../window.zig").Window;
const WindowId = @import("../../platform_types.zig").WindowId;
const app = @import("../../app.zig");
const App = app.App;
const e = @import("../../entity.zig");
const Subscription = @import("../../subscription.zig").Subscription;
const capture = @import("../../window_context/callback.zig").capture;
const common = @import("../../element/common.zig");
const Allocator = std.mem.Allocator;

fn context(w: *const Window, view: anytype) app.Context(@TypeOf(view.*).Value) {
    return .{ .app = w.app, .handle = view };
}

/// Return a weak, owned callback taking (event, window, app). Its body
/// receives (view, event, window, context). A released view is skipped.
pub fn listenerFor(w: *const Window, view: anytype, f: anytype) @TypeOf(context(w, view).listener(f)) {
    return context(w, view).listener(f);
}

fn Handler(comptime T: type, comptime C: type) type {
    return struct {
        const Adapter = struct {
            callback: C,
            pub fn call(self: *@This(), value: *T, _: void, window: *Window, cx: *app.Context(T)) anyerror!void {
                return self.callback.runOwned(.{ value, window, cx });
            }
            pub fn deinit(self: *@This(), a: Allocator) void {
                self.callback.deinit(a);
            }
        };
        inner: @TypeOf(@as(*app.Context(T), undefined).listener(@as(Adapter, undefined))),
        pub fn call(self: *@This(), window: *Window, cx: *App) anyerror!void {
            try self.inner.call({}, window, cx);
        }
        pub fn deinit(self: *@This()) void {
            self.inner.deinit();
        }
    };
}

/// The event-free counterpart of listenerFor. The caller owns the result.
pub fn handlerFor(w: *const Window, view: anytype, f: anytype) Handler(@TypeOf(view.*).Value, @TypeOf(capture(f))) {
    const H = Handler(@TypeOf(view.*).Value, @TypeOf(capture(f)));
    return .{ .inner = context(w, view).listener(H.Adapter{ .callback = capture(f) }) };
}

// A detached subscription must still be able to unsubscribe itself if the
// window disappears before the emitter. App's typed listener owns one ref,
// and the returned cancellation handle owns the other.
const Watch = struct {
    allocator: Allocator,
    refs: usize = 2,
    inner: Subscription,

    fn release(self: *Watch) void {
        self.refs -= 1;
        if (self.refs == 0) self.allocator.destroy(self);
    }
    fn finish(raw: *anyopaque, cancel: bool) void {
        const self: *Watch = @ptrCast(@alignCast(raw));
        if (cancel) self.inner.deinit();
        self.release();
    }
};

const Kind = enum { observe, subscribe, release, global, deferred };

fn Observer(comptime kind: Kind, comptime T: type, comptime E: type, comptime C: type) type {
    return struct {
        const Self = @This();
        id: WindowId,
        watch: if (kind == .deferred) void else *Watch,
        callback: C,

        pub fn deinit(self: *Self, a: Allocator) void {
            if (kind != .deferred) {
                self.watch.inner.detach();
                self.watch.release();
            }
            self.callback.deinit(a);
        }
        pub const call = switch (kind) {
            .observe => changed,
            .subscribe => emitted,
            .release => released,
            .global, .deferred => basic,
        };
        fn changed(self: *Self, handle: *const e.Entity(T), cx: *App) !void {
            try self.deliver(.{handle}, cx);
        }
        fn emitted(self: *Self, handle: *const e.Entity(T), event: *const E, cx: *App) !void {
            try self.deliver(.{ handle, event }, cx);
        }
        fn released(self: *Self, value: *T, cx: *App) !void {
            try self.deliver(.{value}, cx);
        }
        fn basic(self: *Self, cx: *App) !void {
            try self.deliver(.{}, cx);
        }

        fn deliver(self: *Self, args: anytype, cx: *App) anyerror!void {
            const rt = cx.runtime orelse return;
            // Resolve by ID at delivery, including registrations made in a
            // root builder or before root replacement. Never retain a Window.
            const host = rt.lookup(self.id);
            if (host == null or host.?.busy) {
                if (kind != .deferred) self.watch.inner.deinit();
                return;
            }
            const Job = struct {
                callback: *C,
                args: @TypeOf(args),
                pub fn call(job: @This(), _: *const Window.Views.AnyView, w: *Window, a: *App) anyerror!void {
                    try common.unwrap(job.callback.runOwned(job.args ++ .{ w, a }));
                }
            };
            try host.?.handle().update(cx, Job{ .callback = &self.callback, .args = args });
        }
    };
}

fn windowId(w: *Window) !WindowId {
    const host = w.host orelse return error.NoPlatformWindow;
    if (host.closing) return error.WindowClosed;
    return host.id;
}

fn register(w: *Window, comptime kind: Kind, handle: anytype, comptime E: type, f: anytype) !Subscription {
    const id = try windowId(w);
    const T = if (kind == .global) void else @TypeOf(handle.*).Value;
    const watch = try w.allocator.create(Watch);
    errdefer w.allocator.destroy(watch);
    const observer = Observer(kind, T, E, @TypeOf(capture(f))){ .id = id, .watch = watch, .callback = capture(f) };
    const inner = switch (kind) {
        .observe => try w.app.observe(handle, observer),
        .subscribe => try w.app.subscribe(handle, E, observer),
        .release => try w.app.observeRelease(handle, observer),
        .global => try w.app.observeGlobal(E, observer),
        .deferred => unreachable,
    };
    watch.* = .{ .allocator = w.allocator, .inner = inner };
    return .{ .context = watch, .finish_fn = Watch.finish };
}

/// Observe notifications as (*const Entity(T), *Window, *App).
pub fn observe(w: *Window, observed: anytype, f: anytype) !Subscription {
    return register(w, .observe, observed, void, f);
}

/// Observe (*const Entity(T), *const E, *Window, *App) in this window.
pub fn subscribe(w: *Window, emitter: anytype, comptime E: type, f: anytype) !Subscription {
    return register(w, .subscribe, emitter, E, f);
}

/// Borrow the released value one last time as (*T, *Window, *App).
pub fn observeRelease(w: *Window, observed: anytype, f: anytype) !Subscription {
    return register(w, .release, observed, void, f);
}

/// Receive (*Window, *App) when the global of type G changes.
pub fn observeGlobal(w: *Window, comptime G: type, f: anytype) !Subscription {
    return register(w, .global, {}, G, f);
}

/// Run (*Window, *App) after the update, unless the window has closed.
pub fn deferCallback(w: *Window, f: anytype) !void {
    const job = Observer(.deferred, void, void, @TypeOf(capture(f))){
        .id = try windowId(w),
        .watch = {},
        .callback = capture(f),
    };
    try w.app.deferCallback(job);
}
