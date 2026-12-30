//! Inline tests for the Apache-2.0 Zig rewrite of
//! crates/bench_metrics/src/bench_metrics.rs.
const std = @import("std");
const builtin = @import("builtin");
const m = @import("../bench_metrics.zig");
const t = std.testing;
const Atomic = std.atomic.Value(u64);

test "bench metrics allocation churn, alignment, rejected operations and zero live delta" {
    var storage: [2048]u8 = undefined;
    var backing = std.heap.FixedBufferAllocator.init(&storage);
    var counted = m.CountingAllocator.init(backing.allocator());
    defer counted.deinit();
    const a = counted.allocator();
    const start = m.allocationStats().?;
    const count = try m.AllocationCounter.init(.allocations, .calling_thread);
    const bytes = try m.AllocationCounter.init(.allocated_bytes, .process);
    const n = try count.start();
    const size = try bytes.start();
    const data = try a.alignedAlloc(u8, .@"64", 100);
    try t.expect(@intFromPtr(data.ptr) % 64 == 0);
    try t.expect(a.resize(data, 200));
    const replacement = a.remap(data.ptr[0..200], 40).?;
    try t.expect(!a.resize(replacement, 4096));
    try t.expect(a.remap(replacement, 4096) == null);
    try t.expectError(error.OutOfMemory, a.alloc(u8, 4096));
    try t.expectEqual(3, try count.end(n));
    try t.expectEqual(340, try bytes.end(size));
    try t.expectEqual(start.liveBytes() + 40, m.allocationStats().?.liveBytes());
    a.free(replacement);
    try t.expectEqual(start.liveBytes(), m.allocationStats().?.liveBytes());
    try t.expectEqual(start.freed_bytes + 340, m.allocationStats().?.freed_bytes);
}

fn allocateWorker(a: std.mem.Allocator) void {
    for (0..1000) |_| a.free(a.alloc(u8, 100) catch unreachable);
}
test "bench metrics concurrent shards and foreign frees exclude background allocations from calling thread" {
    var counted = m.CountingAllocator.init(t.allocator);
    defer counted.deinit();
    const local = try m.AllocationCounter.init(.allocated_bytes, .calling_thread);
    const process = try m.AllocationCounter.init(.allocations, .process);
    const start = m.allocationStats().?;
    const n = try process.start();
    const bytes = try local.start();
    const a = counted.allocator();
    const memory = try a.alloc(u8, 67);
    const worker = try std.Thread.spawn(.{}, allocateWorker, .{a});
    const release = try std.Thread.spawn(.{}, std.mem.Allocator.free, .{ a, memory });
    worker.join();
    release.join();
    try t.expectEqual(1001, try process.end(n));
    try t.expectEqual(67, try local.end(bytes));
    try t.expectEqual(start.liveBytes(), m.allocationStats().?.liveBytes());
}

test "bench metrics fractional count scales, throughput forms and machine units" {
    const f = m.CountFormatter.init("cycles");
    var v = [_]f64{ 2_500_000, 500_000 };
    try t.expectEqualStrings("M cycles", f.scaleValues(v[0], &v));
    try t.expectEqualSlices(f64, &.{ 2.5, 0.5 }, &v);
    try t.expectEqualStrings("cycles", f.scaleForMachines(&v));
    try t.expectEqualStrings("cycles", f.scaleValues(999, &v));
    try t.expectEqualStrings("K cycles", f.scaleValues(1000, &v));
    try t.expectEqualStrings("G cycles", f.scaleValues(1e9, &v));
    for ([_]m.Throughput{ .{ .bits = 2 }, .{ .bytes = 2 }, .{ .bytes_decimal = 2 }, .{ .elements = 2 }, .{ .elements_and_bytes = .{ .elements = 2, .bytes = 15 } } }, [_][]const u8{ "cycles/bit", "cycles/byte", "cycles/byte", "cycles/element", "cycles/element" }) |throughput, label| {
        v = .{ 10, 20 };
        try t.expectEqualStrings(label, f.scaleThroughputs(1, throughput, &v));
        try t.expectEqualSlices(f64, &.{ 5, 10 }, &v);
    }
    const wall = m.WallTime.init(t.io);
    v = .{ 1e9, 2e9 };
    try t.expectEqualStrings("KiB/s", wall.formatter().scaleThroughputs(1e9, .{ .bytes = 1024 }, &v));
    try t.expectEqualSlices(f64, &.{ 1, 0.5 }, &v);
}

