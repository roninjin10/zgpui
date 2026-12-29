// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
//
// SPDX-License-Identifier: MIT

//! A small, dependency-free XML pull parser.
//!
//! Extensible Markup Language (XML) 1.0, fifth edition:
//! https://www.w3.org/TR/2008/REC-xml-20081126/
//!
//! It is deliberately *not* a general-purpose XML implementation. What it
//! covers is elements, attributes, text, CDATA, comments, processing
//! instructions, and the predefined plus numeric entities — which is to say
//! the subset that data formats such as NZB, RSS, and Atom are actually built
//! from. Namespace prefixes are surfaced as text rather than resolved against
//! their declarations.
//!
//! A document type declaration is an opaque token by default, and `initDtd`
//! makes it declarations instead: the internal subset is read, the general
//! entities it declares resolve in text and attribute values, and the
//! attribute defaults it gives are supplied to the start tags that omit them.
//! That is what XML asks of a processor that does not validate. It stops
//! there: the declarations are exposed for something else to check a document
//! against, and this library reaches no verdict of its own.
//!
//! **Nothing external is ever fetched.** A `SYSTEM` or `PUBLIC` identifier is
//! recorded and not dereferenced, whether it names an external subset, an
//! entity, or a notation, so there is no code path here for a hostile
//! identifier to reach a file or a socket. That is the point of the omission
//! rather than a gap in it — see XXE.
//!
//! `Reader` works over a complete in-memory document and hands out slices
//! that borrow from it, so it never copies unless you ask it to. Tokens
//! returned by `Reader.next` stay valid as long as the source does, with one
//! exception noted on `Element.attributes`. `StreamReader` runs the same
//! tokenizer over a `std.Io.Reader`, for a document that is not in memory all
//! at once; its tokens last until the next call.

const std = @import("std");
const Allocator = std.mem.Allocator;

const chars = @import("chars.zig");
const shared = @import("content.zig");
const stream = @import("stream.zig");

/// Document type declarations: what a `<!DOCTYPE>` declares, and the machinery
/// for checking a document against it.
pub const dtd = @import("dtd.zig");

pub const Dtd = dtd.Dtd;

/// A pull parser over a `std.Io.Reader`, for a document that is not in
/// memory all at once.
pub const StreamReader = stream.StreamReader;
pub const StreamError = stream.Error;
pub const ContentSpec = dtd.ContentSpec;
pub const ElementDecl = dtd.ElementDecl;
pub const Model = dtd.Model;
pub const AttDef = dtd.AttDef;
pub const AttType = dtd.AttType;
pub const Default = dtd.Default;
pub const Entity = dtd.Entity;
pub const ExternalId = dtd.ExternalId;
pub const Resolution = dtd.Resolution;

/// Maximum element nesting. Exceeding it is an error rather than a stack
/// overflow, which matters when parsing documents from an indexer.
pub const max_depth = 256;

/// Maximum number of attributes on a single element. Attribute values
/// supplied by an `<!ATTLIST>` default count against it, the same as the ones
/// a start tag writes out.
pub const max_attributes = 64;

/// How deep one entity may refer to another before a document is treated as
/// hostile rather than merely elaborate.
pub const max_entity_depth = 32;

/// How many bytes of entity replacement text a single decode may produce.
/// Depth alone does not bound the classic expansion attack -- ten entities
/// each naming the previous ten times is only ten deep -- so the total is
/// what has to be capped.
pub const max_entity_expansion = 8 << 20;

pub const Error = error{
    UnexpectedEndOfDocument,
    InvalidName,
    InvalidAttribute,
    DuplicateAttribute,
    MismatchedEndTag,
    UnexpectedEndTag,
    MaxDepthExceeded,
    TooManyAttributes,
    InvalidComment,
    InvalidCdata,
    InvalidProcessingInstruction,
    InvalidDoctype,
    InvalidCharacterReference,
    UnknownEntity,
    /// A reference to an entity the document type declares as external. It
    /// names a resource this parser will not fetch, so under `.strict` there
    /// is nothing honest to put in its place.
    ExternalEntityReference,
    /// A reference, in content, to an entity declared with `NDATA`, which is
    /// not character data at all.
    UnparsedEntityReference,
    /// An entity whose replacement text names itself, directly or through
    /// others.
    RecursiveEntity,
    /// Expansion that would produce more than `max_entity_expansion` bytes.
    EntityExpansionLimit,
    /// Replacement text containing `<`. This parser expands an entity as
    /// character data and does not re-parse it as markup, so under `.strict`
    /// it says so rather than quietly turning a tag into text.
    MarkupInEntity,
} || dtd.Error;

/// A single attribute of a start tag.
pub const Attribute = struct {
    /// The qualified name as written, e.g. `xmlns:nzb`.
    name: []const u8,
    /// The value with entity references still in place and no whitespace
    /// normalization applied. Pass it through `decodeAlloc` with
    /// `.attribute` -- or use `Element.attrAlloc`, which does -- to get the
    /// value XML says an attribute has.
    ///
    /// It is deliberately the raw slice: attribute-value normalization
    /// replaces a literal tab with a space and leaves a `&#9;` alone, so the
    /// two can only be told apart before decoding.
    raw_value: []const u8,
    /// True when the value came from an `<!ATTLIST>` default rather than from
    /// the start tag. XML's infoset calls the opposite of this *specified*,
    /// and the distinction matters to anything writing the document back out:
    /// a default belongs to the document type, not to the element.
    defaulted: bool = false,

    pub fn localName(a: Attribute) []const u8 {
        return localNameOf(a.name);
    }

    pub fn prefix(a: Attribute) ?[]const u8 {
        return prefixOf(a.name);
    }
};

/// A start tag.
pub const Element = struct {
    /// The qualified name as written.
    name: []const u8,
    /// Borrows storage inside the `Reader` and is invalidated by the next call
    /// to `Reader.next`. Copy what you need to keep.
    attributes: []const Attribute,
    /// True for `<foo/>`. A synthetic `end_element` is still reported next, so
    /// consumers never need to special-case the empty-element form.
    self_closing: bool,
    /// The declarations this element was read under, when the reader has any,
    /// so that `attrAlloc` resolves what the document type declared without
    /// being told about it. Borrows from the `Reader`, like `attributes`.
    dtd: ?*const Dtd = null,

    pub fn localName(e: Element) []const u8 {
        return localNameOf(e.name);
    }

    pub fn prefix(e: Element) ?[]const u8 {
        return prefixOf(e.name);
    }

    /// Raw (still encoded) value of the attribute with this exact qualified name.
    pub fn attr(e: Element, name: []const u8) ?[]const u8 {
        for (e.attributes) |a| {
            if (std.mem.eql(u8, a.name, name)) return a.raw_value;
        }
        return null;
    }

    /// Like `attr`, but ignores any namespace prefix, so `type` matches both
    /// `type` and `nzb:type`.
    pub fn attrLocal(e: Element, local: []const u8) ?[]const u8 {
        for (e.attributes) |a| {
            if (std.mem.eql(u8, a.localName(), local)) return a.raw_value;
        }
        return null;
    }

    /// Decoded copy of an attribute value, allocated with `gpa`, with the
    /// whitespace normalization XML requires of an attribute already applied.
    pub fn attrAlloc(e: Element, gpa: Allocator, name: []const u8, policy: EntityPolicy) !?[]u8 {
        const raw = e.attr(name) orelse return null;
        const resolved = if (e.dtd) |d| policy.withDtd(d) else policy;
        return try decodeAlloc(gpa, raw, resolved, .attribute);
    }
};

/// The `<?xml ... ?>` declaration, if the document opens with one.
pub const Declaration = struct {
    version: ?[]const u8,
    encoding: ?[]const u8,
    standalone: ?[]const u8,
};

pub const ProcessingInstruction = struct {
    target: []const u8,
    /// Everything between the target and `?>`, verbatim.
    data: []const u8,
};

pub const Event = union(enum) {
    declaration: Declaration,
    /// The document type declaration, verbatim, without `<!DOCTYPE` and `>`.
    doctype: []const u8,
    start_element: Element,
    /// The qualified name of the element being closed. Also reported for the
    /// empty-element form `<foo/>`.
    end_element: []const u8,
    /// Character data with entity references still in place.
    text: []const u8,
    /// The contents of a `<![CDATA[ ... ]]>` section, which is literal text.
    cdata: []const u8,
    comment: []const u8,
    pi: ProcessingInstruction,
    eof,
};

