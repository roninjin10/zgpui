// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! The types a declaration's value is made of: CSS Values and Units Level 4,
//! as much of it as a box model needs.
//!
//! Like `properties.zig`, a layer rather than a change. Nothing below imports
//! this, and `property` still hands a value back as the document wrote it --
//! a consumer with its own parsers keeps them and owes this nothing. What it
//! is for is the computed layer, which cannot add a margin to a border width
//! without knowing what either of them is.
//!
//! ## Absolute lengths are normalised as they are read
//!
//! `1in`, `2.54cm` and `96px` are the same length, and the ratios between
//! them are fixed by the specification rather than by anything a document or
//! a device can change. So they are all read as pixels and the unit is gone
//! by the time anything looks at it, which is what browsers do and what
//! keeps every later comparison from having to know the table.
//!
//! The relative ones cannot be: `em` needs a font size, `vh` needs a
//! viewport, and `ex` needs a font that has been loaded and measured. Those
//! stay as they were written, and resolving them is the computed layer's job
//! -- which is the whole reason `Length` keeps a unit at all.

const std = @import("std");
const testing = std.testing;

const tokenizer = @import("tokenizer.zig");

/// Colours, which are enough of a thing on their own to have a file.
pub const color = @import("values/color.zig");
pub const Color = color.Color;
pub const Rgba = color.Rgba;
pub const parseColor = color.parse;

/// Converting a color between spaces. `Absolute.to` is the usual way in.
pub const colorspace = @import("values/colorspace.zig");

/// `calc()`, which reduces to a sum while it is read rather than to a tree.
pub const calc = @import("values/calc.zig");
pub const Calc = calc.Calc;
pub const parseCalc = calc.parse;

/// Angles, kept in degrees.
pub const angle = @import("values/angle.zig");
pub const Angle = angle.Angle;
pub const parseAngle = angle.parse;

/// Where a point is in a box: `background-position`, and a gradient's `at`.
pub const position = @import("values/position.zig");
pub const Position = position.Position;
pub const parsePosition = position.parse;

/// `<image>`: a url, a gradient, or another image function.
pub const image = @import("values/image.zig");
pub const Image = image.Image;
pub const Gradient = image.Gradient;
pub const parseImage = image.parse;

/// Cutting a value into its top-level parts.
pub const split = @import("values/split.zig");

/// Whether a value fits a registered custom property's syntax.
pub const registered = @import("values/registered.zig");

/// `transform` and its relatives, made into a matrix.
pub const transform = @import("values/transform.zig");

/// Easing functions, and the times transitions and animations are given in.
pub const easing = @import("values/easing.zig");
pub const parseTime = easing.parseTime;

/// A length's unit, after the absolute ones have been folded into `px`.
pub const Unit = enum {
    /// Every absolute unit, converted. See `pxPerUnit`.
    px,

    // Relative to the element's own font.
    em,
    ex,
    ch,
    cap,
    ic,
    lh,
    // Relative to the root element's font.
    rem,
    rlh,
    // Relative to the viewport.
    vw,
    vh,
    vmin,
    vmax,
    vi,
    vb,
    // The small, large and dynamic viewports, CSS Values 4 §6.1.2: the
    // viewport with a browser's retractable furniture shown, hidden, and
    // however it is now.
    svw,
    svh,
    svi,
    svb,
    svmin,
    svmax,
    lvw,
    lvh,
    lvi,
    lvb,
    lvmin,
    lvmax,
    dvw,
    dvh,
    dvi,
    dvb,
    dvmin,
    dvmax,
    // The query container, CSS Conditional 5 §7.
    cqw,
    cqh,
    cqi,
    cqb,
    cqmin,
    cqmax,

    /// Whether it can be turned into pixels without knowing anything about
    /// the document -- which, once the absolute units are folded, is only
    /// `px` itself.
    pub fn isAbsolute(self: Unit) bool {
        return self == .px;
    }

    /// Whether resolving it needs a font size.
    pub fn isFontRelative(self: Unit) bool {
        return switch (self) {
            .em, .ex, .ch, .cap, .ic, .lh, .rem, .rlh => true,
            else => false,
        };
    }

    /// Whether resolving it needs a viewport.
    pub fn isViewportRelative(self: Unit) bool {
        return switch (self) {
            .vw, .vh, .vmin, .vmax, .vi, .vb => true,
            .svw, .svh, .svi, .svb, .svmin, .svmax, .lvw, .lvh, .lvi, .lvb, .lvmin, .lvmax, .dvw, .dvh, .dvi, .dvb, .dvmin, .dvmax => true,
            else => false,
        };
    }

    /// Whether resolving it needs a query container -- which, where there
    /// is none, the small viewport stands in for.
    pub fn isContainerRelative(self: Unit) bool {
        return switch (self) {
            .cqw, .cqh, .cqi, .cqb, .cqmin, .cqmax => true,
            else => false,
        };
    }

    pub fn name(self: Unit) []const u8 {
        return @tagName(self);
    }
};

