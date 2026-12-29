const std = @import("std");
const t = std.testing;
const g = @import("../geometry.zig");
const p = g.px;
const api = @import("../list.zig");
const State = api.ListState(W);

test "list: count, prefix lookup, row replacement and provisional offsets" {
    var state = try State.init(t.allocator, 100, .top, p(10));
    defer state.deinit();
    _ = try state.withUniformItemHeight(p(10));
    try t.expectEqual(100, state.itemCount());
    try t.expectEqual(1000, state.maxOffsetForScrollbar().y.value);
    state.scrollBy(p(101));
    try t.expectEqual(api.ListOffset{ .item_ix = 10, .offset_in_item = p(1) }, state.logicalScrollTop());
    try state.remeasure();
    try state.remeasureItems(.{ .start = 10, .end = 20 });
    try state.splice(.{ .start = 0, .end = 5 }, 4);
    try t.expectEqual(9, state.logicalScrollTop().item_ix);
    try state.splice(.{ .start = 8, .end = 10 }, 0);
    try t.expectEqual(api.ListOffset{ .item_ix = 8 }, state.logicalScrollTop());
    try t.expectEqual(97, state.itemCount());
    try t.expectError(error.InvalidRowRange, state.splice(.{ .start = 0, .end = 98 }, 1));
    try state.reset(17);
    try t.expectEqual(0, state.maxOffsetForScrollbar().y.value);
}

const W = @import("../window.zig").Window;
const App = @import("../app.zig").App;
const ts = @import("../text_system.zig");
const d = @import("../div.zig");
const color = @import("../color.zig");

const Harness = struct {
    app: App,
    fonts: ts.NoopTextSystem,
    system: ts.TextSystem,
    window: *W,
    fn init(self: *Harness, height: f32) !void {
        self.app = try App.init(t.allocator, t.io);
        errdefer self.app.deinit();
        self.fonts = ts.NoopTextSystem.init();
        self.system = try ts.TextSystem.init(t.allocator, t.io, .init(&self.fonts));
        errdefer self.system.deinit();
        self.window = try W.create(&self.app, &self.system, .{ .viewport = .init(p(100), p(height)) });
    }
    fn deinit(self: *Harness) void {
        self.window.destroy();
        self.system.deinit();
        self.app.deinit();
    }
};
const Rows = struct {
    height: f32 = 10,
    calls: usize = 0,
    pub fn call(self: *Rows, _: usize, _: *W, _: *App) !d.Div(W) {
        self.calls += 1;
        return (try d.div(W, t.allocator)).wFull().h(p(self.height)).bg(color.red());
    }
    fn draw(self: *Rows, h: *Harness, state: State) !usize {
        self.calls = 0;
        const list = (try api.list(W, state, self)).sizeFull();
        return (try h.window.draw(list)).quads.items.len;
    }
};
test "list: native Window renders only viewport and measures overdraw" {
    var h: Harness = undefined;
    try h.init(50);
    defer h.deinit();
    var state = try State.init(t.allocator, 1_000, .top, p(20));
    defer state.deinit();
    var rows = Rows{};
    try t.expectEqual(5, try rows.draw(&h, state));
    try t.expectEqual(7, rows.calls);
    try t.expectEqual(5, try rows.draw(&h, state));
    try t.expectEqual(5, rows.calls);
    state.scrollToEnd();
    try t.expectEqual(5, try rows.draw(&h, state));
    try t.expectEqual(995, state.logicalScrollTop().item_ix);
}

const u = @import("../uniform_list.zig");
const Uniform = struct {
    row: f32 = 10,
    width: f32 = 100,
    count: usize = 100,
    flipped: bool = false,
    first: usize = 0,
    last: usize = 0,
    measure_index: usize = 0,
    calls: usize = 0,

    pub fn call(self: *Uniform, range: d.RowRange, _: *W, _: *App, output: *u.UniformListItems(W)) !void {
        self.calls += 1;
        if (self.calls <= 2) self.measure_index = range.start;
        self.first = range.start;
        self.last = range.end;
        for (range.start..range.end) |ix| {
            try output.append((try d.div(W, t.allocator)).id(ix).h(p(self.row)).w(p(self.width)).bg(if (ix % 2 == 0) color.red() else color.blue()));
        }
    }
    fn element(self: *Uniform, handle: u.UniformListScrollHandle) !u.UniformList(W) {
        self.calls = 0;
        return (try u.uniformList(W, t.allocator, "entries", self.count, self)).trackScroll(handle).yFlipped(self.flipped).sizeFull();
    }
    fn draw(self: *Uniform, h: *Harness, handle: u.UniformListScrollHandle) !usize {
        const scene = try h.window.draw(try self.element(handle));
        return scene.quads.items.len;
    }
};

test "list: uniform strict and non-strict jumps, empty and flipped" {
    var h: Harness = undefined;
    try h.init(50);
    defer h.deinit();
    var handle = try u.UniformListScrollHandle.init(t.allocator);
    defer handle.deinit();
    var rows = Uniform{};
    try t.expectEqual(5, try rows.draw(&h, handle));
    try t.expectEqual(0, rows.first);
    try t.expectEqual(5, rows.last);
    try t.expectEqual(100, handle.state.base_handle.childrenCount());
    handle.scrollToItem(3, .top);
    try t.expectEqual(3, handle.logicalScrollTopIndex());
    _ = try rows.draw(&h, handle);
    try t.expectEqual(0, handle.logicalScrollTopIndex());
    handle.scrollToItemStrict(3, .top);
    _ = try rows.draw(&h, handle);
    try t.expectEqual(3, handle.logicalScrollTopIndex());
    handle.scrollToBottom();
    _ = try rows.draw(&h, handle);
    try t.expectEqual(95, handle.logicalScrollTopIndex());
    try t.expectEqual(true, handle.isScrolledToEnd().?);
    rows.flipped = true;
    _ = try rows.draw(&h, handle);
    try t.expectEqual(99, handle.logicalScrollTopIndex());
    rows.count = 0;
    try t.expectEqual(0, try rows.draw(&h, handle));
    try t.expectEqual(false, handle.isScrollable());
}

