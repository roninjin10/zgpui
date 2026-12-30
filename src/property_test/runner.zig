//! Property runner for crates/gpui_macros/src/property_test.rs and
//! crates/gpui/src/test.rs. Zig rewrite under Apache-2.0, zed-industries/gpui
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = @import("../testing.zig");
const seeds = @import("../seeds.zig");
const Rng = @import("../scheduler.zig").SeededRng;
const strategies = @import("strategy.zig");
const Harness = @import("harness.zig").Harness;
const RegressionFile = @import("replay.zig").RegressionFile;
const Replay = @import("replay.zig").Replay;

pub fn env(comptime key: [:0]const u8) ?[]const u8 {
    if (builtin.link_libc) return std.mem.span(std.c.getenv(key) orelse return null);
    if (builtin.is_test and std.process.Environ.Block == std.process.Environ.PosixBlock)
        return std.testing.environ.getPosix(key);
    return null;
}

fn number(comptime key: [:0]const u8, fallback: u32) !u32 {
    const bytes = env(key) orelse return fallback;
    const parsed = seeds.Environment.parse(bytes, null) catch return error.InvalidPropertySetting;
    return std.math.cast(u32, parsed.seed.?) orelse error.InvalidPropertySetting;
}

/// Recorded without borrowing generated data. minimalInput is bounded for
/// diagnostics. The replay token always regenerates the complete original.
pub const Report = struct {
    successes: u32 = 0,
    global_rejects: u32 = 0,
    local_rejects: u32 = 0,
    regressions: usize = 0,
    shrink_attempts: u64 = 0,
    accepted_shrinks: u64 = 0,
    budget_exhausted: bool = false,
    replay: ?Replay = null,
    reason: ?anyerror = null,
    persistence_error: ?anyerror = null,
    minimal: [2048]u8 = undefined,
    minimal_len: usize = 0,
    truncated: bool = false,

    pub fn minimalInput(self: *const Report) []const u8 {
        return self.minimal[0..self.minimal_len];
    }

    fn record(self: *Report, values: anytype) void {
        var w: Io.Writer = .fixed(&self.minimal);
        w.print("{any}", .{values}) catch {
            self.truncated = true;
        };
        self.minimal_len = w.buffered().len;
    }
};

/// Explicit limits take precedence over PROPTEST_* defaults. A supplied
/// environment bypasses process settings, including replay and persistence
/// overrides. Like GPUI, property generation ignores ITERATIONS and replaces
/// rng_seed with SEED or zero. By default replay stored failures before cases.
pub const Config = struct {
    cases: ?u32 = null,
    max_local_rejects: ?u32 = null,
    max_global_rejects: ?u32 = null,
    max_shrink_iters: ?u32 = null,
    max_shrink_time: ?Io.Duration = null,
    max_default_size_range: ?u32 = null,
    rng_seed: u64 = 0,
    environment: ?seeds.Environment = null,
    replay: ?Replay = null,
    failure_persistence: ?RegressionFile = .{},
    report: ?*Report = null,
    verbose: ?u32 = null,
    log_failures: bool = true,

    pub fn withCases(cases: u32) Config {
        return .{ .cases = cases };
    }

    fn setting(self: Config, value: ?u32, comptime key: [:0]const u8, fallback: u32) !u32 {
        if (value) |n| return n;
        if (self.environment != null) return fallback;
        return number(key, fallback);
    }

    /// Resolve once per run so a property cannot change its own limits.
    pub fn resolve(self: Config) !Config {
        var result = self;
        if (self.environment) |environment| {
            result.rng_seed = environment.seed orelse 0;
        } else {
            result = try testing.applySeedToProptestConfig(self);
            result.environment = .{ .seed = (try testing.seedStrategy()).fixed };
            if (env("PROPTEST_DISABLE_FAILURE_PERSISTENCE") != null) result.failure_persistence = null;
            if (self.replay == null) {
                if (env("GPUI_PROPTEST_REPLAY")) |token| result.replay = try Replay.parse(token);
            }
        }
        result.cases = try self.setting(self.cases, "PROPTEST_CASES", 256);
        result.max_local_rejects = try self.setting(self.max_local_rejects, "PROPTEST_MAX_LOCAL_REJECTS", 65536);
        result.max_global_rejects = try self.setting(self.max_global_rejects, "PROPTEST_MAX_GLOBAL_REJECTS", 1024);
        result.max_shrink_iters = try self.setting(self.max_shrink_iters, "PROPTEST_MAX_SHRINK_ITERS", result.cases.? *| 4);
        result.max_default_size_range = try self.setting(self.max_default_size_range, "PROPTEST_MAX_DEFAULT_SIZE_RANGE", 100);
        result.max_shrink_time = self.max_shrink_time orelse .fromMilliseconds(try self.setting(null, "PROPTEST_MAX_SHRINK_TIME", 0));
        result.verbose = try self.setting(self.verbose, "PROPTEST_VERBOSE", 0);
        if (result.max_default_size_range.? == 0 or result.max_shrink_time.?.nanoseconds < 0) return error.InvalidPropertySetting;
        return result;
    }
};

