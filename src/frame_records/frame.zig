//! Persistent Frame and prepaint transactions. Zig rewrite under Apache-2.0
//! of crates/gpui/src/window.rs (zed-industries/gpui 8033604e6b36).
const std = @import("std");
const element = @import("../element.zig");
const focus_module = @import("../focus.zig");
const dispatch = @import("../key_dispatch.zig");
const entity = @import("../entity.zig");
const scene_module = @import("../scene.zig");
const atlas = @import("../atlas.zig");
const native = @import("../native_view.zig");
const g = @import("../geometry.zig");
const style = @import("../style.zig");
const deferred = @import("deferred.zig");
const metadata = @import("metadata.zig");
const t = @import("types.zig");
const LayoutRange = @import("replay.zig").LayoutRange;
const Index = @import("../line_layout.zig").LineLayoutIndex;
const Id = element.FrameRecordId;
const Node = dispatch.DispatchNodeId;
const FocusId = focus_module.FocusId;
const Allocator = std.mem.Allocator;
const Rect = g.Bounds(g.Pixels);

pub fn Frame(comptime P: type) type {
    return struct {
        const Self = @This();
        const Records = @import("records.zig").FrameRecords(P);
        pub const Pointer = if (@hasDecl(P, "PointerRecord")) P.PointerRecord else void;
        const Mark = if (Pointer != void) Pointer.Mark else void;
        pub const Element = P.Element;
        pub const Draw = deferred.DeferredDraw(P);
        pub const deferDraw = deferred.Methods(Self).deferDraw;
        pub const prepaintDeferredDraws = deferred.Methods(Self).prepaintDeferredDraws;
        pub const paintDeferredDraws = deferred.Methods(Self).paintDeferredDraws;
        pub const Checkpoint = struct {
            records: t.FrameRecordsCheckpoint,
            states: element.ElementStates.Checkpoint,
            updates: usize,
            mounts: usize,
            draws: usize,
            focus: ?FocusId,
            layout_index: Index,
        };

        allocator: Allocator,
        element_states: *element.ElementStates,
        records: Records,
        dispatch_tree: dispatch.DispatchTree,
        scene: scene_module.Scene,
        tab_stops: focus_module.TabStopMap,
        focus: ?FocusId = null,
        window_active: bool = false,
        dirty_views: entity.EntitySet = .empty,
        copies: std.HashMapUnmanaged(element.GlobalElementId, usize, element.GlobalElementId.Context, 80) = .empty,
        mounts: std.ArrayList(element.GlobalElementId) = .empty,
        freed: t.FreedRecords = .{},
        previous: ?Id = null,
        initial_states: element.ElementStates.Checkpoint = undefined,
        deferred_draws: t.Slots(t.DeferredDrawId, Draw) = .{},
        active_deferred_draws: std.ArrayList(t.DeferredDrawId) = .empty,
        painted_images: std.ArrayList(atlas.ImageTileKey) = .empty,
        window_control_hitboxes: std.ArrayList(t.WindowControlHitbox) = .empty,
        debug_bounds: t.DebugBoundsMap = .{},
        inspector: metadata.Inspector = .{},
        pointer: ?*Pointer = null,
        marks: std.ArrayList(Mark) = .empty,
        pointer_checkpoints: std.ArrayList(Pointer) = .empty,

        pub fn init(a: Allocator, tree: dispatch.DispatchTree, states: *element.ElementStates) !Self {
            return .{
                .allocator = a,
                .records = try Records.init(a),
                .dispatch_tree = tree,
                .element_states = states,
                .scene = .init(a),
                .tab_stops = .init(a),
            };
        }
        pub fn deinit(self: *Self) void {
            const a = self.allocator;
            self.scene.deinit();
            self.tab_stops.deinit();
            self.dispatch_tree.deinit();
            self.records.deinit();
            self.freed.deinit(a);
            self.rewindMounts(0);
            self.copies.deinit(a);
            self.mounts.deinit(a);
            self.dirty_views.deinit(a);
            self.deferred_draws.deinit(a);
            self.active_deferred_draws.deinit(a);
            self.painted_images.deinit(a);
            self.window_control_hitboxes.deinit(a);
            self.debug_bounds.deinit(a);
            self.inspector.deinit(a);
            self.marks.deinit(a);
            if (Pointer != void) {
                for (self.pointer_checkpoints.items) |*snapshot| snapshot.deinit(a);
                self.pointer_checkpoints.deinit(a);
            }
            self.* = undefined;
        }

        // Count by the entire parent path, including the enclosing copy.
        // Keep the first occurrence on its original path. A failed prepaint
        // must return the same ordinals when the transaction is retried.
        pub fn mountView(self: *Self, path: element.GlobalElementId) !usize {
            try self.mounts.ensureUnusedCapacity(self.allocator, 1);
            const entry = try self.copies.getOrPut(self.allocator, path);
            if (!entry.found_existing) entry.value_ptr.* = 0;
            const ordinal = entry.value_ptr.*;
            entry.value_ptr.* += 1;
            self.mounts.appendAssumeCapacity(path.clone());
            return ordinal;
        }

        fn rewindMounts(self: *Self, count: usize) void {
            while (self.mounts.items.len > count) {
                var path = self.mounts.pop().?;
                const n = self.copies.getPtr(path).?;
                n.* -= 1;
                if (n.* == 0) _ = self.copies.remove(path);
                path.deinit();
            }
        }

        pub fn beginFrame(self: *Self) !void {
            self.rewindMounts(0);
            if (self.previous != null) return error.FrameInProgress;
            try self.records.records.reserve(self.allocator);
            try self.element_states.beginFrame();
            self.initial_states = self.element_states.checkpoint();
            self.previous = try self.records.beginFrame();
            self.active_deferred_draws.clearRetainingCapacity();
            self.freed.clear();
            self.inspector.clear();
            self.focus = null;
            self.dispatch_tree.deactivate();
        }

        /// After a non-retryable drawing error, unwind host callbacks first,
        /// then restart from root prepaint without another beginFrame. This
        /// allocation-free path keeps previously committed element state and
        /// invalidates all output caches. Reset the host layout/text passes too.
        pub fn restartFrame(self: *Self) !void {
            if (self.previous == null) return error.NoFrame;
            try self.element_states.rollback(self.initial_states);
            self.dispatch_tree.deactivate();
            for (0..self.dispatch_tree.nodes.items.len) |i|
                self.dispatch_tree.freeNodes(&.{@fromBackingInt(i)});
            self.debug_bounds.clear(self.allocator);
            self.inspector.clear();
            self.scene.clear();
            self.tab_stops.clear();
            self.rewindMounts(0);
            self.records.restartFrame();
            self.deferred_draws.discardExcept(self.allocator, null);
            self.active_deferred_draws.clearRetainingCapacity();
            self.window_control_hitboxes.clearRetainingCapacity();
            self.painted_images.clearRetainingCapacity();
            self.freed.clear();
            self.focus = null;
            self.previous = .root;
            if (Pointer != void) {
                if (self.pointer) |p| p.clear();
                self.marks.clearRetainingCapacity();
                while (self.pointer_checkpoints.pop()) |snapshot| {
                    var old = snapshot;
                    old.deinit(self.allocator);
                }
            }
        }

        pub fn preparePaint(self: *Self) !void {
            try self.records.prepareNativeViewHitboxes();
            self.scene.clear();
        }

        fn dropDraws(self: *Self, ids: []const t.DeferredDrawId) void {
            for (ids) |id| {
                var draw = self.deferred_draws.remove(id) orelse continue;
                draw.deinit(self.allocator);
            }
        }

        /// Return true if scene deduplication changed native pointer blocking.
        /// A failed finish can be retried without starting another frame.
        pub fn finishFrame(self: *Self, active: bool) !bool {
            const previous = self.previous orelse return error.NoFrame;
            if (self.element_states.borrows != 0) return error.StateInUse;
            try self.records.replayTabStops(&self.tab_stops);
            try self.scene.finish();
            try self.records.collectPaintedImages(&self.painted_images);
            try self.records.collectWindowControlHitboxes(&self.window_control_hitboxes);
            try self.records.collectDebugBounds(&self.debug_bounds);
            try self.records.finishWithDispatch(previous, &self.freed, &self.dispatch_tree);
            self.dispatch_tree.clearPaintState(self.freed.cleared_paint_dispatch_nodes.items);
            self.dispatch_tree.freeNodes(self.freed.dispatch_nodes.items);
            self.dropDraws(self.freed.deferred_draws.items);
            try self.element_states.endFrame();
            self.dirty_views.clearRetainingCapacity();
            self.previous = null;
            self.window_active = active;
            const kept = self.scene.native_views.items;
            const changed = self.records.reconcileNativeViewHitboxes(kept);
            // Bound windows replay exact ranges of PointerRecord. Use the
            // survivors of the flattened scene, including cached placements,
            // so pixel snapping and clipping cannot leave a phantom blocker.
            if (Pointer != void and @hasDecl(Pointer, "reconcileNativeViewPaints")) {
                if (self.pointer) |p| return p.reconcileNativeViewPaints(kept) or changed;
            }
            return changed;
        }

        pub fn pushDispatchNode(self: *Self) !Node {
            const list = &self.records.current().dispatch_nodes;
            try list.ensureUnusedCapacity(self.allocator, 1);
            const node = try self.dispatch_tree.pushNode();
            list.appendAssumeCapacity(node);
            return node;
        }
        pub fn popDispatchNode(self: *Self) void {
            self.dispatch_tree.popNode();
        }
        pub fn setActiveDispatchNode(self: *Self, id: Node) !void {
            try self.dispatch_tree.setActiveNode(id);
        }
        /// Mark every mount of a view and the ancestors that could cache it.
        pub fn markViewDirty(self: *Self, view: entity.EntityId) !void {
            var path = self.dispatch_tree.viewPathReversed(view);
            while (path.next()) |id| try self.dirty_views.put(self.allocator, id, {});
        }
        pub fn wasViewRendered(self: *const Self, view: entity.EntityId) bool {
            var path = self.dispatch_tree.viewPathReversed(view);
            return path.next() != null;
        }
        pub fn setFocusHandle(self: *Self, handle: focus_module.FocusHandle, focused: ?FocusId) !void {
            try self.dispatch_tree.setFocusId(handle.id);
            if (focused == handle.id) self.focus = handle.id;
        }
        pub fn animationFrameInterval(self: *const Self) ?std.Io.Duration {
            return self.scene.animationFrameInterval();
        }
        pub fn focusPath(self: *const Self) ![]FocusId {
            if (self.focus) |id| return self.dispatch_tree.focusPath(self.allocator, id);
            return &.{};
        }
        pub fn oracleSnapshot(self: *const Self) !metadata.FrameOracleSnapshot {
            return metadata.FrameOracleSnapshot.capture(self);
        }
        /// An unconditional cursor overrides even a later hovered request.
        pub fn cursorStyle(self: *const Self, hits: native.HitTest, captured: ?scene_module.HitboxId) ?style.CursorStyle {
            const Search = struct {
                hits: native.HitTest,
                captured: ?scene_module.HitboxId,
                result: ?style.CursorStyle = null,
                fn check(c: *@This(), request: *const t.CursorStyleRequest) bool {
                    if (request.hitbox_id) |hit| {
                        if (c.result == null and c.hits.isHoveredIgnoringLastInput(hit, c.captured)) c.result = request.style;
                        return true;
                    }
                    c.result = request.style;
                    return false;
                }
            };
            var search: Search = .{ .hits = hits, .captured = captured };
            self.records.cursorStylesRev(&search, Search.check);
            return search.result;
        }
        /// The result borrows scratch until its next mutation.
        pub fn hitTest(self: *const Self, position: g.Point(g.Pixels), scratch: *std.ArrayList(scene_module.HitboxId)) !native.HitTest {
            const Test = struct {
                a: Allocator,
                point: g.Point(g.Pixels),
                ids: *std.ArrayList(scene_module.HitboxId),
                cut: ?usize = null,
                failed: bool = false,
                fn visit(c: *@This(), box: *const Records.Hitbox) bool {
                    if (!box.contains(c.point)) return true;
                    c.ids.append(c.a, box.id) catch {
                        c.failed = true;
                        return false;
                    };
                    if (c.cut == null and box.behavior == .block_mouse_except_scroll) c.cut = c.ids.items.len;
                    return box.behavior != .block_mouse;
                }
            };
            scratch.clearRetainingCapacity();
            var test_hit: Test = .{ .a = self.allocator, .point = position, .ids = scratch };
            if (Pointer != void and @hasField(Pointer, "hitboxes") and self.pointer != null and self.pointer.?.hitboxes.items.len != 0) {
                const boxes = self.pointer.?.hitboxes.items;
                var i = boxes.len;
                while (i > 0) {
                    i -= 1;
                    if (!test_hit.visit(&boxes[i])) break;
                }
            } else self.records.hitboxesRev(&test_hit, Test.visit);
            if (test_hit.failed) return error.OutOfMemory;
            return .{ .ids = scratch.items, .hover_hitbox_count = test_hit.cut orelse scratch.items.len };
        }
        pub fn pushLayer(self: *Self) !void {
            if (self.records.isAtRoot()) try self.scene.pushLayer() else try self.records.pushLayer();
        }
        pub fn popLayer(self: *Self) !void {
            if (self.records.isAtRoot()) try self.scene.popLayer() else try self.records.popLayer();
        }
        pub fn insertPrimitive(self: *Self, value: anytype) !void {
            if (self.records.isAtRoot()) try self.scene.insertPrimitive(value) else try self.records.insertPrimitive(value);
        }
        pub fn insertAnimatedSprite(self: *Self, sprite: scene_module.MonochromeSprite, animation: scene_module.SpriteAnimation) !void {
            if (self.records.isAtRoot()) try self.scene.insertAnimatedSprite(sprite, animation) else try self.records.insertAnimatedSprite(sprite, animation);
        }
        pub fn recordDebugBounds(self: *Self, selector: []const u8, bounds: Rect) !void {
            try self.records.pushDebugBounds(selector, bounds);
        }

        /// Bind between draws. The caller owns the pointer buffer and uses
        /// the same allocator throughout its lifetime.
        pub fn bindPointer(self: *Self, pointer: *Pointer) void {
            std.debug.assert(self.previous == null);
            self.pointer = pointer;
        }
        fn prepareEnter(self: *Self) !void {
            if (Pointer != void and self.pointer != null) try self.marks.ensureUnusedCapacity(self.allocator, 1);
        }
        fn enter(self: *Self, id: Id) void {
            if (Pointer != void) {
                if (self.pointer) |p| self.marks.appendAssumeCapacity(p.mark());
            }
            _ = self.element_states.setRecord(id);
        }
        pub fn beginPrepaint(self: *Self) !Id {
            try self.prepareEnter();
            const id = try self.records.beginPrepaint();
            self.enter(id);
            return id;
        }
        pub fn beginStandalonePrepaint(self: *Self) !Id {
            try self.prepareEnter();
            const id = try self.records.beginStandalonePrepaint();
            self.enter(id);
            return id;
        }
        pub fn beginPaint(self: *Self, id: Id) !void {
            try self.prepareEnter();
            try self.records.beginPaint(id);
            self.enter(id);
        }
        pub fn leaveRecord(self: *Self) void {
            if (Pointer != void and self.pointer != null) _ = self.marks.pop();
            self.records.endRecord();
            _ = self.element_states.setRecord(if (self.records.isAtRoot()) .root else self.records.currentId());
        }
        fn capture(self: *Self, comptime prepaint: bool) !void {
            defer self.leaveRecord();
            if (Pointer != void) {
                const p = self.pointer orelse return;
                const a = self.allocator;
                if (std.meta.eql(p.mark(), self.marks.getLast())) return;
                var saved = try p.recordSince(a, self.marks.getLast());
                errdefer saved.deinit(a);
                const lane = if (prepaint) &self.records.pointer_prepaint else &self.records.pointer_paint;
                try lane.append(a, self.records.currentId(), 0, saved);
            }
        }
        pub fn replayPointer(self: *Self, id: Id, comptime prepaint: bool) !void {
            if (Pointer != void) {
                const p = self.pointer orelse return;
                const lane = if (prepaint) &self.records.pointer_prepaint else &self.records.pointer_paint;
                for (lane.entries(id)) |*entry| {
                    if (prepaint) try p.replayPrepaint(self.allocator, &entry.value, .{}) else try p.replayPaint(self.allocator, &entry.value, .{});
                }
            }
        }
        pub fn endPrepaint(self: *Self) !void {
            try self.capture(true);
        }
        pub fn endPaint(self: *Self) !void {
            const id = self.records.currentId();
            try self.capture(false);
            if (self.records.isAtRoot()) try self.records.flattenRecord(id, &self.scene);
        }
        fn reuse(self: *Self, id: Id, parent: ?Node, focused: ?FocusId, standalone: bool) !void {
            if (self.records.get(id) == null) return error.StaleRecord;
            const checkpoint_states = self.element_states.checkpoint();
            errdefer self.element_states.rollback(checkpoint_states) catch unreachable;
            const updates = self.dispatch_tree.pendingUpdatesLen();
            errdefer self.dispatch_tree.truncatePendingUpdates(updates);
            const count = self.active_deferred_draws.items.len;
            errdefer self.active_deferred_draws.items.len = count;
            try self.records.retainStates(id, self.element_states);
            var next_focus = self.focus;
            if (self.records.firstDispatchNode(id)) |node| {
                try self.dispatch_tree.setParent(node, parent);
                if (next_focus == null) {
                    if (focused) |key| if (self.dispatch_tree.focusIsWithin(key, node)) {
                        next_focus = key;
                    };
                }
            }
            try self.records.deferredDrawsIn(id, &self.active_deferred_draws);
            if (!standalone) try self.records.current().prepaint_children.ensureUnusedCapacity(self.allocator, 1);
            if (self.records.tx_depth != 0) try self.records.reused.ensureUnusedCapacity(self.allocator, 1);
            if (!standalone) try self.replayPointer(id, true);
            if (standalone) try self.records.markUsed(id) else try self.records.reusePrepaint(id);
            self.focus = next_focus;
        }
        pub fn reusePrepaintRecord(self: *Self, id: Id, focused: ?FocusId) !void {
            try self.reuse(id, self.dispatch_tree.activeNodeId(), focused, false);
        }
        pub fn reuseStandalone(self: *Self, id: Id, parent: Node, focused: ?FocusId) !void {
            try self.reuse(id, parent, focused, true);
        }
        pub fn reusePaintRecord(self: *Self, id: Id, prepaint: *LayoutRange, paint: *LayoutRange, layouts: anytype) !void {
            try self.records.reusePaint(id);
            if (self.records.isAtRoot()) try self.records.flattenRecord(id, &self.scene);
            try self.replayPointer(id, false);
            try prepaint.reuse(self.records.generation(), layouts);
            try paint.reuse(self.records.generation(), layouts);
        }

        pub fn checkpoint(self: *Self, layouts: anytype) !Checkpoint {
            if (Pointer != void) {
                if (self.pointer) |p| {
                    try self.pointer_checkpoints.ensureUnusedCapacity(self.allocator, 1);
                    self.pointer_checkpoints.appendAssumeCapacity(try p.recordSince(self.allocator, .{}));
                }
            }
            return .{
                .mounts = self.mounts.items.len,
                .records = self.records.checkpoint(),
                .states = self.element_states.checkpoint(),
                .focus = self.focus,
                .draws = self.active_deferred_draws.items.len,
                .updates = self.dispatch_tree.pendingUpdatesLen(),
                .layout_index = layouts.layoutIndex(),
            };
        }
        pub fn commitCheckpoint(self: *Self) void {
            if (Pointer != void and self.pointer != null) {
                var old = self.pointer_checkpoints.pop().?;
                old.deinit(self.allocator);
            }
            self.records.commitCheckpoint();
        }
        pub fn rollbackCheckpoint(self: *Self, point: Checkpoint, layouts: anytype) !void {
            var freed = try self.records.prepareRollback(point.records);
            defer freed.deinit(self.allocator);
            const scopes = &self.records.records.getMut(point.records.record).?.layout_scopes;
            try scopes.ensureUnusedCapacity(self.allocator, freed.layout_scopes.items.len);
            try self.element_states.rollback(point.states);
            self.rewindMounts(point.mounts);
            self.records.applyRollback(point.records);
            if (Pointer != void) {
                if (self.pointer) |p| {
                    self.marks.items.len = point.records.depth;
                    p.deinit(self.allocator);
                    p.* = self.pointer_checkpoints.pop().?;
                }
            }
            scopes.appendSliceAssumeCapacity(freed.layout_scopes.items);
            self.dispatch_tree.truncatePendingUpdates(point.updates);
            self.dispatch_tree.freeNodes(freed.dispatch_nodes.items);
            self.dropDraws(freed.deferred_draws.items);
            self.active_deferred_draws.items.len = point.draws;
            self.focus = point.focus;
            layouts.truncateLayouts(point.layout_index);
        }
    };
}
