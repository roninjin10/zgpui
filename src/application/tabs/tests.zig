//! Port of the system tab tests in GPUI app.rs, plus a fixed-size
//! differential model independent of the production dynamic containers.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const tabs = @import("../tabs.zig");
const C = tabs.SystemWindowTabController;
const Tab = tabs.SystemWindowTab;
const App = @import("../../app.zig").App;
const Id = @import("../../platform_types.zig").WindowId;

fn id(n: usize) Id {
    return @fromBackingInt(n);
}
fn entry(n: usize) Tab {
    return .{ .id = id(n), .handle = id(n), .title = .newStatic("tab"), .last_active_at = .{ .nanoseconds = n } };
}
fn expectGroup(cx: *App, ids: []const usize) !void {
    const group = cx.global(C).tabs(id(ids[0])) orelse return error.MissingGroup;
    try t.expectEqual(ids.len, group.len);
    for (group, ids) |item, n| try t.expectEqual(id(n), item.id);
}

test "system tabs follow OS grouping, preserve drag order and avoid collisions after removals" {
    var cx = try App.init(a, t.io);
    defer cx.deinit();
    try C.init(&cx);
    try C.addTab(&cx, id(1), &.{entry(1)});
    try C.addTab(&cx, id(2), &.{entry(2)});
    try C.addTab(&cx, id(3), &.{entry(3)});
    try t.expectEqual(3, cx.global(C).tabGroups().count());
    try C.syncTabGroup(&cx, &.{ entry(1), entry(2) });
    try C.addTab(&cx, id(4), &.{entry(4)});
    try t.expectEqualSlices(usize, &.{ 2, 3, 4 }, cx.global(C).tabGroups().keys());
    try expectGroup(&cx, &.{ 1, 2 });
    try expectGroup(&cx, &.{3});
    try expectGroup(&cx, &.{4});
    try C.updateTabPosition(&cx, id(2), 0);
    try C.syncTabGroup(&cx, &.{ entry(1), entry(2) });
    try expectGroup(&cx, &.{ 2, 1 });
    try C.updateTabPosition(&cx, id(1), 100);
    try C.syncTabGroup(&cx, &.{ entry(1), entry(3), entry(2) });
    try expectGroup(&cx, &.{ 2, 3, 1 });
    try C.syncTabGroup(&cx, &.{entry(2)});
    try expectGroup(&cx, &.{ 3, 1 });
    try expectGroup(&cx, &.{2});
    try C.moveTabToNewWindow(&cx, id(3));
    try expectGroup(&cx, &.{1});
    try expectGroup(&cx, &.{3});
    try C.mergeAllWindows(&cx, id(4));
    try expectGroup(&cx, &.{ 4, 1, 2, 3 });
    try t.expectEqualSlices(usize, &.{0}, cx.global(C).tabGroups().keys());
}

test "system tabs append new windows, keep order on equal membership and retain metadata" {
    var cx = try App.init(a, t.io);
    defer cx.deinit();
    try C.init(&cx);
    try C.addTab(&cx, id(1), &.{entry(1)});
    try C.addTab(&cx, id(2), &.{ entry(2), entry(1) });
    try C.addTab(&cx, id(3), &.{ entry(2), entry(3), entry(1) });
    try expectGroup(&cx, &.{ 1, 2, 3 });
    try C.updateTabPosition(&cx, id(3), 0);
    try C.updateTabPosition(&cx, id(2), 1);
    try C.addTab(&cx, id(4), &.{ entry(4), entry(5), entry(6) });
    // Equal overlaps prefer the older, smaller group key. Newcomers
    // occupy the slots reported by the platform.
    try C.syncTabGroup(&cx, &.{ entry(5), entry(1), entry(4), entry(2) });
    try expectGroup(&cx, &.{ 5, 2, 4, 1 });
    try expectGroup(&cx, &.{3});
    try expectGroup(&cx, &.{6});
    var changed = try Tab.init(a, id(1), "Long title that owns an independent buffer", id(1), .{ .nanoseconds = 123 });
    defer changed.deinit();
    try C.syncTabGroup(&cx, &.{ entry(6), changed });
    const item = cx.global(C).tab(id(1)).?;
    try t.expectEqual(1, item.last_active_at.nanoseconds);
    try t.expect(item.title.eql(changed.title));
    try C.syncTabGroup(&cx, &.{ entry(1), entry(6) });
    try expectGroup(&cx, &.{ 6, 1 });
    try t.expect(cx.global(C).tab(id(1)).?.title.eql(changed.title));
    var removed = (try C.removeTab(&cx, id(1))).?;
    defer removed.deinit();
    try t.expect(removed.title.eql(changed.title));
    try t.expect(try C.removeTab(&cx, id(1)) == null);
    try C.addTab(&cx, id(7), &.{entry(8)});
    try C.syncTabGroup(&cx, &.{});
    try t.expectError(error.DuplicateWindowTab, C.syncTabGroup(&cx, &.{ entry(6), entry(6) }));
    try t.expectError(error.DuplicateWindowTab, C.addTab(&cx, id(6), &.{ entry(6), entry(6) }));
    try expectGroup(&cx, &.{6});
    try t.expect(cx.global(C).tabs(id(8)) == null);
}

