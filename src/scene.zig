//! Paint ordering, cached replay and renderer batches. Zig rewrite under
//! Apache-2.0 of crates/gpui/src/scene.rs in zed-industries/gpui at
//! 8033604e6b36262fd4548998ff5d0091d824ff37. Instance counts follow
//! crates/gpui/src/randomized_element_tree.rs.
//!
//! Initialize one Scene per frame buffer. Insertion and replay borrow their
//! inputs and retain the resources they keep. Balance layers, call finish,
//! then walk batches over the per-kind lists. Advance animations before each
//! present. Use clear to reuse storage and deinit to release it.

const std = @import("std");
const g = @import("geometry.zig");
const paint = @import("scene/paint.zig");
const style = @import("style.zig");
const tree = @import("bounds_tree.zig");
const AtlasTextureId = @import("atlas.zig").AtlasTextureId;
const Matrix = @import("transformation.zig").TransformationMatrix;
const Allocator = std.mem.Allocator;
const Duration = std.Io.Duration;
const Rect = g.Bounds(g.ScaledPixels);
const Mask = ContentMask(g.ScaledPixels);
const BoundsTree = @import("scene/orders.zig").Orders;
pub const PrimitiveKind = tree.PrimitiveKind;
pub const ContentMask = style.ContentMask;
pub const BorderStyle = style.BorderStyle;
pub const DrawOrder = paint.DrawOrder;
pub const PaddedBool32 = paint.PaddedBool32;
pub const Quad = paint.Quad;
pub const Shadow = paint.Shadow;
pub const Underline = paint.Underline;
pub const SpriteAnimationId = paint.SpriteAnimationId;
pub const SpriteAnimation = paint.SpriteAnimation;
pub const MonochromeSprite = paint.MonochromeSprite;
pub const SubpixelSprite = paint.SubpixelSprite;
pub const PolychromeSprite = paint.PolychromeSprite;
pub const ImageBuffer = paint.ImageBuffer;
pub const PaintSurface = paint.PaintSurface;
pub const HitboxId = paint.HitboxId;
pub const NativeViewId = paint.NativeViewId;
pub const PaintNativeView = paint.PaintNativeView;
pub const PathPaint = paint.PathPaint;
pub const PaintedPath = paint.PaintedPath;

const kinds = std.enums.values(PrimitiveKind);

fn listName(comptime kind: PrimitiveKind) []const u8 {
    return @tagName(kind) ++ "s";
}

fn isSprite(comptime kind: PrimitiveKind) bool {
    return switch (kind) {
        .monochrome_sprite, .subpixel_sprite, .polychrome_sprite => true,
        else => false,
    };
}

fn Instance(comptime kind: PrimitiveKind) type {
    return @FieldType(Primitive, @tagName(kind));
}

fn instanceKind(comptime T: type) PrimitiveKind {
    inline for (kinds) |k| {
        if (Instance(k) == T) return k;
    }
    @compileError(@typeName(T) ++ " is not a scene primitive");
}

inline fn transformedBounds(comptime kind: PrimitiveKind, p: *const Instance(kind)) Rect {
    return switch (kind) {
        // Let callers constructing untransformed glyphs fold the identity
        // check before clipping. Use the same four-corner transform otherwise.
        .monochrome_sprite, .subpixel_sprite => @call(.always_inline, Matrix.transformBounds, .{ p.transformation, p.bounds }),
        else => p.bounds,
    };
}

inline fn instanceMask(comptime kind: PrimitiveKind, p: *const Instance(kind)) Mask {
    return if (kind == .path) p.paint.content_mask else p.content_mask;
}

inline fn retainInstance(comptime kind: PrimitiveKind, p: *const Instance(kind)) Instance(kind) {
    return switch (kind) {
        .path, .surface => p.clone(),
        else => p.*,
    };
}

const Pair = @Vector(2, f32);

inline fn finiteCorners(a_end: Pair, b_end: Pair) bool {
    const ends: @Vector(4, f32) = .{ a_end[0], a_end[1], b_end[0], b_end[1] };
    return @reduce(.And, @abs(ends) < @as(@Vector(4, f32), @splat(std.math.inf(f32))));
}

inline fn rectFromAxes(first: Pair, size: Pair) Rect {
    return .init(.init(.init(first[0]), .init(first[1])), .init(.init(size[0]), .init(size[1])));
}

/// Clip and discard empty instances in one pass. Finite far corners imply
/// finite origins and sizes, so ordinary comparisons agree with ScaledPixels.
/// Preserve the subtraction in Rect.fromCorners even for a fully visible
/// primitive. A rounded far corner may give a different extent than the input.
pub inline fn visibleIntersection(bounds: Rect, mask: Rect) ?Rect {
    var clipped: Rect = undefined;
    return if (clipInto(bounds, mask, &clipped)) clipped else null;
}

inline fn clipInto(bounds: Rect, mask: Rect, out: *Rect) bool {
    const a: Pair = .{ bounds.left().value, bounds.top().value };
    const b: Pair = .{ mask.left().value, mask.top().value };
    const a_end = a + Pair{ bounds.size.width.value, bounds.size.height.value };
    const b_end = b + Pair{ mask.size.width.value, mask.size.height.value };
    if (!finiteCorners(a_end, b_end)) {
        @branchHint(.cold);
        out.* = exceptionalIntersection(bounds, mask) orelse return false;
        return true;
    }
    const first = @select(f32, a > b, a, b);
    const last = @select(f32, a_end <= b_end, a_end, b_end);
    const size = last - first;
    if (@reduce(.Or, size <= @as(Pair, @splat(0)))) return false;
    out.* = rectFromAxes(first, size);
    return true;
}

/// Preserve total ordering of NaNs, including their signs and payloads.
noinline fn exceptionalIntersection(bounds: Rect, mask: Rect) ?Rect {
    @branchHint(.cold);
    const clipped = bounds.intersect(mask);
    return if (clipped.isEmpty()) null else clipped;
}

/// The depth step is an exactly representable power of two. Beyond 24
/// bits adjacent quad indices can no longer have distinct f32 depths.
pub fn quadDepthScale(quad_count: usize) f32 {
    const count: u32 = @intCast(@min(quad_count, (1 << 24) - 1));
    return 1.0 / @as(f32, @floatFromInt(std.math.ceilPowerOfTwoAssert(u32, count + 1)));
}

/// Greater depths are closer. Widen before adding the one-based offset.
pub fn quadDepth(quad_id: u32, scale: f32) f32 {
    return @min(@as(f32, @floatFromInt(@as(u64, quad_id) + 1)) * scale, 1.0);
}

/// A tagged instance. Only paths and surfaces have resources to retain.
pub const Primitive = union(PrimitiveKind) {
    shadow: Shadow,
    quad: Quad,
    path: PaintedPath,
    underline: Underline,
    monochrome_sprite: MonochromeSprite,
    subpixel_sprite: SubpixelSprite,
    polychrome_sprite: PolychromeSprite,
    surface: PaintSurface,
    native_view: PaintNativeView,

    /// Wrap a concrete value without retaining. Ownership follows the input.
    pub fn from(value: anytype) Primitive {
        const T = @TypeOf(value);
        if (T == Primitive) return value;
        if (@typeInfo(T) == .pointer) return from(value.*);
        const k = comptime instanceKind(T);
        return @unionInit(Primitive, @tagName(k), value);
    }

    pub fn clone(self: *const Primitive) Primitive {
        return switch (self.*) {
            .path => |p| .{ .path = p.clone() },
            .surface => |s| .{ .surface = s.clone() },
            else => self.*,
        };
    }

    pub fn deinit(self: *Primitive) void {
        switch (self.*) {
            .path => |*p| p.deinit(),
            .surface => |*s| s.deinit(),
            else => {},
        }
        self.* = undefined;
    }

    pub fn kind(self: *const Primitive) PrimitiveKind {
        return std.meta.activeTag(self.*);
    }

    pub fn bounds(self: *const Primitive) Rect {
        return switch (self.*) {
            inline else => |*p| p.bounds,
        };
    }

    pub fn contentMask(self: *const Primitive) Mask {
        return switch (self.*) {
            inline else => |*p, k| instanceMask(k, p),
        };
    }

    pub fn transformation(self: *const Primitive) Matrix {
        return switch (self.*) {
            .monochrome_sprite => |*p| p.transformation,
            .subpixel_sprite => |*p| p.transformation,
            else => .unit(),
        };
    }

    /// Transform the complete rectangle before applying the window clip.
    pub fn clippedBounds(self: *const Primitive) Rect {
        return switch (self.*) {
            inline else => |*p, k| transformedBounds(k, p).intersect(instanceMask(k, p).bounds),
        };
    }
};

/// Precomputed bounds for a flat layer of visible, non-native instances.
pub const FlatLayerHeader = struct {
    bounds: Rect,
    max_kind: PrimitiveKind,
    max_shared_kind: PrimitiveKind,
    len: u32,
};

/// Child is a copyable ID into the caller's cached frame records. Owning
/// operations release their primitive with deinit. Replay only borrows.
pub fn PaintOperation(comptime Child: type) type {
    return union(enum) {
        const Self = @This();

        primitive: Primitive,
        animated_sprite: struct { sprite: MonochromeSprite, animation: SpriteAnimation },
        start_layer,
        flat_layer: FlatLayerHeader,
        end_layer,
        child: Child,

        pub fn clone(self: *const Self) Self {
            return switch (self.*) {
                .primitive => |*p| .{ .primitive = p.clone() },
                else => self.*,
            };
        }

        pub fn deinit(self: *Self) void {
            if (self.* == .primitive) self.primitive.deinit();
            self.* = undefined;
        }
    };
}

const Summary = struct {
    bounds: Rect = .{},
    max_kind: PrimitiveKind = .shadow,
    max_shared_kind: PrimitiveKind = .native_view,

    inline fn include(self: *Summary, kind: PrimitiveKind, clipped: Rect) void {
        joinVisible(&self.bounds, clipped);
        self.includeKind(kind);
    }

    inline fn includeKind(self: *Summary, kind: PrimitiveKind) void {
        self.max_kind = self.max_kind.max(kind);
        self.max_shared_kind = self.max_shared_kind.min(kind.maxSharedKind());
    }
};

/// A layer only includes visible rectangles. Compare both axes together on
/// finite inputs, retaining the tie choices and per-join rounding of Rect.join.
/// Write each result directly to the running bounds so the next primitive
/// does not depend on a temporary rectangle at a branch merge.
inline fn joinVisible(bounds: *Rect, clipped: Rect) void {
    std.debug.assert(!clipped.isEmpty());
    const extent: Pair = .{ bounds.size.width.value, bounds.size.height.value };
    if (@reduce(.Or, extent <= @as(Pair, @splat(0)))) {
        bounds.* = clipped;
        return;
    }
    const a: Pair = .{ bounds.left().value, bounds.top().value };
    const b: Pair = .{ clipped.left().value, clipped.top().value };
    const a_end = a + extent;
    const b_end = b + Pair{ clipped.size.width.value, clipped.size.height.value };
    if (!finiteCorners(a_end, b_end)) {
        @branchHint(.cold);
        bounds.* = bounds.join(clipped);
        return;
    }
    const first = @select(f32, a <= b, a, b);
    const last = @select(f32, a_end > b_end, a_end, b_end);
    bounds.* = rectFromAxes(first, last - first);
}

/// A recording-time layer. Invalidate it before recording a nested layer,
/// an animated sprite or a child. A native view invalidates it automatically.
pub const OpenLayer = struct {
    start_ix: usize,
    summary: Summary = .{},
    len: u32 = 0,
    flat: bool = true,

    pub fn init(start_ix: usize) OpenLayer {
        return .{ .start_ix = start_ix };
    }

    pub fn invalidate(self: *OpenLayer) void {
        self.flat = false;
    }

    /// Call once per recorded primitive, after discarding clipped instances.
    pub fn recordPrimitive(self: *OpenLayer, primitive: *const Primitive, clipped_bounds: Rect) void {
        if (!self.flat) return;
        const kind = primitive.kind();
        if (kind == .native_view or self.len == std.math.maxInt(u32) or clipped_bounds.isEmpty()) {
            return self.invalidate();
        }
        self.summary.include(kind, clipped_bounds);
        self.len += 1;
    }

    /// Replace the start marker in constant time, keeping the matching end.
    pub fn finish(self: OpenLayer, operations: anytype) void {
        if (!self.flat) return;
        std.debug.assert(operations[self.start_ix] == .start_layer);
        operations[self.start_ix] = .{ .flat_layer = .{
            .bounds = self.summary.bounds,
            .max_kind = self.summary.max_kind,
            .max_shared_kind = self.summary.max_shared_kind,
            .len = self.len,
        } };
    }
};

/// Counts of stored instances, excluding pending layers and commands.
pub const PrimitiveCounts = struct {
    quads: usize = 0,
    shadows: usize = 0,
    paths: usize = 0,
    underlines: usize = 0,
    monochrome_sprites: usize = 0,
    subpixel_sprites: usize = 0,
    polychrome_sprites: usize = 0,
    surfaces: usize = 0,
    native_views: usize = 0,

    pub fn total(self: PrimitiveCounts) usize {
        var count: usize = 0;
        inline for (kinds) |k| count += @field(self, listName(k));
        return count;
    }
};

// Children must wait for the rest of their parent. Native views split a
// layer in paint order. Index chains preserve both across gaps in recording.
const Pending = struct {
    primitive: Primitive,
    next: ?usize = null,
};

const Layer = struct {
    first: ?usize = null,
    last: usize = undefined,
    summary: Summary = .{},
    has_native_view: bool = false,
};

const Placement = struct { id: NativeViewId, hitbox_id: HitboxId };

