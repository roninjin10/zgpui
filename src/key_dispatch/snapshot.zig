//! Canonical structural snapshots useful for comparing independent rendered
//! frames. Node indices are assigned by pre-order, independent of slot reuse.
const std = @import("std");
const Allocator = std.mem.Allocator;
const dispatch = @import("../key_dispatch.zig");
const Id = dispatch.DispatchNodeId;
const Definition = @import("../action.zig").Definition;
const KeyContext = @import("../keymap.zig").KeyContext;

pub const DispatchSnapshot = struct {
    parent: ?usize,
    view: bool,
    focusable: bool,
    context: ?KeyContext,
    keys: usize,
    modifiers: usize,
    actions: []const *const Definition,

    pub fn eql(self: DispatchSnapshot, other: DispatchSnapshot) bool {
        if (self.parent != other.parent or self.view != other.view or self.focusable != other.focusable or self.keys != other.keys or self.modifiers != other.modifiers) return false;
        if (!std.mem.eql(*const Definition, self.actions, other.actions)) return false;
        if (self.context) |ctx| return ctx.eql(other.context orelse return false);
        return other.context == null;
    }
};

pub const Frame = struct {
    arena: std.heap.ArenaAllocator,
    items: []const DispatchSnapshot,
    indices: std.AutoHashMapUnmanaged(Id, usize),

    pub fn deinit(self: *Frame) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn eql(self: *const Frame, other: *const Frame) bool {
        if (self.items.len != other.items.len) return false;
        for (self.items, other.items) |left, right| if (!left.eql(right)) return false;
        return true;
    }

    /// Input must include every live node exactly once in sibling paint order.
    pub fn capture(tree: *const dispatch.DispatchTree, allocator: Allocator, ids: []const Id) !Frame {
        var result = Frame{ .arena = std.heap.ArenaAllocator.init(allocator), .items = &.{}, .indices = .empty };
        errdefer result.deinit();
        const a = result.arena.allocator();
        const nodes = tree.nodes.items;
        const seen = try a.alloc(bool, nodes.len);
        @memset(seen, false);
        var free = tree.free_head;
        var count = nodes.len;
        while (free) |id| {
            const i = id.index();
            if (i >= nodes.len or seen[i] or !nodes[i].free) return error.InvalidFreeList;
            seen[i] = true;
            count -= 1;
            free = nodes[i].next_free;
        }
        if (count != ids.len) return error.MissingLiveNode;
        const children = try a.alloc(std.ArrayList(Id), nodes.len);
        @memset(children, .empty);
        var roots: std.ArrayList(Id) = .empty;
        for (ids) |id| {
            const i = id.index();
            if (i >= nodes.len or nodes[i].free) return error.InvalidNode;
            if (seen[i]) return error.DuplicateNode;
            seen[i] = true;
            if (nodes[i].parent) |parent| {
                if (parent.index() >= nodes.len or nodes[parent.index()].free) return error.InvalidParent;
                try children[parent.index()].append(a, id);
            } else try roots.append(a, id);
        }
        if (roots.items.len == 0) {
            if (tree.rootNodeId() != null or ids.len != 0) return error.InvalidRoot;
        } else if (tree.rootNodeId() != roots.items[0]) return error.InvalidRoot;
        inline for (.{ "focusable_node_ids", "view_node_ids" }, .{ "published_focus", "published_view" }) |field, key| {
            const lookup = &@field(tree, field).map;
            var iter = lookup.iterator();
            while (iter.next()) |entry| {
                const entries = entry.value_ptr.items.items;
                if (entries.len == 0) return error.EmptyLookup;
                for (entries) |id| {
                    if (id.index() >= nodes.len or nodes[id.index()].free) return error.InvalidLookup;
                    const value = @field(nodes[id.index()], key) orelse return error.InvalidLookup;
                    if (!std.meta.eql(entry.key_ptr.*, value)) return error.InvalidLookup;
                }
            }
            for (ids) |id| {
                if (@field(nodes[id.index()], key)) |value| {
                    const bucket = lookup.get(value) orelse return error.MissingLookup;
                    if (std.mem.findScalar(Id, bucket.items.items, id) == null) return error.MissingLookup;
                }
            }
        }
        const output = try a.alloc(DispatchSnapshot, ids.len);
        std.mem.reverse(Id, roots.items);
        var n: usize = 0;
        while (roots.pop()) |id| {
            const node = tree.node(id);
            try result.indices.put(a, id, n);
            const actions = try a.alloc(*const Definition, node.action_listeners.len());
            for (actions, 0..) |*target, i| target.* = node.action_listeners.get(i).action_type;
            output[n] = .{
                .parent = if (node.parent) |p| result.indices.get(p) orelse return error.InvalidParent else null,
                .view = node.view_id != null,
                .focusable = node.focus_id != null,
                .context = if (node.context) |ctx| try ctx.clone(a) else null,
                .keys = node.key_listeners.len(),
                .modifiers = node.modifiers_changed_listeners.len(),
                .actions = actions,
            };
            n += 1;
            const list = children[id.index()].items;
            std.mem.reverse(Id, list);
            try roots.appendSlice(a, list);
        }
        if (n != ids.len) return error.CyclicParent;
        result.items = output;
        return result;
    }
};
