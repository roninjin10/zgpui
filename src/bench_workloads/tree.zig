//! Frame costs for seeded trees, controls, workspace edits, text panels,
//! layout churn and scrolling. Zig rewrite under Apache-2.0 of
//! zed-industries/gpui crates/gpui_platform/benches/randomized_element_tree.rs
//! at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Call run(io, options) from the benchmark executable. SEED and ITERATIONS
//! select the tree draws. GPUI_BENCH_SCENE_STATS=1 prints final scene mixes
//! outside measured intervals. No desktop windows are opened.
const std = @import("std");
const bench = @import("../bench.zig");
const bc = @import("../bench_context.zig");
const metrics = @import("../bench_metrics.zig");
const c = @import("tree/common.zig");
const random = @import("tree/randomized.zig");
const controls = @import("tree/controls.zig");
const panels = @import("tree/panels.zig");
const scroll = @import("tree/scroll.zig");
const native = @import("tree/platform.zig");
const timing = @import("tree/timing.zig");
const String = []const u8;

/// Optional controls for embedding the suite in a benchmark executable.
/// Filter against the complete input ID, including the seed when applicable.
/// Scene-only mode still performs layout, paint and presentation callbacks.
pub const Settings = struct {
    filter: ?String = null,
    exact: bool = false,
    renderer: enum { platform, scene_only } = .platform,
    smoke: bool = false,
    list: ?*const fn (?*anyopaque, String) anyerror!void = null,
    list_context: ?*anyopaque = null,
    warm_up: std.Io.Duration = timing.warm_up,
    measurement_time: std.Io.Duration = timing.measurement_time,
    samples: usize = timing.sample_count,
};

const Workload = union(enum) {
    tree: random.Scenario,
    controls: controls.Action,
    spinner: bool,
    text: panels.Mode,
    churn,
    scroll,

    fn inputs(self: Workload) usize {
        return switch (self) {
            .tree => |s| random.families.len * @as(usize, if (s.operation == .changing_share) random.shares.len else 1),
            .controls => |action| if (action == .workspace) controls.workspace_counts.len else controls.counts.len,
            .spinner => controls.spinner_counts.len,
            .text => panels.counts.len,
            .churn => std.enums.values(panels.Churn).len,
            .scroll => std.enums.values(scroll.Workload).len,
        };
    }
    fn seeds(self: Workload) ?u64 {
        return switch (self) {
            .tree => |s| if (s.operation == .changing_share) 1 else 2,
            .controls => 2,
            else => null,
        };
    }
    fn parameter(self: Workload, index: usize, buf: []u8) !String {
        return switch (self) {
            .tree => |s| if (s.operation == .changing_share) blk: {
                const share = random.shares[index % random.shares.len];
                break :blk std.fmt.bufPrint(buf, "tree/{s}-f{d}-{s}", .{ random.families[index / random.shares.len].name, share.percent, share.name() });
            } else std.fmt.bufPrint(buf, "tree/{s}", .{random.families[index].name}),
            .controls => |action| if (action == .workspace) std.fmt.bufPrint(buf, "controls/{d}", .{controls.workspace_counts[index]}) else std.fmt.bufPrint(buf, "elements/{d}", .{controls.counts[index]}),
            .spinner => std.fmt.bufPrint(buf, "spinners/{d}", .{controls.spinner_counts[index]}),
            .text => std.fmt.bufPrint(buf, "panels/{d}", .{panels.counts[index]}),
            .churn => std.fmt.bufPrint(buf, "workload/{s}", .{std.enums.values(panels.Churn)[index].name()}),
            .scroll => std.fmt.bufPrint(buf, "workload/{s}", .{std.enums.values(scroll.Workload)[index].name()}),
        };
    }
};

const Target = struct {
    group: String,
    routine: String,
    workload: Workload,
    summary_name: String = "",
    fps: u64 = 120,

    fn tree(comptime variant: random.Variant, comptime op: random.Operation, comptime name: String) Target {
        const prefix = switch (variant) {
            .randomized => "RandomizedTree/",
            .cached => "CachedTree/",
            .pathless => "PathlessTree/",
        };
        const modifier = if (variant == .randomized) "" else @tagName(variant) ++ " ";
        return .{
            .group = prefix ++ name,
            .routine = (if (variant == .randomized) "" else @tagName(variant) ++ "_") ++ @tagName(op),
            .summary_name = modifier ++ name,
            .workload = .{ .tree = .{ .variant = variant, .operation = op } },
        };
    }
    fn control(comptime action: controls.Action, comptime name: String) Target {
        return .{ .group = "Controls/" ++ name, .routine = "controls_" ++ @tagName(action), .workload = .{ .controls = action } };
    }
};

