//! Offscreen frame workloads. Zig rewrite under Apache-2.0 of
//! crates/gpui_platform/benches/{realistic_ui,dashboard_table,inspector_render}.rs
//! at zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Use the platform's native text, SVG and offscreen renderer dependencies.
//! Release builds can set gpui_inspector_enabled in the executable root to
//! include the full inspector lifecycle matrix. Listing uses only the catalog.
const std = @import("std");
const builtin = @import("builtin");
const bench = @import("../bench.zig");
const ui = @import("real/common.zig");
const sampling = @import("real/sampling.zig");
const inspector = @import("real/inspector_render.zig");
const dashboard = @import("real/dashboard_table.zig");
const desktop = @import("real/realistic_ui.zig");

/// Filter the complete group/input/parameter path. Listing takes precedence
/// over smoke and never opens a device. An explicit filter allows a short
/// measurement of any matching cases, including the larger scales.
pub const Selection = struct {
    smoke: bool = false,
    filter: ?[]const u8 = null,
    exact: bool = false,
    list: ?*const fn (?*anyopaque, []const u8) anyerror!void = null,
    list_context: ?*anyopaque = null,

    fn matches(self: Selection, entry: Entry) bool {
        if (self.filter) |needle| {
            if (needle.len != 0 or self.exact) return @import("filter.zig").matches(entry.path, needle, self.exact);
        }
        return self.list != null or !self.smoke or entry.input.representative();
    }
};

const Kind = enum {
    workspace,
    table,
    interactive_rows,
    bare_grid,
    panel,

    fn groupName(self: Kind) []const u8 {
        return switch (self) {
            .workspace => "RealisticUi",
            .table => "DashboardTable",
            .interactive_rows => "InteractiveRows",
            .bare_grid => "closed_inspector_grid",
            .panel => "closed_inspector_panel",
        };
    }

    fn config(self: Kind, smoke: bool) sampling.Config {
        var cfg: sampling.Config = switch (self) {
            .workspace => .{ .samples = 20, .warm_up = .fromSeconds(1), .measurement = .fromSeconds(4), .fps = 120 },
            .table, .interactive_rows => .{ .samples = 10, .warm_up = .fromMilliseconds(500), .measurement = .fromSeconds(2) },
            .bare_grid, .panel => .{ .samples = 30, .warm_up = .fromSeconds(1), .measurement = .fromSeconds(5), .fps = 120 },
        };
        if (self == .table) cfg.fps = 144;
        if (smoke) cfg = .{ .samples = 1, .warm_up = .zero, .measurement = .zero, .fixed = 2, .fps = cfg.fps };
        return cfg;
    }
};

const Case = union(Kind) {
    workspace: desktop.Scenario,
    table: struct { scenario: dashboard.Scenario, rows: usize },
    interactive_rows: usize,
    bare_grid: inspector.Input,
    panel: inspector.Input,

    fn representative(self: Case) bool {
        return switch (self) {
            .workspace => |s| s == .typing,
            .table => |t| t.scenario == .hover and t.rows == dashboard.sizes[0],
            .interactive_rows => |n| n == dashboard.sizes[0],
            .bare_grid => |i| i.scale == inspector.grid_scales[0] and std.meta.eql(i.lifecycle, inspector.lifecycles[0]),
            .panel => |i| i.scale == inspector.panel_scales[0] and std.meta.eql(i.lifecycle, inspector.lifecycles[inspector.lifecycles.len - 1]),
        };
    }

    pub fn execute(self: Case, cx: *ui.Cx, name: []const u8, install_fonts: bool) !void {
        switch (self) {
            .workspace => |scenario| try desktop.workspace(cx, scenario, install_fonts),
            .table => |data| try dashboard.measureTable(cx, data.rows, data.scenario, install_fonts),
            .interactive_rows => |n| try dashboard.interactiveRows(cx, n),
            .bare_grid => |input| try inspector.measure(inspector.BareGrid, cx, input, name["case/".len..]),
            .panel => |input| try inspector.measure(inspector.Panel, cx, input, name["case/".len..]),
        }
    }
};

