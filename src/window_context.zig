//! Scoped GPUI application and window access. Native Zig rewrite under
//! Apache-2.0 of zed-industries/gpui crates/gpui/src/window_context.rs,
//! gpui.rs (AppContext), app/async_context.rs and associated app.rs,
//! app/context.rs and window.rs operations at
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Use WindowContext.init(cx, handle) on a stable application or
//! WindowContext.fromAsync(&existing) for application.AsyncWindowContext.
//! This owns a weak app handle. StrongWindowContext retains the application
//! cell. Neither keeps a platform window open. Clone for another owner and
//! deinit each. ScopedWindowContext.init(cx, handle) borrows *App for use
//! inside an existing App update. All three are main-thread contexts.
//!
//! Functions and objects with pub fn call are accepted. Immediate arguments
//! including *const AnyView, *const Entity(T), *Window and *App are borrowed
//! for one call. Clone before retaining. Queued callbacks move on successful
//! submission, with pointers remaining borrowed. Fallible callback results
//! are flattened into Zig error unions. withWindow preserves the callback's
//! exact result, including any error, within an outer optional.
//!
//! A successful frame selects the most recent window for each entity it
//! rendered. App.observeNew receives the insertion window independently.
//!
//! WindowContext.update takes (window, app). Use updateRoot for the
//! additional borrowed root argument accepted by the existing application
//! context. Entity(T).updateIn and WeakEntity(T).updateIn work directly.
//! Async factories take *WindowContext and may return a plain value, a
//! fallible value, or a scheduler future. spawnIn also supplies a borrowed
//! *const WeakEntity(T) first. Task captures use deinit() with no allocator.
//! A custom prompt presenter can be installed with App.setGlobal(PromptBuilder).
//! Its context is borrowed and must outlive its registration.
const std = @import("std");
const e = @import("entity.zig");
const app = @import("app.zig");
const App = app.App;
const gp = @import("application.zig");
const Window = @import("window.zig").Window;
const AnyView = Window.Views.AnyView;
const p = @import("platform_types.zig");
const exec = @import("executor.zig");
const common = @import("element/common.zig");
const Payload = common.Payload;
const capture = @import("window_context/callback.zig").capture;
const routes = @import("window_context/routes.zig");
const tasks = @import("window_context/tasks.zig");
const callbacks = @import("window_context/listeners.zig");

pub const CreationScope = routes.CreationScope;
pub const prepareFrame = routes.prepareFrame;
pub const recordFrame = routes.recordFrame;
pub const ensureWindow = routes.ensureWindow;

/// Cloneable async context holding a weak reference to the application.
pub const WindowContext = HandleContext(app.AsyncApp);
pub const AsyncWindowContext = WindowContext;
/// Retain the application cell without retaining a window or its root.
pub const StrongWindowContext = HandleContext(app.ApplicationHandle);
/// Use only during the lifetime of the supplied mutable app borrow.
pub const ScopedWindowContext = HandleContext(*App);
/// Deprecated GPUI spelling.
pub const VisualContext = WindowContext;

pub const observeNew = callbacks.observeNew;
pub const onNextFrameIn = callbacks.onNextFrameIn;
pub const deferIn = callbacks.deferIn;
pub const observeIn = callbacks.observeIn;
pub const subscribeIn = callbacks.subscribeIn;
pub const observeGlobalIn = callbacks.observeGlobalIn;
pub const onReleaseIn = callbacks.onReleaseIn;
pub const observeReleaseIn = callbacks.observeReleaseIn;
pub const listener = callbacks.listener;
pub const processor = callbacks.processor;
pub const focusSelf = callbacks.focusSelf;
pub const spawnIn = tasks.spawnIn;
pub const spawnInWithPriority = tasks.spawnInWithPriority;
pub const PromptReceiver = tasks.PromptReceiver;

