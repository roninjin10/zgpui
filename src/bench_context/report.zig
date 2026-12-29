//! Benchmark traces and histograms. Zig rewrite under Apache-2.0 of
//! crates/gpui/src/app/bench_context.rs at 8033604e6b36.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Duration = std.Io.Duration;
const Writer = std.Io.Writer;
const p = @import("../profiler.zig");
const journal = p.journal;
const Histogram = p.Histogram;
const GpuStats = @import("../platform_types.zig").GpuStats;
const MetricReport = @import("../bench_metrics.zig").MetricReport;
const nanos = @import("../profiler/common.zig").nanos;

pub const DEFAULT_FPS: u64 = 120;

pub const ForegroundWorkSummary = struct {
    count: u64,
    total: Duration,
    max: Duration,
    p50: Duration,
    p90: Duration,
    p95: Duration,
    p99: Duration,
    frame_budget_overruns_total: u64,
    frame_budget_overruns_max: u64,
};

/// GPU invocation counts are deterministic and must retain all 64 bits.
pub const ExactCounts = struct {
    total: u128 = 0,
    samples: u64 = 0,
    min: u64 = 0,
    max: u64 = 0,

    pub fn record(self: *ExactCounts, value: u64) void {
        self.min = if (self.samples == 0) value else @min(self.min, value);
        self.max = @max(self.max, value);
        self.total += value;
        self.samples += 1;
    }
    pub fn mean(self: ExactCounts) ?f64 {
        if (self.samples == 0) return null;
        return @as(f64, @floatFromInt(self.total)) / @as(f64, @floatFromInt(self.samples));
    }
};

pub const WindowFrameSnapshot = struct {
    dirty_to_draw: Histogram = .{},
    draw: Histogram = .{},
    present_interval: Histogram = .{},
    gpu_frame_time: Histogram = .{},
    gpu_vertex_invocations: ExactCounts = .{},
    gpu_fragment_invocations: ExactCounts = .{},
    invalidations_per_frame: Histogram = .{},
    foreground_work: Histogram = .{},
    total_foreground_nanos: u96 = 0,
    lost_journal_entries: u64 = 0,

    const histograms = .{ "dirty_to_draw", "draw", "present_interval", "gpu_frame_time", "invalidations_per_frame", "foreground_work" };
    fn deinit(self: *WindowFrameSnapshot, a: Allocator) void {
        inline for (histograms) |name| @field(self, name).deinit(a);
    }
    pub fn isEmpty(self: *const WindowFrameSnapshot) bool {
        inline for (histograms) |name| if (!@field(self, name).isEmpty()) return false;
        return self.gpu_vertex_invocations.samples == 0 and self.gpu_fragment_invocations.samples == 0 and self.lost_journal_entries == 0;
    }
};

