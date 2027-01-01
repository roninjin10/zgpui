//! Tests for the Apache-2.0 Zig rewrite of crates/gpui/src/app/bench_context.rs.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const bench = @import("../bench_context.zig");
const metrics = @import("../bench_metrics.zig");

test "bench context real application startup" {
    var shared = try bench.BenchPlatform.init(a, t.io, .{ .workers = 2 });
    defer shared.deinit();
    var measurement = try metrics.BenchMeasurement.init(a, metrics.WallTime.init(t.io));
    defer measurement.deinit();
    var b = bench.Bencher.init(&measurement, 3);
    var cx = try bench.BenchAppContext.init(&shared, "startup", &b);
    defer cx.deinit();
    var win = try cx.addEmptyWindow();
    try win.runUntilIdle();
    try t.expect(win.windowHandle().isActive(cx.application.runtime.appContext()).?);
}

const app = @import("../app.zig");
const App = app.App;
const Window = @import("../window.zig").Window;
const p = @import("../platform.zig");
const assets = @import("../assets.zig");
const profiler = @import("../profiler.zig");
const scheduler = @import("../scheduler.zig");
const Task = scheduler.Task;
const Cx = bench.BenchAppContext;
const Win = bench.BenchWindowContext;
const px = @import("../geometry.zig").px;
const Atomic = std.atomic.Value(u64);
const Entity = @import("../entity.zig").Entity;
const String = []const u8;

test "bench context startup reuses a dispatcher, owns fresh registries and cancels outstanding timers without leaks" {
    const Source = struct {
        releases: *usize,
        pub fn load(_: *const @This(), path: String) !?assets.AssetBytes {
            return if (std.mem.eql(u8, path, "fixture")) .fromBorrowed("ok") else null;
        }
        pub fn list(_: *const @This(), _: String) !assets.AssetList {
            return .fromBorrowed(&.{});
        }
        pub fn deinit(self: *@This()) void {
            self.releases.* += 1;
        }
        fn check(cx: *const App) !void {
            try t.expect(cx.httpClient() != null);
            var data = (try cx.assetSource().load("fixture")).?;
            defer data.deinit();
            var svg = (try cx.svgRenderer().asset_source.load("fixture")).?;
            defer svg.deinit();
            try t.expectEqual(@import("../application.zig").QuitMode.explicit, cx.runtime.?.quit_mode);
        }
    };
    var counted = metrics.CountingAllocator.init(a);
    defer counted.deinit();
    const before = metrics.allocationStats().?;
    var releases: usize = 0;
    const wall = metrics.WallTime.init(t.io);
    {
        var shared = try bench.BenchPlatform.init(counted.allocator(), t.io, .{ .workers = 2 });
        defer shared.deinit();
        var second = try bench.benchPlatform(counted.allocator(), t.io, null, null);
        defer second.deinit();
        try t.expect(shared.dispatcher() == second.dispatcher());
        var m = try metrics.BenchMeasurement.init(a, wall);
        defer m.deinit();
        var b = bench.Bencher.init(&m, 1);
        for (0..3) |i| {
            const began = wall.start();
            var cx = try Cx.init(&shared, "startup", &b);
            defer cx.deinit();
            const elapsed = wall.end(began);
            try t.expect(elapsed.nanoseconds > 0);
            try t.expectEqualStrings("startup", cx.benchmarkName().?);
            try t.expectEqual(0, cx.application.runtime.windows.count());
            try t.expectError(error.BenchmarkContextAlreadyRunning, Cx.init(&second, null, &b));
            var source = try assets.AssetSource.initOwned(a, Source{ .releases = &releases });
            defer source.deinit();
            try cx.setAssetSource(source);
            source.deinit();
            try cx.readApp(Source.check);
            _ = try cx.addEmptyWindow();
            var timer = try cx.backgroundExecutor().timer(.fromSeconds(60));
            defer timer.deinit();
            try cx.runUntilIdle();
            try t.expect(timer.poll(.noop) == .pending);
            try cx.teardown();
            try t.expect(timer.poll(.noop) == .ready);
            try t.expectEqual(i + 1, releases);
            try t.expect(shared.dispatcher().isIdle());
            try t.expectEqual(0, shared.dispatcher().cancelPendingTimers());
            std.debug.print("startup {d} us, ", .{elapsed.toMicroseconds()});
        }
    }
    const after = metrics.allocationStats().?;
    try t.expect(after.allocations > before.allocations);
    try t.expectEqual(before.liveBytes(), after.liveBytes());
    std.debug.print("{d} counted allocations, zero live byte change\n", .{after.allocations - before.allocations});
}

