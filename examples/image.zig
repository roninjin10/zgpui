//! GPUI examples/image/image.rs at 8033604e6b36, ported under Apache-2.0.
const std = @import("std");
const gpui = @import("zgpui");
const media = @import("media/support.zig");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const div = gpui.div;
const px = gpui.px;
const rgb = gpui.rgb;

const fixtures = @import("media/fixtures.zig");
pub const options = fixtures.options;
const ImageShowcase = struct {
    fn create(_: *Window, cx: *gpui.App) !gpui.Entity(@This()) {
        return cx.create(ImageShowcase{});
    }

    fn container(a: std.mem.Allocator, comptime label: []const u8, src: anytype) !Div {
        var root = (try div(Window, a)).flex().flexCol().w(px(288)).gap4().child(label);
        errdefer root.deinit();
        return root.child((try gpui.img(Window, a, src)).size(px(256)));
    }
    fn automatic(a: std.mem.Allocator, src: []const u8, comptime axis: enum { width, height }) !Div {
        var root = (try div(Window, a)).flex().flexCol().child(if (axis == .width) "Auto Width" else "Auto Height");
        errdefer root.deinit();
        const image = try gpui.img(Window, a, src);
        return root.child(if (axis == .width) image.h(px(180)) else image.w(px(180)));
    }
    pub fn render(_: *ImageShowcase, _: *Window, cx: *gpui.Context(ImageShowcase)) !Div {
        const a = cx.app.allocator;
        var badge: [96]u8 = undefined;
        var remote: [96]u8 = undefined;
        const url = try fixtures.url(&remote, 0);
        var file = try gpui.ImageSource.fromPath(a, fixtures.local_path);
        defer file.deinit();
        var root = (try div(Window, a)).id("main").bg(gpui.white()).textColor(gpui.black()).overflowYScroll().p5().sizeFull();
        errdefer root.deinit();
        var contents = (try div(Window, a)).flex().flexCol().justifyCenter().itemsCenter().gap8();
        errdefer contents.deinit();
        contents = contents.child(try gpui.img(Window, a, try fixtures.url(&badge, 2)));
        {
            var row = (try div(Window, a)).flex().flexRow().justifyCenter().itemsCenter().gap8();
            errdefer row.deinit();
            row = row.child(try container(a, "Image loaded from a local file with EXIF orientation", file));
            row = row.child(try container(a, "Image loaded from a fixture-backed URL", url));
            contents = contents.child(row.child(try container(a, "Image loaded from an asset", "color.svg")));
        }
        {
            var row = (try div(Window, a)).flex().flexRow().gap8();
            errdefer row.deinit();
            row = row.child(try automatic(a, url, .width));
            contents = contents.child(row.child(try automatic(a, url, .height)));
        }
        var last = (try div(Window, a)).flex().flexCol().justifyCenter().itemsCenter().wFull().border1().borderColor(rgb(0xc0c0c0))
            .child("image with max width 100%");
        errdefer last.deinit();
        return root.child(contents.child(last.child((try gpui.img(Window, a, url)).maxWFull())));
    }
};
pub fn launch(cx: *gpui.App, headless: bool) !void {
    try fixtures.menu(cx, "Image");
    const clock = if (headless) try fixtures.testClock(cx) else null;
    const h = try cx.openWindow(.{
        .titlebar = .{ .title = .newStatic("Image Example") },
        .window_bounds = .{ .windowed = .init(media.point(200, 200), gpui.size(px(1100), px(600))) },
    }, ImageShowcase.create);
    if (!headless) return cx.activate(true);
    try fixtures.verify(cx);
    const host = try h.erase().resolve(cx);
    if (host.window.scene().quads.items.len == 0) return error.MissingImageShowcase;
    var local = try gpui.ImageSource.fromPath(cx.allocator, fixtures.local_path);
    defer local.deinit();
    var embedded = try gpui.ImageSource.from(cx.allocator, "color.svg");
    defer embedded.deinit();
    var buf: [96]u8 = undefined;
    var icon = try gpui.ImageSource.from(cx.allocator, try fixtures.url(&buf, 0));
    defer icon.deinit();
    var badge = try gpui.ImageSource.from(cx.allocator, try fixtures.url(&buf, 2));
    defer badge.deinit();
    const resources = [_]*const gpui.Resource{ &local.resource, &embedded.resource, &icon.resource, &badge.resource };
    for (resources) |item| try fixtures.manualRedraw(gpui.ImgResourceLoader, item, cx);
    try clock.?.run();
    for (resources) |item| {
        var result = try gpui.getAsset(gpui.ImgResourceLoader, item, cx) orelse return error.MissingImage;
        defer result.deinit();
        if (result != .ok) return error.ImageFailed;
    }
    try host.draw(true);
    if (host.window.scene().polychrome_sprites.items.len < 3) return error.MissingImages;
}
