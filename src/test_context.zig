//! Deterministic embedded test applications and simulated windows.
//! Zig rewrite under Apache-2.0 of crates/gpui/src/app/{test_context,
//! test_app_context_tests,test_input,test_rendering}.rs at zed-industries/gpui
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! A context is a move-only owner. Use clone for another handle, newApp
//! for another foreground session, and deinit for each owner. Shutdown is
//! explicit: quit requests it and runUntilParked processes the request.
//! Scheduled display ticks never run merely because tasks were drained.
//!
//!     var cx = try TestAppContext.single(std.testing.allocator, std.testing.io);
//!     defer cx.deinit();
//!     var visual = try cx.addEmptyWindow();
//!     defer visual.deinit();
//!     try visual.simulateKeystrokes("cmd-k left");
//!     try cx.runUntilParkedWithFrame();
const std = @import("std");
const Allocator = std.mem.Allocator;
const session = @import("test_context/session.zig");
const app = @import("app.zig");
const App = app.App;
const gp = @import("application.zig");
const e = @import("entity.zig");
const Window = @import("window.zig").Window;
const ex = @import("executor.zig");
const sim = @import("test_platform.zig");
const p = @import("platform.zig");
const testlib = @import("testing.zig");
const common = @import("element/common.zig");
const AssetSource = @import("assets.zig").AssetSource;
const Handle = gp.AnyWindowHandle;
const observers = @import("test_context/observation.zig");
const lifecycle = @import("test_context/lifecycle.zig");
const Subscription = @import("subscription.zig").Subscription;
pub const WindowStatus = @import("test_context/visual.zig").WindowStatus;
pub const recordDebugBounds = @import("test_context/rendering.zig").recordDebugBounds;
pub const VisualTestContext = @import("test_context/visual.zig").VisualTestContext;
pub const Events = observers.Events;
pub const Condition = observers.Condition;
pub const startTestApp = session.startTestApp;
pub const testWindowOptions = session.testWindowOptions;
pub const listen = lifecycle.listen;
pub const Empty = Window.E.Empty;

/// Builder methods consume the previous builder. build consumes it even
/// on failure. Call deinit only on a builder abandoned before build.
/// Assets are retained, text systems are borrowed, renderer factories move.
pub const TestAppBuilder = struct {
    allocator: Allocator,
    io: std.Io,
    seed: ?u64 = null,
    shared: ?*testlib.TestScheduler = null,
    owner: ?*session.Owner = null,
    name: ?[]const u8 = null,
    assets: AssetSource = .empty,
    text: ?p.PlatformTextSystem = null,
    factory: ?sim.RendererFactory = null,

    pub fn init(a: Allocator, io: std.Io) TestAppBuilder {
        return .{ .allocator = a, .io = io };
    }
    fn resetSchedule(self: *TestAppBuilder) void {
        if (self.shared) |ts| ts.deinit();
        if (self.owner) |owner| owner.release();
        self.shared = null;
        self.owner = null;
        self.seed = null;
        self.name = null;
    }
    pub fn deinit(self: *TestAppBuilder) void {
        self.resetSchedule();
        self.assets.deinit();
        if (self.factory) |*factory| factory.deinit();
        self.* = undefined;
    }
    pub fn withSeed(self: TestAppBuilder, seed: u64) TestAppBuilder {
        var next = self;
        next.resetSchedule();
        next.seed = seed;
        return next;
    }
    /// The caller keeps the runtime alive. A new foreground session is
    /// created even when this scheduler already drives another app.
    pub const withDriver = withScheduler;
    pub fn withScheduler(self: TestAppBuilder, ts: *testlib.TestScheduler) TestAppBuilder {
        var next = self;
        const retained = ts.clone();
        next.resetSchedule();
        next.shared = retained;
        return next;
    }
    pub fn withAssets(self: TestAppBuilder, assets: AssetSource) TestAppBuilder {
        var next = self;
        const copy = assets.clone();
        next.assets.deinit();
        next.assets = copy;
        return next;
    }
    pub fn withTextSystem(self: TestAppBuilder, text: p.PlatformTextSystem) TestAppBuilder {
        var next = self;
        next.text = text;
        return next;
    }
    pub fn withRendererFactory(self: TestAppBuilder, factory: sim.RendererFactory) TestAppBuilder {
        var next = self;
        if (next.factory) |*previous| previous.deinit();
        next.factory = factory;
        return next;
    }
    pub fn build(self: TestAppBuilder) !TestAppContext {
        var config = self;
        defer config.deinit();
        const a = config.allocator;
        if (config.shared == null) config.owner = try session.Owner.create(a, config.io, config.seed);
        const ts = config.shared orelse config.owner.?.runtime.scheduler();
        const fg = ex.ForegroundExecutor.fromLocal(try ts.tryForeground());
        defer fg.deinit();
        var backend = try sim.TestPlatform.withResources(a, fg, config.text, config.factory);
        config.factory = null;
        errdefer backend.deinit();
        return .{ .state = try session.Session(sim.TestPlatform).init(a, config.io, backend, ts, config.owner, config.name, config.assets) };
    }
};

