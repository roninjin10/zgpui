//! Zig rewrite under Apache-2.0 of crates/gpui_platform_linux/src/{gpui_platform_linux,linux}.rs
//! and linux/platform.rs at zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! linuxPlatform(allocator, io, modes, options) returns an owning p.Platform.
//! Use desktopOptions(x11, &x_opts, wayland, &wl_cfg, linux_text) for the
//! complete desktop, or pass individual factories in Options. The factories
//! borrow their configuration and renderer callbacks. Without a text
//! factory, the platform uses GPUI's fixed-width NoopTextSystem. A thread-safe
//! allocator and Io must outlive all handles, tasks and activity guards.
//!
//! Link dynamically with -lc (-ldl on older glibc). Runtime DSOs for these
//! modules are libdbus-1.so.3, libsecret-1.so.0 and libxkbcommon.so.0.
//! Display, text, accessibility and renderer modules have their own link
//! requirements. See display_tests for isolated Linux CI environment flags.
const std = @import("std");
pub const dispatcher = @import("linux_platform/dispatcher.zig");
pub const LinuxDispatcher = dispatcher.LinuxDispatcher;
pub const keyboard = @import("linux_platform/keyboard.zig");
pub const display = @import("linux_platform/display_connection.zig");
pub const ImeInput = keyboard.ImeInput;
pub const Xkb = keyboard.Xkb;
pub const Client = display.Client;
pub const Factory = display.Factory;
pub const Attach = display.Attach;
pub const Poll = display.Poll;
pub const Backend = display.Backend;
pub const Environment = display.Environment;
pub const Request = display.Request;
pub const selectBackend = display.selectBackend;

const builtin = @import("builtin");
const p = @import("platform.zig");
const t = p.types;
const keys = @import("keystroke.zig");
const clip = @import("clipboard.zig");
const ex = @import("executor.zig");
const s = @import("scheduler.zig");
const Allocator = std.mem.Allocator;
const common_api = @import("linux_platform/common.zig");
pub const LinuxCommon = common_api.LinuxCommon;
pub const PlatformHandlers = common_api.PlatformHandlers;
pub const textFactory = common_api.textFactory;
pub const TextBackend = common_api.TextBackend;
pub const TextFactory = common_api.TextFactory;
pub const power = @import("linux_platform/power.zig");
pub const portal = @import("linux_platform/xdg_desktop_portal.zig");
pub const notifications = @import("linux_platform/system_notifications.zig");
pub const services = @import("linux_platform/services.zig");
const keyring = @import("linux_platform/keyring.zig");
pub const helpers = @import("linux_platform/helpers.zig");
pub const DisplayConnection = display.DisplayConnection;
pub const readFdWithDeadline = dispatcher.readFdWithDeadline;
pub const max_pipe_read_bytes = dispatcher.max_pipe_read_bytes;
pub const readFdWithTimeout = dispatcher.readFdWithTimeout;
pub const keystrokeUnderlyingDeadKey = keyboard.keystrokeUnderlyingDeadKey;
pub const cursorStyleToIconNames = helpers.cursorStyleToIconNames;
pub const isWithinClickDistance = helpers.isWithinClickDistance;
pub const compositorGpuHintFromDevT = helpers.compositorGpuHintFromDevT;
pub const scroll_lines = helpers.scroll_lines;
pub const double_click_interval = helpers.double_click_interval;
pub const double_click_distance = helpers.double_click_distance;
pub const display_tests = @import("linux_platform/display_tests.zig");
pub const clipboardImage = helpers.clipboardImage;
pub const logCursorIconWarning = helpers.logCursorIconWarning;
pub const default_cursor_icon_name = helpers.default_cursor_icon_name;
pub const pipe_read_timeout = dispatcher.pipe_read_timeout;

/// Bind the concrete workers without importing backend-specific link
/// dependencies into headless builds. See each client for renderer and IME
/// configuration. These arguments are modules, except the two options pointers.
pub fn desktopOptions(comptime x11: type, x_options: *const x11.Options, comptime wayland: type, wl_config: *const wayland.Config, comptime linux_text: type) Options {
    return .{
        .x11 = x11.factory(@This(), x_options),
        .wayland = wayland.factory(@This(), wl_config),
        .text = textFactory(linux_text.LinuxTextSystem),
    };
}

