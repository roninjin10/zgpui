// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! What one element's style comes to: the declarations that won, and what
//! they resolve to.
//!
//! Nothing in this file names a document. The cascade needs a tree to decide
//! *which* declarations win -- that is `match.zig`, which is generic over an
//! adapter for exactly that reason -- but once they have won, finishing them
//! is a transformation on text. `var()` is substituted, a shorthand that held
//! one is expanded at last, `inherit` and `initial` are answered from the
//! parent and from the property table, and an element that said nothing takes
//! what CSS says it takes. None of that asks anything about a tree, and
//! keeping it where it cannot is what stops the DOM seam widening.
//!
//! ## Two halves, and why they are two
//!
//! `Winners` is the cascade's answer: for every property, which declaration
//! won, as the document wrote it. `Specified` is what that comes to for one
//! element, with the parent's `Specified` in hand.
//!
//! They are separate because the first is reusable scratch and the second is
//! not. A walk down a document fills one `Winners` over and over, while it
//! has to keep a `Specified` for every element on the path from the root --
//! a child's `inherit` is answered out of its parent's, and a value may be a
//! slice of the parent's arena.
//!
//! ## What is here, and what is not
//!
//! These are **specified values, as text**. `font-size: 1.5em` comes back as
//! `1.5em`, not as pixels: turning that into a length needs the parent's
//! computed size, and turning `width: 50%` into one needs a containing block,
//! which is layout's to know. What this settles is everything that can be
//! settled without measuring anything -- which is every question about where
//! a value *came from*, and is most of what goes wrong.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const custom = @import("custom.zig");
const declaration = @import("declaration.zig");
const properties = @import("properties.zig");
const stylesheet = @import("stylesheet.zig");
const media = @import("media.zig");
const values = @import("values.zig");
const color = @import("values/color.zig");
const split = @import("values/split.zig");
const syntax = @import("syntax.zig");

/// One property's winning declaration, and what it was written as.
pub const Winner = struct {
    /// The declaration itself: its text, and the band it won in.
    match: stylesheet.Match,
    /// The property the document actually wrote: this longhand's own id
    /// when it was written as itself, and the shorthand's when a shorthand
    /// set it.
    from: properties.Id,
    /// Whether `match.value` is still the *shorthand's* whole text.
    ///
    /// True where a shorthand held a `var()`, which cannot be expanded
    /// until it is substituted -- so the text goes to every longhand the
    /// shorthand could set and each of them says so. And true for a
    /// shorthand whose longhands have to be built -- a `background` of
    /// several layers, an elliptical `border-radius` -- because that is text
    /// that exists nowhere in the sheet: the cascade allocates nothing, so
    /// building it waits for `resolve` and the element's arena, exactly as
    /// substitution does.
    ///
    /// It is not a question about whether substitution is needed. A
    /// longhand written as itself may hold a `var()` too; that is
    /// `css.custom.holdsVar` on the value, and this stays false.
    pending: bool,

    /// The shorthand whose unexpanded text this is, or null when
    /// `match.value` is this property's own value.
    pub fn pendingShorthand(self: Winner) ?properties.Id {
        return if (self.pending) self.from else null;
    }
};

/// What one element's declarations came to, before anything is resolved.
///
/// A dense array rather than a map, because whatever reads this reads most
/// of it: an indexed load is one instruction where a hash probe is several
/// and a branch. It is scratch, reused down a document rather than allocated
/// per element -- a couple of kilobytes against a hundred and fifty probes
/// an element.
///
/// Nothing in here is resolved. A winner's value is still the text the
/// document wrote, so `var()` is unsubstituted and `inherit` is the word
/// `inherit`; this says which declaration won, which is the question the
/// cascade answers and the only one it does. `resolve` is what finishes it.
pub const Winners = struct {
    gpa: Allocator,
    /// The winning declaration per property **per origin**.
    ///
    /// Per origin and not simply the best, because `revert` asks what the
    /// value would have been had the current origin said nothing -- so the
    /// runner-up it wants is not the second-best declaration, it is the
    /// best one from somewhere else. Keeping a slot for each origin is the
    /// only arrangement that answers it without walking the rules again,
    /// and it is four slots rather than four passes.
    ///
    /// Only ever longhands. A shorthand sets the longhands it names and
    /// then is gone, so `won(.margin)` is always null and `margin` is four
    /// answers rather than one -- which is what a shorthand means.
    slots: [properties.count][origin_count]Slot = @splat(@splat(.{})),
    /// Which fill of `slots` is the live one. See `Slot`.
    gen: u32 = 1,
    /// The custom properties that won, ready to hand to `custom.substitute`.
    ///
    /// A list because they are not in the property enum -- their names are
    /// open-ended, so there is no index to be dense over -- and parallel to
    /// `bands` rather than carrying its own copy of the match, so that
    /// `map` can hand back a `custom.Map` over it without copying. The two
    /// are indexed together: anything appending to one appends to the other.
    entries: std.ArrayList(custom.Map.Entry) = .empty,
    /// What each of `entries` won at, same order, same length.
    bands: std.ArrayList(stylesheet.Match) = .empty,
    /// Everything offered for this element, in the order it came: each
    /// block with the band it was offered at, and each single declaration.
    ///
    /// Kept for `revert-layer`, which asks what would have won with a layer
    /// taken away -- and a layer is not something the per-origin slots
    /// remember. A slot per layer would be sixty-five times the array for a
    /// keyword almost nothing uses, so instead the offers are replayed with
    /// the layer left out, which costs a list of slices per element and a
    /// second read of the blocks only when a `revert-layer` actually wins.
    offers: std.ArrayList(Offered) = .empty,
    /// The sheets the winners came from, for the `@property` registrations
    /// in them. `Engine.winners` sets it; a `Winners` filled by hand has
    /// none, and every custom property in it is then an unregistered one.
    sheets: []const *const stylesheet.Stylesheet = &.{},

    pub fn init(gpa: Allocator) Winners {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Winners) void {
        self.entries.deinit(self.gpa);
        self.bands.deinit(self.gpa);
        self.offers.deinit(self.gpa);
        self.* = undefined;
    }

    /// Empty it for the next element, keeping the memory.
    ///
    /// Stamping a new generation rather than clearing, because the array is
    /// tens of kilobytes and an element is styled in a few microseconds --
    /// clearing it per element would be most of the work of styling one.
    pub fn reset(self: *Winners) void {
        self.gen +%= 1;
        if (self.gen == 0) {
            // Wrapped. Every slot still holds whatever generation it was
            // last written at, and one of them could be zero, so this is
            // the one time the array really is cleared.
            self.slots = @splat(@splat(.{}));
            self.gen = 1;
        }
        self.entries.clearRetainingCapacity();
        self.bands.clearRetainingCapacity();
        self.offers.clearRetainingCapacity();
        self.sheets = &.{};
    }

    /// The registration in force for a custom property: the last valid
    /// `@property` for it, across the sheets in the order they were given.
    ///
    /// *Valid* includes what the parser could not check, which is whether
    /// the initial value fits the syntax. One that does not is passed over,
    /// as CSS passes over the whole rule, and an earlier one stays in force.
    pub fn registration(self: *const Winners, name: []const u8) ?*const stylesheet.Registration {
        var found: ?*const stylesheet.Registration = null;
        for (self.sheets) |sheet| {
            for (sheet.registrations) |*r| {
                if (!std.mem.eql(u8, r.name, name)) continue;
                if (r.initial) |v| if (!values.registered.accepts(&r.syntax, v)) continue;
                found = r;
            }
        }
        return found;
    }

    /// One property's winner, or null when nothing said.
    ///
    /// Asking after a shorthand always answers null: ask its longhands.
    pub fn won(self: *const Winners, id: properties.Id) ?Winner {
        return self.bestOf(id, null);
    }

    /// What would have won had `from` and every origin above it said
    /// nothing -- which is what `revert` asks. CSS Cascade §7.4 calls it
    /// rolling back to the earlier origin, and *earlier* is the word that
    /// matters: excluding only `from` and leaving the origins above it in
    /// play is not a smaller cascade but a different one, and two
    /// declarations of `revert` in different origins then send each other
    /// back and forth for ever.
    ///
    /// Strictly below, so each roll-back lands on a lower origin than the
    /// one before and the walk cannot fail to end.
    pub fn wonBelow(self: *const Winners, id: properties.Id, from: stylesheet.Origin) ?Winner {
        return self.bestOf(id, @backingInt(from));
    }

    /// The best of a property's per-origin slots, below `ceiling`.
    ///
    /// Folding four slots rather than keeping a fifth that mirrors them:
    /// one array cannot fall out of step with itself, and four comparisons
    /// on a read that happens once per property per element is nothing
    /// beside the bug a second array invites.
    fn bestOf(self: *const Winners, id: properties.Id, ceiling: ?u3) ?Winner {
        var best: ?Winner = null;
        for (self.slots[@backingInt(id)], 0..) |slot, o| {
            if (slot.gen != self.gen) continue;
            if (ceiling) |c| if (o >= c) continue;
            if (best) |b| {
                if (stylesheet.wins(slot.winner.match, b.match)) best = slot.winner;
            } else best = slot.winner;
        }
        return best;
    }

    /// The winner's text, as the document wrote it.
    pub fn get(self: *const Winners, id: properties.Id) ?[]const u8 {
        const w = self.won(id) orelse return null;
        return w.match.value;
    }

    /// The custom properties, as `custom.substitute` wants them.
    pub fn map(self: *const Winners) custom.Map {
        return .{ .entries = self.entries.items };
    }

    /// What would have won had the declarations `excluded` names said
    /// nothing. See `Exclusion`.
    pub fn wonExcluding(self: *const Winners, id: properties.Id, excluded: Exclusion) ?Winner {
        if (excluded.floor == null and excluded.attached == null) return self.bestOf(id, excluded.ceiling);
        var replay: Replay = .{ .target = id, .excluded = excluded };
        for (self.offers.items) |o| {
            if (o.block) |block| {
                feed(block, o.band, &replay) catch unreachable;
            } else if (o.id == id) {
                replay.offerFrom(id, o.band, id, false) catch unreachable;
            }
        }
        return replay.best;
    }

    /// What would have won for the custom property `name` had the
    /// declarations `excluded` names said nothing: `wonExcluding` for a
    /// name the property table does not have, and so always by replay.
    pub fn customExcluding(self: *const Winners, name: []const u8, excluded: Exclusion) ?stylesheet.Match {
        var replay: ReplayCustom = .{ .name = name, .excluded = excluded };
        for (self.offers.items) |o| {
            if (o.block) |block| feed(block, o.band, &replay) catch unreachable;
        }
        return replay.best;
    }

    /// Read one block, offering everything in it at `band`.
    pub fn take(self: *Winners, block: []const u8, band: stylesheet.Match) Allocator.Error!void {
        try self.offers.append(self.gpa, .{ .block = block, .band = band });
        try feed(block, band, self);
    }

    /// One block's declarations, each offered to `sink` as the longhands it
    /// sets: the one reading of a block that both the cascade and a replay
    /// of it go through, so the two cannot come to read it differently.
    fn feed(block: []const u8, band: stylesheet.Match, sink: anytype) !void {
        var it = declaration.iterate(block);
        var order: u32 = 0;
        while (it.next()) |decl| : (order += 1) {
            var candidate = band;
            candidate.value = decl.value;
            candidate.important = decl.important;
            candidate.order = order;

            if (custom.isCustomName(decl.name)) {
                // What a custom property means cannot be decided here -- it
                // depends on where it is used -- but which of two
                // declarations of one wins is still the cascade, so the
                // loser is dropped now rather than left for the substituter
                // to pick between.
                try sink.offerCustom(decl.name, candidate);
                continue;
            }

            const id = identify(decl) orelse continue;

            // A longhand goes straight in, *unvalidated*, which is a
            // decision and not an oversight. `expand` would reject
            // `margin-left: 2p*` -- CSS drops an invalid declaration at
            // parse time, so the correct cascade there is that an earlier
            // `margin: 1px` wins -- but `property` has never validated
            // anything, and two cascades in one library that disagree about
            // a value is worse than one that is uniformly permissive. What
            // a value means is `resolve`'s question; this one only says
            // which declaration won.
            if (!properties.def(id).isShorthand()) {
                try sink.offerFrom(id, candidate, id, false);
                continue;
            }

            var buf: [properties.shorthand.max_longhands]properties.Set = undefined;
            switch (properties.expand(id, decl.value, &buf)) {
                .set => |list| for (list) |part| {
                    candidate.value = part.value;
                    try sink.offerFrom(part.id, candidate, id, false);
                },
                // A value holding `var()` cannot be expanded yet: which
                // longhands a shorthand sets is a question about text that
                // does not exist until substitution. So it goes to *every*
                // longhand it could set, carrying the shorthand it came
                // from -- and `resolve` substitutes and expands that text
                // to find this longhand's part of it.
                //
                // Putting it in the shorthand's own slot instead was the
                // first thing tried and was wrong, because a later
                // declaration that *can* be expanded fills the longhands
                // and never touches the shorthand -- so the array held
                // `margin: var(--a)` and `margin-left: auto` at once, two
                // winners for one property. The fuzzer found it by running
                // `property` beside this and comparing.
                //
                // A value whose longhands have to be built goes the same
                // way: a layered `background`, an elliptical
                // `border-radius`. It is known to be good, but what it sets
                // each longhand to has to be built, and the cascade builds
                // nothing; `resolve` has the arena for it.
                .pending, .build => for (properties.def(id).longhands) |lh| {
                    try sink.offerFrom(lh, candidate, id, true);
                },
                // And a shorthand nothing can read sets nothing. This is
                // the one place `winners` and `property` differ, and they
                // cannot be made to agree: `property(.., "margin")` hands
                // back the unreadable text, and there is no longhand for
                // this to hand it back *as*.
                .invalid => {},
            }
        }
    }

    /// Which property a declaration names, read the way `find` reads one.
    ///
    /// With regard to case, which is what `find` does and what resvg does
    /// and what CSS does not -- `properties.byName` folds, because the
    /// table is CSS's, so the fold has to be undone here. The two cascades
    /// disagreeing about whether `filL:red` is a declaration of `fill` is
    /// exactly the kind of quiet difference this is trying not to have, and
    /// the fuzzer found this one by running them side by side. When the
    /// case rule becomes a profile flag it moves in both places at once.
    ///
    /// The escape path is separate because it has to be linear: `\66 ill`
    /// is `fill` and there is no table a spelling like that can be looked
    /// up in. It is taken only for a name that holds a backslash, which is
    /// no name anybody writes.
    fn identify(decl: declaration.Iterator.Item) ?properties.Id {
        if (!decl.escaped) {
            const id = properties.byName(decl.name) orelse return null;
            return if (std.mem.eql(u8, decl.name, properties.name(id))) id else null;
        }
        for (0..properties.count) |i| {
            const id: properties.Id = @fromBackingInt(@intCast(i));
            if (decl.named(properties.name(id), .exact)) return id;
        }
        return null;
    }

    pub fn offer(self: *Winners, id: properties.Id, candidate: stylesheet.Match) Allocator.Error!void {
        try self.offers.append(self.gpa, .{ .id = id, .band = candidate });
        return self.offerFrom(id, candidate, id, false);
    }

    fn offerFrom(
        self: *Winners,
        id: properties.Id,
        candidate: stylesheet.Match,
        from: properties.Id,
        pending: bool,
    ) Allocator.Error!void {
        const slot = &self.slots[@backingInt(id)][@backingInt(candidate.origin)];
        const w: Winner = .{ .match = candidate, .from = from, .pending = pending };
        if (slot.gen == self.gen) {
            if (stylesheet.wins(candidate, slot.winner.match)) slot.winner = w;
        } else slot.* = .{ .gen = self.gen, .winner = w };
    }

    /// The same comparison over a list, because custom names have no index.
    ///
    /// Linear, and deliberately: a page declaring more than a handful of
    /// custom properties on one element is not a thing that happens, and a
    /// map here would cost a hash of every name on every element to save
    /// nothing.
    fn offerCustom(
        self: *Winners,
        name: []const u8,
        candidate: stylesheet.Match,
    ) Allocator.Error!void {
        for (self.entries.items, self.bands.items) |*had, *band| {
            if (!std.mem.eql(u8, had.name, name)) continue;
            if (stylesheet.wins(candidate, band.*)) {
                had.value = candidate.value;
                band.* = candidate;
            }
            return;
        }
        try self.entries.append(self.gpa, .{ .name = name, .value = candidate.value });
        errdefer _ = self.entries.pop();
        try self.bands.append(self.gpa, candidate);
    }
};

