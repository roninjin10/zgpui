//! Zig rewrite under Apache-2.0 of the layout projection and conversions in
//! crates/gpui/src/taffy.rs, with defaults from crates/gpui/src/style.rs.

const std = @import("std");
const z = @import("zafi");
const g = @import("../geometry.zig");
const snap = @import("rounding.zig");

const style_types = @import("../style.zig");
pub const Display = style_types.Display;
pub const Position = style_types.Position;
pub const Overflow = style_types.Overflow;
pub const FlexDirection = style_types.FlexDirection;
pub const FlexWrap = style_types.FlexWrap;
pub const AlignItems = style_types.AlignItems;
pub const AlignSelf = style_types.AlignSelf;
pub const AlignContent = style_types.AlignContent;
pub const JustifyContent = style_types.JustifyContent;
pub const GridTemplateMinSize = style_types.GridTemplateMinSize;
pub const GridTemplate = style_types.GridTemplate;

/// Only the fields that participate in layout. All lengths are authored in
/// logical units. Keep the same snapshot for comparison and conversion so
/// changing a paint property never invalidates a layout.
pub const LayoutStyle = struct {
    display: Display = .block,
    overflow: g.Point(Overflow) = .{},
    scrollbar_width: g.AbsoluteLength = .ZERO,
    position: Position = .relative,
    inset: g.Edges(g.Length) = .auto(),
    size: g.Size(g.Length) = .auto(),
    min_size: g.Size(g.Length) = .auto(),
    max_size: g.Size(g.Length) = .auto(),
    aspect_ratio: ?f32 = null,
    margin: g.Edges(g.Length) = .{},
    padding: g.Edges(g.DefiniteLength) = .{},
    border_widths: g.Edges(g.AbsoluteLength) = .{},
    align_items: ?AlignItems = null,
    align_self: ?AlignSelf = null,
    align_content: ?AlignContent = null,
    justify_content: ?JustifyContent = null,
    gap: g.Size(g.DefiniteLength) = .{},
    flex_direction: FlexDirection = .row,
    flex_wrap: FlexWrap = .no_wrap,
    flex_basis: g.Length = .auto,
    flex_grow: f32 = 0,
    flex_shrink: f32 = 1,
    grid_rows: ?GridTemplate = null,
    grid_cols: ?GridTemplate = null,
    grid_location: ?g.GridLocation = null,

    /// Accepts a Style value or pointer. Enum tags and nested records are
    /// matched by name, independent of the declaring module and field order.
    /// A partial record inherits the layout defaults for omitted fields.
    pub fn fromStyle(style: anytype) LayoutStyle {
        const S = @TypeOf(style);
        if (S == LayoutStyle) return style;
        if (S == *const LayoutStyle or S == *LayoutStyle) return style.*;
        const Record = if (@typeInfo(S) == .pointer) @typeInfo(S).pointer.child else S;
        var result: LayoutStyle = .{};
        inline for (@typeInfo(LayoutStyle).@"struct".field_names) |name| {
            if (@hasField(Record, name))
                @field(result, name) = byName(@FieldType(LayoutStyle, name), @field(style, name));
        }
        return result;
    }

    // Compare only active payloads. Taking pointers to the component
    // fields avoids passing large edge records by value on every cache hit.
    inline fn sameLength(comptime T: type, a: *const T, b: *const T) bool {
        if (T == g.Length) return switch (a.*) {
            .auto => b.* == .auto,
            .definite => |*v| b.* == .definite and sameLength(g.DefiniteLength, v, &b.definite),
        };
        if (T == g.DefiniteLength) return switch (a.*) {
            .fraction => |f| b.* == .fraction and f == b.fraction,
            .absolute => |*v| b.* == .absolute and sameLength(g.AbsoluteLength, v, &b.absolute),
        };
        return switch (a.*) {
            // Fast path for ordinary values, preserving canonical pixel
            // equality for identical NaN payloads as well.
            .pixels => |p| b.* == .pixels and (p.value == b.pixels.value or p.eql(b.pixels)),
            .rems => |r| b.* == .rems and r.eql(b.rems),
        };
    }

    pub fn eql(self: *const LayoutStyle, other: *const LayoutStyle) bool {
        return self.matches(other);
    }

    /// Compare with a borrowed Style or LayoutStyle without first making a
    /// copy. Enumerating the snapshot fields excludes all paint-only data.
    /// Keeping this out of line also keeps the request's other arguments
    /// out of each branch of the generated union comparisons.
    pub noinline fn matches(self: *const LayoutStyle, other: anytype) bool {
        inline for (@typeInfo(LayoutStyle).@"struct".field_names) |name| {
            const T = @FieldType(LayoutStyle, name);
            const a = &@field(self, name);
            const b = &@field(other, name);
            if (T == g.Edges(g.Length) or T == g.Edges(g.AbsoluteLength) or T == g.Edges(g.DefiniteLength) or
                T == g.Size(g.Length) or T == g.Size(g.DefiniteLength))
            {
                inline for (@typeInfo(T).@"struct".field_names) |component| {
                    if (!sameLength(@FieldType(T, component), &@field(a, component), &@field(b, component))) return false;
                }
            } else if (T == g.Length or T == g.AbsoluteLength or T == g.DefiniteLength) {
                if (!sameLength(T, a, b)) return false;
            } else if (comptime std.meta.hasFn(T, "eql")) {
                if (!a.eql(b.*)) return false;
            } else if (!std.meta.eql(a.*, b.*)) return false;
        }
        return true;
    }

    pub fn hasTemplates(self: *const LayoutStyle) bool {
        return self.grid_rows != null or self.grid_cols != null;
    }

    /// Zafi borrows its grid slices. The caller owns stable template storage
    /// until the corresponding style has been removed from the tree.
    pub fn toZafi(self: *const LayoutStyle, rem_size: g.Pixels, scale_factor: f32, templates: ?*const GridTemplates) z.Style {
        const units = Units{ .rem_size = rem_size, .scale_factor = scale_factor };
        const location = self.grid_location orelse g.GridLocation{};
        return .{
            .display = byName(z.Display, self.display),
            .overflow = byName(z.Point(z.Overflow), self.overflow),
            .scrollbar_width = units.absolute(self.scrollbar_width),
            .position = byName(z.Position, self.position),
            .inset = units.rect(z.LengthPercentageAuto, self.inset),
            .size = units.size(z.Dimension, self.size),
            .min_size = units.size(z.LengthPercentageAuto, self.min_size),
            .max_size = units.size(z.LengthPercentageAuto, self.max_size),
            .aspect_ratio = self.aspect_ratio,
            .margin = units.rect(z.LengthPercentageAuto, self.margin),
            .padding = units.rect(z.LengthPercentage, self.padding),
            .border = units.rect(z.LengthPercentage, self.border_widths),
            .align_items = if (self.align_items) |a| .{ .keyword = byName(z.AlignItemsKeyword, a) } else .NORMAL,
            .align_self = if (self.align_self) |a| .{ .keyword = byName(z.AlignItemsKeyword, a) } else null,
            .align_content = if (self.align_content) |a| .{ .keyword = byName(z.AlignContentKeyword, a) } else .NORMAL,
            .justify_content = if (self.justify_content) |a| .{ .keyword = byName(z.AlignContentKeyword, a) } else .NORMAL,
            .gap = units.size(z.LengthPercentage, self.gap),
            .flex_direction = byName(z.FlexDirection, self.flex_direction),
            .flex_wrap = byName(z.FlexWrap, self.flex_wrap),
            .flex_basis = units.length(z.Dimension, self.flex_basis),
            .flex_grow = self.flex_grow,
            .flex_shrink = self.flex_shrink,
            .grid_template_rows = if (self.grid_rows != null) &templates.?.rows else &.{},
            .grid_template_columns = if (self.grid_cols != null) &templates.?.columns else &.{},
            .grid_row = gridLine(location.row),
            .grid_column = gridLine(location.column),
        };
    }
};

