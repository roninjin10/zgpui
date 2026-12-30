//! Seeded workload and family summary. Zig rewrite under Apache-2.0 of
//! crates/gpui_platform/benches/randomized_element_tree.rs at 8033604e6b36.
const std = @import("std");
const gp = @import("../../randomized_element_tree.zig");
const model = @import("../../randomized_element_tree/model.zig");
const bench = @import("../../bench.zig");
const c = @import("common.zig");
const String = c.String;
const Tree = c.Tree;
const Config = c.Config;
const Rng = gp.SeededRng;
const Kind = gp.RandomizedElementTreeMutationKind;
const Point = c.g.Point(c.g.Pixels);
const Size = c.g.Size(c.g.Pixels);
const px = c.px;
const point = c.g.point;
const Allocator = std.mem.Allocator;
const Timestamp = std.Io.Timestamp;

pub const Family = struct {
    name: String,
    bounds: gp.RandomizedElementTreeBounds,
    mixed_changes: usize,

    /// Stable FNV-1a separation prevents overlapping families from sampling
    /// the same relative draw on the same seed.
    pub fn sample(self: Family, seed: u64) Config {
        var hash: u64 = 0xcbf2_9ce4_8422_2325;
        for (self.name) |byte| hash = (hash ^ byte) *% 0x0000_0100_0000_01b3;
        var rng = Rng.init(seed);
        var stream = Rng.init(rng.random(u64) ^ hash);
        return self.bounds.sample(&stream);
    }
};

fn bounds(min: usize, max: usize, low: f64, high: f64) gp.RandomizedElementTreeBounds {
    return .{ .element_count = .{ min, max }, .entity_density = .{ low, high }, .handler_density = .{ 0.1, 0.4 } };
}

// Layout and paint recurse per level. Bound both tall shapes to 256 elements.
pub const families = [_]Family{
    .{ .name = "any", .mixed_changes = 192, .bounds = bounds(32, 256, 0.05, 0.5) },
    .{ .name = "wide", .mixed_changes = 16, .bounds = bounds(128, 2048, 0.05, 0.25).withTopologies(&.{.wide}) },
    .{ .name = "tall", .mixed_changes = 512, .bounds = bounds(32, 256, 0.05, 0.25).withTopologies(&.{ .deep, .narrow }) },
    .{ .name = "mixed", .mixed_changes = 192, .bounds = bounds(128, 1024, 0.05, 0.25).withTopologies(&.{.mixed}) },
    .{ .name = "dense-entities", .mixed_changes = 64, .bounds = bounds(128, 1024, 0.75, 1).withTopologies(&.{ .wide, .mixed }) },
};

pub const Share = struct {
    percent: usize,
    locality: gp.ChangeLocality = .localized,

    pub fn name(self: Share) String {
        return if (self.locality == .localized) "local" else "spread";
    }
    pub fn count(self: Share, elements: usize) usize {
        return if (self.percent == 0) 0 else @max(1, (self.percent * elements + 99) / 100);
    }
};
pub const shares = [_]Share{
    .{ .percent = 0 },                      .{ .percent = 1 },                       .{ .percent = 5 }, .{ .percent = 25 }, .{ .percent = 100 },
    .{ .percent = 5, .locality = .spread }, .{ .percent = 25, .locality = .spread },
};

pub const Operation = enum { full_refresh, unchanged, element_style, leaf_bounds, root_layout, insert_remove, reorder, hover, mixed, id_churn, changing_share };
pub const Variant = enum { randomized, cached, pathless };
pub const Scenario = struct {
    operation: Operation,
    variant: Variant = .randomized,

    pub fn config(self: Scenario, family: Family, seed: u64) Config {
        return family.sample(seed).withPaths(self.variant != .pathless).withCachedViews(self.variant == .cached)
            .withHoverStyles(self.operation == .hover or self.operation == .mixed)
            .withAnimationDensity(if (self.operation == .mixed) 0.15 else 0);
    }
};

const Totals = struct {
    elapsed: std.Io.Duration = .zero,
    iterations: u64 = 0,
    allocations: u64 = 0,

    fn add(self: *Totals, other: Totals) void {
        self.elapsed.nanoseconds += other.elapsed.nanoseconds;
        self.iterations += other.iterations;
        self.allocations += other.allocations;
    }
};