/// A pull parser over a complete document.
///
/// `depth` is the nesting level *after* the most recent event: it increases on
/// `start_element` and decreases on `end_element`, so a subtree opened at depth
/// `d` is closed by the `end_element` that brings `depth` back below `d`.
pub const Reader = struct {
    src: []const u8,
    pos: usize,
    depth: usize,
    /// Names of the currently open elements, borrowed from `src`.
    stack: [max_depth][]const u8,
    attrs: [max_attributes]Attribute,
    /// Set when a self-closing tag has reported its start but not yet its end.
    pending_end: ?[]const u8,
    /// Set by `initDtd`. Without one the document type stays an opaque token
    /// and the reader allocates nothing at all.
    gpa: ?Allocator,
    options: DtdOptions,
    /// What the document's own `<!DOCTYPE>` declared, once it has been read.
    /// Null before that, and for a reader made by `init`.
    dtd: ?Dtd,
    /// Set while `src` is only what has arrived so far of a longer document.
    /// A token that runs off the end of `src` is then `error.NeedMore` rather
    /// than malformed, and `StreamReader` fetches more and asks again. Never
    /// set on a `Reader` anyone else made.
    more: bool,

    /// What to do with the declarations, once they are read. Both are things
    /// XML asks of a processor that does not validate, so both are on.
    pub const DtdOptions = struct {
        /// Resolve the general entities the internal subset declares, in text
        /// and in attribute values.
        entities: bool = true,
        /// Supply the attribute values the internal subset defaults, to the
        /// start tags that leave them out.
        defaults: bool = true,
    };

    /// A reader that allocates nothing and leaves the document type opaque.
    pub fn init(src: []const u8) Reader {
        return .{
            .src = stripBom(src),
            .pos = 0,
            .depth = 0,
            .stack = undefined,
            .attrs = undefined,
            .pending_end = null,
            .gpa = null,
            .options = .{},
            .dtd = null,
            .more = false,
        };
    }

    /// A reader that reads the internal subset of the document's `<!DOCTYPE>`
    /// into `dtd`, and uses what it finds. Call `deinit` when done.
    ///
    /// The declarations borrow from `src` and the tables indexing them are
    /// allocated from `gpa`, which is the only thing this reader allocates.
    /// Nothing external is fetched: an external subset is recorded, and
    /// `Dtd.incomplete` says that the declarations are only part of the story.
    pub fn initDtd(gpa: Allocator, src: []const u8, options: DtdOptions) Reader {
        var r = init(src);
        r.gpa = gpa;
        r.options = options;
        return r;
    }

    pub fn deinit(r: *Reader) void {
        if (r.dtd) |*d| d.deinit();
        r.dtd = null;
    }

    /// `policy` with the document's own declarations added, when there are
    /// any to add. This is what lets a consumer go on passing `.lenient` and
    /// still get the entities the document declared for itself.
    pub fn entityPolicy(r: *const Reader, policy: EntityPolicy) EntityPolicy {
        if (!r.options.entities) return policy;
        const d = if (r.dtd) |*declarations| declarations else return policy;
        return policy.withDtd(d);
    }

    /// The next event, or `.eof` once the document is exhausted. Reaching the
    /// end with elements still open is an error, not an `.eof`.
    pub fn next(r: *Reader) Error!Event {
        return r.nextToken() catch |err| switch (err) {
            // Only a `StreamReader` sets `more`.
            error.NeedMore => unreachable,
            else => |e| e,
        };
    }

    /// What the tokenizer can say beyond `Error`: that the token in hand is
    /// not finished yet, so there is nothing to report until more arrives.
    pub const TokenError = Error || error{NeedMore};

    /// `next`, for a reader whose `src` may be only part of the document.
    ///
    /// Nothing is consumed until a whole token has been seen: `pos`, `depth`
    /// and the stack of open elements change only when an event is returned,
    /// so after `error.NeedMore` the same call can be made again over a longer
    /// `src` that starts in the same place.
    pub fn nextToken(r: *Reader) TokenError!Event {
        if (r.pending_end) |name| {
            r.pending_end = null;
            r.depth -= 1;
            return .{ .end_element = name };
        }

        if (r.pos >= r.src.len) {
            if (r.more) return error.NeedMore;
            if (r.depth != 0) return error.UnexpectedEndOfDocument;
            return .eof;
        }

        if (r.src[r.pos] != '<') return .{ .text = try r.takeText() };

        const rest = r.src[r.pos..];
        // Too little to tell a comment, a CDATA section or a doctype from a
        // start tag yet.
        if (r.more and rest.len < "<![CDATA[".len) return error.NeedMore;
        if (std.mem.startsWith(u8, rest, "<!--")) return .{ .comment = try r.takeComment() };
        if (std.mem.startsWith(u8, rest, "<![CDATA[")) return .{ .cdata = try r.takeCdata() };
        if (std.mem.startsWith(u8, rest, "<!DOCTYPE")) return .{ .doctype = try r.takeDoctype() };
        if (std.mem.startsWith(u8, rest, "<?")) return try r.takePi();
        if (std.mem.startsWith(u8, rest, "</")) return .{ .end_element = try r.takeEndTag() };
        return .{ .start_element = try r.takeStartTag() };
    }

    /// Consumes the rest of the element whose `start_element` was just
    /// returned, including its `end_element`. Nested content is discarded.
    pub fn skipElement(r: *Reader) Error!void {
        return shared.skipElementOf(r);
    }

    /// Concatenates the text and CDATA of the element whose `start_element`
    /// was just returned, decoding entities, and consumes its `end_element`.
    /// Child elements are skipped but their text is kept, which is what you
    /// want for the mixed-but-really-flat content NZB documents use.
    pub fn textAlloc(r: *Reader, gpa: Allocator, policy: EntityPolicy) ![]u8 {
        return shared.textAllocOf(r, gpa, policy);
    }

    /// Like `textAlloc`, but with surrounding whitespace removed.
    pub fn trimmedTextAlloc(r: *Reader, gpa: Allocator, policy: EntityPolicy) ![]u8 {
        return shared.trimmedTextAllocOf(r, gpa, policy);
    }

    /// The error for having run off the end of `src`: `error.NeedMore` while
    /// more of the document is still to come, and `err` once it is not.
    fn short(r: *const Reader, err: Error) TokenError {
        return if (r.more) error.NeedMore else err;
    }

    fn takeText(r: *Reader) TokenError![]const u8 {
        const start = r.pos;
        const end = std.mem.indexOfScalarPos(u8, r.src, r.pos, '<') orelse
            if (r.more) return error.NeedMore else r.src.len;
        r.pos = end;
        return r.src[start..end];
    }

    fn takeComment(r: *Reader) TokenError![]const u8 {
        const start = r.pos + "<!--".len;
        const end = std.mem.indexOfPos(u8, r.src, start, "-->") orelse
            return r.short(error.InvalidComment);
        r.pos = end + "-->".len;
        return r.src[start..end];
    }

    fn takeCdata(r: *Reader) TokenError![]const u8 {
        const start = r.pos + "<![CDATA[".len;
        const end = std.mem.indexOfPos(u8, r.src, start, "]]>") orelse
            return r.short(error.InvalidCdata);
        r.pos = end + "]]>".len;
        return r.src[start..end];
    }

    /// Consumes `<!DOCTYPE ... >`, including a bracketed internal subset.
    ///
    /// The declaration is always returned verbatim, subset and all. A reader
    /// made by `initDtd` additionally reads it into `r.dtd`; one made by
    /// `init` leaves it as the opaque token it has always been.
    fn takeDoctype(r: *Reader) TokenError![]const u8 {
        const start = r.pos + "<!DOCTYPE".len;
        var i = start;
        var in_subset = false;
        var quote: ?u8 = null;
        while (i < r.src.len) : (i += 1) {
            const c = r.src[i];
            if (quote) |q| {
                if (c == q) quote = null;
                continue;
            }
            switch (c) {
                '"', '\'' => quote = c,
                '[' => in_subset = true,
                ']' => in_subset = false,
                '>' => if (!in_subset) {
                    r.pos = i + 1;
                    const body = std.mem.trim(u8, r.src[start..i], whitespace);
                    // Only the first document type declaration counts; a
                    // second one is not something XML allows, and reading it
                    // would leak the first.
                    if (r.gpa) |gpa| {
                        if (r.dtd == null) r.dtd = try Dtd.parse(gpa, body);
                    }
                    return body;
                },
                else => {},
            }
        }
        return r.short(error.InvalidDoctype);
    }

    fn takePi(r: *Reader) TokenError!Event {
        const start = r.pos + "<?".len;
        const end = std.mem.indexOfPos(u8, r.src, start, "?>") orelse
            return r.short(error.InvalidProcessingInstruction);
        r.pos = end + "?>".len;
        const body = r.src[start..end];
        const name_end = std.mem.indexOfAny(u8, body, whitespace) orelse body.len;
        const target = body[0..name_end];
        if (target.len == 0) return error.InvalidProcessingInstruction;
        // Only the whitespace separating the target from the data goes:
        // `PI ::= '<?' PITarget (S (Char* - (Char* '?>')))? '?>'` makes
        // everything after that run part of the data, trailing spaces
        // included. `<?php lines of code ?>` has a data of "lines of code ",
        // and a consumer comparing it against what it wrote has to get the
        // same bytes back.
        const data = std.mem.trimStart(u8, body[name_end..], whitespace);
        if (!std.mem.eql(u8, target, "xml")) {
            return .{ .pi = .{ .target = target, .data = data } };
        }
        return .{ .declaration = .{
            .version = pseudoAttribute(data, "version"),
            .encoding = pseudoAttribute(data, "encoding"),
            .standalone = pseudoAttribute(data, "standalone"),
        } };
    }

    fn takeEndTag(r: *Reader) TokenError![]const u8 {
        var i = r.pos + "</".len;
        const name_start = i;
        while (i < r.src.len and !isNameEnd(r.src[i])) : (i += 1) {}
        if (i >= r.src.len and r.more) return error.NeedMore;
        const name = r.src[name_start..i];
        if (name.len == 0) return error.InvalidName;
        while (i < r.src.len and isWhitespaceByte(r.src[i])) : (i += 1) {}
        if (i >= r.src.len) return r.short(error.UnexpectedEndOfDocument);
        if (r.src[i] != '>') return error.UnexpectedEndOfDocument;
        r.pos = i + 1;

        if (r.depth == 0) return error.UnexpectedEndTag;
        if (!std.mem.eql(u8, r.stack[r.depth - 1], name)) return error.MismatchedEndTag;
        r.depth -= 1;
        return name;
    }

    fn takeStartTag(r: *Reader) TokenError!Element {
        var i = r.pos + 1;
        const name_start = i;
        while (i < r.src.len and !isNameEnd(r.src[i])) : (i += 1) {}
        if (i >= r.src.len and r.more) return error.NeedMore;
        const name = r.src[name_start..i];
        try validateName(name);

        var count: usize = 0;
        var self_closing = false;
        while (true) {
            while (i < r.src.len and isWhitespaceByte(r.src[i])) : (i += 1) {}
            if (i >= r.src.len) return r.short(error.UnexpectedEndOfDocument);
            switch (r.src[i]) {
                '>' => {
                    i += 1;
                    break;
                },
                '/' => {
                    i += 1;
                    if (i >= r.src.len and r.more) return error.NeedMore;
                    if (i >= r.src.len or r.src[i] != '>') return error.InvalidAttribute;
                    i += 1;
                    self_closing = true;
                    break;
                },
                else => {},
            }

            const attr_start = i;
            while (i < r.src.len and !isNameEnd(r.src[i]) and r.src[i] != '=') : (i += 1) {}
            if (i >= r.src.len and r.more) return error.NeedMore;
            const attr_name = r.src[attr_start..i];
            if (attr_name.len == 0) return error.InvalidAttribute;
            try validateName(attr_name);

            while (i < r.src.len and isWhitespaceByte(r.src[i])) : (i += 1) {}
            if (i >= r.src.len and r.more) return error.NeedMore;
            if (i >= r.src.len or r.src[i] != '=') return error.InvalidAttribute;
            i += 1;
            while (i < r.src.len and isWhitespaceByte(r.src[i])) : (i += 1) {}
            if (i >= r.src.len) return r.short(error.UnexpectedEndOfDocument);

            const quote = r.src[i];
            if (quote != '"' and quote != '\'') return error.InvalidAttribute;
            i += 1;
            const value_start = i;
            const value_end = std.mem.indexOfScalarPos(u8, r.src, i, quote) orelse
                return r.short(error.UnexpectedEndOfDocument);
            i = value_end + 1;

            if (count >= max_attributes) return error.TooManyAttributes;
            for (r.attrs[0..count]) |existing| {
                if (std.mem.eql(u8, existing.name, attr_name)) return error.DuplicateAttribute;
            }
            r.attrs[count] = .{ .name = attr_name, .raw_value = r.src[value_start..value_end] };
            count += 1;
        }

        r.pos = i;
        if (r.depth >= max_depth) return error.MaxDepthExceeded;
        r.stack[r.depth] = name;
        r.depth += 1;
        if (self_closing) r.pending_end = name;

        if (r.options.defaults) {
            if (r.dtd) |*declarations| count = try applyDefaults(declarations, name, &r.attrs, count);
        }

        return .{
            .name = name,
            .attributes = r.attrs[0..count],
            .self_closing = self_closing,
            .dtd = if (r.options.entities) blk: {
                break :blk if (r.dtd) |*declarations| declarations else null;
            } else null,
        };
    }
};

/// Appends the values an `<!ATTLIST>` defaults for this element to the ones
/// the start tag wrote, and returns the new count.
///
/// A defaulted value is indistinguishable from a written one afterwards, which
/// is what XML says it should be: the document type is telling you what the
/// attribute is worth when the tag stays quiet about it. It is appended raw,
/// the same as a written value, so `&` in a default decodes exactly when a
/// written one would.
fn applyDefaults(
    declarations: *const Dtd,
    name: []const u8,
    attrs: *[max_attributes]Attribute,
    count: usize,
) Error!usize {
    const defs = declarations.attributes(name) orelse return count;
    var n = count;
    next: for (defs) |def| {
        const literal = def.default.literal() orelse continue;
        for (attrs[0..n]) |written| {
            if (std.mem.eql(u8, written.name, def.name)) continue :next;
        }
        if (n >= max_attributes) return error.TooManyAttributes;
        attrs[n] = .{ .name = def.name, .raw_value = literal, .defaulted = true };
        n += 1;
    }
    return n;
}

pub const whitespace = chars.whitespace;

/// The part of a qualified name after the colon, or the whole name.
pub fn localNameOf(name: []const u8) []const u8 {
    const colon = std.mem.indexOfScalar(u8, name, ':') orelse return name;
    return name[colon + 1 ..];
}

/// The part of a qualified name before the colon, if there is one.
pub fn prefixOf(name: []const u8) ?[]const u8 {
    const colon = std.mem.indexOfScalar(u8, name, ':') orelse return null;
    return name[0..colon];
}

/// True when `name`'s local part equals `local`, ignoring any prefix.
pub fn nameIs(name: []const u8, local: []const u8) bool {
    return std.mem.eql(u8, localNameOf(name), local);
}

/// True when the slice is nothing but XML whitespace, i.e. the indentation
/// between elements rather than content.
pub fn isWhitespace(s: []const u8) bool {
    return chars.isWhitespace(s);
}

const isWhitespaceByte = chars.isSpace;
const isNameEnd = chars.isNameEnd;

/// Rejects a name that XML Namespaces cannot read.
///
/// A name may carry one colon, separating a prefix from a local part. A colon
/// at either end leaves one of those empty, and a second colon leaves the
/// split ambiguous -- and `prefixOf` and `localNameOf`, which are how this
/// parser hands names out, have no honest answer for either. `<:/>` is the
/// worst of them: it is a name with no local part at all, and a consumer that
/// writes it back out produces `<>`, turning a malformed input into malformed
/// output.
///
/// This is namespace-well-formedness rather than XML 1.0 well-formedness --
/// plain XML allows a colon anywhere in a Name -- but this parser surfaces
/// prefixes as a first-class part of its API, so a name it cannot split is one
/// it should not report.
fn validateName(name: []const u8) Error!void {
    if (name.len == 0) return error.InvalidName;
    const colon = std.mem.indexOfScalar(u8, name, ':') orelse return;
    if (colon == 0 or colon == name.len - 1) return error.InvalidName;
    if (std.mem.indexOfScalarPos(u8, name, colon + 1, ':') != null) return error.InvalidName;
}

fn stripBom(src: []const u8) []const u8 {
    if (std.mem.startsWith(u8, src, "\xEF\xBB\xBF")) return src[3..];
    return src;
}

/// Reads `name="value"` out of the body of an XML or text declaration.
fn pseudoAttribute(data: []const u8, name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, data, i, name)) |at| {
        i = at + name.len;
        var j = i;
        while (j < data.len and isWhitespaceByte(data[j])) : (j += 1) {}
        if (j >= data.len or data[j] != '=') continue;
        j += 1;
        while (j < data.len and isWhitespaceByte(data[j])) : (j += 1) {}
        if (j >= data.len) return null;
        const quote = data[j];
        if (quote != '"' and quote != '\'') continue;
        j += 1;
        const end = std.mem.indexOfScalarPos(u8, data, j, quote) orelse return null;
        return data[j..end];
    }
    return null;
}

/// How to treat an entity reference beyond the five XML predefines.
///
/// Documents assembled by string concatenation contain bare `&` characters
/// often enough that failing on them would reject documents every other client
/// accepts, so leniency is the default rather than the exception.
pub const EntityPolicy = union(enum) {
    /// Pass an unrecognized `&...` through untouched.
    lenient,
    /// Report `error.UnknownEntity` for anything but the five predefined names
    /// and numeric character references.
    strict,
    /// Also resolve the HTML 4.01 named references — `&mdash;`, `&nbsp;`,
    /// `&rsquo;` and the rest — then fall back to `.lenient` for whatever is
    /// still unrecognized.
    /// https://www.w3.org/TR/html4/sgml/entities.html
    ///
    /// XML itself defines only five names, but RSS and Atom feeds use the HTML
    /// set in element text anyway. Note that this does not reach the common
    /// case of an HTML payload wrapped in CDATA: CDATA is literal, so its
    /// entities stay untouched under every policy and belong to whatever
    /// renders that HTML. Prefer `.lenient` for formats that are not
    /// HTML-adjacent — an unresolved `&mdash;` survives as text and can be
    /// dealt with downstream, whereas resolving it here is irreversible.
    html,
    /// Resolve the general entities a document type declares, and fall back to
    /// one of the three policies above for whatever it does not.
    ///
    /// `Reader.initDtd` applies this on its own, so a consumer of the reader
    /// keeps passing `.lenient` and gets the document's own declarations for
    /// free. Naming it directly is for decoding a value away from the reader
    /// that produced it.
    declared: Declared,

    /// What to do with a name the document type does not declare. Declaring
    /// entities and being strict about the rest are separate choices, so the
    /// policy carries both.
    pub const Fallback = enum { lenient, strict, html };

    pub const Declared = struct {
        dtd: *const Dtd,
        fallback: Fallback = .lenient,
    };

    pub fn fallback(policy: EntityPolicy) Fallback {
        return switch (policy) {
            .lenient => .lenient,
            .strict => .strict,
            .html => .html,
            .declared => |d| d.fallback,
        };
    }

    /// The declarations to consult first, if any.
    pub fn declarations(policy: EntityPolicy) ?*const Dtd {
        return switch (policy) {
            .declared => |d| d.dtd,
            else => null,
        };
    }

    /// This policy with a document type's declarations added, keeping whatever
    /// it already said about the undeclared.
    pub fn withDtd(policy: EntityPolicy, declarations_: *const Dtd) EntityPolicy {
        return .{ .declared = .{ .dtd = declarations_, .fallback = policy.fallback() } };
    }
};

