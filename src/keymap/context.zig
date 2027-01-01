//! Key contexts are ordered sets. Predicates evaluate a stack from root to
//! focus. They own an immutable syntax tree, so they can outlive the source.
const std = @import("std");
const unicode = @import("unicode.zig");
const OperatingSystem = @import("../keystroke.zig").OperatingSystem;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const String = []const u8;

fn same(left: String, right: String) bool {
    return std.mem.eql(u8, left, right);
}

fn isIdentifier(cp: u21) bool {
    return cp == '_' or cp == '-' or unicode.isAlphanumeric(cp);
}

fn isVimOperator(cp: u21) bool {
    return switch (cp) {
        '>', '<', '~', '"', '?' => true,
        else => false,
    };
}

fn isPredicateChar(cp: u21) bool {
    // A leading '>' can be a Vim operator value. After a name it
    // introduces the descendant selector, even without whitespace.
    return cp != '>' and (isIdentifier(cp) or isVimOperator(cp));
}

fn skipWhitespace(rest: *String) void {
    _ = unicode.consumeWhile(rest, unicode.isWhitespace);
}

pub const ContextEntry = struct {
    key: String,
    value: ?String = null,

    fn eql(self: ContextEntry, other: ContextEntry) bool {
        if (!same(self.key, other.key)) return false;
        if (self.value) |s| return same(s, other.value orelse return false);
        return other.value == null;
    }
};

/// First occurrence wins, including when an identifier shadows a key/value pair.
pub const KeyContext = struct {
    entries: std.ArrayList(ContextEntry) = .empty,

    pub fn newWithDefaults(allocator: Allocator, os: OperatingSystem) !KeyContext {
        var result: KeyContext = .{};
        try result.set(allocator, "os", switch (os) {
            .mac => "macos",
            .linux, .illumos, .freebsd => "linux",
            .windows => "windows",
            .ios => "ios",
            .android => "android",
            .unknown => "unknown",
        });
        return result;
    }

    /// Parse a whitespace-separated list of identifiers and key=value pairs.
    pub fn parse(allocator: Allocator, source: String) !KeyContext {
        if (!std.unicode.utf8ValidateSlice(source)) return error.InvalidUtf8;
        var result: KeyContext = .{};
        errdefer result.deinit(allocator);
        var rest = source;
        skipWhitespace(&rest);
        while (rest.len != 0) {
            const key = unicode.consumeWhile(&rest, isIdentifier);
            if (key.len == 0) return error.UnexpectedCharacter;
            skipWhitespace(&rest);
            if (rest.len != 0 and rest[0] == '=') {
                rest = rest[1..];
                skipWhitespace(&rest);
                const value = unicode.consumeWhile(&rest, isIdentifier);
                skipWhitespace(&rest);
                try result.set(allocator, key, value);
            } else try result.add(allocator, key);
        }
        return result;
    }

    fn truncate(self: *KeyContext, allocator: Allocator, len: usize) void {
        for (self.entries.items[len..]) |entry| {
            allocator.free(entry.key);
            if (entry.value) |v| allocator.free(v);
        }
        self.entries.shrinkRetainingCapacity(len);
    }

    pub fn clear(self: *KeyContext, allocator: Allocator) void {
        self.truncate(allocator, 0);
    }

    pub fn deinit(self: *KeyContext, allocator: Allocator) void {
        self.clear(allocator);
        self.entries.deinit(allocator);
        self.* = undefined;
    }

    pub fn clone(self: KeyContext, allocator: Allocator) !KeyContext {
        var result: KeyContext = .{};
        errdefer result.deinit(allocator);
        try result.extend(allocator, self);
        return result;
    }

    pub fn eql(self: KeyContext, other: KeyContext) bool {
        if (self.entries.items.len != other.entries.items.len) return false;
        for (self.entries.items, other.entries.items) |lhs, rhs| if (!lhs.eql(rhs)) return false;
        return true;
    }

    pub fn isEmpty(self: KeyContext) bool {
        return self.entries.items.len == 0;
    }

    /// First identifier, usually the component name.
    pub fn primary(self: KeyContext) ?*const ContextEntry {
        for (self.entries.items) |*entry| if (entry.value == null) return entry;
        return null;
    }

    pub const Iterator = struct {
        rest: []const ContextEntry,
        skip: ?*const ContextEntry,

        pub fn next(self: *Iterator) ?*const ContextEntry {
            while (self.rest.len != 0) {
                const entry = &self.rest[0];
                self.rest = self.rest[1..];
                if (entry != self.skip) return entry;
            }
            return null;
        }
    };

    /// Iterate over every entry except the primary identifier.
    pub fn secondary(self: KeyContext) Iterator {
        return .{ .rest = self.entries.items, .skip = self.primary() };
    }

    /// Keep existing keys and restore the original entries if any copy fails.
    /// As with add and set, growth can invalidate borrowed entry pointers.
    pub fn extend(self: *KeyContext, allocator: Allocator, other: KeyContext) !void {
        const original_len = self.entries.items.len;
        errdefer self.truncate(allocator, original_len);
        for (other.entries.items) |entry| try self.insert(allocator, entry);
    }

    pub fn add(self: *KeyContext, allocator: Allocator, identifier: String) !void {
        try self.insert(allocator, .{ .key = identifier });
    }

    pub fn set(self: *KeyContext, allocator: Allocator, key: String, value: String) !void {
        try self.insert(allocator, .{ .key = key, .value = value });
    }

    fn insert(self: *KeyContext, allocator: Allocator, entry: ContextEntry) !void {
        if (self.contains(entry.key)) return;
        const key = try allocator.dupe(u8, entry.key);
        errdefer allocator.free(key);
        const value = if (entry.value) |s| try allocator.dupe(u8, s) else null;
        errdefer if (value) |s| allocator.free(s);
        try self.entries.append(allocator, .{ .key = key, .value = value });
    }

    fn find(self: KeyContext, key: String) ?*const ContextEntry {
        for (self.entries.items) |*entry| if (same(entry.key, key)) return entry;
        return null;
    }

    pub fn contains(self: KeyContext, key: String) bool {
        return self.find(key) != null;
    }

    pub fn get(self: KeyContext, key: String) ?String {
        return (self.find(key) orelse return null).value;
    }

    pub fn format(self: KeyContext, w: *Writer) Writer.Error!void {
        for (self.entries.items, 0..) |entry, i| {
            if (i != 0) try w.writeByte(' ');
            try w.writeAll(entry.key);
            if (entry.value) |v| {
                try w.writeByte('=');
                try w.writeAll(v);
            }
        }
    }
};

