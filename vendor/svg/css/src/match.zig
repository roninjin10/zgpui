// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Matching a selector against a document, and the cascade that reads the
//! result: the half of SVG 1.1 §6 that needs a tree.
//!
//! `stylesheet.zig` is the other half -- the rules, the selectors and the
//! parser -- and it mentions no document type at all. The split is along that
//! line rather than anywhere else because a stylesheet is the same stylesheet
//! whatever it is matched against, while matching is nothing but questions
//! about a tree. So the sheet stays a plain value a consumer can hold, and
//! only what asks the questions is parameterized by who answers them.
//!
//! ```zig
//! const Css = css.Engine(css.dom.ZTree);
//! const fill = Css.property(&sheet, tree, node, "fill");
//! ```
//!
//! `css.property` and `css.matches` are that instantiation, spelled out, so
//! a consumer reading an SVG never has to name an adapter.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const computed = @import("computed.zig");
const index = @import("index.zig");
const media = @import("media.zig");
const custom = @import("custom.zig");
const declaration = @import("declaration.zig");
const properties = @import("properties.zig");
const dom = @import("dom.zig");
const selector = @import("selector.zig");
const stylesheet = @import("stylesheet.zig");
const tokenizer = @import("tokenizer.zig");

const Compound = selector.Compound;
const Condition = selector.Condition;
const Match = stylesheet.Match;
const Selector = selector.Selector;
const Stylesheet = stylesheet.Stylesheet;

