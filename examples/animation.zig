//! GPUI examples/animation.rs at 8033604e6b36, ported under Apache-2.0.
const std = @import("std");
const gpui = @import("zgpui");
const media = @import("media/support.zig");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const div = gpui.div;
const px = gpui.px;
const rgb = gpui.rgb;

pub const options = @import("media/source.zig").options;
const Svg = gpui.Svg(Window);
const phase = gpui.AnimationPhase;
const min_damping = 2.0;
const max_damping = 32.0;
const slider_width = 224.0;
const drag_range = max_damping - min_damping;
const AnimationExample = struct {
    const Cx = gpui.Context(AnimationExample);
    target: u8 = 0,
    damping: f32 = 14,
    drag: ?struct { x: f32, damping: f32 } = null,
    fn create(_: *Window, cx: *gpui.App) !gpui.Entity(@This()) {
        return cx.create(AnimationExample{});
    }
    fn advance(self: *AnimationExample, _: *const gpui.MouseDownEvent, _: *Window, cx: *Cx) !void {
        self.target = (self.target + 1) % 3;
        cx.notify();
    }
    fn begin(self: *AnimationExample, e: *const gpui.MouseDownEvent, w: *Window, _: *Cx) !void {
        self.drag = .{ .x = e.position.x.value, .damping = self.damping };
        w.pointer.stopPropagation();
    }
    fn update(self: *AnimationExample, e: *const gpui.MouseMoveEvent, w: *Window, cx: *Cx) !void {
        const start = self.drag orelse return;
        self.damping = std.math.clamp(start.damping + (e.position.x.value - start.x) / slider_width * drag_range, min_damping, max_damping);
        w.pointer.stopPropagation();
        cx.notify();
    }
    fn end(self: *AnimationExample, _: *const gpui.MouseUpEvent, w: *Window, _: *Cx) !void {
        if (self.drag == null) return;
        self.drag = null;
        w.pointer.stopPropagation();
    }
    fn swallow(_: *const gpui.ClickEvent, w: *Window, _: *gpui.App) void {
        w.pointer.stopPropagation();
    }
    fn move(ball: Div, left: gpui.Pixels) Div {
        return ball.left(left);
    }
    fn fill(bar: Div, p: phase) Div {
        const orange = rgb(0xf97316);
        const green = rgb(0x22c55e);
        const purple = rgb(0xa855f7);
        return if (p.value <= 1) bar.w(p.interpolateBetween(.{ 0, 1 }, px(48), px(224))).bg(p.interpolateBetweenClamped(.{ 0, 1 }, orange, green)) else bar.w(p.interpolateBetween(.{ 1, 2 }, px(224), px(96))).bg(p.interpolateBetweenClamped(.{ 1, 2 }, green, purple));
    }
    fn rotate(svg: Svg, t: f32) Svg {
        return svg.withTransformation(.rotate(gpui.turns(t)));
    }
    fn slider(self: *AnimationExample, cx: *Cx, ratio: f32) !Div {
        const a = cx.app.allocator;
        const fraction = gpui.relative((self.damping - min_damping) / drag_range);
        var controls = (try div(Window, a)).id("spring-damping-controls").flex().flexCol().gap1().textSm().onClick(swallow);
        errdefer controls.deinit();
        controls = controls.child(try media.label(a, "Drag damping: {d:.1} (ζ {d:.2})", .{ self.damping, ratio }));
        var track = (try div(Window, a)).id("spring-damping").relative().h(px(20)).w(px(slider_width)).cursorPointer()
            .onMouseDown(.left, media.listen(cx, begin)).onMouseMove(media.listen(cx, update))
            .onMouseUp(.left, media.listen(cx, end)).onMouseUpOut(.left, media.listen(cx, end));
        errdefer track.deinit();
        track = track.child((try div(Window, a)).absolute().top(px(8)).h(px(4)).wFull().roundedFull().bg(gpui.rgba(0x00000030)));
        track = track.child((try div(Window, a)).absolute().top(px(8)).h(px(4)).w(fraction).roundedFull().bg(rgb(0x3b82f6)));
        track = track.child((try div(Window, a)).absolute().top(px(3)).left(fraction).ml(px(-7)).size(px(14)).roundedFull().bg(rgb(0x2563eb)));
        return controls.child(track);
    }
    fn springs(self: *AnimationExample, cx: *Cx) !Div {
        const a = cx.app.allocator;
        const config = gpui.SpringConfig.init(170, self.damping, 1);
        const target: f32 = @floatFromInt(self.target);
        var demo = (try div(Window, a)).id("spring-demo").textSm().flexNone().flex().flexCol().gap2().p2().w(px(240))
            .roundedMd().bg(gpui.rgba(0x00000010)).cursorPointer().onMouseDown(.left, media.listen(cx, advance));
        errdefer demo.deinit();
        demo = demo.child(try media.label(a, "Target phase {d}: click rapidly to redirect momentum", .{self.target}));
        demo = demo.child(try self.slider(cx, config.canonical()[1]));
        {
            var track = (try div(Window, a)).relative().h(px(32)).wFull();
            errdefer track.deinit();
            const ball = (try div(Window, a)).absolute().top1().size(px(24)).roundedFull().bg(rgb(0x3b82f6)).cursorPointer().debugSelector("spring-position");
            const motion = gpui.animations.spring(config).to(px(98 * target)).withEpsilon(0.25);
            demo = demo.child(track.child(gpui.withSpring(Window, ball, "spring-position", motion, move)));
        }
        const bar = (try div(Window, a)).h(px(24)).roundedSm();
        return demo.child(gpui.withSpring(Window, bar, "spring-phase", gpui.animations.spring(config).to(phase.init(target)).withEpsilon(0.001), fill));
    }
    pub fn render(self: *AnimationExample, _: *Window, cx: *Cx) !Div {
        const a = cx.app.allocator;
        var root = (try div(Window, a)).flex().flexCol().sizeFull().bg(gpui.white()).textColor(gpui.black()).justifyAround();
        errdefer root.deinit();
        {
            var content = (try div(Window, a)).id("content").flex().flexCol().h(px(150)).overflowYScroll().wFull().flex1()
                .justifyStart().itemsCenter().textXl().gap4().child("Hello Animation");
            errdefer content.deinit();
            content = content.child(try self.springs(cx));
            const icon = (try gpui.svg(Window, a)).size20().flexNone().overflowHidden().path("arrow_circle.svg").textColor(gpui.black());
            const spin = gpui.Animation.init(.fromSeconds(2)).repeat().withEasing(gpui.bounce(gpui.easeInOut));
            root = root.child(content.child(gpui.withAnimation(Window, icon, "image_circle", spin, rotate)));
        }
        return root.child((try div(Window, a)).flex().h(px(64)).wFull().p2().justifyCenter().itemsCenter()
            .borderT1().borderColor(gpui.black().opacity(0.1)).bg(gpui.black().opacity(0.05)).child("Other Panel"));
    }
};
pub fn launch(cx: *gpui.App, headless: bool) !void {
    const h = try cx.openWindow(media.centered(cx, 300, 300), AnimationExample.create);
    if (!headless) return cx.activate(false);
    const host = try h.erase().resolve(cx);
    const w = host.window;
    const handle = try media.center(w, rgb(0x2563eb).toHsla());
    // Large system fonts can put the moving ball below the fold.
    if (handle.y.value > 172) {
        w.pointer.setHovered(true);
        _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = handle } });
        _ = try w.dispatchEvent(&.{ .scroll = .{ .position = handle, .delta = .{ .pixels = media.point(0, 135 - handle.y.value) } } });
        try host.draw(true);
    }
    const ball = for (w.scene().quads.items) |q| {
        if (!q.background.solid.eql(rgb(0x3b82f6).toHsla())) continue;
        if (@abs(q.bounds.size.width.value / w.scaleFactor() - 24) > 0.5) continue;
        const center = q.bounds.center();
        break media.point(center.x.value / w.scaleFactor(), center.y.value / w.scaleFactor());
    } else return error.MissingSpringPosition;
    try media.click(w, ball);
    try host.draw(true);
    if ((try h.read(cx)).target != 1) return error.SpringNotRedirected;
    const knob = try media.center(w, rgb(0x2563eb).toHsla());
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = knob } });
    _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = knob } });
    const shifted = media.point(knob.x.value + 56, knob.y.value);
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = shifted, .pressed_button = .left } });
    _ = try w.dispatchEvent(&.{ .mouse_up = .{ .position = shifted } });
    const result = try h.read(cx);

    if (result.target != 1 or result.drag != null or @abs(result.damping - 21.5) > 0.01) return error.BadSliderInteraction;
}
