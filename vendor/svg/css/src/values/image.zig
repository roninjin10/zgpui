// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! `<image>`: CSS Images Level 4's url and gradients, and the image
//! functions this does not read.
//!
//! A gradient is the part worth typing. Its direction, its shape and where
//! its center is are a handful of values a renderer has to work out anyway,
//! and getting one of them wrong draws a picture that is only slightly
//! wrong, which is the worst kind. `image-set()`, `cross-fade()`,
//! `element()`, `image()` and `paint()` are recognized by name and handed
//! back with their arguments untouched: each is either resolution
//! negotiation, compositing, or a reference to something outside the
//! stylesheet, and none of that is this library's to decide.
//!
//! ## The stops are not a list
//!
//! A gradient may have any number of color stops, and everything else in
//! this library is a fixed-size value that allocates nothing. So the stops
//! are kept as the text they were written as, checked once while the
//! gradient is read, and read again one at a time by `Stops.iterator` --
//! which cannot fail, because the text it reads is text that has already
//! passed. A fixed array would refuse a gradient with one more stop than it
//! had room for; an allocating parse would be the first one here.
//!
//! ## Color spaces
//!
//! `in <space>` names the space a gradient's colors are mixed in, and a
//! polar one may add `shorter`, `longer`, `increasing` or `decreasing hue`.
//! A gradient that says nothing is mixed in sRGB when every stop is one of
//! the legacy sRGB formats -- hex, the named colors, `rgb()`, `hsl()`,
//! `hwb()` -- and in Oklab otherwise. CSS Images 4 names Oklab; Color 4
//! §13.2 keeps the legacy formats in sRGB, for Web compatibility, and
//! whether a stop is legacy is only known once `currentcolor` is. So
//! `Gradient.interpolation` is null where nothing was written, and
//! `Gradient.interpolationFor` answers once the current color is in hand.
//! `color.Absolute.mix` does the mixing.
//!
//! ## The `-webkit-` gradients mean something else
//!
//! The WHATWG Compatibility Standard defines `-webkit-linear-gradient()` and
//! its three siblings as aliases of the gradients in the February 2011 draft
//! of CSS Images, not of today's. There the first argument says where the
//! gradient *starts* rather than where it goes -- `top` is today's
//! `to bottom` -- an angle is counted counterclockwise from east rather than
//! clockwise from north, a corner means the literal diagonal, and a radial
//! gradient's center comes first. They are read in that grammar and turned
//! into today's values, so a consumer draws one kind of gradient; the one
//! thing today's values cannot say, the diagonal, is `Linear.diagonal`.

const std = @import("std");
const testing = std.testing;

const tokenizer = @import("../tokenizer.zig");
const values = @import("../values.zig");
const split = @import("split.zig");
const angle = @import("angle.zig");
const position = @import("position.zig");
const color = @import("color.zig");

const Angle = angle.Angle;
const Position = position.Position;
const Measure = values.Measure;
const Color = color.Color;

pub const Image = union(enum) {
    none,
    /// What `url()` names, undecoded and unresolved. See `values.parseUrl`.
    url: []const u8,
    gradient: Gradient,
    other: Other,
};

/// An image function this recognizes and does not read.
pub const Other = struct {
    /// The function, spelled as CSS spells it: `-webkit-image-set()` is an
    /// alias of `image-set()` and comes back as `image-set`.
    name: []const u8,
    /// The text between its parentheses, as written.
    arguments: []const u8,
};

pub const Gradient = struct {
    repeating: bool = false,
    shape: Shape,
    /// What `in` said, or null where it said nothing. See
    /// `interpolationFor` for what nothing means.
    interpolation: ?Interpolation = null,
    stops: Stops,

    pub const Shape = union(enum) {
        linear: Linear,
        radial: Radial,
        conic: Conic,
    };

    /// How the stops are mixed, given what `currentcolor` is.
    ///
    /// What was written, if anything was; otherwise sRGB when every stop is
    /// a legacy sRGB color and Oklab when any is not. A `currentcolor` stop
    /// is whatever `current` is, legacy or not.
    pub fn interpolationFor(self: Gradient, current: color.Absolute) Interpolation {
        if (self.interpolation) |said| return said;
        var it = self.stops.iterator();
        while (it.next()) |item| switch (item) {
            .stop => |s| if (!s.color.resolve(current).legacy) return .default,
            .hint => {},
        };
        return .legacy;
    }
};

/// How a gradient's colors are mixed: a space, and a hue method for the
/// polar ones.
pub const Interpolation = color.Interpolation;

/// Which way a linear gradient goes.
pub const Linear = union(enum) {
    /// CSS's angle: `0deg` is up and it turns clockwise. `to top`,
    /// `to right` and the other two sides are angles too, and are read as
    /// them.
    angle: Angle,
    /// `to top right` and the other three corners, which are not an angle
    /// until the box is known: the gradient runs perpendicular to the
    /// diagonal joining the *other* two corners, so that the named corner is
    /// exactly the end color.
    to_corner: Corner,
    /// A `-webkit-` gradient's corner, which is the literal diagonal from
    /// the opposite corner to this one. The same as `to_corner` in a square
    /// and a different angle in any other box.
    diagonal: Corner,

    /// `to bottom`, which is what a gradient says when it says nothing.
    pub const default: Linear = .{ .angle = .{ .degrees = 180 } };

    /// The angle, in CSS's sense, for a box this size.
    pub fn degrees(self: Linear, width: f64, height: f64) f64 {
        const to, const base = switch (self) {
            .angle => |a| return a.degrees,
            .to_corner => |c| .{ c, std.math.atan2(height, width) },
            .diagonal => |c| .{ c, std.math.atan2(width, height) },
        };
        // `base` is the angle into the top right quadrant; the other three
        // are its reflections.
        const b = base * 180 / std.math.pi;
        return switch (to.y) {
            .top => if (to.x == .right) b else 360 - b,
            .bottom => if (to.x == .right) 180 - b else 180 + b,
        };
    }
};

