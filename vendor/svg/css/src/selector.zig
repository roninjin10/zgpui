// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! What a selector is, and how one is read: Selectors Level 3, as much of it
//! as SVG 1.1 §6.2 asks for.
//!
//! A selector mentions no document. It is names and punctuation, and the
//! questions it asks are answered in `match.zig` by whatever `dom.zig` is
//! implemented by -- so a selector parsed once can be matched against an XML
//! tree and an HTML one and mean the same thing in both.
//!
//! ## Subject first
//!
//! `compounds[0]` is the element the rule applies to and the rest are its
//! ancestors or siblings, which is the reverse of how it is written. That is
//! the order matching walks in: the subject is the element in hand, and
//! everything after it is a question about the tree around it. Stored the
//! other way round, every match would begin by finding the far end of the
//! selector, and the indexing that a page-sized sheet will need buckets on the
//! subject -- so the order chosen for the matcher is the one the index wants
//! too.
//!
//! ## Specificity is built, not counted
//!
//! Each parse function adds its own contribution as it goes, rather than the
//! whole selector being walked afterwards and its parts totted up. Counting
//! afterwards is correct exactly until a selector can contain another one:
//! `:is()` takes the *maximum* of its arguments' specificities and `:where()`
//! contributes nothing at all, and neither is a thing a count of conditions
//! can see. Building it is the shape those need, so it is the shape it has.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const dom = @import("dom.zig");
const tokenizer = @import("tokenizer.zig");
const syntax = @import("syntax.zig");

pub const Error = error{
    /// A selector this cannot read at all -- an empty one, a stray
    /// combinator, an unterminated `[`.
    BadSelector,
    /// A selector whose syntax is understood and whose meaning is not: a
    /// pseudo-class or pseudo-element, or a namespace separator. Refused
    /// rather than dropped under the `.svg` profile, because a rule that was
    /// meant to apply and did not is a picture that looks finished and is not.
    UnsupportedSelector,
    /// One complex selector with more compounds than `max_compounds`, or one
    /// compound with more conditions than `max_conditions`.
    SelectorTooComplex,
    /// More selectors in one document than the limit allows.
    ///
    /// A separate refusal from a count of rules because it is a separate
    /// resource: `a, b, c` is one rule and three selectors, so a bound on
    /// rules alone leaves the number of selectors -- which is what every
    /// element is matched against -- unbounded.
    TooManyCssSelectors,
} || Allocator.Error;

/// One complex selector may hold this many compounds, and one compound this
/// many conditions.
///
/// Compile-time on purpose: `complex` and `compound` size their scratch with
/// them, so making them runtime would mean heap-allocating that scratch on
/// every selector in order to permit a selector nobody writes.
pub const max_compounds = 32;
pub const max_conditions = 32;

/// How one compound selector attaches to the one to its left.
pub const Combinator = enum { descendant, child, adjacent, sibling };

/// How much of Selectors a sheet may use.
///
/// Not a question about the document tree -- that is `dom.zig`'s -- but about
/// which spelling of a selector the *sheet* is allowed to contain. SVG 1.1
/// §6.2 normatively references CSS 2, and a renderer that quietly read more
/// than that would render documents no other SVG renderer does.
pub const Level = enum {
    /// CSS 2's selectors, and nothing beyond them.
    css2,
    /// Selectors 4, less what a still picture cannot honour: the state
    /// pseudo-classes, which ask what a document is *doing* and of a file
    /// being drawn never hold, and `:has()`, `:dir()`, `:scope` and the
    /// pseudo-elements. Everything structural, logical and namespaced is
    /// read, and `:lang()`, which asks what the document says.
    static,
    /// Selectors 4, as much of it as is implemented here.
    selectors4,

    /// Whether a selector read at this level may ask what it asks.
    fn allows(self: Level, what: Feature) bool {
        return switch (self) {
            .css2 => false,
            .selectors4 => true,
            .static => switch (what) {
                .modern => true,
                .dynamic => false,
            },
        };
    }

    /// What a selector feature is to a level: part of the modern grammar a
    /// still picture reads, or one it cannot honour.
    const Feature = enum { modern, dynamic };
};

/// The operator in an attribute selector.
pub const AttrOp = enum {
    /// `[attr]`
    present,
    /// `[attr=value]`
    exact,
    /// `[attr~=word]`: one of a whitespace-separated list.
    word,
    /// `[attr|=prefix]`: the value, or the value followed by a hyphen.
    prefix_dash,
    /// `[attr^=x]`: begins with. Selectors 3.
    prefix,
    /// `[attr$=x]`: ends with. Selectors 3.
    suffix,
    /// `[attr*=x]`: holds anywhere. Selectors 3.
    substring,

    /// Whether an empty value can ever match.
    ///
    /// Selectors §6.3 says the three substring operators match nothing when
    /// what they are given is empty -- `[a^=""]` is not "every element with
    /// an `a`", it is nothing at all. The other three are decided by an
    /// ordinary comparison and need no special case.
    pub fn emptyMatchesNothing(self: AttrOp) bool {
        return switch (self) {
            .prefix, .suffix, .substring => true,
            else => false,
        };
    }
};

/// `An+B`: which positions in a list a selector picks.
///
/// Selectors §9.2. `:nth-child(2n+1)` is `a = 2, b = 1`, and the positions it
/// picks are those where `index = an + b` for some whole `n` that is zero or
/// more -- so 1, 3, 5 and so on. `a` may be negative, which is how
/// `:nth-child(-n+3)` means "the first three".
pub const Nth = struct {
    a: i32 = 0,
    b: i32 = 0,
    /// Among every sibling, or only those with the same name.
    of: dom.Counting = .any_type,
    /// Counted from the start, or from the end.
    from: dom.From = .start,
    /// `:nth-child(An+B of S)`: only the siblings matching one of these are
    /// counted, and the element has to match one of them too. Empty counts
    /// every sibling, which is the ordinary `:nth-child()`.
    filter: []const Selector = &.{},

    /// Whether a 1-based position is one of the ones this picks.
    ///
    /// Solving `index = a*n + b` for `n` rather than counting up to it: a
    /// selector may say `:nth-child(2n+1)` against the ten-thousandth row of
    /// a table, and a loop would walk all ten thousand of them every time.
    pub fn picks(self: Nth, index: u32) bool {
        const i: i64 = index;
        if (self.a == 0) return i == self.b;
        const diff = i - self.b;
        const a: i64 = self.a;
        // `n` has to be a whole number and cannot be negative: the list
        // starts at `b` and steps by `a`, so a position before it is not on
        // it however well the division comes out.
        if (@rem(diff, a) != 0) return false;
        return @divTrunc(diff, a) >= 0;
    }
};

/// `:is()`, `:where()` and `:not()`.
///
/// The three differ in two bits between them. `:not()` matches when none of
/// its arguments do and the others when one of them does; `:where()` is worth
/// nothing and the others are worth the most specific thing they contain.
/// Both of those are settled by the time this exists -- the specificity was
/// added to the selector as it was parsed -- so matching reads one flag.
pub const Logical = struct {
    of: []const Selector,
    /// `:not()`.
    negated: bool = false,
    /// Whether it contributed to the selector's specificity, which is what
    /// tells `:is()` and `:where()` apart.
    ///
    /// The matcher never reads it -- specificity is worked out once, while
    /// parsing, and stored on the `Selector`. It is here so that the tree
    /// can say what the document wrote: without it a `:where()` written
    /// back out is an `:is()`, which selects the same elements at a
    /// different strength, and a round-trip that loses *that* is a
    /// round-trip that would not have noticed losing it.
    counts: bool = true,
};

/// One argument of `:has()`: a selector relative to the element `:has()` is
/// asked about, by the combinator written in front of it -- `:has(> img)`,
/// `:has(+ p)` -- or as a descendant when there is none.
pub const Relative = struct {
    combinator: Combinator,
    selector: Selector,
};

/// The pseudo-elements: CSS Pseudo-Elements 4, the ones that name a single
/// box and take no argument.
///
/// A selector ending in one does not select an element. It selects a part
/// of one, which a layout engine makes and this library does not -- so such
/// a selector never matches an element, and the cascade asks for one by
/// name instead. See `match.Engine.winnersFor`.
pub const PseudoElement = enum {
    before,
    after,
    marker,
    first_line,
    first_letter,
    placeholder,
    selection,
    backdrop,
    file_selector_button,
    target_text,
    spelling_error,
    grammar_error,
    search_text,
    /// `::first-letter::prefix` and `::first-letter::suffix`: the
    /// punctuation before and after the first letter, CSS Pseudo-Elements 4
    /// §2.2.1. Sub-pseudo-elements only, never written alone.
    prefix,
    suffix,
    /// `::highlight(<custom-ident>)`: a custom highlight the page registered
    /// under that name, CSS Custom Highlight API 1 §4.1. Its name is
    /// `Selector.highlight`.
    highlight,
    /// `::slotted(<compound>)`: the elements a slot of a shadow tree was
    /// given, CSS Shadow 1 §3.2.4. Written with an argument, which is
    /// `Selector.slotted`.
    slotted,
    /// `::part(<ident>+)`: the elements of a shadow tree its author named
    /// parts, CSS Shadow 1 §5.4. Its names are `Selector.parts`.
    part,

    /// The name CSS spells it with, without its colons.
    pub fn cssName(self: PseudoElement) []const u8 {
        return switch (self) {
            .before => "before",
            .after => "after",
            .marker => "marker",
            .first_line => "first-line",
            .first_letter => "first-letter",
            .placeholder => "placeholder",
            .selection => "selection",
            .backdrop => "backdrop",
            .file_selector_button => "file-selector-button",
            .target_text => "target-text",
            .spelling_error => "spelling-error",
            .grammar_error => "grammar-error",
            .search_text => "search-text",
            .prefix => "prefix",
            .suffix => "suffix",
            .highlight => "highlight",
            .slotted => "slotted",
            .part => "part",
        };
    }

    pub fn named(text: []const u8) ?PseudoElement {
        for (std.enums.values(PseudoElement)) |pe| {
            // The two a shadow tree has, and `::highlight()`, take
            // arguments, and are never written without them.
            if (pe == .slotted or pe == .part or pe == .highlight) continue;
            if (std.ascii.eqlIgnoreCase(text, pe.cssName())) return pe;
        }
        return null;
    }

    /// Whether it selects an element rather than a box: the shadow tree's
    /// two, whose matches are elements of their own.
    pub fn isElementBacked(self: PseudoElement) bool {
        return self == .slotted or self == .part;
    }

    /// Whether `next` may follow `self` as a sub-pseudo-element: Selectors 4
    /// §3.6.4 allows it only where a specification says so.
    ///
    /// - `::before::marker` and `::after::marker`, CSS Pseudo-Elements 4
    ///   §4.2, for a generated box that is a list item.
    /// - `::first-letter::prefix` and `::first-letter::suffix`, §2.2.1.
    /// - After `::slotted()`, a tree-abiding pseudo-element, CSS Shadow 1
    ///   §3.2.4: `::slotted(li)::marker`.
    /// - After the other element-backed ones, `::part()` and
    ///   `::file-selector-button`, any pseudo-element at all, as if the
    ///   pseudo-element were a type selector, CSS Pseudo-Elements 4 §5 --
    ///   except `::part()` and `::slotted()`, which could never match there
    ///   and are refused rather than kept.
    pub fn canFollow(self: PseudoElement, next: PseudoElement) bool {
        return switch (self) {
            .before, .after => next == .marker,
            .first_letter => next == .prefix or next == .suffix,
            .slotted => switch (next) {
                .before, .after, .marker, .placeholder, .file_selector_button => true,
                else => false,
            },
            .part, .file_selector_button => !next.isSubOnly() and !next.isElementBacked(),
            else => false,
        };
    }

    /// Whether it exists only as a sub-pseudo-element.
    pub fn isSubOnly(self: PseudoElement) bool {
        return self == .prefix or self == .suffix;
    }

    /// Whether it is one of the highlight pseudo-elements, CSS
    /// Pseudo-Elements 4 §3: the ones that paint a range of text rather
    /// than make a box, and that inherit from the parent element's same
    /// highlight rather than from their own element -- which is
    /// `computed.resolveHighlight`, not `computed.resolve`.
    pub fn isHighlight(self: PseudoElement) bool {
        return switch (self) {
            .selection, .target_text, .spelling_error, .grammar_error, .search_text, .highlight => true,
            else => false,
        };
    }

    /// The four CSS 2 wrote with one colon, which Selectors 3 still accepts
    /// that way for the sake of every sheet written before it.
    fn legacy(text: []const u8) ?PseudoElement {
        const pe = named(text) orelse return null;
        return switch (pe) {
            .before, .after, .first_line, .first_letter => pe,
            else => null,
        };
    }
};

