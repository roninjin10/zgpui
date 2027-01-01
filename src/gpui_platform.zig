//! Native platform selection, ported from gpui_platform.rs under Apache-2.0.
//! Construct and destroy the application on the main thread. A platform
//! returned directly from currentPlatform owns a reference. Release it
//! with deinit after creating the application.
const std = @import("std");
const p = @import("platform.zig");
const gp = @import("application.zig");
const Allocator = std.mem.Allocator;

const builtin = @import("builtin");
const web = @import("web.zig");
const os = builtin.os.tag;
const wasm = builtin.cpu.arch.isWasm();
pub const Platform = p.Platform;
pub const WebBackendPreference = web.WebBackendPreference;

/// Owns the native event sources used by the executor. Keep this owner on
/// the creating thread until tasks finish. Executor clones can cross threads.
pub const BackgroundRuntime = struct {
    platform: p.Platform,
    executor: @import("executor.zig").BackgroundExecutor,

    pub fn deinit(self: *BackgroundRuntime) void {
        self.executor.deinit();
        self.platform.deinit();
        self.* = undefined;
    }
};

/// A stand-alone scheduler with no visible window or application loop.
pub fn backgroundExecutor(a: Allocator, io: std.Io) !BackgroundRuntime {
    const platform = try currentPlatform(a, io, true);
    return .{ .platform = platform, .executor = platform.backgroundExecutor() };
}

fn windowsPlatform(a: Allocator, io: std.Io, without_display: bool, visual: bool) !p.Platform {
    const W = @import("windows_window.zig");
    const win = @import("windows_platform.zig");
    const Backend = win.Native(W, @import("windows_services.zig"), @import("windows_text.zig"), @import("d3d11.zig"));
    const input = W.InputMethods.forHandler(@import("window.zig").Window.PlatformInputHandler);
    const backend = if (visual)
        try win.WindowsPlatform.connectedForVisualTest(a, io, Backend.factory(&input))
    else
        try Backend.init(a, io, without_display, input);
    errdefer backend.deinit();
    return try p.Platform.initPinned(a, backend);
}

/// Connect synchronously for a test that drives its own event loop.
pub fn visualTestPlatform(a: Allocator, io: std.Io) !p.Platform {
    if (wasm) return error.UnsupportedPlatform;
    return switch (os) {
        .linux, .freebsd => @import("linux_native.zig").visualTestPlatform(a, io, .{}),
        .illumos => error.NoAllowedDisplay,
        .windows => windowsPlatform(a, io, false, true),
        else => currentPlatform(a, io, false),
    };
}

/// Set the allowed display modes before starting the Unix application.
pub fn linux(a: Allocator, io: std.Io, allowed: p.types.WindowingModes) !gp.Application {
    var platform = switch (os) {
        .linux, .freebsd, .illumos => try @import("linux_native.zig").linuxPlatform(a, io, allowed),
        else => return error.UnsupportedPlatform,
    };
    defer platform.deinit();
    return gp.Application.init(a, io, platform);
}

fn webPlatform(a: Allocator, io: std.Io, options: web.Options) !p.Platform {
    if (!wasm) return error.UnsupportedPlatform;
    const backend = try web.WebPlatform.create(a, io, options);
    errdefer backend.deinit();
    return try p.Platform.initPinned(a, backend);
}

fn webApplication(a: Allocator, io: std.Io, options: web.Options) !gp.Application {
    var platform = try webPlatform(a, io, options);
    defer platform.deinit();
    return gp.Application.init(a, io, platform);
}

pub fn applicationWithWebBackend(a: Allocator, io: std.Io, preference: WebBackendPreference) !gp.Application {
    return webApplication(a, io, .{ .backend = preference });
}

pub fn singleThreadedWeb(a: Allocator, io: std.Io) !gp.Application {
    return webApplication(a, io, .{ .allow_threads = false });
}

/// Set std_options and panic to web.logging.options and web.logging.panic
/// at the executable root. Invoke this after the host imports are ready.
pub fn webInit() void {
    if (wasm) web.initLogging();
}

/// Own this backend in stable storage for as long as its platform() is in use.
pub const NativeText = if (wasm) web.WebTextSystem else switch (os) {
    .macos, .ios => @import("apple_text.zig").Backend,
    .windows => @import("windows_text.zig").Backend,
    .linux, .freebsd, .illumos => @import("linux_text.zig").Backend,
    else => void,
};

/// Independent of the desktop event loop, including on macOS.
pub fn currentTextSystem(a: Allocator, io: std.Io) !NativeText {
    if (wasm) return .{ .allocator = a, .host = .{} };
    return switch (os) {
        .macos, .ios, .windows => .init(a, io),
        .linux, .freebsd, .illumos => .init(a, io, "IBM Plex Sans"),
        else => error.UnsupportedPlatform,
    };
}