/// An application can supply the in-window prompt renderer that occupies
/// Window.prompt in GPUI. A fallback is consulted only if the platform
/// declines. A custom builder always handles the prompt itself. Borrowed
/// strings and buttons must be cloned before asynchronous use.
pub const PromptBuilder = struct {
    mode: enum { fallback, custom } = .fallback,
    context: ?*anyopaque = null,
    present: *const fn (?*anyopaque, p.PromptLevel, []const u8, ?[]const u8, []const p.PromptButton, *Window, *App) anyerror!exec.Task(usize),
};

/// Equivalent to Window.to_async. During the initial root builder the root
/// type is not known yet. Untyped updates resolve the live root by ID.
pub fn toAsync(window: *const Window) !WindowContext {
    const host = window.host orelse return error.NoPlatformWindow;
    if (window.app.cell == null) return error.NoApplication;
    return .init(window.app, window.windowHandle() orelse .{ .id = host.id, .root_type = .of(void) });
}

/// Replace a root within the current window lease. The previous root remains
/// live until both construction and cloning for the host have succeeded.
pub fn replaceRoot(window: *Window, cx: *App, comptime V: type, builder: anytype) anyerror!e.Entity(V) {
    if (window.app != cx) return error.WrongContext;
    const host = window.host orelse return error.NoPlatformWindow;
    if (host.closing) return error.WindowClosed;
    if (host.root == null) return error.NoRootView;
    cx.startUpdate();
    defer cx.finishUpdate();
    const acquired = !host.busy;
    if (acquired) host.busy = true;
    defer if (acquired) host.leave();
    const scope = CreationScope.init(cx, host.id);
    defer scope.deinit();
    var view = try buildIn(window, cx, V, builder);
    errdefer view.deinit();
    if (host.closing) return error.WindowClosed;
    const root = AnyView.from(try view.clone());
    if (host.root) |*old| old.deinit();
    host.root = root;
    window.root_view = view.entityId();
    window.refresh();
    return view;
}

fn insert(cx: *App, slot: anytype, build: anytype) anyerror!e.Entity(@TypeOf(slot.*).Value) {
    const target = slot.handle orelse return error.SlotConsumed;
    if (target.any_entity.ref_counts != cx.entities.ref_counts) return error.WrongContext;
    return cx.insertEntity(slot, build);
}

fn buildIn(window: *Window, cx: *App, comptime T: type, builder: anytype) anyerror!e.Entity(T) {
    const cb = capture(builder);
    const Build = struct {
        window: *Window,
        callback: @TypeOf(cb),
        pub fn call(self: @This(), context: *app.Context(T)) anyerror!T {
            return self.callback.run(.{ self.window, context });
        }
    };
    var slot = try cx.reserveEntity(T);
    defer slot.deinit();
    return insert(cx, &slot, Build{ .window = window, .callback = cb });
}

/// Focusable.focusHandle(*const App) returns an owned handle. Validate the
/// entity through the map before calling it and let Window check the registry.
pub fn focusView(window: *Window, cx: *App, entity: anytype) !void {
    if (window.app != cx) return error.WrongContext;
    const value = try cx.entities.tryRead(entity);
    var handle = try common.unwrap(value.focusHandle(@as(*const App, cx)));
    defer handle.deinit();
    try window.focus(&handle, cx);
}