/// A predicate owns the parsed source and nodes in a private arena.
pub const KeyBindingContextPredicate = struct {
    root: *const Node,
    storage: std.heap.ArenaAllocator.State,

    const Self = KeyBindingContextPredicate;
    const Tag = std.meta.Tag(Node);
    pub const Pair = struct { left: *const Node, right: *const Node };
    pub const Comparison = struct { key: String, value: String };

    pub const Node = union(enum) {
        identifier: String,
        equal: Comparison,
        not_equal: Comparison,
        descendant: Pair,
        negate: *const Node,
        both: Pair,
        either: Pair,

        pub fn eql(self: *const Node, other: *const Node) bool {
            if (self == other) return true;
            // GPUI parses "a != b" as !(a == b). Callers can also use
            // the public shorthand when building nodes directly.
            if (self.* == .not_equal and other.* == .negate)
                return other.negate.eql(&.{ .equal = self.not_equal });
            if (other.* == .not_equal and self.* == .negate)
                return self.negate.eql(&.{ .equal = other.not_equal });
            if (std.meta.activeTag(self.*) != std.meta.activeTag(other.*)) return false;
            return switch (self.*) {
                .identifier => |id| same(id, other.identifier),
                .negate => |sub| sub.eql(other.negate),
                inline .equal, .not_equal => |comp, tag| blk: {
                    const rhs = @field(other, @tagName(tag));
                    break :blk same(comp.key, rhs.key) and same(comp.value, rhs.value);
                },
                inline .both, .either, .descendant => |pair, tag| blk: {
                    const rhs = @field(other, @tagName(tag));
                    break :blk pair.left.eql(rhs.left) and pair.right.eql(rhs.right);
                },
            };
        }

        fn copy(self: *const Node, arena: Allocator) Allocator.Error!*const Node {
            const node = try arena.create(Node);
            node.* = switch (self.*) {
                .identifier => |id| .{ .identifier = try arena.dupe(u8, id) },
                .negate => |sub| .{ .negate = try sub.copy(arena) },
                inline .equal, .not_equal => |comp, tag| @unionInit(Node, @tagName(tag), .{
                    .key = try arena.dupe(u8, comp.key),
                    .value = try arena.dupe(u8, comp.value),
                }),
                inline .both, .either, .descendant => |pair, tag| @unionInit(Node, @tagName(tag), .{
                    .left = try pair.left.copy(arena),
                    .right = try pair.right.copy(arena),
                }),
            };
            return node;
        }

        pub fn evalInner(self: *const Node, contexts: []const KeyContext, all: []const KeyContext) bool {
            if (contexts.len == 0) return false;
            const current = contexts[contexts.len - 1];
            return switch (self.*) {
                .identifier => |id| current.contains(id),
                .equal => |comp| same(current.get(comp.key) orelse return false, comp.value),
                .not_equal => |comp| blk: {
                    const expanded = Node{ .negate = &.{ .equal = comp } };
                    break :blk expanded.evalInner(contexts, all);
                },
                .both => |pair| pair.left.evalInner(contexts, all) and pair.right.evalInner(contexts, all),
                .either => |pair| pair.left.evalInner(contexts, all) or pair.right.evalInner(contexts, all),
                .negate => |sub| blk: {
                    // Negation examines the entire active stack, even when depthOf
                    // has shortened the candidate prefix.
                    if (sub.* == .negate and all.len != 0) break :blk !sub.evalInner(all, all);
                    for (1..all.len + 1) |n| if (sub.evalInner(all[0..n], all)) return false;
                    break :blk true;
                },
                .descendant => |pair| blk: {
                    for (1..contexts.len) |n| {
                        if (pair.left.evalInner(contexts[0..n], all)) {
                            if (pair.right.evalInner(contexts[n..], all[n..])) return true;
                        }
                    }
                    break :blk false;
                },
            };
        }

        fn dependsOnOuter(self: *const Node) bool {
            return switch (self.*) {
                .negate, .not_equal => true,
                .descendant => |pair| pair.left.dependsOnOuter(),
                .both, .either => |pair| pair.left.dependsOnOuter() or pair.right.dependsOnOuter(),
                else => false,
            };
        }

        pub fn isSuperset(self: *const Node, other: *const Node) bool {
            if (self.eql(other)) return true;
            if (self.* == .either) return self.either.left.isSuperset(other) or self.either.right.isSuperset(other);
            return switch (other.*) {
                .descendant => |pair| !self.dependsOnOuter() and self.isSuperset(pair.right),
                .both => |pair| self.isSuperset(pair.left) or self.isSuperset(pair.right),
                else => false,
            };
        }

        fn write(self: *const Node, w: *Writer, parens: bool) Writer.Error!void {
            if (parens) try w.writeByte('(');
            switch (self.*) {
                .identifier => |id| try w.writeAll(id),
                .equal, .not_equal => |comp| {
                    try w.writeAll(comp.key);
                    try w.writeAll(if (self.* == .equal) " == " else " != ");
                    try w.writeAll(comp.value);
                },
                .negate => |sub| {
                    if (sub.* == .equal) {
                        try w.print("{s} != {s}", .{ sub.equal.key, sub.equal.value });
                    } else {
                        try w.writeByte('!');
                        try sub.write(w, sub.* != .identifier);
                    }
                },
                .descendant => |pair| {
                    try pair.left.write(w, false);
                    try w.writeAll(" > ");
                    try pair.right.write(w, pair.right.* == .descendant);
                },
                .both, .either => |pair| {
                    const opposite: Tag = if (self.* == .both) .either else .both;
                    try pair.left.write(w, pair.left.* == opposite or pair.left.* == .descendant);
                    try w.writeAll(if (self.* == .both) " && " else " || ");
                    try pair.right.write(w, pair.right.* == opposite or pair.right.* == .descendant);
                },
            }
            if (parens) try w.writeByte(')');
        }
    };

    /// Parse the keymap's context expression language. Both parser recursion
    /// and tree height are bounded to reject pathological input safely.
    pub fn parse(allocator: Allocator, source: String) !Self {
        if (!std.unicode.utf8ValidateSlice(source)) return error.InvalidUtf8;
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        var parser: Parser = .{
            .allocator = arena.allocator(),
            .rest = try arena.allocator().dupe(u8, source),
        };
        skipWhitespace(&parser.rest);
        const result = try parser.expr(0, 0);
        if (parser.rest.len != 0) return error.UnexpectedCharacter;
        return .{ .root = result.node, .storage = arena.state };
    }

    /// Take an independent copy of a caller-built tree.
    pub fn fromNode(allocator: Allocator, node: *const Node) !Self {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const root = try node.copy(arena.allocator());
        return .{ .root = root, .storage = arena.state };
    }

    pub fn clone(self: Self, allocator: Allocator) !Self {
        return fromNode(allocator, self.root);
    }

    pub fn deinit(self: *Self, allocator: Allocator) void {
        self.storage.promote(allocator).deinit();
        self.* = undefined;
    }

    pub fn eql(self: Self, other: Self) bool {
        return self.root.eql(other.root);
    }

    /// Test at the given focus. An empty stack never matches.
    pub fn eval(self: Self, contexts: []const KeyContext) bool {
        return self.evalInner(contexts, contexts);
    }

    pub fn evalInner(self: Self, contexts: []const KeyContext, all: []const KeyContext) bool {
        return self.root.evalInner(contexts, all);
    }

    /// Longest matching prefix, preserving negation's full-stack view.
    pub fn depthOf(self: Self, contexts: []const KeyContext) ?usize {
        var depth = contexts.len;
        while (depth > 0) : (depth -= 1) {
            if (self.evalInner(contexts[0..depth], contexts)) return depth;
        }
        return null;
    }

    /// GPUI's structural coverage check for display-time binding suppression.
    pub fn isSuperset(self: Self, other: Self) bool {
        return self.root.isSuperset(other.root);
    }

    pub fn format(self: Self, w: *Writer) Writer.Error!void {
        try self.root.write(w, false);
    }

    const Parser = struct {
        allocator: Allocator,
        rest: String,

        const max_depth = 256;
        const Result = struct { node: *const Node, height: usize };
        const Error = Allocator.Error || error{ UnexpectedCharacter, UnexpectedEnd, ExpectedClosingParen, ExpectedIdentifiers, PredicateTooDeep };
        const Op = struct { symbol: String, precedence: u8, tag: Tag };
        const operators = [_]Op{
            .{ .symbol = ">", .precedence = 1, .tag = .descendant },
            .{ .symbol = "||", .precedence = 2, .tag = .either },
            .{ .symbol = "&&", .precedence = 3, .tag = .both },
            .{ .symbol = "==", .precedence = 4, .tag = .equal },
            .{ .symbol = "!=", .precedence = 4, .tag = .not_equal },
        };

        fn build(self: *Parser, node: Node, height: usize) Error!Result {
            if (height > max_depth) return error.PredicateTooDeep;
            const ptr = try self.allocator.create(Node);
            ptr.* = node;
            return .{ .node = ptr, .height = height };
        }

        fn eat(self: *Parser, token: String) bool {
            if (!std.mem.startsWith(u8, self.rest, token)) return false;
            self.rest = self.rest[token.len..];
            skipWhitespace(&self.rest);
            return true;
        }

        fn primaryExpr(self: *Parser, depth: usize) Error!Result {
            if (self.rest.len == 0) return error.UnexpectedEnd;
            if (self.eat("(")) {
                const sub = try self.expr(0, depth + 1);
                if (!self.eat(")")) return error.ExpectedClosingParen;
                return sub;
            }
            if (self.eat("!")) {
                const sub = try self.expr(5, depth + 1);
                return self.build(.{ .negate = sub.node }, sub.height + 1);
            }
            // Vim operator names are single tokens at the start, but can
            // also form the suffix of an identifier, as in "operator~".
            const id = if (isVimOperator(self.rest[0])) blk: {
                const operator = self.rest[0..1];
                self.rest = self.rest[1..];
                break :blk operator;
            } else unicode.consumeWhile(&self.rest, isPredicateChar);
            if (id.len == 0) return error.UnexpectedCharacter;
            skipWhitespace(&self.rest);
            return self.build(.{ .identifier = id }, 1);
        }

        fn expr(self: *Parser, min_precedence: u8, depth: usize) Error!Result {
            if (depth > max_depth) return error.PredicateTooDeep;
            var left = try self.primaryExpr(depth);
            parse_loop: while (true) {
                for (operators) |op| {
                    if (op.precedence < min_precedence or !self.eat(op.symbol)) continue;
                    const right = try self.expr(op.precedence + 1, depth + 1);
                    const node: Node = switch (op.tag) {
                        inline .equal, .not_equal => |tag| blk: {
                            if (left.node.* != .identifier or right.node.* != .identifier) return error.ExpectedIdentifiers;
                            const comparison: Node = .{ .equal = .{ .key = left.node.identifier, .value = right.node.identifier } };
                            if (tag == .not_equal) break :blk .{ .negate = (try self.build(comparison, 2)).node };
                            break :blk comparison;
                        },
                        inline .descendant, .both, .either => |tag| @unionInit(Node, @tagName(tag), .{ .left = left.node, .right = right.node }),
                        else => unreachable,
                    };
                    left = try self.build(node, 1 + @max(left.height, right.height));
                    continue :parse_loop;
                }
                break;
            }
            return left;
        }
    };
};