/// A benchmark thread can reuse a shaper without leaving an allocation
/// behind at thread exit. Keep one lease for the whole group of benchmarks.
pub const BenchTextSystem = struct {
    const Shared = struct {
        allocator: Allocator,
        io: std.Io,
        refs: usize = 1,
        backend: NativeText,
    };
    threadlocal var active: ?*Shared = null;
    shared: *Shared,

    pub fn platform(self: BenchTextSystem) p.PlatformTextSystem {
        std.debug.assert(active == self.shared);
        return self.shared.backend.platform();
    }
    pub fn deinit(self: *BenchTextSystem) void {
        const shared = self.shared;
        std.debug.assert(active == shared);
        shared.refs -= 1;
        if (shared.refs == 0) {
            active = null;
            shared.backend.deinit();
            shared.allocator.destroy(shared);
        }
        self.* = undefined;
    }
};

/// Release on the calling thread. The first lease supplies the allocator,
/// which must outlive every overlapping lease. All leases use the same Io.
pub fn benchTextSystem(a: Allocator, io: std.Io) !BenchTextSystem {
    if (BenchTextSystem.active) |shared| {
        // Stateless allocators are allowed to leave their pointer undefined.
        if (shared.io.vtable != io.vtable or shared.io.userdata != io.userdata) return error.IncompatibleBenchmarkRuntime;
        shared.refs += 1;
        return .{ .shared = shared };
    }
    const shared = try a.create(BenchTextSystem.Shared);
    errdefer a.destroy(shared);
    shared.* = .{ .allocator = a, .io = io, .backend = try currentTextSystem(a, io) };
    BenchTextSystem.active = shared;
    return .{ .shared = shared };
}

/// An owned offscreen renderer. Absence is different from a device error.
pub fn currentHeadlessRenderer(a: Allocator) !?p.PlatformHeadlessRenderer {
    switch (os) {
        .macos => return try @import("metal/headless.zig").create(a, false),
        .windows => {
            const Backend = @import("d3d11.zig").D3D11HeadlessRenderer;
            var renderer = try Backend.init(a);
            errdefer renderer.deinit();
            return try p.PlatformHeadlessRenderer.initOwned(a, renderer);
        },
        .linux, .freebsd => {
            const renderer = try @import("wgpu.zig").WgpuHeadlessRenderer.open(a, .{});
            errdefer renderer.deinit();
            return try renderer.intoPlatform();
        },
        else => return null,
    }
}

