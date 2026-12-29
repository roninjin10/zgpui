// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Expanding a shorthand into the longhands it sets.
//!
//! `margin: 0 auto` sets four things, and nothing that reads `margin-left`
//! can find it until somebody says so. This is that somebody.
//!
//! ## It hands back slices, and allocates nothing
//!
//! Every longhand a shorthand sets is set to a *part of the text the
//! shorthand was written with*, so expansion is finding where the parts are
//! rather than building anything. `margin: 0 auto` yields four slices of
//! those six characters. That keeps the library's oldest promise -- a value
//! comes back as the document wrote it -- through a layer that looks like it
//! would have to break it, and it means a sheet can be expanded without an
//! allocator.
//!
//! The exception is a component the shorthand left out, which CSS sets to the
//! longhand's *initial* value rather than leaving alone: `border: red` sets
//! the width to `medium` and the style to `none`. Those come from the
//! property table, which is comptime text, so they are still slices of
//! something that outlives the call.
//!
//! ## Except for two, which have to be built
//!
//! `background: url(a) no-repeat, url(b)` sets `background-image` to
//! `url(a), url(b)` and `background-repeat` to `no-repeat, repeat`, and
//! `border-radius: 10px 5px / 20px` sets the top left corner to `10px 20px`.
//! None of that is anywhere in what the document wrote. So `expand` validates
//! them and answers `.build`, and `expandAlloc` is the one entry point here
//! that takes an allocator, to build them. A caller that never meets one
//! never allocates, and one that does decides where the text lives -- the
//! cascade builds it into the element's arena, beside the text `var()`
//! substitution builds, and for the same reason.
//!
//! ## A `var()` cannot be expanded, and says so
//!
//! `margin: var(--x)` might set one longhand or four, and which it is cannot
//! be known until substitution has happened -- CSS calls the result a
//! pending-substitution value. So `expand` has an answer for it rather than
//! guessing, and the answer is a tag rather than a wrong list.
//!
//! That is the shape the plan for this library worried about: a value holding
//! `var()` cannot be validated when it is read. It turns out not to need a
//! tree of component values to say so, because expansion produces text rather
//! than parsed values -- the tag is enough.

const std = @import("std");
const testing = std.testing;

const tokenizer = @import("../tokenizer.zig");
const values = @import("../values.zig");
const table = @import("../properties.zig");

const Id = table.Id;

/// The most longhands any shorthand here sets. `border` sets twelve.
pub const max_longhands = 16;

/// The most space-separated parts a shorthand's value may have.
///
/// Four is the most any of the shorthands implemented here takes, but a
/// document may write more and the answer to that is "this is not a valid
/// value" rather than a truncated read -- so there is room to see that it
/// went over.
pub const max_components = 8;

/// One longhand, and what the shorthand set it to.
pub const Set = struct {
    id: Id,
    value: []const u8,
};

pub const Expansion = union(enum) {
    /// The longhands, and what each is set to.
    set: []const Set,
    /// The value holds `var()`, so which longhands it sets cannot be known
    /// until substitution has happened. Not an error: the declaration is
    /// perfectly good and simply cannot be read yet.
    pending,
    /// Not a value this property can take, which makes the declaration
    /// invalid -- CSS 2.1 §4.2 drops one of those and reads on.
    invalid,
    /// A good value whose longhands are not slices of it, so they have to
    /// be built: a `background` of more than one layer, which sets
    /// `background-image` to each layer's image joined with commas, and an
    /// elliptical `border-radius`, which sets each corner to a horizontal
    /// radius and a vertical one written far apart. `expandAlloc` builds
    /// them.
    build,
};

/// Every longhand a declaration sets, and what it sets each to.
///
/// A longhand sets itself, which is the uninteresting case and is here so
/// that a caller walking a block does not have to ask which kind it has.
pub fn expand(id: Id, value: []const u8, out: *[max_longhands]Set) Expansion {
    if (holdsVar(value)) return .pending;

    const def = table.def(id);
    if (!def.isShorthand()) {
        if (!accepts(id, value)) return .invalid;
        out[0] = .{ .id = id, .value = value };
        return .{ .set = out[0..1] };
    }

    // `background` splits its own value: it has more parts than any other
    // shorthand here, and a slash and a comma that mean something.
    if (id == .background) return background(def.longhands, value, out);
    // And `border-radius` its own, because four radii, a slash and four more
    // is nine parts, which is more than any other shorthand here takes.
    if (id == .border_radius) return radius(def.longhands, value, out);
    if (id == .container) return containerShorthand(value, out);
    // The grid shorthands split on `/` rather than on space, and
    // `grid-template`'s areas form is built rather than sliced.
    switch (id) {
        .grid_row, .grid_column => return gridLines(def.longhands, value, out),
        .grid_area => return gridArea(value, out),
        .grid_template => return gridTemplate(value, out),
        .grid => return gridShorthand(value, out),
        .place_content, .place_items, .place_self => return place(id, def.longhands, value, out),
        .transition, .animation => return motion(id, def.longhands, value, out),
        else => {},
    }

    var parts: [max_components][]const u8 = undefined;
    const n = components(value, &parts) orelse return .invalid;
    if (n == 0) return .invalid;

    return switch (id) {
        .margin, .padding, .inset, .border_width, .border_style, .border_color => sides(def.longhands, parts[0..n], out),
        .gap => pairs(def.longhands, parts[0..n], out),
        .border_top, .border_right, .border_bottom, .border_left => oneBorder(def.longhands, parts[0..n], out),
        .border => allBorders(parts[0..n], out),
        .outline => oneBorder(def.longhands, parts[0..n], out),
        .margin_block,
        .margin_inline,
        .padding_block,
        .padding_inline,
        .inset_block,
        .inset_inline,
        .border_block_width,
        .border_block_style,
        .border_block_color,
        .border_inline_width,
        .border_inline_style,
        .border_inline_color,
        => pairs(def.longhands, parts[0..n], out),
        .border_block_start, .border_block_end, .border_inline_start, .border_inline_end => oneBorder(def.longhands, parts[0..n], out),
        .border_block, .border_inline => bothEnds(def.longhands, parts[0..n], out),
        .flex_flow => unordered(def.longhands, parts[0..n], out),
        .flex => flexShorthand(def.longhands, parts[0..n], out),
        .list_style => listStyle(def.longhands, parts[0..n], out),
        .font => fontShorthand(def.longhands, value, out),
        else => .invalid,
    };
}

/// `container: <name> [ / <type> ]`, CSS Conditional 5 §5.3: a name or
/// `none`, and after a slash a type, which is `normal` when there is none.
fn containerShorthand(value: []const u8, out: *[max_longhands]Set) Expansion {
    var t: tokenizer.Tokenizer = .init(value);
    var slash: ?tokenizer.Token = null;
    var depth: usize = 0;
    while (true) {
        const tok = t.next();
        switch (tok.tag) {
            .eof => break,
            .open_paren, .open_square, .open_curly, .function => depth += 1,
            .close_paren, .close_square, .close_curly => depth -|= 1,
            .delim => if (depth == 0 and value[tok.loc.start] == '/') {
                if (slash != null) return .invalid;
                slash = tok;
            },
            else => {},
        }
    }
    const name = std.mem.trim(u8, if (slash) |s| value[0..s.loc.start] else value, ws);
    const kind = if (slash) |s| std.mem.trim(u8, value[s.loc.end..], ws) else "normal";
    if (name.len == 0 or kind.len == 0) return .invalid;
    out[0] = .{ .id = .container_name, .value = name };
    out[1] = .{ .id = .container_type, .value = kind };
    return .{ .set = out[0..2] };
}

// -- grid --------------------------------------------------------------------

const ws = " \t\r\n\x0c";

/// The parts of `value` between top-level `/`s, trimmed. Null for more than
/// `out` holds.
fn slashes(value: []const u8, out: [][]const u8) ?usize {
    var t: tokenizer.Tokenizer = .init(value);
    var depth: usize = 0;
    var from: usize = 0;
    var n: usize = 0;
    while (true) {
        const tok = t.next();
        const cut = tok.tag == .eof or (depth == 0 and tok.tag == .delim and value[tok.loc.start] == '/');
        switch (tok.tag) {
            .open_paren, .open_square, .open_curly, .function => depth += 1,
            .close_paren, .close_square, .close_curly => depth -|= 1,
            else => {},
        }
        if (!cut) continue;
        if (n == out.len) return null;
        out[n] = std.mem.trim(u8, value[from..tok.loc.start], ws);
        n += 1;
        if (tok.tag == .eof) return n;
        from = tok.loc.end;
    }
}

/// A `<grid-line>`, CSS Grid 2 §8.3: `auto`, a line name, a line number
/// with or without a name, or `span` with a count, a name, or both.
fn isGridLine(text: []const u8) bool {
    var parts: [max_components][]const u8 = undefined;
    const n = components(text, &parts) orelse return false;
    if (n == 0 or n > 3) return false;
    if (n == 1 and isKeyword(parts[0], "auto")) return true;
    var spans = false;
    var number = false;
    var name = false;
    for (parts[0..n]) |part| {
        if (isKeyword(part, "span")) {
            if (spans) return false;
            spans = true;
        } else if (values.parseInteger(part)) |v| {
            if (number or v == 0) return false;
            number = true;
            // A span counts lines forwards, so it cannot be negative.
            if (spans and v < 0) return false;
        } else if (isLineName(part)) {
            if (name) return false;
            name = true;
        } else return false;
    }
    if (spans) return number or name;
    return number or (name and n == 1);
}

/// A `<custom-ident>` a grid line may be named with: an identifier that is
/// not `span`, `auto` or a CSS-wide keyword.
fn isLineName(text: []const u8) bool {
    var t: tokenizer.Tokenizer = .init(text);
    const tok = t.next();
    if (tok.tag != .ident or t.next().tag != .eof) return false;
    return !isOneOf(text, &.{ "span", "auto", "initial", "inherit", "unset", "revert", "revert-layer", "default" });
}

/// What an omitted grid line is: the same name when the line it follows is
/// a name alone, CSS Grid 2 §8.4, and `auto` otherwise.
fn copyLine(line: []const u8) []const u8 {
    return if (isLineName(line)) line else "auto";
}

/// `grid-row: <start> [ / <end> ]?`, and `grid-column` alike.
fn gridLines(longhands: []const Id, value: []const u8, out: *[max_longhands]Set) Expansion {
    var halves: [2][]const u8 = undefined;
    const n = slashes(value, &halves) orelse return .invalid;
    const start = halves[0];
    const end = if (n == 2) halves[1] else copyLine(start);
    if (!isGridLine(start) or !isGridLine(end)) return .invalid;
    out[0] = .{ .id = longhands[0], .value = start };
    out[1] = .{ .id = longhands[1], .value = end };
    return .{ .set = out[0..2] };
}

/// `grid-area: <row-start> [ / <column-start> [ / <row-end> [ / <column-end> ]]]`,
/// each one left out copying the one it pairs with when that is a name.
fn gridArea(value: []const u8, out: *[max_longhands]Set) Expansion {
    var q: [4][]const u8 = undefined;
    const n = slashes(value, &q) orelse return .invalid;
    const row_start = q[0];
    const column_start = if (n >= 2) q[1] else copyLine(row_start);
    const row_end = if (n >= 3) q[2] else copyLine(row_start);
    const column_end = if (n >= 4) q[3] else copyLine(column_start);
    const each = [4][]const u8{ row_start, column_start, row_end, column_end };
    const ids = [4]Id{ .grid_row_start, .grid_column_start, .grid_row_end, .grid_column_end };
    for (ids, each, 0..) |id, text, i| {
        if (!isGridLine(text)) return .invalid;
        out[i] = .{ .id = id, .value = text };
    }
    return .{ .set = out[0..4] };
}

/// `place-content: <align> <justify>?`, and `place-items` and
/// `place-self` alike, CSS Box Alignment 3 §5.2, §7.3 and §6.3.
///
/// Either value may be two words -- `safe center`, `first baseline` -- so
/// the first is one word or, after an overflow or baseline qualifier, two.
/// The second, left out, is the first again; for `place-content` a baseline
/// is not something `justify-content` can be, and it is `start` instead.
fn place(id: Id, longhands: []const Id, value: []const u8, out: *[max_longhands]Set) Expansion {
    var parts: [max_components][]const u8 = undefined;
    const n = components(value, &parts) orelse return .invalid;
    if (n == 0) return .invalid;
    const first_len: usize = if (n >= 2 and isOneOf(parts[0], &.{ "safe", "unsafe", "first", "last" })) 2 else 1;
    const align_value = joined(value, parts[0], parts[first_len - 1]);
    const justify_value = if (first_len == n)
        if (id == .place_content and std.mem.find(u8, align_value, "baseline") != null) "start" else align_value
    else blk: {
        const rest = parts[first_len..n];
        const second_len: usize = if (rest.len >= 2 and isOneOf(rest[0], &.{ "safe", "unsafe", "first", "last" })) 2 else 1;
        if (second_len != rest.len) return .invalid;
        break :blk joined(value, rest[0], rest[rest.len - 1]);
    };
    for ([2][]const u8{ align_value, justify_value }) |v| {
        var words: [max_components][]const u8 = undefined;
        const k = components(v, &words) orelse return .invalid;
        for (words[0..k]) |w| if (!isIdentOrString(w) or isStringToken(w)) return .invalid;
    }
    out[0] = .{ .id = longhands[0], .value = align_value };
    out[1] = .{ .id = longhands[1], .value = justify_value };
    return .{ .set = out[0..2] };
}

/// `[ row | column ] || dense`.
fn gridAutoFlow(text: []const u8) bool {
    var parts: [max_components][]const u8 = undefined;
    const n = components(text, &parts) orelse return false;
    if (n == 0 or n > 2) return false;
    var axis = false;
    var dense = false;
    for (parts[0..n]) |part| {
        if (!axis and isOneOf(part, &.{ "row", "column" })) {
            axis = true;
        } else if (!dense and isKeyword(part, "dense")) {
            dense = true;
        } else return false;
    }
    return true;
}

fn isStringToken(text: []const u8) bool {
    var t: tokenizer.Tokenizer = .init(text);
    return t.next().tag == .string;
}

/// The slice of `whole` from the start of `a` to the end of `b`, both of
/// which are slices of it.
fn joined(whole: []const u8, a: []const u8, b: []const u8) []const u8 {
    const from = @intFromPtr(a.ptr) - @intFromPtr(whole.ptr);
    const to = @intFromPtr(b.ptr) - @intFromPtr(whole.ptr) + b.len;
    return whole[from..to];
}

/// Whether a value holds a string at the top level, which is what makes a
/// `grid-template` the areas form.
fn holdsString(value: []const u8) bool {
    var t: tokenizer.Tokenizer = .init(value);
    var depth: usize = 0;
    while (true) {
        const tok = t.next();
        switch (tok.tag) {
            .eof => return false,
            .string => if (depth == 0) return true,
            .open_paren, .open_square, .open_curly, .function => depth += 1,
            .close_paren, .close_square, .close_curly => depth -|= 1,
            else => {},
        }
    }
}

