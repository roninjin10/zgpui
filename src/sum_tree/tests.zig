//! Zig rewrite under Apache-2.0 of the unit and property tests in
//! crates/sum_tree/src/{sum_tree,cursor,tree_map,property_test}.rs.
const std = @import("std");
const st = @import("../sum_tree.zig");
const testing = std.testing;
const a = testing.allocator;
const expect = testing.expect;
const eq = testing.expectEqual;
const Allocator = std.mem.Allocator;
const Stats = struct {
    count: usize = 0,
    sum: usize = 0,
    contains_even: bool = false,
    max: u8 = 0,

    pub fn zero() Stats {
        return .{};
    }
    pub fn addSummary(self: *Stats, other: *const Stats) void {
        self.count += other.count;
        self.sum += other.sum;
        self.contains_even = self.contains_even or other.contains_even;
        self.max = @max(self.max, other.max);
    }
    pub fn addTo(self: *const Stats, d: *u8, _: void) void {
        d.* = self.max;
    }
};
const Integers = struct {
    pub const Summary = Stats;
    pub const Key = u8;
    pub fn key(v: *const u8) u8 {
        return v.*;
    }
    pub fn summary(v: *const u8, _: void) Stats {
        return .{ .count = 1, .sum = v.*, .contains_even = v.* % 2 == 0, .max = v.* };
    }
};
const Tree = st.SumTreeWith(u8, Integers);
const Count = struct {
    n: usize = 0,
    pub fn zero(_: void) Count {
        return .{};
    }
    pub fn addSummary(self: *Count, s: *const Stats, _: void) void {
        self.n += s.count;
    }
    pub fn cmp(self: Count, pos: *const Stats, _: void) std.math.Order {
        return std.math.order(self.n, pos.count);
    }
};
const Sum = struct {
    n: usize = 0,
    pub fn addSummary(self: *Sum, s: *const Stats) void {
        self.n += s.sum;
    }
};
fn count(n: usize) Count {
    return .{ .n = n };
}
fn even(s: *const Stats) bool {
    return s.contains_even;
}
fn increment(v: *u8) void {
    v.* += 1;
}
fn checkItems(t: *const Tree, expected: []const u8) !void {
    try eq(expected.len, t.len());
    const values = try t.items(a);
    defer Tree.deinitItems(a, values);
    try testing.expectEqualSlices(u8, expected, values);
    var total: Stats = .{};
    for (expected) |*v| total.addSummary(&Integers.summary(v, {}));
    try eq(total, t.summary().*);
}

test "append, push, endpoint updates and persistent snapshots" {
    var values: [100]u8 = undefined;
    for (&values, 0..) |*v, i| v.* = @intCast(i);
    var tree = try Tree.init(a, {});
    defer tree.deinit();
    try tree.updateFirst(increment, {});
    try tree.updateLast(increment, {});
    try tree.extend(values[0..20], {});
    var other = try Tree.fromParIter(a, testing.io, values[50..], {});
    defer other.deinit();
    try tree.append(&other, {});
    try checkItems(&tree, &(values[0..20].* ++ values[50..].*));
    var snapshot = tree.clone();
    defer snapshot.deinit();
    try tree.updateFirst(increment, {});
    try tree.updateLast(increment, {});
    try eq(1, tree.first().?.*);
    try eq(100, tree.last().?.*);
    try eq(100, tree.lastSummary().?.sum);
    try tree.push(101, {});
    try tree.parExtend(testing.io, values[0..20], {});
    try eq(91, tree.len());
    try eq(0, snapshot.first().?.*);
    try eq(99, snapshot.last().?.*);
    try checkItems(&other, values[50..]);
}

test "cursor and aggregate boundaries" {
    var t = try Tree.fromSlice(a, &.{ 1, 2, 3, 4, 5, 6 }, {});
    defer t.deinit();
    var c = t.cursor(Stats, {});
    try expect(!c.didSeek());
    var prefix = try c.slice(count(2), .right);
    defer prefix.deinit();
    try checkItems(&prefix, &.{ 1, 2 });
    try eq(3, c.item().?.*);
    try eq(3, c.start().sum);
    try eq(6, c.end().sum);
    try eq(2, c.prevItem().?.*);
    try eq(4, c.nextItem().?.*);
    try eq(12, c.summary(Sum, count(6), .left).n);
    try eq(6, c.item().?.*);
    c.next();
    c.next();
    try eq(21, c.start().sum);
    try eq(6, c.prevItem().?.*);
    try expect(c.item() == null);
    for (0..6) |i| {
        c.prev();
        try eq(6 - i, c.item().?.*);
        try eq((6 - i) * (5 - i) / 2, c.start().sum);
    }
    c.prev();
    c.prev();
    try expect(c.item() == null and c.prevItem() == null);
    try eq(1, c.nextItem().?.*);
    var copy = c.clone();
    var suffix = try copy.suffix();
    defer suffix.deinit();
    try expect(t.eql(&suffix));
    try expect(c.seekForward(count(2), .right));
    try eq(3, c.item().?.*);
    try expect(c.seek(count(1), .left));
    try eq(1, c.item().?.*);
    try expect(c.seek(count(1), .right));
    try eq(2, c.item().?.*);
    var f = t.filter(Count, {}, even);
    f.prev();
    try eq(6, f.item().?.*);
    f.prev();
    try eq(3, f.start().n);
    try eq(4, f.nextValue().?.*);
    try eq(6, f.nextValue().?.*);
    try expect(f.item() == null);
}