/// The matcher and the cascade, bound to one kind of document.
///
/// `D` is a DOM adapter -- see `dom.Interface` for what that means and
/// `dom.ZTree` for one. It is a `comptime` parameter so that the questions
/// inline into the walk; `dom.verify` turns a missing answer into a sentence
/// naming it rather than an error inside the matcher.
pub fn Engine(comptime D: type) type {
    dom.verify(D);

    return struct {
        pub const Doc = D.Doc;
        pub const Element = D.Element;

        /// What an `@container` rule asks, answered by the consumer.
        ///
        /// A container query is about an element's nearest ancestor that is
        /// a query container -- the nearest with the name asked for, if one
        /// was -- and about that ancestor's size, which is layout's to know.
        /// So `find` says which container that is and what it measures, from
        /// whatever the consumer has: its own layout tree, and the
        /// `container-type` and `container-name` it computed for the
        /// ancestors. This library then reads the query against the answer,
        /// with `media.containerMatches`.
        ///
        /// Null from `find` is "no such container", and a query about none
        /// does not hold.
        pub const Containers = struct {
            ctx: ?*const anyopaque = null,
            find: *const fn (ctx: ?*const anyopaque, doc: Doc, e: Element, name: ?[]const u8) ?media.Container,
        };

        /// What one run of the cascade is asked about, beyond the element.
        pub const Options = struct {
            /// A part of the element rather than the element. See
            /// `winnersFor`.
            pseudo: ?selector.PseudoElement = null,
            /// The pseudo-elements `pseudo` is inside, outermost first, and
            /// what each is doing: `li::before::marker` is `.marker` within
            /// `.before`, and `li::before:hover::marker` asks the `::before`
            /// whether it is hovered. Empty unless `pseudo` is set.
            within: []const Within = &.{},
            /// With `pseudo` `.highlight`, which of the page's custom
            /// highlights: `::highlight(search-hit)` is asked of
            /// `"search-hit"` and no other. Compared exactly, as a
            /// `<custom-ident>` is.
            highlight: []const u8 = "",
            /// What that part is doing, for `::before:hover` and the rest of
            /// what may be asked of a part: whether the pointer is over it,
            /// whether it has the focus. Only the consumer knows; nothing,
            /// unless it says.
            part_state: dom.State = .{},
            /// Who answers `@container`. Without one, no container query
            /// holds and the rules inside them are left out -- which is what
            /// `@supports` does with a feature nobody has said is supported.
            containers: ?Containers = null,
            /// What `env()` substitutes: the user agent's environment
            /// variables, by name without `--` -- `safe-area-inset-top` and
            /// its relatives, which only the thing drawing knows.
            environment: custom.Map = .{},
        };

        /// One pseudo-element of `Options.within`.
        pub const Within = struct {
            pseudo: selector.PseudoElement,
            state: dom.State = .{},
        };

        /// Whether the pseudo-elements `sel` ends in, from the `skip`th on,
        /// are the ones `options` asks for, each in the state it is in. The
        /// cascade skips the first when it has already been answered, by
        /// reaching `e` through `::slotted()` or `::part()`.
        fn chainHolds(sel: Selector, skip: usize, options: *const Options) bool {
            std.debug.assert(options.pseudo != null or options.within.len == 0);
            const have = sel.pseudoLen();
            const want = options.within.len + @intFromBool(options.pseudo != null);
            if (have < skip or have - skip != want) return false;
            for (0..want) |i| {
                const pc = sel.pseudoAt(skip + i);
                const pe, const state = if (i < options.within.len)
                    .{ options.within[i].pseudo, options.within[i].state }
                else
                    .{ options.pseudo.?, options.part_state };
                if (pc.element != pe) return false;
                if (!selector.partHolds(pc.conditions, state)) return false;
            }
            if (sel.highlight.len != 0 and !std.mem.eql(u8, sel.highlight, options.highlight)) return false;
            return true;
        }

        /// An element's attributes as `attr()` reads them: the ones in no
        /// namespace, through the adapter.
        const AttributeReader = struct {
            doc: Doc,
            e: Element,

            fn get(ctx: ?*const anyopaque, name: []const u8) ?[]const u8 {
                const self: *const AttributeReader = @ptrCast(@alignCast(ctx.?));
                return D.attribute(self.doc, self.e, .none, name);
            }
        };

        /// Whether `sel` selects `e`.
        ///
        /// Never for a selector ending in a pseudo-element, which selects a
        /// part of `e` rather than `e`; `matchesPart` asks about those.
        pub fn matches(doc: Doc, e: Element, sel: Selector) bool {
            return matchesPart(doc, e, sel, null);
        }

        /// Whether `sel` selects the part `pseudo` of `e` -- its `::before`,
        /// say -- or, with `pseudo` null, `e` itself.
        ///
        /// For `.highlight`, whichever highlight `sel` names: which one it
        /// is, is `sel.highlight`, and the cascade compares it with
        /// `Options.highlight`.
        pub fn matchesPart(doc: Doc, e: Element, sel: Selector, pseudo: ?selector.PseudoElement) bool {
            return matchesPartIn(doc, e, sel, pseudo, null, null);
        }

        /// The same, with `:scope` meaning `scope` rather than `:root` --
        /// which is what a rule inside an `@scope` is matched with.
        fn matchesPartIn(doc: Doc, e: Element, sel: Selector, pseudo: ?selector.PseudoElement, scope: ?Element, host: ?Element) bool {
            return matchesPartState(doc, e, sel, &.{ .pseudo = pseudo }, scope, host);
        }

        /// The same, asking everything `options` says about the part.
        fn matchesPartState(doc: Doc, e: Element, sel: Selector, options: *const Options, scope: ?Element, host: ?Element) bool {
            if (sel.compounds.len == 0) return false;
            if (!chainHolds(sel, 0, options)) return false;
            return matchFrom(doc, e, sel.compounds, 0, null, scope, host);
        }

        fn matchesIn(doc: Doc, e: Element, sel: Selector, scope: ?Element, host: ?Element) bool {
            return matchesPartIn(doc, e, sel, null, scope, host);
        }

        /// Whether `sel`, one of `rule`'s, selects `e` (or its part
        /// `pseudo`), and if so how near its scoping root is: the number of
        /// generations up it is, for a rule in an `@scope`, and the most
        /// there can be for a rule in none.
        ///
        /// CSS Cascade 6 §2.5: a scoped rule's subject has to be in scope --
        /// below a root and not below one of that root's limits -- and its
        /// `:scope` is that root. An element may be in several scopes of one
        /// rule; the nearest root that the selector matches with is the one
        /// that counts, which is the first met walking up.
        pub fn proximity(
            sheet: *const Stylesheet,
            doc: Doc,
            e: Element,
            rule: stylesheet.Rule,
            sel: Selector,
            pseudo: ?selector.PseudoElement,
        ) ?u32 {
            return proximityIn(sheet, doc, e, rule, sel, &.{ .pseudo = pseudo }, null);
        }

        fn proximityIn(
            sheet: *const Stylesheet,
            doc: Doc,
            e: Element,
            rule: stylesheet.Rule,
            sel: Selector,
            options: *const Options,
            host: ?Element,
        ) ?u32 {
            const which = rule.scope orelse
                return if (matchesPartState(doc, e, sel, options, null, host)) std.math.maxInt(u32) else null;
            var hops: u32 = 0;
            var walk: ?Element = e;
            while (walk) |root| : ({
                walk = D.parentElement(doc, root);
                hops += 1;
            }) {
                if (!isScopeRoot(sheet, doc, which, root)) continue;
                if (!inScope(sheet, doc, which, e, root)) continue;
                if (matchesPartState(doc, e, sel, options, root, host)) return hops;
            }
            return null;
        }

        /// Whether `r` is a root of scope `which`: it matches the start
        /// selector, and -- for an `@scope` nested in another -- is itself
        /// in scope of a root of that one, which its start selector's
        /// `:scope` means.
        fn isScopeRoot(sheet: *const Stylesheet, doc: Doc, which: u16, r: Element) bool {
            const s = sheet.scopes[which];
            const outer = s.parent orelse return anyMatches(doc, r, s.start, null, null);
            var walk: ?Element = r;
            while (walk) |o| : (walk = D.parentElement(doc, o)) {
                if (isScopeRoot(sheet, doc, outer, o) and
                    inScope(sheet, doc, outer, r, o) and
                    anyMatches(doc, r, s.start, o, null)) return true;
            }
            return false;
        }

        /// Whether `e` is below `root` without a limit of scope `which`
        /// between them, the limit included.
        fn inScope(sheet: *const Stylesheet, doc: Doc, which: u16, e: Element, root: Element) bool {
            const s = sheet.scopes[which];
            if (s.end.len == 0) return true;
            var walk: ?Element = e;
            while (walk) |l| : (walk = D.parentElement(doc, l)) {
                if (anyMatches(doc, l, s.end, root, null)) return false;
                if (l == root) return true;
            }
            return true;
        }

        /// The winning declaration of `name` for `e`, among the rules of
        /// `sheet` that select it, or null when none does.
        ///
        /// Important declarations beat unimportant ones; within a band the
        /// higher specificity wins, and equal specificity goes to the later
        /// rule. Source order falls out of walking the rules forwards.
        pub fn lookup(
            sheet: *const Stylesheet,
            doc: Doc,
            e: Element,
            name: []const u8,
        ) ?Match {
            var best: ?Match = null;
            var it: Candidates = .init(sheet, doc, e);
            while (it.next()) |where| {
                const rule = sheet.rules[where.rule];
                // The name first, because a rule that does not mention it
                // cannot win however well it matches, and reading a block
                // for a name is cheaper than walking a selector.
                // No one has said how big anything is, so no container
                // query holds; see `Containers`.
                if (rule.container != null) continue;
                const decl = declaration.find(rule.block, name) orelse continue;
                const sel = rule.selectors[where.selector];
                const near = proximity(sheet, doc, e, rule, sel, null) orelse continue;
                const candidate: Match = .{
                    .value = decl.value,
                    .important = decl.important,
                    .specificity = sel.specificity.rank(),
                    .origin = sheet.origin,
                    .layer = rule.layer,
                    .position = where.rule,
                    .proximity = near,
                };
                if (best) |b| {
                    if (stylesheet.wins(candidate, b)) best = candidate;
                } else best = candidate;
            }
            return best;
        }

        /// A presentation property of `e`, resolved through the whole of
        /// §6.4's cascade: the `style` attribute, the stylesheet, and the
        /// presentation attribute, with the important declarations of the
        /// first two on top.
        ///
        /// This is the one place that order is written down, and everything
        /// that reads a presentation property goes through it -- the walk in
        /// a renderer's document reader, a gradient's `stop-color`, a filter
        /// primitive's `flood-color`. A property read any other way would be
        /// one the cascade silently did not reach, which is exactly the bug
        /// that `style` had before it was implemented.
        pub fn property(
            sheet: *const Stylesheet,
            doc: Doc,
            e: Element,
            name: []const u8,
        ) ?[]const u8 {
            return propertyIn(&.{sheet}, doc, e, name);
        }

        /// The same, across several sheets of different origins.
        ///
        /// A drawing has one sheet -- the author's -- which is why `property`
        /// exists and is what an SVG reader calls. Anything that brings its
        /// own default styles has more, and they do not merely stack:
        /// `!important` turns the order of the origins around, so an
        /// important user-agent declaration is the strongest thing in the
        /// cascade while a normal one is the weakest. `Stylesheet.origin` is
        /// what says which is which.
        ///
        /// The sheets are given in cascade order within an origin, which for
        /// the author's means document order. Ties go to the later one, so
        /// the order they are passed in is the last key of the sort.
        pub fn propertyIn(
            sheets: []const *const Stylesheet,
            doc: Doc,
            e: Element,
            name: []const u8,
        ) ?[]const u8 {
            var best: ?Match = null;
            const offer = struct {
                fn to(slot: *?Match, candidate: Match) void {
                    if (slot.*) |current| {
                        if (stylesheet.wins(candidate, current)) slot.* = candidate;
                    } else slot.* = candidate;
                }
            }.to;

            // Lowest band first, so that "offered in source order" and
            // "compared with `>=`" between them give the right answer with
            // no special case anywhere.
            if (D.presentationAttribute(doc, e, name)) |v| {
                offer(&best, .{
                    .value = v,
                    .important = false,
                    .specificity = 0,
                    .origin = .presentation_hint,
                });
            }
            // `lookup` numbers a rule within its own sheet, so each sheet
            // after the first is shifted past the ones before it: two
            // sheets of one origin are one cascade, and a tie between them
            // goes to the later, which is only true if their positions do
            // not overlap.
            var base: u32 = 0;
            for (sheets) |sheet| {
                defer base += @intCast(sheet.rules.len);
                if (sheet.isEmpty()) continue;
                if (lookup(sheet, doc, e, name)) |m| {
                    var shifted = m;
                    shifted.position += base;
                    offer(&best, shifted);
                }
            }
            if (D.inlineStyle(doc, e)) |block| {
                if (declaration.find(block, name)) |d| {
                    offer(&best, .{
                        .value = d.value,
                        .important = d.important,
                        .specificity = 0,
                        .origin = .author,
                        .element_attached = true,
                    });
                }
            }

            return if (best) |m| m.value else null;
        }

        /// Every declaration that wins for `e`, in one pass.
        ///
        /// `property` answers one question and reads every rule to do it,
        /// which is right for a drawing that wants six properties off a
        /// `<rect>` and wrong for a page that wants a hundred off every
        /// element. This asks once: the rules are walked once, each matching
        /// block is read once, and what comes back is the winner for every
        /// property any of them mentioned.
        ///
        /// Shorthands are expanded on the way, so what a caller sees is
        /// longhands -- `margin: 0 auto` arrives as four declarations, and
        /// something asking after `margin-left` finds one.
        ///
        /// The bands are offered lowest first and compared with `>=`, which
        /// is how source order falls out of the comparison rather than being
        /// a key of its own. It is the same order `propertyIn` uses, for the
        /// same reason.
        pub fn winners(
            sheets: []const *const Stylesheet,
            doc: Doc,
            e: Element,
            out: *computed.Winners,
        ) Allocator.Error!void {
            return winnersFor(sheets, doc, e, null, out);
        }

        /// The same for a part of `e`: its `::before`, its `::marker`.
        ///
        /// Only the rules whose selectors end in that pseudo-element take
        /// part, and neither end of the cascade that belongs to the element
        /// itself does -- a `style` attribute and a presentation attribute
        /// are the element's, not its `::before`'s. What the part inherits
        /// is its element's, so the element's `Specified` is the parent to
        /// resolve it against.
        pub fn winnersFor(
            sheets: []const *const Stylesheet,
            doc: Doc,
            e: Element,
            pseudo: ?selector.PseudoElement,
            out: *computed.Winners,
        ) Allocator.Error!void {
            return winnersWith(sheets, doc, e, .{ .pseudo = pseudo }, out);
        }

        /// `winners` with everything it can be asked: a pseudo-element, and
        /// who answers `@container`.
        pub fn winnersWith(
            sheets: []const *const Stylesheet,
            doc: Doc,
            e: Element,
            options: Options,
            out: *computed.Winners,
        ) Allocator.Error!void {
            return winnersIn(&.{.{ .sheets = sheets }}, doc, e, options, out);
        }

        /// The sheets of one tree of a document: the document's own, or a
        /// shadow tree's, whose host is `host`.
        ///
        /// A document with shadow trees is styled by sheets that each
        /// belong to one tree, and a rule reaches an element across a tree's
        /// edge only as CSS Shadow 1 lets it: through `:host`,
        /// `::slotted()` and `::part()`. So the cascade is given them tree
        /// by tree. Every tree's may be given for every element; which of
        /// them can reach it is worked out here.
        pub const Context = struct {
            sheets: []const *const Stylesheet,
            /// Null for the document's own sheets.
            host: ?Element = null,
        };

        /// How many shadow trees deep `host`'s tree is: 0 for the document's.
        fn depthOf(doc: Doc, host: ?Element) u16 {
            var d: u16 = 0;
            var walk = host;
            while (walk) |h| : (walk = shadowHostOf(doc, h)) d +|= 1;
            return d;
        }

        /// `winnersWith`, over a document's trees. See `Context`.
        ///
        /// A context's rules reach `e` four ways, each asked here: as the
        /// tree `e` is in, whose selectors see the tree's host as the
        /// parent of its top and cannot see past it; as the host of the
        /// tree, which only `:host` and its relatives can match; through
        /// `::slotted()`, when `e` is assigned to one of the tree's slots;
        /// and through `::part()`, when `e` is in a shadow tree whose host
        /// is in this one and carries the part's names. Each match carries
        /// how deep its tree is, which CSS Cascade 5 §6.1's encapsulation
        /// contexts sort by: see `stylesheet.Match.context`.
        pub fn winnersIn(
            contexts: []const Context,
            doc: Doc,
            e: Element,
            options: Options,
            out: *computed.Winners,
        ) Allocator.Error!void {
            const pseudo = options.pseudo;
            out.reset();
            // Registrations are the document's, CSS Properties and Values
            // §3: an `@property` in a shadow tree registers nothing.
            for (contexts) |c| if (c.host == null) {
                out.sheets = c.sheets;
                break;
            };

            const own = shadowHostOf(doc, e);
            const own_depth = depthOf(doc, own);

            // Every property, rather than the ones SVG happens to allow as
            // attributes: which attributes are presentational is the
            // document language's business and therefore the adapter's, and
            // a list here would be this file quietly knowing it is looking
            // at an SVG. An adapter with no presentation attributes answers
            // null to all of them, and the optimiser deletes the loop.
            for (0..properties.count) |i| {
                if (pseudo != null) break;
                const id: properties.Id = @fromBackingInt(@intCast(i));
                const v = D.presentationAttribute(doc, e, properties.name(id)) orelse continue;
                try out.offer(id, .{
                    .value = v,
                    .important = false,
                    .specificity = 0,
                    .origin = .presentation_hint,
                    .context = own_depth,
                });
            }

            var base: u32 = 0;
            for (contexts) |c| {
                const depth = depthOf(doc, c.host);
                // `::slotted()` and `::part()` reach `e` as themselves, and
                // anything after them reaches `e`'s pseudo-elements.
                const slot = assignedSlotOf(doc, e);
                const slotted_here = if (slot) |sl| shadowHostOf(doc, sl) == c.host else false;
                const part_here = own != null and shadowHostOf(doc, own.?) == c.host;
                for (c.sheets) |sheet| {
                    defer base += @intCast(sheet.rules.len);
                    if (sheet.isEmpty()) continue;
                    const at: Reach = .{ .sheet = sheet, .base = base, .depth = depth, .host = c.host, .options = options };
                    if (own == c.host) try reach(at, .tree, doc, e, e, out);
                    if (c.host) |h| if (h == e) try reach(at, .host, doc, e, e, out);
                    if (slotted_here) try reach(at, .slotted, doc, e, slot.?, out);
                    if (part_here) try reach(at, .part, doc, e, own.?, out);
                }
            }

            if (pseudo != null) return;
            if (D.inlineStyle(doc, e)) |block| {
                try out.take(block, .{
                    .value = "",
                    .important = false,
                    .specificity = 0,
                    .origin = .author,
                    .element_attached = true,
                    .context = own_depth,
                });
            }
        }

        /// One sheet of one context, as `reach` asks it.
        const Reach = struct {
            sheet: *const Stylesheet,
            base: u32,
            depth: u16,
            host: ?Element,
            options: Options,
        };

        /// Which of the four ways a context's rules reach an element.
        const Way = enum { tree, host, slotted, part };

        /// Offer every rule of one sheet that reaches `e` the one `way`.
        /// `anchor` is the element the selector's own compounds are matched
        /// against: `e` itself, or the slot `e` is assigned to, or the host
        /// of the tree `e` is a part in.
        fn reach(at: Reach, way: Way, doc: Doc, e: Element, anchor: Element, out: *computed.Winners) Allocator.Error!void {
            const sheet = at.sheet;
            var it: Candidates = .init(sheet, doc, anchor);
            rules: while (it.next()) |where| {
                const rule = sheet.rules[where.rule];
                const sel = rule.selectors[where.selector];
                if (rule.container) |c| {
                    if (!containerHolds(sheet, c, doc, e, at.options.containers)) continue;
                }
                const near: u32 = switch (way) {
                    // What the part is asked is asked of the state it is in,
                    // and what its element is asked of the element.
                    .tree => proximityIn(sheet, doc, e, rule, sel, &at.options, at.host) orelse continue,
                    .host => blk: {
                        // Nothing is above the host in its own tree, so only
                        // a selector of one compound can reach it.
                        if (sel.compounds.len != 1 or rule.scope != null) continue;
                        if (!matchesPartState(doc, e, sel, &at.options, null, at.host)) continue;
                        break :blk std.math.maxInt(u32);
                    },
                    .slotted => blk: {
                        if (sel.pseudo_element != .slotted or rule.scope != null) continue;
                        // Asked of the slotted element, as a part is.
                        if (!selector.partHolds(sel.part_conditions, D.state(doc, e))) continue;
                        if (!chainHolds(sel, 1, &at.options)) continue;
                        if (!matchFrom(doc, anchor, sel.compounds, 0, null, null, at.host)) continue;
                        // The slotted element is asked only about itself.
                        if (!matchCompound(doc, e, sel.slotted[0].compounds[0], null, null)) continue;
                        break :blk std.math.maxInt(u32);
                    },
                    .part => blk: {
                        if (sel.pseudo_element != .part or rule.scope != null) continue;
                        const names = D.attribute(doc, e, .none, "part") orelse continue;
                        for (sel.parts) |want| if (!dom.hasWord(names, want)) continue :rules;
                        // A part may be asked what it is doing, as itself.
                        if (!selector.partHolds(sel.part_conditions, D.state(doc, e))) continue;
                        if (!chainHolds(sel, 1, &at.options)) continue;
                        if (!matchFrom(doc, anchor, sel.compounds, 0, null, null, at.host)) continue;
                        break :blk std.math.maxInt(u32);
                    },
                };
                try out.take(rule.block, .{
                    .value = "",
                    .important = false,
                    .specificity = sel.specificity.rank(),
                    .origin = sheet.origin,
                    .layer = rule.layer,
                    .position = at.base + where.rule,
                    .proximity = near,
                    .context = at.depth,
                });
            }
        }

        /// One element's style, finished: the cascade run and then resolved.
        ///
        /// `winners` and `computed.resolve` in one call, which is how an
        /// element is styled when nothing more interesting is wanted. The
        /// two are still separate because the scratch is: `scratch` is one
        /// `Winners` reused down the whole document, while `out` is this
        /// element's and has to stay alive as long as any of its children
        /// are being styled.
        ///
        /// ```zig
        /// var scratch: css.Winners = .init(gpa);
        /// defer scratch.deinit();
        /// var root: css.Specified = .init(gpa);
        /// defer root.deinit();
        /// try Css.specified(sheets, doc, node, null, &scratch, &root);
        /// ```
        pub fn specified(
            sheets: []const *const Stylesheet,
            doc: Doc,
            e: Element,
            parent: ?*const computed.Specified,
            scratch: *computed.Winners,
            out: *computed.Specified,
        ) Allocator.Error!void {
            return specifiedWith(sheets, doc, e, .{}, parent, scratch, out);
        }

        /// `specified`, with everything `winnersWith` can be asked.
        pub fn specifiedWith(
            sheets: []const *const Stylesheet,
            doc: Doc,
            e: Element,
            options: Options,
            parent: ?*const computed.Specified,
            scratch: *computed.Winners,
            out: *computed.Specified,
        ) Allocator.Error!void {
            return specifiedIn(&.{.{ .sheets = sheets }}, doc, e, options, parent, scratch, out);
        }

        /// `specifiedWith`, over a document's trees. See `Context`.
        pub fn specifiedIn(
            contexts: []const Context,
            doc: Doc,
            e: Element,
            options: Options,
            parent: ?*const computed.Specified,
            scratch: *computed.Winners,
            out: *computed.Specified,
        ) Allocator.Error!void {
            try winnersIn(contexts, doc, e, options, scratch);
            const reader: AttributeReader = .{ .doc = doc, .e = e };
            try computed.resolveWith(scratch, parent, .{
                .environment = options.environment,
                .attributes = .{ .ctx = &reader, .get = AttributeReader.get },
                .accepts = computed.acceptsSyntax,
            }, out);
        }

        /// Whether `@container` rule `which`, and every one it is nested in,
        /// holds for `e`: one of its queries does of the container the
        /// consumer finds for it.
        fn containerHolds(sheet: *const Stylesheet, which: u16, doc: Doc, e: Element, containers: ?Containers) bool {
            const answer = containers orelse return false;
            var at: ?u16 = which;
            while (at) |i| : (at = sheet.containers[i].parent) {
                const any = for (sheet.containers[i].queries) |q| {
                    const box = answer.find(answer.ctx, doc, e, q.name) orelse continue;
                    if (media.containerMatches(q.condition, box)) break true;
                } else false;
                if (!any) return false;
            }
            return true;
        }

        /// `specified` for a highlight pseudo-element of `e` --
        /// `options.pseudo` one of those `isHighlight` says is, and for
        /// `::highlight()` `options.highlight` its name -- over a
        /// document's trees.
        ///
        /// `originating` is `e`'s own result and `parent` the result of
        /// the same highlight of `e`'s parent, or null at the root: a
        /// highlight inherits from the one above it rather than from its
        /// element. See `computed.resolveHighlight`, which is why a
        /// renderer styling highlights walks the tree once for each.
        pub fn specifiedHighlight(
            contexts: []const Context,
            doc: Doc,
            e: Element,
            options: Options,
            originating: *const computed.Specified,
            parent: ?*const computed.Specified,
            scratch: *computed.Winners,
            out: *computed.Specified,
        ) Allocator.Error!void {
            std.debug.assert(options.pseudo.?.isHighlight());
            try winnersIn(contexts, doc, e, options, scratch);
            const reader: AttributeReader = .{ .doc = doc, .e = e };
            try computed.resolveHighlight(scratch, originating, parent, .{
                .environment = options.environment,
                .attributes = .{ .ctx = &reader, .get = AttributeReader.get },
                .accepts = computed.acceptsSyntax,
            }, out);
        }

        /// `specified` for a part of `e`. `parent` is `e`'s own result,
        /// which is what a pseudo-element inherits from.
        pub fn specifiedFor(
            sheets: []const *const Stylesheet,
            doc: Doc,
            e: Element,
            pseudo: selector.PseudoElement,
            parent: *const computed.Specified,
            scratch: *computed.Winners,
            out: *computed.Specified,
        ) Allocator.Error!void {
            return specifiedWith(sheets, doc, e, .{ .pseudo = pseudo }, parent, scratch, out);
        }

        /// Every selector of a sheet that could possibly match `e`.
        ///
        /// The index's buckets, one after another, or every selector of
        /// every rule where there is no index to read -- a `Stylesheet`
        /// assembled by hand has none, and an adapter without `classList`
        /// cannot be asked which classes an element has, so for either of
        /// those this is the full scan it always was.
        ///
        /// **The order is not source order**, and nothing needs it to be:
        /// `Match.position` carries where a rule sits in the cascade, so a
        /// candidate may be offered whenever it is found. Making that key
        /// explicit is what this iterator is standing on.
        ///
        /// A selector may be offered twice -- two of a rule's selectors can
        /// match the same element -- and that is harmless: the same block is
        /// read again at a different specificity and the stronger of the two
        /// wins, which is the answer either order gives.
        pub const Candidates = struct {
            sheet: *const Stylesheet,
            doc: Doc,
            e: Element,
            /// Which bucket is being read, and how far into it.
            phase: Phase = .id,
            at: usize = 0,
            bucket: []const index.Candidate = &.{},
            /// The element's classes, part-read. Split by `dom.words`
            /// rather than by hand, because `hasClass` splits with the same
            /// thing and the index must not disagree with the matcher about
            /// where a class ends.
            class_it: ?std.mem.TokenIterator(u8, .any) = null,
            /// The rule the full scan is on, and the selector within it.
            rule: usize = 0,
            selector: usize = 0,

            const Phase = enum { id, class, name, any, done, scan };

            pub fn init(sheet: *const Stylesheet, doc: Doc, e: Element) Candidates {
                // No index, or an adapter that cannot enumerate an
                // element's classes: read everything. Over-selecting is
                // always allowed and this is the most of it.
                if (!sheet.index.built or !@hasDecl(D, "classList")) {
                    return .{ .sheet = sheet, .doc = doc, .e = e, .phase = .scan };
                }
                var self: Candidates = .{ .sheet = sheet, .doc = doc, .e = e };
                self.bucket = if (D.idOf(doc, e)) |id|
                    sheet.index.idBucket(id)
                else
                    &.{};
                return self;
            }

            pub fn next(self: *Candidates) ?index.Candidate {
                while (true) {
                    if (self.phase == .scan) return self.scanNext();
                    if (self.at < self.bucket.len) {
                        defer self.at += 1;
                        return self.bucket[self.at];
                    }
                    self.at = 0;
                    self.bucket = &.{};
                    switch (self.phase) {
                        .id => {
                            self.phase = .class;
                            if (D.classList(self.doc, self.e)) |list| {
                                self.class_it = dom.words(list);
                            }
                        },
                        .class => if (!self.nextClass()) {
                            self.phase = .name;
                        },
                        .name => {
                            self.phase = .any;
                            const local = D.localName(self.doc, self.e);
                            self.bucket = self.sheet.index.nameBucket(local) orelse {
                                // A name too long to key. Not an empty
                                // bucket -- that would drop every rule this
                                // element's name could reach -- but the
                                // whole sheet, read from the start.
                                self.phase = .scan;
                                self.rule = 0;
                                self.selector = 0;
                                continue;
                            };
                        },
                        .any => {
                            self.phase = .done;
                            self.bucket = self.sheet.index.any;
                        },
                        .done => return null,
                        .scan => unreachable,
                    }
                }
            }

            /// Take the next word of `class="a b c"` and load its bucket.
            fn nextClass(self: *Candidates) bool {
                const it = if (self.class_it) |*got| got else return false;
                while (it.next()) |class| {
                    self.bucket = self.sheet.index.classBucket(class);
                    if (self.bucket.len > 0) return true;
                }
                return false;
            }

            fn scanNext(self: *Candidates) ?index.Candidate {
                while (self.rule < self.sheet.rules.len) {
                    const rule = self.sheet.rules[self.rule];
                    if (self.selector < rule.selectors.len) {
                        defer self.selector += 1;
                        return .{
                            .rule = @intCast(self.rule),
                            .selector = @intCast(self.selector),
                        };
                    }
                    self.rule += 1;
                    self.selector = 0;
                }
                return null;
            }
        };

        /// The host of the shadow tree `e` is in, where the adapter knows of
        /// shadow trees at all.
        fn shadowHostOf(doc: Doc, e: Element) ?Element {
            if (comptime @hasDecl(D, "shadowHost")) return D.shadowHost(doc, e);
            return null;
        }

        fn assignedSlotOf(doc: Doc, e: Element) ?Element {
            if (comptime @hasDecl(D, "assignedSlot")) return D.assignedSlot(doc, e);
            return null;
        }

        /// `e`'s parent as a selector matched in the shadow tree of `host`
        /// sees it: the top of the tree's parent is the host, and nothing is
        /// above the host.
        fn parentIn(doc: Doc, e: Element, host: ?Element) ?Element {
            const h = host orelse return D.parentElement(doc, e);
            if (e == h) return null;
            if (D.parentElement(doc, e)) |p| return p;
            return if (shadowHostOf(doc, e) == h) h else null;
        }

        /// Where a relative selector is anchored: the element a `:has()` is
        /// asked about, and how the far end of its argument has to be
        /// related to it.
        const Anchor = struct {
            element: Element,
            combinator: selector.Combinator,
        };

        /// Match `compounds[i..]` with `e` as the subject of `compounds[i]`.
        ///
        /// Recursive rather than a loop because a descendant combinator has
        /// to backtrack: `g g rect` against a rect with three `<g>` ancestors
        /// has to try each of them as the nearer `g`, and a greedy walk that
        /// takes the first one gets `a b a` wrong. The depth is the
        /// selector's length, which `max_compounds` bounds.
        ///
        /// With an `anchor`, the leftmost compound is not the end: the
        /// element it matched must also be related to the anchor as the
        /// anchor's combinator says, which is what makes `:has(> a b)` ask
        /// for an `a` that is a *child* of the element in question.
        fn matchFrom(doc: Doc, e: Element, compounds: []const Compound, i: usize, anchor: ?Anchor, scope: ?Element, host: ?Element) bool {
            if (!matchCompound(doc, e, compounds[i], scope, host)) return false;
            if (i + 1 == compounds.len) return if (anchor) |a| related(doc, e, a) else true;

            switch (compounds[i].combinator) {
                .child => {
                    const p = parentIn(doc, e, host) orelse return false;
                    return matchFrom(doc, p, compounds, i + 1, anchor, scope, host);
                },
                .descendant => {
                    var walk = parentIn(doc, e, host);
                    while (walk) |a| : (walk = parentIn(doc, a, host)) {
                        if (matchFrom(doc, a, compounds, i + 1, anchor, scope, host)) return true;
                    }
                    return false;
                },
                .adjacent => {
                    const s = D.previousElement(doc, e) orelse return false;
                    return matchFrom(doc, s, compounds, i + 1, anchor, scope, host);
                },
                .sibling => {
                    var walk = D.previousElement(doc, e);
                    while (walk) |s| : (walk = D.previousElement(doc, s)) {
                        if (matchFrom(doc, s, compounds, i + 1, anchor, scope, host)) return true;
                    }
                    return false;
                },
            }
        }

        /// Whether `e` stands to the anchor as its combinator says.
        fn related(doc: Doc, e: Element, a: Anchor) bool {
            switch (a.combinator) {
                .child => return if (D.parentElement(doc, e)) |p| p == a.element else false,
                .adjacent => return if (D.previousElement(doc, e)) |s| s == a.element else false,
                .descendant => {
                    var walk = D.parentElement(doc, e);
                    while (walk) |p| : (walk = D.parentElement(doc, p)) {
                        if (p == a.element) return true;
                    }
                    return false;
                },
                .sibling => {
                    var walk = D.previousElement(doc, e);
                    while (walk) |s| : (walk = D.previousElement(doc, s)) {
                        if (s == a.element) return true;
                    }
                    return false;
                },
            }
        }

        /// `:has()`'s one argument: whether some element related to `e` as
        /// `r` says matches it.
        ///
        /// Which elements to try follows from the combinator in front. After
        /// `>` or nothing, the subject is somewhere below `e`; after `+` or
        /// `~`, it is a later sibling of `e` or somewhere below one -- `:has(+
        /// a b)` asks about a `b` inside the next sibling. A selector of one
        /// compound can only be as far as the combinator reaches, so that
        /// case tries only those.
        fn hasOne(doc: Doc, e: Element, r: selector.Relative, scope: ?Element, host: ?Element) bool {
            const anchor: Anchor = .{ .element = e, .combinator = r.combinator };
            const compounds = r.selector.compounds;
            const near = compounds.len == 1;
            switch (r.combinator) {
                .child, .descendant => {
                    if (near and r.combinator == .child) {
                        var kid = D.firstElementChild(doc, e);
                        while (kid) |k| : (kid = D.nextElement(doc, k)) {
                            if (matchFrom(doc, k, compounds, 0, anchor, scope, host)) return true;
                        }
                        return false;
                    }
                    return below(doc, e, compounds, anchor, scope, host);
                },
                .adjacent, .sibling => {
                    var walk = D.nextElement(doc, e);
                    while (walk) |s| : (walk = D.nextElement(doc, s)) {
                        if (matchFrom(doc, s, compounds, 0, anchor, scope, host)) return true;
                        if (!near and below(doc, s, compounds, anchor, scope, host)) return true;
                        if (near and r.combinator == .adjacent) return false;
                    }
                    return false;
                },
            }
        }

        /// Whether anything below `root` matches, tried in document order.
        ///
        /// A walk rather than recursion, so that the depth of the document
        /// -- which is whoever wrote it's to choose -- is not the depth of
        /// the stack.
        fn below(doc: Doc, root: Element, compounds: []const Compound, anchor: Anchor, scope: ?Element, host: ?Element) bool {
            var cur = D.firstElementChild(doc, root);
            while (cur) |x| {
                if (matchFrom(doc, x, compounds, 0, anchor, scope, host)) return true;
                if (D.firstElementChild(doc, x)) |kid| {
                    cur = kid;
                    continue;
                }
                // Up until there is a next sibling, but never past `root`.
                var y = x;
                cur = while (true) {
                    if (D.nextElement(doc, y)) |n| break n;
                    const p = D.parentElement(doc, y) orelse break null;
                    if (p == root) break null;
                    y = p;
                };
            }
            return false;
        }

        fn anyMatches(doc: Doc, e: Element, list: []const Selector, scope: ?Element, host: ?Element) bool {
            for (list) |sub| {
                if (matchesIn(doc, e, sub, scope, host)) return true;
            }
            return false;
        }

        fn matchCompound(doc: Doc, e: Element, c: Compound, scope: ?Element, host: ?Element) bool {
            if (!D.isElement(doc, e)) return false;
            // From inside its shadow tree the host is *featureless*, CSS
            // Shadow 1 §3.2.2: only `:host`, `:host()` and `:host-context()`
            // can match it, and nothing else about it is there to ask.
            if (host) |h| if (e == h) {
                if (c.name != null or c.namespace != .any or c.conditions.len == 0) return false;
                for (c.conditions) |cond| switch (cond) {
                    .host, .host_context => if (!matchCondition(doc, e, cond, scope, host)) return false,
                    else => return false,
                };
                return true;
            };
            // Whether a name folds is the adapter's to know: this is XML, so
            // `RECT` does not select a `<rect>` -- but the matcher is not
            // what decides that.
            if (c.name) |want| {
                if (!D.eqlElementName(doc, e, want)) return false;
            }
            // The namespace is asked about separately from the name, because
            // `*|a` constrains one and not the other -- and because whether
            // a *name* folds is the adapter's business while a namespace URI
            // is compared exactly, always.
            if (c.namespace != .any and !c.namespace.matches(D.namespaceUri(doc, e))) {
                return false;
            }
            for (c.conditions) |cond| {
                if (!matchCondition(doc, e, cond, scope, host)) return false;
            }
            return true;
        }

        fn matchCondition(doc: Doc, e: Element, cond: Condition, scope: ?Element, host: ?Element) bool {
            switch (cond) {
                .class => |want| return D.hasClass(doc, e, want),
                .id => |want| {
                    const got = D.idOf(doc, e) orelse return false;
                    return std.mem.eql(u8, got, want);
                },
                .root => return D.isRoot(doc, e),
                .scope => return if (scope) |r| e == r else D.isRoot(doc, e),
                // The shadow host of the tree this sheet styles, and only
                // from a sheet that styles one. Its argument is asked of the
                // host as the element it is outside its tree.
                .host => |arg| {
                    const h = host orelse return false;
                    if (e != h) return false;
                    return arg.len == 0 or matchesIn(doc, e, arg[0], null, null);
                },
                .host_context => |arg| {
                    const h = host orelse return false;
                    if (e != h) return false;
                    // The host or one of its shadow-including ancestors.
                    var walk: ?Element = h;
                    while (walk) |a| : (walk = D.parentElement(doc, a) orelse shadowHostOf(doc, a)) {
                        if (matchesIn(doc, a, arg[0], null, null)) return true;
                    }
                    return false;
                },
                .empty => return D.isEmpty(doc, e),
                .nth => |n| {
                    if (n.filter.len == 0) return n.picks(D.elementIndex(doc, e, n.of, n.from));
                    // `of S`: the element has to be one of S, and only the
                    // siblings that are count. No stored position can say
                    // that, so it is a walk, from whichever end is asked.
                    if (!anyMatches(doc, e, n.filter, scope, host)) return false;
                    var position: u32 = 1;
                    var walk = if (n.from == .start) D.previousElement(doc, e) else D.nextElement(doc, e);
                    while (walk) |s| : (walk = if (n.from == .start) D.previousElement(doc, s) else D.nextElement(doc, s)) {
                        if (anyMatches(doc, s, n.filter, scope, host)) position += 1;
                    }
                    return n.picks(position);
                },
                // "Only" is "first and last", asked as two questions and
                // held as one condition -- see `Condition.only`.
                .only => |of| return D.elementIndex(doc, e, of, .start) == 1 and
                    D.elementIndex(doc, e, of, .end) == 1,
                .state => |want| return D.state(doc, e).has(want),
                .dir => |want| return if (want) |d| D.direction(doc, e) == d else false,
                .has => |list| {
                    for (list) |r| {
                        if (hasOne(doc, e, r, scope, host)) return true;
                    }
                    return false;
                },
                .lang => |want| {
                    const got = D.language(doc, e) orelse return false;
                    // Selectors §6.3: `:lang(en)` matches `en` and anything
                    // under it -- `en-GB`, `en-US` -- and language tags are
                    // compared without regard to case. The walk up the tree
                    // that found it is the adapter's; this is the rule CSS
                    // adds on top of it.
                    if (std.ascii.eqlIgnoreCase(got, want)) return true;
                    return got.len > want.len and
                        got[want.len] == '-' and
                        std.ascii.eqlIgnoreCase(got[0..want.len], want);
                },
                .logical => |l| {
                    // `:is()` and `:where()` match when one of them does;
                    // `:not()` when none do. The element is the subject of
                    // each, which is what `matches` already assumes -- so
                    // nesting costs nothing but the call.
                    //
                    // The recursion is bounded by `selector.max_nesting`,
                    // which the parser enforces, so there is no counter here.
                    for (l.of) |sub| {
                        if (matchesIn(doc, e, sub, scope, host)) return !l.negated;
                    }
                    return l.negated;
                },
                .attribute => |a| {
                    const raw = D.attribute(doc, e, a.namespace, a.name) orelse return false;
                    if (a.op == .present) return true;
                    // Selectors §6.3: the three substring operators match
                    // nothing when what they are given is empty. `[a^=""]` is
                    // not "every element with an `a`", it is nothing at all.
                    if (a.value.len == 0 and a.op.emptyMatchesNothing()) return false;
                    return switch (a.op) {
                        .present => unreachable,
                        .exact => eql(raw, a.value, a.fold),
                        .word => hasWord(raw, a.value, a.fold),
                        .prefix_dash => eql(raw, a.value, a.fold) or
                            (raw.len > a.value.len and
                                starts(raw, a.value, a.fold) and
                                raw[a.value.len] == '-'),
                        .prefix => starts(raw, a.value, a.fold),
                        .suffix => raw.len >= a.value.len and
                            eql(raw[raw.len - a.value.len ..], a.value, a.fold),
                        .substring => contains(raw, a.value, a.fold),
                    };
                },
            }
        }
    };
}

