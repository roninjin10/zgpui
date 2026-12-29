//! Headless rendering and resource lifetime cases from GPUI's
//! app/test_rendering.rs. Zig rewrite under Apache-2.0.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const ctx = @import("../test_context.zig");
const Test = ctx.TestAppContext;
const app = @import("../app.zig");
const App = app.App;
const atlas = @import("../atlas.zig");
const assets = @import("../assets.zig");
const p = @import("../platform.zig");
const s = @import("../scheduler.zig");
const Window = @import("../window.zig").Window;
const Entity = @import("../entity.zig").Entity;
const px = @import("../geometry.zig").px;
const eq = t.expectEqual;
const expect = t.expect;

const Factory = struct {
    opened: usize = 0,
    released: usize = 0,
    destroyed: usize = 0,
    frame: bool = false,
    polled: bool = false,
    quit: bool = false,
    fail: bool = false,
    const Renderer = struct {
        state: *Factory,
        storage: atlas.HeadlessAtlas,
        pub fn spriteAtlas(self: *@This()) p.PlatformAtlas {
            return self.storage.platform();
        }
        pub fn renderScene(_: *@This(), scene: *const p.Scene, _: p.DeviceSize) !void {
            try eq(1, scene.quads.items.len);
        }
        pub fn renderSceneToImage(self: *@This(), scene: *const p.Scene, size: p.DeviceSize) !p.BgraImage {
            try expect(self.state.frame);
            try eq(1, scene.quads.items.len);
            const bytes = try a.alloc(u8, size.width.toUsize() * size.height.toUsize() * 4);
            errdefer a.free(bytes);
            @memset(bytes, 0);
            return .fromBgra(a, size.width.toU32(), size.height.toU32(), bytes);
        }
        pub fn deinit(self: *@This()) void {
            self.storage.deinit();
            self.state.released += 1;
        }
    };
    fn open(raw: *anyopaque) !?p.PlatformHeadlessRenderer {
        const state: *Factory = @ptrCast(@alignCast(raw));
        if (state.fail) return error.RendererUnavailable;
        var storage = try atlas.HeadlessAtlas.init(a);
        errdefer storage.deinit();
        const result = try p.PlatformHeadlessRenderer.initOwned(a, Renderer{ .storage = storage, .state = state });
        state.opened += 1;
        return result;
    }
    fn destroy(raw: *anyopaque) void {
        const state: *Factory = @ptrCast(@alignCast(raw));
        state.destroyed += 1;
    }
    fn factory(self: *Factory) @import("../test_platform.zig").RendererFactory {
        return .{ .context = self, .create = open, .destroy = destroy };
    }
    const Job = struct {
        pub const Output = void;
        flag: *bool,
        pub fn poll(self: *@This(), _: s.Waker) s.Poll(void) {
            self.flag.* = true;
            return .{ .ready = {} };
        }
    };
    const Frame = struct {
        state: *Factory,
        pub fn call(self: *@This(), _: *Window, _: *App) void {
            self.state.frame = true;
        }
    };
    const Quit = struct {
        state: *Factory,
        pub fn call(self: *@This(), _: *App) Job {
            return .{ .flag = &self.state.quit };
        }
    };
    pub fn call(self: *Factory, _: *const Window.Views.AnyView, w: *Window, cx: *App) !void {
        try expect(!w.host.?.options.show and !w.host.?.options.focus);
        try expect(cx.activeWindow() == null);
        try w.onNextFrame(Frame{ .state = self });
        var task = try cx.runtime.?.foreground.spawn(Job{ .flag = &self.polled });
        task.detach();
        var sub = try ctx.listen(cx, .quit, Quit{ .state = self });
        sub.detach();
    }
};

const Root = struct {
    renders: usize = 0,
    fn count(self: *const Root, _: *const App) usize {
        return self.renders;
    }
    fn invalidate(_: *Root, w: *Window, cx: *app.Context(Root)) !void {
        try expect(w.host.?.options.show and !w.host.?.options.focus);
        cx.notify();
    }
    fn build(_: *Window, cx: *App) !Entity(Root) {
        return cx.create(Root{});
    }
    pub fn render(self: *Root, _: *Window, cx: *app.Context(Root)) !@import("../div.zig").Div(Window) {
        self.renders += 1;
        return (try @import("../div.zig").div(Window, cx.app.allocator)).sizeFull().bg(@import("../color.zig").red());
    }
};
const Provider = struct {
    released: *bool,
    pub fn load(_: *const @This(), _: []const u8) !?assets.AssetBytes {
        return .fromBorrowed("icon");
    }
    pub fn list(_: *const @This(), _: []const u8) !assets.AssetList {
        return .fromBorrowed(&.{});
    }
    pub fn deinit(self: *@This()) void {
        self.released.* = true;
    }
};

