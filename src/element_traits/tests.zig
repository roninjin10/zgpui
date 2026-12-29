//! Protocol and integration tests for the Apache-2.0 Zig rewrite of
//! zed-industries/gpui crates/gpui/src/element.rs and
//! crates/gpui_macros/src/derive_into_element.rs.
const std = @import("std");
const t = std.testing;
const traits = @import("../element_traits.zig");
const W = @import("../window.zig").Window;
const UI = W.E;
const App = @import("../app.zig").App;

const elements = @import("../element.zig");
const text = @import("../text.zig");
const ts = @import("../text_system.zig");
const div = @import("../div.zig");
const g = @import("../geometry.zig");
const px = g.px;
const view = @import("../view.zig");
const color = @import("../color.zig");
const a11y = @import("../a11y.zig");
const Allocator = std.mem.Allocator;

const Minimal = struct {
    pub const LayoutId = usize;
    pub const AvailableSpace = enum { min, max };
};

test "element traits unit concrete identity, custom conversion and fluent methods" {
    const Empty = elements.Empty(Minimal);
    const Token = struct {
        count: usize,
        pub fn intoElement(self: @This()) !Empty {
            if (self.count == 0) return error.NoValue;
            return .{};
        }
        fn double(self: @This()) @This() {
            return .{ .count = self.count * 2 };
        }
        fn add(self: @This(), n: usize) @This() {
            return .{ .count = self.count + n };
        }
        fn amount(self: @This()) usize {
            return self.count;
        }
    };
    const Ops = traits.IntoElement(Minimal, Token);
    try t.expect(Ops.Element == Empty);
    try t.expectError(error.NoValue, traits.intoElement(Minimal, Token{ .count = 0 }));
    const first = Ops.when(.{ .count = 1 }, false, Token.double);
    const next = Ops.whenElse(first, true, Token.double, struct {
        fn fail(_: Token) Token {
            unreachable;
        }
    }.fail);
    const added = Ops.whenSome(next, @as(?usize, 3), Token.add);
    const last = Ops.whenNone(added, @as(?usize, null), Token.double);
    try t.expectEqual(10, Ops.map(last, Token.amount));
    const value = try Ops.intoElement(last);
    const moved = try traits.intoElement(Minimal, value);
    const Leaf = traits.Element(Minimal, Empty);
    try t.expectEqual(null, Leaf.id(&moved));
    try t.expectEqual(null, Leaf.sourceLocation(&moved));
    try t.expectEqual(null, Leaf.a11yRole(&moved));
    var node = a11y.Node.init(.button);
    try Leaf.writeA11yInfo(&moved, &node);
    try t.expectEqual(a11y.Role.button, node.role);
}

test "element traits unit derived inputs stay owned until rendered or dropped" {
    const Component = struct {
        const D = traits.deriveIntoElement(Minimal, @This());
        pub const intoElement = D.intoElement;
        drops: *usize,
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
        pub fn render(self: @This(), _: *Minimal, _: *App) elements.Empty(Minimal) {
            self.drops.* += 1;
            return .{};
        }
    };
    var drops: usize = 0;
    var result = try traits.intoElement(Minimal, Component{ .drops = &drops });
    try t.expectEqual(0, drops);
    result.deinit(t.allocator);
    try t.expectEqual(1, drops);
}

test "element traits unit borrowed and owned string conversions" {
    const Shared = @import("../shared_string.zig").SharedString;
    const owned = try Shared.init(t.allocator, "shared message");
    var first = try traits.intoElement(Minimal, owned);
    defer first.deinit();
    var second = try traits.intoElement(Minimal, "literal");
    defer second.deinit();
    try t.expect(@TypeOf(first) == text.Text);
    try t.expectEqualStrings("shared message", first.asStr());
    try t.expectEqualStrings("literal", second.asStr());
    try t.expect(first.id() == null and second.id() == null);
}

const Counts = struct { renders: usize = 0, drops: usize = 0 };