test "system tabs visibility initializes once, observer delivery skips identical and unknown titles" {
    var cx = try App.init(a, t.io);
    defer cx.deinit();
    try C.init(&cx);
    try t.expect(!cx.global(C).isVisible());
    try C.initVisible(&cx, true);
    try C.initVisible(&cx, false);
    try t.expect(cx.global(C).isVisible());
    try C.setVisible(&cx, false);
    try t.expect(!cx.global(C).isVisible());
    try C.addTab(&cx, id(5), &.{entry(5)});
    try cx.flush();
    const Watch = struct {
        count: usize = 0,
        pub fn call(self: *@This(), _: *App) void {
            self.count += 1;
        }
    };
    var watch = Watch{};
    var subscription = try cx.observeGlobal(C, &watch);
    defer subscription.deinit();
    try cx.flush();
    try C.updateTabTitle(&cx, id(5), .newStatic("tab"));
    try C.updateTabTitle(&cx, id(6), .newStatic("missing"));
    try cx.flush();
    try t.expectEqual(0, watch.count);
    try tabs.titleChanged(&cx, id(5), "updated title that must stay alive after the native snapshot is gone");
    try cx.flush();
    try t.expectEqual(1, watch.count);
    try t.expect(cx.global(C).tab(id(5)).?.title.eqlStr("updated title that must stay alive after the native snapshot is gone"));
    const initial = cx.global(C).tab(id(5)).?.last_active_at;
    try C.updateLastActive(&cx, id(5));
    try t.expect(cx.global(C).tab(id(5)).?.last_active_at.nanoseconds > initial.nanoseconds);
    try C.selectNextTab(&cx, id(5));
    try C.selectPreviousTab(&cx, id(6));
    try t.expect(C.getNextTabGroupWindow(&cx, id(5)) == null);
}

fn allocationFailure(allocator: std.mem.Allocator) !void {
    var cx = try App.init(a, t.io);
    defer cx.deinit();
    try cx.setGlobal(C.new(allocator));
    var source = try Tab.init(a, id(1), "owned title, not static storage", id(1), .zero);
    defer source.deinit();
    try C.addTab(&cx, id(1), &.{source});
    try C.addTab(&cx, id(2), &.{ source, entry(2) });
    for (3..14) |i| try C.addTab(&cx, id(i), &.{entry(i)});
    C.syncTabGroup(&cx, &.{ entry(4), source, entry(3), entry(2) }) catch |err| {
        try expectGroup(&cx, &.{ 1, 2 });
        try expectGroup(&cx, &.{3});
        try expectGroup(&cx, &.{4});
        return err;
    };
    C.moveTabToNewWindow(&cx, id(1)) catch |err| {
        try expectGroup(&cx, &.{ 4, 1, 3, 2 });
        return err;
    };
    C.mergeAllWindows(&cx, id(1)) catch |err| {
        try expectGroup(&cx, &.{1});
        try expectGroup(&cx, &.{ 4, 3, 2 });
        return err;
    };
    const merged = cx.global(C).tabs(id(1)).?;
    try t.expectEqual(13, merged.len);
    // Input may alias the existing group's storage.
    try C.syncTabGroup(&cx, merged[0..2]);
    try t.expectEqual(2, cx.global(C).tabGroups().count());
}
test "system tabs regrouping and merging remain atomic under allocation failures" {
    try t.checkAllAllocationFailures(a, allocationFailure, .{});
}

