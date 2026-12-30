//! Timing and result adapter for the Zig rewrite under Apache-2.0 of
//! crates/gpui_platform/benches/randomized_element_tree.rs at 8033604e6b36.
//! BenchAppContext owns interval boundaries, including the separate intervals
//! of a batched sample. Wrapping its calls in Benchmark.measure would charge
//! application creation, setup frames and fixture destruction to the workload.
const std = @import("std");
const bench = @import("../../bench.zig");
const metrics = @import("../../bench_metrics.zig");
const bc = @import("../../bench_context.zig");
const String = []const u8;

pub const warm_up: std.Io.Duration = .fromMilliseconds(500);
pub const measurement_time: std.Io.Duration = .fromSeconds(1);
pub const sample_count = 20;

/// Criterion's automatic sampling. Linear samples contain d, 2d, ... Nd
/// iterations. With expensive iterations use equal samples to avoid a long run.
pub const Plan = struct {
    step: u64,
    linear: bool,
    pub fn init(elapsed: std.Io.Duration, iterations: u64, samples: usize, duration: std.Io.Duration) Plan {
        const mean = @as(f64, @floatFromInt(@max(1, elapsed.nanoseconds))) / @as(f64, @floatFromInt(iterations));
        const n: f64 = @floatFromInt(samples);
        const target: f64 = @floatFromInt(duration.nanoseconds);
        const triangular = n * (n + 1) / 2;
        const step = @max(1, @ceil(target / mean / triangular));
        if (step * triangular * mean > 2 * target) {
            return .{ .step = @intFromFloat(@max(1, @ceil(target / mean / n))), .linear = false };
        }
        return .{ .step = @intFromFloat(step), .linear = true };
    }
    pub fn size(self: Plan, sample: usize) u64 {
        return if (self.linear) self.step * (sample + 1) else self.step;
    }
};

/// Read the same allocator that benchMain threaded through the app. A single
/// adapter handles both primary and secondary allocation counts without
/// wrapping each allocation twice.
const Traffic = struct {
    counter: *const bench.CountingAllocator,
    foreground: bool,

    pub fn start(self: Traffic) bench.AllocationStats {
        return if (self.foreground) self.counter.foregroundStats() else self.counter.stats();
    }
    pub fn end(self: Traffic, before: bench.AllocationStats) f64 {
        return @floatFromInt(self.start().delta(before).allocations);
    }
    pub fn toF64(value: f64) f64 {
        return value;
    }
    pub fn formatter(_: Traffic) metrics.CountFormatter {
        return .init("allocations");
    }
};

/// The report callback also receives allocated and freed byte totals. Retain
/// exact integer deltas across all timed intervals in a batch.
pub const Bytes = struct {
    process: bench.AllocationStats = .{},
    foreground: bench.AllocationStats = .{},

    fn add(total: *bench.AllocationStats, delta: bench.AllocationStats) void {
        total.allocations +%= delta.allocations;
        total.allocated_bytes +%= delta.allocated_bytes;
        total.freed_bytes +%= delta.freed_bytes;
    }

    const Counter = struct {
        source: *const bench.CountingAllocator,
        sums: *Bytes,
        pub fn start(self: Counter) Bytes {
            return .{ .process = self.source.stats(), .foreground = self.source.foregroundStats() };
        }
        pub fn end(self: Counter, before: Bytes) f64 {
            const after = self.start();
            const delta = after.process.delta(before.process);
            add(&self.sums.process, delta);
            add(&self.sums.foreground, after.foreground.delta(before.foreground));
            return @floatFromInt(delta.allocated_bytes);
        }
        pub fn toF64(value: f64) f64 {
            return value;
        }
        pub fn formatter(_: Counter) metrics.CountFormatter {
            return .init("bytes");
        }
    };
};

fn metricName(mode: bench.Mode) String {
    return switch (mode) {
        .default, .wall_time => "wall time",
        .foreground_instructions => "foreground instructions",
        .foreground_cycles => "foreground cycles",
        .foreground_allocations => "foreground allocations",
        else => @tagName(mode),
    };
}

fn hardware(b: *bench.Benchmark, mode: bench.Mode) !metrics.HardwareCounter {
    const event: metrics.HardwareEvent = switch (mode) {
        .instructions, .foreground_instructions => .instructions,
        .cycles, .foreground_cycles => .cycles,
        else => unreachable,
    };
    return .init(b.allocator, b.io, event, if (mode == .instructions or mode == .cycles) .process else .calling_thread);
}

