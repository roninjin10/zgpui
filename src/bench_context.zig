//! Zig rewrite under Apache-2.0 of crates/gpui/src/app/bench_context.rs
//! at zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Keep one BenchPlatform for all samples on a thread. Each BenchAppContext
//! borrows it and a Bencher and owns a fresh Application and TestPlatform.
//! Every context must be torn down before reusing the platform. Window
//! contexts borrow the app context at a stable address. Pass a BenchReport
//! by pointer to aggregate samples across fresh app instances.
//! Keep the first platform's allocator alive for the entire worker pool.
//! Drop retained executors, tasks and platform handles before that pool.
//! To count heap churn pass CountingAllocator.allocator() into BenchPlatform
//! and into any external systems used by the workload.
//!
//! Functions and pointers to objects with a call method are accepted, with
//! ordinary or error-union results. Task and session inputs and outputs move
//! into the driver, which calls deinit after timing and GPU collection.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Duration = std.Io.Duration;
const Instant = std.Io.Timestamp;
const application = @import("application.zig");
const app = @import("app.zig");
const App = app.App;
const entity = @import("entity.zig");
const invoke = entity.invoke;
const Window = @import("window.zig").Window;
const Handle = application.AnyWindowHandle;
const EmptyView = @import("view.zig").EmptyView;
const http = @import("http_client.zig");
const common = @import("element/common.zig");
const Payload = common.Payload;
const unwrap = common.unwrap;
const platform = @import("platform.zig");
const sim = @import("test_platform.zig");
const executor = @import("executor.zig");
const scheduler = @import("scheduler.zig");
const Dispatcher = @import("threaded_dispatcher.zig").ThreadedDispatcher;
const profiler = @import("profiler.zig");
const profiling = @import("bench_context/report.zig");
const resources = @import("bench_context/platform.zig");
const TraceScope = profiling.TraceScope;
pub const benchPlatform = resources.benchPlatform;
pub const metalRendererFactory = resources.metalRendererFactory;
pub const BenchPlatform = resources.BenchPlatform;
pub const BenchReport = profiling.BenchReport;
pub const ForegroundWorkSummary = profiling.ForegroundWorkSummary;
pub const DEFAULT_FPS = profiling.DEFAULT_FPS;
pub const Bencher = @import("bench_metrics.zig").Bencher;
pub const StopFlag = std.atomic.Value(bool);

fn Stored(comptime C: type) type {
    return if (@typeInfo(C) == .@"fn") *const C else C;
}
fn emptyUpdate(_: *App) void {}
fn always() bool {
    return true;
}
fn emptyRoot(_: *Window, cx: *App) !entity.Entity(EmptyView) {
    return cx.create(EmptyView{});
}

/// A session owns its state. The stop flag is borrowed from the fixture
/// (or from stable storage it owns) and must stay valid until state.deinit.
pub fn RendererSession(comptime T: type) type {
    return struct {
        state: T,
        window: Handle,
        stopped: *const StopFlag,

        pub fn deinit(self: *@This(), a: Allocator) void {
            common.drop(a, &self.state);
        }
    };
}