/// Factories are borrowed for the platform lifetime. A missing factory
/// disables that backend. Explicit environment isolates a test or embedder
/// from process variables, including inherited activation tokens and fds.
pub const Options = struct {
    wayland: ?Factory = null,
    x11: ?Factory = null,
    text: ?TextFactory = null,
    dispatcher: @import("threaded_dispatcher.zig").Options = .{},
    environment: ?Environment = null,
    desktop_services: bool = true,
    keyring: bool = true,
};

fn env(key: [*:0]const u8) ?[]const u8 {
    if (!builtin.link_libc) return null;
    return std.mem.span(std.c.getenv(key) orelse return null);
}
extern "c" fn unsetenv([*:0]const u8) c_int;
fn detect() Environment {
    return .{ .wayland_display = env("WAYLAND_DISPLAY"), .x11_display = env("DISPLAY"), .xdg_runtime_dir = env("XDG_RUNTIME_DIR"), .current_desktop = env("XDG_CURRENT_DESKTOP") };
}

const Startup = struct {
    token: ?[]u8 = null,
    socket: ?i32 = null,
    fn take(a: Allocator) !Startup {
        if (!builtin.link_libc) return .{};
        var startup = Startup{};
        if (env("XDG_ACTIVATION_TOKEN")) |v| {
            if (v.len != 0 and std.unicode.utf8ValidateSlice(v)) startup.token = try a.dupe(u8, v);
            _ = unsetenv("XDG_ACTIVATION_TOKEN");
        }
        if (env("WAYLAND_SOCKET")) |v| {
            defer _ = unsetenv("WAYLAND_SOCKET");
            const fd = std.fmt.parseInt(i32, v, 10) catch return startup;
            if (fd < 0) return startup;
            dispatcher.setFlag(fd, std.posix.F.GETFD, std.posix.F.SETFD, 1) catch return startup;
            startup.socket = fd;
        }
        return startup;
    }
    fn deinit(self: *Startup, a: Allocator) void {
        if (self.token) |token| a.free(token);
        if (self.socket) |fd| dispatcher.close(fd);
        self.* = .{};
    }
};

/// Two owners, the event loop and the foreground future. Dropping the
/// receiver never cancels a requested switch or leaves a dangling waiter.
const Transition = struct {
    allocator: Allocator,
    refs: u8 = 2,
    request: Request,
    sender: s.Timer.Sender,
    result: anyerror!void = error.TransitionCancelled,

    fn release(self: *Transition) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        self.request.deinit(self.allocator);
        self.allocator.destroy(self);
    }
    fn finish(self: *Transition, result: anyerror!void) void {
        self.result = result;
        self.sender.signal();
        self.release();
    }
    const Future = struct {
        pub const Output = anyerror!void;
        transition: *Transition,
        ready: s.Timer,
        pub fn poll(self: *@This(), waker: s.Waker) s.Poll(Output) {
            if (self.ready.poll(waker) == .pending) return .pending;
            return .{ .ready = self.transition.result };
        }
        pub fn deinit(self: *@This()) void {
            self.ready.deinit();
            self.transition.release();
        }
    };
};