/// Owned by one suite. Labels are copied because the share label can live
/// in the caller's stack buffer. Repeated calibration draws merge by config.
pub const Summary = struct {
    const Seed = struct { config: Config, totals: Totals };
    const Row = struct { group: String, family: String, seeds: std.ArrayList(Seed) = .empty };
    allocator: Allocator,
    last: ?Config = null,
    rows: std.ArrayList(Row) = .empty,

    pub fn deinit(self: *Summary) void {
        for (self.rows.items) |*row| {
            self.allocator.free(row.group);
            row.seeds.deinit(self.allocator);
        }
        self.rows.deinit(self.allocator);
    }
    fn describe(self: *Summary, family: Family, config: Config, before: ?bench.AllocationStats, after: ?bench.AllocationStats) void {
        if (self.last) |last| if (std.meta.eql(last, config)) return;
        self.last = config;
        std.debug.print("{s} tree: {s}, {d} elements, {d}% entities, {d}% handlers", .{
            family.name, @tagName(config.topology), config.element_count, @as(usize, @intFromFloat(@round(config.entity_density * 100))), @as(usize, @intFromFloat(@round(config.handler_density * 100))),
        });
        if (before != null and after != null) std.debug.print("; window holds {d:.1} KB after the first frame", .{@as(f64, @floatFromInt(after.?.liveBytes() - before.?.liveBytes())) / 1024});
        std.debug.print("\n", .{});
    }

    fn record(self: *Summary, group: String, family: String, config: Config, totals: Totals) !void {
        const row = for (self.rows.items) |*row| {
            if (std.mem.eql(u8, row.group, group) and std.mem.eql(u8, row.family, family)) break row;
        } else blk: {
            try self.rows.ensureUnusedCapacity(self.allocator, 1);
            const copy = try self.allocator.dupe(u8, group);
            const new = self.rows.addOneAssumeCapacity();
            new.* = .{ .group = copy, .family = family };
            break :blk new;
        };
        for (row.seeds.items) |*seed| if (std.meta.eql(seed.config, config)) return seed.totals.add(totals);
        try row.seeds.append(self.allocator, .{ .config = config, .totals = totals });
    }

    fn means(seeds: []const Seed) ?[2]f64 {
        var sums: [2]f64 = @splat(0);
        var count: f64 = 0;
        for (seeds) |seed| {
            const totals = seed.totals;
            if (totals.iterations == 0) continue;
            const n: f64 = @floatFromInt(totals.iterations);
            const seconds = @as(f64, @floatFromInt(totals.elapsed.nanoseconds)) / std.time.ns_per_s;
            sums[0] += @log(@max(std.math.floatMin(f64), seconds / n));
            sums[1] += @log(@max(std.math.floatMin(f64), @as(f64, @floatFromInt(totals.allocations)) / n));
            count += 1;
        }
        if (count == 0) return null;
        return .{ @exp(sums[0] / count) * 1e6, @exp(sums[1] / count) };
    }

    pub fn print(self: *const Summary) void {
        if (self.rows.items.len == 0) return;
        std.debug.print("\nRandomizedTree family summary (geometric mean across seeds; includes Criterion warm-up)\n", .{});
        std.debug.print("  {s:<34} {s:<15} {s:>5} {s:>14} {s:>14}\n", .{ "group", "family", "seeds", "time/iter", "allocs/iter" });
        for (self.rows.items) |row| {
            std.debug.print("  {s:<34} {s:<15} {d:>5} ", .{ row.group, row.family, row.seeds.items.len });
            if (means(row.seeds.items)) |values| {
                std.debug.print("{d:>11.1} µs {d:>14.0}\n", .{ values[0], values[1] });
            } else std.debug.print("{s:>14}\n", .{"unavailable"});
        }
    }
};

fn earlier(_: void, a: Point, b: Point) bool {
    return switch (c.g.canonicalFloatCmp(a.y.value, b.y.value)) {
        .lt => true,
        .gt => false,
        .eq => c.g.canonicalFloatCmp(a.x.value, b.x.value) == .lt,
    };
}

