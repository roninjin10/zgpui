//! Inline fixture properties from crates/gpui/src/randomized_element_tree.rs.
//! Zig rewrite under Apache-2.0, zed-industries/gpui 8033604e6b36.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const api = @import("../randomized_element_tree.zig");
const m = @import("model.zig");
const Tree = api.RandomizedElementTree;
const Config = m.Config;
const Kind = api.RandomizedElementTreeMutationKind;
const App = @import("../app.zig").App;
const Cx = @import("../app.zig").Context(Tree);
const W = @import("../window.zig").Window;

test "GPUI tree bounds, repeatable draws and density normalization" {
    // Keep the external replay seed mapped to the same workspace fixture.
    var replay = m.Rng.init(29);
    try t.expectEqual(@as(u64, 3980868112766626716), replay.random(u64));
    const bounds = m.Bounds.init(.{ 32, 256 }).withTopologies(&.{ .deep, .narrow }).withEntityDensity(.{ 0.1, 0.5 }).withHandlerDensity(.{ 0.25, 0.25 });
    var seen = std.EnumSet(m.Topology).empty;
    for (0..64) |seed| {
        var r = m.Rng.init(seed);
        const config = bounds.sample(&r);
        try t.expect(config.element_count >= 32 and config.element_count <= 256 and config.topology.isTall());
        try t.expect(config.entity_density >= 0.1 and config.entity_density <= 0.5);
        try t.expectEqual(0.25, config.handler_density);
        r = .init(seed);
        try t.expectEqual(config, bounds.sample(&r));
        seen.insert(config.topology);
    }
    try t.expectEqual(2, seen.count());
    const cfg = Config.init(0, 0).withEntityDensity(std.math.nan(f64)).withHandlerDensity(-1).withAnimationDensity(2);
    try t.expect(cfg.entity_density == 0 and cfg.handler_density == 0 and cfg.animation_density == 1);
}
fn checkModel(state: *const m.Snapshot) !void {
    const nodes = state.nodes.items;
    try t.expectEqual(nodes.len, state.positions.count());
    for (nodes, 0..) |*n, i| {
        try t.expectEqual(i, state.positions.get(n.id).?);
        try t.expect(n.end > i and n.end <= nodes.len);
        if (n.end < nodes.len) try t.expect(nodes[n.end].depth <= n.depth);
        if (n.parent) |id| {
            const parent = state.node(id).?;
            try t.expect(n.depth == parent.depth + 1 and i < parent.end and n.index < parent.child_count);
            try t.expectEqual(if (n.is_entity) n.id else parent.owner, n.owner);
        } else try t.expect(n.index < state.root_count and n.depth == 1);
        var child = i + 1;
        for (0..n.child_count) |j| {
            try t.expectEqual(j, nodes[child].index);
            try t.expectEqual(n.id, nodes[child].parent.?);
            child = nodes[child].end;
        }
        try t.expectEqual(n.end, child);
    }
}
test "GPUI tree topology, stable IDs, snapshots, mutation stream and empty fallback" {
    for (0..4) |seed| {
        var tree = try Tree.init(a, seed, 64);
        defer tree.deinit();
        var copy = try tree.snapshot();
        defer copy.deinit();
        try checkModel(&copy);
        if (seed == 0) try t.expect(copy.maxDepth() == 1 and copy.root_count == 64);
        if (seed == 1) try t.expect(copy.maxDepth() == 64 and copy.root_count == 1);
        if (seed == 3) try t.expect(copy.maxDepth() > 1);
        const ids = try copy.elementIds(a);
        defer a.free(ids);
        for (Kind.all[8..20]) |kind| {
            _ = try tree.applyMutationWithoutNotification(kind);
            for (tree.model().nodes.items, ids) |*n, id| try t.expectEqual(id, n.id);
        }
        var replay = try Tree.init(a, seed, 64);
        defer replay.deinit();
        for (Kind.all[8..20]) |kind| _ = try replay.applyMutationWithoutNotification(kind);
        for (0..100) |_| {
            try t.expectEqualDeep(try tree.mutate(), try replay.mutate());
            try checkModel(tree.model());
        }
        try t.expectEqual(64, copy.descendantCount());
        try t.expectEqualDeep(tree.model().nodes.items, replay.model().nodes.items);
    }
    var empty = try Tree.init(a, 2, 0);
    defer empty.deinit();
    try t.expect(empty.model().maxDepth() == 0 and empty.randomElementId() == null and empty.removeChild() == null);
    for (Kind.all[8..]) |kind| {
        const edit = try empty.applyMutationWithoutNotification(kind);
        try t.expect(edit == .inserted);
        try t.expectEqual(edit.inserted.element_id, empty.removeChild().?.removed.element_id);
    }
}
fn allocationCase(alloc: std.mem.Allocator) !void {
    var tree = try Tree.fromConfig(alloc, Config.controls(4, 17));
    defer tree.deinit();
    var snap = try tree.snapshot();
    defer snap.deinit();
    var other = try Tree.fromSnapshot(alloc, &snap);
    defer other.deinit();
    for (0..16) |_| _ = try other.insertChild();
    while (other.removeChild()) |_| {}
}
test "GPUI tree model releases partial allocations" {
    try t.checkAllAllocationFailures(a, allocationCase, .{});
}