/// A frame's retained primitives and the working storage for ordering them.
/// Treat all instance lists as read-only outside the scene.
pub const Scene = struct {
    allocator: Allocator,
    primitive_bounds: BoundsTree,
    layer_primitives: std.ArrayList(Pending) = .empty,
    layer_stack: std.ArrayList(usize) = .empty,
    layers: std.ArrayList(Layer) = .empty,
    /// The first part of the outermost layer always draws first. Its values
    /// live just past each output list's visible end until the tree commits.
    staged_counts: PrimitiveCounts = .{},
    /// Bitmask of primitive kinds with non-zero entries in staged_counts.
    staged_mask: u16 = 0,
    /// Additional slots reserved for the index chains.
    pending_counts: PrimitiveCounts = .{},
    native_view_paint_order: std.ArrayList(Placement) = .empty,
    shadows: std.ArrayList(Shadow) = .empty,
    quads: std.ArrayList(Quad) = .empty,
    paths: std.ArrayList(PaintedPath) = .empty,
    underlines: std.ArrayList(Underline) = .empty,
    monochrome_sprites: std.ArrayList(MonochromeSprite) = .empty,
    subpixel_sprites: std.ArrayList(SubpixelSprite) = .empty,
    polychrome_sprites: std.ArrayList(PolychromeSprite) = .empty,
    surfaces: std.ArrayList(PaintSurface) = .empty,
    native_views: std.ArrayList(PaintNativeView) = .empty,
    animations: std.ArrayList(SpriteAnimation) = .empty,
    sort_keys: std.ArrayList(SortKey) = .empty,
    /// Length known to be sorted in each list. Appending an inversion
    /// freezes the prefix until finish has successfully sorted that kind.
    sorted_prefix: [kinds.len]usize = @splat(0),

    pub const InsertError = BoundsTree.InsertError;
    pub const AnimationError = InsertError || error{TooManyAnimations};

    pub fn init(allocator: Allocator) Scene {
        return .{ .allocator = allocator, .primitive_bounds = .init(allocator) };
    }

    pub fn deinit(self: *Scene) void {
        self.clear();
        const allocator = self.allocator;
        self.primitive_bounds.deinit();
        self.layer_primitives.deinit(allocator);
        self.layer_stack.deinit(allocator);
        self.layers.deinit(allocator);
        self.native_view_paint_order.deinit(allocator);
        inline for (kinds) |k| @field(self, listName(k)).deinit(allocator);
        self.animations.deinit(allocator);
        self.sort_keys.deinit(allocator);
        self.* = undefined;
    }

    /// Discard an entire frame, including unfinished layers, retaining capacity.
    pub fn clear(self: *Scene) void {
        for (self.layers.items) |layer| {
            var cursor = layer.first;
            while (cursor) |ix| {
                const item = &self.layer_primitives.items[ix];
                item.primitive.deinit();
                cursor = item.next;
            }
        }
        self.layer_primitives.clearRetainingCapacity();
        self.layer_stack.clearRetainingCapacity();
        self.layers.clearRetainingCapacity();
        self.pending_counts = .{};
        // Include initialized tails in the release loops below.
        self.paths.items.len += self.staged_counts.paths;
        self.surfaces.items.len += self.staged_counts.surfaces;
        self.staged_counts = .{};
        self.staged_mask = 0;
        self.native_view_paint_order.clearRetainingCapacity();
        self.primitive_bounds.clear();
        for (self.paths.items) |*p| p.deinit();
        for (self.surfaces.items) |*s| s.deinit();
        inline for (kinds) |k| @field(self, listName(k)).clearRetainingCapacity();
        self.animations.clearRetainingCapacity();
        self.sort_keys.clearRetainingCapacity();
        self.sorted_prefix = @splat(0);
    }

    pub fn primitiveCounts(self: *const Scene) PrimitiveCounts {
        var counts: PrimitiveCounts = .{};
        inline for (kinds) |k| @field(counts, listName(k)) = @field(self, listName(k)).items.len;
        return counts;
    }

    pub fn len(self: *const Scene) usize {
        return self.primitiveCounts().total();
    }

    /// Null means no animation. Zero requests every frame.
    pub fn animationFrameInterval(self: *const Scene) ?Duration {
        var result: ?Duration = null;
        for (self.animations.items) |*animation| {
            const interval = animation.transformation.minFrameInterval() orelse return .zero;
            if (result == null or interval.nanoseconds < result.?.nanoseconds) result = interval;
        }
        return result;
    }

    /// Apply the synchronized clock to the original color and logical center.
    /// Sprites which have not yet been located by finish are skipped.
    pub fn advanceAnimations(self: *Scene, elapsed: Duration) void {
        for (self.animations.items) |*animation| {
            if (animation.sprite_index >= self.monochrome_sprites.items.len) continue;
            const sprite = &self.monochrome_sprites.items[animation.sprite_index];
            const pose = animation.transformation.at(elapsed);
            sprite.transformation = pose.intoMatrix(animation.center, animation.scale_factor);
            sprite.color = animation.base_color.opacity(pose.alphaFactor());
        }
    }

    /// Queue a layer in opening order. Children draw above their parents.
    pub fn pushLayer(self: *Scene) Allocator.Error!void {
        try self.layer_stack.ensureUnusedCapacity(self.allocator, 1);
        try self.layers.ensureUnusedCapacity(self.allocator, 1);
        self.layer_stack.appendAssumeCapacity(self.layers.items.len);
        self.layers.appendAssumeCapacity(.{});
    }

    /// Closing the outer layer drains all queued layers in opening order.
    /// After a tree allocation failure retry popLayer or clear the frame.
    pub fn popLayer(self: *Scene) InsertError!void {
        if (self.layer_stack.items.len == 0) return;
        if (self.layer_stack.items.len == 1) {
            if (self.staged_mask != 0) try self.commitStaged(self.layers.items[0].summary);
            for (self.layers.items) |*layer| {
                while (layer.first != null) try self.insertLayerPart(layer);
            }
            self.layers.clearRetainingCapacity();
            self.layer_primitives.clearRetainingCapacity();
            self.pending_counts = .{};
        }
        _ = self.layer_stack.pop();
    }

    /// Publish the staged ranges in place. A failed tree insert leaves them
    /// hidden and owned by the layer. A retry after a later failure skips them.
    fn commitStaged(self: *Scene, summary: Summary) InsertError!void {
        const order = try self.primitive_bounds.insert(summary.bounds, summary.max_kind, summary.max_shared_kind);
        const mask = self.staged_mask;
        inline for (kinds) |k| {
            if ((mask & (@as(u16, 1) << @backingInt(k))) != 0) {
                const count = @field(self.staged_counts, listName(k));
                const list = &@field(self, listName(k));
                const start = list.items.len;
                list.items.len += count;
                const prefix = &self.sorted_prefix[@backingInt(k)];
                const slice = list.items[start..];
                if (comptime !isSprite(k)) {
                    for (slice) |*p| p.order = order;
                    if (prefix.* == start and (start == 0 or list.items[start - 1].order <= order)) {
                        prefix.* = start + count;
                    }
                } else {
                    // A first inversion freezes the prefix. Beyond it only
                    // stamp the order, without reading any more textures.
                    var pos = start;
                    if (prefix.* == start and (start == 0 or list.items[start - 1].order <= order)) {
                        var texture = if (start != 0 and list.items[start - 1].order == order)
                            list.items[start - 1].tile.texture_id.index
                        else
                            @as(u32, 0);
                        while (pos < list.items.len) : (pos += 1) {
                            const item = &list.items[pos];
                            const next = item.tile.texture_id.index;
                            if (next < texture) break;
                            item.order = order;
                            texture = next;
                        }
                        prefix.* = pos;
                    }
                    for (list.items[pos..]) |*p| p.order = order;
                }
            }
        }
        self.staged_counts = .{};
        self.staged_mask = 0;
    }

    /// A native view erases everything below it. Insert it alone, with
    /// separately ordered groups before and after, even across child gaps.
    fn insertLayerPart(self: *Scene, layer: *Layer) InsertError!void {
        var summary = layer.summary;
        var end: ?usize = null;
        if (layer.has_native_view) {
            summary = .{};
            end = layer.first;
            while (end) |ix| {
                const item = &self.layer_primitives.items[ix];
                const kind = item.primitive.kind();
                if (kind == .native_view and ix != layer.first.?) break;
                summary.include(kind, item.primitive.clippedBounds());
                end = item.next;
                if (kind == .native_view) break;
            }
        }
        const order = try self.primitive_bounds.insert(summary.bounds, summary.max_kind, summary.max_shared_kind);
        // Output capacity was reserved when queuing. Once the tree changes,
        // draining this whole part and transferring its ownership cannot fail.
        while (layer.first != end) {
            const item = &self.layer_primitives.items[layer.first.?];
            self.pushOwned(item.primitive, order);
            layer.first = item.next;
        }
    }

    /// Insert a borrowed Primitive or concrete instance. A clipped instance
    /// neither affects the draw order nor retains any resources.
    pub inline fn insertPrimitive(self: *Scene, input: anytype) InsertError!void {
        const T = @TypeOf(input);
        if (@typeInfo(T) == .pointer) {
            const Child = @typeInfo(T).pointer.child;
            if (Child == Primitive or @typeInfo(Child) == .pointer) {
                _ = try self.tryInsertPrimitive(.from(input.*));
            } else {
                _ = try self.insertInstance(comptime instanceKind(Child), input);
            }
        } else if (T == Primitive) {
            _ = try self.tryInsertPrimitive(input);
        } else {
            _ = try self.insertInstance(comptime instanceKind(T), &input);
        }
    }

    /// Reports whether a borrowed primitive survived clipping.
    pub fn tryInsertPrimitive(self: *Scene, primitive: Primitive) InsertError!bool {
        return switch (primitive) {
            inline else => |*p, k| self.insertInstance(k, p),
        };
    }

    fn plainDraw(comptime kind: PrimitiveKind) bool {
        return kind == .quad or kind == .shadow or kind == .underline;
    }

    inline fn insertInstance(self: *Scene, comptime kind: PrimitiveKind, p: *const Instance(kind)) InsertError!bool {
        if (comptime plainDraw(kind)) {
            const list = &@field(self, listName(kind));
            if (self.layer_stack.items.len == 0 and list.items.len < list.capacity) {
                if (self.primitive_bounds.reuseDirect(&p.bounds, &p.content_mask.bounds, kind)) |order| {
                    self.appendInstance(kind, p, order, .borrow);
                    return true;
                }
            }
        }
        var clipped: Rect = undefined;
        if (!clipInto(transformedBounds(kind, p), instanceMask(kind, p).bounds, &clipped)) return false;
        try self.insertVisible(kind, p, clipped);
        return true;
    }

    /// Keep concrete instances typed through the final copy, including the
    /// outer layer up to its first native view.
    inline fn insertVisible(self: *Scene, comptime kind: PrimitiveKind, p: *const Instance(kind), clipped: Rect) InsertError!void {
        const placement: ?Placement = if (kind == .native_view) blk: {
            for (self.native_view_paint_order.items) |seen| {
                if (seen.id.eql(p.id)) break :blk null;
            }
            try self.native_view_paint_order.ensureUnusedCapacity(self.allocator, 1);
            break :blk .{ .id = p.id, .hitbox_id = p.hitbox_id };
        } else null;

        if (self.layer_stack.getLastOrNull()) |layer_ix| {
            if (comptime isSprite(kind)) {
                try self.insertInLayer(kind, p, clipped, layer_ix);
            } else {
                // Isolate the large queue and relocation path from direct
                // insertion. The input can refer to a list about to grow.
                const pending = p.*;
                try @call(.never_inline, insertInLayer, .{ self, kind, &pending, clipped, layer_ix });
            }
        } else {
            try self.insertDirect(kind, p, clipped);
        }
        if (placement) |first| self.native_view_paint_order.appendAssumeCapacity(first);
    }

    inline fn insertDirect(self: *Scene, comptime kind: PrimitiveKind, p: *const Instance(kind), clipped: Rect) InsertError!void {
        var saved: Instance(kind) = undefined;
        const source = try self.reserveInstance(kind, p, &saved, 0);
        // Both kinds are known here. Specialize the prefix comparison
        // while keeping spatial indexing on the out-of-line miss path.
        const order = if (comptime plainDraw(kind))
            try self.primitive_bounds.insertDirect(clipped, source.bounds, source.content_mask.bounds, kind)
        else
            try @call(.always_inline, BoundsTree.insert, .{
                &self.primitive_bounds, clipped, kind, kind.maxSharedKind(),
            });
        self.appendInstance(kind, source, order, .borrow);
    }

    fn insertInLayer(self: *Scene, comptime kind: PrimitiveKind, p: *const Instance(kind), clipped: Rect, layer_ix: usize) Allocator.Error!void {
        const layer = &self.layers.items[layer_ix];
        const staged = &@field(self.staged_counts, listName(kind));
        const pending = &@field(self.pending_counts, listName(kind));
        var saved: Instance(kind) = undefined;
        const source = try self.reserveInstance(kind, p, &saved, staged.* + pending.*);
        if (kind != .native_view and layer_ix == 0 and !layer.has_native_view) {
            // Grow the bounds in paint order, including interleaved kinds
            // and returns from nested layers. Each kind affects the limits
            // and membership mask only on its first staged instance.
            const index = staged.*;
            const list = &@field(self, listName(kind));
            const slot = &list.unusedCapacitySlice()[index];
            joinVisible(&layer.summary.bounds, clipped);
            if (index == 0) layer.summary.includeKind(kind);
            slot.* = retainInstance(kind, source);
            staged.* = index + 1;
            if (index == 0) self.staged_mask |= @as(u16, 1) << @backingInt(kind);
        } else {
            try self.queuePrimitive(layer, .from(source.*), clipped);
            pending.* += 1;
        }
    }

    /// Exclusive borrow for an untransformed run in the outer layer. No
    /// pointer may survive allocation, layer changes or another scene call.
    /// Commit each visible glyph separately so a later miss or allocation
    /// failure leaves exactly the same partial layer as insertPrimitive.
    pub const LayerGlyphWriter = struct {
        scene: *Scene,
        summary: *Summary,

        pub inline fn append(self: LayerGlyphWriter, glyph: *const @import("window_sprites/records.zig").Glyph) bool {
            const clipped = visibleIntersection(glyph.bounds, glyph.content_mask.bounds) orelse return true;
            return if (glyph.subpixel)
                self.put(.subpixel_sprite, glyph, clipped)
            else
                self.put(.monochrome_sprite, glyph, clipped);
        }

        inline fn put(self: LayerGlyphWriter, comptime kind: PrimitiveKind, glyph: anytype, clipped: Rect) bool {
            const name = comptime listName(kind);
            const list = &@field(self.scene, name);
            const staged = &@field(self.scene.staged_counts, name);
            const tail = list.unusedCapacitySlice();
            if (tail.len <= staged.* + @field(self.scene.pending_counts, name)) return false;
            self.summary.include(kind, clipped);
            tail[staged.*] = .{
                .bounds = glyph.bounds,
                .content_mask = glyph.content_mask,
                .color = glyph.color,
                .tile = glyph.tile,
            };
            staged.* += 1;
            self.scene.staged_mask |= @as(u16, 1) << @backingInt(kind);
            return true;
        }
    };

    pub inline fn layerGlyphWriter(self: *Scene) ?LayerGlyphWriter {
        const layer_ix = self.layer_stack.getLastOrNull() orelse return null;
        if (layer_ix != 0 or self.layers.items[0].has_native_view) return null;
        return .{ .scene = self, .summary = &self.layers.items[0].summary };
    }

    /// A caller may borrow an existing instance from this list. Snapshot it
    /// before growth can invalidate the borrow, retaining only after success.
    inline fn reserveInstance(self: *Scene, comptime kind: PrimitiveKind, p: *const Instance(kind), saved: *Instance(kind), reserved: usize) Allocator.Error!*const Instance(kind) {
        const list = &@field(self, listName(kind));
        if (list.capacity - list.items.len > reserved) return p;
        saved.* = p.*;
        try self.growInstanceList(kind);
        return saved;
    }

    /// ArrayList growth only preserves items. Include the initialized tail
    /// during relocation, restoring the visible length even on failure.
    noinline fn growInstanceList(self: *Scene, comptime kind: PrimitiveKind) Allocator.Error!void {
        const list = &@field(self, listName(kind));
        const staged = @field(self.staged_counts, listName(kind));
        const pending = @field(self.pending_counts, listName(kind));
        list.items.len += staged;
        defer list.items.len -= staged;
        try list.ensureUnusedCapacity(self.allocator, pending + 1);
    }

    fn queuePrimitive(self: *Scene, layer: *Layer, primitive: Primitive, clipped: Rect) Allocator.Error!void {
        const kind = primitive.kind();
        try self.layer_primitives.ensureUnusedCapacity(self.allocator, 1);
        layer.has_native_view = layer.has_native_view or kind == .native_view;
        // Once split, insertLayerPart computes each remaining part's summary.
        // The outer layer's summary still describes its staged prefix.
        if (!layer.has_native_view) layer.summary.include(kind, clipped);
        const ix = self.layer_primitives.items.len;
        self.layer_primitives.appendAssumeCapacity(.{ .primitive = primitive.clone() });
        if (layer.first == null) {
            layer.first = ix;
        } else {
            self.layer_primitives.items[layer.last].next = ix;
        }
        layer.last = ix;
    }

    fn pushOwned(self: *Scene, primitive: Primitive, order: DrawOrder) void {
        switch (primitive) {
            inline else => |*instance, k| self.appendInstance(k, instance, order, .transfer),
        }
    }

    /// Commit a single instance after reservation and draw-order assignment.
    /// Copy large plain instances straight to the reserved slot. Only
    /// borrowed paths and surfaces need a new resource reference.
    inline fn appendInstance(self: *Scene, comptime kind: PrimitiveKind, instance: *const Instance(kind), order: DrawOrder, comptime ownership: enum { borrow, transfer }) void {
        const list = &@field(self, listName(kind));
        const n = list.items.len;
        const p = list.addOneAssumeCapacity();
        if (ownership == .borrow and (kind == .path or kind == .surface)) {
            p.* = instance.clone();
        } else {
            p.* = instance.*;
        }
        p.order = order;
        const prefix = &self.sorted_prefix[@backingInt(kind)];
        if (prefix.* == n and (n == 0 or sortKey(kind, &list.items[n - 1]) <= sortKey(kind, p))) {
            prefix.* = n + 1;
        }
    }

    /// Only visible sprites receive an animation slot. Scene-local IDs
    /// replace any IDs from a previous replay of the same recording.
    pub fn insertAnimatedSprite(self: *Scene, sprite: MonochromeSprite, animation: SpriteAnimation) AnimationError!void {
        const clipped = visibleIntersection(transformedBounds(.monochrome_sprite, &sprite), sprite.content_mask.bounds) orelse return;
        if (self.animations.items.len >= SpriteAnimationId.NONE.value) return error.TooManyAnimations;
        var retained = animation;
        retained.base_color = sprite.color;
        try self.animations.ensureUnusedCapacity(self.allocator, 1);
        var animated = sprite;
        animated.animation.value = @intCast(self.animations.items.len);
        try self.insertVisible(.monochrome_sprite, &animated, clipped);
        self.animations.appendAssumeCapacity(retained);
    }

    /// Keep the large typed insertion switch out of the recursive child
    /// traversal. Its input is borrowed from the operation until return.
    noinline fn replayPrimitive(self: *Scene, primitive: *const Primitive) InsertError!void {
        switch (primitive.*) {
            inline else => |*p, k| _ = try self.insertInstance(k, p),
        }
    }

    /// No callbacks or allocation occur inside a flat sprite span. Write
    /// up to the next operation of another kind or the current capacity,
    /// whichever comes first. Commit the length and sorted prefix together
    /// before the next reservation, including when that reservation fails.
    inline fn replaySprites(self: *Scene, comptime kind: PrimitiveKind, ops: anytype, order: DrawOrder) Allocator.Error!usize {
        const list = &@field(self, listName(kind));
        const start = list.items.len;
        if (start == list.capacity) try list.ensureUnusedCapacity(self.allocator, 1);
        const tail = list.unusedCapacitySlice();
        const prefix = &self.sorted_prefix[@backingInt(kind)];
        var sorted = prefix.*;
        var checking = sorted == start;
        var texture: u32 = 0;
        if (checking and start != 0) {
            const prior = &list.items[start - 1];
            checking = prior.order <= order;
            if (prior.order == order) texture = prior.tile.texture_id.index;
        }

        var written: usize = 0;
        const end = @min(ops.len, tail.len);
        while (written < end) : (written += 1) {
            const op = &ops[written];
            if (op.* != .primitive or op.primitive != kind) break;
            const sprite = &@field(op.primitive, @tagName(kind));
            const dst = &tail[written];
            dst.* = sprite.*;
            dst.order = order;
            if (checking) {
                const next = sprite.tile.texture_id.index;
                checking = texture <= next;
                sorted += @intFromBool(checking);
                texture = next;
            }
        }
        std.debug.assert(written != 0);
        list.items.len = start + written;
        prefix.* = sorted;
        return written;
    }

    noinline fn replayFlat(self: *Scene, header: FlatLayerHeader, ops: anytype) !void {
        const order = try self.primitive_bounds.insert(header.bounds, header.max_kind, header.max_shared_kind);
        var i: usize = 0;
        while (i < ops.len) {
            const body = &ops[i];
            if (body.* != .primitive) return error.InvalidFlatLayer;
            switch (body.primitive) {
                .native_view => return error.InvalidFlatLayer,
                inline .monochrome_sprite, .subpixel_sprite, .polychrome_sprite => |_, k| {
                    i += try self.replaySprites(k, ops[i..], order);
                },
                inline else => |*p, k| {
                    const list = &@field(self, listName(k));
                    if (list.items.len == list.capacity) try list.ensureUnusedCapacity(self.allocator, 1);
                    self.appendInstance(k, p, order, .borrow);
                    i += 1;
                },
            }
        }
    }

    /// Replay a slice of PaintOperation(Child) in paint order. onChild takes
    /// (context, *Scene, Child) and returns void or !void. It may recursively
    /// replay another record. Errors stop replay, leaving the frame incomplete.
    /// Clear it before starting a new frame.
    pub fn replayOperations(self: *Scene, operations: anytype, context: anytype, comptime onChild: anytype) !void {
        var index: usize = 0;
        while (index < operations.len) {
            const op = &operations[index];
            index += 1;
            switch (op.*) {
                .primitive => |*primitive| try self.replayPrimitive(primitive),
                // Public operations carry the pair by value. Frame records
                // borrow it here from their smaller, owning operation.
                .animated_sprite => |a| try self.insertAnimatedSprite(a.sprite, a.animation),
                .start_layer => try self.pushLayer(),
                .end_layer => try self.popLayer(),
                .child => |child| {
                    const result = onChild(context, self, child);
                    if (@TypeOf(result) != void) try result;
                },
                .flat_layer => |header| {
                    if (self.layer_stack.items.len != 0) {
                        // The layer must wait for the rest of its parent.
                        try self.pushLayer();
                        continue;
                    }
                    if (header.len >= operations.len - index or operations[index + header.len] != .end_layer)
                        return error.InvalidFlatLayer;
                    if (header.len != 0) try self.replayFlat(header, operations[index..][0..header.len]);
                    index += @as(usize, header.len) + 1;
                },
            }
        }
    }

    /// Stable order within each kind, using texture index as the secondary
    /// sprite key. On scratch allocation failure the scene can be finished again.
    pub fn finish(self: *Scene) (Allocator.Error || error{UnbalancedLayers})!void {
        if (self.layer_stack.items.len != 0) return error.UnbalancedLayers;
        inline for (kinds) |k| {
            const items = @field(self, listName(k)).items;
            const prefix = &self.sorted_prefix[@backingInt(k)];
            if (prefix.* != items.len) {
                try sortInPlace(k, self.allocator, items, &self.sort_keys, prefix.*);
                prefix.* = items.len;
            }
        }
        self.keepFirstPaintedNativeViews();
        self.sorted_prefix[@backingInt(PrimitiveKind.native_view)] = self.native_views.items.len;
        if (self.animations.items.len != 0) {
            for (self.monochrome_sprites.items, 0..) |*sprite, index| {
                const id = sprite.animation.value;
                if (id < self.animations.items.len) self.animations.items[id].sprite_index = index;
            }
        }
    }

    fn keepFirstPaintedNativeViews(self: *Scene) void {
        if (self.native_views.items.len == self.native_view_paint_order.items.len) return;
        var kept: usize = 0;
        for (self.native_views.items) |view| {
            for (self.native_view_paint_order.items) |first| {
                if (!view.id.eql(first.id)) continue;
                if (view.hitbox_id.eql(first.hitbox_id)) {
                    self.native_views.items[kept] = view;
                    kept += 1;
                }
                break;
            }
        }
        self.native_views.items.len = kept;
    }

    /// The iterator borrows the finished scene until its last use.
    pub fn batches(self: *const Scene) BatchIterator {
        return .{ .scene = self };
    }
};

