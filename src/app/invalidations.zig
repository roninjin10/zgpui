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
    tracked: entity.EntitySet = .empty,
};

pub const Dependencies = struct {
    const List = std.ArrayList(*WindowInvalidator);
    entries: std.AutoHashMapUnmanaged(Id, List) = .empty,

    pub fn deinit(self: *Dependencies, a: Allocator) void {
        std.debug.assert(self.entries.count() == 0);
        self.entries.deinit(a);
    }

    fn remove(self: *Dependencies, a: Allocator, target: *WindowInvalidator, id: Id) void {
        const list = self.entries.getPtr(id) orelse unreachable;
        for (list.items, 0..) |item, i| {
            if (item != target) continue;
            _ = list.swapRemove(i);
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
        for (list.items) |window| _ = window.tracked.remove(id);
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
            if (!target.tracked.contains(id.*)) self.entries.getPtr(id.*).?.appendAssumeCapacity(target);
        }
        target.tracked.deinit(a);
        target.tracked = next.*;
        next.* = .empty;
    }

    /// Invalidation only marks the window dirty. User callbacks execute later
    /// in the effect queue and cannot re-enter this traversal.
    pub fn notify(self: *const Dependencies, id: Id) void {
        const list = self.entries.get(id) orelse return;
        for (list.items) |target| target.invalidate(target.context, id);
    }
};