fn Badge(comptime Value: type) type {
    return struct {
        const Self = @This();
        const Derived = traits.deriveIntoElement(W, Self);
        pub const intoElement = Derived.intoElement;
        pub const intoAnyElement = Derived.intoAnyElement;
        counts: *Counts,
        width: Value,
        fail: bool = false,

        pub fn deinit(self: *Self) void {
            self.counts.drops += 1;
        }
        pub fn render(self: Self, w: *W, cx: *App) !div.Div(W) {
            var owned = self;
            defer owned.deinit();
            self.counts.renders += 1;
            try t.expect(w.element_id_stack.ids.getLast().eql(.from(@typeName(Self))));
            if (self.fail) return error.BadgeFailed;
            return (try div.div(W, cx.allocator)).w(px(@floatFromInt(self.width))).h(px(9)).bg(color.red());
        }
    };
}

test "element traits derived generic components draw once, preserve source and recover after failure" {
    const B = Badge(u16);
    const D = traits.deriveIntoElement(W, B);
    try t.expect(D.Element == view.ViewElement(W, B));
    try t.expect(UI.IntoElement(B) == D.Element);
    try t.expect(traits.RenderOnce(W, B).Output == div.Div(W));
    var cx = try App.init(t.allocator, t.io);
    defer cx.deinit();
    var fonts = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&fonts));
    defer system.deinit();
    const w = try W.create(&cx, &system, .{ .viewport = .init(px(140), px(65)) });
    defer w.destroy();

    var counts: Counts = .{};
    const source = @src();
    var erased = try D.intoAnyElementAt(.{ .width = 17, .counts = &counts }, source);
    const component = (try erased.downcastMut(D.Element)).?;
    try t.expectEqual(null, component.id());
    if (@import("builtin").mode == .debug) {
        try t.expectEqual(source.line, component.sourceLocation().?.line);
        try t.expectEqualStrings(source.file, component.sourceLocation().?.file);
    } else try t.expectEqual(null, component.sourceLocation());
    const maybe: ?Badge(u8) = .{ .width = 21, .counts = &counts };
    const parent = try traits.children(W, try div.div(W, t.allocator), .{ erased, maybe, @as(?B, null), null });
    try t.expectEqual(2, parent.items.items.len);
    try t.expectEqual(Counts{}, counts);
    const scene = try w.draw(parent);
    try t.expectEqual(2, scene.quads.items.len);
    try t.expectEqual(17, scene.quads.items[0].bounds.size.width.value);
    try t.expectEqual(21, scene.quads.items[1].bounds.size.width.value);
    try t.expectEqual(Counts{ .renders = 2, .drops = 2 }, counts);

    try t.expectError(error.BadgeFailed, w.draw((try div.div(W, t.allocator))
        .child(B{ .counts = &counts, .width = 2, .fail = true })
        .child(B{ .counts = &counts, .width = 3 })));
    try t.expectEqual(Counts{ .renders = 3, .drops = 4 }, counts);
    const recovered = try w.draw(try traits.intoAnyElement(W, B{ .width = 22, .counts = &counts }));
    try t.expectEqual(1, recovered.quads.items.len);
    try t.expectEqual(Counts{ .renders = 4, .drops = 5 }, counts);
}

const Bag = struct {
    const Methods = traits.ParentElement(W, @This());
    pub const child = Methods.child;
    pub const children = Methods.children;
    allocator: Allocator = t.allocator,
    items: std.ArrayList(UI.AnyElement) = .empty,
    limit: usize = std.math.maxInt(usize),

    pub fn extend(self: *Bag, additions: []const UI.AnyElement) !void {
        if (self.items.items.len + additions.len > self.limit) return error.Full;
        try self.items.appendSlice(self.allocator, additions);
    }
    pub fn deinit(self: *Bag) void {
        for (self.items.items) |*entry| entry.deinit();
        self.items.deinit(self.allocator);
        self.* = undefined;
    }
};

/// Before conversion this owns a resource. Conversion transfers it to a
/// deferred component, so early cleanup can be checked at either stage.
const Item = struct {
    counts: *Counts,
    index: u16,
    fail: bool = false,

    pub fn deinit(self: *Item) void {
        self.counts.drops += 1;
    }
    pub fn intoElement(self: Item) !Badge(u16).Derived.Element {
        if (self.fail) {
            var owned = self;
            owned.deinit();
            return error.NoConversion;
        }
        return (Badge(u16){ .width = self.index, .counts = self.counts }).intoElement();
    }
    fn read(entry: *UI.AnyElement) !u16 {
        const body = (try entry.downcastMut(Badge(u16).Derived.Element)) orelse return error.UnexpectedType;
        return body.view.?.width;
    }
};

