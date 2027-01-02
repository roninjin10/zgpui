//! Isolated regression tests for the Apache-2.0 Zig rewrite of
//! crates/gpui_platform_linux/src/linux/platform.rs and display_connection.rs.
const std = @import("std");
const l = @import("../linux_platform.zig");
const p = @import("../platform.zig");
const t = p.types;
const s = @import("../scheduler.zig");
const clip = @import("../clipboard.zig");
const k = @import("../keystroke.zig");
const test_alloc = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const strings = std.testing.expectEqualStrings;

const Recorder = struct {
    backend: ?*l.LinuxPlatform = null,
    attaches: usize = 0,
    drops: usize = 0,
    waits: usize = 0,
    invalidated: usize = 0,
    async_kind: ?clip.ClipboardKind = null,
    after: usize = 0,
    settings: usize = 0,
    prepared: bool = false,
    drained: usize = 0,
    fail: bool = false,
    fn attach(ptr: ?*anyopaque, args: l.Attach) !l.Client {
        const r: *Recorder = @ptrCast(@alignCast(ptr.?));
        r.attaches += 1;
        if (r.fail) return error.ConnectFailed;
        var windows = try p.HeadlessWindows.init(args.allocator, args.common.foreground_executor);
        errdefer windows.deinit();
        return .initOwned(args.allocator, Client{ .r = r, .windows = windows });
    }
    fn wait(ptr: ?*anyopaque) void {
        const r: *Recorder = @ptrCast(@alignCast(ptr.?));
        r.waits += 1;
    }
    fn options(self: *Recorder) l.Options {
        const factory: l.Factory = .{ .context = self, .attach = attach, .wait_for_clipboard_handovers = wait };
        return .{ .wayland = factory, .x11 = factory, .desktop_services = false, .environment = .{}, .dispatcher = .{ .workers = 2 } };
    }
    const Client = struct {
        r: *Recorder,
        windows: p.HeadlessWindows,
        item: ?clip.ClipboardItem = null,
        hidden: bool = false,
        pub fn deinit(self: *Client) void {
            std.debug.assert(!self.r.prepared);
            if (self.r.backend) |backend| std.debug.assert(backend.connection == null);
            self.r.drops += 1;
            if (self.item) |*item| item.deinit();
            self.windows.deinit();
        }
        pub fn hasWindows(self: *Client) bool {
            return !self.windows.isEmpty();
        }
        pub fn displays(_: *Client) []const p.PlatformDisplay {
            return &.{};
        }
        pub fn primaryDisplay(_: *Client) ?p.PlatformDisplay {
            return null;
        }
        pub fn keyboardLayout(_: *Client) k.PlatformKeyboardLayout {
            return l.keyboard.keyboardLayout("fixture");
        }
        pub fn openWindow(self: *Client, _: t.WindowId, params: t.WindowParams) !p.PlatformWindow {
            var base = params;
            base.window_bounds = .{ .windowed = params.window_bounds.getBounds() };
            return self.windows.open(base, .light);
        }
        pub fn activeWindow(_: *Client) ?t.WindowId {
            return null;
        }
        pub fn setCursorStyle(self: *Client, _: @import("../style.zig").CursorStyle) void {
            self.hidden = false;
        }
        pub fn hideCursorUntilMouseMoves(self: *Client) void {
            self.hidden = true;
        }
        pub fn isCursorVisible(self: *Client) bool {
            return !self.hidden;
        }
        pub fn writeClipboard(self: *Client, _: clip.ClipboardKind, item: clip.ClipboardItem) void {
            if (self.item) |*old| old.deinit();
            self.item = item;
        }
        pub fn readClipboard(self: *Client, _: clip.ClipboardKind, _: *const clip.ClipboardImagePreferences) ?clip.ClipboardItem {
            return if (self.item) |item| item.clone() else null;
        }
        pub fn readClipboardAsync(self: *Client, kind: clip.ClipboardKind, prefs: *const clip.ClipboardImagePreferences) p.ClipboardTask {
            self.r.async_kind = kind;
            return .ready(.{ .success = self.readClipboard(kind, prefs) });
        }
        pub fn invalidateClipboardReads(self: *Client) void {
            self.r.invalidated += 1;
        }
        pub fn prepare(self: *Client) !l.Poll {
            std.debug.assert(!self.r.prepared);
            self.r.prepared = true;
            return .{};
        }
        pub fn dispatch(self: *Client, _: i16) !void {
            std.debug.assert(self.r.prepared);
            self.r.prepared = false;
            self.r.drained += 1;
        }
        pub fn afterRunnable(self: *Client) void {
            std.debug.assert(!self.r.prepared);
            self.r.after += 1;
        }
        pub fn onSetting(self: *Client, _: l.portal.Event) void {
            self.r.settings += 1;
        }
    };
};