/// How deeply one selector may nest another.
///
/// `:is(:is(:is(...)))` is a selector that makes the matcher recurse, and the
/// matcher is handed documents by whoever supplied them. Bounded here, at
/// parse time, so that matching needs no counter of its own.
pub const max_nesting = 8;

/// One condition on a compound selector, beyond its type name.
pub const Condition = union(enum) {
    class: []const u8,
    id: []const u8,
    /// `:root`.
    root,
    /// `:scope`: the scoping root of the `@scope` rule the selector is in,
    /// and `:root` in a selector that is not in one -- Selectors 4 §8.4's
    /// answer for a scope with no root.
    scope,
    /// `:empty`.
    empty,
    /// Every positional pseudo-class, which are all one question asked with
    /// different numbers: `:first-child` is `:nth-child(1)`,
    /// `:last-of-type` is `:nth-last-of-type(1)`, and `:only-child` is both
    /// of the first two at once -- so it is two conditions rather than a
    /// kind of its own.
    nth: Nth,
    /// `:only-child` and `:only-of-type`.
    ///
    /// "Only" is "first and last" and nothing else, so it could be two `nth`
    /// conditions -- and was, until writing a selector back out doubled its
    /// specificity. §5.2 counts the pseudo-class rather than however it is
    /// implemented, and a tree that cannot tell `:only-child` from
    /// `:nth-child(1):nth-last-child(1)` cannot write either of them back as
    /// what it was. They are different selectors and CSS gives them
    /// different strengths.
    only: dom.Counting,
    /// `:is()`, `:where()` and `:not()`, which are one question with a
    /// polarity: does the element match one of these selectors, or none of
    /// them.
    logical: Logical,
    /// `:hover`, `:checked` and the rest: what is true of an element now
    /// rather than of how it was written. Every state the mask names has to
    /// be set, which is what lets one condition hold one pseudo-class.
    state: dom.State,
    /// `:lang(en)`, which matches `en` and `en-GB` alike.
    lang: []const u8,
    /// `:dir(ltr)` and `:dir(rtl)`. Null for any other word, which
    /// Selectors 4 makes valid and matching nothing.
    dir: ?dom.Direction,
    /// `:has()`: whether some element related to this one as each relative
    /// selector says matches it.
    has: []const Relative,
    /// `:host` and `:host(<compound>)`, CSS Shadow 1 §3.2.3: the shadow host
    /// of the tree the sheet styles, and only from a sheet that styles one.
    /// Empty is `:host` alone; otherwise the one compound selector the host
    /// itself has to match.
    host: []const Selector,
    /// `:host-context(<compound>)`: the shadow host, when it or one of its
    /// shadow-including ancestors matches the compound.
    host_context: []const Selector,
    attribute: struct {
        name: []const u8,
        /// An unprefixed attribute is the no-namespace one -- a default
        /// namespace never applies to an attribute, which is CSS's rule and
        /// the opposite of the one for type names.
        namespace: dom.Namespace = .none,
        op: AttrOp,
        value: []const u8 = "",
        /// `[attr=value i]`, which asks for the *value* to be compared
        /// without regard to ASCII case. `s` asks for the opposite and is the
        /// default, so it is parsed and changes nothing.
        ///
        /// It is the attribute's value only. Which attribute, and whether an
        /// element's name folds, are the document language's business and are
        /// asked of the adapter.
        fold: tokenizer.Fold = .exact,
    },
};

/// One compound selector: an optional type name and any number of conditions,
/// written without spaces -- `rect.a#b[c]`.
pub const Compound = struct {
    /// Null is `*`, which matches any element and counts for nothing.
    name: ?[]const u8 = null,
    /// Which namespace the name is in. `.any` unless the selector said
    /// otherwise or the sheet declared a default one.
    namespace: dom.Namespace = .any,
    conditions: []const Condition = &.{},
    /// How this attaches to the compound *after* it in `Selector.compounds`,
    /// which is the one to its left in the document. Meaningless on the last.
    combinator: Combinator = .descendant,
};

/// §5.2's specificity, as the three counts CSS 2.1 defines.
pub const Specificity = struct {
    /// `#id` conditions.
    a: u32 = 0,
    /// Classes and attribute conditions.
    b: u32 = 0,
    /// Type names.
    c: u32 = 0,

    /// One number that orders the same way, so a cascade is a comparison.
    ///
    /// Eleven bits for each of the counts that a condition contributes to and
    /// ten for the one a compound does, which is thirty-two exactly. The
    /// widths are not spare room; they are the bounds, and the assertion below
    /// is what keeps them so. Ten bits apiece looked like room to spare and
    /// was not: a selector may carry `max_compounds * max_conditions`
    /// conditions, which is 1024, and 1024 does not fit in ten bits -- so
    /// thirty-two compounds of thirty-two classes overflowed `b` into `a` and
    /// ranked exactly as `#id` does. That is a silently wrong cascade reachable
    /// from a stylesheet this parser accepts, which is the one kind of failure
    /// this library is written not to have.
    pub fn rank(self: Specificity) u32 {
        return (self.a << 21) | (self.b << 10) | self.c;
    }

    /// Add `other`'s counts to this one. What a compound does to the selector
    /// it is part of.
    pub fn add(self: *Specificity, other: Specificity) void {
        self.a += other.a;
        self.b += other.b;
        self.c += other.c;
    }

    /// The more specific of two, which is what `:is()` and `:not()` are worth.
    ///
    /// Selectors §17: their specificity is that of the most specific selector
    /// in them, whether or not that is the one that ends up matching. It is a
    /// property of the selector as written rather than of the element it is
    /// matched against, which is what keeps a cascade from depending on which
    /// branch happened to fire.
    pub fn moreSpecific(x: Specificity, y: Specificity) Specificity {
        return if (y.rank() > x.rank()) y else x;
    }

    comptime {
        // A packing is only an ordering while every count fits its own field,
        // and what bounds the counts is `max_compounds` and `max_conditions`.
        // So the two are tied together here rather than being checked by
        // eye: raising a bound without widening a field fails the build
        // instead of quietly making two different selectors rank alike.
        const max_per_selector = max_compounds * max_conditions;
        std.debug.assert(max_per_selector <= (1 << 11) - 1); // `a` and `b`
        std.debug.assert(max_compounds <= (1 << 10) - 1); // `c`, one name per compound
    }
};

/// One complex selector, held **subject first**: `compounds[0]` is the element
/// the rule applies to and the rest are its ancestors or siblings.
pub const Selector = struct {
    compounds: []const Compound,
    specificity: Specificity,
    /// The pseudo-element it ends in, if any, which makes it select a part
    /// of the subject rather than the subject. See `PseudoElement`.
    pseudo_element: ?PseudoElement = null,
    /// What is asked of that part rather than of its element:
    /// `p::before:hover`, Selectors 4 §3.6.3. Only the user-action
    /// pseudo-classes, and `:is()`, `:not()` and `:where()` of nothing
    /// else, may follow a pseudo-element, and they are asked of the state
    /// the caller says the part is in.
    part_conditions: []const Condition = &.{},
    /// For `::slotted()`, the compound the slotted element has to match.
    slotted: []const Selector = &.{},
    /// For `::part()`, the names the element has to carry, every one.
    parts: []const []const u8 = &.{},
    /// For `::highlight()`, the name the highlight was registered under,
    /// as written: a `<custom-ident>`, so compared exactly.
    highlight: []const u8 = "",
    /// The pseudo-elements of that pseudo-element, in order:
    /// `p::before::marker` is `.before` and then `.marker` here, each asked
    /// what it is doing on its own. See `PseudoElement.canFollow`.
    sub_pseudo: []const PseudoCompound = &.{},

    /// The whole chain of pseudo-elements, the first one included.
    pub fn pseudoAt(self: Selector, i: usize) PseudoCompound {
        if (i == 0) return .{ .element = self.pseudo_element.?, .conditions = self.part_conditions };
        return self.sub_pseudo[i - 1];
    }

    /// How long that chain is: 0 for a selector of an element.
    pub fn pseudoLen(self: Selector) usize {
        return if (self.pseudo_element == null) 0 else 1 + self.sub_pseudo.len;
    }
};

/// One pseudo-element of a chain, and what is asked of it:
/// `::marker:hover`'s `.marker` and `:hover`. Selectors 4 calls it a
/// pseudo-compound selector.
pub const PseudoCompound = struct {
    element: PseudoElement,
    conditions: []const Condition = &.{},
};

/// The longest chain of pseudo-elements one selector may end in:
/// `x::part(a)::before::marker` is as long as any specification makes one.
pub const max_pseudo_chain = 3;

/// The states a user's action puts something in, Selectors 4 §9: the only
/// ones a part of an element can be asked about.
pub const user_action: dom.State = .{ .hover = true, .active = true, .focus = true, .focus_visible = true, .focus_within = true };

/// Whether a condition asks only what a part of an element can be asked.
fn isPartCondition(c: Condition) bool {
    switch (c) {
        .state => |want| return user_action.has(want),
        .logical => |l| {
            for (l.of) |sub| {
                if (sub.compounds.len != 1 or sub.pseudo_element != null) return false;
                const only = sub.compounds[0];
                if (only.name != null or only.namespace != .any) return false;
                if (only.conditions.len == 0) return false;
                for (only.conditions) |inner| if (!isPartCondition(inner)) return false;
            }
            return true;
        },
        else => return false,
    }
}

/// Whether a part in `state` is what `conditions` ask for.
pub fn partHolds(conditions: []const Condition, state: dom.State) bool {
    for (conditions) |c| if (!partHoldsOne(c, state)) return false;
    return true;
}

fn partHoldsOne(c: Condition, state: dom.State) bool {
    return switch (c) {
        .state => |want| state.has(want),
        .logical => |l| blk: {
            for (l.of) |sub| {
                if (partHolds(sub.compounds[0].conditions, state)) break :blk !l.negated;
            }
            break :blk l.negated;
        },
        // `isPartCondition` let nothing else in.
        else => false,
    };
}

/// How many selectors a document may still produce.
///
/// Carried rather than counted afterwards, and checked as each selector is
/// *taken*: a rule is one selector list, so a count made after the list is
/// built has already allocated however many it asked for, which is the
/// allocation the bound exists to refuse.
pub const Budget = struct {
    used: *u32,
    limit: u32,

    fn take(self: Budget) Error!void {
        if (self.used.* == self.limit) return error.TooManyCssSelectors;
        self.used.* += 1;
    }
};

/// What `@namespace` left in force when a rule was reached.
///
/// A prefix cannot be resolved by the selector parser alone: it is bound by
/// an at-rule somewhere earlier in the sheet, so the sheet has to hand the
/// bindings down. CSS requires every `@namespace` to precede every style
/// rule, which is what makes that a hand-down rather than two passes.
pub const Namespaces = struct {
    /// What an unprefixed *type* name means. Null leaves it `.any`, which is
    /// what a sheet with no `@namespace` at all wants -- and an unprefixed
    /// attribute is unaffected either way.
    default: ?[]const u8 = null,
    bound: []const Binding = &.{},

    pub const Binding = struct { prefix: []const u8, uri: []const u8 };

    pub fn lookup(self: Namespaces, prefix: []const u8) ?[]const u8 {
        for (self.bound) |b| {
            if (std.mem.eql(u8, b.prefix, prefix)) return b.uri;
        }
        return null;
    }
};

/// How one selector list is to be read.
pub const Options = struct {
    /// How many selectors the document may still produce.
    budget: Budget,
    level: Level = .css2,
    namespaces: Namespaces = .{},
};

/// `a, b, c` -- every selector of one rule's prelude.
pub fn parseList(
    arena: Allocator,
    text: []const u8,
    options: Options,
) Error![]const Selector {
    var p: Parser = .{
        .arena = arena,
        .text = text,
        .t = .init(text),
        .tok = undefined,
        .level = options.level,
        .budget = options.budget,
        .namespaces = options.namespaces,
    };
    p.tok = p.t.next();
    const list = try p.selectorList();
    // `selectorList` stops at the end or at a `)`, and at the top level
    // there is no `)` to stop at.
    if (p.tok.tag != .eof) return error.BadSelector;
    return list;
}

/// A pseudo-element names a box, and there is no box inside `:is()`,
/// `:not()`, `:has()` or `of S`.
fn noPseudoElements(list: []const Selector) Error!void {
    for (list) |sel| if (sel.pseudo_element != null) return error.BadSelector;
}

/// A whole number as `An+B` writes one, sign and all.
fn intOf(text: []const u8) Error!i32 {
    return std.fmt.parseInt(i32, text, 10) catch error.BadSelector;
}