test "element traits parent accepts optional, mixed, string, erased and empty inputs in order" {
    var counts: Counts = .{};
    var parent = Bag{};
    defer parent.deinit();
    const item = Item{ .counts = &counts, .index = 8 };
    const some: ?Item = item;
    _ = try (try parent.child(null)).children(@as(?Item, null));
    _ = try parent.children(.{});
    _ = try parent.children(&.{ null, @as(?Item, null) });
    _ = try parent.children([_]Item{});
    try t.expectEqual(0, parent.items.items.len);
    _ = try parent.children(some);
    _ = try parent.children("label");
    var first = try traits.intoAnyElement(W, UI.Empty{});
    const original = (try first.downcastMut(UI.Empty)).?;
    const moved = try traits.intoElement(W, @as(?UI.AnyElement, first));
    _ = try parent.children(.{ @as(?[]const u8, null), moved, @as(?UI.Empty, .{}) });
    const entries = parent.items.items;
    try t.expectEqual(4, entries.len);
    try t.expectEqual(8, try Item.read(&entries[0]));
    try t.expectEqualStrings("label", (try entries[1].downcastMut(text.Text)).?.asStr());
    try t.expectEqual(original, (try entries[2].downcastMut(UI.Empty)).?);
    try t.expect((try entries[3].downcastMut(UI.Empty)) != null);
    var hidden = try traits.intoElement(W, @as(?Item, null));
    defer hidden.deinit();
    try t.expect((try hidden.downcastMut(UI.Empty)) != null);
    var literal = try traits.intoAnyElement(W, null);
    defer literal.deinit();
    try t.expect((try literal.downcastMut(UI.Empty)) != null);
}

test "element traits tuple conversion failure drops erased and optional suffix and transfers the prefix" {
    var counts: Counts = .{};
    {
        var parent = Bag{};
        defer parent.deinit();
        const erased = try traits.intoAnyElement(W, Item{ .counts = &counts, .index = 1 });
        try t.expectError(error.NoConversion, parent.children(.{
            Item{ .counts = &counts, .index = 2 },
            Item{ .counts = &counts, .index = 3, .fail = true },
            @as(?Item, .{ .counts = &counts, .index = 4 }),
            erased,
            @as(?Item, null),
            null,
        }));
        try t.expectEqual(1, parent.items.items.len);
        try t.expectEqual(2, try Item.read(&parent.items.items[0]));
        try t.expectEqual(3, counts.drops);
    }
    try t.expectEqual(4, counts.drops);
    const previous = try traits.child(W, Bag{ .limit = 2 }, Item{ .counts = &counts, .index = 4 });
    const more = [_]Item{ .{ .counts = &counts, .index = 5 }, .{ .counts = &counts, .index = 6 }, .{ .counts = &counts, .index = 7 } };
    try t.expectError(error.Full, traits.children(W, previous, &more));
    try t.expectEqual(8, counts.drops);
}

const Iter = struct {
    remaining: []Item,
    closes: *usize,
    fail_at: ?u16 = null,

    pub fn next(self: *Iter) !?Item {
        if (self.remaining.len == 0) return null;
        const entry = self.remaining[0];
        if (entry.index == self.fail_at) return error.ReadFailed;
        self.remaining = self.remaining[1..];
        return entry;
    }
    pub fn deinit(self: *Iter) void {
        for (self.remaining) |*entry| entry.deinit();
        self.closes.* += 1;
        self.* = undefined;
    }
};