/// `grid-template: none | <rows> / <columns> | <areas form>`, CSS Grid 2
/// §7.4. The first two are slices; the areas form -- `"a a" 40px "b c" 1fr
/// / 1fr 2fr` -- sets rows and areas that are nowhere in the text as
/// written, so it is checked here and built by `buildTemplate`.
fn gridTemplate(value: []const u8, out: *[max_longhands]Set) Expansion {
    const trimmed = std.mem.trim(u8, value, ws);
    if (isKeyword(trimmed, "none")) {
        out[0] = .{ .id = .grid_template_rows, .value = trimmed };
        out[1] = .{ .id = .grid_template_columns, .value = trimmed };
        out[2] = .{ .id = .grid_template_areas, .value = trimmed };
        return .{ .set = out[0..3] };
    }
    if (holdsString(trimmed)) {
        if (areasForm(trimmed, null) == null) return .invalid;
        return .build;
    }
    var halves: [2][]const u8 = undefined;
    const n = slashes(trimmed, &halves) orelse return .invalid;
    if (n != 2 or halves[0].len == 0 or halves[1].len == 0) return .invalid;
    out[0] = .{ .id = .grid_template_rows, .value = halves[0] };
    out[1] = .{ .id = .grid_template_columns, .value = halves[1] };
    out[2] = .{ .id = .grid_template_areas, .value = "none" };
    return .{ .set = out[0..3] };
}

/// `grid`, CSS Grid 2 §7.8: a `grid-template`, or rows and an automatic
/// flow of columns, or an automatic flow of rows and columns -- the side
/// with `auto-flow` on it being the one that grows.
fn gridShorthand(value: []const u8, out: *[max_longhands]Set) Expansion {
    var halves: [2][]const u8 = undefined;
    const n = slashes(value, &halves) orelse return .invalid;
    if (n == 2) {
        for ([2]usize{ 0, 1 }) |side| {
            const flow = autoFlow(halves[side]) orelse continue;
            const other = halves[1 - side];
            if (other.len == 0 or autoFlow(other) != null) return .invalid;
            const rows_side = side == 0;
            out[0] = .{ .id = .grid_template_rows, .value = if (rows_side) "none" else other };
            out[1] = .{ .id = .grid_template_columns, .value = if (rows_side) other else "none" };
            out[2] = .{ .id = .grid_template_areas, .value = "none" };
            out[3] = .{ .id = .grid_auto_rows, .value = if (rows_side) flow.size else "auto" };
            out[4] = .{ .id = .grid_auto_columns, .value = if (rows_side) "auto" else flow.size };
            out[5] = .{ .id = .grid_auto_flow, .value = switch (flow.dense) {
                true => if (rows_side) "row dense" else "column dense",
                false => if (rows_side) "row" else "column",
            } };
            return .{ .set = out[0..6] };
        }
    }
    switch (gridTemplate(value, out)) {
        .set => {},
        else => |other| return other,
    }
    out[3] = .{ .id = .grid_auto_rows, .value = "auto" };
    out[4] = .{ .id = .grid_auto_columns, .value = "auto" };
    out[5] = .{ .id = .grid_auto_flow, .value = "row" };
    return .{ .set = out[0..6] };
}

const AutoFlow = struct { dense: bool, size: []const u8 };

/// `auto-flow && dense? <track-size>*`, or null when `auto-flow` is not
/// there. The keywords come first, in either order.
fn autoFlow(half: []const u8) ?AutoFlow {
    var parts: [max_components][]const u8 = undefined;
    const n = components(half, &parts) orelse return null;
    var flow = false;
    var dense = false;
    var i: usize = 0;
    while (i < n and i < 2) : (i += 1) {
        if (!flow and isKeyword(parts[i], "auto-flow")) {
            flow = true;
        } else if (!dense and isKeyword(parts[i], "dense")) {
            dense = true;
        } else break;
    }
    if (!flow) return null;
    const size = if (i < n) joined(half, parts[i], parts[n - 1]) else "auto";
    return .{ .dense = dense, .size = size };
}

/// Where the areas form's rows and areas are built into, when they are.
const Into = struct {
    gpa: std.mem.Allocator,
    rows: *std.ArrayList(u8),
    areas: *std.ArrayList(u8),
};

/// The areas form, `[<line-names>? <string> <track-size>? <line-names>?]+
/// [ / <explicit-track-list> ]?`: checked, and -- given somewhere to put
/// them -- its rows and areas built. The rows are each string's track size,
/// `auto` where there is none, with the line names around them; two lists
/// of names meeting between rows are one list. Answers the columns, or
/// null when it is not the areas form.
fn areasForm(value: []const u8, into: ?Into) ?[]const u8 {
    var t: tokenizer.Tokenizer = .init(value);
    var depth: usize = 0;
    var names: [64][]const u8 = undefined;
    var named: usize = 0;
    var open_row = false;
    var rows: usize = 0;
    var columns: []const u8 = "none";
    var at: usize = 0;

    while (true) {
        // One component at a time: a bracketed list of names, a string, a
        // track size, or the slash.
        var tok = t.next();
        while (tok.tag == .whitespace) tok = t.next();
        if (tok.tag == .eof) break;
        const from = tok.loc.start;
        if (tok.tag == .delim and value[from] == '/') {
            columns = std.mem.trim(u8, value[tok.loc.end..], ws);
            if (columns.len == 0 or holdsString(columns)) return null;
            break;
        }
        const kind = tok.tag;
        var to = tok.loc.end;
        depth = 0;
        switch (tok.tag) {
            .open_paren, .open_square, .open_curly, .function => depth = 1,
            else => {},
        }
        while (depth > 0) {
            tok = t.next();
            switch (tok.tag) {
                .eof => return null,
                .open_paren, .open_square, .open_curly, .function => depth += 1,
                .close_paren, .close_square, .close_curly => depth -= 1,
                else => {},
            }
            to = tok.loc.end;
        }
        const text = value[from..to];
        at = to;
        switch (kind) {
            .open_square => {
                if (open_row) {
                    emit(into, "auto") orelse return null;
                    open_row = false;
                }
                if (named == names.len) return null;
                names[named] = std.mem.trim(u8, text[1 .. text.len - 1], ws);
                named += 1;
            },
            .string => {
                if (open_row) emit(into, "auto") orelse return null;
                flush(into, names[0..named]) orelse return null;
                named = 0;
                if (into) |i| {
                    if (i.areas.items.len > 0) i.areas.append(i.gpa, ' ') catch return null;
                    i.areas.appendSlice(i.gpa, text) catch return null;
                }
                open_row = true;
                rows += 1;
            },
            else => {
                // A track size belongs to the string before it.
                if (!open_row) return null;
                emit(into, text) orelse return null;
                open_row = false;
            },
        }
    }
    if (rows == 0) return null;
    if (open_row) emit(into, "auto") orelse return null;
    flush(into, names[0..named]) orelse return null;
    return columns;
}

fn emit(into: ?Into, piece: []const u8) ?void {
    const i = into orelse return;
    if (i.rows.items.len > 0) i.rows.append(i.gpa, ' ') catch return null;
    i.rows.appendSlice(i.gpa, piece) catch return null;
}

fn flush(into: ?Into, names: []const []const u8) ?void {
    if (names.len == 0) return;
    const i = into orelse return;
    if (i.rows.items.len > 0) i.rows.append(i.gpa, ' ') catch return null;
    i.rows.append(i.gpa, '[') catch return null;
    var first = true;
    for (names) |n| {
        if (n.len == 0) continue;
        if (!first) i.rows.append(i.gpa, ' ') catch return null;
        i.rows.appendSlice(i.gpa, n) catch return null;
        first = false;
    }
    i.rows.append(i.gpa, ']') catch return null;
}

/// The areas form of `grid-template`, or of `grid`, built.
fn buildTemplate(gpa: std.mem.Allocator, id: Id, value: []const u8, out: *[max_longhands]Set) std.mem.Allocator.Error!Expansion {
    var rows: std.ArrayList(u8) = .empty;
    var areas: std.ArrayList(u8) = .empty;
    const trimmed = std.mem.trim(u8, value, ws);
    const columns = areasForm(trimmed, .{ .gpa = gpa, .rows = &rows, .areas = &areas }) orelse {
        // Only an allocation failing can make the second reading disagree
        // with the first, which already found it good.
        return error.OutOfMemory;
    };
    out[0] = .{ .id = .grid_template_rows, .value = rows.items };
    out[1] = .{ .id = .grid_template_columns, .value = columns };
    out[2] = .{ .id = .grid_template_areas, .value = areas.items };
    if (id == .grid_template) return .{ .set = out[0..3] };
    out[3] = .{ .id = .grid_auto_rows, .value = "auto" };
    out[4] = .{ .id = .grid_auto_columns, .value = "auto" };
    out[5] = .{ .id = .grid_auto_flow, .value = "row" };
    return .{ .set = out[0..6] };
}

// -- transitions and animations ----------------------------------------------

/// The most longhands `transition` or `animation` sets.
const motion_slots = 8;

/// One layer of `transition` or `animation`: which of its parts is which
/// longhand, indexed as the shorthand lists its longhands. The parts come in
/// any order, so each is given to the first longhand that will have it and
/// has not had one -- which is also how CSS settles a word two of them
/// could take: `animation: ease ease` is a timing function and then a name.
fn motionLayer(id: Id, text: []const u8) ?[motion_slots]?[]const u8 {
    var parts: [max_components][]const u8 = undefined;
    const n = components(text, &parts) orelse return null;
    if (n == 0) return null;
    var found: [motion_slots]?[]const u8 = @splat(null);
    for (parts[0..n]) |part| {
        const slot = if (id == .transition) transitionSlot(part, &found) else animationSlot(part, &found);
        found[slot orelse return null] = part;
    }
    return found;
}

// property, duration, timing-function, delay, behavior
fn transitionSlot(part: []const u8, found: *const [motion_slots]?[]const u8) ?usize {
    if (values.parseTime(part)) |t| {
        if (found[1] == null) return if (t >= 0) 1 else null;
        if (found[3] == null) return 3;
        return null;
    }
    if (found[2] == null and values.easing.parse(part) != null) return 2;
    if (found[4] == null and isOneOf(part, &.{ "normal", "allow-discrete" })) return 4;
    if (found[0] == null and isTransitionProperty(part)) return 0;
    return null;
}

// duration, timing-function, delay, iteration-count, direction, fill-mode,
// play-state, name
fn animationSlot(part: []const u8, found: *const [motion_slots]?[]const u8) ?usize {
    if (values.parseTime(part)) |t| {
        if (found[0] == null) return if (t >= 0) 0 else null;
        if (found[2] == null) return 2;
        return null;
    }
    if (found[1] == null and values.easing.parse(part) != null) return 1;
    if (found[3] == null and isIterationCount(part)) return 3;
    if (found[4] == null and isOneOf(part, &.{ "normal", "reverse", "alternate", "alternate-reverse" })) return 4;
    if (found[5] == null and isOneOf(part, &.{ "none", "forwards", "backwards", "both" })) return 5;
    if (found[6] == null and isOneOf(part, &.{ "running", "paused" })) return 6;
    if (found[7] == null and isKeyframesName(part)) return 7;
    return null;
}

fn isTransitionProperty(text: []const u8) bool {
    return isKeyword(text, "all") or isKeyword(text, "none") or isLineName(text) or startsWithDashes(text);
}

fn startsWithDashes(text: []const u8) bool {
    var t: tokenizer.Tokenizer = .init(text);
    const tok = t.next();
    return tok.tag == .ident and std.mem.startsWith(u8, tok.value.slice(text), "--") and t.next().tag == .eof;
}

fn isIterationCount(text: []const u8) bool {
    if (isKeyword(text, "infinite")) return true;
    const n = values.parseNumber(text) orelse return false;
    return n >= 0;
}

/// A `@keyframes` name as an animation names one: `none`, an identifier,
/// or a string.
fn isKeyframesName(text: []const u8) bool {
    if (isKeyword(text, "none")) return true;
    if (isStringToken(text)) return true;
    return isLineName(text) or startsWithDashes(text);
}

/// `transition` and `animation`: each a comma-separated list with an item
/// per transition or animation. One item is sliced as any shorthand is;
/// more than one sets lists that are built, as a layered `background`
/// does, since each longhand's list gathers a part from every item.
fn motion(id: Id, longhands: []const Id, value: []const u8, out: *[max_longhands]Set) Expansion {
    var layers: Layers = .init(value);
    var count: usize = 0;
    var last: [motion_slots]?[]const u8 = undefined;
    var saw_none = false;
    while (layers.next()) |text| : (count += 1) {
        last = motionLayer(id, text) orelse return .invalid;
        if (id == .transition) if (last[0]) |p| if (isKeyword(p, "none")) {
            saw_none = true;
        };
    }
    // `transition: none` is a list of nothing, and cannot be one of several.
    if (saw_none and count > 1) return .invalid;
    if (count > 1) return .build;
    for (longhands, 0..) |lh, i| out[i] = .{ .id = lh, .value = last[i] orelse table.initial(lh) };
    return .{ .set = out[0..longhands.len] };
}

fn buildMotion(
    gpa: std.mem.Allocator,
    id: Id,
    longhands: []const Id,
    value: []const u8,
    out: *[max_longhands]Set,
) std.mem.Allocator.Error!Expansion {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    var ends: [motion_slots]usize = @splat(0);
    for (longhands, 0..) |lh, i| {
        var layers: Layers = .init(value);
        var first = true;
        while (layers.next()) |text| {
            // Read once already by `motion`, which found every item good.
            const layer = motionLayer(id, text).?;
            if (!first) try buf.appendSlice(gpa, ", ");
            first = false;
            try buf.appendSlice(gpa, layer[i] orelse table.initial(lh));
        }
        ends[i] = buf.items.len;
    }
    const built = try buf.toOwnedSlice(gpa);
    var from: usize = 0;
    for (longhands, 0..) |lh, i| {
        out[i] = .{ .id = lh, .value = built[from..ends[i]] };
        from = ends[i];
    }
    return .{ .set = out[0..longhands.len] };
}

/// Whether every top-level comma-separated item of `text` is one `ok`
/// accepts, which is what each list longhand of the two shorthands asks.
fn eachItem(text: []const u8, comptime ok: fn ([]const u8) bool) bool {
    var layers: Layers = .init(text);
    var any = false;
    while (layers.next()) |item| {
        const trimmed = std.mem.trim(u8, item, ws);
        if (trimmed.len == 0 or !ok(trimmed)) return false;
        any = true;
    }
    return any;
}

fn isTime(text: []const u8) bool {
    return values.parseTime(text) != null;
}

fn isDuration(text: []const u8) bool {
    const t = values.parseTime(text) orelse return false;
    return t >= 0;
}

fn isEasing(text: []const u8) bool {
    return values.easing.parse(text) != null;
}

/// `expand`, building what it cannot hand back as slices.
///
/// Only a `background` of more than one layer and an elliptical
/// `border-radius` are built; everything else is exactly what `expand`
/// answers, slices and all, so `.build` never comes back from here. The built text is **one allocation from `gpa`**, which
/// nothing hands back on its own -- the longhands are slices of it, and the
/// color is not in it at all -- so `gpa` wants to be an arena, freed when
/// what the longhands were set to is done with.
pub fn expandAlloc(
    gpa: std.mem.Allocator,
    id: Id,
    value: []const u8,
    out: *[max_longhands]Set,
) std.mem.Allocator.Error!Expansion {
    const answer = expand(id, value, out);
    if (answer != .build) return answer;
    return switch (id) {
        .background => buildLayers(gpa, table.def(id).longhands, value, out),
        .border_radius => buildRadius(gpa, table.def(id).longhands, value, out),
        .grid_template, .grid => buildTemplate(gpa, id, value, out),
        .transition, .animation => buildMotion(gpa, id, table.def(id).longhands, value, out),
        else => unreachable, // nothing else answers `.build`
    };
}

