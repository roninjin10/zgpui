// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Colors: CSS Color Level 4.
//!
//! Hex, the named colors, `transparent`, `currentcolor`, and every function
//! Color 4 defines: `rgb()`, `hsl()` and `hwb()`, which are sRGB;
//! `lab()`, `lch()`, `oklab()` and `oklch()`; and `color()` with each of its
//! predefined spaces, from `srgb-linear` to `xyz-d50`.
//!
//! ## A color keeps the space it was written in
//!
//! `oklch(70% 0.2 150)` comes back as OkLCh, at full precision, and not as
//! the nearest sRGB color. Converting on the way in would lose the colors
//! sRGB cannot show -- which is most of what `display-p3` and `oklch()` are
//! for -- and would make a gradient `in oklch` interpolate between colors
//! that had already been moved. `Absolute.to` converts when asked, and
//! `Absolute.toRgba` is the 8-bit sRGB answer for a consumer that draws in
//! nothing else.
//!
//! What is fixed as it is read is what Color 4 fixes at parsed-value time:
//! an `rgb()` channel into 0 to 255, alpha into 0 to 1, a hue into [0, 360),
//! the lightness of the four Lab-family functions into their range, and a
//! chroma at no less than zero. Everything else is kept, out of gamut or
//! not: `color(srgb 4 0 10)` is a valid color that no screen can show.
//!
//! ## `none`
//!
//! Any component of a color written in the modern syntax may be `none`, a
//! *missing* component. It reads as zero everywhere but interpolation,
//! which takes the other color's value for it instead (§4.4, §13.3); so it
//! is kept, as a null, rather than turned into the zero it usually means.
//! The legacy comma syntax does not take it.
//!
//! ## `currentcolor` is a value, not a color
//!
//! It stands for whatever the `color` property resolved to, which is not
//! known until the cascade has run and, for an inherited value, not until
//! the parent's has. So it is a tag of its own and `resolve` is what turns
//! one into an actual color, given the answer.
//!
//! Two more things wait the same way. CSS Color 5's `light-dark()` is one
//! of two colors depending on the element's color scheme, and a relative
//! color, `rgb(from currentcolor r g b / 50%)`, is made from a color that is
//! not known yet. Both are checked when they are read and kept as text, and
//! `resolveIn` reads them again given `currentcolor` and the scheme. A
//! relative color whose origin *is* known is worked out as it is read, like
//! any other.

const std = @import("std");
const testing = std.testing;

const tokenizer = @import("../tokenizer.zig");
const colorspace = @import("colorspace.zig");
const split = @import("split.zig");
const calc = @import("calc.zig");

/// Eight bits a channel and a floating-point alpha: what a color comes to
/// on an sRGB display.
///
/// Alpha is not eight bits because `rgb(0 0 0 / 0.005)` is a real thing to
/// write and rounding it to zero makes a shape vanish.
pub const Rgba = struct {
    r: u8,
    g: u8,
    b: u8,
    a: f32 = 1,

    pub const transparent: Rgba = .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    pub const black: Rgba = .{ .r = 0, .g = 0, .b = 0 };
};

/// A color space, and how its three components are read.
pub const Space = enum {
    /// Red, green and blue, 0 to 1 in gamut.
    srgb,
    srgb_linear,
    display_p3,
    display_p3_linear,
    a98_rgb,
    prophoto_rgb,
    rec2020,
    /// X, Y and Z, relative to the white point in the name.
    xyz_d50,
    xyz_d65,
    /// Lightness 0 to 100, and two axes of roughly ±125.
    lab,
    /// Lightness 0 to 100, chroma, and hue in degrees.
    lch,
    /// Lightness 0 to 1, and two axes of roughly ±0.4.
    oklab,
    /// Lightness 0 to 1, chroma, and hue in degrees.
    oklch,
    /// Hue in degrees, then saturation and lightness out of 100.
    hsl,
    /// Hue in degrees, then whiteness and blackness out of 100.
    hwb,

    /// The name CSS gives it, in `color()` or `<color-interpolation-method>`.
    pub fn cssName(self: Space) []const u8 {
        return switch (self) {
            .srgb => "srgb",
            .srgb_linear => "srgb-linear",
            .display_p3 => "display-p3",
            .display_p3_linear => "display-p3-linear",
            .a98_rgb => "a98-rgb",
            .prophoto_rgb => "prophoto-rgb",
            .rec2020 => "rec2020",
            .xyz_d50 => "xyz-d50",
            .xyz_d65 => "xyz-d65",
            .lab => "lab",
            .lch => "lch",
            .oklab => "oklab",
            .oklch => "oklch",
            .hsl => "hsl",
            .hwb => "hwb",
        };
    }

    /// Which component is a hue, for the four spaces that have one.
    pub fn hueIndex(self: Space) ?usize {
        return switch (self) {
            .hsl, .hwb => 0,
            .lch, .oklch => 2,
            else => null,
        };
    }

    /// Whether a color outside 0 to 1 in each component cannot be shown in
    /// it: the RGB spaces, which describe a display. XYZ, Lab and the rest
    /// have no edge.
    pub fn isBounded(self: Space) bool {
        return switch (self) {
            .srgb, .srgb_linear, .display_p3, .display_p3_linear, .a98_rgb, .prophoto_rgb, .rec2020 => true,
            else => false,
        };
    }
};

/// How two colors are mixed: `<color-interpolation-method>`, Color 4 §13.2.
pub const Interpolation = struct {
    space: Space,
    /// Which way round the hue goes, for the four spaces that have one.
    hue: HueMethod = .shorter,

    /// Oklab, which is what Color 4 mixes in when nothing is said.
    pub const default: Interpolation = .{ .space = .oklab };
    /// sRGB, which is what it mixes two legacy sRGB colors in instead.
    pub const legacy: Interpolation = .{ .space = .srgb };
};

/// Color 4 §13.5.
pub const HueMethod = enum { shorter, longer, increasing, decreasing };

/// A color: CSS's *absolute* color, as opposed to `currentcolor`.
pub const Absolute = struct {
    space: Space,
    /// Null for a missing component -- one written as `none`, or a hue a
    /// conversion found powerless. See the note at the top.
    components: [3]?f64,
    alpha: ?f64 = 1,
    /// Written in one of the legacy sRGB formats -- hex, a named color,
    /// `rgb()`, `hsl()` or `hwb()` -- which Color 4 §13.2 says a gradient
    /// between mixes in sRGB rather than in Oklab, for compatibility.
    legacy: bool = false,

    /// A legacy sRGB color from channels 0 to 255.
    pub fn fromRgba(c: Rgba) Absolute {
        return .{
            .space = .srgb,
            .components = .{
                @as(f64, @floatFromInt(c.r)) / 255,
                @as(f64, @floatFromInt(c.g)) / 255,
                @as(f64, @floatFromInt(c.b)) / 255,
            },
            .alpha = c.a,
            .legacy = true,
        };
    }

    /// The same color in `space`. See `colorspace.convert`.
    pub fn to(self: Absolute, space: Space) Absolute {
        return colorspace.convert(self, space);
    }

    /// The component, with a missing one read as the zero it means
    /// everywhere but interpolation.
    pub fn component(self: Absolute, i: usize) f64 {
        return self.components[i] orelse 0;
    }

    pub fn opacity(self: Absolute) f64 {
        return self.alpha orelse 0;
    }

    /// The same color brought inside what `space` can show, by CSS Color
    /// 4's gamut mapping. See `colorspace.mapToGamut`.
    pub fn toGamut(self: Absolute, space: Space) Absolute {
        return colorspace.mapToGamut(self, space);
    }

    /// The color `t` of the way from this one to `other`, mixed as
    /// `method` says. See `colorspace.mix`.
    pub fn mix(self: Absolute, other: Absolute, t: f64, method: Interpolation) Absolute {
        return colorspace.mix(self, other, t, method);
    }

    /// Whether `space` can show it as it is.
    pub fn inGamut(self: Absolute, space: Space) bool {
        return colorspace.inGamut(self, space);
    }

    /// What it comes to on an sRGB display, eight bits a channel. A color
    /// sRGB cannot show is gamut-mapped into it, not clipped: lightness
    /// and hue are held and chroma is given up, which is what Color 4 asks
    /// of every display.
    pub fn toRgba(self: Absolute) Rgba {
        const c = self.toGamut(.srgb);
        return .{
            .r = byte(c.component(0)),
            .g = byte(c.component(1)),
            .b = byte(c.component(2)),
            .a = @floatCast(std.math.clamp(self.opacity(), 0, 1)),
        };
    }
};

/// `c` as CSS writes a color back out, CSS Color 4 §16: `rgb()` or
/// `rgba()` for sRGB -- which is what `hsl()` and `hwb()` come to as well
/// -- the function of its own name for Lab, LCH, Oklab and OkLCh, and
/// `color()` for the rest. A missing component is `none`.
pub fn write(c: Absolute, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) std.mem.Allocator.Error!void {
    const space = c.space;
    if (space == .srgb or space == .hsl or space == .hwb) {
        // Channels as bytes, rounded, and within the gamut sRGB has --
        // which is what `rgb()` can say.
        const rgb = c.to(.srgb);
        const a = rgb.opacity();
        if (a == 1) {
            try out.print(gpa, "rgb({d}, {d}, {d})", .{ byte(rgb.component(0)), byte(rgb.component(1)), byte(rgb.component(2)) });
        } else {
            try out.print(gpa, "rgba({d}, {d}, {d}, {d})", .{ byte(rgb.component(0)), byte(rgb.component(1)), byte(rgb.component(2)), shortAlpha(a) });
        }
        return;
    }
    switch (space) {
        .lab, .lch, .oklab, .oklch => try out.print(gpa, "{s}(", .{space.cssName()}),
        else => try out.print(gpa, "color({s} ", .{space.cssName()}),
    }
    for (c.components, 0..) |maybe, i| {
        if (i > 0) try out.append(gpa, ' ');
        if (maybe) |v| try out.print(gpa, "{d}", .{v}) else try out.appendSlice(gpa, "none");
    }
    if (c.alpha) |a| {
        if (a != 1) try out.print(gpa, " / {d}", .{a});
    } else try out.appendSlice(gpa, " / none");
    try out.append(gpa, ')');
}

