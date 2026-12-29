// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
//
// SPDX-License-Identifier: MIT

//! Document type declarations: the internal subset, read.
//!
//! XML 1.0 (fifth edition), section 2.8 and following:
//! https://www.w3.org/TR/2008/REC-xml-20081126/#dt-doctype
//!
//! This module turns the body of a `<!DOCTYPE ... >` into declarations that
//! can be looked up -- elements and their content models, attribute lists and
//! their defaults, entities, and notations -- and provides the incremental
//! validator that checks a document against them.
//!
//! It reads only what the document itself carries. An external identifier is
//! recorded and never dereferenced, which is the whole of this parser's
//! defence against XXE: there is no code path here that opens a file or a
//! socket, so there is nothing for a hostile `SYSTEM` identifier to reach.
//!
//! Everything borrows from the document, apart from the tables that index it
//! and the bit sets a content model compiles to, which live in an arena freed
//! by `Dtd.deinit`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const chars = @import("chars.zig");

/// Positions in a single content model. A model is a handful of names in
/// every real DTD; the cap is here so that a hostile one is an error rather
/// than an allocation the size of the document.
pub const max_content_positions = 4096;

/// How deep a parameter entity may nest while the internal subset is read.
pub const max_parameter_entity_depth = 16;

pub const Error = error{
    /// The `<!DOCTYPE ...>` body is not a name, an optional external
    /// identifier, and an optional bracketed subset.
    InvalidDoctype,
    /// A markup declaration inside the internal subset does not parse.
    InvalidDeclaration,
    /// An `<!ELEMENT>` content model does not parse.
    InvalidContentModel,
    /// A content model with more element occurrences than
    /// `max_content_positions`.
    ContentModelTooLarge,
    /// A parameter entity referring to itself, directly or through others.
    RecursiveParameterEntity,
} || Allocator.Error;

/// A `PUBLIC` or `SYSTEM` identifier, recorded and never dereferenced.
pub const ExternalId = struct {
    public: ?[]const u8 = null,
    system: ?[]const u8 = null,
};

/// A declared entity.
pub const Entity = struct {
    name: []const u8,
    value: union(enum) {
        /// The replacement text as written between the quotes, with nothing
        /// expanded yet: character references and nested entity references
        /// are resolved where the entity is used, not where it is declared.
        internal: []const u8,
        /// Named, never fetched. `notation` is set for an unparsed entity,
        /// the `NDATA` form.
        external: struct { id: ExternalId, notation: ?[]const u8 = null },
    },
};

/// What a name between `&` and `;` resolves to. The answer distinguishes "no
/// such declaration" from "declared, and not something that can become text",
/// because the two deserve different treatment: the first may be an ordinary
/// stray ampersand, the second is a document asking for a file.
pub const Resolution = union(enum) {
    /// No entity of that name is declared.
    undeclared,
    /// Replacement text, still to be expanded.
    text: []const u8,
    /// Declared as external, which this parser will not fetch.
    external,
    /// Declared with `NDATA`, which is not character data at all.
    unparsed,
};

pub const AttType = union(enum) {
    cdata,
    id,
    idref,
    idrefs,
    entity,
    entities,
    nmtoken,
    nmtokens,
    /// `NOTATION (a|b)`: the value must be one of these notation names.
    notation: []const []const u8,
    /// `(a|b)`: the value must be one of these name tokens.
    enumeration: []const []const u8,
};

pub const Default = union(enum) {
    required,
    implied,
    /// `#FIXED "v"`: the attribute takes this value, and a start tag that
    /// gives it any other value is invalid.
    fixed: []const u8,
    /// A plain default: supplied to every start tag that omits it.
    value: []const u8,

    /// The literal an omitted attribute takes, if it takes one. Still raw:
    /// entity references in it are resolved when the value is decoded, the
    /// same as for an attribute the document actually wrote.
    pub fn literal(d: Default) ?[]const u8 {
        return switch (d) {
            .fixed, .value => |v| v,
            .required, .implied => null,
        };
    }
};

pub const AttDef = struct {
    name: []const u8,
    type: AttType,
    default: Default,
};

/// What an element may contain.
pub const ContentSpec = union(enum) {
    /// `EMPTY`: no children and no character data, not even whitespace.
    empty,
    /// `ANY`: anything declared.
    any,
    /// `(#PCDATA)` or `(#PCDATA|a|b)*`. The slice is the names allowed
    /// alongside the character data, in declaration order, and is empty for
    /// the text-only form. Mixed content is unordered and unbounded, so it
    /// needs no automaton.
    mixed: []const []const u8,
    /// A model of child elements, compiled.
    children: Model,
};

pub const ElementDecl = struct {
    name: []const u8,
    content: ContentSpec,
    /// The content specification as written, borrowed from the declaration.
    ///
    /// A compiled model is an automaton and has no way back to the text it
    /// came from, and the text is what a diagnostic wants to quote: "does not
    /// allow <para> here" is worth much less than the same with `(title,
    /// para+)` beside it.
    source: []const u8,
};