fn wheel(h: *Harness, dy: f32) !void {
    _ = try h.window.dispatchEvent(&.{ .scroll = .{ .position = .init(p(8), p(8)), .delta = .{ .pixels = .init(p(0), p(dy)) } } });
}
fn expectedFirst(strategy: u.ScrollStrategy, strict: bool, offset: usize, target: usize) usize {
    const start = if (strategy == .bottom) 0 else offset;
    const end = if (strategy == .bottom) 5 - offset else 5;
    if (!strict and target >= start + 5 and target < end + 5) return 5;
    const slot = switch (strategy) {
        .top => start,
        .center => (start + end - 1) / 2,
        .bottom => end - 1,
        .nearest => std.math.clamp(target -| 5, start, end - 1),
    };
    return @min(10, target -| slot);
}
test "list: all uniform strategy, visibility, strictness, offset and flip combinations" {
    var h: Harness = undefined;
    try h.init(100);
    defer h.deinit();
    for ([_]bool{ false, true }) |flipped| {
        for ([_]f32{ 20, 12.5 }) |row| {
            try h.window.resize(.init(p(100), p(5 * row)), 2);
            var rows = Uniform{ .row = row, .flipped = flipped, .count = 15 };
            var handle = try u.UniformListScrollHandle.init(t.allocator);
            defer handle.deinit();
            _ = try rows.draw(&h, handle);
            for ([_]u.ScrollStrategy{ .top, .center, .bottom, .nearest }) |strategy| {
                for ([_]bool{ false, true }) |strict| {
                    for ([_]usize{ 0, 2 }) |offset| {
                        for (0..15) |target| {
                            const index = if (flipped) 14 - target else target;
                            handle.state.base_handle.setOffset(.init(.ZERO, p(-5 * row)));
                            if (strict) {
                                handle.scrollToItemStrictWithOffset(index, strategy, offset);
                            } else handle.scrollToItemWithOffset(index, strategy, offset);
                            try t.expectEqual(index, handle.logicalScrollTopIndex());
                            try t.expectEqual(5, try rows.draw(&h, handle));
                            const first = expectedFirst(strategy, strict, offset, target);
                            try t.expectEqual(if (flipped) 14 - first else first, handle.logicalScrollTopIndex());
                            try t.expectEqual(if (flipped) 10 - first else first, rows.first);
                            for (h.window.rendered_frame.scene.quads.items, 0..) |quad, slot| {
                                try t.expectEqual(row * 2 * @as(f32, @floatFromInt(slot)), quad.bounds.origin.y.value);
                            }
                        }
                    }
                }
            }
        }
    }
}
fn expectPosition(handle: u.UniformListScrollHandle, row: usize, y: f32) !void {
    const actual = handle.state.base_handle.logicalScrollTop();
    try t.expectEqual(row, actual.index);
    try t.expectEqual(y, actual.distance.value);
}

test "list: distant targets, flipped base handle and fractional scrolling" {
    var h: Harness = undefined;
    try h.init(199);
    defer h.deinit();
    var rows = Uniform{ .count = 10_000_001, .row = 24 };
    var handle = try u.UniformListScrollHandle.init(t.allocator);
    defer handle.deinit();
    const base = handle.state.base_handle;
    handle.scrollToItem(9_000_001, .top);
    _ = try rows.draw(&h, handle);
    try expectPosition(handle, 9_000_001, 0);
    base.scrollToTopOfItem(9_000_003);
    _ = try rows.draw(&h, handle);
    try expectPosition(handle, 9_000_003, 0);
    rows.flipped = true;
    _ = try rows.draw(&h, handle);
    try expectPosition(handle, 9_000_011, -17);
    rows.flipped = false;
    _ = try rows.draw(&h, handle);
    try expectPosition(handle, 9_000_003, 0);
    handle.scrollToBottom();
    _ = try rows.draw(&h, handle);
    try expectPosition(handle, 9_999_992, -17);
    try t.expectEqual(true, handle.isScrolledToEnd().?);
    try wheel(&h, 1);
    _ = try rows.draw(&h, handle);
    try expectPosition(handle, 9_999_992, -16);
    try t.expectEqual(false, handle.isScrolledToEnd().?);
    try wheel(&h, -2);
    _ = try rows.draw(&h, handle);
    try expectPosition(handle, 9_999_992, -17);

    try h.window.resize(.init(p(100), p(200)), 1);
    base.setOffset(.init(.ZERO, p(-216_000_064)));
    try t.expectEqual(9, try rows.draw(&h, handle));
    try expectPosition(handle, 9_000_002, -16);
    for (h.window.rendered_frame.scene.quads.items, 0..) |quad, index|
        try t.expectEqual(-16 + 24 * @as(f32, @floatFromInt(index)), quad.bounds.origin.y.value);

    try h.window.resize(.init(p(100), p(400)), 4);
    rows.count = 1_000_000;
    rows.row = 32;
    for ([_]usize{ 300_000, 524_288, 600_000, 999_970, 100_000, 300_000 }, [_]f32{ 1, 1, 1, 1, 0.25, 0.25 }) |index, step| {
        base.setOffset(.init(.ZERO, p(-32 * @as(f32, @floatFromInt(index)))));
        _ = try rows.draw(&h, handle);
        try expectPosition(handle, index, 0);
        try wheel(&h, -step);
        _ = try rows.draw(&h, handle);
        try expectPosition(handle, index, -step);
        try t.expectEqual(-step * 4, h.window.rendered_frame.scene.quads.items[0].bounds.origin.y.value);
        for (1..@as(usize, @intFromFloat(64 / step))) |_| try wheel(&h, -step);
        _ = try rows.draw(&h, handle);
        try expectPosition(handle, index + 2, 0);
    }
}

