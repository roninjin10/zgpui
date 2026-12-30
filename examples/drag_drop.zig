//! Zig rewrite of crates/gpui/examples/drag_drop.rs from zed-industries/gpui
//! at 8033604e6b36, under Apache-2.0. Each colored tile starts a typed local
//! drag with a separate translucent preview view centered on the pointer.
const std = @import("std");
const gpui = @import("zgpui");
const tabs = @import("tab_stop.zig");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const Point = gpui.Point(gpui.Pixels);
const px = gpui.px;
const colors = [_]gpui.Hsla{ gpui.blue(), gpui.red(), gpui.green() };
const labels = [_][]const u8{ "Item (0)", "Item (1)", "Item (2)" };

const DragInfo = struct {
    index: usize,
    color: gpui.Hsla,
    position: Point = .{},

    fn preview(info: *const DragInfo, position: Point, _: *Window, cx: *gpui.App) !gpui.Entity(DragInfo) {
        var copy = info.*;
        copy.position = position;
        return cx.create(copy);
    }

    pub fn render(self: *DragInfo, _: *Window, cx: *gpui.Context(DragInfo)) !Div {
        const a = cx.app.allocator;
        const size = gpui.size(px(120), px(50));
        var root = (try gpui.div(Window, a)).pl(self.position.x.sub(size.width.half())).pt(self.position.y.sub(size.height.half()));
        errdefer root.deinit();
        var buf: [32]u8 = undefined;
        const label = try std.fmt.bufPrint(&buf, "Item {d}", .{self.index});
        var tile = (try gpui.div(Window, a)).flex().justifyCenter().itemsCenter().w(size.width).h(size.height)
            .bg(self.color.opacity(0.5)).textColor(gpui.white()).textXs().shadowMd();
        errdefer tile.deinit();
        return root.child(tile.child(gpui.text(@src(), try gpui.SharedString.init(a, label))));
    }
};

const DragDrop = struct {
    drop_on: ?DragInfo = null,

    fn make(_: *Window, cx: *gpui.App) !gpui.Entity(DragDrop) {
        return cx.create(DragDrop{});
    }

    const Drop = struct {
        view: gpui.WeakEntity(DragDrop),

        pub fn deinit(self: *Drop) void {
            self.view.deinit();
        }

        pub fn call(self: *Drop, info: *const DragInfo, _: *Window, cx: *gpui.App) !void {
            var entity = try self.view.upgrade() orelse return;
            defer entity.deinit();
            var borrow = try entity.asMut(cx);
            defer borrow.deinit();
            borrow.getMut().drop_on = info.*;
        }
    };

    // A keyboard or accessibility activation can make the same drop without
    // a pointing device. A plain mouse click still only selects the source.
    const Activate = struct {
        destination: Drop,
        info: DragInfo,

        fn init(cx: *gpui.Context(DragDrop), info: DragInfo) Activate {
            return .{ .destination = .{ .view = cx.weakEntity() }, .info = info };
        }

        pub fn deinit(self: *Activate) void {
            self.destination.deinit();
        }

        pub fn call(self: *Activate, event: anytype, w: *Window, cx: *gpui.App) !void {
            if (@TypeOf(event) == *const gpui.ClickEvent and !event.isKeyboard()) return;
            try self.destination.call(&self.info, w, cx);
        }
    };

    fn sources(cx: *gpui.Context(DragDrop)) !Div {
        const a = cx.app.allocator;
        var row = (try gpui.div(Window, a)).wFull().mb10().justifyCenter().flex().flexRow().gap4().itemsCenter();
        errdefer row.deinit();
        for (colors, labels, 0..) |color, label, index| {
            const info = DragInfo{ .index = index, .color = color };
            const tile = (try gpui.div(Window, a)).id(.{ "item", index }).role(.button).ariaLabel(label)
                .ariaDescription("Drag to the drop target or press Enter to drop").focusable().tabStop(true)
                .size32().flex().justifyCenter().itemsCenter()
                .border2().borderColor(color).textColor(color).cursorMove()
                .focusVisible(gpui.styled(gpui.StyleRefinement{}).border4().bg(color.opacity(0.2)).finish())
                .hover(gpui.styled(gpui.StyleRefinement{}).bg(color.opacity(0.2)).finish()).child(label)
                .onClick(Activate.init(cx, info)).onA11yAction(.click, Activate.init(cx, info))
                .onDrag(info, DragInfo.preview);
            row = row.child(tile);
        }
        return row;
    }

    pub fn render(self: *DragDrop, _: *Window, cx: *gpui.Context(DragDrop)) !Div {
        const a = cx.app.allocator;
        var root = (try gpui.div(Window, a)).sizeFull().flex().flexCol().gap5().bg(gpui.white())
            .justifyCenter().itemsCenter().textColor(gpui.rgb(0x333333));
        errdefer root.deinit();
        root = root.child((try gpui.div(Window, a)).textXl().textCenter().child(gpui.text(@src(), "Drop & Drop")));
        root = root.child(try sources(cx));
        var target = (try gpui.div(Window, a)).id("drop-target").role(.status).ariaLabel("Drop items here")
            .w128().h32().flex().justifyCenter().itemsCenter().border3().borderColor(gpui.black());
        if (self.drop_on) |info| target = target.borderColor(info.color).bg(info.color.opacity(0.5)).ariaValue(labels[info.index]);
        return root.child(target.onDrop(DragInfo, Drop{ .view = cx.weakEntity() }).child("Drop items here"));
    }
};

