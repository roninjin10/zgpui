//! GPUI layout and text styles. Style values borrow names, feature and
//! fallback lists, text overflow markers and shadow slices for the frame.
//! Keep their storage alive for every consumer, including derived runs.
//! Use .refined(patch) to layer a patch over an existing style or
//! Style.fromCascade(&.{...}) to layer patches over the UI defaults.
//! Zig rewrite under Apache-2.0 of crates/gpui/src/style.rs at 8033604e6b36.
const std = @import("std");
const g = @import("geometry.zig");
const c = @import("color.zig");
const f = @import("font.zig");
const types = @import("style/types.zig");
const highlights = @import("style/highlights.zig");
const json = @import("style/json.zig");
const records = @import("geometry/json.zig");
const Updates = @import("style/refine.zig").Updates;

pub const GridTemplateMinSize = types.GridTemplateMinSize;
pub const Visibility = types.Visibility;
pub const Display = types.Display;
pub const WhiteSpace = types.WhiteSpace;
pub const FlexWrap = types.FlexWrap;
pub const FlexDirection = types.FlexDirection;
pub const Overflow = types.Overflow;
pub const Position = types.Position;
pub const AlignItems = types.AlignItems;
pub const AlignContent = types.AlignContent;
pub const CursorStyle = types.CursorStyle;
pub const CursorStyleIter = types.CursorStyleIter;

/// Legacy GPUI group descriptor. New elements can use groupHover and
/// groupActive directly. Owns its group name and borrows style resources
/// with the same lifetime as StyleRefinement.
pub const GroupStyle = struct {
    group: @import("shared_string.zig").SharedString,
    style: StyleRefinement,

    pub fn clone(self: *const GroupStyle) GroupStyle {
        return .{ .group = self.group.clone(), .style = self.style };
    }
    pub fn deinit(self: *GroupStyle) void {
        self.group.deinit();
        self.* = undefined;
    }
};
pub const BorderStyle = types.BorderStyle;
pub const AlignSelf = types.AlignSelf;
pub const JustifyItems = types.JustifyItems;
pub const JustifySelf = types.JustifySelf;
pub const JustifyContent = types.JustifyContent;
pub const TextOverflow = types.TextOverflow;
pub const ContentMask = types.ContentMask;
pub const BoxShadow = types.BoxShadow;
pub const Fill = types.Fill;
pub const ObjectFit = types.ObjectFit;
pub const HighlightStyle = highlights.HighlightStyle;
pub const HighlightSpan = highlights.HighlightSpan;
pub const CombinedHighlights = highlights.CombinedHighlights;
pub const combineHighlights = highlights.combineHighlights;

pub const GridTemplate = struct {
    repeat: u16 = 0,
    min_size: GridTemplateMinSize = .zero,

    pub const Refinement = GridTemplateRefinement;
    const Ops = Updates(@This(), Refinement);
    pub const refine = Ops.refine;
    pub const refined = Ops.refined;
    pub const fromCascade = Ops.fromCascade;
    pub const eql = Ops.eql;
    pub const isSupersetOf = Ops.isSupersetOf;
    pub const subtract = Ops.subtract;
    pub const json_schema = records.recordSchema(GridTemplate);
    pub const jsonParse = json.Record(GridTemplate, false).parse;
    pub const jsonParseFromValue = json.Record(GridTemplate, false).fromValue;

    pub fn fromRefinement(patch: Refinement) GridTemplate {
        return refined(.{}, patch);
    }

    pub fn order(self: GridTemplate, other: GridTemplate) std.math.Order {
        if (self.repeat != other.repeat) return std.math.order(self.repeat, other.repeat);
        return std.math.order(@backingInt(self.min_size), @backingInt(other.min_size));
    }
};

pub const GridTemplateRefinement = struct {
    repeat: ?u16 = null,
    min_size: ?GridTemplateMinSize = null,

    pub const Refinement = GridTemplateRefinement;
    const Ops = Updates(@This(), Refinement);
    pub const refine = Ops.refine;
    pub const refined = Ops.refined;
    pub const fromCascade = Ops.fromCascade;
    pub const eql = Ops.eql;
    pub const isSupersetOf = Ops.isSupersetOf;
    pub const subtract = Ops.subtract;
    pub const isEmpty = Ops.isEmpty;
    pub const isSome = Ops.isSome;
    pub const jsonParse = json.Record(@This(), true).parse;
    pub const jsonParseFromValue = json.Record(@This(), true).fromValue;
    pub const json_schema = json.patchSchema(@This());
    pub const jsonStringify = Ops.jsonStringify;
};

