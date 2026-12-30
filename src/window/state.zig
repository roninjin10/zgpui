//! Per-element stacks, logical coordinates and Style::paint from GPUI's
//! window.rs and window/style.rs. Zig rewrite under Apache-2.0.
const std = @import("std");
const g = @import("../geometry.zig");
const c = @import("../color.zig");
const style = @import("../style.zig");
const app = @import("../app.zig");
const e = @import("../entity.zig");
const drawing = @import("paint.zig");
const DebugBelow = @import("public.zig").DebugBelow;
const grid = @import("../layout/rounding.zig");
const P = g.Pixels;
const Point = g.Point(P);
const Size = g.Size(P);
const Bounds = g.Bounds(P);
const Mask = style.ContentMask(P);
const px = g.px;

pub const State = struct {
    allocator: std.mem.Allocator,
    viewport: Size,
    scale: f32,
    root_rem: P = px(16),
    base_text: style.TextStyle = .{},
    masks: std.ArrayList(Mask) = .empty,
    offsets: std.ArrayList(Point) = .empty,
    opacities: std.ArrayList(f32) = .empty,
    views: std.ArrayList(e.EntityId) = .empty,
    rems: std.ArrayList(P) = .empty,
    debug_depth: usize = 0,

    const stacks = .{ "masks", "offsets", "opacities", "views", "rems" };

    pub fn deinit(self: *State) void {
        inline for (stacks) |key| @field(self, key).deinit(self.allocator);
        self.* = undefined;
    }

    pub fn clear(self: *State) void {
        inline for (stacks) |key| @field(self, key).clearRetainingCapacity();
        self.debug_depth = 0;
    }

    pub fn balanced(self: *const State) bool {
        inline for (stacks) |key| if (@field(self, key).items.len != 0) return false;
        return self.debug_depth == 0;
    }
};

