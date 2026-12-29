//! GPUI examples/opacity.rs at 8033604e6b36, ported under Apache-2.0.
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
const shade = &[_]gpui.BoxShadow{gpui.BoxShadow.init(px(10), px(10), gpui.black().opacity(0.5)).blurRadius(px(1)).spreadRadius(px(5))};

const Opacity = struct {
    const Cx = gpui.Context(Opacity);
    opacity: f32 = 0.5,
    animating: bool = false,
    icon: gpui.RenderImage,
    cat: gpui.RenderImage,
    fn create(_: *Window, cx: *gpui.App) !gpui.Entity(Opacity) {
        var icon = try source.decoded(cx, source.icon);
        errdefer icon.deinit();
        var cat = try source.decoded(cx, source.cat);
        errdefer cat.deinit();
        return cx.create(Opacity{ .icon = icon, .cat = cat });
    }
    pub fn deinit(self: *Opacity) void {
        self.cat.deinit();
        self.icon.deinit();
    }
    fn start(self: *Opacity, _: *const gpui.ClickEvent, _: *Window, cx: *Cx) !void {
        self.opacity = 0;
        self.animating = true;
        cx.notify();
    }
    fn step(self: *Opacity) void {
        if (!self.animating) return;
        self.opacity = @min(1, self.opacity + 0.005);
        if (self.opacity >= 1) self.animating = false;
    }
    fn content(self: *Opacity, a: std.mem.Allocator) !Div {
        var inner = (try div(Window, a)).flex().flexCol().gap2().justifyCenter().itemsCenter().size(px(300))
            .bg(gpui.blue()).border3().borderColor(gpui.black()).shadow(shade);
        errdefer inner.deinit();
        inner = inner.child((try gpui.img(Window, a, self.icon)).size8()).child("Opacity Panel (Click to test)");
        {
            var label = (try div(Window, a)).id("deep-level-text").flex().justifyCenter().itemsCenter().p4()
                .bg(gpui.black()).textColor(gpui.white()).textDecoration2().textDecorationWavy().textDecorationColor(gpui.red());
            errdefer label.deinit();
            inner = inner.child(label.child(try media.label(a, "opacity: {d:.1}", .{self.opacity})));
        }
        inner = inner.child((try gpui.svg(Window, a)).path("arrow_circle.svg").textColor(gpui.black()).text2xl().size8());
        {
            var emoji = (try div(Window, a)).flex();
            errdefer emoji.deinit();
            for ([_][]const u8{ "🎊", "✈️", "🎉", "🎈", "🎁", "🎂" }) |symbol|
                emoji = emoji.child((try div(Window, a)).child(symbol).hover(gpui.styled(gpui.StyleRefinement{}).opacity(0.5).finish()));
            inner = inner.child(emoji);
        }
        return inner.child((try gpui.img(Window, a, self.cat)).id("typing-cat").size12());
    }
    pub fn render(self: *Opacity, w: *Window, cx: *Cx) !Div {
        self.step();
        if (self.animating) w.requestAnimationFrame();
        const a = cx.app.allocator;
        var root = (try div(Window, a)).flex().flexRow().sizeFull().bg(rgb(0xe0e0e0)).textXl();
        errdefer root.deinit();
        root = root.child((try div(Window, a)).flex().sizeFull().justifyCenter().itemsCenter().border1()
            .textColor(gpui.blue()).child("This is background text."));
        var panel = (try div(Window, a)).id("panel").onClick(media.listen(cx, start)).absolute()
            .top8().left8().right8().bottom8().opacity(self.opacity).flex().justifyCenter().itemsCenter().bg(gpui.white())
            .border3().borderColor(gpui.red()).textColor(gpui.yellow());
        errdefer panel.deinit();
        return root.child(panel.child(try self.content(a)));
    }
};
pub fn launch(cx: *gpui.App, headless: bool) !void {
    const h = try cx.openWindow(media.centered(cx, 500, 500), Opacity.create);
    if (!headless) return cx.activate(true);
    const host = try h.erase().resolve(cx);
    const w = host.window;
    var images: usize = 0;
    for (w.scene().polychrome_sprites.items) |sprite| if (sprite.opacity == 0.5) {
        images += 1;
    };
    if (images < 2 or w.scene().shadows.items.len == 0) return error.MissingNestedOpacity;
    try media.click(w, media.point(250, 250));
    try host.draw(true);
    const result = try h.read(cx);
    if (!result.animating or result.opacity <= 0 or result.opacity >= 0.5) return error.OpacityNotRestarted;
}
