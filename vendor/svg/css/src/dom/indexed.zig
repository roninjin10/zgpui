// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! An adapter that wraps another and answers its positional questions in
//! constant time.
//!
//! `previousElement` and `elementIndex` are the two operations a tree cannot
//! usually answer without walking, and an adapter over a document that stores
//! its children as a list -- which is most of them, and is what ztree does --
//! walks from the start of that list every time. That is linear in how many
//! siblings there are, so `~` and every positional pseudo-class cost O(k) per
//! element and O(n*k) over a document: fine for a drawing, where a parent
//! holds tens of children, and quadratic on a `<tbody>` of five thousand
//! rows.
//!
//! This does that walk **once**, into five numbers an element, and then
//! answers from them. Twenty bytes a node, which is why it is opt-in:
//!
//! ```zig
//! const Svg  = css.Engine(css.dom.ZTree);                    // a drawing
//! const Page = css.Engine(css.dom.Indexed(css.dom.ZTree));   // a table
//! ```
//!
//! A DOM that already keeps sibling links -- which a real HTML one does --
//! simply does not use this: its own adapter answers in constant time and
//! wrapping it would add a layer to save nothing.
//!
//! ## What it asks of the caller
//!
//! **Every element of the document, in document order.** That is not a gap in
//! the interface being worked around: the interface is deliberately a set of
//! questions *about an element*, with no way to enumerate a document, because
//! the matcher never needs one. Something building a table over a whole
//! document does need one, and the thing that has it is the consumer -- which
//! is walking the document anyway, since that is what it is styling.
//!
//! *Every* is the word to read twice. A position is a fact about an element's
//! siblings, so an element handed over without them gets a position counted
//! among the ones that were -- a wrong answer rather than a slow one. The
//! tables describe the document as it was when they were built; change the
//! document and build them again.
//!
//! An element the tables do not cover at all -- one from another document, or
//! one added since -- falls through to the wrapped adapter and is walked to.
//! That is a guard against reading something meaningless, not a licence to
//! hand over half a document.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const dom = @import("../dom.zig");