test "list: uniform padding, unrendered row bounds, count and viewport changes" {
    var h: Harness = undefined;
    try h.init(100);
    defer h.deinit();
    var rows = Uniform{ .row = 20 };
    var handle = try u.UniformListScrollHandle.init(t.allocator);
    defer handle.deinit();
    const base = handle.state.base_handle;
    base.setOffset(.init(.ZERO, p(-46)));
    _ = try h.window.draw((try rows.element(handle)).py(p(10)));
    try t.expectEqual(30, base.boundsForItem(1).?.top().value);
    try expectPosition(handle, 1, -16);
    try t.expectEqual(d.LogicalPosition{ .index = 6, .distance = p(4) }, base.logicalScrollBottom());
    base.setOffset(.init(.ZERO, p(-36)));
    try t.expectEqual(d.LogicalPosition{ .index = 5, .distance = p(-6) }, base.logicalScrollBottom());
    try t.expectEqual(1010, base.boundsForItem(50).?.top().value);
    try t.expect(base.boundsForItem(100) == null);

    handle.scrollToBottom();
    for ([_]usize{ 100, 100, 12, 3, 0, 100 }, [_]f32{ 100, 200, 200, 200, 200, 100 }, [_]usize{ 95, 90, 2, 0, 0, 0 }, [_]?bool{ true, true, true, null, null, false }) |count, height, first, at_end| {
        rows.count = count;
        try h.window.resize(.init(p(100), p(height)), 1);
        _ = try rows.draw(&h, handle);
        try t.expectEqual(first, handle.logicalScrollTopIndex());
        try t.expectEqual(at_end, handle.isScrolledToEnd());
    }
}

test "list: implicit scroll persists and explicit horizontal offset follows widest item" {
    var h: Harness = undefined;
    try h.init(50);
    defer h.deinit();
    var rows = Uniform{};
    for (0..2) |i| {
        _ = try h.window.draw((try u.uniformList(W, t.allocator, "implicit", rows.count, &rows)).sizeFull());
        try t.expectEqual(i, rows.first);
        try wheel(&h, -10);
    }
    var handle = try u.UniformListScrollHandle.init(t.allocator);
    defer handle.deinit();
    rows.width = 250;
    handle.state.base_handle.setOffset(.init(p(-30), .ZERO));
    _ = try h.window.draw((try rows.element(handle)).withHorizontalSizingBehavior(.unconstrained).withWidthFromItem(500));
    try t.expectEqual(99, rows.measure_index);
    try t.expectEqual(250, handle.state.last_item_size.?.contents.width.value);
    try t.expectEqual(150, handle.state.base_handle.maxOffset().x.value);
    try t.expectEqual(-30, h.window.rendered_frame.scene.quads.items[0].bounds.origin.x.value);
    rows.width = 80;
    _ = try h.window.draw((try rows.element(handle)).withHorizontalSizingBehavior(.unconstrained));
    try t.expectEqual(0, handle.state.base_handle.offset().x.value);
}

fn atIndex(index: usize, distance: f32) api.ListOffset {
    return .{ .item_ix = index, .offset_in_item = p(distance) };
}
fn expectTop(state: State, index: usize, distance: f32) !void {
    try t.expectEqual(atIndex(index, distance), state.logicalScrollTop());
}
test "list: measured viewport queries remain defined at zero height" {
    var h: Harness = undefined;
    try h.init(50);
    defer h.deinit();
    var state = (try State.init(t.allocator, 20, .top, p(10))).measureAll();
    defer state.deinit();
    try t.expectEqual(null, state.itemIsAboveViewport(0));
    try t.expectEqual(null, state.itemIsBelowViewport(0));
    try t.expectEqual(null, state.isScrolledToEnd());
    var rows = Rows{};
    _ = try rows.draw(&h, state);
    try t.expectEqual(false, state.isScrolledToEnd().?);
    try t.expectEqual(false, state.itemIsAboveViewport(1).?);
    try t.expectEqual(false, state.itemIsBelowViewport(1).?);
    try t.expectEqual(true, state.itemIsBelowViewport(5).?);
    state.scrollTo(atIndex(5, 10));
    try t.expectEqual(true, state.itemIsAboveViewport(4).?);
    try t.expectEqual(false, state.itemIsBelowViewport(4).?);
    try t.expectEqual(true, state.itemIsAboveViewport(5).?);
    try t.expectEqual(false, state.itemIsBelowViewport(5).?);
    try t.expectEqual(null, state.boundsForItem(4));
    try h.window.resize(.init(p(100), .ZERO), 1);
    try t.expectEqual(0, try rows.draw(&h, state));
    try t.expectEqual(true, state.itemIsAboveViewport(4).?);
    try t.expectEqual(true, state.itemIsBelowViewport(6).?);
    state.scrollToEnd();
    try t.expectEqual(true, state.itemIsAboveViewport(19).?);
    try t.expectEqual(false, state.itemIsBelowViewport(19).?);
    try t.expectEqual(null, state.itemIsBelowViewport(20));
}

const Events = struct {
    count: usize = 0,
    last: api.ListScrollEvent = undefined,
    pub fn call(self: *Events, event: *const api.ListScrollEvent, _: *W, _: *App) void {
        self.count += 1;
        self.last = event.*;
    }
};

test "list: wheel ordering, clamped visible range, follow state and events after reset" {
    var h: Harness = undefined;
    try h.init(55);
    defer h.deinit();
    var state = (try State.init(t.allocator, 20, .top, p(0))).measureAll();
    defer state.deinit();
    var rows = Rows{};
    var events = Events{};
    try state.setScrollHandler(&events);
    _ = try rows.draw(&h, state);
    try wheel(&h, -23);
    try wheel(&h, 5);
    try wheel(&h, -4);
    try expectTop(state, 2, 2);
    try t.expectEqual(3, events.count);
    try t.expectEqual(d.RowRange{ .start = 2, .end = 8 }, events.last.visible_range);
    try t.expectEqual(20, events.last.count);
    try t.expect(events.last.is_scrolled);
    try t.expect(!events.last.is_following_tail);
    try wheel(&h, -500);
    try t.expectEqual(d.RowRange{ .start = 14, .end = 20 }, events.last.visible_range);
    state.setFollowMode(.tail);
    _ = try rows.draw(&h, state);
    try wheel(&h, -20);
    try t.expect(events.last.is_following_tail);
    try wheel(&h, 2);
    try t.expect(!events.last.is_following_tail);
    try expectTop(state, 14, 3);
    try state.reset(2);
    try wheel(&h, -50);
    try expectTop(state, 0, 0);
    try t.expectEqual(6, events.count);
    _ = try rows.draw(&h, state);
    try wheel(&h, -10);
    try t.expectEqual(7, events.count);
    try t.expectEqual(d.RowRange{ .start = 0, .end = 2 }, events.last.visible_range);
    try t.expectEqual(null, state.isScrolledToEnd());
}