const SortKey = struct {
    key: u64,
    index: usize,

    fn less(_: void, a: SortKey, b: SortKey) bool {
        return a.key < b.key or (a.key == b.key and a.index < b.index);
    }
};

fn sortKey(comptime kind: PrimitiveKind, instance: anytype) u64 {
    const minor = if (comptime isSprite(kind)) instance.tile.texture_id.index else 0;
    return (@as(u64, instance.order) << 32) | minor;
}

/// A small range of draw orders and textures can be sorted in one stable
/// counting pass. Drop bits identical across the whole list and concatenate
/// the two remaining low fields, keeping order more significant than texture.
/// Medium-width keys (up to 16 varying bits) use an in-place two-pass 8-bit
/// LSB radix sort reusing the SortKey buffer. Wider keys fall back to the
/// full comparison with insertion index as the tie breaker.
fn orderIndices(keys: []SortKey, varying: u64) void {
    if (varying == 0) return;
    const texture_bits = 32 - @clz(@as(u32, @truncate(varying)));
    const order_bits = 32 - @clz(@as(u32, @truncate(varying >> 32)));
    const width = @as(u7, texture_bits) + order_bits;
    if (keys.len >= 32) {
        if (width <= 8) return countIndices(usize, 8, keys, varying, width, texture_bits);
        // A longer list of sprites can have a few hundred draw orders and
        // several atlas textures. Keep the denser histogram within 4 KiB
        // and visit at most four buckets per input. The last offset after
        // scattering equals keys.len and must still fit the counter type.
        if (width <= 11 and keys.len <= std.math.maxInt(u16) and
            keys.len >= @as(usize, 1) << @intCast(width - 2))
        {
            return countIndices(u16, 11, keys, varying, width, texture_bits);
        }
        if (width <= 16 and keys.len >= 64 and keys.len <= (1 << 24)) {
            return radix2Indices(keys, varying, texture_bits);
        }
    }
    std.mem.sortUnstable(SortKey, keys, {}, SortKey.less);
}

/// Stable two-pass 8-bit LSB radix sort for compacted keys up to 16 bits.
/// Stores the 16-bit bucket in the low 32 bits of SortKey.key on pass 0,
/// scatters (high_byte, source_index) into the upper 32 bits on pass 1
/// without clobbering unread low halves, then scatters final source indices
/// into SortKey.index on pass 2.
fn radix2Indices(
    keys: []SortKey,
    varying: u64,
    texture_bits: u6,
) void {
    var hist0: [256]u32 = @splat(0);
    var hist1: [256]u32 = @splat(0);
    for (keys) |*item| {
        const bits = item.key & varying;
        const bucket: u32 = @intCast(((bits >> 32) << texture_bits) | @as(u32, @truncate(bits)));
        item.key = bucket;
        hist0[bucket & 0xff] += 1;
        hist1[bucket >> 8] += 1;
    }
    const first_bucket: u32 = @truncate(keys[0].key);
    if (hist0[first_bucket & 0xff] == keys.len) {
        var start: u32 = 0;
        for (&hist1) |*offset| {
            const count = offset.*;
            offset.* = start;
            start += count;
        }
        for (keys, 0..) |item, source| {
            const offset = &hist1[@intCast(item.key >> 8)];
            keys[offset.*].index = source;
            offset.* += 1;
        }
        return;
    }
    var start0: u32 = 0;
    var start1: u32 = 0;
    for (&hist0, &hist1) |*o0, *o1| {
        const c0 = o0.*;
        o0.* = start0;
        start0 += c0;
        const c1 = o1.*;
        o1.* = start1;
        start1 += c1;
    }
    for (keys, 0..) |item, source| {
        const bucket: u32 = @truncate(item.key);
        const offset = &hist0[bucket & 0xff];
        const packed_high: u64 = (@as(u64, bucket >> 8) << 24) | @as(u64, @intCast(source));
        keys[offset.*].key |= packed_high << 32;
        offset.* += 1;
    }
    for (keys) |item| {
        const entry: u32 = @intCast(item.key >> 32);
        const offset = &hist1[entry >> 24];
        keys[offset.*].index = entry & 0xff_ffff;
        offset.* += 1;
    }
}

fn countIndices(
    comptime Index: type,
    comptime capacity_bits: comptime_int,
    keys: []SortKey,
    varying: u64,
    width: u7,
    texture_bits: u6,
) void {
    var offsets: [1 << capacity_bits]Index = undefined;
    const buckets = offsets[0 .. @as(usize, 1) << @intCast(width)];
    @memset(buckets, 0);
    for (keys) |*item| {
        const bits = item.key & varying;
        const bucket = ((bits >> 32) << texture_bits) | @as(u32, @truncate(bits));
        item.key = bucket;
        buckets[@intCast(bucket)] += 1;
    }
    var start: Index = 0;
    for (buckets) |*offset| {
        const count = offset.*;
        offset.* = start;
        start += count;
    }
    // Read keys in paint order and write only the independent index field.
    // This reuses the comparison-sort scratch without a second allocation.
    for (keys, 0..) |*item, source| {
        const offset = &buckets[@intCast(item.key)];
        keys[offset.*].index = source;
        offset.* += 1;
    }
}

/// When both the draw order and the texture share their upper 28 bits
/// across the list, the two low nibbles form an exact lexicographic key.
/// Count while reading the instances and retain only a byte per source and
/// two bytes per destination in the existing scratch. A late mismatch is
/// harmless. The generic sort overwrites all scratch before reading it.
fn sortDenseSprites(comptime kind: PrimitiveKind, instances: []Instance(kind), keys: []SortKey) bool {
    std.debug.assert(instances.len == keys.len and instances.len > 0 and instances.len <= std.math.maxInt(u16));
    const bytes = std.mem.sliceAsBytes(keys);
    const split = instances.len * @sizeOf(u16);
    const indices = @as([*]u16, @ptrCast(keys.ptr))[0..instances.len];
    const codes = bytes[split..][0..instances.len];
    var offsets: [256]u16 = @splat(0);
    const first_order = instances[0].order;
    const first_texture = instances[0].tile.texture_id.index;
    for (instances, codes) |*sprite, *code| {
        const order = sprite.order;
        const texture = sprite.tile.texture_id.index;
        if (((order ^ first_order) | (texture ^ first_texture)) >= 16) return false;
        const bucket: u8 = @truncate((order << 4) | (texture & 15));
        code.* = bucket;
        offsets[bucket] += 1;
    }
    var start: u16 = 0;
    for (&offsets) |*offset| {
        const count = offset.*;
        offset.* = start;
        start += count;
    }
    for (codes, 0..) |bucket, source| {
        const offset = &offsets[bucket];
        indices[offset.*] = @intCast(source);
        offset.* += 1;
    }
    applyPermutation(kind, instances, indices);
    return true;
}

inline fn sourceIndex(entry: anytype) if (@TypeOf(entry) == *SortKey) *usize else *u16 {
    return if (@TypeOf(entry) == *SortKey) &entry.index else entry;
}

/// Read the next index before copying the current payload. Each cycle
/// marks its slots as fixed and only needs one saved instance.
fn applyPermutation(comptime kind: PrimitiveKind, instances: []Instance(kind), indices: anytype) void {
    for (indices, 0..) |*entry, start| {
        const initial = sourceIndex(entry);
        var source: usize = initial.*;
        if (source == start) continue;
        initial.* = @intCast(start);
        const displaced = instances[start];
        var target = start;
        while (source != start) {
            const slot = sourceIndex(&indices[source]);
            const next = slot.*;
            slot.* = @intCast(source);
            instances[target] = instances[source];
            target = source;
            source = next;
        }
        instances[target] = displaced;
    }
}

/// Follow cycles to move each displaced instance just once, without
/// retaining its payload. A failed reservation leaves the list untouched.
fn sortInPlace(
    comptime kind: PrimitiveKind,
    allocator: Allocator,
    instances: []Instance(kind),
    scratch: *std.ArrayList(SortKey),
    prefix: usize,
) Allocator.Error!void {
    // Also accept lists populated directly, for which no prefix is known.
    const known = if (prefix <= instances.len) prefix else 0;
    var previous: u64 = if (known == 0) 0 else sortKey(kind, &instances[known - 1]);
    for (instances[known..]) |*p| {
        const key = sortKey(kind, p);
        if (key < previous) break;
        previous = key;
    } else return;

    try scratch.resize(allocator, instances.len);
    const keys = scratch.items;
    if (comptime isSprite(kind)) {
        // Bound histogram setup to at most two buckets per instance.
        if (instances.len >= 128 and instances.len <= std.math.maxInt(u16) and
            sortDenseSprites(kind, instances, keys)) return;
    }
    const first = sortKey(kind, &instances[0]);
    var varying: u64 = 0;
    for (keys, instances, 0..) |*key, *p, i| {
        const value = sortKey(kind, p);
        varying |= value ^ first;
        key.* = .{ .key = value, .index = i };
    }
    orderIndices(keys, varying);
    applyPermutation(kind, instances, keys);
}