/// A content model compiled to a position automaton.
///
/// Each occurrence of a name in the model is a *position*, and the automaton's
/// state is the set of positions that may match next. Building it is Glushkov's
/// construction: `first` is where a match may start, `follow[p]` is what may
/// come after position `p`, and `last` is where a match may legally stop. The
/// value of doing it this way rather than by backtracking is that a pull parser
/// can carry one bit set per open element and decide each child as it arrives,
/// without buffering the children or risking exponential time on a model
/// written to provoke it.
pub const Model = struct {
    /// The name matched at each position.
    names: []const []const u8,
    /// `u64`s per bit set, so that one can be sliced out of a flat array.
    words: usize,
    first: []const u64,
    last: []const u64,
    /// `words` entries per position, flattened.
    follow: []const u64,
    /// True when the model matches no children at all.
    nullable: bool,

    pub fn followOf(m: Model, position: usize) []const u64 {
        return m.follow[position * m.words ..][0..m.words];
    }

    /// How many `u64`s a `Cursor` over this model needs.
    pub fn scratchWords(m: Model) usize {
        return 2 * m.words;
    }

    /// A cursor over this model, using storage the caller provides, which is
    /// what lets a consumer keep one per open element without allocating.
    /// `scratch` must be at least `scratchWords()` long.
    pub fn cursor(m: *const Model, scratch: []u64) Cursor {
        var c: Cursor = .{
            .model = m,
            .current = scratch[0..m.words],
            .matched = scratch[m.words..][0..m.words],
            .started = false,
        };
        c.reset();
        return c;
    }

    /// Walks a content model one child at a time.
    ///
    /// This answers what the model says and nothing about what to do when the
    /// answer is no: `accept` reports whether a name may appear here, and
    /// `complete` whether the model may stop where it has got to. Turning
    /// either "no" into a validity error is the caller's business, which is
    /// how this library stops at declarations and leaves the verdict to
    /// whatever is validating.
    pub const Cursor = struct {
        model: *const Model,
        /// Positions that may match the next child.
        current: []u64,
        /// Positions matched by the most recent child.
        matched: []u64,
        started: bool,

        pub fn reset(c: *Cursor) void {
            @memcpy(c.current, c.model.first);
            @memset(c.matched, 0);
            c.started = false;
        }

        /// Advances over a child element. False means the model does not allow
        /// that name here, and leaves the cursor untouched.
        pub fn accept(c: *Cursor, name: []const u8) bool {
            var any = false;
            var next_matched: [max_scratch_words]u64 = undefined;
            const matched = next_matched[0..c.model.words];
            @memset(matched, 0);

            for (c.model.names, 0..) |candidate, position| {
                if (!bitIsSet(c.current, position)) continue;
                if (!std.mem.eql(u8, candidate, name)) continue;
                bitSet(matched, position);
                any = true;
            }
            if (!any) return false;

            @memset(c.current, 0);
            for (0..c.model.names.len) |position| {
                if (bitIsSet(matched, position)) bitUnion(c.current, c.model.followOf(position));
            }
            @memcpy(c.matched, matched);
            c.started = true;
            return true;
        }

        /// True when the model is satisfied by what it has seen so far.
        pub fn complete(c: *const Cursor) bool {
            if (!c.started) return c.model.nullable;
            return bitIntersects(c.matched, c.model.last);
        }
    };
};

/// Enough for `max_content_positions` bits, which is the widest model this
/// module will compile, so a cursor's working set needs no allocation.
const max_scratch_words = max_content_positions / 64;

