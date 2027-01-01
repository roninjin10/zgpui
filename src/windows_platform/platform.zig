//! Native GPUI Platform. Zig rewrite under Apache-2.0 of
//! crates/gpui_platform_windows/src/platform.rs at 8033604e6b36262fd4548998ff5d0091d824ff37.
//! Create, run and deinit on one thread. The backing allocator and Io must
//! outlive native callbacks. The application owns all open window handles.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const p = @import("../platform.zig");
const t = p.types;
const exec = @import("../executor.zig");
const s = @import("../scheduler.zig");
const clip = @import("../clipboard.zig");
const keys = @import("../keystroke.zig");
const Keymap = @import("../keymap.zig").Keymap;
const Action = @import("../action.zig").Action;
const CursorStyle = @import("../style.zig").CursorStyle;
const binding = @import("../platform/binding.zig");
const w = @import("abi.zig");
const msg = @import("messages.zig");
const util = @import("util.zig");
const rt = @import("winrt.zig");
const power = @import("power.zig");
const shell = @import("shell.zig");
const credentials = @import("credentials.zig");
const Display = @import("display.zig").WindowsDisplay;
const ForegroundQueue = @import("dispatcher.zig").ForegroundQueue;
const Task = exec.Task(void);
const VoidSlot = p.Slot(p.VoidCallback);

pub const Identity = struct {
    identifier: []const u8,
    name: []const u8,

    fn init(a: Allocator, identifier: []const u8, name: []const u8) !Identity {
        const copy = try a.dupe(u8, identifier);
        errdefer a.free(copy);
        return .{ .identifier = copy, .name = try a.dupe(u8, name) };
    }
    fn deinit(self: Identity, a: Allocator) void {
        a.free(self.identifier);
        a.free(self.name);
    }
};

/// Contract with WindowsWindow, DirectWrite, D3D11 and native services.
/// Call initOwned on the completed adapter. Slice inputs are borrowed. Window
/// IDs, actions and tasks are returned owned. The keyboard and text adapters
/// borrow stable storage. GPU recovery pointers are synchronous borrows.
pub const Bridge = binding.Binding(struct {
    textSystem: fn () p.PlatformTextSystem,
    keyboardLayout: fn () keys.PlatformKeyboardLayout,
    keyboardChanged: fn () void,
    attachGraphics: fn (bool) anyerror!void,
    hasWindows: fn () bool,
    detachGraphics: fn () void,
    reapWorkers: fn () void,
    usesDirectComposition: fn () bool,
    vsyncRunning: fn () bool,
    wakeVsync: fn () void,
    refreshDisplays: fn () void,
    installRecovery: fn (*anyopaque) bool,
    broadcastRecovery: fn (u32, isize) void,
    openWindow: fn (t.WindowId, t.WindowParams) anyerror!p.PlatformWindow,
    windowId: fn (usize) ?t.WindowId,
    windowIds: fn (Allocator, bool) anyerror![]t.WindowId,
    activate: fn (usize) void,
    applyAppearance: fn (t.WindowAppearance) void,
    applyCursor: fn (usize, bool, usize) void,
    translateAccelerator: fn (usize, u32, usize, isize) bool,
    readClipboard: fn (clip.ClipboardKind) ?clip.ClipboardItem,
    writeClipboard: fn (clip.ClipboardKind, clip.ClipboardItem) void,
    setClipboardImagePreferences: fn (clip.ClipboardImagePreferences) void,
    promptForPaths: fn (?usize, t.PathPromptOptions) p.PathsTask,
    promptForNewPath: fn (?usize, []const u8, ?[]const u8) p.NewPathTask,
    showNotification: fn (bool, ?Identity, t.SystemNotification) void,
    dismissNotification: fn ([]const u8) Task,
    onNotificationResponse: fn (p.NotificationCallback) void,
    dockAction: fn (Allocator, usize) ?Action,
    updateJumpList: fn ([]const t.MenuItem, ?p.JumpList) p.JumpListTask,
});

/// Create an owned service bridge for one pinned host. The factory context
/// only needs to live through init. The host has OLE and a running queue.
pub const Factory = struct {
    context: ?*anyopaque = null,
    has_d3d11: bool,
    create: *const fn (?*anyopaque, *WindowsPlatform) anyerror!Bridge,
};

const Callbacks = struct {
    quit: p.Slot(p.PredicateCallback) = .{},
    reopen: VoidSlot = .{},
    open_urls: p.Slot(p.OpenUrlsCallback) = .{},
    menu: p.Slot(p.MenuActionCallback) = .{},
    keyboard: VoidSlot = .{},
    sleep: VoidSlot = .{},
    wake: VoidSlot = .{},
    power_mode: VoidSlot = .{},
    displays: VoidSlot = .{},
    text_scale: VoidSlot = .{},

    fn deinit(self: *Callbacks) void {
        inline for (@typeInfo(Callbacks).@"struct".field_names) |name| @field(self, name).deinit();
    }
};

const Event = union(enum) {
    quit,
    displays,
    sleep,
    wake,
    power_changed,
    effective: t.PowerMode,
    scale: isize,

    fn deliver(event: Event, self: *WindowsPlatform) void {
        const callbacks = &self.callbacks;
        switch (event) {
            .quit => self.foreground.postQuit(),
            .displays => _ = callbacks.displays.invoke(.{}),
            .sleep => _ = callbacks.sleep.invoke(.{}),
            .wake => _ = callbacks.wake.invoke(.{}),
            .power_changed, .effective => {
                if (event == .effective) self.monitor.mode = event.effective;
                if (self.monitor.changed()) _ = callbacks.power_mode.invoke(.{});
            },
            .scale => |generation| if (self.listener) |listener| {
                if (listener.generation == generation) _ = callbacks.text_scale.invoke(.{});
            },
        }
    }
};

const Delivery = struct {
    pub const Output = void;
    host: *WindowsPlatform,
    event: Event,
    pub fn poll(self: *Delivery, _: s.Waker) s.Poll(void) {
        self.event.deliver(self.host);
        return .{ .ready = {} };
    }
};

fn sessionId() ?u32 {
    var id: u32 = 0;
    return if (w.ProcessIdToSessionId(w.GetCurrentProcessId(), &id) != 0) id else null;
}

fn interactive() bool {
    const station = w.GetProcessWindowStation();
    if (station == 0) return false;
    var flags: [3]u32 = undefined;
    return w.GetUserObjectInformationW(station, 1, &flags, @sizeOf(@TypeOf(flags)), null) != 0 and flags[2] & 1 != 0;
}

fn checkSession(requested: ?u32, current: ?u32, visible: bool) !void {
    if (requested != null and current != null and requested.? != current.?) return error.DifferentWindowsSession;
    if (!visible) return error.NoninteractiveWindowStation;
}

fn checkCanShow(environment: t.GraphicalEnvironment) !void {
    try checkSession(environment.session_id, sessionId(), interactive());
}

