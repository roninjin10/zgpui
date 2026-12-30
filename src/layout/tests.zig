//! Regression and differential tests for the Apache-2.0 Zig rewrite of
//! crates/gpui/src/taffy.rs. Exercise the public engine without a renderer.

const std = @import("std");
const t = std.testing;
const g = @import("../geometry.zig");
const l = @import("../layout.zig");
const Engine = l.TaffyLayoutEngine;
const Style = l.LayoutStyle;
const Id = l.LayoutId;
const px = g.px;
const rem = px(16);
const max_space = l.AvailableSpace.maxSize();
const Size = g.Size(g.Pixels);
const Bounds = g.Bounds(g.Pixels);

fn size(w: f32, h: f32) Size {
    return .init(px(w), px(h));
}

fn available(w: f32, h: f32) l.Constraints {
    return l.AvailableSpace.fromSize(size(w, h));
}

fn fixed(w: f32, h: f32) Style {
    return .{ .size = .init(.from(px(w)), .from(px(h))) };
}

fn bounds(x: f32, y: f32, w: f32, h: f32) Bounds {
    return .init(.init(px(x), px(y)), size(w, h));
}

test "default box projection restores child geometry across repeated cache hits and padding changes" {
    var engine = Engine.init(t.allocator);
    defer engine.deinit();
    var patch = @import("../style.zig").StyleRefinement{
        .size = .{ .width = .from(px(100)), .height = .from(px(50)) },
    };
    var prior: ?Id = null;
    for ([_]f32{ 0, 0, 7, 0, 4, 4, 0 }) |pad| {
        const leaf = try engine.requestLayout(2, fixed(5, 5), rem, 1, &.{});
        patch.padding.left = if (pad == 0) null else .from(px(pad));
        const root = if (Style.projectDefaultBox(&patch)) |fields|
            try engine.requestDefaultBoxLayout(1, &fields, rem, 1, &.{leaf})
        else
            try engine.requestLayout(1, Style.fromRefinement(&patch), rem, 1, &.{leaf});
        if (prior) |id| try t.expectEqual(id, root);
        prior = root;
        try engine.computeLayout(root, max_space, 1, {});
        try t.expectEqual(bounds(0, 0, 100, 50), try engine.layoutBounds(root, 1));
        try t.expectEqual(bounds(pad, 0, 5, 5), try engine.layoutBounds(leaf, 1));
        engine.clear();
    }
}

test "cached compact projections match fresh resolved block, flex and grid trees" {
    const s = @import("../style.zig");
    const Tree = struct {
        fn draw(engine: *Engine, patch: *const s.StyleRefinement, scale: f32, em: g.Pixels, compact: bool) ![3]Bounds {
            engine.clearIfScaleFactorChanged(scale);
            const first = try engine.requestLayout(2, fixed(11, 9), em, scale, &.{});
            const second = try engine.requestLayout(3, fixed(21, 13), em, scale, &.{});
            const children = [_]Id{ first, second };
            const fields = if (compact) Style.projectDefaultBox(patch) else null;
            const root = if (fields) |*projected|
                try engine.requestDefaultBoxLayout(1, projected, em, scale, &children)
            else
                try engine.requestStyledLayout(1, &(s.Style{}).refined(patch.*), em, scale, &children);
            try engine.computeLayout(root, available(300, 160), scale, {});
            defer engine.clear();
            return .{ try engine.layoutBounds(root, scale), try engine.layoutBounds(first, scale), try engine.layoutBounds(second, scale) };
        }
    };
    var gen = std.Random.DefaultPrng.init(0x623bf31);
    const random = gen.random();
    var retained = Engine.init(t.allocator);
    defer retained.deinit();
    var patch: s.StyleRefinement = .{};
    for (0..256) |frame| {
        // Reuse each request twice, then alternate compact and full boxes.
        if (frame % 2 == 0) {
            patch = .{
                .display = ([_]l.Display{ .block, .flex, .grid })[random.uintLessThan(usize, 3)],
                .flex_direction = random.enumValue(l.FlexDirection),
                .align_items = random.enumValue(l.AlignItems),
                .size = .{ .width = .from(px(80.5)), .height = .from(px(60.25)) },
                .min_size = .{ .width = if (random.boolean()) .from(g.rems(6)) else .from(px(0)) },
            };
            if (patch.display == .grid) patch.grid_cols = .{ .repeat = random.intRangeLessThan(u16, 1, 4) };
            if (frame % 4 == 2) patch.padding.left = .from(g.relative(0.125));
        }
        const scale: f32 = if (frame % 32 < 16) 1.25 else 2;
        const em = px(if (frame % 16 < 8) 16 else 13);
        var fresh = Engine.init(t.allocator);
        defer fresh.deinit();
        const expected = try Tree.draw(&fresh, &patch, scale, em, false);
        const actual = try Tree.draw(&retained, &patch, scale, em, true);
        errdefer std.debug.print("layout projection mismatch at frame {d}\n", .{frame});
        try t.expectEqualDeep(expected, actual);
    }
}

test "a stretched root restored as a child and an explicit axis preserved" {
    var engine = Engine.init(t.allocator);
    defer engine.deinit();
    const root = try engine.requestLayout(0, .{}, rem, 1.5, &.{});
    try engine.stretchAutoSizeToFill(root, size(201, 101), 1.5);
    try engine.computeLayout(root, max_space, 1.5, {});
    try t.expectEqual(size(301.0 / 1.5, 151.0 / 1.5), (try engine.layoutBounds(root, 1.5)).size);
    engine.clear();
    const child = try engine.requestLayout(0, .{}, rem, 1.5, &.{});
    try t.expectEqual(root, child);
    const parent = try engine.requestLayout(0, .{ .size = .init(.from(px(100)), .auto) }, rem, 1.5, &.{child});
    try engine.stretchAutoSizeToFill(parent, size(200, 80), 1.5);
    try engine.computeLayout(parent, max_space, 1.5, {});
    try t.expectEqual(bounds(0, 0, 100, 80), try engine.layoutBounds(parent, 1.5));
    try t.expectEqual(bounds(0, 0, 100, 0), try engine.layoutBounds(child, 1.5));
    try t.expectEqual(1, engine.requestedScopeCount());
}

test "unrequested ancestors detach when a previous descendant becomes the root" {
    var engine = Engine.init(t.allocator);
    defer engine.deinit();
    const leaf = try engine.requestLayout(0, fixed(5, 5), rem, 1, &.{});
    const mid = try engine.requestLayout(0, .{ .padding = .all(.from(px(7))) }, rem, 1, &.{leaf});
    const root = try engine.requestLayout(0, .{ .padding = .all(.from(px(10))) }, rem, 1, &.{mid});
    try engine.computeLayout(root, max_space, 1, {});
    try t.expectEqual(bounds(17, 17, 5, 5), try engine.layoutBounds(leaf, 1));
    try t.expectEqual(2, try engine.countAllChildren(root));
    try t.expectEqual(3, try engine.maxDepth(root));
    const edges = try engine.getEdges(root);
    defer t.allocator.free(edges);
    try t.expectEqualSlices(l.Edge, &.{ .{ .parent = root, .child = mid }, .{ .parent = mid, .child = leaf } }, edges);
    engine.clear();
    const current = try engine.requestLayout(0, fixed(50, 50), rem, 1, &.{});
    try t.expectEqual(leaf, current);
    try engine.computeLayout(current, max_space, 1, {});
    try t.expectEqual(bounds(0, 0, 50, 50), try engine.layoutBounds(current, 1));
    try t.expectEqual(0, try engine.countAllChildren(mid));
}

test "hidden subtree is measured again when shown and rem changes invalidate resolved lengths" {
    var engine = Engine.init(t.allocator);
    defer engine.deinit();
    const sized = Style{ .size = .init(.from(g.rems(2.5)), .from(g.rems(1.25))) };
    for ([_]bool{ false, false, true, false, true, true, true }, [_]f32{ 16, 16, 16, 16, 16, 13, 13 }) |shown, em| {
        const leaf = try engine.requestLayout(1, sized, px(em), 1, &.{});
        const wrapper = try engine.requestLayout(1, .{ .display = if (shown) .block else .none }, px(em), 1, &.{leaf});
        const root = try engine.requestLayout(2, .{ .display = .flex }, px(em), 1, &.{wrapper});
        try engine.computeLayout(root, max_space, 1, {});
        try t.expectEqual(if (!shown) size(0, 0) else if (em == 16) size(40, 20) else size(32, 16), (try engine.layoutBounds(leaf, 1)).size);
        engine.clear();
    }
}

test "flex shares close at absolute edges and recomputation drops descendant bounds" {
    var engine = Engine.init(t.allocator);
    defer engine.deinit();
    const share = Style{ .flex_grow = 1, .flex_basis = .ZERO };
    var ids: [3]Id = undefined;
    for (&ids) |*id| id.* = try engine.requestLayout(1, share, rem, 1, &.{});
    const row = try engine.requestLayout(1, .{ .display = .flex }, rem, 1, &ids);
    const root = try engine.requestLayout(2, .{ .padding = .{ .top = .from(px(4)) } }, rem, 1, &.{row});
    for ([_]f32{ 101, 97, 302, 1, 0, 102, 101 }) |width| {
        try engine.computeLayout(root, available(width, 100), 1, {});
        var prior: f32 = 0;
        for (ids, 1..) |child, i| {
            const box = try engine.layoutBounds(child, 1);
            try t.expectEqual(prior, box.origin.x.value);
            try t.expectEqual(4, box.origin.y.value);
            prior += box.size.width.value;
            try t.expectEqual(l.roundHalfTowardZero(width * @as(f32, @floatFromInt(i)) / 3), prior);
        }
        try t.expectEqual(width, prior);
    }
}