/// How many pixels one of each absolute unit is.
///
/// Fixed by CSS Values §6.2 and not by anything a document or a device can
/// change: the reference pixel is 1/96 of an inch by definition, so the rest
/// follow by arithmetic. That is what makes folding them at parse time
/// lossless rather than a guess about the output.
fn pxPerUnit(unit: []const u8) ?f64 {
    const table = std.StaticStringMapWithEql(f64, std.static_string_map.eqlAsciiIgnoreCase)
        .initComptime(.{
        .{ "px", 1.0 },
        .{ "in", 96.0 },
        .{ "cm", 96.0 / 2.54 },
        .{ "mm", 96.0 / 25.4 },
        // A quarter-millimetre, which is the one nobody remembers.
        .{ "q", 96.0 / 101.6 },
        .{ "pt", 96.0 / 72.0 },
        .{ "pc", 16.0 },
    });
    return table.get(unit);
}

const relative_units = std.StaticStringMapWithEql(Unit, std.static_string_map.eqlAsciiIgnoreCase)
    .initComptime(.{
    .{ "em", .em },       .{ "ex", .ex },       .{ "ch", .ch },
    .{ "cap", .cap },     .{ "ic", .ic },       .{ "lh", .lh },
    .{ "rem", .rem },     .{ "rlh", .rlh },     .{ "vw", .vw },
    .{ "vh", .vh },       .{ "vmin", .vmin },   .{ "vmax", .vmax },
    .{ "vi", .vi },       .{ "vb", .vb },       .{ "svw", .svw },
    .{ "svh", .svh },     .{ "svi", .svi },     .{ "svb", .svb },
    .{ "svmin", .svmin }, .{ "svmax", .svmax }, .{ "lvw", .lvw },
    .{ "lvh", .lvh },     .{ "lvi", .lvi },     .{ "lvb", .lvb },
    .{ "lvmin", .lvmin }, .{ "lvmax", .lvmax }, .{ "dvw", .dvw },
    .{ "dvh", .dvh },     .{ "dvi", .dvi },     .{ "dvb", .dvb },
    .{ "dvmin", .dvmin }, .{ "dvmax", .dvmax }, .{ "cqw", .cqw },
    .{ "cqh", .cqh },     .{ "cqi", .cqi },     .{ "cqb", .cqb },
    .{ "cqmin", .cqmin }, .{ "cqmax", .cqmax },
});

/// A length: a number and what it is measured in.
pub const Length = struct {
    value: f64,
    unit: Unit = .px,

    pub const zero: Length = .{ .value = 0 };

    /// In pixels, or null when it depends on something only the document
    /// knows. A caller that has those answers uses `resolve`.
    pub fn toPx(self: Length) ?f64 {
        return if (self.unit.isAbsolute()) self.value else null;
    }

    /// In pixels, given what the relative units need.
    pub fn resolve(self: Length, ctx: Context) f64 {
        return self.value * switch (self.unit) {
            .px => 1,
            .em => ctx.font_size,
            .rem => ctx.root_font_size,
            .lh => ctx.line_height,
            .rlh => ctx.root_line_height,
            // These three want a font that has been loaded and measured.
            // `Context` carries what it was told and says what it guessed
            // when it was told nothing; see `Context.FontMetrics`.
            .ex => ctx.metrics.ex_height * ctx.font_size,
            .ch => ctx.metrics.zero_width * ctx.font_size,
            .cap => ctx.metrics.cap_height * ctx.font_size,
            .ic => ctx.metrics.ideograph_width * ctx.font_size,
            .vw, .vi => ctx.viewport_width / 100,
            .vh, .vb => ctx.viewport_height / 100,
            .vmin => @min(ctx.viewport_width, ctx.viewport_height) / 100,
            .vmax => @max(ctx.viewport_width, ctx.viewport_height) / 100,
            .svw, .svh, .svi, .svb, .svmin, .svmax => ctx.small().per(self.unit),
            .lvw, .lvh, .lvi, .lvb, .lvmin, .lvmax => ctx.large().per(self.unit),
            .dvw, .dvh, .dvi, .dvb, .dvmin, .dvmax => ctx.dynamic().per(self.unit),
            .cqw, .cqh, .cqi, .cqb, .cqmin, .cqmax => ctx.queryContainer().per(self.unit),
        };
    }
};