/// A half-open range in one of the scene's instance arrays.
pub const Range = struct {
    start: usize,
    end: usize,

    pub fn len(self: Range) usize {
        return self.end - self.start;
    }
};

pub const SpriteBatch = struct {
    texture_id: AtlasTextureId,
    range: Range,
};

/// Each batch is one contiguous draw with a single kind and atlas binding.
pub const PrimitiveBatch = union(enum) {
    shadows: Range,
    quads: Range,
    paths: Range,
    underlines: Range,
    monochrome_sprites: SpriteBatch,
    subpixel_sprites: SpriteBatch,
    polychrome_sprites: SpriteBatch,
    surfaces: Range,
    native_views: Range,

    pub fn range(self: PrimitiveBatch) Range {
        return switch (self) {
            .monochrome_sprites, .subpixel_sprites, .polychrome_sprites => |s| s.range,
            inline else => |r| r,
        };
    }

    /// Format without allocating, for renderer diagnostics.
    pub fn format(self: PrimitiveBatch, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const name: []const u8 = switch (self) {
            .shadows => "shadows",
            .quads => "quads",
            .paths => "paths",
            .underlines => "underlines",
            .monochrome_sprites => "monochrome sprites",
            .subpixel_sprites => "subpixel sprites",
            .polychrome_sprites => "polychrome sprites",
            .surfaces => "surfaces",
            .native_views => "native views",
        };
        try writer.print("{s} ({d})", .{ name, self.range().len() });
        switch (self) {
            .monochrome_sprites, .subpixel_sprites, .polychrome_sprites => |s| try writer.print(" on atlas {d}", .{s.texture_id.index}),
            else => {},
        }
    }

    /// The caller owns the returned label.
    pub fn label(self: PrimitiveBatch, allocator: Allocator) Allocator.Error![]u8 {
        return std.fmt.allocPrint(allocator, "{f}", .{self});
    }
};

/// Merge sorted arrays by (order, kind). Only the two lowest nonempty heads
/// are needed. A batch ends at the second head or a texture change.
pub const BatchIterator = struct {
    scene: *const Scene,
    starts: [kinds.len]usize = @splat(0),

    fn key(order: DrawOrder, kind: PrimitiveKind) u64 {
        return (@as(u64, order) << 8) | @backingInt(kind);
    }

    inline fn textureKey(texture: AtlasTextureId) u64 {
        return (@as(u64, @backingInt(texture.kind)) << 32) | texture.index;
    }

    /// Texture identity includes its format, even for a sprite whose
    /// kind would usually imply that format. Consume full groups only
    /// when every binding matches and the last sorted order still fits.
    fn spriteEnd(items: anytype, start: usize, texture: AtlasTextureId, limit: u64) usize {
        var i = start + 1;
        // Avoid reading ahead in alternating-texture streams.
        if (i == items.len or items[i].order >= limit or !items[i].tile.texture_id.eql(texture)) return i;
        i += 1;
        const expected = textureKey(texture);
        while (items.len - i >= 4) {
            const group = items[i..][0..4];
            if (group[3].order >= limit) break;
            var changed: u64 = 0;
            inline for (0..4) |j| changed |= expected ^ textureKey(group[j].tile.texture_id);
            if (changed != 0) break;
            i += 4;
        }
        while (i < items.len and items[i].order < limit and items[i].tile.texture_id.eql(texture)) i += 1;
        return i;
    }

    pub fn next(self: *BatchIterator) ?PrimitiveBatch {
        var first: u64 = std.math.maxInt(u64);
        var second: u64 = std.math.maxInt(u64);
        var selected: ?PrimitiveKind = null;
        inline for (kinds) |k| {
            const items = @field(self.scene, listName(k)).items;
            const start = self.starts[@backingInt(k)];
            if (start < items.len) {
                const candidate = key(items[start].order, k);
                if (candidate < first) {
                    second = first;
                    first = candidate;
                    selected = k;
                } else {
                    second = @min(second, candidate);
                }
            }
        }
        switch (selected orelse return null) {
            inline else => |k| {
                const items = @field(self.scene, listName(k)).items;
                const cursor = &self.starts[@backingInt(k)];
                const start = cursor.*;
                const textured = comptime isSprite(k);
                const texture = if (textured) items[start].tile.texture_id else {};
                const limit: u64 = (second >> 8) + @as(u64, @intFromBool(@backingInt(k) < @as(u8, @truncate(second))));
                if (textured) {
                    cursor.* = spriteEnd(items, start, texture, limit);
                } else if (limit > std.math.maxInt(u32)) {
                    cursor.* = items.len;
                } else {
                    const order_limit: u32 = @intCast(limit);
                    cursor.* += 1;
                    while (cursor.* < items.len and items[cursor.*].order < order_limit) : (cursor.* += 1) {}
                }
                const range = Range{ .start = start, .end = cursor.* };
                const payload = if (textured) SpriteBatch{ .texture_id = texture, .range = range } else range;
                return @unionInit(PrimitiveBatch, listName(k), payload);
            },
        }
    }
};

const testing = std.testing;

fn square(x: f32) Rect {
    return .init(.init(.init(x), .init(0)), .init(.init(10), .init(10)));
}

fn quad(x: f32) Quad {
    return .{ .bounds = square(x), .content_mask = .{ .bounds = square(x) } };
}

fn underline(x: f32) Underline {
    return .{ .bounds = square(x), .content_mask = .{ .bounds = square(x) }, .thickness = .init(1), .wave_thickness = .init(1) };
}

fn viewAt(id: u64, hit: HitboxId, x: f32) PaintNativeView {
    return .{ .id = .forTest(id), .hitbox_id = hit, .bounds = square(x), .content_mask = .{ .bounds = square(x) } };
}

fn expectBatches(scene: *Scene, expected: []const []const u8) !void {
    try scene.finish();
    var batches = scene.batches();
    for (expected) |label| {
        const batch = batches.next() orelse return error.MissingBatch;
        const actual = try batch.label(testing.allocator);
        defer testing.allocator.free(actual);
        try testing.expectEqualStrings(label, actual);
    }
    try testing.expect(batches.next() == null);
}

test "scene counts finished instances, excluding open layers and commands" {
    var scene = Scene.init(testing.allocator);
    defer scene.deinit();
    try scene.pushLayer();
    try scene.insertPrimitive(quad(0));
    try scene.insertPrimitive(quad(100));
    try scene.insertPrimitive(underline(200));
    try testing.expectEqual(0, scene.len());
    try testing.expectError(error.UnbalancedLayers, scene.finish());
    try scene.popLayer();
    try expectBatches(&scene, &.{ "quads (2)", "underlines (1)" });
    const counts = scene.primitiveCounts();
    try testing.expectEqual(2, counts.quads);
    try testing.expectEqual(1, counts.underlines);
    try testing.expectEqual(3, counts.total());
    scene.clear();
    try testing.expectEqual(0, scene.len());
    try scene.popLayer();
    try expectBatches(&scene, &.{});
}

test "scene layers draw in paint order and nested layers above their parents" {
    @setEvalBranchQuota(2048);
    var scene = Scene.init(testing.allocator);
    defer scene.deinit();
    try scene.insertPrimitive(quad(0));
    try scene.pushLayer();
    try scene.insertPrimitive(underline(0));
    try scene.insertPrimitive(underline(5));
    try scene.popLayer();
    try scene.insertPrimitive(quad(5));
    try expectBatches(&scene, &.{ "quads (1)", "underlines (2)", "quads (1)" });

    scene.clear();
    try scene.pushLayer();
    try scene.insertPrimitive(underline(0));
    try scene.popLayer();
    try scene.pushLayer();
    try scene.insertPrimitive(quad(5));
    try scene.popLayer();
    try expectBatches(&scene, &.{ "underlines (1)", "quads (1)" });

    scene.clear();
    try scene.pushLayer();
    try scene.insertPrimitive(underline(0));
    try scene.pushLayer();
    try scene.insertPrimitive(quad(5));
    try scene.popLayer();
    try scene.insertPrimitive(underline(5));
    try scene.popLayer();
    try expectBatches(&scene, &.{ "underlines (2)", "quads (1)" });

    scene.clear();
    try scene.pushLayer();
    try scene.insertPrimitive(quad(0));
    try scene.pushLayer();
    try scene.insertPrimitive(quad(5));
    try scene.popLayer();
    try scene.insertPrimitive(quad(8));
    try scene.popLayer();
    try expectBatches(&scene, &.{"quads (3)"});
    for (scene.quads.items, [_]f32{ 0, 8, 5 }) |q, x| try testing.expect(q.bounds.eql(square(x)));

    scene.clear();
    try scene.pushLayer();
    try scene.pushLayer();
    try scene.insertPrimitive(underline(0));
    try scene.popLayer();
    try scene.popLayer();
    try scene.pushLayer();
    try scene.insertPrimitive(quad(5));
    try scene.popLayer();
    try expectBatches(&scene, &.{ "underlines (1)", "quads (1)" });
}

test "scene staged layers match queued layers across random nesting, clipping and native splits" {
    var staged = Scene.init(testing.allocator);
    defer staged.deinit();
    var queued = Scene.init(testing.allocator);
    defer queued.deinit();
    var generator = std.Random.DefaultPrng.init(0x2654_8c8f);
    const rng = generator.random();
    for (0..24) |_| {
        staged.clear();
        queued.clear();
        for (0..8) |_| {
            // An empty parent forces the same stream through the index chains
            // without adding an entry to the bounds tree.
            try queued.pushLayer();
            try queued.pushLayer();
            try staged.pushLayer();
            const visible = staged.primitiveCounts();
            var depth: usize = 1;
            for (0..rng.uintLessThan(usize, 96)) |i| {
                const x = @as(f32, @floatFromInt(rng.uintLessThan(u16, 128))) + @as(f32, @floatFromInt(i)) / 128;
                const texture = rng.uintLessThan(u32, 5);
                const choice = rng.uintLessThan(u8, 16);
                for ([_]*Scene{ &staged, &queued }) |s| {
                    switch (choice) {
                        0 => try s.pushLayer(),
                        1 => if (depth > 1) try s.popLayer(),
                        2 => try s.insertPrimitive(viewAt(i % 7, .{ .value = i }, x)),
                        3 => try s.insertPrimitive(quad(x)),
                        4 => try s.insertPrimitive(underline(x)),
                        5 => try s.insertPrimitive(subpixel(x, texture)),
                        6 => try s.insertPrimitive(polychrome(x, texture)),
                        7 => try s.insertAnimatedSprite(mono(x, texture), .init(.init(.fromSeconds(1)), .{}, 1)),
                        else => {
                            var sprite = mono(x, texture);
                            sprite.transformation.translation[0] = @floatFromInt(texture * 3);
                            try s.insertPrimitive(sprite);
                        },
                    }
                }
                if (choice == 0) depth += 1;
                if (choice == 1 and depth > 1) depth -= 1;
            }
            try testing.expectEqual(visible, staged.primitiveCounts());
            for (0..depth) |_| {
                try staged.popLayer();
                try queued.popLayer();
            }
            try queued.popLayer();
            try testing.expectEqual(queued.sorted_prefix, staged.sorted_prefix);
        }
        try staged.finish();
        try queued.finish();
        inline for (.{ "quads", "underlines", "monochrome_sprites", "subpixel_sprites", "polychrome_sprites", "native_views", "animations" }) |name| {
            try testing.expectEqualDeep(@field(queued, name).items, @field(staged, name).items);
        }
    }
}

test "scene splits around each native view, including adjacent views and gaps in the parent" {
    var scene = Scene.init(testing.allocator);
    defer scene.deinit();
    try scene.pushLayer();
    try scene.insertPrimitive(quad(0));
    try scene.insertPrimitive(viewAt(1, .FIRST, 0));
    try scene.insertPrimitive(quad(0));
    try scene.insertPrimitive(quad(20));
    try scene.popLayer();
    try expectBatches(&scene, &.{ "quads (1)", "native views (1)", "quads (2)" });

    scene.clear();
    try scene.pushLayer();
    try scene.insertPrimitive(viewAt(1, .FIRST, 0));
    try scene.insertPrimitive(viewAt(2, .FIRST, 0));
    try scene.insertPrimitive(quad(0));
    try scene.pushLayer();
    try scene.insertPrimitive(quad(3));
    try scene.popLayer();
    try scene.insertPrimitive(underline(2));
    try scene.insertPrimitive(viewAt(3, .FIRST, 1));
    try scene.popLayer();
    try expectBatches(&scene, &.{ "native views (2)", "quads (1)", "underlines (1)", "native views (1)", "quads (1)" });
    try testing.expectEqual(2, scene.underlines.items[0].order);
    try testing.expectEqual(3, scene.quads.items[1].order);
}

test "scene keeps the first visible hitbox even when draw or layer order reverses native placements" {
    var scene = Scene.init(testing.allocator);
    defer scene.deinit();
    const first = HitboxId.placeholder();
    var clipped = viewAt(1, first.next().next(), 0);
    clipped.content_mask.bounds = square(10);
    try testing.expect(!try scene.tryInsertPrimitive(.from(clipped)));
    try scene.insertPrimitive(underline(0));
    try scene.insertPrimitive(quad(0));
    try scene.insertPrimitive(viewAt(1, first, 0));
    try scene.insertPrimitive(viewAt(1, first.next(), 20));
    try scene.finish();
    try testing.expectEqual(1, scene.native_views.items.len);
    try testing.expect(scene.native_views.items[0].bounds.eql(square(0)));
    try testing.expectEqual(2, scene.native_views.items[0].order);
    try scene.finish();
    try testing.expectEqual(1, scene.native_views.items.len);

    scene.clear();
    try scene.pushLayer();
    try scene.pushLayer();
    try scene.insertPrimitive(viewAt(2, first, 0));
    try scene.popLayer();
    try scene.insertPrimitive(viewAt(2, first.next(), 5));
    try scene.insertPrimitive(viewAt(9, first.next(), 4));
    try scene.popLayer();
    try expectBatches(&scene, &.{"native views (2)"});
    try testing.expectEqual(9, scene.native_views.items[0].id.value);
    try testing.expect(scene.native_views.items[1].hitbox_id.eql(first));
}

const Op = PaintOperation(void);

fn noChild(_: void, _: *Scene, _: void) void {
    unreachable;
}

fn primitiveOp(value: anytype) Op {
    return .{ .primitive = .from(value) };
}

