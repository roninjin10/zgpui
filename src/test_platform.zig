//! In-process platform simulations following crates/gpui/src/platform/test.rs
//! and platform/test/* at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Create a TestPlatform on a test foreground executor, pass platform() to
//! the application and use expectWindow(id) to inject events or inspect state.
//! Closing the owning PlatformWindow removes its registration even when tests
//! retain a TestWindow for inspection. Every retained handle requires deinit.
//! All hooks are main-thread except for releasing activity guards.
//!
//! Tests in test_platform/tests.zig demonstrate end-to-end window dispatch,
//! prompt responses and deterministic frame delivery.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const String = []const u8;
const p = @import("platform.zig");
const t = p.types;
const keys = @import("keystroke.zig");
const geo = @import("geometry.zig");
const scheduler = @import("scheduler.zig");
const Foreground = @import("executor.zig").ForegroundExecutor;
const clip = @import("clipboard.zig");
const SharedString = @import("shared_string.zig").SharedString;
const NoopTextSystem = @import("text_system.zig").NoopTextSystem;
const Cursor = @import("style.zig").CursorStyle;
const Action = @import("action.zig").Action;
const invoke = @import("entity.zig").invoke;
const dialogs = @import("test_platform/prompts.zig");
const services = @import("test_platform/services.zig");
pub const Prompt = dialogs.Prompt;
pub const Restart = dialogs.Restart;
pub const RestartTask = dialogs.RestartTask;
pub const Identity = services.Identity;
pub const RendererFactory = t.HeadlessRendererFactory(p.PlatformHeadlessRenderer);
pub const TestWindowFor = @import("test_platform/window.zig").TestWindowFor;
pub const TestPlatform = TestPlatformFor(p.AnyInputHandler);
pub const TestWindow = TestWindowFor(p.AnyInputHandler);

pub const TestDisplay = struct {
    display_id: t.DisplayId = .init(1),
    frame: p.Bounds = .{ .size = .init(geo.px(1920), geo.px(1080)) },
    refresh_interval: ?std.Io.Duration = .fromNanoseconds(std.time.ns_per_s / 60),

    pub fn withId(display_id: t.DisplayId) TestDisplay {
        return .{ .display_id = display_id };
    }
    pub fn id(self: TestDisplay) t.DisplayId {
        return self.display_id;
    }
    pub fn uuid(self: TestDisplay) ![16]u8 {
        var bytes: [16]u8 = undefined;
        @memcpy(bytes[0..8], "gpuidisp");
        std.mem.writeInt(u64, bytes[8..], self.display_id.toU64(), .big);
        return bytes;
    }
    pub fn bounds(self: TestDisplay) p.Bounds {
        return self.frame;
    }
    pub fn refreshInterval(self: TestDisplay) ?std.Io.Duration {
        return self.refresh_interval;
    }
};

fn hostInfo() t.PlatformInfo {
    const web = builtin.cpu.arch.isWasm();
    return .{ .target = if (web) .web else .native, .os = if (web) .unknown else @import("platform_types/environment.zig").native_os };
}

