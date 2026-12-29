//! Zig rewrite under Apache-2.0 of crates/bench_metrics/src/bench_metrics.rs
//! in zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Pass a CountingAllocator's allocator into the workload before selecting
//! allocation metrics. Use BenchMeasurement.fromEnv(a, io, environ) or
//! construct a primary with init and add secondaries and ratios explicitly.
//! A Bencher borrows the measurement for one sample of N iterations.
//! MetricReport.iter runs a plain workload. Batched workloads can bracket
//! individual iterations with start/end, then call recordSample once.
//! Keep a measurement at a stable address on one thread after its first
//! start. Report values are borrowed until the report changes or is freed.
const std = @import("std");
const c = @import("bench_metrics/counters.zig");
const Allocator = std.mem.Allocator;
const String = []const u8;

pub const BENCH_MEASUREMENT_ENV_VAR = "BENCH_MEASUREMENT";
pub const PRIMARY_METRIC_NAME = "primary";
pub const MetricScope = c.MetricScope;
pub const CountFormatter = c.CountFormatter;
pub const Throughput = c.Throughput;
pub const HardwareEvent = c.HardwareEvent;
pub const HardwareCounter = c.HardwareCounter;
pub const ResourceMetric = c.ResourceMetric;
pub const ResourceCounter = c.ResourceCounter;
pub const AllocationMetric = c.AllocationMetric;
pub const AllocationCounter = c.AllocationCounter;
pub const AllocationStats = c.AllocationStats;
pub const allocationStats = c.allocationStats;
pub const CountingAllocator = c.CountingAllocator;
pub const WallTime = c.WallTime;
pub const FakeCounter = c.FakeCounter;

fn payload(comptime T: type) type {
    return if (@typeInfo(T) == .error_union) @typeInfo(T).error_union.payload else T;
}
fn unwrap(value: anytype) anyerror!payload(@TypeOf(value)) {
    return value;
}

fn drop(a: Allocator, ptr: anytype) void {
    const T = @TypeOf(ptr.*);
    if (@typeInfo(T) == .optional) {
        if (ptr.*) |*value| drop(a, value);
    } else if (comptime std.meta.hasFn(T, "deinit")) {
        if (@typeInfo(@TypeOf(T.deinit)).@"fn".param_types.len == 2) ptr.deinit(a) else ptr.deinit();
    }
}

/// A measurement supplies start(), end(snapshot), static toF64(value) and
/// formatter(). Both reads can fail. The owned counter may define deinit().
const Erased = struct {
    context: *anyopaque,
    begin: *const fn (*anyopaque) anyerror!void,
    finish: *const fn (*anyopaque) anyerror!f64,
    destroy: *const fn (*anyopaque, Allocator) void,
    formatter: CountFormatter,

    fn init(a: Allocator, counter: anytype) !Erased {
        const T = @TypeOf(counter);
        const Cell = struct {
            value: T,
            before: payload(@typeInfo(@TypeOf(T.start)).@"fn".return_type.?) = undefined,

            fn get(raw: *anyopaque) *@This() {
                return @ptrCast(@alignCast(raw));
            }
            fn begin(raw: *anyopaque) !void {
                const self = get(raw);
                self.before = try unwrap(self.value.start());
            }
            fn finish(raw: *anyopaque) !f64 {
                const self = get(raw);
                return T.toF64(try unwrap(self.value.end(self.before)));
            }
            fn destroy(raw: *anyopaque, alloc: Allocator) void {
                const self = get(raw);
                drop(alloc, &self.value);
                alloc.destroy(self);
            }
        };
        const cell = a.create(Cell) catch |err| {
            var owned = counter;
            drop(a, &owned);
            return err;
        };
        cell.* = .{ .value = counter };
        return .{ .context = cell, .begin = Cell.begin, .finish = Cell.finish, .destroy = Cell.destroy, .formatter = cell.value.formatter() };
    }
    fn deinit(self: Erased, a: Allocator) void {
        self.destroy(self.context, a);
    }
};

const Metric = struct {
    name: String,
    measurement: Erased,
    total: f64 = 0,
    last: f64 = 0,
};
const Ratio = struct { name: String, numerator: String, denominator: String };
threadlocal var active: ?*BenchMeasurement = null;