/// The comparisons an attribute selector makes, with or without regard to
/// ASCII case.
///
/// Only the attribute's *value* folds, and only when the selector asked with
/// `i`. Whether a name folds is a different question with a different answer,
/// and it is the adapter's -- see `dom.Interface`.
fn eql(haystack: []const u8, needle: []const u8, fold: tokenizer.Fold) bool {
    return switch (fold) {
        .exact => std.mem.eql(u8, haystack, needle),
        .ascii => std.ascii.eqlIgnoreCase(haystack, needle),
    };
}

fn starts(haystack: []const u8, needle: []const u8, fold: tokenizer.Fold) bool {
    if (needle.len > haystack.len) return false;
    return eql(haystack[0..needle.len], needle, fold);
}

fn contains(haystack: []const u8, needle: []const u8, fold: tokenizer.Fold) bool {
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (eql(haystack[i..][0..needle.len], needle, fold)) return true;
    }
    return false;
}

/// `[attr~=word]`, which is `dom.hasWord` with the fold the selector asked
/// for. The unfolded form is what an adapter reads a class list with, so it
/// lives there rather than here.
fn hasWord(list: []const u8, want: []const u8, fold: tokenizer.Fold) bool {
    if (want.len == 0) return false;
    if (fold == .exact) return dom.hasWord(list, want);
    var it = std.mem.tokenizeAny(u8, list, " \t\r\n\x0c");
    while (it.next()) |word| {
        if (std.ascii.eqlIgnoreCase(word, want)) return true;
    }
    return false;
}

// -- tests -------------------------------------------------------------------

/// The engine over a real XML document, which is the SVG path.
const Svg = Engine(dom.ZTree);

/// And over a tree written out as a literal. Instantiating twice is what
/// makes the seam a seam rather than a guess: anything the matcher learned
/// about ztree in particular would stop compiling here.
const Lit = Engine(dom.Literal);

/// And a third time, over an adapter that *wraps* another. That is the case
/// that would break first if the matcher ever reached past `D` for anything,
/// because reaching past a wrapper lands somewhere that does not exist.
const Fast = Engine(dom.Indexed(dom.ZTree));

fn sheetOf(gpa: Allocator, text: []const u8) !Stylesheet {
    return stylesheet.parse(gpa, &.{text});
}

/// Imported here rather than at the top of the file, because the matcher
/// itself has no use for it: everything it knows about a ztree document it
/// knows through `dom.ZTree`. Only the tests below build one.
const ztree = @import("ztree");

const Tree = struct {
    doc: *ztree.Document,
    fn deinit(self: *Tree) void {
        self.doc.destroy();
    }
    fn byId(self: *Tree, id: []const u8) ztree.NodeId {
        for (self.doc.nodes.items, 0..) |n, i| {
            if (n.kind != .element) continue;
            const got = self.doc.attributeValue(@intCast(i), "", "id") orelse continue;
            if (std.mem.eql(u8, got, id)) return @intCast(i);
        }
        unreachable;
    }
};

fn treeOf(gpa: Allocator, src: []const u8) !Tree {
    return .{ .doc = try ztree.parse(gpa, src, .{ .entities = .strict }) };
}

/// Whether the selector `text` picks the element with `id` out of `src`.
///
/// The rule text has to outlive the stylesheet, which slices into it rather
/// than copying, so it is freed last rather than being left to the arena.
fn selects(gpa: Allocator, text: []const u8, src: []const u8, id: []const u8) !bool {
    var t = try treeOf(gpa, src);
    defer t.deinit();
    const rule = try std.fmt.allocPrint(gpa, "{s}{{fill:red}}", .{text});
    defer gpa.free(rule);
    var sheet = try sheetOf(gpa, rule);
    defer sheet.deinit();
    return Svg.matches(t.doc, t.byId(id), sheet.rules[0].selectors[0]);
}

test "the four combinators walk the tree the way CSS says" {
    const gpa = testing.allocator;
    const doc =
        "<svg xmlns=\"http://www.w3.org/2000/svg\"><g id=\"outer\"><g id=\"inner\">" ++
        "<circle id=\"c\"/><text id=\"t\"/><rect id=\"r\"/></g></g></svg>";

    try testing.expect(try selects(gpa, "g rect", doc, "r"));
    try testing.expect(try selects(gpa, "svg rect", doc, "r"));
    try testing.expect(try selects(gpa, "g > rect", doc, "r"));
    try testing.expect(!try selects(gpa, "svg > rect", doc, "r"));
    // The adjacent sibling is the element before it, and text or comments
    // between them do not count.
    try testing.expect(try selects(gpa, "text + rect", doc, "r"));
    try testing.expect(!try selects(gpa, "circle + rect", doc, "r"));
    // The general sibling reaches further back, which resvg does not do.
    try testing.expect(try selects(gpa, "circle ~ rect", doc, "r"));
}

test "a descendant combinator backtracks" {
    const gpa = testing.allocator;
    // `a b a` against a tree where the first `<g>` tried is the wrong one:
    // a greedy walk that takes the nearest ancestor and never reconsiders
    // reports no match here.
    const doc =
        "<svg xmlns=\"http://www.w3.org/2000/svg\"><g id=\"g1\"><text id=\"x\"><g id=\"g2\">" ++
        "<g id=\"g3\"><rect id=\"r\"/></g></g></text></g></svg>";
    try testing.expect(try selects(gpa, "g text g rect", doc, "r"));
}

test "a compound selector asks every one of its questions" {
    const gpa = testing.allocator;
    const doc =
        "<svg xmlns=\"http://www.w3.org/2000/svg\">" ++
        "<rect id=\"r\" class=\"a b\" data-k=\"v w\" lang=\"en-GB\"/></svg>";

    try testing.expect(try selects(gpa, "rect.a.b#r", doc, "r"));
    try testing.expect(!try selects(gpa, "rect.a.c", doc, "r"));
    try testing.expect(try selects(gpa, "[data-k]", doc, "r"));
    try testing.expect(try selects(gpa, "[data-k~=\"w\"]", doc, "r"));
    try testing.expect(!try selects(gpa, "[data-k=\"w\"]", doc, "r"));
    try testing.expect(try selects(gpa, "[lang|=\"en\"]", doc, "r"));
    try testing.expect(!try selects(gpa, "[lang|=\"e\"]", doc, "r"));
    try testing.expect(try selects(gpa, "*", doc, "r"));
    // XML, not HTML: a type name is matched with regard to case.
    try testing.expect(!try selects(gpa, "RECT", doc, "r"));
}

test "the cascade takes specificity first and source order second" {
    const gpa = testing.allocator;
    var t = try treeOf(gpa, "<svg xmlns=\"http://www.w3.org/2000/svg\"><rect id=\"r\" class=\"a\"/></svg>");
    defer t.deinit();
    var sheet = try sheetOf(gpa,
        \\rect {fill:one}
        \\rect {fill:two}
        \\.a {fill:three}
        \\#r {fill:four}
    );
    defer sheet.deinit();
    const r = t.byId("r");

    try testing.expectEqualStrings("four", Svg.lookup(&sheet, t.doc, r, "fill").?.value);

    var narrower = try sheetOf(gpa, "rect{fill:one}rect{fill:two}");
    defer narrower.deinit();
    // Equal specificity: the later rule wins.
    try testing.expectEqualStrings("two", Svg.lookup(&narrower, t.doc, r, "fill").?.value);

    // A rule that selects nothing contributes nothing.
    var missing = try sheetOf(gpa, "circle{fill:one}");
    defer missing.deinit();
    try testing.expectEqual(@as(?Match, null), Svg.lookup(&missing, t.doc, r, "fill"));
}

test "an important declaration beats a more specific one" {
    const gpa = testing.allocator;
    var t = try treeOf(gpa, "<svg xmlns=\"http://www.w3.org/2000/svg\"><rect id=\"r\" class=\"a\"/></svg>");
    defer t.deinit();
    var sheet = try sheetOf(gpa, "rect{fill:low!important} #r{fill:high}");
    defer sheet.deinit();
    const got = Svg.lookup(&sheet, t.doc, t.byId("r"), "fill").?;
    try testing.expectEqualStrings("low", got.value);
    try testing.expect(got.important);
}

test "the whole cascade, including the two ends only `property` can see" {
    const gpa = testing.allocator;
    var t = try treeOf(gpa, "<svg xmlns=\"http://www.w3.org/2000/svg\">" ++
        "<rect id=\"plain\" fill=\"attr\"/>" ++
        "<rect id=\"styled\" fill=\"attr\" style=\"fill:inline\"/>" ++
        "<rect id=\"shouted\" fill=\"attr\" style=\"fill:inline\"/>" ++
        "<rect id=\"insistent\" fill=\"attr\" style=\"fill:inline!important\"/></svg>");
    defer t.deinit();
    var sheet = try sheetOf(gpa,
        \\#plain {fill:rule}
        \\#styled {fill:rule}
        \\#shouted {fill:rule!important}
        \\#insistent {fill:rule!important}
    );
    defer sheet.deinit();

    // A rule beats a presentation attribute, §6.4.
    try testing.expectEqualStrings("rule", Svg.property(&sheet, t.doc, t.byId("plain"), "fill").?);
    // A `style` attribute beats a rule, because CSS gives it a specificity no
    // selector can reach.
    try testing.expectEqualStrings("inline", Svg.property(&sheet, t.doc, t.byId("styled"), "fill").?);
    // An important rule beats an ordinary `style` attribute...
    try testing.expectEqualStrings("rule", Svg.property(&sheet, t.doc, t.byId("shouted"), "fill").?);
    // ...and an important `style` attribute beats that.
    try testing.expectEqualStrings("inline", Svg.property(&sheet, t.doc, t.byId("insistent"), "fill").?);

    // With no stylesheet at all the two ends still work.
    const none: Stylesheet = .{};
    try testing.expectEqualStrings("attr", Svg.property(&none, t.doc, t.byId("plain"), "fill").?);
    try testing.expectEqualStrings("inline", Svg.property(&none, t.doc, t.byId("styled"), "fill").?);
    try testing.expectEqual(@as(?[]const u8, null), Svg.property(&none, t.doc, t.byId("plain"), "stroke"));
}

test "several style elements are one sheet in document order" {
    const gpa = testing.allocator;
    var t = try treeOf(gpa, "<svg xmlns=\"http://www.w3.org/2000/svg\"><rect id=\"r\"/></svg>");
    defer t.deinit();
    var sheet = try stylesheet.parse(gpa, &.{ "rect{fill:first}", "rect{fill:second}" });
    defer sheet.deinit();
    try testing.expectEqualStrings("second", Svg.lookup(&sheet, t.doc, t.byId("r"), "fill").?.value);
}

test "the matcher runs over an adapter that is not a document" {
    // The same shape the combinator test above builds out of XML, written as
    // a literal instead:
    //
    //   <g id="outer"><g id="inner"><text id="t"/><rect id="r" class="a"/></g></g>
    //
    // The point is not the tree. It is that the questions below are answered
    // by a different type, with no parser, no allocator and no namespaces
    // anywhere -- and that the matcher cannot tell. Anything it had quietly
    // learned about ztree would fail to compile here rather than in a
    // consumer six months from now.
    const N = dom.Literal.Node;
    const doc: dom.Literal.Doc = &[_]N{
        .{ .name = "g", .id = "outer" },
        .{ .name = "g", .id = "inner", .parent = 0 },
        .{ .name = "text", .id = "t", .parent = 1 },
        .{ .name = "rect", .id = "r", .class = "a", .parent = 1, .style = "fill:inline" },
    };
    const rect: dom.Literal.Element = 3;

    const gpa = testing.allocator;
    const cases = [_]struct { sel: []const u8, want: bool }{
        .{ .sel = "g rect", .want = true }, // descendant, through two levels
        .{ .sel = "g > rect", .want = true }, // child: the nearer `g`
        .{ .sel = "text + rect", .want = true }, // the element before it
        .{ .sel = "text ~ rect", .want = true },
        .{ .sel = "rect.a#r", .want = true }, // a compound of three questions
        .{ .sel = "circle", .want = false },
        .{ .sel = "text > rect", .want = false }, // the parent is a `g`
        .{ .sel = "rect + rect", .want = false },
        .{ .sel = ".b", .want = false },
    };
    for (cases) |c| {
        const text = try std.fmt.allocPrint(gpa, "{s}{{fill:red}}", .{c.sel});
        defer gpa.free(text);
        var sheet = try sheetOf(gpa, text);
        defer sheet.deinit();
        try testing.expectEqual(c.want, Lit.matches(doc, rect, sheet.rules[0].selectors[0]));
    }

    // And the cascade over it, both ends included: a `style` attribute beats
    // the rule, and with no sheet at all the attribute below it still shows.
    var sheet = try sheetOf(gpa, "rect{fill:rule}");
    defer sheet.deinit();
    try testing.expectEqualStrings("inline", Lit.property(&sheet, doc, rect, "fill").?);

    const none: Stylesheet = .{};
    try testing.expectEqualStrings("a", Lit.property(&none, doc, rect, "class").?);
    try testing.expectEqual(@as(?[]const u8, null), Lit.property(&none, doc, rect, "stroke"));
}

test "the attribute operators compare the way Selectors says" {
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    const doc: dom.Literal.Doc = &[_]N{
        .{ .name = "a", .attrs = &.{
            .{ .name = "t", .value = "Hello World" },
            .{ .name = "list", .value = "one two three" },
            .{ .name = "lang", .value = "en-GB" },
            .{ .name = "empty", .value = "" },
        } },
    };
    const e: dom.Literal.Element = 0;

    const cases = [_]struct { sel: []const u8, want: bool }{
        .{ .sel = "[t]", .want = true },
        .{ .sel = "[missing]", .want = false },
        .{ .sel = "[t=\"Hello World\"]", .want = true },
        .{ .sel = "[t=\"hello world\"]", .want = false },
        .{ .sel = "[t=\"hello world\" i]", .want = true },
        .{ .sel = "[t=\"hello world\" s]", .want = false },
        .{ .sel = "[list~=two]", .want = true },
        .{ .sel = "[list~=TWO]", .want = false },
        .{ .sel = "[list~=TWO i]", .want = true },
        .{ .sel = "[list~=on]", .want = false },
        .{ .sel = "[lang|=en]", .want = true },
        .{ .sel = "[lang|=\"en-GB\"]", .want = true },
        .{ .sel = "[lang|=e]", .want = false },
        .{ .sel = "[lang|=EN i]", .want = true },
        .{ .sel = "[t^=Hello]", .want = true },
        .{ .sel = "[t^=hello]", .want = false },
        .{ .sel = "[t^=hello i]", .want = true },
        .{ .sel = "[t^=\"Hello World!\"]", .want = false },
        .{ .sel = "[t$=World]", .want = true },
        .{ .sel = "[t$=world]", .want = false },
        .{ .sel = "[t$=world i]", .want = true },
        .{ .sel = "[t$=\"a Hello World\"]", .want = false },
        .{ .sel = "[t*=\"lo Wo\"]", .want = true },
        .{ .sel = "[t*=\"LO wO\" i]", .want = true },
        .{ .sel = "[t*=zzz]", .want = false },
        // Selectors §6.3: the three substring operators match nothing when
        // what they are given is empty. The other three are ordinary
        // comparisons and an empty value is just a value.
        .{ .sel = "[t^=\"\"]", .want = false },
        .{ .sel = "[t$=\"\"]", .want = false },
        .{ .sel = "[t*=\"\"]", .want = false },
        .{ .sel = "[empty=\"\"]", .want = true },
    };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (cases) |c| {
        var used: u32 = 0;
        const list = try selector.parseList(arena.allocator(), c.sel, .{
            .budget = .{ .used = &used, .limit = 8 },
            .level = .selectors4,
        });
        try testing.expectEqual(c.want, Lit.matches(doc, e, list[0]));
    }
}

test "the positional pseudo-classes count the siblings they say they do" {
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    //   <root>
    //     <a id=a1/> <b id=b1/> <a id=a2/> <b id=b2/> <a id=a3/>
    const doc: dom.Literal.Doc = &[_]N{
        .{ .name = "root", .id = "root" },
        .{ .name = "a", .id = "a1", .parent = 0 },
        .{ .name = "b", .id = "b1", .parent = 0 },
        .{ .name = "a", .id = "a2", .parent = 0 },
        .{ .name = "b", .id = "b2", .parent = 0 },
        .{ .name = "a", .id = "a3", .parent = 0 },
    };

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    const cases = [_]struct { sel: []const u8, ids: []const []const u8 }{
        .{ .sel = ":first-child", .ids = &.{ "root", "a1" } },
        .{ .sel = ":last-child", .ids = &.{ "root", "a3" } },
        .{ .sel = ":only-child", .ids = &.{"root"} },
        // Of-type counts only the siblings sharing a name, so `b1` is the
        // first `b` even though it is the second child.
        .{ .sel = ":first-of-type", .ids = &.{ "root", "a1", "b1" } },
        .{ .sel = ":last-of-type", .ids = &.{ "root", "b2", "a3" } },
        .{ .sel = ":only-of-type", .ids = &.{"root"} },
        .{ .sel = ":nth-child(2)", .ids = &.{"b1"} },
        .{ .sel = ":nth-child(odd)", .ids = &.{ "root", "a1", "a2", "a3" } },
        .{ .sel = ":nth-child(even)", .ids = &.{ "b1", "b2" } },
        .{ .sel = ":nth-last-child(1)", .ids = &.{ "root", "a3" } },
        .{ .sel = ":nth-last-child(2)", .ids = &.{"b2"} },
        .{ .sel = ":nth-of-type(2)", .ids = &.{ "a2", "b2" } },
        .{ .sel = ":nth-last-of-type(1)", .ids = &.{ "root", "b2", "a3" } },
        // "The first two", which is the shape a counting loop gets wrong.
        .{ .sel = ":nth-child(-n+2)", .ids = &.{ "root", "a1", "b1" } },
        .{ .sel = "a:nth-child(2n+1)", .ids = &.{ "a1", "a2", "a3" } },
        .{ .sel = ":root", .ids = &.{"root"} },
        // Only the leaves are empty; `root` holds five children.
        .{ .sel = ":empty", .ids = &.{ "a1", "b1", "a2", "b2", "a3" } },
    };

    for (cases) |c| {
        var used: u32 = 0;
        const list = try selector.parseList(arena.allocator(), c.sel, .{
            .budget = .{ .used = &used, .limit = 8 },
            .level = .selectors4,
        });
        var matched: std.ArrayList([]const u8) = .empty;
        defer matched.deinit(gpa);
        for (doc, 0..) |node, i| {
            if (Lit.matches(doc, @intCast(i), list[0])) try matched.append(gpa, node.id);
        }
        testing.expectEqualDeep(c.ids, matched.items) catch |err| {
            std.debug.print("\n  {s} matched:", .{c.sel});
            for (matched.items) |id| std.debug.print(" {s}", .{id});
            std.debug.print("\n", .{});
            return err;
        };
    }
}

