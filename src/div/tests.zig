//! Test the Div protocol across real Zafi layouts, dispatch records,
//! pointer input, focus handles, shared state and short-lived draw arenas.
const std = @import("std");
const t = std.testing;
const d = @import("../div.zig");
const e = @import("../element.zig");
const layout = @import("../layout.zig");
const g = @import("../geometry.zig");
const styles = @import("../style.zig");
const input = @import("../interactive.zig");
const p = @import("../window_pointer.zig");
const keys = @import("../window_keyboard.zig");
const dispatch = @import("../key_dispatch.zig");
const focus_types = @import("../focus.zig");
const entity = @import("../entity.zig");
const App = @import("../app.zig").App;
const a = @import("../a11y.zig");
const css = @import("../styled.zig").styled;
const Point = g.Point(g.Pixels);
const Size = g.Size(g.Pixels);
const Bounds = g.Bounds(g.Pixels);
const Mask = styles.ContentMask(g.Pixels);
const px = g.px;
const allocator = t.allocator;
const E = e.Elements(Window);
const Div = d.Div(Window);
const viewport = Size.init(px(300), px(300));

fn div() !Div {
    return .initAt(allocator, @src());
}

const Window = struct {
    pub const LayoutId = layout.LayoutId;
    pub const AvailableSpace = layout.AvailableSpace;
    pub const A11y = a;
    pub const ImageCache = usize;
    pointer: p.WindowPointer,
    keyboard: keys.WindowKeyboard,
    focus_state: focus_types.WindowFocus,
    tree: dispatch.DispatchTree,
    interactions: d.InteractionContext(Window) = .init(allocator),
    element_id_stack: e.ElementIdStack = .init(allocator),
    element_states: e.ElementStates = .init(allocator),
    a11y: a.A11y,
    engine: layout.LayoutEngine(void) = .init(allocator),
    arena: e.ElementArena,
    cx: *App,
    time: u64 = 1,
    layout_stack: [32]LayoutId = undefined,
    depth: usize = 0,
    offsets: [32]Point = @splat(.{}),
    offset_depth: usize = 0,
    masks: [32]Mask = undefined,
    mask_depth: usize = 0,
    text_depth: usize = 0,
    opacity_depth: usize = 0,
    cache_depth: usize = 0,
    caches: usize = 0,
    paint_count: usize = 0,
    paints: [32]styles.Style = undefined,
    callbacks: usize = 0,
    hover: bool = false,
    clicks: usize = 0,
    aux: usize = 0,
    drops: usize = 0,
    row_bounds: [3]Bounds = undefined,
    trace: [64]u8 = undefined,
    len: usize = 0,

    // A deterministic glyph adapter for the optional debug label.
    const DebugLine = struct {
        pub fn deinit(_: *@This()) void {}
        pub fn width(_: *const @This()) g.Pixels {
            return px(24);
        }
        pub fn paintBackground(_: *const @This(), _: Point, _: g.Pixels, _: @import("../font.zig").TextAlign, _: ?g.Pixels, _: *Window) !void {}
        pub fn paint(_: *const @This(), _: Point, _: g.Pixels, _: @import("../font.zig").TextAlign, _: ?g.Pixels, w: *Window) !void {
            w.push('T');
        }
    };
    pub fn textStyle(_: *Window) styles.TextStyle {
        return .{};
    }
    pub fn textSystem(self: *Window) *Window {
        return self;
    }
    pub fn glyphPaintState(_: *Window) void {}
    pub fn shapeLine(_: *Window, label: []const u8, _: g.Pixels, _: []const @import("../font.zig").TextRun, _: ?g.Pixels) !DebugLine {
        if (label.len == 0) return error.EmptyLabel;
        return .{};
    }
    pub fn paintQuad(self: *Window, _: @import("../window/paint.zig").PaintQuad) !void {
        self.push('Q');
    }
    pub fn onNextFrame(self: *Window, callback: anytype) !void {
        var task = callback;
        defer task.deinit();
        task.call(self, self.cx);
    }

    fn now(raw: ?*anyopaque) u64 {
        const self: *Window = @ptrCast(@alignCast(raw.?));
        return self.time;
    }
    fn init(self: *Window, cx: *App) !void {
        self.* = .{ .cx = cx, .pointer = .init(allocator, viewport, .{ .context = self, .now_ns = now, .initial_position = .init(px(1), px(1)) }), .keyboard = undefined, .tree = .init(allocator, &cx.keymap, &cx.actions), .focus_state = try .init(allocator, &cx.focus_registry, .{}), .a11y = try .init(allocator, t.io, .{}), .arena = try .init(allocator, 65536) };
        self.keyboard = try .init(allocator, &self.tree, &self.focus_state, .{ .context = self, .os = .mac, .now_ns = now });
        self.pointer.keyboard = &self.keyboard;
    }
    fn deinit(self: *Window) void {
        self.pointer.deinit();
        self.keyboard.deinit();
        self.focus_state.deinit();
        self.tree.deinit();
        self.interactions.deinit();
        self.element_states.deinit();
        self.element_id_stack.deinit();
        self.a11y.deinit();
        self.engine.deinit();
        self.arena.deinit();
    }

    fn begin(self: *Window) !e.ElementArenaScope {
        self.paint_count = 0;
        self.tree.deinit();
        self.tree = .init(allocator, &self.cx.keymap, &self.cx.actions);
        self.pointer.beginFrame();
        self.engine.clear();
        try self.element_states.beginFrame();
        return .enter(&self.arena);
    }
    fn render(self: *Window, value: anytype) !void {
        var root = try E.intoAnyElement(value);
        defer root.deinit();
        defer self.element_states.endFrame() catch unreachable;
        _ = try root.layoutAsRoot(AvailableSpace.fromSize(viewport), self, self.cx);
        var focused = try root.prepaint(self, self.cx);
        defer if (focused) |*handle| handle.deinit();
        self.pointer.prepaintOverlay();
        try self.pointer.finishPrepaint();
        try root.paint(self, self.cx);
        self.pointer.paintOverlay();
        try self.tree.publish(@fromBackingInt(0));
        try self.pointer.finishFrame();
        try self.interactions.checkCallbacks();
        try t.expectEqual(0, self.mask_depth + self.offset_depth + self.text_depth + self.opacity_depth + self.cache_depth + self.depth);
    }
    fn push(self: *Window, char: u8) void {
        self.trace[self.len] = char;
        self.len += 1;
    }
    fn send(self: *Window, event: input.PlatformInput) !void {
        _ = try self.pointer.dispatchEvent(&event);
        try self.interactions.checkCallbacks();
    }

    pub fn requestLayout(self: *Window, s: styles.Style, children: []const LayoutId, _: *App) !LayoutId {
        return self.engine.requestLayout(self.element_id_stack.hash().value, .fromStyle(&s), px(16), 1, children);
    }
    pub fn computeLayout(self: *Window, id: LayoutId, space: layout.Constraints, _: *App) !void {
        try self.engine.computeLayout(id, space, 1, {});
    }
    pub fn layoutBounds(self: *Window, id: LayoutId) !Bounds {
        return (try self.engine.layoutBounds(id, 1)).add(self.elementOffset());
    }
    pub fn elementPadding(self: *Window) !g.Edges(g.Pixels) {
        return self.engine.snappedPadding(self.layout_stack[self.depth - 1], 1);
    }
    pub fn pushDispatchNode(self: *Window, id: LayoutId) !dispatch.DispatchNodeId {
        const node = try self.tree.pushNode();
        self.layout_stack[self.depth] = id;
        self.depth += 1;
        return node;
    }
    pub fn popDispatchNode(self: *Window) void {
        self.depth -= 1;
        self.tree.popNode();
    }
    pub fn setActiveDispatchNode(self: *Window, id: dispatch.DispatchNodeId) !void {
        try self.tree.setActiveNode(id);
    }
    pub fn pushTextStyle(self: *Window, _: ?*const styles.TextStyleRefinement) void {
        self.text_depth += 1;
    }
    pub fn popTextStyle(self: *Window) void {
        self.text_depth -= 1;
    }
    pub fn pushContentMask(self: *Window, mask: ?Mask) void {
        self.masks[self.mask_depth] = self.pointer.content_mask;
        self.mask_depth += 1;
        if (mask) |clip| self.pointer.content_mask = self.pointer.content_mask.intersect(clip);
    }
    pub fn popContentMask(self: *Window) void {
        self.mask_depth -= 1;
        self.pointer.content_mask = self.masks[self.mask_depth];
    }
    pub fn pushAbsoluteElementOffset(self: *Window, offset: Point) void {
        self.offsets[self.offset_depth + 1] = offset;
        self.offset_depth += 1;
    }
    pub const popAbsoluteElementOffset = popElementOffset;
    pub fn pushElementOffset(self: *Window, offset: Point) void {
        self.offsets[self.offset_depth + 1] = self.elementOffset().add(offset);
        self.offset_depth += 1;
    }
    pub fn popElementOffset(self: *Window) void {
        self.offset_depth -= 1;
    }
    pub fn elementOffset(self: *Window) Point {
        return self.offsets[self.offset_depth];
    }
    pub fn pixelSnapPoint(_: *Window, point: Point) Point {
        return point.map(g.Pixels.round);
    }
    pub fn pushElementOpacity(self: *Window, _: ?f32) void {
        self.opacity_depth += 1;
    }
    pub fn popElementOpacity(self: *Window) void {
        self.opacity_depth -= 1;
    }
    pub fn remSize(_: *Window) g.Pixels {
        return px(16);
    }
    pub fn lineHeight(_: *Window) g.Pixels {
        return px(20);
    }
    pub fn scaleFactor(_: *Window) f32 {
        return 1;
    }
    pub fn currentView(_: *Window) entity.EntityId {
        return .fromU64(1);
    }
    pub fn focusHandle(_: *Window, cx: *App) !focus_types.FocusHandle {
        return cx.focusHandle();
    }
    pub fn setFocusHandle(self: *Window, handle: *const focus_types.FocusHandle, _: *App) !void {
        try self.tree.setFocusId(handle.id);
    }
    pub fn focus(self: *Window, handle: *const focus_types.FocusHandle, _: *App) void {
        self.focus_state.focus(handle.*);
    }
    pub fn focusedId(self: *Window) ?focus_types.FocusId {
        return self.focus_state.current;
    }
    pub fn pushElementTabGroup(_: *Window, _: ?isize, _: ?*const focus_types.FocusHandle) void {}
    pub fn popElementTabGroup(_: *Window) void {}
    pub fn paintStyle(self: *Window, _: Bounds, resolved: *const styles.Style, _: *App) void {
        self.paints[self.paint_count] = resolved.*;
        self.paint_count += 1;
    }
    pub fn finishStyle(_: *Window, _: Bounds, _: *const styles.Style, _: *App) void {}
    pub fn pushImageCache(self: *Window, cache: ImageCache) void {
        self.cache_depth += 1;
        self.caches += cache;
    }
    pub fn popImageCache(self: *Window) void {
        self.cache_depth -= 1;
    }
};

fn report(bounds: []const Bounds, w: *Window, _: *App) void {
    @memcpy(&w.row_bounds, bounds);
    w.callbacks += 1;
}

test "div children prepainted in tracked and untracked scroll containers" {
    var cx = try App.init(allocator, t.io);
    defer cx.deinit();
    var w: Window = undefined;
    try w.init(&cx);
    defer w.deinit();
    var handle = try d.ScrollHandle.init(allocator);
    defer handle.deinit();
    for ([_]bool{ false, true }) |tracked| {
        var scope = try w.begin();
        defer scope.deinit();
        var container = (try div()).onChildrenPrepainted(report).id("container").w(px(100)).h(px(30)).overflowYScroll();
        if (tracked) container = container.trackScroll(handle);
        for (0..3) |_| container = container.child((try div()).w(px(10)).h(px(20)));
        try w.render(container);
        for (w.row_bounds, 0..) |rect, index| {
            try t.expectEqual(Point.init(px(0), px(@floatFromInt(index * 20))), rect.origin);
            try t.expectEqual(Size.init(px(10), px(20)), rect.size);
        }
        if (tracked) {
            try t.expectEqual(w.row_bounds[2], handle.boundsForItem(2).?);
            try t.expectEqual(px(30), handle.maxOffset().y);
        }
    }
    try t.expectEqual(2, w.callbacks);
}

