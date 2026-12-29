//! Portable accessibility for a GPUI window. Zig rewrite under Apache-2.0 of
//! zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37,
//! crates/gpui/src/window/a11y.rs, window/a11y/debug.rs, element.rs and
//! accessibility paths in window.rs, window/replay.rs and elements/interactivity.rs.
//!
//! One UI thread owns A11y. The adapter may hold an A11yCallbacks clone on
//! another thread. The allocator and Io must outlive all handles and updates.
//! Start a frame, bracket prepaint with beginElement/endElement, register
//! listeners while painting, then finishFrame. Pass any returned update to
//! the adapter and deinit it. Never replay cached views while accessibility
//! is active. Debug invariant failures are explicit Zig errors.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("a11y/types.zig");
const tree = @import("a11y/tree.zig");
const ids = @import("a11y/ids.zig");
pub const NodeId = types.NodeId;
pub const ROOT_NODE_ID = types.root_node_id;
pub const Node = types.Node;
pub const TreeInfo = types.TreeInfo;
pub const TreeId = types.TreeId;
pub const Rect = types.Rect;
pub const Bounds = types.Bounds;
pub const Size = types.Size;
pub const Point = types.Point;
pub const a11yDeviceRect = types.a11yDeviceRect;
pub const Role = types.Role;
pub const Action = types.Action;
pub const AccessibleAction = Action;
pub const ActionData = types.ActionData;
pub const ActionRequest = types.ActionRequest;
pub const Toggled = types.Toggled;
pub const Orientation = types.Orientation;
pub const TextDirection = types.TextDirection;
pub const TextSelection = types.TextSelection;
pub const TextPosition = types.TextPosition;
pub const TextRun = types.TextRun;
pub const ScrollHint = types.ScrollHint;
pub const ScrollUnit = types.ScrollUnit;
pub const AriaProperties = types.AriaProperties;
pub const divRole = types.divRole;
pub const NodeEntry = tree.NodeEntry;
pub const NodeCreator = tree.NodeCreator;
pub const NodeDebugInfo = tree.NodeDebugInfo;
pub const A11yNodeBuilder = tree.A11yNodeBuilder;
pub const A11ySubtreeBuilder = tree.A11ySubtreeBuilder;
pub const TreeUpdate = tree.TreeUpdate;
pub const TreeDiff = tree.TreeDiff;
pub const PathHash = ids.PathHash;
pub const ElementId = ids.ElementId;
pub const syntheticNodeId = ids.syntheticNodeId;
pub const FocusId = @import("focus.zig").FocusId;
pub const EntityId = @import("entity.zig").EntityId;

pub const debug = @import("a11y/debug.zig");
const actions = @import("a11y/actions.zig");
pub const FrameDebugInfo = debug.FrameDebugInfo;
pub const A11yActionListener = actions.A11yActionListener;
pub const A11yCallbacks = actions.A11yCallbacks;
pub const Wake = actions.Wake;
pub const DispatchContext = actions.DispatchContext;
pub const Registration = actions.Registration;
pub const ListenerList = actions.List;
/// Release callbacks still owned by an element, including after a failed or
/// skipped paintListeners call, then free its registration storage.
pub const deinitListeners = actions.destroyList;
const log = std.log.scoped(.a11y);

const Undo = union(enum) {
    restore_focus: struct { id: NodeId, previous: ?FocusId },
    pop_listener: struct { id: NodeId, created_bucket: bool },
};

pub const A11yCheckpoint = struct {
    nodes: tree.Checkpoint,
    undo_len: usize,
    depth: usize,
    generation: u64,
};

pub const Options = struct {
    force_disabled: bool = false,
    window_title: ?[]const u8 = null,
};