test "the ztree adapter counts siblings the same way the literal one does" {
    // A second implementation of `elementIndex`, so it is worth asking it the
    // same questions -- and worth doing it over a document with text and
    // comments in it, which the literal tree cannot hold and which must not
    // be counted as siblings.
    const gpa = testing.allocator;
    var t = try treeOf(gpa, "<svg xmlns=\"http://www.w3.org/2000/svg\">" ++
        "  <a id=\"a1\"/><!-- c -->text<b id=\"b1\"/>\n<a id=\"a2\"/>" ++
        "</svg>");
    defer t.deinit();

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    const cases = [_]struct { sel: []const u8, id: []const u8, want: bool }{
        .{ .sel = ":first-child", .id = "a1", .want = true },
        .{ .sel = ":first-child", .id = "b1", .want = false },
        .{ .sel = ":nth-child(2)", .id = "b1", .want = true },
        .{ .sel = ":last-child", .id = "a2", .want = true },
        .{ .sel = ":nth-of-type(2)", .id = "a2", .want = true },
        .{ .sel = ":first-of-type", .id = "b1", .want = true },
        .{ .sel = ":only-of-type", .id = "b1", .want = true },
        .{ .sel = ":only-of-type", .id = "a1", .want = false },
        // The `<svg>` is the document's only element child, so it is first,
        // last and only -- and it is the root.
        .{ .sel = ":root", .id = "a1", .want = false },
        // Text and a comment are not siblings for counting: `b1` is the
        // second *element*, not the fourth node.
        .{ .sel = ":nth-child(4)", .id = "b1", .want = false },
    };
    for (cases) |c| {
        var used: u32 = 0;
        const list = try selector.parseList(arena.allocator(), c.sel, .{
            .budget = .{ .used = &used, .limit = 8 },
            .level = .selectors4,
        });
        try testing.expectEqual(c.want, Svg.matches(t.doc, t.byId(c.id), list[0]));
    }

    // And `:empty`, which text makes false and a comment does not.
    var empties: u32 = 0;
    const empty = try selector.parseList(arena.allocator(), ":empty", .{
        .budget = .{ .used = &empties, .limit = 8 },
        .level = .selectors4,
    });
    try testing.expect(Svg.matches(t.doc, t.byId("a1"), empty[0]));
}

test "`:is`, `:where` and `:not` match what they say" {
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    //   <root><a id=a1 class=warm/><b id=b1/><a id=a2/></root>
    const doc: dom.Literal.Doc = &[_]N{
        .{ .name = "root", .id = "root" },
        .{ .name = "a", .id = "a1", .class = "warm", .parent = 0 },
        .{ .name = "b", .id = "b1", .parent = 0 },
        .{ .name = "a", .id = "a2", .parent = 0 },
    };

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    const cases = [_]struct { sel: []const u8, ids: []const []const u8 }{
        .{ .sel = ":is(a, b)", .ids = &.{ "a1", "b1", "a2" } },
        .{ .sel = ":where(a, b)", .ids = &.{ "a1", "b1", "a2" } },
        .{ .sel = ":is(.warm)", .ids = &.{"a1"} },
        .{ .sel = "a:is(.warm)", .ids = &.{"a1"} },
        .{ .sel = ":not(a)", .ids = &.{ "root", "b1" } },
        // A list inside `:not()` is Selectors 4, and means none of them.
        .{ .sel = ":not(a, b)", .ids = &.{"root"} },
        .{ .sel = "a:not(.warm)", .ids = &.{"a2"} },
        // They nest, and the element is the subject at every level.
        .{ .sel = ":is(:is(a))", .ids = &.{ "a1", "a2" } },
        .{ .sel = ":not(:not(a))", .ids = &.{ "a1", "a2" } },
        // A complex selector inside one is matched relative to the element,
        // not to anything outside it.
        .{ .sel = ":is(root > b)", .ids = &.{"b1"} },
        .{ .sel = ":not(root > a)", .ids = &.{ "root", "b1" } },
        // Combined with a combinator outside.
        .{ .sel = "root > :is(b, .warm)", .ids = &.{ "a1", "b1" } },
        // Nothing matches an empty result, and `:not()` of everything is
        // nothing.
        .{ .sel = ":is(circle)", .ids = &.{} },
        .{ .sel = ":not(:is(a, b, root))", .ids = &.{} },
    };

    for (cases) |c| {
        var used: u32 = 0;
        const list = try selector.parseList(arena.allocator(), c.sel, .{
            .budget = .{ .used = &used, .limit = 32 },
            .level = .selectors4,
        });
        var matched: std.ArrayList([]const u8) = .empty;
        defer matched.deinit(gpa);
        for (doc, 0..) |node, i| {
            if (Lit.matches(doc, @intCast(i), list[0])) try matched.append(gpa, node.id);
        }
        testing.expectEqualDeep(c.ids, matched.items) catch |err| {
            std.debug.print("\n  {s} matched:", .{c.sel});
            for (matched.items) |id| std.debug.print(" {s}", .{id});
            std.debug.print("\n", .{});
            return err;
        };
    }
}

test "`:has()`, `of S`, `:dir()` and `:scope` match what they say" {
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    //   <root dir=rtl>
    //     <section id=s1 class=card><h2 id=h1/><p id=p1 class=note/><p id=p2/></section>
    //     <section id=s2><p id=p3><img id=i1/></p></section>
    //     <aside id=a1 dir=ltr/>
    //     <footer id=f1/>
    //   </root>
    const doc: dom.Literal.Doc = &[_]N{
        .{ .name = "root", .id = "root", .dir = "rtl" },
        .{ .name = "section", .id = "s1", .class = "card", .parent = 0 },
        .{ .name = "h2", .id = "h1", .parent = 1 },
        .{ .name = "p", .id = "p1", .class = "note", .parent = 1 },
        .{ .name = "p", .id = "p2", .parent = 1 },
        .{ .name = "section", .id = "s2", .parent = 0 },
        .{ .name = "p", .id = "p3", .parent = 5 },
        .{ .name = "img", .id = "i1", .parent = 6 },
        .{ .name = "aside", .id = "a1", .dir = "ltr", .parent = 0 },
        .{ .name = "footer", .id = "f1", .parent = 0 },
    };

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    const cases = [_]struct { sel: []const u8, ids: []const []const u8 }{
        .{ .sel = "section:has(h2)", .ids = &.{"s1"} },
        .{ .sel = "section:has(img)", .ids = &.{"s2"} },
        .{ .sel = "section:has(> img)", .ids = &.{} },
        .{ .sel = "section:has(> p > img)", .ids = &.{"s2"} },
        // The combinator in front anchors the far end to the element, not
        // just the near one: `p img` inside s2 is below s2, and the `p` of
        // it has to be too.
        .{ .sel = ":has(> p img)", .ids = &.{"s2"} },
        .{ .sel = ":has(+ aside)", .ids = &.{"s2"} },
        .{ .sel = ":has(~ footer)", .ids = &.{ "s1", "s2", "a1" } },
        // A later sibling's descendants: s1's next sibling holds a `p`.
        .{ .sel = ":has(+ section p)", .ids = &.{"s1"} },
        .{ .sel = ":has(.note, img)", .ids = &.{ "root", "s1", "s2", "p3" } },
        .{ .sel = ":not(:has(*))", .ids = &.{ "h1", "p1", "p2", "i1", "a1", "f1" } },
        .{ .sel = "p:has(~ p)", .ids = &.{"p1"} },

        .{ .sel = ":nth-child(1 of p)", .ids = &.{ "p1", "p3" } },
        .{ .sel = ":nth-child(2 of p)", .ids = &.{"p2"} },
        .{ .sel = ":nth-last-child(1 of p)", .ids = &.{ "p2", "p3" } },
        .{ .sel = ":nth-child(odd of section)", .ids = &.{"s1"} },
        .{ .sel = ":nth-child(1 of .note)", .ids = &.{"p1"} },
        // Where plain `:nth-child()` counts the `h2` as well.
        .{ .sel = "p:nth-child(2)", .ids = &.{"p1"} },

        .{ .sel = ":dir(ltr)", .ids = &.{"a1"} },
        .{ .sel = "section:dir(rtl)", .ids = &.{ "s1", "s2" } },
        .{ .sel = ":dir(auto)", .ids = &.{} },
        .{ .sel = ":scope", .ids = &.{"root"} },
        .{ .sel = ":scope > section", .ids = &.{ "s1", "s2" } },

        // A pseudo-element's selector selects no element.
        .{ .sel = "p::before", .ids = &.{} },
    };

    for (cases) |c| {
        var used: u32 = 0;
        const list = try selector.parseList(arena.allocator(), c.sel, .{
            .budget = .{ .used = &used, .limit = 32 },
            .level = .selectors4,
        });
        var matched: std.ArrayList([]const u8) = .empty;
        defer matched.deinit(gpa);
        for (doc, 0..) |node, i| {
            if (Lit.matches(doc, @intCast(i), list[0])) try matched.append(gpa, node.id);
        }
        testing.expectEqualDeep(c.ids, matched.items) catch |err| {
            std.debug.print("\n  {s} matched:", .{c.sel});
            for (matched.items) |id| std.debug.print(" {s}", .{id});
            std.debug.print("\n", .{});
            return err;
        };
    }
}

test "`:has()` over a real document, where text sits between elements" {
    const gpa = testing.allocator;
    const doc =
        "<svg xmlns=\"http://www.w3.org/2000/svg\" dir=\"rtl\"><g id=\"a\"> <rect id=\"r\"/> text " ++
        "<circle id=\"c\"/></g> <g id=\"b\"><g><text id=\"t\"/></g></g></svg>";
    const four = struct {
        fn selects(g: Allocator, text: []const u8, src: []const u8, id: []const u8) !bool {
            var t = try treeOf(g, src);
            defer t.deinit();
            const rule = try std.fmt.allocPrint(g, "{s}{{fill:red}}", .{text});
            defer g.free(rule);
            var sheet = try stylesheet.parseWith(g, &.{rule}, .{ .profile = .html });
            defer sheet.deinit();
            return Svg.matches(t.doc, t.byId(id), sheet.rules[0].selectors[0]);
        }
    }.selects;
    try testing.expect(try four(gpa, "g:has(> rect + circle)", doc, "a"));
    try testing.expect(!try four(gpa, "g:has(> rect + circle)", doc, "b"));
    try testing.expect(try four(gpa, "g:has(text)", doc, "b"));
    try testing.expect(!try four(gpa, "g:has(> text)", doc, "b"));
    try testing.expect(try four(gpa, "rect:has(+ circle)", doc, "r"));
    try testing.expect(try four(gpa, "g:has(~ g text)", doc, "a"));
    try testing.expect(try four(gpa, "circle:nth-last-child(1 of circle, rect)", doc, "c"));
    try testing.expect(try four(gpa, "rect:dir(rtl)", doc, "r"));
}

test "a pseudo-element cascades on its own, and inherits from its element" {
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    const doc: dom.Literal.Doc = &[_]N{
        .{ .name = "div", .id = "d" },
        .{ .name = "p", .id = "p1", .class = "note", .parent = 0, .style = "color:inline", .attrs = &.{.{ .name = "fill", .value = "attr" }} },
        .{ .name = "p", .id = "p2", .parent = 0 },
    };
    var sheet = try stylesheet.parseWith(gpa, &.{
        \\p { color: blue; stroke: p }
        \\p::before { content: "x"; color: red }
        \\.note::before { color: green }
        \\p:before { stroke: legacy }
        \\div > p::marker { fill: marker }
    }, .{ .profile = .html });
    defer sheet.deinit();

    var scratch: computed.Winners = .init(gpa);
    defer scratch.deinit();

    // The element's own cascade does not see its pseudo-elements' rules.
    var p1: computed.Specified = .init(gpa);
    defer p1.deinit();
    try Lit.specified(&.{&sheet}, doc, 1, null, &scratch, &p1);
    try testing.expectEqualStrings("inline", p1.get(.color));
    try testing.expectEqual(@as(?[]const u8, null), scratch.get(.content));

    // And a pseudo-element's does not see the element's `style` attribute
    // or its presentation attributes, which are the element's.
    var before: computed.Specified = .init(gpa);
    defer before.deinit();
    try Lit.specifiedFor(&.{&sheet}, doc, 1, .before, &p1, &scratch, &before);
    try testing.expectEqualStrings("green", before.get(.color));
    try testing.expectEqualStrings("\"x\"", before.get(.content));
    // `p:before` is the same part, written the old way.
    try testing.expectEqualStrings("legacy", before.get(.stroke));

    var p2: computed.Specified = .init(gpa);
    defer p2.deinit();
    try Lit.specified(&.{&sheet}, doc, 2, null, &scratch, &p2);
    var before2: computed.Specified = .init(gpa);
    defer before2.deinit();
    try Lit.specifiedFor(&.{&sheet}, doc, 2, .before, &p2, &scratch, &before2);
    try testing.expectEqualStrings("red", before2.get(.color));

    // What a part says nothing about, it inherits from its element.
    var marker: computed.Specified = .init(gpa);
    defer marker.deinit();
    try Lit.specifiedFor(&.{&sheet}, doc, 2, .marker, &p2, &scratch, &marker);
    try testing.expectEqualStrings("blue", marker.get(.color));
    try testing.expectEqualStrings("marker", marker.get(.fill));
}

test "state and language match what the document is doing, not what it says" {
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    //   <page lang=en>
    //     <a id=hov hover>  <a id=chk checked disabled>  <a id=off>
    //     <b id=welsh lang=cy>  <b id=us lang=en-US>  <b id=under/>
    const doc: dom.Literal.Doc = &[_]N{
        .{ .name = "page", .id = "page", .lang = "en" },
        .{ .name = "a", .id = "hov", .parent = 0, .state = .{ .hover = true } },
        .{ .name = "a", .id = "chk", .parent = 0, .state = .{ .checked = true, .disabled = true } },
        .{ .name = "a", .id = "off", .parent = 0 },
        .{ .name = "b", .id = "welsh", .parent = 0, .lang = "cy" },
        .{ .name = "b", .id = "us", .parent = 0, .lang = "en-US" },
        .{ .name = "b", .id = "under", .parent = 4 },
    };

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    const cases = [_]struct { sel: []const u8, ids: []const []const u8 }{
        .{ .sel = ":hover", .ids = &.{"hov"} },
        .{ .sel = ":checked", .ids = &.{"chk"} },
        // Two states is two conditions, and both have to hold.
        .{ .sel = ":checked:disabled", .ids = &.{"chk"} },
        .{ .sel = ":checked:hover", .ids = &.{} },
        .{ .sel = ":not(:hover)", .ids = &.{ "page", "chk", "off", "welsh", "us", "under" } },
        .{ .sel = "a:hover", .ids = &.{"hov"} },
        // Nothing is focused, so the rule that asked is simply not matched.
        .{ .sel = ":focus", .ids = &.{} },
        // `:lang(en)` matches `en` and anything under it, and the language
        // is inherited -- every child of `<page lang=en>` is in English
        // unless it says otherwise.
        .{ .sel = ":lang(en)", .ids = &.{ "page", "hov", "chk", "off", "us" } },
        .{ .sel = ":lang(en-US)", .ids = &.{"us"} },
        .{ .sel = ":lang(e)", .ids = &.{} }, // a prefix is not a subtag
        .{ .sel = ":lang(EN)", .ids = &.{ "page", "hov", "chk", "off", "us" } },
        // `under` has no language of its own and takes `welsh`'s.
        .{ .sel = ":lang(cy)", .ids = &.{ "welsh", "under" } },
    };

    for (cases) |c| {
        var used: u32 = 0;
        const list = try selector.parseList(arena.allocator(), c.sel, .{
            .budget = .{ .used = &used, .limit = 32 },
            .level = .selectors4,
        });
        var matched: std.ArrayList([]const u8) = .empty;
        defer matched.deinit(gpa);
        for (doc, 0..) |node, i| {
            if (Lit.matches(doc, @intCast(i), list[0])) try matched.append(gpa, node.id);
        }
        testing.expectEqualDeep(c.ids, matched.items) catch |err| {
            std.debug.print("\n  {s} matched:", .{c.sel});
            for (matched.items) |id| std.debug.print(" {s}", .{id});
            std.debug.print("\n", .{});
            return err;
        };
    }

    // The ztree adapter reports no state at all, which is what a rasteriser
    // should: there is no pointer over a file being turned into a bitmap.
    // Because that answer is a constant, a rule that asked folds away.
    var t = try treeOf(gpa, "<svg xmlns=\"http://www.w3.org/2000/svg\" xml:lang=\"fr\"><a id=\"x\"/></svg>");
    defer t.deinit();
    var used: u32 = 0;
    const hover = try selector.parseList(arena.allocator(), ":hover", .{
        .budget = .{ .used = &used, .limit = 8 },
        .level = .selectors4,
    });
    try testing.expect(!Svg.matches(t.doc, t.byId("x"), hover[0]));

    // `xml:lang` is inherited down the tree the same way.
    used = 0;
    const fr = try selector.parseList(arena.allocator(), ":lang(fr)", .{
        .budget = .{ .used = &used, .limit = 8 },
        .level = .selectors4,
    });
    try testing.expect(Svg.matches(t.doc, t.byId("x"), fr[0]));
}

test "a namespace constrains the name without being part of it" {
    const gpa = testing.allocator;
    const svg = "http://www.w3.org/2000/svg";
    const html = "http://www.w3.org/1999/xhtml";

    const N = dom.Literal.Node;
    const doc: dom.Literal.Doc = &[_]N{
        .{ .name = "a", .id = "svg-a", .ns = svg },
        .{ .name = "a", .id = "html-a", .ns = html },
        .{ .name = "a", .id = "bare-a" },
        .{ .name = "b", .id = "svg-b", .ns = svg },
    };

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const bound = [_]selector.Namespaces.Binding{
        .{ .prefix = "s", .uri = svg },
        .{ .prefix = "h", .uri = html },
    };

    const cases = [_]struct {
        sel: []const u8,
        default: ?[]const u8 = null,
        ids: []const []const u8,
    }{
        // No prefix and no default: the name alone, in any namespace.
        .{ .sel = "a", .ids = &.{ "svg-a", "html-a", "bare-a" } },
        .{ .sel = "s|a", .ids = &.{"svg-a"} },
        .{ .sel = "h|a", .ids = &.{"html-a"} },
        // `*|a` says the same thing as a bare `a` with no default, and says
        // it explicitly -- which is the point of being able to write it.
        .{ .sel = "*|a", .ids = &.{ "svg-a", "html-a", "bare-a" } },
        // `|a` is the one in *no* namespace.
        .{ .sel = "|a", .ids = &.{"bare-a"} },
        .{ .sel = "s|*", .ids = &.{ "svg-a", "svg-b" } },
        .{ .sel = "*|*", .ids = &.{ "svg-a", "html-a", "bare-a", "svg-b" } },
        // With a default in force, a bare name means that namespace...
        .{ .sel = "a", .default = svg, .ids = &.{"svg-a"} },
        // ...and `*|` and `|` still override it.
        .{ .sel = "*|a", .default = svg, .ids = &.{ "svg-a", "html-a", "bare-a" } },
        .{ .sel = "|a", .default = svg, .ids = &.{"bare-a"} },
        // A default applies to `*` too, which is easy to forget.
        .{ .sel = "*", .default = svg, .ids = &.{ "svg-a", "svg-b" } },
    };

    for (cases) |c| {
        var used: u32 = 0;
        const list = try selector.parseList(arena.allocator(), c.sel, .{
            .budget = .{ .used = &used, .limit = 32 },
            .level = .selectors4,
            .namespaces = .{ .default = c.default, .bound = &bound },
        });
        var matched: std.ArrayList([]const u8) = .empty;
        defer matched.deinit(gpa);
        for (doc, 0..) |node, i| {
            if (Lit.matches(doc, @intCast(i), list[0])) try matched.append(gpa, node.id);
        }
        testing.expectEqualDeep(c.ids, matched.items) catch |err| {
            std.debug.print("\n  {s} (default {?s}) matched:", .{ c.sel, c.default });
            for (matched.items) |id| std.debug.print(" {s}", .{id});
            std.debug.print("\n", .{});
            return err;
        };
    }
}

test "`[a|=b]` is an operator and `[s|a]` is a namespace" {
    // The two spellings a `|` can begin, which nothing tells apart until the
    // token after it.
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    var used: u32 = 0;
    const op = try selector.parseList(arena.allocator(), "[lang|=en]", .{
        .budget = .{ .used = &used, .limit = 8 },
        .level = .selectors4,
    });
    const a = op[0].compounds[0].conditions[0].attribute;
    try testing.expectEqualStrings("lang", a.name);
    try testing.expectEqual(selector.AttrOp.prefix_dash, a.op);
    try testing.expectEqual(dom.Namespace.none, a.namespace);

    used = 0;
    const bound = [_]selector.Namespaces.Binding{.{ .prefix = "x", .uri = "u" }};
    const ns = try selector.parseList(arena.allocator(), "[x|lang]", .{
        .budget = .{ .used = &used, .limit = 8 },
        .level = .selectors4,
        .namespaces = .{ .bound = &bound },
    });
    const b = ns[0].compounds[0].conditions[0].attribute;
    try testing.expectEqualStrings("lang", b.name);
    try testing.expectEqual(selector.AttrOp.present, b.op);
    try testing.expectEqualStrings("u", b.namespace.uri);

    // And both at once.
    used = 0;
    const both = try selector.parseList(arena.allocator(), "[x|lang|=en]", .{
        .budget = .{ .used = &used, .limit = 8 },
        .level = .selectors4,
        .namespaces = .{ .bound = &bound },
    });
    const c = both[0].compounds[0].conditions[0].attribute;
    try testing.expectEqualStrings("u", c.namespace.uri);
    try testing.expectEqual(selector.AttrOp.prefix_dash, c.op);
    try testing.expectEqualStrings("en", c.value);
}

