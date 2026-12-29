// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! What the properties are: their names, whether they inherit, what they
//! start as, and which of them a shorthand sets.
//!
//! Data, and nothing else. Nothing here parses a value or decides a cascade;
//! it is the table those need and could not be written without. Until now
//! this library had no opinion about what any property *is* -- a value came
//! back as the document wrote it and the consumer knew what to do with it --
//! and for a renderer that already knows what `fill` means, that is the right
//! division. A layout engine cannot work that way: it has to know that
//! `color` inherits and `border-width` does not, and that `margin: 0 auto`
//! sets four things.
//!
//! The division survives anyway, because this is a *layer* rather than a
//! change to the one below it. The tokenizer, the parser, the selectors and
//! the cascade do not import this file. The one thing that does is the SVG
//! adapter, which needs the presentation-attribute list below -- so a
//! consumer that only wants "which declaration won" pays for the table only
//! if it is reading SVG.
//!
//! ## It is hand-written on purpose
//!
//! Generating it would mean a build step that runs a program, which is a
//! thing `zig fmt --check`, the documentation generator and a sandboxed build
//! all have opinions about. It is a comptime array instead, with a check that
//! every `Id` has exactly one entry -- so a property added to the enum and
//! forgotten here fails the build naming itself, which is the only part a
//! generator was buying.

const std = @import("std");
const testing = std.testing;

/// Expanding a shorthand into the longhands it sets.
pub const shorthand = @import("properties/shorthand.zig");
pub const expand = shorthand.expand;
pub const expandAlloc = shorthand.expandAlloc;
pub const Expansion = shorthand.Expansion;
pub const Set = shorthand.Set;

/// Every property this library knows the name of.
///
/// Not every property CSS has: what is here is what SVG 1.1 §6.4 lists as a
/// presentation attribute, with what SVG 2 §6.6 and CSS Transforms 1 §7.1 add
/// to that list, plus what a box model and a flex container need.
/// Adding one is an entry in `entries` and a tag here, and the build says so
/// if only one of the two is done.
pub const Id = enum {
    // -- the presentation attributes: SVG 1.1 §6.4, and SVG 2's additions ----
    alignment_baseline,
    baseline_shift,
    clip,
    clip_path,
    clip_rule,
    color,
    color_interpolation,
    color_interpolation_filters,
    color_rendering,
    cursor,
    direction,
    display,
    dominant_baseline,
    fill,
    fill_opacity,
    fill_rule,
    filter,
    flood_color,
    flood_opacity,
    font_family,
    font_size,
    font_size_adjust,
    font_stretch,
    font_style,
    font_variant,
    font_weight,
    image_rendering,
    isolation,
    letter_spacing,
    lighting_color,
    marker_end,
    marker_mid,
    marker_start,
    mask,
    mask_type,
    mix_blend_mode,
    opacity,
    overflow,
    paint_order,
    pointer_events,
    shape_rendering,
    stop_color,
    stop_opacity,
    stroke,
    stroke_dasharray,
    stroke_dashoffset,
    stroke_linecap,
    stroke_linejoin,
    stroke_miterlimit,
    stroke_opacity,
    stroke_width,
    text_anchor,
    text_decoration,
    text_rendering,
    transform_origin,
    unicode_bidi,
    vector_effect,
    visibility,
    white_space,
    word_spacing,
    writing_mode,

    // -- the box ------------------------------------------------------------
    box_sizing,
    width,
    height,
    min_width,
    min_height,
    max_width,
    max_height,
    margin_top,
    margin_right,
    margin_bottom,
    margin_left,
    padding_top,
    padding_right,
    padding_bottom,
    padding_left,
    border_top_width,
    border_right_width,
    border_bottom_width,
    border_left_width,
    border_top_style,
    border_right_style,
    border_bottom_style,
    border_left_style,
    border_top_color,
    border_right_color,
    border_bottom_color,
    border_left_color,
    border_top_left_radius,
    border_top_right_radius,
    border_bottom_right_radius,
    border_bottom_left_radius,

    // -- the logical box: CSS Logical Properties 1 ---------------------------
    margin_block_start,
    margin_block_end,
    margin_inline_start,
    margin_inline_end,
    padding_block_start,
    padding_block_end,
    padding_inline_start,
    padding_inline_end,
    inset_block_start,
    inset_block_end,
    inset_inline_start,
    inset_inline_end,
    border_block_start_width,
    border_block_end_width,
    border_inline_start_width,
    border_inline_end_width,
    border_block_start_style,
    border_block_end_style,
    border_inline_start_style,
    border_inline_end_style,
    border_block_start_color,
    border_block_end_color,
    border_inline_start_color,
    border_inline_end_color,
    border_start_start_radius,
    border_start_end_radius,
    border_end_start_radius,
    border_end_end_radius,
    inline_size,
    block_size,
    min_inline_size,
    min_block_size,
    max_inline_size,
    max_block_size,

    // -- where it goes -------------------------------------------------------
    position,
    top,
    right,
    bottom,
    left,
    float,
    clear,
    z_index,
    overflow_x,
    overflow_y,

    // -- flex ----------------------------------------------------------------
    flex_direction,
    flex_wrap,
    flex_grow,
    flex_shrink,
    flex_basis,
    justify_content,
    align_items,
    align_self,
    align_content,
    row_gap,
    column_gap,
    order,
    // -- transforms: CSS Transforms 1 and 2 ---------------------------------
    transform,
    transform_box,
    transform_style,
    perspective,
    perspective_origin,
    backface_visibility,
    translate,
    rotate,
    scale,
    // -- motion: CSS Transitions 1 and CSS Animations 1 --------------------
    transition_property,
    transition_duration,
    transition_timing_function,
    transition_delay,
    transition_behavior,
    animation_name,
    animation_duration,
    animation_timing_function,
    animation_iteration_count,
    animation_direction,
    animation_fill_mode,
    animation_play_state,
    animation_delay,
    animation_composition,
    // -- grid: CSS Grid Layout 2, and CSS Box Alignment 3's `justify-*` -----
    grid_template_columns,
    grid_template_rows,
    grid_template_areas,
    grid_auto_columns,
    grid_auto_rows,
    grid_auto_flow,
    grid_row_start,
    grid_row_end,
    grid_column_start,
    grid_column_end,
    justify_items,
    justify_self,

    // -- text and colour -----------------------------------------------------
    background_color,
    background_image,
    background_repeat,
    background_position,
    background_size,
    background_attachment,
    background_clip,
    background_origin,
    line_height,
    text_align,
    text_indent,
    text_transform,
    vertical_align,
    list_style_type,
    list_style_position,
    list_style_image,
    content,
    quotes,
    caption_side,
    border_collapse,
    border_spacing,
    empty_cells,
    table_layout,
    outline_width,
    outline_style,
    outline_color,
    outline_offset,
    color_scheme,
    container_type,
    container_name,

    // -- the shorthands ------------------------------------------------------
    margin,
    padding,
    border_width,
    border_style,
    border_color,
    border_top,
    border_right,
    border_bottom,
    border_left,
    border,
    border_radius,
    background,
    font,
    flex,
    flex_flow,
    gap,
    list_style,
    outline,
    inset,
    container,
    transition,
    animation,
    grid_row,
    grid_column,
    grid_area,
    grid_template,
    grid,
    place_content,
    place_items,
    place_self,
    margin_block,
    margin_inline,
    padding_block,
    padding_inline,
    inset_block,
    inset_inline,
    border_block_start,
    border_block_end,
    border_inline_start,
    border_inline_end,
    border_block_width,
    border_block_style,
    border_block_color,
    border_inline_width,
    border_inline_style,
    border_inline_color,
    border_block,
    border_inline,
};

