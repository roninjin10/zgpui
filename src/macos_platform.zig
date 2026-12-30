//! Native macOS platform. Apache-2.0 Zig rewrite of zed-industries/gpui
//! crates/gpui_platform_macos/src/{gpui_platform_macos,platform}.rs at
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Instantiate MacPlatform(platform, macos_window, apple_dispatcher) with
//! the corresponding Zig modules. Call init on main with a thread-safe
//! allocator, Io, headless flag and CredentialStore(platform). The returned
//! pointer owns the backend. Its platform() view implements Platform.
//! Windows and borrowed views must be released
//! before deinit. Keep Io and the allocator alive through detached tasks,
//! native completion blocks and GPU work. To observe notification cleanup,
//! take shutdownNotifications() before deinit and wait off the main thread.
//!
//! Use applicationHandle() for early access to the shared application.
//! Calling NSApplication.sharedApplication first creates the wrong class.
//! Cocoa screen coordinates start at the lower left of the primary display.
//! Window conversion, IME and input events are handled by macos_window.
//!
//! Link -lc -lobjc -framework AppKit -framework Foundation -framework Carbon
//! -framework CoreFoundation -framework CoreText -framework CoreGraphics
//! -framework ColorSync -framework CoreVideo -framework Metal -framework QuartzCore
//! -framework UserNotifications -framework UniformTypeIdentifiers.
//! The optional one-shot capture API loads ScreenCaptureKit on demand.
//! Filter standalone tests with --test-filter macos_platform to exclude other
//! modules' device, notification and pasteboard fixtures.
const std = @import("std");
const n = @import("macos_platform/native.zig");
const application = @import("macos_platform/application.zig");
const menu = @import("macos_platform/menus.zig");
const paths = @import("macos_platform/paths.zig");
const Reply = @import("macos_platform/completion.zig").Reply;
const credentials = @import("macos_platform/credentials.zig");
const windows = @import("macos_platform/window.zig");
const t = @import("platform_types.zig");
const keys = @import("keystroke.zig");
const Keymap = @import("keymap.zig").Keymap;
const CursorStyle = @import("style.zig").CursorStyle;
const SharedString = @import("shared_string.zig").SharedString;
const events = @import("macos_events.zig");
const display = @import("apple_display.zig");
const services = @import("macos_services.zig");
const clip = @import("clipboard.zig");
const executor = @import("executor.zig");
const metal = @import("metal.zig");
const Id = n.Id;
const send = n.send;
const Allocator = std.mem.Allocator;
pub const CredentialStore = credentials.Store;
pub const screen_capture = @import("macos_platform/capture.zig");
pub const NSRange = n.NSRange;
pub const AppleTextSystem = @import("apple_text.zig").AppleTextSystem;
pub const MacDisplay = display.MacDisplay;
pub const MacKeyboardLayout = events.MacKeyboardLayout;
pub const metal_renderer = struct {
    pub const MetalHeadlessRenderer = metal.MetalHeadlessRenderer;
    pub const SurfaceBounds = metal.SurfaceBounds;
};

fn report(err: anyerror) void {
    std.log.warn("macOS platform operation failed ({s})", .{@errorName(err)});
}

fn number(window: ?Id) ?isize {
    return send(isize, window orelse return null, "windowNumber", .{});
}

fn CallbackSlots(comptime p: type) type {
    const Void = p.Slot(p.VoidCallback);
    return struct {
        launch: Void = .{},
        quit: p.Slot(p.PredicateCallback) = .{},
        reopen: Void = .{},
        keyboard: Void = .{},
        displays: Void = .{},
        sleep: Void = .{},
        wake: Void = .{},
        lifecycle: p.Slot(p.LifecycleCallback) = .{},
        urls: p.Slot(p.OpenUrlsCallback) = .{},
        menu_open: Void = .{},
        command: p.Slot(p.MenuActionCallback) = .{},
        validate: p.Slot(p.ValidateMenuCallback) = .{},
        notification: p.Slot(p.NotificationCallback) = .{},
        thermal: Void = .{},
        power: Void = .{},

        fn deinit(self: *@This()) void {
            inline for (@typeInfo(@This()).@"struct".field_names) |field| @field(self, field).deinit();
        }
    };
}

