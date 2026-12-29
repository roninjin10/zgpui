// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! CSS for SVG, over a [ztree] document: the `style` attribute, a `<style>`
//! element's rules, the selectors that choose them, and the cascade that
//! decides between them.
//!
//! It is what SVG 1.1 §6 normatively references, which is **CSS 2**, and only
//! the part of CSS 2 that chooses which declarations apply to which element.
//! There is no layout here, no box model, no computed values, and no property
//! table: a value is handed back as the document wrote it, for whatever reads
//! `fill` or `stop-color` to parse. That division is deliberate. Deciding
//! which declaration wins is a job with one right answer that every renderer
//! needs and nobody enjoys writing twice; deciding what `fill` *means* belongs
//! to the thing being styled.
//!
//! ```zig
//! const css = @import("css");
//!
//! var sheet = try css.parse(gpa, &.{"rect { fill: red }"});
//! defer sheet.deinit();
//!
//! // The whole of §6.4's ordering, in one call: the `style` attribute, the
//! // stylesheet, then the presentation attribute, with `!important` on top.
//! const fill = css.property(&sheet, tree, node, "fill");
//! ```
//!
//! ## Two halves, usable apart
//!
//! `declaration` is one declaration block -- the `style` attribute -- and
//! needs no tree, no allocator and no stylesheet. A consumer that only wants
//! `style="fill:red"` can use that alone.
//!
//! The rest is the sheet: `parse` reads the text of every `<style>` element
//! into one `Stylesheet`, `matches` answers whether a selector picks an
//! element, and `property` runs the cascade. Both halves read a block with the
//! same code, so a property means the same thing in either by construction
//! rather than by two parsers agreeing.
//!
//! ## Which document
//!
//! `matches` and `property` above are the engine bound to a [ztree] document,
//! which is what an SVG is read into, and a consumer reading an SVG never has
//! to know there is a choice. A consumer with a tree of its own answers the
//! questions in `dom.Interface` and instantiates `Engine` over that instead:
//!
//! ```zig
//! const Css = css.Engine(MyDom);
//! const fill = Css.property(&sheet, doc, node, "fill");
//! ```
//!
//! Only the matching and the cascade are parameterized. `Stylesheet`,
//! `Selector` and everything under them mention no document type, so a sheet
//! is the same sheet whatever it is matched against and can be stored as a
//! plain value.
//!
//! ## What it will not do
//!
//! At-rules, pseudo-classes, pseudo-elements, namespace selectors and the CSS
//! 3 attribute operators are **refused**, not skipped. A rule that was meant
//! to apply and silently did not is worse than a document that says it cannot
//! be drawn, which is the same reasoning the rest of an SVG renderer should
//! be built on.
//!
//! `@import` is refused for a second reason as well: fetching a stylesheet is
//! I/O, and this library performs none. Everything it needs arrives as memory.
//!
//! [ztree]: https://git.jcollie.dev/jeff/ztree

const std = @import("std");

/// One declaration block: the `style` attribute of §6.3, on its own.
pub const declaration = @import("declaration.zig");
/// What the matcher needs to know about a document, and the adapters that
/// answer it. `dom.ZTree` is the one for an XML document.
pub const dom = @import("dom.zig");
/// Matching and the cascade, over any document. `Engine` is below.
pub const match = @import("match.zig");
/// Custom properties and `var()` substitution. The one module here that
/// builds a string rather than handing back a slice, because a substituted
/// value exists nowhere in the document.
pub const custom = @import("custom.zig");
/// What one element's style comes to: the declarations that won, and what
/// they resolve to. Names no document -- deciding *which* declarations win
/// needs a tree, and finishing them does not.
pub const computed = @import("computed.zig");
/// Media queries: whether `@media (min-width: 600px)` holds. Asked of the
/// consumer, because a media query is a question about the device.
pub const media = @import("media.zig");
/// Feature queries: whether `@supports (display: grid)` holds. The grammar
/// is here and the answer is the consumer's, because this library is not
/// the thing that would have to support the declaration.
pub const supports = @import("supports.zig");
/// Which selectors could possibly match an element, so that the cascade
/// does not read every rule for every one of them.
pub const index = @import("index.zig");
/// Writing CSS back out: a token stream, and a selector. For diagnostics,
/// and for the round-trip that catches more parser bugs than any table of
/// cases.
pub const serialize = @import("serialize.zig");
/// What the properties are: their names, whether they inherit, what they
/// start as, and which of them a shorthand sets. Data only -- the layers
/// below it do not import it, so a consumer that only wants "which
/// declaration won" pays nothing for it.
pub const properties = @import("properties.zig");
/// What a selector is, and how one is read. Mentions no document: the
/// questions it asks are answered in `match`.
pub const selector = @import("selector.zig");
/// The types a declaration's value is made of -- lengths, percentages,
/// numbers. A layer on top, like `properties`: nothing below imports it.
pub const values = @import("values.zig");
/// The stylesheet, its rules and its at-rules, with no document in sight.
/// Re-exported flat below, which is how most of it is meant to be reached.
pub const stylesheet = @import("stylesheet.zig");

