//! GPUI benchmark entry points. Zig rewrite under Apache-2.0 of
//! zed-industries/gpui crates/gpui/src/bench.rs at
//! 8033604e6b36262fd4548998ff5d0091d824ff37. Measurement modes, allocator
//! accounting and Darwin counter layouts follow crates/bench_metrics/src/bench_metrics.rs.
//!
//!     const group = benchGroup("tree", .{ .iterations = 4 }, .{runTree});
//!     try benchMain(io, .{}, .{group});
//!
//! Each target takes *Benchmark and can set up its fixture before calling
//! measure(name, callback). Targets may call measure multiple times. Thread
//! the supplied allocator through fixture creation and teardown. A null
//! backing_allocator selects the system allocator. Set count_allocations
//! to false to bypass instrumentation. Each group's targets run in order,
//! with BENCH_MEASUREMENT applied independently of sampling configuration.
const std = @import("std");
const builtin = @import("builtin");
const seeds = @import("seeds.zig");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const invoke = @import("entity.zig").invoke;
const Counter = std.atomic.Value(u64);
const Timestamp = std.Io.Timestamp;

pub const AllocationStats = struct {
    allocations: u64 = 0,
    allocated_bytes: u64 = 0,
    freed_bytes: u64 = 0,
    pub fn liveBytes(self: AllocationStats) i128 {
        return @as(i128, self.allocated_bytes) - self.freed_bytes;
    }
    pub fn delta(self: AllocationStats, before: AllocationStats) AllocationStats {
        return .{ .allocations = self.allocations -% before.allocations, .allocated_bytes = self.allocated_bytes -% before.allocated_bytes, .freed_bytes = self.freed_bytes -% before.freed_bytes };
    }
};

const Totals = struct {
    allocations: Counter = .init(0),
    allocated: Counter = .init(0),
    freed: Counter = .init(0),
    fn read(self: *const Totals) AllocationStats {
        return .{ .allocations = self.allocations.load(.monotonic), .allocated_bytes = self.allocated.load(.monotonic), .freed_bytes = self.freed.load(.monotonic) };
    }
    fn record(self: *Totals, old: usize, new: usize) void {
        if (old != 0) _ = self.freed.fetchAdd(old, .monotonic);
        if (new != 0) {
            _ = self.allocations.fetchAdd(1, .monotonic);
            _ = self.allocated.fetchAdd(new, .monotonic);
        }
    }
};

/// A successful resize or remap frees the old size and records a fresh
/// allocation. Failed requests leave both counters unchanged. The wrapper
/// must stay at a stable address for the lifetime of borrowed allocators.
pub const CountingAllocator = struct {
    inner: Allocator,
    foreground: std.Thread.Id,
    process: Totals = .{},
    local: Totals = .{},

    pub fn init(inner: Allocator) CountingAllocator {
        return .{ .inner = inner, .foreground = std.Thread.getCurrentId() };
    }
    pub fn allocator(self: *CountingAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .free = free, .resize = resize, .remap = remap } };
    }
    pub fn stats(self: *const CountingAllocator) AllocationStats {
        return self.process.read();
    }
    pub fn foregroundStats(self: *const CountingAllocator) AllocationStats {
        return self.local.read();
    }
    fn record(self: *CountingAllocator, old: usize, new: usize) void {
        self.process.record(old, new);
        if (self.foreground == std.Thread.getCurrentId()) self.local.record(old, new);
    }
    fn cast(raw: *anyopaque) *CountingAllocator {
        return @ptrCast(@alignCast(raw));
    }
    fn alloc(raw: *anyopaque, n: usize, alignment: Alignment, ra: usize) ?[*]u8 {
        const self = cast(raw);
        const ptr = self.inner.rawAlloc(n, alignment, ra) orelse return null;
        self.record(0, n);
        return ptr;
    }
    fn free(raw: *anyopaque, buf: []u8, alignment: Alignment, ra: usize) void {
        const self = cast(raw);
        self.inner.rawFree(buf, alignment, ra);
        self.record(buf.len, 0);
    }
    fn resize(raw: *anyopaque, buf: []u8, alignment: Alignment, n: usize, ra: usize) bool {
        const self = cast(raw);
        if (!self.inner.rawResize(buf, alignment, n, ra)) return false;
        self.record(buf.len, n);
        return true;
    }
    fn remap(raw: *anyopaque, buf: []u8, alignment: Alignment, n: usize, ra: usize) ?[*]u8 {
        const self = cast(raw);
        const ptr = self.inner.rawRemap(buf, alignment, n, ra) orelse return null;
        self.record(buf.len, n);
        return ptr;
    }
};

