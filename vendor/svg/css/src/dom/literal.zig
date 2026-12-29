// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! A tree written out as a literal: the shape of a document, with no document.
//!
//! Matching is about the shape of a tree rather than about any particular
//! tree, and a test that says so should not have to parse XML to get there.
//! This is an array of elements in document order, each naming its parent by
//! index, which is enough to answer every question the matcher asks.
//!
//! It earns its place twice. It makes the matching tests read as the trees
//! they are testing, and -- because the engine is instantiated over it beside
//! the real adapter -- it is the thing that proves the seam is a seam. A
//! generic interface with one implementation is a guess.

const std = @import("std");

const dom = @import("../dom.zig");

/// zig-css over a literal tree.
pub const Literal = struct {
    /// One element. `parent` is an index into the same array, and null makes
    /// it a root. Order in the array is document order, which is what the
    /// sibling questions read.
    pub const Node = struct {
        name: []const u8,
        ns: []const u8 = "",
        parent: ?u32 = null,
        id: []const u8 = "",
        class: []const u8 = "",
        style: []const u8 = "",
        lang: []const u8 = "",
        /// `ltr` or `rtl`, inherited as HTML's `dir` attribute is.
        dir: []const u8 = "",
        /// For a node with no parent: the element whose shadow root it is a
        /// child of, which makes it and everything under it a shadow tree.
        shadow_host: ?u32 = null,
        /// The slot of a shadow tree this element is assigned to.
        slot: ?u32 = null,
        state: dom.State = .{},
        attrs: []const Attr = &.{},
    };

    pub const Attr = struct { name: []const u8, value: []const u8 };

    pub const Doc = []const Node;
    pub const Element = u32;

    /// Everything in the array is an element; there is nowhere to put a text
    /// node, and nothing the matcher asks would be answered differently if
    /// there were.
    pub fn isElement(_: Doc, _: Element) bool {
        return true;
    }

    pub fn eqlElementName(doc: Doc, e: Element, written: []const u8) bool {
        return std.mem.eql(u8, doc[e].name, written);
    }

    pub fn namespaceUri(doc: Doc, e: Element) []const u8 {
        return doc[e].ns;
    }

    /// The named fields first, so that a tree written with `.id` on it still
    /// answers `[id=...]`, and then anything spelled out in `attrs`. Every
    /// attribute here is in no namespace, there being nowhere to write one.
    pub fn attribute(doc: Doc, e: Element, ns: dom.Namespace, local: []const u8) ?[]const u8 {
        if (ns == .uri) return null;
        const n = doc[e];
        if (std.mem.eql(u8, local, "id")) return emptyAsNull(n.id);
        if (std.mem.eql(u8, local, "class")) return emptyAsNull(n.class);
        if (std.mem.eql(u8, local, "style")) return emptyAsNull(n.style);
        for (n.attrs) |a| {
            if (std.mem.eql(u8, a.name, local)) return a.value;
        }
        return null;
    }

    pub fn idOf(doc: Doc, e: Element) ?[]const u8 {
        return emptyAsNull(doc[e].id);
    }

    pub fn hasClass(doc: Doc, e: Element, want: []const u8) bool {
        return dom.hasWord(doc[e].class, want);
    }

    /// For the rule index only; `eqlElementName` is what answers a type
    /// selector. See the note on both in `dom.Interface`.
    pub fn localName(doc: Doc, e: Element) []const u8 {
        return doc[e].name;
    }

    pub fn classList(doc: Doc, e: Element) ?[]const u8 {
        return emptyAsNull(doc[e].class);
    }

    pub fn parentElement(doc: Doc, e: Element) ?Element {
        return doc[e].parent;
    }

    /// What a node's siblings share: its parent, or for the top of a shadow
    /// tree the shadow root, which is the host's. A document's roots have
    /// no siblings.
    fn container(n: Node) ?u64 {
        if (n.parent) |p| return p;
        if (n.shadow_host) |h| return @as(u64, h) | (1 << 32);
        return null;
    }

    /// Backwards from `e` to the nearest earlier element with the same
    /// parent, which is the previous sibling because the array is in document
    /// order.
    pub fn previousElement(doc: Doc, e: Element) ?Element {
        const want = container(doc[e]) orelse return null;
        var i = e;
        while (i > 0) {
            i -= 1;
            const p = container(doc[i]) orelse continue;
            if (p == want) return i;
        }
        return null;
    }

    /// Forwards from `e` to the nearest later element with the same parent.
    pub fn nextElement(doc: Doc, e: Element) ?Element {
        const want = container(doc[e]) orelse return null;
        var i = e + 1;
        while (i < doc.len) : (i += 1) {
            const p = container(doc[i]) orelse continue;
            if (p == want) return i;
        }
        return null;
    }

    /// The host of the shadow tree `e` is in, or null in the document's.
    pub fn shadowHost(doc: Doc, e: Element) ?Element {
        var top = e;
        while (doc[top].parent) |p| top = p;
        return doc[top].shadow_host;
    }

    pub fn assignedSlot(doc: Doc, e: Element) ?Element {
        return doc[e].slot;
    }

    /// The first element naming `e` as its parent, which is its first child
    /// because the array is in document order.
    pub fn firstElementChild(doc: Doc, e: Element) ?Element {
        var i = e + 1;
        while (i < doc.len) : (i += 1) {
            const p = doc[i].parent orelse continue;
            if (p == e) return i;
        }
        return null;
    }

    /// A node with no parent is a root here, there being nowhere else for
    /// one to be.
    pub fn isRoot(doc: Doc, e: Element) bool {
        return doc[e].parent == null and doc[e].shadow_host == null;
    }

    /// Nothing in a literal tree can hold text, so an element is empty
    /// exactly when nothing names it as a parent.
    pub fn isEmpty(doc: Doc, e: Element) bool {
        for (doc, 0..) |n, i| {
            _ = i;
            if (n.parent) |p| if (p == e) return false;
        }
        return true;
    }

    pub fn elementIndex(doc: Doc, e: Element, counting: dom.Counting, from: dom.From) u32 {
        const parent = container(doc[e]);
        var n: u32 = 0;
        var seen = false;
        for (doc, 0..) |node, i| {
            const id: Element = @intCast(i);
            if (id != e and container(node) == null and parent == null) {
                // Two roots in one array are not siblings of each other.
                continue;
            }
            if (container(node) != parent) continue;
            // The *expanded* name, which is the local name and the
            // namespace together: `:nth-of-type` counts elements of the
            // same type, and two `tr`s in different namespaces are not one
            // type. Comparing the local name alone agreed with the real
            // adapter on every document a test had written until one had
            // two namespaces in it.
            if (counting == .same_type and !sameType(node, doc[e])) {
                if (id == e) seen = true;
                continue;
            }
            if (from == .start) {
                n += 1;
                if (id == e) return n;
            } else {
                if (id == e) seen = true;
                if (seen) n += 1;
            }
        }
        return if (from == .end and seen) n else 1;
    }

    fn sameType(a: Node, b: Node) bool {
        return std.mem.eql(u8, a.name, b.name) and std.mem.eql(u8, a.ns, b.ns);
    }

    /// Whatever the literal says, so that a test can put an element in a
    /// state without a browser to put it in one.
    pub fn state(doc: Doc, e: Element) dom.State {
        return doc[e].state;
    }

    /// `lang`, inherited, which is the rule every document language has.
    pub fn language(doc: Doc, e: Element) ?[]const u8 {
        var cur: ?Element = e;
        while (cur) |id| : (cur = doc[id].parent) {
            if (doc[id].lang.len > 0) return doc[id].lang;
        }
        return null;
    }

    /// `dir`, inherited, and left to right where nothing says otherwise.
    pub fn direction(doc: Doc, e: Element) dom.Direction {
        var cur: ?Element = e;
        while (cur) |id| : (cur = doc[id].parent) {
            if (std.ascii.eqlIgnoreCase(doc[id].dir, "rtl")) return .rtl;
            if (std.ascii.eqlIgnoreCase(doc[id].dir, "ltr")) return .ltr;
        }
        return .ltr;
    }

    pub fn inlineStyle(doc: Doc, e: Element) ?[]const u8 {
        return emptyAsNull(doc[e].style);
    }

    pub fn presentationAttribute(doc: Doc, e: Element, property: []const u8) ?[]const u8 {
        return attribute(doc, e, .none, property);
    }

    /// An absent attribute and an empty one are the same thing here. A real
    /// document can tell them apart and this cannot, which is the one place
    /// the literal tree is a simplification rather than a small tree.
    fn emptyAsNull(s: []const u8) ?[]const u8 {
        return if (s.len == 0) null else s;
    }
};

comptime {
    dom.verify(Literal);
}