// Registration order is part of the baseline, including the late ID and
// pathless groups and the separate one-seed changing-share series.
const targets = [_]Target{
    .tree(.randomized, .full_refresh, "full refresh"),
    .control(.input, "input cycle"),
    .control(.color, "deep color"),
    .control(.size, "deep size"),
    .control(.shared, "shared"),
    .control(.refresh, "refresh"),
    .{ .group = "Controls/present", .routine = "spinner_present", .workload = .{ .spinner = false } },
    .{ .group = "Controls/redraw", .routine = "spinner_redraw", .workload = .{ .spinner = true } },
    .{ .group = "WorkspaceTree/update cycle", .routine = "workspace_updates", .workload = .{ .controls = .workspace } },
    .tree(.cached, .full_refresh, "full refresh"),
    .tree(.cached, .element_style, "element style"),
    .tree(.cached, .leaf_bounds, "leaf bounds"),
    .tree(.cached, .insert_remove, "insert-remove"),
    .tree(.cached, .reorder, "reorder"),
    .tree(.cached, .hover, "hover"),
    .tree(.cached, .mixed, "mixed"),
    .tree(.randomized, .unchanged, "unchanged"),
    .tree(.randomized, .element_style, "element style"),
    .tree(.randomized, .leaf_bounds, "leaf bounds"),
    .tree(.randomized, .root_layout, "root layout"),
    .tree(.randomized, .insert_remove, "insert-remove"),
    .tree(.randomized, .reorder, "reorder"),
    .tree(.randomized, .hover, "hover"),
    .tree(.randomized, .mixed, "mixed"),
    .tree(.randomized, .id_churn, "id churn"),
    .tree(.pathless, .full_refresh, "full refresh"),
    .tree(.pathless, .element_style, "element style"),
    .tree(.pathless, .leaf_bounds, "leaf bounds"),
    .tree(.pathless, .root_layout, "root layout"),
    .tree(.pathless, .id_churn, "id churn"),
    .tree(.randomized, .changing_share, "changing share"),
    .{ .group = "TextPanels/two updates", .routine = "text_panel_updates", .workload = .{ .text = .two_updates } },
    .{ .group = "TextPanels/installed font two updates", .routine = "installed_font_panel_updates", .workload = .{ .text = .installed_updates } },
    .{ .group = "TextPanels/first populated installed font", .routine = "first_populated_text_panels", .workload = .{ .text = .first_populated } },
    .{ .group = "LayoutChurn", .routine = "layout_churn", .workload = .churn },
    .{ .group = "Scroll", .routine = "scroll", .workload = .scroll, .fps = 360 },
};

const Suite = struct {
    fonts: native.Fonts,
    summary: random.Summary,
    described: panels.Described = .{},
    settings: Settings = .{},
    matches: usize = 0,

    fn init(a: std.mem.Allocator, io: std.Io) !Suite {
        return .{ .fonts = try native.fonts(a, io), .summary = .{ .allocator = a } };
    }
    fn deinit(self: *Suite) void {
        self.summary.deinit();
        if (native.text_available) self.fonts.deinit();
    }
};

