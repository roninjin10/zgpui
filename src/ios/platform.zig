//! UIKit platform and system services. Apache-2.0 Zig rewrite of
//! crates/gpui_platform_ios/src/ios/platform.rs at 8033604e6b36.
//! Reuse the Apple credential jobs so copying, blocking work, cancellation
//! and password cleanup follow the same ownership rules as on macOS.
const std = @import("std");
const p = @import("../platform.zig");
const t = p.types;
const keys = @import("../keystroke.zig");
const CursorStyle = @import("../style.zig").CursorStyle;
const clip = @import("../clipboard.zig");
const executor = @import("../executor.zig");
const scheduler = @import("../scheduler.zig");
const dispatcher = @import("../apple_dispatcher.zig");
const apple = @import("../apple_display.zig");
const AppleTextSystem = @import("../apple_text.zig").AppleTextSystem;
const metal = @import("../metal.zig");
const credentials = @import("../macos_platform/credentials.zig");
const Application = @import("application.zig").Application;
const window = @import("window.zig");
const Screens = @import("display.zig").Screens;
const n = @import("native.zig");
const Id = n.Id;
const Sel = n.Sel;
const send = n.send;
const Allocator = std.mem.Allocator;
pub const CredentialStore = credentials.Store(p);

extern const UIScreenDidConnectNotification: Id;
extern const UIScreenDidDisconnectNotification: Id;
extern const UIScreenModeDidChangeNotification: Id;
const Observer = n.Class(?*IosPlatform, "GPUIIosScreenObserver", "NSObject");

fn installObserver(cls: Id) !void {
    try n.method(cls, "gpuiScreenChanged:", &screenChanged, "v@:@");
}

/// A deferred task retains only the observer. Shutdown clears its weak link
/// before removal, including for notifications already in the main queue.
const Delivery = struct {
    observer: Id,
    pub const Output = void;
    pub fn poll(self: *Delivery, _: scheduler.Waker) scheduler.Poll(void) {
        if (Observer.state(self.observer).*) |platform| {
            var guard = platform.application.weak.clone();
            defer guard.deinit();
            _ = platform.displays_changed.invoke(.{});
        }
        return .{ .ready = {} };
    }
    pub fn deinit(self: *Delivery) void {
        n.release(self.observer);
    }
};

fn screenChanged(obj: Id, cmd: Sel, _: ?Id) callconv(.c) void {
    if (!n.onMain()) {
        send(void, obj, "performSelectorOnMainThread:withObject:waitUntilDone:", .{ cmd, n.nil, false });
        return;
    }
    const platform = Observer.state(obj).* orelse return;
    var task = platform.foreground.spawn(Delivery{ .observer = n.retain(obj) }) catch |err| {
        n.release(obj);
        return n.report(err);
    };
    task.detach();
}

fn isWebUrl(url: []const u8) bool {
    return std.mem.startsWith(u8, url, "https://") or std.mem.startsWith(u8, url, "http://");
}

fn auxiliaryPath(a: Allocator, bundle: []const u8, name: []const u8) !p.Path {
    if (std.mem.startsWith(u8, name, "/")) return .init(a, name);
    const sep: []const u8 = if (bundle.len == 0 or std.mem.endsWith(u8, bundle, "/")) "" else "/";
    return .{ .allocator = a, .bytes = try std.mem.concat(a, u8, &.{ bundle, sep, name }) };
}