fn disableComposition() bool {
    var buf: [5]u16 = undefined;
    const length = w.GetEnvironmentVariableW(w.wide("GPUI_DISABLE_DIRECT_COMPOSITION"), &buf, buf.len);
    return (length == 1 and buf[0] == '1') or (length == 4 and std.mem.eql(u16, buf[0..4], w.wide("true")));
}

const Windowing = struct {
    resources: bool,
    windowed: bool = false,
    unavailable: ?anyerror = null,
    initial: ?t.WindowingRequest = null,

    fn chooseHeadless(self: *Windowing) !void {
        if (!self.resources) return error.HeadlessPlatform;
        if (!self.windowed and self.unavailable == null) return error.AlreadyHeadless;
        self.windowed = false;
        self.unavailable = null;
    }
    fn checkOpen(self: Windowing, shutting_down: bool) !void {
        if (shutting_down) return error.AppQuitting;
        if (!self.windowed) if (self.unavailable) |err| return err;
    }
};

const class_name = w.wide("GPUI::PlatformWindow");
const user_data = -21;

/// Thread-affine platform owner. Native callbacks borrow its stable address
/// until deinit detaches the message window and releases the service bridge.
pub const WindowsPlatform = struct {
    allocator: Allocator,
    io: std.Io,
    owner: std.Thread.Id,
    hwnd: usize = 0,
    validation_number: usize,
    icon: usize = 0,
    foreground: ForegroundQueue = undefined,
    headless: p.HeadlessWindows = undefined,
    services: ?Bridge = null,
    ready: bool = false,
    running: bool = false,
    shutting_down: bool = false,
    windowing: Windowing,
    disable_direct_composition: bool = false,
    callbacks: Callbacks = .{},
    appearance_override: ?t.WindowAppearance = null,
    cursor: usize,
    cursor_style: CursorStyle = .arrow,
    cursor_visible: bool = true,
    monitor: power.Monitor = .{},
    listener: ?rt.TextScaleListener = null,
    packaged: bool = false,
    identity: ?Identity = null,
    closing: std.ArrayList(Task) = .empty,
    display_cache: []p.PlatformDisplay = &.{},
    primary: ?p.PlatformDisplay = null,
    stack: []t.WindowId = &.{},
    debug_arena: std.heap.ArenaAllocator,

    /// Returns a pinned owner. Use platform() to borrow a p.Platform. The
    /// factory constructs the actual dependencies after OLE and HWND creation.
    pub fn init(a: Allocator, io: std.Io, headless: bool, factory: Factory) !*WindowsPlatform {
        if (builtin.os.tag != .windows) return error.UnsupportedPlatform;
        if (!headless and !factory.has_d3d11) return error.WindowingRequiresD3D11;
        const self = try createHost(a, io, headless);
        errdefer self.deinit();
        self.services = try factory.create(factory.context, self);
        self.monitor = power.Monitor.init(a, self.hwnd, self.validation_number);
        return self;
    }

    /// Attach graphics immediately for a visual test that runs its own loop.
    pub fn connectedForVisualTest(a: Allocator, io: std.Io, factory: Factory) !*WindowsPlatform {
        const self = try init(a, io, false, factory);
        errdefer self.deinit();
        try self.connect(.{ .session_id = sessionId() });
        return self;
    }

    fn createHost(a: Allocator, io: std.Io, headless: bool) !*WindowsPlatform {
        try rt.keepFactoriesLoaded();
        if (w.OleInitialize(null) < 0) return error.OleInitializationFailed;
        errdefer w.OleUninitialize();
        const self = try a.create(WindowsPlatform);
        errdefer a.destroy(self);
        var token: usize = 0;
        try io.randomSecure(std.mem.asBytes(&token));
        self.* = .{
            .allocator = a,
            .io = io,
            .owner = std.Thread.getCurrentId(),
            .validation_number = token,
            .windowing = .{ .resources = !headless },
            .cursor = try util.loadCursor(.arrow),
            .debug_arena = .init(a),
        };
        const module = w.GetModuleHandleW(null);
        const class: w.WindowClass = .{ .procedure = windowProcedure, .instance = module, .class_name = class_name };
        if (w.RegisterClassW(&class) == 0) {
            if (w.GetLastError() != 1410) return error.PlatformClassRegistrationFailed;
            var existing: w.WindowClass = undefined;
            if (w.GetClassInfoW(module, class_name, &existing) == 0 or existing.procedure != class.procedure)
                return error.PlatformWindowClassConflict;
        }
        // Hidden top-level tool windows receive display and end-session broadcasts.
        const hwnd = w.CreateWindowExW(0x80, class_name, null, 0, 0, 0, 0, 0, 0, 0, module, self);
        if (hwnd == 0) return error.PlatformWindowCreationFailed;
        errdefer _ = w.DestroyWindow(hwnd);
        if (util.getWindowLong(hwnd, user_data) != w.param(self)) return error.InvalidPlatformWindow;
        self.hwnd = hwnd;
        self.foreground = try .init(a, io, hwnd, token);
        errdefer self.foreground.deinit();
        self.headless = try .init(a, self.foreground.executor());
        self.disable_direct_composition = disableComposition();
        self.packaged = shell.hasPackageIdentity();
        if (!headless) self.icon = w.LoadImageW(module, 1, 1, 0, 0, 0x8040);
        self.ready = true;
        return self;
    }

    /// Release after returning from run and dropping application windows.
    pub fn deinit(self: *WindowsPlatform) void {
        std.debug.assert(self.owner == std.Thread.getCurrentId() and !self.running);
        self.shutting_down = true;
        self.finishClosures();
        self.ready = false;
        self.callbacks.deinit();
        self.monitor.deinit();
        if (self.listener) |*listener| listener.deinit();
        if (self.windowing.windowed) self.services.?.call("detachGraphics", .{});
        if (self.services) |*services| services.deinit();
        self.headless.deinit();
        self.foreground.deinit();
        self.closing.deinit(self.allocator);
        self.clearDisplays();
        if (self.primary) |*primary| primary.deinit();
        self.allocator.free(self.stack);
        self.debug_arena.deinit();
        if (self.identity) |old| old.deinit(self.allocator);
        // Even a failed DestroyWindow must not leave userdata pointing into freed memory.
        _ = util.setWindowLong(self.hwnd, user_data, 0);
        _ = w.DestroyWindow(self.hwnd);
        w.OleUninitialize();
        self.allocator.destroy(self);
    }

    /// The adapter borrows this owner, including when the adapter is cloned.
    pub fn platform(self: *WindowsPlatform) p.Platform {
        return .init(self);
    }
    pub fn platformInfo(_: *WindowsPlatform) t.PlatformInfo {
        return .{ .os = .windows, .target = .native };
    }
    pub fn foregroundExecutor(self: *WindowsPlatform) exec.ForegroundExecutor {
        return self.foreground.executor().clone();
    }
    pub fn textSystem(self: *WindowsPlatform) p.PlatformTextSystem {
        return self.services.?.call("textSystem", .{});
    }
    pub fn textScaleFactor(self: *WindowsPlatform) f32 {
        return rt.textScaleFactor(self.listener);
    }
    pub fn onTextScaleFactorChange(self: *WindowsPlatform, callback: p.VoidCallback) void {
        const generation = if (self.listener) |current| current.generation +% 1 else 1;
        const next = rt.TextScaleListener.init(self.allocator, self.hwnd, self.validation_number, generation) catch return p.discard(callback);
        if (self.listener) |*previous| previous.deinit();
        self.listener = next;
        self.callbacks.text_scale.replace(callback);
    }
    pub fn keyboardLayout(self: *WindowsPlatform) keys.PlatformKeyboardLayout {
        return self.services.?.call("keyboardLayout", .{});
    }
    pub fn keyboardMapper(self: *WindowsPlatform) keys.PlatformKeyboardMapper {
        return self.keyboardLayout().mapper;
    }
    pub fn onKeyboardLayoutChange(self: *WindowsPlatform, callback: p.VoidCallback) void {
        self.callbacks.keyboard.replace(callback);
    }

    fn enqueue(self: *WindowsPlatform, event: Event) void {
        var task = self.foreground.executor().spawn(Delivery{ .host = self, .event = event }) catch |err| {
            if (event == .quit) self.foreground.postQuit();
            std.log.warn("Could not queue Windows event ({s})", .{@errorName(err)});
            return;
        };
        task.detach();
    }
    pub fn run(self: *WindowsPlatform, launch: p.VoidCallback) void {
        self.runChecked(launch) catch |err| std.debug.panic("Windows message loop failed ({s})", .{@errorName(err)});
    }

    /// A fallible entry point for hosts that handle startup errors themselves.
    pub fn runChecked(self: *WindowsPlatform, launch: p.VoidCallback) !void {
        if (self.running or self.owner != std.Thread.getCurrentId()) {
            p.discard(launch);
            return error.InvalidUiThread;
        }
        self.running = true;
        defer self.running = false;
        self.shutting_down = false;
        if (self.windowing.resources and !self.windowing.windowed) {
            const request = self.windowing.initial orelse t.WindowingRequest{ .windowed = .{ .session_id = sessionId() } };
            self.windowing.initial = null;
            if (request == .windowed) {
                self.connect(request.windowed) catch |err| switch (err) {
                    error.NoninteractiveWindowStation, error.DifferentWindowsSession => self.windowing.unavailable = err,
                    else => {
                        p.discard(launch);
                        return err;
                    },
                };
            } else self.windowing.unavailable = null;
        }
        launch.invokeOnce(.{});
        defer {
            self.shutting_down = true;
            _ = self.callbacks.quit.invoke(.{});
            self.foreground.resumeAfterQuit();
            self.finishClosures();
        }
        while (try self.dispatchNextMessage()) {}
    }

    pub fn quit(self: *WindowsPlatform) void {
        if (!self.shutting_down) self.enqueue(.quit);
    }
    pub fn quitsAfterLastWindowByDefault(_: *WindowsPlatform) bool {
        return true;
    }
    pub fn setInitialWindowing(self: *WindowsPlatform, request: t.WindowingRequest) void {
        self.windowing.initial = request;
    }
    fn connect(self: *WindowsPlatform, environment: t.GraphicalEnvironment) !void {
        if (self.windowing.windowed) return error.AlreadyWindowed;
        try checkCanShow(environment);
        try self.services.?.call("attachGraphics", .{self.disable_direct_composition});
        self.windowing.windowed = true;
        self.windowing.unavailable = null;
    }
    fn switchMode(self: *WindowsPlatform, request: t.WindowingRequest) !void {
        if (!self.windowing.resources) return error.HeadlessPlatform;
        switch (request) {
            .windowed => |environment| try self.connect(environment),
            .headless => {
                const attached = self.windowing.windowed;
                if (attached and self.services.?.call("hasWindows", .{})) return error.WindowsOpen;
                try self.windowing.chooseHeadless();
                if (attached) self.services.?.call("detachGraphics", .{});
            },
        }
    }
    pub fn requestWindowing(self: *WindowsPlatform, request: t.WindowingRequest) p.ResultTask {
        return .ready(self.switchMode(request));
    }
    pub fn graphicalEnvironment(self: *WindowsPlatform) ?t.GraphicalEnvironment {
        return if (self.windowing.windowed) .{ .session_id = sessionId() } else null;
    }
    pub fn restart(self: *WindowsPlatform, path: ?[]const u8, args: []const []const u8) void {
        shell.restart(self.allocator, self.io, &self.foreground, path, args) catch |err|
            std.log.warn("Could not schedule restart ({s})", .{@errorName(err)});
    }
    pub fn activate(self: *WindowsPlatform, _: bool) void {
        if (self.windowing.windowed) self.services.?.call("activate", .{w.GetActiveWindow()});
    }
    pub fn activeWindow(self: *WindowsPlatform) ?t.WindowId {
        return self.lookup(w.GetActiveWindow());
    }
    fn lookup(self: *WindowsPlatform, hwnd: usize) ?t.WindowId {
        if (!self.windowing.windowed or hwnd == 0) return null;
        return self.services.?.call("windowId", .{hwnd});
    }
    fn dialogOwner(self: *WindowsPlatform) ?usize {
        const handle = w.GetActiveWindow();
        return if (self.lookup(handle) != null) handle else null;
    }
    pub fn windowStack(self: *WindowsPlatform) ?[]const t.WindowId {
        if (!self.windowing.windowed) return null;
        const next = self.services.?.call("windowIds", .{ self.allocator, true }) catch return null;
        self.allocator.free(self.stack);
        self.stack = next;
        return next;
    }
    pub fn openWindow(self: *WindowsPlatform, id: t.WindowId, params: t.WindowParams) !p.PlatformWindow {
        try self.windowing.checkOpen(self.shutting_down);
        if (!self.windowing.windowed) return self.headless.open(params, self.windowAppearance());
        return self.services.?.call("openWindow", .{ id, params });
    }
    pub fn windowAppearance(self: *WindowsPlatform) t.WindowAppearance {
        return self.appearance_override orelse (util.systemAppearance() catch .default);
    }
    pub fn setWindowAppearance(self: *WindowsPlatform, appearance: ?t.WindowAppearance) void {
        self.appearance_override = appearance;
        if (self.windowing.windowed) self.services.?.call("applyAppearance", .{self.windowAppearance()});
    }

    fn clearDisplays(self: *WindowsPlatform) void {
        for (self.display_cache) |*display| display.deinit();
        self.allocator.free(self.display_cache);
        self.display_cache = &.{};
    }
    /// Borrow through the next enumeration. A clone retains a particular snapshot.
    pub fn displays(self: *WindowsPlatform) []const p.PlatformDisplay {
        const next = Display.displays(self.allocator) catch return &.{};
        self.clearDisplays();
        self.display_cache = next;
        return next;
    }
    pub fn primaryDisplay(self: *WindowsPlatform) ?p.PlatformDisplay {
        const display = Display.primaryMonitor() orelse return null;
        const next = p.PlatformDisplay.initOwned(self.allocator, display) catch return null;
        if (self.primary) |*old| old.deinit();
        self.primary = next;
        return next;
    }
    pub fn onDisplaysChanged(self: *WindowsPlatform, callback: p.VoidCallback) void {
        self.callbacks.displays.replace(callback);
    }

    /// The JSON snapshot borrows storage through the next call.
    pub fn debugState(self: *WindowsPlatform) std.json.Value {
        _ = self.debug_arena.reset(.retain_capacity);
        return self.snapshot(self.debug_arena.allocator()) catch .null;
    }
    fn snapshot(self: *WindowsPlatform, a: Allocator) !std.json.Value {
        var state: std.json.ObjectMap = .empty;
        var registered = std.json.Array.init(a);
        const attached = self.windowing.windowed;
        if (attached) {
            const ids = try self.services.?.call("windowIds", .{ a, false });
            for (ids) |id| try registered.append(try jsonId(a, id));
        }
        const foreground = self.lookup(w.GetForegroundWindow());
        try state.put(a, "registered_window_ids", .{ .array = registered });
        try state.put(a, "foreground_window_id", if (foreground) |id| try jsonId(a, id) else .null);
        try state.put(a, "window_resources", .{ .bool = self.windowing.resources });
        try state.put(a, "graphics_available", .{ .bool = attached });
        try state.put(a, "direct_composition", if (attached) .{ .bool = self.services.?.call("usesDirectComposition", .{}) } else .null);
        try state.put(a, "vsync_running", .{ .bool = attached and self.services.?.call("vsyncRunning", .{}) });
        try state.put(a, "shutting_down", .{ .bool = self.shutting_down });
        return .{ .object = state };
    }
    fn jsonId(a: Allocator, id: t.WindowId) !std.json.Value {
        const n = @backingInt(id);
        if (n <= std.math.maxInt(i64)) return .{ .integer = @intCast(n) };
        return .{ .number_string = try std.fmt.allocPrint(a, "{d}", .{n}) };
    }

    pub fn openUrl(self: *WindowsPlatform, url: []const u8) void {
        shell.dispatch(self.allocator, self.foreground.executor(), .open, url);
    }
    pub fn onOpenUrls(self: *WindowsPlatform, callback: p.OpenUrlsCallback) void {
        self.callbacks.open_urls.replace(callback);
    }
    /// URL scheme registration is unsupported in the source Windows backend.
    pub fn registerUrlScheme(_: *WindowsPlatform, _: []const u8) p.ResultTask {
        return .ready(error.UrlSchemeRegistrationUnsupported);
    }
    pub fn promptForPaths(self: *WindowsPlatform, options: t.PathPromptOptions) p.PathsTask {
        return self.services.?.call("promptForPaths", .{ self.dialogOwner(), options });
    }
    pub fn promptForNewPath(self: *WindowsPlatform, dir: []const u8, name: ?[]const u8) p.NewPathTask {
        return self.services.?.call("promptForNewPath", .{ self.dialogOwner(), dir, name });
    }
    pub fn revealPath(self: *WindowsPlatform, path: []const u8) void {
        shell.dispatch(self.allocator, self.foreground.executor(), .reveal, path);
    }
    pub fn openWithSystem(self: *WindowsPlatform, path: []const u8) void {
        shell.dispatch(self.allocator, self.foreground.executor(), .open, path);
    }
    pub fn addRecentDocument(self: *WindowsPlatform, path: []const u8) void {
        shell.dispatch(self.allocator, self.foreground.executor(), .recent, path);
    }
    pub fn appPath(self: *WindowsPlatform) !p.Path {
        return shell.appPath(self.allocator, self.io);
    }
    pub fn pathForAuxiliaryExecutable(self: *WindowsPlatform, name: []const u8) !p.Path {
        return shell.auxiliaryPath(self.allocator, self.io, name);
    }
    pub fn onQuit(self: *WindowsPlatform, callback: p.PredicateCallback) void {
        self.callbacks.quit.replace(callback);
    }
    pub fn onReopen(self: *WindowsPlatform, callback: p.VoidCallback) void {
        self.callbacks.reopen.replace(callback);
    }
    pub fn onSystemSleep(self: *WindowsPlatform, callback: p.VoidCallback) void {
        self.callbacks.sleep.replace(callback);
    }
    pub fn onSystemWake(self: *WindowsPlatform, callback: p.VoidCallback) void {
        self.callbacks.wake.replace(callback);
        self.monitor.observeWake(self.hwnd);
    }
    pub fn preventAppNap(_: *WindowsPlatform, _: []const u8) t.ActivityGuard {
        return .noop();
    }
    pub fn preventIdleSleep(self: *WindowsPlatform, reason: []const u8) p.ActivityTask {
        const guard = power.preventIdleSleep(self.allocator, reason) catch |err| return .ready(.{ .failure = err });
        return .ready(.{ .success = guard });
    }
    pub fn powerMode(self: *WindowsPlatform) t.PowerMode {
        return self.monitor.mode;
    }
    pub fn onPowerModeChange(self: *WindowsPlatform, callback: p.VoidCallback) void {
        self.monitor.observeMode(self.hwnd);
        self.callbacks.power_mode.replace(callback);
    }

    pub fn setAppIdentity(self: *WindowsPlatform, id: []const u8, name: []const u8) void {
        if (self.packaged) return;
        const identity = Identity.init(self.allocator, id, name) catch return;
        shell.setAppId(self.allocator, id) catch |err| std.log.warn("Could not set AppUserModelID ({s})", .{@errorName(err)});
        if (self.identity) |old| old.deinit(self.allocator);
        self.identity = identity;
    }
    pub fn showSystemNotification(self: *WindowsPlatform, notification: t.SystemNotification) void {
        self.services.?.call("showNotification", .{ self.packaged, self.identity, notification });
    }
    pub fn dismissSystemNotification(self: *WindowsPlatform, tag: []const u8) Task {
        return self.services.?.call("dismissNotification", .{tag});
    }
    pub fn onSystemNotificationResponse(self: *WindowsPlatform, callback: p.NotificationCallback) void {
        self.services.?.call("onNotificationResponse", .{callback});
    }
    pub fn setDockMenu(self: *WindowsPlatform, menus: []const t.MenuItem, _: *const Keymap) void {
        var task = self.services.?.call("updateJumpList", .{ menus, null });
        task.detach();
    }
    pub fn onAppMenuAction(self: *WindowsPlatform, callback: p.MenuActionCallback) void {
        self.callbacks.menu.replace(callback);
    }
    pub fn performDockMenuAction(self: *WindowsPlatform, index: usize) void {
        self.post(msg.WM_GPUI_DOCK_MENU_ACTION, @bitCast(index));
    }
    pub fn updateJumpList(self: *WindowsPlatform, menus: []const t.MenuItem, entries: p.JumpList) p.JumpListTask {
        return self.services.?.call("updateJumpList", .{ menus, entries });
    }
    pub fn readClipboard(self: *WindowsPlatform, kind: clip.ClipboardKind) ?clip.ClipboardItem {
        return self.services.?.call("readClipboard", .{kind});
    }
    pub fn writeClipboard(self: *WindowsPlatform, kind: clip.ClipboardKind, item: clip.ClipboardItem) void {
        self.services.?.call("writeClipboard", .{ kind, item });
    }
    pub fn setClipboardImagePreferences(self: *WindowsPlatform, preferences: clip.ClipboardImagePreferences) void {
        self.services.?.call("setClipboardImagePreferences", .{preferences});
    }
    pub fn writeCredentials(self: *WindowsPlatform, key: []const u8, username: []const u8, password: []const u8) p.ResultTask {
        return credentials.update(self.allocator, self.foreground.executor(), key, username, password);
    }
    pub fn readCredentials(self: *WindowsPlatform, key: []const u8) p.CredentialsTask {
        return credentials.read(self.allocator, self.foreground.executor(), key);
    }
    pub fn deleteCredentials(self: *WindowsPlatform, key: []const u8) p.ResultTask {
        return credentials.update(self.allocator, self.foreground.executor(), key, null, &.{});
    }

    fn post(self: *WindowsPlatform, message: u32, lp: isize) void {
        if (w.PostMessageW(self.hwnd, message, self.validation_number, lp) == 0)
            std.log.warn("Could not post Windows message {d}", .{message});
    }
    pub fn setCursorStyle(self: *WindowsPlatform, style: CursorStyle) void {
        if (style == self.cursor_style) return;
        const cursor = util.loadCursor(style) catch return;
        self.cursor_style = style;
        if (cursor == self.cursor) return;
        self.cursor = cursor;
        if (self.cursor_visible) self.post(msg.WM_GPUI_REFRESH_CURSOR, 0);
    }
    pub fn hideCursorUntilMouseMoves(self: *WindowsPlatform) void {
        if (!self.cursor_visible) return;
        self.cursor_visible = false;
        self.post(msg.WM_GPUI_REFRESH_CURSOR, 0);
    }
    pub fn isCursorVisible(self: *WindowsPlatform) bool {
        return self.cursor_visible;
    }
    pub fn cursorHandle(self: *WindowsPlatform) usize {
        return if (self.cursor_visible) self.cursor else 0;
    }
    pub fn restoreCursorVisibility(self: *WindowsPlatform) bool {
        defer self.cursor_visible = true;
        return !self.cursor_visible;
    }
    fn refreshCursor(self: *WindowsPlatform) void {
        if (!self.windowing.windowed) return;
        const capture = w.GetCapture();
        const owner = if (capture != 0) capture else blk: {
            var point: w.Point = undefined;
            if (w.GetCursorPos(&point) == 0) return;
            break :blk w.WindowFromPoint(point);
        };
        self.services.?.call("applyCursor", .{ owner, capture != 0, self.cursorHandle() });
    }
    pub fn shouldAutoHideScrollbars(_: *WindowsPlatform) bool {
        return rt.autoHideScrollbars();
    }

    /// A modal owner can receive synchronous messages while its dialog closes.
    /// Continue dispatching until its foreground destruction has completed.
    pub fn trackWindowDestruction(self: *WindowsPlatform, destruction: Task) void {
        if (!self.shutting_down) {
            var i: usize = 0;
            while (i < self.closing.items.len) {
                if (self.closing.items[i].isReady()) {
                    var complete = self.closing.swapRemove(i);
                    complete.deinit();
                } else i += 1;
            }
        }
        self.closing.append(self.allocator, destruction) catch {
            // Keep ownership of the outstanding job even on allocation failure.
            var pending = destruction;
            self.waitForClosure(&pending);
        };
    }
    fn waitForClosure(self: *WindowsPlatform, task: *Task) void {
        defer task.deinit();
        pumpUntilClosed(Pump{ .host = self }, task);
    }
    fn pumpUntilClosed(pump: anytype, task: anytype) void {
        // Tracking can fail before the outer GetMessageW loop sees WM_QUIT.
        // Repost only when returning to that loop. Reposting inside this
        // nested pump could keep PeekMessageW busy and starve cleanup.
        var pending_quit: ?i32 = null;
        defer if (pending_quit) |code| {
            if (!pump.host.shutting_down) pump.postQuit(code);
        };
        while (!task.isReady()) {
            if (pump.peek(0)) |message| {
                if (quitCode(&message)) |code| {
                    pending_quit = code;
                } else pump.host.dispatchMessage(&message);
            } else {
                // A reentrant close or failed wake post can leave work in the
                // queue without a pending native wake. Preserve its wake flag.
                pump.host.drainDuringResize();
                if (task.isReady()) break;
                // A task completing off-thread need not post another message.
                pump.wait();
            }
        }
    }
    fn finishClosures(self: *WindowsPlatform) void {
        while (self.closing.pop()) |value| {
            var task = value;
            self.waitForClosure(&task);
        }
    }
    pub fn wakeVsync(self: *WindowsPlatform) void {
        if (self.windowing.windowed) self.services.?.call("wakeVsync", .{});
    }
    pub fn drainDuringResize(self: *WindowsPlatform) void {
        self.foreground.drainDuringResize();
    }

    fn dispatchNextMessage(self: *WindowsPlatform) !bool {
        var message: w.Message = undefined;
        self.foreground.recoverLostWake(Pump{ .host = self });
        self.foreground.repeatQuit();
        const result = w.GetMessageW(&message, 0, 0, 0);
        if (result < 0) return error.GetMessageFailed;
        if (result == 0) return false;
        self.dispatchMessage(&message);
        return true;
    }
    fn dispatchMessage(self: *WindowsPlatform, message: *const w.Message) void {
        if ((message.message == 0x100 or message.message == 0x104) and self.windowing.windowed and
            self.services.?.call("translateAccelerator", .{ message.hwnd, message.message, message.wparam, message.lparam })) return;
        _ = w.TranslateMessage(message);
        _ = w.DispatchMessageW(message);
    }
    fn quitCode(message: *const w.Message) ?i32 {
        if (message.message != 0x12) return null; // WM_QUIT
        return @bitCast(@as(u32, @truncate(message.wparam)));
    }
    const Pump = struct {
        host: *WindowsPlatform,
        pub fn run(self: Pump) void {
            // Posted wakes normally precede paint and input. Yield one paint
            // and the pending input before putting the next wake in the queue.
            if (self.pumpOne(0x00200000) == .quit) return;
            while (self.pumpOne(0x04070000) == .handled) {}
        }
        fn wait(_: Pump) void {
            _ = w.MsgWaitForMultipleObjectsEx(0, null, 50, 0x04ff, 4);
        }
        fn peek(_: Pump, category: u32) ?w.Message {
            var message: w.Message = undefined;
            return if (w.PeekMessageW(&message, 0, 0, 0, category | 1) != 0) message else null;
        }
        fn postQuit(_: Pump, code: i32) void {
            w.PostQuitMessage(code);
        }
        fn pumpOne(self: Pump, category: u32) enum { empty, handled, quit } {
            const message = self.peek(category) orelse return .empty;
            if (quitCode(&message)) |code| {
                self.postQuit(code);
                return .quit;
            }
            self.host.dispatchMessage(&message);
            return .handled;
        }
    };
    fn powerBroadcast(self: *WindowsPlatform, event: u32, lp: isize) void {
        if (event == 7 or event == 18) self.wakeVsync();
        switch (event) {
            4 => self.enqueue(.sleep),
            18 => self.enqueue(.wake),
            0x8013 => {
                if (self.monitor.effective != null) return;
                const mode = power.saverMode(power.powerSavingStatus(lp) orelse return);
                if (mode == self.monitor.mode) return;
                self.monitor.mode = mode;
                self.enqueue(.power_changed);
            },
            else => {},
        }
    }
    fn handleMessage(self: *WindowsPlatform, message: u32, wp: usize, lp: isize) ?isize {
        switch (message) {
            0x218 => {
                self.powerBroadcast(@truncate(wp), lp);
                return 1;
            },
            0x7e => {
                if (self.windowing.windowed) self.services.?.call("refreshDisplays", .{});
                self.enqueue(.displays);
                return 0;
            },
            0x11 => return 1,
            0x16 => {
                if (wp == 0) return null;
                if (self.callbacks.quit.invoke(.{}) orelse false) std.process.exit(0);
                self.foreground.postQuit();
                return 0;
            },
            else => {},
        }
        // No private message, particularly one containing a borrowed pointer,
        // may act on a recycled HWND or a message from a different instance.
        if (wp != self.validation_number) return null;
        switch (message) {
            msg.WM_GPUI_REFRESH_CURSOR => self.refreshCursor(),
            msg.WM_GPUI_TASK_DISPATCHED_ON_MAIN_THREAD => self.foreground.handleWake(ForegroundQueue.slice_budget, Pump{ .host = self }),
            msg.WM_GPUI_DOCK_MENU_ACTION => {
                const action = self.services.?.call("dockAction", .{ self.allocator, @bitCast(lp) }) orelse return 1;
                defer action.deinit(self.allocator);
                _ = self.callbacks.menu.invoke(.{&action});
            },
            msg.WM_GPUI_KEYBOARD_LAYOUT_CHANGED => {
                self.services.?.call("keyboardChanged", .{});
                _ = self.callbacks.keyboard.invoke(.{});
            },
            msg.WM_GPUI_FORCE_UPDATE_WINDOW, msg.WM_GPUI_GPU_DEVICE_LOST => {
                if (!self.windowing.windowed) return 0;
                if (message == msg.WM_GPUI_GPU_DEVICE_LOST) {
                    if (lp == 0) return null;
                    if (!self.services.?.call("installRecovery", .{w.pointer(anyopaque, lp)})) return 0;
                }
                self.services.?.call("broadcastRecovery", .{ message, lp });
            },
            @import("graphics.zig").worker_stopped => if (self.services) |services| services.call("reapWorkers", .{}),
            rt.scale_changed => self.enqueue(.{ .scale = lp }),
            power.mode_changed => {
                if (self.monitor.effective == null or lp < 0 or lp > 3) return null;
                self.enqueue(.{ .effective = @fromBackingInt(@as(u2, @intCast(lp))) });
            },
            else => return null,
        }
        return 0;
    }
};