pub fn Methods(comptime W: type) type {
    return struct {
        pub fn scaleFactor(self: *const W) f32 {
            return self.state.scale;
        }

        pub fn viewportSize(self: *const W) Size {
            return self.state.viewport;
        }

        pub fn remSize(self: *const W) P {
            return self.state.rems.getLastOrNull() orelse self.state.root_rem;
        }

        pub fn pushRemSize(self: *W, size: P) !void {
            try self.state.rems.append(self.state.allocator, size);
        }
        pub fn popRemSize(self: *W) void {
            _ = self.state.rems.pop().?;
        }

        pub fn pixelSnap(self: *const W, logical: P) P {
            const scale = scaleFactor(self);
            return px(grid.roundToDevicePixel(logical.value, scale) / scale);
        }
        pub fn pixelSnapF64(self: *const W, logical: f64) f64 {
            const scale: f64 = scaleFactor(self);
            return grid.roundHalfTowardZeroF64(logical * scale) / scale;
        }

        pub fn pixelSnapPoint(self: *const W, origin: Point) Point {
            return .init(pixelSnap(self, origin.x), pixelSnap(self, origin.y));
        }
        pub fn pixelSnapBounds(self: *const W, bounds: Bounds) Bounds {
            return .init(pixelSnapPoint(self, bounds.origin), .init(pixelSnap(self, bounds.size.width), pixelSnap(self, bounds.size.height)));
        }

        pub fn textStyle(self: *const W) style.TextStyle {
            var value = self.state.base_text;
            for (self.text_style_stack.items) |patch| value.refine(patch);
            return value;
        }
        pub fn lineHeight(self: *const W) P {
            return textStyle(self).lineHeightInPixels(remSize(self));
        }
        pub fn pushTextStyle(self: *W, patch: ?*const style.TextStyleRefinement) !void {
            try self.text_style_stack.append(self.state.allocator, if (patch) |p| p.* else .{});
        }
        pub fn popTextStyle(self: *W) void {
            _ = self.text_style_stack.pop().?;
        }

        pub fn elementOffset(self: *const W) Point {
            return self.state.offsets.getLastOrNull() orelse .{};
        }
        pub fn pushAbsoluteElementOffset(self: *W, offset: Point) !void {
            try self.state.offsets.append(self.state.allocator, offset);
        }
        pub fn pushElementOffset(self: *W, delta: Point) !void {
            try pushAbsoluteElementOffset(self, elementOffset(self).add(delta));
        }
        pub fn popElementOffset(self: *W) void {
            _ = self.state.offsets.pop().?;
        }

        pub fn elementOpacity(self: *const W) f32 {
            return self.state.opacities.getLastOrNull() orelse 1;
        }
        pub fn pushElementOpacity(self: *W, opacity: ?f32) !void {
            try self.state.opacities.append(self.state.allocator, elementOpacity(self) * (opacity orelse 1));
        }
        pub fn popElementOpacity(self: *W) void {
            _ = self.state.opacities.pop().?;
        }

        pub fn contentMask(self: *const W) Mask {
            return self.state.masks.getLastOrNull() orelse .{ .bounds = .init(.{}, viewportSize(self)) };
        }
        pub fn pushContentMask(self: *W, clip: ?Mask) !void {
            var mask = contentMask(self);
            if (clip) |value| mask.bounds = value.bounds.intersect(mask.bounds);
            try self.state.masks.append(self.state.allocator, mask);
            self.pointer.content_mask = mask;
        }
        pub fn popContentMask(self: *W) void {
            _ = self.state.masks.pop().?;
            self.pointer.content_mask = contentMask(self);
        }

        pub fn currentView(self: *const W) e.EntityId {
            return self.state.views.getLastOrNull() orelse self.root_view;
        }
        pub fn pushRenderedView(self: *W, id: e.EntityId) !void {
            try self.state.views.append(self.state.allocator, id);
        }
        pub fn popRenderedView(self: *W) void {
            _ = self.state.views.pop().?;
        }

        pub fn paintStyle(self: *W, bounds: Bounds, s: *const style.Style, _: *app.App) !void {
            const debug = @import("builtin").mode == .debug;
            if (debug and s.debug_below) try DebugBelow.enter(self);
            errdefer if (debug and s.debug_below) DebugBelow.leave(self);
            const painter = self.painter();
            if (debug and (s.debug or DebugBelow.isActive(self)))
                try painter.paintQuad(drawing.outline(bounds, c.red(), .solid));
            // Layout-only containers still bracket the debug scope and
            // paint any border after their children in finishStyle.
            const shadows = s.box_shadow.len != 0;
            const fill = s.background != null and !s.background.?.color.isTransparent();
            if (!shadows and !fill) return;
            const radii = s.corner_radii.toPixels(remSize(self)).clampRadiiForQuadSize(bounds.size);
            if (shadows) try painter.paintDropShadows(bounds, radii, s.box_shadow);
            if (fill) {
                const color = s.background.?.color;
                var edge = if (color.tag == .linear_gradient) color.colors[0].color else color.solid;
                edge.a = 0;
                try painter.paintQuad(drawing.quad(bounds, radii, color, g.Edges(P){}, edge, s.border_style));
            }
            if (shadows) try painter.paintInsetShadows(bounds, radii, s.box_shadow);
        }

        pub fn finishStyle(self: *W, bounds: Bounds, s: *const style.Style, _: *app.App) !void {
            defer if (@import("builtin").mode == .debug and s.debug_below) DebugBelow.leave(self);
            const color = s.border_color orelse return;
            if (color.isTransparent()) return;
            const rem = remSize(self);
            const widths = s.border_widths.toPixels(rem);
            if (std.meta.eql(widths, g.Edges(P){})) return;
            var bg = color;
            bg.a = 0;
            const radii = s.corner_radii.toPixels(rem).clampRadiiForQuadSize(bounds.size);
            try self.painter().paintQuad(drawing.quad(bounds, radii, bg, widths, color, s.border_style));
        }
    };
}
