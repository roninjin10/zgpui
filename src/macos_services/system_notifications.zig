//! Zig rewrite under Apache-2.0 of crates/gpui_platform_macos/src/system_notifications.rs
//! in zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//! A serial dispatch queue owns the center's mutable state. Commands and
//! final cleanup share that queue. Dropping a completion never cancels work.

const std = @import("std");
const native = @import("notifications_native.zig");
const objc = @import("objc.zig");
const platform = @import("../platform_types.zig");
const SharedString = @import("../shared_string.zig").SharedString;
const Action = platform.SystemNotificationAction;
const Notification = platform.SystemNotification;
const Allocator = std.mem.Allocator;
const Id = objc.Id;
const testing = std.testing;

extern fn dispatch_queue_create(label: [*:0]const u8, attributes: ?Id) ?Id;
extern fn dispatch_release(object: Id) void;
extern fn dispatch_group_create() Id;
extern fn dispatch_group_async_f(group: Id, queue: Id, context: ?Id, function: native.DispatchFunction) void;
extern fn dispatch_group_notify_f(group: Id, queue: Id, context: ?Id, function: native.DispatchFunction) void;
extern fn dispatch_group_wait(group: Id, timeout: u64) isize;
extern fn dispatch_time(when: u64, delta: i64) u64;

pub const ResponseCallback = native.ResponseCallback;

/// Single-owner task. Completion means the worker returned from the service
/// call. Permission and delivery results arrive separately via Apple's blocks.
pub const NotificationTask = struct {
    group: ?Id = null,

    fn submit(queue: Id, context: Id, function: native.DispatchFunction) NotificationTask {
        const group = dispatch_group_create();
        dispatch_group_async_f(group, queue, context, function);
        return .{ .group = group };
    }

    pub fn isReady(self: NotificationTask) bool {
        return dispatch_group_wait(self.group orelse return true, 0) == 0;
    }

    /// Block a background caller only. Negative and zero durations poll.
    pub fn waitFor(self: NotificationTask, duration: std.Io.Duration) bool {
        const group = self.group orelse return true;
        const ns = std.math.clamp(duration.toNanoseconds(), 0, std.math.maxInt(i64));
        const deadline = if (ns == 0) 0 else dispatch_time(0, @intCast(ns));
        return dispatch_group_wait(group, deadline) == 0;
    }

    pub fn wait(self: NotificationTask) void {
        _ = dispatch_group_wait(self.group orelse return, std.math.maxInt(u64));
    }

    /// Asynchronously resume a platform task on the main queue. The caller
    /// keeps context live until the function runs, even if this task is dropped.
    pub fn onComplete(self: NotificationTask, context: ?Id, function: native.DispatchFunction) void {
        const group = self.group orelse return native.dispatchMain(context, function);
        dispatch_group_notify_f(group, native.mainQueue(), context, function);
    }

    pub fn deinit(self: *NotificationTask) void {
        if (self.group) |group| dispatch_release(group);
        self.group = null;
    }

    pub const detach = deinit;
};

/// send borrows either payload. Copy shared storage into the worker allocator
/// so callers may immediately destroy their own arena on the main thread.
pub const NotificationCommand = union(enum) {
    show: Notification,
    dismiss: SharedString,

    fn ownedCopy(self: *const NotificationCommand, allocator: Allocator) !NotificationCommand {
        switch (self.*) {
            .dismiss => |*tag| return .{ .dismiss = try tag.cloneInto(allocator) },
            .show => |*message| {
                var copy = try Notification.init(allocator, message.tag.asStr(), message.title.asStr(), message.body.asStr(), &.{});
                errdefer copy.deinit(allocator);
                const actions = try allocator.alloc(Action, message.actions.len);
                errdefer allocator.free(actions);
                var initialized: usize = 0;
                errdefer for (actions[0..initialized]) |*action| action.deinit();
                for (actions, message.actions) |*dest, *source| {
                    dest.* = try Action.init(allocator, source.id.asStr(), source.label.asStr());
                    initialized += 1;
                }
                copy.actions = actions;
                return .{ .show = copy };
            },
        }
    }

    fn deinit(self: *NotificationCommand, allocator: Allocator) void {
        switch (self.*) {
            .show => |*message| message.deinit(allocator),
            .dismiss => |*tag| tag.deinit(),
        }
    }
};

