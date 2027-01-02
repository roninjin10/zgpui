//! Frame-local keyboard routing and chord replay. Zig rewrite under Apache-2.0
//! of crates/gpui/src/key_dispatch.rs at zed-industries/gpui 8033604e6b36.
//! The UI thread owns the tree and borrows
//! its keymap and action registry. Publish at frame commit. Query results
//! which outlive a callback (DispatchResult, ReplayBatch) own their contents.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const action_module = @import("action.zig");
const keymap_module = @import("keymap.zig");
const events = @import("interactive.zig");
const Keystroke = @import("keystroke.zig").Keystroke;
const KeyBinding = keymap_module.KeyBinding;
const KeyContext = keymap_module.KeyContext;
const Keymap = keymap_module.Keymap;
const Action = action_module.Action;
const ActionRegistry = action_module.ActionRegistry;
const Definition = action_module.Definition;
const EntityId = @import("entity.zig").EntityId;
const FocusId = @import("focus.zig").FocusId;

pub const DispatchSnapshot = @import("key_dispatch/snapshot.zig").DispatchSnapshot;
pub const FrameSnapshot = @import("key_dispatch/snapshot.zig").Frame;

/// Identifies a slot in this frame's dispatch tree. Do not retain it after
/// freeing the corresponding frame record.
pub const DispatchNodeId = enum(usize) {
    _,
    pub fn index(self: DispatchNodeId) usize {
        return @backingInt(self);
    }
};

/// One temporary root-to-target path per dispatch, including nested calls.
/// Matches GPUI's SmallVec capacity. Deeper trees use one exact allocation.
pub const PathBuffer = struct {
    local: [32]DispatchNodeId = undefined,
    overflow: ?[]DispatchNodeId = null,

    /// The returned path borrows this buffer until deinit.
    pub fn build(self: *PathBuffer, tree: *const DispatchTree, a: Allocator, target: ?DispatchNodeId) ![]const DispatchNodeId {
        std.debug.assert(self.overflow == null);
        const len = try tree.pathLength(target);
        if (len > self.local.len) self.overflow = try a.alloc(DispatchNodeId, len);
        const path = self.overflow orelse self.local[0..len];
        tree.fillPath(target, path);
        return path;
    }

    pub fn deinit(self: *PathBuffer, a: Allocator) void {
        if (self.overflow) |path| a.free(path);
        self.* = .{};
    }
};

pub const DispatchPhase = enum {
    bubble,
    capture,
    pub const default: DispatchPhase = .bubble;
    pub fn isBubble(self: DispatchPhase) bool {
        return self == .bubble;
    }
    pub fn isCapture(self: DispatchPhase) bool {
        return self == .capture;
    }
};

/// Key handlers propagate by default. A matching action handler stops
/// propagation in the bubble phase unless it explicitly calls propagate.
pub const Propagation = struct {
    active: bool = true,
    pub fn propagate(self: *Propagation) void {
        self.active = true;
    }
    pub fn stop(self: *Propagation) void {
        self.active = false;
    }
};

/// Registrations take ownership on success. If release is null the callback
/// context is borrowed. It must outlive the node and all active dispatches.
fn Listener(comptime Event: type) type {
    return struct {
        context: ?*anyopaque = null,
        call: *const fn (?*anyopaque, Event, DispatchPhase, *Propagation) void,
        release: ?*const fn (?*anyopaque) void = null,
    };
}
pub const KeyListener = Listener(events.KeyEvent);
pub const ModifiersChangedListener = Listener(*const events.ModifiersChangedEvent);
pub const DispatchActionListener = struct {
    action_type: *const Definition,
    listener: ActionListener,
};
pub const ActionListener = Listener(Action);

/// Keep a node's listener snapshot alive when a callback clears or republishes
/// the frame. Retaining a snapshot does not copy or double-drop its captures.
fn Listeners(comptime T: type) type {
    return struct {
        const Self = @This();
        // Nodes usually have no keyboard registrations. Keep only one
        // nullable pointer per kind on the node. The first registration
        // owns the tail list as well, so it needs just one allocation.
        const Entry = struct {
            refs: usize = 1,
            value: T,

            fn release(self: *Entry) bool {
                self.refs -= 1;
                if (self.refs != 0) return false;
                const listener = if (T == DispatchActionListener) self.value.listener else self.value;
                if (listener.release) |destroy| destroy(listener.context);
                return true;
            }
            fn drop(self: *Entry, a: Allocator) void {
                if (self.release()) a.destroy(self);
            }
        };
        const Head = struct {
            first: Entry,
            more: std.ArrayList(*Entry) = .empty,

            fn dropPrefix(self: *Head, a: Allocator, tail_len: usize) void {
                const last = self.first.release();
                for (self.more.items[0..tail_len]) |entry| entry.drop(a);
                if (last) {
                    self.more.deinit(a);
                    a.destroy(self);
                }
            }
        };
        const Snapshot = struct {
            head: ?*Head,
            tail_len: usize,
            allocator: Allocator,

            fn len(self: Snapshot) usize {
                return if (self.head == null) 0 else self.tail_len + 1;
            }
            fn get(self: Snapshot, i: usize) T {
                std.debug.assert(i < self.len());
                const head = self.head.?;
                return if (i == 0) head.first.value else head.more.items[i - 1].value;
            }
            fn deinit(self: Snapshot) void {
                if (self.head) |head| head.dropPrefix(self.allocator, self.tail_len);
            }
        };
        head: ?*Head = null,

        fn append(self: *Self, a: Allocator, value: T) !void {
            const head = self.head orelse {
                const first = try a.create(Head);
                first.* = .{ .first = .{ .value = value } };
                self.head = first;
                return;
            };
            try head.more.ensureUnusedCapacity(a, 1);
            const entry = try a.create(Entry);
            entry.* = .{ .value = value };
            head.more.appendAssumeCapacity(entry);
        }

        pub fn len(self: *const Self) usize {
            return if (self.head) |head| 1 + head.more.items.len else 0;
        }
        pub fn get(self: *const Self, i: usize) T {
            const head = self.head.?;
            return if (i == 0) head.first.value else head.more.items[i - 1].value;
        }

        fn snapshot(self: *const Self, a: Allocator) Snapshot {
            // Appends may move the pointer array, but never the head. Read
            // through it on each access and retain only the original prefix.
            const head = self.head orelse return .{ .head = null, .tail_len = 0, .allocator = a };
            head.first.refs += 1;
            for (head.more.items) |entry| entry.refs += 1;
            return .{ .head = head, .tail_len = head.more.items.len, .allocator = a };
        }

        fn clear(self: *Self, a: Allocator) void {
            // As with a vector pop, remove each registration before it
            // runs user cleanup. Drop in reverse registration order.
            while (self.head) |head| {
                if (head.more.last()) |entry| {
                    if (entry.refs == 1) {
                        _ = head.more.pop();
                        entry.drop(a);
                        continue;
                    }
                }
                // All snapshots are prefixes. Once the last entry is held,
                // every earlier one is held too. Detach the frozen array so
                // new registrations cannot overwrite any snapshot's slots.
                self.head = null;
                head.dropPrefix(a, head.more.items.len);
            }
        }
    };
}

pub const DispatchNode = struct {
    key_listeners: Listeners(KeyListener) = .{},
    action_listeners: Listeners(DispatchActionListener) = .{},
    modifiers_changed_listeners: Listeners(ModifiersChangedListener) = .{},
    context: ?KeyContext = null,
    focus_id: ?FocusId = null,
    view_id: ?EntityId = null,
    published_focus: ?FocusId = null,
    published_view: ?EntityId = null,

    // Keep the fields needed to allocate, activate and recycle an empty
    // node together. A slot can stay empty through many generations.
    parent: ?DispatchNodeId = null,
    next_free: ?DispatchNodeId = null,
    generation: usize = 0,
    free: bool = false,
    // Conservative until the entire slot is retired. Failed registrations
    // and paint-only clearing may leave this set on an empty node.
    touched: bool = true,

    fn hasState(self: *const DispatchNode) bool {
        std.debug.assert(self.touched or (self.key_listeners.head == null and self.action_listeners.head == null and
            self.modifiers_changed_listeners.head == null and self.context == null and self.focus_id == null and
            self.view_id == null and self.published_focus == null and self.published_view == null));
        return self.touched;
    }

    fn clearPaintState(self: *DispatchNode, a: Allocator) void {
        if (!self.hasState()) return;
        self.key_listeners.clear(a);
        self.action_listeners.clear(a);
        self.modifiers_changed_listeners.clear(a);
        if (self.context) |*ctx| ctx.deinit(a);
        self.context = null;
    }
};

const Update = struct {
    id: DispatchNodeId,
    generation: usize,
    change: union(enum) {
        focus: FocusId,
        view: EntityId,
        reparent: struct { parent: ?DispatchNodeId, previous: ?DispatchNodeId = null },
    },
};

/// Multiple live nodes can represent the same focus or view (e.g. cached
/// records). Reserve additions before changing any published lookup.
fn Lookup(comptime Id: type) type {
    return struct {
        const Self = @This();
        const Bucket = struct { items: std.ArrayList(DispatchNodeId) = .empty, reserved: usize = 0 };
        map: std.AutoHashMapUnmanaged(Id, Bucket) = .empty,

        fn get(self: *const Self, key: Id) []const DispatchNodeId {
            return if (self.map.get(key)) |bucket| bucket.items.items else &.{};
        }

        fn reserve(self: *Self, a: Allocator, key: Id) !void {
            const result = try self.map.getOrPut(a, key);
            if (!result.found_existing) result.value_ptr.* = .{};
            const bucket = result.value_ptr;
            try bucket.items.ensureUnusedCapacity(a, bucket.reserved + 1);
            bucket.reserved += 1;
        }

        fn add(self: *Self, key: Id, id: DispatchNodeId) void {
            const bucket = self.map.getPtr(key).?;
            if (std.mem.findScalar(DispatchNodeId, bucket.items.items, id) == null) bucket.items.appendAssumeCapacity(id);
        }

        fn remove(self: *Self, a: Allocator, key: Id, id: DispatchNodeId) void {
            const bucket = self.map.getPtr(key) orelse return;
            const index = std.mem.findScalar(DispatchNodeId, bucket.items.items, id) orelse return;
            _ = bucket.items.orderedRemove(index);
            if (bucket.reserved == 0) self.finish(a, key);
        }

        fn finish(self: *Self, a: Allocator, key: Id) void {
            const bucket = self.map.getPtr(key) orelse return;
            bucket.reserved = 0;
            if (bucket.items.items.len == 0) {
                bucket.items.deinit(a);
                _ = self.map.remove(key);
            }
        }

        fn deinit(self: *Self, a: Allocator) void {
            var iter = self.map.valueIterator();
            while (iter.next()) |bucket| bucket.items.deinit(a);
            self.map.deinit(a);
        }
    };
}

