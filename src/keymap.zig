//! GPUI keyboard shortcut registration, dispatch and shortcut discovery.
//!
//! A Keymap owns copies of its bindings, including action payloads. Query
//! results borrow bindings until the next mutation. Clone a binding
//! before dispatch if the command might change the keymap.
const std = @import("std");
const Allocator = std.mem.Allocator;
const context = @import("keymap/context.zig");
const binding = @import("keymap/binding.zig");
const actions = @import("action.zig");
const Action = actions.Action;
const Keystroke = @import("keystroke.zig").Keystroke;

pub const KeyContext = context.KeyContext;
pub const ContextEntry = context.ContextEntry;
pub const KeyBindingContextPredicate = context.KeyBindingContextPredicate;
pub const KeyBinding = binding.KeyBinding;
pub const KeyBindingMetaIndex = binding.KeyBindingMetaIndex;
pub const KeymapVersion = enum(usize) { _ };
pub const BindingIndex = enum(usize) { _ };

/// Ordered full matches and whether a longer chord may still match.
pub const Matches = struct {
    bindings: []const *const KeyBinding,
    pending: bool,

    pub fn deinit(self: Matches, allocator: Allocator) void {
        allocator.free(self.bindings);
    }
};

fn isDisabled(item: *const KeyBinding) bool {
    return item.action.isNoAction() or item.action.unbindTarget() != null;
}

fn unbinds(disabler: *const KeyBinding, target: *const KeyBinding) bool {
    const name = disabler.action.unbindTarget() orelse return false;
    return std.mem.eql(u8, name, target.action.name()) and disabler.sameKeystrokes(target);
}

fn coversContext(disabler: *const KeyBinding, target: *const KeyBinding) bool {
    const predicate = disabler.context_predicate orelse return true;
    return predicate.isSuperset(target.context_predicate orelse return false);
}

pub fn bindingEnabled(item: *const KeyBinding, stack: []const KeyContext) ?usize {
    if (item.context_predicate) |predicate| return predicate.depthOf(stack);
    return stack.len;
}

/// An allocation-free, double-ended view of all visible shortcuts for an action.
/// The map and action must outlive the iterator. Version changes end
/// iteration. Failed registrations preserve the cursor in both directions.
pub const ActionBindings = struct {
    map: *const Keymap,
    action: Action,
    generation: usize,
    front: usize = 0,
    end: usize,

    // A failed batch can grow the index list before rolling back its length.
    // Store offsets and reacquire the slice instead of retaining its address.
    fn indices(self: *const ActionBindings) ?[]const usize {
        if (self.front == self.end or self.generation != self.map.generation) return null;
        return self.map.action_indices.get(self.action.definition).?.items;
    }

    fn visible(self: ActionBindings, index: usize) ?*const KeyBinding {
        const item = &self.map.entries.items[index];
        if (!item.action.eql(self.action)) return null;
        for (self.map.disabled.items) |disabled_ix| {
            if (disabled_ix <= index) continue;
            const disabler = &self.map.entries.items[disabled_ix];
            if ((disabler.meta orelse 0) > (item.meta orelse 0)) continue;
            if (!disabler.sameKeystrokes(item) or !coversContext(disabler, item)) continue;
            if (disabler.action.isNoAction() or unbinds(disabler, item)) return null;
        }
        return item;
    }

    pub fn next(self: *ActionBindings) ?*const KeyBinding {
        const list = self.indices() orelse return null;
        while (self.front < self.end) {
            const i = list[self.front];
            self.front += 1;
            if (self.visible(i)) |item| return item;
        }
        return null;
    }

    /// The most recently registered shortcut takes display precedence.
    pub fn nextBack(self: *ActionBindings) ?*const KeyBinding {
        const list = self.indices() orelse return null;
        while (self.front < self.end) {
            self.end -= 1;
            const i = list[self.end];
            if (self.visible(i)) |item| return item;
        }
        return null;
    }
};

pub const KeySequencePrecedence = enum { deeper_or_later, deepest_then_latest };