const Entry = struct {
    input: Case,
    name: []const u8,
    path: []const u8,

    fn init(comptime input: Case) Entry {
        const name = comptime switch (input) {
            .workspace => |s| "frame/" ++ s.label(),
            .table => |t| std.fmt.comptimePrint("frame/{s}-{d}", .{ @tagName(t.scenario), t.rows }),
            .interactive_rows => |n| std.fmt.comptimePrint("rows/{d}", .{n}),
            .bare_grid => |i| "case/" ++ i.label("nodes"),
            .panel => |i| "case/" ++ i.label("rows"),
        };
        return .{ .input = input, .name = name, .path = std.meta.activeTag(input).groupName() ++ "/" ++ name };
    }
};

// Generate names once, in the upstream registration order. The same entry
// supplies the input to the renderer and the label to both callback APIs.
const catalog = blk: {
    @setEvalBranchQuota(100_000);
    const scenarios = std.enums.values(desktop.Scenario);
    const tables = std.enums.values(dashboard.Scenario);
    const n = scenarios.len + (tables.len + 1) * dashboard.sizes.len +
        (inspector.grid_scales.len + inspector.panel_scales.len) * inspector.lifecycles.len;
    var result: [n]Entry = undefined;
    var i: usize = 0;
    for (scenarios) |s| {
        result[i] = .init(.{ .workspace = s });
        i += 1;
    }
    for (dashboard.sizes) |rows| {
        for (tables) |s| {
            result[i] = .init(.{ .table = .{ .scenario = s, .rows = rows } });
            i += 1;
        }
    }
    for (dashboard.sizes) |rows| {
        result[i] = .init(.{ .interactive_rows = rows });
        i += 1;
    }
    for ([_]Kind{ .bare_grid, .panel }) |kind| {
        const scales: []const usize = if (kind == .bare_grid) &inspector.grid_scales else &inspector.panel_scales;
        for (scales) |scale| {
            for (inspector.lifecycles) |lifecycle| {
                result[i] = .init(@unionInit(Case, @tagName(kind), inspector.Input{ .scale = scale, .lifecycle = lifecycle }));
                i += 1;
            }
        }
    }
    std.debug.assert(i == n);
    break :blk result;
};

const Plan = struct {
    selected: [catalog.len]bool = @splat(false),
    smoke: bool,

    fn init(selection: Selection) !Plan {
        var plan = Plan{ .smoke = selection.smoke };
        var found = false;
        for (catalog, &plan.selected) |entry, *selected| {
            if (!selection.matches(entry)) continue;
            found = true;
            selected.* = true;
            if (selection.list) |emit| try emit(selection.list_context, entry.path);
        }
        if (!found) return error.NoMatchingBenchmark;
        return plan;
    }

    fn includes(self: *const Plan, kind: Kind) bool {
        for (catalog, self.selected) |entry, selected| {
            if (selected and std.meta.activeTag(entry.input) == kind) return true;
        }
        return false;
    }

    fn group(self: *const Plan, kind: Kind) @TypeOf(bench.benchGroup("", .{}, [1]Target{undefined})) {
        const target = Target{ .kind = kind, .plan = self };
        return bench.benchGroup(kind.groupName(), .{ .samples = kind.config(self.smoke).samples }, [1]Target{target});
    }
};

const Target = struct {
    kind: Kind,
    plan: *const Plan,

    pub fn call(self: Target, b: *bench.Benchmark) !void {
        if (!self.plan.includes(self.kind)) return;
        const before = b.allocationStats();
        try self.measure(b);
        if (builtin.is_test and before != null) {
            try std.testing.expectEqual(before.?.liveBytes(), b.allocationStats().?.liveBytes());
        }
    }

    fn measure(self: Target, b: *bench.Benchmark) !void {
        var runtime: sampling.Runtime = undefined;
        try runtime.init(b);
        defer runtime.deinit();
        const cfg = self.kind.config(self.plan.smoke);
        for (catalog, self.plan.selected) |entry, selected| {
            if (!selected or std.meta.activeTag(entry.input) != self.kind) continue;
            try runtime.runCase(b, cfg, entry.name, entry.input);
        }
    }
};

