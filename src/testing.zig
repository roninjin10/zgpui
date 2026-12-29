//! GPUI test entry points. Port of test.rs, seeds.rs and test/* at
//! 8033604e6b36262fd4548998ff5d0091d824ff37. Zig test callbacks use
//! error returns. A Zig panic terminates the process and cannot be retried.
//!
//! Example from a Zig test using this module as "gpui.testing"
//!
//!     const Case = struct {
//!         pub fn call(_: *@This(), runtime: *gpui.TestRuntime, seed: u64) !void {
//!             const ts = runtime.scheduler();
//!             const fg = gpui.ForegroundExecutor.fromLocal(ts.foreground());
//!             defer fg.deinit();
//!             var platform = try gpui.TestPlatform.init(std.testing.allocator, fg);
//!             defer platform.deinit();
//!             try std.testing.expect(ts.seed == seed);
//!             try platform.check();
//!         }
//!     };
//!     var example: Case = .{};
//!     try gpui.testing.runTest(std.testing.allocator, std.testing.io, .{ .iterations = 8 }, &example);
//!
//! Each iteration gets a fresh runtime. Scope app owners and executors to the
//! callback. The runner calls finish after a successful callback and always
//! tears down parked tasks before retrying. SEED and ITERATIONS override the
//! default sequence. Pass Options.environment to replay settings explicitly.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const invoke = @import("entity.zig").invoke;
const scheduler = @import("scheduler.zig");
const ext = @import("testing/executor.zig");
const entities = @import("testing/entity.zig");
pub const TestRuntime = scheduler.TestRuntime;
pub const TestScheduler = scheduler.TestScheduler;
pub const TestBackgroundExecutorExt = ext.TestBackgroundExecutorExt;
pub const TestForegroundExecutorExt = ext.TestForegroundExecutorExt;
pub const waitFor = ext.waitFor;
pub const Observation = entities.Observation;
pub const observe = entities.observe;
pub const TestEntityExt = entities.TestEntityExt;
pub const nextEvent = entities.nextEvent;
pub const nextNotification = entities.nextNotification;
pub const condition = entities.condition;

fn env(comptime key: [:0]const u8) ?[]const u8 {
    if (builtin.link_libc) return std.mem.span(std.c.getenv(key) orelse return null);
    if (builtin.is_test and std.process.Environ.Block == std.process.Environ.PosixBlock)
        return std.testing.environ.getPosix(key);
    return null;
}

pub const Environment = struct {
    seed: ?u64 = null,
    iterations: ?u64 = null,

    pub fn read() !Environment {
        return parse(env("SEED"), env("ITERATIONS"));
    }
    pub fn parse(seed: ?[]const u8, iterations: ?[]const u8) !Environment {
        return .{
            .seed = if (seed) |value| parseNumber(value) catch return error.InvalidSeed else null,
            .iterations = if (iterations) |value| parseNumber(value) catch return error.InvalidIterations else null,
        };
    }
    fn parseNumber(bytes: []const u8) !u64 {
        const digits = if (bytes.len != 0 and bytes[0] == '+') bytes[1..] else bytes;
        if (digits.len == 0) return error.InvalidCharacter;
        for (digits) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidCharacter;
        return std.fmt.parseInt(u64, digits, 10);
    }
};

pub fn envSeed() !?u64 {
    return (try Environment.parse(env("SEED"), null)).seed;
}
pub fn defaultSeed() !u64 {
    return (try envSeed()) orelse 0;
}
pub fn newRuntime(a: Allocator, io: std.Io, seed: u64) !TestRuntime {
    return .init(a, io, .withSeed(seed));
}

/// A lazy, non-shrinking seed draw, independent of the property value.
/// Pass a SeededRng pointer or SharedRng from the scheduler.
pub const SeedStrategy = struct {
    fixed: ?u64 = null,
    pub fn draw(self: SeedStrategy, rng: anytype) u64 {
        return self.fixed orelse rng.random(u64);
    }
};
pub fn seedStrategy() !SeedStrategy {
    return .{ .fixed = try envSeed() };
}
pub fn applySeedToProptestConfig(config: anytype) !@TypeOf(config) {
    var seeded = config;
    seeded.rng_seed = try defaultSeed();
    return seeded;
}