pub const BenchAppContext = struct {
    shared: *BenchPlatform,
    application: application.Application,
    platform: sim.TestPlatform,
    dispatcher: *Dispatcher,
    background: executor.BackgroundExecutor,
    journal: profiler.journal.ForegroundJournal,
    benchmark_name: ?[]const u8,
    bencher: *Bencher,
    shared_report: ?*BenchReport,
    local_report: BenchReport,
    closed: bool = false,

    pub fn init(shared: *BenchPlatform, name: ?[]const u8, b: *Bencher) !BenchAppContext {
        return build(shared, name, b, null);
    }
    pub fn initWithPlatformAndReport(shared: *BenchPlatform, name: ?[]const u8, b: *Bencher, external: *BenchReport) !BenchAppContext {
        return build(shared, name, b, external);
    }
    fn build(shared: *BenchPlatform, name: ?[]const u8, b: *Bencher, external: ?*BenchReport) !BenchAppContext {
        try shared.acquire();
        errdefer shared.release();
        const a = shared.allocator();
        const io = shared.io();
        const dispatcher = shared.dispatcher();
        const fg = try executor.ForegroundExecutor.init(dispatcher.dispatcher());
        defer fg.deinit();
        var test_platform = try sim.TestPlatform.withResources(a, fg, shared.text_system, shared.borrowedFactory());
        errdefer test_platform.deinit();
        var adapter = try test_platform.ownedPlatform();
        defer adapter.deinit();
        var blocked = try http.HttpClient.initOwned(a, http.BlockedHttpClient.init());
        defer blocked.deinit();
        var stream = try profiler.journal.installIsolated(a, .{ .system = io }, profiler.journal.MAX_JOURNAL_ENTRIES, profiler.journal.MAX_PENDING_JOURNAL_ENTRIES);
        errdefer stream.deinit();
        var application_owner = try application.Application.initWithOptions(a, io, adapter, .{ .http_client = blocked, .quit_mode = .explicit });
        errdefer application_owner.deinit();
        try application_owner.run(emptyUpdate);
        try test_platform.check();
        return .{
            .shared = shared,
            .application = application_owner,
            .platform = test_platform,
            .dispatcher = dispatcher,
            .background = fg.backgroundExecutor(),
            .journal = stream,
            .benchmark_name = name,
            .bencher = b,
            .shared_report = external,
            .local_report = .init(a),
        };
    }
    pub fn report(self: *BenchAppContext) *BenchReport {
        return self.shared_report orelse &self.local_report;
    }
    pub fn benchmarkName(self: *const BenchAppContext) ?[]const u8 {
        return self.benchmark_name;
    }
    /// Borrowed until teardown. Clone before retaining an executor.
    pub fn backgroundExecutor(self: *const BenchAppContext) *const executor.BackgroundExecutor {
        return &self.background;
    }
    pub fn foregroundExecutor(self: *const BenchAppContext) *const executor.ForegroundExecutor {
        return &self.application.runtime.foreground;
    }
    pub fn update(self: *BenchAppContext, cb: anytype) @TypeOf(self.application.update(cb)) {
        return self.application.update(cb);
    }
    pub fn read(self: *const BenchAppContext, cb: anytype) @TypeOf(self.application.runtime.owner.tryRead(cb)) {
        return self.application.runtime.owner.tryRead(cb);
    }
    pub const readApp = read;
    pub const updateApp = update;
    pub const updateForEntityCreation = update;
    pub fn readEntity(self: *const BenchAppContext, handle: anytype, cb: anytype) @TypeOf(self.application.runtime.owner.readEntity(handle, cb)) {
        return self.application.runtime.owner.readEntity(handle, cb);
    }
    pub fn updateEntity(self: *BenchAppContext, handle: anytype, cb: anytype) @TypeOf(self.application.runtime.owner.updateEntity(handle, cb)) {
        return self.application.runtime.owner.updateEntity(handle, cb);
    }
    pub fn new(self: *BenchAppContext, comptime T: type, cb: anytype) !entity.Entity(T) {
        return self.application.runtime.owner.new(T, cb);
    }
    /// Update both asset consumers together before loading any images.
    pub fn setAssetSource(self: *BenchAppContext, source: @import("assets.zig").AssetSource) !void {
        const Change = struct {
            source: @import("assets.zig").AssetSource,
            pub fn call(job: *const @This(), cx: *App) !void {
                const services = try cx.globalMut(@import("image_loader.zig").Services);
                const svg = try cx.globalMut(@import("svg.zig").SvgServices);
                var copy = svg.*;
                copy.renderer.asset_source = job.source;
                const adapter = try copy.imageRenderer();
                const new_svg = job.source.clone();
                const new_source = job.source.clone();
                svg.renderer.asset_source.deinit();
                svg.renderer.asset_source = new_svg;
                services.asset_source.deinit();
                services.asset_source = new_source;
                if (services.svg_renderer) |*old| old.deinit();
                services.svg_renderer = adapter;
            }
        };
        try self.update(&Change{ .source = source });
        try self.check();
    }

    pub fn check(self: *BenchAppContext) !void {
        try self.shared.check();
        try self.platform.check();
        try self.application.check();
    }
    /// Runs one snapshot of scheduled frames, allowing callbacks to close
    /// other windows or schedule more frames for the next turn.
    fn dispatchPendingFrames(self: *BenchAppContext, predicate: anytype) !bool {
        const Deliver = struct {
            failure: ?anyerror = null,
            pub fn call(d: *@This(), win: sim.TestWindow) bool {
                if (d.failure != null or !win.frameScheduled()) return false;
                const ran = win.simulateFrameRequest(.{});
                if (win.state.render_error) |err| {
                    win.state.render_error = null;
                    d.failure = err;
                }
                return ran;
            }
        };
        var deliver = Deliver{};
        const ran = try self.platform.dispatchPendingFrames(predicate, &deliver);
        if (deliver.failure) |err| return err;
        try self.check();
        return ran;
    }
    fn frames(self: *BenchAppContext) !void {
        _ = try self.dispatchPendingFrames(always);
    }
    const Pump = struct {
        cx: *BenchAppContext,
        failure: ?anyerror = null,

        fn canRun(pump: *Pump) bool {
            return pump.failure == null;
        }
        fn after(pump: *Pump) void {
            pump.cx.frames() catch |err| {
                pump.failure = err;
            };
        }
        fn ready(pump: *Pump) bool {
            return pump.cx.dispatcher.runReadyMainTasksWith(pump, canRun, after);
        }
        fn turn(pump: *Pump) bool {
            if (pump.failure != null) return pump.cx.dispatcher.runReadyMainTasks();
            const ran = pump.ready();
            if (!ran) pump.after();
            return ran;
        }
    };
    pub fn runUntilIdle(self: *BenchAppContext) !void {
        var pump = Pump{ .cx = self };
        self.dispatcher.runUntilIdleWith(&pump, Pump.turn);
        if (pump.failure) |err| return err;
        try self.check();
    }
    /// Release cascaded entity drops and work queued by effect callbacks.
    pub fn settle(self: *BenchAppContext) !void {
        while (true) {
            try self.runUntilIdle();
            try self.update(emptyUpdate);
            try self.frames();
            if (self.dispatcher.isIdle()) return;
        }
    }
    /// ready() returns ?T. Test readiness before presenting each frame.
    pub fn runUntil(self: *BenchAppContext, ready: anytype) anyerror!@typeInfo(@TypeOf(invoke(ready, .{}))).optional.child {
        const Result = @typeInfo(@TypeOf(invoke(ready, .{}))).optional.child;
        const Wait = struct {
            cx: *BenchAppContext,
            predicate: Stored(@TypeOf(ready)),
            failure: ?anyerror = null,
            fn poll(w: *@This()) ?anyerror!Result {
                if (w.failure) |err| return @as(anyerror!Result, err);
                const value = invoke(w.predicate, .{}) orelse return null;
                return @as(anyerror!Result, value);
            }
            fn deliver(w: *@This()) bool {
                return w.cx.dispatchPendingFrames(always) catch |err| {
                    w.failure = err;
                    return true;
                };
            }
        };
        var wait = Wait{ .cx = self, .predicate = ready };
        return try self.dispatcher.runUntilWithFrames(&wait, Wait.poll, Wait.deliver);
    }

    /// Create an active, maximized test window with a concrete view.
    pub fn addWindow(self: *BenchAppContext, builder: anytype) !BenchWindowContext {
        const Open = struct {
            cb: Stored(@TypeOf(builder)),
            pub fn call(job: *@This(), cx: *App) !Handle {
                const bounds = platform.types.maximized(null, cx.runtime.?.platform.displayContext());
                return (try cx.openWindow(.{ .window_bounds = .{ .windowed = bounds } }, job.cb)).erase();
            }
        };
        var open = Open{ .cb = builder };
        const handle = try self.update(&open);
        errdefer handle.close(self.application.runtime.appContext()) catch {};
        var window = BenchWindowContext{ .cx = self, .window = handle };
        try window.update(struct {
            fn activate(w: *Window, _: *App) void {
                w.activateWindow();
            }
        }.activate);
        try self.runUntilIdle();
        return window;
    }
    pub fn addEmptyWindow(self: *BenchAppContext) !BenchWindowContext {
        return self.addWindow(emptyRoot);
    }

    fn gpu(self: *BenchAppContext, record: bool) !void {
        const a = self.shared.allocator();
        const windows = try self.platform.windows(a);
        defer {
            for (windows) |*w| w.deinit();
            a.free(windows);
        }
        for (windows) |win| {
            var stats = win.takeGpuStats() catch |err| switch (err) {
                error.GpuStatsUnsupported => continue,
                else => return err,
            };
            defer stats.deinit(self.shared.gpu_allocator);
            if (record) try self.report().recordGpuStats(stats);
        }
    }
    fn beginTrace(self: *BenchAppContext) !TraceScope {
        try self.frames();
        try self.gpu(false);
        return TraceScope.start(self.journal);
    }
    fn finishTrace(self: *BenchAppContext, scope: *TraceScope) !void {
        try scope.finish(self.report());
        try self.gpu(true);
        try self.check();
    }
    /// A single interval with frame delivery after each callback and no
    /// foreground pumping. Use benchTask to wait for task completion.
    pub fn benchIter(self: *BenchAppContext, benchmark: anytype) !void {
        try self.benchFrames(false, self, benchmark);
    }
    fn benchFrames(self: *BenchAppContext, comptime pump_ready: bool, receiver: anytype, cb: anytype) !void {
        const b = self.bencher;
        try b.beginSample();
        errdefer b.abortSample();
        var trace = try self.beginTrace();
        defer trace.deinit();
        if (b.iterations > 0) {
            try b.start();
            for (0..b.iterations) |_| {
                if (pump_ready) {
                    var pump = Pump{ .cx = self };
                    _ = pump.ready();
                    if (pump.failure) |err| return err;
                }
                try unwrap(invoke(cb, .{receiver}));
                try self.frames();
            }
            try b.finish();
        }
        try self.finishTrace(&trace);
        try b.finishSample(self.report().metrics());
    }
    /// Borrow an Entity or an Entity pointer for the loop. Each iteration
    /// pumps one ready batch, updates the view and delivers pending frames.
    pub fn benchRenderer(self: *BenchAppContext, view: anytype, cb: anytype) !void {
        const Step = struct {
            cx: *BenchAppContext,
            handle: @TypeOf(view),
            callback: Stored(@TypeOf(cb)),
            fn run(step: *@This()) !void {
                const ptr = if (@typeInfo(@TypeOf(view)) == .pointer) step.handle else &step.handle;
                try step.cx.updateWindowEntity(ptr, step.callback);
            }
        };
        var step = Step{ .cx = self, .handle = view, .callback = cb };
        try self.benchFrames(true, &step, Step.run);
    }
    fn emptySetup(_: *BenchAppContext) void {}
    /// Time production foreground, background, timer or externally woken work.
    pub fn benchTask(self: *BenchAppContext, benchmark: anytype) !void {
        try self.batches(.task, .zero, emptySetup, benchmark);
    }
    /// setup(*BenchAppContext) returns T. benchmark(*T, *BenchAppContext)
    /// returns a Task whose output is destroyed before its borrowed input.
    pub fn benchBatchedTask(self: *BenchAppContext, setup: anytype, benchmark: anytype) !void {
        try self.batches(.batched_task, .zero, setup, benchmark);
    }
    /// Setup returns RendererSession(T). input(*T, turn, *Window, *App)
    /// runs until a release store stops the session and presentation drains.
    pub fn benchRendererSession(self: *BenchAppContext, timeout: Duration, setup: anytype, input: anytype) !void {
        try self.batches(.session, timeout, setup, input);
    }
    const Kind = enum { task, batched_task, session };
    fn batches(self: *BenchAppContext, comptime kind: Kind, timeout: Duration, setup: anytype, cb: anytype) !void {
        const b = self.bencher;
        try b.beginSample();
        errdefer b.abortSample();
        for (0..b.iterations) |_| {
            try self.settle();
            var input = try unwrap(invoke(setup, .{self}));
            defer common.drop(self.shared.allocator(), &input);
            var trace = try self.beginTrace();
            defer trace.deinit();
            try b.start();
            // Unwind the measurement before dropping the fixture on failure.
            errdefer if (b.measurement.running) {
                _ = b.measurement.end() catch {};
            };
            if (kind == .session) {
                try self.session(timeout, &input, cb);
                try b.finish();
                try self.finishTrace(&trace);
            } else {
                const task = try unwrap(if (kind == .task) invoke(cb, .{self}) else invoke(cb, .{ &input, self }));
                var output = try self.complete(task);
                defer common.drop(self.shared.allocator(), &output);
                try b.finish();
                try self.finishTrace(&trace);
            }
        }
        try b.finishSample(self.report().metrics());
    }
    /// Await through a real foreground runnable. Its waiter handles external
    /// wakeups even when the thread pool is idle. Results never cross threads.
    fn complete(self: *BenchAppContext, task: anytype) anyerror!Payload(@TypeOf(task).Output) {
        const Await = struct {
            pub const Output = @TypeOf(task).Output;
            inner: @TypeOf(task),
            pub fn poll(job: *@This(), waker: scheduler.Waker) scheduler.Poll(Output) {
                return job.inner.poll(waker);
            }
            pub fn deinit(job: *@This()) void {
                job.inner.deinit();
            }
        };
        var completion = blk: {
            var waiting = Await{ .inner = task };
            errdefer waiting.deinit();
            try self.frames();
            break :blk try self.foregroundExecutor().spawn(waiting);
        };
        defer completion.deinit();
        const Ready = struct {
            value: *@TypeOf(completion),
            pub fn call(job: *const @This()) ?void {
                return if (job.value.isReady()) {} else null;
            }
        };
        try self.runUntil(&Ready{ .value = &completion });
        return switch (completion.poll(.noop)) {
            .ready => |output| output,
            .failed => |err| err,
            .cancelled => error.TaskCancelled,
            .pending => unreachable,
        };
    }

    const Deadline = struct {
        cx: *BenchAppContext,
        window: Handle,
        stopped: *const StopFlag,
        expires: Instant,
        failure: ?anyerror = null,

        fn check(d: *Deadline) !void {
            if (d.failure) |err| return err;
            if (Instant.now(d.cx.shared.io(), .awake).nanoseconds >= d.expires.nanoseconds) return error.RendererSessionTimeout;
            if (d.cx.application.runtime.lookup(d.window.id) == null) return error.WindowClosed;
        }
        fn finished(d: *Deadline) bool {
            if (!d.stopped.load(.acquire)) return false;
            const host = d.cx.application.runtime.lookup(d.window.id) orelse return false;
            return !(host.isDirty() or host.pacer.needs_present or host.pacer.deferred_force_render);
        }
        fn valid(d: *Deadline) bool {
            d.check() catch |err| {
                d.failure = err;
                return false;
            };
            return true;
        }
        fn canPoll(d: *Deadline) bool {
            return d.valid() and !d.stopped.load(.acquire);
        }
        pub fn call(d: *Deadline) bool {
            return d.valid() and !d.finished();
        }
        fn dispatch(d: *Deadline) void {
            if (!d.valid()) return;
            _ = d.cx.dispatchPendingFrames(d) catch |err| {
                d.failure = err;
                return;
            };
            _ = d.valid();
        }
    };
    fn session(self: *BenchAppContext, timeout: Duration, fixture: anytype, input: anytype) !void {
        const start = Instant.now(self.shared.io(), .awake);
        var d = Deadline{
            .cx = self,
            .stopped = fixture.stopped,
            .window = fixture.window,
            .expires = .fromNanoseconds(start.nanoseconds +| timeout.nanoseconds),
        };
        var turn: u64 = 0;
        const Input = struct {
            deadline: *Deadline,
            state: *@TypeOf(fixture.state),
            cb: Stored(@TypeOf(input)),
            index: u64,
            pub fn call(job: *@This(), w: *Window, cx: *App) !void {
                if (job.deadline.canPoll()) try unwrap(invoke(job.cb, .{ job.state, job.index, w, cx }));
            }
        };
        while (true) {
            try d.check();
            if (d.finished()) break;
            if (d.canPoll()) {
                _ = self.dispatcher.runReadyMainTasksWith(&d, Deadline.canPoll, Deadline.dispatch);
                if (!d.canPoll()) continue;
                var job = Input{ .deadline = &d, .state = &fixture.state, .cb = input, .index = turn };
                try self.updateWindow(d.window, &job);
            }
            d.dispatch();
            turn += 1;
        }
    }

    pub fn updateWindow(self: *BenchAppContext, handle: Handle, cb: anytype) anyerror!Payload(@TypeOf(invoke(cb, .{ @as(*Window, undefined), @as(*App, undefined) }))) {
        const Result = Payload(@TypeOf(invoke(cb, .{ @as(*Window, undefined), @as(*App, undefined) })));
        const Job = struct {
            window: Handle,
            cb: Stored(@TypeOf(cb)),
            pub fn call(job: *const @This(), cx: *App) anyerror!Result {
                const host = try job.window.resolve(cx);
                if (host.busy) return error.WindowBusy;
                host.busy = true;
                defer host.leave();
                return invoke(job.cb, .{ host.window, cx });
            }
        };
        return self.update(&Job{ .window = handle, .cb = cb });
    }
    /// Look up the current render tree for Entity and WeakEntity updates.
    /// A detached entity returns null. Conflicts and callback failures are
    /// returned separately, preserving the WeakEntity.updateIn protocol.
    pub fn withWindow(self: *BenchAppContext, id: entity.EntityId, cb: anytype) ?anyerror!Payload(@TypeOf(invoke(cb, .{ @as(*Window, undefined), @as(*App, undefined) }))) {
        const Result = Payload(@TypeOf(invoke(cb, .{ @as(*Window, undefined), @as(*App, undefined) })));
        const Job = struct {
            id: entity.EntityId,
            callback: Stored(@TypeOf(cb)),

            pub fn call(job: *const @This(), cx: *App) ?anyerror!Result {
                for (cx.runtime.?.windows.values()) |host| {
                    if (host.closing or !(host.window.root_view.eql(job.id) or host.window.wasViewRendered(job.id))) continue;
                    if (host.busy) return @as(anyerror!Result, error.WindowBusy);
                    host.busy = true;
                    defer host.leave();
                    return @as(anyerror!Result, invoke(job.callback, .{ host.window, cx }));
                }
                return null;
            }
        };
        return self.update(&Job{ .id = id, .callback = cb }) catch |err| @as(anyerror!Result, err);
    }

    /// Re-resolve each turn, as a moving child may have changed windows.
    pub fn updateWindowEntity(self: *BenchAppContext, handle: anytype, cb: anytype) anyerror!EntityResult(@TypeOf(handle.*).Value, @TypeOf(cb)) {
        const T = @TypeOf(handle.*).Value;
        const Result = EntityResult(T, @TypeOf(cb));
        const Job = struct {
            view: *const entity.Entity(T),
            cb: Stored(@TypeOf(cb)),

            pub fn call(job: *const @This(), window: *Window, cx: *App) !Result {
                return cx.updateEntity(job.view, &Update{ .window = window, .cb = job.cb });
            }
            const Update = struct {
                window: *Window,
                cb: Stored(@TypeOf(cb)),
                pub fn call(state: *const @This(), value: *T, ctx: *app.Context(T)) anyerror!Result {
                    return invoke(state.cb, .{ value, state.window, ctx });
                }
            };
        };
        var copy = try handle.clone();
        defer copy.deinit();
        const job = Job{ .view = &copy, .cb = cb };
        return self.withWindow(copy.entityId(), &job) orelse error.EntityHasNoWindow;
    }
    fn EntityResult(comptime T: type, comptime C: type) type {
        return Payload(@TypeOf(invoke(@as(Stored(C), undefined), .{ @as(*T, undefined), @as(*Window, undefined), @as(*app.Context(T), undefined) })));
    }

    /// Dispose the app before cancelling the shared timer heap. A timer
    /// destructor may schedule a new timer. Drain each batch before retrying.
    pub fn teardown(self: *BenchAppContext) !void {
        if (self.closed) return;
        if (self.bencher.busy) return error.MeasurementAlreadyRunning;
        self.closed = true;
        defer self.shared.release();
        defer self.local_report.deinit();
        defer self.journal.deinit();
        var failure: ?anyerror = null;
        self.runUntilIdle() catch |err| {
            failure = err;
        };
        self.update(App.quit) catch |err| {
            if (failure == null) failure = err;
        };
        self.runUntilIdle() catch |err| {
            if (failure == null) failure = err;
        };
        self.application.deinit();
        self.background.deinit();
        self.platform.deinit();
        self.dispatcher.runUntilIdle();
        for (0..100) |_| {
            if (self.dispatcher.cancelPendingTimers() == 0) {
                if (failure) |err| return err;
                return;
            }
            self.dispatcher.runUntilIdle();
        }
        const a = self.shared.allocator();
        if (self.dispatcher.debugState(a)) |state| {
            defer a.free(state);
            std.debug.print("benchmark teardown kept scheduling timers: {s}\n", .{state});
        } else |_| {}
        return error.BenchmarkKeepsSchedulingTimers;
    }
    pub fn deinit(self: *BenchAppContext) void {
        self.teardown() catch |err| std.debug.panic("benchmark teardown failed ({t})", .{err});
    }
};