test "map lookup, replacement, update, iterFrom and removal" {
    const M = st.TreeMap(u8, u8);
    var map = try M.init(a);
    defer map.deinit();
    try map.insert(3, 30);
    try map.insert(1, 10);
    try map.insert(2, 20);
    try expect(map.closest(0) == null);
    try eq(1, map.closest(1).?.key);
    try eq(3, map.closest(10).?.key);
    var snapshot = map.clone();
    defer snapshot.deinit();
    try eq(20, (try map.insertOrReplace(2, 22)).?);
    try expect(try map.update(2, increment) != null);
    try eq(23, map.get(2).?.*);
    try eq(20, snapshot.get(2).?.*);
    try eq(23, (try map.remove(2)).?);
    try eq(1, map.closest(2).?.key);
    var it = map.iterFrom(2);
    try eq(3, it.next().?.key);
    try expect(it.next() == null);
    try map.insertTree(&snapshot);
    try eq(3, map.len());
    try map.removeRange(1, 3);
    try eq(3, map.first().?.key);
    try map.clear();
    try expect(map.isEmpty());
}

test "batch edits" {
    var tree = try Tree.init(a, {});
    defer tree.deinit();
    const removed = try tree.edit(&.{ .{ .insert = 1 }, .{ .insert = 2 }, .{ .insert = 0 } }, {});
    defer Tree.deinitItems(a, removed);
    try checkItems(&tree, &.{ 0, 1, 2 });
    try eq(0, removed.len);
    try eq(0, tree.get(0, {}).?.*);
    const old = try tree.edit(&.{ .{ .insert = 2 }, .{ .insert = 4 }, .{ .remove = 0 } }, {});
    defer Tree.deinitItems(a, old);
    try checkItems(&tree, &.{ 1, 2, 4 });
    try testing.expectEqualSlices(u8, &.{ 0, 2 }, old);
}

test "empty and single-item cursor states, repeated end and before-start moves" {
    var t = try Tree.init(a, {});
    defer t.deinit();
    var c = t.cursor(Stats, {});
    var empty = try c.slice(count(0), .right);
    defer empty.deinit();
    try expect(empty.isEmpty());
    for (0..6) |i| {
        if (i % 2 == 0) c.prev() else c.next();
        try expect(c.item() == null and c.itemSummary() == null);
        try expect(c.nextItem() == null and c.prevItem() == null);
        try eq(Stats{}, c.start());
    }
    try expect(c.seek(count(0), .left));
    try expect(!c.seek(count(1), .right));
    try t.push(1, {});
    c.reset();
    try expect(c.seek(count(0), .right));
    try eq(1, c.item().?.*);
    try expect(c.prevItem() == null and c.nextItem() == null);
    try expect(!c.seek(count(0), .left));
    try eq(1, c.item().?.*);
    c.prev();
    try eq(1, c.nextItem().?.*);
    var one = try c.slice(count(1), .right);
    defer one.deinit();
    try checkItems(&one, &.{1});
    try expect(c.item() == null and c.nextItem() == null);
    try eq(1, c.start().sum);
    c.prev();
    try eq(0, c.start().sum);
    try eq(1, c.item().?.*);
    try eq(st.Bias.right, st.Bias.left.invert());
    try eq(st.Bias.left, st.Bias.right.invert());
}

test "all weighted seeks including leading, trailing and cross-leaf zero-width runs" {
    const input = [_]u8{ 0, 3, 0, 5, 1, 0, 0, 2, 7, 1, 1, 0, 4, 0, 0, 0, 0, 0, 0, 0, 3, 0 };
    var tree = try Tree.fromIter(a, input, {});
    defer tree.deinit();
    const Duo = st.Dimensions(Sum, Count, void);
    const Triple = st.Dimensions(Sum, Count, Stats);
    const total = tree.extent(Sum, {}).n;
    try eq(input.len, tree.extent(Duo, {}).second.n);
    for (0..total + 2) |offset| {
        const target = Sum{ .n = offset };
        for ([_]st.Bias{ .left, .right }) |bias| {
            var at: usize = 0;
            var start: usize = 0;
            while (at < input.len) : (at += 1) {
                const end = start + input[at];
                if (offset < end or (offset == end and bias == .left)) break;
                start = end;
            }
            const end = start + if (at == input.len) @as(usize, 0) else input[at];
            const exact = if (bias == .left) end == offset else start == offset;
            var c = tree.cursor(Triple, {});
            try eq(exact, c.seek(target, bias));
            try eq(at, c.index());
            try eq(start, c.start().first.n);
            try eq(at, c.start().second.n);
            try eq(end, c.end().third.sum);
            const found = tree.findWithPrev(Sum, {}, target, bias);
            try eq(start, found.start.n);
            try eq(end, found.end.n);
            try eq(c.item(), found.item);
            if (found.item != null) try eq(c.prevItem(), found.prev);
            const match = tree.findExact(Sum, {}, target, bias);
            try eq(start, match.start.n);
            try eq(if (exact) end else start, match.end.n);
            try eq(if (exact) c.item() else null, match.item);
        }
    }
}

test "fused input and output iterators, exact size hints and last after any prefix" {
    const Restarts = struct {
        calls: usize = 0,
        pub fn next(self: *@This()) ?u8 {
            self.calls += 1;
            return if (self.calls % 2 == 0) null else 1;
        }
    };
    var input: Restarts = .{};
    var one = try Tree.fromIter(a, &input, {});
    defer one.deinit();
    try eq(2, input.calls);
    try checkItems(&one, &.{1});
    var tree = try Tree.init(a, {});
    defer tree.deinit();
    for (0..80) |n| {
        var c = tree.cursor(void, {});
        var it = tree.iter();
        for (0..n + 1) |used| {
            const hint = it.sizeHint();
            try eq(n - used, hint[0]);
            try eq(n - used, hint[1].?);
            var copy = it;
            const last = copy.last();
            if (used == n) try expect(last == null) else try eq(n - 1, last.?.*);
            try expect(copy.next() == null);
            const next = it.next();
            try eq(next, c.nextValue());
            if (next) |p| try eq(used, p.*);
        }
        try expect(it.next() == null and it.next() == null);
        try eq(0, it.sizeHint()[1].?);
        try expect(it.last() == null);
        try tree.push(@intCast(n), {});
    }
}

