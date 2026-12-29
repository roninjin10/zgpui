//! Zig rewrite under Apache-2.0 of crates/gpui/src/elements/surface.rs
//! and Window::paint_surface in crates/gpui/src/window.rs from
//! zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! On macOS and iOS, surface(W, source) adopts a retained CVPixelBuffer,
//! scene.ImageBuffer, or SurfaceSource. Link CoreVideo and CoreFoundation
//! for native pixel buffers. An image obtained from a borrowed reference
//! must first be retained. Recording borrows the buffer and the scene keeps
//! its own reference, including when replayed from a cached frame.
const std = @import("std");
const e = @import("element.zig");
const common = @import("element/common.zig");
const App = @import("app.zig").App;
const g = @import("geometry.zig");
const s = @import("style.zig");
const scene = @import("scene.zig");
const native = @import("metal/native.zig");
const painting = @import("window/paint.zig");
const Bounds = g.Bounds(g.Pixels);
const DeviceSize = g.Size(g.DevicePixels);
const GlobalId = ?*const e.GlobalElementId;
const supported = scene.PaintSurface.has_image_buffer;

/// One strong reference. No source variants are available off Apple platforms.
pub const SurfaceSource = if (supported) union(enum) {
    surface: struct {
        buffer: scene.ImageBuffer,
        dimensions: *const fn (*anyopaque) DeviceSize,
    },

    /// Adopt a platform buffer and its size accessor. The accessor borrows
    /// the buffer at paint time. This also supports platform backend adapters.
    pub fn init(buffer: scene.ImageBuffer, dimensions: *const fn (*anyopaque) DeviceSize) SurfaceSource {
        return .{ .surface = .{ .buffer = buffer, .dimensions = dimensions } };
    }

    fn pixelBufferSize(ptr: *anyopaque) DeviceSize {
        return .init(.from(native.CVPixelBufferGetWidth(ptr)), .from(native.CVPixelBufferGetHeight(ptr)));
    }

    /// Adopt an existing +1 CVPixelBuffer reference.
    pub fn fromPixelBuffer(ptr: *anyopaque) SurfaceSource {
        return .init(.init(ptr, native.CFRetain, native.CFRelease), pixelBufferSize);
    }

    pub fn from(value: anytype) SurfaceSource {
        if (@TypeOf(value) == SurfaceSource) return value;
        if (@TypeOf(value) == scene.ImageBuffer) return .init(value, pixelBufferSize);
        return .fromPixelBuffer(value);
    }

    pub fn clone(self: SurfaceSource) SurfaceSource {
        return .init(self.surface.buffer.clone(), self.surface.dimensions);
    }
    pub fn eql(self: SurfaceSource, other: SurfaceSource) bool {
        return self.surface.buffer.ptr == other.surface.buffer.ptr;
    }
    pub fn deinit(self: *SurfaceSource) void {
        self.surface.buffer.deinit();
        self.* = undefined;
    }
    pub fn size(self: SurfaceSource) DeviceSize {
        return self.surface.dimensions(self.surface.buffer.ptr);
    }
} else enum {};

/// Create a styled surface with centered aspect-preserving containment.
pub fn surface(comptime W: type, source: anytype) Surface(W) {
    return .init(source);
}

/// Record the buffer through the current frame so cached subtrees retain it.
/// As with other scene insertions, the argument is borrowed even on error.
pub fn paintSurface(window: anytype, bounds: Bounds, buffer: scene.ImageBuffer) anyerror!void {
    if (!supported) @compileError("CoreVideo surfaces require macOS or iOS");
    const painter = window.painter();
    try painter.scene.insertPrimitive(scene.PaintSurface{
        .bounds = painting.snapBounds(bounds, painter.scale_factor),
        .content_mask = .{ .bounds = painting.coverBounds(painter.content_mask.bounds, painter.scale_factor) },
        .image_buffer = buffer,
    });
}

