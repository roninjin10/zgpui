//! Persistent B+ tree. Zig rewrite under Apache-2.0 of
//! crates/sum_tree/src/sum_tree.rs in zed-industries/gpui.
const std = @import("std");
const tr = @import("traits.zig");
const cursors = @import("cursor.zig");
const Allocator = std.mem.Allocator;
const Error = Allocator.Error;
const Bias = tr.Bias;
const assert = std.debug.assert;

pub const TREE_BASE = if (@import("builtin").is_test) 2 else 6;

/// A summarized sequence with O(1) snapshots and path-local copy-on-write.
pub fn SumTreeWith(comptime T: type, comptime Ops: type) type {
    return TreeWithBase(T, Ops, TREE_BASE);
}

/// Also instantiate the production fanout in tests that stress small nodes.
pub fn TreeWithBase(comptime T: type, comptime Ops: type, comptime base: usize) type {
    if (base < 2) @compileError("a branch must admit at least two children");
    tr.checkOwnership(Ops);
    return struct {
        const capacity = 2 * base;

        fn groups(n: usize) usize {
            return n / capacity + @intFromBool(n % capacity != 0);
        }

        fn groupSize(n: usize, i: usize) usize {
            const count = groups(n);
            return n / count + @as(usize, @intFromBool(i < n % count));
        }

        const Self = @This();
        pub const Item = T;
        pub const Summary = Ops.Summary;
        pub const Context = tr.Context(Summary);
        pub const Key = if (@hasDecl(Ops, "Key")) Ops.Key else void;
        pub const Iter = cursors.Iter(Self);
        pub const max_depth = @bitSizeOf(usize) + 1;
        // A summary borrowing its own item must be rebound after a move or
        // deep copy. Independent value summaries can be reused verbatim.
        const rebind = if (@hasDecl(Ops, "summary_borrows_item")) Ops.summary_borrows_item else std.meta.hasFn(Ops, "cloneItem");

        allocator: Allocator,
        root: *Node,

        pub const Edit = union(enum) {
            insert: T,
            remove: Key,

            pub fn key(e: *const Edit) Key {
                return switch (e.*) {
                    .insert => |*v| Ops.key(v),
                    .remove => |k| k,
                };
            }

            fn less(_: void, a: Edit, b: Edit) bool {
                return tr.compare(a.key(), b.key()) == .lt;
            }
        };

        fn summarize(value: *const T, cx: Context) Summary {
            return if (comptime tr.arity(Ops.summary) == 1) Ops.summary(value) else Ops.summary(value, cx);
        }

        /// Nodes own all initialized slots below len. Child summaries are
        /// stored contiguously to seek without reading unvisited children.
        pub const Node = struct {
            refs: std.atomic.Value(usize),
            allocator: Allocator,
            height: u8,
            len: usize,
            count: usize,
            total: Summary,
            summaries: [capacity]Summary,
            data: union {
                leaf: [capacity]T,
                children: [capacity]*Node,
            },

            fn create(a: Allocator, height: u8, initial: Summary) Error!*Node {
                if (height >= max_depth) return error.OutOfMemory;
                const n = try a.create(Node);
                n.* = .{
                    .refs = .init(1),
                    .allocator = a,
                    .height = height,
                    .len = 0,
                    .count = 0,
                    .total = initial,
                    .summaries = undefined,
                    .data = if (height == 0) .{ .leaf = undefined } else .{ .children = undefined },
                };
                return n;
            }

            pub fn format(n: *const Node, w: *std.Io.Writer) std.Io.Writer.Error!void {
                if (n.height == 0) {
                    try w.print("Leaf(summary={any}, items={any}, item_summaries={any})", .{ n.total, n.data.leaf[0..n.len], n.childSummaries() });
                    return;
                }
                try w.print("Internal(height={d}, summary={any}, child_summaries={any}, children=[", .{ n.height, n.total, n.childSummaries() });
                for (n.data.children[0..n.len], 0..) |child, i| {
                    if (i != 0) try w.writeAll(", ");
                    try child.format(w);
                }
                try w.writeAll("])");
            }

            fn retain(n: *Node) *Node {
                if (n.refs.fetchAdd(1, .monotonic) >= std.math.maxInt(isize)) @panic("too many SumTree references");
                return n;
            }

            fn release(n: *Node) void {
                if (n.refs.fetchSub(1, .acq_rel) != 1) return;
                if (n.height == 0) {
                    for (n.data.leaf[0..n.len]) |*it| tr.drop(Ops, it, n.allocator);
                } else {
                    for (n.data.children[0..n.len]) |child| child.release();
                }
                n.allocator.destroy(n);
            }

            fn unique(n: *const Node, a: Allocator) bool {
                return n.allocator.ptr == a.ptr and n.allocator.vtable == a.vtable and n.refs.load(.acquire) == 1;
            }

            pub fn childSummaries(n: *const Node) []const Summary {
                return n.summaries[0..n.len];
            }

            pub fn outerLeaf(n: *const Node, right: bool) *const Node {
                var p = n;
                while (p.height != 0) p = p.data.children[if (right) p.len - 1 else 0];
                return p;
            }

            fn recompute(n: *Node, cx: Context) void {
                n.total = tr.zero(Summary, cx);
                n.count = if (n.height == 0) n.len else 0;
                for (0..n.len) |i| {
                    if (n.height != 0) {
                        const child = n.data.children[i];
                        n.count += child.count;
                        n.summaries[i] = child.total;
                    }
                    tr.add(&n.total, &n.summaries[i], cx);
                }
            }

            fn addItem(n: *Node, value: *const T, cx: Context) Error!void {
                try n.addCached(value, null, cx);
            }

            fn addCached(n: *Node, value: *const T, cached: ?*const Summary, cx: Context) Error!void {
                const i = n.len;
                n.data.leaf[i] = try tr.copy(Ops, value, n.allocator);
                n.len += 1;
                n.count += 1;
                n.summaries[i] = if (!rebind and cached != null) cached.?.* else summarize(&n.data.leaf[i], cx);
                tr.add(&n.total, &n.summaries[i], cx);
            }

            fn copyRange(n: *Node, source: *const Node, start: usize, end: usize, cx: Context) Error!void {
                for (start..end) |i| try n.addCached(&source.data.leaf[i], &source.summaries[i], cx);
            }

            fn subleaf(a: Allocator, source: *const Node, start: usize, end: usize, cx: Context) Error!*Node {
                const n = try create(a, 0, tr.zero(Summary, cx));
                errdefer n.release();
                try n.copyRange(source, start, end, cx);
                return n;
            }

            // Transfers one reference to the parent.
            fn addChild(n: *Node, child: *Node, cx: Context) void {
                assert(n.height == child.height + 1 and child.count > 0);
                n.data.children[n.len] = child;
                n.summaries[n.len] = child.total;
                n.len += 1;
                n.count += child.count;
                tr.add(&n.total, &child.total, cx);
            }

            fn leaf(a: Allocator, values: []const T, cx: Context) Error!*Node {
                const n = try create(a, 0, tr.zero(Summary, cx));
                errdefer n.release();
                for (values) |*value| try n.addItem(value, cx);
                return n;
            }

            fn parent(a: Allocator, children: []const *Node, cx: Context) Error!*Node {
                const n = try create(a, children[0].height + 1, tr.zero(Summary, cx));
                for (children) |child| n.addChild(child.retain(), cx);
                return n;
            }

            fn duplicate(n: *Node, a: Allocator, cx: Context) Error!*Node {
                return if (n.height == 0) subleaf(a, n, 0, n.len, cx) else parent(a, n.data.children[0..n.len], cx);
            }
        };

        pub fn init(a: Allocator, cx: Context) Error!Self {
            return fromSummary(a, tr.zero(Summary, cx));
        }

        /// Construct an empty tree without requiring a context.
        pub fn fromSummary(a: Allocator, initial: Summary) Error!Self {
            return .{ .allocator = a, .root = try Node.create(a, 0, initial) };
        }

        pub fn fromItem(a: Allocator, value: T, cx: Context) Error!Self {
            return fromSlice(a, &.{value}, cx);
        }

        pub fn clone(self: *const Self) Self {
            return .{ .allocator = self.allocator, .root = self.root.retain() };
        }

        pub fn deinit(self: *Self) void {
            self.root.release();
            self.* = undefined;
        }

        fn replace(self: *Self, root: *Node) void {
            self.root.release();
            self.root = root;
        }

        /// Destroy a value returned from remove or insertOrReplace.
        pub fn deinitItem(value: *T, a: Allocator) void {
            tr.drop(Ops, value, a);
        }

        /// Destroy the owned slice returned by items or edit.
        pub fn deinitItems(a: Allocator, values: []T) void {
            for (values) |*v| tr.drop(Ops, v, a);
            a.free(values);
        }

        pub fn items(self: *const Self, a: Allocator) Error![]T {
            const result = try a.alloc(T, self.len());
            var written: usize = 0;
            errdefer {
                for (result[0..written]) |*v| tr.drop(Ops, v, a);
                a.free(result);
            }
            var it = self.iter();
            while (it.next()) |v| : (written += 1) result[written] = try tr.copy(Ops, v, a);
            return result;
        }

        pub fn format(self: *const Self, w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.print("SumTree({f})", .{self.root});
        }

        pub fn eql(self: *const Self, other: *const Self) bool {
            if (self.root == other.root) return true;
            if (self.len() != other.len()) return false;
            var left = self.iter();
            var right = other.iter();
            while (left.next()) |v| if (!tr.equal(v.*, right.next().?.*)) return false;
            return true;
        }

        pub fn len(self: *const Self) usize {
            return self.root.count;
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.len() == 0;
        }

        pub fn first(self: *const Self) ?*const T {
            if (self.isEmpty()) return null;
            return &self.root.outerLeaf(false).data.leaf[0];
        }

        pub fn last(self: *const Self) ?*const T {
            if (self.isEmpty()) return null;
            const n = self.root.outerLeaf(true);
            return &n.data.leaf[n.len - 1];
        }

        pub fn lastSummary(self: *const Self) ?*const Summary {
            if (self.isEmpty()) return null;
            const n = self.root.outerLeaf(true);
            return &n.summaries[n.len - 1];
        }

        pub fn summary(self: *const Self) *const Summary {
            return &self.root.total;
        }

        pub fn extent(self: *const Self, comptime D: type, cx: Context) D {
            return tr.fromSummary(D, self.summary(), cx);
        }

        pub fn iter(self: *const Self) Iter {
            return Iter.init(self);
        }

        pub fn Cursor(comptime D: type) type {
            return cursors.Cursor(Self, D);
        }

        pub fn cursor(self: *const Self, comptime D: type, cx: Context) Cursor(D) {
            return Cursor(D).init(self, cx);
        }

        pub fn FilterCursor(comptime D: type, comptime F: type) type {
            return cursors.FilterCursor(Self, D, tr.callable(F));
        }

        pub fn filter(self: *const Self, comptime D: type, cx: Context, predicate: anytype) FilterCursor(D, @TypeOf(predicate)) {
            return .{ .cursor = self.cursor(D, cx), .predicate = predicate };
        }

        pub fn Match(comptime D: type) type {
            return struct { start: D, end: D, item: ?*const T, prev: ?*const T = null };
        }

        /// A stackless lookup. Empty results have start == end.
        pub fn find(self: *const Self, comptime D: type, cx: Context, target: anytype, bias: Bias) Match(D) {
            return self.lookup(D, cx, target, bias, false);
        }

        pub fn findWithPrev(self: *const Self, comptime D: type, cx: Context, target: anytype, bias: Bias) Match(D) {
            return self.lookup(D, cx, target, bias, true);
        }

        pub fn findExact(self: *const Self, comptime D: type, cx: Context, target: anytype, bias: Bias) Match(D) {
            const result = self.find(D, cx, target, bias);
            if (tr.cmp(target, if (bias == .left) &result.end else &result.start, cx) == .eq) return result;
            return .{ .start = result.start, .end = result.start, .item = null };
        }

        fn lookup(self: *const Self, comptime D: type, cx: Context, target: anytype, bias: Bias, comptime previous: bool) Match(D) {
            const end = self.extent(D, cx);
            if (bias.skip(tr.cmp(target, &end, cx))) return .{ .start = end, .end = end, .item = null };
            var pos = tr.zero(D, cx);
            var n: *const Node = self.root;
            var prev_node: ?*const Node = null;
            descend: while (true) {
                for (n.childSummaries(), 0..) |*s, i| {
                    const next = tr.withAddedSummary(pos, s, cx);
                    if (!bias.skip(tr.cmp(target, &next, cx))) {
                        if (n.height != 0) {
                            n = n.data.children[i];
                            continue :descend;
                        }
                        var result = Match(D){ .start = pos, .end = next, .item = &n.data.leaf[i] };
                        if (previous) {
                            if (i > 0) {
                                result.prev = &n.data.leaf[i - 1];
                            } else if (prev_node) |prev| {
                                const leaf = prev.outerLeaf(true);
                                result.prev = &leaf.data.leaf[leaf.len - 1];
                            }
                        }
                        return result;
                    }
                    if (previous and n.height != 0) prev_node = n.data.children[i];
                    pos = next;
                }
                return .{ .start = pos, .end = pos, .item = null };
            }
        }

        // Bottom-up packing leaves only the final node of a level short.
        const Nodes = struct {
            list: std.ArrayList(*Node) = .empty,

            fn deinit(nodes: *Nodes, a: Allocator) void {
                for (nodes.list.items) |n| n.release();
                nodes.list.deinit(a);
            }

            fn take(nodes: *Nodes, a: Allocator, n: *Node) Error!void {
                errdefer n.release();
                try nodes.list.append(a, n);
            }

            fn group(nodes: *Nodes, a: Allocator, cx: Context, out: *Nodes) Error!void {
                const children = nodes.list.items;
                var start: usize = 0;
                for (0..groups(children.len)) |_| {
                    const size = @min(capacity, children.len - start);
                    try out.take(a, try Node.parent(a, children[start..][0..size], cx));
                    start += size;
                }
            }

            fn finish(nodes: *Nodes, a: Allocator, cx: Context) Error!*Node {
                if (nodes.list.items.len == 0) return Node.leaf(a, &.{}, cx);
                while (nodes.list.items.len > 1) {
                    var parents: Nodes = .{};
                    errdefer parents.deinit(a);
                    try nodes.group(a, cx, &parents);
                    nodes.deinit(a);
                    nodes.* = parents;
                }
                return nodes.list.pop().?;
            }
        };

        /// Build from a slice, array, or iterator pointer. Stop permanently
        /// at the first null. Iterator results are borrowed until next().
        pub fn fromIter(a: Allocator, input: anytype, cx: Context) Error!Self {
            const I = @TypeOf(input);
            if (@typeInfo(I) == .array) return fromSlice(a, &input, cx);
            if (comptime !std.meta.hasMethod(I, "next")) return fromSlice(a, input, cx);
            var nodes: Nodes = .{};
            defer nodes.deinit(a);
            while (input.next()) |v| {
                if (nodes.list.items.len == 0 or nodes.list.items[nodes.list.items.len - 1].len == capacity) {
                    try nodes.take(a, try Node.create(a, 0, tr.zero(Summary, cx)));
                }
                const n = nodes.list.items[nodes.list.items.len - 1];
                try n.addItem(if (@TypeOf(v) == T) &v else v, cx);
            }
            return .{ .allocator = a, .root = try nodes.finish(a, cx) };
        }

        pub fn fromSlice(a: Allocator, values: []const T, cx: Context) Error!Self {
            return build(a, values, cx, null);
        }

        /// Indexed parallel construction. The allocator, context and item
        /// operations must be thread-safe. std.Io may run tasks synchronously.
        pub fn fromParIter(a: Allocator, io: std.Io, values: []const T, cx: Context) Error!Self {
            return build(a, values, cx, io);
        }

        fn build(a: Allocator, values: []const T, cx: Context, io: ?std.Io) Error!Self {
            var height: u8 = 0;
            var stride: usize = 1;
            while (values.len > stride *| capacity) {
                stride *= capacity;
                height += 1;
            }
            return .{ .allocator = a, .root = try packedNode(a, values, cx, height, stride, io, 8) };
        }

        fn packedNode(a: Allocator, values: []const T, cx: Context, height: u8, stride: usize, io: ?std.Io, budget: usize) Error!*Node {
            if (height == 0) return Node.leaf(a, values, cx);
            const n = try Node.create(a, height, tr.zero(Summary, cx));
            errdefer n.release();
            var start: usize = 0;
            if (io != null and budget > 1 and values.len > capacity * 4) {
                const width = 1 + (values.len - 1) / stride;
                var futures: [capacity]std.Io.Future(Error!*Node) = undefined;
                for (futures[0..width]) |*future| {
                    const end = @min(values.len, start +| stride);
                    future.* = io.?.async(packedNode, .{ a, values[start..end], cx, height - 1, stride / capacity, io, budget / width });
                    start = end;
                }
                // Join every task even if one allocation failed.
                var failed = false;
                for (futures[0..width]) |*future| {
                    if (future.await(io.?)) |child| n.addChild(child, cx) else |_| {
                        failed = true;
                    }
                }
                if (failed) return error.OutOfMemory;
            } else {
                while (start < values.len) {
                    const end = @min(values.len, start +| stride);
                    n.addChild(try packedNode(a, values[start..end], cx, height - 1, stride / capacity, null, 1), cx);
                    start = end;
                }
            }
            return n;
        }

        pub fn extend(self: *Self, input: anytype, cx: Context) Error!void {
            var other = try fromIter(self.allocator, input, cx);
            defer other.deinit();
            try self.append(&other, cx);
        }

        pub fn parExtend(self: *Self, io: std.Io, values: []const T, cx: Context) Error!void {
            var other = try fromParIter(self.allocator, io, values, cx);
            defer other.deinit();
            try self.append(&other, cx);
        }

        const Parts = struct {
            left: *Node,
            right: ?*Node = null,

            fn release(p: Parts) void {
                p.left.release();
                if (p.right) |r| r.release();
            }
        };

        fn splitChildren(a: Allocator, children: []const *Node, cx: Context) Error!Parts {
            const mid = if (children.len <= capacity) children.len else (children.len + 1) / 2;
            const left = try Node.parent(a, children[0..mid], cx);
            errdefer left.release();
            return .{ .left = left, .right = if (mid == children.len) null else try Node.parent(a, children[mid..], cx) };
        }

        // Join at matching heights and rebuild only the boundary spine.
        // Never mutate either input, even when they alias one another.
        fn join(a: Allocator, l: *Node, r: *Node, cx: Context) Error!Parts {
            var children: [2 * capacity]*Node = undefined;
            if (l.height == r.height) {
                const size = l.len + r.len;
                if (size > capacity and l.len >= base and r.len >= base)
                    return .{ .left = l.retain(), .right = r.retain() };
                if (l.height == 0) {
                    const mid = if (size <= capacity) size else (size + 1) / 2;
                    const left = try Node.subleaf(a, l, 0, @min(mid, l.len), cx);
                    errdefer left.release();
                    try left.copyRange(r, 0, mid -| l.len, cx);
                    if (mid == size) return .{ .left = left };
                    const right = try Node.subleaf(a, l, @min(mid, l.len), l.len, cx);
                    errdefer right.release();
                    try right.copyRange(r, mid -| l.len, r.len, cx);
                    return .{ .left = left, .right = right };
                }
                @memcpy(children[0..l.len], l.data.children[0..l.len]);
                @memcpy(children[l.len..size], r.data.children[0..r.len]);
                return splitChildren(a, children[0..size], cx);
            }
            const prepend = l.height < r.height;
            const large = if (prepend) r else l;
            const small = if (prepend) l else r;
            const direct = small.height + 1 == large.height and small.len >= base;
            const before = if (prepend) 0 else large.len - @as(usize, @intFromBool(!direct));
            const after = if (prepend) @as(usize, @intFromBool(!direct)) else large.len;
            const boundary = if (direct)
                Parts{ .left = small.retain() }
            else if (prepend)
                try join(a, small, large.data.children[0], cx)
            else
                try join(a, large.data.children[large.len - 1], small, cx);
            defer boundary.release();
            @memcpy(children[0..before], large.data.children[0..before]);
            children[before] = boundary.left;
            var size = before + 1;
            if (boundary.right) |right| {
                children[size] = right;
                size += 1;
            }
            @memcpy(children[size..][0 .. large.len - after], large.data.children[after..large.len]);
            return splitChildren(a, children[0 .. size + large.len - after], cx);
        }

        /// Append a borrowed tree, preserving both snapshots on failure.
        pub fn append(self: *Self, other: *const Self, cx: Context) Error!void {
            try self.appendNode(other.root, cx);
        }

        pub fn appendNode(self: *Self, n: *Node, cx: Context) Error!void {
            if (self.isEmpty()) return self.replace(n.retain());
            if (n.count == 0) return;
            if (n.count > std.math.maxInt(usize) - self.len()) return error.OutOfMemory;
            const pair = try join(self.allocator, self.root, n, cx);
            if (pair.right) |right| {
                defer pair.release();
                self.replace(try Node.parent(self.allocator, &.{ pair.left, right }, cx));
            } else self.replace(pair.left);
        }

        /// Append a borrowed run from a single leaf.
        pub fn appendLeaf(self: *Self, n: *Node, start: usize, end: usize, cx: Context) Error!void {
            if (end == start) return;
            if (start == 0 and end == n.len) return self.appendNode(n, cx);
            const piece = try Node.subleaf(self.allocator, n, start, end, cx);
            defer piece.release();
            try self.appendNode(piece, cx);
        }

        // The path records how many consecutive full nodes end at the leaf.
        // Reserve split storage before committing any mutation, so that no
        // allocator or cloning failure can leave a half-inserted key.
        const Path = struct {
            indices: [max_depth]usize = undefined,
            splits: usize = 0,

            fn locate(root: *Node, rank: usize, insertion: bool) Path {
                var result: Path = .{};
                var n = root;
                var remaining = rank;
                while (true) {
                    if (insertion and n.len == capacity) result.splits += 1 else result.splits = 0;
                    if (n.height == 0) {
                        result.indices[0] = remaining;
                        return result;
                    }
                    var i: usize = 0;
                    while (i + 1 < n.len and remaining >= n.data.children[i].count) : (i += 1) {
                        remaining -= n.data.children[i].count;
                    }
                    result.indices[n.height] = i;
                    n = n.data.children[i];
                }
            }
        };

        /// Unshared nodes stay in place. A copied parent retains its children,
        /// which forces copying down the rest of the modified path.
        fn makeUnique(a: Allocator, slot: **Node, path: *const Path, cx: Context) Error!void {
            const old = slot.*;
            const n = if (old.unique(a)) old else try old.duplicate(a, cx);
            errdefer if (n != old) n.release();
            if (n.height > 0) try makeUnique(a, &n.data.children[path.indices[n.height]], path, cx);
            if (n != old) {
                slot.* = n;
                old.release();
            }
        }

        fn insertAt(self: *Self, rank: usize, value: *const T, replace_old: bool, cx: Context) Error!?T {
            if (!replace_old and self.len() == std.math.maxInt(usize)) return error.OutOfMemory;
            const path = Path.locate(self.root, rank, !replace_old);
            const a = self.allocator;
            var owned = try tr.copy(Ops, value, a);
            errdefer tr.drop(Ops, &owned, a);
            const grow = path.splits > self.root.height;
            var spare: [max_depth + 1]*Node = undefined;
            var made: usize = 0;
            errdefer for (spare[0..made]) |n| n.release();
            while (made < path.splits + @as(usize, @intFromBool(grow))) : (made += 1) {
                spare[made] = try Node.create(a, @intCast(made), tr.zero(Summary, cx));
            }
            try makeUnique(a, &self.root, &path, cx);
            var removed: ?T = null;
            insertRecursive(self.root, &path, &spare, owned, replace_old, &removed, cx);
            if (grow) {
                const parent = spare[path.splits];
                parent.addChild(self.root, cx);
                parent.addChild(spare[path.splits - 1], cx);
                self.root = parent;
            }
            return removed;
        }

        fn insertRecursive(n: *Node, path: *const Path, spare: []const *Node, value: T, replace_old: bool, removed: *?T, cx: Context) void {
            const h = n.height;
            const i = path.indices[h];
            if (h != 0) {
                insertRecursive(n.data.children[i], path, spare, value, replace_old, removed, cx);
                if (path.splits >= h) {
                    insertSlot(*Node, &n.data.children, &n.len, i + 1, spare[h - 1], if (path.splits > h) &spare[h].data.children else null);
                }
            } else {
                if (replace_old) {
                    removed.* = n.data.leaf[i];
                    n.data.leaf[i] = value;
                    n.summaries[i] = summarize(&n.data.leaf[i], cx);
                } else {
                    var old_len = n.len;
                    insertSlot(T, &n.data.leaf, &n.len, i, value, if (path.splits > 0) &spare[0].data.leaf else null);
                    if (rebind) {
                        for (@min(i, n.len)..n.len) |j| n.summaries[j] = summarize(&n.data.leaf[j], cx);
                    } else {
                        const inserted = if (i < n.len) &n.data.leaf[i] else &spare[0].data.leaf[i - n.len];
                        insertSlot(Summary, &n.summaries, &old_len, i, summarize(inserted, cx), if (path.splits > 0) &spare[0].summaries else null);
                    }
                }
            }
            n.recompute(cx);
            if (path.splits > h) {
                const right = spare[h];
                right.len = base;
                if (rebind and h == 0) for (0..right.len) |j| {
                    right.summaries[j] = summarize(&right.data.leaf[j], cx);
                };
                right.recompute(cx);
            }
        }

        fn insertSlot(comptime U: type, values: *[capacity]U, size: *usize, i: usize, value: U, right: ?*[capacity]U) void {
            if (right) |r| {
                var full: [capacity + 1]U = undefined;
                @memcpy(full[0..i], values[0..i]);
                full[i] = value;
                @memcpy(full[i + 1 ..], values[i..]);
                @memcpy(values[0 .. base + 1], full[0 .. base + 1]);
                @memcpy(r[0..base], full[base + 1 ..]);
                size.* = base + 1;
            } else {
                std.mem.copyBackwards(U, values[i + 1 .. size.* + 1], values[i..size.*]);
                values[i] = value;
                size.* += 1;
            }
        }

        pub fn push(self: *Self, value: T, cx: Context) Error!void {
            _ = try self.insertAt(self.len(), &value, false, cx);
        }

        pub fn updateFirst(self: *Self, f: anytype, cx: Context) Error!void {
            if (!self.isEmpty()) try self.updateAt(0, f, cx);
        }

        pub fn updateLast(self: *Self, f: anytype, cx: Context) Error!void {
            if (!self.isEmpty()) try self.updateAt(self.len() - 1, f, cx);
        }

        /// The callback runs once, after all fallible allocations.
        pub fn updateAt(self: *Self, rank: usize, f: anytype, cx: Context) Error!tr.CallResult(@TypeOf(f)) {
            assert(rank < self.len());
            const path = Path.locate(self.root, rank, false);
            try makeUnique(self.allocator, &self.root, &path, cx);
            return updateRecursive(self.root, &path, f, cx);
        }

        fn updateRecursive(n: *Node, path: *const Path, f: anytype, cx: Context) tr.CallResult(@TypeOf(f)) {
            const i = path.indices[n.height];
            defer n.recompute(cx);
            if (n.height > 0) return updateRecursive(n.data.children[i], path, f, cx);
            defer n.summaries[i] = summarize(&n.data.leaf[i], cx);
            return tr.invoke(f, .{&n.data.leaf[i]});
        }

        /// Keyed operations require items in strictly increasing key order.
        pub fn get(self: *const Self, key: Key, cx: Context) ?*const T {
            return self.findExact(Key, cx, key, .left).item;
        }

        pub fn insertOrReplace(self: *Self, value: T, cx: Context) Error!?T {
            const key = Ops.key(&value);
            var c = self.cursor(Key, cx);
            const exact = c.seek(key, .left);
            return self.insertAt(c.index(), &value, exact and c.item() != null, cx);
        }

        pub fn remove(self: *Self, key: Key, cx: Context) Error!?T {
            var c = self.cursor(Key, cx);
            if (!c.seek(key, .left)) return null;
            const value = c.item() orelse return null;
            var owned = try tr.copy(Ops, value, self.allocator);
            errdefer tr.drop(Ops, &owned, self.allocator);
            c.reset();
            var result = try c.slice(key, .left);
            errdefer result.deinit();
            c.next();
            try c.appendSuffix(&result);
            self.replace(result.root);
            return owned;
        }

        const Removed = struct {
            values: std.ArrayList(T) = .empty,

            fn add(self: *Removed, a: Allocator, value: *const T) Error!void {
                try self.values.ensureUnusedCapacity(a, 1);
                self.values.appendAssumeCapacity(try tr.copy(Ops, value, a));
            }

            fn deinit(self: *Removed, a: Allocator) void {
                for (self.values.items) |*v| tr.drop(Ops, v, a);
                self.values.deinit(a);
            }
        };

        /// Stable sorting makes the last insertion win. Removals affect only
        /// original items. The owned result is in ascending key order.
        pub fn edit(self: *Self, input: []const Edit, cx: Context) Error![]T {
            if (input.len == 0) return &.{};
            const a = self.allocator;
            const edits = try a.dupe(Edit, input);
            defer a.free(edits);
            return self.editScratch(edits, cx);
        }

        /// Same as edit, reusing disposable input storage for sorting and
        /// deduplication. The scratch slots must contain only borrowed values.
        pub fn editScratch(self: *Self, edits: []Edit, cx: Context) Error![]T {
            if (edits.len == 0) return &.{};
            const a = self.allocator;
            std.mem.sort(Edit, edits, {}, Edit.less);
            var used: usize = 0;
            for (edits) |e| {
                if (used > 0 and tr.compare(edits[used - 1].key(), e.key()) == .eq) {
                    if (e == .insert) edits[used - 1] = e;
                } else {
                    edits[used] = e;
                    used += 1;
                }
            }
            var only_insert = true;
            for (edits[0..used]) |e| {
                if (e == .remove) only_insert = false;
            }
            if (used > std.math.maxInt(usize) - self.len()) return error.OutOfMemory;
            if (only_insert and !self.isEmpty()) {
                var plan = InsertPlan{ .a = a, .cx = cx };
                defer plan.deinit();
                return plan.apply(self, edits[0..used]);
            }
            var removed: Removed = .{};
            defer removed.deinit(a);
            const root = if (self.isEmpty())
                try self.buildEdits(edits[0..used], cx)
            else
                try self.mergeEdits(edits[0..used], &removed, cx);
            errdefer root.release();
            const result = try removed.values.toOwnedSlice(a);
            self.replace(root);
            return result;
        }

        fn buildEdits(self: *const Self, edits: []const Edit, cx: Context) Error!*Node {
            const Input = struct {
                rest: []const Edit,
                pub fn next(in: *@This()) ?*const T {
                    while (in.rest.len != 0) {
                        const e = &in.rest[0];
                        in.rest = in.rest[1..];
                        if (e.* == .insert) return &e.insert;
                    }
                    return null;
                }
            };
            var input = Input{ .rest = edits };
            return (try fromIter(self.allocator, &input, cx)).root;
        }

        // A single descent plans each touched branch in postorder. Slots own
        // one reference each until commit hands it to its new parent. No live
        // node is modified until every allocation and item clone succeeded.
        const InsertPlan = struct {
            const Run = struct { start: usize, len: usize };
            const Change = struct { destinations: Run, source: Run };

            a: Allocator,
            cx: Context,
            slots: std.ArrayList(*Node) = .empty,
            changes: std.ArrayList(Change) = .empty,
            children: std.ArrayList(*Node) = .empty,
            values: std.ArrayList(T) = .empty,
            removed: std.ArrayList(T) = .empty,
            // Only resources actually cloned need destruction on rollback.
            copies: std.ArrayList(T) = .empty,

            fn deinit(p: *InsertPlan) void {
                for (p.slots.items) |n| n.release();
                for (p.copies.items) |*v| tr.drop(Ops, v, p.a);
                p.slots.deinit(p.a);
                p.changes.deinit(p.a);
                p.children.deinit(p.a);
                p.values.deinit(p.a);
                p.removed.deinit(p.a);
                p.copies.deinit(p.a);
            }

            fn copyValue(p: *InsertPlan, v: *const T) Error!T {
                if (comptime !std.meta.hasFn(Ops, "cloneItem")) return v.*;
                try p.copies.ensureUnusedCapacity(p.a, 1);
                const owned = try tr.copy(Ops, v, p.a);
                p.copies.appendAssumeCapacity(owned);
                return owned;
            }

            fn reserve(p: *InsertPlan, reuse: ?*Node, height: u8, source: Run) Error!Run {
                const run = Run{ .start = p.slots.items.len, .len = groups(source.len) };
                try p.slots.ensureUnusedCapacity(p.a, run.len);
                for (0..run.len) |i| {
                    const n = if (i == 0 and reuse != null)
                        reuse.?.retain()
                    else
                        try Node.create(p.a, height, tr.zero(Summary, p.cx));
                    p.slots.appendAssumeCapacity(n);
                }
                try p.changes.append(p.a, .{ .destinations = run, .source = source });
                return run;
            }

            fn group(p: *InsertPlan, reuse: ?*Node, height: u8, runs: []const Run) Error!Run {
                const start = p.children.items.len;
                for (runs) |run| try p.children.appendSlice(p.a, p.slots.items[run.start..][0..run.len]);
                return p.reserve(reuse, height, .{ .start = start, .len = p.children.items.len - start });
            }

            fn visit(p: *InsertPlan, n: *Node, start: Key, edits: []const Edit, exclusive: bool) Error!Run {
                if (edits.len == 0) {
                    try p.slots.ensureUnusedCapacity(p.a, 1);
                    p.slots.appendAssumeCapacity(n.retain());
                    return .{ .start = p.slots.items.len - 1, .len = 1 };
                }
                const reuse = if (exclusive and n.unique(p.a)) n else null;
                if (n.height == 0) return p.mergeLeaf(n, edits, reuse);
                var runs: [capacity]Run = undefined;
                var pos = start;
                var i: usize = 0;
                for (n.data.children[0..n.len], 0..) |child, j| {
                    const end = tr.withAddedSummary(pos, &n.summaries[j], p.cx);
                    const begin = i;
                    while (i < edits.len and (j + 1 == n.len or tr.compare(edits[i].key(), end) != .gt)) i += 1;
                    runs[j] = try p.visit(child, pos, edits[begin..i], reuse != null);
                    pos = end;
                }
                return p.group(reuse, n.height, runs[0..n.len]);
            }

            fn mergeLeaf(p: *InsertPlan, n: *Node, edits: []const Edit, reuse: ?*Node) Error!Run {
                const offset = p.values.items.len;
                try p.values.ensureUnusedCapacity(p.a, edits.len + n.len);
                var old: usize = 0;
                for (edits) |*e| {
                    while (old < n.len) {
                        const v = &n.data.leaf[old];
                        const order = tr.compare(Ops.key(v), e.key());
                        if (order == .gt) break;
                        const moved = if (reuse != null) v.* else try p.copyValue(v);
                        old += 1;
                        if (order == .eq) {
                            try p.removed.append(p.a, moved);
                            break;
                        }
                        p.values.appendAssumeCapacity(moved);
                    }
                    p.values.appendAssumeCapacity(try p.copyValue(&e.insert));
                }
                for (n.data.leaf[old..n.len]) |*v| {
                    p.values.appendAssumeCapacity(if (reuse != null) v.* else try p.copyValue(v));
                }
                return p.reserve(reuse, 0, .{ .start = offset, .len = p.values.items.len - offset });
            }

            fn apply(p: *InsertPlan, tree: *Self, edits: []const Edit) Error![]T {
                var run = try p.visit(tree.root, tr.zero(Key, p.cx), edits, true);
                while (run.len > 1) run = try p.group(null, p.slots.items[run.start].height + 1, &.{run});
                const result = try p.removed.toOwnedSlice(p.a);

                // From here on the transfer is infallible. Each reused leaf's
                // old items move either to a destination or the removed list.
                for (p.changes.items) |change| {
                    const dest = change.destinations;
                    var offset = change.source.start;
                    for (p.slots.items[dest.start..][0..dest.len], 0..) |n, i| {
                        const size = groupSize(change.source.len, i);
                        if (n.height == 0) {
                            @memcpy(n.data.leaf[0..size], p.values.items[offset..][0..size]);
                            for (0..size) |j| n.summaries[j] = summarize(&n.data.leaf[j], p.cx);
                        } else {
                            for (n.data.children[0..n.len]) |child| child.release();
                            @memcpy(n.data.children[0..size], p.children.items[offset..][0..size]);
                        }
                        n.len = size;
                        n.recompute(p.cx);
                        offset += size;
                    }
                }
                tree.replace(p.slots.items[run.start]);
                p.slots.clearRetainingCapacity();
                p.copies.clearRetainingCapacity();
                return result;
            }
        };

        fn mergeEdits(self: *const Self, edits: []const Edit, removed: *Removed, cx: Context) Error!*Node {
            const a = self.allocator;
            var c = self.cursor(Key, cx);
            c.next();
            var result = try init(a, cx);
            errdefer result.deinit();
            var pending: std.ArrayList(T) = .empty;
            defer pending.deinit(a);
            for (edits) |*e| {
                const key = e.key();
                if (c.item()) |old| {
                    if (tr.compare(Ops.key(old), key) == .lt) {
                        if (pending.items.len != 0) try result.extend(pending.items, cx);
                        pending.clearRetainingCapacity();
                        try c.appendSlice(&result, key, .left);
                    }
                }
                if (c.item()) |old| {
                    if (tr.compare(Ops.key(old), key) == .eq) {
                        try removed.add(a, old);
                        c.next();
                    }
                }
                if (e.* == .insert) try pending.append(a, e.insert);
            }
            if (pending.items.len != 0) try result.extend(pending.items, cx);
            try c.appendSuffix(&result);
            return result.root;
        }
    };
}