pub const Mode = enum {
    default,
    wall_time,
    instructions,
    foreground_instructions,
    cycles,
    foreground_cycles,
    allocations,
    foreground_allocations,
    const names = [_][]const u8{ "wall-time", "instructions", "foreground-instructions", "cycles", "foreground-cycles", "allocations", "foreground-allocations" };
    pub fn parse(value: ?[]const u8) !Mode {
        const bytes = value orelse return .default;
        for (names, 1..) |name, i| if (std.mem.eql(u8, bytes, name)) return @fromBackingInt(@intCast(i));
        return error.InvalidBenchMeasurement;
    }
    pub fn label(self: Mode) []const u8 {
        return if (self == .default) "wall-time" else names[@backingInt(self) - 1];
    }
    pub fn fromEnv() !Mode {
        const key = "BENCH_MEASUREMENT";
        const value: ?[]const u8 = if (builtin.link_libc) blk: {
            break :blk if (std.c.getenv(key)) |ptr| std.mem.span(ptr) else null;
        } else if (builtin.is_test and std.process.Environ.Block == std.process.Environ.PosixBlock) std.testing.environ.getPosix(key) else null;
        return parse(value) catch |err| {
            std.debug.print("unsupported BENCH_MEASUREMENT '{s}', expected {s}\n", .{ value.?, "wall-time, instructions, foreground-instructions, cycles, foreground-cycles, allocations, foreground-allocations" });
            return err;
        };
    }
};

const Darwin = struct {
    // rusage_info_v4 begins with a UUID and 29 u64 fields before ri_instructions.
    const Usage = extern struct { uuid: [16]u8, preceding: [29]u64, instructions: u64, cycles: u64, trailing: [4]u64 };
    extern "c" fn proc_pid_rusage(pid: c_int, flavor: c_int, buffer: *Usage) c_int;
    extern "c" fn thread_selfcounts(kind: c_int, buffer: *[2]u64, len: usize) c_int;
};
pub const Hardware = struct {
    instructions: u64,
    cycles: u64,
    pub fn ipc(self: Hardware) ?f64 {
        return if (self.cycles == 0) null else @as(f64, @floatFromInt(self.instructions)) / @as(f64, @floatFromInt(self.cycles));
    }
    fn read(foreground: bool) ?Hardware {
        if (comptime builtin.os.tag != .macos or !builtin.link_libc) return null;
        if (foreground) {
            var result: [2]u64 = undefined;
            if (Darwin.thread_selfcounts(1, &result, @sizeOf(@TypeOf(result))) != 0) return null;
            return .{ .instructions = result[0], .cycles = result[1] };
        }
        var usage: Darwin.Usage = undefined;
        if (Darwin.proc_pid_rusage(std.c.getpid(), 4, &usage) != 0) return null;
        return .{ .instructions = usage.instructions, .cycles = usage.cycles };
    }
    fn delta(current: ?Hardware, before: ?Hardware) ?Hardware {
        const now = current orelse return null;
        const start = before orelse return null;
        return .{ .instructions = now.instructions -| start.instructions, .cycles = now.cycles -| start.cycles };
    }
};

pub const Resources = struct {
    /// RUSAGE_THREAD is unavailable on Darwin. A process total would include
    /// background activity and cannot stand in for a foreground measurement.
    foreground_context_switches: ?u64 = null,
    minor_page_faults: u64,
    fn read() ?Resources {
        if (comptime !builtin.link_libc or (builtin.os.tag != .macos and builtin.os.tag != .linux)) return null;
        var usage: std.c.rusage = undefined;
        if (std.c.getrusage(std.c.rusage.SELF, &usage) != 0) return null;
        const faults: u64 = @intCast(usage.minflt);
        const switches: ?u64 = if (builtin.os.tag == .linux and std.c.getrusage(std.c.rusage.THREAD, &usage) == 0) @intCast(usage.nvcsw) else null;
        return .{ .foreground_context_switches = switches, .minor_page_faults = faults };
    }
};

