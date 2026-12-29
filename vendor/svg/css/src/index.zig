// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Which selectors could possibly match an element, without looking at one.
//!
//! The cascade without this reads every rule of every sheet for every
//! element. That is right for a drawing, where a sheet has a dozen rules, and
//! it is arithmetic rather than opinion that it is wrong for a page: a
//! framework stylesheet is ten thousand rules, a document is a hundred
//! thousand elements, and the product is a billion selector matches for a
//! page that could have done a few million.
//!
//! What makes it avoidable is that nearly every selector *insists* on
//! something about the element it selects. `.btn:hover > span` can only ever
//! select a `span`; `#logo a` can only ever select an `a`. So each selector
//! is filed under one thing its subject compound demands -- its id if it has
//! one, else its first class, else its type name -- and an element only has
//! to be offered the selectors filed under its own id, its own classes and
//! its own name, plus the few that demand nothing.
//!
//! ## The invariant
//!
//! **The index may hand back a selector that does not apply. It may never
//! withhold one that does.** Everything here is arranged around that, and it
//! is the first thing to check when a rule mysteriously stops applying:
//!
//! - Type names are keyed ASCII-lowercased and probed the same way, so a
//!   document where names do *not* fold gets more candidates than it needs
//!   and `eqlElementName` throws the extras out. Keying them as written
//!   would under-select in a document where they do fold.
//! - A key holding an escape -- `\72 ect`, which is `rect` -- goes in the
//!   bucket that matches everything, because the text is not the name and
//!   there is no table a spelling like that can be looked up in.
//! - An adapter with no `classList` cannot be asked which classes an element
//!   has, so for one of those the index is not used at all.
//!
//! ## Why it is built eagerly
//!
//! In `parse`, from the sheet's own arena. Not lazily: that would make
//! `lookup` take a mutable sheet, or a mutex, or a `@constCast`, and would
//! make the first call after a parse unpredictably expensive. A `Stylesheet`
//! is an open struct that a consumer may assemble by hand, so an index that
//! was never built says so -- and an unbuilt index means *every rule*, never
//! *no rules*, which is the invariant again.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const dom = @import("dom.zig");
const selector = @import("selector.zig");
const stylesheet = @import("stylesheet.zig");

/// One selector of one rule. Not a rule: a rule's selector list may put its
/// selectors in four different buckets, and specificity is per selector.
pub const Candidate = struct {
    rule: u32,
    selector: u32,
};

/// The longest type name the index will key on.
///
/// A name is lowercased into a stack buffer to probe with, and one longer
/// than this is not truncated -- truncating would find the wrong bucket --
/// but sends the whole element down the unindexed path. No element has a
/// name this long; the bound is here so that nothing has to trust that.
pub const max_name_key = 64;

pub const RuleIndex = struct {
    /// Whether there is anything here to read. False on a `Stylesheet`
    /// assembled by hand, which is a thing consumers do, and reading an
    /// unbuilt index has to mean "every rule" rather than "no rules".
    built: bool = false,
    ids: Map = .empty,
    classes: Map = .empty,
    /// Keyed ASCII-lowercased; see the invariant above.
    names: Map = .empty,
    /// The selectors that demand nothing of their subject, or that demand
    /// something this could not key on. Offered to every element.
    any: []const Candidate = &.{},

    pub const Map = std.StringHashMapUnmanaged([]const Candidate);

    pub fn idBucket(self: RuleIndex, id: []const u8) []const Candidate {
        return self.ids.get(id) orelse &.{};
    }

    pub fn classBucket(self: RuleIndex, class: []const u8) []const Candidate {
        return self.classes.get(class) orelse &.{};
    }

    /// The bucket for an element's type name, keyed the way `build` keyed
    /// it, or null when the name is too long to key -- which the caller has
    /// to read as "use every rule" and not as "use none".
    pub fn nameBucket(self: RuleIndex, local: []const u8) ?[]const Candidate {
        var buf: [max_name_key]u8 = undefined;
        const key = lowerInto(&buf, local) orelse return null;
        return self.names.get(key) orelse &.{};
    }
};

