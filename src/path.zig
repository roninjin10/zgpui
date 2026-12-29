//! Paths in logical pixels, expanded to closed contours for GPU winding fills.
//! Zig rewrite under Apache-2.0 of crates/gpui/src/path.rs and path/winding.rs
//! from zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Build borrows the builder. Release the builder, each Path handle, and each
//! binned PathTiles independently with deinit. Clone retains a shared path.
//!
//!     var builder = try PathBuilder.fromSvg(allocator, "M0 0 H80 V60 Z");
//!     defer builder.deinit();
//!     var shape = try builder.build();
//!     defer shape.deinit();
//!     var upload = try shape.bin(allocator, display_scale);
//!     defer upload.deinit();
//!     upload.retainVisible(device_mask);
const std = @import("std");
const g = @import("geometry.zig");
const curve = @import("path/curve.zig");
const winding = @import("path/winding.zig");
const svg = @import("path/svg.zig");
const stroker = @import("path/stroke.zig");
const Allocator = std.mem.Allocator;
const Pixels = g.Pixels;
const Point = g.Point(Pixels);

pub const PathPoint = curve.Vec;
pub const Segment = curve.Segment;
pub const PathCurve = curve.PathCurve;
pub const PathTile = curve.PathTile;
pub const PathTiles = winding.PathTiles;
pub const Binner = winding.Binner;
pub const BuildError = curve.BuildError;
pub const BinError = winding.BinError;
pub const SvgError = svg.SvgError;
const Vec = PathPoint;

pub const LineCap = enum { butt, square, round };
pub const LineJoin = enum { miter, miter_clip, round, bevel };
pub const FillRule = enum { even_odd, non_zero };

/// Width and dash intervals are logical pixels after applying the transform.
pub const StrokeOptions = struct {
    line_width: f32 = 1,
    line_cap: LineCap = .butt,
    line_join: LineJoin = .miter,
    /// Beyond this ratio a miter is beveled, or truncated for miter_clip.
    miter_limit: f32 = 4,
};
pub const FillOptions = struct { fill_rule: FillRule = .even_odd };
pub const PathStyle = union(enum) { stroke: StrokeOptions, fill: FillOptions };

/// Euclid-compatible affine coefficients. A point maps to
/// (m11*x + m21*y + m31, m12*x + m22*y + m32).
pub const Transform = struct {
    m11: f32 = 1,
    m12: f32 = 0,
    m21: f32 = 0,
    m22: f32 = 1,
    m31: f32 = 0,
    m32: f32 = 0,

    pub fn translation(x: f32, y: f32) Transform {
        return .{ .m31 = x, .m32 = y };
    }
    pub fn scaling(x: f32, y: f32) Transform {
        return .{ .m11 = x, .m22 = y };
    }
    pub fn rotation(degrees: f32) Transform {
        const radians = g.degrees(degrees).value;
        const c = @cos(radians);
        const s = @sin(radians);
        return .{ .m11 = c, .m12 = s, .m21 = -s, .m22 = c };
    }
    pub fn then(a: Transform, b: Transform) Transform {
        return .{
            .m11 = a.m11 * b.m11 + a.m12 * b.m21,
            .m12 = a.m11 * b.m12 + a.m12 * b.m22,
            .m21 = a.m21 * b.m11 + a.m22 * b.m21,
            .m22 = a.m21 * b.m12 + a.m22 * b.m22,
            .m31 = a.m31 * b.m11 + a.m32 * b.m21 + b.m31,
            .m32 = a.m31 * b.m12 + a.m32 * b.m22 + b.m32,
        };
    }
    pub fn apply(self: Transform, p: Vec) Vec {
        return .init(self.m11 * p.x + self.m21 * p.y + self.m31, self.m12 * p.x + self.m22 * p.y + self.m32);
    }
    fn segment(self: Transform, s: Segment) Segment {
        return switch (s.verb) {
            .close => s,
            .move => .{ .verb = .move, .to = self.apply(s.to) },
            .line => .line(self.apply(s.to)),
            .quad => .quad(self.apply(s.c1), self.apply(s.to)),
            .cubic => .cubic(self.apply(s.c1), self.apply(s.c2), self.apply(s.to)),
        };
    }
};

