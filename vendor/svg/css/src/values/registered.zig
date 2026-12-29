// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Whether a value fits a registered custom property's syntax.
//!
//! The grammar of a syntax string is `syntax.zig`'s; this is the other half,
//! and it lives in the values layer because it is values that it reads:
//! `<length>` accepts exactly what `values.parseLength`, and a math function
//! coming to a length, do.

const std = @import("std");
const testing = std.testing;

const Allocator = std.mem.Allocator;

const tokenizer = @import("../tokenizer.zig");
const color = @import("color.zig");
const angle = @import("angle.zig");
const values = @import("../values.zig");
const split = @import("split.zig");
const syntax = @import("../syntax.zig");

const Component = syntax.Component;
const Type = syntax.Type;
const isReserved = syntax.isReserved;

/// What a registered custom property's value is computed against: what a
/// relative length needs, and what `currentcolor` and `light-dark()` mean
/// on the element.
pub const Context = struct {
    lengths: values.Context = .{},
    color: color.Resolving = .{ .current = .fromRgba(.black) },
};

/// The computed value of `value`, which `s` accepts, written into `out`:
/// CSS Properties and Values §2.4.
///
/// Each item is computed as the type the syntax matched it as: a length
/// is absolute pixels, an angle degrees, a time seconds, a resolution
/// `dppx`, a number and an integer are worked out -- an integer rounded --
/// a percentage is a percentage, and a color is the color it comes to,
/// written as CSSOM writes one, with `currentcolor` kept as the keyword it
/// is. A length-percentage is pixels or a percentage, and a sum of both is
/// left as written. Identifiers, strings, urls, images, transforms and
/// anything under `*` are as written. A list is computed an item at a time
/// and joined again as it was separated.
pub fn compute(gpa: Allocator, s: *const syntax.Syntax, value: []const u8, ctx: Context, out: *std.ArrayList(u8)) Allocator.Error!void {
    const text = std.mem.trim(u8, value, " \t\r\n\x0c");
    if (!s.universal) {
        for (s.alternatives()) |c| {
            if (!componentAccepts(c, text)) continue;
            switch (c.multiplier) {
                .one => try computeOne(gpa, c, text, ctx, out),
                .space => {
                    var parts: split.Parts = .init(text);
                    var first = true;
                    while (parts.next()) |part| {
                        if (!first) try out.append(gpa, ' ');
                        first = false;
                        try computeOne(gpa, c, part, ctx, out);
                    }
                },
                .comma => {
                    var items: split.Items = .init(text);
                    var first = true;
                    while (items.next()) |item| {
                        if (!first) try out.appendSlice(gpa, ", ");
                        first = false;
                        try computeOne(gpa, c, std.mem.trim(u8, item, " \t\r\n\x0c"), ctx, out);
                    }
                },
            }
            return;
        }
    }
    try out.appendSlice(gpa, text);
}

fn computeOne(gpa: Allocator, c: Component, text: []const u8, ctx: Context, out: *std.ArrayList(u8)) Allocator.Error!void {
    const t = switch (c.kind) {
        .ident => return out.appendSlice(gpa, text),
        .type => |t| t,
    };
    const l = ctx.lengths;
    switch (t) {
        .length => if (lengthPx(text, l)) |px| return out.print(gpa, "{d}px", .{px}),
        .length_percentage => {
            if (values.parsePercentage(text)) |p| return out.print(gpa, "{d}%", .{p.value});
            if (lengthPx(text, l)) |px| return out.print(gpa, "{d}px", .{px});
            if (mathOf(text)) |m| {
                if (!m.has_length) return out.print(gpa, "{d}%", .{m.resolve(l, 100)});
            }
        },
        .percentage => {
            if (values.parsePercentage(text)) |p| return out.print(gpa, "{d}%", .{p.value});
            if (mathOf(text)) |m| return out.print(gpa, "{d}%", .{m.resolve(l, 100)});
        },
        .number => if (numberOf(text, l)) |n| return out.print(gpa, "{d}", .{n}),
        // CSS rounds an integer halfway towards positive infinity.
        .integer => if (numberOf(text, l)) |n| return out.print(gpa, "{d}", .{@floor(n + 0.5)}),
        .angle => {
            if (angle.parse(text, .refuse)) |a| return out.print(gpa, "{d}deg", .{a.degrees});
        },
        .time => if (values.parseTime(text)) |secs| return out.print(gpa, "{d}s", .{secs}),
        .resolution => if (dppx(text)) |d| return out.print(gpa, "{d}dppx", .{d}),
        .color => if (values.parseColor(text)) |col| {
            if (col == .current) return out.appendSlice(gpa, "currentcolor");
            return color.write(col.resolveIn(ctx.color), gpa, out);
        },
        else => {},
    }
    // What is computed as written, or what could not be worked out.
    try out.appendSlice(gpa, text);
}

