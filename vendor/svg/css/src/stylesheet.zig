// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! A stylesheet and its selectors: the half of SVG 1.1 §6 that is text.
//!
//! `declaration.zig` reads one declaration block, which is the whole of the
//! `style` attribute, and `selector.zig` reads what chooses an element. This
//! is the sheet those two make: rules, at-rules, and the parser that finds
//! where each of them begins and ends.
//!
//! **Nothing here mentions a document.** Matching a selector and running the
//! cascade are in `match.zig`, over whatever `dom.zig` is implemented by, and
//! the split is along that line on purpose: a stylesheet is the same
//! stylesheet whatever it is matched against, so it stays a plain value that a
//! consumer can keep in a struct field without naming its DOM. The
//! enforceable form of that is simply that this file imports no document type,
//! and if it ever does, something has leaked.
//!
//! What selects is deliberately **CSS 2**, which is what SVG 1.1 §6.2
//! normatively references: there is no `@media` evaluated here and there are
//! no pseudo-classes. What happens when a sheet asks for one of those is the
//! `Profile`'s to say.
//!
//! Under `.svg` it is refused, because a rule that was meant to apply and
//! silently did not is a picture that looks finished and is not. Under
//! `.html` it is dropped and the reader carries on, which is what CSS 2.1
//! §4.2 says to do and what every browser does -- a page is a thousand rules
//! written by several people over a decade, and refusing all of it over one
//! `@supports` would make the reader useless on the documents it is for.
//! `ParseOptions.diagnostics` is how a recovering caller finds out what went.
//!
//! At-rules are *kept* either way rather than interpreted, because a sheet
//! that holds them is one a media query evaluator and a layer-aware cascade
//! can later be built on. `@import` is the exception that will never be
//! honoured: fetching a stylesheet is I/O, and this library performs none.
//! That is not an oversight but the point -- a renderer built on it can run in
//! a process that cannot open anything.
//!
//! ## Where a rule ends
//!
//! The scanner that finds a rule's `{` and its matching `}` reads tokens, so
//! a brace inside a string, a url, a comment or a nested block is not the end
//! of anything. It used to scan bytes and know about strings but not about
//! urls, which made `a { background: url(}) }` close the rule inside the URL.
//!
//! ## What the cascade sorts by
//!
//! The comparison lives here, because it is arithmetic on a `Match` rather
//! than a question about a tree: `Origin` and `Match.level` for the band,
//! `Specificity.rank` within it, and `wins` reading the two in that order.
//! `match.zig` is what feeds them.
//!
//! ## Where this differs from resvg
//!
//! The general sibling combinator, `~`, selects here and does not in resvg.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const declaration = @import("declaration.zig");
const dom = @import("dom.zig");
const rule_index = @import("index.zig");
const selector = @import("selector.zig");
const media = @import("media.zig");
const supports = @import("supports.zig");
const tokenizer = @import("tokenizer.zig");
const syntax = @import("syntax.zig");

pub const Error = error{
    /// `@media`, `@import`, or any other at-rule, under a profile that
    /// refuses them. See `AtRule` for why they are kept rather than dropped.
    UnsupportedAtRule,
    /// A rule whose `{` never closes.
    UnterminatedRule,
    /// More rules in one document than the limit allows.
    TooManyCssRules,
} || selector.Error;

/// Bounds, so that a hostile document cannot turn a stylesheet into an
/// allocation. All of them are far above anything a real document reaches.
pub const max_rules = 4096;

/// Selectors in one document.
///
/// Rules are not the resource, which is the thing a rule count alone gets
/// wrong. `a, b, c` is one rule and three selectors; `*, *, *, ...` written a
/// million times is *one* rule that passes any rule count and then costs a
/// million comparisons on every element. Selectors are what a document is
/// matched against, so selectors are what is bounded.
///
/// Sixteen per rule, which is generous on purpose. A bound that a document
/// somebody actually wrote can reach is a picture that does not get drawn,
/// and `h1, h2, h3, h4, h5, h6 { ... }` is six selectors in one rule without
/// trying -- so this sits far enough above the rule count that only a sheet
/// written to be expensive finds it.
pub const max_selectors = max_rules * 16;

/// Prefixes one document may bind. Far more than any real sheet declares,
/// and a bound because the list is searched for every qualified name.
pub const max_namespaces = 32;

/// The bounds one parse is held to.
///
/// `parse` uses the defaults, which are the constants above and are what
/// nearly everything wants. `parseWith` takes bounds of your own, for a
/// consumer holding a document from somewhere else to something tighter --
/// or, for a stylesheet the size a page of HTML brings, something looser.
pub const Limits = struct {
    rules: u32 = max_rules,
    selectors: u32 = max_selectors,

    pub const default: Limits = .{};
};

/// What to do with something the reader does not understand.
pub const Recovery = enum {
    /// Refuse the whole sheet. A rule that was meant to apply and silently
    /// did not is a picture that looks finished and is not, and a drawing
    /// is a thing somebody looks at once and believes.
    refuse,
    /// Drop it and read on, which is what CSS 2.1 §4.2 says to do and what
    /// every browser does. Pass `diagnostics` to find out what went;
    /// dropping silently is the failure this library is otherwise built to
    /// avoid, so the way to see it is deliberately close to hand.
    drop,
};

/// How much of CSS a sheet may use: the level its selectors are read at,
/// which at-rules it may hold, and whether style rules may nest.
///
/// A separate question from `Recovery`, and a sheet may be held to any
/// grammar either way: what it may *say*, rather than what happens when it
/// says something else.
pub const Grammar = struct {
    selectors: selector.Level,
    namespace: bool = false,
    media: bool = false,
    supports: bool = false,
    layer: bool = false,
    scope: bool = false,
    container: bool = false,
    property: bool = false,
    keyframes: bool = false,
    nesting: bool = false,

    /// CSS 2's, which is what SVG 1.1 §6.2 normatively references: its
    /// selectors and no at-rules at all.
    pub const css2: Grammar = .{ .selectors = .css2 };

    /// What a still picture can honour: Selectors 4 less what asks what a
    /// document is doing (see `selector.Level.static`), `@namespace`, and
    /// `@media`, evaluated against `ParseOptions.media` -- the size the
    /// picture is drawn at. Nothing that needs a cascade layer, a
    /// container, a registration or time.
    pub const picture: Grammar = .{ .selectors = .static, .namespace = true, .media = true };

    /// Everything this library reads.
    pub const page: Grammar = .{
        .selectors = .selectors4,
        .namespace = true,
        .media = true,
        .supports = true,
        .layer = true,
        .scope = true,
        .container = true,
        .property = true,
        .keyframes = true,
        .nesting = true,
    };
};

/// Which document language's rules a sheet is read under: a `Recovery` and
/// a `Grammar` together, named for what each pairing is for.
pub const Profile = enum {
    /// SVG 1.1 as it is: CSS 2's grammar, and anything past it refused.
    /// SVG 1.1 §6 is small enough that a document needing more than it says
    /// so plainly.
    svg,
    /// A still picture read with modern CSS: `Grammar.picture`, and
    /// anything past it refused as `.svg` refuses -- the structural,
    /// logical and namespaced selectors, `@namespace` and `@media`, and not
    /// the state pseudo-classes a file being drawn can never match, nor the
    /// at-rules a picture has no use for.
    svg2,
    /// A page: everything this library reads, and what it cannot read
    /// dropped. A page is not one picture but a thousand rules written by
    /// several people over a decade, and refusing the whole of it over one
    /// rule nobody here implements would make the reader useless on the
    /// documents it exists for.
    html,

    pub fn recovery(self: Profile) Recovery {
        return switch (self) {
            .svg, .svg2 => .refuse,
            .html => .drop,
        };
    }

    pub fn grammar(self: Profile) Grammar {
        return switch (self) {
            .svg => .css2,
            .svg2 => .picture,
            .html => .page,
        };
    }
};

/// What a profile may decide about: a document being malformed, rather than
/// the machine it is being read on failing.
///
/// Deliberately not `Error`. An allocator running out is not a document being
/// wrong, and a recovering parse that swallowed one would come back short of
/// rules and call itself fine. That happened once, through `@namespace`, and
/// `--alloc-fail` found it -- so the set is narrowed here, which makes it a
/// compile error rather than a thing to remember at each call site.
pub const Refusable = error{
    UnsupportedAtRule,
    UnterminatedRule,
    BadSelector,
    UnsupportedSelector,
    SelectorTooComplex,
};

/// What a recovering parse threw away.
pub const Diagnostic = struct {
    kind: Kind,
    /// Byte offset into the source it was found in.
    at: usize,
    /// Which of `parse`'s sources that was, since a document has several.
    source: u32,

    pub const Kind = enum {
        unsupported_at_rule,
        bad_selector,
        unsupported_selector,
        selector_too_complex,
        unterminated_rule,

        /// The kind that goes with a refusal, so that the two cannot come to
        /// disagree about what happened.
        pub fn of(err: Refusable) Kind {
            return switch (err) {
                error.BadSelector => .bad_selector,
                error.UnsupportedSelector => .unsupported_selector,
                error.SelectorTooComplex => .selector_too_complex,
                error.UnsupportedAtRule => .unsupported_at_rule,
                else => .unterminated_rule,
            };
        }
    };
};

/// Where a recovering parse says what it dropped.
///
/// The buffer is the caller's, because this library allocates nothing it was
/// not handed -- and because how much a caller wants to know about a broken
/// document is the caller's business. What does not fit is counted rather
/// than lost, so "there were more" is always answerable.
pub const Diagnostics = struct {
    buf: []Diagnostic,
    len: usize = 0,
    overflow: usize = 0,

    pub fn items(self: Diagnostics) []const Diagnostic {
        return self.buf[0..self.len];
    }

    pub fn isEmpty(self: Diagnostics) bool {
        return self.len == 0 and self.overflow == 0;
    }

    fn note(self: *Diagnostics, d: Diagnostic) void {
        if (self.len == self.buf.len) {
            self.overflow += 1;
            return;
        }
        self.buf[self.len] = d;
        self.len += 1;
    }
};

/// How one parse is to be read.
pub const ParseOptions = struct {
    profile: Profile = .svg,
    /// In place of the profile's, for a pairing no profile names.
    recovery: ?Recovery = null,
    /// In place of the profile's, likewise.
    grammar: ?Grammar = null,
    limits: Limits = .default,
    /// What the thing being styled can actually do, for `@supports` to be
    /// asked about. The default supports nothing, which is what makes an
    /// `@supports` block drop and its fallback stand; see
    /// `supports.Implementation`.
    supports: supports.Implementation = .{},
    /// What the device is, for `@media` to be asked about.
    ///
    /// Evaluated here, while parsing, rather than while matching -- so a
    /// rule an `@media` excluded is not in the sheet at all and costs
    /// nothing later. The price is that a viewport change needs the sheet
    /// parsed again, which is microseconds and is what a consumer that
    /// re-renders wholesale does anyway. The alternative would put a media
    /// environment into every matching call, including `css.property`,
    /// whose signature is the thing this library most wants to keep.
    media: media.Environment = .{},
    /// Where to record what a `.html` parse dropped. Null throws it away,
    /// which is what a caller that only wants the rules it can use asks for.
    diagnostics: ?*Diagnostics = null,
};

/// An at-rule, kept exactly as the document wrote it.
///
/// Four are *understood* rather than kept, because their contents are the
/// sheet's: `@namespace`, without which a selector cannot resolve
/// `svg|rect`; `@layer`, whose rules take its place in the cascade; and
/// `@media` and `@supports`, whose rules are the sheet's when the condition
/// holds and are gone when it does not. Each of those still appears here, so
/// a consumer can see what the document said, but the rules they held are in
/// `rules`.
///
/// The rest -- `@import`, `@font-face`, `@keyframes` -- are kept and not
/// read. A sheet that holds them is a sheet those can be built on, where one
/// that refused them at the door is not.
pub const AtRule = struct {
    /// The name without its `@`: `media`, `import`, `layer`.
    name: []const u8,
    /// Everything between the name and the `{` or `;`, trimmed.
    prelude: []const u8,
    /// The body without its braces, or null for a statement at-rule such as
    /// `@import url(x.css);`.
    block: ?[]const u8 = null,
};

/// A custom property registered by `@property`: CSS Properties and Values
/// API Level 1 §3.
///
/// Kept whenever its syntax string is one, which is as much as the parser
/// can check. Whether `initial` fits the syntax is a question about values,
/// and nothing below the values layer imports it -- so the computed layer
/// asks, and passes over a registration whose initial value does not fit as
/// the specification passes over the whole rule. What that leaves in force
/// is the same: the last valid registration of the name.
pub const Registration = struct {
    /// The custom property's name, `--` and all.
    name: []const u8,
    syntax: syntax.Syntax,
    inherits: bool,
    /// Null only where the syntax is `*`, whose initial value is then the
    /// guaranteed-invalid one -- as though it had not been declared at all.
    initial: ?[]const u8,
};

/// An `@scope` rule's scope: CSS Cascade 6 §2.5.
///
/// An element is in it when it is an inclusive descendant of a *scoping
/// root* -- an element matching one of `start` -- and not an inclusive
/// descendant of a *scoping limit* below that root, an element matching
/// one of `end`. Both lists are already relative to what they have to be:
/// `end` to the root it limits, so `:scope` in it is that root, and `start`
/// to the scope this one is nested in, if any.
pub const Scope = struct {
    start: []const Selector,
    end: []const Selector = &.{},
    /// The `@scope` this one is nested in, whose own root a root of this one
    /// has to be in scope of.
    parent: ?u16 = null,
};

/// One keyframe of a `@keyframes` rule: where it falls, and what it says.
pub const Keyframe = struct {
    /// Where along the animation, 0 to 1: `from` is 0, `to` is 1, and a
    /// percentage is its fraction. A keyframe written with several is at
    /// each of them.
    offsets: []const f64,
    /// Its declarations, as written.
    block: []const u8,
};

/// A `@keyframes` rule, CSS Animations 1 §3: a name and the keyframes an
/// animation of that name runs through. Understood rather than kept as
/// text, so that `animation-name` has something to find; running one is
/// the consumer's, since it is a question about time.
pub const Keyframes = struct {
    name: []const u8,
    frames: []const Keyframe,
};

/// One query of an `@container`: a container's name, if it gave one, and
/// what is asked of the container, CSS Conditional 5 §5.4.
pub const ContainerQuery = struct {
    /// Which container: the nearest ancestor query container with this
    /// name, or the nearest one at all when null.
    name: ?[]const u8 = null,
    /// The `<container-query>`, as written, for `media.containerMatches`.
    /// Empty when the rule named a container and asked nothing of it.
    condition: []const u8,
};

/// An `@container` rule's conditions: the rules inside apply when one of
/// `queries` holds, and -- for one nested in another -- the outer one does
/// too.
///
/// Evaluated while matching rather than while parsing, unlike `@media`,
/// because what it asks about is an element's ancestor rather than the
/// device, and it is the consumer that knows which ancestor that is and how
/// big it is. See `match.Engine.Containers`.
pub const ContainerRule = struct {
    queries: []const ContainerQuery,
    parent: ?u16 = null,
};

/// How many `@container` rules one document may hold.
pub const max_containers = 256;

/// How many `@scope` rules one document may hold. Far more than a sheet
/// writes; a bound because each is a walk up the tree per element it could
/// apply to.
pub const max_scopes = 256;

