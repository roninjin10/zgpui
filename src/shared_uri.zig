//! Zig rewrite under Apache-2.0 of crates/gpui/src/shared_uri.rs in
//! zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! A URI is an opaque SharedString. Construction preserves every UTF-8 byte,
//! including case, escapes and whitespace. No parsing or normalization occurs.

const std = @import("std");
const SharedString = @import("shared_string.zig").SharedString;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const testing = std.testing;

/// An immutable URI with the same lifetime and thread rules as SharedString.
pub const SharedUri = struct {
    string: SharedString = .{},

    /// Validates UTF-8 and makes a copy independent of bytes.
    pub fn init(allocator: Allocator, bytes: []const u8) SharedString.Error!SharedUri {
        return fromString(try SharedString.init(allocator, bytes));
    }

    /// Constant, allocation-free construction.
    pub fn newStatic(comptime bytes: []const u8) SharedUri {
        return fromString(SharedString.newStatic(bytes));
    }

    /// Converts the same borrowed inputs as SharedString.from.
    pub fn from(allocator: Allocator, input: anytype) SharedString.Error!SharedUri {
        if (@TypeOf(input) == SharedUri) return input.clone();
        if (@TypeOf(input) == *SharedUri or @TypeOf(input) == *const SharedUri) return input.clone();
        return fromString(try SharedString.from(allocator, input));
    }

    /// Moves an existing handle without incrementing the reference count.
    pub fn fromString(string: SharedString) SharedUri {
        return .{ .string = string };
    }

    /// Moves ownership back to the caller and leaves an empty URI.
    pub fn takeString(self: *SharedUri) SharedString {
        const result = self.string;
        self.* = .{};
        return result;
    }

    /// Equivalent to dereferencing the wrapper.
    pub fn asRef(self: *const SharedUri) *const SharedString {
        return &self.string;
    }

    /// Mutable access permits replacing the handle, never mutating shared bytes.
    /// Release the previous handle before overwriting it, or use replace.
    pub fn asMut(self: *SharedUri) *SharedString {
        return &self.string;
    }

    /// Retains the new value before releasing the old one, allowing self-assignment.
    pub fn replace(self: *SharedUri, text: *const SharedString) void {
        const retained = text.clone();
        self.string.deinit();
        self.string = retained;
    }

    /// Borrows the original text until this handle is moved or released.
    pub fn asStr(self: *const SharedUri) []const u8 {
        return self.string.asStr();
    }

    /// Makes an independent handle.
    pub fn clone(self: *const SharedUri) SharedUri {
        return fromString(self.string.clone());
    }

    /// Releases this handle.
    pub fn deinit(self: *SharedUri) void {
        self.string.deinit();
    }

    pub fn eql(self: *const SharedUri, other: SharedUri) bool {
        return self.string.eql(other.string);
    }

    pub fn eqlStr(self: *const SharedUri, other: []const u8) bool {
        return self.string.eqlStr(other);
    }

    pub fn hash(self: *const SharedUri) u64 {
        return self.string.hash();
    }

    pub const Context = struct {
        pub fn hash(_: @This(), key: SharedUri) u64 {
            return key.hash();
        }
        pub fn eql(_: @This(), a: SharedUri, b: SharedUri) bool {
            return a.eql(b);
        }
    };

    pub fn format(self: *const SharedUri, writer: *Writer) Writer.Error!void {
        try self.string.format(writer);
    }

    pub fn formatDebug(self: *const SharedUri, writer: *Writer) Writer.Error!void {
        try self.string.formatDebug(writer);
    }
};

const sample = "HTTPS://example.org/a%2fb?query=文#section";

test "default, constant, opaque text, hash and formatting" {
    const empty: SharedUri = .{};
    try testing.expect(empty.eqlStr(""));
    const uri = comptime SharedUri.newStatic(sample);
    var runtime = try SharedUri.init(testing.allocator, sample);
    defer runtime.deinit();
    try testing.expect(uri.eql(runtime));
    try testing.expectEqual(uri.asRef().hash(), runtime.hash());
    try testing.expect(!uri.eql(.newStatic("https://example.org/a%2Fb?query=文#section")));
    try testing.expectFmt(sample, "{f}", .{uri});
    var table: std.HashMap(SharedUri, u32, SharedUri.Context, 80) = .init(testing.allocator);
    defer table.deinit();
    try table.put(runtime, 123);
    try testing.expectEqual(123, table.get(uri).?);
    var unusual = try SharedUri.from(testing.allocator, " bad uri\n\"");
    defer unusual.deinit();
    try testing.expectEqualStrings(" bad uri\n\"", unusual.asStr());
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try unusual.formatDebug(&out.writer);
    try testing.expectEqualStrings("\" bad uri\\n\\\"\"", out.written());
}

test "shared conversion, dereference, replacement, transfer and independent lifetime" {
    var source = try SharedString.init(testing.allocator, sample);
    var uri = try SharedUri.from(testing.failing_allocator, &source);
    defer uri.deinit();
    var original = SharedUri.fromString(source);
    defer original.deinit();
    try testing.expect(original.asStr().ptr == uri.asStr().ptr);
    original.replace(original.asRef());
    try testing.expect(original.eql(uri));
    var copy = try SharedUri.from(testing.failing_allocator, &uri);
    defer copy.deinit();
    uri.replace(&.newStatic("file:///new"));
    try testing.expect(uri.eqlStr("file:///new"));
    original.asMut().deinit();
    original.asMut().* = .newStatic("other");
    try testing.expect(copy.eqlStr(sample));
    var moved = copy.takeString();
    defer moved.deinit();
    try testing.expect(copy.eqlStr(""));
    try testing.expect(moved.eqlStr(sample));
}

test "UTF-8, scalar and failure behavior delegates to SharedString" {
    try testing.expectError(error.InvalidUtf8, SharedUri.init(testing.allocator, "\xed\xbf\xbf"));
    try testing.expectError(error.OutOfMemory, SharedUri.init(testing.failing_allocator, sample));
    var letter = try SharedUri.from(testing.failing_allocator, 'β');
    defer letter.deinit();
    try testing.expect(letter.eqlStr("β"));
}