const Case = struct {
    suite: *Suite,
    target: Target,
    index: usize,

    fn workload(self: *Case, b: *bench.Benchmark, cx: *c.Cx) !void {
        const i = self.index;
        switch (self.target.workload) {
            .tree => |scenario| {
                const changing = scenario.operation == .changing_share;
                const share = random.shares[if (changing) i % random.shares.len else 0];
                const family = random.families[if (changing) i / random.shares.len else i];
                var buf: [80]u8 = undefined;
                const group = if (changing) try std.fmt.bufPrint(&buf, "changing share f{d}-{s}", .{ share.percent, share.name() }) else self.target.summary_name;
                try random.measure(b, cx, &self.suite.summary, group, scenario, family, share);
            },
            .controls => |action| try controls.measure(cx, b.seed, if (action == .workspace) controls.workspace_counts[i] else controls.counts[i], action, self.target.group),
            .spinner => |redraw| try controls.spinnerFrames(cx, controls.spinner_counts[i], redraw),
            .text => |mode| try panels.measure(b, cx, &self.suite.described, mode, i),
            .churn => try panels.churn(b, cx, &self.suite.described, std.enums.values(panels.Churn)[i]),
            .scroll => try scroll.measure(cx, std.enums.values(scroll.Workload)[i]),
        }
    }

    const Driver = struct {
        case: *Case,
        b: *bench.Benchmark,
        platform: *bc.BenchPlatform,
        report: *bc.BenchReport,
        measurement: *metrics.BenchMeasurement,
        sums: *timing.Bytes,
        name: String,

        fn sample(self: *Driver, iterations: u64, index: usize) !bench.MetricReport {
            self.sums.* = .{};
            var bencher = bc.Bencher.init(self.measurement, iterations);
            var cx = try c.Cx.initWithPlatformAndReport(self.platform, self.case.target.routine, &bencher, self.report);
            errdefer cx.teardown() catch {};
            try self.case.workload(self.b, &cx);
            try cx.teardown();
            return timing.result(self.b, &bencher, self.report, self.sums.*, self.name, index);
        }

        fn calibrate(self: *Driver) !timing.Plan {
            var iterations: u64 = 1;
            var total: u64 = 0;
            var elapsed = std.Io.Duration.zero;
            const settings = self.case.suite.settings;
            while (elapsed.nanoseconds < settings.warm_up.nanoseconds) {
                const sample_result = try self.sample(iterations, 0);
                elapsed.nanoseconds += sample_result.elapsed.nanoseconds;
                total += iterations;
                iterations = std.math.mul(u64, iterations, 2) catch return error.CalibrationOverflow;
            }
            return .init(elapsed, total, self.b.config.samples, settings.measurement_time);
        }
    };

    pub fn call(self: *Case, b: *bench.Benchmark) !void {
        var name_buf: [96]u8 = undefined;
        const name = try self.target.workload.parameter(self.index, &name_buf);
        var full_buf: [192]u8 = undefined;
        const full = if (self.target.workload.seeds() != null)
            try std.fmt.bufPrint(&full_buf, "{s}/{s}/seed-{d}", .{ b.group, name, b.seed })
        else
            try std.fmt.bufPrint(&full_buf, "{s}/{s}", .{ b.group, name });
        if (self.suite.settings.filter) |filter| {
            if (!@import("filter.zig").matches(full, filter, self.suite.settings.exact)) return;
        }
        self.suite.matches += 1;
        if (self.suite.settings.list) |visit| return visit(self.suite.settings.list_context, full);
        errdefer std.debug.print("tree benchmark failed at {s}\n", .{full});
        var shared = try native.open(&b.allocator, b.io, &self.suite.fonts, self.suite.settings.renderer == .platform);
        defer shared.deinit();
        var report = try bc.BenchReport.withFps(b.allocator, self.target.fps);
        defer report.deinit();
        var sums = timing.Bytes{};
        var measurement = try timing.measurement(b, &sums);
        defer measurement.deinit();
        var driver = Driver{ .case = self, .b = b, .platform = &shared, .report = &report, .measurement = &measurement, .sums = &sums, .name = name };
        const plan = if (b.config.warm_up == 0) timing.Plan{ .linear = false, .step = b.config.sample_size } else try driver.calibrate();
        for (0..b.config.samples) |i| {
            const sample = try driver.sample(plan.size(i), i);
            if (b.options.report) |emit| {
                try emit(b.options.report_context, sample);
            } else if (self.target.workload.seeds() != null) {
                sample.print();
            } else {
                // MetricReport.print always appends a seed, including for
                // workloads that have no RNG parameter.
                const n: f64 = @floatFromInt(sample.iterations);
                std.debug.print("{s} sample {d} {d:.2} ns/iter {d} iterations", .{ full, i, @as(f64, @floatFromInt(sample.elapsed.nanoseconds)) / n, sample.iterations });
                if (sample.mode != .default and sample.mode != .wall_time)
                    std.debug.print(" {d:.2} {s}/iter", .{ @as(f64, @floatFromInt(try sample.primary())) / n, sample.mode.label() });
                std.debug.print("\n", .{});
            }
        }
        if (b.options.report == null) report.print(full);
    }

    fn execute(self: *Case, io: std.Io, options: bench.Options, config: bench.Config) !void {
        var opts = options;
        var sampling = config;
        if (self.target.workload.seeds()) |n| {
            sampling.iterations = n;
        } else {
            // The source macro does not multiply non-RNG workloads by ITERATIONS.
            opts.environment = .{};
            sampling.iterations = 1;
        }
        const group = bench.benchGroup(self.target.group, sampling, .{self});
        try bench.benchMain(io, opts, .{group});
    }
};

