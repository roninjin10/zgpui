//! Native platform selection, ported from gpui_platform.rs under Apache-2.0.
//! Construct and destroy the application on the main thread. A platform
//! returned directly from currentPlatform owns a reference. Release it
//! with deinit after creating the application.
const std = @import("std");
const p = @import("platform.zig");
const gp = @import("application.zig");
const Allocator = std.mem.Allocator;

pub fn currentPlatform(a: Allocator, io: std.Io, without_display: bool) !p.Platform {
    if (comptime @import("builtin").cpu.arch.isWasm()) {
        const backend = try @import("web.zig").WebPlatform.create(a, io, .{});
        errdefer backend.deinit();
        return try p.Platform.initPinned(a, backend);
    }
    switch (@import("builtin").os.tag) {
        .macos => {
            const Backend = @import("macos_platform.zig").MacPlatform(p, @import("macos_window.zig"), @import("apple_dispatcher.zig"));
            const backend = try Backend.init(a, io, without_display, @import("apple_keychain.zig").internet_store);
            errdefer backend.deinit();
            return try p.Platform.initPinned(a, backend);
        },
        .linux, .freebsd => return @import("linux_native.zig").currentPlatform(a, io, without_display),
        .illumos => return @import("linux_platform.zig").currentPlatform(a, io, true, .{ .desktop_services = false, .keyring = false }),
        .windows => {
            const W = @import("windows_window.zig");
            const Backend = @import("windows_platform.zig").Native(W, @import("windows_services.zig"), @import("windows_text.zig"), @import("d3d11.zig"));
            const backend = try Backend.init(a, io, without_display, W.InputMethods.forHandler(@import("window.zig").Window.PlatformInputHandler));
            errdefer backend.deinit();
            return try p.Platform.initPinned(a, backend);
        },
        .ios => return @import("ios.zig").currentPlatform(a, io, without_display, @import("apple_keychain.zig").internet_store),
        else => return error.UnsupportedPlatform,
    }
}

/// Launch an application with the native window system.
pub fn application(a: Allocator, io: std.Io) !gp.Application {
    return init(a, io, false, .{});
}

/// Use a platform event loop with virtual windows and no display server.
pub fn headless(a: Allocator, io: std.Io) !gp.Application {
    return init(a, io, true, .{});
}

pub fn init(a: Allocator, io: std.Io, without_display: bool, options: gp.ApplicationOptions) !gp.Application {
    var platform = try currentPlatform(a, io, without_display);
    defer platform.deinit();
    return gp.Application.initWithOptions(a, io, platform, options);
}

test "ApplicationSession native platform survives factory scope, window creation and shutdown" {
    const target = @import("builtin").os.tag;
    if (target != .macos and target != .windows and target != .linux and target != .freebsd and target != .illumos) return error.SkipZigTest;
    const t = std.testing;
    // Dispatching a real foreground frame records timing on the test
    // runner's thread. Scope its registry entry to this run loop.
    const profiler = @import("profiler.zig");
    try profiler.initThread(t.allocator, "headless-main", profiler.systemClock(t.io));
    defer profiler.deinitThread();
    const App = @import("app.zig").App;
    const Window = @import("window.zig").Window;
    const Root = struct {
        pub fn render(_: *@This(), _: *Window, cx: *@import("app.zig").Context(@This())) !@import("div.zig").Div(Window) {
            return (try @import("div.zig").div(Window, cx.app.allocator)).size8().bg(@import("color.zig").red());
        }
        fn make(_: *Window, cx: *App) !@import("entity.zig").Entity(@This()) {
            return cx.create(@This(){});
        }
    };
    var native = try currentPlatform(t.allocator, t.io, true);
    var retained = native.clone();
    defer retained.deinit();
    native.deinit();
    var app = try gp.Application.init(t.allocator, t.io, retained);
    defer app.deinit();
    const Launch = struct {
        completed: bool = false,
        const Finish = struct {
            launch: *bool,
            pub fn call(self: *@This(), w: *Window, cx: *App) void {
                self.launch.* = w.scene().quads.items.len == 1;
                w.removeWindow();
                cx.quit();
            }
        };
        pub fn call(self: *@This(), cx: *App) !void {
            errdefer cx.quit();
            try t.expectEqual(@as(@import("keystroke.zig").OperatingSystem, switch (target) {
                .macos => .mac,
                .windows => .windows,
                .linux => .linux,
                .freebsd => .freebsd,
                .illumos => .illumos,
                else => unreachable,
            }), cx.platform().platformInfo().os);
            const handle = try cx.openWindow(.{ .focus = false, .show = false }, Root.make);
            const w = (try handle.erase().resolve(cx)).window;
            try w.onNextFrame(Finish{ .launch = &self.completed });
        }
    };
    var launch = Launch{};
    try app.run(&launch);
    try t.expect(launch.completed);
    try t.expectEqual(0, app.runtime.windows.count());
    try app.check();
}

test "ApplicationSession native immediate teardown cancels image loads, retries and real timers" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const t = std.testing;
    const assets = @import("assets.zig");
    const cache = @import("asset_cache.zig");
    const App = @import("app.zig").App;
    const Window = @import("window.zig").Window;
    const images = @import("img.zig");
    const Fixture = struct {
        pub fn load(_: *const @This(), _: []const u8) !?assets.AssetBytes {
            return .fromBorrowed("pixels");
        }
        pub fn list(_: *const @This(), _: []const u8) !assets.AssetList {
            return .fromBorrowed(&.{});
        }
        pub fn decode(_: *const @This(), _: []const u8, _: ?*const assets.ImageFormat, _: assets.ImageDecodeLimits) !?assets.RenderImage {
            return try assets.RenderImage.forTest(t.allocator, 1, 4, 4);
        }
    };
    const Delay = struct {
        pub const Source = u32;
        pub const Output = void;
        pub const Future = @import("scheduler.zig").Timer;
        pub fn load(_: *const Source, cx: *App) !Future {
            const bg = cx.backgroundExecutor();
            defer bg.deinit();
            return bg.timer(.fromSeconds(300));
        }
    };
    const Root = struct {
        pub fn render(_: *@This(), _: *Window, cx: *@import("app.zig").Context(@This())) !images.Img(Window) {
            return (try images.img(Window, cx.app.allocator, "sample.png")).id("image").size8();
        }
        fn make(_: *Window, cx: *App) !@import("entity.zig").Entity(@This()) {
            return cx.create(@This(){});
        }
    };
    const fixture = Fixture{};
    for (0..8) |_| {
        var app = try init(t.allocator, t.io, true, .{ .asset_source = .init(&fixture), .image_decoder = .init(&fixture) });
        defer app.deinit();
        const cx = app.runtime.appContext();
        _ = try cx.openWindow(.{ .focus = false, .show = false }, Root.make);
        for (0..8) |i| {
            const key: u32 = @intCast(i);
            try t.expect(try cache.fetchAsset(Delay, &key, cx) == null);
            try cache.removeAsset(Delay, &key, cx);
            try t.expect(try cache.fetchAsset(Delay, &key, cx) == null);
        }
        // Intentionally exit without a second native frame or loop turn.
        try app.check();
    }
}