const Work = struct {
    primary: Atomic = .init(0),
    secondary: Atomic = .init(0),
    amount: u64 = 11,

    pub fn call(self: *@This()) u64 {
        _ = self.primary.fetchAdd(1, .seq_cst);
        return self.secondary.fetchAdd(self.amount, .seq_cst);
    }
};

fn exerciseReport(a: std.mem.Allocator) !void {
    var work: Work = .{};
    var report = m.MetricReport.init(a);
    defer report.deinit();
    {
        var measurement = try m.BenchMeasurement.init(a, m.FakeCounter.init(&work.primary));
        defer measurement.deinit();
        measurement.named("primary ticks");
        try measurement.withSecondary("ticks", m.FakeCounter.init(&work.secondary));
        try measurement.withSecondary("again", m.FakeCounter.init(&work.secondary));
        try measurement.withRatio("ratio", "again", "ticks");
        try measurement.withRatio("per primary", "ticks", "primary ticks");
        try measurement.withRatio("missing", "ticks", "none");
        try t.expectError(error.MeasurementNotRunning, measurement.end());
        try measurement.start();
        try t.expectError(error.MeasurementAlreadyRunning, measurement.start());
        _ = work.primary.fetchAdd(5, .seq_cst);
        _ = work.secondary.fetchAdd(99, .seq_cst);
        try t.expectEqual(5, try measurement.end());
        try report.recordSample(0);
        try t.expect(report.isEmpty());
        var b = m.Bencher.init(&measurement, 19);
        for ([_]u64{ 11, 0, 29, 1 }) |amount| {
            work.amount = amount;
            _ = work.secondary.fetchAdd(1_000_000, .seq_cst);
            try report.iter(&b, &work);
            try t.expectEqual(1, b.perIteration().?);
        }
        try t.expectEqualStrings("ticks", measurement.formatter().units[0]);
    }
    try report.recordSample(1);
    try t.expectEqualSlices(f64, &.{ 11, 0, 29, 1 }, report.values("ticks").?);
    try t.expectEqualSlices(f64, &.{ 11, 0, 29, 1 }, report.values("per primary").?);
    try t.expectEqualSlices(f64, &.{ 1, 1, 1 }, report.values("ratio").?);
    try t.expect(report.values("missing") == null);
    var buf: [1024]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try report.write(&out, "  ");
    try t.expect(std.mem.indexOf(u8, out.buffered(), "  ticks per iteration: median 11.000 ticks (min 0.000, max 29.000, samples 4)") != null);
    try t.expect(std.mem.indexOf(u8, out.buffered(), "  ratio: median 1.000") != null);
}

test "bench metrics report normalizes, drops missing ratios, survives the measurement and cleans up every OOM" {
    try t.checkAllAllocationFailures(t.allocator, exerciseReport, .{});
}

test "bench metrics randomized batches use ratios of totals and discard stale work" {
    var rng = std.Random.DefaultPrng.init(91532);
    var work: Work = .{};
    var measure = try m.BenchMeasurement.init(t.allocator, m.FakeCounter.init(&work.primary));
    defer measure.deinit();
    try measure.withSecondary("sum", m.FakeCounter.init(&work.secondary));
    try measure.withRatio("rate", "sum", m.PRIMARY_METRIC_NAME);
    var report = m.MetricReport.init(t.allocator);
    defer report.deinit();
    for (0..100) |i| {
        try measure.start();
        _ = work.call();
        _ = try measure.end();
        report.discardPending();
        const n = rng.random().intRangeAtMost(u64, 1, 30);
        var numerator: u64 = 0;
        var denominator: u64 = 0;
        for (0..n) |_| {
            _ = work.call();
            try measure.start();
            const p = rng.random().intRangeAtMost(u64, 1, 100);
            const s = rng.random().int(u16);
            _ = work.primary.fetchAdd(p, .seq_cst);
            _ = work.secondary.fetchAdd(s, .seq_cst);
            try t.expectEqual(@as(f64, @floatFromInt(p)), try measure.end());
            numerator += s;
            denominator += p;
        }
        try report.recordSample(n);
        const sum: f64 = @floatFromInt(numerator);
        try t.expectEqual(sum / @as(f64, @floatFromInt(n)), report.values("sum").?[i]);
        try t.expectEqual(sum / @as(f64, @floatFromInt(denominator)), report.values("rate").?[i]);
    }
}

