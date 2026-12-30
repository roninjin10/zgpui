//! Retained subtree storage. Zig rewrite under Apache-2.0 of
//! crates/gpui/src/window/frame_records.rs (zed-industries/gpui 8033604e6b36).
const std = @import("std");
const t = @import("types.zig");
const scene = @import("../scene.zig");
const element = @import("../element.zig");
const focus = @import("../focus.zig");
const native = @import("../native_view.zig");
const dispatch = @import("../key_dispatch.zig");
const drop = @import("../element/common.zig").drop;
const Image = @import("../atlas.zig").ImageTileKey;
const Id = element.FrameRecordId;
const Node = dispatch.DispatchNodeId;
// Each nested paint references the prefix visible on return to its parent.
// One ID can be mounted more than once in a frame, appending more operations
// to the same record. A root paint already sees only that prefix.
const ChildPaint = struct { id: Id, op_count: usize };
const Allocator = std.mem.Allocator;
const PublicOp = scene.PaintOperation(ChildPaint);

// Keep the retained journal dense. An animation's clocks and two poses
// would otherwise determine the stride of every glyph and layer marker.
// Only the uncommon animated paint needs an allocation. The journal owns
// it, replay borrows it, and a clone is a standalone public operation.
const RecordedAnimation = struct {
    allocator: Allocator,
    sprite: scene.MonochromeSprite,
    animation: scene.SpriteAnimation,
};

const Op = union(enum) {
    primitive: scene.Primitive,
    animated_sprite: *RecordedAnimation,
    start_layer,
    flat_layer: scene.FlatLayerHeader,
    end_layer,
    child: ChildPaint,

    pub fn clone(self: *const Op) PublicOp {
        return switch (self.*) {
            .primitive => |*p| .{ .primitive = p.clone() },
            .animated_sprite => |item| .{ .animated_sprite = .{ .sprite = item.sprite, .animation = item.animation } },
            .start_layer => .start_layer,
            .flat_layer => |header| .{ .flat_layer = header },
            .end_layer => .end_layer,
            .child => |link| .{ .child = link },
        };
    }

    pub fn deinit(self: *Op) void {
        switch (self.*) {
            .primitive => |*p| p.deinit(),
            .animated_sprite => |item| item.allocator.destroy(item),
            else => {},
        }
        self.* = undefined;
    }
};

const Checkpoint = t.FrameRecordsCheckpoint;
const Freed = t.FreedRecords;
const Group = @import("../shared_string.zig").SharedString;
const Rect = @import("../geometry.zig").Bounds(@import("../geometry.zig").Pixels);
const pool_limit = 2048;
const Layer = struct { id: Id, layer: scene.OpenLayer };
const Reuse = struct { id: Id, generation: u64, painted: bool };
const Sweep = struct { id: Id, hidden: bool = false };

pub fn FrameRecord(comptime P: type) type {
    return struct {
        pub const Hitbox = if (@hasDecl(P, "Hitbox")) P.Hitbox else native.Hitbox;
        hitboxes: std.ArrayList(Hitbox) = .empty,
        mouse_listeners: std.ArrayList(P.MouseListener) = .empty,
        paint_operations: std.ArrayList(Op) = .empty,
        dispatch_nodes: std.ArrayList(Node) = .empty,
        layout_scopes: std.ArrayList(u64) = .empty,
        prepaint_children: std.ArrayList(t.Child) = .empty,
        paint_children: std.ArrayList(t.Child) = .empty,
        last_used_frame: u64 = 0,
        painted: bool = false,
        has_outer_groups: bool = false,

        fn clearPaint(self: *@This(), a: Allocator) void {
            for (self.mouse_listeners.items) |*listener| drop(a, listener);
            for (self.paint_operations.items) |*op| op.deinit();
            self.mouse_listeners.clearRetainingCapacity();
            self.paint_operations.clearRetainingCapacity();
            self.paint_children.clearRetainingCapacity();
            self.painted = false;
            self.has_outer_groups = false;
        }
        fn clear(self: *@This(), a: Allocator) void {
            self.clearPaint(a);
            self.hitboxes.clearRetainingCapacity();
            self.dispatch_nodes.clearRetainingCapacity();
            self.layout_scopes.clearRetainingCapacity();
            self.prepaint_children.clearRetainingCapacity();
        }
        pub fn deinit(self: *@This(), a: Allocator) void {
            self.clear(a);
            inline for (.{ "hitboxes", "mouse_listeners", "paint_operations", "dispatch_nodes", "layout_scopes", "prepaint_children", "paint_children" }) |field|
                @field(self, field).deinit(a);
        }
    };
}