/// `D` with its positional questions precomputed.
pub fn Indexed(comptime D: type) type {
    dom.verify(D);
    comptime {
        if (@typeInfo(D.Element) != .int) @compileError(
            @typeName(D) ++ "'s Element is not an integer, and this indexes by " ++
                "it. An adapter whose elements are pointers wants a map here, " ++
                "which this does not build -- saying so is better than probing " ++
                "one silently.",
        );
    }

    return struct {
        const Self = @This();

        /// The adapter being wrapped, for a caller that has to reach past.
        pub const Inner = D;
        pub const Element = D.Element;
        pub const Doc = *const Tables;

        /// One element's position among its siblings, worked out once.
        pub const Entry = struct {
            /// False for an element the tables do not cover, which is then
            /// walked to by the wrapped adapter rather than answered from
            /// a position that was never worked out.
            known: bool = false,
            previous: Element = 0,
            has_previous: bool = false,
            any_from_start: u32 = 0,
            any_from_end: u32 = 0,
            type_from_start: u32 = 0,
            type_from_end: u32 = 0,
        };

        pub const Tables = struct {
            inner: D.Doc,
            entries: []Entry,
            gpa: Allocator,

            pub fn deinit(self: *Tables) void {
                self.gpa.free(self.entries);
                self.* = undefined;
            }

            fn at(self: *const Tables, e: Element) Entry {
                const i: usize = @intCast(e);
                if (i >= self.entries.len) return .{};
                return self.entries[i];
            }
        };

        /// Walk `elements` once and write down where each of them sits.
        ///
        /// `elements` must be in document order, which is what makes one
        /// pass enough: a parent's children are then met in the order they
        /// are written, and the order is the whole of the answer.
        pub fn build(
            gpa: Allocator,
            inner: D.Doc,
            elements: []const Element,
        ) Allocator.Error!Tables {
            var most: usize = 0;
            for (elements) |e| most = @max(most, @as(usize, @intCast(e)));
            const size = if (elements.len == 0) 0 else most + 1;

            const entries = try gpa.alloc(Entry, size);
            errdefer gpa.free(entries);
            @memset(entries, .{});

            // The children of each parent, in document order, as one flat
            // array with an offset per parent -- a counting sort, because a
            // list per parent would be an allocation per parent and most
            // parents have two children.
            const counts = try gpa.alloc(u32, size + 1);
            defer gpa.free(counts);
            @memset(counts, 0);

            for (elements) |e| {
                const p = D.parentElement(inner, e) orelse continue;
                const i: usize = @intCast(p);
                // A parent outside the range is one the caller did not
                // enumerate. Its children are still counted among
                // themselves by whatever group they do land in, and if
                // there is none they fall through to the wrapped adapter.
                if (i < size) counts[i] += 1;
            }

            const offsets = try gpa.alloc(u32, size + 1);
            defer gpa.free(offsets);
            var running: u32 = 0;
            for (counts[0..size], 0..) |c, i| {
                offsets[i] = running;
                running += c;
            }
            offsets[size] = running;

            const kids = try gpa.alloc(Element, running);
            defer gpa.free(kids);
            const fill = try gpa.alloc(u32, size);
            defer gpa.free(fill);
            @memcpy(fill, offsets[0..size]);

            for (elements) |e| {
                const p = D.parentElement(inner, e) orelse continue;
                const i: usize = @intCast(p);
                if (i >= size) continue;
                kids[fill[i]] = e;
                fill[i] += 1;
            }

            // An element whose parent is not an element is deliberately
            // left unknown, so that it falls through and is walked to.
            //
            // What counts as *its* siblings is the wrapped adapter's
            // business and this has no way to ask: `parentElement` answers
            // null for a document's root, and ztree then counts a
            // document's several roots among each other while the literal
            // tree counts them as strangers. Assuming "no parent, therefore
            // an only child" agreed with both until a fuzzed document had
            // two roots, and then quietly gave one of them the wrong
            // position. There is at most a handful of them, so walking is
            // free.

            var groups: std.ArrayList(Group) = .empty;
            defer groups.deinit(gpa);

            for (0..size) |p| {
                const from = offsets[p];
                const to = offsets[p + 1];
                if (from == to) continue;
                const siblings = kids[from..to];
                try position(gpa, inner, siblings, entries, &groups);
            }

            return .{ .inner = inner, .entries = entries, .gpa = gpa };
        }

        /// One element name met among a parent's children, and how many of
        /// it there were.
        const Group = struct { of: Element, count: u32 };

        fn position(
            gpa: Allocator,
            inner: D.Doc,
            siblings: []const Element,
            entries: []Entry,
            groups: *std.ArrayList(Group),
        ) Allocator.Error!void {
            groups.clearRetainingCapacity();
            const total: u32 = @intCast(siblings.len);

            for (siblings, 0..) |e, i| {
                // Which name-group this belongs to, found by asking rather
                // than by hashing: whether two elements have the same name
                // is a question about *them* -- an HTML element's name folds
                // and an SVG element's does not -- and `eqlElementName` is
                // the only thing that knows. A linear search over the
                // distinct names among one parent's children, which is one
                // in a table and a handful anywhere else.
                var which: usize = groups.items.len;
                for (groups.items, 0..) |g, gi| {
                    if (!sameType(inner, e, g.of)) continue;
                    which = gi;
                    break;
                }
                if (which == groups.items.len) {
                    try groups.append(gpa, .{ .of = e, .count = 0 });
                }
                groups.items[which].count += 1;

                entries[@intCast(e)] = .{
                    .known = true,
                    .previous = if (i == 0) 0 else siblings[i - 1],
                    .has_previous = i > 0,
                    .any_from_start = @intCast(i + 1),
                    .any_from_end = total - @as(u32, @intCast(i)),
                    // Filled in now from the front, and corrected below
                    // once the group's total is known.
                    .type_from_start = groups.items[which].count,
                    .type_from_end = @intCast(which),
                };
            }

            // Counting from the end needs the total, which is only known
            // once the whole group has been met -- so the pass above left
            // the group number in the field and this turns it into a count.
            for (siblings) |e| {
                const entry = &entries[@intCast(e)];
                const g = groups.items[entry.type_from_end];
                entry.type_from_end = g.count - entry.type_from_start + 1;
            }
        }

        /// Whether two elements are the same type, asked of the adapter
        /// rather than decided here. See the note in `position`.
        fn sameType(inner: D.Doc, a: Element, b: Element) bool {
            if (!std.mem.eql(u8, D.namespaceUri(inner, a), D.namespaceUri(inner, b))) {
                return false;
            }
            return D.eqlElementName(inner, a, D.localName(inner, b));
        }

        // -- the two operations this exists for ------------------------------

        pub fn previousElement(doc: Doc, e: Element) ?Element {
            const entry = doc.at(e);
            if (!entry.known) return D.previousElement(doc.inner, e);
            return if (entry.has_previous) entry.previous else null;
        }

        pub fn elementIndex(doc: Doc, e: Element, counting: dom.Counting, from: dom.From) u32 {
            const entry = doc.at(e);
            if (!entry.known) return D.elementIndex(doc.inner, e, counting, from);
            return switch (counting) {
                .any_type => switch (from) {
                    .start => entry.any_from_start,
                    .end => entry.any_from_end,
                },
                .same_type => switch (from) {
                    .start => entry.type_from_start,
                    .end => entry.type_from_end,
                },
            };
        }

        // -- and everything else, unchanged ----------------------------------

        pub fn isElement(doc: Doc, e: Element) bool {
            return D.isElement(doc.inner, e);
        }
        pub fn eqlElementName(doc: Doc, e: Element, written: []const u8) bool {
            return D.eqlElementName(doc.inner, e, written);
        }
        pub fn attribute(doc: Doc, e: Element, ns: dom.Namespace, local: []const u8) ?[]const u8 {
            return D.attribute(doc.inner, e, ns, local);
        }
        pub fn namespaceUri(doc: Doc, e: Element) []const u8 {
            return D.namespaceUri(doc.inner, e);
        }
        pub fn idOf(doc: Doc, e: Element) ?[]const u8 {
            return D.idOf(doc.inner, e);
        }
        pub fn hasClass(doc: Doc, e: Element, want: []const u8) bool {
            return D.hasClass(doc.inner, e, want);
        }
        pub fn parentElement(doc: Doc, e: Element) ?Element {
            return D.parentElement(doc.inner, e);
        }
        pub fn inlineStyle(doc: Doc, e: Element) ?[]const u8 {
            return D.inlineStyle(doc.inner, e);
        }
        pub fn presentationAttribute(doc: Doc, e: Element, property: []const u8) ?[]const u8 {
            return D.presentationAttribute(doc.inner, e, property);
        }
        pub fn isRoot(doc: Doc, e: Element) bool {
            return D.isRoot(doc.inner, e);
        }
        pub fn isEmpty(doc: Doc, e: Element) bool {
            return D.isEmpty(doc.inner, e);
        }
        pub fn state(doc: Doc, e: Element) dom.State {
            return D.state(doc.inner, e);
        }
        pub fn language(doc: Doc, e: Element) ?[]const u8 {
            return D.language(doc.inner, e);
        }
        pub fn direction(doc: Doc, e: Element) dom.Direction {
            return D.direction(doc.inner, e);
        }
        pub fn nextElement(doc: Doc, e: Element) ?Element {
            return D.nextElement(doc.inner, e);
        }
        pub fn firstElementChild(doc: Doc, e: Element) ?Element {
            return D.firstElementChild(doc.inner, e);
        }
        pub fn localName(doc: Doc, e: Element) []const u8 {
            return D.localName(doc.inner, e);
        }
        pub fn classList(doc: Doc, e: Element) ?[]const u8 {
            return D.classList(doc.inner, e);
        }

        comptime {
            // The wrapper has to answer everything the wrapped one did, and
            // forgetting one would mean the matcher asking `D` directly is
            // impossible -- it would simply not compile at the call site,
            // four hundred lines away. This says it here instead.
            dom.verify(Self);
        }
    };
}