/// A stable main-thread backend owned by the returned p.Platform binding.
pub const IosPlatform = struct {
    allocator: Allocator,
    application: Application,
    foreground: executor.ForegroundExecutor,
    owned_dispatcher: ?*dispatcher.AppleDispatcher = null,
    text: AppleTextSystem,
    renderer: metal.Context,
    keychain: CredentialStore,
    screens: Screens = .{},
    observer: Id,
    displays_changed: p.Slot(p.VoidCallback) = .{},
    thermal: ?apple.ProcessInfoObserver = null,
    power: ?apple.ProcessInfoObserver = null,
    thermal_callback: p.Slot(p.VoidCallback) = .{},
    power_callback: p.Slot(p.VoidCallback) = .{},

    /// Return one owned reference. Application.init clones it. The allocator
    /// and Io must outlive application, platform, pending work and GPU frames.
    pub fn init(a: Allocator, io: std.Io, store: CredentialStore) !p.Platform {
        if (@import("builtin").os.tag != .ios) return error.UnsupportedPlatform;
        if (!n.onMain()) return error.NotMainThread;
        const backend = try dispatcher.AppleDispatcher.initHosted(a, io);
        errdefer {
            backend.shutdown();
            backend.deinit();
        }
        const foreground = try executor.ForegroundExecutor.init(backend.dispatcher());
        defer foreground.deinit();
        const platform = try initWithExecutor(a, io, foreground, store);
        const self: *IosPlatform = @ptrCast(@alignCast(platform.impl.context));
        self.owned_dispatcher = backend;
        return platform;
    }

    /// Borrow an existing foreground session, retaining it on success.
    pub fn initWithExecutor(a: Allocator, io: std.Io, fg: executor.ForegroundExecutor, store: CredentialStore) !p.Platform {
        if (@import("builtin").os.tag != .ios) return error.UnsupportedPlatform;
        if (!n.onMain()) return error.NotMainThread;
        const pool = n.Pool.init();
        defer pool.deinit();
        try Observer.register(installObserver);
        const observer = try Observer.new(null);
        errdefer n.release(observer);
        const context = try metal.InstanceBufferPool.init(a);
        errdefer context.deinit();
        const foreground = fg.clone();
        errdefer foreground.deinit();
        var text = AppleTextSystem.init(a, io);
        errdefer text.deinit();
        const owned = try p.Platform.initOwned(a, IosPlatform{
            .allocator = a,
            .application = .{ .allocator = a },
            .foreground = foreground,
            .text = text,
            .renderer = context,
            .keychain = store,
            .observer = observer,
        });
        const self: *IosPlatform = @ptrCast(@alignCast(owned.impl.context));
        self.application.weak = owned;
        Observer.state(observer).* = self;
        for ([_]Id{ UIScreenDidConnectNotification, UIScreenDidDisconnectNotification, UIScreenModeDidChangeNotification }) |name|
            n.observe(observer, "gpuiScreenChanged:", name);
        return owned;
    }

    pub fn deinit(self: *IosPlatform) void {
        const pool = n.Pool.init();
        defer pool.deinit();
        Observer.state(self.observer).* = null;
        n.removeObserver(self.observer);
        n.release(self.observer);
        if (self.thermal) |*observer| observer.deinit();
        if (self.power) |*observer| observer.deinit();
        self.application.deinit();
        if (self.owned_dispatcher) |owner| {
            owner.shutdown();
            owner.deinit();
        }
        self.displays_changed.deinit();
        self.thermal_callback.deinit();
        self.power_callback.deinit();
        self.screens.deinit(self.allocator);
        self.text.deinit();
        self.renderer.deinit();
        self.foreground.deinit();
    }

    pub fn platformInfo(_: *IosPlatform) t.PlatformInfo {
        return .{ .os = .ios, .target = .native };
    }
    pub fn foregroundExecutor(self: *IosPlatform) executor.ForegroundExecutor {
        return self.foreground.clone();
    }
    pub fn textSystem(self: *IosPlatform) p.PlatformTextSystem {
        return self.text.platform();
    }
    pub fn run(self: *IosPlatform, launch: p.VoidCallback) void {
        const pool = n.Pool.init();
        defer pool.deinit();
        var guard = self.application.weak.clone();
        defer guard.deinit();
        self.application.run(launch) catch |err| n.report(err);
    }
    pub fn quitsAfterLastWindowByDefault(_: *IosPlatform) bool {
        return false;
    }
    pub fn quit(_: *IosPlatform) void {
        std.log.warn("UIKit controls termination of iOS applications", .{});
    }
    pub fn restart(_: *IosPlatform, _: ?[]const u8, _: []const []const u8) void {
        std.log.warn("iOS applications cannot restart themselves", .{});
    }
    pub fn onQuit(self: *IosPlatform, cb: p.PredicateCallback) void {
        self.application.callbacks.quit.replace(cb);
    }
    pub fn onAppLifecycle(self: *IosPlatform, cb: p.LifecycleCallback) void {
        self.application.callbacks.lifecycle.replace(cb);
    }
    pub fn onMemoryWarning(self: *IosPlatform, cb: p.VoidCallback) void {
        self.application.callbacks.memory.replace(cb);
    }
    pub fn onOpenUrls(self: *IosPlatform, cb: p.OpenUrlsCallback) void {
        self.application.callbacks.urls.replace(cb);
    }
    pub fn onDisplaysChanged(self: *IosPlatform, cb: p.VoidCallback) void {
        self.displays_changed.replace(cb);
    }
    pub fn displays(self: *IosPlatform) []const p.PlatformDisplay {
        const pool = n.Pool.init();
        defer pool.deinit();
        self.screens.refresh(self.allocator) catch |err| n.report(err);
        return self.screens.items;
    }
    pub fn primaryDisplay(self: *IosPlatform) ?p.PlatformDisplay {
        const pool = n.Pool.init();
        defer pool.deinit();
        return self.screens.primaryDisplay(self.allocator) catch |err| {
            n.report(err);
            return null;
        };
    }
    pub fn activeWindow(self: *IosPlatform) ?t.WindowId {
        return self.application.activeWindow();
    }
    pub fn openWindow(self: *IosPlatform, handle: t.WindowId, options: t.WindowParams) !p.PlatformWindow {
        var result = try window.IosWindow.init(&self.application, self.foreground, self.renderer, handle);
        errdefer result.deinit();
        switch (options.window_bounds) {
            .maximized => try result.zoom(),
            .fullscreen => try result.toggleFullscreen(),
            .windowed => {},
        }
        return result;
    }

    fn rootController(self: *IosPlatform) ?Id {
        if (self.application.scene) |scene| {
            const windows = n.get(scene, "windows") orelse return null;
            const count = send(usize, windows, "count", .{});
            for (0..count) |i| {
                const win = send(?Id, windows, "objectAtIndex:", .{i}) orelse continue;
                if (send(bool, win, "isKeyWindow", .{})) return n.get(win, "rootViewController");
            }
            return n.get(n.get(windows, "firstObject"), "rootViewController");
        }
        return n.get(n.get(n.get(n.class("UIApplication"), "sharedApplication"), "keyWindow"), "rootViewController");
    }
    pub fn windowAppearance(self: *IosPlatform) t.WindowAppearance {
        return window.appearanceFor(self.rootController());
    }
    pub fn activate(self: *IosPlatform, _: bool) void {
        const safari = n.lookup("SFSafariViewController") orelse return;
        var controller = self.rootController() orelse return;
        while (n.get(controller, "presentedViewController")) |presented| {
            if (n.isKind(presented, safari)) {
                send(void, presented, "dismissViewControllerAnimated:completion:", .{ true, n.nil });
                return;
            }
            controller = presented;
        }
    }
    pub fn openUrl(self: *IosPlatform, url: []const u8) void {
        const pool = n.Pool.init();
        defer pool.deinit();
        const value = n.string(url) catch |err| return n.report(err);
        const native = send(?Id, n.class("NSURL"), "URLWithString:", .{value}) orelse return n.report(error.InvalidUrl);
        if (isWebUrl(url)) {
            if (self.rootController()) |root| {
                var controller = root;
                while (n.get(controller, "presentedViewController")) |next| controller = next;
                if (n.lookup("SFSafariViewController")) |safari| {
                    if (n.create(safari, "initWithURL:", .{native})) |browser| {
                        defer n.release(browser);
                        send(void, controller, "presentViewController:animated:completion:", .{ browser, true, n.nil });
                        return;
                    } else |err| n.report(err);
                }
            }
        }
        const application = n.get(n.class("UIApplication"), "sharedApplication") orelse return;
        const options = n.get(n.class("NSDictionary"), "dictionary") orelse return;
        send(void, application, "openURL:options:completionHandler:", .{ native, options, n.nil });
    }

    pub fn appPath(self: *IosPlatform) !p.Path {
        const pool = n.Pool.init();
        defer pool.deinit();
        const path = n.get(n.get(n.class("NSBundle"), "mainBundle"), "bundlePath") orelse return error.MissingBundle;
        return .init(self.allocator, n.utf8(path) orelse return error.InvalidBundlePath);
    }
    pub fn pathForAuxiliaryExecutable(self: *IosPlatform, name: []const u8) !p.Path {
        var bundle = try self.appPath();
        defer bundle.deinit();
        return auxiliaryPath(self.allocator, bundle.bytes, name);
    }
    pub fn keyboardLayout(_: *IosPlatform) keys.PlatformKeyboardLayout {
        return .{ .id = "ios-default", .name = "iOS Default" };
    }
    pub fn readClipboard(self: *IosPlatform, kind: clip.ClipboardKind) ?clip.ClipboardItem {
        if (kind != .standard) return null;
        const pool = n.Pool.init();
        defer pool.deinit();
        const pasteboard = n.get(n.class("UIPasteboard"), "generalPasteboard") orelse return null;
        const str = n.get(pasteboard, "string") orelse return null;
        return clip.ClipboardItem.newString(self.allocator, n.utf8(str) orelse return null) catch |err| {
            n.report(err);
            return null;
        };
    }
    pub fn writeClipboard(self: *IosPlatform, kind: clip.ClipboardKind, value: clip.ClipboardItem) void {
        var item = value;
        defer item.deinit();
        if (kind != .standard) return;
        const bytes = (item.text(self.allocator) catch |err| return n.report(err)) orelse return;
        defer self.allocator.free(bytes);
        const pool = n.Pool.init();
        defer pool.deinit();
        const pasteboard = n.get(n.class("UIPasteboard"), "generalPasteboard") orelse return;
        send(void, pasteboard, "setString:", .{n.string(bytes) catch |err| return n.report(err)});
    }
    pub fn writeCredentials(self: *IosPlatform, url: []const u8, username: []const u8, password: []const u8) p.ResultTask {
        return credentials.Job(p, .write).start(self.allocator, self.foreground, self.keychain, url, username, password);
    }
    pub fn writeCredentialsIfNotExists(self: *IosPlatform, url: []const u8, username: []const u8, password: []const u8) p.AtomicWriteTask {
        return credentials.Job(p, .create).start(self.allocator, self.foreground, self.keychain, url, username, password);
    }
    pub fn readCredentials(self: *IosPlatform, url: []const u8) p.CredentialsTask {
        return credentials.Job(p, .read).start(self.allocator, self.foreground, self.keychain, url, "", "");
    }
    pub fn deleteCredentials(self: *IosPlatform, url: []const u8) p.ResultTask {
        return credentials.Job(p, .delete).start(self.allocator, self.foreground, self.keychain, url, "", "");
    }
    pub fn preventAppNap(_: *IosPlatform, reason: []const u8) t.ActivityGuard {
        return dispatcher.AppleActivity.preventAppNap(reason) catch |err| {
            n.report(err);
            return .noop();
        };
    }
    pub fn thermalState(_: *IosPlatform) t.ThermalState {
        return apple.thermalState();
    }
    pub fn powerMode(_: *IosPlatform) t.PowerMode {
        return apple.powerMode();
    }
    fn observe(self: *IosPlatform, comptime name: []const u8, comptime install: anytype, cb: p.VoidCallback) void {
        const Handler = struct {
            fn deliver(raw: ?Id) void {
                const platform: *IosPlatform = @ptrCast(@alignCast(raw.?));
                var guard = platform.application.weak.clone();
                defer guard.deinit();
                _ = @field(platform, name ++ "_callback").invoke(.{});
            }
        };
        const observer = &@field(self, name);
        const next = install(self.allocator, self.foreground.inner, .{ .context = self, .call = Handler.deliver }) catch |err| {
            p.discard(cb);
            return n.report(err);
        };
        if (observer.*) |*old| old.deinit();
        observer.* = next;
        @field(self, name ++ "_callback").replace(cb);
    }
    pub fn onThermalStateChange(self: *IosPlatform, cb: p.VoidCallback) void {
        self.observe("thermal", apple.observeThermalState, cb);
    }
    pub fn onPowerModeChange(self: *IosPlatform, cb: p.VoidCallback) void {
        self.observe("power", apple.observePowerMode, cb);
    }

    // iOS registers schemes via Info.plist. Scenes handle reopening and the
    // system owns pointer visibility. Preserve GPUI's unsupported operations.
    pub fn registerUrlScheme(_: *IosPlatform, _: []const u8) p.ResultTask {
        return .ready({});
    }
    pub fn promptForPaths(_: *IosPlatform, _: t.PathPromptOptions) p.PathsTask {
        return .ready(.{ .failure = error.FilePickerUnsupported });
    }
    pub fn promptForNewPath(_: *IosPlatform, _: []const u8, _: ?[]const u8) p.NewPathTask {
        return .ready(.{ .failure = error.SaveDialogUnsupported });
    }
    pub fn preventIdleSleep(_: *IosPlatform, _: []const u8) p.ActivityTask {
        return .ready(.{ .failure = error.IdleSleepPreventionUnsupported });
    }
    pub fn onReopen(_: *IosPlatform, cb: p.VoidCallback) void {
        p.discard(cb);
    }
    pub fn onKeyboardLayoutChange(_: *IosPlatform, cb: p.VoidCallback) void {
        p.discard(cb);
    }
    pub fn revealPath(_: *IosPlatform, _: []const u8) void {}
    pub fn openWithSystem(_: *IosPlatform, _: []const u8) void {}
    pub fn setCursorStyle(_: *IosPlatform, _: CursorStyle) void {}
    pub fn hideCursorUntilMouseMoves(_: *IosPlatform) void {}
    pub fn isCursorVisible(_: *IosPlatform) bool {
        return false;
    }
    pub fn shouldAutoHideScrollbars(_: *IosPlatform) bool {
        return true;
    }
};