test "scene flat, empty, nested and native layers preserve draw orders over repeated replay" {
    var ops = [_]Op{
        primitiveOp(quad(0)),
        .start_layer,
        primitiveOp(underline(0)),
        primitiveOp(underline(5)),
        .end_layer,
        .start_layer,
        .end_layer,
        .start_layer,
        primitiveOp(underline(0)),
        .start_layer,
        primitiveOp(quad(5)),
        .end_layer,
        primitiveOp(underline(5)),
        .end_layer,
        .start_layer,
        primitiveOp(quad(0)),
        primitiveOp(viewAt(1, .FIRST, 0)),
        primitiveOp(quad(0)),
        .end_layer,
    };
    var direct = Scene.init(testing.allocator);
    defer direct.deinit();
    var stack: [2]OpenLayer = undefined;
    var depth: usize = 0;
    for (&ops, 0..) |*op, i| {
        switch (op.*) {
            .start_layer => {
                try direct.pushLayer();
                if (depth > 0) stack[depth - 1].invalidate();
                stack[depth] = .init(i);
                depth += 1;
            },
            .primitive => |*p| {
                try direct.insertPrimitive(p);
                if (depth > 0) stack[depth - 1].recordPrimitive(p, p.clippedBounds());
            },
            .end_layer => {
                try direct.popLayer();
                depth -= 1;
                stack[depth].finish(&ops);
            },
            else => unreachable,
        }
    }
    try direct.finish();
    try testing.expectEqual(2, ops[1].flat_layer.len);
    try testing.expectEqual(0, ops[5].flat_layer.len);
    try testing.expect(ops[7] == .start_layer and ops[9] == .flat_layer and ops[14] == .start_layer);
    var scene = Scene.init(testing.allocator);
    defer scene.deinit();
    for (0..2) |_| {
        scene.clear();
        try scene.replayOperations(ops[0..], {}, noChild);
        try scene.finish();
        try testing.expectEqualSlices(Quad, direct.quads.items, scene.quads.items);
        try testing.expectEqualSlices(Underline, direct.underlines.items, scene.underlines.items);
        try testing.expectEqualSlices(PaintNativeView, direct.native_views.items, scene.native_views.items);
        var expected = direct.batches();
        var actual = scene.batches();
        while (expected.next()) |batch| try testing.expectEqualDeep(batch, actual.next().?);
        try testing.expect(actual.next() == null);
    }
    scene.clear();
    try scene.pushLayer();
    try scene.replayOperations(&ops, {}, noChild);
    try scene.popLayer();
    try scene.finish();
    try testing.expectEqual(direct.primitiveCounts(), scene.primitiveCounts());
}

test "scene child callbacks recursively replay in place and propagate errors" {
    const ChildOp = PaintOperation(u16);
    const Records = struct {
        seen: u16 = 0,

        fn replay(self: *@This(), scene: *Scene, child: u16) anyerror!void {
            if (child == 0) return error.MissingChild;
            self.seen += child;
            const children = [_]ChildOp{.{ .primitive = .from(underline(@floatFromInt(child))) }};
            try scene.replayOperations(&children, self, replay);
        }
    };
    var records: Records = .{};
    var scene = Scene.init(testing.allocator);
    defer scene.deinit();
    const ops = [_]ChildOp{
        .{ .primitive = .from(quad(0)) },
        .{ .child = 2 },
        .{ .primitive = .from(quad(1)) },
    };
    try scene.replayOperations(&ops, &records, Records.replay);
    try testing.expectEqual(2, records.seen);
    try expectBatches(&scene, &.{ "quads (1)", "underlines (1)", "quads (1)" });
    try testing.expectError(error.MissingChild, scene.replayOperations(&[_]ChildOp{.{ .child = 0 }}, &records, Records.replay));
}

test "scene open layer rejects unrepresentable or invalid summaries and truncated replay" {
    var scene = Scene.init(testing.allocator);
    defer scene.deinit();
    const p = Primitive.from(quad(1));
    var layer = OpenLayer.init(0);
    layer.len = std.math.maxInt(u32);
    layer.recordPrimitive(&p, p.clippedBounds());
    try testing.expect(!layer.flat);
    layer = .init(0);
    layer.recordPrimitive(&p, .{});
    try testing.expect(!layer.flat);
    var ops = [_]Op{ .start_layer, primitiveOp(quad(1)), .end_layer };
    layer = .init(0);
    layer.recordPrimitive(&p, p.clippedBounds());
    layer.finish(&ops);
    try testing.expectError(error.InvalidFlatLayer, scene.replayOperations(ops[0..2], {}, noChild));
    try testing.expectEqual(0, scene.len());
    ops[1] = .start_layer;
    try testing.expectError(error.InvalidFlatLayer, scene.replayOperations(&ops, {}, noChild));
    ops[1] = primitiveOp(viewAt(3, .FIRST, 0));
    try testing.expectError(error.InvalidFlatLayer, scene.replayOperations(&ops, {}, noChild));
    try testing.expectEqual(0, scene.len());
}

test "flat sprite runs match layer insertion across growing buffers, texture inversions and mixed operations" {
    @setEvalBranchQuota(10_000);
    var direct = Scene.init(testing.allocator);
    defer direct.deinit();
    var replay = Scene.init(testing.allocator);
    defer replay.deinit();
    var ops: [99]Op = undefined;
    var rng = std.Random.DefaultPrng.init(0xfee7_0511);
    const random = rng.random();
    for (0..16) |frame| {
        direct.clear();
        replay.clear();
        for (0..7) |layer| {
            const len = random.intRangeLessThan(usize, 10, ops.len - 1);
            ops[0] = .start_layer;
            var flat = OpenLayer.init(0);
            try direct.pushLayer();
            for (ops[1..][0..len], 0..) |*op, i| {
                const x: f32 = @floatFromInt((i % 13) * 3 + (layer % 2) * 60);
                const texture: u32 = switch (frame % 4) {
                    0 => 0,
                    1 => @intCast(100 - i),
                    2 => @intCast((i + layer) / 7),
                    else => random.int(u3),
                };
                op.* = switch ((layer + i / 19) % 4) {
                    0 => primitiveOp(mono(x, texture)),
                    1 => primitiveOp(subpixel(x, texture)),
                    2 => primitiveOp(polychrome(x, texture)),
                    else => if (i % 8 == 0) primitiveOp(quad(x)) else primitiveOp(mono(x, texture)),
                };
                if (i % 11 == 3 and op.primitive == .monochrome_sprite)
                    op.primitive.monochrome_sprite.tile.texture_id.kind = .subpixel;
                flat.recordPrimitive(&op.primitive, op.primitive.clippedBounds());
                try direct.insertPrimitive(&op.primitive);
            }
            try direct.popLayer();
            ops[len + 1] = .end_layer;
            flat.finish(&ops);
            try replay.replayOperations(ops[0 .. len + 2], {}, noChild);
            try testing.expectEqual(direct.sorted_prefix, replay.sorted_prefix);
        }
        for (0..2) |pass| {
            if (pass != 0) {
                try direct.finish();
                try replay.finish();
            }
            inline for (.{ "monochrome_sprites", "subpixel_sprites", "polychrome_sprites", "quads" }) |name|
                try testing.expectEqualDeep(@field(direct, name).items, @field(replay, name).items);
        }
    }
}

test "flat sprite replay commits exactly the completed prefix on growth failure and malformed operations" {
    @setEvalBranchQuota(10_000);
    inline for (.{ PrimitiveKind.monochrome_sprite, PrimitiveKind.subpixel_sprite, PrimitiveKind.polychrome_sprite }) |k| {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
        var output = Scene.init(failing.allocator());
        defer output.deinit();
        const list = &@field(output, listName(k));
        try list.ensureTotalCapacityPrecise(output.allocator, 7);
        var ops: [19]Op = undefined;
        ops[0] = .start_layer;
        ops[ops.len - 1] = .end_layer;
        var flat = OpenLayer.init(0);
        for (ops[1 .. ops.len - 1], 0..) |*op, i| {
            const texture: u32 = if (i == 5) 0 else 3;
            op.* = switch (k) {
                .monochrome_sprite => primitiveOp(mono(0, texture)),
                .subpixel_sprite => primitiveOp(subpixel(0, texture)),
                .polychrome_sprite => primitiveOp(polychrome(0, texture)),
                else => unreachable,
            };
            flat.recordPrimitive(&op.primitive, op.primitive.clippedBounds());
        }
        flat.finish(&ops);
        const header = ops[0].flat_layer;
        _ = try output.primitive_bounds.insert(header.bounds, header.max_kind, header.max_shared_kind);
        output.clear();
        failing.fail_index = failing.alloc_index;
        try testing.expectError(error.OutOfMemory, output.replayOperations(&ops, {}, noChild));
        try testing.expectEqual(7, list.items.len);
        try testing.expectEqual(5, output.sorted_prefix[@backingInt(k)]);
        for (list.items, 0..) |sprite, i| {
            try testing.expectEqual(1, sprite.order);
            try testing.expectEqual(if (i == 5) @as(u32, 0) else 3, sprite.tile.texture_id.index);
        }
        output.clear();
        ops[4] = .start_layer;
        try testing.expectError(error.InvalidFlatLayer, output.replayOperations(&ops, {}, noChild));
        try testing.expectEqual(3, list.items.len);
        try testing.expectEqual(3, output.sorted_prefix[@backingInt(k)]);
    }
}

test "sprite batch groups stop at every texture format change and competing order" {
    var scene = Scene.init(testing.allocator);
    defer scene.deinit();
    for (1..20) |split| {
        scene.clear();
        for (0..24) |i| {
            var sprite = mono(0, 9);
            if (i >= split) sprite.tile.texture_id.kind = .subpixel;
            try scene.insertPrimitive(sprite);
        }
        try scene.finish();
        var batches = scene.batches();
        try testing.expectEqual(Range{ .start = 0, .end = split }, batches.next().?.range());
        try testing.expectEqual(Range{ .start = split, .end = 24 }, batches.next().?.range());
        try testing.expect(batches.next() == null);
        scene.clear();
        for (0..24) |i| {
            if (i == split) try scene.insertPrimitive(quad(0));
            try scene.insertPrimitive(mono(0, 9));
        }
        try scene.finish();
        batches = scene.batches();
        try testing.expectEqual(Range{ .start = 0, .end = split }, batches.next().?.monochrome_sprites.range);
        try testing.expectEqual(Range{ .start = 0, .end = 1 }, batches.next().?.quads);
        try testing.expectEqual(Range{ .start = split, .end = 24 }, batches.next().?.monochrome_sprites.range);
        try testing.expect(batches.next() == null);
    }
}

test "scene flat replay preserves clip, texture and paint order across sprite types" {
    var ops = [_]Op{
        .start_layer,
        primitiveOp(mono(0, 2)),
        primitiveOp(subpixel(3, 3)),
        primitiveOp(mono(6, 1)),
        primitiveOp(polychrome(10, 7)),
        primitiveOp(mono(12, 2)),
        .end_layer,
    };
    var direct = Scene.init(testing.allocator);
    defer direct.deinit();
    var flat = OpenLayer.init(0);
    try direct.pushLayer();
    for (ops[1 .. ops.len - 1]) |*op| {
        const p = &op.primitive;
        flat.recordPrimitive(p, p.clippedBounds());
        try direct.insertPrimitive(p);
    }
    try direct.popLayer();
    try direct.finish();
    flat.finish(&ops);
    var replay = Scene.init(testing.allocator);
    defer replay.deinit();
    try replay.replayOperations(&ops, {}, noChild);
    try replay.finish();
    try testing.expectEqualSlices(MonochromeSprite, direct.monochrome_sprites.items, replay.monochrome_sprites.items);
    try testing.expectEqualSlices(SubpixelSprite, direct.subpixel_sprites.items, replay.subpixel_sprites.items);
    try testing.expectEqualSlices(PolychromeSprite, direct.polychrome_sprites.items, replay.polychrome_sprites.items);
}

const atlas = @import("atlas.zig");
const color = @import("color.zig");
const path_api = @import("path.zig");
const Timed = @import("transformation.zig").TimedTransformation;

fn tile(index: u32, kind: atlas.AtlasTextureKind) atlas.AtlasTile {
    return .{ .texture_id = .{ .index = index, .kind = kind }, .tile_id = .deserialize(42), .bounds = .{} };
}

fn mono(x: f32, texture: u32) MonochromeSprite {
    return .{ .bounds = square(x), .content_mask = .{ .bounds = square(x) }, .tile = tile(texture, .monochrome), .color = color.red().alpha(0.8) };
}

fn subpixel(x: f32, texture: u32) SubpixelSprite {
    return .{ .bounds = square(x), .content_mask = .{ .bounds = square(x) }, .tile = tile(texture, .subpixel) };
}

fn polychrome(x: f32, texture: u32) PolychromeSprite {
    return .{ .bounds = square(x), .content_mask = .{ .bounds = square(x) }, .tile = tile(texture, .polychrome) };
}

fn shadow(x: f32) Shadow {
    return .{ .bounds = square(x), .content_mask = .{ .bounds = square(x) } };
}

fn paintedSquare(allocator: Allocator, x: f32, fill: color.Hsla) !PaintedPath {
    var builder = try path_api.PathBuilder.fromSvg(allocator, "M0 0H10V10H0Z");
    defer builder.deinit();
    builder.translate(.init(.init(x), .init(0)));
    var shape = try builder.build();
    defer shape.deinit();
    const mask = ContentMask(g.Pixels){ .bounds = .init(.init(.init(x), .init(0)), .init(.init(10), .init(10))) };
    return .init(allocator, shape, 1, mask, .from(fill));
}

const TestBuffer = struct {
    refs: usize = 0,

    fn retain(self: *TestBuffer) *TestBuffer {
        self.refs += 1;
        return self;
    }

    fn release(self: *TestBuffer) void {
        std.debug.assert(self.refs > 0);
        self.refs -= 1;
    }

    fn surface(self: *TestBuffer, x: f32) PaintSurface {
        return .{
            .bounds = square(x),
            .content_mask = .{ .bounds = square(x) },
            .image_buffer = if (PaintSurface.has_image_buffer) ImageBuffer.init(self.retain(), retain, release) else {},
        };
    }
};

test "scene all kinds merge by order then kind with texture-aware renderer ranges" {
    var buffer: TestBuffer = .{};
    defer std.debug.assert(buffer.refs == 0);
    var surface = buffer.surface(0);
    defer surface.deinit();
    var path = try paintedSquare(testing.allocator, 0, color.blue());
    defer path.deinit();
    var scene = Scene.init(testing.allocator);
    defer scene.deinit();
    try scene.pushLayer();
    try scene.insertPrimitive(surface);
    try scene.insertPrimitive(polychrome(0, 8));
    try scene.insertPrimitive(subpixel(0, 4));
    try scene.insertPrimitive(subpixel(0, 2));
    try scene.insertPrimitive(mono(0, 3));
    try scene.insertPrimitive(mono(0, 1));
    try scene.insertPrimitive(mono(4, 3));
    try scene.insertPrimitive(underline(0));
    try scene.insertPrimitive(path);
    try scene.insertPrimitive(quad(0));
    try scene.insertPrimitive(shadow(0));
    try scene.popLayer();
    try scene.insertPrimitive(viewAt(1, .FIRST, 0));
    try expectBatches(&scene, &.{
        "shadows (1)",                       "quads (1)",                         "paths (1)",                       "underlines (1)",
        "monochrome sprites (1) on atlas 1", "monochrome sprites (2) on atlas 3", "subpixel sprites (1) on atlas 2", "subpixel sprites (1) on atlas 4",
        "polychrome sprites (1) on atlas 8", "surfaces (1)",                      "native views (1)",
    });
    try testing.expectEqual(12, scene.len());
    try testing.expectEqual(0, scene.monochrome_sprites.items[1].bounds.origin.x.value);
    try testing.expectEqual(4, scene.monochrome_sprites.items[2].bounds.origin.x.value);
    var iter = scene.batches();
    var count: usize = 0;
    while (iter.next()) |batch| {
        count += batch.range().len();
        switch (batch) {
            .monochrome_sprites => |s| if (s.texture_id.index == 3) {
                try testing.expectEqual(Range{ .start = 1, .end = 3 }, s.range);
                try testing.expectEqual(.monochrome, s.texture_id.kind);
            },
            .polychrome_sprites => |s| try testing.expectEqual(.polychrome, s.texture_id.kind),
            .subpixel_sprites => |s| try testing.expectEqual(.subpixel, s.texture_id.kind),
            else => {},
        }
    }
    try testing.expectEqual(scene.len(), count);
}