pub const Def = struct {
    /// The name as CSS spells it, hyphens and all.
    name: []const u8,
    /// Whether an element with nothing to say about it takes its parent's.
    ///
    /// The single most load-bearing bit in the table: it is what makes
    /// `color` reach a `<span>` nobody styled and `border-width` not.
    inherited: bool = false,
    /// What it is when nothing sets it, as CSS writes the value.
    ///
    /// Kept as text because this file is data and the value types are not
    /// written yet. When they are, this is what they will be parsed from --
    /// once, at comptime, rather than per element.
    initial: []const u8 = "",
    /// Whether a document may write it as an attribute rather than in a
    /// declaration.
    ///
    /// SVG 1.1 §6.4's list, which is the *whole* point of the flag: a
    /// `<rect>`'s `width` is a geometry attribute and not a presentation
    /// one, so `width="16"` and `style="width:16"` are not two spellings of
    /// one thing. Without a list to check, the cascade reads any attribute
    /// whose name happens to match a property.
    svg_presentation: bool = false,
    /// For a shorthand, the longhands it sets, in the order CSS writes them.
    /// Empty for a longhand, which is what `isShorthand` reads.
    longhands: []const Id = &.{},

    pub fn isShorthand(self: Def) bool {
        return self.longhands.len > 0;
    }
};

const Entry = struct { id: Id, def: Def };