/// Run the full release workload using the standard GPUI benchmark options.
pub fn run(io: std.Io, options: @import("../bench.zig").Options) !void {
    try runSelected(io, options, .{});
}

/// Enumerate or measure cases. The frame callback runs inside benchRenderer
/// or benchWindow. Setup, validation, device waits and teardown are untimed.
pub fn runSelected(io: std.Io, options: bench.Options, selection: Selection) !void {
    const plan = try Plan.init(selection);
    if (selection.list != null) return;
    if (builtin.mode == .debug and !selection.smoke and
        (plan.includes(.workspace) or plan.includes(.bare_grid) or plan.includes(.panel)))
        return error.ReleaseBenchmarkRequired;
    try bench.benchMain(io, options, .{
        plan.group(.workspace), plan.group(.table), plan.group(.interactive_rows),
        plan.group(.bare_grid), plan.group(.panel),
    });
}

const Listing = struct {
    paths: [catalog.len][]const u8 = undefined,
    count: usize = 0,

    fn emit(raw: ?*anyopaque, path: []const u8) !void {
        const self: *Listing = @ptrCast(@alignCast(raw.?));
        if (self.count == self.paths.len) return error.TooManyCases;
        for (self.paths[0..self.count]) |old| {
            if (std.mem.eql(u8, path, old)) return error.DuplicateCase;
        }
        self.paths[self.count] = path;
        self.count += 1;
    }
    fn stop(_: ?*anyopaque, _: []const u8) !void {
        return error.ListStopped;
    }
};

test "real benchmark listing covers the upstream matrix before devices, seeds or measurements" {
    const t = std.testing;
    // These options would fail measurement initialization and produce no seeds.
    const options = bench.Options{ .environment = .{ .iterations = 0 }, .mode = .allocations, .count_allocations = false };
    var list = Listing{};
    try runSelected(t.io, options, .{ .smoke = true, .list = Listing.emit, .list_context = &list });
    const enabled = @import("../inspector.zig").enabled;
    try t.expectEqual(@as(usize, if (enabled) 41 else 26), list.count);
    const frames = [_][]const u8{ "full-refresh", "cursor-blink", "typing", "editor-scroll", "project-panel-navigation", "agent-streaming", "hover", "window-resize", "font-zoom" };
    inline for (frames, 0..) |frame, i| try t.expectEqualStrings("RealisticUi/frame/" ++ frame, list.paths[i]);
    try t.expectEqualStrings("DashboardTable/frame/refresh-30", list.paths[9]);
    try t.expectEqualStrings("DashboardTable/frame/hover-300", list.paths[13]);
    try t.expectEqualStrings("DashboardTable/frame/scroll-3000", list.paths[17]);
    try t.expectEqualStrings("InteractiveRows/rows/30", list.paths[18]);
    try t.expectEqualStrings("InteractiveRows/rows/3000", list.paths[20]);
    try t.expectEqualStrings("closed_inspector_grid/case/100-nodes-0-cycles", list.paths[21]);
    try t.expectEqualStrings("closed_inspector_grid/case/10000-nodes-0-cycles", list.paths[21 + 2 * inspector.lifecycles.len]);
    try t.expectEqualStrings("closed_inspector_panel/case/50-rows-0-cycles", list.paths[21 + 3 * inspector.lifecycles.len]);
    try t.expectEqualStrings(if (enabled) "closed_inspector_panel/case/500-rows-2-cycles-other-window" else "closed_inspector_panel/case/500-rows-0-cycles", list.paths[list.count - 1]);

    list.count = 0;
    try runSelected(t.io, options, .{ .filter = "frame/hover", .list = Listing.emit, .list_context = &list });
    try t.expectEqual(4, list.count);
    try t.expectEqualStrings("RealisticUi/frame/hover", list.paths[0]);
    try t.expectEqualStrings("DashboardTable/frame/hover-3000", list.paths[3]);
    list.count = 0;
    const hover = "DashboardTable/frame/hover-300";
    try runSelected(t.io, options, .{ .filter = hover, .exact = true, .list = Listing.emit, .list_context = &list });
    try t.expectEqual(1, list.count);
    try t.expectEqualStrings(hover, list.paths[0]);
    list.count = 0;
    try runSelected(t.io, options, .{ .filter = "grid/case/100-nodes", .list = Listing.emit, .list_context = &list });
    try t.expectEqual(inspector.lifecycles.len, list.count);
    if (enabled) {
        try t.expectEqualStrings("closed_inspector_grid/case/100-nodes-2-cycles", list.paths[1]);
        try t.expectEqualStrings("closed_inspector_grid/case/100-nodes-0-cycles-other-window", list.paths[2]);
        list.count = 0;
        try runSelected(t.io, options, .{ .filter = "2-cycles-other-window", .list = Listing.emit, .list_context = &list });
        try t.expectEqual(5, list.count);
    }
    try t.expectError(error.ListStopped, runSelected(t.io, options, .{ .list = Listing.stop }));
    try t.expectError(error.NoMatchingBenchmark, runSelected(t.io, options, .{ .list = Listing.stop, .filter = "rows/999" }));
    try t.expectError(error.NoMatchingBenchmark, runSelected(t.io, options, .{ .smoke = true, .filter = "REALISTICUI" }));
}

