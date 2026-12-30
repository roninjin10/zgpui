//! Scoped Window operations from GPUI window.rs and window/image_atlas.rs
//! at 8033604e6b36. Zig rewrite under Apache-2.0. Callback arguments borrow
//! the window. Every successful push is unwound on success and failure.
const Window = @import("../../window.zig").Window;
const g = @import("../../geometry.zig");
const style = @import("../../style.zig");
const common = @import("../../element/common.zig");
const invoke = @import("../../entity.zig").invoke;
const cache = @import("../../asset_cache.zig");
const atlas = @import("../../atlas.zig");
const RenderImage = @import("../../assets.zig").RenderImage;
const Mask = style.ContentMask(g.Pixels);
const Point = g.Point(g.Pixels);

/// A null override keeps the outer scope intact without allocating a slot.
pub inline fn withRemSize(w: *Window, rem: ?g.Pixels, callback: anytype) anyerror!common.Payload(@TypeOf(invoke(callback, .{w}))) {
    if (rem) |value| try w.pushRemSize(value);
    defer if (rem != null) w.popRemSize();
    return invoke(callback, .{w});
}

pub fn withTextStyle(w: *Window, refinement: ?*const style.TextStyleRefinement, callback: anytype) anyerror!common.Payload(@TypeOf(invoke(callback, .{w}))) {
    if (refinement != null) try w.pushTextStyle(refinement);
    defer if (refinement != null) w.popTextStyle();
    return invoke(callback, .{w});
}

pub fn withContentMask(w: *Window, mask: ?Mask, callback: anytype) anyerror!common.Payload(@TypeOf(invoke(callback, .{w}))) {
    if (mask != null) try w.pushContentMask(mask);
    defer if (mask != null) w.popContentMask();
    return invoke(callback, .{w});
}

pub fn withElementOffset(w: *Window, delta: Point, callback: anytype) anyerror!common.Payload(@TypeOf(invoke(callback, .{w}))) {
    if (delta.x.value == 0 and delta.y.value == 0) return invoke(callback, .{w});
    return withAbsoluteElementOffset(w, w.elementOffset().add(delta), callback);
}

pub fn withAbsoluteElementOffset(w: *Window, offset: Point, callback: anytype) anyerror!common.Payload(@TypeOf(invoke(callback, .{w}))) {
    try w.pushAbsoluteElementOffset(offset);
    defer w.popAbsoluteElementOffset();
    return invoke(callback, .{w});
}

/// Nested layers draw above the entire enclosing layer, including the
/// geometry painted after the nested callback returns.
pub fn paintLayer(w: *Window, callback: anytype) anyerror!common.Payload(@TypeOf(invoke(callback, .{w}))) {
    if (w.phase != .paint) return error.NotPainting;
    try w.beginTextLayer();
    defer w.endTextLayer();
    return invoke(callback, .{w});
}

/// A ready output is owned by the caller. A pending load registers only
/// the current view as a reader to invalidate when the asset arrives.
pub fn useAsset(w: *Window, comptime A: type, source: *const A.Source) anyerror!?A.Output {
    return cache.useAsset(A, source, w, w.app);
}

/// Fetch from the same cache without subscribing the current view.
pub fn getAsset(w: *Window, comptime A: type, source: *const A.Source) anyerror!?A.Output {
    return cache.getAsset(A, source, w.app);
}

/// Request eviction in this window only. Frame records keep referenced
/// tiles alive until publication of a frame that no longer uses them.
pub fn dropImage(w: *Window, image: *const RenderImage) void {
    const painter = &w.sprite_painter;
    const frame = &w.rendered_frame;
    painter.image_atlas_cache.dropImage(image.atlasSource(), painter.sprite_atlas, frame.painted_images.items, &frame.records);
}

pub fn hasImageFrameAtlasEntry(w: *const Window, image_id: atlas.ImageId, frame_index: usize) bool {
    const painter = &w.sprite_painter;
    return painter.image_atlas_cache.hasImageFrameAtlasEntry(painter.sprite_atlas, image_id, frame_index);
}

pub fn hasImageAtlasEntry(w: *const Window, image: *const RenderImage) bool {
    const painter = &w.sprite_painter;
    return painter.image_atlas_cache.hasImageAtlasEntry(painter.sprite_atlas, image.atlasSource());
}

const std = @import("std");
const t = std.testing;
const App = @import("../../app.zig").App;
const Fixture = @import("../../element_primitives/testing.zig").Fixture;
const px = g.px;
const size = g.size(px(100), px(75));
const Bounds = g.Bounds(g.Pixels);