pub const Style = struct {
    display: Display = .block,
    visibility: Visibility = .visible,
    overflow: g.Point(Overflow) = .{},
    scrollbar_width: g.AbsoluteLength = .ZERO,
    allow_concurrent_scroll: bool = false,
    restrict_scroll_to_axis: bool = false,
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
    background: ?Fill = null,
    border_color: ?c.Hsla = null,
    border_style: BorderStyle = .solid,
    corner_radii: g.Corners(g.AbsoluteLength) = .{},
    box_shadow: []const BoxShadow = &.{},
    text: TextStyleRefinement = .{},
    mouse_cursor: ?CursorStyle = null,
    opacity: ?f32 = null,
    grid_cols: ?GridTemplate = null,
    grid_rows: ?GridTemplate = null,
    grid_location: ?g.GridLocation = null,
    debug: bool = false,
    debug_below: bool = false,

    /// The same fields the Rust derive marks #[refineable]. In particular,
    /// text already stores a sparse refinement, even on a resolved Style.
    pub const refineable_fields = .{
        .overflow = g.Point(Overflow),
        .inset = g.Edges(g.Length),
        .size = g.Size(g.Length),
        .min_size = g.Size(g.Length),
        .max_size = g.Size(g.Length),
        .margin = g.Edges(g.Length),
        .padding = g.Edges(g.DefiniteLength),
        .border_widths = g.Edges(g.AbsoluteLength),
        .gap = g.Size(g.DefiniteLength),
        .corner_radii = g.Corners(g.AbsoluteLength),
        .text = TextStyle,
    };
    pub const Refinement = StyleRefinement;
    const Ops = Updates(@This(), Refinement);
    /// Apply a sparse layer without taking a by-value copy of its storage.
    pub const refineBorrowed = Ops.refineBorrowed;
    pub const refine = Ops.refine;
    pub const refined = Ops.refined;
    pub const fromCascade = Ops.fromCascade;
    pub const eql = Ops.eql;
    pub const isSupersetOf = Ops.isSupersetOf;
    pub const subtract = Ops.subtract;

    /// From<StyleRefinement> uses per-field defaults, unlike a cascade.
    /// In particular the Display default is flex and lengths default to 0px.
    pub fn fromRefinement(patch: Refinement) Style {
        return refined(.{
            .display = .flex,
            .inset = .{},
            .size = .{},
            .min_size = .{},
            .max_size = .{},
            .flex_basis = .ZERO,
            .flex_shrink = 0,
        }, patch);
    }

    /// Paint shadows and background, run the children, then paint the
    /// border. A failed continuation still unwinds the window's style
    /// scope. Its original error takes precedence over a cleanup failure.
    pub fn paint(self: *const Style, bounds: g.Bounds(g.Pixels), window: anytype, cx: anytype, continuation: anytype) anyerror!void {
        const unwrap = @import("element/common.zig").unwrap;
        const invoke = @import("entity.zig").invoke;
        try unwrap(window.paintStyle(bounds, self, cx));
        {
            errdefer unwrap(window.finishStyle(bounds, self, cx)) catch {};
            try unwrap(invoke(continuation, .{ window, cx }));
        }
        try unwrap(window.finishStyle(bounds, self, cx));
    }

    /// The upstream name is historical. Any non-transparent fill counts.
    pub fn hasOpaqueBackground(self: *const Style) bool {
        const background = self.background orelse return false;
        return !background.color.isTransparent();
    }

    pub fn textStyle(self: *const Style) ?*const TextStyleRefinement {
        return if (self.text.isSome()) &self.text else null;
    }

    /// Match GPUI's single-axis clipping. Only one pair of border widths
    /// affects the mask when exactly one overflow axis is visible.
    pub fn overflowMask(self: *const Style, bounds: g.Bounds(g.Pixels), rem_size: g.Pixels) ?ContentMask(g.Pixels) {
        return clipBox(self.overflow, self.border_color, &self.border_widths, bounds, rem_size);
    }
};

fn clipBox(overflow: g.Point(Overflow), border_color: ?c.Hsla, border_widths: anytype, bounds: g.Bounds(g.Pixels), rem_size: g.Pixels) ?ContentMask(g.Pixels) {
    const x_visible = overflow.x == .visible;
    const y_visible = overflow.y == .visible;
    if (x_visible and y_visible) return null;
    var first = bounds.origin;
    var last = bounds.bottomRight();
    if (border_color) |color| {
        if (!color.isTransparent()) {
            const edges = if (@TypeOf(border_widths.*) == g.Edges(g.AbsoluteLength))
                border_widths.*
            else
                (g.Edges(g.AbsoluteLength){}).refined(border_widths.*);
            const widths = edges.toPixels(rem_size);
            if (!y_visible) {
                first.x = first.x.add(widths.left);
                last.x = last.x.sub(widths.right);
            }
            if (!x_visible) {
                first.y = first.y.add(widths.top);
                last.y = last.y.sub(widths.bottom);
            }
        }
    }
    return .{ .bounds = .fromCorners(first, last) };
}