/// SVG-style path builder. Commands after close resume at the contour start.
/// If a first drawing command has no move, its endpoint becomes the start.
pub const PathBuilder = struct {
    allocator: Allocator,
    style: PathStyle = .{ .fill = .{} },
    commands: std.ArrayList(Segment) = .empty,
    dashes: []Pixels = &.{},
    matrix: ?Transform = null,
    current: Vec = .{},
    first: Vec = .{},
    open: bool = false,

    /// Default to even-odd fill. The allocator must outlive the resulting paths.
    pub fn init(allocator: Allocator) PathBuilder {
        return .{ .allocator = allocator };
    }
    pub fn fill(allocator: Allocator) PathBuilder {
        return init(allocator);
    }
    pub fn stroke(allocator: Allocator, width: Pixels) PathBuilder {
        return .{ .allocator = allocator, .style = .{ .stroke = .{ .line_width = width.value } } };
    }
    pub fn deinit(self: *PathBuilder) void {
        self.commands.deinit(self.allocator);
        self.allocator.free(self.dashes);
        self.* = undefined;
    }
    /// Copy an existing sequence of absolute SVG commands into a new builder.
    pub fn fromSegments(allocator: Allocator, commands: []const Segment) Allocator.Error!PathBuilder {
        var builder = init(allocator);
        errdefer builder.deinit();
        for (commands) |s| try builder.push(s);
        return builder;
    }
    /// Parse a complete SVG path-data string. The input is borrowed only
    /// during parsing. SVG arcs end exactly at their declared endpoints.
    pub fn fromSvg(allocator: Allocator, data: []const u8) SvgError!PathBuilder {
        var builder = init(allocator);
        errdefer builder.deinit();
        try builder.appendSvg(data);
        return builder;
    }
    /// Parse one SVG 'd' attribute. A syntax or allocation failure leaves
    /// existing commands and the current position unchanged.
    pub fn appendSvg(self: *PathBuilder, data: []const u8) SvgError!void {
        const n = self.commands.items.len;
        const p = self.current;
        const first = self.first;
        const open = self.open;
        errdefer {
            self.commands.items.len = n;
            self.current = p;
            self.first = first;
            self.open = open;
        }
        try svg.parse(self, data);
    }
    /// Untransformed commands, borrowed until the next mutation.
    pub fn segments(self: *const PathBuilder) []const Segment {
        return self.commands.items;
    }
    pub fn currentPosition(self: *const PathBuilder) Point {
        return self.current.toPixels();
    }
    /// Transfer the builder by value, as with GPUI's with_style.
    pub fn withStyle(self: PathBuilder, style: PathStyle) PathBuilder {
        var result = self;
        result.style = style;
        return result;
    }
    /// Own a copy and double odd-length patterns. Invalid intervals fall
    /// back to a solid stroke. Fill paths ignore this setting.
    pub fn dashArray(self: *PathBuilder, pattern: []const Pixels) Allocator.Error!void {
        const n = if (pattern.len % 2 == 1) (std.math.mul(usize, pattern.len, 2) catch return error.OutOfMemory) else pattern.len;
        const copy = try self.allocator.alloc(Pixels, n);
        @memcpy(copy[0..pattern.len], pattern);
        if (n > pattern.len) @memcpy(copy[pattern.len..], pattern);
        self.allocator.free(self.dashes);
        self.dashes = copy;
    }
    /// Append an absolute command, applying SVG's implicit move conventions.
    pub fn push(self: *PathBuilder, s: Segment) Allocator.Error!void {
        if (s.verb == .close) return self.close();
        if (s.verb == .move or self.commands.items.len == 0) {
            try self.commands.append(self.allocator, .{ .verb = .move, .to = s.to });
            self.first = s.to;
        } else {
            try self.commands.ensureUnusedCapacity(self.allocator, if (self.open) 1 else 2);
            if (!self.open) self.commands.appendAssumeCapacity(.{ .verb = .move, .to = self.first });
            self.commands.appendAssumeCapacity(s);
        }
        self.open = true;
        self.current = s.to;
    }
    pub fn moveTo(self: *PathBuilder, to: Point) Allocator.Error!void {
        try self.push(.{ .verb = .move, .to = .fromPixels(to) });
    }
    pub fn lineTo(self: *PathBuilder, to: Point) Allocator.Error!void {
        try self.push(.line(.fromPixels(to)));
    }
    /// Quadratic Bézier with the endpoint first, as in GPUI.
    pub fn curveTo(self: *PathBuilder, to: Point, ctrl: Point) Allocator.Error!void {
        try self.push(.quad(.fromPixels(ctrl), .fromPixels(to)));
    }
    /// Cubic Bézier with the endpoint first and controls in traversal order.
    pub fn cubicBezierTo(self: *PathBuilder, to: Point, control_a: Point, control_b: Point) Allocator.Error!void {
        try self.push(.cubic(.fromPixels(control_a), .fromPixels(control_b), .fromPixels(to)));
    }
    /// Elliptical arc with x-axis rotation in degrees. Matches Lyon's builder,
    /// which recomputes the start angle after converting to center form.
    /// This can shift endpoints for unequal radii.
    pub fn arcTo(self: *PathBuilder, radii: Point, x_rotation: Pixels, large_arc: bool, sweep: bool, to: Point) BuildError!void {
        try svg.arc(self, .fromPixels(radii), x_rotation.value, large_arc, sweep, .fromPixels(to));
    }
    /// As arcTo, with the destination relative to currentPosition().
    pub fn relativeArcTo(self: *PathBuilder, radii: Point, x_rotation: Pixels, large_arc: bool, sweep: bool, delta: Point) BuildError!void {
        try svg.arc(self, .fromPixels(radii), x_rotation.value, large_arc, sweep, self.current.add(.fromPixels(delta)));
    }
    /// Start a contour at the first vertex. An empty polygon is a no-op.
    pub fn addPolygon(self: *PathBuilder, points: []const Point, closed: bool) Allocator.Error!void {
        if (points.len == 0) return;
        try self.commands.ensureUnusedCapacity(self.allocator, points.len + @as(usize, @intFromBool(closed)));
        try self.moveTo(points[0]);
        for (points[1..]) |p| try self.lineTo(p);
        if (closed) try self.close();
    }
    pub fn close(self: *PathBuilder) Allocator.Error!void {
        if (!self.open) return;
        try self.commands.append(self.allocator, .{ .verb = .close });
        self.open = false;
        self.current = self.first;
    }
    /// Replace the transform. Translate, scale and rotate compose in call order.
    pub fn transform(self: *PathBuilder, matrix: Transform) void {
        self.matrix = matrix;
    }
    fn compose(self: *PathBuilder, matrix: Transform) void {
        self.matrix = if (self.matrix) |m| m.then(matrix) else matrix;
    }
    pub fn translate(self: *PathBuilder, to: Point) void {
        self.compose(.translation(to.x.value, to.y.value));
    }
    pub fn scale(self: *PathBuilder, factor: f32) void {
        self.compose(.scaling(factor, factor));
    }
    /// Positive angles are clockwise in GPUI's y-down coordinate system.
    pub fn rotate(self: *PathBuilder, degrees: f32) void {
        self.compose(.rotation(degrees));
    }
    /// Transforms the centerline before expanding strokes. Open fills are closed.
    pub fn build(self: *const PathBuilder) BuildError!Path {
        var outline = curve.Outline{ .allocator = self.allocator };
        defer outline.deinit();
        const rule: FillRule = switch (self.style) {
            .fill => |options| blk: {
                for (self.segments()) |s| try outline.push(if (self.matrix) |m| m.segment(s) else s);
                break :blk options.fill_rule;
            },
            .stroke => |options| blk: {
                const segments_in = self.segments();
                const mapped = if (self.matrix) |m| mapped: {
                    const copy = try self.allocator.alloc(Segment, segments_in.len);
                    for (segments_in, copy) |s, *target| target.* = m.segment(s);
                    break :mapped copy;
                } else null;
                defer if (mapped) |copy| self.allocator.free(copy);
                try stroker.expand(&outline, mapped orelse segments_in, options, self.dashes);
                break :blk .non_zero;
            },
        };
        try outline.close();
        return Path.take(&outline, rule);
    }
};

