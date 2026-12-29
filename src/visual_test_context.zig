//! Offscreen integration tests with a caller-supplied rendering backend.
//! Zig rewrite under Apache-2.0 of crates/gpui/src/app/visual_test_context.rs
//! at zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Construct on the platform thread. The VisualTestPlatform wrapper uses
//! deterministic executors and a private clipboard. It never starts the
//! native event loop. Positioning is a request to the window manager. The
//! screenshot comes from the backend's scene texture, not the compositor.
const std = @import("std");
const Allocator = std.mem.Allocator;
const p = @import("platform.zig");
const gp = @import("application.zig");
const app = @import("app.zig");
const e = @import("entity.zig");
const Window = @import("window.zig").Window;
const keys = @import("keystroke.zig");
const events = @import("interactive.zig");
const s = @import("scheduler.zig");
const ex = @import("executor.zig");
const testing = @import("testing.zig");
const session = @import("test_context/session.zig");
const input = @import("test_context/input.zig");
const common = @import("element/common.zig");
const px = @import("geometry.zig").px;
const AssetSource = @import("assets.zig").AssetSource;
const Handle = gp.AnyWindowHandle;

pub const VisualTestAppContext = struct {
    const Self = @This();
    const Backend = p.VisualTestPlatform;
    state: *session.Session(Backend),

    const M = session.Methods(@This(), Backend);
    pub const clone = M.clone;
    pub const deinit = M.deinit;
    pub const applicationHandle = M.applicationHandle;
    pub const platform = M.platform;
    pub const scheduler = M.scheduler;
    pub const backgroundExecutor = M.backgroundExecutor;
    pub const foregroundExecutor = M.foregroundExecutor;
    pub const textSystem = M.textSystem;
    pub const toAsync = M.toAsync;
    pub const read = M.read;
    pub const update = M.update;
    pub const readEntity = M.readEntity;
    pub const updateEntity = M.updateEntity;
    pub const new = M.new;
    pub const create = M.create;
    pub const hasGlobal = M.hasGlobal;
    pub const readGlobal = M.readGlobal;
    pub const tryReadGlobal = M.tryReadGlobal;
    pub const setGlobal = M.setGlobal;
    pub const updateGlobal = M.updateGlobal;
    pub const windows = M.windows;
    pub const openWindowWithOptions = M.openWindowWithOptions;
    pub const updateWindow = M.updateWindow;
    pub const readWindow = M.readWindow;
    pub const check = M.check;
    pub const runUntilParked = M.runUntilParked;
    pub const advanceClock = M.advanceClock;
    pub const dispatchKeystroke = M.dispatchKeystroke;
    pub const simulateKeystrokes = M.simulateKeystrokes;
    pub const simulateInput = M.simulateInput;
    pub const dispatchAction = M.dispatchAction;
    pub const leakDetectorSnapshot = M.leakDetectorSnapshot;
    pub const newLeakCount = M.newLeakCount;
    pub const assertNoNewLeaks = M.assertNoNewLeaks;
    pub const readApp = read;
    pub const updateApp = update;
    pub const updateForEntityCreation = update;

    /// Retains the platform. If it wraps a borrowed backend, keep that
    /// backend alive through the final context deinit.
    pub fn init(a: Allocator, io: std.Io, native: p.Platform) !Self {
        return withAssetSource(a, io, native, .empty);
    }
    pub fn withAssetSource(a: Allocator, io: std.Io, native: p.Platform, assets: AssetSource) !Self {
        const owner = try session.Owner.create(a, io, null);
        defer owner.release();
        const ts = owner.runtime.scheduler();
        const fg = ex.ForegroundExecutor.fromLocal(try ts.tryForeground());
        defer fg.deinit();
        var backend = try Backend.init(a, native, fg);
        errdefer backend.deinit();
        return .{ .state = try session.Session(Backend).init(a, io, backend, ts, owner, null, assets) };
    }
    /// The builder returns an Entity(V) or !Entity(V) from (*Window, *App).
    pub fn openOffscreenWindow(self: *const Self, size: p.Size, build: anytype) !gp.WindowHandle(gp.RootType(@TypeOf(build))) {
        var options = session.testWindowOptions(.{ .origin = .init(px(-10000), px(-10000)), .size = size });
        options.focus = false;
        options.show = true;
        return self.openWindowWithOptions(options, build);
    }
    pub fn openOffscreenWindowDefault(self: *const Self, build: anytype) !gp.WindowHandle(gp.RootType(@TypeOf(build))) {
        return self.openOffscreenWindow(.init(px(1280), px(800)), build);
    }

    pub fn simulateMouseMove(self: *const Self, handle: Handle, position: p.Point, button: ?events.MouseButton, modifiers: keys.Modifiers) !void {
        try self.simulateEvent(handle, input.mouseMove(position, button, modifiers));
    }
    pub fn simulateMouseDown(self: *const Self, handle: Handle, position: p.Point, button: events.MouseButton, modifiers: keys.Modifiers) !void {
        try self.simulateEvent(handle, input.mouseDown(position, button, modifiers));
    }
    pub fn simulateMouseUp(self: *const Self, handle: Handle, position: p.Point, button: events.MouseButton, modifiers: keys.Modifiers) !void {
        try self.simulateEvent(handle, input.mouseUp(position, button, modifiers));
    }
    pub fn simulateClick(self: *const Self, handle: Handle, position: p.Point, modifiers: keys.Modifiers) !void {
        var pin = self.clone();
        defer pin.deinit();
        try pin.simulateMouseDown(handle, position, .left, modifiers);
        try pin.simulateMouseUp(handle, position, .left, modifiers);
    }
    pub fn simulateEvent(self: *const Self, handle: Handle, event: anytype) !void {
        const Dispatch = struct {
            event: events.PlatformInput,
            pub fn call(job: *const @This(), _: *const Window.Views.AnyView, w: *Window, _: *app.App) !void {
                try input.drawIfDirty(w);
                _ = try w.dispatchEvent(&job.event);
            }
        };
        var pin = self.clone();
        defer pin.deinit();
        try pin.updateWindow(handle, &Dispatch{ .event = input.platformInput(event) });
        try pin.runUntilParked();
    }

    /// Polls immediately, every 10 ms of virtual time and at the deadline.
    /// The returned future owns weak handles and must be deinitialized.
    pub fn waitFor(self: *const Self, target: anytype, predicate: anytype, timeout: std.Io.Duration) WaitFor(@TypeOf(target.*).Value, @TypeOf(predicate)) {
        const Wait = WaitFor(@TypeOf(target.*).Value, @TypeOf(predicate));
        const check_entity = Wait.Predicate{
            .target = target.downgrade(),
            .weak = self.toAsync(),
            .predicate = predicate,
        };
        return .{ .inner = testing.waitFor(self.scheduler(), timeout, check_entity), .allocator = self.state.allocator };
    }

    /// Redraw pending changes before asking the platform for an owned image.
    pub fn captureScreenshot(self: *const Self, handle: Handle) !p.BgraImage {
        return self.updateWindow(handle, struct {
            fn capture(_: *const Window.Views.AnyView, w: *Window, _: *app.App) !p.BgraImage {
                try input.drawIfDirty(w);
                return w.host.?.native.renderToImage(w.scene());
            }
        }.capture);
    }

    /// Wait one 32 ms interval and drain ready work. Long-running animations
    /// can still have pending frames after this future completes.
    pub fn waitForAnimations(self: *const Self) !AnimationWait {
        const timer = try self.backgroundExecutor().timer(.fromMilliseconds(32));
        return .{ .timer = timer, .ts = self.scheduler().clone() };
    }
};