/// The syntax strings `@property` registers a custom property with.
pub const syntax = @import("syntax.zig");
/// The CSS token stream, CSS Syntax Level 3 §4. Allocates nothing: a token
/// says where it is rather than what it says.
pub const tokenizer = @import("tokenizer.zig");

pub const Error = stylesheet.Error;

/// A declaration as written: its value, and whether it carried `!important`.
pub const Declaration = declaration.Declaration;

pub const Stylesheet = stylesheet.Stylesheet;
pub const Rule = stylesheet.Rule;
pub const Selector = stylesheet.Selector;
pub const Compound = stylesheet.Compound;
pub const Condition = stylesheet.Condition;
pub const Combinator = stylesheet.Combinator;
pub const AttrOp = stylesheet.AttrOp;
pub const Specificity = stylesheet.Specificity;
pub const Match = stylesheet.Match;
pub const Origin = stylesheet.Origin;

pub const Token = tokenizer.Token;
pub const Tokenizer = tokenizer.Tokenizer;
/// Whether a token's text is a given name, escapes resolved and with no
/// buffer to decode into.
pub const eqlDecoded = tokenizer.eqlDecoded;

/// The matcher and the cascade, bound to one kind of document.
///
/// A consumer with a document of its own names its adapter once:
///
/// ```zig
/// const Css = css.Engine(MyDom);
/// const fill = Css.property(&sheet, doc, node, "fill");
/// ```
///
/// The stylesheet is not part of the instantiation, because a sheet is the
/// same sheet whatever it is matched against.
pub const Engine = match.Engine;

/// zig-css over a [ztree] document, which is what an SVG is read into. The
/// flat `property` and `matches` below are this, spelled out.
///
/// [ztree]: https://git.jcollie.dev/jeff/ztree
pub const svg = match.Engine(dom.ZTree);

/// Parse the text of every `<style>` element of a document, in document order.
pub const parse = stylesheet.parse;

/// `parse`, with the profile, the bounds and somewhere to put diagnostics.
pub const parseWith = stylesheet.parseWith;

/// How one parse is to be read.
pub const ParseOptions = stylesheet.ParseOptions;
/// Which document language's rules a sheet is read under: a recovery and a
/// grammar, named together.
pub const Profile = stylesheet.Profile;
/// Whether what cannot be read refuses the sheet or is dropped.
pub const Recovery = stylesheet.Recovery;
/// How much of CSS a sheet may use.
pub const Grammar = stylesheet.Grammar;
/// The bounds one parse is held to.
pub const Limits = stylesheet.Limits;
/// What a recovering parse threw away, and where to put it.
pub const Diagnostic = stylesheet.Diagnostic;
pub const Diagnostics = stylesheet.Diagnostics;
/// An at-rule, kept as written.
pub const AtRule = stylesheet.AtRule;

/// A presentation property of an element, through the whole of §6.4's cascade.
pub const property = svg.property;

/// The same, across several sheets of different origins -- which is what a
/// consumer bringing its own default styles needs.
pub const propertyIn = svg.propertyIn;

/// Every declaration that wins for one element, in a single pass over the
/// rules -- which is what a consumer wanting most of an element's style
/// should ask, rather than `property` a hundred and fifty times.
pub const winners = svg.winners;

/// The same for a part of an element -- its `::before`, its `::marker` --
/// which only the rules ending in that pseudo-element reach.
pub const winnersFor = svg.winnersFor;

/// The scratch `winners` fills, reused down a document.
pub const Winners = computed.Winners;

/// One property's winning declaration, and the name the document wrote it as.
pub const Winner = computed.Winner;

/// One element's specified values, once the cascade has been finished.
pub const Specified = computed.Specified;

/// Finish the cascade: substitute, expand, inherit, and fill in the rest.
pub const resolve = computed.resolve;

/// One element's style, finished: the cascade run and then resolved.
pub const specified = svg.specified;

/// The same for a part of an element, inheriting from the element's own.
pub const specifiedFor = svg.specifiedFor;

/// The handful of values every other value is measured against: the font
/// size, the line height and the colour `currentcolor` means.
pub const Computed = computed.Computed;

/// What a consumer brings that this library cannot know -- the viewport, the
/// font metrics, and what `medium` is in pixels.
pub const Environment = computed.Environment;

/// Compute an element's value context, `font-size` before everything else.
pub const compute = computed.compute;

/// Whether a selector selects an element.
pub const matches = svg.matches;

/// The bounds a hostile stylesheet is held to, which are `Limits.default`.
pub const max_rules = stylesheet.max_rules;
pub const max_selectors = stylesheet.max_selectors;
pub const max_compounds = stylesheet.max_compounds;
pub const max_conditions = stylesheet.max_conditions;

// Every module of the library, named so that its tests run. The test
// runner only reaches a file something refers to, and a module nothing in
// the library happens to call -- the serializer, which is for consumers and
// for the round-trip in the fuzzer -- would otherwise have its tests
// quietly not run, which is how one of them sat unexecuted for a while.
test {
    _ = computed;
    _ = custom;
    _ = declaration;
    _ = dom;
    _ = index;
    _ = match;
    _ = media;
    _ = properties;
    _ = selector;
    _ = serialize;
    _ = stylesheet;
    _ = supports;
    _ = syntax;
    _ = tokenizer;
    _ = values;
}
