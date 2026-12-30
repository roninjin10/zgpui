//! End-to-end AppKit integration for the native platform. A separate test
//! process keeps NSApplication and the main run loop out of other fixtures.
//! The NSWindow is never ordered on screen or made the key window.
const std = @import("std");
const t = std.testing;
const app = @import("app.zig");
const ax = @import("a11y.zig");
const Window = @import("window.zig").Window;
const div = @import("div.zig");
const px = @import("geometry.zig").px;
const n = @import("macos_window/native.zig");
const title = "GPUI native 測試";
const label = "Activate hidden button";

const Surface = struct {
    pressed: usize = 0,

    fn build(w: *Window, cx: *app.App) !@import("entity.zig").Entity(Surface) {
        try w.setWindowTitle(title);
        return cx.create(Surface{});
    }

    fn press(_: ?*const ax.ActionData, w: *Window, cx: *app.App) !void {
        (try cx.globalMut(Surface)).pressed += 1;
        w.refresh();
    }

    pub fn render(_: *Surface, w: *Window, cx: *app.Context(Surface)) !div.Div(Window) {
        const color = @import("color.zig");
        const fill = if (cx.app.global(Surface).pressed == 0) color.red() else color.blue();
        return (try div.div(Window, w.allocator)).size(px(64)).bg(fill).id("action").role(.button).ariaLabel(label).onA11yAction(.click, press);
    }
};

fn pixel(w: *Window, expected: [4]u8) !void {
    var frame = try w.host.?.native.renderToImage(w.scene());
    defer frame.deinit();
    const width = frame.dimensions.width.value;
    try t.expect(width > 8 and frame.dimensions.height.value > 8);
    const offset: usize = @intCast((8 * width + 8) * 4);
    try t.expectEqualSlices(u8, &expected, frame.data[offset..][0..4]);
}

fn button(obj: n.Id, depth: usize) ?n.Id {
    if (depth == 0) return null;
    if (std.mem.eql(u8, label, n.bytes(n.get(obj, "accessibilityLabel")))) return obj;
    const children = n.get(obj, "accessibilityChildren") orelse return null;
    for (0..n.count(children)) |index| {
        if (button(n.item(children, index), depth - 1)) |item| return item;
    }
    return null;
}

test "AppKit native integration renders Metal, handles accessibility actions and invalidates closed handles" {
    const pool = n.pool.init();
    defer pool.deinit();
    const profiler = @import("profiler.zig");
    try profiler.initThread(t.allocator, "appkit-main", profiler.systemClock(t.io));
    defer profiler.deinitThread();
    var application = try @import("gpui_platform.zig").application(t.allocator, t.io);
    defer application.deinit();
    application.setQuitMode(.explicit);
    const cx = application.runtime.appContext();
    try cx.setGlobal(Surface{});
    const handle = try cx.openWindow(.{
        .show = false,
        .focus = false,
        .window_bounds = .{ .windowed = .{ .size = .init(px(480), px(320)) } },
    }, Surface.build);
    const w = application.runtime.lookup(handle.id).?.window;
    const view = (try w.nativeWindowHandle()).app_kit;
    const win = n.get(view, "window") orelse return error.DetachedView;
    try t.expect(!n.yes(win, "isVisible") and !n.yes(win, "isKeyWindow"));
    try t.expectEqualStrings(title, n.bytes(n.get(win, "title")));
    try t.expect((try w.nativeDisplayHandle()) == .app_kit);
    try t.expectEqual(handle.id, w.windowHandle().?.id);
    try pixel(w, .{ 0, 0, 255, 255 });
    // Query native NSAccessibility selectors without talking to the system
    // accessibility service or requesting accessibility permissions.
    _ = n.get(view, "accessibilityChildren");
    const layer = n.get(view, "layer") orelse return error.MissingLayer;
    n.send(void, view, "displayLayer:", .{layer});
    try application.check();
    try t.expect(w.isA11yActive());
    const item = n.retain(button(view, 8) orelse return error.NoButton);
    defer n.release(item);
    try t.expectEqualStrings("AXButton", n.bytes(n.get(item, "accessibilityRole")));
    const previous = w.generation;
    try t.expect(n.yes(item, "accessibilityPerformPress"));
    n.send(void, view, "displayLayer:", .{layer});
    try application.check();
    try t.expectEqual(1, cx.global(Surface).pressed);
    // A hidden window receives no system display ticks and the default
    // inactive frame interval may defer a redraw after action delivery.
    const deadline = std.Io.Timestamp.now(t.io, .awake).addDuration(.fromSeconds(2));
    while (w.generation == previous) {
        if (std.Io.Timestamp.now(t.io, .awake).nanoseconds >= deadline.nanoseconds) return error.NoRedraw;
        try t.io.sleep(.fromMilliseconds(8), .awake);
        n.send(void, view, "displayLayer:", .{layer});
        try application.check();
    }
    try pixel(w, .{ 255, 0, 0, 255 });
    try t.expect(!n.yes(win, "isVisible"));
    var wake = try w.host.?.native.frameWaker();
    defer if (wake) |*value| value.deinit();
    // The display notification schedules main-queue work. Close without
    // pumping the run loop. No app-owned callback may survive shutdown.
    n.send(void, win, "windowDidChangeScreen:", .{n.nil});
    w.removeWindow();
    try t.expect(!handle.isOpen(cx));
    try t.expectError(error.WindowClosed, handle.read(cx));
    try t.expect(!n.yes(item, "accessibilityPerformPress"));
    if (wake) |value| try value.invoke(.{});
    try application.check();
}