const windowed: l.Request = .{ .windowed = .{ .wayland_display = "test-wl", .x11_display = ":377" } };
fn finish(backend: *l.LinuxPlatform, task: *p.ResultTask) !void {
    for (0..4) |_| {
        if (task.isReady()) return task.poll(.noop).ready;
        try backend.dispatchOnce(.zero);
    }
    return error.MissingCompletion;
}
fn windowParams(platform: p.Platform, bounds: t.WindowBounds) t.WindowParams {
    const options = t.WindowOptions{ .window_bounds = bounds };
    return options.toParams(null, platform.displayContext());
}

test "linux deferred display transaction, opened-window race, retry, detach and retained owners" {
    var recorder = Recorder{};
    var backend = try l.LinuxPlatform.init(test_alloc, std.testing.io, .all(), recorder.options());
    recorder.backend = &backend;
    const platform = backend.platform();
    defer backend.deinit();
    try backend.connectInitially();
    var task = backend.requestMode(windowed);
    defer task.deinit();
    var duplicate = backend.requestMode(.headless);
    try std.testing.expectError(error.TransitionInProgress, duplicate.poll(.noop).ready);
    var headless = try platform.openWindow(@fromBackingInt(@intCast(1)), windowParams(platform, .{ .maximized = .{} }));
    try expect(headless.isMaximized());
    try std.testing.expectError(error.WindowOpenedDuringTransition, finish(&backend, &task));
    task = backend.requestMode(windowed);
    try std.testing.expectError(error.WindowsOpen, finish(&backend, &task));
    headless.deinit();
    recorder.fail = true;
    for (0..2) |_| {
        task = backend.requestMode(windowed);
        try std.testing.expectError(error.ConnectFailed, finish(&backend, &task));
        try strings("headless", platform.compositorName());
    }
    recorder.fail = false;
    var name = "target".*;
    task = backend.requestMode(.{ .windowed = .{ .wayland_display = &name } });
    @memset(&name, '?');
    try finish(&backend, &task);
    try strings("target", backend.connection.?.environment.wayland_display.?);
    try strings("Wayland", platform.compositorName());
    try strings("fixture", platform.keyboardLayout().id);
    platform.hideCursorUntilMouseMoves();
    try expect(!platform.isCursorVisible());
    platform.setCursorStyle(.arrow);
    try expect(platform.isCursorVisible());
    platform.setClipboardImagePreferences(.{});
    try equal(1, recorder.invalidated);
    platform.writeClipboard(.standard, try clip.ClipboardItem.from(test_alloc, "sample"));
    {
        const kind: clip.ClipboardKind = if (@hasField(clip.ClipboardKind, "primary")) .primary else .standard;
        var paste = platform.readClipboardAsync(kind);
        defer paste.deinit();
        var result = paste.poll(.noop).ready;
        defer result.deinit();
        try equal(kind, recorder.async_kind.?);
        try expect(result.success != null);
    }
    var read = platform.readClipboard(.standard).?;
    defer read.deinit();
    {
        const bytes = (try read.text(test_alloc)).?;
        defer test_alloc.free(bytes);
        try strings("sample", bytes);
    }
    task = backend.requestMode(windowed);
    try std.testing.expectError(error.AlreadyWindowed, finish(&backend, &task));
    var window = try platform.openWindow(@fromBackingInt(@intCast(2)), windowParams(platform, .{ .fullscreen = .{} }));
    try expect(window.isFullscreen());
    task = platform.requestWindowing(.headless);
    try std.testing.expectError(error.WindowsOpen, finish(&backend, &task));
    window.deinit();
    const generation = backend.common.generation;
    backend.common.post(.{ .setting = .{ .generation = generation, .value = .{ .text_scale_factor = 1.5 } } });
    task = platform.requestWindowing(.headless);
    try finish(&backend, &task);
    try equal(1.5, platform.textScaleFactor());
    try equal(1, recorder.drops);
    try expect(recorder.after != 0 and recorder.drained != 0);
    task = backend.requestMode(.{ .windowed = .{ .x11_display = ":2" } });
    task.deinit(); // No waiter. The transition still runs.
    try backend.dispatchOnce(.zero);
    try strings("X11", platform.compositorName());
    backend.common.post(.{ .setting = .{ .generation = generation, .value = .{ .window_appearance = .dark } } });
    backend.common.post(.{ .setting = .{ .generation = backend.common.generation, .value = .{ .text_scale_factor = 2 } } });
    try backend.dispatchOnce(.zero);
    try equal(.light, platform.windowAppearance());
    try equal(1.5, platform.textScaleFactor());
    try equal(1, recorder.settings);
    {
        const bytes = (try read.text(test_alloc)).?;
        defer test_alloc.free(bytes);
        try strings("sample", bytes);
    }
}