/// Target the center of the clipped quad, ignoring hairlines. Sorting in
/// logical coordinates isolates the pointer path from scene ordering.
fn hoverTargets(a: Allocator, quads: []const @import("../../scene.zig").Quad, scale: f32) ![]Point {
    var targets: std.ArrayList(Point) = .empty;
    defer targets.deinit(a);
    for (quads) |quad| {
        const visible = quad.bounds.intersect(quad.content_mask.bounds);
        if (visible.size.width.value < 4 * scale or visible.size.height.value < 4 * scale) continue;
        const center = visible.center();
        try targets.append(a, point(px(center.x.value / scale), px(center.y.value / scale)));
    }
    std.mem.sort(Point, targets.items, {}, earlier);
    var count: usize = 0;
    for (targets.items) |p| {
        if (count != 0 and std.meta.eql(targets.items[count - 1], p)) continue;
        targets.items[count] = p;
        count += 1;
    }
    targets.items.len = count;
    return targets.toOwnedSlice(a);
}

const Step = struct {
    b: *bench.Benchmark,
    operation: Operation,
    share: Share,
    per_frame: usize,
    targets: []Point = &.{},
    element: ?u64 = null,
    index: usize = 0,
    totals: Totals = .{},
    previous: ?struct { time: Timestamp, stats: ?bench.AllocationStats } = null,

    fn prepare(self: *Step, tree: *Tree, w: *c.Window, _: *c.TreeCx) !void {
        switch (self.operation) {
            .element_style => self.element = tree.randomElementId(),
            .hover => self.targets = try hoverTargets(self.b.allocator, w.renderedScene().quads.items, w.scaleFactor()),
            else => {},
        }
    }

    pub fn call(self: *Step, tree: *Tree, w: *c.Window, cx: *c.TreeCx) !void {
        const now = Timestamp.now(self.b.io, .awake);
        const stats = self.b.allocationStats();
        if (self.previous) |last| {
            self.totals.elapsed.nanoseconds += last.time.durationTo(now).nanoseconds;
            self.totals.iterations += 1;
            if (stats) |end| self.totals.allocations += end.delta(last.stats.?).allocations;
        }
        self.previous = .{ .time = now, .stats = stats };
        switch (self.operation) {
            .full_refresh => w.refresh(),
            .unchanged => cx.notify(),
            .id_churn => tree.churnElementIds(cx),
            .element_style => if (self.element) |id| {
                _ = tree.alternateElementColor(id, cx);
            },
            .leaf_bounds => _ = try tree.applyMutation(.child_bounds, cx),
            .root_layout => _ = try tree.applyMutation(.root_bounds, cx),
            .insert_remove => _ = try tree.applyMutation(if (self.index % 2 == 0) .insert else .remove_leaf, cx),
            .reorder => _ = try tree.applyMutation(.reorder, cx),
            .hover => if (self.targets.len != 0) {
                _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = self.targets[self.index % self.targets.len] } });
            },
            .changing_share => if (self.per_frame == 0) {
                cx.notify();
            } else {
                _ = try tree.recolorChildren(self.per_frame, self.share.locality, cx);
            },
            .mixed => unreachable,
        }
        self.index += 1;
    }
};

pub fn measure(b: *bench.Benchmark, cx: *c.Cx, summary: *Summary, group: String, scenario: Scenario, family: Family, share: Share) !void {
    const config = scenario.config(family, b.seed);
    if (scenario.operation == .mixed) return measureMixed(cx, config, family.mixed_changes);
    const before = b.allocationStats();
    var mounted = try c.Mounted.init(cx, config, false);
    defer mounted.deinit();
    summary.describe(family, config, before, b.allocationStats());
    var step = Step{ .b = b, .operation = scenario.operation, .share = share, .per_frame = share.count(config.element_count) };
    defer b.allocator.free(step.targets);
    const Prepare = struct {
        step: *Step,
        pub fn call(self: *const @This(), tree: *Tree, w: *c.Window, ctx: *c.TreeCx) !void {
            try self.step.prepare(tree, w, ctx);
        }
    };
    try mounted.win.updateWindowEntity(&mounted.tree, &Prepare{ .step = &step });
    try cx.benchRenderer(&mounted.tree, &step);
    var buf: [128]u8 = undefined;
    try c.report(&mounted.win, try std.fmt.bufPrint(&buf, "{s}/{s}", .{ group, family.name }));
    try summary.record(group, family.name, config, step.totals);
}

