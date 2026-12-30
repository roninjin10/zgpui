//! Frame sampling for the Zig rewrite under Apache-2.0 of
//! crates/gpui_macros/src/bench.rs and crates/gpui_platform/benches/
//! {realistic_ui,dashboard_table,inspector_render}.rs in zed-industries/gpui
//! at 8033604e6b36262fd4548998ff5d0091d824ff37.
//! Each call to the routine owns a fresh application. The worker pool,
//! measurement and frame histograms survive calibration and all samples.
const std = @import("std");
const builtin = @import("builtin");
const bench = @import("../../bench.zig");
const metrics = @import("../../bench_metrics.zig");
const context = @import("../../bench_context.zig");
const Duration = std.Io.Duration;
const Text = switch (builtin.os.tag) {
    .macos, .ios => @import("../../apple_text.zig").AppleTextSystem,
    .linux, .freebsd => @import("../../linux_text.zig").LinuxTextSystem,
    .windows => @import("../../windows_text.zig").DirectWriteTextSystem,
    else => void,
};

pub const Config = struct {
    samples: usize,
    warm_up: Duration,
    measurement: Duration,
    fps: u64 = context.DEFAULT_FPS,
    /// Fixed counts for smoke tests, bypassing calibration.
    fixed: ?usize = null,
};

// Use the allocator installed by benchMain. A second counting allocator
// would count instrumenting the first and impose extra atomics per request.
const Counts = struct {
    source: *const bench.CountingAllocator,
    result: *bench.MetricReport,
    field: enum { process, foreground, bytes },
    pub fn start(self: Counts) bench.AllocationStats {
        return if (self.field == .foreground) self.source.foregroundStats() else self.source.stats();
    }
    pub fn end(self: Counts, before: bench.AllocationStats) u64 {
        const delta = self.start().delta(before);
        switch (self.field) {
            .process => self.result.allocations = delta,
            .foreground => self.result.foreground_allocations = delta,
            .bytes => return delta.allocated_bytes,
        }
        return delta.allocations;
    }
    pub fn formatter(self: Counts) metrics.CountFormatter {
        return if (self.field == .bytes) .init("bytes") else .init("allocations");
    }
    pub fn toF64(v: u64) f64 {
        return @floatFromInt(v);
    }
};

fn measurement(b: *bench.Benchmark, result: *bench.MetricReport) !metrics.BenchMeasurement {
    const a = b.allocator;
    const mode = result.mode;
    const counter = b.measurement.counter;
    var m = switch (mode) {
        .default, .wall_time => try metrics.BenchMeasurement.init(a, metrics.WallTime.init(b.io)),
        .allocations, .foreground_allocations => try metrics.BenchMeasurement.init(a, Counts{
            .source = counter orelse return error.AllocationCounterUnavailable,
            .result = result,
            .field = if (mode == .allocations) .process else .foreground,
        }),
        else => blk: {
            const instructions = mode == .instructions or mode == .foreground_instructions;
            const process = mode == .instructions or mode == .cycles;
            const hw = try metrics.HardwareCounter.init(a, b.io, if (instructions) .instructions else .cycles, if (process) .process else .calling_thread);
            break :blk try metrics.BenchMeasurement.init(a, hw);
        },
    };
    errdefer m.deinit();
    if (mode == .wall_time) return m;
    m.named(switch (mode) {
        .default, .wall_time => "wall time",
        .foreground_cycles => "foreground cycles",
        .foreground_instructions => "foreground instructions",
        .foreground_allocations => "foreground allocations",
        else => @tagName(mode),
    });
    inline for (.{ metrics.MetricScope.process, metrics.MetricScope.calling_thread }) |scope| {
        inline for (.{ metrics.HardwareEvent.instructions, metrics.HardwareEvent.cycles }) |event| {
            const name = comptime (if (scope == .process) "" else "foreground ") ++ @tagName(event);
            const primary = comptime @field(bench.Mode, (if (scope == .process) "" else "foreground_") ++ @tagName(event));
            if (mode != primary) {
                if (metrics.HardwareCounter.init(a, b.io, event, scope)) |hw| {
                    try m.withSecondary(name, hw);
                } else |err| if (@as(anyerror, err) == error.OutOfMemory) return error.OutOfMemory;
            }
        }
    }
    if (builtin.os.tag == .linux) {
        inline for (.{ metrics.HardwareEvent.branch_misses, metrics.HardwareEvent.cache_misses }) |event| {
            if (metrics.HardwareCounter.init(a, b.io, event, .process)) |hw| {
                try m.withSecondary(event.unit(), hw);
            } else |err| if (@as(anyerror, err) == error.OutOfMemory) return error.OutOfMemory;
        }
    }
    try m.withRatio("IPC", "instructions", "cycles");
    try m.withRatio("foreground share of instructions", "foreground instructions", "instructions");
    if (metrics.ResourceCounter.init(.voluntary_context_switches, .calling_thread)) |r| try m.withSecondary("foreground context switches", r) else |_| {}
    if (metrics.ResourceCounter.init(.minor_page_faults, .process)) |r| try m.withSecondary("page faults", r) else |_| {}
    if (counter) |source| {
        if (mode != .allocations) try m.withSecondary("allocations", Counts{ .source = source, .result = result, .field = .process });
        if (mode != .foreground_allocations) try m.withSecondary("foreground allocations", Counts{ .source = source, .result = result, .field = .foreground });
        try m.withSecondary("allocated bytes", Counts{ .source = source, .result = result, .field = .bytes });
    }
    if (mode != .default) try m.withSecondary("wall time", metrics.WallTime.init(b.io));
    return m;
}

