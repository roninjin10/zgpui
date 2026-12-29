//! Zig rewrite under Apache-2.0 of crates/gpui_platform_windows/src/system_notifications.rs.
//! One lazy GPUI dedicated session owns the WinRT notifier and live toasts.
//! Activation events wait in FIFO order until a UI callback is installed.
const std = @import("std");
const p = @import("../platform.zig");
const ex = @import("../executor.zig");
const s = @import("../scheduler.zig");
const SharedString = @import("../shared_string.zig").SharedString;
const Native = @import("toast_native.zig").Native;
const Allocator = std.mem.Allocator;
const Notification = p.types.SystemNotification;
const Response = p.types.SystemNotificationResponse;
const t = std.testing;

/// App identity is borrowed only for show(). Packaged applications need none.
pub const AppIdentity = struct { identifier: []const u8, name: []const u8 };

pub const Show = struct {
    allocator: Allocator,
    packaged: bool,
    identity: ?AppIdentity,
    notification: Notification,

    // A borrowed UI notification can use an arena that is reset as soon as
    // show returns. Copy runtime strings into the worker's allocator, including
    // the tag retained by the activation delegate.
    fn copyNotification(a: Allocator, value: *const Notification) !Notification {
        var result: Notification = .{ .tag = .{}, .title = .{}, .body = .{} };
        errdefer result.deinit(a);
        result.tag = try value.tag.cloneInto(a);
        result.title = try value.title.cloneInto(a);
        result.body = try value.body.cloneInto(a);
        result.actions = try a.alloc(p.types.SystemNotificationAction, value.actions.len);
        @memset(result.actions, .{ .id = .{}, .label = .{} });
        for (result.actions, value.actions) |*dest, *src| {
            dest.id = try src.id.cloneInto(a);
            dest.label = try src.label.cloneInto(a);
        }
        return result;
    }

    fn init(a: Allocator, packaged: bool, identity: ?AppIdentity, value: Notification) !Show {
        var notification = try copyNotification(a, &value);
        errdefer notification.deinit(a);
        const owned: ?AppIdentity = if (identity) |id| blk: {
            const identifier = try a.dupe(u8, id.identifier);
            errdefer a.free(identifier);
            break :blk .{ .identifier = identifier, .name = try a.dupe(u8, id.name) };
        } else null;
        return .{ .allocator = a, .packaged = packaged, .identity = owned, .notification = notification };
    }
    fn deinit(self: *Show) void {
        if (self.identity) |id| {
            self.allocator.free(id.identifier);
            self.allocator.free(id.name);
        }
        self.notification.deinit(self.allocator);
    }
};

const Command = union(enum) {
    show: Show,
    dismiss: struct { tag: SharedString, done: s.Timer.Sender },

    fn deinit(self: *Command) void {
        switch (self.*) {
            .show => |*value| value.deinit(),
            .dismiss => |*value| {
                value.tag.deinit();
                value.done.signal();
            },
        }
    }
};