const testing = std.testing;
const alloc = testing.allocator;
const Predicate = KeyBindingContextPredicate;

test "context syntax, ordered entries, no replacement, OS defaults and extension" {
    var expected: KeyContext = .{};
    defer expected.deinit(alloc);
    try expected.add(alloc, "baz");
    try expected.set(alloc, "foo", "bar");
    for ([_]String{ "baz foo=bar", "baz foo = bar", "  baz foo   =   bar baz", " baz foo = bar", "baz foo=bar foo=no", "baz\u{3000}foo=bar" }) |source| {
        var parsed = try KeyContext.parse(alloc, source);
        defer parsed.deinit(alloc);
        try testing.expect(parsed.eql(expected));
        try testing.expectFmt("baz foo=bar", "{f}", .{parsed});
    }
    var context = try KeyContext.newWithDefaults(alloc, .freebsd);
    defer context.deinit(alloc);
    try context.extend(alloc, expected);
    try context.add(alloc, "another");
    try testing.expectEqualStrings("baz", context.primary().?.key);
    var iter = context.secondary();
    try testing.expectEqualStrings("linux", iter.next().?.value.?);
    try testing.expectEqualStrings("bar", iter.next().?.value.?);
    try testing.expectEqualStrings("another", iter.next().?.key);
    try testing.expect(iter.next() == null);
    var copy = try context.clone(alloc);
    defer copy.deinit(alloc);
    context.clear(alloc);
    try testing.expect(context.isEmpty() and !copy.isEmpty());
    try testing.expectEqualStrings("bar", copy.get("foo").?);
    for ([_]String{ "Editor.main", "Editor > Pane", "extension=c++", "!Editor", "= visible", "a 🙂" }) |source| {
        try testing.expectError(error.UnexpectedCharacter, KeyContext.parse(alloc, source));
    }
    try testing.expectError(error.InvalidUtf8, KeyContext.parse(alloc, "\xff"));
}