pub const A11y = struct {
    allocator: Allocator,
    io: std.Io,
    adapter: ?*actions.CallbackState,
    active_this_frame: bool = false,
    nodes: A11yNodeBuilder,
    focus_ids: std.AutoHashMapUnmanaged(NodeId, FocusId) = .empty,
    node_bounds: std.AutoHashMapUnmanaged(NodeId, Bounds) = .empty,
    action_listeners: std.AutoHashMapUnmanaged(NodeId, ListenerList) = .empty,
    window_title: ?[]const u8,
    last_focus_without_node: ?FocusId = null,
    transaction_depth: usize = 0,
    undo_log: std.ArrayList(Undo) = .empty,
    generation: u64 = 0,
    capture: debug.A11yDebug = .{},
    view_type_names: std.AutoHashMapUnmanaged(EntityId, []const u8) = .empty,

    pub fn init(allocator: Allocator, io: std.Io, options: Options) !A11y {
        const title = if (options.window_title) |s| try copyTitle(allocator, s) else null;
        errdefer if (title) |s| allocator.free(s);
        return .{
            .allocator = allocator,
            .io = io,
            .adapter = if (options.force_disabled) null else try actions.CallbackState.init(allocator, io, title),
            .nodes = .init(allocator),
            .window_title = title,
        };
    }

    pub fn deinit(self: *A11y) void {
        if (self.adapter) |state| {
            self.adapter = null;
            state.close();
        }
        self.clearListeners();
        self.action_listeners.deinit(self.allocator);
        self.focus_ids.deinit(self.allocator);
        self.node_bounds.deinit(self.allocator);
        self.undo_log.deinit(self.allocator);
        self.nodes.deinit();
        self.capture.deinit();
        self.view_type_names.deinit(self.allocator);
        if (self.window_title) |s| self.allocator.free(s);
        self.* = undefined;
    }

    fn copyTitle(allocator: Allocator, s: []const u8) ![]const u8 {
        if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
        return try allocator.dupe(u8, s);
    }

    pub fn setWindowTitle(self: *A11y, title: []const u8) !void {
        const copy = try copyTitle(self.allocator, title);
        if (self.window_title) |s| self.allocator.free(s);
        self.window_title = copy;
    }

    /// View type names have static lifetime, as with @typeName.
    pub fn recordViewType(self: *A11y, id: EntityId, name: []const u8) !void {
        if (tree.debug_enabled) try self.view_type_names.put(self.allocator, id, name);
    }

    pub fn nodeCreator(self: *const A11y, view: EntityId, element_id: ?[]const u8, source_location: ?[]const u8) NodeCreator {
        if (!tree.debug_enabled) return .{};
        return .{ .view = self.view_type_names.get(view), .element_id = element_id, .source_location = source_location };
    }

    /// Null when the application forcibly disabled accessibility.
    pub fn callbacks(self: *const A11y, wake: ?Wake) ?A11yCallbacks {
        return (self.adapter orelse return null).retain(wake);
    }

    pub fn isEnabled(self: *const A11y) bool {
        return self.adapter != null;
    }

    pub fn isActive(self: *const A11y) bool {
        return self.active_this_frame;
    }

    /// An otherwise reusable view must be prepainted afresh during active frames.
    pub fn canReplayView(self: *const A11y) bool {
        return !self.isActive();
    }

    /// Sample only at frame boundaries. An adapter can change state mid-paint.
    pub fn syncActiveFlag(self: *A11y) void {
        self.active_this_frame = if (self.adapter) |state| state.active.load(.seq_cst) else false;
    }

    /// Window-level entry. Inactive frames preserve the previous debug snapshot.
    pub fn startFrame(self: *A11y, viewport: Size, scale: f32) !void {
        self.syncActiveFlag();
        if (self.isActive()) try self.beginFrame(.viewport(viewport, scale));
    }

    /// Low-level entry for callers managing activation themselves. On allocation
    /// failure the preceding frame's registrations and builder remain intact.
    pub fn beginFrame(self: *A11y, root_bounds: Rect) !void {
        if (self.transaction_depth != 0) return error.TransactionInProgress;
        try self.nodes.beginFrame(self.window_title, root_bounds);
        self.generation +%= 1;
        self.focus_ids.clearRetainingCapacity();
        self.node_bounds.clearRetainingCapacity();
        self.clearListeners();
    }

    /// Only deliver when active at both boundaries. Always finalize a frame
    /// that was started, including when deactivated halfway through.
    pub fn finishFrame(self: *A11y, frame: FrameDebugInfo) !?TreeUpdate {
        const started = self.isActive();
        self.syncActiveFlag();
        if (!started) return null;
        var update = self.endFrame(frame) catch |err| {
            self.active_this_frame = started;
            return err;
        };
        if (self.isActive()) return update;
        update.deinit();
        return null;
    }

    pub fn endFrame(self: *A11y, frame: FrameDebugInfo) !TreeUpdate {
        if (self.transaction_depth != 0) return error.TransactionInProgress;
        if (self.nodes.currentId() == null) return error.NoFrame;
        const title = if (self.window_title) |s| try self.nodes.frameAllocator().dupe(u8, s) else null;
        const update = try self.nodes.finalize();
        self.capture.capture(update, self.nodes.focus, self.nodes.active_descendant, title, frame, .now(self.io, .real));
        return update;
    }

    /// Borrowed through the next capture or deinit. Clone to retain.
    pub fn lastA11yTreeUpdate(self: *const A11y) ?*const TreeUpdate {
        return if (self.capture.last_tree_update) |*update| update else null;
    }

    pub fn debugTreeJson(self: *const A11y, allocator: Allocator) !?[]u8 {
        return self.capture.toJson(allocator);
    }

    pub fn pushNode(self: *A11y, id: NodeId, node: Node, bounds: Bounds) !bool {
        return self.pushWithInfo(id, &node, bounds, null);
    }

    fn pushWithInfo(self: *A11y, id: NodeId, node: *const Node, bounds: Bounds, info: ?NodeDebugInfo) !bool {
        try self.node_bounds.ensureUnusedCapacity(self.allocator, 1);
        if (!try self.nodes.insert(id, node, false, info)) return false;
        self.node_bounds.putAssumeCapacityNoClobber(id, bounds);
        return true;
    }

    /// Bracket the element's real prepaint. The absence of a node is transparent
    /// to descendants. The element may override the default device rectangle.
    pub fn beginElement(self: *A11y, id: ?NodeId, node: ?Node, bounds: Bounds, scale: f32, creator: NodeCreator) !?A11ySubtreeBuilder {
        if (!self.isActive()) return null;
        const target = id orelse return null;
        var value = node orelse return null;
        if (value.bounds == null) value.bounds = a11yDeviceRect(bounds, scale);
        if (!try self.pushWithInfo(target, &value, bounds, .{ .creator = creator })) return null;
        return .init(target, &self.nodes);
    }

    pub fn endElement(self: *A11y, builder: ?A11ySubtreeBuilder) !void {
        const scope = builder orelse return;
        if (scope.nodes != &self.nodes or self.nodes.currentId() != scope.parent_id) return error.WrongParent;
        try self.nodes.pop();
    }

    /// Drawable integration. Context.prepaint(element, state) always runs.
    /// Optional element hooks are a11yRole, writeA11yInfo(*Node) !void and
    /// a11ySyntheticChildren(state, *A11ySubtreeBuilder) !void. The caller
    /// owns the prepaint state, including cleanup if any hook fails.
    pub fn prepaintElement(
        self: *A11y,
        element: anytype,
        id: ?NodeId,
        bounds: Bounds,
        scale: f32,
        creator: NodeCreator,
        state: anytype,
        context: anytype,
    ) !void {
        if (!self.isActive()) return context.prepaint(element, state);
        const checkpoint = self.beginTransaction();
        defer self.endTransaction();
        errdefer self.rollback(checkpoint);
        const E = @typeInfo(@TypeOf(element)).pointer.child;
        var scope: ?A11ySubtreeBuilder = null;
        if (id != null and @hasDecl(E, "a11yRole")) {
            if (element.a11yRole()) |role| {
                var node: Node = .{ .role = role, .bounds = a11yDeviceRect(bounds, scale) };
                if (@hasDecl(E, "writeA11yInfo")) try element.writeA11yInfo(&node);
                if (try self.pushWithInfo(id.?, &node, bounds, .{ .creator = creator }))
                    scope = .init(id.?, &self.nodes);
            }
        }
        try context.prepaint(element, state);
        if (scope) |*builder| {
            if (@hasDecl(E, "a11ySyntheticChildren")) try element.a11ySyntheticChildren(state, builder);
        }
        try self.endElement(scope);
    }

    pub fn setFocusable(self: *A11y, id: NodeId, focus_id: FocusId) !void {
        if (self.transaction_depth > 0) try self.undo_log.ensureUnusedCapacity(self.allocator, 1);
        const old = try self.focus_ids.fetchPut(self.allocator, id, focus_id);
        if (self.transaction_depth > 0) self.undo_log.appendAssumeCapacity(.{
            .restore_focus = .{ .id = id, .previous = if (old) |entry| entry.value else null },
        });
    }

    /// Returns true only on a new diagnostic, suppressing repeats across frames.
    pub fn noteFocusWithoutNode(self: *A11y, focus_id: FocusId, reason: []const u8) bool {
        if (self.last_focus_without_node == focus_id) return false;
        self.last_focus_without_node = focus_id;
        log.info("focused element {d} has no accessibility node ({s}). Assistive technology will announce the window. Give the element both an ID and a role.", .{ @backingInt(focus_id), reason });
        return true;
    }

    pub fn setFocus(self: *A11y, id: NodeId) !void {
        const focus_id = self.focus_ids.get(id);
        if (focus_id == null) {
            if (tree.debug_enabled) return error.NotFocusable;
            log.warn("node {d} was never registered as focusable", .{id});
        }
        if (self.nodes.hasNode(id)) {
            try self.nodes.setFocus(id);
            self.last_focus_without_node = null;
        } else if (focus_id) |target| {
            _ = self.noteFocusWithoutNode(target, "it has an id but no role");
        }
    }

    pub fn setActiveDescendant(self: *A11y, id: NodeId) !void {
        if (self.nodes.nodeIsFocused(id)) {
            if (tree.debug_enabled) return error.FocusedNodeIsActiveDescendant;
            log.warn("focused node {d} cannot be its own active descendant", .{id});
            return;
        }
        if (self.nodes.hasNode(id) and self.nodes.focusIsAncestorOfCurrent())
            try self.nodes.setActiveDescendant(id);
    }

    /// Called inside prepaint, after the element's own push and before children.
    pub fn trackFocus(self: *A11y, id: ?NodeId, tracked: ?FocusId, focused: ?FocusId, active_descendant: bool) !void {
        if (!self.isActive()) return;
        if (tracked) |handle| {
            if (id) |target| {
                try self.setFocusable(target, handle);
                if (focused == handle) try self.setFocus(target);
            } else if (focused == handle) {
                _ = self.noteFocusWithoutNode(handle, "it has no element id");
            }
        }
        if (active_descendant) {
            if (id) |target| try self.setActiveDescendant(target);
        }
    }

    pub fn beginTransaction(self: *A11y) A11yCheckpoint {
        self.transaction_depth += 1;
        return .{
            .nodes = self.nodes.checkpoint(),
            .undo_len = self.undo_log.items.len,
            .depth = self.transaction_depth,
            .generation = self.generation,
        };
    }

    /// Undo through the checkpoint, including committed inner transactions.
    /// Always call endTransaction afterwards. Rollback never allocates.
    pub fn rollback(self: *A11y, checkpoint: A11yCheckpoint) void {
        std.debug.assert(checkpoint.generation == self.generation and checkpoint.depth == self.transaction_depth);
        self.nodes.rollback(checkpoint.nodes, &self.node_bounds);
        while (self.undo_log.items.len > checkpoint.undo_len) {
            switch (self.undo_log.pop().?) {
                .restore_focus => |entry| {
                    if (entry.previous) |previous| {
                        self.focus_ids.getPtr(entry.id).?.* = previous;
                    } else _ = self.focus_ids.remove(entry.id);
                },
                .pop_listener => |undo| {
                    const list = self.action_listeners.getPtr(undo.id).?;
                    var registration = list.pop().?;
                    // An empty bucket can belong to a suspended dispatch.
                    if (undo.created_bucket) {
                        std.debug.assert(list.items.len == 0);
                        list.deinit(self.allocator);
                        _ = self.action_listeners.remove(undo.id);
                    }
                    registration.listener.deinit();
                },
            }
        }
    }

    pub fn endTransaction(self: *A11y) void {
        std.debug.assert(self.transaction_depth > 0);
        self.transaction_depth -= 1;
        if (self.transaction_depth == 0) self.undo_log.clearRetainingCapacity();
    }

    fn clearListeners(self: *A11y) void {
        var it = self.action_listeners.valueIterator();
        while (it.next()) |list| actions.destroyList(list, self.allocator);
        self.action_listeners.clearRetainingCapacity();
    }

    pub fn addActionListener(self: *A11y, id: NodeId, action: Action, listener: A11yActionListener) !void {
        try self.addListeners(id, &.{.{ .action = action, .listener = listener }});
    }

    /// Transfer a whole paint batch atomically. Failure leaves ownership with
    /// the caller and preserves any earlier registrations for this node.
    fn addListeners(self: *A11y, id: NodeId, registrations: []const Registration) !void {
        if (registrations.len == 0) return;
        if (self.transaction_depth > 0) try self.undo_log.ensureUnusedCapacity(self.allocator, registrations.len);
        const entry = try self.action_listeners.getOrPut(self.allocator, id);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        errdefer if (!entry.found_existing) {
            _ = self.action_listeners.remove(id);
        };
        try entry.value_ptr.appendSlice(self.allocator, registrations);
        if (self.transaction_depth > 0) {
            for (registrations, 0..) |_, i| self.undo_log.appendAssumeCapacity(.{
                .pop_listener = .{ .id = id, .created_bucket = i == 0 and !entry.found_existing },
            });
        }
    }

    pub fn paintListeners(self: *A11y, id: ?NodeId, listeners: *ListenerList) !void {
        if (!self.isActive()) return;
        try self.addListeners(id orelse return, listeners.items);
        listeners.clearRetainingCapacity();
    }

    /// All matching listeners run in registration order. Temporarily detach
    /// the list so callbacks can dispatch recursively and mutate the window.
    /// A new frame invalidates the detached listeners as well.
    pub fn handleA11yAction(self: *A11y, request: ActionRequest, cx: DispatchContext) bool {
        const id = request.target_node;
        if (self.action_listeners.getPtr(id)) |slot| {
            const generation = self.generation;
            const undo_start = self.undo_log.items.len;
            var listeners = slot.*;
            slot.* = .empty;
            var matched = false;
            for (listeners.items) |*reg| {
                if (reg.action != request.action) continue;
                reg.listener.call(reg.listener.context, if (request.data) |*data| data else null, cx.window, cx.app);
                matched = true;
            }
            if (self.generation == generation) {
                const current = self.action_listeners.getPtr(id).?;
                var replaced = current.*;
                current.* = listeners;
                // Registrations made for this detached target are replaced
                // by the original list. Remove their pending undo entries too.
                if (self.transaction_depth > 0 and replaced.items.len != 0) {
                    var write = undo_start;
                    for (self.undo_log.items[undo_start..]) |undo| {
                        if (undo == .pop_listener and undo.pop_listener.id == id) continue;
                        self.undo_log.items[write] = undo;
                        write += 1;
                    }
                    self.undo_log.shrinkRetainingCapacity(write);
                }
                actions.destroyList(&replaced, self.allocator);
            } else actions.destroyList(&listeners, self.allocator);
            if (matched) return true;
        }
        return actions.dispatchDefault(request.action, self.node_bounds.get(id), self.focus_ids.get(id), cx);
    }

    /// Drain the events queued before this call. Events produced by a listener
    /// are left for the next wake, with no adapter lock held during dispatch.
    pub fn drainCallbacks(self: *A11y, cx: DispatchContext) usize {
        const state = self.adapter orelse return 0;
        var pending = state.take();
        defer pending.deinit(self.allocator);
        for (pending.items) |*event| {
            defer event.deinit(self.allocator);
            switch (event.*) {
                .activation, .deactivation => if (cx.refresh) |refresh| refresh(cx.window, cx.app),
                .action => |request| _ = self.handleA11yAction(request, cx),
            }
        }
        return pending.items.len;
    }
};