/// The declarations of one document type.
pub const Dtd = struct {
    arena: std.heap.ArenaAllocator,
    /// The name of the element the document type declares, which is also the
    /// only element a valid document may have as its root.
    name: []const u8,
    /// The external subset, named and not read.
    external: ?ExternalId,
    /// True when the document type names an external subset, and so the
    /// declarations here are only part of the story.
    incomplete: bool,
    elements: std.StringArrayHashMapUnmanaged(ElementDecl),
    attlists: std.StringArrayHashMapUnmanaged([]const AttDef),
    general: std.StringArrayHashMapUnmanaged(Entity),
    parameter: std.StringArrayHashMapUnmanaged(Entity),
    notations: std.StringArrayHashMapUnmanaged(ExternalId),
    /// The widest model in the document type, which is how big a validator's
    /// per-element bit sets have to be.
    max_words: usize,

    /// Reads the body of a `<!DOCTYPE ... >` -- everything between `<!DOCTYPE`
    /// and the `>` that closes it, which is what `Reader` reports as a
    /// `doctype` event.
    ///
    /// Slices in the result borrow from `body`, so it must outlive the `Dtd`.
    pub fn parse(gpa: Allocator, body: []const u8) Error!Dtd {
        var dtd: Dtd = .{
            .arena = .init(gpa),
            .name = "",
            .external = null,
            .incomplete = false,
            .elements = .empty,
            .attlists = .empty,
            .general = .empty,
            .parameter = .empty,
            .notations = .empty,
            .max_words = 0,
        };
        errdefer dtd.arena.deinit();

        var i = chars.skipSpace(body, 0);
        const name_start = i;
        while (i < body.len and !chars.isDeclNameEnd(body[i])) : (i += 1) {}
        dtd.name = body[name_start..i];
        if (dtd.name.len == 0) return error.InvalidDoctype;

        i = chars.skipSpace(body, i);
        if (std.mem.startsWith(u8, body[i..], "PUBLIC") or
            std.mem.startsWith(u8, body[i..], "SYSTEM"))
        {
            dtd.external = try parseExternalId(body, &i);
            dtd.incomplete = true;
            i = chars.skipSpace(body, i);
        }

        if (i < body.len and body[i] == '[') {
            const end = try findSubsetEnd(body, i + 1);
            try dtd.parseDeclarations(body[i + 1 .. end], 0);
            i = chars.skipSpace(body, end + 1);
        }
        if (i != body.len) return error.InvalidDoctype;

        return dtd;
    }

    pub fn deinit(dtd: *Dtd) void {
        dtd.arena.deinit();
        dtd.* = undefined;
    }

    /// What `&name;` resolves to, for text and attribute values alike.
    pub fn resolve(dtd: *const Dtd, name: []const u8) Resolution {
        const e = dtd.general.get(name) orelse return .undeclared;
        return switch (e.value) {
            .internal => |text| .{ .text = text },
            .external => |x| if (x.notation != null) .unparsed else .external,
        };
    }

    pub fn element(dtd: *const Dtd, name: []const u8) ?ElementDecl {
        return dtd.elements.get(name);
    }

    pub fn attributes(dtd: *const Dtd, element_name: []const u8) ?[]const AttDef {
        return dtd.attlists.get(element_name);
    }

    /// The declaration of one attribute of one element, or null.
    pub fn attribute(dtd: *const Dtd, element_name: []const u8, name: []const u8) ?AttDef {
        const defs = dtd.attlists.get(element_name) orelse return null;
        for (defs) |d| {
            if (std.mem.eql(u8, d.name, name)) return d;
        }
        return null;
    }

    // -- the internal subset ------------------------------------------------

    /// Reads a run of markup declarations. `depth` counts parameter entity
    /// expansions, which are the only way this recurses.
    fn parseDeclarations(dtd: *Dtd, text: []const u8, depth: usize) Error!void {
        var i: usize = 0;
        while (true) {
            i = chars.skipSpace(text, i);
            if (i >= text.len) return;
            const rest = text[i..];

            // A parameter entity reference stands in for whole declarations,
            // which is the only place the internal subset may use one.
            if (rest[0] == '%') {
                if (depth >= max_parameter_entity_depth) return error.RecursiveParameterEntity;
                const semi = std.mem.indexOfScalarPos(u8, text, i + 1, ';') orelse
                    return error.InvalidDeclaration;
                const pe = dtd.parameter.get(text[i + 1 .. semi]) orelse {
                    // Declared in the external subset, which was not read. The
                    // document type is incomplete, and saying so is the honest
                    // answer -- guessing at what it would have expanded to is
                    // not.
                    dtd.incomplete = true;
                    i = semi + 1;
                    continue;
                };
                switch (pe.value) {
                    .internal => |body| try dtd.parseDeclarations(body, depth + 1),
                    .external => dtd.incomplete = true,
                }
                i = semi + 1;
                continue;
            }

            if (std.mem.startsWith(u8, rest, "<!--")) {
                const end = std.mem.indexOfPos(u8, text, i + 4, "-->") orelse
                    return error.InvalidDeclaration;
                i = end + 3;
            } else if (std.mem.startsWith(u8, rest, "<?")) {
                const end = std.mem.indexOfPos(u8, text, i + 2, "?>") orelse
                    return error.InvalidDeclaration;
                i = end + 2;
            } else if (std.mem.startsWith(u8, rest, "<!ELEMENT")) {
                i += "<!ELEMENT".len;
                try dtd.parseElementDecl(text, &i);
            } else if (std.mem.startsWith(u8, rest, "<!ATTLIST")) {
                i += "<!ATTLIST".len;
                try dtd.parseAttlistDecl(text, &i);
            } else if (std.mem.startsWith(u8, rest, "<!ENTITY")) {
                i += "<!ENTITY".len;
                try dtd.parseEntityDecl(text, &i);
            } else if (std.mem.startsWith(u8, rest, "<!NOTATION")) {
                i += "<!NOTATION".len;
                try dtd.parseNotationDecl(text, &i);
            } else {
                return error.InvalidDeclaration;
            }
        }
    }

    fn parseElementDecl(dtd: *Dtd, text: []const u8, i: *usize) Error!void {
        const gpa = dtd.arena.allocator();
        const name = try takeDeclName(text, i);
        const spec_start = chars.skipSpace(text, i.*);
        const content = try dtd.parseContentSpec(text, i);
        const source = std.mem.trim(u8, text[spec_start..i.*], chars.whitespace);
        try closeDeclaration(text, i);
        // XML says an element may be declared only once. Rather than reject a
        // document over it, the first declaration stands, which is how a
        // duplicate entity is treated too.
        const slot = try dtd.elements.getOrPut(gpa, name);
        if (!slot.found_existing) slot.value_ptr.* = .{
            .name = name,
            .content = content,
            .source = source,
        };
        if (content == .children) dtd.max_words = @max(dtd.max_words, content.children.words);
    }

    fn parseAttlistDecl(dtd: *Dtd, text: []const u8, i: *usize) Error!void {
        const gpa = dtd.arena.allocator();
        const element_name = try takeDeclName(text, i);

        var defs: std.ArrayList(AttDef) = .empty;
        // Several `<!ATTLIST>` declarations may name the same element, and
        // their definitions accumulate.
        if (dtd.attlists.get(element_name)) |existing| {
            try defs.appendSlice(gpa, existing);
        }

        while (true) {
            i.* = chars.skipSpace(text, i.*);
            if (i.* >= text.len) return error.InvalidDeclaration;
            if (text[i.*] == '>') {
                i.* += 1;
                break;
            }
            const def = try dtd.parseAttDef(text, i);
            // The first declaration of an attribute wins, as for elements.
            for (defs.items) |seen| {
                if (std.mem.eql(u8, seen.name, def.name)) break;
            } else try defs.append(gpa, def);
        }

        try dtd.attlists.put(gpa, element_name, defs.items);
    }

    fn parseAttDef(dtd: *Dtd, text: []const u8, i: *usize) Error!AttDef {
        const gpa = dtd.arena.allocator();
        const name = try takeDeclName(text, i);

        i.* = chars.skipSpace(text, i.*);
        if (i.* >= text.len) return error.InvalidDeclaration;

        const att_type: AttType = if (text[i.*] == '(')
            .{ .enumeration = try parseNameGroup(gpa, text, i) }
        else blk: {
            const keyword = try takeDeclName(text, i);
            if (std.mem.eql(u8, keyword, "CDATA")) break :blk .cdata;
            if (std.mem.eql(u8, keyword, "ID")) break :blk .id;
            if (std.mem.eql(u8, keyword, "IDREF")) break :blk .idref;
            if (std.mem.eql(u8, keyword, "IDREFS")) break :blk .idrefs;
            if (std.mem.eql(u8, keyword, "ENTITY")) break :blk .entity;
            if (std.mem.eql(u8, keyword, "ENTITIES")) break :blk .entities;
            if (std.mem.eql(u8, keyword, "NMTOKEN")) break :blk .nmtoken;
            if (std.mem.eql(u8, keyword, "NMTOKENS")) break :blk .nmtokens;
            if (std.mem.eql(u8, keyword, "NOTATION")) {
                i.* = chars.skipSpace(text, i.*);
                if (i.* >= text.len or text[i.*] != '(') return error.InvalidDeclaration;
                break :blk .{ .notation = try parseNameGroup(gpa, text, i) };
            }
            return error.InvalidDeclaration;
        };

        i.* = chars.skipSpace(text, i.*);
        if (i.* >= text.len) return error.InvalidDeclaration;
        const default: Default = if (text[i.*] == '#') blk: {
            i.* += 1;
            const keyword = try takeDeclName(text, i);
            if (std.mem.eql(u8, keyword, "REQUIRED")) break :blk .required;
            if (std.mem.eql(u8, keyword, "IMPLIED")) break :blk .implied;
            if (std.mem.eql(u8, keyword, "FIXED")) {
                break :blk .{ .fixed = try takeLiteral(text, i) };
            }
            return error.InvalidDeclaration;
        } else .{ .value = try takeLiteral(text, i) };

        return .{ .name = name, .type = att_type, .default = default };
    }

    fn parseEntityDecl(dtd: *Dtd, text: []const u8, i: *usize) Error!void {
        const gpa = dtd.arena.allocator();

        i.* = chars.skipSpace(text, i.*);
        if (i.* >= text.len) return error.InvalidDeclaration;
        const is_parameter = text[i.*] == '%';
        if (is_parameter) i.* += 1;

        const name = try takeDeclName(text, i);
        i.* = chars.skipSpace(text, i.*);
        if (i.* >= text.len) return error.InvalidDeclaration;

        var entity: Entity = .{ .name = name, .value = undefined };
        if (text[i.*] == '"' or text[i.*] == '\'') {
            entity.value = .{ .internal = try takeLiteral(text, i) };
        } else {
            const id = try parseExternalId(text, i);
            var notation: ?[]const u8 = null;
            const after = chars.skipSpace(text, i.*);
            if (std.mem.startsWith(u8, text[after..], "NDATA")) {
                i.* = after + "NDATA".len;
                notation = try takeDeclName(text, i);
            }
            entity.value = .{ .external = .{ .id = id, .notation = notation } };
        }
        try closeDeclaration(text, i);

        // "If the same entity is declared more than once, the first
        // declaration encountered is binding" -- XML 1.0 section 4.2.
        var map = if (is_parameter) &dtd.parameter else &dtd.general;
        const slot = try map.getOrPut(gpa, name);
        if (!slot.found_existing) slot.value_ptr.* = entity;
    }

    fn parseNotationDecl(dtd: *Dtd, text: []const u8, i: *usize) Error!void {
        const gpa = dtd.arena.allocator();
        const name = try takeDeclName(text, i);
        const id = try parseExternalId(text, i);
        try closeDeclaration(text, i);
        const slot = try dtd.notations.getOrPut(gpa, name);
        if (!slot.found_existing) slot.value_ptr.* = id;
    }

    // -- content models -----------------------------------------------------

    fn parseContentSpec(dtd: *Dtd, text: []const u8, i: *usize) Error!ContentSpec {
        const gpa = dtd.arena.allocator();
        i.* = chars.skipSpace(text, i.*);
        if (i.* >= text.len) return error.InvalidContentModel;

        if (std.mem.startsWith(u8, text[i.*..], "EMPTY")) {
            i.* += "EMPTY".len;
            return .empty;
        }
        if (std.mem.startsWith(u8, text[i.*..], "ANY")) {
            i.* += "ANY".len;
            return .any;
        }
        if (text[i.*] != '(') return error.InvalidContentModel;

        // `(#PCDATA ...)` is mixed content and `(a, b)` is a children model,
        // and which one it is can only be told by looking past the bracket.
        const after_paren = chars.skipSpace(text, i.* + 1);
        if (std.mem.startsWith(u8, text[after_paren..], "#PCDATA")) {
            i.* = after_paren + "#PCDATA".len;
            return .{ .mixed = try parseMixedTail(gpa, text, i) };
        }

        // The intermediate position sets are O(model^2) in the worst case and
        // are dead the moment the automaton is built, so they get an arena
        // that is thrown away rather than the one the `Dtd` keeps.
        var scratch: std.heap.ArenaAllocator = .init(dtd.arena.child_allocator);
        defer scratch.deinit();

        var builder: ModelBuilder = .{
            .arena = gpa,
            .scratch = scratch.allocator(),
            .text = text,
            .i = i.*,
        };
        const node = try builder.parseParticle();
        i.* = builder.i;
        return .{ .children = try builder.compile(node) };
    }

    /// The rest of `(#PCDATA | a | b)*` after `#PCDATA`.
    fn parseMixedTail(gpa: Allocator, text: []const u8, i: *usize) Error![]const []const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        while (true) {
            i.* = chars.skipSpace(text, i.*);
            if (i.* >= text.len) return error.InvalidContentModel;
            switch (text[i.*]) {
                ')' => {
                    i.* += 1;
                    // `(#PCDATA)` may stand alone; anything richer must be
                    // starred, because mixed content is unordered and
                    // repeatable by definition.
                    if (i.* < text.len and text[i.*] == '*') {
                        i.* += 1;
                    } else if (names.items.len != 0) {
                        return error.InvalidContentModel;
                    }
                    return names.items;
                },
                '|' => {
                    i.* += 1;
                    i.* = chars.skipSpace(text, i.*);
                    try names.append(gpa, try takeDeclName(text, i));
                },
                else => return error.InvalidContentModel,
            }
        }
    }
};

