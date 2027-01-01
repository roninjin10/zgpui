//! GPUI's gpui_platform_windows/src/platform.rs hidden-window focus test,
//! extended through the native D3D11, UIA action and WM_CLOSE paths.
//! Zig rewrite against 8033604e6b36 under Apache-2.0.
const std = @import("std");
const t = std.testing;
const ax = @import("../a11y.zig");
const app = @import("../app.zig");
const App = app.App;
const Application = @import("../application.zig").Application;
const Window = @import("../window.zig").Window;
const div = @import("../div.zig");
const px = @import("../geometry.zig").px;
const platform = @import("../windows_platform.zig");
const W = @import("../windows_window.zig");
const win = @import("../windows_window/win32.zig");
const msg = @import("abi.zig");
const uia = @import("../windows_window/accessibility.zig");
const H = win.Handle;
const cc = win.cc;
const label = "GPUI hidden action";

const Probe = struct {
    invocations: usize = 0,
    closes: usize = 0,

    fn make(w: *Window, cx: *App) !@import("../entity.zig").Entity(Probe) {
        try w.setWindowTitle("GPUI private integration window");
        try w.onWindowShouldClose(veto);
        return cx.create(Probe{});
    }
    fn veto(_: *Window, cx: *App) !bool {
        const probe = try cx.globalMut(Probe);
        probe.closes += 1;
        return probe.closes > 1;
    }
    fn invoke(_: ?*const ax.ActionData, _: *Window, cx: *App) !void {
        (try cx.globalMut(Probe)).invocations += 1;
    }
    pub fn render(_: *Probe, _: *Window, cx: *app.Context(Probe)) !div.Div(Window) {
        return (try div.div(Window, cx.app.allocator)).id("control").size(px(64))
            .bg(@import("../color.zig").red()).role(.button).ariaLabel(label).onA11yAction(.click, invoke);
    }
};

/// Use IUIAutomation from its own MTA, as a screen reader would. The
/// application apartment must dispatch messages while the client waits.
const Reader = struct {
    const Mode = enum { focus, invoke };
    hwnd: H,
    mode: Mode,
    done: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,

    fn work(self: *Reader) void {
        defer self.done.store(true, .release);
        self.query() catch |err| {
            self.failure = err;
        };
    }

    fn query(self: *Reader) !void {
        var apartment = try platform.util.ComApartment.init(0);
        defer apartment.deinit();
        const client = try win.com(
            win.Guid.parse("{ff48dba4-60ef-4201-aa87-54103eef594e}"),
            win.Guid.parse("{30cbe57d-d9d0-452a-ab13-7ac5ac4825ee}"),
        );
        defer win.release(client);
        // IUIAutomation::ElementFromHandle.
        var root: ?H = null;
        try win.check(win.method(fn (H, H, *?H) callconv(cc) i32, client, 6)(client, self.hwnd, &root));
        const element = root orelse return error.NoAutomationRoot;
        defer win.release(element);
        // UIA_HasKeyboardFocusPropertyId / UIA_NamePropertyId.
        const name = win.wide(label);
        const expected: uia.Variant = switch (self.mode) {
            .focus => .boolean(true),
            .invoke => .{ .kind = 8, .data = .{ .string = uia.SysAllocStringLen(name, name.len) orelse return error.OutOfMemory } },
        };
        defer if (self.mode == .invoke) uia.SysFreeString(expected.data.string.?);
        const property: i32 = if (self.mode == .focus) 30008 else 30005;
        // IUIAutomation::CreatePropertyCondition.
        var condition: ?H = null;
        try win.check(win.method(fn (H, i32, uia.Variant, *?H) callconv(cc) i32, client, 23)(client, property, expected, &condition));
        const filter = condition orelse return error.NoAutomationCondition;
        defer win.release(filter);
        // IUIAutomationElement::FindFirst(TreeScope_Subtree, ...).
        var result: ?H = null;
        try win.check(win.method(fn (H, i32, H, *?H) callconv(cc) i32, element, 5)(element, 7, filter, &result));
        const match = result orelse return if (self.mode == .focus) error.FocusNotFound else error.ButtonNotFound;
        defer win.release(match);
        if (self.mode == .focus) return;
        // GetCurrentPatternAs requests IUIAutomationInvokePattern explicitly.
        // Plain GetCurrentPattern only guarantees an IUnknown vtable.
        const iid = win.Guid.parse("{fb377fbe-8ea6-46d5-9c73-6499642d3059}");
        var pattern: ?H = null;
        try win.check(win.method(fn (H, i32, *const win.Guid, *?H) callconv(cc) i32, match, 14)(match, 10000, &iid, &pattern));
        const action = pattern orelse return error.NoInvokePattern;
        defer win.release(action);
        try win.check(win.method(fn (H) callconv(cc) i32, action, 3)(action));
    }

    fn check(hwnd: H, mode: Mode) !void {
        var reader: Reader = .{ .hwnd = hwnd, .mode = mode };
        const thread = try std.Thread.spawn(.{}, work, .{&reader});
        while (!reader.done.load(.acquire)) {
            var event: msg.Message = undefined;
            // Include COM's own hidden apartment window on this test thread.
            if (msg.PeekMessageW(&event, 0, 0, 0, 1) != 0) {
                _ = msg.DispatchMessageW(&event);
            } else _ = msg.MsgWaitForMultipleObjectsEx(0, null, 10, 0x04ff, 4);
        }
        thread.join();
        if (reader.failure) |err| return err;
    }
};