const text = @import("../text_system.zig");
const g = @import("../geometry.zig");
const px = g.px;
const viewport = g.size(px(1200), px(900));

test "GPUI tree actual persistent renders and counter invalidation" {
    var app = try App.init(a, t.io);
    defer app.deinit();
    var fonts = text.NoopTextSystem.init();
    var system = try text.TextSystem.init(a, t.io, .init(&fonts));
    defer system.deinit();
    var handle = try Tree.create(&app, Config.init(0, 16).withEntityDensity(1).withHandlerDensity(1));
    defer handle.deinit();
    const w = try W.create(&app, &system, .{ .viewport = viewport, .root_view = handle.entityId() });
    defer w.destroy();
    const scene = try w.draw(try handle.clone());
    api.reportSceneStats(scene, "initial");
    try t.expect(scene.primitiveCounts().paths > 0);
    const work = handle.read(&app).workCounters();
    try t.expect(work.root_render_count == 1 and work.entity_render_count == 16 and work.element_render_count == 16 and work.handler_registration_count == 32);
    try handle.update(&app, struct {
        fn reset(tree: *Tree, _: *Cx) void {
            tree.resetWorkCounters();
        }
    }.reset);
    const edit = try handle.update(&app, &Tree.Edit{ .kind = .child_color });
    try t.expect(w.dirty);
    _ = try w.draw(try handle.clone());
    try t.expect(work.root_render_count >= 1 and work.element_render_count >= 1 and work.handler_registration_count >= 2);
    try t.expect(std.mem.indexOfScalar(u64, work.rendered_entity_ids.items, edit.child_color.element_id) != null);
}

test "GPUI tree cached siblings reuse their frames after a single owner changes" {
    const config = Config.init(0, 16).withEntityDensity(1).withCachedViews(true).withPaths(false);
    const f = try api.Fixture.init(a, t.io, config);
    defer f.deinit();
    try f.draw();
    try f.draw();
    try f.root.update(&f.app, struct {
        fn reset(tree: *Tree, _: *Cx) void {
            tree.resetWorkCounters();
        }
    }.reset);
    const change = try f.edit(.child_color);
    try f.draw();
    const work = f.tree().workCounters();
    try t.expectEqualSlices(u64, &.{change.child_color.element_id}, work.rendered_entity_ids.items);
    try t.expectEqual(1, work.element_render_count);
}