test "bench context report separates draw, input, small polls, GPU counts and budget boundaries" {
    const Report = bench.BenchReport;
    try t.expectError(error.InvalidFrameRate, Report.withFps(a, 0));
    try t.expectError(error.InvalidFrameBudget, Report.withFps(a, std.time.ns_per_s + 1));
    var r = try Report.withFrameBudgetNanos(a, 100);
    defer r.deinit();
    var buf: [4096]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try r.write(&out, "nothing");
    try t.expectEqual(0, out.buffered().len);
    try t.expect(r.foregroundWork() == null);
    const draw = profiler.FrameTiming{ .window_id = 5, .draw_start = .fromNanoseconds(101), .draw_end = .fromNanoseconds(301), .dirty_at = .fromNanoseconds(1), .invalidations = 9 };
    const present = profiler.PresentTiming{ .window_id = 5, .present_start = .fromNanoseconds(311), .present_end = .fromNanoseconds(390), .animation_interval = .fromNanoseconds(50) };
    try r.recordFrameTimings(&.{ .{ .draw = draw }, .{ .present = present } });
    try r.recordForegroundEvents(&.{
        .{ .draw = draw },
        .{ .present = present },
        .{ .input = .{ .kind = "test", .start = .fromNanoseconds(0), .end = .fromNanoseconds(201), .caused_invalidation = true } },
        .{ .small_polls = .{ .since = .fromNanoseconds(0), .until = .fromNanoseconds(9000), .summary = .{ .count = 3, .total = .fromNanoseconds(100) } } },
    });
    const summary = r.foregroundWork().?;
    try t.expectEqual(301, summary.total.nanoseconds);
    try t.expectEqual(2, summary.count);
    try t.expectEqual(100, summary.p50.nanoseconds);
    try t.expectEqual(201, summary.p99.nanoseconds);
    try t.expectEqual(2, summary.frame_budget_overruns_total);
    try t.expectEqual(2, summary.frame_budget_overruns_max);
    try t.expectEqual(1, r.budgetOverruns(.fromNanoseconds(200)));
    try t.expectEqual(0, r.budgetOverruns(.zero));
    try t.expectEqual(200, r.frame_snapshot.draw.max());
    try t.expectEqual(300, r.frame_snapshot.dirty_to_draw.max());
    try t.expectEqual(50, r.frame_snapshot.present_interval.max());
    try t.expectEqual(9, r.frame_snapshot.invalidations_per_frame.max());
    try r.recordGpuStats(.{ .frame_times = &.{.fromMilliseconds(7)}, .vertex_shader_invocations = &.{ 100_001, 100_003 }, .fragment_shader_invocations = &.{ 0, std.math.maxInt(u64) } });
    try t.expectEqual(100_002, r.frame_snapshot.gpu_vertex_invocations.mean().?);
    try t.expectEqual(std.math.maxInt(u64), r.frame_snapshot.gpu_fragment_invocations.max);
    try r.write(&out, "test");
    for ([_]String{ "window draw:", "frame budget overruns total: 2", "GPU vertex shader invocations per frame: mean 100002.0", "foreground executor work", "GPU frame time" }) |fragment|
        try t.expect(std.mem.indexOf(u8, out.buffered(), fragment) != null);
}

const Counter = struct {
    changes: usize = 0,
    renders: usize = 0,

    fn build(_: *Window, cx: *App) !Entity(Counter) {
        return cx.create(Counter{});
    }
    pub fn render(self: *Counter, _: *Window, _: *app.Context(Counter)) @import("../element.zig").Empty(Window) {
        self.renders += 1;
        return .{};
    }
    fn step(self: *Counter, _: *Window, ctx: *app.Context(Counter)) void {
        self.changes += 1;
        ctx.notify();
    }
    fn resize(win: *Win) !void {
        const size = try win.updateContextWindow(struct {
            fn sizeOf(w: *Window, _: *App) p.Size {
                return w.viewportSize();
            }
        }.sizeOf);
        try win.simulateResize(.init(px(220), if (size.height.value == 100) px(110) else px(100)));
    }
};

