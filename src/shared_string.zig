//! Zig rewrite under Apache-2.0 of crates/gpui_shared_string/gpui_shared_string.rs
//! in zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! UTF-8 text with static, small inline and atomically shared representations.
//! Treat handles as move-only except for clone(). Publish clones to other
//! threads with normal synchronization. The allocator must outlive the last
//! clone and support release on whichever thread drops that clone.

const std = @import("std");
const arc = @import("arc_cow.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const testing = std.testing;

/// Immutable text. A default-initialized handle is the empty string.
pub const SharedString = struct {
    pub const ArcBytes = arc.Arc([]const u8);
    pub const CowBytes = arc.ArcCow([]const u8);
    pub const Error = Allocator.Error || error{InvalidUtf8};
    pub const inline_capacity = 23;

    const Small = struct {
        len: u8,
        bytes: [inline_capacity]u8,
    };
    storage: union(enum) {
        literal: []const u8,
        small: Small,
        shared: ArcBytes,
    } = .{ .literal = "" },

    /// Validates and copies bytes. Short strings need no allocation.
    pub fn init(allocator: Allocator, bytes: []const u8) Error!SharedString {
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
        if (bytes.len <= inline_capacity) return smallString(bytes);
        return .{ .storage = .{ .shared = try .init(allocator, bytes) } };
    }

    fn smallString(bytes: []const u8) SharedString {
        var small: Small = .{ .len = @intCast(bytes.len), .bytes = undefined };
        @memcpy(small.bytes[0..bytes.len], bytes);
        return .{ .storage = .{ .small = small } };
    }

    /// Constant construction. The compiler rejects non-UTF-8 literals.
    pub fn newStatic(comptime bytes: []const u8) SharedString {
        comptime {
            @setEvalBranchQuota(10000 + bytes.len * 50);
            if (!std.unicode.utf8ValidateSlice(bytes)) @compileError("SharedString requires valid UTF-8");
        }
        return .{ .storage = .{ .literal = bytes } };
    }

    /// Encodes one Unicode scalar, rejecting surrogates and values above U+10FFFF.
    pub fn fromChar(codepoint: u21) error{InvalidUtf8}!SharedString {
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(codepoint, &buf) catch return error.InvalidUtf8;
        return smallString(buf[0..len]);
    }

    /// Consumes an allocator-owned non-sentinel slice on success only.
    pub fn fromOwnedSlice(allocator: Allocator, bytes: []u8) Error!SharedString {
        const result = try init(allocator, bytes);
        allocator.free(bytes);
        return result;
    }

    /// Validates and retains an existing immutable allocation.
    pub fn fromArc(bytes: ArcBytes) error{InvalidUtf8}!SharedString {
        if (!std.unicode.utf8ValidateSlice(bytes.asRef())) return error.InvalidUtf8;
        return .{ .storage = .{ .shared = bytes.clone() } };
    }

    /// Borrowed data is copied, owned data is retained.
    pub fn fromCow(allocator: Allocator, cow: CowBytes) Error!SharedString {
        return switch (cow) {
            .borrowed => |bytes| init(allocator, bytes),
            .owned => |bytes| fromArc(bytes),
        };
    }

    /// Converts a borrowed string-like value, a Unicode scalar, or a handle.
    /// The caller retains ownership of the source.
    pub fn from(allocator: Allocator, input: anytype) Error!SharedString {
        const T = @TypeOf(input);
        if (T == SharedString) return input.clone();
        if (T == ArcBytes) return fromArc(input);
        if (T == CowBytes) return fromCow(allocator, input);
        if (T == arc.ArcCowStr) return switch (input) {
            .borrowed => |bytes| init(allocator, bytes),
            .owned => |bytes| fromArc(bytes),
        };
        if (T == u21 or T == comptime_int) return fromChar(input);
        if (comptime std.meta.hasFn(T, "asStr")) return init(allocator, input.asStr());
        if (@typeInfo(T) == .pointer and @typeInfo(T).pointer.size == .one and @typeInfo(std.meta.Child(T)) != .array)
            return from(allocator, input.*);
        return init(allocator, input);
    }

    /// Returns an independent strong reference, copying inline or literal data.
    pub fn toArc(self: *const SharedString, allocator: Allocator) Allocator.Error!ArcBytes {
        return switch (self.storage) {
            .shared => |bytes| bytes.clone(),
            else => .init(allocator, self.asStr()),
        };
    }

    /// Returns a mutable copy owned by the caller.
    pub fn toOwnedSlice(self: *const SharedString, allocator: Allocator) Allocator.Error![]u8 {
        return allocator.dupe(u8, self.asStr());
    }

    /// The returned view is valid until this handle is moved or released.
    pub fn asStr(self: *const SharedString) []const u8 {
        return switch (self.storage) {
            .literal => |bytes| bytes,
            .small => |*small| small.bytes[0..small.len],
            .shared => |bytes| bytes.asRef(),
        };
    }

    pub const asRef = asStr;
    pub const borrow = asStr;

    /// Makes an independent handle without allocating.
    pub fn clone(self: *const SharedString) SharedString {
        if (self.storage == .shared) return .{ .storage = .{ .shared = self.storage.shared.clone() } };
        return self.*;
    }

    /// Copies runtime storage into a different allocator. Unlike clone, this
    /// can move text out of the lifetime of a temporary parsing arena.
    pub fn cloneInto(self: *const SharedString, allocator: Allocator) Allocator.Error!SharedString {
        return switch (self.storage) {
            .shared => .{ .storage = .{ .shared = try .init(allocator, self.asStr()) } },
            else => self.*,
        };
    }

    /// Releases one handle and resets it to the empty string.
    pub fn deinit(self: *SharedString) void {
        if (self.storage == .shared) self.storage.shared.deinit();
        self.* = .{};
    }

    /// Content equality with a fast path for identical views.
    pub fn eql(self: *const SharedString, other: SharedString) bool {
        return self.eqlStr(other.asStr());
    }

    pub fn eqlStr(self: *const SharedString, other: []const u8) bool {
        const bytes = self.asStr();
        return bytes.len == other.len and (bytes.ptr == other.ptr or std.mem.eql(u8, bytes, other));
    }

    /// Lexicographic UTF-8 order, independent of representation.
    pub fn order(self: *const SharedString, other: SharedString) std.math.Order {
        return std.mem.order(u8, self.asStr(), other.asStr());
    }

    pub const cmp = order;

    /// Compatible with std.StringHashMap and borrowed string lookups.
    pub fn hash(self: *const SharedString) u64 {
        return std.hash_map.hashString(self.asStr());
    }

    pub const Context = struct {
        pub fn hash(_: @This(), key: SharedString) u64 {
            return key.hash();
        }
        pub fn eql(_: @This(), a: SharedString, b: SharedString) bool {
            return a.eql(b);
        }
    };

    pub const BorrowedContext = struct {
        pub fn hash(_: @This(), key: []const u8) u64 {
            return std.hash_map.hashString(key);
        }
        pub fn eql(_: @This(), key: []const u8, stored: SharedString) bool {
            return stored.eqlStr(key);
        }
    };

    /// Display formatting with {f}.
    pub fn format(self: *const SharedString, writer: *Writer) Writer.Error!void {
        try writer.writeAll(self.asStr());
    }

    /// Quoted debug representation, escaping controls, quotes and backslashes.
    pub fn formatDebug(self: *const SharedString, writer: *Writer) Writer.Error!void {
        try arc.writeDebugString(writer, self.asStr());
    }

    /// Schema matches the ordinary JSON string type.
    pub const schema_name = "String";
    pub const inline_schema = true;
    pub const json_schema = .{ .type = "string" };

    pub fn jsonStringify(self: *const SharedString, jw: *std.json.Stringify) Writer.Error!void {
        // This is text even if the caller encodes raw byte slices as arrays.
        try jw.beginWriteRaw();
        try std.json.Stringify.encodeJsonString(self.asStr(), jw.options, jw.writer);
        jw.endWriteRaw();
    }

    /// Standard std.json parser hook. As with all std.json.Parsed values,
    /// handles allocated in its arena must not outlive the arena. Use
    /// parseJson for a handle that can escape independently.
    pub fn jsonParse(allocator: Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!SharedString {
        if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
        const token = try source.nextAllocMax(allocator, .alloc_if_needed, options.max_value_len.?);
        defer if (token == .allocated_string) allocator.free(token.allocated_string);
        const bytes = switch (token) {
            inline .string, .allocated_string => |value| value,
            else => return error.UnexpectedToken,
        };
        return init(allocator, bytes) catch |err| switch (err) {
            error.InvalidUtf8 => error.UnexpectedToken,
            error.OutOfMemory => error.OutOfMemory,
        };
    }

    /// Parses a string from std.json.Value, including untrusted constructed values.
    pub fn jsonParseFromValue(allocator: Allocator, source: std.json.Value, _: std.json.ParseOptions) std.json.ParseFromValueError!SharedString {
        if (source != .string) return error.UnexpectedToken;
        return init(allocator, source.string) catch |err| switch (err) {
            error.InvalidUtf8 => error.UnexpectedToken,
            error.OutOfMemory => error.OutOfMemory,
        };
    }

    /// Returns an owned handle. Trailing input and non-string JSON are errors.
    pub fn parseJson(allocator: Allocator, input: []const u8) std.json.ParseError(std.json.Scanner)!SharedString {
        var scanner = std.json.Scanner.initCompleteInput(allocator, input);
        defer scanner.deinit();
        var result = try jsonParse(allocator, &scanner, .{ .max_value_len = input.len });
        errdefer result.deinit();
        if (try scanner.next() != .end_of_document) return error.UnexpectedToken;
        return result;
    }
};

const long_text = "GPUI 窗口 — a title shared across views 🦎";

test "default, static and inline UTF-8 work without allocation" {
    const empty: SharedString = .{};
    try testing.expect(empty.eqlStr(""));
    const literal = comptime SharedString.newStatic(long_text);
    try testing.expectEqualStrings(long_text, literal.borrow());
    var copy = literal.clone();
    defer copy.deinit();
    try testing.expect(copy.asRef().ptr == literal.asStr().ptr);
    for (0..SharedString.inline_capacity + 1) |len| {
        const expected: [SharedString.inline_capacity]u8 = @splat('x');
        var input = expected;
        var text = try SharedString.init(testing.failing_allocator, input[0..len]);
        @memset(&input, 0);
        var other = text.clone();
        defer other.deinit();
        text.deinit();
        try testing.expect(text.eql(empty));
        try testing.expectEqualStrings(expected[0..len], other.asStr());
    }
    try testing.expectError(error.OutOfMemory, SharedString.init(testing.failing_allocator, long_text[0 .. SharedString.inline_capacity + 1]));
}

test "shared text survives all original buffers, clones and Arc conversions" {
    var input = long_text.*;
    var text = try SharedString.init(testing.allocator, &input);
    @memset(&input, 0);
    var retained = try SharedString.from(testing.failing_allocator, &text);
    defer retained.deinit();
    var bytes = try text.toArc(testing.failing_allocator);
    var cow = SharedString.CowBytes.fromArcRef(&bytes);
    defer cow.deinit();
    var second = try SharedString.from(testing.failing_allocator, cow);
    defer second.deinit();
    var third = try SharedString.from(testing.failing_allocator, &bytes);
    defer third.deinit();
    bytes.deinit();
    text.deinit();
    try testing.expect(retained.eqlStr(long_text));
    try testing.expect(retained.asStr().ptr == second.asStr().ptr);
    try testing.expect(retained.asStr().ptr == third.asStr().ptr);
    const owned = try second.toOwnedSlice(testing.allocator);
    defer testing.allocator.free(owned);
    owned[0] = 'X';
    try testing.expect(second.eql(retained));
    var bare = try SharedString.fromCow(testing.allocator, .fromBorrowed(long_text));
    defer bare.deinit();
    try testing.expect(bare.asStr().ptr != long_text.ptr);
    try testing.expect(bare.eql(retained));
    var small = try SharedString.from(testing.allocator, '🦎');
    defer small.deinit();
    var small_arc = try small.toArc(testing.allocator);
    defer small_arc.deinit();
    try testing.expectEqualStrings("🦎", small_arc.asRef());
}

test "invalid code points, overlong, truncated, surrogate and out-of-range UTF-8 are rejected" {
    for ([_][]const u8{ "\x80", "\xc0\x80", "\xc1\xbf", "\xc2", "\xe0\x80\x80", "\xed\xa0\x80", "\xf0\x90\x80", "\xf4\x90\x80\x80", "\xff", long_text ++ "\xc3!" }) |bad| {
        try testing.expectError(error.InvalidUtf8, SharedString.init(testing.failing_allocator, bad));
        var invalid = try SharedString.ArcBytes.init(testing.allocator, bad);
        defer invalid.deinit();
        try testing.expectError(error.InvalidUtf8, SharedString.fromArc(invalid));
        const input = try testing.allocator.dupe(u8, bad);
        defer testing.allocator.free(input);
        try testing.expectError(error.InvalidUtf8, SharedString.fromOwnedSlice(testing.allocator, input));
        try testing.expectEqualStrings(bad, input);
    }
    for ([_]u21{ 0xd800, 0xdfff, 0x110000, 0x1fffff }) |c|
        try testing.expectError(error.InvalidUtf8, SharedString.fromChar(c));
    for ([_]u21{ 0, 0x7f, 0x80, 0x7ff, 0x800, 0xd7ff, 0xe000, 0xffff, 0x10000, 0x10ffff }) |c| {
        var text = try SharedString.fromChar(c);
        defer text.deinit();
        try testing.expectEqual(c, try std.unicode.utf8Decode(text.asStr()));
    }
}

test "byte equality, borrowed map lookup, ordering and display" {
    const prefix = SharedString.newStatic("same");
    const longer = SharedString.newStatic("same\x00!");
    try testing.expect(!prefix.eql(longer));
    try testing.expectEqual(std.math.Order.lt, prefix.cmp(longer));
    var text = try SharedString.from(testing.allocator, "same");
    defer text.deinit();
    try testing.expect(text.eql(prefix));
    try testing.expectEqual(text.hash(), prefix.hash());
    var table: std.HashMap(SharedString, usize, SharedString.Context, 80) = .init(testing.allocator);
    defer table.deinit();
    try table.put(text, 42);
    try testing.expectEqual(42, table.get(prefix).?);
    try testing.expectEqual(42, table.getAdapted(@as([]const u8, "same"), SharedString.BorrowedContext{}).?);
    const quoted = SharedString.newStatic("é\"\\\t\r\n\x00\x1b");
    try testing.expectFmt(quoted.asStr(), "{f}", .{quoted});
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try quoted.formatDebug(&out.writer);
    try testing.expectEqualStrings("\"é\\\"\\\\\\t\\r\\n\\0\\u{1b}\"", out.written());
}

test "string JSON schema, escaping, parsing through std.json and malformed input" {
    try testing.expectFmt("{\"type\":\"string\"}", "{f}", .{std.json.fmt(SharedString.json_schema, .{})});
    const expected = long_text ++ "\x00\n\"\t";
    const json = "\"" ++ long_text ++ "\\u0000\\n\\\"\\t\"";
    const text = SharedString.newStatic(expected);
    try testing.expectFmt(json, "{f}", .{std.json.fmt(text, .{})});
    try testing.expectFmt(json, "{f}", .{std.json.fmt(text, .{ .emit_strings_as_arrays = true })});
    const parsed = try std.json.parseFromSlice(SharedString, testing.allocator, json, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.eql(text));
    const from_value = try std.json.parseFromValue(SharedString, testing.allocator, .{ .string = expected }, .{});
    defer from_value.deinit();
    try testing.expect(from_value.value.eql(text));
    var pair = try SharedString.parseJson(testing.allocator, "\"\\ud83e\\udd8e\"");
    defer pair.deinit();
    try testing.expect(pair.eqlStr("🦎"));
    for ([_][]const u8{ "null", "[]", "[65]", "0", "{}", "\"\xff\"", "\"\\ud800\"", json ++ "0", json ++ "!", "" }) |input| {
        if (SharedString.parseJson(testing.allocator, input)) |unexpected| {
            var result = unexpected;
            defer result.deinit();
            return error.ExpectedRejection;
        } else |_| {}
    }
}

fn exerciseAllocations(allocator: Allocator) !void {
    const buffer = try allocator.dupe(u8, long_text);
    var string = SharedString.fromOwnedSlice(allocator, buffer) catch |err| {
        allocator.free(buffer);
        return err;
    };
    defer string.deinit();
    var parsed = try SharedString.parseJson(allocator, "\"" ++ long_text ++ "\\t\"");
    defer parsed.deinit();
    try testing.expect(parsed.eqlStr(long_text ++ "\t"));
}

test "every allocation failure releases temporary strings and retains unconsumed inputs" {
    try testing.checkAllAllocationFailures(testing.allocator, exerciseAllocations, .{});
}

test "deterministic random byte inputs preserve the UTF-8 invariant" {
    var prng = std.Random.DefaultPrng.init(0x3403ab);
    const random = prng.random();
    for (0..500) |_| {
        var buf: [100]u8 = undefined;
        const input = buf[0..random.uintLessThan(usize, buf.len)];
        random.bytes(input);
        if (random.boolean()) for (input) |*c| {
            c.* &= 0x7f;
        };
        if (std.unicode.utf8ValidateSlice(input)) {
            var s = try SharedString.init(testing.allocator, input);
            var copy = s.clone();
            defer copy.deinit();
            s.deinit();
            try testing.expectEqualStrings(input, copy.asStr());
        } else try testing.expectError(error.InvalidUtf8, SharedString.init(testing.allocator, input));
    }
}

test "clones can be read and released concurrently" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const Worker = struct {
        fn read(handle: SharedString) void {
            var local = handle;
            defer local.deinit();
            for (0..2000) |_| {
                var next = local.clone();
                defer next.deinit();
                std.debug.assert(next.eqlStr(long_text));
            }
        }
    };
    var root = try SharedString.init(testing.allocator, long_text);
    var threads: [4]std.Thread = undefined;
    var started: usize = 0;
    defer for (threads[0..started]) |thread| thread.join();
    defer root.deinit();
    for (&threads) |*thread| {
        var handle = root.clone();
        errdefer handle.deinit();
        thread.* = try .spawn(.{}, Worker.read, .{handle});
        started += 1;
    }
}

test "validated ArcCowStr conversions share only owned storage" {
    var owner = try arc.ArcCowStr.init(testing.allocator, long_text);
    var shared = try SharedString.from(testing.failing_allocator, owner);
    defer shared.deinit();
    try testing.expect(shared.asStr().ptr == owner.asRef().ptr);
    owner.deinit();
    var view = try arc.ArcCowStr.fromBorrowed(shared.asStr());
    defer view.deinit();
    var duped = try SharedString.from(testing.allocator, view);
    defer duped.deinit();
    try testing.expect(duped.asStr().ptr != shared.asStr().ptr);
    try testing.expect(shared.eql(duped));
}