/// Surface content does not provide an intrinsic layout size. Styling
/// determines the layout box, and objectFit maps the image into that box.
pub fn Surface(comptime W: type) type {
    const UI = e.Elements(W);
    const Inspector = ?*const UI.InspectorElementId;
    return struct {
        const Self = @This();
        pub const RequestLayoutState = void;
        pub const PrepaintState = void;
        source: SurfaceSource,
        object_fit: s.ObjectFit = .contain,
        refinement: s.StyleRefinement = .{},

        pub fn init(source: anytype) Self {
            if (!supported) @compileError("CoreVideo surfaces require macOS or iOS");
            return .{ .source = .from(source) };
        }
        pub fn deinit(self: *Self) void {
            if (supported) self.source.deinit();
            self.* = undefined;
        }
        pub fn objectFit(self: Self, fit: s.ObjectFit) Self {
            var next = self;
            next.object_fit = fit;
            return next;
        }
        pub fn id(_: *const Self) ?e.ElementId {
            return null;
        }
        pub fn sourceLocation(_: *const Self) ?std.lang.SourceLocation {
            return null;
        }

        /// Use styled.zig's styled(value) for the full set of style setters.
        pub fn style(self: *Self) *s.StyleRefinement {
            return &self.refinement;
        }
        const StyleMethods = @import("styled.zig").Methods(Self);
        pub const w = StyleMethods.w;
        pub const h = StyleMethods.h;
        pub const size = StyleMethods.size;
        pub const wFull = StyleMethods.wFull;
        pub const hFull = StyleMethods.hFull;
        pub const sizeFull = StyleMethods.sizeFull;
        pub const absolute = StyleMethods.absolute;
        pub const left = StyleMethods.left;
        pub const top = StyleMethods.top;

        pub fn requestLayout(self: *Self, _: GlobalId, _: Inspector, window: *W, cx: *App) anyerror!UI.LayoutRequest(void) {
            return .{ .layout_id = try common.unwrap(window.requestLayout(self.refinement.resolve(), &.{}, cx)), .state = {} };
        }
        pub fn prepaint(_: *Self, _: GlobalId, _: Inspector, _: Bounds, _: *void, _: *W, _: *App) void {
            // The image is sampled only during paint.
        }
        pub fn paint(self: *Self, _: GlobalId, _: Inspector, bounds: Bounds, _: *void, _: *void, window: *W, _: *App) anyerror!void {
            if (supported) {
                const fitted = self.object_fit.getBounds(bounds, self.source.size());
                const buffer = self.source.surface.buffer;
                if (comptime std.meta.hasFn(W, "paintSurface")) {
                    try common.unwrap(window.paintSurface(fitted, buffer));
                } else try paintSurface(window, fitted, buffer);
            }
        }
    };
}

const t = std.testing;
const Window = @import("window.zig").Window;
const Fixture = @import("element_primitives/testing.zig").Fixture;
const px = g.px;

const TestBuffer = struct {
    refs: usize = 0,
    reads: usize = 0,
    extent: DeviceSize = .init(.from(200), .from(100)),
    fn retain(self: *TestBuffer) void {
        self.refs += 1;
    }
    fn release(self: *TestBuffer) void {
        self.refs -= 1;
    }
    fn dimensions(ptr: *anyopaque) DeviceSize {
        const self: *TestBuffer = @ptrCast(@alignCast(ptr));
        std.debug.assert(self.refs > 0);
        self.reads += 1;
        return self.extent;
    }
    fn acquire(self: *TestBuffer) SurfaceSource {
        self.retain();
        return .init(.init(self, retain, release), dimensions);
    }
};

test "surface all object fits use layout bounds, device snapping and frame-owned references" {
    if (!supported) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(g.size(px(160), px(120)), 1.5);
    defer fixture.deinit();
    var buffer: TestBuffer = .{};
    var source = buffer.acquire();
    defer source.deinit();
    var copy = source.clone();
    try t.expect(source.eql(copy));
    copy.deinit();
    try t.expectEqual(1, buffer.refs);
    try t.expectEqual(0, buffer.reads);
    const win = fixture.window;
    const bounds = Bounds.init(.{}, .init(px(100), px(100)));
    for (std.meta.tags(s.ObjectFit), 1..) |mode, i| {
        const element = surface(Window, source.clone()).size(px(100)).objectFit(mode);
        const rendered = try win.draw(element);
        try t.expectEqual(1, rendered.surfaces.items.len);
        const recorded = rendered.surfaces.items[0];
        try t.expectEqual(painting.snapBounds(mode.getBounds(bounds, buffer.extent), 1.5), recorded.bounds);
        try t.expectEqual(painting.coverBounds(win.contentMask().bounds, 1.5), recorded.content_mask.bounds);
        try t.expectEqual(source.surface.buffer.ptr, recorded.image_buffer.ptr);
        try t.expectEqual(i, buffer.reads);
        try t.expectEqual(2, buffer.refs);
    }
    _ = try win.draw(Window.E.Empty{});
    try t.expectEqual(1, buffer.refs);
}

test "surface deferred records, clipping, empty images and abandoned elements release each reference" {
    if (!supported) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(g.size(px(200), px(200)), 2);
    defer fixture.deinit();
    var buffer: TestBuffer = .{};
    var unused = surface(Window, buffer.acquire());
    try t.expectEqual(s.ObjectFit.contain, unused.object_fit);
    unused.deinit();
    try t.expectEqual(0, buffer.refs);
    const win = fixture.window;
    const deferred = @import("deferred.zig").deferred;
    const body = (try @import("div.zig").div(Window, t.allocator)).size(px(50)).overflowHidden().child(surface(Window, buffer.acquire()).size(px(100)));
    const rendered = try win.draw(try deferred(Window, body));
    try t.expectEqual(1, rendered.surfaces.items.len);
    try t.expectEqual(g.size(px(50), px(50)).scale(2), rendered.surfaces.items[0].content_mask.bounds.size);
    try t.expectEqual(Bounds.init(.init(px(0), px(25)), .init(px(100), px(50))).scale(2), rendered.surfaces.items[0].bounds);
    // One reference in the recorded paint operation and one in the scene.
    try t.expectEqual(2, buffer.refs);
    buffer.extent = .{};
    const empty = try win.draw(surface(Window, buffer.acquire()).sizeFull());
    try t.expectEqual(0, empty.surfaces.items.len);
    try t.expectEqual(0, buffer.refs);
}