const Mark = struct {
    c: u8,
    pub fn call(self: *@This(), _: []const Bounds, w: *Window, _: *App) void {
        w.push(self.c);
    }
};
fn order(_: *Window, _: *App) []const usize {
    return &.{ 2, 0, 1 };
}
fn badOrder(_: *Window, _: *App) []const usize {
    return &.{ 2, 1, 1 };
}
fn provide(_: *Window, _: *App) usize {
    return 1;
}

test "div frame callbacks survive replacement during invocation and drop exactly once on abandonment" {
    const Probe = struct {
        container: *Div,
        drops: *usize,

        pub fn call(self: *@This(), _: []const Bounds, _: *Window, _: *App) !void {
            self.container.* = self.container.onChildrenPrepainted(self.*);
            try self.container.check();
            try t.expectEqual(0, self.drops.*);
        }
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    const Permutation = struct {
        indices: [2]usize = .{ 1, 0 },
        drops: *usize,
        pub fn call(self: *@This(), _: *Window, _: *App) []const usize {
            return &self.indices;
        }
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    var app = try App.init(allocator, t.io);
    defer app.deinit();
    var w: Window = undefined;
    try w.init(&app);
    defer w.deinit();
    var drops: usize = 0;
    {
        var scope = e.ElementArenaScope.enter(&w.arena);
        defer scope.deinit();
        // Both callbacks and the in-call replacement must fit entirely in
        // the owning arena, even with an unavailable fallback allocator.
        var denied = t.FailingAllocator.init(allocator, .{ .fail_index = 0 });
        var row = try d.div(Window, denied.allocator());
        defer row.deinit();
        row = row.onChildrenPrepainted(Probe{ .container = &row, .drops = &drops })
            .withDynamicPrepaintOrder(Permutation{ .drops = &drops });
        try row.check();
        const indices = try row.items.prepaint_order.?.call(.{ &w, &app });
        try row.items.prepaint_listener.?.call(.{ &.{}, &w, &app });
        try t.expectEqualSlices(usize, &.{ 1, 0 }, indices);
        try t.expectEqual(1, drops);
    }
    try t.expectEqual(3, drops);
}

test "prebuilt and outer div callbacks registered during a nested draw use the owner's allocator" {
    const Watch = struct {
        drops: *usize,
        pub fn call(_: *@This(), _: []const Bounds, _: *Window, _: *App) void {}
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    var drops: usize = 0;
    var first = try e.ElementArena.init(allocator, 65536);
    defer first.deinit();
    var second = try e.ElementArena.init(allocator, 65536);
    defer second.deinit();
    var denied = t.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var heap = try div();
    defer heap.deinit();
    var outer = e.ElementArenaScope.enter(&first);
    defer outer.deinit();
    var framed = try div();
    defer framed.deinit();
    {
        var nested = e.ElementArenaScope.enter(&second);
        defer nested.deinit();
        for ([_]*Div{ &heap, &framed }) |container| {
            container.allocator = denied.allocator();
            container.* = container.onChildrenPrepainted(Watch{ .drops = &drops });
            try t.expectError(error.OutOfMemory, container.check());
            try t.expectEqual(null, container.items.prepaint_listener);
        }
    }
    try t.expectEqual(2, drops);
}

test "div prepaint captures are consumed exactly once when frame storage grows or fails" {
    const Large = struct {
        drops: *usize,
        bytes: [5000]u8 = undefined,

        pub fn call(_: *@This(), _: []const Bounds, _: *Window, _: *App) void {}
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }

        fn exercise(gpa: std.mem.Allocator) !void {
            var count: usize = 0;
            var drops: usize = 0;
            defer std.debug.assert(count == drops);
            var arena = try e.ElementArena.init(gpa, 8192);
            defer arena.deinit();
            var scope = e.ElementArenaScope.enter(&arena);
            defer scope.deinit();
            var row = try d.div(Window, gpa);
            defer row.deinit();
            for (0..2) |_| {
                count += 1;
                row = row.onChildrenPrepainted(@This(){ .drops = &drops });
                try row.check();
            }
            try t.expectEqual(1, drops);
        }
    };
    try t.checkAllAllocationFailures(allocator, Large.exercise, .{});
}

test "nested prepaint reports keep their own geometry while the parent changes visit order" {
    var app = try App.init(allocator, t.io);
    defer app.deinit();
    var w: Window = undefined;
    try w.init(&app);
    defer w.deinit();
    var scope = try w.begin();
    defer scope.deinit();
    const Observe = struct {
        fn reverse(_: *Window, _: *App) []const usize {
            return &.{ 1, 0 };
        }
        fn inner(bounds: []const Bounds, win: *Window, _: *App) !void {
            try t.expectEqual(1, bounds.len);
            try t.expectEqual(px(7), bounds[0].size.height);
            win.push('i');
        }
        fn outer(bounds: []const Bounds, win: *Window, _: *App) !void {
            try t.expectEqual(2, bounds.len);
            try t.expectEqual(px(12), bounds[0].size.height);
            try t.expectEqual(px(31), bounds[1].size.height);
            try t.expectEqual(px(12), bounds[1].origin.y);
            win.push('o');
        }
    };
    const inner = (try div()).h(px(31)).onChildrenPrepainted(Observe.inner).child((try div()).h(px(7)));
    const first = (try div()).h(px(12)).onChildrenPrepainted(Mark{ .c = 'a' });
    try w.render((try div()).onChildrenPrepainted(Observe.outer).withDynamicPrepaintOrder(Observe.reverse).child(first).child(inner));
    try t.expectEqualStrings("iao", w.trace[0..w.len]);
}

test "div dynamic order affects prepaint only, reports layout order and restores context on failure" {
    var cx = try App.init(allocator, t.io);
    defer cx.deinit();
    var w: Window = undefined;
    try w.init(&cx);
    defer w.deinit();
    inline for ([_]bool{ false, true }) |invalid| {
        var scope = try w.begin();
        defer scope.deinit();
        var container = (try div()).imageCache(provide).onChildrenPrepainted(report).withDynamicPrepaintOrder(if (invalid) badOrder else order);
        for ("abc", 1..) |c, n| container = container.child((try div()).h(px(@floatFromInt(n))).opacity(@as(f32, @floatFromInt(n)) / 4).onChildrenPrepainted(Mark{ .c = c }));
        if (invalid) {
            try t.expectError(error.InvalidPrepaintOrder, w.render(container));
            try t.expectEqual(0, w.mask_depth + w.offset_depth + w.text_depth + w.opacity_depth + w.cache_depth + w.depth);
        } else {
            try w.render(container);
            try t.expectEqualStrings("cab", w.trace[0..w.len]);
            try t.expectEqual(3, w.caches);
            for (w.row_bounds, 1..) |rect, n| {
                try t.expectEqual(px(@floatFromInt(n)), rect.size.height);
                try t.expectEqual(@as(f32, @floatFromInt(n)) / 4, w.paints[n].opacity.?);
            }
        }
    }
}

const inside = Point.init(px(10), px(10));
const outside = Point.init(px(200), px(200));
fn clicked(event: *const input.ClickEvent, w: *Window, _: *App) void {
    w.clicks += 1;
    w.push(if (event.isKeyboard()) 'K' else 'L');
}
fn auxiliary(_: *const input.ClickEvent, w: *Window, _: *App) void {
    w.aux += 1;
}
fn hoverChanged(over: bool, w: *Window, _: *App) void {
    w.hover = over;
}
fn capture(_: *const input.MouseDownEvent, w: *Window, _: *App) void {
    w.push('C');
}
fn bubble(_: *const input.MouseDownEvent, w: *Window, _: *App) void {
    w.push('B');
}
fn away(_: *const input.MouseDownEvent, w: *Window, _: *App) void {
    w.push('O');
}
fn whenOver(style: styles.StyleRefinement) styles.StyleRefinement {
    return css(style).opacity(0.75).finish();
}
fn button() !Div {
    return (try div()).w(px(40)).h(px(40)).id("button").hover(whenOver).active(styles.StyleRefinement{ .opacity = 0.5 })
        .captureAnyMouseDown(capture).onMouseDown(.left, bubble).onMouseDownOut(away).onClick(clicked).onAuxClick(auxiliary).onHover(hoverChanged);
}
test "div active click state survives redraw, mouse filters exclude prompts and handlers outlive their arena" {
    var cx = try App.init(allocator, t.io);
    defer cx.deinit();
    var w: Window = undefined;
    try w.init(&cx);
    defer w.deinit();
    {
        var scope = try w.begin();
        defer scope.deinit();
        try w.render(try button());
    }
    try cx.flush();
    try w.pointer.dispatchMouseMove(inside);
    try t.expect(w.hover);
    try w.send(.{ .mouse_down = .{ .position = inside } });
    try t.expectEqualStrings("CB", w.trace[0..w.len]);
    {
        var scope = try w.begin();
        defer scope.deinit();
        try w.render(try button());
        try t.expectEqual(0.5, w.paints[0].opacity.?);
    }
    try w.send(.{ .mouse_up = .{ .position = inside } });
    try t.expectEqualStrings("CBL", w.trace[0..w.len]);
    try w.send(.{ .mouse_down = .{ .button = .right, .position = inside } });
    try w.send(.{ .mouse_up = .{ .button = .right, .position = inside } });
    try t.expectEqual(1, w.aux);
    try t.expectEqual(1, w.clicks);
    try w.pointer.dispatchMouseMove(outside);
    try t.expect(!w.hover);
    w.len = 0;
    w.pointer.prompt_active = true;
    try w.send(.{ .mouse_down = .{ .position = outside } });
    try t.expectEqual(0, w.len);
    w.pointer.prompt_active = false;
    try w.send(.{ .mouse_down = .{ .position = outside } });
    try t.expectEqualStrings("O", w.trace[0..w.len]);
}

test "div mouse down outside uses layout bounds and mouse up outside respects clipping" {
    var cx = try App.init(allocator, t.io);
    defer cx.deinit();
    var w: Window = undefined;
    try w.init(&cx);
    defer w.deinit();
    {
        var scope = try w.begin();
        defer scope.deinit();
        const child = (try div()).w(px(100)).h(px(40)).onMouseDown(.left, bubble).onMouseDownOut(away)
            .onMouseUp(.left, mark(input.MouseUpEvent, 'U')).onMouseUpOut(.left, mark(input.MouseUpEvent, 'X'));
        try w.render((try div()).w(px(50)).h(px(40)).overflowHidden().child(child));
    }
    for ([_]f32{ 25, 75, 125 }) |x| {
        const pos = Point.init(px(x), px(10));
        try w.send(.{ .mouse_down = .{ .position = pos } });
        try w.send(.{ .mouse_up = .{ .position = pos } });
    }
    try t.expectEqualStrings("BUXOX", w.trace[0..w.len]);
}

test "div public callbacks and custom host painters receive all layout and paint fields" {
    const Observe = struct {
        expected: styles.Style,

        pub fn call(self: *const @This(), style: *const styles.Style, w: *Window, _: *App) !void {
            try t.expect(self.expected.eql(style.*));
            w.callbacks += 1;
        }

        const Before = struct {
            expected: styles.Style,
            pub fn call(self: *const @This(), style: *const styles.Style, _: Point, _: ?p.Hitbox, w: *Window, _: *App) !usize {
                try t.expect(self.expected.eql(style.*));
                return w.text_depth + w.opacity_depth;
            }
        };
    };
    var app = try App.init(allocator, t.io);
    defer app.deinit();
    var w: Window = undefined;
    try w.init(&app);
    defer w.deinit();
    var scope = try w.begin();
    defer scope.deinit();
    defer w.element_states.endFrame() catch unreachable;
    var item = d.Interactivity(Window).init(allocator);
    defer item.deinit();
    item.base_style = .{
        .display = .flex,
        .size = .{ .width = .from(px(120)) },
        .min_size = .{ .height = .from(px(24)) },
        .padding = .{ .bottom = .from(px(2)) },
        .inset = .{ .left = .from(px(7)) },
        .align_items = .center,
        .flex_grow = 2,
        .text = .{ .font_family = "UI" },
        .opacity = 0.6,
    };
    const full = item.base_style.resolve();
    const pre = Observe.Before{ .expected = full };
    const rect = Bounds.init(.{}, viewport);
    try t.expectEqual(2, try item.prepaint(null, null, rect, viewport, &w, &app, &pre));
    const paint = Observe{ .expected = full };
    try item.paint(null, null, rect, null, &w, &app, &paint);
    try t.expectEqual(1, w.callbacks);
    try t.expect(full.eql(w.paints[0]));
    const Display = struct {
        fn call(mode: styles.Display, win: *Window, _: *App) !void {
            try t.expectEqual(styles.Display.flex, mode);
            win.callbacks += 1;
        }
    };
    try item.paintDisplay(null, null, rect, null, &w, &app, Display.call);
    try t.expectEqual(2, w.callbacks);
    try t.expect(full.eql(w.paints[1]));
    try t.expectEqual(0, w.text_depth + w.opacity_depth);
}

test "div resolves each phase again when focus changes during prepaint" {
    var cx = try App.init(allocator, t.io);
    defer cx.deinit();
    var w: Window = undefined;
    try w.init(&cx);
    defer w.deinit();
    var handle = try cx.focusHandle();
    defer handle.deinit();
    w.focus_state.focus(handle);
    var scope = try w.begin();
    defer scope.deinit();
    const Blur = struct {
        fn beforePaint(children: []const Bounds, win: *Window, _: *App) !void {
            // Layout and prepaint have already applied the focus patch.
            try t.expectEqual(px(60), children[0].size.height);
            try t.expectEqual(1, win.text_depth);
            win.focus_state.blur();
        }
    };
    const focused = styles.StyleRefinement{
        .size = .{ .height = .from(px(60)) },
        .text = .{ .font_family = "Focused" },
        .opacity = 0.5,
    };
    try w.render((try div()).id("view").size(px(40)).trackFocus(&handle).focus(focused)
        .onChildrenPrepainted(Blur.beforePaint).child((try div()).sizeFull()));
    // A stale focus patch would keep the focused opacity. A custom window
    // must also see the complete base style, including its original height.
    try t.expectEqual(2, w.paint_count);
    try t.expectEqual(g.Length.from(px(40)), w.paints[0].size.height);
    try t.expect(w.paints[0].opacity == null);
    try t.expect(w.paints[0].textStyle() == null);
}

test "div group hover applies to the defining element and its child" {
    var cx = try App.init(allocator, t.io);
    defer cx.deinit();
    var w: Window = undefined;
    try w.init(&cx);
    defer w.deinit();
    for (0..3) |_| {
        var scope = try w.begin();
        defer scope.deinit();
        try w.render((try div()).id("card").size(px(80)).opacity(0.9).group("card").groupHover("card", whenOver)
            .child((try div()).size(px(20)).opacity(0.9).groupHover("card", whenOver)));
        try t.expectEqual(@as(f32, 0.75), w.paints[0].opacity.?);
        try t.expectEqual(@as(f32, 0.75), w.paints[1].opacity.?);
        try cx.flush();
    }
}

test "div grouped styles and explicit hover dominate base style" {
    var cx = try App.init(allocator, t.io);
    defer cx.deinit();
    var w: Window = undefined;
    try w.init(&cx);
    defer w.deinit();
    for ([_]f32{ 0.75, 0.5 }) |expected| {
        var scope = try w.begin();
        defer scope.deinit();
        try w.render((try div()).w(px(80)).h(px(80)).group("buttons").child((try div()).w(px(20)).h(px(20)).opacity(0.9).id("child").groupHover("buttons", whenOver).groupActive("buttons", styles.StyleRefinement{ .opacity = 0.5 })));
        try t.expectEqual(expected, w.paints[1].opacity.?);
        try w.send(.{ .mouse_down = .{ .position = inside } });
    }
}

const HoverCase = struct {
    keyed: bool,
    grouped: bool,

    fn render(self: HoverCase, w: *Window, width: f32, over: bool) !void {
        var scope = try w.begin();
        defer scope.deinit();
        var child = (try div()).w(px(if (self.grouped) 5 else width)).h(px(30)).opacity(0.9);
        if (self.keyed) child = child.id("resized");
        if (self.grouped) {
            try w.render((try div()).w(px(width)).h(px(30)).group("row").child(child.groupHover("row", whenOver)));
        } else {
            try w.render(child.hover(whenOver));
        }
        try t.expectEqual(@as(f32, if (over) 0.75 else 0.9), w.paints[@intFromBool(self.grouped)].opacity.?);
    }

    fn move(w: *Window, x: f32, changed: bool) !void {
        try w.pointer.dispatchMouseMove(.init(px(x), px(10)));
        try t.expectEqual(changed, w.cx.notifications.contains(w.currentView()));
        try w.cx.flush();
    }
};

test "div hover relayout follows a stationary pointer for identified styles only" {
    for ([_]bool{ true, false }) |keyed| for ([_]bool{ false, true }) |grouped| {
        var cx = try App.init(allocator, t.io);
        defer cx.deinit();
        var w: Window = undefined;
        try w.init(&cx);
        defer w.deinit();
        const case = HoverCase{ .keyed = keyed, .grouped = grouped };
        try HoverCase.move(&w, 60, false);
        try case.render(&w, 40, false);
        try case.render(&w, 80, true);
        try t.expectEqual(keyed, cx.notifications.contains(w.currentView()));
        try cx.flush();
        try case.render(&w, 80, true);
        try t.expect(!cx.notifications.contains(w.currentView()));
        try case.render(&w, 40, false);
        try t.expectEqual(keyed, cx.notifications.contains(w.currentView()));
        try cx.flush();
    };
}

test "div hover style compares pointer moves to the last painted hit after a resize" {
    for ([_]bool{ true, false }) |keyed| for ([_]bool{ false, true }) |grouped| {
        const case = HoverCase{ .keyed = keyed, .grouped = grouped };
        errdefer std.debug.print("hover case {any}\n", .{case});
        var cx = try App.init(allocator, t.io);
        defer cx.deinit();
        var w: Window = undefined;
        try w.init(&cx);
        defer w.deinit();
        try HoverCase.move(&w, 100, false);
        try case.render(&w, 80, false);
        try HoverCase.move(&w, 60, true);
        try case.render(&w, 80, true);
        // The pointer stays still while the edge moves to its left. A
        // second move inside must now invalidate the owning view again.
        try case.render(&w, 40, false);
        try HoverCase.move(&w, 20, true);
        try HoverCase.move(&w, 21, false);
        try case.render(&w, 40, true);
        // Exercise the inverse when the edge moves under the pointer.
        try HoverCase.move(&w, 60, true);
        try case.render(&w, 40, false);
        try case.render(&w, 80, true);
        try HoverCase.move(&w, 100, true);
        try HoverCase.move(&w, 101, false);
        try case.render(&w, 80, false);
    };
}

const Action = @import("../action.zig").Action;
const Activate = struct {
    pub const action_name = "test::Activate";
};
const Other = struct {
    pub const action_name = "test::Other";
};
fn keyCapture(_: *const input.KeyDownEvent, w: *Window, _: *App) void {
    w.push('C');
}
fn keyBubble(_: *const input.KeyDownEvent, w: *Window, _: *App) void {
    w.push('B');
}
fn keyUp(_: *const input.KeyUpEvent, w: *Window, _: *App) void {
    w.push('U');
}
fn mods(_: *const input.ModifiersChangedEvent, w: *Window, _: *App) void {
    w.push('M');
}
fn actionCapture(_: *const Activate, w: *Window, _: *App) void {
    w.push('A');
}
fn actionBubble(_: *const Activate, w: *Window, _: *App) void {
    w.push('Z');
}
fn actionBoxed(value: *const Action, w: *Window, _: *App) !void {
    try t.expect(value.cast(Other) != null);
    w.push('X');
}

test "div key phases, typed and boxed actions and keyboard activation respect focus generation" {
    var cx = try App.init(allocator, t.io);
    defer cx.deinit();
    var w: Window = undefined;
    try w.init(&cx);
    defer w.deinit();
    var handle = try cx.focusHandle();
    defer handle.deinit();
    w.focus_state.focus(handle);
    const command = try Action.init(allocator, Activate{});
    defer command.deinit(allocator);
    const other = try Action.init(allocator, Other{});
    defer other.deinit(allocator);
    {
        var scope = try w.begin();
        defer scope.deinit();
        try w.render((try div()).id("row").size(px(50)).trackFocus(&handle).tabGroup().tabIndex(3).tabStop(true)
            .inFocus(whenOver).focus(styles.StyleRefinement{ .opacity = 0.5 }).focusVisible(styles.StyleRefinement{ .opacity = 0.25 })
            .keyContext("Foo bar=baz").onClick(clicked).captureKeyDown(keyCapture).onKeyDown(keyBubble).onKeyUp(keyUp).onModifiersChanged(mods)
            .captureAction(Activate, actionCapture).onAction(Activate, actionBubble).onBoxedAction(other, actionBoxed));
    }
    try t.expectEqual(0.5, w.paints[0].opacity.?);
    const node: dispatch.DispatchNodeId = @fromBackingInt(0);
    const down = input.KeyEvent{ .key_down = &.{ .keystroke = .{ .key = "enter" } } };
    const up = input.KeyEvent{ .key_up = &.{ .keystroke = .{ .key = "enter" } } };
    _ = try w.tree.dispatchKeyEvent(node, down);
    _ = try w.tree.dispatchKeyEvent(node, up);
    _ = try w.tree.dispatchKeyEvent(node, .{ .modifiers_changed = &.{} });
    try t.expectEqualStrings("CBKUM", w.trace[0..w.len]);
    _ = try w.tree.dispatchKeyEvent(node, down);
    w.focus_state.blur();
    w.focus_state.focus(handle);
    _ = try w.tree.dispatchKeyEvent(node, up);
    try t.expectEqual(1, w.clicks);
    w.len = 0;
    _ = try w.tree.dispatchAction(node, command);
    _ = try w.tree.dispatchAction(node, other);
    try w.interactions.checkCallbacks();
    try t.expectEqualStrings("AZX", w.trace[0..w.len]);
}

test "div published action contexts and boxed arguments survive registration during dispatch" {
    const Probe = struct {
        listeners: *@import("events.zig").Bindings(Window),

        pub fn call(self: *const @This(), value: *const Action, w: *Window, _: *App) !void {
            const list = &self.listeners.actions;
            if (list.items.len == 2) {
                const old = @intFromPtr(list.items.ptr);
                for (list.items.len..list.capacity) |_| try self.listeners.addAction(Activate, .capture, actionCapture);
                try self.listeners.addBoxedAction(value.*, actionBoxed);
                try t.expect(@intFromPtr(list.items.ptr) != old);
            }
            // The boxed argument is still borrowed from the original record.
            try t.expect(value.cast(Other) != null);
            w.push('X');
        }
    };
    var storage = t.FailingAllocator.init(allocator, .{ .resize_fail_index = 0 });
    var app = try App.init(allocator, t.io);
    defer app.deinit();
    var w: Window = undefined;
    try w.init(&app);
    defer w.deinit();
    const command = try Action.init(allocator, Activate{});
    defer command.deinit(allocator);
    const other = try Action.init(allocator, Other{});
    defer other.deinit(allocator);
    {
        var scope = try w.begin();
        defer scope.deinit();
        var row = (try d.div(Window, storage.allocator())).sizeFull().onAction(Activate, actionBubble);
        const handlers = try row.interactivity().listeners();
        try w.render(row.onBoxedAction(other, Probe{ .listeners = handlers }));
    }
    const node: dispatch.DispatchNodeId = @fromBackingInt(0);
    for (0..2) |_| {
        _ = try w.tree.dispatchAction(node, other);
        _ = try w.tree.dispatchAction(node, command);
        try w.interactions.checkCallbacks();
    }
    // Only the handlers installed on the published tree should be visible.
    try t.expectEqualStrings("XZXZ", w.trace[0..w.len]);
}

test "div boxed action releases its capture once on every allocation failure" {
    const Probe = struct {
        released: *usize,
        pub fn call(_: *const @This(), _: *const Action, _: *Window, _: *App) void {}
        pub fn deinit(self: *@This()) void {
            self.released.* += 1;
        }
        fn exercise(gpa: std.mem.Allocator) !void {
            var released: usize = 0;
            defer std.debug.assert(released == 1);
            var item = d.Interactivity(Window).init(gpa);
            defer item.deinit();
            _ = item.onBoxedAction(Action.unbind("test::Activate"), @This(){ .released = &released });
            try item.check();
        }
    };
    try t.checkAllAllocationFailures(allocator, Probe.exercise, .{});
}

test "div keyboard click can stop the same element's key up listener" {
    const Button = struct {
        fn activate(event: *const input.ClickEvent, w: *Window, app: *App) void {
            clicked(event, w, app);
            if (event.keyboard.button == .enter) app.stopPropagation();
        }
    };
    var cx = try App.init(allocator, t.io);
    defer cx.deinit();
    var w: Window = undefined;
    try w.init(&cx);
    defer w.deinit();
    var handle = try cx.focusHandle();
    defer handle.deinit();
    w.focus_state.focus(handle);
    {
        var scope = try w.begin();
        defer scope.deinit();
        try w.render((try div()).id("button").size(px(50)).trackFocus(&handle).onClick(Button.activate).onKeyUp(keyUp));
    }
    const node: dispatch.DispatchNodeId = @fromBackingInt(0);
    for ([_][]const u8{ "enter", "space" }, [_]bool{ false, true }) |key, propagate| {
        const down = input.KeyDownEvent{ .keystroke = .{ .key = key } };
        const up = input.KeyUpEvent{ .keystroke = down.keystroke };
        try t.expect(try w.tree.dispatchKeyEvent(node, .{ .key_down = &down }));
        try t.expectEqual(propagate, try w.tree.dispatchKeyEvent(node, .{ .key_up = &up }));
    }
    try w.interactions.checkCallbacks();
    try t.expectEqualStrings("KKU", w.trace[0..w.len]);
}

fn synthetic(builder: *a.A11ySubtreeBuilder) !void {
    try t.expect(try builder.pushChild(builder.syntheticNodeId("label"), .text("details")));
}
fn actionA11y(_: ?*const a.ActionData, w: *Window, _: *App) void {
    w.callbacks += 1;
}

test "div accessibility metadata, synthetic children and action listeners survive a frame" {
    var cx = try App.init(allocator, t.io);
    defer cx.deinit();
    var w: Window = undefined;
    try w.init(&cx);
    defer w.deinit();
    var callbacks = w.a11y.callbacks(null).?;
    defer callbacks.deinit();
    var initial = try callbacks.activation();
    initial.deinit();
    try w.a11y.startFrame(viewport, 1);
    {
        var scope = try w.begin();
        defer scope.deinit();
        var name = "new".*;
        var description = "hint".*;
        const row = (try div()).id("row").w(px(100)).h(px(30)).role(.button).accessibilityId("control")
            .ariaLabel("old").ariaLabel(&name).ariaDescription(&description).ariaKeyshortcuts("F1").ariaSelected(true).ariaDisabled(false)
            .ariaExpanded(true).ariaToggled(.mixed).ariaNumericValue(5).ariaNumericValueStep(1).ariaMinNumericValue(0)
            .ariaMaxNumericValue(10).ariaValue("five").ariaPlaceholder("value").ariaOrientation(.horizontal)
            .ariaLevel(1).ariaPositionInSet(2).ariaSizeOfSet(3).ariaRowIndex(1).ariaColumnIndex(2).ariaRowCount(4).ariaColumnCount(5)
            .a11ySyntheticChildren(synthetic).onA11yAction(.focus, actionA11y);
        // The view reuses its formatting buffers before layout starts.
        @memset(&name, 'x');
        @memset(&description, 'y');
        try w.render(row);
    }
    var frame = (try w.a11y.finishFrame(.{})).?;
    defer frame.deinit();
    const id = e.ElementId.from("row").hash();
    const node = frame.get(id).?;
    try t.expectEqual(.button, node.role);
    try t.expectEqual(1, node.position_in_set.?);
    try t.expectEqual(5, node.numeric_value.?);
    try t.expectEqualStrings("new", node.label.?);
    try t.expectEqualStrings("hint", node.description.?);
    try t.expectEqualStrings("details", frame.get(node.children[0]).?.value.?);
    try t.expect(w.a11y.handleA11yAction(.{ .action = .focus, .target_node = id }, .{ .window = &w, .app = &cx }));
    try t.expectEqual(1, w.callbacks);
}

fn visible(_: ?*anyopaque, _: Bounds, _: *p.WindowPointer) bool {
    return true;
}
fn releaseTip(raw: ?*anyopaque) void {
    const w: *Window = @ptrCast(@alignCast(raw.?));
    w.push('R');
}
fn buildTip(w: *Window, _: *App) p.AnyTooltip {
    w.callbacks += 1;
    return .{ .context = w, .mouse_position = .{}, .size = .init(px(20), px(10)), .check_visible_and_update = visible, .release = releaseTip };
}
fn renderTip(w: *Window, hoverable: bool) !void {
    var scope = try w.begin();
    defer scope.deinit();
    const source = (try div()).id("help").w(px(40)).h(px(40)).tooltipShowDelay(100);
    try w.render(if (hoverable) source.hoverableTooltip(buildTip) else source.tooltip(buildTip));
}

test "div tooltip deadlines, cancellation and frame overlay lifetime" {
    var cx = try App.init(allocator, t.io);
    defer cx.deinit();
    var w: Window = undefined;
    try w.init(&cx);
    defer w.deinit();
    try renderTip(&w, false);
    try w.pointer.dispatchMouseMove(inside);
    try t.expectEqual(101, w.interactions.nextTooltipDeadline().?.nanoseconds);
    try w.send(.{ .scroll = .{ .position = inside } });
    try t.expectEqual(null, w.interactions.nextTooltipDeadline());
    try w.pointer.dispatchMouseMove(.init(px(12), px(13)));
    w.time = 100;
    try w.interactions.pollTooltips(&w, &cx, .{ .nanoseconds = w.time });
    try t.expectEqual(0, w.callbacks);
    w.time += 1;
    try w.interactions.pollTooltips(&w, &cx, .{ .nanoseconds = w.time });
    try t.expectEqual(1, w.callbacks);
    try renderTip(&w, false);
    try t.expect(w.pointer.tooltip_bounds != null);
    try w.send(.{ .mouse_down = .{ .position = inside } });
    try renderTip(&w, false);
    try t.expectEqual(null, w.pointer.tooltip_bounds);
    try t.expectEqualStrings("R", w.trace[0..w.len]);
}

fn makeDrag(value: *const u32, _: Point, w: *Window, _: *App) !d.DragVisual {
    try t.expectEqual(42, value.*);
    w.push('D');
    return .{};
}
fn moved(event: *const d.DragMoveEvent(u32), w: *Window, cx: *App) !void {
    try t.expectEqual(42, event.drag(cx).*);
    try t.expect(event.draggedItem().is(u32));
    w.push('M');
}
fn dropped(value: *const u32, w: *Window, _: *App) void {
    w.drops += value.*;
}
fn accepted(value: p.DragValue, w: *Window, _: *App) bool {
    return value.is(u32) and !w.pointer.hasActiveDrag();
}
fn dragStyle(base: styles.StyleRefinement, value: *const u32, _: *Window, _: *App) !styles.StyleRefinement {
    try t.expectEqual(42, value.*);
    return css(base).opacity(0.375).finish();
}
fn resolvePayload(value: *const u32, w: *Window, _: *App) !?input.ExternalDragPayload {
    try t.expectEqual(42, value.*);
    w.push('E');
    return null;
}
fn decline(_: ?*anyopaque, _: *const input.ExternalDragPayload) bool {
    return false;
}
fn target() !Div {
    return (try div()).size(px(70)).id("target").groupDragOver(u32, "parent", whenOver)
        .onDragMove(u32, moved).canDrop(accepted).dragOver(u32, dragStyle).onDrop(u32, dropped);
}

test "div drag retains external builder, reports movement, refines style and consumes drop" {
    var cx = try App.init(allocator, t.io);
    defer cx.deinit();
    var w: Window = undefined;
    try w.init(&cx);
    defer w.deinit();
    {
        var scope = try w.begin();
        defer scope.deinit();
        try w.render((try div()).size(px(60)).id("source").onDrag(@as(u32, 42), makeDrag).externalDragPayload(u32, resolvePayload));
    }
    try w.send(.{ .mouse_down = .{ .position = inside } });
    try w.send(.{ .mouse_move = .{ .position = .init(px(30), px(20)), .pressed_button = .left } });
    try t.expect(w.pointer.hasActiveDrag());
    {
        var scope = try w.begin();
        defer scope.deinit();
        try w.render((try div()).size(px(70)).group("parent").child(try target()));
        try t.expectEqual(0.375, w.paints[1].opacity.?);
    }
    w.pointer.hooks.start_external_drag = decline;
    try w.pointer.dragState().promoteActiveDrag(&w.pointer);
    try w.pointer.dragState().promoteActiveDrag(&w.pointer);
    try w.send(.{ .mouse_move = .{ .position = inside, .pressed_button = .left } });
    try w.send(.{ .mouse_up = .{ .position = inside } });
    try t.expectEqualStrings("DEM", w.trace[0..w.len]);
    try t.expectEqual(42, w.drops);
    try t.expect(!w.pointer.hasActiveDrag());
}

test "div rejects ambiguous or missing drag configurations before layout" {
    var no_drag = (try div()).externalDragPayload(u32, resolvePayload);
    defer no_drag.deinit();
    try t.expectError(error.MissingDrag, no_drag.check());
    var wrong_type = (try div()).onDrag(@as(u32, 42), makeDrag).externalDragPayload(i32, struct {
        fn resolve(_: *const i32, _: *Window, _: *App) ?input.ExternalDragPayload {
            return null;
        }
    }.resolve);
    defer wrong_type.deinit();
    try t.expectError(error.DragTypeMismatch, wrong_type.check());
    var duplicate = (try div()).onDrag(@as(u32, 42), makeDrag).onDrag(@as(u32, 42), makeDrag);
    defer duplicate.deinit();
    try t.expectError(error.DuplicateDrag, duplicate.check());
}

test "div overflow scroll bubbles after movement and at the boundary unless a listener stops it" {
    const Listener = struct {
        fn stop(_: *const input.ScrollEvent, w: *Window, _: *App) void {
            w.push('S');
            w.pointer.stopPropagation();
        }
    };
    var cx = try App.init(allocator, t.io);
    defer cx.deinit();
    var w: Window = undefined;
    try w.init(&cx);
    defer w.deinit();
    var handle = try d.ScrollHandle.init(allocator);
    defer handle.deinit();
    var anchor = try d.ScrollAnchor.forHandle(handle);
    defer anchor.deinit();
    for (0..3) |i| {
        if (i == 2) handle.setOffset(.{});
        w.len = 0;
        var scope = try w.begin();
        defer scope.deinit();
        const on_scroll = if (i == 2) &Listener.stop else mark(input.ScrollEvent, 'C');
        try w.render((try div()).size(px(60)).onScroll(mark(input.ScrollEvent, 'P')).child(
            (try div()).id("tracked").size(px(40)).overflowYScroll().trackScroll(handle).onScroll(on_scroll)
                .child((try div()).size(px(40))).child((try div()).size(px(40)).anchorScroll(anchor)),
        ));
        try w.send(.{ .scroll = .{ .position = inside, .delta = .{ .lines = .init(0, -10) } } });
        try t.expectEqual(px(-40), handle.offset().y);
        try t.expectEqualStrings(if (i == 2) "S" else "CP", w.trace[0..w.len]);
    }
    handle.setOffset(.{});
    try anchor.scrollTo(&w, &cx);
    try t.expectEqual(px(-40), handle.offset().y);
}

const OwnedClick = struct {
    releases: *usize,
    pub fn call(_: *@This(), _: *const input.ClickEvent, _: *Window, _: *App) void {}
    pub fn deinit(self: *@This()) void {
        self.releases.* += 1;
    }
};
fn construct(a1: std.mem.Allocator) !void {
    var released: usize = 0;
    {
        var item = (try d.div(Window, a1)).id("owned").onClick(OwnedClick{ .releases = &released })
            .active(whenOver).keyContext("Item state=active").groupHover("name", whenOver).onDrag(@as(u32, 42), makeDrag)
            .onMouseDown(.left, bubble).onKeyDown(keyBubble).captureAction(Activate, actionCapture)
            .onA11yAction(.focus, actionA11y).ariaLabel("A long label that must use the allocator before the short label replaces it").ariaLabel("name")
            .ariaDescription("first").ariaDescription("second").onDrop(u32, dropped).tooltip(buildTip);
        defer item.deinit();
        try item.check();
    }
    try t.expectEqual(1, released);
}
test "div allocation failure releases owned callbacks and all partial builder state" {
    try t.checkAllAllocationFailures(allocator, construct, .{});
}

test "div imperative interactivity registrations return the same owner" {
    var item = d.Interactivity(Window).init(allocator);
    defer item.deinit();
    try t.expect(item.onMouseDown(.left, bubble).onClick(clicked).onKeyUp(keyUp).tooltip(buildTip).occludeMouse() == &item);
    try item.check();
}

test "div prebuilt children retain independent lifetimes outside frame storage" {
    var cx = try App.init(allocator, t.io);
    defer cx.deinit();
    var w: Window = undefined;
    try w.init(&cx);
    defer w.deinit();
    const first = (try div()).child((try div()).id("before").ariaLabel("ok").size(px(5)));
    var second = (try div()).child((try div()).id("later").hover(whenOver));
    defer second.deinit();
    {
        var scope = try w.begin();
        defer scope.deinit();
        try w.render(first);
    }
    try t.expect(second.items.items[0].isValid());
    try t.expect(second.interaction_box == .heap);
    const left = try second.items.items[0].downcastMut(Div);
    try t.expect(left.?.interactivity().hover_style.? == .heap);
    var scope = try w.begin();
    defer scope.deinit();
    var built = (try div()).id("now").ariaLabel("ready").hover(whenOver).groupActive("row", whenOver);
    defer built.deinit();
    const i = built.interactivity();
    try t.expect(i.bindings == null);
    try t.expect(i.aria.? == .arena and i.hover_style.? == .arena and i.group_active_style.?.patch == .arena);
}

test "div debug labels inherit debug below and underline a source link" {
    if (@import("builtin").mode != .debug) return;
    var cx = try App.init(allocator, t.io);
    defer cx.deinit();
    var w: Window = undefined;
    try w.init(&cx);
    defer w.deinit();
    w.pointer.modifiers = .command();
    var scope = try w.begin();
    defer scope.deinit();
    try w.render((try div()).debugBelow().size(px(90)).child((try div()).id("test").size(px(40)).cursorPointer()));
    try t.expectEqualStrings("TQ", w.trace[0..w.len]);
    try t.expectEqual(0, w.interactions.debug_depth);
}

test "div hoverable tooltip delayed hide, owner removal and long press" {
    var cx = try App.init(allocator, t.io);
    defer cx.deinit();
    var w: Window = undefined;
    try w.init(&cx);
    defer w.deinit();
    try renderTip(&w, true);
    try w.pointer.dispatchMouseMove(inside);
    w.time = 101;
    try w.interactions.pollTooltips(&w, &cx, .{ .nanoseconds = w.time });
    try renderTip(&w, true);
    try t.expect(w.pointer.tooltip_bounds != null);
    try w.pointer.dispatchMouseMove(outside);
    try renderTip(&w, true);
    try t.expect(w.pointer.tooltip_bounds != null);
    const deadline = w.interactions.nextTooltipDeadline().?;
    try t.expectEqual(w.time + 500 * std.time.ns_per_ms, deadline.nanoseconds);
    try w.pointer.dispatchMouseMove(inside);
    try renderTip(&w, true);
    try t.expectEqual(null, w.interactions.nextTooltipDeadline());
    try w.pointer.dispatchMouseMove(outside);
    try renderTip(&w, true);
    w.time = @intCast(deadline.nanoseconds);
    try w.interactions.pollTooltips(&w, &cx, deadline);
    try renderTip(&w, true);
    try t.expectEqual(null, w.pointer.tooltip_bounds);
    try w.send(.{ .long_press = .{ .phase = .started, .start_position = inside, .position = inside } });
    try renderTip(&w, true);
    try t.expect(w.pointer.tooltip_bounds != null);
    try w.send(.{ .long_press = .{ .phase = .ended, .start_position = inside, .position = outside } });
    try renderTip(&w, true);
    try t.expectEqual(null, w.pointer.tooltip_bounds);
    try w.pointer.dispatchMouseMove(inside);
    try t.expect(w.interactions.nextTooltipDeadline() != null);
    {
        var scope = try w.begin();
        defer scope.deinit();
        try w.render(try div());
    }
    try t.expectEqual(null, w.interactions.nextTooltipDeadline());
    try t.expectEqualStrings("RR", w.trace[0..w.len]);
}
fn failing(_: *const input.MouseDownEvent, _: *Window, _: *App) !void {
    return error.Intentional;
}
test "div callback errors are reported once and do not poison the next event" {
    var cx = try App.init(allocator, t.io);
    defer cx.deinit();
    var w: Window = undefined;
    try w.init(&cx);
    defer w.deinit();
    {
        var scope = try w.begin();
        defer scope.deinit();
        try w.render((try div()).size(px(60)).onAnyMouseDown(failing));
    }
    try t.expectError(error.Intentional, w.send(.{ .mouse_down = .{ .position = inside } }));
    try w.send(.{ .mouse_up = .{ .position = inside } });
}

fn mark(comptime T: type, comptime letter: u8) *const fn (*const T, *Window, *App) void {
    return &struct {
        fn send(_: *const T, w: *Window, _: *App) void {
            w.push(letter);
        }
    }.send;
}
test "div gesture, pressure, file-exit, and mouse filters dispatch with capture before bubble" {
    var cx = try App.init(allocator, t.io);
    defer cx.deinit();
    var w: Window = undefined;
    try w.init(&cx);
    defer w.deinit();
    {
        var scope = try w.begin();
        defer scope.deinit();
        try w.render((try div()).size(px(60)).windowControlArea(.drag).blockMouseExceptScroll()
            .onMousePressure(mark(input.MousePressureEvent, 'p')).captureMousePressure(mark(input.MousePressureEvent, 'P'))
            .onPinch(mark(input.PinchEvent, 'z')).capturePinch(mark(input.PinchEvent, 'Z'))
            .onMouseMove(mark(input.MouseMoveEvent, 'm')).onMouseExit(mark(input.MouseExitEvent, 'x'))
            .onFileDropExit(mark(input.FileDropEvent, 'f')).onBackGesture(mark(input.BackGestureEvent, 'b'))
            .captureAnyMouseUp(mark(input.MouseUpEvent, 'U')).onMouseUp(.left, mark(input.MouseUpEvent, 'u'))
            .onAnyMouseUp(mark(input.MouseUpEvent, 'a')).onMouseUpOut(.left, mark(input.MouseUpEvent, 'O'))
            .onScrollWheel(mark(input.ScrollEvent, 's')));
    }
    try w.pointer.dispatchMouseMove(inside);
    try w.send(.{ .mouse_pressure = .{ .position = inside } });
    try w.send(.{ .pinch = .{ .position = inside } });
    try w.send(.{ .mouse_up = .{ .position = inside } });
    try w.send(.{ .scroll = .{ .position = inside } });
    try w.send(.{ .back_gesture = .{ .start_position = inside } });
    try t.expect(w.pointer.defaultPrevented());
    try t.expect(!w.pointer.isPropagating());
    try w.send(.{ .file_drop = .exited });
    try w.pointer.dispatchMouseMove(inside);
    try w.send(.{ .mouse_exited = .{ .position = inside } });
    try w.send(.{ .pinch = .{ .position = outside } });
    try w.send(.{ .mouse_up = .{ .position = outside } });
    try t.expectEqualStrings("mPpZzUausbfmxZO", w.trace[0..w.len]);
}

test "div keyboard and pointer hover policies reconcile against a stationary pointer" {
    var cx = try App.init(allocator, t.io);
    defer cx.deinit();
    var w: Window = undefined;
    try w.init(&cx);
    defer w.deinit();
    for ([_]d.HoverListenerMode{ .input_modality_aware, .input_modality_aware, .input_modality_independent }, 0..) |mode, n| {
        if (n == 1) try w.send(.{ .key_down = .{ .keystroke = .{ .key = "a" } } });
        {
            var scope = try w.begin();
            defer scope.deinit();
            try w.render((try div()).id("hover").size(px(60)).onHover(hoverChanged).hoverListenerMode(mode));
        }
        try cx.flush();
        try t.expectEqual(n != 1, w.hover);
    }
}

test "div display none and invisible both skip child prepaint and paint" {
    var cx = try App.init(allocator, t.io);
    defer cx.deinit();
    var w: Window = undefined;
    try w.init(&cx);
    defer w.deinit();
    var scope = try w.begin();
    defer scope.deinit();
    try w.render((try div()).children(.{
        (try div()).hidden().child((try div()).onChildrenPrepainted(Mark{ .c = 'H' })),
        (try div()).invisible().child((try div()).onChildrenPrepainted(Mark{ .c = 'I' })),
        (try div()).child((try div()).onChildrenPrepainted(Mark{ .c = 'V' })),
    }));
    try t.expectEqualStrings("V", w.trace[0..w.len]);
    try t.expectEqual(4, w.paint_count);
}

const Overlay = struct {
    renders: usize = 0,
    pub fn render(self: *@This(), w: *Window, _: *@import("../app.zig").Context(@This())) !Div {
        self.renders += 1;
        w.callbacks = self.renders;
        return (try div()).w(px(30)).h(px(20)).opacity(0.375).onChildrenPrepainted(Mark{ .c = 'V' });
    }
};
fn viewTip(_: *Window, cx: *App) !?@import("../view.zig").AnyView(Window) {
    return @import("../view.zig").AnyView(Window).from(try cx.create(Overlay{}));
}
fn viewDrag(_: *const u32, _: Point, _: *Window, cx: *App) !entity.Entity(Overlay) {
    return cx.create(Overlay{});
}

test "div retained tooltip renders the same erased view at measured minimum size on every frame" {
    var cx = try App.init(allocator, t.io);
    defer cx.deinit();
    var w: Window = undefined;
    try w.init(&cx);
    defer w.deinit();
    for (0..3) |n| {
        if (n == 1) {
            try w.pointer.dispatchMouseMove(inside);
            w.time += 100;
            try w.interactions.pollTooltips(&w, &cx, .{ .nanoseconds = w.time });
        }
        var scope = try w.begin();
        defer scope.deinit();
        try w.render((try div()).id("retained").size(px(60)).tooltip(viewTip).tooltipShowDelay(100));
        try t.expectEqual(n, w.callbacks);
        if (n != 0) {
            try t.expectEqual(Bounds.init(.init(px(11), px(11)), .init(px(30), px(20))), w.pointer.tooltip_bounds.?.bounds);
            try t.expectEqual(0.375, w.paints[1].opacity.?);
        }
    }
    try t.expectEqualStrings("VV", w.trace[0..w.len]);
}

test "div retained drag entity renders after source removal and frame layers expire independently" {
    var cx = try App.init(allocator, t.io);
    defer cx.deinit();
    var w: Window = undefined;
    try w.init(&cx);
    defer w.deinit();
    {
        var scope = try w.begin();
        defer scope.deinit();
        try w.render((try div()).id("start").size(px(70)).onDrag(@as(u32, 43), viewDrag));
    }
    try w.send(.{ .mouse_down = .{ .position = inside } });
    try w.send(.{ .mouse_move = .{ .position = .init(px(15), px(20)), .pressed_button = .left } });
    try t.expectEqual(43, w.pointer.activeDragValue().?.get(u32).?.*);
    for (1..3) |n| {
        var scope = try w.begin();
        defer scope.deinit();
        try w.render((try div()).size(px(60)));
        try t.expectEqual(n, w.callbacks);
        try t.expectEqual(0.375, w.paints[1].opacity.?);
    }
    try w.send(.{ .mouse_up = .{ .position = outside } });
    try t.expect(!w.pointer.hasActiveDrag());
    try t.expectEqualStrings("VV", w.trace[0..w.len]);
}

fn growDivChildren(a1: std.mem.Allocator) !void {
    var created: usize = 0;
    var dropped_count: usize = 0;
    defer std.debug.assert(created == dropped_count);
    var parent = try d.div(Window, a1);
    defer parent.deinit();
    for (0..16) |index| {
        const owned = (try div()).id(index).onClick(OwnedClick{ .releases = &dropped_count });
        created += 1;
        parent = parent.child(owned);
        parent.check() catch |err| {
            // The failed addition was consumed. Its siblings stayed in order.
            try t.expectEqual(index, parent.items.items.len);
            try t.expectEqual(1, dropped_count);
            return err;
        };
        try t.expectEqual(index + 1, parent.items.items.len);
        try t.expectEqual(index < 2, parent.items.items.ptr == &parent.items.local);
        for (parent.items.items, 0..) |*child, i| {
            const value = (try child.downcastMut(Div)).?;
            try t.expect(value.elementId().?.eql(e.ElementId.from(i)));
        }
    }
}

test "div child lists grow atomically and release every prebuilt child once on allocation failure" {
    try t.checkAllAllocationFailures(allocator, growDivChildren, .{});
}

test "div arena teardown and explicit abandonment release prebuilt child handles exactly once" {
    var released: usize = 0;
    const first = try E.intoAnyElement((try div()).onClick(OwnedClick{ .releases = &released }));
    const second = try E.intoAnyElement((try div()).onClick(OwnedClick{ .releases = &released }));
    var arena = try e.ElementArena.init(allocator, 65536);
    defer arena.deinit();
    var escaped: Div = undefined;
    {
        var scope = e.ElementArenaScope.enter(&arena);
        defer scope.deinit();
        var abandoned = (try div()).child(first);
        abandoned.deinit();
        try t.expectEqual(1, released);
        escaped = (try div()).child(second);
        try escaped.check();
    }
    try t.expectEqual(2, released);
    try t.expectError(error.InvalidArenaBox, escaped.check());
    escaped.deinit();
    try t.expectEqual(2, released);
}

test "div typed paint transfers independent child IDs while an erased request can borrow storage" {
    var cx = try App.init(allocator, t.io);
    defer cx.deinit();
    var w: Window = undefined;
    try w.init(&cx);
    defer w.deinit();
    const spill_slots = 2 * @sizeOf(E.AnyElement) / @sizeOf(Window.LayoutId);
    for (0..spill_slots + 2) |count| {
        var scope = try w.begin();
        defer scope.deinit();
        defer w.element_states.endFrame() catch unreachable;
        var container = try div();
        for (0..count) |_| container = container.child((try div()).size(px(5)));
        var scratch: Div.RequestLayoutScratch = undefined;
        var request = try container.requestLayoutWithScratch(null, null, &w, &cx, &scratch);
        defer request.state.deinit(allocator);
        try t.expectEqual(count, request.state.child_layout_ids.len);
        try t.expectEqual(count > spill_slots, request.state.owned);
        if (count <= scratch.len) {
            try t.expect(request.state.child_layout_ids.ptr == &scratch);
        } else if (count <= spill_slots) {
            try t.expectEqual(@intFromPtr(&container.items.local), @intFromPtr(request.state.child_layout_ids.ptr));
        }
        try t.expectEqualSlices(Window.LayoutId, try w.engine.tree.children(request.layout_id), request.state.child_layout_ids);
        container.deinit();
    }
    for ([_]usize{ 1, 3, spill_slots + 1 }) |count| {
        var painted: E.Drawable(Div).Painted = blk: {
            var scope = try w.begin();
            defer scope.deinit();
            defer w.element_states.endFrame() catch unreachable;
            var container = try div();
            for (0..count) |i| container = container.child((try div()).size(px(@floatFromInt(5 + i))));
            var root = E.Drawable(Div).init(container);
            defer root.deinit(allocator);
            _ = try root.layoutAsRoot(Window.AvailableSpace.fromSize(viewport), &w, &cx);
            try root.prepaint(&w, &cx);
            try w.pointer.finishPrepaint();
            break :blk try root.paint(&w, &cx);
        };
        defer painted.deinit();
        try t.expect(painted.request.owned);
        try t.expectEqual(count, painted.request.child_layout_ids.len);
        for (painted.request.child_layout_ids, 0..) |id, i|
            try t.expectEqual(px(@floatFromInt(5 + i)), (try w.layoutBounds(id)).size.width);
    }
}

test "div skips identity stack operations and passes inherited clip and opacity to descendants" {
    const Observe = struct {
        depth: usize,
        pub fn call(self: *@This(), _: []const Bounds, w: *Window, _: *App) !void {
            try t.expectEqual(self.depth, w.mask_depth);
            try t.expectEqual(self.depth, w.opacity_depth);
            try t.expectEqual(0, w.offset_depth);
            w.callbacks += 1;
        }
    };
    var cx = try App.init(allocator, t.io);
    defer cx.deinit();
    var w: Window = undefined;
    try w.init(&cx);
    defer w.deinit();
    var scope = try w.begin();
    defer scope.deinit();
    const leaf = (try div()).onChildrenPrepainted(Observe{ .depth = 1 });
    const clipped = (try div()).overflowHidden().opacity(0.5).child(leaf);
    try w.render((try div()).onChildrenPrepainted(Observe{ .depth = 0 }).child(clipped));
    try t.expectEqual(2, w.callbacks);
}

test "div retains the child array allocator separately from the interaction allocator through frame teardown" {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    var arena = try e.ElementArena.init(allocator, 65536);
    defer arena.deinit();
    var released: usize = 0;
    for ([_]bool{ false, true }) |in_frame| {
        var scope = if (in_frame) e.ElementArenaScope.enter(&arena) else null;
        defer if (scope) |*s| s.deinit();
        var container = (try div()).onClick(OwnedClick{ .releases = &released });
        container.allocator = scratch.allocator();
        for (0..3) |_| container = container.child(try div());
        try container.check();
        try t.expect(container.items.capacity > 2);
        container.allocator = allocator;
        for (0..24) |_| container = container.child(try div());
        try container.check();
        try t.expectEqual(27, container.items.items.len);
        var root = try container.intoAny();
        root.deinit();
    }
    try t.expectEqual(2, released);
}

test "stateless Div prepaint preserves hit testing and unwinds text and opacity on error" {
    const Probe = struct {
        clipped: bool,
        hit: bool,
        fail: bool,
        pub fn call(self: *const @This(), display: styles.Display, offset: Point, box: ?p.Hitbox, window: *Window, _: *App) !?p.Hitbox {
            try t.expectEqual(styles.Display.grid, display);
            try t.expect(offset.isZero());
            try t.expectEqual(self.hit, box != null);
            try t.expectEqual(1, window.text_depth);
            try t.expectEqual(1, window.opacity_depth);
            try t.expectEqual(@intFromBool(self.clipped), window.mask_depth);
            if (self.fail) return error.ChildPrepaint;
            return box;
        }
    };
    var app = try App.init(allocator, t.io);
    defer app.deinit();
    var w: Window = undefined;
    try w.init(&app);
    defer w.deinit();
    var scope = try w.begin();
    defer scope.deinit();
    defer w.element_states.endFrame() catch unreachable;
    var item = d.Interactivity(Window).init(allocator);
    defer item.deinit();
    const rect = Bounds.init(.{}, viewport);
    for ([_]bool{ false, true }) |clipped| {
        for ([_]bool{ false, true }) |hit| {
            item.base_style = .{
                .display = .grid,
                .text = .{ .font_family = "UI" },
                .opacity = 0.6,
                .mouse_cursor = if (hit) .pointing_hand else null,
                .overflow = .{ .y = if (clipped) .hidden else .visible },
            };
            var probe = Probe{ .clipped = clipped, .hit = hit, .fail = true };
            try t.expectError(error.ChildPrepaint, item.prepaintDisplay(null, null, rect, viewport, &w, &app, &probe));
            try t.expectEqual(0, w.text_depth + w.opacity_depth + w.mask_depth);
            probe.fail = false;
            const box = try item.prepaintDisplay(null, null, rect, viewport, &w, &app, &probe);
            try t.expectEqual(hit, box != null);
            try t.expectEqual(0, w.text_depth + w.opacity_depth + w.mask_depth);
        }
    }
}

test "div mouse listeners survive frame teardown and every allocation failure during spill" {
    const Probe = struct {
        index: usize,
        next: *usize,
        released: *usize,

        pub fn call(self: *const @This(), event: *const input.MouseMoveEvent, _: *Window, _: *App) !void {
            try t.expectEqual(inside, event.position);
            // Bubble order is the reverse of registration order.
            try t.expectEqual(self.next.*, self.index + 1);
            self.next.* -= 1;
        }
        pub fn deinit(self: *@This()) void {
            self.released.* += 1;
        }

        fn exercise(gpa: std.mem.Allocator, paired: bool) !void {
            var created: usize = 0;
            var released: usize = 0;
            var next: usize = 0;
            defer std.debug.assert(released == created);
            var app = try App.init(allocator, t.io);
            defer app.deinit();
            var w: Window = undefined;
            try w.init(&app);
            defer w.deinit();
            var failure: ?anyerror = null;
            {
                var scope = try w.begin();
                defer scope.deinit();
                var row = (try d.div(Window, gpa)).sizeFull();
                var transferred = false;
                defer if (!transferred) row.deinit();
                if (paired) {
                    created += 1;
                    row = row.onMouseMove(@This(){ .index = 0, .next = &next, .released = &released });
                    try row.check();
                    next += 1;
                }
                const listeners = try row.interactivity().listeners();
                for (created..4) |i| {
                    created += 1;
                    const probe = @This(){ .index = i, .next = &next, .released = &released };
                    listeners.addMouse(.mouse_move, .bubble, null, .inside, probe) catch |err| {
                        failure = err;
                        break;
                    };
                    next += 1;
                }
                try t.expectEqual(next, listeners.mouse.items.len);
                transferred = true;
                try w.render(row);
            }
            // The published pointer record owns the remaining listeners.
            try t.expectEqual(created - next, released);
            try w.send(.{ .mouse_move = .{ .position = inside } });
            try t.expectEqual(0, next);
            if (failure) |err| return err;
        }
    };
    try t.checkAllAllocationFailures(allocator, Probe.exercise, .{false});
    try t.checkAllAllocationFailures(allocator, Probe.exercise, .{true});
}

test "div inline click listener survives spill failure and preserves delivery order" {
    const Probe = struct {
        index: usize,
        next: *usize,
        released: *usize,

        pub fn call(self: *const @This(), _: *const input.ClickEvent, _: *Window, _: *App) !void {
            try t.expectEqual(self.next.*, self.index);
            self.next.* += 1;
        }
        pub fn deinit(self: *@This()) void {
            self.released.* += 1;
        }

        fn exercise(gpa: std.mem.Allocator, paired: bool) !void {
            var app = try App.init(allocator, t.io);
            defer app.deinit();
            var w: Window = undefined;
            try w.init(&app);
            defer w.deinit();
            var created: usize = 0;
            var released: usize = 0;
            var next: usize = 0;
            defer std.debug.assert(released == created);
            var item = d.Interactivity(Window).init(gpa);
            defer item.deinit();
            if (paired) {
                created += 1;
                _ = item.onClick(@This(){ .index = 0, .next = &next, .released = &released });
                try item.check();
            }
            const listeners = try item.listeners();
            for (created..4) |i| {
                created += 1;
                listeners.addClick(false, @This(){ .index = i, .next = &next, .released = &released }) catch |err| {
                    try t.expectEqual(i, listeners.clicks.items.len);
                    for (listeners.clicks.items) |listener| try listener.call(.{ &input.ClickEvent.default, &w, &app });
                    try t.expectEqual(i, next);
                    return err;
                };
            }
            for (listeners.clicks.items) |listener| try listener.call(.{ &input.ClickEvent.default, &w, &app });
            try t.expectEqual(4, next);
        }
    };
    try t.checkAllAllocationFailures(allocator, Probe.exercise, .{false});
    try t.checkAllAllocationFailures(allocator, Probe.exercise, .{true});
}

test "div dispatch survives listener relocation and defers additions in each delivery order" {
    const Kind = enum { mouse_capture, mouse_bubble, primary, auxiliary, key_down };
    const Stamp = struct {
        letter: u8,
        pub fn call(self: *const @This(), _: anytype, w: *Window, _: *App) void {
            if (self.letter != 0) w.push(self.letter);
        }
    };
    const Probe = struct {
        kind: Kind,
        listeners: *@import("events.zig").Bindings(Window),

        fn add(self: *const @This(), value: anytype) !void {
            switch (self.kind) {
                .mouse_capture => try self.listeners.addMouse(.mouse_down, .capture, null, .inside, value),
                .mouse_bubble => try self.listeners.addMouse(.mouse_down, .bubble, null, .inside, value),
                .primary, .auxiliary => try self.listeners.addClick(self.kind == .auxiliary, value),
                .key_down => try self.listeners.addKey(.key_down, .bubble, value),
            }
        }
        fn grow(self: *const @This(), list: anytype) !void {
            if (list.items.len != 2) return;
            // Two registrations already spilled any inline slot. Fill the
            // heap allocation, then force the next append to move it.
            const old = @intFromPtr(list.items.ptr);
            for (list.items.len..list.capacity) |_| try self.add(Stamp{ .letter = 0 });
            try self.add(Stamp{ .letter = 'N' });
            try t.expect(@intFromPtr(list.items.ptr) != old);
        }
        pub fn call(self: *const @This(), _: anytype, w: *Window, _: *App) !void {
            w.push('A');
            switch (self.kind) {
                .mouse_capture, .mouse_bubble => try self.grow(&self.listeners.mouse),
                .primary => try self.grow(&self.listeners.clicks),
                .auxiliary => try self.grow(&self.listeners.aux_clicks),
                .key_down => try self.grow(&self.listeners.keys),
            }
        }
    };
    for (std.enums.values(Kind)) |kind| {
        var storage = t.FailingAllocator.init(allocator, .{ .resize_fail_index = 0 });
        var app = try App.init(allocator, t.io);
        defer app.deinit();
        var w: Window = undefined;
        try w.init(&app);
        defer w.deinit();
        const reverse = kind == .mouse_bubble;
        {
            var scope = try w.begin();
            defer scope.deinit();
            var row = (try d.div(Window, storage.allocator())).id("target").sizeFull();
            const probe = Probe{ .kind = kind, .listeners = try row.interactivity().listeners() };
            const tail = Stamp{ .letter = 'B' };
            if (reverse) try probe.add(tail);
            try probe.add(probe);
            if (!reverse) try probe.add(tail);
            try w.render(row);
        }
        for (0..2) |round| {
            w.len = 0;
            if (kind == .key_down) {
                const node: dispatch.DispatchNodeId = @fromBackingInt(0);
                _ = try w.tree.dispatchKeyEvent(node, .{ .key_down = &.{ .keystroke = .{ .key = "a" } } });
                try w.interactions.checkCallbacks();
            } else {
                const which: input.MouseButton = if (kind == .auxiliary) .right else .left;
                try w.send(.{ .mouse_down = .{ .position = inside, .button = which } });
                try w.send(.{ .mouse_up = .{ .position = inside, .button = which } });
            }
            try t.expectEqualStrings(if (round == 0) "AB" else if (reverse) "NAB" else "ABN", w.trace[0..w.len]);
        }
    }
}

test "div first retained listener shares its allocation and keeps an independent lifetime" {
    const Probe = struct {
        drops: *usize,
        calls: *usize,
        owner: ?*d.Interactivity(Window),
        marker: u8 align(64) = 42,

        pub fn call(self: *const @This(), _: *const input.ClickEvent, _: *Window, _: *App) !void {
            if (self.owner) |owner| owner.deinit();
            // The call's temporary reference must keep the capture alive
            // even after releasing the last owning bundle from inside it.
            try t.expectEqual(0, self.drops.*);
            try t.expectEqual(42, self.marker);
            self.calls.* += 1;
        }
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    var app = try App.init(allocator, t.io);
    defer app.deinit();
    var w: Window = undefined;
    try w.init(&app);
    defer w.deinit();
    for ([_]bool{ false, true }) |reentrant| {
        var counted = t.FailingAllocator.init(allocator, .{ .fail_index = 1 });
        var drops: usize = 0;
        var calls: usize = 0;
        var item = d.Interactivity(Window).init(counted.allocator());
        _ = item.onClick(Probe{ .drops = &drops, .calls = &calls, .owner = if (reentrant) &item else null });
        try item.check();
        try t.expectEqual(1, counted.allocations);
        const click = item.bindings.?.clicks.items[0];
        if (reentrant) {
            try click.call(.{ &input.ClickEvent.default, &w, &app });
        } else {
            var held = click.clone();
            item.deinit();
            try t.expectEqual(0, drops);
            try held.call(.{ &input.ClickEvent.default, &w, &app });
            try t.expectEqual(0, drops);
            held.deinit();
        }
        try t.expectEqual(1, calls);
        try t.expectEqual(1, drops);
        try t.expectEqual(1, counted.deallocations);
    }
}

test "div first mouse listener uses one allocation and preserves capture destructor order" {
    const Probe = struct {
        sequence: *usize,
        digit: usize,
        pub fn call(_: *const @This(), _: anytype, _: *Window, _: *App) void {}
        pub fn deinit(self: *@This()) void {
            self.sequence.* = self.sequence.* * 10 + self.digit;
        }
    };
    for ([_]bool{ false, true }) |click_first| {
        var counted = t.FailingAllocator.init(allocator, .{ .fail_index = 2 });
        var drop_sequence: usize = 0;
        var item = d.Interactivity(Window).init(counted.allocator());
        const mouse = Probe{ .sequence = &drop_sequence, .digit = 1 };
        const click = Probe{ .sequence = &drop_sequence, .digit = 2 };
        if (click_first) {
            _ = item.onClick(click).onMouseMove(mouse);
        } else {
            _ = item.onMouseMove(mouse).onClick(click);
        }
        try item.check();
        try t.expectEqual(2, counted.allocations);
        item.deinit();
        try t.expectEqual(12, drop_sequence);
        try t.expectEqual(2, counted.deallocations);
    }
}

test "anonymous Div preserves cursor, window controls and inherited paint scopes around a canvas" {
    const W = @import("../window.zig").Window;
    var fixture: @import("../element_primitives/testing.zig").Fixture = undefined;
    try fixture.init(viewport, 1);
    defer fixture.deinit();
    const w = fixture.window;
    const Observe = struct {
        moves: usize = 0,
        paints: usize = 0,

        pub fn call(self: *@This(), _: *const input.MouseMoveEvent, _: *W, _: *App) void {
            self.moves += 1;
        }
        fn prepare(bounds: Bounds, _: *W, _: *App) Size {
            return bounds.size;
        }
        const Paint = struct {
            paints: *usize,
            pub fn call(self: *@This(), bounds: Bounds, size: Size, win: *W, _: *App) !void {
                try t.expectEqual(size, bounds.size);
                try t.expectEqual(Size.init(px(74), px(26)), size);
                try t.expectEqualStrings("Row", win.textStyle().font_family);
                try t.expectEqual(@as(f32, 0.5), win.elementOpacity());
                self.paints.* += 1;
            }
        };
    };
    var observed: Observe = .{};
    const canvas = try @import("../canvas.zig").canvas(W, allocator, Observe.prepare, Observe.Paint{ .paints = &observed.paints });
    const row = (try d.div(W, allocator)).w(px(74)).h(px(26)).fontFamily("Row").opacity(0.5)
        .onMouseMove(&observed).cursorPointer().windowControlArea(.drag);
    _ = try w.draw(row.child(canvas.sizeFull()));
    try t.expectEqual(1, observed.paints);
    try t.expectEqual(@as(f32, 1), w.elementOpacity());
    try t.expectEqual(0, w.text_style_stack.items.len);
    const previous = observed.moves;
    try w.pointer.dispatchMouseMove(inside);
    try t.expectEqual(previous + 1, observed.moves);
    try t.expectEqual(.pointing_hand, w.pointer.cursorStyle().?);
    try t.expectEqual(.drag, (try w.pointer.hitTestWindowControl(inside)).?);
    try w.pointer.dispatchMouseMove(outside);
    try t.expectEqual(previous + 1, observed.moves);
    try t.expectEqual(null, try w.pointer.hitTestWindowControl(outside));
}

test "built-in Div preserves frame checks, a borrowed layout and live child scopes" {
    const W = @import("../window.zig").Window;
    var fixture: @import("../element_primitives/testing.zig").Fixture = undefined;
    try fixture.init(viewport, 1);
    defer fixture.deinit();
    const w = fixture.window;
    const cx = &fixture.app;
    const rect = Bounds.init(.{}, viewport);
    var item = d.Interactivity(W).init(allocator);
    defer item.deinit();
    item.base_style = .{
        .display = .grid,
        .flex_shrink = 0.5,
        .padding = .{ .bottom = .from(px(2)) },
        .size = .{ .width = .from(px(88)) },
        .text = .{ .font_family = "Before" },
        .opacity = 0.5,
    };
    const Layout = struct {
        expected: styles.Style,
        pub fn call(self: *const @This(), actual: *const styles.Style, _: *W, _: *App) !W.LayoutId {
            try t.expect(self.expected.eql(actual.*));
            return error.LayoutObserved;
        }
    };
    const Prepare = struct {
        item: *d.Interactivity(W),
        pub fn call(self: *@This(), mode: styles.Display, offset: Point, box: ?p.Hitbox, win: *W, _: *App) !?p.Hitbox {
            try t.expectEqual(styles.Display.grid, mode);
            try t.expect(offset.isZero() and box == null);
            try t.expectEqualStrings("Before", win.textStyle().font_family);
            try t.expectEqual(@as(f32, 0.25), win.elementOpacity());
            self.item.base_style = .{};
            return error.PrepaintObserved;
        }
    };
    const Paint = struct {
        fn call(mode: styles.Display, win: *W, _: *App) !void {
            try t.expectEqual(styles.Display.flex, mode);
            try t.expectEqualStrings("After", win.textStyle().font_family);
            try t.expectEqual(@as(f32, 0.125), win.elementOpacity());
            return error.PaintObserved;
        }
    };
    const layout_probe = Layout{ .expected = item.base_style.resolve() };
    var probe = Prepare{ .item = &item };
    try t.expectError(error.NoFrame, item.requestLayoutRef(null, null, w, cx, &layout_probe));
    try t.expectError(error.NoFrame, item.prepaintDisplay(null, null, rect, viewport, w, cx, &probe));
    try t.expectError(error.NoFrame, item.paintDisplay(null, null, rect, null, w, cx, Paint.call));
    try w.element_states.beginFrame();
    defer w.element_states.endFrame() catch unreachable;
    item.fail(error.BuilderRejected);
    try t.expectError(error.BuilderRejected, item.requestLayoutRef(null, null, w, cx, &layout_probe));
    item.builder_error = null;
    try t.expectError(error.LayoutObserved, item.requestLayoutRef(null, null, w, cx, &layout_probe));
    try w.pushElementOpacity(0.5);
    defer w.popElementOpacity();
    try w.pushTextStyle(&.{ .font_family = "Inherited" });
    defer w.popTextStyle();
    try t.expectError(error.PrepaintObserved, item.prepaintDisplay(null, null, rect, viewport, w, cx, &probe));
    try t.expectEqualStrings("Inherited", w.textStyle().font_family);
    try t.expectEqual(@as(f32, 0.5), w.elementOpacity());
    item.hovered = true;
    item.base_style = .{ .display = .flex, .text = .{ .font_family = "After" }, .opacity = 0.25 };
    try t.expectError(error.PaintObserved, item.paintDisplay(null, null, rect, null, w, cx, Paint.call));
    try t.expect(item.hovered == null);
    try t.expectEqualStrings("Inherited", w.textStyle().font_family);
    try t.expectEqual(@as(f32, 0.5), w.elementOpacity());
}

test "built-in Div with an ID and no handlers still holds state for every child pass" {
    const W = @import("../window.zig").Window;
    var fixture: @import("../element_primitives/testing.zig").Fixture = undefined;
    try fixture.init(viewport, 1);
    defer fixture.deinit();
    const w = fixture.window;
    const cx = &fixture.app;
    try w.element_states.beginFrame();
    defer w.element_states.endFrame() catch unreachable;
    var id = try e.GlobalElementId.init(allocator, &.{.from("stateful")});
    defer id.deinit();
    var item = d.Interactivity(W).init(allocator);
    defer item.deinit();
    const Probe = struct {
        const Context = @This();
        item: *d.Interactivity(W),
        id: *const e.GlobalElementId,
        calls: usize = 0,

        fn observe(self: *@This(), win: *W, app: *App) !void {
            try t.expectError(error.StateInUse, self.item.computeStyle(self.id, null, win, app));
            self.calls += 1;
        }
        const Layout = struct {
            probe: *Context,
            pub fn call(self: *@This(), _: *const styles.Style, win: *W, app: *App) !W.LayoutId {
                try self.probe.observe(win, app);
                return error.LayoutObserved;
            }
        };
        const Prepare = struct {
            probe: *Context,
            pub fn call(self: *@This(), _: styles.Display, _: Point, box: ?p.Hitbox, win: *W, app: *App) !?p.Hitbox {
                try self.probe.observe(win, app);
                return box;
            }
        };
        pub fn call(self: *@This(), _: styles.Display, win: *W, app: *App) !void {
            try self.observe(win, app);
        }
    };
    var probe = Probe{ .item = &item, .id = &id };
    var request = Probe.Layout{ .probe = &probe };
    var before = Probe.Prepare{ .probe = &probe };
    try t.expectError(error.LayoutObserved, item.requestLayoutRef(&id, null, w, cx, &request));
    const rect = Bounds.init(.{}, viewport);
    const box = try item.prepaintDisplay(&id, null, rect, viewport, w, cx, &before);
    try t.expect(box == null and item.active == false);
    const previous_phase = w.phase;
    w.phase = .paint;
    defer w.phase = previous_phase;
    try item.paintDisplay(&id, null, rect, box, w, cx, &probe);
    try t.expectEqual(3, probe.calls);
    _ = try item.computeStyle(&id, null, w, cx);
}

test "anonymous built-in Div keeps child observers, debug bounds and mouse listeners" {
    const W = @import("../window.zig").Window;
    var fixture: @import("../element_primitives/testing.zig").Fixture = undefined;
    try fixture.init(viewport, 1);
    defer fixture.deinit();
    const w = fixture.window;
    const Observe = struct {
        calls: usize = 0,
        pub fn call(self: *@This(), children: []const Bounds, win: *W, _: *App) !void {
            try t.expectEqual(1, children.len);
            try t.expectEqual(px(48), children[0].size.width);
            try t.expectEqualStrings("Section", win.textStyle().font_family);
            try t.expectEqual(@as(f32, 0.5), win.elementOpacity());
            self.calls += 1;
        }
    };
    const Count = struct {
        presses: usize = 0,
        pub fn call(self: *@This(), _: *const input.MouseDownEvent, _: *W, _: *App) void {
            self.presses += 1;
        }
    };
    var observed = Observe{};
    var count = Count{};
    const control = (try d.div(W, allocator)).size(px(28)).onMouseDown(.left, &count);
    const group = (try d.div(W, allocator)).size(px(48)).debugSelector("observer").child(control);
    const parent = (try d.div(W, allocator)).sizeFull().fontFamily("Section").opacity(0.5).onChildrenPrepainted(&observed);
    _ = try w.draw(parent.child(group));
    try t.expectEqual(1, observed.calls);
    try t.expectEqual(px(48), w.debugBounds("observer").?.size.width);
    try t.expectEqual(1, w.pointer.recordedHitboxes().len);
    _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = .init(px(6), px(7)) } });
    try t.expectEqual(1, count.presses);
    if (@import("builtin").mode == .debug) {
        const parent_only = try w.draw((try d.div(W, allocator)).sizeFull().debugBelow());
        const quads = parent_only.quads.items.len;
        const nested = (try d.div(W, allocator)).sizeFull().debugBelow().child((try d.div(W, allocator)).size(px(64)));
        const both = try w.draw(nested);
        try t.expect(quads != 0 and both.quads.items.len > quads);
        try t.expect(!@import("../window.zig").DebugBelow.isActive(w));
        try t.expectEqual(0, w.interactions.debug_depth);
    }
}