/// How many origins a declaration can come from. See `stylesheet.Origin`.
const origin_count = @typeInfo(stylesheet.Origin).@"enum".field_names.len;

/// One thing offered to `Winners`: a block and the band it was offered at,
/// or, where `block` is null, one declaration of `id` whose value is the
/// band's.
const Offered = struct {
    block: ?[]const u8 = null,
    id: properties.Id = @fromBackingInt(@intCast(0)),
    band: stylesheet.Match,
};

/// Which declarations a rolled-back cascade leaves out.
///
/// What `revert` and `revert-layer` accumulate as one gives way to the next.
/// Every roll-back only ever leaves out more, and leaves out the declaration
/// that was winning, so a chain of them always ends.
pub const Exclusion = struct {
    /// `revert`: this origin and every one above it, CSS Cascade §7.3.4.
    ceiling: ?u3 = null,
    /// `revert-layer`: everything from the start of this declaration's
    /// layer upwards, CSS Cascade §7.3.5 -- "as if no rules were specified
    /// in the current cascade layer, or between its normal and important
    /// levels". So an important `revert-layer` rolls back below the layer's
    /// *normal* declarations too, not just its important ones.
    floor: ?stylesheet.Match = null,
    /// `revert-layer` in a `style` attribute, which the same section makes
    /// the exception: it leaves out the element-attached declarations of
    /// that origin and nothing else, so an important one rolls back to the
    /// important rules below it rather than past them.
    attached: ?stylesheet.Origin = null,

    pub fn allows(self: Exclusion, c: stylesheet.Match) bool {
        if (self.ceiling) |ceiling| if (@backingInt(c.origin) >= ceiling) return false;
        if (self.attached) |o| if (c.element_attached and c.origin == o) return false;
        if (self.floor) |f| {
            var start = f;
            start.important = false;
            if (c.level() != start.level()) return c.level() < start.level();
            // The same origin, normal: below the layer, and not attached to
            // the element, which sorts above every layer.
            return !c.element_attached and c.layer < f.layer;
        }
        return true;
    }
};

/// The cascade run again for one property, with some of it left out.
const Replay = struct {
    target: properties.Id,
    excluded: Exclusion,
    best: ?Winner = null,

    // Error unions that never fail, so `feed` can `try` either sink.
    fn offerFrom(self: *Replay, id: properties.Id, candidate: stylesheet.Match, from: properties.Id, pending: bool) error{}!void {
        if (id != self.target or !self.excluded.allows(candidate)) return;
        const w: Winner = .{ .match = candidate, .from = from, .pending = pending };
        if (self.best) |b| {
            if (stylesheet.wins(candidate, b.match)) self.best = w;
        } else self.best = w;
    }

    fn offerCustom(_: *Replay, _: []const u8, _: stylesheet.Match) error{}!void {}
};

/// The same, for one custom property, whose names are not in the table.
const ReplayCustom = struct {
    name: []const u8,
    excluded: Exclusion,
    best: ?stylesheet.Match = null,

    fn offerFrom(_: *ReplayCustom, _: properties.Id, _: stylesheet.Match, _: properties.Id, _: bool) error{}!void {}

    fn offerCustom(self: *ReplayCustom, name: []const u8, candidate: stylesheet.Match) error{}!void {
        if (!std.mem.eql(u8, name, self.name) or !self.excluded.allows(candidate)) return;
        if (self.best) |b| {
            if (stylesheet.wins(candidate, b)) self.best = candidate;
        } else self.best = candidate;
    }
};

/// One property's winner from one origin, and which fill of the array it
/// belongs to.
///
/// A generation rather than an optional, so that emptying the whole thing
/// for the next element is one increment. A slot whose generation is not
/// the live one is absent, whatever it holds.
const Slot = struct {
    gen: u32 = 0,
    winner: Winner = undefined,
};

/// The four keywords every property takes, whatever else it takes.
///
/// CSS Values 4 §7. They are recognised after substitution rather than
/// before, because `color: var(--x)` with `--x: inherit` does inherit --
/// a `var()` is substituted into the token stream and the result is then
/// read as the property's grammar, and these are part of every grammar.
pub const Wide = enum {
    inherit,
    initial,
    unset,
    /// Roll back to what the cascade would have said had this declaration's
    /// origin said nothing at all.
    ///
    /// CSS Cascade §7.4, and the reason `Winners` keeps a slot per origin
    /// rather than one best: the value `revert` wants is not the
    /// second-best declaration, it is the best one from *somewhere else*.
    /// An author `revert` over a user-agent sheet gives the user agent's
    /// value even where an earlier author declaration was stronger.
    ///
    /// With nothing below it there is nothing to roll back to, and it comes
    /// to `unset` -- which is every SVG and every page with one sheet.
    revert,
    /// Roll back to what the cascade would have said had this declaration's
    /// *layer* said nothing -- CSS Cascade §7.3.5. The same idea as
    /// `revert`, one step finer: what is left out is a layer of the origin
    /// rather than the origin, and with no layer below it in the origin it
    /// reaches the origin below, as `revert` would.
    revert_layer,

    /// Which keyword `text` is, or null when it is an ordinary value.
    ///
    /// Without regard to case, and only when it is the *whole* value: CSS
    /// gives these no place in a larger grammar, so `margin: inherit 0` is
    /// not two things but one invalid one.
    pub fn of(text: []const u8) ?Wide {
        const t = std.mem.trim(u8, text, " \t\r\n\x0c");
        const info = @typeInfo(Wide).@"enum";
        inline for (info.field_names, info.field_values) |name, value| {
            // Spelled with a hyphen where the tag has an underscore.
            const spelled = comptime blk: {
                var buf: [name.len]u8 = name[0..name.len].*;
                std.mem.replaceScalar(u8, &buf, '_', '-');
                const out = buf;
                break :blk out;
            };
            if (std.ascii.eqlIgnoreCase(t, &spelled)) return @fromBackingInt(@intCast(value));
        }
        return null;
    }
};