fn spin(n: usize) void {
    var sum: usize = 0;
    for (0..n) |v| {
        sum +%= v;
        std.mem.doNotOptimizeAway(sum);
    }
}
fn background(counter: *m.HardwareCounter, n: usize) !f64 {
    const start = try counter.start();
    const worker = try std.Thread.spawn(.{}, spin, .{n});
    worker.join();
    return counter.end(start);
}
test "bench metrics native CPU counters observe process work after open and isolate foreground" {
    for (std.meta.tags(m.HardwareEvent)) |event| {
        var process = m.HardwareCounter.init(t.allocator, t.io, event, .process) catch |err| {
            try t.expect(m.diagnostic(err).len > 0);
            if (builtin.os.tag == .macos and (event == .cycles or event == .instructions) and builtin.cpu.arch == .aarch64 and err != error.ProcessCountersUnavailable and err != error.CounterDidNotAdvance) return err;
            continue;
        };
        defer process.deinit();
        const idle = try background(&process, 0);
        const busy = try background(&process, 1_000_000);
        if (event != .instructions and event != .cycles) continue;
        try t.expect(busy > idle + 500_000);
        var foreground = m.HardwareCounter.init(t.allocator, t.io, event, .calling_thread) catch continue;
        defer foreground.deinit();
        var quiet: f64 = std.math.inf(f64);
        for (0..3) |_| quiet = @min(quiet, try background(&foreground, 1_000_000));
        const start = try foreground.start();
        spin(1_000_000);
        const own = try foreground.end(start);
        try t.expect(quiet < own / 2);
        std.debug.print(" {s} process worker {d:.0}, foreground worker {d:.0}, foreground local {d:.0}\n", .{ event.name(), busy, quiet, own });
    }
}

test "bench metrics getrusage and monotonic wall clock measure real work" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const faults = try m.ResourceCounter.init(.minor_page_faults, .process);
    const wall = m.WallTime.init(t.io);
    const now = wall.start();
    const start = try faults.start();
    const data = try std.heap.page_allocator.alloc(u8, 4 << 20);
    defer std.heap.page_allocator.free(data);
    @memset(data, 1);
    std.mem.doNotOptimizeAway(data);
    try t.expect(try faults.end(start) > 100);
    try t.expect(wall.end(now).nanoseconds > 0);
    if (builtin.os.tag == .linux) {
        const switches = try m.ResourceCounter.init(.voluntary_context_switches, .calling_thread);
        const before = try switches.start();
        for (0..5) |_| try std.Io.sleep(t.io, .fromMicroseconds(100), .awake);
        try t.expect(try switches.end(before) >= 5);
    } else try t.expectError(error.RusageThreadRequiresLinux, m.ResourceCounter.init(.voluntary_context_switches, .calling_thread));
}

test "bench metrics environment modes keep the requested primary and only skip optional counters" {
    const M = m.BenchMeasurement;
    try t.expectError(error.InvalidMeasurement, M.fromValue(t.allocator, t.io, "seconds"));
    try t.expectError(error.InvalidUnicode, M.fromValue(t.allocator, t.io, "\xff"));
    if (m.allocationStats() == null) try t.expectError(error.CountingAllocatorNotInstalled, M.fromValue(t.allocator, t.io, "allocations"));
    var alloc = m.CountingAllocator.init(t.allocator);
    defer alloc.deinit();
    var defaults = try M.fromEnv(t.allocator, t.io, .empty);
    defer defaults.deinit();
    try t.expect(defaults.secondaries.items.len >= 3);
    var work: Work = .{};
    for ([_][]const u8{ "wall-time", "allocations", "foreground-allocations", "instructions", "foreground-instructions", "cycles", "foreground-cycles" }, 0..) |selection, i| {
        var measure = M.fromValue(t.allocator, t.io, selection) catch |err| {
            if (i < 3 or err == error.OutOfMemory or err == error.InvalidMeasurement) return err;
            continue;
        };
        defer measure.deinit();
        var report = m.MetricReport.init(t.allocator);
        defer report.deinit();
        // A few atomic updates can finish within one monotonic clock
        // tick on Apple Silicon. Exercise a measurable interval even when
        // the primary measures allocations and reports a true zero.
        const iterations = 4096;
        const before = work.primary.load(.monotonic);
        var b = m.Bencher.init(&measure, iterations);
        try report.iter(&b, &work);
        try t.expectEqual(before + iterations, work.primary.load(.monotonic));
        try t.expectEqual(i == 0, report.isEmpty());
        if (i != 0) {
            try t.expect(report.values("wall time").?[0] > 0);
            try t.expect(report.values(measure.primary.name) == null);
        }
        if (i == 1 or i == 2) try t.expectEqual(0, b.total);
    }
}

