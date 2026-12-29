//! Zig rewrite of crates/gpui/examples/anchor.rs from zed-industries/gpui
//! at 8033604e6b36, under Apache-2.0. Hover the eight edge buttons to see
//! locally positioned, window-constrained deferred labels.
const std = @import("std");
const gpui = @import("zgpui");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const Point = gpui.Point(gpui.Pixels);
const px = gpui.px;
const button_size = gpui.size(px(120), px(65));
const Button = struct { label: []const u8, corner: ?gpui.Anchor };
const buttons = [_]Button{
    .{ .label = "TopLeft", .corner = .top_left },
    .{ .label = "TopCenter", .corner = .top_center },
    .{ .label = "TopRight", .corner = .top_right },
    .{ .label = "LeftCenter", .corner = .left_center },
    .{ .label = "Center", .corner = null },
    .{ .label = "RightCenter", .corner = .right_center },
    .{ .label = "BottomLeft", .corner = .bottom_left },
    .{ .label = "BottomCenter", .corner = .bottom_center },
    .{ .label = "BottomRight", .corner = .bottom_right },
};

/// The deferred child follows the button, so its local origin already
/// includes the button's height. Side anchors meet the opposite edge.
fn resolvedPosition(corner: gpui.Anchor, size: gpui.Size(gpui.Pixels)) Point {
    const x = size.width;
    const y = size.height;
    return switch (corner.otherSideAlong(.vertical)) {
        .top_left => .init(px(0), y.neg()),
        .top_center => .init(x.half(), y.neg()),
        .top_right => .init(x, y.neg()),
        .left_center => .init(x, y.half().neg()),
        .right_center => .init(px(0), y.half().neg()),
        .bottom_left => .{},
        .bottom_center => .init(x.half(), px(0)),
        .bottom_right => .init(x, px(0)),
    };
}

const AnchorDemo = struct {
    hovered_button: ?usize = null,
    const Context = gpui.Context(AnchorDemo);

    fn make(_: *Window, cx: *gpui.App) !gpui.Entity(AnchorDemo) {
        return cx.create(AnchorDemo{});
    }

    const Hover = struct {
        view: gpui.WeakEntity(AnchorDemo),
        index: usize,

        pub fn deinit(self: *Hover) void {
            self.view.deinit();
        }

        pub fn call(self: *Hover, over: bool, _: *Window, cx: *gpui.App) !void {
            var change = Change{ .index = self.index, .over = over };
            try self.view.update(cx, &change);
        }
    };

    const Change = struct {
        index: usize,
        over: bool,

        pub fn call(self: *Change, view: *AnchorDemo, cx: *Context) void {
            // A late exit from the previous button must not clear a new hover.
            if (self.over) {
                view.hovered_button = self.index;
            } else if (view.hovered_button == self.index) {
                view.hovered_button = null;
            }
            cx.notify();
        }
    };

    const TooltipAction = struct {
        view: gpui.WeakEntity(AnchorDemo),
        change: Change,

        pub fn deinit(self: *TooltipAction) void {
            self.view.deinit();
        }

        pub fn call(self: *TooltipAction, _: ?*const gpui.a11y.ActionData, _: *Window, cx: *gpui.App) !void {
            try self.view.update(cx, &self.change);
        }
    };

    fn cell(self: *AnchorDemo, cx: *Context, index: usize) !Div {
        const a = cx.app.allocator;
        const button = buttons[index];
        var container = (try gpui.div(Window, a)).relative();
        errdefer container.deinit();
        const face = (try gpui.div(Window, a)).relative().id(.{ "button", index })
            .w(button_size.width).h(button_size.height).flex().itemsCenter().justifyCenter().bg(gpui.white());
        const corner = button.corner orelse return container.child(face);
        container = container.child(face.role(.button).ariaLabel(button.label)
            .border1().roundedLg().borderColor(gpui.black())
            .hover(gpui.styled(gpui.StyleRefinement{}).bg(gpui.black()).textColor(gpui.white()).finish())
            .onA11yAction(.show_tooltip, TooltipAction{ .view = cx.weakEntity(), .change = .{ .index = index, .over = true } })
            .onA11yAction(.hide_tooltip, TooltipAction{ .view = cx.weakEntity(), .change = .{ .index = index, .over = false } })
            .onHover(Hover{ .view = cx.weakEntity(), .index = index }).child(button.label));
        if (self.hovered_button == index) {
            const label = (try gpui.div(Window, a)).id("anchor-label").role(.tooltip).ariaLabel(button.label)
                .py0p5().px2().bg(gpui.black().opacity(0.75)).textColor(gpui.white()).roundedSm()
                .shadowSm().minW(px(100)).textSm().child(button.label);
            const overlay = gpui.anchored(Window, a).anchor(corner).position(resolvedPosition(corner, button_size))
                .positionMode(.local).snapToWindow().child(label);
            container = container.child(try gpui.deferred(Window, overlay));
        }
        return container;
    }

    pub fn render(self: *AnchorDemo, _: *Window, cx: *Context) !Div {
        const a = cx.app.allocator;
        var root = (try gpui.div(Window, a)).flex().flexCol().sizeFull().itemsCenter().justifyCenter()
            .bg(gpui.white()).gap4().p10().child(gpui.text(@src(), "Popover with Anchor"));
        errdefer root.deinit();
        var grid = (try gpui.div(Window, a)).size128().grid().gridCols(3).gap6().relative();
        errdefer grid.deinit();
        for (0..buttons.len) |i| grid = grid.child(try self.cell(cx, i));
        return root.child(grid);
    }
};

