//! Tests for the Zig rewrite under Apache-2.0 of crates/gpui/src/test.rs,
//! app/test_context.rs, executor.rs and randomized_element_tree.rs at
//! zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const api = @import("../property_test.zig");
const ctx = @import("../test_context.zig");
const app = @import("../app.zig");
const App = app.App;
const entity = @import("../entity.zig");
const Test = api.TestAppContext;
const Visual = api.VisualTestContext;
const s = @import("../scheduler.zig");
const Rng = s.SeededRng;
const Bg = @import("../executor.zig").BackgroundExecutor;
const eq = t.expectEqual;
const expect = t.expect;

fn options(cases: u32) api.Config {
    return .{ .cases = cases, .environment = .{}, .failure_persistence = null, .log_failures = false };
}

const Shutdown = struct {
    started: usize = 0,
    completed: usize = 0,
    const Work = struct {
        pub const Output = void;
        state: *Shutdown,
        pub fn poll(self: *@This(), _: s.Waker) s.Poll(void) {
            self.state.completed += 1;
            return .{ .ready = {} };
        }
    };
    pub fn call(self: *Shutdown, _: *App) Work {
        self.started += 1;
        return .{ .state = self };
    }
};

test "property port nested synchronous App updates, seeded rngs and per-attempt shutdown" {
    const Case = struct {
        shutdown: Shutdown = .{},
        attempts: usize = 0,
        history: [8]u64 = undefined,
        var failures: usize = 0;
        fn failed() void {
            failures += 1;
        }
        pub fn call(self: *@This(), left: *App, rng: Rng, cx: *const Test, right: *App, another: *Rng) !void {
            try eq(self.attempts * 3, self.shutdown.completed);
            try expect(left != right);
            try expect(!left.hasGlobal(u32) and !right.hasGlobal(u32));
            try left.setGlobal(@as(u32, 42));
            try expect(!right.hasGlobal(u32) and !try cx.hasGlobal(u32));
            try t.expectEqualStrings("collaboration", cx.testFunctionName().?);
            for ([_]*App{ left, right }) |target| {
                var sub = try ctx.listen(target, .quit, &self.shutdown);
                sub.detach();
            }
            var sub = try cx.onAppQuit(&self.shutdown);
            sub.detach();
            const seed = cx.scheduler().seed;
            self.history[self.attempts] = seed;
            self.attempts += 1;
            var local = rng;
            var expected = Rng.init(seed);
            for (0..3) |_| {
                const sample = expected.random(u64);
                try eq(sample, local.random(u64));
                try eq(sample, another.random(u64));
            }
            if (self.attempts % 2 == 1 or seed == 50) return error.Retry;
        }
    };
    Case.failures = 0;
    var state: Case = .{};
    try t.expectError(error.Retry, api.gpuiTest(a, t.io, "collaboration", .{
        .iterations = 2,
        .explicit_seeds = &.{ 9, 50 },
        .max_retries = 1,
        .on_fail = Case.failed,
        .environment = .{},
        .log_seeds = false,
    }, &state));
    try t.expectEqualSlices(u64, &.{ 0, 0, 1, 1, 9, 9, 50, 50 }, &state.history);
    try eq(24, state.shutdown.started);
    try eq(24, state.shutdown.completed);
    try eq(1, Case.failures);
}

const Parked = struct {
    pub const Output = void;
    handle: entity.Entity(u32),
    timer: s.Timer,
    dropped: *usize,
    pub fn poll(self: *Parked, w: s.Waker) s.Poll(void) {
        return self.timer.poll(w);
    }
    pub fn deinit(self: *Parked) void {
        self.timer.deinit();
        self.handle.deinit();
        self.dropped.* += 1;
    }
    fn spawn(cx: *const Test, bg: Bg, dropped: *usize) !void {
        var handle = try cx.create(@as(u32, 42));
        errdefer handle.deinit();
        var timer = try bg.timer(.fromSeconds(60));
        errdefer timer.deinit();
        var task = try bg.spawn(Parked{ .handle = handle, .timer = timer, .dropped = dropped });
        task.detach();
    }
};