test "list: child handlers can consume scroll before ancestor bubble" {
    const Child = struct {
        fn stop(_: *const @import("../interactive.zig").ScrollEvent, window: *W, _: *App) void {
            window.pointer.stopPropagation();
        }
        fn row(index: usize, _: *W, _: *App) !d.Div(W) {
            return (try d.div(W, t.allocator)).id(index).wFull().h(p(20)).onScroll(stop);
        }
    };
    var h: Harness = undefined;
    try h.init(100);
    defer h.deinit();
    var state = try State.init(t.allocator, 50, .top, p(100));
    defer state.deinit();
    _ = try h.window.draw((try api.list(W, state, Child.row)).sizeFull());
    try wheel(&h, -25);
    try expectTop(state, 0, 0);
}

test "list: minimal reveal with unknown prefix and no-overdraw repeat requests" {
    const Varied = struct {
        fn row(ix: usize, _: *W, _: *App) !d.Div(W) {
            return (try d.div(W, t.allocator)).wFull().h(p(20 + 10 * @as(f32, @floatFromInt(ix % 5)))).bg(color.red());
        }
    };
    var h: Harness = undefined;
    try h.init(100);
    defer h.deinit();
    var state = try State.init(t.allocator, 100, .top, p(100));
    defer state.deinit();
    _ = try h.window.draw((try api.list(W, state, Varied.row)).sizeFull());
    state.scrollToRevealItem(60);
    _ = try h.window.draw((try api.list(W, state, Varied.row)).sizeFull());
    try t.expect(state.inner.items.summary().has_unknown_height);
    for ([_]usize{ 64, 65 }, [_]f32{ 40, 80 }) |index, y| {
        try t.expect(state.boundsForItem(index) != null);
        state.scrollToRevealItem(index);
        _ = try h.window.draw((try api.list(W, state, Varied.row)).sizeFull());
        const rect = state.boundsForItem(index).?;
        try t.expectEqual(y, rect.top().value);
        try t.expectEqual(100, rect.bottom().value);
    }
    try state.reset(100);
    state.inner.overdraw = p(0);
    var rows = Rows{ .height = 20 };
    _ = try rows.draw(&h, state);
    for ([_]usize{ 60, 65, 66, 99 }) |index| {
        state.scrollToRevealItem(index);
        state.scrollToRevealItem(index);
        _ = try rows.draw(&h, state);
        const rect = state.boundsForItem(index).?;
        try t.expectEqual(if (index == 60) @as(f32, 0) else 80, rect.top().value);
    }
    try state.reset(10);
    try h.window.resize(.init(p(100), p(55)), 1);
    _ = try rows.draw(&h, state);
    state.scrollTo(atIndex(0, 10));
    _ = try rows.draw(&h, state);
    state.scrollToRevealItem(2);
    _ = try rows.draw(&h, state);
    try expectTop(state, 0, 10);
    state.scrollToRevealItem(3);
    _ = try rows.draw(&h, state);
    try expectTop(state, 1, 5);
}

test "list: reveal aligns with padding, insets change invalidate width and bounds" {
    var h: Harness = undefined;
    try h.init(100);
    defer h.deinit();
    for ([_]f32{ 0, 20 }, [_]f32{ 10, 0 }) |bottom, expected| {
        var state = try State.init(t.allocator, 100, .top, p(0));
        defer state.deinit();
        var rows = Rows{ .height = 90 };
        for (0..2) |_| {
            state.scrollTo(atIndex(0, 0));
            _ = try h.window.draw((try api.list(W, state, &rows)).sizeFull().pt(p(20)).pb(p(bottom)));
            for (0..2) |_| {
                state.scrollToRevealItem(60);
                const scene = try h.window.draw((try api.list(W, state, &rows)).sizeFull().pt(p(20)).pb(p(bottom)));
                try t.expectEqual(expected, scene.quads.items[0].bounds.origin.y.value);
            }
        }
    }
    var state = (try State.init(t.allocator, 30, .top, p(0))).measureAll();
    defer state.deinit();
    var rows = Rows{ .height = 20 };
    _ = try rows.draw(&h, state);
    rows.height = 35;
    const scene = try h.window.draw((try api.list(W, state, &rows)).sizeFull().pl(p(8)).pr(p(28)).border(p(2)));
    const rect = state.boundsForItem(20).?;
    try t.expectEqual(10, rect.left().value);
    try t.expectEqual(60, rect.size.width.value);
    try t.expectEqual(35, rect.size.height.value);
    try t.expectEqual(2, scene.quads.items[0].bounds.origin.y.value);
    try t.expectEqual(10, scene.quads.items[0].bounds.origin.x.value);
    try t.expectEqual(60, scene.quads.items[0].bounds.size.width.value);
    rows.height = 12;
    try h.window.resize(.init(p(125), p(100)), 1);
    _ = try rows.draw(&h, state);
    try t.expectEqual(12, state.boundsForItem(20).?.size.height.value);
}

