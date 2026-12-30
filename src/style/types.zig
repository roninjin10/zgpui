//! Layout, paint and text values shared by styled elements.
const std = @import("std");
const g = @import("../geometry.zig");
const c = @import("../color.zig");
const records = @import("../geometry/json.zig");
const json = @import("json.zig");
const Pixels = g.Pixels;
const Rect = g.Bounds(Pixels);

pub const GridTemplateMinSize = enum {
    zero,
    min_content,
    max_content,

    pub const default: @This() = .zero;
    const Codec = json.Enum(@This(), &.{ "Zero", "MinContent", "MaxContent" });
    pub const json_schema = Codec.schema;
    pub const jsonStringify = Codec.stringify;
    pub const jsonParse = Codec.parse;
    pub const jsonParseFromValue = Codec.fromValue;
};

pub const Visibility = enum {
    visible,
    hidden,

    pub const default: @This() = .visible;
    const Codec = json.Enum(@This(), &.{ "Visible", "Hidden" });
    pub const json_schema = Codec.schema;
    pub const jsonStringify = Codec.stringify;
    pub const jsonParse = Codec.parse;
    pub const jsonParseFromValue = Codec.fromValue;
};

pub const Display = enum {
    block,
    flex,
    grid,
    none,

    pub const default: @This() = .flex;
    const Codec = json.Enum(@This(), &.{ "Block", "Flex", "Grid", "None" });
    pub const json_schema = Codec.schema;
    pub const jsonStringify = Codec.stringify;
    pub const jsonParse = Codec.parse;
    pub const jsonParseFromValue = Codec.fromValue;
};

pub const WhiteSpace = enum {
    normal,
    nowrap,

    pub const default: @This() = .normal;
    const Codec = json.Enum(@This(), &.{ "Normal", "Nowrap" });
    pub const json_schema = Codec.schema;
    pub const jsonStringify = Codec.stringify;
    pub const jsonParse = Codec.parse;
    pub const jsonParseFromValue = Codec.fromValue;
};

pub const FlexWrap = enum {
    no_wrap,
    wrap,
    wrap_reverse,

    pub const default: @This() = .no_wrap;
    const Codec = json.Enum(@This(), &.{ "NoWrap", "Wrap", "WrapReverse" });
    pub const json_schema = Codec.schema;
    pub const jsonStringify = Codec.stringify;
    pub const jsonParse = Codec.parse;
    pub const jsonParseFromValue = Codec.fromValue;
};

pub const FlexDirection = enum {
    row,
    column,
    row_reverse,
    column_reverse,

    pub const default: @This() = .row;
    const Codec = json.Enum(@This(), &.{ "Row", "Column", "RowReverse", "ColumnReverse" });
    pub const json_schema = Codec.schema;
    pub const jsonStringify = Codec.stringify;
    pub const jsonParse = Codec.parse;
    pub const jsonParseFromValue = Codec.fromValue;
};

pub const Overflow = enum {
    visible,
    clip,
    hidden,
    scroll,

    pub const default: @This() = .visible;
    const Codec = json.Enum(@This(), &.{ "Visible", "Clip", "Hidden", "Scroll" });
    pub const json_schema = Codec.schema;
    pub const jsonStringify = Codec.stringify;
    pub const jsonParse = Codec.parse;
    pub const jsonParseFromValue = Codec.fromValue;
};

pub const Position = enum {
    relative,
    absolute,

    pub const default: @This() = .relative;
    const Codec = json.Enum(@This(), &.{ "Relative", "Absolute" });
    pub const json_schema = Codec.schema;
    pub const jsonStringify = Codec.stringify;
    pub const jsonParse = Codec.parse;
    pub const jsonParseFromValue = Codec.fromValue;
};

pub const AlignItems = enum {
    start,
    end,
    flex_start,
    flex_end,
    center,
    baseline,
    stretch,

    pub const default: @This() = .start;
    const Codec = json.Enum(@This(), &.{ "Start", "End", "FlexStart", "FlexEnd", "Center", "Baseline", "Stretch" });
    pub const json_schema = Codec.schema;
    pub const jsonStringify = Codec.stringify;
    pub const jsonParse = Codec.parse;
    pub const jsonParseFromValue = Codec.fromValue;
};

