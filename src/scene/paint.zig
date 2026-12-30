//! Scene instances, animation metadata and path uploads. Zig rewrite under
//! Apache-2.0 of crates/gpui/src/scene.rs in zed-industries/gpui at
//! 8033604e6b36262fd4548998ff5d0091d824ff37. Hitbox queries follow
//! crates/gpui/src/window.rs. The shader strides come from
//! crates/gpui_renderer_wgpu/src/wgpu_renderer.rs.

const std = @import("std");
const builtin = @import("builtin");
const g = @import("../geometry.zig");
const transform = @import("../transformation.zig");
const color = @import("../color.zig");
const style = @import("../style.zig");
const path = @import("../path.zig");
const AtlasTile = @import("../atlas.zig").AtlasTile;
const Allocator = std.mem.Allocator;
const ScaledPixels = g.ScaledPixels;
const Rect = g.Bounds(ScaledPixels);
const Mask = style.ContentMask(ScaledPixels);
const Edges = g.Edges(ScaledPixels);
const Corners = g.Corners(ScaledPixels);
const Hsla = color.Hsla;
const Background = color.Background;
const Matrix = transform.TransformationMatrix;

/// Overlapping instances are drawn in increasing order, then by kind.
pub const DrawOrder = u32;

/// A shader boolean occupies one initialized word, including its high bytes.
pub const PaddedBool32 = enum(u32) {
    no = 0,
    yes = 1,

    pub fn from(value: bool) PaddedBool32 {
        return if (value) .yes else .no;
    }

    pub fn asBool(self: PaddedBool32) bool {
        return self == .yes;
    }
};

/// A rectangle with independent corner radii and edge widths.
pub const Quad = struct {
    order: DrawOrder = 0,
    border_style: style.BorderStyle = .solid,
    bounds: Rect = .{},
    content_mask: Mask = .{},
    background: Background = .{},
    border_color: Hsla = .{},
    corner_radii: Corners = .{},
    border_widths: Edges = .{},
};

/// Straight or wavy decoration in device pixels.
pub const Underline = struct {
    order: DrawOrder = 0,
    /// Unrounded thickness determines the wave's period and amplitude.
    wave_thickness: ScaledPixels = .{},
    bounds: Rect,
    content_mask: Mask,
    color: Hsla = .{},
    thickness: ScaledPixels = .{},
    wavy: PaddedBool32 = .no,
};

/// The shape can differ from the extent drawn for its blur.
pub const Shadow = struct {
    order: DrawOrder = 0,
    blur_radius: ScaledPixels = .{},
    bounds: Rect,
    corner_radii: Corners = .{},
    content_mask: Mask,
    color: Hsla = .{},
    shape_bounds: Rect = .{},
    shape_corner_radii: Corners = .{},
    inset: PaddedBool32 = .no,
    pad: u32 = 0,
};

/// Scene-local index stored in the word ignored by sprite shaders.
pub const SpriteAnimationId = extern struct {
    value: u32 = std.math.maxInt(u32),

    pub const NONE: SpriteAnimationId = .{};
};

/// One monochrome atlas mask tinted and transformed at presentation time.
pub const MonochromeSprite = struct {
    order: DrawOrder = 0,
    animation: SpriteAnimationId = .NONE,
    tile: AtlasTile,
    bounds: Rect,
    content_mask: Mask,
    color: Hsla = .{},
    transformation: Matrix = .{},
};

/// The center is logical. Scene.finish resolves the final instance index.
pub const SpriteAnimation = struct {
    transformation: transform.TimedTransformation,
    center: g.Point(g.Pixels),
    scale_factor: f32,
    base_color: Hsla = .{},
    sprite_index: usize = std.math.maxInt(usize),

    pub fn init(transformation: transform.TimedTransformation, center: g.Point(g.Pixels), scale_factor: f32) SpriteAnimation {
        return .{ .transformation = transformation, .center = center, .scale_factor = scale_factor };
    }
};