pub const Corner = struct {
    x: enum { left, right },
    y: enum { top, bottom },
};

pub const Radial = struct {
    shape: Shape = .ellipse,
    size: Size = .{ .extent = .{ .x = .farthest_corner, .y = .farthest_corner } },
    /// The center.
    position: Position = .center,

    pub const Shape = enum { circle, ellipse };

    /// How far the ending shape reaches, by what it reaches to.
    pub const Extent = enum { closest_side, closest_corner, farthest_side, farthest_corner };

    /// Horizontal and vertical, which for a circle are the same.
    pub const Size = union(enum) {
        extent: struct { x: Extent, y: Extent },
        /// A circle's percentage is of the box's scaled diagonal,
        /// `sqrt(w² + h²) / sqrt(2)`; an ellipse's are of the width and the
        /// height.
        radii: struct { x: Measure, y: Measure },
    };
};

pub const Conic = struct {
    /// How far round the whole gradient is turned, clockwise from up.
    from: Angle = .zero,
    position: Position = .center,
};

/// The color stops and transition hints, in order.
pub const Stops = struct {
    text: []const u8,
    kind: Kind,

    /// What a stop's position may be.
    pub const Kind = enum {
        /// A length or percentage along the gradient line.
        linear,
        /// An angle or a percentage of a turn: a conic gradient's.
        angular,
        /// A `-webkit-` gradient's: one length or percentage at most, and no
        /// hints.
        legacy,
    };

    pub fn iterator(self: Stops) Iterator {
        return .{ .items = .init(self.text), .kind = self.kind };
    }

    pub const Iterator = struct {
        items: split.Items,
        kind: Kind,
        /// The second position of a stop written with two, which is two
        /// stops of one color and comes back as them.
        second: ?Stop = null,

        pub fn next(self: *Iterator) ?Item {
            if (self.second) |s| {
                self.second = null;
                return .{ .stop = s };
            }
            const text = self.items.next() orelse return null;
            // Only ever null for a `Stops` that was not made by `parse`:
            // the text of one that was has already been read.
            return switch (parseItem(text, self.kind) orelse return null) {
                .hint => |h| .{ .hint = h },
                .stop => |s| blk: {
                    if (s.second) |p| self.second = .{ .color = s.color, .position = p };
                    break :blk .{ .stop = .{ .color = s.color, .position = s.first } };
                },
            };
        }
    };
};

pub const Item = union(enum) {
    stop: Stop,
    /// Where between the stops either side of it the color is half of
    /// each, which is otherwise the midpoint.
    hint: StopPosition,
};

pub const Stop = struct {
    color: Color,
    /// Null where the document left it to be spread evenly between the
    /// stops either side, which is CSS Images §3.5's fixup and the
    /// renderer's to do.
    position: ?StopPosition = null,
};

/// A length or a percentage for a linear or radial gradient, and an angle
/// or a percentage for a conic one.
pub const StopPosition = union(enum) {
    measure: Measure,
    angle: Angle,
};

// -- reading one -------------------------------------------------------------

/// The image `text` is, or null when it is not one this reads.
pub fn parse(text: []const u8) ?Image {
    if (split.isKeyword(text, "none")) return .none;
    if (values.parseUrl(text)) |u| return .{ .url = u };

    const f = split.function(text) orelse return null;
    for (gradients) |g| {
        if (!tokenizer.eqlDecoded(text, f.name, g.name, .ascii)) continue;
        return .{ .gradient = gradient(g, f.arguments) orelse return null };
    }
    for (others) |o| {
        if (!tokenizer.eqlDecoded(text, f.name, o.spelled, .ascii)) continue;
        return .{ .other = .{ .name = o.name, .arguments = f.arguments } };
    }
    return null;
}

const Form = struct {
    name: []const u8,
    kind: enum { linear, radial, conic },
    repeating: bool = false,
    legacy: bool = false,
};

const gradients = [_]Form{
    .{ .name = "linear-gradient", .kind = .linear },
    .{ .name = "radial-gradient", .kind = .radial },
    .{ .name = "conic-gradient", .kind = .conic },
    .{ .name = "repeating-linear-gradient", .kind = .linear, .repeating = true },
    .{ .name = "repeating-radial-gradient", .kind = .radial, .repeating = true },
    .{ .name = "repeating-conic-gradient", .kind = .conic, .repeating = true },
    .{ .name = "-webkit-linear-gradient", .kind = .linear, .legacy = true },
    .{ .name = "-webkit-radial-gradient", .kind = .radial, .legacy = true },
    .{ .name = "-webkit-repeating-linear-gradient", .kind = .linear, .repeating = true, .legacy = true },
    .{ .name = "-webkit-repeating-radial-gradient", .kind = .radial, .repeating = true, .legacy = true },
};

