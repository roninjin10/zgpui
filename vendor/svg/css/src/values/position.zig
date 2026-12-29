// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Positions: CSS Values §8.3's `<position>`, and Backgrounds §2.6's
//! `<bg-position>`, which is the same thing with one more form.
//!
//! `left top`, `50% 50%`, `center` and `right 10px bottom 20px` all say
//! where a point is inside a box, and the box's size is not known here. So
//! each axis is kept as a distance and which edge it is measured from, which
//! is every form reduced to one: a keyword is a percentage from the near
//! edge (`right` is 100% from the left, `center` 50%), and only an offset
//! written after `right` or `bottom` is measured from the far one. A
//! consumer with a box in hand resolves it in two subtractions.

const std = @import("std");
const testing = std.testing;

const values = @import("../values.zig");
const split = @import("split.zig");

const Measure = values.Measure;

pub const Position = struct {
    x: Offset,
    y: Offset,

    pub const center: Position = .{ .x = .percent(50), .y = .percent(50) };

    /// A distance along one axis, from the left or top edge, or from the
    /// right or bottom one.
    pub const Offset = struct {
        distance: Measure,
        from_far_edge: bool = false,

        fn percent(p: f64) Offset {
            return .{ .distance = .{ .percentage = .{ .value = p } } };
        }

        /// In pixels from the near edge, given the length a percentage is
        /// of -- which for `background-position` is the positioning area
        /// less the image, and for a gradient's center is the box itself.
        pub fn resolve(self: Offset, ctx: values.Context, whole: f64) f64 {
            const d = self.distance.resolve(ctx, whole);
            return if (self.from_far_edge) whole - d else d;
        }
    };

    /// The point, in pixels from the top left.
    pub fn resolve(self: Position, ctx: values.Context, width: f64, height: f64) struct { x: f64, y: f64 } {
        return .{ .x = self.x.resolve(ctx, width), .y = self.y.resolve(ctx, height) };
    }
};

/// Which grammar is being read.
///
/// `background-position` takes three parts -- `right 10px top` -- where
/// CSS Values' `<position>`, which is what a gradient's `at` takes, dropped
/// that form as ambiguous. Everything else about the two is the same.
pub const Form = enum { background, value };

/// The position `text` is, or null when it is not one.
pub fn parse(text: []const u8, form: Form) ?Position {
    var buf: [4][]const u8 = undefined;
    const parts = split.collect(text, &buf) orelse return null;
    return fromParts(parts, form);
}

const Axis = enum { x, y, either };

/// What a keyword says about the axis it is on and where along it.
const Word = struct {
    axis: Axis,
    percent: f64,
    /// `right` and `bottom`: an offset after one is from that edge.
    far: bool,
};

fn word(text: []const u8) ?Word {
    const W = enum { left, center, right, top, bottom };
    return switch (split.keyword(W, text) orelse return null) {
        .left => .{ .axis = .x, .percent = 0, .far = false },
        .right => .{ .axis = .x, .percent = 100, .far = true },
        .top => .{ .axis = .y, .percent = 0, .far = false },
        .bottom => .{ .axis = .y, .percent = 100, .far = true },
        .center => .{ .axis = .either, .percent = 50, .far = false },
    };
}

fn fromWord(w: Word) Position.Offset {
    return .percent(w.percent);
}

/// A position already cut into its parts, for a reader that has them.
pub fn fromParts(parts: []const []const u8, form: Form) ?Position {
    switch (parts.len) {
        1 => {
            // One part is one axis, and the other is `center`.
            if (word(parts[0])) |w| return switch (w.axis) {
                .y => .{ .x = .percent(50), .y = fromWord(w) },
                .x, .either => .{ .x = fromWord(w), .y = .percent(50) },
            };
            const m = values.parseMeasure(parts[0]) orelse return null;
            return .{ .x = .{ .distance = m }, .y = .percent(50) };
        },
        2 => {
            const a = word(parts[0]);
            const b = word(parts[1]);
            // Two keywords say which axis they are, so they may come either
            // way round: `top left` is `left top`.
            if (a != null and b != null) {
                if (a.?.axis == .y or b.?.axis == .x) {
                    if (a.?.axis == .x or b.?.axis == .y) return null; // both on one axis
                    return .{ .x = fromWord(b.?), .y = fromWord(a.?) };
                }
                return .{ .x = fromWord(a.?), .y = fromWord(b.?) };
            }
            // Otherwise horizontal and then vertical, and a measure is on
            // whichever axis its place says.
            const x: Position.Offset = if (a) |w| blk: {
                if (w.axis == .y) return null;
                break :blk fromWord(w);
            } else .{ .distance = values.parseMeasure(parts[0]) orelse return null };
            const y: Position.Offset = if (b) |w| blk: {
                if (w.axis == .x) return null;
                break :blk fromWord(w);
            } else .{ .distance = values.parseMeasure(parts[1]) orelse return null };
            return .{ .x = x, .y = y };
        },
        3, 4 => {
            if (parts.len == 3 and form == .value) return null;
            return edges(parts);
        },
        else => return null,
    }
}

