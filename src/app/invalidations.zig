//! GPUI app.rs and window.rs dependency invalidation, Apache-2.0.
//! Registrations borrow pinned windows. Publishing a new set either succeeds
//! in full or leaves every prior subscription intact.
const std = @import("std");
const entity = @import("../entity.zig");
const Allocator = std.mem.Allocator;
const Id = entity.EntityId;

pub const WindowInvalidator = struct {
    context: *anyopaque,
    invalidate: *const fn (*anyopaque, Id) void,
    // A null predicate is an idle non-window consumer.
    not_drawing: ?*const fn (*anyopaque) bool = null,
    tracked: entity.EntitySet = .empty,
};

pub const Dependencies = struct {
    const Reader = struct { target: *WindowInvalidator, serial: u64 };
    const List = std.ArrayList(Reader);
    serial: u64 = 0,
    entries: std.AutoHashMapUnmanaged(Id, List) = .empty,

    pub fn deinit(self: *Dependencies, a: Allocator) void {
        std.debug.assert(self.entries.count() == 0);
        self.entries.deinit(a);
    }

    fn remove(self: *Dependencies, a: Allocator, target: *WindowInvalidator, id: Id) void {
        const list = self.entries.getPtr(id) orelse unreachable;
        for (list.items, 0..) |item, i| {
            if (item.target != target) continue;
            _ = list.orderedRemove(i);
            if (list.items.len == 0) {
                list.deinit(a);
                _ = self.entries.remove(id);
            }
            return;
        }
        unreachable;
    }

    /// Retire both sides of the many-to-many association before an entity
    /// release observer can issue another notification or close a window.
    pub fn release(self: *Dependencies, a: Allocator, id: Id) void {
        const entry = self.entries.fetchRemove(id) orelse return;
        var list = entry.value;
        defer list.deinit(a);
        for (list.items) |reader| _ = reader.target.tracked.remove(id);
    }

    pub fn detach(self: *Dependencies, a: Allocator, target: *WindowInvalidator) void {
        var it = target.tracked.keyIterator();
        while (it.next()) |id| self.remove(a, target, id.*);
        target.tracked.deinit(a);
        target.tracked = .empty;
    }

    /// Consume next only on success. Preflight each newly subscribed list.
    pub fn replace(self: *Dependencies, a: Allocator, target: *WindowInvalidator, next: *entity.EntitySet) !void {
        errdefer {
            var rollback = next.keyIterator();
            while (rollback.next()) |id| {
                const list = self.entries.getPtr(id.*) orelse continue;
                if (list.items.len != 0) continue;
                list.deinit(a);
                _ = self.entries.remove(id.*);
            }
        }
        var it = next.keyIterator();
        while (it.next()) |id| {
            if (target.tracked.contains(id.*)) continue;
            const entry = try self.entries.getOrPut(a, id.*);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try entry.value_ptr.ensureUnusedCapacity(a, 1);
        }
        var prior = target.tracked.keyIterator();
        while (prior.next()) |id| if (!next.contains(id.*)) self.remove(a, target, id.*);
        it = next.keyIterator();
        while (it.next()) |id| {
            if (target.tracked.contains(id.*)) continue;
            self.serial += 1;
            self.entries.getPtr(id.*).?.appendAssumeCapacity(.{ .target = target, .serial = self.serial });
        }
        target.tracked.deinit(a);
        target.tracked = next.*;
        next.* = .empty;
    }

    /// A tracked notification reaches observers if at least one reader is
    /// idle. During a draw, only record the entity for the next draw. If no
    /// window has ever read the entity the ordinary observer path still runs.
    pub fn shouldNotify(self: *const Dependencies, id: Id) bool {
        const list = self.entries.get(id) orelse return true;
        for (list.items) |reader| {
            const idle = reader.target.not_drawing orelse return true;
            if (idle(reader.target.context)) return true;
        }
        return list.items.len == 0;
    }

    /// A platform wake can close a window or publish a new dependency set.
    /// Reacquire each ordered list after the callback, without keeping a
    /// pointer into the old table. This also excludes new subscriptions.
    pub fn notify(self: *const Dependencies, id: Id) void {
        const end = self.serial;
        var last: u64 = 0;
        var index: usize = 0;
        while (self.entries.get(id)) |list| {
            while (index != 0 and (index > list.items.len or list.items[index - 1].serial > last)) index -= 1;
            while (index < list.items.len and list.items[index].serial <= last) index += 1;
            if (index == list.items.len) return;
            const reader = list.items[index];
            if (reader.serial > end) return;
            index += 1;
            last = reader.serial;
            reader.target.invalidate(reader.target.context, id);
        }
    }
};