/// An alpha as CSS Color 4 §16.1.1 writes it in `rgba()`: the fewest
/// decimal places, two or three, that come back to the same eight bits.
fn shortAlpha(a: f64) f64 {
    const clamped = std.math.clamp(a, 0, 1);
    const bits = @round(clamped * 255);
    const hundredths = @round(clamped * 100) / 100;
    if (@round(hundredths * 255) == bits) return hundredths;
    return @round(clamped * 1000) / 1000;
}

fn byte(v: f64) u8 {
    if (std.math.isNan(v)) return 0;
    return @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
}

/// A color as a document wrote it.
pub const Color = union(enum) {
    absolute: Absolute,
    /// `currentcolor`: whatever `color` came out as. See above.
    current,
    /// A `color-mix()` with `currentcolor` somewhere in it, which cannot be
    /// mixed until `color` is known. One without is mixed as it is read and
    /// comes back as the `absolute` it came to.
    mix: Mix,
    /// A `light-dark()`, or a relative color made from one that is not known
    /// yet, which cannot be worked out until `currentcolor` and the color
    /// scheme are. See the note at the top.
    deferred: Deferred,

    /// The actual color, given what `color` resolved to, in a light color
    /// scheme.
    pub fn resolve(self: Color, current_color: Absolute) Absolute {
        return self.resolveIn(.{ .current = current_color });
    }

    /// The actual color, given what `color` resolved to and which color
    /// scheme the element is in.
    pub fn resolveIn(self: Color, ctx: Resolving) Absolute {
        return switch (self) {
            .absolute => |c| c,
            .current => ctx.current,
            .mix => |m| m.resolveIn(ctx),
            .deferred => |d| d.resolveIn(ctx),
        };
    }
};

/// Which of `light-dark()`'s two colors applies: CSS Color Adjust's used
/// color scheme, which `computed` works out from `color-scheme`.
pub const Scheme = enum { light, dark };

/// What a color that waits needs in order to stop waiting.
pub const Resolving = struct {
    /// What `currentcolor` means: what `color` came to.
    current: Absolute,
    scheme: Scheme = .light,
};

/// A color kept as the text of the function that makes it, which was read
/// and found good when it was parsed and is read again to resolve it.
pub const Deferred = struct {
    text: []const u8,

    pub fn resolveIn(self: Deferred, ctx: Resolving) Absolute {
        const c = parseAt(self.text, 0, ctx) orelse return ctx.current;
        return switch (c) {
            .absolute => |a| a,
            // With a context, everything is worked out as it is read.
            else => ctx.current,
        };
    }
};

/// A `color-mix()` waiting for `currentcolor`.
///
/// Kept as the text between its parentheses, which was read and found good
/// when it was parsed, and is read again to mix. The same answer the
/// gradient stops have to "any number of arguments, nested any deep, and no
/// allocator": text is fixed size however much is in it.
pub const Mix = struct {
    arguments: []const u8,

    pub fn resolve(self: Mix, current: Absolute) Absolute {
        return self.resolveIn(.{ .current = current });
    }

    pub fn resolveIn(self: Mix, ctx: Resolving) Absolute {
        const current = ctx.current;
        return switch (mixOf(self.arguments, ctx, 0)) {
            .color => |c| c,
            // Only for a `Mix` that `parse` did not make: the text of one
            // that it did has already been read.
            .needs_current, .invalid => current,
        };
    }
};

/// How deep one `color-mix()` may be inside another. Deeper is refused
/// rather than recursed into, as with `calc()`, so that no value can be
/// written that runs the stack out.
pub const max_mix_depth = 16;

/// The color `text` names, or null when it does not name one.
pub fn parse(text: []const u8) ?Color {
    return parseAt(text, 0, null);
}

/// `ctx`, where it is known, is what a `color-mix()` inside mixes
/// `currentcolor` as, and which of a `light-dark()` it takes -- so that one
/// being resolved reads each color in it once. Without it a nested mix was
/// read, and then read again to resolve it, at every level: twice the work
/// per level, which at the depth limit is sixty-five thousand times.
fn parseAt(text: []const u8, depth: usize, ctx: ?Resolving) ?Color {
    if (depth >= max_mix_depth) return null;
    var t: tokenizer.Tokenizer = .init(text);
    var tok = t.next();
    while (tok.tag == .whitespace) tok = t.next();
    const first = tok;

    // A name may be written with escapes -- `r\gb(0,0,0)` and `\72 ed` are
    // the ordinary function and the ordinary keyword, spelled the long way
    // -- so the comparison decodes rather than reading the bytes. A hash is
    // hex digits, which cannot be escaped and still be hex digits, so that
    // one is compared as it stands.
    const parsed: ?Color = switch (first.tag) {
        .hash => hex(first.value.slice(text)),
        .ident => byName(text, first.value),
        .function => if (tokenizer.eqlDecoded(text, first.value, "color-mix", .ascii))
            colorMix(text, &t, depth, ctx)
        else if (tokenizer.eqlDecoded(text, first.value, "light-dark", .ascii))
            lightDark(text, &t, depth, ctx)
        else
            fromFunction(text, &t, first.value, depth, ctx),
        else => null,
    };
    var answer = parsed orelse return null;
    // A color that has to wait is kept as the text of the whole function,
    // to be read again by `Deferred.resolveIn`.
    if (answer == .deferred) answer = .{ .deferred = .{ .text = text[first.loc.start..t.pos] } };

    // Anything after it means the value was not a color on its own, and
    // taking the first would paint the wrong thing rather than drop a
    // declaration.
    tok = t.next();
    while (tok.tag == .whitespace) tok = t.next();
    return if (tok.tag == .eof) answer else null;
}

// -- light-dark() ------------------------------------------------------------

/// `light-dark(<color>, <color>)`, with `t` just past the function token:
/// CSS Color 5 §7. The first in a light color scheme, the second in a dark
/// one. Both are read either way, so that one that is not a color makes the
/// whole value not one whichever scheme it ends up in.
fn lightDark(src: []const u8, t: *tokenizer.Tokenizer, depth: usize, ctx: ?Resolving) ?Color {
    const arguments = argumentsOf(src, t) orelse return null;
    var items: split.Items = .init(arguments);
    const light = parseAt(items.next() orelse return null, depth + 1, ctx) orelse return null;
    const dark = parseAt(items.next() orelse return null, depth + 1, ctx) orelse return null;
    if (items.next() != null) return null;
    const c = ctx orelse return .{ .deferred = undefined };
    return .{ .absolute = (if (c.scheme == .light) light else dark).resolveIn(c) };
}

/// Everything up to the parenthesis matching the one `t` is just past, and
/// `t` past that.
fn argumentsOf(src: []const u8, t: *tokenizer.Tokenizer) ?[]const u8 {
    const open = t.pos;
    var level: usize = 1;
    var close: usize = undefined;
    while (level > 0) {
        const tok = t.next();
        switch (tok.tag) {
            .eof => return null,
            .open_paren, .open_square, .open_curly, .function => level += 1,
            .close_paren, .close_square, .close_curly => level -= 1,
            else => {},
        }
        close = tok.loc.start;
    }
    return src[open..close];
}

// -- color-mix() -------------------------------------------------------------

/// `color-mix()`, with `t` just past the function token: CSS Color 5 §3.
fn colorMix(src: []const u8, t: *tokenizer.Tokenizer, depth: usize, ctx: ?Resolving) ?Color {
    if (depth >= max_mix_depth) return null;
    // Everything up to the matching parenthesis is the arguments.
    const open = t.pos;
    var level: usize = 1;
    var close: usize = undefined;
    while (level > 0) {
        const tok = t.next();
        switch (tok.tag) {
            .eof => return null,
            .open_paren, .open_square, .open_curly, .function => level += 1,
            .close_paren, .close_square, .close_curly => level -= 1,
            else => {},
        }
        close = tok.loc.start;
    }
    const arguments = src[open..close];
    return switch (mixOf(arguments, ctx, depth)) {
        .color => |c| .{ .absolute = c },
        .needs_current => .{ .mix = .{ .arguments = arguments } },
        .invalid => null,
    };
}

const Mixed = union(enum) {
    color: Absolute,
    /// Good, and holding `currentcolor`, which was not given.
    needs_current,
    invalid,
};

/// The most colors one `color-mix()` takes. The grammar has no limit; this
/// is only so that the percentages can be normalized without an allocator,
/// and a mix of more colors than this is not one anybody writes.
pub const max_mix_colors = 32;

/// `[ <color-interpolation-method> , ]? [ <color> && <percentage>? ]#`,
/// mixed if every color can be -- which is every one, when `current` is
/// given.
fn mixOf(arguments: []const u8, ctx: ?Resolving, depth: usize) Mixed {
    var items: split.Items = .init(arguments);
    var method: Interpolation = .default;
    var colors: [max_mix_colors]Color = undefined;
    var percents: [max_mix_colors]?f64 = undefined;
    var n: usize = 0;
    var first = true;
    while (items.next()) |item| {
        var buf: [4][]const u8 = undefined;
        const parts = split.collect(item, &buf) orelse return .invalid;
        if (first and parts.len > 0 and split.isKeyword(parts[0], "in")) {
            method = interpolationFrom(parts) orelse return .invalid;
            first = false;
            continue;
        }
        first = false;
        if (n == max_mix_colors) return .invalid;
        // A color and a percentage, in either order, the percentage
        // optional and never outside 0% to 100%.
        var color: ?Color = null;
        var percent: ?f64 = null;
        if (parts.len == 0 or parts.len > 2) return .invalid;
        for (parts) |part| {
            if (percent == null) if (percentageOf(part)) |p| {
                if (!(p >= 0 and p <= 100)) return .invalid;
                percent = p;
                continue;
            };
            if (color != null) return .invalid;
            color = parseAt(part, depth + 1, ctx) orelse return .invalid;
        }
        colors[n] = color orelse return .invalid;
        percents[n] = percent;
        n += 1;
    }
    if (n == 0) return .invalid;

    // Every color has been read, so the value is good; mixing it is another
    // question.
    var resolved: [max_mix_colors]Absolute = undefined;
    for (colors[0..n], 0..) |c, i| {
        resolved[i] = switch (c) {
            .absolute => |a| a,
            .current => (ctx orelse return .needs_current).current,
            // Only without a context: with one, a nested mix was mixed as it
            // was read, and so was anything else that waits.
            .mix, .deferred => return .needs_current,
        };
    }
    return .{ .color = mixColors(resolved[0..n], percents[0..n], method) };
}