/// One line per property. The order is not significant; the check below is.
const entries = [_]Entry{
    // SVG 1.1 §6.4. Every one of these is a presentation attribute, which is
    // what the flag on them says and what the cascade's bottom band reads.
    .{ .id = .alignment_baseline, .def = .{ .name = "alignment-baseline", .initial = "auto", .svg_presentation = true } },
    .{ .id = .baseline_shift, .def = .{ .name = "baseline-shift", .initial = "baseline", .svg_presentation = true } },
    .{ .id = .clip, .def = .{ .name = "clip", .initial = "auto", .svg_presentation = true } },
    .{ .id = .clip_path, .def = .{ .name = "clip-path", .initial = "none", .svg_presentation = true } },
    .{ .id = .clip_rule, .def = .{ .name = "clip-rule", .inherited = true, .initial = "nonzero", .svg_presentation = true } },
    .{ .id = .color, .def = .{ .name = "color", .inherited = true, .initial = "black", .svg_presentation = true } },
    .{ .id = .color_interpolation, .def = .{ .name = "color-interpolation", .inherited = true, .initial = "sRGB", .svg_presentation = true } },
    .{ .id = .color_interpolation_filters, .def = .{ .name = "color-interpolation-filters", .inherited = true, .initial = "linearRGB", .svg_presentation = true } },
    .{ .id = .color_rendering, .def = .{ .name = "color-rendering", .inherited = true, .initial = "auto", .svg_presentation = true } },
    .{ .id = .cursor, .def = .{ .name = "cursor", .inherited = true, .initial = "auto", .svg_presentation = true } },
    .{ .id = .direction, .def = .{ .name = "direction", .inherited = true, .initial = "ltr", .svg_presentation = true } },
    .{ .id = .display, .def = .{ .name = "display", .initial = "inline", .svg_presentation = true } },
    .{ .id = .dominant_baseline, .def = .{ .name = "dominant-baseline", .initial = "auto", .svg_presentation = true } },
    .{ .id = .fill, .def = .{ .name = "fill", .inherited = true, .initial = "black", .svg_presentation = true } },
    .{ .id = .fill_opacity, .def = .{ .name = "fill-opacity", .inherited = true, .initial = "1", .svg_presentation = true } },
    .{ .id = .fill_rule, .def = .{ .name = "fill-rule", .inherited = true, .initial = "nonzero", .svg_presentation = true } },
    .{ .id = .filter, .def = .{ .name = "filter", .initial = "none", .svg_presentation = true } },
    .{ .id = .flood_color, .def = .{ .name = "flood-color", .initial = "black", .svg_presentation = true } },
    .{ .id = .flood_opacity, .def = .{ .name = "flood-opacity", .initial = "1", .svg_presentation = true } },
    .{ .id = .font_family, .def = .{ .name = "font-family", .inherited = true, .initial = "serif", .svg_presentation = true } },
    .{ .id = .font_size, .def = .{ .name = "font-size", .inherited = true, .initial = "medium", .svg_presentation = true } },
    .{ .id = .font_size_adjust, .def = .{ .name = "font-size-adjust", .inherited = true, .initial = "none", .svg_presentation = true } },
    .{ .id = .font_stretch, .def = .{ .name = "font-stretch", .inherited = true, .initial = "normal", .svg_presentation = true } },
    .{ .id = .font_style, .def = .{ .name = "font-style", .inherited = true, .initial = "normal", .svg_presentation = true } },
    .{ .id = .font_variant, .def = .{ .name = "font-variant", .inherited = true, .initial = "normal", .svg_presentation = true } },
    .{ .id = .font_weight, .def = .{ .name = "font-weight", .inherited = true, .initial = "normal", .svg_presentation = true } },
    .{ .id = .image_rendering, .def = .{ .name = "image-rendering", .inherited = true, .initial = "auto", .svg_presentation = true } },
    // Not a presentation attribute in any specification: Compositing and
    // Blending 1 defines the property, SVG 2 §6.7 requires it, and §6.6 says
    // new properties do not gain attributes. resvg reads it as one anyway --
    // "technically not presentation", it says -- and so does this, so that
    // `<g isolation="isolate">` means what a document checked against resvg
    // expected it to.
    .{ .id = .isolation, .def = .{ .name = "isolation", .initial = "auto", .svg_presentation = true } },
    .{ .id = .letter_spacing, .def = .{ .name = "letter-spacing", .inherited = true, .initial = "normal", .svg_presentation = true } },
    .{ .id = .lighting_color, .def = .{ .name = "lighting-color", .initial = "white", .svg_presentation = true } },
    .{ .id = .marker_end, .def = .{ .name = "marker-end", .inherited = true, .initial = "none", .svg_presentation = true } },
    .{ .id = .marker_mid, .def = .{ .name = "marker-mid", .inherited = true, .initial = "none", .svg_presentation = true } },
    .{ .id = .marker_start, .def = .{ .name = "marker-start", .inherited = true, .initial = "none", .svg_presentation = true } },
    .{ .id = .mask, .def = .{ .name = "mask", .initial = "none", .svg_presentation = true } },
    // Not SVG 1.1 -- CSS Masking Level 1, and a presentation attribute in
    // SVG 2. It is here because a renderer reads it through the cascade, and
    // leaving it out would make `<mask style="mask-type:alpha">` stop
    // working for no reason a document could see.
    .{ .id = .mask_type, .def = .{ .name = "mask-type", .initial = "luminance", .svg_presentation = true } },
    // Like `isolation` above: no specification makes it an attribute, and
    // resvg reads it as one.
    .{ .id = .mix_blend_mode, .def = .{ .name = "mix-blend-mode", .initial = "normal", .svg_presentation = true } },
    .{ .id = .opacity, .def = .{ .name = "opacity", .initial = "1", .svg_presentation = true } },
    .{ .id = .overflow, .def = .{ .name = "overflow", .initial = "visible", .svg_presentation = true, .longhands = &.{ .overflow_x, .overflow_y } } },
    // SVG 2 §6.6 adds these two to the list, and SVG 2 §13.1 defines
    // `paint-order`. Without them `<rect paint-order="stroke">` resolves to
    // nothing while `style="paint-order:stroke"` works.
    .{ .id = .paint_order, .def = .{ .name = "paint-order", .inherited = true, .initial = "normal", .svg_presentation = true } },
    .{ .id = .pointer_events, .def = .{ .name = "pointer-events", .inherited = true, .initial = "visiblePainted", .svg_presentation = true } },
    .{ .id = .shape_rendering, .def = .{ .name = "shape-rendering", .inherited = true, .initial = "auto", .svg_presentation = true } },
    .{ .id = .stop_color, .def = .{ .name = "stop-color", .initial = "black", .svg_presentation = true } },
    .{ .id = .stop_opacity, .def = .{ .name = "stop-opacity", .initial = "1", .svg_presentation = true } },
    .{ .id = .stroke, .def = .{ .name = "stroke", .inherited = true, .initial = "none", .svg_presentation = true } },
    .{ .id = .stroke_dasharray, .def = .{ .name = "stroke-dasharray", .inherited = true, .initial = "none", .svg_presentation = true } },
    .{ .id = .stroke_dashoffset, .def = .{ .name = "stroke-dashoffset", .inherited = true, .initial = "0", .svg_presentation = true } },
    .{ .id = .stroke_linecap, .def = .{ .name = "stroke-linecap", .inherited = true, .initial = "butt", .svg_presentation = true } },
    .{ .id = .stroke_linejoin, .def = .{ .name = "stroke-linejoin", .inherited = true, .initial = "miter", .svg_presentation = true } },
    .{ .id = .stroke_miterlimit, .def = .{ .name = "stroke-miterlimit", .inherited = true, .initial = "4", .svg_presentation = true } },
    .{ .id = .stroke_opacity, .def = .{ .name = "stroke-opacity", .inherited = true, .initial = "1", .svg_presentation = true } },
    .{ .id = .stroke_width, .def = .{ .name = "stroke-width", .inherited = true, .initial = "1", .svg_presentation = true } },
    .{ .id = .text_anchor, .def = .{ .name = "text-anchor", .inherited = true, .initial = "start", .svg_presentation = true } },
    .{ .id = .text_decoration, .def = .{ .name = "text-decoration", .initial = "none", .svg_presentation = true } },
    .{ .id = .text_rendering, .def = .{ .name = "text-rendering", .inherited = true, .initial = "auto", .svg_presentation = true } },
    // CSS Transforms 1 §7.1 makes this one a presentation attribute; SVG 2's
    // own table does not name it. The initial value is CSS's, and SVG 2
    // §6.7's user-agent stylesheet overrides it to `0 0` for SVG elements
    // other than an outermost `<svg>` -- which is a rule in a stylesheet, and
    // so not this table's to encode.
    .{ .id = .transform_origin, .def = .{ .name = "transform-origin", .initial = "50% 50%", .svg_presentation = true } },
    .{ .id = .unicode_bidi, .def = .{ .name = "unicode-bidi", .initial = "normal", .svg_presentation = true } },
    .{ .id = .vector_effect, .def = .{ .name = "vector-effect", .initial = "none", .svg_presentation = true } },
    .{ .id = .visibility, .def = .{ .name = "visibility", .inherited = true, .initial = "visible", .svg_presentation = true } },
    .{ .id = .white_space, .def = .{ .name = "white-space", .inherited = true, .initial = "normal", .svg_presentation = true } },
    .{ .id = .word_spacing, .def = .{ .name = "word-spacing", .inherited = true, .initial = "normal", .svg_presentation = true } },
    .{ .id = .writing_mode, .def = .{ .name = "writing-mode", .inherited = true, .initial = "horizontal-tb", .svg_presentation = true } },

    // The box. None of these is a presentation attribute: a `<rect>`'s
    // `width` is geometry, which is exactly the distinction the flag exists
    // to make.
    .{ .id = .box_sizing, .def = .{ .name = "box-sizing", .initial = "content-box" } },
    .{ .id = .width, .def = .{ .name = "width", .initial = "auto" } },
    .{ .id = .height, .def = .{ .name = "height", .initial = "auto" } },
    .{ .id = .min_width, .def = .{ .name = "min-width", .initial = "auto" } },
    .{ .id = .min_height, .def = .{ .name = "min-height", .initial = "auto" } },
    .{ .id = .max_width, .def = .{ .name = "max-width", .initial = "none" } },
    .{ .id = .max_height, .def = .{ .name = "max-height", .initial = "none" } },
    .{ .id = .margin_top, .def = .{ .name = "margin-top", .initial = "0" } },
    .{ .id = .margin_right, .def = .{ .name = "margin-right", .initial = "0" } },
    .{ .id = .margin_bottom, .def = .{ .name = "margin-bottom", .initial = "0" } },
    .{ .id = .margin_left, .def = .{ .name = "margin-left", .initial = "0" } },
    .{ .id = .padding_top, .def = .{ .name = "padding-top", .initial = "0" } },
    .{ .id = .padding_right, .def = .{ .name = "padding-right", .initial = "0" } },
    .{ .id = .padding_bottom, .def = .{ .name = "padding-bottom", .initial = "0" } },
    .{ .id = .padding_left, .def = .{ .name = "padding-left", .initial = "0" } },
    .{ .id = .border_top_width, .def = .{ .name = "border-top-width", .initial = "medium" } },
    .{ .id = .border_right_width, .def = .{ .name = "border-right-width", .initial = "medium" } },
    .{ .id = .border_bottom_width, .def = .{ .name = "border-bottom-width", .initial = "medium" } },
    .{ .id = .border_left_width, .def = .{ .name = "border-left-width", .initial = "medium" } },
    .{ .id = .border_top_style, .def = .{ .name = "border-top-style", .initial = "none" } },
    .{ .id = .border_right_style, .def = .{ .name = "border-right-style", .initial = "none" } },
    .{ .id = .border_bottom_style, .def = .{ .name = "border-bottom-style", .initial = "none" } },
    .{ .id = .border_left_style, .def = .{ .name = "border-left-style", .initial = "none" } },
    .{ .id = .border_top_color, .def = .{ .name = "border-top-color", .initial = "currentcolor" } },
    .{ .id = .border_right_color, .def = .{ .name = "border-right-color", .initial = "currentcolor" } },
    .{ .id = .border_bottom_color, .def = .{ .name = "border-bottom-color", .initial = "currentcolor" } },
    .{ .id = .border_left_color, .def = .{ .name = "border-left-color", .initial = "currentcolor" } },
    .{ .id = .border_top_left_radius, .def = .{ .name = "border-top-left-radius", .initial = "0" } },
    .{ .id = .border_top_right_radius, .def = .{ .name = "border-top-right-radius", .initial = "0" } },
    .{ .id = .border_bottom_right_radius, .def = .{ .name = "border-bottom-right-radius", .initial = "0" } },
    .{ .id = .border_bottom_left_radius, .def = .{ .name = "border-bottom-left-radius", .initial = "0" } },

    // CSS Logical Properties 1: the box by flow rather than by side. Each
    // is the same property as one of the physical ones above -- which one
    // depends on the element's `writing-mode` and `direction` -- and
    // `computed` is where that is worked out. See `physicalOf`.
    .{ .id = .margin_block_start, .def = .{ .name = "margin-block-start", .initial = "0" } },
    .{ .id = .margin_block_end, .def = .{ .name = "margin-block-end", .initial = "0" } },
    .{ .id = .margin_inline_start, .def = .{ .name = "margin-inline-start", .initial = "0" } },
    .{ .id = .margin_inline_end, .def = .{ .name = "margin-inline-end", .initial = "0" } },
    .{ .id = .padding_block_start, .def = .{ .name = "padding-block-start", .initial = "0" } },
    .{ .id = .padding_block_end, .def = .{ .name = "padding-block-end", .initial = "0" } },
    .{ .id = .padding_inline_start, .def = .{ .name = "padding-inline-start", .initial = "0" } },
    .{ .id = .padding_inline_end, .def = .{ .name = "padding-inline-end", .initial = "0" } },
    .{ .id = .inset_block_start, .def = .{ .name = "inset-block-start", .initial = "auto" } },
    .{ .id = .inset_block_end, .def = .{ .name = "inset-block-end", .initial = "auto" } },
    .{ .id = .inset_inline_start, .def = .{ .name = "inset-inline-start", .initial = "auto" } },
    .{ .id = .inset_inline_end, .def = .{ .name = "inset-inline-end", .initial = "auto" } },
    .{ .id = .border_block_start_width, .def = .{ .name = "border-block-start-width", .initial = "medium" } },
    .{ .id = .border_block_end_width, .def = .{ .name = "border-block-end-width", .initial = "medium" } },
    .{ .id = .border_inline_start_width, .def = .{ .name = "border-inline-start-width", .initial = "medium" } },
    .{ .id = .border_inline_end_width, .def = .{ .name = "border-inline-end-width", .initial = "medium" } },
    .{ .id = .border_block_start_style, .def = .{ .name = "border-block-start-style", .initial = "none" } },
    .{ .id = .border_block_end_style, .def = .{ .name = "border-block-end-style", .initial = "none" } },
    .{ .id = .border_inline_start_style, .def = .{ .name = "border-inline-start-style", .initial = "none" } },
    .{ .id = .border_inline_end_style, .def = .{ .name = "border-inline-end-style", .initial = "none" } },
    .{ .id = .border_block_start_color, .def = .{ .name = "border-block-start-color", .initial = "currentcolor" } },
    .{ .id = .border_block_end_color, .def = .{ .name = "border-block-end-color", .initial = "currentcolor" } },
    .{ .id = .border_inline_start_color, .def = .{ .name = "border-inline-start-color", .initial = "currentcolor" } },
    .{ .id = .border_inline_end_color, .def = .{ .name = "border-inline-end-color", .initial = "currentcolor" } },
    .{ .id = .border_start_start_radius, .def = .{ .name = "border-start-start-radius", .initial = "0" } },
    .{ .id = .border_start_end_radius, .def = .{ .name = "border-start-end-radius", .initial = "0" } },
    .{ .id = .border_end_start_radius, .def = .{ .name = "border-end-start-radius", .initial = "0" } },
    .{ .id = .border_end_end_radius, .def = .{ .name = "border-end-end-radius", .initial = "0" } },
    .{ .id = .inline_size, .def = .{ .name = "inline-size", .initial = "auto" } },
    .{ .id = .block_size, .def = .{ .name = "block-size", .initial = "auto" } },
    .{ .id = .min_inline_size, .def = .{ .name = "min-inline-size", .initial = "auto" } },
    .{ .id = .min_block_size, .def = .{ .name = "min-block-size", .initial = "auto" } },
    .{ .id = .max_inline_size, .def = .{ .name = "max-inline-size", .initial = "none" } },
    .{ .id = .max_block_size, .def = .{ .name = "max-block-size", .initial = "none" } },

    .{ .id = .position, .def = .{ .name = "position", .initial = "static" } },
    .{ .id = .top, .def = .{ .name = "top", .initial = "auto" } },
    .{ .id = .right, .def = .{ .name = "right", .initial = "auto" } },
    .{ .id = .bottom, .def = .{ .name = "bottom", .initial = "auto" } },
    .{ .id = .left, .def = .{ .name = "left", .initial = "auto" } },
    .{ .id = .float, .def = .{ .name = "float", .initial = "none" } },
    .{ .id = .clear, .def = .{ .name = "clear", .initial = "none" } },
    .{ .id = .z_index, .def = .{ .name = "z-index", .initial = "auto" } },
    .{ .id = .overflow_x, .def = .{ .name = "overflow-x", .initial = "visible" } },
    .{ .id = .overflow_y, .def = .{ .name = "overflow-y", .initial = "visible" } },

    .{ .id = .flex_direction, .def = .{ .name = "flex-direction", .initial = "row" } },
    .{ .id = .flex_wrap, .def = .{ .name = "flex-wrap", .initial = "nowrap" } },
    .{ .id = .flex_grow, .def = .{ .name = "flex-grow", .initial = "0" } },
    .{ .id = .flex_shrink, .def = .{ .name = "flex-shrink", .initial = "1" } },
    .{ .id = .flex_basis, .def = .{ .name = "flex-basis", .initial = "auto" } },
    .{ .id = .justify_content, .def = .{ .name = "justify-content", .initial = "flex-start" } },
    .{ .id = .align_items, .def = .{ .name = "align-items", .initial = "stretch" } },
    .{ .id = .align_self, .def = .{ .name = "align-self", .initial = "auto" } },
    .{ .id = .align_content, .def = .{ .name = "align-content", .initial = "stretch" } },
    .{ .id = .row_gap, .def = .{ .name = "row-gap", .initial = "normal" } },
    .{ .id = .column_gap, .def = .{ .name = "column-gap", .initial = "normal" } },
    .{ .id = .order, .def = .{ .name = "order", .initial = "0" } },
    // CSS Transitions 1 and CSS Animations 1. Each is a comma-separated
    // list with an item per transition or animation, which the shorthands
    // below build when they set more than one.
    .{ .id = .transition_property, .def = .{ .name = "transition-property", .initial = "all" } },
    .{ .id = .transition_duration, .def = .{ .name = "transition-duration", .initial = "0s" } },
    .{ .id = .transition_timing_function, .def = .{ .name = "transition-timing-function", .initial = "ease" } },
    .{ .id = .transition_delay, .def = .{ .name = "transition-delay", .initial = "0s" } },
    .{ .id = .transition_behavior, .def = .{ .name = "transition-behavior", .initial = "normal" } },
    .{ .id = .animation_name, .def = .{ .name = "animation-name", .initial = "none" } },
    .{ .id = .animation_duration, .def = .{ .name = "animation-duration", .initial = "0s" } },
    .{ .id = .animation_timing_function, .def = .{ .name = "animation-timing-function", .initial = "ease" } },
    .{ .id = .animation_iteration_count, .def = .{ .name = "animation-iteration-count", .initial = "1" } },
    .{ .id = .animation_direction, .def = .{ .name = "animation-direction", .initial = "normal" } },
    .{ .id = .animation_fill_mode, .def = .{ .name = "animation-fill-mode", .initial = "none" } },
    .{ .id = .animation_play_state, .def = .{ .name = "animation-play-state", .initial = "running" } },
    .{ .id = .animation_delay, .def = .{ .name = "animation-delay", .initial = "0s" } },
    .{ .id = .animation_composition, .def = .{ .name = "animation-composition", .initial = "replace" } },
    // CSS Transforms. Not presentation attributes: SVG's own `transform`
    // attribute has a grammar of its own -- `rotate(45 10 10)` -- which is a
    // geometry attribute's to read. `transform-origin` is up with the SVG
    // ones, because CSS Transforms 1 makes that one an attribute.
    .{ .id = .transform, .def = .{ .name = "transform", .initial = "none" } },
    .{ .id = .transform_box, .def = .{ .name = "transform-box", .initial = "view-box" } },
    .{ .id = .transform_style, .def = .{ .name = "transform-style", .initial = "flat" } },
    .{ .id = .perspective, .def = .{ .name = "perspective", .initial = "none" } },
    .{ .id = .perspective_origin, .def = .{ .name = "perspective-origin", .initial = "50% 50%" } },
    .{ .id = .backface_visibility, .def = .{ .name = "backface-visibility", .initial = "visible" } },
    .{ .id = .translate, .def = .{ .name = "translate", .initial = "none" } },
    .{ .id = .rotate, .def = .{ .name = "rotate", .initial = "none" } },
    .{ .id = .scale, .def = .{ .name = "scale", .initial = "none" } },
    .{ .id = .grid_template_columns, .def = .{ .name = "grid-template-columns", .initial = "none" } },
    .{ .id = .grid_template_rows, .def = .{ .name = "grid-template-rows", .initial = "none" } },
    .{ .id = .grid_template_areas, .def = .{ .name = "grid-template-areas", .initial = "none" } },
    .{ .id = .grid_auto_columns, .def = .{ .name = "grid-auto-columns", .initial = "auto" } },
    .{ .id = .grid_auto_rows, .def = .{ .name = "grid-auto-rows", .initial = "auto" } },
    .{ .id = .grid_auto_flow, .def = .{ .name = "grid-auto-flow", .initial = "row" } },
    .{ .id = .grid_row_start, .def = .{ .name = "grid-row-start", .initial = "auto" } },
    .{ .id = .grid_row_end, .def = .{ .name = "grid-row-end", .initial = "auto" } },
    .{ .id = .grid_column_start, .def = .{ .name = "grid-column-start", .initial = "auto" } },
    .{ .id = .grid_column_end, .def = .{ .name = "grid-column-end", .initial = "auto" } },
    .{ .id = .justify_items, .def = .{ .name = "justify-items", .initial = "legacy" } },
    .{ .id = .justify_self, .def = .{ .name = "justify-self", .initial = "auto" } },

    .{ .id = .background_color, .def = .{ .name = "background-color", .initial = "transparent" } },
    .{ .id = .background_image, .def = .{ .name = "background-image", .initial = "none" } },
    .{ .id = .background_repeat, .def = .{ .name = "background-repeat", .initial = "repeat" } },
    .{ .id = .background_position, .def = .{ .name = "background-position", .initial = "0% 0%" } },
    .{ .id = .background_size, .def = .{ .name = "background-size", .initial = "auto" } },
    .{ .id = .background_attachment, .def = .{ .name = "background-attachment", .initial = "scroll" } },
    .{ .id = .background_clip, .def = .{ .name = "background-clip", .initial = "border-box" } },
    .{ .id = .background_origin, .def = .{ .name = "background-origin", .initial = "padding-box" } },
    .{ .id = .line_height, .def = .{ .name = "line-height", .inherited = true, .initial = "normal" } },
    .{ .id = .text_align, .def = .{ .name = "text-align", .inherited = true, .initial = "start" } },
    .{ .id = .text_indent, .def = .{ .name = "text-indent", .inherited = true, .initial = "0" } },
    .{ .id = .text_transform, .def = .{ .name = "text-transform", .inherited = true, .initial = "none" } },
    .{ .id = .vertical_align, .def = .{ .name = "vertical-align", .initial = "baseline" } },
    .{ .id = .list_style_type, .def = .{ .name = "list-style-type", .inherited = true, .initial = "disc" } },
    .{ .id = .list_style_position, .def = .{ .name = "list-style-position", .inherited = true, .initial = "outside" } },
    .{ .id = .list_style_image, .def = .{ .name = "list-style-image", .inherited = true, .initial = "none" } },
    .{ .id = .content, .def = .{ .name = "content", .initial = "normal" } },
    .{ .id = .quotes, .def = .{ .name = "quotes", .inherited = true, .initial = "auto" } },
    .{ .id = .caption_side, .def = .{ .name = "caption-side", .inherited = true, .initial = "top" } },
    .{ .id = .border_collapse, .def = .{ .name = "border-collapse", .inherited = true, .initial = "separate" } },
    .{ .id = .border_spacing, .def = .{ .name = "border-spacing", .inherited = true, .initial = "0" } },
    .{ .id = .empty_cells, .def = .{ .name = "empty-cells", .inherited = true, .initial = "show" } },
    .{ .id = .table_layout, .def = .{ .name = "table-layout", .initial = "auto" } },
    .{ .id = .outline_width, .def = .{ .name = "outline-width", .initial = "medium" } },
    .{ .id = .outline_style, .def = .{ .name = "outline-style", .initial = "none" } },
    .{ .id = .outline_color, .def = .{ .name = "outline-color", .initial = "invert" } },
    .{ .id = .outline_offset, .def = .{ .name = "outline-offset", .initial = "0" } },
    // CSS Color Adjust 1 §2.1. Not a presentation attribute: SVG 2 names no
    // new ones. It is what `light-dark()` asks, through `computed`.
    .{ .id = .color_scheme, .def = .{ .name = "color-scheme", .inherited = true, .initial = "normal" } },
    // CSS Conditional 5 §5.1 and §5.2: what makes an element a query
    // container, which this library reads but does not decide. Which
    // ancestor a container query asks about is the consumer's to find, from
    // these.
    .{ .id = .container_type, .def = .{ .name = "container-type", .initial = "normal" } },
    .{ .id = .container_name, .def = .{ .name = "container-name", .initial = "none" } },

    // The shorthands. A shorthand has no initial value of its own -- it is a
    // way of writing the ones it sets, and `expand` is what stage eight will
    // do with `longhands`.
    .{ .id = .margin, .def = .{ .name = "margin", .longhands = &.{ .margin_top, .margin_right, .margin_bottom, .margin_left } } },
    .{ .id = .padding, .def = .{ .name = "padding", .longhands = &.{ .padding_top, .padding_right, .padding_bottom, .padding_left } } },
    .{ .id = .border_width, .def = .{ .name = "border-width", .longhands = &.{ .border_top_width, .border_right_width, .border_bottom_width, .border_left_width } } },
    .{ .id = .border_style, .def = .{ .name = "border-style", .longhands = &.{ .border_top_style, .border_right_style, .border_bottom_style, .border_left_style } } },
    .{ .id = .border_color, .def = .{ .name = "border-color", .longhands = &.{ .border_top_color, .border_right_color, .border_bottom_color, .border_left_color } } },
    .{ .id = .border_top, .def = .{ .name = "border-top", .longhands = &.{ .border_top_width, .border_top_style, .border_top_color } } },
    .{ .id = .border_right, .def = .{ .name = "border-right", .longhands = &.{ .border_right_width, .border_right_style, .border_right_color } } },
    .{ .id = .border_bottom, .def = .{ .name = "border-bottom", .longhands = &.{ .border_bottom_width, .border_bottom_style, .border_bottom_color } } },
    .{ .id = .border_left, .def = .{ .name = "border-left", .longhands = &.{ .border_left_width, .border_left_style, .border_left_color } } },
    .{ .id = .border, .def = .{ .name = "border", .longhands = &.{
        .border_top_width, .border_right_width, .border_bottom_width, .border_left_width,
        .border_top_style, .border_right_style, .border_bottom_style, .border_left_style,
        .border_top_color, .border_right_color, .border_bottom_color, .border_left_color,
    } } },
    .{ .id = .border_radius, .def = .{ .name = "border-radius", .longhands = &.{ .border_top_left_radius, .border_top_right_radius, .border_bottom_right_radius, .border_bottom_left_radius } } },
    .{ .id = .background, .def = .{ .name = "background", .longhands = &.{
        .background_color, .background_image,      .background_repeat, .background_position,
        .background_size,  .background_attachment, .background_clip,   .background_origin,
    } } },
    .{ .id = .font, .def = .{ .name = "font", .longhands = &.{ .font_style, .font_variant, .font_weight, .font_stretch, .font_size, .line_height, .font_family } } },
    .{ .id = .flex, .def = .{ .name = "flex", .longhands = &.{ .flex_grow, .flex_shrink, .flex_basis } } },
    .{ .id = .flex_flow, .def = .{ .name = "flex-flow", .longhands = &.{ .flex_direction, .flex_wrap } } },
    .{ .id = .gap, .def = .{ .name = "gap", .longhands = &.{ .row_gap, .column_gap } } },
    .{ .id = .list_style, .def = .{ .name = "list-style", .longhands = &.{ .list_style_position, .list_style_image, .list_style_type } } },
    .{ .id = .outline, .def = .{ .name = "outline", .longhands = &.{ .outline_width, .outline_style, .outline_color } } },
    .{ .id = .inset, .def = .{ .name = "inset", .longhands = &.{ .top, .right, .bottom, .left } } },
    .{ .id = .container, .def = .{ .name = "container", .longhands = &.{ .container_name, .container_type } } },
    .{ .id = .transition, .def = .{ .name = "transition", .longhands = &.{ .transition_property, .transition_duration, .transition_timing_function, .transition_delay, .transition_behavior } } },
    .{ .id = .animation, .def = .{ .name = "animation", .longhands = &.{ .animation_duration, .animation_timing_function, .animation_delay, .animation_iteration_count, .animation_direction, .animation_fill_mode, .animation_play_state, .animation_name } } },
    .{ .id = .grid_row, .def = .{ .name = "grid-row", .longhands = &.{ .grid_row_start, .grid_row_end } } },
    .{ .id = .grid_column, .def = .{ .name = "grid-column", .longhands = &.{ .grid_column_start, .grid_column_end } } },
    .{ .id = .grid_area, .def = .{ .name = "grid-area", .longhands = &.{ .grid_row_start, .grid_column_start, .grid_row_end, .grid_column_end } } },
    .{ .id = .grid_template, .def = .{ .name = "grid-template", .longhands = &.{ .grid_template_rows, .grid_template_columns, .grid_template_areas } } },
    .{ .id = .grid, .def = .{ .name = "grid", .longhands = &.{ .grid_template_rows, .grid_template_columns, .grid_template_areas, .grid_auto_rows, .grid_auto_columns, .grid_auto_flow } } },
    .{ .id = .place_content, .def = .{ .name = "place-content", .longhands = &.{ .align_content, .justify_content } } },
    .{ .id = .place_items, .def = .{ .name = "place-items", .longhands = &.{ .align_items, .justify_items } } },
    .{ .id = .place_self, .def = .{ .name = "place-self", .longhands = &.{ .align_self, .justify_self } } },
    .{ .id = .margin_block, .def = .{ .name = "margin-block", .longhands = &.{ .margin_block_start, .margin_block_end } } },
    .{ .id = .margin_inline, .def = .{ .name = "margin-inline", .longhands = &.{ .margin_inline_start, .margin_inline_end } } },
    .{ .id = .padding_block, .def = .{ .name = "padding-block", .longhands = &.{ .padding_block_start, .padding_block_end } } },
    .{ .id = .padding_inline, .def = .{ .name = "padding-inline", .longhands = &.{ .padding_inline_start, .padding_inline_end } } },
    .{ .id = .inset_block, .def = .{ .name = "inset-block", .longhands = &.{ .inset_block_start, .inset_block_end } } },
    .{ .id = .inset_inline, .def = .{ .name = "inset-inline", .longhands = &.{ .inset_inline_start, .inset_inline_end } } },
    .{ .id = .border_block_start, .def = .{ .name = "border-block-start", .longhands = &.{ .border_block_start_width, .border_block_start_style, .border_block_start_color } } },
    .{ .id = .border_block_end, .def = .{ .name = "border-block-end", .longhands = &.{ .border_block_end_width, .border_block_end_style, .border_block_end_color } } },
    .{ .id = .border_inline_start, .def = .{ .name = "border-inline-start", .longhands = &.{ .border_inline_start_width, .border_inline_start_style, .border_inline_start_color } } },
    .{ .id = .border_inline_end, .def = .{ .name = "border-inline-end", .longhands = &.{ .border_inline_end_width, .border_inline_end_style, .border_inline_end_color } } },
    .{ .id = .border_block_width, .def = .{ .name = "border-block-width", .longhands = &.{ .border_block_start_width, .border_block_end_width } } },
    .{ .id = .border_block_style, .def = .{ .name = "border-block-style", .longhands = &.{ .border_block_start_style, .border_block_end_style } } },
    .{ .id = .border_block_color, .def = .{ .name = "border-block-color", .longhands = &.{ .border_block_start_color, .border_block_end_color } } },
    .{ .id = .border_inline_width, .def = .{ .name = "border-inline-width", .longhands = &.{ .border_inline_start_width, .border_inline_end_width } } },
    .{ .id = .border_inline_style, .def = .{ .name = "border-inline-style", .longhands = &.{ .border_inline_start_style, .border_inline_end_style } } },
    .{ .id = .border_inline_color, .def = .{ .name = "border-inline-color", .longhands = &.{ .border_inline_start_color, .border_inline_end_color } } },
    .{ .id = .border_block, .def = .{ .name = "border-block", .longhands = &.{ .border_block_start_width, .border_block_start_style, .border_block_start_color, .border_block_end_width, .border_block_end_style, .border_block_end_color } } },
    .{ .id = .border_inline, .def = .{ .name = "border-inline", .longhands = &.{ .border_inline_start_width, .border_inline_start_style, .border_inline_start_color, .border_inline_end_width, .border_inline_end_style, .border_inline_end_color } } },
};