const Mixed = struct {
    rng: Rng,
    input_rng: Rng,
    initial_size: usize,
    size: usize,
    cached: bool,

    const Change = union(enum) {
        mutate: Kind,
        recolor: usize,
        move: Point,
        scroll: struct { position: Point, delta: Point },
        focus,
        resize: Size,
        notify,
    };

    fn init(seed: u64, size: usize, cached: bool) Mixed {
        return .{ .rng = .init(seed ^ 0x6d69_7865_6421), .input_rng = .init(seed ^ 0x696e_7075_7473), .initial_size = size, .size = size, .cached = cached };
    }

    fn position(self: *Mixed) Point {
        const x = model.real(&self.input_rng, 0, 1000);
        return point(px(x), px(model.real(&self.input_rng, 0, 800)));
    }

    fn next(self: *Mixed) Change {
        const root = [_]Kind{ .root_color, .root_opacity, .root_border, .root_bounds, .root_clipping, .root_visibility };
        const child = [_]Kind{ .child_color, .child_opacity, .child_border };
        const kind: Kind = switch (self.rng.range(0, 99)) {
            0...29 => child[model.pick(&self.rng, child.len)],
            30...39 => .child_bounds,
            40...44 => .child_clipping,
            45...47 => .child_visibility,
            // Cached views omit ancestor visibility, just like the baseline.
            48...51 => root[model.pick(&self.rng, root.len - @intFromBool(self.cached))],
            52...63 => if (self.size < self.initial_size) .insert else if (model.chance(&self.rng, 0.5)) .remove else .remove_leaf,
            64...69 => .reorder,
            70...73 => return .{ .recolor = @max(self.size / 20, 1) },
            74...83 => return .{ .move = self.position() },
            84...91 => {
                const at = self.position();
                const distance = px(model.real(&self.input_rng, -160, 160));
                return .{ .scroll = .{ .position = at, .delta = if (model.chance(&self.input_rng, 0.8)) point(px(0), distance) else point(distance, px(0)) } };
            },
            92...94 => return .focus,
            95...97 => {
                const width = model.real(&self.input_rng, 480, 1600);
                return .{ .resize = .init(px(width), px(model.real(&self.input_rng, 360, 1000))) };
            },
            else => return .notify,
        };
        return .{ .mutate = kind };
    }

    fn account(self: *Mixed, mutation: gp.RandomizedElementTreeMutation) void {
        switch (mutation) {
            .inserted => self.size += 1,
            .removed => |edit| self.size -|= edit.removed_element_count,
            else => {},
        }
    }

    pub fn call(self: *Mixed, tree: *Tree, w: *c.Window, cx: *c.TreeCx) !?Size {
        switch (self.next()) {
            .mutate => |kind| self.account(try tree.applyMutation(kind, cx)),
            .recolor => |count| _ = try tree.recolorChildren(count, .spread, cx),
            .move => |at| _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = at } }),
            .scroll => |ev| _ = try w.dispatchEvent(&.{ .scroll = .{ .position = ev.position, .delta = .{ .pixels = ev.delta } } }),
            .focus => w.focusNext(),
            .resize => |size| return size,
            .notify => cx.notify(),
        }
        return null;
    }
};

const MixedRun = struct {
    mounted: c.Mounted,
    workload: Mixed,
    changes: usize,

    pub fn deinit(self: *MixedRun) void {
        self.mounted.deinit();
    }

    fn run(self: *MixedRun, cx: *c.Cx) !c.Task(void) {
        for (0..self.changes) |_| {
            // Resize outside the update, when the host can deliver callbacks.
            if (try self.mounted.win.updateWindowEntity(&self.mounted.tree, &self.workload)) |size|
                try self.mounted.win.simulateResize(size);
            try cx.runUntilIdle();
        }
        return .ready({});
    }
};