pub const Keymap = struct {
    precedence: KeySequencePrecedence = .deeper_or_later,
    allocator: Allocator,
    entries: std.ArrayList(KeyBinding) = .empty,
    action_indices: std.AutoHashMapUnmanaged(*const actions.Definition, std.ArrayList(usize)) = .empty,
    disabled: std.ArrayList(usize) = .empty,
    generation: usize = 0,

    pub fn init(allocator: Allocator) Keymap {
        return .{ .allocator = allocator };
    }

    pub fn initWithBindings(allocator: Allocator, initial: []const KeyBinding) !Keymap {
        var result = init(allocator);
        errdefer result.deinit();
        try result.addBindings(initial);
        return result;
    }

    pub fn version(self: *const Keymap) KeymapVersion {
        return @fromBackingInt(@intCast(self.generation));
    }

    pub fn setKeySequencePrecedence(self: *Keymap, policy: KeySequencePrecedence) void {
        self.precedence = policy;
        self.generation +%= 1;
    }

    pub fn clear(self: *Keymap) void {
        for (self.entries.items) |*item| item.deinit(self.allocator);
        self.entries.clearRetainingCapacity();
        var lists = self.action_indices.valueIterator();
        while (lists.next()) |list| list.deinit(self.allocator);
        self.action_indices.clearRetainingCapacity();
        self.disabled.clearRetainingCapacity();
        self.generation +%= 1;
    }

    pub fn deinit(self: *Keymap) void {
        self.clear();
        self.entries.deinit(self.allocator);
        self.action_indices.deinit(self.allocator);
        self.disabled.deinit(self.allocator);
        self.* = undefined;
    }

    /// Append a batch atomically, including when the source is a slice of
    /// this map. A failed batch leaves the order and version unchanged.
    pub fn addBindings(self: *Keymap, items: []const KeyBinding) !void {
        const allocator = self.allocator;
        const copies = try allocator.alloc(KeyBinding, items.len);
        defer allocator.free(copies);
        var copied: usize = 0;
        errdefer for (copies[0..copied]) |*item| item.deinit(allocator);
        for (items, copies) |*original, *copy| {
            copy.* = try original.clone(allocator);
            copied += 1;
        }

        const base = self.entries.items.len;
        var indexed: usize = 0;
        errdefer while (indexed != 0) {
            indexed -= 1;
            const item = &copies[indexed];
            if (isDisabled(item)) {
                _ = self.disabled.pop();
            } else {
                const indices = self.action_indices.getPtr(item.action.definition).?;
                _ = indices.pop();
                if (indices.items.len == 0) {
                    indices.deinit(allocator);
                    _ = self.action_indices.remove(item.action.definition);
                }
            }
        };
        for (copies, base..) |*item, index| {
            if (isDisabled(item)) {
                try self.disabled.append(allocator, index);
            } else {
                const id = item.action.definition;
                const entry = try self.action_indices.getOrPut(allocator, id);
                if (!entry.found_existing) entry.value_ptr.* = .empty;
                errdefer if (!entry.found_existing) {
                    _ = self.action_indices.remove(id);
                };
                try entry.value_ptr.append(allocator, index);
            }
            indexed += 1;
        }
        try self.entries.appendSlice(allocator, copies);
        self.generation +%= 1;
    }

    /// All bindings in registration order, including NoAction and Unbind.
    pub fn bindings(self: *const Keymap) []const KeyBinding {
        return self.entries.items;
    }

    pub fn bindingsForAction(self: *const Keymap, action: Action) ActionBindings {
        const indices = self.action_indices.get(action.definition);
        return .{ .map = self, .action = action, .generation = self.generation, .end = if (indices) |list| list.items.len else 0 };
    }

    /// Return shortcuts whose first dispatch winner equals this action.
    /// Caller frees the returned pointer slice with allocator.free.
    pub fn bindingsForActionInContext(self: *const Keymap, allocator: Allocator, action: Action, stack: []const KeyContext) ![]*const KeyBinding {
        return self.bindingsForAvailableAction(allocator, action, stack, {});
    }

    /// A window can skip bindings that have no listener on the focus path.
    /// Passing void treats every action as handled for context-only queries.
    pub fn bindingsForAvailableAction(self: *const Keymap, allocator: Allocator, action: Action, stack: []const KeyContext, availability: anytype) ![]*const KeyBinding {
        var candidates = self.bindingsForAction(action);
        var result: std.ArrayList(*const KeyBinding) = .empty;
        errdefer result.deinit(allocator);
        var resolver: Resolver = .{ .allocator = allocator };
        defer resolver.deinit();
        var active: ScratchList(Ranked) = .{};
        defer active.deinit(allocator);
        while (candidates.next()) |candidate| {
            const keys = candidate.keystrokes;
            if (keys.len <= 1) {
                try resolver.resolve(self, keys, stack, null, false);
            } else {
                try resolver.resolve(self, keys[0..1], stack, null, true);
                if (!resolver.pending) continue;
                try resolver.activeExtensions(1, &active);
                if (!try resolver.reachable(self, keys, stack, 1, active.items())) continue;
                try resolver.resolve(self, keys, stack, active.items(), false);
            }
            for (resolver.winners.items()) |winner| {
                if (winner.item.action.eql(action)) {
                    try result.append(allocator, candidate);
                    break;
                }
                if (@TypeOf(availability) == void or availability.handles(winner.item.action)) break;
            }
        }
        return result.toOwnedSlice(allocator);
    }

    /// Ignore context and suppression. Includes disablers in reverse registration
    /// order. Caller frees the returned pointer slice with allocator.free.
    pub fn allBindingsForInput(self: *const Keymap, allocator: Allocator, input: []const Keystroke) ![]*const KeyBinding {
        var result: std.ArrayList(*const KeyBinding) = .empty;
        errdefer result.deinit(allocator);
        var i = self.entries.items.len;
        while (i != 0) {
            i -= 1;
            const item = &self.entries.items[i];
            if (item.matchKeystrokes(input) == false) try result.append(allocator, item);
        }
        return result.toOwnedSlice(allocator);
    }

    /// Deepest context wins, followed by latest registration. Context-free
    /// bindings have the depth of the focused component.
    pub fn bindingsForInput(self: *const Keymap, allocator: Allocator, input: []const Keystroke, stack: []const KeyContext) !Matches {
        return self.bindingsForSequence(allocator, input, stack);
    }

    /// Generic version accepting a slice of any asKeystroke implementation.
    pub fn bindingsForSequence(self: *const Keymap, allocator: Allocator, input: anytype, stack: []const KeyContext) !Matches {
        var resolver: Resolver = .{ .allocator = allocator };
        defer resolver.deinit();
        try resolver.resolve(self, input, stack, null, true);
        return .{ .bindings = try collect(allocator, resolver.winners.items()), .pending = resolver.pending };
    }

    /// Return longer shortcuts that would dispatch if completed. Caller frees
    /// the returned pointer slice with allocator.free.
    pub fn possibleNextBindingsForInput(self: *const Keymap, allocator: Allocator, input: []const Keystroke, stack: []const KeyContext) ![]*const KeyBinding {
        // Resolve disablers once against the actual typed prefix. Simulating
        // a suffix must not change which shorter bindings can intercept it.
        var prefix: Resolver = .{ .allocator = allocator };
        defer prefix.deinit();
        try prefix.resolve(self, input, stack, null, true);
        if (!prefix.pending) return &.{};

        var active: ScratchList(Ranked) = .{};
        defer active.deinit(allocator);
        try prefix.activeExtensions(input.len, &active);
        var scratch: Resolver = .{ .allocator = allocator };
        defer scratch.deinit();
        var full: std.ArrayList(Keystroke) = .empty;
        defer full.deinit(allocator);
        // The prefix winners have served their purpose. Reuse their storage
        // for the reachable subset in the same precedence order.
        const candidates = &prefix.winners;
        candidates.truncate(0);
        for (active.items()) |candidate| {
            const suffix = candidate.item.keystrokes[input.len..];
            if (suffix.len > 1) {
                // Keep actual events, since Option-S can match both alt-s and ß.
                full.clearRetainingCapacity();
                try full.appendSlice(allocator, input);
                for (suffix) |stroke| try full.append(allocator, stroke.inner);
                if (!try scratch.reachable(self, full.items, stack, input.len, active.items())) continue;
            }
            try candidates.append(allocator, candidate);
        }
        return collect(allocator, candidates.items());
    }
};