test "list: hints survive width changes, splices and measured bounds until reset" {
    var h: Harness = undefined;
    try h.init(100);
    defer h.deinit();
    var state = try State.init(t.allocator, 100, .top, p(0));
    defer state.deinit();
    var rows = Rows{ .height = 20 };
    _ = try rows.draw(&h, state);
    try t.expectEqual(null, state.isScrolledToEnd());
    _ = try state.withUniformItemHeight(p(15));
    try t.expectEqual(20, state.boundsForItem(0).?.size.height.value);
    try t.expectEqual(1425, state.maxOffsetForScrollbar().y.value);
    try t.expectEqual(false, state.isScrolledToEnd().?);
    try state.splice(.{ .start = 80, .end = 80 }, 10);
    try t.expectEqual(1575, state.maxOffsetForScrollbar().y.value);
    try h.window.resize(.init(p(120), p(100)), 1);
    _ = try rows.draw(&h, state);
    try t.expectEqual(1575, state.maxOffsetForScrollbar().y.value);
    try state.resetWithUniformHeight(100, p(10));
    _ = try rows.draw(&h, state);
    try t.expectEqual(950, state.maxOffsetForScrollbar().y.value);
    try state.reset(100);
    try state.splice(.{ .start = 90, .end = 91 }, 25);
    _ = try rows.draw(&h, state);
    try t.expectEqual(0, state.maxOffsetForScrollbar().y.value);
    try t.expectEqual(null, state.isScrolledToEnd());
}

test "list: inferred sizing preserves proportional anchor through reflow" {
    const Wrapping = struct {
        fn row(_: usize, _: *W, _: *App) !d.Div(W) {
            return (try d.div(W, t.allocator)).flex().flexWrap()
                .child((try d.div(W, t.allocator)).size(p(100)))
                .child((try d.div(W, t.allocator)).size(p(100)));
        }
    };
    var h: Harness = undefined;
    try h.init(200);
    defer h.deinit();
    var state = try State.init(t.allocator, 10, .top, p(100));
    defer state.deinit();
    try h.window.resize(.init(p(200), p(200)), 1);
    _ = try h.window.draw((try api.list(W, state, Wrapping.row)).withSizingBehavior(.infer).sizeFull());
    try t.expectEqual(100, state.boundsForItem(0).?.size.height.value);
    state.scrollTo(atIndex(0, 50));
    try state.remeasure();
    try h.window.resize(.init(p(100), p(200)), 1);
    _ = try h.window.draw((try api.list(W, state, Wrapping.row)).withSizingBehavior(.infer).sizeFull());
    try t.expectEqual(200, state.boundsForItem(0).?.size.height.value);
    try expectTop(state, 0, 100);
}

const Changing = struct {
    index: usize,
    height: f32 = 100,
    ready: bool = true,
    first: usize = std.math.maxInt(usize),
    last: usize = 0,
    pub fn call(self: *Changing, ix: usize, _: *W, _: *App) !d.Div(W) {
        self.first = @min(self.first, ix);
        self.last = @max(self.last, ix);
        const height = if (ix == self.index) self.height else 100;
        return (try d.div(W, t.allocator)).id(ix).wFull().h(p(height)).bg(color.red());
    }
    const Ready = struct {
        data: *Changing,
        pub fn call(self: *@This(), ix: usize, _: *App) bool {
            return self.data.index != ix or self.data.ready;
        }
    };
    fn draw(self: *Changing, h: *Harness, state: State) !void {
        self.first = std.math.maxInt(usize);
        self.last = 0;
        _ = try h.window.draw((try api.list(W, state, self)).sizeFull());
    }
};
test "list: pending fractions survive provisional sizes and navigation supersedes stale anchors" {
    var h: Harness = undefined;
    try h.init(200);
    defer h.deinit();
    const Case = struct { ?f32, ?f32, f32, f32 };
    for ([_]Case{
        .{ 200, null, 200, 100 }, .{ null, 40, 200, 80 }, .{ 200, 50, 200, 50 },
        .{ 0, 40, 20, 20 },       .{ 10, 40, 100, 40 },   .{ 200, 50, 300, 50 },
    }) |case| {
        var state = try State.init(t.allocator, 10, .top, .ZERO);
        defer state.deinit();
        var rows = Changing{ .index = 5 };
        try state.setItemMeasurementReadiness(Changing.Ready{ .data = &rows });
        state.scrollTo(atIndex(5, 50));
        try rows.draw(&h, state);
        rows.ready = false;
        try state.remeasure();
        if (case[0]) |interim| {
            for ([_]f32{ 0, interim, interim }) |height| {
                rows.height = height;
                try rows.draw(&h, state);
                try expectTop(state, 5, 50);
                try t.expect(state.boundsForItem(5) == null);
            }
        }
        if (case[1]) |destination| state.scrollTo(atIndex(5, destination));
        rows.ready = true;
        rows.height = case[2];
        for (0..2) |_| {
            try rows.draw(&h, state);
            try expectTop(state, 5, case[3]);
        }
        try state.remeasureItems(.{ .start = 5, .end = 6 });
        rows.height = 15;
        try rows.draw(&h, state);
        try expectTop(state, 5, 15);
    }
}

test "list: unready leading, trailing and backfilled rows keep the logical anchor" {
    var h: Harness = undefined;
    try h.init(200);
    defer h.deinit();
    for ([_]usize{ 2, 1 }, [_]f32{ 100, 0 }, [_]api.ListOffset{ atIndex(0, 0), atIndex(2, 40) }) |ix, overdraw, anchor| {
        var state = try State.init(t.allocator, 3, .top, p(overdraw));
        defer state.deinit();
        var rows = Changing{ .index = ix, .height = 0, .ready = false };
        try state.setItemMeasurementReadiness(Changing.Ready{ .data = &rows });
        state.setFollowMode(.tail);
        state.scrollTo(anchor);
        try rows.draw(&h, state);
        try t.expectEqual(anchor, state.logicalScrollTop());
        try t.expect(!state.isFollowingTail());
        try t.expectEqual(if (ix == 2) @as(usize, 2) else 1, h.window.rendered_frame.scene.quads.items.len);
        rows.ready = true;
        rows.height = 500;
        try rows.draw(&h, state);
        if (ix == 2) {
            try t.expectEqual(anchor, state.logicalScrollTop());
            try t.expect(!state.isFollowingTail());
            try t.expectEqual(500, state.maxOffsetForScrollbar().y.value);
        } else {
            try expectTop(state, 1, 400);
            try t.expect(state.isFollowingTail());
        }
    }
    for ([_]usize{ 0, 10 }, [_]usize{ 2, 9 }) |anchor, ix| {
        var state = try State.init(t.allocator, 100, .top, p(1000));
        defer state.deinit();
        var rows = Changing{ .index = ix, .height = 0, .ready = false };
        try state.setItemMeasurementReadiness(Changing.Ready{ .data = &rows });
        state.scrollTo(atIndex(anchor, 0));
        try rows.draw(&h, state);
        if (ix == 2) try t.expectEqual(ix, rows.last) else try t.expectEqual(ix, rows.first);
    }
}