const others = [_]struct { spelled: []const u8, name: []const u8 }{
    .{ .spelled = "image", .name = "image" },
    .{ .spelled = "image-set", .name = "image-set" },
    // CSS Images 4, Appendix A: a parse-time alias.
    .{ .spelled = "-webkit-image-set", .name = "image-set" },
    .{ .spelled = "cross-fade", .name = "cross-fade" },
    .{ .spelled = "element", .name = "element" },
    .{ .spelled = "paint", .name = "paint" },
};

fn gradient(form: Form, arguments: []const u8) ?Gradient {
    const stop_kind: Stops.Kind = if (form.legacy) .legacy else if (form.kind == .conic) .angular else .linear;
    var g: Gradient = .{
        .repeating = form.repeating,
        .shape = switch (form.kind) {
            .linear => .{ .linear = .default },
            .radial => .{ .radial = .{} },
            .conic => .{ .conic = .{} },
        },
        .stops = undefined,
    };

    // The arguments before the stops, if there are any, are one item --
    // except a `-webkit-` radial gradient's, which may be two. An item that
    // is not one of those is the first stop.
    var items: split.Items = .init(arguments);
    var stops_from: []const u8 = arguments;
    var tried: usize = 0;
    while (tried < 2) : (tried += 1) {
        const item = items.next() orelse break;
        if (!preamble(form, item, tried, &g)) break;
        stops_from = items.rest() orelse return null; // arguments and no stops
        if (!(form.legacy and form.kind == .radial)) break;
    }

    if (!validStops(stops_from, stop_kind)) return null;
    g.stops = .{ .text = stops_from, .kind = stop_kind };
    return g;
}

/// Whether `item` is the argument before the stops that `form` takes at
/// this place, and what it said if it is.
fn preamble(form: Form, item: []const u8, place: usize, g: *Gradient) bool {
    var buf: [12][]const u8 = undefined;
    const parts = split.collect(item, &buf) orelse return false;
    if (parts.len == 0) return false;
    if (form.legacy) return switch (form.kind) {
        .linear => place == 0 and legacyLinear(parts, &g.shape.linear),
        .radial => legacyRadial(parts, place, &g.shape.radial),
        .conic => unreachable,
    };
    return switch (form.kind) {
        .linear => linear(parts, &g.shape.linear, &g.interpolation),
        .radial => radial(parts, &g.shape.radial, &g.interpolation),
        .conic => conic(parts, &g.shape.conic, &g.interpolation),
    };
}

/// `in <color space> [<hue method> hue]?`, at `parts[i]`. Nothing when it
/// is not there, and an error when it is and is not one.
fn interpolation(parts: []const []const u8, i: *usize, out: *?Interpolation) error{Refused}!void {
    if (i.* >= parts.len or !split.isKeyword(parts[i.*], "in")) return;
    if (out.* != null) return error.Refused;
    // Four parts if the fourth is `hue`, which is the only way to tell a hue
    // method from whatever follows.
    const len: usize = if (i.* + 3 < parts.len and split.isKeyword(parts[i.* + 3], "hue")) 4 else 2;
    if (i.* + len > parts.len) return error.Refused;
    out.* = color.interpolationFrom(parts[i.* .. i.* + len]) orelse return error.Refused;
    i.* += len;
}

const Side = enum { left, right, top, bottom };

/// `[ <angle> | <zero> | to <side-or-corner> ] || in <color space>`.
fn linear(parts: []const []const u8, out: *Linear, space: *?Interpolation) bool {
    var dir: ?Linear = null;
    var in: ?Interpolation = null;
    var i: usize = 0;
    interpolation(parts, &i, &in) catch return false;
    if (i < parts.len) {
        if (split.isKeyword(parts[i], "to")) {
            i += 1;
            var sides: [2]Side = undefined;
            var n: usize = 0;
            while (i < parts.len and n < 2) : (i += 1) {
                sides[n] = split.keyword(Side, parts[i]) orelse break;
                n += 1;
            }
            dir = toward(sides[0..n]) orelse return false;
        } else if (angle.parse(parts[i], .allow)) |a| {
            dir = .{ .angle = a };
            i += 1;
        }
    }
    interpolation(parts, &i, &in) catch return false;
    if (i != parts.len or (dir == null and in == null)) return false;
    out.* = dir orelse .default;
    space.* = in;
    return true;
}

/// Where `to` one or two sides goes: a side is an angle, a corner is not.
fn toward(sides: []const Side) ?Linear {
    const vertical = struct {
        fn is(s: Side) bool {
            return s == .top or s == .bottom;
        }
    }.is;
    switch (sides.len) {
        1 => return .{ .angle = .{ .degrees = switch (sides[0]) {
            .top => 0,
            .right => 90,
            .bottom => 180,
            .left => 270,
        } } },
        2 => {
            if (vertical(sides[0]) == vertical(sides[1])) return null;
            const h, const v = if (vertical(sides[0])) .{ sides[1], sides[0] } else .{ sides[0], sides[1] };
            return .{ .to_corner = corner(h, v) };
        },
        else => return null,
    }
}

fn corner(h: Side, v: Side) Corner {
    return .{
        .x = if (h == .left) .left else .right,
        .y = if (v == .top) .top else .bottom,
    };
}