pub fn currentPlatform(a: Allocator, io: std.Io, without_display: bool) !p.Platform {
    if (wasm) return webPlatform(a, io, .{});
    switch (@import("builtin").os.tag) {
        .macos => {
            const Backend = @import("macos_platform.zig").MacPlatform(p, @import("macos_window.zig"), @import("apple_dispatcher.zig"));
            const backend = try Backend.init(a, io, without_display, @import("apple_keychain.zig").internet_store);
            errdefer backend.deinit();
            return try p.Platform.initPinned(a, backend);
        },
        .linux, .freebsd, .illumos => return @import("linux_native.zig").currentPlatform(a, io, without_display),
        .windows => return windowsPlatform(a, io, without_display, false),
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

test "ApplicationSession native launch failure returns without a window or explicit quit" {
    switch (@import("builtin").os.tag) {
        .macos, .windows, .linux, .freebsd, .illumos => {},
        else => return error.SkipZigTest,
    }
    const t = std.testing;
    var app = try headless(t.allocator, t.io);
    defer app.deinit();
    const Launch = struct {
        fn fail(_: *@import("app.zig").App) !void {
            return error.LaunchFailed;
        }
    };
    try t.expectError(error.LaunchFailed, app.run(Launch.fail));
    try app.check();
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
    app.setQuitMode(.last_window_closed);
    const Launch = struct {
        completed: bool = false,
        const Finish = struct {
            launch: *bool,
            pub fn call(self: *@This(), w: *Window, _: *App) void {
                self.launch.* = w.scene().quads.items.len == 1;
                w.removeWindow();
            }
        };
        pub fn call(self: *@This(), cx: *App) !void {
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

test "platform factory keeps a stand-alone executor alive while jobs are running" {
    if (os != .macos and os != .linux and os != .freebsd and os != .windows) return error.SkipZigTest;
    const t = std.testing;
    const Work = struct {
        pub const Output = std.Thread.Id;
        pub fn run(_: *@This()) Output {
            return std.Thread.getCurrentId();
        }
    };
    var runtime = try backgroundExecutor(t.allocator, t.io);
    defer runtime.deinit();
    var task = try runtime.executor.spawnBlocking(Work{});
    defer task.deinit();
    const foreground = runtime.platform.foregroundExecutor();
    defer foreground.deinit();
    const id = try foreground.blockWithTimeout(.fromSeconds(10), &task) orelse return error.JobTimedOut;
    try t.expect(id != std.Thread.getCurrentId());
}

test "platform text leases share the calling thread backend until the last release" {
    if (os != .macos and os != .linux and os != .freebsd and os != .windows) return error.SkipZigTest;
    const t = std.testing;
    var first = try benchTextSystem(t.allocator, t.io);
    defer first.deinit();
    {
        var second = try benchTextSystem(t.allocator, t.io);
        defer second.deinit();
        try t.expect(second.platform().context == first.platform().context);
        var third = try benchTextSystem(std.heap.page_allocator, t.io);
        defer third.deinit();
        try t.expect(first.platform().context == third.platform().context);
        var other = std.Io.Threaded.init(t.allocator, .{});
        defer other.deinit();
        try t.expectError(error.IncompatibleBenchmarkRuntime, benchTextSystem(t.allocator, other.io()));
        var standalone = try currentTextSystem(t.allocator, t.io);
        defer standalone.deinit();
        try t.expect(standalone.platform().context != first.platform().context);
    }
    const names = try first.platform().allFontNames(t.allocator);
    defer @import("text_system.zig").freeFontNames(t.allocator, names);
    try t.expect(names.len != 0);
}

test "platform factory restricts Unix startup to the supplied modes" {
    if (os != .linux and os != .freebsd and os != .illumos) return error.SkipZigTest;
    var app = try linux(std.testing.allocator, std.testing.io, .{ .headless = true });
    defer app.deinit();
    try std.testing.expectEqualStrings("headless", app.runtime.platform.compositorName());
}

test "platform factories expose the active backend contracts" {
    if (os == .macos or os == .windows or os == .linux or os == .freebsd) {
        _ = &visualTestPlatform;
        _ = &currentHeadlessRenderer;
    }
    if (!wasm) {
        try std.testing.expectError(error.UnsupportedPlatform, singleThreadedWeb(std.testing.allocator, std.testing.io));
        try std.testing.expectError(error.UnsupportedPlatform, applicationWithWebBackend(std.testing.allocator, std.testing.io, .auto));
    }
}

test "platform headless renderer retains Metal after the factory and first owner exit" {
    if (os != .macos) return error.SkipZigTest;
    const a = std.testing.allocator;
    var first = (currentHeadlessRenderer(a) catch |err| switch (err) {
        error.NoMetalDevice => return error.SkipZigTest,
        else => return err,
    }) orelse return error.ExpectedMetal;
    var copy = first.clone();
    defer copy.deinit();
    first.deinit();
    var scene = p.Scene.init(a);
    defer scene.deinit();
    try scene.finish();
    var image = try copy.renderSceneToImage(&scene, @import("atlas.zig").deviceSize(6, 7));
    defer image.deinit();
    try std.testing.expectEqual(6 * 7 * 4, image.asBytes().len);
}

test "ApplicationSession native quit takes effect while a foreground task keeps yielding" {
    switch (@import("builtin").os.tag) {
        .macos, .windows, .linux, .freebsd, .illumos => {},
        else => return error.SkipZigTest,
    }
    const t = std.testing;
    const App = @import("app.zig").App;
    const scheduler = @import("scheduler.zig");
    const profiler = @import("profiler.zig");
    try profiler.initThread(t.allocator, "busy-quit", profiler.systemClock(t.io));
    defer profiler.deinitThread();
    const Busy = struct {
        pub const Output = void;
        const limit = 100000;
        polls: *usize,
        pub fn poll(self: *@This(), waker: scheduler.Waker) scheduler.Poll(void) {
            if (self.polls.* == limit) return .{ .ready = {} };
            self.polls.* += 1;
            waker.wakeByRef();
            return .pending;
        }
    };
    const Quit = struct {
        completed: bool = false,
        polls: usize = 0,
        at_quit: ?usize = null,
        const Cleanup = struct {
            pub const Output = void;
            completed: *bool,
            pub fn poll(self: *@This(), _: scheduler.Waker) scheduler.Poll(void) {
                self.completed.* = true;
                return .{ .ready = {} };
            }
        };
        pub fn call(self: *@This(), _: *App) Cleanup {
            self.at_quit = self.polls;
            return .{ .completed = &self.completed };
        }
    };
    const Launch = struct {
        quit: *Quit,
        pub fn call(self: *@This(), cx: *App) !void {
            var hook = try cx.onAppQuit(self.quit);
            hook.detach();
            var task = try cx.foregroundExecutor().spawn(Busy{ .polls = &self.quit.polls });
            task.detach();
            cx.quit();
        }
    };
    var quit: Quit = .{};
    var launch: Launch = .{ .quit = &quit };
    var app = try init(t.allocator, t.io, true, .{ .quit_mode = .explicit });
    defer app.deinit();
    try app.run(&launch);
    try app.check();
    try t.expect(quit.completed);
    try t.expect(quit.at_quit.? < Busy.limit);
}