test "wrap, reverse order, relative offset and absolute positioning" {
    var engine = Engine.init(t.allocator);
    defer engine.deinit();
    var children: [4]Id = undefined;
    for (children[0..3]) |*id| id.* = try engine.requestLayout(1, fixed(30, 10), rem, 1, &.{});
    var absolute = fixed(5, 6);
    absolute.position = .absolute;
    absolute.inset.right = .from(px(7));
    absolute.inset.bottom = .from(px(9));
    children[3] = try engine.requestLayout(1, absolute, rem, 1, &.{});
    var style = fixed(70, 40);
    style.display = .flex;
    style.flex_direction = .row_reverse;
    style.flex_wrap = .wrap;
    style.gap = .init(.from(px(4)), .from(px(2)));
    style.align_content = .start;
    const root = try engine.requestLayout(1, style, rem, 1, &children);
    try engine.computeLayout(root, max_space, 1, {});
    try t.expectEqual(bounds(40, 0, 30, 10), try engine.layoutBounds(children[0], 1));
    try t.expectEqual(bounds(6, 0, 30, 10), try engine.layoutBounds(children[1], 1));
    try t.expectEqual(bounds(40, 12, 30, 10), try engine.layoutBounds(children[2], 1));
    try t.expectEqual(bounds(58, 25, 5, 6), try engine.layoutBounds(children[3], 1));
}

test "grid repeats, negative lines, spans, gaps and borrowed track lifetimes across tree growth" {
    var engine = Engine.init(t.allocator);
    defer engine.deinit();
    for ([_]u16{ 3, 3, 4, 2, 3 }) |columns| {
        const first = try engine.requestLayout(10, .{ .grid_location = .{
            .row = .{ .start = .{ .line = 1 } },
            .column = .{ .start = .{ .line = 1 }, .end = .{ .span = 2 } },
        } }, rem, 1, &.{});
        const last = try engine.requestLayout(11, .{ .grid_location = .{
            .row = .{ .start = .{ .line = -2 } },
            .column = .{ .start = .{ .line = -2 } },
        } }, rem, 1, &.{});
        var grid = fixed(118, 50);
        grid.display = .grid;
        grid.grid_cols = .{ .repeat = columns };
        grid.grid_rows = .{ .repeat = 2, .min_size = .min_content };
        grid.gap = .init(.from(px(2)), .from(px(4)));
        const root = try engine.requestLayout(12, grid, rem, 1, &.{ first, last });
        for (0..100) |i| _ = try engine.requestLayout(i + 20, .{}, rem, 1, &.{});
        try engine.computeLayout(root, max_space, 1, {});
        const step = 120 / @as(f32, @floatFromInt(columns));
        try t.expectEqual(bounds(0, 0, 2 * step - 2, 23), try engine.layoutBounds(first, 1));
        try t.expectEqual(bounds(120 - step, 27, step - 2, 23), try engine.layoutBounds(last, 1));
        engine.clear();
    }
}

test "intrinsic max-content tracks do not consume spare width" {
    var engine = Engine.init(t.allocator);
    defer engine.deinit();
    const a = try engine.requestLayout(1, fixed(15, 8), rem, 1, &.{});
    const b = try engine.requestLayout(2, fixed(30, 8), rem, 1, &.{});
    var grid = fixed(150, 20);
    grid.display = .grid;
    grid.grid_cols = .{ .repeat = 2, .min_size = .max_content };
    const root = try engine.requestLayout(3, grid, rem, 1, &.{ a, b });
    try engine.computeLayout(root, max_space, 1, {});
    try t.expectEqual(bounds(15, 0, 30, 8), try engine.layoutBounds(b, 1));
}

test "snapped padding uses the absolute outer edges across signed midpoint ties" {
    var engine = Engine.init(t.allocator);
    defer engine.deinit();
    var padded = fixed(10, 10);
    padded.padding = .all(.from(px(2)));
    padded.inset.left = .from(g.relative(-0.025));
    padded.inset.top = .from(g.relative(-0.025));
    const child = try engine.requestLayout(1, padded, rem, 1, &.{});
    const parent = try engine.requestLayout(1, fixed(20, 20), rem, 1, &.{child});
    try engine.computeLayout(parent, max_space, 1, {});
    try t.expectEqual(bounds(0, 0, 9, 9), try engine.layoutBounds(child, 1));
    try t.expectEqual(g.Edges(g.Pixels){ .left = px(1), .top = px(1), .right = px(2), .bottom = px(2) }, try engine.snappedPadding(child, 1));
}

test "scope ordinals, retained views, dropped tails, recycling and stale handles" {
    var engine = Engine.init(t.allocator);
    defer engine.deinit();
    var ids: [9]Id = undefined;
    for (&ids) |*id| id.* = try engine.requestLayout(1, fixed(5, 5), rem, 1, &.{});
    const other = try engine.requestLayout(2, .{}, rem, 1, &.{});
    try t.expectEqual(2, engine.requestedScopeCount());
    engine.clearDropping(&.{});
    try t.expectEqual(0, engine.requestedScopeCount());
    for (ids[0..5]) |id| try t.expectEqual(id, try engine.requestLayout(1, .{}, rem, 1, &.{}));
    engine.clearDropping(&.{ 1, 1, 12345, 1 });
    try t.expectEqual(10, engine.nodeCount());
    try t.expectError(error.InvalidInputNode, engine.layoutBounds(ids[5], 1));
    try t.expectEqual(other, try engine.requestLayout(2, .{}, rem, 1, &.{}));
    const recycled = try engine.requestLayout(3, fixed(17, 6), rem, 1, &.{});
    try t.expectEqual(ids[8], recycled);
    try engine.computeLayout(recycled, max_space, 1, {});
    try t.expectEqual(bounds(0, 0, 17, 6), try engine.layoutBounds(recycled, 1));
    engine.clearDropping(&.{ 1, 1, 2, 1, 3, 3 });
    try t.expectEqual(7, engine.nodeCount());
    engine.clearDropping(&.{});
    try t.expectEqual(2, engine.nodeCount());
    const fresh = try engine.requestLayout(4, .{}, rem, 1, &.{});
    try t.expect(fresh != ids[0]);
    try t.expectError(error.InvalidInputNode, engine.computeLayout(ids[0], max_space, 1, {}));
    engine.clearLayoutCache();
    try t.expectEqual(0, engine.nodeCount());
    try t.expectError(error.InvalidInputNode, engine.stretchAutoSizeToFill(fresh, size(2, 2), 1));
}

test "changing every element id each frame bounds the retained tree" {
    var engine = Engine.init(t.allocator);
    defer engine.deinit();
    for (0..40) |frame| {
        var children: [64]Id = undefined;
        for (&children, 0..) |*child, i| child.* = try engine.requestLayout(100 * frame + i, fixed(2, 2), rem, 1, &.{});
        const root = try engine.requestLayout(100 * frame + 99, .{ .display = .flex }, rem, 1, &children);
        try engine.computeLayout(root, max_space, 1, {});
        try t.expectEqual(size(128, 2), (try engine.layoutBounds(root, 1)).size);
        engine.clear();
        try t.expectEqual(@as(usize, if (frame == 0) 65 else 130), engine.nodeCount());
    }
    engine.clear();
    try t.expectEqual(65, engine.nodeCount());
    engine.clear();
    try t.expectEqual(0, engine.nodeCount());
}

const Counter = struct {
    probes: usize = 0,
    finals: usize = 0,
    constrained: bool = false,
    last_width: ?f32 = null,
};

const Content = struct {
    width: f32,
    height: f32,
    baseline: ?f32 = null,
    font_generation: u32 = 0,

    fn same(next: *Content, previous: *Content) bool {
        return std.meta.eql(next.*, previous.*);
    }

    fn measure(self: *const Content, known: l.KnownDimensions, space: l.Constraints, final: bool, counter: *Counter) l.LeafMeasurement {
        if (final) {
            counter.finals += 1;
            counter.last_width = if (space.width == .definite) space.width.definite.value else null;
        } else {
            counter.probes += 1;
            if (known.width != null or known.height != null) counter.constrained = true;
        }
        return .{ .size = size(self.width, self.height), .first_baseline = if (self.baseline) |v| px(v) else null };
    }
};

const Measured = l.LayoutEngine(*Counter);

test "cached measures survive equivalent style conversion, change with key, font generation and scale" {
    var engine = Measured.init(t.allocator);
    defer engine.deinit();
    var previous: ?Id = null;
    const KeyFrame = struct { width: f32 = 10, font: u32 = 0, scale: f32 = 1, padding: f32 = 0, measured: bool = true };
    for ([_]KeyFrame{
        .{},                                                       .{ .measured = false },                        .{ .padding = 0.25, .measured = false },
        .{ .width = 30 },                                          .{ .width = 30, .measured = false },           .{ .width = 5 },
        .{ .width = 5, .font = 1 },                                .{ .width = 5, .font = 1, .measured = false }, .{ .width = 5, .font = 1, .scale = 2 },
        .{ .width = 5, .font = 1, .scale = 2, .measured = false }, .{ .width = 5, .font = 1, .scale = 1 },        .{ .width = 5, .font = 1, .padding = 2 },
    }) |frame| {
        var counter = Counter{};
        engine.clearIfScaleFactorChanged(frame.scale);
        const cleared = engine.nodeCount() == 0;
        const leaf = try engine.requestKeyedMeasure(10, .{ .padding = .all(.from(px(frame.padding))) }, rem, frame.scale, Content{
            .width = frame.width,
            .height = 7,
            .font_generation = frame.font,
        }, Content.same, Content.measure);
        if (previous) |old| try t.expectEqual(cleared, old != leaf);
        previous = leaf;
        const parent = try engine.requestLayout(11, .{ .display = .flex, .align_items = .start }, rem, frame.scale, &.{leaf});
        try engine.computeLayout(parent, available(200, 200), frame.scale, &counter);
        try t.expectEqual(frame.measured, counter.probes + counter.finals > 0);
        const inset = 2 * l.roundToDevicePixel(frame.padding, frame.scale) / frame.scale;
        try t.expectEqual(size(frame.width + inset, 7 + inset), (try engine.layoutBounds(leaf, frame.scale)).size);
        engine.clear();
    }
}