/// Keep this main-thread backend alive through run and all window calls.
/// Use platform() for a borrowing view, linuxPlatform for a shared owner.
pub const LinuxPlatform = struct {
    common: *LinuxCommon,
    allowed_modes: t.WindowingModes,
    options: Options,
    headless: p.HeadlessWindows,
    connection: ?DisplayConnection = null,
    startup: Startup,
    initial: ?Request = null,
    pending: ?*Transition = null,
    preferences: clip.ClipboardImagePreferences = .{},
    initialized: bool = false,
    running: bool = false,
    finished: bool = false,
    dispatching: bool = false,

    pub fn init(a: Allocator, io: std.Io, modes: t.WindowingModes, options: Options) !LinuxPlatform {
        var opts = options;
        if (options.environment) |e| opts.environment = try e.clone(a);
        errdefer if (opts.environment) |*e| e.deinit(a);
        var startup = if (opts.wayland != null and opts.environment == null) try Startup.take(a) else Startup{};
        errdefer startup.deinit(a);
        const common = try LinuxCommon.init(a, io, opts);
        errdefer common.deinit();
        var allowed = modes;
        allowed.wayland = modes.wayland and opts.wayland != null;
        allowed.x11 = modes.x11 and opts.x11 != null;
        return .{ .common = common, .allowed_modes = allowed, .options = opts, .startup = startup, .headless = try .init(a, common.foreground_executor) };
    }

    pub fn deinit(self: *LinuxPlatform) void {
        const a = self.common.allocator;
        self.finished = true;
        self.common.closing.store(true, .release);
        if (self.pending) |pending| {
            self.pending = null;
            pending.finish(error.TransitionCancelled);
        }
        self.replace(null);
        self.waitForHandovers();
        if (self.initial) |*initial| initial.deinit(a);
        self.startup.deinit(a);
        if (self.options.environment) |*e| e.deinit(a);
        self.preferences.deinit();
        self.headless.deinit();
        self.common.deinit();
        self.* = undefined;
    }
    pub fn platform(self: *LinuxPlatform) p.Platform {
        return .init(self);
    }
    pub fn platformInfo(_: *LinuxPlatform) t.PlatformInfo {
        return .{ .os = switch (builtin.os.tag) {
            .freebsd => .freebsd,
            .illumos => .illumos,
            else => .linux,
        }, .target = .native };
    }
    pub fn foregroundExecutor(self: *LinuxPlatform) ex.ForegroundExecutor {
        return self.common.foreground_executor.clone();
    }
    pub fn textSystem(self: *LinuxPlatform) p.PlatformTextSystem {
        return self.common.textSystem();
    }
    pub fn quitsAfterLastWindowByDefault(_: *LinuxPlatform) bool {
        return true;
    }
    pub fn quit(self: *LinuxPlatform) void {
        self.common.signal.stop();
    }

    fn waitForHandovers(self: *LinuxPlatform) void {
        if (self.options.x11) |factory| if (factory.wait_for_clipboard_handovers) |wait| wait(factory.context);
    }
    fn nativeRequest(request: t.WindowingRequest) Request {
        return switch (request) {
            .headless => .headless,
            .windowed => |e| .{ .windowed = if (t.GraphicalEnvironment == Environment) e else .{} },
        };
    }
    pub fn setInitialWindowing(self: *LinuxPlatform, request: t.WindowingRequest) void {
        self.setInitialMode(nativeRequest(request)) catch |err| switch (err) {
            error.AlreadyRunning => return,
            error.OutOfMemory => @panic("cannot retain initial Linux session"),
        };
    }
    pub fn setInitialMode(self: *LinuxPlatform, request: Request) !void {
        if (self.initialized) return error.AlreadyRunning;
        const next = try request.clone(self.common.allocator);
        if (self.initial) |*old| old.deinit(self.common.allocator);
        self.initial = next;
    }
    pub fn connectInitially(self: *LinuxPlatform) !void {
        if (self.initialized) return error.AlreadyRunning;
        const a = self.common.allocator;
        defer self.startup.deinit(a);
        defer if (self.initial) |*r| {
            r.deinit(a);
            self.initial = null;
        };
        const request = self.initial orelse Request{ .windowed = self.options.environment orelse detect() };
        const backend = if (request == .windowed) selectBackend(self.allowed_modes, request.windowed) else null;
        const next = if (backend) |b| try self.connect(b, request.windowed, &self.startup) else if (!self.allowed_modes.headless) return error.NoAllowedDisplay else null;
        self.initialized = true;
        if (next) |connection| self.replace(connection);
    }
    fn connect(self: *LinuxPlatform, backend: Backend, environment: Environment, startup: *Startup) !DisplayConnection {
        const a = self.common.allocator;
        var owned = try environment.clone(a);
        errdefer owned.deinit(a);
        const factory = switch (backend) {
            .x11 => self.options.x11.?,
            .wayland => self.options.wayland.?,
        };
        var no_socket: ?i32 = null;
        const client = try factory.attach(factory.context, .{
            .allocator = a,
            .io = self.common.io,
            .common = self.common,
            .environment = owned,
            .activation_token = if (backend == .x11) null else if (owned.activation_token) |token| token.asStr() else startup.token,
            .socket = if (backend == .wayland) &startup.socket else &no_socket,
        });
        return .{ .client = client, .environment = owned, .backend = backend };
    }
    fn replace(self: *LinuxPlatform, next: ?DisplayConnection) void {
        const common = self.common;
        var old = self.connection;
        self.connection = next;
        common.generation +%= 1;
        common.settings_listener.deinit();
        if (old) |*previous| previous.deinit(common.allocator);
        if (next != null and self.options.desktop_services) common.startSettings();
        _ = common.callbacks.keyboard_layout_change.invoke(.{});
        _ = common.callbacks.displays_changed.invoke(.{});
    }
    fn hasWindows(self: *LinuxPlatform) bool {
        return !self.headless.isEmpty() or if (self.connection) |c| c.client.call("hasWindows", .{}) else false;
    }
    pub fn requestWindowing(self: *LinuxPlatform, request: t.WindowingRequest) p.ResultTask {
        return self.requestMode(nativeRequest(request));
    }
    pub fn requestMode(self: *LinuxPlatform, request: Request) p.ResultTask {
        return self.queueMode(request) catch |err| .ready(err);
    }
    fn queueMode(self: *LinuxPlatform, request: Request) !p.ResultTask {
        if (self.finished) return error.TransitionCancelled;
        if (self.pending != null) return error.TransitionInProgress;
        switch (request) {
            .headless => {
                if (!self.allowed_modes.headless) return error.HeadlessDisallowed;
                if (self.connection == null) return error.AlreadyHeadless;
            },
            .windowed => |e| {
                if (self.connection != null) return error.AlreadyWindowed;
                if (selectBackend(self.allowed_modes, e) == null) return error.NoAllowedDisplay;
            },
        }
        if (self.hasWindows()) return error.WindowsOpen;
        const a = self.common.allocator;
        const state = try a.create(Transition);
        errdefer a.destroy(state);
        var copy = try request.clone(a);
        errdefer copy.deinit(a);
        var pair = try s.Timer.init(a, self.common.io);
        errdefer {
            pair.timer.deinit();
            pair.sender.deinit();
        }
        state.* = .{ .request = copy, .allocator = a, .sender = pair.sender };
        const task = try self.common.foreground_executor.spawn(Transition.Future{ .ready = pair.timer, .transition = state });
        self.pending = state;
        self.common.signal.wakeup();
        return task;
    }
    fn apply(self: *LinuxPlatform, request: Request) !void {
        if (self.hasWindows()) return error.WindowOpenedDuringTransition;
        switch (request) {
            .headless => self.replace(null),
            .windowed => |environment| {
                const backend = selectBackend(self.allowed_modes, environment) orelse return error.NoAllowedDisplay;
                var startup = Startup{};
                self.replace(try self.connect(backend, environment, &startup));
            },
        }
    }
    fn afterRunnable(self: *LinuxPlatform) void {
        if (self.connection) |c| if (c.client.has("afterRunnable")) c.client.call("afterRunnable", .{});
    }
    fn keepRunning(_: *LinuxPlatform) bool {
        return true;
    }

    /// One event-loop turn for native run and for visual test harnesses.
    /// Source removal and attachment only happen between batches.
    pub fn dispatchOnce(self: *LinuxPlatform, timeout: ?std.Io.Duration) !void {
        if (self.dispatching) return error.RecursiveDispatch;
        self.dispatching = true;
        defer self.dispatching = false;
        const common = self.common;
        const poll: Poll = if (self.connection) |c| try c.client.call("prepare", .{}) else .{};
        var limit = timeout;
        if (poll.timeout) |d| if (limit == null or limit.?.nanoseconds > d.nanoseconds) {
            limit = d;
        };
        const ready = common.signal.wait(poll.fd, poll.events, limit) catch |err| {
            if (self.connection) |c| c.client.call("dispatch", .{@as(i16, 0)}) catch {};
            return err;
        };
        if (self.connection) |c| try c.client.call("dispatch", .{ready});
        var batch = common.takeEvents();
        defer batch.deinit(common.allocator);
        common.drainResponses();
        for (batch.items) |*event| {
            defer event.deinit(common.allocator);
            switch (event.*) {
                .power => |e| common.handleSystemPowerEvent(e),
                .notification => |response| common.deliverResponse(response),
                .setting => |setting| {
                    if (setting.generation != common.generation) continue;
                    const c = self.connection orelse continue;
                    if (common.applySetting(c.backend, setting.value) and c.client.has("onSetting")) c.client.call("onSetting", .{setting.value});
                },
            }
        }
        _ = common.signal.pool.runReadyMainTasksWith(self, keepRunning, afterRunnable);
        if (self.pending) |pending| {
            const result = self.apply(pending.request);
            self.pending = null;
            pending.finish(result);
        }
    }
    pub fn run(self: *LinuxPlatform, launch: p.VoidCallback) void {
        self.runChecked(launch) catch |err| {
            if (!self.initialized or err == error.AlreadyRunning) std.debug.panic("Linux startup failed ({t})", .{err});
            std.log.err("Linux event loop stopped ({t})", .{err});
        };
    }
    pub fn runChecked(self: *LinuxPlatform, launch: p.VoidCallback) !void {
        var callback = launch;
        defer callback.deinit();
        if (self.running or self.finished) return error.AlreadyRunning;
        if (!self.initialized) try self.connectInitially();
        self.running = true;
        defer {
            self.running = false;
            self.finished = true;
            _ = self.common.callbacks.quit.invokeOnce(.{});
            self.waitForHandovers();
        }
        callback.invoke(.{});
        callback.deinit();
        while (!self.common.signal.stopped.load(.acquire)) try self.dispatchOnce(null);
    }
    pub fn compositorName(self: *LinuxPlatform) []const u8 {
        const c = self.connection orelse return "headless";
        return switch (c.backend) {
            .wayland => "Wayland",
            .x11 => "X11",
        };
    }
    pub fn graphicalEnvironment(self: *LinuxPlatform) ?t.GraphicalEnvironment {
        const c = self.connection orelse return null;
        return if (t.GraphicalEnvironment == Environment) c.environment else .{};
    }
    pub fn keyboardLayout(self: *LinuxPlatform) keys.PlatformKeyboardLayout {
        const c = self.connection orelse return keyboard.keyboardLayout("unknown");
        return c.client.call("keyboardLayout", .{});
    }
    pub fn displays(self: *LinuxPlatform) []const p.PlatformDisplay {
        const c = self.connection orelse return &.{};
        return c.client.call("displays", .{});
    }
    pub fn primaryDisplay(self: *LinuxPlatform) ?p.PlatformDisplay {
        const c = self.connection orelse return null;
        return c.client.call("primaryDisplay", .{});
    }
    pub fn activeWindow(self: *LinuxPlatform) ?t.WindowId {
        const c = self.connection orelse return null;
        return c.client.call("activeWindow", .{});
    }
    pub fn windowStack(self: *LinuxPlatform) ?[]const t.WindowId {
        const c = self.connection orelse return null;
        return if (c.client.has("windowStack")) c.client.call("windowStack", .{}) else null;
    }
    pub fn openWindow(self: *LinuxPlatform, id: t.WindowId, params: t.WindowParams) !p.PlatformWindow {
        const c = self.connection orelse return self.headless.open(params, self.common.appearance);
        var window = try c.client.call("openWindow", .{ id, params });
        errdefer window.deinit();
        switch (params.window_bounds) {
            .maximized => try window.zoom(),
            .fullscreen => try window.toggleFullscreen(),
            .windowed => {},
        }
        return window;
    }
    pub fn windowAppearance(self: *LinuxPlatform) t.WindowAppearance {
        return self.common.appearance;
    }
    pub fn buttonLayout(self: *LinuxPlatform) ?t.WindowButtonLayout {
        return self.common.button_layout;
    }
    pub fn textScaleFactor(self: *LinuxPlatform) f32 {
        return self.common.text_scale_factor;
    }
    pub fn shouldAutoHideScrollbars(self: *LinuxPlatform) bool {
        return self.common.auto_hide_scrollbars;
    }
    pub fn setCursorStyle(self: *LinuxPlatform, style: @import("style.zig").CursorStyle) void {
        if (self.connection) |c| c.client.call("setCursorStyle", .{style});
    }
    pub fn hideCursorUntilMouseMoves(self: *LinuxPlatform) void {
        if (self.connection) |c| c.client.call("hideCursorUntilMouseMoves", .{});
    }
    pub fn isCursorVisible(self: *LinuxPlatform) bool {
        return if (self.connection) |c| c.client.call("isCursorVisible", .{}) else true;
    }
    pub fn writeClipboard(self: *LinuxPlatform, kind: clip.ClipboardKind, item: clip.ClipboardItem) void {
        const c = self.connection orelse return p.discard(item);
        c.client.call("writeClipboard", .{ kind, item });
    }
    pub fn setClipboardImagePreferences(self: *LinuxPlatform, prefs: clip.ClipboardImagePreferences) void {
        const next = prefs.clone();
        self.preferences.deinit();
        self.preferences = next;
        const c = self.connection orelse return;
        if (c.backend == .wayland and c.client.has("invalidateClipboardReads")) c.client.call("invalidateClipboardReads", .{});
    }
    pub fn readClipboard(self: *LinuxPlatform, kind: clip.ClipboardKind) ?clip.ClipboardItem {
        const c = self.connection orelse return null;
        return c.client.call("readClipboard", .{ kind, &self.preferences });
    }

    pub fn readClipboardAsync(self: *LinuxPlatform, kind: clip.ClipboardKind) p.ClipboardTask {
        if (self.connection) |c| {
            if (c.client.has("readClipboardAsync")) return c.client.call("readClipboardAsync", .{ kind, &self.preferences });
        }
        return .ready(.{ .success = self.readClipboard(kind) });
    }

    pub fn onKeyboardLayoutChange(self: *LinuxPlatform, cb: p.VoidCallback) void {
        self.common.callbacks.keyboard_layout_change.replace(cb);
    }
    pub fn onDisplaysChanged(self: *LinuxPlatform, cb: p.VoidCallback) void {
        self.common.callbacks.displays_changed.replace(cb);
    }
    pub fn onTextScaleFactorChange(self: *LinuxPlatform, cb: p.VoidCallback) void {
        self.common.callbacks.text_scale_factor_change.replace(cb);
    }
    pub fn onOpenUrls(self: *LinuxPlatform, cb: p.OpenUrlsCallback) void {
        self.common.callbacks.open_urls.replace(cb);
    }
    pub fn onReopen(self: *LinuxPlatform, cb: p.VoidCallback) void {
        self.common.callbacks.reopen.replace(cb);
    }
    pub fn onQuit(self: *LinuxPlatform, cb: p.PredicateCallback) void {
        self.common.callbacks.quit.replace(cb);
    }
    pub fn powerMode(self: *LinuxPlatform) t.PowerMode {
        return self.common.power_mode;
    }
    fn desktop(self: *LinuxPlatform) bool {
        return self.options.desktop_services and (self.options.wayland != null or self.options.x11 != null);
    }
    // Upstream subscribes to logind PrepareForSleep only on Linux.
    // PowerProfiles and ordinary desktop services remain shared.
    pub fn onSystemSleep(self: *LinuxPlatform, cb: p.VoidCallback) void {
        self.common.callbacks.system_sleep.replace(cb);
        if (builtin.os.tag == .linux and self.desktop()) self.common.sleep_listener.start(self.common, power.listenForSleep);
    }
    pub fn onSystemWake(self: *LinuxPlatform, cb: p.VoidCallback) void {
        self.common.callbacks.system_wake.replace(cb);
        if (builtin.os.tag == .linux and self.desktop()) self.common.sleep_listener.start(self.common, power.listenForSleep);
    }
    pub fn onPowerModeChange(self: *LinuxPlatform, cb: p.VoidCallback) void {
        self.common.callbacks.power_mode_change.replace(cb);
        if (self.desktop()) self.common.mode_listener.start(self.common, power.monitorPowerMode);
    }
    pub fn preventAppNap(_: *LinuxPlatform, _: []const u8) t.ActivityGuard {
        return .noop();
    }
    pub fn preventIdleSleep(self: *LinuxPlatform, reason: []const u8) p.ActivityTask {
        if (!self.desktop()) return .ready(.{ .failure = error.WindowingBackendRequired });
        return services.inhibit(self.common, reason) catch |err| .ready(.{ .failure = err });
    }
    pub fn setAppIdentity(self: *LinuxPlatform, id: []const u8, name: []const u8) void {
        const a = self.common.allocator;
        const new_id = if (id.len != 0) a.dupeSentinel(u8, id, 0) catch return else null;
        const new_name = if (name.len != 0) a.dupeSentinel(u8, name, 0) catch {
            if (new_id) |owned| a.free(owned);
            return;
        } else null;
        if (self.common.app_id) |old| a.free(old);
        if (self.common.app_name) |old| a.free(old);
        self.common.app_id = new_id;
        self.common.app_name = new_name;
    }
    pub fn showSystemNotification(self: *LinuxPlatform, n: t.SystemNotification) void {
        if (self.options.desktop_services) notifications.show(self.common, n) catch |err| std.log.warn("notification submission failed ({t})", .{err});
    }
    /// Upstream XDG notifications expire server-side. Tags are application
    /// identifiers, never server-assigned IDs for CloseNotification.
    pub fn dismissSystemNotification(_: *LinuxPlatform, _: []const u8) ex.Task(void) {
        return .ready({});
    }
    pub fn onSystemNotificationResponse(self: *LinuxPlatform, cb: p.NotificationCallback) void {
        self.common.callbacks.notification.replace(cb);
        self.common.signal.wakeup();
    }
    fn identifier(self: *LinuxPlatform) ?[]const u8 {
        const c = self.connection orelse return null;
        return if (c.client.has("windowIdentifier")) c.client.call("windowIdentifier", .{}) else null;
    }
    pub fn promptForPaths(self: *LinuxPlatform, options: t.PathPromptOptions) p.PathsTask {
        if (!self.desktop()) return .ready(.{ .success = null });
        return services.openFiles(self.common, self.identifier(), options) catch |err| .ready(.{ .failure = err });
    }
    pub fn promptForNewPath(self: *LinuxPlatform, directory: []const u8, name: ?[]const u8) p.NewPathTask {
        if (!self.desktop()) return .ready(.{ .success = null });
        return services.saveFile(self.common, self.identifier(), directory, name) catch |err| .ready(.{ .failure = err });
    }
    pub fn openUrl(self: *LinuxPlatform, url: []const u8) void {
        if (!self.options.desktop_services) return;
        const c = self.connection orelse return;
        if (c.client.has("openUri")) return c.client.call("openUri", .{url});
        services.open(self.common, .uri, url, c.environment, null) catch |err| std.log.warn("URI launch failed ({t})", .{err});
    }
    pub fn revealPath(self: *LinuxPlatform, path: []const u8) void {
        if (!self.options.desktop_services) return;
        const c = self.connection orelse return;
        if (c.client.has("revealPath")) return c.client.call("revealPath", .{path});
        services.open(self.common, .reveal, path, c.environment, null) catch |err| std.log.warn("path reveal failed ({t})", .{err});
    }
    pub fn openWithSystem(self: *LinuxPlatform, path: []const u8) void {
        if (self.options.desktop_services) services.open(self.common, .system, path, if (self.connection) |c| c.environment else null, null) catch |err| std.log.warn("xdg-open submission failed ({t})", .{err});
    }
    pub fn appPath(self: *LinuxPlatform) !p.Path {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const len = try std.process.executablePath(self.common.io, &buf);
        return .init(self.common.allocator, buf[0..len]);
    }
    pub fn pathForAuxiliaryExecutable(self: *LinuxPlatform, name: []const u8) !p.Path {
        if (!helpers.validExecutable(name)) return error.InvalidExecutableName;
        var path = try self.appPath();
        defer path.deinit();
        const a = self.common.allocator;
        return .{ .allocator = a, .bytes = try std.fs.path.join(a, &.{ std.fs.path.dirname(path.bytes) orelse return error.NoParentDirectory, name }) };
    }
    pub fn restart(self: *LinuxPlatform, binary: ?[]const u8, args: []const []const u8) void {
        if (!self.options.desktop_services) return;
        services.restart(self.common, binary, args) catch |err| {
            std.log.warn("restart failed ({t})", .{err});
            return;
        };
        self.quit();
    }
    /// Linux has no process-wide activation request or runtime URL registration.
    pub fn activate(_: *LinuxPlatform, _: bool) void {}
    pub fn registerUrlScheme(_: *LinuxPlatform, _: []const u8) p.ResultTask {
        return .ready(error.UrlSchemeUnsupported);
    }
    pub fn writeCredentials(self: *LinuxPlatform, key: []const u8, user: []const u8, password: []const u8) p.ResultTask {
        if (!self.options.keyring or !self.options.desktop_services) return .ready(error.KeyringUnsupported);
        return keyring.write(self.common, key, user, password) catch |err| .ready(err);
    }
    pub fn deleteCredentials(self: *LinuxPlatform, key: []const u8) p.ResultTask {
        if (!self.options.keyring or !self.options.desktop_services) return .ready(error.KeyringUnsupported);
        return keyring.delete(self.common, key) catch |err| .ready(err);
    }
    pub fn readCredentials(self: *LinuxPlatform, key: []const u8) p.CredentialsTask {
        if (!self.options.keyring or !self.options.desktop_services) return .ready(.{ .failure = error.KeyringUnsupported });
        return keyring.read(self.common, key) catch |err| .ready(.{ .failure = err });
    }
};

