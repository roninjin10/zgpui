//! Scoped application protocols and checked context delegates. Zig rewrite
//! under Apache-2.0 of zed-industries/gpui at
//! 8033604e6b36262fd4548998ff5d0091d824ff37, crates/gpui/src/{gpui,global,
//! window_context}.rs and crates/gpui_macros/src/derive_{app,window}_context.rs.
//!
//! Use `const cx = appContext(&provider);` with an App, Context(T),
//! ApplicationHandle, AsyncApp, window, test or benchmark context. A custom
//! provider implements readApp and updateApp and optionally overrides
//! updateForEntityCreation. To delegate to borrowed fields instead, declare
//! `pub const gpui_context = DeriveWindowContext(@This(), "app", "window");`
//! or use DeriveAppContext(@This(), "app"). The adapter borrows its provider,
//! needs no deinit and must not outlive the provider. Clone owned handles
//! before storing them. Callback arguments are borrowed for one call.
//!
//! Direct readApp/updateApp calls preserve the callback's result. Checked
//! providers can add access errors. Entity, window and global operations
//! flatten errors, except withWindow which keeps the exact result inside
//! an optional. Pointers borrowed in a callback must not escape that scope.
//!
//! To opt into checked globals or event delivery, declare
//! `pub const gpui_global: Global = .{};` on the global type or
//! `pub const gpui_events = .{ Changed, Closed };` on the entity type.
//! Direct mutation passes the original provider to the callback. For
//! handle-based contexts use GlobalContext(App) inside updateApp.
const std = @import("std");
const app = @import("app.zig");
const App = app.App;
const gp = @import("application.zig");
const Window = @import("window.zig").Window;
const e = @import("entity.zig");
const executor = @import("executor.zig");
const wc = @import("window_context.zig");
const capture = @import("window_context/callback.zig").capture;
const Payload = @import("element/common.zig").Payload;
const Subscription = @import("subscription.zig").Subscription;
const access = @import("app_context/access.zig");
const delegates = @import("app_context/delegates.zig");
const globals = @import("app_context/globals.zig");
const events = @import("app_context/events.zig");

pub const Reservation = e.Reservation;
pub const Global = globals.Global;
pub const ReadGlobal = globals.ReadGlobal;
pub const UpdateGlobal = globals.UpdateGlobal;
pub const GlobalContext = globals.GlobalContext;
/// Deprecated upstream spelling for GlobalContext.
pub const BorrowAppContext = GlobalContext;
pub const EventEmitter = events.EventEmitter;
pub const isGlobal = globals.isGlobal;
pub const isEventEmitter = events.isEventEmitter;
pub const isAppContext = access.isAppContext;
pub const isGlobalContext = access.isGlobalContext;
pub const isWindowContext = access.isWindowContext;
pub const DeriveAppContext = delegates.DeriveAppContext;
pub const DeriveWindowContext = delegates.DeriveWindowContext;
/// Deprecated upstream spelling for the borrowed window derive.
pub const DeriveVisualContext = DeriveWindowContext;
pub const canDeriveAppContext = delegates.canDeriveAppContext;
pub const canDeriveWindowContext = delegates.canDeriveWindowContext;

/// Borrow a provider without retaining a handle or acquiring an app lease.
pub fn appContext(cx: anytype) AppContext(@TypeOf(cx)) {
    return .init(cx);
}

fn ResultOf(comptime R: type) type {
    return anyerror!Payload(R);
}

/// The generic argument may be a context type or a pointer to one. Const
/// pointers allow shared access and any operations exposed on a const
/// receiver by the provider, such as ApplicationHandle.tryUpdate.
pub fn AppContext(comptime Context: type) type {
    return Adapter(access.Pointer(Context));
}