test "property port pending entities in two sessions cancel before leak checks on success, rejection and failure" {
    const Case = struct {
        dropped: usize = 0,
        attempts: usize = 0,
        shutdown: Shutdown = .{},
        pub fn call(self: *@This(), left: *Test, bg: Bg, right: *const Test) !void {
            try eq(self.attempts * 2, self.dropped);
            try eq(self.attempts, self.shutdown.completed);
            try expect(left.scheduler() == right.scheduler());
            try expect(left.scheduler() == bg.scheduler().asTest().?);
            try expect(left.foregroundExecutor().inner.sessionId() != right.foregroundExecutor().inner.sessionId());
            var sub = try left.onAppQuit(&self.shutdown);
            sub.detach();
            try Parked.spawn(left, bg, &self.dropped);
            try Parked.spawn(right, bg, &self.dropped);
            try left.runUntilParked();
            try eq(self.attempts * 2, self.dropped);
            self.attempts += 1;
            if (self.attempts == 1) return error.RejectCase;
            if (self.attempts == 3) return error.IntentionalFailure;
        }
    };
    var state: Case = .{};
    var report: api.Report = .{};
    var config = options(3);
    config.report = &report;
    try t.expectError(error.IntentionalFailure, api.propertyTest(a, t.io, "pending", config, .{}, &state));
    try eq(6, state.dropped);
    try eq(3, state.shutdown.completed);
    try eq(1, report.successes);
    try eq(1, report.global_rejects);
    try eq(0, report.shrink_attempts);
}

test "property port future callbacks pump the shared scheduler with and without app arguments" {
    const Case = struct {
        dropped: usize = 0,
        calls: usize = 0,
        fn timed(bg: Bg) !s.Timer {
            try expect(bg.isTest());
            return bg.timer(.fromMilliseconds(8));
        }
        pub fn call(self: *@This(), cx: *Test, value: u8, bg: *const Bg) !s.Timer {
            try eq(self.calls, self.dropped);
            try expect(value < 5);
            try Parked.spawn(cx, bg.*, &self.dropped);
            self.calls += 1;
            return timed(bg.*);
        }
    };
    var state = Case{};
    try api.gpuiTest(a, t.io, "async", .{ .environment = .{} }, Case.timed);
    try api.propertyTest(a, t.io, "async property", options(3), .{api.range(u8, 0, 5)}, &state);
    try eq(3, state.dropped);
}

test "property port generated interactions and observations use the actual visual and entity contexts" {
    const Case = struct {
        fn notify(value: *u16, cx: *app.Context(u16)) void {
            value.* += 1;
            cx.notify();
        }
        fn check(target: api.Index, cx: *Test, heights: []const u16, visual: *Visual) !void {
            try expect(cx.scheduler() == visual.cx.scheduler());
            try expect(heights.len > 0 and heights.len < 20);
            const index = target.index(heights.len);
            try expect(heights[index] < 50);
            var item = try cx.create(heights[index]);
            defer item.deinit();
            var notifications = try api.observe(&item, cx);
            defer notifications.deinit();
            try expect(notifications.pollNext(.noop) == .pending);
            try item.update(cx, notify);
            try expect(notifications.pollNext(.noop).ready != null);
            try t.expectError(error.WrongContext, api.observe(&item, &visual.cx));
            try visual.simulateKeystrokes("cmd-k left");
            try visual.simulateClick(.{}, .{});
            try visual.runUntilParkedWithFrame();
            var window = try visual.platformWindow();
            defer window.deinit();
            try window.check();
        }
    };
    try api.propertyTest(a, t.io, "input", options(4), .{ .auto, api.vector(api.range(u16, 0, 50), 1, 20) }, Case.check);
}

test "property port SEED pins scheduling and input generation but ITERATIONS leaves property counts alone" {
    const Samples = struct {
        seeds: [8]u64 = undefined,
        values: [8]u64 = undefined,
        len: usize = 0,
        pub fn call(self: *@This(), value: u64, cx: *const Test) !void {
            self.seeds[self.len] = cx.scheduler().seed;
            self.values[self.len] = value;
            self.len += 1;
        }
    };
    for ([_]?u64{ null, 0, std.math.maxInt(u64) }) |seed| {
        var config = options(8);
        config.rng_seed = 111;
        config.environment = .{ .seed = seed, .iterations = 1 };
        var first = Samples{};
        var second = Samples{};
        try api.propertyTest(a, t.io, "repeat", config, .{}, &first);
        try api.propertyTest(a, t.io, "repeat", config, .{}, &second);
        try eq(8, first.len);
        try t.expectEqualDeep(first, second);
        var rng = Rng.init(seed orelse 0);
        for (first.seeds, first.values) |scheduler_seed, value| {
            try eq(seed orelse rng.random(u64), scheduler_seed);
            var generated = Rng.init(rng.random(u64));
            try eq(generated.random(u64), value);
        }
        try expect(first.values[0] != first.values[1]);
    }
}

