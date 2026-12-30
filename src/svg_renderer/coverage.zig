//! SVG path coverage for crates/gpui/src/svg_renderer.rs at
//! zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
//! Zig rewrite under Apache-2.0. The scan converter and stroker adapt
//! tiny-skia and tiny-skia-path 0.12.0, including src/{painter,mask}.rs and
//! src/pipeline/{blitter,lowp}.rs. Copyright 2006, 2008, 2009, 2011 The Android
//! Open Source Project, 2011, 2012, 2014, 2016, 2018 Google Inc., and 2020
//! Yevhenii Reizner. BSD-3-Clause, see coverage/LICENSE.
//! Mask ordering follows resvg 0.49.0 src/mask.rs, copyright 2019
//! the Resvg Authors, Apache-2.0 OR MIT.
//!
//! The SVG walker lends device-space path nodes, a paint source and a
//! destination for one synchronous call. All scratch belongs to that call.
//! Paint servers, image sampling, group isolation and filters stay with
//! the SVG backend. Unsupported operations delegate to the original painter
//! before any pixels change. Allocation failures always propagate.

const std = @import("std");
const z2d = @import("z2d");
const g = @import("coverage/geometry.zig");
const dash = @import("coverage/dash.zig");
const hairline = @import("coverage/hairline.zig");
const scan = @import("coverage/scan.zig");
const stroker = @import("coverage/stroke.zig");
const Allocator = std.mem.Allocator;
const RGBA = z2d.pixel.RGBA;
const Transformation = z2d.Transformation;
const FillOptions = z2d.painter.FillOptions;
const StrokeOptions = z2d.painter.StrokeOptions;

fn compatible(surface: *const z2d.Surface, pattern: *const z2d.Pattern, opts: anytype) bool {
    if (opts.operator != .src_over or opts.precision != .integer) return false;
    if (opts.anti_aliasing_mode != .default and opts.anti_aliasing_mode != .none) return false;
    if (surface.* != .image_surface_rgba and surface.* != .image_surface_alpha8) return false;
    if (surface.getWidth() > 8192 or surface.getHeight() > 8192) return false;
    if (pattern.* == .opaque_pattern) {
        if (!RGBA.fromPixel(pattern.opaque_pattern.pixel).canDemultiply()) return false;
    }
    return true;
}

/// Fill one shape, clip, or pattern region. Coordinates in nodes already
/// include ctm. Reconstruct source coordinates to round like a float path
/// transformed by a float matrix.
pub fn fill(allocator: Allocator, surface: *z2d.Surface, pattern: *const z2d.Pattern, nodes: []const z2d.PathNode, opts: FillOptions, ctm: Transformation) z2d.painter.FillError!void {
    if (!compatible(surface, pattern, opts) or !z2d.PathNode.isClosedNodeSet(nodes))
        return z2d.painter.fill(allocator, surface, pattern, nodes, opts);
    render(allocator, surface, pattern, nodes, opts, ctm) catch |err| switch (err) {
        error.UnsupportedPath => return z2d.painter.fill(allocator, surface, pattern, nodes, opts),
        error.OutOfMemory => return error.OutOfMemory,
    };
}

/// Stroke with one pen for both the native renderer and the fallback.
pub fn stroke(allocator: Allocator, surface: *z2d.Surface, pattern: *const z2d.Pattern, nodes: []const z2d.PathNode, opts: StrokeOptions) z2d.painter.StrokeError!void {
    if (!try tryStroke(allocator, surface, pattern, nodes, opts))
        return z2d.painter.stroke(allocator, surface, pattern, nodes, opts);
}

/// Stroke a device path with the original unscaled SVG pen. False leaves
/// the surface unchanged and requests the walker's device-pen fallback.
/// Singular transforms retain z2d's InvalidMatrix contract.
pub fn tryStroke(allocator: Allocator, surface: *z2d.Surface, pattern: *const z2d.Pattern, nodes: []const z2d.PathNode, opts: StrokeOptions) z2d.painter.StrokeError!bool {
    if (!compatible(surface, pattern, opts) or opts.line_width < 0) return false;
    _ = try opts.transformation.inverse();
    render(allocator, surface, pattern, nodes, opts, opts.transformation) catch |err| switch (err) {
        error.UnsupportedPath => return false,
        error.OutOfMemory => return error.OutOfMemory,
    };
    return true;
}