fn validate(n: *const Tree.Node, is_root: bool, may_underflow: bool) !void {
    try expect(n.len <= 2 * st.TREE_BASE);
    try expect(is_root or n.len != 0);
    if (!is_root and !may_underflow) try expect(n.len >= st.TREE_BASE);
    var total: Stats = .{};
    for (n.childSummaries(), 0..) |*s, i| {
        if (n.height == 0) {
            try eq(Integers.summary(&n.data.leaf[i], {}), s.*);
        } else {
            const child = n.data.children[i];
            try eq(child.height + 1, n.height);
            try eq(child.total, s.*);
            try validate(child, false, may_underflow);
        }
        total.addSummary(s);
    }
    try eq(total, n.total);
    try eq(n.count, total.count);
}

fn checkFiltered(tree: *const Tree, values: []const u8, rng: std.Random) !void {
    var f = tree.filter(Count, {}, even);
    var expected: usize = 0;
    while (f.nextValue()) |v| {
        while (expected < values.len and values[expected] % 2 != 0) expected += 1;
        try expect(expected < values.len);
        try eq(values[expected], v.*);
        expected += 1;
    }
    while (expected < values.len) : (expected += 1) try expect(values[expected] % 2 != 0);
    try eq(values.len, f.start().n);
    while (expected > 0) {
        expected -= 1;
        if (values[expected] % 2 == 1) continue;
        f.prev();
        try eq(values[expected], f.item().?.*);
        try eq(expected, f.start().n);
        try eq(expected + 1, f.end().n);
        try expect(f.itemSummary().?.contains_even);
        if (rng.boolean()) {
            f.next();
            f.prev();
            try eq(expected, f.start().n);
        }
    }
    f.prev();
    try expect(f.item() == null);
    try eq(0, f.start().n);
}

fn randomByte(rng: std.Random) u8 {
    return rng.int(u8);
}

test "randomized splices, slicing, filtering, forward seeks, reverse traversal and suffixes" {
    for (0..100) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const rng = prng.random();
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        var tree = try st.property_test.sumTree(Tree, alloc, rng, randomByte, .{ .max = 100 }, {});
        defer tree.deinit();
        var reference: std.ArrayList(u8) = .empty;
        defer reference.deinit(alloc);
        var initial = tree.iter();
        while (initial.next()) |v| try reference.append(alloc, v.*);
        for (0..10) |_| {
            const end = rng.intRangeAtMost(usize, 0, reference.items.len);
            const start = rng.intRangeAtMost(usize, 0, end);
            var inserted: [24]u8 = undefined;
            rng.bytes(&inserted);
            const values = inserted[0..rng.intRangeAtMost(usize, 0, inserted.len)];
            try reference.replaceRange(alloc, start, end - start, values);
            var c = tree.cursor(Count, {});
            {
                var result = try c.slice(count(start), .right);
                errdefer result.deinit();
                if (rng.boolean()) try result.extend(values, {}) else try result.parExtend(testing.io, values, {});
                try expect(c.seekForward(count(end), .right));
                var tail = try c.suffix();
                defer tail.deinit();
                try result.append(&tail, {});
                tree.deinit();
                tree = result;
            }
            const flat = reference.items;
            try validate(tree.root, true, true);
            var it = tree.iter();
            for (flat) |v| try eq(v, it.next().?.*);
            try expect(it.next() == null);
            try checkFiltered(&tree, flat, rng);
            c.reset();
            const lo = rng.intRangeAtMost(usize, 0, flat.len);
            var pos = rng.intRangeAtMost(usize, lo, flat.len);
            try expect(c.seek(count(lo), .right));
            try expect(c.seekForward(count(pos), .right));
            var before = false;
            for (0..14) |i| {
                try eq(pos, c.index());
                try eq(pos, c.start().n);
                if (pos != 0) try eq(flat[pos - 1], c.prevItem().?.*) else try expect(c.prevItem() == null);
                if (!before and pos < flat.len) try eq(flat[pos], c.item().?.*) else try expect(c.item() == null);
                const next = if (before) 0 else pos + 1;
                if (next < flat.len) try eq(flat[next], c.nextItem().?.*) else try expect(c.nextItem() == null);
                var copy = c.clone();
                var rest = try copy.suffix();
                defer rest.deinit();
                var rest_it = rest.iter();
                for (flat[pos..]) |v| try eq(v, rest_it.next().?.*);
                try expect(rest_it.next() == null);
                if (i < 5) {
                    c.next();
                    if (pos < flat.len) pos += 1;
                } else {
                    c.prev();
                    before = pos == 0;
                    pos -|= 1;
                }
            }
            const hi = rng.intRangeAtMost(usize, lo, flat.len);
            const b1: st.Bias = if (rng.boolean()) .left else .right;
            const b2: st.Bias = if (rng.boolean()) .left else .right;
            _ = c.seek(count(lo), b1);
            var range = try c.slice(count(hi), b2);
            defer range.deinit();
            _ = c.seek(count(lo), b1);
            try eq(range.summary().sum, c.summary(Sum, count(hi), b2).n);
        }
    }
}