/// CSS's one-to-four rule: one value for all four sides, two for
/// top-and-bottom then left-and-right, three for top, then left-and-right,
/// then bottom, and four for each in turn clockwise from the top.
fn sides(longhands: []const Id, parts: []const []const u8, out: *[max_longhands]Set) Expansion {
    if (parts.len > 4) return .invalid;
    std.debug.assert(longhands.len == 4);

    const top = parts[0];
    const right = if (parts.len >= 2) parts[1] else top;
    const bottom = if (parts.len >= 3) parts[2] else top;
    const left = if (parts.len >= 4) parts[3] else right;

    const each = [4][]const u8{ top, right, bottom, left };
    for (longhands, each, 0..) |lh, text, i| {
        if (!accepts(lh, text)) return .invalid;
        out[i] = .{ .id = lh, .value = text };
    }
    return .{ .set = out[0..4] };
}

/// Two longhands, the second defaulting to the first: `gap: 1px` is one gap
/// both ways.
fn pairs(longhands: []const Id, parts: []const []const u8, out: *[max_longhands]Set) Expansion {
    if (parts.len > 2) return .invalid;
    std.debug.assert(longhands.len == 2);
    const first = parts[0];
    const second = if (parts.len >= 2) parts[1] else first;
    for (longhands, [2][]const u8{ first, second }, 0..) |lh, text, i| {
        if (!accepts(lh, text)) return .invalid;
        out[i] = .{ .id = lh, .value = text };
    }
    return .{ .set = out[0..2] };
}

/// `border-top: 1px solid red` -- a width, a style and a colour, in any
/// order and any of them left out.
///
/// Order does not matter because the three cannot be mistaken for each
/// other: a width is a length or one of three words, a style is one of ten
/// others, and a colour is a colour. What is left out is set to its
/// *initial* value rather than left alone, which is the part of CSS's
/// shorthand rule that surprises people -- `border: red` sets the style to
/// `none`, so nothing is drawn.
fn oneBorder(longhands: []const Id, parts: []const []const u8, out: *[max_longhands]Set) Expansion {
    std.debug.assert(longhands.len == 3);
    if (parts.len > 3) return .invalid;

    var found: [3]?[]const u8 = @splat(null);
    for (parts) |text| {
        var placed = false;
        for (longhands, 0..) |lh, i| {
            if (found[i] != null) continue;
            if (!accepts(lh, text)) continue;
            found[i] = text;
            placed = true;
            break;
        }
        // A part that fits nothing, or that fits only a slot already taken,
        // makes the declaration invalid.
        if (!placed) return .invalid;
    }

    for (longhands, found, 0..) |lh, maybe, i| {
        out[i] = .{ .id = lh, .value = maybe orelse table.initial(lh) };
    }
    return .{ .set = out[0..3] };
}

/// `border: 1px solid red`, which sets twelve longhands: the same three on
/// each of the four sides.
fn allBorders(parts: []const []const u8, out: *[max_longhands]Set) Expansion {
    // Read once against one side's longhands, then repeated. Reading it
    // against `border`'s own twelve would let `1px 2px` fill two different
    // sides' widths, which is not what the shorthand means.
    var one: [max_longhands]Set = undefined;
    const sample = table.def(.border_top).longhands;
    switch (oneBorder(sample, parts, &one)) {
        .set => {},
        else => |other| return other,
    }

    const all = table.def(.border).longhands;
    std.debug.assert(all.len == 12);
    for (all, 0..) |lh, i| {
        // `border`'s longhands are listed widths, then styles, then colours,
        // so which of the three a slot wants is its index over four.
        out[i] = .{ .id = lh, .value = one[i / 4].value };
    }
    return .{ .set = out[0..12] };
}

/// `border-block: 1px solid red`: one border, set at both ends of an axis.
/// The longhands are the start's width, style and colour and then the
/// end's.
fn bothEnds(longhands: []const Id, parts: []const []const u8, out: *[max_longhands]Set) Expansion {
    std.debug.assert(longhands.len == 6);
    var one: [max_longhands]Set = undefined;
    switch (oneBorder(longhands[0..3], parts, &one)) {
        .set => {},
        else => |other| return other,
    }
    for (longhands, 0..) |lh, i| out[i] = .{ .id = lh, .value = one[i % 3].value };
    return .{ .set = out[0..6] };
}

/// Longhands that may be written in any order, each taken by the first one
/// that will have it, and what is left out set to its initial value.
fn unordered(longhands: []const Id, parts: []const []const u8, out: *[max_longhands]Set) Expansion {
    if (parts.len > longhands.len) return .invalid;
    var found: [max_longhands]?[]const u8 = @splat(null);
    for (parts) |text| {
        var placed = false;
        for (longhands, 0..) |lh, i| {
            if (found[i] != null) continue;
            if (!accepts(lh, text)) continue;
            found[i] = text;
            placed = true;
            break;
        }
        if (!placed) return .invalid;
    }
    for (longhands, 0..) |lh, i| {
        out[i] = .{ .id = lh, .value = found[i] orelse table.initial(lh) };
    }
    return .{ .set = out[0..longhands.len] };
}

/// `border-radius`: the one-to-four rule, and then perhaps a slash and the
/// rule again.
///
/// Without a slash each corner is a slice of what was written, spread by
/// the rule `sides` uses. With one, the radii before it are horizontal and the ones after
/// vertical, each side spread over the corners by the same rule, so
/// `10px 5px / 20px` sets the top left corner to `10px 20px` -- text the
/// document never wrote, since the two halves of it are either side of the
/// slash. That is `.build`, and `buildRadius` makes it.
fn radius(longhands: []const Id, value: []const u8, out: *[max_longhands]Set) Expansion {
    std.debug.assert(longhands.len == 4);
    const before, const after = splitAtSlash(value);
    var h: [4][]const u8 = undefined;
    if (!radii(before, &h)) return .invalid;
    if (after) |rest| {
        var v: [4][]const u8 = undefined;
        return if (radii(rest, &v)) .build else .invalid;
    }
    for (longhands, h, 0..) |lh, text, at| out[at] = .{ .id = lh, .value = text };
    return .{ .set = out[0..4] };
}

/// One side of an elliptical `border-radius` spread over the four corners,
/// or false when it is not one to four non-negative measures.
///
/// A second slash is refused here without being looked for: spaced, it is a
/// part of its own, and unspaced it is glued to a measure, and neither is a
/// measure.
fn radii(text: []const u8, corners: *[4][]const u8) bool {
    var parts: [max_components][]const u8 = undefined;
    const n = components(text, &parts) orelse return false;
    if (n == 0 or n > 4) return false;
    for (parts[0..n]) |part| {
        if (!isNonNegativeMeasure(part)) return false;
    }
    // The corners go clockwise from the top left, which puts the opposite
    // pairs at the indices `sides` puts top-and-bottom and left-and-right.
    corners[0] = parts[0];
    corners[1] = if (n >= 2) parts[1] else parts[0];
    corners[2] = if (n >= 3) parts[2] else parts[0];
    corners[3] = if (n >= 4) parts[3] else corners[1];
    return true;
}

/// The corners of an elliptical `border-radius`, each its horizontal radius
/// and its vertical one with a space between -- which is what a corner
/// longhand takes, and the order it takes them in.
///
/// One buffer, shrunk to fit before anything is sliced from it, for the
/// reason `buildLayers` gives.
fn buildRadius(
    gpa: std.mem.Allocator,
    longhands: []const Id,
    value: []const u8,
    out: *[max_longhands]Set,
) std.mem.Allocator.Error!Expansion {
    std.debug.assert(longhands.len == 4);
    const before, const after = splitAtSlash(value);
    var h: [4][]const u8 = undefined;
    var v: [4][]const u8 = undefined;
    // `expand` has already said both sides are good; that is what `.build`
    // meant.
    std.debug.assert(radii(before, &h) and radii(after.?, &v));

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    var ends: [4]usize = undefined;
    for (h, v, 0..) |x, y, at| {
        try buf.appendSlice(gpa, x);
        try buf.append(gpa, ' ');
        try buf.appendSlice(gpa, y);
        ends[at] = buf.items.len;
    }

    const built = try buf.toOwnedSlice(gpa);
    var from: usize = 0;
    for (longhands, ends, 0..) |lh, end, at| {
        out[at] = .{ .id = lh, .value = built[from..end] };
        from = end;
    }
    return .{ .set = out[0..4] };
}

/// `flex`, whose omitted components are **not** the longhands' initial
/// values.
///
/// This is the one place in CSS where a shorthand's defaults and its
/// longhands' initials disagree, and it disagrees on purpose: `flex-basis`
/// starts as `auto`, but `flex: 1` means `1 1 0%`, because a flex item that
/// says how much it grows almost never wants its content's size as the
/// starting point. Getting this wrong makes every flex layout subtly wrong
/// and nothing says so, which is why it is written out here rather than
/// left to `unordered`.
fn flexShorthand(longhands: []const Id, parts: []const []const u8, out: *[max_longhands]Set) Expansion {
    std.debug.assert(longhands.len == 3);
    const set = struct {
        fn three(lh: []const Id, o: *[max_longhands]Set, g: []const u8, sh: []const u8, b: []const u8) Expansion {
            o[0] = .{ .id = lh[0], .value = g };
            o[1] = .{ .id = lh[1], .value = sh };
            o[2] = .{ .id = lh[2], .value = b };
            return .{ .set = o[0..3] };
        }
    }.three;

    if (parts.len == 1) {
        // The three keyword forms, each of which CSS spells out.
        if (isKeyword(parts[0], "none")) return set(longhands, out, "0", "0", "auto");
        if (isKeyword(parts[0], "auto")) return set(longhands, out, "1", "1", "auto");
        if (isKeyword(parts[0], "initial")) return set(longhands, out, "0", "1", "auto");
    }
    if (parts.len == 0 or parts.len > 3) return .invalid;

    var grow: ?[]const u8 = null;
    var shrink: ?[]const u8 = null;
    var basis: ?[]const u8 = null;
    for (parts) |text| {
        // Asked of `accepts` rather than merely "is it a number", because a
        // grow factor may not be negative and `flex: -1` is otherwise a
        // perfectly good-looking number that means nothing.
        const is_number = accepts(longhands[0], text);
        if (is_number and grow == null) {
            grow = text;
        } else if (is_number and shrink == null and basis == null) {
            // A second number is the shrink factor, and only while the
            // basis has not been written: `flex: 1 0 2` is not a thing.
            shrink = text;
        } else if (basis == null and accepts(longhands[2], text)) {
            basis = text;
        } else return .invalid;
    }
    if (grow == null) return .invalid;

    // The defaults that are not the initials.
    return set(longhands, out, grow.?, shrink orelse "1", basis orelse "0%");
}

/// `list-style`, whose one ambiguity is `none`.
///
/// It could be the image or the type, and CSS says: with one `none` and
/// neither otherwise given, it sets *both*. So `list-style: none` removes
/// the marker rather than leaving the default disc behind an absent image,
/// which is what a document writing it means.
fn listStyle(longhands: []const Id, parts: []const []const u8, out: *[max_longhands]Set) Expansion {
    std.debug.assert(longhands.len == 3); // position, image, type
    if (parts.len > 3) return .invalid;

    var found: [3]?[]const u8 = @splat(null);
    var nones: usize = 0;
    for (parts) |text| {
        if (isKeyword(text, "none")) {
            nones += 1;
            continue;
        }
        // A counter style may be any identifier -- a document may invent
        // one with `@counter-style` -- so the type will take almost
        // anything, and a second position keyword would slot into it. That
        // is what makes `list-style: inside outside` look valid, and it is
        // not: the position was already given.
        if (accepts(longhands[0], text) and found[0] != null) return .invalid;

        var placed = false;
        for (longhands, 0..) |lh, i| {
            if (found[i] != null) continue;
            if (!accepts(lh, text)) continue;
            found[i] = text;
            placed = true;
            break;
        }
        if (!placed) return .invalid;
    }

    // `none` fills whichever of image and type is still open, and both when
    // both are.
    if (nones > 0) {
        if (nones > 2) return .invalid;
        var left = nones;
        for ([_]usize{ 1, 2 }) |i| {
            if (left == 0) break;
            if (found[i] != null) continue;
            found[i] = "none";
            left -= 1;
        }
        if (left > 0) return .invalid;
        // One `none` with both open sets both, which is the rule that makes
        // `list-style: none` do what a document means by it.
        if (nones == 1 and found[1] != null and found[2] == null) found[2] = "none";
        if (nones == 1 and found[2] != null and found[1] == null) found[1] = "none";
    }

    for (longhands, found, 0..) |lh, maybe, i| {
        out[i] = .{ .id = lh, .value = maybe orelse table.initial(lh) };
    }
    return .{ .set = out[0..3] };
}

/// `font`, which needs a size and a family and will take four optional
/// words in front of them.
///
/// It is the only shorthand here that cannot be read from its parts alone,
/// because the family is *everything after the size* -- `font: 12px Foo Bar,
/// serif` has a family of four words and two of them are one name. So this
/// works in byte offsets rather than in components, which is also what keeps
/// the family a slice.
///
/// The system font keywords -- `caption`, `menu`, `status-bar` and the rest
/// -- are refused. They mean "whatever this platform uses", and a library
/// that performs no I/O cannot ask. Guessing would put a document's text in
/// the wrong face and say nothing.
fn fontShorthand(longhands: []const Id, value: []const u8, out: *[max_longhands]Set) Expansion {
    std.debug.assert(longhands.len == 7); // style, variant, weight, stretch, size, line-height, family
    if (isOneOf(value, &.{
        "caption", "icon", "menu", "message-box", "small-caption", "status-bar",
    })) return .invalid;

    const before, const after = splitAtSlash(value);

    var parts: [max_components][]const u8 = undefined;
    const n = components(before, &parts) orelse return .invalid;
    if (n == 0) return .invalid;

    // The four optional words, in any order and each at most once. Walking
    // left to right and stopping at the first thing that is none of them is
    // what finds the size, because a size is never one of them.
    var found: [4]?[]const u8 = @splat(null);
    var at: usize = 0;
    while (at < n) : (at += 1) {
        var placed = false;
        for (longhands[0..4], 0..) |lh, i| {
            if (found[i] != null) continue;
            if (!accepts(lh, parts[at])) continue;
            found[i] = parts[at];
            placed = true;
            break;
        }
        if (!placed) break;
    }
    if (at == n) return .invalid; // nothing left to be the size

    const size = parts[at];
    if (!accepts(longhands[4], size)) return .invalid;

    var line_height: []const u8 = table.initial(longhands[5]);
    var family: []const u8 = undefined;

    if (after) |rest| {
        // `12px / 1.5 serif`: the size was the last thing before the slash,
        // so anything else before it was not a prefix word.
        if (at + 1 != n) return .invalid;
        var tail: [max_components][]const u8 = undefined;
        const m = components(rest, &tail) orelse return .invalid;
        if (m == 0) return .invalid;
        line_height = tail[0];
        if (!accepts(longhands[5], line_height)) return .invalid;
        family = restAfter(rest, tail[0]);
    } else {
        family = restAfter(before, size);
    }

    family = std.mem.trim(u8, family, " \t\r\n\x0c");
    if (family.len == 0) return .invalid;
    if (!accepts(longhands[6], family)) return .invalid;

    for (longhands[0..4], found, 0..) |lh, maybe, i| {
        out[i] = .{ .id = lh, .value = maybe orelse table.initial(lh) };
    }
    out[4] = .{ .id = longhands[4], .value = size };
    out[5] = .{ .id = longhands[5], .value = line_height };
    out[6] = .{ .id = longhands[6], .value = family };
    return .{ .set = out[0..7] };
}

/// The most parts one `background` layer may be written with.
///
/// An image, a position of up to four, a slash, a size of two, a repeat of
/// two, an attachment, two boxes and a color come to fourteen; the rest is
/// room to see that a document went over.
const max_background_parts = 16;