// -- tests -------------------------------------------------------------------

const Lit = dom.Literal;
const Wrapped = Indexed(Lit);

/// Every element of a literal tree, in document order -- which is the order
/// the array is written in, and is what `build` asks for.
fn allOf(gpa: Allocator, doc: Lit.Doc) ![]u32 {
    const out = try gpa.alloc(u32, doc.len);
    for (out, 0..) |*slot, i| slot.* = @intCast(i);
    return out;
}

test "the positions are the ones the wrapped adapter would have walked to" {
    // The only thing that makes a cache safe: it is a second way to an
    // answer the first way already gives. Asked of every element, for every
    // one of the four ways an index can be counted.
    const gpa = testing.allocator;
    const N = Lit.Node;
    const doc: Lit.Doc = &[_]N{
        .{ .name = "table" },
        .{ .name = "tbody", .parent = 0 },
        .{ .name = "tr", .parent = 1 },
        .{ .name = "tr", .parent = 1 },
        .{ .name = "th", .parent = 1 },
        .{ .name = "tr", .parent = 1 },
        .{ .name = "td", .parent = 2 },
        .{ .name = "td", .parent = 2 },
        // A second namespace, so that same-type counting has to look at
        // more than the local name.
        .{ .name = "tr", .parent = 1, .ns = "urn:other" },
        .{ .name = "caption", .parent = 0 },
    };

    const elements = try allOf(gpa, doc);
    defer gpa.free(elements);
    var tables = try Wrapped.build(gpa, doc, elements);
    defer tables.deinit();

    for (0..doc.len) |i| {
        const e: u32 = @intCast(i);
        try testing.expectEqualDeep(
            Lit.previousElement(doc, e),
            Wrapped.previousElement(&tables, e),
        );
        for ([_]dom.Counting{ .any_type, .same_type }) |counting| {
            for ([_]dom.From{ .start, .end }) |from| {
                testing.expectEqual(
                    Lit.elementIndex(doc, e, counting, from),
                    Wrapped.elementIndex(&tables, e, counting, from),
                ) catch |err| {
                    std.debug.print("\n  element {d} <{s}> {t} from {t}\n", .{
                        e, doc[e].name, counting, from,
                    });
                    return err;
                };
            }
        }
    }

    // And it did not agree by answering nothing: the `<th>` is the third
    // child and the first of its own kind, and the `tr` in another
    // namespace is not one of the three `tr`s beside it.
    try testing.expectEqual(@as(u32, 3), Wrapped.elementIndex(&tables, 4, .any_type, .start));
    try testing.expectEqual(@as(u32, 1), Wrapped.elementIndex(&tables, 4, .same_type, .start));
    try testing.expectEqual(@as(u32, 1), Wrapped.elementIndex(&tables, 4, .same_type, .end));
    try testing.expectEqual(@as(u32, 3), Wrapped.elementIndex(&tables, 5, .same_type, .start));
    try testing.expectEqual(@as(u32, 1), Wrapped.elementIndex(&tables, 8, .same_type, .start));
    try testing.expectEqual(@as(u32, 1), Wrapped.elementIndex(&tables, 8, .same_type, .end));
}