pub fn measureMixed(cx: *c.Cx, config: Config, changes: usize) !void {
    const Setup = struct {
        config: Config,
        changes: usize,
        pub fn call(self: *const @This(), context: *c.Cx) !MixedRun {
            const mounted = try c.Mounted.init(context, self.config, false);
            return .{ .mounted = mounted, .workload = .init(self.config.seed, mounted.read().model().descendantCount(), self.config.cached_views), .changes = self.changes };
        }
    };
    try cx.benchBatchedTask(&Setup{ .config = config, .changes = changes }, MixedRun.run);
}

test "tree workload sampled shapes, shares and deterministic mixed changes" {
    const t = std.testing;
    for (families, [_]usize{ 192, 16, 512, 192, 64 }) |family, changes| {
        try t.expectEqual(changes, family.mixed_changes);
        for (0..32) |seed| {
            const config = family.sample(seed);
            try t.expectEqual(config, family.sample(seed));
            try t.expect(config.element_count >= family.bounds.element_count[0] and config.element_count <= family.bounds.element_count[1]);
            try t.expect(std.mem.indexOfScalar(model.Topology, family.bounds.topologies, config.topology) != null);
            try t.expect(config.entity_density >= family.bounds.entity_density[0] and config.entity_density <= family.bounds.entity_density[1]);
            try t.expect(config.handler_density >= 0.1 and config.handler_density <= 0.4);
            const cached = (Scenario{ .operation = .mixed, .variant = .cached }).config(family, seed);
            try t.expectEqual(config.withHoverStyles(true).withCachedViews(true).withAnimationDensity(0.15), cached);
        }
    }
    for (shares, [_]usize{ 0, 2, 6, 26, 101, 6, 26 }) |share, count| try t.expectEqual(count, share.count(101));
    for ([_]bool{ false, true }) |cached| {
        var seen: std.EnumSet(std.meta.Tag(Mixed.Change)) = .empty;
        var visibility = false;
        for (0..10) |seed| {
            var tree = try Tree.fromConfig(t.allocator, Config.init(seed, 45));
            defer tree.deinit();
            var mixed = Mixed.init(seed, 45, cached);
            var replay = mixed;
            var independent = mixed;
            for (0..512) |_| {
                const change = mixed.next();
                try t.expectEqualDeep(change, replay.next());
                _ = independent.position();
                const other = independent.next();
                try t.expectEqual(std.meta.activeTag(change), std.meta.activeTag(other));
                seen.insert(std.meta.activeTag(change));
                switch (change) {
                    .mutate => |kind| {
                        try t.expectEqual(kind, other.mutate);
                        if (kind == .root_visibility) visibility = true;
                        const actual = try tree.applyMutationWithoutNotification(kind);
                        mixed.account(actual);
                        replay.account(actual);
                        independent.account(actual);
                        try t.expectEqual(tree.model().descendantCount(), mixed.size);
                    },
                    .resize => |s| try t.expect(s.width.value >= 480 and s.width.value < 1600 and s.height.value >= 360 and s.height.value < 1000),
                    .scroll => |ev| try t.expect(ev.delta.x.value == 0 or ev.delta.y.value == 0),
                    .move => |p| try t.expect(p.x.value >= 0 and p.x.value < 1000 and p.y.value >= 0 and p.y.value < 800),
                    .recolor => |n| try t.expectEqual(@max(1, mixed.size / 20), n),
                    else => {},
                }
            }
        }
        try t.expectEqual(!cached, visibility);
        try t.expectEqual(std.enums.values(std.meta.Tag(Mixed.Change)).len, seen.count());
    }
}

test "tree workload summary merges repeated configs and weights each seed equally" {
    const t = std.testing;
    var s = Summary{ .allocator = t.allocator };
    defer s.deinit();
    const a = families[0].sample(0);
    const b = families[0].sample(1);
    try s.record("hover", "any", a, .{});
    try t.expectEqual(null, Summary.means(s.rows.items[0].seeds.items));
    for (0..2) |_| try s.record("hover", "any", a, .{ .iterations = 4, .allocations = 16, .elapsed = .fromMicroseconds(16) });
    try s.record("hover", "any", b, .{ .iterations = 1, .allocations = 9, .elapsed = .fromMicroseconds(9) });
    try t.expectEqual(2, s.rows.items[0].seeds.items.len);
    const means = Summary.means(s.rows.items[0].seeds.items).?;
    for (means) |value| try t.expectApproxEqAbs(6.0, value, 1e-9);
}