fn windowProcedure(hwnd: usize, message: u32, wp: usize, lp: isize) callconv(.winapi) isize {
    if (message == 0x81) {
        // CREATESTRUCTW.lpCreateParams is the first pointer-sized member.
        if (lp == 0) return 0;
        const host = w.pointer(?*WindowsPlatform, lp).* orelse return 0;
        w.SetLastError(0);
        if (util.setWindowLong(hwnd, user_data, w.param(host)) == 0 and w.GetLastError() != 0) return 0;
    }
    const raw = util.getWindowLong(hwnd, user_data);
    if (message == 0x82) {
        _ = util.setWindowLong(hwnd, user_data, 0);
    } else if (raw != 0) {
        const self = w.pointer(WindowsPlatform, raw);
        if (self.ready) if (self.handleMessage(message, wp, lp)) |result| return result;
    }
    return w.DefWindowProcW(hwnd, message, wp, lp);
}

test "windows.windowing failed session fallback must be accepted before headless open" {
    try std.testing.expectError(error.DifferentWindowsSession, checkSession(42, 3, true));
    try std.testing.expectError(error.NoninteractiveWindowStation, checkSession(null, 3, false));
    try checkSession(3, null, true);
    var state: Windowing = .{ .resources = true, .unavailable = error.DifferentWindowsSession };
    try std.testing.expectError(error.DifferentWindowsSession, state.checkOpen(false));
    try state.chooseHeadless();
    try state.checkOpen(false);
    try std.testing.expectError(error.AppQuitting, state.checkOpen(true));
    try std.testing.expectError(error.AlreadyHeadless, state.chooseHeadless());
    state.resources = false;
    try std.testing.expectError(error.HeadlessPlatform, state.chooseHeadless());
}