// -- scanning helpers -------------------------------------------------------

/// The `]` that closes an internal subset, found without being fooled by one
/// inside a quoted literal, a comment, or a conditional section.
fn findSubsetEnd(body: []const u8, start: usize) Error!usize {
    var i = start;
    var nesting: usize = 0;
    while (i < body.len) {
        switch (body[i]) {
            '"', '\'' => {
                const end = std.mem.indexOfScalarPos(u8, body, i + 1, body[i]) orelse
                    return error.InvalidDoctype;
                i = end + 1;
            },
            '<' => {
                if (std.mem.startsWith(u8, body[i..], "<!--")) {
                    i = (std.mem.indexOfPos(u8, body, i + 4, "-->") orelse
                        return error.InvalidDoctype) + 3;
                } else {
                    if (std.mem.startsWith(u8, body[i..], "<![")) nesting += 1;
                    i += 1;
                }
            },
            ']' => {
                if (nesting == 0) return i;
                nesting -= 1;
                i += 1;
            },
            else => i += 1,
        }
    }
    return error.InvalidDoctype;
}

fn parseExternalId(text: []const u8, i: *usize) Error!ExternalId {
    i.* = chars.skipSpace(text, i.*);
    if (std.mem.startsWith(u8, text[i.*..], "PUBLIC")) {
        i.* += "PUBLIC".len;
        const public = try takeLiteral(text, i);
        // A notation may stop after the public identifier; an external entity
        // or document type may not, but accepting both here costs nothing and
        // the distinction is not one a consumer of this library can act on.
        const after = chars.skipSpace(text, i.*);
        if (after < text.len and (text[after] == '"' or text[after] == '\'')) {
            return .{ .public = public, .system = try takeLiteral(text, i) };
        }
        return .{ .public = public };
    }
    if (std.mem.startsWith(u8, text[i.*..], "SYSTEM")) {
        i.* += "SYSTEM".len;
        return .{ .system = try takeLiteral(text, i) };
    }
    return error.InvalidDeclaration;
}

/// A quoted literal, returned without its quotes.
fn takeLiteral(text: []const u8, i: *usize) Error![]const u8 {
    i.* = chars.skipSpace(text, i.*);
    if (i.* >= text.len) return error.InvalidDeclaration;
    const quote = text[i.*];
    if (quote != '"' and quote != '\'') return error.InvalidDeclaration;
    const start = i.* + 1;
    const end = std.mem.indexOfScalarPos(u8, text, start, quote) orelse
        return error.InvalidDeclaration;
    i.* = end + 1;
    return text[start..end];
}

