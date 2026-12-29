//! OS services isolated to a single test platform.
const std = @import("std");
const Allocator = std.mem.Allocator;
const p = @import("../platform.zig");
const t = p.types;
const SharedString = @import("../shared_string.zig").SharedString;
const scheduler = @import("../scheduler.zig");
const Foreground = @import("../executor.zig").ForegroundExecutor;
const String = []const u8;
pub const Identity = struct {
    identifier: SharedString,
    name: SharedString,
    fn deinit(self: *Identity) void {
        self.identifier.deinit();
        self.name.deinit();
    }
};

pub const Notifications = struct {
    identity: ?Identity = null,
    shown: std.ArrayList(t.SystemNotification) = .empty,
    delivered: std.ArrayList(t.SystemNotification) = .empty,
    dismissed: std.ArrayList(SharedString) = .empty,
    response: p.Slot(p.NotificationCallback) = .{},

    pub fn deinit(self: *Notifications, a: Allocator) void {
        if (self.identity) |*id| id.deinit();
        for (self.shown.items) |*item| item.deinit(a);
        for (self.delivered.items) |*item| item.deinit(a);
        for (self.dismissed.items) |*item| item.deinit();
        self.shown.deinit(a);
        self.delivered.deinit(a);
        self.dismissed.deinit(a);
        self.response.deinit();
    }
    pub fn setIdentity(self: *Notifications, a: Allocator, id: String, name: String) !void {
        var identifier = try SharedString.init(a, id);
        errdefer identifier.deinit();
        const text = try SharedString.init(a, name);
        if (self.identity) |*prev| prev.deinit();
        self.identity = .{ .identifier = identifier, .name = text };
    }
    pub fn show(self: *Notifications, a: Allocator, item: t.SystemNotification) !void {
        if (self.identity == null) return;
        try self.shown.ensureUnusedCapacity(a, 1);
        try self.delivered.ensureUnusedCapacity(a, 1);
        var history = try item.clone(a);
        errdefer history.deinit(a);
        const current = try item.clone(a);
        for (self.delivered.items) |*old| {
            if (!old.tag.eql(item.tag)) continue;
            old.deinit(a);
            old.* = current;
            break;
        } else self.delivered.appendAssumeCapacity(current);
        self.shown.appendAssumeCapacity(history);
    }
    pub fn dismiss(self: *Notifications, a: Allocator, tag: String) !void {
        try self.dismissed.ensureUnusedCapacity(a, 1);
        const key = try SharedString.init(a, tag);
        for (self.delivered.items, 0..) |*old, i| {
            if (!old.tag.eql(key)) continue;
            var gone = self.delivered.orderedRemove(i);
            gone.deinit(a);
            break;
        }
        self.dismissed.appendAssumeCapacity(key);
    }
};

/// This count can outlive the test platform, e.g. when a guard is moved
/// into a background task. It is independent of the foreground executor.
pub const Activity = struct {
    allocator: Allocator,
    refs: std.atomic.Value(usize) = .init(1),
    count: std.atomic.Value(usize) = .init(0),
    delay: std.Io.Duration = .zero,
    fail: bool = false,

    pub fn init(a: Allocator) !*Activity {
        const self = try a.create(Activity);
        self.* = .{ .allocator = a };
        return self;
    }
    fn retain(self: *Activity) *Activity {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }
    pub fn release(self: *Activity) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) self.allocator.destroy(self);
    }
    fn end(raw: *anyopaque) void {
        const self: *Activity = @ptrCast(@alignCast(raw));
        _ = self.count.fetchSub(1, .seq_cst);
        self.release();
    }
    fn acquire(self: *Activity, fail: bool) p.ActivityTask.Output {
        if (fail) return .{ .failure = error.IdleSleepPreventionFailed };
        _ = self.count.fetchAdd(1, .seq_cst);
        return .{ .success = .init(self.retain(), end) };
    }
    pub fn prevent(self: *Activity, foreground: Foreground) !p.ActivityTask {
        if (self.delay.nanoseconds <= 0) return .ready(self.acquire(self.fail));
        const timer = try foreground.asRef().timer(self.delay);
        var wait = Wait{ .owner = self.retain(), .fail = self.fail, .timer = timer };
        errdefer wait.deinit();
        return foreground.spawn(wait);
    }
    const Wait = struct {
        pub const Output = p.ActivityTask.Output;
        owner: *Activity,
        fail: bool,
        timer: scheduler.Timer,
        pub fn poll(self: *Wait, w: scheduler.Waker) scheduler.Poll(Output) {
            if (self.timer.poll(w) == .pending) return .pending;
            return .{ .ready = self.owner.acquire(self.fail) };
        }
        pub fn deinit(self: *Wait) void {
            self.timer.deinit();
            self.owner.release();
        }
    };
};

pub const MemoryStore = struct {
    map: std.StringHashMapUnmanaged(p.Credentials) = .empty,
    pub fn deinit(self: *MemoryStore, a: Allocator) void {
        var iter = self.map.iterator();
        while (iter.next()) |entry| {
            a.free(entry.key_ptr.*);
            entry.value_ptr.deinit();
        }
        self.map.deinit(a);
    }

    pub fn write(self: *MemoryStore, a: Allocator, key: String, user: String, bytes: String) !void {
        var value = try p.Credentials.init(a, user, bytes);
        errdefer value.deinit();
        if (self.map.getPtr(key)) |prev| {
            prev.deinit();
            prev.* = value;
        } else {
            const name = try a.dupe(u8, key);
            errdefer a.free(name);
            try self.map.put(a, name, value);
        }
    }
    pub fn read(self: *MemoryStore, a: Allocator, key: String) !?p.Credentials {
        const value = self.map.get(key) orelse return null;
        return try p.Credentials.init(a, value.username, value.password);
    }
    pub fn remove(self: *MemoryStore, a: Allocator, key: String) void {
        if (self.map.fetchRemove(key)) |entry| {
            a.free(entry.key);
            p.discard(entry.value);
        }
    }
};