/// What a selector is, and how one is read. Re-exported here because a
/// stylesheet is mostly selectors, and a consumer should not have to know
/// which file they live in.
pub const Combinator = selector.Combinator;
pub const AttrOp = selector.AttrOp;
pub const Condition = selector.Condition;
pub const Compound = selector.Compound;
pub const Specificity = selector.Specificity;
pub const Selector = selector.Selector;

pub const max_compounds = selector.max_compounds;
pub const max_conditions = selector.max_conditions;

/// One rule: the selectors that choose it, and the declarations it carries.
///
/// The block is kept as written and read with `style.property` at the point of
/// use, which is the same code the `style` attribute goes through -- so a
/// property means the same thing in both places by construction rather than by
/// two parsers agreeing.
pub const Rule = struct {
    selectors: []const Selector,
    block: []const u8,
    /// Which `@layer` it was written in, or `unlayered`.
    layer: u16 = unlayered,
    /// Which `@scope` it was written in, as an index into
    /// `Stylesheet.scopes`, or null for a rule in none.
    scope: ?u16 = null,
    /// Which `@container` it was written in, as an index into
    /// `Stylesheet.containers`, or null for a rule in none.
    container: ?u16 = null,
    /// Whether it was nested in another style rule.
    ///
    /// A nested rule's selectors are made absolute against its parent's,
    /// which means text the sheet built -- `.a { & > p {} }` becomes
    /// `:is(.a) > p` -- and so they slice into the sheet's arena rather than
    /// into the document. Everything else about the rule is as it would be,
    /// and its `block` is still a slice of what the document wrote.
    nested: bool = false,
};

/// The layer a rule written outside every `@layer` is in.
///
/// CSS Cascade §6.4.4 calls it the implicit outer layer and puts it *after*
/// every declared one -- so for a normal declaration it is the strongest
/// layer, and because `!important` turns the layer order around it is the
/// weakest for an important one. Being the largest index is what makes both
/// of those fall out of one comparison.
pub const unlayered: u16 = std.math.maxInt(u16);

/// Layers one document may declare. A bound because the names are searched
/// linearly, and far above what a real sheet declares.
pub const max_layers = 64;

/// Where a stylesheet's declarations sit in CSS 2.1 §6.4.3's ordering.
///
/// A standalone SVG has only the author's, which is why the cascade here has
/// been able to go without this so far. A document read by something that
/// brings its own default styles -- which is every HTML renderer, because
/// `display: block` on a `<div>` comes from nowhere else -- has more, and they
/// do not merely stack: `!important` *reverses* them, so an important
/// user-agent declaration beats an important author one while a normal
/// user-agent declaration loses to everything.
///
/// The order of the tags is the normal-declaration order, lowest first, which
/// is what `Match.level` reads.
pub const Origin = enum(u3) {
    user_agent,
    user,
    /// SVG 1.1 §6.4's presentation attributes, and HTML's presentational
    /// hints -- `bgcolor`, `<td width>`. Author declarations that lose to
    /// every selector, which is a band of the cascade rather than a special
    /// case at the end of it. Nothing can mark one `!important`, so the
    /// reversal above never has to think about them.
    presentation_hint,
    author,
};

/// What the cascade found: a value, and everything it is sorted by.
///
/// The keys are compared in the order CSS Cascade 5 §6.1 gives them, which is
/// `wins`. All of them are fields, source order included -- see `position`
/// for why that one had to stop being implied.
pub const Match = struct {
    value: []const u8,
    important: bool,
    specificity: u32,
    origin: Origin = .author,
    /// Whether it was written on the element rather than in a sheet.
    ///
    /// A `style` attribute beats every selector, and CSS says so by giving
    /// it a specificity no selector can reach. Saying it as a key of its own
    /// is the same ordering without a number nothing else can produce -- and
    /// it keeps the comparison honest when a selector's specificity is
    /// itself unbounded.
    ///
    /// It sorts *below* origin and importance, not above: an important rule
    /// beats an ordinary `style` attribute, and an important `style`
    /// attribute beats that.
    element_attached: bool = false,
    /// Which `@layer` the rule was in. See `unlayered`.
    ///
    /// Only meaningful between two matches from the same sheet, because a
    /// layer's index is that sheet's. Two sheets of the same origin passed
    /// to `propertyIn` would compare indices that mean different things --
    /// which is why a document's `<style>` elements are parsed into *one*
    /// sheet, where they share a layer namespace as CSS says they should.
    layer: u16 = unlayered,
    /// Where the rule sits in the cascade, counted across every sheet in
    /// the order they were given.
    ///
    /// CSS Cascade 5 §6.1's fifth key, written down rather than left to the
    /// order candidates happen to be offered in. It used to be the latter:
    /// offer the weakest first and compare with `>=`, and source order
    /// falls out. That is true and it is fragile -- it means every caller
    /// has to walk the rules in order, which is exactly what a rule index
    /// stops doing, since it hands back the candidates for an element
    /// bucket by bucket rather than first to last.
    ///
    /// Zero for a declaration that is not in a rule at all: a presentation
    /// attribute and a `style` attribute are each one per element, and are
    /// told apart from everything else by their origin and by
    /// `element_attached`.
    position: u32 = 0,
    /// How many generations up the rule's scoping root is from the element,
    /// for a rule inside an `@scope`, and the most there can be for one
    /// that is not: CSS Cascade 6's scope proximity, which a nearer root
    /// wins after specificity and before source order.
    proximity: u32 = std.math.maxInt(u32),
    /// How many shadow trees deep the tree the declaration's sheet styles
    /// is: 0 for the document's.
    ///
    /// CSS Cascade 5 §6.1's encapsulation context, compared after origin and
    /// importance and before everything else. A normal declaration from an
    /// outer tree beats one from an inner, so what a shadow tree says of its
    /// host with `:host` is only a default the page can override; an
    /// important one from the inner tree wins, so a component can insist.
    context: u16 = 0,
    /// Where the declaration sits in its block, counted from the start.
    ///
    /// The last key, and only ever needed between two *different*
    /// properties that are one property on this element: `margin-left: 1px;
    /// margin-inline-start: 2px` in one block, where every other key is the
    /// same and the later declaration wins. Two declarations of one property
    /// never needed it, because they are offered in the order they were
    /// written and the later replaces the earlier as it arrives.
    order: u32 = 0,

    /// The band this declaration sits in: origin and importance together, as
    /// one number that compares the way the cascade does.
    ///
    /// One number rather than two comparisons because the two are not
    /// independent -- importance does not break a tie between origins, it
    /// turns their order around -- and a pair of nested `if`s that says so is
    /// a pair of nested `if`s somebody eventually gets backwards.
    pub fn level(self: Match) u8 {
        const o: u8 = @backingInt(self.origin);
        const top: u8 = @backingInt(Origin.author);
        return if (self.important) (top + 1) + (top - o) else o;
    }

    comptime {
        // The reversal is written as a subtraction from `author`, so `author`
        // has to stay the highest tag. An origin added after it -- CSS has
        // two more, for animations and transitions -- would subtract past
        // zero, which is a panic in a safe build and a wrong cascade in a
        // fast one. Adding one means deciding where it sits first.
        for (@typeInfo(Origin).@"enum".field_values) |value| {
            std.debug.assert(value <= @backingInt(Origin.author));
        }
    }
};

/// Every `<style>` element of a document, parsed.
pub const Stylesheet = struct {
    rules: []const Rule = &.{},
    /// The at-rules of the document, in order, unread. See `AtRule`.
    at_rules: []const AtRule = &.{},
    /// Every `@property` in it, in order. See `Registration`.
    registrations: []const Registration = &.{},
    /// Every `@scope` in it. A rule's `scope` is an index into this.
    scopes: []const Scope = &.{},
    /// Every `@container` in it. A rule's `container` is an index into this.
    containers: []const ContainerRule = &.{},
    /// Every `@keyframes` in it, in order. See `keyframesNamed`.
    keyframes: []const Keyframes = &.{},
    arena: ?std.heap.ArenaAllocator = null,
    /// Which band of the cascade this sheet's declarations sit in.
    ///
    /// The author's, unless a consumer says otherwise, because that is what a
    /// `<style>` element in the document is.
    ///
    /// A consumer bringing its own default styles parses them into a sheet
    /// of their own, sets this to `.user_agent`, and hands both to
    /// `propertyIn`. That is the whole of what it takes for `!important` to
    /// come out the right way round between them.
    origin: Origin = .author,
    /// Which selectors could possibly match an element, built by `parse`
    /// from this sheet's own arena.
    ///
    /// Default-false, and that matters: a `Stylesheet` is an open struct
    /// that a consumer may assemble by hand, and an index that was never
    /// built has to mean *every rule* rather than *no rules*. Anything
    /// reading it reads `built` first.
    index: rule_index.RuleIndex = .{},

    pub fn deinit(self: *Stylesheet) void {
        if (self.arena) |*a| a.deinit();
        self.* = .{};
    }

    pub fn isEmpty(self: Stylesheet) bool {
        return self.rules.len == 0;
    }

    /// The keyframes an animation named `name` runs through: the last
    /// `@keyframes` of that name, CSS Animations 1 §3, compared as the
    /// identifier it is -- with regard to case.
    pub fn keyframesNamed(self: Stylesheet, name: []const u8) ?*const Keyframes {
        var i = self.keyframes.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.keyframes[i].name, name)) return &self.keyframes[i];
        }
        return null;
    }
};

/// Whether `a` beats `b` for the same property: CSS Cascade 5 §6.1, in order.
///
/// The band first -- origin and importance, which `Match.level` puts in one
/// number -- then whether it was written on the element, then specificity.
/// Equal on all three means `a` came later, because candidates are offered in
/// source order and the comparison is `>=`.
pub fn wins(a: Match, b: Match) bool {
    const la = a.level();
    const lb = b.level();
    if (la != lb) return la > lb;
    if (a.context != b.context) {
        // The outer tree for a normal declaration, the inner for an
        // important one: importance turns this round as it does origins.
        return if (a.important) a.context > b.context else a.context < b.context;
    }
    if (a.element_attached != b.element_attached) return a.element_attached;
    if (a.layer != b.layer) {
        // `!important` turns the layer order around, exactly as it turns the
        // origins around: a later layer wins normally and an earlier one
        // wins when both shouted. Unlayered is the largest index, so it is
        // the strongest normal layer and the weakest important one without
        // being a case of its own.
        return if (a.important) a.layer < b.layer else a.layer > b.layer;
    }
    if (a.specificity != b.specificity) return a.specificity > b.specificity;
    if (a.proximity != b.proximity) return a.proximity < b.proximity;
    if (a.position != b.position) return a.position > b.position;
    if (a.order != b.order) return a.order > b.order;
    // Same rule, same block: the only key left is which declaration came
    // last, and that is the one thing still carried by the order they are
    // offered in -- correctly, because a block is read start to finish by
    // one pass and there is nowhere for that order to come apart.
    return true;
}

// -- parsing -----------------------------------------------------------------

/// Parse the text of every `<style>` element of a document, in document order.
///
/// They are one stylesheet rather than several: §6.2 concatenates them, and
/// source order across the whole document is what breaks a specificity tie.
pub fn parse(gpa: Allocator, sources: []const []const u8) Error!Stylesheet {
    return parseWith(gpa, sources, .{});
}

/// `parse`, with the profile, the bounds and somewhere to put diagnostics.
pub fn parseWith(
    gpa: Allocator,
    sources: []const []const u8,
    options: ParseOptions,
) Error!Stylesheet {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var rules: std.ArrayList(Rule) = .empty;
    var at_rules: std.ArrayList(AtRule) = .empty;
    var registrations: std.ArrayList(Registration) = .empty;
    var scopes: std.ArrayList(Scope) = .empty;
    var containers: std.ArrayList(ContainerRule) = .empty;
    var keyframes: std.ArrayList(Keyframes) = .empty;
    // Counted across the whole document rather than per source, because the
    // sheet is one sheet -- and because a bound that resets per `<style>`
    // element is one a document can step around by writing more of them.
    var selectors: u32 = 0;
    // Likewise the layers: every `<style>` element of a document shares one
    // layer namespace, which is what CSS says and what makes a layer index
    // comparable between two rules of the same sheet.
    var layers: std.ArrayList(Layer) = .empty;
    var namespaces: std.ArrayList(selector.Namespaces.Binding) = .empty;
    var default_namespace: ?[]const u8 = null;
    var seen_rule = false;

    for (sources, 0..) |src, i| {
        var p: Parser = .{
            .src = src,
            .t = .init(src),
            .tok = undefined,
            .arena = a,
            .gpa = gpa,
            .options = options,
            .selectors = &selectors,
            .source = @intCast(i),
            .rules = &rules,
            .at_rules = &at_rules,
            .registrations = &registrations,
            .scopes = &scopes,
            .containers = &containers,
            .keyframes = &keyframes,
            .layers = &layers,
            .namespaces = &namespaces,
            .default_namespace = &default_namespace,
            .seen_rule = &seen_rule,
        };
        p.tok = p.t.next();
        while (try p.pump()) {}
    }

    // Every allocation is made *before* the struct is built, and that is not
    // style. `arena` is a value: putting it in a field copies its state as
    // it is at that moment, and a field after it that allocates grows the
    // local rather than the copy -- so the chunks it took are in an arena
    // nobody will ever call `deinit` on. It leaks, silently, and only under
    // a sheet big enough to make the arena take a second chunk.
    // A rule was given its layer's node while it was read, because a
    // nested layer declared later can still come before it: `@layer a {
    // p {} }` then `@layer a.b {}` puts `a.b` ahead of `a`'s own rules. Now
    // that every layer is known, each node becomes its place in the order.
    if (layers.items.len > 0) {
        var order: [max_layers]u16 = undefined;
        var next: u16 = 0;
        rankLayers(layers.items, root_layer, &order, &next);
        for (rules.items) |*r| {
            if (r.layer != unlayered) r.layer = order[r.layer];
        }
    }

    const owned_rules = try rules.toOwnedSlice(a);
    const owned_at_rules = try at_rules.toOwnedSlice(a);
    const owned_registrations = try registrations.toOwnedSlice(a);
    const owned_scopes = try scopes.toOwnedSlice(a);
    const owned_containers = try containers.toOwnedSlice(a);
    const owned_keyframes = try keyframes.toOwnedSlice(a);
    // Built here rather than on first use: a lazy index would make `lookup`
    // take a mutable sheet, or a mutex, or a `@constCast`, and would make
    // the first call after a parse unpredictably expensive.
    const built = try rule_index.build(a, owned_rules);

    return .{
        .rules = owned_rules,
        .at_rules = owned_at_rules,
        .registrations = owned_registrations,
        .scopes = owned_scopes,
        .containers = owned_containers,
        .keyframes = owned_keyframes,
        .index = built,
        .arena = arena,
    };
}

/// One `@layer`, as the parser knows it: a name and the layer it is in.
const Layer = struct {
    /// Empty for an anonymous layer, which no name can refer to again.
    name: []const u8,
    /// The layer it is nested in, or `root_layer`.
    parent: u16,
};

/// The parent of a layer declared at the top level.
const root_layer: u16 = unlayered;