test "bench context real view update and resize draw once per iteration and skip unavailable GPU stats" {
    var shared = try bench.BenchPlatform.init(a, t.io, .{ .workers = 2 });
    defer shared.deinit();
    var measure = try metrics.BenchMeasurement.init(a, metrics.WallTime.init(t.io));
    defer measure.deinit();
    var b = bench.Bencher.init(&measure, 4);
    var cx = try Cx.init(&shared, "render", &b);
    defer cx.deinit();
    var win = try cx.addEmptyWindow();
    var view = try win.replaceRoot(Counter.build);
    defer view.deinit();
    try win.runUntilIdle();
    const state = view.read(cx.application.runtime.appContext());
    const rendered = state.renders;
    try cx.benchRenderer(&view, Counter.step);
    try t.expectEqual(4, state.changes);
    try t.expectEqual(rendered + 4, state.renders);
    try t.expect(b.perIteration().? > 0);
    try t.expectEqual(4, cx.report().frame_snapshot.draw.len());
    try t.expectEqual(4, cx.report().frame_snapshot.invalidations_per_frame.len());
    try t.expectEqual(4, cx.report().frame_snapshot.dirty_to_draw.len());
    try t.expect(cx.report().frame_snapshot.gpu_frame_time.isEmpty());
    try t.expectEqual(0, cx.report().frame_snapshot.gpu_vertex_invocations.samples);
    try win.benchWindow(Counter.resize);
    try t.expectEqual(8, cx.report().frame_snapshot.draw.len());
    try view.updateIn(&win, Counter.step);
    try win.runUntilIdle();
    try t.expectEqual(5, state.changes);
    var weak = view.downgrade();
    defer weak.deinit();
    try weak.updateIn(&win, Counter.step);
    try weak.updateIn(&cx, Counter.step);
    try t.expectEqual(7, state.changes);
    try win.windowHandle().close(cx.application.runtime.appContext());
    try t.expectError(error.NoCurrentWindow, weak.updateIn(&win, Counter.step));
    try t.expectError(error.EntityHasNoWindow, cx.benchRenderer(&view, Counter.step));
    try t.expectError(error.WindowClosed, win.simulateResize(.init(px(10), px(10))));
    try t.expect(!profiler.traceEnabled());
    try t.expect(!b.busy);
}

const Work = struct {
    ticks: Atomic = .init(0),
    drops: usize = 0,
    outputs: usize = 0,
    const Input = struct {
        owner: *Work,
        pub fn deinit(self: *@This()) void {
            self.owner.drops += 1;
            _ = self.owner.ticks.fetchAdd(3000, .seq_cst);
        }
    };
    const Output = struct {
        owner: *Work,
        pub fn deinit(self: *@This()) void {
            std.debug.assert(self.owner.outputs == self.owner.drops);
            self.owner.outputs += 1;
            _ = self.owner.ticks.fetchAdd(2000, .seq_cst);
        }
    };
    pub fn call(self: *Work, cx: *Cx) !void {
        try t.expectError(error.MeasurementAlreadyRunning, cx.benchIter(nothing));
        _ = self.ticks.fetchAdd(11, .seq_cst);
    }
    fn nothing(_: *Cx) void {}
    fn step(input: *Input, _: *Cx) Task(Output) {
        _ = input.owner.ticks.fetchAdd(11, .seq_cst);
        return .ready(.{ .owner = input.owner });
    }
    fn fail(_: *Cx) !void {
        return error.FailedWork;
    }
    const Setup = struct {
        work: *Work,
        pub fn call(job: *@This(), _: *Cx) Input {
            _ = job.work.ticks.fetchAdd(1000, .seq_cst);
            return .{ .owner = job.work };
        }
    };
};

test "bench context secondary normalization across batched intervals, output before input drop and restored traces on errors" {
    var shared = try bench.BenchPlatform.init(a, t.io, .{ .workers = 2 });
    defer shared.deinit();
    var work = Work{};
    var measure = try metrics.BenchMeasurement.init(a, metrics.WallTime.init(t.io));
    defer measure.deinit();
    try measure.withSecondary("ticks", metrics.FakeCounter.init(&work.ticks));
    var report = bench.BenchReport.init(a);
    defer report.deinit();
    var b = bench.Bencher.init(&measure, 6);
    var cx = try Cx.initWithPlatformAndReport(&shared, "normalize", &b, &report);
    defer cx.deinit();
    try t.expectError(error.FailedWork, cx.benchIter(Work.fail));
    try t.expect(!profiler.traceEnabled());
    _ = work.ticks.fetchAdd(1_000_000, .seq_cst);
    try cx.benchIter(&work);
    var setup = Work.Setup{ .work = &work };
    try cx.benchBatchedTask(&setup, Work.step);
    try t.expectEqualSlices(f64, &.{ 11, 11 }, report.metrics().values("ticks").?);
    try t.expectEqual(6, work.drops);
    try t.expectEqual(6, work.outputs);
    var guard = profiler.traceScope();
    defer guard.deinit();
    try t.expectError(error.FailedWork, cx.benchIter(Work.fail));
    try t.expect(profiler.traceEnabled());
}