/// A borrowed benchmark window. Closing it invalidates the handle. A
/// BenchWindowContext itself owns no application or platform resources.
pub const BenchWindowContext = struct {
    cx: *BenchAppContext,
    window: Handle,

    pub fn appContext(self: *BenchWindowContext) *BenchAppContext {
        return self.cx;
    }
    pub fn windowHandle(self: *const BenchWindowContext) Handle {
        return self.window;
    }
    pub fn runUntilIdle(self: *const BenchWindowContext) !void {
        try self.cx.runUntilIdle();
    }
    pub fn readApp(self: *const BenchWindowContext, cb: anytype) @TypeOf(self.cx.read(cb)) {
        return self.cx.read(cb);
    }
    pub fn updateApp(self: *BenchWindowContext, cb: anytype) @TypeOf(self.cx.update(cb)) {
        return self.cx.update(cb);
    }
    pub fn update(self: *BenchWindowContext, cb: anytype) @TypeOf(self.cx.updateWindow(self.window, cb)) {
        return self.cx.updateWindow(self.window, cb);
    }
    pub const updateContextWindow = update;
    pub fn readEntity(self: *const BenchWindowContext, handle: anytype, cb: anytype) @TypeOf(self.cx.readEntity(handle, cb)) {
        return self.cx.readEntity(handle, cb);
    }
    pub fn updateEntity(self: *BenchWindowContext, handle: anytype, cb: anytype) @TypeOf(self.cx.updateEntity(handle, cb)) {
        return self.cx.updateEntity(handle, cb);
    }
    pub fn updateWindowEntity(self: *BenchWindowContext, handle: anytype, cb: anytype) @TypeOf(self.cx.updateWindowEntity(handle, cb)) {
        return self.cx.updateWindowEntity(handle, cb);
    }
    pub fn withWindow(self: *BenchWindowContext, id: entity.EntityId, cb: anytype) @TypeOf(self.cx.withWindow(id, cb)) {
        return self.cx.withWindow(id, cb);
    }
    pub fn new(self: *BenchWindowContext, comptime T: type, build: anytype) !entity.Entity(T) {
        const Create = struct {
            build: Stored(@TypeOf(build)),
            pub fn call(job: *const @This(), cx: *App) !entity.Entity(T) {
                return cx.new(T, job.build);
            }
        };
        return self.updateForEntityCreation(&Create{ .build = build });
    }
    pub fn updateForEntityCreation(self: *BenchWindowContext, cb: anytype) anyerror!Payload(@TypeOf(invoke(cb, .{@as(*App, undefined)}))) {
        const Job = struct {
            cb: Stored(@TypeOf(cb)),
            pub fn call(job: *const @This(), _: *Window, cx: *App) @TypeOf(invoke(job.cb, .{cx})) {
                return invoke(job.cb, .{cx});
            }
        };
        return self.update(&Job{ .cb = cb });
    }
    /// Replace the setup root, returning a separate owned entity handle.
    pub fn replaceRoot(self: *BenchWindowContext, builder: anytype) !entity.Entity(application.RootType(@TypeOf(builder))) {
        const T = application.RootType(@TypeOf(builder));
        const Replace = struct {
            builder: Stored(@TypeOf(builder)),
            pub fn call(job: *@This(), w: *Window, cx: *App) !entity.Entity(T) {
                var root = try unwrap(invoke(job.builder, .{ w, cx }));
                errdefer root.deinit();
                const owned = try root.clone();
                const host = w.host.?;
                host.root.?.deinit();
                host.root = Window.Views.AnyView.from(owned);
                w.root_view = root.entityId();
                w.refresh();
                return root;
            }
        };
        var job = Replace{ .builder = builder };
        const result = try self.update(&job);
        self.window.root_type = .of(T);
        return result;
    }
    pub fn simulateResize(self: *const BenchWindowContext, size: platform.Size) !void {
        const host = try self.window.resolve(self.cx.application.runtime.appContext());
        if (host.busy) return error.WindowBusy;
        var target = self.cx.platform.window(self.window.id) orelse return error.WindowClosed;
        defer target.deinit();
        target.simulateResize(size);
        try self.cx.check();
    }
    pub fn benchWindow(self: *BenchWindowContext, cb: anytype) !void {
        try self.cx.benchFrames(true, self, cb);
    }
};

test {
    _ = @import("bench_context/tests.zig");
}