/// CSS Cascade §6.4.3's order, written into `order` by node.
///
/// The layers under one parent come in the order they were first declared,
/// each followed by -- which is to say, weaker than -- nothing of its
/// parent's: a parent's own rules sit in an implicit sub-layer *after* all
/// of its children. So it is a post-order walk, and the implicit outer
/// layer, the unlayered rules, is simply the parent of everything and comes
/// last of all without being in the list.
fn rankLayers(layers: []const Layer, parent: u16, order: *[max_layers]u16, next: *u16) void {
    for (layers, 0..) |l, i| {
        if (l.parent != parent) continue;
        rankLayers(layers, @intCast(i), order, next);
        order[i] = next.*;
        next.* += 1;
    }
}

/// How deep style rules may nest in one another.
///
/// The selector parser's own bound, because each level wraps the one above
/// it in an `:is()` and that is what the selector parser counts.
pub const max_nesting = selector.max_nesting - 1;

/// How long a nested rule's selectors may grow once made absolute.
///
/// `&` stands for the whole of the parent's list each time it is written,
/// so `& & &` three levels down is the grandparent's text twenty-seven times.
/// That is the one way nesting can make a small document into a large
/// allocation, and it is bounded here rather than by the selector count,
/// which it would pass.
pub const max_nested_selector_text = 16 * 1024;

/// A style rule, as the ones nested in it see it.
const Parent = struct {
    list: []const Selector,
    /// The list as the selector parser read it -- already absolute, when
    /// this rule was itself nested -- which is what `&` stands for.
    text: []const u8,
    /// Whether it was itself nested, and so built rather than written.
    nested: bool,
    /// What a selector with no `&` in it is relative to, where that is not
    /// the parent itself: inside an `@scope`, `:where(:scope)`, since a
    /// scoped rule is relative to the scoping root and takes none of the
    /// prelude's specificity. A selector naming `:scope` itself is then
    /// taken as written, as CSS Cascade 6 §2.5.3 says.
    implicit: ?[]const u8 = null,
};

/// A nested rule's selectors, made absolute: CSS Nesting §3.1 and §4.
///
/// `&` is the parent, which the specification defines as `:is()` of the
/// parent's list -- including its specificity, which is that of the most
/// specific selector in the list whether or not that one matched. So that is
/// what it becomes, in text, and the selector parser reads the result like
/// any other. A selector with no `&` in it is relative to the parent as a
/// descendant, or by the combinator it starts with:
///
///     .a, .b { & > c {} }   ->   :is(.a, .b) > c
///     .a { .b & {} }        ->   .b :is(.a)
///     .a { > c {} }         ->   :is(.a) > c
///     .a { c {} }           ->   :is(.a) c
///
/// Text rather than a tree because the selector parser already reads
/// `:is()` exactly, with the specificity CSS gives it, and a second way of
/// saying "the parent" inside the matcher would be a second thing to get
/// right.
fn desugar(arena: Allocator, written: []const u8, p: Parent) (selector.Error || Allocator.Error)![]const u8 {
    const parent = p.text;
    var out: std.ArrayList(u8) = .empty;
    var t: tokenizer.Tokenizer = .init(written);
    var tok = t.next();
    while (true) {
        // One selector of the list, up to a comma at the top level.
        while (tok.tag == .whitespace) tok = t.next();
        const from = tok.loc.start;
        var to = from;
        var has_amp = false;
        var has_scope = false;
        var after_colon = false;
        var depth: usize = 0;
        var probe = t;
        var ptok = tok;
        while (ptok.tag != .eof and !(ptok.tag == .comma and depth == 0)) {
            if (ptok.tag == .delim and written[ptok.loc.start] == '&') has_amp = true;
            if (after_colon and ptok.tag == .ident and std.ascii.eqlIgnoreCase(ptok.value.slice(written), "scope")) has_scope = true;
            after_colon = ptok.tag == .colon;
            depth = nest(depth, ptok.tag);
            to = ptok.loc.end;
            ptok = probe.next();
        }
        if (to == from) return error.BadSelector;

        if (out.items.len > 0) try out.appendSlice(arena, ", ");
        if (!has_amp and p.implicit != null and has_scope) {
            try out.appendSlice(arena, written[from..to]);
        } else if (!has_amp) {
            if (p.implicit) |relative_to| {
                try out.print(arena, "{s} ", .{relative_to});
            } else {
                try out.print(arena, ":is({s}) ", .{parent});
            }
            try out.appendSlice(arena, written[from..to]);
        } else {
            var copied = from;
            while (tok.loc.start < to) : (tok = t.next()) {
                if (tok.tag == .delim and written[tok.loc.start] == '&') {
                    try out.appendSlice(arena, written[copied..tok.loc.start]);
                    try out.print(arena, ":is({s})", .{parent});
                    copied = tok.loc.end;
                }
                if (out.items.len > max_nested_selector_text) return error.SelectorTooComplex;
            }
            try out.appendSlice(arena, written[copied..to]);
        }
        if (out.items.len > max_nested_selector_text) return error.SelectorTooComplex;

        t = probe;
        tok = ptok;
        if (tok.tag == .eof) break;
        tok = t.next(); // past the comma
    }
    return out.items;
}