fn byName(comptime T: type, source: anytype) T {
    const S = @TypeOf(source);
    if (T == S) return source;
    return switch (@typeInfo(T)) {
        .optional => |opt| switch (@typeInfo(S)) {
            .null => null,
            .optional => if (source) |value| byName(opt.child, value) else null,
            else => byName(opt.child, source),
        },
        .@"enum" => if (@typeInfo(S) == .enum_literal) source else switch (source) {
            inline else => |value| @field(T, @tagName(value)),
        },
        .@"struct" => |info| blk: {
            var result: T = undefined;
            inline for (info.field_names) |name| {
                @field(result, name) = byName(@FieldType(T, name), @field(source, name));
            }
            break :blk result;
        },
        else => source,
    };
}

fn placement(value: g.GridPlacement) z.GridPlacement {
    return switch (value) {
        .auto => .auto,
        .line => |line| .{ .line = line },
        .span => |span| .{ .span = span },
    };
}

fn gridLine(range: g.GridLocation.Range) z.Line(z.GridPlacement) {
    return .{ .start = placement(range.start), .end = placement(range.end) };
}

/// Storage for the two possible repeats. Track definitions themselves are
/// immutable constants shared across all grids.
pub const GridTemplates = struct {
    rows: [1]z.GridTemplateComponent,
    columns: [1]z.GridTemplateComponent,

    pub fn init(style: *const LayoutStyle) GridTemplates {
        return .{
            .rows = .{component(style.grid_rows orelse .{})},
            .columns = .{component(style.grid_cols orelse .{})},
        };
    }

    fn component(template: GridTemplate) z.GridTemplateComponent {
        const tracks: []const z.TrackSizingFunction = switch (template.min_size) {
            .zero => &.{.{ .min = .zero, .max = comptime .fr(1) }},
            .min_content => &.{.{ .min = .min_content, .max = comptime .fr(1) }},
            .max_content => &.{.{ .min = .zero, .max = .max_content }},
        };
        return .{ .repeat = .{ .count = .{ .count = template.repeat }, .tracks = tracks } };
    }
};