test "scene sprite overlap enforces order, while batches span orders until the full texture ID changes" {
    var scene = Scene.init(testing.allocator);
    defer scene.deinit();
    try scene.insertPrimitive(mono(0, 5));
    try scene.insertPrimitive(mono(1, 5));
    try scene.insertPrimitive(mono(2, 2));
    try scene.insertPrimitive(mono(3, 5));
    try expectBatches(&scene, &.{
        "monochrome sprites (2) on atlas 5", "monochrome sprites (1) on atlas 2", "monochrome sprites (1) on atlas 5",
    });
    for (scene.monochrome_sprites.items, 1..) |sprite, i| try testing.expectEqual(i, sprite.order);
    scene.clear();
    var unusual = mono(15, 1);
    unusual.tile.texture_id.kind = .subpixel;
    try scene.insertPrimitive(mono(0, 1));
    try scene.insertPrimitive(unusual);
    try expectBatches(&scene, &.{ "monochrome sprites (1) on atlas 1", "monochrome sprites (1) on atlas 1" });
    scene.clear();
    try scene.insertPrimitive(polychrome(0, 7));
    try scene.insertPrimitive(polychrome(0, 4));
    try scene.insertPrimitive(subpixel(0, 4));
    try scene.insertPrimitive(subpixel(0, 3));
    try expectBatches(&scene, &.{
        "polychrome sprites (1) on atlas 7", "polychrome sprites (1) on atlas 4",
        "subpixel sprites (1) on atlas 4",   "subpixel sprites (1) on atlas 3",
    });
}

test "scene reuses ordering across frames without retaining colors, atlas IDs or batch boundaries" {
    var scene = Scene.init(testing.allocator);
    defer scene.deinit();
    try scene.insertPrimitive(mono(0, 5));
    try scene.insertPrimitive(mono(1, 5));
    try scene.insertPrimitive(mono(2, 5));
    try expectBatches(&scene, &.{"monochrome sprites (3) on atlas 5"});

    scene.clear();
    var first = mono(0, 8);
    first.color.a = 0.125;
    try scene.insertPrimitive(first);
    try scene.insertPrimitive(mono(1, 3));
    try scene.insertPrimitive(mono(2, 3));
    try expectBatches(&scene, &.{ "monochrome sprites (1) on atlas 8", "monochrome sprites (2) on atlas 3" });
    try testing.expectEqual(@as(f32, 0.125), scene.monochrome_sprites.items[0].color.a);
    for (scene.monochrome_sprites.items, 1..) |sprite, i| try testing.expectEqual(i, sprite.order);

    scene.clear();
    try scene.insertPrimitive(first);
    try scene.insertPrimitive(quad(1));
    try scene.insertPrimitive(mono(2, 3));
    try scene.finish();
    try testing.expectEqual(2, scene.quads.items[0].order);
    try testing.expectEqual(2, scene.monochrome_sprites.items[1].order);
}

test "scene transforms before clipping and uses clipped bounds for ordering" {
    var scene = Scene.init(testing.allocator);
    defer scene.deinit();
    var moved = mono(0, 7);
    moved.transformation = .{ .translation = .{ 20, 0 } };
    try testing.expect(!try scene.tryInsertPrimitive(.from(moved)));
    moved.content_mask.bounds = square(25);
    const p = Primitive.from(&moved);
    try testing.expectEqual(.monochrome_sprite, p.kind());
    try testing.expect(p.bounds().eql(square(0)));
    try testing.expect(p.contentMask().bounds.eql(square(25)));
    try testing.expectEqual(25, p.clippedBounds().origin.x.value);
    try testing.expectEqual(5, p.clippedBounds().size.width.value);
    try scene.insertPrimitive(p);
    try scene.insertPrimitive(quad(15));
    try scene.insertPrimitive(quad(26));
    try testing.expectEqual(1, scene.quads.items[0].order);
    try testing.expectEqual(2, scene.quads.items[1].order);
    var reflected = subpixel(0, 5);
    reflected.transformation = .{ .rotation_scale = .{ .{ -2, 0 }, .{ 0, 1 } }, .translation = .{ 15, 0 } };
    try testing.expect(Primitive.from(reflected).clippedBounds().eql(square(0)));
    var empty = quad(0);
    empty.bounds.size.width = .init(-1);
    try testing.expect(!try scene.tryInsertPrimitive(.from(empty)));
}

test "scene visible intersection agrees with geometry for rounded, clipped and nonfinite corners" {
    const Check = struct {
        fn compare(bounds: Rect, mask: Rect) !void {
            const reference = bounds.intersect(mask);
            const actual = visibleIntersection(bounds, mask);
            try testing.expectEqual(!reference.isEmpty(), actual != null);
            if (actual) |rect| try testing.expect(rect.eql(reference));
        }
    };
    var narrow = square(0x1p24);
    narrow.size.width = .init(1);
    try Check.compare(narrow, square(0x1p24));
    try testing.expect(visibleIntersection(narrow, square(0x1p24)) == null);
    for ([_]f32{
        -0.0,                   0,                       10,                              -10,                             std.math.inf(f32), -std.math.inf(f32),
        std.math.floatMax(f32), -std.math.floatMax(f32), @bitCast(@as(u32, 0x7fc0_0012)), @bitCast(@as(u32, 0xffc0_0034)),
    }) |edge| {
        var b = square(edge);
        try Check.compare(b, square(0));
        try Check.compare(square(-0.0), b);
        b = square(-3);
        b.size.height = .init(edge);
        try Check.compare(b, square(0));
        try Check.compare(square(0), b);
    }
    var generator = std.Random.DefaultPrng.init(0xcc44_32ab);
    const rng = generator.random();
    for (0..4096) |_| {
        var pair: [2]Rect = undefined;
        for (&pair) |*r| {
            const scale: f32 = if (rng.boolean()) 1234.5 else 0.001;
            r.* = .init(
                .init(.init((rng.float(f32) - 0.5) * scale), .init((rng.float(f32) - 0.5) * scale)),
                .init(.init((rng.float(f32) - 0.1) * scale), .init((rng.float(f32) - 0.1) * scale)),
            );
        }
        try Check.compare(pair[0], pair[1]);
    }
}

test "scene visible joins retain geometry rounding, signed zeros and exceptional coordinates" {
    const edges = [_]f32{ -0.0, 0, -1, 1, 0x1p24, -0x1p24, std.math.floatMax(f32), -std.math.floatMax(f32), std.math.inf(f32), -std.math.inf(f32), @bitCast(@as(u32, 0x7fc0_0012)), @bitCast(@as(u32, 0xffc0_0034)) };
    var generator = std.Random.DefaultPrng.init(0x451b_2e69);
    const rng = generator.random();
    var bounds: Rect = .{};
    for (0..4096) |i| {
        if (i % 16 == 0) bounds = .{};
        var next = square(rng.float(f32) * 2048 - 1024);
        next.origin.y.value = rng.float(f32) - 0.5;
        if (i % 4 == 2) next.origin.x.value = edges[rng.uintLessThan(usize, edges.len)];
        if (i % 4 == 3) next.size.height.value = edges[rng.uintLessThan(usize, edges.len)];
        if (next.isEmpty()) continue;
        const expected = bounds.join(next);
        var actual = bounds;
        joinVisible(&actual, next);
        try testing.expectEqualSlices(u8, std.mem.asBytes(&expected), std.mem.asBytes(&actual));
        bounds = actual;
    }
}

test "scene staged summary follows each visible join across kind changes and pending children" {
    @setEvalBranchQuota(8192);
    var s = Scene.init(testing.allocator);
    defer s.deinit();
    for (0..5) |pass| {
        s.clear();
        try s.pushLayer();
        var bounds: Rect = .{};
        var kinds_seen: u16 = 0;
        var highest: PrimitiveKind = .shadow;
        var limit: PrimitiveKind = .native_view;
        for (0..97) |i| {
            if (i % 17 == 0) {
                try s.pushLayer();
                try s.insertPrimitive(mono(-1000, 3));
                try s.insertPrimitive(quad(2048));
                try s.popLayer();
            }
            const x = @as(f32, @floatFromInt(i)) * 0.375 - 13.3;
            const input: Primitive = switch ((pass + i / 4) % 5) {
                0 => .from(mono(x, 4)),
                1 => .from(subpixel(x, 3)),
                2 => .from(quad(x)),
                3 => .from(underline(x)),
                else => .from(polychrome(x, 7)),
            };
            try s.insertPrimitive(&input);
            const kind = input.kind();
            kinds_seen |= @as(u16, 1) << @intCast(@backingInt(kind));
            highest = highest.max(kind);
            limit = limit.min(kind.maxSharedKind());
            bounds = bounds.join(input.clippedBounds());
            const summary = &s.layers.items[0].summary;
            try testing.expectEqualSlices(u8, std.mem.asBytes(&bounds), std.mem.asBytes(&summary.bounds));
            try testing.expectEqual(highest, summary.max_kind);
            try testing.expectEqual(limit, summary.max_shared_kind);
            try testing.expectEqual(kinds_seen, s.staged_mask);
            try testing.expectEqual(0, s.len());
        }
        try s.popLayer();
        try testing.expectEqual(0, s.staged_mask);
        try testing.expectEqual(109, s.len());
        try s.finish();
    }
}

test "scene staged sprites stamp the complete tail at every possible first texture inversion" {
    var s = Scene.init(testing.allocator);
    defer s.deinit();
    const sprite_kind = @backingInt(PrimitiveKind.monochrome_sprite);
    // The second layer shares an order, the third overlaps it and the
    // fourth is disjoint. Its smaller order must also freeze the prefix.
    for (0..10) |inversion| {
        s.clear();
        for ([_]f32{ 0, 32, 32, 64 }, [_]u32{ 1, 1, 2, 1 }, 0..) |x, order, layer| {
            try s.pushLayer();
            for (0..9) |i| {
                const texture: u32 = if (layer == 1 and i == inversion)
                    0
                else
                    @intCast(1 + (layer % 2) * 9 + i);
                var sprite = mono(x, texture);
                sprite.order = std.math.maxInt(u32);
                try s.insertPrimitive(sprite);
            }
            try s.popLayer();
            for (s.monochrome_sprites.items[layer * 9 ..]) |sprite| try testing.expectEqual(order, sprite.order);
            const expected: usize = if (layer == 0)
                9
            else if (inversion < 9)
                9 + inversion
            else
                @as(usize, @min(3, layer + 1)) * 9;
            try testing.expectEqual(expected, s.sorted_prefix[sprite_kind]);
        }
        try s.finish();
        try testing.expectEqual(36, s.sorted_prefix[sprite_kind]);
    }
}

test "scene animations survive replay and texture sorting, sample original alpha, and choose the fastest interval" {
    const clock = Timed.init(.fromSeconds(2)).to(.{
        .translation = .init(.init(2), .init(6)),
        .scaling = .init(3, 1),
        .opacity = 0,
    });
    const center = g.point(g.px(5), g.px(5));
    const animation = SpriteAnimation.init(clock.withMaxFps(20), center, 2);
    var scene = Scene.init(testing.allocator);
    defer scene.deinit();
    var clipped = mono(40, 1);
    clipped.content_mask.bounds = square(50);
    try scene.insertAnimatedSprite(clipped, animation);
    try testing.expect(scene.animationFrameInterval() == null);
    const ops = [_]Op{ .start_layer, .{ .animated_sprite = .{ .sprite = mono(0, 9), .animation = animation } }, .end_layer };
    try scene.replayOperations(&ops, {}, noChild);
    try testing.expectEqual(50_000_000, scene.animationFrameInterval().?.nanoseconds);
    try scene.insertPrimitive(mono(30, 4));
    try scene.insertAnimatedSprite(mono(15, 1), .init(clock.withMaxFps(50), .{}, 1));
    try testing.expectEqual(20_000_000, scene.animationFrameInterval().?.nanoseconds);
    scene.advanceAnimations(.fromSeconds(1));
    try testing.expect(scene.monochrome_sprites.items[0].transformation.eql(.{}));
    try scene.finish();
    const sorted = scene.monochrome_sprites.items;
    try testing.expectEqual(1, sorted[0].animation.value);
    try testing.expectEqual(SpriteAnimationId.NONE, sorted[1].animation);
    try testing.expectEqual(0, sorted[2].animation.value);
    for (0..2) |_| {
        scene.advanceAnimations(.fromSeconds(1));
        try testing.expectEqual(@as(f32, 0.4), sorted[0].color.a);
        try testing.expectEqual(@as(f32, 0.8), sorted[1].color.a);
        try testing.expectEqual(@as(f32, 0.4), sorted[2].color.a);
        try testing.expectEqual([2]f32{ 1, 3 }, sorted[0].transformation.translation);
        try testing.expectEqual([2]f32{ -8, 6 }, sorted[2].transformation.translation);
        try testing.expectEqual(@as(f32, 2), sorted[2].transformation.rotation_scale[0][0]);
    }
    scene.advanceAnimations(.fromSeconds(2));
    try testing.expectEqual(@as(f32, 0.8), sorted[2].color.a);
    try testing.expect(sorted[2].transformation.eql(.{}));
    try scene.insertAnimatedSprite(mono(50, 8), .init(clock, .{}, 1));
    try testing.expectEqual(Duration.zero, scene.animationFrameInterval().?);
    scene.clear();
    try testing.expect(scene.animationFrameInterval() == null);
}

test "scene path order is stable across flat replay and independently owned operation clones" {
    var scene = Scene.init(testing.allocator);
    defer scene.deinit();
    var first = primitiveOp(try paintedSquare(testing.allocator, 0, color.red()));
    var ops = [_]Op{ .start_layer, first.clone(), .end_layer };
    first.deinit();
    defer for (&ops) |*op| op.deinit();
    const p = &ops[1].primitive;
    var layer = OpenLayer.init(0);
    layer.recordPrimitive(p, p.clippedBounds());
    layer.finish(&ops);
    var second = try paintedSquare(testing.allocator, 20, color.blue());
    defer second.deinit();
    var third = try paintedSquare(testing.allocator, 20, color.green());
    defer third.deinit();
    for (0..2) |_| {
        scene.clear();
        try scene.insertPrimitive(underline(0));
        try scene.replayOperations(&ops, {}, noChild);
        try scene.insertPrimitive(second);
        try scene.insertPrimitive(third);
        try expectBatches(&scene, &.{ "paths (2)", "underlines (1)", "paths (1)" });
        for (scene.paths.items, [_]u32{ 1, 1, 2 }, [_]color.Hsla{ color.blue(), color.green(), color.red() }) |path, order, fill| {
            try testing.expectEqual(order, path.order);
            try testing.expect(path.paint.color.solid.eql(fill));
            try testing.expect(path.tileCount() > 0);
        }
    }
}

test "scene depth is exact across power of two boundaries and saturates at the f32 limit" {
    try testing.expectEqual(@as(f32, 1), quadDepthScale(0));
    for (0..24) |bits| {
        const n = @as(usize, 1) << @intCast(bits);
        const previous = quadDepthScale(n - 1);
        const scale = quadDepthScale(n);
        try testing.expectEqual(previous * 0.5, scale);
        try testing.expectEqual(@as(f32, 0.5), quadDepth(@intCast(n - 1), scale));
        try testing.expectEqual(@as(f32, 1), quadDepth(@intCast(2 * n - 1), scale));
    }
    const scale = quadDepthScale(std.math.maxInt(usize));
    try testing.expectEqual(quadDepthScale((1 << 24) - 1), scale);
    try testing.expectEqual(@as(f32, 1), quadDepth(std.math.maxInt(u32), scale));
}