/// What follows the `n` in a unit like `n-1`, or null when nothing does.
///
/// `2n-1` arrives as one dimension whose unit is `n-1`, because `-` and a
/// digit continue an identifier -- so the `b` of it is hidden inside the unit
/// rather than being a token of its own.
/// What follows the `n` in a dimension's unit, or in an identifier that
/// stands in for one.
const Tail = union(enum) {
    /// `n`: nothing more, so a signed `b` may follow as its own tokens.
    none,
    /// `n-`: §9.2's `<ndash-dimension>`, where the minus is welded to the
    /// unit and the digits are a separate token -- `3n- 1` is `3n-1`, and
    /// the space is allowed because the grammar puts one there.
    dash,
    /// `n-1`, `n+1`: the whole of `b` was in the unit.
    value: i32,
};

fn unitTail(unit: []const u8) Error!Tail {
    if (unit.len == 0) return error.BadSelector;
    if (unit[0] != 'n' and unit[0] != 'N') return error.BadSelector;
    if (unit.len == 1) return .none;
    const rest = unit[1..];
    if (rest[0] != '-' and rest[0] != '+') return error.BadSelector;
    if (rest.len == 1) {
        // `n+` is not a thing; only the minus may stand on its own, which
        // is what makes `<ndash-dimension>` a case and `n+` an error.
        if (rest[0] != '-') return error.BadSelector;
        return .dash;
    }
    return .{ .value = try intOf(rest) };
}