test "several sheets, and the reversal `!important` makes between their origins" {
    const gpa = testing.allocator;
    const N = dom.Literal.Node;

    // What a renderer that brings its own defaults looks like: a user-agent
    // sheet saying what a `p` is, an author sheet disagreeing.
    const cases = [_]struct {
        ua: []const u8,
        author: []const u8,
        style: []const u8 = "",
        want: []const u8,
        why: []const u8,
    }{
        .{
            .ua = "p{color:black}",
            .author = "p{color:red}",
            .want = "red",
            .why = "normally the author has the last word",
        },
        .{
            .ua = "p{color:black}",
            .author = "",
            .want = "black",
            .why = "and the defaults are there when nothing overrides them",
        },
        .{
            // The reversal: an important user-agent declaration is the
            // strongest thing in the cascade, not the weakest. It is how a
            // browser keeps a page from hiding its own controls.
            .ua = "p{color:black!important}",
            .author = "p{color:red!important}",
            .want = "black",
            .why = "important user-agent beats important author",
        },
        .{
            .ua = "p{color:black!important}",
            .author = "#x{color:red}",
            .want = "black",
            .why = "and beats any normal author declaration however specific",
        },
        .{
            .ua = "p{color:black}",
            .author = "p{color:red!important}",
            .want = "red",
            .why = "while a normal user-agent one loses to everything",
        },
        .{
            .ua = "p{color:black!important}",
            .author = "",
            .style = "color:green!important",
            .want = "black",
            .why = "an important `style` attribute is still author origin",
        },
        .{
            .ua = "p{color:black}",
            .author = "#x{color:red!important}",
            .style = "color:green",
            .want = "red",
            .why = "an important rule beats an ordinary `style` attribute",
        },
        .{
            .ua = "p{color:black}",
            .author = "#x{color:red}",
            .style = "color:green",
            .want = "green",
            .why = "and an ordinary one does not",
        },
    };

    for (cases) |c| {
        const doc: dom.Literal.Doc = &[_]N{
            .{ .name = "p", .id = "x", .style = c.style },
        };
        var ua = try stylesheet.parseWith(gpa, &.{c.ua}, .{ .profile = .html });
        defer ua.deinit();
        ua.origin = .user_agent;
        var author = try stylesheet.parseWith(gpa, &.{c.author}, .{ .profile = .html });
        defer author.deinit();

        const got = Lit.propertyIn(&.{ &ua, &author }, doc, 0, "color");
        testing.expectEqualStrings(c.want, got orelse "<none>") catch |err| {
            std.debug.print("\n  {s}\n", .{c.why});
            return err;
        };
    }
}

test "the five bands an SVG cascades through are the general order, restricted" {
    // `property` is `propertyIn` with one sheet, and this is the same
    // document the SVG cascade test uses -- so the five bands SVG 1.1 §6.4
    // writes out have to fall out of the general comparison rather than
    // being a special case beside it.
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    const doc: dom.Literal.Doc = &[_]N{
        .{ .name = "rect", .id = "plain", .attrs = &.{.{ .name = "fill", .value = "attr" }} },
        .{ .name = "rect", .id = "styled", .style = "fill:inline", .attrs = &.{.{ .name = "fill", .value = "attr" }} },
        .{ .name = "rect", .id = "shouted", .style = "fill:inline", .attrs = &.{.{ .name = "fill", .value = "attr" }} },
        .{ .name = "rect", .id = "insistent", .style = "fill:inline!important", .attrs = &.{.{ .name = "fill", .value = "attr" }} },
    };
    var sheet = try stylesheet.parseWith(gpa, &.{
        "#plain{fill:rule}#styled{fill:rule}#shouted{fill:rule!important}#insistent{fill:rule!important}",
    }, .{ .profile = .html });
    defer sheet.deinit();

    // A rule beats a presentation attribute; a `style` attribute beats a
    // rule; an important rule beats an ordinary `style` attribute; and an
    // important `style` attribute beats that.
    try testing.expectEqualStrings("rule", Lit.property(&sheet, doc, 0, "fill").?);
    try testing.expectEqualStrings("inline", Lit.property(&sheet, doc, 1, "fill").?);
    try testing.expectEqualStrings("rule", Lit.property(&sheet, doc, 2, "fill").?);
    try testing.expectEqualStrings("inline", Lit.property(&sheet, doc, 3, "fill").?);

    // With no sheet at all the two ends still work.
    const none: Stylesheet = .{};
    try testing.expectEqualStrings("attr", Lit.property(&none, doc, 0, "fill").?);
    try testing.expectEqualStrings("inline", Lit.property(&none, doc, 1, "fill").?);
    try testing.expectEqual(@as(?[]const u8, null), Lit.property(&none, doc, 0, "stroke"));
}

test "a later layer wins, and `!important` turns that round too" {
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    const doc: dom.Literal.Doc = &[_]N{.{ .name = "p", .id = "x" }};

    const cases = [_]struct { sheet: []const u8, want: []const u8, why: []const u8 }{
        .{
            .sheet = "@layer base{p{color:black}}@layer theme{p{color:red}}",
            .want = "red",
            .why = "a later layer wins",
        },
        .{
            // Declared order, not order of use: `theme` is named first, so
            // it is the weaker layer however the blocks are written.
            .sheet = "@layer theme, base;@layer base{p{color:black}}@layer theme{p{color:red}}",
            .want = "black",
            .why = "the declared order is what counts",
        },
        .{
            .sheet = "@layer base{p{color:black}}p{color:green}",
            .want = "green",
            .why = "unlayered is the strongest normal layer",
        },
        .{
            // The reversal. Unlayered is the *weakest* important layer, so
            // an important declaration in a layer beats an important one
            // outside every layer.
            .sheet = "@layer base{p{color:black!important}}p{color:green!important}",
            .want = "black",
            .why = "and the weakest important one",
        },
        .{
            .sheet = "@layer base{p{color:black!important}}@layer theme{p{color:red!important}}",
            .want = "black",
            .why = "an earlier layer wins when both shouted",
        },
        .{
            // A layer does not change how importance sorts against it: any
            // important declaration still beats any normal one.
            .sheet = "@layer base{p{color:black!important}}@layer theme{p{color:red}}",
            .want = "black",
            .why = "importance is compared before the layer",
        },
        .{
            // Nor does it change specificity, which is compared after it.
            .sheet = "@layer base{#x{color:black}}@layer theme{p{color:red}}",
            .want = "red",
            .why = "the layer is compared before specificity",
        },
    };

    for (cases) |c| {
        var sheet = try stylesheet.parseWith(gpa, &.{c.sheet}, .{ .profile = .html });
        defer sheet.deinit();
        const got = Lit.property(&sheet, doc, 0, "color");
        testing.expectEqualStrings(c.want, got orelse "<none>") catch |err| {
            std.debug.print("\n  {s}\n", .{c.why});
            return err;
        };
    }
}

test "a nested rule is relative to the one it is in" {
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    // <div class="a"><p id="x" class="b"/></div><span class="c"/>
    const doc: dom.Literal.Doc = &[_]N{
        .{ .name = "div", .class = "a" },
        .{ .name = "p", .id = "x", .class = "b", .parent = 0 },
    };

    const cases = [_]struct { sheet: []const u8, want: []const u8, why: []const u8 }{
        .{ .sheet = ".a { p { color: red } }", .want = "red", .why = "a descendant, with no `&` written" },
        .{ .sheet = ".a { > p { color: red } }", .want = "red", .why = "a leading combinator is relative to the parent" },
        .{ .sheet = ".a { & > p { color: red } }", .want = "red", .why = "`&` is the parent" },
        .{ .sheet = "p { &.b { color: red } }", .want = "red", .why = "`&` in the same compound" },
        .{ .sheet = "p { .a & { color: red } }", .want = "red", .why = "`&` after its own ancestor" },
        .{ .sheet = "p { .c & { color: red } }", .want = "<none>", .why = "and not when that ancestor is not there" },
        .{ .sheet = ".x, .a { p { color: red } }", .want = "red", .why = "the parent's whole list" },
        .{ .sheet = ".a { .b { #x { color: red } } }", .want = "<none>", .why = "three levels deep, each a descendant" },
        .{ .sheet = "div { p { &.b { color: red } } }", .want = "red", .why = "three levels, `&` meaning the one above" },
        .{
            // `&` is `:is()` of the parent list, so it is worth the most
            // specific selector in it -- an id here -- even though the
            // selector that matched was the class.
            .sheet = "#nope, .a { p { color: red } } div p.b { color: blue }",
            .want = "red",
            .why = "`&` is worth the most specific of the parent's list",
        },
        .{
            // CSS Nesting's `CSSNestedDeclarations`: a declaration after a
            // nested rule keeps its place in source order, so it beats the
            // nested rule of equal specificity before it rather than being
            // hoisted above it.
            .sheet = "p { color: red; & { color: green } color: blue }",
            .want = "blue",
            .why = "a declaration after a nested rule comes after it",
        },
        .{
            .sheet = "p { color: red; & { color: green } }",
            .want = "green",
            .why = "and one before it comes before",
        },
        .{
            .sheet = "p { @media screen { color: red } }",
            .want = "red",
            .why = "a nested `@media` holds the parent's declarations",
        },
        .{
            .sheet = "p { @media print { color: red } }",
            .want = "<none>",
            .why = "when it holds",
        },
        .{
            .sheet = ".a { @media screen { p { color: red } } }",
            .want = "red",
            .why = "and rules still relative to the parent",
        },
        .{
            .sheet = "p { a:hover { color: green } color: red }",
            .want = "red",
            .why = "`a:hover {` is a rule, not a declaration of `a`",
        },
        .{
            .sheet = "p { color: red; nonsense; color: blue }",
            .want = "blue",
            .why = "a word with no block is neither, and is dropped",
        },
        .{
            .sheet = "p { color: red; :is(!) { color: green } color: blue }",
            .want = "blue",
            .why = "a nested rule that cannot be read goes alone",
        },
        .{
            .sheet = "p { --x: { color: green }; color: var(--x, red) }",
            .want = "var(--x, red)",
            .why = "a custom property may hold a block",
        },
    };

    for (cases) |c| {
        var sheet = try stylesheet.parseWith(gpa, &.{c.sheet}, .{ .profile = .html, .media = .{ .type = .screen } });
        defer sheet.deinit();
        const got = Lit.property(&sheet, doc, 1, "color");
        testing.expectEqualStrings(c.want, got orelse "<none>") catch |err| {
            std.debug.print("\n  {s}: {s}\n", .{ c.why, c.sheet });
            return err;
        };
    }
}

test "nesting is refused in a drawing, and bounded in a page" {
    const gpa = testing.allocator;
    // SVG 1.1's CSS has no nesting, and a rule meant to apply that silently
    // did not is what `.svg` refuses.
    try testing.expectError(error.UnsupportedSelector, stylesheet.parse(gpa, &.{"g { rect { fill: red } }"}));
    // A declaration that merely looks odd is still a declaration there.
    var plain = try stylesheet.parse(gpa, &.{"rect { fill: red; nonsense; stroke: 1px 2px; stroke: blue }"});
    defer plain.deinit();
    try testing.expectEqual(@as(usize, 1), plain.rules.len);

    // `&` stands for the parent's whole text each time, so `& & & &` a few
    // levels down is exponential in the depth. Bounded rather than built.
    var diags_buf: [8]stylesheet.Diagnostic = undefined;
    var diags: stylesheet.Diagnostics = .{ .buf = &diags_buf };
    var deep = try stylesheet.parseWith(gpa, &.{
        \\.aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa { & & & & & & & & { & & & & & & & & { & & & & & & & & { & & & & & & & & {
        \\  color: red } } } } }
    }, .{ .profile = .html, .diagnostics = &diags });
    defer deep.deinit();
    try testing.expect(!diags.isEmpty());
}

test "nested layers, and `revert-layer` rolling back one of them" {
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    const doc: dom.Literal.Doc = &[_]N{.{ .name = "p", .id = "x", .style = "" }};
    const styled: dom.Literal.Doc = &[_]N{.{ .name = "p", .id = "x", .style = "color:revert-layer" }};
    const styled_important: dom.Literal.Doc = &[_]N{.{ .name = "p", .id = "x", .style = "color:revert-layer!important" }};

    const cases = [_]struct { ua: []const u8 = "", sheet: []const u8, doc: dom.Literal.Doc = doc, want: []const u8, why: []const u8 }{
        .{
            .sheet = "@layer a{@layer b{p{color:ab}}p{color:a}}",
            .want = "a",
            .why = "a layer's own rules come after the layers nested in it",
        },
        .{
            .sheet = "@layer a{p{color:a}}@layer a.b{p{color:ab}}",
            .want = "a",
            .why = "even when the nested one is declared afterwards",
        },
        .{
            .sheet = "@layer a{@layer b{p{color:ab}}}@layer c{p{color:c}}",
            .want = "c",
            .why = "and all of a layer comes before the next one",
        },
        .{
            .sheet = "@layer a.b{p{color:ab!important}}@layer a{p{color:a!important}}",
            .want = "ab",
            .why = "important turns the nested order round too",
        },
        .{
            .sheet = "@layer a{p{color:a}}@layer b{p{color:b}p{color:revert-layer}}",
            .want = "a",
            .why = "`revert-layer` rolls back to the layer below",
        },
        .{
            .sheet = "@layer a{p{color:a}}@layer b{p{color:b}}p{color:revert-layer}",
            .want = "b",
            .why = "from the unlayered rules, to the last layer",
        },
        .{
            .sheet = "@layer a{p{color:a}}@layer b{p{color:revert-layer}}@layer c{p{color:revert-layer}}",
            .want = "a",
            .why = "a roll-back revealing another keeps going down",
        },
        .{
            .ua = "p{color:ua}",
            .sheet = "@layer a{p{color:revert-layer}}",
            .want = "ua",
            .why = "with no layer below in the origin, the origin below",
        },
        .{
            .sheet = "@layer a{p{color:a}}@layer b{p{color:b;color:revert-layer!important}}",
            .want = "a",
            .why = "an important one leaves out its layer's normal declarations too",
        },
        .{
            .sheet = "@layer a{p{color:a}}@layer b{p{color:revert}}",
            .want = "black",
            .why = "where `revert` leaves out the whole origin",
        },
        .{
            .sheet = "@layer a{p{color:a}}p{color:unlayered}",
            .doc = styled,
            .want = "unlayered",
            .why = "in a `style` attribute it leaves out only the attribute",
        },
        .{
            .sheet = "p{color:normal}@layer a{p{color:important!important}}",
            .doc = styled_important,
            .want = "important",
            .why = "and an important one keeps the important rules below it",
        },
    };

    for (cases) |c| {
        var ua = try stylesheet.parseWith(gpa, &.{c.ua}, .{ .profile = .html });
        defer ua.deinit();
        ua.origin = .user_agent;
        var sheet = try stylesheet.parseWith(gpa, &.{c.sheet}, .{ .profile = .html });
        defer sheet.deinit();
        var scratch: computed.Winners = .init(gpa);
        defer scratch.deinit();
        var style: computed.Specified = .init(gpa);
        defer style.deinit();
        try Lit.specified(&.{ &ua, &sheet }, c.doc, 0, null, &scratch, &style);
        testing.expectEqualStrings(c.want, style.get(.color)) catch |err| {
            std.debug.print("\n  {s}: {s}\n", .{ c.why, c.sheet });
            return err;
        };
    }
}

test "`@property` registers what a custom property holds, inherits and starts as" {
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    const reg =
        \\@property --gap { syntax: "<length>"; inherits: false; initial-value: 4px; }
        \\@property --tone { syntax: "<color>"; inherits: true; initial-value: black; }
        \\@property --any { syntax: "*"; inherits: false; }
    ;
    const cases = [_]struct { sheet: []const u8, parent: []const u8 = "", child: []const u8 = "", name: []const u8, want: ?[]const u8, why: []const u8 }{
        .{ .sheet = reg, .name = "--gap", .want = "4px", .why = "nothing set it: the initial value" },
        .{ .sheet = reg, .parent = "--gap:10px", .name = "--gap", .want = "4px", .why = "one that does not inherit does not" },
        .{ .sheet = reg, .parent = "--tone:red", .name = "--tone", .want = "red", .why = "one that does, does" },
        .{ .sheet = reg, .child = "--gap:2px", .name = "--gap", .want = "2px", .why = "a value that fits is itself" },
        .{ .sheet = reg, .child = "--gap:red", .name = "--gap", .want = "4px", .why = "one that does not fit is unset: the initial value" },
        .{ .sheet = reg, .parent = "--tone:red", .child = "--tone:12px", .name = "--tone", .want = "red", .why = "or the parent's, for one that inherits" },
        .{ .sheet = reg, .child = "--c:blue;--gap:var(--c)", .name = "--gap", .want = "4px", .why = "and that is checked after substitution" },
        .{ .sheet = reg, .child = "--gap:calc(1px + 2px)", .name = "--gap", .want = "calc(1px + 2px)", .why = "a math function coming to a length fits" },
        .{ .sheet = reg, .parent = "--gap:10px", .child = "--gap:inherit", .name = "--gap", .want = "10px", .why = "`inherit` still inherits" },
        .{ .sheet = reg, .child = "--tone:initial", .name = "--tone", .want = "black", .why = "`initial` is the registered initial value" },
        .{ .sheet = reg, .name = "--any", .want = null, .why = "`*` with no initial value starts guaranteed-invalid" },
        .{ .sheet = reg, .child = "--any:{ whatever }", .name = "--any", .want = "{ whatever }", .why = "and takes anything" },
        .{
            .sheet = "@property --gap { syntax: \"<nonsense>\"; inherits: false; initial-value: 4px; }",
            .parent = "--gap:10px",
            .name = "--gap",
            .want = "10px",
            .why = "a rule that is not one registers nothing",
        },
        .{
            .sheet = "@property --gap { syntax: \"<length>\"; inherits: false; initial-value: 4px; }" ++
                "@property --gap { syntax: \"<length>\"; inherits: false; initial-value: red; }",
            .name = "--gap",
            .want = "4px",
            .why = "nor does one whose initial value does not fit, so an earlier one stands",
        },
        .{
            .sheet = "@property --gap { syntax: \"<length>\"; inherits: false; initial-value: 2em; }",
            .parent = "--gap:10px",
            .name = "--gap",
            .want = "10px",
            .why = "nor one whose initial value depends on the font",
        },
        .{
            .sheet = "@property --gap { syntax: \"<length>\"; initial-value: 4px; }",
            .parent = "--gap:10px",
            .name = "--gap",
            .want = "10px",
            .why = "nor one missing `inherits`",
        },
        // An unregistered one, for contrast: a keyword applies to it too.
        .{ .sheet = "", .parent = "--x:1", .child = "--x:initial", .name = "--x", .want = null, .why = "`initial` on an unregistered one is nothing" },
        .{ .sheet = "", .parent = "--x:1", .child = "--x:inherit", .name = "--x", .want = "1", .why = "and `inherit` its parent's" },
    };

    for (cases) |c| {
        const doc: dom.Literal.Doc = &[_]N{
            .{ .name = "div", .style = c.parent },
            .{ .name = "p", .style = c.child, .parent = 0 },
        };
        var sheet = try stylesheet.parseWith(gpa, &.{c.sheet}, .{ .profile = .html });
        defer sheet.deinit();
        var scratch: computed.Winners = .init(gpa);
        defer scratch.deinit();
        var parent: computed.Specified = .init(gpa);
        defer parent.deinit();
        try Lit.specified(&.{&sheet}, doc, 0, null, &scratch, &parent);
        var child: computed.Specified = .init(gpa);
        defer child.deinit();
        try Lit.specified(&.{&sheet}, doc, 1, &parent, &scratch, &child);
        const got = child.map().get(c.name);
        testing.expectEqualDeep(c.want, got) catch |err| {
            std.debug.print("\n  {s}: got {?s}\n", .{ c.why, got });
            return err;
        };
    }

    // It reaches ordinary properties through `var()`.
    const doc: dom.Literal.Doc = &[_]N{.{ .name = "p", .style = "margin-left:var(--gap)" }};
    var sheet = try stylesheet.parseWith(gpa, &.{reg}, .{ .profile = .html });
    defer sheet.deinit();
    var scratch: computed.Winners = .init(gpa);
    defer scratch.deinit();
    var style: computed.Specified = .init(gpa);
    defer style.deinit();
    try Lit.specified(&.{&sheet}, doc, 0, null, &scratch, &style);
    try testing.expectEqualStrings("4px", style.get(.margin_left));

    // And a drawing has no `@property`.
    try testing.expectError(error.UnsupportedAtRule, stylesheet.parse(gpa, &.{reg}));
}