/// A stable ID names a record until its sweep. Never cache a pointer from get
/// or current across beginPrepaint, beginStandalonePrepaint or beginFrame.
pub fn FrameRecords(comptime P: type) type {
    return struct {
        const Self = @This();
        pub const Record = FrameRecord(P);
        pub const Hitbox = Record.Hitbox;
        pub const Tooltip = t.Shared(P.TooltipRequest);
        pub const Listeners = std.ArrayList(P.MouseListener);
        pub const Handler = t.CheckoutSlot(P.InputHandler);
        const Pointer = if (@hasDecl(P, "PointerRecord")) P.PointerRecord else void;
        const paint_lanes = .{ "input_handlers", "cursor_styles", "tab_stops", "painted_images", "window_control_hitboxes", "outer_groups", "debug_bounds", "pointer_paint" };
        const prepaint_lanes = .{ "tooltip_requests", "deferred_draws", "native_view_hitboxes", "pointer_prepaint" };
        allocator: Allocator,
        records: t.Slots(Id, Record) = .{},
        root_pool: ?Record = null,
        record_pool: std.ArrayList(Record) = .empty,
        root_id: Id,
        active: Id,
        open: std.ArrayList(Id) = .empty,
        layers: std.ArrayList(Layer) = .empty,
        frame_generation: u64 = 0,
        tx_depth: usize = 0,
        allocated: std.ArrayList(Id) = .empty,
        reused: std.ArrayList(Reuse) = .empty,
        stack: std.ArrayList(Sweep) = .empty,
        plan: std.ArrayList(Sweep) = .empty,
        taken: ?struct { id: Id, index: usize } = null,
        tooltip_requests: t.Sparse(Tooltip, 1) = .{},
        deferred_draws: t.Sparse(t.DeferredDrawId, 1) = .{},
        native_view_hitboxes: t.Sparse(t.NativeHitbox, 1) = .{},
        input_handlers: t.Sparse(Handler, 1) = .{},
        cursor_styles: t.Sparse(t.CursorStyleRequest, 1) = .{},
        tab_stops: t.Sparse(focus.TabStopOperation, 2) = .{},
        painted_images: t.Sparse(Image, 2) = .{},
        window_control_hitboxes: t.Sparse(t.WindowControlHitbox, 1) = .{},
        outer_groups: t.Sparse(t.OuterGroupBinding, 1) = .{},
        debug_bounds: t.Sparse(t.DebugBounds, 1) = .{},
        pointer_prepaint: t.Sparse(Pointer, 1) = .{},
        pointer_paint: t.Sparse(Pointer, 1) = .{},

        pub fn init(a: Allocator) !Self {
            var records: t.Slots(Id, Record) = .{};
            try records.reserve(a);
            const id = records.insertReserved(.{});
            return .{ .allocator = a, .records = records, .active = id, .root_id = id };
        }

        pub fn deinit(self: *Self) void {
            const a = self.allocator;
            self.records.deinit(a);
            if (self.root_pool) |*r| r.deinit(a);
            for (self.record_pool.items) |*r| r.deinit(a);
            inline for (.{ "record_pool", "open", "layers", "allocated", "reused", "stack", "plan" } ++ paint_lanes ++ prepaint_lanes) |name|
                @field(self, name).deinit(a);
            self.* = undefined;
        }

        pub fn root(self: *const Self) Id {
            return self.root_id;
        }
        pub fn currentId(self: *const Self) Id {
            return self.active;
        }
        pub fn isAtRoot(self: *const Self) bool {
            return self.active == self.root_id;
        }
        pub fn generation(self: *const Self) u64 {
            return self.frame_generation;
        }
        pub fn depth(self: *const Self) usize {
            return self.open.items.len;
        }
        pub fn current(self: *Self) *Record {
            return self.records.getMut(self.active).?;
        }
        pub fn get(self: *const Self, id: Id) ?*const Record {
            return self.records.get(id);
        }
        pub fn isReusable(self: *const Self, id: Id) bool {
            return (self.get(id) orelse return false).painted;
        }

        fn clearJournal(self: *Self) void {
            self.allocated.clearRetainingCapacity();
            self.reused.clearRetainingCapacity();
        }

        /// Preserve previous records for reuse until finishFrame succeeds.
        pub fn beginFrame(self: *Self) !Id {
            try self.records.reserve(self.allocator);
            const previous = self.root_id;
            self.frame_generation = @max(1, self.frame_generation +% 1);
            var r = self.root_pool orelse Record{};
            self.root_pool = null;
            r.last_used_frame = self.frame_generation;
            self.root_id = self.records.insertReserved(r);
            self.active = self.root_id;
            self.open.clearRetainingCapacity();
            self.layers.clearRetainingCapacity();
            self.tx_depth = 0;
            self.clearJournal();
            return previous;
        }

        /// Recovery for an incomplete draw. Invalidate every child, including
        /// standalone deferred records not yet attached to the root.
        pub fn restartFrame(self: *Self) void {
            self.records.discardExcept(self.allocator, self.root_id);
            self.active = self.root_id;
            self.current().clear(self.allocator);
            inline for (paint_lanes ++ prepaint_lanes) |name| {
                @field(self, name).deinit(self.allocator);
                @field(self, name) = .{};
            }
            self.taken = null;
            self.open.clearRetainingCapacity();
            self.layers.clearRetainingCapacity();
            self.tx_depth = 0;
            self.clearJournal();
            self.frame_generation = @max(1, self.frame_generation +% 1);
            self.current().last_used_frame = self.frame_generation;
        }

        fn enter(self: *Self, id: Id) void {
            self.open.appendAssumeCapacity(self.active);
            self.active = id;
        }

        fn allocate(self: *Self, attach: bool) !Id {
            const a = self.allocator;
            try self.open.ensureUnusedCapacity(a, 1);
            if (self.tx_depth != 0) try self.allocated.ensureUnusedCapacity(a, 1);
            if (attach) try self.current().prepaint_children.ensureUnusedCapacity(a, 1);
            try self.records.reserve(a);
            var r = self.record_pool.pop() orelse Record{};
            r.last_used_frame = self.frame_generation;
            const id = self.records.insertReserved(r);
            if (self.tx_depth != 0) self.allocated.appendAssumeCapacity(id);
            if (attach) self.appendChild(id);
            self.enter(id);
            return id;
        }

        pub fn beginPrepaint(self: *Self) !Id {
            return self.allocate(true);
        }
        pub fn beginStandalonePrepaint(self: *Self) !Id {
            return self.allocate(false);
        }
        pub fn endRecord(self: *Self) void {
            const child_id = self.active;
            self.active = self.open.pop() orelse return;
            if (self.isAtRoot()) return;
            const child = self.get(child_id).?;
            if (!child.painted) return; // Closing a prepaint record.
            // beginPaint emitted the child link just before entering this
            // record. The parent has not received any more operations yet.
            const ops = self.current().paint_operations.items;
            const link = &ops[ops.len - 1].child;
            std.debug.assert(link.id == child_id);
            link.op_count = child.paint_operations.items.len;
        }

        pub fn markUsed(self: *Self, id: Id) !void {
            const r = self.records.getMut(id) orelse return error.StaleRecord;
            if (r.last_used_frame == self.frame_generation) return;
            if (self.tx_depth != 0) try self.reused.append(self.allocator, .{
                .id = id,
                .generation = r.last_used_frame,
                .painted = r.painted,
            });
            r.last_used_frame = self.frame_generation;
            r.painted = false;
        }

        fn appendChild(self: *Self, id: Id) void {
            const r = self.current();
            r.prepaint_children.appendAssumeCapacity(.{ .record = id, .offset = @intCast(r.hitboxes.items.len) });
        }

        pub fn attachPrepaintChild(self: *Self, id: Id) !void {
            if (self.get(id) == null or id == self.active) return error.InvalidChild;
            try self.current().prepaint_children.ensureUnusedCapacity(self.allocator, 1);
            self.appendChild(id);
        }

        pub fn reusePrepaint(self: *Self, id: Id) !void {
            if (id == self.active) return error.InvalidChild;
            try self.current().prepaint_children.ensureUnusedCapacity(self.allocator, 1);
            try self.markUsed(id);
            self.appendChild(id);
        }

        pub fn beginPaint(self: *Self, id: Id) !void {
            try self.open.ensureUnusedCapacity(self.allocator, 1);
            try self.reusePaint(id);
            self.enter(id);
        }

        pub fn reusePaint(self: *Self, id: Id) !void {
            if (id == self.active) return error.InvalidChild;
            const child = self.records.getMut(id) orelse return error.StaleRecord;
            const r = self.current();
            try r.paint_children.ensureUnusedCapacity(self.allocator, 1);
            if (!self.isAtRoot()) {
                // Replay uses the current length immediately. A new paint
                // extends this prefix when endRecord closes the child.
                try r.paint_operations.append(self.allocator, .{ .child = .{ .id = id, .op_count = child.paint_operations.items.len } });
                self.invalidateLayer();
            }
            r.paint_children.appendAssumeCapacity(.{ .record = id, .offset = @intCast(r.mouse_listeners.items.len) });
            child.painted = true;
        }

        pub fn pushHitbox(self: *Self, box: Hitbox) !usize {
            const boxes = &self.current().hitboxes;
            if (boxes.items.len == std.math.maxInt(u32)) return error.OutOfMemory;
            try boxes.ensureUnusedCapacity(self.allocator, 1);
            if (@hasField(Hitbox, "native_id")) {
                if (box.native_id) |id| try self.pushNativeViewHitbox(.{ .value = id.value }, boxes.items.len);
            }
            boxes.appendAssumeCapacity(box);
            return boxes.items.len - 1;
        }
        pub fn pushMouseListener(self: *Self, listener: P.MouseListener) !void {
            const listeners = &self.current().mouse_listeners;
            if (listeners.items.len == std.math.maxInt(u32)) return error.OutOfMemory;
            try listeners.append(self.allocator, listener);
        }
        pub fn pushLayoutScope(self: *Self, scope: element.PathHash) !void {
            // These are invalidation keys, not a log of layout requests.
            // Anonymous descendants share a key, and clearDropping already
            // ignores adjacent duplicates. Never coalesce across records.
            const scopes = &self.current().layout_scopes;
            if (scopes.getLastOrNull() != scope.value) try scopes.append(self.allocator, scope.value);
        }
        pub fn extendLayoutScopes(self: *Self, scopes: []const u64) !void {
            try self.current().layout_scopes.appendSlice(self.allocator, scopes);
        }
        fn pre(self: *Self, lane: anytype, value: @TypeOf(lane.*).Item) !void {
            try lane.append(self.allocator, self.active, self.current().prepaint_children.items.len, value);
        }
        fn paint(self: *Self, lane: anytype, value: @TypeOf(lane.*).Item) !void {
            try lane.append(self.allocator, self.active, self.current().paint_children.items.len, value);
        }
        pub fn pushTooltipRequest(self: *Self, request: P.TooltipRequest) !void {
            const tip = try Tooltip.init(self.allocator, request);
            errdefer self.allocator.destroy(tip.cell);
            try self.pre(&self.tooltip_requests, tip);
        }
        pub fn pushDeferredDraw(self: *Self, id: t.DeferredDrawId) !void {
            try self.pre(&self.deferred_draws, id);
        }
        pub fn pushNativeViewHitbox(self: *Self, id: native.NativeViewId, index: usize) !void {
            const marks = self.native_view_hitboxes.entries(self.active);
            if (marks.len != 0) {
                const last = marks[marks.len - 1].value;
                if (last.index == index and last.id.eql(id)) return;
            }
            try self.pre(&self.native_view_hitboxes, .{ .id = id, .index = index });
        }
        pub fn pushInputHandler(self: *Self, handler: P.InputHandler) !void {
            try self.paint(&self.input_handlers, .{ .value = handler });
        }
        pub fn pushCursorStyle(self: *Self, request: t.CursorStyleRequest) !void {
            try self.paint(&self.cursor_styles, request);
        }
        pub fn pushTabStop(self: *Self, op: focus.TabStopOperation) !void {
            var copy = op;
            if (copy == .insert) copy.insert = op.insert.clone();
            errdefer if (copy == .insert) copy.insert.deinit();
            try self.paint(&self.tab_stops, copy);
        }
        pub fn pushPaintedImage(self: *Self, key: Image) !void {
            try self.painted_images.append(self.allocator, self.active, 0, key);
        }
        pub fn containsPaintedImage(self: *const Self, key: Image) bool {
            var it = self.painted_images.map.keyIterator();
            while (it.next()) |id| {
                for (self.painted_images.entries(id.*)) |entry| if (entry.value.eql(key)) return true;
            }
            return false;
        }
        pub fn pushWindowControlHitbox(self: *Self, area: t.WindowControlArea, id: scene.HitboxId) !void {
            try self.paint(&self.window_control_hitboxes, .{ .area = area, .hitbox_id = id });
        }
        pub fn pushDebugBounds(self: *Self, selector: []const u8, bounds: Rect) !void {
            const copy = try self.allocator.dupe(u8, selector);
            errdefer self.allocator.free(copy);
            try self.debug_bounds.append(self.allocator, self.active, 0, .{ .selector = copy, .bounds = bounds });
        }
        fn activeLayer(self: *Self) ?*scene.OpenLayer {
            const entry = self.layers.getLastOrNull() orelse return null;
            if (entry.id != self.active) return null;
            return &self.layers.items[self.layers.items.len - 1].layer;
        }
        fn invalidateLayer(self: *Self) void {
            if (self.activeLayer()) |layer| layer.invalidate();
        }
        pub fn pushLayer(self: *Self) !void {
            const ops = &self.current().paint_operations;
            try self.layers.ensureUnusedCapacity(self.allocator, 1);
            try ops.append(self.allocator, .start_layer);
            self.invalidateLayer();
            self.layers.appendAssumeCapacity(.{ .id = self.active, .layer = .init(ops.items.len - 1) });
        }
        pub fn popLayer(self: *Self) !void {
            const layer = self.activeLayer() orelse return error.UnbalancedLayers;
            const ops = &self.current().paint_operations;
            try ops.ensureUnusedCapacity(self.allocator, 1);
            layer.finish(ops.items);
            _ = self.layers.pop();
            ops.appendAssumeCapacity(.end_layer);
        }
        pub fn insertPrimitive(self: *Self, value: anytype) !void {
            const primitive = scene.Primitive.from(value);
            const bounds = primitive.clippedBounds();
            if (bounds.isEmpty()) return;
            const ops = &self.current().paint_operations;
            try ops.ensureUnusedCapacity(self.allocator, 1);
            if (self.activeLayer()) |layer| layer.recordPrimitive(&primitive, bounds);
            ops.appendAssumeCapacity(.{ .primitive = primitive.clone() });
        }
        const Glyph = @import("../window_sprites/records.zig").Glyph;

        /// Exclusive, short-lived borrow of the active record and layer.
        /// Record switches, frame changes, layer pushes/pops and growing or
        /// rolling back the records can invalidate either pointer. Discard
        /// before any other journal operation, allocation or user callback.
        pub const GlyphWriter = struct {
            ops: *std.ArrayList(Op),
            layer: ?*scene.OpenLayer,

            /// A clipped glyph consumes no capacity. False means retry this
            /// glyph with insertGlyph after ending the borrow.
            pub inline fn append(self: GlyphWriter, glyph: *const Glyph) bool {
                const clipped = scene.visibleIntersection(glyph.bounds, glyph.content_mask.bounds) orelse return true;
                if (self.ops.items.len == self.ops.capacity) return false;
                self.write(glyph, clipped);
                return true;
            }

            inline fn write(self: GlyphWriter, glyph: *const Glyph, clipped: @FieldType(Glyph, "bounds")) void {
                const op = self.ops.addOneAssumeCapacity();
                op.* = .{ .primitive = glyph.primitive() };
                if (self.layer) |layer| @call(.always_inline, scene.OpenLayer.recordPrimitive, .{ layer, &op.primitive, clipped });
            }
        };

        pub inline fn glyphWriter(self: *Self) GlyphWriter {
            return .{ .ops = &self.current().paint_operations, .layer = self.activeLayer() };
        }

        /// Write an untransformed text sprite directly into its retained
        /// operation. Clip before allocation, exactly as for insertPrimitive.
        pub inline fn insertGlyph(self: *Self, glyph: *const Glyph) !void {
            const bounds = scene.visibleIntersection(glyph.bounds, glyph.content_mask.bounds) orelse return;
            const ops = &self.current().paint_operations;
            if (ops.items.len == ops.capacity) try ops.ensureUnusedCapacity(self.allocator, 1);
            self.glyphWriter().write(glyph, bounds);
        }
        pub fn insertAnimatedSprite(self: *Self, sprite: scene.MonochromeSprite, animation: scene.SpriteAnimation) !void {
            // Snapshot before append can relocate a borrowed sprite. Neither
            // allocation failure changes the active layer or its operation count.
            const item = try self.allocator.create(RecordedAnimation);
            errdefer self.allocator.destroy(item);
            item.* = .{ .allocator = self.allocator, .sprite = sprite, .animation = animation };
            try self.current().paint_operations.append(self.allocator, .{ .animated_sprite = item });
            self.invalidateLayer();
        }
        pub fn flattenRecord(self: *const Self, id: Id, target: *scene.Scene) anyerror!void {
            const r = self.get(id) orelse return;
            try target.replayOperations(r.paint_operations.items, self, flattenChild);
        }
        fn flattenChild(self: *const Self, target: *scene.Scene, child: ChildPaint) anyerror!void {
            const r = self.get(child.id) orelse return;
            const ops = r.paint_operations.items;
            if (child.op_count > ops.len) return error.StaleRecord;
            try target.replayOperations(ops[0..child.op_count], self, flattenChild);
        }

        pub fn checkpoint(self: *Self) Checkpoint {
            self.tx_depth += 1;
            const r = self.current();
            return .{
                .record = self.active,
                .generation = self.generation(),
                .depth = self.depth(),
                .tx_depth = self.tx_depth,
                .hitboxes = r.hitboxes.items.len,
                .dispatch_nodes = r.dispatch_nodes.items.len,
                .prepaint_children = r.prepaint_children.items.len,
                .tooltip_requests = self.tooltip_requests.entries(self.active).len,
                .deferred_draws = self.deferred_draws.entries(self.active).len,
                .native_view_hitboxes = self.native_view_hitboxes.entries(self.active).len,
                .allocated_in_tx = self.allocated.items.len,
                .reused_in_tx = self.reused.items.len,
            };
        }
        pub fn commitCheckpoint(self: *Self) void {
            self.tx_depth -|= 1;
            if (self.tx_depth == 0) self.clearJournal();
        }

        fn stage(self: *Self, item: Sweep, freed: *Freed, recurse: bool) !void {
            const r = self.get(item.id) orelse return;
            const a = self.allocator;
            var hidden = item.hidden;
            if (recurse and !hidden and r.last_used_frame == self.frame_generation) {
                if (r.painted) return;
                hidden = true;
            }
            if (hidden) {
                try freed.cleared_paint_dispatch_nodes.appendSlice(a, r.dispatch_nodes.items);
            } else {
                try freed.dispatch_nodes.appendSlice(a, r.dispatch_nodes.items);
                try freed.layout_scopes.appendSlice(a, r.layout_scopes.items);
                for (self.deferred_draws.entries(item.id)) |d| try freed.deferred_draws.append(a, d.value);
            }
            try self.plan.append(a, .{ .id = item.id, .hidden = hidden });
            if (recurse) {
                const children = if (hidden) r.paint_children.items else r.prepaint_children.items;
                try self.stack.ensureUnusedCapacity(a, children.len);
                for (children) |child| self.stack.appendAssumeCapacity(.{ .id = child.record, .hidden = hidden });
            }
        }

        fn reservePool(self: *Self) !void {
            var size = self.record_pool.items.len;
            for (self.plan.items) |item| if (!item.hidden) {
                size += 1;
            };
            try self.record_pool.ensureTotalCapacity(self.allocator, @min(size, pool_limit));
        }

        /// Destructive half of a sweep. All allocations, including the pool
        /// and the caller's release lists, have already succeeded.
        fn applyPlan(self: *Self, previous: ?Id) void {
            const a = self.allocator;
            for (self.plan.items) |item| {
                const id = item.id;
                inline for (paint_lanes) |lane| @field(self, lane).truncate(a, id, 0);
                if (self.taken) |location| {
                    if (location.id == id) self.taken = null;
                }
                if (item.hidden) {
                    if (self.records.getMut(id)) |r| r.clearPaint(a);
                    continue;
                }
                inline for (prepaint_lanes) |lane| @field(self, lane).truncate(a, id, 0);
                var r = self.records.remove(id) orelse continue;
                if (previous == id) {
                    r.clear(a);
                    if (self.root_pool) |*old| old.deinit(a);
                    self.root_pool = r;
                } else if (self.record_pool.items.len < pool_limit) {
                    r.clear(a);
                    self.record_pool.appendAssumeCapacity(r);
                } else r.deinit(a);
            }
            self.plan.clearRetainingCapacity();
        }

        /// Iterative DFS stops at a reused painted subtree. On error the
        /// previous tree and every item already in freed remain intact.
        pub fn finishFrame(self: *Self, previous: Id, freed: *Freed) !void {
            try self.finishWithDispatch(previous, freed, null);
        }

        /// Publish before the infallible release pass. A failed reservation
        /// leaves all old nodes live and queryable for a retry.
        pub fn finishWithDispatch(self: *Self, previous: Id, freed: *Freed, tree: ?*dispatch.DispatchTree) !void {
            if (previous == self.root_id) return;
            if (self.tx_depth != 0 or self.depth() != 0 or self.layers.items.len != 0) return error.UnbalancedFrame;
            const saved = freed.*;
            errdefer {
                inline for (@typeInfo(Freed).@"struct".field_names) |name|
                    @field(freed, name).items.len = @field(saved, name).items.len;
            }
            self.stack.clearRetainingCapacity();
            self.plan.clearRetainingCapacity();
            try self.stack.append(self.allocator, .{ .id = previous });
            while (self.stack.pop()) |item| try self.stage(item, freed, true);
            try self.reservePool();
            if (tree) |live| try live.publish(self.firstDispatchNode(self.root_id));
            self.applyPlan(previous);
        }

        /// Split staging from commit so Window can reserve space for the
        /// recovered scopes and validate ElementStates.rollback first.
        pub fn prepareRollback(self: *Self, point: Checkpoint) !Freed {
            if (point.generation != self.generation() or point.tx_depth != self.tx_depth or
                point.depth > self.depth() or point.allocated_in_tx > self.allocated.items.len or
                point.reused_in_tx > self.reused.items.len) return error.InvalidCheckpoint;
            const r = self.get(point.record) orelse return error.InvalidCheckpoint;
            if ((if (point.depth == self.depth()) self.active else self.open.items[point.depth]) != point.record or
                point.dispatch_nodes > r.dispatch_nodes.items.len or point.hitboxes > r.hitboxes.items.len or
                point.prepaint_children > r.prepaint_children.items.len) return error.InvalidCheckpoint;
            var freed: Freed = .{};
            const a = self.allocator;
            errdefer freed.deinit(a);
            self.plan.clearRetainingCapacity();
            try freed.dispatch_nodes.appendSlice(a, r.dispatch_nodes.items[point.dispatch_nodes..]);
            for (self.deferred_draws.entries(point.record)[point.deferred_draws..]) |entry|
                try freed.deferred_draws.append(a, entry.value);
            // Never recurse into an old cached child moved under a new parent.
            for (self.allocated.items[point.allocated_in_tx..]) |id| try self.stage(.{ .id = id }, &freed, false);
            try self.reservePool();
            return freed;
        }
        pub fn applyRollback(self: *Self, point: Checkpoint) void {
            self.open.items.len = point.depth;
            self.active = point.record;
            const r = self.current();
            r.hitboxes.items.len = point.hitboxes;
            r.dispatch_nodes.items.len = point.dispatch_nodes;
            r.prepaint_children.items.len = point.prepaint_children;
            inline for (.{ "tooltip_requests", "deferred_draws", "native_view_hitboxes" }) |lane|
                @field(self, lane).truncate(self.allocator, self.active, @field(point, lane));
            while (self.reused.items.len > point.reused_in_tx) {
                const rewind = self.reused.pop().?;
                if (self.records.getMut(rewind.id)) |record| {
                    record.last_used_frame = rewind.generation;
                    record.painted = rewind.painted;
                }
            }
            self.allocated.items.len = point.allocated_in_tx;
            self.applyPlan(null);
            self.commitCheckpoint();
        }
        pub fn rollbackCheckpoint(self: *Self, point: Checkpoint) !Freed {
            const freed = try self.prepareRollback(point);
            self.applyRollback(point);
            return freed;
        }

        pub fn firstDispatchNode(self: *const Self, id: Id) ?Node {
            const r = self.get(id) orelse return null;
            if (r.dispatch_nodes.items.len != 0) return r.dispatch_nodes.items[0];
            for (r.prepaint_children.items) |child| {
                if (self.firstDispatchNode(child.record)) |node| return node;
            }
            return null;
        }

        /// Retaining just the top view would lose untouched nested state.
        pub fn retainStates(self: *Self, id: Id, states: *element.ElementStates) !void {
            if (states.count() == 0) return;
            self.stack.clearRetainingCapacity();
            try self.stack.append(self.allocator, .{ .id = id });
            while (self.stack.pop()) |item| {
                const r = self.get(item.id) orelse return error.StaleRecord;
                try states.retainRecord(item.id);
                try self.stack.ensureUnusedCapacity(self.allocator, r.prepaint_children.items.len);
                for (r.prepaint_children.items) |child| self.stack.appendAssumeCapacity(.{ .id = child.record });
            }
        }

        pub fn bindOuterGroup(self: *Self, name: Group, hitbox: scene.HitboxId, push_depth: usize, contains: bool, hovered: bool) !t.GroupHitbox {
            const binding = try self.borrowOuterGroup(name, hitbox, push_depth, contains, hovered);
            return binding.clone();
        }

        /// The binding is retained in the group lane until the record is released.
        pub fn borrowOuterGroup(self: *Self, name: Group, hitbox: scene.HitboxId, push_depth: usize, contains: bool, hovered: bool) !t.GroupHitbox {
            if (push_depth > self.depth()) return error.InvalidGroupDepth;
            const levels: u32 = @intCast(self.depth() - push_depth);
            for (self.outer_groups.entries(self.active)) |entry| {
                const b = entry.value;
                if (b.ancestor_levels == levels and b.name.eql(name)) {
                    if (b.hitbox) |h| return h;
                }
            }
            var cell = try t.GroupHitbox.init(self.allocator, hitbox);
            errdefer cell.deinit();
            var copy = name.clone();
            errdefer copy.deinit();
            try self.outer_groups.append(self.allocator, self.active, 0, .{
                .name = copy,
                .hitbox = cell,
                .ancestor_levels = levels,
                .was_containing_mouse = contains,
                .was_hovered = hovered,
            });
            self.markAncestorsHaveOuterGroups(push_depth);
            return cell;
        }
        pub fn recordMissingOuterGroup(self: *Self, name: Group) !void {
            if (self.depth() == 0) return;
            for (self.outer_groups.entries(self.active)) |entry| {
                if (entry.value.hitbox == null and entry.value.name.eql(name)) return;
            }
            var copy = name.clone();
            errdefer copy.deinit();
            try self.outer_groups.append(self.allocator, self.active, 0, .{ .name = copy });
            self.markAncestorsHaveOuterGroups(0);
        }
        pub fn markAncestorsHaveOuterGroups(self: *Self, push_depth: usize) void {
            if (self.depth() <= push_depth) return;
            self.current().has_outer_groups = true;
            for (self.open.items[push_depth + 1 ..]) |id| self.records.getMut(id).?.has_outer_groups = true;
        }

        /// Context supplies isHovered(HitboxId) and lookupGroup(SharedString) ?GroupState.
        pub fn outerGroupsMatch(self: *const Self, id: Id, context: anytype) bool {
            return self.matchAt(id, 0, context);
        }
        fn matchAt(self: *const Self, id: Id, relative: usize, ctx: anytype) bool {
            const r = self.get(id) orelse return false;
            if (!r.has_outer_groups) return true;
            for (self.outer_groups.entries(id)) |entry| {
                const b = entry.value;
                if (b.ancestor_levels <= relative) continue;
                const provider = ctx.lookupGroup(b.name);
                if (b.hitbox) |h| {
                    if (ctx.isHovered(h.get().*) != b.was_hovered) return false;
                    const absolute = self.depth() + 1 + relative;
                    if (absolute < b.ancestor_levels) return false;
                    const live = provider orelse return false;
                    if (live.depth != absolute - b.ancestor_levels or live.contains_mouse != b.was_containing_mouse) return false;
                } else if (provider != null) return false;
            }
            for (r.prepaint_children.items) |child| if (!self.matchAt(child.record, relative + 1, ctx)) return false;
            return true;
        }
        /// Update shared cells and propagate dependencies to newly enclosing
        /// caches. True requests a corrective animation frame.
        pub fn rebindOuterGroups(self: *Self, id: Id, ctx: anytype) bool {
            var min_depth = self.depth();
            var changed = false;
            self.rebindAt(id, 0, ctx, &min_depth, &changed);
            self.markAncestorsHaveOuterGroups(min_depth);
            return changed;
        }
        fn rebindAt(self: *const Self, id: Id, relative: usize, ctx: anytype, min_depth: *usize, changed: *bool) void {
            const r = self.get(id) orelse return;
            if (!r.has_outer_groups) return;
            for (self.outer_groups.entries(id)) |entry| {
                const b = entry.value;
                if (b.ancestor_levels <= relative) continue;
                min_depth.* = @min(min_depth.*, (self.depth() + 1 + relative) -| b.ancestor_levels);
                const h = b.hitbox orelse continue;
                const live = ctx.currentGroupHitbox(b.name) orelse continue;
                h.get().* = live;
                if (ctx.isHovered(live) != b.was_hovered) changed.* = true;
            }
            for (r.paint_children.items) |child| self.rebindAt(child.record, relative + 1, ctx, min_depth, changed);
        }

        /// Interleave entries after exactly the number of siblings already
        /// attached when pushed. Reverse visits are the exact inverse, even
        /// with multiple siblings sharing the same dense offset.
        fn walk(self: *const Self, id: Id, comptime lane: []const u8, comptime phase: enum { prepaint, paint }, comptime reverse: bool, ctx: anytype, comptime visit: anytype) anyerror!bool {
            const map = &@field(self, lane);
            if (map.map.count() == 0) return true;
            const r = self.get(id) orelse return true;
            const entries = map.entries(id);
            const children = if (phase == .paint) r.paint_children.items else r.prepaint_children.items;
            var i: usize = if (reverse) entries.len else 0;
            for (0..children.len) |j| {
                const k = if (reverse) children.len - j - 1 else j;
                if (reverse) {
                    while (i > 0 and entries[i - 1].after_child > k) {
                        i -= 1;
                        if (!try visit(ctx, id, i, &entries[i].value)) return false;
                    }
                } else {
                    while (i < entries.len and entries[i].after_child <= k) : (i += 1)
                        if (!try visit(ctx, id, i, &entries[i].value)) return false;
                }
                if (!try self.walk(children[k].record, lane, phase, reverse, ctx, visit)) return false;
            }
            if (reverse) {
                while (i > 0) {
                    i -= 1;
                    if (!try visit(ctx, id, i, &entries[i].value)) return false;
                }
            } else {
                while (i < entries.len) : (i += 1)
                    if (!try visit(ctx, id, i, &entries[i].value)) return false;
            }
            return true;
        }

        fn collect(self: *const Self, id: Id, comptime lane: []const u8, comptime is_paint: bool, out: anytype) !void {
            const T = @TypeOf(@field(self, lane)).Item;
            const Context = struct {
                list: *std.ArrayList(T),
                a: Allocator,
                fn add(c: @This(), _: Id, _: usize, value: *const T) !bool {
                    try c.list.append(c.a, value.*);
                    return true;
                }
            };
            const start = out.items.len;
            errdefer out.items.len = start;
            _ = try self.walk(id, lane, if (is_paint) .paint else .prepaint, false, Context{ .list = out, .a = self.allocator }, Context.add);
        }
        pub fn deferredDrawsIn(self: *const Self, id: Id, out: *std.ArrayList(t.DeferredDrawId)) !void {
            try self.collect(id, "deferred_draws", false, out);
        }
        pub fn collectPaintedImages(self: *const Self, out: *std.ArrayList(Image)) !void {
            out.clearRetainingCapacity();
            try self.collect(self.root_id, "painted_images", true, out);
        }
        pub fn collectWindowControlHitboxes(self: *const Self, out: *std.ArrayList(t.WindowControlHitbox)) !void {
            out.clearRetainingCapacity();
            try self.collect(self.root_id, "window_control_hitboxes", true, out);
        }
        pub fn cursorStylesInOrder(self: *const Self, out: *std.ArrayList(t.CursorStyleRequest)) !void {
            out.clearRetainingCapacity();
            try self.collect(self.root_id, "cursor_styles", true, out);
        }
        pub fn replayTabStops(self: *const Self, tabs: *focus.TabStopMap) !void {
            tabs.clear();
            errdefer tabs.clear();
            _ = try self.walk(self.root_id, "tab_stops", .paint, false, tabs, struct {
                fn apply(map: *focus.TabStopMap, _: Id, _: usize, op: *const focus.TabStopOperation) !bool {
                    try map.apply(op.*);
                    return true;
                }
            }.apply);
        }
        pub fn collectDebugBounds(self: *const Self, out: *t.DebugBoundsMap) !void {
            out.clear(self.allocator);
            errdefer out.clear(self.allocator);
            const Context = struct {
                map: *t.DebugBoundsMap,
                a: Allocator,
                fn add(c: @This(), _: Id, _: usize, entry: *const t.DebugBounds) !bool {
                    try c.map.put(c.a, entry.selector, entry.bounds);
                    return true;
                }
            };
            _ = try self.walk(self.root_id, "debug_bounds", .paint, false, Context{ .map = out, .a = self.allocator }, Context.add);
        }
        pub const TooltipSnapshot = struct {
            allocator: Allocator,
            requests: std.ArrayList(Tooltip) = .empty,
            pub fn deinit(self: *@This()) void {
                for (self.requests.items) |*tip| tip.deinit();
                self.requests.deinit(self.allocator);
            }
            fn add(self: *@This(), _: Id, _: usize, tip: *const Tooltip) !bool {
                const dest = try self.requests.addOne(self.allocator);
                dest.* = tip.clone();
                return true;
            }
        };
        pub fn tooltipRequestsRev(self: *const Self) !TooltipSnapshot {
            var result: TooltipSnapshot = .{ .allocator = self.allocator };
            errdefer result.deinit();
            _ = try self.walk(self.root_id, "tooltip_requests", .prepaint, true, &result, TooltipSnapshot.add);
            return result;
        }
        pub fn presenceInOrder(self: *const Self, comptime lane: enum { tooltip_requests, input_handlers }, out: *std.ArrayList(bool)) !void {
            const name = @tagName(lane);
            const T = @TypeOf(@field(self, name)).Item;
            const Context = struct {
                list: *std.ArrayList(bool),
                a: Allocator,
                fn add(c: @This(), _: Id, _: usize, item: *const T) !bool {
                    try c.list.append(c.a, if (lane == .input_handlers) item.isPresent() else true);
                    return true;
                }
            };
            out.clearRetainingCapacity();
            _ = try self.walk(self.root_id, name, if (lane == .input_handlers) .paint else .prepaint, false, Context{ .list = out, .a = self.allocator }, Context.add);
        }

        pub fn takeInputHandler(self: *Self) ?P.InputHandler {
            if (self.input_handlers.map.count() == 0) {
                self.taken = null;
                return null;
            }
            const found = !(self.walk(self.root_id, "input_handlers", .paint, true, self, struct {
                fn find(s: *Self, id: Id, i: usize, slot: *const Handler) !bool {
                    if (!slot.isPresent()) return true;
                    s.taken = .{ .id = id, .index = i };
                    return false;
                }
            }.find) catch unreachable);
            if (!found) return null;
            const location = self.taken.?;
            return self.input_handlers.at(location.id, location.index).?.checkout();
        }
        pub fn restoreInputHandler(self: *Self, handler: P.InputHandler) void {
            if (self.taken) |location| {
                self.taken = null;
                if (self.input_handlers.at(location.id, location.index)) |slot| return slot.restore(self.allocator, handler);
            }
            var stale = handler;
            drop(self.allocator, &stale);
        }

        pub fn cursorStylesRev(self: *const Self, ctx: anytype, comptime visit: anytype) void {
            _ = self.walk(self.root_id, "cursor_styles", .paint, true, ctx, struct {
                fn call(context: @TypeOf(ctx), _: Id, _: usize, item: *const t.CursorStyleRequest) !bool {
                    return visit(context, item);
                }
            }.call) catch unreachable;
        }

        fn nativeBox(self: *Self, id: Id, index: usize) ?*Hitbox {
            const r = self.records.getMut(id) orelse return null;
            if (index >= r.hitboxes.items.len) return null;
            return &r.hitboxes.items[index];
        }
        pub fn prepareNativeViewHitboxes(self: *Self) !void {
            if (self.native_view_hitboxes.map.count() == 0) return;
            const Context = struct {
                records: *Self,
                seen: std.AutoHashMapUnmanaged(u64, void) = .empty,
                fn apply(c: *@This(), id: Id, _: usize, mark: *const t.NativeHitbox) !bool {
                    const box = c.records.nativeBox(id, mark.index) orelse return true;
                    const dup = c.seen.getOrPutAssumeCapacity(mark.id.value).found_existing;
                    box.behavior = if (dup) .normal else .block_mouse;
                    return true;
                }
            };
            var c: Context = .{ .records = self };
            defer c.seen.deinit(self.allocator);
            var count: usize = 0;
            var it = self.native_view_hitboxes.map.keyIterator();
            while (it.next()) |id| count += self.native_view_hitboxes.entries(id.*).len;
            try c.seen.ensureTotalCapacity(self.allocator, std.math.cast(u32, count) orelse return error.OutOfMemory);
            _ = try self.walk(self.root_id, "native_view_hitboxes", .prepaint, false, &c, Context.apply);
        }
        /// Accept a slice of kept hitbox IDs or the Scene's native_views.items.
        pub fn reconcileNativeViewHitboxes(self: *Self, kept: anytype) bool {
            const Context = struct {
                records: *Self,
                kept_items: @TypeOf(kept),
                changed: bool = false,
                fn apply(c: *@This(), id: Id, _: usize, mark: *const t.NativeHitbox) !bool {
                    const box = c.records.nativeBox(id, mark.index) orelse return true;
                    const behavior: @TypeOf(box.behavior) = for (c.kept_items) |item| {
                        const hit = if (@TypeOf(item) == scene.HitboxId) item else item.hitbox_id;
                        if (box.id.value == hit.value) break .block_mouse;
                    } else .normal;
                    if (box.behavior != behavior) c.changed = true;
                    box.behavior = behavior;
                    return true;
                }
            };
            var c: Context = .{ .records = self, .kept_items = kept };
            _ = self.walk(self.root_id, "native_view_hitboxes", .prepaint, false, &c, Context.apply) catch unreachable;
            return c.changed;
        }

        /// Visit topmost first. Return false to stop immediately.
        pub fn hitboxesRev(self: *const Self, ctx: anytype, comptime visit: anytype) void {
            _ = self.boxesRev(self.root_id, ctx, visit);
        }
        fn boxesRev(self: *const Self, id: Id, ctx: anytype, comptime visit: anytype) bool {
            const r = self.get(id) orelse return true;
            var end = r.hitboxes.items.len;
            var i = r.prepaint_children.items.len;
            while (i != 0) {
                i -= 1;
                const child = r.prepaint_children.items[i];
                while (end > child.offset) {
                    end -= 1;
                    if (!visit(ctx, &r.hitboxes.items[end])) return false;
                }
                if (!self.boxesRev(child.record, ctx, visit)) return false;
            }
            while (end > 0) {
                end -= 1;
                if (!visit(ctx, &r.hitboxes.items[end])) return false;
            }
            return true;
        }
        pub fn findHitbox(self: *const Self, id: scene.HitboxId) ?Hitbox {
            const Search = struct {
                id: scene.HitboxId,
                found: ?Hitbox = null,
                fn check(c: *@This(), hit: *const Hitbox) bool {
                    if (!hit.id.eql(c.id)) return true;
                    c.found = hit.*;
                    return false;
                }
            };
            var search: Search = .{ .id = id };
            self.hitboxesRev(&search, Search.check);
            return search.found;
        }
        pub fn hitboxes(self: *const Self, out: *std.ArrayList(Hitbox)) !void {
            const Context = struct {
                list: *std.ArrayList(Hitbox),
                a: Allocator,
                failed: bool = false,
                fn add(c: *@This(), hit: *const Hitbox) bool {
                    c.list.append(c.a, hit.*) catch {
                        c.failed = true;
                        return false;
                    };
                    return true;
                }
            };
            out.clearRetainingCapacity();
            var c: Context = .{ .list = out, .a = self.allocator };
            self.hitboxesRev(&c, Context.add);
            if (c.failed) return error.OutOfMemory;
            std.mem.reverse(Hitbox, out.items);
        }
        pub fn liveDispatchNodes(self: *const Self, out: *std.ArrayList(Node)) !void {
            out.clearRetainingCapacity();
            try self.liveNodes(self.root_id, out);
        }
        fn liveNodes(self: *const Self, id: Id, out: *std.ArrayList(Node)) Allocator.Error!void {
            const r = self.get(id) orelse return;
            try out.appendSlice(self.allocator, r.dispatch_nodes.items);
            for (r.prepaint_children.items) |child| try self.liveNodes(child.record, out);
        }
        pub fn countMouseListeners(self: *const Self) usize {
            return self.countListeners(self.root_id);
        }
        fn countListeners(self: *const Self, id: Id) usize {
            const r = self.get(id) orelse return 0;
            var count = r.mouse_listeners.items.len;
            for (r.paint_children.items) |child| count += self.countListeners(child.record);
            return count;
        }

        pub const TakenListeners = struct { listeners: Listeners, child_count: usize };
        pub fn takeMouseListeners(self: *Self, id: Id) ?TakenListeners {
            const r = self.records.getMut(id) orelse return null;
            const list = r.mouse_listeners;
            r.mouse_listeners = .empty;
            return .{ .listeners = list, .child_count = r.paint_children.items.len };
        }
        pub fn paintChild(self: *const Self, id: Id, index: usize) ?t.Child {
            const r = self.get(id) orelse return null;
            if (index >= r.paint_children.items.len) return null;
            return r.paint_children.items[index];
        }
        pub fn restoreMouseListeners(self: *Self, id: Id, listeners: Listeners) void {
            var discarded = listeners;
            if (self.records.getMut(id)) |r| {
                discarded = r.mouse_listeners;
                r.mouse_listeners = listeners;
            }
            for (discarded.items) |*listener| drop(self.allocator, listener);
            discarded.deinit(self.allocator);
        }
        /// visit(ctx, *MouseListener, phase) returns false to stop propagation.
        pub fn dispatchMouseListeners(self: *Self, id: Id, phase: dispatch.DispatchPhase, ctx: anytype, comptime visit: anytype) bool {
            const taken = self.takeMouseListeners(id) orelse return true;
            defer self.restoreMouseListeners(id, taken.listeners);
            const listeners = taken.listeners.items;
            const rev = phase == .bubble;
            var pos: usize = if (rev) listeners.len else 0;
            for (0..taken.child_count) |j| {
                const child = self.paintChild(id, if (rev) taken.child_count - 1 - j else j) orelse return true;
                if (rev) {
                    while (pos > child.offset) {
                        pos -= 1;
                        if (!visit(ctx, &listeners[pos], phase)) return false;
                    }
                } else {
                    while (pos < @min(child.offset, listeners.len)) : (pos += 1)
                        if (!visit(ctx, &listeners[pos], phase)) return false;
                }
                if (!self.dispatchMouseListeners(child.record, phase, ctx, visit)) return false;
            }
            if (rev) {
                while (pos != 0) {
                    pos -= 1;
                    if (!visit(ctx, &listeners[pos], phase)) return false;
                }
            } else {
                while (pos < listeners.len) : (pos += 1) if (!visit(ctx, &listeners[pos], phase)) return false;
            }
            return true;
        }
    };
}