const ActionContext = struct {
    pub fn hash(_: @This(), actions: []const Action) u64 {
        var hasher = std.hash.Wyhash.init(0);
        for (actions) |*action| {
            const h = action.hash();
            hasher.update(std.mem.asBytes(&h));
        }
        return hasher.final();
    }

    pub fn eql(_: @This(), a: []const Action, b: []const Action) bool {
        if (a.len != b.len) return false;
        for (a, b) |*left, right| if (!left.eql(right)) return false;
        return true;
    }
};

fn releaseActions(allocator: Allocator, actions: []Action) void {
    for (actions) |*action| action.deinit();
    allocator.free(actions);
}

fn Center(comptime Backend: type) type {
    return struct {
        const Self = @This();
        const Entry = struct {
            identifier: []u8,
            category: Backend.Category,
        };

        allocator: Allocator,
        backend: Backend,
        authorization_requested: bool = false,
        categories: std.HashMapUnmanaged([]Action, Entry, ActionContext, std.hash_map.default_max_load_percentage) = .empty,

        fn deinit(self: *Self) void {
            var it = self.categories.iterator();
            while (it.next()) |entry| {
                releaseActions(self.allocator, entry.key_ptr.*);
                self.allocator.free(entry.value_ptr.identifier);
                self.backend.releaseCategory(entry.value_ptr.category);
            }
            self.categories.deinit(self.allocator);
            self.backend.deinit();
        }

        fn registerCategory(self: *Self, actions: []Action) ![]const u8 {
            if (self.categories.get(actions)) |entry| return entry.identifier;
            const a = self.allocator;
            try self.categories.ensureUnusedCapacity(a, 1);
            const identifier = try std.fmt.allocPrint(a, "gpui-system-notification-{d}", .{self.categories.count()});
            errdefer a.free(identifier);
            const key = try a.alloc(Action, actions.len);
            for (key, actions) |*dest, *src| dest.* = src.clone();
            errdefer releaseActions(a, key);
            const category = try self.backend.makeCategory(a, identifier, actions);
            errdefer self.backend.releaseCategory(category);

            // setNotificationCategories replaces the entire set. Publish the
            // union before committing the new cache entry. An allocation
            // failure can then retry with the same identifier.
            const all = try a.alloc(Backend.Category, self.categories.count() + 1);
            defer a.free(all);
            var it = self.categories.valueIterator();
            for (all[0 .. all.len - 1]) |*dest| dest.* = it.next().?.category;
            all[all.len - 1] = category;
            try self.backend.setCategories(all);
            self.categories.putAssumeCapacityNoClobber(key, .{ .identifier = identifier, .category = category });
            return identifier;
        }

        fn apply(self: *Self, command: *const NotificationCommand) !void {
            switch (command.*) {
                .dismiss => |*tag| try self.backend.dismiss(tag.asStr()),
                .show => |*message| {
                    if (!self.authorization_requested) {
                        self.authorization_requested = true;
                        self.backend.authorize();
                    }
                    // UserNotifications interprets printf escapes in the body only.
                    const body = try std.mem.replaceOwned(u8, self.allocator, message.body.asStr(), "%", "%%");
                    defer self.allocator.free(body);
                    const category = if (message.actions.len == 0) null else try self.registerCategory(message.actions);
                    try self.backend.show(message.tag.asStr(), message.title.asStr(), body, category);
                },
            }
        }
    };
}

fn Worker(comptime Backend: type) type {
    return struct {
        const Self = @This();
        const Job = struct {
            worker: *Self,
            command: NotificationCommand,
        };

        queue: Id,
        center: Center(Backend),

        fn init(allocator: Allocator, backend: Backend) !*Self {
            const worker = try allocator.create(Self);
            errdefer allocator.destroy(worker);
            const queue = dispatch_queue_create("dev.gpui.system-notifications", null) orelse return error.QueueCreationFailed;
            worker.* = .{ .queue = queue, .center = .{ .allocator = allocator, .backend = backend } };
            return worker;
        }

        fn enqueue(self: *Self, command: *const NotificationCommand) !NotificationTask {
            const a = self.center.allocator;
            const job = try a.create(Job);
            errdefer a.destroy(job);
            job.* = .{ .worker = self, .command = try command.ownedCopy(a) };
            return NotificationTask.submit(self.queue, job, &run);
        }

        fn run(context: ?Id) callconv(.c) void {
            const pool = if (Backend == native.Backend) objc.Pool.init();
            defer if (Backend == native.Backend) pool.deinit();
            const job: *Job = @ptrCast(@alignCast(context.?));
            const center = &job.worker.center;
            const a = center.allocator;
            defer a.destroy(job);
            defer job.command.deinit(a);
            center.apply(&job.command) catch |err| {
                std.log.warn("System notification command failed ({s})", .{@errorName(err)});
            };
        }

        fn finish(self: *Self) NotificationTask {
            const queue = self.queue;
            const task = NotificationTask.submit(queue, self, &destroy);
            // Dispatch retains the queue until submitted work has returned.
            dispatch_release(queue);
            return task;
        }

        fn destroy(context: ?Id) callconv(.c) void {
            const pool = if (Backend == native.Backend) objc.Pool.init();
            defer if (Backend == native.Backend) pool.deinit();
            const worker: *Self = @ptrCast(@alignCast(context.?));
            const a = worker.center.allocator;
            worker.center.deinit();
            a.destroy(worker);
        }
    };
}