test "element traits owned and borrowed iterators stop at failure without consuming extra items" {
    const Into = struct {
        iter: Iter,
        fail: bool = false,
        pub fn intoIterator(self: @This()) !Iter {
            if (self.fail) {
                var iter = self.iter;
                iter.deinit();
                return error.CannotStart;
            }
            return self.iter;
        }
    };
    for (0..5) |scenario| {
        var counts: Counts = .{};
        var closes: usize = 0;
        var values: [4]Item = undefined;
        for (&values, 0..) |*entry, i| entry.* = .{ .counts = &counts, .index = @intCast(i) };
        var iter = Iter{ .remaining = &values, .closes = &closes };
        {
            var parent = Bag{ .limit = 2 };
            defer parent.deinit();
            switch (scenario) {
                0 => {
                    defer iter.deinit();
                    try t.expectError(error.Full, parent.children(&iter));
                    try t.expectEqual(1, counts.drops);
                    try t.expectEqual(0, closes);
                    try t.expectEqual(1, iter.remaining.len);
                    try t.expectEqual(3, iter.remaining[0].index);
                },
                1 => {
                    iter.fail_at = 1;
                    try t.expectError(error.ReadFailed, parent.children(iter));
                    try t.expectEqual(1, parent.items.items.len);
                    try t.expectEqual(3, counts.drops);
                },
                2 => {
                    try t.expectError(error.CannotStart, parent.children(Into{ .iter = iter, .fail = true }));
                    try t.expectEqual(0, parent.items.items.len);
                },
                3 => {
                    try t.expectError(error.Full, parent.children(Into{ .iter = iter }));
                    try t.expectEqual(2, counts.drops);
                },
                4 => {
                    parent.limit = 4;
                    _ = try parent.children(Into{ .iter = iter });
                    for (parent.items.items, 0..) |*entry, i| try t.expectEqual(i, try Item.read(entry));
                },
                else => unreachable,
            }
        }
        try t.expectEqual(1, closes);
        try t.expectEqual(4, counts.drops);
    }
}

test "element traits iterable borrows its source, releases its owned cursor and propagates next errors" {
    const Range = struct {
        const Self = @This();
        counts: *Counts,
        closes: *usize,
        drops: *usize,
        const Cursor = struct {
            source: *const Self,
            index: u16 = 0,
            pub fn next(self: *@This()) !?Item {
                if (self.index == 3) return error.Stop;
                defer self.index += 1;
                return .{ .counts = self.source.counts, .index = self.index };
            }
            pub fn deinit(self: *@This()) void {
                self.source.closes.* += 1;
            }
        };
        pub fn iterator(self: *const @This()) Cursor {
            return .{ .source = self };
        }
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    var counts: Counts = .{};
    var closes: usize = 0;
    var drops: usize = 0;
    var source = Range{ .counts = &counts, .closes = &closes, .drops = &drops };
    try t.expectError(error.Stop, traits.children(W, Bag{}, &source));
    try t.expectEqual(0, drops);
    try t.expectError(error.Stop, traits.children(W, Bag{}, source));
    try t.expectEqual(1, drops);
    try t.expectEqual(2, closes);
    try t.expectEqual(6, counts.drops);
}

fn allocations(a: Allocator, chunk: usize) !void {
    var arena = try elements.ElementArena.init(a, chunk);
    defer arena.deinit();
    var counts: Counts = .{};
    defer std.debug.assert(counts.drops == 9);
    var scope = elements.ElementArenaScope.enter(&arena);
    defer scope.deinit();
    var parent = Bag{ .allocator = a };
    defer parent.deinit();
    const values: [9]Item = @splat(.{ .counts = &counts, .index = 1 });
    _ = try parent.children(values);
}

test "element traits every failure while erasing and appending cleans up heap and arena inputs" {
    try t.checkAllAllocationFailures(t.allocator, allocations, .{@as(usize, 4)});
    try t.checkAllAllocationFailures(t.allocator, allocations, .{@as(usize, 4096)});
}

test "element traits randomized optional slices preserve exact successful prefix and release every resource" {
    var rng = std.Random.DefaultPrng.init(0x7a46c5);
    const random = rng.random();
    var arena = try elements.ElementArena.init(t.allocator, 4096);
    defer arena.deinit();
    for (0..160) |_| {
        var counts: Counts = .{};
        var inputs: [32]?Item = undefined;
        const n = random.intRangeAtMost(usize, 0, inputs.len);
        const limit = random.intRangeAtMost(usize, 0, n);
        var expected: [32]u16 = undefined;
        var len: usize = 0;
        var total: usize = 0;
        var failure: ?anyerror = null;
        for (inputs[0..n], 0..) |*slot, i| {
            slot.* = null;
            if (random.boolean()) continue;
            const fail = random.uintLessThan(u8, 10) == 0;
            slot.* = .{ .counts = &counts, .index = @intCast(i), .fail = fail };
            total += 1;
            if (failure != null) continue;
            if (fail) {
                failure = error.NoConversion;
            } else if (len == limit) {
                failure = error.Full;
            } else {
                expected[len] = @intCast(i);
                len += 1;
            }
        }
        {
            var scope = elements.ElementArenaScope.enter(&arena);
            defer scope.deinit();
            var parent = Bag{ .limit = limit };
            defer parent.deinit();
            const result = parent.children(inputs[0..n]);
            if (failure) |err| try t.expectError(err, result) else try t.expect(try result == &parent);
            try t.expectEqual(len, parent.items.items.len);
            for (parent.items.items, expected[0..len]) |*entry, index| try t.expectEqual(index, try Item.read(entry));
        }
        try t.expectEqual(Counts{ .drops = total }, counts);
    }
}

const Bounds = g.Bounds(g.Pixels);
const Global = ?*const elements.GlobalElementId;
const Inspector = ?*const UI.InspectorElementId;

fn Forward(comptime E: type) type {
    const Ops = traits.Element(W, E);
    return struct {
        const Self = @This();
        pub const RequestLayoutState = Ops.RequestLayoutState;
        pub const PrepaintState = Ops.PrepaintState;
        inner: E,

        pub fn deinit(self: *Self) void {
            self.inner.deinit();
        }
        pub fn id(self: *const Self) ?elements.ElementId {
            return Ops.id(&self.inner);
        }
        pub fn sourceLocation(self: *const Self) ?std.lang.SourceLocation {
            return Ops.sourceLocation(&self.inner);
        }
        pub fn requestLayout(self: *Self, global: Global, inspector: Inspector, w: *W, cx: *App) !UI.LayoutRequest(RequestLayoutState) {
            return Ops.requestLayout(&self.inner, global, inspector, w, cx);
        }
        pub fn prepaint(self: *Self, global: Global, inspector: Inspector, bounds: Bounds, state: *RequestLayoutState, w: *W, cx: *App) !PrepaintState {
            return Ops.prepaint(&self.inner, global, inspector, bounds, state, w, cx);
        }
        pub fn paint(self: *Self, global: Global, inspector: Inspector, bounds: Bounds, state: *RequestLayoutState, prepared: *PrepaintState, w: *W, cx: *App) !void {
            return Ops.paint(&self.inner, global, inspector, bounds, state, prepared, w, cx);
        }
    };
}

test "element traits a consumer delegates all phases to a concrete div and erased subtree" {
    var cx = try App.init(t.allocator, t.io);
    defer cx.deinit();
    var fonts = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&fonts));
    defer system.deinit();
    const w = try W.create(&cx, &system, .{ .viewport = .init(px(100), px(50)) });
    defer w.destroy();
    const D = div.Div(W);
    const inner = (try div.div(W, t.allocator)).id("paint").size(px(12)).bg(color.red());
    const wrapped = Forward(D){ .inner = inner };
    try t.expect(wrapped.id().?.eql(.from("paint")));
    const erased = try traits.Element(W, Forward(D)).intoAny(wrapped);
    const outer = Forward(UI.AnyElement){ .inner = erased };
    try t.expect(outer.id() == null and outer.sourceLocation() == null);
    const scene = try w.draw(outer);
    try t.expectEqual(1, scene.quads.items.len);
    try t.expectEqual(12, scene.quads.items[0].bounds.size.height.value);
}