test "predicate syntax, precedence, parentheses, canonical format and structural clone" {
    const cases = [_][2]String{
        .{ "abc12", "abc12" },                     .{ "_1a", "_1a" },                                                             .{ "!abc", "!abc" },                                                 .{ " ! ! abc", "!(!abc)" },
        .{ "a==b", "a == b" },                     .{ "c!=d", "c != d" },                                                         .{ "a||b", "a || b" },                                               .{ "a&&b", "a && b" },
        .{ "a || !b && c", "a || (!b && c)" },     .{ "a && b || c&&d", "(a && b) || (c && d)" },                                 .{ "a == b && c || d == e && f", "(a == b && c) || (d == e && f)" }, .{ "a && b && c && d", "a && b && c && d" },
        .{ "a || b || c", "a || b || c" },         .{ "a && (b == c || d != e)", "a && (b == c || d != e)" },                     .{ " ( a || b ) ", "a || b" },                                       .{ "!(a && b)", "!(a && b)" },
        .{ "!(a || b)", "!(a || b)" },             .{ "a && b == c && !(d > e) && f == g", "a && b == c && !(d > e) && f == g" }, .{ "a && (b || c) && d", "a && (b || c) && d" },                     .{ "a || (b && c) || d", "a || (b && c) || d" },
        .{ "(a > b) && c", "(a > b) && c" },       .{ "a || (b > c)", "a || (b > c)" },                                           .{ "(a > b) > c", "a > b > c" },                                     .{ "a > (b > c)", "a > (b > c)" },
        .{ "a || b > c && d", "a || b > c && d" }, .{ "operator == >", "operator == >" },                                         .{ "vim_operator == g~", "vim_operator == g~" },
        .{ "模式 == 編集", "模式 == 編集" },
    };
    for (cases) |case| {
        var parsed = try Predicate.parse(alloc, case[0]);
        defer parsed.deinit(alloc);
        try testing.expectFmt(case[1], "{f}", .{parsed});
        var reparsed = try Predicate.parse(alloc, case[1]);
        defer reparsed.deinit(alloc);
        var clone = try parsed.clone(alloc);
        defer clone.deinit(alloc);
        try testing.expect(parsed.eql(reparsed) and clone.eql(parsed));
    }
    try testing.expectError(error.ExpectedIdentifiers, Predicate.parse(alloc, "c == !d"));
    try testing.expectError(error.ExpectedIdentifiers, Predicate.parse(alloc, "!c != d"));
    try testing.expectError(error.ExpectedClosingParen, Predicate.parse(alloc, "(c"));
    try testing.expectError(error.UnexpectedEnd, Predicate.parse(alloc, "c &&"));
    try testing.expectError(error.UnexpectedCharacter, Predicate.parse(alloc, "a b"));
    try testing.expectError(error.UnexpectedCharacter, Predicate.parse(alloc, "@"));
    var too_deep: [300]u8 = undefined;
    @memset(&too_deep, 33);
    try testing.expectError(error.PredicateTooDeep, Predicate.parse(alloc, &too_deep));
}