/// CSS Values 5's "normalize mix percentages", with force normalization,
/// and Color 5 §3.3's pairwise mixing from the front.
fn mixColors(colors: []const Absolute, percents: []?f64, method: Interpolation) Absolute {
    // What was said, clamped to 100%; what was not said shares the rest.
    var specified: f64 = 0;
    var omitted: usize = 0;
    for (percents) |p| {
        if (p) |v| specified += v else omitted += 1;
    }
    specified = @min(specified, 100);
    var weights: [max_mix_colors]f64 = undefined;
    var total: f64 = 0;
    for (percents, 0..) |p, i| {
        weights[i] = p orelse (100 - specified) / @as(f64, @floatFromInt(omitted));
        total += weights[i];
    }
    // Whatever the weights fall short of 100% by is transparency.
    const leftover = if (total < 100) 100 - total else 0;
    if (total > 0) {
        for (weights[0..colors.len]) |*w| w.* = w.* * 100 / total;
    }

    var result = colors[0].to(method.space);
    var weight = weights[0];
    for (colors[1..], weights[1..colors.len]) |next, w| {
        const combined = weight + w;
        const progress = if (combined > 0) w / combined else 0.5;
        result = colorspace.mix(result, next, progress, method);
        weight = combined;
    }
    if (result.alpha) |a| result.alpha = a * (1 - leftover / 100);
    result.legacy = false;
    return result;
}

fn percentageOf(text: []const u8) ?f64 {
    var t: tokenizer.Tokenizer = .init(text);
    var tok = t.next();
    while (tok.tag == .whitespace) tok = t.next();
    if (tok.tag != .percentage) return null;
    const v = tok.number(text);
    tok = t.next();
    while (tok.tag == .whitespace) tok = t.next();
    return if (tok.tag == .eof) v else null;
}

/// A `<color-interpolation-method>` that is the whole of `parts`:
/// `in <space>`, and for a space with a hue, perhaps `<method> hue`.
pub fn interpolationFrom(parts: []const []const u8) ?Interpolation {
    if (parts.len < 2 or !split.isKeyword(parts[0], "in")) return null;
    var method: Interpolation = .{ .space = spaceNamed(parts[1]) orelse return null };
    switch (parts.len) {
        2 => {},
        4 => {
            if (method.space.hueIndex() == null or !split.isKeyword(parts[3], "hue")) return null;
            method.hue = split.keyword(HueMethod, parts[2]) orelse return null;
        },
        else => return null,
    }
    return method;
}

/// The space `text` names in `color()` or `<color-interpolation-method>`.
/// `xyz` is `xyz-d65`, and the only name that is not a space's own.
pub fn spaceNamed(text: []const u8) ?Space {
    if (split.isKeyword(text, "xyz")) return .xyz_d65;
    for (std.enums.values(Space)) |space| {
        if (split.isKeyword(text, space.cssName())) return space;
    }
    return null;
}

fn legacySrgb(r: f64, g: f64, b: f64, a: f64) Color {
    return .{ .absolute = .{ .space = .srgb, .components = .{ r, g, b }, .alpha = a, .legacy = true } };
}

/// `#rgb`, `#rgba`, `#rrggbb`, `#rrggbbaa`.
fn hex(digits: []const u8) ?Color {
    for (digits) |c| if (!isHex(c)) return null;
    var ch: [4]u8 = .{ 0, 0, 0, 255 };
    switch (digits.len) {
        3, 4 => for (digits, 0..) |d, i| {
            ch[i] = one(d);
        },
        6, 8 => for (0..digits.len / 2) |i| {
            ch[i] = two(digits[2 * i], digits[2 * i + 1]);
        },
        else => return null,
    }
    return legacySrgb(unit(ch[0]), unit(ch[1]), unit(ch[2]), unit(ch[3]));
}

fn unit(v: u8) f64 {
    return @as(f64, @floatFromInt(v)) / 255;
}

/// A single digit is *doubled* rather than shifted: `#f00` is `#ff0000`, not
/// `#f00000`, so that `f` reaches 255 and white is white.
fn one(c: u8) u8 {
    const v = hexValue(c);
    return v * 16 + v;
}

fn two(hi: u8, lo: u8) u8 {
    return hexValue(hi) * 16 + hexValue(lo);
}

fn hexValue(c: u8) u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        else => (c | 0x20) - 'a' + 10,
    };
}

fn isHex(c: u8) bool {
    return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
}

/// One argument of a color function, and what kind it was.
///
/// Percentages mean a different thing for every component of every
/// function, so which kind was written has to survive until the place that
/// knows. This used to be a large number added to the value -- far outside
/// every range CSS allows, so that "was it a percentage" was "is it bigger
/// than a billion". It was wrong for a *negative* percentage, which lands
/// below the marker rather than above it: `rgb(-12%, 110%, 1400%)` read
/// its first channel as the number 999999988 and painted it full rather
/// than clamping it to zero. Servo's corpus found that; nothing that tested
/// only the values a document sensibly writes would have.
const Arg = struct {
    value: f64,
    kind: Kind,

    /// An angle is only ever a hue, and is kept in degrees.
    const Kind = enum { number, percent, angle, none };

    /// Where a percentage is of `whole`, and a number is itself.
    fn of(self: Arg, whole: f64) ?f64 {
        return switch (self.kind) {
            .none => null,
            .percent => self.value * whole / 100,
            .number, .angle => self.value,
        };
    }
};

/// One turn's worth of each angle unit CSS Values §7.1 names, as degrees.
const degreesPer = @import("angle.zig").degreesPer;

const Function = enum { rgb, hsl, hwb, lab, lch, oklab, oklch, color };

const functions = [_]struct { name: []const u8, f: Function }{
    .{ .name = "rgb", .f = .rgb },
    .{ .name = "rgba", .f = .rgb },
    .{ .name = "hsl", .f = .hsl },
    .{ .name = "hsla", .f = .hsl },
    .{ .name = "hwb", .f = .hwb },
    .{ .name = "lab", .f = .lab },
    .{ .name = "lch", .f = .lch },
    .{ .name = "oklab", .f = .oklab },
    .{ .name = "oklch", .f = .oklch },
    .{ .name = "color", .f = .color },
};

/// `color()`'s predefined spaces (§10.1). `xyz` is `xyz-d65`.
const predefined = [_]struct { name: []const u8, space: Space }{
    .{ .name = "srgb", .space = .srgb },
    .{ .name = "srgb-linear", .space = .srgb_linear },
    .{ .name = "display-p3", .space = .display_p3 },
    .{ .name = "display-p3-linear", .space = .display_p3_linear },
    .{ .name = "a98-rgb", .space = .a98_rgb },
    .{ .name = "prophoto-rgb", .space = .prophoto_rgb },
    .{ .name = "rec2020", .space = .rec2020 },
    .{ .name = "xyz", .space = .xyz_d65 },
    .{ .name = "xyz-d50", .space = .xyz_d50 },
    .{ .name = "xyz-d65", .space = .xyz_d65 },
};