/// Combines the independent GPUI interactivity flags into advertised actions.
pub fn writeInteractiveInfo(node: *Node, aria: ?AriaProperties, clickable: bool, focusable: bool, tracked: bool, listeners: []const Registration) void {
    if (aria) |properties| properties.writeTo(node);
    if (clickable) node.addAction(.click);
    if (focusable or tracked) node.addAction(.focus);
    for (listeners) |reg| node.addAction(reg.action);
}

test "a11y stable element hashes and scoped synthetic IDs" {
    const parent: ElementId = .{ .name = "navigation" };
    const path = [_]ElementId{ parent, .{ .named_integer = .{ .name = "a long label for hashing", .integer = 3 } } };
    const hash = PathHash.fromPath(&path);
    try std.testing.expectEqual(hash, PathHash.empty.extend(parent).extend(path[1]));
    try std.testing.expectEqual(hash, hash.mixDepth(0));
    try std.testing.expect(hash.value != hash.mixDepth(1).value);
    try std.testing.expectEqual(PathHash.empty, PathHash.fromPath(&.{}));
    try std.testing.expect(PathHash.empty.extend(.{ .integer = 9 }).value != hash.value);
    const child = syntheticNodeId(hash.value, "line");
    try std.testing.expect(child != syntheticNodeId(2, "line"));
    try std.testing.expect(child != syntheticNodeId(hash.value, "line1"));
    try std.testing.expectEqual(syntheticNodeId(2, .{ "run", 42 }), syntheticNodeId(2, .{ "run", @as(u64, 42) }));
    try std.testing.expectEqual(PathHash.empty.extend(.{ .path = "/foo/./bar" }), PathHash.empty.extend(.{ .path = "/foo//bar/" }));
    try std.testing.expect(ElementId.textSource(@src()).integer != ElementId.textLocation("x", 1, 2).integer);
}

test "a11y tree copies borrowed strings and completes children before root" {
    const gpa = std.testing.allocator;
    var builder = A11yNodeBuilder.init(gpa);
    defer builder.deinit();
    try builder.beginFrame("Window", .{});
    var label = "hello".*;
    var node = Node.text(&label);
    node.bounds = a11yDeviceRect(.{}, 2);
    node.addAction(.click);
    (AriaProperties{ .position_in_set = 2, .disabled = true }).writeTo(&node);
    try std.testing.expect(try builder.push(9, node));
    label[0] = 'j';
    try builder.pop();
    var frame = try builder.finalize();
    defer frame.deinit();
    try std.testing.expectEqualStrings("hello", frame.get(9).?.value.?);
    try std.testing.expectEqual(@as(usize, 1), frame.get(9).?.position_in_set.?);
    try std.testing.expectEqual(9, frame.nodes[0].id);
    try std.testing.expectEqualSlices(NodeId, &.{9}, frame.get(0).?.children);
    var changes = try frame.diff(gpa, frame);
    defer changes.deinit();
    try std.testing.expect(changes.isEmpty());
}

test {
    _ = @import("a11y/tests.zig");
}