const Ranked = struct {
    index: usize,
    depth: usize,
    item: *const KeyBinding,

    fn before(_: void, a: Ranked, b: Ranked) bool {
        return if (a.depth == b.depth) a.index > b.index else a.depth > b.depth;
    }
};

fn collect(allocator: Allocator, items: []const Ranked) ![]*const KeyBinding {
    const result = try allocator.alloc(*const KeyBinding, items.len);
    for (result, items) |*dest, src| dest.* = src.item;
    return result;
}

/// Resolver scratch space. Once a list grows beyond the inline slots, reuse
/// its heap storage for subsequent prefixes until the query finishes.
fn ScratchList(comptime T: type) type {
    return struct {
        const Self = @This();
        local: [4]T = undefined,
        used: usize = 0,
        heap: std.ArrayList(T) = .empty,

        fn items(self: *Self) []T {
            return if (self.heap.capacity == 0) self.local[0..self.used] else self.heap.items;
        }

        fn append(self: *Self, a: Allocator, value: T) !void {
            if (self.heap.capacity == 0) {
                if (self.used < self.local.len) {
                    self.local[self.used] = value;
                    self.used += 1;
                    return;
                }
                try self.heap.ensureTotalCapacity(a, self.used + 1);
                self.heap.appendSliceAssumeCapacity(&self.local);
            }
            try self.heap.append(a, value);
        }

        fn truncate(self: *Self, len: usize) void {
            if (self.heap.capacity == 0) self.used = len else self.heap.shrinkRetainingCapacity(len);
        }

        fn deinit(self: *Self, a: Allocator) void {
            self.heap.deinit(a);
        }
    };
}

/// The temporary lists are reused when testing multiple completions against
/// one stack. Filtered candidates have already passed the disabler checks.
const Resolver = struct {
    allocator: Allocator,
    winners: ScratchList(Ranked) = .{},
    longer: ScratchList(Ranked) = .{},
    unbound: ScratchList(*const KeyBinding) = .{},
    pending: bool = false,

    fn deinit(self: *Resolver) void {
        self.winners.deinit(self.allocator);
        self.longer.deinit(self.allocator);
        self.unbound.deinit(self.allocator);
    }

    fn resolve(self: *Resolver, map: *const Keymap, input: anytype, stack: []const KeyContext, filtered: ?[]const Ranked, comptime check_pending: bool) !void {
        self.winners.truncate(0);
        self.longer.truncate(0);
        self.unbound.truncate(0);
        self.pending = false;
        if (filtered) |subset| {
            for (subset) |candidate| {
                const more = candidate.item.matchSequence(input) orelse continue;
                try self.record(candidate, more, check_pending);
            }
            // activeExtensions already sorted and removed all disablers.
            if (check_pending) self.pending = self.hasPending(map.precedence, input.len, true);
            return;
        } else {
            for (map.entries.items, 0..) |*item, i| {
                const more = item.matchSequence(input) orelse continue;
                if (more and !check_pending) continue;
                const depth = bindingEnabled(item, stack) orelse continue;
                try self.record(.{ .index = i, .depth = depth, .item = item }, more, check_pending);
            }
        }
        std.mem.sortUnstable(Ranked, self.winners.items(), {}, Ranked.before);
        var written: usize = 0;
        var threshold: ?u32 = null;
        dispatch: for (self.winners.items()) |candidate| {
            const item = candidate.item;
            const source = item.meta orelse 0;
            if (item.action.isNoAction()) {
                threshold = @min(threshold orelse source, source);
                continue;
            }
            if (threshold) |max| if (source >= max) continue;
            if (item.action.unbindTarget() != null) {
                try self.unbound.append(self.allocator, item);
                continue;
            }
            for (self.unbound.items()) |disabler| {
                if ((disabler.meta orelse 0) <= source and unbinds(disabler, item)) continue :dispatch;
            }
            self.winners.items()[written] = candidate;
            written += 1;
        }
        self.winners.truncate(written);
        if (check_pending) self.pending = self.hasPending(map.precedence, input.len, false);
    }

    fn record(self: *Resolver, candidate: Ranked, more: bool, comptime check_pending: bool) !void {
        if (!more) {
            try self.winners.append(self.allocator, candidate);
        } else if (check_pending) try self.longer.append(self.allocator, candidate);
    }

    fn hasPending(self: *Resolver, policy: KeySequencePrecedence, typed: usize, comptime filtered: bool) bool {
        for (self.longer.items()) |candidate| {
            if (self.winners.items().len != 0) {
                const first = self.winners.items()[0];
                const wait = switch (policy) {
                    .deeper_or_later => candidate.depth > first.depth or candidate.index > first.index,
                    .deepest_then_latest => Ranked.before({}, candidate, first),
                };
                if (!wait) continue;
            }
            if (filtered or self.enabledExtension(candidate, typed)) return true;
        }
        return false;
    }

    fn enabledExtension(self: *Resolver, candidate: Ranked, typed: usize) bool {
        if (isDisabled(candidate.item)) return false;
        // Both already match the typed prefix, which can differ from the binding.
        for (self.longer.items()) |other| {
            if (!Ranked.before({}, other, candidate)) continue;
            const mask = other.item;
            if ((mask.meta orelse 0) > (candidate.item.meta orelse 0)) continue;
            if (unbinds(mask, candidate.item)) return false;
            if (!mask.action.isNoAction() or mask.keystrokes.len != candidate.item.keystrokes.len) continue;
            for (candidate.item.keystrokes[typed..], mask.keystrokes[typed..]) |key, target| {
                if (!key.inner.shouldMatch(target)) break;
            } else return false;
        }
        return true;
    }

    // GPUI tests each mask against the candidate's own untyped suffix.
    // Later simulated events can match a different physical key through
    // key_char, so reapplying masks at intermediate steps is not equivalent.
    fn activeExtensions(self: *Resolver, typed: usize, active: *ScratchList(Ranked)) !void {
        active.truncate(0);
        for (self.longer.items()) |candidate| {
            if (self.enabledExtension(candidate, typed)) try active.append(self.allocator, candidate);
        }
        std.mem.sortUnstable(Ranked, active.items(), {}, Ranked.before);
    }

    fn reachable(self: *Resolver, map: *const Keymap, keys: anytype, stack: []const KeyContext, typed: usize, subset: []const Ranked) !bool {
        var n = typed + 1;
        while (n < keys.len) : (n += 1) {
            try self.resolve(map, keys[0..n], stack, subset, true);
            if (!self.pending) return false;
        }
        return true;
    }
};