/// Default trait methods for another window context (for example a visual
/// test or benchmark context). Supply Result(T), windowHandle(),
/// updateContextWindow(callback), updateWindowEntity(entity, callback) and
/// the AppContext operations. Result may preserve T or wrap its payload.
pub fn Methods(comptime C: type) type {
    return struct {
        fn build(self: *const C, comptime T: type, builder: anytype, comptime replace: bool) C.Result(anyerror!e.Entity(T)) {
            const cb = capture(builder);
            const Build = struct {
                callback: @TypeOf(cb),
                pub fn call(job: @This(), window: *Window, cx: *App) anyerror!e.Entity(T) {
                    const adapter = if (comptime @typeInfo(@TypeOf(builder)) == .@"fn") builder else job.callback.value;
                    if (replace) return replaceRoot(window, cx, T, adapter);
                    return buildIn(window, cx, T, adapter);
                }
            };
            return self.updateContextWindow(Build{ .callback = cb });
        }

        /// Construct T with (*Window, *Context(T)) in the associated window.
        pub fn newWindowEntity(self: *const C, comptime T: type, builder: anytype) C.Result(anyerror!e.Entity(T)) {
            return build(self, T, builder, false);
        }

        /// Replace the associated window's root with a Render entity.
        pub fn replaceRootView(self: *const C, comptime V: type, builder: anytype) C.Result(anyerror!e.Entity(V)) {
            return build(self, V, builder, true);
        }

        /// Focus in this context's window, even when the entity has moved.
        pub fn focus(self: *const C, entity: anytype) C.Result(anyerror!void) {
            const Focus = struct {
                view: @TypeOf(entity),
                pub fn call(job: @This(), window: *Window, cx: *App) anyerror!void {
                    try focusView(window, cx, job.view);
                }
            };
            return self.updateContextWindow(Focus{ .view = entity });
        }
    };
}

fn ResultOf(comptime R: type) type {
    return anyerror!Payload(R);
}

fn WindowReturn(comptime Cb: type) type {
    return @TypeOf(@as(*const Cb, undefined).run(.{ @as(*Window, undefined), @as(*App, undefined) }));
}

fn RootReturn(comptime Cb: type) type {
    return @TypeOf(@as(*const Cb, undefined).run(.{ @as(*const AnyView, undefined), @as(*Window, undefined), @as(*App, undefined) }));
}

/// Borrow the current live root by ID. A typed window read, in contrast,
/// must still check that the root type has not changed.
fn dispatch(cx: *App, id: p.WindowId, comptime root: bool, callback: anytype) ResultOf(if (root) RootReturn(@TypeOf(capture(callback))) else WindowReturn(@TypeOf(capture(callback)))) {
    const rt = cx.runtime orelse return error.NoApplication;
    const host = rt.lookup(id) orelse return error.WindowClosed;
    const cb = capture(callback);
    const R = if (root) RootReturn(@TypeOf(cb)) else WindowReturn(@TypeOf(cb));
    const Job = struct {
        callback: @TypeOf(cb),
        pub fn call(self: @This(), view: *const AnyView, window: *Window, app_cx: *App) ResultOf(R) {
            if (!root) return self.callback.run(.{ window, app_cx });
            var snapshot = try view.clone();
            defer snapshot.deinit();
            return self.callback.run(.{ @as(*const AnyView, &snapshot), window, app_cx });
        }
    };
    return host.handle().update(cx, Job{ .callback = cb });
}

/// Retain the exact user result separately from dispatch errors. In
/// particular error.WindowBusy returned *by the callback* is a result.
pub fn withWindow(cx: *App, id: e.EntityId, callback: anytype) ?WindowReturn(@TypeOf(capture(callback))) {
    const host = routes.current(cx, id) orelse return null;
    const cb = capture(callback);
    const R = WindowReturn(@TypeOf(cb));
    const Job = struct {
        callback: @TypeOf(cb),
        result: ?R = null,
        pub fn call(self: *@This(), window: *Window, app_cx: *App) void {
            self.result = self.callback.run(.{ window, app_cx });
        }
    };
    var job = Job{ .callback = cb };
    dispatch(cx, host.id, false, &job) catch return null;
    return job.result;
}