test "real benchmark sample budgets, smoke selection and explicit scale override" {
    const t = std.testing;
    const workspace = Kind.workspace.config(false);
    try t.expectEqual(20, workspace.samples);
    try t.expectEqual(std.Io.Duration.fromSeconds(1), workspace.warm_up);
    try t.expectEqual(std.Io.Duration.fromSeconds(4), workspace.measurement);
    try t.expectEqual(120, workspace.fps);
    const table = Kind.table.config(false);
    try t.expectEqual(10, table.samples);
    try t.expectEqual(std.Io.Duration.fromMilliseconds(500), table.warm_up);
    try t.expectEqual(std.Io.Duration.fromSeconds(2), table.measurement);
    try t.expectEqual(144, table.fps);
    try t.expectEqual(144, Kind.table.config(true).fps);
    try t.expectEqual(@import("../bench_context.zig").DEFAULT_FPS, Kind.interactive_rows.config(false).fps);
    const panel = Kind.panel.config(false);
    try t.expectEqual(30, panel.samples);
    try t.expectEqual(std.Io.Duration.fromSeconds(5), panel.measurement);
    try t.expectEqual(panel, Kind.bare_grid.config(false));
    const quick = try Plan.init(.{ .smoke = true });
    for (std.enums.values(Kind)) |kind| try t.expect(quick.includes(kind));
    try t.expectEqual(5, std.mem.countScalar(bool, &quick.selected, true));
    const large = try Plan.init(.{ .smoke = true, .filter = "rows/3000" });
    try t.expectEqual(1, std.mem.countScalar(bool, &large.selected, true));
    try t.expect(large.selected[20]);
    if (builtin.mode == .debug) try t.expectError(error.ReleaseBenchmarkRequired, run(t.io, .{}));
}

