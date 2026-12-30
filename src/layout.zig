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
const Style = @import("style.zig").Style;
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

// A fieldless record projects to the layout defaults. For measured leaves
// like labels the caller always requests this exact style, even when the
// inherited text style or the measurement key changes.
const DefaultStyle = struct {};

// Cache the common request shapes without retaining any pointer into
// Zafi's relocatable node array. Every edit that can steal a child from
// another parent advances the engine-wide edge epoch. Measurement boxes
// themselves stay pinned until the engine clears or replaces the context.
const SmallRequest = union(enum) {
    empty,
    measured: *anyopaque,
    one: LayoutId,
    two: [2]LayoutId,
    // An independent root can reuse the space occupied by a pair of
    // children. Its edges and context are checked against Zafi directly.
    root: Constraints,

    comptime {
        std.debug.assert(@sizeOf(Constraints) <= @sizeOf([2]LayoutId));
    }

    inline fn matches(self: *const SmallRequest, children: []const LayoutId) bool {
        return switch (self.*) {
            .root => false,
            .empty, .measured => children.len == 0,
            .one => |child| children.len == 1 and children[0] == child,
            .two => |pair| children.len == 2 and children[0] == pair[0] and children[1] == pair[1],
        };
    }
};

const CachedNode = struct {
    id: ?LayoutId = null,
    style: styles.Snapshot = undefined,
    rem_size: Pixels = undefined,
    scale_factor: f32 = undefined,
    templates: ?*styles.GridTemplates = null,
    frame: u64 = 0,
    stretched: bool = false,
    default_style: bool = false,
    request_epoch: u64 = 0,
    request: SmallRequest = .empty,
    absolute_epoch: u64 = 0,
    absolute: AbsoluteLayout = undefined,

    fn matches(self: *const CachedNode, style: anytype, rem_size: Pixels, scale_factor: f32) bool {
        if (self.stretched or self.scale_factor != scale_factor or !self.rem_size.eql(rem_size)) return false;
        if (@TypeOf(style) == DefaultStyle) return self.default_style;
        return self.style.matches(style);
    }

    inline fn forgetRoot(self: *CachedNode) void {
        if (self.request == .root) self.request = .empty;
    }

    fn releaseTemplates(self: *CachedNode, allocator: Allocator) void {
        if (self.templates) |templates| allocator.destroy(templates);
        self.templates = null;
    }
};