test "ios.platform web URLs and auxiliary paths follow upstream dispatch" {
    const testing = std.testing;
    try testing.expect(isWebUrl("http://example.com"));
    try testing.expect(isWebUrl("https://example.com?a=b#section"));
    try testing.expect(!isWebUrl("HTTPS://example.com"));
    try testing.expect(!isWebUrl("example://deep-link"));
    var relative = try auxiliaryPath(testing.allocator, "/App.app", "helper");
    defer relative.deinit();
    try testing.expectEqualStrings("/App.app/helper", relative.bytes);
    var absolute = try auxiliaryPath(testing.allocator, "/App.app", "/override");
    defer absolute.deinit();
    try testing.expectEqualStrings("/override", absolute.bytes);
}

const SyntheticStore = struct {
    pub fn writeCredentials(url: []const u8, username: []const u8, bytes: []const u8) !void {
        if (!std.mem.eql(u8, url, "fixture") or !std.mem.eql(u8, username, "user") or !std.mem.eql(u8, bytes, "abc")) return error.TruncatedInput;
    }
    pub fn writeCredentialsIfNotExists(url: []const u8, username: []const u8, bytes: []const u8) !bool {
        try writeCredentials(url, username, bytes);
        return false;
    }
    pub fn readCredentials(a: Allocator, url: []const u8) !?p.Credentials {
        if (std.mem.eql(u8, url, "missing")) return null;
        return try .init(a, "user", "abc");
    }
    pub fn deleteCredentials(_: []const u8) !void {
        return error.SyntheticFailure;
    }
};