/// Totals for one measured sample. The report callback borrows group and
/// benchmark labels until it returns. Wall time remains available in all modes.
pub const MetricReport = struct {
    group: []const u8,
    name: []const u8,
    seed: u64,
    sample: usize,
    iterations: usize,
    mode: Mode,
    elapsed: std.Io.Duration,
    allocations: ?AllocationStats = null,
    foreground_allocations: ?AllocationStats = null,
    process: ?Hardware = null,
    foreground: ?Hardware = null,
    resources: ?Resources = null,
    pub fn primary(self: MetricReport) !u64 {
        return switch (self.mode) {
            .default, .wall_time => @intCast(self.elapsed.nanoseconds),
            .instructions => (self.process orelse return error.HardwareCounterUnavailable).instructions,
            .foreground_instructions => (self.foreground orelse return error.HardwareCounterUnavailable).instructions,
            .cycles => (self.process orelse return error.HardwareCounterUnavailable).cycles,
            .foreground_cycles => (self.foreground orelse return error.HardwareCounterUnavailable).cycles,
            .allocations => (self.allocations orelse return error.AllocationCounterUnavailable).allocations,
            .foreground_allocations => (self.foreground_allocations orelse return error.AllocationCounterUnavailable).allocations,
        };
    }
    pub fn foregroundShareOfInstructions(self: MetricReport) ?f64 {
        const total = (self.process orelse return null).instructions;
        if (total == 0) return null;
        const local = (self.foreground orelse return null).instructions;
        return @as(f64, @floatFromInt(local)) / @as(f64, @floatFromInt(total));
    }
    fn per(self: MetricReport, total: anytype) f64 {
        return @as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(self.iterations));
    }
    pub fn print(self: MetricReport) void {
        std.debug.print("{s}/{s}/seed-{d} sample {d} {d:.2} ns/iter {d} iterations", .{ self.group, self.name, self.seed, self.sample, self.per(self.elapsed.nanoseconds), self.iterations });
        if (self.mode != .default and self.mode != .wall_time) std.debug.print(" {d:.2} {s}/iter", .{ self.per(self.primary() catch unreachable), self.mode.label() });
        inline for (.{ "process", "foreground" }) |field| if (@field(self, field)) |hw| {
            std.debug.print(" {s} {d:.1} instructions, {d:.1} cycles, {?d:.2} IPC", .{ field, self.per(hw.instructions), self.per(hw.cycles), hw.ipc() });
        };
        if (self.foregroundShareOfInstructions()) |share| std.debug.print(" {d:.2}% foreground instructions", .{share * 100});
        if (self.resources) |r| {
            if (r.foreground_context_switches) |n| std.debug.print(" {d:.2} foreground context switches", .{self.per(n)});
            std.debug.print(" {d:.2} minor faults", .{self.per(r.minor_page_faults)});
        }
        if (self.allocations) |stats| std.debug.print(" {d:.2} allocations, {d:.2} bytes", .{ self.per(stats.allocations), self.per(stats.allocated_bytes) });
        if (self.foreground_allocations) |stats| std.debug.print(" {d:.2} foreground allocations", .{self.per(stats.allocations)});
        std.debug.print("\n", .{});
    }
};

