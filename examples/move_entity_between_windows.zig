//! Zig rewrite under Apache-2.0 of zed-industries/gpui
//! crates/gpui/examples/move_entity_between_windows.rs at 8033604e6b36.
//! The subscription and periodic task are created once and follow the same
//! entity as successive windows take ownership of its root view.
const std = @import("std");
const gpui = @import("zgpui");
const App = gpui.App;
const tabs = @import("tab_stop.zig");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const px = gpui.px;
const Context = gpui.Context(HelloWorld);
const Entity = gpui.Entity(HelloWorld);
const MoveToNewWindow = struct {};
const size = gpui.size(px(500), px(500));

fn optionsFor(cx: *App, headless: bool) gpui.WindowOptions {
    return .{ .window_bounds = if (headless) .{ .windowed = .{ .size = size } } else .centered(null, size, cx.platform().displayContext()) };
}

// Adapt WeakEntity.updateIn to the application registry. Resolve at dispatch
// time, including when the window used for registration has already closed.
const Current = struct {
    cx: *App,

    fn window(self: Current, id: gpui.EntityId) ?*Window {
        const hosts = self.cx.runtime.?.windows.values();
        var i = hosts.len;
        while (i != 0) {
            i -= 1;
            const host = hosts[i];
            if (!host.closing and host.root.?.entityId().eql(id)) return host.window;
        }
        return null;
    }

    pub fn withWindow(self: Current, id: gpui.EntityId, action: anytype) ?@TypeOf(action.call(@as(*Window, undefined), self.cx)) {
        return action.call(self.window(id) orelse return null, self.cx);
    }
};

const Ticker = struct {
    pub const Output = void;
    app: gpui.AsyncApp,
    view: gpui.WeakEntity(HelloWorld),
    timer: gpui.Timer,
    const period: std.Io.Duration = .fromSeconds(1);

    fn start(cx: *Context) !gpui.Task(void) {
        const timer = try cx.app.foregroundExecutor().inner.timer(period);
        var job = Ticker{ .app = cx.app.toAsync(), .view = cx.weakEntity(), .timer = timer };
        errdefer job.deinit();
        return cx.app.spawn(job);
    }

    pub fn deinit(self: *Ticker) void {
        self.timer.deinit();
        self.view.deinit();
        self.app.deinit();
    }

    pub fn call(self: *Ticker, cx: *App) !void {
        try self.view.updateIn(Current{ .cx = cx }, HelloWorld.tick);
        self.timer.deinit();
        self.timer = try cx.foregroundExecutor().inner.timer(period);
    }

    pub fn poll(self: *Ticker, waker: gpui.Waker) gpui.Poll(void) {
        while (true) {
            switch (self.timer.poll(waker)) {
                .ready => self.app.tryUpdate(self) catch |err| {
                    std.debug.print("tick task giving up: {t}\n", .{err});
                    return .{ .ready = {} };
                },
                else => |result| return result,
            }
        }
    }
};

const HelloWorld = struct {
    headless: bool,
    ticks: u32 = 0,
    moves: u32 = 0,
    last_tick: ?gpui.WindowId = null,
    last_move: ?gpui.WindowId = null,
    task: ?gpui.Task(void),
    subscription: gpui.Subscription,

    pub fn deinit(self: *HelloWorld) void {
        if (self.task) |*task| task.deinitOnOwner();
        self.subscription.deinit();
    }

    fn tick(self: *HelloWorld, w: *Window, cx: *Context) void {
        self.ticks += 1;
        self.last_tick = w.windowHandle().?.id;
        std.debug.print("tick #{d} fired in entity's current window {d}\n", .{ self.ticks, @backingInt(self.last_tick.?) });
        cx.notify();
    }

    fn move(self: *HelloWorld, _: *const MoveToNewWindow, cx: *Context) !void {
        const w = (Current{ .cx = cx.app }).window(cx.entityId()) orelse return error.NoCurrentWindow;
        const old = w.windowHandle().?;
        self.moves += 1;
        self.last_move = old.id;
        std.debug.print("MoveToNewWindow handler fired in entity's current window {d}\n", .{@backingInt(old.id)});
        cx.notify();
        var job = Rehost{ .entity = try cx.entity(), .old = old, .headless = self.headless };
        errdefer job.deinit();
        try cx.app.deferCallback(job);
    }

    fn press(_: *const gpui.MouseDownEvent, w: *Window, cx: *App) !void {
        try cx.emit(w.root_view, MoveToNewWindow{});
    }

    fn activate(event: *const gpui.ClickEvent, w: *Window, cx: *App) !void {
        if (event.* != .mouse) try cx.emit(w.root_view, MoveToNewWindow{});
    }

    fn line(a: std.mem.Allocator, comptime fmt: []const u8, value: u64) !gpui.SharedString {
        var buf: [80]u8 = undefined;
        return .init(a, try std.fmt.bufPrint(&buf, fmt, .{value}));
    }

    pub fn render(self: *HelloWorld, w: *Window, cx: *Context) !Div {
        const a = cx.app.allocator;
        var root = (try gpui.div(Window, a)).flex().flexCol().gap3().bg(gpui.rgb(0x505050)).size(px(500))
            .justifyCenter().itemsCenter().textXl().textColor(gpui.white()).child(gpui.text(@src(), "Hello, World!"));
        errdefer root.deinit();
        root = root.child(gpui.text(@src(), try line(a, "Rendering in window: {d}", @backingInt(w.windowHandle().?.id))));
        root = root.child(gpui.text(@src(), try line(a, "Ticks observed by entity: {d}", self.ticks)));
        root = root.child(gpui.text(@src(), try line(a, "Moves observed by entity: {d}", self.moves)));
        const label = "Move me to a new window";
        return root.child((try gpui.div(Window, a)).id("move").role(.button).ariaLabel(label).tabIndex(0)
            .px4().py2().bg(gpui.rgb(0x4040ff)).roundedMd().cursorPointer()
            .focusVisible(gpui.styled(gpui.StyleRefinement{}).bg(gpui.rgb(0x6262ff)).finish()).child(gpui.text(@src(), label))
            .onMouseDown(.left, press).onClick(activate));
    }
};

