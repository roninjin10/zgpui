//! Zig rewrite under Apache-2.0 of zed-industries/gpui
//! crates/gpui_macros/src/{test,property_test}.rs and crates/gpui/src/test.rs
//! at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//!     const Check = struct {
//!         fn rows(cx: *TestAppContext, heights: []const u16, index: Index) !void {
//!             var window = try cx.addEmptyWindow();
//!             defer window.deinit();
//!             const row = index.index(heights.len);
//!             try std.testing.expect(heights[row] < 50);
//!         }
//!     };
//!     try propertyTest(a, io, "rows", .{ .cases = 64 },
//!         .{ vector(range(u16, 0, 50), 1, 20), .auto }, Check.rows);
//!
//! gpuiTest accepts testing.Options. Use .explicit_seeds = &.{10} for a
//! single seed. SEED and ITERATIONS select the usual GPUI seed sequence.
//! Accept *TestAppContext or *VisualTestContext for each participant, and
//! *App for a synchronous borrow. SeededRng is available only in gpuiTest.
//! Return void, !void, or an owned GPUI future with void output. Request
//! BackgroundExecutor in a future-based test or any property. All arguments
//! are borrowed. Clone any handles that escape into tasks.
//!
//! propertyTest generates all other parameters before opening apps. A
//! strategy tuple omits injected arguments. Use .{} for all defaults, or
//! supply .auto at individual positions. The generator starts from SEED or
//! zero. With SEED set every generated case uses that scheduler seed.
//! Without it each case draws a separate, non-shrinking scheduler seed.
//! Shrinking retries the same failure in fresh apps. Return error.RejectCase
//! for an unmet assumption. A Zig panic cannot unwind, retry or shrink.
//!
//! The default regression file is proptest-regressions.txt in the working
//! directory. Give properties unique, stable names. Set GPUI_PROPTEST_REPLAY
//! to a printed v1 token to run only that input, including its scheduler.
//! Tokens describe this Zig generator, independent of the Rust file format.
//! CI can set PROPTEST_CASES, PROPTEST_MAX_LOCAL_REJECTS,
//! PROPTEST_MAX_GLOBAL_REJECTS, PROPTEST_MAX_SHRINK_ITERS,
//! PROPTEST_MAX_SHRINK_TIME (milliseconds), PROPTEST_MAX_DEFAULT_SIZE_RANGE,
//! PROPTEST_VERBOSE and PROPTEST_DISABLE_FAILURE_PERSISTENCE. To route Zig
//! logs through RUST_LOG level and target filters, a test executable can
//! declare pub const std_options = property_test.testLogOptions.
const std = @import("std");
const testing = @import("testing.zig");
const seeds = @import("seeds.zig");
const Harness = @import("property_test/harness.zig").Harness;
pub const TestAppContext = @import("test_context.zig").TestAppContext;
pub const VisualTestContext = @import("test_context.zig").VisualTestContext;
pub const SeededRng = @import("scheduler.zig").SeededRng;
pub const TestOptions = testing.Options;
pub const TestRuntime = testing.TestRuntime;
pub const TestScheduler = testing.TestScheduler;
pub const BackgroundExecutor = @import("executor.zig").BackgroundExecutor;
pub const Seeds = seeds.Seeds;
pub const envSeed = seeds.envSeed;
pub const Environment = seeds.Environment;
pub const calculateSeeds = seeds.calculateSeeds;
pub const defaultSeed = testing.defaultSeed;
pub const newRuntime = testing.newRuntime;
pub const seedStrategy = testing.seedStrategy;
pub const SeedStrategy = testing.SeedStrategy;
pub const applySeedToProptestConfig = testing.applySeedToProptestConfig;
pub const runTest = testing.runTest;
pub const runTestOnce = testing.runTestOnce;
pub const TestBackgroundExecutorExt = testing.TestBackgroundExecutorExt;
pub const TestForegroundExecutorExt = testing.TestForegroundExecutorExt;
pub const TestEntityExt = testing.TestEntityExt;
pub const waitFor = testing.waitFor;
pub const nextEvent = testing.nextEvent;
pub const nextNotification = testing.nextNotification;
pub const condition = testing.condition;
pub const Observation = testing.Observation;

/// Subscribe now. The caller owns the stream and releases it with deinit.
pub fn observe(handle: anytype, cx: *const TestAppContext) !Observation(void) {
    return cx.notifications(handle);
}

/// Each typed context argument receives a separate app sharing one scheduler.
/// Arguments borrow their resources until the callback and its future finish.
pub fn gpuiTest(a: std.mem.Allocator, io: std.Io, name: []const u8, options: TestOptions, callback: anytype) !void {
    var job = Harness(@TypeOf(callback), false).init(a, io, name, callback, .{});
    var settings = options;
    if (options.environment == null and @import("env_flag.zig").enabled(runner.env("SCHEDULER_NONINTERACTIVE"))) settings.log_seeds = false;
    testing.runTest(a, io, settings, &job) catch |err| {
        if (options.log_seeds) {
            if (job.seed) |seed| std.debug.print("GPUI {s} failed ({t}), replay with SEED={d} ITERATIONS=1\n", .{ name, err, seed });
        }
        return err;
    };
}

test "property port app smoke" {
    const Body = struct {
        fn check(cx: *TestAppContext, v: *VisualTestContext, rng: *SeededRng) !void {
            try std.testing.expect(cx.scheduler() == v.cx.scheduler());
            try std.testing.expect(cx.platform() != v.platform());
            try v.simulateClick(.{}, .{});
            var expected = SeededRng.init(cx.scheduler().seed);
            try std.testing.expectEqual(expected.random(u64), rng.random(u64));
        }
    };
    try gpuiTest(std.testing.allocator, std.testing.io, "smoke", .{}, Body.check);
}

const runner = @import("property_test/runner.zig");
const strategy = @import("property_test/strategy.zig");
pub const testLogOptions = @import("property_test/logging.zig").options;
pub const Config = runner.Config;
pub const ProptestConfig = Config;
pub const Report = runner.Report;
pub const propertyTest = runner.propertyTest;
pub const Replay = @import("property_test/replay.zig").Replay;
pub const RegressionFile = @import("property_test/replay.zig").RegressionFile;
pub const Generator = strategy.Generator;
pub const Shrinker = strategy.Shrinker;
pub const arbitrary = strategy.arbitrary;
pub const assume = strategy.assume;
pub const range = strategy.range;
pub const inclusive = strategy.inclusive;
pub const just = strategy.just;
pub const select = strategy.select;
pub const noShrink = strategy.noShrink;
pub const filter = strategy.filter;
pub const vector = strategy.vector;
pub const text = strategy.text;
pub const utf8 = @import("property_test/utf8.zig").utf8;
pub const Index = strategy.Index;
pub const RenderHistoryStrategy = strategy.RenderHistoryStrategy;

test "property port shrink signed values" {
    var report: Report = .{};
    const Check = struct {
        fn call(x: i32, y: u8) !void {
            if (x <= -4 and y >= 3) return error.Expected;
        }
    };
    try std.testing.expectError(error.Expected, propertyTest(std.testing.allocator, std.testing.io, "signed", .{
        .environment = .{},
        .failure_persistence = null,
        .report = &report,
        .log_failures = false,
    }, .{ range(i32, -100, 0), .auto }, Check.call));
    try std.testing.expect(report.accepted_shrinks > 0);
    try std.testing.expectEqualStrings(".{ -4, 3 }", report.minimalInput());
}

test {
    _ = @import("property_test/logging.zig");
    _ = @import("property_test/tests.zig");
}