fn mathOf(text: []const u8) ?values.Calc {
    if (!values.calc.looksLikeCalc(text)) return null;
    return values.parseCalc(text) catch null;
}

fn lengthPx(text: []const u8, ctx: values.Context) ?f64 {
    if (values.parseLength(text)) |len| return len.resolve(ctx);
    const m = mathOf(text) orelse return null;
    if (m.kind() != .length or m.has_percentage) return null;
    return m.resolve(ctx, 0);
}

fn numberOf(text: []const u8, ctx: values.Context) ?f64 {
    if (values.parseNumber(text)) |n| return n;
    const m = mathOf(text) orelse return null;
    if (!m.isNumber()) return null;
    return m.resolve(ctx, 0);
}

fn dppx(text: []const u8) ?f64 {
    var t: tokenizer.Tokenizer = .init(text);
    const tok = t.next();
    if (tok.tag != .dimension) return null;
    const unit = tok.unit.slice(text);
    const v = tok.number(text);
    if (std.ascii.eqlIgnoreCase(unit, "dppx") or std.ascii.eqlIgnoreCase(unit, "x")) return v;
    if (std.ascii.eqlIgnoreCase(unit, "dpi")) return v / 96;
    if (std.ascii.eqlIgnoreCase(unit, "dpcm")) return v / (96.0 / 2.54);
    return null;
}

/// Whether `value` is one of the values `s` describes.
pub fn accepts(s: *const syntax.Syntax, value: []const u8) bool {
    if (s.universal) return true;
    const text = std.mem.trim(u8, value, " \t\r\n\x0c");
    if (text.len == 0) return false;
    for (s.alternatives()) |c| {
        if (componentAccepts(c, text)) return true;
    }
    return false;
}

fn componentAccepts(c: Component, text: []const u8) bool {
    switch (c.multiplier) {
        .one => return one(c, text),
        .space => {
            var parts: split.Parts = .init(text);
            var n: usize = 0;
            while (parts.next()) |part| : (n += 1) {
                if (!one(c, part)) return false;
            }
            return n > 0;
        },
        .comma => {
            var items: split.Items = .init(text);
            while (items.next()) |item| {
                const trimmed = std.mem.trim(u8, item, " \t\r\n\x0c");
                if (trimmed.len == 0 or !one(c, trimmed)) return false;
            }
            return true;
        },
    }
}

fn one(c: Component, text: []const u8) bool {
    return switch (c.kind) {
        .ident => |want| if (sole(text)) |tok|
            tok.tag == .ident and std.mem.eql(u8, tok.value.slice(text), want)
        else
            false,
        .type => |t| typed(t, text),
    };
}

fn typed(t: Type, text: []const u8) bool {
    return switch (t) {
        .length => values.parseLength(text) != null or math(text, .length, .no_percentage),
        .number => values.parseNumber(text) != null or math(text, .number, .either),
        .integer => values.parseInteger(text) != null or math(text, .number, .either),
        .percentage => values.parsePercentage(text) != null or math(text, .length, .only_percentage),
        .length_percentage => values.parseMeasure(text) != null,
        .angle => values.parseAngle(text, .refuse) != null,
        .color => values.parseColor(text) != null,
        .image => if (values.parseImage(text)) |img| img != .none else false,
        .url => values.parseUrl(text) != null,
        .string => if (sole(text)) |tok| tok.tag == .string else false,
        .custom_ident => if (sole(text)) |tok|
            tok.tag == .ident and !isReserved(tok.value.slice(text))
        else
            false,
        .time => dimension(text, &.{ "s", "ms" }),
        .resolution => dimension(text, &.{ "dpi", "dpcm", "dppx", "x" }),
        .transform_function => transformFunction(text),
        .transform_list => blk: {
            var parts: split.Parts = .init(text);
            var n: usize = 0;
            while (parts.next()) |part| : (n += 1) {
                if (!transformFunction(part)) break :blk false;
            }
            break :blk n > 0;
        },
    };
}

