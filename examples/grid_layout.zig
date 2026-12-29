//! Zig rewrite of crates/gpui/examples/grid_layout.rs from
//! zed-industries/gpui at 8033604e6b36, under Apache-2.0.
//! A container query selects a holy-grail grid or a narrow vertical stack.
const std = @import("std");
const gpui = @import("zgpui");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const px = gpui.px;

const HolyGrailExample = struct {
    fn make(_: *Window, cx: *gpui.App) !gpui.Entity(HolyGrailExample) {
        return cx.create(HolyGrailExample{});
    }

    fn block(a: std.mem.Allocator, color: gpui.Hsla, role: gpui.a11y.Role, id: []const u8) !Div {
        return (try gpui.div(Window, a)).id(id).role(role).sizeFull().bg(color)
            .border1().borderDashed().roundedMd().borderColor(gpui.white()).itemsCenter();
    }

    fn layout(size: gpui.Size(gpui.Pixels), _: *Window, cx: *gpui.App) !Div {
        const a = cx.allocator;
        const narrow = size.width.value < 400;
        var container = (try gpui.div(Window, a)).gap1().bg(gpui.rgb(0x505050)).shadowLg().sizeFull();
        errdefer container.deinit();
        container = if (narrow) container.flex().flexCol() else container.grid().gridCols(5).gridRows(5);

        var buf: [80]u8 = undefined;
        const title = try std.fmt.bufPrint(&buf, "Header — {f}", .{size.width});
        {
            var header = try block(a, gpui.white(), .header, "header");
            errdefer header.deinit();
            header = header.child(gpui.text(@src(), try gpui.SharedString.init(a, title)));
            container = container.child(if (narrow) header.h12().flexNone() else header.rowSpan(1).colSpanFull());
        }
        const toc = (try block(a, gpui.red(), .navigation, "toc")).child(gpui.text(@src(), "Table of contents"));
        container = container.child(if (narrow) toc.h20().flexNone() else toc.colSpan(1).h56());
        const content = (try block(a, gpui.green(), .main, "content")).child(gpui.text(@src(), "Content"));
        container = container.child(if (narrow) content.flex1() else content.colSpan(3).rowSpan(3));
        const ad = (try block(a, gpui.blue(), .complementary, "ad")).textColor(gpui.white()).child(gpui.text(@src(), "AD :("));
        container = container.child(if (narrow) ad.h20().flexNone() else ad.colSpan(1).rowSpan(3));
        const footer = (try block(a, gpui.black(), .footer, "footer")).textColor(gpui.white()).child(gpui.text(@src(), "Footer"));
        return container.child(if (narrow) footer.h12().flexNone() else footer.rowSpan(1).colSpanFull());
    }

    pub fn render(_: *HolyGrailExample, _: *Window, cx: *gpui.Context(HolyGrailExample)) !gpui.ContainerQuery(Window) {
        return gpui.containerQuery(Window, cx.app.allocator, layout);
    }
};

fn verify(w: *Window, narrow: bool) !void {
    const Rect = gpui.Bounds(gpui.ScaledPixels);
    var blocks: [5]?Rect = @splat(null);
    const colors = [_]gpui.Hsla{ gpui.white(), gpui.red(), gpui.green(), gpui.blue(), gpui.black() };
    for (w.scene().quads.items) |q| {
        for (colors, 0..) |color, i| {
            if (q.background.solid.eql(color) and q.border_style == .dashed) blocks[i] = q.bounds;
        }
    }
    for (blocks) |rect| if (rect == null) return error.MissingGridBlock;
    if (narrow) {
        for (1..blocks.len) |i| {
            if (blocks[i].?.left().value != blocks[0].?.left().value or
                blocks[i].?.top().value < blocks[i - 1].?.bottom().value) return error.ExpectedVerticalStack;
        }
    } else {
        if (blocks[1].?.right().value > blocks[2].?.left().value or
            blocks[2].?.right().value > blocks[3].?.left().value or
            blocks[2].?.size.width.value <= blocks[1].?.size.width.value or
            blocks[0].?.size.width.value != blocks[4].?.size.width.value) return error.ExpectedColumnSpans;
    }
}

/// Resize through both sides of the 400 px breakpoint in the virtual window.
pub fn launch(cx: *gpui.App, headless: bool) !void {
    const handle = try cx.openWindow(.{
        .window_bounds = .centered(null, gpui.size(px(500), px(500)), cx.platform().displayContext()),
    }, HolyGrailExample.make);
    cx.activate(true);
    if (!headless) return;
    const host = try handle.erase().resolve(cx);
    const w = host.window;
    try verify(w, false);
    for ([_]f32{ 399, 400, 300, 500 }) |width| {
        try w.resize(.init(px(width), px(500)), w.scaleFactor());
        try host.draw(true);
        try verify(w, width < 400);
    }
}

test "container query switches between columns and stack at 400 px" {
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