/// A mask carrying separate subpixel coverage for the color channels.
pub const SubpixelSprite = struct {
    order: DrawOrder = 0,
    pad: u32 = 0,
    tile: AtlasTile,
    bounds: Rect,
    content_mask: Mask,
    color: Hsla = .{},
    transformation: Matrix = .{},
};

/// A color image with optional grayscale conversion and rounded clipping.
pub const PolychromeSprite = struct {
    order: DrawOrder = 0,
    pad: u32 = 0,
    tile: AtlasTile,
    grayscale: PaddedBool32 = .no,
    opacity: f32 = 1,
    bounds: Rect,
    content_mask: Mask,
    corner_radii: Corners = .{},
};

/// A platform-owned CVPixelBuffer reference. The backend supplies the native
/// retain/release operations so scene recording has no framework dependency.
pub const ImageBuffer = struct {
    ptr: *anyopaque,
    retain_fn: *const fn (*anyopaque) void,
    release_fn: *const fn (*anyopaque) void,

    /// Adopt one existing strong reference. Both callbacks accept the typed
    /// pointer and may return a value, as CFRetain does.
    pub fn init(ptr: anytype, comptime retain: anytype, comptime release: anytype) ImageBuffer {
        const Adapter = struct {
            fn inc(p: *anyopaque) void {
                _ = retain(@as(@TypeOf(ptr), @ptrCast(@alignCast(p))));
            }
            fn dec(p: *anyopaque) void {
                _ = release(@as(@TypeOf(ptr), @ptrCast(@alignCast(p))));
            }
        };
        return .{ .ptr = @ptrCast(@constCast(ptr)), .retain_fn = Adapter.inc, .release_fn = Adapter.dec };
    }

    pub fn clone(self: ImageBuffer) ImageBuffer {
        self.retain_fn(self.ptr);
        return self;
    }

    pub fn deinit(self: *ImageBuffer) void {
        self.release_fn(self.ptr);
        self.* = undefined;
    }
};

/// Each Apple surface owns one image buffer reference.
pub const PaintSurface = struct {
    pub const has_image_buffer = builtin.os.tag == .macos or builtin.os.tag == .ios;

    order: DrawOrder = 0,
    bounds: Rect,
    content_mask: Mask,
    image_buffer: if (has_image_buffer) ImageBuffer else void,

    pub fn clone(self: PaintSurface) PaintSurface {
        var result = self;
        if (has_image_buffer) result.image_buffer = self.image_buffer.clone();
        return result;
    }

    pub fn deinit(self: *PaintSurface) void {
        if (has_image_buffer) self.image_buffer.deinit();
        self.* = undefined;
    }
};

/// Window-local hitbox identity. Zero is a valid ID.
pub const HitboxId = extern struct {
    value: u64,

    pub const FIRST: HitboxId = .{ .value = 0 };

    pub fn next(self: HitboxId) HitboxId {
        return .{ .value = self.value +% 1 };
    }

    pub fn placeholder() HitboxId {
        return FIRST;
    }

    pub fn eql(self: HitboxId, other: HitboxId) bool {
        return self.value == other.value;
    }

    /// Capture wins over keyboard modality and all geometric hit tests.
    pub fn isHovered(self: HitboxId, window: anytype) bool {
        if (comptime !@hasField(@TypeOf(window.*), "mouse_hit_test")) return self.isHovered(&window.pointer);
        if (window.captured_hitbox) |id| if (self.eql(id)) return true;
        return !window.lastInputWasKeyboard() and self.hitTest(window);
    }

    pub fn isHoveredIgnoringLastInput(self: HitboxId, window: anytype) bool {
        if (comptime !@hasField(@TypeOf(window.*), "mouse_hit_test")) return self.isHoveredIgnoringLastInput(&window.pointer);
        if (window.captured_hitbox) |id| if (self.eql(id)) return true;
        return self.hitTest(window);
    }

    fn hitTest(self: HitboxId, window: anytype) bool {
        const hits = &window.mouse_hit_test;
        for (hitIds(hits)[0..hits.hover_hitbox_count]) |id| if (self.eql(id)) return true;
        return false;
    }

    /// Scroll events also reach hitboxes past the hover cutoff.
    pub fn shouldHandleScroll(self: HitboxId, window: anytype) bool {
        if (comptime !@hasField(@TypeOf(window.*), "mouse_hit_test")) return self.shouldHandleScroll(&window.pointer);
        for (hitIds(&window.mouse_hit_test)) |id| if (self.eql(id)) return true;
        return false;
    }

    fn hitIds(hits: anytype) []const HitboxId {
        return if (@typeInfo(@TypeOf(hits.ids)) == .@"struct") hits.ids.items else hits.ids;
    }
};