pub fn WindowView(comptime V: type) type {
    return struct {
        view: e.Entity(V),
        cx: VisualTestContext,
        pub fn deinit(self: *@This()) void {
            self.view.deinit();
            self.cx.deinit();
        }
    };
}

fn includeWindow() bool {
    return true;
}
fn buildEmpty(_: *Window, _: *app.Context(Empty)) Empty {
    return .{};
}

pub const TestAppContext = struct {
    const Backend = sim.TestPlatform;
    state: *session.Session(Backend),

    const M = session.Methods(@This(), Backend);
    pub const clone = M.clone;
    pub const deinit = M.deinit;
    pub const applicationHandle = M.applicationHandle;
    pub const platform = M.platform;
    pub const driver = M.scheduler;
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
    pub const init = single;
    pub const builder = TestAppBuilder.init;

    pub fn single(a: Allocator, io: std.Io) !TestAppContext {
        return builder(a, io).build();
    }
    /// The harness owns the scheduler. The test name is borrowed.
    pub fn forTest(a: Allocator, io: std.Io, ts: *testlib.TestScheduler, name: []const u8) !TestAppContext {
        var config = builder(a, io).withScheduler(ts);
        config.name = name;
        return config.build();
    }
    pub fn testFunctionName(self: *const TestAppContext) ?[]const u8 {
        return self.state.name;
    }
    pub fn newAppBuilder(self: *const TestAppContext) TestAppBuilder {
        var next = builder(self.state.allocator, self.state.io).withScheduler(self.scheduler());
        next.name = self.state.name;
        if (self.state.owner) |owner| next.owner = owner.retain();
        return next;
    }
    pub fn newApp(self: *const TestAppContext) !TestAppContext {
        return self.newAppBuilder().build();
    }
    pub fn quit(self: *const TestAppContext) void {
        self.platform().quit();
    }
    /// Request platform shutdown and drive any ready work it schedules.
    pub fn shutdown(self: *const TestAppContext) !void {
        self.quit();
        try self.runUntilParked();
    }
    /// Owned executor. backgroundExecutor and foregroundExecutor borrow.
    pub fn executor(self: *const TestAppContext) ex.BackgroundExecutor {
        return self.backgroundExecutor().clone();
    }
    /// The factory receives an owned AsyncApp and returns an owned future.
    /// In a fallible factory release the AsyncApp on failure.
    pub fn spawn(self: *const TestAppContext, factory: anytype) !ex.Task(session.Return(@TypeOf(factory)).Output) {
        var pin = self.clone();
        defer pin.deinit();
        var future = try common.unwrap(e.invoke(factory, .{pin.toAsync()}));
        errdefer common.drop(pin.state.allocator, &future);
        return pin.foregroundExecutor().spawn(future);
    }
    pub fn spawnBlocking(self: *const TestAppContext, work: anytype) !ex.Task(@TypeOf(work).Output) {
        return self.backgroundExecutor().spawnBlocking(work);
    }

    pub fn tick(self: *const TestAppContext) !bool {
        var pin = self.clone();
        defer pin.deinit();
        const did_work = try pin.scheduler().tick();
        try pin.check();
        return did_work;
    }
    /// Snapshot only this application's currently scheduled windows.
    pub fn runFrame(self: *const TestAppContext) !bool {
        var pin = self.clone();
        defer pin.deinit();
        const sent = try pin.platform().dispatchPendingFrames(includeWindow, sim.TestWindow.simulateScheduledFrame);
        try pin.check();
        return sent;
    }
    pub fn runUntilParkedWithFrame(self: *const TestAppContext) !void {
        var pin = self.clone();
        defer pin.deinit();
        try pin.runUntilParked();
        if (try pin.runFrame()) try pin.runUntilParked();
    }

    /// Build a view with (*Window, *Context(V)) -> V or !V.
    pub fn addWindow(self: *const TestAppContext, build: anytype) !gp.WindowHandle(session.Return(@TypeOf(build))) {
        const bounds = try self.read(struct {
            fn display(cx: *const App) p.Bounds {
                return p.types.maximized(null, cx.platform().displayContext());
            }
        }.display);
        return self.openWindowWithBounds(bounds, build);
    }
    pub fn openWindow(self: *const TestAppContext, size: p.Size, build: anytype) !gp.WindowHandle(session.Return(@TypeOf(build))) {
        return self.openWindowWithBounds(.{ .size = size }, build);
    }
    pub fn openWindowWithBounds(self: *const TestAppContext, bounds: p.Bounds, build: anytype) !gp.WindowHandle(session.Return(@TypeOf(build))) {
        const V = session.Return(@TypeOf(build));
        const Build = struct {
            builder_fn: session.Bound(@TypeOf(build)),
            pub fn call(job: *const @This(), w: *Window, cx: *App) !e.Entity(V) {
                const Make = struct {
                    win: *Window,
                    builder_fn: session.Bound(@TypeOf(build)),
                    pub fn call(make: *const @This(), context: *app.Context(V)) anyerror!V {
                        return e.invoke(make.builder_fn, .{ make.win, context });
                    }
                };
                return cx.new(V, &Make{ .win = w, .builder_fn = job.builder_fn });
            }
        };
        return self.openWindowWithOptions(testWindowOptions(bounds), &Build{ .builder_fn = build });
    }
    pub fn addEmptyWindow(self: *const TestAppContext) !VisualTestContext {
        const handle = try self.addWindow(buildEmpty);
        return .fromWindow(handle.erase(), self);
    }
    pub fn addWindowView(self: *const TestAppContext, build: anytype) !WindowView(session.Return(@TypeOf(build))) {
        const V = session.Return(@TypeOf(build));
        const Root = struct {
            window: gp.WindowHandle(V),
            pub fn call(job: *const @This(), cx: *const App) !e.Entity(V) {
                return job.window.entity(cx);
            }
        };
        const handle = try self.addWindow(build);
        errdefer handle.close(self.state.application.runtime.appContext()) catch {};
        return .{ .view = try self.read(&Root{ .window = handle }), .cx = .fromWindow(handle.erase(), self) };
    }

    /// Hidden window. The builder uses (*Window, *App) -> !Entity(V).
    pub fn openHeadlessWindow(self: *const TestAppContext, size: p.Size, build: anytype) !gp.WindowHandle(gp.RootType(@TypeOf(build))) {
        var options = testWindowOptions(.{ .size = size });
        options.focus = false;
        options.show = false;
        return self.openWindowWithOptions(options, build);
    }
    /// Deliver at most one pending frame. The caller owns the BGRA image.
    pub fn captureScreenshot(self: *const TestAppContext, handle: Handle) !p.BgraImage {
        var pin = self.clone();
        defer pin.deinit();
        if (pin.platform().window(handle.id)) |value| {
            var item = value;
            defer item.deinit();
            _ = item.simulateScheduledFrame();
            try item.check();
            try pin.check();
        }
        return pin.updateWindow(handle, struct {
            fn capture(_: *const Window.Views.AnyView, w: *Window, _: *App) !p.BgraImage {
                return w.host.?.native.renderToImage(w.scene());
            }
        }.capture);
    }

    pub fn notifications(self: *const TestAppContext, target: anytype) !testlib.Observation(void) {
        const Observe = struct {
            target: @TypeOf(target),
            pub fn call(job: *const @This(), cx: *App) !testlib.Observation(void) {
                return testlib.observe(job.target, cx);
            }
        };
        return self.update(&Observe{ .target = target });
    }
    pub fn events(self: *const TestAppContext, target: anytype, comptime E: type) !Events(E) {
        const Observe = struct {
            target: @TypeOf(target),
            pub fn call(job: *const @This(), cx: *App) !Events(E) {
                return Events(E).init(cx, job.target);
            }
        };
        return self.update(&Observe{ .target = target });
    }
    /// First poll checks immediately. Further checks follow notifications.
    /// Use TestForegroundExecutorExt.blockTest or poll it as a future.
    pub fn condition(self: *const TestAppContext, target: anytype, predicate: anytype) !Condition(@TypeOf(target.*).Value, @TypeOf(predicate)) {
        const stream = try self.notifications(target);
        return .{
            .stream = stream,
            .ts = self.scheduler().clone(),
            .predicate = predicate,
            .target = target.downgrade(),
            .weak = self.toAsync(),
            .allocator = self.state.allocator,
        };
    }

    /// Resolve a view against live window records. Creation associations
    /// cover entities that have not appeared in a frame yet.
    pub fn currentWindow(self: *const TestAppContext, id: e.EntityId) ?Handle {
        const host = @import("window_context/routes.zig").current(self.state.application.runtime.appContext(), id) orelse return null;
        return host.handle();
    }
    pub fn withWindow(self: *const TestAppContext, id: e.EntityId, callback: anytype) ?anyerror!common.Payload(@TypeOf(e.invoke(callback, .{ @as(*Window, undefined), @as(*App, undefined) }))) {
        const handle = self.currentWindow(id) orelse return null;
        const host = self.state.application.runtime.lookup(handle.id) orelse return null;
        if (host.busy) return null;
        var visual = VisualTestContext.fromWindow(handle, self);
        defer visual.deinit();
        return visual.update(callback);
    }
    pub fn updateWindowEntity(self: *const TestAppContext, target: anytype, callback: anytype) @TypeOf(target.downgrade().updateIn(self, callback)) {
        var weak = target.downgrade();
        defer weak.deinit();
        return weak.updateIn(self, callback);
    }

    fn subscribe(self: *const TestAppContext, comptime kind: lifecycle.Kind, callback: anytype) !Subscription {
        const Register = struct {
            cb: session.Bound(@TypeOf(callback)),
            pub fn call(job: *const @This(), cx: *App) !Subscription {
                return listen(cx, kind, job.cb);
            }
        };
        return self.update(&Register{ .cb = callback });
    }
    pub fn onAppQuit(self: *const TestAppContext, callback: anytype) !Subscription {
        return self.subscribe(.quit, callback);
    }
    pub fn observeDisplays(self: *const TestAppContext, callback: anytype) !Subscription {
        return self.subscribe(.displays, callback);
    }
    pub fn onAppLifecycle(self: *const TestAppContext, callback: anytype) !Subscription {
        return self.subscribe(.lifecycle, callback);
    }
    pub fn onMemoryWarning(self: *const TestAppContext, callback: anytype) !Subscription {
        return self.subscribe(.memory, callback);
    }
    pub fn onSystemNotificationResponse(self: *const TestAppContext, callback: anytype) !void {
        self.state.slots.replace(.response, try self.subscribe(.response, callback));
    }
    pub fn onReopen(self: *const TestAppContext, callback: anytype) !void {
        self.state.slots.replace(.reopen, try self.subscribe(.reopen, callback));
    }
    pub fn onOpenUrls(self: *const TestAppContext, callback: anytype) !void {
        self.state.slots.replace(.urls, try self.subscribe(.urls, callback));
    }
};