const Parser = struct {
    src: []const u8,
    t: tokenizer.Tokenizer,
    tok: tokenizer.Token,
    arena: Allocator,
    /// The caller's allocator, for scratch that does not outlive a call --
    /// a `selector()` inside an `@supports` is parsed and thrown away, and
    /// putting it in the sheet's arena would keep it for ever.
    gpa: Allocator,
    options: ParseOptions,
    /// How many selectors the whole document has produced so far.
    ///
    /// Shared across the sources rather than held per parser, and checked as
    /// each selector is *taken* rather than after a rule is finished: a rule
    /// is one selector list, so a count made afterwards has already allocated
    /// however many the list asked for, which is the allocation the bound
    /// exists to refuse.
    selectors: *u32,
    /// Which of `parse`'s sources this is, so a diagnostic can say where.
    source: u32,

    /// Where what is read goes. Held rather than returned because an
    /// `@layer` holds rules of its own, and a parser that hands one thing
    /// back at a time cannot nest.
    rules: *std.ArrayList(Rule),
    at_rules: *std.ArrayList(AtRule),
    registrations: *std.ArrayList(Registration),
    scopes: *std.ArrayList(Scope),
    /// The `@scope` the rules being read now are in.
    scope: ?u16 = null,
    containers: *std.ArrayList(ContainerRule),
    keyframes: *std.ArrayList(Keyframes),
    /// The `@container` the rules being read now are in.
    container: ?u16 = null,

    /// Declared layers, in declaration order. Shared across the sources,
    /// because a document's `<style>` elements share one layer namespace.
    ///
    /// The index is *not* the order once layers nest -- `a.b` declared
    /// after `a` still comes before `a`'s own rules -- so a rule holds its
    /// layer's index here while the sheet is read, and `parseWith` turns
    /// that into its place in the order once every layer is known.
    layers: *std.ArrayList(Layer),
    /// Which layer the rules being read now belong to.
    layer: u16 = unlayered,

    /// The style rule the ones being read now are nested in, if any.
    parent: ?Parent = null,
    /// How deep that nesting is.
    nesting: u8 = 0,

    /// What `@namespace` has bound so far, and whether it is too late to
    /// bind any more.
    namespaces: *std.ArrayList(selector.Namespaces.Binding),
    default_namespace: *?[]const u8,
    seen_rule: *bool,

    fn bump(self: *Parser) void {
        self.tok = self.t.next();
    }

    fn recovery(self: *const Parser) Recovery {
        return self.options.recovery orelse self.options.profile.recovery();
    }

    fn grammar(self: *const Parser) Grammar {
        return self.options.grammar orelse self.options.profile.grammar();
    }

    /// Refuse, or record and recover, depending on the profile.
    ///
    /// The one place the two modes differ, which is deliberate: every refusal
    /// in the parser goes through here, so "strict refuses and recovering
    /// drops" is a property of one function rather than a discipline
    /// maintained at a dozen call sites.
    fn refuse(self: *Parser, err: Refusable, kind: Diagnostic.Kind, at: usize) Error!void {
        if (self.options.diagnostics) |d| {
            d.note(.{ .kind = kind, .at = at, .source = self.source });
        }
        if (self.recovery() == .refuse) return err;
    }

    fn addRule(self: *Parser, r: Rule) Error!void {
        if (self.rules.items.len == self.options.limits.rules) return error.TooManyCssRules;
        var scoped = r;
        // Every rule read inside an `@scope` is a scoped rule, however
        // deeply nested in style rules it is.
        if (scoped.scope == null) scoped.scope = self.scope;
        if (scoped.container == null) scoped.container = self.container;
        try self.rules.append(self.arena, scoped);
    }

    /// Read one rule or at-rule into the sink. False at the end of the sheet.
    fn pump(self: *Parser) Error!bool {
        // `<!--` and `-->` may sit between rules, where they once hid a
        // stylesheet from a browser that had never heard of one. §5.4.1 skips
        // them at the top level and so does this.
        while (self.tok.tag == .whitespace or self.tok.tag == .cdo or self.tok.tag == .cdc) {
            self.bump();
        }
        if (self.tok.tag == .eof) return false;
        if (self.tok.tag == .at_keyword) {
            try self.atRule();
        } else {
            try self.qualifiedRule();
        }
        return true;
    }

    /// The same, inside a `{ ... }`, stopping at the `}` that closes it.
    ///
    /// Inside a style rule -- `.a { @media (x) { color: red } }` -- the
    /// block holds declarations and nested rules rather than rules alone,
    /// and the declarations are the parent's, applying only when the
    /// condition holds. CSS Nesting §3.3 says so, and `styleContents` is
    /// what reads a block like that.
    fn pumpNested(self: *Parser, at: usize) Error!void {
        if (self.parent) |parent| return self.styleContents(parent, at, null);
        while (true) {
            while (self.tok.tag == .whitespace or self.tok.tag == .cdo or self.tok.tag == .cdc) {
                self.bump();
            }
            if (self.tok.tag == .close_curly) {
                self.bump();
                return;
            }
            if (self.tok.tag == .eof) {
                return self.refuse(error.UnterminatedRule, .unterminated_rule, at);
            }
            if (self.tok.tag == .at_keyword) {
                try self.atRule();
            } else {
                try self.qualifiedRule();
            }
        }
    }

    /// §5.4.2: `@name prelude ;` or `@name prelude { block }`.
    ///
    /// Most at-rules are kept as written rather than interpreted. Two are
    /// not: `@namespace`, because a selector cannot resolve `svg|rect`
    /// without it, and `@layer`, because its rules are the sheet's rules and
    /// have to be read as such rather than left as a span of text.
    fn atRule(self: *Parser) Error!void {
        const at = self.tok.loc.start;
        const name = self.tok.value.slice(self.src);
        self.bump();

        var start: ?usize = null;
        var end: usize = 0;
        var depth: usize = 0;
        var opened = false;
        while (true) {
            switch (self.tok.tag) {
                .eof => break,
                .semicolon => if (depth == 0) {
                    self.bump();
                    break;
                },
                .open_curly => if (depth == 0) {
                    opened = true;
                    break;
                },
                else => {},
            }
            depth = nest(depth, self.tok.tag);
            if (self.tok.tag != .whitespace) {
                if (start == null) start = self.tok.loc.start;
                end = self.tok.loc.end;
            }
            self.bump();
        }
        const prelude = if (start) |from| self.src[from..end] else "";

        // `@layer`, `@media` and `@supports` hold rules, so their bodies
        // are parsed rather than kept.
        const holds_rules = std.ascii.eqlIgnoreCase(name, "layer") or
            std.ascii.eqlIgnoreCase(name, "media") or
            std.ascii.eqlIgnoreCase(name, "supports") or
            std.ascii.eqlIgnoreCase(name, "scope") or
            std.ascii.eqlIgnoreCase(name, "container");
        if (holds_rules) {
            const outcome = if (std.ascii.eqlIgnoreCase(name, "layer"))
                self.layerAt(prelude, opened, at)
            else if (std.ascii.eqlIgnoreCase(name, "media"))
                self.mediaAt(prelude, opened, at)
            else if (std.ascii.eqlIgnoreCase(name, "scope"))
                self.scopeAt(prelude, opened, at)
            else if (std.ascii.eqlIgnoreCase(name, "container"))
                self.containerAt(prelude, opened, at)
            else
                self.supportsAt(prelude, opened, at);
            if (outcome) |_| {
                try self.at_rules.append(self.arena, .{ .name = name, .prelude = prelude });
                return;
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.UnsupportedAtRule,
                error.UnterminatedRule,
                error.BadSelector,
                error.UnsupportedSelector,
                error.SelectorTooComplex,
                error.TooManyCssRules,
                error.TooManyCssSelectors,
                => |e| {
                    // A limit reached is the document being hostile rather
                    // than malformed, and must not be recovered from.
                    switch (e) {
                        error.TooManyCssRules, error.TooManyCssSelectors => return e,
                        else => {},
                    }
                    if (opened) self.skipBlock();
                    try self.refuse(@errorCast(e), .unsupported_at_rule, at);
                    return;
                },
            }
        }

        const body: ?[]const u8 = if (opened) self.block() orelse {
            return self.refuse(error.UnterminatedRule, .unterminated_rule, at);
        } else null;

        const rule: AtRule = .{ .name = name, .prelude = prelude, .block = body };

        // `@namespace` is the one at-rule this has to *understand* rather
        // than keep, because a selector cannot resolve `svg|rect` without it
        // -- the binding is made here and read when the next rule's
        // selectors are parsed. CSS requires every `@namespace` to precede
        // every style rule, which is what makes that a hand-down rather than
        // two passes over the sheet.
        if (std.ascii.eqlIgnoreCase(name, "namespace")) {
            if (self.bindNamespace(rule.prelude)) {
                try self.at_rules.append(self.arena, rule);
                return;
            } else |err| switch (err) {
                // An allocator failing is not a malformed at-rule, and a
                // recovering parse must not turn one into the other.
                error.OutOfMemory => return error.OutOfMemory,
                error.UnsupportedAtRule,
                error.UnterminatedRule,
                error.BadSelector,
                error.UnsupportedSelector,
                error.SelectorTooComplex,
                => |refusable| return self.refuse(refusable, .unsupported_at_rule, at),
            }
        }

        if (std.ascii.eqlIgnoreCase(name, "keyframes") or std.ascii.eqlIgnoreCase(name, "-webkit-keyframes")) {
            if (self.readKeyframes(rule)) {
                try self.at_rules.append(self.arena, rule);
                return;
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.UnsupportedAtRule => {
                    try self.refuse(error.UnsupportedAtRule, .unsupported_at_rule, at);
                    try self.at_rules.append(self.arena, rule);
                    return;
                },
            }
        }

        if (std.ascii.eqlIgnoreCase(name, "property")) {
            if (self.register(rule)) {
                try self.at_rules.append(self.arena, rule);
                return;
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.UnsupportedAtRule => {
                    try self.refuse(error.UnsupportedAtRule, .unsupported_at_rule, at);
                    try self.at_rules.append(self.arena, rule);
                    return;
                },
            }
        }

        // An SVG says it cannot be drawn rather than drawing it without the
        // rules an `@media` meant to add. `@import` could not be honoured here
        // in any case: fetching a stylesheet is I/O, and there is none.
        try self.refuse(error.UnsupportedAtRule, .unsupported_at_rule, at);
        try self.at_rules.append(self.arena, rule);
    }

    /// `@media <query> { ... }`: the rules inside, if the query holds.
    ///
    /// The query is evaluated **now**, against the environment the caller
    /// passed to `parse`, so a block that does not apply is skipped whole
    /// and its rules are never in the sheet. That is a decision about where
    /// the media environment lives rather than about media queries: keeping
    /// it to parse time is what lets `css.property` and `Engine.winners`
    /// keep signatures that mention no device.
    ///
    /// Nesting works by itself, and correctly: an `@media` inside an
    /// `@media` is reached through `pumpNested`, and the inner one is only
    /// asked at all when the outer one held, which is the conjunction CSS
    /// says it is.
    fn mediaAt(self: *Parser, prelude: []const u8, opened: bool, at: usize) Error!void {
        // Under `.svg` this stays a refusal. SVG 1.1 has no `@media` and a
        // drawing that says it cannot be drawn is this library's promise
        // there; a renderer with its own media handling for `<style media>`
        // should move to this deliberately rather than have it appear.
        if (!self.grammar().media) return error.UnsupportedAtRule;

        // `@media screen;` with no block conditions nothing, so there is
        // nothing for it to mean.
        if (!opened) return error.UnsupportedAtRule;

        if (!media.matches(prelude, self.options.media)) {
            self.skipBlock();
            return;
        }

        self.bump(); // past the `{`
        try self.pumpNested(at);
    }

    /// How a selector is read here: the level the profile asks for, the
    /// namespaces bound so far, and the sheet's selector budget.
    ///
    /// One function because two places need it -- a rule's own selectors,
    /// and the `selector()` of an `@supports` -- and a feature query that
    /// answered at a different level from the sheet it is in would say a
    /// selector is supported and then refuse it.
    fn selectorOptions(self: *Parser) selector.Options {
        return .{
            .budget = .{ .used = self.selectors, .limit = self.options.limits.selectors },
            // A drawing is read as CSS 2, which is what SVG 1.1 §6.2
            // normatively references; a page is read as much of Selectors 4
            // as is implemented.
            .level = self.grammar().selectors,
            .namespaces = .{
                .default = self.default_namespace.*,
                .bound = self.namespaces.items,
            },
        };
    }

    /// `@supports <condition> { ... }`: the rules inside, if it holds.
    ///
    /// Evaluated **now**, for the same reason `@media` is: keeping the
    /// question at parse time is what lets every matching call keep a
    /// signature that mentions neither a device nor an implementation.
    ///
    /// The condition is put to `ParseOptions.supports`, which supports
    /// nothing unless a consumer says otherwise -- so by default the block
    /// is dropped and whatever the sheet said outside it stands, which is
    /// what a feature query is for.
    fn supportsAt(self: *Parser, prelude: []const u8, opened: bool, at: usize) Error!void {
        if (!self.grammar().supports) return error.UnsupportedAtRule;
        // `@supports x;` with no block conditions nothing.
        if (!opened) return error.UnsupportedAtRule;

        const holds = try supports.matches(self.gpa, prelude, self.options.supports, .{
            .options = self.selectorOptions(),
        });
        if (!holds) {
            self.skipBlock();
            return;
        }

        self.bump(); // past the `{`
        try self.pumpNested(at);
    }

    /// `@layer a, b;` declares an order; `@layer a { ... }` puts rules in
    /// one; `@layer { ... }` makes an anonymous one.
    ///
    /// Layers nest, both ways CSS Cascade §6.4.2 writes it: a `@layer`
    /// inside another, and a dotted name, `@layer framework.theme`, which
    /// reaches into one declared elsewhere. A name is always relative to
    /// the layer it is written in, so a nested layer cannot reach out of
    /// its parent.
    fn layerAt(self: *Parser, prelude: []const u8, opened: bool, at: usize) Error!void {
        if (!self.grammar().layer) return error.UnsupportedAtRule;

        var t: tokenizer.Tokenizer = .init(prelude);
        var tok = t.next();
        while (tok.tag == .whitespace) tok = t.next();

        if (!opened) {
            // The statement form: one or more names, in order.
            if (tok.tag == .eof) return error.UnsupportedAtRule;
            while (true) {
                _ = try self.layerPath(prelude, &t, &tok);
                while (tok.tag == .whitespace) tok = t.next();
                if (tok.tag == .eof) return;
                if (tok.tag != .comma) return error.UnsupportedAtRule;
                tok = t.next();
                while (tok.tag == .whitespace) tok = t.next();
            }
        }

        // The block form: at most one name, then the rules it holds.
        const index: u16 = if (tok.tag == .eof)
            // An anonymous layer, which nothing can add to later -- so it
            // gets a slot under a name no identifier can spell.
            try self.newLayer("", self.layer)
        else blk: {
            const i = try self.layerPath(prelude, &t, &tok);
            while (tok.tag == .whitespace) tok = t.next();
            if (tok.tag != .eof) return error.UnsupportedAtRule;
            break :blk i;
        };

        self.bump(); // past the `{`
        const saved = self.layer;
        self.layer = index;
        defer self.layer = saved;
        try self.pumpNested(at);
    }

    /// One `<layer-name>`: identifiers joined by `.` with nothing between,
    /// each segment found or declared under the one before, starting from
    /// the layer being read now. Leaves `tok` on what follows it.
    fn layerPath(self: *Parser, prelude: []const u8, t: *tokenizer.Tokenizer, tok: *tokenizer.Token) Error!u16 {
        var at = self.layer;
        while (true) {
            if (tok.tag != .ident) return error.UnsupportedAtRule;
            at = try self.layerNamed(tok.value.slice(prelude), at);
            tok.* = t.next();
            if (!(tok.tag == .delim and prelude[tok.loc.start] == '.')) return at;
            tok.* = t.next();
        }
    }

    /// The layer called `name` under `parent`, declaring it if this is its
    /// first mention.
    fn layerNamed(self: *Parser, name: []const u8, parent: u16) Error!u16 {
        for (self.layers.items, 0..) |had, i| {
            if (had.parent == parent and had.name.len > 0 and std.mem.eql(u8, had.name, name)) return @intCast(i);
        }
        return self.newLayer(name, parent);
    }

    fn newLayer(self: *Parser, name: []const u8, parent: u16) Error!u16 {
        if (self.layers.items.len >= max_layers) return error.UnsupportedAtRule;
        try self.layers.append(self.arena, .{ .name = name, .parent = parent });
        return @intCast(self.layers.items.len - 1);
    }

    /// `@container [<name>] <container-query>, ... { ... }`: CSS
    /// Conditional 5 §5.4.
    ///
    /// Kept rather than evaluated: the rules inside are the sheet's, each
    /// marked with this rule, and whether they apply to an element is asked
    /// while matching it. See `ContainerRule`.
    fn containerAt(self: *Parser, prelude: []const u8, opened: bool, at: usize) Error!void {
        if (!self.grammar().container) return error.UnsupportedAtRule;
        if (!opened) return error.UnsupportedAtRule;
        if (self.containers.items.len >= max_containers) return error.UnsupportedAtRule;

        var queries: std.ArrayList(ContainerQuery) = .empty;
        var t: tokenizer.Tokenizer = .init(prelude);
        var from: usize = 0;
        var depth: usize = 0;
        while (true) {
            const tok = t.next();
            const ends = tok.tag == .eof or (tok.tag == .comma and depth == 0);
            switch (tok.tag) {
                .open_paren, .open_square, .open_curly, .function => depth += 1,
                .close_paren, .close_square, .close_curly => depth -|= 1,
                else => {},
            }
            if (!ends) continue;
            try queries.append(self.arena, try containerQuery(prelude[from..tok.loc.start]));
            if (tok.tag == .eof) break;
            from = tok.loc.end;
        }

        const index: u16 = @intCast(self.containers.items.len);
        try self.containers.append(self.arena, .{
            .queries = try queries.toOwnedSlice(self.arena),
            .parent = self.container,
        });

        self.bump(); // past the `{`
        const saved = self.container;
        self.container = index;
        defer self.container = saved;
        try self.pumpNested(at);
    }

    /// `@scope (<start>) to (<end>) { ... }`: CSS Cascade 6 §2.5.
    ///
    /// The rules inside are scoped rules: each is relative to its scoping
    /// root, as though `:where(:scope)` and a descendant combinator were in
    /// front of it, unless it says `&` or `:scope` itself -- `&` being the
    /// start selector, `:is()`-wrapped as nesting's is. So the text they are
    /// made absolute with is the one nesting uses, with `:where(:scope)` as
    /// what a selector is relative to. Declarations written directly in the
    /// block apply to the root itself.
    ///
    /// With no start selector, the root is whatever the style rule this is
    /// nested in selects; at the top level of a sheet it would be the parent
    /// of the `<style>` element, which a sheet does not know, and is
    /// refused.
    fn scopeAt(self: *Parser, prelude: []const u8, opened: bool, at: usize) Error!void {
        if (!self.grammar().scope) return error.UnsupportedAtRule;
        if (!opened) return error.UnsupportedAtRule;

        var t: tokenizer.Tokenizer = .init(prelude);
        var tok = skipSpace(&t);
        var start_text: ?[]const u8 = null;
        var end_text: ?[]const u8 = null;
        if (tok.tag == .open_paren) {
            start_text = group(prelude, &t) orelse return error.UnsupportedAtRule;
            tok = skipSpace(&t);
        }
        if (tok.tag == .ident and std.ascii.eqlIgnoreCase(tok.value.slice(prelude), "to")) {
            tok = skipSpace(&t);
            if (tok.tag != .open_paren) return error.UnsupportedAtRule;
            end_text = group(prelude, &t) orelse return error.UnsupportedAtRule;
            tok = skipSpace(&t);
        }
        if (tok.tag != .eof) return error.UnsupportedAtRule;

        const start: Parent = if (start_text) |w|
            try self.selectorsOf(w)
        else
            self.parent orelse return error.UnsupportedAtRule;
        // A pseudo-element is not an element, so it can be neither a root
        // nor a limit.
        for (start.list) |sel| if (sel.pseudo_element != null) return error.BadSelector;
        if (self.scopes.items.len >= max_scopes) return error.UnsupportedAtRule;
        const index: u16 = @intCast(self.scopes.items.len);

        const root_list = try selector.parseList(self.arena, ":where(:scope)", self.selectorOptions());
        const body: Parent = .{
            .list = root_list,
            .text = start.text,
            .nested = true,
            .implicit = ":where(:scope)",
        };

        // The limits are relative to the new root, as the rules are.
        var end: []const Selector = &.{};
        if (end_text) |w| {
            const saved = self.parent;
            self.parent = body;
            defer self.parent = saved;
            const limits = try self.selectorsOf(w);
            for (limits.list) |sel| if (sel.pseudo_element != null) return error.BadSelector;
            end = limits.list;
        }
        try self.scopes.append(self.arena, .{ .start = start.list, .end = end, .parent = self.scope });

        self.bump(); // past the `{`
        const saved_parent = self.parent;
        const saved_scope = self.scope;
        self.parent = body;
        self.scope = index;
        defer {
            self.parent = saved_parent;
            self.scope = saved_scope;
        }
        try self.styleContents(body, at, null);
    }

    /// Past a `{ ... }` whose contents are not wanted.
    fn skipBlock(self: *Parser) void {
        _ = self.block();
    }

    /// §5.4.3: a prelude -- which here is a selector list -- and a block.
    fn qualifiedRule(self: *Parser) Error!void {
        const at = self.tok.loc.start;
        const nested = self.parent != null;
        // Whether it turns out to be readable or not, a style rule has been
        // reached -- so a later `@namespace` is too late.
        self.seen_rule.* = true;
        var start: ?usize = null;
        var depth: usize = 0;
        while (true) {
            switch (self.tok.tag) {
                .eof => {
                    // A prelude the source ran out of. There is no block, so
                    // there is no rule.
                    return self.refuse(error.UnterminatedRule, .unterminated_rule, at);
                },
                .open_curly => if (depth == 0) break,
                // Inside a style rule, a `;` or the parent's `}` before any
                // `{` means this was never a rule: CSS Syntax §5.5.3 drops
                // what was read and carries on from there, rather than
                // running past the end of the parent looking for a block.
                .semicolon => if (depth == 0 and nested) {
                    self.bump();
                    return self.refuse(error.BadSelector, .bad_selector, at);
                },
                .close_curly => if (depth == 0 and nested) {
                    return self.refuse(error.BadSelector, .bad_selector, at);
                },
                else => {},
            }
            depth = nest(depth, self.tok.tag);
            if (self.tok.tag != .whitespace and start == null) start = self.tok.loc.start;
            self.bump();
        }

        // The selector text runs to the `{` and is **not** trimmed at the
        // end, which looks like carelessness and is the opposite. The
        // selector parser reads this slice on its own, so a token at the
        // end of it must read there as it read here -- and a trailing
        // backslash does not: §4.3.8 makes one a valid escape at the end of
        // the input, so trimming the whitespace after it turns a delimiter
        // into part of the identifier before it. `a\<newline>{}` then has
        // the selector `a\`, which is a selector, instead of `a` followed
        // by a stray delimiter, which is not.
        //
        // Trimming the *front* is safe: nothing a selector can start with
        // reads differently for having whitespace removed before it.
        const written = if (start) |from| self.src[from..self.tok.loc.start] else "";

        const parsed = self.selectorsOf(written) catch |err| switch (err) {
            // A bound reached and an allocator failing are not syntax, and a
            // recovering parse must not swallow either: one says the document
            // is hostile and the other says the machine is out of memory.
            error.OutOfMemory, error.TooManyCssSelectors => return err,
            error.BadSelector,
            error.UnsupportedSelector,
            error.SelectorTooComplex,
            => |refusable| {
                // A selector list is all or nothing -- one bad selector in it
                // invalidates the rule rather than the selector, which is what
                // Selectors §3 says and what keeps `a, b:unknown { }` from
                // applying to half of what it names. Everything nested in it
                // goes too, since every one of those is relative to it.
                if (self.block() == null) {
                    return self.refuse(error.UnterminatedRule, .unterminated_rule, at);
                }
                return self.refuse(refusable, Diagnostic.Kind.of(refusable), at);
            },
        };

        self.bump(); // past the `{`
        try self.styleContents(parsed, at, self.rules.items.len);
    }

    /// A rule's selectors: as written at the top level, and made absolute
    /// against the parent's when nested. See `desugar`.
    fn selectorsOf(self: *Parser, written: []const u8) (selector.Error || Allocator.Error)!Parent {
        const text = if (self.parent) |p| try desugar(self.arena, written, p) else written;
        const list = try selector.parseList(self.arena, text, self.selectorOptions());
        return .{ .list = list, .text = text, .nested = self.parent != null };
    }

    /// The inside of a style rule's block, with `self.tok` just past its `{`:
    /// declarations, and -- CSS Nesting -- rules and at-rules among them.
    ///
    /// The declarations are not copied anywhere. A block with no rules in
    /// it is one rule whose `block` is the whole inside, which is what it
    /// always was. A block with rules in it is cut at each of them: the
    /// declarations before the first stay the parent's own, each nested
    /// rule follows as a rule of its own, and a run of declarations after
    /// one becomes another rule with the parent's selectors, in that
    /// position. That last is CSS Nesting §5's nested declarations rule, and it
    /// is what makes `.a { color: red; .b { } color: blue }` blue with the
    /// source order it was written in, rather than hoisting the `blue` to
    /// the top where `.b` could not beat it.
    ///
    /// `lead` is where the parent's own rule goes, reserved before anything
    /// nested is read so that it comes first in source order; null for the
    /// body of an at-rule nested in a style rule, which has no rule of its
    /// own.
    fn styleContents(self: *Parser, parent: Parent, at: usize, lead: ?usize) Error!void {
        const rules_before = self.rules.items.len;
        if (lead != null) try self.addRule(.{
            .selectors = parent.list,
            .block = "",
            .layer = self.layer,
            .nested = parent.nested,
        });
        var run_start = self.tok.loc.start;
        var first = lead != null;

        while (true) {
            switch (self.tok.tag) {
                .close_curly => {
                    try self.closeRun(parent, lead, &first, run_start, self.tok.loc.start);
                    self.bump();
                    return;
                },
                .eof => {
                    // An unterminated rule is no rule, nested ones and all.
                    self.rules.shrinkRetainingCapacity(rules_before);
                    return self.refuse(error.UnterminatedRule, .unterminated_rule, at);
                },
                .whitespace, .semicolon => self.bump(),
                else => {
                    if (self.tok.tag != .at_keyword and self.declarationAhead()) continue;

                    // A rule or an at-rule. The declarations before it are a
                    // run of their own, and what comes after starts another.
                    const here = self.tok.loc.start;
                    if (!self.grammar().nesting) {
                        // Refused rather than read as a declaration that
                        // means nothing, which is what this did before it
                        // knew the difference -- or, dropping, left out on
                        // its own and the block read on.
                        try self.refuse(error.UnsupportedSelector, .unsupported_selector, here);
                        try self.closeRun(parent, lead, &first, run_start, here);
                        try self.skipItem();
                        run_start = self.tok.loc.start;
                        continue;
                    }
                    try self.closeRun(parent, lead, &first, run_start, here);
                    if (self.nesting >= max_nesting) {
                        // Every level wraps the one above in an `:is()`, so
                        // the selector parser would refuse the next one
                        // anyway; stopping here also bounds the recursion.
                        if (self.tok.tag == .at_keyword) {
                            try self.atRule();
                        } else {
                            try self.skipItem();
                            try self.refuse(error.SelectorTooComplex, .selector_too_complex, here);
                        }
                    } else {
                        const saved = self.parent;
                        self.parent = parent;
                        self.nesting += 1;
                        defer {
                            self.parent = saved;
                            self.nesting -= 1;
                        }
                        if (self.tok.tag == .at_keyword) {
                            try self.atRule();
                        } else {
                            try self.qualifiedRule();
                        }
                    }
                    run_start = self.tok.loc.start;
                },
            }
        }
    }

    /// A run of declarations ends: the parent's own, the first time, and a
    /// rule with the parent's selectors after that -- unless there is
    /// nothing in it but space and semicolons.
    fn closeRun(self: *Parser, parent: Parent, lead: ?usize, first: *bool, from: usize, to: usize) Error!void {
        const text = self.src[from..to];
        if (first.*) {
            first.* = false;
            self.rules.items[lead.?].block = text;
            return;
        }
        if (std.mem.trim(u8, text, " \t\r\n\x0c;").len == 0) return;
        try self.addRule(.{
            .selectors = parent.list,
            .block = text,
            .layer = self.layer,
            .nested = parent.nested,
        });
    }

    /// Whether what starts here is a declaration, and past it if so.
    ///
    /// CSS Syntax §5.5.6's test, which is subtler than "an identifier and a
    /// colon": `a:hover { ... }` is exactly that and is a rule. So it is read
    /// as a declaration to the `;` or the `}`, and is one unless that found
    /// a `{}` block with something else beside it -- which a custom
    /// property may hold and nothing else may. When it is not one, nothing
    /// has been consumed.
    ///
    /// Something that is neither -- `nonsense;`, with no `{` before its end
    /// -- is kept in the run as a malformed declaration, for the declaration
    /// reader to skip as it always has. Calling it a rule would make `.svg`
    /// refuse a sheet over a typo it has always read past.
    fn declarationAhead(self: *Parser) bool {
        const saved_t = self.t;
        const saved_tok = self.tok;
        const shaped = self.tok.tag == .ident and blk: {
            self.bump();
            while (self.tok.tag == .whitespace) self.bump();
            break :blk self.tok.tag == .colon;
        };
        self.t = saved_t;
        self.tok = saved_tok;
        if (!shaped) {
            // A rule only if a block opens before the item ends.
            var depth: usize = 0;
            while (true) {
                switch (self.tok.tag) {
                    .eof => break,
                    .semicolon, .close_curly => if (depth == 0) break,
                    .open_curly => if (depth == 0) {
                        self.t = saved_t;
                        self.tok = saved_tok;
                        return false;
                    },
                    else => {},
                }
                depth = nest(depth, self.tok.tag);
                self.bump();
            }
            if (self.tok.tag == .semicolon) self.bump();
            return true;
        }

        const custom = std.mem.startsWith(u8, self.tok.value.slice(self.src), "--");
        self.bump();
        while (self.tok.tag == .whitespace) self.bump();
        self.bump(); // past the `:`

        var depth: usize = 0;
        var saw_block = false;
        var other = false;
        while (true) {
            switch (self.tok.tag) {
                .eof => break,
                .semicolon, .close_curly => if (depth == 0) break,
                else => {},
            }
            if (depth == 0 and self.tok.tag != .whitespace) {
                if (self.tok.tag == .open_curly) saw_block = true else other = true;
            }
            depth = nest(depth, self.tok.tag);
            self.bump();
        }
        if (saw_block and other and !custom) {
            self.t = saved_t;
            self.tok = saved_tok;
            return false;
        }
        if (self.tok.tag == .semicolon) self.bump();
        return true;
    }

    /// Past one nested rule that is not wanted: its prelude and its block.
    fn skipItem(self: *Parser) Error!void {
        var depth: usize = 0;
        while (true) {
            switch (self.tok.tag) {
                .eof => return,
                .open_curly => if (depth == 0) {
                    self.skipBlock();
                    return;
                },
                .semicolon => if (depth == 0) {
                    self.bump();
                    return;
                },
                .close_curly => if (depth == 0) return,
                else => {},
            }
            depth = nest(depth, self.tok.tag);
            self.bump();
        }
    }

    /// `@keyframes <name> { <selectors> { ... } ... }`, CSS Animations 1 §3.
    ///
    /// The name is an identifier -- not `none` or a CSS-wide keyword -- or a
    /// string. A keyframe whose selector is not `from`, `to` or a
    /// percentage from 0% to 100% is left out on its own, as §3 says; the
    /// rest of the rule stands. `-webkit-keyframes` is the same rule, which
    /// the Compatibility Standard makes it. Under `.svg`, refused.
    fn readKeyframes(self: *Parser, rule: AtRule) error{ UnsupportedAtRule, OutOfMemory }!void {
        if (!self.grammar().keyframes) return error.UnsupportedAtRule;
        const body = rule.block orelse return error.UnsupportedAtRule;

        var t: tokenizer.Tokenizer = .init(rule.prelude);
        const tok = t.next();
        if (t.next().tag != .eof) return error.UnsupportedAtRule;
        const name = switch (tok.tag) {
            .string => tok.value.slice(rule.prelude),
            .ident => blk: {
                const word = tok.value.slice(rule.prelude);
                for ([_][]const u8{ "none", "initial", "inherit", "unset", "revert", "revert-layer", "default" }) |k| {
                    if (std.ascii.eqlIgnoreCase(word, k)) return error.UnsupportedAtRule;
                }
                break :blk word;
            },
            else => return error.UnsupportedAtRule,
        };
        if (tok.needs_decode) return error.UnsupportedAtRule;

        var frames: std.ArrayList(Keyframe) = .empty;
        var b: tokenizer.Tokenizer = .init(body);
        while (true) {
            // The selectors, up to the `{`.
            var offsets: std.ArrayList(f64) = .empty;
            var good = true;
            var expect_selector = true;
            var sel = b.next();
            while (sel.tag == .whitespace) sel = b.next();
            if (sel.tag == .eof) break;
            while (sel.tag != .open_curly) : (sel = b.next()) {
                switch (sel.tag) {
                    .eof => return error.UnsupportedAtRule,
                    .whitespace => {},
                    .comma => {
                        if (expect_selector) good = false;
                        expect_selector = true;
                    },
                    .ident, .percentage => {
                        if (!expect_selector) good = false;
                        expect_selector = false;
                        const word = sel.value.slice(body);
                        const at: ?f64 = if (sel.tag == .percentage) blk: {
                            const v = sel.number(body);
                            break :blk if (v >= 0 and v <= 100) v / 100 else null;
                        } else if (std.ascii.eqlIgnoreCase(word, "from"))
                            0
                        else if (std.ascii.eqlIgnoreCase(word, "to"))
                            1
                        else
                            null;
                        if (at) |v| try offsets.append(self.arena, v) else good = false;
                    },
                    else => good = false,
                }
            }
            if (expect_selector) good = false;
            // The block, to the `}` that closes it.
            const from = sel.loc.end;
            var depth: usize = 1;
            var to = from;
            while (depth > 0) {
                const inner = b.next();
                switch (inner.tag) {
                    .eof => return error.UnsupportedAtRule,
                    .open_paren, .open_square, .open_curly, .function => depth += 1,
                    .close_paren, .close_square, .close_curly => depth -= 1,
                    else => {},
                }
                to = inner.loc.start;
            }
            if (good) try frames.append(self.arena, .{
                .offsets = try offsets.toOwnedSlice(self.arena),
                .block = body[from..to],
            });
        }
        try self.keyframes.append(self.arena, .{
            .name = name,
            .frames = try frames.toOwnedSlice(self.arena),
        });
    }

    /// `@property --name { syntax: "..."; inherits: ...; initial-value: ... }`.
    ///
    /// Refused when it is not one: a name that is not a custom property's, a
    /// descriptor missing, a syntax string that is not one, or -- for any
    /// syntax but `*` -- an initial value missing or one that is not the
    /// same everywhere. Whether the initial value fits the syntax is left
    /// to the computed layer; see `Registration`. It is not a style rule,
    /// so under `.svg` it is refused as every other at-rule SVG 1.1 lacks
    /// is.
    fn register(self: *Parser, rule: AtRule) error{ UnsupportedAtRule, OutOfMemory }!void {
        if (!self.grammar().property) return error.UnsupportedAtRule;
        const body = rule.block orelse return error.UnsupportedAtRule;

        var t: tokenizer.Tokenizer = .init(rule.prelude);
        const name_tok = t.next();
        if (name_tok.tag != .ident or name_tok.needs_decode) return error.UnsupportedAtRule;
        const name = name_tok.value.slice(rule.prelude);
        if (name.len < 3 or !std.mem.startsWith(u8, name, "--")) return error.UnsupportedAtRule;
        if (t.next().tag != .eof) return error.UnsupportedAtRule;

        var syntax_text: ?[]const u8 = null;
        var inherits: ?bool = null;
        var initial: ?[]const u8 = null;
        var it = declaration.iterate(body);
        while (it.next()) |d| {
            if (d.named("syntax", .ascii)) {
                var st: tokenizer.Tokenizer = .init(d.value);
                var tok = st.next();
                while (tok.tag == .whitespace) tok = st.next();
                if (tok.tag != .string) return error.UnsupportedAtRule;
                const contents = if (tok.needs_decode) blk: {
                    const buf = try self.arena.alloc(u8, tok.value.len() * 4);
                    break :blk tokenizer.decode(d.value, tok.value, buf) catch return error.UnsupportedAtRule;
                } else tok.value.slice(d.value);
                tok = st.next();
                while (tok.tag == .whitespace) tok = st.next();
                if (tok.tag != .eof) return error.UnsupportedAtRule;
                syntax_text = contents;
            } else if (d.named("inherits", .ascii)) {
                const v = std.mem.trim(u8, d.value, " \t\r\n\x0c");
                inherits = if (std.ascii.eqlIgnoreCase(v, "true"))
                    true
                else if (std.ascii.eqlIgnoreCase(v, "false"))
                    false
                else
                    return error.UnsupportedAtRule;
            } else if (d.named("initial-value", .ascii)) {
                initial = std.mem.trim(u8, d.value, " \t\r\n\x0c");
            }
        }

        const parsed = syntax.parse(syntax_text orelse return error.UnsupportedAtRule) orelse
            return error.UnsupportedAtRule;
        if (!parsed.universal) {
            const v = initial orelse return error.UnsupportedAtRule;
            if (!syntax.isComputationallyIndependent(v)) return error.UnsupportedAtRule;
        }
        try self.registrations.append(self.arena, .{
            .name = name,
            .syntax = parsed,
            .inherits = inherits orelse return error.UnsupportedAtRule,
            .initial = initial,
        });
    }

    /// `@namespace prefix "uri";` -- bind a prefix, or set the default.
    ///
    /// Refused after a style rule has been seen, which is CSS's rule and not
    /// pedantry: the bindings are handed down to each rule as it is parsed,
    /// so one arriving later would silently apply to some selectors and not
    /// others depending on where it sat.
    fn bindNamespace(self: *Parser, prelude: []const u8) (Refusable || Allocator.Error)!void {
        if (!self.grammar().namespace) return error.UnsupportedAtRule;
        if (self.seen_rule.*) return error.UnsupportedAtRule;

        var t: tokenizer.Tokenizer = .init(prelude);
        var tok = t.next();
        while (tok.tag == .whitespace) tok = t.next();

        var prefix: ?[]const u8 = null;
        if (tok.tag == .ident) {
            prefix = tok.value.slice(prelude);
            tok = t.next();
            while (tok.tag == .whitespace) tok = t.next();
        }

        // The URI is a string or a `url()`, which the tokenizer has already
        // told apart from everything else.
        const uri = switch (tok.tag) {
            .string, .url => tok.value.slice(prelude),
            else => return error.UnsupportedAtRule,
        };
        tok = t.next();
        while (tok.tag == .whitespace) tok = t.next();
        if (tok.tag != .eof) return error.UnsupportedAtRule;

        if (prefix) |p| {
            if (self.namespaces.items.len == max_namespaces) return error.UnsupportedAtRule;
            try self.namespaces.append(self.arena, .{ .prefix = p, .uri = uri });
        } else {
            self.default_namespace.* = uri;
        }
    }

    /// The inside of a `{ ... }`, with `self.tok` on the `{`, or null when it
    /// never closes.
    fn block(self: *Parser) ?[]const u8 {
        const start = self.tok.loc.end;
        self.bump();
        var depth: usize = 0;
        while (true) {
            switch (self.tok.tag) {
                .eof => return null,
                .close_curly => if (depth == 0) {
                    const end = self.tok.loc.start;
                    self.bump();
                    return self.src[start..end];
                },
                else => {},
            }
            depth = nest(depth, self.tok.tag);
            self.bump();
        }
    }
};

