//! Tab paths compare lexicographically, then by insertion order.
//! Insertion is cheap. Sort only when navigation actually needs the order.
const std = @import("std");
const focus = @import("../focus.zig");
const FocusId = focus.FocusId;
const FocusHandle = focus.FocusHandle;
const Allocator = std.mem.Allocator;

pub const TabStopOperation = union(enum) {
    insert: FocusHandle,
    group: isize,
    group_end,
};

const Node = struct {
    path: []const isize,
    insertion: usize,
    tab_stop: bool,

    fn before(_: void, left: Node, right: Node) bool {
        const order = std.mem.order(isize, left.path, right.path);
        return if (order == .eq) left.insertion < right.insertion else order == .lt;
    }
};

pub const TabStopSnapshot = union(enum) {
    insert: struct { focus_index: ?usize, tab_index: isize, tab_stop: bool },
    group: isize,
    group_end,
};

pub const TabStopMap = struct {
    allocator: Allocator,
    path: std.ArrayList(isize) = .empty,
    history: std.ArrayList(TabStopOperation) = .empty,
    nodes: std.ArrayList(Node) = .empty,
    by_id: std.AutoHashMapUnmanaged(FocusId, usize) = .empty,
    sorted: bool = false,

    pub fn init(allocator: Allocator) TabStopMap {
        return .{ .allocator = allocator };
    }

    pub fn clear(self: *TabStopMap) void {
        for (self.history.items) |*op| if (op.* == .insert) op.insert.deinit();
        self.history.clearRetainingCapacity();
        for (self.nodes.items) |node| self.allocator.free(node.path);
        self.nodes.clearRetainingCapacity();
        self.path.clearRetainingCapacity();
        self.by_id.clearRetainingCapacity();
        self.sorted = false;
    }

    pub fn deinit(self: *TabStopMap) void {
        self.clear();
        self.history.deinit(self.allocator);
        self.path.deinit(self.allocator);
        self.nodes.deinit(self.allocator);
        self.by_id.deinit(self.allocator);
        self.* = undefined;
    }

    /// Borrow a handle and save its tab settings at insertion time. Later
    /// changes affect new insertions without rewriting this frame's order.
    pub fn insert(self: *TabStopMap, handle: FocusHandle) !void {
        const a = self.allocator;
        try self.history.ensureUnusedCapacity(a, 1);
        const previous = self.by_id.get(handle.id);
        if (previous == null) try self.nodes.ensureUnusedCapacity(a, 1);
        const path = try a.alloc(isize, self.path.items.len + 1);
        errdefer a.free(path);
        @memcpy(path[0..self.path.items.len], self.path.items);
        path[path.len - 1] = handle.tab_index;
        // Several elements can track one handle. Keep every operation for
        // subtree replay, but only the latest position for navigation.
        const node = Node{ .path = path, .insertion = self.history.items.len, .tab_stop = handle.tab_stop };
        if (previous) |index| {
            a.free(self.nodes.items[index].path);
            self.nodes.items[index] = node;
        } else {
            try self.by_id.put(a, handle.id, self.nodes.items.len);
            self.nodes.appendAssumeCapacity(node);
        }
        var retained = handle.clone();
        retained.tab_stop = handle.tab_stop;
        retained.tab_index = handle.tab_index;
        self.history.appendAssumeCapacity(.{ .insert = retained });
        self.sorted = false;
    }

    pub fn beginGroup(self: *TabStopMap, index: isize) !void {
        try self.history.ensureUnusedCapacity(self.allocator, 1);
        try self.path.append(self.allocator, index);
        self.history.appendAssumeCapacity(.{ .group = index });
    }

    pub fn endGroup(self: *TabStopMap) !void {
        try self.history.append(self.allocator, .group_end);
        _ = self.path.pop();
    }

    /// Borrow recorded operations until mutation, e.g. to replay a cached subtree.
    pub fn operations(self: *const TabStopMap) []const TabStopOperation {
        return self.history.items;
    }

    /// Structural replay trace independent of the live registry's IDs.
    /// The caller maps each focus ID to its canonical index and owns the slice.
    pub fn snapshot(self: *const TabStopMap, allocator: Allocator, context: anytype, comptime focusIndex: anytype) ![]TabStopSnapshot {
        const trace = try allocator.alloc(TabStopSnapshot, self.history.items.len);
        for (trace, self.history.items) |*item, op| item.* = switch (op) {
            .group => |index| .{ .group = index },
            .group_end => .group_end,
            .insert => |handle| .{ .insert = .{
                .focus_index = focusIndex(context, handle.id),
                .tab_index = handle.tab_index,
                .tab_stop = handle.tab_stop,
            } },
        };
        return trace;
    }

    pub fn apply(self: *TabStopMap, operation: TabStopOperation) !void {
        switch (operation) {
            .insert => |handle| {
                var current = handle.clone();
                defer current.deinit();
                try self.insert(current);
            },
            .group => |index| try self.beginGroup(index),
            .group_end => try self.endGroup(),
        }
    }

    pub fn tabStopCount(self: *const TabStopMap) usize {
        var count: usize = 0;
        for (self.nodes.items) |node| count += @intFromBool(node.tab_stop);
        return count;
    }

    fn ensureSorted(self: *TabStopMap) void {
        if (self.sorted) return;
        std.mem.sortUnstable(Node, self.nodes.items, {}, Node.before);
        for (self.nodes.items, 0..) |node, i| {
            const id = self.history.items[node.insertion].insert.id;
            self.by_id.getPtr(id).?.* = i;
        }
        self.sorted = true;
    }

    /// Next enabled stop, wrapping at the end. Caller owns the handle.
    pub fn next(self: *TabStopMap, focused: ?FocusId) ?FocusHandle {
        return self.move(focused, false);
    }
    /// Previous enabled stop, wrapping at the start. Caller owns the handle.
    pub fn prev(self: *TabStopMap, focused: ?FocusId) ?FocusHandle {
        return self.move(focused, true);
    }

    fn move(self: *TabStopMap, focused: ?FocusId, reverse: bool) ?FocusHandle {
        self.ensureSorted();
        const nodes = self.nodes.items;
        if (nodes.len == 0) return null;
        const start = if (focused) |id| self.by_id.get(id) else null;
        var i = start orelse if (reverse) @as(usize, 0) else nodes.len - 1;
        for (0..nodes.len) |_| {
            if (reverse) {
                i = if (i == 0) nodes.len - 1 else i - 1;
            } else i = if (i + 1 == nodes.len) 0 else i + 1;
            const node = nodes[i];
            if (node.tab_stop) return self.history.items[node.insertion].insert.clone();
        }
        return null;
    }
};

