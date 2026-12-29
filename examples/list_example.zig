//! Zig rewrite of crates/gpui/examples/list_example.rs from
//! zed-industries/gpui at 8033604e6b36, under Apache-2.0.
//! The thumb deliberately uses the raw fraction, so a bottom-alignment
//! regression remains visible instead of being hidden by a clamp.
const std = @import("std");
const gpui = @import("zgpui");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const ListState = gpui.ListState(Window);
const px = gpui.px;
const count = 40;
const scrollbar_width = px(12);

const Metrics = struct {
    current: f32,
    maximum: f32,
    fraction: f32,
    thumb_height: f32,
    thumb_top: f32,

    fn init(current: f32, maximum: f32, viewport: f32) Metrics {
        const fraction = if (maximum > 0) current / maximum else 0;
        const total = viewport + maximum;
        const height = if (total > 0) @max(30, viewport * viewport / total) else 30;
        return .{
            .current = current,
            .maximum = maximum,
            .fraction = fraction,
            .thumb_height = height,
            .thumb_top = (viewport - height) * fraction,
        };
    }

    fn measure(list: ListState) Metrics {
        return init(-list.scrollPxOffsetForScrollbar().y.value, list.maxOffsetForScrollbar().y.value, list.viewportBounds().size.height.value);
    }

    fn bugDetected(self: Metrics) bool {
        return self.fraction > 1;
    }

    fn readout(self: Metrics, a: std.mem.Allocator) !Div {
        var info = (try gpui.div(Window, a)).id("metrics").role(.status).textSm().flex().flexCol().gap1();
        errdefer info.deinit();
        var buf: [200]u8 = undefined;
        const summary = try std.fmt.bufPrint(&buf, "offset: {d:.0} / max: {d:.0} | fraction: {d:.3}", .{ self.current, self.maximum, self.fraction });
        info = info.child(gpui.text(@src(), try gpui.SharedString.init(a, summary)));
        const message = if (self.bugDetected())
            try std.fmt.bufPrint(&buf, "BUG: fraction is {d:.3} (> 1.0) — thumb is off-track!", .{self.fraction})
        else
            "OK: fraction <= 1.0 — thumb is within track.";
        var status = (try gpui.div(Window, a)).textColor(gpui.rgb(if (self.bugDetected()) 0xcc0000 else 0x008800));
        errdefer status.deinit();
        return info.child(status.child(gpui.text(@src(), try gpui.SharedString.init(a, message))));
    }

    fn scrollbar(self: Metrics, a: std.mem.Allocator) !Div {
        var track = (try gpui.div(Window, a)).id("scrollbar").role(.scroll_bar).ariaOrientation(.vertical)
            .ariaMinNumericValue(0).ariaMaxNumericValue(self.maximum).ariaNumericValue(self.current)
            .w(scrollbar_width).hFull().flexShrink0().bg(gpui.rgb(0xe0e0e0)).relative();
        errdefer track.deinit();
        return track.child((try gpui.div(Window, a)).absolute().top(px(self.thumb_top)).wFull().h(px(self.thumb_height))
            .bg(gpui.rgb(if (self.bugDetected()) 0xcc0000 else 0x888888)).roundedSm());
    }
};