/// `[ <radial-shape> || <radial-size> ]? [ at <position> ]?`, and
/// `in <color space>` before or after all of it.
fn radial(parts: []const []const u8, out: *Radial, space: *?Interpolation) bool {
    var in: ?Interpolation = null;
    var i: usize = 0;
    interpolation(parts, &i, &in) catch return false;

    // The shape and the size, in either order. The size is one or two
    // parts written together, and all extents or all radii.
    var shape: ?Radial.Shape = null;
    var size: SizeParts = .{};
    var said = false;
    while (i < parts.len and !split.isKeyword(parts[i], "at") and !split.isKeyword(parts[i], "in")) : (i += 1) {
        said = true;
        if (shape == null) if (split.keyword(Radial.Shape, parts[i])) |s| {
            shape = s;
            // Whatever size came before the shape is finished.
            if (size.n > 0) size.closed = true;
            continue;
        };
        if (!size.add(parts[i], .modern)) return false;
    }

    var at: ?Position = null;
    if (i < parts.len and split.isKeyword(parts[i], "at")) {
        said = true;
        i += 1;
        const from = i;
        while (i < parts.len and !split.isKeyword(parts[i], "in")) i += 1;
        at = position.fromParts(parts[from..i], .value) orelse return false;
    }
    interpolation(parts, &i, &in) catch return false;
    if (i != parts.len or (!said and in == null)) return false;

    out.* = size.resolve(shape) orelse return false;
    out.position = at orelse .center;
    space.* = in;
    return true;
}

/// A radial gradient's size, as it is read: up to two extents or up to two
/// radii, never a mixture.
const SizeParts = struct {
    kind: enum { none, extent, radius } = .none,
    extents: [2]Radial.Extent = undefined,
    radii: [2]Measure = undefined,
    n: usize = 0,
    /// A shape came after it, so it cannot grow any more.
    closed: bool = false,

    const Grammar = enum { modern, legacy };

    fn add(self: *SizeParts, text: []const u8, grammar: Grammar) bool {
        if (self.closed or self.n == 2) return false;
        if (extentOf(text, grammar)) |e| {
            if (self.kind == .radius) return false;
            self.kind = .extent;
            self.extents[self.n] = e;
        } else if (values.parseMeasure(text)) |r| {
            if (self.kind == .extent or !nonNegative(r)) return false;
            self.kind = .radius;
            self.radii[self.n] = r;
        } else return false;
        self.n += 1;
        return true;
    }

    /// CSS Images §3.2: a circle has one of either; an ellipse has one or
    /// two extents or two radii; and with no shape said, one radius makes a
    /// circle and anything else an ellipse.
    fn resolve(self: SizeParts, said: ?Radial.Shape) ?Radial {
        const shape: Radial.Shape = said orelse
            if (self.kind == .radius and self.n == 1) .circle else .ellipse;
        switch (shape) {
            .circle => if (self.n == 2) return null,
            .ellipse => if (self.kind == .radius and self.n == 1) return null,
        }
        const last = if (self.n > 0) self.n - 1 else 0;
        return .{ .shape = shape, .size = switch (self.kind) {
            .none => .{ .extent = .{ .x = .farthest_corner, .y = .farthest_corner } },
            .extent => .{ .extent = .{ .x = self.extents[0], .y = self.extents[last] } },
            .radius => .{ .radii = .{ .x = self.radii[0], .y = self.radii[last] } },
        } };
    }
};

fn extentOf(text: []const u8, grammar: SizeParts.Grammar) ?Radial.Extent {
    if (split.keyword(Radial.Extent, text)) |e| return e;
    if (grammar == .modern) return null;
    // The 2011 draft's other two names for two of them.
    if (split.isKeyword(text, "contain")) return .closest_side;
    if (split.isKeyword(text, "cover")) return .farthest_corner;
    return null;
}

fn nonNegative(m: Measure) bool {
    return switch (m) {
        .length => |l| l.value >= 0,
        .percentage => |p| p.value >= 0,
        // Only the box can say, and CSS clamps one that comes out negative.
        .calc => true,
    };
}

/// `[ from <angle> ]? [ at <position> ]?`, and `in <color space>` before
/// or after all of it.
fn conic(parts: []const []const u8, out: *Conic, space: *?Interpolation) bool {
    var in: ?Interpolation = null;
    var said = false;
    var i: usize = 0;
    interpolation(parts, &i, &in) catch return false;
    if (i < parts.len and split.isKeyword(parts[i], "from")) {
        if (i + 1 >= parts.len) return false;
        out.from = angle.parse(parts[i + 1], .allow) orelse return false;
        said = true;
        i += 2;
    }
    if (i < parts.len and split.isKeyword(parts[i], "at")) {
        i += 1;
        const from = i;
        while (i < parts.len and !split.isKeyword(parts[i], "in")) i += 1;
        out.position = position.fromParts(parts[from..i], .value) orelse return false;
        said = true;
    }
    interpolation(parts, &i, &in) catch return false;
    if (i != parts.len or (!said and in == null)) return false;
    space.* = in;
    return true;
}