/// How many there are, which is what a dense per-property array is sized by.
pub const count = @typeInfo(Id).@"enum".field_names.len;

/// The table, in `Id` order.
///
/// Built at comptime from `entries`, which is where the exhaustiveness check
/// lives: a tag with no entry, or two entries for one tag, stops the build
/// and names the tag. That naming is the only thing generating this file
/// would have bought.
const defs: [count]Def = blk: {
    var found: [count]?Def = @splat(null);
    for (entries) |e| {
        const i = @backingInt(e.id);
        if (found[i] != null) @compileError("two entries for " ++ @tagName(e.id));
        found[i] = e.def;
    }
    var out: [count]Def = undefined;
    for (found, 0..) |maybe, i| {
        out[i] = maybe orelse @compileError(
            "no entry in `entries` for " ++ @tagName(@as(Id, @fromBackingInt(@intCast(i)))),
        );
    }
    break :blk out;
};

pub fn def(id: Id) Def {
    return defs[@backingInt(id)];
}

pub fn name(id: Id) []const u8 {
    return def(id).name;
}

pub fn inherits(id: Id) bool {
    return def(id).inherited;
}

pub fn initial(id: Id) []const u8 {
    return def(id).initial;
}

/// Whether a document may write `id` as an attribute rather than in a
/// declaration.
pub fn isSvgPresentation(id: Id) bool {
    return def(id).svg_presentation;
}