test "bench context real foreground polls, background task and timer without windows exclude setup" {
    const Long = struct {
        pub const Output = void;
        expect_trace: bool = true,
        pub fn poll(self: *@This(), _: scheduler.Waker) scheduler.Poll(void) {
            if (profiler.traceEnabled() != self.expect_trace) return .{ .failed = error.UnexpectedTraceState };
            std.Io.sleep(t.io, .fromMilliseconds(5), .awake) catch |err| return .{ .failed = err };
            return .{ .ready = {} };
        }
        fn run(cx: *Cx) !Task(void) {
            return cx.foregroundExecutor().spawn(@This(){});
        }
        fn background(cx: *Cx) !Task(void) {
            return cx.backgroundExecutor().spawn(@This(){});
        }
        fn timer(cx: *Cx) !Task(void) {
            var wait = try cx.backgroundExecutor().timer(.fromMilliseconds(1));
            errdefer wait.deinit();
            return cx.foregroundExecutor().spawn(wait);
        }
        fn setup(cx: *Cx) !void {
            var task = try cx.foregroundExecutor().spawn(@This(){ .expect_trace = false });
            defer task.deinit();
            try cx.runUntilIdle();
            try t.expect(task.poll(.noop) == .ready);
        }
        fn measured(_: *void, cx: *Cx) !Task(void) {
            return run(cx);
        }
    };
    var shared = try bench.BenchPlatform.init(a, t.io, .{ .workers = 2 });
    defer shared.deinit();
    var measure = try metrics.BenchMeasurement.init(a, metrics.WallTime.init(t.io));
    defer measure.deinit();
    var b = bench.Bencher.init(&measure, 2);
    var cx = try Cx.init(&shared, null, &b);
    defer cx.deinit();
    try cx.benchBatchedTask(Long.setup, Long.measured);
    const summary = cx.report().foregroundWork().?;
    try t.expect(summary.total.toMilliseconds() >= 9);
    try t.expect(summary.max.toMilliseconds() >= 4);
    // The foreground waiter can also exceed 4 ms when descheduled. Check
    // setup exclusion inside the poll and allow additional slow samples.
    try t.expect(cx.report().frame_snapshot.foreground_work.countBetween(4_000_000, std.math.maxInt(u64)) >= 2);
    try t.expect(cx.report().frame_snapshot.draw.isEmpty());
    try cx.benchTask(Long.background);
    try t.expect(b.total >= 9e6);
    try cx.benchTask(Long.timer);
    try t.expect(b.total >= 1e6);
}

/// Test renderer with an unmistakable setup frame. Every take transfers
/// owned GPU arrays, just like the platform renderer.
const Factory = struct {
    opened: usize = 0,
    closed: usize = 0,
    drained: usize = 0,
    lost: usize = 0,
    destroyed: usize = 0,
    fail: bool = false,

    const Atlas = @import("../atlas.zig").HeadlessAtlas;
    const Renderer = struct {
        factory: *Factory,
        storage: Atlas,
        pending: usize = 0,
        first: bool = true,

        pub fn spriteAtlas(self: *@This()) p.PlatformAtlas {
            return self.storage.platform();
        }
        pub fn renderScene(self: *@This(), _: *const p.Scene, _: p.DeviceSize) !void {
            self.pending += 1;
        }
        pub fn renderSceneToImage(_: *@This(), _: *const p.Scene, size: p.DeviceSize) !p.BgraImage {
            const width: u32 = @intCast(@max(1, size.width.value));
            const height: u32 = @intCast(@max(1, size.height.value));
            const bytes = try a.alloc(u8, @as(usize, width) * height * 4);
            errdefer a.free(bytes);
            @memset(bytes, 0);
            return .fromBgra(a, width, height, bytes);
        }
        pub fn takeGpuStats(self: *@This()) !p.types.GpuStats {
            if (self.factory.fail) return error.GpuWaitFailed;
            const times = try a.alloc(std.Io.Duration, self.pending);
            errdefer a.free(times);
            const vertices = try a.alloc(u64, self.pending);
            errdefer a.free(vertices);
            const fragments = try a.alloc(u64, self.pending);
            @memset(times, .fromMilliseconds(2));
            if (self.first and self.pending != 0) {
                times[0] = .fromMilliseconds(500);
                self.first = false;
            }
            @memset(vertices, 120);
            @memset(fragments, 4096);
            self.factory.drained += self.pending;
            self.pending = 0;
            return .{ .frame_times = times, .vertex_shader_invocations = vertices, .fragment_shader_invocations = fragments };
        }
        pub fn deinit(self: *@This()) void {
            self.factory.closed += 1;
            self.factory.lost += self.pending;
            self.storage.deinit();
        }
    };
    fn create(raw: *anyopaque) !?p.PlatformHeadlessRenderer {
        const owner: *Factory = @ptrCast(@alignCast(raw));
        var storage = try Atlas.init(a);
        errdefer storage.deinit();
        const renderer = try p.PlatformHeadlessRenderer.initOwned(a, Renderer{ .factory = owner, .storage = storage });
        owner.opened += 1;
        return renderer;
    }
    fn destroy(raw: *anyopaque) void {
        const owner: *Factory = @ptrCast(@alignCast(raw));
        owner.destroyed += 1;
    }
    fn platform(self: *Factory) !bench.BenchPlatform {
        return .init(a, t.io, .{ .workers = 2, .renderer_factory = .{ .context = self, .create = create, .destroy = destroy } });
    }
};