test "context port headless resources, explicit capture, per-window factory lifetime and fake HTTP" {
    var factory = Factory{};
    var released = false;
    var source = try assets.AssetSource.initOwned(a, Provider{ .released = &released });
    var text = @import("../text_system.zig").NoopTextSystem{};
    const backend = p.PlatformTextSystem.init(&text);
    const builder = Test.builder(a, t.io).withAssets(source).withTextSystem(backend).withRendererFactory(factory.factory());
    source.deinit();
    {
        var cx = try builder.build();
        defer cx.deinit();
        try expect(!released);
        try eq(backend.context, cx.platform().textSystem().context);
        try eq(backend.context, cx.textSystem().platform().context);
        var bytes = (try (try cx.read(App.assetSource)).load("example")).?;
        defer bytes.deinit();
        try t.expectEqualStrings("icon", bytes.asRef());
        const client = (try cx.read(App.httpClient)).?;
        var response = try client.get(a, "/fixture", .{}, false);
        defer response.deinit();
        try eq(.not_found, response.status);
        try eq(0, factory.opened);
        const size = p.Size.init(px(10), px(20));
        const window = (try cx.openHeadlessWindow(size, Root.build)).erase();
        try eq(1, factory.opened);
        var native = cx.platform().expectWindow(window.id);
        defer native.deinit();
        native.simulateScaleFactorChange(1);
        try cx.updateWindow(window, &factory);
        try expect(!factory.frame and !factory.polled);
        const start = cx.backgroundExecutor().now();
        var image = try cx.captureScreenshot(window);
        defer image.deinit();
        try eq(atlas.deviceSize(10, 20), image.size());
        try eq(start, cx.backgroundExecutor().now());
        try expect(factory.frame and !factory.polled);
        try cx.runUntilParked();
        try expect(factory.polled and !factory.quit);
        const second = try cx.openHeadlessWindow(size, Root.build);
        try eq(2, factory.opened);
        var retina = try cx.captureScreenshot(second.erase());
        defer retina.deinit();
        try eq(atlas.deviceSize(20, 40), retina.size());
        factory.fail = true;
        try t.expectError(error.RendererUnavailable, cx.openHeadlessWindow(size, Root.build));
        const list = try cx.windows(a);
        defer a.free(list);
        try eq(2, list.len);
        try cx.shutdown();
        try expect(factory.quit);
    }
    try eq(2, factory.released);
    try eq(1, factory.destroyed);
    try expect(released);
}

test "context port factory replacement and abandonment release captures exactly once" {
    var first = Factory{};
    var second = Factory{};
    var builder = Test.builder(a, t.io).withRendererFactory(first.factory()).withRendererFactory(second.factory());
    try eq(1, first.destroyed);
    try eq(0, second.destroyed);
    builder.deinit();
    try eq(1, second.destroyed);
}

fn failureCase(allocator: std.mem.Allocator) !void {
    var factory = Factory{};
    defer std.debug.assert(factory.destroyed == 1);
    var cx = try Test.builder(allocator, t.io).withSeed(23).withRendererFactory(factory.factory()).build();
    defer cx.deinit();
    var handle = try cx.create(@as(u32, 1));
    defer handle.deinit();
    var stream = try cx.events(&handle, u32);
    defer stream.deinit();
    var pulses = try cx.notifications(&handle);
    defer pulses.deinit();
    var peer = try cx.newApp();
    defer peer.deinit();
    var window = try peer.addEmptyWindow();
    defer window.deinit();
    try peer.check();
    try cx.check();
}

test "context port construction, listener, peer and open allocation failure cleanup" {
    // Keep all allocator safety checks. The failing allocator captures the
    // induced failure's trace, so the sweep needn't unwind every passing
    // allocation in every prefix of the sequence as well.
    var backing = std.heap.SafeAllocator.init(std.heap.page_allocator, .{
        .stack_trace_frames = 0,
        .check_write_after_free = true,
    });
    const result = t.checkAllAllocationFailures(backing.allocator(), failureCase, .{});
    try eq(0, backing.deinit());
    try result;
}

test "context port visual capture renders dirty offscreen scene once without a display tick" {
    const Visual = @import("../visual_test_context.zig").VisualTestAppContext;
    var runtime = try @import("../testing.zig").newRuntime(a, t.io, 4);
    defer runtime.deinit();
    const fg = @import("../executor.zig").ForegroundExecutor.fromLocal(runtime.scheduler().foreground());
    defer fg.deinit();
    var factory = Factory{ .frame = true };
    var backend = try @import("../test_platform.zig").TestPlatform.withResources(a, fg, null, factory.factory());
    defer backend.deinit();
    var released = false;
    var source = try assets.AssetSource.initOwned(a, Provider{ .released = &released });
    defer source.deinit();
    var cx = try Visual.withAssetSource(a, t.io, backend.platform(), source);
    defer cx.deinit();
    var bytes = (try (try cx.read(App.assetSource)).load("example")).?;
    defer bytes.deinit();
    try t.expectEqualStrings("icon", bytes.asRef());
    const window = try cx.openOffscreenWindow(.init(px(12), px(17)), Root.build);
    var native = backend.expectWindow(window.id);
    defer native.deinit();
    const before = native.drawCount();
    try eq(1, try cx.readWindow(window, Root.count));
    try cx.updateWindow(window, Root.invalidate);
    try eq(1, try cx.readWindow(window, Root.count));
    for (0..2) |_| {
        var image = try cx.captureScreenshot(window.erase());
        defer image.deinit();
        try eq(atlas.deviceSize(24, 34), image.size());
        try eq(2, try cx.readWindow(window, Root.count));
        try eq(before, native.drawCount());
    }
}