fn checkKeys(tree: *const Tree, expected: *const [256]bool) !void {
    var it = tree.iter();
    for (expected, 0..) |present, i| if (present) {
        try eq(i, it.next().?.*);
    };
    try expect(it.next() == null);
}

test "1000 randomized clustered and wide key batches with snapshots, duplicate and mixed edits" {
    var prng = std.Random.DefaultPrng.init(0);
    const rng = prng.random();
    for (0..1000) |trial| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        const first = rng.int(u8);
        var tree = try Tree.fromItem(alloc, first, {});
        defer tree.deinit();
        var expected: [256]bool = @splat(false);
        expected[first] = true;
        const Snapshot = struct { tree: Tree, keys: [256]bool };
        var snapshots: [10]Snapshot = undefined;
        var saved: usize = 0;
        defer for (snapshots[0..saved]) |*snapshot| snapshot.tree.deinit();
        const with_deletes = trial % 2 == 0;
        for (0..rng.intRangeAtMost(usize, 1, 10)) |_| {
            const base = rng.int(u8);
            const narrow = rng.boolean();
            var edits: [40]Tree.Edit = undefined;
            const batch = edits[0..rng.intRangeAtMost(usize, 1, edits.len)];
            var inserted: [256]bool = @splat(false);
            var touched: [256]bool = @splat(false);
            for (batch) |*e| {
                const k = base +% (if (narrow) rng.intRangeAtMost(u8, 0, 8) else rng.int(u8));
                const remove = with_deletes and rng.boolean();
                e.* = if (remove) .{ .remove = k } else .{ .insert = k };
                touched[k] = true;
                if (!remove) inserted[k] = true;
            }
            const single = batch.len == 1 and batch[0] == .insert;
            const old = if (single) try tree.insertOrReplace(batch[0].insert, {}) else null;
            const removed = if (single) (if (old) |*v| @as([]const u8, v[0..1]) else &.{}) else try tree.edit(batch, {});
            var i: usize = 0;
            for (&expected, 0..) |*present, k| {
                if (!touched[k]) continue;
                if (present.*) {
                    try expect(i < removed.len);
                    try eq(k, removed[i]);
                    i += 1;
                }
                present.* = inserted[k];
            }
            try eq(i, removed.len);
            try checkKeys(&tree, &expected);
            try validate(tree.root, true, with_deletes);
            if (rng.boolean()) {
                snapshots[saved] = .{ .tree = tree.clone(), .keys = expected };
                saved += 1;
            }
            for (snapshots[0..saved]) |*snapshot| try checkKeys(&snapshot.tree, &snapshot.keys);
        }
    }
}

test "one-by-one insertions split every level and copy only shared paths" {
    var tree = try Tree.init(a, {});
    defer tree.deinit();
    var rng = std.Random.DefaultPrng.init(49);
    var permutation: [256]u8 = undefined;
    for (&permutation, 0..) |*v, i| v.* = @intCast(i);
    rng.random().shuffleWithIndex(u8, &permutation, usize);
    for (permutation) |v| {
        try expect(try tree.insertOrReplace(v, {}) == null);
        try validate(tree.root, true, false);
    }
    const root = tree.root;
    try eq(99, (try tree.insertOrReplace(99, {})).?);
    try expect(root == tree.root);
    var snapshot = tree.clone();
    defer snapshot.deinit();
    try eq(0, (try tree.insertOrReplace(0, {})).?);
    try expect(root != tree.root);
    try expect(snapshot.root.data.children[1] == tree.root.data.children[1]);
    for (permutation) |v| {
        try eq(v, (try tree.remove(v, {})).?);
        try expect(tree.get(v, {}) == null);
        try eq(v, snapshot.get(v, {}).?.*);
        try validate(tree.root, true, true);
    }
    try expect(tree.isEmpty());
}

test "ordered map range deletion exhaustive, reversed bounds and holes" {
    const Map = st.TreeMap(u8, void);
    var entries: [10]Map.Entry = undefined;
    for (&entries, 1..) |*e, i| e.* = .{ .key = @intCast(2 * i), .value = {} };
    var original = try Map.fromOrderedEntries(a, &entries);
    defer original.deinit();
    for (0..23) |i| {
        for (0..23) |j| {
            var map = original.clone();
            defer map.deinit();
            try map.removeRange(@as(u8, @intCast(i)), @as(u8, @intCast(j)));
            var it = map.iter();
            for (entries) |e| {
                if (e.key >= i and e.key < j) continue;
                try eq(e.key, it.next().?.key);
            }
            try expect(it.next() == null);
        }
    }
    try eq(10, original.len());
}

test "custom path successor and inclusive lexicographic iterFrom" {
    const Map = st.TreeMap([]const u8, usize);
    const Descendants = struct {
        prefix: []const u8,
        pub fn cmpCursor(self: @This(), key: *const []const u8) std.math.Order {
            if (std.mem.startsWith(u8, key.*, self.prefix)) return .gt;
            return std.mem.order(u8, self.prefix, key.*);
        }
    };
    var map = try Map.init(a);
    defer map.deinit();
    const keys = [_][]const u8{ "a", "a/a", "b", "b/a/a", "b/a/a/a/b", "c", "c/a" };
    for (keys, 0..) |k, i| try map.insert(k, i);
    var it = map.iterFrom("b/a");
    try testing.expectEqualStrings("b/a/a", it.next().?.key);
    try testing.expectEqualStrings("b/a/a/a/b", it.next().?.key);
    try testing.expectEqualStrings("c", it.next().?.key);
    var snapshot = map.clone();
    defer snapshot.deinit();
    for ([_][]const u8{ "b/a", "c", "a", "b" }, [_]usize{ 5, 3, 1, 0 }) |prefix, size| {
        try map.removeRange(prefix, Descendants{ .prefix = prefix });
        try eq(size, map.len());
        try expect(!map.containsKey(prefix));
        if (size != 0) try eq(2, map.get("b").?.*);
    }
    var values = snapshot.values();
    for (0..keys.len) |i| try eq(i, values.next().?.*);
    try expect(values.next() == null);
}