pub const Replay = struct {
    keystroke: Keystroke,
    bindings: []const KeyBinding = &.{},
};

pub const DispatchResult = struct {
    pending: []const Keystroke = &.{},
    pending_has_binding: bool = false,
    bindings: []const KeyBinding = &.{},
    to_replay: []const Replay = &.{},
    context_stack: []const KeyContext = &.{},
    arena: Arena,

    pub fn deinit(self: *DispatchResult) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const ReplayBatch = struct {
    items: []const Replay,
    arena: Arena,

    pub fn deinit(self: *ReplayBatch) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const InputMatches = struct {
    bindings: []const KeyBinding,
    pending: bool,
    context_stack: []const KeyContext,
    arena: Arena,

    pub fn deinit(self: *InputMatches) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const DispatchTree = struct {
    pub const snapshotLiveNodes = FrameSnapshot.capture;
    allocator: Allocator,
    keymap: *const Keymap,
    action_registry: *const ActionRegistry,
    nodes: std.ArrayList(DispatchNode) = .empty,
    node_stack: std.ArrayList(DispatchNodeId) = .empty,
    /// Borrowed from live nodes on the current traversal path.
    context_stack: std.ArrayList(KeyContext) = .empty,
    view_stack: std.ArrayList(EntityId) = .empty,
    // A published reparent can change the ancestry of the current traversal.
    // Keep its borrowed contexts intact until the next activation.
    path_current: bool = true,
    // Upper bound on the deepest active view or key context. No node in
    // node_stack[scope_depth..] contributes to either sparse stack.
    scope_depth: usize = 0,
    root_node: ?DispatchNodeId = null,
    free_head: ?DispatchNodeId = null,
    focusable_node_ids: Lookup(FocusId) = .{},
    view_node_ids: Lookup(EntityId) = .{},
    pending_updates: std.ArrayList(Update) = .empty,
    /// Optional application-level action phases, borrowed from the window.
    global_action: ?ActionListener = null,

    pub fn init(allocator: Allocator, keymap: *const Keymap, registry: *const ActionRegistry) DispatchTree {
        return .{ .allocator = allocator, .keymap = keymap, .action_registry = registry };
    }

    pub fn deinit(self: *DispatchTree) void {
        const a = self.allocator;
        for (self.nodes.items) |*item| item.clearPaintState(a);
        self.nodes.deinit(a);
        self.node_stack.deinit(a);
        self.context_stack.deinit(a);
        self.view_stack.deinit(a);
        self.focusable_node_ids.deinit(a);
        self.view_node_ids.deinit(a);
        self.pending_updates.deinit(a);
        self.* = undefined;
    }

    /// Clear the traversal and speculative changes. Keep published lookups.
    pub fn deactivate(self: *DispatchTree) void {
        self.clearStacks();
        self.pending_updates.clearRetainingCapacity();
    }

    fn clearStacks(self: *DispatchTree) void {
        self.node_stack.clearRetainingCapacity();
        self.context_stack.clearRetainingCapacity();
        self.view_stack.clearRetainingCapacity();
        self.path_current = true;
        self.scope_depth = 0;
    }

    pub fn pendingUpdatesLen(self: *const DispatchTree) usize {
        return self.pending_updates.items.len;
    }
    pub fn truncatePendingUpdates(self: *DispatchTree, n: usize) void {
        self.pending_updates.items.len = @min(n, self.pending_updates.items.len);
    }
    pub fn rootNodeId(self: *const DispatchTree) ?DispatchNodeId {
        return self.root_node;
    }
    pub fn activeNodeId(self: *const DispatchTree) ?DispatchNodeId {
        return self.node_stack.getLastOrNull();
    }
    pub fn node(self: *const DispatchTree, id: DispatchNodeId) *const DispatchNode {
        const entry = &self.nodes.items[id.index()];
        std.debug.assert(!entry.free);
        return entry;
    }

    fn live(self: *const DispatchTree, id: DispatchNodeId) bool {
        return id.index() < self.nodes.items.len and !self.nodes.items[id.index()].free;
    }

    // All listener, context, focus and view registrations pass through
    // this accessor. A reparent alone only changes the topology.
    fn editActive(self: *DispatchTree) *DispatchNode {
        const item = &self.nodes.items[self.activeNodeId().?.index()];
        item.touched = true;
        return item;
    }

    pub fn pushNode(self: *DispatchTree) !DispatchNodeId {
        try self.node_stack.ensureUnusedCapacity(self.allocator, 1);
        const parent = self.activeNodeId();
        const id = if (self.free_head) |candidate| blk: {
            const slot = &self.nodes.items[candidate.index()];
            self.free_head = slot.next_free;
            slot.next_free = null;
            slot.free = false;
            slot.parent = parent;
            slot.generation +%= 1;
            break :blk candidate;
        } else blk: {
            try self.nodes.append(self.allocator, .{ .parent = parent, .touched = false });
            break :blk @as(DispatchNodeId, @fromBackingInt(self.nodes.items.len - 1));
        };
        self.node_stack.appendAssumeCapacity(id);
        return id;
    }

    pub fn popNode(self: *DispatchTree) void {
        const keep = self.node_stack.items.len - 1;
        if (keep < self.scope_depth) self.popScopes(keep);
        self.node_stack.items.len = keep;
    }

    // Visit only the portion that might contain a context or view. A
    // conservative bound is sufficient after removing the deepest scope.
    noinline fn popScopes(self: *DispatchTree, keep: usize) void {
        var depth = self.scope_depth;
        while (depth > keep) {
            depth -= 1;
            const item = self.node(self.node_stack.items[depth]);
            if (item.context != null) _ = self.context_stack.pop();
            if (item.view_id != null) _ = self.view_stack.pop();
        }
        self.scope_depth = if (self.context_stack.items.len == 0 and self.view_stack.items.len == 0) 0 else keep;
    }

    /// Activate an existing node and restore its ancestor views and contexts.
    pub fn setActiveNode(self: *DispatchTree, id: DispatchNodeId) !void {
        if (!self.live(id)) return error.InvalidNode;
        if (self.path_current) {
            const item = self.node(id);
            const active = self.node_stack.items;
            const depth: ?usize = if (item.parent) |parent| blk: {
                if (active.len != 0 and active[active.len - 1] == parent) break :blk active.len;
                if (active.len > 1 and active[active.len - 2] == parent) break :blk active.len - 1;
                if (std.mem.findScalarLast(DispatchNodeId, active, parent)) |i| break :blk i + 1;
                break :blk null;
            } else 0;
            if (depth) |keep| {
                // A whole suffix of unscoped ancestors can disappear at
                // once. No need to load their dispatch nodes to pop them.
                if (!item.hasState() and keep >= self.scope_depth) {
                    if (keep == active.len) return self.node_stack.append(self.allocator, id);
                    active[keep] = id;
                    self.node_stack.items.len = keep + 1;
                    return;
                }
                return self.activateWithScopes(id, item, keep);
            }
        }
        return self.restorePath(id);
    }

    noinline fn activateWithScopes(self: *DispatchTree, id: DispatchNodeId, item: *const DispatchNode, keep: usize) !void {
        // Reserve before removing the old suffix so a failed activation
        // leaves all three traversal stacks unchanged.
        try self.node_stack.ensureTotalCapacity(self.allocator, keep + 1);
        if (item.context != null) try self.context_stack.ensureUnusedCapacity(self.allocator, 1);
        if (item.view_id != null) try self.view_stack.ensureUnusedCapacity(self.allocator, 1);
        if (keep < self.scope_depth) self.popScopes(keep);
        self.node_stack.items.len = keep;
        self.node_stack.appendAssumeCapacity(id);
        if (item.context) |ctx| self.context_stack.appendAssumeCapacity(ctx);
        if (item.view_id) |view| self.view_stack.appendAssumeCapacity(view);
        if (item.context != null or item.view_id != null) self.scope_depth = keep + 1;
    }

    noinline fn restorePath(self: *DispatchTree, id: DispatchNodeId) !void {
        const depth = try self.pathLength(id);
        try self.node_stack.ensureTotalCapacity(self.allocator, depth);
        try self.context_stack.ensureTotalCapacity(self.allocator, depth);
        try self.view_stack.ensureTotalCapacity(self.allocator, depth);
        self.clearStacks();
        var curr: ?DispatchNodeId = id;
        while (curr) |next| {
            const item = self.node(next);
            if (self.scope_depth == 0 and (item.context != null or item.view_id != null))
                self.scope_depth = depth - self.node_stack.items.len;
            self.node_stack.appendAssumeCapacity(next);
            if (item.context) |ctx| self.context_stack.appendAssumeCapacity(ctx);
            if (item.view_id) |view| self.view_stack.appendAssumeCapacity(view);
            curr = item.parent;
        }
        std.mem.reverse(DispatchNodeId, self.node_stack.items);
        std.mem.reverse(KeyContext, self.context_stack.items);
        std.mem.reverse(EntityId, self.view_stack.items);
    }

    pub fn setKeyContext(self: *DispatchTree, ctx: KeyContext) !void {
        const item = self.editActive();
        try self.context_stack.ensureUnusedCapacity(self.allocator, 1);
        const copy = try ctx.clone(self.allocator);
        if (item.context) |*previous| {
            _ = self.context_stack.pop();
            previous.deinit(self.allocator);
        }
        item.context = copy;
        self.context_stack.appendAssumeCapacity(copy);
        self.scope_depth = self.node_stack.items.len;
    }

    fn queue(self: *DispatchTree, id: DispatchNodeId, change: @FieldType(Update, "change")) !void {
        try self.pending_updates.append(self.allocator, .{ .id = id, .generation = self.node(id).generation, .change = change });
    }

    pub fn setFocusId(self: *DispatchTree, id: FocusId) !void {
        try self.queue(self.activeNodeId().?, .{ .focus = id });
        self.editActive().focus_id = id;
    }
    pub fn setViewId(self: *DispatchTree, id: EntityId) !void {
        if (self.view_stack.getLastOrNull()) |previous| if (previous.eql(id)) return;
        try self.view_stack.ensureUnusedCapacity(self.allocator, 1);
        try self.queue(self.activeNodeId().?, .{ .view = id });
        const item = self.editActive();
        if (item.view_id != null) _ = self.view_stack.pop();
        item.view_id = id;
        self.view_stack.appendAssumeCapacity(id);
        self.scope_depth = self.node_stack.items.len;
    }
    pub fn setParent(self: *DispatchTree, id: DispatchNodeId, parent: ?DispatchNodeId) !void {
        try self.queue(id, .{ .reparent = .{ .parent = parent } });
    }

    fn applies(self: *const DispatchTree, update: Update) bool {
        return self.live(update.id) and self.node(update.id).generation == update.generation;
    }

    fn finishReservations(self: *DispatchTree) void {
        for (self.pending_updates.items) |update| switch (update.change) {
            .focus => |id| self.focusable_node_ids.finish(self.allocator, id),
            .view => |id| self.view_node_ids.finish(self.allocator, id),
            .reparent => {},
        };
    }

    /// Commit updates atomically. A failed reservation, bad parent or cycle
    /// keeps the previous frame queryable and leaves the update queue intact.
    pub fn publish(self: *DispatchTree, root: ?DispatchNodeId) !void {
        if (root) |id| if (!self.live(id)) return error.InvalidNode;
        errdefer self.finishReservations();
        for (self.pending_updates.items) |update| {
            if (!self.applies(update)) continue;
            switch (update.change) {
                .focus => |id| try self.focusable_node_ids.reserve(self.allocator, id),
                .view => |id| try self.view_node_ids.reserve(self.allocator, id),
                .reparent => |op| if (op.parent) |parent| {
                    if (!self.live(parent)) return error.InvalidNode;
                },
            }
        }
        for (self.pending_updates.items) |*update| {
            if (!self.applies(update.*) or update.change != .reparent) continue;
            const item = &self.nodes.items[update.id.index()];
            update.change.reparent.previous = item.parent;
            item.parent = update.change.reparent.parent;
        }
        errdefer {
            var i = self.pending_updates.items.len;
            while (i != 0) {
                i -= 1;
                const update = self.pending_updates.items[i];
                if (self.applies(update) and update.change == .reparent)
                    self.nodes.items[update.id.index()].parent = update.change.reparent.previous;
            }
        }
        for (self.pending_updates.items) |update| {
            if (self.applies(update) and update.change == .reparent) _ = try self.pathLength(update.id);
        }
        for (self.pending_updates.items) |update| {
            if (!self.applies(update)) continue;
            const item = &self.nodes.items[update.id.index()];
            switch (update.change) {
                .focus => |id| {
                    if (item.focus_id != id or item.published_focus == id) continue;
                    if (item.published_focus) |old| self.focusable_node_ids.remove(self.allocator, old, update.id);
                    self.focusable_node_ids.add(id, update.id);
                    item.published_focus = id;
                },
                .view => |id| {
                    if (!id.eql(item.view_id orelse continue)) continue;
                    if (item.published_view) |old| {
                        if (old.eql(id)) continue;
                        self.view_node_ids.remove(self.allocator, old, update.id);
                    }
                    self.view_node_ids.add(id, update.id);
                    item.published_view = id;
                },
                .reparent => self.path_current = false,
            }
        }
        self.root_node = root;
        self.finishReservations();
        self.pending_updates.clearRetainingCapacity();
    }

    pub fn clearPaintState(self: *DispatchTree, ids: []const DispatchNodeId) void {
        for (ids) |id| {
            if (!self.live(id)) continue;
            const item = &self.nodes.items[id.index()];
            if (!item.hasState()) continue;
            // Detach all three lists together. Release can register on
            // this same node, free it, or grow the node array. Only the
            // registrations present at entry belong to this cleanup.
            var retired = item.*;
            item.key_listeners = .{};
            item.action_listeners = .{};
            item.modifiers_changed_listeners = .{};
            if (item.context != null) {
                item.context = null;
                if (std.mem.findScalar(DispatchNodeId, self.node_stack.items, id) != null)
                    self.rebuildContexts();
            }
            retired.clearPaintState(self.allocator);
        }
    }

    // The stack borrows the contexts. Remove a retired context before
    // invoking callbacks that can inspect or change the traversal.
    fn rebuildContexts(self: *DispatchTree) void {
        self.context_stack.clearRetainingCapacity();
        self.scope_depth = 0;
        for (self.node_stack.items, 1..) |id, depth| {
            const item = self.node(id);
            if (item.context) |ctx| self.context_stack.appendAssumeCapacity(ctx);
            if (item.context != null or item.view_id != null) self.scope_depth = depth;
        }
    }

    noinline fn retireNode(self: *DispatchTree, item: *DispatchNode, id: DispatchNodeId) void {
        if (item.published_focus) |key| self.focusable_node_ids.remove(self.allocator, key, id);
        if (item.published_view) |key| self.view_node_ids.remove(self.allocator, key, id);
        // Publish the retirement before running destructors. A recursive
        // free sees an inactive slot and a new push can safely reuse it.
        // No pointer into nodes may be used after the first release.
        var retired = item.*;
        item.* = .{ .generation = retired.generation, .free = true, .next_free = self.free_head, .touched = false };
        self.free_head = id;
        retired.clearPaintState(self.allocator);
    }

    pub fn freeNodes(self: *DispatchTree, ids: []const DispatchNodeId) void {
        for (ids) |id| {
            if (!self.live(id)) continue;
            if (std.mem.findScalar(DispatchNodeId, self.node_stack.items, id) != null) self.clearStacks();
            if (self.root_node == id) self.root_node = null;
            const item = &self.nodes.items[id.index()];
            if (item.hasState()) {
                self.retireNode(item, id);
                continue;
            }
            item.parent = null;
            item.free = true;
            item.next_free = self.free_head;
            self.free_head = id;
        }
    }

    pub fn onKeyEvent(self: *DispatchTree, listener: KeyListener) !void {
        try self.editActive().key_listeners.append(self.allocator, listener);
    }
    pub fn onModifiersChanged(self: *DispatchTree, listener: ModifiersChangedListener) !void {
        try self.editActive().modifiers_changed_listeners.append(self.allocator, listener);
    }
    pub fn onAction(self: *DispatchTree, action_type: *const Definition, listener: ActionListener) !void {
        try self.editActive().action_listeners.append(self.allocator, .{ .action_type = action_type, .listener = listener });
    }

    pub fn focusableNodeId(self: *const DispatchTree, focus: FocusId) ?DispatchNodeId {
        const entries = self.focusable_node_ids.get(focus);
        return if (entries.len == 0) null else entries[entries.len - 1];
    }

    pub fn focusContains(self: *const DispatchTree, parent: FocusId, child: FocusId) bool {
        if (parent == child) return true;
        for (self.focusable_node_ids.get(parent)) |id| if (self.focusIsWithin(child, id)) return true;
        return false;
    }

    pub fn focusIsWithin(self: *const DispatchTree, focus: FocusId, root: DispatchNodeId) bool {
        for (self.focusable_node_ids.get(focus)) |start| {
            var curr: ?DispatchNodeId = start;
            var remaining = self.nodes.items.len;
            while (curr) |id| {
                if (remaining == 0 or !self.live(id)) break;
                remaining -= 1;
                if (id == root) return true;
                curr = self.node(id).parent;
            }
        }
        return false;
    }

    fn pathLength(self: *const DispatchTree, target: ?DispatchNodeId) !usize {
        var depth: usize = 0;
        var curr = target;
        while (curr) |id| {
            if (!self.live(id)) return error.InvalidNode;
            if (depth >= self.nodes.items.len) return error.CyclicParent;
            depth += 1;
            curr = self.node(id).parent;
        }
        return depth;
    }

    /// Caller owns the slice, in root-to-target order.
    pub fn dispatchPath(self: *const DispatchTree, a: Allocator, target: ?DispatchNodeId) ![]DispatchNodeId {
        const path = try a.alloc(DispatchNodeId, try self.pathLength(target));
        self.fillPath(target, path);
        return path;
    }

    fn fillPath(self: *const DispatchTree, target: ?DispatchNodeId, path: []DispatchNodeId) void {
        var curr = target;
        var i = path.len;
        while (curr) |id| {
            i -= 1;
            path[i] = id;
            curr = self.node(id).parent;
        }
    }

    /// Focusable ancestors of the most recently published occurrence.
    /// Caller owns the slice.
    pub fn focusPath(self: *const DispatchTree, a: Allocator, focus: FocusId) ![]FocusId {
        var path: std.ArrayList(FocusId) = .empty;
        errdefer path.deinit(a);
        var curr = self.focusableNodeId(focus);
        var remaining = self.nodes.items.len;
        while (curr) |id| {
            if (remaining == 0) return error.CyclicParent;
            remaining -= 1;
            if (!self.live(id)) return error.InvalidNode;
            const item = self.node(id);
            if (item.published_focus) |key| try path.append(a, key);
            curr = item.parent;
        }
        std.mem.reverse(FocusId, path.items);
        return path.toOwnedSlice(a);
    }

    pub const ViewPath = struct {
        tree: *const DispatchTree,
        roots: []const DispatchNodeId,
        curr: ?DispatchNodeId = null,
        remaining: usize = 0,
        pub fn next(self: *ViewPath) ?EntityId {
            while (true) {
                if (self.curr) |id| {
                    if (self.remaining == 0 or !self.tree.live(id)) {
                        self.curr = null;
                        continue;
                    }
                    self.remaining -= 1;
                    const item = self.tree.node(id);
                    self.curr = item.parent;
                    if (item.published_view) |view| return view;
                } else {
                    if (self.roots.len == 0) return null;
                    self.curr = self.roots[0];
                    self.remaining = self.tree.nodes.items.len;
                    self.roots = self.roots[1..];
                }
            }
        }
    };

    /// Walk each occurrence of this view, proceeding up to the root.
    pub fn viewPathReversed(self: *const DispatchTree, view: EntityId) ViewPath {
        return .{ .tree = self, .roots = self.view_node_ids.get(view) };
    }

    pub fn isActionAvailable(self: *const DispatchTree, action: Action, target: ?DispatchNodeId) bool {
        var curr = target;
        var remaining = self.nodes.items.len;
        while (curr) |id| {
            if (remaining == 0 or !self.live(id)) return false;
            remaining -= 1;
            const item = self.node(id);
            for (0..item.action_listeners.len()) |i| {
                if (item.action_listeners.get(i).action_type == action.definition) return true;
            }
            curr = item.parent;
        }
        return false;
    }

    /// Build registered actions with default parameters, once per type, sorted
    /// by type token. Deinit each action and free the slice with a.
    pub fn availableActions(self: *const DispatchTree, a: Allocator, target: ?DispatchNodeId) ![]Action {
        var result: std.ArrayList(Action) = .empty;
        errdefer {
            for (result.items) |action| action.deinit(a);
            result.deinit(a);
        }
        var path_buffer: PathBuffer = .{};
        defer path_buffer.deinit(a);
        const path = try path_buffer.build(self, a, target);
        for (path) |id| {
            const actions = self.node(id).action_listeners;
            for (0..actions.len()) |index| {
                const token = actions.get(index).action_type;
                if (self.action_registry.lookup(token.name) != token) continue;
                var i: usize = 0;
                while (i < result.items.len and @intFromPtr(result.items[i].definition) < @intFromPtr(token)) i += 1;
                if (i < result.items.len and result.items[i].definition == token) continue;
                const built = token.build(a, "{}") catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => continue,
                };
                errdefer built.deinit(a);
                try result.insert(a, i, built);
            }
        }
        return result.toOwnedSlice(a);
    }

    /// Capture proceeds from root to target. Bubble reverses the node order
    /// while preserving listener registration order within a node.
    pub fn dispatchAction(self: *const DispatchTree, target: ?DispatchNodeId, action: Action) !bool {
        var path_buffer: PathBuffer = .{};
        defer path_buffer.deinit(self.allocator);
        const path = try path_buffer.build(self, self.allocator, target);
        var propagation: Propagation = .{};
        if (self.global_action) |global| global.call(global.context, action, .capture, &propagation);
        if (!propagation.active) return false;
        for ([_]DispatchPhase{ .capture, .bubble }) |phase| {
            for (0..path.len) |i| {
                const id = path[if (phase == .capture) i else path.len - 1 - i];
                if (!self.live(id)) continue;
                const listeners = self.node(id).action_listeners.snapshot(self.allocator);
                defer listeners.deinit();
                for (0..listeners.len()) |index| {
                    const entry = listeners.get(index);
                    if (entry.action_type != action.definition) continue;
                    if (phase == .bubble) propagation.stop();
                    const listener = entry.listener;
                    listener.call(listener.context, action, phase, &propagation);
                    if (!propagation.active) return false;
                }
            }
        }
        if (self.global_action) |global| global.call(global.context, action, .bubble, &propagation);
        return propagation.active;
    }

    pub fn dispatchActionOnNode(self: *const DispatchTree, target: ?DispatchNodeId, action: Action) !void {
        _ = try self.dispatchAction(target, action);
    }

    /// Routes the raw event, followed by the modifier-specific listeners.
    /// Returns true if propagation is still active.
    pub fn dispatchKeyEvent(self: *const DispatchTree, target: ?DispatchNodeId, event: events.KeyEvent) !bool {
        var path_buffer: PathBuffer = .{};
        defer path_buffer.deinit(self.allocator);
        const path = try path_buffer.build(self, self.allocator, target);
        var propagation: Propagation = .{};
        try self.dispatchKeyEventOnPath(path, event, &propagation);
        return propagation.active;
    }

    /// Keep both the original path and propagation state across interception
    /// and replay. The first raw handler can explicitly resume propagation.
    pub fn dispatchKeyEventOnPath(self: *const DispatchTree, path: []const DispatchNodeId, event: events.KeyEvent, propagation: *Propagation) !void {
        for ([_]DispatchPhase{ .capture, .bubble }) |phase| {
            for (0..path.len) |i| {
                const id = path[if (phase == .capture) i else path.len - 1 - i];
                if (!self.live(id)) continue;
                const listeners = self.node(id).key_listeners.snapshot(self.allocator);
                defer listeners.deinit();
                for (0..listeners.len()) |index| {
                    const listener = listeners.get(index);
                    listener.call(listener.context, event, phase, propagation);
                    if (!propagation.active) return;
                }
            }
        }
        if (propagation.active and event == .modifiers_changed) {
            var i = path.len;
            while (i != 0) {
                i -= 1;
                const id = path[i];
                if (!self.live(id)) continue;
                const listeners = self.node(id).modifiers_changed_listeners.snapshot(self.allocator);
                defer listeners.deinit();
                for (0..listeners.len()) |index| {
                    const listener = listeners.get(index);
                    listener.call(listener.context, event.modifiers_changed, .bubble, propagation);
                    if (!propagation.active) return;
                }
            }
        }
    }

    /// Borrow the returned bindings until keymap mutation. Free the pointer slice.
    pub fn bindingsForAction(self: *const DispatchTree, a: Allocator, action: Action, contexts: []const KeyContext) ![]*const KeyBinding {
        return self.keymap.bindingsForActionInContext(a, action, contexts);
    }

    pub fn highestPrecedenceBindingForAction(self: *const DispatchTree, action: Action, contexts: []const KeyContext) !?*const KeyBinding {
        const bindings = try self.bindingsForAction(self.allocator, action, contexts);
        defer self.allocator.free(bindings);
        return if (bindings.len == 0) null else bindings[bindings.len - 1];
    }

    pub fn possibleNextBindingsForInput(self: *const DispatchTree, a: Allocator, input: []const Keystroke, contexts: []const KeyContext) ![]*const KeyBinding {
        return self.keymap.possibleNextBindingsForInput(a, input, contexts);
    }

    fn copyContexts(self: *const DispatchTree, arena: Allocator, path: []const DispatchNodeId) ![]const KeyContext {
        // Dispatch results outlive the frame. Pack the ordered contexts,
        // their entries and the string bytes together in the result arena.
        const Entry = keymap_module.ContextEntry;
        comptime std.debug.assert(@alignOf(KeyContext) >= @alignOf(Entry));
        var count: usize = 0;
        var entries: usize = 0;
        var bytes: usize = 0;
        for (path) |id| {
            if (!self.live(id)) return error.InvalidNode;
            const ctx = self.node(id).context orelse continue;
            count += 1;
            entries +|= ctx.entries.items.len;
            for (ctx.entries.items) |entry| {
                bytes +|= entry.key.len;
                if (entry.value) |v| bytes +|= v.len;
            }
        }
        if (count == 0) return &.{};
        const total = count *| @sizeOf(KeyContext) +| entries *| @sizeOf(Entry) +| bytes;
        if (total == std.math.maxInt(usize)) return error.OutOfMemory;
        const block = try arena.alignedAlloc(u8, .fromByteUnits(@alignOf(KeyContext)), total);
        var buffer = std.heap.FixedBufferAllocator.init(block);
        const a = buffer.allocator();
        const contexts = try a.alloc(KeyContext, count);
        var remaining = try a.alloc(Entry, entries);
        var index: usize = 0;
        for (path) |id| {
            const ctx = self.node(id).context orelse continue;
            const dest = remaining[0..ctx.entries.items.len];
            remaining = remaining[dest.len..];
            for (dest, ctx.entries.items) |*copy, entry| {
                copy.* = .{
                    .key = try a.dupe(u8, entry.key),
                    .value = if (entry.value) |v| try a.dupe(u8, v) else null,
                };
            }
            contexts[index] = .{ .entries = .fromOwnedSlice(dest) };
            index += 1;
        }
        return contexts;
    }

    fn copyBindings(arena: Allocator, items: []const *const KeyBinding) ![]const KeyBinding {
        const bindings = try arena.alloc(KeyBinding, items.len);
        for (items, bindings) |item, *dest| dest.* = try item.clone(arena);
        return bindings;
    }

    pub fn bindingsForInput(self: *const DispatchTree, input: []const Keystroke, path: []const DispatchNodeId) !InputMatches {
        var arena = Arena.init(self.allocator);
        errdefer arena.deinit();
        const contexts = try self.copyContexts(arena.allocator(), path);
        const matches = try self.keymap.bindingsForInput(self.allocator, input, contexts);
        defer matches.deinit(self.allocator);
        const bindings = try copyBindings(arena.allocator(), matches.bindings);
        return .{ .arena = arena, .bindings = bindings, .pending = matches.pending, .context_stack = contexts };
    }

    /// Match the previous pending input plus the new event. A longer chord
    /// defers dispatch of an otherwise complete shorter binding. Replay failed
    /// prefixes in order, retrying progressively shorter suffixes.
    pub fn dispatchKey(self: *const DispatchTree, pending: []const Keystroke, keystroke: Keystroke, path: []const DispatchNodeId) !DispatchResult {
        var result: DispatchResult = .{ .arena = Arena.init(self.allocator) };
        errdefer result.deinit();
        const arena = result.arena.allocator();
        result.context_stack = try self.copyContexts(arena, path);
        // A single event only needs owned storage if it starts a chord.
        var single = [1]Keystroke{keystroke};
        var input: []Keystroke = if (pending.len == 0) &single else blk: {
            const combined = try arena.alloc(Keystroke, pending.len + 1);
            @memcpy(combined[0..pending.len], pending);
            combined[pending.len] = keystroke;
            break :blk combined;
        };
        var replays: std.ArrayList(Replay) = .empty;
        while (true) {
            const matches = try self.keymap.bindingsForInput(self.allocator, input, result.context_stack);
            defer matches.deinit(self.allocator);
            if (matches.pending) {
                if (pending.len == 0) input = try arena.dupe(Keystroke, input);
                for (input) |*stroke| stroke.* = try stroke.clone(arena);
                result.pending = input;
                result.pending_has_binding = matches.bindings.len != 0;
                break;
            }
            if (matches.bindings.len != 0) {
                result.bindings = try copyBindings(arena, matches.bindings);
                break;
            }
            if (input.len == 1) break;
            const consumed = try self.replayPrefix(arena, input[0 .. input.len - 1], result.context_stack, &replays);
            input = input[consumed..];
        }
        result.to_replay = replays.items;
        return result;
    }

    /// On timeout, consume the longest complete binding from the front,
    /// falling back to the first raw stroke. Empty input yields an empty batch.
    pub fn flushDispatch(self: *const DispatchTree, pending: []const Keystroke, path: []const DispatchNodeId) !ReplayBatch {
        var arena = Arena.init(self.allocator);
        errdefer arena.deinit();
        const contexts = try self.copyContexts(arena.allocator(), path);
        var replays: std.ArrayList(Replay) = .empty;
        var input = pending;
        while (input.len != 0) {
            const consumed = try self.replayPrefix(arena.allocator(), input, contexts, &replays);
            input = input[consumed..];
        }
        return .{ .arena = arena, .items = replays.items };
    }

    fn replayPrefix(self: *const DispatchTree, arena: Allocator, input: []const Keystroke, contexts: []const KeyContext, replays: *std.ArrayList(Replay)) !usize {
        var n = input.len;
        while (n > 0) : (n -= 1) {
            const matches = try self.keymap.bindingsForInput(self.allocator, input[0..n], contexts);
            defer matches.deinit(self.allocator);
            if (matches.bindings.len == 0 and n > 1) continue;
            try replays.append(arena, .{
                .keystroke = try input[n - 1].clone(arena),
                .bindings = try copyBindings(arena, matches.bindings),
            });
            return n;
        }
        unreachable;
    }
};

const testing = std.testing;
const alloc = testing.allocator;
const FocusRegistry = @import("focus.zig").FocusRegistry;
const alpha = Action.unit("test::Alpha");
const beta = Action.unit("test::Beta");

test "dispatch retirement permits recursive release of the same slot exactly once" {
    const Hook = struct {
        tree: *DispatchTree,
        id: DispatchNodeId,
        count: usize = 0,
        fn call(_: ?*anyopaque, _: events.KeyEvent, _: DispatchPhase, _: *Propagation) void {}
        fn release(raw: ?*anyopaque) void {
            const hook: *@This() = @ptrCast(@alignCast(raw.?));
            hook.count += 1;
            hook.tree.freeNodes(&.{hook.id});
        }
    };
    var registry = try ActionRegistry.init(alloc);
    defer registry.deinit();
    var map = Keymap.init(alloc);
    defer map.deinit();
    var tree = DispatchTree.init(alloc, &map, &registry);
    defer tree.deinit();
    const id = try tree.pushNode();
    var hook = Hook{ .tree = &tree, .id = id };
    try tree.onKeyEvent(.{ .context = &hook, .call = Hook.call, .release = Hook.release });
    try tree.publish(id);
    tree.freeNodes(&.{id});
    try testing.expectEqual(1, hook.count);
    try testing.expectEqual(id, tree.free_head.?);
    try testing.expect(tree.nodes.items[id.index()].next_free == null);
    try testing.expectEqual(id, try tree.pushNode());
    try testing.expect(try tree.pushNode() != id);
}

test "dispatch paint cleanup keeps registrations made by the release callback" {
    const Hook = struct {
        tree: *DispatchTree,
        drops: usize = 0,
        fn call(_: ?*anyopaque, _: events.KeyEvent, _: DispatchPhase, _: *Propagation) void {}
        fn release(raw: ?*anyopaque) void {
            const hook: *@This() = @ptrCast(@alignCast(raw.?));
            hook.drops += 1;
            if (hook.drops == 1) hook.tree.onKeyEvent(.{
                .context = hook,
                .call = call,
                .release = release,
            }) catch @panic("failed to install replacement");
        }
    };
    var registry = try ActionRegistry.init(alloc);
    defer registry.deinit();
    var map = Keymap.init(alloc);
    defer map.deinit();
    var tree = DispatchTree.init(alloc, &map, &registry);
    defer tree.deinit();
    const id = try tree.pushNode();
    var hook = Hook{ .tree = &tree };
    try tree.onKeyEvent(.{ .context = &hook, .call = Hook.call, .release = Hook.release });
    tree.clearPaintState(&.{id});
    try testing.expectEqual(1, hook.drops);
    try testing.expectEqual(1, tree.node(id).key_listeners.len());
    tree.clearPaintState(&.{id});
    try testing.expectEqual(2, hook.drops);
    try testing.expectEqual(0, tree.node(id).key_listeners.len());
}

test "dispatch cleanup preserves a replacement root and its context through node array growth" {
    const Hook = struct {
        tree: *DispatchTree,
        id: DispatchNodeId,
        replacement: KeyContext,
        calls: usize = 0,
        failure: ?anyerror = null,

        fn call(_: ?*anyopaque, _: events.KeyEvent, _: DispatchPhase, _: *Propagation) void {}
        fn release(raw: ?*anyopaque) void {
            const hook: *@This() = @ptrCast(@alignCast(raw.?));
            hook.calls += 1;
            hook.replace() catch |err| {
                hook.failure = err;
            };
        }
        fn replace(self: *@This()) !void {
            const tree = self.tree;
            try testing.expectEqual(0, tree.context_stack.items.len);
            if (tree.rootNodeId() == null) {
                try testing.expect(tree.activeNodeId() == null);
                try testing.expectEqual(self.id, try tree.pushNode());
            }
            try tree.setKeyContext(self.replacement);
            try tree.setViewId(.fromU64(23));
            try tree.onKeyEvent(.{ .call = call });
            const capacity = tree.nodes.capacity;
            while (tree.nodes.capacity == capacity) {
                _ = try tree.pushNode();
                tree.popNode();
            }
            try tree.publish(self.id);
        }
    };
    var registry = try ActionRegistry.init(alloc);
    defer registry.deinit();
    var map = Keymap.init(alloc);
    defer map.deinit();
    var original = try KeyContext.parse(alloc, "Original");
    defer original.deinit(alloc);
    var next = try KeyContext.parse(alloc, "Next");
    defer next.deinit(alloc);
    for ([_]bool{ false, true }) |retire| {
        var tree = DispatchTree.init(alloc, &map, &registry);
        defer tree.deinit();
        const id = try tree.pushNode();
        var hook = Hook{ .tree = &tree, .id = id, .replacement = next };
        try tree.setKeyContext(original);
        try tree.setViewId(.fromU64(17));
        try tree.onKeyEvent(.{ .context = &hook, .call = Hook.call, .release = Hook.release });
        try tree.publish(id);
        const generation = tree.node(id).generation;
        if (retire) tree.freeNodes(&.{id}) else tree.clearPaintState(&.{id});
        if (hook.failure) |err| return err;
        try testing.expectEqual(1, hook.calls);
        try testing.expectEqual(id, tree.rootNodeId().?);
        try testing.expectEqual(id, tree.activeNodeId().?);
        try testing.expectEqual(generation + @as(usize, @intFromBool(retire)), tree.node(id).generation);
        try testing.expectEqual(1, tree.node(id).key_listeners.len());
        try testing.expectEqual(1, tree.context_stack.items.len);
        try testing.expect(next.eql(tree.context_stack.items[0]));
        try testing.expectEqual(1, tree.view_stack.items.len);
        try testing.expect(tree.view_stack.items[0].eql(.fromU64(23)));
        try testing.expect(tree.node(id).published_view.?.eql(.fromU64(23)));
    }
}

test "dispatch reuse preserves shuffled free order, generation and parent through a failed stack growth" {
    var registry = try ActionRegistry.init(alloc);
    defer registry.deinit();
    var map = Keymap.init(alloc);
    defer map.deinit();
    var failing = testing.FailingAllocator.init(alloc, .{});
    var tree = DispatchTree.init(failing.allocator(), &map, &registry);
    defer tree.deinit();
    var rng = std.Random.DefaultPrng.init(0x15ac_924e);
    var ids: [257]DispatchNodeId = undefined;
    for (&ids) |*id| {
        id.* = try tree.pushNode();
        tree.popNode();
    }
    rng.random().shuffle(DispatchNodeId, &ids);
    tree.freeNodes(&ids);
    const capacity = tree.node_stack.capacity;
    try testing.expect(capacity < ids.len);
    var parent: ?DispatchNodeId = null;
    for (0..ids.len) |i| {
        const expected = ids[ids.len - i - 1];
        const generation = tree.nodes.items[expected.index()].generation;
        if (i == capacity) {
            failing.fail_index = failing.alloc_index;
            failing.resize_fail_index = failing.resize_index;
            try testing.expectError(error.OutOfMemory, tree.pushNode());
            try testing.expectEqual(expected, tree.free_head.?);
            try testing.expectEqual(parent, tree.activeNodeId());
            try testing.expectEqual(generation, tree.nodes.items[expected.index()].generation);
            failing.fail_index = std.math.maxInt(usize);
            failing.resize_fail_index = std.math.maxInt(usize);
        }
        const id = try tree.pushNode();
        try testing.expectEqual(expected, id);
        try testing.expectEqual(parent, tree.node(id).parent);
        try testing.expectEqual(generation + 1, tree.node(id).generation);
        try testing.expect(tree.node(id).next_free == null);
        parent = id;
    }
    try testing.expect(tree.free_head == null);
}

test "dispatch skips unscoped suffixes without changing traversal through clears and published moves" {
    const Check = struct {
        fn path(tree: *const DispatchTree, last: ?DispatchNodeId) !void {
            const ids = try tree.dispatchPath(alloc, last);
            defer alloc.free(ids);
            try testing.expectEqualSlices(DispatchNodeId, ids, tree.node_stack.items);
            var views: usize = 0;
            var contexts: usize = 0;
            var deepest: usize = 0;
            for (ids, 1..) |id, depth| {
                const node = tree.node(id);
                if (node.view_id) |view| {
                    try testing.expect(view.eql(tree.view_stack.items[views]));
                    views += 1;
                    deepest = depth;
                }
                if (node.context) |ctx| {
                    try testing.expect(ctx.eql(tree.context_stack.items[contexts]));
                    contexts += 1;
                    deepest = depth;
                }
            }
            try testing.expectEqual(views, tree.view_stack.items.len);
            try testing.expectEqual(contexts, tree.context_stack.items.len);
            try testing.expect(tree.scope_depth >= deepest and tree.scope_depth <= ids.len);
        }
    };
    var registry = try ActionRegistry.init(alloc);
    defer registry.deinit();
    var map = Keymap.init(alloc);
    defer map.deinit();
    var tree = DispatchTree.init(alloc, &map, &registry);
    defer tree.deinit();
    var ctx = try KeyContext.parse(alloc, "Editor");
    defer ctx.deinit(alloc);
    var chain: [80]DispatchNodeId = undefined;
    for (&chain, 0..) |*id, i| {
        id.* = try tree.pushNode();
        if (i == 0 or i == 30) try tree.setViewId(.fromU64(i + 1));
        if (i == 0 or i == 10 or i == 42) try tree.setKeyContext(ctx);
    }
    try tree.publish(chain[0]);
    try Check.path(&tree, chain[79]);
    for ([_]usize{ 53, 12, 1 }) |parent| {
        try tree.setActiveNode(chain[parent]);
        const child = try tree.pushNode();
        try tree.setActiveNode(chain[79]);
        try tree.setActiveNode(child);
        try Check.path(&tree, child);
    }
    try tree.setActiveNode(chain[79]);
    tree.clearPaintState(&.{ chain[0], chain[42] });
    try Check.path(&tree, chain[79]);
    try tree.setParent(chain[26], chain[4]);
    try tree.publish(chain[0]);
    try tree.setActiveNode(chain[79]);
    try Check.path(&tree, chain[79]);
    while (tree.activeNodeId()) |id| {
        const parent = tree.node(id).parent;
        tree.popNode();
        try Check.path(&tree, parent);
    }
}

test "dispatch key snapshots preserve capture order across slot recycling and see the replacement on bubble" {
    const Log = struct {
        tree: *DispatchTree,
        id: DispatchNodeId,
        calls: usize = 0,
        drops: usize = 0,

        fn from(raw: ?*anyopaque) *@This() {
            return @ptrCast(@alignCast(raw.?));
        }
        fn first(raw: ?*anyopaque, _: events.KeyEvent, phase: DispatchPhase, _: *Propagation) void {
            const log = from(raw);
            std.debug.assert(phase == .capture and log.calls == 0);
            log.calls = 1;
            log.tree.freeNodes(&.{log.id});
            std.debug.assert(log.drops == 0);
            const fresh = log.tree.pushNode() catch unreachable;
            std.debug.assert(fresh == log.id);
            log.tree.onKeyEvent(.{ .call = replacement, .release = drop, .context = log }) catch unreachable;
            log.tree.publish(fresh) catch unreachable;
        }
        fn second(raw: ?*anyopaque, _: events.KeyEvent, phase: DispatchPhase, _: *Propagation) void {
            const log = from(raw);
            std.debug.assert(phase == .capture and log.calls == 1 and log.drops == 0);
            log.calls = 12;
        }
        fn replacement(raw: ?*anyopaque, _: events.KeyEvent, phase: DispatchPhase, state: *Propagation) void {
            const log = from(raw);
            std.debug.assert(phase == .bubble and log.calls == 12 and log.drops == 2);
            log.calls = 123;
            state.stop();
        }
        fn drop(raw: ?*anyopaque) void {
            from(raw).drops += 1;
        }
    };
    var registry = try ActionRegistry.init(alloc);
    defer registry.deinit();
    var map = Keymap.init(alloc);
    defer map.deinit();
    var tree = DispatchTree.init(alloc, &map, &registry);
    defer tree.deinit();
    const id = try tree.pushNode();
    var log = Log{ .id = id, .tree = &tree };
    try tree.onKeyEvent(.{ .context = &log, .call = Log.first, .release = Log.drop });
    try tree.onKeyEvent(.{ .context = &log, .call = Log.second, .release = Log.drop });
    try tree.publish(id);
    try testing.expect(!try tree.dispatchKeyEvent(id, .{ .modifiers_changed = &.{} }));
    try testing.expectEqual(123, log.calls);
    try testing.expectEqual(2, log.drops);
    tree.clearPaintState(&.{id});
    try testing.expectEqual(3, log.drops);
}

test "dispatch listener heads, growth and snapshots survive all allocation failures" {
    const Probe = struct {
        fn call(_: ?*anyopaque, _: events.KeyEvent, _: DispatchPhase, _: *Propagation) void {}
        fn release(raw: ?*anyopaque) void {
            const drops: *usize = @ptrCast(@alignCast(raw.?));
            drops.* += 1;
        }
        fn exercise(gpa: Allocator) !void {
            var registered: usize = 0;
            var drops: usize = 0;
            defer std.debug.assert(drops == registered);
            var list: Listeners(KeyListener) = .{};
            defer list.clear(gpa);
            const listener = KeyListener{ .context = &drops, .call = call, .release = release };
            try list.append(gpa, listener);
            registered += 1;
            const first = list.snapshot(gpa);
            defer first.deinit();
            for (1..12) |i| {
                list.append(gpa, listener) catch |err| {
                    try testing.expectEqual(i, list.len());
                    try testing.expectEqual(0, drops);
                    return err;
                };
                registered += 1;
            }
            const all = list.snapshot(gpa);
            defer all.deinit();
            list.clear(gpa);
            try testing.expectEqual(0, drops);
            try testing.expectEqual(0, list.len());
            try testing.expectEqual(1, first.len());
            try testing.expectEqual(12, all.len());
            try list.append(gpa, listener);
            registered += 1;
            list.clear(gpa);
            try testing.expectEqual(1, drops);
        }
    };
    try testing.expectEqual(@sizeOf(usize), @sizeOf(Listeners(KeyListener)));
    try testing.checkAllAllocationFailures(alloc, Probe.exercise, .{});
}

test "activation preserves sparse contexts and views across branches and published moves" {
    var registry = try ActionRegistry.init(alloc);
    defer registry.deinit();
    var map = Keymap.init(alloc);
    defer map.deinit();
    var tree = DispatchTree.init(alloc, &map, &registry);
    defer tree.deinit();
    var workspace = try KeyContext.parse(alloc, "Workspace");
    defer workspace.deinit(alloc);
    var editor = try KeyContext.parse(alloc, "Editor");
    defer editor.deinit(alloc);
    var rng = std.Random.DefaultPrng.init(0x8033604e);
    const random = rng.random();
    var nodes: [100]DispatchNodeId = undefined;
    for (&nodes, 0..) |*id, i| {
        if (i != 0) try tree.setActiveNode(nodes[if (i < 4) i - 1 else random.uintLessThan(usize, i)]);
        id.* = try tree.pushNode();
        if (i % 2 == 0) try tree.setKeyContext(if (i % 4 == 0) workspace else editor);
        if (i % 3 == 0) try tree.setViewId(.fromU64(i + 1));
    }
    try tree.publish(nodes[0]);
    // Change the active node's grandparent while its parent is on the stack.
    try tree.setActiveNode(nodes[3]);
    try tree.setParent(nodes[2], nodes[0]);
    try tree.publish(nodes[0]);
    for (0..1000) |i| {
        const id = if (i == 0) nodes[3] else nodes[random.uintLessThan(usize, nodes.len)];
        try tree.setActiveNode(id);
        const path = try tree.dispatchPath(alloc, id);
        defer alloc.free(path);
        try testing.expectEqualSlices(DispatchNodeId, path, tree.node_stack.items);
        var contexts: usize = 0;
        var views: usize = 0;
        for (path) |step| {
            if (tree.node(step).context) |context| {
                try testing.expect(context.eql(tree.context_stack.items[contexts]));
                contexts += 1;
            }
            if (tree.node(step).view_id) |view| {
                try testing.expect(view.eql(tree.view_stack.items[views]));
                views += 1;
            }
        }
        try testing.expectEqual(contexts, tree.context_stack.items.len);
        try testing.expectEqual(views, tree.view_stack.items.len);
    }
    const active = tree.activeNodeId();
    try testing.expectError(error.InvalidNode, tree.setActiveNode(@fromBackingInt(@intCast(nodes.len))));
    try testing.expectEqual(active, tree.activeNodeId());
}

test "published lookups, active contexts, reparent rollback, duplicate focus and slot reuse" {
    var registry = try ActionRegistry.init(alloc);
    defer registry.deinit();
    var map = Keymap.init(alloc);
    defer map.deinit();
    var tree = DispatchTree.init(alloc, &map, &registry);
    defer tree.deinit();
    var focus = try FocusRegistry.init(alloc, testing.io);
    defer focus.deinit();
    var parent = try focus.allocate();
    defer parent.deinit();
    var child = try focus.allocate();
    defer child.deinit();
    var context = try KeyContext.parse(alloc, "Workspace");
    defer context.deinit(alloc);
    const root = try tree.pushNode();
    try tree.setFocusId(parent.id);
    try tree.setViewId(.fromU64(1));
    try tree.setKeyContext(context);
    const editor = try tree.pushNode();
    try tree.setFocusId(child.id);
    try tree.setViewId(.fromU64(2));
    tree.popNode();
    tree.popNode();
    try testing.expect(tree.focusableNodeId(child.id) == null);
    try tree.publish(root);
    try testing.expectEqual(root, tree.rootNodeId());
    try testing.expect(parent.contains(child, &tree));
    try testing.expect(!child.contains(parent, &tree));
    var views = tree.viewPathReversed(.fromU64(2));
    try testing.expect(views.next().?.eql(.fromU64(2)));
    try testing.expect(views.next().?.eql(.fromU64(1)));
    try testing.expect(views.next() == null);
    const path = try tree.focusPath(alloc, child.id);
    defer alloc.free(path);
    try testing.expectEqualSlices(FocusId, &.{ parent.id, child.id }, path);
    try tree.setActiveNode(editor);
    try testing.expectEqual(editor, tree.activeNodeId());
    try testing.expectEqual(1, tree.context_stack.items.len);
    try testing.expectEqual(2, tree.view_stack.items.len);
    tree.deactivate();
    const overlay = try tree.pushNode();
    try tree.setFocusId(child.id);
    tree.popNode();
    try testing.expectEqual(editor, tree.focusableNodeId(child.id));
    try tree.publish(root);
    try testing.expectEqual(overlay, tree.focusableNodeId(child.id));
    try testing.expect(tree.focusIsWithin(child.id, editor));
    try tree.setParent(editor, overlay);
    try testing.expect(parent.contains(child, &tree));
    try tree.publish(root);
    try testing.expect(!parent.contains(child, &tree));
    try tree.setParent(overlay, editor);
    try testing.expectError(error.CyclicParent, tree.publish(root));
    try testing.expect(tree.node(overlay).parent == null);
    tree.truncatePendingUpdates(0);
    try tree.setParent(editor, root);
    try tree.publish(root);
    tree.freeNodes(&.{overlay});
    try testing.expectEqual(editor, tree.focusableNodeId(child.id));
    const reused = try tree.pushNode();
    try testing.expectEqual(overlay, reused);
    try testing.expect(tree.node(reused).focus_id == null);
    tree.clearPaintState(&.{root});
    try testing.expect(tree.node(root).context == null and parent.isRendered(&tree));
}

test "shortcuts for actions reflect scoped unbinds and picker overlay ordering" {
    var arena = Arena.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var registry = try ActionRegistry.init(alloc);
    defer registry.deinit();
    var map = try Keymap.initWithBindings(alloc, &.{
        try KeyBinding.init(a, "tab", alpha, "Editor"),
        try KeyBinding.init(a, "tab", .unbind(alpha.name()), "Editor && edit_prediction"),
        try KeyBinding.init(a, "tab", beta, "Editor && showing_completions"),
    });
    defer map.deinit();
    var tree = DispatchTree.init(alloc, &map, &registry);
    defer tree.deinit();
    const stack = &[_]KeyContext{ try KeyContext.parse(a, "Workspace"), try KeyContext.parse(a, "Editor showing_completions edit_prediction") };
    try testing.expectEqual(0, (try tree.bindingsForAction(a, alpha, stack)).len);
    try testing.expect(try tree.highestPrecedenceBindingForAction(alpha, stack) == null);
    try testing.expectEqual(1, (try tree.bindingsForAction(a, beta, stack)).len);
    const picker = &[_]KeyContext{ try KeyContext.parse(a, "Picker"), try KeyContext.parse(a, "Editor") };
    try testing.expectEqual(1, (try tree.bindingsForAction(a, alpha, picker)).len);
    try testing.expect((try tree.highestPrecedenceBindingForAction(alpha, picker)).?.action.eql(alpha));
    map.clear();
    const overlay = try KeyBinding.init(a, "ctrl-alt-down", alpha, "Picker > Editor");
    const base = try KeyBinding.init(a, "ctrl-alt-down", beta, "Editor");
    try map.addBindings(&.{ overlay, base });
    try testing.expect(try tree.highestPrecedenceBindingForAction(alpha, picker) == null);
    try map.addBindings(&.{overlay});
    try testing.expect((try tree.highestPrecedenceBindingForAction(alpha, picker)).?.action.eql(alpha));
    map.clear();
    try map.addBindings(&.{ overlay, overlay, base });
    try testing.expect(try tree.highestPrecedenceBindingForAction(alpha, picker) == null);
}

test "ambiguous pending bindings, partial chords, suffix recovery and timeout replay own all input" {
    var scratch = Arena.init(alloc);
    defer scratch.deinit();
    const a = scratch.allocator();
    var registry = try ActionRegistry.init(alloc);
    defer registry.deinit();
    var map = try Keymap.initWithBindings(alloc, &.{
        try KeyBinding.init(a, "ctrl-b h", alpha, null),
        try KeyBinding.init(a, "space", alpha, "ContextA"),
        try KeyBinding.init(a, "space f g", beta, "ContextB"),
        try KeyBinding.init(a, "f x", alpha, "ContextB"),
    });
    defer map.deinit();
    var tree = DispatchTree.init(alloc, &map, &registry);
    defer tree.deinit();
    const ctrl = try Keystroke.parse(a, "ctrl-b");
    var first = try tree.dispatchKey(&.{}, ctrl, &.{});
    defer first.deinit();
    try testing.expectEqual(1, first.pending.len);
    try testing.expect(!first.pending_has_binding);
    var complete = try tree.dispatchKey(first.pending, .{ .key = "h" }, &.{});
    defer complete.deinit();
    try testing.expect(complete.pending.len == 0 and !complete.pending_has_binding);
    try testing.expectEqual(1, complete.bindings.len);
    const root = try tree.pushNode();
    try tree.setKeyContext(try KeyContext.parse(a, "ContextB"));
    const space: Keystroke = .{ .key = "space" };
    const f: Keystroke = .{ .key = "f" };
    var partial = try tree.dispatchKey(&.{}, space, &.{root});
    defer partial.deinit();
    try testing.expect(partial.pending.len == 1 and !partial.pending_has_binding);
    const child = try tree.pushNode();
    try tree.setKeyContext(try KeyContext.parse(a, "ContextA"));
    const path = try tree.dispatchPath(a, child);
    var ambiguous = try tree.dispatchKey(&.{}, space, path);
    defer ambiguous.deinit();
    try testing.expect(ambiguous.pending_has_binding and ambiguous.bindings.len == 0);
    const possible = try tree.possibleNextBindingsForInput(a, ambiguous.pending, ambiguous.context_stack);
    try testing.expectEqual(1, possible.len);
    try testing.expect(possible[0].action.eql(beta));
    var matches = try tree.bindingsForInput(ambiguous.pending, path);
    defer matches.deinit();
    try testing.expect(matches.pending and matches.bindings.len == 1);
    var two = try tree.dispatchKey(ambiguous.pending, f, path);
    defer two.deinit();
    try testing.expect(two.pending.len == 2 and !two.pending_has_binding);
    var recovered = try tree.dispatchKey(two.pending, .{ .key = "x" }, path);
    defer recovered.deinit();
    try testing.expectEqual(1, recovered.to_replay.len);
    try testing.expect(recovered.to_replay[0].bindings[0].action.eql(alpha));
    try testing.expect(recovered.bindings[0].action.eql(alpha));
    var invalid = try tree.dispatchKey(two.pending, .{ .key = "z" }, path);
    defer invalid.deinit();
    try testing.expectEqual(2, invalid.to_replay.len);
    try testing.expectEqual(0, invalid.to_replay[1].bindings.len);
    var timeout = try tree.flushDispatch(&.{ space, f, .{ .key = "g" }, ctrl }, path);
    defer timeout.deinit();
    var empty = try tree.flushDispatch(&.{}, path);
    defer empty.deinit();
    try testing.expectEqual(0, empty.items.len);
    tree.freeNodes(&.{ child, root });
    map.clear();
    try testing.expectEqual(2, timeout.items.len);
    try testing.expectEqualStrings("g", timeout.items[0].keystroke.key);
    try testing.expect(timeout.items[0].bindings[0].action.eql(beta));
    try testing.expect(timeout.items[1].keystroke.eql(ctrl) and timeout.items[1].bindings.len == 0);
    try testing.expect(matches.context_stack[1].contains("ContextA"));
    try testing.expect(matches.bindings[0].context_predicate.?.eval(matches.context_stack));
}

test "listener phases, default action consumption, availability and focus routing" {
    const Commands = struct {
        const Copy = action_module.UnitAction("edit::Copy");
        const Select = struct {
            pub const action_name = "edit::Select";
            line: u32,
        };
    };
    const Log = struct {
        keys: usize = 0,
        modifiers: usize = 0,
        actions: usize = 0,
        release_count: usize = 0,
        tree: *DispatchTree,
        node_id: DispatchNodeId,
        fn get(p: ?*anyopaque) *@This() {
            return @ptrCast(@alignCast(p.?));
        }
        fn key(p: ?*anyopaque, _: events.KeyEvent, phase: DispatchPhase, _: *Propagation) void {
            const log = get(p);
            log.keys = log.keys * 10 + @as(usize, if (phase.isCapture()) 1 else 2);
        }
        fn modifiersChanged(p: ?*anyopaque, _: *const events.ModifiersChangedEvent, _: DispatchPhase, state: *Propagation) void {
            get(p).modifiers += 1;
            state.stop();
        }
        fn act(p: ?*anyopaque, _: Action, phase: DispatchPhase, state: *Propagation) void {
            const log = get(p);
            log.actions = log.actions * 10 + @as(usize, if (phase.isBubble()) 2 else 1);
            if (phase.isCapture()) state.propagate();
        }
        fn clear(p: ?*anyopaque, _: Action, _: DispatchPhase, _: *Propagation) void {
            const log = get(p);
            log.tree.clearPaintState(&.{log.node_id});
            std.debug.assert(log.release_count == 0);
        }
        fn release(p: ?*anyopaque) void {
            get(p).release_count += 1;
        }
    };
    var registry = try ActionRegistry.init(alloc);
    defer registry.deinit();
    try registry.register(Commands.Copy);
    try registry.register(Commands.Select);
    var map = Keymap.init(alloc);
    defer map.deinit();
    var tree = DispatchTree.init(alloc, &map, &registry);
    defer tree.deinit();
    var reg = try FocusRegistry.init(alloc, testing.io);
    defer reg.deinit();
    var window = try @import("focus.zig").WindowFocus.init(alloc, &reg, .{});
    defer window.deinit();
    var ancestor = try reg.allocate();
    defer ancestor.deinit();
    var focus = try reg.allocate();
    defer focus.deinit();
    const root = try tree.pushNode();
    var log = Log{ .tree = &tree, .node_id = root };
    const command = Action.unit(Commands.Copy.action_name);
    try tree.setFocusId(ancestor.id);
    try tree.onAction(command.definition, .{ .context = &log, .call = Log.act });
    try tree.onKeyEvent(.{ .context = &log, .call = Log.key });
    const leaf = try tree.pushNode();
    try tree.setFocusId(focus.id);
    try tree.onAction(command.definition, .{ .context = &log, .call = Log.act });
    try tree.onAction(action_module.definitionFor(Commands.Select), .{ .context = &log, .call = Log.act });
    try tree.onKeyEvent(.{ .context = &log, .call = Log.key });
    try tree.onModifiersChanged(.{ .context = &log, .call = Log.modifiersChanged });
    try tree.publish(root);
    window.focus(focus);
    try testing.expect(ancestor.containsFocused(&window, &tree));
    try testing.expect(!ancestor.withinFocused(&window, &tree));
    try testing.expect(tree.isActionAvailable(command, leaf));
    try testing.expect(!tree.isActionAvailable(beta, leaf));
    const available = try tree.availableActions(alloc, leaf);
    defer {
        for (available) |action| action.deinit(alloc);
        alloc.free(available);
    }
    try testing.expectEqual(1, available.len);
    try testing.expect(available[0].eql(command));
    try focus.dispatchAction(command, &tree);
    try testing.expectEqual(112, log.actions);
    try testing.expect(!try tree.dispatchKeyEvent(leaf, .{ .modifiers_changed = &.{} }));
    try testing.expectEqual(1122, log.keys);
    try testing.expectEqual(1, log.modifiers);
    log.node_id = leaf;
    try tree.onAction(beta.definition, .{ .context = &log, .call = Log.clear, .release = Log.release });
    try testing.expect(try tree.dispatchAction(leaf, beta));
    try testing.expectEqual(1, log.release_count);
}

test "canonical dispatch snapshot accounts for slot reuse, contexts and sibling order" {
    var registry = try ActionRegistry.init(alloc);
    defer registry.deinit();
    var map = Keymap.init(alloc);
    defer map.deinit();
    var tree = DispatchTree.init(alloc, &map, &registry);
    defer tree.deinit();
    const root = try tree.pushNode();
    const first = try tree.pushNode();
    try tree.setViewId(.fromU64(1));
    var ctx = try KeyContext.parse(alloc, "Editor");
    defer ctx.deinit(alloc);
    try tree.setKeyContext(ctx);
    const nested = try tree.pushNode();
    tree.popNode();
    tree.popNode();
    const sibling = try tree.pushNode();
    tree.popNode();
    tree.popNode();
    try tree.publish(root);
    const live = &[_]DispatchNodeId{ root, first, sibling, nested };
    var snapshot = try tree.snapshotLiveNodes(alloc, live);
    defer snapshot.deinit();
    try testing.expectEqual(2, snapshot.indices.get(nested).?);
    try testing.expectEqual(1, snapshot.items[2].parent.?);
    try testing.expectEqual(0, snapshot.items[3].parent.?);
    try testing.expectError(error.DuplicateNode, tree.snapshotLiveNodes(alloc, &.{ root, first, first, nested }));
    try testing.expectError(error.MissingLiveNode, tree.snapshotLiveNodes(alloc, &.{ root, first, nested }));
    tree.freeNodes(&.{ sibling, nested });
    try tree.setActiveNode(root);
    const new_sibling = try tree.pushNode();
    tree.popNode();
    try tree.setActiveNode(first);
    const new_nested = try tree.pushNode();
    try tree.publish(root);
    var replacement = try tree.snapshotLiveNodes(alloc, &.{ root, first, new_nested, new_sibling });
    defer replacement.deinit();
    try testing.expect(snapshot.eql(&replacement));
}

fn exerciseDispatch(gpa: Allocator) !void {
    var registry = try ActionRegistry.init(gpa);
    defer registry.deinit();
    var item = try KeyBinding.init(gpa, "x a", alpha, "Workspace");
    defer item.deinit(gpa);
    var map = try Keymap.initWithBindings(gpa, &.{item});
    defer map.deinit();
    var tree = DispatchTree.init(gpa, &map, &registry);
    defer tree.deinit();
    var state = try FocusRegistry.init(gpa, testing.io);
    defer state.deinit();
    var handle = try state.allocate();
    defer handle.deinit();
    const root = try tree.pushNode();
    try tree.setFocusId(handle.id);
    try tree.setViewId(.fromU64(1));
    var ctx = try KeyContext.parse(gpa, "Workspace");
    defer ctx.deinit(gpa);
    try tree.setKeyContext(ctx);
    try tree.publish(root);
    const child = try tree.pushNode();
    try tree.setFocusId(handle.id);
    try tree.setViewId(.fromU64(2));
    tree.publish(root) catch |err| {
        try testing.expectEqual(root, tree.focusableNodeId(handle.id));
        try testing.expectEqual(2, tree.pendingUpdatesLen());
        return err;
    };
    const path = try tree.dispatchPath(gpa, child);
    defer gpa.free(path);
    var result = try tree.dispatchKey(&.{.{ .key = "x" }}, .{ .key = "a" }, path);
    defer result.deinit();
    try testing.expectEqual(1, result.bindings.len);
    var timeout = try tree.flushDispatch(&.{ .{ .key = "x" }, .{ .key = "a" } }, path);
    defer timeout.deinit();
    try testing.expectEqual(1, timeout.items.len);
}

test "allocation failures release dispatch results and preserve published lookups" {
    try testing.checkAllAllocationFailures(alloc, exerciseDispatch, .{});
}

test "key_dispatch action and raw event paths allocate only beyond 32 nodes" {
    var registry = try ActionRegistry.init(alloc);
    defer registry.deinit();
    var map = Keymap.init(alloc);
    defer map.deinit();
    var counter = testing.FailingAllocator.init(alloc, .{});
    var tree = DispatchTree.init(counter.allocator(), &map, &registry);
    defer tree.deinit();
    var chain: [129]DispatchNodeId = undefined;
    for (&chain) |*id| id.* = try tree.pushNode();
    const Calls = struct {
        actions: usize = 0,
        keys: usize = 0,
        changes: usize = 0,

        fn action(ctx: ?*anyopaque, _: Action, _: DispatchPhase, propagation: *Propagation) void {
            const calls: *@This() = @ptrCast(@alignCast(ctx.?));
            calls.actions += 1;
            propagation.propagate();
        }
        fn key(ctx: ?*anyopaque, _: events.KeyEvent, _: DispatchPhase, _: *Propagation) void {
            const calls: *@This() = @ptrCast(@alignCast(ctx.?));
            calls.keys += 1;
        }
        fn changed(ctx: ?*anyopaque, _: *const events.ModifiersChangedEvent, _: DispatchPhase, _: *Propagation) void {
            const calls: *@This() = @ptrCast(@alignCast(ctx.?));
            calls.changes += 1;
        }
    };
    var calls: Calls = .{};
    try tree.setActiveNode(chain[0]);
    for (0..12) |_| {
        try tree.onAction(alpha.definition, .{ .context = &calls, .call = Calls.action });
        try tree.onKeyEvent(.{ .context = &calls, .call = Calls.key });
        try tree.onModifiersChanged(.{ .context = &calls, .call = Calls.changed });
    }
    for ([_]usize{ 0, 1, 16, 31, 32, 33, 129 }) |depth| {
        calls = .{};
        const target = if (depth == 0) null else chain[depth - 1];
        var buffer: PathBuffer = .{};
        defer buffer.deinit(alloc);
        try testing.expectEqualSlices(DispatchNodeId, chain[0..depth], try buffer.build(&tree, alloc, target));
        const before = counter.allocations;
        const freed = counter.deallocations;
        try testing.expect(try tree.dispatchAction(target, alpha));
        try testing.expect(try tree.dispatchKeyEvent(target, .{ .modifiers_changed = &.{} }));
        const registrations: usize = if (depth == 0) 0 else 12;
        try testing.expectEqual(registrations * 2, calls.actions);
        try testing.expectEqual(registrations * 2, calls.keys);
        try testing.expectEqual(registrations, calls.changes);
        const expected: usize = if (depth <= 32) 0 else 2;
        try testing.expectEqual(expected, counter.allocations - before);
        try testing.expectEqual(expected, counter.deallocations - freed);
    }

    var failing = testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    var scratch: PathBuffer = .{};
    defer scratch.deinit(failing.allocator());
    try testing.expectError(error.OutOfMemory, scratch.build(&tree, failing.allocator(), chain[32]));
    try testing.expectEqualSlices(DispatchNodeId, chain[0..32], try scratch.build(&tree, failing.allocator(), chain[31]));
}

test "key_dispatch listener snapshots preserve distinct prefixes without allocating" {
    const Probe = struct {
        drops: usize = 0,
        fn call(_: ?*anyopaque, _: events.KeyEvent, _: DispatchPhase, _: *Propagation) void {}
        fn release(raw: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.drops += 1;
        }
        fn listener(self: *@This()) KeyListener {
            return .{ .context = self, .call = call, .release = release };
        }
    };
    var counter = testing.FailingAllocator.init(alloc, .{});
    const a = counter.allocator();
    var probes: [67]Probe = @splat(.{});
    var list: Listeners(KeyListener) = .{};
    defer list.clear(a);
    for (probes[0..3]) |*probe| try list.append(a, probe.listener());
    const before = counter.allocations;
    const early = list.snapshot(a);
    {
        defer early.deinit();
        try testing.expectEqual(before, counter.allocations);
        for (probes[3..65]) |*probe| try list.append(a, probe.listener());
        const grown = counter.allocations;
        const late = list.snapshot(a);
        {
            defer late.deinit();
            try testing.expectEqual(grown, counter.allocations);
            try list.append(a, probes[65].listener());
            list.clear(a);
            try testing.expectEqual(1, probes[65].drops);
            try list.append(a, probes[66].listener());
            try testing.expectEqual(3, early.len());
            try testing.expectEqual(65, late.len());
            for (probes[0..65], 0..) |*probe, i| {
                try testing.expectEqual(0, probe.drops);
                try testing.expect(late.get(i).context == @as(?*anyopaque, probe));
                if (i < 3) try testing.expect(early.get(i).context == @as(?*anyopaque, probe));
            }
        }
        for (probes[0..66], 0..) |probe, i| try testing.expectEqual(@as(usize, @intFromBool(i >= 3)), probe.drops);
    }
    try testing.expectEqual(0, probes[66].drops);
    list.clear(a);
    for (probes) |probe| try testing.expectEqual(1, probe.drops);
    try testing.expectEqual(counter.allocations, counter.deallocations);
}

test "key_dispatch unmatched strokes allocate only one owned context snapshot" {
    var registry = try ActionRegistry.init(alloc);
    defer registry.deinit();
    var binding = try KeyBinding.init(alloc, "ctrl-k t", alpha, "Editor");
    defer binding.deinit(alloc);
    var map = try Keymap.initWithBindings(alloc, &.{binding});
    defer map.deinit();
    var counter = testing.FailingAllocator.init(alloc, .{});
    var tree = DispatchTree.init(counter.allocator(), &map, &registry);
    defer tree.deinit();
    const root = try tree.pushNode();
    const stroke: Keystroke = .{ .key = "q", .key_char = "q" };
    const before = counter.allocations;
    var plain = try tree.dispatchKey(&.{}, stroke, &.{root});
    defer plain.deinit();
    const empty_cost = counter.allocations - before;
    try testing.expectEqual(0, plain.context_stack.len);
    try testing.expectEqual(0, plain.bindings.len);
    try testing.expectEqual(0, plain.pending.len);
    try testing.expectEqual(0, plain.to_replay.len);
    var workspace = try KeyContext.parse(alloc, "Workspace theme=dark os=linux");
    defer workspace.deinit(alloc);
    var editor = try KeyContext.parse(alloc, "Editor lang=zig mode=insert");
    defer editor.deinit(alloc);
    try tree.setKeyContext(workspace);
    const middle = try tree.pushNode();
    const leaf = try tree.pushNode();
    try tree.setKeyContext(editor);
    const path = [_]DispatchNodeId{ root, middle, leaf };
    const start = counter.allocations;
    var result = try tree.dispatchKey(&.{}, stroke, &path);
    defer result.deinit();
    const populated_cost = counter.allocations - start;
    tree.clearPaintState(&path);
    try testing.expectEqual(2, result.context_stack.len);
    try testing.expect(workspace.eql(result.context_stack[0]));
    try testing.expect(editor.eql(result.context_stack[1]));
    try testing.expectEqual(0, result.bindings.len);
    try testing.expectEqual(0, result.pending.len);
    try testing.expectEqual(0, result.to_replay.len);
    try testing.expectEqual([2]usize{ 0, 1 }, [2]usize{ empty_cost, populated_cost });
}

test "key_dispatch first chord owns its input and distinguishes empty contexts and values" {
    var registry = try ActionRegistry.init(alloc);
    defer registry.deinit();
    var binding = try KeyBinding.init(alloc, "k t", alpha, "Editor");
    defer binding.deinit(alloc);
    var map = try Keymap.initWithBindings(alloc, &.{binding});
    defer map.deinit();
    var tree = DispatchTree.init(alloc, &map, &registry);
    defer tree.deinit();
    const root = try tree.pushNode();
    try tree.setKeyContext(.{});
    const leaf = try tree.pushNode();
    var editor: KeyContext = .{};
    defer editor.deinit(alloc);
    try editor.add(alloc, "Editor");
    try editor.set(alloc, "empty", "");
    try editor.set(alloc, "言語", "日本語");
    try tree.setKeyContext(editor);
    var key = "k".*;
    var character = "κ".*;
    var result = try tree.dispatchKey(&.{}, .{ .key = &key, .key_char = &character }, &.{ root, leaf });
    defer result.deinit();
    key[0] = 'x';
    character = "xy".*;
    tree.clearPaintState(&.{ root, leaf });
    editor.clear(alloc);
    try testing.expectEqual(1, result.pending.len);
    try testing.expectEqualStrings("k", result.pending[0].key);
    try testing.expectEqualStrings("κ", result.pending[0].key_char.?);
    try testing.expect(!result.pending_has_binding);
    try testing.expectEqual(2, result.context_stack.len);
    try testing.expect(result.context_stack[0].isEmpty());
    const copied = result.context_stack[1];
    try testing.expectEqualStrings("Editor", copied.primary().?.key);
    try testing.expectEqualStrings("", copied.get("empty").?);
    try testing.expectEqualStrings("日本語", copied.get("言語").?);
}