/// `background`, in as many layers as it was written with.
///
/// A layer is read by `parseLayer`. Only the last may carry a color --
/// there is one `background-color` for the whole box, painted under every
/// layer, so a color anywhere else has nothing to set.
///
/// One layer is handed back as slices, as every other shorthand is. More
/// than one is `.build`: every layer has been read and is good, and what
/// each longhand comes to is the layers' parts joined with commas, which
/// `expandAlloc` builds.
fn background(longhands: []const Id, value: []const u8, out: *[max_longhands]Set) Expansion {
    // color, image, repeat, position, size, attachment, clip, origin
    std.debug.assert(longhands.len == 8);

    var layers: Layers = .init(value);
    var count: usize = 0;
    var last: Layer = undefined;
    while (layers.next()) |text| : (count += 1) {
        // The one before this was not the last after all.
        if (count > 0 and last.color != null) return .invalid;
        last = parseLayer(text) orelse return .invalid;
    }
    if (count > 1) return .build;

    for (longhands, last.found(), 0..) |lh, maybe, at| {
        out[at] = .{ .id = lh, .value = maybe orelse table.initial(lh) };
    }
    return .{ .set = out[0..8] };
}

/// The longhands of a layered `background`, built.
///
/// Each list longhand is the layers' values in order, each the part the
/// layer wrote or the longhand's initial value where it wrote none, joined
/// with `, ` -- so `url(a) no-repeat, url(b)` sets `background-repeat` to
/// `no-repeat, repeat`, and the count of items is the count of layers in
/// every one of them, which is how CSS pairs them up again.
/// `background-color` is not a list: it is the last layer's, or the initial.
///
/// All of it goes into one buffer, grown and then shrunk to fit, and only
/// then sliced -- shrinking can move it, and slices taken before would
/// dangle.
fn buildLayers(
    gpa: std.mem.Allocator,
    longhands: []const Id,
    value: []const u8,
    out: *[max_longhands]Set,
) std.mem.Allocator.Error!Expansion {
    std.debug.assert(longhands.len == 8);

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    var ends: [8]usize = @splat(0);
    var color: ?[]const u8 = null;

    for (longhands[1..], 1..) |lh, at| {
        var layers: Layers = .init(value);
        var first = true;
        while (layers.next()) |text| {
            // Already read once by `background`, which is what made this
            // `.build`, so every layer is known to be good.
            const layer = parseLayer(text).?;
            color = layer.color;
            if (!first) try buf.appendSlice(gpa, ", ");
            first = false;
            try buf.appendSlice(gpa, layer.found()[at] orelse table.initial(lh));
        }
        ends[at] = buf.items.len;
    }

    const built = try buf.toOwnedSlice(gpa);
    out[0] = .{ .id = longhands[0], .value = color orelse table.initial(longhands[0]) };
    var from: usize = 0;
    for (longhands[1..], 1..) |lh, at| {
        out[at] = .{ .id = lh, .value = built[from..ends[at]] };
        from = ends[at];
    }
    return .{ .set = out[0..8] };
}

/// The top-level comma-separated items of a list, each a slice of it.
///
/// Top-level because a gradient's arguments are separated by commas too, and
/// `linear-gradient(red, blue)` is one layer. An empty value is one empty
/// item, which every reader of one refuses.
const Layers = struct {
    text: []const u8,
    t: tokenizer.Tokenizer,
    from: usize = 0,
    done: bool = false,

    fn init(text: []const u8) Layers {
        return .{ .text = text, .t = .init(text) };
    }

    fn next(self: *Layers) ?[]const u8 {
        if (self.done) return null;
        var depth: usize = 0;
        while (true) {
            const tok = self.t.next();
            switch (tok.tag) {
                .eof => {
                    self.done = true;
                    return self.text[self.from..];
                },
                .comma => if (depth == 0) {
                    const item = self.text[self.from..tok.loc.start];
                    self.from = tok.loc.end;
                    return item;
                },
                .open_paren, .open_square, .open_curly, .function => depth += 1,
                .close_paren, .close_square, .close_curly => depth -|= 1,
                else => {},
            }
        }
    }
};

/// What one layer of `background` said, each null where it said nothing.
const Layer = struct {
    color: ?[]const u8 = null,
    image: ?[]const u8 = null,
    repeat: ?[]const u8 = null,
    position: ?[]const u8 = null,
    size: ?[]const u8 = null,
    attachment: ?[]const u8 = null,
    boxes: [2][]const u8 = undefined,
    box_count: usize = 0,

    /// In `background`'s longhand order: color, image, repeat, position,
    /// size, attachment, clip, origin. One box is both origin and clip; two
    /// are the origin and then the clip.
    fn found(self: Layer) [8]?[]const u8 {
        const origin: ?[]const u8 = if (self.box_count > 0) self.boxes[0] else null;
        const clip: ?[]const u8 = if (self.box_count > 1) self.boxes[1] else origin;
        return .{ self.color, self.image, self.repeat, self.position, self.size, self.attachment, clip, origin };
    }
};

/// One layer of `background`, or null when it is not one.
///
/// Every component may be left out and they come in any order, but some of
/// them are several parts long -- `left 10px top`, `repeat no-repeat` -- and
/// the size is only reachable through a slash after the position. So this
/// walks the parts and, where a position or a repeat starts, takes the
/// longest run of them that is one. A run is a slice from the start of its
/// first part to the end of its last, which keeps what the longhand is set
/// to a part of the text the document wrote, spacing and all.
fn parseLayer(text: []const u8) ?Layer {
    var parts: [max_background_parts][]const u8 = undefined;
    const n = backgroundParts(text, &parts) orelse return null;
    if (n == 0) return null;

    var layer: Layer = .{};
    var i: usize = 0;
    while (i < n) {
        const part = parts[i];
        if (layer.image == null and isBackgroundImage(part)) {
            layer.image = part;
            i += 1;
        } else if (layer.attachment == null and isOneOf(part, &.{ "scroll", "fixed", "local" })) {
            layer.attachment = part;
            i += 1;
        } else if (isOneOf(part, &visual_boxes)) {
            if (layer.box_count == layer.boxes.len) return null;
            layer.boxes[layer.box_count] = part;
            layer.box_count += 1;
            i += 1;
        } else if (layer.color == null and values.parseColor(part) != null) {
            layer.color = part;
            i += 1;
        } else if (layer.repeat == null and longestRun(parts[i..n], 2, isRepeatStyle) > 0) {
            const len = longestRun(parts[i..n], 2, isRepeatStyle);
            layer.repeat = span(text, parts[i], parts[i + len - 1]);
            i += len;
        } else if (layer.position == null and longestRun(parts[i..n], 4, isPosition) > 0) {
            const len = longestRun(parts[i..n], 4, isPosition);
            layer.position = span(text, parts[i], parts[i + len - 1]);
            i += len;
            // The size is written after the position and a slash, and is
            // reachable no other way: `background: cover` is not a size.
            if (i < n and isSlash(parts[i])) {
                i += 1;
                const size_len = longestRun(parts[i..n], 2, isBackgroundSize);
                if (size_len == 0) return null;
                layer.size = span(text, parts[i], parts[i + size_len - 1]);
                i += size_len;
            }
        } else return null;
    }
    return layer;
}

/// The parts of one `background` layer: `components`, with a top-level slash
/// as a part of its own however it is spaced, and null for a top-level comma
/// -- which `Layers` has already split at, so one here is a mistake -- as
/// well as for too many parts.
fn backgroundParts(text: []const u8, out: *[max_background_parts][]const u8) ?usize {
    var t: tokenizer.Tokenizer = .init(text);
    var tok = t.next();
    var n: usize = 0;
    var depth: usize = 0;
    var start: ?usize = null;
    var end: usize = 0;

    while (tok.tag != .eof) : (tok = t.next()) {
        const top = depth == 0;
        const slash = top and tok.tag == .delim and text[tok.loc.start] == '/';
        if (top and tok.tag == .comma) return null;
        if ((top and tok.tag == .whitespace) or slash) {
            if (start) |from| {
                if (n == out.len) return null;
                out[n] = text[from..end];
                n += 1;
                start = null;
            }
            if (slash) {
                if (n == out.len) return null;
                out[n] = text[tok.loc.start..tok.loc.end];
                n += 1;
            }
            continue;
        }
        switch (tok.tag) {
            .open_paren, .open_square, .open_curly, .function => depth += 1,
            .close_paren, .close_square, .close_curly => depth -|= 1,
            else => {},
        }
        if (start == null) start = tok.loc.start;
        end = tok.loc.end;
    }
    if (start) |from| {
        if (n == out.len) return null;
        out[n] = text[from..end];
        n += 1;
    }
    return n;
}

/// The length of the longest run at the front of `parts`, at most `most`
/// long, that `is` accepts -- or zero when not even the first part is one.
fn longestRun(parts: []const []const u8, most: usize, is: fn ([]const []const u8) bool) usize {
    var len = @min(most, parts.len);
    while (len > 0) : (len -= 1) {
        if (is(parts[0..len])) return len;
    }
    return 0;
}

/// From the start of `first` to the end of `last`, both slices of `text`.
fn span(text: []const u8, first: []const u8, last: []const u8) []const u8 {
    const from = @intFromPtr(first.ptr) - @intFromPtr(text.ptr);
    const to = @intFromPtr(last.ptr) + last.len - @intFromPtr(text.ptr);
    return text[from..to];
}

fn isSlash(part: []const u8) bool {
    return part.len == 1 and part[0] == '/';
}

const visual_boxes = [_][]const u8{ "border-box", "padding-box", "content-box" };

/// `none`, a `url()`, or one of the functions that make an image.
///
/// The functions are recognized by name and their arguments are not read:
/// what is inside a gradient is the renderer's to understand, as it always
/// has been. The `-webkit-` spellings are here because stylesheets still
/// carry them and every engine still draws them.
fn isBackgroundImage(text: []const u8) bool {
    if (isKeyword(text, "none") or values.parseUrl(text) != null) return true;
    var name = soleFunction(text) orelse return false;
    if (std.ascii.startsWithIgnoreCase(name, "-webkit-")) name = name["-webkit-".len..];
    for ([_][]const u8{
        "linear-gradient",           "radial-gradient",           "conic-gradient",
        "repeating-linear-gradient", "repeating-radial-gradient", "repeating-conic-gradient",
        "image",                     "image-set",                 "cross-fade",
        "element",                   "paint",
    }) |known| {
        if (std.ascii.eqlIgnoreCase(name, known)) return true;
    }
    return false;
}

/// The name of the function `text` is, when it is exactly one function call
/// and nothing else.
fn soleFunction(text: []const u8) ?[]const u8 {
    var t: tokenizer.Tokenizer = .init(text);
    var tok = t.next();
    while (tok.tag == .whitespace) tok = t.next();
    if (tok.tag != .function) return null;
    const name = tok.value.slice(text);

    var depth: usize = 1;
    tok = t.next();
    while (depth > 0) : (tok = t.next()) {
        switch (tok.tag) {
            .eof => return null, // it never closed
            .open_paren, .open_square, .open_curly, .function => depth += 1,
            .close_paren, .close_square, .close_curly => depth -= 1,
            else => {},
        }
    }
    while (tok.tag == .whitespace) tok = t.next();
    return if (tok.tag == .eof) name else null;
}

/// `repeat-x`, `repeat-y`, or one or two of the four that say how each axis
/// repeats.
fn isRepeatStyle(parts: []const []const u8) bool {
    const each_axis = [_][]const u8{ "repeat", "space", "round", "no-repeat" };
    return switch (parts.len) {
        1 => isOneOf(parts[0], &.{ "repeat-x", "repeat-y" }) or isOneOf(parts[0], &each_axis),
        2 => isOneOf(parts[0], &each_axis) and isOneOf(parts[1], &each_axis),
        else => false,
    };
}

/// `cover`, `contain`, or one or two of a non-negative measure or `auto`.
fn isBackgroundSize(parts: []const []const u8) bool {
    if (parts.len == 1 and isOneOf(parts[0], &.{ "cover", "contain" })) return true;
    if (parts.len == 0 or parts.len > 2) return false;
    for (parts) |part| {
        if (!isKeyword(part, "auto") and !isNonNegativeMeasure(part)) return false;
    }
    return true;
}

/// A `<bg-position>`, in any of its one to four parts -- which is
/// `values.position`'s to read, since a gradient's center is one too.
fn isPosition(parts: []const []const u8) bool {
    return values.position.fromParts(parts, .background) != null;
}

/// Whether every comma-separated item in `text` is one `is` accepts.
///
/// The background longhands are lists, one item per layer, so
/// `background-image: url(a), url(b)` is a perfectly good longhand even
/// though the shorthand that would set it is refused.
fn eachLayer(text: []const u8, is: fn ([]const []const u8) bool) bool {
    var layers: Layers = .init(text);
    while (layers.next()) |item| {
        var parts: [max_components][]const u8 = undefined;
        const n = components(item, &parts) orelse return false;
        if (n == 0 or !is(parts[0..n])) return false;
    }
    return true;
}

fn oneImage(parts: []const []const u8) bool {
    return parts.len == 1 and isBackgroundImage(parts[0]);
}

fn oneAttachment(parts: []const []const u8) bool {
    return parts.len == 1 and isOneOf(parts[0], &.{ "scroll", "fixed", "local" });
}

fn oneOrigin(parts: []const []const u8) bool {
    return parts.len == 1 and isOneOf(parts[0], &visual_boxes);
}

/// `text` is a clip and not an origin: the background is drawn only where
/// the text is, which is how gradient-filled headings are made.
fn oneClip(parts: []const []const u8) bool {
    return oneOrigin(parts) or (parts.len == 1 and isKeyword(parts[0], "text"));
}

/// Everything in `text` after `part`, which is a slice of it.
///
/// Pointer arithmetic rather than a search, because `part` came from
/// `components` and is the *same bytes* -- searching could find an earlier
/// copy of the same word.
fn restAfter(text: []const u8, part: []const u8) []const u8 {
    const offset = @intFromPtr(part.ptr) - @intFromPtr(text.ptr);
    return text[offset + part.len ..];
}

/// The text either side of a top-level `/`, or the whole of it and null.
fn splitAtSlash(text: []const u8) struct { []const u8, ?[]const u8 } {
    var t: tokenizer.Tokenizer = .init(text);
    var tok = t.next();
    var depth: usize = 0;
    while (tok.tag != .eof) : (tok = t.next()) {
        switch (tok.tag) {
            .open_paren, .open_square, .open_curly, .function => depth += 1,
            .close_paren, .close_square, .close_curly => depth -|= 1,
            .delim => if (depth == 0 and text[tok.loc.start] == '/') {
                return .{ text[0..tok.loc.start], text[tok.loc.end..] };
            },
            else => {},
        }
    }
    return .{ text, null };
}

/// The top-level space-separated parts of a value.
///
/// Top-level because a function's arguments are one part: `margin: calc(1px
/// + 2px) 0` is two values and not four, and the spaces inside the `calc()`
/// separate nothing. The tokenizer is what makes that easy -- a `(` is a
/// token and so is its `)`.
pub fn components(text: []const u8, out: *[max_components][]const u8) ?usize {
    var t: tokenizer.Tokenizer = .init(text);
    var tok = t.next();
    var n: usize = 0;
    var depth: usize = 0;
    var start: ?usize = null;
    var end: usize = 0;

    while (true) {
        if (tok.tag == .eof) break;
        if (tok.tag == .whitespace and depth == 0) {
            if (start) |from| {
                if (n == max_components) return null;
                out[n] = text[from..end];
                n += 1;
                start = null;
            }
            tok = t.next();
            continue;
        }
        switch (tok.tag) {
            .open_paren, .open_square, .open_curly, .function => depth += 1,
            .close_paren, .close_square, .close_curly => depth -|= 1,
            else => {},
        }
        if (start == null) start = tok.loc.start;
        end = tok.loc.end;
        tok = t.next();
    }
    if (start) |from| {
        if (n == max_components) return null;
        out[n] = text[from..end];
        n += 1;
    }
    return n;
}