test "a flexible measured item receives sizing probes and a final content-box constraint" {
    var engine = Measured.init(t.allocator);
    defer engine.deinit();
    var counter = Counter{};
    const leaf = try engine.requestKeyedMeasure(1, .{
        .display = .flex,
        .padding = .all(.from(px(2))),
        .border_widths = .all(.from(px(0.25))),
        .overflow = .{ .x = .hidden, .y = .scroll },
        .scrollbar_width = .from(px(3)),
        .flex_grow = 1,
    }, rem, 2, Content{ .width = 16, .height = 10 }, Content.same, Content.measure);
    var row = fixed(80, 40);
    row.display = .flex;
    row.align_items = .start;
    const root = try engine.requestLayout(1, row, rem, 2, &.{leaf});
    try engine.computeLayout(root, max_space, 2, &counter);
    try t.expect(counter.probes > 0 and counter.finals > 0 and counter.constrained);
    try t.expectEqual(72, counter.last_width.?);
    try t.expectEqual(size(80, 15), (try engine.layoutBounds(leaf, 2)).size);
}

test "fractional scale retains exact text width and constrains the final measurement" {
    for ([_]f32{ 30, 22.5 }, [_]f32{ 36, 27 }) |logical, device| {
        var engine = Measured.init(t.allocator);
        defer engine.deinit();
        var counter = Counter{};
        const leaf = try engine.requestKeyedMeasure(1, .{}, rem, 1.2, Content{ .width = logical, .height = 40 }, Content.same, Content.measure);
        var column = fixed(170, 80);
        column.display = .flex;
        column.flex_direction = .column;
        column.align_items = .center;
        const root = try engine.requestLayout(1, column, rem, 1.2, &.{leaf});
        try engine.computeLayout(root, max_space, 1.2, &counter);
        try t.expectEqual(size(device / 1.2, 40), (try engine.layoutBounds(leaf, 1.2)).size);
        try t.expectEqual(logical, counter.last_width.?);
    }
}

test "first baselines align through block wrappers, content padding and borders" {
    var engine = Measured.init(t.allocator);
    defer engine.deinit();
    var counter = Counter{};
    const items = [_]Content{
        .{ .width = 15, .height = 10, .baseline = 8 },
        .{ .width = 20, .height = 32, .baseline = 25 },
        .{ .width = 15, .height = 24, .baseline = 13 },
    };
    var children: [3]Id = undefined;
    var leaves: [3]Id = undefined;
    for (items, 0..) |item, i| {
        var leaf_style = Style{};
        if (i == 2) {
            leaf_style.padding.top = .from(px(7));
            leaf_style.border_widths.top = .from(px(0.4));
        }
        leaves[i] = try engine.requestKeyedMeasure(i, leaf_style, rem, 1, item, Content.same, Content.measure);
        children[i] = if (i == 2) leaves[i] else try engine.requestLayout(i, .{ .padding = .{ .top = .from(px(3)) } }, rem, 1, &.{leaves[i]});
    }
    const row = try engine.requestLayout(5, .{ .display = .flex, .align_items = .baseline }, rem, 1, &children);
    try engine.computeLayout(row, max_space, 1, &counter);
    for (leaves, items, 0..) |leaf, item, i| {
        const top = (try engine.layoutBounds(leaf, 1)).origin.y.value;
        const inset: f32 = if (i == 2) 8 else 0;
        try t.expectEqual(28, top + inset + item.baseline.?);
    }
}

test "key state transfer, in-place closure replacement and prompt destruction" {
    const OwnedKey = struct {
        state: ?*u32 = null,
        drops: *usize,

        fn reuse(next: *@This(), previous: *@This()) bool {
            next.state = previous.state;
            previous.state = null;
            return true;
        }
        pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
            self.drops.* += 1;
            if (self.state) |state| allocator.destroy(state);
        }
    };
    const Closure = struct {
        drops: *usize,
        serial: u32,

        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }

        pub fn measure(self: *@This(), key: *const OwnedKey, _: l.KnownDimensions, _: l.Constraints, _: bool, _: void) l.LeafMeasurement {
            key.state.?.* = self.serial;
            return .{ .size = size(8, 4) };
        }
    };
    var keys: usize = 0;
    var closures: usize = 0;
    var engine = Engine.init(t.allocator);
    defer engine.deinit();
    const state = try t.allocator.create(u32);
    state.* = 0;
    var original: ?*anyopaque = null;
    for (1..4) |i| {
        const leaf = try engine.requestKeyedMeasure(0, .{}, rem, 1, OwnedKey{
            .state = if (i == 1) state else null,
            .drops = &keys,
        }, OwnedKey.reuse, Closure{ .drops = &closures, .serial = @intCast(i) });
        const ptr = engine.tree.get_node_context(leaf).?;
        if (i == 1) original = ptr else try t.expect(ptr == original);
        try t.expect(keys == i - 1 and closures == i - 1);
        try engine.computeLayout(leaf, if (i != 3) max_space else available(100, 10), 1, {});
        try t.expectEqual(@as(u32, if (i == 3) 3 else 1), state.*);
        engine.clear();
    }
    engine.clearDropping(&.{});
    try t.expect(keys == 2 and closures == 2);
    engine.clearDropping(&.{0});
    try t.expect(keys == 3 and closures == 3);
    try t.expectEqual(1, engine.nodeCount());
    engine.clear();
    try t.expectEqual(0, engine.nodeCount());
}

test "switching between simple, keyed, different functions, ordinary layout and containers" {
    const Callbacks = struct {
        fn small(_: l.KnownDimensions, _: l.Constraints, count: *usize) Size {
            count.* += 1;
            return size(10, 20);
        }
        fn large(_: l.KnownDimensions, _: l.Constraints, count: *usize) Size {
            count.* += 1;
            return size(20, 40);
        }
    };
    var engine = l.LayoutEngine(*usize).init(t.allocator);
    defer engine.deinit();
    var count: usize = 0;
    var original: ?Id = null;
    for (0..9) |frame| {
        const id = switch (frame) {
            0, 1 => try engine.requestMeasuredLayout(0, .{}, rem, 1, Callbacks.small),
            2, 3 => try engine.requestKeyedMeasuredLayout(0, .{}, rem, 1, @as(u32, 22), Callbacks.small),
            4 => try engine.requestKeyedMeasuredLayout(0, .{}, rem, 1, @as(u32, 22), Callbacks.large),
            5 => try engine.requestKeyedMeasuredLayout(0, .{}, rem, 1, @as(u64, 22), Callbacks.large),
            6 => try engine.requestLayout(0, .{}, rem, 1, &.{}),
            7 => try engine.requestLayout(0, .{}, rem, 1, &.{try engine.requestLayout(1, fixed(18, 7), rem, 1, &.{})}),
            else => try engine.requestMeasuredLayout(0, .{}, rem, 1, Callbacks.small),
        };
        if (original) |old| try t.expectEqual(old, id) else original = id;
        count = 0;
        try engine.computeLayout(id, max_space, 1, &count);
        try t.expectEqual(frame != 3 and frame != 6 and frame != 7, count > 0);
        const expected = switch (frame) {
            4, 5 => size(20, 40),
            6 => size(0, 0),
            7 => size(18, 7),
            else => size(10, 20),
        };
        try t.expectEqual(expected, (try engine.layoutBounds(id, 1)).size);
        engine.clear();
    }
}

test "measurement errors invalidate partial results and recursive layout requests fail safely" {
    const Callback = struct {
        engine: *Engine,
        failed: bool = false,

        pub fn measure(self: *@This(), _: l.KnownDimensions, _: l.Constraints, _: void) !Size {
            try t.expectError(error.LayoutInProgress, self.engine.requestLayout(2, .{}, rem, 1, &.{}));
            if (!self.failed) {
                self.failed = true;
                return error.MeasurementFailed;
            }
            return size(13, 14);
        }
    };
    var engine = Engine.init(t.allocator);
    defer engine.deinit();
    const id = try engine.requestMeasuredLayout(0, .{}, rem, 1, Callback{ .engine = &engine });
    try t.expectError(error.MeasurementFailed, engine.computeLayout(id, max_space, 1, {}));
    try engine.computeLayout(id, max_space, 1, {});
    try t.expectEqual(size(13, 14), (try engine.layoutBounds(id, 1)).size);
}