test "clipped anonymous Div snapshots its border and scopes across child edits" {
    const W = @import("../window.zig").Window;
    const color = @import("../color.zig");
    var fixture: @import("../element_primitives/testing.zig").Fixture = undefined;
    try fixture.init(viewport, 1);
    defer fixture.deinit();
    const Body = struct {
        parent: *styles.StyleRefinement,
        fn prepare(_: Bounds, w: *W, _: *App) !Bounds {
            const clip = w.contentMask().bounds;
            try t.expectEqual(Bounds.init(.init(px(2), px(2)), .init(px(92), px(44))), clip);
            try t.expectEqualStrings("Heading", w.textStyle().font_family);
            return clip;
        }
        pub fn call(self: *@This(), bounds: Bounds, clip: Bounds, w: *W, _: *App) !void {
            try t.expectEqual(clip, w.contentMask().bounds);
            self.parent.* = .{};
            try t.expectEqualStrings("Heading", w.textStyle().font_family);
            try w.paintQuad(@import("../window.zig").fill(bounds, color.black()));
        }
    };
    var row = (try d.div(W, allocator)).w(px(96)).h(px(48)).overflowHidden().fontFamily("Heading")
        .bg(color.blue()).border2().borderColor(color.red());
    const canvas = try @import("../canvas.zig").canvas(W, allocator, Body.prepare, Body{ .parent = row.style() });
    const scene = try fixture.window.draw(row.child(canvas.sizeFull()));
    const quads = scene.quads.items;
    try t.expectEqual(6, quads.len);
    try t.expectEqual(color.blue(), quads[0].background.solid);
    try t.expectEqual(color.black(), quads[1].background.solid);
    for (quads[2..], [_][4]f32{ .{ 0, 0, 96, 2 }, .{ 0, 46, 96, 2 }, .{ 0, 2, 2, 44 }, .{ 94, 2, 2, 44 } }) |quad, edge| {
        try t.expectEqual(color.red(), quad.border_color);
        try t.expectEqual(color.red(), quad.background.solid);
        const rect = Bounds.init(.init(px(edge[0]), px(edge[1])), .init(px(edge[2]), px(edge[3])));
        try t.expectEqual(rect.scale(1), quad.content_mask.bounds);
    }
    try t.expectEqual(0, fixture.window.state.masks.items.len);
    try t.expectEqual(0, fixture.window.text_style_stack.items.len);
}