test "an element the tables do not cover falls through rather than guessing" {
    const gpa = testing.allocator;
    const N = Lit.Node;
    const doc: Lit.Doc = &[_]N{
        .{ .name = "ul" },
        .{ .name = "li", .parent = 0 },
        .{ .name = "li", .parent = 0 },
        .{ .name = "li", .parent = 0 },
    };

    // Tables built over nothing at all, which is the degenerate case of a
    // document this knows none of. Every element has to come back with the
    // answer the wrapped adapter would have walked to.
    var none = try Wrapped.build(gpa, doc, &.{});
    defer none.deinit();
    for (0..doc.len) |i| {
        const e: u32 = @intCast(i);
        try testing.expectEqualDeep(
            Lit.previousElement(doc, e),
            Wrapped.previousElement(&none, e),
        );
        for ([_]dom.From{ .start, .end }) |from| {
            try testing.expectEqual(
                Lit.elementIndex(doc, e, .any_type, from),
                Wrapped.elementIndex(&none, e, .any_type, from),
            );
        }
    }

    // Half a document, which is the shape a careless caller hands over.
    // The element left out falls through and is right...
    var half = try Wrapped.build(gpa, doc, &.{ 0, 1, 2 });
    defer half.deinit();
    try testing.expectEqual(
        Lit.elementIndex(doc, 3, .any_type, .start),
        Wrapped.elementIndex(&half, 3, .any_type, .start),
    );

    // ...and the ones left *in* are wrong, counted among the siblings that
    // were given rather than the ones they have. This is asserted rather
    // than avoided, because it is the cost of the interface having no way
    // to enumerate a document, and a test that pretends otherwise is worse
    // than the behaviour.
    try testing.expectEqual(@as(u32, 3), Lit.elementIndex(doc, 1, .any_type, .end));
    try testing.expectEqual(@as(u32, 2), Wrapped.elementIndex(&half, 1, .any_type, .end));
}