/// A typed specialization uses exactly the application's input handler.
/// init clones the foreground executor. Borrowed platform() adapters require
/// a stable address for this handle, ownedPlatform() makes its own owner.
pub fn TestPlatformFor(comptime Handler: type) type {
    return struct {
        const Self = @This();
        pub const Platform = p.PlatformFor(Handler);
        pub const Window = TestWindowFor(Handler);
        const WindowEntry = struct { id: t.WindowId, state: *Window.State };
        const clipboard_count = std.meta.tags(clip.ClipboardKind).len;
        state: *State,

        pub const State = struct {
            allocator: Allocator,
            refs: usize = 1,
            weak: usize = 1,
            foreground: Foreground,
            activity: *services.Activity,
            info: t.PlatformInfo,
            noop: NoopTextSystem = .{},
            text: ?p.PlatformTextSystem = null,
            renderer_factory: ?RendererFactory = null,
            registered: std.ArrayList(WindowEntry) = .empty,
            active: ?t.WindowId = null,
            screens: std.ArrayList(p.PlatformDisplay) = .empty,
            sleep: p.Slot(p.VoidCallback) = .{},
            wake: p.Slot(p.VoidCallback) = .{},
            displays_changed: p.Slot(p.VoidCallback) = .{},
            cursor: Cursor = .arrow,
            system_appearance: t.WindowAppearance = .light,
            appearance_override: ?t.WindowAppearance = null,
            visible: bool = true,
            clipboards: [clipboard_count]?clip.ClipboardItem = @splat(null),
            prompts: dialogs.Prompts = .{},
            url: ?String = null,
            revealed: ?String = null,
            opened: ?String = null,
            notifications: services.Notifications = .{},
            store: services.MemoryStore = .{},
            quit: p.Slot(p.PredicateCallback) = .{},
            validate: p.Slot(p.ValidateMenuCallback) = .{},
            show_menu: p.Slot(p.VoidCallback) = .{},
            menu_action: p.Slot(p.MenuActionCallback) = .{},
            open_urls: p.Slot(p.OpenUrlsCallback) = .{},
            reopen: p.Slot(p.VoidCallback) = .{},
            lifecycle: p.Slot(p.LifecycleCallback) = .{},
            memory: p.Slot(p.VoidCallback) = .{},
            failure: ?anyerror = null,

            pub fn retainWeak(self: *State) *State {
                self.weak += 1;
                return self;
            }
            pub fn releaseWeak(self: *State) void {
                self.weak -= 1;
                if (self.weak == 0) self.allocator.destroy(self);
            }
            pub fn upgrade(self: *State) ?Self {
                if (self.refs == 0) return null;
                self.refs += 1;
                return .{ .state = self };
            }
            fn release(self: *State) void {
                self.refs -= 1;
                if (self.refs != 0) return;
                const a = self.allocator;
                self.foreground.deinit();
                self.activity.release();
                if (self.renderer_factory) |*factory| factory.deinit();
                self.registered.deinit(a);
                for (self.screens.items) |*screen| screen.deinit();
                self.screens.deinit(a);
                self.sleep.deinit();
                self.wake.deinit();
                self.displays_changed.deinit();
                for (&self.clipboards) |*item| if (item.*) |*value| value.deinit();
                self.prompts.deinit(a);
                for ([_]?String{ self.url, self.revealed, self.opened }) |path| if (path) |value| a.free(value);
                self.notifications.deinit(a);
                self.store.deinit(a);
                self.quit.deinit();
                self.validate.deinit();
                self.show_menu.deinit();
                self.menu_action.deinit();
                self.open_urls.deinit();
                self.reopen.deinit();
                self.lifecycle.deinit();
                self.memory.deinit();
                self.releaseWeak();
            }
        };

        pub fn init(a: Allocator, foreground: Foreground) !Self {
            return withResources(a, foreground, null, null);
        }
        /// The text backend is borrowed. A renderer factory moves on success.
        pub fn withResources(a: Allocator, foreground: Foreground, text: ?p.PlatformTextSystem, factory: ?RendererFactory) !Self {
            const state = try a.create(State);
            const activity = services.Activity.init(a) catch |err| {
                a.destroy(state);
                return err;
            };
            state.* = .{ .allocator = a, .foreground = foreground.clone(), .activity = activity, .info = hostInfo(), .text = text };
            errdefer state.release();
            const result = Self{ .state = state };
            try result.addDisplay(.{});
            state.renderer_factory = factory;
            return result;
        }
        pub fn clone(self: Self) Self {
            return self.state.upgrade().?;
        }
        pub fn deinit(self: *Self) void {
            self.state.release();
            self.* = undefined;
        }
        pub fn platform(self: *Self) Platform {
            return .init(self);
        }
        pub fn ownedPlatform(self: Self) !Platform {
            var copy = self.clone();
            errdefer copy.deinit();
            return .initOwned(self.state.allocator, copy);
        }

        /// Infallible host methods retain the first error for the harness.
        pub fn recordError(self: Self, err: anyerror) void {
            if (self.state.failure == null) self.state.failure = err;
        }
        pub fn check(self: Self) !void {
            if (self.state.failure) |err| return err;
        }
        pub fn platformInfo(self: Self) t.PlatformInfo {
            return self.state.info;
        }
        pub fn setPlatformInfo(self: Self, info: t.PlatformInfo) void {
            self.state.info = info;
        }
        pub fn foregroundExecutor(self: Self) Foreground {
            return self.state.foreground.clone();
        }
        pub fn textSystem(self: Self) p.PlatformTextSystem {
            return self.state.text orelse .init(&self.state.noop);
        }
        pub fn keyboardLayout(_: Self) keys.PlatformKeyboardLayout {
            return .{ .id = "gpui.keyboard.example", .name = "gpui.keyboard.example" };
        }
        pub fn onKeyboardLayoutChange(_: Self, cb: p.VoidCallback) void {
            p.discard(cb);
        }
        pub fn windowAppearance(self: Self) t.WindowAppearance {
            return self.state.appearance_override orelse self.state.system_appearance;
        }
        pub fn setWindowAppearance(self: Self, value: ?t.WindowAppearance) void {
            self.state.appearance_override = value;
            self.updateAppearances();
        }
        pub fn simulateSystemAppearanceChange(self: Self, value: t.WindowAppearance) void {
            self.state.system_appearance = value;
            self.updateAppearances();
        }
        fn updateAppearances(self: Self) void {
            var pin = self.clone();
            defer pin.deinit();
            const a = self.state.allocator;
            const snapshot = self.windows(a) catch |err| return self.recordError(err);
            defer a.free(snapshot);
            for (snapshot) |*item| {
                defer item.deinit();
                item.simulateAppearanceChange(self.windowAppearance());
            }
        }

        fn addDisplay(self: Self, screen: TestDisplay) !void {
            const a = self.state.allocator;
            try self.state.screens.ensureUnusedCapacity(a, 1);
            self.state.screens.appendAssumeCapacity(try .initOwned(a, screen));
        }
        pub fn displays(self: Self) []const p.PlatformDisplay {
            return self.state.screens.items;
        }
        pub fn primaryDisplay(self: Self) ?p.PlatformDisplay {
            return if (self.displays().len == 0) null else self.displays()[0];
        }
        pub fn findDisplay(self: Self, id: t.DisplayId) ?p.PlatformDisplay {
            for (self.displays()) |screen| if (screen.id() == id) return screen;
            return null;
        }
        pub fn onSystemSleep(self: Self, cb: p.VoidCallback) void {
            self.state.sleep.replace(cb);
        }
        pub fn onSystemWake(self: Self, cb: p.VoidCallback) void {
            self.state.wake.replace(cb);
        }
        pub fn simulateSystemSleep(self: Self) void {
            _ = self.state.sleep.invoke(.{});
        }
        pub fn simulateSystemWake(self: Self) void {
            _ = self.state.wake.invoke(.{});
        }
        pub fn onDisplaysChanged(self: Self, cb: p.VoidCallback) void {
            self.state.displays_changed.replace(cb);
        }
        pub fn connectDisplay(self: Self, id: t.DisplayId, interval: ?std.Io.Duration) !void {
            try self.addDisplay(.{ .display_id = id, .refresh_interval = interval });
        }
        pub fn simulateDisplayAdded(self: Self, id: t.DisplayId, interval: ?std.Io.Duration) !void {
            try self.connectDisplay(id, interval);
            _ = self.state.displays_changed.invoke(.{});
        }
        pub fn simulateDisplayRemoved(self: Self, id: t.DisplayId) void {
            const list = &self.state.screens;
            var i: usize = 0;
            while (i < list.items.len) {
                if (list.items[i].id() == id) p.discard(list.orderedRemove(i)) else i += 1;
            }
            _ = self.state.displays_changed.invoke(.{});
        }
        pub fn simulateDisplayRefreshIntervalChange(self: Self, id: t.DisplayId, interval: ?std.Io.Duration) !void {
            // Existing windows keep the snapshot they opened with.
            const n = self.displays().len;
            const a = self.state.allocator;
            var next: std.ArrayList(p.PlatformDisplay) = .empty;
            defer {
                for (next.items) |*screen| screen.deinit();
                next.deinit(a);
            }
            try next.ensureTotalCapacity(self.state.allocator, n);
            for (self.displays()) |screen| {
                next.appendAssumeCapacity(if (screen.id() == id) try .initOwned(self.state.allocator, TestDisplay{ .display_id = id, .refresh_interval = interval }) else screen.clone());
            }
            std.mem.swap(std.ArrayList(p.PlatformDisplay), &next, &self.state.screens);
            _ = self.state.displays_changed.invoke(.{});
        }

        /// The adapter owns registration. Lookup handles keep state alive
        /// for inspection and never extend registration.
        pub fn openWindow(self: Self, id: t.WindowId, params: t.WindowParams) !Platform.Window {
            var retained = self.clone();
            defer retained.deinit();
            const a = self.state.allocator;
            const wanted = if (params.display_id) |display_id| self.findDisplay(display_id) else null;
            const selected = wanted orelse self.primaryDisplay();
            var screen = if (selected) |display| display.clone() else try p.PlatformDisplay.initOwned(a, TestDisplay{});
            var renderer = if (self.state.renderer_factory) |*factory| factory.open() catch |err| {
                screen.deinit();
                return err;
            } else null;
            var window_handle = Window.init(self, id, params, screen, renderer) catch |err| {
                if (renderer) |*value| value.deinit();
                screen.deinit();
                return err;
            };
            errdefer window_handle.deinit();
            const list = &self.state.registered;
            var pos: usize = 0;
            while (pos < list.items.len and @backingInt(list.items[pos].id) < @backingInt(id)) pos += 1;
            if (pos < list.items.len and list.items[pos].id == id) return error.DuplicateWindowId;
            try list.ensureUnusedCapacity(a, 1);
            const result = try Platform.Window.initOwned(a, window_handle);
            list.insertAssumeCapacity(pos, .{ .id = id, .state = window_handle.state });
            return result;
        }
        pub fn removeWindow(self: Self, id: t.WindowId, owner: *Window.State) void {
            for (self.state.registered.items, 0..) |entry, i| {
                if (entry.id == id and entry.state == owner) {
                    _ = self.state.registered.orderedRemove(i);
                    if (self.state.active == id) self.state.active = null;
                    return;
                }
            }
        }
        pub fn window(self: Self, id: t.WindowId) ?Window {
            return self.windowById(id);
        }
        pub fn windowById(self: Self, id: t.WindowId) ?Window {
            for (self.state.registered.items) |entry| if (entry.id == id) return entry.state.upgrade();
            return null;
        }
        pub fn expectWindow(self: Self, id: t.WindowId) Window {
            return self.window(id) orelse std.debug.panic("unknown simulated window {d}", .{@backingInt(id)});
        }
        /// Release each retained handle followed by freeing the slice.
        pub fn windows(self: Self, a: Allocator) ![]Window {
            const result = try a.alloc(Window, self.state.registered.items.len);
            for (result, self.state.registered.items) |*item, entry| item.* = entry.state.upgrade().?;
            return result;
        }
        /// Only windows scheduled at entry participate. Recheck registration
        /// before each delivery, as an earlier callback may close another window.
        pub fn dispatchPendingFrames(self: Self, should_continue: anytype, deliver: anytype) !bool {
            var retained = self.clone();
            defer retained.deinit();
            const a = self.state.allocator;
            var pending: std.ArrayList(t.WindowId) = .empty;
            defer pending.deinit(a);
            for (self.state.registered.items) |entry| if (entry.state.scheduled) {
                try pending.append(a, entry.id);
            };
            var dispatched = false;
            for (pending.items) |id| {
                if (!invoke(should_continue, .{})) break;
                var item = self.window(id) orelse continue;
                defer item.deinit();
                const sent: bool = invoke(deliver, .{item});
                dispatched = dispatched or sent;
            }
            return dispatched;
        }

        pub fn activeWindow(self: Self) ?t.WindowId {
            return self.state.active;
        }
        pub fn setActiveWindow(self: Self, id: ?t.WindowId) !void {
            const previous = self.state.active;
            if (previous == id) return;
            self.state.active = id;
            errdefer self.state.active = previous;
            var change = Activation{ .weak = self.state.retainWeak(), .previous = previous, .next = id };
            errdefer change.deinit();
            var task = try self.state.foreground.spawn(change);
            task.detach();
        }
        const Activation = struct {
            pub const Output = void;
            weak: *State,
            previous: ?t.WindowId,
            next: ?t.WindowId,
            pub fn poll(self: *Activation, _: scheduler.Waker) scheduler.Poll(void) {
                var owner = self.weak.upgrade() orelse return .{ .ready = {} };
                defer owner.deinit();
                if (self.previous) |id| if (owner.window(id)) |value| {
                    var old = value;
                    defer old.deinit();
                    old.simulateActiveStatusChange(false);
                };
                if (self.next) |id| if (owner.window(id)) |value| {
                    var current = value;
                    defer current.deinit();
                    current.simulateActiveStatusChange(true);
                };
                return .{ .ready = {} };
            }
            pub fn deinit(self: *Activation) void {
                self.weak.releaseWeak();
            }
        };

        pub fn run(_: Self, launch: p.VoidCallback) void {
            launch.invokeOnce(.{});
        }
        pub fn activate(_: Self, _: bool) void {}
        pub fn quitsAfterLastWindowByDefault(self: Self) bool {
            return !self.platformInfo().isMac();
        }
        pub fn onQuit(self: Self, cb: p.PredicateCallback) void {
            self.state.quit.replace(cb);
        }
        pub fn quit(self: Self) void {
            var request = Quit{ .owner = self.clone() };
            var task = self.state.foreground.spawn(request) catch |err| {
                request.deinit();
                self.recordError(err);
                return;
            };
            task.detach();
        }
        pub fn quitAfterFailedLaunch(self: Self) void {
            // run() returns directly. A failed constructor may destroy the
            // dispatcher immediately, before an enqueued quit can run.
            self.deliverQuit();
        }
        fn deliverQuit(self: Self) void {
            const slot = &self.state.quit;
            if (slot.take()) |cb| {
                if (cb.invoke(.{})) p.discard(cb) else slot.replace(cb);
            }
        }
        const Quit = struct {
            pub const Output = void;
            owner: Self,
            pub fn poll(self: *Quit, _: scheduler.Waker) scheduler.Poll(void) {
                self.owner.deliverQuit();
                return .{ .ready = {} };
            }
            pub fn deinit(self: *Quit) void {
                self.owner.deinit();
            }
        };
        pub fn expectRestart(self: Self) !RestartTask {
            return self.state.prompts.expectRestart(self.state.allocator, self.state.foreground);
        }
        pub fn restart(self: Self, binary: ?String, args: []const String) void {
            self.state.prompts.respondRestart(self.state.allocator, binary, args) catch |err| self.recordError(err);
        }
        pub fn preventAppNap(_: Self, _: String) t.ActivityGuard {
            return .{};
        }
        pub fn preventIdleSleep(self: Self, _: String) p.ActivityTask {
            return self.state.activity.prevent(self.state.foreground) catch |err| .ready(.{ .failure = err });
        }
        pub fn activeIdleSleepPreventions(self: Self) usize {
            return self.state.activity.count.load(.seq_cst);
        }
        pub fn setIdleSleepPreventionDelay(self: Self, delay: std.Io.Duration) void {
            self.state.activity.delay = delay;
        }
        pub fn setIdleSleepPreventionFails(self: Self, value: bool) void {
            self.state.activity.fail = value;
        }
        pub fn onWillOpenAppMenu(self: Self, cb: p.VoidCallback) void {
            self.state.show_menu.replace(cb);
        }
        pub fn onAppMenuAction(self: Self, cb: p.MenuActionCallback) void {
            self.state.menu_action.replace(cb);
        }
        pub fn simulateMenuOpen(self: Self) void {
            _ = self.state.show_menu.invoke(.{});
        }
        pub fn simulateMenuAction(self: Self, action: *const Action) void {
            _ = self.state.menu_action.invoke(.{action});
        }
        pub fn onValidateAppMenuCommand(self: Self, cb: p.ValidateMenuCallback) void {
            self.state.validate.replace(cb);
        }
        pub fn menuCommandState(self: Self, a: Allocator, action: *const Action) !?t.MenuCommandState {
            return self.state.validate.invoke(.{ a, action }) orelse return null;
        }
        pub fn onOpenUrls(self: Self, cb: p.OpenUrlsCallback) void {
            self.state.open_urls.replace(cb);
        }
        pub fn onReopen(self: Self, cb: p.VoidCallback) void {
            self.state.reopen.replace(cb);
        }
        pub fn onAppLifecycle(self: Self, cb: p.LifecycleCallback) void {
            self.state.lifecycle.replace(cb);
        }
        pub fn onMemoryWarning(self: Self, cb: p.VoidCallback) void {
            self.state.memory.replace(cb);
        }
        pub fn simulateOpenUrls(self: Self, urls: []const String) void {
            _ = self.state.open_urls.invoke(.{urls});
        }
        pub fn simulateReopen(self: Self) void {
            _ = self.state.reopen.invoke(.{});
        }
        pub fn simulateAppLifecycle(self: Self, phase: t.AppLifecyclePhase) void {
            _ = self.state.lifecycle.invoke(.{phase});
        }
        pub fn simulateMemoryWarning(self: Self) void {
            _ = self.state.memory.invoke(.{});
        }

        pub fn prompt(self: Self, message: String, detail: ?String, answers: []const t.PromptButton) !p.PromptTask {
            return self.state.prompts.prompt(self.state.allocator, self.state.foreground, message, detail, answers);
        }
        pub fn simulatePromptAnswer(self: Self, label: String) !void {
            try self.state.prompts.answer(self.state.allocator, label);
        }
        pub fn pendingPrompt(self: Self) ?Prompt {
            return self.state.prompts.pending();
        }
        pub fn hasPendingPrompt(self: Self) bool {
            return self.pendingPrompt() != null;
        }
        pub fn promptForPaths(self: Self, options: t.PathPromptOptions) p.PathsTask {
            return self.state.prompts.requestPaths(self.state.allocator, self.state.foreground, options) catch |err| .ready(.{ .failure = err });
        }
        pub fn promptForNewPath(self: Self, directory: String, _: ?String) p.NewPathTask {
            return self.state.prompts.requestNewPath(self.state.allocator, self.state.foreground, directory) catch |err| .ready(.{ .failure = err });
        }
        pub fn didPromptForPaths(self: Self) bool {
            return self.state.prompts.paths.items.len != 0;
        }
        pub fn didPromptForNewPath(self: Self) bool {
            return self.state.prompts.new_paths.items.len != 0;
        }
        pub fn simulatePathPromptResponse(self: Self, select: anytype) !void {
            try self.state.prompts.selectPaths(self.state.allocator, select);
        }
        pub fn simulateNewPathSelection(self: Self, select: anytype) !void {
            try self.state.prompts.selectNewPath(self.state.allocator, select);
        }
        pub fn canSelectMixedFilesAndDirs(_: Self) bool {
            return true;
        }

        fn remember(self: Self, slot: *?String, value: String) void {
            const a = self.state.allocator;
            const owned = a.dupe(u8, value) catch |err| {
                self.recordError(err);
                return;
            };
            if (slot.*) |old| a.free(old);
            slot.* = owned;
        }
        pub fn openUrl(self: Self, url: String) void {
            self.remember(&self.state.url, url);
        }
        pub fn openedUrl(self: Self) ?String {
            return self.state.url;
        }
        pub fn revealPath(self: Self, path: String) void {
            self.remember(&self.state.revealed, path);
        }
        pub fn revealedPath(self: Self) ?String {
            return self.state.revealed;
        }
        pub fn openWithSystem(self: Self, path: String) void {
            self.remember(&self.state.opened, path);
        }
        pub fn openedPath(self: Self) ?String {
            return self.state.opened;
        }
        pub fn registerUrlScheme(_: Self, _: String) p.ResultTask {
            return .ready({});
        }
        pub fn appPath(_: Self) !p.Path {
            return error.AppPathUnavailable;
        }
        pub fn pathForAuxiliaryExecutable(_: Self, _: String) !p.Path {
            return error.AuxiliaryExecutableUnavailable;
        }
        pub fn setCursorStyle(self: Self, style: Cursor) void {
            self.state.cursor = style;
        }
        pub fn cursorStyle(self: Self) Cursor {
            return self.state.cursor;
        }
        pub fn hideCursorUntilMouseMoves(self: Self) void {
            self.state.visible = false;
        }
        pub fn restoreCursorVisibility(self: Self) void {
            self.state.visible = true;
        }
        pub fn isCursorVisible(self: Self) bool {
            return self.state.visible;
        }
        pub fn shouldAutoHideScrollbars(_: Self) bool {
            return false;
        }
        pub fn readClipboard(self: Self, kind: clip.ClipboardKind) ?clip.ClipboardItem {
            return if (self.state.clipboards[@backingInt(kind)]) |item| item.clone() else null;
        }
        pub fn writeClipboard(self: Self, kind: clip.ClipboardKind, item: clip.ClipboardItem) void {
            const slot = &self.state.clipboards[@backingInt(kind)];
            if (slot.*) |*old| old.deinit();
            slot.* = item;
        }
        pub fn writeCredentials(self: Self, key: String, user: String, data: String) p.ResultTask {
            return .ready(self.state.store.write(self.state.allocator, key, user, data));
        }
        pub fn readCredentials(self: Self, key: String) p.CredentialsTask {
            const value = self.state.store.read(self.state.allocator, key) catch |err| return .ready(.{ .failure = err });
            return .ready(.{ .success = value });
        }
        pub fn deleteCredentials(self: Self, key: String) p.ResultTask {
            self.state.store.remove(self.state.allocator, key);
            return .ready({});
        }
        pub fn setAppIdentity(self: Self, id: String, name: String) void {
            self.state.notifications.setIdentity(self.state.allocator, id, name) catch |err| self.recordError(err);
        }
        pub fn appIdentity(self: Self) ?Identity {
            return self.state.notifications.identity;
        }
        pub fn showSystemNotification(self: Self, item: t.SystemNotification) void {
            self.state.notifications.show(self.state.allocator, item) catch |err| self.recordError(err);
        }
        pub fn dismissSystemNotification(self: Self, tag: String) scheduler.Task(void) {
            self.state.notifications.dismiss(self.state.allocator, tag) catch |err| self.recordError(err);
            return .ready({});
        }
        pub fn onSystemNotificationResponse(self: Self, cb: p.NotificationCallback) void {
            self.state.notifications.response.replace(cb);
        }
        pub fn shownSystemNotifications(self: Self) []const t.SystemNotification {
            return self.state.notifications.shown.items;
        }
        pub fn deliveredSystemNotifications(self: Self) []const t.SystemNotification {
            return self.state.notifications.delivered.items;
        }
        pub fn dismissedSystemNotifications(self: Self) []const SharedString {
            return self.state.notifications.dismissed.items;
        }
        pub fn simulateSystemNotificationResponse(self: Self, reply: t.SystemNotificationResponse) void {
            _ = self.state.notifications.response.invoke(.{reply});
        }
    };
}

test {
    _ = @import("test_platform/tests.zig");
}