/// Run all 36 targets with a shared native text backend and worker pool.
/// A report callback borrows the input label until it returns.
pub fn run(io: std.Io, options: @import("../bench.zig").Options) !void {
    return runSelected(io, options, .{});
}

/// Run a subset or a one-iteration smoke check. The default settings match run.
pub fn runSelected(io: std.Io, options: bench.Options, settings: Settings) !void {
    if (!settings.smoke and (settings.warm_up.nanoseconds <= 0 or settings.measurement_time.nanoseconds <= 0 or settings.samples == 0))
        return error.InvalidSamplingConfiguration;
    const a = options.backing_allocator orelse if (@import("builtin").link_libc) std.heap.c_allocator else std.heap.smp_allocator;
    if (settings.list != null) {
        // Enumeration runs the same input and seed plan without creating fonts
        // or a thread pool. Case.call returns before using the fixtures.
        var catalog = Suite{ .fonts = undefined, .summary = .{ .allocator = a }, .settings = settings };
        var listing = options;
        listing.mode = .wall_time;
        return dispatch(&catalog, io, listing);
    }
    var suite = try Suite.init(a, io);
    defer suite.deinit();
    suite.settings = settings;
    var pool = try bc.BenchPlatform.init(a, io, .{});
    defer pool.deinit();
    try dispatch(&suite, io, options);
    suite.summary.print();
}

fn dispatch(suite: *Suite, io: std.Io, options: bench.Options) !void {
    const settings = suite.settings;
    for (targets) |target| {
        if (!native.text_available) switch (target.workload) {
            .text, .scroll, .churn => {
                std.debug.print("text benchmarks require production text shaping\n", .{});
                continue;
            },
            else => {},
        };
        for (0..target.workload.inputs()) |index| {
            var case = Case{ .suite = suite, .target = target, .index = index };
            try case.execute(io, options, if (settings.smoke) .{ .warm_up = 0 } else .{ .samples = settings.samples });
        }
    }
    if (suite.matches == 0) return error.NoMatchingBenchmark;
}

const t = std.testing;

test "tree workload registry keeps upstream order, identities, default draws and FPS" {
    try t.expectEqual(36, targets.len);
    var cases: usize = 0;
    for (targets, 0..) |target, i| {
        for (targets[0..i]) |previous| try t.expect(!std.mem.eql(u8, target.group, previous.group));
        try t.expectEqual(@as(u64, if (target.workload == .scroll) 360 else 120), target.fps);
        cases += target.workload.inputs() * (target.workload.seeds() orelse 1);
        for (0..target.workload.inputs()) |input| {
            var buf: [96]u8 = undefined;
            const label = try target.workload.parameter(input, &buf);
            try t.expect(label.len > 0);
            for (0..input) |other| {
                var previous: [96]u8 = undefined;
                try t.expect(!std.mem.eql(u8, label, try target.workload.parameter(other, &previous)));
            }
        }
    }
    try t.expectEqual(313, cases);
    var buf: [96]u8 = undefined;
    try t.expectEqualStrings("tree/wide", try targets[0].workload.parameter(1, &buf));
    try t.expectEqualStrings("tree/dense-entities-f25-spread", try targets[30].workload.parameter(34, &buf));
    try t.expectEqualStrings("workload/pane-with-static-siblings", try targets[35].workload.parameter(2, &buf));
    try t.expectEqualStrings("workload/id-and-anonymous-count", try targets[34].workload.parameter(2, &buf));
}