const testing = std.testing;
const alloc = testing.allocator;
const alpha = Action.unit("test_only::ActionAlpha");
const beta = Action.unit("test_only::ActionBeta");
const gamma = Action.unit("test_only::ActionGamma");
const delta = Action.unit("test_only::ActionDelta");
const no_action = Action.noAction();

test "binding depth, action lookup, order, version and reset" {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const items = [_]KeyBinding{
        try KeyBinding.init(a, "ctrl-a", alpha, null),
        try KeyBinding.init(a, "ctrl-a", beta, "Pane"),
        try KeyBinding.init(a, "ctrl-a", gamma, "Editor && mode==full"),
    };
    var map = Keymap.init(alloc);
    defer map.deinit();
    const initial = map.version();
    try map.addBindings(&items);
    const added = map.version();
    try testing.expect(added != initial);
    try testing.expectEqual(3, map.bindings().len);
    const stack = &[_]KeyContext{ try KeyContext.parse(a, "Pane"), try KeyContext.parse(a, "Editor mode=full") };
    try testing.expectEqual(0, bindingEnabled(&items[0], &.{}));
    try testing.expectEqual(2, bindingEnabled(&items[0], stack));
    try testing.expectEqual(1, bindingEnabled(&items[1], stack));
    try testing.expectEqual(2, bindingEnabled(&items[2], stack));
    try testing.expectEqual(null, bindingEnabled(&items[2], &.{try KeyContext.parse(a, "Editor")}));
    const ctrl_a = try Keystroke.parse(a, "ctrl-a");
    const matches = try map.bindingsForInput(alloc, &.{ctrl_a}, stack);
    defer matches.deinit(alloc);
    try testing.expect(!matches.pending);
    try expectActions(matches.bindings, &.{ gamma, alpha, beta });
    const all = try map.allBindingsForInput(alloc, &.{ctrl_a});
    defer alloc.free(all);
    try expectActions(all, &.{ gamma, beta, alpha });
    const active = try map.bindingsForActionInContext(alloc, gamma, stack);
    defer alloc.free(active);
    try expectActions(active, &.{gamma});
    const shadowed = try map.bindingsForActionInContext(alloc, beta, stack);
    defer alloc.free(shadowed);
    try expectActions(shadowed, &.{});
    try map.addBindings(map.bindings());
    try testing.expectEqual(6, map.bindings().len);
    map.clear();
    try testing.expect(map.version() != added);
    try testing.expectEqual(0, map.bindings().len);
    var iter = map.bindingsForAction(alpha);
    try testing.expect(iter.next() == null);
}

fn expectActions(actual: []const *const KeyBinding, expected: []const Action) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (actual, expected) |item, action| try testing.expect(item.action.eql(action));
}