/// What a relative length needs in order to become a number of pixels.
///
/// Supplied by the consumer, because two of the things in it are not this
/// library's to know. A viewport is the consumer's; and `ex`, `ch`, `cap` and
/// `ic` are measurements of a font that has been loaded, which a library that
/// performs no I/O cannot do. The defaults are the ratios CSS names when a
/// font cannot be asked -- which is a documented fallback rather than a
/// silent one.
pub const Context = struct {
    font_size: f64 = 16,
    root_font_size: f64 = 16,
    line_height: f64 = 16 * 1.2,
    root_line_height: f64 = 16 * 1.2,
    viewport_width: f64 = 0,
    viewport_height: f64 = 0,
    metrics: FontMetrics = .{},
    /// The small, large and dynamic viewports, where they differ from the
    /// viewport -- on a device whose browser shows and hides its own
    /// furniture as the page scrolls. Null is the viewport, which is every
    /// device that does not.
    viewports: Viewports = .{},
    /// The query container the `cq*` units are of: the content box of the
    /// element's nearest ancestor whose `container-type` makes it one,
    /// which is layout's to find. Null, where there is none, is the small
    /// viewport, as CSS Conditional 5 §7 says.
    container: ?Size = null,

    pub const Size = struct {
        width: f64,
        height: f64,

        /// One percent of it along the axis a unit's last letters name.
        /// The logical axes are read as horizontal writing's.
        fn per(self: Size, unit: Unit) f64 {
            const name = @tagName(unit);
            const axis = name[2..];
            const v = if (std.mem.eql(u8, axis, "w") or std.mem.eql(u8, axis, "i"))
                self.width
            else if (std.mem.eql(u8, axis, "h") or std.mem.eql(u8, axis, "b"))
                self.height
            else if (std.mem.eql(u8, axis, "min"))
                @min(self.width, self.height)
            else
                @max(self.width, self.height);
            return v / 100;
        }
    };

    pub const Viewports = struct {
        small: ?Size = null,
        large: ?Size = null,
        dynamic: ?Size = null,
    };

    fn viewport(self: Context) Size {
        return .{ .width = self.viewport_width, .height = self.viewport_height };
    }

    fn small(self: Context) Size {
        return self.viewports.small orelse self.viewport();
    }

    fn large(self: Context) Size {
        return self.viewports.large orelse self.viewport();
    }

    fn dynamic(self: Context) Size {
        return self.viewports.dynamic orelse self.viewport();
    }

    fn queryContainer(self: Context) Size {
        return self.container orelse self.small();
    }

    /// Ratios to the font size, because that is how CSS defines each of them
    /// and it is what a caller can supply without this library holding a
    /// font.
    pub const FontMetrics = struct {
        /// CSS Values §6.1.2: half the font size when there is no font to
        /// ask, which is what this is.
        ex_height: f64 = 0.5,
        /// The advance of a `0`. Half the font size is the fallback the
        /// specification names.
        zero_width: f64 = 0.5,
        cap_height: f64 = 0.7,
        ideograph_width: f64 = 1.0,
    };
};

/// A percentage, kept as it was written: `50%` is fifty, not a half.
///
/// What it is a percentage *of* is the property's business rather than the
/// value's -- `width: 50%` and `line-height: 50%` are of different things --
/// so it cannot be resolved here and is not.
pub const Percentage = struct {
    value: f64,

    /// Of `whole`.
    pub fn of(self: Percentage, whole: f64) f64 {
        return whole * self.value / 100;
    }
};

/// What most of the box model's properties take: a length or a percentage.
pub const LengthPercentage = union(enum) {
    length: Length,
    percentage: Percentage,

    /// In pixels, given a context and what a percentage would be of.
    pub fn resolve(self: LengthPercentage, ctx: Context, whole: f64) f64 {
        return switch (self) {
            .length => |l| l.resolve(ctx),
            .percentage => |p| p.of(whole),
        };
    }
};