test "predicate structural superset for shortcut display" {
    const cases = [_]struct { String, String, bool }{
        .{ "editor", "editor", true },                 .{ "editor", "workspace", false },              .{ "editor", "editor && vim_mode", true },
        .{ "editor", "mode == full && editor", true }, .{ "editor && mode == full", "editor", false }, .{ "editor", "something > editor", true },
        .{ "editor", "editor > menu", false },         .{ "foo || bar || baz", "bar", true },          .{ "foo || bar || baz", "quux", false },
    };
    for (cases) |case| {
        var a = try Predicate.parse(alloc, case[0]);
        defer a.deinit(alloc);
        var b = try Predicate.parse(alloc, case[1]);
        defer b.deinit(alloc);
        try testing.expectEqual(case[2], a.isSuperset(b));
    }
}

test "descendants use proper ancestors and negation sees the relevant stack" {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const w = try KeyContext.parse(a, "Workspace");
    const p = try KeyContext.parse(a, "Pane");
    const e = try KeyContext.parse(a, "Editor mode=full");
    const stack = &[_]KeyContext{ w, p, e };
    const cases = [_]struct { String, []const KeyContext, bool, ?usize }{
        .{ "Workspace > Editor", stack, true, 3 },            .{ "Pane > Editor", stack, true, 3 },
        .{ "Workspace > Editor", &.{ p, e }, false, null },   .{ "Pane > Editor", &.{p}, false, null },
        .{ "Pane > Editor", &.{e}, false, null },             .{ "Pane > Editor", &.{}, false, null },
        .{ "Editor > Editor", &.{e}, false, null },           .{ "Editor > Editor", &.{ e, e }, true, 2 },
        .{ "!Editor", &.{w}, true, 1 },                       .{ "!Editor", &.{ e, w }, false, null },
        .{ "!Editor", &.{ w, e }, false, null },              .{ "!Editor && Workspace", &.{w}, true, 1 },
        .{ "!Editor && Workspace", &.{ e, w }, false, null }, .{ "!(mode == full)", stack, false, null },
        .{ "!(mode == partial)", stack, true, 3 },            .{ "!(Pane > Editor)", &.{p}, true, 1 },
        .{ "!(Pane > Editor)", stack, false, null },          .{ "Pane > !Editor", &.{p}, false, null },
        .{ "Pane > !Editor", &.{ p, e }, false, null },       .{ "!!Editor", &.{e}, true, 1 },
        .{ "!!Editor", &.{w}, false, null },                  .{ "Pane > (Pane > Editor)", stack, false, null },
        .{ "Workspace > Pane > Editor", stack, true, 3 },     .{ "(Pane > Pane) > Editor", stack, false, null },
        .{ "Pane > !Workspace", stack, true, 3 },             .{ "Pane > !Workspace", &.{ p, w }, false, null },
        .{ "!Workspace", stack, false, null },                .{ "Pane", stack, false, 2 },
        .{ "Workspace || Pane", stack, false, 2 },            .{ "mode != full", stack, false, null },
        .{ "!Editor", &.{}, false, null },
    };
    for (cases) |case| {
        const predicate = try Predicate.parse(a, case[0]);
        try testing.expectEqual(case[2], predicate.eval(case[1]));
        try testing.expectEqual(case[3], predicate.depthOf(case[1]));
    }
}