test "element traits accessibility defaults, interactive builders and fallible synthetic children" {
    const D = div.Div(W);
    const Ops = traits.Element(W, D);
    const Synthetic = struct {
        fn insert(builder: *a11y.A11ySubtreeBuilder) !void {
            try t.expect(try builder.pushChild(builder.syntheticNodeId("fruit"), .text("pear")));
        }
    };
    var nodes = a11y.A11yNodeBuilder.init(t.allocator);
    defer nodes.deinit();
    try nodes.beginFrame(null, null);
    const source = @src();
    var parent = (try div.divAt(W, t.allocator, source)).id("menu").role(.button).ariaLabel("Choices").a11ySyntheticChildren(Synthetic.insert);
    defer parent.deinit();
    try parent.check();
    try t.expect(Ops.id(&parent).?.eql(.from("menu")));
    if (@import("../inspector.zig").enabled) try t.expectEqual(source.line, Ops.sourceLocation(&parent).?.line);
    var node = a11y.Node.init(Ops.a11yRole(&parent).?);
    try Ops.writeA11yInfo(&parent, &node);
    try t.expectEqual(a11y.Role.button, node.role);
    try t.expectEqualStrings("Choices", node.label.?);
    try t.expect(try nodes.push(19, node));
    var builder = a11y.A11ySubtreeBuilder.init(19, &nodes);
    var prepared: Ops.PrepaintState = null;
    try Ops.a11ySyntheticChildren(&parent, &prepared, &builder);
    try t.expect(nodes.hasNode(builder.syntheticNodeId("fruit")));

    const Leaf = struct {
        pub const RequestLayoutState = void;
        pub const PrepaintState = usize;
        pub fn requestLayout(_: *@This(), _: Global, _: Inspector, w: *W, cx: *App) !UI.LayoutRequest(void) {
            return .{ .layout_id = try w.requestLayout(.{}, &.{}, cx), .state = {} };
        }
        pub fn prepaint(_: *@This(), _: Global, _: Inspector, _: Bounds, _: *void, _: *W, _: *App) usize {
            return 1;
        }
        pub fn paint(_: *@This(), _: Global, _: Inspector, _: Bounds, _: *void, _: *usize, _: *W, _: *App) void {}
        pub fn a11ySyntheticChildren(_: *@This(), state: *usize, _: *a11y.A11ySubtreeBuilder) !void {
            state.* += 1;
            return error.SyntheticFailed;
        }
    };
    var leaf = Leaf{};
    var state: usize = 1;
    try t.expectError(error.SyntheticFailed, traits.Element(W, Leaf).a11ySyntheticChildren(&leaf, &state, &builder));
    try t.expectEqual(2, state);
    var empty = UI.Empty{};
    var unused: void = {};
    try traits.Element(W, UI.Empty).a11ySyntheticChildren(&empty, &unused, &builder);
    try nodes.pop();
}