/// Immutable, atomically reference-counted closed contours in logical pixels.
pub const Path = struct {
    const Shared = struct {
        refs: std.atomic.Value(usize) = .init(1),
        allocator: Allocator,
        data: []const PathCurve,
    };
    shared: ?*Shared = null,
    even_odd: bool = true,

    fn take(outline: *curve.Outline, rule: FillRule) !Path {
        var result = Path{ .even_odd = rule == .even_odd };
        if (outline.curves.items.len != 0) {
            const shared = try outline.allocator.create(Shared);
            errdefer outline.allocator.destroy(shared);
            shared.* = .{ .allocator = outline.allocator, .data = try outline.curves.toOwnedSlice(outline.allocator) };
            result.shared = shared;
        }
        return result;
    }
    /// O(1) retain. Each owning handle must be released once.
    pub fn clone(self: Path) Path {
        if (self.shared) |shared| _ = shared.refs.fetchAdd(1, .monotonic);
        return self;
    }
    pub fn deinit(self: *Path) void {
        if (self.shared) |shared| {
            if (shared.refs.fetchSub(1, .acq_rel) == 1) {
                const allocator = shared.allocator;
                allocator.free(shared.data);
                allocator.destroy(shared);
            }
        }
        self.* = .{};
    }
    /// Logical-pixel coefficients borrowed for the lifetime of the path.
    pub fn curves(self: Path) []const PathCurve {
        return if (self.shared) |shared| shared.data else &.{};
    }
    pub fn evenOdd(self: Path) bool {
        return self.even_odd;
    }
    /// Device-space tiles for one positive, finite display scale. For repeated
    /// draws Binner.bin can reuse scratch space between different paths.
    pub fn bin(self: Path, allocator: Allocator, scale: f32) BinError!PathTiles {
        var binner = Binner.init(allocator);
        defer binner.deinit();
        return binner.bin(allocator, self.curves(), self.evenOdd(), scale);
    }
};

test {
    _ = @import("path/tests.zig");
}
