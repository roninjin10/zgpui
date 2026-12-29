const std = @import("std");
const api = @import("../testing.zig");
const scheduler = @import("../scheduler.zig");
const executor = @import("../executor.zig");
const App = @import("../app.zig").App;
const t = std.testing;
const a = t.allocator;
const eq = t.expectEqual;
const expect = t.expect;

test "simulation.contract entity waits subscribe before first poll and unsubscribe on completion" {
    var runtime = try api.newRuntime(a, t.io, 1);
    defer runtime.deinit();
    var app = try App.init(a, t.io);
    defer app.deinit();
    var item = try app.create(@as(u32, 0));
    defer item.deinit();
    const ext = api.TestEntityExt(u32).init(&item, &app, runtime.scheduler());
    var wait = try ext.nextNotification(.zero);
    defer wait.deinit();
    const Pred = struct {
        fn matches(value: *const u32, _: *const App) bool {
            return value.* == 2;
        }
    };
    var condition = try ext.condition(u32, Pred.matches);
    defer condition.deinit();
    try expect(condition.poll(.noop) == .pending);
    try item.write(&app, 1);
    try expect(wait.poll(.noop) == .ready);
    try expect(condition.poll(.noop) == .pending);
    var event = try ext.nextEvent(u32);
    defer event.deinit();
    try item.write(&app, 2);
    try app.emit(item.entityId(), @as(u32, 2));
    try app.emit(item.entityId(), @as(u32, 3));
    try app.flush();
    try eq(2, event.poll(.noop).ready);
    try expect(condition.poll(.noop) == .ready);
}

test "simulation.contract seed ordering" {
    const Case = struct {
        fn run(n: u64, extra: []const u64, seed: ?u64, wanted: []const u64) !void {
            var seeds = try api.Seeds.init(n, extra, .{ .seed = seed });
            try eq(wanted.len > 1, seeds.is_multiple_runs);
            for (wanted) |value| try eq(value, seeds.next().?);
            try expect(seeds.next() == null);
        }
    };
    try Case.run(1, &.{}, null, &.{0});
    try Case.run(3, &.{}, null, &.{ 0, 1, 2 });
    try Case.run(1, &.{ 10, 20 }, null, &.{ 10, 20 });
    try Case.run(2, &.{10}, null, &.{ 0, 1, 10 });
    try Case.run(1, &.{10}, 7, &.{7});
    try Case.run(2, &.{10}, 7, &.{ 7, 8 });
    try Case.run(0, &.{3}, null, &.{3});
    try Case.run(1, &.{}, std.math.maxInt(u64), &.{std.math.maxInt(u64)});
    try t.expectError(error.SeedOverflow, api.Seeds.init(2, &.{}, .{ .seed = std.math.maxInt(u64) }));
    try t.expectError(error.InvalidSeed, api.Environment.parse("_1", null));
    try t.expectError(error.InvalidIterations, api.Environment.parse("1", ""));
    var fixed = try api.Seeds.init(1, &.{8}, try .parse("45", "3"));
    for ([_]u64{ 45, 46, 47 }) |value| try eq(value, fixed.next().?);
    try expect(fixed.next() == null);
}