pub fn linuxPlatform(a: Allocator, io: std.Io, modes: t.WindowingModes, options: Options) !p.Platform {
    var platform = try LinuxPlatform.init(a, io, modes, options);
    errdefer platform.deinit();
    return .initOwned(a, platform);
}

pub fn currentPlatform(a: Allocator, io: std.Io, headless: bool, options: Options) !p.Platform {
    const forced = headless or (options.environment == null and env("GPUI_HEADLESS") != null);
    return linuxPlatform(a, io, if (forced) .{ .headless = true } else .all(), options);
}

pub fn visualTestPlatform(a: Allocator, io: std.Io, options: Options) !p.Platform {
    var platform = try LinuxPlatform.init(a, io, .{ .wayland = true, .x11 = true }, options);
    errdefer platform.deinit();
    try platform.connectInitially();
    return .initOwned(a, platform);
}

test "linux headless implements the complete platform contract" {
    var platform = try currentPlatform(std.testing.allocator, std.testing.io, true, .{ .desktop_services = false, .environment = .{}, .dispatcher = .{ .workers = 2 } });
    defer platform.deinit();
    try std.testing.expectEqualStrings("headless", platform.compositorName());
    try std.testing.expectEqualStrings("unknown", platform.keyboardLayout().name);
    try std.testing.expectEqual(0, platform.displays().len);
    try std.testing.expect(platform.isCursorVisible());
    try std.testing.expect(platform.quitsAfterLastWindowByDefault());
    var task = platform.requestWindowing(.headless);
    try std.testing.expectError(error.AlreadyHeadless, task.poll(.noop).ready);
}
test "linux platform APIs" {
    std.testing.refAllDecls(LinuxDispatcher);
    std.testing.refAllDecls(LinuxPlatform);
    std.testing.refAllDecls(Xkb);
    std.testing.refAllDecls(helpers);
    _ = @import("linux_platform/tests.zig");
    _ = display_tests;
    _ = @import("linux_platform/drm.zig");
    _ = @import("linux_platform/unix.zig");
}