/// True if `raw` contains anything `decodeAlloc` would change: an entity
/// reference or a CR that line-ending normalization would rewrite.
/// Which of XML's two whitespace rules applies to the text being decoded.
///
/// They are not the same rule, and using the wrong one is silent. Character
/// data has its line endings normalized and nothing else; an attribute value
/// additionally has every literal tab, line feed and carriage return replaced
/// by a space, which is what makes an attribute written across two lines mean
/// the same thing as one written on a single line.
pub const Normalization = enum {
    /// Character data: `\r\n` and a lone `\r` become `\n`.
    text,
    /// An attribute value, per XML 1.0 section 3.3.3. A character reference is
    /// never normalized, which is the whole reason for writing one.
    attribute,
};

/// Whether `raw` needs decoding at all under a given normalization. An
/// attribute has more characters that matter, so the answer differs.
pub fn needsDecode(raw: []const u8, normalization: Normalization) bool {
    return switch (normalization) {
        .text => std.mem.indexOfAny(u8, raw, "&\r") != null,
        .attribute => std.mem.indexOfAny(u8, raw, "&\r\n\t") != null,
    };
}

/// A decoded copy of `raw`, with entity references resolved and whitespace
/// normalized as `normalization` says. The caller owns it.
pub fn decodeAlloc(
    gpa: Allocator,
    raw: []const u8,
    policy: EntityPolicy,
    normalization: Normalization,
) ![]u8 {
    if (!needsDecode(raw, normalization)) return gpa.dupe(u8, raw);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, raw.len);
    try decodeAppend(gpa, &out, raw, policy, normalization);
    return out.toOwnedSlice(gpa);
}

/// Appends the decoding of `raw` to `out`.
pub fn decodeAppend(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    raw: []const u8,
    policy: EntityPolicy,
    normalization: Normalization,
) !void {
    var expansion: Expansion = .{};
    return decodeInto(gpa, out, raw, policy, normalization, &expansion);
}

/// What a declared entity is allowed to do while it is being expanded.
///
/// Expansion is recursive -- an entity's replacement text may name another --
/// and this is what keeps that from being a way to spend the machine. The
/// names currently open catch a cycle immediately rather than waiting for a
/// limit to stop it, and the budget catches the expansion that is not a cycle
/// and is still ruinous.
const Expansion = struct {
    active: [max_entity_depth][]const u8 = undefined,
    depth: usize = 0,
    budget: usize = max_entity_expansion,

    fn enter(x: *Expansion, name: []const u8, len: usize) Error!void {
        for (x.active[0..x.depth]) |open| {
            if (std.mem.eql(u8, open, name)) return error.RecursiveEntity;
        }
        if (x.depth == max_entity_depth) return error.RecursiveEntity;
        if (len > x.budget) return error.EntityExpansionLimit;
        x.budget -= len;
        x.active[x.depth] = name;
        x.depth += 1;
    }

    fn leave(x: *Expansion) void {
        x.depth -= 1;
    }
};

fn decodeInto(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    raw: []const u8,
    policy: EntityPolicy,
    normalization: Normalization,
    expansion: *Expansion,
) !void {
    const attribute = normalization == .attribute;
    const strict = policy.fallback() == .strict;
    var i: usize = 0;
    while (i < raw.len) {
        switch (raw[i]) {
            '\r' => {
                // CRLF and lone CR both normalize to a single LF -- and in an
                // attribute value that LF then normalizes again, to a space.
                try out.append(gpa, if (attribute) ' ' else '\n');
                i += if (i + 1 < raw.len and raw[i + 1] == '\n') 2 else 1;
            },
            '\n', '\t' => |c| {
                // Only the literal characters. A `&#10;` is decoded below and
                // never reaches here, which is exactly the distinction
                // attribute-value normalization exists to make.
                try out.append(gpa, if (attribute) ' ' else c);
                i += 1;
            },
            '&' => {
                const semi = std.mem.indexOfScalarPos(u8, raw, i, ';') orelse {
                    if (strict) return error.UnknownEntity;
                    try out.append(gpa, '&');
                    i += 1;
                    continue;
                };

                // The document's own declarations come first: a document that
                // declares `&nbsp;` means the one it declared, whatever the
                // HTML table would have said.
                if (policy.declarations()) |declarations| {
                    switch (declarations.resolve(raw[i + 1 .. semi])) {
                        .text => |replacement| {
                            if (strict and std.mem.indexOfScalar(u8, replacement, '<') != null) {
                                return error.MarkupInEntity;
                            }
                            try expansion.enter(raw[i + 1 .. semi], replacement.len);
                            defer expansion.leave();
                            try decodeInto(gpa, out, replacement, policy, normalization, expansion);
                            i = semi + 1;
                            continue;
                        },
                        .external => {
                            if (strict) return error.ExternalEntityReference;
                            try out.append(gpa, '&');
                            i += 1;
                            continue;
                        },
                        .unparsed => {
                            if (strict) return error.UnparsedEntityReference;
                            try out.append(gpa, '&');
                            i += 1;
                            continue;
                        },
                        .undeclared => {},
                    }
                }

                if (decodeEntity(raw[i + 1 .. semi], policy)) |decoded| {
                    switch (decoded) {
                        .byte => |b| try out.append(gpa, b),
                        .codepoint => |cp| {
                            var buf: [4]u8 = undefined;
                            const len = std.unicode.utf8Encode(cp, &buf) catch
                                return error.InvalidCharacterReference;
                            try out.appendSlice(gpa, buf[0..len]);
                        },
                    }
                    i = semi + 1;
                } else |err| {
                    if (strict) return err;
                    try out.append(gpa, '&');
                    i += 1;
                }
            },
            else => |c| {
                try out.append(gpa, c);
                i += 1;
            },
        }
    }
}

const Decoded = union(enum) { byte: u8, codepoint: u21 };

/// Resolves the text between `&` and `;`.
fn decodeEntity(name: []const u8, policy: EntityPolicy) Error!Decoded {
    if (name.len == 0) return error.UnknownEntity;
    if (name[0] == '#') {
        const digits, const base: u8 = if (name.len > 1 and (name[1] == 'x' or name[1] == 'X'))
            .{ name[2..], 16 }
        else
            .{ name[1..], 10 };
        if (digits.len == 0) return error.InvalidCharacterReference;
        const cp = std.fmt.parseUnsigned(u21, digits, base) catch
            return error.InvalidCharacterReference;
        if (!isValidXmlChar(cp)) return error.InvalidCharacterReference;
        return .{ .codepoint = cp };
    }
    if (std.mem.eql(u8, name, "lt")) return .{ .byte = '<' };
    if (std.mem.eql(u8, name, "gt")) return .{ .byte = '>' };
    if (std.mem.eql(u8, name, "amp")) return .{ .byte = '&' };
    if (std.mem.eql(u8, name, "apos")) return .{ .byte = '\'' };
    if (std.mem.eql(u8, name, "quot")) return .{ .byte = '"' };
    if (policy.fallback() == .html) {
        if (html_entities.get(name)) |cp| return .{ .codepoint = cp };
    }
    return error.UnknownEntity;
}

/// The HTML 4.01 named character references, minus the five XML already
/// defines. This is the set that real RSS and Atom feeds draw on — Latin-1
/// letters, typographic punctuation, Greek, arrows, and the common symbols —
/// and every entry maps to a single code point, unlike parts of the larger
/// HTML5 set. 248 entries.
/// https://www.w3.org/TR/html4/sgml/entities.html
const html_entities = std.StaticStringMap(u21).initComptime(.{
    .{ "AElig", 0x00C6 },    .{ "Aacute", 0x00C1 },  .{ "Acirc", 0x00C2 },
    .{ "Agrave", 0x00C0 },   .{ "Alpha", 0x0391 },   .{ "Aring", 0x00C5 },
    .{ "Atilde", 0x00C3 },   .{ "Auml", 0x00C4 },    .{ "Beta", 0x0392 },
    .{ "Ccedil", 0x00C7 },   .{ "Chi", 0x03A7 },     .{ "Dagger", 0x2021 },
    .{ "Delta", 0x0394 },    .{ "ETH", 0x00D0 },     .{ "Eacute", 0x00C9 },
    .{ "Ecirc", 0x00CA },    .{ "Egrave", 0x00C8 },  .{ "Epsilon", 0x0395 },
    .{ "Eta", 0x0397 },      .{ "Euml", 0x00CB },    .{ "Gamma", 0x0393 },
    .{ "Iacute", 0x00CD },   .{ "Icirc", 0x00CE },   .{ "Igrave", 0x00CC },
    .{ "Iota", 0x0399 },     .{ "Iuml", 0x00CF },    .{ "Kappa", 0x039A },
    .{ "Lambda", 0x039B },   .{ "Mu", 0x039C },      .{ "Ntilde", 0x00D1 },
    .{ "Nu", 0x039D },       .{ "OElig", 0x0152 },   .{ "Oacute", 0x00D3 },
    .{ "Ocirc", 0x00D4 },    .{ "Ograve", 0x00D2 },  .{ "Omega", 0x03A9 },
    .{ "Omicron", 0x039F },  .{ "Oslash", 0x00D8 },  .{ "Otilde", 0x00D5 },
    .{ "Ouml", 0x00D6 },     .{ "Phi", 0x03A6 },     .{ "Pi", 0x03A0 },
    .{ "Prime", 0x2033 },    .{ "Psi", 0x03A8 },     .{ "Rho", 0x03A1 },
    .{ "Scaron", 0x0160 },   .{ "Sigma", 0x03A3 },   .{ "THORN", 0x00DE },
    .{ "Tau", 0x03A4 },      .{ "Theta", 0x0398 },   .{ "Uacute", 0x00DA },
    .{ "Ucirc", 0x00DB },    .{ "Ugrave", 0x00D9 },  .{ "Upsilon", 0x03A5 },
    .{ "Uuml", 0x00DC },     .{ "Xi", 0x039E },      .{ "Yacute", 0x00DD },
    .{ "Yuml", 0x0178 },     .{ "Zeta", 0x0396 },    .{ "aacute", 0x00E1 },
    .{ "acirc", 0x00E2 },    .{ "acute", 0x00B4 },   .{ "aelig", 0x00E6 },
    .{ "agrave", 0x00E0 },   .{ "alefsym", 0x2135 }, .{ "alpha", 0x03B1 },
    .{ "and", 0x2227 },      .{ "ang", 0x2220 },     .{ "aring", 0x00E5 },
    .{ "asymp", 0x2248 },    .{ "atilde", 0x00E3 },  .{ "auml", 0x00E4 },
    .{ "bdquo", 0x201E },    .{ "beta", 0x03B2 },    .{ "brvbar", 0x00A6 },
    .{ "bull", 0x2022 },     .{ "cap", 0x2229 },     .{ "ccedil", 0x00E7 },
    .{ "cedil", 0x00B8 },    .{ "cent", 0x00A2 },    .{ "chi", 0x03C7 },
    .{ "circ", 0x02C6 },     .{ "clubs", 0x2663 },   .{ "cong", 0x2245 },
    .{ "copy", 0x00A9 },     .{ "crarr", 0x21B5 },   .{ "cup", 0x222A },
    .{ "curren", 0x00A4 },   .{ "dArr", 0x21D3 },    .{ "dagger", 0x2020 },
    .{ "darr", 0x2193 },     .{ "deg", 0x00B0 },     .{ "delta", 0x03B4 },
    .{ "diams", 0x2666 },    .{ "divide", 0x00F7 },  .{ "eacute", 0x00E9 },
    .{ "ecirc", 0x00EA },    .{ "egrave", 0x00E8 },  .{ "empty", 0x2205 },
    .{ "emsp", 0x2003 },     .{ "ensp", 0x2002 },    .{ "epsilon", 0x03B5 },
    .{ "equiv", 0x2261 },    .{ "eta", 0x03B7 },     .{ "eth", 0x00F0 },
    .{ "euml", 0x00EB },     .{ "euro", 0x20AC },    .{ "exist", 0x2203 },
    .{ "fnof", 0x0192 },     .{ "forall", 0x2200 },  .{ "frac12", 0x00BD },
    .{ "frac14", 0x00BC },   .{ "frac34", 0x00BE },  .{ "frasl", 0x2044 },
    .{ "gamma", 0x03B3 },    .{ "ge", 0x2265 },      .{ "hArr", 0x21D4 },
    .{ "harr", 0x2194 },     .{ "hearts", 0x2665 },  .{ "hellip", 0x2026 },
    .{ "iacute", 0x00ED },   .{ "icirc", 0x00EE },   .{ "iexcl", 0x00A1 },
    .{ "igrave", 0x00EC },   .{ "image", 0x2111 },   .{ "infin", 0x221E },
    .{ "int", 0x222B },      .{ "iota", 0x03B9 },    .{ "iquest", 0x00BF },
    .{ "isin", 0x2208 },     .{ "iuml", 0x00EF },    .{ "kappa", 0x03BA },
    .{ "lArr", 0x21D0 },     .{ "lambda", 0x03BB },  .{ "lang", 0x2329 },
    .{ "laquo", 0x00AB },    .{ "larr", 0x2190 },    .{ "lceil", 0x2308 },
    .{ "ldquo", 0x201C },    .{ "le", 0x2264 },      .{ "lfloor", 0x230A },
    .{ "lowast", 0x2217 },   .{ "loz", 0x25CA },     .{ "lrm", 0x200E },
    .{ "lsaquo", 0x2039 },   .{ "lsquo", 0x2018 },   .{ "macr", 0x00AF },
    .{ "mdash", 0x2014 },    .{ "micro", 0x00B5 },   .{ "middot", 0x00B7 },
    .{ "minus", 0x2212 },    .{ "mu", 0x03BC },      .{ "nabla", 0x2207 },
    .{ "nbsp", 0x00A0 },     .{ "ndash", 0x2013 },   .{ "ne", 0x2260 },
    .{ "ni", 0x220B },       .{ "not", 0x00AC },     .{ "notin", 0x2209 },
    .{ "nsub", 0x2284 },     .{ "ntilde", 0x00F1 },  .{ "nu", 0x03BD },
    .{ "oacute", 0x00F3 },   .{ "ocirc", 0x00F4 },   .{ "oelig", 0x0153 },
    .{ "ograve", 0x00F2 },   .{ "oline", 0x203E },   .{ "omega", 0x03C9 },
    .{ "omicron", 0x03BF },  .{ "oplus", 0x2295 },   .{ "or", 0x2228 },
    .{ "ordf", 0x00AA },     .{ "ordm", 0x00BA },    .{ "oslash", 0x00F8 },
    .{ "otilde", 0x00F5 },   .{ "otimes", 0x2297 },  .{ "ouml", 0x00F6 },
    .{ "para", 0x00B6 },     .{ "part", 0x2202 },    .{ "permil", 0x2030 },
    .{ "perp", 0x22A5 },     .{ "phi", 0x03C6 },     .{ "pi", 0x03C0 },
    .{ "piv", 0x03D6 },      .{ "plusmn", 0x00B1 },  .{ "pound", 0x00A3 },
    .{ "prime", 0x2032 },    .{ "prod", 0x220F },    .{ "prop", 0x221D },
    .{ "psi", 0x03C8 },      .{ "rArr", 0x21D2 },    .{ "radic", 0x221A },
    .{ "rang", 0x232A },     .{ "raquo", 0x00BB },   .{ "rarr", 0x2192 },
    .{ "rceil", 0x2309 },    .{ "rdquo", 0x201D },   .{ "real", 0x211C },
    .{ "reg", 0x00AE },      .{ "rfloor", 0x230B },  .{ "rho", 0x03C1 },
    .{ "rlm", 0x200F },      .{ "rsaquo", 0x203A },  .{ "rsquo", 0x2019 },
    .{ "sbquo", 0x201A },    .{ "scaron", 0x0161 },  .{ "sdot", 0x22C5 },
    .{ "sect", 0x00A7 },     .{ "shy", 0x00AD },     .{ "sigma", 0x03C3 },
    .{ "sigmaf", 0x03C2 },   .{ "sim", 0x223C },     .{ "spades", 0x2660 },
    .{ "sub", 0x2282 },      .{ "sube", 0x2286 },    .{ "sum", 0x2211 },
    .{ "sup", 0x2283 },      .{ "sup1", 0x00B9 },    .{ "sup2", 0x00B2 },
    .{ "sup3", 0x00B3 },     .{ "supe", 0x2287 },    .{ "szlig", 0x00DF },
    .{ "tau", 0x03C4 },      .{ "there4", 0x2234 },  .{ "theta", 0x03B8 },
    .{ "thetasym", 0x03D1 }, .{ "thinsp", 0x2009 },  .{ "thorn", 0x00FE },
    .{ "tilde", 0x02DC },    .{ "times", 0x00D7 },   .{ "trade", 0x2122 },
    .{ "uArr", 0x21D1 },     .{ "uacute", 0x00FA },  .{ "uarr", 0x2191 },
    .{ "ucirc", 0x00FB },    .{ "ugrave", 0x00F9 },  .{ "uml", 0x00A8 },
    .{ "upsih", 0x03D2 },    .{ "upsilon", 0x03C5 }, .{ "uuml", 0x00FC },
    .{ "weierp", 0x2118 },   .{ "xi", 0x03BE },      .{ "yacute", 0x00FD },
    .{ "yen", 0x00A5 },      .{ "yuml", 0x00FF },    .{ "zeta", 0x03B6 },
    .{ "zwj", 0x200D },      .{ "zwnj", 0x200C },
});