const choices = "wall-time, instructions, foreground-instructions, cycles, foreground-cycles, allocations, foreground-allocations";
pub fn diagnostic(err: anyerror) String {
    return switch (err) {
        error.InvalidMeasurement => "expected one of " ++ choices,
        error.InvalidUnicode => "BENCH_MEASUREMENT must be valid UTF-8",
        error.PerfPermissionDenied, error.PerfOpenFailed => "check CAP_PERFMON and /proc/sys/kernel/perf_event_paranoid for this benchmark",
        error.PerfEventUnavailable => "the CPU or Linux performance monitoring unit does not expose this event",
        error.HardwareCountersUnavailable => "hardware counters require Linux perf, macOS on Apple Silicon or Windows cycle counters",
        error.MacEventRequiresKperf => "macOS exposes only instructions and cycles without kperf",
        error.WindowsExposesOnlyCycles => "Windows exposes only cycles through QueryProcessCycleTime and QueryThreadCycleTime",
        error.ResourceCountersUnavailable => "resource counters require a platform with getrusage",
        error.CounterDidNotAdvance, error.ProcessCountersUnavailable, error.ThreadCountersUnavailable => "hardware counter unavailable or inactive on this CPU or virtual machine",
        error.RusageThreadRequiresLinux => "calling thread getrusage requires Linux RUSAGE_THREAD",
        error.CountingAllocatorNotInstalled => "initialize a CountingAllocator and pass its allocator into the benchmark",
        else => @errorName(err),
    };
}

/// One independent flag per static report label, shared across groups.
fn note(comptime name: String, err: anyerror) void {
    const Flag = struct {
        const key = name;
        var reported = std.atomic.Value(bool).init(false);
    };
    if (!Flag.reported.swap(true, .monotonic)) std.debug.print("benchmark metric \"{s}\" unavailable on this machine: {s}\n", .{ Flag.key, diagnostic(err) });
}