test "ios.platform synthetic credential jobs own input and propagate missing, conflict and error" {
    const testing = std.testing;
    var rt = try scheduler.TestRuntime.init(testing.allocator, testing.io, .{});
    defer rt.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(rt.scheduler().foreground());
    defer fg.deinit();
    // No UIKit, Apple dispatcher, accounts or keychain are used by these jobs.
    const store = CredentialStore.from(SyntheticStore);
    var bytes = "abc".*;
    var write = credentials.Job(p, .write).start(testing.allocator, fg, store, "fixture", "user", &bytes);
    defer write.deinit();
    var create = credentials.Job(p, .create).start(testing.allocator, fg, store, "fixture", "user", &bytes);
    defer create.deinit();
    @memset(&bytes, 0);
    var read = credentials.Job(p, .read).start(testing.allocator, fg, store, "fixture", "", "");
    defer read.deinit();
    var missing = credentials.Job(p, .read).start(testing.allocator, fg, store, "missing", "", "");
    defer missing.deinit();
    var delete = credentials.Job(p, .delete).start(testing.allocator, fg, store, "fixture", "", "");
    defer delete.deinit();
    var cancelled = credentials.Job(p, .read).start(testing.allocator, fg, store, "fixture", "", "");
    cancelled.deinit();
    try rt.scheduler().run();
    try write.poll(.noop).ready;
    try testing.expect(!try create.poll(.noop).ready);
    try testing.expectError(error.SyntheticFailure, delete.poll(.noop).ready);
    var result = read.poll(.noop).ready;
    defer result.deinit();
    try testing.expectEqualStrings("abc", result.success.?.password);
    var absent = missing.poll(.noop).ready;
    defer absent.deinit();
    try testing.expectEqual(null, absent.success);
}