test "map extend is stable, retain is ordered, insertTree merges, update returns callback result" {
    const M = st.TreeMap(usize, usize);
    const F = struct {
        visited: usize = 0,
        pub fn call(self: *@This(), k: *const usize, _: *const usize) bool {
            self.visited += 1;
            return k.* % 2 == 0;
        }
        fn bump(v: *usize) usize {
            defer v.* += 1;
            return v.*;
        }
    };
    var entries: [100]M.Entry = undefined;
    for (&entries, 0..) |*e, i| e.* = .{ .key = i % 7, .value = i };
    for ([_]?usize{ null, 3, 50 }) |existing| {
        var map = try M.init(a);
        defer map.deinit();
        if (existing) |k| try map.insert(k, 1000);
        try map.extend(&entries);
        for (93..100) |i| try eq(i, map.get(i % 7).?.*);
        const n = map.len();
        try eq(99, (try map.update(1, F.bump)).?);
        try eq(100, map.get(1).?.*);
        try expect(try map.update(8, F.bump) == null);
        var f: F = .{};
        var other = map.clone();
        defer other.deinit();
        try other.retain(&f);
        try eq(n, f.visited);
        for (0..7) |i| try eq(i % 2 == 0, other.containsKey(i));
        try other.insertTree(&map);
        try expect(map.eql(&other));
        const formatted = try std.fmt.allocPrint(a, "{f}", .{&map});
        defer a.free(formatted);
        try expect(std.mem.startsWith(u8, formatted, "{0: 98, 1: 100"));
    }
}

test "tree set snapshots, duplicate, extend and ordered range iterators" {
    const Set = st.TreeSet(u8);
    var set = try Set.fromOrderedEntries(a, &.{ 1, 3, 5, 7, 9 });
    defer set.deinit();
    var copy = set.clone();
    defer copy.deinit();
    try expect(set.eql(&copy));
    try set.extend(&.{ 1, 1, 2, 6, 6, 8 });
    try set.insert(4);
    try expect(try set.remove(1));
    try expect(!set.contains(1) and copy.contains(1));
    try expect(!try set.remove(1));
    var it = set.iter();
    for (2..10) |i| try eq(i, it.next().?.*);
    try expect(it.next() == null);
    var tail = copy.iterFrom(4);
    try eq(5, tail.next().?.*);
    var empty = try Set.init(a);
    defer empty.deinit();
    try expect(empty.isEmpty());
    try empty.extend(&.{ 1, 1 });
    try eq(1, empty.len());
    try expect(try empty.remove(1));
    try expect(empty.isEmpty());
}

const OwnedText = struct {
    bytes: []const u8,
    pub const Summary = st.NoSummary;

    pub fn summary(_: *const OwnedText) Summary {
        return .{};
    }
    pub fn order(self: OwnedText, other: OwnedText) std.math.Order {
        return std.mem.order(u8, self.bytes, other.bytes);
    }
    pub fn eql(self: OwnedText, other: OwnedText) bool {
        return std.mem.eql(u8, self.bytes, other.bytes);
    }
    pub fn cloneItem(self: *const OwnedText, alloc: Allocator) Allocator.Error!OwnedText {
        return .{ .bytes = try alloc.dupe(u8, self.bytes) };
    }
    pub fn deinitItem(self: *OwnedText, alloc: Allocator) void {
        alloc.free(self.bytes);
    }
};

fn txt(bytes: []const u8) OwnedText {
    return .{ .bytes = bytes };
}

fn failingMap(alloc: Allocator) !void {
    const M = st.TreeMap(OwnedText, OwnedText);
    var map = try M.fromOrderedEntries(alloc, &.{
        .{ .key = txt("a"), .value = txt("A") },
        .{ .key = txt("b"), .value = txt("B") },
        .{ .key = txt("c"), .value = txt("C") },
        .{ .key = txt("d"), .value = txt("D") },
    });
    defer map.deinit();
    var snapshot = map.clone();
    defer snapshot.deinit();
    {
        errdefer std.debug.assert(snapshot.eql(&map));
        try map.insert(txt("e"), txt("E"));
    }
    try expect(map.get(txt("a")).?.bytes.ptr != snapshot.get(txt("a")).?.bytes.ptr);
    var old = (try map.insertOrReplace(txt("a"), txt("AA"))).?;
    defer M.deinitValue(&old, alloc);
    try testing.expectEqualStrings("A", old.bytes);
    var removed = (try map.remove(txt("b"))).?;
    defer M.deinitValue(&removed, alloc);
    try testing.expectEqualStrings("B", removed.bytes);
    try testing.expectEqualStrings("B", snapshot.get(txt("b")).?.bytes);
    try expect(!map.containsKey(txt("b")));
    try testing.expectEqualStrings("AA", map.get(txt("a")).?.bytes);
}