/// Open the anchor grid. Sweep every real hitbox and the empty center in headless mode.
pub fn launch(cx: *gpui.App, headless: bool) !void {
    const handle = try cx.openWindow(.{
        .window_bounds = .centered(null, gpui.size(px(750), px(600)), cx.platform().displayContext()),
    }, AnchorDemo.make);
    cx.activate(true);
    if (!headless) return;
    const host = try handle.erase().resolve(cx);
    const w = host.window;
    w.pointer.setHovered(true);
    var positions: [buttons.len]Point = undefined;
    const hits = w.pointer.recordedHitboxes();
    if (hits.len != buttons.len - 1) return error.MissingAnchorButtons;
    for (buttons, 0..) |button, i| {
        if (button.corner == null) continue;
        positions[i] = hits[if (i < 4) i else i - 1].bounds.center();
    }
    positions[4] = .init(positions[1].x, positions[3].y);
    for ([_]usize{ 0, 1, 2, 5, 8, 7, 6, 3, 4 }) |i| {
        _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = positions[i] } });
        try host.draw(true);
        const hovered = (try handle.read(cx)).hovered_button;
        const count = w.rendered_frame.active_deferred_draws.items.len;
        if (buttons[i].corner == null) {
            if (hovered != null or count != 0) return error.HoverOnEmptyCell;
        } else {
            if (hovered != i or count != 1) return error.MissingAnchoredLabel;
            for (w.scene().quads.items) |quad| {
                if (!quad.background.solid.eql(gpui.black().opacity(0.75))) continue;
                const viewport = w.viewportSize().scale(w.scaleFactor());
                if (quad.bounds.left().value < 0 or quad.bounds.top().value < 0 or
                    quad.bounds.right().value > viewport.width.value or quad.bounds.bottom().value > viewport.height.value)
                    return error.LabelOutsideWindow;
                break;
            } else return error.UnpaintedAnchor;
        }
    }
    var callbacks = w.a11y.callbacks(null) orelse return error.MissingAccessibility;
    defer callbacks.deinit();
    var initial = try callbacks.activation();
    initial.deinit();
    try host.draw(true);
    const tree = w.a11y.nodes.completed orelse return error.MissingButtons;
    const target = for (tree.nodes) |entry| {
        if (entry.node.role == .button and std.mem.eql(u8, entry.node.label orelse "", "RightCenter")) break entry.id;
    } else return error.MissingAccessibleButton;
    for ([_]gpui.AccessibleAction{ .show_tooltip, .hide_tooltip }, [_]usize{ 1, 0 }) |action, count| {
        if (!w.a11y.handleA11yAction(.{ .target_node = target, .action = action }, .{ .window = w, .app = cx }))
            return error.UnhandledTooltipAction;
        try w.interactions.checkCallbacks();
        try host.draw(true);
        if (w.rendered_frame.active_deferred_draws.items.len != count) return error.TooltipActionFailed;
    }
}

test "all eight local offsets include the preceding button's height" {
    const expected = [_][2]f32{ .{ 0, 0 }, .{ 60, 0 }, .{ 120, 0 }, .{ 120, -32.5 }, .{ 0, 0 }, .{ 0, -32.5 }, .{ 0, -65 }, .{ 60, -65 }, .{ 120, -65 } };
    for (buttons, expected) |button, pair| {
        const corner = button.corner orelse continue;
        try std.testing.expectEqual(gpui.point(px(pair[0]), px(pair[1])), resolvedPosition(corner, button_size));
    }
}

test "eight local hover anchors, center gap and accessible tooltip actions" {
    const os = @import("builtin").os.tag;
    if (os != .macos and os != .windows) return error.SkipZigTest;
    const t = std.testing;
    try gpui.profiler.initThread(t.allocator, "headless-main", gpui.profiler.systemClock(t.io));
    defer gpui.profiler.deinitThread();
    var app = try gpui.gpui_platform.init(t.allocator, t.io, true, .{ .quit_mode = .last_window_closed });
    defer app.deinit();
    var job = @import("runner.zig").Launch(@This()){ .headless = true };
    try app.run(&job);
    try t.expect(job.started);
    try t.expectEqual(0, app.runtime.windows.count());
}