/// One `[<container-name>]? <container-query>` of an `@container`'s list.
///
/// A name is an identifier that is not one of the words a query can start
/// with. The query is kept as text; `media.containerMatches` reads it, and
/// reads one it cannot make sense of as not holding.
fn containerQuery(text: []const u8) error{UnsupportedAtRule}!ContainerQuery {
    const trimmed = std.mem.trim(u8, text, " \t\r\n\x0c");
    if (trimmed.len == 0) return error.UnsupportedAtRule;
    var t: tokenizer.Tokenizer = .init(trimmed);
    const first = t.next();
    if (first.tag == .ident) {
        const word = first.value.slice(trimmed);
        const reserved = for ([_][]const u8{ "not", "and", "or", "none" }) |r| {
            if (std.ascii.eqlIgnoreCase(word, r)) break true;
        } else false;
        if (!reserved) {
            if (first.needs_decode) return error.UnsupportedAtRule;
            const rest = std.mem.trim(u8, trimmed[first.loc.end..], " \t\r\n\x0c");
            return .{ .name = word, .condition = rest };
        }
    }
    return .{ .condition = trimmed };
}

fn skipSpace(t: *tokenizer.Tokenizer) tokenizer.Token {
    var tok = t.next();
    while (tok.tag == .whitespace) tok = t.next();
    return tok;
}