/// A platform view has one stable identity within its window.
pub const NativeViewId = extern struct {
    value: u64,

    pub const FIRST: NativeViewId = .{ .value = 0 };

    pub fn next(self: NativeViewId) NativeViewId {
        return .{ .value = self.value + 1 };
    }

    pub fn nextChecked(self: NativeViewId) error{NativeViewIdExhausted}!NativeViewId {
        if (self.value == std.math.maxInt(u64)) return error.NativeViewIdExhausted;
        return self.next();
    }

    pub fn forTest(value: u64) NativeViewId {
        return .{ .value = value };
    }

    pub fn eql(self: NativeViewId, other: NativeViewId) bool {
        return self.value == other.value;
    }
};

/// A view shows through the window. It erases previous content and is
/// covered by later paint. Its hitbox selects the occurrence to display.
pub const PaintNativeView = struct {
    order: DrawOrder = 0,
    id: NativeViewId,
    hitbox_id: HitboxId,
    bounds: Rect,
    content_mask: Mask,
    /// Visible while the platform view catches up with its new placement.
    background: Hsla = .{},

    pub fn clippedBounds(self: PaintNativeView) Rect {
        return self.bounds.intersect(self.content_mask.bounds);
    }

    pub fn before(_: void, left: PaintNativeView, right: PaintNativeView) bool {
        return left.order < right.order;
    }
};

/// Fill data indexed by the tiles in a renderer's path upload.
pub const PathPaint = struct {
    bounds: Rect,
    content_mask: Mask,
    color: Background,
    even_odd: PaddedBool32,
    pad: u32 = 0,
};

// geometry and style expose generic native structs. Check every word of
// their scaled specializations and the containing GPU records at compile
// time so they can be uploaded directly, without a second set of types.
comptime {
    checkLayout(ScaledPixels, 4, .{0});
    checkLayout(g.Point(ScaledPixels), 8, .{ 0, 4 });
    checkLayout(g.Size(ScaledPixels), 8, .{ 0, 4 });
    checkLayout(Rect, 16, .{ 0, 8 });
    checkLayout(Mask, 16, .{0});
    checkLayout(Corners, 16, .{ 0, 4, 8, 12 });
    checkLayout(Edges, 16, .{ 0, 4, 8, 12 });
    checkLayout(Hsla, 16, .{ 0, 4, 8, 12 });
    checkLayout(color.LinearColorStop, 20, .{ 0, 16 });
    checkLayout(Background, 72, .{ 0, 4, 8, 24, 28, 68 });
    checkLayout(Matrix, 24, .{ 0, 16 });
    checkLayout(AtlasTile, 32, .{ 0, 8, 12, 16 });
    checkLayout(SpriteAnimationId, 4, .{0});
    checkLayout(Quad, 160, .{ 0, 4, 8, 24, 40, 112, 128, 144 });
    checkLayout(Shadow, 112, .{ 0, 4, 8, 24, 40, 56, 72, 88, 104, 108 });
    checkLayout(PathPaint, 112, .{ 0, 16, 32, 104, 108 });
    checkLayout(Underline, 64, .{ 0, 4, 8, 24, 40, 56, 60 });
    checkLayout(MonochromeSprite, 112, .{ 0, 4, 8, 40, 56, 72, 88 });
    checkLayout(SubpixelSprite, 112, .{ 0, 4, 8, 40, 56, 72, 88 });
    checkLayout(PolychromeSprite, 96, .{ 0, 4, 8, 40, 44, 48, 64, 80 });
}

