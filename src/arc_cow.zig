//! Zig rewrite under Apache-2.0 of crates/gpui_util/src/arc_cow.rs in
//! zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! ArcCow(T) is either a borrow or a strong reference. Use a slice type
//! (e.g. []const u8) for an unsized sequence, ArcCowStr for UTF-8 text.
//! Borrows, including those inside T, must outlive every copy.
//! Use clone for independent handles and
//! deinit each once. Across threads, publish handles with synchronization,
//! keep the payload immutable, and use a thread-safe, long-lived allocator.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Order = std.math.Order;
const Writer = std.Io.Writer;
const testing = std.testing;

fn isSlice(comptime T: type) bool {
    return @typeInfo(T) == .pointer and @typeInfo(T).pointer.size == .slice;
}

fn Element(comptime T: type) type {
    return if (isSlice(T)) std.meta.Child(T) else T;
}

fn ReadRef(comptime T: type) type {
    return if (isSlice(T)) []const Element(T) else *const T;
}

/// Shared leaf operations for Arc and generated refinements. Plain slices
/// and pointers are borrowed. Owners implement infallible clone() and
/// deinit() with no extra arguments, or wrap their allocator with their data.
pub fn cloneValue(value: anytype) @TypeOf(value) {
    const T = @TypeOf(value);
    if (comptime std.meta.hasFn(T, "clone")) return value.clone();
    if (comptime std.meta.hasFn(T, "deinit"))
        @compileError("missing clone for owning type " ++ @typeName(T));
    switch (@typeInfo(T)) {
        .optional => return if (value) |v| cloneValue(v) else null,
        .array => {
            var result: T = undefined;
            for (value, &result) |v, *out| out.* = cloneValue(v);
            return result;
        },
        .@"struct" => |info| {
            var result: T = undefined;
            inline for (info.field_names, info.field_attrs) |name, attrs| {
                if (!attrs.@"comptime") @field(result, name) = cloneValue(@field(value, name));
            }
            return result;
        },
        .@"union" => |info| if (info.tag_type != null) {
            switch (value) {
                inline else => |v, tag| return @unionInit(T, @tagName(tag), cloneValue(v)),
            }
        },
        else => {},
    }
    return value;
}

/// Drops a moved value, including owners inside ordinary aggregates.
pub fn deinitValue(ptr: anytype) void {
    const T = @TypeOf(ptr.*);
    if (comptime std.meta.hasFn(T, "deinit")) return ptr.deinit();
    switch (@typeInfo(T)) {
        .optional => if (ptr.*) |*v| deinitValue(v),
        .array => for (ptr) |*v| deinitValue(v),
        .@"struct" => |info| inline for (info.field_names, info.field_attrs) |name, attrs| {
            if (!attrs.@"comptime") deinitValue(&@field(ptr, name));
        },
        .@"union" => |info| if (info.tag_type != null) {
            switch (ptr.*) {
                inline else => |*v| deinitValue(v),
            }
        },
        else => {},
    }
}

/// Value equality, including nested slices and user-provided eql methods.
pub fn valueEql(a: anytype, b: @TypeOf(a)) bool {
    const T = @TypeOf(a);
    if (comptime std.meta.hasFn(T, "eql")) return a.eql(b);
    if (comptime isSlice(T) or @typeInfo(T) == .array) {
        if (a.len != b.len) return false;
        if (std.meta.Child(T) == u8) return std.mem.eql(u8, a[0..], b[0..]);
        for (a, b) |left, right| if (!valueEql(left, right)) return false;
        return true;
    }
    switch (@typeInfo(T)) {
        .optional => return if (a) |val| b != null and valueEql(val, b.?) else b == null,
        .@"struct" => |info| {
            inline for (info.field_names) |name| {
                if (!valueEql(@field(a, name), @field(b, name))) return false;
            }
            return true;
        },
        .@"union" => |info| if (info.tag_type) |Tag| {
            if (@as(Tag, a) != @as(Tag, b)) return false;
            switch (a) {
                inline else => |v, tag| return valueEql(v, @field(b, @tagName(tag))),
            }
        },
        else => {},
    }
    return std.meta.eql(a, b);
}

