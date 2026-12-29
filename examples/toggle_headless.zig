//! Zig rewrite under Apache-2.0 of zed-industries/gpui
//! crates/gpui/examples/toggle_headless.rs at 8033604e6b36.
//! Start without a window. Terminal commands keep the same todo entities
//! alive across changes of graphical session. --headless uses scripted input
//! and virtual windows and never attaches a display or opens stdin.
const std = @import("std");
const gpui = @import("zgpui");
const App = gpui.App;
const Window = gpui.Window;
const Div = gpui.Div(Window);
const Allocator = std.mem.Allocator;
const Io = std.Io;
const TodosEntity = gpui.Entity(Todos);
const TodoEntity = gpui.Entity(Todo);
const Request = gpui.WindowingRequest;
const os = @import("builtin").os.tag;
const title = "Switchable display todos";
const usage = switch (os) {
    .linux, .freebsd => "commands: ls | create [message] | open [DISPLAY=… WAYLAND_DISPLAY=… XDG_RUNTIME_DIR=… XDG_ACTIVATION_TOKEN=…] | close | quit",
    .windows => "commands: ls | create [message] | open [SESSION=…] | close | quit",
    else => "commands: ls | create [message] | open | close | quit",
};
const samples = [_][]const u8{
    "milk / 牛奶 / 牛乳 / 우유 🥛",
    "apple / 苹果 / りんご / 사과 🍎",
    "cat / 猫 / ねこ / 고양이 🐱",
    "book / 书 / 本 / 책 📚",
    "rain / 雨 / あめ / 비 🌧️",
};

// Input validates UTF-8 before enqueueing commands. Match str::split_whitespace
// for display arguments and str::trim for checking blank todo messages.
const Words = struct {
    iter: std.unicode.Utf8Iterator,

    fn init(text: []const u8) Words {
        return .{ .iter = std.unicode.Utf8View.initUnchecked(text).iterator() };
    }

    fn next(self: *Words) ?[]const u8 {
        var start = self.iter.i;
        while (self.iter.i < self.iter.bytes.len) {
            const offset = self.iter.i;
            switch (self.iter.nextCodepoint().?) {
                9...13, 32, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => {
                    if (start != offset) return self.iter.bytes[start..offset];
                    start = self.iter.i;
                },
                else => {},
            }
        }
        return if (start == self.iter.i) null else self.iter.bytes[start..];
    }

    fn blank(text: []const u8) bool {
        var words = init(text);
        return words.next() == null;
    }
};

fn print(cx: *App, comptime fmt: []const u8, args: anytype) !void {
    if (cx.global(Session).virtual_windowed != null) {
        const session = try cx.globalMut(Session);
        return session.transcript.print(cx.allocator, fmt, args);
    }
    var buf: [512]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(cx.io, &buf);
    try out.interface.print(fmt, args);
    try out.interface.flush();
}

const Todo = struct {
    message: gpui.SharedString,

    pub fn deinit(self: *Todo) void {
        self.message.deinit();
    }
};

const Todos = struct {
    allocator: Allocator,
    items: std.ArrayList(TodoEntity) = .empty,
    window: ?gpui.AnyWindowHandle = null,

    pub fn deinit(self: *Todos) void {
        for (self.items.items) |*item| item.deinit();
        self.items.deinit(self.allocator);
    }

    const Add = struct {
        message: []const u8,
        pub fn call(self: Add, todos: *Todos, cx: *gpui.Context(Todos)) !void {
            const a = todos.allocator;
            const sample = samples[todos.items.items.len % samples.len];
            const empty = Words.blank(self.message);
            const bytes = if (empty) sample else try std.fmt.allocPrint(a, "{s} · {s}", .{ self.message, sample });
            defer if (!empty) a.free(bytes);
            try todos.items.ensureUnusedCapacity(a, 1);
            const item = blk: {
                var todo = Todo{ .message = try .init(a, bytes) };
                errdefer todo.deinit();
                break :blk try cx.app.create(todo);
            };
            todos.items.appendAssumeCapacity(item);
            cx.notify();
        }
    };

    const Opened = struct {
        handle: gpui.AnyWindowHandle,
        pub fn call(self: Opened, todos: *Todos, _: *gpui.Context(Todos)) void {
            todos.window = self.handle;
        }
    };

    const Closed = struct {
        id: gpui.WindowId,
        pub fn call(self: Closed, todos: *Todos, _: *gpui.Context(Todos)) void {
            if (todos.window) |handle| {
                if (handle.id == self.id) todos.window = null;
            }
        }
    };

    fn onClosed(cx: *App, id: gpui.WindowId) !void {
        try cx.global(Session).todos.update(cx, Closed{ .id = id });
    }
};