/// What is between a `(` just read and the `)` that matches it, with `t`
/// left past the `)`; null when it never closes.
fn group(src: []const u8, t: *tokenizer.Tokenizer) ?[]const u8 {
    const open = t.pos;
    var depth: usize = 1;
    while (true) {
        const tok = t.next();
        switch (tok.tag) {
            .eof => return null,
            .open_paren, .open_square, .open_curly, .function => depth += 1,
            .close_paren, .close_square, .close_curly => {
                depth -= 1;
                if (depth == 0) return src[open..tok.loc.start];
            },
            else => {},
        }
    }
}

/// How a token changes the bracket depth.
///
/// One counter for all three kinds rather than a stack of what is expected,
/// which is an approximation and the right one: a document with `(` closed by
/// `}` is already malformed, and what matters is that the `}` ending the rule
/// is found at depth zero. Counting them apart would make an unbalanced
/// document take a *different* wrong turn, not a right one.
///
/// A `function` token is an opener, because it is an identifier welded to its
/// `(` and the `)` that closes it is a token of its own.
fn nest(depth: usize, tag: tokenizer.Tag) usize {
    return switch (tag) {
        .open_paren, .open_square, .open_curly, .function => depth + 1,
        .close_paren, .close_square, .close_curly => depth -| 1,
        else => depth,
    };
}

// -- tests -------------------------------------------------------------------

fn sheetOf(gpa: Allocator, text: []const u8) !Stylesheet {
    return parse(gpa, &.{text});
}

test "a rule is a selector list and a block" {
    const gpa = testing.allocator;
    var sheet = try sheetOf(gpa, "rect { fill: red } circle,ellipse{fill:blue}");
    defer sheet.deinit();

    try testing.expectEqual(@as(usize, 2), sheet.rules.len);
    try testing.expectEqual(@as(usize, 1), sheet.rules[0].selectors.len);
    try testing.expectEqualStrings("rect", sheet.rules[0].selectors[0].compounds[0].name.?);
    try testing.expectEqualStrings("red", declaration.property(sheet.rules[0].block, "fill").?);
    try testing.expectEqual(@as(usize, 2), sheet.rules[1].selectors.len);
    try testing.expectEqualStrings("ellipse", sheet.rules[1].selectors[1].compounds[0].name.?);
}

test "comments may sit anywhere a space may" {
    const gpa = testing.allocator;
    var sheet = try sheetOf(gpa, "/* before */ rect /* between */ { fill: red } /* after */");
    defer sheet.deinit();
    try testing.expectEqual(@as(usize, 1), sheet.rules.len);
    try testing.expectEqualStrings("rect", sheet.rules[0].selectors[0].compounds[0].name.?);

    // CSS 2.1 §4.1.9: an unterminated comment runs to the end of the sheet,
    // so what follows it is not a rule that was lost.
    var open = try sheetOf(gpa, "rect{fill:red} /* and then nothing closes");
    defer open.deinit();
    try testing.expectEqual(@as(usize, 1), open.rules.len);
}

test "a selector is stored subject first" {
    const gpa = testing.allocator;
    var sheet = try sheetOf(gpa, "g > svg rect { fill: red }");
    defer sheet.deinit();
    const sel = sheet.rules[0].selectors[0];
    try testing.expectEqual(@as(usize, 3), sel.compounds.len);
    // The subject is the rightmost compound, and each carries the combinator
    // written to its left.
    try testing.expectEqualStrings("rect", sel.compounds[0].name.?);
    try testing.expectEqual(Combinator.descendant, sel.compounds[0].combinator);
    try testing.expectEqualStrings("svg", sel.compounds[1].name.?);
    try testing.expectEqual(Combinator.child, sel.compounds[1].combinator);
    try testing.expectEqualStrings("g", sel.compounds[2].name.?);
}

test "specificity counts ids, then classes and attributes, then types" {
    const gpa = testing.allocator;
    var sheet = try sheetOf(gpa,
        \\* {fill:a}
        \\rect {fill:b}
        \\.c {fill:c}
        \\#d {fill:d}
        \\rect.c[x] {fill:e}
        \\g rect {fill:f}
    );
    defer sheet.deinit();
    const spec = struct {
        fn of(s: Stylesheet, i: usize) Specificity {
            return s.rules[i].selectors[0].specificity;
        }
    }.of;
    try testing.expectEqual(Specificity{ .a = 0, .b = 0, .c = 0 }, spec(sheet, 0));
    try testing.expectEqual(Specificity{ .a = 0, .b = 0, .c = 1 }, spec(sheet, 1));
    try testing.expectEqual(Specificity{ .a = 0, .b = 1, .c = 0 }, spec(sheet, 2));
    try testing.expectEqual(Specificity{ .a = 1, .b = 0, .c = 0 }, spec(sheet, 3));
    try testing.expectEqual(Specificity{ .a = 0, .b = 2, .c = 1 }, spec(sheet, 4));
    // A descendant selector counts both of its type names.
    try testing.expectEqual(Specificity{ .a = 0, .b = 0, .c = 2 }, spec(sheet, 5));

    // And they order the way CSS says: one id beats any number of classes.
    try testing.expect(spec(sheet, 3).rank() > spec(sheet, 4).rank());
    try testing.expect(spec(sheet, 2).rank() > spec(sheet, 1).rank());
}

test "the widest selector the bounds allow still ranks below one id" {
    const gpa = testing.allocator;

    // `max_compounds` compounds of `max_conditions` classes each: the most
    // conditions one selector can carry, and the input that used to overflow
    // `rank`'s middle field into the one above it and come out ranking exactly
    // as `#x` does. Built rather than written out because it is a thousand
    // classes, and it is worth having the bounds themselves be what decides
    // how wide it is -- so raising one keeps this honest.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (0..max_compounds) |ci| {
        if (ci != 0) try text.append(gpa, ' ');
        for (0..max_conditions) |k| {
            const one = try std.fmt.allocPrint(gpa, ".c{d}x{d}", .{ ci, k });
            defer gpa.free(one);
            try text.appendSlice(gpa, one);
        }
    }
    try text.appendSlice(gpa, "{fill:a}");

    var wide_sheet = try sheetOf(gpa, text.items);
    defer wide_sheet.deinit();
    const wide = wide_sheet.rules[0].selectors[0].specificity;
    try testing.expectEqual(@as(u32, max_compounds * max_conditions), wide.b);

    var id_sheet = try sheetOf(gpa, "#x{fill:b}");
    defer id_sheet.deinit();
    const one_id = id_sheet.rules[0].selectors[0].specificity;

    // The whole point of the packing, checked at the one input that can break
    // it: no number of classes reaches an id.
    try testing.expect(wide.rank() < one_id.rank());
}

test "an attribute selector reads all four of CSS 2's forms" {
    const gpa = testing.allocator;
    var sheet = try sheetOf(gpa, "[a]{f:1}[b=c]{f:1}[d~='e']{f:1}[g|=\"h\"]{f:1}");
    defer sheet.deinit();
    const cond = struct {
        fn of(s: Stylesheet, i: usize) @FieldType(Condition, "attribute") {
            return s.rules[i].selectors[0].compounds[0].conditions[0].attribute;
        }
    }.of;
    try testing.expectEqual(AttrOp.present, cond(sheet, 0).op);
    try testing.expectEqualStrings("a", cond(sheet, 0).name);
    try testing.expectEqual(AttrOp.exact, cond(sheet, 1).op);
    try testing.expectEqualStrings("c", cond(sheet, 1).value);
    try testing.expectEqual(AttrOp.word, cond(sheet, 2).op);
    try testing.expectEqualStrings("e", cond(sheet, 2).value);
    try testing.expectEqual(AttrOp.prefix_dash, cond(sheet, 3).op);
    try testing.expectEqualStrings("h", cond(sheet, 3).value);
}

test "what is understood but not implemented is refused, not dropped" {
    const gpa = testing.allocator;
    // A pseudo-class, a namespace separator, and a CSS 3 attribute operator.
    // Each would silently change which elements a rule picks, which is the
    // failure this library is meant not to have.
    try testing.expectError(error.UnsupportedSelector, sheetOf(gpa, "rect:first-child{f:1}"));
    try testing.expectError(error.UnsupportedSelector, sheetOf(gpa, "svg|rect{f:1}"));
    try testing.expectError(error.UnsupportedSelector, sheetOf(gpa, "[a^=b]{f:1}"));
    // An at-rule, which includes the one that would need I/O.
    try testing.expectError(error.UnsupportedAtRule, sheetOf(gpa, "@media screen{rect{f:1}}"));
    try testing.expectError(error.UnsupportedAtRule, sheetOf(gpa, "@import url(x.css);"));
}

test "a selector that is not one is refused" {
    const gpa = testing.allocator;
    try testing.expectError(error.BadSelector, sheetOf(gpa, "{fill:red}"));
    try testing.expectError(error.BadSelector, sheetOf(gpa, "rect >{fill:red}"));
    try testing.expectError(error.BadSelector, sheetOf(gpa, "rect > > g{fill:red}"));
    try testing.expectError(error.BadSelector, sheetOf(gpa, ".{fill:red}"));
    try testing.expectError(error.BadSelector, sheetOf(gpa, "[a=]{fill:red}"));
    // An unclosed `[` swallows the brace that would have opened the block, so
    // what is reported is the rule never closing rather than the selector.
    try testing.expectError(error.UnterminatedRule, sheetOf(gpa, "[a={fill:red}"));
    try testing.expectError(error.UnterminatedRule, sheetOf(gpa, "rect{fill:red"));
    try testing.expectError(error.UnterminatedRule, sheetOf(gpa, "rect"));
}

test "a brace inside a string or a bracket does not open a rule" {
    const gpa = testing.allocator;
    var sheet = try sheetOf(gpa, "[a=\"{\"]{fill:red}");
    defer sheet.deinit();
    try testing.expectEqual(@as(usize, 1), sheet.rules.len);
    try testing.expectEqualStrings("red", declaration.property(sheet.rules[0].block, "fill").?);
}

test "origin and importance are one band, and important turns it around" {
    const m = struct {
        fn at(origin: Origin, important: bool) Match {
            return .{ .value = "x", .important = important, .specificity = 0, .origin = origin };
        }
    }.at;

    // Normally the author has the last word, and a user agent's defaults the
    // first -- which is what makes them defaults.
    try testing.expect(m(.author, false).level() > m(.presentation_hint, false).level());
    try testing.expect(m(.presentation_hint, false).level() > m(.user, false).level());
    try testing.expect(m(.user, false).level() > m(.user_agent, false).level());

    // `!important` reverses that, which is the part a pair of nested `if`s
    // gets wrong: an important user-agent declaration is the strongest thing
    // in the cascade, not the weakest.
    try testing.expect(m(.user_agent, true).level() > m(.user, true).level());
    try testing.expect(m(.user, true).level() > m(.author, true).level());

    // And every important declaration outranks every normal one.
    try testing.expect(m(.author, true).level() > m(.author, false).level());
    try testing.expect(m(.user_agent, true).level() > m(.author, false).level());

    // Which is what `wins` reads. A tie on the band falls through to
    // specificity, and a tie on that to source order.
    try testing.expect(wins(m(.author, true), m(.author, false)));
    try testing.expect(!wins(m(.author, false), m(.author, true)));
}

test "a selector longer than the bounds is refused rather than truncated" {
    const gpa = testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    for (0..max_compounds + 1) |_| try buf.appendSlice(gpa, "g ");
    try buf.appendSlice(gpa, "rect{fill:red}");
    try testing.expectError(error.SelectorTooComplex, sheetOf(gpa, buf.items));
}

test "one rule may hold any number of selectors, and the bound is on those" {
    const gpa = testing.allocator;

    // The hole a rule count alone leaves: this is *one* rule, so no rule
    // bound ever sees it, and every element would be matched against every
    // one of its selectors.
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    for (0..max_selectors + 1) |_| try buf.appendSlice(gpa, "*,");
    try buf.appendSlice(gpa, "rect{fill:red}");
    try testing.expectError(error.TooManyCssSelectors, sheetOf(gpa, buf.items));
}

test "the bounds are a parse's own, and are counted across the whole document" {
    const gpa = testing.allocator;
    const tight: Limits = .{ .rules = 2, .selectors = 3 };

    // Two rules of one selector each is within both, and stays a sheet.
    var ok = try parseWith(gpa, &.{ "a{fill:x}", "b{fill:y}" }, .{ .limits = tight });
    defer ok.deinit();
    try testing.expectEqual(@as(usize, 2), ok.rules.len);

    try testing.expectError(
        error.TooManyCssRules,
        parseWith(gpa, &.{ "a{fill:x}", "b{fill:y}", "c{fill:z}" }, .{ .limits = tight }),
    );

    // Four selectors across two sources: the count does not start again at
    // each `<style>` element, or a document could step around it by writing
    // more of them.
    try testing.expectError(
        error.TooManyCssSelectors,
        parseWith(gpa, &.{ "a,b{fill:x}", "c,d{fill:y}" }, .{ .limits = tight }),
    );
}

test "a rule's block ends where the tokens say, not where a `}` appears" {
    const gpa = testing.allocator;

    // The gap left when `declaration.zig` moved onto the tokenizer and this
    // did not: the brace scanner knew what a string was and not what a url
    // was, so the rule closed inside the URL and the document was refused.
    var sheet = try sheetOf(gpa, "a{background:url(})}");
    defer sheet.deinit();
    try testing.expectEqual(@as(usize, 1), sheet.rules.len);
    try testing.expectEqualStrings("url(})", declaration.property(sheet.rules[0].block, "background").?);

    // The same one level down, and in the selector.
    var braces = try sheetOf(gpa, "a{content:\"}\"}b{fill:red}");
    defer braces.deinit();
    try testing.expectEqual(@as(usize, 2), braces.rules.len);
    try testing.expectEqualStrings("red", declaration.property(braces.rules[1].block, "fill").?);

    // A block holding a block.
    var nested = try sheetOf(gpa, "a{x:{y}}");
    defer nested.deinit();
    try testing.expectEqualStrings("x:{y}", nested.rules[0].block);
}

