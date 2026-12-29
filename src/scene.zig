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
const BoundsTree = tree.BoundsTree;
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
        inline for (@typeInfo(Primitive).@"union".field_names) |name| {
            if (@FieldType(Primitive, name) == T) return @unionInit(Primitive, name, value);
        }
        @compileError(@typeName(T) ++ " is not a scene primitive");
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
            .path => |*p| p.paint.content_mask,
            inline else => |*p| p.content_mask,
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
        return self.transformation().transformBounds(self.bounds()).intersect(self.contentMask().bounds);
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

    fn include(self: *Summary, kind: PrimitiveKind, clipped: Rect) void {
        self.bounds = self.bounds.join(clipped);
        self.max_kind = self.max_kind.max(kind);
        self.max_shared_kind = self.max_shared_kind.min(kind.maxSharedKind());
    }
};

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

// One index chain per layer lets a parent resume painting after a nested
// layer without copying the child or allocating a separate list per layer.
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
        self.native_view_paint_order.clearRetainingCapacity();
        self.primitive_bounds.clear();
        for (self.paths.items) |*p| p.deinit();
        for (self.surfaces.items) |*s| s.deinit();
        inline for (kinds) |k| @field(self, listName(k)).clearRetainingCapacity();
        self.animations.clearRetainingCapacity();
        self.sort_keys.clearRetainingCapacity();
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
            for (self.layers.items) |*layer| {
                while (layer.first != null) try self.insertLayerPart(layer);
            }
            self.layers.clearRetainingCapacity();
            self.layer_primitives.clearRetainingCapacity();
            self.pending_counts = .{};
        }
        _ = self.layer_stack.pop();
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
    pub fn insertPrimitive(self: *Scene, value: anytype) InsertError!void {
        _ = try self.tryInsertPrimitive(Primitive.from(value));
    }

    /// Reports whether a borrowed primitive survived clipping.
    pub fn tryInsertPrimitive(self: *Scene, primitive: Primitive) InsertError!bool {
        const clipped = primitive.clippedBounds();
        if (clipped.isEmpty()) return false;
        try self.insertVisible(&primitive, clipped);
        return true;
    }

    fn insertVisible(self: *Scene, primitive: *const Primitive, clipped: Rect) InsertError!void {
        const kind = primitive.kind();
        const placement: ?Placement = if (primitive.* == .native_view) blk: {
            const view = &primitive.native_view;
            for (self.native_view_paint_order.items) |seen| {
                if (seen.id.eql(view.id)) break :blk null;
            }
            try self.native_view_paint_order.ensureUnusedCapacity(self.allocator, 1);
            break :blk .{ .id = view.id, .hitbox_id = view.hitbox_id };
        } else null;

        if (self.layer_stack.getLastOrNull()) |layer_ix| {
            try self.layer_primitives.ensureUnusedCapacity(self.allocator, 1);
            switch (kind) {
                inline else => |k| {
                    const pending = &@field(self.pending_counts, listName(k));
                    try @field(self, listName(k)).ensureUnusedCapacity(self.allocator, pending.* + 1);
                    pending.* += 1;
                },
            }
            const layer = &self.layers.items[layer_ix];
            layer.summary.include(kind, clipped);
            layer.has_native_view = layer.has_native_view or kind == .native_view;
            const ix = self.layer_primitives.items.len;
            self.layer_primitives.appendAssumeCapacity(.{ .primitive = primitive.clone() });
            if (layer.first == null) {
                layer.first = ix;
            } else {
                self.layer_primitives.items[layer.last].next = ix;
            }
            layer.last = ix;
        } else {
            try self.reserveOne(kind);
            const order = try self.primitive_bounds.insert(clipped, kind, kind.maxSharedKind());
            self.pushOwned(primitive.clone(), order);
        }
        if (placement) |p| self.native_view_paint_order.appendAssumeCapacity(p);
    }

    fn reserveOne(self: *Scene, kind: PrimitiveKind) Allocator.Error!void {
        switch (kind) {
            inline else => |k| try @field(self, listName(k)).ensureUnusedCapacity(self.allocator, 1),
        }
    }

    fn pushOwned(self: *Scene, primitive: Primitive, order: DrawOrder) void {
        switch (primitive) {
            inline else => |instance, k| {
                const p = @field(self, listName(k)).addOneAssumeCapacity();
                p.* = instance;
                p.order = order;
            },
        }
    }

    /// Only visible sprites receive an animation slot. Scene-local IDs
    /// replace any IDs from a previous replay of the same recording.
    pub fn insertAnimatedSprite(self: *Scene, sprite: MonochromeSprite, animation: SpriteAnimation) AnimationError!void {
        var primitive = Primitive.from(sprite);
        const clipped = primitive.clippedBounds();
        if (clipped.isEmpty()) return;
        if (self.animations.items.len >= SpriteAnimationId.NONE.value) return error.TooManyAnimations;
        try self.animations.ensureUnusedCapacity(self.allocator, 1);
        primitive.monochrome_sprite.animation.value = @intCast(self.animations.items.len);
        try self.insertVisible(&primitive, clipped);
        var retained = animation;
        retained.base_color = sprite.color;
        self.animations.appendAssumeCapacity(retained);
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
                .primitive => |*primitive| _ = try self.tryInsertPrimitive(primitive.*),
                .animated_sprite => |*a| try self.insertAnimatedSprite(a.sprite, a.animation),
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
                    if (header.len != 0) {
                        const order = try self.primitive_bounds.insert(header.bounds, header.max_kind, header.max_shared_kind);
                        for (operations[index..][0..header.len]) |*body| {
                            if (body.* != .primitive or body.primitive == .native_view) return error.InvalidFlatLayer;
                            try self.reserveOne(body.primitive.kind());
                            self.pushOwned(body.primitive.clone(), order);
                        }
                    }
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
            try sortInPlace(k, self.allocator, @field(self, listName(k)).items, &self.sort_keys);
        }
        self.keepFirstPaintedNativeViews();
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

/// Compare compact keys, breaking ties by insertion index. Follow cycles
/// to move each displaced instance just once, without retaining its payload.
fn sortInPlace(
    comptime kind: PrimitiveKind,
    allocator: Allocator,
    instances: []@FieldType(Primitive, @tagName(kind)),
    scratch: *std.ArrayList(SortKey),
) Allocator.Error!void {
    var previous: u64 = 0;
    for (instances) |*p| {
        const key = sortKey(kind, p);
        if (key < previous) break;
        previous = key;
    } else return;

    try scratch.resize(allocator, instances.len);
    const keys = scratch.items;
    for (keys, instances, 0..) |*key, *p, i| key.* = .{ .key = sortKey(kind, p), .index = i };
    std.mem.sortUnstable(SortKey, keys, {}, SortKey.less);
    for (keys, 0..) |*key, start| {
        if (key.index == start) continue;
        const displaced = instances[start];
        var target = start;
        while (true) {
            const source = keys[target].index;
            keys[target].index = target;
            if (source == start) break;
            instances[target] = instances[source];
            target = source;
        }
        instances[target] = displaced;
    }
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
                cursor.* += 1;
                while (cursor.* < items.len) : (cursor.* += 1) {
                    const item = &items[cursor.*];
                    if (key(item.order, k) >= second) break;
                    if (textured and !item.tile.texture_id.eql(texture)) break;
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