fn describeTodo(index: usize, item: *const TodoEntity, cx: *App) ![]u8 {
    const value = item.read(cx);
    const id = item.entityId();
    // Keep virtual output deterministic without exposing allocator addresses.
    if (cx.global(Session).virtual_windowed != null)
        return std.fmt.allocPrint(cx.allocator, "{d} - {s} - EntityId({f}) @virtual-{d}", .{ index, value.message.asStr(), id, index });
    return std.fmt.allocPrint(cx.allocator, "{d} - {s} - EntityId({f}) @0x{x}", .{ index, value.message.asStr(), id, @intFromPtr(value) });
}

const TodoWindow = struct {
    todos: TodosEntity,
    subscription: gpui.Subscription,
    updates: usize = 0,

    pub fn deinit(self: *TodoWindow) void {
        self.subscription.deinit();
        self.todos.deinit();
    }

    fn changed(self: *TodoWindow, _: *const TodosEntity, cx: *gpui.Context(TodoWindow)) void {
        self.updates += 1;
        cx.notify();
    }

    fn init(cx: *gpui.Context(TodoWindow)) !TodoWindow {
        var todos = try cx.app.global(Session).todos.clone();
        errdefer todos.deinit();
        return .{ .todos = todos, .subscription = try cx.observe(&todos, changed) };
    }

    fn make(w: *Window, cx: *App) !gpui.Entity(TodoWindow) {
        try w.a11y.setWindowTitle(title);
        return cx.new(TodoWindow, init);
    }

    pub fn render(self: *TodoWindow, _: *Window, cx: *gpui.Context(TodoWindow)) !Div {
        const a = cx.app.allocator;
        const items = self.todos.read(cx.app).items.items;
        var root = (try gpui.div(Window, a)).sizeFull().bg(gpui.white()).textColor(gpui.rgb(0x202020))
            .flex().flexCol().gap2().p4().child(gpui.text(@src(), title))
            .child(gpui.text(@src(), "Use the terminal: create [message], ls, close, open, quit"));
        errdefer root.deinit();
        if (items.len == 0) return root.child(gpui.text(@src(), "No todos yet. Type `create` in the terminal."));
        for (items, 0..) |*item, index| {
            const bytes = try describeTodo(index, item, cx.app);
            defer a.free(bytes);
            var row = (try gpui.div(Window, a)).id(item.entityId()).role(.list_item);
            errdefer row.deinit();
            root = root.child(row.child(gpui.text(@src(), try gpui.SharedString.init(a, bytes))));
        }
        return root;
    }
};

fn openWindow(cx: *App) !void {
    const session = cx.global(Session);
    if (session.todos.read(cx).window != null) return;
    var opts = gpui.WindowOptions{ .titlebar = .{ .title = .newStatic(title) } };
    if (session.virtual_windowed != null) opts.window_bounds = .{ .windowed = .{ .size = .init(gpui.px(840), gpui.px(540)) } };
    const handle = (try cx.openWindow(opts, TodoWindow.make)).erase();
    errdefer handle.close(cx) catch {};
    cx.activate(true);
    (try handle.resolve(cx)).window.activateWindow();
    try session.todos.update(cx, Todos.Opened{ .handle = handle });
}