test "list: pause, append, re-engage and drag to frozen tail with growing content" {
    var h: Harness = undefined;
    try h.init(200);
    defer h.deinit();
    var state = (try State.init(t.allocator, 20, .top, .ZERO)).measureAll();
    defer state.deinit();
    var rows = Changing{ .index = 19 };
    state.setFollowMode(.tail);
    try rows.draw(&h, state);
    try expectTop(state, 18, 0);
    state.pauseFollowingTail();
    try t.expect(!state.isFollowingTail());
    try rows.draw(&h, state);
    try t.expect(state.isFollowingTail());
    state.pauseFollowingTail();
    rows.height = 200;
    try state.remeasureItems(.{ .start = 19, .end = 20 });
    try rows.draw(&h, state);
    try t.expect(!state.isFollowingTail());
    try expectTop(state, 18, 0);
    state.setFollowMode(.tail);
    try rows.draw(&h, state);
    try expectTop(state, 19, 0);
    rows.height = 300;
    try rows.draw(&h, state);
    try expectTop(state, 19, 100);
    try t.expect(state.isFollowingTail());
    state.scrollbarDragStarted();
    try t.expect(state.isScrollbarDragging());
    const frozen = state.maxOffsetForScrollbar().y.value;
    try t.expectEqual(2000, frozen);
    state.setOffsetFromScrollbar(.init(.ZERO, p(-350)));
    try t.expect(!state.isFollowingTail());
    try expectTop(state, 3, 50);
    rows.height = 400;
    try state.remeasureItems(.{ .start = 19, .end = 20 });
    try rows.draw(&h, state);
    try t.expectEqual(frozen, state.maxOffsetForScrollbar().y.value);
    state.setOffsetFromScrollbar(.init(.ZERO, p(-frozen)));
    try t.expect(state.isFollowingTail());
    try rows.draw(&h, state);
    try expectTop(state, 19, 200);
    state.scrollbarDragEnded();
    try t.expect(!state.isScrollbarDragging());
    try t.expectEqual(2100, state.maxOffsetForScrollbar().y.value);
    try state.splice(.{ .start = 20, .end = 20 }, 1);
    try rows.draw(&h, state);
    try expectTop(state, 19, 300);
    try t.expect(state.isFollowingTail());
    state.scrollBy(p(-1));
    try t.expect(!state.isFollowingTail());
    state.setFollowMode(.normal);
    state.scrollToEnd();
    try rows.draw(&h, state);
    try t.expect(!state.isFollowingTail());
}

test "list: unknown trailing rows cannot re-engage tail, reveal controls following" {
    var h: Harness = undefined;
    try h.init(200);
    defer h.deinit();
    var state = try State.init(t.allocator, 20, .top, p(0));
    defer state.deinit();
    var rows = Rows{ .height = 50 };
    state.setFollowMode(.tail);
    state.pauseFollowingTail();
    state.scrollTo(atIndex(0, 0));
    for (0..2) |_| {
        _ = try rows.draw(&h, state);
        try t.expect(!state.isFollowingTail());
        try expectTop(state, 0, 0);
    }
    state.scrollTo(atIndex(16, 0));
    _ = try rows.draw(&h, state);
    try t.expect(state.isFollowingTail());
    state.scrollToRevealItem(5);
    _ = try rows.draw(&h, state);
    try t.expect(!state.isFollowingTail());
    try expectTop(state, 5, 0);
    state.scrollToRevealItem(19);
    _ = try rows.draw(&h, state);
    try t.expect(state.isFollowingTail());
    try state.reset(50);
    state.scrollToRevealItem(20);
    _ = try rows.draw(&h, state);
    try t.expect(!state.isFollowingTail());
    try expectTop(state, 20, 0);
}

test "list: bottom alignment parks its anchor at end and handles content shorter than viewport" {
    var h: Harness = undefined;
    try h.init(200);
    defer h.deinit();
    var state = (try State.init(t.allocator, 10, .bottom, p(0))).measureAll();
    defer state.deinit();
    var rows = Rows{ .height = 50 };
    _ = try rows.draw(&h, state);
    try expectTop(state, 10, 0);
    try t.expectEqual(-300, state.scrollPxOffsetForScrollbar().y.value);
    state.setOffsetFromScrollbar(.init(.ZERO, p(-100)));
    try expectTop(state, 2, 0);
    _ = try rows.draw(&h, state);
    try wheel(&h, -400);
    try expectTop(state, 10, 0);
    try state.reset(2);
    _ = try rows.draw(&h, state);
    try t.expectEqual(100, h.window.rendered_frame.scene.quads.items[0].bounds.origin.y.value);
    try t.expectEqual(0, state.scrollPxOffsetForScrollbar().y.value);
}