test "windows.native backend and Win32 utility entry points compile for platform ABI" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    std.testing.refAllDecls(WindowsPlatform);
    std.testing.refAllDecls(util);
    std.testing.refAllDecls(@import("system_settings.zig").WindowsSystemSettings);
    std.testing.refAllDecls(Display);
    _ = &WindowsPlatform.init;
    _ = &WindowsPlatform.platform;
}

const testing = std.testing;
const NativeProbe = struct {
    host: *WindowsPlatform,
    events: [32]u8 = undefined,
    n: usize = 0,

    fn record(self: *NativeProbe, event: u8) void {
        self.events[self.n] = event;
        self.n += 1;
    }
    fn sleep(self: *NativeProbe) void {
        self.record('s');
    }
    fn wake(self: *NativeProbe) void {
        self.record('w');
    }
    fn display(self: *NativeProbe) void {
        self.record('d');
    }
    fn mode(self: *NativeProbe) void {
        self.record(if (self.host.powerMode() == .low_power) 'l' else 'u');
    }
    fn launch(self: *NativeProbe) void {
        self.record('r');
        self.host.quit();
    }
    fn quit(self: *NativeProbe) bool {
        self.record('q');
        const future = Close{ .probe = self };
        self.host.trackWindowDestruction(self.host.foreground.executor().spawn(future) catch unreachable);
        return true;
    }
    const Close = struct {
        pub const Output = void;
        probe: *NativeProbe,
        pub fn poll(self: *Close, _: s.Waker) s.Poll(void) {
            self.probe.record('c');
            return .{ .ready = {} };
        }
    };

    fn takeWake(self: *NativeProbe) ?w.Message {
        const wake_message = msg.WM_GPUI_TASK_DISPATCHED_ON_MAIN_THREAD;
        var message: w.Message = undefined;
        if (w.PeekMessageW(&message, self.host.hwnd, wake_message, wake_message, 1) == 0) return null;
        return message;
    }
    fn pump(self: *NativeProbe) void {
        while (self.takeWake()) |message| _ = w.DispatchMessageW(&message);
    }
};