const by_name = blk: {
    var pairs: [count]struct { []const u8, Id } = undefined;
    for (defs, 0..) |d, i| pairs[i] = .{ d.name, @fromBackingInt(@intCast(i)) };
    break :blk std.StaticStringMapWithEql(Id, std.static_string_map.eqlAsciiIgnoreCase)
        .initComptime(pairs);
};

/// The property a name spells, or null when it is not one this knows.
///
/// Matched without regard to ASCII case, because that is what CSS says of a
/// property name. The *cascade* compares them case-sensitively, following
/// resvg -- which is a separate decision about a separate question, and the
/// two are deliberately not the same knob.
pub fn byName(text: []const u8) ?Id {
    return by_name.get(text);
}

/// Whether a name is one SVG lets a document write as an attribute: SVG 1.1
/// §6.4's list, with what SVG 2 §6.6 and CSS Transforms 1 §7.1 add to it.
///
/// This is the allowlist the cascade's bottom band reads. Without it, asking
/// for a property returns any attribute of that name -- so a `<rect>`'s
/// `width`, which is geometry and not a property at all, would answer a
/// question about `width` the declaration `style="width:16"` could not.
pub fn isPresentationAttributeName(text: []const u8) bool {
    const id = byName(text) orelse return false;
    return isSvgPresentation(id);
}

