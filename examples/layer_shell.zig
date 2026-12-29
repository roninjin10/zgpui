//! Zig rewrite under Apache-2.0 of zed-industries/gpui
//! crates/gpui/examples/layer_shell.rs at 8033604e6b36.
//! A bottom-anchored Wayland overlay displaying UTC. The virtual backend
//! can exercise the same surface parameters without a compositor.
const std = @import("std");
const gpui = @import("zgpui");
const App = gpui.App;
const Window = gpui.Window;
const px = gpui.px;
const interval: std.Io.Duration = .fromMilliseconds(500);

fn clockText(seconds: u64) [8]u8 {
    var buf: [8]u8 = undefined;
    _ = std.fmt.bufPrint(&buf, "{d:0>2}:{d:0>2}:{d:0>2}", .{
        seconds / 3600 % 24, seconds / 60 % 60, seconds % 60,
    }) catch unreachable;
    return buf;
}

// Owned by the view. Its weak references cannot keep a closed window alive.
const Refresh = struct {
    pub const Output = void;
    app: gpui.AsyncApp,
    view: gpui.WeakEntity(Clock),
    timer: gpui.Timer = .{},

    pub fn deinit(self: *Refresh) void {
        self.timer.deinit();
        self.view.deinit();
        self.app.deinit();
    }

    pub fn call(self: *Refresh, cx: *App) !void {
        try self.view.update(cx, Clock.refresh);
        self.timer.deinit();
        self.timer = try cx.foregroundExecutor().inner.timer(interval);
    }

    pub fn poll(self: *Refresh, waker: gpui.Waker) gpui.Poll(void) {
        while (true) {
            switch (self.timer.poll(waker)) {
                .ready => self.app.tryUpdate(self) catch |err| {
                    if (err == error.EntityReleased or err == error.Quitting or err == error.Released) return .{ .ready = {} };
                    return .{ .failed = err };
                },
                else => |result| return result,
            }
        }
    }
};

const Clock = struct {
    fixture: ?u64 = null,
    task: ?gpui.Task(void) = null,
    last: [8]u8 = undefined,

    fn init(cx: *gpui.Context(Clock)) !Clock {
        var refresh_job = Refresh{ .app = cx.app.toAsync(), .view = cx.weakEntity() };
        errdefer refresh_job.deinit();
        return .{ .task = try cx.app.spawn(refresh_job) };
    }

    pub fn deinit(self: *Clock) void {
        if (self.task) |*task| task.deinitOnOwner();
    }

    fn refresh(_: *Clock, cx: *gpui.Context(Clock)) void {
        cx.notify();
    }

    pub fn render(self: *Clock, _: *Window, cx: *gpui.Context(Clock)) !gpui.Div(Window) {
        const a = cx.app.allocator;
        const time: u64 = self.fixture orelse blk: {
            const now = std.Io.Timestamp.now(cx.app.io, .real).toSeconds();
            if (now < 0) return error.BeforeUnixEpoch;
            break :blk @intCast(now);
        };
        self.last = clockText(time);
        var root = (try gpui.div(Window, a)).id("utc-clock").role(.timer).sizeFull().flex().itemsCenter()
            .justifyCenter().textSize(gpui.rems(4.5)).fontWeight(gpui.FontWeight.EXTRA_BOLD)
            .textColor(gpui.white()).bg(gpui.rgba(0x00000044)).roundedXl();
        errdefer root.deinit();
        return root.child(gpui.text(@src(), try gpui.SharedString.init(a, &self.last)));
    }
};

fn make(_: *Window, cx: *App) !gpui.Entity(Clock) {
    return cx.new(Clock, Clock.init);
}

fn fixture(_: *Window, cx: *App) !gpui.Entity(Clock) {
    return cx.create(Clock{ .fixture = 86399 });
}

fn midnight(clock: *Clock, _: *Window, cx: *gpui.Context(Clock)) void {
    clock.fixture = 86400;
    clock.refresh(cx);
}

/// Native surfaces require a Wayland layer-shell compositor.
pub fn launch(cx: *gpui.App, headless: bool) !void {
    const os = @import("builtin").os.tag;
    if (!headless and os != .linux and os != .freebsd) return error.LayerShellNotSupported;
    const opts = gpui.WindowOptions{
        .window_bounds = .{ .windowed = .{ .size = .init(px(500), px(200)) } },
        .titlebar = null,
        .app_id = .newStatic("gpui-layer-shell-example"),
        .window_background = .transparent,
        .kind = .{ .layer_shell = .{
            .namespace = .newStatic("gpui"),
            .anchor = .{ .left = true, .right = true, .bottom = true },
            .margin = .{ px(0), px(0), px(40), px(0) },
            .keyboard_interactivity = .none,
        } },
    };
    const h = try cx.openWindow(opts, if (headless) &fixture else &make);
    cx.activate(true);
    if (headless) {
        const host = try h.erase().resolve(cx);
        if (!host.options.kind.eql(opts.kind) or host.options.titlebar != null or host.window.scene().quads.items.len == 0 or
            !std.mem.eql(u8, &(try h.read(cx)).last, "23:59:59")) return error.IncorrectOverlay;
        try h.update(cx, midnight);
        if (!host.isDirty()) return error.ClockNotInvalidated;
        try host.draw(true);
        if (!std.mem.eql(u8, &(try h.read(cx)).last, "00:00:00")) return error.ClockDidNotRollOver;
    }
}

test "clock uses two digits and wraps in UTC every day" {
    try std.testing.expectEqualStrings("01:02:03", &clockText(86400 * 200 + 3723));
    try std.testing.expectEqualStrings("00:00:00", &clockText(0));
}