fn describeShrink(report: *const api.Report) void {
    std.debug.print("counterexample {any}, reason {any}, attempts {d}, accepted {d}, exhausted {}\n", .{
        report.replay, report.reason, report.shrink_attempts, report.accepted_shrinks, report.budget_exhausted,
    });
}

test "property port shrink deletes edits, retains the scheduler seed and ignores irrelevant failures" {
    const Case = struct {
        seed: ?u64 = null,
        calls: usize = 0,
        pub fn call(self: *@This(), edits: []const u8, cx: *Test, size: usize) !void {
            if (self.seed) |seed| try eq(seed, cx.scheduler().seed);
            self.seed = cx.scheduler().seed;
            try expect(!try cx.hasGlobal(u8));
            try cx.setGlobal(@as(u8, 1));
            self.calls += 1;
            try api.assume(edits.len > 1);
            if (size < 5) return error.Other;
            if (edits.len >= 3) return error.Diverged;
        }
    };
    var state: Case = .{};
    var report: api.Report = .{};
    var config = options(1);
    config.max_shrink_iters = 300;
    errdefer describeShrink(&report);
    config.report = &report;
    try t.expectError(error.Diverged, api.propertyTest(a, t.io, "shrink", config, .{
        api.vector(api.range(u8, 1, 21), 1, 17), api.range(usize, 1, 33),
    }, &state));
    try eq(report.shrink_attempts + 1, state.calls);
    try eq(report.replay.?.scheduler_seed, state.seed.?);
    try t.expectEqualStrings(".{ { 1, 1, 1 }, 5 }", report.minimalInput());
    try expect(!report.budget_exhausted);
}

test "property port regression persistence precedes fresh cases, deduplicates, and replays across SEED changes" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = api.RegressionFile{ .directory = tmp.dir, .path = "regressions.txt" };
    const name = "named test with spaces";
    const Probe = struct {
        first: ?u64 = null,
        scheduler: ?u64 = null,
        len: usize = 0,
        fail: bool = true,
        pub fn call(self: *@This(), cx: *Test, x: u64) !void {
            if (self.len == 0) {
                self.first = x;
                self.scheduler = cx.scheduler().seed;
            }
            self.len += 1;
            if (self.fail) return error.Stored;
        }
    };
    var report: api.Report = .{};
    var config = options(1);
    config.report = &report;
    config.failure_persistence = file;
    config.max_shrink_iters = 0;
    var original = Probe{};
    try t.expectError(error.Stored, api.propertyTest(a, t.io, name, config, .{}, &original));
    const token = report.replay.?;
    try expect(report.persistence_error == null);
    try eq(0, report.shrink_attempts);
    try eq(1, original.len);
    try file.save(a, t.io, name, token);
    try file.save(a, t.io, "unrelated", .{ .scheduler_seed = 1, .input_seed = 9 });
    const stored = try file.load(a, t.io, name);
    defer a.free(stored);
    try eq(1, stored.len);
    try eq(token, stored[0]);
    var buf: [64]u8 = undefined;
    try eq(token, try api.Replay.parse(try std.fmt.bufPrint(&buf, "{f}", .{token})));
    config.environment = .{ .seed = 789 };
    var fixed = Probe{ .fail = false };
    try api.propertyTest(a, t.io, name, config, .{}, &fixed);
    try eq(2, fixed.len);
    try eq(original.first, fixed.first);
    try eq(original.scheduler, fixed.scheduler);
    try eq(1, report.regressions);
    try eq(1, report.successes);
    config.replay = token;
    var direct = Probe{};
    try t.expectError(error.Stored, api.propertyTest(a, t.io, name, config, .{}, &direct));
    try t.expectEqualDeep(original, direct);
    for ([_][]const u8{ "", "v0-0-1", "v1-2", "v1-1--1", "v1-1-2-3", "v1-2-18446744073709551616" }) |bad| {
        try t.expectError(error.InvalidReplay, api.Replay.parse(bad));
    }
    try tmp.dir.writeFile(t.io, .{ .sub_path = file.path, .data = "# old\r\n\r\nv1-5-8 named test with spaces" });
    try file.save(a, t.io, name, token);
    const updated = try file.load(a, t.io, name);
    defer a.free(updated);
    try eq(2, updated.len);
    try eq(5, updated[0].scheduler_seed);
    try eq(token, updated[1]);
    try t.expectError(error.InvalidTestName, file.save(a, t.io, "bad\nname", token));
    try tmp.dir.writeFile(t.io, .{ .sub_path = file.path, .data = "v2-1-2 named test with spaces\n" });
    try t.expectError(error.InvalidReplay, file.load(a, t.io, name));
}

