//! Zig rewrite under Apache-2.0 of crates/gpui_platform_windows/src/window/registry.rs
//! at zed-industries/gpui 8033604e. HWND queries run under the scan lock. Only
//! the native UI thread may dereference windows outside requestFrames.
const std = @import("std");
const w = @import("win32.zig");
const root = @import("../windows_window.zig");
const t = @import("../platform_types.zig");
const Allocator = std.mem.Allocator;
const Window = root.Window;
const Display = @import("vsync.zig").Display;
const refreshIntervalForMonitor = @import("../windows_platform/display.zig").refreshIntervalForMonitor;
const pages = std.heap.page_allocator;

const Modes = struct {
    items: std.ArrayList(Display) = .empty,
    fn collect(handle: w.Handle, _: ?w.Handle, _: *w.Rect, lp: isize) callconv(w.cc) i32 {
        w.ptr(Modes, lp).items.append(pages, .{ .handle = handle, .period = refreshIntervalForMonitor(@intFromPtr(handle)) }) catch return 0;
        return 1;
    }
};

const DisplayWorker = struct {
    display: Display,
    next: ?*DisplayWorker,
    thread: std.Thread,
    retired: std.atomic.Value(bool) = .init(false),

    fn run(self: *DisplayWorker, registry: *WindowRegistry, graphics: root.Graphics) void {
        var driver: Driver = .{ .registry = registry, .graphics = graphics, .clock = self, .provider = .forDisplay(registry.io, self.display) };
        defer driver.provider.deinit();
        while (!self.retired.load(.acquire) and !registry.worker.isStopped()) {
            registry.worker.run(&driver) catch {
                std.Io.sleep(registry.io, .fromMilliseconds(100), .awake) catch {};
                continue;
            };
            break;
        }
    }
};

const Driver = struct {
    registry: *WindowRegistry,
    graphics: root.Graphics,
    clock: ?*DisplayWorker = null,
    provider: root.VSyncProvider,

    pub fn waitForVsync(d: *Driver) t.FrameRequestSource {
        return d.provider.waitForVsync();
    }
    pub fn checkDevice(d: *Driver) !void {
        const registry = d.registry;
        if (d.graphics.check_device) |check| {
            // Recovery sends a synchronous message to the UI. Never hold the scan lock here.
            registry.device_lock.lockUncancelable(registry.io);
            defer registry.device_lock.unlock(registry.io);
            if (registry.worker.isStopped() or (d.clock != null and d.clock.?.retired.load(.acquire))) return;
            try check(d.graphics.context);
        }
        if (d.clock == null and registry.refresh_needed.swap(false, .acq_rel)) {
            registry.rebuildClocks(d.graphics);
            d.provider = .init(registry.io);
        }
    }
    pub fn requestFrames(d: *Driver, at: ?std.Io.Timestamp, source: t.FrameRequestSource) ?bool {
        return d.registry.scan(d.clock, at, source);
    }
};

pub const WindowRegistry = struct {
    allocator: Allocator,
    io: std.Io,
    validation_number: usize,
    sequence: usize = 0,
    windows: std.ArrayList(*Window) = .empty,
    lock: std.Io.Mutex = .init,
    worker: root.VsyncWorker,
    device_lock: std.Io.Mutex = .init,
    refresh_needed: std.atomic.Value(bool) = .init(true),
    clocks: ?*DisplayWorker = null,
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
        return self.scan(null, at, source) orelse false;
    }
    fn clockFor(self: *WindowRegistry, handle: ?w.Handle) ?*DisplayWorker {
        var next = self.clocks;
        while (next) |clock| : (next = clock.next) {
            if (clock.display.handle == handle) return clock;
        }
        return null;
    }
    fn scan(self: *WindowRegistry, clock: ?*DisplayWorker, at: ?std.Io.Timestamp, source: t.FrameRequestSource) ?bool {
        return self.scanWith(clock, at, source, Native{ .token = self.validation_number });
    }
    const Native = struct {
        token: usize,
        fn monitor(_: Native, hwnd: w.Handle) ?w.Handle {
            return w.MonitorFromWindow(hwnd, 2);
        }
        fn dispatch(n: Native, win: *Window, at: ?std.Io.Timestamp, source: t.FrameRequestSource) bool {
            const shown = w.shown(win.hwnd);
            const notify: Notify = .{ .hwnd = win.hwnd, .token = n.token };
            return win.frames.scan(shown, shown and w.cloaked(win.hwnd), at, source, notify);
        }
    };
    fn scanWith(self: *WindowRegistry, clock: ?*DisplayWorker, at: ?std.Io.Timestamp, source: t.FrameRequestSource, backend: anytype) ?bool {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        if (self.worker.isStopped() or (clock != null and clock.?.retired.load(.acquire))) return null;
        var active = false;
        for (self.windows.items) |win| {
            if (self.clocks != null and self.clockFor(backend.monitor(win.hwnd)) != clock) continue;
            if (backend.dispatch(win, if (self.profile_frames) at else null, source)) active = true;
        }
        return active;
    }
    pub fn refreshDisplays(self: *WindowRegistry) void {
        self.refresh_needed.store(true, .release);
        self.worker.wake();
    }

    // Only the compositor mutates the list. Detach under the scan lock,
    // then let retired workers finish any pending scan before joining.
    fn stopClocks(self: *WindowRegistry) void {
        self.lock.lockUncancelable(self.io);
        var next = self.clocks;
        self.clocks = null;
        var cursor = next;
        while (cursor) |clock| : (cursor = clock.next) clock.retired.store(true, .release);
        self.lock.unlock(self.io);
        if (next != null) self.worker.wake();
        while (next) |clock| {
            next = clock.next;
            clock.thread.join();
            pages.destroy(clock);
        }
    }
    fn rebuildClocks(self: *WindowRegistry, graphics: root.Graphics) void {
        self.stopClocks();
        var modes: Modes = .{};
        defer modes.items.deinit(pages);
        if (w.EnumDisplayMonitors(null, null, Modes.collect, w.address(&modes)) == 0) return;
        self.startClocks(modes.items.items, graphics, DisplayWorker.run);
    }
    fn startClocks(self: *WindowRegistry, displays: []const Display, context: anytype, comptime run: anytype) void {
        const best = Display.fastest(displays) orelse return;
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        for (displays) |display| {
            if (self.worker.isStopped()) break;
            if (!display.needsClock(best)) continue;
            const clock = pages.create(DisplayWorker) catch continue;
            clock.* = .{ .display = display, .next = self.clocks, .thread = undefined };
            clock.thread = std.Thread.spawn(.{}, run, .{ clock, self, context }) catch {
                pages.destroy(clock);
                continue;
            };
            self.clocks = clock;
        }
    }
    pub fn runVsync(self: *WindowRegistry, graphics: root.Graphics) !void {
        self.refresh_needed.store(true, .release);
        defer self.stopClocks();
        var driver: Driver = .{ .registry = self, .graphics = graphics, .provider = .init(self.io) };
        try self.worker.run(&driver);
    }
};