pub fn WaitFor(comptime T: type, comptime F: type) type {
    return struct {
        const Self = @This();
        pub const Output = void;
        const Predicate = struct {
            target: e.WeakEntity(T),
            weak: app.AsyncApp,
            predicate: session.Bound(F),
            failure: ?anyerror = null,

            const Read = struct {
                pred: *Predicate,
                pub fn call(self: *const @This(), value: *const T, _: *const app.App) !bool {
                    const cb = if (@typeInfo(session.Bound(F)) == .pointer) self.pred.predicate else &self.pred.predicate;
                    return e.invoke(cb, .{value});
                }
            };
            pub fn call(self: *Predicate) bool {
                return self.target.readWith(&self.weak, &Read{ .pred = self }) catch |err| {
                    self.failure = err;
                    return true;
                };
            }
        };
        inner: @TypeOf(testing.waitFor(@as(*s.TestScheduler, undefined), .zero, @as(Predicate, undefined))),
        allocator: Allocator,
        done: bool = false,

        pub fn deinit(self: *Self) void {
            if (self.done) return;
            self.done = true;
            self.inner.predicate.target.deinit();
            self.inner.predicate.weak.deinit();
            common.drop(self.allocator, &self.inner.predicate.predicate);
            self.inner.deinit();
        }
        pub fn poll(self: *Self, w: s.Waker) s.Poll(void) {
            if (self.done) return .{ .failed = error.AlreadyConsumed };
            const result = self.inner.poll(w);
            if (result == .pending) return .pending;
            defer self.deinit();
            return if (self.inner.predicate.failure) |err| .{ .failed = err } else result;
        }
    };
}

pub const AnimationWait = struct {
    pub const Output = void;
    timer: s.Timer,
    ts: *s.TestScheduler,
    done: bool = false,
    pub fn deinit(self: *AnimationWait) void {
        if (self.done) return;
        self.done = true;
        self.timer.deinit();
        self.ts.deinit();
    }
    pub fn poll(self: *AnimationWait, w: s.Waker) s.Poll(void) {
        if (self.done) return .{ .failed = error.AlreadyConsumed };
        const result = self.timer.poll(w);
        if (result == .pending) return .pending;
        defer self.deinit();
        if (result == .ready) self.ts.run() catch |err| return .{ .failed = err };
        return result;
    }
};

test {
    _ = @import("visual_test_context/tests.zig");
}