const Units = struct {
    rem_size: g.Pixels,
    scale_factor: f32,

    fn absolute(self: Units, value: g.AbsoluteLength) f32 {
        return snap.roundToDevicePixel(value.toPixels(self.rem_size).value, self.scale_factor);
    }

    fn length(self: Units, comptime T: type, value: anytype) T {
        return switch (@TypeOf(value)) {
            g.Length => switch (value) {
                .auto => if (T == z.Dimension) .auto else T.auto(),
                .definite => |v| self.length(T, v),
            },
            g.DefiniteLength => switch (value) {
                .absolute => |v| .length(self.absolute(v)),
                .fraction => |v| .percent(v),
            },
            // Borders are the only absolute-only edges, and use stroke snapping.
            g.AbsoluteLength => .length(snap.roundStrokeToDevicePixel(value.toPixels(self.rem_size).value, self.scale_factor)),
            else => @compileError("unsupported layout length"),
        };
    }

    fn size(self: Units, comptime T: type, value: anytype) z.Size(T) {
        return .{ .width = self.length(T, value.width), .height = self.length(T, value.height) };
    }

    fn rect(self: Units, comptime T: type, value: anytype) z.Rect(T) {
        return .{
            .top = self.length(T, value.top),
            .right = self.length(T, value.right),
            .bottom = self.length(T, value.bottom),
            .left = self.length(T, value.left),
        };
    }
};