fn checkLayout(comptime T: type, comptime size: usize, comptime offsets: anytype) void {
    if (@sizeOf(T) != size or @alignOf(T) != 4) @compileError("scene stride or alignment mismatch for " ++ @typeName(T));
    var end: usize = 0;
    for (@typeInfo(T).@"struct".field_names, offsets) |name, offset| {
        if (@offsetOf(T, name) != offset or offset != end) @compileError("scene layout mismatch at " ++ @typeName(T) ++ "." ++ name);
        end += @sizeOf(@FieldType(T, name));
    }
    if (end != size) @compileError("trailing padding in " ++ @typeName(T));
}

/// Binned path with shared immutable tiles. Handles stay on the scene
/// thread. Use clone to retain a second owner and deinit each owner once.
pub const PaintedPath = struct {
    const Shared = struct {
        refs: usize = 1,
        tiles: path.PathTiles,
    };

    order: DrawOrder = 0,
    /// Conservative antialiased extent used for draw ordering.
    bounds: Rect,
    shared: *Shared,
    /// The paint keeps the undilated extent for gradients and patterns.
    paint: PathPaint,

    /// Bins a borrowed path and removes tiles outside the scaled mask.
    pub fn init(allocator: Allocator, shape: path.Path, scale_factor: f32, content_mask: style.ContentMask(g.Pixels), background: Background) path.BinError!PaintedPath {
        const mask = content_mask.scale(scale_factor);
        var tiles = try shape.bin(allocator, scale_factor);
        errdefer tiles.deinit();
        tiles.retainVisible(mask.bounds);
        const shared = try allocator.create(Shared);
        shared.* = .{ .tiles = tiles };
        return .{
            .bounds = tiles.paintedBounds(),
            .shared = shared,
            .paint = .{
                .bounds = tiles.bounds(),
                .content_mask = mask,
                .color = background,
                .even_odd = .from(shape.evenOdd()),
            },
        };
    }

    pub fn clone(self: PaintedPath) PaintedPath {
        self.shared.refs += 1;
        return self;
    }

    pub fn deinit(self: *PaintedPath) void {
        self.shared.refs -= 1;
        if (self.shared.refs == 0) {
            const allocator = self.shared.tiles.allocator;
            self.shared.tiles.deinit();
            allocator.destroy(self.shared);
        }
        self.* = undefined;
    }

    pub fn tileCount(self: PaintedPath) usize {
        return self.shared.tiles.tiles().len;
    }

    /// Append to three upload streams, rebasing tile indices. No lengths
    /// change on allocation failure or if the GPU indices would overflow.
    pub fn appendTo(
        self: PaintedPath,
        allocator: Allocator,
        paints: *std.ArrayList(PathPaint),
        curves: *std.ArrayList(path.PathCurve),
        tiles: *std.ArrayList(path.PathTile),
    ) (Allocator.Error || error{PathTooComplex})!void {
        const source = &self.shared.tiles;
        const paint_index = std.math.cast(u32, paints.items.len) orelse return error.PathTooComplex;
        const curve_start = std.math.cast(u32, curves.items.len) orelse return error.PathTooComplex;
        if (source.curves().len > std.math.maxInt(u32) - curve_start) return error.PathTooComplex;
        try paints.ensureUnusedCapacity(allocator, 1);
        try curves.ensureUnusedCapacity(allocator, source.curves().len);
        try tiles.ensureUnusedCapacity(allocator, source.tiles().len);
        paints.appendAssumeCapacity(self.paint);
        curves.appendSliceAssumeCapacity(source.curves());
        for (source.tiles()) |tile| {
            var rebased = tile;
            rebased.paint = paint_index;
            rebased.curve_start += curve_start;
            tiles.appendAssumeCapacity(rebased);
        }
    }
};