fn partialOrder(a: anytype, b: @TypeOf(a)) ?Order {
    const T = @TypeOf(a);
    if (comptime std.meta.hasFn(T, "partialCmp")) return a.partialCmp(b);
    if (comptime std.meta.hasFn(T, "order")) return a.order(b);
    if (comptime std.meta.hasFn(T, "cmp")) return a.cmp(b);
    if (comptime isSlice(T) or @typeInfo(T) == .array) {
        const len = @min(a.len, b.len);
        for (a[0..len], b[0..len]) |left, right| {
            const result = partialOrder(left, right);
            if (result != .eq) return result;
        }
        return std.math.order(a.len, b.len);
    }
    return switch (@typeInfo(T)) {
        .float => if (std.math.isNan(a) or std.math.isNan(b)) null else std.math.order(a, b),
        .bool => std.math.order(@intFromBool(a), @intFromBool(b)),
        .@"enum" => std.math.order(@backingInt(a), @backingInt(b)),
        .void => .eq,
        .@"union" => |info| blk: {
            const Tag = info.tag_type orelse @compileError("ordering needs a tagged union");
            const tags = partialOrder(@as(Tag, a), @as(Tag, b));
            if (tags != .eq) return tags;
            switch (a) {
                inline else => |v, tag| break :blk partialOrder(v, @field(b, @tagName(tag))),
            }
        },
        .optional => if (a) |v| if (b) |w| partialOrder(v, w) else .gt else if (b == null) .eq else .lt,
        .@"struct" => |info| blk: {
            inline for (info.field_names) |name| {
                const result = partialOrder(@field(a, name), @field(b, name));
                if (result != .eq) return result;
            }
            break :blk .eq;
        },
        else => std.math.order(a, b),
    };
}