fn total(r: *const metrics.MetricReport, name: []const u8, n: usize) ?u64 {
    const values = r.values(name) orelse return null;
    return @intFromFloat(@round(values[values.len - 1] * @as(f64, @floatFromInt(n))));
}
fn finish(result: *bench.MetricReport, b: context.Bencher, report: *const context.BenchReport) void {
    const r = &report.metric_report;
    const n = result.iterations;
    const value: u64 = @intFromFloat(b.total);
    result.elapsed = .fromNanoseconds(total(r, "wall time", n) orelse value);
    inline for (.{ "process", "foreground" }, .{ "", "foreground " }, .{ bench.Mode.instructions, bench.Mode.foreground_instructions }, .{ bench.Mode.cycles, bench.Mode.foreground_cycles }) |field, prefix, ins, cyc| {
        const instructions = if (result.mode == ins) value else total(r, prefix ++ "instructions", n);
        const cycles = if (result.mode == cyc) value else total(r, prefix ++ "cycles", n);
        if (instructions != null and cycles != null) @field(result, field) = .{ .instructions = instructions.?, .cycles = cycles.? };
    }
    if (total(r, "page faults", n)) |faults| result.resources = .{ .minor_page_faults = faults, .foreground_context_switches = total(r, "foreground context switches", n) };
}

/// Criterion's auto mode uses increasing batches unless the minimum
/// triangular series would take more than twice the requested duration.
fn iterations(cfg: Config, mean: u128, index: usize) usize {
    if (cfg.fixed) |n| return n;
    const target: u128 = @intCast(cfg.measurement.nanoseconds);
    const triangle = cfg.samples * (cfg.samples + 1) / 2;
    if (mean * triangle > target * 2) {
        const batch = std.math.divCeil(u128, target, mean * cfg.samples) catch unreachable;
        return @intCast(@max(1, batch));
    }
    const increment = std.math.divCeil(u128, target, mean * triangle) catch unreachable;
    return @intCast(@max(1, increment) * (index + 1));
}