pub const BenchMeasurement = struct {
    a: Allocator,
    primary: Metric,
    secondaries: std.ArrayList(Metric) = .empty,
    ratios: std.ArrayList(Ratio) = .empty,
    running: bool = false,
    sealed: bool = false,

    pub const add = c.add;
    pub const zero = c.zero;
    pub const toF64 = c.toF64;

    /// Takes ownership of the counter, including on allocation failure.
    pub fn init(a: Allocator, primary: anytype) !BenchMeasurement {
        return .{ .a = a, .primary = .{ .name = PRIMARY_METRIC_NAME, .measurement = try .init(a, primary) } };
    }
    pub fn deinit(self: *BenchMeasurement) void {
        if (self.running) _ = self.end() catch {};
        if (active == self) active = null;
        self.primary.measurement.deinit(self.a);
        for (self.secondaries.items) |m| m.measurement.deinit(self.a);
        self.secondaries.deinit(self.a);
        self.ratios.deinit(self.a);
        self.* = undefined;
    }
    /// Names must outlive this measurement. Reports own copies of labels.
    pub fn named(self: *BenchMeasurement, name: String) void {
        std.debug.assert(!self.sealed);
        self.primary.name = name;
    }
    /// Takes ownership, including on failure. Configure before the first start.
    pub fn withSecondary(self: *BenchMeasurement, name: String, counter: anytype) !void {
        const measurement = try Erased.init(self.a, counter);
        errdefer measurement.deinit(self.a);
        if (self.sealed) return error.MeasurementAlreadyStarted;
        try self.secondaries.append(self.a, .{ .name = name, .measurement = measurement });
    }
    pub fn withRatio(self: *BenchMeasurement, name: String, numerator: String, denominator: String) !void {
        if (self.sealed) return error.MeasurementAlreadyStarted;
        try self.ratios.append(self.a, .{ .name = name, .numerator = numerator, .denominator = denominator });
    }
    pub fn formatter(self: *const BenchMeasurement) CountFormatter {
        return self.primary.measurement.formatter;
    }
    /// Read secondaries outside the primary interval. Reverse the order on
    /// exit to keep every measurement nested, even for a one-iteration batch.
    pub fn start(self: *BenchMeasurement) !void {
        if (self.running or (active != null and active.?.running)) return error.MeasurementAlreadyRunning;
        self.sealed = true;
        const previous = active;
        active = self;
        self.running = true;
        var started: usize = 0;
        errdefer {
            self.finishSecondaries(started) catch {};
            self.running = false;
            active = previous;
        }
        for (self.secondaries.items) |m| {
            try m.measurement.begin(m.measurement.context);
            started += 1;
        }
        try self.primary.measurement.begin(self.primary.measurement.context);
    }
    fn finishSecondaries(self: *BenchMeasurement, started: usize) !void {
        var failure: ?anyerror = null;
        var i = started;
        while (i != 0) {
            i -= 1;
            const m = &self.secondaries.items[i];
            m.last = m.measurement.finish(m.measurement.context) catch |err| {
                if (failure == null) failure = err;
                continue;
            };
        }
        if (failure) |err| return err;
    }
    pub fn end(self: *BenchMeasurement) !f64 {
        if (!self.running or active != self) return error.MeasurementNotRunning;
        defer self.running = false;
        const first = self.primary.measurement;
        const value = first.finish(first.context) catch |err| {
            self.finishSecondaries(self.secondaries.items.len) catch {};
            return err;
        };
        try self.finishSecondaries(self.secondaries.items.len);
        // A failing read cannot leave a partially committed set of totals.
        self.primary.total += value;
        for (self.secondaries.items) |*m| m.total += m.last;
        return value;
    }
    pub fn discardPending(self: *BenchMeasurement) void {
        self.primary.total = 0;
        for (self.secondaries.items) |*m| m.total = 0;
    }
    fn totalNamed(self: *const BenchMeasurement, name: String) ?f64 {
        if (std.mem.eql(u8, name, self.primary.name)) return self.primary.total;
        for (self.secondaries.items) |m| if (std.mem.eql(u8, name, m.name)) return m.total;
        return null;
    }

    /// Reads just BENCH_MEASUREMENT from the supplied process environment.
    pub fn fromEnv(a: Allocator, io: std.Io, environ: std.process.Environ) !BenchMeasurement {
        if (comptime std.process.Environ.Block == std.process.Environ.PosixBlock)
            return fromValue(a, io, environ.getPosix(BENCH_MEASUREMENT_ENV_VAR));
        const value = environ.getAlloc(a, BENCH_MEASUREMENT_ENV_VAR) catch |err| switch (err) {
            error.EnvironmentVariableMissing => return fromValue(a, io, null),
            else => return err,
        };
        defer a.free(value);
        return fromValue(a, io, value);
    }
    pub fn fromEnvOrExit(a: Allocator, io: std.Io, environ: std.process.Environ) BenchMeasurement {
        return fromEnv(a, io, environ) catch |err| {
            std.debug.print("failed to select benchmark measurement ({t}): {s}\n", .{ err, diagnostic(err) });
            std.process.exit(2);
        };
    }
    /// null selects wall time with all available default secondaries.
    /// Explicit wall-time selects wall time alone.
    pub fn fromValue(a: Allocator, io: std.Io, selection: ?String) !BenchMeasurement {
        if (selection) |value| {
            if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidUnicode;
            if (std.mem.eql(u8, value, "wall-time")) return init(a, WallTime.init(io));
            inline for (.{ MetricScope.process, MetricScope.calling_thread }) |scope| {
                const prefix = if (scope == .process) "" else "foreground-";
                inline for (.{ "instructions", "cycles", "allocations" }) |name| {
                    if (std.mem.eql(u8, value, prefix ++ name)) {
                        var self = if (comptime std.mem.eql(u8, name, "allocations"))
                            try init(a, try AllocationCounter.init(.allocations, scope))
                        else
                            try init(a, try HardwareCounter.init(a, io, @field(HardwareEvent, name), scope));
                        errdefer self.deinit();
                        self.named((if (scope == .process) "" else "foreground ") ++ name);
                        try self.defaults(io, !std.mem.eql(u8, name, "allocations"));
                        try self.withSecondary("wall time", WallTime.init(io));
                        return self;
                    }
                }
            }
            return error.InvalidMeasurement;
        }
        var self = try init(a, WallTime.init(io));
        errdefer self.deinit();
        try self.defaults(io, false);
        return self;
    }
    fn defaults(self: *BenchMeasurement, io: std.Io, hardware_primary: bool) !void {
        const hw = hardware_primary or probe: {
            var probe = HardwareCounter.init(self.a, io, .cycles, .process) catch |err| {
                if (err == error.OutOfMemory) return err;
                note("hardware counters", err);
                break :probe false;
            };
            probe.deinit();
            break :probe true;
        };
        if (hw) {
            inline for (.{ HardwareEvent.instructions, HardwareEvent.cycles, HardwareEvent.branch_misses, HardwareEvent.cache_misses }) |event| {
                inline for (.{ MetricScope.process, MetricScope.calling_thread }) |scope| {
                    if (scope == .process or event == .instructions or event == .cycles) {
                        const name = comptime (if (scope == .process) "" else "foreground ") ++ event.unit();
                        try self.optional(name, name, HardwareCounter, .{ self.a, io, event, scope });
                    }
                }
            }
            try self.withRatio("IPC", "instructions", "cycles");
            try self.withRatio("foreground share of instructions", "foreground instructions", "instructions");
        }
        try self.optional("foreground context switches", "foreground context switches", ResourceCounter, .{ .voluntary_context_switches, .calling_thread });
        try self.optional("page faults", "page faults", ResourceCounter, .{ .minor_page_faults, .process });
        try self.optional("allocations", "heap allocations", AllocationCounter, .{ .allocations, .process });
        try self.optional("foreground allocations", "heap allocations", AllocationCounter, .{ .allocations, .calling_thread });
        try self.optional("allocated bytes", "heap allocations", AllocationCounter, .{ .allocated_bytes, .process });
    }
    fn optional(self: *BenchMeasurement, comptime name: String, comptime label: String, comptime T: type, args: anytype) !void {
        if (std.mem.eql(u8, self.primary.name, name)) return;
        const counter = @call(.auto, T.init, args) catch |err| {
            if (@as(anyerror, err) == error.OutOfMemory) return error.OutOfMemory;
            note(label, err);
            return;
        };
        try self.withSecondary(name, counter);
    }
};

