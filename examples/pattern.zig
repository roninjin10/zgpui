//! GPUI examples/pattern.rs at 8033604e6b36, ported under Apache-2.0.
const std = @import("std");
const gpui = @import("zgpui");
const media = @import("media/support.zig");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const div = gpui.div;
const px = gpui.px;
const rgb = gpui.rgb;

const PatternExample = struct {
    fn create(_: *Window, cx: *gpui.App) !gpui.Entity(@This()) {
        return cx.create(PatternExample{});
    }
    fn strip(a: std.mem.Allocator, width: f32, height: f32, color: gpui.Hsla, thickness: f32, interval: f32) !Div {
        return (try div(Window, a)).w(px(width)).h(px(height)).bg(gpui.patternSlash(color, thickness, interval));
    }
    pub fn render(_: *PatternExample, _: *Window, cx: *gpui.Context(PatternExample)) !Div {
        const a = cx.app.allocator;
        var root = (try div(Window, a)).flex().flexCol().gap3().bg(gpui.white()).size(px(600))
            .justifyCenter().itemsCenter().shadowLg().textXl().textColor(gpui.black()).child("Pattern Example");
        errdefer root.deinit();
        {
            var grid = (try div(Window, a)).flex().flexCol().border1().borderColor(gpui.blue());
            errdefer grid.deinit();
            for (0..4) |i| grid = grid.child(try strip(a, 54, 18, gpui.red(), 4.5, if (i == 3) 9 else 4.5));
            root = root.child(grid);
        }
        {
            var aligned = (try div(Window, a)).flex().flexCol().border1().borderColor(gpui.blue())
                .bg(gpui.green().opacity(0.16)).child("Elements the same height should align");
            errdefer aligned.deinit();
            for ([_]gpui.Hsla{ gpui.red(), gpui.green(), gpui.blue(), gpui.yellow() }, 0..) |paint, i|
                aligned = aligned.child(try strip(a, 256, if (i == 3) 26 else 56, paint, 56.0 / 6.0, 56.0 / 6.0));
            root = root.child(aligned);
        }
        root = root.child((try div(Window, a)).border1().borderColor(gpui.blue()).w(px(240)).h(px(40)).bg(gpui.red()));
        return root.child((try div(Window, a)).border1().borderColor(gpui.blue()).w(px(240)).h(px(40))
            .bg(gpui.linearGradient(45, gpui.linearColorStop(gpui.red(), 0), gpui.linearColorStop(gpui.blue(), 1))));
    }
};
pub fn launch(cx: *gpui.App, headless: bool) !void {
    const h = try cx.openWindow(media.centered(cx, 600, 600), PatternExample.create);
    if (!headless) return cx.activate(true);
    const w = (try h.erase().resolve(cx)).window;
    var patterns: usize = 0;
    var gradients: usize = 0;
    for (w.scene().quads.items) |quad| switch (quad.background.tag) {
        .pattern_slash => patterns += 1,
        .linear_gradient => gradients += 1,
        else => {},
    };
    if (patterns != 8 or gradients != 1) return error.ExpectedPatternSwatches;
}
