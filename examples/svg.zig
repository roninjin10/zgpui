//! GPUI examples/svg.rs at 8033604e6b36, ported under Apache-2.0.
const std = @import("std");
const gpui = @import("zgpui");
const media = @import("media/support.zig");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const div = gpui.div;
const px = gpui.px;
const rgb = gpui.rgb;

pub const options = @import("media/source.zig").options;
const colors = [_]u32{ 0xff0000, 0x00ff00, 0x0000ff };
const SvgExample = struct {
    fn create(_: *Window, cx: *gpui.App) !gpui.Entity(@This()) {
        return cx.create(SvgExample{});
    }
    pub fn render(_: *SvgExample, _: *Window, cx: *gpui.Context(SvgExample)) !Div {
        const a = cx.app.allocator;
        var root = (try div(Window, a)).flex().flexRow().sizeFull().justifyCenter().itemsCenter().gap8().bg(gpui.white());
        errdefer root.deinit();
        for (colors) |color| root = root.child((try gpui.svg(Window, a)).path("dragon.svg").size8().textColor(rgb(color)));
        return root;
    }
};
pub fn launch(cx: *gpui.App, headless: bool) !void {
    const h = try cx.openWindow(media.centered(cx, 300, 300), SvgExample.create);
    if (!headless) return cx.activate(true);
    const w = (try h.erase().resolve(cx)).window;
    const sprites = w.scene().monochrome_sprites.items;
    if (sprites.len != 3) return error.ExpectedThreeSvgMasks;
    for (sprites, colors) |sprite, color| {
        if (!sprite.color.eql(rgb(color).toHsla())) return error.BadSvgTint;
        if (!std.meta.eql(sprites[0].tile, sprite.tile)) return error.UnsharedSvgMask;
    }
}