test "constructed inequalities use the same stack, depth and coverage as parsed predicates" {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const mini = try KeyContext.parse(a, "Workspace mode=mini");
    const pane = try KeyContext.parse(a, "Pane mode=full");
    const editor = try KeyContext.parse(a, "Editor");
    const node = Predicate.Node{ .not_equal = .{ .key = "mode", .value = "mini" } };
    const built = try Predicate.fromNode(a, &node);
    const parsed = try Predicate.parse(a, "mode != mini");
    const nested = try Predicate.parse(a, "Pane > mode != mini");
    const stack = [_]KeyContext{ mini, pane, editor };
    try testing.expect(!node.evalInner(&stack, &stack));
    try testing.expect(!built.eval(&stack));
    try testing.expectEqual(@as(?usize, null), built.depthOf(&stack));
    try testing.expect(built.eval(stack[1..]));
    const deeper = [_]KeyContext{ pane, mini };
    try testing.expect(!built.evalInner(deeper[0..1], &deeper));
    try testing.expect(built.eql(parsed) and parsed.eql(built));
    try testing.expect(built.isSuperset(parsed) and parsed.isSuperset(built));
    try testing.expect(nested.eval(&stack));
    try testing.expect(!built.isSuperset(nested));
    try testing.expect(!built.eval(&.{}));
}