const Percent = enum { no_percentage, only_percentage, either };

/// A math function coming to `kind`, with or without a percentage in it.
fn math(text: []const u8, kind: values.calc.Type, percent: Percent) bool {
    if (!values.calc.looksLikeCalc(text)) return false;
    const c = values.parseCalc(text) catch return false;
    if (c.kind() != kind) return false;
    return switch (percent) {
        .either => true,
        .no_percentage => !c.has_percentage,
        .only_percentage => c.has_percentage and !c.has_length,
    };
}

fn dimension(text: []const u8, units: []const []const u8) bool {
    const tok = sole(text) orelse return false;
    if (tok.tag != .dimension) return false;
    for (units) |u| if (std.ascii.eqlIgnoreCase(tok.unit.slice(text), u)) return true;
    return false;
}

fn transformFunction(text: []const u8) bool {
    const names = [_][]const u8{
        "matrix",     "matrix3d", "translate",   "translate3d", "translatex", "translatey",
        "translatez", "scale",    "scale3d",     "scalex",      "scaley",     "scalez",
        "rotate",     "rotate3d", "rotatex",     "rotatey",     "rotatez",    "skew",
        "skewx",      "skewy",    "perspective",
    };
    const tok = sole(text) orelse return false;
    if (tok.tag != .function) return false;
    for (names) |n| if (std.ascii.eqlIgnoreCase(tok.value.slice(text), n)) return true;
    return false;
}

/// The one component value `text` is -- a token, or a function and its
/// arguments -- or null when it is none or several.
fn sole(text: []const u8) ?tokenizer.Token {
    var t: tokenizer.Tokenizer = .init(text);
    var tok = t.next();
    while (tok.tag == .whitespace) tok = t.next();
    const first = tok;
    if (first.tag == .eof) return null;
    if (first.tag == .function) {
        var depth: usize = 1;
        while (depth > 0) {
            tok = t.next();
            switch (tok.tag) {
                .eof => return null,
                .open_paren, .open_square, .open_curly, .function => depth += 1,
                .close_paren, .close_square, .close_curly => depth -= 1,
                else => {},
            }
        }
    }
    tok = t.next();
    while (tok.tag == .whitespace) tok = t.next();
    return if (tok.tag == .eof) first else null;
}

// -- tests -------------------------------------------------------------------

fn expectAccepts(text_of_syntax: []const u8, yes: []const []const u8, no: []const []const u8) !void {
    const s = syntax.parse(text_of_syntax) orelse {
        std.debug.print("\n  {s} is not a syntax\n", .{text_of_syntax});
        return error.TestUnexpectedResult;
    };
    for (yes) |v| testing.expect(accepts(&s, v)) catch |err| {
        std.debug.print("\n  {s} should accept `{s}`\n", .{ text_of_syntax, v });
        return err;
    };
    for (no) |v| testing.expect(!accepts(&s, v)) catch |err| {
        std.debug.print("\n  {s} should not accept `{s}`\n", .{ text_of_syntax, v });
        return err;
    };
}