/// A `-webkit-linear-gradient()`'s first argument: an angle counterclockwise
/// from east, or the side or corner it *starts* at.
fn legacyLinear(parts: []const []const u8, out: *Linear) bool {
    if (parts.len == 1) if (angle.parse(parts[0], .refuse)) |a| {
        // East and counterclockwise, to north and clockwise.
        out.* = .{ .angle = .{ .degrees = 90 - a.degrees } };
        return true;
    };
    var sides: [2]Side = undefined;
    if (parts.len > 2) return false;
    for (parts, 0..) |part, n| sides[n] = split.keyword(Side, part) orelse return false;
    const from = toward(sides[0..parts.len]) orelse return false;
    out.* = switch (from) {
        // It goes *away* from the side it names.
        .angle => |a| .{ .angle = .{ .degrees = @mod(a.degrees + 180, 360) } },
        // And from the corner it names to the opposite one, along the
        // diagonal.
        .to_corner => |c| .{ .diagonal = .{
            .x = if (c.x == .left) .right else .left,
            .y = if (c.y == .top) .bottom else .top,
        } },
        .diagonal => unreachable,
    };
    return true;
}

/// A `-webkit-radial-gradient()`'s first two arguments, each optional: the
/// center, and then the shape and size.
fn legacyRadial(parts: []const []const u8, place: usize, out: *Radial) bool {
    // The center can only be first, and is a `<bg-position>`.
    if (place == 0) if (position.fromParts(parts, .background)) |p| {
        out.position = p;
        return true;
    };
    // `<shape> || <size>`, or two lengths or percentages.
    var shape: ?Radial.Shape = null;
    var size: SizeParts = .{};
    for (parts) |part| {
        if (shape == null) if (split.keyword(Radial.Shape, part)) |s| {
            shape = s;
            if (size.n > 0) size.closed = true;
            continue;
        };
        if (!size.add(part, .legacy)) return false;
    }
    // Only an extent goes with a shape, and radii come in twos.
    if (size.kind == .radius and (shape != null or size.n != 2)) return false;
    if (size.kind == .extent and size.n != 1) return false;
    const got = size.resolve(shape) orelse return false;
    out.shape = got.shape;
    out.size = got.size;
    return true;
}

// -- the stops ---------------------------------------------------------------

const Parsed = union(enum) {
    stop: struct { color: Color, first: ?StopPosition, second: ?StopPosition },
    hint: StopPosition,
};

/// One comma-separated item of the stops: a color and up to two
/// positions, or a position alone, which is a hint.
fn parseItem(text: []const u8, kind: Stops.Kind) ?Parsed {
    var buf: [3][]const u8 = undefined;
    const parts = split.collect(text, &buf) orelse return null;
    if (parts.len == 0) return null;
    if (color.parse(parts[0])) |c| {
        if (parts.len == 3 and kind == .legacy) return null;
        return .{ .stop = .{
            .color = c,
            .first = if (parts.len >= 2) stopPosition(parts[1], kind) orelse return null else null,
            .second = if (parts.len == 3) stopPosition(parts[2], kind) orelse return null else null,
        } };
    }
    if (parts.len != 1 or kind == .legacy) return null;
    return .{ .hint = stopPosition(parts[0], kind) orelse return null };
}

fn stopPosition(text: []const u8, kind: Stops.Kind) ?StopPosition {
    switch (kind) {
        .linear, .legacy => return .{ .measure = values.parseMeasure(text) orelse return null },
        .angular => {
            if (angle.parse(text, .allow)) |a| return .{ .angle = a };
            const p = values.parsePercentage(text) orelse return null;
            return .{ .measure = .{ .percentage = p } };
        },
    }
}

/// CSS Images 4's `<color-stop-list>`: at least one stop, and a hint only
/// ever between two of them. A `-webkit-` gradient is the 2011 draft's, which
/// wants two stops and has no hints to speak of.
fn validStops(text: []const u8, kind: Stops.Kind) bool {
    var items: split.Items = .init(text);
    var stops: usize = 0;
    // True at the start, so that the first item cannot be a hint.
    var after_hint = true;
    while (items.next()) |item| {
        switch (parseItem(item, kind) orelse return false) {
            .hint => {
                if (after_hint) return false;
                after_hint = true;
            },
            .stop => {
                stops += 1;
                after_hint = false;
            },
        }
    }
    if (after_hint) return false; // ended on a hint, or had nothing
    return stops >= @as(usize, if (kind == .legacy) 2 else 1);
}

// -- tests -------------------------------------------------------------------

fn gradientOf(text: []const u8) !Gradient {
    const img = parse(text) orelse {
        std.debug.print("\n  `{s}` is not an image\n", .{text});
        return error.NotAnImage;
    };
    return switch (img) {
        .gradient => |g| g,
        else => error.NotAGradient,
    };
}

fn expectRefused(text: []const u8) !void {
    testing.expectEqual(@as(?Image, null), parse(text)) catch |err| {
        std.debug.print("\n  `{s}` read as an image\n", .{text});
        return err;
    };
}