test "windows.native hidden HWND validates wakes, defers broadcasts and drains work on shutdown" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const host = try WindowsPlatform.createHost(testing.allocator, testing.io, true);
    const handle = host.hwnd;
    {
        defer host.deinit();
        const platform = host.platform();
        const state = platform.debugState().object;
        try testing.expect(!state.get("graphics_available").?.bool);
        try testing.expect(!state.get("window_resources").?.bool);
        try testing.expect(!state.get("vsync_running").?.bool);
        try testing.expectEqual(0, state.get("registered_window_ids").?.array.items.len);
        var probe: NativeProbe = .{ .host = host };
        // Install callbacks without subscribing the test to machine-wide changes.
        host.callbacks.sleep.replace(.init(&probe, NativeProbe.sleep));
        host.callbacks.wake.replace(.init(&probe, NativeProbe.wake));
        host.callbacks.power_mode.replace(.init(&probe, NativeProbe.mode));
        platform.onDisplaysChanged(.init(&probe, NativeProbe.display));
        host.monitor.mode = .low_power;
        host.monitor.last_notified = .low_power;
        const Status = extern struct { guid: w.Guid = power.saving_status, size: u32 = 4, data: u32 = 0 };
        var status: Status = .{};
        try testing.expectEqual(1, w.SendMessageW(handle, 0x218, 4, 0));
        try testing.expectEqual(1, w.SendMessageW(handle, 0x218, 18, 0));
        try testing.expectEqual(1, w.SendMessageW(handle, 0x218, 0x8013, w.param(&status)));
        status.data = 0xffffffff;
        try testing.expectEqual(0, w.SendMessageW(handle, 0x7e, 32, 0));
        try testing.expectEqual(t.PowerMode.unknown, platform.powerMode());
        try testing.expectEqual(0, probe.n);
        const valid = probe.takeWake() orelse return error.WakeMissing;
        try testing.expect(probe.takeWake() == null);
        var wrong = valid;
        wrong.wparam ^= 1;
        _ = w.DispatchMessageW(&wrong);
        try testing.expectEqual(0, probe.n);
        _ = w.DispatchMessageW(&valid);
        probe.pump();
        try testing.expectEqualStrings("swud", probe.events[0..probe.n]);
        for ([_]u32{ 1, 0, 1 }) |sample| {
            status.data = sample;
            _ = w.SendMessageW(handle, 0x218, 0x8013, w.param(&status));
        }
        try testing.expectEqual(4, probe.n);
        probe.pump();
        try testing.expectEqualStrings("swudl", probe.events[0..probe.n]);
        platform.onQuit(.init(&probe, NativeProbe.quit));
        platform.run(.init(&probe, NativeProbe.launch));
        try testing.expectEqualStrings("swudlrqc", probe.events[0..probe.n]);
        try testing.expect(host.shutting_down);
    }
    try testing.expect(w.IsWindow(handle) == 0);
}