/// Single consumer, multiple producers. Wakes and payload cleanup always run
/// outside the mutex, including when shutdown races an activation callback.
fn Pipe(comptime Value: type) type {
    return struct {
        const Self = @This();
        const Node = struct { link: std.DoublyLinkedList.Node = .{}, value: Value };
        a: Allocator,
        io: std.Io,
        refs: std.atomic.Value(usize) = .init(1),
        mutex: std.Io.Mutex = .init,
        queue: std.DoublyLinkedList = .{},
        closed: bool = false,
        waiter: ?s.Waker = null,

        pub fn init(a: Allocator, io: std.Io) !*Self {
            const ptr = try a.create(Self);
            ptr.* = .{ .a = a, .io = io };
            return ptr;
        }
        pub fn retain(self: *Self) *Self {
            _ = self.refs.fetchAdd(1, .monotonic);
            return self;
        }
        pub fn release(self: *Self) void {
            if (self.refs.fetchSub(1, .acq_rel) != 1) return;
            self.close(true);
            self.a.destroy(self);
        }
        /// Consume on success. A closed pipe returns ownership to the caller.
        pub fn send(self: *Self, value: Value) !void {
            const node = try self.a.create(Node);
            errdefer self.a.destroy(node);
            node.* = .{ .value = value };
            self.mutex.lockUncancelable(self.io);
            if (self.closed) {
                self.mutex.unlock(self.io);
                return error.Closed;
            }
            self.queue.append(&node.link);
            const waiter = self.waiter;
            self.waiter = null;
            self.mutex.unlock(self.io);
            if (waiter) |w| w.wake();
        }
        pub fn poll(self: *Self, w: s.Waker) s.Poll(?Value) {
            const next = w.clone();
            self.mutex.lockUncancelable(self.io);
            const old = self.waiter;
            self.waiter = null;
            const link = self.queue.popFirst();
            const closed = self.closed;
            if (link == null and !closed) self.waiter = next;
            self.mutex.unlock(self.io);
            if (old) |previous| previous.deinit();
            if (link == null and !closed) return .pending;
            next.deinit();
            const node: *Node = @fieldParentPtr("link", link orelse return .{ .ready = null });
            defer self.a.destroy(node);
            return .{ .ready = node.value };
        }
        fn close(self: *Self, discard: bool) void {
            var abandoned: std.DoublyLinkedList = .{};
            self.mutex.lockUncancelable(self.io);
            self.closed = true;
            const waiter = self.waiter;
            self.waiter = null;
            if (discard) abandoned.concatByMoving(&self.queue);
            self.mutex.unlock(self.io);
            if (waiter) |w| w.wake();
            while (abandoned.popFirst()) |link| {
                const node: *Node = @fieldParentPtr("link", link);
                node.value.deinit();
                self.a.destroy(node);
            }
        }
    };
}
const Commands = Pipe(Command);
pub const Responses = Pipe(Response);

fn Toasts(comptime Backend: type) type {
    return struct {
        const Self = @This();
        const Map = std.HashMapUnmanaged(SharedString, Backend.Toast, SharedString.Context, 80);
        backend: Backend,
        active: Map = .empty,
        a: Allocator,
        responses: *Responses,

        fn remove(self: *Self, tag: SharedString) !void {
            var previous = self.active.fetchRemove(tag) orelse return;
            defer previous.key.deinit();
            defer previous.value.deinit();
            try self.backend.hide(previous.value);
        }

        fn show(self: *Self, request: *const Show) !void {
            if (!try self.backend.ensureNotifier(request)) return;
            var toast = try self.backend.prepare(request, self.responses);
            errdefer toast.deinit();
            try self.active.ensureUnusedCapacity(self.a, 1);
            const tag = &request.notification.tag;
            try self.remove(tag.*);
            try self.backend.show(toast);
            self.active.putAssumeCapacityNoClobber(tag.clone(), toast);
        }
        fn process(self: *Self, cmd: *Command) !void {
            switch (cmd.*) {
                .show => |*request| try self.show(request),
                .dismiss => |*request| try self.remove(request.tag),
            }
        }
        fn deinit(self: *Self) void {
            var it = self.active.iterator();
            while (it.next()) |entry| {
                entry.key_ptr.deinit();
                entry.value_ptr.deinit();
            }
            self.active.deinit(self.a);
            self.backend.deinit();
        }
    };
}

fn Worker(comptime Backend: type) type {
    return struct {
        const Self = @This();
        commands: *Commands,
        responses: *Responses,
        config: Backend.Config,

        pub const Future = struct {
            pub const Output = void;
            commands: *Commands,
            toasts: ?Toasts(Backend),
            pub fn poll(self: *@This(), w: s.Waker) s.Poll(void) {
                const manager = if (self.toasts) |*v| v else return .{ .ready = {} };
                while (true) {
                    var command = switch (self.commands.poll(w)) {
                        .pending => return .pending,
                        .ready => |item| item orelse return .{ .ready = {} },
                        else => unreachable,
                    };
                    defer command.deinit();
                    manager.process(&command) catch |err| std.log.warn("Toast command failed ({s})", .{@errorName(err)});
                }
            }
            pub fn deinit(self: *@This()) void {
                if (self.toasts) |*manager| manager.deinit();
            }
        };
        pub fn start(self: *Self, _: s.LocalExecutor) Future {
            const backend = Backend.init(self.config) catch |err| {
                std.log.warn("Notification apartment failed ({s})", .{@errorName(err)});
                return .{ .commands = self.commands, .toasts = null };
            };
            return .{ .commands = self.commands, .toasts = .{
                .backend = backend,
                .a = self.commands.a,
                .responses = self.responses,
            } };
        }
        pub fn deinit(self: *Self) void {
            self.commands.close(true);
            self.commands.release();
            self.responses.release();
        }
    };
}

