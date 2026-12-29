//! Slot ownership and sparse lanes. Zig rewrite under Apache-2.0 of
//! crates/gpui/src/window/frame_records.rs (zed-industries/gpui 8033604e6b36).
const std = @import("std");
const Allocator = std.mem.Allocator;
const element = @import("../element.zig");
const Id = element.FrameRecordId;
const Node = @import("../key_dispatch.zig").DispatchNodeId;
const scene = @import("../scene.zig");
const focus = @import("../focus.zig");
const style = @import("../style.zig");
const g = @import("../geometry.zig");
const drop = @import("../element/common.zig").drop;

pub const DeferredDrawId = enum(u64) { _ };

/// Window invalidation coalesces updates until the next draw. Read the
/// scheduler clock once, when the first invalidation arrives.
pub const FrameDirtyAccumulator = struct {
    dirty_at: ?std.Io.Timestamp = null,
    invalidations: u64 = 0,

    pub fn record(self: *@This(), clock: anytype) std.Io.Timestamp {
        if (self.dirty_at == null) self.dirty_at = clock.now();
        self.invalidations += 1;
        return self.dirty_at.?;
    }
    pub fn take(self: *@This()) @This() {
        const result = self.*;
        self.* = .{};
        return result;
    }
};
pub const Child = struct { record: Id, offset: u32 };
pub const WindowControlArea = enum { drag, close, max, min };
pub const WindowControlHitbox = struct { area: WindowControlArea, hitbox_id: scene.HitboxId };
pub const CursorStyleRequest = struct { hitbox_id: ?scene.HitboxId, style: style.CursorStyle };
pub const GroupState = struct { depth: u32, contains_mouse: bool };
pub const NativeHitbox = struct { id: scene.NativeViewId, index: usize };
pub const DebugBounds = struct {
    selector: []const u8,
    bounds: g.Bounds(g.Pixels),
    pub fn deinit(self: *@This(), a: Allocator) void {
        a.free(self.selector);
    }
};

/// A collected selector table can outlive the records that supplied it.
pub const DebugBoundsMap = struct {
    const Rect = g.Bounds(g.Pixels);
    map: std.StringHashMapUnmanaged(Rect) = .empty,

    pub fn get(self: *const @This(), selector: []const u8) ?Rect {
        return self.map.get(selector);
    }
    pub fn put(self: *@This(), a: Allocator, selector: []const u8, bounds: Rect) !void {
        if (self.map.getPtr(selector)) |dest| {
            dest.* = bounds;
            return;
        }
        const key = try a.dupe(u8, selector);
        errdefer a.free(key);
        try self.map.putNoClobber(a, key, bounds);
    }
    pub fn clear(self: *@This(), a: Allocator) void {
        var it = self.map.keyIterator();
        while (it.next()) |key| a.free(key.*);
        self.map.clearRetainingCapacity();
    }
    pub fn deinit(self: *@This(), a: Allocator) void {
        self.clear(a);
        self.map.deinit(a);
    }
};