test "bench metrics every counter unwinds in reverse order on failed reads without partial totals" {
    const State = struct {
        const Owner = @This();
        depth: usize = 0,
        fail_start: ?usize = null,
        fail_end: ?usize = null,
        const Counter = struct {
            state: *Owner,
            index: usize,
            pub fn start(self: @This()) !usize {
                try t.expectEqual(self.index, self.state.depth);
                if (self.state.fail_start == self.index) return error.StartFailed;
                self.state.depth += 1;
                return self.index;
            }
            pub fn end(self: @This(), before: usize) !f64 {
                try t.expectEqual(self.index, before);
                self.state.depth -= 1;
                try t.expectEqual(self.index, self.state.depth);
                if (self.state.fail_end == self.index) return error.EndFailed;
                return 1;
            }
            pub fn toF64(v: f64) f64 {
                return v;
            }
            pub fn formatter(_: @This()) m.CountFormatter {
                return .init("units");
            }
        };
        fn counter(self: *@This(), i: usize) Counter {
            return .{ .state = self, .index = i };
        }
    };
    var state = State{};
    var measure = try m.BenchMeasurement.init(t.allocator, state.counter(2));
    defer measure.deinit();
    try measure.withSecondary("outer", state.counter(0));
    try measure.withSecondary("middle", state.counter(1));
    try measure.start();
    _ = try measure.end();
    for (0..3) |index| {
        state.fail_start = index;
        try t.expectError(error.StartFailed, measure.start());
        try t.expectEqual(0, state.depth);
        state.fail_start = null;
        state.fail_end = index;
        try measure.start();
        try t.expectError(error.EndFailed, measure.end());
        try t.expectEqual(0, state.depth);
        state.fail_end = null;
    }
    try measure.start();
    _ = try measure.end();
    var report = m.MetricReport.init(t.allocator);
    defer report.deinit();
    try report.recordSample(1);
    try t.expectEqualSlices(f64, &.{2}, report.values("outer").?);
    try t.expectEqualSlices(f64, &.{2}, report.values("middle").?);
}

test "bench metrics sample workload" {
    const Job = struct {
        allocator: std.mem.Allocator,
        pub fn call(self: *@This()) !void {
            const data = try self.allocator.alloc(u8, 4096);
            defer self.allocator.free(data);
            @memset(data, 7);
            std.mem.doNotOptimizeAway(data);
        }
    };
    var counted = m.CountingAllocator.init(t.allocator);
    defer counted.deinit();
    var job = Job{ .allocator = counted.allocator() };
    var measurement = try m.BenchMeasurement.fromEnv(t.allocator, t.io, t.environ);
    defer measurement.deinit();
    var b = m.Bencher.init(&measurement, 32);
    var report = m.MetricReport.init(t.allocator);
    defer report.deinit();
    const before = m.allocationStats().?;
    for (0..5) |_| {
        try report.iter(&b, &job);
        if (std.mem.endsWith(u8, measurement.primary.name, "allocations")) try t.expectEqual(1, b.perIteration().?);
    }
    const after = m.allocationStats().?;
    try t.expectEqual(before.liveBytes(), after.liveBytes());
    try t.expectEqual(160, after.allocations - before.allocations);
    if (report.values("allocated bytes")) |values| try t.expectEqualSlices(f64, &@as([5]f64, @splat(4096)), values);
    var scaled = [_]f64{b.perIteration().?};
    const unit = measurement.formatter().scaleValues(scaled[0], &scaled);
    std.debug.print("4096-byte allocation, last sample {d:.3} {s} per iteration\n", .{ scaled[0], unit });
    report.print("  ");
}