pub const BenchMeasurement = struct {
    mode: Mode,
    counter: ?*const CountingAllocator,
    const Reading = struct {
        time: Timestamp,
        process: ?Hardware = null,
        foreground: ?Hardware = null,
        resources: ?Resources = null,
        allocations: ?AllocationStats = null,
        local: ?AllocationStats = null,
    };
    pub fn init(mode: Mode, counter: ?*const CountingAllocator) !BenchMeasurement {
        switch (mode) {
            .allocations, .foreground_allocations => if (counter == null) return error.AllocationCounterUnavailable,
            .instructions, .cycles => if (Hardware.read(false) == null) return error.HardwareCounterUnavailable,
            .foreground_instructions, .foreground_cycles => if (Hardware.read(true) == null) return error.HardwareCounterUnavailable,
            else => {},
        }
        return .{ .mode = mode, .counter = counter };
    }
    pub fn fromEnv(counter: ?*const CountingAllocator) !BenchMeasurement {
        return init(try Mode.fromEnv(), counter);
    }
    const Metric = enum { process, foreground, resources, allocations, local, time };
    fn capture(self: BenchMeasurement, io: std.Io, value: *Reading, metric: Metric) void {
        switch (metric) {
            .time => value.time = Timestamp.now(io, .awake),
            .resources => value.resources = Resources.read(),
            .process => value.process = Hardware.read(false),
            .foreground => value.foreground = Hardware.read(true),
            .allocations => if (self.counter) |counts| {
                value.allocations = counts.stats();
            },
            .local => if (self.counter) |counts| {
                value.local = counts.foregroundStats();
            },
        }
    }
    /// Nest the primary interval inside every secondary interval. Opening
    /// and closing a hardware counter can otherwise dominate a small sample.
    fn read(self: BenchMeasurement, io: std.Io, comptime edge: enum { start, end }) Reading {
        if (self.mode == .wall_time) return .{ .time = Timestamp.now(io, .awake) };
        const primary: Metric = switch (self.mode) {
            .instructions, .cycles => .process,
            .foreground_instructions, .foreground_cycles => .foreground,
            .allocations => .allocations,
            .foreground_allocations => .local,
            .default, .wall_time => .time,
        };
        var value = Reading{ .time = undefined };
        if (edge == .end) self.capture(io, &value, primary);
        const metrics = std.enums.values(Metric);
        inline for (0..metrics.len) |i| {
            const metric = metrics[if (edge == .start) i else metrics.len - 1 - i];
            if (metric != primary) self.capture(io, &value, metric);
        }
        if (edge == .start) self.capture(io, &value, primary);
        return value;
    }
    fn finish(self: BenchMeasurement, before: Reading, after: Reading, bench: *const Benchmark, name: []const u8, index: usize) !MetricReport {
        var result = MetricReport{ .name = name, .group = bench.group, .seed = bench.seed, .mode = self.mode, .iterations = bench.config.sample_size, .sample = index, .elapsed = before.time.durationTo(after.time), .process = Hardware.delta(after.process, before.process), .foreground = Hardware.delta(after.foreground, before.foreground) };
        if (after.allocations) |value| result.allocations = value.delta(before.allocations.?);
        if (after.local) |value| result.foreground_allocations = value.delta(before.local.?);
        if (after.resources) |v| if (before.resources) |old| {
            result.resources = .{
                .foreground_context_switches = if (v.foreground_context_switches != null and old.foreground_context_switches != null)
                    v.foreground_context_switches.? -| old.foreground_context_switches.?
                else
                    null,
                .minor_page_faults = v.minor_page_faults -| old.minor_page_faults,
            };
        };
        _ = try result.primary();
        return result;
    }
};

pub const Config = struct {
    iterations: u64 = 1,
    explicit_seeds: []const u64 = &.{},
    warm_up: usize = 1,
    samples: usize = 1,
    sample_size: usize = 1,
};

pub const Options = struct {
    backing_allocator: ?Allocator = null,
    count_allocations: bool = true,
    mode: ?Mode = null,
    environment: ?seeds.Environment = null,
    report_context: ?*anyopaque = null,
    report: ?*const fn (?*anyopaque, MetricReport) anyerror!void = null,
};

fn run(callback: anytype, args: anytype) !void {
    const value = invoke(callback, args);
    if (@typeInfo(@TypeOf(value)) == .error_union) try value else return value;
}

pub const Benchmark = struct {
    allocator: Allocator,
    io: std.Io,
    seed: u64,
    group: []const u8,
    config: Config,
    measurement: BenchMeasurement,
    options: Options,
    pub fn allocationStats(self: *const Benchmark) ?AllocationStats {
        return if (self.measurement.counter) |counter| counter.stats() else null;
    }
    /// Warm-up work and reporting run outside each measured interval.
    /// A callback takes no arguments. Pass a pointer to mutate captured state.
    pub fn measure(self: *Benchmark, name: []const u8, callback: anytype) !void {
        for (0..self.config.warm_up) |_| try run(callback, .{});
        for (0..self.config.samples) |i| {
            const start = self.measurement.read(self.io, .start);
            for (0..self.config.sample_size) |_| try run(callback, .{});
            const result = try self.measurement.finish(start, self.measurement.read(self.io, .end), self, name, i);
            if (self.options.report) |emit| try emit(self.options.report_context, result) else result.print();
        }
    }
};