fn isValidXmlChar(cp: u21) bool {
    return switch (cp) {
        0x09, 0x0A, 0x0D => true,
        0x20...0xD7FF => true,
        0xE000...0xFFFD => true,
        0x10000...0x10FFFF => true,
        else => false,
    };
}

/// Writes `text` to `w` with the five predefined entities escaped. Useful for
/// round-tripping a parsed document back out.
pub fn escape(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var start: usize = 0;
    for (text, 0..) |c, i| {
        const replacement = switch (c) {
            '<' => "&lt;",
            '>' => "&gt;",
            '&' => "&amp;",
            '\'' => "&apos;",
            '"' => "&quot;",
            else => continue,
        };
        try w.writeAll(text[start..i]);
        try w.writeAll(replacement);
        start = i + 1;
    }
    try w.writeAll(text[start..]);
}

// -- Character encoding ------------------------------------------------------

/// zig-charset, which does the converting: the forty encodings of the WHATWG
/// Encoding Standard, decoded as a browser decodes them. Re-exported so that
/// a consumer can name an `Encoding`, or decode something else the same way,
/// without a dependency of its own.
///
/// WHATWG Encoding Standard: https://encoding.spec.whatwg.org/
pub const charset = @import("charset");

/// A character encoding, as the Encoding Standard defines them. Modern
/// documents are UTF-8, but older formats declare `iso-8859-1` freely -- the
/// NZB specification's own example does -- and the standard reads that label
/// as windows-1252, which is what such files overwhelmingly really contain.
pub const Encoding = charset.Encoding;

/// The encoding a document is in, worked out as XML 1.0 Appendix F says: a
/// byte order mark if there is one, then `<?` in UTF-16 with no mark to say
/// which way round, then the `encoding` of the XML declaration, and UTF-8
/// when there is no declaration to ask.
///
/// The label is looked up as a browser looks it up, so `us-ascii` and
/// `iso-8859-1` are windows-1252, and a label for an encoding the standard
/// refuses to support decodes to a single U+FFFD. Null when the standard
/// does not know the label at all.
///
/// A declaration saying UTF-16 in a document whose bytes are not UTF-16 is
/// taken to mean UTF-8: having been read as ASCII proves it is not what it
/// says, and HTML treats a `<meta charset>` claiming UTF-16 the same way.
pub fn sniffEncoding(src: []const u8) ?Encoding {
    if (charset.bom.sniff(src)) |marked| return marked;
    if (std.mem.startsWith(u8, src, "\x3C\x00\x3F\x00")) return .utf16le;
    if (std.mem.startsWith(u8, src, "\x00\x3C\x00\x3F")) return .utf16be;
    if (!std.mem.startsWith(u8, src, "<?xml")) return .utf8;
    const end = std.mem.indexOf(u8, src, "?>") orelse return .utf8;
    const label = pseudoAttribute(src[0..end], "encoding") orelse return .utf8;
    return switch (Encoding.fromLabel(label) orelse return null) {
        .utf16be, .utf16le => .utf8,
        else => |encoding| encoding,
    };
}

/// Returns `src` as UTF-8, decoded from whatever `sniffEncoding` says it is
/// in, without its byte order mark. A byte sequence that means nothing in
/// that encoding becomes U+FFFD, so a document with one bad byte in it is
/// still a document. One in an encoding the standard does not know is
/// returned as it is, for the parser to make what it can of.
///
/// The result aliases `src` when nothing needed converting -- a UTF-8
/// document, or one whose encoding agrees with ASCII and that has no other
/// kind of byte in it -- which is the common case; otherwise it is allocated
/// with `gpa`. Use an arena, or compare the returned pointer against `src`
/// before freeing.
pub fn toUtf8(gpa: Allocator, src: []const u8) Allocator.Error![]const u8 {
    const body = if (charset.bom.sniff(src)) |marked| src[charset.bom.length(marked)..] else src;
    const encoding = sniffEncoding(src) orelse return body;
    if (encoding == .utf8) return body;
    if (agreesWithAscii(encoding) and std.mem.indexOfNone(u8, body, &ascii_bytes) == null) return body;
    return charset.decodeAlloc(gpa, encoding, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => |e| e,
        // Only `.fatal` reports a bad byte; the default is to replace it.
        error.InvalidByteSequence => unreachable,
    };
}

/// Whether text that is all ASCII bytes means that same ASCII text in this
/// encoding, and so needs no decoding at all.
fn agreesWithAscii(encoding: Encoding) bool {
    return switch (encoding) {
        // Two bytes to a character; escape sequences that are ASCII bytes
        // themselves; and a decoder that ignores its input altogether.
        .utf16be, .utf16le, .iso_2022_jp, .replacement => false,
        else => true,
    };
}

const ascii_bytes = blk: {
    var bytes: [128]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @intCast(i);
    break :blk bytes;
};

// -- Tests -------------------------------------------------------------------

const testing = std.testing;

test "a processing instruction keeps the whitespace inside its data" {
    // Only the run separating the target from the data belongs to neither.
    // `<?php lines of code ?>` has a data of "lines of code ", and dropping
    // the trailing space changes what `string()` of that node is.
    var r: Reader = .init("<a><?php lines of code ?><?t  x  ?><?bare?></a>");
    _ = try r.next();
    const first = (try r.next()).pi;
    try testing.expectEqualStrings("php", first.target);
    try testing.expectEqualStrings("lines of code ", first.data);
    const second = (try r.next()).pi;
    try testing.expectEqualStrings("x  ", second.data);
    const third = (try r.next()).pi;
    try testing.expectEqualStrings("bare", third.target);
    try testing.expectEqualStrings("", third.data);
}

test "attribute values are normalized, and character references are not" {
    // XML 1.0 section 3.3.3: a literal tab, line feed or carriage return in an
    // attribute value is reported as a space. A character reference to the
    // same character is not -- escaping it is how a document asks for the
    // character itself to survive.
    const gpa = testing.allocator;

    var r: Reader = .init("<a b=\"one\ttwo\nthree\r\nfour\" c=\"one&#9;two&#10;three\"/>");
    const e = (try r.next()).start_element;

    const literal = try decodeAlloc(gpa, e.attributes[0].raw_value, .strict, .attribute);
    defer gpa.free(literal);
    try testing.expectEqualStrings("one two three four", literal);

    // The same characters, written as references, come through untouched.
    const referenced = try decodeAlloc(gpa, e.attributes[1].raw_value, .strict, .attribute);
    defer gpa.free(referenced);
    try testing.expectEqualStrings("one\ttwo\nthree", referenced);

    // Character data is not attribute-normalized: only its line endings are.
    const text = try decodeAlloc(gpa, "one\ttwo\r\nthree", .strict, .text);
    defer gpa.free(text);
    try testing.expectEqualStrings("one\ttwo\nthree", text);
}

test "attrAlloc normalizes without being asked" {
    const gpa = testing.allocator;
    var r: Reader = .init("<a b=\"one\ttwo\"/>");
    const e = (try r.next()).start_element;
    const v = (try e.attrAlloc(gpa, "b", .strict)).?;
    defer gpa.free(v);
    try testing.expectEqualStrings("one two", v);
}

test "a name that no namespace can read is rejected" {
    // These are all names that `prefixOf` and `localNameOf` cannot split into
    // anything meaningful: a colon at one end, or more than one colon. XML
    // Namespaces does not allow any of them, and accepting one means handing
    // out a prefix or a local name that is empty.
    for ([_][]const u8{
        "<:/>",
        "<a:/>",
        "<:a/>",
        "<a:b:c/>",
        "<a :=\"1\"/>",
        "<a b:=\"1\"/>",
        "<a b:c:d=\"1\"/>",
    }) |src| {
        var r: Reader = .init(src);
        const result = r.next();
        if (result) |ev| {
            std.debug.print("accepted {s} as <{s}>\n", .{ src, ev.start_element.name });
            return error.TestUnexpectedResult;
        } else |err| {
            try testing.expectEqual(Error.InvalidName, err);
        }
    }
}

test "ordinary prefixed names are still accepted" {
    for ([_][]const u8{
        "<a/>",
        "<p:a/>",
        "<a xmlns:p=\"urn:p\"/>",
        "<a xml:space=\"preserve\"/>",
        "<EAN.UCC/>",
        "<a-b/>",
        "<_a/>",
    }) |src| {
        var r: Reader = .init(src);
        _ = r.next() catch |err| {
            std.debug.print("rejected {s}: {t}\n", .{ src, err });
            return err;
        };
    }
}

test "elements, attributes and text" {
    var r: Reader = .init(
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<root a="1" b='two'>hello<child/></root>
    );

    const decl = (try r.next()).declaration;
    try testing.expectEqualStrings("1.0", decl.version.?);
    try testing.expectEqualStrings("utf-8", decl.encoding.?);
    try testing.expect(decl.standalone == null);

    try testing.expectEqualStrings("\n", (try r.next()).text);

    const root = (try r.next()).start_element;
    try testing.expectEqualStrings("root", root.name);
    try testing.expectEqual(@as(usize, 1), r.depth);
    try testing.expectEqualStrings("1", root.attr("a").?);
    try testing.expectEqualStrings("two", root.attr("b").?);
    try testing.expect(root.attr("c") == null);

    try testing.expectEqualStrings("hello", (try r.next()).text);

    const child = (try r.next()).start_element;
    try testing.expect(child.self_closing);
    try testing.expectEqual(@as(usize, 2), r.depth);
    try testing.expectEqualStrings("child", (try r.next()).end_element);
    try testing.expectEqual(@as(usize, 1), r.depth);

    try testing.expectEqualStrings("root", (try r.next()).end_element);
    try testing.expectEqual(@as(usize, 0), r.depth);
    try testing.expectEqual(Event.eof, try r.next());
}

