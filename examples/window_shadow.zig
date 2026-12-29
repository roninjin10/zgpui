//! Zig rewrite under Apache-2.0 of zed-industries/gpui
//! crates/gpui/examples/window_shadow.rs at 8033604e6b36.
//! Client decorations with tiled-edge suppression and native move/resize.
const std = @import("std");
const gpui = @import("zgpui");
const App = gpui.App;
const Window = gpui.Window;
const Div = gpui.Div(Window);
const px = gpui.px;
const Point = gpui.Point(gpui.Pixels);
const Size = gpui.Size(gpui.Pixels);
const Bounds = gpui.Bounds(gpui.Pixels);
const Edge = gpui.ResizeEdge;
const inset = px(10);
const rounding = px(10);
const size = gpui.size(px(600), px(600));
const outer_shadow = [_]gpui.BoxShadow{gpui.BoxShadow.init(px(0), px(0), gpui.hsla(0, 0, 0, 0.4)).blurRadius(px(5))};
const inner_shadow = [_]gpui.BoxShadow{gpui.BoxShadow.init(px(0), px(0), gpui.black()).blurRadius(px(20))};

fn resizeEdge(p: Point, margin: gpui.Pixels, extent: Size) ?Edge {
    const left = p.x.value < margin.value;
    const right = p.x.value > extent.width.value - margin.value;
    if (p.y.value < margin.value) return if (left) .top_left else if (right) .top_right else .top;
    if (p.y.value > extent.height.value - margin.value) return if (left) .bottom_left else if (right) .bottom_right else .bottom;
    return if (left) .left else if (right) .right else null;
}

fn cursorFor(edge: Edge) gpui.CursorStyle {
    return switch (edge) {
        .top, .bottom => .resize_up_down,
        .left, .right => .resize_left_right,
        .top_left, .bottom_right => .resize_up_left_down_right,
        .top_right, .bottom_left => .resize_up_right_down_left,
    };
}

fn windowSize(w: *Window) Size {
    return w.host.?.native.windowBounds().getBounds().size;
}

fn prepare(_: Bounds, w: *Window, _: *App) !Window.Hitbox {
    return w.insertHitbox(.{ .size = windowSize(w) }, .normal);
}

fn paint(_: Bounds, hitbox: Window.Hitbox, w: *Window, _: *App) !void {
    const edge = resizeEdge(w.mousePosition(), inset, windowSize(w)) orelse return;
    try w.pointer.setCursorStyle(cursorFor(edge), hitbox);
}

fn updateCursor(_: *const gpui.MouseMoveEvent, w: *Window, _: *App) void {
    w.refresh();
}

fn inside(_: *const gpui.MouseMoveEvent, w: *Window, _: *App) void {
    w.pointer.stopPropagation();
}

// A virtual compositor supplies tiling and records the requests that the
// headless platform window accepts without performing a desktop operation.
const Fixture = struct {
    decorations: gpui.Decorations = .{ .client = .{ .tiling = .{} } },
    resize: ?Edge = null,
    moves: usize = 0,
    menu: ?Point = null,
};

fn move(w: *Window, cx: *App) !void {
    if (cx.hasGlobal(Fixture)) (try cx.globalMut(Fixture)).moves += 1;
    w.host.?.native.startWindowMove();
}

fn backdropDown(e: *const gpui.MouseDownEvent, w: *Window, cx: *App) !void {
    const edge = resizeEdge(e.position, inset, windowSize(w)) orelse return move(w, cx);
    if (cx.hasGlobal(Fixture)) (try cx.globalMut(Fixture)).resize = edge;
    w.host.?.native.startWindowResize(edge);
}

fn titleDown(_: *const gpui.MouseDownEvent, w: *Window, cx: *App) !void {
    w.pointer.stopPropagation();
    try move(w, cx);
}

fn titleClick(e: *const gpui.ClickEvent, w: *Window, cx: *App) !void {
    if (!e.isRightClick()) return;
    if (cx.hasGlobal(Fixture)) (try cx.globalMut(Fixture)).menu = e.position();
    w.host.?.native.showWindowMenu(e.position());
}

fn corners(element: Div, tiling: gpui.Tiling) Div {
    var result = element;
    if (!tiling.top and !tiling.right) result = result.roundedTr(rounding);
    if (!tiling.top and !tiling.left) result = result.roundedTl(rounding);
    return result;
}

fn panel(a: std.mem.Allocator, client: bool) !Div {
    var row = (try gpui.div(Window, a)).wFull().flex().flexRow().justifyAround();
    errdefer row.deinit();
    var card = (try gpui.div(Window, a)).flex().bg(gpui.white()).size(px(300)).justifyCenter().itemsCenter()
        .shadowLg().border1().borderColor(gpui.rgb(0x0000ff)).textXl().textColor(gpui.white());
    errdefer card.deinit();
    var title = (try gpui.div(Window, a)).id("hello").w(px(200)).h(px(100)).bg(gpui.green()).shadow(&inner_shadow);
    if (client) title = title.role(.title_bar).onMouseDown(.left, titleDown).onAuxClick(titleClick)
        .textColor(gpui.black()).child(gpui.text(@src(), "this is the custom titlebar"));
    return row.child(card.child(title));
}