const testing = std.testing;

test "scene shader ABI matches the WebGL quad decoder and initializes boolean words" {
    const q = Quad{
        .order = 41,
        .border_style = .dashed,
        .bounds = .init(.init(.init(1), .init(2)), .init(.init(3), .init(4))),
        .content_mask = .{ .bounds = .init(.init(.init(5), .init(6)), .init(.init(7), .init(8))) },
        .background = color.linearGradient(
            11,
            color.linearColorStop(Hsla{ .h = 12, .s = 13, .l = 14, .a = 15 }, 16),
            color.linearColorStop(Hsla{ .h = 17, .s = 18, .l = 19, .a = 20 }, 21),
        ).colorSpace(.oklab),
        .border_color = .{ .h = 22, .s = 23, .l = 24, .a = 25 },
        .corner_radii = .{ .top_left = .init(26), .top_right = .init(27), .bottom_right = .init(28), .bottom_left = .init(29) },
        .border_widths = .{ .top = .init(30), .right = .init(31), .bottom = .init(32), .left = .init(33) },
    };
    const words = std.mem.bytesAsSlice(u32, std.mem.asBytes(&q));
    try testing.expectEqualSlices(u32, &.{ 41, 1 }, words[0..2]);
    try testing.expectEqualSlices(u32, &.{ 1, 1, 0, 0, 0, 0 }, words[10..16]);
    try testing.expectEqual(0, words[27]);
    for (words[2..10], 1..) |word, n| try testing.expectEqual(@as(f32, @floatFromInt(n)), @as(f32, @bitCast(word)));
    for (words[16..27], 11..) |word, n| try testing.expectEqual(@as(f32, @floatFromInt(n)), @as(f32, @bitCast(word)));
    for (words[28..], 22..) |word, n| try testing.expectEqual(@as(f32, @floatFromInt(n)), @as(f32, @bitCast(word)));
    for ([_]bool{ false, true }) |b| {
        const flag = PaddedBool32.from(b);
        try testing.expectEqual(b, flag.asBool());
        try testing.expectEqual(@as(u32, @intFromBool(b)), @as(u32, @bitCast(flag)));
    }
    try testing.expectEqual(std.math.maxInt(u32), SpriteAnimationId.NONE.value);
}

test "scene IDs wrap hitboxes and query capture, modality, hover cutoff and scroll separately" {
    const Window = struct {
        captured_hitbox: ?HitboxId = null,
        keyboard: bool = false,
        mouse_hit_test: struct { ids: []const HitboxId, hover_hitbox_count: usize },

        fn lastInputWasKeyboard(self: *const @This()) bool {
            return self.keyboard;
        }
    };
    const a = HitboxId.FIRST;
    const b = a.next();
    const c = b.next();
    var window = Window{ .mouse_hit_test = .{ .ids = &.{ a, b }, .hover_hitbox_count = 1 } };
    try testing.expect(a.isHovered(&window));
    try testing.expect(!b.isHovered(&window));
    try testing.expect(b.shouldHandleScroll(&window));
    window.keyboard = true;
    try testing.expect(!a.isHovered(&window));
    try testing.expect(a.isHoveredIgnoringLastInput(&window));
    window.captured_hitbox = c;
    try testing.expect(c.isHovered(&window) and c.isHoveredIgnoringLastInput(&window));
    try testing.expect(!c.shouldHandleScroll(&window));
    try testing.expect((HitboxId{ .value = std.math.maxInt(u64) }).next().eql(a));
    try testing.expect(NativeViewId.FIRST.next().eql(.forTest(1)));
}