fn render(allocator: Allocator, surface: *z2d.Surface, pattern: *const z2d.Pattern, nodes: []const z2d.PathNode, opts: anytype, ctm: Transformation) g.Error!void {
    const inverse = ctm.inverse() catch return;
    const matrix = g.Matrix{
        .x = .{ @floatCast(ctm.ax), @floatCast(ctm.cx) },
        .y = .{ @floatCast(ctm.by), @floatCast(ctm.dy) },
        .translation = .{ @floatCast(ctm.tx), @floatCast(ctm.ty) },
    };
    if (!g.finite(matrix.x) or !g.finite(matrix.y) or !g.finite(matrix.translation)) return error.UnsupportedPath;
    var path = g.Path.init(allocator);
    defer path.deinit();
    try readPath(&path, nodes, inverse);
    const w = surface.getWidth();
    const h = surface.getHeight();
    const aa = opts.anti_aliasing_mode != .none;
    var sink = Painter{ .surface = surface, .pattern = pattern };
    if (@TypeOf(opts) == FillOptions) {
        try path.transform(matrix);
        return scan.fill(allocator, path.curves.items, w, h, opts.fill_rule == .even_odd, aa, &sink);
    } else {
        const resolution = matrix.resolution();
        var dashed = g.Path.init(allocator);
        defer dashed.deinit();
        const source = if (opts.dashes.len != 0) blk: {
            try dash.apply(&dashed, path.curves.items, opts.dashes, opts.dash_offset, resolution);
            break :blk &dashed;
        } else &path;
        const width: f32 = if (opts.hairline) 0 else @floatCast(opts.line_width);
        if (hairline.opacity(width, matrix, aa)) |alpha| {
            if (alpha == 0) return;
            sink.opacity = alpha;
            try source.transform(matrix);
            hairline.stroke(source.curves.items, w, h, opts.line_cap_mode, aa, &sink);
        } else {
            var outline = g.Path.init(allocator);
            defer outline.deinit();
            try stroker.outline(&outline, source.curves.items, opts, resolution);
            try outline.transform(matrix);
            try scan.fill(allocator, outline.curves.items, w, h, false, aa, &sink);
        }
    }
}

const DoublePoint = @Vector(2, f64);
fn point(inverse: Transformation, p: anytype) g.Error!DoublePoint {
    var x = p.x;
    var y = p.y;
    inverse.userToDevice(&x, &y);
    if (!std.math.isFinite(x) or !std.math.isFinite(y) or @max(@abs(x), @abs(y)) > 1e30) return error.UnsupportedPath;
    return .{ x, y };
}

fn readPath(path: *g.Path, nodes: []const z2d.PathNode, inverse: Transformation) g.Error!void {
    var current: ?DoublePoint = null;
    for (nodes) |node| switch (node) {
        .move_to => |m| {
            const p = try point(inverse, m.point);
            try path.moveTo(@floatCast(p));
            current = p;
        },
        .line_to => |l| {
            if (current == null) return error.UnsupportedPath;
            const p = try point(inverse, l.point);
            try path.lineTo(@floatCast(p));
            current = p;
        },
        .curve_to => |c| {
            const a = current orelse return error.UnsupportedPath;
            const b = try point(inverse, c.p1);
            const d = try point(inverse, c.p2);
            const end = try point(inverse, c.p3);
            // Both the SVG Q/T builder and TrueType outline builder elevate
            // their quadratics to cubics. Undo exact degree elevation before
            // quantization so a quadratic uses the quadratic edge stepper.
            const three: DoublePoint = @splat(3);
            const q0 = three * b - a;
            const q1 = three * d - end;
            const size = @max(1, @reduce(.Max, @max(@abs(a), @max(@abs(b), @max(@abs(d), @abs(end))))));
            if (@reduce(.Max, @abs(q0 - q1)) <= 64 * std.math.floatEps(f64) * size) {
                try path.quadTo(@floatCast((q0 + q1) * @as(DoublePoint, @splat(0.25))), @floatCast(end));
            } else {
                try path.append(.cubic(path.last(), @floatCast(b), @floatCast(d), @floatCast(end)));
            }
            current = end;
        },
        .close_path => {
            if (current == null) return error.UnsupportedPath;
            try path.close();
            // z2d supplies the corresponding implicit move as the next node.
            current = null;
        },
    };
}

/// tiny-skia's reproducible low-precision pipeline uses (n + 255) >> 8.
/// An opaque shader reduces SourceOver to Source and interpolates the
/// result once. Translucent sources are scaled before compositing.
fn div255(n: u32) u8 {
    return @intCast((n + 255) >> 8);
}

fn blend(src: RGBA, dst: RGBA, alpha: u8, is_opaque: bool) RGBA {
    if (is_opaque and alpha == 255) return src;
    var out: RGBA = undefined;
    const sa = div255(@as(u32, src.a) * alpha);
    inline for (.{ "r", "g", "b", "a" }) |field| {
        const s: u32 = @field(src, field);
        const d: u32 = @field(dst, field);
        @field(out, field) = if (is_opaque)
            div255(s * alpha + d * (255 - alpha))
        else
            div255(s * alpha) +| div255(d * (255 - sa));
    }
    return out;
}

