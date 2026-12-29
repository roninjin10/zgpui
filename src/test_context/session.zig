//! Embedded application and scheduler ownership for app/test_context.rs and
//! app/visual_test_context.rs. Zig rewrite under Apache-2.0.
const std = @import("std");
const Allocator = std.mem.Allocator;
const gp = @import("../application.zig");
const app = @import("../app.zig");
const p = @import("../platform.zig");
const AssetSource = @import("../assets.zig").AssetSource;
const ex = @import("../executor.zig");
const testing = @import("../testing.zig");
const http = @import("../http_client.zig");
const e = @import("../entity.zig");
const common = @import("../element/common.zig");
const Window = @import("../window.zig").Window;
const input = @import("input.zig");
const lifecycle = @import("lifecycle.zig");
const App = app.App;
const DragState = @import("../window_pointer.zig").DragState;
const Handle = gp.AnyWindowHandle;

/// Clones share a session. Peers share this runtime but have their own
/// session, platform, resources and window registry.
pub const Owner = struct {
    allocator: Allocator,
    refs: usize = 1,
    runtime: testing.TestRuntime,
    sessions: usize = 0,
    deferred_checks: std.ArrayList(e.RefCountsDropHandle) = .empty,

    // Reserve before opening each application. Releasing the last context
    // must be infallible even when a peer still owns the scheduler.
    fn reserveSession(self: *Owner) !void {
        try self.deferred_checks.ensureUnusedCapacity(self.allocator, self.sessions + 1);
    }
    fn releaseSession(self: *Owner, cx: *App) void {
        self.sessions -= 1;
        const ts = self.runtime.scheduler();
        // hasPendingTasks accounts for ready jobs, timers and workers.
        // Event-only futures can be parked without any of these.
        if (self.refs > 1 and (ts.hasPendingTasks() or ts.parked.list.first != null)) {
            self.deferred_checks.appendAssumeCapacity(cx.entities.refCountsDropHandle());
        }
        self.release();
    }

    pub fn create(a: Allocator, io: std.Io, seed: ?u64) !*Owner {
        const result = try a.create(Owner);
        errdefer a.destroy(result);
        result.* = .{ .allocator = a, .runtime = try testing.newRuntime(a, io, seed orelse try testing.defaultSeed()) };
        return result;
    }

    pub fn retain(self: *Owner) *Owner {
        self.refs += 1;
        return self;
    }

    pub fn release(self: *Owner) void {
        self.refs -= 1;
        if (self.refs == 0) {
            self.runtime.deinit();
            for (self.deferred_checks.items) |*check| check.deinit();
            self.deferred_checks.deinit(self.allocator);
            self.allocator.destroy(self);
        }
    }
};

fn notFound(_: *void, request: *http.Request) !http.Response {
    return .init(request.allocator, .not_found, .{});
}

fn launch(_: *App) void {}

/// The platform must remain pinned. No native event loop is entered by
/// either of the test platform adapters.
pub fn startTestApp(a: Allocator, io: std.Io, platform: p.Platform, assets: AssetSource) !gp.Application {
    var fake = try http.FakeHttpClient.create(a, io, {}, notFound);
    defer fake.deinit();
    var application = try gp.Application.initWithOptions(a, io, platform, .{
        .asset_source = assets,
        .http_client = fake.client.client,
        .quit_mode = .explicit,
    });
    errdefer application.deinit();
    try application.run(launch);
    return application;
}

pub fn testWindowOptions(bounds: p.Bounds) p.types.WindowOptions {
    return .{ .window_bounds = .{ .windowed = bounds } };
}

pub fn Bound(comptime F: type) type {
    return if (@typeInfo(F) == .@"fn") *const F else F;
}

pub fn Return(comptime B: type) type {
    const C = if (@typeInfo(B) == .pointer) @typeInfo(B).pointer.child else B;
    const F = if (@typeInfo(C) == .@"fn") C else @TypeOf(C.call);
    return common.Payload(@typeInfo(F).@"fn".return_type orelse @compileError("declare the builder's result type"));
}

