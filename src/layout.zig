//! GPUI layout engine. Zig rewrite under Apache-2.0 of crates/gpui/src/taffy.rs
//! and the layout rounding helpers in crates/gpui/src/util.rs at GPUI
//! 8033604e6b36262fd4548998ff5d0091d824ff37. Uses Zafi for CSS layout.
//!
//! A Window can use LayoutEngine(struct { window: *Window, app: *App }).
//! At frame start call clearIfScaleFactorChanged. Request children before
//! parents, using LayoutStyle.fromStyle(&style) and the element path hash.
//! Stretch the window root if appropriate, computeLayout with the current
//! context, then read layoutBounds and snappedPadding. Finish with clear or
//! clearDropping, retaining the engine for the next frame.

const std = @import("std");
const z = @import("zafi");
const g = @import("geometry.zig");
const styles = @import("layout/style.zig");
const rounding = @import("layout/rounding.zig");

pub const LayoutStyle = styles.LayoutStyle;
pub const Display = styles.Display;
pub const Position = styles.Position;
pub const Overflow = styles.Overflow;
pub const AlignItems = styles.AlignItems;
pub const AlignSelf = styles.AlignSelf;
pub const AlignContent = styles.AlignContent;
pub const JustifyContent = styles.JustifyContent;
pub const FlexDirection = styles.FlexDirection;
pub const FlexWrap = styles.FlexWrap;
pub const GridTemplate = styles.GridTemplate;
pub const GridTemplateMinSize = styles.GridTemplateMinSize;
pub const GridTemplates = styles.GridTemplates;
pub const GridLocation = g.GridLocation;
pub const GridPlacement = g.GridPlacement;

pub const roundHalfTowardZero = rounding.roundHalfTowardZero;
pub const roundHalfTowardZeroF64 = rounding.roundHalfTowardZeroF64;
pub const roundToDevicePixel = rounding.roundToDevicePixel;
pub const roundStrokeToDevicePixel = rounding.roundStrokeToDevicePixel;
pub const floorToDevicePixel = rounding.floorToDevicePixel;
pub const ceilToDevicePixel = rounding.ceilToDevicePixel;
pub const logicalMeasurementLimit = rounding.logicalMeasurementLimit;
pub const snapMeasuredSizeToDevicePixels = rounding.snapMeasuredSizeToDevicePixels;

test {
    _ = styles;
    _ = rounding;
    _ = @import("layout/tests.zig");
}

const measurements = @import("layout/measure.zig");
const Allocator = std.mem.Allocator;
const Pixels = g.Pixels;
const Size = g.Size;
const Bounds = g.Bounds;
const Point = g.Point;
const Edges = g.Edges;
const px = g.px;

pub const AvailableSpace = measurements.AvailableSpace;
pub const LeafMeasurement = measurements.LeafMeasurement;
pub const KnownDimensions = measurements.KnownDimensions;
pub const Constraints = measurements.Constraints;

/// Generational handle. The engine can recycle an evicted node for a new
/// element, so retain ids only for the lifetime of their layout requests.
pub const LayoutId = z.NodeId;
/// Hash of the nearest element id path, including record depth.
pub const PathHash = u64;
pub const Edge = struct { parent: LayoutId, child: LayoutId };

const AbsoluteLayout = struct {
    /// Children are offset from the unsnapped outer border-box origin.
    outer_origin: Point(f32),
    /// Both edges are snapped independently in window device pixels.
    snapped: Bounds(f32),
};

const CachedNode = struct {
    id: ?LayoutId = null,
    style: LayoutStyle = undefined,
    rem_size: Pixels = undefined,
    scale_factor: f32 = undefined,
    templates: ?*styles.GridTemplates = null,
    frame: u64 = 0,
    stretched: bool = false,
    absolute_epoch: u64 = 0,
    absolute: AbsoluteLayout = undefined,

    fn matches(self: *const CachedNode, style: *const LayoutStyle, rem_size: Pixels, scale_factor: f32) bool {
        return !self.stretched and self.scale_factor == scale_factor and self.rem_size.eql(rem_size) and self.style.eql(style);
    }

    fn releaseTemplates(self: *CachedNode, allocator: Allocator) void {
        if (self.templates) |templates| allocator.destroy(templates);
        self.templates = null;
    }
};