/// Which way lines run, and which way blocks stack: CSS Writing Modes 4 §3.2.
pub const WritingMode = enum {
    horizontal_tb,
    vertical_rl,
    vertical_lr,
    sideways_rl,
    sideways_lr,

    /// The `writing-mode` a value is, and `horizontal-tb` for one that is
    /// none -- including SVG 1.1's own spellings, which CSS Writing Modes
    /// §3.2.1 maps onto these.
    pub fn of(text: []const u8) WritingMode {
        const t = std.mem.trim(u8, text, " \t\r\n\x0c");
        const table = [_]struct { []const u8, WritingMode }{
            .{ "horizontal-tb", .horizontal_tb },
            .{ "vertical-rl", .vertical_rl },
            .{ "vertical-lr", .vertical_lr },
            .{ "sideways-rl", .sideways_rl },
            .{ "sideways-lr", .sideways_lr },
            .{ "lr", .horizontal_tb },
            .{ "lr-tb", .horizontal_tb },
            .{ "rl", .horizontal_tb },
            .{ "rl-tb", .horizontal_tb },
            .{ "tb", .vertical_rl },
            .{ "tb-rl", .vertical_rl },
        };
        for (table) |entry| if (std.ascii.eqlIgnoreCase(t, entry[0])) return entry[1];
        return .horizontal_tb;
    }

    pub fn isVertical(self: WritingMode) bool {
        return self != .horizontal_tb;
    }
};