test "`@scope` limits a rule to a subtree, and a nearer root wins" {
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    //   <root>
    //     <div class=card id=c1><img id=i1/><div class=content id=ct><img id=i2/></div></div>
    //     <div class=card id=c2><div class=card id=c3><img id=i3/></div></div>
    //     <img id=i4/>
    //   </root>
    const doc: dom.Literal.Doc = &[_]N{
        .{ .name = "root", .id = "root" },
        .{ .name = "div", .class = "card", .id = "c1", .parent = 0 },
        .{ .name = "img", .id = "i1", .parent = 1 },
        .{ .name = "div", .class = "content", .id = "ct", .parent = 1 },
        .{ .name = "img", .id = "i2", .parent = 3 },
        .{ .name = "div", .class = "card", .id = "c2", .parent = 0 },
        .{ .name = "div", .class = "card", .id = "c3", .parent = 5 },
        .{ .name = "img", .id = "i3", .parent = 6 },
        .{ .name = "img", .id = "i4", .parent = 0 },
    };
    const id = struct {
        fn of(d: dom.Literal.Doc, want: []const u8) u32 {
            for (d, 0..) |n, i| if (std.mem.eql(u8, n.id, want)) return @intCast(i);
            unreachable;
        }
    }.of;

    const cases = [_]struct { sheet: []const u8, colored: []const []const u8, why: []const u8 }{
        .{ .sheet = "@scope (.card) { img { color: x } }", .colored = &.{ "i1", "i2", "i3" }, .why = "below a root" },
        .{ .sheet = "@scope (.card) to (.content) { img { color: x } }", .colored = &.{ "i1", "i3" }, .why = "and not below a limit" },
        .{ .sheet = "@scope (.card) { :scope { color: x } }", .colored = &.{ "c1", "c2", "c3" }, .why = "`:scope` is the root" },
        .{ .sheet = "@scope (.card) { color: x }", .colored = &.{ "c1", "c2", "c3" }, .why = "and a declaration in the block is the root's" },
        .{ .sheet = "@scope (.card) { > img { color: x } }", .colored = &.{ "i1", "i3" }, .why = "a combinator in front is relative to the root" },
        .{ .sheet = "@scope (.card) { & img { color: x } }", .colored = &.{ "i1", "i2", "i3" }, .why = "`&` is the start selector" },
        .{ .sheet = "@scope (.card) { root img { color: x } }", .colored = &.{}, .why = "the rest of a scoped selector is below the root too" },
        .{ .sheet = "@scope (.card) { root :scope img { color: x } }", .colored = &.{ "i1", "i2", "i3" }, .why = "unless it names `:scope` itself" },
        .{ .sheet = ".card { @scope (.content) { img { color: x } } }", .colored = &.{"i2"}, .why = "a start nested in a style rule is relative to it" },
        .{ .sheet = "#c2 { @scope { img { color: x } } }", .colored = &.{"i3"}, .why = "and one with no start is rooted at what the rule selects" },
        .{ .sheet = "@scope (.card) { @scope (.content) { img { color: x } } }", .colored = &.{"i2"}, .why = "a nested scope is rooted inside the outer one" },
        .{ .sheet = "@scope { img { color: x } }", .colored = &.{}, .why = "at the top level with no start, there is no root to know" },
    };

    for (cases) |c| {
        var sheet = try stylesheet.parseWith(gpa, &.{c.sheet}, .{ .profile = .html });
        defer sheet.deinit();
        var colored: std.ArrayList([]const u8) = .empty;
        defer colored.deinit(gpa);
        for (doc, 0..) |node, i| {
            if (Lit.property(&sheet, doc, @intCast(i), "color") != null) try colored.append(gpa, node.id);
        }
        testing.expectEqualDeep(c.colored, colored.items) catch |err| {
            std.debug.print("\n  {s}: {s}\n  colored:", .{ c.why, c.sheet });
            for (colored.items) |x| std.debug.print(" {s}", .{x});
            std.debug.print("\n", .{});
            return err;
        };
    }

    // Proximity: after specificity, before source order.
    const order = [_]struct { sheet: []const u8, want: []const u8, why: []const u8 }{
        .{
            .sheet = "@scope (#c3) { img { color: near } } @scope (#c2) { img { color: far } }",
            .want = "near",
            .why = "the nearer root wins, though the other came later",
        },
        .{
            .sheet = "@scope (#c3) { img { color: near } } @scope (#c2) { div img { color: far } }",
            .want = "far",
            .why = "but specificity is compared first",
        },
        .{
            .sheet = "@scope (#c2) { img { color: scoped } } img { color: plain }",
            .want = "scoped",
            .why = "an unscoped rule is infinitely far, and the prelude adds no specificity",
        },
        .{
            .sheet = "@scope (.card) { img { color: a } } @scope (.card) { img { color: b } }",
            .want = "b",
            .why = "the same root, the same distance: source order",
        },
    };
    for (order) |c| {
        var sheet = try stylesheet.parseWith(gpa, &.{c.sheet}, .{ .profile = .html });
        defer sheet.deinit();
        testing.expectEqualStrings(c.want, Lit.property(&sheet, doc, id(doc, "i3"), "color") orelse "<none>") catch |err| {
            std.debug.print("\n  {s}: {s}\n", .{ c.why, c.sheet });
            return err;
        };
        // And the one-pass cascade agrees.
        var scratch: computed.Winners = .init(gpa);
        defer scratch.deinit();
        try Lit.winners(&.{&sheet}, doc, id(doc, "i3"), &scratch);
        try testing.expectEqualStrings(c.want, scratch.get(.color).?);
    }

    // A drawing has no `@scope`.
    try testing.expectError(error.UnsupportedAtRule, stylesheet.parse(gpa, &.{"@scope (g) { rect { fill: red } }"}));
}

test "`@container` asks the consumer which container, and reads the answer" {
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    //   <root>
    //     <main class=box w=800 name=page theme=dark>
    //       <div class=box w=300 name=card><p id=p1/></div>
    //     </main>
    //   </root>
    // A container is anything with a `w`; its name and `--theme` are
    // attributes too, so the answer is the tree's and nobody else's.
    const doc: dom.Literal.Doc = &[_]N{
        .{ .name = "root" },
        .{ .name = "main", .parent = 0, .attrs = &.{ .{ .name = "w", .value = "800" }, .{ .name = "name", .value = "page" }, .{ .name = "theme", .value = "dark" } } },
        .{ .name = "div", .parent = 1, .attrs = &.{ .{ .name = "w", .value = "300" }, .{ .name = "name", .value = "card" } } },
        .{ .name = "p", .id = "p1", .parent = 2 },
    };
    const Finder = struct {
        var entries: [1]custom.Map.Entry = undefined;
        fn find(_: ?*const anyopaque, d: dom.Literal.Doc, e: u32, name: ?[]const u8) ?media.Container {
            var walk = dom.Literal.parentElement(d, e);
            while (walk) |c| : (walk = dom.Literal.parentElement(d, c)) {
                const w = dom.Literal.attribute(d, c, .none, "w") orelse continue;
                if (name) |want| {
                    const has = dom.Literal.attribute(d, c, .none, "name") orelse continue;
                    if (!std.mem.eql(u8, has, want)) continue;
                }
                var box: media.Container = .{ .width = std.fmt.parseFloat(f64, w) catch return null };
                if (dom.Literal.attribute(d, c, .none, "theme")) |theme| {
                    entries[0] = .{ .name = "--theme", .value = theme };
                    box.custom = .{ .entries = &entries };
                }
                return box;
            }
            return null;
        }
    };
    const answer: Lit.Containers = .{ .find = Finder.find };

    const cases = [_]struct { sheet: []const u8, containers: ?Lit.Containers = answer, want: []const u8, why: []const u8 }{
        .{ .sheet = "@container (width > 200px) { p { color: wide } }", .want = "wide", .why = "the nearest container is 300px" },
        .{ .sheet = "@container (width > 400px) { p { color: wide } }", .want = "<none>", .why = "and not 400" },
        .{ .sheet = "@container page (width > 400px) { p { color: wide } }", .want = "wide", .why = "a name finds the one it names" },
        .{ .sheet = "@container nobody (width > 1px) { p { color: x } }", .want = "<none>", .why = "and none when nothing has it" },
        .{ .sheet = "@container card { p { color: named } }", .want = "named", .why = "a name alone asks only that it exists" },
        .{ .sheet = "@container (width > 900px), page (width > 700px) { p { color: either } }", .want = "either", .why = "a list holds when one does" },
        .{ .sheet = "@container (height > 1px) { p { color: x } }", .want = "<none>", .why = "an axis the container cannot answer for does not hold" },
        .{ .sheet = "@container card (width < 400px) { @container page (width > 400px) { p { color: both } } }", .want = "both", .why = "nested, both must hold" },
        .{ .sheet = "@container card (width < 400px) { @container page (width < 400px) { p { color: both } } }", .want = "<none>", .why = "and neither alone is enough" },
        .{ .sheet = "@container page style(--theme: dark) { p { color: themed } }", .want = "themed", .why = "`style()` asks about the container's custom properties" },
        .{ .sheet = "p { color: plain } @container (width > 1px) { p { color: queried } }", .want = "queried", .why = "a rule inside is an ordinary rule once it holds" },
        .{ .sheet = "p { color: plain } @container (width > 1px) { p { color: queried } }", .containers = null, .want = "plain", .why = "and with nobody to answer, no container query holds" },
    };
    for (cases) |c| {
        var sheet = try stylesheet.parseWith(gpa, &.{c.sheet}, .{ .profile = .html });
        defer sheet.deinit();
        var scratch: computed.Winners = .init(gpa);
        defer scratch.deinit();
        try Lit.winnersWith(&.{&sheet}, doc, 3, .{ .containers = c.containers }, &scratch);
        testing.expectEqualStrings(c.want, scratch.get(.color) orelse "<none>") catch |err| {
            std.debug.print("\n  {s}: {s}\n", .{ c.why, c.sheet });
            return err;
        };
    }

    // `property` has nobody to ask, so it is the no-answer case.
    var sheet = try stylesheet.parseWith(gpa, &.{"p { color: plain } @container (width > 1px) { p { color: queried } }"}, .{ .profile = .html });
    defer sheet.deinit();
    try testing.expectEqualStrings("plain", Lit.property(&sheet, doc, 3, "color").?);
    // A drawing has no `@container`.
    try testing.expectError(error.UnsupportedAtRule, stylesheet.parse(gpa, &.{"@container (width > 1px) { rect { fill: red } }"}));
}