/// The first four requests under an element path fit inline. No pointers to
/// the inline part survive growth or swap-removal in the scope map.
const LayoutScope = struct {
    frame: u64 = 0,
    requested: usize = 0,
    nodes: [4]LayoutId = undefined,
    len: usize = 0,
    extra: std.ArrayList(LayoutId) = .empty,

    fn at(self: *const LayoutScope, ordinal: usize) LayoutId {
        std.debug.assert(ordinal < self.len);
        return if (ordinal < self.nodes.len) self.nodes[ordinal] else self.extra.items[ordinal - self.nodes.len];
    }

    fn reserve(self: *LayoutScope, allocator: Allocator) !void {
        if (self.len >= self.nodes.len) try self.extra.ensureUnusedCapacity(allocator, 1);
    }

    fn append(self: *LayoutScope, id: LayoutId) void {
        if (self.len < self.nodes.len) self.nodes[self.len] = id else self.extra.appendAssumeCapacity(id);
        self.len += 1;
    }

    fn truncate(self: *LayoutScope, len: usize) void {
        self.extra.shrinkRetainingCapacity(len -| self.nodes.len);
        self.len = len;
    }
};

/// The pinned GPUI uses parent width for cached size measurements. Opt in
/// to comparing height as well for percentage constraints on a changing parent.
/// Either policy uses both dimensions when laying out the final positions.
pub const MeasurementCache = enum { gpui, include_parent_height };

/// Use this specialization when callbacks need no per-pass state.
pub const TaffyLayoutEngine = LayoutEngine(void);