test "windows.native repeated platform lifetimes, headless choice, owned input window and background dispatch" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const Worker = struct {
        pub const Output = std.Thread.Id;
        pub fn run(_: *@This()) Output {
            return std.Thread.getCurrentId();
        }
        pub fn poll(self: *@This(), _: s.Waker) s.Poll(Output) {
            return .{ .ready = self.run() };
        }
    };
    for (0..2) |_| {
        const host = try WindowsPlatform.createHost(testing.allocator, testing.io, false);
        defer host.deinit();
        const platform = host.platform();
        var observer: NativeProbe = .{ .host = host };
        platform.onTextScaleFactorChange(.init(&observer, NativeProbe.display));
        try testing.expect(host.listener != null);
        const old_generation = host.listener.?.generation;
        _ = w.SendMessageW(host.hwnd, rt.scale_changed, host.validation_number, old_generation);
        platform.onTextScaleFactorChange(.init(&observer, NativeProbe.display));
        const replacement = host.listener.?.generation;
        try testing.expect(replacement != old_generation);
        _ = w.SendMessageW(host.hwnd, rt.scale_changed, host.validation_number, replacement);
        try testing.expectEqual(0, observer.n);
        observer.pump();
        try testing.expectEqualStrings("d", observer.events[0..observer.n]);
        // No read of user preferences, display data, shell state or clipboard.
        platform.setWindowAppearance(.dark);
        host.windowing.unavailable = error.DifferentWindowsSession;
        const options: t.WindowOptions = .{ .focus = false, .show = false };
        var params = options.toParams(null, t.DisplaySet{});
        defer params.deinit();
        try testing.expectError(error.DifferentWindowsSession, platform.openWindow(@fromBackingInt(1), params));
        var accept = platform.requestWindowing(.headless);
        defer accept.deinit();
        try accept.immediate;
        var window = try platform.openWindow(@fromBackingInt(1), params);
        defer window.deinit();
        try testing.expectEqual(t.WindowAppearance.dark, window.appearance());
        window.setInputHandler(try p.AnyInputHandler.init(testing.allocator, @as(u32, 37)));
        var taken = window.takeInputHandler().?;
        defer taken.deinit();
        try testing.expectEqual(37, taken.get(u32).?.*);
        try testing.expect(window.takeInputHandler() == null);
        try testing.expect(platform.windowStack() == null);
        const fg = platform.foregroundExecutor();
        defer fg.deinit();
        const bg = platform.backgroundExecutor();
        defer bg.deinit();
        for ([_]s.Priority{ .high, .medium, .low }) |priority| {
            var result = try bg.spawnWithPriority(priority, Worker{});
            defer result.deinit();
            try testing.expect((try fg.blockOn(&result)) != host.owner);
        }
        var blocking = try bg.spawnBlocking(Worker{});
        defer blocking.deinit();
        try testing.expect((try fg.blockOn(&blocking)) != host.owner);
        var timer = try bg.timer(.fromMilliseconds(1));
        defer timer.deinit();
        try fg.blockOn(&timer);
    }
}