fn logicalMask(x: f32, width: f32) style.ContentMask(g.Pixels) {
    return .{ .bounds = .init(.init(.init(x), .init(0)), .init(.init(width), .init(96))) };
}

test "scene path bins preserve paint bounds, antialias margins, fill rule and clip" {
    const allocator = testing.allocator;
    var builder = try path.PathBuilder.fromSvg(allocator, "M0 0H96V96H0Z");
    defer builder.deinit();
    builder.style = .{ .fill = .{ .fill_rule = .non_zero } };
    var shape = try builder.build();
    defer shape.deinit();
    const fill = color.solidBackground(color.red());
    var whole = try PaintedPath.init(allocator, shape, 2, logicalMask(0, 96), fill);
    defer whole.deinit();
    try testing.expect(!whole.paint.even_odd.asBool());
    try testing.expect(whole.paint.bounds.eql(logicalMask(0, 96).bounds.scale(2)));
    try testing.expect(whole.bounds.size.width.value > 192 and whole.bounds.origin.x.value < 0);
    try testing.expect(whole.paint.color.eql(fill));
    var part = try PaintedPath.init(allocator, shape, 2, logicalMask(0, 3), fill);
    defer part.deinit();
    try testing.expect(part.tileCount() > 0 and part.tileCount() < whole.tileCount());
    try testing.expectEqual(6, part.paint.content_mask.bounds.size.width.value);
    try testing.expect(part.paint.bounds.eql(whole.paint.bounds));
    var hidden = try PaintedPath.init(allocator, shape, 2, logicalMask(200, 5), fill);
    defer hidden.deinit();
    try testing.expectEqual(0, hidden.tileCount());
    try testing.expect(hidden.bounds.eql(hidden.paint.bounds));
    try testing.expectError(error.InvalidScale, PaintedPath.init(allocator, shape, 0, logicalMask(0, 96), fill));
    var empty = try PaintedPath.init(allocator, .{}, 1, logicalMask(0, 96), .{});
    defer empty.deinit();
    try testing.expect(empty.bounds.isEmpty() and empty.paint.even_odd.asBool());
}

fn exerciseUpload(allocator: Allocator) !void {
    var builder = try path.PathBuilder.fromSvg(allocator, "M0 0H80Q40 70 0 80Z");
    defer builder.deinit();
    var shape = try builder.build();
    defer shape.deinit();
    var original = try PaintedPath.init(allocator, shape, 1.5, logicalMask(0, 64), .{});
    var p = original.clone();
    original.deinit();
    defer p.deinit();
    var paints: std.ArrayList(PathPaint) = .empty;
    defer paints.deinit(allocator);
    var curves: std.ArrayList(path.PathCurve) = .empty;
    defer curves.deinit(allocator);
    var tiles: std.ArrayList(path.PathTile) = .empty;
    defer tiles.deinit(allocator);
    for (0..2) |i| {
        const start = curves.items.len;
        const first = tiles.items.len;
        p.appendTo(allocator, &paints, &curves, &tiles) catch |err| {
            try testing.expectEqual(i, paints.items.len);
            try testing.expectEqual(start, curves.items.len);
            try testing.expectEqual(first, tiles.items.len);
            return err;
        };
        try testing.expectEqual(i + 1, paints.items.len);
        try testing.expectEqualDeep(p.paint, paints.items[i]);
        try testing.expectEqualSlices(path.PathCurve, p.shared.tiles.curves(), curves.items[start..]);
        try testing.expectEqual(p.tileCount(), tiles.items.len - first);
        for (p.shared.tiles.tiles(), tiles.items[first..]) |src, dst| {
            var expected = src;
            expected.curve_start += @intCast(start);
            expected.paint = @intCast(i);
            try testing.expectEqualDeep(expected, dst);
        }
    }
    try testing.expect(curves.items.len > 0 and tiles.items.len > 0);
}

test "scene path upload rebases paint and curve indices and is atomic on allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, exerciseUpload, .{});
}
