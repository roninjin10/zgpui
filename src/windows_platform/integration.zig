//! Wiring for the Zig rewrite under Apache-2.0 of crates/gpui_platform_windows/src/
//! gpui_platform_windows.rs and platform.rs. Native modules are parameters so the
//! platform crate can be compiled independently of the parallel window ports.
const std = @import("std");
const p = @import("../platform.zig");
const t = p.types;
const Allocator = std.mem.Allocator;
const backend = @import("platform.zig");
const w = @import("abi.zig");
const clip = @import("../clipboard.zig");
const keys = @import("../keystroke.zig");
const Action = @import("../action.zig").Action;
const exec = @import("../executor.zig");
const s = @import("../scheduler.zig");
const graphics = @import("graphics.zig");
const Platform = backend.WindowsPlatform;

/// Build a DirectWrite owner without creating a platform window. Call platform()
/// on the returned owner for a borrowed adapter and deinit() after the last use.
pub fn textSystem(comptime Text: type, a: Allocator, io: std.Io) !Text.Backend {
    return Text.Backend.init(a, io);
}

/// W, Services, Text and Gpu are the windows_window, windows_services,
/// windows_text and d3d11 modules respectively. Pass void for Gpu in a
/// headless-only build with no D3D11 dependency. InputMethods is copied at
/// creation. It dispatches operations through the application's p.AnyInputHandler.
pub fn Native(comptime W: type, comptime Services: type, comptime Text: type, comptime Gpu: type) type {
    return struct {
        const Self = @This();
        const Attachment = graphics.Attachment(W, Text, Gpu);
        pub const D3D11HeadlessRenderer = if (Gpu != void) Gpu.D3D11HeadlessRenderer else void;
        pub const WindowsWindow = p.PlatformWindow;
        pub const WindowsWindowInner = W.Window;
        host: *Platform,
        input: ?W.InputMethods,
        direct_write: Text.Backend,
        layout: ?W.WindowsKeyboardLayout = null,
        clipboard: Services.Clipboard,
        notifications: Services.SystemNotificationState,
        jump_list: Services.JumpList,
        owners: std.AutoHashMapUnmanaged(usize, *Services.DialogOwner) = .empty,
        active: ?*Attachment = null,
        retired: ?*Attachment = null,
        opening: usize = 0,

        pub fn init(a: Allocator, io: std.Io, headless: bool, input: ?W.InputMethods) !*Platform {
            return Platform.init(a, io, headless, factory(if (input) |*methods| methods else null));
        }

        /// The factory borrows the supplied input table through platform creation.
        pub fn factory(input: ?*const W.InputMethods) backend.Factory {
            return .{
                .context = if (input) |methods| @ptrCast(@constCast(methods)) else null,
                .has_d3d11 = Gpu != void,
                .create = create,
            };
        }

        fn create(raw: ?*anyopaque, host: *Platform) !backend.Bridge {
            const a = host.allocator;
            const input: ?*W.InputMethods = @ptrCast(@alignCast(raw));
            const bg = host.foreground.executor().backgroundExecutor();
            defer bg.deinit();
            var text = try Text.Backend.init(a, host.io);
            errdefer text.deinit();
            var notifications = try Services.SystemNotificationState.init(a, bg);
            errdefer notifications.deinit();
            return backend.Bridge.initOwned(a, Self{
                .host = host,
                .input = if (input) |methods| methods.* else null,
                .direct_write = text,
                .clipboard = .init(a, host.hwnd),
                .notifications = notifications,
                .jump_list = .init(a),
            });
        }

        pub fn deinit(self: *Self) void {
            std.debug.assert(self.active == null);
            Attachment.reap(&self.retired, true);
            var owners = self.owners.valueIterator();
            while (owners.next()) |owner| owner.*.deinit();
            self.owners.deinit(self.host.allocator);
            self.jump_list.deinit();
            self.notifications.deinit();
            self.clipboard.deinit();
            if (self.layout) |*layout| layout.deinit();
            self.direct_write.deinit();
            self.* = undefined;
        }
        fn fg(self: *Self) exec.ForegroundExecutor {
            return self.host.foreground.executor();
        }
        pub fn textSystem(self: *Self) p.PlatformTextSystem {
            return self.direct_write.platform();
        }
        pub fn keyboardLayout(self: *Self) keys.PlatformKeyboardLayout {
            if (self.layout == null)
                self.layout = W.WindowsKeyboardLayout.init(self.host.allocator) catch W.WindowsKeyboardLayout.unknown();
            return self.layout.?.platform();
        }
        pub fn keyboardChanged(self: *Self) void {
            if (self.layout) |*layout| layout.deinit();
            self.layout = null;
        }
        pub fn attachGraphics(self: *Self, disable_composition: bool) !void {
            std.debug.assert(self.active == null);
            self.active = try Attachment.init(self.host.allocator, self.host.io, self.host.hwnd, self.host.validation_number, disable_composition);
        }
        pub fn hasWindows(self: *Self) bool {
            return self.opening != 0 or self.registry().windows.items.len != 0;
        }
        pub fn detachGraphics(self: *Self) void {
            std.debug.assert(!self.hasWindows());
            const old = self.active.?;
            self.active = null;
            old.retire(&self.retired);
        }
        pub fn reapWorkers(self: *Self) void {
            Attachment.reap(&self.retired, false);
        }
        pub fn usesDirectComposition(self: *Self) bool {
            return Gpu != void and self.active.?.session.usesDirectComposition();
        }
        pub fn vsyncRunning(self: *Self) bool {
            return !self.registry().worker.isStopped();
        }
        pub fn refreshDisplays(self: *Self) void {
            self.registry().refreshDisplays();
        }
        pub fn wakeVsync(self: *Self) void {
            self.registry().worker.wake();
        }
        pub fn installRecovery(self: *Self, raw: *anyopaque) bool {
            return Gpu != void and self.active.?.install(raw);
        }
        const Broadcast = struct {
            message: u32,
            token: usize,
            lp: isize,
            fn send(self: Broadcast, window: *W.Window) void {
                _ = w.SendMessageW(@intFromPtr(window.hwnd), self.message, self.token, self.lp);
            }
        };
        pub fn broadcastRecovery(self: *Self, message: u32, lp: isize) void {
            const broadcast: Broadcast = .{ .message = message, .token = self.host.validation_number, .lp = lp };
            const attachment = self.active.?.retain();
            defer attachment.release();
            attachment.registry.forEachLiveWindow(broadcast, Broadcast.send) catch |err| report(null, err);
        }
        fn registry(self: *Self) *W.WindowRegistry {
            return &self.active.?.registry;
        }
        fn from(raw: ?*anyopaque) *Self {
            return @ptrCast(@alignCast(raw.?));
        }
        fn cursor(raw: ?*anyopaque) usize {
            return from(raw).host.cursorHandle();
        }
        fn restore(raw: ?*anyopaque) bool {
            return from(raw).host.restoreCursorVisibility();
        }
        fn drain(raw: ?*anyopaque) void {
            from(raw).host.drainDuringResize();
        }
        fn report(_: ?*anyopaque, err: anyerror) void {
            std.log.warn("Windows integration failed ({s})", .{@errorName(err)});
        }
        pub fn openWindow(self: *Self, id: t.WindowId, params: t.WindowParams) !p.PlatformWindow {
            if (Gpu == void) return error.WindowingRequiresD3D11;
            self.opening += 1;
            defer self.opening -= 1;
            return W.openWindow(self.host.allocator, id, params, .{
                .registry = self.registry(),
                .graphics = self.active.?.graphics(),
                .platform = self.host.platform(),
                .platform_hwnd = self.host.hwnd,
                .icon = self.host.icon,
                .context = self,
                .input = self.input,
                .cursor_handle = cursor,
                .restore_cursor_visibility = restore,
                .drain_during_resize = drain,
                .prompt = prompt,
                .close_owner = closeOwner,
                .owner_destroyed = ownerDestroyed,
                .report_error = report,
            });
        }
        pub fn windowId(self: *Self, hwnd: usize) ?t.WindowId {
            return (self.registry().get(hwnd) orelse return null).id;
        }
        pub fn windowIds(self: *Self, a: Allocator, stack: bool) ![]t.WindowId {
            const reg = self.registry();
            const list = if (stack) try reg.windowStack() else reg.windows.items;
            defer if (stack) reg.allocator.free(list);
            const ids = try a.alloc(t.WindowId, list.len);
            for (list, ids) |win, *id| id.* = win.id;
            return ids;
        }
        pub fn activate(self: *Self, hwnd: usize) void {
            const reg = self.registry();
            if (reg.activationTarget(reg.get(hwnd))) |target| target.activateApplication();
        }
        fn setAppearance(appearance: t.WindowAppearance, window: *W.Window) void {
            window.applyAppearance(appearance);
        }
        pub fn applyAppearance(self: *Self, appearance: t.WindowAppearance) void {
            const attachment = self.active.?.retain();
            defer attachment.release();
            attachment.registry.forEachLiveWindow(appearance, setAppearance) catch |err| report(null, err);
        }
        pub fn applyCursor(self: *Self, hwnd: usize, captured: bool, handle: usize) void {
            const window = self.registry().get(hwnd) orelse return;
            if (captured or window.isHovered()) _ = window.applyCursor(handle);
        }
        pub fn translateAccelerator(self: *Self, hwnd: usize, message: u32, wp: usize, lp: isize) bool {
            return self.registry().translateAccelerator(hwnd, message, wp, lp);
        }

        // Acquire a stable per-window dialog owner lazily. Requests queued for
        // different HWNDs must be able to run independently.
        fn ownerFor(self: *Self, hwnd: ?usize) !?*Services.DialogOwner {
            const key = hwnd orelse return null;
            if (self.owners.get(key)) |owner| return owner;
            if (self.active == null or self.registry().get(key) == null) return error.WindowClosed;
            const owner = try Services.DialogOwner.init(self.host.allocator, self.host.io, key);
            errdefer owner.deinit();
            try self.owners.put(self.host.allocator, key, owner);
            return owner;
        }
        fn prompt(raw: ?*anyopaque, hwnd: usize, level: t.PromptLevel, message: []const u8, detail: ?[]const u8, answers: []const t.PromptButton) ?p.PromptTask {
            const self = from(raw);
            const owner = (self.ownerFor(hwnd) catch return null) orelse return null;
            return owner.prompt(self.fg(), level, message, detail, answers);
        }
        pub fn promptForPaths(self: *Self, hwnd: ?usize, options: t.PathPromptOptions) p.PathsTask {
            const owner = self.ownerFor(hwnd) catch |err| return .ready(.{ .failure = err });
            return Services.promptForPaths(owner, self.fg(), options);
        }
        pub fn promptForNewPath(self: *Self, hwnd: ?usize, dir: []const u8, name: ?[]const u8) p.NewPathTask {
            const owner = self.ownerFor(hwnd) catch |err| return .ready(.{ .failure = err });
            return Services.promptForNewPath(owner, self.fg(), dir, name);
        }
        const Destroy = struct {
            pub const Output = void;
            window: *W.Window,
            // A window can leave the registry before its last dialog returns.
            // Its HWND still uses that registry after the app switches modes.
            attachment: *Attachment,
            idle: ?Services.DialogOwner.Idle,
            pub fn poll(self: *Destroy, wake: s.Waker) s.Poll(void) {
                if (self.idle) |*idle| switch (idle.poll(wake)) {
                    .pending => return .pending,
                    .failed => |err| return .{ .failed = err },
                    .cancelled => return .cancelled,
                    .ready => {},
                };
                self.window.finishDestroy();
                return .{ .ready = {} };
            }
            pub fn deinit(self: *Destroy) void {
                // Submission can fail both before and after creating a task.
                // A rejected task must still finish native destruction on the UI thread.
                if (!self.window.destroyed) {
                    if (self.idle) |*idle| while (!self.window.destroyed and !idle.owner.isIdle()) {
                        var message: w.Message = undefined;
                        _ = w.PeekMessageW(&message, 0, 0, 0, 0);
                        w.Sleep(1);
                    };
                    self.window.finishDestroy();
                }
                if (self.idle) |*idle| idle.deinit();
                self.window.release();
                self.attachment.release();
            }
        };
        fn closeOwner(raw: ?*anyopaque, window: *W.Window) bool {
            const self = from(raw);
            const owner = self.owners.get(@intFromPtr(window.hwnd));
            if (owner) |dialog| dialog.close();
            window.retain();
            var future: Destroy = .{ .window = window, .attachment = self.active.?.retain(), .idle = if (owner) |dialog| dialog.whenIdle() else null };
            const task = self.fg().spawn(future) catch {
                future.deinit();
                return true;
            };
            self.host.trackWindowDestruction(task);
            return true;
        }
        fn ownerDestroyed(raw: ?*anyopaque, hwnd: usize) void {
            const self = from(raw);
            if (self.owners.fetchRemove(hwnd)) |entry| {
                entry.value.close();
                entry.value.deinit();
            }
        }

        pub fn readClipboard(self: *Self, kind: clip.ClipboardKind) ?clip.ClipboardItem {
            return self.clipboard.readClipboard(kind);
        }
        pub fn writeClipboard(self: *Self, kind: clip.ClipboardKind, item: clip.ClipboardItem) void {
            self.clipboard.writeClipboard(kind, item);
        }
        pub fn setClipboardImagePreferences(self: *Self, prefs: clip.ClipboardImagePreferences) void {
            self.clipboard.setClipboardImagePreferences(prefs);
        }
        pub fn showNotification(self: *Self, packaged: bool, identity: ?backend.Identity, notification: t.SystemNotification) void {
            self.notifications.show(packaged, if (identity) |app| .{ .identifier = app.identifier, .name = app.name } else null, notification);
        }
        pub fn dismissNotification(self: *Self, tag: []const u8) exec.Task(void) {
            return self.notifications.dismiss(self.fg(), tag);
        }
        pub fn onNotificationResponse(self: *Self, callback: p.NotificationCallback) void {
            self.notifications.onResponse(self.fg(), callback);
        }
        pub fn dockAction(self: *Self, _: Allocator, index: usize) ?Action {
            return self.jump_list.action(index) catch null;
        }
        pub fn updateJumpList(self: *Self, menus: []const t.MenuItem, entries: ?p.JumpList) p.JumpListTask {
            const bg = self.fg().backgroundExecutor();
            defer bg.deinit();
            return self.jump_list.update(bg, menus, entries);
        }
    };
}