fn Adapter(comptime P: type) type {
    if (!isAppContext(P)) @compileError(@typeName(P) ++ " must implement readApp and updateApp with generic callbacks");
    const C = access.Child(P);
    const M = access.Methods(C);
    const create = if (std.meta.hasFn(M, "updateForEntityCreation")) M.updateForEntityCreation else M.updateApp;
    const has_window = isWindowContext(C);
    return struct {
        const Self = @This();
        cx: P,

        pub fn init(cx: P) Self {
            return .{ .cx = cx };
        }

        const Direct = struct {
            fn shared(self: *const Self) *const App {
                return access.borrow(self.cx);
            }

            fn mutable(self: *const Self) *App {
                return access.borrowMut(self.cx);
            }

            fn set(self: *const Self, value: anytype) !void {
                return GlobalContext(P).setGlobal(self.cx, value);
            }

            fn update(self: *const Self, comptime G: type, cb: anytype) @TypeOf(GlobalContext(P).updateGlobal(self.cx, G, cb)) {
                return GlobalContext(P).updateGlobal(self.cx, G, cb);
            }

            fn updateDefault(self: *const Self, comptime G: type, cb: anytype) @TypeOf(GlobalContext(P).updateDefaultGlobal(self.cx, G, cb)) {
                return GlobalContext(P).updateDefaultGlobal(self.cx, G, cb);
            }
        };

        /// Only direct contexts satisfy the entity.asMut borrow protocol.
        pub const borrow = if (access.canReadDirectly(P)) Direct.shared else {};
        pub const borrowMut = if (isGlobalContext(P)) Direct.mutable else {};
        /// Global mutations are available only with a direct borrow.
        pub const setGlobal = if (isGlobalContext(P)) Direct.set else {};
        pub const updateGlobal = if (isGlobalContext(P)) Direct.update else {};
        pub const updateDefaultGlobal = if (isGlobalContext(P)) Direct.updateDefault else {};

        /// A shared read does not start an update or flush effects.
        pub fn readApp(self: *const Self, cb: anytype) @TypeOf(M.readApp(self.cx, cb)) {
            return M.readApp(self.cx, cb);
        }

        /// Nested mutations share the outermost update's effect queue.
        pub fn updateApp(self: *const Self, cb: anytype) @TypeOf(M.updateApp(self.cx, cb)) {
            return M.updateApp(self.cx, cb);
        }

        /// Window providers scope nested entity creation to their window.
        pub fn updateForEntityCreation(self: *const Self, cb: anytype) @TypeOf(create(self.cx, cb)) {
            return create(self.cx, cb);
        }

        /// Create in one transaction, including reservation and insertion.
        pub fn new(self: *const Self, comptime T: type, builder: anytype) anyerror!e.Entity(T) {
            return self.build(T, null, builder);
        }

        /// Reservations have an identity but no creation window until insertion.
        pub fn reserveEntity(self: *const Self, comptime T: type) !Reservation(T) {
            return self.updateApp(struct {
                fn reserve(cx: *App) !Reservation(T) {
                    return cx.reserveEntity(T);
                }
            }.reserve);
        }

        /// On failure the caller still owns the unconsumed reservation.
        pub fn insertEntity(self: *const Self, slot: anytype, builder: anytype) anyerror!e.Entity(@TypeOf(slot.*).Value) {
            return self.build(@TypeOf(slot.*).Value, slot, builder);
        }

        fn build(self: *const Self, comptime T: type, slot: ?*Reservation(T), builder: anytype) anyerror!e.Entity(T) {
            const cb = capture(builder);
            const Job = struct {
                reservation: ?*Reservation(T),
                f: @TypeOf(cb),

                pub fn call(job: @This(), cx: *App) anyerror!e.Entity(T) {
                    const f = if (comptime @typeInfo(@TypeOf(builder)) == .@"fn") builder else job.f.value;
                    if (job.reservation) |reserved| return cx.insertEntity(reserved, f);
                    return cx.new(T, f);
                }
            };
            return self.updateForEntityCreation(Job{ .reservation = slot, .f = cb });
        }

        /// The value and the app are both shared for the duration of cb.
        pub fn readEntity(self: *const Self, handle: anytype, cb: anytype) ResultOf(@TypeOf(@as(*const App, undefined).readEntity(handle, cb))) {
            const callback = capture(cb);
            const Read = struct {
                target: @TypeOf(handle),
                f: @TypeOf(callback),

                pub fn call(job: @This(), cx: *const App) @TypeOf(cx.readEntity(job.target, cb)) {
                    const f = if (comptime @typeInfo(@TypeOf(cb)) == .@"fn") cb else job.f.value;
                    return cx.readEntity(job.target, f);
                }
            };
            return self.readApp(Read{ .target = handle, .f = callback });
        }

        /// App returns the entity lease even if cb fails.
        pub fn updateEntity(self: *const Self, handle: anytype, cb: anytype) ResultOf(@TypeOf(@as(*App, undefined).updateEntity(handle, cb))) {
            const callback = capture(cb);
            const Update = struct {
                target: @TypeOf(handle),
                f: @TypeOf(callback),

                pub fn call(job: @This(), cx: *App) @TypeOf(cx.updateEntity(job.target, cb)) {
                    const f = if (comptime @typeInfo(@TypeOf(cb)) == .@"fn") cb else job.f.value;
                    return cx.updateEntity(job.target, f);
                }
            };
            return self.updateApp(Update{ .target = handle, .f = callback });
        }

        /// Resolve by ID even after root replacement. ScopedWindowContext
        /// pins a snapshot of the old root across replacement or closure.
        pub fn updateWindow(self: *const Self, handle: gp.AnyWindowHandle, cb: anytype) ResultOf(@TypeOf(e.invoke(cb, .{
            @as(*const Window.Views.AnyView, undefined), @as(*Window, undefined), @as(*App, undefined),
        }))) {
            const callback = capture(cb);
            const Update = struct {
                handle: gp.AnyWindowHandle,
                f: @TypeOf(callback),

                pub fn call(job: @This(), cx: *App) @TypeOf(@as(*const wc.ScopedWindowContext, undefined).updateRoot(cb)) {
                    var scoped = wc.ScopedWindowContext.init(cx, job.handle);
                    defer scoped.deinit();
                    const f = if (comptime @typeInfo(@TypeOf(cb)) == .@"fn") cb else job.f.value;
                    return scoped.updateRoot(f);
                }
            };
            return self.updateApp(Update{ .handle = handle, .f = callback });
        }

        /// A missing app, missing current window or busy window yields
        /// null. Errors from cb are preserved inside the optional.
        pub fn withWindow(self: *const Self, id: e.EntityId, cb: anytype) ?@TypeOf(e.invoke(cb, .{ @as(*Window, undefined), @as(*App, undefined) })) {
            const callback = capture(cb);
            const Job = struct {
                id: e.EntityId,
                f: @TypeOf(callback),

                pub fn call(job: @This(), cx: *App) @TypeOf(cx.withWindow(job.id, cb)) {
                    const f = if (comptime @typeInfo(@TypeOf(cb)) == .@"fn") cb else job.f.value;
                    return cx.withWindow(job.id, f);
                }
            };
            const result = self.updateApp(Job{ .id = id, .f = callback });
            if (@typeInfo(@TypeOf(result)) == .error_union) return result catch null;
            return result;
        }

        /// The callback receives a borrowed Entity(T) and a shared App.
        pub fn readWindow(self: *const Self, handle: anytype, cb: anytype) ResultOf(@TypeOf(e.invoke(cb, .{
            @as(*const e.Entity(@TypeOf(handle).Value), undefined), @as(*const App, undefined),
        }))) {
            const T = @TypeOf(handle).Value;
            const callback = capture(cb);
            const Read = struct {
                handle: gp.WindowHandle(T),
                f: @TypeOf(callback),

                pub fn call(job: @This(), cx: *const App) ResultOf(@TypeOf(job.f.run(.{ @as(*const e.Entity(T), undefined), cx }))) {
                    const rt = cx.runtime orelse return error.NoApplication;
                    const host = rt.lookup(job.handle.id) orelse return error.WindowClosed;
                    if (host.busy) return error.WindowBusy;
                    if (host.root == null) return error.NoRootView;
                    var root = try job.handle.entity(cx);
                    defer root.deinit();
                    return job.f.run(.{ @as(*const e.Entity(T), &root), cx });
                }
            };
            return self.readApp(Read{ .handle = handle, .f = callback });
        }

        /// Future ownership transfers on success. Captures and output
        /// must be safe to send to the background executor.
        pub fn backgroundSpawn(self: *const Self, future: anytype) !executor.Task(@TypeOf(future).Output) {
            if (comptime std.meta.hasFn(M, "backgroundSpawn")) return M.backgroundSpawn(self.cx, future);
            if (C == app.AsyncApp or C == gp.AsyncWindowContext) {
                const owner = if (C == app.AsyncApp) self.cx else &self.cx.app_handle;
                const bg = try owner.backgroundExecutor();
                defer bg.deinit();
                return bg.spawn(future);
            }
            const Job = struct {
                future: @TypeOf(future),
                pub fn call(job: @This(), cx: *const App) !executor.Task(@TypeOf(future).Output) {
                    if (cx.runtime == null) return error.NoApplication;
                    const bg = cx.backgroundExecutor();
                    defer bg.deinit();
                    return bg.spawn(job.future);
                }
            };
            return self.readApp(Job{ .future = future });
        }

        /// App-only global read, including on a window context. A missing
        /// value is reported separately from an unavailable app.
        pub fn readGlobal(self: *const Self, comptime G: type, cb: anytype) ResultOf(@TypeOf(e.invoke(cb, .{
            @as(*const G, undefined), @as(*const App, undefined),
        }))) {
            comptime globals.requireGlobal(G);
            const callback = capture(cb);
            const Read = struct {
                f: @TypeOf(callback),
                pub fn call(job: @This(), cx: *const App) ResultOf(@TypeOf(job.f.run(.{ @as(*const G, undefined), cx }))) {
                    return job.f.run(.{ cx.tryGlobal(G) orelse return error.MissingGlobal, cx });
                }
            };
            return self.readApp(Read{ .f = callback });
        }

        /// Listen with an app callback, checking the event association
        /// before allocating the subscription.
        pub fn subscribe(self: *const Self, handle: anytype, comptime E: type, cb: anytype) !Subscription {
            const Event = EventEmitter(@TypeOf(handle.*).Value, E);
            const callback = capture(cb);
            const Register = struct {
                target: @TypeOf(handle),
                f: @TypeOf(callback),
                pub fn call(job: @This(), cx: *App) !Subscription {
                    const f = if (comptime @typeInfo(@TypeOf(cb)) == .@"fn") cb else job.f.value;
                    return Event.subscribe(cx, job.target, f);
                }
            };
            return self.updateApp(Register{ .target = handle, .f = callback });
        }

        const W = wc.Methods(Self);
        const WindowOps = struct {
            fn handle(self: *const Self) gp.AnyWindowHandle {
                return M.windowHandle(self.cx);
            }

            fn update(self: *const Self, cb: anytype) @TypeOf(M.updateContextWindow(self.cx, cb)) {
                return M.updateContextWindow(self.cx, cb);
            }

            fn updateEntityIn(self: *const Self, entity: anytype, cb: anytype) @TypeOf(M.updateWindowEntity(self.cx, entity, cb)) {
                return M.updateWindowEntity(self.cx, entity, cb);
            }
        };

        /// Window providers retain their own result convention. Visual and
        /// benchmark sessions use checked window access in this Zig runtime.
        pub const Result = if (has_window and std.meta.hasFn(M, "Result")) M.Result else ResultOf;
        pub const windowHandle = if (has_window) WindowOps.handle else {};
        pub const updateContextWindow = if (has_window) WindowOps.update else {};
        pub const updateWindowEntity = if (has_window) WindowOps.updateEntityIn else {};
        pub const newWindowEntity = if (has_window) W.newWindowEntity else {};
        pub const replaceRootView = if (has_window) W.replaceRootView else {};
        pub const focus = if (has_window) W.focus else {};
    };
}

test {
    _ = @import("app_context/tests.zig");
    _ = @import("app_context/window_tests.zig");
}