/// Writes quoted UTF-8 text with debug escapes for control characters.
pub fn writeDebugString(writer: *Writer, bytes: []const u8) Writer.Error!void {
    try writer.writeByte('"');
    var it = std.unicode.Utf8View.initUnchecked(bytes).iterator();
    while (it.nextCodepoint()) |c| {
        switch (c) {
            0 => try writer.writeAll("\\0"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            '"', '\\' => {
                try writer.writeByte('\\');
                try writer.writeByte(@intCast(c));
            },
            1...8, 11, 12, 14...31, 0x7f...0xa0, 0xad, 0x2000...0x200f, 0x2028...0x202f, 0x2060...0x206f, 0xfeff => try writer.print("\\u{{{x}}}", .{c}),
            else => try writer.printUnicodeCodepoint(c),
        }
    }
    try writer.writeByte('"');
}

/// Writes a payload independently of its enclosing ArcCow variant.
pub fn writeDebug(writer: *Writer, value: anytype) Writer.Error!void {
    const T = @TypeOf(value);
    if (comptime std.meta.hasFn(T, "formatDebug")) return value.formatDebug(writer);
    if (comptime std.meta.hasFn(T, "format")) return value.format(writer);
    if (comptime isSlice(T) or @typeInfo(T) == .array) {
        try writer.writeByte('[');
        for (value, 0..) |v, i| {
            if (i != 0) try writer.writeAll(", ");
            try writeDebug(writer, v);
        }
        return writer.writeByte(']');
    }
    switch (@typeInfo(T)) {
        .@"enum" => try writer.writeAll(@tagName(value)),
        .int, .float => try writer.print("{d}", .{value}),
        .optional => if (value) |v| {
            try writer.writeAll("Some(");
            try writeDebug(writer, v);
            try writer.writeByte(')');
        } else try writer.writeAll("None"),
        else => try writer.print("{any}", .{value}),
    }
}

fn hashValue(hasher: anytype, value: anytype) void {
    const T = @TypeOf(value);
    if (comptime std.meta.hasFn(T, "hash")) return std.hash.autoHash(hasher, value.hash());
    if (comptime isSlice(T) or @typeInfo(T) == .array) {
        std.hash.autoHash(hasher, @as(usize, value.len));
        for (value) |v| hashValue(hasher, v);
        return;
    }
    switch (@typeInfo(T)) {
        .optional => {
            std.hash.autoHash(hasher, value != null);
            if (value) |v| hashValue(hasher, v);
        },
        .@"struct" => |info| inline for (info.field_names) |name| hashValue(hasher, @field(value, name)),
        .@"union" => switch (value) {
            inline else => |v, tag| {
                std.hash.autoHash(hasher, tag);
                hashValue(hasher, v);
            },
        },
        .float => {
            const normalized: T = if (value == 0) 0 else value;
            hasher.update(std.mem.asBytes(&normalized));
        },
        else => std.hash.autoHash(hasher, value),
    }
}

/// A strong reference to an immutable T. Slices use a single allocation for
/// the header and aligned elements. Scalar init moves T on success only.
pub fn Arc(comptime T: type) type {
    const slice = isSlice(T);
    const E = Element(T);
    return struct {
        const Self = @This();
        const Block = struct {
            refs: std.atomic.Value(usize) = .init(1),
            allocator: Allocator,
            payload: if (slice) usize else T,
        };
        const alignment = @max(@alignOf(Block), @alignOf(E));
        const offset = std.mem.alignForward(usize, @sizeOf(Block), @alignOf(E));
        block: *Block,

        fn allocSlice(allocator: Allocator, len: usize) Allocator.Error!Self {
            if (!slice) @compileError("fromOwnedSlice requires a slice payload");
            const size = std.math.mul(usize, @sizeOf(E), len) catch return error.OutOfMemory;
            const total = std.math.add(usize, offset, size) catch return error.OutOfMemory;
            const bytes = try allocator.alignedAlloc(u8, .fromByteUnits(alignment), total);
            const block: *Block = @ptrCast(bytes.ptr);
            block.* = .{ .allocator = allocator, .payload = len };
            return .{ .block = block };
        }

        fn elements(self: Self) []E {
            const bytes: [*]u8 = @ptrCast(self.block);
            const ptr: [*]E = @ptrCast(@alignCast(bytes + offset));
            return ptr[0..self.block.payload];
        }

        /// Copies a slice, cloning its elements, or moves a scalar value.
        pub fn init(allocator: Allocator, value: if (slice) ReadRef(T) else T) Allocator.Error!Self {
            if (slice) {
                const result = try allocSlice(allocator, value.len);
                if (E == u8) {
                    @memcpy(result.elements(), value);
                } else {
                    for (result.elements(), value) |*dest, src| dest.* = cloneValue(src);
                }
                return result;
            }
            const block = try allocator.create(Block);
            block.* = .{ .allocator = allocator, .payload = value };
            return .{ .block = block };
        }

        /// Moves the elements and frees their old allocation on success.
        /// The input must have been allocated by allocator, without a sentinel.
        pub fn fromOwnedSlice(allocator: Allocator, value: []E) Allocator.Error!Self {
            const result = try allocSlice(allocator, value.len);
            @memcpy(result.elements(), value);
            allocator.free(value);
            return result;
        }

        /// Borrows until this handle is released.
        pub fn asRef(self: Self) ReadRef(T) {
            return if (slice) self.elements() else &self.block.payload;
        }

        /// An existing strong reference keeps the block alive during retain.
        pub fn clone(self: Self) Self {
            if (self.block.refs.fetchAdd(1, .monotonic) >= std.math.maxInt(isize))
                @panic("Arc reference count overflow");
            return self;
        }

        /// The final release acquires the previous owners' releases before drop.
        pub fn deinit(self: *Self) void {
            const arc = self.*;
            self.* = undefined;
            const block = arc.block;
            if (block.refs.fetchSub(1, .release) != 1) return;
            _ = block.refs.load(.acquire);
            const allocator = block.allocator;
            if (slice) {
                if (E != u8) for (arc.elements()) |*element| deinitValue(element);
                const bytes: [*]align(alignment) u8 = @ptrCast(@alignCast(block));
                allocator.free(bytes[0 .. offset + block.payload * @sizeOf(E)]);
            } else {
                deinitValue(&block.payload);
                allocator.destroy(block);
            }
        }
    };
}

/// A borrowed reference or a cheaply cloned owner. Comparison, hashing and
/// formatting depend on the referenced value, never the ownership variant.
pub fn ArcCow(comptime T: type) type {
    return Cow(T, false);
}

/// The str specialization. All constructors validate the UTF-8 boundary.
/// ArcCow([]const u8) instead permits arbitrary binary data.
pub const ArcCowStr = Cow([]const u8, true);

fn Cow(comptime T: type, comptime utf8: bool) type {
    return union(enum) {
        const Self = @This();
        pub const Owned = Arc(T);
        pub const Ref = ReadRef(T);
        const ValidationResult = if (utf8) error{InvalidUtf8}!Self else Self;
        pub const Error = if (utf8) Allocator.Error || error{InvalidUtf8} else Allocator.Error;

        borrowed: Ref,
        owned: Owned,

        /// The referenced value must stay alive and immutable until all copies expire.
        pub fn fromBorrowed(value: Ref) ValidationResult {
            if (utf8 and !std.unicode.utf8ValidateSlice(value)) return error.InvalidUtf8;
            return .{ .borrowed = value };
        }

        /// Moves one strong reference into the result on success only.
        pub fn fromArc(value: Owned) ValidationResult {
            if (utf8 and !std.unicode.utf8ValidateSlice(value.asRef())) return error.InvalidUtf8;
            return .{ .owned = value };
        }

        /// Retains a reference without consuming the caller's handle.
        pub fn fromArcRef(value: *const Owned) ValidationResult {
            if (utf8 and !std.unicode.utf8ValidateSlice(value.asRef())) return error.InvalidUtf8;
            return .{ .owned = value.clone() };
        }

        /// Owns a copy of a slice, or takes a scalar on success.
        pub fn init(allocator: Allocator, value: if (isSlice(T)) Ref else T) Error!Self {
            if (utf8 and !std.unicode.utf8ValidateSlice(value)) return error.InvalidUtf8;
            return .{ .owned = try Owned.init(allocator, value) };
        }

        /// Transfers a vector's elements and allocation on success only.
        pub fn fromOwnedSlice(allocator: Allocator, value: []Element(T)) Error!Self {
            if (utf8 and !std.unicode.utf8ValidateSlice(value)) return error.InvalidUtf8;
            return .{ .owned = try Owned.fromOwnedSlice(allocator, value) };
        }

        /// Converts a slice Cow without changing whether the source owns its
        /// data. The owned input is consumed only on success.
        pub fn fromCow(allocator: Allocator, input: union(enum) { borrowed: Ref, owned: []Element(T) }) Error!Self {
            return switch (input) {
                .borrowed => |view| fromBorrowed(view),
                .owned => |items| fromOwnedSlice(allocator, items),
            };
        }

        /// Clones ownership without duplicating the referenced data.
        pub fn clone(self: Self) Self {
            return switch (self) {
                .borrowed => self,
                .owned => |arc| .{ .owned = arc.clone() },
            };
        }

        /// Releases this handle, leaving borrowed data untouched.
        pub fn deinit(self: *Self) void {
            if (self.* == .owned) self.owned.deinit();
            self.* = undefined;
        }

        /// Returns a shared view of the payload.
        pub fn asRef(self: Self) Ref {
            return switch (self) {
                .borrowed => |value| value,
                .owned => |arc| arc.asRef(),
            };
        }

        pub const borrow = asRef;

        fn payloadValue(self: Self) if (isSlice(T)) Ref else T {
            return if (comptime isSlice(T)) self.asRef() else self.asRef().*;
        }

        /// Compares contents, including for independently allocated slices.
        pub fn eql(self: Self, other: Self) bool {
            return valueEql(self.payloadValue(), other.payloadValue());
        }

        /// Returns null when the underlying comparison is unordered.
        pub fn partialCmp(self: Self, other: Self) ?Order {
            return partialOrder(self.payloadValue(), other.payloadValue());
        }

        /// For totally ordered payloads.
        pub fn order(self: Self, other: Self) Order {
            return self.partialCmp(other) orelse @panic("unordered ArcCow comparison");
        }

        pub const cmp = order;

        /// Hashes bytes compatibly with std.StringHashMap.
        pub fn hash(self: Self) u64 {
            if (comptime isSlice(T) and Element(T) == u8) return std.hash_map.hashString(self.asRef());
            var h = std.hash.Wyhash.init(0);
            hashValue(&h, self.payloadValue());
            return h.final();
        }

        /// For use with std.HashMap.
        pub const Context = struct {
            pub fn hash(_: @This(), key: Self) u64 {
                return key.hash();
            }
            pub fn eql(_: @This(), a: Self, b: Self) bool {
                return a.eql(b);
            }
        };

        /// Debug view of the payload.
        pub fn format(self: Self, writer: *Writer) Writer.Error!void {
            if (utf8) return writeDebugString(writer, self.asRef());
            try writeDebug(writer, self.payloadValue());
        }
    };
}

test "borrowed, copied, retained and moved variants share content semantics" {
    const Bytes = ArcCow([]const u8);
    var source = "gpui".*;
    var borrowed = Bytes.fromBorrowed(&source);
    var view = borrowed.clone();
    borrowed.deinit();
    defer view.deinit();
    try testing.expect(view == .borrowed);
    try testing.expect(view.borrow().ptr == &source);
    var arc = try Bytes.Owned.init(testing.allocator, &source);
    var held = Bytes.fromArcRef(&arc);
    defer held.deinit();
    var moved = Bytes.fromArc(arc);
    var copied = moved.clone();
    defer copied.deinit();
    moved.deinit();
    try testing.expect(held.asRef().ptr == copied.asRef().ptr);
    try testing.expect(held.asRef().ptr != &source);
    try testing.expect(held.eql(view));
    try testing.expectEqual(view.hash(), held.hash());
    try testing.expectEqual(Order.eq, held.cmp(view));
    try testing.expectEqual(Order.lt, held.order(.fromBorrowed("gpui!")));
    try testing.expectEqual(Order.gt, held.order(.fromBorrowed("gpu")));
    var table: std.HashMap(Bytes, u8, Bytes.Context, 80) = .init(testing.allocator);
    defer table.deinit();
    try table.put(held, 12);
    try testing.expectEqual(@as(?u8, 12), table.get(view));
}

test "scalar and slice partial ordering propagates unordered elements" {
    const Scalar = ArcCow(f64);
    const nan = std.math.nan(f64);
    var owned = try Scalar.init(testing.allocator, nan);
    defer owned.deinit();
    try testing.expect(!owned.eql(owned));
    try testing.expectEqual(null, owned.partialCmp(.fromBorrowed(&nan)));
    const Floats = ArcCow([]const f64);
    const a = Floats.fromBorrowed(&.{ 0, nan });
    const b = Floats.fromBorrowed(&.{ -0.0, 1 });
    try testing.expectEqual(null, a.partialCmp(b));
    try testing.expectEqual(Order.lt, a.partialCmp(.fromBorrowed(&.{ 1, nan })));
    try testing.expectEqual(b.hash(), Floats.fromBorrowed(&.{ 0, 1 }).hash());
    const n: i32 = -7;
    var num = try ArcCow(i32).init(testing.allocator, n);
    defer num.deinit();
    try testing.expectEqual(n, num.asRef().*);
    try testing.expectEqual(num.hash(), ArcCow(i32).fromBorrowed(&n).hash());
    try testing.expectFmt("-7", "{f}", .{num});
}

test "aligned elements, zero-sized elements and empty slices" {
    const Item = struct { number: u32 align(64) };
    var items = try ArcCow([]const Item).init(testing.allocator, &.{ .{ .number = 3 }, .{ .number = 4 } });
    defer items.deinit();
    try testing.expectEqual(0, @intFromPtr(items.asRef().ptr) % 64);
    try testing.expectEqual(4, items.asRef()[1].number);
    var empty = try ArcCow([]const u64).init(testing.allocator, &.{});
    defer empty.deinit();
    try testing.expectEqual(0, empty.asRef().len);
    var units = try ArcCow([]const void).init(testing.allocator, &.{ {}, {}, {} });
    defer units.deinit();
    try testing.expectEqual(3, units.asRef().len);
}

const Counted = struct {
    refs: *std.atomic.Value(usize),

    pub fn clone(self: Counted) Counted {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn deinit(self: *Counted) void {
        _ = self.refs.fetchSub(1, .monotonic);
    }
};

test "slice copies clone elements, vector moves consume only on success, drop once" {
    var count: std.atomic.Value(usize) = .init(1);
    var source = Counted{ .refs = &count };
    const Items = ArcCow([]const Counted);
    var copy = try Items.init(testing.allocator, &.{source});
    try testing.expectEqual(2, count.load(.monotonic));
    var held = copy.clone();
    copy.deinit();
    try testing.expectEqual(2, count.load(.monotonic));
    held.deinit();
    try testing.expectEqual(1, count.load(.monotonic));
    try testing.expectError(error.OutOfMemory, ArcCow(Counted).init(testing.failing_allocator, source));
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
    const vector = try failing.allocator().alloc(Counted, 1);
    vector[0] = source.clone();
    try testing.expectError(error.OutOfMemory, Items.fromOwnedSlice(failing.allocator(), vector));
    try testing.expectEqual(2, count.load(.monotonic));
    vector[0].deinit();
    failing.allocator().free(vector);
    const buffer = try testing.allocator.dupe(Counted, &.{source});
    var moved = try Items.fromOwnedSlice(testing.allocator, buffer);
    try testing.expectEqual(1, count.load(.monotonic));
    moved.deinit();
    try testing.expectEqual(0, count.load(.monotonic));
}

test "concurrent retain and release of the last strong references runs one destructor" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const Handle = ArcCow(Counted);
    const Worker = struct {
        fn run(handle: Handle) void {
            var local = handle;
            defer local.deinit();
            for (0..5000) |_| {
                var other = local.clone();
                std.debug.assert(other.asRef().refs.load(.monotonic) == 1);
                other.deinit();
            }
        }
    };
    var count: std.atomic.Value(usize) = .init(1);
    var root = try Handle.init(testing.allocator, .{ .refs = &count });
    {
        var threads: [4]std.Thread = undefined;
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        defer root.deinit();
        for (&threads) |*thread| {
            var retained = root.clone();
            errdefer retained.deinit();
            thread.* = try .spawn(.{}, Worker.run, .{retained});
            started += 1;
        }
    }
    try testing.expectEqual(0, count.load(.acquire));
}

test "random slice ordering agrees with lexicographic reference" {
    var prng = std.Random.DefaultPrng.init(0x049abde0);
    const random = prng.random();
    const Items = ArcCow([]const u16);
    for (0..200) |_| {
        var data: [96]u16 = undefined;
        for (&data) |*item| item.* = random.int(u16);
        const split = random.uintLessThan(usize, data.len);
        const a = data[0..split];
        const b = if (random.boolean()) data[split..] else a;
        var left = try Items.init(testing.allocator, a);
        defer left.deinit();
        const right = Items.fromBorrowed(b);
        try testing.expectEqual(std.mem.order(u16, a, b), left.order(right));
        try testing.expectEqual(std.mem.eql(u16, a, b), left.eql(right));
        if (left.eql(right)) try testing.expectEqual(left.hash(), right.hash());
    }
}

test "str conversions preserve ownership, reject binary input and quote text" {
    const text = "🌱\nzero\x00";
    var view = try ArcCowStr.fromCow(testing.failing_allocator, .{ .borrowed = text });
    defer view.deinit();
    try testing.expect(view == .borrowed);
    try testing.expect(view.asRef().ptr == text.ptr);
    const owned = try testing.allocator.dupe(u8, text);
    var moved = try ArcCowStr.fromCow(testing.allocator, .{ .owned = owned });
    defer moved.deinit();
    var retained = try ArcCowStr.fromArcRef(&moved.owned);
    defer retained.deinit();
    var cloned = retained.clone();
    defer cloned.deinit();
    try testing.expectEqual(Order.eq, cloned.order(view));
    try testing.expectEqual(view.hash(), moved.hash());
    try testing.expect(cloned.asRef().ptr == moved.asRef().ptr);
    try testing.expectFmt("\"🌱\\nzero\\0\"", "{f}", .{moved});
    var invalid = try ArcCow([]const u8).init(testing.allocator, "\x80");
    defer invalid.deinit();
    try testing.expectFmt("[128]", "{f}", .{invalid});
    try testing.expectError(error.InvalidUtf8, ArcCowStr.init(testing.failing_allocator, invalid.asRef()));
    try testing.expectError(error.InvalidUtf8, ArcCowStr.fromBorrowed(invalid.asRef()));
    try testing.expectError(error.InvalidUtf8, ArcCowStr.fromArc(invalid.owned));
    try testing.expectError(error.InvalidUtf8, ArcCowStr.fromArcRef(&invalid.owned));
    const bytes = try testing.allocator.dupe(u8, invalid.asRef());
    defer testing.allocator.free(bytes);
    try testing.expectError(error.InvalidUtf8, ArcCowStr.fromOwnedSlice(testing.allocator, bytes));
}

test "arrays, optional values and nested slices have structural comparison and hashing" {
    const Record = struct { name: []const u8, cells: [2]?u32, active: bool };
    const a: Record = .{ .name = "cell", .cells = .{ 1, null }, .active = true };
    var copy = "cell".*;
    const b: Record = .{ .name = &copy, .cells = a.cells, .active = true };
    var owned = try ArcCow(Record).init(testing.allocator, a);
    defer owned.deinit();
    const view = ArcCow(Record).fromBorrowed(&b);
    try testing.expect(owned.eql(view));
    try testing.expectEqual(owned.hash(), view.hash());
    try testing.expectEqual(Order.eq, owned.order(view));
    const greater: Record = .{ .name = "cell", .cells = .{ 1, 0 }, .active = false };
    try testing.expectEqual(Order.lt, owned.order(.fromBorrowed(&greater)));
}

test "tagged payloads compare discriminants before values and custom methods are honored" {
    const Tag = union(enum) { empty, data: u16 };
    const empty: Tag = .empty;
    const bytes: Tag = .{ .data = 5 };
    var a = try ArcCow(Tag).init(testing.allocator, bytes);
    defer a.deinit();
    const b = ArcCow(Tag).fromBorrowed(&empty);
    try testing.expectEqual(Order.gt, a.order(b));
    try testing.expectEqual(Order.eq, b.order(b));
    try testing.expectEqual(a.hash(), ArcCow(Tag).fromBorrowed(&bytes).hash());
    const Key = struct {
        code: u8,
        ignored: i32,

        pub fn eql(self: @This(), other: @This()) bool {
            return self.code == other.code;
        }

        pub fn cmp(self: @This(), other: @This()) Order {
            return std.math.order(self.code, other.code);
        }

        pub fn hash(self: @This()) u64 {
            return self.code;
        }

        pub fn formatDebug(self: @This(), writer: *Writer) Writer.Error!void {
            try writer.print("key({d})", .{self.code});
        }
    };
    const key: Key = .{ .code = 8, .ignored = 2 };
    var owned = try ArcCow(Key).init(testing.allocator, .{ .code = 8, .ignored = -5 });
    defer owned.deinit();
    const view = ArcCow(Key).fromBorrowed(&key);
    try testing.expectEqual(Order.eq, view.cmp(owned));
    try testing.expect(view.eql(owned));
    try testing.expectEqual(view.hash(), owned.hash());
    try testing.expectFmt("key(8)", "{f}", .{owned});
}