/// Main-thread state. init does not inspect the app bundle, load a delegate,
/// request authorization or contact the center. Use a thread-safe allocator
/// valid through the shutdown task and any currently running callback.
pub const SystemNotificationState = struct {
    const Session = struct {
        delegate: native.Delegate,
        worker: *Worker(native.Backend),
    };
    const State = union(enum) {
        cold,
        disabled: ?ResponseCallback,
        open: Session,
        closed,
    };

    allocator: Allocator,
    state: State = .cold,

    pub fn init(allocator: Allocator) SystemNotificationState {
        return .{ .allocator = allocator };
    }

    fn initialize(self: *SystemNotificationState) !void {
        switch (self.state) {
            .closed => return error.Closed,
            .open, .disabled => return,
            .cold => {},
        }
        const delegate = try native.Delegate.init(self.allocator) orelse {
            self.state = .{ .disabled = null };
            std.log.info("System notifications disabled outside an app bundle", .{});
            return;
        };
        errdefer delegate.deinit();
        const backend = native.Backend.init(delegate);
        errdefer backend.deinit();
        const worker = try Worker(native.Backend).init(self.allocator, backend);
        self.state = .{ .open = .{ .delegate = delegate, .worker = worker } };
    }

    /// Enqueue an owned copy. Use task.detach() for fire-and-forget posts.
    pub fn send(self: *SystemNotificationState, command: NotificationCommand) !NotificationTask {
        try self.initialize();
        return switch (self.state) {
            .disabled => .{},
            .open => |session| session.worker.enqueue(&command),
            else => unreachable,
        };
    }

    /// Installs the delegate synchronously. The callback is moved on success.
    pub fn onResponse(self: *SystemNotificationState, callback: ResponseCallback) !void {
        try self.initialize();
        switch (self.state) {
            .disabled => |*slot| {
                const previous = slot.*;
                slot.* = callback;
                if (previous) |old| old.deinit();
            },
            .open => |session| session.delegate.replace(callback),
            else => unreachable,
        }
    }

    /// Stop responses immediately and drain previously submitted commands on
    /// the serial queue. This consumes the session without blocking the UI.
    pub fn shutdown(self: *SystemNotificationState) NotificationTask {
        const old = self.state;
        self.state = .closed;
        switch (old) {
            .open => |session| {
                session.delegate.deinit();
                return session.worker.finish();
            },
            .disabled => |callback| if (callback) |owned| owned.deinit(),
            else => {},
        }
        return .{};
    }

    /// Detach cleanup. Use shutdown instead to observe allocator quiescence.
    pub fn deinit(self: *SystemNotificationState) void {
        var task = self.shutdown();
        task.detach();
    }
};

test "notification state is lazy, disabled commands complete immediately and closing is idempotent" {
    var state = SystemNotificationState.init(testing.allocator);
    try testing.expect(state.state == .cold);
    state.deinit();
    try testing.expectError(error.Closed, state.send(.{ .dismiss = .{} }));
    state.deinit();
    var disabled = SystemNotificationState{ .allocator = testing.allocator, .state = .{ .disabled = null } };
    defer disabled.deinit();
    var task = try disabled.send(.{ .dismiss = .newStatic("thread") });
    defer task.deinit();
    try testing.expect(task.isReady() and task.waitFor(.zero));
    task.wait();
}

