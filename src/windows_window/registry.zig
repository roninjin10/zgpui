//! Zig rewrite under Apache-2.0 of crates/gpui_platform_windows/src/window/registry.rs
//! at zed-industries/gpui 8033604e. HWND queries run under the scan lock. Only
//! the native UI thread may dereference windows outside requestFrames.
const std = @import("std");
const w = @import("win32.zig");
const root = @import("../windows_window.zig");
const t = @import("../platform_types.zig");
const Allocator = std.mem.Allocator;
const Window = root.Window;
pub const WindowRegistry = struct {
    allocator: Allocator,
    io: std.Io,
    validation_number: usize,
    sequence: usize = 0,
    windows: std.ArrayList(*Window) = .empty,
    lock: std.Io.Mutex = .init,
    worker: root.VsyncWorker,
    drawing: bool = false,
    profile_frames: bool = false,
    live_hwnds: usize = 0,
    pub fn init(a: Allocator, io: std.Io, validation_number: usize) WindowRegistry {
        return .{ .allocator = a, .io = io, .validation_number = validation_number, .worker = .init(io) };
    }
    /// Called during creation on the UI thread. Reject stale posted commands
    /// even when Windows has recycled the destination handle.
    pub fn nextMessageToken(self: *WindowRegistry) usize {
        while (true) {
            self.sequence +%= 1;
            const token = self.sequence ^ self.validation_number;
            if (token != 0 and token != self.validation_number) return token;
        }
    }
    /// After stopping and joining the worker and closing all native windows.
    pub fn deinit(self: *WindowRegistry) void {
        std.debug.assert(self.windows.items.len == 0 and self.live_hwnds == 0);
        self.windows.deinit(self.allocator);
        self.* = undefined;
    }
    pub fn register(self: *WindowRegistry, window: *Window) !void {
        if (window.destroyed) return error.DestroyedDuringCreation;
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        if (self.get(@intFromPtr(window.hwnd)) != null) return error.AlreadyRegistered;
        try self.windows.append(self.allocator, window);
        window.registered = true;
    }
    pub fn remove(self: *WindowRegistry, window: *Window) void {
        if (!window.registered) return;
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        for (self.windows.items, 0..) |other, i| if (other == window) {
            _ = self.windows.orderedRemove(i);
            window.registered = false;
            return;
        };
        unreachable;
    }
    /// A UI-thread borrow, invalid after a native or GPUI callback.
    pub fn get(self: *const WindowRegistry, hwnd: usize) ?*Window {
        for (self.windows.items) |window| if (@intFromPtr(window.hwnd) == hwnd) return window;
        return null;
    }
    pub fn translateAccelerator(self: *WindowRegistry, hwnd: usize, msg: u32, wp: usize, lp: isize) bool {
        if (msg != 0x100 and msg != 0x104) return false;
        const window = self.get(hwnd) orelse return false;
        return window.handleKeydownMsg(wp, lp) == 0;
    }
    /// Snapshot strong references before invoking callbacks. Reuse of an HWND
    /// cannot cause the replacement window to receive a stale visit.
    pub fn forEachLiveWindow(self: *WindowRegistry, ctx: anytype, comptime visit: anytype) !void {
        const snapshot = try self.allocator.dupe(*Window, self.windows.items);
        defer self.allocator.free(snapshot);
        for (snapshot) |win| win.retain();
        defer for (snapshot) |win| win.release();
        for (snapshot) |win| if (!win.destroyed) visit(ctx, win);
    }
    const Stack = struct {
        registry: *WindowRegistry,
        items: std.ArrayList(*Window) = .empty,
        failed: bool = false,
        fn collect(hwnd: w.Handle, lp: isize) callconv(w.cc) i32 {
            const self = w.ptr(Stack, lp);
            const win = self.registry.get(@intFromPtr(hwnd)) orelse return 1;
            if (!win.destroyed and w.IsWindowVisible(hwnd) != 0) self.items.append(self.registry.allocator, win) catch {
                self.failed = true;
                return 0;
            };
            return 1;
        }
    };
    /// Caller frees the slice with registry.allocator. Elements remain borrowed.
    pub fn windowStack(self: *WindowRegistry) ![]*Window {
        var stack: Stack = .{ .registry = self };
        errdefer stack.items.deinit(self.allocator);
        const ok = w.EnumThreadWindows(w.GetCurrentThreadId(), Stack.collect, w.address(&stack));
        if (stack.failed) return error.OutOfMemory;
        if (ok == 0) return error.EnumerationFailed;
        return stack.items.toOwnedSlice(self.allocator);
    }
    pub fn activationTarget(self: *WindowRegistry, active: ?*Window) ?*Window {
        if (active) |win| if (win.canActivate()) return win;
        const stack = self.windowStack() catch return null;
        defer self.allocator.free(stack);
        var front: ?*Window = null;
        var popup: ?*Window = null;
        for (stack) |win| {
            if (!win.canActivate()) continue;
            if (active) |old| {
                var owner = win.modal_owner;
                var depth = stack.len;
                while (owner) |hwnd| {
                    if (depth == 0) break;
                    depth -= 1;
                    if (hwnd == old.hwnd) return win;
                    owner = (self.get(@intFromPtr(hwnd)) orelse break).modal_owner;
                }
            }
            if (win.popup) {
                if (popup == null) popup = win;
            } else if (active == null) return win else if (front == null) {
                front = win;
            }
        }
        return front orelse popup;
    }
    const Notify = struct {
        hwnd: w.Handle,
        token: usize,
        pub fn changed(self: Notify) void {
            _ = w.PostMessageW(self.hwnd, 0x407, self.token, 0);
        }
        pub fn invalidate(self: Notify) bool {
            return w.RedrawWindow(self.hwnd, null, null, 1) != 0;
        }
    };
    pub fn requestFrames(self: *WindowRegistry, at: ?std.Io.Timestamp, source: t.FrameRequestSource) bool {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        if (self.worker.isStopped()) return false;
        var active = false;
        for (self.windows.items) |win| {
            const shown = w.shown(win.hwnd);
            const notify: Notify = .{ .hwnd = win.hwnd, .token = self.validation_number };
            if (win.frames.scan(shown, shown and w.cloaked(win.hwnd), if (self.profile_frames) at else null, source, notify)) active = true;
        }
        return active;
    }
    /// Entry point for the platform's compositor thread. Stop with worker.stop().
    pub fn runVsync(self: *WindowRegistry, graphics: root.Graphics) !void {
        var driver = struct {
            registry: *WindowRegistry,
            graphics: root.Graphics,
            provider: root.VSyncProvider,
            pub fn waitForVsync(d: *@This()) t.FrameRequestSource {
                return d.provider.waitForVsync();
            }
            pub fn checkDevice(d: *@This()) !void {
                if (d.graphics.check_device) |check| try check(d.graphics.context);
            }
            pub fn requestFrames(d: *@This(), at: ?std.Io.Timestamp, source: t.FrameRequestSource) ?bool {
                return d.registry.requestFrames(at, source);
            }
        }{ .registry = self, .graphics = graphics, .provider = .init(self.io) };
        try self.worker.run(&driver);
    }
};