test "GPUI tree every mutation agrees with fresh output" {
    const fixture = try api.Fixture.init(a, t.io, Config.oracle(0).withTopology(.wide).withHoverStyles(false));
    defer fixture.deinit();
    for (Kind.all) |kind| {
        errdefer std.debug.print("mutation {s}\n", .{@tagName(kind)});
        _ = try fixture.edit(kind);
        try fixture.checkFresh();
        if (kind == .root_visibility) {
            _ = try fixture.edit(kind);
            try fixture.draw();
        }
    }
}
test "GPUI tree controls exercise input and paint" {
    const f = try api.Fixture.init(a, t.io, Config.controls(0, 256));
    defer f.deinit();
    var initial = try f.observe(false);
    defer initial.deinit();
    try t.expect(initial.counts.paths > 0 and initial.counts.monochrome_sprites > 0 and initial.counts.polychrome_sprites > 0);
    try t.expect(initial.frame.tabs.len > 0 and initial.frame.tree.items.len > 0);
    var focus: ?usize = null;
    for (0..12) |step| {
        errdefer std.debug.print("control step {d}\n", .{step});
        try Tree.controlUpdate(&f.root, step, f.window, &f.app);
        try f.draw();
        var frame = try api.SceneSnapshot.capture(f.window);
        defer frame.deinit();
        switch (step) {
            1 => {
                try f.advance(.fromMilliseconds(600));
                var tip = try f.observe(false);
                defer tip.deinit();
                try t.expect(std.mem.findScalar(bool, tip.frame.tooltips, true) != null);
            },
            3 => try t.expect(f.window.pointer.hasActiveDrag()),
            5 => try t.expect(!f.window.pointer.hasActiveDrag()),
            6 => {
                focus = frame.frame.focus_index;
                try t.expect(focus != null);
            },
            7 => try t.expect(focus != frame.frame.focus_index),
            8 => try t.expect(f.tree().shared.resources.scrolls.get(std.math.maxInt(u64)).?.offset().y.value < 0),
            11 => try t.expect(frame.frame.tooltips.len == 0),
            else => {},
        }
    }
    try f.root.update(&f.app, struct {
        fn toggle(tree: *Tree, cx: *Cx) !void {
            tree.resetWorkCounters();
            try tree.toggleSharedStyle(cx);
        }
    }.toggle);
    try f.draw();
    try t.expect(f.tree().workCounters().entity_render_count > 1);
}

const seeds = @import("../seeds.zig");
const fast = if (@import("builtin").link_libc) std.heap.c_allocator else std.heap.smp_allocator;
const Suite = enum { incremental, cached_updates, cached_frames, workspace, controls, cached_controls, layout, cached_layout, adjacent_hover, cached_adjacent_hover };

fn histories(suite: Suite, iterations: u64, explicit: []const u64) !void {
    var cases = try seeds.calculateSeeds(iterations, explicit);
    while (cases.next()) |seed| {
        errdefer std.debug.print("replay {s} with SEED={d} ITERATIONS=1\n", .{ @tagName(suite), seed });
        var r = m.Rng.init(seed);
        if (suite == .layout or suite == .cached_layout) {
            try api.compareLayoutCache(fast, t.io, &r, suite == .cached_layout);
            continue;
        }
        const tree_seed = r.random(u64);
        const config = switch (suite) {
            .workspace, .adjacent_hover, .cached_adjacent_hover => Config.workspace(tree_seed, 64).withCachedViews(suite == .cached_adjacent_hover),
            .controls, .cached_controls => Config.controls(tree_seed, 128).withCachedViews(suite == .cached_controls),
            .incremental => Config.oracle(tree_seed),
            .cached_updates => Config.oracle(tree_seed).withCachedViews(true).withHoverStyles(false),
            .cached_frames => Config.oracle(tree_seed).withCachedViews(true),
            else => unreachable,
        };
        const driver: api.FrameDriver = switch (suite) {
            .cached_updates => .cached_updates,
            .adjacent_hover, .cached_adjacent_hover => .adjacent_hover,
            else => .when_dirty,
        };
        try api.compareFrames(fast, t.io, config, driver, &r);
    }
}
test "GPUI tree incremental frames match forced refresh" {
    try histories(.incremental, 4, &.{});
}
test "GPUI tree cached updates match forced refresh" {
    try histories(.cached_updates, 4, &.{});
}
test "GPUI tree cached frames match forced refresh" {
    try histories(.cached_frames, 1, &.{ 2, 7, 16 });
}
test "GPUI tree workspace frames match forced refresh" {
    try histories(.workspace, 2, &.{29});
}
test "GPUI tree controls match forced refresh" {
    try histories(.controls, 2, &.{});
}
test "GPUI tree cached controls match forced refresh" {
    try histories(.cached_controls, 2, &.{});
}
test "GPUI tree layout cache matches rebuilding every frame" {
    try histories(.layout, 2, &.{14});
}
test "GPUI tree cached entities match rebuilding layout" {
    try histories(.cached_layout, 2, &.{});
}