// UI-only references. A callback may replace itself, enqueue a dismissal,
// or destroy the platform while the delivery task is on the stack.
const Delivery = struct {
    pipe: *Responses,
    callback: p.Slot(p.NotificationCallback) = .{},
    refs: usize = 1,
    fn release(self: *Delivery) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        const a = self.pipe.a;
        self.callback.deinit();
        self.pipe.release();
        a.destroy(self);
    }
    const Future = struct {
        delivery: *Delivery,
        pub const Output = void;
        pub fn poll(self: *@This(), w: s.Waker) s.Poll(void) {
            while (true) {
                var response = switch (self.delivery.pipe.poll(w)) {
                    .pending => return .pending,
                    .ready => |item| item orelse return .{ .ready = {} },
                    else => unreachable,
                };
                defer response.deinit();
                _ = self.delivery.callback.invoke(.{response});
            }
        }
        pub fn deinit(self: *@This()) void {
            self.delivery.release();
        }
    };
};

pub const SystemNotificationState = State(Native);

fn State(comptime Backend: type) type {
    return struct {
        const Self = @This();
        a: Allocator,
        bg: ex.BackgroundExecutor,
        commands: ?*Commands = null,
        delivery: *Delivery,
        response_task: ?s.Task(void) = null,
        config: Backend.Config,

        /// Borrow the executor. The worker starts on the first show or dismiss.
        pub fn init(a: Allocator, bg: ex.BackgroundExecutor) !Self {
            return initWithConfig(a, bg, .{});
        }
        fn initWithConfig(a: Allocator, bg: ex.BackgroundExecutor, config: Backend.Config) !Self {
            const delivery = try a.create(Delivery);
            errdefer a.destroy(delivery);
            delivery.* = .{ .pipe = try Responses.init(a, bg.scheduler().io) };
            return .{ .a = a, .bg = bg.clone(), .delivery = delivery, .config = config };
        }
        /// Suppress callbacks immediately and let the dedicated MTA finish
        /// earlier commands, release its toast objects and exit asynchronously.
        pub fn deinit(self: *Self) void {
            self.delivery.pipe.close(true);
            self.delivery.callback.deinit();
            if (self.response_task) |*task| task.deinit();
            self.delivery.release();
            if (self.commands) |pipe| {
                pipe.close(false);
                pipe.release();
            }
            self.bg.deinit();
            self.* = undefined;
        }
        fn sender(self: *Self) !*Commands {
            if (self.commands) |pipe| return pipe;
            const commands = try Commands.init(self.a, self.bg.scheduler().io);
            errdefer commands.release();
            var worker = Worker(Backend){
                .commands = commands.retain(),
                .responses = self.delivery.pipe.retain(),
                .config = self.config,
            };
            errdefer worker.deinit();
            var task = try self.bg.dedicated().name("system-notifications").spawn(worker);
            task.detach();
            self.commands = commands;
            return commands;
        }
        fn send(self: *Self, value: Command) void {
            var command = value;
            const pipe = self.sender() catch |err| {
                command.deinit();
                std.log.warn("Could not start notification worker ({s})", .{@errorName(err)});
                return;
            };
            pipe.send(command) catch |err| {
                command.deinit();
                std.log.warn("Could not queue notification ({s})", .{@errorName(err)});
            };
        }
        /// Borrow notification and identity. The command owns independent copies.
        pub fn show(self: *Self, packaged: bool, identity: ?AppIdentity, notification: Notification) void {
            const value = Show.init(self.a, packaged, identity, notification) catch |err| {
                std.log.warn("Could not copy notification ({s})", .{@errorName(err)});
                return;
            };
            self.send(.{ .show = value });
        }

        /// Even an unknown tag gets a FIFO barrier. Dropping the returned
        /// task abandons the acknowledgement, leaving dismissal queued.
        pub fn dismiss(self: *Self, fg: ex.ForegroundExecutor, tag: []const u8) s.Task(void) {
            var owned = SharedString.init(self.a, tag) catch return .ready({});
            var pair = s.Timer.init(self.a, self.bg.scheduler().io) catch {
                owned.deinit();
                return .ready({});
            };
            self.send(.{ .dismiss = .{ .tag = owned, .done = pair.sender } });
            return fg.spawn(pair.timer) catch {
                pair.timer.deinit();
                return .ready({});
            };
        }

        /// Moves the callback. Activations received before registration stay
        /// buffered. Replacing the callback never creates a second consumer.
        pub fn onResponse(self: *Self, fg: ex.ForegroundExecutor, callback: p.NotificationCallback) void {
            self.delivery.callback.replace(callback);
            if (self.response_task != null) return;
            self.delivery.refs += 1;
            self.response_task = fg.spawn(Delivery.Future{ .delivery = self.delivery }) catch {
                self.delivery.release();
                return;
            };
        }
    };
}