test "simulation.contract foreground block allows own session and checks deadline after draining" {
    var runtime = try api.newRuntime(a, t.io, 41);
    defer runtime.deinit();
    const ts = runtime.scheduler();
    const fg = executor.ForegroundExecutor.fromLocal(ts.foreground());
    defer fg.deinit();
    const bg = fg.backgroundExecutor();
    defer bg.deinit();
    const background = api.TestBackgroundExecutorExt.init(bg);
    const foreground = api.TestForegroundExecutorExt.init(fg);
    background.setNumCpus(9);
    try eq(9, bg.numCpus());
    background.setBlockOnTicks(.{ .min = 5, .max = 10 });
    background.allowParking();
    background.forbidParking();
    background.allowBlockingThreads();
    background.forbidBlockingThreads();
    var generator = scheduler.SeededRng.init(41);
    try eq(generator.random(u64), background.rng().random(u64));
    var delay = background.simulateRandomDelay();
    try expect(delay.remaining <= 19);
    try foreground.blockTest(&delay);

    const Flag = struct {
        const Parent = @This();
        ready: bool = false,
        pub fn call(self: *@This()) bool {
            return self.ready;
        }
        const Work = struct {
            target: *Parent,
            pub const Output = void;
            pub fn poll(self: *@This(), _: scheduler.Waker) scheduler.Poll(void) {
                self.target.ready = true;
                return .{ .ready = {} };
            }
        };
    };
    var flag: Flag = .{};
    var wait = api.waitFor(ts, .fromMilliseconds(5), &flag);
    defer wait.deinit();
    try expect(wait.poll(.noop) == .pending);
    try background.advanceClock(.fromMilliseconds(5));
    var task = try fg.spawn(Flag.Work{ .target = &flag });
    task.detach();
    try expect(wait.poll(.noop) == .ready and flag.ready);
    flag.ready = false;
    var own = try fg.spawn(Flag.Work{ .target = &flag });
    defer own.deinit();
    try foreground.blockTest(&own);
    try expect(flag.ready);
    flag.ready = false;
    const start = bg.now();
    var timeout = api.waitFor(ts, .fromMilliseconds(13), &flag);
    defer timeout.deinit();
    try t.expectError(error.Timeout, foreground.blockTest(&timeout));
    try eq(13, start.durationTo(bg.now()).toMilliseconds());
    const Exact = struct {
        clock: *scheduler.TestClock,
        begin: scheduler.Instant,
        pub fn call(self: *@This()) bool {
            return self.begin.durationTo(self.clock.now()).nanoseconds == 13 * std.time.ns_per_ms;
        }
    };
    var exact = Exact{ .clock = ts.clock(), .begin = bg.now() };
    var success = api.waitFor(ts, .fromMilliseconds(13), &exact);
    defer success.deinit();
    try foreground.blockTest(&success);
    try eq(13, exact.begin.durationTo(bg.now()).toMilliseconds());
    try background.runUntilParked();
    try expect(!try background.tick());
}

test "simulation.contract unconsumed entities signal release, stream fuses and owned values clone" {
    var runtime = try api.newRuntime(a, t.io, 41);
    defer runtime.deinit();
    var app = try App.init(a, t.io);
    defer app.deinit();
    var item = try app.create(@as(u32, 0));
    var stream = try api.observe(&item, &app);
    defer stream.deinit();
    var wait = try api.nextNotification(&item, .zero, &app, runtime.scheduler());
    defer wait.deinit();
    var event = try api.nextEvent(&item, u64, &app);
    defer event.deinit();
    var condition = try api.condition(&item, u64, &app, struct {
        fn testValue(_: *const u32, _: *const App) bool {
            return false;
        }
    }.testValue);
    defer condition.deinit();
    try expect(wait.poll(.noop) == .pending);
    try expect(event.poll(.noop) == .pending);
    try expect(condition.poll(.noop) == .pending);
    item.deinit();
    try app.flush();
    try eq(error.EntityReleased, wait.poll(.noop).failed);
    try eq(error.EntityReleased, event.poll(.noop).failed);
    try eq(error.EntityReleased, condition.poll(.noop).failed);
    try expect(stream.isTerminated() and stream.pollNext(.noop).ready == null);
    try expect(stream.pollNext(.noop).ready == null);

    const SharedString = @import("../shared_string.zig").SharedString;
    var source = try app.create(@as(u32, 0));
    defer source.deinit();
    var messages = try api.nextEvent(&source, SharedString, &app);
    defer messages.deinit();
    const text = "message long enough to require owned external storage";
    try app.emit(source.entityId(), try SharedString.init(a, text));
    try app.flush();
    var message = messages.poll(.noop).ready;
    defer message.deinit();
    try t.expectEqualStrings(text, message.asStr());
}