pub const AlignContent = enum {
    start,
    end,
    flex_start,
    flex_end,
    center,
    stretch,
    space_between,
    space_evenly,
    space_around,

    pub const default: @This() = .start;
    const Codec = json.Enum(@This(), &.{ "Start", "End", "FlexStart", "FlexEnd", "Center", "Stretch", "SpaceBetween", "SpaceEvenly", "SpaceAround" });
    pub const json_schema = Codec.schema;
    pub const jsonStringify = Codec.stringify;
    pub const jsonParse = Codec.parse;
    pub const jsonParseFromValue = Codec.fromValue;
};

/// Double-ended traversal of the declaration order used by the platform.
pub const CursorStyleIter = struct {
    const all = std.meta.tags(CursorStyle);
    front: usize = 0,
    back: usize = all.len,

    pub fn len(self: CursorStyleIter) usize {
        return self.back - self.front;
    }
    pub fn next(self: *CursorStyleIter) ?CursorStyle {
        return self.nth(0);
    }
    pub fn nth(self: *CursorStyleIter, n: usize) ?CursorStyle {
        if (n >= self.len()) {
            self.front = self.back;
            return null;
        }
        self.front += n + 1;
        return all[self.front - 1];
    }
    pub fn nextBack(self: *CursorStyleIter) ?CursorStyle {
        if (self.front == self.back) return null;
        self.back -= 1;
        return all[self.back];
    }
};

pub const CursorStyle = enum {
    arrow,
    i_beam,
    crosshair,
    closed_hand,
    open_hand,
    pointing_hand,
    resize_left,
    resize_right,
    resize_left_right,
    resize_up,
    resize_down,
    resize_up_down,
    resize_up_left_down_right,
    resize_up_right_down_left,
    resize_column,
    resize_row,
    i_beam_cursor_for_vertical_layout,
    operation_not_allowed,
    drag_link,
    drag_copy,
    contextual_menu,

    pub fn iter() CursorStyleIter {
        return .{};
    }

    pub const default: @This() = .arrow;
    const Codec = json.Enum(@This(), &.{ "Arrow", "IBeam", "Crosshair", "ClosedHand", "OpenHand", "PointingHand", "ResizeLeft", "ResizeRight", "ResizeLeftRight", "ResizeUp", "ResizeDown", "ResizeUpDown", "ResizeUpLeftDownRight", "ResizeUpRightDownLeft", "ResizeColumn", "ResizeRow", "IBeamCursorForVerticalLayout", "OperationNotAllowed", "DragLink", "DragCopy", "ContextualMenu" });
    pub const json_schema = Codec.schema;
    pub const jsonStringify = Codec.stringify;
    pub const jsonParse = Codec.parse;
    pub const jsonParseFromValue = Codec.fromValue;
};

pub const BorderStyle = enum(u32) {
    solid,
    dashed,

    pub const default: @This() = .solid;
    const Codec = json.Enum(@This(), &.{ "Solid", "Dashed" });
    pub const json_schema = Codec.schema;
    pub const jsonStringify = Codec.stringify;
    pub const jsonParse = Codec.parse;
    pub const jsonParseFromValue = Codec.fromValue;
};

pub const JustifyItems = AlignItems;
pub const AlignSelf = AlignItems;
pub const JustifySelf = AlignItems;
pub const JustifyContent = AlignContent;

pub const TextOverflow = union(enum) {
    truncate: []const u8,
    truncate_start: []const u8,
    truncate_middle: []const u8,

    const Wire = union(enum) { Truncate: json.String, TruncateStart: json.String, TruncateMiddle: json.String };
    const Codec = json.Tagged(@This(), Wire);
    pub const json_schema = Codec.schema;
    pub const jsonStringify = Codec.stringify;
    pub const jsonParse = Codec.parse;
    pub const jsonParseFromValue = Codec.fromValue;
};

