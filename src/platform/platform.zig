//! Runtime interface to the desktop, application and operating system.
//! See platform.zig for lifetime rules and backend registration.
const std = @import("std");
const Allocator = std.mem.Allocator;
const executor = @import("../executor.zig");
const clip = @import("../clipboard.zig");
const keys = @import("../keystroke.zig");
const Keymap = @import("../keymap.zig").Keymap;
const CursorStyle = @import("../style.zig").CursorStyle;
const p = @import("../platform.zig");
const t = @import("../platform_types.zig");
const binding = @import("binding.zig");

pub fn PlatformFor(comptime Handler: type) type {
    return struct {
        const Self = @This();
        pub const Window = p.PlatformWindowFor(Handler);
        pub const Methods = struct {
            platformInfo: fn () t.PlatformInfo,
            backgroundExecutor: ?fn () executor.BackgroundExecutor,
            foregroundExecutor: fn () executor.ForegroundExecutor,
            textSystem: fn () p.PlatformTextSystem,
            run: fn (p.VoidCallback) void,
            quit: fn () void,
            quitAfterFailedLaunch: ?fn () void,
            quitsAfterLastWindowByDefault: fn () bool,
            setInitialWindowing: ?fn (t.WindowingRequest) void,
            requestWindowing: ?fn (t.WindowingRequest) p.ResultTask,
            restart: fn (?[]const u8, []const []const u8) void,
            activate: fn (bool) void,
            displays: fn () []const p.PlatformDisplay,
            primaryDisplay: fn () ?p.PlatformDisplay,
            onDisplaysChanged: fn (p.VoidCallback) void,
            activeWindow: fn () ?t.WindowId,
            windowStack: ?fn () ?[]const t.WindowId,
            openWindow: fn (t.WindowId, t.WindowParams) anyerror!Window,
            windowAppearance: fn () t.WindowAppearance,
            setWindowAppearance: ?fn (?t.WindowAppearance) void,
            buttonLayout: ?fn () ?t.WindowButtonLayout,
            textScaleFactor: ?fn () f32,
            onTextScaleFactorChange: ?fn (p.VoidCallback) void,
            openUrl: fn ([]const u8) void,
            onOpenUrls: fn (p.OpenUrlsCallback) void,
            registerUrlScheme: fn ([]const u8) p.ResultTask,
            promptForPaths: fn (t.PathPromptOptions) p.PathsTask,
            promptForNewPath: fn ([]const u8, ?[]const u8) p.NewPathTask,
            canSelectMixedFilesAndDirs: ?fn () bool,
            revealPath: fn ([]const u8) void,
            openWithSystem: fn ([]const u8) void,
            addRecentDocument: ?fn ([]const u8) void,
            onQuit: fn (p.PredicateCallback) void,
            onReopen: fn (p.VoidCallback) void,
            onSystemSleep: ?fn (p.VoidCallback) void,
            onSystemWake: ?fn (p.VoidCallback) void,
            onAppLifecycle: ?fn (p.LifecycleCallback) void,
            onMemoryWarning: ?fn (p.VoidCallback) void,
            installMenus: ?fn ([]const t.Menu, *const Keymap) void,
            setMenus: ?fn ([]const t.Menu, *const Keymap) void,
            getMenus: ?fn () ?[]const t.Menu,
            setDockMenu: ?fn ([]const t.MenuItem, *const Keymap) void,
            onAppMenuAction: ?fn (p.MenuActionCallback) void,
            onWillOpenAppMenu: ?fn (p.VoidCallback) void,
            onValidateAppMenuCommand: ?fn (p.ValidateMenuCallback) void,
            debugState: ?fn () std.json.Value,
            thermalState: ?fn () t.ThermalState,
            onThermalStateChange: ?fn (p.VoidCallback) void,
            preventAppNap: fn ([]const u8) t.ActivityGuard,
            preventIdleSleep: fn ([]const u8) p.ActivityTask,
            powerMode: ?fn () t.PowerMode,
            onPowerModeChange: ?fn (p.VoidCallback) void,
            setAppIdentity: ?fn ([]const u8, []const u8) void,
            showSystemNotification: ?fn (t.SystemNotification) void,
            dismissSystemNotification: ?fn ([]const u8) executor.Task(void),
            onSystemNotificationResponse: ?fn (p.NotificationCallback) void,
            compositorName: ?fn () []const u8,
            graphicalEnvironment: ?fn () ?t.GraphicalEnvironment,
            appPath: fn () anyerror!p.Path,
            pathForAuxiliaryExecutable: fn ([]const u8) anyerror!p.Path,
            setCursorStyle: fn (CursorStyle) void,
            hideCursorUntilMouseMoves: fn () void,
            isCursorVisible: fn () bool,
            shouldAutoHideScrollbars: fn () bool,
            readClipboard: fn (clip.ClipboardKind) ?clip.ClipboardItem,
            writeClipboard: fn (clip.ClipboardKind, clip.ClipboardItem) void,
            setClipboardImagePreferences: ?fn (clip.ClipboardImagePreferences) void,
            readClipboardAsync: ?fn (clip.ClipboardKind) p.ClipboardTask,
            writeCredentials: fn ([]const u8, []const u8, []const u8) p.ResultTask,
            writeCredentialsIfNotExists: ?fn ([]const u8, []const u8, []const u8) p.AtomicWriteTask,
            readCredentials: fn ([]const u8) p.CredentialsTask,
            deleteCredentials: fn ([]const u8) p.ResultTask,
            keyboardLayout: fn () keys.PlatformKeyboardLayout,
            keyboardMapper: ?fn () keys.PlatformKeyboardMapper,
            onKeyboardLayoutChange: fn (p.VoidCallback) void,
            gestures: ?fn () ?p.PlatformGestures,
            setActivationPolicy: ?fn (t.ActivationPolicy) void,
            hide: ?fn () void,
            hideOtherApps: ?fn () void,
            unhideOtherApps: ?fn () void,
            performDockMenuAction: ?fn (usize) void,
            updateJumpList: ?fn ([]const t.MenuItem, p.JumpList) p.JumpListTask,
        };
        impl: binding.Binding(Methods),

        /// Borrow a native backend that outlives all uses of this handle.
        pub fn init(ptr: anytype) Self {
            return .{ .impl = .init(ptr) };
        }

        /// Take ownership of an already pinned backend on success. Its
        /// deinit method must free the backend on the final UI-thread release.
        pub fn initPinned(a: Allocator, ptr: anytype) !Self {
            return .{ .impl = try .initPinned(a, ptr) };
        }

        /// Dispatch through a borrowed field of a pinned object. On success
        /// the final platform release calls owner.deinit() on the UI thread.
        pub fn initPinnedOwner(a: Allocator, backend: anytype, owner: anytype) !Self {
            return .{ .impl = try .initPinnedOwner(a, backend, owner) };
        }

        /// Move the backend on success. Its deinit runs after the final release.
        pub fn initOwned(a: Allocator, backend: anytype) !Self {
            return .{ .impl = try .initOwned(a, backend) };
        }
        pub fn clone(self: Self) Self {
            return .{ .impl = self.impl.clone() };
        }
        pub fn deinit(self: *Self) void {
            self.impl.deinit();
        }

        pub fn platformInfo(self: Self) t.PlatformInfo {
            return self.impl.call("platformInfo", .{});
        }

        pub fn backgroundExecutor(self: Self) executor.BackgroundExecutor {
            if (self.impl.has("backgroundExecutor")) return self.impl.call("backgroundExecutor", .{});
            const foreground = self.foregroundExecutor();
            defer foreground.deinit();
            return foreground.backgroundExecutor();
        }

        pub fn foregroundExecutor(self: Self) executor.ForegroundExecutor {
            return self.impl.call("foregroundExecutor", .{});
        }

        pub fn textSystem(self: Self) p.PlatformTextSystem {
            return self.impl.call("textSystem", .{});
        }

        /// Take ownership of the launch callback and invoke it once after setup.
        pub fn run(self: Self, on_finish_launching: p.VoidCallback) void {
            return self.impl.call("run", .{on_finish_launching});
        }

        pub fn quit(self: Self) void {
            return self.impl.call("quit", .{});
        }

        /// Called after the launch callback has unwound its app borrow.
        /// A synchronous host may have no running dispatcher to drain a quit.
        pub fn quitAfterFailedLaunch(self: Self) void {
            if (self.impl.has("quitAfterFailedLaunch")) return self.impl.call("quitAfterFailedLaunch", .{});
            self.quit();
        }

        pub fn quitsAfterLastWindowByDefault(self: Self) bool {
            return self.impl.call("quitsAfterLastWindowByDefault", .{});
        }

        pub fn setInitialWindowing(self: Self, request: t.WindowingRequest) void {
            if (self.impl.has("setInitialWindowing")) return self.impl.call("setInitialWindowing", .{request});
        }

        pub fn requestWindowing(self: Self, request: t.WindowingRequest) p.ResultTask {
            if (self.impl.has("requestWindowing")) return self.impl.call("requestWindowing", .{request});
            return .ready(error.WindowingChangeUnsupported);
        }

        pub fn restart(self: Self, binary_path: ?[]const u8, arguments: []const []const u8) void {
            return self.impl.call("restart", .{ binary_path, arguments });
        }

        pub fn activate(self: Self, ignoring_other_apps: bool) void {
            return self.impl.call("activate", .{ignoring_other_apps});
        }

        pub fn displays(self: Self) []const p.PlatformDisplay {
            return self.impl.call("displays", .{});
        }

        pub fn primaryDisplay(self: Self) ?p.PlatformDisplay {
            return self.impl.call("primaryDisplay", .{});
        }

        pub fn onDisplaysChanged(self: Self, callback: p.VoidCallback) void {
            return self.impl.call("onDisplaysChanged", .{callback});
        }

        pub fn activeWindow(self: Self) ?t.WindowId {
            return self.impl.call("activeWindow", .{});
        }

        pub fn windowStack(self: Self) ?[]const t.WindowId {
            if (self.impl.has("windowStack")) return self.impl.call("windowStack", .{});
            return null;
        }

        pub fn openWindow(self: Self, handle: t.WindowId, options: t.WindowParams) anyerror!Window {
            return self.impl.call("openWindow", .{ handle, options });
        }

        pub fn windowAppearance(self: Self) t.WindowAppearance {
            return self.impl.call("windowAppearance", .{});
        }

        pub fn setWindowAppearance(self: Self, appearance: ?t.WindowAppearance) void {
            if (self.impl.has("setWindowAppearance")) return self.impl.call("setWindowAppearance", .{appearance});
        }

        pub fn buttonLayout(self: Self) ?t.WindowButtonLayout {
            if (self.impl.has("buttonLayout")) return self.impl.call("buttonLayout", .{});
            return null;
        }

        pub fn textScaleFactor(self: Self) f32 {
            if (self.impl.has("textScaleFactor")) return self.impl.call("textScaleFactor", .{});
            return 1;
        }

        pub fn onTextScaleFactorChange(self: Self, callback: p.VoidCallback) void {
            if (self.impl.has("onTextScaleFactorChange")) return self.impl.call("onTextScaleFactorChange", .{callback});
            p.discard(callback);
        }

        pub fn openUrl(self: Self, url: []const u8) void {
            return self.impl.call("openUrl", .{url});
        }

        pub fn onOpenUrls(self: Self, callback: p.OpenUrlsCallback) void {
            return self.impl.call("onOpenUrls", .{callback});
        }

        pub fn registerUrlScheme(self: Self, url: []const u8) p.ResultTask {
            return self.impl.call("registerUrlScheme", .{url});
        }

        pub fn promptForPaths(self: Self, options: t.PathPromptOptions) p.PathsTask {
            return self.impl.call("promptForPaths", .{options});
        }

        pub fn promptForNewPath(self: Self, directory: []const u8, suggested_name: ?[]const u8) p.NewPathTask {
            return self.impl.call("promptForNewPath", .{ directory, suggested_name });
        }

        pub fn canSelectMixedFilesAndDirs(self: Self) bool {
            if (self.impl.has("canSelectMixedFilesAndDirs")) return self.impl.call("canSelectMixedFilesAndDirs", .{});
            return false;
        }

        pub fn revealPath(self: Self, path: []const u8) void {
            return self.impl.call("revealPath", .{path});
        }

        pub fn openWithSystem(self: Self, path: []const u8) void {
            return self.impl.call("openWithSystem", .{path});
        }

        pub fn addRecentDocument(self: Self, path: []const u8) void {
            if (self.impl.has("addRecentDocument")) return self.impl.call("addRecentDocument", .{path});
        }

        pub fn onQuit(self: Self, callback: p.PredicateCallback) void {
            return self.impl.call("onQuit", .{callback});
        }

        pub fn onReopen(self: Self, callback: p.VoidCallback) void {
            return self.impl.call("onReopen", .{callback});
        }

        pub fn onSystemSleep(self: Self, callback: p.VoidCallback) void {
            if (self.impl.has("onSystemSleep")) return self.impl.call("onSystemSleep", .{callback});
            p.discard(callback);
        }

        pub fn onSystemWake(self: Self, callback: p.VoidCallback) void {
            if (self.impl.has("onSystemWake")) return self.impl.call("onSystemWake", .{callback});
            p.discard(callback);
        }

        pub fn onAppLifecycle(self: Self, callback: p.LifecycleCallback) void {
            if (self.impl.has("onAppLifecycle")) return self.impl.call("onAppLifecycle", .{callback});
            p.discard(callback);
        }

        pub fn onMemoryWarning(self: Self, callback: p.VoidCallback) void {
            if (self.impl.has("onMemoryWarning")) return self.impl.call("onMemoryWarning", .{callback});
            p.discard(callback);
        }

        pub fn installMenus(self: Self, menus: []const t.Menu, keymap: *const Keymap) void {
            if (self.impl.has("installMenus")) return self.impl.call("installMenus", .{ menus, keymap });
        }

        pub fn setMenus(self: Self, menus: []const t.Menu, keymap: *const Keymap) void {
            if (self.impl.has("setMenus")) return self.impl.call("setMenus", .{ menus, keymap });
            self.installMenus(menus, keymap);
        }

        pub fn getMenus(self: Self) ?[]const t.Menu {
            if (self.impl.has("getMenus")) return self.impl.call("getMenus", .{});
            return null;
        }

        pub fn setDockMenu(self: Self, menu: []const t.MenuItem, keymap: *const Keymap) void {
            if (self.impl.has("setDockMenu")) return self.impl.call("setDockMenu", .{ menu, keymap });
        }

        pub fn onAppMenuAction(self: Self, callback: p.MenuActionCallback) void {
            if (self.impl.has("onAppMenuAction")) return self.impl.call("onAppMenuAction", .{callback});
            p.discard(callback);
        }

        pub fn onWillOpenAppMenu(self: Self, callback: p.VoidCallback) void {
            if (self.impl.has("onWillOpenAppMenu")) return self.impl.call("onWillOpenAppMenu", .{callback});
            p.discard(callback);
        }

        pub fn onValidateAppMenuCommand(self: Self, callback: p.ValidateMenuCallback) void {
            if (self.impl.has("onValidateAppMenuCommand")) return self.impl.call("onValidateAppMenuCommand", .{callback});
            p.discard(callback);
        }

        pub fn debugState(self: Self) std.json.Value {
            if (self.impl.has("debugState")) return self.impl.call("debugState", .{});
            return .null;
        }

        pub fn thermalState(self: Self) t.ThermalState {
            if (self.impl.has("thermalState")) return self.impl.call("thermalState", .{});
            return .nominal;
        }

        pub fn onThermalStateChange(self: Self, callback: p.VoidCallback) void {
            if (self.impl.has("onThermalStateChange")) return self.impl.call("onThermalStateChange", .{callback});
            p.discard(callback);
        }

        pub fn preventAppNap(self: Self, reason: []const u8) t.ActivityGuard {
            return self.impl.call("preventAppNap", .{reason});
        }

        pub fn preventIdleSleep(self: Self, reason: []const u8) p.ActivityTask {
            return self.impl.call("preventIdleSleep", .{reason});
        }

        pub fn powerMode(self: Self) t.PowerMode {
            if (self.impl.has("powerMode")) return self.impl.call("powerMode", .{});
            return .unknown;
        }

        pub fn onPowerModeChange(self: Self, callback: p.VoidCallback) void {
            if (self.impl.has("onPowerModeChange")) return self.impl.call("onPowerModeChange", .{callback});
            p.discard(callback);
        }

        pub fn setAppIdentity(self: Self, identifier: []const u8, name: []const u8) void {
            if (self.impl.has("setAppIdentity")) return self.impl.call("setAppIdentity", .{ identifier, name });
        }

        pub fn showSystemNotification(self: Self, notification: t.SystemNotification) void {
            if (self.impl.has("showSystemNotification")) return self.impl.call("showSystemNotification", .{notification});
        }

        pub fn dismissSystemNotification(self: Self, tag: []const u8) executor.Task(void) {
            if (self.impl.has("dismissSystemNotification")) return self.impl.call("dismissSystemNotification", .{tag});
            return .ready({});
        }

        pub fn onSystemNotificationResponse(self: Self, callback: p.NotificationCallback) void {
            if (self.impl.has("onSystemNotificationResponse")) return self.impl.call("onSystemNotificationResponse", .{callback});
            p.discard(callback);
        }

        pub fn compositorName(self: Self) []const u8 {
            if (self.impl.has("compositorName")) return self.impl.call("compositorName", .{});
            return "";
        }

        pub fn graphicalEnvironment(self: Self) ?t.GraphicalEnvironment {
            if (self.impl.has("graphicalEnvironment")) return self.impl.call("graphicalEnvironment", .{});
            return null;
        }

        pub fn appPath(self: Self) anyerror!p.Path {
            return self.impl.call("appPath", .{});
        }

        pub fn pathForAuxiliaryExecutable(self: Self, name: []const u8) anyerror!p.Path {
            return self.impl.call("pathForAuxiliaryExecutable", .{name});
        }

        pub fn setCursorStyle(self: Self, style: CursorStyle) void {
            return self.impl.call("setCursorStyle", .{style});
        }

        pub fn hideCursorUntilMouseMoves(self: Self) void {
            return self.impl.call("hideCursorUntilMouseMoves", .{});
        }

        pub fn isCursorVisible(self: Self) bool {
            return self.impl.call("isCursorVisible", .{});
        }

        pub fn shouldAutoHideScrollbars(self: Self) bool {
            return self.impl.call("shouldAutoHideScrollbars", .{});
        }

        pub fn readClipboard(self: Self, kind: clip.ClipboardKind) ?clip.ClipboardItem {
            return self.impl.call("readClipboard", .{kind});
        }

        /// Transfer the entire item, including any image or metadata.
        pub fn writeClipboard(self: Self, kind: clip.ClipboardKind, item: clip.ClipboardItem) void {
            return self.impl.call("writeClipboard", .{ kind, item });
        }

        pub fn setClipboardImagePreferences(self: Self, preferences: clip.ClipboardImagePreferences) void {
            if (self.impl.has("setClipboardImagePreferences")) return self.impl.call("setClipboardImagePreferences", .{preferences});
        }

        pub fn readClipboardAsync(self: Self, kind: clip.ClipboardKind) p.ClipboardTask {
            if (self.impl.has("readClipboardAsync")) return self.impl.call("readClipboardAsync", .{kind});
            return .ready(.{ .success = self.readClipboard(kind) });
        }

        pub fn writeCredentials(self: Self, key: []const u8, username: []const u8, password: []const u8) p.ResultTask {
            return self.impl.call("writeCredentials", .{ key, username, password });
        }

        pub fn writeCredentialsIfNotExists(self: Self, key: []const u8, username: []const u8, password: []const u8) p.AtomicWriteTask {
            if (self.impl.has("writeCredentialsIfNotExists")) return self.impl.call("writeCredentialsIfNotExists", .{ key, username, password });
            return .ready(error.AtomicCredentialWriteUnsupported);
        }

        pub fn readCredentials(self: Self, key: []const u8) p.CredentialsTask {
            return self.impl.call("readCredentials", .{key});
        }

        pub fn deleteCredentials(self: Self, key: []const u8) p.ResultTask {
            return self.impl.call("deleteCredentials", .{key});
        }

        pub fn keyboardLayout(self: Self) keys.PlatformKeyboardLayout {
            return self.impl.call("keyboardLayout", .{});
        }

        pub fn keyboardMapper(self: Self) keys.PlatformKeyboardMapper {
            if (self.impl.has("keyboardMapper")) return self.impl.call("keyboardMapper", .{});
            return self.keyboardLayout().mapper;
        }

        pub fn onKeyboardLayoutChange(self: Self, callback: p.VoidCallback) void {
            return self.impl.call("onKeyboardLayoutChange", .{callback});
        }

        pub fn gestures(self: Self) ?p.PlatformGestures {
            if (self.impl.has("gestures")) return self.impl.call("gestures", .{});
            return null;
        }

        pub fn setActivationPolicy(self: Self, policy: t.ActivationPolicy) void {
            if (self.impl.has("setActivationPolicy")) return self.impl.call("setActivationPolicy", .{policy});
        }

        pub fn hide(self: Self) void {
            if (self.impl.has("hide")) return self.impl.call("hide", .{});
        }

        pub fn hideOtherApps(self: Self) void {
            if (self.impl.has("hideOtherApps")) return self.impl.call("hideOtherApps", .{});
        }

        pub fn unhideOtherApps(self: Self) void {
            if (self.impl.has("unhideOtherApps")) return self.impl.call("unhideOtherApps", .{});
        }

        pub fn performDockMenuAction(self: Self, action: usize) void {
            if (self.impl.has("performDockMenuAction")) return self.impl.call("performDockMenuAction", .{action});
        }

        /// Move the entries. A platform without a jump list returns no rows.
        pub fn updateJumpList(self: Self, menus: []const t.MenuItem, entries: p.JumpList) p.JumpListTask {
            if (self.impl.has("updateJumpList")) return self.impl.call("updateJumpList", .{ menus, entries });
            const allocator = entries.allocator;
            p.discard(entries);
            return .ready(.{ .allocator = allocator, .items = &.{} });
        }

        /// A borrowing view implementing the DisplaySet protocol used by
        /// WindowOptions.toParams, centered and maximized.
        pub const DisplayContext = struct {
            platform: Self,
            pub fn findDisplay(self: DisplayContext, id: t.DisplayId) ?t.DisplayInfo {
                for (self.platform.displays()) |display| {
                    if (display.id() == id) return display.snapshot();
                }
                return null;
            }

            pub fn primaryDisplay(self: DisplayContext) ?t.DisplayInfo {
                const display = self.platform.primaryDisplay() orelse return null;
                return display.snapshot();
            }
        };

        pub fn displayContext(self: Self) DisplayContext {
            return .{ .platform = self };
        }

        /// Install menu.zig's weak-app handlers. Move the weak owner on
        /// success, or pass a borrowed pointer lasting through registration.
        /// All three registrations share one capture, including when some
        /// hooks are unavailable or an action replaces the current menus.
        pub fn initAppMenus(self: Self, allocator: Allocator, weak: anytype) !void {
            const Weak = @TypeOf(weak);
            const Callbacks = t.AppMenuCallbacks(Weak);
            const Adapter = struct {
                allocator: Allocator,
                weak: Weak,
                refs: usize = 3,

                fn release(ctx: ?*anyopaque) void {
                    const state: *@This() = @ptrCast(@alignCast(ctx.?));
                    state.refs -= 1;
                    if (state.refs == 0) {
                        binding.drop(state.allocator, &state.weak);
                        state.allocator.destroy(state);
                    }
                }
                fn open(ctx: ?*anyopaque, _: p.VoidCallback.Args) void {
                    const state: *@This() = @ptrCast(@alignCast(ctx.?));
                    Callbacks.willOpen(state.weak);
                }
                fn action(ctx: ?*anyopaque, args: p.MenuActionCallback.Args) void {
                    const state: *@This() = @ptrCast(@alignCast(ctx.?));
                    Callbacks.dispatch(state.weak, args[0].*);
                }
                fn validate(ctx: ?*anyopaque, args: p.ValidateMenuCallback.Args) Allocator.Error!?t.MenuCommandState {
                    const state: *@This() = @ptrCast(@alignCast(ctx.?));
                    return Callbacks.validate(state.weak, args[0], args[1].*);
                }
            };
            const adapter = try allocator.create(Adapter);
            adapter.* = .{ .allocator = allocator, .weak = weak };
            self.onWillOpenAppMenu(.{ .context = adapter, .call = Adapter.open, .release = Adapter.release });
            self.onValidateAppMenuCommand(.{ .context = adapter, .call = Adapter.validate, .release = Adapter.release });
            self.onAppMenuAction(.{ .context = adapter, .call = Adapter.action, .release = Adapter.release });
        }
    };
}
