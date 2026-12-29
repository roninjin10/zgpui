//! GPUI examples/gif_viewer.rs at 8033604e6b36, ported under Apache-2.0.
const std = @import("std");
const gpui = @import("zgpui");
const media = @import("media/support.zig");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const div = gpui.div;
const px = gpui.px;
const rgb = gpui.rgb;

const source = @import("media/source.zig");
pub const options = source.options;
const GifViewer = struct {
    gif: gpui.RenderImage,
    fn create(_: *Window, cx: *gpui.App) !gpui.Entity(@This()) {
        var image = try source.decoded(cx, source.cat);
        errdefer image.deinit();
        return cx.create(GifViewer{ .gif = image });
    }
    pub fn deinit(self: *GifViewer) void {
        self.gif.deinit();
    }
    pub fn render(self: *GifViewer, _: *Window, cx: *gpui.Context(GifViewer)) !Div {
        const a = cx.app.allocator;
        var root = (try div(Window, a)).sizeFull();
        errdefer root.deinit();
        return root.child((try gpui.img(Window, a, self.gif)).sizeFull().objectFit(.contain).id("gif"));
    }
};
pub fn launch(cx: *gpui.App, headless: bool) !void {
    const h = try cx.openWindow(.{ .focus = true }, GifViewer.create);
    if (!headless) return cx.activate(true);
    const image = &(try h.read(cx)).gif;
    if (image.frameCount() != 8 or image.frameDuration(0).nanoseconds != 120_000_000) return error.MissingGifFrames;
    const w = (try h.erase().resolve(cx)).window;
    if (w.scene().polychrome_sprites.items.len != 1) return error.MissingGif;
    const bounds = w.scene().polychrome_sprites.items[0].bounds;
    if (@abs(bounds.size.width.value / bounds.size.height.value - 56.0 / 44.0) > 0.01) return error.BadAspectRatio;
}