/// Whether a value holds a `var()` anywhere in it.
///
/// Anywhere, including inside another function: `margin: calc(var(--x) * 2)`
/// is as unreadable before substitution as `margin: var(--x)` is.
pub fn holdsVar(text: []const u8) bool {
    var t: tokenizer.Tokenizer = .init(text);
    var tok = t.next();
    while (tok.tag != .eof) : (tok = t.next()) {
        if (tok.tag != .function) continue;
        if (std.ascii.eqlIgnoreCase(tok.value.slice(text), "var")) return true;
    }
    return false;
}

// -- what each longhand will take --------------------------------------------

/// Whether `text` is a value `id` can take.
///
/// Only the longhands the shorthands above set, because those are the only
/// ones anything asks about yet. A property with no rule here accepts
/// anything, which is the old behaviour: this library handed a value back as
/// the document wrote it and let the consumer decide. Narrowing that is what
/// each group of this work does, one group at a time.
pub fn accepts(id: Id, text: []const u8) bool {
    // A logical property takes exactly what the physical ones it can be do,
    // and which of them it is does not change that.
    if (table.physicalOf(id, .horizontal_tb, .ltr)) |physical| return accepts(physical, text);
    return switch (id) {
        .grid_row_start, .grid_row_end, .grid_column_start, .grid_column_end => isGridLine(text),
        .transform => values.transform.parse(text),
        .translate => values.transform.translate(text, .{}, .{}) != null,
        .rotate => values.transform.rotate(text, .{}) != null,
        .scale => values.transform.scale(text, .{}) != null,
        .transform_box => isOneOf(text, &.{ "content-box", "border-box", "fill-box", "stroke-box", "view-box" }),
        .transform_style => isOneOf(text, &.{ "flat", "preserve-3d" }),
        .backface_visibility => isOneOf(text, &.{ "visible", "hidden" }),
        .perspective => isKeyword(text, "none") or blk: {
            const m = values.parseMeasure(text) orelse break :blk false;
            break :blk m != .percentage and m.resolve(.{}, 0) >= 0;
        },
        .grid_auto_flow => gridAutoFlow(text),
        .transition_property => isKeyword(text, "none") or eachItem(text, isTransitionProperty),
        .transition_duration, .animation_duration => eachItem(text, isDuration),
        .transition_delay, .animation_delay => eachItem(text, isTime),
        .transition_timing_function, .animation_timing_function => eachItem(text, isEasing),
        .transition_behavior => eachItem(text, struct {
            fn f(t: []const u8) bool {
                return isOneOf(t, &.{ "normal", "allow-discrete" });
            }
        }.f),
        .animation_name => eachItem(text, isKeyframesName),
        .animation_iteration_count => eachItem(text, isIterationCount),
        .animation_direction => eachItem(text, struct {
            fn f(t: []const u8) bool {
                return isOneOf(t, &.{ "normal", "reverse", "alternate", "alternate-reverse" });
            }
        }.f),
        .animation_fill_mode => eachItem(text, struct {
            fn f(t: []const u8) bool {
                return isOneOf(t, &.{ "none", "forwards", "backwards", "both" });
            }
        }.f),
        .animation_play_state => eachItem(text, struct {
            fn f(t: []const u8) bool {
                return isOneOf(t, &.{ "running", "paused" });
            }
        }.f),
        .animation_composition => eachItem(text, struct {
            fn f(t: []const u8) bool {
                return isOneOf(t, &.{ "replace", "add", "accumulate" });
            }
        }.f),
        // A margin may be negative, and `auto` is what centres a box.
        .margin_top, .margin_right, .margin_bottom, .margin_left => isMeasure(text) or isKeyword(text, "auto"),
        // A padding may not be negative, and there is no `auto`.
        .padding_top, .padding_right, .padding_bottom, .padding_left => isNonNegativeMeasure(text),
        .top, .right, .bottom, .left => isMeasure(text) or isKeyword(text, "auto"),
        .border_top_width, .border_right_width, .border_bottom_width, .border_left_width => isNonNegativeMeasure(text) or
            isOneOf(text, &.{ "thin", "medium", "thick" }),
        .border_top_style, .border_right_style, .border_bottom_style, .border_left_style => isOneOf(text, &.{
            "none",   "hidden", "dotted", "dashed", "solid",
            "double", "groove", "ridge",  "inset",  "outset",
        }),
        .border_top_color, .border_right_color, .border_bottom_color, .border_left_color => values.parseColor(text) != null,
        .row_gap, .column_gap => isNonNegativeMeasure(text) or isKeyword(text, "normal"),
        .outline_width => isNonNegativeMeasure(text) or isOneOf(text, &.{ "thin", "medium", "thick" }),
        .outline_style => isOneOf(text, &.{
            "none",   "hidden", "dotted", "dashed", "solid",
            "double", "groove", "ridge",  "inset",  "outset",
            "auto",
        }),
        .outline_color => values.parseColor(text) != null or isKeyword(text, "invert"),
        .flex_direction => isOneOf(text, &.{ "row", "row-reverse", "column", "column-reverse" }),
        .flex_wrap => isOneOf(text, &.{ "nowrap", "wrap", "wrap-reverse" }),
        .flex_grow, .flex_shrink => blk: {
            const n = values.parseNumber(text) orelse break :blk false;
            break :blk n >= 0;
        },
        .flex_basis => isNonNegativeMeasure(text) or
            isOneOf(text, &.{ "auto", "content", "min-content", "max-content", "fit-content" }),
        .border_top_left_radius,
        .border_top_right_radius,
        .border_bottom_right_radius,
        .border_bottom_left_radius,
        => isRadius(text),
        .list_style_position => isOneOf(text, &.{ "inside", "outside" }),
        .list_style_image => isKeyword(text, "none") or values.parseUrl(text) != null,
        // The counter styles are an open list a document may add to with
        // `@counter-style`, so any identifier will do -- and a string is a
        // marker written out, which CSS also allows.
        .list_style_type => isIdentOrString(text),
        .font_style => isOneOf(text, &.{ "normal", "italic", "oblique" }),
        .font_variant => isOneOf(text, &.{ "normal", "small-caps" }),
        .font_weight => isOneOf(text, &.{ "normal", "bold", "bolder", "lighter" }) or blk: {
            // CSS Fonts 4 takes any number from 1 to 1000; the hundreds are
            // simply the ones anybody writes.
            const n = values.parseNumber(text) orelse break :blk false;
            break :blk n >= 1 and n <= 1000;
        },
        .font_stretch => isOneOf(text, &.{
            "normal",         "ultra-condensed", "extra-condensed", "condensed",
            "semi-condensed", "semi-expanded",   "expanded",        "extra-expanded",
            "ultra-expanded",
        }) or values.parsePercentage(text) != null,
        .font_size => isNonNegativeMeasure(text) or isOneOf(text, &.{
            "xx-small", "x-small", "small",    "medium",
            "large",    "x-large", "xx-large", "xxx-large",
            "larger",   "smaller",
        }),
        // A number here is a multiplier rather than a length, which is the
        // one place CSS gives a bare number a meaning of its own.
        .line_height => isKeyword(text, "normal") or isNonNegativeMeasure(text) or blk: {
            const n = values.parseNumber(text) orelse break :blk false;
            break :blk n >= 0;
        },
        .font_family => isFamilyList(text),
        // One color for the whole box, and a list of everything else with
        // an item per layer.
        .background_color => values.parseColor(text) != null,
        .background_image => eachLayer(text, oneImage),
        .background_repeat => eachLayer(text, isRepeatStyle),
        .background_position => eachLayer(text, isPosition),
        .background_size => eachLayer(text, isBackgroundSize),
        .background_attachment => eachLayer(text, oneAttachment),
        .background_origin => eachLayer(text, oneOrigin),
        .background_clip => eachLayer(text, oneClip),
        // Everything else is still the consumer's to judge.
        else => true,
    };
}

fn isMeasure(text: []const u8) bool {
    return values.parseMeasure(text) != null;
}

fn isNonNegativeMeasure(text: []const u8) bool {
    const m = values.parseMeasure(text) orelse return false;
    return switch (m) {
        .length => |l| l.value >= 0,
        .percentage => |p| p.value >= 0,
        // A `calc()` may come out negative and only the context knows, so it
        // is accepted here and clamped where it is used -- which is what CSS
        // says to do with one.
        .calc => true,
    };
}

/// One or two non-negative measures: a corner may be round or elliptical.
fn isRadius(text: []const u8) bool {
    var parts: [max_components][]const u8 = undefined;
    const n = components(text, &parts) orelse return false;
    if (n == 0 or n > 2) return false;
    for (parts[0..n]) |one| {
        if (!isNonNegativeMeasure(one)) return false;
    }
    return true;
}

/// A comma-separated list of family names, each an identifier, several
/// unquoted words, or a string.
///
/// `Foo Bar, serif` is two families and the first is two words, which is why
/// this counts commas rather than parts.
fn isFamilyList(text: []const u8) bool {
    var t: tokenizer.Tokenizer = .init(text);
    var tok = t.next();
    var in_name = false;
    var names: usize = 0;
    while (tok.tag != .eof) : (tok = t.next()) {
        switch (tok.tag) {
            .whitespace => {},
            .comma => {
                if (!in_name) return false; // an empty name
                in_name = false;
            },
            .ident, .string => {
                if (!in_name) names += 1;
                in_name = true;
            },
            else => return false,
        }
    }
    return in_name and names > 0;
}

fn isIdentOrString(text: []const u8) bool {
    var t: tokenizer.Tokenizer = .init(text);
    var tok = t.next();
    while (tok.tag == .whitespace) tok = t.next();
    if (tok.tag != .ident and tok.tag != .string) return false;
    tok = t.next();
    while (tok.tag == .whitespace) tok = t.next();
    return tok.tag == .eof;
}

fn isKeyword(text: []const u8, want: []const u8) bool {
    return isOneOf(text, &.{want});
}

fn isOneOf(text: []const u8, options: []const []const u8) bool {
    var t: tokenizer.Tokenizer = .init(text);
    var tok = t.next();
    while (tok.tag == .whitespace) tok = t.next();
    if (tok.tag != .ident) return false;
    const word = tok.value.slice(text);
    tok = t.next();
    while (tok.tag == .whitespace) tok = t.next();
    if (tok.tag != .eof) return false;
    for (options) |option| {
        if (std.ascii.eqlIgnoreCase(word, option)) return true;
    }
    return false;
}

// -- tests -------------------------------------------------------------------

fn expectSets(id: Id, value: []const u8, want: []const Set) !void {
    var buf: [max_longhands]Set = undefined;
    const got = expand(id, value, &buf);
    switch (got) {
        .set => |list| {
            testing.expectEqual(want.len, list.len) catch |err| {
                std.debug.print("\n  {s}: {s} set {d} longhands\n", .{ table.name(id), value, list.len });
                return err;
            };
            for (want, list) |w, g| {
                try testing.expectEqual(w.id, g.id);
                testing.expectEqualStrings(w.value, g.value) catch |err| {
                    std.debug.print("\n  {s}: {s} -> {s}\n", .{ table.name(id), value, table.name(g.id) });
                    return err;
                };
            }
        },
        else => {
            std.debug.print("\n  {s}: {s} did not expand\n", .{ table.name(id), value });
            return error.NotExpanded;
        },
    }
}

test "the one-to-four rule, in each of its four lengths" {
    try expectSets(.margin, "1px", &.{
        .{ .id = .margin_top, .value = "1px" },
        .{ .id = .margin_right, .value = "1px" },
        .{ .id = .margin_bottom, .value = "1px" },
        .{ .id = .margin_left, .value = "1px" },
    });
    // Two: top and bottom, then left and right -- which is what `0 auto`
    // means and why it centres a box.
    try expectSets(.margin, "0 auto", &.{
        .{ .id = .margin_top, .value = "0" },
        .{ .id = .margin_right, .value = "auto" },
        .{ .id = .margin_bottom, .value = "0" },
        .{ .id = .margin_left, .value = "auto" },
    });
    // Three: top, then left and right, then bottom.
    try expectSets(.padding, "1px 2px 3px", &.{
        .{ .id = .padding_top, .value = "1px" },
        .{ .id = .padding_right, .value = "2px" },
        .{ .id = .padding_bottom, .value = "3px" },
        .{ .id = .padding_left, .value = "2px" },
    });
    // Four: clockwise from the top.
    try expectSets(.padding, "1px 2px 3px 4px", &.{
        .{ .id = .padding_top, .value = "1px" },
        .{ .id = .padding_right, .value = "2px" },
        .{ .id = .padding_bottom, .value = "3px" },
        .{ .id = .padding_left, .value = "4px" },
    });

    try expectSets(.inset, "0", &.{
        .{ .id = .top, .value = "0" },
        .{ .id = .right, .value = "0" },
        .{ .id = .bottom, .value = "0" },
        .{ .id = .left, .value = "0" },
    });
    try expectSets(.border_style, "solid dashed", &.{
        .{ .id = .border_top_style, .value = "solid" },
        .{ .id = .border_right_style, .value = "dashed" },
        .{ .id = .border_bottom_style, .value = "solid" },
        .{ .id = .border_left_style, .value = "dashed" },
    });
    try expectSets(.border_color, "red", &.{
        .{ .id = .border_top_color, .value = "red" },
        .{ .id = .border_right_color, .value = "red" },
        .{ .id = .border_bottom_color, .value = "red" },
        .{ .id = .border_left_color, .value = "red" },
    });

    // `gap` is two rather than four: row, then column.
    try expectSets(.gap, "1px", &.{
        .{ .id = .row_gap, .value = "1px" },
        .{ .id = .column_gap, .value = "1px" },
    });
    try expectSets(.gap, "1px 2px", &.{
        .{ .id = .row_gap, .value = "1px" },
        .{ .id = .column_gap, .value = "2px" },
    });
}

test "every value handed back is a slice of the text it came from" {
    // The library's oldest promise, through a layer that looks like it would
    // have to break it: a value comes back as the document wrote it. It is
    // also why expansion needs no allocator.
    const text = "1px 2px 3px 4px";
    var buf: [max_longhands]Set = undefined;
    const got = expand(.margin, text, &buf).set;
    for (got) |s| {
        const inside = @intFromPtr(s.value.ptr) >= @intFromPtr(text.ptr) and
            @intFromPtr(s.value.ptr) + s.value.len <= @intFromPtr(text.ptr) + text.len;
        try testing.expect(inside);
    }
}

test "a longhand expands to itself, so a caller need not ask which it has" {
    try expectSets(.margin_top, "1px", &.{.{ .id = .margin_top, .value = "1px" }});
    try expectSets(.color, "red", &.{.{ .id = .color, .value = "red" }});
    // And a value the longhand cannot take is invalid, not passed through.
    var buf: [max_longhands]Set = undefined;
    try testing.expectEqual(Expansion.invalid, expand(.padding_top, "-1px", &buf));
}