test "linux startup constraints, visual test selection and feature-disabled tasks" {
    var recorder = Recorder{};
    var opts = recorder.options();
    try std.testing.expectError(error.NoAllowedDisplay, l.visualTestPlatform(test_alloc, std.testing.io, opts));
    opts.environment = windowed.windowed;
    var platform = try l.visualTestPlatform(test_alloc, std.testing.io, opts);
    try strings("Wayland", platform.compositorName());
    var write = platform.writeCredentials("test", "test", "test");
    var read = platform.readCredentials("test");
    var delete = platform.deleteCredentials("test");
    try std.testing.expectError(error.KeyringUnsupported, write.poll(.noop).ready);
    try equal(error.KeyringUnsupported, read.poll(.noop).ready.failure);
    try std.testing.expectError(error.KeyringUnsupported, delete.poll(.noop).ready);
    var paths = platform.promptForPaths(.{ .directories = true, .multiple = true, .files = false });
    try expect(paths.poll(.noop).ready.success == null);
    var guard = platform.preventIdleSleep("test");
    try equal(error.WindowingBackendRequired, guard.poll(.noop).ready.failure);
    var copy = platform.clone();
    platform.deinit();
    try equal(0, recorder.drops);
    copy.deinit();
    try equal(1, recorder.drops);
    try equal(2, recorder.waits);
}

test "linux callbacks reenter, replace themselves and drain early notification responses" {
    const Handler = struct {
        platform: p.Platform,
        modes: usize = 0,
        notifications: usize = 0,
        released: usize = 0,
        fn first(self: *@This()) void {
            std.debug.assert(self.platform.powerMode() == .low_power);
            self.modes += 1;
            self.platform.onPowerModeChange(.init(self, second));
        }
        fn second(self: *@This()) void {
            std.debug.assert(self.platform.powerMode() == .balanced);
            self.modes += 1;
        }
        fn body(self: *@This(), n: t.SystemNotificationResponse) void {
            std.debug.assert(n.action_id == null);
            self.notifications += 1;
            self.platform.onSystemNotificationResponse(.init(self, action));
        }
        fn action(self: *@This(), n: t.SystemNotificationResponse) void {
            std.debug.assert(n.action_id.?.eql(.newStatic("open")));
            self.notifications += 1;
        }
        fn drop(ptr: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            self.released += 1;
        }
    };
    var recorder = Recorder{};
    var backend = try l.LinuxPlatform.init(test_alloc, std.testing.io, .all(), recorder.options());
    defer backend.deinit();
    const platform = backend.platform();
    var handler = Handler{ .platform = platform };
    var cb = p.VoidCallback.init(&handler, Handler.first);
    cb.release = Handler.drop;
    platform.onPowerModeChange(cb);
    for ([_]t.PowerMode{ .low_power, .low_power, .balanced }) |mode| backend.common.postPower(.{ .mode_changed = mode });
    backend.common.post(.{ .notification = .{ .tag = try .init(test_alloc, "retained notification tag") } });
    try backend.dispatchOnce(.zero);
    try equal(2, handler.modes);
    try equal(1, handler.released);
    try equal(0, handler.notifications);
    platform.onSystemNotificationResponse(.init(&handler, Handler.body));
    backend.common.post(.{ .notification = .{ .tag = .newStatic("tag"), .action_id = .newStatic("open") } });
    try backend.dispatchOnce(.zero);
    try equal(2, handler.notifications);
}