fn activation(hwnd: H, active: bool, window: *Window) !void {
    _ = win.SendMessageW(hwnd, 6, @intFromBool(active), 0); // WM_ACTIVATE
    var event: msg.Message = undefined;
    const id = @backingInt(W.Message.focus);
    var delivered = false;
    while (msg.PeekMessageW(&event, @intFromPtr(hwnd), id, id, 1) != 0) {
        _ = msg.DispatchMessageW(&event);
        delivered = true;
    }
    try t.expect(delivered);
    try t.expectEqual(active, window.isWindowActive());
}

fn close(hwnd: H) !void {
    // Queue WM_CLOSE as the shell would. The application can veto it.
    try t.expect(win.PostMessageW(hwnd, 0x10, 0, 0) != 0);
    var event: msg.Message = undefined;
    try t.expect(msg.PeekMessageW(&event, @intFromPtr(hwnd), 0x10, 0x10, 1) != 0);
    _ = msg.DispatchMessageW(&event);
}

fn checkResizeTimer(owner: *platform.WindowsPlatform, hwnd: H) !void {
    const Job = struct {
        const scheduler = @import("../scheduler.zig");
        pub const Output = void;
        polls: *usize,
        pub fn poll(job: *@This(), waker: scheduler.Waker) scheduler.Poll(void) {
            job.polls.* += 1;
            if (job.polls.* > 1) return .{ .ready = {} };
            std.Io.sleep(t.io, .fromMilliseconds(15), .awake) catch unreachable;
            waker.wakeByRef();
            return .pending;
        }
    };
    var polls: usize = 0;
    var task = try owner.foreground.executor().spawn(Job{ .polls = &polls });
    defer task.deinit();
    _ = win.SendMessageW(hwnd, 0x231, 0, 0); // WM_ENTERSIZEMOVE
    defer _ = win.SendMessageW(hwnd, 0x232, 0, 0);
    // Filter for this window's WM_TIMER so the normal posted wake stays queued.
    const start = std.Io.Timestamp.now(t.io, .awake);
    while (start.durationTo(.now(t.io, .awake)).toMilliseconds() < 5000) {
        var message: msg.Message = undefined;
        if (msg.PeekMessageW(&message, @intFromPtr(hwnd), 0x113, 0x113, 1) == 0) {
            try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
            continue;
        }
        _ = msg.DispatchMessageW(&message);
        if (polls == 0) continue;
        try t.expectEqual(1, polls);
        try t.expect(!task.isReady());
        return;
    }
    return error.ResizeTimerTimeout;
}

