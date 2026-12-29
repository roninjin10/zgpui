//! Ordered collections. Zig rewrite under Apache-2.0 of
//! zed-industries/gpui crates/sum_tree/src/tree_map.rs.
const std = @import("std");
const tr = @import("traits.zig");
const SumTreeWith = @import("tree.zig").SumTreeWith;
const Allocator = std.mem.Allocator;
const Error = Allocator.Error;
const Order = std.math.Order;

/// Adapt a key or a custom cmpCursor(self, key: *const K) boundary to a
/// tree position. The empty prefix is strictly before every target.
pub fn MapSeekTarget(comptime K: type, comptime Target: type) type {
    return struct {
        target: Target,

        pub fn cmp(self: @This(), position: anytype, _: void) Order {
            const key = &(position.value orelse return .gt);
            if (comptime std.meta.hasMethod(Target, "cmpCursor")) return self.target.cmpCursor(key);
            return tr.compare(@as(K, self.target), key.*);
        }
    };
}

/// Keys use numeric, lexicographic, or K.order(self, other) ordering.
/// Entries, keys and values are borrowed on input. K and V can each supply
/// cloneItem and deinitItem for independent ownership of their storage.
pub fn TreeMap(comptime K: type, comptime V: type) type {
    tr.checkOwnership(K);
    tr.checkOwnership(V);
    return struct {
        const Self = @This();

        pub const Entry = struct {
            key: K,
            value: V,

            pub fn eql(left: Entry, right: Entry) bool {
                return tr.compare(left.key, right.key) == .eq and tr.equal(left.value, right.value);
            }
        };

        // A copy of the last key, borrowing any non-inline storage from
        // the entry. Null is distinct from every key, including zero.
        const Key = struct {
            value: ?K = null,
            pub fn zero() Key {
                return .{};
            }
            pub fn addSummary(self: *Key, other: *const Key) void {
                self.* = other.*;
            }
            pub fn order(self: Key, other: Key) Order {
                const left = self.value orelse return if (other.value == null) .eq else .lt;
                return tr.compare(left, other.value orelse return .gt);
            }
        };

        const Ops = struct {
            pub const Summary = KeyType;
            pub const Key = KeyType;
            pub const summary_borrows_item = std.meta.hasFn(K, "cloneItem");

            pub fn summary(e: *const Entry) KeyType {
                return .{ .value = e.key };
            }
            pub fn key(e: *const Entry) KeyType {
                return summary(e);
            }
            pub fn cloneItem(e: *const Entry, a: Allocator) Error!Entry {
                var k = try tr.copy(K, &e.key, a);
                errdefer tr.drop(K, &k, a);
                return .{ .key = k, .value = try tr.copy(V, &e.value, a) };
            }
            pub fn deinitItem(e: *Entry, a: Allocator) void {
                tr.drop(K, &e.key, a);
                tr.drop(V, &e.value, a);
            }
        };
        const KeyType = Key;
        const Tree = SumTreeWith(Entry, Ops);
        tree: Tree,

        pub fn init(a: Allocator) Error!Self {
            return .{ .tree = try Tree.init(a, {}) };
        }

        /// Entries must already be in strictly increasing key order.
        pub fn fromOrderedEntries(a: Allocator, entries: []const Entry) Error!Self {
            return .{ .tree = try Tree.fromSlice(a, entries, {}) };
        }

        pub fn fromOrderedIter(a: Allocator, entries: anytype) Error!Self {
            return .{ .tree = try Tree.fromIter(a, entries, {}) };
        }

        pub fn clone(self: *const Self) Self {
            return .{ .tree = self.tree.clone() };
        }

        pub fn deinit(self: *Self) void {
            self.tree.deinit();
        }

        /// Release an owned value returned by remove or insertOrReplace.
        pub fn deinitValue(value: *V, a: Allocator) void {
            tr.drop(V, value, a);
        }

        pub fn eql(self: *const Self, other: *const Self) bool {
            return self.tree.eql(&other.tree);
        }

        pub fn len(self: *const Self) usize {
            return self.tree.len();
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.tree.isEmpty();
        }

        pub fn containsKey(self: *const Self, key: K) bool {
            return self.get(key) != null;
        }

        pub fn get(self: *const Self, key: K) ?*const V {
            const e = self.tree.get(.{ .value = key }, {}) orelse return null;
            return &e.value;
        }

        pub fn insert(self: *Self, key: K, value: V) Error!void {
            if (try self.insertOrReplace(key, value)) |old| {
                var v = old;
                deinitValue(&v, self.tree.allocator);
            }
        }

        pub fn insertOrReplace(self: *Self, key: K, value: V) Error!?V {
            var old = try self.tree.insertOrReplace(.{ .key = key, .value = value }, {}) orelse return null;
            tr.drop(K, &old.key, self.tree.allocator);
            return old.value;
        }

        /// Later entries take precedence, even within the same batch.
        pub fn extend(self: *Self, entries: []const Entry) Error!void {
            const a = self.tree.allocator;
            const edits = try a.alloc(Tree.Edit, entries.len);
            defer a.free(edits);
            for (edits, entries) |*edit, e| edit.* = .{ .insert = e };
            Tree.deinitItems(a, try self.tree.editScratch(edits, {}));
        }

        /// Batch an iterator yielding entries or entry pointers. Storage
        /// borrowed by keys or values must stay live until this call returns.
        pub fn extendIter(self: *Self, entries: anytype) Error!void {
            const a = self.tree.allocator;
            var edits: std.ArrayList(Tree.Edit) = .empty;
            defer edits.deinit(a);
            while (entries.next()) |entry| {
                const e = if (@TypeOf(entry) == Entry) entry else entry.*;
                try edits.append(a, .{ .insert = e });
            }
            Tree.deinitItems(a, try self.tree.editScratch(edits.items, {}));
        }

        pub fn insertTree(self: *Self, other: *const Self) Error!void {
            if (self.isEmpty()) return self.tree.append(&other.tree, {});
            if (self.tree.root == other.tree.root or other.isEmpty()) return;
            if (tr.compare(self.last().?.key, other.first().?.key) == .lt)
                return self.tree.append(&other.tree, {});
            const a = self.tree.allocator;
            const edits = try a.alloc(Tree.Edit, other.len());
            defer a.free(edits);
            var it = other.iter();
            for (edits) |*e| e.* = .{ .insert = it.next().?.* };
            Tree.deinitItems(a, try self.tree.editScratch(edits, {}));
        }

        pub fn clear(self: *Self) Error!void {
            if (self.isEmpty()) return;
            const empty = try init(self.tree.allocator);
            self.deinit();
            self.* = empty;
        }

        pub fn remove(self: *Self, key: K) Error!?V {
            var old = try self.tree.remove(.{ .value = key }, {}) orelse return null;
            tr.drop(K, &old.key, self.tree.allocator);
            return old.value;
        }

        /// Erase [start, end). Boundaries may be keys or custom targets.
        /// Reversed and empty ranges leave the tree untouched.
        pub fn removeRange(self: *Self, start: anytype, end: anytype) Error!void {
            const lo = MapSeekTarget(K, @TypeOf(start)){ .target = start };
            const hi = MapSeekTarget(K, @TypeOf(end)){ .target = end };
            var c = self.tree.cursor(Key, {});
            _ = c.seek(lo, .left);
            if (c.item() == null or hi.cmp(&c.position, {}) == .lt) return;
            const begin = c.index();
            _ = c.seekForward(hi, .left);
            if (c.index() == begin) return;
            var prefix = self.tree.cursor(Key, {});
            var result = try prefix.slice(lo, .left);
            errdefer result.deinit();
            try c.appendSuffix(&result);
            self.tree.deinit();
            self.tree = result;
        }

        /// Greatest entry whose key is at most key.
        pub fn closest(self: *const Self, key: K) ?*const Entry {
            var c = self.tree.cursor(Key, {});
            _ = c.seek(Key{ .value = key }, .right);
            return c.prevItem();
        }

        /// Invoke f(*V) once if present, returning its result.
        pub fn update(self: *Self, key: K, f: anytype) Error!?tr.CallResult(@TypeOf(f)) {
            var c = self.tree.cursor(Key, {});
            if (!c.seek(Key{ .value = key }, .left) or c.item() == null) return null;
            const Adapter = struct {
                callback: tr.callable(@TypeOf(f)),
                pub fn call(adapter: *const @This(), e: *Entry) tr.CallResult(@TypeOf(f)) {
                    return tr.invoke(adapter.callback, .{&e.value});
                }
            };
            const adapter = Adapter{ .callback = f };
            return try self.tree.updateAt(c.index(), &adapter, {});
        }

        pub fn retain(self: *Self, predicate: anytype) Error!void {
            const Filtered = struct {
                inner: Tree.Iter,
                pred: tr.callable(@TypeOf(predicate)),
                pub fn next(it: *@This()) ?*const Entry {
                    while (it.inner.next()) |e| if (tr.invoke(it.pred, .{ &e.key, &e.value })) return e;
                    return null;
                }
            };
            var kept = Filtered{ .inner = self.iter(), .pred = predicate };
            const result = try fromOrderedIter(self.tree.allocator, &kept);
            self.deinit();
            self.* = result;
        }

        pub fn first(self: *const Self) ?*const Entry {
            return self.tree.first();
        }

        pub fn last(self: *const Self) ?*const Entry {
            return self.tree.last();
        }

        pub const Iter = Tree.Iter;
        pub fn iter(self: *const Self) Iter {
            return self.tree.iter();
        }

        pub const RangeIter = struct {
            cursor: Tree.Cursor(Key),
            pub fn next(it: *RangeIter) ?*const Entry {
                return it.cursor.nextValue();
            }
        };

        pub fn iterFrom(self: *const Self, key: K) RangeIter {
            var c = self.tree.cursor(Key, {});
            _ = c.seek(Key{ .value = key }, .left);
            return .{ .cursor = c };
        }

        pub const Values = struct {
            inner: Iter,
            pub fn next(it: *Values) ?*const V {
                const e = it.inner.next() orelse return null;
                return &e.value;
            }
        };

        pub fn values(self: *const Self) Values {
            return .{ .inner = self.iter() };
        }

        pub fn format(self: *const Self, w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.writeByte('{');
            var it = self.iter();
            var separator = false;
            while (it.next()) |e| {
                if (separator) try w.writeAll(", ");
                try w.print("{any}: {any}", .{ e.key, e.value });
                separator = true;
            }
            try w.writeByte('}');
        }
    };
}

