// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! What the matcher needs to know about a document, and nothing else.
//!
//! The matcher asks a document a handful of questions and never looks at it
//! directly. That list is this file, and a type answering it is an *adapter*.
//! `dom/ztree.zig` is the one for an XML document, which is what an SVG is
//! read into; a browser engine's own tree would be another, and the point of
//! the seam is that neither has to know about the other.
//!
//! ## Passed as a type, not as a table of function pointers
//!
//! An adapter is a `comptime` parameter to `match.Engine`, so every question
//! compiles to a direct call that inlines into the walk. That matters more
//! than it looks: the questions are asked on the order of (rules x compounds)
//! times per element, and an answer like `doc.node(e).kind == .element` is
//! three instructions, so routing it through a pointer would cost more than
//! the answer. It also lets an adapter answer a question with a constant --
//! a rasteriser has nothing hovered and nothing focused -- and have the rules
//! that asked deleted rather than evaluated.
//!
//! The price is that a missing declaration is a compile error somewhere
//! unhelpful, which is what `verify` is for: it names the declaration and the
//! question it answers, at the point the engine is instantiated.
//!
//! ## What is *not* generic
//!
//! `Stylesheet`, `Rule`, `Selector` and everything under them are strings and
//! integers that mention no document type, and they must stay that way. A
//! stylesheet is the same stylesheet whatever it is matched against, and a
//! consumer should be able to keep one in a struct field without naming its
//! DOM. Only the matcher and the cascade are parameterized.
//!
//! The enforceable form of that rule: **`stylesheet.zig` does not import a
//! document type.** If it ever does, something has leaked.
//!
//! ## Nothing here fails, and nothing here allocates
//!
//! Every operation returns a value or an optional. A document is built before
//! it is styled, so there is nothing left to go wrong by the time the matcher
//! runs -- and a matcher that could fail would be reporting something its
//! caller has no useful answer to. It is what keeps `matches` a `bool`.

const std = @import("std");

/// Which namespace a name is being asked about.
///
/// Three-way rather than an optional URI, because "any" and "none" are
/// different questions and CSS spells them differently: `*|a` asks for an `a`
/// in any namespace, `|a` for one in none, and a bare `a` means whichever of
/// those the sheet's `@namespace` left in force.
pub const Namespace = union(enum) {
    /// No constraint at all.
    any,
    /// The no-namespace one, which is what an unprefixed *attribute* always
    /// means however the default is set.
    none,
    uri: []const u8,

    /// Whether `had` is the namespace this asks for.
    pub fn matches(self: Namespace, had: []const u8) bool {
        return switch (self) {
            .any => true,
            .none => had.len == 0,
            .uri => |want| std.mem.eql(u8, had, want),
        };
    }
};

/// Which siblings a positional question counts.
pub const Counting = enum {
    /// Every element child of the parent, whatever it is called.
    any_type,
    /// Only the ones with the same name, which is what `:nth-of-type` and
    /// its relatives ask.
    same_type,
};

/// Which end a positional question counts from.
pub const From = enum { start, end };

/// Which way an element's text runs, as `:dir()` asks it.
pub const Direction = enum { ltr, rtl };

/// What is true of an element right now, rather than of how it was written.
///
/// One operation returning a bitset rather than eighteen predicates, and the
/// reasons are worth writing down because they are not only tidiness.
///
/// One call per element instead of one per pseudo-class; a test is a single
/// `&`; an adapter with nothing to report writes one line and the optimiser
/// deletes every rule that asked, which is what a rasteriser wants. And --
/// the one that matters most for an interface other people implement -- a
/// state added later is a field with a default, not a new required method.
///
/// `visited` is a privacy leak in any engine with script or timing, which is
/// why a real browser lies about it and restricts which properties may differ
/// on it. An adapter should report `false` until its consumer has thought
/// about that: a default that is a security bug is not a good default.
pub const State = packed struct(u32) {
    /// A hyperlink with a destination, which is what `:link` and `:visited`
    /// divide between them. Whether an element is one is the document
    /// language's business -- `<a xlink:href>` in SVG, `<a|area|link href>`
    /// in HTML -- so the adapter decides rather than the matcher.
    link: bool = false,
    visited: bool = false,
    hover: bool = false,
    active: bool = false,
    focus: bool = false,
    focus_visible: bool = false,
    focus_within: bool = false,
    /// The element the document's fragment identifier names.
    target: bool = false,
    enabled: bool = false,
    disabled: bool = false,
    checked: bool = false,
    indeterminate: bool = false,
    required: bool = false,
    optional: bool = false,
    read_only: bool = false,
    read_write: bool = false,
    default: bool = false,
    placeholder_shown: bool = false,
    _reserved: u14 = 0,

    /// Whether every state `want` asks for is set.
    pub fn has(self: State, want: State) bool {
        const Bits = @typeInfo(State).@"struct".backing_integer.?;
        const mine: Bits = @bitCast(self);
        const theirs: Bits = @bitCast(want);
        return mine & theirs == theirs;
    }
};