test "rejected child lists leave the ordinal, prior grid style, edges and pool intact" {
    var engine = Engine.init(t.allocator);
    defer engine.deinit();
    const first = try engine.requestLayout(1, fixed(8, 4), rem, 1, &.{});
    const grid = Style{ .display = .grid, .grid_cols = .{ .repeat = 1 } };
    const root = try engine.requestLayout(2, grid, rem, 1, &.{first});
    const unused = try engine.requestLayout(3, .{}, rem, 1, &.{});
    engine.clear();
    try t.expectError(error.Cycle, engine.requestLayout(1, .{}, rem, 1, &.{root}));
    try t.expectEqual(0, engine.requestedScopeCount());
    try t.expectEqual(first, try engine.requestLayout(1, fixed(8, 4), rem, 1, &.{}));
    var changed = grid;
    changed.grid_cols.?.repeat = 3;
    try t.expectError(error.DuplicateChild, engine.requestLayout(2, changed, rem, 1, &.{ first, first }));
    try t.expectEqual(1, engine.requestedScopeCount());
    try t.expectEqual(1, (try engine.tree.style_of(root)).grid_template_columns[0].repeat.count.count);
    try t.expectEqualSlices(Id, &.{first}, try engine.tree.children(root));
    try t.expectEqual(root, try engine.requestLayout(2, grid, rem, 1, &.{first}));
    engine.clear();
    try t.expectError(error.InvalidChildNode, engine.requestLayout(4, changed, rem, 1, &.{unused}));
    try t.expectError(error.InvalidChildNode, engine.requestLayout(4, changed, rem, 1, &.{std.math.maxInt(Id)}));
    try t.expectEqual(unused, try engine.requestLayout(4, changed, rem, 1, &.{}));
    try t.expectError(error.DuplicateChild, engine.requestLayout(5, changed, rem, 1, &.{ first, first }));
    try t.expectEqual(3, engine.nodeCount());
}

fn allocationPath(allocator: std.mem.Allocator) !void {
    var engine = Measured.init(allocator);
    defer engine.deinit();
    var children: [12]Id = undefined;
    const content = Content{ .width = 9, .height = 4 };
    for (&children) |*id| id.* = try engine.requestKeyedMeasure(0, .{}, rem, 1, content, Content.same, Content.measure);
    const grid = Style{ .display = .grid, .grid_cols = .{ .repeat = 3 } };
    const root = try engine.requestLayout(1, grid, rem, 1, children[0..2]);
    for (2..15) |scope| _ = try engine.requestLayout(scope, fixed(1, 1), rem, 1, &.{});
    engine.clear();
    for (children) |id| try t.expectEqual(id, try engine.requestLayout(0, fixed(4, 5), rem, 1, &.{}));
    var replacement = grid;
    replacement.grid_cols.?.repeat = 2;
    const updated = engine.requestLayout(1, replacement, rem, 1, &children) catch |err| {
        try t.expectEqual(1, engine.requestedScopeCount());
        try t.expectEqual(3, (try engine.tree.style_of(root)).grid_template_columns[0].repeat.count.count);
        try t.expectEqualSlices(Id, children[0..2], try engine.tree.children(root));
        return err;
    };
    try t.expectEqual(root, updated);
    engine.clear();
    _ = try engine.requestKeyedMeasure(99, .{}, rem, 1, content, Content.same, Content.measure);
}

test "every failed allocation in requests, grid replacement and recycling unwinds ownership" {
    try t.checkAllAllocationFailures(t.allocator, allocationPath, .{});
}

test "same-type steady-state requests allocate nothing and a failed replacement can be retried" {
    const Closure = struct {
        drops: *u32,

        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
        pub fn measure(_: *@This(), _: l.KnownDimensions, _: l.Constraints, _: *Counter) Size {
            return size(32, 8);
        }
    };
    var drops: u32 = 0;
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var engine = Measured.init(failing.allocator());
    defer engine.deinit();
    var counter = Counter{};
    const key = Content{ .width = 23, .height = 12 };
    const id = try engine.requestKeyedMeasure(1, .{}, rem, 1, key, Content.same, Content.measure);
    try engine.computeLayout(id, max_space, 1, &counter);
    engine.clear();
    failing.fail_index = failing.alloc_index;
    try t.expectEqual(id, try engine.requestKeyedMeasure(1, .{}, rem, 1, key, Content.same, Content.measure));
    try engine.computeLayout(id, max_space, 1, &counter);
    try t.expect(!failing.has_induced_failure);
    engine.clear();
    const closure = Closure{ .drops = &drops };
    try t.expectError(error.OutOfMemory, engine.requestMeasuredLayout(1, .{}, rem, 1, closure));
    try t.expectEqual(0, drops);
    try t.expectEqual(0, engine.requestedScopeCount());
    try t.expectEqual(bounds(0, 0, 23, 12), try engine.layoutBounds(id, 1));
    failing.fail_index = std.math.maxInt(usize);
    try t.expectEqual(id, try engine.requestMeasuredLayout(1, .{}, rem, 1, closure));
    try engine.computeLayout(id, max_space, 1, &counter);
    try t.expectEqual(bounds(0, 0, 32, 8), try engine.layoutBounds(id, 1));
    engine.clearLayoutCache();
    try t.expectEqual(1, drops);
}

test "explicitly dropping one retained child releases its parent edge before id reuse" {
    var engine = Engine.init(t.allocator);
    defer engine.deinit();
    const child = try engine.requestLayout(1, fixed(4, 4), rem, 1, &.{});
    const root = try engine.requestLayout(2, .{}, rem, 1, &.{child});
    engine.clear();
    engine.clearDropping(&.{1});
    const new = try engine.requestLayout(3, fixed(6, 6), rem, 1, &.{});
    try t.expectEqual(child, new);
    try t.expectEqual(0, try engine.countAllChildren(root));
    try t.expectEqual(null, try engine.tree.parent(new));
}

test "cached root becomes a child later in the same frame" {
    var engine = Engine.init(t.allocator);
    defer engine.deinit();
    const leaf = try engine.requestLayout(0, fixed(12, 9), rem, 1, &.{});
    try engine.computeLayout(leaf, max_space, 1, {});
    try t.expectEqual(bounds(0, 0, 12, 9), try engine.layoutBounds(leaf, 1));
    const parent = try engine.requestLayout(1, .{ .padding = .all(.from(px(5))) }, rem, 1, &.{leaf});
    try engine.computeLayout(parent, max_space, 1, {});
    try t.expectEqual(bounds(5, 5, 12, 9), try engine.layoutBounds(leaf, 1));
}

/// Deterministic content with a changing intrinsic width, line height, line
/// clamp and font generation. This exercises wrap-sensitive measurements
/// without depending on a platform text system.
const Paragraph = struct {
    advance: f32 = 8,
    glyphs: u16 = 16,
    line_height: f32 = 18,
    line_clamp: ?u16 = null,
    generation: u32 = 0,

    fn reuse(next: *Paragraph, previous: *Paragraph) bool {
        return std.meta.eql(next.*, previous.*);
    }

    fn measure(self: *const Paragraph, known: l.KnownDimensions, space: l.Constraints, _: bool, _: void) l.LeafMeasurement {
        const full = self.advance * @as(f32, @floatFromInt(self.glyphs));
        const width = if (known.width) |w| w.value else switch (space.width) {
            .min_content => self.advance,
            .max_content => full,
            .definite => |w| w.value,
        };
        const per_line = @max(1, @floor(width / self.advance));
        const clamp: f32 = @floatFromInt(self.line_clamp orelse self.glyphs);
        const lines = @min(clamp, @ceil(@as(f32, @floatFromInt(self.glyphs)) / per_line));
        return .{
            .size = size(@min(full, self.advance * per_line), self.line_height * lines),
            .first_baseline = px(self.line_height * 0.75),
        };
    }
};