const Parked = struct {
    pub const Output = void;
    executor: executor.ForegroundExecutor,
    resources: *usize,
    waiter: ?scheduler.Waker = null,
    pub fn poll(self: *Parked, w: scheduler.Waker) scheduler.Poll(void) {
        if (self.waiter) |prev| prev.deinit();
        self.waiter = w.clone();
        return .pending;
    }
    pub fn deinit(self: *Parked) void {
        if (self.waiter) |prev| prev.deinit();
        self.resources.* -= 1;
        self.executor.deinit();
    }
};
const Failure = struct {
    resources: usize = 0,
    history: [8]u64 = undefined,
    used: usize = 0,
    recover: bool = false,
    var failures: usize = 0;
    fn onFail() void {
        failures += 1;
    }
    pub fn call(self: *Failure, runtime: *api.TestRuntime, seed: u64) !void {
        try eq(0, self.resources);
        self.history[self.used] = seed;
        self.used += 1;
        if (self.recover and self.used % 2 == 0) return;
        return self.park(runtime);
    }
    fn park(self: *Failure, runtime: *api.TestRuntime) !void {
        const ts = runtime.scheduler();
        const fg = executor.ForegroundExecutor.fromLocal(ts.foreground());
        var task = fg.spawn(Parked{ .executor = fg, .resources = &self.resources }) catch |err| {
            fg.deinit();
            return err;
        };
        self.resources += 1;
        task.detach();
        try ts.run();
        try eq(1, self.resources);
        return error.IntentionalFailure;
    }
};

test "simulation.contract retries repeat seed and failing tests reclaim parked ownership" {
    Failure.failures = 0;
    var fixture = Failure{};
    const options = api.Options{ .iterations = 2, .max_retries = 1, .environment = .{ .seed = 15 }, .on_fail = Failure.onFail, .log_seeds = false };
    try t.expectError(error.IntentionalFailure, api.runTest(a, t.io, options, &fixture));
    try eq(1, Failure.failures);
    try t.expectEqualSlices(u64, &.{ 15, 15 }, fixture.history[0..fixture.used]);
    try eq(0, fixture.resources);
    fixture.used = 0;
    fixture.recover = true;
    try api.runTest(a, t.io, options, &fixture);
    try t.expectEqualSlices(u64, &.{ 15, 15, 16, 16 }, fixture.history[0..fixture.used]);
    try eq(1, Failure.failures);
    const Once = struct {
        fixture: *Failure,
        pub fn call(self: *@This(), runtime: *api.TestRuntime) !void {
            try self.fixture.park(runtime);
        }
        pub fn value(runtime: *api.TestRuntime) !u64 {
            return runtime.scheduler().seed;
        }
    };
    var once = Once{ .fixture = &fixture };
    try t.expectError(error.IntentionalFailure, api.runTestOnce(a, t.io, 2, &once));
    try eq(0, fixture.resources);
    try eq(9, try api.runTestOnce(a, t.io, 9, Once.value));
}

test "simulation.contract fixed seeds do not advance the RNG and environment controls generation" {
    var rng = scheduler.SeededRng.init(123);
    var reference = scheduler.SeededRng.init(123);
    const fixed = api.SeedStrategy{ .fixed = 22 };
    try eq(22, fixed.draw(&rng));
    try eq(reference.random(u64), (api.SeedStrategy{}).draw(&rng));
    const selected = try api.seedStrategy();
    try eq(try api.envSeed(), selected.fixed);
    const Config = struct { rng_seed: u64 = 99, limit: usize = 5 };
    const result = try api.applySeedToProptestConfig(Config{});
    try eq(try api.defaultSeed(), result.rng_seed);
    try eq(5, result.limit);
    var seeds = try api.calculateSeeds(1, &.{});
    const env = try api.Environment.read();
    if ((env.iterations orelse 1) > 0) try eq(try api.defaultSeed(), seeds.next().?);
}