const Parser = struct {
    arena: Allocator,
    text: []const u8,
    t: tokenizer.Tokenizer,
    tok: tokenizer.Token,
    level: Level,
    budget: Budget,
    namespaces: Namespaces,
    /// How many `:is()`-shaped selectors this one is inside, which is what
    /// `max_nesting` bounds and what tells `complex` that a `)` ends it.
    depth: u32 = 0,
    /// Inside a `:has()`, where another `:has()` is not allowed.
    in_has: bool = false,
    /// The pseudo-element the selector being read ended in, once read.
    pseudo_element: ?PseudoElement = null,
    /// And what its compound asked of the part after it.
    part_conditions: []const Condition = &.{},
    /// And, for the shadow tree's two, their arguments.
    slotted: []const Selector = &.{},
    parts: []const []const u8 = &.{},
    /// And `::highlight()`'s.
    highlight: []const u8 = "",
    /// The pseudo-elements after the first, `Selector.sub_pseudo`.
    sub_pseudo: [max_pseudo_chain - 1]PseudoCompound = undefined,
    sub_len: u8 = 0,

    fn bump(self: *Parser) void {
        self.tok = self.t.next();
    }

    /// Whitespace, answering whether any was there -- which is what the
    /// descendant combinator is written as. A comment is not whitespace for
    /// that purpose, and does not need to be skipped here: the tokenizer
    /// consumes one where it stands, which is what leaves `a/**/b` as one
    /// compound rather than two.
    fn spaces(self: *Parser) bool {
        if (self.tok.tag != .whitespace) return false;
        while (self.tok.tag == .whitespace) self.bump();
        return true;
    }

    fn isDelim(self: *const Parser, c: u8) bool {
        return self.tok.tag == .delim and self.text[self.tok.loc.start] == c;
    }

    /// `a, b, c`. Stops at the end, or -- inside `:is()` and its relatives --
    /// at the `)` that closes it.
    fn selectorList(self: *Parser) Error![]const Selector {
        var out: std.ArrayList(Selector) = .empty;
        while (true) {
            try self.budget.take();
            try out.append(self.arena, try self.complex());
            if (self.tok.tag != .comma) break;
            self.bump();
        }
        return out.toOwnedSlice(self.arena);
    }

    /// Whether the current token ends a selector rather than continuing one.
    fn atEnd(self: *const Parser) bool {
        return switch (self.tok.tag) {
            .eof, .comma => true,
            .close_paren => self.depth > 0,
            else => false,
        };
    }

    /// How many pseudo-elements the selector being read has so far.
    fn chainLen(self: *const Parser) usize {
        return if (self.pseudo_element == null) 0 else 1 + @as(usize, self.sub_len);
    }

    /// Give the `i`th pseudo-element of the chain what was asked of it.
    fn setChainConditions(self: *Parser, i: usize, conditions: []const Condition) Allocator.Error!void {
        const kept = try self.arena.dupe(Condition, conditions);
        if (i == 0) self.part_conditions = kept else self.sub_pseudo[i - 1].conditions = kept;
    }

    /// A pseudo-element has been read: the first, or one of the last.
    fn addPseudoElement(self: *Parser, pe: PseudoElement) Error!void {
        const len = self.chainLen();
        if (len == 0) {
            if (pe.isSubOnly()) return error.UnsupportedSelector;
            self.pseudo_element = pe;
            return;
        }
        const last = if (len == 1) self.pseudo_element.? else self.sub_pseudo[len - 2].element;
        if (!last.canFollow(pe) or len == max_pseudo_chain) return error.UnsupportedSelector;
        self.sub_pseudo[len - 1] = .{ .element = pe };
        self.sub_len += 1;
    }

    /// One complex selector: compounds joined by combinators, stored subject
    /// first. Stops on a comma, at the end, or at the `)` of an enclosing
    /// `:is()`.
    fn complex(self: *Parser) Error!Selector {
        const outer = self.pseudo_element;
        const outer_part = self.part_conditions;
        const outer_slotted = self.slotted;
        const outer_parts = self.parts;
        const outer_highlight = self.highlight;
        const outer_sub = self.sub_pseudo;
        const outer_sub_len = self.sub_len;
        self.sub_len = 0;
        self.pseudo_element = null;
        self.part_conditions = &.{};
        self.slotted = &.{};
        self.parts = &.{};
        self.highlight = "";
        defer {
            self.pseudo_element = outer;
            self.part_conditions = outer_part;
            self.slotted = outer_slotted;
            self.parts = outer_parts;
            self.highlight = outer_highlight;
            self.sub_pseudo = outer_sub;
            self.sub_len = outer_sub_len;
        }

        var parts: [max_compounds]Compound = undefined;
        // `links[k]` is the combinator written to the left of `parts[k]`.
        var links: [max_compounds]Combinator = undefined;
        var count: usize = 0;
        var spec: Specificity = .{};

        var pending: Combinator = .descendant;
        while (true) {
            var spaced = self.spaces();
            // An explicit combinator overrides the whitespace around it, so
            // `a > b` links with `child` rather than with both.
            var explicit = false;
            while (true) {
                const comb: Combinator = if (self.isDelim('>'))
                    .child
                else if (self.isDelim('+'))
                    .adjacent
                else if (self.isDelim('~'))
                    .sibling
                else
                    break;
                // Two combinators in a row is not a selector, and neither
                // is one with nothing to its left: `> a` says "a child of
                // what?" and there is no answer until a selector can be
                // relative to something, which is what `:has()` is for and
                // this is not.
                if (explicit or count == 0) return error.BadSelector;
                pending = comb;
                explicit = true;
                self.bump();
                spaced = self.spaces() or spaced;
            }
            if (self.atEnd()) {
                // Trailing whitespace is fine; a trailing combinator is not.
                if (explicit) return error.BadSelector;
                break;
            }
            // Two compounds with neither whitespace nor a combinator between
            // them means the compound parser stopped at something it could
            // not read.
            if (!explicit and count > 0 and !spaced) return error.BadSelector;

            if (count == max_compounds) return error.SelectorTooComplex;
            // A pseudo-element ends the selector: nothing may be related to
            // a box that is not an element.
            if (self.pseudo_element != null) return error.BadSelector;
            parts[count] = try self.compound(&spec);
            links[count] = pending;
            count += 1;
            pending = .descendant;
        }
        if (count == 0) return error.BadSelector;

        // Subject first, each carrying the combinator that stood to its left.
        const compounds = try self.arena.alloc(Compound, count);
        for (compounds, 0..) |*slot, j| {
            const k = count - 1 - j;
            slot.* = parts[k];
            slot.combinator = links[k];
        }
        return .{
            .compounds = compounds,
            .specificity = spec,
            .pseudo_element = self.pseudo_element,
            .part_conditions = self.part_conditions,
            .slotted = self.slotted,
            .parts = self.parts,
            .highlight = self.highlight,
            .sub_pseudo = try self.arena.dupe(PseudoCompound, self.sub_pseudo[0..self.sub_len]),
        };
    }

    /// `rect.a#b[c=d]`, adding what it is worth to `spec` as it goes.
    fn compound(self: *Parser, spec: *Specificity) Error!Compound {
        var name: ?[]const u8 = null;
        var conditions: [max_conditions]Condition = undefined;
        var count: usize = 0;
        var anything = false;

        var namespace: dom.Namespace = if (self.namespaces.default) |d|
            .{ .uri = d }
        else
            .any;

        // A prefix, if there is one: `ns|`, `*|` or a bare `|`.
        if (try self.prefix()) |ns| {
            namespace = ns;
            anything = true;
        }

        if (self.isDelim('*')) {
            // `*` matches everything and counts for nothing.
            anything = true;
            self.bump();
        } else if (self.tok.tag == .ident) {
            name = self.tok.value.slice(self.text);
            spec.c += 1;
            anything = true;
            self.bump();
        } else if (anything) {
            // A prefix has to qualify something: `ns|` alone is not a name.
            return error.BadSelector;
        }

        // Where the conditions on the part begin, once a pseudo-element has
        // been read. What follows each pseudo-element of a chain is that
        // one's, and is moved to it when the next begins.
        var part_from: ?usize = null;
        while (true) {
            // After a pseudo-element, only the pseudo-classes Selectors 4
            // allows on one may follow -- a user action's, and the logical
            // ones of nothing else -- and a pseudo-element of it.
            if (self.pseudo_element != null) {
                if (part_from == null) part_from = count;
                switch (self.tok.tag) {
                    .open_square, .hash => return error.UnsupportedSelector,
                    else => if (self.isDelim('.')) return error.UnsupportedSelector,
                }
            }
            if (self.tok.tag == .colon) {
                if (count == max_conditions) return error.SelectorTooComplex;
                const before = count;
                const chain = self.chainLen();
                const n = try self.pseudo(&conditions, &count, spec);
                spec.b += n;
                anything = true;
                if (chain > 0 and self.chainLen() > chain) {
                    // A sub-pseudo-element: what was asked since the last
                    // one began was that one's.
                    try self.setChainConditions(chain - 1, conditions[part_from.?..before]);
                    count = part_from.?;
                    continue;
                }
                if (part_from != null) {
                    for (conditions[before..count]) |c| {
                        if (!isPartCondition(c)) return error.UnsupportedSelector;
                    }
                }
                continue;
            }

            if (self.isDelim('.')) {
                self.bump();
                if (self.tok.tag != .ident) return error.BadSelector;
                if (count == max_conditions) return error.SelectorTooComplex;
                conditions[count] = .{ .class = self.tok.value.slice(self.text) };
                spec.b += 1;
                count += 1;
                self.bump();
                anything = true;
                continue;
            }
            if (self.tok.tag == .hash) {
                // `#0ff` is a perfectly good colour and not an identifier, so
                // it cannot be an id selector. The tokenizer works that out
                // as it reads the token, which the byte scanner this replaced
                // could not: it took any run of name characters and so read
                // `#0ff` as an id nothing could have.
                if (!self.tok.is_id) return error.BadSelector;
                if (count == max_conditions) return error.SelectorTooComplex;
                conditions[count] = .{ .id = self.tok.value.slice(self.text) };
                spec.a += 1;
                count += 1;
                self.bump();
                anything = true;
                continue;
            }
            if (self.tok.tag == .open_square) {
                if (count == max_conditions) return error.SelectorTooComplex;
                conditions[count] = try self.attribute();
                spec.b += 1;
                count += 1;
                anything = true;
                continue;
            }
            break;
        }

        if (!anything) return error.BadSelector;
        const own = part_from orelse count;
        if (part_from) |from| {
            try self.setChainConditions(self.chainLen() - 1, conditions[from..count]);
        }
        return .{
            .name = name,
            .namespace = namespace,
            .conditions = try self.arena.dupe(Condition, conditions[0..own]),
        };
    }

    /// The `ns|`, `*|` or `|` in front of a name, or null when there is
    /// none.
    ///
    /// Two tokens of lookahead, because a `|` begins more than one thing.
    /// `a|b` is a qualified name and `a|=b` is the `|=` operator with `a` as
    /// its attribute, and nothing tells them apart until the token after the
    /// `|` -- so the position is saved and put back when what follows turns
    /// out not to be a prefix.
    fn prefix(self: *Parser) Error!?dom.Namespace {
        const saved = self.mark();

        var written: ?[]const u8 = null;
        var any = false;
        if (self.isDelim('*')) {
            any = true;
            self.bump();
        } else if (self.tok.tag == .ident) {
            written = self.tok.value.slice(self.text);
            self.bump();
        }
        // A bare `|name` asks for the no-namespace one, and reaches here
        // with neither of those set.

        if (!self.isDelim('|')) {
            self.restore(saved);
            return null;
        }
        self.bump();
        if (self.isDelim('=')) {
            // `|=` after a name is the operator, not a prefix on it.
            self.restore(saved);
            return null;
        }

        // Asked before the prefix is resolved, so that a drawing hears "this
        // library does not read namespaces" rather than "that prefix is not
        // bound", which would be true and unhelpful.
        if (!self.level.allows(.modern)) return error.UnsupportedSelector;
        if (any) return .any;
        const w = written orelse return .none;
        // An unbound prefix makes the selector invalid rather than matching
        // nothing: Selectors §6.1.1, and the difference matters because an
        // invalid selector takes its whole rule with it.
        return .{ .uri = self.namespaces.lookup(w) orelse return error.BadSelector };
    }

    const Mark = struct { t: tokenizer.Tokenizer, tok: tokenizer.Token };

    fn mark(self: *const Parser) Mark {
        return .{ .t = self.t, .tok = self.tok };
    }

    fn restore(self: *Parser, m: Mark) void {
        self.t = m.t;
        self.tok = m.tok;
    }

    /// A pseudo-class, with `self.tok` on the `:`.
    ///
    /// Appends one condition -- `:only-child` is "first and last" and
    /// there is nothing gained by giving it a kind of its own -- and returns
    /// how much it is worth. A pseudo-class counts as a class does, which is
    /// what §5.2 says of every one of them.
    fn pseudo(
        self: *Parser,
        conditions: *[max_conditions]Condition,
        count: *usize,
        spec: *Specificity,
    ) Error!u32 {
        self.bump();
        // Two colons is a pseudo-*element*: a part of the element, such as
        // the box `::before` makes, rather than a condition on it. It is
        // worth what a type selector is, and it ends the selector.
        if (self.tok.tag == .colon) {
            if (!self.level.allows(.dynamic)) return error.UnsupportedSelector;
            self.bump();
            if (self.tok.tag == .function) return self.functionalPseudoElement(spec);
            if (self.tok.tag != .ident) return error.BadSelector;
            var pe_buf: [32]u8 = undefined;
            const pe_name = tokenizer.decode(self.text, self.tok.value, &pe_buf) catch
                return error.UnsupportedSelector;
            try self.addPseudoElement(PseudoElement.named(pe_name) orelse return error.UnsupportedSelector);
            spec.c += 1;
            self.bump();
            return 0;
        }

        const functional = self.tok.tag == .function;
        if (self.tok.tag != .ident and !functional) return error.BadSelector;
        const name = self.tok.value;

        // Every pseudo-class here is Selectors 3 or later, so a sheet read as
        // CSS 2 may not have one. Refused rather than dropped: a rule that
        // was meant to apply and silently did not is the failure this is
        // built to avoid.
        if (!self.level.allows(.modern)) return error.UnsupportedSelector;

        const add = struct {
            fn one(cs: *[max_conditions]Condition, n: *usize, c: Condition) Error!void {
                if (n.* == max_conditions) return error.SelectorTooComplex;
                cs[n.*] = c;
                n.* += 1;
            }
        }.one;

        if (!functional) {
            const simple = std.StaticStringMapWithEql(
                Condition,
                std.static_string_map.eqlAsciiIgnoreCase,
            ).initComptime(.{
                .{ "root", Condition{ .root = {} } },
                .{ "scope", Condition{ .scope = {} } },
                .{ "host", Condition{ .host = &.{} } },
                .{ "empty", Condition{ .empty = {} } },
                .{ "first-child", Condition{ .nth = .{ .b = 1 } } },
                .{ "last-child", Condition{ .nth = .{ .b = 1, .from = .end } } },
                .{ "first-of-type", Condition{ .nth = .{ .b = 1, .of = .same_type } } },
                .{ "last-of-type", Condition{ .nth = .{ .b = 1, .of = .same_type, .from = .end } } },
                // Everything a document can be *doing* rather than saying.
                // Each is one bit, so `:hover:focus` is two conditions and
                // there is nothing to combine.
                .{ "link", Condition{ .state = .{ .link = true } } },
                .{ "visited", Condition{ .state = .{ .visited = true } } },
                .{ "any-link", Condition{ .state = .{ .link = true } } },
                .{ "hover", Condition{ .state = .{ .hover = true } } },
                .{ "active", Condition{ .state = .{ .active = true } } },
                .{ "focus", Condition{ .state = .{ .focus = true } } },
                .{ "focus-visible", Condition{ .state = .{ .focus_visible = true } } },
                .{ "focus-within", Condition{ .state = .{ .focus_within = true } } },
                .{ "target", Condition{ .state = .{ .target = true } } },
                .{ "enabled", Condition{ .state = .{ .enabled = true } } },
                .{ "disabled", Condition{ .state = .{ .disabled = true } } },
                .{ "checked", Condition{ .state = .{ .checked = true } } },
                .{ "indeterminate", Condition{ .state = .{ .indeterminate = true } } },
                .{ "required", Condition{ .state = .{ .required = true } } },
                .{ "optional", Condition{ .state = .{ .optional = true } } },
                .{ "read-only", Condition{ .state = .{ .read_only = true } } },
                .{ "read-write", Condition{ .state = .{ .read_write = true } } },
                .{ "default", Condition{ .state = .{ .default = true } } },
                .{ "placeholder-shown", Condition{ .state = .{ .placeholder_shown = true } } },
            });
            const both = std.StaticStringMapWithEql(
                dom.Counting,
                std.static_string_map.eqlAsciiIgnoreCase,
            ).initComptime(.{
                .{ "only-child", dom.Counting.any_type },
                .{ "only-of-type", dom.Counting.same_type },
            });

            // A pseudo-class name folds, always: it is CSS's own vocabulary
            // rather than anything the document wrote, so `:FIRST-CHILD` is
            // `:first-child` even in XML.
            var buf: [32]u8 = undefined;
            const text = tokenizer.decode(self.text, name, &buf) catch
                return error.UnsupportedSelector;

            if (simple.get(text)) |c| {
                // A state, or the scoping root, is not a thing a still
                // picture has.
                if ((c == .state or c == .scope or c == .host) and !self.level.allows(.dynamic)) return error.UnsupportedSelector;
                try add(conditions, count, c);
                self.bump();
                return 1;
            }
            // `:before` and its three CSS 2 relatives, which are
            // pseudo-elements written the old way.
            if (PseudoElement.legacy(text)) |pe| {
                if (!self.level.allows(.dynamic)) return error.UnsupportedSelector;
                // Only ever first: `::before:after` is not a chain.
                if (self.pseudo_element != null) return error.UnsupportedSelector;
                self.pseudo_element = pe;
                spec.c += 1;
                self.bump();
                return 0;
            }
            if (both.get(text)) |of| {
                try add(conditions, count, .{ .only = of });
                self.bump();
                return 1;
            }
            return error.UnsupportedSelector;
        }

        var name_buf: [32]u8 = undefined;
        const fn_name = tokenizer.decode(self.text, name, &name_buf) catch
            return error.UnsupportedSelector;

        // `:is()`, `:where()` and `:not()` hold selectors rather than
        // numbers, which is what makes specificity something built rather
        // than counted: theirs is the most specific thing they contain, and
        // `:where()`'s is nothing at all.
        const Kind = struct { negated: bool, counts: bool };
        const logical = std.StaticStringMapWithEql(
            Kind,
            std.static_string_map.eqlAsciiIgnoreCase,
        ).initComptime(.{
            .{ "is", Kind{ .negated = false, .counts = true } },
            .{ "where", Kind{ .negated = false, .counts = false } },
            .{ "not", Kind{ .negated = true, .counts = true } },
        });
        if (logical.get(fn_name)) |kind| {
            self.depth += 1;
            defer self.depth -= 1;
            if (self.depth > max_nesting) return error.SelectorTooComplex;

            self.bump(); // past the function token, which carries its own `(`
            _ = self.spaces();
            const of = try self.selectorList();
            if (self.tok.tag != .close_paren) return error.BadSelector;
            self.bump();
            try noPseudoElements(of);

            try add(conditions, count, .{ .logical = .{ .of = of, .negated = kind.negated, .counts = kind.counts } });
            if (!kind.counts) return 0;
            var worst: Specificity = .{};
            for (of) |sub| worst = Specificity.moreSpecific(worst, sub.specificity);
            // Its own contribution is what it contains, not a class of its
            // own -- so it is added here rather than returned as a count.
            spec.add(worst);
            return 0;
        }

        const kinds = std.StaticStringMapWithEql(
            Nth,
            std.static_string_map.eqlAsciiIgnoreCase,
        ).initComptime(.{
            .{ "nth-child", Nth{} },
            .{ "nth-last-child", Nth{ .from = .end } },
            .{ "nth-of-type", Nth{ .of = .same_type } },
            .{ "nth-last-of-type", Nth{ .of = .same_type, .from = .end } },
        });
        if (std.ascii.eqlIgnoreCase(fn_name, "has") or std.ascii.eqlIgnoreCase(fn_name, "dir") or
            std.ascii.eqlIgnoreCase(fn_name, "host") or std.ascii.eqlIgnoreCase(fn_name, "host-context"))
        {
            if (!self.level.allows(.dynamic)) return error.UnsupportedSelector;
        }
        if (std.ascii.eqlIgnoreCase(fn_name, "host") or std.ascii.eqlIgnoreCase(fn_name, "host-context")) {
            // One compound selector, which the host -- or, for the context
            // form, one of its ancestors -- has to match.
            self.depth += 1;
            defer self.depth -= 1;
            if (self.depth > max_nesting) return error.SelectorTooComplex;
            self.bump();
            _ = self.spaces();
            const arg = try self.complex();
            if (arg.compounds.len != 1 or arg.pseudo_element != null) return error.BadSelector;
            _ = self.spaces();
            if (self.tok.tag != .close_paren) return error.BadSelector;
            self.bump();
            const wrapped = try self.arena.alloc(Selector, 1);
            wrapped[0] = arg;
            try add(conditions, count, if (std.ascii.eqlIgnoreCase(fn_name, "host")) .{ .host = wrapped } else .{ .host_context = wrapped });
            // A pseudo-class, and its argument's worth.
            spec.add(arg.specificity);
            return 1;
        }
        if (std.ascii.eqlIgnoreCase(fn_name, "has")) {
            // Selectors 4 §4.5: a `:has()` inside a `:has()` is not a
            // selector at all.
            if (self.in_has) return error.BadSelector;
            self.depth += 1;
            defer self.depth -= 1;
            if (self.depth > max_nesting) return error.SelectorTooComplex;
            self.in_has = true;
            defer self.in_has = false;

            self.bump(); // past the function token, which carries its own `(`
            var list: std.ArrayList(Relative) = .empty;
            var worst: Specificity = .{};
            while (true) {
                try self.budget.take();
                _ = self.spaces();
                const comb: Combinator = if (self.isDelim('>'))
                    .child
                else if (self.isDelim('+'))
                    .adjacent
                else if (self.isDelim('~'))
                    .sibling
                else
                    .descendant;
                if (comb != .descendant) {
                    self.bump();
                    _ = self.spaces();
                }
                const sel = try self.complex();
                if (sel.pseudo_element != null) return error.BadSelector;
                worst = Specificity.moreSpecific(worst, sel.specificity);
                try list.append(self.arena, .{ .combinator = comb, .selector = sel });
                if (self.tok.tag != .comma) break;
                self.bump();
            }
            if (self.tok.tag != .close_paren) return error.BadSelector;
            self.bump();
            try add(conditions, count, .{ .has = try list.toOwnedSlice(self.arena) });
            // Worth the most specific thing it holds, as `:is()` is.
            spec.add(worst);
            return 0;
        }

        if (std.ascii.eqlIgnoreCase(fn_name, "dir")) {
            self.bump(); // past the function token, which carries its own `(`
            _ = self.spaces();
            if (self.tok.tag != .ident) return error.BadSelector;
            const word = self.tok.value.slice(self.text);
            const dir: ?dom.Direction = if (std.ascii.eqlIgnoreCase(word, "ltr"))
                .ltr
            else if (std.ascii.eqlIgnoreCase(word, "rtl"))
                .rtl
            else
                null;
            self.bump();
            _ = self.spaces();
            if (self.tok.tag != .close_paren) return error.BadSelector;
            self.bump();
            try add(conditions, count, .{ .dir = dir });
            return 1;
        }

        if (std.ascii.eqlIgnoreCase(fn_name, "lang")) {
            self.bump(); // past the function token, which carries its own `(`
            _ = self.spaces();
            const tag = switch (self.tok.tag) {
                .ident, .string => self.tok.value.slice(self.text),
                else => return error.BadSelector,
            };
            if (tag.len == 0) return error.BadSelector;
            self.bump();
            _ = self.spaces();
            if (self.tok.tag != .close_paren) return error.BadSelector;
            self.bump();
            try add(conditions, count, .{ .lang = tag });
            return 1;
        }

        var nth = kinds.get(fn_name) orelse return error.UnsupportedSelector;

        self.bump(); // past the function token, which carries its own `(`
        const ab = try self.anPlusB();
        nth.a = ab.a;
        nth.b = ab.b;
        // `of S`, which only the two that count every sibling take.
        var worth: Specificity = .{ .b = 1 };
        if (self.tok.tag == .ident and std.ascii.eqlIgnoreCase(self.tok.value.slice(self.text), "of")) {
            if (nth.of != .any_type) return error.BadSelector;
            self.depth += 1;
            defer self.depth -= 1;
            if (self.depth > max_nesting) return error.SelectorTooComplex;
            self.bump();
            _ = self.spaces();
            nth.filter = try self.selectorList();
            try noPseudoElements(nth.filter);
            // The pseudo-class, and the most specific selector in S.
            var worst: Specificity = .{};
            for (nth.filter) |sub| worst = Specificity.moreSpecific(worst, sub.specificity);
            worth.add(worst);
        }
        if (self.tok.tag != .close_paren) return error.BadSelector;
        self.bump();
        try add(conditions, count, .{ .nth = nth });
        spec.add(worth);
        return 0;
    }

    /// `::slotted(<compound>)`, `::part(<ident>+)` and
    /// `::highlight(<custom-ident>)`, with `self.tok` on the function. Each
    /// is worth a pseudo-element, and `::slotted()` its argument's worth
    /// besides.
    fn functionalPseudoElement(self: *Parser, spec: *Specificity) Error!u32 {
        var name_buf: [32]u8 = undefined;
        const name = tokenizer.decode(self.text, self.tok.value, &name_buf) catch
            return error.UnsupportedSelector;
        // The shadow tree's two are only ever first; see `canFollow`.
        const shadow = std.ascii.eqlIgnoreCase(name, "slotted") or std.ascii.eqlIgnoreCase(name, "part");
        if (shadow and self.pseudo_element != null) return error.UnsupportedSelector;
        if (std.ascii.eqlIgnoreCase(name, "slotted")) {
            self.depth += 1;
            defer self.depth -= 1;
            if (self.depth > max_nesting) return error.SelectorTooComplex;
            self.bump();
            _ = self.spaces();
            const arg = try self.complex();
            if (arg.compounds.len != 1 or arg.pseudo_element != null) return error.BadSelector;
            _ = self.spaces();
            if (self.tok.tag != .close_paren) return error.BadSelector;
            self.bump();
            const wrapped = try self.arena.alloc(Selector, 1);
            wrapped[0] = arg;
            self.slotted = wrapped;
            self.pseudo_element = .slotted;
            spec.c += 1;
            spec.add(arg.specificity);
            return 0;
        }
        if (std.ascii.eqlIgnoreCase(name, "part")) {
            self.bump();
            var names: std.ArrayList([]const u8) = .empty;
            while (true) {
                _ = self.spaces();
                if (self.tok.tag == .close_paren) break;
                if (self.tok.tag != .ident) return error.BadSelector;
                try names.append(self.arena, self.tok.value.slice(self.text));
                self.bump();
            }
            if (names.items.len == 0) return error.BadSelector;
            self.bump();
            self.parts = try names.toOwnedSlice(self.arena);
            self.pseudo_element = .part;
            spec.c += 1;
            return 0;
        }
        if (std.ascii.eqlIgnoreCase(name, "highlight")) {
            self.bump();
            _ = self.spaces();
            if (self.tok.tag != .ident) return error.BadSelector;
            const ident = self.tok.value.slice(self.text);
            // A `<custom-ident>`, which may not be a CSS-wide keyword.
            if (syntax.isReserved(ident)) return error.BadSelector;
            self.bump();
            _ = self.spaces();
            if (self.tok.tag != .close_paren) return error.BadSelector;
            self.bump();
            try self.addPseudoElement(.highlight);
            self.highlight = ident;
            spec.c += 1;
            return 0;
        }
        return error.UnsupportedSelector;
    }

    /// Selectors §9.2's `An+B`, which is more shapes than it looks.
    ///
    /// The tokenizer is what makes it awkward: `2n+1` is a *dimension* whose
    /// unit is `n` followed by the number `+1`, `2n-1` is a dimension whose
    /// unit is `n-1` and no second token at all, and `-n+3` begins with an
    /// identifier rather than a number. Each of those is a case here because
    /// each of them is a different token stream for the same arithmetic.
    fn anPlusB(self: *Parser) Error!struct { a: i32, b: i32 } {
        _ = self.spaces();

        // `odd` and `even`, which are `2n+1` and `2n` said in words.
        if (self.tok.tag == .ident) {
            const word = self.tok.value.slice(self.text);
            if (std.ascii.eqlIgnoreCase(word, "odd")) {
                self.bump();
                _ = self.spaces();
                return .{ .a = 2, .b = 1 };
            }
            if (std.ascii.eqlIgnoreCase(word, "even")) {
                self.bump();
                _ = self.spaces();
                return .{ .a = 2, .b = 0 };
            }
        }

        var a: i32 = 0;
        var b: i32 = 0;
        var seen_n = false;

        // `+n`, `+n+1`, `+n-1`. §9.2 lets a `+` stand in front, and the
        // tokenizer does not weld this one on: `+2n` is a dimension,
        // because a digit follows the sign, but `+n` is a delimiter and an
        // identifier. It has to be *immediately* in front -- `+ n` is not
        // an An+B, and neither is `+-n` -- so the offsets are what says so
        // rather than the absence of a whitespace token.
        if (self.tok.tag == .delim and self.text[self.tok.loc.start] == '+') {
            const ends = self.tok.loc.end;
            self.bump();
            if (self.tok.tag != .ident or self.tok.loc.start != ends) return error.BadSelector;
            const word = self.tok.value.slice(self.text);
            if (word.len == 0 or word[0] == '-') return error.BadSelector;
        }

        switch (self.tok.tag) {
            // `2n`, `2n-1`, `-3n`: a number welded to a unit that starts
            // with `n`.
            .dimension => {
                if (!self.tok.is_integer) return error.BadSelector;
                a = try intOf(self.tok.value.slice(self.text));
                switch (try unitTail(self.tok.unit.slice(self.text))) {
                    .none => {
                        seen_n = true;
                        self.bump();
                    },
                    .dash => {
                        self.bump();
                        return .{ .a = a, .b = -(try self.signlessInteger()) };
                    },
                    // The unit carried the whole of `b`, as in `2n-1`.
                    .value => |v| {
                        self.bump();
                        _ = self.spaces();
                        return .{ .a = a, .b = v };
                    },
                }
            },
            // `n`, `-n`, `n-1`, `-n+2`: no leading number, so `a` is 1 or -1.
            .ident => {
                const word = self.tok.value.slice(self.text);
                const rest = if (word.len > 0 and word[0] == '-') blk: {
                    a = -1;
                    break :blk word[1..];
                } else blk: {
                    a = 1;
                    break :blk word;
                };
                if (rest.len == 0 or (rest[0] != 'n' and rest[0] != 'N')) return error.BadSelector;
                switch (try unitTail(rest)) {
                    .none => {
                        seen_n = true;
                        self.bump();
                    },
                    .dash => {
                        self.bump();
                        return .{ .a = a, .b = -(try self.signlessInteger()) };
                    },
                    .value => |v| {
                        self.bump();
                        _ = self.spaces();
                        return .{ .a = a, .b = v };
                    },
                }
            },
            // A bare number: `:nth-child(3)`, which is one position.
            .number => {
                if (!self.tok.is_integer) return error.BadSelector;
                b = try intOf(self.tok.value.slice(self.text));
                self.bump();
                _ = self.spaces();
                return .{ .a = 0, .b = b };
            },
            else => return error.BadSelector,
        }

        if (!seen_n) return error.BadSelector;

        // What is left is an optional signed `b`: either one token that
        // carries its own sign (`+1`, `-1`) or a `+`/`-` delimiter and then
        // an unsigned number.
        _ = self.spaces();
        if (self.tok.tag == .number) {
            const written = self.tok.value.slice(self.text);
            // `2n 1` is not `An+B`; the sign is what joins them.
            if (written.len == 0 or (written[0] != '+' and written[0] != '-')) {
                return error.BadSelector;
            }
            if (!self.tok.is_integer) return error.BadSelector;
            b = try intOf(written);
            self.bump();
            _ = self.spaces();
        } else if (self.isDelim('+') or self.isDelim('-')) {
            const negative = self.isDelim('-');
            self.bump();
            _ = self.spaces();
            if (self.tok.tag != .number or !self.tok.is_integer) return error.BadSelector;
            const written = self.tok.value.slice(self.text);
            if (written.len > 0 and (written[0] == '+' or written[0] == '-')) {
                // `2n + -1` is not a spelling of anything.
                return error.BadSelector;
            }
            b = try intOf(written);
            if (negative) b = -b;
            self.bump();
            _ = self.spaces();
        }
        return .{ .a = a, .b = b };
    }

    /// §9.2's `<signless-integer>`: digits, with no sign of their own,
    /// because the sign was welded to the `n` before them.
    fn signlessInteger(self: *Parser) Error!i32 {
        _ = self.spaces();
        if (self.tok.tag != .number or !self.tok.is_integer) return error.BadSelector;
        const written = self.tok.value.slice(self.text);
        if (written.len > 0 and (written[0] == '+' or written[0] == '-')) {
            return error.BadSelector;
        }
        const v = try intOf(written);
        self.bump();
        _ = self.spaces();
        return v;
    }

    /// The `i` or `s` after an attribute's value, if there is one.
    ///
    /// `i` asks for the value to be compared without regard to ASCII case and
    /// `s` asks for the opposite, which is the default -- so `s` is read and
    /// changes nothing, and is accepted only so that a sheet written with it
    /// is not refused for saying what was going to happen anyway.
    fn attributeFlag(self: *Parser) Error!tokenizer.Fold {
        if (!self.spaces()) return .exact;
        if (self.tok.tag != .ident) return .exact;
        const flag = self.tok.value.slice(self.text);
        if (flag.len != 1) return error.BadSelector;
        const fold: tokenizer.Fold = switch (flag[0]) {
            'i', 'I' => .ascii,
            's', 'S' => .exact,
            else => return error.BadSelector,
        };
        if (!self.level.allows(.modern)) return error.UnsupportedSelector;
        self.bump();
        _ = self.spaces();
        return fold;
    }

    /// `[name]`, `[name=value]`, and the six operators, with `self.tok` on
    /// the `[`.
    fn attribute(self: *Parser) Error!Condition {
        self.bump();
        _ = self.spaces();
        // An unprefixed attribute is the no-namespace one, whatever
        // `@namespace` left in force -- a default namespace never applies to
        // an attribute. That is CSS's rule and the opposite of the one for
        // type names, which is why this does not start from the default the
        // way `compound` does.
        const namespace = (try self.prefix()) orelse dom.Namespace.none;
        if (self.tok.tag != .ident) return error.BadSelector;
        const name = self.tok.value.slice(self.text);
        self.bump();
        _ = self.spaces();

        if (self.tok.tag == .close_square) {
            self.bump();
            return .{ .attribute = .{ .name = name, .namespace = namespace, .op = .present } };
        }

        const op: AttrOp = if (self.isDelim('='))
            .exact
        else if (self.isDelim('~'))
            .word
        else if (self.isDelim('|'))
            .prefix_dash
        else if (self.isDelim('^'))
            .prefix
        else if (self.isDelim('$'))
            .suffix
        else if (self.isDelim('*'))
            .substring
        else
            return error.BadSelector;
        // The three substring operators are Selectors 3, and a sheet read as
        // CSS 2 may not use them. Refused rather than read as something else,
        // because `[a^=b]` quietly treated as `[a=b]` is a rule that picks
        // the wrong elements and says nothing about it.
        if (!self.level.allows(.modern)) switch (op) {
            .prefix, .suffix, .substring => return error.UnsupportedSelector,
            else => {},
        };
        self.bump();
        if (op != .exact) {
            // Every operator but `=` is two tokens, because `~`, `|`, `^`,
            // `$` and `*` are delimiters in their own right -- `~` is a
            // combinator and `*` is the universal selector.
            if (!self.isDelim('=')) return error.BadSelector;
            self.bump();
        }
        _ = self.spaces();

        const value = switch (self.tok.tag) {
            .ident, .string => self.tok.value.slice(self.text),
            else => return error.BadSelector,
        };
        self.bump();
        const fold = try self.attributeFlag();
        if (self.tok.tag != .close_square) return error.BadSelector;
        self.bump();
        return .{ .attribute = .{
            .name = name,
            .namespace = namespace,
            .op = op,
            .value = value,
            .fold = fold,
        } };
    }
};