const testing = std.testing;
const alloc = testing.allocator;

fn expectOrder(tabs: *TabStopMap, expected: []const FocusId) !void {
    try testing.expectEqual(expected.len, tabs.tabStopCount());
    for ([_]bool{ false, true }) |reverse| {
        var current: ?FocusId = null;
        for (0..expected.len + 1) |i| {
            var item = (if (reverse) tabs.prev(current) else tabs.next(current)).?;
            defer item.deinit();
            const offset = i % expected.len;
            try testing.expectEqual(expected[if (reverse) expected.len - 1 - offset else offset], item.id);
            current = item.id;
        }
    }
}

test "tab order sorts lazily, wraps and skips disabled nodes even when focused" {
    var reg = try focus.FocusRegistry.init(alloc, testing.io);
    defer reg.deinit();
    var tabs = TabStopMap.init(alloc);
    defer tabs.deinit();
    try testing.expect(tabs.next(null) == null and tabs.prev(null) == null);
    var ids: [7]FocusId = undefined;
    for ([_]isize{ 0, 1, 1, 0, 2, 0, 2 }, 0..) |index, i| {
        var handle = (try reg.allocate()).tabIndex(index).tabStop(i != 3 and i != 4);
        defer handle.deinit();
        ids[i] = handle.id;
        try tabs.insert(handle);
        var first = tabs.next(null).?;
        defer first.deinit();
        try testing.expectEqual(ids[0], first.id);
    }
    try expectOrder(&tabs, &.{ ids[0], ids[5], ids[1], ids[2], ids[6] });
    var from_disabled = tabs.next(ids[3]).?;
    defer from_disabled.deinit();
    try testing.expectEqual(ids[5], from_disabled.id);
    tabs.clear();
    try testing.expect(tabs.prev(null) == null);
}