/// ASCII-lowercase `text` into `buf`, or null when it does not fit.
fn lowerInto(buf: []u8, text: []const u8) ?[]const u8 {
    if (text.len > buf.len) return null;
    for (text, 0..) |c, i| buf[i] = std.ascii.toLower(c);
    return buf[0..text.len];
}

/// File every selector of every rule under one thing its subject demands.
///
/// `arena` is the sheet's, so nothing here is freed separately and nothing
/// here outlives the sheet. The maps are sized up front because an arena
/// never reclaims a hash map's abandoned tables, so a map that grows by
/// rehashing leaves every table it outgrew behind -- which looks like a leak
/// and is really just an arena being an arena.
pub fn build(arena: Allocator, rules: []const stylesheet.Rule) Allocator.Error!RuleIndex {
    var lists: Lists = .{};
    try lists.ids.ensureTotalCapacity(arena, @intCast(rules.len));
    try lists.classes.ensureTotalCapacity(arena, @intCast(rules.len));
    try lists.names.ensureTotalCapacity(arena, @intCast(rules.len));

    for (rules, 0..) |rule, ri| {
        for (rule.selectors, 0..) |sel, si| {
            const where: Candidate = .{ .rule = @intCast(ri), .selector = @intCast(si) };
            try file(arena, &lists, sel, where);
        }
    }

    return .{
        .built = true,
        .ids = try freeze(arena, &lists.ids),
        .classes = try freeze(arena, &lists.classes),
        .names = try freeze(arena, &lists.names),
        .any = lists.any.items,
    };
}

const List = std.ArrayListUnmanaged(Candidate);
const ListMap = std.StringHashMapUnmanaged(List);

const Lists = struct {
    ids: ListMap = .empty,
    classes: ListMap = .empty,
    names: ListMap = .empty,
    any: List = .empty,
};

/// Put one selector in one bucket.
///
/// The order is the order of usefulness: an id names one element in a
/// document, a class names some, a type name names a kind. Choosing the
/// *first* class rather than the last is arbitrary and correctness does not
/// depend on it, so nobody should later "fix" it.
fn file(
    arena: Allocator,
    lists: *Lists,
    sel: selector.Selector,
    where: Candidate,
) Allocator.Error!void {
    const subject = sel.compounds[0];

    for (subject.conditions) |cond| {
        switch (cond) {
            .id => |name| {
                if (escaped(name)) break;
                return push(arena, &lists.ids, name, where);
            },
            else => {},
        }
    }
    for (subject.conditions) |cond| {
        switch (cond) {
            .class => |name| {
                if (escaped(name)) break;
                return push(arena, &lists.classes, name, where);
            },
            else => {},
        }
    }
    if (subject.name) |local| {
        if (!escaped(local)) {
            var buf: [max_name_key]u8 = undefined;
            if (lowerInto(&buf, local)) |key| {
                // The key is a copy, because `buf` is this frame's.
                const owned = try arena.dupe(u8, key);
                return push(arena, &lists.names, owned, where);
            }
        }
    }
    try lists.any.append(arena, where);
}

/// Whether a key holds an escape, and so is not the text it appears to be.
fn escaped(text: []const u8) bool {
    return std.mem.findScalar(u8, text, '\\') != null;
}

fn push(
    arena: Allocator,
    map: *ListMap,
    key: []const u8,
    where: Candidate,
) Allocator.Error!void {
    const got = try map.getOrPut(arena, key);
    if (!got.found_existing) got.value_ptr.* = .empty;
    try got.value_ptr.append(arena, where);
}