// -- tests -------------------------------------------------------------------

/// Parse one selector list against a fresh budget, for a test to look at.
fn parse(arena: Allocator, text: []const u8) Error![]const Selector {
    var used: u32 = 0;
    return parseList(arena, text, .{ .budget = .{ .used = &used, .limit = 1024 } });
}

/// The same, read as a page rather than as a drawing.
fn parse4(arena: Allocator, text: []const u8) Error![]const Selector {
    var used: u32 = 0;
    return parseList(arena, text, .{
        .budget = .{ .used = &used, .limit = 1024 },
        .level = .selectors4,
    });
}

fn one(arena: Allocator, text: []const u8) !Selector {
    const list = try parse(arena, text);
    try testing.expectEqual(@as(usize, 1), list.len);
    return list[0];
}

test "a selector is stored subject first" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();

    // `g > text rect` is a rect, inside a text, whose parent is a g -- and
    // the rect is what the rule applies to, so it comes first.
    const sel = try one(a.allocator(), "g > text rect");
    try testing.expectEqual(@as(usize, 3), sel.compounds.len);
    try testing.expectEqualStrings("rect", sel.compounds[0].name.?);
    try testing.expectEqualStrings("text", sel.compounds[1].name.?);
    try testing.expectEqualStrings("g", sel.compounds[2].name.?);
    // Each carries the combinator written to its *left*, which is the one
    // that says how to get from it to the next.
    try testing.expectEqual(Combinator.descendant, sel.compounds[0].combinator);
    try testing.expectEqual(Combinator.child, sel.compounds[1].combinator);
}