const Frame = struct {
    scale: f32 = 1.25,
    em: f32 = 16,
    viewport: Size = .init(px(211), px(133)),
    display: l.Display = .flex,
    direction: l.FlexDirection = .row,
    wrap: l.FlexWrap = .wrap,
    alignment: l.AlignItems = .baseline,
    columns: u16 = 3,
    template: l.GridTemplateMinSize = .zero,
    gap: f32 = 3,
    padding: f32 = 0,
    hidden: ?usize = null,
    reversed: bool = false,
    split: usize = 3,
    measured: [6]bool = .{ true, false, true, true, false, false },
    paragraph: Paragraph = .{},
    salt: u64 = 0,

    fn mutate(self: *Frame, random: std.Random) void {
        switch (random.uintLessThan(u8, 21)) {
            0 => self.display = ([_]l.Display{ .block, .flex, .grid })[random.uintLessThan(usize, 3)],
            1 => self.direction = random.enumValue(l.FlexDirection),
            2 => self.wrap = random.enumValue(l.FlexWrap),
            3 => self.gap = @floatFromInt(random.uintLessThan(u8, 8)),
            4 => self.columns = random.intRangeLessThan(u16, 1, 5),
            5 => self.template = random.enumValue(l.GridTemplateMinSize),
            6 => self.scale = ([_]f32{ 1, 1.2, 1.25, 1.5, 2 })[random.uintLessThan(usize, 5)],
            7 => self.hidden = if (self.hidden != null) null else random.uintLessThan(usize, 6),
            8 => self.split = random.intRangeLessThan(usize, 1, 6),
            9 => self.reversed = !self.reversed,
            10 => self.salt +%= 10,
            11 => self.padding = if (self.padding == 0) 7.5 else 0,
            12 => self.viewport.width = px(@floatFromInt(random.intRangeLessThan(u16, 125, 400))),
            13 => self.paragraph.advance = if (self.paragraph.advance == 8) 10.5 else 8,
            14 => self.paragraph.glyphs = random.intRangeLessThan(u16, 4, 40),
            15 => self.paragraph.line_height = if (self.paragraph.line_height == 18) 23.2 else 18,
            16 => self.paragraph.line_clamp = if (self.paragraph.line_clamp == null) 2 else null,
            17 => self.paragraph.generation += 1,
            18 => self.alignment = random.enumValue(l.AlignItems),
            19 => self.em = if (self.em == 16) 13 else 16,
            20 => {
                const i = random.uintLessThan(usize, 6);
                self.measured[i] = !self.measured[i];
            },
            else => unreachable,
        }
    }

    const Snapshot = struct {
        boxes: [9]Bounds,
        padding: [9]g.Edges(g.Pixels),
    };

    fn render(self: *const Frame, engine: *Engine) !Snapshot {
        engine.clearIfScaleFactorChanged(self.scale);
        const em = px(self.em);
        var ids: [9]Id = undefined;
        for (ids[0..6], 0..) |*id, i| {
            var style = Style{};
            if (i == self.hidden) style.display = .none;
            style.padding.left = .from(g.relative(0.025));
            style.flex_grow = if (i % 2 == 0) 1 else 0;
            style.min_size.width = .ZERO;
            const scope = self.salt + i + 10;
            if (self.measured[i]) {
                id.* = try engine.requestKeyedMeasure(scope, style, em, self.scale, self.paragraph, Paragraph.reuse, Paragraph.measure);
            } else {
                style.size = .init(.from(g.rems(1.25)), .from(px(5.5 + @as(f32, @floatFromInt(i)))));
                id.* = try engine.requestLayout(scope, style, em, self.scale, &.{});
            }
        }
        var ordered = ids[0..6].*;
        if (self.reversed) std.mem.reverse(Id, &ordered);
        const group = Style{
            .display = self.display,
            .align_items = self.alignment,
            .flex_direction = self.direction,
            .flex_wrap = self.wrap,
            .grid_cols = if (self.display == .grid) .{ .repeat = self.columns, .min_size = self.template } else null,
            .gap = .init(.from(px(self.gap)), .from(px(self.gap))),
            .padding = .all(.from(px(self.padding))),
        };
        ids[6] = try engine.requestLayout(1, group, em, self.scale, ordered[0..self.split]);
        ids[7] = try engine.requestLayout(1, group, em, self.scale, ordered[self.split..]);
        ids[8] = try engine.requestLayout(1, .{ .padding = .all(.from(px(2.2))) }, em, self.scale, ids[6..8]);
        try engine.stretchAutoSizeToFill(ids[8], self.viewport, self.scale);
        try engine.computeLayout(ids[8], .init(.fromPixels(self.viewport.width), .fromPixels(self.viewport.height)), self.scale, {});
        var snapshot: Snapshot = undefined;
        for (ids, 0..) |id, i| {
            snapshot.boxes[i] = try engine.layoutBounds(id, self.scale);
            snapshot.padding[i] = try engine.snappedPadding(id, self.scale);
        }
        engine.clear();
        return snapshot;
    }
};

test "seeded retained layouts match fresh trees across resize, reparenting, style and measurement changes" {
    var random = std.Random.DefaultPrng.init(0x8033604e6b36262f);
    var retained = Engine.init(t.allocator);
    defer retained.deinit();
    var frame = Frame{};
    for (0..256) |index| {
        if (index % 11 != 0) frame.mutate(random.random());
        if (index % 47 == 0) retained.clearLayoutCache();
        var fresh = Engine.init(t.allocator);
        defer fresh.deinit();
        const actual = try frame.render(&retained);
        const expected = try frame.render(&fresh);
        errdefer std.debug.print("mismatch at frame {d}, inputs {any}\n", .{ index, frame });
        try t.expectEqualDeep(expected, actual);
    }
}

test "window and application pointers are borrowed per pass and content keys compare by value" {
    const Context = struct { window: *u32, app: *u32 };
    const Borrowed = struct {
        drops: usize = 0,

        pub fn deinit(self: *@This()) void {
            self.drops += 1;
        }

        pub fn measure(_: *@This(), _: l.KnownDimensions, _: l.Constraints, cx: Context) Size {
            cx.window.* += 1;
            cx.app.* += 1;
            return size(12, 8);
        }
    };
    var callback = Borrowed{};
    var app: u32 = 0;
    var windows: [4]u32 = @splat(0);
    var keys = [_][3]u8{ "one".*, "one".*, "two".*, "two".* };
    {
        var engine = l.LayoutEngine(Context).init(t.allocator);
        defer engine.deinit();
        for (&keys, &windows, 0..) |*key, *window, i| {
            const id = try engine.requestKeyedMeasuredLayout(1, .{}, rem, 1, @as([]const u8, key), &callback);
            try engine.computeLayout(id, if (i == 3) available(80, 10) else max_space, 1, .{ .window = window, .app = &app });
            engine.clear();
        }
    }
    try t.expectEqual(0, callback.drops);
    try t.expectEqualSlices(u32, &.{ 1, 0, 1, 1 }, &windows);
    try t.expectEqual(3, app);
}

test "percentage top padding resolves against parent width before adding the snapped baseline" {
    var engine = Measured.init(t.allocator);
    defer engine.deinit();
    var counter = Counter{};
    const scale = 1.5;
    const left = try engine.requestKeyedMeasure(1, .{
        .padding = .{ .top = .from(g.relative(0.1)) },
        .border_widths = .{ .top = .from(px(0.4)) },
    }, rem, scale, Content{ .width = 10, .height = 10, .baseline = 5 }, Content.same, Content.measure);
    const right = try engine.requestKeyedMeasure(2, .{}, rem, scale, Content{ .width = 10, .height = 30, .baseline = 20 }, Content.same, Content.measure);
    var row = fixed(100, 60);
    row.display = .flex;
    row.align_items = .baseline;
    const root = try engine.requestLayout(3, row, rem, scale, &.{ left, right });
    try engine.computeLayout(root, max_space, scale, &counter);
    // 15 dp padding + 1 dp border + 7 dp baseline offset aligns to 30 dp.
    try t.expectEqual(px(7.0 / scale), (try engine.layoutBounds(left, scale)).origin.y);
    try t.expectEqual(px(0), (try engine.layoutBounds(right, scale)).origin.y);
}

test "deep ancestor lookup and diagnostics do not recurse" {
    var engine = Engine.init(t.allocator);
    defer engine.deinit();
    const leaf = try engine.requestLayout(0, .{}, rem, 1, &.{});
    var root = leaf;
    for (0..2048) |_| {
        root = try engine.requestLayout(0, .{}, rem, 1, &.{root});
        try engine.tree.set_unrounded_layout(root, .{ .location = .{ .x = 0.25, .y = 0.5 } });
    }
    try t.expectEqual(bounds(512, 1024, 0, 0), try engine.layoutBounds(leaf, 1));
    try t.expectEqual(2049, try engine.maxDepth(root));
    try t.expectEqual(2048, try engine.countAllChildren(root));
}

test "fluent styles drive real grid tracks while paint-only edits preserve layout identity" {
    const api = @import("../styled.zig");
    const styles = @import("../style.zig");
    var engine = Engine.init(t.allocator);
    defer engine.deinit();
    var resolved = api.styled(styles.StyleRefinement{}).grid().gridCols(2).w(px(240)).h(px(80)).gap(px(8)).finish().resolve();
    const projection = Style.fromStyle(&resolved);
    try t.expectEqual(styles.Display.grid, projection.display);
    try t.expectEqual(2, projection.grid_cols.?.repeat);
    resolved.opacity = 0.25;
    resolved.mouse_cursor = .pointing_hand;
    try t.expect(projection.eql(&Style.fromStyle(&resolved)));
    const left = try engine.requestLayout(0, .{}, rem, 1, &.{});
    const right = try engine.requestLayout(0, .{}, rem, 1, &.{});
    const root = try engine.requestLayout(1, projection, rem, 1, &.{ left, right });
    try engine.computeLayout(root, max_space, 1, {});
    try t.expectEqual(bounds(0, 0, 116, 80), try engine.layoutBounds(left, 1));
    try t.expectEqual(bounds(124, 0, 116, 80), try engine.layoutBounds(right, 1));
}

// Reduced from tools/layout's comparison with GPUI at 8033604 (Taffy 0.16.1).
test "an auto flex root leaves percentages unresolved during intrinsic sizing" {
    var engine = Engine.init(t.allocator);
    defer engine.deinit();
    const item = try engine.requestLayout(1, .{
        .size = .init(.from(px(80)), .auto),
        .flex_basis = .from(g.relative(0.75)),
    }, rem, 1, &.{});
    const root = try engine.requestLayout(0, .{ .display = .flex }, rem, 1, &.{item});
    try engine.computeLayout(root, available(173.5, 131.25), 1, {});
    try t.expectEqual(px(0), (try engine.layoutBounds(root, 1)).size.width);

    engine.clear();
    const padded = try engine.requestLayout(1, .{
        .flex_basis = .from(px(60)),
        .padding = .{ .left = g.relative(0.1) },
    }, rem, 1, &.{});
    const row = try engine.requestLayout(0, .{ .display = .flex }, rem, 1, &.{padded});
    try engine.computeLayout(row, available(173.5, 131.25), 1, {});
    try t.expectEqual(px(60), (try engine.layoutBounds(row, 1)).size.width);
    try t.expectEqual(px(0), (try engine.snappedPadding(padded, 1)).left);
}

