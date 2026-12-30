//! GPUI core benchmarks. Zig rewrite under Apache-2.0 of zed-industries/gpui
//! 8033604e6b36262fd4548998ff5d0091d824ff37,
//! crates/gpui_platform/benches/{atlas_upload,focus_cleanup,line_layout,primitives}.rs
//! and crates/gpui_renderer_wgpu/benches/layout_line.rs.
//!
//! Call run(io, .{}) with -Doptimize=ReleaseFast for calibrated groups. runWith accepts a
//! substring of the full upstream label and can list without building fixtures.
//! For example, try runWith(io, .{}, .{ .filter = "Primitives/scene/grid-256" }).
//! Smoke selects one uncalibrated iteration per matched case. Use .required to
//! make device absence fatal. CPU-only TestPlatform frames exclude submission.
//! Atlas uploads require Metal. Reports borrow group and name until return,
//! and count batches as atlas iterations. The secondary atlas series is per
//! lookup. Use Selection.summary for GPU, frame and foreground histograms.
//! A filter with no matches returns NoMatchingBenchmark. Selecting only
//! unavailable Metal cases returns MetalUnavailable. A full run in auto
//! mode explicitly skips unavailable Metal uploads and runs CPU scenes.
const std = @import("std");
const bench = @import("../bench.zig");
const seeds = @import("../seeds.zig");
const driver = @import("core/driver.zig");
const atlas = @import("core/atlas_upload.zig");
const focus = @import("core/focus_cleanup.zig");
const focus_timing = driver.Timing{ .samples = 10, .warm_up = .fromSeconds(1), .measurement = .fromSeconds(3) };
const primitives = @import("core/primitives.zig");
const primitives_timing = driver.Timing{ .samples = 20, .warm_up = .fromMilliseconds(500), .measurement = .fromSeconds(1) };
const line = @import("core/line_layout.zig");
const layout_line = @import("core/layout_line.zig");

pub const Selection = driver.Selection;

/// Run every group with the pinned upstream timing configurations.
pub fn run(io: std.Io, options: @import("../bench.zig").Options) !void {
    return runWith(io, options, .{});
}

/// Select by case-sensitive substring, including the group and input name.
pub fn runFiltered(io: std.Io, options: bench.Options, filter: []const u8) !void {
    return runWith(io, options, .{ .filter = filter });
}

/// The seed plan belongs only to random rectangle inputs. Other inputs
/// run once even when ITERATIONS is set, as in the upstream bench macros.
pub fn runWith(io: std.Io, options: bench.Options, selection: Selection) !void {
    var suite = driver.Suite{ .selection = selection, .environment = options.environment orelse try seeds.Environment.read() };
    var dispatch = options;
    dispatch.environment = .{};
    if (selection.list != null) dispatch.mode = .wall_time;
    try bench.benchMain(io, dispatch, .{
        group(&suite, "atlas_upload", .{ .samples = 30, .warm_up = .fromSeconds(1), .measurement = .fromSeconds(2) }, atlas.cases),
        group(&suite, "focus_cleanup_no_drops_10000_effects", focus_timing, focus.noDrops),
        group(&suite, "focus_cleanup_final_drops_10000_effects", focus_timing, focus.finalDrops),
        group(&suite, "focus_cleanup_final_drops_with_windows_10000_handles_10000_effects", focus_timing, focus.withWindows),
        group(&suite, "LineLayout", .{}, line.cacheAndPaint),
        group(&suite, "LineLayout/query", .{}, line.queries),
        group(&suite, "LineLayout", .{}, line.glyphBounds),
        group(&suite, "Primitives/paint", primitives_timing, primitives.paintRectangles),
        group(&suite, "Primitives/scene", primitives_timing, primitives.sceneOrdering),
        group(&suite, "Primitives/finish", primitives_timing, primitives.sceneFinish),
        group(&suite, "Primitives/lines", primitives_timing, primitives.textLines),
        group(&suite, "layout_line", .{}, layout_line.cases),
    });
    if (suite.matched == 0) return error.NoMatchingBenchmark;
    if (suite.matched == suite.skipped) return error.MetalUnavailable;
}

fn group(suite: *driver.Suite, name: []const u8, timing: driver.Timing, execute: *const fn (*driver.Runner) anyerror!void) @TypeOf(bench.benchGroup("", .{}, @as([1]driver.Target, undefined))) {
    return bench.benchGroup(name, .{ .samples = timing.samples }, [1]driver.Target{.{ .suite = suite, .timing = timing, .execute = execute }});
}

const Probe = struct {
    count: usize = 0,
    fn report(raw: ?*anyopaque, sample: bench.MetricReport) !void {
        const self: *Probe = @ptrCast(@alignCast(raw.?));
        try std.testing.expectEqual(1, sample.iterations);
        try std.testing.expectEqual(0, sample.sample);
        try std.testing.expect(sample.elapsed.nanoseconds > 0);
        if (sample.mode == .allocations) try std.testing.expect((try sample.primary()) > 0);
        self.count += 1;
    }
    fn check(filter: []const u8, count: usize, mode: bench.Mode) !void {
        var self = Probe{};
        try runWith(std.testing.io, .{
            .backing_allocator = std.testing.allocator,
            .environment = .{},
            .mode = mode,
            .report_context = &self,
            .report = report,
        }, .{ .filter = filter, .smoke = true, .renderer = .cpu });
        try std.testing.expectEqual(count, self.count);
    }
};