test "context-specific suppression, source precedence and targeted unbinding" {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const stack = &[_]KeyContext{ try KeyContext.parse(a, "Workspace"), try KeyContext.parse(a, "Editor mode=full showing_completions edit_prediction") };
    const input = &[_]Keystroke{try Keystroke.parse(a, "ctrl-x")};
    const global = try KeyBinding.init(a, "ctrl-x", alpha, null);
    const workspace = try KeyBinding.init(a, "ctrl-x", beta, "Workspace");
    const editor = try KeyBinding.init(a, "ctrl-x", gamma, "Editor");
    const extra = try KeyBinding.init(a, "ctrl-x", delta, "Editor && showing_completions");
    const disable_workspace = try KeyBinding.init(a, "ctrl-x", no_action, "Workspace");
    const disable_editor = try KeyBinding.init(a, "ctrl-x", no_action, "Editor");
    const specific = try KeyBinding.init(a, "ctrl-x", no_action, "Editor && mode == full");
    const disable_all = try KeyBinding.init(a, "ctrl-x", no_action, null);
    const targeted = try KeyBinding.init(a, "ctrl-x", .unbind(gamma.name()), "Editor && edit_prediction");
    const user = 0;
    const vim = 1;
    const base = 2;
    const default = 3;

    const cases = [_]struct { []const KeyBinding, []const Action }{
        .{ &.{ workspace, editor }, &.{ gamma, beta } },
        .{ &.{ editor, workspace }, &.{ gamma, beta } },
        .{ &.{ editor, disable_workspace }, &.{gamma} },
        .{ &.{ workspace, disable_editor }, &.{} },
        .{ &.{ editor, disable_editor }, &.{} },
        .{ &.{ global, disable_all }, &.{} },
        .{ &.{ editor, specific }, &.{} },
        .{ &.{ editor, extra, targeted }, &.{delta} },
        .{ &.{ editor.withMeta(default), disable_editor.withMeta(base) }, &.{} },
        .{ &.{ disable_editor.withMeta(default), disable_editor.withMeta(base), global.withMeta(user) }, &.{alpha} },
        .{ &.{ disable_editor.withMeta(base), workspace.withMeta(user) }, &.{beta} },
        .{ &.{ editor.withMeta(default), disable_editor.withMeta(base), extra.withMeta(vim) }, &.{delta} },
        .{ &.{ editor.withMeta(default), extra.withMeta(vim), disable_editor.withMeta(user) }, &.{} },
        .{ &.{ editor.withMeta(default), extra.withMeta(user) }, &.{ delta, gamma } },
        .{ &.{ extra.withMeta(vim), disable_editor.withMeta(base) }, &.{delta} },
        .{ &.{ editor.withMeta(default), specific.withMeta(base), disable_all.withMeta(default) }, &.{} },
        .{ &.{ editor.withMeta(default), disable_editor.withMeta(vim), disable_all.withMeta(base) }, &.{} },
    };
    for (cases) |case| {
        var map = try Keymap.initWithBindings(alloc, case[0]);
        defer map.deinit();
        const result = try map.bindingsForInput(alloc, input, stack);
        defer result.deinit(alloc);
        try expectActions(result.bindings, case[1]);
        try testing.expect(!result.pending);
    }
    var map = try Keymap.initWithBindings(alloc, &.{ editor, specific });
    defer map.deinit();
    const regular = try map.bindingsForInput(a, input, &.{try KeyContext.parse(a, "Editor")});
    try expectActions(regular.bindings, &.{gamma});
    const elsewhere = try map.bindingsForInput(a, input, &.{try KeyContext.parse(a, "Terminal")});
    try testing.expectEqual(0, elsewhere.bindings.len);
}

test "pending chords, disabled prefixes, later full bindings and surviving siblings" {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const stack = &[_]KeyContext{ try KeyContext.parse(a, "Workspace"), try KeyContext.parse(a, "Pane"), try KeyContext.parse(a, "Editor vim_mode=normal") };
    const input = &[_]Keystroke{ try Keystroke.parse(a, "space"), try Keystroke.parse(a, "w"), try Keystroke.parse(a, "w") };
    const chord = try KeyBinding.init(a, "space w w", alpha, "Workspace");
    const disabled = try KeyBinding.init(a, "space w w", no_action, "Editor");
    const sibling = try KeyBinding.init(a, "space w x", beta, "Editor");
    const outer = try KeyBinding.init(a, "space w x", gamma, "Workspace");
    const prefix = try KeyBinding.init(a, "space", delta, "vim_mode == normal");
    const blocked_prefix = try KeyBinding.init(a, "space", no_action, "Editor");
    var map = try Keymap.initWithBindings(alloc, &.{ chord, disabled });
    defer map.deinit();
    for (1..4) |length| {
        const workspace = try map.bindingsForInput(a, input[0..length], stack[0..1]);
        try testing.expectEqual(length < 3, workspace.pending);
        try expectActions(workspace.bindings, if (length < 3) &.{} else &.{alpha});
        const editor = try map.bindingsForInput(a, input[0..length], stack);
        try testing.expect(!editor.pending and editor.bindings.len == 0);
    }

    const cases = [_]struct { []const KeyBinding, []const Action, bool }{
        .{ &.{ chord, disabled, sibling }, &.{}, true }, .{ &.{ chord, sibling, disabled }, &.{}, true },
        .{ &.{ chord, outer, disabled }, &.{}, true },   .{ &.{ chord, blocked_prefix }, &.{}, true },
        .{ &.{ chord, prefix }, &.{delta}, false },      .{ &.{ prefix, chord }, &.{delta}, true },
        .{ &.{ prefix, disabled }, &.{delta}, false },   .{ &.{ chord, disabled, chord }, &.{}, false },
    };
    for (cases) |case| {
        map.clear();
        try map.addBindings(case[0]);
        const result = try map.bindingsForInput(a, input[0..1], stack);
        try expectActions(result.bindings, case[1]);
        try testing.expectEqual(case[2], result.pending);
    }
    map.clear();
    map.setKeySequencePrecedence(.deepest_then_latest);
    try map.addBindings(&.{ prefix, chord });
    try testing.expect(!(try map.bindingsForInput(a, input[0..1], stack)).pending);
    try testing.expectEqual(0, (try map.possibleNextBindingsForInput(a, input[0..1], stack)).len);
    map.clear();
    try map.addBindings(&.{ chord, outer, disabled });
    for (1..3) |length| {
        const possible = try map.possibleNextBindingsForInput(alloc, input[0..length], stack);
        defer alloc.free(possible);
        try expectActions(possible, &.{gamma});
        try testing.expectEqualStrings("x", possible[0].keystrokes[2].inner.key);
    }
}