test "windows.native failed factory releases its hidden HWND and headless builds reject windowing" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const Reject = struct {
        fn create(ctx: ?*anyopaque, host: *WindowsPlatform) !Bridge {
            const handle: *usize = @ptrCast(@alignCast(ctx.?));
            handle.* = host.hwnd;
            return error.ServiceUnavailable;
        }
    };
    var handle: usize = 0;
    const factory: Factory = .{ .context = &handle, .has_d3d11 = false, .create = Reject.create };
    try testing.expectError(error.WindowingRequiresD3D11, WindowsPlatform.init(testing.allocator, testing.io, false, factory));
    try testing.expectEqual(0, handle);
    try testing.expectError(error.ServiceUnavailable, WindowsPlatform.init(testing.allocator, testing.io, true, factory));
    try testing.expect(handle != 0 and w.IsWindow(handle) == 0);
}

test "windows.native launch in a different session requires explicit headless fallback" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const Launch = struct {
        host: *WindowsPlatform,
        result: anyerror!void = error.LaunchMissing,
        fn run(self: *@This()) void {
            defer self.host.quit();
            self.result = self.check();
        }
        fn check(self: *@This()) !void {
            const platform = self.host.platform();
            try testing.expect(platform.graphicalEnvironment() == null);
            const options: t.WindowOptions = .{ .focus = false, .show = false };
            var params = options.toParams(null, t.DisplaySet{});
            defer params.deinit();
            try testing.expectError(error.DifferentWindowsSession, platform.openWindow(@fromBackingInt(2), params));
            var accepted = platform.requestWindowing(.headless);
            defer accepted.deinit();
            try accepted.immediate;
            var window = try platform.openWindow(@fromBackingInt(2), params);
            defer window.deinit();
            try testing.expectEqual(t.WindowAppearance.light, window.appearance());
        }
    };
    const current = sessionId() orelse return error.SkipZigTest;
    const host = try WindowsPlatform.createHost(testing.allocator, testing.io, false);
    defer host.deinit();
    var launch: Launch = .{ .host = host };
    const platform = host.platform();
    platform.setWindowAppearance(.light);
    platform.setInitialWindowing(.{ .windowed = .{ .session_id = current +% 1 } });
    platform.run(.init(&launch, Launch.run));
    try launch.result;
    try testing.expect(host.shutting_down);
}