test "a `var()` cannot be expanded and says so" {
    var buf: [max_longhands]Set = undefined;
    // It might set one longhand or four, and which it is cannot be known
    // until substitution has happened. A tag rather than a wrong list.
    try testing.expectEqual(Expansion.pending, expand(.margin, "var(--x)", &buf));
    try testing.expectEqual(Expansion.pending, expand(.margin, "0 var(--x)", &buf));
    // Anywhere in it, including inside another function.
    try testing.expectEqual(Expansion.pending, expand(.margin, "calc(var(--x) * 2)", &buf));
    // A longhand holding one is equally unreadable.
    try testing.expectEqual(Expansion.pending, expand(.color, "var(--c)", &buf));
    // And a function that merely looks like it is not one.
    try testing.expect(!holdsVar("calc(1px)"));
    try testing.expect(!holdsVar("variable"));
    try testing.expect(holdsVar("VAR(--x)"));
}

test "a value a longhand cannot take makes the whole shorthand invalid" {
    var buf: [max_longhands]Set = undefined;
    // One bad component invalidates the declaration rather than the
    // component: CSS 2.1 §4.2 drops it and reads on, which is what keeps
    // half a `margin` from being applied.
    try testing.expectEqual(Expansion.invalid, expand(.margin, "1px red", &buf));
    try testing.expectEqual(Expansion.invalid, expand(.padding, "1px -2px", &buf));
    try testing.expectEqual(Expansion.invalid, expand(.padding, "auto", &buf));
    try testing.expectEqual(Expansion.invalid, expand(.border_style, "wiggly", &buf));
    try testing.expectEqual(Expansion.invalid, expand(.border_color, "notacolour", &buf));
    try testing.expectEqual(Expansion.invalid, expand(.gap, "-1px", &buf));
    // Too many parts, and none at all.
    try testing.expectEqual(Expansion.invalid, expand(.margin, "1px 2px 3px 4px 5px", &buf));
    try testing.expectEqual(Expansion.invalid, expand(.gap, "1px 2px 3px", &buf));
    try testing.expectEqual(Expansion.invalid, expand(.margin, "", &buf));
    try testing.expectEqual(Expansion.invalid, expand(.margin, "   ", &buf));

    // A margin may be negative and a padding may not, which is the
    // difference between the two rules and the reason they are separate.
    try expectSets(.margin, "-1px", &.{
        .{ .id = .margin_top, .value = "-1px" },
        .{ .id = .margin_right, .value = "-1px" },
        .{ .id = .margin_bottom, .value = "-1px" },
        .{ .id = .margin_left, .value = "-1px" },
    });
}

test "`container` is a name and, after a slash, a type" {
    try expectSets(.container, "card / inline-size", &.{
        .{ .id = .container_name, .value = "card" },
        .{ .id = .container_type, .value = "inline-size" },
    });
    try expectSets(.container, "sidebar main", &.{
        .{ .id = .container_name, .value = "sidebar main" },
        .{ .id = .container_type, .value = "normal" },
    });
    var buf: [16]Set = undefined;
    try testing.expectEqual(Expansion.invalid, expand(.container, "/ size", &buf));
    try testing.expectEqual(Expansion.invalid, expand(.container, "a / b / c", &buf));
}

test "a math function is a measure wherever one is taken" {
    // `min()`, `max()` and `clamp()` are what a responsive sheet writes, and
    // one that a shorthand refused would take the whole declaration with it.
    try expectSets(.padding, "clamp(1rem, 2vw, 3rem) min(10px, 1em)", &.{
        .{ .id = .padding_top, .value = "clamp(1rem, 2vw, 3rem)" },
        .{ .id = .padding_right, .value = "min(10px, 1em)" },
        .{ .id = .padding_bottom, .value = "clamp(1rem, 2vw, 3rem)" },
        .{ .id = .padding_left, .value = "min(10px, 1em)" },
    });
    // One that is a number rather than a length is not a measure.
    var buf: [16]Set = undefined;
    try testing.expectEqual(Expansion.invalid, expand(.margin, "min(1, 2)", &buf));
}

test "the parts of a value are top-level, so a function is one part" {
    var parts: [max_components][]const u8 = undefined;

    const n = components("calc(1px + 2px) 0", &parts).?;
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expectEqualStrings("calc(1px + 2px)", parts[0]);
    try testing.expectEqualStrings("0", parts[1]);

    // The spaces inside the `calc()` separate nothing, so this is two
    // values and not four.
    try expectSets(.margin, "calc(1px + 2px) 0", &.{
        .{ .id = .margin_top, .value = "calc(1px + 2px)" },
        .{ .id = .margin_right, .value = "0" },
        .{ .id = .margin_bottom, .value = "calc(1px + 2px)" },
        .{ .id = .margin_left, .value = "0" },
    });

    try testing.expectEqual(@as(usize, 0), components("", &parts).?);
    try testing.expectEqual(@as(usize, 0), components("   ", &parts).?);
    try testing.expectEqual(@as(usize, 1), components("  1px  ", &parts).?);
    // More parts than there is room for is "not a valid value" rather than
    // a truncated read.
    try testing.expectEqual(@as(?usize, null), components("1 2 3 4 5 6 7 8 9", &parts));
}

test "`border-top` takes its three parts in any order" {
    // A width, a style and a colour cannot be mistaken for each other, so
    // the order they are written in does not matter.
    for ([_][]const u8{
        "1px solid red",
        "solid 1px red",
        "red solid 1px",
        "solid red 1px",
    }) |text| {
        try expectSets(.border_top, text, &.{
            .{ .id = .border_top_width, .value = "1px" },
            .{ .id = .border_top_style, .value = "solid" },
            .{ .id = .border_top_color, .value = "red" },
        });
    }

    // What is left out is set to its *initial* value rather than left
    // alone, which is the part of the rule that surprises people: `border:
    // red` sets the style to `none`, so nothing is drawn.
    try expectSets(.border_top, "red", &.{
        .{ .id = .border_top_width, .value = "medium" },
        .{ .id = .border_top_style, .value = "none" },
        .{ .id = .border_top_color, .value = "red" },
    });
    try expectSets(.border_left, "solid", &.{
        .{ .id = .border_left_width, .value = "medium" },
        .{ .id = .border_left_style, .value = "solid" },
        .{ .id = .border_left_color, .value = "currentcolor" },
    });

    var buf: [max_longhands]Set = undefined;
    // The same part twice fills one slot and then fits nothing.
    try testing.expectEqual(Expansion.invalid, expand(.border_top, "1px 2px", &buf));
    try testing.expectEqual(Expansion.invalid, expand(.border_top, "solid dashed", &buf));
    try testing.expectEqual(Expansion.invalid, expand(.border_top, "1px solid red blue", &buf));
    try testing.expectEqual(Expansion.invalid, expand(.border_top, "wiggly", &buf));
}

test "`border` is the same three on each of the four sides" {
    var buf: [max_longhands]Set = undefined;
    const got = expand(.border, "1px solid red", &buf);
    const list = got.set;
    try testing.expectEqual(@as(usize, 12), list.len);
    for (list) |s| {
        const want: []const u8 = switch (s.id) {
            .border_top_width, .border_right_width, .border_bottom_width, .border_left_width => "1px",
            .border_top_style, .border_right_style, .border_bottom_style, .border_left_style => "solid",
            else => "red",
        };
        testing.expectEqualStrings(want, s.value) catch |err| {
            std.debug.print("\n  border: {s} -> {s}\n", .{ table.name(s.id), s.value });
            return err;
        };
    }

    // `1px 2px` is not "one width on the top and another on the right" --
    // `border` says the same thing on every side, so a second width has
    // nothing to fill.
    try testing.expectEqual(Expansion.invalid, expand(.border, "1px 2px", &buf));

    // And the initial values reach all twelve.
    const bare = expand(.border, "red", &buf).set;
    for (bare) |s| {
        switch (s.id) {
            .border_top_style, .border_right_style, .border_bottom_style, .border_left_style => {
                try testing.expectEqualStrings("none", s.value);
            },
            else => {},
        }
    }
}

test "`outline` and `flex-flow` take their parts in any order too" {
    try expectSets(.outline, "1px solid red", &.{
        .{ .id = .outline_width, .value = "1px" },
        .{ .id = .outline_style, .value = "solid" },
        .{ .id = .outline_color, .value = "red" },
    });
    // `invert` is a colour only an outline has.
    try expectSets(.outline, "invert", &.{
        .{ .id = .outline_width, .value = "medium" },
        .{ .id = .outline_style, .value = "none" },
        .{ .id = .outline_color, .value = "invert" },
    });

    try expectSets(.flex_flow, "column wrap", &.{
        .{ .id = .flex_direction, .value = "column" },
        .{ .id = .flex_wrap, .value = "wrap" },
    });
    try expectSets(.flex_flow, "wrap column", &.{
        .{ .id = .flex_direction, .value = "column" },
        .{ .id = .flex_wrap, .value = "wrap" },
    });
    try expectSets(.flex_flow, "wrap", &.{
        .{ .id = .flex_direction, .value = "row" },
        .{ .id = .flex_wrap, .value = "wrap" },
    });

    var buf: [max_longhands]Set = undefined;
    try testing.expectEqual(Expansion.invalid, expand(.flex_flow, "row column", &buf));
    try testing.expectEqual(Expansion.invalid, expand(.flex_flow, "sideways", &buf));
}

fn expectBackground(value: []const u8, want: struct {
    color: []const u8 = "transparent",
    image: []const u8 = "none",
    repeat: []const u8 = "repeat",
    position: []const u8 = "0% 0%",
    size: []const u8 = "auto",
    attachment: []const u8 = "scroll",
    clip: []const u8 = "border-box",
    origin: []const u8 = "padding-box",
}) !void {
    try expectSets(.background, value, &.{
        .{ .id = .background_color, .value = want.color },
        .{ .id = .background_image, .value = want.image },
        .{ .id = .background_repeat, .value = want.repeat },
        .{ .id = .background_position, .value = want.position },
        .{ .id = .background_size, .value = want.size },
        .{ .id = .background_attachment, .value = want.attachment },
        .{ .id = .background_clip, .value = want.clip },
        .{ .id = .background_origin, .value = want.origin },
    });
}

test "`background` sets all eight, and what it leaves out is initial" {
    // The commonest two: a color alone, and an image alone. Each sets the
    // other to its initial value, which is how `background: red` clears an
    // image an earlier rule set.
    try expectBackground("red", .{ .color = "red" });
    try expectBackground("url(a.png)", .{ .image = "url(a.png)" });
    try expectBackground("none", .{});

    try expectBackground("#fff url(\"a.png\") no-repeat fixed", .{
        .color = "#fff",
        .image = "url(\"a.png\")",
        .repeat = "no-repeat",
        .attachment = "fixed",
    });
    // Any order.
    try expectBackground("no-repeat url(a.png) #fff", .{
        .color = "#fff",
        .image = "url(a.png)",
        .repeat = "no-repeat",
    });
    // A gradient is an image, and its arguments are not read.
    try expectBackground("linear-gradient(to right, red 0%, blue 100%)", .{
        .image = "linear-gradient(to right, red 0%, blue 100%)",
    });
    try expectBackground("-webkit-linear-gradient(top, red, blue) red", .{
        .color = "red",
        .image = "-webkit-linear-gradient(top, red, blue)",
    });
    // Any Color 4 color, which used to make the whole shorthand invalid
    // because the color could not be read.
    try expectBackground("oklch(70% 0.1 200) url(a)", .{ .color = "oklch(70% 0.1 200)", .image = "url(a)" });
    try expectBackground("color(display-p3 1 0 0)", .{ .color = "color(display-p3 1 0 0)" });
    // The `url()` that started this: a data URL is one part.
    try expectBackground("url(data:image/png;base64,iVBORw0KGgo=) center", .{
        .image = "url(data:image/png;base64,iVBORw0KGgo=)",
        .position = "center",
    });
}

test "`background`'s position and repeat are runs of parts, kept as written" {
    try expectBackground("url(a) left top", .{ .image = "url(a)", .position = "left top" });
    // Two keywords say which axis they are, so either way round.
    try expectBackground("top left", .{ .position = "top left" });
    try expectBackground("10px 50%", .{ .position = "10px 50%" });
    // Offsets from an edge, three and four parts.
    try expectBackground("right 10px bottom 20px red", .{ .color = "red", .position = "right 10px bottom 20px" });
    try expectBackground("left 10px top", .{ .position = "left 10px top" });
    try expectBackground("center bottom 5px", .{ .position = "center bottom 5px" });
    // The run is a slice of the text, so the spacing inside it survives.
    try expectBackground("left   top", .{ .position = "left   top" });

    try expectBackground("repeat-x", .{ .repeat = "repeat-x" });
    try expectBackground("space round", .{ .repeat = "space round" });
}

test "`background`'s size is only reachable after the position and a slash" {
    try expectBackground("url(a) center / cover", .{
        .image = "url(a)",
        .position = "center",
        .size = "cover",
    });
    // Spaced or not.
    try expectBackground("center/contain", .{ .position = "center", .size = "contain" });
    try expectBackground("0 0/50% auto no-repeat", .{
        .repeat = "no-repeat",
        .position = "0 0",
        .size = "50% auto",
    });

    var buf: [max_longhands]Set = undefined;
    // Without a position there is nothing for the size to follow, and
    // `cover` alone is not a size.
    try testing.expectEqual(Expansion.invalid, expand(.background, "cover", &buf));
    try testing.expectEqual(Expansion.invalid, expand(.background, "/ cover", &buf));
    try testing.expectEqual(Expansion.invalid, expand(.background, "center /", &buf));
    try testing.expectEqual(Expansion.invalid, expand(.background, "center / -1px", &buf));
    try testing.expectEqual(Expansion.invalid, expand(.background, "center / cover / cover", &buf));
}

test "`background`'s one box is both origin and clip, and two are each" {
    try expectBackground("content-box", .{ .origin = "content-box", .clip = "content-box" });
    try expectBackground("content-box padding-box", .{ .origin = "content-box", .clip = "padding-box" });
    // They need not be next to each other.
    try expectBackground("border-box red content-box", .{
        .color = "red",
        .origin = "border-box",
        .clip = "content-box",
    });

    var buf: [max_longhands]Set = undefined;
    try testing.expectEqual(Expansion.invalid, expand(.background, "border-box border-box border-box", &buf));
}

test "what `background` will not take" {
    var buf: [max_longhands]Set = undefined;
    for ([_][]const u8{
        // A color anywhere but the last layer, and a layer that is empty.
        "red, url(a)",
        "url(a) red, url(b)",
        "url(a),",
        ", url(a)",
        "url(a),,url(b)",
        // A bad layer spoils the rest.
        "url(a), wiggly",
        // Two of what there is one of.
        "red blue",
        "url(a) url(b)",
        "fixed scroll",
        "repeat-x repeat-y",
        "left top right",
        // Parts that are nothing.
        "wiggly",
        "notafunction(1)",
        "",
        "   ",
        // A position that is not one: `center` has no edge to be offset from.
        "center 10px left",
    }) |text| {
        testing.expectEqual(Expansion.invalid, expand(.background, text, &buf)) catch |err| {
            std.debug.print("\n  background: {s} expanded and should not have\n", .{text});
            return err;
        };
    }
    try testing.expectEqual(Expansion.pending, expand(.background, "var(--bg) no-repeat", &buf));
    try testing.expectEqual(Expansion.pending, expand(.background, "url(a), var(--bg)", &buf));
}

fn expectLayered(value: []const u8, want: [8][]const u8) !void {
    var buf: [max_longhands]Set = undefined;
    try testing.expectEqual(Expansion.build, expand(.background, value, &buf));

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = (try expandAlloc(arena.allocator(), .background, value, &buf)).set;
    try testing.expectEqual(@as(usize, 8), got.len);
    for (got, want, table.def(.background).longhands) |g, w, lh| {
        try testing.expectEqual(lh, g.id);
        testing.expectEqualStrings(w, g.value) catch |err| {
            std.debug.print("\n  background: {s} -> {s}\n", .{ value, table.name(g.id) });
            return err;
        };
        // What was built is what the longhand, as a list, would take.
        try testing.expect(accepts(g.id, g.value));
    }
}