pub fn run() !void {
    const Native = platform.Native(W, @import("../windows_services.zig"), @import("../windows_text.zig"), @import("../d3d11.zig"));
    const input = W.InputMethods.forHandler(Window.PlatformInputHandler);
    const owner = try platform.WindowsPlatform.init(t.allocator, t.io, false, Native.factory(&input));
    defer owner.deinit();
    // Service-session runners cannot show UI. Attach the real flip-chain
    // backend without desktop composition, exclusively for this hidden test.
    try owner.services.?.call("attachGraphics", .{true});
    owner.windowing.windowed = true;
    var application = try Application.init(t.allocator, t.io, owner.platform());
    defer application.deinit();
    application.setQuitMode(.explicit);
    const cx = application.runtime.appContext();
    try cx.setGlobal(Probe{});
    const handle = try cx.openWindow(.{
        .show = false,
        .focus = false,
        .titlebar = null,
        .window_bounds = .{ .windowed = .{ .size = .init(px(480), px(320)) } },
    }, Probe.make);
    const host = application.runtime.lookup(handle.id).?;
    const window = host.window;
    const raw = (try window.nativeWindowHandle()).win32;
    const hwnd = raw.hwnd;
    try t.expect(raw.instance != null);
    try t.expect((try window.nativeDisplayHandle()) == .windows);
    try t.expectEqual(handle.id, window.windowHandle().?.id);
    try t.expectEqual(hwnd, host.native.getRawHandle().?);
    try t.expect(win.IsWindow(hwnd) != 0 and win.IsWindowVisible(hwnd) == 0);
    try t.expectEqual(1, window.scene().quads.items.len);
    try activation(hwnd, false, window);
    try activation(hwnd, true, window);
    try Reader.check(hwnd, .focus);
    // A hidden surface does not get automatic vsync. Drive its validated
    // frame command to drain activation and replace the initial UIA root.
    const force = @backingInt(W.Message.force);
    const generation = window.generation;
    _ = win.SendMessageW(hwnd, force, owner.validation_number, 0);
    try application.check();
    try t.expect(window.generation > generation);
    try t.expect(window.isA11yActive());
    try Reader.check(hwnd, .invoke);
    // UIA is allowed to return before the provider has processed Invoke.
    const deadline = std.Io.Timestamp.now(t.io, .awake).nanoseconds + 5 * std.time.ns_per_s;
    while (true) {
        _ = win.SendMessageW(hwnd, force, owner.validation_number, 0);
        try application.check();
        if (cx.global(Probe).invocations != 0) break;
        if (std.Io.Timestamp.now(t.io, .awake).nanoseconds >= deadline) return error.InvokeTimeout;
        var event: msg.Message = undefined;
        if (msg.PeekMessageW(&event, 0, 0, 0, 1) != 0) {
            _ = msg.DispatchMessageW(&event);
        } else _ = msg.MsgWaitForMultipleObjectsEx(0, null, 10, 0x04ff, 4);
    }
    try t.expectEqual(1, cx.global(Probe).invocations);
    try checkResizeTimer(owner, hwnd);
    try close(hwnd);
    try t.expect(handle.isOpen(cx));
    try t.expectEqual(1, cx.global(Probe).closes);
    try t.expectEqual(hwnd, (try window.nativeWindowHandle()).win32.hwnd);
    try t.expectEqual(0, win.IsWindowVisible(hwnd));
    var wake = (try host.native.frameWaker()).?;
    defer wake.deinit();
    try close(hwnd);
    // No borrowed host, window or raw handle is used after closing.
    try t.expect(!handle.isOpen(cx));
    try t.expectEqual(2, cx.global(Probe).closes);
    try t.expectError(error.WindowClosed, handle.read(cx));
    owner.drainDuringResize();
    try t.expect(!owner.services.?.call("hasWindows", .{}));
    try wake.invoke(.{});
    try application.check();
}