test "bench context GPU stats exclude setup and are drained before task results close each window" {
    const Fixture = struct {
        win: Win,
        pub fn deinit(self: *@This()) void {
            self.win.windowHandle().close(self.win.cx.application.runtime.appContext()) catch unreachable;
        }
        fn setup(cx: *Cx) !Win {
            try t.expectEqual(0, cx.application.runtime.windows.count());
            return cx.addEmptyWindow();
        }
        fn step(win: *Win, _: *Cx) !Task(@This()) {
            try win.update(struct {
                fn redraw(w: *Window, _: *App) void {
                    w.refresh();
                }
            }.redraw);
            return .ready(.{ .win = win.* });
        }
    };
    var factory = Factory{};
    var report = bench.BenchReport.init(a);
    defer report.deinit();
    {
        var shared = try factory.platform();
        defer shared.deinit();
        var measure = try metrics.BenchMeasurement.init(a, metrics.WallTime.init(t.io));
        defer measure.deinit();
        var b = bench.Bencher.init(&measure, 3);
        {
            var cx = try Cx.initWithPlatformAndReport(&shared, null, &b, &report);
            defer cx.deinit();
            try cx.benchBatchedTask(Fixture.setup, Fixture.step);
            try t.expectEqual(3, factory.closed);
            try t.expectEqual(0, factory.lost);
        }
        {
            var cx = try Cx.initWithPlatformAndReport(&shared, null, &b, &report);
            defer cx.deinit();
            var win = try cx.addEmptyWindow();
            var view = try win.replaceRoot(Counter.build);
            defer view.deinit();
            factory.fail = true;
            try t.expectError(error.GpuWaitFailed, cx.benchRenderer(view, Counter.step));
            factory.fail = false;
            try cx.benchRenderer(view, Counter.step);
        }
        try t.expectEqual(0, factory.destroyed);
    }
    try t.expectEqual(1, factory.destroyed);
    try t.expectEqual(4, factory.closed);
    try t.expectEqual(4, factory.opened);
    try t.expectEqual(0, factory.lost);
    const s = &report.frame_snapshot;
    try t.expectEqual(6, s.draw.len());
    try t.expectEqual(s.draw.len(), s.gpu_frame_time.len());
    try t.expect(s.gpu_frame_time.max() < 3 * std.time.ns_per_ms);
    try t.expectEqual(120, s.gpu_vertex_invocations.min);
    try t.expectEqual(4096, s.gpu_fragment_invocations.max);
    try t.expectEqual(6, s.gpu_fragment_invocations.samples);
}

const Session = struct {
    flag: bench.StopFlag = .init(false),
    mode: enum { ordinary, stopped, closes, after_poll } = .ordinary,
    turns: u64 = 0,
    drops: u64 = 0,
    presentations: usize = 0,
    const State = struct {
        owner: *Session,
        win: Win,
        initial: usize,
        pub fn deinit(self: *@This()) void {
            self.owner.drops += 1;
            const cx = self.win.cx;
            if (cx.platform.window(self.win.window.id)) |native| {
                var held = native;
                defer held.deinit();
                self.owner.presentations += held.drawCount() - self.initial;
                self.win.window.close(cx.application.runtime.appContext()) catch unreachable;
            }
        }
    };
    pub fn call(self: *Session, cx: *Cx) !bench.RendererSession(State) {
        self.flag.store(self.mode == .stopped, .release);
        self.turns = 0;
        const win = try cx.addEmptyWindow();
        var native = cx.platform.expectWindow(win.window.id);
        defer native.deinit();
        return .{ .state = .{ .win = win, .owner = self, .initial = native.drawCount() }, .window = win.window, .stopped = &self.flag };
    }
    const Stop = struct {
        flag: *bench.StopFlag,
        pub const Output = void;
        pub fn poll(self: *@This(), _: scheduler.Waker) scheduler.Poll(void) {
            self.flag.store(true, .release);
            return .{ .ready = {} };
        }
    };
    fn input(state: *State, turn: u64, w: *Window, _: *App) !void {
        const self = state.owner;
        try t.expectEqual(self.turns, turn);
        self.turns += 1;
        switch (self.mode) {
            .ordinary => {
                if (turn == 2) {
                    var native = state.win.cx.platform.expectWindow(state.win.window.id);
                    defer native.deinit();
                    native.setNextDrawOutcome(.deferred);
                    self.flag.store(true, .release);
                }
                w.refresh();
            },
            .after_poll => {
                var task = try state.win.cx.foregroundExecutor().spawn(Stop{ .flag = &self.flag });
                task.detach();
            },
            .closes => w.removeWindow(),
            .stopped => return error.InputAfterStop,
        }
    }
};