test "element traits RenderOnce resolves fallible optional output and custom erasure directly" {
    const Custom = struct {
        visits: *usize,
        pub fn intoElement(self: @This()) UI.Empty {
            self.visits.* += 100;
            return .{};
        }
        pub fn intoAnyElement(self: @This()) !UI.AnyElement {
            self.visits.* += 1;
            return UI.intoAny(UI.Empty{});
        }
    };
    const Consumer = struct {
        visits: *usize,
        result: enum { success, missing, fail },
        pub fn render(self: @This(), _: anytype, _: *App) !?Custom {
            return switch (self.result) {
                .success => .{ .visits = self.visits },
                .missing => null,
                .fail => error.RenderFailed,
            };
        }
    };
    var cx = try App.init(t.allocator, t.io);
    defer cx.deinit();
    var fonts = ts.NoopTextSystem.init();
    var system = try ts.TextSystem.init(t.allocator, t.io, .init(&fonts));
    defer system.deinit();
    const w = try W.create(&cx, &system, .{ .viewport = .init(px(100), px(50)) });
    defer w.destroy();
    var visits: usize = 0;
    const Render = traits.RenderOnce(W, Consumer);
    try t.expect(Render.Output == ?Custom);
    try t.expect(Render.Element == UI.AnyElement);
    var success = try Render.renderAny(.{ .visits = &visits, .result = .success }, w, &cx);
    defer success.deinit();
    try t.expect((try success.downcastMut(UI.Empty)) != null);
    var missing = try Render.renderAny(.{ .visits = &visits, .result = .missing }, w, &cx);
    defer missing.deinit();
    try t.expect((try missing.downcastMut(UI.Empty)) != null);
    try t.expectError(error.RenderFailed, Render.renderAny(.{ .visits = &visits, .result = .fail }, w, &cx));
    try t.expectEqual(1, visits);
}

test "element traits extend transfers an erased batch once and consumes iterators lazily" {
    const Sink = struct {
        calls: usize = 0,
        count: usize = 0,
        pub fn extend(self: *@This(), items: []const UI.AnyElement) void {
            self.calls += 1;
            self.count += items.len;
            for (items) |value| {
                var owned = value;
                owned.deinit();
            }
        }
    };
    const Generator = struct {
        left: usize,
        counts: *Counts,
        pub fn next(self: *@This()) !?UI.AnyElement {
            if (self.left == 0) return null;
            self.left -= 1;
            return try traits.intoAnyElement(W, Item{ .counts = self.counts, .index = 3 });
        }
    };
    var counts: Counts = .{};
    var sink = Sink{};
    var iter = Generator{ .counts = &counts, .left = 5 };
    const batch = [_]UI.AnyElement{ (try iter.next()).?, (try iter.next()).? };
    try traits.ParentElement(W, Sink).extend(&sink, batch);
    try t.expectEqual(1, sink.calls);
    try t.expectEqual(2, sink.count);
    try t.expectEqual(2, counts.drops);
    var limited = Bag{ .limit = 0 };
    defer limited.deinit();
    try t.expectError(error.Full, Bag.Methods.extend(&limited, &iter));
    try t.expectEqual(2, iter.left);
    try t.expectEqual(3, counts.drops);
    const rejected = [_]UI.AnyElement{ (try iter.next()).?, (try iter.next()).? };
    try t.expectError(error.Full, Bag.Methods.extend(&limited, &rejected));
    try t.expectEqual(5, counts.drops);
}