const BottomListDemo = struct {
    list_state: ListState,

    fn make(_: *Window, cx: *gpui.App) !gpui.Entity(BottomListDemo) {
        var list = (try ListState.init(cx.allocator, count, .bottom, px(500))).measureAll();
        errdefer list.deinit();
        return cx.create(BottomListDemo{ .list_state = list });
    }

    pub fn deinit(self: *BottomListDemo) void {
        self.list_state.deinit();
    }

    fn row(index: usize, _: *Window, cx: *gpui.App) !Div {
        const a = cx.allocator;
        const height = px(@floatFromInt(30 + (index % 5) * 10));
        var buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "Item {d}", .{index});
        var item = (try gpui.div(Window, a)).id(index).role(.list_item).ariaPositionInSet(index + 1).ariaSizeOfSet(count)
            .h(height).wFull().flex().itemsCenter().px3().borderB1().borderColor(gpui.rgb(0xeeeeee))
            .bg(gpui.rgb(if (index % 2 == 0) 0xfafafa else 0xffffff)).textSm();
        errdefer item.deinit();
        return item.child(gpui.text(@src(), try gpui.SharedString.init(a, name)));
    }

    // Rebuild the readout once when first layout or resizing changes the
    // measured viewport. A zero-height viewport can be a stable result.
    const TrackViewport = struct {
        height: gpui.Pixels,

        pub fn call(self: *TrackViewport, bounds: []const gpui.Bounds(gpui.Pixels), w: *Window, _: *gpui.App) void {
            if (bounds.len > 0 and bounds[0].size.height.value != self.height.value) w.requestAnimationFrame();
        }
    };

    pub fn render(self: *BottomListDemo, _: *Window, cx: *gpui.Context(BottomListDemo)) !Div {
        const a = cx.app.allocator;
        const metrics = Metrics.measure(self.list_state);
        var root = (try gpui.div(Window, a)).sizeFull().bg(gpui.white()).flex().flexCol().p4().gap2();
        errdefer root.deinit();
        root = root.child(try metrics.readout(a));
        var body = (try gpui.div(Window, a)).id("entries").role(.list).ariaLabel("Bottom-aligned items")
            .onChildrenPrepainted(TrackViewport{ .height = self.list_state.viewportBounds().size.height })
            .flex1().flex().flexRow().overflowHidden().border1().borderColor(gpui.rgb(0xcccccc)).roundedSm();
        errdefer body.deinit();
        body = body.child((try gpui.list(Window, self.list_state, row)).flex1());
        return root.child(body.child(try metrics.scrollbar(a)));
    }
};

/// Verify both scroll boundaries and intermediate variable-height rows.
pub fn launch(cx: *gpui.App, headless: bool) !void {
    const handle = try cx.openWindow(.{
        .focus = true,
        .window_bounds = .centered(null, gpui.size(px(400), px(500)), cx.platform().displayContext()),
    }, BottomListDemo.make);
    cx.activate(true);
    if (!headless) return;
    const host = try handle.erase().resolve(cx);
    const w = host.window;
    const list = (try handle.read(cx)).list_state;
    try host.draw(true);
    const viewport = list.viewportBounds();
    const start = Metrics.measure(list);
    if (start.fraction != 1 or start.maximum + viewport.size.height.value != 2000) return error.BottomAlignment;
    for ([_]f32{ 125, 3000, -5000 }, [_]f32{ start.maximum - 125, 0, start.maximum }) |dy, expected| {
        _ = try w.dispatchEvent(&.{ .scroll = .{ .position = viewport.center(), .delta = .{ .pixels = .init(px(0), px(dy)) } } });
        try host.draw(true);
        const metrics = Metrics.measure(list);
        if (metrics.current != expected or metrics.bugDetected()) return error.IncorrectThumbPosition;
        if (expected == 0) {
            for (0..5) |i| {
                const bounds = list.boundsForItem(i) orelse return error.UnmeasuredRow;
                if (bounds.size.height.value != @as(f32, @floatFromInt(30 + 10 * i))) return error.IncorrectRowHeight;
            }
        }
    }
    try w.resize(.init(px(400), px(350)), w.scaleFactor());
    try host.draw(true);
    try host.draw(true);
    const resized = Metrics.measure(list);
    if (resized.fraction != 1 or resized.maximum <= start.maximum) return error.LostBottomAfterResize;
    const bottom = list.viewportBounds().bottom().scale(w.scaleFactor()).value;
    for (w.scene().quads.items) |quad| {
        if (!quad.background.solid.eql(gpui.Hsla.from(gpui.rgb(0x888888)))) continue;
        if (@abs(quad.bounds.bottom().value - bottom) > 1) return error.ThumbOutsideTrack;
        break;
    } else return error.MissingThumb;
}

test "minimum thumb and deliberately unclamped diagnostic fraction" {
    const empty = Metrics.init(0, 0, 0);
    try std.testing.expectEqual(0, empty.fraction);
    try std.testing.expectEqual(30, empty.thumb_height);
    const overflow = Metrics.init(250, 200, 100);
    try std.testing.expect(overflow.bugDetected());
    try std.testing.expect(overflow.thumb_top + overflow.thumb_height > 100);
    try std.testing.expectEqual(30, Metrics.init(100, 10000, 50).thumb_height);
}

test "measure every row, scroll both ways and keep the bottom on resize" {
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