/// Retained GPUI layout tree. Context is passed by value to each measure
/// callback, typically a struct containing *Window and *App. The engine owns
/// its node contexts and may move between calls. It must be used exclusively
/// during computeLayout. End each frame with clear or clearDropping.
pub fn LayoutEngine(comptime Context: type) type {
    const M = measurements.Measurements(Context);
    return struct {
        const Self = @This();

        allocator: Allocator,
        tree: z.Tree,
        scopes: std.AutoArrayHashMapUnmanaged(PathHash, LayoutScope) = .empty,
        requested_scopes: std.ArrayList(PathHash) = .empty,
        nodes: std.ArrayList(CachedNode) = .empty,
        free_nodes: std.ArrayList(LayoutId) = .empty,
        scratch: std.ArrayList(LayoutId) = .empty,
        frame: u64 = 1,
        absolute_epoch: u64 = 1,
        scale_factor: ?f32 = null,
        pass: ?*M.Pass = null,
        computing: bool = false,

        /// Zafi's own rounding stays off. GPUI snaps absolute edges after
        /// the entire subtree has been positioned in device pixels.
        pub fn init(allocator: Allocator) Self {
            return initWithMeasurementCache(allocator, .gpui);
        }

        pub fn initWithMeasurementCache(allocator: Allocator, policy: MeasurementCache) Self {
            return .{ .allocator = allocator, .tree = z.Tree.init_with_config(allocator, .{
                .use_rounding = false,
                .taffy_0_16_1 = true,
                .measure_by_parent_width_only = policy == .gpui,
            }) };
        }

        pub fn deinit(self: *Self) void {
            std.debug.assert(!self.computing);
            self.releaseNodes();
            self.tree.deinit();
            self.nodes.deinit(self.allocator);
            self.free_nodes.deinit(self.allocator);
            self.requested_scopes.deinit(self.allocator);
            self.scratch.deinit(self.allocator);
            self.scopes.deinit(self.allocator);
            if (self.pass) |pass| self.allocator.destroy(pass);
            self.* = undefined;
        }

        fn releaseNodes(self: *Self) void {
            for (self.nodes.items) |*node| {
                if (node.id) |id| {
                    if (self.contextOf(id)) |header| header.destroy(header, self.allocator);
                    node.releaseTemplates(self.allocator);
                }
            }
            for (self.scopes.values()) |*scope| scope.extra.deinit(self.allocator);
        }

        /// Immediately drop every node, key, measurement closure and scope.
        /// The tree retains slot capacity and advances generations.
        pub fn clearLayoutCache(self: *Self) void {
            std.debug.assert(!self.computing);
            self.releaseNodes();
            self.tree.clear();
            self.scopes.clearRetainingCapacity();
            self.nodes.clearRetainingCapacity();
            self.free_nodes.clearRetainingCapacity();
            self.requested_scopes.clearRetainingCapacity();
            self.frame = 1;
            self.absolute_epoch = 1;
            self.scale_factor = null;
        }

        /// Call before requesting the first layout of a frame. Both the
        /// resolved styles and Zafi's measured sizes depend on device scale.
        pub fn clearIfScaleFactorChanged(self: *Self, scale_factor: f32) void {
            std.debug.assert(!self.computing);
            if (self.scale_factor) |previous| {
                if (previous != scale_factor) self.clearLayoutCache();
            }
            self.scale_factor = scale_factor;
        }

        pub fn nodeCount(self: *const Self) usize {
            return self.tree.total_node_count();
        }

        pub fn requestedScopeCount(self: *const Self) usize {
            return self.requested_scopes.items.len;
        }

        fn nodeFor(self: *const Self, id: LayoutId) *CachedNode {
            const node = &self.nodes.items[z.tree.node.indexOf(id)];
            std.debug.assert(node.id == id);
            return node;
        }

        fn contextOf(self: *const Self, id: LayoutId) ?*M.Header {
            return M.Header.fromPtr(self.tree.get_node_context(id));
        }

        fn dropContext(self: *Self, id: LayoutId) void {
            if (self.contextOf(id)) |header| {
                self.tree.set_node_context(id, null) catch unreachable;
                header.destroy(header, self.allocator);
            }
        }

        /// Request in postorder. Children can move from another parent.
        /// The ordinal within a scope selects a possible cached node.
        pub fn requestLayout(self: *Self, scope: PathHash, style: LayoutStyle, rem_size: Pixels, scale_factor: f32, children: []const LayoutId) !LayoutId {
            const id = try self.acquireNode(scope, &style, rem_size, scale_factor, children);
            self.dropContext(id);
            return id;
        }

        /// The callback is a function or a struct with a public measure method taking
        /// (*const Key, KnownDimensions, Constraints, final_layout: bool, Context)
        /// and returning LeafMeasurement or !LeafMeasurement. During a sizing
        /// probe final_layout is false. reuse(*new_key, *old_key) can transfer
        /// state before returning whether the previous measurements still apply.
        ///
        /// Ownership of the key and closure transfers on success. Values with a
        /// public deinit() or deinit(allocator) are released on replacement,
        /// eviction, cache reset or engine destruction. Pointer payloads are
        /// borrowed and must outlive the cached measurement.
        pub fn requestKeyedMeasure(self: *Self, scope: PathHash, style: LayoutStyle, rem_size: Pixels, scale_factor: f32, key: anytype, reuse: anytype, measure: anytype) !LayoutId {
            return self.requestMeasure(false, scope, &style, rem_size, scale_factor, key, reuse, measure);
        }

        /// A simple callback takes (KnownDimensions, Constraints, Context)
        /// and returns Size(Pixels), optionally in an error union. Always
        /// remeasure on the next request.
        pub fn requestMeasuredLayout(self: *Self, scope: PathHash, style: LayoutStyle, rem_size: Pixels, scale_factor: f32, measure: anytype) !LayoutId {
            return self.requestMeasure(true, scope, &style, rem_size, scale_factor, {}, neverReuse, measure);
        }

        /// As requestMeasuredLayout, with reuse based on key equality. Byte
        /// slice keys compare by content. Define Key.eql for custom equality.
        pub fn requestKeyedMeasuredLayout(self: *Self, scope: PathHash, style: LayoutStyle, rem_size: Pixels, scale_factor: f32, key: anytype, measure: anytype) !LayoutId {
            return self.requestMeasure(true, scope, &style, rem_size, scale_factor, key, keysEqual, measure);
        }

        fn neverReuse(_: *void, _: *void) bool {
            return false;
        }

        fn keysEqual(next: anytype, previous: @TypeOf(next)) bool {
            const K = @TypeOf(next.*);
            if (K == []const u8 or K == []u8) return std.mem.eql(u8, next.*, previous.*);
            if (comptime std.meta.hasFn(K, "eql")) {
                const Other = @typeInfo(@TypeOf(K.eql)).@"fn".param_types[1];
                if (Other == *const K or Other == *K) return next.eql(previous);
                return next.eql(previous.*);
            }
            return std.meta.eql(next.*, previous.*);
        }

        fn requestMeasure(self: *Self, comptime simple: bool, scope: PathHash, style: *const LayoutStyle, rem_size: Pixels, scale_factor: f32, key: anytype, reuse: anytype, measure: anytype) !LayoutId {
            if (self.computing) return error.LayoutInProgress;
            const K = switch (@typeInfo(@TypeOf(key))) {
                .comptime_int => isize,
                .comptime_float => f64,
                else => @TypeOf(key),
            };
            const Box = M.Box(K, @TypeOf(measure), simple);
            // Reserve a replacement before committing the request. In steady
            // state even a different key reuses the same allocation.
            if (self.scopes.getPtr(scope)) |entry| {
                const index = if (entry.frame == self.frame) entry.requested else 0;
                if (index < entry.len) {
                    const id = entry.at(index);
                    if (self.contextOf(id)) |header| {
                        if (Box.cast(header)) |box| {
                            const acquired = try self.acquireNode(scope, style, rem_size, scale_factor, &.{});
                            std.debug.assert(acquired == id);
                            if (!box.replace(self.allocator, key, reuse, measure)) self.tree.mark_dirty(id);
                            return id;
                        }
                    }
                }
            }
            if (self.pass == null) self.pass = try self.allocator.create(M.Pass);
            const box = try self.allocator.create(Box);
            errdefer self.allocator.destroy(box);
            const id = try self.acquireNode(scope, style, rem_size, scale_factor, &.{});
            box.* = .init(self.pass.?, key, measure);
            const previous = self.contextOf(id);
            self.tree.set_node_context(id, &box.header) catch unreachable;
            if (previous) |header| header.destroy(header, self.allocator);
            return id;
        }

        fn acquireNode(self: *Self, hash: PathHash, style: *const LayoutStyle, rem_size: Pixels, scale_factor: f32, children: []const LayoutId) !LayoutId {
            if (self.computing) return error.LayoutInProgress;
            // A pooled node is still live in Zafi, but no longer belongs to
            // the view that used to hold its id.
            for (children) |child| self.checkLive(child) catch return error.InvalidChildNode;
            const result = try self.scopes.getOrPutValue(self.allocator, hash, .{});
            const scope = result.value_ptr;
            errdefer if (!result.found_existing) {
                scope.extra.deinit(self.allocator);
                self.scopes.swapRemoveAt(result.index);
            };
            const first = scope.frame != self.frame;
            if (first) try self.requested_scopes.ensureUnusedCapacity(self.allocator, 1);
            const ordinal = if (first) 0 else scope.requested;
            const hit = ordinal < scope.len;
            if (!hit) try scope.reserve(self.allocator);
            const reusable = if (hit) scope.at(ordinal) else self.free_nodes.last();
            const id = if (reusable) |id| blk: {
                const node = self.nodeFor(id);
                std.debug.assert(node.frame != self.frame);
                try self.updateNode(node, id, style, rem_size, scale_factor, children, !hit);
                if (!hit) _ = self.free_nodes.pop();
                break :blk id;
            } else try self.createNode(style, rem_size, scale_factor, children);
            if (!hit) scope.append(id);
            if (first) self.requested_scopes.appendAssumeCapacity(hash);
            scope.frame = self.frame;
            scope.requested = ordinal + 1;
            self.nodeFor(id).frame = self.frame;
            return id;
        }

        fn makeTemplates(self: *Self, style: *const LayoutStyle) !?*styles.GridTemplates {
            if (!style.hasTemplates()) return null;
            const templates = try self.allocator.create(styles.GridTemplates);
            templates.* = .init(style);
            return templates;
        }

        fn createNode(self: *Self, style: *const LayoutStyle, rem_size: Pixels, scale_factor: f32, children: []const LayoutId) !LayoutId {
            const templates = try self.makeTemplates(style);
            errdefer if (templates) |t| self.allocator.destroy(t);
            const id = try self.tree.new_leaf(style.toZafi(rem_size, scale_factor, templates));
            errdefer _ = self.tree.remove(id) catch unreachable;
            // Reserve both stacks up front. Frame completion and bounds
            // queries can then run without allocating, even on a deep tree.
            const count = self.tree.slot_count();
            try self.free_nodes.ensureTotalCapacity(self.allocator, count);
            try self.scratch.ensureTotalCapacity(self.allocator, count);
            if (self.nodes.items.len < count) {
                const old_len = self.nodes.items.len;
                try self.nodes.resize(self.allocator, count);
                @memset(self.nodes.items[old_len..], .{});
            }
            if (children.len != 0) try self.tree.set_children(id, children);
            self.nodes.items[z.tree.node.indexOf(id)] = .{
                .id = id,
                .style = style.*,
                .rem_size = rem_size,
                .scale_factor = scale_factor,
                .templates = templates,
            };
            return id;
        }

        fn updateNode(self: *Self, node: *CachedNode, id: LayoutId, style: *const LayoutStyle, rem_size: Pixels, scale_factor: f32, children: []const LayoutId, recycled: bool) !void {
            const replace_children = !std.mem.eql(LayoutId, try self.tree.children(id), children);
            if (!recycled and node.matches(style, rem_size, scale_factor)) {
                if (replace_children) try self.tree.set_children(id, children);
                return;
            }
            const same_grid = std.meta.eql(style.grid_rows, node.style.grid_rows) and std.meta.eql(style.grid_cols, node.style.grid_cols);
            const templates = if (same_grid) node.templates else try self.makeTemplates(style);
            errdefer if (!same_grid) {
                if (templates) |t| self.allocator.destroy(t);
            };
            const resolved = style.toZafi(rem_size, scale_factor, templates);
            // Identical templates always share storage, making slice identity
            // sufficient for the converted-style comparison.
            const previous = try self.tree.style_of(id);
            const replace_style = recycled or node.scale_factor != scale_factor or !std.meta.eql(previous, resolved);
            if (replace_style and replace_children and (style.hasTemplates() or style.grid_location != null)) {
                // Both edits can allocate. Stage the grid style before changing
                // any edges, then transfer ownership in one infallible step.
                var staged = try z.style.StoredStyle.init(self.allocator, resolved);
                errdefer staged.deinit(self.allocator);
                try self.tree.set_children(id, children);
                const raw = self.tree.raw_node(id).?;
                raw.style.deinit(self.allocator);
                raw.style = staged;
                // set_children already dirtied the node and its ancestors.
            } else {
                if (replace_children) try self.tree.set_children(id, children);
                if (replace_style) try self.tree.set_style(id, resolved);
            }
            if (!same_grid) node.releaseTemplates(self.allocator);
            node.* = .{ .id = id, .style = style.*, .rem_size = rem_size, .scale_factor = scale_factor, .templates = templates };
        }

        /// Finish a fully rendered frame, evicting all unrequested nodes.
        pub fn clear(self: *Self) void {
            self.evictUnrequested(null);
        }

        /// Finish a frame with retained views. Unvisited scopes survive
        /// unless they occur in dropped. Revisited scopes lose their tails.
        pub fn clearDropping(self: *Self, dropped: []const PathHash) void {
            self.evictUnrequested(dropped);
        }

        fn trimScope(self: *Self, index: usize) void {
            const scope = &self.scopes.values()[index];
            const keep = if (scope.frame == self.frame) scope.requested else 0;
            for (keep..scope.len) |ordinal| self.free_nodes.appendAssumeCapacity(scope.at(ordinal));
            scope.truncate(keep);
            if (keep == 0) {
                scope.extra.deinit(self.allocator);
                self.scopes.swapRemoveAt(index);
            }
        }

        fn evictUnrequested(self: *Self, dropped: ?[]const PathHash) void {
            std.debug.assert(!self.computing);
            // Unused slots get exactly one frame in which to find a new owner.
            for (self.free_nodes.items) |id| {
                const node = self.nodeFor(id);
                _ = self.tree.remove(id) catch unreachable;
                node.releaseTemplates(self.allocator);
                node.* = .{};
            }
            self.free_nodes.clearRetainingCapacity();
            if (dropped) |hashes| {
                for (self.requested_scopes.items) |hash| self.trimScope(self.scopes.getIndex(hash).?);
                for (hashes) |hash| {
                    if (self.scopes.getIndex(hash)) |index| self.trimScope(index);
                }
            } else {
                var i = self.scopes.count();
                while (i != 0) {
                    i -= 1;
                    self.trimScope(i);
                }
            }
            self.requested_scopes.clearRetainingCapacity();
            for (self.free_nodes.items) |id| {
                self.nodeFor(id).frame = 0;
                self.dropContext(id);
                if ((self.tree.child_count(id) catch unreachable) != 0)
                    self.tree.set_children(id, &.{}) catch unreachable;
            }
            // A partially retained frame may explicitly drop just a child.
            for (self.free_nodes.items) |id| {
                if (self.tree.parent(id) catch unreachable) |parent|
                    _ = self.tree.remove_child(parent, id) catch unreachable;
            }
            self.frame += 1;
            self.absolute_epoch += 1;
        }

        fn checkLive(self: *const Self, id: LayoutId) !void {
            const index = z.tree.node.indexOf(id);
            if (index >= self.nodes.items.len) return error.InvalidInputNode;
            const node = &self.nodes.items[index];
            if (node.id != id or node.frame == 0) return error.InvalidInputNode;
        }

        /// Fill only auto axes of a window root. A subsequent layout
        /// request restores the authored style, even if it hasn't changed.
        pub fn stretchAutoSizeToFill(self: *Self, id: LayoutId, size: Size(Pixels), scale_factor: f32) !void {
            if (self.computing) return error.LayoutInProgress;
            try self.checkLive(id);
            var style = try self.tree.style_of(id);
            const width = style.size.width.is_auto();
            const height = style.size.height.is_auto();
            if (!width and !height) return;
            if (width) style.size.width = .length(roundToDevicePixel(size.width.value, scale_factor));
            if (height) style.size.height = .length(roundToDevicePixel(size.height.value, scale_factor));
            try self.tree.set_style(id, style);
            self.nodeFor(id).stretched = true;
        }

        /// Compute a root with logical constraints and a borrowed per-pass
        /// context. A callback error discards the partial measurement cache.
        pub fn computeLayout(self: *Self, id: LayoutId, available_space: Constraints, scale_factor: f32, context: Context) anyerror!void {
            if (self.computing) return error.LayoutInProgress;
            try self.checkLive(id);
            self.computing = true;
            defer self.computing = false;
            if (try self.tree.parent(id)) |parent| {
                if (self.nodeFor(parent).frame != self.frame)
                    _ = try self.tree.remove_child(parent, id);
            }
            // An epoch also covers a subtree first measured on its own and
            // subsequently attached to a larger root during this frame.
            self.absolute_epoch += 1;
            const device = z.Size(z.AvailableSpace){
                .width = available_space.width.toDevice(scale_factor),
                .height = available_space.height.toDevice(scale_factor),
            };
            errdefer self.tree.mark_all_dirty();
            if (self.pass) |pass| pass.* = .{ .scale_factor = scale_factor, .context = context };
            defer if (self.pass) |pass| {
                pass.* = undefined;
            };
            try self.tree.compute_layout_with_measure(id, device, M.computeLeaf);
            if (self.pass) |pass| {
                if (pass.failure) |err| return err;
            }
        }

        /// Logical bounds relative to the window. Snapping at shared absolute
        /// edges prevents gaps between adjacent fractional grid or flex cells.
        pub fn layoutBounds(self: *Self, id: LayoutId, scale_factor: f32) !Bounds(Pixels) {
            const layout = try self.absoluteLayout(id);
            return layout.snapped.div(scale_factor).map(px);
        }

        /// The actual distances between snapped edges can differ by one
        /// device pixel from the pre-layout padding, e.g. across zero.
        pub fn snappedPadding(self: *Self, id: LayoutId, scale_factor: f32) !Edges(Pixels) {
            const origin = (try self.absoluteLayout(id)).outer_origin;
            const layout = try self.tree.layout_of(id);
            const far = origin.add(.init(layout.size.width, layout.size.height));
            const p = layout.padding;
            return .{
                .top = span(origin.y, origin.y + p.top, scale_factor),
                .right = span(far.x - p.right, far.x, scale_factor),
                .bottom = span(far.y - p.bottom, far.y, scale_factor),
                .left = span(origin.x, origin.x + p.left, scale_factor),
            };
        }

        fn span(start: f32, end: f32, scale_factor: f32) Pixels {
            return px((roundHalfTowardZero(end) - roundHalfTowardZero(start)) / scale_factor);
        }

        fn absoluteLayout(self: *Self, id: LayoutId) !AbsoluteLayout {
            if (self.computing) return error.LayoutInProgress;
            try self.checkLive(id);
            // Walk to the nearest cached ancestor, then accumulate in parent
            // order. This preserves f32 addition order without recursion.
            const stack = &self.scratch;
            stack.clearRetainingCapacity();
            var cursor: ?LayoutId = id;
            var origin: Point(f32) = .{};
            while (cursor) |current| {
                const node = self.nodeFor(current);
                if (node.absolute_epoch == self.absolute_epoch) {
                    origin = node.absolute.outer_origin;
                    break;
                }
                stack.appendAssumeCapacity(current);
                cursor = try self.tree.parent(current);
            }
            while (stack.pop()) |current| {
                const layout = try self.tree.layout_of(current);
                origin = origin.add(.init(layout.location.x, layout.location.y));
                const far = origin.add(.init(layout.size.width, layout.size.height));
                const node = self.nodeFor(current);
                node.absolute = .{
                    .outer_origin = origin,
                    .snapped = .fromCorners(origin.map(roundHalfTowardZero), far.map(roundHalfTowardZero)),
                };
                node.absolute_epoch = self.absolute_epoch;
            }
            return self.nodeFor(id).absolute;
        }

        const Stats = struct { count: usize = 0, depth: usize = 1 };

        fn walk(self: *const Self, root: LayoutId, edges: ?*std.ArrayList(Edge)) !Stats {
            try self.checkLive(root);
            const Cursor = struct { id: LayoutId, next: usize = 0 };
            var stack: std.ArrayList(Cursor) = .empty;
            defer stack.deinit(self.allocator);
            try stack.append(self.allocator, .{ .id = root });
            var stats: Stats = .{};
            while (stack.items.len != 0) {
                const cursor = &stack.items[stack.items.len - 1];
                const children = try self.tree.children(cursor.id);
                if (cursor.next == children.len) {
                    _ = stack.pop();
                    continue;
                }
                const child = children[cursor.next];
                cursor.next += 1;
                if (edges) |list| try list.append(self.allocator, .{ .parent = cursor.id, .child = child });
                try stack.append(self.allocator, .{ .id = child });
                stats.depth = @max(stats.depth, stack.items.len);
                stats.count += 1;
            }
            return stats;
        }

        /// Number of descendants, excluding the root.
        pub fn countAllChildren(self: *const Self, root: LayoutId) !usize {
            return (try self.walk(root, null)).count;
        }

        /// Maximum depth including the root itself.
        pub fn maxDepth(self: *const Self, root: LayoutId) !usize {
            return (try self.walk(root, null)).depth;
        }

        /// Diagnostic edges in depth-first order. Free with the engine allocator.
        pub fn getEdges(self: *const Self, root: LayoutId) ![]Edge {
            var edges: std.ArrayList(Edge) = .empty;
            errdefer edges.deinit(self.allocator);
            _ = try self.walk(root, &edges);
            return edges.toOwnedSlice(self.allocator);
        }
    };
}