/// The targets tuple is kept by value. Use pointers for stateful targets.
pub fn benchGroup(name: []const u8, config: Config, targets: anytype) Group(@TypeOf(targets)) {
    return .{ .name = name, .config = config, .targets = targets };
}
fn Group(comptime Targets: type) type {
    return struct {
        name: []const u8,
        config: Config,
        targets: Targets,
        fn execute(self: @This(), io: std.Io, a: Allocator, counter: ?*const CountingAllocator, options: Options) !void {
            if (self.config.samples == 0 or self.config.sample_size == 0) return error.EmptySample;
            const measurement = try BenchMeasurement.init(options.mode orelse try Mode.fromEnv(), counter);
            const plan = try seeds.Seeds.init(self.config.iterations, self.config.explicit_seeds, options.environment orelse try seeds.Environment.read());
            inline for (self.targets) |target| {
                var cases = plan;
                while (cases.next()) |seed| {
                    var bench = Benchmark{ .allocator = a, .io = io, .seed = seed, .group = self.name, .config = self.config, .measurement = measurement, .options = options };
                    errdefer std.debug.print("benchmark {s} failed, replay with SEED={d} ITERATIONS=1\n", .{ self.name, seed });
                    try run(target, .{&bench});
                }
            }
        }
    };
}

/// Run the supplied groups in order. Pass an explicit allocator to compare
/// different implementations, or disable counting to pass it through as-is.
pub fn benchMain(io: std.Io, options: Options, groups: anytype) !void {
    const a = options.backing_allocator orelse if (builtin.link_libc) std.heap.c_allocator else std.heap.smp_allocator;
    var wrapper = CountingAllocator.init(a);
    const counter = if (options.count_allocations) &wrapper else null;
    const allocator = if (counter) |counts| counts.allocator() else a;
    inline for (groups) |group| try group.execute(io, allocator, counter, options);
}

test "GPUI bench counting allocator records successful requests and replacements" {
    const t = std.testing;
    var wrapper = CountingAllocator.init(t.allocator);
    const a = wrapper.allocator();
    const buf = try a.alloc(u8, 64);
    const large = try a.realloc(buf, 4096);
    try t.expectEqual(4096, wrapper.stats().liveBytes());
    a.free(large);
    const result = wrapper.stats();
    try t.expectEqual(2, result.allocations);
    try t.expectEqual(4160, result.allocated_bytes);
    try t.expectEqual(0, result.liveBytes());
    try t.expectEqual(result, wrapper.foregroundStats());
    var empty: [0]u8 = .{};
    var fixed = std.heap.FixedBufferAllocator.init(&empty);
    var denied = CountingAllocator.init(fixed.allocator());
    try t.expectError(error.OutOfMemory, denied.allocator().alloc(u8, 16));
    try t.expectEqual(0, denied.stats().allocations);
}

test "GPUI bench distinguishes foreground allocation traffic from worker traffic" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const t = std.testing;
    var wrapper = CountingAllocator.init(t.allocator);
    const Worker = struct {
        fn allocate(a: Allocator) void {
            const buffer = a.alloc(u8, 42) catch return;
            a.free(buffer);
        }
    };
    const thread = try std.Thread.spawn(.{}, Worker.allocate, .{wrapper.allocator()});
    thread.join();
    try t.expectEqual(AllocationStats{ .allocations = 1, .allocated_bytes = 42, .freed_bytes = 42 }, wrapper.stats());
    try t.expectEqual(AllocationStats{}, wrapper.foregroundStats());
}