/// The operations an adapter provides, written out as a type so that the
/// explanation has somewhere to live. Nothing instantiates it, and nothing
/// refers to it at runtime; `verify` checks a real adapter against the names
/// below.
///
/// ```zig
/// pub const Doc: type       // the handle -- a pointer, usually
/// pub const Element: type   // one element, copyable and cheap
///
/// pub fn isElement(doc: Doc, e: Element) bool
/// pub fn eqlElementName(doc: Doc, e: Element, written: []const u8) bool
/// pub fn attribute(doc: Doc, e: Element, ns: Namespace, local: []const u8) ?[]const u8
/// pub fn namespaceUri(doc: Doc, e: Element) []const u8
/// pub fn idOf(doc: Doc, e: Element) ?[]const u8
/// pub fn hasClass(doc: Doc, e: Element, want: []const u8) bool
/// pub fn parentElement(doc: Doc, e: Element) ?Element
/// pub fn previousElement(doc: Doc, e: Element) ?Element
/// pub fn nextElement(doc: Doc, e: Element) ?Element
/// pub fn firstElementChild(doc: Doc, e: Element) ?Element
/// pub fn inlineStyle(doc: Doc, e: Element) ?[]const u8
/// pub fn presentationAttribute(doc: Doc, e: Element, property: []const u8) ?[]const u8
/// pub fn isRoot(doc: Doc, e: Element) bool
/// pub fn isEmpty(doc: Doc, e: Element) bool
/// pub fn elementIndex(doc: Doc, e: Element, counting: Counting, from: From) u32
/// pub fn state(doc: Doc, e: Element) State
/// pub fn language(doc: Doc, e: Element) ?[]const u8
/// pub fn direction(doc: Doc, e: Element) Direction
///
/// pub fn localName(doc: Doc, e: Element) []const u8
/// pub fn classList(doc: Doc, e: Element) ?[]const u8
/// ```
///
/// ### Why `localName` and `classList` exist beside the two that ask
///
/// `eqlElementName` and `hasClass` answer a *question* -- is this element a
/// `rect`, does it have `.warm` -- and that is the right shape for matching,
/// because whether a name folds is a property of the element and not of the
/// matcher. Neither can be turned round: there is no way to ask
/// `eqlElementName` what the name *is*, and no way to ask `hasClass` which
/// classes there are.
///
/// The rule index needs exactly that turning round. Before it can look up
/// the selectors that could possibly match an element, it has to know what
/// to look them up *by*, and that is the element's name and its classes.
///
/// So these two exist for the index and for nothing else, and the two that
/// ask stay authoritative. **The index may hand back a selector that does
/// not apply; it may never withhold one that does.** That is what lets a
/// per-element rule about case coexist with a table built once for a whole
/// sheet: the index keys type names ASCII-lowercased, which over-selects in
/// a document where names do not fold, and `eqlElementName` throws the
/// extras back out. The first thing to check when a rule mysteriously stops
/// applying is whether something here started under-selecting.
///
/// `classList` is the raw `class` attribute, whitespace and all -- `hasWord`
/// is what reads it. Null where the document language has no such concept,
/// and the index then simply does not bucket by class.
///
/// ### Why `language` is the adapter's and not the matcher's
///
/// `:lang(en)` asks what language an element *is in*, which is nearly always
/// written on an ancestor rather than on the element itself -- so answering
/// it is a walk up the tree, and an adapter can cache that where the matcher
/// cannot. HTML also takes a language from `<meta http-equiv>` and from the
/// transport, which is a document-level fact the matcher cannot see at all.
/// What is left here is the `en` against `en-GB` comparison, which is CSS.
///
/// ### Why the walk goes forwards and down as well as back and up
///
/// Everything CSS 2 and Selectors 3 can say about an element is about what
/// comes *before* it -- its ancestors and its earlier siblings -- which is
/// why `parentElement` and `previousElement` were once the whole of the
/// traversal. Selectors 4 looks the other way. `:has()` asks about an
/// element's descendants and later siblings, and `:nth-last-child(An+B of
/// S)` counts the later siblings that match S, which no stored position can
/// answer. `nextElement` and `firstElementChild` are what those walk with.
///
/// ### Why `direction` is the adapter's
///
/// For the reason `language` is: `:dir(rtl)` asks what direction an element
/// *is in* by the document language's rules -- HTML's `dir` attribute,
/// inherited -- and not what the CSS `direction` property says, which
/// Selectors 4 is explicit about.
///
/// ### Why `elementIndex` is one operation and not eight
///
/// It answers `:first-child`, `:last-child`, `:only-child`, the three
/// `-of-type` forms and all four `:nth-*` forms, because every one of them is
/// a comparison against a position counted from one end or the other, among
/// either all the element siblings or only those with the same name.
///
/// One call rather than eight predicates because an adapter that can answer
/// cheaply can answer all four combinations from the same stored numbers, and
/// one that cannot will otherwise do the same walk four times --
/// `:nth-last-of-type` being the case that makes that obvious. The `An+B`
/// arithmetic stays in the matcher, where it belongs: it is CSS, and the
/// document knows nothing about it.
///
/// The position is **1-based**, and an element with no element parent is the
/// first and only child of whatever holds it, so it answers 1. That is what
/// browsers do with `html:first-child`, and it falls out of ztree on its own
/// because a root element's parent is the document node.
///
/// ### Why `eqlElementName` rather than a name to compare
///
/// It is not `eql(localName(e), written)`, and the difference is the whole
/// reason it is an operation. In an HTML document an HTML element's name
/// folds -- `<DIV>` is `div` -- and a foreign element's in the same document
/// does not, so an inline `<svg>` keeps `clipPathUnits` exactly as written.
/// Whether to fold is therefore a question about the *element in hand*, not
/// about the document and not about CSS. A matcher that fetched the name and
/// compared it would have to know that rule. Asking the element means it
/// never does, and an XML adapter that folds nothing says so in one line.
///
/// The same reasoning puts `idOf` and `hasClass` here rather than letting the
/// matcher read an attribute called `"id"`. An id is a *document language's*
/// idea -- HTML's `id` content attribute, XML's DTD-declared type `ID` -- and
/// the matcher should not be able to spell it. `hasClass` is a question
/// rather than a value because a tree that keeps its classes already split
/// can answer it without rebuilding the list on every rule that asks.
///
/// ### What is not here yet
///
/// Nothing, now. Every selector this library reads has an operation here to
/// ask its question with, and each of them arrived with the selector that
/// needed it rather than before. That was the bargain: an adapter writing a
/// stub for a question nothing asks makes a contract that reads as
/// aspirational rather than as a contract.
///
/// ### Shadow trees, which an adapter need not have
///
/// Two more questions are asked only of an adapter that declares them,
/// because most documents -- an SVG, any XML -- have no shadow trees at
/// all, and an adapter for one should not have to say so twice:
///
/// ```zig
/// pub fn shadowHost(doc: Doc, e: Element) ?Element
/// pub fn assignedSlot(doc: Doc, e: Element) ?Element
/// ```
///
/// `shadowHost` is the host of the shadow tree `e` is in, or null in the
/// document's own; `assignedSlot` is the slot of a shadow tree a light-DOM
/// element is assigned to. `parentElement` and the sibling questions stay
/// the *node* tree's: the top of a shadow tree has no parent element, and
/// its siblings are the shadow root's other children. What a selector sees
/// across the edge -- the host above the top of its tree, featureless --
/// is the matcher's to work out from those, and `match.Engine.winnersIn` is
/// what asks. Without them, every element is in the document's tree and no
/// rule reaches across.
pub const Interface = opaque {};