test "specificity is built as the selector is read" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const gpa = a.allocator();

    const cases = [_]struct { text: []const u8, want: Specificity }{
        .{ .text = "*", .want = .{} },
        .{ .text = "rect", .want = .{ .c = 1 } },
        .{ .text = ".warm", .want = .{ .b = 1 } },
        .{ .text = "#logo", .want = .{ .a = 1 } },
        .{ .text = "[data-k]", .want = .{ .b = 1 } },
        .{ .text = "rect.warm#logo[data-k]", .want = .{ .a = 1, .b = 2, .c = 1 } },
        .{ .text = "g rect", .want = .{ .c = 2 } },
        .{ .text = "g > .a + .b ~ #c", .want = .{ .a = 1, .b = 2, .c = 1 } },
    };
    for (cases) |c| {
        const sel = try one(gpa, c.text);
        try testing.expectEqual(c.want, sel.specificity);
    }

    // And it orders the way CSS says: one id beats any number of classes.
    const id = try one(gpa, "#a");
    const classes = try one(gpa, ".a.b.c.d");
    try testing.expect(id.specificity.rank() > classes.specificity.rank());
}

test "a hash that is not an identifier is not an id selector" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();

    // `#0ff` is a perfectly good colour and not an identifier, so no element
    // can carry it as an id and no selector can ask for it. The byte scanner
    // this replaced took any run of name characters and read it as an id
    // nothing could ever have.
    try testing.expectError(error.BadSelector, parse(a.allocator(), "#0ff"));
    try testing.expectError(error.BadSelector, parse(a.allocator(), "#123"));
    // These are identifiers, and are fine.
    for ([_][]const u8{ "#logo", "#-a", "#_x", "#a1" }) |text| {
        const sel = try one(a.allocator(), text);
        try testing.expectEqual(@as(u32, 1), sel.specificity.a);
    }
}

test "a comment is not a space, so it does not separate two compounds" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();

    // The tokenizer consumes a comment where it stands, which leaves `a/**/b`
    // as two type names with nothing between them -- and that is not a
    // compound selector, because a compound has at most one.
    try testing.expectError(error.BadSelector, parse(a.allocator(), "a/**/b"));
    // With a real space on either side it is an ordinary descendant.
    const sel = try one(a.allocator(), "a /* c */ b");
    try testing.expectEqual(@as(usize, 2), sel.compounds.len);
}

test "an attribute selector reads CSS 2's four forms and refuses CSS 3's" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const gpa = a.allocator();

    const cases = [_]struct { text: []const u8, op: AttrOp, value: []const u8 }{
        .{ .text = "[a]", .op = .present, .value = "" },
        .{ .text = "[a=b]", .op = .exact, .value = "b" },
        .{ .text = "[a~=b]", .op = .word, .value = "b" },
        .{ .text = "[a|=b]", .op = .prefix_dash, .value = "b" },
        // Quoted, and with space anywhere a space may go.
        .{ .text = "[ a = \"x y\" ]", .op = .exact, .value = "x y" },
        .{ .text = "[a~='b']", .op = .word, .value = "b" },
    };
    for (cases) |c| {
        const sel = try one(gpa, c.text);
        const cond = sel.compounds[0].conditions[0].attribute;
        try testing.expectEqualStrings("a", cond.name);
        try testing.expectEqual(c.op, cond.op);
        try testing.expectEqualStrings(c.value, cond.value);
    }

    // `^=`, `$=` and `*=` are CSS 3, and this is CSS 2. Understood and
    // refused rather than read as something else.
    for ([_][]const u8{ "[a^=b]", "[a$=b]", "[a*=b]" }) |text| {
        try testing.expectError(error.UnsupportedSelector, parse(gpa, text));
    }
    // A `~` or `|` that is not followed by `=` is not an operator.
    try testing.expectError(error.BadSelector, parse(gpa, "[a~b]"));
    try testing.expectError(error.BadSelector, parse(gpa, "[a=]"));
    try testing.expectError(error.BadSelector, parse(gpa, "[a"));
    try testing.expectError(error.BadSelector, parse(gpa, "[]"));
}

test "what is understood and not implemented is refused" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    for ([_][]const u8{ "rect:first-child", "rect::before", "svg|rect", "*|a" }) |text| {
        try testing.expectError(error.UnsupportedSelector, parse(a.allocator(), text));
    }
}

test "a selector that is not one is refused" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const gpa = a.allocator();
    for ([_][]const u8{
        "", // nothing at all
        "   ",
        ">", // a combinator with nothing on either side
        "a >", // and one with nothing after it
        "> a",
        "a > > b", // two in a row
        ".", // a class with no name
        ".1", // and one whose name is a number
        "a,", // an empty selector in a list
        ",a",
    }) |text| {
        try testing.expectError(error.BadSelector, parse(gpa, text));
    }
}

test "a list is every selector of it, each with its own specificity" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const list = try parse(a.allocator(), "rect, .warm , #logo");
    try testing.expectEqual(@as(usize, 3), list.len);
    try testing.expectEqual(@as(u32, 1), list[0].specificity.c);
    try testing.expectEqual(@as(u32, 1), list[1].specificity.b);
    try testing.expectEqual(@as(u32, 1), list[2].specificity.a);
}

test "the bounds hold, and are what the packing is checked against" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const gpa = a.allocator();

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    for (0..max_compounds + 1) |_| try buf.appendSlice(testing.allocator, "g ");
    try buf.appendSlice(testing.allocator, "rect");
    try testing.expectError(error.SelectorTooComplex, parse(gpa, buf.items));

    // And the budget is taken per selector, not per rule.
    var used: u32 = 0;
    try testing.expectError(
        error.TooManyCssSelectors,
        parseList(gpa, "a,b,c", .{ .budget = .{ .used = &used, .limit = 2 } }),
    );
}

test "Selectors 3's substring operators, and the flag that folds a value" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const gpa = a.allocator();

    const cases = [_]struct { text: []const u8, op: AttrOp }{
        .{ .text = "[a^=b]", .op = .prefix },
        .{ .text = "[a$=b]", .op = .suffix },
        .{ .text = "[a*=b]", .op = .substring },
    };
    for (cases) |c| {
        // Read as CSS 2 they are understood and refused, because a sheet an
        // SVG renderer reads may not contain them and one quietly treated as
        // `[a=b]` would pick the wrong elements silently.
        try testing.expectError(error.UnsupportedSelector, parse(gpa, c.text));
    }
    for (cases) |c| {
        const list = try parse4(gpa, c.text);
        const cond = list[0].compounds[0].conditions[0].attribute;
        try testing.expectEqual(c.op, cond.op);
        try testing.expectEqualStrings("b", cond.value);
        try testing.expectEqual(tokenizer.Fold.exact, cond.fold);
        // They count as a class does, which is what §5.2 says of any
        // attribute condition however it is spelled.
        try testing.expectEqual(@as(u32, 1), list[0].specificity.b);
    }

    // `i` folds the value; `s` says the default out loud and changes nothing.
    const folded = try parse4(gpa, "[a=b i]");
    try testing.expectEqual(tokenizer.Fold.ascii, folded[0].compounds[0].conditions[0].attribute.fold);
    const exact = try parse4(gpa, "[a=b s]");
    try testing.expectEqual(tokenizer.Fold.exact, exact[0].compounds[0].conditions[0].attribute.fold);
    try testing.expectEqual(tokenizer.Fold.ascii, (try parse4(gpa, "[a~='b' I]"))[0].compounds[0].conditions[0].attribute.fold);

    // Anything else in that position is not a flag.
    try testing.expectError(error.BadSelector, parse4(gpa, "[a=b x]"));
    try testing.expectError(error.BadSelector, parse4(gpa, "[a=b ii]"));
    // And the flag is Selectors 4, so a drawing may not ask for it.
    try testing.expectError(error.UnsupportedSelector, parse(gpa, "[a=b i]"));
}

test "An+B is read in every shape the tokenizer hands it over in" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const gpa = a.allocator();

    const cases = [_]struct { text: []const u8, a: i32, b: i32 }{
        // A bare position.
        .{ .text = "1", .a = 0, .b = 1 },
        .{ .text = "0", .a = 0, .b = 0 },
        .{ .text = "-3", .a = 0, .b = -3 },
        // The words, which are `2n+1` and `2n` said out loud.
        .{ .text = "odd", .a = 2, .b = 1 },
        .{ .text = "EVEN", .a = 2, .b = 0 },
        // A dimension: `2n` is the number 2 with the unit `n`.
        .{ .text = "2n", .a = 2, .b = 0 },
        .{ .text = "-2n", .a = -2, .b = 0 },
        // ...and `2n-1` is the number 2 with the unit `n-1`, all one token,
        // because `-` and a digit go on continuing an identifier.
        .{ .text = "2n-1", .a = 2, .b = -1 },
        .{ .text = "2n+1", .a = 2, .b = 1 },
        .{ .text = "2n + 1", .a = 2, .b = 1 },
        .{ .text = "2n - 1", .a = 2, .b = -1 },
        // No leading number at all, so it begins as an identifier.
        .{ .text = "n", .a = 1, .b = 0 },
        .{ .text = "-n", .a = -1, .b = 0 },
        .{ .text = "n+3", .a = 1, .b = 3 },
        .{ .text = "-n+3", .a = -1, .b = 3 },
        .{ .text = "-n-3", .a = -1, .b = -3 },
        .{ .text = " n + 3 ", .a = 1, .b = 3 },
    };
    for (cases) |c| {
        var buf: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, ":nth-child({s})", .{c.text});
        const list = try parse4(gpa, text);
        const n = list[0].compounds[0].conditions[0].nth;
        try testing.expectEqual(c.a, n.a);
        try testing.expectEqual(c.b, n.b);
    }

    // And the shapes that are not `An+B`.
    for ([_][]const u8{
        ":nth-child()",
        ":nth-child(x)",
        ":nth-child(2n 1)", // the sign is what joins them
        ":nth-child(2n + -1)",
        ":nth-child(1.5)",
        ":nth-child(2n+)",
        ":nth-child(+)",
        ":nth-child(2n+1", // never closed
    }) |text| {
        try testing.expectError(error.BadSelector, parse4(gpa, text));
    }
}

test "which positions An+B picks" {
    // Solved rather than counted, because a selector may be asked about the
    // ten-thousandth row of a table.
    const odd: Nth = .{ .a = 2, .b = 1 };
    for ([_]u32{ 1, 3, 5, 99 }) |i| try testing.expect(odd.picks(i));
    for ([_]u32{ 0, 2, 4, 100 }) |i| try testing.expect(!odd.picks(i));

    const even: Nth = .{ .a = 2, .b = 0 };
    try testing.expect(even.picks(2));
    try testing.expect(!even.picks(1));
    // `n` counts from zero, so position 0 is on the list `2n` names and no
    // element ever has it -- positions are 1-based.
    try testing.expect(even.picks(0));

    // `-n+3` is "the first three", which is the case a naive loop gets wrong
    // by walking upwards for ever.
    const first_three: Nth = .{ .a = -1, .b = 3 };
    for ([_]u32{ 1, 2, 3 }) |i| try testing.expect(first_three.picks(i));
    for ([_]u32{ 4, 5, 1000 }) |i| try testing.expect(!first_three.picks(i));

    // A fixed position picks exactly itself.
    const third: Nth = .{ .a = 0, .b = 3 };
    try testing.expect(third.picks(3));
    try testing.expect(!third.picks(2));
    // And one that cannot be reached picks nothing at all.
    const never: Nth = .{ .a = 0, .b = -1 };
    for ([_]u32{ 0, 1, 2, 3 }) |i| try testing.expect(!never.picks(i));
    // Nothing here traps, however large the position.
    _ = odd.picks(std.math.maxInt(u32));
}