test "auto grid tracks use intrinsic sizes before clamping the container" {
    var engine = Engine.init(t.allocator);
    defer engine.deinit();
    const item = try engine.requestLayout(1, fixed(75, 0), rem, 1, &.{});
    const grid = try engine.requestLayout(0, .{ .display = .grid, .grid_cols = .{ .repeat = 4 } }, rem, 1, &.{item});
    try engine.computeLayout(grid, available(100, 100), 1, {});
    try t.expectEqual(px(300), (try engine.layoutBounds(grid, 1)).size.width);

    engine.clear();
    const empty = try engine.requestLayout(1, .{}, rem, 1, &.{});
    const clamped = try engine.requestLayout(0, .{
        .display = .grid,
        .min_size = .init(.from(px(20)), .auto),
        .grid_cols = .{ .repeat = 2 },
    }, rem, 1, &.{empty});
    try engine.computeLayout(clamped, l.AvailableSpace.minSize(), 1, {});
    try t.expectEqual(px(20), (try engine.layoutBounds(clamped, 1)).size.width);
    try t.expectEqual(px(0), (try engine.layoutBounds(empty, 1)).size.width);
}

test "baseline grid items include absolute margins with indefinite width" {
    var engine = Engine.init(t.allocator);
    defer engine.deinit();
    const first = try engine.requestLayout(1, .{ .margin = .{ .top = .from(px(5)) } }, rem, 1, &.{});
    const second = try engine.requestLayout(2, .{}, rem, 1, &.{});
    const grid = try engine.requestLayout(0, .{
        .display = .grid,
        .grid_cols = .{ .repeat = 2, .min_size = .min_content },
        .align_items = .baseline,
    }, rem, 1, &.{ first, second });
    try engine.computeLayout(grid, l.AvailableSpace.minSize(), 1, {});
    try t.expectEqual(px(5), (try engine.layoutBounds(first, 1)).origin.y);
    try t.expectEqual(px(5), (try engine.layoutBounds(second, 1)).origin.y);
}

test "column automatic minimums use min-content height and accept negative auto margins" {
    var engine = Engine.init(t.allocator);
    defer engine.deinit();
    const first = try engine.requestLayout(2, fixed(0, 16), rem, 1, &.{});
    const second = try engine.requestLayout(3, fixed(0, 10), rem, 1, &.{});
    const wrapped = try engine.requestLayout(1, .{
        .display = .flex,
        .flex_direction = .column_reverse,
        .flex_wrap = .wrap,
    }, rem, 1, &.{ first, second });
    const column = try engine.requestLayout(0, .{
        .display = .flex,
        .flex_direction = .column,
        .size = .init(.auto, .ZERO),
    }, rem, 1, &.{wrapped});
    try engine.computeLayout(column, available(173.5, 131.25), 1, {});
    try t.expectEqual(px(16), (try engine.layoutBounds(wrapped, 1)).size.height);
    try t.expectEqual(px(6), (try engine.layoutBounds(second, 1)).origin.y);

    engine.clear();
    const child = try engine.requestLayout(1, .{
        .min_size = .init(.from(px(19)), .auto),
        .margin = .{ .left = .auto },
    }, rem, 1, &.{});
    const narrow = try engine.requestLayout(0, .{
        .display = .flex,
        .flex_direction = .column,
        .size = .init(.from(px(16)), .auto),
    }, rem, 1, &.{child});
    try engine.computeLayout(narrow, max_space, 1, {});
    try t.expectEqual(px(-3), (try engine.layoutBounds(child, 1)).origin.x);
}

test "parent height changes preserve GPUI measurement reuse unless explicitly included in the key" {
    for ([_]l.MeasurementCache{ .gpui, .include_parent_height }) |policy| {
        var engine = if (policy == .gpui) Engine.init(t.allocator) else Engine.initWithMeasurementCache(t.allocator, policy);
        defer engine.deinit();
        // Retained Taffy stays at 15 on frame two. Fresh layout gives 16.
        for ([_]f32{ 20, 21.25, 21.25 }, [_]f32{ 15, if (policy == .gpui) 15 else 16, 16 }, 0..) |em, expected, frame| {
            if (frame == 2) engine.clearLayoutCache();
            const unit = px(em);
            const inner = try engine.requestLayout(4, .{ .size = .init(.auto, .from(px(47.25))) }, unit, 1, &.{});
            const sibling = try engine.requestLayout(3, .{ .size = .init(.auto, .from(g.rems(1))) }, unit, 1, &.{});
            const absolute = try engine.requestLayout(2, .{
                .display = .flex,
                .position = .absolute,
                .inset = .{ .top = .from(g.relative(1)), .left = .auto, .bottom = .auto, .right = .auto },
                .max_size = .init(.auto, .from(g.relative(0.75))),
            }, unit, 1, &.{inner});
            const parent = try engine.requestLayout(1, .{}, unit, 1, &.{ absolute, sibling });
            const root = try engine.requestLayout(0, .{}, unit, 1, &.{parent});
            try engine.computeLayout(root, available(173.5, 131.25), 1, {});
            try t.expectEqual(px(expected), (try engine.layoutBounds(absolute, 1)).size.height);
            engine.clear();
        }
    }
}

test "fractional flex gaps are summed after item widths at a snapping tie" {
    var engine = Engine.init(t.allocator);
    defer engine.deinit();
    const grow = try engine.requestLayout(2, .{ .flex_grow = 0.5 }, rem, 1, &.{});
    const item = try engine.requestLayout(3, .{ .size = .init(.from(px(74)), .auto) }, rem, 1, &.{});
    var last_style = Style{ .padding = .all(.from(px(11))) };
    last_style.padding.left = .from(px(4));
    const last = try engine.requestLayout(4, last_style, rem, 1, &.{});
    const row = try engine.requestLayout(1, .{
        .display = .flex,
        .justify_content = .end,
        .gap = .init(g.relative(0.025), .ZERO),
    }, rem, 1, &.{ grow, item, last });
    const root = try engine.requestLayout(0, .{}, rem, 1, &.{row});
    try engine.computeLayout(root, available(219.5, 194.25), 1, {});
    try t.expectEqual(bounds(204, 0, 15, 22), try engine.layoutBounds(last, 1));
}

test "an auto absolute box measures both dimensions before applying its aspect ratio" {
    const ContentMeasure = struct {
        fn content(_: l.KnownDimensions, _: l.Constraints, _: void) Size {
            return size(0, 118);
        }
    };
    var engine = Engine.init(t.allocator);
    defer engine.deinit();
    const child = try engine.requestMeasuredLayout(1, .{
        .position = .absolute,
        .aspect_ratio = 2,
    }, rem, 1, ContentMeasure.content);
    const root = try engine.requestLayout(0, .{ .size = .init(.ZERO, .auto) }, rem, 1, &.{child});
    try engine.computeLayout(root, available(173.5, 131.25), 1, {});
    try t.expectEqual(size(0, 118), (try engine.layoutBounds(child, 1)).size);
}

test "layout style equality preserves every edge and size tag and pixel payload" {
    const nan1: f32 = @bitCast(@as(u32, 0x7fc00001));
    const nan2: f32 = @bitCast(@as(u32, 0x7fc00002));
    inline for (.{ "inset", "margin", "padding", "border_widths", "size", "min_size", "max_size", "gap" }) |field| {
        const Record = @FieldType(Style, field);
        inline for (@typeInfo(Record).@"struct".field_names) |name| {
            const T = @FieldType(Record, name);
            var a = Style{};
            var b = Style{};
            const x = &@field(@field(a, field), name);
            const y = &@field(@field(b, field), name);
            x.* = T.from(px(-0.0));
            y.* = T.from(px(0));
            try t.expect(a.eql(&b));
            x.* = T.from(px(nan1));
            y.* = T.from(px(nan1));
            try t.expect(a.eql(&b));
            y.* = T.from(px(nan2));
            try t.expect(!a.eql(&b));
            x.* = T.from(px(3));
            y.* = T.from(g.rems(3));
            try t.expect(!a.eql(&b) and !b.eql(&a));
            if (T != g.AbsoluteLength) {
                y.* = T.from(g.relative(3));
                try t.expect(!a.eql(&b));
                x.* = y.*;
                try t.expect(a.eql(&b));
                if (T == g.Length) {
                    y.* = .auto;
                    try t.expect(!a.eql(&b) and !b.eql(&a));
                }
            }
        }
    }
}

test "last layout scope survives growth, failed insertion, removal and ordinal reuse" {
    var engine = Engine.init(t.allocator);
    defer engine.deinit();
    const first = try engine.requestLayout(0, .{}, rem, 1, &.{});
    for (1..100) |scope| _ = try engine.requestLayout(scope, .{}, rem, 1, &.{});
    const last = try engine.requestLayout(100, .{}, rem, 1, &.{});
    try t.expectError(error.DuplicateChild, engine.requestLayout(101, .{}, rem, 1, &.{ first, first }));
    const next = try engine.requestLayout(100, .{}, rem, 1, &.{});
    engine.clearDropping(&.{});
    engine.clearDropping(&.{0});
    try t.expectEqual(last, try engine.requestLayout(100, .{}, rem, 1, &.{}));
    try t.expectEqual(next, try engine.requestLayout(100, .{}, rem, 1, &.{}));
    try t.expectEqual(1, engine.requestedScopeCount());
    engine.clearLayoutCache();
    const fresh = try engine.requestLayout(100, fixed(10, 20), rem, 1, &.{});
    try t.expect(fresh != last);
    try engine.computeLayout(fresh, max_space, 1, {});
    try t.expectEqual(bounds(0, 0, 10, 20), try engine.layoutBounds(fresh, 1));
}