// -- reading them ------------------------------------------------------------

/// One token's worth of value, for a caller that has a token already.
///
/// Separate from the text forms below because a shorthand reads a stream and
/// should not have to cut it into slices first.
pub fn lengthFromToken(src: []const u8, tok: tokenizer.Token) ?Length {
    switch (tok.tag) {
        .dimension => {
            const written = tok.unit.slice(src);
            if (tok.needs_decode) return null;
            if (pxPerUnit(written)) |ratio| {
                return .{ .value = tok.number(src) * ratio, .unit = .px };
            }
            const unit = relative_units.get(written) orelse return null;
            return .{ .value = tok.number(src), .unit = unit };
        },
        // A unitless zero is a length, and the only number that is: CSS
        // Values §6 lets `0` stand for `0px` because there is nothing for a
        // unit to change about it.
        .number => {
            const v = tok.number(src);
            return if (v == 0) Length.zero else null;
        },
        else => return null,
    }
}

pub fn percentageFromToken(src: []const u8, tok: tokenizer.Token) ?Percentage {
    if (tok.tag != .percentage) return null;
    return .{ .value = tok.number(src) };
}

pub fn numberFromToken(src: []const u8, tok: tokenizer.Token) ?f64 {
    if (tok.tag != .number) return null;
    return tok.number(src);
}

pub fn integerFromToken(src: []const u8, tok: tokenizer.Token) ?i64 {
    if (tok.tag != .number or !tok.is_integer) return null;
    return std.fmt.parseInt(i64, tok.value.slice(src), 10) catch null;
}

/// The one token `text` holds, ignoring whitespace either side, or null when
/// it holds none or more than one.
///
/// "More than one" is refused rather than taking the first, because
/// `width: 10px 20px` is not a width and reading it as `10px` would be a box
/// the wrong size rather than a declaration dropped.
fn soleToken(text: []const u8) ?tokenizer.Token {
    var t: tokenizer.Tokenizer = .init(text);
    var tok = t.next();
    while (tok.tag == .whitespace) tok = t.next();
    if (tok.tag == .eof) return null;
    const only = tok;
    tok = t.next();
    while (tok.tag == .whitespace) tok = t.next();
    return if (tok.tag == .eof) only else null;
}

pub fn parseLength(text: []const u8) ?Length {
    return lengthFromToken(text, soleToken(text) orelse return null);
}

pub fn parsePercentage(text: []const u8) ?Percentage {
    return percentageFromToken(text, soleToken(text) orelse return null);
}

pub fn parseNumber(text: []const u8) ?f64 {
    return numberFromToken(text, soleToken(text) orelse return null);
}

pub fn parseInteger(text: []const u8) ?i64 {
    return integerFromToken(text, soleToken(text) orelse return null);
}

pub fn parseLengthPercentage(text: []const u8) ?LengthPercentage {
    const tok = soleToken(text) orelse return null;
    if (percentageFromToken(text, tok)) |p| return .{ .percentage = p };
    if (lengthFromToken(text, tok)) |l| return .{ .length = l };
    return null;
}

/// What `url(...)` names, or null when the value is not one.
///
/// The target comes back as the document wrote it, undecoded and
/// unresolved: it may be relative, it may hold escapes, and turning one into
/// something that can be fetched is I/O -- which is the thing this library
/// does not do. A `url()` with a quoted argument is a function and a string
/// rather than a url token, which is §4.3.4's rule and why both are read
/// here.
pub fn parseUrl(text: []const u8) ?[]const u8 {
    var t: tokenizer.Tokenizer = .init(text);
    var tok = t.next();
    while (tok.tag == .whitespace) tok = t.next();

    const target: []const u8 = switch (tok.tag) {
        .url => tok.value.slice(text),
        .function => blk: {
            if (!std.ascii.eqlIgnoreCase(tok.value.slice(text), "url")) return null;
            tok = t.next();
            while (tok.tag == .whitespace) tok = t.next();
            if (tok.tag != .string) return null;
            const inner = tok.value.slice(text);
            tok = t.next();
            while (tok.tag == .whitespace) tok = t.next();
            if (tok.tag != .close_paren) return null;
            break :blk inner;
        },
        else => return null,
    };

    tok = t.next();
    while (tok.tag == .whitespace) tok = t.next();
    return if (tok.tag == .eof) target else null;
}