test "an at-rule nothing understands is kept as written" {
    const gpa = testing.allocator;
    var sheet = try parseWith(gpa, &.{
        "@import url(x.css);@font-face{src:url(a.woff)}rect{fill:blue}",
    }, .{ .profile = .html });
    defer sheet.deinit();

    try testing.expectEqual(@as(usize, 2), sheet.at_rules.len);
    try testing.expectEqualStrings("import", sheet.at_rules[0].name);
    try testing.expectEqualStrings("url(x.css)", sheet.at_rules[0].prelude);
    try testing.expectEqual(@as(?[]const u8, null), sheet.at_rules[0].block);

    try testing.expectEqualStrings("font-face", sheet.at_rules[1].name);
    try testing.expectEqualStrings("src:url(a.woff)", sheet.at_rules[1].block.?);

    // The declarations *inside* such an at-rule are not the sheet's rules.
    // Nothing here knows what a `@font-face` means, so what it holds is a
    // span of text and not something to hand back as though it applied.
    try testing.expectEqual(@as(usize, 1), sheet.rules.len);
    try testing.expectEqualStrings("blue", declaration.property(sheet.rules[0].block, "fill").?);
}

test "`@media` is read, and its rules are the sheet's when it holds" {
    const gpa = testing.allocator;
    const text =
        "@media screen and (min-width:1000px){rect{fill:wide}}" ++
        "@media screen and (max-width:500px){rect{fill:narrow}}" ++
        "@media print{rect{fill:paper}}" ++
        "rect{fill:always}";

    var wide = try parseWith(gpa, &.{text}, .{
        .profile = .html,
        .media = .{ .width = 1200, .height = 800 },
    });
    defer wide.deinit();
    // The one that held contributed its rule; the two that did not are not
    // in the sheet at all, which is the point of evaluating at parse time.
    try testing.expectEqual(@as(usize, 2), wide.rules.len);
    try testing.expectEqualStrings("wide", declaration.property(wide.rules[0].block, "fill").?);
    try testing.expectEqualStrings("always", declaration.property(wide.rules[1].block, "fill").?);

    var narrow = try parseWith(gpa, &.{text}, .{
        .profile = .html,
        .media = .{ .width = 400, .height = 800 },
    });
    defer narrow.deinit();
    try testing.expectEqual(@as(usize, 2), narrow.rules.len);
    try testing.expectEqualStrings("narrow", declaration.property(narrow.rules[0].block, "fill").?);

    var paper = try parseWith(gpa, &.{text}, .{
        .profile = .html,
        .media = .{ .type = .print, .width = 1200, .height = 800 },
    });
    defer paper.deinit();
    try testing.expectEqual(@as(usize, 2), paper.rules.len);
    try testing.expectEqualStrings("paper", declaration.property(paper.rules[0].block, "fill").?);

    // Nesting is the conjunction CSS says it is, and needs no code of its
    // own: the inner query is only asked when the outer one held.
    var nested = try parseWith(gpa, &.{
        "@media screen{@media (min-width:1000px){rect{fill:both}}}",
    }, .{ .profile = .html, .media = .{ .width = 1200 } });
    defer nested.deinit();
    try testing.expectEqual(@as(usize, 1), nested.rules.len);

    var neither = try parseWith(gpa, &.{
        "@media screen{@media (min-width:1000px){rect{fill:both}}}",
    }, .{ .profile = .html, .media = .{ .width = 400 } });
    defer neither.deinit();
    try testing.expectEqual(@as(usize, 0), neither.rules.len);

    // A layer inside a media query is still that layer, because the layer
    // the parser is in is not what the media query changed.
    var layered = try parseWith(gpa, &.{
        "@layer a,b;@media screen{@layer a{rect{fill:low}}@layer b{rect{fill:high}}}",
    }, .{ .profile = .html });
    defer layered.deinit();
    try testing.expectEqual(@as(usize, 2), layered.rules.len);
    try testing.expect(layered.rules[0].layer < layered.rules[1].layer);
}

test "`@media` stays a refusal for an SVG" {
    // SVG 1.1 has no `@media`, and a drawing that says it cannot be drawn
    // is what this library promises there. A renderer with its own handling
    // for `<style media>` should move to this deliberately rather than find
    // that it has moved.
    const gpa = testing.allocator;
    try testing.expectError(
        error.UnsupportedAtRule,
        sheetOf(gpa, "@media screen{rect{fill:red}}"),
    );

    // And the statement form conditions nothing, so there is nothing for it
    // to mean, under either profile.
    try testing.expectError(
        error.UnsupportedAtRule,
        sheetOf(gpa, "@media screen;rect{fill:red}"),
    );
    var page = try parseWith(gpa, &.{"@media screen;rect{fill:red}"}, .{ .profile = .html });
    defer page.deinit();
    try testing.expectEqual(@as(usize, 1), page.rules.len);
}

test "the profile decides whether what cannot be read is refused or dropped" {
    const gpa = testing.allocator;
    const broken = "@font-face{a:1}rect:nth-col(a){f:2}svg|rect{f:3}rect{fill:red}";

    // An SVG says plainly that it cannot be drawn.
    try testing.expectError(error.UnsupportedAtRule, sheetOf(gpa, broken));

    // A page keeps the rules it can use, which is what every browser does
    // and what makes a reader usable on documents it did not write.
    var sheet = try parseWith(gpa, &.{broken}, .{ .profile = .html });
    defer sheet.deinit();
    try testing.expectEqual(@as(usize, 1), sheet.rules.len);
    try testing.expectEqualStrings("red", declaration.property(sheet.rules[0].block, "fill").?);
}

test "a recovering parse says what it dropped" {
    const gpa = testing.allocator;
    var buf: [8]Diagnostic = undefined;
    var diags: Diagnostics = .{ .buf = &buf };
    var sheet = try parseWith(
        gpa,
        &.{ "@font-face{a:1}rect:nth-col(a){f:2}", "rect:nth-col(b){f:3}rect{fill:red}" },
        .{ .profile = .html, .diagnostics = &diags },
    );
    defer sheet.deinit();

    try testing.expectEqual(@as(usize, 1), sheet.rules.len);
    const got = diags.items();
    try testing.expectEqual(@as(usize, 3), got.len);
    try testing.expectEqual(Diagnostic.Kind.unsupported_at_rule, got[0].kind);
    try testing.expectEqual(@as(u32, 0), got[0].source);
    try testing.expectEqual(Diagnostic.Kind.unsupported_selector, got[1].kind);
    // The second `<style>` element is a source of its own, which is how a
    // caller points at the one that was wrong.
    try testing.expectEqual(Diagnostic.Kind.unsupported_selector, got[2].kind);
    try testing.expectEqual(@as(u32, 1), got[2].source);
    try testing.expectEqual(@as(usize, 0), diags.overflow);
}

test "diagnostics that do not fit are counted rather than lost" {
    const gpa = testing.allocator;
    var buf: [1]Diagnostic = undefined;
    var diags: Diagnostics = .{ .buf = &buf };
    var sheet = try parseWith(
        gpa,
        &.{"a:nth-col(x){f:1}b:nth-col(x){f:2}c:nth-col(x){f:3}"},
        .{ .profile = .html, .diagnostics = &diags },
    );
    defer sheet.deinit();
    try testing.expectEqual(@as(usize, 1), diags.items().len);
    try testing.expectEqual(@as(usize, 2), diags.overflow);
    try testing.expect(!diags.isEmpty());
}

test "the profile decides which selectors a sheet may use, not just which it refuses" {
    const gpa = testing.allocator;

    // Selectors 3's substring operators, and the `i` flag that asks for a
    // value to be compared without regard to case. A drawing is read as
    // CSS 2, which has neither.
    for ([_][]const u8{ "[a^=b]{f:1}", "[a$=b]{f:1}", "[a*=b]{f:1}", "[a=b i]{f:1}" }) |text| {
        try testing.expectError(error.UnsupportedSelector, sheetOf(gpa, text));

        var page = try parseWith(gpa, &.{text}, .{ .profile = .html });
        defer page.deinit();
        try testing.expectEqual(@as(usize, 1), page.rules.len);
    }
}

test "a rule that never closes is the end of the sheet, not half of one" {
    const gpa = testing.allocator;
    try testing.expectError(error.UnterminatedRule, sheetOf(gpa, "rect{fill:red"));
    try testing.expectError(error.UnterminatedRule, sheetOf(gpa, "rect"));

    // Recovering, the same input yields the rules that did close.
    var sheet = try parseWith(gpa, &.{"a{fill:red}b{fill:blue"}, .{ .profile = .html });
    defer sheet.deinit();
    try testing.expectEqual(@as(usize, 1), sheet.rules.len);
    try testing.expectEqualStrings("red", declaration.property(sheet.rules[0].block, "fill").?);
}

test "`<!--` and `-->` between rules are not rules" {
    // They are how a stylesheet was hidden from a browser that had never
    // heard of one, and §5.4.1 skips them at the top level.
    const gpa = testing.allocator;
    var sheet = try sheetOf(gpa, "<!--rect{fill:red}-->");
    defer sheet.deinit();
    try testing.expectEqual(@as(usize, 1), sheet.rules.len);
    try testing.expectEqualStrings("red", declaration.property(sheet.rules[0].block, "fill").?);
}

test "`@namespace` binds a prefix that the selectors after it can use" {
    const gpa = testing.allocator;
    const svg_ns = "http://www.w3.org/2000/svg";

    var sheet = try parseWith(gpa, &.{
        "@namespace svg url(" ++ svg_ns ++ ");svg|rect{fill:red}*|a{fill:blue}|b{fill:green}",
    }, .{ .profile = .html });
    defer sheet.deinit();

    try testing.expectEqual(@as(usize, 3), sheet.rules.len);
    const first = sheet.rules[0].selectors[0].compounds[0];
    try testing.expectEqualStrings(svg_ns, first.namespace.uri);
    try testing.expectEqualStrings("rect", first.name.?);
    try testing.expectEqual(dom.Namespace.any, sheet.rules[1].selectors[0].compounds[0].namespace);
    try testing.expectEqual(dom.Namespace.none, sheet.rules[2].selectors[0].compounds[0].namespace);

    // A quoted URI reads the same as a `url()` one.
    var quoted = try parseWith(gpa, &.{
        "@namespace svg \"" ++ svg_ns ++ "\";svg|rect{f:1}",
    }, .{ .profile = .html });
    defer quoted.deinit();
    try testing.expectEqualStrings(svg_ns, quoted.rules[0].selectors[0].compounds[0].namespace.uri);
}

test "a default namespace applies to a type name and never to an attribute" {
    const gpa = testing.allocator;
    const ns = "http://example.test/ns";
    var sheet = try parseWith(gpa, &.{
        "@namespace url(" ++ ns ++ ");rect[a=b]{f:1}",
    }, .{ .profile = .html });
    defer sheet.deinit();

    const c = sheet.rules[0].selectors[0].compounds[0];
    // The name is in the default namespace...
    try testing.expectEqualStrings(ns, c.namespace.uri);
    // ...and the attribute is not, which is CSS's rule and the opposite of
    // the one for names. A default namespace never applies to an attribute.
    try testing.expectEqual(dom.Namespace.none, c.conditions[0].attribute.namespace);
}

test "an unbound prefix invalidates the rule that used it" {
    const gpa = testing.allocator;
    // Selectors §6.1.1 makes it invalid rather than making it match nothing,
    // and the difference matters: an invalid selector takes its whole rule.
    var buf: [4]Diagnostic = undefined;
    var diags: Diagnostics = .{ .buf = &buf };
    var sheet = try parseWith(gpa, &.{"nope|rect{f:1}rect{fill:red}"}, .{
        .profile = .html,
        .diagnostics = &diags,
    });
    defer sheet.deinit();
    try testing.expectEqual(@as(usize, 1), sheet.rules.len);
    try testing.expectEqual(Diagnostic.Kind.bad_selector, diags.items()[0].kind);

    // `@namespace` after a style rule is too late, because the bindings are
    // handed to each rule as it is parsed -- one arriving later would apply
    // to some selectors and not others depending on where it sat.
    try testing.expectError(
        error.UnsupportedAtRule,
        parseWith(gpa, &.{"rect{f:1}@namespace x url(u);"}, .{ .profile = .svg }),
    );

    // And a drawing does not read them at all.
    try testing.expectError(error.UnsupportedAtRule, sheetOf(gpa, "@namespace x url(u);"));
    try testing.expectError(error.UnsupportedSelector, sheetOf(gpa, "svg|rect{f:1}"));
    try testing.expectError(error.UnsupportedSelector, sheetOf(gpa, "*|rect{f:1}"));
    try testing.expectError(error.UnsupportedSelector, sheetOf(gpa, "|rect{f:1}"));
}

test "`@layer` holds rules, and the index is the order" {
    const gpa = testing.allocator;
    var sheet = try parseWith(gpa, &.{
        "@layer base{p{color:black}}@layer theme{p{color:red}}p{color:green}",
    }, .{ .profile = .html });
    defer sheet.deinit();

    // The rules inside a layer are the sheet's rules, not a span of text --
    // which is what separates `@layer` from every other at-rule here.
    try testing.expectEqual(@as(usize, 3), sheet.rules.len);
    try testing.expectEqual(@as(u16, 0), sheet.rules[0].layer);
    try testing.expectEqual(@as(u16, 1), sheet.rules[1].layer);
    // And one written outside every layer is in the implicit outer one.
    try testing.expectEqual(unlayered, sheet.rules[2].layer);

    // The statement form declares an order without any rules, so a layer
    // mentioned later keeps the slot it was given first.
    var declared = try parseWith(gpa, &.{
        "@layer theme, base;@layer base{p{color:black}}@layer theme{p{color:red}}",
    }, .{ .profile = .html });
    defer declared.deinit();
    try testing.expectEqual(@as(u16, 1), declared.rules[0].layer); // base, declared second
    try testing.expectEqual(@as(u16, 0), declared.rules[1].layer); // theme, declared first

    // An anonymous layer gets a slot nothing can add to later.
    var anon = try parseWith(gpa, &.{"@layer{p{color:black}}@layer{p{color:red}}"}, .{ .profile = .html });
    defer anon.deinit();
    try testing.expectEqual(@as(u16, 0), anon.rules[0].layer);
    try testing.expectEqual(@as(u16, 1), anon.rules[1].layer);
}

test "what `@layer` refuses" {
    const gpa = testing.allocator;
    // The shapes that are not `@layer` at all.
    for ([_][]const u8{
        "@layer;",
        "@layer a b;",
        "@layer a,;",
        "@layer a b{p{c:d}}",
        "@layer 1{p{c:d}}",
        "@layer a.{p{c:d}}",
        "@layer a. b{p{c:d}}",
        "@layer .a{p{c:d}}",
    }) |text| {
        var buf: [4]Diagnostic = undefined;
        var diags: Diagnostics = .{ .buf = &buf };
        var sheet = try parseWith(gpa, &.{text}, .{ .profile = .html, .diagnostics = &diags });
        defer sheet.deinit();
        testing.expect(sheet.rules.len == 0 and diags.len == 1) catch |err| {
            std.debug.print("\n  {s} should have been dropped\n", .{text});
            return err;
        };
        try testing.expectEqual(Diagnostic.Kind.unsupported_at_rule, diags.items()[0].kind);
    }

    // A drawing has no layers at all, nested or not.
    try testing.expectError(error.UnsupportedAtRule, sheetOf(gpa, "@layer a{p{color:red}}"));
    try testing.expectError(error.UnsupportedAtRule, sheetOf(gpa, "@layer a.b{p{color:red}}"));
}