/// Driver for one caller-selected sample. Calibration and the choice of
/// sample sizes belong to the outer benchmark runner. Each call to finish
/// commits one interval, so per-iteration batches and a single loop agree.
pub const Bencher = struct {
    measurement: *BenchMeasurement,
    iterations: u64,
    total: f64 = 0,
    busy: bool = false,

    pub fn init(measurement: *BenchMeasurement, iterations: u64) Bencher {
        return .{ .measurement = measurement, .iterations = iterations };
    }
    pub fn beginSample(self: *Bencher) !void {
        if (self.busy or self.measurement.running) return error.MeasurementAlreadyRunning;
        self.busy = true;
        self.total = 0;
        self.measurement.discardPending();
    }
    pub fn abortSample(self: *Bencher) void {
        if (self.measurement.running) _ = self.measurement.end() catch {};
        self.measurement.discardPending();
        self.total = 0;
        self.busy = false;
    }
    pub fn start(self: *Bencher) !void {
        try self.measurement.start();
    }
    pub fn finish(self: *Bencher) !void {
        self.total += try self.measurement.end();
    }
    pub fn finishSample(self: *Bencher, report: *MetricReport) !void {
        if (!self.busy or self.measurement.running) return error.InvalidSampleState;
        try report.recordSampleFor(self.measurement, self.iterations);
        self.busy = false;
    }
    pub fn perIteration(self: Bencher) ?f64 {
        return if (self.iterations == 0) null else self.total / @as(f64, @floatFromInt(self.iterations));
    }
};

const Series = struct {
    name: String,
    formatter: ?CountFormatter,
    values: std.ArrayList(f64) = .empty,
    checkpoint: usize = 0,

    fn deinit(self: *Series, a: Allocator) void {
        a.free(self.name);
        self.values.deinit(a);
    }
};