/// Every color function, with `t` just past the function token.
///
/// `rgb()` and `hsl()` in both the legacy comma form and the modern
/// space-with-slash one; the rest only in the modern form, which is all
/// they ever had.
///
/// Any of them may be a *relative* color, CSS Color 5 §4: `from` and an
/// origin color first, whose components -- converted into this function's
/// space -- are then named by channel keywords the components may use, on
/// their own or in a math function: `hsl(from red calc(h + 180) s l)`.
/// Components of every color may be math functions, relative or not.
fn fromFunction(
    src: []const u8,
    t: *tokenizer.Tokenizer,
    fn_name: tokenizer.Span,
    depth: usize,
    ctx: ?Resolving,
) ?Color {
    const f: Function = for (functions) |candidate| {
        if (tokenizer.eqlDecoded(src, fn_name, candidate.name, .ascii)) break candidate.f;
    } else return null;

    var tok = t.next();

    // `from <color>`, before anything else -- before `color()`'s space.
    var origin: ?Absolute = null;
    var waits = false;
    while (tok.tag == .whitespace) tok = t.next();
    if (tok.tag == .ident and tokenizer.eqlDecoded(src, tok.value, "from", .ascii)) {
        tok = t.next();
        while (tok.tag == .whitespace) tok = t.next();
        // One component value: a function and its arguments, or a token.
        const start = tok.loc.start;
        var end = tok.loc.end;
        if (tok.tag == .function) {
            _ = argumentsOf(src, t) orelse return null;
            end = t.pos;
        }
        const written = parseAt(src[start..end], depth + 1, ctx) orelse return null;
        origin = switch (written) {
            .absolute => |a| a,
            else => if (ctx) |c| written.resolveIn(c) else blk: {
                // Not known yet. The rest is still read, against a stand-in,
                // so that a value that is wrong is refused now rather than
                // when it is resolved.
                waits = true;
                break :blk Absolute.fromRgba(Rgba.black);
            },
        };
        tok = t.next();
    }

    // `color()` names its space before its components.
    var space: Space = undefined;
    if (f == .color) {
        while (tok.tag == .whitespace) tok = t.next();
        if (tok.tag != .ident) return null;
        space = for (predefined) |p| {
            if (tokenizer.eqlDecoded(src, tok.value, p.name, .ascii)) break p.space;
        } else return null;
        tok = t.next();
    }

    // The channel keywords: the origin's components in this function's
    // space, as the numbers this function's components are written in.
    var variables: [4]calc.Variable = undefined;
    const channels: []const calc.Variable = if (origin) |o|
        channelsOf(f, if (f == .color) space else spaceOf(f), o, &variables)
    else
        &.{};

    var args: [4]Arg = undefined;
    var seen: usize = 0;
    var saw_slash = false;
    var commas: usize = 0;
    while (true) {
        while (tok.tag == .whitespace) tok = t.next();
        if (tok.tag == .close_paren) break;
        if (tok.tag == .eof) return null;

        if (tok.tag == .comma) {
            commas += 1;
            tok = t.next();
            continue;
        }
        if (tok.tag == .delim and src[tok.loc.start] == '/') {
            // The alpha separator in the modern form. Everything before it
            // was a component, so this is where the count has to be right.
            if (seen != 3 or saw_slash) return null;
            saw_slash = true;
            tok = t.next();
            continue;
        }

        if (seen == 4) return null;
        args[seen] = switch (tok.tag) {
            .number => .{ .value = tok.number(src), .kind = .number },
            .percentage => .{ .value = tok.number(src), .kind = .percent },
            // A hue may be written as an angle -- `hsl(30deg, ...)` -- and
            // nothing else here may be a dimension, so the unit is turned
            // into degrees now and refused where it does not belong below.
            .dimension => blk: {
                const per = degreesPer(tok.unit.slice(src)) orelse return null;
                break :blk .{ .value = tok.number(src) * per, .kind = .angle };
            },
            .ident => blk: {
                if (tokenizer.eqlDecoded(src, tok.value, "none", .ascii)) break :blk .{ .value = 0, .kind = .none };
                for (channels) |c| {
                    if (tokenizer.eqlDecoded(src, tok.value, c.name, .ascii)) break :blk .{ .value = c.value, .kind = .number };
                }
                return null;
            },
            .function => blk: {
                const start = tok.loc.start;
                _ = argumentsOf(src, t) orelse return null;
                break :blk mathArg(src[start..t.pos], channels) orelse return null;
            },
            else => return null,
        };
        seen += 1;
        tok = t.next();
    }
    if (seen != 3 and seen != 4) return null;
    // A relative color is the modern form's alone.
    if (origin != null and commas > 0) return null;
    // A slash promises an alpha, so one has to follow it: `rgb(1 2 3 / )` is
    // not `rgb(1 2 3)` with a stray mark, it is a value that says it has an
    // alpha and does not.
    if (saw_slash and seen != 4) return null;

    // One separator or the other, used throughout: either a comma between
    // every pair of arguments, or none at all. `rgb(0, 0 0)` is neither and
    // is not a color, where reading a comma as optional noise would make
    // it one -- and would make `rgb(0,,0,0)` one too.
    const legacy_form = commas > 0;
    if (legacy_form) {
        if (commas != seen - 1 or saw_slash) return null;
        // Only the two functions that existed before the modern form.
        if (f != .rgb and f != .hsl) return null;
        // And `none` is the modern form's alone.
        for (args[0..seen]) |a| if (a.kind == .none) return null;
    } else if (seen == 4 and !saw_slash) {
        // In the modern form an alpha is introduced by the slash, always:
        // `rgb(0 0 0 0)` is four components, which is not a thing.
        return null;
    }

    const hue = hueIndex(f);
    for (args[0..seen], 0..) |a, i| {
        // An angle is a hue and nothing else, and a hue is never a
        // percentage.
        if (a.kind == .angle and hue != i) return null;
        if (a.kind == .percent and hue == i) return null;
    }

    // The legacy form is CSS Color 3's, and its `rgb()` takes three numbers
    // or three percentages -- not a mixture -- and its `hsl()` a hue and two
    // percentages. The modern form allows mixing, which is why the rule is
    // about the commas and not about the function.
    if (legacy_form) switch (f) {
        .rgb => for (args[1..3]) |a| {
            if (a.kind != args[0].kind) return null;
        },
        .hsl => if (args[1].kind != .percent or args[2].kind != .percent) return null,
        else => unreachable,
    };

    const alpha: ?f64 = if (seen == 4)
        if (args[3].of(1)) |a| std.math.clamp(a, 0, 1) else null
    else if (origin) |o|
        // A relative color left without an alpha keeps its origin's.
        o.alpha
    else
        1;

    if (waits) return .{ .deferred = undefined };

    const components = read(f, args[0..3]);
    return .{
        .absolute = .{
            .space = if (f == .color) space else spaceOf(f),
            .components = components,
            .alpha = alpha,
            // A relative color is written in the modern form whatever its
            // function, so it is not one of the legacy colors §13.2 mixes in
            // sRGB.
            .legacy = origin == null and (f == .rgb or f == .hsl or f == .hwb),
        },
    };
}

fn spaceOf(f: Function) Space {
    return switch (f) {
        .rgb => .srgb,
        .hsl => .hsl,
        .hwb => .hwb,
        .lab => .lab,
        .lch => .lch,
        .oklab => .oklab,
        .oklch => .oklch,
        // `color()` names its own.
        .color => unreachable,
    };
}

/// The channel keywords of a relative color, CSS Color 5 §4: the origin
/// converted into `space`, each component under the name the function
/// gives it and as the number that function's component is written as --
/// `r` is 0 to 255 in `rgb()` and 0 to 1 in `color(srgb ...)`. A missing
/// component is zero here.
fn channelsOf(f: Function, space: Space, origin: Absolute, out: *[4]calc.Variable) []const calc.Variable {
    const c = origin.to(space);
    const keywords: [3][]const u8 = switch (f) {
        .rgb => .{ "r", "g", "b" },
        .hsl => .{ "h", "s", "l" },
        .hwb => .{ "h", "w", "b" },
        .lab, .oklab => .{ "l", "a", "b" },
        .lch, .oklch => .{ "l", "c", "h" },
        .color => switch (space) {
            .xyz_d50, .xyz_d65 => .{ "x", "y", "z" },
            else => .{ "r", "g", "b" },
        },
    };
    const scale: f64 = if (f == .rgb) 255 else 1;
    for (keywords, 0..) |name, i| out[i] = .{ .name = name, .value = c.component(i) * scale };
    out[3] = .{ .name = "alpha", .value = c.opacity() };
    return out;
}

/// A component written as a math function, which has to come to a number,
/// a percentage or an angle that depends on nothing.
fn mathArg(text: []const u8, channels: []const calc.Variable) ?Arg {
    const c = calc.parseWith(text, channels) catch return null;
    switch (c.kind()) {
        .number => return .{ .value = c.constant() orelse return null, .kind = .number },
        .angle => return .{ .value = c.constant() orelse return null, .kind = .angle },
        // A percentage and nothing else: a length has no place in a color.
        .length => {
            if (c.has_length) return null;
            const v = c.resolve(.{}, 100);
            return .{ .value = v, .kind = .percent };
        },
    }
}

fn hueIndex(f: Function) ?usize {
    return switch (f) {
        .hsl, .hwb => 0,
        .lch, .oklch => 2,
        else => null,
    };
}

/// The three components, with each function's percentage reference ranges
/// and what Color 4 fixes at parsed-value time.
fn read(f: Function, args: []const Arg) [3]?f64 {
    return switch (f) {
        // §5.1: 100% is 255, and a channel is clamped into 0 to 255 -- then
        // kept as the fraction of it every other sRGB color is.
        .rgb => .{ channel(args[0]), channel(args[1]), channel(args[2]) },
        // §7: saturation and lightness are out of 100, and a negative
        // saturation is clamped to zero.
        .hsl => .{ hueOf(args[0]), atLeast(args[1].of(100), 0), args[2].of(100) },
        // §8: whiteness and blackness out of 100, kept as written; a sum
        // past 100% is a gray, which conversion works out.
        .hwb => .{ hueOf(args[0]), args[1].of(100), args[2].of(100) },
        // §9.3: lightness is clamped into 0 to 100, and 100% of an axis is
        // 125.
        .lab => .{ within(args[0].of(100), 0, 100), args[1].of(125), args[2].of(125) },
        // And 100% of LCH's chroma is 150, which may not be negative.
        .lch => .{ within(args[0].of(100), 0, 100), atLeast(args[1].of(150), 0), hueOf(args[2]) },
        // §9.4: Oklab's lightness is 0 to 1, and 100% of an axis is 0.4.
        .oklab => .{ within(args[0].of(1), 0, 1), args[1].of(0.4), args[2].of(0.4) },
        .oklch => .{ within(args[0].of(1), 0, 1), atLeast(args[1].of(0.4), 0), hueOf(args[2]) },
        // §10.1: 100% is 1, and nothing is clamped -- a color outside the
        // space's gamut is valid and waits to be mapped for display.
        .color => .{ args[0].of(1), args[1].of(1), args[2].of(1) },
    };
}

fn channel(a: Arg) ?f64 {
    const v = a.of(255) orelse return null;
    return std.math.clamp(v, 0, 255) / 255;
}

fn atLeast(v: ?f64, low: f64) ?f64 {
    return if (v) |x| @max(x, low) else null;
}

fn within(v: ?f64, low: f64, high: f64) ?f64 {
    return if (v) |x| std.math.clamp(x, low, high) else null;
}

/// §4.3: a hue is normalized into [0, 360), and one that is not a number
/// at all -- `calc(infinity)` -- to zero.
fn hueOf(a: Arg) ?f64 {
    const h = a.of(1) orelse return null;
    if (!std.math.isFinite(h)) return 0;
    const n = @mod(h, 360);
    return if (n >= 360) 0 else n;
}