fn unixDisplay(a: Allocator, args: []const u8) !gpui.GraphicalEnvironmentFor(.linux) {
    var result = gpui.GraphicalEnvironmentFor(.linux){};
    errdefer result.deinit(a);
    var iter = Words.init(args);
    while (iter.next()) |pair| {
        const split = std.mem.findScalar(u8, pair, '=') orelse return error.ExpectedDisplayAssignment;
        const key = pair[0..split];
        const value = pair[split + 1 ..];
        if (std.mem.eql(u8, key, "XDG_ACTIVATION_TOKEN")) {
            const token = try gpui.SharedString.init(a, value);
            if (result.activation_token) |*old| old.deinit();
            result.activation_token = token;
        } else {
            const field = if (std.mem.eql(u8, key, "DISPLAY")) &result.x11_display else if (std.mem.eql(u8, key, "WAYLAND_DISPLAY")) &result.wayland_display else if (std.mem.eql(u8, key, "XDG_RUNTIME_DIR")) &result.xdg_runtime_dir else return error.UnknownDisplayVariable;
            const copy = try a.dupe(u8, value);
            if (field.*) |old| a.free(old);
            field.* = copy;
        }
    }
    return result;
}

fn windowsDisplay(args: []const u8) !gpui.GraphicalEnvironmentFor(.windows) {
    var result = gpui.GraphicalEnvironmentFor(.windows){};
    var iter = Words.init(args);
    while (iter.next()) |arg| {
        if (!std.mem.startsWith(u8, arg, "SESSION=")) return error.ExpectedSession;
        const value = arg["SESSION=".len..];
        if (std.mem.findScalar(u8, value, '_') != null) return error.InvalidSession;
        result.session_id = try std.fmt.parseInt(u32, value, 10);
    }
    return result;
}

fn displayEnvironment(a: Allocator, args: []const u8, virtual: bool) !gpui.GraphicalEnvironment {
    const empty = Words.blank(args);
    if (os == .linux or os == .freebsd) {
        if (!empty or virtual) return unixDisplay(a, args);
        var display = gpui.GraphicalEnvironment{};
        inline for (.{ "DISPLAY", "WAYLAND_DISPLAY", "XDG_RUNTIME_DIR", "XDG_CURRENT_DESKTOP" }, .{ "x11_display", "wayland_display", "xdg_runtime_dir", "current_desktop" }) |key, field| {
            if (std.c.getenv(key)) |value| @field(display, field) = std.mem.span(value);
        }
        return display.clone(a);
    }
    if (os == .windows) {
        if (!empty or virtual) return windowsDisplay(args);
        var map = std.process.Environ.Map.init(a);
        defer map.deinit();
        return gpui.GraphicalEnvironment.detect(a, &map);
    }
    return .{};
}

const Session = struct {
    todos: TodosEntity,
    virtual_windowed: ?bool,
    task: ?gpui.Task(void) = null,
    transcript: std.ArrayList(u8) = .empty,
    allocator: Allocator,

    pub fn deinit(self: *Session) void {
        if (self.task) |*task| task.deinitOnOwner();
        self.transcript.deinit(self.allocator);
        self.todos.deinit();
    }

    fn init(cx: *App, virtual: bool) !void {
        var todos = try cx.create(Todos{ .allocator = cx.allocator });
        errdefer todos.deinit();
        try cx.setGlobal(Session{ .todos = todos, .virtual_windowed = if (virtual) false else null, .allocator = cx.allocator });
    }

    fn handleCommand(cx: *App, line: []const u8) !?Request {
        const session = cx.global(Session);
        const split = std.mem.findScalar(u8, line, ' ') orelse line.len;
        const name = line[0..split];
        const args = if (split == line.len) "" else line[split + 1 ..];
        if (std.mem.eql(u8, name, "ls")) {
            const items = session.todos.read(cx).items.items;
            if (items.len == 0) try print(cx, "no todos\n", .{});
            for (items, 0..) |*item, index| {
                const text = try describeTodo(index, item, cx);
                defer cx.allocator.free(text);
                try print(cx, "{s}\n", .{text});
            }
        } else if (std.mem.eql(u8, name, "create")) {
            try session.todos.update(cx, Todos.Add{ .message = args });
            try print(cx, "todo added, total {d}\n", .{session.todos.read(cx).items.items.len});
        } else if (std.mem.eql(u8, name, "open")) {
            return .{ .windowed = try displayEnvironment(cx.allocator, args, session.virtual_windowed != null) };
        } else if (std.mem.eql(u8, name, "close")) {
            if (session.todos.read(cx).window) |handle| try handle.close(cx);
            return .headless;
        } else if (std.mem.eql(u8, name, "quit")) {
            cx.quit();
        } else if (name.len != 0) try print(cx, "{s}\n", .{usage});
        return null;
    }
};