pub fn Session(comptime Backend: type) type {
    return struct {
        const Self = @This();
        allocator: Allocator,
        io: std.Io,
        refs: usize = 1,
        owner: ?*Owner,
        ts: *testing.TestScheduler,
        name: ?[]const u8,
        backend: Backend,
        application: gp.Application,
        background: ex.BackgroundExecutor,
        drag: DragState = .{},
        slots: lifecycle.Slots = .{},

        /// Moves the backend on success, retaining the scheduler and owner.
        pub fn init(a: Allocator, io: std.Io, backend: Backend, ts: *testing.TestScheduler, owner: ?*Owner, name: ?[]const u8, assets: AssetSource) !*Self {
            const self = try a.create(Self);
            errdefer a.destroy(self);
            if (owner) |o| try o.reserveSession();
            self.backend = backend;
            self.application = try startTestApp(a, io, self.backend.platform(), assets);
            self.allocator = a;
            self.io = io;
            self.refs = 1;
            if (owner) |o| o.sessions += 1;
            self.owner = if (owner) |o| o.retain() else null;
            self.ts = ts.clone();
            self.name = name;
            self.background = self.application.runtime.foreground.backgroundExecutor();
            self.slots = .{};
            self.drag = .{};
            return self;
        }

        pub fn release(self: *Self) void {
            self.refs -= 1;
            if (self.refs != 0) return;
            // Parked futures, drag previews and renderer captures can own
            // strong entities. Check after all their destructors have run.
            const cx = self.application.runtime.appContext();
            var guard = cx.entities.refCountsDropHandle();
            defer guard.deinit();
            if (self.owner) |o| o.releaseSession(cx);
            self.application.deinit();
            self.slots.deinit();
            self.drag.deinit();
            self.background.deinit();
            self.backend.deinit();
            self.ts.deinit();
            self.allocator.destroy(self);
        }
    };
}

fn mousePosition(raw: ?*anyopaque) p.Point {
    const w: *Window = @ptrCast(@alignCast(raw.?));
    return if (w.host) |h| h.native.mousePosition() else w.mousePosition();
}

fn now(raw: ?*anyopaque) u64 {
    const w: *Window = @ptrCast(@alignCast(raw.?));
    return @intCast(@max(0, w.host.?.now().nanoseconds));
}

/// Install the controlled clock and the actual platform position before
/// the builder runs. A mouse-enter need not be followed by a move.
fn configure(w: *Window, cx: *App, drag: *DragState) void {
    const host = w.host.?;
    w.pointer.hooks.window_id = host.id;
    w.pointer.hooks.drag_state = drag;
    if (!host.native.isHovered()) _ = w.pointer.pointer.leave();
    // The initial draw constructs the scene, it is not a display tick.
    w.host_delivered_callbacks = true;
    w.pointer.hooks.mouse_position = mousePosition;
    w.pointer.hooks.now_ns = now;
    w.keyboard.hooks.os = cx.platform().platformInfo().os;
}

