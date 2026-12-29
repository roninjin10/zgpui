// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! The [ztree] adapter: an XML document, which is what an SVG is read into.
//!
//! [ztree]: https://git.jcollie.dev/jeff/ztree

const std = @import("std");
const ztree = @import("ztree");

const dom = @import("../dom.zig");
const properties = @import("../properties.zig");

/// zig-css over a ztree document.
///
/// Every answer here is a field read or a short walk, which is the reason the
/// adapter is a type rather than a table of function pointers: routing three
/// instructions through a pointer costs more than the three instructions.
pub const ZTree = struct {
    pub const Doc = *const ztree.Document;
    pub const Element = ztree.NodeId;

    pub fn isElement(doc: Doc, e: Element) bool {
        return doc.node(e).kind == .element;
    }

    /// XML folds nothing, so `RECT` does not select a `<rect>` -- which is
    /// the rule SVG is read under, and the one resvg follows too. An HTML
    /// adapter answering the same question would fold, and neither the
    /// matcher nor this file has to know that the other exists.
    pub fn eqlElementName(doc: Doc, e: Element, written: []const u8) bool {
        return std.mem.eql(u8, doc.node(e).name.local, written);
    }

    pub fn namespaceUri(doc: Doc, e: Element) []const u8 {
        return doc.node(e).name.uri;
    }

    /// The attribute a selector asked for.
    ///
    /// An unprefixed `[attr]` is the *no-namespace* one, which is CSS's rule
    /// and the opposite of the one for type selectors -- a default namespace
    /// never applies to an attribute. `.any` is `[*|attr]`, and takes the
    /// first in document order.
    pub fn attribute(doc: Doc, e: Element, ns: dom.Namespace, local: []const u8) ?[]const u8 {
        switch (ns) {
            .none => return doc.attributeValue(e, "", local),
            .uri => |uri| return doc.attributeValue(e, uri, local),
            .any => {
                for (doc.node(e).attributes.items) |id| {
                    if (std.mem.eql(u8, doc.node(id).name.local, local)) return doc.node(id).value;
                }
                return null;
            },
        }
    }

    pub fn idOf(doc: Doc, e: Element) ?[]const u8 {
        const raw = doc.attributeValue(e, "", "id") orelse return null;
        return std.mem.trim(u8, raw, " \t\r\n");
    }

    pub fn hasClass(doc: Doc, e: Element, want: []const u8) bool {
        const raw = classList(doc, e) orelse return false;
        return dom.hasWord(raw, want);
    }

    /// For the rule index, and for `hasClass` next door. Never for a
    /// comparison: `eqlElementName` is what answers a type selector, and
    /// this is what decides where to *look* for one.
    pub fn localName(doc: Doc, e: Element) []const u8 {
        return doc.node(e).name.local;
    }

    pub fn classList(doc: Doc, e: Element) ?[]const u8 {
        return doc.attributeValue(e, "", "class");
    }

    pub fn parentElement(doc: Doc, e: Element) ?Element {
        const p = doc.node(e).parent orelse return null;
        if (doc.node(p).kind != .element) return null;
        return p;
    }

    /// The element immediately before `e` among its parent's children,
    /// skipping text and comments -- which is what CSS means by the previous
    /// sibling.
    ///
    /// A walk from the start of the child list, so it is linear in the number
    /// of siblings and `~` over a wide parent is quadratic. That is tolerable
    /// for a drawing, where a parent holds tens of children; it is not for a
    /// page, and the answer when it matters is a wrapper adapter holding the
    /// sibling links rather than a cache here, which would have an
    /// invalidation problem this does not.
    pub fn previousElement(doc: Doc, e: Element) ?Element {
        const p = doc.node(e).parent orelse return null;
        var seen: ?Element = null;
        for (doc.node(p).children.items) |kid| {
            if (kid == e) return seen;
            if (doc.node(kid).kind == .element) seen = kid;
        }
        return null;
    }

    /// The element immediately after `e` among its parent's children,
    /// skipping text and comments. Linear in the siblings, as
    /// `previousElement` is, and for the same reasons.
    pub fn nextElement(doc: Doc, e: Element) ?Element {
        const p = doc.node(e).parent orelse return null;
        var passed = false;
        for (doc.node(p).children.items) |kid| {
            if (passed and doc.node(kid).kind == .element) return kid;
            if (kid == e) passed = true;
        }
        return null;
    }

    pub fn firstElementChild(doc: Doc, e: Element) ?Element {
        for (doc.node(e).children.items) |kid| {
            if (doc.node(kid).kind == .element) return kid;
        }
        return null;
    }

    /// `:root`. Not "has no element parent": a detached subtree's top
    /// element has none either, and is the root of nothing.
    pub fn isRoot(doc: Doc, e: Element) bool {
        const p = doc.node(e).parent orelse return false;
        return doc.node(p).kind == .document;
    }

    /// `:empty`. Selectors 3 counts *any* text as content, whitespace
    /// included -- `<g> </g>` is not empty -- while a comment and a
    /// processing instruction are not content. `:blank` is the other rule,
    /// and is not implemented.
    pub fn isEmpty(doc: Doc, e: Element) bool {
        for (doc.node(e).children.items) |kid| switch (doc.node(kid).kind) {
            .element, .text => return false,
            else => {},
        };
        return true;
    }

    /// Where `e` sits among its siblings, 1-based.
    ///
    /// A walk of the parent's children, so it is linear in how many there
    /// are, which makes `:nth-child` over a wide parent quadratic. Tolerable
    /// for a drawing, where a parent holds tens of children; the answer when
    /// it is not is a wrapper adapter holding the positions, in the same slot
    /// this one occupies.
    pub fn elementIndex(doc: Doc, e: Element, counting: dom.Counting, from: dom.From) u32 {
        const parent = doc.node(e).parent orelse return 1;
        const want = doc.node(e).name;
        const kids = doc.node(parent).children.items;

        var n: u32 = 0;
        var seen = false;
        // One pass either way: counting from the end is the same walk with
        // the tally started when the element is passed rather than stopped.
        for (kids) |kid| {
            const node = doc.node(kid);
            if (node.kind != .element) continue;
            if (counting == .same_type and !node.name.eql(want)) {
                if (kid == e) seen = true;
                continue;
            }
            if (from == .start) {
                n += 1;
                if (kid == e) return n;
            } else {
                if (kid == e) seen = true;
                if (seen) n += 1;
            }
        }
        // Reaching here counting from the start means `e` was not among its
        // own parent's children, which a well-formed tree cannot do.
        return if (from == .end and seen) n else 1;
    }

    /// A file being rendered to a bitmap has no pointer over it, nothing
    /// focused and nothing visited.
    ///
    /// An interactive viewer would answer this properly. A rasteriser
    /// answers no to all of it, and because the answer is a constant the
    /// optimiser folds every rule that asked to `false` and deletes it --
    /// which is the thing a table of function pointers could not have done.
    pub fn state(_: Doc, _: Element) dom.State {
        return .{};
    }

    /// `xml:lang` before `lang`, and both inherited.
    ///
    /// `:lang(en)` asks what language an element *is in*, and that is nearly
    /// always written on an ancestor rather than on the element itself -- so
    /// this walks up until it finds one.
    pub fn language(doc: Doc, e: Element) ?[]const u8 {
        var cur: ?Element = e;
        while (cur) |id| : (cur = doc.node(id).parent) {
            if (doc.node(id).kind != .element) return null;
            if (doc.attributeValue(id, ztree.xml_ns, "lang")) |v| return v;
            if (doc.attributeValue(id, "", "lang")) |v| return v;
        }
        return null;
    }

    /// A `dir` attribute of `ltr` or `rtl`, inherited, and left to right
    /// where nothing says otherwise.
    ///
    /// XML itself has no idea of direction, and SVG's is the `direction`
    /// property, which `:dir()` is explicitly not about. So this is HTML's
    /// rule, which is the one a document mixing the two would expect; `auto`
    /// -- which HTML resolves from the text -- is read as left to right,
    /// there being no text analysis here to do otherwise.
    pub fn direction(doc: Doc, e: Element) dom.Direction {
        var cur: ?Element = e;
        while (cur) |id| : (cur = doc.node(id).parent) {
            if (doc.node(id).kind != .element) break;
            const v = doc.attributeValue(id, "", "dir") orelse continue;
            if (std.ascii.eqlIgnoreCase(v, "rtl")) return .rtl;
            if (std.ascii.eqlIgnoreCase(v, "ltr")) return .ltr;
        }
        return .ltr;
    }

    pub fn inlineStyle(doc: Doc, e: Element) ?[]const u8 {
        return doc.attributeValue(e, "", "style");
    }

    /// What a presentation attribute says about this property.
    ///
    /// Only for the names SVG lets a document write as attributes -- SVG 1.1
    /// §6.4's list and what SVG 2 added to it -- which is the whole of the
    /// point. A `<rect>`'s `width` is a geometry attribute and not a
    /// property, so `width="16"` and `style="width:16"` are not two
    /// spellings of one thing -- and `width` *is* a CSS property, so nothing
    /// short of a list can tell them apart.
    ///
    /// Until the property table existed this returned any attribute of the
    /// name, and the only thing keeping geometry out of the cascade was that
    /// the renderer did not ask for it through here. A rule held by a
    /// convention in another repository is not held.
    pub fn presentationAttribute(doc: Doc, e: Element, property: []const u8) ?[]const u8 {
        if (!properties.isPresentationAttributeName(property)) return null;
        return doc.attributeValue(e, "", property);
    }
};

comptime {
    dom.verify(ZTree);
}