fn failingEdits(alloc: Allocator) !void {
    var initial: [17]u8 = undefined;
    for (&initial, 0..) |*v, i| v.* = @intCast(i * 3);
    var tree = try Tree.fromParIter(alloc, std.Io.failing, &initial, {});
    defer tree.deinit();
    var snapshot = tree.clone();
    defer snapshot.deinit();
    const changes = [_]Tree.Edit{ .{ .insert = 3 }, .{ .insert = 4 }, .{ .insert = 5 }, .{ .insert = 32 }, .{ .insert = 50 } };
    {
        errdefer std.debug.assert(tree.eql(&snapshot));
        const removed = try tree.edit(&changes, {});
        defer Tree.deinitItems(alloc, removed);
        try testing.expectEqualSlices(u8, &.{3}, removed);
    }
    var second = tree.clone();
    defer second.deinit();
    {
        errdefer std.debug.assert(tree.eql(&second));
        const removed = try tree.edit(&.{ .{ .remove = 0 }, .{ .insert = 7 }, .{ .remove = 32 }, .{ .insert = 50 } }, {});
        defer Tree.deinitItems(alloc, removed);
        try testing.expectEqualSlices(u8, &.{ 0, 32, 50 }, removed);
    }
    var c = tree.cursor(Count, {});
    _ = c.seek(count(2), .right);
    const original = c.item();
    errdefer std.debug.assert(c.index() == 2 and c.item() == original);
    var part = try c.slice(count(tree.len() - 1), .right);
    defer part.deinit();
    try eq(tree.len() - 3, part.len());
}

fn failingOwned(alloc: Allocator) !void {
    const TextTree = st.SumTree(OwnedText);
    var tree = try TextTree.fromSlice(alloc, &.{ txt("ab"), txt("cd"), txt("ef"), txt("gh"), txt("ij") }, {});
    defer tree.deinit();
    var snap = tree.clone();
    defer snap.deinit();
    try tree.append(&tree, {});
    try eq(10, tree.len());
    try eq(5, snap.len());
    const values = try tree.items(alloc);
    defer TextTree.deinitItems(alloc, values);
    var c: st.Cursor(OwnedText, void) = snap.cursor(void, {});
    c.next();
    c.next();
    var rest = try c.suffix();
    defer rest.deinit();
    try eq(4, rest.len());
    try testing.expectEqualStrings("cd", rest.first().?.bytes);
    try testing.expectEqualStrings("ij", values[9].bytes);
}

test "all allocator failures unwind owned keys, values, cloned paths, packed tasks, edits and cursor slices" {
    try testing.checkAllAllocationFailures(a, failingMap, .{});
    try testing.checkAllAllocationFailures(a, failingEdits, .{});
    try testing.checkAllAllocationFailures(a, failingOwned, .{});
}

test "context-dependent GPUI-style list with count and height targets, stateful filter pruning" {
    const Size = struct {
        pub const Context = *const usize;
        rows: usize,
        pixels: usize,
        focused: bool,
        pub fn zero(_: Context) @This() {
            return .{ .rows = 0, .pixels = 0, .focused = false };
        }
        pub fn addSummary(self: *@This(), other: *const @This(), _: Context) void {
            self.rows += other.rows;
            self.pixels += other.pixels;
            self.focused = self.focused or other.focused;
        }
    };
    const Row = struct {
        height: usize = 0,
        focused: bool = false,
        pub const Summary = Size;
        pub fn summary(self: *const @This(), scale: Size.Context) Size {
            return .{ .rows = 1, .pixels = scale.* * self.height, .focused = self.focused };
        }
    };
    const Height = struct {
        logical: usize,
        pub fn cmp(self: @This(), loc: *const Size, scale: Size.Context) std.math.Order {
            return std.math.order(self.logical * scale.*, loc.pixels);
        }
    };
    const Rows = struct {
        n: usize,
        pub fn cmp(self: @This(), loc: *const Size, _: Size.Context) std.math.Order {
            return std.math.order(self.n, loc.rows);
        }
    };
    const Focus = struct {
        visited: usize = 0,
        pub fn call(self: *@This(), s: *const Size) bool {
            self.visited += 1;
            return s.focused;
        }
    };
    const scale: usize = 3;
    const List = st.SumTree(Row);
    var rows: [1024]Row = @splat(.{ .height = 1 });
    rows[4].height = 0;
    rows[5].height = 0;
    rows[900].focused = true;
    var tree = try List.fromSummary(a, Size.zero(&scale));
    defer tree.deinit();
    try tree.parExtend(testing.io, &rows, &scale);
    var sequential = try List.fromSlice(a, &rows, &scale);
    defer sequential.deinit();
    try expect(sequential.eql(&tree));
    try eq(sequential.summary().*, tree.summary().*);
    try eq(3066, tree.summary().pixels);
    var c = tree.cursor(Size, &scale);
    try expect(c.seek(Height{ .logical = 4 }, .left));
    try eq(3, c.start().rows);
    try expect(c.seek(Height{ .logical = 4 }, .right));
    try eq(6, c.start().rows);
    try expect(c.seekForward(Rows{ .n = 10 }, .right));
    try eq(24, c.start().pixels);
    try eq(30, c.summary(Size, Rows{ .n = 20 }, .right).pixels);
    var focus: Focus = .{};
    var filtered = tree.filter(Size, &scale, &focus);
    filtered.next();
    try eq(900, filtered.start().rows);
    filtered.next();
    try expect(filtered.item() == null);
    filtered.prev();
    try eq(900, filtered.start().rows);
    try expect(focus.visited < 50);
}