// Only this in-process recorder is used for command tests. No test initializes
// UNUserNotificationCenter, installs a native delegate or requests permission.
const Recorder = struct {
    const Category = usize;
    const tag = "thread\x00enough bytes to exceed inline capacity";
    const title = "100% complete";
    const body = "50% done, %d and %% <b>";
    const escaped = "50%% done, %%d and %%%% <b>";
    const category_prefix = "gpui-system-notification-";
    const invalid = std.math.maxInt(usize);

    gate: ?*std.Io.Event = null,
    log: [512]u8 = undefined,
    len: usize = 0,
    authorization_count: usize = 0,
    created: usize = 0,
    released: usize = 0,
    published: usize = 0,
    publication_count: usize = 0,
    last_category: usize = invalid,
    fail_next_publication: bool = false,

    fn record(self: *@This(), event: u8) void {
        self.log[self.len] = event;
        self.len += 1;
    }

    fn authorize(self: *@This()) void {
        if (self.gate) |gate| gate.waitUncancelable(testing.io);
        self.authorization_count += 1;
    }

    fn makeCategory(self: *@This(), _: Allocator, identifier: []const u8, actions: []const Action) !Category {
        try testing.expect(actions.len != 0);
        try testing.expect(std.mem.startsWith(u8, identifier, category_prefix));
        self.created += 1;
        return std.fmt.parseInt(usize, identifier[category_prefix.len..], 10);
    }

    fn setCategories(self: *@This(), all: []const Category) !void {
        if (self.fail_next_publication) {
            self.fail_next_publication = false;
            return error.PublishFailed;
        }
        try testing.expectEqual(self.published + 1, all.len);
        for (0..all.len) |i| try testing.expect(std.mem.findScalar(usize, all, i) != null);
        self.published = all.len;
        self.publication_count += 1;
    }

    fn releaseCategory(self: *@This(), _: Category) void {
        self.released += 1;
    }

    fn show(self: *@This(), actual_tag: []const u8, actual_title: []const u8, actual_body: []const u8, category: ?[]const u8) !void {
        try testing.expectEqualStrings(tag, actual_tag);
        try testing.expectEqualStrings(title, actual_title);
        try testing.expectEqualStrings(escaped, actual_body);
        self.last_category = if (category) |id| try std.fmt.parseInt(usize, id[category_prefix.len..], 10) else invalid;
        self.record('s');
    }

    fn dismiss(self: *@This(), actual_tag: []const u8) !void {
        try testing.expectEqualStrings(tag, actual_tag);
        self.record('d');
    }

    fn deinit(self: *@This()) void {
        self.record('x');
    }

    fn message(a: Allocator, actions: []const Action) !NotificationCommand {
        return .{ .show = try Notification.init(a, tag, title, body, actions) };
    }
};

fn exerciseCategories(a: Allocator) !void {
    var recorder: Recorder = .{};
    defer std.debug.assert(recorder.created == recorder.released);
    var center: Center(RecordingBackend) = .{ .allocator = a, .backend = .{ .recorder = &recorder } };
    defer center.deinit();
    var first = try Action.init(a, "first button with a long identifier", "a long first button label for this action");
    defer first.deinit();
    var second = try Action.init(a, "second", "second button");
    defer second.deinit();
    var renamed = try Action.init(a, "second", "changed label");
    defer renamed.deinit();
    var dismiss = NotificationCommand{ .dismiss = try SharedString.init(a, Recorder.tag) };
    defer dismiss.deinit(a);
    try center.apply(&dismiss);
    try testing.expectEqual(@as(usize, 0), recorder.authorization_count);
    var copy = try dismiss.ownedCopy(a);
    defer copy.deinit(a);
    try testing.expect(copy.dismiss.eql(dismiss.dismiss));
    const cases = [_]struct { actions: []const Action, expected: usize }{
        .{ .actions = &.{}, .expected = Recorder.invalid },
        .{ .actions = &.{ first, second }, .expected = 0 },
        .{ .actions = &.{ second, first }, .expected = 1 },
        .{ .actions = &.{ first, second }, .expected = 0 },
        .{ .actions = &.{ first, renamed }, .expected = 2 },
    };
    for (cases) |case| {
        var original = try Recorder.message(a, case.actions);
        defer original.deinit(a);
        var command = try original.ownedCopy(a);
        defer command.deinit(a);
        try testing.expect(original.show.eql(command.show));
        try center.apply(&command);
        try testing.expectEqual(case.expected, recorder.last_category);
    }
    try testing.expectEqual(@as(usize, 1), recorder.authorization_count);
    try testing.expectEqual(@as(usize, 3), recorder.publication_count);
    try testing.expectEqualStrings("dsssss", recorder.log[0..recorder.len]);
}