// Independent fixed-size model. Every group has a membership bitmask plus
// an ordered list of small integers. No allocator, title or handle sharing.
const Model = struct {
    const size = 12;
    const Row = struct {
        key: usize = 0,
        mask: u16 = 0,
        order: [size]u8 = undefined,
        len: usize = 0,
        fn bit(n: u8) u16 {
            return @as(u16, 1) << @intCast(n);
        }
        fn push(self: *Row, n: u8) void {
            self.order[self.len] = n;
            self.len += 1;
            self.mask |= bit(n);
        }
        fn drop(self: *Row, mask: u16) void {
            var compact = Row{ .key = self.key };
            for (self.order[0..self.len]) |n| if (mask & bit(n) == 0) {
                compact.push(n);
            };
            self.* = compact;
        }
    };

    rows: [size]Row = @splat(.{}),
    len: usize = 0,
    fn find(self: *const Model, n: u8) ?usize {
        for (self.rows[0..self.len], 0..) |row, i| if (row.mask & Row.bit(n) != 0) return i;
        return null;
    }
    fn drop(self: *Model, mask: u16) void {
        var count: usize = 0;
        for (self.rows[0..self.len]) |*row| {
            row.drop(mask);
            if (row.len == 0) continue;
            self.rows[count] = row.*;
            count += 1;
        }
        self.len = count;
    }
    fn add(self: *Model, row: Row) void {
        self.rows[self.len] = row;
        self.rows[self.len].key = if (self.len == 0) 0 else self.rows[self.len - 1].key + 1;
        self.len += 1;
    }
    fn sync(self: *Model, row: Row) void {
        var best = Row{};
        for (self.rows[0..self.len]) |prior| {
            if (row.mask == prior.mask) return;
            if (@popCount(row.mask & prior.mask) > @popCount(row.mask & best.mask)) best = prior;
        }
        // Map positions of common members to indices in the native row.
        var slots: [size]usize = undefined;
        var count: usize = 0;
        for (row.order[0..row.len], 0..) |n, i| if (best.mask & Row.bit(n) != 0) {
            slots[count] = i;
            count += 1;
        };
        var result = row;
        count = 0;
        for (best.order[0..best.len]) |n| if (row.mask & Row.bit(n) != 0) {
            result.order[slots[count]] = n;
            count += 1;
        };
        self.drop(row.mask);
        self.add(result);
    }
    fn check(self: *const Model, controller: *const C) !void {
        const actual = controller.tabGroups();
        try t.expectEqual(self.len, actual.count());
        var seen: u16 = 0;
        for (self.rows[0..self.len], actual.keys(), actual.values()) |row, key, group| {
            try t.expectEqual(row.key, key);
            try t.expectEqual(row.len, group.items.len);
            try t.expect(row.mask & seen == 0);
            seen |= row.mask;
            for (row.order[0..row.len], group.items) |n, item| {
                try t.expectEqual(id(n), item.id);
                try t.expectEqual(id(n), item.handle);
                try t.expectEqual(n, item.last_active_at.nanoseconds);
                try t.expect(controller.tabs(id(n)).?.ptr == group.items.ptr);
            }
        }
    }
};

test "system tabs randomized platform restores, merges, moves and closures match an independent model" {
    var cx = try App.init(a, t.io);
    defer cx.deinit();
    var rng = std.Random.DefaultPrng.init(0x8033604e);
    const random = rng.random();
    var pool: [Model.size]u8 = undefined;
    for (&pool, 1..) |*item, n| item.* = @intCast(n);
    for (0..16) |round| {
        try C.init(&cx);
        var model = Model{};
        for (0..256) |step| {
            const op = random.uintLessThan(u8, 6);
            const n = random.intRangeAtMost(u8, 1, Model.size);
            errdefer std.debug.print("round {d}, event {d}, op {d}, tab {d}\n", .{ round, step, op, n });
            switch (op) {
                0, 1 => {
                    random.shuffle(u8, &pool);
                    const count = random.intRangeAtMost(usize, 1, Model.size);
                    var report: [Model.size]Tab = undefined;
                    var row = Model.Row{};
                    for (pool[0..count], report[0..count]) |candidate, *item| {
                        row.push(candidate);
                        item.* = entry(candidate);
                    }
                    if (op == 0) {
                        model.sync(row);
                        try C.syncTabGroup(&cx, report[0..count]);
                    } else {
                        const new = pool[count - 1];
                        var appended = false;
                        if (model.find(new) == null) for (model.rows[0..model.len]) |*group| {
                            if (group.mask == row.mask ^ Model.Row.bit(new)) {
                                group.push(new);
                                appended = true;
                                break;
                            }
                        };
                        if (!appended) model.sync(row);
                        try C.addTab(&cx, id(new), report[0..count]);
                    }
                },
                2 => {
                    const ix = random.uintLessThan(usize, Model.size + 1);
                    if (model.find(n)) |which| {
                        const row = &model.rows[which];
                        if (ix < row.len) {
                            row.drop(Model.Row.bit(n));
                            var i = row.len;
                            while (i > ix) : (i -= 1) row.order[i] = row.order[i - 1];
                            row.order[ix] = n;
                            row.len += 1;
                            row.mask |= Model.Row.bit(n);
                        }
                    }
                    try C.updateTabPosition(&cx, id(n), ix);
                },
                3 => {
                    if (model.find(n) != null) {
                        model.drop(Model.Row.bit(n));
                        var row = Model.Row{};
                        row.push(n);
                        model.add(row);
                    }
                    try C.moveTabToNewWindow(&cx, id(n));
                },
                4 => {
                    if (model.find(n)) |which| {
                        var merged = model.rows[which];
                        for (model.rows[0..model.len], 0..) |group, i| {
                            if (i != which) for (group.order[0..group.len]) |other| merged.push(other);
                        }
                        model.len = 0;
                        model.add(merged);
                    }
                    try C.mergeAllWindows(&cx, id(n));
                },
                5 => {
                    const expected = model.find(n) != null;
                    model.drop(Model.Row.bit(n));
                    var actual = try C.removeTab(&cx, id(n));
                    defer if (actual) |*item| item.deinit();
                    try t.expectEqual(expected, actual != null);
                },
                else => unreachable,
            }
            try model.check(cx.global(C));
        }
    }
}