/// Slot indices are one-based. A generation is never issued twice at a
/// given index, even if a slot survives 2^32 insertions.
pub fn Slots(comptime Key: type, comptime T: type) type {
    return struct {
        const Self = @This();
        const Slot = struct { generation: u32 = 1, next: u32 = 0, value: ?T = null };
        slots: std.ArrayList(Slot) = .empty,
        free: u32 = 0,
        count: usize = 0,

        pub fn deinit(self: *Self, a: Allocator) void {
            for (self.slots.items) |*s| drop(a, &s.value);
            self.slots.deinit(a);
        }

        pub fn reserve(self: *Self, a: Allocator) !void {
            if (self.free != 0) return;
            if (self.slots.items.len == std.math.maxInt(u32)) return error.OutOfMemory;
            try self.slots.ensureUnusedCapacity(a, 1);
        }

        pub fn insertReserved(self: *Self, value: T) Key {
            if (self.free == 0) {
                self.slots.appendAssumeCapacity(.{});
                self.free = @intCast(self.slots.items.len);
            }
            const ix = self.free;
            const slot = &self.slots.items[ix - 1];
            self.free = slot.next;
            slot.value = value;
            self.count += 1;
            return @fromBackingInt((@as(u64, slot.generation) << 32) | ix);
        }

        fn find(self: *const Self, id: Key) ?*Slot {
            const bits = @backingInt(id);
            const ix: u32 = @truncate(bits);
            if (ix == 0 or ix > self.slots.items.len) return null;
            const slot = &self.slots.items[ix - 1];
            if (slot.generation != bits >> 32 or slot.value == null) return null;
            return slot;
        }

        pub fn get(self: *const Self, id: Key) ?*const T {
            return &(self.find(id) orelse return null).value.?;
        }

        pub fn getMut(self: *Self, id: Key) ?*T {
            return &(self.find(id) orelse return null).value.?;
        }

        pub fn remove(self: *Self, id: Key) ?T {
            const s = self.find(id) orelse return null;
            const value = s.value.?;
            s.value = null;
            if (s.generation != std.math.maxInt(u32)) {
                s.generation += 1;
                s.next = self.free;
                self.free = @truncate(@backingInt(id));
            }
            self.count -= 1;
            return value;
        }

        /// Invalidate outstanding handles without allocating fresh slots.
        pub fn discardExcept(self: *Self, a: Allocator, keep: ?Key) void {
            for (self.slots.items, 1..) |*slot, index| {
                if (slot.value == null) continue;
                const id: Key = @fromBackingInt((@as(u64, slot.generation) << 32) | index);
                if (keep == id) continue;
                var owned = self.remove(id).?;
                drop(a, &owned);
            }
        }
    };
}

/// Temporarily moves a payload into a callback. Restore and set consume
/// their argument, including when a reentrant callback populated the slot.
pub fn CheckoutSlot(comptime T: type) type {
    return struct {
        const Self = @This();
        value: ?T = null,

        pub fn isPresent(self: *const Self) bool {
            return self.value != null;
        }
        pub fn checkout(self: *Self) ?T {
            const v = self.value;
            self.value = null;
            return v;
        }
        pub fn restore(self: *Self, a: Allocator, value: T) void {
            if (self.value == null) {
                self.value = value;
            } else {
                var stale = value;
                drop(a, &stale);
            }
        }
        pub fn set(self: *Self, a: Allocator, value: T) void {
            self.deinit(a);
            self.value = value;
        }
        pub fn deinit(self: *Self, a: Allocator) void {
            drop(a, &self.value);
            self.value = null;
        }
    };
}

/// UI-thread shared ownership. A listener may outlive its originating
/// record. A tooltip snapshot may likewise outlive an entire frame.
pub fn Shared(comptime T: type) type {
    return struct {
        const Self = @This();
        const Cell = struct { allocator: Allocator, refs: usize = 1, value: T };
        cell: *Cell,

        pub fn init(a: Allocator, value: T) !Self {
            const cell = try a.create(Cell);
            cell.* = .{ .allocator = a, .value = value };
            return .{ .cell = cell };
        }
        pub fn clone(self: Self) Self {
            self.cell.refs += 1;
            return self;
        }
        pub fn get(self: Self) *T {
            return &self.cell.value;
        }
        pub fn deinit(self: *Self) void {
            self.cell.refs -= 1;
            if (self.cell.refs == 0) {
                const a = self.cell.allocator;
                drop(a, &self.cell.value);
                a.destroy(self.cell);
            }
            self.* = undefined;
        }
    };
}

pub const GroupHitbox = Shared(scene.HitboxId);
pub const OuterGroupBinding = struct {
    name: @import("../shared_string.zig").SharedString,
    hitbox: ?GroupHitbox = null,
    ancestor_levels: u32 = std.math.maxInt(u32),
    was_containing_mouse: bool = false,
    was_hovered: bool = false,
    pub fn deinit(self: *@This()) void {
        self.name.deinit();
        if (self.hitbox) |*h| h.deinit();
    }
};