test "shortcut discovery resolves the complete chord and retains the original typed prefix" {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const stack = &[_]KeyContext{ try KeyContext.parse(a, "Workspace"), try KeyContext.parse(a, "Editor") };
    const input = &[_]Keystroke{try Keystroke.parse(a, "ctrl-k")};
    const first = try KeyBinding.init(a, "ctrl-k a", alpha, "Editor");
    const second = try KeyBinding.init(a, "ctrl-k b", beta, "Editor");
    const outer = try KeyBinding.init(a, "ctrl-k a", gamma, "Workspace");
    const disabled = try KeyBinding.init(a, "ctrl-k a", no_action, "Editor");
    const unbound = try KeyBinding.init(a, "ctrl-k a", .unbind(alpha.name()), "Editor");
    const terminal = try KeyBinding.init(a, "ctrl-k b", no_action, "Terminal");
    const user = try KeyBinding.init(a, "ctrl-k a", delta, "Editor");
    const cases = [_]struct { []const KeyBinding, []const Action }{
        .{ &.{ first, second, disabled }, &.{beta} },
        .{ &.{ first, second, unbound }, &.{beta} },
        .{ &.{ first.withMeta(3), disabled.withMeta(2), user.withMeta(0) }, &.{delta} },
        .{ &.{ outer, first, second, unbound, terminal }, &.{ beta, gamma } },
        .{ &.{ first, second, outer }, &.{ beta, alpha, gamma } },
    };
    for (cases) |case| {
        var map = try Keymap.initWithBindings(alloc, case[0]);
        defer map.deinit();
        const possible = try map.possibleNextBindingsForInput(alloc, input, stack);
        defer alloc.free(possible);
        try expectActions(possible, case[1]);
    }
    var map = try Keymap.initWithBindings(alloc, &.{
        try KeyBinding.init(a, "ß a", alpha, null),
        try KeyBinding.init(a, "alt-s a", no_action, null),
    });
    defer map.deinit();
    const typed = &[_]Keystroke{ try Keystroke.parse(a, "alt-s->ß"), try Keystroke.parse(a, "a") };
    try expectActions(try map.possibleNextBindingsForInput(a, typed[0..1], &.{}), &.{});
    try expectActions((try map.bindingsForInput(a, typed, &.{})).bindings, &.{});
}

test "action iterator uses payload equality and only hides covered predicates" {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const Payload = struct {
        pub const action_name = "test_only::Select";
        count: u32,
    };
    const one = try Action.init(a, Payload{ .count = 1 });
    const two = try Action.init(a, Payload{ .count = 2 });
    var map = try Keymap.initWithBindings(alloc, &.{
        try KeyBinding.init(a, "ctrl-a", alpha, "Pane"),
        try KeyBinding.init(a, "ctrl-b", beta, "Editor && mode == full"),
        try KeyBinding.init(a, "ctrl-c", gamma, "Workspace"),
        try KeyBinding.init(a, "ctrl-a", no_action, "Pane && active"),
        try KeyBinding.init(a, "ctrl-b", no_action, "Editor"),
        try KeyBinding.init(a, "tab", alpha, "Editor"),
        try KeyBinding.init(a, "tab", .unbind(alpha.name()), "Editor && edit_prediction"),
        try KeyBinding.init(a, "tab", beta, "Editor && edit_prediction"),
        try KeyBinding.init(a, "tab", .unbind(beta.name()), "Editor"),
        try KeyBinding.init(a, "1", one, null),
        try KeyBinding.init(a, "2", two, null),
        try KeyBinding.init(a, "1", no_action, "Editor"),
    });
    defer map.deinit();
    var as = map.bindingsForAction(alpha);
    try testing.expectEqualStrings("tab", as.nextBack().?.keystrokes[0].inner.key);
    try testing.expectEqualStrings("a", as.next().?.keystrokes[0].inner.key);
    try testing.expect(as.nextBack() == null);
    var bs = map.bindingsForAction(beta);
    try testing.expect(bs.next() == null);
    var gs = map.bindingsForAction(gamma);
    try testing.expectEqualStrings("c", gs.next().?.keystrokes[0].inner.key);
    var ones = map.bindingsForAction(one);
    try testing.expectEqualStrings("1", ones.next().?.keystrokes[0].inner.key);
    try testing.expect(ones.next() == null);
    var disabled = map.bindingsForAction(no_action);
    try testing.expect(disabled.next() == null);
}

fn exerciseOwnership(gpa: Allocator) !void {
    var ctx = try KeyContext.parse(gpa, "Workspace active mode=normal");
    defer ctx.deinit(gpa);
    var predicate = try KeyBindingContextPredicate.parse(gpa, "Workspace && !(mode == preview)");
    defer predicate.deinit(gpa);
    var item = try KeyBinding.load(gpa, "ctrl-k a->α", alpha, .{ .context_predicate = predicate, .action_input = "{}" });
    defer item.deinit(gpa);
    var disable = try KeyBinding.init(gpa, "ctrl-k a->α", .unbind(alpha.name()), null);
    defer disable.deinit(gpa);
    var map = try Keymap.initWithBindings(gpa, &.{item});
    defer map.deinit();
    const before = map.version();
    map.addBindings(&.{ disable, item, disable }) catch |err| {
        try testing.expectEqual(before, map.version());
        try testing.expectEqual(1, map.bindings().len);
        try testing.expectEqual(0, map.disabled.items.len);
        var iter = map.bindingsForAction(alpha);
        try testing.expect(iter.next() != null and iter.next() == null);
        return err;
    };
    const first: Keystroke = .{ .key = "k", .modifiers = .controlKey() };
    const matches = try map.bindingsForInput(gpa, &.{first}, &.{ctx});
    defer matches.deinit(gpa);
    try testing.expect(!matches.pending);
    const possible = try map.possibleNextBindingsForInput(gpa, &.{first}, &.{ctx});
    defer gpa.free(possible);
    try testing.expectEqual(0, possible.len);
}