const Capture = struct {
    count: usize = 0,
    iterations: usize = 0,
    last_seed: ?u64 = null,
    allocations: u64 = 0,
    fn emit(raw: ?*anyopaque, sample: bench.MetricReport) !void {
        const self: *Capture = @ptrCast(@alignCast(raw.?));
        try t.expect(sample.elapsed.nanoseconds > 0);
        try t.expect(sample.iterations > 0);
        try t.expect(sample.group.len != 0 and sample.name.len != 0);
        if (sample.mode == .wall_time) try t.expect(sample.allocations == null);
        if (sample.allocations) |stats| {
            self.allocations += stats.allocations;
            try t.expect(stats.allocated_bytes > 0);
            try t.expect(stats.allocations >= sample.foreground_allocations.?.allocations);
        }
        self.last_seed = sample.seed;
        self.count += 1;
        self.iterations += sample.iterations;
    }
    fn options(self: *Capture, a: std.mem.Allocator, mode: bench.Mode, iterations: u64) bench.Options {
        return .{ .backing_allocator = a, .mode = mode, .report = emit, .report_context = self, .environment = .{ .seed = 0, .iterations = iterations } };
    }
};

test "tree workload benchMain replays seeds, excludes setup and aggregates complete iterations" {
    var suite = try Suite.init(t.allocator, t.io);
    defer suite.deinit();
    suite.settings.renderer = .scene_only;
    var pool = try bc.BenchPlatform.init(t.allocator, t.io, .{ .workers = 2 });
    defer pool.deinit();
    var capture = Capture{};
    var case = Case{ .suite = &suite, .target = targets[0], .index = 0 };
    try case.execute(t.io, capture.options(t.allocator, .allocations, 2), .{ .warm_up = 0, .samples = 2, .sample_size = 2 });
    try t.expectEqual(4, capture.count);
    try t.expectEqual(8, capture.iterations);
    try t.expectEqual(1, capture.last_seed.?);
    try t.expect(capture.allocations > 0);
    const seeds = suite.summary.rows.items[0].seeds.items;
    try t.expectEqual(2, seeds.len);
    for (seeds) |seed| {
        try t.expectEqual(2, seed.totals.iterations);
        try t.expect(seed.totals.elapsed.nanoseconds > 0);
        try t.expect(seed.totals.allocations > 0);
    }
}

test "tree workload headless smoke covers every target through the real context" {
    if (!native.text_available or !@import("builtin").link_libc) return error.SkipZigTest;
    // Avoid the debug allocator's per-allocation stack capture for thousands
    // of text elements. Verify balance across the entire suite instead.
    var counter = bench.CountingAllocator.init(std.heap.c_allocator);
    const a = counter.allocator();
    {
        var suite = try Suite.init(a, t.io);
        defer suite.deinit();
        suite.settings.renderer = .scene_only;
        // Exercise the timed churn paths without repeating the four 500-frame
        // process heap diagnostics in a unit test.
        suite.described.churn = .full;
        var pool = try bc.BenchPlatform.init(a, t.io, .{ .workers = 2 });
        defer pool.deinit();
        var capture = Capture{};
        for (targets) |target| {
            const n = switch (target.workload) {
                .scroll, .churn => target.workload.inputs(),
                .tree => |s| @as(usize, if (s.operation == .changing_share) random.shares.len else 1),
                else => 1,
            };
            for (0..n) |index| {
                var case = Case{ .suite = &suite, .target = target, .index = index };
                const options = capture.options(a, .wall_time, if (target.workload.seeds() == null) 3 else 1);
                const before = capture.count;
                try case.execute(t.io, options, .{ .warm_up = 0 });
                try t.expectEqual(before + 1, capture.count);
            }
        }
        try t.expectEqual(1, suite.summary.rows.items[0].seeds.items.len);
        try t.expectEqual(0, suite.summary.rows.items[0].seeds.items[0].totals.iterations);
    }
    try t.expectEqual(0, counter.stats().liveBytes());
}

test "tree workload selected public driver calibrates one seed and ignores nonmatching inputs" {
    const a = if (@import("builtin").link_libc) std.heap.c_allocator else std.heap.smp_allocator;
    var capture = Capture{};
    const opts = capture.options(a, .default, 2);
    try runSelected(t.io, opts, .{ .renderer = .scene_only, .filter = "PathlessTree/element style/tree/any/seed-1", .warm_up = .fromMilliseconds(1), .measurement_time = .fromMilliseconds(2), .samples = 2 });
    try t.expectEqual(2, capture.count);
    try t.expectEqual(1, capture.last_seed.?);
    try t.expect(capture.allocations > 0);
    try t.expectError(error.NoMatchingBenchmark, runSelected(t.io, opts, .{ .renderer = .scene_only, .filter = "no such family", .smoke = true }));
    try t.expectEqual(2, capture.count);
    try t.expectError(error.InvalidSamplingConfiguration, runSelected(t.io, opts, .{ .samples = 0 }));
}