test "the positional pseudo-classes are one question with different numbers" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const gpa = a.allocator();

    const cases = [_]struct {
        text: []const u8,
        b: i32,
        of: dom.Counting,
        from: dom.From,
    }{
        .{ .text = ":first-child", .b = 1, .of = .any_type, .from = .start },
        .{ .text = ":last-child", .b = 1, .of = .any_type, .from = .end },
        .{ .text = ":first-of-type", .b = 1, .of = .same_type, .from = .start },
        .{ .text = ":last-of-type", .b = 1, .of = .same_type, .from = .end },
    };
    for (cases) |c| {
        const list = try parse4(gpa, c.text);
        const n = list[0].compounds[0].conditions[0].nth;
        try testing.expectEqual(@as(i32, 0), n.a);
        try testing.expectEqual(c.b, n.b);
        try testing.expectEqual(c.of, n.of);
        try testing.expectEqual(c.from, n.from);
        // Every pseudo-class counts as a class does, §5.2.
        try testing.expectEqual(@as(u32, 1), list[0].specificity.b);
    }

    // "Only" is "first and last" and nothing else, and it is *one*
    // condition: §5.2 counts the pseudo-class rather than however it is
    // implemented, and holding it as two `nth`s made a tree that could not
    // tell `:only-child` from `:nth-child(1):nth-last-child(1)`. Those are
    // different selectors with different strengths, and writing the first
    // back out gave the second. The round-trip found it.
    for ([_]struct { text: []const u8, of: dom.Counting }{
        .{ .text = ":only-child", .of = .any_type },
        .{ .text = ":only-of-type", .of = .same_type },
    }) |c| {
        const list = try parse4(gpa, c.text);
        try testing.expectEqual(@as(usize, 1), list[0].compounds[0].conditions.len);
        try testing.expectEqual(c.of, list[0].compounds[0].conditions[0].only);
        try testing.expectEqual(@as(u32, 1), list[0].specificity.b);
    }

    // And the pair written out by hand is the other selector, which is two.
    {
        const list = try parse4(gpa, ":nth-child(1):nth-last-child(1)");
        try testing.expectEqual(@as(usize, 2), list[0].compounds[0].conditions.len);
        try testing.expectEqual(@as(u32, 2), list[0].specificity.b);
    }

    // The name folds, always: it is CSS's own vocabulary rather than
    // anything the document wrote, so it folds even in XML.
    const shouted = try parse4(gpa, ":FIRST-CHILD");
    try testing.expectEqual(@as(usize, 1), shouted[0].compounds[0].conditions.len);

    // `:root` and `:empty` ask nothing of position.
    try testing.expectEqual(Condition.root, (try parse4(gpa, ":root"))[0].compounds[0].conditions[0]);
    try testing.expectEqual(Condition.empty, (try parse4(gpa, ":empty"))[0].compounds[0].conditions[0]);

    // One nobody here implements is refused rather than ignored: a
    // customizable `<select>`'s picker, and words that are nothing.
    try testing.expectError(error.UnsupportedSelector, parse4(gpa, "::picker(select)"));
    try testing.expectError(error.UnsupportedSelector, parse4(gpa, "::nonsense"));
    try testing.expectError(error.UnsupportedSelector, parse4(gpa, ":nth-col(a)"));
    try testing.expectError(error.UnsupportedSelector, parse4(gpa, ":nonsense"));
    // And a drawing may not use any of them at all.
    try testing.expectError(error.UnsupportedSelector, parse(gpa, ":first-child"));
    try testing.expectError(error.UnsupportedSelector, parse(gpa, ":root"));
}

test "`:is`, `:where` and `:not` are one question with a polarity" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const gpa = a.allocator();

    const is = try parse4(gpa, ":is(a, b)");
    const cond = is[0].compounds[0].conditions[0].logical;
    try testing.expectEqual(@as(usize, 2), cond.of.len);
    try testing.expect(!cond.negated);
    try testing.expect((try parse4(gpa, ":not(a)"))[0].compounds[0].conditions[0].logical.negated);
    try testing.expect(!(try parse4(gpa, ":where(a)"))[0].compounds[0].conditions[0].logical.negated);

    // They hold *complex* selectors, not just simple ones, which is
    // Selectors 4 -- and the element is the subject of each, which is what
    // makes nesting cost nothing but the call.
    const complex_arg = try parse4(gpa, ":is(g > rect, text a)");
    const inner = complex_arg[0].compounds[0].conditions[0].logical.of;
    try testing.expectEqual(@as(usize, 2), inner.len);
    try testing.expectEqual(@as(usize, 2), inner[0].compounds.len);
    try testing.expectEqualStrings("rect", inner[0].compounds[0].name.?);

    // Nesting is bounded at parse time, so matching needs no counter.
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(testing.allocator);
    for (0..max_nesting + 1) |_| try deep.appendSlice(testing.allocator, ":is(");
    try deep.appendSlice(testing.allocator, "a");
    for (0..max_nesting + 1) |_| try deep.append(testing.allocator, ')');
    try testing.expectError(error.SelectorTooComplex, parse4(gpa, deep.items));

    // The shapes that are not one of these.
    for ([_][]const u8{ ":is()", ":is(a", ":is(a))", ":not(", ":is(,)" }) |text| {
        try testing.expectError(error.BadSelector, parse4(gpa, text));
    }
    // And a drawing may not ask for any of them.
    try testing.expectError(error.UnsupportedSelector, parse(gpa, ":is(a)"));
}

test "what `:is` and `:not` are worth is the most specific thing in them" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const gpa = a.allocator();

    const cases = [_]struct { text: []const u8, want: Specificity }{
        // Selectors §17: the specificity of `:is()` is that of the most
        // specific selector in it, whether or not that is the one that ends
        // up matching. It is a property of the selector as written, which is
        // what keeps a cascade from depending on which branch fired.
        .{ .text = ":is(a, #b)", .want = .{ .a = 1 } },
        .{ .text = ":is(#b, a)", .want = .{ .a = 1 } },
        .{ .text = ":is(.x, a)", .want = .{ .b = 1 } },
        .{ .text = ":not(#b)", .want = .{ .a = 1 } },
        .{ .text = ":not(a, .x)", .want = .{ .b = 1 } },
        // `:where()` is worth nothing at all, which is the whole reason it
        // exists beside `:is()`.
        .{ .text = ":where(#b)", .want = .{} },
        .{ .text = ":where(#a, #b, #c)", .want = .{} },
        // It adds to whatever it sits beside rather than replacing it.
        .{ .text = "rect:is(#b)", .want = .{ .a = 1, .c = 1 } },
        .{ .text = "rect.x:where(#b)", .want = .{ .b = 1, .c = 1 } },
        // And it nests, taking the maximum at each level.
        .{ .text = ":is(:is(a, #b), .x)", .want = .{ .a = 1 } },
        .{ .text = ":is(:where(#b), .x)", .want = .{ .b = 1 } },
    };
    for (cases) |c| {
        const list = try parse4(gpa, c.text);
        testing.expectEqual(c.want, list[0].specificity) catch |err| {
            std.debug.print("\n  {s}\n", .{c.text});
            return err;
        };
    }

    // The thing the old counting could not have done: `:is()` is not worth a
    // class of its own, so `:is(a)` is worth exactly what `a` is.
    const bare = try parse4(gpa, ":is(a)");
    const plain = try parse4(gpa, "a");
    try testing.expectEqual(plain[0].specificity, bare[0].specificity);
}

test "the state pseudo-classes are one bit each, and `:lang` takes a tag" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const gpa = a.allocator();

    const cases = [_]struct { text: []const u8, want: dom.State }{
        .{ .text = ":hover", .want = .{ .hover = true } },
        .{ .text = ":focus", .want = .{ .focus = true } },
        .{ .text = ":checked", .want = .{ .checked = true } },
        .{ .text = ":disabled", .want = .{ .disabled = true } },
        .{ .text = ":link", .want = .{ .link = true } },
        .{ .text = ":visited", .want = .{ .visited = true } },
        .{ .text = ":target", .want = .{ .target = true } },
        .{ .text = ":read-only", .want = .{ .read_only = true } },
        .{ .text = ":placeholder-shown", .want = .{ .placeholder_shown = true } },
        .{ .text = ":HOVER", .want = .{ .hover = true } },
    };
    for (cases) |c| {
        const list = try parse4(gpa, c.text);
        try testing.expectEqual(c.want, list[0].compounds[0].conditions[0].state);
        // A pseudo-class counts as a class does, §5.2.
        try testing.expectEqual(@as(u32, 1), list[0].specificity.b);
    }

    // One bit each, so two of them are two conditions and nothing has to be
    // combined at parse time.
    const both = try parse4(gpa, "a:hover:focus");
    try testing.expectEqual(@as(usize, 2), both[0].compounds[0].conditions.len);
    try testing.expectEqual(@as(u32, 2), both[0].specificity.b);

    // `:lang()` takes an identifier or a string.
    try testing.expectEqualStrings("en", (try parse4(gpa, ":lang(en)"))[0].compounds[0].conditions[0].lang);
    try testing.expectEqualStrings("en-GB", (try parse4(gpa, ":lang('en-GB')"))[0].compounds[0].conditions[0].lang);
    for ([_][]const u8{ ":lang()", ":lang(", ":lang(en", ":lang(1)" }) |text| {
        try testing.expectError(error.BadSelector, parse4(gpa, text));
    }

    // And a drawing has no state to be in.
    try testing.expectError(error.UnsupportedSelector, parse(gpa, ":hover"));
    try testing.expectError(error.UnsupportedSelector, parse(gpa, ":lang(en)"));
}

test "a state mask asks for every bit it names" {
    const hover: dom.State = .{ .hover = true };
    const both: dom.State = .{ .hover = true, .focus = true };
    try testing.expect(both.has(hover));
    try testing.expect(!hover.has(both));
    try testing.expect(hover.has(hover));
    // Asking for nothing is always true, and the reserved bits nobody set
    // take no part in it.
    try testing.expect(hover.has(.{}));
    try testing.expect((dom.State{}).has(.{}));
    try testing.expect(!(dom.State{}).has(hover));
}

test "the two `An+B` spellings the tokenizer takes apart" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const gpa = a.allocator();

    // `+n` is a delimiter and an identifier, because what follows the sign
    // is not a digit -- `+2n` is one dimension and this is not. §9.2 allows
    // it, and it has to be *immediately* in front.
    for ([_]struct { text: []const u8, a: i32, b: i32 }{
        .{ .text = "+n", .a = 1, .b = 0 },
        .{ .text = "+n+1", .a = 1, .b = 1 },
        .{ .text = "+n-1", .a = 1, .b = -1 },
        // `<ndash-dimension> <signless-integer>`: the minus is welded to
        // the unit and the digits are a token of their own, with the space
        // the grammar puts between them.
        .{ .text = "3n- 1", .a = 3, .b = -1 },
        .{ .text = "-n- 1", .a = -1, .b = -1 },
        .{ .text = "3n-1", .a = 3, .b = -1 },
    }) |c| {
        const text = try std.fmt.allocPrint(gpa, ":nth-child({s})", .{c.text});
        defer gpa.free(text);
        const list = try parse4(gpa, text);
        const n = list[0].compounds[0].conditions[0].nth;
        testing.expectEqual(c.a, n.a) catch |err| {
            std.debug.print("\n  `{s}`\n", .{c.text});
            return err;
        };
        try testing.expectEqual(c.b, n.b);
    }

    // And the near misses, each of which the corpus names.
    for ([_][]const u8{ "+ n", "+-n", "3n+", "3n- +1", "3n 1" }) |text| {
        const wrapped = try std.fmt.allocPrint(gpa, ":nth-child({s})", .{text});
        defer gpa.free(wrapped);
        try testing.expectError(error.BadSelector, parse4(gpa, wrapped));
    }
}