fn isAuto(comptime S: type) bool {
    return @typeInfo(S) == .enum_literal;
}

fn Strategy(comptime T: type, comptime Set: type, comptime i: usize) type {
    const fields = @typeInfo(Set).@"struct".field_types;
    if (fields.len == 0 or isAuto(fields[i])) return @TypeOf(strategies.arbitrary(T));
    const S = fields[i];
    if (S.Value != T) @compileError("strategy yields " ++ @typeName(S.Value) ++ ", expected " ++ @typeName(T));
    return S;
}

fn get(comptime T: type, set: anytype, comptime i: usize) Strategy(T, @TypeOf(set), i) {
    if (comptime set.len == 0) return strategies.arbitrary(T);
    if (comptime isAuto(@TypeOf(set[i]))) {
        if (set[i] != .auto) @compileError("use .auto to infer an argument's strategy");
        return strategies.arbitrary(T);
    }
    return set[i];
}

fn Runner(comptime H: type, comptime Set: type) type {
    const types = @typeInfo(H.Values).@"struct".field_types;
    const info = @typeInfo(Set).@"struct";
    if (info.field_types.len != 0 and (!info.is_tuple or info.field_types.len != types.len))
        @compileError("supply one strategy per generated argument, excluding GPUI contexts and executors, or .{} for all defaults");

    return struct {
        const Self = @This();
        config: Config,
        report: *Report,
        harness: H,
        set: Set,
        token: Replay = undefined,

        pub fn call(self: *Self, runtime: *testing.TestRuntime) anyerror!?anyerror {
            return self.harness.once(runtime);
        }

        fn trial(self: *Self) !?anyerror {
            const h = &self.harness;
            const reason = try testing.runTestOnce(h.allocator, h.io, self.token.scheduler_seed, self);
            if (reason) |err| switch (err) {
                error.OutOfMemory, error.SkipZigTest, error.NonDeterministic => return err,
                else => {},
            };
            return reason;
        }

        fn stillFails(raw: *anyopaque) anyerror!bool {
            const self: *Self = @ptrCast(@alignCast(raw));
            const result = try self.trial();
            if (self.config.verbose.? >= 2) std.debug.print("GPUI {s} shrink {any} -> {any}\n", .{ self.harness.name, self.harness.values, result });
            // The original failure is always present during minimization.
            // A passing trial or a different error rejects the candidate.
            const failure = result orelse return false;
            return failure == self.report.reason.?;
        }

        fn minimize(self: *Self, arena: Allocator) !void {
            const h = &self.harness;
            var s = strategies.Shrinker{
                .context = self,
                .evaluate = stillFails,
                .arena = arena,
                .io = h.io,
                .started = .now(h.io, .awake),
                .timeout = self.config.max_shrink_time.?,
                .budget = self.config.max_shrink_iters.?,
            };
            defer {
                self.report.shrink_attempts = s.attempts;
                self.report.accepted_shrinks = s.accepted;
                self.report.budget_exhausted = s.done();
                self.report.record(h.values);
            }
            while (!s.done()) {
                const previous = s.accepted;
                inline for (types, 0..) |T, i| try s.reduce(get(T, self.set, i), &h.values[i]);
                if (previous == s.accepted) break;
            }
        }

        fn execute(self: *Self, token: Replay, save: bool) !bool {
            const h = &self.harness;
            self.token = token;
            var arena = std.heap.ArenaAllocator.init(h.allocator);
            defer arena.deinit();
            var g = strategies.Generator.init(arena.allocator(), token.input_seed);
            g.max_local_rejects = self.config.max_local_rejects.?;
            g.local_rejects = self.report.local_rejects;
            g.max_default_len = self.config.max_default_size_range.? - 1;
            defer self.report.local_rejects = g.local_rejects;
            inline for (types, 0..) |T, i| {
                h.values[i] = g.draw(get(T, self.set, i)) catch |err| {
                    if (err == error.RejectCase) return false;
                    return err;
                };
            }
            if (self.config.verbose.? > 0) std.debug.print("GPUI {s} {f} {any}\n", .{ h.name, token, h.values });
            const err = (try self.trial()) orelse return true;
            if (err == error.RejectCase) return false;
            self.report.reason = err;
            self.report.replay = token;
            if (save) {
                if (self.config.failure_persistence) |file| {
                    file.save(h.allocator, h.io, h.name, token) catch |problem| {
                        self.report.persistence_error = problem;
                        if (self.config.log_failures) std.debug.print("GPUI could not save {s} to {s} ({t})\n", .{ h.name, file.path, problem });
                    };
                }
            }
            try self.minimize(g.arena);
            return err;
        }

        fn run(self: *Self) !void {
            const h = &self.harness;
            const c = self.config;
            const r = self.report;
            if (c.replay) |token| {
                if (!try self.execute(token, false)) return error.ReplayRejected;
                r.successes = 1;
                return;
            }
            if (c.failure_persistence) |file| {
                const tokens = try file.load(h.allocator, h.io, h.name);
                defer h.allocator.free(tokens);
                for (tokens) |token| {
                    _ = try self.execute(token, false);
                    r.regressions += 1;
                }
            }
            var rng = Rng.init(c.rng_seed);
            const scheduler = testing.SeedStrategy{ .fixed = c.environment.?.seed };
            while (r.successes < c.cases.?) {
                const scheduler_seed = scheduler.draw(&rng);
                // Isolate generation so a changed number of draws in a previous
                // case cannot shift later cases or invalidate a stored token.
                const token = Replay{ .scheduler_seed = scheduler_seed, .input_seed = rng.random(u64) };
                if (try self.execute(token, true)) {
                    r.successes += 1;
                } else {
                    if (r.global_rejects >= c.max_global_rejects.?) return error.TooManyGlobalRejects;
                    r.global_rejects += 1;
                }
            }
        }
    };
}