test "a syntax string names what a registered property may hold" {
    try expectAccepts("*", &.{ "anything", "1px red", "{ a }" }, &.{});
    try expectAccepts("<length>", &.{ "10px", "0", "2em", "calc(1em + 2px)", "min(1vw, 3px)" }, &.{ "10%", "red", "1px 2px", "calc(50% + 1px)", "" });
    try expectAccepts("<length-percentage>", &.{ "10px", "50%", "calc(50% - 1em)" }, &.{"red"});
    try expectAccepts("<percentage>", &.{ "50%", "calc(20% * 2)" }, &.{ "50px", "0.5" });
    try expectAccepts("<number>", &.{ "1.5", "calc(2 * 3)" }, &.{"1px"});
    try expectAccepts("<integer>", &.{"3"}, &.{ "3.5", "3px" });
    try expectAccepts("<angle>", &.{ "45deg", "0.25turn", "calc(10deg * 2)" }, &.{ "45", "45px" });
    try expectAccepts("<color>", &.{ "red", "#fff", "oklch(0.7 0.1 30)", "currentcolor" }, &.{ "1px", "notacolor" });
    try expectAccepts("<image>", &.{ "url(a.png)", "linear-gradient(red, blue)" }, &.{ "none", "red" });
    try expectAccepts("<url>", &.{ "url(a.png)", "url(\"b\")" }, &.{"a.png"});
    try expectAccepts("<string>", &.{"\"hi\""}, &.{ "hi", "\"a\" \"b\"" });
    try expectAccepts("<custom-ident>", &.{ "foo", "--bar" }, &.{ "inherit", "default", "1" });
    try expectAccepts("<time>", &.{ "1s", "250ms" }, &.{ "1px", "1" });
    try expectAccepts("<resolution>", &.{ "2dppx", "96dpi", "2x" }, &.{"2px"});
    try expectAccepts("<transform-function>", &.{ "rotate(45deg)", "translateX(1px)" }, &.{ "rotate(1deg) scale(2)", "blur(1px)" });
    try expectAccepts("<transform-list>", &.{ "rotate(1deg) scale(2)", "matrix(1,0,0,1,0,0)" }, &.{ "rotate(1deg) red", "" });

    // Multipliers.
    try expectAccepts("<length>+", &.{ "1px", "1px 2px 3em" }, &.{ "1px, 2px", "1px red" });
    try expectAccepts("<length>#", &.{ "1px", "1px, 2px,3em" }, &.{ "1px 2px", "1px,", "1px,,2px" });
    // Alternatives, and identifiers standing for themselves, exactly.
    try expectAccepts("auto | <length>", &.{ "auto", "4px" }, &.{ "AUTO", "none" });
    try expectAccepts("small | medium | large", &.{"medium"}, &.{ "huge", "small medium" });
    try expectAccepts("<color># | none", &.{ "red, blue", "none" }, &.{"red blue"});
}

fn expectComputed(syntax_text: []const u8, value: []const u8, want: []const u8) !void {
    const gpa = testing.allocator;
    const s = syntax.parse(syntax_text).?;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try compute(gpa, &s, value, .{
        .lengths = .{ .font_size = 20, .viewport_width = 1000, .viewport_height = 500 },
        .color = .{ .current = .fromRgba(.{ .r = 0, .g = 0, .b = 255 }), .scheme = .dark },
    }, &out);
    testing.expectEqualStrings(want, out.items) catch |err| {
        std.debug.print("\n  {s} as {s}\n", .{ value, syntax_text });
        return err;
    };
}

test "a registered value is computed as the type its syntax matched" {
    try expectComputed("<length>", "2em", "40px");
    try expectComputed("<length>", "1in", "96px");
    try expectComputed("<length>", "calc(1em + 10vw)", "120px");
    try expectComputed("<length-percentage>", "50%", "50%");
    try expectComputed("<length-percentage>", "2em", "40px");
    try expectComputed("<length-percentage>", "calc(50% - 1em)", "calc(50% - 1em)");
    try expectComputed("<percentage>", "calc(10% * 3)", "30%");
    try expectComputed("<number>", "calc(2 * 3.5)", "7");
    try expectComputed("<integer>", "calc(5 / 2)", "3");
    try expectComputed("<angle>", "0.25turn", "90deg");
    try expectComputed("<time>", "250ms", "0.25s");
    try expectComputed("<resolution>", "192dpi", "2dppx");
    try expectComputed("<color>", "hsl(0 100% 50%)", "rgb(255, 0, 0)");
    try expectComputed("<color>", "currentcolor", "currentcolor");
    try expectComputed("<color>", "light-dark(white, rgb(from currentcolor r g b / 50%))", "rgba(0, 0, 255, 0.5)");
    try expectComputed("<custom-ident>", "Foo", "Foo");
    try expectComputed("<transform-list>", "rotate(1turn)", "rotate(1turn)");
    try expectComputed("*", " 2em  red ", "2em  red");
    // Lists, an item at a time.
    try expectComputed("<length>+", "1em  2em", "20px 40px");
    try expectComputed("<length>#", "1em,2in", "20px, 192px");
    // The alternative it matched is the one that says how.
    try expectComputed("auto | <length>", "auto", "auto");
    try expectComputed("auto | <length>", "0.5em", "10px");
    try expectComputed("<color> | <length>", "red", "rgb(255, 0, 0)");
}