const Painter = struct {
    surface: *z2d.Surface,
    pattern: *const z2d.Pattern,
    opacity: u8 = 255,

    pub fn pixel(self: *Painter, x: i32, y: i32, alpha: u8) void {
        const sample = self.pattern.getPixel(x, y);
        var src = RGBA.fromPixel(sample);
        if (self.opacity != 255) {
            inline for (.{ "r", "g", "b", "a" }) |field| {
                @field(src, field) = @intCast((@as(u32, @field(src, field)) * self.opacity + 127) / 255);
            }
        }
        if (src.a == 0) return;
        const is_opaque = self.pattern.* == .opaque_pattern and src.a == 255;
        switch (self.surface.*) {
            .image_surface_rgba => |s| {
                const dst = &s.getStride(x, y, 1).rgba[0];
                dst.* = blend(src, dst.*, alpha, is_opaque);
            },
            .image_surface_alpha8 => |s| {
                const dst = &s.buf[@intCast(y * s.pitch + x)];
                const sa = div255(@as(u32, src.a) * alpha);
                dst.* = if (is_opaque) div255(255 * @as(u32, alpha) + @as(u32, dst.*) * (255 - alpha)) else sa +| div255(@as(u32, dst.*) * (255 - sa));
            },
            else => unreachable,
        }
    }
};

/// DestinationIn from tiny-skia 0.12.0 src/painter.rs. Intersecting two
/// alpha masks uses the same arithmetic as applying a mask to a pixmap.
pub fn applyMask(dst: *z2d.Surface, mask: *const z2d.Surface) void {
    if ((dst.* != .image_surface_alpha8 and dst.* != .image_surface_rgba) or mask.* != .image_surface_alpha8 or dst.getWidth() != mask.getWidth() or dst.getHeight() != mask.getHeight()) {
        dst.composite(mask, .dst_in, 0, 0, .{ .precision = .float });
        return;
    }
    const width: usize = @intCast(mask.getWidth());
    var y: i32 = 0;
    while (y < mask.getHeight()) : (y += 1) {
        const alpha = mask.getStride(0, y, width).alpha8;
        switch (dst.getStride(0, y, width)) {
            .alpha8 => |row| {
                for (row, alpha) |*v, a| v.a = div255(@as(u32, v.a) * a.a);
            },
            .rgba => |row| {
                for (row, alpha) |*p, a| {
                    inline for (.{ "r", "g", "b", "a" }) |field| {
                        @field(p.*, field) = div255(@as(u32, @field(p.*, field)) * a.a);
                    }
                }
            },
            else => unreachable,
        }
    }
}

/// Rasterize the actual transformed region into the caller's zeroed alpha
/// plane, then apply it before luminance conversion, as in resvg src/mask.rs
/// and tiny-skia 0.12.0 src/mask.rs. False requests the original fallback.
pub fn maskRegion(allocator: Allocator, canvas: *const z2d.Surface, out: *z2d.Surface, ctm: Transformation, rect: [4]f64, luminance: bool) Allocator.Error!bool {
    if (canvas.* != .image_surface_rgba or out.* != .image_surface_alpha8 or
        canvas.getWidth() != out.getWidth() or canvas.getHeight() != out.getHeight()) return false;
    const x: f32 = @floatCast(rect[0]);
    const y: f32 = @floatCast(rect[1]);
    const right = x + @as(f32, @floatCast(rect[2]));
    const bottom = y + @as(f32, @floatCast(rect[3]));
    const matrix = g.Matrix{
        .x = .{ @floatCast(ctm.ax), @floatCast(ctm.cx) },
        .y = .{ @floatCast(ctm.by), @floatCast(ctm.dy) },
        .translation = .{ @floatCast(ctm.tx), @floatCast(ctm.ty) },
    };
    const a = matrix.map(.{ x, y });
    const b = matrix.map(.{ right, y });
    const c = matrix.map(.{ right, bottom });
    const d = matrix.map(.{ x, bottom });
    const corners = [_]g.Curve{
        .{ .degree = 0, .p = .{ a, g.zero, g.zero, g.zero } },
        .line(a, b),
        .line(b, c),
        .line(c, d),
        .line(d, a),
    };
    const white = z2d.Pattern{ .opaque_pattern = .{ .pixel = .{ .alpha8 = .{ .a = 255 } } } };
    var sink = Painter{ .surface = out, .pattern = &white };
    scan.fill(allocator, &corners, out.getWidth(), out.getHeight(), false, true, &sink) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnsupportedPath => return false,
    };
    const width: usize = @intCast(out.getWidth());
    var row: i32 = 0;
    while (row < out.getHeight()) : (row += 1) {
        const pixels = canvas.getStride(0, row, width).rgba;
        for (pixels, out.getStride(0, row, width).alpha8) |pixel, *level| {
            const region = level.a;
            const alpha = div255(@as(u32, pixel.a) * region);
            if (!luminance or alpha == 0) {
                level.a = alpha;
                continue;
            }
            const coverage = @as(f32, @floatFromInt(alpha)) / 255;
            const rgb = struct {
                fn channel(value: u8, cut: u8, opacity: f32) f32 {
                    return (@as(f32, @floatFromInt(div255(@as(u32, value) * cut))) / 255) / opacity;
                }
            };
            const luma = rgb.channel(pixel.r, region, coverage) * 0.2126 +
                rgb.channel(pixel.g, region, coverage) * 0.7152 +
                rgb.channel(pixel.b, region, coverage) * 0.0722;
            level.a = @intFromFloat(@ceil(std.math.clamp(luma * coverage * 255, 0, 255)));
        }
    }
    return true;
}

test {
    _ = @import("coverage/tests.zig");
}