// Keep the environment alive until the platform acknowledges the request.
// Do not read the next command while a mode change is in flight.
const Switch = struct {
    request: Request,
    result: gpui.platform.ResultTask,
    allocator: Allocator,

    fn begin(cx: *App, command: []const u8) !?Switch {
        var request = (try Session.handleCommand(cx, command)) orelse return null;
        errdefer request.deinit(cx.allocator);
        const virtual = cx.global(Session).virtual_windowed;
        const windowed = virtual orelse (cx.graphicalEnvironment() != null);
        const change = (request == .windowed) != windowed;
        if (change and cx.runtime.?.windows.count() != 0) return error.WindowsOpen;
        return .{
            .request = request,
            .allocator = cx.allocator,
            .result = if (change and virtual == null) cx.requestWindowing(request) else .ready({}),
        };
    }

    fn deinit(self: *Switch) void {
        self.result.deinit();
        self.request.deinit(self.allocator);
    }

    fn finish(self: *Switch, cx: *App) !void {
        const session = try cx.globalMut(Session);
        if (session.virtual_windowed != null) session.virtual_windowed = self.request == .windowed;
        if (self.request == .windowed) try openWindow(cx);
        const active = session.virtual_windowed orelse (cx.graphicalEnvironment() != null);
        const compositor = if (session.virtual_windowed == null) cx.compositorName() else "";
        try print(cx, "mode: {s}\n", .{if (!active) "headless" else if (compositor.len == 0) "windowed" else compositor});
    }
};

// The blocking reader never touches GPUI state. Cancellation joins it before
// reclaiming the queue and any commands left behind by a quit.
const Input = struct {
    allocator: Allocator,
    io: Io,
    group: Io.Group = .init,
    storage: [32][]u8 = undefined,
    lines: Io.Queue([]u8) = undefined,

    fn init(cx: *App) !*Input {
        const self = try cx.allocator.create(Input);
        errdefer cx.allocator.destroy(self);
        self.* = .{ .allocator = cx.allocator, .io = cx.io };
        self.lines = .init(&self.storage);
        try self.group.concurrent(self.io, read, .{self});
        return self;
    }

    fn read(self: *Input) void {
        var buf: [4096]u8 = undefined;
        var stdin = Io.File.stdin().readerStreaming(self.io, &buf);
        self.readLines(&stdin.interface) catch |err| {
            if (err == error.Canceled or err == error.Closed) return;
            const failure: anyerror = stdin.err orelse err;
            if (failure != error.Canceled) std.debug.print("stdin error: {t}\n", .{failure});
        };
    }

    fn readLines(self: *Input, reader: *Io.Reader) !void {
        while (true) {
            var line = Io.Writer.Allocating.init(self.allocator);
            defer line.deinit();
            const len = try reader.streamDelimiterEnding(&line.writer, '\n');
            const eof = reader.bufferedLen() == 0;
            if (eof and len == 0) return;
            if (!eof) {
                reader.toss(1);
                if (std.mem.endsWith(u8, line.written(), "\r")) line.writer.end -= 1;
            }
            const bytes = try line.toOwnedSlice();
            errdefer self.allocator.free(bytes);
            if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
            try self.lines.putOne(self.io, bytes);
            if (eof) return;
        }
    }

    fn next(self: *Input) ?[]u8 {
        var buf: [1][]u8 = undefined;
        const count = self.lines.getUncancelable(self.io, &buf, 0) catch return null;
        return if (count == 0) null else buf[0];
    }

    fn deinit(self: *Input) void {
        self.group.cancel(self.io);
        while (self.next()) |bytes| self.allocator.free(bytes);
        self.lines.close(self.io);
        self.allocator.destroy(self);
    }
};