test "comments, CDATA, doctype and processing instructions" {
    var r: Reader = .init(
        \\<!DOCTYPE nzb PUBLIC "-//newzBin//DTD NZB 1.1//EN" "http://www.newzbin.com/DTD/nzb/nzb-1.1.dtd">
        \\<?php echo "hi"; ?>
        \\<a><!-- note --><![CDATA[ raw & <text> ]]></a>
    );
    try testing.expectEqualStrings(
        \\nzb PUBLIC "-//newzBin//DTD NZB 1.1//EN" "http://www.newzbin.com/DTD/nzb/nzb-1.1.dtd"
    , (try r.next()).doctype);
    _ = try r.next(); // text
    const pi = (try r.next()).pi;
    try testing.expectEqualStrings("php", pi.target);
    try testing.expectEqualStrings("echo \"hi\"; ", pi.data);
    _ = try r.next(); // text
    _ = try r.next(); // <a>
    try testing.expectEqualStrings(" note ", (try r.next()).comment);
    try testing.expectEqualStrings(" raw & <text> ", (try r.next()).cdata);
    try testing.expectEqualStrings("a", (try r.next()).end_element);
}

test "comments outside the document element" {
    // Squarespace puts a multi-line generator comment between the declaration
    // and the root. A comment may also trail the root; neither is part of any
    // element, so both arrive at depth 0.
    var r: Reader = .init(
        \\<?xml version="1.0"?>
        \\<!--Generated by Site-Server v@build.version@
        \\--><rss/>
        \\<!-- trailing -->
    );
    try testing.expectEqualStrings("1.0", (try r.next()).declaration.version.?);
    _ = try r.next(); // the newline between declaration and comment
    try testing.expectEqualStrings(
        "Generated by Site-Server v@build.version@\n",
        (try r.next()).comment,
    );
    try testing.expectEqual(@as(usize, 0), r.depth);
    try testing.expectEqualStrings("rss", (try r.next()).start_element.name);
    try testing.expectEqualStrings("rss", (try r.next()).end_element);
    _ = try r.next(); // newline
    try testing.expectEqualStrings(" trailing ", (try r.next()).comment);
    try testing.expectEqual(@as(usize, 0), r.depth);
    _ = try r.next(); // trailing newline
    try testing.expectEqual(Event.eof, try r.next());
}

test "a start tag split across lines" {
    // WordPress writes its <rss> element with one xmlns per line, indented
    // with tabs, and a newline before the closing angle bracket. Newlines and
    // tabs separate attributes exactly as spaces do.
    var r: Reader = .init("<rss version=\"2.0\"\n" ++
        "\txmlns:content=\"http://purl.org/rss/1.0/modules/content/\"\n" ++
        "\txmlns:dc=\"http://purl.org/dc/elements/1.1/\"\n" ++
        "\t>\n<channel/>\n</rss>");

    const e = (try r.next()).start_element;
    try testing.expectEqualStrings("rss", e.name);
    try testing.expectEqual(@as(usize, 3), e.attributes.len);
    try testing.expectEqualStrings("2.0", e.attr("version").?);
    try testing.expectEqualStrings(
        "http://purl.org/rss/1.0/modules/content/",
        e.attr("xmlns:content").?,
    );
    try testing.expect(!e.self_closing);

    _ = try r.next(); // text
    try testing.expectEqualStrings("channel", (try r.next()).start_element.name);
}

test "an empty element split across lines" {
    var r: Reader = .init("<a\n  b=\"1\"\n  /><c/>");
    const e = (try r.next()).start_element;
    try testing.expect(e.self_closing);
    try testing.expectEqualStrings("1", e.attr("b").?);
    try testing.expectEqualStrings("a", (try r.next()).end_element);
    try testing.expectEqualStrings("c", (try r.next()).start_element.name);
}

test "doctype with an internal subset containing a bracket" {
    var r: Reader = .init("<!DOCTYPE a [ <!ENTITY x \"]>\"> ]><a/>");
    _ = try r.next();
    try testing.expectEqualStrings("a", (try r.next()).start_element.name);
}

test "well-formedness errors" {
    {
        var r: Reader = .init("<a></b>");
        _ = try r.next();
        try testing.expectError(error.MismatchedEndTag, r.next());
    }
    {
        var r: Reader = .init("<a>");
        _ = try r.next();
        try testing.expectError(error.UnexpectedEndOfDocument, r.next());
    }
    {
        var r: Reader = .init("</a>");
        try testing.expectError(error.UnexpectedEndTag, r.next());
    }
    {
        var r: Reader = .init("<a x=1/>");
        try testing.expectError(error.InvalidAttribute, r.next());
    }
    {
        var r: Reader = .init("<a x=\"1\" x=\"2\"/>");
        try testing.expectError(error.DuplicateAttribute, r.next());
    }
    {
        var r: Reader = .init("<a><!-- unterminated");
        _ = try r.next();
        try testing.expectError(error.InvalidComment, r.next());
    }
}

test "nesting deeper than max_depth is rejected" {
    var doc: std.ArrayList(u8) = .empty;
    defer doc.deinit(testing.allocator);
    for (0..max_depth + 1) |_| try doc.appendSlice(testing.allocator, "<a>");

    var r: Reader = .init(doc.items);
    for (0..max_depth) |_| _ = try r.next();
    try testing.expectError(error.MaxDepthExceeded, r.next());
}

test "skipElement discards a subtree" {
    var r: Reader = .init("<root><skip><deep>x</deep></skip><keep/></root>");
    _ = try r.next(); // <root>
    _ = try r.next(); // <skip>
    try r.skipElement();
    try testing.expectEqual(@as(usize, 1), r.depth);
    try testing.expectEqualStrings("keep", (try r.next()).start_element.name);
}

test "skipElement on a self-closing element consumes only its synthetic end" {
    var r: Reader = .init("<root><skip/><keep/></root>");
    _ = try r.next(); // <root>
    _ = try r.next(); // <skip/>
    try r.skipElement();
    try testing.expectEqualStrings("keep", (try r.next()).start_element.name);
}

test "textAlloc gathers text across children" {
    const gpa = testing.allocator;
    var r: Reader = .init("<a> one &amp; <b>two</b><![CDATA[ & three]]></a>");
    _ = try r.next();
    const text = try r.textAlloc(gpa, .lenient);
    defer gpa.free(text);
    try testing.expectEqualStrings(" one & two & three", text);
    try testing.expectEqual(@as(usize, 0), r.depth);
}

test "trimmedTextAlloc" {
    const gpa = testing.allocator;
    var r: Reader = .init("<a>\n  spaced out  \n</a>");
    _ = try r.next();
    const text = try r.trimmedTextAlloc(gpa, .lenient);
    defer gpa.free(text);
    try testing.expectEqualStrings("spaced out", text);
}

test "entity decoding" {
    const gpa = testing.allocator;
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "plain", "plain" },
        .{ "&lt;&gt;&amp;&apos;&quot;", "<>&'\"" },
        .{ "&#65;&#x42;&#x43;", "ABC" },
        .{ "&#233;", "\u{e9}" },
        .{ "&#x1F600;", "\u{1F600}" },
        .{ "a\r\nb\rc", "a\nb\nc" },
        .{ "Joe &lt;joe@example.com&gt;", "Joe <joe@example.com>" },
    };
    for (cases) |case| {
        const got = try decodeAlloc(gpa, case[0], .strict, .text);
        defer gpa.free(got);
        try testing.expectEqualStrings(case[1], got);
    }
}

test "unknown entities follow the policy" {
    const gpa = testing.allocator;
    const lenient = try decodeAlloc(gpa, "AT&T &nbsp; ok", .lenient, .text);
    defer gpa.free(lenient);
    try testing.expectEqualStrings("AT&T &nbsp; ok", lenient);
    try testing.expectError(error.UnknownEntity, decodeAlloc(gpa, "AT&T", .strict, .text));
    try testing.expectError(error.UnknownEntity, decodeAlloc(gpa, "&nbsp;", .strict, .text));
    try testing.expectError(
        error.InvalidCharacterReference,
        decodeAlloc(gpa, "&#xD800;", .strict, .text),
    );
}

test "escape round-trips" {
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try escape(&w, "a<b>&\"c\"'d'");
    try testing.expectEqualStrings("a&lt;b&gt;&amp;&quot;c&quot;&apos;d&apos;", w.buffered());
}

test "qualified names" {
    try testing.expectEqualStrings("segment", localNameOf("nzb:segment"));
    try testing.expectEqualStrings("segment", localNameOf("segment"));
    try testing.expectEqualStrings("nzb", prefixOf("nzb:segment").?);
    try testing.expect(prefixOf("segment") == null);
    try testing.expect(nameIs("nzb:segment", "segment"));
    try testing.expect(!nameIs("nzb:segment", "nzb"));
}

test "encoding detection and transcoding" {
    const gpa = testing.allocator;
    const utf8: ?Encoding = .utf8;
    try testing.expectEqual(utf8, sniffEncoding("<nzb/>"));
    try testing.expectEqual(utf8, sniffEncoding("<?xml version=\"1.0\"?><nzb/>"));
    // Labels are looked up as a browser looks them up.
    try testing.expectEqual(
        @as(?Encoding, .windows_1252),
        sniffEncoding("<?xml version=\"1.0\" encoding=\"ISO-8859-1\" ?><nzb/>"),
    );
    try testing.expectEqual(
        @as(?Encoding, .shift_jis),
        sniffEncoding("<?xml version=\"1.0\" encoding=\"Shift_JIS\"?><nzb/>"),
    );
    try testing.expectEqual(
        @as(?Encoding, null),
        sniffEncoding("<?xml version=\"1.0\" encoding=\"x-klingon\"?><nzb/>"),
    );
    // A byte order mark beats the declaration, and `<?` in UTF-16 is
    // recognised without one.
    try testing.expectEqual(@as(?Encoding, .utf16le), sniffEncoding("\xFF\xFE<\x00a\x00/\x00>\x00"));
    try testing.expectEqual(@as(?Encoding, .utf16be), sniffEncoding("\x00<\x00?\x00x\x00m\x00l"));
    try testing.expectEqual(utf8, sniffEncoding("\xEF\xBB\xBF<?xml version='1.0' encoding='Shift_JIS'?>"));
    // A document read as ASCII is not the UTF-16 it says it is.
    try testing.expectEqual(utf8, sniffEncoding("<?xml version='1.0' encoding='UTF-16'?><a/>"));

    const latin1 = "<?xml version=\"1.0\" encoding=\"iso-8859-1\"?><a>caf\xE9 \x93q\x94</a>";
    const from_latin1 = try toUtf8(gpa, latin1);
    defer if (from_latin1.ptr != latin1.ptr) gpa.free(from_latin1);
    try testing.expect(std.mem.indexOf(u8, from_latin1, "caf\u{e9} \u{201c}q\u{201d}") != null);

    const sjis = "<?xml version='1.0' encoding='Shift_JIS'?><a>\x82\xA0\x82\xA2</a>";
    const from_sjis = try toUtf8(gpa, sjis);
    defer gpa.free(from_sjis);
    try testing.expect(std.mem.indexOf(u8, from_sjis, "<a>\u{3042}\u{3044}</a>") != null);

    const utf16 = "\xFE\xFF\x00<\x00a\x00>\x00\xE9\x00<\x00/\x00a\x00>";
    const from_utf16 = try toUtf8(gpa, utf16);
    defer gpa.free(from_utf16);
    try testing.expectEqualStrings("<a>\u{e9}</a>", from_utf16);

    // Pure ASCII needs no copy even when another encoding is declared, and
    // neither does a document in an encoding nobody knows.
    const ascii = "<?xml version=\"1.0\" encoding=\"iso-8859-1\"?><a>plain</a>";
    try testing.expectEqual(ascii.ptr, (try toUtf8(gpa, ascii)).ptr);
    const unknown = "<?xml version=\"1.0\" encoding=\"x-klingon\"?><a>\xFF</a>";
    try testing.expectEqual(unknown.ptr, (try toUtf8(gpa, unknown)).ptr);
}

test "BOM is stripped" {
    var r: Reader = .init("\xEF\xBB\xBF<a/>");
    try testing.expectEqualStrings("a", (try r.next()).start_element.name);
}