/// Three or four parts: two edges, each a keyword and perhaps an offset from
/// it. `center` takes none -- there is no edge to measure it from.
fn edges(parts: []const []const u8) ?Position {
    var got: [2]struct { w: Word, offset: ?Measure } = undefined;
    var count: usize = 0;
    var i: usize = 0;
    while (i < parts.len) {
        if (count == 2) return null;
        const w = word(parts[i]) orelse return null;
        i += 1;
        var offset: ?Measure = null;
        if (i < parts.len) if (values.parseMeasure(parts[i])) |m| {
            if (w.axis == .either) return null;
            offset = m;
            i += 1;
        };
        got[count] = .{ .w = w, .offset = offset };
        count += 1;
    }
    if (count != 2) return null;

    // Which is which: a keyword that can only be one axis decides, and
    // `center` takes whichever is left.
    const first_is_y = got[0].w.axis == .y or got[1].w.axis == .x;
    const xi: usize = if (first_is_y) 1 else 0;
    const yi = 1 - xi;
    if (got[xi].w.axis == .y or got[yi].w.axis == .x) return null;

    var pos: Position = undefined;
    inline for (.{ .{ &pos.x, xi }, .{ &pos.y, yi } }) |slot| {
        const g = got[slot[1]];
        slot[0].* = if (g.offset) |m|
            .{ .distance = m, .from_far_edge = g.w.far }
        else
            fromWord(g.w);
    }
    return pos;
}

fn expectAt(text: []const u8, form: Form, x: f64, y: f64) !void {
    const p = parse(text, form) orelse {
        std.debug.print("\n  `{s}` is not a position\n", .{text});
        return error.NotAPosition;
    };
    const at = p.resolve(.{}, 200, 100);
    testing.expectApproxEqAbs(x, at.x, 1e-9) catch |err| {
        std.debug.print("\n  `{s}`: x\n", .{text});
        return err;
    };
    testing.expectApproxEqAbs(y, at.y, 1e-9) catch |err| {
        std.debug.print("\n  `{s}`: y\n", .{text});
        return err;
    };
}

test "every form of a position comes to the same point in a box" {
    // In a box 200 by 100.
    try expectAt("center", .value, 100, 50);
    try expectAt("left", .value, 0, 50);
    try expectAt("top", .value, 100, 0);
    try expectAt("25%", .value, 50, 50);
    try expectAt("10px", .value, 10, 50);
    try expectAt("left top", .value, 0, 0);
    try expectAt("top left", .value, 0, 0);
    try expectAt("right bottom", .value, 200, 100);
    try expectAt("center top", .value, 100, 0);
    try expectAt("top center", .value, 100, 0);
    try expectAt("10px 20%", .value, 10, 20);
    try expectAt("right 20%", .value, 200, 20);
    try expectAt("10px bottom", .value, 10, 100);
    // An offset after `right` or `bottom` is from that edge.
    try expectAt("right 10px bottom 20px", .value, 190, 80);
    try expectAt("bottom 20px right 10px", .value, 190, 80);
    try expectAt("left 10% top 5px", .value, 20, 5);
    try expectAt("center bottom 5px", .background, 100, 95);
    // Three parts, which only `background-position` takes.
    try expectAt("right 10px top", .background, 190, 0);
    try testing.expectEqual(@as(?Position, null), parse("right 10px top", .value));
}

test "what is not a position" {
    for ([_][]const u8{
        "",
        "left left",
        "top bottom",
        "top 10px",
        "10px left",
        "center 10px left",
        "left 10px right 5px",
        "left top right",
        "1px 2px 3px",
        "1px 2px 3px 4px",
        "left 1px 2px",
        "middle",
        "red",
        "left top center bottom right",
    }) |text| {
        testing.expectEqual(@as(?Position, null), parse(text, .background)) catch |err| {
            std.debug.print("\n  `{s}` read as a position\n", .{text});
            return err;
        };
    }
}
