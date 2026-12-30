//! Sample driver for crates/gpui_platform/benches and crates/gpui_renderer_wgpu/benches.
//! Zig rewrite under Apache-2.0 of GPUI's bench groups and gpui_macros/src/bench.rs.
//! Use bench.zig for group dispatch and allocation accounting. Bencher brackets
//! only the timed work, including disjoint intervals in a single task sample.
const std = @import("std");
const builtin = @import("builtin");
const bench = @import("../../bench.zig");
const ctx = @import("../../bench_context.zig");
const metrics = @import("../../bench_metrics.zig");
const platform = @import("../../platform.zig");
const RendererFactory = @import("../../test_platform.zig").RendererFactory;
const Allocator = std.mem.Allocator;
const Duration = std.Io.Duration;
const String = []const u8;
const os = builtin.os.tag;
pub const NativeText = switch (os) {
    .macos, .ios => @import("../../apple_text.zig").Backend,
    .windows => @import("../../windows_text.zig").Backend,
    else => @import("../../linux_text.zig").Backend,
};

pub fn initText(a: Allocator, io: std.Io) !NativeText {
    return switch (os) {
        .macos, .ios => .init(a, io),
        .windows => .init(a, io),
        .linux, .freebsd => .init(a, io, "IBM Plex Sans"),
        else => error.UnsupportedPlatform,
    };
}

/// A substring of the full Criterion label. Listing runs no fixture setup.
/// Smoke runs one real iteration, without calibration. A null filter selects all.
pub const Selection = struct {
    filter: ?String = null,
    smoke: bool = false,
    renderer: enum { auto, required, cpu } = .auto,
    /// Called with a borrowed label, in upstream iteration order.
    list: ?*const fn (?*anyopaque, String) anyerror!void = null,
    list_context: ?*anyopaque = null,
    /// Called once per measured case with Options.report_context. Both
    /// arguments are borrowed. Includes calibration, as in GPUI's report.
    summary: ?*const fn (?*anyopaque, String, *const ctx.BenchReport) anyerror!void = null,
};

pub const Timing = struct {
    samples: usize = 100,
    warm_up: Duration = .fromSeconds(3),
    measurement: Duration = .fromSeconds(5),
};

pub const Suite = struct {
    selection: Selection,
    environment: @import("../../seeds.zig").Environment,
    matched: usize = 0,
    skipped: usize = 0,
};

/// Dispatched by benchGroup. Platform resources live inside call
/// because the allocator borrowed from benchMain is scoped to that call.
pub const Target = struct {
    suite: *Suite,
    timing: Timing,
    execute: *const fn (*Runner) anyerror!void,

    pub fn call(self: Target, b: *bench.Benchmark) !void {
        var runner = Runner{ .suite = self.suite, .timing = self.timing, .b = b, .a = b.allocator };
        defer runner.deinit();
        try self.execute(&runner);
    }
};

fn createRenderer(raw: *anyopaque) !?platform.PlatformHeadlessRenderer {
    const a: *Allocator = @ptrCast(@alignCast(raw));
    switch (os) {
        .linux, .freebsd => {
            const renderer = try @import("../../wgpu.zig").WgpuHeadlessRenderer.open(a.*, .{});
            errdefer renderer.deinit();
            return try renderer.intoPlatform();
        },
        .windows => {
            var renderer = try @import("../../d3d11.zig").D3D11HeadlessRenderer.init(a.*);
            errdefer renderer.deinit();
            renderer.measure = true;
            return try platform.PlatformHeadlessRenderer.initOwned(a.*, renderer);
        },
        else => return error.UnsupportedPlatform,
    }
}

