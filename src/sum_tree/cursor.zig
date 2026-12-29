//! Zig rewrite under Apache-2.0 of crates/sum_tree/src/cursor.rs.
//! Stack entries borrow nodes. Every base is the position before the node,
//! so walking backwards never requires an inverse summary operation.
const std = @import("std");
const tr = @import("traits.zig");
const Bias = tr.Bias;
const Error = std.mem.Allocator.Error;

const End = struct {
    pub fn cmp(_: End, _: anytype, _: anytype) std.math.Order {
        return .gt;
    }
};

pub fn Cursor(comptime Tree: type, comptime D: type) type {
    return struct {
        const Self = @This();
        const Node = Tree.Node;
        const Summary = Tree.Summary;
        const Item = Tree.Item;
        const Frame = struct {
            node: *Node,
            slot: usize,
            base: D,
            base_index: usize,
        };

        tree: *const Tree,
        cx: Tree.Context,
        position: D,
        rank: usize = 0,
        path: [Tree.max_depth]Frame = undefined,
        depth: usize = 0,
        did_seek: bool = false,
        at_end: bool,

        pub fn init(tree: *const Tree, cx: Tree.Context) Self {
            return .{ .tree = tree, .cx = cx, .position = tr.zero(D, cx), .at_end = tree.isEmpty() };
        }

        pub fn clone(self: *const Self) Self {
            return self.*;
        }

        pub fn format(self: *const Self, w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.print("Cursor(tree={f}, path=[", .{self.tree});
            for (self.path[0..self.depth], 0..) |*frame, i| {
                if (i != 0) try w.writeAll(", ");
                try w.print("(index={d}, base={any})", .{ frame.slot, frame.base });
            }
            try w.print("], position={any}, did_seek={}, at_end={})", .{ self.position, self.did_seek, self.at_end });
        }

        pub fn reset(self: *Self) void {
            self.position = tr.zero(D, self.cx);
            self.rank = 0;
            self.depth = 0;
            self.did_seek = false;
            self.at_end = self.tree.isEmpty();
        }

        pub fn didSeek(self: *const Self) bool {
            return self.did_seek;
        }

        /// Number of items preceding the current position.
        pub fn index(self: *const Self) usize {
            return self.rank;
        }

        pub fn start(self: *const Self) D {
            return self.position;
        }

        pub fn end(self: *const Self) D {
            return if (self.itemSummary()) |s| tr.withAddedSummary(self.position, s, self.cx) else self.position;
        }

        fn top(self: *Self) *Frame {
            return &self.path[self.depth - 1];
        }

        fn enter(self: *Self, n: *Node, backward: bool) void {
            self.path[self.depth] = .{
                .node = n,
                .slot = if (backward) n.len else 0,
                .base = self.position,
                .base_index = self.rank,
            };
            self.depth += 1;
        }

        fn current(self: *const Self) ?*const Frame {
            if (!self.did_seek) @panic("call seek, next or prev before inspecting a cursor");
            if (self.depth == 0) return null;
            return &self.path[self.depth - 1];
        }

        pub fn item(self: *const Self) ?*const Item {
            const f = self.current() orelse return null;
            return &f.node.data.leaf[f.slot];
        }

        pub fn itemSummary(self: *const Self) ?*const Summary {
            const f = self.current() orelse return null;
            return &f.node.summaries[f.slot];
        }

        pub fn nextItem(self: *const Self) ?*const Item {
            return self.neighbor(true);
        }

        pub fn prevItem(self: *const Self) ?*const Item {
            return self.neighbor(false);
        }

        fn neighbor(self: *const Self, forward: bool) ?*const Item {
            if (self.current() == null) {
                if (self.at_end == forward) return null;
                return if (forward) self.tree.first() else self.tree.last();
            }
            var level = self.depth;
            while (level > 0) {
                level -= 1;
                const f = &self.path[level];
                if (if (forward) f.slot + 1 == f.node.len else f.slot == 0) continue;
                const slot = if (forward) f.slot + 1 else f.slot - 1;
                if (f.node.height == 0) return &f.node.data.leaf[slot];
                const leaf = f.node.data.children[slot].outerLeaf(!forward);
                return &leaf.data.leaf[if (forward) 0 else leaf.len - 1];
            }
            return null;
        }

        fn all(_: *const Summary) bool {
            return true;
        }

        pub fn prev(self: *Self) void {
            self.searchBackward(all);
        }

        /// The predicate must accept any branch that might contain a hit.
        /// A pointer to a struct with call(self, summary) can keep state.
        pub fn searchBackward(self: *Self, predicate: anytype) void {
            if (!self.did_seek or self.at_end) {
                self.did_seek = true;
                if (self.tree.isEmpty()) return;
                self.position = tr.zero(D, self.cx);
                self.rank = 0;
                self.at_end = false;
                self.enter(self.tree.root, true);
            }
            while (self.depth > 0) {
                const f = self.top();
                if (f.slot == 0) {
                    self.depth -= 1;
                    continue;
                }
                f.slot -= 1;
                const n = f.node;
                if (!tr.invoke(predicate, .{&n.summaries[f.slot]})) continue;
                self.position = f.base;
                self.rank = f.base_index;
                for (0..f.slot) |i| {
                    tr.add(&self.position, &n.summaries[i], self.cx);
                    self.rank += if (n.height == 0) 1 else n.data.children[i].count;
                }
                if (n.height == 0) return;
                self.enter(n.data.children[f.slot], true);
            }
            self.position = tr.zero(D, self.cx);
            self.rank = 0;
        }

        pub fn next(self: *Self) void {
            self.searchForward(all);
        }

        /// Return the current item and advance, starting at the first item
        /// if unpositioned. next() itself only moves the cursor.
        pub fn nextValue(self: *Self) ?*const Item {
            if (!self.did_seek) self.next();
            const value = self.item() orelse return null;
            self.next();
            return value;
        }

        fn skipSlot(self: *Self, f: *Frame) void {
            const n = f.node;
            tr.add(&self.position, &n.summaries[f.slot], self.cx);
            self.rank += if (n.height == 0) 1 else n.data.children[f.slot].count;
            f.slot += 1;
        }

        fn ascend(self: *Self) void {
            self.depth -= 1;
            if (self.depth > 0) self.top().slot += 1;
        }

        pub fn searchForward(self: *Self, predicate: anytype) void {
            self.did_seek = true;
            if (self.at_end) return;
            if (self.depth == 0) self.enter(self.tree.root, false) else self.skipSlot(self.top());
            while (self.depth > 0) {
                const f = self.top();
                const n = f.node;
                if (f.slot == n.len) {
                    self.ascend();
                } else if (!tr.invoke(predicate, .{&n.summaries[f.slot]})) {
                    self.skipSlot(f);
                } else if (n.height == 0) {
                    return;
                } else {
                    self.enter(n.data.children[f.slot], false);
                }
            }
            self.at_end = true;
        }

        /// Reset and seek. The result reports an exact boundary, including
        /// a right-biased match at the end where item() is null.
        pub fn seek(self: *Self, target: anytype, bias: Bias) bool {
            self.reset();
            return self.seekForward(target, bias);
        }

        pub fn seekForward(self: *Self, target: anytype, bias: Bias) bool {
            return self.advance(target, bias, {}) catch unreachable;
        }

        pub fn summary(self: *Self, comptime Output: type, target: anytype, bias: Bias) Output {
            var result = tr.zero(Output, self.cx);
            _ = self.advance(target, bias, &result) catch unreachable;
            return result;
        }

        /// Return the traversed half-open run. Whole subtrees are shared.
        /// Allocation failure leaves the cursor at its original position.
        pub fn slice(self: *Self, target: anytype, bias: Bias) Error!Tree {
            var result = try Tree.init(self.tree.allocator, self.cx);
            errdefer result.deinit();
            const saved = self.*;
            errdefer self.* = saved;
            try self.appendSlice(&result, target, bias);
            return result;
        }

        pub fn suffix(self: *Self) Error!Tree {
            return self.slice(End{}, .right);
        }

        /// Append to a temporary destination. An error may leave it partly
        /// filled. Used internally when the caller owns the transaction.
        pub fn appendSlice(self: *Self, dest: *Tree, target: anytype, bias: Bias) Error!void {
            std.debug.assert(self.tree != dest);
            _ = try self.advance(target, bias, dest);
        }

        pub fn appendSuffix(self: *Self, dest: *Tree) Error!void {
            try self.appendSlice(dest, End{}, .right);
        }

        // The three operations share exactly one set of boundary rules.
        // aggregate is void for seek, *Tree for a slice, or *Output for a fold.
        fn advance(self: *Self, target: anytype, bias: Bias, aggregate: anytype) Error!bool {
            if (tr.cmp(target, &self.position, self.cx) == .lt) @panic("cannot seek backward");
            const slicing = @TypeOf(aggregate) == *Tree;
            const folding = !slicing and @TypeOf(aggregate) != void;
            self.did_seek = true;
            if (self.depth == 0 and !self.at_end) self.enter(self.tree.root, false);
            while (self.depth > 0) {
                const f = self.top();
                const n = f.node;
                const first = f.slot;
                while (f.slot < n.len) {
                    const s = &n.summaries[f.slot];
                    const after = tr.withAddedSummary(self.position, s, self.cx);
                    if (!bias.skip(tr.cmp(target, &after, self.cx))) break;
                    if (folding) tr.add(aggregate, s, self.cx);
                    if (slicing and n.height != 0) try aggregate.appendNode(n.data.children[f.slot], self.cx);
                    self.position = after;
                    self.rank += if (n.height == 0) 1 else n.data.children[f.slot].count;
                    f.slot += 1;
                }
                if (slicing and n.height == 0) try aggregate.appendLeaf(n, first, f.slot, self.cx);
                if (f.slot == n.len) {
                    self.ascend();
                } else if (n.height == 0) {
                    break;
                } else {
                    self.enter(n.data.children[f.slot], false);
                }
            }
            self.at_end = self.depth == 0;
            const boundary = if (bias == .left) self.end() else self.position;
            return tr.cmp(target, &boundary, self.cx) == .eq;
        }
    };
}