test "a compact descendant splits after a name but preserves Vim operator values" {
    const cases = [_][2]String{
        .{ "Pane>Editor", "Pane > Editor" },
        .{ "Pane>!Modal", "Pane > !Modal" },
        .{ "Pane>(Pane>Editor)", "Pane > (Pane > Editor)" },
        .{ "模式==編集>Editor", "模式 == 編集 > Editor" },
        .{ "vim_operator==>>Editor", "vim_operator == > > Editor" },
        .{ "vim_operator==g?>Editor", "vim_operator == g? > Editor" },
        .{ "vim_operator==g~", "vim_operator == g~" },
    };
    for (cases) |case| {
        var parsed = try Predicate.parse(alloc, case[0]);
        defer parsed.deinit(alloc);
        try testing.expectFmt(case[1], "{f}", .{parsed});
    }
    try testing.expectError(error.UnexpectedEnd, Predicate.parse(alloc, "Pane>"));
}

test {
    _ = @import("context_properties.zig");
}

test "KeyContext extension preserves the original entries on allocation failure" {
    const Check = struct {
        fn run(gpa: Allocator, initial: *const KeyContext, extra: *const KeyContext) !void {
            var context = try initial.clone(gpa);
            defer context.deinit(gpa);
            try context.extend(gpa, context);
            try testing.expect(context.eql(initial.*));
            context.extend(gpa, extra.*) catch |err| {
                try testing.expect(context.eql(initial.*));
                return err;
            };
            try testing.expectFmt("Editor mode=insert Focused lang=zig a b c d e f g h i j k l", "{f}", .{context});
        }
    };
    var initial = try KeyContext.parse(alloc, "Editor mode=insert");
    defer initial.deinit(alloc);
    var extra = try KeyContext.parse(alloc, "Focused mode=normal lang=zig Editor a b c d e f g h i j k l");
    defer extra.deinit(alloc);
    try testing.checkAllAllocationFailures(alloc, Check.run, .{ &initial, &extra });
}