test "project foreign style tags and resolve all layout properties" {
    const Other = struct {
        display: enum { none, grid, block, flex } = .grid,
        overflow: struct { x: enum { hidden, scroll, visible, clip }, y: enum { hidden, scroll, visible, clip } } = .{ .x = .scroll, .y = .clip },
        position: enum { absolute, relative } = .absolute,
        align_items: ?enum { baseline, flex_start } = .flex_start,
        flex_direction: enum { column_reverse, row } = .column_reverse,
        flex_wrap: enum { wrap_reverse, no_wrap } = .wrap_reverse,
        grid_cols: ?struct { min_size: enum { max_content, zero }, repeat: u16 } = .{ .repeat = 3, .min_size = .max_content },
        background: u32 = 0,
    };
    var input = Other{};
    var style = LayoutStyle.fromStyle(&input);
    input.background = 42;
    try std.testing.expect(style.eql(&LayoutStyle.fromStyle(input)));
    style.grid_rows = .{ .repeat = 2, .min_size = .min_content };
    style.grid_location = .{ .row = .{ .start = .{ .line = -2 }, .end = .{ .span = 3 } } };
    style.size = .init(.from(g.rems(1.25)), .from(g.relative(0.25)));
    style.min_size.width = .from(g.px(0.5));
    style.max_size.width = .from(g.relative(0.75));
    style.aspect_ratio = 1.5;
    style.scrollbar_width = .from(g.rems(0.5));
    style.margin.left = .auto;
    style.inset.bottom = .from(g.px(-1));
    style.padding.right = .from(g.px(1));
    style.gap = .init(.from(g.rems(0.5)), .from(g.relative(0.2)));
    style.align_self = .baseline;
    style.align_content = .space_around;
    style.justify_content = .space_evenly;
    style.flex_basis = .from(g.relative(0.3));
    style.flex_grow = 2;
    style.flex_shrink = 3;
    const templates = GridTemplates.init(&style);
    const s = style.toZafi(g.px(16), 1.5, &templates);
    const t = std.testing;
    try t.expect(s.display == .grid and s.position == .absolute);
    try t.expect(s.overflow.x == .scroll and s.overflow.y == .clip);
    try t.expect(s.flex_direction == .column_reverse and s.flex_wrap == .wrap_reverse);
    try t.expect(s.align_items.keyword == .flex_start and s.align_self.?.keyword == .baseline);
    try t.expect(s.align_content.keyword == .space_around and s.justify_content.keyword == .space_evenly);
    try t.expectEqual(30, s.size.width.resolve(null).?);
    try t.expectEqual(25, s.size.height.resolve(100).?);
    try t.expectEqual(1, s.min_size.width.resolve_to_option(null).?);
    try t.expectEqual(75, s.max_size.width.resolve_to_option(100).?);
    try t.expectEqual(1.5, s.aspect_ratio.?);
    try t.expectEqual(12, s.scrollbar_width);
    try t.expect(s.margin.left.is_auto() and s.inset.top.is_auto());
    try t.expectEqual(-1, s.inset.bottom.resolve_to_option(null).?);
    try t.expectEqual(1, s.padding.right.resolve(0));
    try t.expectEqual(12, s.gap.width.resolve(0));
    try t.expectEqual(20, s.gap.height.resolve(100));
    try t.expectEqual(3, s.flex_basis.resolve(10).?);
    try t.expect(s.flex_grow == 2 and s.flex_shrink == 3);
    try t.expectEqual(3, s.grid_template_columns[0].repeat.count.count);
    try t.expectEqual(z.TrackSizingFunction{ .min = .zero, .max = .max_content }, s.grid_template_columns[0].repeat.tracks[0]);
    try t.expectEqual(z.TrackSizingFunction{ .min = .min_content, .max = .fr(1) }, s.grid_template_rows[0].repeat.tracks[0]);
    try t.expect(s.grid_row.start.line == -2 and s.grid_row.end.span == 3 and s.grid_column.start == .auto);
}

test "default style and border widths use GPUI stroke snapping" {
    const style = LayoutStyle{ .border_widths = .{
        .top = .ZERO,
        .right = .from(g.px(0.4)),
        .bottom = .from(g.px(0.5)),
        .left = .from(g.px(1.6)),
    } };
    const s = style.toZafi(g.px(16), 1, null);
    try std.testing.expect(s.display == .block and s.position == .relative);
    try std.testing.expect(s.size.width.is_auto() and s.min_size.height.is_auto() and s.max_size.width.is_auto());
    try std.testing.expect(s.align_items.keyword == .normal and s.align_self == null);
    try std.testing.expectEqual(0, s.border.top.resolve(0));
    try std.testing.expectEqual(1, s.border.right.resolve(0));
    try std.testing.expectEqual(1, s.border.bottom.resolve(0));
    try std.testing.expectEqual(2, s.border.left.resolve(0));
}
