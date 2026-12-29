//! Zig rewrite of crates/gpui/src/window/a11y.rs and element.rs under Apache-2.0.
//! Completed nodes are in postorder. Each frame owns an arena of variable-sized
//! properties, a contiguous node list, and a lookup table shared by its readers.
const std = @import("std");
const types = @import("types.zig");
const ids = @import("ids.zig");
const Allocator = std.mem.Allocator;
const NodeId = types.NodeId;
const Node = types.Node;
const root = types.root_node_id;
const log = std.log.scoped(.a11y);
pub const debug_enabled = @import("builtin").mode == .debug;

/// The leaf ID is the display form supplied by the element implementation.
/// A location is formatted as file:line:column by the creator.
pub const NodeCreator = struct {
    view: ?[]const u8 = null,
    element_id: ?[]const u8 = null,
    source_location: ?[]const u8 = null,

    pub fn copyInto(self: NodeCreator, arena: Allocator) !NodeCreator {
        var copy: NodeCreator = .{};
        inline for (@typeInfo(NodeCreator).@"struct".field_names) |name| {
            if (@field(self, name)) |s| {
                if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
                @field(copy, name) = try arena.dupe(u8, s);
            }
        }
        return copy;
    }
};

pub const NodeDebugInfo = struct {
    synthetic: bool = false,
    creator: NodeCreator = .{},
};

pub const NodeEntry = struct {
    id: NodeId,
    node: Node,
    info: if (debug_enabled) ?NodeDebugInfo else void = if (debug_enabled) null else {},
};

const Storage = struct {
    refs: std.atomic.Value(usize) = .init(1),
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(NodeEntry) = .empty,
    /// While building, an open node has no postorder index yet.
    indices: std.AutoHashMapUnmanaged(NodeId, usize) = .empty,
    const pending = std.math.maxInt(usize);

    fn init(allocator: Allocator) !*Storage {
        const value = try allocator.create(Storage);
        value.* = .{ .arena = .init(allocator) };
        return value;
    }

    fn release(self: *Storage) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        const allocator = self.arena.child_allocator;
        self.entries.deinit(allocator);
        self.indices.deinit(allocator);
        self.arena.deinit();
        allocator.destroy(self);
    }

    fn finish(self: *Storage, entry: NodeEntry) void {
        self.indices.getPtr(entry.id).?.* = self.entries.items.len;
        self.entries.appendAssumeCapacity(entry);
    }

    fn repair(self: *Storage, requested: NodeId) NodeId {
        for (self.entries.items) |*entry| {
            // Every slice here was copied to our private arena before publication.
            const children = @constCast(entry.node.children);
            var keep: usize = 0;
            for (children) |id| {
                if (!self.indices.contains(id)) continue;
                children[keep] = id;
                keep += 1;
            }
            if (keep != children.len) {
                log.warn("node {d} stripped {d} missing children", .{ entry.id, children.len - keep });
                entry.node.children = children[0..keep];
            }
        }
        if (self.indices.contains(requested)) return requested;
        log.warn("missing focus {d}, using window root", .{requested});
        return root;
    }
};