test "perfcore isolated CosmicText with and without fallbacks and mixed paragraphs" {
    try Probe.check("layout_line/", 3, .allocations);
}

test "perfcore live focus handles and final drops under 10000 creation effects" {
    try Probe.check("focus_cleanup_no_drops_10000_effects/handles/0", 1, .wall_time);
    try Probe.check("effects/windows/1", 2, .wall_time);
}

test "perfcore Metal readback and atlas upload if available" {
    var probe = Probe{};
    runWith(std.testing.io, .{ .backing_allocator = std.testing.allocator, .mode = .wall_time, .environment = .{}, .report_context = &probe, .report = Probe.report }, .{ .filter = "/3x2_128", .smoke = true }) catch |err| switch (err) {
        error.MetalUnavailable => return error.SkipZigTest,
        else => return err,
    };
    try std.testing.expectEqual(4, probe.count);
}

test "perfcore LineLayout cache, reflow, frames, queries and native raster bounds" {
    try Probe.check("LineLayout/", 30, .wall_time);
}

test "perfcore seeded primitives, editor overlays, scene construction, finish and text lines" {
    try Probe.check("Primitives/paint/case/editor-", 3, .wall_time);
    try Probe.check("random-256-seed-1", 3, .wall_time);
    try Probe.check("grid-256", 3, .wall_time);
    try Probe.check("Primitives/lines/", 3, .wall_time);
}

test "perfcore all original labels, programmatic filtering and seed overrides without fixture setup" {
    const t = std.testing;
    const Names = struct {
        names: std.StringHashMapUnmanaged(void) = .empty,
        fn visit(raw: ?*anyopaque, label: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try t.expect(!self.names.contains(label));
            const key = try t.allocator.dupe(u8, label);
            errdefer t.allocator.free(key);
            try self.names.put(t.allocator, key, {});
        }
        fn deinit(self: *@This()) void {
            var keys = self.names.keyIterator();
            while (keys.next()) |key| t.allocator.free(key.*);
            self.names.deinit(t.allocator);
        }
    };
    var all = Names{};
    defer all.deinit();
    var none: [0]u8 = .{};
    var denied = std.heap.FixedBufferAllocator.init(&none);
    const options = bench.Options{ .backing_allocator = denied.allocator(), .environment = .{}, .mode = .wall_time };
    try runWith(t.io, options, .{ .list = Names.visit, .list_context = &all });
    try t.expectEqual(140, all.names.count());
    for ([_][]const u8{
        "atlas_upload/miss_bgra8/256x256_8",
        "focus_cleanup_final_drops_with_windows_10000_handles_10000_effects/windows/10",
        "LineLayout/hits/wrapped",
        "LineLayout/reflow/cold-combining",
        "LineLayout/query/case/closest-10240",
        "LineLayout/bounds/with-layout",
        "LineLayout/frame/clipped",
        "Primitives/paint/case/random-4096-seed-1",
        "Primitives/finish/editor-1024",
        "Primitives/scene/grid-256",
        "Primitives/lines/record-64",
        "layout_line/mixed_direction_paragraphs",
    }) |label| try t.expect(all.names.contains(label));
    var selected = Names{};
    defer selected.deinit();
    var seeded = options;
    seeded.environment = .{ .seed = 42, .iterations = 3 };
    try runWith(t.io, seeded, .{ .filter = "Primitives/scene/", .list = Names.visit, .list_context = &selected });
    try t.expectEqual(30, selected.names.count());
    try t.expect(selected.names.contains("Primitives/scene/random-1024-seed-44"));
    try t.expect(!selected.names.contains("Primitives/scene/random-1024-seed-0"));
    try t.expectError(error.NoMatchingBenchmark, runFiltered(t.io, options, "no-such-benchmark"));
}

test "perfcore programmatic reporting includes timed draws, allocation deltas and frame budgets" {
    const t = std.testing;
    const Receiver = struct {
        samples: usize = 0,
        summaries: usize = 0,
        fn sample(raw: ?*anyopaque, value: bench.MetricReport) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try t.expectEqualStrings("Primitives/paint", value.group);
            try t.expectEqualStrings("case/grid-256", value.name);
            try t.expect(value.elapsed.nanoseconds > 0);
            try t.expectEqual(value.foreground_allocations.?.allocations, try value.primary());
            try t.expect(value.allocations.?.allocated_bytes >= value.foreground_allocations.?.allocated_bytes);
            self.samples += 1;
        }
        fn summary(raw: ?*anyopaque, name: []const u8, report: *const @import("../bench_context.zig").BenchReport) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try t.expectEqualStrings("Primitives/paint/case/grid-256", name);
            try t.expectEqual(1, self.samples);
            try t.expectEqual(1, report.frame_snapshot.draw.len());
            try t.expectEqual(std.time.ns_per_s / 120, report.frame_budget_nanos);
            try t.expectEqual(1, report.metric_report.values("wall-time").?.len);
            self.summaries += 1;
        }
    };
    var receiver = Receiver{};
    try runWith(t.io, .{
        .backing_allocator = t.allocator,
        .mode = .foreground_allocations,
        .environment = .{},
        .report_context = &receiver,
        .report = Receiver.sample,
    }, .{ .smoke = true, .filter = "Primitives/paint/case/grid-256", .renderer = .cpu, .summary = Receiver.summary });
    try t.expectEqual(1, receiver.summaries);
}