/// Which way inline text runs within a line.
pub const Direction = enum {
    ltr,
    rtl,

    pub fn of(text: []const u8) Direction {
        const t = std.mem.trim(u8, text, " \t\r\n\x0c");
        return if (std.ascii.eqlIgnoreCase(t, "rtl")) .rtl else .ltr;
    }
};

const Side = enum { top, right, bottom, left };
const Flow = enum { block_start, block_end, inline_start, inline_end };

/// The physical side a flow-relative one is, CSS Writing Modes 4 §6.
fn sideOf(flow: Flow, wm: WritingMode, dir: Direction) Side {
    const rtl = dir == .rtl;
    return switch (wm) {
        .horizontal_tb => switch (flow) {
            .block_start => .top,
            .block_end => .bottom,
            .inline_start => if (rtl) .right else .left,
            .inline_end => if (rtl) .left else .right,
        },
        .vertical_rl, .sideways_rl => switch (flow) {
            .block_start => .right,
            .block_end => .left,
            .inline_start => if (rtl) .bottom else .top,
            .inline_end => if (rtl) .top else .bottom,
        },
        .vertical_lr => switch (flow) {
            .block_start => .left,
            .block_end => .right,
            .inline_start => if (rtl) .bottom else .top,
            .inline_end => if (rtl) .top else .bottom,
        },
        // Its lines run bottom to top, so the inline start is at the bottom.
        .sideways_lr => switch (flow) {
            .block_start => .left,
            .block_end => .right,
            .inline_start => if (rtl) .top else .bottom,
            .inline_end => if (rtl) .bottom else .top,
        },
    };
}

/// The four physical properties of one group, top, right, bottom, left.
fn sideGroup(logical: Id) ?[4]Id {
    return switch (logical) {
        .margin_block_start, .margin_block_end, .margin_inline_start, .margin_inline_end => .{ .margin_top, .margin_right, .margin_bottom, .margin_left },
        .padding_block_start, .padding_block_end, .padding_inline_start, .padding_inline_end => .{ .padding_top, .padding_right, .padding_bottom, .padding_left },
        .inset_block_start, .inset_block_end, .inset_inline_start, .inset_inline_end => .{ .top, .right, .bottom, .left },
        .border_block_start_width, .border_block_end_width, .border_inline_start_width, .border_inline_end_width => .{ .border_top_width, .border_right_width, .border_bottom_width, .border_left_width },
        .border_block_start_style, .border_block_end_style, .border_inline_start_style, .border_inline_end_style => .{ .border_top_style, .border_right_style, .border_bottom_style, .border_left_style },
        .border_block_start_color, .border_block_end_color, .border_inline_start_color, .border_inline_end_color => .{ .border_top_color, .border_right_color, .border_bottom_color, .border_left_color },
        else => null,
    };
}

fn flowOf(logical: Id) Flow {
    const n = name(logical);
    if (std.mem.find(u8, n, "block-start") != null) return .block_start;
    if (std.mem.find(u8, n, "block-end") != null) return .block_end;
    if (std.mem.find(u8, n, "inline-start") != null) return .inline_start;
    return .inline_end;
}

/// The physical property a logical one is, for an element in `wm` and
/// `dir` -- CSS Logical Properties 1 §4 -- or null for a property that is
/// not logical.
pub fn physicalOf(logical: Id, wm: WritingMode, dir: Direction) ?Id {
    if (sideGroup(logical)) |group| return group[@backingInt(sideOf(flowOf(logical), wm, dir))];
    const vertical = wm.isVertical();
    switch (logical) {
        .inline_size => return if (vertical) .height else .width,
        .block_size => return if (vertical) .width else .height,
        .min_inline_size => return if (vertical) .min_height else .min_width,
        .min_block_size => return if (vertical) .min_width else .min_height,
        .max_inline_size => return if (vertical) .max_height else .max_width,
        .max_block_size => return if (vertical) .max_width else .max_height,
        .border_start_start_radius, .border_start_end_radius, .border_end_start_radius, .border_end_end_radius => {
            // `border-<block>-<inline>-radius`: the corner where those two
            // sides meet, which CSS names vertical side first.
            const block: Flow = if (logical == .border_start_start_radius or logical == .border_start_end_radius) .block_start else .block_end;
            const inline_: Flow = if (logical == .border_start_start_radius or logical == .border_end_start_radius) .inline_start else .inline_end;
            const a = sideOf(block, wm, dir);
            const b = sideOf(inline_, wm, dir);
            const v = if (a == .top or a == .bottom) a else b;
            const h = if (a == .top or a == .bottom) b else a;
            return switch (v) {
                .top => if (h == .left) .border_top_left_radius else .border_top_right_radius,
                else => if (h == .left) .border_bottom_left_radius else .border_bottom_right_radius,
            };
        },
        else => return null,
    }
}

/// The logical property that is `physical` for an element in `wm` and
/// `dir`, or null when none is. The two are one property there, and
/// whichever of them the cascade prefers sets both.
pub fn logicalOf(physical: Id, wm: WritingMode, dir: Direction) ?Id {
    inline for (@typeInfo(Id).@"enum".field_values) |value| {
        const id: Id = @fromBackingInt(@intCast(value));
        if (physicalOf(id, wm, dir)) |p| if (p == physical) return id;
    }
    return null;
}

/// Whether a property is one of the flow-relative ones.
pub fn isLogical(id: Id) bool {
    return physicalOf(id, .horizontal_tb, .ltr) != null;
}