test "GPUI tree localized recoloring and observer counts" {
    const f = try api.Fixture.init(a, t.io, Config.init(11, 200).withTopology(.mixed).withEntityDensity(0.1));
    defer f.deinit();
    try f.root.update(&f.app, struct {
        fn check(tree: *Tree, cx: *Cx) !void {
            const local = try tree.recolorChildren(20, .localized, cx);
            const spread = try tree.recolorChildren(20, .spread, cx);
            try t.expect(local.recolored == 20 and spread.recolored == 20);
            try t.expect(local.notified >= 1 and local.notified <= spread.notified);
            const all = try tree.recolorChildren(9999, .spread, cx);
            try t.expectEqual(200, all.recolored);
            try t.expectEqual(tree.model().entityCount() + 1, all.notified);
            try t.expectEqual(0, (try tree.recolorChildren(0, .localized, cx)).notified);
        }
    }.check);
}

test "GPUI tree seeded full render equivalence across topologies and empty" {
    var cases = try seeds.calculateSeeds(1, &.{});
    while (cases.next()) |seed| {
        for (0..5) |index| {
            const tree_seed = if (index == 4) seed else (seed & ~@as(u64, 3)) | index;
            const config = Config.init(tree_seed, if (index == 4) 0 else 64).withEntityDensity(0.2).withHandlerDensity(0.2);
            const f = try api.Fixture.init(fast, t.io, config);
            defer f.deinit();
            errdefer std.debug.print("SEED={d} ITERATIONS=1 config {any}\n", .{ seed, config });
            try f.checkFresh();
            for (0..32) |i| {
                const change = switch (i) {
                    0 => try f.edit(.insert),
                    1 => try f.edit(.remove),
                    else => try f.root.update(&f.app, Tree.applyRandomMutation),
                };
                errdefer std.debug.print("step {d} applied {any}\n", .{ i, change });
                try f.checkFresh();
            }
        }
    }
}

test {
    _ = @import("lifecycle.zig");
}

test "GPUI tree shrinkable render history" {
    var cases = try seeds.calculateSeeds(4, &.{});
    while (cases.next()) |seed| try api.RenderHistory.generate(seed).verify(fast, t.io);
}
test "GPUI tree workspace adjacent hover seed 29" {
    // A bounds mutation moves the row under the stationary pointer. Moving
    // back to the previous target must repaint both siblings, even when
    // the last input event and current input event hit the same element.
    try histories(.adjacent_hover, 1, &.{29});
    try histories(.cached_adjacent_hover, 1, &.{29});
}

test "GPUI tree animation density and pathless workloads" {
    const config = Config.init(0, 12).withPaths(false).withEntityDensity(1).withAnimationDensity(1);
    const fixture = try api.Fixture.init(a, t.io, config);
    defer fixture.deinit();
    for (fixture.tree().model().nodes.items) |*node| try t.expect(node.features.animated);
    try fixture.draw();
    try t.expectEqual(0, fixture.window.scene().primitiveCounts().paths);
    try t.expect(fixture.window.dirty);
    try fixture.draw();
    try t.expectEqual(24, fixture.tree().workCounters().entity_render_count);
}

test "GPUI tree controls generate large nonvirtualized panes" {
    var tree = try Tree.fromConfig(a, Config.controls(7, 10000));
    defer tree.deinit();
    try checkModel(tree.model());
    try t.expect(tree.model().maxDepth() >= 8);
    try t.expect(tree.model().root_count > 1000);
    try t.expect(tree.model().node(0).?.is_entity and tree.model().node(1).?.is_entity);
}

test "GPUI tree bench uses the measured allocator for real cached frames" {
    const bench = @import("../bench.zig");
    const Target = struct {
        fixture: *api.Fixture,
        pub fn call(self: *@This()) !void {
            _ = try self.fixture.edit(.child_color);
            try self.fixture.draw();
        }
        fn run(b: *bench.Benchmark) !void {
            const f = try api.Fixture.init(b.allocator, b.io, Config.oracle(b.seed).withCachedViews(true));
            defer f.deinit();
            try f.draw();
            var target = @This(){ .fixture = f };
            try b.measure("child-color", &target);
            try t.expectEqual(4, f.window.generation);
        }
        fn report(_: ?*anyopaque, result: bench.MetricReport) !void {
            try t.expect((try result.primary()) > 0);
            try t.expectEqual(2, result.iterations);
        }
    };
    try bench.benchMain(t.io, .{ .backing_allocator = a, .mode = .allocations, .environment = .{}, .report = Target.report }, .{bench.benchGroup("tree", .{ .sample_size = 2 }, .{Target.run})});
}
