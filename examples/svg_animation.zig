//! GPUI examples/svg_animation.rs at 8033604e6b36, ported under Apache-2.0.
const std = @import("std");
const gpui = @import("zgpui");
const media = @import("media/support.zig");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const div = gpui.div;
const px = gpui.px;
const rgb = gpui.rgb;

// Compare retained transformations to a full view re-render on every frame.
// --rerender starts in the latter mode. --max-fps N caps retained updates.
pub const options = @import("media/source.zig").options;
const Svg = gpui.Svg(Window);
const Pose = gpui.Transformation;
const Timed = gpui.TimedTransformation;
const ring_svg =
    \\<svg xmlns="http://www.w3.org/2000/svg" width="16" height="16" viewBox="0 0 16 16">
    \\<circle cx="8" cy="8" r="5" fill="none" stroke="black" stroke-width="1.5"/></svg>
;
const spin_period = std.Io.Duration.fromSeconds(2);
const pulse_period = std.Io.Duration.fromMilliseconds(1750);
const count = 100;
const Mode = enum { retained, rerender };
const Config = struct { mode: Mode = .retained, max_fps: ?f32 = null };
var initial = Config{};
pub fn configure(args: []const []const u8) !void {
    var config = Config{};
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        if (std.mem.eql(u8, args[index], "--rerender")) config.mode = .rerender else if (std.mem.eql(u8, args[index], "--max-fps")) {
            index += 1;
            if (index == args.len) return error.ExpectedMaxFps;
            const fps = try std.fmt.parseFloat(f32, args[index]);
            if (!std.math.isFinite(fps) or fps <= 0) return error.InvalidMaxFps;
            config.max_fps = fps;
        } else return error.UnexpectedArgument;
    }
    initial = config;
}
const SvgAnimationExample = struct {
    const Self = @This();
    const Cx = gpui.Context(Self);
    config: Config,
    renders: u64 = 0,
    fn create(_: *Window, cx: *gpui.App) !gpui.Entity(Self) {
        return cx.create(Self{ .config = initial });
    }
    fn toggle(self: *Self, _: *const gpui.ClickEvent, _: *Window, cx: *Cx) !void {
        self.config.mode = if (self.config.mode == .retained) .rerender else .retained;
        cx.notify();
    }
    fn timed(self: *const Self, t: Timed) Timed {
        return if (self.config.max_fps) |fps| t.withMaxFps(fps) else t;
    }
    fn spin(svg: Svg, delta: f32) Svg {
        return svg.withTransformation(.rotate(gpui.turns(delta)));
    }
    fn pulse(svg: Svg, delta: f32) Svg {
        const s = 1 + 0.5 * gpui.easeOutQuint(delta);
        return svg.withTransformation(Pose.scale(gpui.size(s, s)).withAlpha(0.6 * (1 - delta)));
    }
    fn band(self: *Self, a: std.mem.Allocator, comptime kind: enum { spin, pulse }) !Div {
        var row = (try div(Window, a)).flex().flexRow().flexWrap().gap2();
        errdefer row.deinit();
        for (0..count) |i| {
            if (kind == .spin) {
                const spinner = (try gpui.svg(Window, a)).size6().path("arrow_circle.svg").textColor(rgb(0x3b82f6));
                row = if (self.config.mode == .retained)
                    row.child(spinner.withTimedTransformation(self.timed(.rotation(spin_period, .{}))))
                else
                    row.child(gpui.withAnimation(Window, spinner, .{ "spinner", i }, gpui.Animation.init(spin_period).repeatSynced(), spin));
            } else {
                var outer = (try div(Window, a)).size6().flex().itemsCenter().justifyCenter();
                errdefer outer.deinit();
                outer = outer.child((try div(Window, a)).absolute().size1p5().roundedFull().bg(rgb(0x16a34a)));
                const ring = (try gpui.svg(Window, a)).size4().data(ring_svg).textColor(rgb(0x16a34a));
                const motion = Timed.init(pulse_period).from(.alpha(0.6))
                    .to(Pose.scale(gpui.size(@as(f32, 1.5), @as(f32, 1.5))).withAlpha(0)).withScaleEasing(.ease_out_quint);
                row = row.child(if (self.config.mode == .retained) outer.child(ring.withTimedTransformation(self.timed(motion))) else outer.child(gpui.withAnimation(Window, ring, .{ "pulse", i }, gpui.Animation.init(pulse_period).repeatSynced(), pulse)));
            }
        }
        return row;
    }
    pub fn render(self: *Self, _: *Window, cx: *Cx) !Div {
        self.renders += 1;
        const a = cx.app.allocator;
        var root = (try div(Window, a)).flex().flexCol().sizeFull().bg(gpui.white()).textColor(gpui.black()).p4().gap3();
        errdefer root.deinit();
        {
            var header = (try div(Window, a)).flex().flexRow().itemsCenter().gap4();
            errdefer header.deinit();
            const name: []const u8 = if (self.config.mode == .retained) "Mode: retained scene (withTimedTransformation)" else "Mode: re-render (withAnimation)";
            header = header.child((try div(Window, a)).id("toggle-mode").px3().py1().roundedMd()
                .bg(rgb(0xe5e7eb)).cursorPointer().child(name).onClick(media.listen(cx, toggle)));
            root = root.child(header.child(try media.label(a, "Renders: {d}", .{self.renders})));
        }
        root = root.child(try self.band(a, .spin));
        return root.child(try self.band(a, .pulse));
    }
};
pub fn launch(cx: *gpui.App, headless: bool) !void {
    const h = try cx.openWindow(media.centered(cx, 720, 480), SvgAnimationExample.create);
    if (!headless) return cx.activate(false);
    const host = try h.erase().resolve(cx);
    const w = host.window;
    for (0..2) |step| {
        const view = try h.read(cx);
        const mode = view.config.mode;
        if (w.scene().monochrome_sprites.items.len < 2 * count) return error.MissingSpinners;
        if (mode == .retained) {
            if (w.scene().animations.items.len != 2 * count) return error.MissingRetainedAnimations;
            const before = view.renders;
            const animation = w.scene().animations.items[0];
            const idx = animation.sprite_index;
            const original = w.scene().monochrome_sprites.items[idx].transformation;
            w.advanceSceneAnimations(.{ .nanoseconds = 370_000_000 }, .zero);
            if ((try h.read(cx)).renders != before or w.scene().monochrome_sprites.items[idx].transformation.eql(original)) return error.BadRetainedFrame;
        } else if (w.scene().animations.items.len != 0) return error.UnexpectedRetainedFrames;
        if (step == 0) {
            try media.click(w, try media.center(w, rgb(0xe5e7eb).toHsla()));
            try host.draw(true);
            if ((try h.read(cx)).config.mode == mode) return error.ModeUnchanged;
        }
    }
}