const WindowShadow = struct {
    fn make(_: *Window, cx: *App) !gpui.Entity(WindowShadow) {
        return cx.create(WindowShadow{});
    }

    pub fn render(_: *WindowShadow, w: *Window, cx: *gpui.Context(WindowShadow)) !Div {
        const a = cx.app.allocator;
        // The host refreshes when the platform reports appearance changes.
        const decorations = if (cx.app.tryGlobal(Fixture)) |fixture| fixture.decorations else w.host.?.native.windowDecorations();
        if (w.clientInset() == null or !w.clientInset().?.eql(inset)) w.setClientInset(inset);
        var root = (try gpui.div(Window, a)).id("window-backdrop").bg(gpui.transparentBlack()).sizeFull();
        errdefer root.deinit();
        var content = (try gpui.div(Window, a)).cursor(.arrow).onMouseMove(inside)
            .bg(gpui.rgb(0xccccff)).sizeFull().flex().flexCol().justifyAround();
        errdefer content.deinit();
        if (decorations == .client) {
            const tiling = decorations.client.tiling;
            root = corners(root, tiling).child((try gpui.canvas(Window, a, prepare, paint)).sizeFull().absolute())
                .onMouseMove(updateCursor).onMouseDown(.left, backdropDown);
            content = corners(content, tiling).borderColor(gpui.rgb(0x808080));
            if (!tiling.top) {
                root = root.pt(inset);
                content = content.borderT(px(1));
            }
            if (!tiling.bottom) {
                root = root.pb(inset);
                content = content.borderB(px(1));
            }
            if (!tiling.left) {
                root = root.pl(inset);
                content = content.borderL(px(1));
            }
            if (!tiling.right) {
                root = root.pr(inset);
                content = content.borderR(px(1));
            }
            if (!tiling.isTiled()) content = content.shadow(&outer_shadow);
        }
        return root.child(content.child(try panel(a, decorations == .client)));
    }
};

fn exercise(cx: *App, handle: gpui.AnyWindowHandle) !void {
    const host = try handle.resolve(cx);
    const w = host.window;
    if (w.scene().shadows.items.len != 4 or !w.clientInset().?.eql(inset)) return error.MissingShadows;
    const fixture = try cx.globalMut(Fixture);
    const targets = [_]struct { x: f32, y: f32, edge: Edge }{
        .{ .x = 1, .y = 1, .edge = .top_left },         .{ .x = 300, .y = 1, .edge = .top },
        .{ .x = 599, .y = 1, .edge = .top_right },      .{ .x = 599, .y = 300, .edge = .right },
        .{ .x = 599, .y = 599, .edge = .bottom_right }, .{ .x = 300, .y = 599, .edge = .bottom },
        .{ .x = 1, .y = 599, .edge = .bottom_left },    .{ .x = 1, .y = 300, .edge = .left },
    };
    for (targets) |target| {
        const p = Point.init(px(target.x), px(target.y));
        _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = p } });
        try host.draw(true);
        if (w.pointer.cursorStyle() != cursorFor(target.edge)) return error.IncorrectCursor;
        _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = p } });
        _ = try w.dispatchEvent(&.{ .mouse_up = .{ .position = p } });
        if (fixture.resize != target.edge) return error.IncorrectResizeEdge;
    }
    const center = size.center();
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = center } });
    for ([_]gpui.MouseButton{ .left, .right }) |button| {
        _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = center, .button = button } });
        _ = try w.dispatchEvent(&.{ .mouse_up = .{ .position = center, .button = button } });
    }
    if (fixture.moves != 1 or fixture.menu == null or !fixture.menu.?.eql(center)) return error.TitlebarInteractionFailed;
    fixture.decorations = .{ .client = .{ .tiling = .{ .left = true } } };
    try host.draw(true);
    if (w.scene().shadows.items.len != 3) return error.TiledShadow;
    fixture.decorations = .server;
    try host.draw(true);
    if (w.scene().shadows.items.len != 3) return error.ServerShadow;
    fixture.decorations = .{ .client = .{ .tiling = .{} } };
    try host.draw(true);
}

/// Request client decorations, respecting the actual compositor result.
pub fn launch(cx: *gpui.App, headless: bool) !void {
    if (headless) try cx.setGlobal(Fixture{});
    const handle = try cx.openWindow(.{
        .window_bounds = if (headless) .{ .windowed = .{ .size = size } } else .centered(null, size, cx.platform().displayContext()),
        .window_background = .@"opaque",
        .window_decorations = .client,
    }, WindowShadow.make);
    cx.activate(true);
    if (headless) try exercise(cx, handle.erase());
}

test "resize uses strict comparisons and gives the top-left corner precedence on tiny windows" {
    try std.testing.expect(resizeEdge(.init(px(10), px(590)), inset, size) == null);
    try std.testing.expectEqual(Edge.top_left, resizeEdge(.init(px(4), px(4)), inset, .init(px(5), px(5))).?);
}