test "a layered `background` is valid, and its longhands are built" {
    // color, image, repeat, position, size, attachment, clip, origin
    //
    // Every list comes out with an item per layer, what a layer left out
    // filled with the initial -- which is how CSS pairs the lists back up
    // into layers, so a missing item would shift every one after it.
    try expectLayered("url(a) no-repeat, url(b)", .{
        "transparent",
        "url(a), url(b)",
        "no-repeat, repeat",
        "0% 0%, 0% 0%",
        "auto, auto",
        "scroll, scroll",
        "border-box, border-box",
        "padding-box, padding-box",
    });
    // The color belongs to the last layer and is not a list.
    try expectLayered("linear-gradient(red, blue) center / cover, url(b) left top repeat-x fixed content-box #fff", .{
        "#fff",
        "linear-gradient(red, blue), url(b)",
        "repeat, repeat-x",
        "center, left top",
        "cover, auto",
        "scroll, fixed",
        "border-box, content-box",
        "padding-box, content-box",
    });
    // A layer that is only a color is still a layer, with an image of
    // `none`.
    try expectLayered("url(a), red", .{
        "red",
        "url(a), none",
        "repeat, repeat",
        "0% 0%, 0% 0%",
        "auto, auto",
        "scroll, scroll",
        "border-box, border-box",
        "padding-box, padding-box",
    });
}

test "`expandAlloc` is `expand` for everything but a layered `background`" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buf: [max_longhands]Set = undefined;

    // One layer is still slices of the text, and nothing is allocated.
    const one = "url(a) no-repeat";
    const got = (try expandAlloc(arena.allocator(), .background, one, &buf)).set;
    try testing.expectEqualStrings("url(a)", got[1].value);
    try testing.expect(@intFromPtr(got[1].value.ptr) == @intFromPtr(one.ptr));
    try testing.expectEqual(@as(usize, 0), arena.queryCapacity());

    try testing.expectEqual(Expansion.pending, try expandAlloc(arena.allocator(), .background, "var(--x), url(a)", &buf));
    try testing.expectEqual(Expansion.invalid, try expandAlloc(arena.allocator(), .background, "red, url(a)", &buf));
    try testing.expectEqualStrings("auto", (try expandAlloc(arena.allocator(), .margin, "0 auto", &buf)).set[1].value);
}

test "building layers frees what it built when it runs out of memory" {
    var buf: [max_longhands]Set = undefined;
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator, out: *[max_longhands]Set) !void {
            const got = (try expandAlloc(gpa, .background, "url(a) no-repeat, url(b) center / cover, red", out)).set;
            // Not an arena here, so the one allocation is given back by
            // hand: it starts where the first list longhand does.
            const start = got[1].value.ptr;
            const end = got[7].value.ptr + got[7].value.len;
            gpa.free(start[0 .. end - start]);
        }
    }.run, .{&buf});
}

test "the background longhands are lists, one item per layer" {
    try testing.expect(accepts(.background_image, "url(a), linear-gradient(red, blue), none"));
    try testing.expect(accepts(.background_position, "left top, 10px 20px, right 5px bottom"));
    try testing.expect(accepts(.background_size, "cover, 50% auto"));
    try testing.expect(accepts(.background_repeat, "no-repeat, repeat-x"));
    try testing.expect(accepts(.background_clip, "text"));
    try testing.expect(!accepts(.background_origin, "text"));
    try testing.expect(!accepts(.background_image, "url(a),"));
    try testing.expect(!accepts(.background_image, "url(a) url(b)"));
    try testing.expect(!accepts(.background_position, "left left"));
    // A color is one for the whole box, not one per layer.
    try testing.expect(!accepts(.background_color, "red, blue"));
}

test "`flex`'s omitted parts are not its longhands' initial values" {
    // The one place in CSS where a shorthand's defaults and its longhands'
    // initials disagree, and it disagrees on purpose: `flex-basis` starts
    // as `auto`, but `flex: 1` means `1 1 0%` -- an item that says how much
    // it grows almost never wants its content's size as the starting point.
    try expectSets(.flex, "1", &.{
        .{ .id = .flex_grow, .value = "1" },
        .{ .id = .flex_shrink, .value = "1" },
        .{ .id = .flex_basis, .value = "0%" },
    });
    try testing.expectEqualStrings("auto", table.initial(.flex_basis));

    // The three keyword forms, each of which CSS spells out.
    try expectSets(.flex, "none", &.{
        .{ .id = .flex_grow, .value = "0" },
        .{ .id = .flex_shrink, .value = "0" },
        .{ .id = .flex_basis, .value = "auto" },
    });
    try expectSets(.flex, "auto", &.{
        .{ .id = .flex_grow, .value = "1" },
        .{ .id = .flex_shrink, .value = "1" },
        .{ .id = .flex_basis, .value = "auto" },
    });
    try expectSets(.flex, "initial", &.{
        .{ .id = .flex_grow, .value = "0" },
        .{ .id = .flex_shrink, .value = "1" },
        .{ .id = .flex_basis, .value = "auto" },
    });

    // Two numbers are grow and shrink; a number and a length are grow and
    // basis; three are all of them.
    try expectSets(.flex, "2 3", &.{
        .{ .id = .flex_grow, .value = "2" },
        .{ .id = .flex_shrink, .value = "3" },
        .{ .id = .flex_basis, .value = "0%" },
    });
    try expectSets(.flex, "2 100px", &.{
        .{ .id = .flex_grow, .value = "2" },
        .{ .id = .flex_shrink, .value = "1" },
        .{ .id = .flex_basis, .value = "100px" },
    });
    try expectSets(.flex, "2 3 100px", &.{
        .{ .id = .flex_grow, .value = "2" },
        .{ .id = .flex_shrink, .value = "3" },
        .{ .id = .flex_basis, .value = "100px" },
    });
    try expectSets(.flex, "1 1 auto", &.{
        .{ .id = .flex_grow, .value = "1" },
        .{ .id = .flex_shrink, .value = "1" },
        .{ .id = .flex_basis, .value = "auto" },
    });

    // The grammar is `<grow> <shrink>? || <basis>`, and `||` means either
    // order -- so a basis written first is valid, which is easy to assume it
    // is not.
    try expectSets(.flex, "100px 1", &.{
        .{ .id = .flex_grow, .value = "1" },
        .{ .id = .flex_shrink, .value = "1" },
        .{ .id = .flex_basis, .value = "100px" },
    });

    var buf: [max_longhands]Set = undefined;
    // A negative factor is not one, which needs asking `accepts` rather
    // than "is it a number".
    try testing.expectEqual(Expansion.invalid, expand(.flex, "-1", &buf));
    try testing.expectEqual(Expansion.invalid, expand(.flex, "1 -1", &buf));
    try testing.expectEqual(Expansion.invalid, expand(.flex, "1 0 2", &buf));
    try testing.expectEqual(Expansion.invalid, expand(.flex, "1 2 3 4", &buf));
    try testing.expectEqual(Expansion.invalid, expand(.flex, "wiggly", &buf));
}

test "`border-radius` takes the corners" {
    // Corners take the same shape as sides because the table lists them
    // clockwise from the top left, which puts the opposite pairs where
    // sides put theirs.
    try expectSets(.border_radius, "4px", &.{
        .{ .id = .border_top_left_radius, .value = "4px" },
        .{ .id = .border_top_right_radius, .value = "4px" },
        .{ .id = .border_bottom_right_radius, .value = "4px" },
        .{ .id = .border_bottom_left_radius, .value = "4px" },
    });
    try expectSets(.border_radius, "1px 2px", &.{
        .{ .id = .border_top_left_radius, .value = "1px" },
        .{ .id = .border_top_right_radius, .value = "2px" },
        .{ .id = .border_bottom_right_radius, .value = "1px" },
        .{ .id = .border_bottom_left_radius, .value = "2px" },
    });
    try expectSets(.border_radius, "1px 2px 3px", &.{
        .{ .id = .border_top_left_radius, .value = "1px" },
        .{ .id = .border_top_right_radius, .value = "2px" },
        .{ .id = .border_bottom_right_radius, .value = "3px" },
        .{ .id = .border_bottom_left_radius, .value = "2px" },
    });

    var buf: [max_longhands]Set = undefined;
    try testing.expectEqual(Expansion.invalid, expand(.border_radius, "-1px", &buf));
    try testing.expectEqual(Expansion.invalid, expand(.border_radius, "auto", &buf));
    try testing.expectEqual(Expansion.invalid, expand(.border_radius, "1px 2px 3px 4px 5px", &buf));
    // A corner longhand does take two values, which is how an ellipse is
    // written once it is one.
    try expectSets(.border_top_left_radius, "10px 20px", &.{
        .{ .id = .border_top_left_radius, .value = "10px 20px" },
    });
}

fn expectRadius(value: []const u8, want: [4][]const u8) !void {
    var buf: [max_longhands]Set = undefined;
    try testing.expectEqual(Expansion.build, expand(.border_radius, value, &buf));

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = (try expandAlloc(arena.allocator(), .border_radius, value, &buf)).set;
    try testing.expectEqual(@as(usize, 4), got.len);
    for (got, want, table.def(.border_radius).longhands) |g, w, lh| {
        try testing.expectEqual(lh, g.id);
        testing.expectEqualStrings(w, g.value) catch |err| {
            std.debug.print("\n  border-radius: {s} -> {s}\n", .{ value, table.name(g.id) });
            return err;
        };
        try testing.expect(accepts(g.id, g.value));
    }
}

test "an elliptical `border-radius` is built, a corner at a time" {
    // top left, top right, bottom right, bottom left -- each the horizontal
    // radius and then the vertical one.
    try expectRadius("10px / 20px", .{ "10px 20px", "10px 20px", "10px 20px", "10px 20px" });
    // Each side is spread by the one-to-four rule on its own, so the two
    // need not have the same number of parts.
    try expectRadius("10px 5px / 20px", .{ "10px 20px", "5px 20px", "10px 20px", "5px 20px" });
    try expectRadius("1px 2px 3px 4px / 5px 6px 7px 8px", .{ "1px 5px", "2px 6px", "3px 7px", "4px 8px" });
    try expectRadius("1px 2px 3px/4px", .{ "1px 4px", "2px 4px", "3px 4px", "2px 4px" });
    try expectRadius("50% / calc(10px + 5%)", .{
        "50% calc(10px + 5%)", "50% calc(10px + 5%)",
        "50% calc(10px + 5%)", "50% calc(10px + 5%)",
    });

    var buf: [max_longhands]Set = undefined;
    for ([_][]const u8{
        "/ 20px",
        "10px /",
        "10px / 20px / 30px",
        "10px / 20px/30px",
        "10px / -20px",
        "10px / 1px 2px 3px 4px 5px",
        "10px // 20px",
    }) |text| {
        testing.expectEqual(Expansion.invalid, expand(.border_radius, text, &buf)) catch |err| {
            std.debug.print("\n  border-radius: {s} expanded and should not have\n", .{text});
            return err;
        };
    }
}

test "building a radius frees what it built when it runs out of memory" {
    var buf: [max_longhands]Set = undefined;
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator, out: *[max_longhands]Set) !void {
            const got = (try expandAlloc(gpa, .border_radius, "1px 2px / 3px", out)).set;
            const start = got[0].value.ptr;
            const end = got[3].value.ptr + got[3].value.len;
            gpa.free(start[0 .. end - start]);
        }
    }.run, .{&buf});
}

test "`list-style`'s one ambiguity is `none`" {
    try expectSets(.list_style, "inside", &.{
        .{ .id = .list_style_position, .value = "inside" },
        .{ .id = .list_style_image, .value = "none" },
        .{ .id = .list_style_type, .value = "disc" },
    });
    try expectSets(.list_style, "square inside", &.{
        .{ .id = .list_style_position, .value = "inside" },
        .{ .id = .list_style_image, .value = "none" },
        .{ .id = .list_style_type, .value = "square" },
    });
    try expectSets(.list_style, "url(dot.png) outside", &.{
        .{ .id = .list_style_position, .value = "outside" },
        .{ .id = .list_style_image, .value = "url(dot.png)" },
        .{ .id = .list_style_type, .value = "disc" },
    });

    // One `none` with both open sets *both*, which is what a document
    // writing `list-style: none` means -- not the default disc left behind
    // an absent image.
    try expectSets(.list_style, "none", &.{
        .{ .id = .list_style_position, .value = "outside" },
        .{ .id = .list_style_image, .value = "none" },
        .{ .id = .list_style_type, .value = "none" },
    });
    // With the type already given, a `none` is the image.
    try expectSets(.list_style, "none square", &.{
        .{ .id = .list_style_position, .value = "outside" },
        .{ .id = .list_style_image, .value = "none" },
        .{ .id = .list_style_type, .value = "square" },
    });

    var buf: [max_longhands]Set = undefined;
    try testing.expectEqual(Expansion.invalid, expand(.list_style, "inside outside", &buf));
    try testing.expectEqual(Expansion.invalid, expand(.list_style, "none none none", &buf));
}

test "`font` needs a size and a family, and takes four words in front" {
    try expectSets(.font, "12px serif", &.{
        .{ .id = .font_style, .value = "normal" },
        .{ .id = .font_variant, .value = "normal" },
        .{ .id = .font_weight, .value = "normal" },
        .{ .id = .font_stretch, .value = "normal" },
        .{ .id = .font_size, .value = "12px" },
        .{ .id = .line_height, .value = "normal" },
        .{ .id = .font_family, .value = "serif" },
    });

    // The four optional words, in any order.
    for ([_][]const u8{
        "italic small-caps bold condensed 12px serif",
        "bold italic condensed small-caps 12px serif",
        "condensed bold small-caps italic 12px serif",
    }) |text| {
        try expectSets(.font, text, &.{
            .{ .id = .font_style, .value = "italic" },
            .{ .id = .font_variant, .value = "small-caps" },
            .{ .id = .font_weight, .value = "bold" },
            .{ .id = .font_stretch, .value = "condensed" },
            .{ .id = .font_size, .value = "12px" },
            .{ .id = .line_height, .value = "normal" },
            .{ .id = .font_family, .value = "serif" },
        });
    }

    // The family is *everything after the size*, which is why this works in
    // byte offsets rather than in parts: two of these words are one name.
    try expectSets(.font, "12px Foo Bar, serif", &.{
        .{ .id = .font_style, .value = "normal" },
        .{ .id = .font_variant, .value = "normal" },
        .{ .id = .font_weight, .value = "normal" },
        .{ .id = .font_stretch, .value = "normal" },
        .{ .id = .font_size, .value = "12px" },
        .{ .id = .line_height, .value = "normal" },
        .{ .id = .font_family, .value = "Foo Bar, serif" },
    });
    try expectSets(.font, "bold 2em \"Some Face\", sans-serif", &.{
        .{ .id = .font_style, .value = "normal" },
        .{ .id = .font_variant, .value = "normal" },
        .{ .id = .font_weight, .value = "bold" },
        .{ .id = .font_stretch, .value = "normal" },
        .{ .id = .font_size, .value = "2em" },
        .{ .id = .line_height, .value = "normal" },
        .{ .id = .font_family, .value = "\"Some Face\", sans-serif" },
    });
}