pub const StyleRefinement = struct {
    display: ?Display = null,
    visibility: ?Visibility = null,
    overflow: g.PointRefinement(Overflow) = .{},
    scrollbar_width: ?g.AbsoluteLength = null,
    allow_concurrent_scroll: ?bool = null,
    restrict_scroll_to_axis: ?bool = null,
    position: ?Position = null,
    inset: g.EdgesRefinement(g.Length) = .{},
    size: g.SizeRefinement(g.Length) = .{},
    min_size: g.SizeRefinement(g.Length) = .{},
    max_size: g.SizeRefinement(g.Length) = .{},
    aspect_ratio: ?f32 = null,
    margin: g.EdgesRefinement(g.Length) = .{},
    padding: g.EdgesRefinement(g.DefiniteLength) = .{},
    border_widths: g.EdgesRefinement(g.AbsoluteLength) = .{},
    align_items: ?AlignItems = null,
    align_self: ?AlignSelf = null,
    align_content: ?AlignContent = null,
    justify_content: ?JustifyContent = null,
    gap: g.SizeRefinement(g.DefiniteLength) = .{},
    flex_direction: ?FlexDirection = null,
    flex_wrap: ?FlexWrap = null,
    flex_basis: ?g.Length = null,
    flex_grow: ?f32 = null,
    flex_shrink: ?f32 = null,
    background: ?Fill = null,
    border_color: ?c.Hsla = null,
    border_style: ?BorderStyle = null,
    corner_radii: g.CornersRefinement(g.AbsoluteLength) = .{},
    box_shadow: ?[]const BoxShadow = null,
    text: TextStyleRefinement = .{},
    mouse_cursor: ?CursorStyle = null,
    opacity: ?f32 = null,
    grid_cols: ?GridTemplate = null,
    grid_rows: ?GridTemplate = null,
    grid_location: ?g.GridLocation = null,
    debug: ?bool = null,
    debug_below: ?bool = null,

    pub const refineable_fields = Style.refineable_fields;
    pub const Refinement = StyleRefinement;
    const Ops = Updates(@This(), Refinement);
    pub const refine = Ops.refine;
    pub const refined = Ops.refined;
    pub const fromCascade = Ops.fromCascade;
    pub const eql = Ops.eql;
    pub const isSupersetOf = Ops.isSupersetOf;
    pub const subtract = Ops.subtract;
    pub const isEmpty = Ops.isEmpty;
    pub const isSome = Ops.isSome;
    pub const jsonParse = json.Record(@This(), true).parse;
    pub const jsonParseFromValue = json.Record(@This(), true).fromValue;
    pub const json_schema = json.patchSchema(@This());
    pub const jsonStringify = Ops.jsonStringify;

    pub fn gridLocationMut(self: *StyleRefinement) *g.GridLocation {
        if (self.grid_location == null) self.grid_location = .{};
        return &self.grid_location.?;
    }

    pub fn style(self: *StyleRefinement) *StyleRefinement {
        return self;
    }

    /// Compute the clip for an unmodified base layer. Only a nontransparent
    /// border on a clipped box needs its individual widths resolved.
    pub fn overflowMask(self: *const StyleRefinement, bounds: g.Bounds(g.Pixels), rem_size: g.Pixels) ?ContentMask(g.Pixels) {
        return clipBox(.{ .x = self.overflow.x orelse .visible, .y = self.overflow.y orelse .visible }, self.border_color, &self.border_widths, bounds, rem_size);
    }

    /// Resolve over UI defaults. Use Style.fromRefinement for the separate
    /// field-default conversion defined by the upstream derive macro.
    pub fn resolve(self: StyleRefinement) Style {
        var result: Style = undefined;
        self.resolveInto(&result);
        return result;
    }

    /// Initialize a distinct destination in the caller's frame. The stage
    /// which applies interactive overrides can then refine it in place.
    pub fn resolveInto(self: *const StyleRefinement, noalias result: *Style) void {
        self.resolveFields(result);
    }

    /// Project a subset of Style by field name. The destination must have
    /// the exact resolved types and must not overlap this refinement.
    pub inline fn resolveFields(self: *const StyleRefinement, result: anytype) void {
        // A first layer has no prior optional values to preserve. Copy
        // matching fields (including the sparse text patch) directly and
        // apply UI defaults only to the remaining fields.
        const defaults = Style{};
        inline for (@typeInfo(@TypeOf(result.*)).@"struct".field_names) |field| {
            const value = @field(self.*, field);
            const default = @field(defaults, field);
            if (@TypeOf(value) == @TypeOf(default)) {
                @field(result.*, field) = value;
            } else if (@typeInfo(@TypeOf(value)) == .optional) {
                @field(result.*, field) = value orelse default;
            } else {
                @field(result.*, field) = default.refined(value);
            }
        }
    }
};