fn targetAllocationCase(a: Allocator) !void {
    const Rect = c.g.Bounds(c.g.ScaledPixels);
    const rect = struct {
        fn make(x: f32, y: f32, width: f32, height: f32) Rect {
            return .init(.init(.init(x), .init(y)), .init(.init(width), .init(height)));
        }
    }.make;
    const mask = rect(4, 4, 40, 40);
    const Quad = @import("../../scene.zig").Quad;
    const quads = [_]Quad{
        .{ .bounds = rect(8, 24, 12, 12), .content_mask = .{ .bounds = mask } },
        .{ .bounds = rect(32, 0, 16, 12), .content_mask = .{ .bounds = mask } },
        .{ .bounds = rect(8, 24, 12, 12), .content_mask = .{ .bounds = mask } },
        .{ .bounds = rect(0, 0, 12, 12), .content_mask = .{ .bounds = mask } },
        .{ .bounds = rect(0, 6, 11, 20), .content_mask = .{ .bounds = mask } },
        .{ .bounds = rect(25, 40, 12, 20), .content_mask = .{ .bounds = mask } },
    };
    const targets = try hoverTargets(a, &quads, 2);
    defer a.free(targets);
    try std.testing.expectEqualSlices(Point, &.{ point(px(4), px(4)), point(px(19), px(4)), point(px(7), px(15)) }, targets);
    const empty = try hoverTargets(a, &.{}, 1);
    defer a.free(empty);
    try std.testing.expectEqual(0, empty.len);
    var summary = Summary{ .allocator = a };
    defer summary.deinit();
    try summary.record("changing share f5-spread", "wide", families[1].sample(0), .{});
}

test "tree workload clipped hover positions, duplicate and hairline rejection and allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, targetAllocationCase, .{});
}

test "tree workload measured work counters separate cached recolors from full refresh" {
    const t = std.testing;
    const bc = @import("../../bench_context.zig");
    const metrics = @import("../../bench_metrics.zig");
    const a = t.allocator;
    var platform = try bc.BenchPlatform.init(a, t.io, .{ .workers = 2 });
    defer platform.deinit();
    var timer = try metrics.BenchMeasurement.init(a, metrics.WallTime.init(t.io));
    defer timer.deinit();
    var bencher = bc.Bencher.init(&timer, 2);
    var cx = try c.Cx.init(&platform, "work", &bencher);
    defer cx.deinit();
    var b = bench.Benchmark{ .allocator = a, .io = t.io, .seed = 0, .group = "CachedTree", .config = .{}, .options = .{}, .measurement = try .init(.wall_time, null) };
    const reset = struct {
        fn counters(tree: *Tree, _: *c.TreeCx) void {
            tree.resetWorkCounters();
        }
    }.counters;
    const config = Config.init(0, 16).withEntityDensity(1).withHandlerDensity(1).withCachedViews(true).withPaths(false);
    var mounted = try c.Mounted.init(&cx, config, false);
    defer mounted.deinit();
    const work = mounted.read().workCounters();
    try mounted.tree.update(&cx, reset);
    var step = Step{ .b = &b, .operation = .full_refresh, .per_frame = 0, .share = shares[0] };
    try cx.benchRenderer(&mounted.tree, &step);
    try t.expectEqual(2, work.root_render_count);
    try t.expectEqual(32, work.entity_render_count);
    try t.expectEqual(32, work.element_render_count);
    try t.expectEqual(64, work.handler_registration_count);
    try t.expectEqual(1, step.totals.iterations);
    try mounted.tree.update(&cx, reset);
    step = .{ .b = &b, .operation = .element_style, .element = 5, .per_frame = 0, .share = shares[0] };
    try cx.benchRenderer(&mounted.tree, &step);
    try t.expectEqualSlices(u64, &.{ 5, 5 }, work.rendered_entity_ids.items);
    try t.expectEqual(2, work.element_render_count);
    try t.expectEqual(4, work.handler_registration_count);
    try t.expectEqual(4, cx.report().frame_snapshot.draw.len());
}