test "bench context renderer sessions stop between polls, drain a deferred final presentation and enforce timeouts" {
    var shared = try bench.BenchPlatform.init(a, t.io, .{ .workers = 2 });
    defer shared.deinit();
    var measure = try metrics.BenchMeasurement.init(a, metrics.WallTime.init(t.io));
    defer measure.deinit();
    var b = bench.Bencher.init(&measure, 2);
    var cx = try Cx.init(&shared, null, &b);
    defer cx.deinit();
    var setup: Session = .{};
    try cx.benchRendererSession(.fromSeconds(1), &setup, Session.input);
    try t.expectEqual(3, setup.turns);
    try t.expectEqual(8, setup.presentations);
    try t.expectEqual(6, cx.report().frame_snapshot.draw.len());
    setup.mode = .after_poll;
    try cx.benchRendererSession(.fromSeconds(1), &setup, Session.input);
    try t.expectEqual(1, setup.turns);
    setup.mode = .stopped;
    try cx.benchRendererSession(.fromSeconds(1), &setup, Session.input);
    try t.expectEqual(0, setup.turns);
    setup.mode = .closes;
    try t.expectError(error.WindowClosed, cx.benchRendererSession(.fromSeconds(1), &setup, Session.input));
    try t.expectError(error.RendererSessionTimeout, cx.benchRendererSession(.zero, &setup, Session.input));
    try t.expectEqual(8, setup.drops);
    try t.expect(!b.busy and !measure.running and !profiler.traceEnabled());
    try t.expectEqual(0, cx.application.runtime.windows.count());
}

test "bench context captures first draw and input for direct App windows and supports entity contexts" {
    const Direct = struct {
        fn open(cx: *App) !@import("../application.zig").AnyWindowHandle {
            return (try cx.openWindow(.{}, Counter.build)).erase();
        }
        fn step(cx: *Cx) !void {
            const handle = try cx.update(open);
            var native = cx.platform.expectWindow(handle.id);
            defer native.deinit();
            _ = native.simulateInput(.{ .modifiers_changed = .{ .capslock = .{ .on = true }, .modifiers = .controlKey() } });
        }
        fn ready() ?u32 {
            return 42;
        }
        fn create(cx: *App) !Entity(u32) {
            return cx.create(@as(u32, 1));
        }
        fn read(value: *const u32, _: *const App) u32 {
            return value.*;
        }
        fn three(_: *app.Context(u32)) u32 {
            return 3;
        }
        fn action(_: *Cx) void {
            const start = std.Io.Timestamp.now(t.io, .awake);
            profiler.journal.recordAction(.{ .name = "sample", .start = start, .end = .now(t.io, .awake) });
        }
    };
    var shared = try bench.BenchPlatform.init(a, t.io, .{ .workers = 2 });
    defer shared.deinit();
    var measure = try metrics.BenchMeasurement.init(a, metrics.WallTime.init(t.io));
    defer measure.deinit();
    var b = bench.Bencher.init(&measure, 2);
    var cx = try Cx.init(&shared, null, &b);
    defer cx.deinit();
    var journal = cx.journal.collector();
    defer journal.deinit();
    try cx.benchIter(Direct.step);
    try t.expectEqual(2, cx.report().frame_snapshot.draw.len());
    // The profiler also publishes views that cross VIEW_TIMING_FLOOR.
    // Count those independently so a slow render cannot mask a lost input.
    var batch = try journal.collectUnseen(a);
    defer batch.deinit(a);
    try t.expectEqual(0, batch.lost);
    var inputs: u64 = 0;
    var views: u64 = 0;
    for (batch.entries) |entry| {
        if (entry != .event) continue;
        switch (entry.event) {
            .input => inputs += 1,
            .view => views += 1,
            else => {},
        }
    }
    try t.expectEqual(2, inputs);
    try t.expectEqual(inputs + views, cx.report().foregroundWork().?.count);
    try cx.benchIter(Direct.action);
    try t.expectEqual(inputs + views + 2, cx.report().foregroundWork().?.count);
    try t.expectEqual(42, try cx.runUntil(Direct.ready));
    var win = try cx.addEmptyWindow();
    var handle = try win.updateForEntityCreation(Direct.create);
    defer handle.deinit();
    try handle.write(&win, 2);
    try t.expectEqual(2, try handle.readWith(&win, Direct.read));
    try handle.write(&cx, 3);
    try t.expectEqual(3, try handle.readWith(&cx, Direct.read));
    var second = try win.new(u32, Direct.three);
    defer second.deinit();
    try t.expectEqual(3, try second.readWith(&win, Direct.read));
}