/// The CSS named colors, and the two keywords that are not a table entry.
fn byName(src: []const u8, span: tokenizer.Span) ?Color {
    if (tokenizer.eqlDecoded(src, span, "currentcolor", .ascii)) return .current;
    if (tokenizer.eqlDecoded(src, span, "transparent", .ascii)) return legacySrgb(0, 0, 0, 0);

    // The table is keyed by the name, so a keyword written with an escape
    // has to be decoded before it can be looked up. Only then, and into a
    // buffer the longest name fits in, so the common path is a hash of the
    // bytes that are already there.
    const raw = span.slice(src);
    if (std.mem.findScalar(u8, raw, '\\') == null and
        std.mem.findScalar(u8, raw, 0) == null)
    {
        return fromTable(raw);
    }
    var buf: [longest_name]u8 = undefined;
    const decoded = tokenizer.decode(src, span, &buf) catch return null;
    return fromTable(decoded);
}

/// The longest name in the table, which is what a decoded one has to fit in.
const longest_name = blk: {
    var most: usize = 0;
    for (names.keys()) |key| most = @max(most, key.len);
    break :blk most;
};

fn fromTable(text: []const u8) ?Color {
    const rgb = names.get(text) orelse return null;
    return legacySrgb(unit(@truncate(rgb >> 16)), unit(@truncate(rgb >> 8)), unit(@truncate(rgb)), 1);
}

/// CSS Color §6.1's list, packed as `0xRRGGBB`.
const names = std.StaticStringMapWithEql(u24, std.static_string_map.eqlAsciiIgnoreCase).initComptime(.{
    .{ "aliceblue", 0xF0F8FF },            .{ "antiquewhite", 0xFAEBD7 },
    .{ "aqua", 0x00FFFF },                 .{ "aquamarine", 0x7FFFD4 },
    .{ "azure", 0xF0FFFF },                .{ "beige", 0xF5F5DC },
    .{ "bisque", 0xFFE4C4 },               .{ "black", 0x000000 },
    .{ "blanchedalmond", 0xFFEBCD },       .{ "blue", 0x0000FF },
    .{ "blueviolet", 0x8A2BE2 },           .{ "brown", 0xA52A2A },
    .{ "burlywood", 0xDEB887 },            .{ "cadetblue", 0x5F9EA0 },
    .{ "chartreuse", 0x7FFF00 },           .{ "chocolate", 0xD2691E },
    .{ "coral", 0xFF7F50 },                .{ "cornflowerblue", 0x6495ED },
    .{ "cornsilk", 0xFFF8DC },             .{ "crimson", 0xDC143C },
    .{ "cyan", 0x00FFFF },                 .{ "darkblue", 0x00008B },
    .{ "darkcyan", 0x008B8B },             .{ "darkgoldenrod", 0xB8860B },
    .{ "darkgray", 0xA9A9A9 },             .{ "darkgreen", 0x006400 },
    .{ "darkgrey", 0xA9A9A9 },             .{ "darkkhaki", 0xBDB76B },
    .{ "darkmagenta", 0x8B008B },          .{ "darkolivegreen", 0x556B2F },
    .{ "darkorange", 0xFF8C00 },           .{ "darkorchid", 0x9932CC },
    .{ "darkred", 0x8B0000 },              .{ "darksalmon", 0xE9967A },
    .{ "darkseagreen", 0x8FBC8F },         .{ "darkslateblue", 0x483D8B },
    .{ "darkslategray", 0x2F4F4F },        .{ "darkslategrey", 0x2F4F4F },
    .{ "darkturquoise", 0x00CED1 },        .{ "darkviolet", 0x9400D3 },
    .{ "deeppink", 0xFF1493 },             .{ "deepskyblue", 0x00BFFF },
    .{ "dimgray", 0x696969 },              .{ "dimgrey", 0x696969 },
    .{ "dodgerblue", 0x1E90FF },           .{ "firebrick", 0xB22222 },
    .{ "floralwhite", 0xFFFAF0 },          .{ "forestgreen", 0x228B22 },
    .{ "fuchsia", 0xFF00FF },              .{ "gainsboro", 0xDCDCDC },
    .{ "ghostwhite", 0xF8F8FF },           .{ "gold", 0xFFD700 },
    .{ "goldenrod", 0xDAA520 },            .{ "gray", 0x808080 },
    .{ "green", 0x008000 },                .{ "greenyellow", 0xADFF2F },
    .{ "grey", 0x808080 },                 .{ "honeydew", 0xF0FFF0 },
    .{ "hotpink", 0xFF69B4 },              .{ "indianred", 0xCD5C5C },
    .{ "indigo", 0x4B0082 },               .{ "ivory", 0xFFFFF0 },
    .{ "khaki", 0xF0E68C },                .{ "lavender", 0xE6E6FA },
    .{ "lavenderblush", 0xFFF0F5 },        .{ "lawngreen", 0x7CFC00 },
    .{ "lemonchiffon", 0xFFFACD },         .{ "lightblue", 0xADD8E6 },
    .{ "lightcoral", 0xF08080 },           .{ "lightcyan", 0xE0FFFF },
    .{ "lightgoldenrodyellow", 0xFAFAD2 }, .{ "lightgray", 0xD3D3D3 },
    .{ "lightgreen", 0x90EE90 },           .{ "lightgrey", 0xD3D3D3 },
    .{ "lightpink", 0xFFB6C1 },            .{ "lightsalmon", 0xFFA07A },
    .{ "lightseagreen", 0x20B2AA },        .{ "lightskyblue", 0x87CEFA },
    .{ "lightslategray", 0x778899 },       .{ "lightslategrey", 0x778899 },
    .{ "lightsteelblue", 0xB0C4DE },       .{ "lightyellow", 0xFFFFE0 },
    .{ "lime", 0x00FF00 },                 .{ "limegreen", 0x32CD32 },
    .{ "linen", 0xFAF0E6 },                .{ "magenta", 0xFF00FF },
    .{ "maroon", 0x800000 },               .{ "mediumaquamarine", 0x66CDAA },
    .{ "mediumblue", 0x0000CD },           .{ "mediumorchid", 0xBA55D3 },
    .{ "mediumpurple", 0x9370DB },         .{ "mediumseagreen", 0x3CB371 },
    .{ "mediumslateblue", 0x7B68EE },      .{ "mediumspringgreen", 0x00FA9A },
    .{ "mediumturquoise", 0x48D1CC },      .{ "mediumvioletred", 0xC71585 },
    .{ "midnightblue", 0x191970 },         .{ "mintcream", 0xF5FFFA },
    .{ "mistyrose", 0xFFE4E1 },            .{ "moccasin", 0xFFE4B5 },
    .{ "navajowhite", 0xFFDEAD },          .{ "navy", 0x000080 },
    .{ "oldlace", 0xFDF5E6 },              .{ "olive", 0x808000 },
    .{ "olivedrab", 0x6B8E23 },            .{ "orange", 0xFFA500 },
    .{ "orangered", 0xFF4500 },            .{ "orchid", 0xDA70D6 },
    .{ "palegoldenrod", 0xEEE8AA },        .{ "palegreen", 0x98FB98 },
    .{ "paleturquoise", 0xAFEEEE },        .{ "palevioletred", 0xDB7093 },
    .{ "papayawhip", 0xFFEFD5 },           .{ "peachpuff", 0xFFDAB9 },
    .{ "peru", 0xCD853F },                 .{ "pink", 0xFFC0CB },
    .{ "plum", 0xDDA0DD },                 .{ "powderblue", 0xB0E0E6 },
    .{ "purple", 0x800080 },               .{ "rebeccapurple", 0x663399 },
    .{ "red", 0xFF0000 },                  .{ "rosybrown", 0xBC8F8F },
    .{ "royalblue", 0x4169E1 },            .{ "saddlebrown", 0x8B4513 },
    .{ "salmon", 0xFA8072 },               .{ "sandybrown", 0xF4A460 },
    .{ "seagreen", 0x2E8B57 },             .{ "seashell", 0xFFF5EE },
    .{ "sienna", 0xA0522D },               .{ "silver", 0xC0C0C0 },
    .{ "skyblue", 0x87CEEB },              .{ "slateblue", 0x6A5ACD },
    .{ "slategray", 0x708090 },            .{ "slategrey", 0x708090 },
    .{ "snow", 0xFFFAFA },                 .{ "springgreen", 0x00FF7F },
    .{ "steelblue", 0x4682B4 },            .{ "tan", 0xD2B48C },
    .{ "teal", 0x008080 },                 .{ "thistle", 0xD8BFD8 },
    .{ "tomato", 0xFF6347 },               .{ "turquoise", 0x40E0D0 },
    .{ "violet", 0xEE82EE },               .{ "wheat", 0xF5DEB3 },
    .{ "white", 0xFFFFFF },                .{ "whitesmoke", 0xF5F5F5 },
    .{ "yellow", 0xFFFF00 },               .{ "yellowgreen", 0x9ACD32 },
});

// -- tests -------------------------------------------------------------------

fn expectRgba(text: []const u8, r: u8, g: u8, b: u8, a: f32) !void {
    const c = parse(text) orelse {
        std.debug.print("\n  {s} did not parse\n", .{text});
        return error.NotAColour;
    };
    testing.expectEqual(Rgba{ .r = r, .g = g, .b = b, .a = a }, c.absolute.toRgba()) catch |err| {
        std.debug.print("\n  {s}\n", .{text});
        return err;
    };
}

test "hex, in each of its four lengths" {
    // A single digit is doubled rather than shifted, so `f` reaches 255 --
    // `#f00` is `#ff0000` and not `#f00000`.
    try expectRgba("#f00", 255, 0, 0, 1);
    try expectRgba("#FF0000", 255, 0, 0, 1);
    try expectRgba("#abc", 0xaa, 0xbb, 0xcc, 1);
    try expectRgba("#123456", 0x12, 0x34, 0x56, 1);
    try expectRgba("#0000", 0, 0, 0, 0);
    try expectRgba("#ff000080", 255, 0, 0, @as(f32, 0x80) / 255);
    try expectRgba(" #f00 ", 255, 0, 0, 1);

    for ([_][]const u8{ "#", "#f", "#ff", "#fffff", "#fffffff", "#fffffffff", "#gg0000" }) |t| {
        testing.expectEqual(@as(?Color, null), parse(t)) catch |err| {
            std.debug.print("\n  {s} should not have parsed\n", .{t});
            return err;
        };
    }
}