pub fn Methods(comptime Self: type, comptime Backend: type) type {
    return struct {
        pub fn clone(self: *const Self) Self {
            self.state.refs += 1;
            return .{ .state = self.state };
        }
        pub fn deinit(self: *Self) void {
            self.state.release();
            self.* = undefined;
        }
        /// Borrowed. Cloning the raw handle retains the App cell, while
        /// cloning the test context retains the platform and runtime too.
        pub fn applicationHandle(self: *const Self) *const app.ApplicationHandle {
            return &self.state.application.runtime.owner;
        }
        pub fn platform(self: *const Self) *Backend {
            return &self.state.backend;
        }
        pub fn scheduler(self: *const Self) *testing.TestScheduler {
            return self.state.ts;
        }
        pub fn backgroundExecutor(self: *const Self) *const ex.BackgroundExecutor {
            return &self.state.background;
        }
        pub fn foregroundExecutor(self: *const Self) *const ex.ForegroundExecutor {
            return &self.state.application.runtime.foreground;
        }
        pub fn textSystem(self: *const Self) *@import("../text_system.zig").TextSystem {
            return &self.state.application.runtime.text_system;
        }
        pub fn toAsync(self: *const Self) app.AsyncApp {
            return self.applicationHandle().toAsync();
        }
        // An update callback may drop the last external context. The app
        // cell pins its own storage, while we must also pin its runtime.
        pub fn read(self: *const Self, callback: anytype) @TypeOf(self.applicationHandle().tryRead(callback)) {
            var pin = self.clone();
            defer pin.deinit();
            return pin.applicationHandle().tryRead(callback);
        }
        pub fn update(self: *const Self, callback: anytype) @TypeOf(self.applicationHandle().tryUpdate(callback)) {
            var pin = self.clone();
            defer pin.deinit();
            return pin.applicationHandle().tryUpdate(callback);
        }
        pub fn readEntity(self: *const Self, target: anytype, callback: anytype) @TypeOf(self.applicationHandle().readEntity(target, callback)) {
            var pin = self.clone();
            defer pin.deinit();
            return pin.applicationHandle().readEntity(target, callback);
        }
        pub fn updateEntity(self: *const Self, target: anytype, callback: anytype) @TypeOf(self.applicationHandle().updateEntity(target, callback)) {
            var pin = self.clone();
            defer pin.deinit();
            return pin.applicationHandle().updateEntity(target, callback);
        }
        pub fn new(self: *const Self, comptime T: type, build: anytype) !e.Entity(T) {
            var pin = self.clone();
            defer pin.deinit();
            return pin.applicationHandle().new(T, build);
        }
        pub fn create(self: *const Self, value: anytype) !e.Entity(@TypeOf(value)) {
            const Create = struct {
                item: @TypeOf(value),
                pub fn call(job: *const @This(), cx: *App) !e.Entity(@TypeOf(value)) {
                    return cx.create(job.item);
                }
            };
            return self.update(&Create{ .item = value });
        }
        pub fn hasGlobal(self: *const Self, comptime G: type) !bool {
            return self.read(struct {
                fn checkGlobal(cx: *const App) bool {
                    return cx.hasGlobal(G);
                }
            }.checkGlobal);
        }
        pub fn readGlobal(self: *const Self, comptime G: type, callback: anytype) @TypeOf(self.applicationHandle().readGlobal(G, callback)) {
            var pin = self.clone();
            defer pin.deinit();
            return pin.applicationHandle().readGlobal(G, callback);
        }
        pub fn tryReadGlobal(self: *const Self, comptime G: type, callback: anytype) @TypeOf(self.applicationHandle().tryReadGlobal(G, callback)) {
            var pin = self.clone();
            defer pin.deinit();
            return pin.applicationHandle().tryReadGlobal(G, callback);
        }
        pub fn setGlobal(self: *const Self, value: anytype) !void {
            const Set = struct {
                item: @TypeOf(value),
                pub fn call(job: *const @This(), cx: *App) !void {
                    try cx.setGlobal(job.item);
                }
            };
            try self.update(&Set{ .item = value });
        }
        pub fn updateGlobal(self: *const Self, comptime G: type, callback: anytype) @TypeOf(self.applicationHandle().updateGlobal(G, callback)) {
            var pin = self.clone();
            defer pin.deinit();
            return pin.applicationHandle().updateGlobal(G, callback);
        }
        /// Returned slice belongs to the caller.
        pub fn windows(self: *const Self, a: Allocator) ![]Handle {
            const List = struct {
                allocator: Allocator,
                pub fn call(job: *const @This(), cx: *const App) ![]Handle {
                    return cx.windows(job.allocator);
                }
            };
            return self.read(&List{ .allocator = a });
        }
        pub fn openWindowWithOptions(self: *const Self, options: p.types.WindowOptions, builder: anytype) anyerror!gp.WindowHandle(gp.RootType(@TypeOf(builder))) {
            const V = gp.RootType(@TypeOf(builder));
            const Open = struct {
                const Request = @This();
                state: *Session(Backend),
                options: p.types.WindowOptions,
                build: Bound(@TypeOf(builder)),
                pub fn call(job: *const @This(), cx: *App) !gp.WindowHandle(V) {
                    const Root = struct {
                        request: *const Request,
                        pub fn call(root: *const @This(), w: *Window, app_cx: *App) !e.Entity(V) {
                            configure(w, app_cx, &root.request.state.drag);
                            return e.invoke(root.request.build, .{ w, app_cx });
                        }
                    };
                    return cx.openWindow(job.options, &Root{ .request = job });
                }
            };
            return self.update(&Open{ .options = options, .build = builder, .state = self.state });
        }
        /// A typed handle passes (*V, *Window, *Context(V)). An erased one
        /// passes (*const AnyView, *Window, *App).
        pub fn updateWindow(self: *const Self, handle: anytype, callback: anytype) @TypeOf(handle.update(@as(*App, undefined), callback)) {
            const Result = @TypeOf(handle.update(@as(*App, undefined), callback));
            const Update = struct {
                handle: @TypeOf(handle),
                callback: Bound(@TypeOf(callback)),
                pub fn call(job: *const @This(), cx: *App) Result {
                    return job.handle.update(cx, job.callback);
                }
            };
            return self.update(&Update{ .handle = handle, .callback = callback });
        }
        pub fn readWindow(self: *const Self, handle: anytype, callback: anytype) @TypeOf(handle.readWith(@as(*const App, undefined), callback)) {
            const Result = @TypeOf(handle.readWith(@as(*const App, undefined), callback));
            const Read = struct {
                handle: @TypeOf(handle),
                callback: Bound(@TypeOf(callback)),
                pub fn call(job: *const @This(), cx: *const App) Result {
                    return job.handle.readWith(cx, job.callback);
                }
            };
            return self.read(&Read{ .handle = handle, .callback = callback });
        }
        pub fn check(self: *const Self) !void {
            try self.state.application.check();
            if (Backend == p.VisualTestPlatform) {
                if (self.platform().quit_error) |err| return err;
            } else {
                try self.platform().check();
                for (self.platform().state.registered.items) |entry| {
                    var item = entry.state.upgrade() orelse continue;
                    defer item.deinit();
                    try item.check();
                }
            }
        }
        pub fn runUntilParked(self: *const Self) !void {
            var pin = self.clone();
            defer pin.deinit();
            try pin.scheduler().run();
            try pin.check();
        }
        pub fn advanceClock(self: *const Self, duration: std.Io.Duration) !void {
            var pin = self.clone();
            defer pin.deinit();
            try pin.scheduler().advanceClock(duration);
            try pin.check();
        }
        pub fn dispatchKeystroke(self: *const Self, handle: Handle, stroke: input.Keystroke) !void {
            var pin = self.clone();
            defer pin.deinit();
            try input.dispatchKeystroke(&pin, handle, stroke);
        }
        pub fn simulateKeystrokes(self: *const Self, handle: Handle, strokes: []const u8) !void {
            var pin = self.clone();
            defer pin.deinit();
            try input.simulateKeystrokes(&pin, handle, strokes);
        }
        pub fn simulateInput(self: *const Self, handle: Handle, literal: []const u8) !void {
            var pin = self.clone();
            defer pin.deinit();
            try input.simulateInput(&pin, handle, literal);
        }
        pub fn dispatchAction(self: *const Self, handle: Handle, action: anytype) !void {
            var pin = self.clone();
            defer pin.deinit();
            try input.dispatchAction(&pin, handle, action);
        }
        pub fn leakDetectorSnapshot(self: *const Self) !e.LeakDetectorSnapshot {
            return self.read(struct {
                fn snapshot(cx: *const App) !e.LeakDetectorSnapshot {
                    return cx.entities.leakDetectorSnapshot();
                }
            }.snapshot);
        }
        pub fn newLeakCount(self: *const Self, snapshot: *const e.LeakDetectorSnapshot) !usize {
            const Check = struct {
                baseline: *const e.LeakDetectorSnapshot,
                pub fn call(job: *const @This(), cx: *const App) usize {
                    return cx.entities.newLeakCount(job.baseline);
                }
            };
            return self.read(&Check{ .baseline = snapshot });
        }
        pub fn assertNoNewLeaks(self: *const Self, snapshot: *const e.LeakDetectorSnapshot) !void {
            const Check = struct {
                baseline: *const e.LeakDetectorSnapshot,
                pub fn call(job: *const @This(), cx: *const App) void {
                    cx.entities.assertNoNewLeaks(job.baseline);
                }
            };
            try self.read(&Check{ .baseline = snapshot });
        }
    };
}