test "notification categories deduplicate ordered actions, publish the union and unwind every allocation" {
    try testing.checkAllAllocationFailures(testing.allocator, exerciseCategories, .{});
}

test "notification category publication failure preserves the cache for a retry" {
    const a = testing.allocator;
    var recorder = Recorder{ .fail_next_publication = true };
    var center: Center(RecordingBackend) = .{ .allocator = a, .backend = .{ .recorder = &recorder } };
    defer center.deinit();
    var action = try Action.init(a, "open", "Open");
    defer action.deinit();
    var command = try Recorder.message(a, &.{action});
    defer command.deinit(a);
    try testing.expectError(error.PublishFailed, center.apply(&command));
    try testing.expectEqual(@as(usize, 1), recorder.released);
    try testing.expectEqual(@as(usize, 0), center.categories.count());
    try center.apply(&command);
    try testing.expectEqual(@as(usize, 0), recorder.last_category);
    try testing.expectEqual(@as(usize, 1), recorder.authorization_count);
}

const RecordingBackend = struct {
    const Category = Recorder.Category;
    recorder: *Recorder,

    fn authorize(self: @This()) void {
        self.recorder.authorize();
    }
    fn makeCategory(self: @This(), a: Allocator, id: []const u8, actions: []const Action) !Category {
        return self.recorder.makeCategory(a, id, actions);
    }
    fn setCategories(self: @This(), categories: []const Category) !void {
        try self.recorder.setCategories(categories);
    }
    fn releaseCategory(self: @This(), category: Category) void {
        self.recorder.releaseCategory(category);
    }
    fn show(self: @This(), tag: []const u8, title: []const u8, body: []const u8, category: ?[]const u8) !void {
        try self.recorder.show(tag, title, body, category);
    }
    fn dismiss(self: @This(), tag: []const u8) !void {
        try self.recorder.dismiss(tag);
    }
    fn deinit(self: @This()) void {
        self.recorder.deinit();
    }
};

test "notification queue is nonblocking, owns binary strings, preserves FIFO and drains detached work" {
    const a = testing.allocator;
    var gate: std.Io.Event = .unset;
    var recorder: Recorder = .{ .gate = &gate };
    const worker = try Worker(RecordingBackend).init(a, .{ .recorder = &recorder });
    var drain: ?NotificationTask = null;
    defer {
        gate.set(testing.io);
        var cleanup = drain orelse worker.finish();
        cleanup.wait();
        cleanup.deinit();
    }

    var expected: [128]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(0xc014e3);
    const random = prng.random();
    var retained: [expected.len]NotificationTask = @splat(.{});
    defer for (&retained) |*completion| completion.deinit();
    {
        // Nothing may refer to this arena once the worker is unblocked.
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const tmp = arena.allocator();
        const action = try Action.init(tmp, "very long id for a button on this notification", "reply");
        const show = try Recorder.message(tmp, &.{action});
        const dismiss = NotificationCommand{ .dismiss = try SharedString.init(tmp, Recorder.tag) };
        for (&expected, &retained, 0..) |*event, *completion, i| {
            const post = switch (i) {
                0, 2 => true,
                1 => false,
                else => random.boolean(),
            };
            event.* = if (post) 's' else 'd';
            completion.* = try worker.enqueue(if (post) &show else &dismiss);
            try testing.expect(!completion.isReady());
            try testing.expect(!completion.waitFor(.zero));
            if (random.boolean()) completion.detach();
        }
    }
    drain = worker.finish();
    try testing.expect(!drain.?.isReady());
    gate.set(testing.io);
    try testing.expect(drain.?.waitFor(.fromSeconds(10)));
    for (&retained) |*completion| try testing.expect(completion.isReady());
    try testing.expectEqualStrings(&expected, recorder.log[0..expected.len]);
    try testing.expectEqual(@as(usize, expected.len + 1), recorder.len);
    try testing.expectEqual(@as(u8, 'x'), recorder.log[expected.len]);
    try testing.expectEqual(@as(usize, 1), recorder.authorization_count);
    try testing.expectEqual(@as(usize, 1), recorder.created);
    try testing.expectEqual(recorder.created, recorder.released);
}