test "request, compute, inspect and release a root" {
    var engine = TaffyLayoutEngine.init(std.testing.allocator);
    defer engine.deinit();
    const id = try engine.requestLayout(1, .{}, px(16), 1, &.{});
    try engine.stretchAutoSizeToFill(id, .init(px(200), px(100)), 1);
    try engine.computeLayout(id, AvailableSpace.minSize(), 1, {});
    try std.testing.expectEqual(Size(Pixels).init(px(200), px(100)), (try engine.layoutBounds(id, 1)).size);
    engine.clear();
    engine.clearDropping(&.{1});
    try std.testing.expectEqual(1, engine.nodeCount());
    engine.clear();
    try std.testing.expectEqual(0, engine.nodeCount());
}

test "a measured leaf in a flex parent" {
    const Callback = struct {
        fn same(key: *u32, old: *u32) bool {
            return key.* == old.*;
        }
        fn measure(key: *const u32, _: KnownDimensions, _: Constraints, final: bool, count: *usize) LeafMeasurement {
            if (final) count.* += 1;
            return .{ .size = .init(px(@floatFromInt(key.*)), px(15)), .first_baseline = px(8) };
        }
    };
    var engine = LayoutEngine(*usize).init(std.testing.allocator);
    defer engine.deinit();
    var count: usize = 0;
    const id = try engine.requestKeyedMeasure(1, .{}, px(16), 1, @as(u32, 30), Callback.same, Callback.measure);
    const parent = try engine.requestLayout(2, .{ .display = .flex }, px(16), 1, &.{id});
    try engine.computeLayout(parent, AvailableSpace.maxSize(), 1, &count);
    try std.testing.expect(count > 0);
    try std.testing.expectEqual(Size(Pixels).init(px(30), px(15)), (try engine.layoutBounds(id, 1)).size);
}