/// What the stops come to, written out: `red@10%` for a stop, `@50%` for a
/// hint, `red` for a stop left to be spread.
fn expectStops(text: []const u8, want: []const u8) !void {
    const g = try gradientOf(text);
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var it = g.stops.iterator();
    var first = true;
    while (it.next()) |item| {
        if (!first) try w.writeAll(" ");
        first = false;
        const at: ?StopPosition = switch (item) {
            .stop => |s| blk: {
                const c = s.color.resolve(.fromRgba(.black)).toRgba();
                try w.print("{x:0>2}{x:0>2}{x:0>2}", .{ c.r, c.g, c.b });
                break :blk s.position;
            },
            .hint => |h| h,
        };
        if (at) |p| switch (p) {
            .angle => |a| try w.print("@{d}deg", .{a.degrees}),
            .measure => |m| switch (m) {
                .length => |l| try w.print("@{d}{s}", .{ l.value, l.unit.name() }),
                .percentage => |pc| try w.print("@{d}%", .{pc.value}),
                .calc => try w.writeAll("@calc"),
            },
        };
    }
    testing.expectEqualStrings(want, w.buffered()) catch |err| {
        std.debug.print("\n  stops of `{s}`\n", .{text});
        return err;
    };
}

test "an image is none, a url, a gradient, or a function this hands back" {
    try testing.expectEqual(Image.none, parse(" NONE ").?);
    try testing.expectEqualStrings("a.png", parse("url(a.png)").?.url);
    try testing.expectEqualStrings("a.png", parse("url( 'a.png' )").?.url);

    const set = parse("-webkit-image-set(url(a.png) 1x, url(b.png) 2x)").?.other;
    // The alias comes back under the name it is an alias of.
    try testing.expectEqualStrings("image-set", set.name);
    try testing.expectEqualStrings("url(a.png) 1x, url(b.png) 2x", set.arguments);
    try testing.expectEqualStrings("cross-fade", parse("cross-fade(url(a), url(b) 50%)").?.other.name);

    try expectRefused("");
    try expectRefused("red");
    try expectRefused("a.png");
    try expectRefused("url(a) url(b)");
    try expectRefused("nonsense(1)");
    try expectRefused("linear-gradient(red, blue");
    try expectRefused("linear-gradient(red, blue) red");
    // No `-webkit-` conic gradient was ever a thing.
    try expectRefused("-webkit-conic-gradient(red, blue)");
}

test "a linear gradient's direction" {
    try testing.expectEqual(@as(f64, 180), (try gradientOf("linear-gradient(red, blue)")).shape.linear.angle.degrees);
    try testing.expectEqual(@as(f64, 45), (try gradientOf("linear-gradient(45deg, red, blue)")).shape.linear.angle.degrees);
    try testing.expectEqual(@as(f64, 90), (try gradientOf("linear-gradient(.25turn, red, blue)")).shape.linear.angle.degrees);
    // A bare zero is an angle here, and only here.
    try testing.expectEqual(@as(f64, 0), (try gradientOf("linear-gradient(0, red, blue)")).shape.linear.angle.degrees);
    // A side is an angle.
    try testing.expectEqual(@as(f64, 270), (try gradientOf("linear-gradient(to left, red, blue)")).shape.linear.angle.degrees);
    try testing.expectEqual(@as(f64, 0), (try gradientOf("linear-gradient(to top, red, blue)")).shape.linear.angle.degrees);
    // A corner is not, until the box is known -- and then it is the one
    // perpendicular to the other diagonal, so a wide box's `to top right`
    // is steeper than 45 degrees.
    const corner_ = (try gradientOf("linear-gradient(to top right, red, blue)")).shape.linear;
    try testing.expectEqual(Corner{ .x = .right, .y = .top }, corner_.to_corner);
    try testing.expectEqual(corner_, (try gradientOf("linear-gradient(to right top, red, blue)")).shape.linear);
    try testing.expectApproxEqAbs(@as(f64, 45), corner_.degrees(100, 100), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 26.56505117707799), corner_.degrees(200, 100), 1e-9);
    const bl: Linear = .{ .to_corner = .{ .x = .left, .y = .bottom } };
    try testing.expectApproxEqAbs(@as(f64, 180 + 26.56505117707799), bl.degrees(200, 100), 1e-9);

    // `in srgb` either side of the direction, or alone.
    _ = try gradientOf("linear-gradient(in srgb, red, blue)");
    _ = try gradientOf("linear-gradient(to right in srgb, red, blue)");
    _ = try gradientOf("linear-gradient(in srgb 45deg, red, blue)");

    try expectRefused("linear-gradient(to, red, blue)");
    try expectRefused("linear-gradient(to left right, red, blue)");
    try expectRefused("linear-gradient(to top bottom, red, blue)");
    try expectRefused("linear-gradient(to top left right, red, blue)");
    try expectRefused("linear-gradient(45deg to left, red, blue)");
    try expectRefused("linear-gradient(1, red, blue)");
    try expectRefused("linear-gradient(10px, red, blue)");
    try expectRefused("linear-gradient(45deg)");
    try expectRefused("linear-gradient(45deg,)");
    try expectRefused("linear-gradient(in srgb in srgb, red, blue)");
    try expectRefused("linear-gradient(in, red, blue)");
    try expectRefused("linear-gradient(in cmyk, red, blue)");
    // A hue method only for a space with a hue.
    try expectRefused("linear-gradient(in oklab longer hue, red, blue)");
    try expectRefused("linear-gradient(in oklch sideways hue, red, blue)");
    try expectRefused("linear-gradient(in oklch longer, red, blue)");
}