test "a document with an internal DTD subset" {
    // The shape of the ISBN International RangeMessage: a single-quoted
    // declaration, a real internal subset of element declarations, and dots
    // inside element names. The subset is returned verbatim and never
    // evaluated -- that it declares an element says nothing to this parser.
    var r: Reader = .init(
        \\<?xml version='1.0' encoding='utf-8'?>
        \\<!DOCTYPE ISBNRangeMessage [
        \\<!ELEMENT ISBNRangeMessage (MessageDate, EAN.UCCPrefixes) >
        \\<!ELEMENT EAN.UCCPrefixes (EAN.UCC+) >
        \\<!ELEMENT EAN.UCC (Prefix, Agency) >
        \\<!ELEMENT Prefix (#PCDATA) >
        \\]>
        \\<ISBNRangeMessage>
        \\  <EAN.UCCPrefixes>
        \\    <EAN.UCC><Prefix>978</Prefix><Agency>International ISBN Agency</Agency></EAN.UCC>
        \\  </EAN.UCCPrefixes>
        \\</ISBNRangeMessage>
    );

    // Single quotes around the pseudo-attributes work like double ones.
    const decl = (try r.next()).declaration;
    try testing.expectEqualStrings("1.0", decl.version.?);
    try testing.expectEqualStrings("utf-8", decl.encoding.?);

    _ = try r.next(); // newline
    const doctype = (try r.next()).doctype;
    try testing.expect(std.mem.startsWith(u8, doctype, "ISBNRangeMessage ["));
    try testing.expect(std.mem.endsWith(u8, doctype, "]"));
    try testing.expectEqual(@as(usize, 4), std.mem.count(u8, doctype, "<!ELEMENT"));

    _ = try r.next(); // newline
    try testing.expectEqualStrings("ISBNRangeMessage", (try r.next()).start_element.name);
    _ = try r.next(); // whitespace
    // A dot is an ordinary name character, not a delimiter.
    const prefixes_el = (try r.next()).start_element;
    try testing.expectEqualStrings("EAN.UCCPrefixes", prefixes_el.name);
    try testing.expect(prefixes_el.prefix() == null);
    _ = try r.next(); // whitespace
    try testing.expectEqualStrings("EAN.UCC", (try r.next()).start_element.name);
    _ = try r.next(); // <Prefix>
    try testing.expectEqualStrings("978", (try r.next()).text);
}

test "initDtd resolves the entities a document declares for itself" {
    const gpa = testing.allocator;
    var r: Reader = .initDtd(gpa,
        \\<!DOCTYPE memo [
        \\<!ENTITY company "Example &amp; Co.">
        \\<!ENTITY footer "&company;, all rights reserved">
        \\]>
        \\<memo><line>&footer;</line></memo>
    , .{});
    defer r.deinit();

    _ = try r.next(); // doctype
    // Which is still handed over verbatim, exactly as before.
    try testing.expect(r.dtd != null);
    try testing.expectEqualStrings("memo", r.dtd.?.name);

    _ = try r.next(); // the newline after the doctype
    _ = try r.next(); // <memo>
    _ = try r.next(); // <line>
    // An entity naming another resolves through it, and the `&amp;` inside
    // the innermost one resolves where it is used.
    const text = try r.textAlloc(gpa, .lenient);
    defer gpa.free(text);
    try testing.expectEqualStrings("Example & Co., all rights reserved", text);
}

test "a declared entity beats the HTML table, and survives being strict" {
    const gpa = testing.allocator;
    const source =
        \\<!DOCTYPE d [<!ENTITY nbsp "[declared]">]>
        \\<d>&nbsp;</d>
    ;
    // `.html` would resolve `&nbsp;` to U+00A0; the document said otherwise,
    // and a document's own declarations are the more specific answer.
    for ([_]EntityPolicy{ .lenient, .strict, .html }) |policy| {
        var r: Reader = .initDtd(gpa, source, .{});
        defer r.deinit();
        _ = try r.next(); // doctype
        _ = try r.next(); // newline
        _ = try r.next(); // <d>
        const text = try r.textAlloc(gpa, policy);
        defer gpa.free(text);
        try testing.expectEqualStrings("[declared]", text);
    }
}

test "attribute defaults are supplied, and a written value wins" {
    const gpa = testing.allocator;
    var r: Reader = .initDtd(gpa,
        \\<!DOCTYPE gallery [
        \\<!ATTLIST img
        \\  kind    (photo|drawing) "photo"
        \\  version CDATA           #FIXED "1.1"
        \\  alt     CDATA           #IMPLIED
        \\  src     CDATA           #REQUIRED>
        \\]>
        \\<gallery><img src="a.png"/><img src="b.png" kind="drawing"/></gallery>
    , .{});
    defer r.deinit();

    _ = try r.next(); // doctype
    _ = try r.next(); // newline
    _ = try r.next(); // <gallery>

    const first = (try r.next()).start_element;
    // A default and a #FIXED value are both supplied; #REQUIRED and #IMPLIED
    // supply nothing, so the element has three attributes and not five.
    try testing.expectEqual(@as(usize, 3), first.attributes.len);
    try testing.expectEqualStrings("a.png", first.attr("src").?);
    try testing.expectEqualStrings("photo", first.attr("kind").?);
    try testing.expectEqualStrings("1.1", first.attr("version").?);
    try testing.expect(first.attr("alt") == null);

    _ = try r.next(); // the synthetic end of the first <img/>
    const second = (try r.next()).start_element;
    // The start tag said `drawing`, and a default does not overwrite it.
    try testing.expectEqualStrings("drawing", second.attr("kind").?);
    try testing.expectEqual(@as(usize, 3), second.attributes.len);
}

test "a defaulted value decodes exactly as a written one would" {
    const gpa = testing.allocator;
    var r: Reader = .initDtd(gpa,
        \\<!DOCTYPE d [
        \\<!ENTITY who "world">
        \\<!ATTLIST d greeting CDATA "hello &who;&#9;again">
        \\]>
        \\<d/>
    , .{});
    defer r.deinit();

    _ = try r.next(); // doctype
    _ = try r.next(); // newline
    const d = (try r.next()).start_element;
    // Raw, the default is the literal the declaration gave.
    try testing.expectEqualStrings("hello &who;&#9;again", d.attr("greeting").?);
    // Decoded, the entity resolves and the character reference survives
    // attribute normalization, which is the whole point of writing one.
    const value = (try d.attrAlloc(gpa, "greeting", .lenient)).?;
    defer gpa.free(value);
    try testing.expectEqualStrings("hello world\tagain", value);
}

test "an entity's replacement text is normalized where it is used" {
    const gpa = testing.allocator;
    var r: Reader = .initDtd(
        gpa,
        "<!DOCTYPE d [<!ENTITY gap \"a\tb\">]><d x=\"&gap;\">&gap;</d>",
        .{},
    );
    defer r.deinit();

    _ = try r.next(); // doctype
    const d = (try r.next()).start_element;
    // In an attribute the literal tab inside the entity becomes a space...
    const attribute_value = (try d.attrAlloc(gpa, "x", .lenient)).?;
    defer gpa.free(attribute_value);
    try testing.expectEqualStrings("a b", attribute_value);

    // ...and in character data it stays a tab. Same entity, same reference,
    // different rule, which is the distinction `Normalization` exists for.
    const text = try r.textAlloc(gpa, .lenient);
    defer gpa.free(text);
    try testing.expectEqualStrings("a\tb", text);
}

test "an external entity is named, never fetched, and says so under strict" {
    const gpa = testing.allocator;
    const source =
        \\<!DOCTYPE d [
        \\<!ENTITY passwd SYSTEM "file:///etc/passwd">
        \\<!ENTITY logo SYSTEM "logo.png" NDATA png>
        \\<!NOTATION png SYSTEM "image/png">
        \\]>
        \\<d>&passwd;&logo;</d>
    ;

    {
        // Under the default policy the references survive as text. Reading
        // the declarations changed nothing about what the parser will open,
        // which is nothing.
        var r: Reader = .initDtd(gpa, source, .{});
        defer r.deinit();
        _ = try r.next(); // doctype
        _ = try r.next(); // newline
        _ = try r.next(); // <d>
        const text = try r.textAlloc(gpa, .lenient);
        defer gpa.free(text);
        try testing.expectEqualStrings("&passwd;&logo;", text);
    }
    {
        // Under `.strict` the two are refused, and refused differently: one
        // names a resource, the other is not character data at all.
        var r: Reader = .initDtd(gpa, source, .{});
        defer r.deinit();
        _ = try r.next();
        _ = try r.next();
        _ = try r.next();
        try testing.expectError(error.ExternalEntityReference, r.textAlloc(gpa, .strict));
    }
    {
        var r: Reader = .initDtd(gpa, "<!DOCTYPE d [<!ENTITY logo SYSTEM \"l.png\" NDATA png>]><d>&logo;</d>", .{});
        defer r.deinit();
        _ = try r.next();
        _ = try r.next();
        try testing.expectError(error.UnparsedEntityReference, r.textAlloc(gpa, .strict));
    }
}

test "an entity that names itself is an error, not a hang" {
    const gpa = testing.allocator;
    for ([_][]const u8{
        "<!DOCTYPE d [<!ENTITY a \"&a;\">]><d>&a;</d>",
        "<!DOCTYPE d [<!ENTITY a \"&b;\"><!ENTITY b \"&a;\">]><d>&a;</d>",
    }) |source| {
        var r: Reader = .initDtd(gpa, source, .{});
        defer r.deinit();
        _ = try r.next(); // doctype
        _ = try r.next(); // <d>
        try testing.expectError(error.RecursiveEntity, r.textAlloc(gpa, .lenient));
    }
}

test "expansion that is not a cycle and is still ruinous is capped" {
    // The billion laughs attack: nothing here refers to itself, and nothing
    // is deeply nested, so only the total can catch it.
    const gpa = testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);

    try source.appendSlice(gpa, "<!DOCTYPE d [<!ENTITY a \"");
    try source.appendNTimes(gpa, 'x', 1000);
    try source.appendSlice(gpa, "\">");
    for ("bcde", "abcd") |level, previous| {
        try source.print(gpa, "<!ENTITY {c} \"", .{level});
        try source.appendNTimes(gpa, ' ', 0);
        for (0..10) |_| try source.print(gpa, "&{c};", .{previous});
        try source.appendSlice(gpa, "\">");
    }
    try source.appendSlice(gpa, "]><d>&e;</d>");

    var r: Reader = .initDtd(gpa, source.items, .{});
    defer r.deinit();
    _ = try r.next(); // doctype
    _ = try r.next(); // <d>
    // 10,000 expansions of a 1,000 byte entity is ten megabytes, and the cap
    // is eight, so this stops rather than finishing.
    try testing.expectError(error.EntityExpansionLimit, r.textAlloc(gpa, .lenient));
}

test "an entity carrying markup is expanded as text, and strict says so" {
    const gpa = testing.allocator;
    const source = "<!DOCTYPE d [<!ENTITY em \"<b>bold</b>\">]><d>&em;</d>";
    {
        // This parser hands out slices of the document and does not re-parse
        // replacement text as markup, so the tags arrive as characters.
        var r: Reader = .initDtd(gpa, source, .{});
        defer r.deinit();
        _ = try r.next();
        _ = try r.next();
        const text = try r.textAlloc(gpa, .lenient);
        defer gpa.free(text);
        try testing.expectEqualStrings("<b>bold</b>", text);
    }
    {
        // Rather than quietly turn a tag into text, `.strict` refuses.
        var r: Reader = .initDtd(gpa, source, .{});
        defer r.deinit();
        _ = try r.next();
        _ = try r.next();
        try testing.expectError(error.MarkupInEntity, r.textAlloc(gpa, .strict));
    }
}

test "the declarations are turned off one at a time" {
    const gpa = testing.allocator;
    const source =
        \\<!DOCTYPE d [
        \\<!ENTITY who "world">
        \\<!ATTLIST d lang CDATA "en">
        \\]>
        \\<d>&who;</d>
    ;
    var r: Reader = .initDtd(gpa, source, .{ .entities = false, .defaults = false });
    defer r.deinit();

    _ = try r.next(); // doctype
    _ = try r.next(); // newline
    const d = (try r.next()).start_element;
    // The declarations were still read -- they are what something else would
    // validate against -- and simply not applied.
    try testing.expectEqualStrings("en", r.dtd.?.attribute("d", "lang").?.default.value);
    try testing.expectEqual(@as(usize, 0), d.attributes.len);

    const text = try r.textAlloc(gpa, .lenient);
    defer gpa.free(text);
    try testing.expectEqualStrings("&who;", text);
}

test "the compiled content models are there for something else to check" {
    // This library stops at declarations: it hands over the automaton and
    // reaches no verdict of its own. Walking it is what a validator does.
    const gpa = testing.allocator;
    var r: Reader = .initDtd(gpa,
        \\<!DOCTYPE chapter [
        \\<!ELEMENT chapter (title, para+)>
        \\<!ELEMENT title (#PCDATA)>
        \\<!ELEMENT para (#PCDATA)>
        \\]>
        \\<chapter><title>One</title><para>First.</para></chapter>
    , .{});
    defer r.deinit();
    _ = try r.next(); // doctype

    const model = &r.dtd.?.element("chapter").?.content.children;
    var scratch: [8]u64 = undefined;
    var cursor = model.cursor(scratch[0..model.scratchWords()]);

    try testing.expect(cursor.accept("title"));
    try testing.expect(!cursor.complete());
    try testing.expect(cursor.accept("para"));
    try testing.expect(cursor.complete());
    // `para+` may repeat, and `title` may not come round again.
    try testing.expect(cursor.accept("para"));
    try testing.expect(!cursor.accept("title"));
    try testing.expect(cursor.complete());
}

test "a reader with no allocator is unchanged, and deinit is still safe" {
    // Everything the library did before it could read a document type, it
    // still does, allocating nothing.
    var r: Reader = .init("<!DOCTYPE d [<!ENTITY a \"x\">]><d>&a;</d>");
    defer r.deinit();

    const doctype = (try r.next()).doctype;
    try testing.expectEqualStrings("d [<!ENTITY a \"x\">]", doctype);
    try testing.expect(r.dtd == null);
    _ = try r.next(); // <d>
    try testing.expectEqualStrings("&a;", (try r.next()).text);
}

test "a malformed internal subset is an error only when it is read" {
    const gpa = testing.allocator;
    const source = "<!DOCTYPE d [<!WIDGET nonsense>]><d/>";

    // Opaque, it is just bytes between brackets.
    var opaque_reader: Reader = .init(source);
    _ = try opaque_reader.next();

    // Read, it has to make sense.
    var r: Reader = .initDtd(gpa, source, .{});
    defer r.deinit();
    try testing.expectError(error.InvalidDeclaration, r.next());
}

test "an internal subset declaring entities does not define them" {
    // A DTD may declare entities; this parser does not read them, which is
    // what keeps a document from naming a file or a URL for it to fetch.
    var r: Reader = .init(
        "<!DOCTYPE d [<!ENTITY secret SYSTEM \"file:///etc/passwd\">]><d>&secret;</d>",
    );
    _ = try r.next(); // doctype, verbatim and inert
    _ = try r.next(); // <d>
    const raw = (try r.next()).text;
    try testing.expectError(error.UnknownEntity, decodeAlloc(testing.allocator, raw, .strict, .text));
    // Under the default policy the reference survives as text, unresolved.
    const lenient = try decodeAlloc(testing.allocator, raw, .lenient, .text);
    defer testing.allocator.free(lenient);
    try testing.expectEqualStrings("&secret;", lenient);
}

test "a document with no declaration and an external doctype" {
    // D-Bus introspection XML, as GNOME ships it: no `<?xml?>` at all, and a
    // DOCTYPE naming an external DTD by PUBLIC identifier, quoted with
    // apostrophes across three lines. The external DTD is named and never
    // fetched.
    var r: Reader = .init(
        \\
        \\<!DOCTYPE node PUBLIC
        \\'-//freedesktop//DTD D-BUS Object Introspection 1.0//EN'
        \\'http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd'>
        \\<node>
        \\  <interface name="org.gnome.Shell.SearchProvider2">
        \\    <method name="GetResultMetas">
        \\      <arg type="aa{sv}" name="metas" direction="out" />
        \\    </method>
        \\  </interface>
        \\</node>
    );

    _ = try r.next(); // the newline before the doctype
    const doctype = (try r.next()).doctype;
    try testing.expect(std.mem.startsWith(u8, doctype, "node PUBLIC"));
    try testing.expect(std.mem.indexOf(u8, doctype, "introspect.dtd") != null);
    // The identifier spans lines and is apostrophe-quoted; the `>` inside it
    // would end the declaration early if quoting were not tracked.
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, doctype, "\n"));

    _ = try r.next(); // newline
    try testing.expectEqualStrings("node", (try r.next()).start_element.name);
    _ = try r.next(); // whitespace
    try testing.expectEqualStrings("interface", (try r.next()).start_element.name);
    _ = try r.next(); // whitespace
    _ = try r.next(); // <method>
    _ = try r.next(); // whitespace
    // Braces are ordinary characters in an attribute value.
    const arg = (try r.next()).start_element;
    try testing.expectEqualStrings("aa{sv}", arg.attr("type").?);
    try testing.expectEqualStrings("out", arg.attr("direction").?);
    try testing.expect(arg.self_closing);
}