test "allocation failures preserve keymap and release partial parses, clones and results" {
    try testing.checkAllAllocationFailures(alloc, exerciseOwnership, .{});
}

test "completion results agree with dispatch at every remaining prefix" {
    // Check discovery against actual dispatch, independently of how it reuses
    // matches. A typed event can activate two different physical sequences.
    const chords = [_][]const u8{ "alt-s", "ß", "alt-s x", "ß x", "alt-s x y", "ß x y", "alt-s x y z", "ß x y z", "ß z", "alt-s w" };
    const contexts = [_]?[]const u8{ null, "Editor", "Pane", "Pane>Editor", "!Editor" };
    const commands = [_]Action{ alpha, beta, gamma, no_action, .unbind(alpha.name()) };
    var rng = std.Random.DefaultPrng.init(0x4b455953);
    const random = rng.random();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    for (0..128) |sample| {
        _ = arena.reset(.retain_capacity);
        const stack = [_]KeyContext{ try .parse(a, "Pane"), try .parse(a, "Editor") };
        const strokes = [_]Keystroke{ try .parse(a, "alt-s->ß"), try .parse(a, "x"), try .parse(a, "y") };
        var map = Keymap.init(a);
        defer map.deinit();
        for (0..20) |_| {
            const chord = chords[random.uintLessThan(usize, chords.len)];
            const context_name = contexts[random.uintLessThan(usize, contexts.len)];
            const command = commands[random.uintLessThan(usize, commands.len)];
            const b = try KeyBinding.init(a, chord, command, context_name);
            try map.addBindings(&.{b.withMeta(random.uintLessThan(u32, 3))});
        }
        for ([_]KeySequencePrecedence{ .deeper_or_later, .deepest_then_latest }) |policy| {
            map.setKeySequencePrecedence(policy);
            for (0..strokes.len + 1) |typed| {
                errdefer std.debug.print("case {d}, policy {s}, typed {d}\n", .{ sample, @tagName(policy), typed });
                const input = strokes[0..typed];
                const possible = try map.possibleNextBindingsForInput(a, input, &stack);
                var count: usize = 0;
                for (map.bindings()) |*binding_item| {
                    if (binding_item.matchKeystrokes(input) != true) continue;
                    var full: [4]Keystroke = undefined;
                    @memcpy(full[0..typed], input);
                    for (binding_item.keystrokes[typed..], typed..) |stroke, i| full[i] = stroke.inner;
                    const length = binding_item.keystrokes.len;
                    for (typed..length) |n| {
                        const prefix = try map.bindingsForInput(a, full[0..n], &stack);
                        if (!prefix.pending) break;
                    } else {
                        const result = try map.bindingsForInput(a, full[0..length], &stack);
                        for (result.bindings) |winner| if (winner == binding_item) {
                            try testing.expect(std.mem.findScalar(*const KeyBinding, possible, winner) != null);
                            count += 1;
                            break;
                        };
                    }
                }
                try testing.expectEqual(count, possible.len);
            }
        }
    }
}

test "shortcut completion unwinds partial allocations while checking intermediate prefixes" {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const stack = [_]KeyContext{try .parse(a, "Editor")};
    var map = try Keymap.initWithBindings(a, &.{
        try KeyBinding.init(a, "ctrl-k x", alpha, "Editor"),
        try KeyBinding.init(a, "ctrl-k x y", beta, "Editor"),
        try KeyBinding.init(a, "ctrl-k x y z", gamma, "Editor"),
    });
    defer map.deinit();
    const Check = struct {
        fn run(gpa: Allocator, source: *const Keymap, contexts: []const KeyContext) !void {
            const first = Keystroke{ .key = "k", .modifiers = .controlKey() };
            const result = try source.possibleNextBindingsForInput(gpa, &.{first}, contexts);
            defer gpa.free(result);
            try expectActions(result, &.{ gamma, beta, alpha });
        }
    };
    try testing.checkAllAllocationFailures(alloc, Check.run, .{ &map, &stack });
}

test "action iterators stop on keymap version changes in both directions" {
    var item = try KeyBinding.init(alloc, "ctrl-a", alpha, null);
    defer item.deinit(alloc);
    var map = try Keymap.initWithBindings(alloc, &.{item});
    defer map.deinit();
    var forward = map.bindingsForAction(alpha);
    var backward = forward;
    try map.addBindings(&.{item});
    try testing.expect(forward.next() == null);
    try testing.expect(backward.nextBack() == null);
    var stale = map.bindingsForAction(alpha);
    try testing.expect(stale.next() != null);
    map.clear();
    try testing.expect(stale.nextBack() == null);
}

test "failed mixed batches preserve partially consumed action iterators" {
    const Check = struct {
        fn run(gpa: Allocator, items: []const KeyBinding) !void {
            var map = try Keymap.initWithBindings(gpa, items[0..4]);
            defer map.deinit();
            var iter = map.bindingsForAction(alpha);
            try testing.expect(iter.next().? == &map.bindings()[0]);
            try testing.expect(iter.nextBack().? == &map.bindings()[3]);
            var batch: [20]KeyBinding = @splat(items[0]);
            batch[0] = items[4];
            batch[1] = items[5];
            const version = map.version();
            map.addBindings(&batch) catch |err| {
                try testing.expectEqual(version, map.version());
                try testing.expectEqual(4, map.bindings().len);
                try testing.expectEqual(0, map.disabled.items.len);
                try testing.expect(!map.action_indices.contains(beta.definition));
                try testing.expect(iter.nextBack().? == &map.bindings()[2]);
                try testing.expect(iter.next().? == &map.bindings()[1]);
                try testing.expect(iter.nextBack() == null);
                return err;
            };
            try testing.expect(iter.next() == null);
            try testing.expectEqual(24, map.bindings().len);
        }
    };
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const items = [_]KeyBinding{
        try KeyBinding.init(a, "a", alpha, null),
        try KeyBinding.init(a, "b", alpha, null),
        try KeyBinding.init(a, "c", alpha, null),
        try KeyBinding.init(a, "d", alpha, null),
        try KeyBinding.init(a, "e", beta, null),
        try KeyBinding.init(a, "f", no_action, null),
    };
    try testing.checkAllAllocationFailures(alloc, Check.run, .{&items});
}