/// The map has no entry for an empty lane. Common one- and two-item lanes
/// fit inside the map value, so a hash table resize moves their storage.
pub fn Sparse(comptime T: type, comptime n: usize) type {
    return struct {
        const Self = @This();
        pub const Item = T;
        pub const Entry = struct {
            after_child: u32,
            value: T,
            fn destroy(self: *Entry, a: Allocator) void {
                if (T == focus.TabStopOperation) {
                    if (self.value == .insert) self.value.insert.deinit();
                } else drop(a, &self.value);
            }
        };
        const List = struct {
            small: [n]Entry = undefined,
            len: usize = 0,
            spill: std.ArrayList(Entry) = .empty,
            fn items(self: *List) []Entry {
                return if (self.spill.capacity != 0) self.spill.items else self.small[0..self.len];
            }
            fn append(self: *List, a: Allocator, item: Entry) !void {
                if (self.spill.capacity == 0) {
                    if (self.len < n) {
                        self.small[self.len] = item;
                        self.len += 1;
                        return;
                    }
                    try self.spill.ensureTotalCapacity(a, n + 1);
                    self.spill.appendSliceAssumeCapacity(&self.small);
                }
                try self.spill.append(a, item);
            }
            fn truncate(self: *List, a: Allocator, len: usize) void {
                for (self.items()[len..]) |*item| item.destroy(a);
                if (self.spill.capacity == 0) self.len = len else self.spill.items.len = len;
            }
            fn deinit(self: *List, a: Allocator) void {
                self.truncate(a, 0);
                self.spill.deinit(a);
            }
        };
        map: std.AutoHashMapUnmanaged(Id, List) = .empty,

        pub fn deinit(self: *Self, a: Allocator) void {
            var it = self.map.valueIterator();
            while (it.next()) |list| list.deinit(a);
            self.map.deinit(a);
        }
        pub fn entries(self: *const Self, id: Id) []const Entry {
            return if (self.map.getPtr(id)) |list| list.items() else &.{};
        }
        pub fn at(self: *Self, id: Id, ix: usize) ?*T {
            const list = self.map.getPtr(id) orelse return null;
            if (ix >= list.items().len) return null;
            return &list.items()[ix].value;
        }
        pub fn append(self: *Self, a: Allocator, id: Id, after: usize, value: T) !void {
            const index = std.math.cast(u32, after) orelse return error.OutOfMemory;
            const pair = try self.map.getOrPut(a, id);
            if (!pair.found_existing) pair.value_ptr.* = .{};
            errdefer if (!pair.found_existing) {
                _ = self.map.remove(id);
            };
            try pair.value_ptr.append(a, .{ .after_child = index, .value = value });
        }
        pub fn truncate(self: *Self, a: Allocator, id: Id, len: usize) void {
            const list = self.map.getPtr(id) orelse return;
            if (len == 0) {
                list.deinit(a);
                _ = self.map.remove(id);
            } else list.truncate(a, len);
        }
    };
}

/// The ElementStates journal owns state rollback. These other resources
/// belong to the dispatch tree, deferred draw store and layout engine.
pub const FreedRecords = struct {
    dispatch_nodes: std.ArrayList(Node) = .empty,
    cleared_paint_dispatch_nodes: std.ArrayList(Node) = .empty,
    deferred_draws: std.ArrayList(DeferredDrawId) = .empty,
    layout_scopes: std.ArrayList(u64) = .empty,

    pub fn clear(self: *@This()) void {
        inline for (@typeInfo(@This()).@"struct".field_names) |name| @field(self, name).clearRetainingCapacity();
    }
    pub fn deinit(self: *@This(), a: Allocator) void {
        inline for (@typeInfo(@This()).@"struct".field_names) |name| @field(self, name).deinit(a);
        self.* = .{};
    }
};

pub const FrameRecordsCheckpoint = struct {
    record: Id,
    generation: u64,
    depth: usize,
    tx_depth: usize,
    hitboxes: usize,
    dispatch_nodes: usize,
    prepaint_children: usize,
    tooltip_requests: usize,
    deferred_draws: usize,
    native_view_hitboxes: usize,
    allocated_in_tx: usize,
    reused_in_tx: usize,
};