/// Use the native metric counters and the foreground journal from
/// BenchAppContext. Only an explicitly requested primary is mandatory.
pub fn measurement(b: *bench.Benchmark, sums: *Bytes) !metrics.BenchMeasurement {
    const a = b.allocator;
    const mode = b.measurement.mode;
    const wall = metrics.WallTime.init(b.io);
    var m = switch (mode) {
        .wall_time, .default => try metrics.BenchMeasurement.init(a, wall),
        .allocations, .foreground_allocations => try metrics.BenchMeasurement.init(a, Traffic{ .counter = b.measurement.counter orelse return error.AllocationCounterUnavailable, .foreground = mode == .foreground_allocations }),
        else => try metrics.BenchMeasurement.init(a, try hardware(b, mode)),
    };
    errdefer m.deinit();
    m.named(metricName(mode));
    if (mode == .wall_time) return m;
    for ([_]bench.Mode{ .instructions, .foreground_instructions, .cycles, .foreground_cycles }) |which| {
        if (mode == which) continue;
        const counter = hardware(b, which) catch |err| {
            if (err == error.OutOfMemory) return err;
            continue;
        };
        try m.withSecondary(metricName(which), counter);
    }
    try m.withRatio("IPC", "instructions", "cycles");
    try m.withRatio("foreground share of instructions", "foreground instructions", "instructions");
    if (metrics.ResourceCounter.init(.voluntary_context_switches, .calling_thread)) |counter| try m.withSecondary("foreground context switches", counter) else |_| {}
    if (metrics.ResourceCounter.init(.minor_page_faults, .process)) |counter| try m.withSecondary("page faults", counter) else |_| {}
    if (b.measurement.counter) |counter| {
        try m.withSecondary("allocated bytes", Bytes.Counter{ .source = counter, .sums = sums });
        for ([_]bench.Mode{ .allocations, .foreground_allocations }) |which| {
            if (which != mode) try m.withSecondary(metricName(which), Traffic{ .counter = counter, .foreground = which == .foreground_allocations });
        }
    }
    if (mode != .default) try m.withSecondary("wall time", wall);
    return m;
}

const Sample = struct {
    mode: bench.Mode,
    bencher: *const bc.Bencher,
    metrics: *const metrics.MetricReport,

    fn total(self: Sample, name: String) ?u64 {
        // The Bencher keeps the primary total. The secondary series are
        // normalized per iteration by MetricReport.recordSampleFor.
        if (std.mem.eql(u8, name, metricName(self.mode))) return @intFromFloat(@round(self.bencher.total));
        const values = self.metrics.values(name) orelse return null;
        return @intFromFloat(@round(values[values.len - 1] * @as(f64, @floatFromInt(self.bencher.iterations))));
    }
    fn cpu(self: Sample, comptime prefix: String) ?bench.Hardware {
        return .{ .instructions = self.total(prefix ++ "instructions") orelse return null, .cycles = self.total(prefix ++ "cycles") orelse return null };
    }
};

pub fn result(b: *bench.Benchmark, bencher: *const bc.Bencher, report: *bc.BenchReport, sums: Bytes, name: String, index: usize) !bench.MetricReport {
    const sample = Sample{ .mode = b.measurement.mode, .bencher = bencher, .metrics = report.metrics() };
    var out = bench.MetricReport{
        .group = b.group,
        .name = name,
        .seed = b.seed,
        .sample = index,
        .mode = b.measurement.mode,
        .iterations = @intCast(bencher.iterations),
        .elapsed = .fromNanoseconds(sample.total("wall time") orelse return error.MissingWallTime),
        .process = sample.cpu(""),
        .foreground = sample.cpu("foreground "),
    };
    if (sample.total("page faults")) |faults| out.resources = .{ .minor_page_faults = faults, .foreground_context_switches = sample.total("foreground context switches") };
    if (out.mode != .wall_time and b.measurement.counter != null) {
        out.allocations = sums.process;
        out.foreground_allocations = sums.foreground;
        if (out.mode == .allocations) out.allocations.?.allocations = sample.total("allocations").?;
        if (out.mode == .foreground_allocations) out.foreground_allocations.?.allocations = sample.total("foreground allocations").?;
    }
    _ = try out.primary();
    return out;
}

test "tree workload calibration covers fast linear and expensive flat samples" {
    const t = std.testing;
    const fast = Plan.init(.fromMilliseconds(500), 500, sample_count, measurement_time);
    try t.expect(fast.linear);
    try t.expectEqual(5, fast.size(0));
    try t.expectEqual(100, fast.size(19));
    const slow = Plan.init(.fromMilliseconds(500), 1, sample_count, measurement_time);
    try t.expect(!slow.linear);
    try t.expectEqual(1, slow.size(19));
}