test "a gradient's color space, and the default when it names none" {
    const Space = color.Space;
    const oklch = (try gradientOf("linear-gradient(in oklch longer hue, red, blue)")).interpolation.?;
    try testing.expectEqual(Space.oklch, oklch.space);
    try testing.expectEqual(color.HueMethod.longer, oklch.hue);
    try testing.expectEqual(Space.display_p3, (try gradientOf("linear-gradient(to right in display-p3, red, blue)")).interpolation.?.space);
    try testing.expectEqual(Space.xyz_d65, (try gradientOf("radial-gradient(in xyz, red, blue)")).interpolation.?.space);
    try testing.expectEqual(color.HueMethod.shorter, (try gradientOf("conic-gradient(in hsl, red, blue)")).interpolation.?.hue);

    // Nothing said: sRGB between legacy colors, Oklab as soon as one is
    // not, and `currentcolor` is whatever it resolves to.
    const legacy_red: color.Absolute = .fromRgba(.{ .r = 255, .g = 0, .b = 0 });
    const p3_red = color.parse("color(display-p3 1 0 0)").?.absolute;
    const plain = try gradientOf("linear-gradient(red, #00f, hwb(0 0% 0%))");
    try testing.expectEqual(Space.srgb, plain.interpolationFor(legacy_red).space);
    const modern = try gradientOf("linear-gradient(red, oklch(0.5 0.1 200))");
    try testing.expectEqual(Space.oklab, modern.interpolationFor(legacy_red).space);
    const current = try gradientOf("linear-gradient(red, currentcolor)");
    try testing.expectEqual(Space.srgb, current.interpolationFor(legacy_red).space);
    try testing.expectEqual(Space.oklab, current.interpolationFor(p3_red).space);
    // What was written wins.
    const said = try gradientOf("linear-gradient(in srgb-linear, oklch(0.5 0.1 200), red)");
    try testing.expectEqual(Space.srgb_linear, said.interpolationFor(p3_red).space);
}

test "the stops come back one at a time, double positions as two" {
    try expectStops("linear-gradient(red, blue)", "ff0000 0000ff");
    try expectStops("linear-gradient(red 10%, 30%, blue 2em)", "ff0000@10% @30% 0000ff@2em");
    // Two positions are two stops of one color.
    try expectStops("linear-gradient(red 10% 20%, blue)", "ff0000@10% ff0000@20% 0000ff");
    try expectStops("linear-gradient(to right, rgb(0 128 0) calc(10px + 5%), #00f)", "008000@calc 0000ff");
    // Images 4 allows a single stop, which is a solid color.
    try expectStops("linear-gradient(red)", "ff0000");
    try expectStops("linear-gradient(45deg, currentcolor, red)", "000000 ff0000");
    // A stop in any color space Color 4 has, which is the stop's to carry
    // and the renderer's to mix.
    try expectStops("linear-gradient(oklch(0.628 0.2577 29.23), color(display-p3 0 0 1))", "ff0000 0000ff");

    for ([_][]const u8{
        "linear-gradient()",
        "linear-gradient(45deg, )",
        "linear-gradient(red,)",
        "linear-gradient(red,,blue)",
        "linear-gradient(10%, red, blue)",
        "linear-gradient(red, blue, 10%)",
        "linear-gradient(red, 10%, 20%, blue)",
        "linear-gradient(red 1% 2% 3%, blue)",
        "linear-gradient(red 10deg, blue)",
        "linear-gradient(10% red, blue)",
    }) |text| try expectRefused(text);
}

test "a radial gradient's shape, size and center" {
    const plain = (try gradientOf("radial-gradient(red, blue)")).shape.radial;
    try testing.expectEqual(Radial.Shape.ellipse, plain.shape);
    try testing.expectEqual(Radial.Extent.farthest_corner, plain.size.extent.x);

    const circle = (try gradientOf("radial-gradient(circle, red, blue)")).shape.radial;
    try testing.expectEqual(Radial.Shape.circle, circle.shape);
    try testing.expectEqual(Radial.Extent.farthest_corner, circle.size.extent.y);

    // One length alone is a circle; two are an ellipse.
    const one = (try gradientOf("radial-gradient(10px, red, blue)")).shape.radial;
    try testing.expectEqual(Radial.Shape.circle, one.shape);
    try testing.expectEqual(@as(f64, 10), one.size.radii.y.length.value);
    const two = (try gradientOf("radial-gradient(10px 20%, red, blue)")).shape.radial;
    try testing.expectEqual(Radial.Shape.ellipse, two.shape);
    try testing.expectEqual(@as(f64, 20), two.size.radii.y.percentage.value);

    // Shape and size either way round, and a position after.
    const both = (try gradientOf("radial-gradient(closest-side circle at right 10px top 5px, red, blue)")).shape.radial;
    try testing.expectEqual(Radial.Shape.circle, both.shape);
    try testing.expectEqual(Radial.Extent.closest_side, both.size.extent.x);
    const at = both.position.resolve(.{}, 200, 100);
    try testing.expectEqual(@as(f64, 190), at.x);
    try testing.expectEqual(@as(f64, 5), at.y);

    // Images 4: two extents, horizontal and vertical, for an ellipse.
    const extents = (try gradientOf("radial-gradient(ellipse closest-side farthest-side, red, blue)")).shape.radial;
    try testing.expectEqual(Radial.Extent.farthest_side, extents.size.extent.y);

    _ = try gradientOf("radial-gradient(at left, red, blue)");
    _ = try gradientOf("radial-gradient(in srgb circle, red, blue)");
    _ = try gradientOf("radial-gradient(circle at center in srgb, red, blue)");
    try testing.expect((try gradientOf("repeating-radial-gradient(red, blue 10px)")).repeating);

    for ([_][]const u8{
        "radial-gradient(circle 10px 20px, red, blue)",
        "radial-gradient(ellipse 10px, red, blue)",
        "radial-gradient(circle closest-side farthest-side, red, blue)",
        "radial-gradient(closest-side 10px, red, blue)",
        "radial-gradient(10px circle 20px, red, blue)",
        "radial-gradient(circle circle, red, blue)",
        "radial-gradient(-10px, red, blue)",
        "radial-gradient(1px 2px 3px, red, blue)",
        "radial-gradient(at, red, blue)",
        "radial-gradient(at right 10px top, red, blue)",
        "radial-gradient(at left circle, red, blue)",
        "radial-gradient(square, red, blue)",
    }) |text| try expectRefused(text);
}