pub fn FilterCursor(comptime Tree: type, comptime D: type, comptime F: type) type {
    return struct {
        const Self = @This();
        cursor: Cursor(Tree, D),
        predicate: F,

        pub fn init(tree: *const Tree, cx: Tree.Context, predicate: F) Self {
            return .{ .cursor = tree.cursor(D, cx), .predicate = predicate };
        }
        pub fn start(self: *const Self) D {
            return self.cursor.start();
        }
        pub fn end(self: *const Self) D {
            return self.cursor.end();
        }
        pub fn item(self: *const Self) ?*const Tree.Item {
            return self.cursor.item();
        }
        pub fn itemSummary(self: *const Self) ?*const Tree.Summary {
            return self.cursor.itemSummary();
        }
        pub fn next(self: *Self) void {
            self.cursor.searchForward(self.predicate);
        }
        pub fn prev(self: *Self) void {
            self.cursor.searchBackward(self.predicate);
        }
        pub fn nextValue(self: *Self) ?*const Tree.Item {
            if (!self.cursor.didSeek()) self.next();
            const value = self.item() orelse return null;
            self.next();
            return value;
        }
    };
}

/// Fused, allocation-free in-order traversal. Does not require a context.
pub fn Iter(comptime Tree: type) type {
    return struct {
        const Self = @This();
        const Frame = struct { node: *const Tree.Node, slot: usize };
        path: [Tree.max_depth]Frame = undefined,
        depth: usize = 0,
        remaining: usize,

        pub fn init(tree: *const Tree) Self {
            var result = Self{ .remaining = tree.len() };
            result.enter(tree.root);
            return result;
        }

        fn enter(self: *Self, node: *const Tree.Node) void {
            self.path[self.depth] = .{ .node = node, .slot = 0 };
            self.depth += 1;
        }

        pub fn next(self: *Self) ?*const Tree.Item {
            while (self.depth > 0) {
                const f = &self.path[self.depth - 1];
                if (f.slot == f.node.len) {
                    self.depth -= 1;
                    continue;
                }
                const i = f.slot;
                f.slot += 1;
                if (f.node.height == 0) {
                    self.remaining -= 1;
                    return &f.node.data.leaf[i];
                }
                self.enter(f.node.data.children[i]);
            }
            return null;
        }

        /// Consume all remaining items and return the last in O(height).
        pub fn last(self: *Self) ?*const Tree.Item {
            if (self.remaining == 0) return null;
            const leaf = self.path[0].node.outerLeaf(true);
            self.remaining = 0;
            self.depth = 0;
            return &leaf.data.leaf[leaf.len - 1];
        }

        pub fn sizeHint(self: *const Self) struct { usize, ?usize } {
            return .{ self.remaining, self.remaining };
        }
    };
}