test "nested layers come before their parent's own rules" {
    // CSS Cascade §6.4.3's own example, as the order the rules end up in.
    const gpa = testing.allocator;
    var sheet = try parseWith(gpa, &.{
        \\h1 { a: outer }
        \\@layer reset.type { strong { a: reset-type } }
        \\@layer framework {
        \\  .title { a: framework }
        \\  @layer theme { h1 { a: framework-theme } }
        \\}
        \\@layer reset { [hidden] { a: reset } }
        \\@layer framework.theme { blockquote { a: framework-theme-2 } }
        \\@layer { i { a: anonymous } }
        \\@layer { b { a: anonymous-2 } }
    }, .{ .profile = .html });
    defer sheet.deinit();

    const want = [_]struct { value: []const u8, layer: u16 }{
        .{ .value = "outer", .layer = unlayered },
        .{ .value = "reset-type", .layer = 0 },
        .{ .value = "framework", .layer = 3 },
        .{ .value = "framework-theme", .layer = 2 },
        .{ .value = "reset", .layer = 1 },
        // Added to `framework.theme` later, and still in it.
        .{ .value = "framework-theme-2", .layer = 2 },
        // Two anonymous layers are two layers.
        .{ .value = "anonymous", .layer = 4 },
        .{ .value = "anonymous-2", .layer = 5 },
    };
    try testing.expectEqual(want.len, sheet.rules.len);
    for (want, sheet.rules) |w, r| {
        testing.expectEqualStrings(w.value, declaration.property(r.block, "a").?) catch |err| return err;
        testing.expectEqual(w.layer, r.layer) catch |err| {
            std.debug.print("\n  {s}\n", .{w.value});
            return err;
        };
    }
}

test "a layer name is relative to the layer it is written in" {
    const gpa = testing.allocator;
    // `b` inside `a` is `a.b`, not a top-level `b`: a nested layer cannot
    // reach out of its parent.
    var sheet = try parseWith(gpa, &.{
        \\@layer b { p { a: top-b } }
        \\@layer a { @layer b { p { a: a-b } } }
        \\@layer a.b { p { a: a-b-again } }
    }, .{ .profile = .html });
    defer sheet.deinit();
    try testing.expectEqual(@as(usize, 3), sheet.rules.len);
    try testing.expect(sheet.rules[0].layer != sheet.rules[1].layer);
    try testing.expectEqual(sheet.rules[1].layer, sheet.rules[2].layer);
}

test "source order is a key of its own, not the order candidates arrive in" {
    // The whole reason `position` exists. A rule index hands back an
    // element's candidates bucket by bucket rather than first to last, so a
    // comparison that read source order out of the order it was *offered*
    // would give a different answer depending on how the candidates were
    // found. These are deliberately offered backwards.
    const later: Match = .{ .value = "later", .important = false, .specificity = 10, .position = 7 };
    const earlier: Match = .{ .value = "earlier", .important = false, .specificity = 10, .position = 3 };

    try testing.expect(wins(later, earlier));
    try testing.expect(!wins(earlier, later));

    // And it sorts *below* specificity, so a more specific earlier rule
    // still beats a less specific later one.
    const specific: Match = .{ .value = "specific", .important = false, .specificity = 20, .position = 0 };
    try testing.expect(wins(specific, later));
    try testing.expect(!wins(later, specific));

    // Two declarations of one block are the same rule and the same
    // position, so the one offered last wins -- which is the only key still
    // carried by the offering order, and correctly, because a block is read
    // start to finish by one pass.
    const same_a: Match = .{ .value = "a", .important = false, .specificity = 10, .position = 7 };
    const same_b: Match = .{ .value = "b", .important = false, .specificity = 10, .position = 7 };
    try testing.expect(wins(same_b, same_a));
    try testing.expect(wins(same_a, same_b));
}

test "a selector is read in the same context it was found in" {
    // The selector text is handed to the selector parser on its own, so a
    // token at the end of it has to read there as it read here. A trailing
    // backslash does not: §4.3.8 makes one a valid escape at the end of the
    // input, so trimming the whitespace after it would turn a delimiter
    // into part of the name before it -- and `a\` is a selector where `a`
    // followed by a stray `\` is not.
    const gpa = testing.allocator;
    var sheet = try parseWith(gpa, &.{"a\\\n{fill:red}b{fill:blue}"}, .{ .profile = .html });
    defer sheet.deinit();

    try testing.expectEqual(@as(usize, 1), sheet.rules.len);
    try testing.expectEqualStrings("blue", declaration.property(sheet.rules[0].block, "fill").?);

    // And an escape that really is one still works, because the rule is
    // about what follows the backslash and not about backslashes.
    var escaped = try parseWith(gpa, &.{"a\\20 b{fill:red}"}, .{ .profile = .html });
    defer escaped.deinit();
    try testing.expectEqual(@as(usize, 1), escaped.rules.len);
    try testing.expectEqualStrings("a\\20 b", escaped.rules[0].selectors[0].compounds[0].name.?);
}

test "`@supports` keeps the rules it holds, if the consumer says so" {
    const gpa = testing.allocator;
    const text =
        "@supports (display:grid){rect{fill:grid}}" ++
        "@supports (display:flex){rect{fill:flex}}" ++
        "@supports not (display:grid){rect{fill:fallback}}" ++
        "rect{fill:always}";

    // The default supports nothing, so the enhancements drop and the
    // fallback stands -- which is what a feature query is for.
    var plain = try parseWith(gpa, &.{text}, .{ .profile = .html });
    defer plain.deinit();
    try testing.expectEqual(@as(usize, 2), plain.rules.len);
    try testing.expectEqualStrings("fallback", declaration.property(plain.rules[0].block, "fill").?);
    try testing.expectEqualStrings("always", declaration.property(plain.rules[1].block, "fill").?);

    // A consumer that does flex and not grid gets the other two.
    const Impl = struct {
        fn only(_: ?*const anyopaque, property: []const u8, value: []const u8) bool {
            return std.mem.eql(u8, property, "display") and std.mem.eql(u8, value, "flex");
        }
    };
    var flexbox = try parseWith(gpa, &.{text}, .{
        .profile = .html,
        .supports = .{ .declaration = Impl.only },
    });
    defer flexbox.deinit();
    try testing.expectEqual(@as(usize, 3), flexbox.rules.len);
    try testing.expectEqualStrings("flex", declaration.property(flexbox.rules[0].block, "fill").?);
    try testing.expectEqualStrings("fallback", declaration.property(flexbox.rules[1].block, "fill").?);
}

test "`@supports` nests with `@media` and with `@layer`, needing no code" {
    const gpa = testing.allocator;
    const Impl = struct {
        fn yes(_: ?*const anyopaque, _: []const u8, _: []const u8) bool {
            return true;
        }
    };
    const options: ParseOptions = .{
        .profile = .html,
        .supports = .{ .declaration = Impl.yes },
        .media = .{ .width = 1200 },
    };

    // The inner condition is only asked when the outer one held, which is
    // the conjunction both specifications say it is.
    var both = try parseWith(gpa, &.{
        "@media screen{@supports (a:b){rect{fill:both}}}",
    }, options);
    defer both.deinit();
    try testing.expectEqual(@as(usize, 1), both.rules.len);

    var neither = try parseWith(gpa, &.{
        "@supports (a:b){@media print{rect{fill:both}}}",
    }, options);
    defer neither.deinit();
    try testing.expectEqual(@as(usize, 0), neither.rules.len);

    // And a layer inside one is still that layer.
    var layered = try parseWith(gpa, &.{
        "@layer a,b;@supports (a:b){@layer b{rect{fill:high}}@layer a{rect{fill:low}}}",
    }, options);
    defer layered.deinit();
    try testing.expectEqual(@as(usize, 2), layered.rules.len);
    try testing.expect(layered.rules[0].layer > layered.rules[1].layer);
}

test "`selector()` inside `@supports` is read at the sheet's own level" {
    // The one part of a feature query this library answers for itself, and
    // the reason it has to be the sheet's level: a query that said yes to a
    // selector the same sheet would then refuse is worse than one that
    // said nothing.
    const gpa = testing.allocator;
    const text = "@supports selector([a^=b]){rect{fill:yes}}rect{fill:always}";

    var page = try parseWith(gpa, &.{text}, .{ .profile = .html });
    defer page.deinit();
    try testing.expectEqual(@as(usize, 2), page.rules.len);
    try testing.expectEqualStrings("yes", declaration.property(page.rules[0].block, "fill").?);

    // Under `.svg` the whole at-rule is refused before the question is
    // reached, as `@media` is.
    try testing.expectError(error.UnsupportedAtRule, sheetOf(gpa, text));
}

test "`@supports` stays a refusal for an SVG, and needs a block" {
    const gpa = testing.allocator;
    try testing.expectError(
        error.UnsupportedAtRule,
        sheetOf(gpa, "@supports (display:flex){rect{fill:red}}"),
    );
    // The statement form conditions nothing, under either profile.
    try testing.expectError(
        error.UnsupportedAtRule,
        sheetOf(gpa, "@supports (display:flex);rect{fill:red}"),
    );
    var page = try parseWith(gpa, &.{"@supports (a:b);rect{fill:red}"}, .{ .profile = .html });
    defer page.deinit();
    try testing.expectEqual(@as(usize, 1), page.rules.len);
}

test "`@keyframes` is read: a name, and where each keyframe falls" {
    const gpa = testing.allocator;
    var sheet = try parseWith(gpa, &.{
        \\@keyframes spin { from { rotate: 0deg } 50%, 75% { rotate: 90deg } to { rotate: 360deg } }
        \\@keyframes "quoted" { 0% { opacity: 0 } }
        \\@keyframes spin { to { rotate: 1turn } nonsense { a: b } 150% { a: c } }
        \\@-webkit-keyframes old { to { a: 1 } }
        \\@keyframes none { to { a: 1 } }
    }, .{ .profile = .html });
    defer sheet.deinit();

    // The last of a name is the one in force.
    const spin = sheet.keyframesNamed("spin").?;
    try testing.expectEqual(@as(usize, 1), spin.frames.len);
    try testing.expectEqualStrings(" rotate: 1turn ", spin.frames[0].block);
    // The first, for what it held.
    const first = sheet.keyframes[0];
    try testing.expectEqual(@as(usize, 3), first.frames.len);
    try testing.expectEqualSlices(f64, &.{ 0.5, 0.75 }, first.frames[1].offsets);
    try testing.expectEqualSlices(f64, &.{1}, first.frames[2].offsets);
    try testing.expect(sheet.keyframesNamed("quoted") != null);
    try testing.expect(sheet.keyframesNamed("old") != null);
    // `none` is not a name, and names keep their case.
    try testing.expect(sheet.keyframesNamed("none") == null);
    try testing.expect(sheet.keyframesNamed("SPIN") == null);

    // A drawing has none.
    try testing.expectError(error.UnsupportedAtRule, parse(gpa, &.{"@keyframes a { to { b: c } }"}));
}

test "`.svg2` reads modern selectors and `@media`, and refuses the rest outright" {
    const gpa = testing.allocator;
    const picture: ParseOptions = .{ .profile = .svg2, .media = .{ .width = 400, .height = 300 } };

    var sheet = try parseWith(gpa, &.{
        \\@namespace svg url(http://www.w3.org/2000/svg);
        \\svg|rect:nth-child(2n of .a) { fill: red }
        \\:is(g, circle):not([id^=x i]) > :first-child { fill: blue }
        \\@media (max-width: 500px) { rect { stroke: red } }
        \\@media (min-width: 600px) { rect { stroke: blue } }
        \\g:lang(en) { fill: green }
    }, picture);
    defer sheet.deinit();
    // The `@media` held at 400px wide was read, and the other left out.
    try testing.expectEqual(@as(usize, 4), sheet.rules.len);
    try testing.expectEqualStrings("red", declaration.property(sheet.rules[2].block, "stroke").?);

    // Refused, and as the error `.svg` gives, not dropped.
    const refused = [_]struct { text: []const u8, err: anyerror }{
        .{ .text = "rect:hover { fill: red }", .err = error.UnsupportedSelector },
        .{ .text = "a:visited { fill: red }", .err = error.UnsupportedSelector },
        .{ .text = "g:has(rect) { fill: red }", .err = error.UnsupportedSelector },
        .{ .text = "text:dir(rtl) { fill: red }", .err = error.UnsupportedSelector },
        .{ .text = ":scope { fill: red }", .err = error.UnsupportedSelector },
        .{ .text = "text::first-line { fill: red }", .err = error.UnsupportedSelector },
        .{ .text = "g { rect { fill: red } }", .err = error.UnsupportedSelector },
        .{ .text = "@supports (fill: red) { rect { fill: red } }", .err = error.UnsupportedAtRule },
        .{ .text = "@layer a { rect { fill: red } }", .err = error.UnsupportedAtRule },
        .{ .text = "@scope (g) { rect { fill: red } }", .err = error.UnsupportedAtRule },
        .{ .text = "@container (width > 1px) { rect { fill: red } }", .err = error.UnsupportedAtRule },
        .{ .text = "@property --x { syntax: '*'; inherits: true }", .err = error.UnsupportedAtRule },
        .{ .text = "@keyframes a { to { fill: red } }", .err = error.UnsupportedAtRule },
        .{ .text = "@import url(a.css);", .err = error.UnsupportedAtRule },
        .{ .text = "@font-face { font-family: a }", .err = error.UnsupportedAtRule },
        .{ .text = "@page { margin: 0 }", .err = error.UnsupportedAtRule },
    };
    for (refused) |c| {
        testing.expectError(c.err, parseWith(gpa, &.{c.text}, picture)) catch |err| {
            std.debug.print("\n  {s}\n", .{c.text});
            return err;
        };
    }
    // And running out of memory is still running out of memory.
    try testing.expectError(error.OutOfMemory, parseWith(testing.failing_allocator, &.{"rect { fill: red }"}, picture));
}

test "recovery and grammar are two knobs, and a profile is a setting of both" {
    const gpa = testing.allocator;
    // The picture's grammar, dropping rather than refusing.
    var buf: [8]Diagnostic = undefined;
    var diags: Diagnostics = .{ .buf = &buf };
    var sheet = try parseWith(gpa, &.{"rect:hover { fill: red } rect { fill: blue } g { circle { fill: x } fill: y }"}, .{
        .profile = .svg2,
        .recovery = .drop,
        .diagnostics = &diags,
    });
    defer sheet.deinit();
    // `rect`, then `g`'s own (empty) block and the run after the nested
    // rule -- which went alone, leaving the declaration after it.
    try testing.expectEqual(@as(usize, 3), sheet.rules.len);
    try testing.expectEqualStrings("blue", declaration.property(sheet.rules[0].block, "fill").?);
    try testing.expectEqualStrings("y", declaration.property(sheet.rules[2].block, "fill").?);
    try testing.expectEqual(@as(usize, 2), diags.len);

    // A page's grammar, refusing.
    try testing.expectError(error.UnsupportedSelector, parseWith(gpa, &.{"p:nth-col(1) { a: b }"}, .{
        .profile = .html,
        .recovery = .refuse,
    }));

    try testing.expectEqual(Recovery.refuse, Profile.svg2.recovery());
    try testing.expectEqual(selector.Level.css2, Profile.svg.grammar().selectors);
    try testing.expect(Profile.html.grammar().nesting);
}