/// A length, a percentage, or a math function -- `calc()`, `min()`,
/// `clamp()` and the rest -- that comes to one.
///
/// What most of the box model actually takes, once `calc()` exists: `width`
/// accepts `10px`, `50%` and `calc(100% - 10px)` alike, and a consumer
/// should not have to ask which of the three it was.
pub const Measure = union(enum) {
    length: Length,
    percentage: Percentage,
    calc: Calc,

    pub fn resolve(self: Measure, ctx: Context, whole: f64) f64 {
        return switch (self) {
            .length => |l| l.resolve(ctx),
            .percentage => |p| p.of(whole),
            .calc => |c| c.resolve(ctx, whole),
        };
    }
};

pub fn parseMeasure(text: []const u8) ?Measure {
    // Tried in the order they are common, and `looksLikeCalc` is what keeps
    // an ordinary `10px` from going through an error path to find that out.
    if (parseLengthPercentage(text)) |lp| return switch (lp) {
        .length => |l| .{ .length = l },
        .percentage => |p| .{ .percentage = p },
    };
    if (!calc.looksLikeCalc(text)) return null;
    const c = parseCalc(text) catch return null;
    // A math function that comes to a number or an angle is not a measure:
    // `width: calc(2 + 3)` is as wrong as `width: 5`.
    if (c.kind() != .length) return null;
    return .{ .calc = c };
}

// -- tests -------------------------------------------------------------------

test "an absolute length is read as pixels, whatever it was written as" {
    // The ratios are fixed by CSS Values §6.2 -- the reference pixel is 1/96
    // of an inch by definition -- so folding them here is lossless rather
    // than a guess about the output device.
    const cases = [_]struct { text: []const u8, px: f64 }{
        .{ .text = "96px", .px = 96 },
        .{ .text = "1in", .px = 96 },
        .{ .text = "2.54cm", .px = 96 },
        .{ .text = "25.4mm", .px = 96 },
        .{ .text = "101.6q", .px = 96 },
        .{ .text = "72pt", .px = 96 },
        .{ .text = "6pc", .px = 96 },
        .{ .text = "1PX", .px = 1 },
        .{ .text = "-3px", .px = -3 },
        .{ .text = "1.5px", .px = 1.5 },
        .{ .text = " 10px ", .px = 10 },
    };
    for (cases) |c| {
        const l = parseLength(c.text).?;
        try testing.expectEqual(Unit.px, l.unit);
        try testing.expectApproxEqAbs(c.px, l.toPx().?, 1e-9);
    }

    // A unitless zero is a length and no other bare number is: there is
    // nothing for a unit to change about zero.
    try testing.expectEqual(@as(f64, 0), parseLength("0").?.toPx().?);
    try testing.expectEqual(@as(?Length, null), parseLength("10"));
    try testing.expectEqual(@as(?Length, null), parseLength("10%"));
    try testing.expectEqual(@as(?Length, null), parseLength("10nonsense"));
    try testing.expectEqual(@as(?Length, null), parseLength(""));
    // Two values is not one value. Reading the first would be a box the
    // wrong size rather than a declaration dropped.
    try testing.expectEqual(@as(?Length, null), parseLength("10px 20px"));
}

test "a relative length keeps its unit, because nothing here can resolve it" {
    const cases = [_]struct { text: []const u8, unit: Unit, value: f64 }{
        .{ .text = "2em", .unit = .em, .value = 2 },
        .{ .text = "1.5rem", .unit = .rem, .value = 1.5 },
        .{ .text = "3ex", .unit = .ex, .value = 3 },
        .{ .text = "4ch", .unit = .ch, .value = 4 },
        .{ .text = "50vw", .unit = .vw, .value = 50 },
        .{ .text = "50vh", .unit = .vh, .value = 50 },
        .{ .text = "10vmin", .unit = .vmin, .value = 10 },
        .{ .text = "10VMAX", .unit = .vmax, .value = 10 },
    };
    for (cases) |c| {
        const l = parseLength(c.text).?;
        try testing.expectEqual(c.unit, l.unit);
        try testing.expectApproxEqAbs(c.value, l.value, 1e-9);
        // It cannot become a number of pixels on its own, which is the whole
        // reason `Length` keeps a unit.
        try testing.expectEqual(@as(?f64, null), l.toPx());
    }
    try testing.expect(Unit.em.isFontRelative());
    try testing.expect(Unit.vh.isViewportRelative());
    try testing.expect(!Unit.px.isFontRelative());
    try testing.expect(Unit.px.isAbsolute());
}