test "windows.native worker shutdown pumps synchronous messages without consuming the posted wake" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const host = try WindowsPlatform.createHost(testing.allocator, testing.io, true);
    defer host.deinit();
    var probe: NativeProbe = .{ .host = host };
    host.platform().onDisplaysChanged(.init(&probe, NativeProbe.display));
    const Sender = struct {
        fn send(hwnd: usize) void {
            _ = w.SendMessageW(hwnd, 0x7e, 32, 0);
        }
    };
    const thread = try std.Thread.spawn(.{}, Sender.send, .{host.hwnd});
    @import("graphics.zig").joinPumpingSentMessages(thread);
    try testing.expectEqual(0, probe.n);
    probe.pump();
    try testing.expectEqualStrings("d", probe.events[0..probe.n]);
}

test "windows.windowing nested close pump delivers pending work and preserves the outer quit code" {
    const Host = struct {
        shutting_down: bool,
        fetched: usize = 0,
        dispatched: usize = 0,
        done: bool = false,
        posted: ?i32 = null,

        fn dispatchMessage(self: *@This(), message: *const w.Message) void {
            std.debug.assert(message.message == msg.WM_GPUI_TASK_DISPATCHED_ON_MAIN_THREAD);
            self.dispatched += 1;
        }
        fn drainDuringResize(self: *@This()) void {
            self.done = true;
        }
        fn isReady(self: *const @This()) bool {
            return self.done;
        }
    };
    const Queue = struct {
        host: *Host,

        fn peek(self: @This(), category: u32) ?w.Message {
            std.debug.assert(category == 0);
            var message = std.mem.zeroes(w.Message);
            switch (self.host.fetched) {
                0 => {
                    message.message = 0x12;
                    message.wparam = @bitCast(@as(isize, -17));
                },
                1 => message.message = msg.WM_GPUI_TASK_DISPATCHED_ON_MAIN_THREAD,
                else => return null,
            }
            self.host.fetched += 1;
            return message;
        }
        fn wait(_: @This()) void {
            unreachable;
        }
        fn postQuit(self: @This(), code: i32) void {
            std.debug.assert(self.host.done and self.host.posted == null);
            self.host.posted = code;
        }
    };
    for ([_]bool{ false, true }) |shutting_down| {
        var host: Host = .{ .shutting_down = shutting_down };
        WindowsPlatform.pumpUntilClosed(Queue{ .host = &host }, &host);
        try testing.expectEqual(1, host.dispatched);
        try testing.expect(host.done);
        try testing.expectEqual(@as(?i32, if (shutting_down) null else -17), host.posted);
    }
}

test "windows.native busy foreground cannot starve quit or shutdown cleanup" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const Job = struct {
        pub const Output = void;
        const limit = 128;
        polls: *usize,
        pub fn poll(job: *@This(), waker: s.Waker) s.Poll(void) {
            job.polls.* += 1;
            if (job.polls.* == limit) return .{ .ready = {} };
            std.Io.sleep(testing.io, .fromMilliseconds(2), .awake) catch unreachable;
            waker.wakeByRef();
            return .pending;
        }
    };
    var polls: usize = 0;
    const host = try WindowsPlatform.createHost(testing.allocator, testing.io, true);
    defer host.deinit();
    var probe: NativeProbe = .{ .host = host };
    host.platform().onQuit(.init(&probe, NativeProbe.quit));
    var job = try host.foreground.executor().spawn(Job{ .polls = &polls });
    defer job.deinit();
    try host.runChecked(.init(&probe, NativeProbe.launch));
    try testing.expect(polls > 0 and polls < Job.limit);
    try testing.expectEqualStrings("rqc", probe.events[0..probe.n]);
}

test "windows.native repeat quit after a modal loop removes WM_QUIT" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const host = try WindowsPlatform.createHost(testing.allocator, testing.io, true);
    defer host.deinit();
    host.foreground.postQuit();
    defer host.foreground.resumeAfterQuit();
    const ModalLoop = struct {
        // Windows synthesizes WM_QUIT only after earlier posted messages
        // have been removed. A filtered peek can miss it on a busy thread.
        fn takeQuit() bool {
            var message: w.Message = undefined;
            while (w.PeekMessageW(&message, 0, 0, 0, 1) != 0) {
                if (WindowsPlatform.quitCode(&message) != null) return true;
            }
            return false;
        }
    };
    try testing.expect(ModalLoop.takeQuit());
    // WM_NULL guarantees dispatchNextMessage returns even if quit was lost.
    try testing.expect(w.PostMessageW(host.hwnd, 0, 0, 0) != 0);
    try testing.expect(try host.dispatchNextMessage());
    try testing.expect(ModalLoop.takeQuit());
}