fn takeDeclName(text: []const u8, i: *usize) Error![]const u8 {
    i.* = chars.skipSpace(text, i.*);
    const start = i.*;
    while (i.* < text.len and !chars.isDeclNameEnd(text[i.*])) : (i.* += 1) {}
    if (i.* == start) return error.InvalidDeclaration;
    return text[start..i.*];
}

/// `(a | b | c)`, used by both `NOTATION` and enumerated attribute types.
fn parseNameGroup(gpa: Allocator, text: []const u8, i: *usize) Error![]const []const u8 {
    if (i.* >= text.len or text[i.*] != '(') return error.InvalidDeclaration;
    i.* += 1;
    var names: std.ArrayList([]const u8) = .empty;
    while (true) {
        try names.append(gpa, try takeDeclName(text, i));
        i.* = chars.skipSpace(text, i.*);
        if (i.* >= text.len) return error.InvalidDeclaration;
        switch (text[i.*]) {
            '|' => i.* += 1,
            ')' => {
                i.* += 1;
                return names.items;
            },
            else => return error.InvalidDeclaration,
        }
    }
}

fn closeDeclaration(text: []const u8, i: *usize) Error!void {
    i.* = chars.skipSpace(text, i.*);
    if (i.* >= text.len or text[i.*] != '>') return error.InvalidDeclaration;
    i.* += 1;
}

// -- content model compilation ----------------------------------------------

/// Bit sets are flat `u64` arrays rather than `std.DynamicBitSet`, because a
/// content model needs many of them, all the same width, and slicing them out
/// of one allocation is both cheaper and what lets a validator hold one per
/// open element without a second level of indirection.
fn bitWords(n: usize) usize {
    return (n + 63) / 64;
}

fn bitSet(bits: []u64, i: usize) void {
    bits[i >> 6] |= @as(u64, 1) << @truncate(i);
}

pub fn bitIsSet(bits: []const u64, i: usize) bool {
    return bits[i >> 6] & (@as(u64, 1) << @truncate(i)) != 0;
}

fn bitUnion(dst: []u64, src: []const u64) void {
    for (dst, src) |*d, s| d.* |= s;
}

pub fn bitAny(bits: []const u64) bool {
    for (bits) |w| {
        if (w != 0) return true;
    }
    return false;
}

/// True when the two sets share a position, which is how a validator asks
/// whether a model may stop where it has got to.
pub fn bitIntersects(a: []const u64, b: []const u64) bool {
    for (a, b) |x, y| {
        if (x & y != 0) return true;
    }
    return false;
}

/// Parses a children content model and compiles it to a `Model`.
const ModelBuilder = struct {
    /// The `Dtd`'s arena: what the finished automaton is allocated from.
    arena: Allocator,
    /// Thrown away once the automaton is built.
    scratch: Allocator,
    text: []const u8,
    i: usize,
    names: std.ArrayList([]const u8) = .empty,

    const Occurrence = enum { one, optional, star, plus };

    const Node = struct {
        kind: union(enum) {
            /// An occurrence of a name, identified by its position.
            leaf: usize,
            sequence: []Node,
            choice: []Node,
        },
        occurrence: Occurrence,
    };

    /// `cp ::= (Name | choice | seq) ('?' | '*' | '+')?`
    fn parseParticle(b: *ModelBuilder) Error!Node {
        b.i = chars.skipSpace(b.text, b.i);
        if (b.i >= b.text.len) return error.InvalidContentModel;
        if (b.text[b.i] == '(') return b.parseGroup();

        const name = takeDeclName(b.text, &b.i) catch return error.InvalidContentModel;
        if (b.names.items.len >= max_content_positions) return error.ContentModelTooLarge;
        const position = b.names.items.len;
        try b.names.append(b.arena, name);
        return .{ .kind = .{ .leaf = position }, .occurrence = b.takeOccurrence() };
    }

    /// A bracketed group, which is a choice or a sequence depending on which
    /// separator it uses. Mixing the two is not a model XML can read.
    fn parseGroup(b: *ModelBuilder) Error!Node {
        b.i += 1; // '('
        var items: std.ArrayList(Node) = .empty;
        var separator: ?u8 = null;

        while (true) {
            try items.append(b.scratch, try b.parseParticle());
            b.i = chars.skipSpace(b.text, b.i);
            if (b.i >= b.text.len) return error.InvalidContentModel;
            switch (b.text[b.i]) {
                '|', ',' => |c| {
                    if (separator) |s| {
                        if (s != c) return error.InvalidContentModel;
                    } else separator = c;
                    b.i += 1;
                },
                ')' => {
                    b.i += 1;
                    break;
                },
                else => return error.InvalidContentModel,
            }
        }

        // A group of one is the particle itself, unless that particle already
        // carries an occurrence indicator -- `(a*)+` is not `a+`.
        if (items.items.len == 1 and items.items[0].occurrence == .one) {
            var node = items.items[0];
            node.occurrence = b.takeOccurrence();
            return node;
        }
        return .{
            .kind = if (separator == '|')
                .{ .choice = items.items }
            else
                .{ .sequence = items.items },
            .occurrence = b.takeOccurrence(),
        };
    }

    fn takeOccurrence(b: *ModelBuilder) Occurrence {
        if (b.i >= b.text.len) return .one;
        const occurrence: Occurrence = switch (b.text[b.i]) {
            '?' => .optional,
            '*' => .star,
            '+' => .plus,
            else => return .one,
        };
        b.i += 1;
        return occurrence;
    }

    /// Glushkov's construction: every position gets a `follow` set, and the
    /// model as a whole gets the set of positions a match may start at and the
    /// set it may end at.
    fn compile(b: *ModelBuilder, node: Node) Error!Model {
        const n = b.names.items.len;
        if (n == 0) return error.InvalidContentModel;
        const words = bitWords(n);

        const follow = try b.arena.alloc(u64, n * words);
        @memset(follow, 0);

        var state: Compilation = .{ .builder = b, .words = words, .follow = follow };
        const sets = try state.walk(node);

        // Every intermediate set lives in the scratch arena, the root's two
        // included, so they have to be copied out before that arena goes.
        const first = try b.arena.dupe(u64, sets.first);
        const last = try b.arena.dupe(u64, sets.last);

        return .{
            .names = b.names.items,
            .words = words,
            .first = first,
            .last = last,
            .follow = follow,
            .nullable = sets.nullable,
        };
    }

    const Sets = struct { nullable: bool, first: []u64, last: []u64 };

    const Compilation = struct {
        builder: *ModelBuilder,
        words: usize,
        follow: []u64,

        fn empty(c: Compilation) Error![]u64 {
            const bits = try c.builder.scratch.alloc(u64, c.words);
            @memset(bits, 0);
            return bits;
        }

        fn followOf(c: Compilation, position: usize) []u64 {
            return c.follow[position * c.words ..][0..c.words];
        }

        /// Adds `src` to the follow set of every position in `positions`.
        fn extend(c: Compilation, positions: []const u64, src: []const u64) void {
            for (0..c.builder.names.items.len) |p| {
                if (bitIsSet(positions, p)) bitUnion(c.followOf(p), src);
            }
        }

        fn walk(c: Compilation, node: Node) Error!Sets {
            var sets: Sets = switch (node.kind) {
                .leaf => |position| blk: {
                    const first = try c.empty();
                    const last = try c.empty();
                    bitSet(first, position);
                    bitSet(last, position);
                    break :blk .{ .nullable = false, .first = first, .last = last };
                },
                .sequence => |items| try c.sequence(items),
                .choice => |items| try c.choice(items),
            };

            switch (node.occurrence) {
                .one => {},
                .optional => sets.nullable = true,
                .star, .plus => {
                    // Repetition is the only thing that makes a model loop:
                    // whatever could end it may now be followed by whatever
                    // could begin it.
                    c.extend(sets.last, sets.first);
                    if (node.occurrence == .star) sets.nullable = true;
                },
            }
            return sets;
        }

        fn sequence(c: Compilation, items: []Node) Error!Sets {
            const children = try c.builder.scratch.alloc(Sets, items.len);
            for (items, children) |item, *child| child.* = try c.walk(item);

            const first = try c.empty();
            const last = try c.empty();
            var nullable = true;

            // A sequence may start inside its second item only if its first
            // can match nothing, and so on.
            for (children) |child| {
                bitUnion(first, child.first);
                if (!child.nullable) {
                    nullable = false;
                    break;
                }
            }
            var k = children.len;
            while (k > 0) {
                k -= 1;
                bitUnion(last, children[k].last);
                if (!children[k].nullable) break;
            }

            // What may follow item `i` is what may begin item `i+1`, plus what
            // may begin `i+2` when `i+1` can be skipped, and so on.
            for (children, 0..) |child, i| {
                const tail = try c.empty();
                for (children[i + 1 ..]) |next| {
                    bitUnion(tail, next.first);
                    if (!next.nullable) break;
                }
                c.extend(child.last, tail);
            }

            return .{ .nullable = nullable, .first = first, .last = last };
        }

        fn choice(c: Compilation, items: []Node) Error!Sets {
            const first = try c.empty();
            const last = try c.empty();
            var nullable = false;
            for (items) |item| {
                const child = try c.walk(item);
                bitUnion(first, child.first);
                bitUnion(last, child.last);
                nullable = nullable or child.nullable;
            }
            return .{ .nullable = nullable, .first = first, .last = last };
        }
    };
};