test "bench context foreground allocation primary excludes startup and reporting" {
    const Workload = struct {
        fn run(cx: *Cx) !void {
            const bytes = try cx.shared.allocator().alloc(u8, 256);
            defer cx.shared.allocator().free(bytes);
            @memset(bytes, 31);
            std.mem.doNotOptimizeAway(bytes);
        }
    };
    var counted = metrics.CountingAllocator.init(a);
    defer counted.deinit();
    var shared = try bench.BenchPlatform.init(counted.allocator(), t.io, .{ .workers = 2 });
    defer shared.deinit();
    var measure = try metrics.BenchMeasurement.fromValue(a, t.io, "foreground-allocations");
    defer measure.deinit();
    var b = bench.Bencher.init(&measure, 8);
    var cx = try Cx.init(&shared, null, &b);
    defer cx.deinit();
    try cx.benchIter(Workload.run);
    try t.expectEqual(1, b.perIteration().?);
    try t.expectEqualSlices(f64, &.{1}, cx.report().metrics().values("allocations").?);
    try t.expectEqualSlices(f64, &.{256}, cx.report().metrics().values("allocated bytes").?);
}

test "bench context startup failure releases dispatcher for next app" {
    var shared = try bench.BenchPlatform.init(a, t.io, .{ .workers = 2 });
    defer shared.deinit();
    var measure = try metrics.BenchMeasurement.init(a, metrics.WallTime.init(t.io));
    defer measure.deinit();
    var b = bench.Bencher.init(&measure, 1);
    var fail_at: usize = 0;
    while (true) : (fail_at += 1) {
        var fail = t.FailingAllocator.init(a, .{ .fail_index = fail_at });
        var candidate = try bench.BenchPlatform.init(fail.allocator(), t.io, .{});
        defer candidate.deinit();
        var fixture = Cx.init(&candidate, "failure", &b) catch |err| {
            try t.expectEqual(error.OutOfMemory, err);
            try t.expectEqual(fail.allocated_bytes, fail.freed_bytes);
            continue;
        };
        fail.fail_index = std.math.maxInt(usize);
        try fixture.teardown();
        try t.expectEqual(fail.allocated_bytes, fail.freed_bytes);
        if (!fail.has_induced_failure) break;
    }
    try t.expect(fail_at > 0);
    std.debug.print("recovered from {d} startup allocation failures\n", .{fail_at});
    var cx = try Cx.init(&shared, null, &b);
    defer cx.deinit();
    try cx.runUntilIdle();
}

test "bench context native text backend shapes and rasterizes glyphs in a real window" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const d = @import("../div.zig");
    const Label = struct {
        fn build(_: *Window, cx: *App) !Entity(@This()) {
            return cx.create(@This(){});
        }
        pub fn render(_: *@This(), _: *Window, ctx: *app.Context(@This())) !d.Div(Window) {
            return (try d.div(Window, ctx.app.allocator)).w(px(160)).h(px(60)).child("Hello, Zig");
        }
        fn refresh(win: *Win) !void {
            try win.update(struct {
                fn draw(window: *Window, _: *App) void {
                    window.refresh();
                }
            }.draw);
        }
        fn glyphs(w: *Window, _: *App) usize {
            return w.scene().monochrome_sprites.items.len;
        }
    };
    var text = @import("../apple_text.zig").AppleTextSystem.init(a, t.io);
    defer text.deinit();
    var shared = try bench.BenchPlatform.init(a, t.io, .{ .workers = 2, .text_system = text.platform() });
    defer shared.deinit();
    var measure = try metrics.BenchMeasurement.init(a, metrics.WallTime.init(t.io));
    defer measure.deinit();
    var b = bench.Bencher.init(&measure, 3);
    var cx = try Cx.init(&shared, null, &b);
    defer cx.deinit();
    var win = try cx.addWindow(Label.build);
    try win.benchWindow(Label.refresh);
    try t.expectEqual(3, cx.report().frame_snapshot.draw.len());
    try t.expect(try win.update(Label.glyphs) >= 8);
}