test "list: focused offscreen rows are painted and survive tree rebuilds" {
    const Focus = @import("../focus.zig").FocusHandle;
    const Row = struct {
        focus: *Focus,
        drawn: usize = 0,
        pub fn call(self: *@This(), index: usize, _: *W, _: *App) !d.Div(W) {
            var item = (try d.div(W, t.allocator)).id(index).wFull().h(p(20));
            if (index == 73) {
                self.drawn += 1;
                item = item.trackFocus(self.focus);
            }
            return item;
        }
    };
    var h: Harness = undefined;
    try h.init(100);
    defer h.deinit();
    var state = try State.init(t.allocator, 500, .top, .ZERO);
    defer state.deinit();
    var focus = try h.app.focusHandle();
    defer focus.deinit();
    try h.window.focus(&focus, &h.app);
    try state.spliceFocusable(.{ .start = 73, .end = 74 }, &.{focus});
    var row = Row{ .focus = &focus };
    for (0..3) |i| {
        try state.remeasure();
        if (i == 2) state.scrollTo(atIndex(73, 0));
        _ = try h.window.draw((try api.list(W, state, &row)).sizeFull());
        try t.expectEqual(i + 1, row.drawn);
        try t.expect(h.window.rendered_frame.dispatch_tree.focusableNodeId(focus.id) != null);
    }
    state.scrollTo(atIndex(0, 0));
    try state.splice(.{ .start = 73, .end = 74 }, 1);
    _ = try h.window.draw((try api.list(W, state, &row)).sizeFull());
    try t.expectEqual(3, row.drawn);
}

const AutoRows = struct {
    target: usize,
    shift: f32,
    height: f32,
    count: usize = 0,
    direction: enum { above, below } = .above,
    pub fn call(self: *AutoRows, index: usize, _: *W, _: *App) !d.Div(W) {
        const item = (try d.div(W, t.allocator)).id(index).role(.list_item).wFull().h(p(self.height)).bg(color.red());
        if (index != self.target) return item;
        return item.child((try d.div(W, t.allocator)).sizeFull()).onChildrenPrepainted(Request{ .owner = self });
    }
    const Request = struct {
        owner: *AutoRows,
        pub fn call(self: *@This(), children: []const g.Bounds(g.Pixels), window: *W, _: *App) void {
            const data = self.owner;
            data.count += 1;
            var rect = children[0];
            if (data.direction == .above) {
                rect.origin.y.value += data.shift;
                rect.size.height = p(5);
            } else rect.size.height.value += data.shift;
            window.requestAutoscroll(rect);
        }
    };
};

test "list: transactional child autoscroll uses fresh heights, retries once and pauses follow" {
    var h: Harness = undefined;
    try h.init(200);
    defer h.deinit();
    var state = try State.init(t.allocator, 10, .top, .ZERO);
    defer state.deinit();
    state.scrollTo(atIndex(2, 50));
    var rows = Rows{ .height = 100 };
    _ = try rows.draw(&h, state);
    try state.remeasure();
    var request = AutoRows{ .target = 2, .shift = 40, .height = 200 };
    _ = try h.window.draw((try api.list(W, state, &request)).sizeFull());
    try expectTop(state, 2, 40);
    try t.expectEqual(2, request.count);
    try t.expectEqual(null, h.window.takeAutoscroll());
    try state.reset(20);
    state.setFollowMode(.tail);
    request = .{ .target = 16, .shift = -30, .height = 50 };
    _ = try h.window.draw((try api.list(W, state, &request)).sizeFull().px(p(5)));
    try expectTop(state, 15, 20);
    try t.expect(!state.isFollowingTail());
    try t.expectEqual(2, request.count);
    try t.expectEqual(-20, h.window.rendered_frame.scene.quads.items[0].bounds.origin.y.value);
    try state.reset(20);
    request = .{ .target = 3, .shift = 30, .height = 50, .direction = .below };
    _ = try h.window.draw((try api.list(W, state, &request)).sizeFull());
    try expectTop(state, 0, 30);
    try t.expectEqual(2, request.count);
    try t.expectEqual(0, h.window.transaction_depth);
}

test "list: rollback removes accessibility nodes from discarded prepaint" {
    var h: Harness = undefined;
    try h.init(60);
    defer h.deinit();
    var callbacks = h.window.a11y.callbacks(null).?;
    defer callbacks.deinit();
    var initial = try callbacks.activation();
    initial.deinit();
    var state = try State.init(t.allocator, 5, .top, p(20));
    defer state.deinit();
    state.scrollTo(atIndex(2, 0));
    var request = AutoRows{ .target = 2, .shift = -30, .height = 20 };
    const root = (try d.div(W, t.allocator)).id("container").role(.list).sizeFull();
    _ = try h.window.draw(root.child((try api.list(W, state, &request)).sizeFull()));
    try expectTop(state, 0, 10);
    const update = h.window.tree_update.?;
    var items: usize = 0;
    var lists: usize = 0;
    for (update.nodes, 0..) |entry, index| {
        try t.expectEqual(index, update.indexOf(entry.id).?);
        switch (entry.node.role) {
            .list => lists += 1,
            .list_item => items += 1,
            else => {},
        }
    }
    try t.expectEqual(4, items);
    try t.expectEqual(1, lists);
    try t.expectEqual(2, request.count);
}