test "initial style resolution matches refining UI defaults for sparse and dense patches" {
    var rng = std.Random.DefaultPrng.init(0xad145);
    const random = rng.random();
    // Consecutive resolutions into the same storage must clear values
    // that were present only on a prior layer.
    var reused: Style = .{ .visibility = .hidden, .text = .{ .line_clamp = 1 } };
    for (0..256) |_| {
        var patch: StyleRefinement = .{};
        if (random.boolean()) patch.display = .flex;
        if (random.boolean()) patch.grid_location = .{};
        if (random.boolean()) patch.opacity = random.float(f32);
        if (random.boolean()) patch.size.width = .from(g.px(14));
        if (random.boolean()) patch.min_size.height = .from(g.px(3));
        if (random.boolean()) patch.max_size.width = .from(g.rems(10));
        if (random.boolean()) patch.margin.left = .auto;
        if (random.boolean()) patch.gap.height = .from(g.px(4));
        if (random.boolean()) patch.border_widths.bottom = .from(g.rems(0.25));
        if (random.boolean()) patch.corner_radii.top_right = .from(g.px(9));
        if (random.boolean()) patch.background = .from(c.blue());
        if (random.boolean()) patch.inset.top = .from(g.px(0));
        if (random.boolean()) patch.padding.right = .from(g.rems(0.5));
        if (random.boolean()) patch.overflow.x = .hidden;
        if (random.boolean()) patch.flex_shrink = 0;
        if (random.boolean()) patch.border_color = c.red();
        if (random.boolean()) patch.text.font_family = "Editor";
        if (random.boolean()) patch.text.color = c.white();
        if (random.boolean()) patch.text.font_weight = .BOLD;
        if (random.boolean()) patch.text.text_overflow = .{ .truncate = "…" };
        const expected = (Style{}).refined(patch);
        try std.testing.expect(expected.eql(patch.resolve()));
        patch.resolveInto(&reused);
        try std.testing.expect(expected.eql(reused));
    }
}

pub const TextStyle = struct {
    color: c.Hsla = c.black(),
    font_family: []const u8 = f.SYSTEM_UI_FONT,
    font_features: f.FontFeatures = .{},
    font_fallbacks: ?f.FontFallbacks = null,
    font_size: g.AbsoluteLength = .from(g.rems(1)),
    line_height: g.DefiniteLength = g.phi(),
    font_weight: f.FontWeight = .NORMAL,
    font_style: f.FontStyle = .normal,
    background_color: ?c.Hsla = null,
    underline: ?f.UnderlineStyle = null,
    strikethrough: ?f.StrikethroughStyle = null,
    white_space: WhiteSpace = .normal,
    text_overflow: ?TextOverflow = null,
    text_align: f.TextAlign = .left,
    line_clamp: ?usize = null,

    /// These descriptors offer allocator-backed copies, but a style
    /// borrows them from the frame just like its font family and markers.
    pub const refineable_borrowed_fields: []const []const u8 = &.{ "font_features", "font_fallbacks" };
    pub const Refinement = TextStyleRefinement;
    const Ops = Updates(@This(), Refinement);
    pub const refine = Ops.refine;
    pub const refineBorrowed = Ops.refineBorrowed;
    pub const refined = Ops.refined;
    pub const fromCascade = Ops.fromCascade;
    pub const eql = Ops.eql;
    pub const isSupersetOf = Ops.isSupersetOf;
    pub const subtract = Ops.subtract;

    pub fn fromRefinement(patch: Refinement) TextStyle {
        return refined(.{ .font_family = "", .font_size = .ZERO, .line_height = .ZERO, .color = .{} }, patch);
    }

    pub fn highlight(self: TextStyle, value: anytype) TextStyle {
        const layer = HighlightStyle.from(value);
        var result = self;
        if (layer.font_weight) |v| result.font_weight = v;
        if (layer.font_style) |v| result.font_style = v;
        if (layer.color) |color| result.color = result.color.blend(color);
        if (layer.fade_out) |factor| result.color.fadeOut(factor);
        if (layer.background_color) |v| result.background_color = v;
        if (layer.underline) |v| result.underline = v;
        if (layer.strikethrough) |v| result.strikethrough = v;
        return result;
    }

    pub fn font(self: TextStyle) f.Font {
        return .{
            .family = self.font_family,
            .features = self.font_features,
            .fallbacks = self.font_fallbacks,
            .weight = self.font_weight,
            .style = self.font_style,
        };
    }

    pub fn lineHeightInPixels(self: TextStyle, rem_size: g.Pixels) g.Pixels {
        return self.line_height.toPixels(self.font_size, rem_size).round();
    }

    /// The run length counts UTF-8 bytes.
    pub fn toRun(self: TextStyle, len: usize) f.TextRun {
        return .{
            .len = len,
            .font = self.font(),
            .color = self.color,
            .background_color = self.background_color,
            .underline = self.underline,
            .strikethrough = self.strikethrough,
        };
    }
};

