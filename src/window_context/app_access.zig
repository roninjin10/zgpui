//! AsyncApp operations inherited by AsyncWindowContext. Native Zig rewrite
//! of crates/gpui/src/app/async_context.rs under Apache-2.0.
const std = @import("std");
const app = @import("../app.zig");
const App = app.App;
const gp = @import("../application.zig");
const Window = @import("../window.zig").Window;
const e = @import("../entity.zig");
const exec = @import("../executor.zig");
const Subscription = @import("../subscription.zig").Subscription;
const capture = @import("callback.zig").capture;
const CreationScope = @import("routes.zig").CreationScope;
const WeakContext = @import("../window_context.zig").WindowContext;

fn OnDrop(comptime T: type, comptime Cb: type) type {
    return struct {
        const Self = @This();
        context: WeakContext,
        entity: e.WeakEntity(T),
        callback: Cb,
        active: bool = true,

        /// Explicit execution reports failures. Deinit, like Rust Drop,
        /// quietly skips an expired or unavailable application or entity.
        pub fn run(self: *Self) anyerror!void {
            if (!self.active) return;
            self.active = false;
            defer self.context.deinit();
            defer self.entity.deinit();
            defer @import("../scheduler/core.zig").dropValue(&self.callback.value);
            const Job = struct {
                callback: *Cb,
                pub fn call(job: @This(), value: *T, cx: *app.Context(T)) anyerror!void {
                    return job.callback.runOwned(.{ value, cx });
                }
            };
            try self.entity.update(&self.context, Job{ .callback = &self.callback });
        }

        pub fn deinit(self: *Self) void {
            self.run() catch {};
        }
    };
}

/// These operations do not require the associated window to be open.
pub fn Methods(comptime C: type) type {
    return struct {
        pub fn refresh(self: *const C) !void {
            try self.updateApp(App.refreshWindows);
        }

        /// The returned executor is owned. It outlives the app borrow.
        pub fn foregroundExecutor(self: *const C) !exec.ForegroundExecutor {
            return (self.foreground orelse return error.NoApplication).clone();
        }

        pub fn backgroundExecutor(self: *const C) !exec.BackgroundExecutor {
            return (self.foreground orelse return error.NoApplication).backgroundExecutor();
        }

        pub fn isTest(self: *const C) bool {
            const bg = self.backgroundExecutor() catch return false;
            defer bg.deinit();
            return bg.isTest();
        }

        pub fn subscribe(self: *const C, entity: anytype, comptime E: type, callback: anytype) !Subscription {
            const cb = capture(callback);
            const Job = struct {
                entity: @TypeOf(entity),
                callback: @TypeOf(cb),
                pub fn call(job: @This(), cx: *App) !Subscription {
                    const f = if (comptime @typeInfo(@TypeOf(callback)) == .@"fn") callback else job.callback.value;
                    return cx.subscribe(job.entity, E, f);
                }
            };
            return self.updateApp(Job{ .entity = entity, .callback = cb });
        }

        /// Runtime.open builds synchronously. Return a ready task for both
        /// successful opens and failures, including app access errors.
        pub fn openWindow(self: *const C, options: @import("../platform_types.zig").WindowOptions, builder: anytype) exec.Task(anyerror!gp.WindowHandle(gp.RootType(@TypeOf(builder)))) {
            const V = gp.RootType(@TypeOf(builder));
            const cb = capture(builder);
            const Job = struct {
                options: @TypeOf(options),
                callback: @TypeOf(cb),
                pub fn call(job: @This(), cx: *App) anyerror!gp.WindowHandle(V) {
                    const Build = struct {
                        callback: @TypeOf(cb),
                        pub fn call(inner: @This(), window: *Window, a: *App) anyerror!e.Entity(V) {
                            const scope = CreationScope.init(a, window.host.?.id);
                            defer scope.deinit();
                            return inner.callback.run(.{ window, a });
                        }
                    };
                    return cx.openWindow(job.options, Build{ .callback = job.callback });
                }
            };
            return .ready(self.updateApp(Job{ .options = options, .callback = cb }));
        }

        pub fn hasGlobal(self: *const C, comptime G: type) !bool {
            return self.readApp(struct {
                fn check(cx: *const App) bool {
                    return cx.hasGlobal(G);
                }
            }.check);
        }

        /// Absence and app unavailability return null. User errors remain
        /// visible inside the optional, just like withWindow.
        pub fn tryReadGlobal(self: *const C, comptime G: type, callback: anytype) ?@TypeOf(e.invoke(callback, .{ @as(*const G, undefined), @as(*const App, undefined) })) {
            if (@TypeOf(self.app_handle) == *App) {
                const cx: *const App = self.app_handle;
                return e.invoke(callback, .{ cx.tryGlobal(G) orelse return null, cx });
            }
            return self.app_handle.tryReadGlobal(G, callback);
        }

        /// Create the default in a mutable update and reacquire a shared
        /// borrow before invoking the reader.
        pub fn readDefaultGlobal(self: *const C, comptime G: type, callback: anytype) @TypeOf(self.readAppGlobal(G, callback)) {
            // Retained contexts inherit AsyncApp's single upgrade. An
            // existing global still receives a mutable access notification.
            if (@TypeOf(self.app_handle) != *App)
                return self.app_handle.readDefaultGlobal(G, callback);
            try self.updateApp(struct {
                fn create(cx: *App) !void {
                    _ = try cx.defaultGlobal(G);
                }
            }.create);
            return self.readAppGlobal(G, callback);
        }

        pub fn updateAppGlobal(self: *const C, comptime G: type, callback: anytype) @TypeOf(self.app_handle.updateGlobal(G, callback)) {
            return self.app_handle.updateGlobal(G, callback);
        }

        /// Capture a weak entity, a weak application and a one-shot closure.
        /// The caller owns the closure until this function succeeds.
        pub fn onDrop(self: *const C, weak: anytype, f: anytype) !OnDrop(@TypeOf(weak.*).Value, @TypeOf(capture(f))) {
            return .{ .context = try self.toWeak(), .entity = weak.clone(), .callback = capture(f) };
        }
    };
}
