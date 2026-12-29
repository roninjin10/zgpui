//! Zig rewrite under Apache-2.0 of the image tile geometry used by
//! crates/gpui/src/window/image_atlas.rs, window.rs (paint_image and
//! paint_animated_svg), util.rs and svg_renderer.rs at zed-industries/gpui
//! 8033604e6b36262fd4548998ff5d0091d824ff37. The caller provides SVG pixels.

const std = @import("std");
const g = @import("../geometry.zig");
const a = @import("../atlas.zig");
const LogicalBounds = g.Bounds(g.Pixels);
const ScaledBounds = g.Bounds(g.ScaledPixels);
const Size = a.DeviceSize;
const DP = a.DevicePixels;
const SP = g.ScaledPixels;

fn capSides(width: f32, height: f32, max_dimension: DP) Size {
    const limit: f32 = @floatFromInt(@min(max_dimension.value, 8192));
    if (@max(width, height) <= limit or width <= 0 or height <= 0)
        return .init(.from(width), .from(height));
    return if (width >= height)
        .init(.from(limit), .from(@max(1, @floor(height / width * limit))))
    else
        .init(.from(@max(1, @floor(width / height * limit))), .from(limit));
}

/// Normalize the cache key before rasterization. Cap the BGRA allocation at
/// 64 MiB, then apply the pixmap and device side limits at f32 precision.
pub fn paintRasterSize(requested: Size, max_dimension: DP) Size {
    const max_pixels: f64 = 4096.0 * 4096.0;
    const pixels = requested.width.toF64() * requested.height.toF64();
    var size = requested;
    if (pixels > max_pixels) {
        const scale = @sqrt(max_pixels / pixels);
        size = .init(.from(@max(1, requested.width.toF64() * scale)), .from(@max(1, requested.height.toF64() * scale)));
    }
    return capSides(size.width.asF32(), size.height.asF32(), max_dimension);
}

fn roundEdge(value: f32) f32 {
    return std.math.copysign(@ceil(@abs(value) - 0.5), value);
}

/// Snap edges independently, rounding half-pixel ties toward zero.
pub fn snapBounds(bounds: LogicalBounds, factor: f32) ScaledBounds {
    const left = roundEdge(bounds.left().value * factor);
    const top = roundEdge(bounds.top().value * factor);
    const right = @max(left, roundEdge(bounds.right().value * factor));
    const bottom = @max(top, roundEdge(bounds.bottom().value * factor));
    return .fromCorners(.init(.init(left), .init(top)), .init(.init(right), .init(bottom)));
}

/// Supersampled monochrome SVG key before document aspect-ratio correction.
pub fn svgMaskSize(snapped: ScaledBounds) Size {
    return .init(.from(@ceil(snapped.size.width.value * 2)), .from(@ceil(snapped.size.height.value * 2)));
}

/// Match the width-driven SVG mask rasterization, including the device cap.
pub fn svgMaskRasterSize(requested: Size, intrinsic: g.Size(f32), max_dimension: DP) Size {
    const scale = requested.width.asF32() / intrinsic.width;
    return capSides(intrinsic.width * scale, intrinsic.height * scale, max_dimension);
}

/// The display size uses the intrinsic ratio even when the texture was capped.
pub fn svgMaskBounds(snapped: ScaledBounds, intrinsic: g.Size(f32)) ScaledBounds {
    const width = snapped.size.width;
    const height = SP.init(@floatCast(width.toF64() * intrinsic.height / intrinsic.width));
    const centered = ScaledBounds.centeredAt(snapped.center(), .init(width, height));
    return .init(.init(.init(roundEdge(centered.origin.x.value)), .init(roundEdge(centered.origin.y.value))), .init(width.ceil(), height.ceil()));
}

pub const PaintedImage = struct {
    tile: a.AtlasTile,
    bounds: ScaledBounds,
};

pub const ImagePaint = struct {
    bounds: LogicalBounds,
    image_bounds: LogicalBounds,
    scale_factor: f32 = 1,
    /// Already snapped, as supplied by Window.snappedContentMask.
    content_mask: ?ScaledBounds = null,

    pub fn layout(self: ImagePaint, svg: bool) ?Layout {
        const visible = self.bounds.intersect(self.image_bounds);
        if (visible.isEmpty() or self.image_bounds.isEmpty()) return null;
        const full_svg = if (svg) snapBounds(self.image_bounds, self.scale_factor) else null;
        const snapped = if (full_svg) |full|
            snapBounds(self.bounds, self.scale_factor).intersect(full)
        else
            snapBounds(visible, self.scale_factor);
        if (snapped.isEmpty()) return null;
        if (self.content_mask) |mask| if (snapped.intersect(mask).isEmpty()) return null;
        return .{ .visible = visible, .full = self.image_bounds, .snapped = snapped, .full_svg = full_svg };
    }
};

pub const Layout = struct {
    visible: LogicalBounds,
    full: LogicalBounds,
    snapped: ScaledBounds,
    full_svg: ?ScaledBounds,

    pub fn svgSize(self: Layout) ?Size {
        const svg = self.full_svg orelse return null;
        return svg.size.map(DP.from);
    }

    pub fn crop(self: Layout, tile: a.AtlasTile) ?PaintedImage {
        if (tile.bounds.isEmpty()) return null;
        var result = PaintedImage{ .tile = tile, .bounds = self.snapped };
        if (self.visible.eql(self.full)) return result;
        const source = tile.bounds.toGeometry();
        if (self.full_svg) |full| {
            if (source.size.eql(full.size.map(DP.from))) {
                // Stay texel-for-texel when the raster matches the snapped
                // image. Rounding a logical offset here can stretch an edge.
                const offset = self.snapped.origin.sub(full.origin).map(DP.from);
                result.tile.bounds = .init(source.origin.add(offset), self.snapped.size.map(DP.from));
                return result;
            }
        }
        const x = cropAxis(self.visible.left(), self.visible.size.width, self.full.left(), self.full.size.width, source.size.width);
        const y = cropAxis(self.visible.top(), self.visible.size.height, self.full.top(), self.full.size.height, source.size.height);
        result.tile.bounds = .init(source.origin.add(.init(x.offset, y.offset)), .init(x.length, y.length));
        return result;
    }
};

fn cropAxis(start: g.Pixels, length: g.Pixels, full_start: g.Pixels, full_length: g.Pixels, texels: DP) struct { offset: DP, length: DP } {
    const offset = @round((start.value - full_start.value) / full_length.value * texels.asF32());
    const extent = @round(length.value / full_length.value * texels.asF32());
    const first = std.math.clamp(DP.from(offset).value, 0, texels.value - 1);
    return .{ .offset = .init(first), .length = .init(std.math.clamp(DP.from(extent).value, 1, texels.value - first)) };
}