test "scene random paint order, stable texture sort and maximal batch ranges match an independent merge" {
    const Entry = struct {
        order: u32,
        kind: PrimitiveKind,
        x: f32,
        texture: ?AtlasTextureId,

        fn less(_: void, a: @This(), b: @This()) bool {
            if (a.order != b.order) return a.order < b.order;
            if (a.kind != b.kind) return @backingInt(a.kind) < @backingInt(b.kind);
            return if (a.texture) |id| id.index < b.texture.?.index else false;
        }

        fn sameBatch(a: @This(), b: @This()) bool {
            return a.kind == b.kind and std.meta.eql(a.texture, b.texture);
        }
    };
    var scene = Scene.init(testing.allocator);
    defer scene.deinit();
    var generator = std.Random.DefaultPrng.init(0x8033604e6b36262f);
    const rng = generator.random();
    var entries: [192]Entry = undefined;
    for (0..64) |_| {
        scene.clear();
        const n = rng.intRangeAtMost(usize, 1, entries.len);
        for (entries[0..n], 0..) |*entry, i| {
            // A unique fractional offset lets us observe the order of ties.
            const x = @as(f32, @floatFromInt(rng.uintLessThan(u16, 256))) + @as(f32, @floatFromInt(i)) / 256;
            const texture = rng.uintLessThan(u32, 4);
            const p: Primitive = switch (rng.uintLessThan(u8, 7)) {
                0 => .from(shadow(x)),
                1 => .from(quad(x)),
                2 => .from(underline(x)),
                3 => .from(mono(x, texture)),
                4 => .from(subpixel(x, texture)),
                5 => .from(polychrome(x, texture)),
                else => .from(viewAt(i, .FIRST, x)),
            };
            try scene.insertPrimitive(p);
            var order: u32 = 1;
            for (entries[0..i]) |prior| {
                if (@abs(x - prior.x) >= 10) continue;
                const needs_step = @backingInt(prior.kind) > @backingInt(p.kind().maxSharedKind());
                order = @max(order, prior.order + @as(u32, @intFromBool(needs_step)));
            }
            entry.* = .{
                .order = order,
                .kind = p.kind(),
                .x = x,
                .texture = switch (p) {
                    .monochrome_sprite => |s| s.tile.texture_id,
                    .subpixel_sprite => |s| s.tile.texture_id,
                    .polychrome_sprite => |s| s.tile.texture_id,
                    else => null,
                },
            };
        }
        // A single stable sort of the full stream followed by run-length
        // grouping is independent of the scene's nine per-kind cursors.
        std.mem.sort(Entry, entries[0..n], {}, Entry.less);
        try scene.finish();
        var cursor: usize = 0;
        var starts: [kinds.len]usize = @splat(0);
        var iter = scene.batches();
        while (iter.next()) |batch| {
            try testing.expect(cursor < n);
            const first = entries[cursor];
            var end = cursor + 1;
            while (end < n and first.sameBatch(entries[end])) end += 1;
            const offset = &starts[@backingInt(first.kind)];
            try testing.expectEqual(Range{ .start = offset.*, .end = offset.* + (end - cursor) }, batch.range());
            offset.* = batch.range().end;
            switch (batch) {
                inline else => |value, tag| {
                    const name = @tagName(tag);
                    try testing.expectEqualStrings(@tagName(first.kind), name[0 .. name.len - 1]);
                    if (@TypeOf(value) == SpriteBatch) try testing.expect(value.texture_id.eql(first.texture.?));
                    const instances = @field(scene, name).items;
                    for (instances[batch.range().start..batch.range().end], entries[cursor..end]) |*item, expected| {
                        try testing.expectEqual(expected.order, item.order);
                        try testing.expectEqual(expected.x, item.bounds.origin.x.value);
                    }
                },
            }
            cursor = end;
        }
        try testing.expectEqual(n, cursor);
    }
}

test "scene maximum draw order is distinct from an exhausted iterator" {
    var scene = Scene.init(testing.allocator);
    defer scene.deinit();
    var q = quad(0);
    q.order = std.math.maxInt(u32);
    try scene.quads.append(testing.allocator, q);
    var line = underline(0);
    line.order = q.order;
    try scene.underlines.append(testing.allocator, line);
    try expectBatches(&scene, &.{ "quads (1)", "underlines (1)" });
}

test "scene compact and wide sort keys match a stable reference including constant high bits" {
    const Entry = struct {
        order: u32,
        texture: u32,
        source: u32,

        fn less(_: void, a: @This(), b: @This()) bool {
            return if (a.order == b.order) a.texture < b.texture else a.order < b.order;
        }
    };
    var generator = std.Random.DefaultPrng.init(0x7603_accd);
    const rng = generator.random();
    var scratch: std.ArrayList(SortKey) = .empty;
    defer scratch.deinit(testing.allocator);
    var sprites: [513]MonochromeSprite = undefined;
    var expected: [sprites.len]Entry = undefined;
    // Vary just one field, both fields up to the histogram boundary, a
    // ninth bit, and both full-width fields. Include low-bit holes and ties.
    for ([_][2]u32{
        .{ 0, 7 }, .{ 15, 0 }, .{ 13, 15 }, .{ 31, 15 }, .{ 0xffff_ffff, 0xffff_ffff },
    }) |masks| {
        for ([_]usize{ 31, 32, sprites.len }) |n| {
            for (sprites[0..n], expected[0..n], 0..) |*sprite, *entry, i| {
                const order = rng.int(u32) | ~masks[0];
                const texture = rng.int(u32) | ~masks[1];
                sprite.* = mono(0, texture);
                sprite.order = order;
                sprite.tile.tile_id.value = @intCast(i);
                entry.* = .{ .order = order, .texture = texture, .source = @intCast(i) };
            }
            std.mem.sort(Entry, expected[0..n], {}, Entry.less);
            try sortInPlace(.monochrome_sprite, testing.allocator, sprites[0..n], &scratch, 0);
            for (sprites[0..n], expected[0..n]) |*sprite, entry| {
                try testing.expectEqual(entry.order, sprite.order);
                try testing.expectEqual(entry.texture, sprite.tile.texture_id.index);
                try testing.expectEqual(entry.source, sprite.tile.tile_id.value);
            }
        }
    }
}

test "scene direct repetitions stop at ordinary and flat layers, mask changes and inversions" {
    var scene = Scene.init(testing.allocator);
    defer scene.deinit();
    try scene.quads.ensureTotalCapacityPrecise(scene.allocator, 16);
    var ops = [_]Op{ .start_layer, primitiveOp(underline(0)), .end_layer };
    var flat = OpenLayer.init(0);
    flat.recordPrimitive(&ops[1].primitive, square(0));
    flat.finish(&ops);
    for (0..3) |_| {
        scene.clear();
        try scene.insertPrimitive(quad(0));
        try scene.insertPrimitive(quad(0));
        try scene.pushLayer();
        try scene.insertPrimitive(quad(0));
        try scene.insertPrimitive(underline(0));
        try testing.expectEqual(2, scene.quads.items.len);
        try scene.popLayer();
        try scene.insertPrimitive(quad(0));
        try testing.expectEqual(2, scene.quads.items[3].order);
        try scene.replayOperations(&ops, {}, noChild);
        try scene.insertPrimitive(quad(0));
        try testing.expectEqual(3, scene.quads.items[4].order);
        try scene.insertPrimitive(quad(20));
        try scene.insertPrimitive(quad(20));
        try testing.expectEqual(5, scene.sorted_prefix[@backingInt(PrimitiveKind.quad)]);
        try scene.finish();
        // The initial two draws and the first layer share order one.
        // Stable sorting leaves them ahead of the two disjoint draws.
        for (scene.quads.items, [_]f32{ 0, 0, 0, 20, 20, 0, 0 }, [_]u32{ 1, 1, 1, 1, 1, 2, 3 }) |q, x, order| {
            try testing.expectEqual(x, q.bounds.left().value);
            try testing.expectEqual(order, q.order);
        }
        try scene.insertPrimitive(quad(0));
        try testing.expectEqual(3, scene.quads.items[7].order);
    }
    scene.clear();
    try scene.insertPrimitive(underline(20));
    var wide = quad(0);
    wide.bounds.size.width = .init(30);
    try scene.insertPrimitive(wide);
    wide.content_mask.bounds = square(20);
    try scene.insertPrimitive(wide);
    wide.content_mask.bounds = square(30);
    try testing.expect(!try scene.tryInsertPrimitive(.from(wide)));
    try testing.expectEqual(1, scene.quads.items[0].order);
    try testing.expectEqual(2, scene.quads.items[1].order);
}

test "scene mixed repeated draws agree with independent spatial inserts across frame divergence" {
    var scene = Scene.init(testing.allocator);
    defer scene.deinit();
    var orders = tree.BoundsTree.init(testing.allocator);
    defer orders.deinit();
    var gen = std.Random.DefaultPrng.init(0xd165dd0);
    const rng = gen.random();
    for (0..24) |frame| {
        scene.clear();
        orders.clear();
        for (0..72) |run| {
            const x: f32 = if (run < 8) -0.0 else @floatFromInt(rng.int(i5));
            const k = if (run < 8) run % 4 else rng.uintLessThan(usize, 4);
            const p: Primitive = switch (k) {
                0 => .{ .shadow = shadow(x) },
                1 => .{ .quad = quad(x) },
                2 => .{ .underline = underline(x) },
                else => .{ .monochrome_sprite = mono(x, @intCast(frame)) },
            };
            const count = rng.uintLessThan(usize, 12) + 1;
            for (0..count) |_| {
                const expected = try orders.insert(p.clippedBounds(), p.kind(), p.kind().maxSharedKind());
                try scene.insertPrimitive(p);
                switch (p) {
                    inline .shadow, .quad, .underline, .monochrome_sprite => |_, kind| {
                        const list = &@field(scene, listName(kind));
                        try testing.expectEqual(expected, list.items[list.items.len - 1].order);
                    },
                    else => unreachable,
                }
            }
        }
        try scene.finish();
    }
}

test "scene direct quad growth and order allocation failures preserve the borrowed payload" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
    var scene = Scene.init(failing.allocator());
    defer scene.deinit();
    try scene.quads.ensureTotalCapacityPrecise(scene.allocator, 1);
    var input = quad(1.25);
    input.order = 901;
    input.border_style = .dashed;
    input.background = .from(color.red());
    input.border_color = color.red().alpha(0.375);
    input.border_widths = .all(.init(0.625));
    input.corner_radii = .all(.init(1.75));
    try scene.insertPrimitive(input);
    var expected = input;
    expected.order = 1;

    // The second draw must relocate the borrowed slot. The third fits in
    // the enlarged list but takes the order cache past its inline entries.
    for (1..3) |n| {
        if (n == 2) try scene.quads.ensureUnusedCapacity(scene.allocator, 1);
        failing.fail_index = failing.alloc_index;
        try testing.expectError(error.OutOfMemory, scene.insertPrimitive(&scene.quads.items[0]));
        try testing.expectEqual(n, scene.quads.items.len);
        try testing.expectEqual(n, scene.sorted_prefix[@backingInt(PrimitiveKind.quad)]);
        for (scene.quads.items) |item| try testing.expectEqualDeep(expected, item);
        failing.fail_index = std.math.maxInt(usize);
        try scene.insertPrimitive(&scene.quads.items[0]);
    }
    try scene.finish();
    try testing.expectEqual(3, scene.quads.items.len);
    for (scene.quads.items) |item| try testing.expectEqualDeep(expected, item);
}

test "scene dense sprite permutation preserves whole instances and rejects late high-bit changes" {
    @setEvalBranchQuota(8192);
    var generator = std.Random.DefaultPrng.init(0xfa7d_597e);
    const rng = generator.random();
    var scratch: std.ArrayList(SortKey) = .empty;
    defer scratch.deinit(testing.allocator);
    const len = 257;
    try scratch.resize(testing.allocator, len);
    inline for (.{ PrimitiveKind.monochrome_sprite, PrimitiveKind.subpixel_sprite, PrimitiveKind.polychrome_sprite }) |kind| {
        const T = Instance(kind);
        const Reference = struct {
            fn less(_: void, a: T, b: T) bool {
                if (a.order != b.order) return a.order < b.order;
                return a.tile.texture_id.index < b.tile.texture_id.index;
            }
        };
        for (0..3) |pass| {
            var items: [len]T = undefined;
            for (&items, 0..) |*sprite, i| {
                const x: f32 = @floatFromInt(i);
                const texture = (rng.int(u32) & 0xb) | 0x7fff_fff0;
                sprite.* = switch (kind) {
                    .monochrome_sprite => mono(x, texture),
                    .subpixel_sprite => subpixel(x, texture),
                    .polychrome_sprite => polychrome(x, texture),
                    else => unreachable,
                };
                sprite.order = (rng.int(u32) & 0xd) | 0xffff_fff0;
                // The format is payload, not a tertiary ordering key.
                sprite.tile.texture_id.kind = if (i % 2 == 0) .polychrome else .subpixel;
                sprite.tile.tile_id.value = @intCast(i);
            }
            if (pass == 1) items[len - 1].order ^= 0x10;
            if (pass == 2) items[len - 1].tile.texture_id.index ^= 0x8000_0000;
            var expected = items;
            const accepted = sortDenseSprites(kind, &items, scratch.items);
            try testing.expectEqual(pass == 0, accepted);
            if (!accepted) {
                try testing.expectEqualSlices(T, &expected, &items);
                try sortInPlace(kind, testing.allocator, &items, &scratch, 0);
            }
            std.mem.sort(T, &expected, {}, Reference.less);
            try testing.expectEqualSlices(T, &expected, &items);
        }
    }
}

test "scene dense sprite sort handles a full-length cycle at and beyond the u16 limit" {
    const limit = std.math.maxInt(u16);
    const sprites = try testing.allocator.alloc(MonochromeSprite, limit + 1);
    defer testing.allocator.free(sprites);
    var scratch: std.ArrayList(SortKey) = .empty;
    defer scratch.deinit(testing.allocator);
    for ([_]usize{ limit, limit + 1 }) |len| {
        for (sprites[0..len], 0..) |*sprite, i| {
            sprite.* = mono(0, if (i == 0) 15 else 0);
            sprite.order = if (i == 0) 15 else 0;
            sprite.tile.tile_id.value = @intCast(i);
        }
        try sortInPlace(.monochrome_sprite, testing.allocator, sprites[0..len], &scratch, 1);
        for (sprites[0..len], 0..) |*sprite, i|
            try testing.expectEqual((i + 1) % len, sprite.tile.tile_id.value);
    }
}

test "scene stable sort matches a comparison sort across dense histogram thresholds" {
    var generator = std.Random.DefaultPrng.init(0x9160_acd4);
    const rng = generator.random();
    var keys: [1025]SortKey = undefined;
    var expected: [keys.len]SortKey = undefined;
    for (9..13) |width| {
        const threshold = @as(usize, 1) << @intCast(width - 2);
        const mask = ((@as(u64, 1) << @intCast(width - 3)) - 1) << 32 | 7;
        for (threshold - 1..threshold + 2) |len| {
            for (keys[0..len], 0..) |*key, i| {
                // The first pair forces every varying bit. Most other entries
                // share an order and texture with at least one other entry.
                const bits = switch (i) {
                    0 => mask,
                    1 => 0,
                    else => rng.int(u64) & mask & 0x15_0000_0005,
                };
                key.* = .{ .key = ~mask | bits, .index = i };
            }
            @memcpy(expected[0..len], keys[0..len]);
            std.mem.sort(SortKey, expected[0..len], {}, SortKey.less);
            orderIndices(keys[0..len], mask);
            for (keys[0..len], expected[0..len]) |actual, reference|
                try testing.expectEqual(reference.index, actual.index);
        }
    }
}