/// Drive a named test across the seed sequence selected by testing.runTest.
/// The callback borrows (*TestAppContext, seed) and may return void, !void
/// or a future with void output. Shutdown runs even on a failed assertion.
/// All tasks are cancelled before dropping the application for each attempt.
pub fn runTest(a: Allocator, io: std.Io, name: []const u8, options: testlib.Options, callback: anytype) !void {
    const Case = struct {
        cb: session.Bound(@TypeOf(callback)),
        allocator: Allocator,
        io: std.Io,
        name: []const u8,
        pub fn call(job: *@This(), runtime: *testlib.TestRuntime, seed: u64) !void {
            var cx = try TestAppContext.forTest(job.allocator, job.io, runtime.scheduler(), job.name);
            defer cx.deinit();
            errdefer runtime.deinit();
            {
                errdefer cx.shutdown() catch {};
                const cb = if (@typeInfo(@TypeOf(job.cb)) == .pointer) job.cb else &job.cb;
                var work = try common.unwrap(e.invoke(cb, .{ &cx, seed }));
                if (@TypeOf(work) != void) {
                    defer common.drop(job.allocator, &work);
                    try testlib.TestForegroundExecutorExt.init(cx.foregroundExecutor().*).blockTest(&work);
                }
            }
            try cx.shutdown();
            try runtime.finish();
        }
    };
    var job = Case{ .cb = callback, .allocator = a, .io = io, .name = name };
    try testlib.runTest(a, io, options, &job);
}

test "context port starts a simulated embedded app" {
    var cx = try TestAppContext.single(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    var visual = try cx.addEmptyWindow();
    defer visual.deinit();
    try visual.simulateKeystrokes("cmd-k left");
    try visual.simulateClick(.{}, .{});
    try cx.shutdown();
}
test {
    _ = @import("test_context/entities_tests.zig");
    _ = @import("test_context/windows_tests.zig");
    _ = @import("test_context/input_tests.zig");
    _ = @import("test_context/services_tests.zig");
    _ = @import("test_context/rendering_tests.zig");
}