/// Exercise the drag threshold, cancellation, preview, and all three drop colors.
pub fn launch(cx: *gpui.App, headless: bool) !void {
    try tabs.enableTraversal(cx);
    const handle = try cx.openWindow(.{
        .window_bounds = .centered(null, gpui.size(px(800), px(600)), cx.platform().displayContext()),
    }, DragDrop.make);
    cx.activate(true);
    if (!headless) return;
    const host = try handle.erase().resolve(cx);
    const w = host.window;
    w.pointer.setHovered(true);
    try tabs.press(w, "ctrl-tab");
    if (w.focusedId() != null) return error.StoleModifiedShortcut;
    for ([_]usize{ 0, 2, 0 }) |index| {
        try tabs.press(w, if (index == 2) "shift-tab" else "tab");
        try host.draw(true);
        try tabs.press(w, if (index == 2) "space" else "enter");
        const dropped = (try handle.read(cx)).drop_on orelse return error.KeyboardDrop;
        if (dropped.index != index) return error.WrongKeyboardTile;
    }
    const keyboard_drop = (try handle.read(cx)).drop_on.?;
    for ([_]usize{ 1, 0, 1, 2 }, 0..) |index, attempt| {
        const hits = w.pointer.recordedHitboxes();
        if (hits.len != 4) return error.MissingTile;
        const start = hits[index].bounds.center();
        const target = hits[3].bounds;
        const end = if (attempt == 0) gpui.point(px(5), px(5)) else target.center();
        _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = start } });
        _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = start.add(.init(px(1), px(0))), .pressed_button = .left } });
        if (w.pointer.hasActiveDrag()) return error.DragStartedTooSoon;
        _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = start.add(.init(px(12), px(8))), .pressed_button = .left } });
        const payload = w.pointer.activeDragValue() orelse return error.MissingDrag;
        if ((payload.get(DragInfo) orelse return error.WrongPayload).index != index) return error.WrongTile;
        _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = end, .pressed_button = .left } });
        try host.draw(true);
        for (w.scene().quads.items) |quad| {
            if (quad.background.solid.eql(colors[index].opacity(0.5)) and
                quad.bounds.size.eql(gpui.size(px(120), px(50)).scale(w.scaleFactor()))) break;
        } else return error.MissingPreview;
        _ = try w.dispatchEvent(&.{ .mouse_up = .{ .position = end } });
        try host.draw(true);
        if (w.pointer.hasActiveDrag()) return error.DragStillActive;
        const drop = (try handle.read(cx)).drop_on;
        if (attempt == 0) {
            if (!std.meta.eql(drop, @as(?DragInfo, keyboard_drop))) return error.AcceptedOutsideTarget;
        } else {
            if (drop == null or drop.?.index != index or !drop.?.color.eql(colors[index])) return error.IncorrectDrop;
            // GPUI paints the background before the children and the border
            // afterwards, potentially splitting the latter into four strips.
            var fill = false;
            var border = false;
            for (w.scene().quads.items) |quad| {
                if (!quad.bounds.eql(target.scale(w.scaleFactor()))) continue;
                fill = fill or quad.background.solid.eql(colors[index].opacity(0.5));
                border = border or quad.border_color.eql(colors[index]);
            }
            if (!fill or !border) return error.WrongDropStyle;
        }
    }
}

test "typed drag threshold, cancellation, keyboard activation and colored targets" {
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