/// A persistent ordered set with the same key conventions as TreeMap.
pub fn TreeSet(comptime K: type) type {
    return struct {
        const Self = @This();
        const Map = TreeMap(K, void);
        map: Map,

        pub fn init(a: Allocator) Error!Self {
            return .{ .map = try Map.init(a) };
        }

        const SliceIter = struct {
            rest: []const K,
            pub fn next(it: *SliceIter) ?K {
                if (it.rest.len == 0) return null;
                defer it.rest = it.rest[1..];
                return it.rest[0];
            }
        };

        fn Entries(comptime I: type) type {
            return struct {
                keys: I,
                pub fn next(it: *@This()) ?Map.Entry {
                    const k = it.keys.next() orelse return null;
                    return .{ .key = if (@TypeOf(k) == K) k else k.*, .value = {} };
                }
            };
        }

        pub fn fromOrderedEntries(a: Allocator, keys: []const K) Error!Self {
            var it = SliceIter{ .rest = keys };
            return fromOrderedIter(a, &it);
        }

        pub fn fromOrderedIter(a: Allocator, keys: anytype) Error!Self {
            var input = Entries(@TypeOf(keys)){ .keys = keys };
            return .{ .map = try Map.fromOrderedIter(a, &input) };
        }

        pub fn clone(self: *const Self) Self {
            return .{ .map = self.map.clone() };
        }

        pub fn deinit(self: *Self) void {
            self.map.deinit();
        }

        pub fn eql(self: *const Self, other: *const Self) bool {
            return self.map.eql(&other.map);
        }

        pub fn len(self: *const Self) usize {
            return self.map.len();
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.map.isEmpty();
        }

        pub fn insert(self: *Self, key: K) Error!void {
            try self.map.insert(key, {});
        }

        pub fn remove(self: *Self, key: K) Error!bool {
            return try self.map.remove(key) != null;
        }

        pub fn extend(self: *Self, keys: []const K) Error!void {
            var it = SliceIter{ .rest = keys };
            try self.extendIter(&it);
        }

        pub fn extendIter(self: *Self, keys: anytype) Error!void {
            var input = Entries(@TypeOf(keys)){ .keys = keys };
            try self.map.extendIter(&input);
        }

        pub fn contains(self: *const Self, key: K) bool {
            return self.map.containsKey(key);
        }

        fn Keys(comptime I: type) type {
            return struct {
                inner: I,
                pub fn next(it: *@This()) ?*const K {
                    const e = it.inner.next() orelse return null;
                    return &e.key;
                }
            };
        }

        pub fn iter(self: *const Self) Keys(Map.Iter) {
            return .{ .inner = self.map.iter() };
        }

        pub fn iterFrom(self: *const Self, key: K) Keys(Map.RangeIter) {
            return .{ .inner = self.map.iterFrom(key) };
        }

        pub fn format(self: *const Self, w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.writeAll("TreeSet(");
            try self.map.format(w);
            try w.writeByte(')');
        }
    };
}