test "the named colors, and the two keywords that are not colors" {
    try expectRgba("red", 255, 0, 0, 1);
    try expectRgba("RED", 255, 0, 0, 1);
    try expectRgba("rebeccapurple", 0x66, 0x33, 0x99, 1);
    try expectRgba("transparent", 0, 0, 0, 0);
    // Both spellings are in the list and are the same colour, which is a
    // thing the list has to carry rather than solve.
    try testing.expectEqual(parse("grey").?, parse("gray").?);
    try testing.expectEqual(parse("darkgrey").?, parse("darkgray").?);

    // `currentcolor` is not a colour. It stands for whatever `color` came
    // out as, which is not known until the cascade has run.
    try testing.expectEqual(Color.current, parse("currentcolor").?);
    try testing.expectEqual(Color.current, parse("currentColor").?);
    const red = parse("red").?.absolute;
    const black = parse("black").?.absolute;
    try testing.expectEqual(red, (Color{ .current = {} }).resolve(red));
    try testing.expectEqual(black, (Color{ .absolute = black }).resolve(red));

    try testing.expectEqual(@as(?Color, null), parse("notacolour"));
    try testing.expectEqual(@as(?Color, null), parse(""));
}

test "`rgb()` in both of its forms" {
    try expectRgba("rgb(255, 0, 0)", 255, 0, 0, 1);
    try expectRgba("rgb(255 0 0)", 255, 0, 0, 1);
    try expectRgba("rgba(255, 0, 0, 0.5)", 255, 0, 0, 0.5);
    try expectRgba("rgb(255 0 0 / 0.5)", 255, 0, 0, 0.5);
    try expectRgba("rgb(255 0 0 / 50%)", 255, 0, 0, 0.5);
    try expectRgba("RGB( 255 , 0 , 0 )", 255, 0, 0, 1);
    // Percentages are of 255, and round rather than truncate.
    try expectRgba("rgb(100%, 0%, 0%)", 255, 0, 0, 1);
    try expectRgba("rgb(50%, 50%, 50%)", 128, 128, 128, 1);
    // Out of range is clamped, which is what CSS says to do rather than
    // making the declaration invalid.
    try expectRgba("rgb(300, -20, 0)", 255, 0, 0, 1);
    try expectRgba("rgb(0 0 0 / 2)", 0, 0, 0, 1);
    try expectRgba("rgb(0 0 0 / -1)", 0, 0, 0, 0);

    for ([_][]const u8{
        "rgb(255, 0)",
        "rgb(1 2 3 4 5)",
        "rgb(255 0 0 / )",
        "rgb(1 2 / 3)",
        "rgb(1 2 3",
        "rgb(red, 0, 0)",
        "notafunction(1,2,3)",
    }) |t| {
        testing.expectEqual(@as(?Color, null), parse(t)) catch |err| {
            std.debug.print("\n  {s} should not have parsed\n", .{t});
            return err;
        };
    }
}

test "`hsl()`, including the hues that go round" {
    try expectRgba("hsl(0, 100%, 50%)", 255, 0, 0, 1);
    try expectRgba("hsl(120, 100%, 50%)", 0, 255, 0, 1);
    try expectRgba("hsl(240, 100%, 50%)", 0, 0, 255, 1);
    try expectRgba("hsl(0 0% 100%)", 255, 255, 255, 1);
    try expectRgba("hsl(0 0% 0%)", 0, 0, 0, 1);
    try expectRgba("hsl(0, 0%, 50%)", 128, 128, 128, 1);
    try expectRgba("hsla(0, 100%, 50%, 0.5)", 255, 0, 0, 0.5);
    try expectRgba("hsl(0 100% 50% / 50%)", 255, 0, 0, 0.5);
    // Hue is modulo 360 and may be written negative or past a turn.
    try expectRgba("hsl(360, 100%, 50%)", 255, 0, 0, 1);
    try expectRgba("hsl(-120, 100%, 50%)", 0, 0, 255, 1);
    try expectRgba("hsl(480, 100%, 50%)", 0, 255, 0, 1);
}

test "a color has to be the whole value" {
    // `red blue` is not a colour, and taking the first would paint the wrong
    // thing rather than drop a declaration.
    for ([_][]const u8{ "red blue", "#f00 #0f0", "red 1px", "rgb(1,2,3) x" }) |t| {
        testing.expectEqual(@as(?Color, null), parse(t)) catch |err| {
            std.debug.print("\n  {s} should not have parsed\n", .{t});
            return err;
        };
    }
}

test "every name in the list parses back to what the list says" {
    // The table is a hundred and fifty entries of hand-copied hex, which is
    // exactly the kind of thing that acquires a typo. This does not catch a
    // wrong *colour*, but it catches a malformed entry, a duplicate key and
    // a name the parser cannot reach.
    for (names.keys(), names.values()) |key, want| {
        const c = parse(key) orelse {
            std.debug.print("\n  {s} is in the table and does not parse\n", .{key});
            return error.NameNotParsed;
        };
        const rgba = c.absolute.toRgba();
        const got: u24 = (@as(u24, rgba.r) << 16) | (@as(u24, rgba.g) << 8) | rgba.b;
        try testing.expectEqual(want, got);
        try testing.expectEqual(@as(f32, 1), rgba.a);
    }
}

test "a percentage may be negative, which a sentinel could not say" {
    // This used to remember "was a percentage" by adding a billion to the
    // value, which is below the marker for a negative one -- so `-12%` came
    // back as the number 999999988 and was clamped to full rather than to
    // nothing. Servo's corpus found it; nothing that tested the values a
    // document sensibly writes would have.
    const got = parse("rgb(-12%, 110%, 1400%)").?.absolute.toRgba();
    try testing.expectEqual(@as(u8, 0), got.r);
    try testing.expectEqual(@as(u8, 255), got.g);
    try testing.expectEqual(@as(u8, 255), got.b);
}

test "one separator throughout, and one kind of channel with commas" {
    // CSS Color 3's comma form takes three numbers or three percentages and
    // not a mixture; Color 4's space form does allow one, which is why the
    // rule is about the commas rather than about the function.
    try testing.expect(parse("rgb(10%, 50%, 0)") == null);
    try testing.expect(parse("rgb(10% 50% 0)") != null);
    // A comma between every pair, or none at all.
    try testing.expect(parse("rgb(0, 0 0)") == null);
    try testing.expect(parse("rgb(0,,0,0)") == null);
    try testing.expect(parse("rgb(0,0,0,)") == null);
    // And in the space form an alpha is introduced by a slash, always.
    try testing.expect(parse("rgb(0 0 0 0)") == null);
    try testing.expect(parse("rgb(0 0 0 / 0.5)") != null);
    // `hsl()`'s saturation and lightness are percentages, with commas.
    try testing.expect(parse("hsl(120, 50, 50)") == null);
    try testing.expect(parse("hsl(120, 50%, 50%)") != null);
}

test "a hue may be written as an angle, and nothing else may" {
    const white = parse("hsl(30deg, 100%, 100%)").?.absolute.toRgba();
    try testing.expectEqual(@as(u8, 255), white.r);
    try testing.expectEqualDeep(parse("hsl(90deg, 100%, 50%)"), parse("hsl(100grad, 100%, 50%)"));
    try testing.expectEqualDeep(parse("hsl(90deg, 100%, 50%)"), parse("hsl(0.25turn, 100%, 50%)"));
    // An angle is a hue and nothing else.
    try testing.expect(parse("rgb(10deg, 0, 0)") == null);
    try testing.expect(parse("hsl(50%, 100%, 50%)") == null);
}

test "a name may be written with escapes, because every name may" {
    try testing.expectEqualDeep(parse("rgb(0, 51, 102)"), parse("r\\gb(0, 51, 102)"));
    try testing.expectEqualDeep(parse("red"), parse("\\72 ed"));
    try testing.expectEqualDeep(parse("currentcolor"), parse("current\\63 olor"));
}

fn expectIn(text: []const u8, space: Space, want: [3]?f64, alpha: ?f64) !void {
    const c = (parse(text) orelse {
        std.debug.print("\n  {s} did not parse\n", .{text});
        return error.NotAColor;
    }).absolute;
    testing.expectEqual(space, c.space) catch |err| {
        std.debug.print("\n  {s} is in {s}\n", .{ text, @tagName(c.space) });
        return err;
    };
    for (want, c.components, 0..) |w, g, i| {
        if (w == null or g == null) {
            testing.expectEqual(w, g) catch |err| {
                std.debug.print("\n  {s}: component {d}\n", .{ text, i });
                return err;
            };
            continue;
        }
        testing.expectApproxEqAbs(w.?, g.?, 1e-12) catch |err| {
            std.debug.print("\n  {s}: component {d}\n", .{ text, i });
            return err;
        };
    }
    try testing.expectEqual(alpha, c.alpha);
}

