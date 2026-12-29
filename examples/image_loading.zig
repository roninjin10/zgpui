//! GPUI examples/image_loading.rs at 8033604e6b36, ported under Apache-2.0.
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

const Params = struct {
    timeout: std.Io.Duration,
    fail: bool = false,
    pub fn call(self: *const Params, window: *Window, cx: *gpui.App) !?gpui.ImageResult {
        return gpui.useAsset(Delayed, self, window, cx);
    }
};
const cases = [_]Params{
    .{ .timeout = .{ .nanoseconds = gpui.LOADING_DELAY.nanoseconds -| 25 * std.time.ns_per_ms } },
    .{ .timeout = .fromSeconds(5) },
    .{ .timeout = .fromSeconds(5), .fail = true },
};
const missing_path = "this/file/really/shouldn't/exist/or/won't/be/an/image/I/hope";

/// Wait on the background scheduler without sleeping on either the UI or
/// a worker thread. The underlying image request owns its provider snapshot.
const Delayed = struct {
    pub const Source = Params;
    pub const Output = gpui.ImageResult;
    pub const Future = struct {
        pub const Output = gpui.ImageResult;
        timer: gpui.Timer,
        image: gpui.ImgResourceLoader.Future,
        fail: bool,

        pub fn poll(self: *Future, waker: gpui.Waker) gpui.Poll(gpui.ImageResult) {
            switch (self.timer.poll(waker)) {
                .pending => return .pending,
                .failed => |err| return .{ .failed = err },
                .cancelled => return .cancelled,
                .ready => {},
            }
            if (self.fail) {
                std.log.info("Intentionally failed to load image", .{});
                return .{ .ready = .failure(error.IntentionalFailure) };
            }
            const token = gpui.asset_cache.Cancellation{ .allocator = self.image.inner.allocator };
            return .{ .ready = self.image.run(&token) };
        }
        pub fn deinit(self: *Future) void {
            self.timer.deinit();
            self.image.deinit();
        }
    };
    pub fn load(params: *const Params, cx: *gpui.App) !Future {
        const bg = cx.global(gpui.AssetCache).foreground.backgroundExecutor();
        defer bg.deinit();
        var timer = try bg.timer(params.timeout);
        errdefer timer.deinit();
        var path = try gpui.Resource.fromPath(cx.allocator, fixtures.icon_path);
        defer path.deinit();
        return .{ .timer = timer, .image = try gpui.ImgResourceLoader.load(&path, cx), .fail = params.fail };
    }
};
const Retry = struct {
    i: usize,
    pub fn call(self: *const Retry, _: *const gpui.ClickEvent, _: *Window, cx: *gpui.App) !void {
        if (self.i < cases.len) return gpui.removeAsset(Delayed, &cases[self.i], cx);
        var path = try gpui.Resource.fromPath(cx.allocator, missing_path);
        defer path.deinit();
        try gpui.removeAsset(gpui.ImgResourceLoader, &path, cx);
    }
};
const Loading = struct {
    a: std.mem.Allocator,
    fn pulse(bg: Div, alpha: f32) Div {
        return bg.bg(gpui.black().opacity(alpha));
    }
    pub fn call(self: *const Loading) !Div {
        var box = (try div(Window, self.a)).sizeFull().flexNone().p0p5().roundedXs();
        errdefer box.deinit();
        const motion = gpui.Animation.init(.fromSeconds(3)).repeat().withEasing(gpui.pulsatingBetween(0.04, 0.24));
        return box.child(gpui.withAnimation(Window, (try div(Window, self.a)).sizeFull(), "loading-bg", motion, pulse));
    }
};
const Fallback = struct {
    a: std.mem.Allocator,
    pub fn call(self: *const Fallback) !Div {
        const color = gpui.black().opacity(0.5);
        var box = (try div(Window, self.a)).sizeFull().flexNone().p0p5();
        errdefer box.deinit();
        return box.child((try div(Window, self.a)).sizeFull().flex().itemsCenter().justifyCenter()
            .roundedXs().textSm().textColor(color).border1().borderColor(color).child("?"));
    }
};
const Showcase = struct {
    fn create(_: *Window, cx: *gpui.App) !gpui.Entity(@This()) {
        return cx.create(Showcase{});
    }
    pub fn render(_: *Showcase, _: *Window, cx: *gpui.Context(Showcase)) !Div {
        const a = cx.app.allocator;
        var panel = (try div(Window, a)).sizeFull().flex().justifyCenter().itemsCenter().bg(gpui.white());
        errdefer panel.deinit();
        inline for (.{ "image-1", "image-2", "image-3", "image-4" }, 0..) |id, i| {
            var src = if (i < cases.len) try gpui.ImageSource.initCustom(Window, a, cases[i]) else try gpui.ImageSource.fromPath(a, missing_path);
            defer src.deinit();
            panel = panel.child((try gpui.img(Window, a, src)).id(id).size12().border1().borderColor(gpui.red())
                .withLoading(Loading{ .a = a }).withFallback(Fallback{ .a = a }).cursorPointer().onClick(Retry{ .i = i }));
        }
        return panel;
    }
};