/// One element's specified values, and the custom properties in force on it.
///
/// Every property has one, always: where nothing won, it is the parent's
/// value for an inherited property and the table's initial for a reset one,
/// so a consumer never has to answer "and if it is absent". A shorthand's
/// own slot is the empty string, because a shorthand has no value of its own
/// -- `margin` is four answers.
///
/// **The parent must outlive the child.** An inherited value is the parent's
/// slice, not a copy, which is what keeps a deep tree from costing a copy of
/// every string at every level. A depth-first walk holds one of these per
/// level and nothing more.
pub const Specified = struct {
    gpa: Allocator,
    /// Owns every string this made rather than found: the substituted ones.
    arena: std.heap.ArenaAllocator,
    values: [properties.count][]const u8 = @splat(""),
    entries: std.ArrayList(custom.Map.Entry) = .empty,
    /// Reused across substitutions; the result is duplicated into `arena`.
    buf: std.ArrayList(u8) = .empty,
    /// What `env()` and `attr()` read from, for the one `resolveWith` in
    /// progress.
    sources: custom.Sources = .{},
    /// The registered custom properties `resolve` left for `compute` to
    /// finish: which entry, and what its registration says it is. The
    /// registrations are the sheets', which have to outlive the call.
    registered: std.ArrayList(Registered) = .empty,

    const Registered = struct {
        index: usize,
        registration: *const stylesheet.Registration,
    };

    pub fn init(gpa: Allocator) Specified {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(self: *Specified) void {
        self.entries.deinit(self.gpa);
        self.buf.deinit(self.gpa);
        self.registered.deinit(self.gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    /// One property's specified value. Never null; see the type's note.
    pub fn get(self: *const Specified, id: properties.Id) []const u8 {
        return self.values[@backingInt(id)];
    }

    /// The custom properties in force, parent's and this element's together,
    /// each already substituted.
    pub fn map(self: *const Specified) custom.Map {
        return .{ .entries = self.entries.items };
    }

    fn reset(self: *Specified) void {
        self.entries.clearRetainingCapacity();
        self.buf.clearRetainingCapacity();
        self.registered.clearRetainingCapacity();
        _ = self.arena.reset(.retain_capacity);
    }
};

comptime {
    // Every longhand has an initial value, because `resolve` hands one back
    // for a property nothing set and there is nowhere else to get one. A
    // shorthand has none, and correctly: it is not a value.
    for (0..properties.count) |i| {
        const id: properties.Id = @fromBackingInt(@intCast(i));
        const def = properties.def(id);
        if (!def.isShorthand()) std.debug.assert(def.initial.len > 0);
    }
}

/// Finish the cascade: substitute, expand, inherit, and fill in the rest.
///
/// `parent` is the element's parent's result, or null at the root. `out` is
/// overwritten, and may be one that was used before.
///
/// Nothing in here fails but running out of memory. A value that cannot be
/// made sense of -- a `var()` that does not resolve, a shorthand that cannot
/// be expanded once it has -- is *invalid at computed-value time*, which CSS
/// says to treat as `unset`: the parent's value for an inherited property and
/// the initial for a reset one. That is a resolution, not an error, and a
/// caller has no better answer to give than the one CSS already names.
pub fn resolve(
    w: *const Winners,
    parent: ?*const Specified,
    out: *Specified,
) Allocator.Error!void {
    return resolveWith(w, parent, .{}, out);
}

/// `resolve`, with what `env()` and `attr()` read from: the environment's
/// variables and the element's attributes, which the engine hands over for
/// the element it is resolving. Without them, every `env()` and `attr()`
/// falls back.
pub fn resolveWith(
    w: *const Winners,
    parent: ?*const Specified,
    sources: custom.Sources,
    out: *Specified,
) Allocator.Error!void {
    out.reset();
    out.sources = sources;
    defer out.sources = .{};
    try resolveCustom(w, parent, false, out);
    const seen = out.map();

    // `writing-mode` and `direction` first, because they decide which
    // physical property each logical one is on this element.
    for ([_]properties.Id{ .writing_mode, .direction }) |id| {
        out.values[@backingInt(id)] = try resolveOne(w, .{ .from = parent }, out, seen, id, properties.def(id), null);
    }
    const wm = properties.WritingMode.of(out.get(.writing_mode));
    const dir = properties.Direction.of(out.get(.direction));

    // A logical property and the physical one it is here are one property,
    // CSS Logical Properties 1 §4: whichever of them the cascade prefers
    // sets it. So each physical property is resolved with its partner's
    // declarations in the running, and the logical one then reads back
    // what it came to.
    var partner: [properties.count]?properties.Id = @splat(null);
    for (0..properties.count) |i| {
        const id: properties.Id = @fromBackingInt(@intCast(i));
        if (properties.physicalOf(id, wm, dir)) |p| partner[@backingInt(p)] = id;
    }

    for (0..properties.count) |i| {
        const id: properties.Id = @fromBackingInt(@intCast(i));
        const def = properties.def(id);
        // A shorthand has no value of its own and never wins one.
        if (def.isShorthand()) continue;
        if (id == .writing_mode or id == .direction) continue;
        if (properties.isLogical(id)) continue;
        out.values[i] = try resolveOne(w, .{ .from = parent }, out, seen, id, def, partner[i]);
    }
    for (0..properties.count) |i| {
        const id: properties.Id = @fromBackingInt(@intCast(i));
        const p = properties.physicalOf(id, wm, dir) orelse continue;
        out.values[i] = out.values[@backingInt(p)];
    }
}

/// Whether a property applies to a highlight pseudo-element, CSS
/// Pseudo-Elements 4 §3.2: the few that paint text and its background and
/// decoration without moving it. `fill` and `stroke` are this library's
/// spellings of the `fill-color` and `stroke-color` that list names.
pub fn appliesToHighlight(id: properties.Id) bool {
    return switch (id) {
        .color, .background_color, .text_decoration, .fill, .stroke, .stroke_width => true,
        else => false,
    };
}

/// `resolveWith` for a highlight pseudo-element -- `::selection`,
/// `::highlight(x)` and the rest, CSS Pseudo-Elements 4 §3 -- which inherits
/// as nothing else does.
///
/// `w` is the cascade's winners for the highlight, from `winnersWith` with
/// `.pseudo` set to it. `originating` is the element's own result, and
/// `parent` the *parent element's* result for the same highlight, or null
/// at the root. They matter differently:
///
/// - What applies to a highlight (`appliesToHighlight`) and nothing set
///   inherits from `parent`, whether or not the property is an inherited
///   one, §3.5. So `p::selection { background-color: green }` reaches an
///   `em` inside the `p` whose own `::selection` said only `color`. At the
///   root, `color` inherits `currentcolor`.
/// - Custom properties inherit from `originating`, every one of them,
///   registered to inherit or not -- so `var()` in a highlight reads the
///   element's variables.
/// - Everything else is `originating`'s, whatever the highlight's rules
///   said about it, §3.2: a highlight cannot change the font the text it
///   paints was laid out in.
///
/// Both must outlive `out`, whose values may be slices of theirs.
pub fn resolveHighlight(
    w: *const Winners,
    originating: *const Specified,
    parent: ?*const Specified,
    sources: custom.Sources,
    out: *Specified,
) Allocator.Error!void {
    out.reset();
    out.sources = sources;
    defer out.sources = .{};
    try resolveCustom(w, originating, true, out);
    const seen = out.map();
    for (0..properties.count) |i| {
        const id: properties.Id = @fromBackingInt(@intCast(i));
        const def = properties.def(id);
        if (def.isShorthand()) continue;
        out.values[i] = if (appliesToHighlight(id))
            try resolveOne(w, .{ .from = parent, .all = true }, out, seen, id, def, null)
        else
            originating.get(id);
    }
}

/// The stronger of two winners, either of which may be absent.
fn stronger(a: ?Winner, b: ?Winner) ?Winner {
    const x = a orelse return b;
    const y = b orelse return a;
    return if (stylesheet.wins(y.match, x.match)) y else x;
}

/// More roll-backs in one property than any real sheet has layers and
/// origins for.
const max_rollbacks = 256;

/// Where a property inherits from, and which ones do.
const Inheritance = struct {
    /// The parent's result, or null at the root.
    from: ?*const Specified,
    /// Every property inherits, not only the inherited ones: a highlight's,
    /// CSS Pseudo-Elements 4 §3.5.
    all: bool = false,

    /// What `inherit` means for `id`.
    fn inherited(self: Inheritance, id: properties.Id, def: properties.Def) []const u8 {
        if (self.from) |p| return p.get(id);
        // A highlight of the root inherits `currentcolor` rather than the
        // initial colour, so that text nothing styled keeps its own.
        if (self.all and id == .color) return "currentcolor";
        return def.initial;
    }

    /// What `unset`, and nothing having been said, means for `id`.
    fn unset(self: Inheritance, id: properties.Id, def: properties.Def) []const u8 {
        return if (def.inherited or self.all) self.inherited(id, def) else def.initial;
    }
};

fn resolveOne(
    w: *const Winners,
    inheritance: Inheritance,
    out: *Specified,
    seen: custom.Map,
    id: properties.Id,
    def: properties.Def,
    /// The logical property that is `id` on this element, whose
    /// declarations compete with `id`'s own. See `resolve`.
    partner: ?properties.Id,
) Allocator.Error![]const u8 {
    const unset = inheritance.unset(id, def);

    var won = stronger(w.won(id), if (partner) |p| w.won(p) else null) orelse return unset;
    var text = won.match.value;

    // `revert` may reveal another `revert`: a user declaration reverting to
    // a user-agent one that also reverts, or a `revert-layer` rolling back to
    // one in the layer below. It ends because each roll-back leaves out the
    // declaration that was winning and never lets anything back in; see
    // `Exclusion`. The count is a second line of defence, not the argument.
    var excluded: Exclusion = .{};
    var rollbacks: usize = 0;
    while (true) {
        // Substituted first, because a `var()` is put into the token stream
        // and *then* read as the property's grammar -- so a custom property
        // holding `inherit` really does inherit, and a shorthand cannot be
        // expanded until the text it expands is the text that will be there.
        if (custom.holdsVar(text)) {
            text = try substituted(out, text, seen) orelse return unset;
        }
        const wide = Wide.of(text) orelse break;
        switch (wide) {
            .revert => {
                const o: u3 = @backingInt(won.match.origin);
                excluded.ceiling = if (excluded.ceiling) |c| @min(c, o) else o;
            },
            .revert_layer => if (won.match.element_attached) {
                excluded.attached = won.match.origin;
            } else {
                excluded.floor = won.match;
            },
            else => break,
        }
        rollbacks += 1;
        if (rollbacks > max_rollbacks) return unset;
        won = stronger(
            w.wonExcluding(id, excluded),
            if (partner) |p| w.wonExcluding(p, excluded) else null,
        ) orelse return unset;
        text = won.match.value;
    }

    if (Wide.of(text)) |wide| return switch (wide) {
        .inherit => inheritance.inherited(id, def),
        .initial => def.initial,
        // Neither roll-back can reach here: the loop above either rolled it
        // back to a declaration that is not one, or ran out of declarations
        // to roll back to and answered `unset` itself.
        .unset, .revert, .revert_layer => unset,
    };

    if (won.pendingShorthand()) |from| {
        var buf: [properties.shorthand.max_longhands]properties.Set = undefined;
        // Into the arena, because a layered `background` and an elliptical
        // `border-radius` are built;
        // everything else comes back as slices of `text` and allocates
        // nothing.
        const list = switch (try properties.expandAlloc(out.arena.allocator(), from, text, &buf)) {
            .set => |list| list,
            // `.pending` again would mean the substitution left a `var()`
            // behind, which it cannot; `.invalid` is a shorthand that did
            // not survive its own substitution. `.build` is what
            // `expandAlloc` builds rather than answers.
            .pending, .invalid, .build => return unset,
        };
        for (list) |part| {
            if (part.id == id) return part.value;
            if (partner) |p| if (part.id == p) return part.value;
        }
        // The shorthand expanded but does not set this longhand after all,
        // which `flex` and `font` can do: a component absent from the text
        // takes the longhand's initial, and `expand` says so by listing it,
        // so reaching here means the grammar chose a different set.
        return unset;
    }

    return text;
}

/// Substitute `text`, or null when it cannot be: a cycle, a name with no
/// value and no fallback, a result too long, or two tokens that would merge.
///
/// `OutOfMemory` is *not* one of those and is passed on. Catching it as a
/// resolution failure would answer with the initial value and call the
/// style finished -- an element quietly the wrong colour because the
/// machine was busy. `--alloc-fail` found exactly that here, as it found
/// the same shape of bug in the parser's refusals, which is why the two
/// are separated by hand rather than by a bare `catch`.
fn substituted(out: *Specified, text: []const u8, seen: custom.Map) Allocator.Error!?[]const u8 {
    return substitutedTainted(out, text, seen, null);
}

/// `substituted`, saying in `tainted` whether an attribute went into it.
fn substitutedTainted(out: *Specified, text: []const u8, seen: custom.Map, tainted: ?*bool) Allocator.Error!?[]const u8 {
    out.buf.clearRetainingCapacity();
    var writer: std.ArrayList(u8) = out.buf;
    defer out.buf = writer;
    var sources = out.sources;
    sources.tainted = tainted;
    custom.substituteWith(out.gpa, text, seen, sources, &writer) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return null,
    };
    // An empty result is the guaranteed-invalid value by another name: the
    // property was written, and what it was written as came to nothing.
    if (writer.items.len == 0) return null;
    return try out.arena.allocator().dupe(u8, writer.items);
}

/// The custom properties in force on this element: the parent's, minus what
/// this element declared again, plus what it declared -- each substituted
/// against the whole of it.
///
/// Substituting here rather than at every use is what makes the answer the
/// one CSS gives. A parent's `--a: var(--b)` computes at the *parent*, so it
/// has to see the parent's `--b` even where the child declares another; a
/// map left unsubstituted and read at the child would see the child's.
fn resolveCustom(
    w: *const Winners,
    parent: ?*const Specified,
    /// Every one inherits, registered to or not: a highlight's, which
    /// takes all of them from its originating element.
    all_inherit: bool,
    out: *Specified,
) Allocator.Error!void {
    if (parent) |p| {
        for (p.map().entries) |had| {
            if (declaresCustom(w, had.name)) continue;
            // A registered property that does not inherit takes its initial
            // value rather than its parent's, which is below.
            if (w.registration(had.name)) |r| if (!r.inherits and !all_inherit) continue;
            try out.entries.append(out.gpa, had);
        }
    }
    // The raw declarations first, so that one referring to another resolves
    // against it whichever order they were written in, and then each is
    // replaced by what it came to.
    const first = out.entries.items.len;
    try out.entries.appendSlice(out.gpa, w.map().entries);

    // Then every registered property neither inherited nor declared, at its
    // initial value -- which is what makes `var(--gap)` mean something on
    // an element nothing set `--gap` on. Those are computationally
    // independent by construction, so they need nothing done to them.
    const initials = out.entries.items.len;
    for (w.sheets) |sheet| {
        for (sheet.registrations) |*r| {
            if (w.registration(r.name) != r) continue;
            const v = r.initial orelse continue;
            if (hasEntry(out.entries.items, r.name)) continue;
            try out.entries.append(out.gpa, .{ .name = r.name, .value = v });
        }
    }

    // First, every declaration's CSS-wide keyword and roll-back is settled,
    // and only then is anything substituted -- so that `--a: var(--b)` with
    // `--b: inherit` substitutes the parent's `--b` rather than the word.
    // Each own declaration comes out as text still to be substituted, as a
    // value already final, or as nothing at all.
    const own = initials - first;
    const Settled = enum { raw, final, gone };
    const settled = try out.arena.allocator().alloc(Settled, own);
    for (0..own) |k| {
        const at = first + k;
        const entry = out.entries.items[at];
        const reg = w.registration(entry.name);
        const from_parent: ?custom.Map.Entry = if (parent) |p| p.map().find(entry.name) else null;
        const inherited: ?[]const u8 = if (from_parent) |e| e.value else null;
        const initial: ?[]const u8 = if (reg) |r| r.initial else null;
        // What `unset` means for this one: its parent's if it inherits --
        // which an unregistered custom property always does -- and its
        // initial value if not.
        const unset: ?[]const u8 = if (reg != null and !reg.?.inherits and !all_inherit) initial else inherited orelse initial;

        // `revert` and `revert-layer` roll back to what the cascade said
        // with part of it left out, as they do for any property: the
        // declaration below may be a keyword in its turn, or text.
        var band = w.bands.items[k];
        var text: ?[]const u8 = entry.value;
        var excluded: Exclusion = .{};
        var rollbacks: usize = 0;
        while (text) |t| {
            switch (Wide.of(t) orelse break) {
                .revert => {
                    const o: u3 = @backingInt(band.origin);
                    excluded.ceiling = if (excluded.ceiling) |c| @min(c, o) else o;
                },
                .revert_layer => if (band.element_attached) {
                    excluded.attached = band.origin;
                } else {
                    excluded.floor = band;
                },
                else => break,
            }
            rollbacks += 1;
            if (rollbacks > max_rollbacks) {
                text = null;
                break;
            }
            // With nothing below, there is nothing to roll back to, and it
            // is `unset`.
            const below = w.customExcluding(entry.name, excluded) orelse {
                text = null;
                break;
            };
            band = below;
            text = below.value;
        }

        const final: ?[]const u8 = if (text) |t| if (Wide.of(t)) |wide| switch (wide) {
            // The CSS-wide keywords, as a custom property's whole declared
            // value. The initial value of an unregistered one is the
            // guaranteed-invalid value, which an absent name spells.
            .initial => initial,
            .inherit => inherited orelse initial,
            .unset, .revert, .revert_layer => unset,
        } else {
            out.entries.items[at].value = t;
            settled[k] = .raw;
            continue;
        } else unset;
        if (final) |v| {
            out.entries.items[at].value = v;
            // The parent's value, taken whole, is as tainted as it was
            // there; an initial value never is.
            out.entries.items[at].tainted = if (from_parent) |e| e.tainted and v.ptr == e.value.ptr else false;
            settled[k] = .final;
        } else settled[k] = .gone;
    }

    // Then what is left is substituted, against the whole of it.
    const seen = out.map();
    var at = first;
    var kept = first;
    while (at < out.entries.items.len) : (at += 1) {
        const entry = out.entries.items[at];
        if (at >= initials) {
            out.entries.items[kept] = entry;
            kept += 1;
            continue;
        }
        switch (settled[at - first]) {
            .gone => continue,
            .final => {
                out.entries.items[kept] = entry;
                kept += 1;
                continue;
            },
            .raw => {},
        }
        const reg = w.registration(entry.name);
        var tainted = false;
        var value: ?[]const u8 = if (custom.holdsVar(entry.value))
            try substitutedTainted(out, entry.value, seen, &tainted)
        else
            entry.value;

        if (reg) |r| {
            if (value) |v| if (!values.registered.accepts(&r.syntax, v)) {
                value = null;
            };
            // Invalid at computed-value time, which for a registered
            // property is `unset`. For an unregistered one it is the
            // guaranteed-invalid value rather than the inherited one -- the
            // declaration won, so the parent's is not what is in force --
            // and an absent name is how that is spelled here.
            if (value == null) {
                const inherited: ?custom.Map.Entry = if (parent) |p| p.map().find(entry.name) else null;
                if ((r.inherits or all_inherit) and inherited != null) {
                    value = inherited.?.value;
                    tainted = inherited.?.tainted;
                } else {
                    value = r.initial;
                    tainted = false;
                }
            }
        }
        const v = value orelse continue;
        out.entries.items[kept] = .{ .name = entry.name, .value = v, .tainted = tainted };
        kept += 1;
    }
    out.entries.shrinkRetainingCapacity(kept);

    // What this element declared or took as an initial value, and is
    // registered, is for `compute` to finish. What it inherited was
    // finished on the parent: an inherited value is a computed one.
    for (out.entries.items[first..], first..) |entry, i| {
        const r = w.registration(entry.name) orelse continue;
        try out.registered.append(out.gpa, .{ .index = i, .registration = r });
    }
}

fn hasEntry(entries: []const custom.Map.Entry, name: []const u8) bool {
    for (entries) |e| {
        if (std.mem.eql(u8, e.name, name)) return true;
    }
    return false;
}

fn declaresCustom(w: *const Winners, name: []const u8) bool {
    for (w.map().entries) |e| {
        if (std.mem.eql(u8, e.name, name)) return true;
    }
    return false;
}

/// Whether a value fits a syntax string, for `attr(name type(...))`: the
/// hook `custom.Sources.accepts` wants, answered by the values layer.
pub fn acceptsSyntax(text: []const u8, value: []const u8) bool {
    const parsed = syntax.parse(text) orelse return false;
    return values.registered.accepts(&parsed, value);
}

/// What a consumer brings that this library cannot know.
///
/// A viewport belongs to whatever is drawing; `ex`, `ch`, `cap` and `ic` are
/// measurements of a font that has been loaded, which a library that performs
/// no I/O cannot do; and what `medium` is in pixels is a setting of the thing
/// rendering rather than a fact about CSS. The defaults are what a browser
/// uses when nobody has said otherwise, so an `Environment{}` is not a stub
/// but the ordinary case.
pub const Environment = struct {
    /// The device, as `@media` sees it.
    ///
    /// The same value the sheet was parsed with, and the viewport in it is
    /// the one `vw` and `vh` are of. It is *one* field rather than a
    /// viewport here and another there, because two names for one number is
    /// a bug waiting for a consumer to update only one of them and wonder
    /// why a media query and a length disagree about how wide the window is.
    device: media.Environment = .{},
    metrics: values.Context.FontMetrics = .{},
    /// The small, large and dynamic viewports, for the `sv*`, `lv*` and
    /// `dv*` units, where they differ from the device's viewport.
    viewports: values.Context.Viewports = .{},
    /// What `font-size: medium` is, and therefore what every one of the
    /// absolute size keywords is a ratio of. 16px is every browser's.
    medium_font_size: f64 = 16,
    /// The largest a font size may come to, in pixels.
    ///
    /// Without one, a document decides how big a number the consumer has to
    /// hold: nested `em`s multiply, `1e307em` in `1e307em` is infinity, and a
    /// finite size a hair under the largest double is infinity again the
    /// moment `line-height: normal` multiplies it by 1.2. Clamping the size
    /// is what keeps everything measured from it finite -- and it is what
    /// browsers do: Blink caps at 10000px, the default here, and WebKit at a
    /// million.
    max_font_size: f64 = 10000,
};

/// The handful of values every other value is measured against.
///
/// `em` means this element's font size, `rem` the root's, `%` on a length
/// usually the containing block's -- so a length cannot be turned into
/// pixels without knowing this, and this cannot be known without having
/// computed it for the parent first. That is the whole of what this type is
/// for: it is small because it is the part of a style that other parts
/// *depend on*, not the part that is interesting.
pub const Computed = struct {
    /// Everything `values.Length.resolve` wants, filled in for this element.
    ctx: values.Context,
    /// What `currentcolor` means here, which is what `color` came to --
    /// at full precision and in the space it was written in, so that a
    /// `display-p3` color inherited down a tree is still one at the bottom.
    /// `toRgba` is the 8-bit sRGB answer.
    color: color.Absolute,
    /// Which color scheme the element is in, which is what `light-dark()`
    /// picks by. `color.Resolving` wants it beside `color`, for resolving
    /// any other color property of the element.
    scheme: color.Scheme = .light,

    /// What a color property of this element needs in order to resolve.
    pub fn resolving(self: Computed) color.Resolving {
        return .{ .current = self.color, .scheme = self.scheme };
    }

    /// The root's, out of the environment alone. `compute` uses it when
    /// there is no parent, and a consumer needs it to measure anything
    /// outside the document.
    pub fn initial(env: Environment) Computed {
        const size = clampSize(env.medium_font_size, 0, env);
        return .{
            .ctx = .{
                .font_size = size,
                .root_font_size = size,
                .line_height = size * normal_line_height,
                .root_line_height = size * normal_line_height,
                .viewport_width = env.device.width,
                .viewport_height = env.device.height,
                .metrics = env.metrics,
                .viewports = env.viewports,
            },
            .color = .fromRgba(color.Rgba.black),
        };
    }
};

/// CSS says `normal` is "a reasonable value", and every engine reads that as
/// somewhere between 1.0 and 1.2. 1.2 is the number to pick because it is
/// what the sample style sheets use.
const normal_line_height = 1.2;

/// CSS Fonts 4 §3.5's absolute size keywords, as ratios to `medium`.
const absolute_sizes = std.StaticStringMap(f64).initComptime(.{
    .{ "xx-small", 3.0 / 5.0 },
    .{ "x-small", 3.0 / 4.0 },
    .{ "small", 8.0 / 9.0 },
    .{ "medium", 1.0 },
    .{ "large", 6.0 / 5.0 },
    .{ "x-large", 3.0 / 2.0 },
    .{ "xx-large", 2.0 },
    .{ "xxx-large", 3.0 },
});

/// What `larger` and `smaller` step by. CSS Fonts 4 says to use the same
/// ratios the absolute keywords are spaced by where the font has a table of
/// sizes, and 1.2 otherwise, which is what a scalable font always is.
const relative_step = 1.2;

/// The values this element measures everything else against, given its
/// parent's.
///
/// **`font-size` is computed before anything else, and that is structural
/// rather than tidy.** `em` in any other property means *this* element's font
/// size; `em` in `font-size` itself means the *parent's*. A single pass that
/// resolved properties in table order would read one as the other, and would
/// do it quietly -- the number comes out wrong rather than missing. Here the
/// two cannot be confused, because the context the rest is measured in does
/// not exist until `font-size` has been settled in the parent's.
///
/// `line-height` follows it, because `lh` is this element's line height and
/// that is a ratio of the size just computed; and `color` follows that,
/// because `currentcolor` is what everything else that takes a colour may
/// say. Those three are the early phase, and there is nothing after it that
/// another property depends on.
pub fn compute(
    style: *Specified,
    parent: ?*const Computed,
    env: Environment,
) Allocator.Error!Computed {
    // Named rather than written as `parent orelse &Computed.initial(env)`,
    // because that takes the address of a temporary and the lifetime of one
    // is not a thing to make a reader work out.
    const fallback: Computed = .initial(env);
    const up = parent orelse &fallback;

    var ctx = up.ctx;
    ctx.viewport_width = env.device.width;
    ctx.viewport_height = env.device.height;
    ctx.metrics = env.metrics;
    ctx.viewports = env.viewports;

    ctx.font_size = fontSize(style.get(.font_size), up.ctx, env);
    // The root *is* the root, so whatever it came to is what `rem` means
    // everywhere below -- including in the root's own other properties,
    // where `rem` and `em` are then the same thing, as CSS says.
    if (parent == null) ctx.root_font_size = ctx.font_size;

    ctx.line_height = lineHeight(style.get(.line_height), ctx);
    if (parent == null) ctx.root_line_height = ctx.line_height;

    const scheme = colorScheme(style.get(.color_scheme), env.device.color_scheme);
    const out: Computed = .{
        .ctx = ctx,
        .color = currentColor(style.get(.color), .{ .current = up.color, .scheme = scheme }),
        .scheme = scheme,
    };

    // The registered custom properties, as the values they compute to --
    // CSS Properties and Values §2.4 -- now that what a relative length and
    // `currentcolor` need is known. Done here, where the element is
    // finished, so that a child inherits pixels rather than the `2em` it
    // would measure against its own font.
    for (style.registered.items) |r| {
        var text: std.ArrayList(u8) = .empty;
        const arena = style.arena.allocator();
        try values.registered.compute(arena, &r.registration.syntax, style.entries.items[r.index].value, .{
            .lengths = out.ctx,
            .color = out.resolving(),
        }, &text);
        style.entries.items[r.index].value = text.items;
    }
    style.registered.clearRetainingCapacity();
    return out;
}

/// The used color scheme, CSS Color Adjust 1 §2.1: the one the reader
/// prefers if the element lists it, the first it lists if not, and light
/// when it lists neither -- which is what `normal`, the initial value, comes
/// to where nothing says the page supports anything else.
fn colorScheme(text: []const u8, preferred: media.ColorScheme) color.Scheme {
    var first: ?color.Scheme = null;
    var parts: split.Parts = .init(text);
    while (parts.next()) |part| {
        const listed: color.Scheme = if (split.isKeyword(part, "light"))
            .light
        else if (split.isKeyword(part, "dark"))
            .dark
        else
            // `normal`, `only`, and the names of schemes nothing here
            // knows, which the property allows and which choose nothing.
            continue;
        if (@backingInt(listed) == @backingInt(preferred)) return listed;
        if (first == null) first = listed;
    }
    return first orelse .light;
}

/// `font-size`, in pixels, measured in the *parent's* context.
///
/// Every relative unit here is relative to the parent: `1.5em` is one and a
/// half times the size this element inherited, and `120%` is the same thing
/// said differently. That is the one place in CSS where `em` does not mean
/// the element's own size, and passing the parent's context in is how it is
/// made impossible to get wrong.
fn fontSize(text: []const u8, up: values.Context, env: Environment) f64 {
    if (absolute_sizes.get(text)) |ratio| return clampSize(env.medium_font_size * ratio, up.font_size, env);
    if (std.ascii.eqlIgnoreCase(text, "larger")) return clampSize(up.font_size * relative_step, up.font_size, env);
    if (std.ascii.eqlIgnoreCase(text, "smaller")) return clampSize(up.font_size / relative_step, up.font_size, env);

    // A percentage is of the parent's size, which is what `whole` is here
    // and what `Measure` is the right type to say.
    const measure = values.parseMeasure(text) orelse return up.font_size;
    return clampSize(measure.resolve(up, up.font_size), up.font_size, env);
}

/// A font size brought within what the environment allows.
///
/// Too large is the largest, however much too large -- infinity included,
/// which is what `1e308em` of a large parent comes to, and which a browser
/// would also draw at its cap. But a negative size or a NaN is not a size at
/// all, and `font-size` is inherited, so `otherwise` -- the parent's -- is
/// what CSS leaves in force when a declaration is dropped.
fn clampSize(px: f64, otherwise: f64, env: Environment) f64 {
    if (std.math.isNan(px) or px < 0) return otherwise;
    return @min(px, env.max_font_size);
}

/// `line-height`, in pixels, measured in *this* element's context.
///
/// A number is a ratio to this element's font size and a percentage is a
/// percentage of it, so both are read against the size just computed rather
/// than the parent's -- which is the difference between `line-height` and
/// `font-size` and the reason they are two functions.
fn lineHeight(text: []const u8, ctx: values.Context) f64 {
    if (std.ascii.eqlIgnoreCase(text, "normal")) return ctx.font_size * normal_line_height;

    // A bare number first, because `1.5` is also a valid `<number>` to
    // `parseMeasure` reading it as a unitless length, and the two would
    // agree only by accident.
    if (values.parseNumber(text)) |n| {
        // Checked after multiplying, because a finite ratio of a finite size
        // can still overflow: `line-height: 1e305` of a 10000px font.
        const px = ctx.font_size * n;
        return if (std.math.isFinite(px) and n >= 0) px else ctx.font_size * normal_line_height;
    }
    // A math function that comes to a number is a ratio just as a bare one
    // is: `line-height: calc(1em / 1em)` cannot be written, but
    // `line-height: max(1.2, 1)` can.
    if (values.calc.looksLikeCalc(text)) number: {
        const c = values.parseCalc(text) catch break :number;
        if (!c.isNumber()) break :number;
        const px = ctx.font_size * c.resolve(ctx, 0);
        return if (std.math.isFinite(px) and px >= 0) px else ctx.font_size * normal_line_height;
    }
    const measure = values.parseMeasure(text) orelse return ctx.font_size * normal_line_height;
    const px = measure.resolve(ctx, ctx.font_size);
    if (!std.math.isFinite(px) or px < 0) return ctx.font_size * normal_line_height;
    return px;
}

/// What `color` came to, which is what `currentcolor` means on this element.
///
/// `color: currentcolor` is `color: inherit` -- the specification says so in
/// as many words -- so a colour that cannot be read falls to the parent's
/// either way, and the only thing that can start the chain is the initial
/// black at the root.
fn currentColor(text: []const u8, up: color.Resolving) color.Absolute {
    const parsed = color.parse(text) orelse return up.current;
    return parsed.resolveIn(up);
}

// -- tests -------------------------------------------------------------------

/// A block of declarations, cascaded as if it were one element's `style`,
/// and resolved against `parent`.
///
/// The cascade is tested next door, over real documents; these are about
/// what a declaration comes to once it has won, so they need a winner and
/// not a tree.
fn styled(
    gpa: Allocator,
    block: []const u8,
    parent: ?*const Specified,
    out: *Specified,
) !void {
    var w: Winners = .init(gpa);
    defer w.deinit();
    try w.take(block, .{ .value = "", .important = false, .specificity = 0 });
    try resolve(&w, parent, out);
}

test "a property nothing set takes its parent's, or the initial" {
    const gpa = testing.allocator;
    var root: Specified = .init(gpa);
    defer root.deinit();
    var kid: Specified = .init(gpa);
    defer kid.deinit();

    try styled(gpa, "color:red;border-top-width:9px", null, &root);
    try styled(gpa, "", &root, &kid);

    // `color` inherits, so the child has it without saying anything...
    try testing.expectEqualStrings("red", kid.get(.color));
    // ...and `border-top-width` does not, so the child is back to `medium`.
    try testing.expectEqualStrings("medium", kid.get(.border_top_width));
    try testing.expectEqualStrings("9px", root.get(.border_top_width));

    // Every property has an answer, always -- there is no "absent" to
    // handle, which is the whole reason the array is dense.
    for (0..properties.count) |i| {
        const id: properties.Id = @fromBackingInt(@intCast(i));
        if (properties.def(id).isShorthand()) {
            // Except a shorthand, which has no value of its own.
            try testing.expectEqualStrings("", kid.get(id));
            continue;
        }
        try testing.expect(kid.get(id).len > 0);
    }
}

/// Several blocks, each at an origin of its own, cascaded and resolved.
fn styledAcross(
    gpa: Allocator,
    blocks: []const struct { origin: stylesheet.Origin, block: []const u8 },
    parent: ?*const Specified,
    out: *Specified,
) !void {
    var w: Winners = .init(gpa);
    defer w.deinit();
    for (blocks) |one| {
        try w.take(one.block, .{
            .value = "",
            .important = false,
            .specificity = 0,
            .origin = one.origin,
        });
    }
    try resolve(&w, parent, out);
}

test "`revert` rolls back to the origin below, not to the runner-up" {
    const gpa = testing.allocator;
    var s: Specified = .init(gpa);
    defer s.deinit();

    // The case that tells the two apart. `color: blue` is the runner-up by
    // every other measure -- same origin, later in the block -- and
    // `revert` must not give it, because it is an author declaration and
    // `revert` in the author origin asks what the cascade said with no
    // author declarations at all.
    try styledAcross(gpa, &.{
        .{ .origin = .user_agent, .block = "color:ua" },
        .{ .origin = .author, .block = "color:blue;color:revert" },
    }, null, &s);
    try testing.expectEqualStrings("ua", s.get(.color));

    // Through two origins: the author reverts to the user, not past it.
    try styledAcross(gpa, &.{
        .{ .origin = .user_agent, .block = "color:ua" },
        .{ .origin = .user, .block = "color:user" },
        .{ .origin = .author, .block = "color:revert" },
    }, null, &s);
    try testing.expectEqualStrings("user", s.get(.color));

    // And a revert revealing another revert keeps going down.
    try styledAcross(gpa, &.{
        .{ .origin = .user_agent, .block = "color:ua" },
        .{ .origin = .user, .block = "color:revert" },
        .{ .origin = .author, .block = "color:revert" },
    }, null, &s);
    try testing.expectEqualStrings("ua", s.get(.color));

    // With nothing below, there is nothing to roll back to: `unset`, which
    // for an inherited property at the root is the initial.
    try styledAcross(gpa, &.{
        .{ .origin = .user_agent, .block = "color:revert" },
    }, null, &s);
    try testing.expectEqualStrings("black", s.get(.color));

    // A presentation attribute is an origin of its own, and sits below the
    // author's -- so an author `revert` finds it.
    try styledAcross(gpa, &.{
        .{ .origin = .presentation_hint, .block = "fill:attr" },
        .{ .origin = .author, .block = "fill:revert" },
    }, null, &s);
    try testing.expectEqualStrings("attr", s.get(.fill));
}

test "`revert` on a reset property falls to the initial, not to the parent" {
    const gpa = testing.allocator;
    var parent: Specified = .init(gpa);
    defer parent.deinit();
    var kid: Specified = .init(gpa);
    defer kid.deinit();

    try styled(gpa, "border-top-width:9px", null, &parent);
    try styledAcross(gpa, &.{
        .{ .origin = .author, .block = "border-top-width:revert" },
    }, &parent, &kid);

    // Nothing below the author origin said anything, so this is `unset`,
    // and `unset` on a property that does not inherit is the initial.
    try testing.expectEqualStrings("medium", kid.get(.border_top_width));
}

test "`revert` arriving through a `var()` is still a revert" {
    // The substitution happens before the keyword is read, so a `var()`
    // whose fallback is the word works exactly as writing it would.
    const gpa = testing.allocator;
    var s: Specified = .init(gpa);
    defer s.deinit();
    try styledAcross(gpa, &.{
        .{ .origin = .user_agent, .block = "color:ua" },
        .{ .origin = .author, .block = "color:var(--missing, revert)" },
    }, null, &s);
    try testing.expectEqualStrings("ua", s.get(.color));

    // A custom property *declared* as the word is another matter. CSS
    // Custom Properties §2 applies it to the custom property itself -- they
    // are "not preserved as the custom property's value, and thus are not
    // substituted in" -- so `--r: revert` reverts `--r`, which with nothing
    // below leaves it unset, and `var(--r)` then has nothing to substitute.
    var t: Specified = .init(gpa);
    defer t.deinit();
    try styledAcross(gpa, &.{
        .{ .origin = .user_agent, .block = "color:ua" },
        .{ .origin = .author, .block = "--r:revert;color:var(--r)" },
    }, null, &t);
    try testing.expectEqualStrings("black", t.get(.color));
}

test "the four keywords every property takes" {
    const gpa = testing.allocator;
    var root: Specified = .init(gpa);
    defer root.deinit();
    var kid: Specified = .init(gpa);
    defer kid.deinit();

    try styled(gpa, "color:red;border-top-width:9px;stroke:navy", null, &root);
    try styled(gpa,
        \\color:initial;
        \\border-top-width:inherit;
        \\fill:INHERIT;
        \\stroke:unset;
        \\stroke-width:unset;
        \\opacity:revert
    , &root, &kid);

    // `initial` ignores the parent even where the property inherits.
    try testing.expectEqualStrings("black", kid.get(.color));
    // `inherit` takes it even where the property does not, and the keyword
    // is matched without regard to case.
    try testing.expectEqualStrings("9px", kid.get(.border_top_width));
    try testing.expectEqualStrings("black", kid.get(.fill));
    // `unset` is `inherit` for an inherited property -- and `stroke` is
    // inherited and starts as `none`, so taking the parent's `navy` is the
    // difference between the two halves of `unset` rather than a coincidence.
    try testing.expectEqualStrings("navy", kid.get(.stroke));
    try testing.expectEqualStrings("1", kid.get(.stroke_width));
    // ...and `revert` with no origin below has nothing to roll back to,
    // which comes to `unset` as well.
    try testing.expectEqualStrings("1", kid.get(.opacity));

    // At the root, `inherit` has nothing to take and falls to the initial.
    var alone: Specified = .init(gpa);
    defer alone.deinit();
    try styled(gpa, "color:inherit", null, &alone);
    try testing.expectEqualStrings("black", alone.get(.color));
}

test "`inherit` is the parent's slice, not a copy of it" {
    // What makes a deep tree cheap: an element that says nothing, or says
    // `inherit`, copies a pointer rather than a string. Identity is the
    // only way to assert that, and it is worth asserting, because a
    // `dupe` slipped in here would be invisible in every other test.
    const gpa = testing.allocator;
    var root: Specified = .init(gpa);
    defer root.deinit();
    var kid: Specified = .init(gpa);
    defer kid.deinit();

    try styled(gpa, "color:rebeccapurple", null, &root);
    try styled(gpa, "fill:inherit", &root, &kid);

    try testing.expectEqual(root.get(.color).ptr, kid.get(.color).ptr);
    try testing.expectEqual(root.get(.fill).ptr, kid.get(.fill).ptr);
}

test "`var()` is substituted before the value is read as anything" {
    const gpa = testing.allocator;
    var s: Specified = .init(gpa);
    defer s.deinit();

    try styled(gpa, "--brand:red;color:var(--brand)", null, &s);
    try testing.expectEqualStrings("red", s.get(.color));

    // A `var()` that resolves to a CSS-wide keyword is that keyword. CSS
    // substitutes into the token stream and reads the result as the
    // property's grammar, and these are part of every grammar -- so this
    // is not a special case, it is the absence of one.
    var root: Specified = .init(gpa);
    defer root.deinit();
    try styled(gpa, "color:lime", null, &root);
    var kid: Specified = .init(gpa);
    defer kid.deinit();
    try styled(gpa, "--k:inherit;color:var(--k)", &root, &kid);
    try testing.expectEqualStrings("lime", kid.get(.color));

    // A `var()` naming nothing, with no fallback, is invalid at
    // computed-value time -- which CSS says to treat as `unset`, so an
    // inherited property inherits and a reset one starts over.
    var bad: Specified = .init(gpa);
    defer bad.deinit();
    try styled(gpa, "color:var(--nope);border-top-width:var(--nope)", &root, &bad);
    try testing.expectEqualStrings("lime", bad.get(.color));
    try testing.expectEqualStrings("medium", bad.get(.border_top_width));

    // And the fallback is used when there is one.
    var back: Specified = .init(gpa);
    defer back.deinit();
    try styled(gpa, "color:var(--nope, teal)", &root, &back);
    try testing.expectEqualStrings("teal", back.get(.color));
}

test "a shorthand that held a `var()` is expanded once it can be" {
    const gpa = testing.allocator;
    var s: Specified = .init(gpa);
    defer s.deinit();

    try styled(gpa, "--sides:0 auto;margin:var(--sides)", null, &s);
    try testing.expectEqualStrings("0", s.get(.margin_top));
    try testing.expectEqualStrings("auto", s.get(.margin_right));
    try testing.expectEqualStrings("0", s.get(.margin_bottom));
    try testing.expectEqualStrings("auto", s.get(.margin_left));
    // The shorthand still has no value of its own.
    try testing.expectEqualStrings("", s.get(.margin));

    // One that substitutes to something no shorthand grammar reads is
    // invalid at computed-value time, for every longhand it would have set.
    var bad: Specified = .init(gpa);
    defer bad.deinit();
    try styled(gpa, "--junk:2p*;margin:var(--junk)", null, &bad);
    try testing.expectEqualStrings("0", bad.get(.margin_top));
    try testing.expectEqualStrings("0", bad.get(.margin_left));

    // And one that substitutes to a CSS-wide keyword is that keyword, for
    // every longhand -- `margin: inherit` is four inherits.
    var parent: Specified = .init(gpa);
    defer parent.deinit();
    try styled(gpa, "margin:7px", null, &parent);
    var kid: Specified = .init(gpa);
    defer kid.deinit();
    try styled(gpa, "margin:var(--w, inherit)", &parent, &kid);
    try testing.expectEqualStrings("7px", kid.get(.margin_top));
    try testing.expectEqualStrings("7px", kid.get(.margin_left));
}

test "`background` reaches its longhands, and a later one replaces all eight" {
    const gpa = testing.allocator;
    var s: Specified = .init(gpa);
    defer s.deinit();

    // `background: red` after an image clears the image: a shorthand sets
    // what it leaves out to the initial value.
    try styled(gpa, "background:url(a.png) center/cover no-repeat;background:red", null, &s);
    try testing.expectEqualStrings("red", s.get(.background_color));
    try testing.expectEqualStrings("none", s.get(.background_image));
    try testing.expectEqualStrings("0% 0%", s.get(.background_position));

    var img: Specified = .init(gpa);
    defer img.deinit();
    try styled(gpa, "background:url(a.png) center/cover no-repeat", null, &img);
    try testing.expectEqualStrings("url(a.png)", img.get(.background_image));
    try testing.expectEqualStrings("center", img.get(.background_position));
    try testing.expectEqualStrings("cover", img.get(.background_size));
    try testing.expectEqualStrings("no-repeat", img.get(.background_repeat));
    try testing.expectEqualStrings("transparent", img.get(.background_color));
}

test "a layered `background` is built when the element is resolved" {
    const gpa = testing.allocator;
    var s: Specified = .init(gpa);
    defer s.deinit();

    try styled(gpa, "background:url(a) no-repeat, linear-gradient(red, blue) center/cover, #fff", null, &s);
    try testing.expectEqualStrings("#fff", s.get(.background_color));
    try testing.expectEqualStrings("url(a), linear-gradient(red, blue), none", s.get(.background_image));
    try testing.expectEqualStrings("no-repeat, repeat, repeat", s.get(.background_repeat));
    try testing.expectEqualStrings("0% 0%, center, 0% 0%", s.get(.background_position));
    try testing.expectEqualStrings("auto, cover, auto", s.get(.background_size));

    // A longhand written after it replaces only its own list.
    var later: Specified = .init(gpa);
    defer later.deinit();
    try styled(gpa, "background:url(a), url(b);background-repeat:no-repeat", null, &later);
    try testing.expectEqualStrings("url(a), url(b)", later.get(.background_image));
    try testing.expectEqualStrings("no-repeat", later.get(.background_repeat));

    // And layers arriving through a `var()` are built once substituted.
    var sub: Specified = .init(gpa);
    defer sub.deinit();
    try styled(gpa, "--two:url(a), url(b) fixed;background:var(--two)", null, &sub);
    try testing.expectEqualStrings("url(a), url(b)", sub.get(.background_image));
    try testing.expectEqualStrings("scroll, fixed", sub.get(.background_attachment));
}

test "an elliptical `border-radius` is built when the element is resolved" {
    const gpa = testing.allocator;
    var s: Specified = .init(gpa);
    defer s.deinit();

    try styled(gpa, "border-radius:10px 5px / 20px;border-bottom-left-radius:0", null, &s);
    try testing.expectEqualStrings("10px 20px", s.get(.border_top_left_radius));
    try testing.expectEqualStrings("5px 20px", s.get(.border_top_right_radius));
    try testing.expectEqualStrings("10px 20px", s.get(.border_bottom_right_radius));
    // A longhand written after it still wins its own corner.
    try testing.expectEqualStrings("0", s.get(.border_bottom_left_radius));
}

test "custom properties inherit, and compute where they were written" {
    const gpa = testing.allocator;
    var root: Specified = .init(gpa);
    defer root.deinit();
    var kid: Specified = .init(gpa);
    defer kid.deinit();

    try styled(gpa, "--a:red;--b:blue", null, &root);
    try styled(gpa, "--b:green", &root, &kid);

    // The parent's reaches the child, and the child's own wins.
    try testing.expectEqualStrings("red", kid.map().get("--a").?);
    try testing.expectEqualStrings("green", kid.map().get("--b").?);
    // Once each, rather than the parent's copy sitting behind the child's
    // -- otherwise a deep tree carries a list as long as it is deep.
    try testing.expectEqual(@as(usize, 2), kid.map().entries.len);

    // The one that shows why they are substituted here rather than at every
    // use: `--a` computes at the *parent*, so it sees the parent's `--x`
    // even though the child declares another.
    var p2: Specified = .init(gpa);
    defer p2.deinit();
    try styled(gpa, "--x:one;--a:var(--x)", null, &p2);
    try testing.expectEqualStrings("one", p2.map().get("--a").?);

    var k2: Specified = .init(gpa);
    defer k2.deinit();
    try styled(gpa, "--x:two;color:var(--a)", &p2, &k2);
    try testing.expectEqualStrings("one", k2.map().get("--a").?);
    try testing.expectEqualStrings("one", k2.get(.color));
    try testing.expectEqualStrings("two", k2.map().get("--x").?);
}

test "a custom property that cannot be resolved is gone, not inherited" {
    // CSS makes it the guaranteed-invalid value rather than the parent's:
    // the child's declaration won the cascade, so the parent's is not in
    // force, and an absent name is how that is spelled here. The visible
    // difference is that `var()` then takes its fallback.
    const gpa = testing.allocator;
    var root: Specified = .init(gpa);
    defer root.deinit();
    try styled(gpa, "--a:red", null, &root);

    var kid: Specified = .init(gpa);
    defer kid.deinit();
    try styled(gpa, "--a:var(--a);color:var(--a, teal)", &root, &kid);

    try testing.expectEqual(@as(?[]const u8, null), kid.map().get("--a"));
    try testing.expectEqualStrings("teal", kid.get(.color));
}

test "resolving twice is the same answer, and the scratch is scratch" {
    const gpa = testing.allocator;
    var root: Specified = .init(gpa);
    defer root.deinit();
    try styled(gpa, "color:red;--a:1", null, &root);

    var out: Specified = .init(gpa);
    defer out.deinit();
    try styled(gpa, "fill:var(--a)", &root, &out);
    try testing.expectEqualStrings("1", out.get(.fill));
    try testing.expectEqual(@as(usize, 1), out.map().entries.len);

    // The same `Specified` used again keeps nothing of the last element:
    // not a value, not a custom property, and not the arena the substituted
    // text was in.
    try styled(gpa, "", &root, &out);
    try testing.expectEqualStrings("black", out.get(.fill));
    try testing.expectEqualStrings("red", out.get(.color));
    try testing.expectEqual(@as(usize, 1), out.map().entries.len);

    try styled(gpa, "fill:var(--a)", &root, &out);
    try testing.expectEqualStrings("1", out.get(.fill));
}

test "`Wide.of` is the whole value or nothing" {
    try testing.expectEqual(Wide.inherit, Wide.of("inherit").?);
    try testing.expectEqual(Wide.initial, Wide.of("  INITIAL \t").?);
    try testing.expectEqual(Wide.unset, Wide.of("unset").?);
    try testing.expectEqual(Wide.revert, Wide.of("Revert").?);
    try testing.expectEqual(@as(?Wide, null), Wide.of("inherit 0"));
    try testing.expectEqual(@as(?Wide, null), Wide.of("inherits"));
    try testing.expectEqual(@as(?Wide, null), Wide.of(""));
    try testing.expectEqual(Wide.revert_layer, Wide.of("Revert-Layer").?);
    try testing.expectEqual(@as(?Wide, null), Wide.of("revert_layer"));
}

test "`em` in `font-size` is the parent's, and everywhere else is not" {
    // The trap the early phase exists for. `font-size: 1.5em` on a child of
    // a 20px element is 30px; `margin-left: 1.5em` on that same child is
    // 45px, because by then `em` means the 30px it just became. A single
    // pass in table order reads one as the other, and does it quietly.
    const gpa = testing.allocator;
    var root: Specified = .init(gpa);
    defer root.deinit();
    var kid: Specified = .init(gpa);
    defer kid.deinit();

    try styled(gpa, "font-size:20px", null, &root);
    try styled(gpa, "font-size:1.5em;margin-left:1.5em", &root, &kid);

    const up = (try compute(&root, null, .{}));
    const here = (try compute(&kid, &up, .{}));

    try testing.expectEqual(@as(f64, 20), up.ctx.font_size);
    try testing.expectEqual(@as(f64, 30), here.ctx.font_size);

    const margin = values.parseMeasure(kid.get(.margin_left)).?;
    try testing.expectEqual(@as(f64, 45), margin.resolve(here.ctx, 0));
    // And measured in the parent's context it would have been 30, which is
    // the wrong answer this ordering is what rules out.
    try testing.expectEqual(@as(f64, 30), margin.resolve(up.ctx, 0));
}

test "`rem` is the root's size, whatever the nesting" {
    const gpa = testing.allocator;
    var root: Specified = .init(gpa);
    defer root.deinit();
    var mid: Specified = .init(gpa);
    defer mid.deinit();
    var leaf: Specified = .init(gpa);
    defer leaf.deinit();

    try styled(gpa, "font-size:10px", null, &root);
    try styled(gpa, "font-size:2em", &root, &mid);
    try styled(gpa, "font-size:2em;margin-left:3rem", &mid, &leaf);

    const a = (try compute(&root, null, .{}));
    const b = (try compute(&mid, &a, .{}));
    const c = (try compute(&leaf, &b, .{}));

    try testing.expectEqual(@as(f64, 10), a.ctx.font_size);
    try testing.expectEqual(@as(f64, 20), b.ctx.font_size);
    try testing.expectEqual(@as(f64, 40), c.ctx.font_size);
    // `rem` never moved, because the root never did.
    try testing.expectEqual(@as(f64, 10), c.ctx.root_font_size);
    const margin = values.parseMeasure(leaf.get(.margin_left)).?;
    try testing.expectEqual(@as(f64, 30), margin.resolve(c.ctx, 0));

    // At the root `em` and `rem` are the same thing, which falls out of the
    // root's size being what it computed rather than what it inherited.
    try testing.expectEqual(a.ctx.font_size, a.ctx.root_font_size);
}

test "every way of writing a font size" {
    const gpa = testing.allocator;
    var root: Specified = .init(gpa);
    defer root.deinit();
    try styled(gpa, "font-size:20px", null, &root);
    const up = (try compute(&root, null, .{}));

    const cases = [_]struct { text: []const u8, want: f64, why: []const u8 }{
        .{ .text = "", .want = 20, .why = "nothing said, and it inherits" },
        .{ .text = "font-size:medium", .want = 16, .why = "`medium` is the environment's" },
        .{ .text = "font-size:small", .want = 16 * 8.0 / 9.0, .why = "a keyword is a ratio to `medium`" },
        .{ .text = "font-size:xxx-large", .want = 48, .why = "and the top of the scale" },
        .{ .text = "font-size:larger", .want = 24, .why = "`larger` steps from the parent" },
        .{ .text = "font-size:smaller", .want = 20.0 / 1.2, .why = "and `smaller` steps back" },
        .{ .text = "font-size:150%", .want = 30, .why = "a percentage is of the parent" },
        .{ .text = "font-size:0.5em", .want = 10, .why = "as is `em`" },
        .{ .text = "font-size:1pc", .want = 16, .why = "an absolute unit is just itself" },
        .{ .text = "font-size:calc(2em + 4px)", .want = 44, .why = "a calc resolves in the parent too" },
        .{ .text = "font-size:clamp(12px, 0.5em, 1rem)", .want = 12, .why = "and so does a clamp" },
        .{ .text = "font-size:max(1em, 25px)", .want = 25, .why = "whichever of a max wins in the parent" },
        .{ .text = "font-size:-5px", .want = 20, .why = "a negative size is not one" },
        .{ .text = "font-size:banana", .want = 20, .why = "nor is a word that is not a keyword" },
        .{ .text = "font-size:inherit", .want = 20, .why = "and `inherit` was settled before this" },
    };

    for (cases) |c| {
        var kid: Specified = .init(gpa);
        defer kid.deinit();
        try styled(gpa, c.text, &root, &kid);
        const got = (try compute(&kid, &up, .{})).ctx.font_size;
        testing.expectApproxEqAbs(c.want, got, 1e-9) catch |err| {
            std.debug.print("\n  {s}: `{s}`\n", .{ c.why, c.text });
            return err;
        };
    }
}

test "a font size is clamped, so nothing measured from it overflows" {
    const gpa = testing.allocator;

    // The fuzzer's input: a root of `0.1e308em` is 1.6e308, finite but a
    // hair under the largest double, and a child of `1e308em` of that is
    // infinity -- and `line-height: normal` is 1.2 of either, which is
    // infinity whichever it was.
    var root: Specified = .init(gpa);
    defer root.deinit();
    try styled(gpa, "font-size:.1e308em", null, &root);
    const up = (try compute(&root, null, .{}));
    try testing.expectEqual(@as(f64, 10000), up.ctx.font_size);
    try testing.expectEqual(@as(f64, 10000), up.ctx.root_font_size);
    try testing.expectEqual(@as(f64, 12000), up.ctx.line_height);

    const cases = [_]struct { text: []const u8, size: f64, line: f64, why: []const u8 }{
        .{ .text = "font-size:1e308em", .size = 10000, .line = 12000, .why = "too large is the largest" },
        .{ .text = "font-size:larger", .size = 10000, .line = 12000, .why = "and `larger` cannot step past it" },
        .{ .text = "font-size:1e400px", .size = 10000, .line = 12000, .why = "nor can a number too big for a double" },
        .{ .text = "font-size:smaller", .size = 10000.0 / 1.2, .line = 10000, .why = "`smaller` still steps down from it" },
        .{ .text = "line-height:1e305", .size = 10000, .line = 12000, .why = "a ratio that overflows is not one" },
        .{ .text = "line-height:1e305em", .size = 10000, .line = 12000, .why = "nor is a length in `em` that does" },
        .{ .text = "line-height:1e305px", .size = 10000, .line = 1e305, .why = "but a large length that fits is itself" },
    };
    for (cases) |c| {
        var kid: Specified = .init(gpa);
        defer kid.deinit();
        try styled(gpa, c.text, &root, &kid);
        const got = (try compute(&kid, &up, .{}));
        testing.expectApproxEqAbs(c.size, got.ctx.font_size, 1e-9) catch |err| {
            std.debug.print("\n  {s}: `{s}`\n", .{ c.why, c.text });
            return err;
        };
        testing.expectApproxEqAbs(c.line, got.ctx.line_height, 1e-9) catch |err| {
            std.debug.print("\n  {s}: `{s}` line height\n", .{ c.why, c.text });
            return err;
        };
    }

    // The cap is the consumer's to move, and applies to `medium` itself.
    var plain: Specified = .init(gpa);
    defer plain.deinit();
    try styled(gpa, "", null, &plain);
    try testing.expectEqual(@as(f64, 40), (try compute(&plain, null, .{ .medium_font_size = 400, .max_font_size = 40 })).ctx.font_size);
}

test "a line height is measured in the size just computed" {
    const gpa = testing.allocator;
    var root: Specified = .init(gpa);
    defer root.deinit();
    try styled(gpa, "font-size:10px", null, &root);
    const up = (try compute(&root, null, .{}));

    const cases = [_]struct { text: []const u8, want: f64, why: []const u8 }{
        .{ .text = "font-size:20px", .want = 24, .why = "`normal` is 1.2 of the size" },
        .{ .text = "font-size:20px;line-height:1.5", .want = 30, .why = "a number is a ratio to it" },
        .{ .text = "font-size:20px;line-height:150%", .want = 30, .why = "and a percentage is of it" },
        .{ .text = "font-size:20px;line-height:2em", .want = 40, .why = "`em` is this element's, not the parent's" },
        .{ .text = "font-size:20px;line-height:5px", .want = 5, .why = "a length is itself" },
        .{ .text = "font-size:20px;line-height:max(1.2, 1.5)", .want = 30, .why = "a math function that is a number is a ratio" },
        .{ .text = "font-size:20px;line-height:min(2em, 30px)", .want = 30, .why = "and one that is a length is a length" },
        .{ .text = "font-size:20px;line-height:-1", .want = 24, .why = "a negative line height is not one" },
        .{ .text = "font-size:20px;line-height:banana", .want = 24, .why = "nor is a word" },
    };

    for (cases) |c| {
        var kid: Specified = .init(gpa);
        defer kid.deinit();
        try styled(gpa, c.text, &root, &kid);
        const got = (try compute(&kid, &up, .{})).ctx.line_height;
        testing.expectApproxEqAbs(c.want, got, 1e-9) catch |err| {
            std.debug.print("\n  {s}: `{s}`\n", .{ c.why, c.text });
            return err;
        };
    }

    // Which is what makes `lh` mean anything: it is the line height of the
    // element it is written on.
    var kid: Specified = .init(gpa);
    defer kid.deinit();
    try styled(gpa, "font-size:20px;line-height:1.5;margin-left:2lh", &root, &kid);
    const here = (try compute(&kid, &up, .{}));
    const margin = values.parseMeasure(kid.get(.margin_left)).?;
    try testing.expectEqual(@as(f64, 60), margin.resolve(here.ctx, 0));
}

test "`currentcolor` is what `color` came to, down the whole chain" {
    const gpa = testing.allocator;
    var root: Specified = .init(gpa);
    defer root.deinit();
    var mid: Specified = .init(gpa);
    defer mid.deinit();
    var leaf: Specified = .init(gpa);
    defer leaf.deinit();

    try styled(gpa, "color:red", null, &root);
    // `color: currentcolor` is `color: inherit`, which the specification
    // says in as many words -- so this changes nothing and must not loop.
    try styled(gpa, "color:currentcolor", &root, &mid);
    try styled(gpa, "fill:currentcolor", &mid, &leaf);

    const a = (try compute(&root, null, .{}));
    const b = (try compute(&mid, &a, .{}));
    const c = (try compute(&leaf, &b, .{}));

    const red: color.Rgba = .{ .r = 255, .g = 0, .b = 0, .a = 1 };
    try testing.expectEqualDeep(red, a.color.toRgba());
    try testing.expectEqualDeep(red, b.color.toRgba());
    try testing.expectEqualDeep(red, c.color.toRgba());

    // And what a property that takes one does with it.
    const fill = color.parse(leaf.get(.fill)).?;
    try testing.expectEqualDeep(red, fill.resolve(c.color).toRgba());

    // A `color-mix()` holding `currentcolor` is mixed with what `color`
    // means here -- on `color` itself, the parent's.
    var mixed: Specified = .init(gpa);
    defer mixed.deinit();
    try styled(gpa, "color:color-mix(in srgb, currentcolor 50%, white)", &root, &mixed);
    try testing.expectEqualDeep(
        color.Rgba{ .r = 255, .g = 128, .b = 128 },
        (try compute(&mixed, &a, .{})).color.toRgba(),
    );

    // A color no sRGB screen can show is kept as it was written, all the
    // way down, rather than moved into sRGB on the way.
    var wide: Specified = .init(gpa);
    defer wide.deinit();
    try styled(gpa, "color:color(display-p3 0 1 0)", null, &wide);
    const p3 = (try compute(&wide, null, .{})).color;
    try testing.expectEqual(color.Space.display_p3, p3.space);
    try testing.expectEqual(@as(?f64, 1), p3.components[1]);

    // With nothing said anywhere, the chain starts at black.
    var alone: Specified = .init(gpa);
    defer alone.deinit();
    try styled(gpa, "", null, &alone);
    try testing.expectEqualDeep(
        color.Rgba{ .r = 0, .g = 0, .b = 0, .a = 1 },
        (try compute(&alone, null, .{})).color.toRgba(),
    );
}

test "a logical property is the physical one the element's flow makes it" {
    const gpa = testing.allocator;
    var rtl: Specified = .init(gpa);
    defer rtl.deinit();
    try styled(gpa, "direction:rtl", null, &rtl);

    const cases = [_]struct { text: []const u8, parent: ?*const Specified = null, id: properties.Id, want: []const u8, why: []const u8 }{
        .{ .text = "margin-inline-start:5px", .id = .margin_left, .want = "5px", .why = "left to right, the inline start is the left" },
        .{ .text = "margin-inline-start:5px", .id = .margin_inline_start, .want = "5px", .why = "and the logical property reads the same" },
        .{ .text = "direction:rtl;margin-inline-start:5px", .id = .margin_right, .want = "5px", .why = "right to left, it is the right" },
        .{ .text = "padding-inline-end:3px", .parent = &rtl, .id = .padding_left, .want = "3px", .why = "and `direction` is inherited" },
        .{ .text = "margin-left:1px;margin-inline-start:2px", .id = .margin_left, .want = "2px", .why = "the later of the two wins" },
        .{ .text = "margin-inline-start:2px;margin-left:1px", .id = .margin_left, .want = "1px", .why = "whichever it is" },
        .{ .text = "margin-inline-start:2px;margin-left:1px", .id = .margin_inline_start, .want = "1px", .why = "and the logical one reads the winner" },
        .{ .text = "writing-mode:vertical-rl;inline-size:10px", .id = .height, .want = "10px", .why = "vertical, the inline size is the height" },
        .{ .text = "writing-mode:vertical-rl;inline-size:10px", .id = .width, .want = "auto", .why = "and the width is untouched" },
        .{ .text = "writing-mode:vertical-rl;inset-block-start:4px", .id = .right, .want = "4px", .why = "and blocks stack from the right" },
        .{ .text = "direction:rtl;margin-inline:1px 2px", .id = .margin_right, .want = "1px", .why = "a logical shorthand sets by flow" },
        .{ .text = "direction:rtl;margin-inline:1px 2px", .id = .margin_left, .want = "2px", .why = "at both ends" },
        .{ .text = "--x:4px 5px;margin-inline:var(--x)", .id = .margin_right, .want = "5px", .why = "one holding a `var()` too" },
        .{ .text = "border-block:2px solid", .id = .border_bottom_style, .want = "solid", .why = "and `border-block` sets both ends" },
        .{ .text = "margin:9px;margin-block-start:1px", .id = .margin_top, .want = "1px", .why = "a logical longhand after a physical shorthand" },
        .{ .text = "margin-block-start:1px;margin:9px", .id = .margin_top, .want = "9px", .why = "and the other way round" },
        .{ .text = "border-start-end-radius:3px", .id = .border_top_right_radius, .want = "3px", .why = "a corner by flow" },
    };
    for (cases) |c| {
        var got: Specified = .init(gpa);
        defer got.deinit();
        try styled(gpa, c.text, c.parent, &got);
        testing.expectEqualStrings(c.want, got.get(c.id)) catch |err| {
            std.debug.print("\n  {s}: `{s}`\n", .{ c.why, c.text });
            return err;
        };
    }
}

test "`grid-template`'s areas form is built when the element is resolved" {
    const gpa = testing.allocator;
    var s: Specified = .init(gpa);
    defer s.deinit();
    try styled(gpa, "grid-template: [top] \"a b\" 40px \"c d\" / 1fr 2fr; grid-area: b", null, &s);
    try testing.expectEqualStrings("[top] 40px auto", s.get(.grid_template_rows));
    try testing.expectEqualStrings("1fr 2fr", s.get(.grid_template_columns));
    try testing.expectEqualStrings("\"a b\" \"c d\"", s.get(.grid_template_areas));
    try testing.expectEqualStrings("b", s.get(.grid_column_end));
    // And a longhand after it replaces its part alone.
    var t: Specified = .init(gpa);
    defer t.deinit();
    try styled(gpa, "grid: \"a\" / 1fr; grid-auto-flow: column", null, &t);
    try testing.expectEqualStrings("column", t.get(.grid_auto_flow));
    try testing.expectEqualStrings("\"a\"", t.get(.grid_template_areas));
}

test "the transform properties reach a matrix through the cascade" {
    const gpa = testing.allocator;
    var s: Specified = .init(gpa);
    defer s.deinit();
    try styled(gpa, "translate: 10px; rotate: 90deg; transform: scale(2); transform-origin: 0 0", null, &s);
    const m = values.transform.compose(.{
        .transform = s.get(.transform),
        .translate = s.get(.translate),
        .rotate = s.get(.rotate),
        .scale = s.get(.scale),
        .origin = s.get(.transform_origin),
    }, .{}, .{ .width = 100, .height = 100 }).?;
    // (1, 0) is scaled to (2, 0), turned to (0, 2), and moved to (10, 2).
    const at = m.apply(1, 0, 0);
    try testing.expectApproxEqAbs(@as(f64, 10), at[0], 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 2), at[1], 1e-9);
}

test "`light-dark()` follows the element's color scheme" {
    const gpa = testing.allocator;
    const dark_reader: Environment = .{ .device = .{ .color_scheme = .dark } };
    const cases = [_]struct { text: []const u8, env: Environment = .{}, want: color.Rgba, why: []const u8 }{
        .{
            .text = "color:light-dark(white, black)",
            .env = dark_reader,
            .want = .{ .r = 255, .g = 255, .b = 255 },
            .why = "a page that says nothing is light, whatever the reader prefers",
        },
        .{
            .text = "color-scheme:light dark;color:light-dark(white, black)",
            .env = dark_reader,
            .want = .{ .r = 0, .g = 0, .b = 0 },
            .why = "one that supports both takes the reader's preference",
        },
        .{
            .text = "color-scheme:light dark;color:light-dark(white, black)",
            .want = .{ .r = 255, .g = 255, .b = 255 },
            .why = "whichever that is",
        },
        .{
            .text = "color-scheme:dark;color:light-dark(white, black)",
            .want = .{ .r = 0, .g = 0, .b = 0 },
            .why = "and one that supports only one takes that one",
        },
        .{
            .text = "color-scheme:only dark;color:light-dark(white, rgb(from currentcolor 0 g 255))",
            .want = .{ .r = 0, .g = 255, .b = 255 },
            .why = "`currentcolor` in `color` is the parent's",
        },
    };

    var root: Specified = .init(gpa);
    defer root.deinit();
    try styled(gpa, "color:lime", null, &root);

    for (cases) |c| {
        const up = (try compute(&root, null, c.env));
        var kid: Specified = .init(gpa);
        defer kid.deinit();
        try styled(gpa, c.text, &root, &kid);
        const got = (try compute(&kid, &up, c.env));
        testing.expectEqual(c.want, got.color.toRgba()) catch |err| {
            std.debug.print("\n  {s}: `{s}`\n", .{ c.why, c.text });
            return err;
        };
    }

    // It is inherited, and what an element's other colors resolve against.
    var kid: Specified = .init(gpa);
    defer kid.deinit();
    try styled(gpa, "color-scheme:dark", &root, &kid);
    var grandkid: Specified = .init(gpa);
    defer grandkid.deinit();
    try styled(gpa, "", &kid, &grandkid);
    const k = (try compute(&kid, null, .{}));
    const g = (try compute(&grandkid, &k, .{}));
    try testing.expectEqual(color.Scheme.dark, g.scheme);
    const fill = color.parse("light-dark(white, black)").?.resolveIn(g.resolving());
    try testing.expectEqual(color.Rgba{ .r = 0, .g = 0, .b = 0 }, fill.toRgba());
}

test "the environment is the consumer's, and reaches every element" {
    const gpa = testing.allocator;
    var root: Specified = .init(gpa);
    defer root.deinit();
    var kid: Specified = .init(gpa);
    defer kid.deinit();

    const env: Environment = .{
        .device = .{ .width = 800, .height = 600 },
        .medium_font_size = 10,
        .metrics = .{ .ex_height = 0.6 },
    };

    try styled(gpa, "", null, &root);
    try styled(gpa, "font-size:2ex;margin-left:10vw", &root, &kid);

    const up = (try compute(&root, null, env));
    // `medium` is the environment's, so a root that said nothing is 10px.
    try testing.expectEqual(@as(f64, 10), up.ctx.font_size);

    const here = (try compute(&kid, &up, env));
    // `ex` is the ratio the consumer supplied, of the *parent's* size.
    try testing.expectApproxEqAbs(@as(f64, 12), here.ctx.font_size, 1e-9);
    try testing.expectEqual(@as(f64, 800), here.ctx.viewport_width);

    const margin = values.parseMeasure(kid.get(.margin_left)).?;
    try testing.expectEqual(@as(f64, 80), margin.resolve(here.ctx, 0));
}