const Pump = struct {
    pub const Output = void;
    app: gpui.AsyncApp,
    input: *Input,
    timer: gpui.Timer = .{},
    pending: ?Switch = null,
    const delay: Io.Duration = .fromMilliseconds(25);

    fn start(cx: *App) !gpui.Task(void) {
        const input = try Input.init(cx);
        var job = Pump{ .app = cx.toAsync(), .input = input };
        errdefer job.deinit();
        return cx.spawn(job);
    }

    pub fn deinit(self: *Pump) void {
        if (self.pending) |*change| change.deinit();
        self.timer.deinit();
        self.input.deinit();
        self.app.deinit();
    }

    const Drain = struct {
        pump: *Pump,
        waker: gpui.Waker,
        const Next = enum { await_switch, await_input, quit };

        pub fn call(self: Drain, cx: *App) !Next {
            const pump = self.pump;
            while (true) {
                if (pump.pending) |*change| {
                    const result = switch (change.result.poll(self.waker)) {
                        .pending => return .await_switch,
                        .ready => |answer| answer,
                        .failed => |err| err,
                        .cancelled => error.Cancelled,
                    };
                    defer {
                        change.deinit();
                        pump.pending = null;
                    }
                    if (result) |_| {
                        change.finish(cx) catch |err| std.debug.print("error: {t}\n", .{err});
                    } else |err| std.debug.print("error: {t}\n", .{err});
                }
                const bytes = pump.input.next() orelse break;
                defer cx.allocator.free(bytes);
                pump.pending = Switch.begin(cx, bytes) catch |err| {
                    std.debug.print("error: {t}\n", .{err});
                    continue;
                };
                if (std.mem.eql(u8, bytes, "quit") or std.mem.startsWith(u8, bytes, "quit ")) return .quit;
            }
            pump.timer = try cx.foregroundExecutor().inner.timer(delay);
            return .await_input;
        }
    };

    pub fn poll(self: *Pump, waker: gpui.Waker) gpui.Poll(void) {
        while (true) {
            switch (self.timer.poll(waker)) {
                .ready => self.timer.deinit(),
                else => |result| return result,
            }
            const next = self.app.tryUpdate(Drain{ .pump = self, .waker = waker }) catch |err| {
                std.debug.print("terminal stopped: {t}\n", .{err});
                return .{ .failed = err };
            };
            switch (next) {
                .quit => return .{ .ready = {} },
                .await_switch => return .pending,
                .await_input => continue,
            }
        }
    }
};

fn runFixture(cx: *App, command: []const u8) !void {
    var change = (try Switch.begin(cx, command)) orelse return;
    defer change.deinit();
    switch (change.result.poll(.noop)) {
        .ready => |result| try result,
        else => return error.UnexpectedAsynchronousSwitch,
    }
    try change.finish(cx);
}

fn verifyUpdate(cx: *App) !void {
    const model = cx.global(Session).todos.read(cx);
    const root = try model.window.?.downcast(TodoWindow).?.read(cx);
    if (root.updates == 0 or model.items.items.len != 6 or !model.items.items[5].read(cx).message.eqlStr(samples[0]))
        return error.MissingTodoUpdate;
}

fn addAfterOpen(cx: *App) !void {
    try runFixture(cx, "create");
    try cx.deferCallback(verifyUpdate);
}

fn exercise(cx: *App) !void {
    cx.setQuitMode(.explicit);
    defer cx.setQuitMode(.last_window_closed);
    const model = cx.global(Session).todos.read(cx);
    try runFixture(cx, "ls");
    try runFixture(cx, "open");
    const first = model.window orelse return error.MissingWindow;
    try runFixture(cx, "open");
    if (!model.window.?.eql(first) or cx.runtime.?.windows.count() != 1) return error.DuplicateWindow;
    try runFixture(cx, "create groceries");
    const item_id = model.items.items[0].entityId();
    const original = model.items.items[0].read(cx);
    if (!original.message.eqlStr("groceries · " ++ samples[0])) return error.MalformedTodo;
    try runFixture(cx, "close");
    if (first.isOpen(cx) or model.window != null or cx.global(Session).virtual_windowed.?) return error.FailedClose;
    try runFixture(cx, "close");
    for (samples[1..]) |_| try runFixture(cx, "create  \u{3000} ");
    try runFixture(cx, "ls");
    const transcript = cx.global(Session).transcript.items;
    if (!std.mem.startsWith(u8, transcript, "no todos\n") or std.mem.find(u8, transcript, "mode: headless\n") == null)
        return error.IncorrectTerminalMode;
    for (samples) |sample| if (std.mem.find(u8, transcript, sample) == null) return error.MissingTodo;
    try runFixture(cx, "open");
    const second = model.window orelse return error.MissingWindow;
    if (second.eql(first) or !item_id.eql(model.items.items[0].entityId()) or original != model.items.items[0].read(cx)) return error.TodoReplaced;
    try second.close(cx);
    if (model.window != null or !cx.global(Session).virtual_windowed.?) return error.StaleWindow;
    try runFixture(cx, "open");
    const host = try model.window.?.resolve(cx);
    if (!std.mem.eql(u8, host.native.getTitle(), title) or host.window.scene().quads.items.len == 0) return error.MissingTodoView;
    try cx.deferCallback(addAfterOpen);
}