// -- tests ------------------------------------------------------------------

const testing = std.testing;

test "a document type that names an external subset and declares nothing" {
    // D-Bus introspection, as GNOME ships it. The identifiers are recorded,
    // the resource behind them is not fetched, and the document type knows it
    // is only part of the story.
    var dtd: Dtd = try .parse(testing.allocator,
        \\node PUBLIC
        \\'-//freedesktop//DTD D-BUS Object Introspection 1.0//EN'
        \\'http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd'
    );
    defer dtd.deinit();

    try testing.expectEqualStrings("node", dtd.name);
    try testing.expectEqualStrings(
        "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN",
        dtd.external.?.public.?,
    );
    try testing.expectEqualStrings(
        "http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd",
        dtd.external.?.system.?,
    );
    try testing.expect(dtd.incomplete);
    try testing.expectEqual(@as(usize, 0), dtd.elements.count());
}

test "element declarations and their content models" {
    // The shape of the ISBN International RangeMessage, which is the one
    // document in the test corpus carrying a real internal subset.
    var dtd: Dtd = try .parse(testing.allocator,
        \\ISBNRangeMessage [
        \\<!ELEMENT ISBNRangeMessage (MessageDate, EAN.UCCPrefixes) >
        \\<!ELEMENT EAN.UCCPrefixes (EAN.UCC+) >
        \\<!ELEMENT EAN.UCC (Prefix, Agency, Rules?) >
        \\<!ELEMENT Prefix (#PCDATA) >
        \\<!ELEMENT Empty EMPTY>
        \\<!ELEMENT Anything ANY>
        \\]
    );
    defer dtd.deinit();

    try testing.expectEqualStrings("ISBNRangeMessage", dtd.name);
    // Nothing external was named, so these declarations are the whole of it.
    try testing.expect(!dtd.incomplete);
    try testing.expectEqual(@as(usize, 6), dtd.elements.count());

    try testing.expect(dtd.element("Empty").?.content == .empty);
    try testing.expect(dtd.element("Anything").?.content == .any);
    // The text a model was written as is kept, because a diagnostic about a
    // model is close to useless without it.
    try testing.expectEqualStrings("(EAN.UCC+)", dtd.element("EAN.UCCPrefixes").?.source);
    try testing.expectEqualStrings("(MessageDate, EAN.UCCPrefixes)", dtd.element("ISBNRangeMessage").?.source);
    // A dot is an ordinary name character, so `EAN.UCC` is one name.
    try testing.expectEqualStrings("EAN.UCC", dtd.element("EAN.UCCPrefixes").?.content.children.names[0]);

    // `(#PCDATA)` with nothing beside it is text-only mixed content.
    const prefix = dtd.element("Prefix").?.content;
    try testing.expect(prefix == .mixed);
    try testing.expectEqual(@as(usize, 0), prefix.mixed.len);
}

/// Runs a sequence of child names past a model, reporting where it stopped
/// and whether the model was satisfied there.
fn walk(model: *const Model, children: []const []const u8) struct { accepted: usize, complete: bool } {
    var scratch: [64]u64 = undefined;
    var cursor = model.cursor(scratch[0..model.scratchWords()]);
    for (children, 0..) |child, i| {
        if (!cursor.accept(child)) return .{ .accepted = i, .complete = cursor.complete() };
    }
    return .{ .accepted = children.len, .complete = cursor.complete() };
}

test "a sequence model accepts its sequence and nothing else" {
    var dtd: Dtd = try .parse(
        testing.allocator,
        "d [<!ELEMENT d (a, b?, c)>]",
    );
    defer dtd.deinit();
    const model = &dtd.element("d").?.content.children;

    // The optional particle may be taken or skipped.
    try testing.expectEqual(true, walk(model, &.{ "a", "b", "c" }).complete);
    try testing.expectEqual(true, walk(model, &.{ "a", "c" }).complete);
    // Stopping early leaves the model unsatisfied rather than rejecting a
    // child, which is a different kind of "no" and worth telling apart.
    try testing.expectEqual(false, walk(model, &.{"a"}).complete);
    // A child the model does not allow here is refused at its own index.
    try testing.expectEqual(@as(usize, 1), walk(model, &.{ "a", "z" }).accepted);
    try testing.expectEqual(@as(usize, 0), walk(model, &.{ "b", "c" }).accepted);
    // And an empty sequence does not satisfy a model that requires `a`.
    try testing.expectEqual(false, walk(model, &.{}).complete);
}

test "repetition loops, and the two repetition operators differ about empty" {
    var dtd: Dtd = try .parse(
        testing.allocator,
        "d [<!ELEMENT d (a+)><!ELEMENT e (a*)><!ELEMENT f ((a|b)*, c)>]",
    );
    defer dtd.deinit();

    const plus = &dtd.element("d").?.content.children;
    try testing.expectEqual(true, walk(plus, &.{ "a", "a", "a" }).complete);
    // `+` is the whole of the difference: one or more, never none.
    try testing.expectEqual(false, walk(plus, &.{}).complete);

    const star = &dtd.element("e").?.content.children;
    try testing.expectEqual(true, walk(star, &.{}).complete);
    try testing.expectEqual(true, walk(star, &.{ "a", "a" }).complete);

    // A starred choice followed by a required particle: the positions inside
    // the star follow each other, and also lead out of it.
    const mixed = &dtd.element("f").?.content.children;
    try testing.expectEqual(true, walk(mixed, &.{ "a", "b", "a", "c" }).complete);
    try testing.expectEqual(true, walk(mixed, &.{"c"}).complete);
    try testing.expectEqual(false, walk(mixed, &.{ "a", "b" }).complete);
    try testing.expectEqual(@as(usize, 2), walk(mixed, &.{ "a", "c", "b" }).accepted);
}

test "the same name in two places is two positions" {
    // `(a, a)` must accept exactly two, which a model that collapsed the name
    // to one state could not tell from `(a+)`.
    var dtd: Dtd = try .parse(testing.allocator, "d [<!ELEMENT d (a, a)>]");
    defer dtd.deinit();
    const model = &dtd.element("d").?.content.children;

    try testing.expectEqual(@as(usize, 2), model.names.len);
    try testing.expectEqual(true, walk(model, &.{ "a", "a" }).complete);
    try testing.expectEqual(false, walk(model, &.{"a"}).complete);
    try testing.expectEqual(@as(usize, 2), walk(model, &.{ "a", "a", "a" }).accepted);
}

test "a group of one keeps an inner occurrence indicator" {
    // `(a*)` is not `a`, and `((a)*)` is not `(a)`. Flattening a group of one
    // is only safe when that one carries no indicator of its own.
    var dtd: Dtd = try .parse(
        testing.allocator,
        "d [<!ELEMENT d ((a*), b)>]",
    );
    defer dtd.deinit();
    const model = &dtd.element("d").?.content.children;
    try testing.expectEqual(true, walk(model, &.{"b"}).complete);
    try testing.expectEqual(true, walk(model, &.{ "a", "a", "b" }).complete);
}

test "mixed content lists what may appear beside the text" {
    var dtd: Dtd = try .parse(
        testing.allocator,
        "d [<!ELEMENT d (#PCDATA | em | strong)*>]",
    );
    defer dtd.deinit();
    const mixed = dtd.element("d").?.content.mixed;
    try testing.expectEqual(@as(usize, 2), mixed.len);
    try testing.expectEqualStrings("em", mixed[0]);
    try testing.expectEqualStrings("strong", mixed[1]);
}

test "mixed content with children must be starred" {
    // `(#PCDATA|a)` without the `*` is not a model XML allows, because mixed
    // content is unordered and repeatable by definition.
    try testing.expectError(
        error.InvalidContentModel,
        Dtd.parse(testing.allocator, "d [<!ELEMENT d (#PCDATA|a)>]"),
    );
}

test "attribute definitions, their types and their defaults" {
    var dtd: Dtd = try .parse(testing.allocator,
        \\d [
        \\<!ATTLIST img
        \\  src      CDATA          #REQUIRED
        \\  alt      CDATA          #IMPLIED
        \\  id       ID             #IMPLIED
        \\  ref      IDREF          #IMPLIED
        \\  refs     IDREFS         #IMPLIED
        \\  kind     (photo|drawing) "photo"
        \\  version  NMTOKEN        #FIXED "1"
        \\  data     ENTITY         #IMPLIED
        \\  how      NOTATION (gif|png) #IMPLIED>
        \\]
    );
    defer dtd.deinit();

    const defs = dtd.attributes("img").?;
    try testing.expectEqual(@as(usize, 9), defs.len);
    try testing.expect(dtd.attribute("img", "src").?.type == .cdata);
    try testing.expect(dtd.attribute("img", "src").?.default == .required);
    try testing.expect(dtd.attribute("img", "alt").?.default == .implied);
    try testing.expect(dtd.attribute("img", "id").?.type == .id);
    try testing.expect(dtd.attribute("img", "refs").?.type == .idrefs);
    try testing.expect(dtd.attribute("img", "data").?.type == .entity);

    const kind = dtd.attribute("img", "kind").?;
    try testing.expectEqualStrings("drawing", kind.type.enumeration[1]);
    try testing.expectEqualStrings("photo", kind.default.value);
    try testing.expectEqualStrings("photo", kind.default.literal().?);

    const version = dtd.attribute("img", "version").?;
    try testing.expectEqualStrings("1", version.default.fixed);
    try testing.expect(version.type == .nmtoken);

    try testing.expectEqualStrings("png", dtd.attribute("img", "how").?.type.notation[1]);
    // #REQUIRED and #IMPLIED supply nothing, which is how a start tag that
    // omits them is left alone.
    try testing.expect(dtd.attribute("img", "src").?.default.literal() == null);
    try testing.expect(dtd.attribute("img", "unknown") == null);
}

test "several attribute lists for one element accumulate" {
    // Two `<!ATTLIST>` declarations naming the same element add up, and where
    // they collide the first one binds.
    var dtd: Dtd = try .parse(testing.allocator,
        \\d [
        \\<!ATTLIST p class CDATA #IMPLIED>
        \\<!ATTLIST p id CDATA #IMPLIED class CDATA "second">
        \\]
    );
    defer dtd.deinit();
    try testing.expectEqual(@as(usize, 2), dtd.attributes("p").?.len);
    try testing.expect(dtd.attribute("p", "class").?.default == .implied);
}

test "entity declarations, and what a reference to each resolves to" {
    var dtd: Dtd = try .parse(testing.allocator,
        \\d [
        \\<!ENTITY company "Example &amp; Co.">
        \\<!ENTITY boilerplate "&company;, all rights reserved">
        \\<!ENTITY logo SYSTEM "logo.png" NDATA png>
        \\<!ENTITY chapter SYSTEM "chapter.xml">
        \\<!ENTITY % layout "<!ELEMENT page EMPTY>">
        \\%layout;
        \\<!NOTATION png SYSTEM "image/png">
        \\]
    );
    defer dtd.deinit();

    // An internal entity keeps its replacement text as written: the `&amp;`
    // in it is resolved where the entity is used, not where it is declared.
    try testing.expectEqualStrings("Example &amp; Co.", dtd.resolve("company").text);
    try testing.expectEqualStrings("&company;, all rights reserved", dtd.resolve("boilerplate").text);

    // The two kinds of external declaration are told apart, because a
    // reference to each is wrong in a different way.
    try testing.expect(dtd.resolve("logo") == .unparsed);
    try testing.expect(dtd.resolve("chapter") == .external);
    try testing.expect(dtd.resolve("nothing") == .undeclared);
    // A parameter entity is a separate namespace, and `&layout;` is not it.
    try testing.expect(dtd.resolve("layout") == .undeclared);

    // `%layout;` was expanded where it stood, so the declaration inside it
    // took effect.
    try testing.expect(dtd.element("page").?.content == .empty);
    try testing.expectEqualStrings("image/png", dtd.notations.get("png").?.system.?);
}

test "the first declaration of an entity binds" {
    // XML 1.0 section 4.2: a repeated declaration is not an error, and the
    // first one wins.
    var dtd: Dtd = try .parse(testing.allocator,
        \\d [<!ENTITY a "first"><!ENTITY a "second">]
    );
    defer dtd.deinit();
    try testing.expectEqualStrings("first", dtd.resolve("a").text);
}

test "a parameter entity declared in the subset that was not read" {
    // `%external;` names something only the external subset could define.
    // Skipping it and admitting the document type is incomplete is the honest
    // answer; guessing at what it would have expanded to is not.
    var dtd: Dtd = try .parse(testing.allocator,
        \\d SYSTEM "d.dtd" [<!ELEMENT d EMPTY>%external;]
    );
    defer dtd.deinit();
    try testing.expect(dtd.incomplete);
    try testing.expect(dtd.element("d") != null);
}

test "comments and processing instructions inside the subset are skipped" {
    var dtd: Dtd = try .parse(testing.allocator,
        \\d [
        \\<!-- a comment containing <!ELEMENT trap EMPTY> and a ] bracket -->
        \\<?target data?>
        \\<!ELEMENT d EMPTY>
        \\]
    );
    defer dtd.deinit();
    try testing.expectEqual(@as(usize, 1), dtd.elements.count());
    try testing.expect(dtd.element("trap") == null);
}