test "a conic gradient turns, and its stops are angles" {
    const g = try gradientOf("conic-gradient(from 90deg at 25% 75%, red, blue 0.5turn, green)");
    try testing.expectEqual(@as(f64, 90), g.shape.conic.from.degrees);
    try testing.expectEqual(@as(f64, 50), g.shape.conic.position.resolve(.{}, 200, 100).x);
    try testing.expectEqual(Stops.Kind.angular, g.stops.kind);
    try expectStops("conic-gradient(red 0, 45deg, blue 50% 75%)", "ff0000@0deg @45deg 0000ff@50% 0000ff@75%");
    try expectStops("conic-gradient(from 0 in srgb, red, blue)", "ff0000 0000ff");
    try testing.expect((try gradientOf("repeating-conic-gradient(red 0 10deg, blue 10deg 20deg)")).repeating);

    try expectRefused("conic-gradient(red 10px, blue)");
    try expectRefused("conic-gradient(from, red, blue)");
    try expectRefused("conic-gradient(from 10px, red, blue)");
    try expectRefused("conic-gradient(at center from 90deg, red, blue)");
}

test "a `-webkit-` gradient is read in the 2011 grammar and turned into today's" {
    // The first argument is where it *starts*.
    try testing.expectEqual(@as(f64, 180), (try gradientOf("-webkit-linear-gradient(top, red, blue)")).shape.linear.angle.degrees);
    try testing.expectEqual(@as(f64, 90), (try gradientOf("-webkit-linear-gradient(left, red, blue)")).shape.linear.angle.degrees);
    try testing.expectEqual(@as(f64, 180), (try gradientOf("-webkit-linear-gradient(red, blue)")).shape.linear.angle.degrees);
    // And an angle is counterclockwise from east: 0deg points right.
    try testing.expectEqual(@as(f64, 90), (try gradientOf("-webkit-linear-gradient(0deg, red, blue)")).shape.linear.angle.degrees);
    try testing.expectEqual(@as(f64, 0), (try gradientOf("-webkit-linear-gradient(90deg, red, blue)")).shape.linear.angle.degrees);
    // A corner is the diagonal to the opposite one: the same angle as
    // today's in a square and a different one elsewhere.
    const from = (try gradientOf("-webkit-linear-gradient(top left, red, blue)")).shape.linear;
    try testing.expectEqual(Corner{ .x = .right, .y = .bottom }, from.diagonal);
    const today: Linear = .{ .to_corner = from.diagonal };
    try testing.expectApproxEqAbs(today.degrees(100, 100), from.degrees(100, 100), 1e-9);
    try testing.expect(@abs(today.degrees(200, 100) - from.degrees(200, 100)) > 1);
    try testing.expect((try gradientOf("-webkit-repeating-linear-gradient(top, red, blue 10px)")).repeating);

    // A radial one's center comes first, then its shape and size, each
    // optional, and `contain` and `cover` are two of the extents.
    const r = (try gradientOf("-webkit-radial-gradient(10px 20px, circle contain, red, blue)")).shape.radial;
    try testing.expectEqual(@as(f64, 10), r.position.resolve(.{}, 200, 100).x);
    try testing.expectEqual(Radial.Shape.circle, r.shape);
    try testing.expectEqual(Radial.Extent.closest_side, r.size.extent.x);
    const cover = (try gradientOf("-webkit-radial-gradient(cover, red, blue)")).shape.radial;
    try testing.expectEqual(Radial.Shape.ellipse, cover.shape);
    try testing.expectEqual(Radial.Extent.farthest_corner, cover.size.extent.x);
    const radii = (try gradientOf("-webkit-radial-gradient(center, 10px 20px, red, blue)")).shape.radial;
    try testing.expectEqual(@as(f64, 20), radii.size.radii.y.length.value);

    for ([_][]const u8{
        // Today's syntax is not the old one.
        "-webkit-linear-gradient(to right, red, blue)",
        "-webkit-linear-gradient(0, red, blue)",
        // Two stops at least, one position each, and no hints.
        "-webkit-linear-gradient(red)",
        "-webkit-linear-gradient(red 10% 20%, blue)",
        "-webkit-linear-gradient(red, 50%, blue)",
        "-webkit-radial-gradient(circle 10px, red, blue)",
        "-webkit-radial-gradient(10px, red, blue, green)x",
        "-webkit-radial-gradient(center, center, red, blue)",
    }) |text| try expectRefused(text);
}