test "borrowed GPUI styles cache only the requested layout, including on measured leaves" {
    const Resolved = @import("../style.zig").Style;
    const Callbacks = struct {
        fn measure(_: l.KnownDimensions, _: l.Constraints, counter: *Counter) Size {
            counter.finals += 1;
            return size(8, 11);
        }
    };
    var engine = Measured.init(t.allocator);
    defer engine.deinit();
    const content = Content{ .width = 32, .height = 13 };
    var style = Resolved{};
    var root_style = Resolved{ .display = .flex, .align_items = .start };
    var first: ?Id = null;
    for (0..4) |frame| {
        var counter = Counter{};
        style.opacity = @as(f32, @floatFromInt(frame)) / 4;
        const leaf = if (frame == 3)
            try engine.requestKeyedMeasure(0, .fromStyle(&style), rem, 1, content, Content.same, Content.measure)
        else
            try engine.requestStyledKeyedMeasure(0, &style, rem, 1, content, Content.same, Content.measure);
        if (first) |id| try t.expectEqual(id, leaf) else first = leaf;
        const parent = try engine.requestStyledLayout(0, &root_style, rem, 1, &.{leaf});
        // Mutating the caller's style cannot affect the outstanding request.
        if (frame == 1) {
            style.padding = .all(.from(px(2)));
            root_style.padding.left = .from(px(5));
        }
        try engine.computeLayout(parent, available(100, 50), 1, &counter);
        try t.expectEqual(frame % 2 == 0, counter.probes + counter.finals > 0);
        try t.expectEqual(if (frame < 2) bounds(0, 0, 32, 13) else bounds(5, 0, 36, 17), try engine.layoutBounds(leaf, 1));
        engine.clear();
    }
    for (0..3) |frame| {
        var counter = Counter{};
        const leaf = if (frame < 2)
            try engine.requestStyledKeyedMeasuredLayout(0, &style, rem, 1, 12, Callbacks.measure)
        else
            try engine.requestStyledMeasuredLayout(0, &style, rem, 1, Callbacks.measure);
        try t.expectEqual(first.?, leaf);
        try engine.computeLayout(leaf, max_space, 1, &counter);
        try t.expectEqual(frame != 1, counter.finals > 0);
        try t.expectEqual(size(12, 15), (try engine.layoutBounds(leaf, 1)).size);
        engine.clear();
    }
}

test "default measured leaves retain exact invalidation across style, stretch and pooled slot changes" {
    const defaults = Style.fromStyle(@import("../style.zig").Style{});
    try t.expect(defaults.eql(&Style.fromStyle(struct {}{})));
    var engine = Measured.init(t.allocator);
    defer engine.deinit();
    const Step = struct { explicit: bool = false, stretch: bool = false, width: f32 = 21, hit: bool = false, scale: f32 = 1 };
    var previous: ?Id = null;
    for ([_]Step{
        .{},                                       .{ .hit = true }, .{ .explicit = true }, .{},                           .{ .hit = true },
        .{ .stretch = true },                      .{},              .{ .width = 17 },      .{ .width = 17, .hit = true }, .{ .width = 17, .scale = 2 },
        .{ .width = 17, .scale = 2, .hit = true },
    }) |step| {
        var counter = Counter{};
        const key = Content{ .width = step.width, .height = 12 };
        const id = if (step.explicit)
            try engine.requestKeyedMeasure(1, .{ .padding = .all(.from(px(3))) }, rem, step.scale, key, Content.same, Content.measure)
        else
            try engine.requestDefaultKeyedMeasure(1, rem, step.scale, key, Content.same, Content.measure);
        if (previous) |old| try t.expectEqual(old, id);
        previous = id;
        if (step.stretch) try engine.stretchAutoSizeToFill(id, size(77, 88), step.scale);
        try engine.computeLayout(id, max_space, step.scale, &counter);
        if (!step.stretch) try t.expectEqual(step.hit, counter.probes + counter.finals == 0);
        const expected = if (step.stretch) size(77, 88) else if (step.explicit) size(step.width + 6, 18) else size(step.width, 12);
        try t.expectEqual(expected, (try engine.layoutBounds(id, step.scale)).size);
        engine.clear();
    }
    engine.clear();
    engine.clear();
    var counter = Counter{};
    const id = try engine.requestLayout(9, fixed(90, 13), rem, 1, &.{});
    try engine.computeLayout(id, max_space, 1, &counter);
    try t.expectEqual(size(90, 13), (try engine.layoutBounds(id, 1)).size);
    engine.clear();
    const next = try engine.requestDefaultKeyedMeasure(9, rem, 1, Content{ .width = 11, .height = 19 }, Content.same, Content.measure);
    try engine.computeLayout(next, max_space, 1, &counter);
    try t.expectEqual(size(11, 19), (try engine.layoutBounds(next, 1)).size);
}

test "a rejected box edit does not poison subsequent borrowed styles or ancestor geometry" {
    const Resolved = @import("../style.zig").Style;
    const Case = struct {
        fn render(engine: *Engine, style: *const Resolved, reject: bool, leaf_first: bool) ![3]Bounds {
            const leaf = try engine.requestLayout(7, fixed(34, 9), rem, 1.25, &.{});
            if (reject) {
                var bad = style.*;
                bad.padding.left = .from(g.rems(3));
                bad.grid_cols = .{ .repeat = 3 };
                try t.expectError(error.DuplicateChild, engine.requestStyledLayout(7, &bad, rem, 1.25, &.{ leaf, leaf }));
            }
            const middle = try engine.requestStyledLayout(7, style, rem, 1.25, &.{leaf});
            const root = try engine.requestLayout(9, .{
                .padding = .all(.from(px(1.5))),
                .size = .init(.from(px(230)), .from(px(96))),
            }, rem, 1.25, &.{middle});
            try engine.computeLayout(root, max_space, 1.25, {});
            const ids = [_]Id{ leaf, middle, root };
            var result: [ids.len]Bounds = undefined;
            for (0..ids.len) |i| {
                const index = if (leaf_first) i else ids.len - 1 - i;
                result[index] = try engine.layoutBounds(ids[index], 1.25);
            }
            engine.clear();
            return result;
        }
    };
    var retained = Engine.init(t.allocator);
    defer retained.deinit();
    var style = Resolved{};
    for (0..48) |i| {
        const x = px(@as(f32, @floatFromInt(i % 8)) / 2);
        switch (i % 6) {
            0 => style = .{ .margin = .all(.from(x)), .padding = .all(.from(x)) },
            1 => style.border_widths.right = .from(x),
            2 => style.padding.left = .from(g.rems(0.375)),
            3 => style.margin.left = .from(g.relative(0.125)),
            4 => style.min_size.height = .from(px(62)),
            else => style.opacity = 0.5,
        }
        var fresh = Engine.init(t.allocator);
        defer fresh.deinit();
        const expected = try Case.render(&fresh, &style, false, i % 2 == 0);
        const actual = try Case.render(&retained, &style, i != 0, i % 2 == 1);
        try t.expectEqualDeep(expected, actual);
    }
}

test "clean snapped roots match cold layout through optional styles, order, scale and paint edits" {
    const Resolved = @import("../style.zig").Style;
    const Case = struct {
        fn render(engine: *Engine, step: usize, phase: usize) ![3]Bounds {
            const scale: f32 = ([_]f32{ 1, 1.25, 2 })[step / 16];
            engine.clearIfScaleFactorChanged(scale);
            const grid = step & 4 != 0;
            const leaf = Resolved{
                .size = .init(.from(px(17.5)), .auto),
                .aspect_ratio = if (step & 1 != 0) 1.5 else null,
                .align_self = if (step & 2 != 0) .center else null,
                .grid_location = if (grid and step & 2 != 0) .{ .column = .{ .start = .{ .line = 2 } } } else null,
                .opacity = if (phase & 1 != 0) 0.375 else null,
            };
            const a = try engine.requestStyledLayout(1, &leaf, rem, scale, &.{});
            const b = try engine.requestLayout(2, fixed(26.25, 14.125), rem, scale, &.{});
            const parent = Resolved{
                .display = if (grid) .grid else .flex,
                .size = .init(.from(px(154.5)), .from(px(62.25))),
                .grid_cols = if (grid) .{ .repeat = 2 } else null,
                .align_items = if (step & 2 != 0) .center else null,
                .justify_content = if (step & 1 != 0) .center else null,
                .padding = .all(.from(px(3.125))),
            };
            const children = if (step & 8 == 0) [2]Id{ a, b } else [2]Id{ b, a };
            const root = try engine.requestStyledLayout(3, &parent, rem, scale, &children);
            try engine.computeLayout(root, available(180, 90), scale, {});
            const ids = [_]Id{ a, b, root };
            var result: [ids.len]Bounds = undefined;
            for (0..ids.len) |i| {
                const j = if (phase & 1 == 0) i else ids.len - 1 - i;
                result[j] = try engine.layoutBounds(ids[j], scale);
            }
            engine.clear();
            return result;
        }
    };
    var retained = Engine.init(t.allocator);
    defer retained.deinit();
    for (0..48) |step| {
        var cold = Engine.init(t.allocator);
        defer cold.deinit();
        const expected = try Case.render(&cold, step, 0);
        for (0..4) |phase| {
            const before = retained.absolute_epoch;
            try t.expectEqualDeep(expected, try Case.render(&retained, step, phase));
            if (phase != 0) try t.expectEqual(before, retained.absolute_epoch);
        }
    }
}