test "Selectors 4's newer pseudo-classes, and what each is worth" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const gpa = a.allocator();

    const cases = [_]struct { text: []const u8, want: Specificity }{
        // `:has()` is worth the most specific thing it holds, as `:is()` is.
        .{ .text = "a:has(> b)", .want = .{ .c = 2 } },
        .{ .text = "a:has(.x, #y)", .want = .{ .a = 1, .c = 1 } },
        .{ .text = ":has(+ .x ~ .y)", .want = .{ .b = 2 } },
        // `of S` adds the most specific of S to the pseudo-class's own.
        .{ .text = ":nth-child(2n of .x, #y)", .want = .{ .a = 1, .b = 1 } },
        .{ .text = ":nth-last-child(1 of p)", .want = .{ .b = 1, .c = 1 } },
        .{ .text = ":nth-child(odd)", .want = .{ .b = 1 } },
        .{ .text = ":dir(rtl)", .want = .{ .b = 1 } },
        .{ .text = ":scope", .want = .{ .b = 1 } },
        // A pseudo-element is worth a type selector, in either spelling.
        .{ .text = "p::before", .want = .{ .c = 2 } },
        .{ .text = "p:before", .want = .{ .c = 2 } },
        .{ .text = ".x::marker", .want = .{ .b = 1, .c = 1 } },
    };
    for (cases) |c| {
        const list = parse4(gpa, c.text) catch |err| {
            std.debug.print("\n  {s}: {t}\n", .{ c.text, err });
            return err;
        };
        testing.expectEqual(c.want, list[0].specificity) catch |err| {
            std.debug.print("\n  {s}\n", .{c.text});
            return err;
        };
    }

    // The pseudo-element is the selector's, not a condition's.
    try testing.expectEqual(PseudoElement.before, (try parse4(gpa, "p::before"))[0].pseudo_element.?);
    try testing.expectEqual(PseudoElement.first_line, (try parse4(gpa, "p:first-line"))[0].pseudo_element.?);
    try testing.expectEqual(PseudoElement.file_selector_button, (try parse4(gpa, "::FILE-SELECTOR-BUTTON"))[0].pseudo_element.?);
    try testing.expectEqual(@as(?PseudoElement, null), (try parse4(gpa, "p"))[0].pseudo_element);
    try testing.expectEqual(Condition.scope, (try parse4(gpa, ":scope"))[0].compounds[0].conditions[0]);
    // A direction CSS does not name is valid and matches nothing.
    try testing.expectEqual(@as(?dom.Direction, null), (try parse4(gpa, ":dir(sideways)"))[0].compounds[0].conditions[0].dir);
}

test "what the newer selectors do not allow" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const gpa = a.allocator();
    for ([_][]const u8{
        // A `:has()` in a `:has()`, however deep.
        ":has(:has(a))",
        ":has(:is(:has(a)))",
        ":has()",
        ":has(a,)",
        ":has(> > a)",
        // A pseudo-element ends the selector, and is nowhere a box is not.
        "a::before b",
        "a::before > b",
        ":is(::before)",
        ":not(p::after)",
        ":has(::before)",
        ":nth-child(1 of ::before)",
        // `of S` is for the two that count every sibling.
        ":nth-of-type(1 of a)",
        ":nth-child(1 of)",
        ":dir()",
        ":dir(ltr rtl)",
    }) |text| {
        testing.expect(std.meta.isError(parse4(gpa, text))) catch |err| {
            std.debug.print("\n  {s} should not have parsed\n", .{text});
            return err;
        };
    }
    // After a pseudo-element, only what can be asked of the part: a user
    // action's pseudo-classes and the logical ones of nothing else -- and
    // the pseudo-elements `canFollow` allows, which have their own test.
    for ([_][]const u8{
        "p::before:first-child",
        "p::before.x",
        "p::before[a]",
        "p::before:is(:hover, .x)",
        "p::before:not(p)",
        "p::before:lang(en)",
    }) |text| {
        testing.expectError(error.UnsupportedSelector, parse4(gpa, text)) catch |err| {
            std.debug.print("\n  {s} should be refused\n", .{text});
            return err;
        };
    }
    const hovered = (try parse4(gpa, "p.a::before:hover:not(:focus)"))[0];
    try testing.expectEqual(PseudoElement.before, hovered.pseudo_element.?);
    // The element's conditions are the element's, and the part's the part's.
    try testing.expectEqual(@as(usize, 1), hovered.compounds[0].conditions.len);
    try testing.expectEqual(@as(usize, 2), hovered.part_conditions.len);
    // Each counts as a pseudo-class does.
    try testing.expectEqual(Specificity{ .b = 3, .c = 2 }, hovered.specificity);
    try testing.expect(partHolds(hovered.part_conditions, .{ .hover = true }));
    try testing.expect(!partHolds(hovered.part_conditions, .{ .hover = true, .focus = true }));
    try testing.expect(!partHolds(hovered.part_conditions, .{}));
    // And a drawing still reads none of it.
    try testing.expectError(error.UnsupportedSelector, parse(gpa, "p::before"));
    try testing.expectError(error.UnsupportedSelector, parse(gpa, "p:before"));
    try testing.expectError(error.UnsupportedSelector, parse(gpa, "g:has(rect)"));
}

test "a still picture reads the structural selectors and not the dynamic ones" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const gpa = a.allocator();
    const static = struct {
        fn parse(arena: Allocator, text: []const u8) Error![]const Selector {
            var used: u32 = 0;
            return parseList(arena, text, .{
                .budget = .{ .used = &used, .limit = 1024 },
                .level = .static,
                .namespaces = .{ .bound = &.{.{ .prefix = "svg", .uri = "http://www.w3.org/2000/svg" }} },
            });
        }
    }.parse;
    for ([_][]const u8{
        ":root",                  ":empty",               ":first-child", ":last-of-type", ":only-child",
        ":nth-child(2n+1 of .a)", ":nth-last-of-type(2)", ":not(.a, .b)", ":is(g, rect)",  ":where(g > rect)",
        "svg|rect",               "*|rect",               "|rect",        "[a^=b]",        "[a$=b i]",
        "[a*=b]",                 ":lang(en)",
    }) |text| {
        _ = static(gpa, text) catch |err| {
            std.debug.print("\n  {s}: {t}\n", .{ text, err });
            return err;
        };
    }
    for ([_][]const u8{
        ":hover",       ":focus",       ":visited",                ":checked",
        ":target",      ":link",        ":any-link",               ":has(a)",
        ":dir(ltr)",    ":scope",       "p::before",               "p:before",
        ":not(:hover)", ":is(a:focus)", ":nth-child(1 of :hover)",
    }) |text| {
        testing.expectError(error.UnsupportedSelector, static(gpa, text)) catch |err| {
            std.debug.print("\n  {s} should be refused\n", .{text});
            return err;
        };
    }
}

test "a pseudo-element of a pseudo-element" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const gpa = a.allocator();

    const marker = (try parse4(gpa, "li::before:hover::marker:focus"))[0];
    try testing.expectEqual(@as(usize, 2), marker.pseudoLen());
    try testing.expectEqual(PseudoElement.before, marker.pseudoAt(0).element);
    try testing.expectEqual(PseudoElement.marker, marker.pseudoAt(1).element);
    // Each is asked its own question.
    try testing.expect(partHolds(marker.pseudoAt(0).conditions, .{ .hover = true }));
    try testing.expect(!partHolds(marker.pseudoAt(0).conditions, .{ .focus = true }));
    try testing.expect(partHolds(marker.pseudoAt(1).conditions, .{ .focus = true }));
    // Each is worth a pseudo-element, and each state a pseudo-class.
    try testing.expectEqual(Specificity{ .b = 2, .c = 3 }, marker.specificity);

    for ([_][]const u8{
        "::after::marker",
        "::first-letter::prefix",
        "p::first-letter::suffix",
        "slot::slotted(li)::marker",
        "::slotted(input)::placeholder",
        "x::part(a)::before",
        "x::part(a)::before::marker",
        "x::part(a)::first-letter::prefix",
        "x::part(a):hover::selection",
        "x::part(a)::highlight(h)",
        "input::file-selector-button::before",
        "input::file-selector-button::before::marker",
    }) |text| {
        _ = parse4(gpa, text) catch |err| {
            std.debug.print("\n  {s}: {t}\n", .{ text, err });
            return err;
        };
    }
    // Only where a specification says a pseudo-element has one of these;
    // and no chain longer than any of them makes.
    for ([_][]const u8{
        "::marker::marker",
        "::marker::before",
        "::before::before",
        "::before::after",
        "::selection::marker",
        "::prefix",
        "p::suffix",
        "::before::prefix",
        "::slotted(p)::first-line",
        "::slotted(p)::part(a)",
        "x::part(a)::part(b)",
        "x::part(a)::slotted(b)",
        "x::part(a)::before::marker::marker",
        "x::part(a)::file-selector-button::before::marker",
        // The four CSS 2 wrote with one colon are only ever first.
        "p::after:before",
        "p::before:first-letter",
    }) |text| {
        testing.expectError(error.UnsupportedSelector, parse4(gpa, text)) catch |err| {
            std.debug.print("\n  {s} should be refused\n", .{text});
            return err;
        };
    }
}

test "the highlight pseudo-elements" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const gpa = a.allocator();

    const named = (try parse4(gpa, "p.note::highlight( search-hit )"))[0];
    try testing.expectEqual(PseudoElement.highlight, named.pseudo_element.?);
    try testing.expectEqualStrings("search-hit", named.highlight);
    // A pseudo-element's worth, as every other one is.
    try testing.expectEqual(Specificity{ .b = 1, .c = 2 }, named.specificity);
    // Asked what the text is doing, like any other part.
    const hovered = (try parse4(gpa, "::highlight(x):hover"))[0];
    try testing.expectEqual(@as(usize, 1), hovered.part_conditions.len);

    for ([_][]const u8{ "::selection", "::target-text", "::spelling-error", "::grammar-error", "::search-text", "::highlight(x)" }) |text| {
        try testing.expect((try parse4(gpa, text))[0].pseudo_element.?.isHighlight());
    }
    try testing.expect(!PseudoElement.before.isHighlight());

    // One `<custom-ident>`, which is not a CSS-wide keyword, and never
    // nothing.
    for ([_][]const u8{ "::highlight()", "::highlight(a b)", "::highlight(a, b)", "::highlight(1)", "::highlight('a')", "::highlight(inherit)", "::highlight(default)" }) |text| {
        testing.expect(std.meta.isError(parse4(gpa, text))) catch |err| {
            std.debug.print("\n  {s} should not have parsed\n", .{text});
            return err;
        };
    }
    try testing.expectError(error.UnsupportedSelector, parse4(gpa, "p::highlight"));
}

test "the shadow tree's selectors, and what each is worth" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const gpa = a.allocator();
    const cases = [_]struct { text: []const u8, want: Specificity }{
        // A pseudo-class, and its argument's worth.
        .{ .text = ":host", .want = .{ .b = 1 } },
        .{ .text = ":host(.a)", .want = .{ .b = 2 } },
        .{ .text = ":host-context(body#x)", .want = .{ .a = 1, .b = 1, .c = 1 } },
        // A pseudo-element, and for `::slotted()` its argument's worth.
        .{ .text = "slot::slotted(img.a)", .want = .{ .b = 1, .c = 3 } },
        .{ .text = "x-foo::part(label)", .want = .{ .c = 2 } },
        .{ .text = "x-foo::part(label):hover", .want = .{ .b = 1, .c = 2 } },
    };
    for (cases) |c| {
        const list = parse4(gpa, c.text) catch |err| {
            std.debug.print("\n  {s}: {t}\n", .{ c.text, err });
            return err;
        };
        testing.expectEqual(c.want, list[0].specificity) catch |err| {
            std.debug.print("\n  {s}\n", .{c.text});
            return err;
        };
    }
    const part = (try parse4(gpa, "x-foo::part(a b)"))[0];
    try testing.expectEqual(PseudoElement.part, part.pseudo_element.?);
    try testing.expectEqual(@as(usize, 2), part.parts.len);
    const slotted = (try parse4(gpa, "::slotted(p)"))[0];
    try testing.expectEqualStrings("p", slotted.slotted[0].compounds[0].name.?);

    for ([_][]const u8{ ":host(a b)", ":host()", "::slotted(a > b)", "::slotted()", "::part()", "::part(1)", ":host-context(a, b)" }) |text| {
        testing.expect(std.meta.isError(parse4(gpa, text))) catch |err| {
            std.debug.print("\n  {s} should not have parsed\n", .{text});
            return err;
        };
    }
    // After `::slotted()`, a tree-abiding pseudo-element and nothing else.
    _ = try parse4(gpa, "::slotted(p)::before");
    try testing.expectError(error.UnsupportedSelector, parse4(gpa, "::slotted(p)::selection"));
    // `::slotted` and `::part` are never written without an argument.
    try testing.expectError(error.UnsupportedSelector, parse4(gpa, "p::slotted"));
    // And a still picture has no shadow trees.
    var used: u32 = 0;
    for ([_][]const u8{ ":host", ":host(.a)", "::slotted(p)", "a::part(b)" }) |text| {
        testing.expectError(error.UnsupportedSelector, parseList(gpa, text, .{
            .budget = .{ .used = &used, .limit = 64 },
            .level = .static,
        })) catch |err| {
            std.debug.print("\n  {s} should be refused as a picture\n", .{text});
            return err;
        };
    }
}