test "resolving one needs what only the document knows" {
    const ctx: Context = .{
        .font_size = 20,
        .root_font_size = 16,
        .line_height = 30,
        .viewport_width = 1000,
        .viewport_height = 500,
    };
    try testing.expectApproxEqAbs(@as(f64, 40), (Length{ .value = 2, .unit = .em }).resolve(ctx), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 32), (Length{ .value = 2, .unit = .rem }).resolve(ctx), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 60), (Length{ .value = 2, .unit = .lh }).resolve(ctx), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 500), (Length{ .value = 50, .unit = .vw }).resolve(ctx), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 250), (Length{ .value = 50, .unit = .vh }).resolve(ctx), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 50), (Length{ .value = 10, .unit = .vmin }).resolve(ctx), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 100), (Length{ .value = 10, .unit = .vmax }).resolve(ctx), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 7), (Length{ .value = 7, .unit = .px }).resolve(ctx), 1e-9);

    // `ex`, `ch`, `cap` and `ic` are measurements of a font that has been
    // loaded, which a library performing no I/O cannot do. The fallbacks are
    // the ratios CSS names, and they are a documented answer rather than a
    // silent one.
    try testing.expectApproxEqAbs(@as(f64, 10), (Length{ .value = 1, .unit = .ex }).resolve(ctx), 1e-9);
    const measured: Context = .{ .font_size = 20, .metrics = .{ .ex_height = 0.45 } };
    try testing.expectApproxEqAbs(@as(f64, 9), (Length{ .value = 1, .unit = .ex }).resolve(measured), 1e-9);
}

test "a percentage is what was written, not a fraction" {
    // `50%` is fifty. What it is a percentage *of* is the property's
    // business -- `width: 50%` and `line-height: 50%` are of different
    // things -- so it cannot be resolved here and is not.
    try testing.expectEqual(@as(f64, 50), parsePercentage("50%").?.value);
    try testing.expectEqual(@as(f64, -12.5), parsePercentage("-12.5%").?.value);
    try testing.expectEqual(@as(f64, 100), (Percentage{ .value = 50 }).of(200));
    try testing.expectEqual(@as(?Percentage, null), parsePercentage("50"));
    try testing.expectEqual(@as(?Percentage, null), parsePercentage("50px"));

    const lp = parseLengthPercentage("25%").?;
    try testing.expectEqual(@as(f64, 25), lp.percentage.value);
    try testing.expectEqual(@as(f64, 50), lp.resolve(.{}, 200));
    const lpx = parseLengthPercentage("8px").?;
    try testing.expectEqual(@as(f64, 8), lpx.resolve(.{}, 200));
    try testing.expectEqual(@as(?LengthPercentage, null), parseLengthPercentage("auto"));
}

test "numbers, and the integers among them" {
    try testing.expectEqual(@as(f64, 1.5), parseNumber("1.5").?);
    try testing.expectEqual(@as(f64, -2), parseNumber("-2").?);
    try testing.expectEqual(@as(f64, 1000), parseNumber("1e3").?);
    try testing.expectEqual(@as(?f64, null), parseNumber("1px"));
    try testing.expectEqual(@as(?f64, null), parseNumber("1%"));

    // An integer is a number written without a `.` and without an exponent,
    // which is the tokenizer's flag rather than a test of the value: `1.0`
    // is not an integer where a grammar asks for one, and `1e3` is not
    // either, however whole they come out.
    try testing.expectEqual(@as(i64, 3), parseInteger("3").?);
    try testing.expectEqual(@as(i64, -3), parseInteger("-3").?);
    try testing.expectEqual(@as(?i64, null), parseInteger("3.0"));
    try testing.expectEqual(@as(?i64, null), parseInteger("3e0"));
    try testing.expectEqual(@as(?i64, null), parseInteger("3px"));
}

test "every unit in the table is one the parser knows, and the other way" {
    // The two lists are written separately -- one maps to pixels and one
    // maps to a tag -- so it is worth checking that between them they cover
    // the enum and nothing else.
    for (std.enums.values(Unit)) |unit| {
        if (unit == .px) continue;
        var buf: [16]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "1{s}", .{unit.name()});
        const parsed = parseLength(text) orelse {
            std.debug.print("\n  no parser for the unit {s}\n", .{unit.name()});
            return error.UnitNotParsed;
        };
        try testing.expectEqual(unit, parsed.unit);
    }
}