test "a bracket inside a literal does not end the subset" {
    var dtd: Dtd = try .parse(testing.allocator,
        \\d [<!ENTITY bracket "a ] bracket"><!ELEMENT d EMPTY>]
    );
    defer dtd.deinit();
    try testing.expectEqualStrings("a ] bracket", dtd.resolve("bracket").text);
    try testing.expect(dtd.element("d") != null);
}

test "declarations that do not parse are rejected" {
    // Which of the three errors comes back says how far the scanner got, and
    // is worth pinning: a content model that does not parse is a different
    // complaint from a subset that never closes.
    const cases = [_]struct { []const u8, anyerror }{
        .{ "d [<!ELEMENT>]", error.InvalidDeclaration }, // no name
        .{ "d [<!ELEMENT d>]", error.InvalidContentModel }, // no content spec
        .{ "d [<!ELEMENT d (a,b>]", error.InvalidContentModel }, // unclosed model
        .{ "d [<!ELEMENT d (a,b|c)>]", error.InvalidContentModel }, // both separators
        .{ "d [<!ELEMENT d ()>]", error.InvalidContentModel }, // no positions
        .{ "d [<!ATTLIST p a BOGUS #IMPLIED>]", error.InvalidDeclaration },
        .{ "d [<!ATTLIST p a CDATA #BOGUS>]", error.InvalidDeclaration },
        .{ "d [<!ENTITY a>]", error.InvalidDeclaration }, // no value
        .{ "d [<!WIDGET d>]", error.InvalidDeclaration }, // not a declaration
        .{ "d [<!ELEMENT d EMPTY>", error.InvalidDoctype }, // unterminated subset
        .{ "", error.InvalidDoctype }, // not even a name
        .{ "d [] trailing", error.InvalidDoctype }, // something after the subset
    };
    for (cases) |case| {
        const body, const expected = case;
        try testing.expectError(expected, Dtd.parse(testing.allocator, body));
    }
}

test "a model larger than the cap is an error rather than an allocation" {
    const gpa = testing.allocator;
    var model: std.ArrayList(u8) = .empty;
    defer model.deinit(gpa);
    try model.appendSlice(gpa, "d [<!ELEMENT d (a");
    for (0..max_content_positions) |_| try model.appendSlice(gpa, ",a");
    try model.appendSlice(gpa, ")>]");
    try testing.expectError(error.ContentModelTooLarge, Dtd.parse(gpa, model.items));
}

test "a parameter entity cannot expand forever" {
    // Self-reference is caught by the depth cap rather than running until
    // memory is gone.
    try testing.expectError(
        error.RecursiveParameterEntity,
        Dtd.parse(testing.allocator, "d [<!ENTITY % a \"%a;\">%a;]"),
    );
}