const Trace = struct {
    events: [64]u8 = undefined,
    n: usize = 0,
    fn record(self: *Trace, b: u8) void {
        self.events[self.n] = b;
        self.n += 1;
    }
};
const Fake = struct {
    const Config = *Trace;
    const Toast = struct {
        trace: *Trace,
        fn deinit(self: *Toast) void {
            self.trace.record('r');
        }
    };
    trace: *Trace,
    notifier: bool = false,
    fail: enum { none, prepare, show, hide } = .none,
    fn init(trace: Config) !Fake {
        trace.record('i');
        return .{ .trace = trace };
    }
    fn ensureNotifier(self: *Fake, request: *const Show) !bool {
        if (self.notifier) return true;
        if (!request.packaged and request.identity == null) return false;
        self.notifier = true;
        return true;
    }
    fn prepare(self: *Fake, _: *const Show, _: *Responses) !Toast {
        self.trace.record('p');
        if (self.fail == .prepare) return error.PrepareRejected;
        return .{ .trace = self.trace };
    }
    fn show(self: Fake, _: Toast) !void {
        self.trace.record('s');
        if (self.fail == .show) return error.ShowRejected;
    }
    fn hide(self: Fake, _: Toast) !void {
        self.trace.record('h');
        if (self.fail == .hide) return error.HideRejected;
    }
    fn deinit(self: *Fake) void {
        self.trace.record('x');
    }
};

test "toast commands are lazy and ordered, replacement hides first and shutdown releases before MTA exit" {
    var rt = try s.TestRuntime.init(t.allocator, t.io, .{});
    defer rt.deinit();
    const fg = ex.ForegroundExecutor.fromLocal(rt.scheduler().foreground());
    defer fg.deinit();
    const bg = fg.backgroundExecutor();
    defer bg.deinit();
    var trace: Trace = .{};
    var state = try State(Fake).initWithConfig(t.allocator, bg, &trace);
    try t.expect(state.commands == null);
    var note = try Notification.init(t.allocator, "tag", "Title", "Message", &.{});
    defer note.deinit(t.allocator);
    state.show(false, null, note);
    state.show(false, .{ .identifier = "example", .name = "Name" }, note);
    state.show(false, null, note);
    var done = state.dismiss(fg, "tag");
    defer done.deinit();
    try t.expect(!done.isReady());
    try rt.scheduler().run();
    try t.expect(done.poll(.noop) == .ready);
    try t.expectEqualStrings("ipsphrshr", trace.events[0..trace.n]);
    state.show(true, null, note);
    var dropped = state.dismiss(fg, "another");
    dropped.deinit();
    state.deinit();
    try rt.scheduler().run();
    try t.expectEqualStrings("ipsphrshrpsrx", trace.events[0..trace.n]);
}

test "toast responses are buffered and a foreground callback can replace itself and dismiss" {
    const Handler = struct {
        count: usize = 0,
        state: *State(Fake),
        fg: ex.ForegroundExecutor,
        fn first(self: *@This(), response: Response) void {
            std.debug.assert(response.tag.eqlStr("first") and response.action_id == null);
            self.count += 1;
            self.state.onResponse(self.fg, .init(self, second));
            var task = self.state.dismiss(self.fg, response.tag.asStr());
            task.detach();
        }
        fn second(self: *@This(), response: Response) void {
            std.debug.assert(response.tag.eqlStr("second") and response.action_id.?.eqlStr("open"));
            self.count += 2;
        }
    };
    var rt = try s.TestRuntime.init(t.allocator, t.io, .{});
    defer rt.deinit();
    const fg = ex.ForegroundExecutor.fromLocal(rt.scheduler().foreground());
    defer fg.deinit();
    const bg = fg.backgroundExecutor();
    defer bg.deinit();
    var trace: Trace = .{};
    var state = try State(Fake).initWithConfig(t.allocator, bg, &trace);
    var handler = Handler{ .state = &state, .fg = fg };
    const pipe = state.delivery.pipe.retain();
    defer pipe.release();
    try pipe.send(.{ .tag = .newStatic("first") });
    try pipe.send(.{ .tag = .newStatic("second"), .action_id = .newStatic("open") });
    state.onResponse(fg, .init(&handler, Handler.first));
    try rt.scheduler().run();
    try t.expectEqual(3, handler.count);
    state.deinit();
    try rt.scheduler().run();
    try t.expectError(error.Closed, pipe.send(.{ .tag = .newStatic("late") }));
}