test "property port reject limits, bounded shrink and deterministic error propagation" {
    const Cases = struct {
        fn reject(_: u8) !void {
            return error.RejectCase;
        }
        fn invalid(_: u8) bool {
            return false;
        }
        fn oom(_: u8) !void {
            return error.OutOfMemory;
        }
        fn fail(_: u8) !void {
            return error.Bounded;
        }
    };
    var report: api.Report = .{};
    var config = options(2);
    config.report = &report;
    config.max_global_rejects = 2;
    config.max_local_rejects = 3;
    try t.expectError(error.TooManyGlobalRejects, api.propertyTest(a, t.io, "global rejects", config, .{}, Cases.reject));
    try eq(2, report.global_rejects);
    try t.expectError(error.TooManyLocalRejects, api.propertyTest(a, t.io, "local rejects", config, .{api.filter(api.arbitrary(u8), Cases.invalid)}, Cases.reject));
    try eq(3, report.local_rejects);
    try t.expectError(error.OutOfMemory, api.propertyTest(a, t.io, "oom", config, .{}, Cases.oom));
    try expect(report.replay == null);
    config.max_shrink_iters = 1;
    try t.expectError(error.Bounded, api.propertyTest(a, t.io, "bounded", config, .{}, Cases.fail));
    try eq(1, report.shrink_attempts);
    try expect(report.budget_exhausted);
    config.replay = report.replay;
    try t.expectError(error.ReplayRejected, api.propertyTest(a, t.io, "reject replay", config, .{}, Cases.reject));
    config.replay = null;
    config.cases = 0;
    try api.propertyTest(a, t.io, "zero", config, .{}, Cases.fail);
    try eq(0, report.successes);
    config.max_shrink_time = .fromMilliseconds(-1);
    try t.expectError(error.InvalidPropertySetting, config.resolve());
}

test "property port arbitrary data, custom strategy, selectors and nested collection limits" {
    const Command = union(enum) { reset, scroll: i16, edit: ?[2]u4 };
    const Data = struct { flags: [3]bool, command: Command, ranges: []const u8 };
    const Domain = struct {
        const Self = @This();
        value: u8,
        pub fn arbitrary() @This().Custom {
            return .{};
        }
        const Custom = struct {
            pub const Value = Self;
            pub fn generate(_: @This(), g: *api.Generator) !Self {
                return .{ .value = try g.draw(api.range(u8, 10, 20)) };
            }
            pub fn shrink(_: @This(), sizer: *api.Shrinker, v: *Self) !void {
                try sizer.reduce(api.range(u8, 10, 20), &v.value);
            }
        };
    };
    const Check = struct {
        fn check(data: Data, x: Domain, words: []const []const u8, id: u16, small: f64) !void {
            try expect(data.ranges.len < 11);
            try expect(x.value >= 10 and x.value < 20);
            try expect(words.len >= 1 and words.len < 6);
            for (words) |word| {
                try eq(20, word.len);
                for (word) |ch| try expect(std.ascii.isAlphanumeric(ch));
            }
            try eq(500, id);
            try expect(small >= -5.0 and small < 3.5);
        }
    };
    var config = options(64);
    config.max_default_size_range = 11;
    try api.propertyTest(a, t.io, "data", config, .{
        .auto, .auto, api.vector(api.text("abcDEF012", 20, 21), 1, 6), api.just(@as(u16, 500)), api.range(f64, -5, 3.5),
    }, Check.check);
    var g = api.Generator.init(a, 1);
    try t.expectError(error.InvalidRange, g.draw(api.range(i64, 5, 5)));
    try t.expectError(error.InvalidRange, g.draw(api.inclusive(i8, 0, -1)));
    try t.expectError(error.InvalidRange, g.draw(api.range(f32, 0, std.math.inf(f32))));
    try t.expectError(error.EmptyChoice, g.draw(api.select(u64, &.{})));
    try eq(std.math.minInt(i64), try g.draw(api.inclusive(i64, std.math.minInt(i64), std.math.minInt(i64))));
    try eq(std.math.maxInt(u128), try g.draw(api.inclusive(u128, std.math.maxInt(u128), std.math.maxInt(u128))));
    try eq(0, (api.Index{ .fraction = 0 }).index(42));
    try eq(41, (api.Index{ .fraction = std.math.maxInt(u64) }).index(42));
}