/// Stay alive after closing the todo window so the terminal can reopen it.
pub fn options(_: Allocator, _: Io) !gpui.ApplicationOptions {
    return .{ .windowing = .headless, .quit_mode = .explicit };
}

/// Start the command reader or run an isolated virtual session.
pub fn launch(cx: *gpui.App, headless: bool) !void {
    try Session.init(cx, headless);
    var subscription = try cx.onWindowClosed(Todos.onClosed);
    subscription.detach();
    if (headless) return exercise(cx);
    try print(cx, "{s}\n", .{usage});
    const session = try cx.globalMut(Session);
    session.task = try Pump.start(cx);
}

test "display parsing preserves equals signs, replaces duplicates and rejects unknown names" {
    const a = std.testing.allocator;
    var display = try unixDisplay(a, "DISPLAY=:0 DISPLAY=:1\u{a0}WAYLAND_DISPLAY=test\u{3000}XDG_RUNTIME_DIR=/test XDG_ACTIVATION_TOKEN=a=b");
    defer display.deinit(a);
    try std.testing.expectEqualStrings(":1", display.x11_display.?);
    try std.testing.expectEqualStrings("test", display.wayland_display.?);
    try std.testing.expectEqualStrings("/test", display.xdg_runtime_dir.?);
    try std.testing.expect(display.activation_token.?.eqlStr("a=b"));
    try std.testing.expectError(error.ExpectedDisplayAssignment, unixDisplay(a, "DISPLAY=:0 bad"));
    try std.testing.expectError(error.UnknownDisplayVariable, unixDisplay(a, "UNKNOWN=x"));
    try std.testing.expectEqual(42, (try windowsDisplay("SESSION=3 SESSION=42")).session_id.?);
    try std.testing.expectError(error.Overflow, windowsDisplay("SESSION=4294967296"));
    try std.testing.expectError(error.ExpectedSession, windowsDisplay("DISPLAY=:0"));
}

test "the terminal reads long UTF-8 lines and an unterminated final command into the queue" {
    const t = std.testing;
    var input = Input{ .allocator = t.allocator, .io = t.io };
    input.lines = .init(&input.storage);
    defer {
        while (input.next()) |line| t.allocator.free(line);
        input.lines.close(input.io);
    }
    const first = "create " ++ @as([8192]u8, @splat('a')) ++ "猫";
    var reader = Io.Reader.fixed(first ++ "\r\nls\nclose");
    try input.readLines(&reader);
    for ([_][]const u8{ first, "ls", "close" }) |expected| {
        const got = input.next() orelse return error.LineMissing;
        defer t.allocator.free(got);
        try t.expectEqualStrings(expected, got);
    }
    try t.expect(input.next() == null);
    var bad = Io.Reader.fixed("\xff\n");
    try t.expectError(error.InvalidUtf8, input.readLines(&bad));
}

fn exerciseDisplayAllocations(a: Allocator) !void {
    var display = try unixDisplay(a, "DISPLAY=:1 DISPLAY=:2 WAYLAND_DISPLAY=wayland-test XDG_RUNTIME_DIR=/test XDG_ACTIVATION_TOKEN=long-in-memory-test-value-one XDG_ACTIVATION_TOKEN=long-in-memory-test-value-two");
    defer display.deinit(a);
    try std.testing.expect(display.activation_token.?.eqlStr("long-in-memory-test-value-two"));
}

test "replaced display assignments unwind on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseDisplayAllocations, .{});
}