/// Immutable, independently retained full tree. Clone to extend the lifetime
/// beyond the current adapter call or debug capture. Deinit once per owner.
pub const TreeUpdate = struct {
    storage: *Storage,
    nodes: []const NodeEntry,
    tree: types.TreeInfo = .{},
    tree_id: types.TreeId = .root,
    focus: NodeId,

    pub fn clone(self: TreeUpdate) TreeUpdate {
        _ = self.storage.refs.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn deinit(self: *TreeUpdate) void {
        self.storage.release();
        self.* = undefined;
    }

    pub fn indexOf(self: TreeUpdate, id: NodeId) ?usize {
        return self.storage.indices.get(id);
    }

    pub fn get(self: TreeUpdate, id: NodeId) ?*const Node {
        return &self.nodes[self.indexOf(id) orelse return null].node;
    }

    /// Diff complete frames by stable ID and semantic values. Debug provenance
    /// and storage addresses have no bearing on assistive notifications.
    pub fn diff(self: TreeUpdate, allocator: Allocator, previous: ?TreeUpdate) !TreeDiff {
        var result: TreeDiff = .{ .allocator = allocator, .focus_changed = previous == null or previous.?.focus != self.focus };
        errdefer result.deinit();
        for (self.nodes) |*entry| {
            if (if (previous) |old| old.get(entry.id) else null) |before| {
                if (!entry.node.eql(before)) try result.changed.append(allocator, entry.id);
            } else try result.added.append(allocator, entry.id);
        }
        if (previous) |old| {
            for (old.nodes) |*entry| {
                if (self.indexOf(entry.id) == null) try result.removed.append(allocator, entry.id);
            }
        }
        return result;
    }
};

pub const TreeDiff = struct {
    allocator: Allocator,
    added: std.ArrayList(NodeId) = .empty,
    changed: std.ArrayList(NodeId) = .empty,
    removed: std.ArrayList(NodeId) = .empty,
    focus_changed: bool,

    pub fn deinit(self: *TreeDiff) void {
        self.added.deinit(self.allocator);
        self.removed.deinit(self.allocator);
        self.changed.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn isEmpty(self: TreeDiff) bool {
        return !self.focus_changed and self.added.items.len == 0 and
            self.changed.items.len == 0 and self.removed.items.len == 0;
    }
};

const Open = struct {
    entry: NodeEntry,
    children: std.ArrayList(NodeId),
    edited: bool = false,

    fn init(entry: NodeEntry) Open {
        return .{ .entry = entry, .children = .fromOwnedSlice(@constCast(entry.node.children)) };
    }

    fn addChild(self: *Open, arena: Allocator, id: NodeId) !void {
        const children = self.entry.node.children;
        if (children.ptr != self.children.items.ptr or children.len != self.children.items.len) {
            // A custom synthetic builder can replace its parent's children.
            self.children = .fromOwnedSlice(try arena.dupe(NodeId, children));
        }
        try self.children.append(arena, id);
        self.entry.node.children = self.children.items;
    }
};

/// A checkpoint only records the open parent and nodes completed since entry.
/// The caller pairs every begin with end, including a rolled-back attempt.
pub const Checkpoint = struct {
    node_count: usize,
    parent_child_count: usize,
    stack_depth: usize,
    focus: ?NodeId,
    active_descendant: ?NodeId,
};

pub const A11yNodeBuilder = struct {
    allocator: Allocator,
    storage: ?*Storage = null,
    // Upstream retains seen_ids until the next beginFrame. Reuse the index
    // in the published snapshot without duplicating that map.
    completed: ?TreeUpdate = null,
    stack: std.ArrayList(Open) = .empty,
    focus: ?NodeId = null,
    active_descendant: ?NodeId = null,

    pub fn init(allocator: Allocator) A11yNodeBuilder {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *A11yNodeBuilder) void {
        if (self.storage) |storage| storage.release();
        if (self.completed) |*update| update.deinit();
        self.stack.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn beginFrame(self: *A11yNodeBuilder, title: ?[]const u8, bounds: ?types.Rect) !void {
        const storage = try Storage.init(self.allocator);
        errdefer storage.release();
        const window: Node = .{ .role = .window, .label = title, .bounds = bounds };
        const entry: NodeEntry = .{ .id = root, .node = try window.copyInto(storage.arena.allocator()) };
        try storage.indices.put(self.allocator, root, Storage.pending);
        try storage.entries.ensureTotalCapacity(self.allocator, 1);
        try self.stack.ensureTotalCapacity(self.allocator, 1);
        if (self.storage) |previous| previous.release();
        if (self.completed) |*update| update.deinit();
        self.* = .{ .allocator = self.allocator, .stack = self.stack, .storage = storage };
        self.stack.clearRetainingCapacity();
        self.stack.appendAssumeCapacity(.init(entry));
    }

    /// Storage for properties created during prepaint. Valid through all clones
    /// of this frame. Do not retain the allocator after finalization.
    pub fn frameAllocator(self: *A11yNodeBuilder) Allocator {
        return self.storage.?.arena.allocator();
    }

    pub fn hasNode(self: *const A11yNodeBuilder, id: NodeId) bool {
        if (id == root) return true;
        if (self.storage) |storage| return storage.indices.contains(id);
        return if (self.completed) |update| update.indexOf(id) != null else false;
    }

    pub fn currentId(self: *const A11yNodeBuilder) ?NodeId {
        if (self.stack.items.len == 0) return null;
        return self.stack.items[self.stack.items.len - 1].entry.id;
    }

    fn top(self: *A11yNodeBuilder) *Open {
        return &self.stack.items[self.stack.items.len - 1];
    }

    /// The pointer lasts until stack mutation. Replacement slices must be
    /// valid until pop, which copies edits before the frame is published.
    pub fn currentNodeMut(self: *A11yNodeBuilder) ?*Node {
        if (self.stack.items.len == 0) return null;
        self.top().edited = true;
        return &self.top().entry.node;
    }

    pub fn recordNodeInfo(self: *A11yNodeBuilder, id: NodeId, info: NodeDebugInfo) !void {
        if (!debug_enabled) return;
        const storage = self.storage orelse return error.NoFrame;
        const index = storage.indices.get(id) orelse return error.UnknownNode;
        const owned: NodeDebugInfo = .{ .creator = try info.creator.copyInto(self.frameAllocator()), .synthetic = info.synthetic };
        if (index != Storage.pending) {
            storage.entries.items[index].info = owned;
            return;
        }
        var i = self.stack.items.len;
        while (i != 0) {
            i -= 1;
            if (self.stack.items[i].entry.id == id) {
                self.stack.items[i].entry.info = owned;
                return;
            }
        }
        unreachable;
    }

    pub fn push(self: *A11yNodeBuilder, id: NodeId, node: Node) !bool {
        return self.insert(id, &node, false, null);
    }

    pub fn pushLeaf(self: *A11yNodeBuilder, id: NodeId, node: Node) !bool {
        return self.insert(id, &node, true, null);
    }

    /// All allocation and validation precedes the first visible tree change.
    pub fn insert(self: *A11yNodeBuilder, id: NodeId, node: *const Node, leaf: bool, info: ?NodeDebugInfo) !bool {
        const storage = self.storage orelse return error.NoFrame;
        if (storage.indices.contains(id)) {
            if (debug_enabled) return error.DuplicateNodeId;
            return false;
        }
        const arena = self.frameAllocator();
        var entry: NodeEntry = .{ .id = id, .node = try node.copyInto(arena) };
        if (debug_enabled) {
            if (info) |source| entry.info = .{ .synthetic = source.synthetic, .creator = try source.creator.copyInto(arena) };
        }
        try storage.indices.ensureUnusedCapacity(self.allocator, 1);
        try storage.entries.ensureTotalCapacity(self.allocator, @as(usize, storage.indices.count()) + 1);
        if (!leaf) try self.stack.ensureUnusedCapacity(self.allocator, 1);
        try self.top().addChild(arena, id);
        storage.indices.putAssumeCapacityNoClobber(id, Storage.pending);
        if (leaf) storage.finish(entry) else self.stack.appendAssumeCapacity(.init(entry));
        return true;
    }

    fn closeTop(self: *A11yNodeBuilder) !void {
        const open = self.top();
        if (open.edited) open.entry.node = try open.entry.node.copyInto(self.frameAllocator());
        self.storage.?.finish(open.entry);
        _ = self.stack.pop();
    }

    pub fn pop(self: *A11yNodeBuilder) !void {
        if (self.stack.items.len <= 1) return error.PopRoot;
        try self.closeTop();
    }

    pub fn nodeIsFocused(self: *const A11yNodeBuilder, id: NodeId) bool {
        return self.focus == id;
    }

    pub fn focusIsAncestorOfCurrent(self: *const A11yNodeBuilder) bool {
        const focus_id = self.focus orelse return false;
        for (self.stack.items[0..self.stack.items.len -| 1]) |*ancestor| {
            if (ancestor.entry.id == focus_id) return true;
        }
        return false;
    }

    pub fn setFocus(self: *A11yNodeBuilder, id: NodeId) !void {
        if (self.focus != null) {
            if (debug_enabled) return error.MultipleFocus;
            log.warn("multiple focus claims, keeping {d}", .{id});
        }
        self.focus = id;
    }

    pub fn setActiveDescendant(self: *A11yNodeBuilder, id: NodeId) !void {
        if (self.active_descendant != null and self.active_descendant != id) {
            if (debug_enabled) return error.MultipleActiveDescendants;
            log.warn("multiple active descendants, keeping {d}", .{id});
        }
        self.active_descendant = id;
    }

    pub fn checkpoint(self: *A11yNodeBuilder) Checkpoint {
        return .{
            .node_count = self.storage.?.entries.items.len,
            .parent_child_count = self.top().entry.node.children.len,
            .stack_depth = self.stack.items.len,
            .focus = self.focus,
            .active_descendant = self.active_descendant,
        };
    }

    /// Discard both completed and still-open nodes on a failed Zig prepaint.
    /// This also handles allocation failure before paired pops could run.
    pub fn rollback(self: *A11yNodeBuilder, mark: Checkpoint, bounds: *std.AutoHashMapUnmanaged(NodeId, types.Bounds)) void {
        const storage = self.storage.?;
        std.debug.assert(self.stack.items.len >= mark.stack_depth);
        while (self.stack.items.len > mark.stack_depth) {
            const id = self.stack.pop().?.entry.id;
            _ = storage.indices.remove(id);
            _ = bounds.remove(id);
        }
        for (storage.entries.items[mark.node_count..]) |*entry| {
            _ = storage.indices.remove(entry.id);
            _ = bounds.remove(entry.id);
        }
        storage.entries.shrinkRetainingCapacity(mark.node_count);
        const parent = self.top();
        if (parent.entry.node.children.len > mark.parent_child_count) {
            parent.entry.node.children.len = mark.parent_child_count;
            parent.children.items.len = mark.parent_child_count;
        }
        self.focus = mark.focus;
        self.active_descendant = mark.active_descendant;
    }

    pub fn finalize(self: *A11yNodeBuilder) !TreeUpdate {
        const storage = self.storage orelse return error.NoFrame;
        if (self.stack.items.len != 1) {
            if (debug_enabled) return error.UnbalancedTree;
            log.warn("closing {d} open nodes at frame end", .{self.stack.items.len});
        }
        var focus_id = self.focus orelse root;
        if (self.active_descendant) |id| {
            if (self.hasNode(id)) {
                focus_id = id;
            } else if (debug_enabled) return error.MissingActiveDescendant else {
                log.warn("missing active descendant {d}", .{id});
            }
        }
        while (self.stack.items.len > 0) try self.closeTop();
        const update: TreeUpdate = .{ .storage = storage, .nodes = storage.entries.items, .focus = storage.repair(focus_id) };
        self.storage = null;
        self.completed = update.clone();
        return update;
    }
};

/// Available after element prepaint while its real node is still on the stack.
pub const A11ySubtreeBuilder = struct {
    parent_id: NodeId,
    nodes: *A11yNodeBuilder,
    creator: NodeCreator = .{},

    pub fn init(parent_id: NodeId, nodes: *A11yNodeBuilder) A11ySubtreeBuilder {
        std.debug.assert(nodes.currentId() == parent_id);
        var builder: A11ySubtreeBuilder = .{ .parent_id = parent_id, .nodes = nodes };
        if (debug_enabled) {
            if (nodes.top().entry.info) |info| builder.creator = info.creator;
        }
        return builder;
    }

    pub fn withCreator(self: A11ySubtreeBuilder, creator: NodeCreator) A11ySubtreeBuilder {
        var copy = self;
        copy.creator = creator;
        return copy;
    }

    pub fn syntheticNodeId(self: A11ySubtreeBuilder, key: anytype) NodeId {
        return ids.syntheticNodeId(self.parent_id, key);
    }

    pub fn pushChild(self: A11ySubtreeBuilder, id: NodeId, node: Node) !bool {
        if (self.nodes.currentId() != self.parent_id) return error.WrongParent;
        return self.nodes.insert(id, &node, true, .{ .synthetic = true, .creator = self.creator });
    }

    pub fn parentNode(self: A11ySubtreeBuilder) *Node {
        std.debug.assert(self.nodes.currentId() == self.parent_id);
        return self.nodes.currentNodeMut().?;
    }
};