test "a color keeps the space it was written in" {
    try expectIn("lab(50% 40 -20)", .lab, .{ 50, 40, -20 }, 1);
    try expectIn("lch(50 30% 90deg / 0.5)", .lch, .{ 50, 45, 90 }, 0.5);
    try expectIn("oklab(60% 50% -0.1)", .oklab, .{ 0.6, 0.2, -0.1 }, 1);
    try expectIn("oklch(0.7 0.15 0.5turn)", .oklch, .{ 0.7, 0.15, 180 }, 1);
    try expectIn("color(display-p3 1 0.5 0)", .display_p3, .{ 1, 0.5, 0 }, 1);
    try expectIn("color(xyz 0.1 0.2 0.3)", .xyz_d65, .{ 0.1, 0.2, 0.3 }, 1);
    try expectIn("color(REC2020 50% 0 0 / 25%)", .rec2020, .{ 0.5, 0, 0 }, 0.25);
    // Outside the gamut, and kept: a valid color no screen can show.
    try expectIn("color(srgb 4 -1 10)", .srgb, .{ 4, -1, 10 }, 1);
    try expectIn("hwb(120 20% 30)", .hwb, .{ 120, 20, 30 }, 1);
    try expectIn("hsl(120 50 25%)", .hsl, .{ 120, 50, 25 }, 1);

    // The legacy sRGB formats say so, which is what decides that a gradient
    // between them mixes in sRGB. `color(srgb ...)` is not one of them.
    try testing.expect(parse("#f00").?.absolute.legacy);
    try testing.expect(parse("hwb(0 0% 0%)").?.absolute.legacy);
    try testing.expect(!parse("color(srgb 1 0 0)").?.absolute.legacy);
    try testing.expect(!parse("lab(50 0 0)").?.absolute.legacy);
}

test "what Color 4 fixes at parsed-value time, and what it keeps" {
    // Lightness into its range, and chroma at no less than zero.
    try expectIn("lab(120 0 0)", .lab, .{ 100, 0, 0 }, 1);
    try expectIn("lch(-10 -5 0)", .lch, .{ 0, 0, 0 }, 1);
    try expectIn("oklab(1.5 0 0)", .oklab, .{ 1, 0, 0 }, 1);
    try expectIn("oklch(-1 -0.1 0)", .oklch, .{ 0, 0, 0 }, 1);
    // A hue into [0, 360).
    try expectIn("lch(50 10 -90)", .lch, .{ 50, 10, 270 }, 1);
    try expectIn("hsl(720 50% 50%)", .hsl, .{ 0, 50, 50 }, 1);
    // Negative saturation to zero; lightness and HWB's parts are kept.
    try expectIn("hsl(0 -10% 150%)", .hsl, .{ 0, 0, 150 }, 1);
    try expectIn("hwb(0 80% 80%)", .hwb, .{ 0, 80, 80 }, 1);
    // Alpha into 0 to 1, everywhere.
    try expectIn("oklab(0.5 0 0 / 2)", .oklab, .{ 0.5, 0, 0 }, 1);
    try expectIn("color(srgb 0 0 0 / -50%)", .srgb, .{ 0, 0, 0 }, 0);
}

test "`none` is a missing component, and the legacy syntax has no such thing" {
    try expectIn("oklch(0.5 none 120)", .oklch, .{ 0.5, null, 120 }, 1);
    try expectIn("rgb(none 255 0 / none)", .srgb, .{ null, 1, 0 }, null);
    try expectIn("hsl(none 0% 100%)", .hsl, .{ null, 0, 100 }, 1);
    try expectIn("color(display-p3 none none 1)", .display_p3, .{ null, null, 1 }, 1);
    // It reads as zero everywhere but interpolation.
    try testing.expectEqual(Rgba{ .r = 0, .g = 255, .b = 0 }, parse("rgb(none 255 0)").?.absolute.toRgba());

    for ([_][]const u8{
        "rgb(none, 0, 0)",
        "rgba(0, 0, 0, none)",
        "hsl(none, 0%, 0%)",
        "rgb(nothing 0 0)",
    }) |t| {
        testing.expectEqual(@as(?Color, null), parse(t)) catch |err| {
            std.debug.print("\n  {s} should not have parsed\n", .{t});
            return err;
        };
    }
}

test "what is not a Color 4 color" {
    for ([_][]const u8{
        // Only `rgb()` and `hsl()` ever had commas.
        "hwb(0, 0%, 0%)",
        "lab(50, 0, 0)",
        "color(srgb, 1, 0, 0)",
        "color(srgb 1, 0, 0)",
        // A hue is a number or an angle, and only a hue is an angle.
        "lch(50 10 50%)",
        "lab(50deg 0 0)",
        "hwb(0 10deg 0%)",
        // `color()` names one of its spaces, first.
        "color(1 0 0)",
        "color(cmyk 1 0 0)",
        "color(1 0 0 srgb)",
        "color(srgb 1 0)",
        "color(srgb 1 0 0 0)",
        "color(srgb 1 0 0 /)",
        "oklch(0.5 0.1)",
        "oklch(0.5 0.1 30 0.5)",
        "oklab(0.5 0 0",
    }) |t| {
        testing.expectEqual(@as(?Color, null), parse(t)) catch |err| {
            std.debug.print("\n  {s} should not have parsed\n", .{t});
            return err;
        };
    }
}

test "toRgba converts, and clips what sRGB cannot show" {
    try testing.expectEqual(Rgba{ .r = 255, .g = 0, .b = 0 }, parse("oklch(0.62796 0.25768 29.2339)").?.absolute.toRgba());
    try testing.expectEqual(Rgba{ .r = 255, .g = 255, .b = 255 }, parse("lab(100 0 0)").?.absolute.toRgba());
    try testing.expectEqual(Rgba{ .r = 0, .g = 0, .b = 0, .a = 0.5 }, parse("color(xyz 0 0 0 / 0.5)").?.absolute.toRgba());
    // HWB past full gray is a gray: white / (white + black).
    try testing.expectEqual(Rgba{ .r = 85, .g = 85, .b = 85 }, parse("hwb(45 40% 80%)").?.absolute.toRgba());
}

fn mixed(text: []const u8) Absolute {
    return (parse(text) orelse @panic(text)).absolute;
}

fn expectComponents(want: [3]f64, got: Absolute, tolerance: anytype) !void {
    // One tolerance for all three, or one each: the spec quotes its
    // examples to different numbers of decimals component by component,
    // and half a unit in the last one quoted is what "equal" means there.
    const each: [3]f64 = if (@TypeOf(tolerance) == [3]f64) tolerance else @splat(tolerance);
    for (want, each, 0..) |w, tol, i| {
        testing.expectApproxEqAbs(w, got.component(i), tol) catch |err| {
            std.debug.print("\n  component {d}: want {d}, got {d}\n", .{ i, w, got.component(i) });
            return err;
        };
    }
}

test "color-mix() on CSS Color 5's own examples" {
    // The spec's examples convert their named colors with constants that
    // differ from Color 4's current sample code around the third decimal,
    // as Color 4's own examples do. So where an example gives the colors it
    // converted to, the mix is started from those and held to the precision
    // quoted; and where it starts from a name, to a hundredth.

    // §3.2: all of these are a 50-50 mix, lch(51.51% 52.21 325.8).
    const half = mixed("color-mix(in lch, purple 50%, plum 50%)");
    try testing.expectEqual(Space.lch, half.space);
    try expectComponents(.{ 51.51, 52.21, 325.8 }, half, [3]f64{ 0.01, 0.01, 0.05 });
    for ([_][]const u8{
        "color-mix(in lch, purple 50%, plum)",
        "color-mix(in lch, purple, plum 50%)",
        "color-mix(in lch, purple, plum)",
        "color-mix(in lch, plum, purple)",
        "color-mix(in lch, purple 80%, plum 80%)",
        "color-mix(in lch, 50% purple, plum)",
    }) |text| {
        try expectComponents(.{ half.component(0), half.component(1), half.component(2) }, mixed(text), 1e-9);
        try testing.expectEqual(@as(?f64, 1), mixed(text).alpha);
    }
    // Percentages summing short of 100% are transparency.
    try testing.expectApproxEqAbs(@as(f64, 0.6), mixed("color-mix(in lch, purple 30%, plum 30%)").alpha.?, 1e-12);

    // §3.3: 40% peru and 60% palegoldenrod in LCH.
    try expectComponents(.{ 79.7256, 40.448, 84.771 }, mixed("color-mix(in lch, lch(62.253% 54.011 63.677) 40%, lch(91.374% 31.406 98.834))"), 0.0005);
    try expectComponents(.{ 79.7256, 40.448, 84.771 }, mixed("color-mix(in lch, peru 40%, palegoldenrod)"), 0.01);
    // 65% teal and 35% olive.
    try expectComponents(.{ 49.4429, 40.4830, 162.5452 }, mixed("color-mix(in lch, lch(47.9855% 31.6903 196.4524) 65%, lch(52.1496% 56.8124 99.5746))"), 0.00005);
    try expectComponents(.{ 49.4429, 40.4830, 162.5452 }, mixed("color-mix(in lch, teal 65%, olive)"), 0.01);
    // Three colors, a third each, in Oklab: oklab(52.53% -0.0550 -0.0720).
    try expectComponents(.{ 0.5253, -0.0550, -0.0720 }, mixed("color-mix(in oklab, oklab(54.31% -0.0896 -0.0236), oklab(58.07% -0.0428 0.1191), oklab(45.20% -0.0325 -0.3115))"), 0.00005);
    try expectComponents(.{ 0.5253, -0.0550, -0.0720 }, mixed("color-mix(in oklab, teal, olive, blue)"), 0.0002);

    // Both at 0%: mixed half and half, and fully transparent. (The spec's
    // worked arithmetic for this one gives the lightness as 35.04%, which
    // is not the average of the 54.31% and 58.07% it starts from; the
    // average is what its own algorithm computes.)
    const none = mixed("color-mix(in oklch, teal 0%, olive 0%)");
    try testing.expectEqual(@as(?f64, 0), none.alpha);
    try testing.expectApproxEqAbs(@as(f64, (0.5431 + 0.5807) / 2.0), none.component(0), 0.0005);

    // Oklab is what nothing says.
    try testing.expectEqual(mixed("color-mix(in oklab, firebrick, goldenrod)"), mixed("color-mix(firebrick, goldenrod)"));
}

