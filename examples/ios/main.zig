//! Native tap counter. Zig adaptation of examples/ios.rs in
//! gpui_platform_ios at 8033604e6b36, licensed under Apache-2.0.
const std = @import("std");
const gpui = @import("zgpui");
const Window = gpui.Window;
const App = gpui.App;
const View = gpui.Div(Window);
const button_color = gpui.rgb(0x246bfd);

// This small host bridge is also used by the simulator integration check.
// The app and its views only run on the main thread.
extern fn zgpui_status([*:0]const u8) void;
extern fn zgpui_probe(*anyopaque, f64, f64, f64) bool;
var testing = false;
var tapped: usize = 0;
var rendered: usize = 0;

const Counter = struct {
    taps: usize = 0,

    fn make(_: *Window, cx: *App) !gpui.Entity(Counter) {
        return cx.create(Counter{});
    }

    const Tap = struct {
        counter: gpui.WeakEntity(Counter),
        pub fn deinit(self: *Tap) void {
            self.counter.deinit();
        }
        pub fn call(self: *Tap, _: *const gpui.ClickEvent, _: *Window, cx: *App) !void {
            try self.counter.update(cx, increment);
        }
        fn increment(self: *Counter, cx: *gpui.Context(Counter)) void {
            self.taps +|= 1;
            if (testing) tapped = self.taps;
            cx.notify();
        }
    };

    pub fn render(self: *Counter, _: *Window, cx: *gpui.Context(Counter)) !View {
        const a = cx.app.allocator;
        var root = (try gpui.div(Window, a)).sizeFull().flex().flexCol().itemsCenter().justifyCenter().gap6()
            .bg(gpui.rgb(0x101622)).textColor(gpui.rgb(0xf5f7ff));
        errdefer root.deinit();
        root = root.child((try gpui.div(Window, a)).text3xl().child("GPUI on iOS"));
        var buf: [40]u8 = undefined;
        const label = try std.fmt.bufPrint(&buf, "Taps: {d}", .{self.taps});
        var footer = (try gpui.div(Window, a)).maxW(gpui.px(320)).textCenter().child("Zig app, native UIKit loop, GPUI rendering");
        errdefer footer.deinit();
        var button = (try gpui.div(Window, a)).id("tap-counter").px6().py3().roundedLg().bg(button_color).textXl()
            .onClick(Tap{ .counter = cx.weakEntity() });
        errdefer button.deinit();
        const title = try gpui.SharedString.init(a, label);
        if (testing) rendered = self.taps;
        return root.child(button.child(gpui.text(@src(), title))).child(footer);
    }
};

const Probe = struct {
    sent: bool = false,
    frames: usize = 0,

    pub fn call(self: *Probe, w: *Window, cx: *App) void {
        self.advance(w, cx) catch |err| fail(err);
    }
    fn advance(self: *Probe, w: *Window, cx: *App) !void {
        try cx.checkEffects();
        self.frames += 1;
        if (self.frames > 300) return error.NoActiveFrame;
        if (w.isWindowActive() and w.scene().monochrome_sprites.items.len > 0) {
            if (tapped > 1 or rendered > 1) return error.DuplicateTap;
            if (self.sent) {
                if (tapped == 1 and rendered == 1) {
                    zgpui_status("passed");
                    return;
                }
            } else {
                const host = w.host orelse return error.NoWindow;
                if (cx.platform().platformInfo().os != .ios or (try host.native.displayHandle()) != .ui_kit)
                    return error.WrongPlatform;
                const native = try host.native.windowHandle();
                if (native != .ui_kit or host.native.display() == null) return error.WrongDisplay;
                const scale = w.scaleFactor();
                if (!(scale > 0)) return error.InvalidScale;
                for (w.scene().quads.items) |quad| {
                    if (!quad.background.solid.eql(button_color.toHsla())) continue;
                    const center = quad.bounds.center();
                    if (!zgpui_probe(native.ui_kit, center.x.value / scale, center.y.value / scale, scale))
                        return error.InvalidUIKitState;
                    self.sent = true;
                    break;
                }
                if (!self.sent) return error.MissingButton;
            }
        }
        try w.onNextFrame(self.*);
    }
};

fn fail(err: anyerror) void {
    std.log.err("iOS example failed ({s})", .{@errorName(err)});
    zgpui_status(@errorName(err).ptr);
}
fn launch(cx: *App) void {
    open(cx) catch |err| fail(err);
}
fn open(cx: *App) !void {
    gpui.setStatusBarStyle(.light);
    const handle = try cx.openWindow(.{}, Counter.make);
    cx.activate(true);
    if (testing) {
        zgpui_status("scene");
        const host = try handle.erase().resolve(cx);
        try host.window.onNextFrame(Probe{});
    }
}
fn run() !void {
    const a = std.heap.c_allocator;
    var io = std.Io.Threaded.init(a, .{});
    defer io.deinit();
    var application = try gpui.gpui_platform.application(a, io.io());
    defer application.deinit();
    try application.run(launch);
}

export fn zgpui_start(verify: bool) c_int {
    testing = verify;
    run() catch |err| {
        fail(err);
        return 1;
    };
    return 0;
}