test "anonymous Div matches an eager interaction across child edits, cursor hitboxes and paint scopes" {
    const W = @import("../window.zig").Window;
    const color = @import("../color.zig");
    const Moment = enum { never, prepare, paint, cursor };
    const Probe = struct {
        const Context = @This();
        moment: Moment,
        eager: bool,
        parent: *d.Div(W) = undefined,
        patch: *styles.StyleRefinement = undefined,
        calls: usize = 0,

        fn promote(self: *Context) !void {
            const item = self.parent.interactivity();
            try t.expect(&item.base_style == self.patch);
            try t.expect(item.active == null and item.hovered == null);
            try t.expectEqual(@as(?f32, 0.5), item.base_style.opacity);
            item.base_style.opacity = 0.25;
            item.base_style.text.font_family = "After";
            // A selector installed during prepaint must be visible during
            // paint even though the Div started without an interaction.
            item.debug_selector = "promoted";
        }

        const Prepare = struct {
            probe: *Context,
            pub fn call(self: *@This(), bounds: Bounds, w: *W, _: *App) !Bounds {
                try t.expectEqualStrings("Before", w.textStyle().font_family);
                try t.expectEqual(@as(f32, 0.5), w.elementOpacity());
                if (self.probe.moment == .prepare) try self.probe.promote();
                self.probe.calls += 1;
                return bounds;
            }
        };
        const Paint = struct {
            probe: *Context,
            pub fn call(self: *@This(), bounds: Bounds, before: Bounds, w: *W, _: *App) !void {
                try t.expectEqual(before, bounds);
                if (self.probe.moment == .paint) try self.probe.promote();
                const changed = self.probe.moment == .prepare;
                try t.expectEqualStrings(if (changed) "After" else "Before", w.textStyle().font_family);
                try t.expectEqual(@as(f32, if (changed) 0.25 else 0.5), w.elementOpacity());
                try w.paintQuad(@import("../window.zig").fill(bounds, color.black()));
                self.probe.calls += 1;
            }
        };

        pub fn call(self: *Context, _: *W, _: *App) !e.Elements(W).AnyElement {
            var row = (try d.div(W, allocator)).w(px(96)).h(px(48)).fontFamily("Before").opacity(0.5)
                .overflowHidden().border2().borderColor(color.red()).bg(color.blue());
            self.patch = row.style();
            if (self.moment == .cursor) row = row.cursorPointer();
            if (self.eager) _ = row.interactivity();
            const canvas = try @import("../canvas.zig").canvas(W, allocator, Prepare{ .probe = self }, Paint{ .probe = self });
            var erased = try row.child(canvas.sizeFull()).intoAny();
            self.parent = (try erased.downcastMut(d.Div(W))).?;
            return erased;
        }
    };
    var fixture: @import("../element_primitives/testing.zig").Fixture = undefined;
    try fixture.init(viewport, 1);
    defer fixture.deinit();
    const w = fixture.window;
    for ([_]Moment{ .never, .prepare, .paint, .cursor }) |moment| {
        var eager = Probe{ .moment = moment, .eager = true };
        const reference = try w.render(&eager);
        try t.expectEqual(2, eager.calls);
        const expected = try allocator.dupe(@import("../scene.zig").Quad, reference.quads.items);
        defer allocator.free(expected);
        var candidate = Probe{ .moment = moment, .eager = false };
        const actual = try w.render(&candidate);
        try t.expectEqual(2, candidate.calls);
        try t.expect(expected.len > 1);
        try t.expectEqualDeep(expected, actual.quads.items);
        try t.expectEqual(moment == .prepare, w.debugBounds("promoted") != null);
        try t.expectEqual(@as(usize, @intFromBool(moment == .cursor)), w.pointer.recordedHitboxes().len);
        if (moment == .cursor) {
            try w.pointer.dispatchMouseMove(inside);
            try t.expectEqual(.pointing_hand, w.pointer.cursorStyle().?);
        }
        try t.expectEqual(0, w.state.masks.items.len);
        try t.expectEqual(0, w.text_style_stack.items.len);
        try t.expectEqual(@as(f32, 1), w.elementOpacity());
    }
}
