const std = @import("std");
const App = @import("../app.zig").App;
const ptr = @import("../window_pointer.zig");
const tooltip = @import("tooltip.zig");
const Allocator = std.mem.Allocator;

/// A retained group binding may be rebound to the current ancestor's hitbox
/// when the window replays a cached child.
pub const GroupHitbox = struct {
    link: @import("../frame_records.zig").GroupHitbox,

    pub fn init(a: Allocator, id: ptr.HitboxId) !GroupHitbox {
        return .{ .link = try .init(a, id) };
    }
    pub fn clone(self: GroupHitbox) GroupHitbox {
        return .{ .link = self.link.clone() };
    }
    pub fn deinit(self: *GroupHitbox) void {
        self.link.deinit();
    }
    pub fn rebind(self: GroupHitbox, id: ptr.HitboxId) void {
        self.link.get().* = id;
    }
    pub fn idValue(self: GroupHitbox) ptr.HitboxId {
        return self.link.get().*;
    }
    pub fn isHovered(self: GroupHitbox, pointer: *ptr.WindowPointer) bool {
        return self.link.get().*.isHovered(pointer);
    }
};

pub const Group = struct {
    name: []const u8,
    hitbox: GroupHitbox,
    depth: usize,
    contains_mouse: bool,
    prepaint: bool,
};

/// Per-window group stack and tooltip deadlines. Callback errors from
/// infallible platform entry points are surfaced by checkCallbacks().
pub fn InteractionContext(comptime W: type) type {
    return struct {
        const Self = @This();
        allocator: Allocator,
        groups: std.ArrayList(Group) = .empty,
        tooltips: tooltip.Timers(W) = .{},
        callback_error: ?anyerror = null,
        debug_depth: usize = 0,

        pub fn init(a: Allocator) Self {
            return .{ .allocator = a };
        }
        pub fn deinit(self: *Self) void {
            self.tooltips.deinit();
            while (self.groups.items.len > 0) self.popGroup();
            self.groups.deinit(self.allocator);
            self.* = undefined;
        }
        pub fn report(self: *Self, err: anyerror) void {
            if (self.callback_error == null) self.callback_error = err;
        }
        pub fn checkCallbacks(self: *Self) !void {
            const err = self.callback_error orelse return;
            self.callback_error = null;
            return err;
        }
        pub fn pollTooltips(self: *Self, window: *W, cx: *App, now: std.Io.Timestamp) !void {
            try self.tooltips.poll(window, cx, now);
        }
        pub fn nextTooltipDeadline(self: *const Self) ?std.Io.Timestamp {
            return self.tooltips.next();
        }
        pub fn pushGroup(self: *Self, window: *W, name: []const u8, hitbox: ptr.Hitbox, prepaint: bool) !void {
            try self.groups.ensureUnusedCapacity(self.allocator, 1);
            self.groups.appendAssumeCapacity(.{
                .name = name,
                .hitbox = try .init(self.allocator, hitbox.id),
                .depth = if (comptime std.meta.hasFn(W, "recordDepth")) window.recordDepth() else 0,
                .contains_mouse = hitbox.contains(window.pointer.mousePosition()),
                .prepaint = prepaint,
            });
        }
        pub fn popGroup(self: *Self) void {
            var item = self.groups.pop().?;
            item.hitbox.deinit();
        }
        pub fn currentGroup(self: *const Self, name: []const u8, prepaint: bool) ?Group {
            var index = self.groups.items.len;
            while (index > 0) {
                index -= 1;
                const item = self.groups.items[index];
                if (item.prepaint == prepaint and std.mem.eql(u8, item.name, name)) return item;
            }
            return null;
        }
        /// Returns a borrowed handle. Retain with clone() in a listener.
        pub fn groupHitbox(self: *Self, name: []const u8, window: *W) !?GroupHitbox {
            const group = self.currentGroup(name, false) orelse {
                if (comptime std.meta.hasFn(W, "recordMissingOuterGroup")) try window.recordMissingOuterGroup(name);
                return null;
            };
            if (comptime std.meta.hasFn(W, "bindOuterGroup")) {
                if (window.recordDepth() > group.depth) return try window.bindOuterGroup(group);
            }
            return group.hitbox;
        }
    };
}