/// A report can be reused across calibration and measured samples. Pass it
/// by pointer to each fresh context. Histograms use GPUI's three-digit HDR
/// buckets while the foreground total is accumulated without rounding.
pub const BenchReport = struct {
    allocator: Allocator,
    frame_snapshot: WindowFrameSnapshot = .{},
    metric_report: MetricReport,
    frame_budget_nanos: u128,

    pub fn init(a: Allocator) BenchReport {
        return withFps(a, DEFAULT_FPS) catch unreachable;
    }
    pub fn withFps(a: Allocator, fps: u64) !BenchReport {
        if (fps == 0) return error.InvalidFrameRate;
        return withFrameBudgetNanos(a, std.time.ns_per_s / fps);
    }
    pub fn withFrameBudgetNanos(a: Allocator, budget: u128) !BenchReport {
        if (budget == 0) return error.InvalidFrameBudget;
        return .{ .allocator = a, .metric_report = .init(a), .frame_budget_nanos = budget };
    }
    pub fn deinit(self: *BenchReport) void {
        self.frame_snapshot.deinit(self.allocator);
        self.metric_report.deinit();
        self.* = undefined;
    }
    pub fn metrics(self: *BenchReport) *MetricReport {
        return &self.metric_report;
    }
    pub fn recordGpuStats(self: *BenchReport, stats: GpuStats) !void {
        const snapshot = &self.frame_snapshot;
        for (stats.frame_times) |time| try snapshot.gpu_frame_time.record(self.allocator, nanos(time));
        for (stats.vertex_shader_invocations) |value| snapshot.gpu_vertex_invocations.record(value);
        for (stats.fragment_shader_invocations) |value| snapshot.gpu_fragment_invocations.record(value);
    }
    pub fn recordFrameTimings(self: *BenchReport, events: []const p.FrameEvent) !void {
        const s = &self.frame_snapshot;
        for (events) |event| switch (event) {
            .draw => |timing| {
                try s.draw.record(self.allocator, nanos(timing.drawDuration()));
                if (timing.dirtyToDrawDuration()) |d| try s.dirty_to_draw.record(self.allocator, nanos(d));
                if (timing.invalidations != 0) try s.invalidations_per_frame.record(self.allocator, timing.invalidations);
            },
            .present => |timing| if (timing.animation_interval) |d| try s.present_interval.record(self.allocator, nanos(d)),
        };
    }
    pub fn recordForegroundEvents(self: *BenchReport, events: []const journal.ForegroundEvent) !void {
        for (events) |*event| {
            const value = nanos(switch (event.*) {
                .draw, .present => continue,
                .small_polls => |flush| flush.summary.total,
                else => event.duration(),
            });
            try self.frame_snapshot.foreground_work.record(self.allocator, value);
            self.frame_snapshot.total_foreground_nanos +|= value;
        }
    }
    pub fn budgetOverruns(self: *const BenchReport, duration: Duration) u64 {
        const n = nanos(duration);
        return @intCast((@as(u128, n) -| 1) / self.frame_budget_nanos);
    }
    fn totalOverruns(self: *const BenchReport, histogram: Histogram) u64 {
        var sum: u64 = 0;
        for (histogram.counts, 0..) |count, index| {
            if (count == 0) continue;
            // The histogram stores 1024 sub-buckets per doubling after
            // 2048. HDR's recorded iterator yields the upper bucket edge.
            const shift: u6 = @intCast((index >> 10) -| 1);
            const low = @as(u64, index - (@as(usize, shift) << 10)) << shift;
            const high = low | ((@as(u64, 1) << shift) - 1);
            sum +|= count *| self.budgetOverruns(.fromNanoseconds(high));
        }
        return sum;
    }
    pub fn foregroundWork(self: *const BenchReport) ?ForegroundWorkSummary {
        const h = self.frame_snapshot.foreground_work;
        if (h.isEmpty()) return null;
        const longest = Duration.fromNanoseconds(h.max());
        return .{
            .count = h.len(),
            .total = .fromNanoseconds(std.math.lossyCast(i96, self.frame_snapshot.total_foreground_nanos)),
            .max = longest,
            .p50 = .fromNanoseconds(h.valueAtQuantile(0.50)),
            .p90 = .fromNanoseconds(h.valueAtQuantile(0.90)),
            .p95 = .fromNanoseconds(h.valueAtQuantile(0.95)),
            .p99 = .fromNanoseconds(h.valueAtQuantile(0.99)),
            .frame_budget_overruns_total = self.totalOverruns(h),
            .frame_budget_overruns_max = self.budgetOverruns(longest),
        };
    }
    pub fn print(self: *const BenchReport, name: []const u8) void {
        var buf: [2048]u8 = undefined;
        const stderr = std.debug.lockStderr(&buf);
        defer std.debug.unlockStderr();
        self.write(&stderr.file_writer.interface, name) catch return;
    }
    pub fn write(self: *const BenchReport, w: *Writer, name: []const u8) !void {
        const s = &self.frame_snapshot;
        if (s.isEmpty() and self.metric_report.isEmpty()) return;
        try w.print("GPUI bench report (all observed iterations): {s}\n  note: includes any warmup and calibration samples\n", .{name});
        try self.metric_report.write(w, "  ");
        inline for (.{ s.dirty_to_draw, s.draw, s.present_interval, s.gpu_frame_time }, .{ "window dirty-to-draw", "window draw", "window present interval", "GPU frame time" }) |h, label| {
            if (!h.isEmpty()) {
                try w.writeAll("  " ++ label ++ ":\n");
                try self.writeHistogram(w, h);
            }
        }
        inline for (.{ s.gpu_vertex_invocations, s.gpu_fragment_invocations }, .{ "vertex", "fragment" }) |counts, label| {
            if (counts.mean()) |mean| try w.print("  GPU " ++ label ++ " shader invocations per frame: mean {d:.1}, min {d}, max {d}\n", .{ mean, counts.min, counts.max });
        }
        const invalidations = s.invalidations_per_frame;
        if (!invalidations.isEmpty()) try w.print("  invalidations per frame: mean {d:.2}, max {d}\n", .{ invalidations.mean(), invalidations.max() });
        if (s.lost_journal_entries != 0) try w.print("  warning: {d} foreground journal entries lost\n", .{s.lost_journal_entries});
        if (!s.foreground_work.isEmpty()) {
            try w.writeAll("  foreground executor work (task polls, actions, input dispatch):\n    note: excludes window draw/present, reported separately above\n");
            try w.print("    total: {d:.3}ms\n", .{ms(s.total_foreground_nanos)});
            try self.writeHistogram(w, s.foreground_work);
        }
    }
    fn ms(ns: anytype) f64 {
        return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
    }
    fn writeHistogram(self: *const BenchReport, w: *Writer, h: Histogram) !void {
        try w.print("    samples: {d}\n    mean: {d:.3}ms\n", .{ h.len(), ms(std.math.lossyCast(u64, h.mean())) });
        inline for (.{ 50, 90, 95, 99 }) |q| {
            try w.print("    p{d}: {d:.3}ms\n", .{ q, ms(h.valueAtQuantile(@as(f64, q) / 100)) });
        }
        try w.print("    max: {d:.3}ms\n    frame budget overruns total: {d}\n    frame budget overruns max: {d}\n", .{ ms(h.max()), self.totalOverruns(h), self.budgetOverruns(.fromNanoseconds(h.max())) });
    }
};

/// Both cursors are established after setup. Always deinit, including if
/// measurement, collection, or a callback fails. Finish ends the trace
/// before aggregation and destruction of user-owned outputs.
pub const TraceScope = struct {
    frames: p.FrameTimingCollector,
    events: journal.ForegroundJournalCollector,
    guard: p.TraceGuard,

    pub fn start(stream: journal.ForegroundJournal) TraceScope {
        const guard = p.traceScope();
        return .{ .frames = .forCurrentThread(), .events = stream.collector(), .guard = guard };
    }
    pub fn deinit(self: *TraceScope) void {
        self.guard.deinit();
        self.events.deinit();
        self.* = undefined;
    }
    pub fn finish(self: *TraceScope, report: *BenchReport) !void {
        const a = report.allocator;
        const frames = try self.frames.collectUnseen(a);
        defer a.free(frames);
        var entries = try self.events.collectUnseen(a);
        defer entries.deinit(a);
        self.guard.deinit();
        try report.recordFrameTimings(frames);
        report.frame_snapshot.lost_journal_entries +|= entries.lost;
        for (entries.entries) |*entry| if (entry.* == .event) try report.recordForegroundEvents((&entry.event)[0..1]);
    }
};