test "linux native timer wakes the sleeping main loop and quit runs exactly once" {
    const Job = struct {
        pub const Output = void;
        timer: s.Timer,
        platform: p.Platform,
        owner: std.Thread.Id,
        count: *usize,
        pub fn poll(self: *@This(), w: s.Waker) s.Poll(void) {
            if (self.timer.poll(w) == .pending) return .pending;
            std.debug.assert(std.Thread.getCurrentId() == self.owner);
            self.count.* += 1;
            self.platform.quit();
            return .{ .ready = {} };
        }
        pub fn deinit(self: *@This()) void {
            self.timer.deinit();
        }
        fn launch(count: *usize) void {
            count.* += 1;
        }
        fn quit(count: *usize) bool {
            count.* += 1;
            return false;
        }
    };
    var backend = try l.LinuxPlatform.init(test_alloc, std.testing.io, .{ .headless = true }, .{ .environment = .{}, .desktop_services = false, .dispatcher = .{ .workers = 2 } });
    defer backend.deinit();
    const platform = backend.platform();
    const fg = platform.foregroundExecutor();
    defer fg.deinit();
    const bg = platform.backgroundExecutor();
    defer bg.deinit();
    var count: usize = 0;
    platform.onQuit(.init(&count, Job.quit));
    var job = try fg.spawn(Job{ .timer = try bg.timer(.fromMilliseconds(5)), .platform = platform, .owner = std.Thread.getCurrentId(), .count = &count });
    defer job.deinit();
    platform.run(.init(&count, Job.launch));
    try equal(3, count);
    try std.testing.expectError(error.AlreadyRunning, backend.runChecked(.init(&count, Job.launch)));
    try equal(3, count);
}

test "linux pending transition survives shutdown without a receiver" {
    var recorder = Recorder{};
    var backend = try l.LinuxPlatform.init(test_alloc, std.testing.io, .all(), recorder.options());
    var task = backend.requestMode(windowed);
    task.deinit();
    const fg = backend.foregroundExecutor();
    backend.deinit();
    fg.deinit();
    try equal(0, recorder.attaches);
}

fn checkConstruction(inner: std.mem.Allocator) !void {
    // Worker receivers and the owner can release their queues concurrently.
    var locked: @import("../testing/locked_allocator.zig").LockedAllocator = .{ .inner = inner };
    const a = locked.allocator();
    var recorder = Recorder{};
    var opts = recorder.options();
    opts.environment = windowed.windowed;
    var platform = try l.visualTestPlatform(a, std.testing.io, opts);
    defer platform.deinit();
    try strings("Wayland", platform.compositorName());
}

test "linux platform and display attach unwind allocation failures" {
    try std.testing.checkAllAllocationFailures(test_alloc, checkConstruction, .{});
}

test "linux window input handler edit can replace itself reentrantly" {
    const Range = @import("../input.zig").UTF16Range;
    const Field = struct {
        window: p.PlatformWindow,
        dropped: *usize,
        pub fn deinit(self: *@This()) void {
            self.dropped.* += 1;
        }
        pub fn markedTextRange(_: *@This()) ?Range {
            return .init(0, 2);
        }
        pub fn unmarkText(_: *@This()) void {}
        pub fn replaceAndMarkTextInRange(_: *@This(), _: ?Range, _: []const u8, _: ?Range) !void {}
        pub fn commitTextOnPointerPress(_: *@This(), _: []const u8) !void {}
        pub fn replaceTextInRange(self: *@This(), range: ?Range, bytes: []const u8) !void {
            try equal(Range.init(0, 2), range.?);
            try strings("", bytes);
            self.window.setInputHandler(try .init(test_alloc, @as(u32, 42)));
        }
    };
    var recorder = Recorder{};
    var backend = try l.LinuxPlatform.init(test_alloc, std.testing.io, .all(), recorder.options());
    defer backend.deinit();
    const platform = backend.platform();
    var config = windowParams(platform, .default);
    defer config.deinit();
    var window = try platform.openWindow(@fromBackingInt(@intCast(1)), config);
    defer window.deinit();
    var dropped: usize = 0;
    window.setInputHandler(try .init(test_alloc, Field{ .window = window, .dropped = &dropped }));
    try @as(l.ImeInput, .delete_text).dispatchWindow(Field, window);
    try equal(1, dropped);
    var new = window.takeInputHandler().?;
    defer new.deinit();
    try equal(42, new.get(u32).?.*);
}