pub const Runner = struct {
    suite: *Suite,
    timing: Timing,
    b: *bench.Benchmark,
    a: Allocator,
    text: ?NativeText = null,
    shared: ?ctx.BenchPlatform = null,
    label: [256]u8 = undefined,

    fn deinit(self: *Runner) void {
        if (self.shared) |*shared| shared.deinit();
        if (self.text) |*text| text.deinit();
    }
    fn factory(self: *Runner) !?RendererFactory {
        if (self.suite.selection.renderer == .cpu) return null;
        var value: RendererFactory = switch (os) {
            .macos, .ios => try ctx.metalRendererFactory(self.a),
            .linux, .freebsd, .windows => .{ .context = &self.a, .create = createRenderer },
            else => return error.UnsupportedPlatform,
        };
        errdefer value.deinit();
        // Probe once, so device absence cannot turn a submitted frame into
        // an unlabelled CPU-only measurement. Propagate rendering errors.
        var probe = value.open() catch |err| switch (err) {
            error.NoMetalDevice, error.FileNotFound, error.NoGpuAdapters, error.NoUsableAdapter, error.NativeLibraryUnavailable, error.DlOpenFailed => {
                if (self.suite.selection.renderer == .required) return err;
                std.debug.print("{s} offscreen renderer unavailable ({t}), using TestPlatform CPU scenes\n", .{ self.b.group, err });
                value.deinit();
                return null;
            },
            else => return err,
        };
        if (probe) |*renderer| renderer.deinit() else return error.RendererUnavailable;
        return value;
    }
    fn appPlatform(self: *Runner) !*ctx.BenchPlatform {
        if (self.shared == null) {
            self.text = try initText(self.a, self.b.io);
            var renderer = try self.factory();
            errdefer if (renderer) |*f| f.deinit();
            self.shared = try .init(self.a, self.b.io, .{
                .text_system = self.text.?.platform(),
                .renderer_factory = renderer,
                .workers = if (self.suite.selection.smoke) 2 else 0,
            });
        }
        return &self.shared.?;
    }
    pub fn fullName(self: *Runner, name: String) !String {
        return std.fmt.bufPrint(&self.label, "{s}/{s}", .{ self.b.group, name });
    }
    pub fn selected(self: *Runner, name: String) !bool {
        const selection = self.suite.selection;
        const full = try self.fullName(name);
        if (selection.filter) |filter| if (std.mem.indexOf(u8, full, filter) == null) return false;
        self.suite.matched += 1;
        if (selection.list) |visit| {
            try visit(selection.list_context, full);
            return false;
        }
        return true;
    }
    pub fn requireRelease(self: *Runner) !void {
        if (builtin.mode == .debug and !self.suite.selection.smoke) return error.UseReleaseFast;
    }
    /// Fresh Application and TestPlatform per invocation, shared renderer
    /// factory, dispatcher and native text system across invocations.
    pub fn app(self: *Runner, name: String, job: anytype) !void {
        const Sample = struct {
            shared: *ctx.BenchPlatform,
            work: @TypeOf(job),
            pub fn sample(s: *@This(), bencher: *ctx.Bencher, report: *ctx.BenchReport) !void {
                var cx = try ctx.BenchAppContext.initWithPlatformAndReport(s.shared, s.work.benchmark_name, bencher, report);
                errdefer cx.teardown() catch {};
                try s.work.sample(&cx);
                try cx.teardown();
            }
        };
        var sample = Sample{ .shared = try self.appPlatform(), .work = job };
        try self.measure(name, 1, &sample);
    }
    /// Exponentially increasing calibration batches, followed by linear
    /// samples when possible and flat sampling for expensive workloads.
    pub fn measure(self: *Runner, name: String, units: usize, job: anytype) !void {
        const label = try self.fullName(name);
        errdefer std.debug.print("failed benchmark {s}\n", .{label});
        var m = try measurement(self.b);
        defer m.deinit();
        var report = ctx.BenchReport.init(self.a);
        defer report.deinit();
        const smoke = self.suite.selection.smoke;
        const samples = if (smoke) 1 else self.timing.samples;
        var step: u64 = 1;
        var linear = false;
        if (!smoke) {
            var iterations: u64 = 1;
            var total: u64 = 0;
            const timer = metrics.WallTime.init(self.b.io);
            const start = timer.start();
            while (true) {
                var bencher = ctx.Bencher.init(&m, iterations);
                try job.sample(&bencher, &report);
                total += iterations;
                const elapsed = timer.end(start);
                if (elapsed.nanoseconds >= self.timing.warm_up.nanoseconds) {
                    const budget = @as(u128, total) * @as(u128, @intCast(self.timing.measurement.nanoseconds));
                    const ns: u128 = @intCast(elapsed.nanoseconds);
                    const triangular = samples * (samples + 1) / 2;
                    linear = budget >= ns * triangular;
                    const divisor = ns * (if (linear) triangular else samples);
                    step = @intCast((budget + divisor - 1) / divisor);
                    break;
                }
                iterations *= 2;
            }
        }
        for (0..samples) |i| {
            var bencher = ctx.Bencher.init(&m, step * (if (linear) i + 1 else 1));
            try job.sample(&bencher, &report);
            const result = try sampleResult(self.b, name, i, &bencher, report.metrics(), units);
            if (self.b.options.report) |emit| {
                try emit(self.b.options.report_context, result);
            } else {
                const n: f64 = @floatFromInt(result.iterations);
                const ns: f64 = @floatFromInt(result.elapsed.nanoseconds);
                std.debug.print("{s} sample {d} {d:.2} {s}/iter", .{ label, i, @as(f64, @floatFromInt(try result.primary())) / n, if (result.mode == .default or result.mode == .wall_time) "ns" else result.mode.label() });
                if (units > 1) std.debug.print(" {d:.2} lookups/s", .{n * @as(f64, @floatFromInt(units)) * 1e9 / ns});
                std.debug.print("\n", .{});
            }
        }
        if (self.suite.selection.summary) |emit| {
            try emit(self.b.options.report_context, label, &report);
        } else if (self.b.options.report == null) {
            if (units > 1) std.debug.print("{s} secondary metrics per atlas lookup\n", .{label});
            report.print(label);
        }
    }
};