const Renderer = @import("../../platform.zig").PlatformHeadlessRenderer;
const Factory = @import("../../test_platform.zig").RendererFactory;
/// Keep this owner pinned while BenchPlatform borrows its text system and
/// renderer factory. A new TestPlatform and Application are built per batch.
pub const Runtime = struct {
    text: Text,
    platform: context.BenchPlatform,
    installed_fonts: bool,

    pub fn init(self: *Runtime, b: *bench.Benchmark) !void {
        const a = b.allocator;
        self.text = switch (builtin.os.tag) {
            .macos, .ios => .init(a, b.io),
            .linux, .freebsd => try .init(a, b.io, "IBM Plex Sans"),
            .windows => try .init(a, b.io),
            else => return error.UnsupportedPlatform,
        };
        errdefer self.text.deinit();
        self.installed_fonts = false;
        var factory: Factory = switch (builtin.os.tag) {
            .macos, .ios => try context.metalRendererFactory(a),
            else => .{ .context = self, .create = open },
        };
        errdefer factory.deinit();
        self.platform = try context.BenchPlatform.init(a, b.io, .{
            .text_system = self.text.platform(),
            .renderer_factory = factory,
            .workers = if (builtin.is_test) 2 else 0,
        });
    }

    pub fn deinit(self: *Runtime) void {
        self.platform.deinit();
        if (Text != void) self.text.deinit();
        self.* = undefined;
    }

    fn open(raw: *anyopaque) !?Renderer {
        const self: *Runtime = @ptrCast(@alignCast(raw));
        const a = self.platform.allocator();
        switch (builtin.os.tag) {
            .linux, .freebsd => {
                const library: ?[*:0]const u8 = if (builtin.link_libc) std.c.getenv("ZGPUI_WGPU_LIBRARY") else null;
                const gpu = @import("../../wgpu.zig").WgpuHeadlessRenderer.open(a, if (library) |path| .{ .library_path = std.mem.span(path) } else .{}) catch |err| {
                    if (library == null and @as(anyerror, err) == error.FileNotFound) return error.NoWgpuLibrary;
                    return err;
                };
                errdefer gpu.deinit();
                return try gpu.intoPlatform();
            },
            .windows => {
                var gpu = try @import("../../d3d11.zig").D3D11HeadlessRenderer.init(a);
                errdefer gpu.deinit();
                gpu.measure = true;
                return try Renderer.initOwned(a, gpu);
            },
            else => return error.UnsupportedPlatform,
        }
    }

    /// Use the app context's internal timer. Timing execute itself would
    /// include font loading, window creation, scene checks and shutdown.
    pub fn runCase(self: *Runtime, b: *bench.Benchmark, cfg: Config, name: []const u8, routine: anytype) !void {
        var buf: [160]u8 = undefined;
        const label = try std.fmt.bufPrint(&buf, "{s}/{s}", .{ b.group, name });
        errdefer std.debug.print("failed {s}\n", .{label});
        var result = bench.MetricReport{
            .group = b.group,
            .name = name,
            .mode = b.measurement.mode,
            .seed = b.seed,
            .sample = 0,
            .iterations = 1,
            .elapsed = .zero,
        };
        var m = try measurement(b, &result);
        defer m.deinit();
        var report = try context.BenchReport.withFps(b.allocator, cfg.fps);
        defer report.deinit();

        var warmed: u128 = 0;
        var frames: usize = 0;
        var sample: usize = 0;
        while (sample < cfg.samples) {
            // Doubling the last batch gives 1, 2, 4, ... warm-up frames.
            const warming = warmed < cfg.warm_up.nanoseconds;
            const n = if (warming) frames + 1 else iterations(cfg, @max(1, warmed / @max(frames, 1)), sample);
            result.sample = sample;
            result.iterations = n;
            var bencher = context.Bencher.init(&m, n);
            var cx = try context.BenchAppContext.initWithPlatformAndReport(&self.platform, @tagName(routine), &bencher, &report);
            errdefer cx.teardown() catch {};
            // The group's backend retains registered faces across fresh apps.
            // Adding the same files again invalidates native family lookups
            // and retains duplicate copies until the group ends.
            try routine.execute(&cx, name, !self.installed_fonts);
            self.installed_fonts = true;
            try cx.teardown();
            finish(&result, bencher, &report);
            _ = try result.primary();
            if (warming) {
                frames += n;
                warmed += @intCast(@max(1, result.elapsed.nanoseconds));
            } else {
                if (b.options.report) |emit| try emit(b.options.report_context, result) else result.print();
                sample += 1;
            }
        }
        if (b.options.report == null) report.print(label);
    }
};

test "real benchmark auto sampling uses linear and slow-frame batches" {
    const cfg = Config{ .samples = 10, .warm_up = .fromMilliseconds(500), .measurement = .fromSeconds(2) };
    try std.testing.expectEqual(37, iterations(cfg, 1_000_000, 0));
    try std.testing.expectEqual(370, iterations(cfg, 1_000_000, 9));
    try std.testing.expectEqual(2, iterations(cfg, 100_000_000, 9));
    try std.testing.expectEqual(2, iterations(cfg, 150_000_000, 3));
    try std.testing.expectEqual(1, iterations(cfg, 500_000_000, 0));
}

test "real benchmark allocation intervals exclude setup and report storage" {
    const t = std.testing;
    var counter = bench.CountingAllocator.init(t.allocator);
    const a = counter.allocator();
    var result = bench.MetricReport{
        .group = "DashboardTable",
        .name = "frame/refresh-30",
        .seed = 0,
        .sample = 0,
        .iterations = 2,
        .mode = .allocations,
        .elapsed = .zero,
    };
    {
        var m = try metrics.BenchMeasurement.init(a, Counts{ .source = &counter, .result = &result, .field = .process });
        defer m.deinit();
        try m.withSecondary("foreground allocations", Counts{ .source = &counter, .result = &result, .field = .foreground });
        try m.withSecondary("allocated bytes", Counts{ .source = &counter, .result = &result, .field = .bytes });
        try m.withSecondary("wall time", metrics.WallTime.init(t.io));
        var report = try context.BenchReport.withFps(a, 144);
        defer report.deinit();
        var sample = context.Bencher.init(&m, result.iterations);
        try sample.beginSample();
        errdefer sample.abortSample();
        const setup = try a.alloc(u8, 256);
        defer a.free(setup);
        try sample.start();
        for (0..result.iterations) |_| {
            const work = try a.alloc(u8, 33);
            a.free(work);
        }
        try sample.finish();
        try sample.finishSample(report.metrics());
        finish(&result, sample, &report);
        try t.expectEqual(2, try result.primary());
        try t.expectEqual(bench.AllocationStats{ .allocations = 2, .allocated_bytes = 66, .freed_bytes = 66 }, result.allocations.?);
        try t.expectEqual(result.allocations.?, result.foreground_allocations.?);
        try t.expectEqual(@as(f64, 33), report.metrics().values("allocated bytes").?[0]);
    }
    try t.expectEqual(0, counter.stats().liveBytes());
}