pub const TextStyleRefinement = struct {
    color: ?c.Hsla = null,
    font_family: ?[]const u8 = null,
    font_features: ?f.FontFeatures = null,
    font_fallbacks: ?f.FontFallbacks = null,
    font_size: ?g.AbsoluteLength = null,
    line_height: ?g.DefiniteLength = null,
    font_weight: ?f.FontWeight = null,
    font_style: ?f.FontStyle = null,
    background_color: ?c.Hsla = null,
    underline: ?f.UnderlineStyle = null,
    strikethrough: ?f.StrikethroughStyle = null,
    white_space: ?WhiteSpace = null,
    text_overflow: ?TextOverflow = null,
    text_align: ?f.TextAlign = null,
    line_clamp: ?usize = null,

    pub const refineable_borrowed_fields = TextStyle.refineable_borrowed_fields;
    pub const Refinement = TextStyleRefinement;
    const Ops = Updates(@This(), Refinement);
    pub const refine = Ops.refine;
    pub const refineBorrowed = Ops.refineBorrowed;
    pub const refined = Ops.refined;
    pub const fromCascade = Ops.fromCascade;
    pub const eql = Ops.eql;
    pub const isSupersetOf = Ops.isSupersetOf;
    pub const subtract = Ops.subtract;
    pub const isEmpty = Ops.isEmpty;
    // Most elements have no text overrides. Test presence bits only,
    // without comparing inactive payloads, padding or borrowed strings.
    pub inline fn isSome(self: TextStyleRefinement) bool {
        var present: u1 = 0;
        inline for (@typeInfo(TextStyleRefinement).@"struct".field_names) |field| {
            present |= @intFromBool(@field(self, field) != null);
        }
        return present != 0;
    }
    pub const jsonParse = json.Record(@This(), true).parse;
    pub const jsonParseFromValue = json.Record(@This(), true).fromValue;
    pub const json_schema = json.patchSchema(@This());
    pub const jsonStringify = Ops.jsonStringify;

    pub fn resolve(self: TextStyleRefinement) TextStyle {
        return (TextStyle{}).refined(self);
    }
};

test {
    _ = @import("style/tests.zig");
}

test "Style.paint surrounds the continuation and finishes exactly once" {
    const Hooks = struct {
        const Bounds = g.Bounds(g.Pixels);
        fail_start: bool = false,
        fail_end: bool = false,
        pub fn paintStyle(self: *@This(), _: Bounds, _: *const Style, order: *u16) !void {
            order.* = order.* * 10 + 1;
            if (self.fail_start) return error.Start;
        }
        pub fn finishStyle(self: *@This(), _: Bounds, _: *const Style, order: *u16) !void {
            order.* = order.* * 10 + 3;
            if (self.fail_end) return error.End;
        }
        fn children(_: *@This(), order: *u16) void {
            order.* = order.* * 10 + 2;
        }
        pub fn call(_: @This(), window: *@This(), order: *u16) !void {
            children(window, order);
            return error.Child;
        }
    };
    const style = Style{};
    var window = Hooks{};
    var order: u16 = 0;
    try style.paint(.{}, &window, &order, Hooks.children);
    try std.testing.expectEqual(123, order);
    order = 0;
    window.fail_end = true;
    try std.testing.expectError(error.End, style.paint(.{}, &window, &order, Hooks.children));
    try std.testing.expectEqual(123, order);
    order = 0;
    try std.testing.expectError(error.Child, style.paint(.{}, &window, &order, Hooks{}));
    try std.testing.expectEqual(123, order);
    order = 0;
    window.fail_start = true;
    try std.testing.expectError(error.Start, style.paint(.{}, &window, &order, Hooks.children));
    try std.testing.expectEqual(1, order);
}
