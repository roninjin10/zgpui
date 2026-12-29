//! Zig rewrite of crates/gpui/examples/scrollable.rs from
//! zed-industries/gpui at 8033604e6b36, under Apache-2.0.
//! Horizontal wheel input moves the inner region. Vertical input bubbles out.
const std = @import("std");
const gpui = @import("zgpui");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const px = gpui.px;

const Scrollable = struct {
    vertical: gpui.ScrollHandle,
    horizontal: gpui.ScrollHandle,

    fn init(a: std.mem.Allocator) !Scrollable {
        var vertical = try gpui.ScrollHandle.init(a);
        errdefer vertical.deinit();
        return .{ .vertical = vertical, .horizontal = try .init(a) };
    }

    fn make(_: *Window, cx: *gpui.App) !gpui.Entity(Scrollable) {
        var state = try init(cx.allocator);
        errdefer state.deinit();
        return cx.create(state);
    }

    pub fn deinit(self: *Scrollable) void {
        self.vertical.deinit();
        self.horizontal.deinit();
    }

    pub fn render(self: *Scrollable, _: *Window, cx: *gpui.Context(Scrollable)) !Div {
        const a = cx.app.allocator;
        var root = (try gpui.div(Window, a)).sizeFull().id("vertical").role(.scroll_view)
            .ariaLabel("Vertical scrolling").p4().overflowScroll().trackScroll(self.vertical).bg(gpui.white())
            .child(gpui.text(@src(), "Example for test 2 way scroll in nested layout"));
        errdefer root.deinit();
        var column = (try gpui.div(Window, a)).h(px(5000)).border1().borderColor(gpui.blue())
            .bg(gpui.blue().opacity(0.05)).p4();
        errdefer column.deinit();
        var horizontal = (try gpui.div(Window, a)).mb5().wFull().id("horizontal").role(.scroll_view)
            .ariaLabel("Horizontal scrolling").overflowScroll().trackScroll(self.horizontal);
        errdefer horizontal.deinit();
        const wide = (try gpui.div(Window, a)).id("wide-content").w(px(2000)).h(px(150)).bg(gpui.green().opacity(0.1))
            .hover(gpui.styled(gpui.StyleRefinement{}).bg(gpui.green().opacity(0.2)).finish())
            .border1().borderColor(gpui.green()).p4().child(gpui.text(@src(), "Scroll Horizontal"));
        return root.child(column.child(horizontal.child(wide)).child(gpui.text(@src(), "Scroll Vertical")));
    }
};

/// Open the two-axis scrolling example and verify wheel routing headlessly.
pub fn launch(cx: *gpui.App, headless: bool) !void {
    const handle = try cx.openWindow(.{
        .window_bounds = .centered(null, gpui.size(px(500), px(500)), cx.platform().displayContext()),
    }, Scrollable.make);
    cx.activate(true);
    if (!headless) return;
    const host = try handle.erase().resolve(cx);
    const w = host.window;
    w.pointer.setHovered(true);
    const state = try handle.read(cx);
    const x = state.horizontal;
    const y = state.vertical;
    if (x.maxOffset().x.value < 1500 or y.maxOffset().y.value < 4500) return error.MissingOverflow;
    const inside = x.bounds().center();
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = inside } });
    try host.draw(true);
    for (w.scene().quads.items) |quad| {
        if (quad.background.solid.eql(gpui.green().opacity(0.2))) break;
    } else return error.MissingScrollHover;
    _ = try w.dispatchEvent(&.{ .scroll = .{ .position = inside, .delta = .{ .pixels = .init(px(-125), px(0)) } } });
    try host.draw(true);
    if (x.offset().x.value != -125 or y.offset().y.value != 0) return error.HorizontalScroll;
    _ = try w.dispatchEvent(&.{ .scroll = .{ .position = inside, .delta = .{ .pixels = .init(px(0), px(-80)) } } });
    try host.draw(true);
    if (x.offset().x.value != -125 or y.offset().y.value != -80) return error.VerticalScroll;
    _ = try w.dispatchEvent(&.{ .scroll = .{ .position = w.viewportSize().center(), .delta = .{ .pixels = .init(px(0), px(-6000)) } } });
    try host.draw(true);
    if (y.offset().y.value != -y.maxOffset().y.value) return error.UnclampedScroll;
    _ = try w.dispatchEvent(&.{ .scroll = .{ .position = inside, .delta = .{ .pixels = .init(px(0), px(6000)) } } });
    try host.draw(true);
    if (y.offset().y.value != 0 or x.offset().x.value != -125) return error.LostNestedPosition;
}

test "failure creating the inner scroll handle releases the outer one" {
    const Fixture = struct {
        fn run(a: std.mem.Allocator) !void {
            var state = try Scrollable.init(a);
            defer state.deinit();
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Fixture.run, .{});
}

test "horizontal wheel stays inside and vertical wheel reaches the parent" {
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