test "every tag has exactly one entry, and every name is unique" {
    // The comptime check in `defs` catches a missing or doubled entry. This
    // catches the other way a table like this rots: two properties spelled
    // the same, which the map would silently resolve to one of them.
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(testing.allocator);
    for (defs) |d| {
        try testing.expect(d.name.len > 0);
        const gop = try seen.getOrPut(testing.allocator, d.name);
        if (gop.found_existing) {
            std.debug.print("\n  two properties named {s}\n", .{d.name});
            return error.DuplicateName;
        }
    }
    try testing.expectEqual(count, seen.count());
}

test "a name finds its property, whatever case it is written in" {
    try testing.expectEqual(Id.fill, byName("fill").?);
    try testing.expectEqual(Id.stroke_width, byName("stroke-width").?);
    try testing.expectEqual(Id.stroke_width, byName("STROKE-WIDTH").?);
    try testing.expectEqual(Id.background_color, byName("Background-Color").?);
    try testing.expectEqual(@as(?Id, null), byName("not-a-property"));
    try testing.expectEqual(@as(?Id, null), byName(""));
    // Every property can be found by its own name, which is the property the
    // map exists to have.
    for (defs, 0..) |d, i| {
        try testing.expectEqual(@as(Id, @fromBackingInt(@intCast(i))), byName(d.name).?);
    }
}

test "what inherits, and what does not" {
    // The single most load-bearing bit in the table: it is what makes
    // `color` reach a `<span>` nobody styled and `border-width` not.
    try testing.expect(inherits(.color));
    try testing.expect(inherits(.font_family));
    try testing.expect(inherits(.fill));
    try testing.expect(inherits(.visibility));
    try testing.expect(!inherits(.border_top_width));
    try testing.expect(!inherits(.opacity));
    try testing.expect(!inherits(.display));
    try testing.expect(!inherits(.background_color));
    // A shorthand does not inherit; the longhands it sets do or do not.
    try testing.expect(!inherits(.font));
    try testing.expect(inherits(.font_family));
}

test "the SVG presentation attributes, and what is deliberately not one" {
    // Everything a renderer reads through the cascade has to be in the list,
    // or asking for it stops working.
    for ([_][]const u8{
        "fill",              "fill-opacity",    "fill-rule",                   "clip-rule",
        "color",             "stroke",          "stroke-width",                "stroke-opacity",
        "stroke-linecap",    "stroke-linejoin", "stroke-miterlimit",           "stroke-dasharray",
        "stroke-dashoffset", "font-family",     "font-size",                   "font-weight",
        "font-style",        "text-anchor",     "opacity",                     "clip-path",
        "mask",              "filter",          "stop-color",                  "stop-opacity",
        "flood-color",       "flood-opacity",   "color-interpolation-filters", "mask-type",
        "display",           "visibility",      "paint-order",                 "vector-effect",
        "transform-origin",  "marker-start",    "marker-mid",                  "marker-end",
        "mix-blend-mode",    "isolation",
    }) |n| {
        testing.expect(isPresentationAttributeName(n)) catch |err| {
            std.debug.print("\n  {s} is not in the presentation-attribute list\n", .{n});
            return err;
        };
    }

    // And the geometry, which is the whole reason the list exists. A
    // `<rect>`'s `width` is not a property, so `width="16"` and
    // `style="width:16"` are not two spellings of one thing -- even though
    // `width` *is* a CSS property and is in this table.
    //
    // `marker` is a shorthand SVG 2 §6.6 leaves out on purpose: only its
    // three longhands are attributes.
    for ([_][]const u8{ "width", "height", "x", "y", "r", "cx", "cy", "d", "points", "transform", "viewBox", "marker" }) |n| {
        testing.expect(!isPresentationAttributeName(n)) catch |err| {
            std.debug.print("\n  {s} should not be a presentation attribute\n", .{n});
            return err;
        };
    }
}

test "a shorthand names the longhands it sets" {
    try testing.expect(def(.margin).isShorthand());
    try testing.expect(!def(.margin_top).isShorthand());
    try testing.expectEqualSlices(Id, &.{ .margin_top, .margin_right, .margin_bottom, .margin_left }, def(.margin).longhands);
    try testing.expectEqualSlices(Id, &.{ .flex_grow, .flex_shrink, .flex_basis }, def(.flex).longhands);

    // Every longhand a shorthand names is a real property and not itself a
    // shorthand -- except where CSS nests them, which it does not here: a
    // shorthand of shorthands would need expanding twice and nothing does
    // that yet, so the table must not contain one.
    for (defs) |d| {
        for (d.longhands) |sub| {
            testing.expect(!def(sub).isShorthand()) catch |err| {
                std.debug.print("\n  {s} names the shorthand {s}\n", .{ d.name, name(sub) });
                return err;
            };
        }
    }
}

test {
    _ = shorthand;
}

test "a logical property is the physical one the writing mode makes it" {
    const h: WritingMode = .horizontal_tb;
    try testing.expectEqual(Id.margin_left, physicalOf(.margin_inline_start, h, .ltr).?);
    try testing.expectEqual(Id.margin_right, physicalOf(.margin_inline_start, h, .rtl).?);
    try testing.expectEqual(Id.margin_top, physicalOf(.margin_block_start, h, .rtl).?);
    try testing.expectEqual(Id.width, physicalOf(.inline_size, h, .ltr).?);
    try testing.expectEqual(Id.border_top_left_radius, physicalOf(.border_start_start_radius, h, .ltr).?);
    try testing.expectEqual(Id.border_top_right_radius, physicalOf(.border_start_start_radius, h, .rtl).?);
    try testing.expectEqual(Id.border_bottom_right_radius, physicalOf(.border_end_end_radius, h, .ltr).?);

    // Vertical: blocks stack right to left, and lines run downwards.
    const v: WritingMode = .vertical_rl;
    try testing.expectEqual(Id.right, physicalOf(.inset_block_start, v, .ltr).?);
    try testing.expectEqual(Id.padding_top, physicalOf(.padding_inline_start, v, .ltr).?);
    try testing.expectEqual(Id.padding_bottom, physicalOf(.padding_inline_start, v, .rtl).?);
    try testing.expectEqual(Id.height, physicalOf(.inline_size, v, .ltr).?);
    try testing.expectEqual(Id.max_width, physicalOf(.max_block_size, v, .ltr).?);
    try testing.expectEqual(Id.border_top_right_radius, physicalOf(.border_start_start_radius, v, .ltr).?);
    try testing.expectEqual(Id.border_left_width, physicalOf(.border_block_start_width, .vertical_lr, .ltr).?);
    // `sideways-lr` runs its lines upwards.
    try testing.expectEqual(Id.margin_bottom, physicalOf(.margin_inline_start, .sideways_lr, .ltr).?);

    // And the other way round.
    try testing.expectEqual(Id.margin_inline_end, logicalOf(.margin_left, h, .rtl).?);
    try testing.expectEqual(Id.block_size, logicalOf(.width, v, .ltr).?);
    try testing.expectEqual(@as(?Id, null), logicalOf(.color, h, .ltr));
    try testing.expect(isLogical(.border_inline_end_color));
    try testing.expect(!isLogical(.border_left_color));

    // SVG 1.1's spellings of the writing modes.
    try testing.expectEqual(WritingMode.vertical_rl, WritingMode.of("tb-rl"));
    try testing.expectEqual(WritingMode.horizontal_tb, WritingMode.of("lr-tb"));
    try testing.expectEqual(WritingMode.horizontal_tb, WritingMode.of("banana"));
}