test "keymap common matches allocate only the returned binding slice" {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var map = try Keymap.initWithBindings(alloc, &.{
        try KeyBinding.init(a, "a", alpha, null),
        try KeyBinding.init(a, "b c", alpha, null),
        try KeyBinding.init(a, "d", alpha, null),
        try KeyBinding.init(a, "d", beta, null),
        try KeyBinding.init(a, "d", .unbind(alpha.name()), null),
        try KeyBinding.init(a, "d e", gamma, null),
        try KeyBinding.init(a, "f", alpha, null),
        try KeyBinding.init(a, "f", no_action, null),
    });
    defer map.deinit();
    var counter = testing.FailingAllocator.init(alloc, .{});
    const gpa = counter.allocator();
    var costs: [4]usize = undefined;
    for ([_][]const u8{ "a", "b", "d", "f" }, 0..) |key, i| {
        const before = counter.allocations;
        const matches = try map.bindingsForInput(gpa, &.{.{ .key = key }}, &.{});
        defer matches.deinit(gpa);
        costs[i] = counter.allocations - before;
        try testing.expectEqual(i == 1 or i == 2, matches.pending);
        switch (i) {
            0 => try expectActions(matches.bindings, &.{alpha}),
            2 => try expectActions(matches.bindings, &.{beta}),
            else => try expectActions(matches.bindings, &.{}),
        }
    }
    try testing.expectEqual(counter.allocations, counter.deallocations);
    try testing.expectEqual([4]usize{ 1, 0, 1, 0 }, costs);
}

test "keymap spilled resolver preserves winners and prefix order through reuse and allocation failure" {
    const Check = struct {
        fn run(a: Allocator, map: *const Keymap) !void {
            var resolver: Resolver = .{ .allocator = a };
            defer resolver.deinit();
            const first = [_]Keystroke{.{ .key = "k" }};
            const complete = first ++ [_]Keystroke{.{ .key = "t" }};
            for (0..2) |_| {
                try resolver.resolve(map, &first, &.{}, null, true);
                try testing.expect(resolver.pending);
                try testing.expectEqual(9, resolver.winners.items().len);
                try testing.expectEqual(9, resolver.longer.items().len);
                try testing.expectEqual(9, resolver.unbound.items().len);
                for (resolver.winners.items(), 0..) |winner, i| try testing.expectEqual(4 * (8 - i), winner.index);
                for (resolver.longer.items(), 0..) |candidate, i| try testing.expectEqual(4 * i + 3, candidate.index);
                try resolver.resolve(map, &complete, &.{}, null, true);
                try testing.expect(!resolver.pending);
                try testing.expectEqual(9, resolver.winners.items().len);
                for (resolver.winners.items(), 0..) |winner, i| try testing.expectEqual(4 * (8 - i) + 3, winner.index);
                try resolver.resolve(map, &[_]Keystroke{.{ .key = "z" }}, &.{}, null, true);
                try testing.expect(!resolver.pending);
                try testing.expectEqual(0, resolver.winners.items().len);
                try testing.expectEqual(0, resolver.longer.items().len);
                try testing.expectEqual(0, resolver.unbound.items().len);
            }
        }
    };
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const batch = [_]KeyBinding{
        try KeyBinding.init(a, "k", alpha, null),
        try KeyBinding.init(a, "k", beta, null),
        try KeyBinding.init(a, "k", .unbind(beta.name()), null),
        try KeyBinding.init(a, "k t", gamma, null),
    };
    var map = Keymap.init(alloc);
    defer map.deinit();
    for (0..9) |_| try map.addBindings(&batch);
    try testing.checkAllAllocationFailures(alloc, Check.run, .{&map});
}

test "keymap completion freezes disablers before simulating an Option-S suffix" {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const typed = [_]Keystroke{ try .parse(a, "k"), try .parse(a, "alt-s->ß") };
    for ([_][]const u8{ "k ß", "k alt-s" }, 0..) |mask, i| {
        var map = try Keymap.initWithBindings(alloc, &.{
            try KeyBinding.init(a, "k alt-s->ß x", alpha, null),
            try KeyBinding.init(a, "k alt-s", beta, null),
            try KeyBinding.init(a, mask, no_action, null),
        });
        defer map.deinit();
        for ([_]KeySequencePrecedence{ .deeper_or_later, .deepest_then_latest }) |policy| {
            map.setKeySequencePrecedence(policy);
            for (0..3) |n| {
                const possible = try map.possibleNextBindingsForInput(alloc, typed[0..n], &.{});
                defer alloc.free(possible);
                try expectActions(possible, &.{if (i == 0 and n < 2) beta else alpha});
                const actual = try map.bindingsForInput(alloc, typed[0..n], &.{});
                defer actual.deinit(alloc);
                try testing.expect(actual.pending);
                try testing.expectEqual(0, actual.bindings.len);
            }
            const shortcuts = try map.bindingsForActionInContext(alloc, alpha, &.{});
            defer alloc.free(shortcuts);
            try testing.expectEqual(i, shortcuts.len);
            if (i == 1) try testing.expect(shortcuts[0] == &map.bindings()[0]);
        }
    }
}