test {
    _ = angle;
    _ = calc;
    _ = color;
    _ = colorspace;
    _ = image;
    _ = position;
    _ = split;
    _ = registered;
    _ = transform;
    _ = easing;
}

test "a url comes back as the document wrote it" {
    // Undecoded and unresolved: it may be relative and it may hold escapes,
    // and turning one into something fetchable is I/O.
    try testing.expectEqualStrings("a.png", parseUrl("url(a.png)").?);
    try testing.expectEqualStrings("a.png", parseUrl("url('a.png')").?);
    try testing.expectEqualStrings("a.png", parseUrl("url(\"a.png\")").?);
    try testing.expectEqualStrings("a.png", parseUrl("  url( a.png )  ").?);
    try testing.expectEqualStrings("#g", parseUrl("url(#g)").?);
    // A data URL holds both of the characters that used to split a
    // declaration, which is the case the tokenizer was written for.
    try testing.expectEqualStrings(
        "data:image/png;base64,iVBORw0KGgo=",
        parseUrl("url(data:image/png;base64,iVBORw0KGgo=)").?,
    );
    try testing.expectEqualStrings("", parseUrl("url()").?);

    try testing.expectEqual(@as(?[]const u8, null), parseUrl("a.png"));
    try testing.expectEqual(@as(?[]const u8, null), parseUrl("url(a.png) extra"));
    try testing.expectEqual(@as(?[]const u8, null), parseUrl("notaurl(a)"));
    try testing.expectEqual(@as(?[]const u8, null), parseUrl(""));
}

test "a measure is whichever of the three the document wrote" {
    // What the box model actually takes: a consumer asking for a width
    // should not have to ask which of `10px`, `50%` and `calc(...)` it got.
    const ctx: Context = .{ .font_size = 20 };
    try testing.expectApproxEqAbs(@as(f64, 10), parseMeasure("10px").?.resolve(ctx, 400), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 200), parseMeasure("50%").?.resolve(ctx, 400), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 360), parseMeasure("calc(100% - 2em)").?.resolve(ctx, 400), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 40), parseMeasure("2em").?.resolve(ctx, 400), 1e-9);

    // A `calc()` that means nothing is not a measure, and neither is
    // anything else that is not one of the three.
    try testing.expectEqual(@as(?Measure, null), parseMeasure("calc(1px * 1px)"));
    try testing.expectEqual(@as(?Measure, null), parseMeasure("auto"));
    try testing.expectEqual(@as(?Measure, null), parseMeasure(""));
}

test "the viewport a unit is of, and the container" {
    const ctx: Context = .{
        .viewport_width = 1000,
        .viewport_height = 800,
        .viewports = .{ .small = .{ .width = 1000, .height = 600 }, .large = .{ .width = 1000, .height = 900 } },
    };
    try testing.expectApproxEqAbs(@as(f64, 8), parseLength("1vh").?.resolve(ctx), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 6), parseLength("1svh").?.resolve(ctx), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 9), parseLength("1lvh").?.resolve(ctx), 1e-9);
    // The dynamic one was not given, and is the viewport.
    try testing.expectApproxEqAbs(@as(f64, 8), parseLength("1dvh").?.resolve(ctx), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 6), parseLength("1svmin").?.resolve(ctx), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 10), parseLength("1lvmax").?.resolve(ctx), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 10), parseLength("1dvi").?.resolve(ctx), 1e-9);

    // With no container, a container unit is of the small viewport.
    try testing.expectApproxEqAbs(@as(f64, 6), parseLength("1cqh").?.resolve(ctx), 1e-9);
    var inside = ctx;
    inside.container = .{ .width = 300, .height = 200 };
    try testing.expectApproxEqAbs(@as(f64, 3), parseLength("1cqw").?.resolve(inside), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 2), parseLength("1cqb").?.resolve(inside), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 2), parseLength("1CQMIN").?.resolve(inside), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 30), parseMeasure("calc(10cqi - 0px)").?.resolve(inside, 0), 1e-9);

    try testing.expect(Unit.svw.isViewportRelative());
    try testing.expect(Unit.cqmax.isContainerRelative());
    try testing.expect(!Unit.cqw.isViewportRelative());
}