/// GPUI reserves the possibility of other fills. Currently they all
/// contain a Background, which can itself be a gradient or pattern.
pub const Fill = union(enum) {
    color: c.Background,

    pub const default = Fill{ .color = .{} };
    const Codec = json.Tagged(@This(), union(enum) { Color: c.Background });
    pub const json_schema = Codec.schema;
    pub const jsonStringify = Codec.stringify;
    pub const jsonParse = Codec.parse;
    pub const jsonParseFromValue = Codec.fromValue;

    pub fn from(value: anytype) Fill {
        if (@TypeOf(value) == Fill) return value;
        return .{ .color = c.Background.from(value) };
    }

    pub fn eql(self: Fill, other: Fill) bool {
        return self.color.eql(other.color);
    }

    pub fn asColor(self: Fill) ?c.Background {
        return self.color;
    }
};

pub const BoxShadow = struct {
    color: c.Hsla,
    offset: g.Point(Pixels),
    blur_radius: Pixels = .ZERO,
    spread_radius: Pixels = .ZERO,
    inset: bool = false,

    pub const json_schema = records.recordSchema(BoxShadow);
    pub const jsonParse = json.Record(BoxShadow, false).parse;
    pub const jsonParseFromValue = json.Record(BoxShadow, false).fromValue;

    pub fn init(offset_x: Pixels, offset_y: Pixels, color: c.Hsla) BoxShadow {
        return .{ .color = color, .offset = .init(offset_x, offset_y) };
    }

    pub fn blurRadius(self: BoxShadow, radius: Pixels) BoxShadow {
        var result = self;
        result.blur_radius = radius;
        return result;
    }

    pub fn spreadRadius(self: BoxShadow, radius: Pixels) BoxShadow {
        var result = self;
        result.spread_radius = radius;
        return result;
    }

    pub fn withInset(self: BoxShadow) BoxShadow {
        var result = self;
        result.inset = true;
        return result;
    }
};

pub fn ContentMask(comptime T: type) type {
    return struct {
        bounds: g.Bounds(T) = .{},

        pub fn scale(self: @This(), factor: f32) ContentMask(g.ScaledPixels) {
            return .{ .bounds = self.bounds.scale(factor) };
        }

        pub fn intersect(self: @This(), other: @This()) @This() {
            return .{ .bounds = self.bounds.intersect(other.bounds) };
        }
    };
}

pub const ObjectFit = enum {
    fill,
    contain,
    cover,
    scale_down,
    none,

    pub fn getBounds(self: ObjectFit, bounds: Rect, image: g.Size(g.DevicePixels)) Rect {
        return self.fit(bounds, .init(.from(@max(image.width.value, 0)), .from(@max(image.height.value, 0))));
    }

    /// Position an image of the given logical size. A degenerate aspect ratio
    /// yields an empty rectangle at the original origin for every fit mode.
    pub fn fit(self: ObjectFit, bounds: Rect, image: g.Size(Pixels)) Rect {
        const image_ratio = image.width.div(image.height);
        const bounds_ratio = bounds.size.width.div(bounds.size.height);
        if (!std.math.isFinite(image_ratio) or image_ratio <= 0 or
            !std.math.isFinite(bounds_ratio) or bounds_ratio <= 0)
            return .init(bounds.origin, .{});

        switch (self) {
            .fill => return bounds,
            .none => return .init(bounds.origin, image),
            else => {},
        }

        const fits = image.width.cmp(bounds.size.width) != .gt and image.height.cmp(bounds.size.height) != .gt;
        const fit_height = if (self == .cover) bounds_ratio <= image_ratio else bounds_ratio > image_ratio;
        const extent = if (self == .scale_down and fits)
            image
        else if (fit_height)
            g.size(image.width.mul(bounds.size.height.div(image.height)), bounds.size.height)
        else
            g.size(bounds.size.width, image.height.mul(bounds.size.width.div(image.width)));
        return .init(bounds.origin.add(bounds.size.sub(extent).center()), extent);
    }
};