/// Main-thread platform. The Apple dispatcher owns queued work independently
/// of the caller. The pinned address is shared with the Objective-C delegate.
pub fn MacPlatform(comptime p: type, comptime w: type, comptime apple: type) type {
    return struct {
        const Self = @This();
        pub const Platform = p.Platform;
        pub const Window = p.PlatformWindow;
        const Headless = p.HeadlessWindows;
        a: Allocator,
        io: std.Io,
        foreground: executor.ForegroundExecutor,
        owned_dispatcher: ?*apple.AppleDispatcher = null,
        text: AppleTextSystem,
        renderer: metal.Context,
        keychain: CredentialStore(p),
        headless: ?Headless,
        app: application.Application,
        callbacks: CallbackSlots(p) = .{},
        menus: menu.Menus = .{},
        cursor_visible: std.atomic.Value(bool) = .init(true),
        clipboards: services.Clipboards,
        boards_open: bool = false,
        notifications: services.SystemNotificationState,
        thermal: ?display.ProcessInfoObserver = null,
        power: ?display.ProcessInfoObserver = null,
        layout: ?*MacKeyboardLayout = null,
        layouts: std.ArrayList(*MacKeyboardLayout) = .empty,
        screens: std.ArrayList(*MacDisplay) = .empty,
        screen_views: [32]p.PlatformDisplay = undefined,
        stack: []const t.WindowId = &.{},
        debug_arena: std.heap.ArenaAllocator,

        /// Construct the Apple foreground session and pin its platform on main.
        /// The caller owns the returned pointer and releases it with deinit.
        pub fn init(a: Allocator, io: std.Io, headless: bool, store: CredentialStore(p)) !*Self {
            try n.checkMain();
            const dispatcher = try apple.AppleDispatcher.initHosted(a, io);
            errdefer {
                dispatcher.shutdown();
                dispatcher.deinit();
            }
            const foreground = try executor.ForegroundExecutor.init(dispatcher.dispatcher());
            defer foreground.deinit();
            const self = try initWithExecutor(a, io, foreground, headless, store);
            self.owned_dispatcher = dispatcher;
            return self;
        }

        /// The supplied foreground session is borrowed and cloned on success.
        pub fn initWithExecutor(a: Allocator, io: std.Io, fg: executor.ForegroundExecutor, headless: bool, store: CredentialStore(p)) !*Self {
            try n.checkMain();
            const self = try a.create(Self);
            errdefer a.destroy(self);
            const renderer = try metal.InstanceBufferPool.init(a);
            errdefer renderer.deinit();
            const virtual = if (headless) try Headless.init(a, fg) else null;
            self.* = .{
                .a = a,
                .io = io,
                .foreground = fg.clone(),
                .headless = virtual,
                .renderer = renderer,
                .text = .init(a, io),
                .keychain = store,
                .app = .{ .context = self, .handle = handle, .headless = headless },
                .notifications = .init(a),
                .clipboards = .{ .allocator = a, .standard = null, .find = null },
                .debug_arena = .init(a),
            };
            self.app.dock = &self.menus.dock_menu;
            return self;
        }

        pub fn deinit(self: *Self) void {
            n.checkMain() catch @panic("MacPlatform.deinit must run on main");
            const pool = n.Pool.init();
            defer pool.deinit();
            self.app.deinit();
            if (self.thermal) |*observer| observer.deinit();
            if (self.power) |*observer| observer.deinit();
            if (self.owned_dispatcher) |owner| {
                owner.shutdown();
                owner.deinit();
            }
            self.notifications.deinit();
            self.callbacks.deinit();
            self.menus.deinit(self.a);
            self.clipboards.deinit();
            if (self.headless) |*virtual| virtual.deinit();
            self.a.free(self.stack);
            for (self.screens.items) |screen| self.a.destroy(screen);
            self.screens.deinit(self.a);
            for (self.layouts.items) |layout| {
                layout.deinit(self.a);
                self.a.destroy(layout);
            }
            self.layouts.deinit(self.a);
            self.debug_arena.deinit();
            self.text.deinit();
            self.renderer.deinit();
            self.foreground.deinit();
            self.a.destroy(self);
        }

        /// Borrow GPUIApplication on the main thread. The first access
        /// registers the native classes without installing a delegate.
        pub fn applicationHandle(self: *Self) !Id {
            if (self.app.headless) return error.NoApplication;
            return application.shared();
        }

        /// Borrow this pinned backend through the portable runtime interface.
        pub fn platform(self: *Self) Platform {
            return .init(self);
        }
        pub fn platformInfo(_: *Self) t.PlatformInfo {
            return .{ .os = .mac, .target = .native };
        }
        pub fn foregroundExecutor(self: *Self) executor.ForegroundExecutor {
            return self.foreground.clone();
        }
        pub fn backgroundExecutor(self: *Self) executor.BackgroundExecutor {
            return self.foreground.backgroundExecutor();
        }
        pub fn textSystem(self: *Self) p.PlatformTextSystem {
            return self.text.platform();
        }
        pub fn quitsAfterLastWindowByDefault(_: *Self) bool {
            return false;
        }
        pub fn run(self: *Self, launch: p.VoidCallback) void {
            self.runChecked(launch) catch |err| report(err);
        }
        /// Consume launch even if startup fails. Returning from this method
        /// marks the end of the native or headless run loop.
        pub fn runChecked(self: *Self, launch: p.VoidCallback) !void {
            if (self.app.running) {
                p.discard(launch);
                return error.AlreadyRunning;
            }
            self.callbacks.launch.replace(launch);
            defer self.callbacks.launch.deinit();
            try self.app.run();
        }
        pub fn quit(self: *Self) void {
            self.app.quit();
        }
        pub fn restart(self: *Self, binary: ?[]const u8, args: []const []const u8) void {
            paths.restart(self.a, self.io, binary, args) catch |err| return report(err);
            self.quit();
        }
        pub fn activate(self: *Self, ignore: bool) void {
            if (!self.app.headless) send(void, application.shared() catch |err| return report(err), "activateIgnoringOtherApps:", .{n.boolean(ignore)});
        }
        fn visibility(self: *Self, comptime selector: [:0]const u8) void {
            if (!self.app.headless) send(void, application.shared() catch |err| return report(err), selector, .{n.nil});
        }
        pub fn hide(self: *Self) void {
            self.visibility("hide:");
        }
        pub fn hideOtherApps(self: *Self) void {
            self.visibility("hideOtherApplications:");
        }
        pub fn unhideOtherApps(self: *Self) void {
            self.visibility("unhideAllApplications:");
        }
        pub fn setInitialWindowing(self: *Self, request: t.WindowingRequest) void {
            self.app.setPolicy(application.policyFor(request));
        }
        pub fn requestWindowing(self: *Self, request: t.WindowingRequest) p.ResultTask {
            return .ready(self.app.request(request));
        }
        pub fn setActivationPolicy(self: *Self, policy: t.ActivationPolicy) void {
            self.app.setPolicy(policy);
        }
        pub fn graphicalEnvironment(self: *Self) ?t.GraphicalEnvironment {
            return if (self.app.headless or self.app.policy != .regular) null else .{};
        }

        fn handle(context: Id, event: application.Event) bool {
            const self: *Self = @ptrCast(@alignCast(context));
            const a = self.a;
            const hooks = &self.callbacks;
            switch (event) {
                .launch => _ = hooks.launch.invokeOnce(.{}),
                .quit => _ = hooks.quit.invoke(.{}),
                .keyboard => {
                    self.layout = null;
                    _ = hooks.keyboard.invoke(.{});
                },
                inline .displays, .sleep, .wake, .reopen, .menu_open => |_, tag| _ = @field(hooks, @tagName(tag)).invoke(.{}),
                inline .active, .inactive, .background, .foreground => |_, tag| _ = hooks.lifecycle.invoke(.{@field(t.AppLifecyclePhase, @tagName(tag))}),
                .urls => |array| {
                    const urls = paths.absoluteUrls(a, array) catch |err| {
                        report(err);
                        return false;
                    };
                    defer a.free(urls);
                    _ = hooks.urls.invoke(.{urls});
                },
                .command, .validate => {
                    const tag = if (event == .command) event.command else send(isize, event.validate, "tag", .{});
                    const entry = (self.menus.copyEntry(a, tag) catch |err| {
                        report(err);
                        return false;
                    }) orelse return false;
                    defer entry.action.deinit(a);
                    if (event == .command) {
                        _ = hooks.command.invoke(.{&entry.action});
                    } else {
                        const result = hooks.validate.invoke(.{ a, &entry.action }) orelse return false;
                        var state = (result catch |err| {
                            report(err);
                            return false;
                        }) orelse return false;
                        defer state.deinit(a);
                        menu.setShortcut(event.validate, if (state.binding) |*binding| binding else null) catch |err| report(err);
                        return !entry.disabled and state.enabled;
                    }
                },
            }
            return true;
        }

        pub fn onQuit(self: *Self, cb: p.PredicateCallback) void {
            self.callbacks.quit.replace(cb);
        }
        pub fn onReopen(self: *Self, cb: p.VoidCallback) void {
            self.callbacks.reopen.replace(cb);
        }
        pub fn onAppLifecycle(self: *Self, cb: p.LifecycleCallback) void {
            self.callbacks.lifecycle.replace(cb);
        }
        pub fn onDisplaysChanged(self: *Self, cb: p.VoidCallback) void {
            self.callbacks.displays.replace(cb);
        }
        pub fn onKeyboardLayoutChange(self: *Self, cb: p.VoidCallback) void {
            self.callbacks.keyboard.replace(cb);
        }
        pub fn onOpenUrls(self: *Self, cb: p.OpenUrlsCallback) void {
            self.callbacks.urls.replace(cb);
        }
        pub fn onSystemSleep(self: *Self, cb: p.VoidCallback) void {
            self.callbacks.sleep.replace(cb);
            self.app.ensurePowerObservers();
        }
        pub fn onSystemWake(self: *Self, cb: p.VoidCallback) void {
            self.callbacks.wake.replace(cb);
            self.app.ensurePowerObservers();
        }
        pub fn onAppMenuAction(self: *Self, cb: p.MenuActionCallback) void {
            self.callbacks.command.replace(cb);
        }
        pub fn onValidateAppMenuCommand(self: *Self, cb: p.ValidateMenuCallback) void {
            self.callbacks.validate.replace(cb);
        }
        pub fn onWillOpenAppMenu(self: *Self, cb: p.VoidCallback) void {
            self.callbacks.menu_open.replace(cb);
        }
        pub fn installMenus(self: *Self, configs: []const t.Menu, map: *const Keymap) void {
            if (self.app.headless) return;
            const app = application.shared() catch |err| return report(err);
            const delegate = self.app.getDelegate() catch |err| return report(err);
            self.menus.install(self.a, app, delegate, map, .main, configs) catch |err| report(err);
        }
        pub fn setDockMenu(self: *Self, items: []const t.MenuItem, map: *const Keymap) void {
            if (self.app.headless) return;
            const app = application.shared() catch |err| return report(err);
            const delegate = self.app.getDelegate() catch |err| return report(err);
            self.menus.install(self.a, app, delegate, map, .dock, items) catch |err| return report(err);
        }

        // Keep previously issued display and keyboard views stable across
        // hot-plug and input-source changes, interning identical snapshots.
        fn screenView(self: *Self, value: MacDisplay) !p.PlatformDisplay {
            for (self.screens.items) |screen| if (screen.id() == value.id()) return .init(screen);
            try self.screens.ensureUnusedCapacity(self.a, 1);
            const screen = try self.a.create(MacDisplay);
            screen.* = value;
            self.screens.appendAssumeCapacity(screen);
            return .init(screen);
        }
        pub fn primaryDisplay(self: *Self) ?p.PlatformDisplay {
            return self.screenView(MacDisplay.primary() orelse return null) catch |err| {
                report(err);
                return null;
            };
        }
        pub fn displays(self: *Self) []const p.PlatformDisplay {
            var iterator = MacDisplay.all();
            var len: usize = 0;
            while (iterator.next()) |screen| {
                self.screen_views[len] = self.screenView(screen) catch |err| {
                    report(err);
                    break;
                };
                len += 1;
            }
            return self.screen_views[0..len];
        }
        fn currentLayout(self: *Self) !*MacKeyboardLayout {
            if (self.app.launched) if (self.layout) |layout| return layout;
            var value = try MacKeyboardLayout.init(self.a);
            errdefer value.deinit(self.a);
            for (self.layouts.items) |known| {
                if (std.mem.eql(u8, known.id(), value.id()) and std.mem.eql(u8, known.name(), value.name())) {
                    value.deinit(self.a);
                    self.layout = known;
                    return known;
                }
            }
            try self.layouts.ensureUnusedCapacity(self.a, 1);
            const layout = try self.a.create(MacKeyboardLayout);
            layout.* = value;
            self.layouts.appendAssumeCapacity(layout);
            self.layout = layout;
            return layout;
        }
        pub fn keyboardLayout(self: *Self) keys.PlatformKeyboardLayout {
            const layout = self.currentLayout() catch |err| {
                report(err);
                return .{ .id = "", .name = "" };
            };
            return layout.asPlatform();
        }
        pub fn keyboardMapper(self: *Self) keys.PlatformKeyboardMapper {
            return self.keyboardLayout().mapper;
        }
        pub fn activeWindow(self: *Self) ?t.WindowId {
            return if (self.app.headless) null else w.MacWindow.activeWindow();
        }
        pub fn windowStack(self: *Self) ?[]const t.WindowId {
            if (self.app.headless) return null;
            const next = w.MacWindow.orderedWindows(self.a) catch |err| {
                report(err);
                return null;
            };
            self.a.free(self.stack);
            self.stack = next;
            return self.stack;
        }
        pub fn openWindow(self: *Self, id: t.WindowId, options: t.WindowParams) !Window {
            if (self.headless) |virtual| return virtual.open(options, self.windowAppearance());
            if (options.kind == .anchored_popup) return error.PopupNotSupported;
            _ = try application.shared();
            const bg = self.backgroundExecutor();
            defer bg.deinit();
            const native = try w.MacWindow.openMetal(metal, self.a, id, &options, .{
                .io = self.io,
                .background_executor = bg.inner,
                .cursor_visible = &self.cursor_visible,
                .quick_look = w.QuickLook.from(services.QuickLook),
            }, self.renderer);
            errdefer native.deinit();
            if (options.window_bounds == .fullscreen) native.toggleFullscreen();
            return windows.Adapter(p, w).wrap(native, self.foreground);
        }
        // GPUI shares the NSApplication appearance with virtual windows.
        // This does not install a delegate or start the AppKit event loop.
        pub fn windowAppearance(_: *Self) t.WindowAppearance {
            const pool = n.Pool.init();
            defer pool.deinit();
            const app = application.shared() catch |err| {
                report(err);
                return display.windowAppearanceFromNative(n.get(n.class("NSAppearance"), "currentAppearance"));
            };
            return display.windowAppearanceFromNative(n.get(app, "effectiveAppearance"));
        }
        pub fn setWindowAppearance(_: *Self, appearance: ?t.WindowAppearance) void {
            const pool = n.Pool.init();
            defer pool.deinit();
            send(void, application.shared() catch |err| return report(err), "setAppearance:", .{application.appearance(appearance)});
        }
        pub fn setCursorStyle(self: *Self, style: CursorStyle) void {
            if (!self.app.headless) w.setActiveWindowCursorStyle(style);
        }
        pub fn hideCursorUntilMouseMoves(self: *Self) void {
            if (!self.cursor_visible.swap(false, .monotonic)) return;
            if (!self.app.headless) send(void, n.class("NSCursor"), "setHiddenUntilMouseMoves:", .{n.boolean(true)});
        }
        pub fn isCursorVisible(self: *Self) bool {
            return self.cursor_visible.load(.monotonic);
        }
        pub fn shouldAutoHideScrollbars(_: *Self) bool {
            return send(isize, n.class("NSScroller"), "preferredScrollerStyle", .{}) == 1;
        }

        /// Opt-in single-image capture for a display or native window.
        pub fn captureScreen(self: *Self, options: screen_capture.Options) screen_capture.Task {
            return screen_capture.capture(self.a, self.io, self.foreground, options);
        }

        pub fn appPath(self: *Self) !p.Path {
            return .{ .allocator = self.a, .bytes = try paths.appPath(self.a) };
        }
        pub fn pathForAuxiliaryExecutable(self: *Self, name: []const u8) !p.Path {
            return .{ .allocator = self.a, .bytes = try paths.auxiliary(self.a, name) };
        }
        pub fn openUrl(_: *Self, url: []const u8) void {
            paths.openUrl(url) catch |err| report(err);
        }
        pub fn registerUrlScheme(self: *Self, scheme: []const u8) p.ResultTask {
            return paths.registerScheme(self.a, self.io, self.foreground, scheme) catch |err| .ready(err);
        }
        pub fn canSelectMixedFilesAndDirs(_: *Self) bool {
            return true;
        }
        pub fn promptForPaths(self: *Self, options: t.PathPromptOptions) p.PathsTask {
            return paths.Panel(p, false).start(self.a, self.io, self.foreground, options, null);
        }
        pub fn promptForNewPath(self: *Self, directory: []const u8, suggested: ?[]const u8) p.NewPathTask {
            return paths.Panel(p, true).start(self.a, self.io, self.foreground, .{
                .starting_directory = directory,
                .files = true,
                .directories = false,
                .multiple = false,
            }, suggested);
        }
        pub fn revealPath(self: *Self, path: []const u8) void {
            paths.perform(self.a, self.io, self.foreground, .reveal, path) catch |err| report(err);
        }
        pub fn openWithSystem(self: *Self, path: []const u8) void {
            paths.perform(self.a, self.io, self.foreground, .open, path) catch |err| report(err);
        }
        pub fn addRecentDocument(_: *Self, path: []const u8) void {
            paths.addRecent(path) catch |err| report(err);
        }

        pub fn thermalState(_: *Self) t.ThermalState {
            return display.thermalState();
        }
        pub fn powerMode(_: *Self) t.PowerMode {
            return display.powerMode();
        }
        pub fn preventAppNap(_: *Self, reason: []const u8) t.ActivityGuard {
            return apple.AppleActivity.preventAppNap(reason) catch |err| {
                report(err);
                return .noop();
            };
        }
        pub fn preventIdleSleep(_: *Self, reason: []const u8) p.ActivityTask {
            const guard = apple.AppleActivity.begin(reason, apple.ActivityOptions.user_initiated) catch |err| return .ready(.{ .failure = err });
            return .ready(.{ .success = guard });
        }
        fn observe(self: *Self, comptime name: []const u8, comptime install: anytype, cb: p.VoidCallback) void {
            const Handler = struct {
                fn deliver(raw: ?Id) void {
                    const owner: *Self = @ptrCast(@alignCast(raw.?));
                    _ = @field(owner.callbacks, name).invoke(.{});
                }
            };
            const observer = &@field(self, name);
            if (observer.* == null) observer.* = install(self.a, self.foreground.inner, .{ .context = self, .call = Handler.deliver }) catch |err| {
                p.discard(cb);
                return report(err);
            };
            @field(self.callbacks, name).replace(cb);
        }
        pub fn onThermalStateChange(self: *Self, cb: p.VoidCallback) void {
            self.observe("thermal", display.observeThermalState, cb);
        }
        pub fn onPowerModeChange(self: *Self, cb: p.VoidCallback) void {
            self.observe("power", display.observePowerMode, cb);
        }

        // Open the system boards lazily. Creating a platform or setting
        // preferences must not read or change either board.
        fn boards(self: *Self) *services.Clipboards {
            if (!self.boards_open) {
                self.clipboards.standard = services.Pasteboard.general();
                self.clipboards.find = services.Pasteboard.find();
                self.boards_open = true;
            }
            return &self.clipboards;
        }
        pub fn setClipboardImagePreferences(self: *Self, prefs: clip.ClipboardImagePreferences) void {
            self.clipboards.setClipboardImagePreferences(prefs);
        }
        pub fn readClipboard(self: *Self, kind: clip.ClipboardKind) ?clip.ClipboardItem {
            return self.boards().readClipboard(kind);
        }
        pub fn writeClipboard(self: *Self, kind: clip.ClipboardKind, item: clip.ClipboardItem) void {
            self.boards().writeClipboard(kind, item);
        }

        pub fn showSystemNotification(self: *Self, message: t.SystemNotification) void {
            var task = self.notifications.send(.{ .show = message }) catch |err| return report(err);
            task.detach();
        }
        pub fn dismissSystemNotification(self: *Self, tag: []const u8) executor.Task(void) {
            var name = SharedString.init(self.a, tag) catch |err| {
                report(err);
                return .ready({});
            };
            defer name.deinit();
            var task = self.notifications.send(.{ .dismiss = name }) catch |err| {
                report(err);
                return .ready({});
            };
            defer task.deinit();
            if (task.isReady()) return .ready({});
            const pair = Reply(void).init(self.a, self.io, self.foreground) catch |err| {
                report(err);
                return .ready({});
            };
            task.onComplete(pair.sender, struct {
                fn done(raw: ?Id) callconv(.c) void {
                    const reply: *Reply(void) = @ptrCast(@alignCast(raw.?));
                    reply.complete({});
                    reply.release();
                }
            }.done);
            return pair.task;
        }
        pub fn onSystemNotificationResponse(self: *Self, cb: p.NotificationCallback) void {
            self.notifications.onResponse(.{ .context = self, .call_fn = struct {
                fn deliver(raw: ?Id, response: *const t.SystemNotificationResponse) void {
                    const owner: *Self = @ptrCast(@alignCast(raw.?));
                    _ = owner.callbacks.notification.invoke(.{response.*});
                }
            }.deliver }) catch |err| {
                p.discard(cb);
                return report(err);
            };
            self.callbacks.notification.replace(cb);
        }
        /// Disable response delivery now and return a task for queue drain.
        pub fn shutdownNotifications(self: *Self) services.NotificationTask {
            return self.notifications.shutdown();
        }

        pub fn writeCredentials(self: *Self, url: []const u8, username: []const u8, password: []const u8) p.ResultTask {
            return credentials.Job(p, .write).start(self.a, self.foreground, self.keychain, url, username, password);
        }
        pub fn writeCredentialsIfNotExists(self: *Self, url: []const u8, username: []const u8, password: []const u8) p.AtomicWriteTask {
            return credentials.Job(p, .create).start(self.a, self.foreground, self.keychain, url, username, password);
        }
        pub fn readCredentials(self: *Self, url: []const u8) p.CredentialsTask {
            return credentials.Job(p, .read).start(self.a, self.foreground, self.keychain, url, "", "");
        }
        pub fn deleteCredentials(self: *Self, url: []const u8) p.ResultTask {
            return credentials.Job(p, .delete).start(self.a, self.foreground, self.keychain, url, "", "");
        }

        /// Borrowed until the next debugState call.
        pub fn debugState(self: *Self) std.json.Value {
            const pool = n.Pool.init();
            defer pool.deinit();
            const app = if (self.app.headless) null else application.shared() catch null;
            var style: ?CursorStyle = null;
            if (app != null) {
                const current = n.get(n.class("NSCursor"), "currentCursor");
                for (std.enums.values(CursorStyle)) |candidate| {
                    if (w.nativeCursor(candidate) == current) {
                        style = candidate;
                        break;
                    }
                }
            }
            return windows.debugJson(&self.debug_arena, .{
                .current_cursor_style = style,
                .app_is_active = if (app) |obj| n.objc.flag(obj, "isActive", .{}) else false,
                .app_is_hidden = if (app) |obj| n.objc.flag(obj, "isHidden", .{}) else false,
                .app_occlusion_state_visible = if (app) |obj| (send(usize, obj, "occlusionState", .{}) & 2) != 0 else false,
                .key_window_number = number(n.get(app, "keyWindow")),
                .main_window_number = number(n.get(app, "mainWindow")),
                .low_power_mode = self.powerMode() == .low_power,
            });
        }
    };
}