fn freeze(arena: Allocator, from: *ListMap) Allocator.Error!RuleIndex.Map {
    var out: RuleIndex.Map = .empty;
    try out.ensureTotalCapacity(arena, from.count());
    var it = from.iterator();
    while (it.next()) |entry| {
        out.putAssumeCapacity(entry.key_ptr.*, entry.value_ptr.items);
    }
    return out;
}

test "a selector is filed under the most selective thing it insists on" {
    const gpa = testing.allocator;
    var sheet = try stylesheet.parseWith(gpa, &.{
        "#logo{a:1}" ++
            ".btn:hover{a:2}" ++
            "div.card > span{a:3}" ++
            "RECT{a:4}" ++
            "*{a:5}" ++
            "[data-x]{a:6}" ++
            "#logo, .btn, p{a:7}",
    }, .{ .profile = .html });
    defer sheet.deinit();

    const ix = sheet.index;
    try testing.expect(ix.built);

    // An id beats a class beats a name, and the *subject* compound is what
    // decides -- `div.card > span` selects a `span`, whatever is to its left.
    try testing.expectEqual(@as(usize, 2), ix.idBucket("logo").len);
    try testing.expectEqual(@as(usize, 2), ix.classBucket("btn").len);
    try testing.expectEqual(@as(usize, 1), ix.nameBucket("span").?.len);
    try testing.expectEqual(@as(usize, 1), ix.nameBucket("p").?.len);

    // Type names are keyed lowercased and probed lowercased, which is what
    // makes a folding document find them and a case-sensitive one merely
    // find too many.
    try testing.expectEqual(@as(usize, 1), ix.nameBucket("rect").?.len);
    try testing.expectEqual(@as(usize, 1), ix.nameBucket("RECT").?.len);

    // `*` and `[data-x]` insist on nothing about the element they select.
    try testing.expectEqual(@as(usize, 2), ix.any.len);

    // A rule's selector list can land in three buckets at once, and each
    // entry names the selector rather than only the rule, because
    // specificity is per selector.
    const last: u32 = @intCast(sheet.rules.len - 1);
    try testing.expectEqual(last, ix.idBucket("logo")[1].rule);
    try testing.expectEqual(@as(u32, 0), ix.idBucket("logo")[1].selector);
    try testing.expectEqual(@as(u32, 1), ix.classBucket("btn")[1].selector);
    try testing.expectEqual(@as(u32, 2), ix.nameBucket("p").?[0].selector);
}

test "a key it cannot trust goes where everything is looked at" {
    const gpa = testing.allocator;
    var sheet = try stylesheet.parseWith(gpa, &.{
        "\\72 ect{a:1}.\\62 tn{a:2}#\\6c ogo{a:3}",
    }, .{ .profile = .html });
    defer sheet.deinit();

    // `\72 ect` is `rect`, and there is no table a spelling like that can be
    // looked up in -- so rather than file it under text that is not the
    // name, it goes in the bucket every element is offered. Over-selecting
    // is allowed; under-selecting is the bug.
    try testing.expectEqual(@as(usize, 3), sheet.index.any.len);
    try testing.expectEqual(@as(usize, 0), sheet.index.nameBucket("rect").?.len);
    try testing.expectEqual(@as(usize, 0), sheet.index.classBucket("btn").len);
    try testing.expectEqual(@as(usize, 0), sheet.index.idBucket("logo").len);
}

test "a name too long to key sends the element down the unindexed path" {
    const gpa = testing.allocator;
    var sheet = try stylesheet.parseWith(gpa, &.{"p{a:1}"}, .{ .profile = .html });
    defer sheet.deinit();

    var long: [max_name_key + 1]u8 = @splat('x');
    // Null rather than an empty bucket: the two mean opposite things, and
    // reading one as the other is how an index starts under-selecting.
    try testing.expectEqual(@as(?[]const Candidate, null), sheet.index.nameBucket(&long));
    try testing.expect(sheet.index.nameBucket(long[0..max_name_key]) != null);
}