test "list: uniform render containers, decoration entity and sample-based sizing" {
    const Decoration = struct {
        calls: usize = 0,
        pub fn compute(self: *@This(), range: d.RowRange, bounds: g.Bounds(g.Pixels), delta: g.Point(g.Pixels), height: g.Pixels, count: usize, _: *W, _: *App) !d.Div(W) {
            try t.expectEqual(3, count);
            try t.expectEqual(d.RowRange{ .start = 0, .end = 3 }, range);
            try t.expectEqual(0, delta.y.value);
            // An auto-sized window root fills its viewport. A nested list
            // infers its own height from the sample and row count.
            try t.expectEqual(@as(f32, if (self.calls == 0) 60 else 30), bounds.size.height.value);
            try t.expectEqual(10, height.value);
            self.calls += 1;
            return (try d.div(W, t.allocator)).h(p(1)).wFull().bg(color.blue());
        }
    };
    const Containers = struct {
        fn array(_: d.RowRange, _: *W, _: *App) ![1]d.Div(W) {
            return .{(try d.div(W, t.allocator)).h(p(10)).w(p(10)).bg(color.red())};
        }
        fn owned(range: d.RowRange, _: *W, _: *App) !std.ArrayList(d.Div(W)) {
            var values: std.ArrayList(d.Div(W)) = .empty;
            errdefer {
                for (values.items) |*value| value.deinit();
                values.deinit(t.allocator);
            }
            try values.ensureTotalCapacity(t.allocator, range.end - range.start);
            for (range.start..range.end) |_| values.appendAssumeCapacity((try d.div(W, t.allocator)).h(p(10)).wFull().bg(color.red()));
            return values;
        }
        fn slice(range: d.RowRange, window: *W, app: *App) ![]d.Div(W) {
            var values = try owned(range, window, app);
            return values.toOwnedSlice(t.allocator);
        }
    };
    var h: Harness = undefined;
    try h.init(60);
    defer h.deinit();
    var entity = try h.app.create(Decoration{});
    defer entity.deinit();
    const element = (try u.uniformList(W, t.allocator, "entries", 3, Containers.owned))
        .withDecoration(&entity).withSizingBehavior(.infer).wFull();
    const scene = try h.window.draw(element);
    try t.expectEqual(4, scene.quads.items.len);
    try t.expectEqual(1, scene.quads.items[3].bounds.size.height.value);
    try t.expectEqual(1, entity.read(&h.app).calls);
    const nested = (try u.uniformList(W, t.allocator, "entries", 3, Containers.owned))
        .withDecoration(&entity).withSizingBehavior(.infer).wFull();
    _ = try h.window.draw((try d.div(W, t.allocator)).sizeFull().child(nested));
    try t.expectEqual(2, entity.read(&h.app).calls);
    _ = try h.window.draw((try u.uniformList(W, t.allocator, "entries", 3, Containers.slice)).sizeFull());
    try t.expectEqual(3, h.window.rendered_frame.scene.quads.items.len);
    _ = try h.window.draw((try u.uniformList(W, t.allocator, "entries", 3, Containers.array)).sizeFull());
    try t.expectEqual(1, h.window.rendered_frame.scene.quads.items.len);
}

test "list: failed row measurement and range rendering unwind then recover next frame" {
    const Broken = struct {
        pub fn row(index: usize, _: *W, _: *App) !d.Div(W) {
            if (index == 2) return error.BrokenRow;
            return (try d.div(W, t.allocator)).wFull().h(p(10));
        }
        pub fn range(rows: d.RowRange, _: *W, _: *App, output: *u.UniformListItems(W)) !void {
            try output.append((try d.div(W, t.allocator)).wFull().h(p(10)));
            if (rows.end - rows.start > 1) return error.BrokenRange;
        }
    };
    var h: Harness = undefined;
    try h.init(50);
    defer h.deinit();
    var state = (try State.init(t.allocator, 8, .top, p(0))).measureAll();
    defer state.deinit();
    try t.expectError(error.BrokenRow, h.window.draw((try api.list(W, state, Broken.row)).sizeFull()));
    try t.expectEqual(0, h.window.transaction_depth);
    try t.expect(!state.inner.measuring_rows);
    try t.expectEqual(null, state.boundsForItem(0));
    var rows = Rows{};
    try t.expectEqual(5, try rows.draw(&h, state));
    var handle = try u.UniformListScrollHandle.init(t.allocator);
    defer handle.deinit();
    handle.scrollToItem(34, .top);
    try t.expectError(error.BrokenRange, h.window.draw((try u.uniformList(W, t.allocator, "entries", 100, Broken.range)).trackScroll(handle).sizeFull()));
    try t.expectEqual(34, handle.logicalScrollTopIndex());
    var uniform = Uniform{};
    try t.expectEqual(5, try uniform.draw(&h, handle));
    try t.expectEqual(34, uniform.first);
}

fn failingEdits(a: std.mem.Allocator) !void {
    var state = try State.init(a, 64, .top, p(10));
    defer state.deinit();
    state.scrollTo(atIndex(35, 3));
    errdefer {
        if (state.itemCount() == 64) t.expectEqual(atIndex(35, 3), state.logicalScrollTop()) catch unreachable;
    }
    _ = try state.withUniformItemHeight(p(10));
    try state.remeasureItems(.{ .start = 30, .end = 40 });
    try state.splice(.{ .start = 5, .end = 15 }, 5);
    try state.resetWithUniformHeight(2, p(40));
    var handle = try u.UniformListScrollHandle.init(a);
    defer handle.deinit();
    var rows = Uniform{};
    var list = (try u.uniformList(W, a, "entries", 25, &rows)).trackScroll(handle);
    defer list.deinit();
    try list.check();
}
test "list: allocation failures during persistent tree edits and handle construction" {
    try t.checkAllAllocationFailures(t.allocator, failingEdits, .{});
}

test "list: shared estimated runs bound memory and renderer calls across million-row jumps" {
    const storage = try t.allocator.alloc(u8, 1024 * 1024);
    defer t.allocator.free(storage);
    var fixed = std.heap.FixedBufferAllocator.init(storage);
    var h: Harness = undefined;
    try h.init(50);
    defer h.deinit();
    var state = try State.init(fixed.allocator(), 1_000_000, .top, p(10));
    defer state.deinit();
    _ = try state.withUniformItemHeight(p(10));
    state.scrollTo(atIndex(750_000, 0));
    var rows = Rows{};
    try t.expectEqual(5, try rows.draw(&h, state));
    try t.expectEqual(7, rows.calls);
    try t.expectEqual(9_999_950, state.maxOffsetForScrollbar().y.value);
    try state.splice(.{ .start = 20, .end = 20 }, 1_000_000);
    try expectTop(state, 1_750_000, 0);
    try h.window.resize(.init(p(125), p(50)), 1);
    try t.expectEqual(5, try rows.draw(&h, state));
    try t.expectEqual(7, rows.calls);
    state.scrollToEnd();
    _ = try rows.draw(&h, state);
    try expectTop(state, 1_999_995, 0);
}