pub const Seeds = struct {
    cursor: u64,
    remaining: u64,
    explicit: []const u64,
    is_multiple_runs: bool,

    pub fn init(iterations: u64, explicit: []const u64, environment: Environment) !Seeds {
        const total = environment.iterations orelse iterations;
        const count = if (environment.seed == null and total == 1 and explicit.len != 0) 0 else total;
        const extra = if (environment.seed != null) &[_]u64{} else explicit;
        const start = environment.seed orelse 0;
        if (count != 0 and start > std.math.maxInt(u64) - (count - 1)) return error.SeedOverflow;
        return .{ .cursor = start, .remaining = count, .explicit = extra, .is_multiple_runs = count +| @as(u64, @intCast(extra.len)) > 1 };
    }
    pub fn next(self: *Seeds) ?u64 {
        if (self.remaining != 0) {
            const value = self.cursor;
            self.cursor +%= 1;
            self.remaining -= 1;
            return value;
        }
        if (self.explicit.len == 0) return null;
        defer self.explicit = self.explicit[1..];
        return self.explicit[0];
    }
};
pub fn calculateSeeds(iterations: u64, explicit: []const u64) !Seeds {
    return .init(iterations, explicit, try Environment.read());
}
pub const Options = struct {
    iterations: u64 = 1,
    explicit_seeds: []const u64 = &.{},
    max_retries: usize = 0,
    on_fail: ?*const fn () void = null,
    environment: ?Environment = null,
    log_seeds: bool = true,
};

fn Payload(comptime T: type) type {
    return if (@typeInfo(T) == .error_union) @typeInfo(T).error_union.payload else T;
}

/// Run one property and return its result. The callback borrows *TestRuntime.
pub fn runTestOnce(a: Allocator, io: std.Io, seed: u64, callback: anytype) anyerror!Payload(@TypeOf(invoke(callback, .{@as(*TestRuntime, undefined)}))) {
    var runtime = try newRuntime(a, io, seed);
    defer runtime.deinit();
    const value = invoke(callback, .{&runtime});
    var result = if (@typeInfo(@TypeOf(value)) == .error_union) try value else value;
    errdefer @import("platform/binding.zig").drop(a, &result);
    try runtime.finish();
    return result;
}

fn attempt(a: Allocator, io: std.Io, seed: u64, callback: anytype) !void {
    var runtime = try newRuntime(a, io, seed);
    defer runtime.deinit();
    const result = invoke(callback, .{ &runtime, seed });
    if (@typeInfo(@TypeOf(result)) == .error_union) try result;
    try runtime.finish();
}

/// Run every configured seed in order. Only failed attempts repeat.
/// The callback is a function or call object accepting (*TestRuntime,u64).
pub fn runTest(a: Allocator, io: std.Io, options: Options, callback: anytype) !void {
    var seeds = try Seeds.init(options.iterations, options.explicit_seeds, options.environment orelse try Environment.read());
    while (seeds.next()) |seed| {
        var retries: usize = 0;
        while (true) {
            if (options.log_seeds and seeds.is_multiple_runs) std.debug.print("seed = {d}\n", .{seed});
            attempt(a, io, seed, callback) catch |err| {
                if (retries < options.max_retries) {
                    if (options.log_seeds) std.debug.print("attempt {d} failed, retrying\n", .{retries});
                    retries += 1;
                    continue;
                }
                if (options.log_seeds and seeds.is_multiple_runs) std.debug.print("Rerun failed test with SEED={d}\n", .{seed});
                if (options.on_fail) |on_fail| on_fail();
                return err;
            };
            break;
        }
    }
}

test {
    _ = @import("testing/tests.zig");
}