/// Compile-time proof that `D` answers every question the matcher asks.
///
/// Checked by name, because the error worth having is "your adapter has no
/// `hasClass`, which is what `.warm` asks" -- a signature that is merely the
/// wrong shape produces a readable error on its own, at the call site.
pub fn verify(comptime D: type) void {
    comptime {
        for (.{ "Doc", "Element" }) |t| {
            if (!@hasDecl(D, t)) @compileError(
                @typeName(D) ++ " is not a DOM adapter: it has no `" ++ t ++
                    "` type. See `css.dom.Interface`.",
            );
        }
        const required = .{
            .{ "isElement", "whether a node is an element at all" },
            .{ "eqlElementName", "a type selector, `rect`" },
            .{ "attribute", "an attribute selector, `[a=b]`" },
            .{ "namespaceUri", "a namespace-qualified type selector, `svg|rect`" },
            .{ "idOf", "an id selector, `#logo`" },
            .{ "hasClass", "a class selector, `.warm`" },
            .{ "parentElement", "the descendant and child combinators" },
            .{ "previousElement", "the sibling combinators, `+` and `~`" },
            .{ "nextElement", "`:has(+ a)` and `:nth-last-child(An+B of S)`" },
            .{ "firstElementChild", "`:has()`, which looks at an element's descendants" },
            .{ "inlineStyle", "the `style` attribute, at the top of the cascade" },
            .{ "presentationAttribute", "the presentation attributes, at the bottom of it" },
            .{ "isRoot", "`:root`" },
            .{ "isEmpty", "`:empty`" },
            .{ "elementIndex", "`:nth-child()` and every positional pseudo-class" },
            .{ "state", "`:hover`, `:checked` and the other state pseudo-classes" },
            .{ "language", "`:lang()`" },
            .{ "direction", "`:dir()`" },
            .{ "localName", "the rule index's type-name bucket" },
            .{ "classList", "the rule index's class buckets" },
        };
        for (required) |pair| {
            if (!@hasDecl(D, pair[0])) @compileError(
                @typeName(D) ++ " is not a DOM adapter: it has no `" ++ pair[0] ++
                    "`, which is what " ++ pair[1] ++ " needs. See `css.dom.Interface`.",
            );
        }
    }
}