test "property port shrink respects filter predicates, floating intervals and noShrink" {
    const Check = struct {
        unchanged: ?u64 = null,
        fn allowed(x: i32) bool {
            return x >= 11;
        }
        pub fn call(self: *@This(), x: i32, y: f32, stable: u64) !void {
            if (self.unchanged) |v| try eq(v, stable);
            self.unchanged = stable;
            try expect(allowed(x));
            try expect(y >= -1000 and y < -1);
            return error.Expected;
        }
    };
    var state: Check = .{};
    var report: api.Report = .{};
    var config = options(1);
    config.max_shrink_iters = 512;
    config.report = &report;
    try t.expectError(error.Expected, api.propertyTest(a, t.io, "filter", config, .{
        api.filter(api.range(i32, -50, 70), Check.allowed), api.range(f32, -1000, -1), api.noShrink(api.arbitrary(u64)),
    }, &state));
    try expect(std.mem.startsWith(u8, report.minimalInput(), ".{ 11, "));
    try expect(!report.budget_exhausted);
    try expect(state.unchanged != null);
}

const tree = @import("../randomized_element_tree.zig");

test "property port shrinkable render histories compare incremental and fresh frames" {
    const Check = struct {
        fn render(cx: *Test, history: tree.RenderHistory) !void {
            try expect(history.len >= 1 and history.len <= 24);
            try expect(history.count >= 1 and history.count <= 32);
            try history.replay(cx.state.allocator, cx.state.io);
        }
    };
    try api.propertyTest(a, t.io, "shrinkable_render_history", options(4), .{api.RenderHistoryStrategy{}}, Check.render);
}

test "property port history shrinking preserves tree seed and minimizes edit count and model" {
    const Case = struct {
        seed: ?u64 = null,
        smallest: ?tree.RenderHistory = null,
        pub fn call(self: *@This(), h: tree.RenderHistory) !void {
            if (self.seed) |seed| try eq(seed, h.seed);
            self.seed = h.seed;
            if (h.len >= 2 and h.count >= 2) {
                self.smallest = h;
                return error.ModelMismatch;
            }
        }
    };
    var state: Case = .{};
    var config = options(1);
    config.max_shrink_iters = 400;
    try t.expectError(error.ModelMismatch, api.propertyTest(a, t.io, "history", config, .{api.RenderHistoryStrategy{}}, &state));
    const reduced = state.smallest.?;
    try eq(2, reduced.len);
    try eq(2, reduced.count);
    try eq(.root_color, reduced.mutations[0]);
    try eq(.root_color, reduced.mutations[1]);
}

fn failureSweep(allocator: std.mem.Allocator) !void {
    const Case = struct {
        fn run(_: *Test, _: *const Test, _: []const u8) !void {
            return error.Mismatch;
        }
    };
    var config = options(1);
    config.max_shrink_iters = 3;
    api.propertyTest(allocator, t.io, "allocation", config, .{api.vector(api.arbitrary(u8), 4, 9)}, Case.run) catch |err| {
        if (err == error.Mismatch) return;
        return err;
    };
    return error.MissingFailure;
}

test "property port failing allocator unwinds partially opened sessions, generation and shrinking" {
    var backing = std.heap.SafeAllocator.init(std.heap.page_allocator, .{ .stack_trace_frames = 0, .check_write_after_free = true });
    const result = t.checkAllAllocationFailures(backing.allocator(), failureSweep, .{});
    try eq(0, backing.deinit());
    try result;
}