test "property generator sizes, seed replay, packed edit on empty tree" {
    var random1 = std.Random.DefaultPrng.init(42);
    var random2 = std.Random.DefaultPrng.init(42);
    var x = try st.property_test.arbitrary(Tree, a, random1.random(), randomByte);
    defer x.deinit();
    var y = try st.property_test.arbitrary(Tree, a, random2.random(), randomByte);
    defer y.deinit();
    try expect(x.eql(&y));
    try testing.expectError(error.InvalidSizeRange, st.property_test.sumTree(Tree, a, random1.random(), randomByte, .{ .min = 2, .max = 1 }, {}));
    var tree = try Tree.init(a, {});
    defer tree.deinit();
    const edits = [_]Tree.Edit{ .{ .insert = 3 }, .{ .insert = 0 }, .{ .insert = 4 }, .{ .insert = 1 }, .{ .insert = 2 } };
    Tree.deinitItems(a, try tree.edit(&edits, {}));
    var reference = try Tree.fromSlice(a, &.{ 0, 1, 2, 3, 4 }, {});
    defer reference.deinit();
    try testing.expectEqualSlices(Stats, reference.root.childSummaries(), tree.root.childSummaries());
}

fn ownedBatch(alloc: Allocator, shared: bool) !void {
    const Map = st.TreeMap(OwnedText, OwnedText);
    var map = try Map.fromOrderedEntries(alloc, &.{
        .{ .key = txt("a"), .value = txt("A") },
        .{ .key = txt("b"), .value = txt("B") },
        .{ .key = txt("c"), .value = txt("C") },
        .{ .key = txt("d"), .value = txt("D") },
        .{ .key = txt("e"), .value = txt("E") },
        .{ .key = txt("f"), .value = txt("F") },
    });
    defer map.deinit();
    var snap = if (shared) map.clone() else null;
    defer if (snap) |*s| s.deinit();
    const root = map.tree.root;
    const old_a = map.get(txt("a")).?.bytes.ptr;
    const old_f = map.get(txt("f")).?.bytes.ptr;
    {
        errdefer {
            std.debug.assert(map.tree.root == root and map.len() == 6);
            std.debug.assert(map.get(txt("a")).?.bytes.ptr == old_a);
            std.debug.assert(map.get(txt("b")).?.eql(txt("B")));
        }
        try map.extend(&.{
            .{ .key = txt("b"), .value = txt("wrong") },
            .{ .key = txt("bb"), .value = txt("inserted") },
            .{ .key = txt("b"), .value = txt("replaced") },
        });
    }
    try eq(!shared, map.tree.root == root);
    try eq(!shared, map.get(txt("a")).?.bytes.ptr == old_a);
    try expect(map.get(txt("f")).?.bytes.ptr == old_f);
    try eq(7, map.len());
    try testing.expectEqualStrings("replaced", map.get(txt("b")).?.bytes);
    try testing.expectEqualStrings("inserted", map.get(txt("bb")).?.bytes);
    if (snap) |*s| {
        try eq(6, s.len());
        try testing.expectEqualStrings("B", s.get(txt("b")).?.bytes);
    }
}

test "insert-only batches move unique resources and copy shared leaves with transactional rollback" {
    try testing.checkAllAllocationFailures(a, ownedBatch, .{false});
    try testing.checkAllAllocationFailures(a, ownedBatch, .{true});
}

test "production base six, fully packed three levels, skew joins and cascading splits" {
    const Prod = @import("tree.zig").TreeWithBase(u8, Integers, 6);
    var values: [1728]u8 = undefined;
    for (&values, 0..) |*v, i| v.* = @truncate(i);
    var tree = try Prod.fromParIter(a, testing.io, &values, {});
    defer tree.deinit();
    try eq(2, tree.root.height);
    try eq(12, tree.root.len);
    var snap = tree.clone();
    defer snap.deinit();
    try tree.push(191, {});
    try eq(3, tree.root.height);
    try eq(1728, snap.len());
    try eq(191, tree.last().?.*);
    var prefix = try Prod.fromSlice(a, &.{ 250, 251 }, {});
    defer prefix.deinit();
    try prefix.append(&tree, {});
    try prefix.append(&snap, {});
    try eq(3459, prefix.len());
    var c = prefix.cursor(Count, {});
    try expect(c.seek(count(2), .right));
    var part = try c.slice(count(1730), .right);
    defer part.deinit();
    try expect(part.eql(&snap));
    try eq(191, c.item().?.*);
    c.next();
    var rest = try c.suffix();
    defer rest.deinit();
    try expect(rest.eql(&snap));

    var sorted = try Prod.fromItem(a, 255, {});
    defer sorted.deinit();
    var edits: [256]Prod.Edit = undefined;
    for (&edits, 0..) |*e, i| e.* = .{ .insert = @intCast(255 - i) };
    const replaced = try sorted.edit(&edits, {});
    defer Prod.deinitItems(a, replaced);
    try testing.expectEqualSlices(u8, &.{255}, replaced);
    var it = sorted.iter();
    for (0..256) |i| try eq(i, it.next().?.*);
}

test "debug views use initialized slots and show positions" {
    var tree = try Tree.fromSlice(a, &.{ 10, 20, 30, 40, 50 }, {});
    defer tree.deinit();
    var c = tree.cursor(Count, {});
    c.prev();
    const rendered = try std.fmt.allocPrint(a, "{f}", .{&c});
    defer a.free(rendered);
    try expect(std.mem.indexOf(u8, rendered, "SumTree(Internal(") != null);
    try expect(std.mem.indexOf(u8, rendered, "did_seek=true") != null);
    var set = try st.TreeSet(u8).fromOrderedEntries(
        a,
        &.{ 1, 2 },
    );
    defer set.deinit();
    const view = try std.fmt.allocPrint(a, "{f}", .{&set});
    defer a.free(view);
    try expect(std.mem.startsWith(u8, view, "TreeSet("));
}