/// Whether `list` holds `want` as one whitespace-separated word.
///
/// Both how `class="a b c"` is read and what `[attr~=word]` asks, which is
/// why it lives here rather than in either: an adapter's `hasClass` should
/// call this rather than write the tokenising rule a second time.
pub fn hasWord(list: []const u8, want: []const u8) bool {
    if (want.len == 0) return false;
    var it = words(list);
    while (it.next()) |word| {
        if (std.mem.eql(u8, word, want)) return true;
    }
    return false;
}

/// The bytes that separate one word of a list from the next.
///
/// Named, because `hasWord` is not the only thing that splits a class list:
/// the rule index walks one to find the buckets an element belongs in, and
/// two places disagreeing about where a class ends would make the index
/// withhold a rule that applies, which is the one thing it may never do.
pub const word_separators = " \t\r\n\x0c";

/// A list of words, split the one way.
pub fn words(list: []const u8) std.mem.TokenIterator(u8, .any) {
    return std.mem.tokenizeAny(u8, list, word_separators);
}

/// The [ztree] adapter: an XML document, which is what an SVG is read into.
///
/// [ztree]: https://git.jcollie.dev/jeff/ztree
pub const ZTree = @import("dom/ztree.zig").ZTree;

/// A tree written out as a literal, for tests that want a shape rather than a
/// document.
pub const Literal = @import("dom/literal.zig").Literal;

/// Another adapter with its positional questions precomputed, for a document
/// wide enough that walking to find them is quadratic.
pub const Indexed = @import("dom/indexed.zig").Indexed;

test {
    _ = @import("dom/ztree.zig");
    _ = @import("dom/literal.zig");
}

test hasWord {
    try std.testing.expect(hasWord("a b c", "b"));
    try std.testing.expect(hasWord("  a\tb\nc  ", "c"));
    try std.testing.expect(!hasWord("ab", "a"));
    try std.testing.expect(!hasWord("a b", ""));
    try std.testing.expect(!hasWord("", "a"));
}