test "color-mix() of one color, and of colors that are not sRGB" {
    const red_lch = mixed("color-mix(in lch, red)");
    try expectComponents(.{ mixed("red").to(.lch).component(0), mixed("red").to(.lch).component(1), mixed("red").to(.lch).component(2) }, red_lch, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.5), mixed("color-mix(red 50%)").alpha.?, 1e-12);
    // Any color at all, and a hue method.
    _ = mixed("color-mix(in oklch longer hue, color(display-p3 0 1 0), oklch(0.5 0.2 30) 25%)");
    // A mix is not one of the legacy formats, so a gradient between mixes
    // is mixed in Oklab.
    try testing.expect(!mixed("color-mix(in srgb, red, blue)").legacy);
    // Nested.
    try expectComponents(.{ 0.5, 0, 0.5 }, mixed("color-mix(in srgb, color-mix(in srgb, red, blue), color-mix(in srgb, blue, red))"), 1e-12);
}

test "color-mix() with currentcolor waits for it" {
    const c = parse("color-mix(in srgb, currentcolor 50%, white)").?;
    try testing.expect(c == .mix);
    try expectComponents(.{ 0.5, 0.5, 0.5 }, c.resolve(mixed("black")), 1e-12);
    try expectComponents(.{ 1, 0.5, 0.5 }, c.resolve(mixed("red")), 1e-12);
    // However deep it is.
    const deep = parse("color-mix(in srgb, color-mix(in srgb, currentcolor, red), blue)").?;
    try testing.expect(deep == .mix);
    try expectComponents(.{ 0.25, 0, 0.5 }, deep.resolve(mixed("black")), 1e-12);
}

test "what color-mix() will not take" {
    for ([_][]const u8{
        "color-mix()",
        "color-mix(in srgb)",
        "color-mix(in srgb, )",
        "color-mix(in srgb, red,)",
        "color-mix(in srgb, red -10%)",
        "color-mix(in srgb, red 110%)",
        "color-mix(in srgb, red 10% 20%)",
        "color-mix(in srgb, 10%)",
        "color-mix(in srgb, red blue)",
        "color-mix(red, in srgb, blue)",
        "color-mix(in srgb in srgb, red)",
        "color-mix(in cmyk, red)",
        "color-mix(in srgb longer hue, red, blue)",
        "color-mix(in srgb, red, notacolor)",
        "color-mix(in srgb, red, blue",
        "color-mix(in srgb, red, blue) red",
    }) |t| {
        testing.expectEqual(@as(?Color, null), parse(t)) catch |err| {
            std.debug.print("\n  {s} should not have parsed\n", .{t});
            return err;
        };
    }

    // Nested past the limit is refused rather than recursed into.
    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    for (0..max_mix_depth + 1) |_| try w.writeAll("color-mix(in srgb, ");
    try w.writeAll("red");
    for (0..max_mix_depth + 1) |_| try w.writeAll(")");
    try testing.expectEqual(@as(?Color, null), parse(w.buffered()));
}

test "resolving a nested color-mix() reads each color once" {
    // At the depth limit, with currentcolor at the bottom. Reading each
    // level twice made this 2^16 evaluations; once, it is sixteen.
    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    for (0..max_mix_depth - 1) |_| try w.writeAll("color-mix(in srgb, red, ");
    try w.writeAll("currentcolor");
    for (0..max_mix_depth - 1) |_| try w.writeAll(")");
    const c = parse(w.buffered()).?;
    try testing.expect(c == .mix);
    // Half red at every level, so what is left of blue is 2^-15.
    const got = c.resolve(mixed("blue"));
    try testing.expectApproxEqAbs(std.math.pow(f64, 0.5, max_mix_depth - 1), got.component(2), 1e-12);
}

test "a component may be a math function" {
    try expectRgba("rgb(calc(255 / 2) 0 0)", 128, 0, 0, 1);
    try expectRgba("rgb(calc(50% + 50%) 0 0 / calc(0.25 * 2))", 255, 0, 0, 0.5);
    try expectIn("hsl(calc(90deg * 2) 50% 50%)", .hsl, .{ 180, 50, 50 }, 1);
    try expectIn("oklch(0.5 0.1 atan2(1, 1))", .oklch, .{ 0.5, 0.1, 45 }, 1);
    // What depends on a length, or on the context, has no place in one.
    try testing.expect(parse("rgb(calc(1px) 0 0)") == null);
    try testing.expect(parse("rgb(calc(1em * 0) 0 0)") == null);
    try testing.expect(parse("rgb(min(1, sign(1em)) 0 0)") == null);
}

test "a relative color reads its origin's channels" {
    // CSS Color 5 §4: each function's channels, and the shapes around them.
    try expectRgba("rgb(from red r g b)", 255, 0, 0, 1);
    try expectRgba("rgb(from #336699 b g r)", 0x99, 0x66, 0x33, 1);
    try expectRgba("rgb(from rgb(200 100 50) calc(r / 2) g b / 50%)", 100, 100, 50, 0.5);
    // The origin is converted into the function's space first.
    try expectIn("hsl(from red calc(h + 180) s l)", .hsl, .{ 180, 100, 50 }, 1);
    try expectIn("lch(from lch(50 30 90) l c calc(h + 45))", .lch, .{ 50, 30, 135 }, 1);
    try expectIn("color(from color(srgb 0.2 0.4 0.6) srgb b g r)", .srgb, .{ 0.6, 0.4, 0.2 }, 1);
    try expectIn("color(from color(xyz 0.1 0.2 0.3) xyz-d65 z y x)", .xyz_d65, .{ 0.3, 0.2, 0.1 }, 1);
    // Without an alpha, the origin's; with one, the one written.
    try expectIn("oklab(from rgb(0 0 0 / 0.25) l a b)", .oklab, .{ 0, 0, 0 }, 0.25);
    try expectIn("oklab(from rgb(0 0 0 / 0.25) l a b / alpha)", .oklab, .{ 0, 0, 0 }, 0.25);
    try expectIn("oklab(from rgb(0 0 0 / 0.25) l a b / 1)", .oklab, .{ 0, 0, 0 }, 1);
    // It is not a legacy color, whatever function wrote it.
    try testing.expect(!parse("rgb(from red r g b)").?.absolute.legacy);

    // A channel keyword is only the function's own, and only when relative.
    try testing.expect(parse("rgb(from red h s l)") == null);
    try testing.expect(parse("rgb(r g b)") == null);
    // The modern form alone.
    try testing.expect(parse("rgb(from red r, g, b)") == null);
    try testing.expect(parse("rgb(from nonsense r g b)") == null);
    try testing.expect(parse("rgb(from red r g)") == null);
}

test "a relative color made from `currentcolor` waits for it" {
    const c = parse("rgb(from currentcolor calc(r / 2) g b)").?;
    try testing.expect(c == .deferred);
    const got = c.resolve(.fromRgba(.{ .r = 200, .g = 10, .b = 20 })).toRgba();
    try testing.expectEqual(Rgba{ .r = 100, .g = 10, .b = 20 }, got);
    // And what cannot be a color is refused now, not when it is resolved.
    try testing.expect(parse("rgb(from currentcolor h s l)") == null);
    // Inside a mix, the mix waits too.
    const m = parse("color-mix(in srgb, rgb(from currentcolor r g b), white)").?;
    try testing.expect(m == .mix);
    try testing.expectEqual(Rgba{ .r = 255, .g = 128, .b = 128 }, m.resolve(.fromRgba(.{ .r = 255, .g = 0, .b = 0 })).toRgba());
}

test "`light-dark()` is one color or the other, by the scheme" {
    const c = parse("light-dark(white, #111)").?;
    try testing.expect(c == .deferred);
    const black: Absolute = .fromRgba(.black);
    try testing.expectEqual(Rgba{ .r = 255, .g = 255, .b = 255 }, c.resolveIn(.{ .current = black }).toRgba());
    try testing.expectEqual(Rgba{ .r = 0x11, .g = 0x11, .b = 0x11 }, c.resolveIn(.{ .current = black, .scheme = .dark }).toRgba());

    // Either may be `currentcolor`, a mix, or a relative color.
    const red: Absolute = .fromRgba(.{ .r = 255, .g = 0, .b = 0 });
    const cur = parse("light-dark(currentcolor, rgb(from currentcolor 0 g b))").?;
    try testing.expectEqual(Rgba{ .r = 255, .g = 0, .b = 0 }, cur.resolveIn(.{ .current = red }).toRgba());
    try testing.expectEqual(Rgba{ .r = 0, .g = 0, .b = 0 }, cur.resolveIn(.{ .current = red, .scheme = .dark }).toRgba());
    // And it may be the origin of a relative color, which then waits.
    try testing.expect(parse("rgb(from light-dark(red, blue) r g b)").? == .deferred);

    // Two colors, both colors.
    try testing.expect(parse("light-dark(white)") == null);
    try testing.expect(parse("light-dark(white, nonsense)") == null);
    try testing.expect(parse("light-dark(white, black, red)") == null);
}

test "a color written back out, as CSSOM writes one" {
    const gpa = testing.allocator;
    const cases = [_][2][]const u8{
        .{ "red", "rgb(255, 0, 0)" },
        .{ "#00ff0080", "rgba(0, 255, 0, 0.5)" },
        // Two places when they come back to the same byte, three when not.
        .{ "rgb(0 0 0 / 0.123)", "rgba(0, 0, 0, 0.12)" },
        .{ "rgb(0 0 0 / 0.125)", "rgba(0, 0, 0, 0.125)" },
        .{ "hsl(240 100% 50%)", "rgb(0, 0, 255)" },
        .{ "lab(50 20 -30)", "lab(50 20 -30)" },
        .{ "oklch(0.7 0.1 none / 0.5)", "oklch(0.7 0.1 none / 0.5)" },
        .{ "color(display-p3 1 0 0)", "color(display-p3 1 0 0)" },
    };
    for (cases) |c| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try write(parse(c[0]).?.absolute, gpa, &out);
        testing.expectEqualStrings(c[1], out.items) catch |err| {
            std.debug.print("\n  {s}\n", .{c[0]});
            return err;
        };
    }
}