test {
    std.testing.refAllDecls(screen_capture);
    std.testing.refAllDecls(application);
    std.testing.refAllDecls(menu.Menus);
    std.testing.refAllDecls(n);
    std.testing.refAllDecls(paths);
    _ = @import("macos_platform/completion.zig");
}

/// Include with `test { _ = mac.IntegrationTests(platform, macos_window, apple_dispatcher); }`
/// in the assembled Zig tree. All fixtures are headless or synthetic.
pub fn IntegrationTests(comptime p: type, comptime w: type, comptime apple: type) type {
    return struct {
        const Backend = MacPlatform(p, w, apple);
        test {
            _ = paths.IntegrationTests(p);
            _ = windows.IntegrationTests(p, w);
        }
        const testing = std.testing;
        const a = testing.allocator;
        const Action = @import("action.zig").Action;
        const scheduler = @import("scheduler.zig");
        const store: CredentialStore(p) = .{
            .write = Fixture.write,
            .create = Fixture.create,
            .read = Fixture.read,
            .delete = Fixture.delete,
        };
        const Fixture = struct {
            fn write(url: []const u8, name: []const u8, value: []const u8) !void {
                try testing.expectEqualStrings("test", url);
                try testing.expectEqualStrings("name", name);
                try testing.expectEqualStrings("data", value);
            }
            fn create(url: []const u8, name: []const u8, value: []const u8) !bool {
                try write(url, name, value);
                return false;
            }
            fn read(alloc: Allocator, url: []const u8) !?p.Credentials {
                try testing.expectEqualStrings("test", url);
                return try p.Credentials.init(alloc, "name", "data");
            }
            fn delete(url: []const u8) !void {
                try testing.expectEqualStrings("test", url);
                return error.TestDeletionFailed;
            }
        };

        const Counter = struct {
            backend: *Backend,
            launched: usize = 0,
            quits: usize = 0,
            reopens: usize = 0,
            commands: usize = 0,
            fn launch(self: *@This()) void {
                self.launched += 1;
                self.backend.quit();
            }
            fn quit(self: *@This()) bool {
                self.quits += 1;
                return false;
            }
            fn first(self: *@This()) void {
                self.reopens += 1;
                _ = Backend.handle(self.backend, .reopen);
                self.backend.onReopen(.init(self, next));
            }
            fn next(self: *@This()) void {
                self.reopens += 10;
            }
            fn command(self: *@This(), action: *const Action) void {
                self.backend.menus.main.deinit(a);
                std.debug.assert(action.eql(.unbind("test::Menu")));
                self.commands += 1;
            }
            fn validate(_: *@This(), allocator: Allocator, action: *const Action) Allocator.Error!?t.MenuCommandState {
                const binding = @import("keymap.zig").KeyBinding.init(allocator, "cmd-i", action.*, null) catch return error.OutOfMemory;
                return .{ .enabled = true, .binding = binding };
            }
        };

        test "platform creation fails on a worker before any service is touched" {
            const Worker = struct {
                fn attempt(result: *bool) void {
                    const owner = Backend.init(testing.failing_allocator, testing.io, true, store) catch |err| {
                        result.* = err == error.NotMainThread;
                        return;
                    };
                    owner.deinit();
                }
            };
            var rejected = false;
            const thread = try std.Thread.spawn(.{}, Worker.attempt, .{&rejected});
            thread.join();
            try testing.expect(rejected);
        }

        test "native popup rejection and policy changes precede any NSApplication" {
            const backend = try Backend.init(a, testing.io, false, store);
            defer backend.deinit();
            var platform = backend.platform();
            defer platform.deinit();
            const options: t.WindowOptions = .{
                .kind = .{ .anchored_popup = .{ .parent = @fromBackingInt(1), .anchor_rect = .{} } },
                .show = false,
                .focus = false,
            };
            var params = options.toParams(null, t.DisplaySet{});
            defer params.deinit();
            try testing.expectError(error.PopupNotSupported, platform.openWindow(@fromBackingInt(2), params));
            try testing.expect(platform.graphicalEnvironment() != null);
            platform.setInitialWindowing(.headless);
            try testing.expect(platform.graphicalEnvironment() == null);
            var again = platform.requestWindowing(.headless);
            try testing.expectError(error.AlreadyHeadless, again.poll(.noop).ready);
            var windowed = platform.requestWindowing(.{ .windowed = .{} });
            try windowed.poll(.noop).ready;
            try testing.expect(backend.app.app == null and backend.app.delegate == null);
        }

        test "headless appearance follows the shared AppKit override and clears it" {
            const pool = n.Pool.init();
            defer pool.deinit();
            const backend = try Backend.init(a, testing.io, true, store);
            defer backend.deinit();
            const native_app = try application.shared();
            defer send(void, native_app, "setAppearance:", .{n.nil});
            // A native host can change the effective appearance between
            // requests, without starting an AppKit event loop.
            send(void, native_app, "setAppearance:", .{application.appearance(.dark)});
            try testing.expectEqual(t.WindowAppearance.dark, backend.windowAppearance());
            backend.setWindowAppearance(.light);
            try testing.expectEqual(t.WindowAppearance.light, display.windowAppearanceFromNative(n.get(native_app, "effectiveAppearance")));
            backend.setWindowAppearance(null);
            try testing.expect(n.get(native_app, "appearance") == null);
            try testing.expectEqual(display.windowAppearanceFromNative(n.get(native_app, "effectiveAppearance")), backend.windowAppearance());
            try testing.expect(backend.app.app == null and backend.app.delegate == null);
        }

        test "real Apple dispatcher, portable headless window, reentrant callbacks and quit" {
            std.testing.refAllDecls(Backend);
            std.testing.refAllDecls(windows.Adapter(p, w));
            const backend = try Backend.init(a, testing.io, true, store);
            defer backend.deinit();
            var platform = backend.platform();
            defer platform.deinit();
            try testing.expect(platform.platformInfo().isMac());
            try testing.expect(!platform.quitsAfterLastWindowByDefault());
            try testing.expect(platform.windowStack() == null and platform.activeWindow() == null);
            try testing.expect(platform.graphicalEnvironment() == null);
            try testing.expect(platform.canSelectMixedFilesAndDirs());
            var request = platform.requestWindowing(.{ .windowed = .{} });
            try testing.expectError(error.NoApplication, request.poll(.noop).ready);
            platform.setWindowAppearance(.vibrant_dark);
            defer platform.setWindowAppearance(null);
            const options: t.WindowOptions = .{
                .window_bounds = .{ .fullscreen = .{} },
                .show = false,
                .focus = false,
                .titlebar = .{ .title = .newStatic("Virtual") },
            };
            var params = options.toParams(null, t.DisplaySet{});
            defer params.deinit();
            var window = try platform.openWindow(@fromBackingInt(5), params);
            try testing.expect(!backend.headless.?.isEmpty());
            try testing.expect(window.isFullscreen());
            try testing.expectEqual(t.WindowAppearance.vibrant_dark, window.appearance());
            try testing.expectEqualStrings("Virtual", window.getTitle());
            window.deinit();
            try testing.expect(backend.headless.?.isEmpty());
            platform.hideCursorUntilMouseMoves();
            platform.hideCursorUntilMouseMoves();
            try testing.expect(!platform.isCursorVisible());
            backend.cursor_visible.store(true, .monotonic);
            try testing.expect(platform.isCursorVisible());
            platform.setClipboardImagePreferences(.{});
            try testing.expect(!backend.boards_open);
            try testing.expectError(error.NoApplication, backend.applicationHandle());
            var counter = Counter{ .backend = backend };
            platform.onReopen(.init(&counter, Counter.first));
            _ = Backend.handle(backend, .reopen);
            _ = Backend.handle(backend, .reopen);
            try testing.expectEqual(11, counter.reopens);
            platform.onQuit(.init(&counter, Counter.quit));
            platform.run(.init(&counter, Counter.launch));
            try testing.expectEqual(1, counter.launched);
            try testing.expectEqual(1, counter.quits);
            try testing.expect(backend.app.delegate == null and backend.app.app == null);
            var drained = backend.shutdownNotifications();
            defer drained.deinit();
            try testing.expect(drained.isReady());
        }

        test "synthetic native menu validation updates shortcuts and command may free source" {
            const pool = n.Pool.init();
            defer pool.deinit();
            const backend = try Backend.init(a, testing.io, true, store);
            defer backend.deinit();
            const delegate = try backend.app.getDelegate();
            var counter = Counter{ .backend = backend };
            backend.onAppMenuAction(.init(&counter, Counter.command));
            backend.onValidateAppMenuCommand(.init(&counter, Counter.validate));
            const tag = try backend.menus.main.push(a, .main, .unbind("test::Menu"), false);
            const disabled = try backend.menus.dock.push(a, .dock, .unit("test::Dock"), true);
            const item = send(Id, n.class("NSMenuItem"), "new", .{});
            defer n.objc.release(item);
            send(void, item, "setTag:", .{disabled});
            try testing.expect(!n.objc.flag(delegate, "validateMenuItem:", .{item}));
            try testing.expectEqualStrings("i", n.utf8(n.get(item, "keyEquivalent")));
            send(void, item, "setTag:", .{tag});
            try testing.expect(n.objc.flag(delegate, "validateMenuItem:", .{item}));
            send(void, delegate, "handleGPUIMenuItem:", .{item});
            send(void, delegate, "handleGPUIMenuItem:", .{item});
            try testing.expect(!n.objc.flag(delegate, "validateMenuItem:", .{item}));
            try testing.expectEqual(1, counter.commands);
            try testing.expect(backend.menus.lookup(disabled) != null);
        }

        test "keychain hook jobs own their inputs, preserve atomic result and propagate errors" {
            var rt = try scheduler.TestRuntime.init(a, testing.io, .{});
            defer rt.deinit();
            const fg = executor.ForegroundExecutor.fromLocal(rt.scheduler().foreground());
            defer fg.deinit();
            const backend = try Backend.initWithExecutor(a, testing.io, fg, true, store);
            defer backend.deinit();
            var source = "data".*;
            var write = backend.writeCredentials("test", "name", &source);
            defer write.deinit();
            var create = backend.writeCredentialsIfNotExists("test", "name", &source);
            defer create.deinit();
            @memset(&source, 0);
            var read = backend.readCredentials("test");
            defer read.deinit();
            var delete = backend.deleteCredentials("test");
            defer delete.deinit();
            try rt.scheduler().run();
            try write.poll(.noop).ready;
            try testing.expect(!try create.poll(.noop).ready);
            try testing.expectError(error.TestDeletionFailed, delete.poll(.noop).ready);
            var outcome = read.poll(.noop).ready;
            defer outcome.deinit();
            try testing.expectEqualStrings("data", outcome.success.?.password);
        }

        fn exerciseInit(allocator: Allocator, fg: executor.ForegroundExecutor) !void {
            const backend = try Backend.initWithExecutor(allocator, testing.io, fg, true, store);
            defer backend.deinit();
            _ = try backend.screenView(.{ .display_id = 42 });
            _ = try backend.screenView(.{ .display_id = 42 });
            try testing.expectEqual(1, backend.screens.items.len);
        }

        test "platform and stable display snapshots unwind every allocation failure" {
            var rt = try scheduler.TestRuntime.init(a, testing.io, .{});
            defer rt.deinit();
            const fg = executor.ForegroundExecutor.fromLocal(rt.scheduler().foreground());
            defer fg.deinit();
            try testing.checkAllAllocationFailures(a, exerciseInit, .{fg});
        }
    };
}