test "Windows pending frames follow the window across clocks without being drained by another tick" {
    const Probe = struct {
        handle: ?w.Handle,
        queries: usize = 0,
        paints: usize = 0,
        fn monitor(self: *@This(), _: w.Handle) ?w.Handle {
            self.queries += 1;
            return self.handle;
        }
        fn dispatch(self: *@This(), win: *Window, at: ?std.Io.Timestamp, source: t.FrameRequestSource) bool {
            return win.frames.scan(true, false, at, source, self);
        }
        pub fn changed(_: *@This()) void {}
        pub fn invalidate(self: *@This()) bool {
            self.paints += 1;
            return true;
        }
    };
    var registry = WindowRegistry.init(std.testing.allocator, std.testing.io, 1);
    defer registry.deinit();
    var win: Window = undefined;
    win.hwnd = @ptrFromInt(1);
    win.frames = .{};
    try registry.windows.append(registry.allocator, &win);
    defer registry.windows.clearRetainingCapacity();
    var slow: DisplayWorker = .{ .display = .{ .handle = @ptrFromInt(2), .period = .fromMilliseconds(16) }, .next = null, .thread = undefined };
    var probe: Probe = .{ .handle = slow.display.handle };
    const expect = std.testing.expect;
    try expect(registry.scanWith(null, null, .local_schedule, &probe).?);
    try expect(probe.queries == 0);
    registry.clocks = &slow;
    try expect(win.frames.request());
    try expect(!registry.scanWith(null, null, .native_callback, &probe).?);
    try expect(registry.scanWith(&slow, null, .native_callback, &probe).?);
    try expect(win.frames.request());
    probe.handle = @ptrFromInt(3);
    try expect(!registry.scanWith(&slow, null, .native_callback, &probe).?);
    try expect(registry.scanWith(null, null, .native_callback, &probe).?);
    try expect(probe.paints == 3);
    slow.retired.store(true, .release);
    registry.clocks = null;
    try expect(registry.scanWith(&slow, null, .native_callback, &probe) == null);
}

test "Windows display clocks wake together and retire before topology replacement" {
    const Probe = struct {
        ready: std.Io.Event = .unset,
        awake: std.Io.Event = .unset,
        retired: bool = false,

        fn run(clock: *DisplayWorker, registry: *WindowRegistry, probes: *[2]@This()) void {
            const self = &probes[@intFromPtr(clock.display.handle) - 2];
            const generation = registry.worker.snapshot();
            self.ready.set(registry.io);
            if (!registry.worker.waitWhileIdle(generation, .fromSeconds(5))) return;
            const after = registry.worker.snapshot();
            self.awake.set(registry.io);
            if (!clock.retired.load(.acquire)) {
                if (!registry.worker.waitWhileIdle(after, .fromSeconds(5))) return;
            }
            self.retired = clock.retired.load(.acquire);
        }
    };
    const modes = [_]Display{
        .{ .handle = @ptrFromInt(1), .period = .fromMilliseconds(7) },
        .{ .handle = @ptrFromInt(2), .period = .fromMilliseconds(12) },
        .{ .handle = @ptrFromInt(3), .period = .fromMilliseconds(16) },
    };
    var probes: [2]Probe = .{ .{}, .{} };
    var registry = WindowRegistry.init(std.testing.allocator, std.testing.io, 1);
    defer registry.deinit();
    defer registry.stopClocks();
    registry.refresh_needed.store(false, .release);
    registry.startClocks(&modes, &probes, Probe.run);
    const timeout: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } };
    for (&probes) |*probe| try probe.ready.waitTimeout(registry.io, timeout);
    registry.refreshDisplays();
    for (&probes) |*probe| try probe.awake.waitTimeout(registry.io, timeout);
    try std.testing.expect(registry.refresh_needed.load(.acquire));
    registry.stopClocks();
    for (probes) |probe| try std.testing.expect(probe.retired);
    try std.testing.expect(!registry.worker.isStopped());
    registry.startClocks(modes[0..1], &probes, Probe.run);
    try std.testing.expect(registry.clocks == null);
    registry.worker.stop();
    registry.startClocks(&modes, &probes, Probe.run);
    try std.testing.expect(registry.clocks == null);
}