pub const MetricReport = struct {
    a: Allocator,
    samples: std.ArrayList(Series) = .empty,

    pub fn init(a: Allocator) MetricReport {
        return .{ .a = a };
    }
    pub fn deinit(self: *MetricReport) void {
        for (self.samples.items) |*s| s.deinit(self.a);
        self.samples.deinit(self.a);
        self.* = undefined;
    }
    pub fn isEmpty(self: *const MetricReport) bool {
        return self.samples.items.len == 0;
    }
    pub fn values(self: *const MetricReport, name: String) ?[]const f64 {
        for (self.samples.items) |s| if (std.mem.eql(u8, name, s.name)) return s.values.items;
        return null;
    }
    fn push(self: *MetricReport, name: String, formatter: ?CountFormatter, value: f64) !void {
        for (self.samples.items) |*s| {
            if (std.mem.eql(u8, s.name, name)) return s.values.append(self.a, value);
        }
        var series = Series{ .name = try self.a.dupe(u8, name), .formatter = formatter };
        errdefer series.deinit(self.a);
        try series.values.append(self.a, value);
        try self.samples.append(self.a, series);
    }
    pub fn recordSample(self: *MetricReport, iterations: u64) !void {
        try self.recordSampleFor(active orelse return, iterations);
    }
    /// Committing a sample is atomic with respect to allocation failure.
    /// A failed commit preserves totals for retry. Zero iterations drains them.
    pub fn recordSampleFor(self: *MetricReport, measurement: *BenchMeasurement, iterations: u64) !void {
        if (measurement.running) return error.MeasurementAlreadyRunning;
        if (iterations == 0) return measurement.discardPending();
        const previous = self.samples.items.len;
        for (self.samples.items) |*s| s.checkpoint = s.values.items.len;
        errdefer {
            for (self.samples.items[previous..]) |*s| s.deinit(self.a);
            self.samples.shrinkRetainingCapacity(previous);
            for (self.samples.items) |*s| s.values.shrinkRetainingCapacity(s.checkpoint);
        }
        for (measurement.secondaries.items) |m| try self.push(m.name, m.measurement.formatter, m.total / @as(f64, @floatFromInt(iterations)));
        for (measurement.ratios.items) |ratio| {
            const n = measurement.totalNamed(ratio.numerator) orelse continue;
            const d = measurement.totalNamed(ratio.denominator) orelse continue;
            if (d > 0) try self.push(ratio.name, null, n / d);
        }
        measurement.discardPending();
    }
    pub fn discardPending(_: *MetricReport) void {
        if (active) |m| m.discardPending();
    }
    /// Accepts an ordinary function or a borrowed object with call(). Results
    /// are destroyed inside the timed loop, using the report's allocator for
    /// destructors that take one.
    pub fn iter(self: *MetricReport, b: *Bencher, routine: anytype) !void {
        try b.beginSample();
        errdefer b.abortSample();
        if (b.iterations != 0) {
            try b.start();
            for (0..b.iterations) |_| {
                const R = @TypeOf(routine);
                const T = if (@typeInfo(R) == .pointer) @typeInfo(R).pointer.child else R;
                var output = try unwrap(if (comptime std.meta.hasFn(T, "call")) routine.call() else routine());
                std.mem.doNotOptimizeAway(&output);
                drop(self.a, &output);
            }
            try b.finish();
        }
        try b.finishSample(self);
    }
    pub fn print(self: *const MetricReport, indent: String) void {
        var buffer: [1024]u8 = undefined;
        const stderr = std.debug.lockStderr(&buffer);
        defer std.debug.unlockStderr();
        self.write(&stderr.file_writer.interface, indent) catch return;
    }
    fn less(_: void, a: f64, b: f64) bool {
        // Match total_cmp, including signed zero and NaNs.
        const x: i64 = @bitCast(a);
        const y: i64 = @bitCast(b);
        const mask = std.math.maxInt(i64);
        return (x ^ ((x >> 63) & mask)) < (y ^ ((y >> 63) & mask));
    }
    pub fn write(self: *const MetricReport, writer: *std.Io.Writer, indent: String) !void {
        for (self.samples.items) |s| {
            const sorted = try self.a.dupe(f64, s.values.items);
            defer self.a.free(sorted);
            std.mem.sort(f64, sorted, {}, less);
            var scaled = [_]f64{ sorted[sorted.len / 2], sorted[0], sorted[sorted.len - 1] };
            if (s.formatter) |formatter| {
                const unit = formatter.scaleValues(scaled[0], &scaled);
                try writer.print("{s}{s} per iteration: median {d:.3} {s}", .{ indent, s.name, scaled[0], unit });
            } else try writer.print("{s}{s}: median {d:.3}", .{ indent, s.name, scaled[0] });
            try writer.print(" (min {d:.3}, max {d:.3}, samples {d})\n", .{ scaled[1], scaled[2], sorted.len });
        }
    }
};

test {
    _ = @import("bench_metrics/perf.zig");
    _ = @import("bench_metrics/tests.zig");
}