test "`font`'s line height comes after a slash, spaced or not" {
    const want = [_]Set{
        .{ .id = .font_style, .value = "normal" },
        .{ .id = .font_variant, .value = "normal" },
        .{ .id = .font_weight, .value = "normal" },
        .{ .id = .font_stretch, .value = "normal" },
        .{ .id = .font_size, .value = "12px" },
        .{ .id = .line_height, .value = "1.5" },
        .{ .id = .font_family, .value = "serif" },
    };
    // The tokenizer makes `12px/1.5` three tokens and no whitespace, so
    // finding the slash has to be a token-level question rather than a
    // question about the parts.
    try expectSets(.font, "12px/1.5 serif", &want);
    try expectSets(.font, "12px / 1.5 serif", &want);
    try expectSets(.font, "12px /1.5 serif", &want);
    try expectSets(.font, "12px/ 1.5 serif", &want);

    // A bare number is a multiplier, which is the one place CSS gives one a
    // meaning of its own -- and a length or `normal` work too.
    try expectSets(.font, "12px/20px serif", &.{
        .{ .id = .font_style, .value = "normal" },
        .{ .id = .font_variant, .value = "normal" },
        .{ .id = .font_weight, .value = "normal" },
        .{ .id = .font_stretch, .value = "normal" },
        .{ .id = .font_size, .value = "12px" },
        .{ .id = .line_height, .value = "20px" },
        .{ .id = .font_family, .value = "serif" },
    });
    try expectSets(.font, "bold 12px/normal Arial, serif", &.{
        .{ .id = .font_style, .value = "normal" },
        .{ .id = .font_variant, .value = "normal" },
        .{ .id = .font_weight, .value = "bold" },
        .{ .id = .font_stretch, .value = "normal" },
        .{ .id = .font_size, .value = "12px" },
        .{ .id = .line_height, .value = "normal" },
        .{ .id = .font_family, .value = "Arial, serif" },
    });
}

test "what `font` will not take" {
    var buf: [max_longhands]Set = undefined;
    for ([_][]const u8{
        "12px", // no family
        "serif", // no size
        "", // nothing at all
        "bold", // a word and nothing else
        "12px/1.5", // a line height and no family
        "12px/ serif", // a slash and no line height
        "bold bold 12px serif", // the same word twice
        "12px 1.5 serif", // a line height without its slash is not one
        "wiggly 12px serif", // a word that is none of the four
        // The system font keywords mean "whatever this platform uses", and a
        // library that performs no I/O cannot ask.
        "caption",
        "status-bar",
        "menu",
    }) |text| {
        testing.expectEqual(Expansion.invalid, expand(.font, text, &buf)) catch |err| {
            std.debug.print("\n  font: {s} should not have expanded\n", .{text});
            return err;
        };
    }

    // A weight may be a number, which is why one has to be told from a size.
    try expectSets(.font, "700 12px serif", &.{
        .{ .id = .font_style, .value = "normal" },
        .{ .id = .font_variant, .value = "normal" },
        .{ .id = .font_weight, .value = "700" },
        .{ .id = .font_stretch, .value = "normal" },
        .{ .id = .font_size, .value = "12px" },
        .{ .id = .line_height, .value = "normal" },
        .{ .id = .font_family, .value = "serif" },
    });
}

test "a family list is names separated by commas, not words" {
    // `Foo Bar, serif` is two families and the first is two words.
    try testing.expect(accepts(.font_family, "serif"));
    try testing.expect(accepts(.font_family, "Foo Bar"));
    try testing.expect(accepts(.font_family, "Foo Bar, serif"));
    try testing.expect(accepts(.font_family, "\"Some Face\""));
    try testing.expect(accepts(.font_family, "\"A\", B, \"C\""));
    // An empty name is not one.
    try testing.expect(!accepts(.font_family, ""));
    try testing.expect(!accepts(.font_family, ","));
    try testing.expect(!accepts(.font_family, "serif,"));
    try testing.expect(!accepts(.font_family, ",serif"));
    try testing.expect(!accepts(.font_family, "a,,b"));
    try testing.expect(!accepts(.font_family, "12px"));
}

test "the logical shorthands set what their physical ones would, by flow" {
    try expectSets(.margin_inline, "1px auto", &.{
        .{ .id = .margin_inline_start, .value = "1px" },
        .{ .id = .margin_inline_end, .value = "auto" },
    });
    try expectSets(.padding_block, "2px", &.{
        .{ .id = .padding_block_start, .value = "2px" },
        .{ .id = .padding_block_end, .value = "2px" },
    });
    try expectSets(.border_inline_start, "red 2px", &.{
        .{ .id = .border_inline_start_width, .value = "2px" },
        .{ .id = .border_inline_start_style, .value = "none" },
        .{ .id = .border_inline_start_color, .value = "red" },
    });
    try expectSets(.border_block, "thin dashed", &.{
        .{ .id = .border_block_start_width, .value = "thin" },
        .{ .id = .border_block_start_style, .value = "dashed" },
        .{ .id = .border_block_start_color, .value = "currentcolor" },
        .{ .id = .border_block_end_width, .value = "thin" },
        .{ .id = .border_block_end_style, .value = "dashed" },
        .{ .id = .border_block_end_color, .value = "currentcolor" },
    });
    try expectSets(.border_inline_color, "red blue", &.{
        .{ .id = .border_inline_start_color, .value = "red" },
        .{ .id = .border_inline_end_color, .value = "blue" },
    });
    // What the physical property refuses, the logical one refuses too.
    var buf: [16]Set = undefined;
    try testing.expectEqual(Expansion.invalid, expand(.padding_inline, "-1px", &buf));
    try testing.expectEqual(Expansion.invalid, expand(.margin_block, "1px 2px 3px", &buf));
    try testing.expectEqual(Expansion.invalid, expand(.border_block_style, "wavy", &buf));
}

fn expectBuilt(id: Id, value: []const u8, want: []const Set) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buf: [max_longhands]Set = undefined;
    try testing.expectEqual(Expansion.build, expand(id, value, &buf));
    const got = (try expandAlloc(arena.allocator(), id, value, &buf)).set;
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try testing.expectEqual(w.id, g.id);
        testing.expectEqualStrings(w.value, g.value) catch |err| {
            std.debug.print("\n  {s}: {s} -> {s}\n", .{ table.name(id), value, table.name(g.id) });
            return err;
        };
    }
}

test "the grid line shorthands copy a name, and default a number to auto" {
    try expectSets(.grid_row, "1 / 3", &.{
        .{ .id = .grid_row_start, .value = "1" },
        .{ .id = .grid_row_end, .value = "3" },
    });
    try expectSets(.grid_column, "span 2", &.{
        .{ .id = .grid_column_start, .value = "span 2" },
        .{ .id = .grid_column_end, .value = "auto" },
    });
    try expectSets(.grid_column, "main", &.{
        .{ .id = .grid_column_start, .value = "main" },
        .{ .id = .grid_column_end, .value = "main" },
    });
    try expectSets(.grid_row, "2/ span main 3", &.{
        .{ .id = .grid_row_start, .value = "2" },
        .{ .id = .grid_row_end, .value = "span main 3" },
    });
    try expectSets(.grid_area, "header", &.{
        .{ .id = .grid_row_start, .value = "header" },
        .{ .id = .grid_column_start, .value = "header" },
        .{ .id = .grid_row_end, .value = "header" },
        .{ .id = .grid_column_end, .value = "header" },
    });
    try expectSets(.grid_area, "1 / main", &.{
        .{ .id = .grid_row_start, .value = "1" },
        .{ .id = .grid_column_start, .value = "main" },
        .{ .id = .grid_row_end, .value = "auto" },
        .{ .id = .grid_column_end, .value = "main" },
    });
    var buf: [16]Set = undefined;
    for ([_][]const u8{ "0 / 1", "span", "span -1", "1 / 2 / 3", "auto auto", "span span 1", "a b", "1.5" }) |bad| {
        testing.expectEqual(Expansion.invalid, expand(.grid_row, bad, &buf)) catch |err| {
            std.debug.print("\n  grid-row: {s} should be invalid\n", .{bad});
            return err;
        };
    }
    try testing.expectEqual(Expansion.invalid, expand(.grid_area, "1/2/3/4/5", &buf));
}

test "`place-*` sets the alignment on both axes" {
    try expectSets(.place_items, "center", &.{
        .{ .id = .align_items, .value = "center" },
        .{ .id = .justify_items, .value = "center" },
    });
    try expectSets(.place_content, "safe center space-between", &.{
        .{ .id = .align_content, .value = "safe center" },
        .{ .id = .justify_content, .value = "space-between" },
    });
    try expectSets(.place_self, "end first baseline", &.{
        .{ .id = .align_self, .value = "end" },
        .{ .id = .justify_self, .value = "first baseline" },
    });
    // A baseline is not something `justify-content` can be.
    try expectSets(.place_content, "last baseline", &.{
        .{ .id = .align_content, .value = "last baseline" },
        .{ .id = .justify_content, .value = "start" },
    });
    var buf: [16]Set = undefined;
    try testing.expectEqual(Expansion.invalid, expand(.place_items, "a b c", &buf));
    try testing.expectEqual(Expansion.invalid, expand(.place_items, "\"x\"", &buf));
}

test "`grid-template` and `grid`, sliced where they can be and built where not" {
    try expectSets(.grid_template, "100px 1fr / auto 50%", &.{
        .{ .id = .grid_template_rows, .value = "100px 1fr" },
        .{ .id = .grid_template_columns, .value = "auto 50%" },
        .{ .id = .grid_template_areas, .value = "none" },
    });
    try expectSets(.grid_template, "none", &.{
        .{ .id = .grid_template_rows, .value = "none" },
        .{ .id = .grid_template_columns, .value = "none" },
        .{ .id = .grid_template_areas, .value = "none" },
    });
    // CSS Grid 2 §7.4's own example of the areas form.
    try expectBuilt(.grid_template,
        \\[header-top] "a a a" [header-bottom]
        \\  [main-top] "b b b" 1fr [main-bottom]
        \\  / auto 1fr auto
    , &.{
        .{ .id = .grid_template_rows, .value = "[header-top] auto [header-bottom main-top] 1fr [main-bottom]" },
        .{ .id = .grid_template_columns, .value = "auto 1fr auto" },
        .{ .id = .grid_template_areas, .value = "\"a a a\" \"b b b\"" },
    });
    try expectBuilt(.grid, "\"a b\" 40px \"c d\"", &.{
        .{ .id = .grid_template_rows, .value = "40px auto" },
        .{ .id = .grid_template_columns, .value = "none" },
        .{ .id = .grid_template_areas, .value = "\"a b\" \"c d\"" },
        .{ .id = .grid_auto_rows, .value = "auto" },
        .{ .id = .grid_auto_columns, .value = "auto" },
        .{ .id = .grid_auto_flow, .value = "row" },
    });

    // `grid` with the automatic flow on one side.
    try expectSets(.grid, "auto-flow dense 40px / 1fr 2fr", &.{
        .{ .id = .grid_template_rows, .value = "none" },
        .{ .id = .grid_template_columns, .value = "1fr 2fr" },
        .{ .id = .grid_template_areas, .value = "none" },
        .{ .id = .grid_auto_rows, .value = "40px" },
        .{ .id = .grid_auto_columns, .value = "auto" },
        .{ .id = .grid_auto_flow, .value = "row dense" },
    });
    try expectSets(.grid, "100px / auto-flow", &.{
        .{ .id = .grid_template_rows, .value = "100px" },
        .{ .id = .grid_template_columns, .value = "none" },
        .{ .id = .grid_template_areas, .value = "none" },
        .{ .id = .grid_auto_rows, .value = "auto" },
        .{ .id = .grid_auto_columns, .value = "auto" },
        .{ .id = .grid_auto_flow, .value = "column" },
    });

    var buf: [16]Set = undefined;
    for ([_][]const u8{
        "100px",
        "100px / ",
        "1fr \"a\"",
        "\"a\" 1fr 2fr",
        "\"a\" / \"b\"",
        "\"a\" 1fr [x] 2fr",
    }) |bad| {
        testing.expectEqual(Expansion.invalid, expand(.grid_template, bad, &buf)) catch |err| {
            std.debug.print("\n  grid-template: {s} should be invalid\n", .{bad});
            return err;
        };
    }
    try testing.expectEqual(Expansion.invalid, expand(.grid, "auto-flow / auto-flow", &buf));
    try testing.expectEqual(Expansion.invalid, expand(.grid_auto_flow, "row column", &buf));
}

test "`transition` and `animation` sort their parts, and build their lists" {
    try expectSets(.transition, "opacity 0.3s ease-in 1s", &.{
        .{ .id = .transition_property, .value = "opacity" },
        .{ .id = .transition_duration, .value = "0.3s" },
        .{ .id = .transition_timing_function, .value = "ease-in" },
        .{ .id = .transition_delay, .value = "1s" },
        .{ .id = .transition_behavior, .value = "normal" },
    });
    try expectSets(.transition, "200ms", &.{
        .{ .id = .transition_property, .value = "all" },
        .{ .id = .transition_duration, .value = "200ms" },
        .{ .id = .transition_timing_function, .value = "ease" },
        .{ .id = .transition_delay, .value = "0s" },
        .{ .id = .transition_behavior, .value = "normal" },
    });
    try expectSets(.animation, "spin 2s infinite linear alternate", &.{
        .{ .id = .animation_duration, .value = "2s" },
        .{ .id = .animation_timing_function, .value = "linear" },
        .{ .id = .animation_delay, .value = "0s" },
        .{ .id = .animation_iteration_count, .value = "infinite" },
        .{ .id = .animation_direction, .value = "alternate" },
        .{ .id = .animation_fill_mode, .value = "none" },
        .{ .id = .animation_play_state, .value = "running" },
        .{ .id = .animation_name, .value = "spin" },
    });
    // A word two longhands could take goes to the first: a timing function
    // and then a name.
    try expectSets(.animation, "ease ease", &.{
        .{ .id = .animation_duration, .value = "0s" },
        .{ .id = .animation_timing_function, .value = "ease" },
        .{ .id = .animation_delay, .value = "0s" },
        .{ .id = .animation_iteration_count, .value = "1" },
        .{ .id = .animation_direction, .value = "normal" },
        .{ .id = .animation_fill_mode, .value = "none" },
        .{ .id = .animation_play_state, .value = "running" },
        .{ .id = .animation_name, .value = "ease" },
    });
    // Several are built into lists, an item per transition.
    try expectBuilt(.transition, "opacity 1s, transform 2s steps(4) 500ms", &.{
        .{ .id = .transition_property, .value = "opacity, transform" },
        .{ .id = .transition_duration, .value = "1s, 2s" },
        .{ .id = .transition_timing_function, .value = "ease, steps(4)" },
        .{ .id = .transition_delay, .value = "0s, 500ms" },
        .{ .id = .transition_behavior, .value = "normal, normal" },
    });

    var buf: [16]Set = undefined;
    for ([_][]const u8{ "1s 2s 3s", "none, opacity", "opacity width", "-1s", "1s,", "opacity 1px" }) |bad| {
        testing.expectEqual(Expansion.invalid, expand(.transition, bad, &buf)) catch |err| {
            std.debug.print("\n  transition: {s} should be invalid\n", .{bad});
            return err;
        };
    }
    try testing.expectEqual(Expansion.invalid, expand(.animation, "a b", &buf));
    try testing.expect(accepts(.transition_duration, "1s, 200ms"));
    try testing.expect(!accepts(.transition_duration, "1s, -2s"));
    try testing.expect(accepts(.animation_timing_function, "linear(0, 1), cubic-bezier(0, 0, 1, 1)"));
    try testing.expect(!accepts(.animation_iteration_count, "-1"));
}