test "scene dense histogram counters fit the last offset or use the wide fallback" {
    const limit = std.math.maxInt(u16);
    const keys = try testing.allocator.alloc(SortKey, limit + 1);
    defer testing.allocator.free(keys);
    for ([_]usize{ limit, limit + 1 }) |len| {
        // One leading high key makes both the prefix sum and the last
        // scatter advance to the exact length, with all other keys tied.
        for (keys[0..len], 0..) |*key, i|
            key.* = .{ .key = if (i == 0) 0x7ff else 0, .index = i };
        orderIndices(keys[0..len], 0x7ff);
        for (keys[0..len], 0..) |key, i| try testing.expectEqual((i + 1) % len, key.index);
    }
}

fn exerciseSceneAllocations(allocator: Allocator, path: PaintedPath) !void {
    var buffer: TestBuffer = .{};
    defer std.debug.assert(buffer.refs == 0);
    var surface = buffer.surface(0);
    defer surface.deinit();
    var scene = Scene.init(allocator);
    defer scene.deinit();
    var ops = [_]Op{ .start_layer, primitiveOp(path.clone()), primitiveOp(surface.clone()), .end_layer };
    defer for (&ops) |*op| op.deinit();
    var layer = OpenLayer.init(0);
    for (ops[1..3]) |*op| layer.recordPrimitive(&op.primitive, op.primitive.clippedBounds());
    layer.finish(&ops);
    try scene.replayOperations(&ops, {}, noChild);
    try scene.pushLayer();
    try scene.insertPrimitive(path);
    try scene.insertPrimitive(viewAt(7, .FIRST, 0));
    try scene.insertPrimitive(surface);
    try scene.pushLayer();
    try scene.replayOperations(&ops, {}, noChild);
    try scene.popLayer();
    try scene.insertPrimitive(mono(30, 8));
    try scene.insertAnimatedSprite(mono(60, 1), .init(.init(.fromSeconds(1)), .{}, 1));
    try scene.popLayer();
    try scene.finish();
    var batches = scene.batches();
    while (batches.next()) |batch| allocator.free(try batch.label(allocator));
    scene.clear();
    try scene.pushLayer();
    try scene.insertPrimitive(surface);
    try scene.insertPrimitive(path);
    // Leave resources in an open layer for deinit.
}

test "scene every allocation failure releases recorded, pending and finished paths and surface references" {
    var path = try paintedSquare(testing.allocator, 0, color.red());
    defer path.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, exerciseSceneAllocations, .{path});
    try testing.expectEqual(1, path.shared.refs);
}

test "scene staged paths survive growth from a borrowed instance and a failed tree commit" {
    var path = try paintedSquare(testing.allocator, 0, color.red());
    defer path.deinit();
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
    var scene = Scene.init(failing.allocator());
    defer scene.deinit();
    try scene.paths.ensureTotalCapacityPrecise(scene.allocator, 2);
    try scene.insertPrimitive(path);
    try scene.pushLayer();
    try scene.insertPrimitive(&scene.paths.items[0]);
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, scene.insertPrimitive(&scene.paths.items[0]));
    try testing.expectEqual(1, scene.paths.items.len);
    try testing.expectEqual(3, path.shared.refs);
    failing.fail_index = std.math.maxInt(usize);
    try scene.insertPrimitive(&scene.paths.items[0]);
    try testing.expectEqual(0, scene.layer_primitives.capacity);
    try scene.pushLayer();
    for (0..32) |_| try scene.insertPrimitive(&scene.paths.items[0]);
    try scene.popLayer();
    try scene.insertPrimitive(&scene.paths.items[0]);
    try testing.expectEqual(1, scene.paths.items.len);
    try scene.popLayer();
    try testing.expectEqual(36, scene.paths.items.len);
    for (scene.paths.items) |*p| try testing.expectEqual(path.shared, p.shared);
    scene.clear();
    try testing.expectEqual(1, path.shared.refs);

    // Force fresh tree storage while retaining all other buffers.
    scene.primitive_bounds.deinit();
    scene.primitive_bounds = .init(scene.allocator);
    try scene.pushLayer();
    try scene.insertPrimitive(path);
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, scene.popLayer());
    try testing.expectEqual(0, scene.len());
    try testing.expectEqual(2, path.shared.refs);
    failing.fail_index += 1;
    try scene.popLayer();
    try testing.expectEqual(1, scene.len());
    try testing.expectEqual(path.shared, scene.paths.items[0].shared);
    scene.clear();
    try testing.expectEqual(1, path.shared.refs);
}

test "scene layer drain resumes at the first unfinished part across tree allocation failures" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
    var scene = Scene.init(failing.allocator());
    defer scene.deinit();
    var buffer: TestBuffer = .{};
    const count = 120;
    for (0..2) |frame| {
        try scene.pushLayer();
        for (0..count) |i| {
            const x: f32 = @floatFromInt(i * 15);
            var surface = buffer.surface(x);
            defer surface.deinit();
            try scene.insertPrimitive(surface);
            try scene.insertPrimitive(viewAt(i, .FIRST, x));
            try scene.insertPrimitive(quad(x));
        }
        failing.fail_index = failing.alloc_index;
        var failures: usize = 0;
        while (true) {
            scene.popLayer() catch |err| {
                if (err != error.OutOfMemory or !failing.has_induced_failure) return err;
                try testing.expectEqual(0, frame);
                try testing.expectEqual(1, scene.layer_stack.items.len);
                if (PaintSurface.has_image_buffer) try testing.expectEqual(count, buffer.refs);
                failing.has_induced_failure = false;
                failing.fail_index += 1;
                failures += 1;
                continue;
            };
            break;
        }
        if (frame == 0) try testing.expect(failures > 2);
        try testing.expectEqual(count * 3, scene.len());
        try testing.expectEqual(count, scene.surfaces.items.len);
        try testing.expectEqual(count, scene.native_views.items.len);
        try testing.expectEqual(count, scene.quads.items.len);
        try scene.finish();
        for (scene.quads.items, 0..) |q, i| try testing.expect(q.bounds.eql(square(@floatFromInt(i * 15))));
        scene.clear();
        try testing.expectEqual(0, buffer.refs);
    }
}

test "scene failed sort can retry and sorted instances do not need scratch allocation" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var scene = Scene.init(failing.allocator());
    defer scene.deinit();
    try scene.insertPrimitive(mono(0, 9));
    failing.fail_index = failing.alloc_index;
    try scene.finish();
    try testing.expectEqual(0, scene.sort_keys.capacity);
    failing.fail_index = std.math.maxInt(usize);
    try scene.insertPrimitive(mono(10, 4));
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, scene.finish());
    try testing.expectEqual(9, scene.monochrome_sprites.items[0].tile.texture_id.index);
    failing.fail_index += 1;
    try scene.finish();
    try testing.expectEqual(4, scene.monochrome_sprites.items[0].tile.texture_id.index);
}

test "scene partial finish retries unsorted kinds and tracks appends after finish and clear" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
    var scene = Scene.init(failing.allocator());
    defer scene.deinit();
    const q = @backingInt(PrimitiveKind.quad);
    const m = @backingInt(PrimitiveKind.monochrome_sprite);
    try scene.quads.ensureTotalCapacityPrecise(scene.allocator, 3);
    try scene.sort_keys.ensureTotalCapacityPrecise(scene.allocator, 2);
    try scene.insertPrimitive(underline(0));
    try scene.insertPrimitive(quad(0));
    try scene.insertPrimitive(quad(20));
    try scene.pushLayer();
    for (0..64) |i| try scene.insertPrimitive(mono(40, @intCast(3 - i % 4)));
    try scene.popLayer();
    try testing.expectEqual(1, scene.sorted_prefix[q]);
    try testing.expectEqual(1, scene.sorted_prefix[m]);

    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, scene.finish());
    try testing.expectEqual(2, scene.sorted_prefix[q]);
    try testing.expectEqual(1, scene.sorted_prefix[m]);
    try testing.expectEqual(20, scene.quads.items[0].bounds.left().value);
    try testing.expectEqual(3, scene.monochrome_sprites.items[0].tile.texture_id.index);
    failing.fail_index += 1;
    try scene.finish();
    try testing.expectEqual(64, scene.sorted_prefix[m]);
    for (scene.monochrome_sprites.items, 0..) |sprite, i| {
        try testing.expectEqual(@as(u32, @intCast(i / 16)), sprite.tile.texture_id.index);
    }
    // A second finish and a new, smaller inversion both fit existing storage.
    try scene.finish();
    try scene.insertPrimitive(quad(21));
    try testing.expectEqual(2, scene.sorted_prefix[q]);
    try scene.finish();
    try testing.expectEqual(21, scene.quads.items[1].bounds.left().value);
    try testing.expectEqual(3, scene.sorted_prefix[q]);
    scene.clear();
    for (scene.sorted_prefix) |prefix| try testing.expectEqual(0, prefix);
    try scene.insertPrimitive(quad(0));
    try scene.finish();
    try testing.expectEqual(1, scene.sorted_prefix[q]);
}

test "scene copies a borrowed quad across growth without changing its source or prefix" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
    var scene = Scene.init(failing.allocator());
    defer scene.deinit();
    try scene.quads.ensureTotalCapacityPrecise(scene.allocator, 1);
    var initial = quad(7);
    initial.order = 93;
    initial.background = .from(color.red());
    for (0..3) |_| {
        scene.clear();
        try scene.insertPrimitive(&initial);
        for (0..32) |_| try scene.insertPrimitive(&scene.quads.items[0]);
        try scene.finish();
        try testing.expectEqual(93, initial.order);
        try testing.expectEqual(33, scene.quads.items.len);
        // Overlapping quads share a draw order, unlike textured sprites.
        var expected = initial;
        expected.order = 1;
        for (scene.quads.items) |item| try testing.expectEqualDeep(expected, item);
    }
}

test "scene typed path insert retains only after reservation and survives borrowing across growth" {
    var path = try paintedSquare(testing.allocator, 0, color.red());
    defer path.deinit();
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
    var scene = Scene.init(failing.allocator());
    defer scene.deinit();
    try scene.paths.ensureTotalCapacityPrecise(scene.allocator, 1);
    // Fail the first tree page after reserving the destination.
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, scene.insertPrimitive(&path));
    try testing.expectEqual(0, scene.len());
    try testing.expectEqual(1, path.shared.refs);
    failing.fail_index += 1;
    try scene.insertPrimitive(&path);
    try testing.expectEqual(2, path.shared.refs);
    // The next reservation must relocate the very array we borrowed from.
    try testing.expectError(error.OutOfMemory, scene.insertPrimitive(&scene.paths.items[0]));
    try testing.expectEqual(1, scene.len());
    try testing.expectEqual(2, path.shared.refs);
    failing.fail_index += 1;
    try scene.insertPrimitive(&scene.paths.items[0]);
    try scene.finish();
    try testing.expectEqual(3, path.shared.refs);
    for (scene.paths.items) |*p| {
        try testing.expectEqual(path.shared, p.shared);
        try testing.expectEqual(1, p.order);
    }
    scene.clear();
    try testing.expectEqual(1, path.shared.refs);
}

test "scene two-pass radix sort matches stable comparison sort across widths 9 to 16 and sparse inputs" {
    var generator = std.Random.DefaultPrng.init(0x5a17_c301);
    const rng = generator.random();
    var keys: [1025]SortKey = undefined;
    var expected: [keys.len]SortKey = undefined;
    for ([_]usize{ 63, 64, 65, 256, 1025 }) |len| {
        for ([_]struct { order_mask: u32, tex_mask: u32 }{
            .{ .order_mask = 0x1ff, .tex_mask = 0 },
            .{ .order_mask = 0xfff, .tex_mask = 0x7 },
            .{ .order_mask = 0x3fff, .tex_mask = 0x3 },
            .{ .order_mask = 0xff00, .tex_mask = 0 },
            .{ .order_mask = 0x0f00, .tex_mask = 0x000f },
            .{ .order_mask = 0xffff, .tex_mask = 0 },
        }) |spec| {
            const mask: u64 = (@as(u64, spec.order_mask) << 32) | spec.tex_mask;
            for (keys[0..len], 0..) |*k, i| {
                const bits = switch (i) {
                    0 => mask,
                    1 => 0,
                    else => rng.int(u64) & mask,
                };
                k.* = .{ .key = ~mask | bits, .index = i };
            }
            @memcpy(expected[0..len], keys[0..len]);
            std.mem.sort(SortKey, expected[0..len], {}, SortKey.less);
            orderIndices(keys[0..len], mask);
            for (keys[0..len], expected[0..len]) |actual, reference| {
                try testing.expectEqual(reference.index, actual.index);
            }
        }
    }
    // Zero varying bits preserves original indices without touching order.
    for (keys[0..64], 0..) |*k, i| k.* = .{ .key = 0xdead_beef_cafe_babe, .index = i };
    orderIndices(keys[0..64], 0);
    for (keys[0..64], 0..) |k, i| try testing.expectEqual(i, k.index);
}

test "direct scene replay matches freshly clipped draws across masks, layer changes and paint mutations" {
    @setEvalBranchQuota(8192);
    const a = testing.allocator;
    var replay = Scene.init(a);
    defer replay.deinit();
    const full = rectFromAxes(.{ -50, -10 }, .{ 200, 40 });
    for (0..28) |pass| {
        replay.clear();
        var fresh = Scene.init(a);
        defer fresh.deinit();
        const animated: f32 = @as(f32, @floatFromInt(pass)) / 32;
        const changed = (pass / 2) % 7;
        const count: usize = if (changed == 5) 13 else 93;
        for (0..count) |i| {
            if (changed == 3 and i == 22) {
                try fresh.pushLayer();
                try replay.pushLayer();
            }
            const x: f32 = if (changed == 4 and i >= 60) 77.25 else @as(f32, @floatFromInt(i % 13)) * 3;
            const mask = if (changed == 1 and i == 51)
                square(x + 8)
            else if (changed == 2 and i == 37)
                square(x + 15)
            else if (changed == 6)
                rectFromAxes(.{ 0, -10 }, .{ 80, 20 })
            else
                full;
            const input: Primitive = switch (i % 4) {
                0 => .{ .quad = quad(x) },
                1 => .{ .shadow = shadow(x) },
                2 => .{ .underline = underline(x) },
                else => .{ .polychrome_sprite = polychrome(x, @intCast((pass + i) % 7)) },
            };
            switch (input) {
                inline .quad, .shadow, .underline, .polychrome_sprite => |value, k| {
                    var p = value;
                    p.order = @intCast(pass + 91);
                    p.content_mask.bounds = mask;
                    switch (k) {
                        .quad => {
                            p.border_color = color.red().alpha(animated);
                            p.background = .from(p.border_color);
                            p.corner_radii = .all(.init(animated));
                        },
                        .shadow => p.blur_radius = .init(animated),
                        .underline => p.wave_thickness = .init(animated),
                        .polychrome_sprite => p.opacity = animated,
                        else => unreachable,
                    }
                    // Bypass the optimized
                    // intersection in the reference frame.
                    const clipped = p.bounds.intersect(mask);
                    if (!clipped.isEmpty()) try fresh.insertVisible(k, &p, clipped);
                    if (pass % 2 == 0) {
                        try replay.insertPrimitive(p);
                    } else {
                        try replay.insertPrimitive(&p);
                    }
                },
                else => unreachable,
            }
            if (changed == 3 and i == 30) {
                try fresh.popLayer();
                try replay.popLayer();
            }
        }
        try fresh.finish();
        try replay.finish();
        try testing.expectEqualDeep(fresh.quads.items, replay.quads.items);
        try testing.expectEqualDeep(fresh.shadows.items, replay.shadows.items);
        try testing.expectEqualDeep(fresh.underlines.items, replay.underlines.items);
        try testing.expectEqualDeep(fresh.polychrome_sprites.items, replay.polychrome_sprites.items);
        var expected = fresh.batches();
        var actual = replay.batches();
        while (expected.next()) |batch| try testing.expectEqualDeep(batch, actual.next().?);
        try testing.expect(actual.next() == null);
    }
}