test "matching through the wrapper is matching" {
    // The point of it being an adapter rather than a cache bolted on: the
    // engine over it is the same engine, and a selector cannot tell.
    const gpa = testing.allocator;
    const N = Lit.Node;
    const doc: Lit.Doc = &[_]N{
        .{ .name = "table" },
        .{ .name = "tr", .parent = 0 },
        .{ .name = "tr", .parent = 0 },
        .{ .name = "tr", .parent = 0 },
        .{ .name = "tr", .parent = 0 },
    };

    const elements = try allOf(gpa, doc);
    defer gpa.free(elements);
    var tables = try Wrapped.build(gpa, doc, elements);
    defer tables.deinit();

    const match = @import("../match.zig");
    const stylesheet = @import("../stylesheet.zig");
    const Plain = match.Engine(Lit);
    const Fast = match.Engine(Wrapped);

    var sheet = try stylesheet.parseWith(gpa, &.{
        "tr:nth-child(even){fill:even}" ++
            "tr:last-child{stroke:last}" ++
            "tr + tr{opacity:after}" ++
            "tr ~ tr{color:later}" ++
            "tr:nth-of-type(2){stroke-width:second}",
    }, .{ .profile = .html });
    defer sheet.deinit();

    for (0..doc.len) |i| {
        const e: u32 = @intCast(i);
        for ([_][]const u8{ "fill", "stroke", "opacity", "color", "stroke-width" }) |name| {
            try testing.expectEqualDeep(
                Plain.property(&sheet, doc, e, name),
                Fast.property(&sheet, &tables, e, name),
            );
        }
    }

    try testing.expectEqualStrings("even", Fast.property(&sheet, &tables, 2, "fill").?);
    try testing.expectEqualStrings("last", Fast.property(&sheet, &tables, 4, "stroke").?);
    try testing.expectEqual(@as(?[]const u8, null), Fast.property(&sheet, &tables, 1, "opacity"));
}

test "an element whose parent is not an element is left to the wrapped adapter" {
    // ztree counts a document's several roots among each other, because
    // their parent is the document node and it walks that node's children.
    // The literal tree counts them as strangers. Neither is this wrapper's
    // to decide, and guessing agreed with both until a document had two
    // roots -- which is what a fuzzer makes by concatenating two.
    const gpa = testing.allocator;
    const N = Lit.Node;
    const doc: Lit.Doc = &[_]N{
        .{ .name = "svg" },
        .{ .name = "rect", .parent = 0 },
        .{ .name = "svg" },
        .{ .name = "rect", .parent = 2 },
    };

    const elements = try allOf(gpa, doc);
    defer gpa.free(elements);
    var tables = try Wrapped.build(gpa, doc, elements);
    defer tables.deinit();

    for (0..doc.len) |i| {
        const e: u32 = @intCast(i);
        try testing.expectEqualDeep(
            Lit.previousElement(doc, e),
            Wrapped.previousElement(&tables, e),
        );
        for ([_]dom.Counting{ .any_type, .same_type }) |counting| {
            for ([_]dom.From{ .start, .end }) |from| {
                try testing.expectEqual(
                    Lit.elementIndex(doc, e, counting, from),
                    Wrapped.elementIndex(&tables, e, counting, from),
                );
            }
        }
    }
}