test "linux attachment callback replacement, pending rejection and retrieval after detach" {
    const Callbacks = struct {
        backend: *l.LinuxPlatform,
        calls: [4]u8 = @splat(0),
        i: usize = 0,
        fn record(self: *@This(), value: u8) void {
            self.calls[self.i] = value;
            self.i += 1;
        }
        fn layout(self: *@This()) void {
            self.record('L');
            self.backend.onKeyboardLayoutChange(.init(self, layout2));
            var task = self.backend.requestMode(.headless);
            defer task.deinit();
            if (task.poll(.noop).ready) |_| unreachable else |err| std.debug.assert(err == error.TransitionInProgress);
        }
        fn layout2(self: *@This()) void {
            self.record('l');
        }
        fn display(self: *@This()) void {
            self.record('D');
        }
    };
    var recorder = Recorder{};
    var backend = try l.LinuxPlatform.init(test_alloc, std.testing.io, .all(), recorder.options());
    defer backend.deinit();
    var callbacks = Callbacks{ .backend = &backend };
    backend.onKeyboardLayoutChange(.init(&callbacks, Callbacks.layout));
    backend.onDisplaysChanged(.init(&callbacks, Callbacks.display));
    defer backend.common.callbacks.keyboard_layout_change.deinit();
    defer backend.common.callbacks.displays_changed.deinit();
    try backend.setInitialMode(.headless);
    try backend.connectInitially();
    var task = backend.requestMode(windowed);
    defer task.deinit();
    try finish(&backend, &task);
    task = backend.requestMode(.headless);
    try finish(&backend, &task);
    try strings("LDlD", &callbacks.calls);
}

test "linux native dispatcher delivers worker submissions and synthetic power events on owner" {
    const ex = @import("../executor.zig");
    const Count = struct {
        owner: std.Thread.Id,
        n: usize = 0,
        fn inc(self: *@This()) void {
            std.debug.assert(std.Thread.getCurrentId() == self.owner);
            self.n += 1;
        }
    };
    const Main = struct {
        pub const Output = void;
        count: *Count,
        pub fn poll(self: *@This(), _: s.Waker) s.Poll(void) {
            self.count.inc();
            return .{ .ready = {} };
        }
    };
    const Worker = struct {
        pub const Output = void;
        send: ex.SendForegroundExecutor,
        common: *l.LinuxCommon,
        count: *Count,
        pub fn poll(self: *@This(), _: s.Waker) s.Poll(void) {
            std.debug.assert(std.Thread.getCurrentId() != self.count.owner);
            self.common.postPower(.sleep);
            var task = self.send.spawn(Main{ .count = self.count }) catch |err| return .{ .failed = err };
            task.detach();
            self.common.postPower(.wake);
            return .{ .ready = {} };
        }
        pub fn deinit(self: *@This()) void {
            self.send.deinit();
        }
    };
    var recorder = Recorder{};
    var count = Count{ .owner = std.Thread.getCurrentId() };
    var backend = try l.LinuxPlatform.init(test_alloc, std.testing.io, .all(), recorder.options());
    defer backend.deinit();
    const fg = backend.foregroundExecutor();
    defer fg.deinit();
    const bg = fg.backgroundExecutor();
    defer bg.deinit();
    backend.onSystemSleep(.init(&count, Count.inc));
    backend.onSystemWake(.init(&count, Count.inc));
    var work = try bg.spawn(Worker{ .send = fg.toSend(), .common = backend.common, .count = &count });
    defer work.deinit();
    for (0..8) |_| {
        if (count.n == 3) break;
        try backend.dispatchOnce(.fromMilliseconds(200));
    }
    try equal(3, count.n);
}

test "linux randomized transitions keep executor, session and attachment leases consistent" {
    var rng = std.Random.DefaultPrng.init(0x8033604e);
    var recorder = Recorder{};
    var backend = try l.LinuxPlatform.init(test_alloc, std.testing.io, .all(), recorder.options());
    defer backend.deinit();
    try backend.connectInitially();
    var expected: ?l.Backend = null;
    const executor = backend.foregroundExecutor();
    defer executor.deinit();
    for (0..200) |_| {
        const choice = rng.random().uintLessThan(u8, 4);
        const target: l.Request = switch (choice) {
            0 => .headless,
            1 => .{ .windowed = .{ .x11_display = ":2" } },
            2 => windowed,
            else => .{ .windowed = .{} },
        };
        recorder.fail = rng.random().uintLessThan(u8, 5) == 0;
        var task = backend.requestMode(target);
        defer task.deinit();
        const result = finish(&backend, &task);
        if (choice == 0) {
            if (expected == null) try std.testing.expectError(error.AlreadyHeadless, result) else try result;
            expected = null;
        } else if (expected != null) {
            try std.testing.expectError(error.AlreadyWindowed, result);
        } else if (choice == 3) {
            try std.testing.expectError(error.NoAllowedDisplay, result);
        } else if (recorder.fail) {
            try std.testing.expectError(error.ConnectFailed, result);
        } else {
            try result;
            expected = if (choice == 1) .x11 else .wayland;
        }
        try equal(expected, if (backend.connection) |connection| connection.backend else null);
        try expect(executor.scheduler().context == backend.common.foreground_executor.scheduler().context);
        try expect(backend.pending == null);
    }
}