// Match the complete converted style without rebuilding a second Style
// from the tree. StoredStyle.get reads defaults for omitted grid storage.
// Keep slice identity, float equality and every field of the old comparison.
fn matchesStoredStyle(stored: *const z.style.StoredStyle, next: *const z.Style) bool {
    @setEvalBranchQuota(10000);
    inline for (@typeInfo(z.Style).@"struct".field_names) |name| {
        const field = @field(z.style.view.Field, name);
        if (!std.meta.eql(stored.get(field), @field(next.*, name))) return false;
    }
    return true;
}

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
        // Consecutive anonymous siblings share a scope. Keep its index
        // across map growth and forget it before any swap-removal.
        last_scope: ?usize = null,
        requested_scopes: std.ArrayList(PathHash) = .empty,
        nodes: std.ArrayList(CachedNode) = .empty,
        free_nodes: std.ArrayList(LayoutId) = .empty,
        scratch: std.ArrayList(LayoutId) = .empty,
        frame: u64 = 1,
        absolute_epoch: u64 = 1,
        edge_epoch: u64 = 1,
        last_pass: ?RootPass = null,
        scale_factor: ?f32 = null,
        pass: ?*M.Pass = null,
        computing: bool = false,

        // Reuse only a complete, successful, independent root pass. Zafi
        // propagates style, context and measurement invalidation to the root.
        const RootPass = struct {
            root: LayoutId,
            constraints: Constraints,
            scale: f32,

            fn sameAxis(a: AvailableSpace, b: AvailableSpace) bool {
                return switch (a) {
                    .definite => |p| b == .definite and std.math.isFinite(p.value) and
                        @as(u32, @bitCast(p.value)) == @as(u32, @bitCast(b.definite.value)),
                    .min_content => b == .min_content,
                    .max_content => b == .max_content,
                };
            }

            fn matches(self: RootPass, id: LayoutId, constraints: Constraints, scale: f32) bool {
                return self.root == id and self.scale == scale and scale > 0 and std.math.isFinite(scale) and
                    sameAxis(self.constraints.width, constraints.width) and sameAxis(self.constraints.height, constraints.height);
            }
        };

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
            self.last_scope = null;
            self.scopes.clearRetainingCapacity();
            self.nodes.clearRetainingCapacity();
            self.free_nodes.clearRetainingCapacity();
            self.requested_scopes.clearRetainingCapacity();
            self.frame = 1;
            self.absolute_epoch = 1;
            self.edge_epoch = 1;
            self.last_pass = null;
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

        fn setContext(self: *Self, id: LayoutId, header: ?*M.Header) void {
            self.tree.set_node_context(id, header) catch unreachable;
            self.nodeFor(id).request_epoch = 0;
        }

        fn edgesChanged(self: *Self) void {
            self.edge_epoch += 1;
            self.last_pass = null;
            self.absolute_epoch += 1;
        }

        fn setChildren(self: *Self, id: LayoutId, children: []const LayoutId) !void {
            try self.tree.set_children(id, children);
            // An independent root can now be positioned by its parent.
            // Invalidate even if it is detached again before its next pass.
            // Read the committed edges: children can alias the old array.
            for (self.tree.children(id) catch unreachable) |child| self.nodeFor(child).forgetRoot();
            self.edgesChanged();
        }

        fn detach(self: *Self, parent: LayoutId, child: LayoutId) !void {
            _ = try self.tree.remove_child(parent, child);
            self.edgesChanged();
        }

        fn dropContext(self: *Self, id: LayoutId) void {
            if (self.contextOf(id)) |header| {
                self.setContext(id, null);
                header.destroy(header, self.allocator);
            }
        }

        /// Request in postorder. Children can move from another parent.
        /// The ordinal within a scope selects a possible cached node.
        pub fn requestLayout(self: *Self, scope: PathHash, style: LayoutStyle, rem_size: Pixels, scale_factor: f32, children: []const LayoutId) !LayoutId {
            return self.requestContainer(scope, &style, rem_size, scale_factor, children);
        }

        /// As requestLayout, borrowing a resolved GPUI style. Cache hits
        /// compare the layout fields in place. Only a new or changed node
        /// needs a layout snapshot, and no paint data or pointers are kept.
        pub fn requestStyledLayout(self: *Self, scope: PathHash, style: *const Style, rem_size: Pixels, scale_factor: f32, children: []const LayoutId) !LayoutId {
            return self.requestContainer(scope, style, rem_size, scale_factor, children);
        }

        pub fn requestDefaultBoxLayout(self: *Self, scope: PathHash, style: *const LayoutStyle.DefaultBox, rem_size: Pixels, scale_factor: f32, children: []const LayoutId) !LayoutId {
            return self.requestContainer(scope, style, rem_size, scale_factor, children);
        }

        fn requestContainer(self: *Self, scope: PathHash, style: anytype, rem_size: Pixels, scale_factor: f32, children: []const LayoutId) !LayoutId {
            const pending = try self.nextRequest(scope, children);
            const id = try self.acquireNode(&pending, scope, style, rem_size, scale_factor, children);
            if (pending.previous) |header| {
                self.setContext(id, null);
                header.destroy(header, self.allocator);
            }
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

        /// As requestKeyedMeasure for a leaf with no layout overrides.
        /// Content, scale and constraints still determine measurement reuse.
        pub fn requestDefaultKeyedMeasure(self: *Self, scope: PathHash, rem_size: Pixels, scale_factor: f32, key: anytype, reuse: anytype, measure: anytype) !LayoutId {
            return self.requestMeasure(false, scope, DefaultStyle{}, rem_size, scale_factor, key, reuse, measure);
        }

        /// As requestKeyedMeasure, borrowing a resolved style as in requestStyledLayout.
        pub fn requestStyledKeyedMeasure(self: *Self, scope: PathHash, style: *const Style, rem_size: Pixels, scale_factor: f32, key: anytype, reuse: anytype, measure: anytype) !LayoutId {
            return self.requestMeasure(false, scope, style, rem_size, scale_factor, key, reuse, measure);
        }

        /// A simple callback takes (KnownDimensions, Constraints, Context)
        /// and returns Size(Pixels), optionally in an error union. Always
        /// remeasure on the next request.
        pub fn requestMeasuredLayout(self: *Self, scope: PathHash, style: LayoutStyle, rem_size: Pixels, scale_factor: f32, measure: anytype) !LayoutId {
            return self.requestMeasure(true, scope, &style, rem_size, scale_factor, {}, neverReuse, measure);
        }

        /// As requestMeasuredLayout, borrowing a resolved style as in requestStyledLayout.
        pub fn requestStyledMeasuredLayout(self: *Self, scope: PathHash, style: *const Style, rem_size: Pixels, scale_factor: f32, measure: anytype) !LayoutId {
            return self.requestMeasure(true, scope, style, rem_size, scale_factor, {}, neverReuse, measure);
        }

        /// As requestMeasuredLayout, with reuse based on key equality. Byte
        /// slice keys compare by content. Define Key.eql for custom equality.
        pub fn requestKeyedMeasuredLayout(self: *Self, scope: PathHash, style: LayoutStyle, rem_size: Pixels, scale_factor: f32, key: anytype, measure: anytype) !LayoutId {
            return self.requestMeasure(true, scope, &style, rem_size, scale_factor, key, keysEqual, measure);
        }

        /// As requestKeyedMeasuredLayout, borrowing a resolved style as in requestStyledLayout.
        pub fn requestStyledKeyedMeasuredLayout(self: *Self, scope: PathHash, style: *const Style, rem_size: Pixels, scale_factor: f32, key: anytype, measure: anytype) !LayoutId {
            return self.requestMeasure(true, scope, style, rem_size, scale_factor, key, keysEqual, measure);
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

        fn requestMeasure(self: *Self, comptime simple: bool, scope: PathHash, style: anytype, rem_size: Pixels, scale_factor: f32, key: anytype, reuse: anytype, measure: anytype) !LayoutId {
            const pending = try self.nextRequest(scope, &.{});
            const K = switch (@typeInfo(@TypeOf(key))) {
                .comptime_int => isize,
                .comptime_float => f64,
                else => @TypeOf(key),
            };
            const Box = M.Box(K, @TypeOf(measure), simple);
            // Reserve a replacement before committing the request. In steady
            // state even a different key reuses the same allocation.
            if (pending.previous) |header| {
                if (Box.cast(header)) |box| {
                    const id = try self.acquireNode(&pending, scope, style, rem_size, scale_factor, &.{});
                    if (!box.replace(self.allocator, key, reuse, measure)) self.tree.mark_dirty(id);
                    return id;
                }
            }
            if (self.pass == null) self.pass = try self.allocator.create(M.Pass);
            const box = try self.allocator.create(Box);
            errdefer self.allocator.destroy(box);
            const id = try self.acquireNode(&pending, scope, style, rem_size, scale_factor, &.{});
            box.* = .init(self.pass.?, key, measure);
            self.setContext(id, &box.header);
            if (pending.previous) |header| header.destroy(header, self.allocator);
            return id;
        }

        // Requests within one scope dominate a retained frame. Keep that
        // lookup and the Pending record local to the requesting call, and
        // leave full map probes and structural edits out of this path.
        inline fn lookupScope(self: *Self, hash: PathHash) ?*LayoutScope {
            if (self.last_scope) |i| {
                if (self.scopes.keys()[i] == hash) return &self.scopes.values()[i];
            }
            return self.findScope(hash);
        }

        noinline fn findScope(self: *Self, hash: PathHash) ?*LayoutScope {
            const index = self.scopes.getIndex(hash) orelse return null;
            self.last_scope = index;
            return &self.scopes.values()[index];
        }

        // Inspect a request once, before any allocation or change to the
        // ordinal. The scope pointer stays valid until acquireNode returns:
        // that function grows the map only when the pointer is null.
        const Pending = struct {
            scope: ?*LayoutScope,
            ordinal: usize = 0,
            cached: ?LayoutId = null,
            previous: ?*M.Header = null,
            replace_children: bool = false,
        };

        noinline fn validateChildren(self: *Self, children: []const LayoutId) !void {
            for (children) |child| self.checkLive(child) catch return error.InvalidChildNode;
        }

        inline fn nextRequest(self: *Self, hash: PathHash, children: []const LayoutId) !Pending {
            if (self.computing) return error.LayoutInProgress;
            var pending = Pending{ .scope = self.lookupScope(hash) };
            if (pending.scope) |scope| {
                if (scope.frame == self.frame) pending.ordinal = scope.requested;
                if (pending.ordinal < scope.len) {
                    const id = scope.at(pending.ordinal);
                    const node = self.nodeFor(id);
                    pending.cached = id;
                    if (node.request_epoch == self.edge_epoch and node.request.matches(children)) {
                        if (node.request == .measured) pending.previous = M.Header.fromPtr(node.request.measured);
                        return pending;
                    }
                    const data = self.tree.raw_node_const(id) orelse return error.InvalidParentNode;
                    if (data.has_context) pending.previous = M.Header.fromPtr(data.context);
                    // Compare against current Zafi edges, since other parents
                    // can claim a child earlier in this frame. Every retained
                    // edge is live: eviction detaches pooled nodes first.
                    const old = data.children.slice();
                    if (old.len == children.len and switch (children.len) {
                        0 => true,
                        1 => old[0] == children[0],
                        else => std.mem.eql(LayoutId, old, children),
                    }) {
                        if (children.len <= 2 and node.request != .root) {
                            node.request = switch (children.len) {
                                0 => if (pending.previous) |header| .{ .measured = header } else .empty,
                                1 => .{ .one = children[0] },
                                2 => .{ .two = children[0..2].* },
                                else => unreachable,
                            };
                            node.request_epoch = self.edge_epoch;
                        }
                        return pending;
                    }
                }
            }
            try self.validateChildren(children);
            pending.replace_children = true;
            return pending;
        }

        inline fn acquireNode(self: *Self, pending: *const Pending, hash: PathHash, style: anytype, rem_size: Pixels, scale_factor: f32, children: []const LayoutId) !LayoutId {
            const first = pending.ordinal == 0;
            if (first) try self.requested_scopes.ensureUnusedCapacity(self.allocator, 1);
            const id = pending.cached orelse return self.appendNode(pending, hash, style, rem_size, scale_factor, children);
            const node = self.nodeFor(id);
            std.debug.assert(node.frame != self.frame);
            if (!node.matches(style, rem_size, scale_factor)) {
                try self.updateStyle(node, id, style, rem_size, scale_factor, children, pending.replace_children);
                // replaceStyle resets the entire snapshot, including this
                // provenance bit, before a new source can claim the slot.
                if (@TypeOf(style) == DefaultStyle) node.default_style = true;
            } else if (pending.replace_children) {
                try self.setChildren(id, children);
            }
            self.finishRequest(pending.scope.?, pending.ordinal, hash, id);
            return id;
        }

        fn finishRequest(self: *Self, scope: *LayoutScope, ordinal: usize, hash: PathHash, id: LayoutId) void {
            if (ordinal == 0) {
                self.requested_scopes.appendAssumeCapacity(hash);
                scope.frame = self.frame;
            }
            scope.requested = ordinal + 1;
            self.nodeFor(id).frame = self.frame;
        }

        noinline fn appendNode(self: *Self, pending: *const Pending, hash: PathHash, style: anytype, rem_size: Pixels, scale_factor: f32, children: []const LayoutId) !LayoutId {
            const scope = pending.scope orelse blk: {
                try self.scopes.putNoClobber(self.allocator, hash, .{});
                const index = self.scopes.count() - 1;
                self.last_scope = index;
                break :blk &self.scopes.values()[index];
            };
            errdefer if (pending.scope == null) {
                scope.extra.deinit(self.allocator);
                self.scopes.swapRemoveAt(self.scopes.count() - 1);
                self.last_scope = null;
            };
            try scope.reserve(self.allocator);
            const projected = LayoutStyle.fromStyle(style);
            const id = if (self.free_nodes.last()) |id| blk: {
                // A pooled slot has already dropped its children and context.
                try self.replaceStyle(self.nodeFor(id), id, &projected, rem_size, scale_factor, children, true, children.len != 0);
                _ = self.free_nodes.pop();
                break :blk id;
            } else try self.createNode(&projected, rem_size, scale_factor, children);
            if (@TypeOf(style) == DefaultStyle) self.nodeFor(id).default_style = true;
            scope.append(id);
            self.finishRequest(scope, pending.ordinal, hash, id);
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
            if (children.len != 0) try self.setChildren(id, children);
            self.nodes.items[z.tree.node.indexOf(id)] = .{
                .id = id,
                .style = .init(style),
                .rem_size = rem_size,
                .scale_factor = scale_factor,
                .templates = templates,
            };
            return id;
        }

        // A full LayoutStyle temporary is needed only on a miss.
        noinline fn updateStyle(self: *Self, node: *CachedNode, id: LayoutId, style: anytype, rem_size: Pixels, scale_factor: f32, children: []const LayoutId, replace_children: bool) !void {
            if (@TypeOf(style) == *const LayoutStyle or @TypeOf(style) == *LayoutStyle)
                return self.replaceStyle(node, id, style, rem_size, scale_factor, children, false, replace_children);
            return self.replaceStyle(node, id, &LayoutStyle.fromStyle(style), rem_size, scale_factor, children, false, replace_children);
        }

        noinline fn replaceStyle(self: *Self, node: *CachedNode, id: LayoutId, style: *const LayoutStyle, rem_size: Pixels, scale_factor: f32, children: []const LayoutId, recycled: bool, replace_children: bool) !void {
            const same_grid = std.meta.eql(style.grid_rows, node.style.fields.grid_rows) and std.meta.eql(style.grid_cols, node.style.fields.grid_cols);
            const templates = if (same_grid) node.templates else try self.makeTemplates(style);
            errdefer if (!same_grid) {
                if (templates) |t| self.allocator.destroy(t);
            };
            const resolved = style.toZafi(rem_size, scale_factor, templates);
            // Identical templates always share storage, making slice identity
            // sufficient for the converted-style comparison.
            const previous = self.tree.raw_node_const(id) orelse return error.InvalidInputNode;
            const replace_style = recycled or node.scale_factor != scale_factor or !matchesStoredStyle(&previous.style, &resolved);
            if (replace_style and replace_children and (style.hasTemplates() or style.grid_location != null)) {
                // Both edits can allocate. Stage the grid style before changing
                // any edges, then transfer ownership in one infallible step.
                var staged = try z.style.StoredStyle.init(self.allocator, resolved);
                errdefer staged.deinit(self.allocator);
                try self.setChildren(id, children);
                const raw = self.tree.raw_node(id).?;
                raw.style.deinit(self.allocator);
                raw.style = staged;
                // set_children already dirtied the node and its ancestors.
            } else {
                if (replace_children) try self.setChildren(id, children);
                if (replace_style) {
                    // As in Tree.set_style, copy into the stored representation
                    // and invalidate through the root. set_children has already
                    // walked that path when both edits were needed.
                    const raw = self.tree.raw_node(id).?;
                    try raw.style.set(self.allocator, &resolved);
                    if (!replace_children) self.tree.mark_dirty(id);
                }
            }
            if (!same_grid) node.releaseTemplates(self.allocator);
            node.* = .{ .id = id, .style = .init(style), .rem_size = rem_size, .scale_factor = scale_factor, .templates = templates };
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
            self.last_scope = null;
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
                // Many consecutive nodes can share one path. Requested scopes
                // already had their tails trimmed, even if also dropped.
                for (hashes, 0..) |hash, i| {
                    if (i != 0 and hashes[i - 1] == hash) continue;
                    const index = self.scopes.getIndex(hash) orelse continue;
                    if (self.scopes.values()[index].frame != self.frame) self.trimScope(index);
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
                    self.setChildren(id, &.{}) catch unreachable;
            }
            // A partially retained frame may explicitly drop just a child.
            for (self.free_nodes.items) |id| {
                if (self.tree.parent(id) catch unreachable) |parent|
                    self.detach(parent, id) catch unreachable;
            }
            // A retained frame alone does not change coordinates. Pooled
            // IDs can be reused for a new owner, including a detached root.
            if (self.free_nodes.items.len != 0) self.last_pass = null;
            self.frame += 1;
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
            const node = self.nodeFor(id);
            var independent = true;
            if (try self.tree.parent(id)) |parent| {
                if (self.nodeFor(parent).frame != self.frame) {
                    try self.detach(parent, id);
                } else {
                    // Computing an attached subtree writes positions inside
                    // its owner's previously completed pass, even if Zafi
                    // never marks that owner dirty.
                    var root = parent;
                    while (try self.tree.parent(root)) |next| root = next;
                    self.nodeFor(root).forgetRoot();
                    independent = false;
                }
            }
            if (independent) {
                // Virtual lists and overlays interleave independent roots.
                // Only the most recent pass can have a scale different from
                // the node's authored scale. Every hit still requires a
                // clean Zafi subtree and an exact match on both axes.
                const prior = if (node.request == .root)
                    RootPass{ .root = id, .constraints = node.request.root, .scale = node.scale_factor }
                else
                    self.last_pass;
                if (prior) |pass| {
                    if (pass.matches(id, available_space, scale_factor) and !(try self.tree.is_dirty(id))) {
                        self.last_pass = pass;
                        return;
                    }
                }
                node.forgetRoot();
            }
            // Clear before the fallible pass. An error, a different root,
            // or a subtree measured separately invalidates all absolute boxes.
            self.last_pass = null;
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
            if (independent) {
                self.last_pass = .{ .root = id, .constraints = available_space, .scale = scale_factor };
                if (scale_factor == node.scale_factor) {
                    node.request_epoch = 0;
                    node.request = .{ .root = available_space };
                }
            }
        }

        /// Logical bounds relative to the window. Snapping at shared absolute
        /// edges prevents gaps between adjacent fractional grid or flex cells.
        pub fn layoutBounds(self: *Self, id: LayoutId, scale_factor: f32) !Bounds(Pixels) {
            const layout = try self.absoluteLayout(id);
            if (scale_factor == 1) return layout.snapped.map(px);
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

        inline fn absoluteLayout(self: *Self, id: LayoutId) !*const AbsoluteLayout {
            if (self.computing) return error.LayoutInProgress;
            try self.checkLive(id);
            const target = self.nodeFor(id);
            if (target.absolute_epoch == self.absolute_epoch) return &target.absolute;

            // Prepaint normally walks from parent to child. Resolve that
            // one box directly, touching the stack only for a cold ancestor.
            const data = self.tree.raw_node_const(id) orelse return error.InvalidInputNode;
            const origin = if (data.parent) |parent| blk: {
                const ancestor = self.nodeFor(parent);
                if (ancestor.absolute_epoch != self.absolute_epoch)
                    return self.resolveAncestors(id, target);
                break :blk ancestor.absolute.outer_origin;
            } else Point(f32){};
            self.resolveBox(target, data, origin);
            return &target.absolute;
        }

        inline fn resolveBox(self: *Self, node: *CachedNode, data: anytype, parent: Point(f32)) void {
            const layout = if (self.tree.use_rounding) &data.final_layout else &data.unrounded_layout;
            const origin = parent.add(.init(layout.location.x, layout.location.y));
            const far = origin.add(.init(layout.size.width, layout.size.height));
            node.absolute = .{
                .outer_origin = origin,
                .snapped = .fromCorners(origin.map(roundHalfTowardZero), far.map(roundHalfTowardZero)),
            };
            node.absolute_epoch = self.absolute_epoch;
        }

        noinline fn resolveAncestors(self: *Self, id: LayoutId, target: *CachedNode) !*const AbsoluteLayout {
            // Walk iteratively so leaf-first queries on deep trees are safe.
            const stack = &self.scratch;
            stack.clearRetainingCapacity();
            var current = id;
            var origin: Point(f32) = .{};
            var data = self.tree.raw_node_const(current) orelse return error.InvalidInputNode;
            while (data.parent) |parent| {
                const ancestor = self.nodeFor(parent);
                if (ancestor.absolute_epoch == self.absolute_epoch) {
                    origin = ancestor.absolute.outer_origin;
                    break;
                }
                stack.appendAssumeCapacity(current);
                current = parent;
                data = self.tree.raw_node_const(current) orelse return error.InvalidInputNode;
            }
            while (true) {
                const node = self.nodeFor(current);
                self.resolveBox(node, data, origin);
                origin = node.absolute.outer_origin;
                current = stack.pop() orelse return &target.absolute;
                data = self.tree.raw_node_const(current).?;
            }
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

test "stored style comparison matches full conversion for mixed layouts and grid storage" {
    const t = std.testing;
    const cases = [_]LayoutStyle{
        .{},
        .{ .display = .none },
        .{ .display = .flex, .flex_basis = .from(g.relative(0.25)), .flex_shrink = 0 },
        .{ .position = .absolute, .inset = .all(.from(g.rems(0.5))) },
        .{ .padding = .all(.from(px(0.25))), .margin = .all(.auto) },
        .{ .border_widths = .all(.from(px(0.25))), .overflow = .{ .y = .scroll } },
        .{ .display = .grid, .grid_rows = .{ .repeat = 3 } },
        .{ .display = .grid, .grid_cols = .{ .repeat = 2, .min_size = .max_content } },
    };
    for (&cases) |*before| {
        const templates = GridTemplates.init(before);
        const original = before.toZafi(px(14), 1.5, &templates);
        var stored = try z.style.StoredStyle.init(t.allocator, original);
        defer stored.deinit(t.allocator);
        const expanded = stored.toStyle();
        try t.expect(matchesStoredStyle(&stored, &expanded));
        try t.expectEqual(std.meta.eql(expanded, original), matchesStoredStyle(&stored, &original));
        for (&cases) |*after| {
            const next_templates = GridTemplates.init(after);
            for ([_]f32{ 1, 1.5, 2 }) |scale| {
                const next = after.toZafi(px(14), scale, &next_templates);
                try t.expectEqual(std.meta.eql(expanded, next), matchesStoredStyle(&stored, &next));
            }
        }
    }
}