/// Run a named property. Supply .{} for inferred arguments, or a tuple of
/// strategies in parameter order, omitting contexts and executors. A .auto
/// entry selects arbitrary(T). Returns the original failing Zig error.
pub fn propertyTest(a: Allocator, io: Io, name: []const u8, config: Config, set: anytype, callback: anytype) !void {
    var local: Report = .{};
    const report = config.report orelse &local;
    report.* = .{};
    const H = Harness(@TypeOf(callback), true);
    var runner = Runner(H, @TypeOf(set)){
        .config = try config.resolve(),
        .report = report,
        .harness = H.init(a, io, name, callback, undefined),
        .set = set,
    };
    runner.run() catch |err| {
        if (config.log_failures) {
            std.debug.print("GPUI property {s} failed ({t}) after {d} successes, {d} global and {d} local rejects\n", .{
                name, err, report.successes, report.global_rejects, report.local_rejects,
            });
            if (report.replay) |token| {
                std.debug.print("scheduler seed {d}, GPUI_PROPTEST_REPLAY={f}\nminimal input {s}{s} ({d}/{d} reductions accepted{s})\n", .{
                    token.scheduler_seed,    token,                  report.minimalInput(),                                     if (report.truncated) "..." else "",
                    report.accepted_shrinks, report.shrink_attempts, if (report.budget_exhausted) ", budget exhausted" else "",
                });
            }
        }
        return err;
    };
}