const Build = struct {
    headless: bool,

    pub fn call(self: *const Build, _: *Window, cx: *App) !Entity {
        const initializer = Init{ .headless = self.headless };
        return cx.new(HelloWorld, &initializer);
    }

    const Init = struct {
        headless: bool,
        pub fn call(self: *const Init, cx: *Context) !HelloWorld {
            var subscription = try cx.subscribeSelf(MoveToNewWindow, HelloWorld.move);
            errdefer subscription.deinit();
            return .{ .headless = self.headless, .subscription = subscription, .task = if (self.headless) null else try Ticker.start(cx) };
        }
    };
};

const Rehost = struct {
    entity: Entity,
    old: gpui.AnyWindowHandle,
    headless: bool,

    pub fn deinit(self: *Rehost) void {
        self.entity.deinit();
    }

    const Reuse = struct {
        entity: *const Entity,
        pub fn call(self: *const Reuse, _: *Window, _: *App) !Entity {
            return self.entity.clone();
        }
    };

    pub fn call(self: *Rehost, cx: *App) !void {
        errdefer if (self.headless) cx.quit();
        const builder = Reuse{ .entity = &self.entity };
        const next = try cx.openWindow(optionsFor(cx, self.headless), &builder);
        try self.old.close(cx);
        if (self.headless) {
            const state = try next.read(cx);
            if (self.old.isOpen(cx) or !self.entity.entityId().eql((try next.erase().resolve(cx)).root.?.entityId()) or
                state.last_move != self.old.id or state.moves != state.ticks) return error.WrongMoveTarget;
            try exercise(cx, next, state.moves);
        }
    }
};

fn missedMove(_: *Window, _: *App) !void {
    return error.MoveNotDispatched;
}

fn finish(w: *Window, _: *App) void {
    // This host was created after the runner captured the initial window list.
    w.removeWindow();
}

fn exercise(cx: *App, h: gpui.WindowHandle(HelloWorld), moves: u32) !void {
    var entity = try h.entity(cx);
    defer entity.deinit();
    var weak = entity.downgrade();
    defer weak.deinit();
    try weak.updateIn(Current{ .cx = cx }, HelloWorld.tick);
    const w = (try h.erase().resolve(cx)).window;
    const state = entity.read(cx);
    if (state.last_tick != h.id or state.ticks != moves + 1 or moves > 3) return error.WrongTickTarget;
    if (moves == 3) return w.onNextFrame(finish);
    try w.onNextFrame(missedMove);
    if (moves != 0) try w.onNextFrame(finish);
    if (moves == 2) {
        try tabs.press(w, "tab");
        try (try h.erase().resolve(cx)).draw(true);
        return tabs.press(w, "enter");
    }
    const boxes = w.pointer.recordedHitboxes();
    if (boxes.len == 0) return error.NoMoveButton;
    const p = boxes[boxes.len - 1].bounds.center();
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = p } });
    _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = p } });
}

/// Rehost the same view twice with the pointer and once with the keyboard.
pub fn launch(cx: *gpui.App, headless: bool) !void {
    try tabs.enableTraversal(cx);
    const builder = Build{ .headless = headless };
    const h = try cx.openWindow(optionsFor(cx, headless), &builder);
    cx.activate(true);
    if (headless) try exercise(cx, h, 0);
}

test "keyboard activation rehosts the entity after two pointer moves" {
    const os = @import("builtin").os.tag;
    if (os != .macos and os != .windows) return error.SkipZigTest;
    const t = std.testing;
    try gpui.profiler.initThread(t.allocator, "headless-main", gpui.profiler.systemClock(t.io));
    defer gpui.profiler.deinitThread();
    var app = try gpui.gpui_platform.init(t.allocator, t.io, true, .{ .quit_mode = .last_window_closed });
    defer app.deinit();
    var job = @import("runner.zig").Launch(@This()){ .headless = true };
    try app.run(&job);
    try t.expect(job.started);
    try t.expectEqual(0, app.runtime.windows.count());
}