test "element traits defaults can be exported and erasure overrides run exactly once" {
    const Custom = struct {
        calls: *usize,
        const Self = @This();
        pub const RequestLayoutState = void;
        pub const PrepaintState = void;
        pub const intoElement = traits.IntoElement(W, Self).intoElement;
        pub const intoAnyElement = traits.IntoElement(W, Self).intoAnyElement;
        pub fn intoAny(self: Self) anyerror!UI.AnyElement {
            self.calls.* += 1;
            return UI.intoAny(UI.Empty{});
        }
        pub fn requestLayout(_: *Self, _: Global, _: Inspector, w: *W, cx: *App) !UI.LayoutRequest(void) {
            return .{ .layout_id = try w.requestLayout(.{}, &.{}, cx), .state = {} };
        }
        pub fn prepaint(_: *Self, _: Global, _: Inspector, _: Bounds, _: *void, _: *W, _: *App) void {}
        pub fn paint(_: *Self, _: Global, _: Inspector, _: Bounds, _: *void, _: *void, _: *W, _: *App) void {}
    };
    var visits: usize = 0;
    const concrete = try (Custom{ .calls = &visits }).intoElement();
    var a = try concrete.intoAnyElement();
    defer a.deinit();
    var b = try traits.Element(W, Custom).intoAny(.{ .calls = &visits });
    defer b.deinit();
    try t.expect((try a.downcastMut(UI.Empty)) != null);
    try t.expect((try b.downcastMut(UI.Empty)) != null);
    try t.expectEqual(2, visits);
}

/// Instantiate in the aggregate test root to exercise the installed API
/// through Window.draw and Div's own builders, including optional results.
pub fn IntegrationTests(comptime gpui: type) type {
    return struct {
        test "element traits exported protocols reach the regular Window and Div methods" {
            const ItemView = struct {
                const Derived = gpui.deriveIntoElement(W, @This());
                pub const intoElement = Derived.intoElement;
                pub const intoAnyElement = Derived.intoAnyElement;
                count: *usize,

                pub fn render(self: @This(), _: *W, _: *App) ?UI.Empty {
                    self.count.* += 1;
                    return null;
                }
            };
            try t.expect(gpui.Element(W, UI.Empty).PrepaintState == void);
            try t.expect(gpui.IntoElement(W, ItemView).Element == gpui.ViewElement(W, ItemView));
            try t.expect(gpui.ParentElement(W, gpui.Div(W)) == UI.ParentElement(gpui.Div(W)));
            try t.expect(gpui.RenderOnce(W, ItemView).Output == ?UI.Empty);
            var cx = try App.init(t.allocator, t.io);
            defer cx.deinit();
            var fonts = ts.NoopTextSystem.init();
            var system = try ts.TextSystem.init(t.allocator, t.io, .init(&fonts));
            defer system.deinit();
            const w = try W.create(&cx, &system, .{ .viewport = .init(px(100), px(50)) });
            defer w.destroy();
            var count: usize = 0;
            const one: ?ItemView = .{ .count = &count };
            const tree = (try gpui.div(W, t.allocator)).children(@as(?ItemView, null)).children(one).child(null).children(.{ one, null });
            try t.expectEqual(2, tree.items.items.len);
            _ = try w.draw(tree);
            try t.expectEqual(2, count);
            _ = try w.draw(one);
            try t.expectEqual(3, count);
            _ = try w.draw(try UI.intoElement(@as(?ItemView, null)));
            _ = try w.draw(try gpui.intoElement(W, @as(?ItemView, null)));
        }
    };
}