test "a picture read as `.svg2` matches the modern selectors it accepts" {
    const gpa = testing.allocator;
    var t = try treeOf(gpa, "<svg xmlns=\"http://www.w3.org/2000/svg\" xml:lang=\"en\">" ++
        "<g id=\"g\"><rect id=\"r1\" class=\"a\"/><rect id=\"r2\"/><rect id=\"r3\" class=\"a\"/></g></svg>");
    defer t.deinit();
    var sheet = try stylesheet.parseWith(gpa, &.{
        \\@namespace svg url(http://www.w3.org/2000/svg);
        \\svg|rect:nth-child(2 of .a) { fill: second-a }
        \\g > :is(rect):not(.a) { fill: plain }
        \\@media (max-width: 500px) { rect:first-child { stroke: small } }
        \\rect:lang(en) { opacity: 0.5 }
    }, .{ .profile = .svg2, .media = .{ .width = 400, .height = 300 } });
    defer sheet.deinit();
    try testing.expectEqualStrings("second-a", Svg.property(&sheet, t.doc, t.byId("r3"), "fill").?);
    try testing.expectEqualStrings("plain", Svg.property(&sheet, t.doc, t.byId("r2"), "fill").?);
    try testing.expectEqual(@as(?[]const u8, null), Svg.property(&sheet, t.doc, t.byId("r1"), "fill"));
    try testing.expectEqualStrings("small", Svg.property(&sheet, t.doc, t.byId("r1"), "stroke").?);
    try testing.expectEqualStrings("0.5", Svg.property(&sheet, t.doc, t.byId("r2"), "opacity").?);
}

test "`attr()` reads the element's attributes, and `env()` the environment" {
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    const doc: dom.Literal.Doc = &[_]N{.{
        .name = "p",
        .attrs = &.{
            .{ .name = "data-w", .value = "120" },
            .{ .name = "data-c", .value = "rebeccapurple" },
            .{ .name = "data-bad", .value = "not a color" },
            .{ .name = "title", .value = "Hello" },
            .{ .name = "data-img", .value = "url(x.png)" },
        },
    }};
    var sheet = try stylesheet.parseWith(gpa, &.{
        \\p {
        \\  width: attr(data-w px);
        \\  color: attr(data-c type(<color>), black);
        \\  background-color: attr(data-bad type(<color>), white);
        \\  margin-top: env(safe-area-inset-top, 0px);
        \\  margin-bottom: env(nothing-here, 7px);
        \\  background-image: attr(data-img type(<image>), none);
        \\  --label: attr(title);
        \\}
        \\p::before { content: attr(title) " " var(--label) }
    }, .{ .profile = .html });
    defer sheet.deinit();

    const inset = [_]custom.Map.Entry{.{ .name = "safe-area-inset-top", .value = "44px" }};
    var scratch: computed.Winners = .init(gpa);
    defer scratch.deinit();
    var style: computed.Specified = .init(gpa);
    defer style.deinit();
    try Lit.specifiedWith(&.{&sheet}, doc, 0, .{ .environment = .{ .entries = &inset } }, null, &scratch, &style);
    try testing.expectEqualStrings("120px", style.get(.width));
    try testing.expectEqualStrings("rebeccapurple", style.get(.color));
    try testing.expectEqualStrings("white", style.get(.background_color));
    try testing.expectEqualStrings("44px", style.get(.margin_top));
    try testing.expectEqualStrings("7px", style.get(.margin_bottom));
    // A url reached through an attribute is tainted: invalid at computed-
    // value time, which for `background-image` is its initial value.
    try testing.expectEqualStrings("none", style.get(.background_image));
    try testing.expectEqualStrings("\"Hello\"", style.map().get("--label").?);

    // A pseudo-element's `attr()` is its element's attribute.
    var before: computed.Specified = .init(gpa);
    defer before.deinit();
    try Lit.specifiedFor(&.{&sheet}, doc, 0, .before, &style, &scratch, &before);
    try testing.expectEqualStrings("\"Hello\" \" \" \"Hello\"", before.get(.content));

    // Without the environment, `env()` falls back.
    var plain: computed.Specified = .init(gpa);
    defer plain.deinit();
    try Lit.specified(&.{&sheet}, doc, 0, null, &scratch, &plain);
    try testing.expectEqualStrings("0px", plain.get(.margin_top));
}

test "`revert` and `revert-layer` roll a custom property back as they do any other" {
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    const cases = [_]struct {
        ua: []const u8 = "",
        user: []const u8 = "",
        author: []const u8,
        parent: []const u8 = "",
        style: []const u8 = "",
        want: ?[]const u8,
        why: []const u8,
    }{
        .{ .ua = "p { --x: ua }", .author = "p { --x: author; --x: revert }", .want = "ua", .why = "to the origin below, not to the runner-up" },
        .{ .ua = "p { --x: ua }", .user = "p { --x: revert }", .author = "p { --x: revert }", .want = "ua", .why = "a revert revealing another keeps going down" },
        .{ .author = "p { --x: revert }", .parent = "--x: from-parent", .want = "from-parent", .why = "with nothing below it is unset, which inherits" },
        .{ .author = "p { --x: revert }", .want = null, .why = "and with nothing to inherit, is nothing" },
        .{ .author = "@layer a { p { --x: a } } @layer b { p { --x: revert-layer } }", .want = "a", .why = "`revert-layer` rolls back to the layer below" },
        .{ .author = "@layer a { p { --x: a } } p { --x: revert-layer }", .want = "a", .why = "from the unlayered rules too" },
        .{ .ua = "p { --x: ua }", .author = "@layer a { p { --x: revert-layer } }", .want = "ua", .why = "and past the origin when no layer is left" },
        .{ .author = "p { --x: rule }", .style = "--x: revert-layer", .want = "rule", .why = "in a `style` attribute it leaves out only the attribute" },
        .{ .ua = "p { --x: inherit }", .author = "p { --x: revert }", .parent = "--x: up", .want = "up", .why = "what it rolls back to may be a keyword in its turn" },
        .{ .ua = "p { --x: var(--y); --y: from-ua }", .author = "p { --x: revert; --y: from-author }", .want = "from-author", .why = "and text still to be substituted, against this element's" },
        .{ .author = "p { --a: var(--b); --b: inherit }", .parent = "--b: parent-b", .want = null, .why = "a keyword is settled before anything is substituted" },
        .{
            .author = "@property --x { syntax: '<length>'; inherits: false; initial-value: 1px } p { --x: revert }",
            .parent = "--x: 9px",
            .want = "1px",
            .why = "unset, for a registered property that does not inherit, is its initial value",
        },
        .{
            .ua = "p { --x: 3px }",
            .author = "@property --x { syntax: '<length>'; inherits: false; initial-value: 1px } p { --x: revert }",
            .want = "3px",
            .why = "and what it rolls back to is held to its syntax like anything else",
        },
    };
    for (cases) |c| {
        const doc: dom.Literal.Doc = &[_]N{
            .{ .name = "div", .style = c.parent },
            .{ .name = "p", .style = c.style, .parent = 0 },
        };
        var ua = try stylesheet.parseWith(gpa, &.{c.ua}, .{ .profile = .html });
        defer ua.deinit();
        ua.origin = .user_agent;
        var user = try stylesheet.parseWith(gpa, &.{c.user}, .{ .profile = .html });
        defer user.deinit();
        user.origin = .user;
        var author = try stylesheet.parseWith(gpa, &.{c.author}, .{ .profile = .html });
        defer author.deinit();
        const sheets = [_]*const Stylesheet{ &ua, &user, &author };

        var scratch: computed.Winners = .init(gpa);
        defer scratch.deinit();
        var up: computed.Specified = .init(gpa);
        defer up.deinit();
        try Lit.specified(&sheets, doc, 0, null, &scratch, &up);
        var style: computed.Specified = .init(gpa);
        defer style.deinit();
        try Lit.specified(&sheets, doc, 1, &up, &scratch, &style);
        testing.expectEqualDeep(c.want, style.map().get("--x")) catch |err| {
            std.debug.print("\n  {s}: got {?s}\n", .{ c.why, style.map().get("--x") });
            return err;
        };
    }

    // The last case, the other way round: `--a` reads `--b` after `--b` has
    // inherited, not the word `inherit`.
    const doc: dom.Literal.Doc = &[_]N{
        .{ .name = "div", .style = "--b: parent-b" },
        .{ .name = "p", .parent = 0 },
    };
    var sheet = try stylesheet.parseWith(gpa, &.{"p { --a: var(--b); --b: inherit }"}, .{ .profile = .html });
    defer sheet.deinit();
    var scratch: computed.Winners = .init(gpa);
    defer scratch.deinit();
    var up: computed.Specified = .init(gpa);
    defer up.deinit();
    try Lit.specified(&.{&sheet}, doc, 0, null, &scratch, &up);
    var style: computed.Specified = .init(gpa);
    defer style.deinit();
    try Lit.specified(&.{&sheet}, doc, 1, &up, &scratch, &style);
    try testing.expectEqualStrings("parent-b", style.map().get("--a").?);
}

test "a registered custom property inherits the value it computed to" {
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    const doc: dom.Literal.Doc = &[_]N{
        .{ .name = "div", .style = "font-size: 10px; --gap: 2em; --plain: 2em; --tone: hsl(120 100% 50%); --turn: 0.5turn" },
        .{ .name = "p", .style = "font-size: 20px; margin-left: var(--gap); margin-right: var(--plain)", .parent = 0 },
    };
    var sheet = try stylesheet.parseWith(gpa, &.{
        \\@property --gap { syntax: "<length>"; inherits: true; initial-value: 0px }
        \\@property --tone { syntax: "<color>"; inherits: true; initial-value: black }
        \\@property --turn { syntax: "<angle>"; inherits: true; initial-value: 0deg }
        \\@property --wide { syntax: "<length>"; inherits: false; initial-value: 1in }
    }, .{ .profile = .html });
    defer sheet.deinit();

    var scratch: computed.Winners = .init(gpa);
    defer scratch.deinit();
    var up_style: computed.Specified = .init(gpa);
    defer up_style.deinit();
    try Lit.specified(&.{&sheet}, doc, 0, null, &scratch, &up_style);
    const up = try computed.compute(&up_style, null, .{});
    // On the element that declared it, computed against its own font.
    try testing.expectEqualStrings("20px", up_style.map().get("--gap").?);
    try testing.expectEqualStrings("rgb(0, 255, 0)", up_style.map().get("--tone").?);
    try testing.expectEqualStrings("180deg", up_style.map().get("--turn").?);
    // An initial value is computed too.
    try testing.expectEqualStrings("96px", up_style.map().get("--wide").?);
    // And an unregistered one is text, as it always was.
    try testing.expectEqualStrings("2em", up_style.map().get("--plain").?);

    var style: computed.Specified = .init(gpa);
    defer style.deinit();
    try Lit.specified(&.{&sheet}, doc, 1, &up_style, &scratch, &style);
    _ = try computed.compute(&style, &up, .{});
    // The child inherits the parent's twenty pixels, not the parent's `2em`
    // measured against its own twenty-pixel font.
    try testing.expectEqualStrings("20px", style.map().get("--gap").?);
    try testing.expectEqualStrings("20px", style.get(.margin_left));
    // Where the unregistered one is measured again, which is what
    // registering a property is for.
    try testing.expectEqualStrings("2em", style.get(.margin_right));
}

test "an attribute's text cannot reach a url through a custom property" {
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    const doc: dom.Literal.Doc = &[_]N{
        .{ .name = "div", .attrs = &.{.{ .name = "data-img", .value = "evil.png" }} },
        .{ .name = "p", .parent = 0 },
    };
    var sheet = try stylesheet.parseWith(gpa, &.{
        \\div { --img: attr(data-img); --relay: var(--img); --clean: "fine.png";
        \\      background-image: image-set(var(--relay)); list-style-image: image-set(var(--clean));
        \\      content: var(--img) }
        \\p { background-image: image-set(var(--relay)); --img: inherit; list-style-image: image-set(var(--img)) }
    }, .{ .profile = .html });
    defer sheet.deinit();

    var scratch: computed.Winners = .init(gpa);
    defer scratch.deinit();
    var up: computed.Specified = .init(gpa);
    defer up.deinit();
    try Lit.specified(&.{&sheet}, doc, 0, null, &scratch, &up);
    // Through one custom property and on through another, it is still the
    // attribute's, and an image cannot be made of it: invalid at computed-
    // value time, which is `none`.
    try testing.expectEqualStrings("none", up.get(.background_image));
    try testing.expect(up.map().find("--relay").?.tainted);
    // The same text written by the sheet is the sheet's.
    try testing.expectEqualStrings("image-set(\"fine.png\")", up.get(.list_style_image));
    try testing.expect(!up.map().find("--clean").?.tainted);
    // Where no url is made, an attribute's text is as good as any.
    try testing.expectEqualStrings("\"evil.png\"", up.get(.content));

    // Inherited, it is as tainted as it was on the parent -- and taken with
    // `inherit`, too.
    var style: computed.Specified = .init(gpa);
    defer style.deinit();
    try Lit.specified(&.{&sheet}, doc, 1, &up, &scratch, &style);
    try testing.expectEqualStrings("none", style.get(.background_image));
    try testing.expect(style.map().find("--relay").?.tainted);
    try testing.expect(style.map().find("--img").?.tainted);
    // Invalid at computed-value time is `unset`, and `list-style-image`
    // inherits: the parent's clean image, not the attribute's.
    try testing.expectEqualStrings("image-set(\"fine.png\")", style.get(.list_style_image));
}

test "a part is asked what it is doing, and its element what the element is" {
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    const doc: dom.Literal.Doc = &[_]N{.{ .name = "p", .class = "a", .state = .{ .focus = true } }};
    var sheet = try stylesheet.parseWith(gpa, &.{
        \\p::before { color: plain }
        \\p::before:hover { color: hovered }
        \\p:focus::before:not(:hover) { outline-color: focused-not-hovered }
        \\p::before:is(:active, :focus) { background-color: busy }
    }, .{ .profile = .html });
    defer sheet.deinit();
    var scratch: computed.Winners = .init(gpa);
    defer scratch.deinit();

    // Nothing said about the part: it is doing nothing.
    try Lit.winnersFor(&.{&sheet}, doc, 0, .before, &scratch);
    try testing.expectEqualStrings("plain", scratch.get(.color).?);
    // The element's own `:focus` is the element's, and the part is not
    // hovered.
    try testing.expectEqualStrings("focused-not-hovered", scratch.get(.outline_color).?);
    try testing.expectEqual(@as(?[]const u8, null), scratch.get(.background_color));

    // Hovered, and then active.
    try Lit.winnersWith(&.{&sheet}, doc, 0, .{ .pseudo = .before, .part_state = .{ .hover = true } }, &scratch);
    try testing.expectEqualStrings("hovered", scratch.get(.color).?);
    try testing.expectEqual(@as(?[]const u8, null), scratch.get(.outline_color));
    try Lit.winnersWith(&.{&sheet}, doc, 0, .{ .pseudo = .before, .part_state = .{ .active = true } }, &scratch);
    try testing.expectEqualStrings("busy", scratch.get(.background_color).?);
}

test "a pseudo-element of a pseudo-element, in a tree and across one" {
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    //   <x-card>
    //     <li slot=>                    <- light DOM, in the slot
    //     #shadow-root
    //       <span part=label/>
    //       <slot/>
    const doc: dom.Literal.Doc = &[_]N{
        .{ .name = "x-card" },
        .{ .name = "li", .parent = 0, .slot = 3, .state = .{ .hover = true } },
        .{ .name = "span", .shadow_host = 0, .attrs = &.{.{ .name = "part", .value = "label" }} },
        .{ .name = "slot", .shadow_host = 0 },
    };
    var page = try stylesheet.parseWith(gpa, &.{
        \\li::before { color: before }
        \\li::before::marker { color: marker }
        \\li::before:hover::marker { background-color: hovered-before }
        \\li::marker { opacity: own-marker }
        \\x-card::part(label)::before { color: part-before }
        \\x-card::part(label):hover::before { outline-color: hovered-part }
        \\x-card::part(label)::first-letter::prefix { color: prefix }
    }, .{ .profile = .html });
    defer page.deinit();
    var shadow = try stylesheet.parseWith(gpa, &.{
        \\::slotted(li)::marker { color: slotted-marker }
        \\::slotted(li:hover)::marker { stroke: hovered-li }
        \\::slotted(li):hover::marker { fill: hovered-slotted }
        \\::slotted(li) { color: slotted }
    }, .{ .profile = .html });
    defer shadow.deinit();
    const contexts = [_]Lit.Context{
        .{ .sheets = &.{&page} },
        .{ .sheets = &.{&shadow}, .host = 0 },
    };
    var w: computed.Winners = .init(gpa);
    defer w.deinit();
    const get = struct {
        fn of(x: *const computed.Winners, id: properties.Id) []const u8 {
            return x.get(id) orelse "<none>";
        }
    }.of;

    // `::before` is asked for alone, and `::before::marker` as a marker
    // within a `::before`: neither is the other, and `li::marker` is
    // neither.
    try Lit.winnersIn(&contexts, doc, 1, .{ .pseudo = .before }, &w);
    try testing.expectEqualStrings("before", get(&w, .color));
    const in_before: []const Lit.Within = &.{.{ .pseudo = .before }};
    try Lit.winnersIn(&contexts, doc, 1, .{ .pseudo = .marker, .within = in_before }, &w);
    try testing.expectEqualStrings("marker", get(&w, .color));
    try testing.expectEqualStrings("<none>", get(&w, .background_color));
    try testing.expectEqualStrings("<none>", get(&w, .opacity));
    // The `::before` is asked what it is doing, not the marker.
    try Lit.winnersIn(&contexts, doc, 1, .{ .pseudo = .marker, .within = &.{.{ .pseudo = .before, .state = .{ .hover = true } }} }, &w);
    try testing.expectEqualStrings("hovered-before", get(&w, .background_color));
    try Lit.winnersIn(&contexts, doc, 1, .{ .pseudo = .marker, .part_state = .{ .hover = true }, .within = in_before }, &w);
    try testing.expectEqualStrings("<none>", get(&w, .background_color));

    // The slotted element's marker, reached through the slot; its state is
    // the element's own, written inside the argument or after it.
    try Lit.winnersIn(&contexts, doc, 1, .{ .pseudo = .marker }, &w);
    try testing.expectEqualStrings("slotted-marker", get(&w, .color));
    try testing.expectEqualStrings("hovered-li", get(&w, .stroke));
    try testing.expectEqualStrings("hovered-slotted", get(&w, .fill));
    try testing.expectEqualStrings("own-marker", get(&w, .opacity));
    // And `::slotted(li)` alone is the element's, not its marker's.
    try Lit.winnersIn(&contexts, doc, 1, .{}, &w);
    try testing.expectEqualStrings("slotted", get(&w, .color));

    // The part's `::before`, which the part's own style does not see.
    try Lit.winnersIn(&contexts, doc, 2, .{ .pseudo = .before }, &w);
    try testing.expectEqualStrings("part-before", get(&w, .color));
    try testing.expectEqualStrings("<none>", get(&w, .outline_color));
    try Lit.winnersIn(&contexts, doc, 2, .{}, &w);
    try testing.expectEqualStrings("<none>", get(&w, .color));
    // Three deep: a part, its first letter, and that letter's punctuation.
    try Lit.winnersIn(&contexts, doc, 2, .{ .pseudo = .prefix, .within = &.{.{ .pseudo = .first_letter }} }, &w);
    try testing.expectEqualStrings("prefix", get(&w, .color));
}

test "a highlight inherits from the one above it, and names which it is" {
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    // <p><em/></p>, CSS Pseudo-Elements 4 §3.5's own example.
    const doc: dom.Literal.Doc = &[_]N{
        .{ .name = "p" },
        .{ .name = "em", .parent = 0 },
    };
    var sheet = try stylesheet.parseWith(gpa, &.{
        \\p { font-size: 20px; --tone: teal }
        \\p::selection { color: yellow; background-color: green; font-size: 99px }
        \\p > em::selection { color: orange }
        \\::highlight(hit) { background-color: var(--tone) }
        \\::highlight(other) { color: wrong }
    }, .{ .profile = .html });
    defer sheet.deinit();
    const trees: []const Lit.Context = &.{.{ .sheets = &.{&sheet} }};
    var scratch: computed.Winners = .init(gpa);
    defer scratch.deinit();

    var p: computed.Specified = .init(gpa);
    defer p.deinit();
    try Lit.specified(&.{&sheet}, doc, 0, null, &scratch, &p);
    var em: computed.Specified = .init(gpa);
    defer em.deinit();
    try Lit.specified(&.{&sheet}, doc, 1, &p, &scratch, &em);

    var p_sel: computed.Specified = .init(gpa);
    defer p_sel.deinit();
    try Lit.specifiedHighlight(trees, doc, 0, .{ .pseudo = .selection }, &p, null, &scratch, &p_sel);
    try testing.expectEqualStrings("yellow", p_sel.get(.color));
    // Not a property a highlight has: the text keeps the size it was laid
    // out at.
    try testing.expectEqualStrings("20px", p_sel.get(.font_size));

    var em_sel: computed.Specified = .init(gpa);
    defer em_sel.deinit();
    try Lit.specifiedHighlight(trees, doc, 1, .{ .pseudo = .selection }, &em, &p_sel, &scratch, &em_sel);
    try testing.expectEqualStrings("orange", em_sel.get(.color));
    // `background-color` is not an inherited property, and the `em`'s
    // selection takes the `p`'s anyway.
    try testing.expectEqualStrings("green", em_sel.get(.background_color));

    // A custom highlight is asked by its name, and reads its element's
    // variables.
    var em_hit: computed.Specified = .init(gpa);
    defer em_hit.deinit();
    try Lit.specifiedHighlight(trees, doc, 1, .{ .pseudo = .highlight, .highlight = "hit" }, &em, null, &scratch, &em_hit);
    try testing.expectEqualStrings("teal", em_hit.get(.background_color));
    // At the root of its highlights, nothing said `color`, and the text
    // keeps its own.
    try testing.expectEqualStrings("currentcolor", em_hit.get(.color));

    try Lit.winnersWith(&.{&sheet}, doc, 1, .{ .pseudo = .highlight, .highlight = "nobody" }, &scratch);
    try testing.expectEqual(@as(?[]const u8, null), scratch.get(.color));
    try testing.expectEqual(@as(?[]const u8, null), scratch.get(.background_color));
}

test "a shadow tree's sheet styles its tree, its host, its slots' elements and its parts" {
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    //   <html>
    //     <x-card id=card class=dark>           <- the host
    //       <p id=light slot=>                   <- light DOM, in the slot
    //       #shadow-root
    //         <div id=wrap>
    //           <span id=label part="label title"><em id=inner/></span>
    //           <slot id=slot/>
    const doc: dom.Literal.Doc = &[_]N{
        .{ .name = "html", .id = "html" },
        .{ .name = "x-card", .id = "card", .class = "dark", .parent = 0 },
        .{ .name = "p", .id = "light", .parent = 1, .slot = 5 },
        .{ .name = "div", .id = "wrap", .shadow_host = 1 },
        .{ .name = "span", .id = "label", .parent = 3, .attrs = &.{.{ .name = "part", .value = "label title" }} },
        .{ .name = "slot", .id = "slot", .parent = 3 },
        .{ .name = "em", .id = "inner", .parent = 4 },
    };
    var page = try stylesheet.parseWith(gpa, &.{
        \\x-card { color: page-host; border-left-color: outer !important }
        \\x-card::part(label) { color: from-page }
        \\x-card::part(label nope) { outline-color: needs-both }
        \\span { fill: leaked }
        \\p { background-color: page-p }
    }, .{ .profile = .html });
    defer page.deinit();
    var shadow = try stylesheet.parseWith(gpa, &.{
        \\:host { color: host-default; background-color: host-bg; border-left-color: inner !important }
        \\:host(.dark) { outline-color: dark }
        \\:host-context(html) { border-top-color: ctx }
        \\x-card { fill: host-by-name }
        \\span { color: shadow-span; background-color: shadow-bg }
        \\:host > div { fill: child-of-host }
        \\div span { stroke: descendant }
        \\slot::slotted(p) { color: slotted; background-color: slotted-bg }
        \\p { stroke: shadow-p }
    }, .{ .profile = .html });
    defer shadow.deinit();

    const contexts = [_]Lit.Context{
        .{ .sheets = &.{&page} },
        .{ .sheets = &.{&shadow}, .host = 1 },
    };
    var scratch: computed.Winners = .init(gpa);
    defer scratch.deinit();
    const get = struct {
        fn of(w: *const computed.Winners, id: properties.Id) []const u8 {
            return w.get(id) orelse "<none>";
        }
    }.of;

    // The host: the page's rule beats the shadow tree's `:host`, which is
    // a default; the tree's important one beats the page's important one.
    try Lit.winnersIn(&contexts, doc, 1, .{}, &scratch);
    try testing.expectEqualStrings("page-host", get(&scratch, .color));
    try testing.expectEqualStrings("host-bg", get(&scratch, .background_color));
    try testing.expectEqualStrings("dark", get(&scratch, .outline_color));
    try testing.expectEqualStrings("ctx", get(&scratch, .border_top_color));
    try testing.expectEqualStrings("inner", get(&scratch, .border_left_color));
    // From inside, the host is featureless: its name is nothing to match.
    try testing.expectEqualStrings("<none>", get(&scratch, .fill));

    // The part: the page's `::part()` beats the tree's own rule for it,
    // which still says everything the page did not.
    try Lit.winnersIn(&contexts, doc, 4, .{}, &scratch);
    try testing.expectEqualStrings("from-page", get(&scratch, .color));
    try testing.expectEqualStrings("shadow-bg", get(&scratch, .background_color));
    try testing.expectEqualStrings("descendant", get(&scratch, .stroke));
    // Every name `::part()` gives has to be there.
    try testing.expectEqualStrings("<none>", get(&scratch, .outline_color));
    // And the page's own `span` does not reach into the tree.
    try testing.expectEqualStrings("<none>", get(&scratch, .fill));

    // The top of the tree sees the host as its parent.
    try Lit.winnersIn(&contexts, doc, 3, .{}, &scratch);
    try testing.expectEqualStrings("child-of-host", get(&scratch, .fill));

    // The light child in the slot: the page's rule beats `::slotted()`,
    // which says what the page did not; the tree's own `p` is not for it.
    try Lit.winnersIn(&contexts, doc, 2, .{}, &scratch);
    try testing.expectEqualStrings("slotted", get(&scratch, .color));
    try testing.expectEqualStrings("page-p", get(&scratch, .background_color));
    try testing.expectEqualStrings("<none>", get(&scratch, .stroke));

    // Given the page's sheet alone, as `winners` is, none of it happens.
    try Lit.winners(&.{&page}, doc, 1, &scratch);
    try testing.expectEqualStrings("page-host", get(&scratch, .color));
    try testing.expectEqualStrings("<none>", get(&scratch, .background_color));
}

test "geometry is not a presentation attribute, however much it looks like one" {
    const gpa = testing.allocator;
    var t = try treeOf(gpa, "<svg xmlns=\"http://www.w3.org/2000/svg\">" ++
        "<rect id=\"r\" width=\"16\" height=\"16\" fill=\"red\"/></svg>");
    defer t.deinit();
    const none: Stylesheet = .{};
    const r = t.byId("r");

    // `fill` is a presentation attribute and reaches the cascade.
    try testing.expectEqualStrings("red", Svg.property(&none, t.doc, r, "fill").?);

    // `width` is a CSS property *and* an SVG geometry attribute, and those
    // are not the same thing: `width="16"` sets the rectangle's geometry,
    // where `style="width:16"` would set a property that means nothing to a
    // `<rect>` in SVG 1.1. Nothing but the list can tell them apart, which
    // is why the list exists -- before it, this returned "16".
    try testing.expectEqual(@as(?[]const u8, null), Svg.property(&none, t.doc, r, "width"));
    try testing.expectEqual(@as(?[]const u8, null), Svg.property(&none, t.doc, r, "height"));

    // A rule may still set one, because a rule is a declaration rather than
    // an attribute -- the list bounds what an *attribute* may say.
    var sheet = try stylesheet.parseWith(gpa, &.{"rect{width:100}"}, .{ .profile = .html });
    defer sheet.deinit();
    try testing.expectEqualStrings("100", Svg.property(&sheet, t.doc, r, "width").?);
}

test "SVG 2's presentation attributes reach the cascade as attributes" {
    // `paint-order` and `vector-effect` joined the list in SVG 2 §6.6, and
    // `transform-origin` in CSS Transforms 1 §7.1. A renderer that
    // implements one reads it from the attribute as readily as from `style`.
    const gpa = testing.allocator;
    var t = try treeOf(gpa, "<svg xmlns=\"http://www.w3.org/2000/svg\">" ++
        "<rect id=\"r\" paint-order=\"stroke\" vector-effect=\"non-scaling-stroke\"" ++
        " transform-origin=\"center\" marker=\"url(#m)\" mix-blend-mode=\"multiply\"" ++
        " isolation=\"isolate\"/></svg>");
    defer t.deinit();
    const none: Stylesheet = .{};
    const r = t.byId("r");

    try testing.expectEqualStrings("stroke", Svg.property(&none, t.doc, r, "paint-order").?);
    try testing.expectEqualStrings("non-scaling-stroke", Svg.property(&none, t.doc, r, "vector-effect").?);
    try testing.expectEqualStrings("center", Svg.property(&none, t.doc, r, "transform-origin").?);

    // No specification makes these two attributes, and resvg reads them as
    // attributes anyway, so this does too.
    try testing.expectEqualStrings("multiply", Svg.property(&none, t.doc, r, "mix-blend-mode").?);
    try testing.expectEqualStrings("isolate", Svg.property(&none, t.doc, r, "isolation").?);

    // The `marker` shorthand is not an attribute: SVG 2 lists only its
    // three longhands.
    try testing.expectEqual(@as(?[]const u8, null), Svg.property(&none, t.doc, r, "marker"));
}

test "one pass says what a hundred and fifty questions would" {
    // The strongest thing that can be said about `winners`: over a sheet of
    // longhands only -- where the two are answering the same question --
    // every property it reports must be what `propertyIn` reports, and
    // every property it is silent about must be one `propertyIn` is silent
    // about too. Run over the whole enum rather than a chosen few, so a
    // band handled differently by one of them has nowhere to hide.
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    const doc: dom.Literal.Doc = &[_]N{
        .{
            .name = "rect",
            .id = "x",
            .class = "hot",
            .style = "stroke:inline;fill:inline!important",
            .attrs = &.{ .{ .name = "fill", .value = "attr" }, .{ .name = "opacity", .value = "0.5" } },
        },
        .{ .name = "circle", .parent = 0 },
    };

    var ua = try stylesheet.parseWith(gpa, &.{"rect{color:ua;stroke-width:9}"}, .{ .profile = .html });
    defer ua.deinit();
    ua.origin = .user_agent;
    var author = try stylesheet.parseWith(gpa, &.{
        "rect{color:low;stroke:sheet}.hot{color:high}#x{fill:never!important}circle{color:kid}",
    }, .{ .profile = .html });
    defer author.deinit();
    const sheets: []const *const Stylesheet = &.{ &ua, &author };

    var w: computed.Winners = .init(gpa);
    defer w.deinit();

    for (0..doc.len) |i| {
        const e: u32 = @intCast(i);
        try Lit.winners(sheets, doc, e, &w);
        for (0..properties.count) |p| {
            const id: properties.Id = @fromBackingInt(@intCast(p));
            const name = properties.name(id);
            const one = Lit.propertyIn(sheets, doc, e, name);
            const many = w.get(id);
            testing.expectEqualDeep(one, many) catch |err| {
                std.debug.print("\n  disagreed about `{s}` on element {d}\n", .{ name, e });
                return err;
            };
        }
    }

    // And it did not merely agree by finding nothing.
    try Lit.winners(sheets, doc, 0, &w);
    try testing.expectEqualStrings("high", w.get(.color).?);
    try testing.expectEqualStrings("inline", w.get(.fill).?);
    try testing.expectEqualStrings("inline", w.get(.stroke).?);
    try testing.expectEqualStrings("9", w.get(.stroke_width).?);
    try testing.expectEqualStrings("0.5", w.get(.opacity).?);
}

test "a shorthand arrives as the longhands it sets" {
    // `propertyIn` cannot answer this at all: `margin-left` is not written
    // anywhere in the sheet, and asking for it by name finds nothing. That
    // difference is most of why this exists.
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    const doc: dom.Literal.Doc = &[_]N{.{ .name = "p", .id = "x" }};

    var sheet = try stylesheet.parseWith(gpa, &.{
        "p{margin:0 auto;border-top:1px solid red}",
    }, .{ .profile = .html });
    defer sheet.deinit();
    const sheets: []const *const Stylesheet = &.{&sheet};

    var w: computed.Winners = .init(gpa);
    defer w.deinit();
    try Lit.winners(sheets, doc, 0, &w);

    try testing.expectEqualStrings("0", w.get(.margin_top).?);
    try testing.expectEqualStrings("auto", w.get(.margin_right).?);
    try testing.expectEqualStrings("0", w.get(.margin_bottom).?);
    try testing.expectEqualStrings("auto", w.get(.margin_left).?);
    try testing.expectEqualStrings("1px", w.get(.border_top_width).?);
    try testing.expectEqualStrings("solid", w.get(.border_top_style).?);
    try testing.expectEqualStrings("red", w.get(.border_top_color).?);

    // A shorthand is never a winner itself: it set longhands and is gone.
    try testing.expectEqual(@as(?[]const u8, null), w.get(.margin));
    try testing.expectEqual(@as(?[]const u8, null), w.get(.border_top));
    // And a side the shorthand did not name is still nobody's.
    try testing.expectEqual(@as(?[]const u8, null), w.get(.border_left_width));

    // A longhand written after a shorthand beats the part of it they share,
    // which is the declaration order inside one block doing its work
    // through an expansion rather than around it.
    var later = try stylesheet.parseWith(gpa, &.{"p{margin:0;margin-left:5px}"}, .{ .profile = .html });
    defer later.deinit();
    try Lit.winners(&.{&later}, doc, 0, &w);
    try testing.expectEqualStrings("0", w.get(.margin_top).?);
    try testing.expectEqualStrings("5px", w.get(.margin_left).?);
}

test "a shorthand beats a longhand `property` cannot see it beat" {
    // The one place the two cascades give different answers on purpose.
    // `margin-top` set by `margin: 2px` is not written in the sheet under
    // that name, so asking for it by name finds the literal declaration the
    // shorthand beat. One pass sees both and picks the stronger; a question
    // about one name can only see the ones spelling it.
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    const doc: dom.Literal.Doc = &[_]N{.{ .name = "rect", .id = "x" }};

    var sheet = try stylesheet.parseWith(gpa, &.{
        "rect{margin-top:1px}#x{margin:2px}",
    }, .{ .profile = .html });
    defer sheet.deinit();

    var w: computed.Winners = .init(gpa);
    defer w.deinit();
    try Lit.winners(&.{&sheet}, doc, 0, &w);

    try testing.expectEqualStrings("2px", w.get(.margin_top).?);
    try testing.expectEqual(properties.Id.margin, w.won(.margin_top).?.from);
    try testing.expectEqualStrings("1px", Lit.property(&sheet, doc, 0, "margin-top").?);

    // Turn the specificity round and they agree again, because the literal
    // declaration is then the winner either way.
    var other = try stylesheet.parseWith(gpa, &.{
        "rect{margin:2px}#x{margin-top:1px}",
    }, .{ .profile = .html });
    defer other.deinit();
    try Lit.winners(&.{&other}, doc, 0, &w);
    try testing.expectEqualStrings("1px", w.get(.margin_top).?);
    try testing.expectEqual(properties.Id.margin_top, w.won(.margin_top).?.from);
    try testing.expectEqualStrings("1px", Lit.property(&other, doc, 0, "margin-top").?);
}

test "a name is read the way `find` reads one, case and escapes alike" {
    // `properties.byName` folds case, because the table is CSS's table.
    // `find` does not, because resvg does not, and a renderer built on this
    // depends on that. So the fold is undone before the table is trusted --
    // the fuzzer found the two disagreeing about `filL:red` beside a
    // `fill="blue"` attribute, where one cascade saw a declaration and the
    // other saw an unknown name.
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    const doc: dom.Literal.Doc = &[_]N{
        .{ .name = "rect", .style = "filL:red", .attrs = &.{.{ .name = "fill", .value = "blue" }} },
        // `\66 ill` is `fill`, spelled the long way, and both must read it.
        .{ .name = "rect", .style = "\\66 ill:green" },
        .{ .name = "rect", .style = "FILL:red" },
    };
    const none: Stylesheet = .{};

    var w: computed.Winners = .init(gpa);
    defer w.deinit();

    try Lit.winners(&.{&none}, doc, 0, &w);
    try testing.expectEqualStrings("blue", w.get(.fill).?);
    try testing.expectEqualStrings("blue", Lit.property(&none, doc, 0, "fill").?);

    try Lit.winners(&.{&none}, doc, 1, &w);
    try testing.expectEqualStrings("green", w.get(.fill).?);
    try testing.expectEqualStrings("green", Lit.property(&none, doc, 1, "fill").?);

    try Lit.winners(&.{&none}, doc, 2, &w);
    try testing.expectEqual(@as(?[]const u8, null), w.get(.fill));
    try testing.expectEqual(@as(?[]const u8, null), Lit.property(&none, doc, 2, "fill"));
}

test "a longhand is not validated on its way through the cascade" {
    // CSS would drop `margin-left: 2p*` at parse time and let the earlier
    // shorthand stand, and that is the answer a browser gives. This library
    // hands values back as they were written and always has -- `property`
    // does, so this does, because a consumer asking the two of them and
    // getting different answers is the worse failure. The fuzzer found the
    // disagreement; what fixed it was making the permissive one the rule.
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    const doc: dom.Literal.Doc = &[_]N{.{ .name = "rect" }};

    var sheet = try stylesheet.parseWith(gpa, &.{
        "rect{margin:1px}rect{margin-left:2p*}",
    }, .{ .profile = .html });
    defer sheet.deinit();

    var w: computed.Winners = .init(gpa);
    defer w.deinit();
    try Lit.winners(&.{&sheet}, doc, 0, &w);

    try testing.expectEqualStrings("2p*", w.get(.margin_left).?);
    try testing.expectEqualStrings("1px", w.get(.margin_top).?);
    try testing.expectEqualStrings("2p*", Lit.property(&sheet, doc, 0, "margin-left").?);

    // A *shorthand* nothing can read is the one place the two must differ,
    // because there is no longhand to hand the unreadable text back as.
    var bad = try stylesheet.parseWith(gpa, &.{"rect{margin:2p*}"}, .{ .profile = .html });
    defer bad.deinit();
    try Lit.winners(&.{&bad}, doc, 0, &w);
    try testing.expectEqual(@as(?[]const u8, null), w.get(.margin_top));
    try testing.expectEqualStrings("2p*", Lit.property(&bad, doc, 0, "margin").?);
}

test "a shorthand holding `var()` reaches every longhand it could set" {
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    const doc: dom.Literal.Doc = &[_]N{.{ .name = "p" }};

    var sheet = try stylesheet.parseWith(gpa, &.{"p{--gap:4px;margin:var(--gap)}"}, .{ .profile = .html });
    defer sheet.deinit();

    var w: computed.Winners = .init(gpa);
    defer w.deinit();
    try Lit.winners(&.{&sheet}, doc, 0, &w);

    // Which longhands `margin` sets cannot be known until substitution, so
    // all four hold the shorthand's text and say where it came from.
    for ([_]properties.Id{ .margin_top, .margin_right, .margin_bottom, .margin_left }) |id| {
        const won = w.won(id).?;
        try testing.expectEqualStrings("var(--gap)", won.match.value);
        try testing.expectEqual(properties.Id.margin, won.pendingShorthand().?);
    }
    // The shorthand's own slot stays empty, as every shorthand's does.
    try testing.expectEqual(@as(?[]const u8, null), w.get(.margin));

    // And the custom property it needs came back in a form the substituter
    // takes, so the caller has everything to finish the job: substitute the
    // text, expand it as the shorthand it was, and take this longhand out.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try custom.substitute(gpa, w.get(.margin_left).?, w.map(), &out);
    try testing.expectEqualStrings("4px", out.items);

    var buf: [properties.shorthand.max_longhands]properties.Set = undefined;
    const list = properties.expand(.margin, out.items, &buf).set;
    for (list) |one| {
        if (one.id == .margin_left) try testing.expectEqualStrings("4px", one.value);
    }
}

test "a shorthand that can be expanded replaces one that could not" {
    // The first shape of this put the unsubstituted text in the shorthand's
    // own slot, which left two winners for one property: a later
    // `margin: 0 auto` filled the four longhands and never touched
    // `margin`, so the array said `var(--a)` and `auto` at the same time.
    // The fuzzer found it by running `property` beside this and comparing.
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    const doc: dom.Literal.Doc = &[_]N{.{ .name = "rect", .style = "margin:0 auto" }};

    var sheet = try stylesheet.parseWith(gpa, &.{"rect{margin:var(--ap)}"}, .{ .profile = .html });
    defer sheet.deinit();

    var w: computed.Winners = .init(gpa);
    defer w.deinit();
    try Lit.winners(&.{&sheet}, doc, 0, &w);

    // The `style` attribute beats the rule, so nothing of the rule is left
    // -- and in particular nothing is left holding a `var()` nobody can
    // resolve, which is what the inconsistency looked like from outside.
    try testing.expectEqualStrings("auto", w.get(.margin_left).?);
    try testing.expectEqualStrings("0", w.get(.margin_top).?);
    try testing.expectEqual(@as(?properties.Id, null), w.won(.margin_left).?.pendingShorthand());
    try testing.expectEqual(@as(?[]const u8, null), w.get(.margin));
}

test "custom properties cascade like everything else" {
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    const doc: dom.Literal.Doc = &[_]N{
        .{ .name = "p", .id = "x", .class = "hot", .style = "--three:inline" },
    };

    var ua = try stylesheet.parseWith(gpa, &.{"p{--one:ua;--two:ua}"}, .{ .profile = .html });
    defer ua.deinit();
    ua.origin = .user_agent;
    var author = try stylesheet.parseWith(gpa, &.{
        "p{--one:weak;--three:sheet}.hot{--one:strong}p{--two:author}",
    }, .{ .profile = .html });
    defer author.deinit();

    var w: computed.Winners = .init(gpa);
    defer w.deinit();
    try Lit.winners(&.{ &ua, &author }, doc, 0, &w);

    const m = w.map();
    // Specificity within the author sheet, the author origin over the user
    // agent's, and the `style` attribute over both.
    try testing.expectEqualStrings("strong", m.get("--one").?);
    try testing.expectEqualStrings("author", m.get("--two").?);
    try testing.expectEqualStrings("inline", m.get("--three").?);
    try testing.expectEqual(@as(usize, 3), m.entries.len);
    // Names are case-sensitive, so this is a different property and absent.
    try testing.expectEqual(@as(?[]const u8, null), m.get("--One"));
}

test "the scratch is scratch: reset leaves nothing of the last element" {
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    const doc: dom.Literal.Doc = &[_]N{
        .{ .name = "p", .id = "a", .style = "color:red;--x:1" },
        .{ .name = "p", .id = "b" },
    };
    const none: Stylesheet = .{};

    var w: computed.Winners = .init(gpa);
    defer w.deinit();

    try Lit.winners(&.{&none}, doc, 0, &w);
    try testing.expectEqualStrings("red", w.get(.color).?);
    try testing.expectEqual(@as(usize, 1), w.map().entries.len);

    try Lit.winners(&.{&none}, doc, 1, &w);
    try testing.expectEqual(@as(?[]const u8, null), w.get(.color));
    try testing.expectEqual(@as(usize, 0), w.map().entries.len);

    // Twice over the same element is the same answer, which is what makes
    // it safe to reuse down a document.
    try Lit.winners(&.{&none}, doc, 0, &w);
    try testing.expectEqualStrings("red", w.get(.color).?);
    try testing.expectEqual(@as(usize, 1), w.map().entries.len);
}

test "the engine over a real document collects the same way" {
    // The literal tree proves the seam; this proves the SVG path through it
    // still works, since that is the instantiation anything shipping uses.
    const gpa = testing.allocator;
    var t = try treeOf(gpa,
        \\<svg xmlns="http://www.w3.org/2000/svg">
        \\<rect id="r" class="hot" fill="attr" style="stroke:inline"/>
        \\</svg>
    );
    defer t.deinit();

    var sheet = try sheetOf(gpa, ".hot{fill:rule;stroke:rule;stroke-width:2}");
    defer sheet.deinit();

    var w: computed.Winners = .init(gpa);
    defer w.deinit();
    try Svg.winners(&.{&sheet}, t.doc, t.byId("r"), &w);

    try testing.expectEqualStrings("rule", w.get(.fill).?);
    try testing.expectEqualStrings("inline", w.get(.stroke).?);
    try testing.expectEqualStrings("2", w.get(.stroke_width).?);
    // The presentation-attribute allowlist still holds: `id` and `class`
    // are attributes and not properties, and nothing here read them as one.
    try testing.expectEqual(@as(?[]const u8, null), w.get(.width));
}

test "two sheets of one origin are one cascade" {
    // Each sheet numbers its rules from zero, so without a shift the second
    // sheet's first rule would tie with the first sheet's first rule and
    // the answer would depend on which was compared against which.
    const gpa = testing.allocator;
    var first = try stylesheet.parseWith(gpa, &.{"rect{fill:first}"}, .{ .profile = .html });
    defer first.deinit();
    var second = try stylesheet.parseWith(gpa, &.{"rect{fill:second}"}, .{ .profile = .html });
    defer second.deinit();

    const doc: dom.Literal.Doc = &[_]dom.Literal.Node{.{ .name = "rect" }};

    try testing.expectEqualStrings(
        "second",
        Lit.propertyIn(&.{ &first, &second }, doc, 0, "fill").?,
    );
    // And turning them round turns the answer round, which is source order
    // and not an accident of how they were stored.
    try testing.expectEqualStrings(
        "first",
        Lit.propertyIn(&.{ &second, &first }, doc, 0, "fill").?,
    );
}

test "the index gives the same answers as reading every rule" {
    // The only thing that makes an index safe: it is a second way to the
    // answer the first way already gives. Every element of this document is
    // asked both ways about every property, and the two have to agree --
    // over-selecting is allowed and invisible here, under-selecting is the
    // bug and shows up at once.
    const gpa = testing.allocator;
    const N = dom.Literal.Node;
    const doc: dom.Literal.Doc = &[_]N{
        .{ .name = "svg", .id = "root" },
        .{ .name = "g", .parent = 0, .class = "card hot" },
        .{ .name = "rect", .parent = 1, .id = "logo", .class = "btn" },
        .{ .name = "RECT", .parent = 1, .class = "btn hot" },
        .{ .name = "text", .parent = 1 },
        .{ .name = "rect", .parent = 1, .attrs = &.{.{ .name = "data-x", .value = "1" }} },
    };

    var sheet = try stylesheet.parseWith(gpa, &.{
        "#logo{fill:by-id}" ++
            ".btn{fill:by-class;stroke:c}" ++
            ".hot .btn{fill:by-descendant}" ++
            "rect{fill:by-name;stroke-width:2}" ++
            "RECT{fill:by-upper-name}" ++
            "*{opacity:0.5}" ++
            "[data-x]{fill:by-attr}" ++
            "g > rect + RECT{fill:by-sibling}" ++
            "\\72 ect{stroke:by-escape}" ++
            "#logo, .card, text{fill:by-list}" ++
            "svg:root{fill:by-root}",
    }, .{ .profile = .html });
    defer sheet.deinit();

    // The same sheet with its index taken away, which is what a hand-built
    // `Stylesheet` looks like and what makes the comparison possible at all.
    var unindexed = sheet;
    unindexed.index = .{};
    try testing.expect(sheet.index.built);
    try testing.expect(!unindexed.index.built);

    var a: computed.Winners = .init(gpa);
    defer a.deinit();
    var b: computed.Winners = .init(gpa);
    defer b.deinit();

    for (0..doc.len) |i| {
        const e: u32 = @intCast(i);
        try Lit.winners(&.{&sheet}, doc, e, &a);
        try Lit.winners(&.{&unindexed}, doc, e, &b);

        for (0..properties.count) |p| {
            const id: properties.Id = @fromBackingInt(@intCast(p));
            testing.expectEqualDeep(b.get(id), a.get(id)) catch |err| {
                std.debug.print("\n  element {d} `{s}` disagreed\n", .{ e, properties.name(id) });
                return err;
            };
            // And the one-property path, which reads the same buckets.
            const one = Lit.property(&sheet, doc, e, properties.name(id));
            const scanned = Lit.property(&unindexed, doc, e, properties.name(id));
            try testing.expectEqualDeep(scanned, one);
        }
    }

    // And it did not agree by finding nothing: the answers are the ones the
    // cascade should give, most specific first.
    // Two `#logo` selectors of equal specificity: the later wins, which is
    // source order doing its work through buckets that are not in it.
    try Lit.winners(&.{&sheet}, doc, 2, &a);
    try testing.expectEqualStrings("by-list", a.get(.fill).?);
    // Two classes beat three type names, so the descendant selector wins
    // over the sibling one even though the sibling one is longer.
    try Lit.winners(&.{&sheet}, doc, 3, &a);
    try testing.expectEqualStrings("by-descendant", a.get(.fill).?);
    try Lit.winners(&.{&sheet}, doc, 5, &a);
    try testing.expectEqualStrings("by-attr", a.get(.fill).?);
    try Lit.winners(&.{&sheet}, doc, 0, &a);
    try testing.expectEqualStrings("by-root", a.get(.fill).?);
    // A selector written with an escape is in the bucket everything is
    // offered, so it still reaches the element whose name it spells.
    try Lit.winners(&.{&sheet}, doc, 2, &a);
    try testing.expectEqualStrings("c", a.get(.stroke).?);
}

test "an element whose name is too long to key still sees every rule" {
    const gpa = testing.allocator;
    const long = &@as([index.max_name_key + 1]u8, @splat('x'));
    const N = dom.Literal.Node;
    const doc: dom.Literal.Doc = &[_]N{.{ .name = long, .class = "c" }};

    var sheet = try stylesheet.parseWith(gpa, &.{
        "*{fill:any}.c{stroke:by-class}" ++ long ++ "{opacity:by-name}",
    }, .{ .profile = .html });
    defer sheet.deinit();

    var w: computed.Winners = .init(gpa);
    defer w.deinit();
    try Lit.winners(&.{&sheet}, doc, 0, &w);

    // The name bucket could not be found, so the whole sheet was read --
    // and read once, rather than the buckets already walked being walked
    // again, which would offer `*` twice and is harmless but wasteful.
    try testing.expectEqualStrings("any", w.get(.fill).?);
    try testing.expectEqualStrings("by-class", w.get(.stroke).?);
    try testing.expectEqualStrings("by-name", w.get(.opacity).?);
}

test "the engine over a wrapped adapter answers the same as over the plain one" {
    // `Indexed` exists because `previousElement` and `elementIndex` are a
    // walk in ztree, so `~` and the positional pseudo-classes are quadratic
    // over a wide parent. It is only safe if it is a second way to the same
    // answers, which is what this asks -- of every element, for selectors
    // that are nothing but positional.
    const gpa = testing.allocator;

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try body.appendSlice(gpa, "<svg xmlns=\"http://www.w3.org/2000/svg\"><g>");
    for (0..40) |i| {
        try body.appendSlice(gpa, if (i % 7 == 3) "<text/>" else "<rect/>");
    }
    try body.appendSlice(gpa, "</g></svg>");

    var t = try treeOf(gpa, body.items);
    defer t.deinit();

    var elements: std.ArrayList(ztree.NodeId) = .empty;
    defer elements.deinit(gpa);
    for (t.doc.nodes.items, 0..) |node, id| {
        if (node.kind == .element) try elements.append(gpa, @intCast(id));
    }

    var tables = try dom.Indexed(dom.ZTree).build(gpa, t.doc, elements.items);
    defer tables.deinit();

    var sheet = try stylesheet.parseWith(gpa, &.{
        "rect:nth-child(3n+1){fill:a}" ++
            "rect:nth-last-of-type(2){stroke:b}" ++
            "text + rect{opacity:c}" ++
            "text ~ rect{color:d}" ++
            "rect:only-of-type{stroke-width:e}" ++
            "g > :first-child{stop-color:f}" ++
            "rect:last-child{mask-type:g}",
    }, .{ .profile = .html });
    defer sheet.deinit();

    var seen: usize = 0;
    for (elements.items) |e| {
        for ([_][]const u8{
            "fill", "stroke", "opacity", "color", "stroke-width", "stop-color", "mask-type",
        }) |name| {
            const plain = Svg.property(&sheet, t.doc, e, name);
            const fast = Fast.property(&sheet, &tables, e, name);
            testing.expectEqualDeep(plain, fast) catch |err| {
                std.debug.print("\n  node {d} disagreed about `{s}`\n", .{ e, name });
                return err;
            };
            if (plain != null) seen += 1;
        }
    }
    // And it did not agree by matching nothing.
    try testing.expect(seen > 20);
}