test "GPUI bench groups honor seeds, setup, samples, custom allocators and opt-out" {
    const t = std.testing;
    const Probe = struct {
        a: Allocator = undefined,
        reports: usize = 0,
        work: usize = 0,
        targets: usize = 0,
        fn sample(self: *@This()) !void {
            const buf = try self.a.alloc(u8, 8);
            defer self.a.free(buf);
            self.work += 1;
        }
        pub fn call(self: *@This(), bench: *Benchmark) !void {
            self.targets += 1;
            self.a = bench.allocator;
            const Self = @This();
            const Sample = struct {
                probe: *Self,
                pub fn call(s: *@This()) !void {
                    try s.probe.sample();
                }
            };
            var work = Sample{ .probe = self };
            try bench.measure("allocate", &work);
        }
        fn report(context: ?*anyopaque, result: MetricReport) !void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            try t.expectEqual(5 + self.reports / 2 % 2, result.seed);
            try t.expectEqual(self.reports % 2, result.sample);
            try t.expectEqual(3, result.iterations);
            try t.expectEqualStrings("fixture", result.group);
            switch (result.mode) {
                .allocations => {
                    try t.expectEqual(3, try result.primary());
                    try t.expectEqual(24, result.allocations.?.allocated_bytes);
                    try t.expectEqual(0, result.allocations.?.liveBytes());
                },
                .wall_time => try t.expect(result.allocations == null and result.process == null and result.resources == null),
                else => unreachable,
            }
            self.reports += 1;
        }
    };
    var probe = Probe{};
    const group = benchGroup("fixture", .{ .samples = 2, .sample_size = 3, .warm_up = 2, .explicit_seeds = &.{100} }, .{&probe});
    var options = Options{ .backing_allocator = t.allocator, .environment = .{ .seed = 5, .iterations = 2 }, .mode = .allocations, .report_context = &probe, .report = Probe.report };
    try benchMain(t.io, options, .{group});
    options.count_allocations = false;
    try t.expectError(error.AllocationCounterUnavailable, benchMain(t.io, options, .{group}));
    options.mode = .wall_time;
    try benchMain(t.io, options, .{ group, group });
    try t.expectEqual(6, probe.targets);
    try t.expectEqual(12, probe.reports);
    try t.expectEqual(48, probe.work);
}

test "GPUI bench measurement selection and platform counters" {
    const t = std.testing;
    try t.expectEqual(Mode.default, try Mode.parse(null));
    try t.expectError(error.InvalidBenchMeasurement, Mode.parse(""));
    try t.expectError(error.InvalidBenchMeasurement, Mode.parse("time"));
    for (Mode.names) |name| try t.expectEqualStrings(name, (try Mode.parse(name)).label());
    const measurement = try BenchMeasurement.init(.default, null);
    const before = measurement.read(t.io, .start);
    const after = measurement.read(t.io, .end);
    if (before.process) |counts| try t.expect(after.process.?.instructions >= counts.instructions);
    if (before.foreground) |counts| try t.expect(after.foreground.?.cycles >= counts.cycles);
    if (before.resources) |counts| try t.expect(after.resources.?.minor_page_faults >= counts.minor_page_faults);
    _ = try Mode.fromEnv();
    const Target = struct {
        fn callback() void {
            var sum: usize = 0;
            for (0..512) |i| {
                sum +%= i;
                std.mem.doNotOptimizeAway(sum);
            }
        }
        fn callBench(bench: *Benchmark) !void {
            try bench.measure("clock", callback);
        }
        fn validate(_: ?*anyopaque, result: MetricReport) !void {
            _ = try result.primary();
            if (builtin.os.tag == .macos) {
                if (result.resources) |r| try t.expect(r.foreground_context_switches == null);
            }
        }
    };
    const group = benchGroup("native", .{}, .{Target.callBench});
    try benchMain(t.io, .{ .mode = .default, .environment = .{} }, .{group});
    for ([_]Mode{ .instructions, .cycles, .foreground_instructions, .foreground_cycles }) |mode| {
        const available = switch (mode) {
            .instructions, .cycles => before.process != null,
            else => before.foreground != null,
        };
        const result = benchMain(t.io, .{ .mode = mode, .environment = .{}, .report = Target.validate }, .{group});
        if (available) try result else try t.expectError(error.HardwareCounterUnavailable, result);
    }
}