test "an Atom feed" {
    // Atom puts everything in a default namespace, so nothing carries a
    // prefix except extensions such as thr: (RFC 4685). Content arrives
    // escaped under type="html" rather than as markup.
    var r: Reader = .init(
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<feed xmlns="http://www.w3.org/2005/Atom" xmlns:thr="http://purl.org/syndication/thread/1.0">
        \\  <title type="text">Whatever</title>
        \\  <link rel="alternate" type="text/html" href="https://example.com/"/>
        \\  <link rel="self" type="application/atom+xml" href="https://example.com/feed/atom/"/>
        \\  <updated>2026-08-30T12:00:00Z</updated>
        \\  <entry>
        \\    <title>An entry &amp; its title</title>
        \\    <thr:total>7</thr:total>
        \\    <content type="html">&lt;p&gt;Escaped &lt;em&gt;markup&lt;/em&gt;&lt;/p&gt;</content>
        \\  </entry>
        \\</feed>
    );

    var links: usize = 0;
    var content: ?[]const u8 = null;
    var thread_total: ?[]const u8 = null;
    while (true) {
        switch (try r.next()) {
            .eof => break,
            .start_element => |e| {
                // No prefix on the Atom vocabulary itself.
                if (std.mem.eql(u8, e.name, "link")) {
                    try testing.expect(e.prefix() == null);
                    try testing.expect(e.self_closing);
                    links += 1;
                }
                if (nameIs(e.name, "total")) {
                    try testing.expectEqualStrings("thr", e.prefix().?);
                    thread_total = try r.trimmedTextAlloc(testing.allocator, .lenient);
                }
                if (std.mem.eql(u8, e.name, "content")) {
                    try testing.expectEqualStrings("html", e.attr("type").?);
                    content = try r.trimmedTextAlloc(testing.allocator, .lenient);
                }
            },
            else => {},
        }
    }
    defer testing.allocator.free(content.?);
    defer testing.allocator.free(thread_total.?);

    try testing.expectEqual(@as(usize, 2), links);
    try testing.expectEqualStrings("7", thread_total.?);
    // Escaped content decodes to markup as text, not as elements.
    try testing.expectEqualStrings("<p>Escaped <em>markup</em></p>", content.?);
}

test "Atom xhtml content is markup, not text" {
    // The type="xhtml" form nests real elements, which redeclare the default
    // namespace. None of the feeds in the corpus use it, but it is what the
    // specification says, so the distinction is worth pinning: these arrive as
    // elements where the type="html" form above arrives as text.
    var r: Reader = .init(
        \\<entry xmlns="http://www.w3.org/2005/Atom">
        \\  <content type="xhtml">
        \\    <div xmlns="http://www.w3.org/1999/xhtml"><p>Real <em>markup</em></p></div>
        \\  </content>
        \\</entry>
    );
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(testing.allocator);
    while (true) {
        switch (try r.next()) {
            .eof => break,
            .start_element => |e| try names.append(testing.allocator, e.name),
            else => {},
        }
    }
    try testing.expectEqual(@as(usize, 5), names.items.len);
    try testing.expectEqualStrings("div", names.items[2]);
    try testing.expectEqualStrings("p", names.items[3]);
    try testing.expectEqualStrings("em", names.items[4]);
}

test "an OPML outline tree" {
    // OPML carries all of its data in attributes -- an <outline> has no text
    // content -- and nests arbitrarily deep. This is the shape from the OPML
    // 2.0 specification's own subscriptionList.opml and states.opml.
    var r: Reader = .init(
        \\<?xml version="1.0" encoding="ISO-8859-1"?>
        \\<opml version="2.0">
        \\  <head><title>States</title><dateCreated>Tue, 15 Mar 2005 16:35:45 GMT</dateCreated></head>
        \\  <body>
        \\    <outline text="United States">
        \\      <outline text="Far West">
        \\        <outline text="California"/>
        \\        <outline text="Nevada"/>
        \\      </outline>
        \\    </outline>
        \\    <outline type="rss" text="Scripting News" xmlUrl="http://www.scripting.com/rss.xml" htmlUrl="http://www.scripting.com/"/>
        \\  </body>
        \\</opml>
    );

    var outlines: usize = 0;
    var deepest: usize = 0;
    var leaves: usize = 0;
    var feed_url: ?[]const u8 = null;
    while (true) {
        switch (try r.next()) {
            .eof => break,
            .start_element => |e| {
                if (!std.mem.eql(u8, e.name, "outline")) continue;
                outlines += 1;
                deepest = @max(deepest, r.depth);
                // An outline is data-in-attributes; the leaves are empty.
                if (e.self_closing) leaves += 1;
                if (e.attr("xmlUrl")) |u| feed_url = u;
                try testing.expect(e.attr("text") != null);
            },
            else => {},
        }
    }
    try testing.expectEqual(@as(usize, 5), outlines);
    try testing.expectEqual(@as(usize, 3), leaves);
    try testing.expectEqual(@as(usize, 5), deepest);
    try testing.expectEqualStrings("http://www.scripting.com/rss.xml", feed_url.?);
}

/// Condensed from the podcast-namespace specification's own example feed and
/// from feeds in the wild, covering the constructs an RSS 2.0 document with
/// the Podcasting 2.0 extensions actually puts in front of a parser.
const podcasting_2_0_example =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<?xml-stylesheet type="text/xsl" href="/style.xsl"?>
    \\<rss xmlns:podcast="https://podcastindex.org/namespace/1.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd" xmlns:content="http://purl.org/rss/1.0/modules/content/" xmlns:atom="http://www.w3.org/2005/Atom" version="2.0">
    \\  <channel>
    \\    <title>Podcasting 2.0 Namespace Example</title>
    \\    <atom:link href="https://example.com/feed.xml" rel="self" type="application/rss+xml"/>
    \\    <podcast:guid>y0ur-gu1d-g035-h3r3</podcast:guid>
    \\    <podcast:locked owner="owner@example.com">yes</podcast:locked>
    \\    <podcast:funding url="https://example.com/donate">Support the show &amp; friends!</podcast:funding>
    \\    <podcast:location rel="creator" geo="geo:30.2672,97.7431" osm="R113314" country="US">Austin, TX</podcast:location>
    \\    <itunes:category text="Technology">
    \\      <itunes:category text="Tech News"/>
    \\    </itunes:category>
    \\    <podcast:value type="lightning" method="keysend" suggested="0.00000015000">
    \\      <podcast:valueRecipient name="Host" type="node" address="036557ea56b3b86f08e3" split="40"/>
    \\      <podcast:valueRecipient name="Producer" type="node" address="03ae9f91a0cb8ff43840" split="60" fee="false"/>
    \\    </podcast:value>
    \\    <item>
    \\      <title>Episode 1 &#8212; the first one</title>
    \\      <content:encoded><![CDATA[<p>Show notes with <a href="https://example.com/?a=1&b=2">a link</a></p>]]></content:encoded>
    \\      <podcast:transcript url="https://example.com/ep1.vtt" type="text/vtt" language="en" rel="captions"/>
    \\      <podcast:person role="host" group="cast" img="https://example.com/p.jpg" href="https://example.com/host">Jane Host</podcast:person>
    \\      <podcast:soundbite startTime="73.0" duration="60.0">A clip</podcast:soundbite>
    \\      <podcast:season name="Egyptology">1</podcast:season>
    \\      <podcast:alternateEnclosure type="audio/mpeg" length="2490970" bitrate="128000" default="true">
    \\        <podcast:source uri="https://example.com/ep1.mp3"/>
    \\        <podcast:integrity type="sri" value="sha384-ExVqijgYHm15PqQqdXfW95x+Rs6C+d6E/ICxyQOeFevnxNLR/wtJNrNYTjIysUBo"/>
    \\      </podcast:alternateEnclosure>
    \\    </item>
    \\  </channel>
    \\</rss>
;

test "a Podcasting 2.0 feed" {
    const gpa = testing.allocator;
    var r: Reader = .init(podcasting_2_0_example);

    var elements: usize = 0;
    var cdata_sections: usize = 0;
    var max_seen_depth: usize = 0;
    var saw_stylesheet_pi = false;
    var recipient_splits: usize = 0;

    while (true) {
        const event = try r.next();
        max_seen_depth = @max(max_seen_depth, r.depth);
        switch (event) {
            .eof => break,
            .cdata => cdata_sections += 1,
            .pi => |pi| {
                if (std.mem.eql(u8, pi.target, "xml-stylesheet")) saw_stylesheet_pi = true;
            },
            .start_element => |e| {
                elements += 1;
                // Prefixes are surfaced as text, which is all a fixed
                // vocabulary like this one needs.
                if (nameIs(e.name, "valueRecipient")) {
                    try testing.expectEqualStrings("podcast", e.prefix().?);
                    _ = e.attr("split") orelse return error.MissingSplit;
                    recipient_splits += 1;
                }
                if (nameIs(e.name, "transcript")) {
                    try testing.expectEqualStrings(
                        "https://example.com/ep1.vtt",
                        e.attr("url").?,
                    );
                }
                // `itunes:category` nests inside itself, and the outer one is
                // not self-closing while the inner one is.
                if (nameIs(e.name, "category") and e.self_closing) {
                    try testing.expectEqualStrings("Tech News", e.attrLocal("text").?);
                }
            },
            else => {},
        }
    }

    // 23, not the 25 tag-like runs a grep would find: the `<p>` and `<a>`
    // inside the CDATA section are literal text, not markup.
    try testing.expectEqual(@as(usize, 23), elements);
    try testing.expectEqual(@as(usize, 1), cdata_sections);
    try testing.expectEqual(@as(usize, 2), recipient_splits);
    try testing.expect(saw_stylesheet_pi);
    // rss > channel > item > alternateEnclosure > source
    try testing.expectEqual(@as(usize, 5), max_seen_depth);

    // CDATA is literal: the ampersand inside the href is not an entity.
    var r2: Reader = .init(podcasting_2_0_example);
    const notes = while (true) {
        switch (try r2.next()) {
            .cdata => |c| break c,
            .eof => return error.NoCdata,
            else => {},
        }
    };
    try testing.expect(std.mem.indexOf(u8, notes, "?a=1&b=2") != null);

    // A numeric character reference in a title decodes to the character.
    const title = try decodeAlloc(gpa, "Episode 1 &#8212; the first one", .lenient, .text);
    defer gpa.free(title);
    try testing.expectEqualStrings("Episode 1 \u{2014} the first one", title);
}

test "HTML named entities are not XML entities" {
    // Real RSS feeds carry `&mdash;`, `&nbsp;` and friends freely, but XML
    // predefines only five names, so the three policies differ exactly here.
    const gpa = testing.allocator;
    const source = "Dave &mdash; Adam &amp; friends &#8212;";

    const lenient = try decodeAlloc(gpa, source, .lenient, .text);
    defer gpa.free(lenient);
    try testing.expectEqualStrings("Dave &mdash; Adam & friends \u{2014}", lenient);

    const as_html = try decodeAlloc(gpa, source, .html, .text);
    defer gpa.free(as_html);
    try testing.expectEqualStrings("Dave \u{2014} Adam & friends \u{2014}", as_html);

    try testing.expectError(error.UnknownEntity, decodeAlloc(gpa, "&mdash;", .strict, .text));
}

test "the html policy covers what feeds actually use" {
    const gpa = testing.allocator;
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "&nbsp;", "\u{a0}" },
        .{ "&mdash;&ndash;", "\u{2014}\u{2013}" },
        .{ "&lsquo;&rsquo;&ldquo;&rdquo;", "\u{2018}\u{2019}\u{201c}\u{201d}" },
        .{ "&hellip;", "\u{2026}" },
        .{ "&copy;&reg;&trade;", "\u{a9}\u{ae}\u{2122}" },
        .{ "&eacute;&uuml;&ntilde;&aring;", "\u{e9}\u{fc}\u{f1}\u{e5}" },
        .{ "&euro;&pound;&yen;&cent;", "\u{20ac}\u{a3}\u{a5}\u{a2}" },
        .{ "&deg;&plusmn;&frac12;&times;", "\u{b0}\u{b1}\u{bd}\u{d7}" },
        .{ "&alpha;&beta;&pi;&Omega;", "\u{3b1}\u{3b2}\u{3c0}\u{3a9}" },
        .{ "&larr;&rarr;&harr;", "\u{2190}\u{2192}\u{2194}" },
        .{ "&bull;&dagger;&sect;&para;", "\u{2022}\u{2020}\u{a7}\u{b6}" },
        // The five XML names still resolve, and win over the table.
        .{ "&lt;&gt;&amp;&quot;&apos;", "<>&\"'" },
    };
    for (cases) |case| {
        const got = try decodeAlloc(gpa, case[0], .html, .text);
        defer gpa.free(got);
        try testing.expectEqualStrings(case[1], got);
    }
}