// Reuse benchMain's counting allocator. Installing another wrapper here would
// count the same allocations twice and perturb the timed loop.
const HeapCounter = struct {
    source: *const bench.CountingAllocator,
    foreground: bool,
    field: enum { allocations, allocated_bytes, freed_bytes } = .allocations,
    pub fn start(self: HeapCounter) u64 {
        const stats = if (self.foreground) self.source.foregroundStats() else self.source.stats();
        return switch (self.field) {
            inline else => |field| @field(stats, @tagName(field)),
        };
    }
    pub fn end(self: HeapCounter, before: u64) u64 {
        return self.start() -% before;
    }
    pub fn toF64(count: u64) f64 {
        return @floatFromInt(count);
    }
    pub fn formatter(self: HeapCounter) metrics.CountFormatter {
        return if (self.field == .allocations) .init("allocations") else .init("bytes");
    }
};

fn measurement(b: *bench.Benchmark) !metrics.BenchMeasurement {
    const mode = b.measurement.mode;
    const a = b.allocator;
    const wall = metrics.WallTime.init(b.io);
    const counter = b.measurement.counter;
    const M = metrics.BenchMeasurement;
    var m = switch (mode) {
        .default, .wall_time => try M.init(a, wall),
        .allocations, .foreground_allocations => try M.init(a, HeapCounter{ .source = counter.?, .foreground = mode == .foreground_allocations }),
        else => try M.init(a, try metrics.HardwareCounter.init(a, b.io, if (mode == .cycles or mode == .foreground_cycles) .cycles else .instructions, if (mode == .cycles or mode == .instructions) .process else .calling_thread)),
    };
    errdefer m.deinit();
    if (mode == .wall_time) return m;
    m.named(if (mode == .default) "wall-time" else mode.label());
    if (mode != .default) try m.withSecondary("wall-time", wall);
    inline for (.{ false, true }) |fg| {
        const prefix = if (fg) "foreground-" else "";
        inline for (.{ metrics.HardwareEvent.instructions, metrics.HardwareEvent.cycles }) |event| {
            const label = prefix ++ @tagName(event);
            if (!std.mem.eql(u8, mode.label(), label)) {
                if (metrics.HardwareCounter.init(a, b.io, event, if (fg) .calling_thread else .process)) |hw| {
                    try m.withSecondary(label, hw);
                } else |err| if (err == error.OutOfMemory) return err;
            }
        }
        if (counter) |source| {
            inline for (.{ "allocations", "allocated_bytes", "freed_bytes" }) |field| {
                const label = prefix ++ field;
                if (!std.mem.eql(u8, mode.label(), label)) try m.withSecondary(label, HeapCounter{ .source = source, .foreground = fg, .field = @field(@FieldType(HeapCounter, "field"), field) });
            }
        }
    }
    if (metrics.ResourceCounter.init(.minor_page_faults, .process)) |r| try m.withSecondary("page faults", r) else |_| {}
    if (metrics.ResourceCounter.init(.voluntary_context_switches, .calling_thread)) |r| try m.withSecondary("foreground context switches", r) else |_| {}
    try m.withRatio("IPC", "instructions", "cycles");
    try m.withRatio("foreground share of instructions", "foreground-instructions", "instructions");
    return m;
}

const Totals = struct {
    metrics_report: *metrics.MetricReport,
    mode: bench.Mode,
    primary: f64,
    divisor: u64,

    fn get(self: Totals, label: String) ?u64 {
        if (std.mem.eql(u8, self.mode.label(), label)) return @intFromFloat(@round(self.primary));
        const values = self.metrics_report.values(label) orelse return null;
        return @intFromFloat(@round(values[values.len - 1] * @as(f64, @floatFromInt(self.divisor))));
    }
    fn heap(self: Totals, comptime prefix: String) ?bench.AllocationStats {
        return .{ .allocations = self.get(prefix ++ "allocations") orelse return null, .allocated_bytes = self.get(prefix ++ "allocated_bytes").?, .freed_bytes = self.get(prefix ++ "freed_bytes").? };
    }
    fn hardware(self: Totals, comptime prefix: String) ?bench.Hardware {
        return .{ .instructions = self.get(prefix ++ "instructions") orelse return null, .cycles = self.get(prefix ++ "cycles") orelse return null };
    }
};

fn sampleResult(b: *bench.Benchmark, name: String, index: usize, bencher: *ctx.Bencher, report: *metrics.MetricReport, units: usize) !bench.MetricReport {
    const t = Totals{ .metrics_report = report, .primary = bencher.total, .mode = b.measurement.mode, .divisor = bencher.iterations * units };
    const result = bench.MetricReport{
        .group = b.group,
        .name = name,
        .sample = index,
        .seed = b.seed,
        .iterations = @intCast(bencher.iterations),
        .mode = t.mode,
        .elapsed = .fromNanoseconds(t.get("wall-time") orelse return error.MissingElapsedTime),
        .allocations = t.heap(""),
        .foreground_allocations = t.heap("foreground-"),
        .process = t.hardware(""),
        .foreground = t.hardware("foreground-"),
        .resources = if (t.get("page faults")) |faults| .{ .minor_page_faults = faults, .foreground_context_switches = t.get("foreground context switches") } else null,
    };
    _ = try result.primary();
    return result;
}