fn advance(cx: *gpui.App, clock: *gpui.TestScheduler, path: *const gpui.Resource, duration: std.Io.Duration) !void {
    for (&cases) |*params| try fixtures.manualRedraw(Delayed, params, cx);
    try fixtures.manualRedraw(gpui.ImgResourceLoader, path, cx);
    try clock.advanceClock(duration);
    try clock.run();
}
fn report(err: *const gpui.ImageCacheError) void {
    if (err.* == .io and err.io == error.FileNotFound) {
        std.log.info("The fourth image deliberately loads a missing file", .{});
    } else std.log.err("Failed to load asset: {f}", .{err.*});
}
pub fn launch(cx: *gpui.App, headless: bool) !void {
    (try cx.globalMut(gpui.image_loader.Services)).log = report;
    const clock = if (headless) try fixtures.testClock(cx) else null;
    const h = try cx.openWindow(media.centered(cx, 300, 300), Showcase.create);
    if (!headless) return cx.activate(false);
    const host = try h.erase().resolve(cx);
    const w = host.window;
    var path = try gpui.Resource.fromPath(cx.allocator, missing_path);
    defer path.deinit();
    try advance(cx, clock.?, &path, .fromMilliseconds(175));
    try host.draw(true);
    if (w.scene().polychrome_sprites.items.len != 1) return error.ExpectedFirstImageOnly;
    try advance(cx, clock.?, &path, .fromMilliseconds(26));
    try host.draw(true);
    var pulse = false;
    for (w.scene().quads.items) |q| {
        const bg = q.background.solid;
        if (bg.l == 0 and bg.a >= 0.039 and bg.a <= 0.241) pulse = true;
    }
    if (!pulse) return error.MissingPlaceholder;
    try advance(cx, clock.?, &path, .fromMilliseconds(4799));
    try host.draw(true);
    if (w.scene().polychrome_sprites.items.len != 2) return error.ExpectedTwoImages;
    var failed = try gpui.getAsset(Delayed, &cases[2], cx) orelse return error.FailureNotPublished;
    defer failed.deinit();
    if (failed != .err or failed.err != .other or failed.err.other.cause != error.IntentionalFailure) return error.WrongFailure;
    var missing = try gpui.getAsset(gpui.ImgResourceLoader, &path, cx) orelse return error.MissingFileNotRequested;
    defer missing.deinit();
    if (missing != .err or missing.err != .io or missing.err.io != error.FileNotFound) return error.WrongPathFailure;
    // A border may be split across several quads with the same center.
    var xs: [4]f32 = undefined;
    var clicked: usize = 0;
    for (w.scene().quads.items) |q| {
        if (!q.border_color.eql(gpui.red())) continue;
        const pos = q.bounds.center();
        if (std.mem.indexOfScalar(f32, xs[0..clicked], pos.x.value) != null) continue;
        if (clicked == xs.len) return error.UnexpectedImage;
        xs[clicked] = pos.x.value;
        try media.click(w, media.point(pos.x.value / w.scaleFactor(), pos.y.value / w.scaleFactor()));
        clicked += 1;
    }
    if (clicked != 4 or gpui.hasAsset(gpui.ImgResourceLoader, &path, cx)) return error.MissingRetry;
    for (&cases) |*params| if (gpui.hasAsset(Delayed, params, cx)) return error.RetryFailed;
    try host.draw(true);
    for (&cases) |*params| if (!gpui.hasAsset(Delayed, params, cx)) return error.RetryNeverStarted;
}