const SmokeReport = struct {
    plan: Plan,
    next: usize = 0,
    reports: usize = 0,

    fn emit(raw: ?*anyopaque, result: bench.MetricReport) !void {
        const self: *SmokeReport = @ptrCast(@alignCast(raw.?));
        while (self.next < catalog.len and !self.plan.selected[self.next]) self.next += 1;
        if (self.next == catalog.len) return error.UnexpectedSample;
        const entry = catalog[self.next];
        const t = std.testing;
        try t.expectEqualStrings(std.meta.activeTag(entry.input).groupName(), result.group);
        try t.expectEqualStrings(entry.name, result.name);
        try t.expectEqual(2, result.iterations);
        try t.expectEqual(0, result.sample);
        try t.expectEqual(42, result.seed);
        try t.expect(result.elapsed.nanoseconds > 0);
        try t.expect(try result.primary() > 0);
        if (result.mode == .wall_time) {
            try t.expect(result.allocations == null and result.process == null);
        } else {
            try t.expect(result.allocations.?.allocations >= result.foreground_allocations.?.allocations);
            try t.expect(result.foreground_allocations.?.allocations > 0);
        }
        result.print();
        self.next += 1;
        self.reports += 1;
    }
};

// A host without a device cannot give a benchmark result. Only the native
// integration tests can skip, and only for an unavailable backend.
fn nativeTestError(err: anyerror) anyerror {
    switch (err) {
        error.NoMetalDevice, error.NoGpuAdapters, error.NoUsableAdapter, error.NoWgpuLibrary, error.UnsupportedPlatform => return error.SkipZigTest,
        else => {},
    }
    return err;
}

fn smokeTest(filter: ?[]const u8, expected: usize, mode: bench.Mode) !void {
    const selection = Selection{ .smoke = true, .filter = filter };
    var state = SmokeReport{ .plan = try Plan.init(selection) };
    runSelected(std.testing.io, .{
        .mode = mode,
        .environment = .{ .seed = 42 },
        .report = SmokeReport.emit,
        .report_context = &state,
    }, selection) catch |err| return nativeTestError(err);
    try std.testing.expectEqual(expected, state.reports);
}

test "real benchmark smoke submits frames to native offscreen devices for all five groups" {
    try smokeTest(null, 5, .default);
}

test "real benchmark workspace measures all nine interactions" {
    try smokeTest("RealisticUi/", 9, .wall_time);
}

test "real benchmark dashboard validates full replay, hover, scroll and click" {
    try smokeTest("DashboardTable/frame/refresh-30", 3, .allocations);
    try smokeTest("DashboardTable/frame/scroll-30", 3, .foreground_allocations);
}

test "real benchmark inspector exercises every enabled lifecycle in both views" {
    try smokeTest("grid/case/100-nodes-", inspector.lifecycles.len, .wall_time);
    try smokeTest("panel/case/50-rows-", inspector.lifecycles.len, .wall_time);
}

test "real benchmark fresh apps exclude warmup from the sample callback" {
    const Probe = struct {
        received: usize = 0,

        fn execute(b: *bench.Benchmark) !void {
            const before = b.allocationStats().?.liveBytes();
            {
                var runtime: sampling.Runtime = undefined;
                try runtime.init(b);
                defer runtime.deinit();
                const entry = catalog[10];
                try runtime.runCase(b, .{ .samples = 2, .warm_up = .fromNanoseconds(1), .measurement = .fromNanoseconds(2), .fps = 144 }, entry.name, entry.input);
            }
            try std.testing.expectEqual(before, b.allocationStats().?.liveBytes());
        }
        fn report(raw: ?*anyopaque, result: bench.MetricReport) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try std.testing.expectEqualStrings("DashboardTable", result.group);
            try std.testing.expectEqualStrings("frame/hover-30", result.name);
            try std.testing.expectEqual(self.received, result.sample);
            try std.testing.expectEqual(1, result.iterations);
            try std.testing.expect(try result.primary() > 0);
            self.received += 1;
        }
    };
    var probe = Probe{};
    const group = bench.benchGroup("DashboardTable", .{}, .{Probe.execute});
    bench.benchMain(std.testing.io, .{
        .mode = .foreground_allocations,
        .environment = .{},
        .report_context = &probe,
        .report = Probe.report,
    }, .{group}) catch |err| return nativeTestError(err);
    try std.testing.expectEqual(2, probe.received);
}