test "CDATA is literal under every policy" {
    // Feeds overwhelmingly carry their HTML inside CDATA, where entities are
    // part of the payload rather than the XML. No policy may touch them.
    for ([_]EntityPolicy{ .lenient, .strict, .html }) |policy| {
        _ = policy;
        var r: Reader = .init("<a><![CDATA[<p>Dave &mdash; Adam &amp; friends</p>]]></a>");
        _ = try r.next();
        try testing.expectEqualStrings(
            "<p>Dave &mdash; Adam &amp; friends</p>",
            (try r.next()).cdata,
        );
    }
}

test "decoding is a single pass" {
    // Feeds that escape HTML into XML text — which is the majority — write
    // `&amp;mdash;`, and XML decoding turns that into the literal text
    // `&mdash;` belonging to the embedded HTML. Decoding runs once, left to
    // right, so `.html` cannot reach back into what `&amp;` just produced;
    // both policies must agree here. Verified across all 29,627 text nodes of
    // a 10 MB production feed, not just this case.
    const gpa = testing.allocator;
    for ([_]EntityPolicy{ .lenient, .html }) |policy| {
        const got = try decodeAlloc(gpa, "&amp;mdash; &amp;lt;p&amp;gt;", policy, .text);
        defer gpa.free(got);
        try testing.expectEqualStrings("&mdash; &lt;p&gt;", got);
    }
}

test "the html policy is still lenient about the genuinely unknown" {
    const gpa = testing.allocator;
    // `.html` adds names; it does not make the parser reject a document.
    const got = try decodeAlloc(gpa, "AT&T &notAnEntity; &mdash;", .html, .text);
    defer gpa.free(got);
    try testing.expectEqualStrings("AT&T &notAnEntity; \u{2014}", got);
}

test "html entity names are case sensitive" {
    const gpa = testing.allocator;
    // `&Alpha;` and `&alpha;` are different characters, and a name that only
    // exists in one case must not match the other.
    const got = try decodeAlloc(gpa, "&Alpha;&alpha;&MDASH;", .html, .text);
    defer gpa.free(got);
    try testing.expectEqualStrings("\u{391}\u{3b1}&MDASH;", got);
}

test "every html entity resolves to a valid character" {
    var buf: [64]u8 = undefined;
    for (html_entities.keys(), html_entities.values()) |name, cp| {
        try testing.expect(isValidXmlChar(cp));
        const reference = try std.fmt.bufPrint(&buf, "&{s};", .{name});
        const decoded = try decodeEntity(reference[1 .. reference.len - 1], .html);
        try testing.expectEqual(cp, decoded.codepoint);
        // And the same name is unknown under the other two policies.
        try testing.expectError(
            error.UnknownEntity,
            decodeEntity(reference[1 .. reference.len - 1], .strict),
        );
    }
    try testing.expectEqual(@as(usize, 248), html_entities.keys().len);
}

test {
    // Nothing in this file uses the stream reader, so without this its tests
    // would never be compiled.
    _ = stream;
}

test "fuzz: arbitrary input never crashes the parser" {
    try testing.fuzz({}, fuzzReader, .{});
}

test "fuzz: reading a document type never crashes the parser" {
    try testing.fuzz({}, fuzzDtd, .{});
}

/// The same idea as `fuzzReader`, pointed at the declarations.
///
/// The input is given a `<!DOCTYPE` and a document to be the type of, because
/// random bytes essentially never form either, and without them none of the
/// subset scanner, the content model compiler or entity expansion is reached
/// at all.
fn fuzzDtd(_: void, smith: *std.testing.Smith) !void {
    const gpa = testing.allocator;
    var buf: [4096]u8 = undefined;
    const len = smith.slice(&buf);

    var document: std.ArrayList(u8) = .empty;
    defer document.deinit(gpa);
    for ([_][]const u8{ "<!DOCTYPE ", buf[0..len], "><d a=\"&e;\">&e;</d>" }) |part| {
        document.appendSlice(gpa, part) catch return;
    }

    var r: Reader = .initDtd(gpa, document.items, .{});
    defer r.deinit();
    while (true) {
        const event = r.next() catch return;
        switch (event) {
            .eof => return,
            .start_element => |e| for (e.attributes) |a| {
                const value = e.attrAlloc(gpa, a.name, .lenient) catch return;
                if (value) |v| gpa.free(v);
            },
            .text, .cdata => |raw| {
                const decoded = decodeAlloc(gpa, raw, r.entityPolicy(.lenient), .text) catch return;
                gpa.free(decoded);
            },
            else => {},
        }
    }
}

fn fuzzReader(_: void, smith: *std.testing.Smith) !void {
    var buf: [4096]u8 = undefined;
    const len = smith.slice(&buf);
    var r: Reader = .init(buf[0..len]);
    while (true) {
        const event = r.next() catch return;
        switch (event) {
            .eof => return,
            .text, .cdata => |raw| {
                const decoded = decodeAlloc(testing.allocator, raw, .lenient, .text) catch return;
                testing.allocator.free(decoded);
            },
            else => {},
        }
    }
}

// -- Examples ----------------------------------------------------------------
//
// One test per public declaration, named after it, each written to be read as
// much as run. Zig does not compile code inside doc comments — a `///` block
// containing nonsense compiles perfectly happily — so an example that is meant
// to stay true has to be a test. These are those examples; the suite above is
// the thorough behavioural coverage.

test "Reader.init" {
    // A reader borrows the document; it copies nothing and owns nothing.
    var r: Reader = .init("<greeting>hello</greeting>");
    try testing.expectEqual(@as(usize, 0), r.depth);
    try testing.expectEqualStrings("greeting", (try r.next()).start_element.name);
}

test "Reader.next" {
    var r: Reader = .init("<a>text</a>");
    try testing.expectEqualStrings("a", (try r.next()).start_element.name);
    try testing.expectEqualStrings("text", (try r.next()).text);
    try testing.expectEqualStrings("a", (try r.next()).end_element);
    try testing.expectEqual(Event.eof, try r.next());
}

test "Reader.skipElement" {
    var r: Reader = .init("<root><boring><deep/></boring><wanted/></root>");
    _ = try r.next(); // <root>
    _ = try r.next(); // <boring>
    try r.skipElement(); // discards <boring> and everything inside it
    try testing.expectEqualStrings("wanted", (try r.next()).start_element.name);
}

test "Reader.textAlloc" {
    const gpa = testing.allocator;
    var r: Reader = .init("<p>one &amp; <b>two</b></p>");
    _ = try r.next(); // <p>
    const text = try r.textAlloc(gpa, .lenient);
    defer gpa.free(text);
    // Child elements are stepped over, but their text is kept.
    try testing.expectEqualStrings("one & two", text);
}

test "Reader.trimmedTextAlloc" {
    const gpa = testing.allocator;
    var r: Reader = .init("<title>\n  Spaced Out\n</title>");
    _ = try r.next();
    const title = try r.trimmedTextAlloc(gpa, .lenient);
    defer gpa.free(title);
    try testing.expectEqualStrings("Spaced Out", title);
}

test "Element.attr" {
    var r: Reader = .init("<segment bytes=\"102394\" number=\"1\"/>");
    const e = (try r.next()).start_element;
    // The value is raw: still encoded, and borrowed from the document.
    try testing.expectEqualStrings("1", e.attr("number").?);
    try testing.expect(e.attr("missing") == null);
}

test "Element.attrLocal" {
    var r: Reader = .init("<newznab:attr newznab:name=\"size\"/>");
    const e = (try r.next()).start_element;
    // Matches regardless of prefix, where `attr` would need the exact name.
    try testing.expectEqualStrings("size", e.attrLocal("name").?);
    try testing.expect(e.attr("name") == null);
}

test "Element.attrAlloc" {
    const gpa = testing.allocator;
    var r: Reader = .init("<file poster=\"Joe &lt;joe@example.com&gt;\"/>");
    const e = (try r.next()).start_element;
    const poster = (try e.attrAlloc(gpa, "poster", .lenient)).?;
    defer gpa.free(poster);
    try testing.expectEqualStrings("Joe <joe@example.com>", poster);
    try testing.expect(try e.attrAlloc(gpa, "absent", .lenient) == null);
}

test "Element.localName" {
    var r: Reader = .init("<podcast:transcript/>");
    const e = (try r.next()).start_element;
    try testing.expectEqualStrings("transcript", e.localName());
    try testing.expectEqualStrings("podcast", e.prefix().?);
}

test "Attribute.localName" {
    var r: Reader = .init("<a xmlns:podcast=\"urn:x\" plain=\"1\"/>");
    const e = (try r.next()).start_element;
    try testing.expectEqualStrings("podcast", e.attributes[0].localName());
    try testing.expectEqualStrings("xmlns", e.attributes[0].prefix().?);
    try testing.expectEqualStrings("plain", e.attributes[1].localName());
    try testing.expect(e.attributes[1].prefix() == null);
}

test "localNameOf" {
    try testing.expectEqualStrings("attr", localNameOf("newznab:attr"));
    try testing.expectEqualStrings("attr", localNameOf("attr"));
}

test "prefixOf" {
    try testing.expectEqualStrings("newznab", prefixOf("newznab:attr").?);
    try testing.expect(prefixOf("attr") == null);
}

test "nameIs" {
    // The usual way to match an element without caring how it was prefixed.
    try testing.expect(nameIs("podcast:transcript", "transcript"));
    try testing.expect(nameIs("transcript", "transcript"));
    try testing.expect(!nameIs("podcast:transcript", "podcast"));
}

test "isWhitespace" {
    // True for the indentation between elements, which is what makes it
    // possible to tell a pretty-printed document's filler from its content.
    try testing.expect(isWhitespace("\n    "));
    try testing.expect(isWhitespace(""));
    try testing.expect(!isWhitespace("  x  "));
}

test "needsDecode" {
    // A cheap check for whether decoding would change anything, so that the
    // common case can borrow rather than allocate.
    try testing.expect(!needsDecode("plain text", .text));
    try testing.expect(needsDecode("a &amp; b", .text));
    try testing.expect(needsDecode("crlf\r\n", .text)); // line endings normalize too
}

test "decodeAlloc" {
    const gpa = testing.allocator;
    const decoded = try decodeAlloc(gpa, "Caf&#233; &amp; Bar", .lenient, .text);
    defer gpa.free(decoded);
    try testing.expectEqualStrings("Caf\u{e9} & Bar", decoded);
}

test "decodeAppend" {
    // Appends rather than allocating, for accumulating several runs of text
    // into one buffer.
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try decodeAppend(gpa, &out, "one &amp; ", .lenient, .text);
    try decodeAppend(gpa, &out, "two &lt; three", .lenient, .text);
    try testing.expectEqualStrings("one & two < three", out.items);
}

test "escape" {
    // The inverse of decoding, for writing a document back out.
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try escape(&w, "a < b & c");
    try testing.expectEqualStrings("a &lt; b &amp; c", w.buffered());
}

test "sniffEncoding" {
    // Absent a declaration, XML says UTF-8.
    try testing.expectEqual(@as(?Encoding, .utf8), sniffEncoding("<a/>"));
    // `iso-8859-1` is windows-1252, as it is to a browser.
    try testing.expectEqual(
        @as(?Encoding, .windows_1252),
        sniffEncoding("<?xml version=\"1.0\" encoding=\"iso-8859-1\"?><a/>"),
    );
    // A label the Encoding Standard does not know.
    try testing.expectEqual(
        @as(?Encoding, null),
        sniffEncoding("<?xml version=\"1.0\" encoding=\"x-klingon\"?><a/>"),
    );
}

test "toUtf8" {
    const gpa = testing.allocator;
    const sjis = "<?xml version=\"1.0\" encoding=\"Shift_JIS\"?><a>\x82\xA0</a>";
    const utf8 = try toUtf8(gpa, sjis);
    // The result aliases the input when no conversion was needed, so compare
    // pointers before freeing, or use an arena.
    defer if (utf8.ptr != sjis.ptr) gpa.free(utf8);
    try testing.expect(std.mem.indexOf(u8, utf8, "<a>\u{3042}</a>") != null);

    const already = "<a>plain</a>";
    try testing.expectEqual(already.ptr, (try toUtf8(gpa, already)).ptr);
}

test "EntityPolicy" {
    const gpa = testing.allocator;
    const source = "AT&T &mdash; &amp; more";
    // .lenient leaves what it does not know; .html resolves the HTML names;
    // .strict refuses the document.
    const lenient = try decodeAlloc(gpa, source, .lenient, .text);
    defer gpa.free(lenient);
    try testing.expectEqualStrings("AT&T &mdash; & more", lenient);

    const as_html = try decodeAlloc(gpa, source, .html, .text);
    defer gpa.free(as_html);
    try testing.expectEqualStrings("AT&T \u{2014} & more", as_html);

    try testing.expectError(error.UnknownEntity, decodeAlloc(gpa, source, .strict, .text));
}

test "max_depth and max_attributes" {
    // Structural limits, so a hostile document meets an error rather than a
    // stack overflow. Real documents sit far below both.
    try testing.expect(max_depth >= 64);
    try testing.expect(max_attributes >= 16);

    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(testing.allocator);
    for (0..max_depth + 1) |_| try deep.appendSlice(testing.allocator, "<a>");
    var r: Reader = .init(deep.items);
    for (0..max_depth) |_| _ = try r.next();
    try testing.expectError(error.MaxDepthExceeded, r.next());
}