test "toast copies release every nested allocation on failure" {
    try t.checkAllAllocationFailures(t.allocator, struct {
        fn run(a: Allocator) !void {
            var action = try p.types.SystemNotificationAction.init(a, "open", "A long action label for a button");
            defer action.deinit();
            var notification = try Notification.init(a, "long-tag-to-share-between-threads", "Title", "Body", &.{action});
            defer notification.deinit(a);
            var request = try Show.init(a, false, .{ .identifier = "id", .name = "Name" }, notification);
            defer request.deinit();
            try t.expect(request.notification.eql(notification));
            try t.expect(request.notification.tag.asStr().ptr != notification.tag.asStr().ptr);
            try t.expect(request.notification.actions[0].label.asStr().ptr != action.label.asStr().ptr);
            const pipe = try Responses.init(a, t.io);
            defer pipe.release();
            var response = Response{ .tag = notification.tag.clone() };
            errdefer response.deinit();
            try pipe.send(response);
        }
    }.run, .{});
}

test "toast preparation failure preserves the original and rejected native calls release both owners" {
    const a = t.allocator;
    var trace: Trace = .{};
    const responses = try Responses.init(a, t.io);
    defer responses.release();
    var manager = Toasts(Fake){ .a = a, .responses = responses, .backend = try Fake.init(&trace) };
    defer manager.deinit();
    var notification = try Notification.init(a, "an arbitrary original long GPUI tag", "Title", "Body", &.{});
    defer notification.deinit(a);
    var request = try Show.init(a, true, null, notification);
    defer request.deinit();
    try manager.show(&request);
    manager.backend.fail = .prepare;
    try t.expectError(error.PrepareRejected, manager.show(&request));
    try t.expect(manager.active.contains(notification.tag));
    manager.backend.fail = .hide;
    try t.expectError(error.HideRejected, manager.show(&request));
    try t.expectEqual(0, manager.active.count());
    try t.expectEqualStrings("ipspphrr", trace.events[0..trace.n]);
    manager.backend.fail = .show;
    try t.expectError(error.ShowRejected, manager.show(&request));
    try t.expectEqual(0, manager.active.count());
    try manager.remove(notification.tag);
    try t.expectEqualStrings("ipspphrrpsr", trace.events[0..trace.n]);
}

test "tearing down the response subscription during delivery drops buffered events and the callback exactly once" {
    const Handler = struct {
        state: *State(Fake),
        calls: *usize,
        releases: *usize,
        pub fn run(self: *@This(), _: Response) void {
            self.calls.* += 1;
            self.state.deinit();
        }
        pub fn deinit(self: *@This()) void {
            self.releases.* += 1;
        }
    };
    var rt = try s.TestRuntime.init(t.allocator, t.io, .{});
    defer rt.deinit();
    const fg = ex.ForegroundExecutor.fromLocal(rt.scheduler().foreground());
    defer fg.deinit();
    const bg = fg.backgroundExecutor();
    defer bg.deinit();
    var trace: Trace = .{};
    var calls: usize = 0;
    var releases: usize = 0;
    var state = try State(Fake).initWithConfig(t.allocator, bg, &trace);
    const handler = Handler{ .state = &state, .calls = &calls, .releases = &releases };
    state.onResponse(fg, try .initOwned(t.allocator, handler, Handler.run));
    try state.delivery.pipe.send(.{ .tag = .newStatic("first") });
    try state.delivery.pipe.send(.{ .tag = .newStatic("second") });
    try rt.scheduler().run();
    try t.expect(calls == 1 and releases == 1);
}
