//! Shared GPUI example helpers. Zig rewrite under Apache-2.0 from
//! crates/gpui/examples/{testing,native_view,view_example/view_example_main}.rs
//! and crates/gpui/src/app/test_input.rs at 8033604e6b36.
const std = @import("std");
const gpui = @import("zgpui");
const Window = gpui.Window;
const App = gpui.App;

pub fn bind(cx: *App, binding_key: []const u8, comptime Action: type, context: ?[]const u8) !void {
    const action = try gpui.Action.init(cx.allocator, Action{});
    defer action.deinit(cx.allocator);
    var binding = try gpui.KeyBinding.init(cx.allocator, binding_key, action, context);
    defer binding.deinit(cx.allocator);
    try cx.bindKeys(&.{binding});
}

pub fn label(a: std.mem.Allocator, comptime site: std.lang.SourceLocation, comptime fmt: []const u8, args: anytype) !gpui.Text {
    const formatted = try std.fmt.allocPrint(a, fmt, args);
    defer a.free(formatted);
    return gpui.text(site, try gpui.SharedString.init(a, formatted));
}

/// Borrow a window only for the dispatch. Frame listeners may survive their entity.
pub fn Listener(comptime T: type, comptime Event: type, comptime callback: anytype) type {
    return struct {
        target: gpui.WeakEntity(T),
        pub fn deinit(self: *@This()) void {
            self.target.deinit();
        }
        pub fn call(self: *@This(), event: *const Event, w: *Window, cx: *App) !void {
            var entity = try self.target.upgrade() orelse return;
            defer entity.deinit();
            const Update = struct {
                event: *const Event,
                window: *Window,
                pub fn call(job: *const @This(), model: *T, context: *gpui.Context(T)) !void {
                    try callback(model, job.event, job.window, context);
                }
            };
            try entity.update(cx, &Update{ .window = w, .event = event });
        }
    };
}

pub fn listen(handle: anytype, comptime Event: type, comptime callback: anytype) Listener(@TypeOf(handle.*).Value, Event, callback) {
    return .{ .target = handle.downgrade() };
}

/// Redraw the hosted tree between synthetic events, leaving next-frame jobs
/// (in particular the runner's close request) for the platform frame.
pub fn redraw(w: *Window) !void {
    w.host_delivered_callbacks = true;
    try w.host.?.draw(true);
}

pub fn key(w: *Window, name: []const u8) !void {
    var stroke = try gpui.Keystroke.parse(w.allocator, name);
    defer stroke.deinit(w.allocator);
    try keystroke(w, stroke);
}

pub fn keystroke(w: *Window, stroke: gpui.Keystroke) !void {
    _ = try w.keyboard.dispatchKeystroke(stroke);
    try w.interactions.checkCallbacks();
    _ = try w.dispatchEvent(&.{ .key_up = .{ .keystroke = stroke } });
}

pub fn typeText(w: *Window, text: []const u8) !void {
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    while (it.nextCodepointSlice()) |scalar| {
        try keystroke(w, .{ .key = scalar, .key_char = scalar });
    }
}

pub const Point = gpui.Point(gpui.Pixels);
pub fn move(w: *Window, p: Point, pressed: bool) !void {
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = p, .pressed_button = if (pressed) .left else null, .modifiers = .{} } });
}
pub fn down(w: *Window, p: Point) !void {
    try move(w, p, false);
    _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = p, .button = .left, .modifiers = .{}, .click_count = 1, .first_mouse = false } });
}
pub fn up(w: *Window, p: Point) !void {
    _ = try w.dispatchEvent(&.{ .mouse_up = .{ .position = p, .button = .left, .modifiers = .{}, .click_count = 1 } });
}
pub fn click(w: *Window, p: Point) !void {
    try down(w, p);
    try up(w, p);
}

/// Foreground polling with a cancellable timer. Only weak handles are kept
/// across ticks, so dropping the owner also drops its outstanding wakeup.
pub fn repeat(comptime T: type, cx: *gpui.Context(T), interval: std.Io.Duration, comptime tick: anytype) !gpui.Task(void) {
    const Job = struct {
        pub const Output = void;
        app: gpui.AsyncApp,
        target: gpui.WeakEntity(T),
        executor: gpui.BackgroundExecutor,
        interval: std.Io.Duration,
        timer: gpui.Timer,
        pub fn deinit(self: *@This()) void {
            self.timer.deinit();
            self.executor.deinit();
            self.app.deinit();
            self.target.deinit();
        }
        pub fn poll(self: *@This(), waker: gpui.Waker) gpui.Poll(void) {
            while (true) {
                const status = self.timer.poll(waker);
                if (status != .ready) return status;
                self.target.update(&self.app, tick) catch |err| switch (err) {
                    error.EntityReleased, error.Released, error.Quitting => return .{ .ready = {} },
                    else => return .{ .failed = err },
                };
                self.timer.deinit();
                self.timer = self.executor.timer(self.interval) catch |err| return .{ .failed = err };
            }
        }
    };
    const bg = cx.app.backgroundExecutor();
    const timer = bg.timer(interval) catch |err| {
        bg.deinit();
        return err;
    };
    var job = Job{ .app = cx.app.toAsync(), .target = cx.weakEntity(), .executor = bg, .interval = interval, .timer = timer };
    errdefer job.deinit();
    return cx.app.spawn(job);
}