test "nested out-of-order sibling groups and cached operation replay" {
    var reg = try focus.FocusRegistry.init(alloc, testing.io);
    defer reg.deinit();
    var tabs = TabStopMap.init(alloc);
    defer tabs.deinit();
    var ids: [10]FocusId = undefined;
    const ops = [_]struct { isize, ?usize }{
        .{ 9, 9 },    .{ 8, 8 }, .{ 7, null }, .{ 0, 2 },     .{ 2, 5 },     .{ 3, null }, .{ 1, 7 }, .{ 0, 6 }, .{ -1, null },
        .{ 1, null }, .{ 0, 3 }, .{ 1, 4 },    .{ -1, null }, .{ -1, null }, .{ 3, 0 },    .{ 4, 1 },
    };
    for (ops) |op| {
        if (op[1]) |i| {
            var handle = (try reg.allocate()).tabIndex(op[0]).tabStop(true);
            defer handle.deinit();
            ids[i] = handle.id;
            try tabs.insert(handle);
        } else if (op[0] == -1) try tabs.endGroup() else try tabs.beginGroup(op[0]);
    }
    try expectOrder(&tabs, &ids);
    var copy = TabStopMap.init(alloc);
    defer copy.deinit();
    for (tabs.operations()) |op| try copy.apply(op);
    tabs.clear();
    try expectOrder(&copy, &ids);
}

test "latest insertion defines duplicate ID position and recording keeps earlier settings" {
    var registry = try focus.FocusRegistry.init(alloc, testing.io);
    defer registry.deinit();
    var tabs = TabStopMap.init(alloc);
    defer tabs.deinit();
    var first = (try registry.allocate()).tabStop(true).tabIndex(4);
    defer first.deinit();
    var last = (try registry.allocate()).tabStop(true).tabIndex(0);
    defer last.deinit();
    try tabs.insert(first);
    try tabs.insert(last);
    first.setTabIndex(-1);
    first.setTabStop(false);
    try tabs.insert(first);
    try testing.expectEqual(1, tabs.tabStopCount());
    var after = tabs.next(first.id).?;
    defer after.deinit();
    try testing.expectEqual(last.id, after.id);
    try testing.expectEqual(1, tabs.tabStopCount());
    try expectOrder(&tabs, &.{last.id});
    const Index = struct {
        fn find(ids: []const FocusId, id: FocusId) ?usize {
            return std.mem.findScalar(FocusId, ids, id);
        }
    };
    const trace = try tabs.snapshot(alloc, &[_]FocusId{ first.id, last.id }, Index.find);
    defer alloc.free(trace);
    try testing.expect(trace[0].insert.focus_index == 0 and trace[0].insert.tab_index == 4 and trace[0].insert.tab_stop);
    try testing.expect(trace[2].insert.focus_index == 0 and trace[2].insert.tab_index == -1 and !trace[2].insert.tab_stop);
}

test "shared tab stops move to their last group and replay without trapping focus" {
    var registry = try focus.FocusRegistry.init(alloc, testing.io);
    defer registry.deinit();
    var shared = (try registry.allocate()).tabStop(true);
    defer shared.deinit();
    var peer = (try registry.allocate()).tabStop(true);
    defer peer.deinit();
    var tabs = TabStopMap.init(alloc);
    defer tabs.deinit();
    try tabs.insert(shared);
    try tabs.insert(shared);
    try tabs.insert(peer);
    try expectOrder(&tabs, &.{ shared.id, peer.id });

    // Reinsert after sorting, first at an equal index and then in a group.
    try tabs.insert(shared);
    try expectOrder(&tabs, &.{ peer.id, shared.id });
    try tabs.beginGroup(-1);
    try tabs.insert(shared);
    try tabs.endGroup();
    try expectOrder(&tabs, &.{ shared.id, peer.id });

    var replay = TabStopMap.init(alloc);
    defer replay.deinit();
    for (tabs.operations()) |op| try replay.apply(op);
    try testing.expectEqual(7, replay.operations().len);
    try expectOrder(&replay, &.{ shared.id, peer.id });
}