test "window scopes nest, intersect and unwind every stack on callback failure" {
    var f: Fixture = undefined;
    try f.init(size, 1);
    defer f.deinit();
    const w = f.window;
    const original_text = w.textStyle().font_size;
    const original_clip = w.contentMask();
    const Steps = struct {
        fn text(win: *Window) !void {
            try win.withTextStyle(&.{ .font_size = .from(px(19)) }, clip);
        }
        fn clip(win: *Window) !void {
            try win.withContentMask(.{ .bounds = .init(.init(px(20), px(0)), size) }, absolute);
        }
        fn absolute(win: *Window) !void {
            try win.withAbsoluteElementOffset(.init(px(8), px(2)), delta);
        }
        fn delta(win: *Window) !void {
            try win.withElementOffset(.init(px(-6), px(1)), inspect);
        }
        fn inspect(win: *Window) !void {
            try t.expectEqual(px(28), win.remSize());
            try t.expectEqual(px(19), win.textStyle().font_size.toPixels(win.remSize()));
            try t.expectEqual(px(80), win.contentMask().bounds.size.width);
            try t.expectEqual(win.contentMask(), win.pointer.content_mask);
            try t.expectEqual(Point.init(px(2), px(3)), win.elementOffset());
            return error.Abort;
        }
        fn inherited(win: *Window) g.Pixels {
            return win.remSize();
        }
    };
    try t.expectError(error.Abort, w.withRemSize(px(28), Steps.text));
    try t.expectEqual(px(16), try w.withImageCache(null, Steps.inherited));
    try t.expectEqual(px(16), try w.withRemSize(null, Steps.inherited));
    try t.expectEqual(original_text, w.textStyle().font_size);
    try t.expectEqual(original_clip, w.contentMask());
    try t.expectEqual(original_clip, w.pointer.content_mask);
    try t.expectEqual(Point{}, w.elementOffset());
    try t.expectError(error.NotPainting, w.paintLayer(Steps.inherited));
}

test "keyed window measurement, nested painting and local image eviction retain live frame tiles" {
    const layout = @import("../../layout.zig");
    const UI = Window.E;
    const GlobalId = ?*const @import("../../element.zig").GlobalElementId;
    const Inspector = ?*const UI.InspectorElementId;
    const Leaf = struct {
        pub const RequestLayoutState = void;
        pub const PrepaintState = void;
        image: *const RenderImage,
        key: usize,
        probes: *usize,

        const Measure = struct {
            probes: *usize,
            pub fn measure(self: *@This(), _: layout.KnownDimensions, _: layout.Constraints, _: @import("../../window.zig").MeasureContext) g.Size(g.Pixels) {
                self.probes.* += 1;
                return size;
            }
        };

        pub fn requestLayout(self: *@This(), _: GlobalId, _: Inspector, w: *Window, _: *App) !UI.LayoutRequest(void) {
            return .{ .layout_id = try w.requestKeyedMeasuredLayout(.{}, self.key, Measure{ .probes = self.probes }), .state = {} };
        }
        pub fn prepaint(_: *@This(), _: GlobalId, _: Inspector, _: Bounds, _: *void, _: *Window, _: *App) void {}
        pub fn paint(self: *@This(), _: GlobalId, _: Inspector, _: Bounds, _: *void, _: *void, w: *Window, _: *App) !void {
            try w.paintLayer(self);
        }
        pub fn call(self: *@This(), w: *Window) !void {
            for (0..2) |i| {
                const x = px(@as(f32, @floatFromInt(i)) * 20);
                const rect = Bounds.init(.init(x, px(0)), .init(px(12), px(12)));
                try w.paintImage(rect, rect, .{}, self.image, i, false);
            }
        }
    };
    var f: Fixture = undefined;
    try f.init(size, 1);
    defer f.deinit();
    const w = f.window;
    const other = try Window.create(&f.app, &f.system, .{ .viewport = size });
    defer other.destroy();
    var image = try RenderImage.forTest(t.allocator, 2, 4, 4);
    defer image.deinit();
    var probes: usize = 0;
    var leaf: Leaf = .{ .image = &image, .key = 1, .probes = &probes };
    const div = @import("../../div.zig").div;
    const scene = try w.draw((try div(Window, t.allocator)).sizeFull().child(leaf));
    try t.expectEqual(2, scene.polychrome_sprites.items.len);
    const first = probes;
    try t.expect(first > 0);
    _ = try w.draw((try div(Window, t.allocator)).sizeFull().child(leaf));
    try t.expectEqual(first, probes);
    leaf.key = 2;
    _ = try w.draw((try div(Window, t.allocator)).sizeFull().child(leaf));
    try t.expect(probes > first);
    _ = try other.draw((try div(Window, t.allocator)).sizeFull().child(leaf));
    try t.expect(w.hasImageAtlasEntry(&image));
    try t.expect(w.hasImageFrameAtlasEntry(image.id(), 1));
    try t.expect(!w.hasImageFrameAtlasEntry(image.id(), 2));
    w.dropImage(&image);
    try t.expect(w.hasImageAtlasEntry(&image));
    const root = try @import("../../div.zig").div(Window, t.allocator);
    _ = try w.draw(try root.intoAny());
    try t.expect(!w.hasImageAtlasEntry(&image));
    try t.expect(other.hasImageAtlasEntry(&image));
}