test "property port process configuration keeps explicit GPUI limits and bridges SEED" {
    const env = try api.seedStrategy();
    const config = try (api.Config{ .rng_seed = 77, .cases = 6, .max_global_rejects = 4 }).resolve();
    try eq(try api.defaultSeed(), config.rng_seed);
    try eq(env.fixed, config.environment.?.seed);
    try eq(6, config.cases.?);
    try eq(4, config.max_global_rejects.?);
    const explicit = try (api.Config{ .environment = .{ .seed = 71 } }).resolve();
    try eq(71, explicit.rng_seed);
    try eq(256, explicit.cases.?);
    try eq(1024, explicit.max_shrink_iters.?);
    try eq(0, explicit.max_shrink_time.?.nanoseconds);
    try expect(explicit.failure_persistence != null);
    var report = api.Report{};
    const Case = struct {
        fn check(cx: *const Test, value: u32) !void {
            if ((try (api.Config{}).resolve()).replay) |token| {
                try eq(token.scheduler_seed, cx.scheduler().seed);
                var rng = Rng.init(token.input_seed);
                try eq(rng.random(u32), value);
                return;
            }
            if ((try api.seedStrategy()).fixed) |seed| try eq(seed, cx.scheduler().seed);
        }
    };
    var settings: api.Config = .{ .report = &report, .failure_persistence = null };
    const resolved = try settings.resolve();
    // Use process case counts for small CI sweeps, bound the cost of this
    // self-test when someone is stress-testing an unrelated property.
    settings.cases = @min(resolved.cases.?, 5);
    try api.propertyTest(a, t.io, "configured", settings, .{}, Case.check);
    try eq(if (resolved.replay != null) @as(u32, 1) else settings.cases.?, report.successes);
}

test "property port generated failures do not get replaced by a persistence write error" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var report: api.Report = .{};
    var config = options(1);
    config.report = &report;
    config.failure_persistence = .{ .directory = tmp.dir, .path = "missing/subdir/regressions" };
    const Case = struct {
        fn fail() !void {
            return error.Assertion;
        }
    };
    try t.expectError(error.Assertion, api.propertyTest(a, t.io, "write error", config, .{}, Case.fail));
    try eq(error.FileNotFound, report.persistence_error.?);
    try eq(error.Assertion, report.reason.?);
}

test "property port exact single-seed replay on retries, error hook and zero iterations" {
    const Case = struct {
        visits: usize = 0,
        pub fn call(self: *@This(), cx: *Test) !void {
            try eq(501, cx.scheduler().seed);
            self.visits += 1;
            if (self.visits == 1) return error.FirstTry;
        }
    };
    var state = Case{};
    try api.gpuiTest(a, t.io, "overridden", .{
        .iterations = 40,
        .environment = .{ .seed = 501, .iterations = 1 },
        .explicit_seeds = &.{ 3, 4 },
        .max_retries = 1,
        .log_seeds = false,
    }, &state);
    try eq(2, state.visits);
    try api.gpuiTest(a, t.io, "zero", .{ .environment = .{ .iterations = 0 } }, &state);
    try eq(2, state.visits);
}

test "property port UTF-8 shrinks only complete Unicode scalars" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var g = api.Generator.init(arena.allocator(), 41);
    var saw_multibyte = false;
    for (0..100) |_| {
        const bytes = try g.draw(api.utf8(0, 48));
        const count = try std.unicode.utf8CountCodepoints(bytes);
        try expect(count < 48);
        saw_multibyte = saw_multibyte or count < bytes.len;
    }
    try expect(saw_multibyte);
    const Case = struct {
        invalid: bool = false,
        pub fn call(self: *@This(), bytes: []const u8) !void {
            const count = std.unicode.utf8CountCodepoints(bytes) catch {
                self.invalid = true;
                return error.InvalidInput;
            };
            if (count < 1 or count >= 25) self.invalid = true;
            if (count >= 2) return error.Expected;
        }
    };
    var state = Case{};
    var config = options(5);
    var report = api.Report{};
    config.report = &report;
    config.max_shrink_iters = 200;
    errdefer describeShrink(&report);
    try t.expectError(error.Expected, api.propertyTest(a, t.io, "utf8", config, .{api.utf8(1, 25)}, &state));
    try expect(!state.invalid);
    try t.expectEqualStrings(".{ { 0, 0 } }", report.minimalInput());
}