test "bench context Metal headless submission, readback and measured frames" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const d = @import("../div.zig");
    const Tile = struct {
        fn build(_: *Window, cx: *App) !Entity(@This()) {
            return cx.create(@This(){});
        }
        pub fn render(_: *@This(), _: *Window, ctx: *app.Context(@This())) !d.Div(Window) {
            return (try d.div(Window, ctx.app.allocator)).w(px(32)).h(px(32)).bg(@import("../color.zig").red());
        }
        fn step(_: *@This(), _: *Window, ctx: *app.Context(@This())) void {
            ctx.notify();
        }
        fn read(window: *Window, _: *App) !void {
            var bytes = try window.host.?.native.renderToImage(window.scene());
            defer bytes.deinit();
            try t.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, bytes.data[0..4]);
        }
    };
    var factory = try bench.metalRendererFactory(a);
    var shared = bench.BenchPlatform.init(a, t.io, .{ .workers = 2, .renderer_factory = factory }) catch |err| {
        factory.deinit();
        return err;
    };
    defer shared.deinit();
    var measure = try metrics.BenchMeasurement.init(a, metrics.WallTime.init(t.io));
    defer measure.deinit();
    var b = bench.Bencher.init(&measure, 3);
    var cx = try Cx.init(&shared, "Metal", &b);
    defer cx.deinit();
    var win = cx.addEmptyWindow() catch |err| {
        if (err == error.NoMetalDevice) {
            std.debug.print("No Metal device available for headless test.\n", .{});
            return error.SkipZigTest;
        }
        return err;
    };
    try win.simulateResize(.init(px(64), px(64)));
    var view = try win.replaceRoot(Tile.build);
    defer view.deinit();
    try win.runUntilIdle();
    try cx.benchRenderer(view, Tile.step);
    try win.update(Tile.read);
    const times = cx.report().frame_snapshot.gpu_frame_time;
    try t.expectEqual(3, cx.report().frame_snapshot.draw.len());
    // Command buffers can succeed on devices that omit GPU timestamps.
    try t.expect(times.len() == 3 or times.isEmpty());
    std.debug.print("Metal frames submitted 3, hardware timestamps {d}\n", .{times.len()});
}

test "bench context foreground task returns owned entities, settles cascades and recovers from failure and cancellation" {
    const Fixture = struct {
        owner: std.Thread.Id,
        made: usize = 0,
        dropped: usize = 0,
        released: usize = 0,

        const Outer = @This();
        const Inner = struct {
            state: *Outer,
            pub fn deinit(self: *@This()) void {
                self.state.released += 1;
            }
        };
        const Parent = struct {
            child: Entity(Inner),
            pub fn deinit(self: *@This()) void {
                self.child.deinit();
            }
        };
        const Job = struct {
            state: *Outer,
            input: *const Entity(Parent),
            pub const Output = struct {
                owner: *Outer,
                handle: Entity(Parent),
                pub fn deinit(self: *@This()) void {
                    std.debug.assert(self.owner.owner == std.Thread.getCurrentId());
                    self.owner.dropped += 1;
                    self.handle.deinit();
                }
            };
            pub fn poll(self: *@This(), _: scheduler.Waker) scheduler.Poll(Output) {
                if (self.state.owner != std.Thread.getCurrentId()) return .{ .failed = error.WrongThread };
                return .{ .ready = .{ .owner = self.state, .handle = self.input.clone() catch |err| return .{ .failed = err } } };
            }
        };
        const Build = struct {
            owner: *Outer,
            pub fn call(job: *const @This(), ctx: *app.Context(Parent)) !Parent {
                return .{ .child = try ctx.app.create(Inner{ .state = job.owner }) };
            }
        };
        pub fn call(self: *Outer, cx: *Cx) !Entity(Parent) {
            try t.expectEqual(self.made, self.dropped);
            try t.expectEqual(self.made, self.released);
            self.made += 1;
            return cx.new(Parent, &Build{ .owner = self });
        }
        fn task(input: *Entity(Parent), cx: *Cx) !Task(Job.Output) {
            const state = input.read(cx.application.runtime.appContext()).child.read(cx.application.runtime.appContext()).state;
            return cx.foregroundExecutor().spawn(Job{ .state = state, .input = input });
        }
        const Failed = struct {
            pub const Output = void;
            pub fn poll(_: *@This(), _: scheduler.Waker) scheduler.Poll(void) {
                return .{ .failed = error.FailedPoll };
            }
        };
        fn failed(cx: *Cx) !Task(void) {
            return cx.foregroundExecutor().spawn(Failed{});
        }
        fn cancelled(cx: *Cx) !Task(void) {
            var task_handle = try failed(cx);
            task_handle.cancel();
            return task_handle;
        }
    };
    var shared = try bench.BenchPlatform.init(a, t.io, .{ .workers = 2 });
    defer shared.deinit();
    var measure = try metrics.BenchMeasurement.init(a, metrics.WallTime.init(t.io));
    defer measure.deinit();
    var b = bench.Bencher.init(&measure, 12);
    var cx = try Cx.init(&shared, null, &b);
    defer cx.deinit();
    var setup = Fixture{ .owner = std.Thread.getCurrentId() };
    try t.expectError(error.FailedPoll, cx.benchTask(Fixture.failed));
    try t.expectError(error.TaskCancelled, cx.benchTask(Fixture.cancelled));
    try t.expect(!profiler.traceEnabled() and !measure.running and !b.busy);
    try cx.benchBatchedTask(&setup, Fixture.task);
    try cx.settle();
    try t.expectEqual(12, setup.dropped);
    try t.expectEqual(12, setup.released);
}