fn HandleContext(comptime Owner: type) type {
    const borrowed = Owner == *App;
    const weak = Owner == app.AsyncApp;
    return struct {
        const Self = @This();
        const Defaults = Methods(Self);
        const Access = @import("window_context/app_access.zig").Methods(Self);
        pub const refresh = Access.refresh;
        pub const foregroundExecutor = Access.foregroundExecutor;
        pub const backgroundExecutor = Access.backgroundExecutor;
        pub const isTest = Access.isTest;
        pub const subscribe = Access.subscribe;
        pub const openWindow = Access.openWindow;
        pub const hasGlobal = Access.hasGlobal;
        pub const tryReadGlobal = Access.tryReadGlobal;
        pub const readDefaultGlobal = Access.readDefaultGlobal;
        pub const updateAppGlobal = Access.updateAppGlobal;
        pub const onDrop = Access.onDrop;
        pub const Result = ResultOf;
        pub const newWindowEntity = Defaults.newWindowEntity;
        pub const replaceRootView = Defaults.replaceRootView;
        pub const focus = Defaults.focus;

        app_handle: Owner,
        window: gp.AnyWindowHandle,
        foreground: ?exec.ForegroundExecutor,

        /// A retained context requires a pinned ApplicationHandle-backed App.
        pub fn init(cx: if (borrowed) *App else *const App, handle: gp.AnyWindowHandle) Self {
            return .{
                .app_handle = if (borrowed) cx else if (weak) cx.toAsync() else (app.ApplicationHandle{ .cell = cx.cell.? }).clone(),
                .window = handle,
                .foreground = if (cx.runtime) |rt| rt.foreground.clone() else null,
            };
        }

        /// Clone an existing application.AsyncWindowContext, including after
        /// shutdown. No app borrow or lookup of the associated window occurs.
        pub fn fromAsync(other: *const gp.AsyncWindowContext) WindowContext {
            return newContext(&other.app_handle, other.window);
        }

        /// Borrow the supplied weak app handle and retain a separate clone.
        pub fn newContext(handle: *const app.AsyncApp, window: gp.AnyWindowHandle) WindowContext {
            const cell = handle.cell.?;
            return .{
                .app_handle = handle.clone(),
                .window = window,
                .foreground = if (cell.strong != 0 and cell.app.runtime != null) cell.app.runtime.?.foreground.clone() else null,
            };
        }

        pub fn clone(self: *const Self) Self {
            return .{
                .app_handle = if (borrowed) self.app_handle else self.app_handle.clone(),
                .window = self.window,
                .foreground = if (self.foreground) |fg| fg.clone() else null,
            };
        }

        pub fn deinit(self: *Self) void {
            if (self.foreground) |fg| fg.deinit();
            self.foreground = null;
            if (!borrowed) self.app_handle.deinit();
        }

        /// Give a task its own weak application reference, never a strong
        /// owner or a borrowed stack address.
        pub fn toWeak(self: *const Self) !WindowContext {
            if (borrowed and self.app_handle.cell == null) return error.NoApplication;
            if (!borrowed and self.app_handle.cell == null) return error.Released;
            return .{
                .app_handle = self.app_handle.toAsync(),
                .window = self.window,
                .foreground = if (self.foreground) |fg| fg.clone() else null,
            };
        }

        /// Interoperate with application/handles.zig's three-argument update.
        pub fn asAsync(self: *const Self) !gp.AsyncWindowContext {
            const copy = try self.toWeak();
            if (copy.foreground) |fg| fg.deinit();
            return .{ .app_handle = copy.app_handle, .window = copy.liveHandle() };
        }

        fn liveHandle(self: *const Self) gp.AnyWindowHandle {
            const cx = if (borrowed) self.app_handle else blk: {
                const cell = self.app_handle.cell orelse return self.window;
                if (cell.strong == 0) return self.window;
                break :blk &cell.app;
            };
            const rt = cx.runtime orelse return self.window;
            const host = rt.lookup(self.window.id) orelse return self.window;
            return host.handle();
        }

        /// Preserve the associated identity, including after closure. An
        /// initial builder cannot know its root type until the host publishes.
        pub fn windowHandle(self: *const Self) gp.AnyWindowHandle {
            return if (self.window.root_type.is(void)) self.liveHandle() else self.window;
        }

        /// Shared reads do not start updates or flush pending effects.
        pub fn readApp(self: *const Self, callback: anytype) Result(@TypeOf(e.invoke(callback, .{@as(*const App, undefined)}))) {
            if (borrowed) return e.invoke(callback, .{@as(*const App, self.app_handle)});
            return self.app_handle.tryRead(callback);
        }

        /// Mutations share the outermost effect queue, including on failure.
        pub fn updateApp(self: *const Self, callback: anytype) Result(@TypeOf(e.invoke(callback, .{@as(*App, undefined)}))) {
            if (borrowed) return self.app_handle.update(callback);
            return self.app_handle.tryUpdate(callback);
        }

        pub const tryRead = readApp;
        pub const tryUpdate = updateApp;

        fn run(self: *const Self, id: p.WindowId, comptime root: bool, callback: anytype) Result(if (root) RootReturn(@TypeOf(capture(callback))) else WindowReturn(@TypeOf(capture(callback)))) {
            const cb = capture(callback);
            const R = if (root) RootReturn(@TypeOf(cb)) else WindowReturn(@TypeOf(cb));
            const Job = struct {
                id: p.WindowId,
                callback: @TypeOf(cb),
                pub fn call(job: @This(), cx: *App) Result(R) {
                    const f = if (comptime @typeInfo(@TypeOf(callback)) == .@"fn") callback else job.callback.value;
                    return dispatch(cx, job.id, root, f);
                }
            };
            return self.updateApp(Job{ .id = id, .callback = cb });
        }

        /// Update an arbitrary window by ID. The root snapshot stays valid
        /// if the callback replaces the root or closes the window.
        pub fn updateWindow(self: *const Self, handle: gp.AnyWindowHandle, callback: anytype) Result(RootReturn(@TypeOf(capture(callback)))) {
            return self.run(handle.id, true, callback);
        }

        /// Invoke the callback with the current root, window and app.
        pub fn updateRoot(self: *const Self, callback: anytype) Result(RootReturn(@TypeOf(capture(callback)))) {
            return self.updateWindow(self.window, callback);
        }

        /// Invoke the callback once with the associated window and app.
        pub fn updateContextWindow(self: *const Self, callback: anytype) Result(WindowReturn(@TypeOf(capture(callback)))) {
            return self.run(self.window.id, false, callback);
        }

        pub const update = updateContextWindow;

        /// Return null for any unavailable window or app, including reentry.
        pub fn withWindow(self: *const Self, id: e.EntityId, callback: anytype) ?WindowReturn(@TypeOf(capture(callback))) {
            const cb = capture(callback);
            const R = WindowReturn(@TypeOf(cb));
            const Job = struct {
                id: e.EntityId,
                callback: @TypeOf(cb),
                pub fn call(job: @This(), cx: *App) ?R {
                    const f = if (comptime @typeInfo(@TypeOf(callback)) == .@"fn") callback else job.callback.value;
                    return @import("window_context.zig").withWindow(cx, job.id, f);
                }
            };
            return self.updateApp(Job{ .id = id, .callback = cb }) catch null;
        }

        /// Pin the entity independently of the caller. Resolve its most
        /// recently published window, even if this context's window closed.
        pub fn updateWindowEntity(self: *const Self, entity: anytype, callback: anytype) Result(@TypeOf(e.invoke(callback, .{
            @as(*@TypeOf(entity.*).Value, undefined), @as(*Window, undefined), @as(*app.Context(@TypeOf(entity.*).Value), undefined),
        }))) {
            const T = @TypeOf(entity.*).Value;
            const R = @TypeOf(e.invoke(callback, .{ @as(*T, undefined), @as(*Window, undefined), @as(*app.Context(T), undefined) }));
            var pin = try entity.clone();
            defer pin.deinit();
            const cb = capture(callback);
            const Job = struct {
                handle: *const e.Entity(T),
                callback: @TypeOf(cb),
                pub fn call(job: @This(), cx: *App) Result(R) {
                    if (job.handle.any_entity.ref_counts != cx.entities.ref_counts) return error.WrongContext;
                    const host = routes.current(cx, job.handle.entityId()) orelse return error.NoCurrentWindow;
                    if (host.busy) return error.NoCurrentWindow;
                    const Update = struct {
                        job: @TypeOf(job),
                        pub fn call(inner: @This(), window: *Window, a: *App) Result(R) {
                            var lease = try a.entities.tryLease(inner.job.handle);
                            defer a.entities.endLease(&lease);
                            var context = app.Context(T){ .handle = inner.job.handle, .app = a };
                            return inner.job.callback.run(.{ lease.getMut(), window, &context });
                        }
                    };
                    return dispatch(cx, host.id, false, Update{ .job = job });
                }
            };
            return self.updateApp(Job{ .handle = &pin, .callback = cb });
        }

        /// Run the creation even if the original window is already closed.
        /// A closed creation window yields an unassociated entity.
        pub fn updateForEntityCreation(self: *const Self, callback: anytype) Result(@TypeOf(e.invoke(callback, .{@as(*App, undefined)}))) {
            const R = @TypeOf(e.invoke(callback, .{@as(*App, undefined)}));
            const cb = capture(callback);
            const Job = struct {
                callback: @TypeOf(cb),
                id: p.WindowId,
                pub fn call(job: @This(), cx: *App) Result(R) {
                    const rt = cx.runtime orelse return job.callback.run(.{cx});
                    const host = rt.lookup(job.id) orelse return job.callback.run(.{cx});
                    const Create = struct {
                        callback: @TypeOf(cb),
                        pub fn call(inner: @This(), _: *Window, a: *App) R {
                            return inner.callback.run(.{a});
                        }
                    };
                    return dispatch(cx, host.id, false, Create{ .callback = job.callback });
                }
            };
            return self.updateApp(Job{ .callback = cb, .id = self.window.id });
        }

        /// Reserve an identity without assigning a creation window.
        pub fn reserveEntity(self: *const Self, comptime T: type) !e.Reservation(T) {
            return self.updateApp(struct {
                fn reserve(cx: *App) !e.Reservation(T) {
                    return cx.reserveEntity(T);
                }
            }.reserve);
        }

        fn create(self: *const Self, comptime T: type, reservation: ?*e.Reservation(T), builder: anytype) anyerror!e.Entity(T) {
            const cb = capture(builder);
            const Build = struct {
                reservation: ?*e.Reservation(T),
                callback: @TypeOf(cb),
                pub fn call(job: @This(), cx: *App) anyerror!e.Entity(T) {
                    const f = if (comptime @typeInfo(@TypeOf(builder)) == .@"fn") builder else job.callback.value;
                    if (job.reservation) |slot| return insert(cx, slot, f);
                    var slot = try cx.reserveEntity(T);
                    defer slot.deinit();
                    return insert(cx, &slot, f);
                }
            };
            return self.updateForEntityCreation(Build{ .reservation = reservation, .callback = cb });
        }

        /// Consume a reservation only after successful construction and insertion.
        pub fn insertEntity(self: *const Self, slot: anytype, builder: anytype) anyerror!e.Entity(@TypeOf(slot.*).Value) {
            return self.create(@TypeOf(slot.*).Value, slot, builder);
        }

        /// Reserve and insert in the same transaction and creation scope.
        pub fn new(self: *const Self, comptime T: type, builder: anytype) anyerror!e.Entity(T) {
            return self.create(T, null, builder);
        }

        /// Read through a shared app borrow independently of window state.
        pub fn readEntity(self: *const Self, entity: anytype, callback: anytype) Result(@TypeOf(@as(*const App, undefined).readEntity(entity, callback))) {
            return self.app_handle.readEntity(entity, callback);
        }

        /// Lease a value without requiring a window association.
        pub fn updateEntity(self: *const Self, entity: anytype, callback: anytype) Result(@TypeOf(@as(*App, undefined).updateEntity(entity, callback))) {
            return self.app_handle.updateEntity(entity, callback);
        }

        /// Borrow a typed root handle for the duration of a shared app read.
        pub fn readWindow(self: *const Self, handle: anytype, callback: anytype) Result(@TypeOf(e.invoke(callback, .{
            @as(*const e.Entity(@TypeOf(handle).Value), undefined), @as(*const App, undefined),
        }))) {
            const T = @TypeOf(handle).Value;
            const R = @TypeOf(e.invoke(callback, .{ @as(*const e.Entity(T), undefined), @as(*const App, undefined) }));
            const cb = capture(callback);
            const Read = struct {
                handle: gp.WindowHandle(T),
                callback: @TypeOf(cb),
                pub fn call(job: @This(), cx: *const App) Result(R) {
                    const host = try job.handle.erase().resolve(cx);
                    if (host.busy) return error.WindowBusy;
                    var root = try job.handle.entity(cx);
                    defer root.deinit();
                    return job.callback.run(.{ @as(*const e.Entity(T), &root), cx });
                }
            };
            return self.readApp(Read{ .handle = handle, .callback = cb });
        }

        /// A global read with no window requirement (AppContext.read_global).
        pub fn readAppGlobal(self: *const Self, comptime G: type, callback: anytype) Result(@TypeOf(e.invoke(callback, .{ @as(*const G, undefined), @as(*const App, undefined) }))) {
            const R = @TypeOf(e.invoke(callback, .{ @as(*const G, undefined), @as(*const App, undefined) }));
            const cb = capture(callback);
            const Read = struct {
                callback: @TypeOf(cb),
                pub fn call(job: @This(), cx: *const App) Result(R) {
                    return job.callback.run(.{ cx.tryGlobal(G) orelse return error.MissingGlobal, cx });
                }
            };
            return self.readApp(Read{ .callback = cb });
        }

        /// AsyncWindowContext.read_global includes a shared window borrow.
        pub fn readGlobal(self: *const Self, comptime G: type, callback: anytype) Result(@TypeOf(e.invoke(callback, .{ @as(*const G, undefined), @as(*const Window, undefined), @as(*const App, undefined) }))) {
            const R = @TypeOf(e.invoke(callback, .{ @as(*const G, undefined), @as(*const Window, undefined), @as(*const App, undefined) }));
            const cb = capture(callback);
            const Read = struct {
                callback: @TypeOf(cb),
                pub fn call(job: @This(), window: *Window, cx: *App) Result(R) {
                    return job.callback.run(.{ cx.tryGlobal(G) orelse return error.MissingGlobal, @as(*const Window, window), @as(*const App, cx) });
                }
            };
            return self.update(Read{ .callback = cb });
        }

        /// Lease G across the callback. App restores and notifies on errors.
        pub fn updateGlobal(self: *const Self, comptime G: type, callback: anytype) Result(@TypeOf(e.invoke(callback, .{ @as(*G, undefined), @as(*Window, undefined), @as(*App, undefined) }))) {
            const R = @TypeOf(e.invoke(callback, .{ @as(*G, undefined), @as(*Window, undefined), @as(*App, undefined) }));
            const cb = capture(callback);
            const Update = struct {
                callback: @TypeOf(cb),
                pub fn call(job: @This(), window: *Window, cx: *App) Result(R) {
                    const Lease = struct {
                        callback: @TypeOf(cb),
                        window: *Window,
                        pub fn call(inner: @This(), global: *G, a: *App) R {
                            return inner.callback.run(.{ global, inner.window, a });
                        }
                    };
                    return cx.updateGlobal(G, Lease{ .callback = job.callback, .window = window });
                }
            };
            return self.update(Update{ .callback = cb });
        }

        /// Transfer the callback only on success. An unavailable target is
        /// reported so the caller can release any unsubmitted capture.
        pub fn onNextFrame(self: *const Self, callback: anytype) !void {
            const cb = capture(callback);
            const Schedule = struct {
                callback: @TypeOf(cb),
                pub fn call(job: @This(), window: *Window, _: *App) !void {
                    const Owned = struct {
                        callback: @TypeOf(cb),
                        pub fn call(inner: *@This(), w: *Window, a: *App) anyerror!void {
                            try common.unwrap(inner.callback.runOwned(.{ w, a }));
                        }
                        pub fn deinit(inner: *@This(), a: std.mem.Allocator) void {
                            inner.callback.deinit(a);
                        }
                    };
                    try window.onNextFrame(Owned{ .callback = job.callback });
                }
            };
            return self.update(Schedule{ .callback = cb });
        }

        /// Submit a thread-safe future. It must not capture this context.
        pub fn backgroundSpawn(self: *const Self, future: anytype) !exec.Task(@TypeOf(future).Output) {
            const bg = try self.backgroundExecutor();
            defer bg.deinit();
            return bg.spawn(future);
        }

        /// Start a one-shot closure on the foreground executor. Its weak
        /// context remains pinned until the returned future is destroyed.
        pub fn spawn(self: *const Self, f: anytype) !exec.Task(tasks.Output(void, @TypeOf(capture(f)))) {
            return self.spawnWithPriority(.medium, f);
        }

        /// As spawn, forwarding the requested priority to the executor.
        pub fn spawnWithPriority(self: *const Self, priority: exec.Priority, f: anytype) !exec.Task(tasks.Output(void, @TypeOf(capture(f)))) {
            return tasks.submit(self, priority, {}, f);
        }

        /// A missing window or unsupported platform yields a cancelled
        /// receiver, exactly like dropping the answer sender.
        pub fn prompt(self: *const Self, level: p.PromptLevel, message: []const u8, detail: ?[]const u8, answers: []const p.PromptButton) PromptReceiver {
            const Prompt = struct {
                level: p.PromptLevel,
                message: []const u8,
                detail: ?[]const u8,
                answers: []const p.PromptButton,
                pub fn call(job: @This(), window: *Window, cx: *App) PromptReceiver {
                    const builder = if (cx.tryGlobal(PromptBuilder)) |b| b.* else null;
                    if (builder == null or builder.?.mode == .fallback) {
                        if (window.host.?.native.prompt(job.level, job.message, job.detail, job.answers)) |task|
                            return .{ .task = task };
                    }
                    const presenter = builder orelse return .{};
                    const task = presenter.present(presenter.context, job.level, job.message, job.detail, job.answers, window, cx) catch |err| {
                        cx.recordEffectError(err);
                        return .{};
                    };
                    return .{ .task = task };
                }
            };
            return self.update(Prompt{ .level = level, .message = message, .detail = detail, .answers = answers }) catch .{};
        }

        /// Convenience for string answers. GPUI's role inference for OK
        /// and Cancel lives in PromptButton.from.
        pub fn promptLabels(self: *const Self, a: std.mem.Allocator, level: p.PromptLevel, message: []const u8, detail: ?[]const u8, labels: []const []const u8) !PromptReceiver {
            const buttons = try a.alloc(p.PromptButton, labels.len);
            defer a.free(buttons);
            var count: usize = 0;
            defer for (buttons[0..count]) |*button| button.deinit();
            for (labels, buttons) |label, *button| {
                button.* = try p.PromptButton.from(a, label);
                count += 1;
            }
            return self.prompt(level, message, detail, buttons);
        }
    };
}

test "WindowContext protocol preserves fallible and plain payloads" {
    try std.testing.expect(WindowContext.Result(u32) == anyerror!u32);
    try std.testing.expect(WindowContext.Result(error{Callback}!usize) == anyerror!usize);
    try std.testing.expect(VisualContext == WindowContext);
}

test {
    _ = @import("window_context/tests.zig");
}