test "a cached root must match both constraint tags and values after a separate subtree pass" {
    var engine = Engine.init(t.allocator);
    defer engine.deinit();
    const leaf = try engine.requestLayout(1, fixed(21, 9), rem, 1, &.{});
    const root = try engine.requestLayout(2, .{ .padding = .all(.from(px(3))) }, rem, 1, &.{leaf});
    for ([_]l.Constraints{
        available(160, 80),
        available(160, 70),
        available(150, 70),
        .init(.min_content, .fromPixels(px(70))),
        .init(.max_content, .fromPixels(px(70))),
        max_space,
    }) |space| {
        const before = engine.absolute_epoch;
        try engine.computeLayout(root, space, 1, {});
        try t.expect(engine.absolute_epoch != before);
        const after = engine.absolute_epoch;
        try engine.computeLayout(root, space, 1, {});
        try t.expectEqual(after, engine.absolute_epoch);
    }
    const before_subtree = engine.absolute_epoch;
    try engine.computeLayout(leaf, max_space, 1, {});
    try t.expect(engine.last_pass == null);
    try t.expect(engine.absolute_epoch != before_subtree);
    const after_subtree = engine.absolute_epoch;
    try engine.computeLayout(root, max_space, 1, {});
    try t.expect(engine.absolute_epoch != after_subtree);
}

test "a warmed pair reclaims a child borrowed by another parent earlier in the frame" {
    var engine = Engine.init(t.allocator);
    defer engine.deinit();
    var left: Id = undefined;
    for (0..8) |frame| {
        const first = try engine.requestLayout(1, fixed(11, 7), rem, 1, &.{});
        const second = try engine.requestLayout(2, fixed(20, 9), rem, 1, &.{});
        const steal = frame == 3 or frame == 7;
        const right = try engine.requestLayout(3, .{}, rem, 1, if (steal) &.{first} else &.{});
        if (steal) try t.expectEqualSlices(Id, &.{second}, try engine.tree.children(left));
        left = try engine.requestLayout(4, .{ .display = .flex }, rem, 1, &.{ first, second });
        try t.expectEqualSlices(Id, &.{ first, second }, try engine.tree.children(left));
        try t.expectEqualSlices(Id, &.{}, try engine.tree.children(right));
        try t.expectEqual(left, (try engine.tree.parent(first)).?);
        const root = try engine.requestLayout(5, .{ .display = .flex }, rem, 1, &.{ left, right });
        try engine.computeLayout(root, max_space, 1, {});
        try t.expectEqual(bounds(11, 0, 20, 9), try engine.layoutBounds(second, 1));
        engine.clear();
    }
}

test "allocation and callback failures on a warm measured leaf leave a retryable root" {
    const Once = struct {
        failed: bool = false,

        pub fn measure(self: *@This(), _: l.KnownDimensions, _: l.Constraints, _: *Counter) !Size {
            if (!self.failed) {
                self.failed = true;
                return error.FailedProbe;
            }
            return size(27, 11);
        }
    };
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var engine = Measured.init(failing.allocator());
    defer engine.deinit();
    var counter = Counter{};
    const key = Content{ .width = 23, .height = 12 };
    var id: Id = undefined;
    for (0..3) |_| {
        id = try engine.requestDefaultKeyedMeasure(3, rem, 1, key, Content.same, Content.measure);
        try engine.computeLayout(id, max_space, 1, &counter);
        try t.expectEqual(bounds(0, 0, 23, 12), try engine.layoutBounds(id, 1));
        engine.clear();
    }
    const warm_epoch = engine.absolute_epoch;
    failing.fail_index = failing.alloc_index;
    try t.expectError(error.OutOfMemory, engine.requestMeasuredLayout(3, .{}, rem, 1, Once{}));
    try t.expectEqual(0, engine.requestedScopeCount());
    try t.expectEqual(id, try engine.requestDefaultKeyedMeasure(3, rem, 1, key, Content.same, Content.measure));
    try engine.computeLayout(id, max_space, 1, &counter);
    try t.expectEqual(warm_epoch, engine.absolute_epoch);
    engine.clear();

    failing.fail_index = std.math.maxInt(usize);
    try t.expectEqual(id, try engine.requestMeasuredLayout(3, .{}, rem, 1, Once{}));
    try t.expectError(error.FailedProbe, engine.computeLayout(id, max_space, 1, &counter));
    try t.expect(engine.last_pass == null);
    try engine.computeLayout(id, max_space, 1, &counter);
    try t.expectEqual(bounds(0, 0, 27, 11), try engine.layoutBounds(id, 1));
    engine.clear();
    try t.expectEqual(id, try engine.requestLayout(3, fixed(8, 4), rem, 1, &.{}));
    try engine.computeLayout(id, max_space, 1, &counter);
    try t.expectEqual(bounds(0, 0, 8, 4), try engine.layoutBounds(id, 1));
    engine.clear();
    try t.expectEqual(id, try engine.requestDefaultKeyedMeasure(3, rem, 1, key, Content.same, Content.measure));
    try engine.computeLayout(id, max_space, 1, &counter);
    try t.expectEqual(bounds(0, 0, 23, 12), try engine.layoutBounds(id, 1));
}

test "independent layout roots preserve overlapping rows across scrolling, edits and resize" {
    const Row = struct {
        fn layout(engine: *Measured, frame: usize, index: usize, expect_hit: bool) ![4]Bounds {
            const edited = frame % 4 == 2 and index == frame + 5;
            const width: f32 = if ((frame / 6) % 2 == 0) 175.5 else 147;
            const scale: f32 = 1.25;
            var counts = Counter{};
            const first = try engine.requestLayout(index, fixed(11, 10), rem, scale, &.{});
            const label = try engine.requestDefaultKeyedMeasure(index, rem, scale, Content{
                .width = if (edited) 48 else 27,
                .height = 13,
            }, Content.same, Content.measure);
            const last = try engine.requestLayout(index, fixed(17, 9), rem, scale, &.{});
            const row = try engine.requestLayout(index, .{
                .display = .flex,
                .size = .init(.from(g.relative(1)), .from(px(30))),
                .padding = .all(.from(px(1.25))),
                .justify_content = .space_between,
            }, rem, scale, &.{ first, label, last });
            const epoch = engine.absolute_epoch;
            try engine.computeLayout(row, available(width, 30), scale, &counts);
            if (expect_hit) {
                try t.expectEqual(epoch, engine.absolute_epoch);
                try t.expectEqual(0, counts.probes + counts.finals);
            }
            return .{
                try engine.layoutBounds(label, scale),
                try engine.layoutBounds(row, scale),
                try engine.layoutBounds(first, scale),
                try engine.layoutBounds(last, scale),
            };
        }
    };
    var retained = Measured.init(t.allocator);
    defer retained.deinit();
    for (0..24) |frame| {
        var fresh = Measured.init(t.allocator);
        defer fresh.deinit();
        for (frame..frame + 9) |index| {
            // This interior row overlaps the previous range and was not
            // edited in either frame. New and discarded neighbors still
            // change the tree's structural epoch.
            const stable = index == frame + 2 and frame % 6 != 0;
            const expected = try Row.layout(&fresh, frame, index, false);
            const actual = try Row.layout(&retained, frame, index, stable);
            try t.expectEqual(expected, actual);
        }
        retained.clear();
    }
}

test "independent root provenance ends on attachment, subtree computation and a failed pass" {
    const Failing = struct {
        pub fn measure(_: *@This(), _: l.KnownDimensions, _: l.Constraints, _: *Counter) !Size {
            return error.Interrupted;
        }
    };
    var engine = Measured.init(t.allocator);
    defer engine.deinit();
    var counts = Counter{};
    const leaf = try engine.requestLayout(1, fixed(20, 15), rem, 1, &.{});
    try engine.computeLayout(leaf, max_space, 1, &counts);
    const parent = try engine.requestLayout(2, .{ .padding = .all(.from(px(3))) }, rem, 1, &.{leaf});
    const root = try engine.requestLayout(3, .{ .padding = .all(.from(px(5))) }, rem, 1, &.{parent});
    const separate = try engine.requestLayout(4, fixed(8, 6), rem, 1, &.{});
    try engine.computeLayout(root, max_space, 1, &counts);
    try t.expectEqual(bounds(8, 8, 20, 15), try engine.layoutBounds(leaf, 1));
    try engine.computeLayout(separate, max_space, 1, &counts);
    try engine.computeLayout(leaf, max_space, 1, &counts);
    try engine.computeLayout(separate, max_space, 1, &counts);
    const before = engine.absolute_epoch;
    try engine.computeLayout(root, max_space, 1, &counts);
    try t.expect(before != engine.absolute_epoch);
    const failure = try engine.requestMeasuredLayout(5, .{}, rem, 1, Failing{});
    try t.expectError(error.Interrupted, engine.computeLayout(failure, max_space, 1, &counts));
    const failed = engine.absolute_epoch;
    try engine.computeLayout(root, max_space, 1, &counts);
    try t.expect(failed != engine.absolute_epoch);
    try t.expectEqual(bounds(8, 8, 20, 15), try engine.layoutBounds(leaf, 1));
    engine.clear();

    // Release the old parent while retaining the leaf. A previous pass
    // from before the leaf was ever attached cannot describe it now.
    try t.expectEqual(leaf, try engine.requestLayout(1, fixed(20, 15), rem, 1, &.{}));
    engine.clear();
    try t.expectEqual(leaf, try engine.requestLayout(1, fixed(20, 15), rem, 1, &.{}));
    const detached = engine.absolute_epoch;
    try engine.computeLayout(leaf, max_space, 1, &counts);
    try t.expect(detached != engine.absolute_epoch);
    try t.expectEqual(bounds(0, 0, 20, 15), try engine.layoutBounds(leaf, 1));
}
