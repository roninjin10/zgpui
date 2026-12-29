//! Zig rewrite under Apache-2.0 of zed-industries/gpui
//! crates/gpui/examples/window_positioning.rs at 8033604e6b36.
//! Compare requested and actual screen coordinates on every display.
const std = @import("std");
const gpui = @import("zgpui");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const px = gpui.px;
const Bounds = gpui.Bounds(gpui.Pixels);
const size = gpui.size(px(350), px(75));
const margin = px(150);

const Placement = struct {
    name: []const u8,
    x: enum { left, center, right },
    y: enum { top, center, bottom },
    color: gpui.Hsla,

    fn locate(self: Placement, screen: Bounds) Bounds {
        return .{ .origin = .{
            .x = switch (self.x) {
                .left => screen.left().add(margin),
                .center => screen.center().x.sub(size.center().x),
                .right => screen.right().sub(size.width).sub(margin),
            },
            .y = switch (self.y) {
                .top => screen.top().add(margin),
                .center => screen.center().y.sub(size.center().y),
                .bottom => screen.bottom().sub(size.height).sub(margin),
            },
        }, .size = size };
    }
};

const placements = [_]Placement{
    .{ .name = "Top Left", .x = .left, .y = .top, .color = gpui.red() },
    .{ .name = "Top Right", .x = .right, .y = .top, .color = gpui.red() },
    .{ .name = "Bottom Left", .x = .left, .y = .bottom, .color = gpui.blue() },
    .{ .name = "Bottom Right", .x = .right, .y = .bottom, .color = gpui.blue() },
    .{ .name = "Top Center", .x = .center, .y = .top, .color = gpui.black() },
    .{ .name = "Left Center", .x = .left, .y = .center, .color = gpui.black() },
    .{ .name = "Center", .x = .center, .y = .center, .color = gpui.black() },
    .{ .name = "Right Center", .x = .right, .y = .center, .color = gpui.black() },
    .{ .name = "Bottom Center", .x = .center, .y = .bottom, .color = gpui.black() },
};

fn describe(a: std.mem.Allocator, comptime fmt: []const u8, rect: Bounds) !gpui.SharedString {
    var buf: [256]u8 = undefined;
    return .init(a, try std.fmt.bufPrint(&buf, fmt, .{ rect.origin.x, rect.origin.y, rect.size.width, rect.size.height }));
}

const WindowContent = struct {
    placement: Placement,
    display: gpui.DisplayId,
    requested: Bounds,

    pub fn call(self: *const WindowContent, _: *Window, cx: *gpui.App) !gpui.Entity(WindowContent) {
        return cx.create(self.*);
    }

    pub fn render(self: *WindowContent, w: *Window, cx: *gpui.Context(WindowContent)) !Div {
        const a = cx.app.allocator;
        const actual = w.host.?.native.bounds();
        var buf: [64]u8 = undefined;
        const title = try std.fmt.bufPrint(&buf, "{s} {f}", .{ self.placement.name, self.display });
        var root = (try gpui.div(Window, a)).flex().flexCol().bg(self.placement.color).sizeFull().itemsCenter().textColor(gpui.white());
        errdefer root.deinit();
        root = root.child(gpui.text(@src(), try gpui.SharedString.init(a, title)));
        var details = (try gpui.div(Window, a)).flex().flexCol().textSm().itemsCenter().sizeFull();
        errdefer details.deinit();
        details = details.child(gpui.text(@src(), try describe(a, "origin: {f}, {f} size: {f}, {f}", self.requested)));
        details = details.child(gpui.text(@src(), try describe(a, "cx.bounds() origin: {f}, {f} size {f}, {f}", actual)));
        return root.child(details);
    }
};

fn openOnScreen(cx: *gpui.App, id: gpui.DisplayId, screen: Bounds, verify: bool) !void {
    for (placements) |placement| {
        const rect = placement.locate(screen);
        const content = WindowContent{ .placement = placement, .display = id, .requested = rect };
        const h = try cx.openWindow(.{
            .display_id = id,
            .window_bounds = .{ .windowed = rect },
            .titlebar = null,
            .kind = .pop_up,
            .window_background = .transparent,
            .focus = false,
            .show = true,
            .is_movable = false,
        }, &content);
        if (verify) {
            const host = try h.erase().resolve(cx);
            const opts = host.windowOptions();
            if (opts.display_id != id or opts.focus or !opts.show or opts.kind != .pop_up or opts.titlebar != null or opts.is_movable or
                !host.native.bounds().eql(rect) or host.window.scene().quads.items.len == 0) return error.IncorrectPopup;
        }
    }
}

/// Use two fixed virtual screens in headless mode, including a negative origin.
pub fn launch(cx: *gpui.App, headless: bool) !void {
    if (headless) {
        try openOnScreen(cx, .init(1), .{ .size = .init(px(1920), px(1080)) }, true);
        try openOnScreen(cx, .init(2), .init(.init(px(-1440), px(-200)), .init(px(1440), px(900))), true);
        const windows = try cx.windows(cx.allocator);
        defer cx.allocator.free(windows);
        if (windows.len != 18) return error.MissingPopup;
        const center = (try windows[15].resolve(cx)).native.bounds();
        if (!center.origin.eql(.init(px(-895), px(212.5)))) return error.IncorrectDisplayOffset;
    } else {
        for (cx.displays()) |screen| try openOnScreen(cx, screen.id(), screen.bounds(), false);
    }
    cx.activate(true);
}

test "popups keep the margin even on a screen narrower than the popup" {
    const screen = Bounds.init(.init(px(-300), px(20)), .init(px(300), px(200)));
    try std.testing.expect(placements[3].locate(screen).origin.eql(.init(px(-500), px(-5))));
}

test "all nine placements retain margins and symmetry across translated virtual screens" {
    var rng = std.Random.DefaultPrng.init(0x8033604e);
    const random = rng.random();
    for (0..512) |_| {
        const x: f32 = @floatFromInt(random.intRangeAtMost(i32, -8192, 8192));
        const y: f32 = @floatFromInt(random.intRangeAtMost(i32, -8192, 8192));
        const width: f32 = @floatFromInt(random.intRangeAtMost(u32, 1, 8192));
        const height: f32 = @floatFromInt(random.intRangeAtMost(u32, 1, 8192));
        const screen = Bounds.init(.init(px(x), px(y)), .init(px(width), px(height)));
        const left = x + 150;
        const right = x + width - 500;
        const top = y + 150;
        const bottom = y + height - 225;
        const mid_x = (left + right) / 2;
        const mid_y = (top + bottom) / 2;
        const columns = [_]f32{ left, right, left, right, mid_x, left, mid_x, right, mid_x };
        const rows = [_]f32{ top, top, bottom, bottom, top, mid_y, mid_y, mid_y, bottom };
        for (placements, columns, rows) |placement, column, row| {
            const rect = placement.locate(screen);
            try std.testing.expect(rect.origin.eql(.init(px(column), px(row))) and rect.size.eql(size));
        }
    }
}