test "ordered, noncommutative summaries stay cached across joins, slicing, splits and COW" {
    const Digits = struct {
        pub const Context = *usize;
        digits: usize = 0,
        value: u64 = 0,
        place: u64 = 1,
        pub fn zero(_: Context) @This() {
            return .{};
        }
        pub fn addSummary(self: *@This(), s: *const @This(), _: Context) void {
            self.value = self.value * s.place + s.value;
            self.place *= s.place;
            self.digits += s.digits;
        }
    };
    const Digit = struct {
        pub const Summary = Digits;
        v: u8,
        pub fn summary(self: *const @This(), calls: *usize) Digits {
            calls.* += 1;
            return .{ .digits = 1, .value = self.v, .place = 10 };
        }
        fn bump(self: *@This()) void {
            self.v += 1;
        }
    };
    const Target = struct {
        n: usize,
        pub fn cmp(self: @This(), p: *const Digits, _: *usize) std.math.Order {
            return std.math.order(self.n, p.digits);
        }
    };
    var calls: usize = 0;
    var tree = try st.SumTree(Digit).init(a, &calls);
    defer tree.deinit();
    for (1..10) |i| try tree.push(.{ .v = @intCast(i) }, &calls);
    var snapshot = tree.clone();
    defer snapshot.deinit();
    try tree.updateFirst(Digit.bump, &calls);
    try eq(10, calls);
    try eq(223456789, tree.summary().value);
    try eq(123456789, snapshot.summary().value);
    var c = tree.cursor(Digits, &calls);
    _ = c.seek(Target{ .n = 1 }, .right);
    var middle = try c.slice(Target{ .n = 8 }, .right);
    defer middle.deinit();
    try eq(2345678, middle.summary().value);
    try eq(22345678, c.start().value);
    try middle.append(&snapshot, &calls);
    try eq(2345678123456789, middle.summary().value);
    try eq(10, calls);
}

test "summaries borrowing item storage are rebound on moves, joins and path copies" {
    const Last = struct {
        p: ?*const u8 = null,
        pub fn zero() @This() {
            return .{};
        }
        pub fn addSummary(self: *@This(), s: *const @This()) void {
            self.p = s.p;
        }
    };
    const Byte = struct {
        pub const Summary = Last;
        pub const summary_borrows_item = true;
        v: u8,
        pub fn summary(self: *const @This()) Last {
            return .{ .p = &self.v };
        }
        fn bump(self: *@This()) void {
            self.v += 1;
        }
    };
    var tree = try st.SumTree(Byte).init(a, {});
    defer tree.deinit();
    for (0..25) |v| try tree.push(.{ .v = @intCast(v) }, {});
    var copy = tree.clone();
    defer copy.deinit();
    try tree.updateLast(Byte.bump, {});
    try tree.append(&copy, {});
    var c = tree.cursor(void, {});
    c.next();
    while (c.item()) |value| : (c.next()) try expect(c.itemSummary().?.p.? == &value.v);
    try expect(tree.summary().p.? == &tree.last().?.v);
    try eq(24, copy.summary().p.?.*);
}

test "snapshot readers and writers on separate handles" {
    const Worker = struct {
        fn run(snapshot: Tree, value: u8) !usize {
            var t = snapshot;
            defer t.deinit();
            try t.push(value, {});
            try t.updateFirst(increment, {});
            return t.summary().sum;
        }
    };
    var items: [256]u8 = @splat(1);
    items[0] = 2;
    var tree = try Tree.fromSlice(a, &items, {});
    defer tree.deinit();
    var futures: [8]std.Io.Future(@typeInfo(@TypeOf(Worker.run)).@"fn".return_type.?) = undefined;
    for (&futures, 0..) |*f, i| f.* = testing.io.async(Worker.run, .{ tree.clone(), @as(u8, @intCast(i)) });
    var results: [8]anyerror!usize = undefined;
    for (&futures, &results) |*f, *result| result.* = f.await(testing.io);
    for (results, 0..) |sum, i| try eq(258 + i, try sum);
    try eq(257, tree.summary().sum);
    try eq(1, tree.root.refs.load(.acquire));
}

test "maps and sets accept ordered and unsorted iterator inputs, including aliased sources" {
    const Map = st.TreeMap(i16, u8);
    var original = try Map.fromOrderedEntries(a, &.{
        .{ .key = -10, .value = 9 },
        .{ .key = 0, .value = 2 },
        .{ .key = 10, .value = 9 },
    });
    defer original.deinit();
    var pairs = original.iter();
    var copy = try Map.fromOrderedIter(a, &pairs);
    defer copy.deinit();
    var from = copy.iterFrom(-5);
    try copy.extendIter(&from);
    try expect(copy.eql(&original));
    var values = original.values();
    var set = try st.TreeSet(u8).init(a);
    defer set.deinit();
    try set.extendIter(&values);
    try eq(2, set.len());
    var keys = set.iter();
    var set2 = try st.TreeSet(u8).fromOrderedIter(a, &keys);
    defer set2.deinit();
    try expect(set2.eql(&set));
}

test "property shrinking preserves the failure and original case" {
    const Case = struct {
        fn fails(tree: *const Tree) bool {
            return tree.summary().max == 99;
        }
    };
    var original = try Tree.fromSlice(a, &.{ 1, 4, 5, 6, 4, 99, 7, 8, 9, 11 }, {});
    defer original.deinit();
    var minimal = try st.property_test.shrink(Tree, &original, 0, {}, Case.fails);
    defer minimal.deinit();
    try checkItems(&minimal, &.{99});
    try eq(10, original.len());
    var bounded = try st.property_test.shrink(Tree, &original, 3, {}, Case.fails);
    defer bounded.deinit();
    try eq(3, bounded.len());
    try expect(Case.fails(&bounded));
}
