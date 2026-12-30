//! Window-local element identity. Local IDs borrow names and parents. A
//! global ID owns an immutable snapshot and can outlive the frame.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const EntityId = @import("../entity.zig").EntityId;
const focus = @import("../focus.zig");
const SharedString = @import("../shared_string.zig").SharedString;

fn bytes(value: anytype) []const u8 {
    const T = @TypeOf(value);
    if (T == *SharedString or T == *const SharedString) return value.asStr();
    return value;
}

fn number(value: anytype) u64 {
    if (@TypeOf(value) == EntityId) return value.asU64();
    if (value < 0) return @bitCast(@as(i64, @intCast(value)));
    return @intCast(value);
}

// Like std::path::Path, skip redundant separators and interior ".". An
// explicit leading "." distinguishes a relative path, and ".." is literal.
const Components = struct {
    parts: std.mem.TokenIterator(u8, .scalar),
    initial: bool = true,
    absolute: bool,

    fn init(path: []const u8) Components {
        return .{ .parts = std.mem.tokenizeScalar(u8, path, '/'), .absolute = std.mem.startsWith(u8, path, "/") };
    }

    fn next(self: *Components) ?[]const u8 {
        if (self.initial) {
            self.initial = false;
            if (self.absolute) return "/";
            return self.parts.next();
        }
        while (self.parts.next()) |part| if (!std.mem.eql(u8, part, ".")) return part;
        return null;
    }

    fn eql(a: []const u8, b: []const u8) bool {
        var left = init(a);
        var right = init(b);
        while (left.next()) |part| {
            if (!std.mem.eql(u8, part, right.next() orelse return false)) return false;
        }
        return right.next() == null;
    }
};

/// Borrowed until the element is popped. Use from(&shared_string) to keep
/// inline strings in their original storage. A named child borrows its parent.
pub const ElementId = union(enum) {
    view: EntityId,
    integer: u64,
    name: []const u8,
    uuid: [16]u8,
    focus_handle: focus.FocusId,
    named_integer: struct { name: []const u8, integer: u64 },
    path: []const u8,
    code_location: struct { file: []const u8, line: u32, column: u32 },
    named_child: struct { parent: *const ElementId, name: []const u8 },
    opaque_id: [20]u8,
    view_copy: usize,

    /// Equivalent to GPUI's text! call-site ID. The text itself is deliberately
    /// excluded, so editing the label updates an existing accessibility node.
    pub fn textLocation(file: []const u8, line: u32, column: u32) ElementId {
        var suffix: [22]u8 = undefined;
        var fnv = std.hash.Fnv1a_64.init();
        fnv.update(file);
        fnv.update(std.fmt.bufPrint(&suffix, "/{d}:{d}", .{ line, column }) catch unreachable);
        return .{ .integer = fnv.final() };
    }

    pub fn textSource(comptime location: std.lang.SourceLocation) ElementId {
        return textLocation(location.file, location.line, location.column);
    }

    /// Accepts strings, integers, a view or focus handle, @src(), UUID or
    /// opaque bytes, .{"row", index}, or .{&parent_id, "label"}.
    pub fn from(value: anytype) ElementId {
        const T = @TypeOf(value);
        if (T == ElementId) return value;
        if (T == EntityId) return .{ .view = value };
        if (T == *const focus.FocusHandle or T == *focus.FocusHandle) return .{ .focus_handle = value.id };
        if (T == [16]u8) return .{ .uuid = value };
        if (T == [20]u8) return .{ .opaque_id = value };
        if (T == std.lang.SourceLocation) return .{ .code_location = .{
            .file = value.file,
            .line = value.line,
            .column = value.column,
        } };
        switch (@typeInfo(T)) {
            .int, .comptime_int => return .{ .integer = number(value) },
            .pointer => return .{ .name = bytes(value) },
            .@"struct" => |info| if (info.is_tuple and info.field_names.len == 2) {
                const First = info.field_types[0];
                if (First == *const ElementId or First == *ElementId) {
                    return .{ .named_child = .{ .parent = value[0], .name = bytes(value[1]) } };
                }
                return .{ .named_integer = .{ .name = bytes(value[0]), .integer = number(value[1]) } };
            },
            else => {},
        }
        @compileError("unsupported element identifier " ++ @typeName(T));
    }

    pub fn namedUsize(name: anytype, integer: usize) ElementId {
        return .{ .named_integer = .{ .name = bytes(name), .integer = integer } };
    }

    pub fn asString(self: ElementId) error{NotAString}![]const u8 {
        return if (self == .name) self.name else error.NotAString;
    }

    pub fn eql(self: ElementId, other: ElementId) bool {
        return self.compare(other, false);
    }

    // State lookup normalizes file paths. Sharing a snapshot also exposes
    // the stored spelling to element callbacks, so compare those bytes too.
    pub fn sameSnapshot(self: ElementId, other: ElementId) bool {
        return self.compare(other, true);
    }

    fn compare(self: ElementId, other: ElementId, comptime exact: bool) bool {
        if (std.meta.activeTag(self) != std.meta.activeTag(other)) return false;
        return switch (self) {
            .view => |id| id.eql(other.view),
            .view_copy => |n| n == other.view_copy,
            .integer => |n| n == other.integer,
            .name => |name| std.mem.eql(u8, name, other.name),
            .uuid => |id| std.mem.eql(u8, &id, &other.uuid),
            .focus_handle => |id| id == other.focus_handle,
            .named_integer => |pair| pair.integer == other.named_integer.integer and std.mem.eql(u8, pair.name, other.named_integer.name),
            .path => |path| if (exact) std.mem.eql(u8, path, other.path) else Components.eql(path, other.path),
            .code_location => |loc| loc.line == other.code_location.line and loc.column == other.code_location.column and std.mem.eql(u8, loc.file, other.code_location.file),
            .named_child => |child| std.mem.eql(u8, child.name, other.named_child.name) and child.parent.compare(other.named_child.parent.*, exact),
            .opaque_id => |id| std.mem.eql(u8, &id, &other.opaque_id),
        };
    }

    // Reserve the trailing string bytes and parents before taking a
    // snapshot. Nested parents precede their own strings, so only the
    // outermost parent needs any extra alignment padding.
    fn snapshotBytes(self: *const ElementId) usize {
        var extra: usize = 0;
        var current = self;
        while (true) {
            switch (current.*) {
                .name, .path => |str| return extra +| str.len,
                .named_integer => |pair| return extra +| pair.name.len,
                .code_location => |loc| return extra +| loc.file.len,
                .named_child => |child| {
                    if (extra == 0) extra = @alignOf(ElementId) - 1;
                    extra +|= @sizeOf(ElementId);
                    extra +|= child.name.len;
                    current = child.parent;
                },
                else => return extra,
            }
        }
    }

    fn copy(self: ElementId, arena: Allocator) Allocator.Error!ElementId {
        var result = self;
        switch (result) {
            .name => |*name| name.* = try arena.dupe(u8, name.*),
            .path => |*path| path.* = try arena.dupe(u8, path.*),
            .named_integer => |*pair| pair.name = try arena.dupe(u8, pair.name),
            .code_location => |*loc| loc.file = try arena.dupe(u8, loc.file),
            .named_child => |*child| {
                const parent = try arena.create(ElementId);
                parent.* = try child.parent.copy(arena);
                child.* = .{ .parent = parent, .name = try arena.dupe(u8, child.name) };
            },
            else => {},
        }
        return result;
    }

    pub fn format(self: ElementId, writer: *Writer) Writer.Error!void {
        switch (self) {
            .view_copy => |n| try writer.print("view-copy-{d}", .{n}),
            .view => |id| try writer.print("view-{f}", .{id}),
            .integer => |n| try writer.print("{d}", .{n}),
            .name, .path => |name| try writer.writeAll(name),
            .focus_handle => try writer.writeAll("FocusHandle"),
            .named_integer => |pair| try writer.print("{s}-{d}", .{ pair.name, pair.integer }),
            .uuid => |id| try writer.print("{x}-{x}-{x}-{x}-{x}", .{ id[0..4], id[4..6], id[6..8], id[8..10], id[10..16] }),
            .code_location => |loc| try writer.print("{s}:{d}:{d}", .{ loc.file, loc.line, loc.column }),
            .named_child => |child| try writer.print("{f}-{s}", .{ child.parent.*, child.name }),
            .opaque_id => |id| {
                try writer.writeByte('[');
                for (id, 0..) |b, i| {
                    if (i != 0) try writer.writeAll(", ");
                    try writer.print("{x}", .{b});
                }
                try writer.writeByte(']');
            },
        }
    }

    pub fn hash(self: ElementId) u64 {
        return PathHash.EMPTY.extend(self).value;
    }
};

/// Incremental path identity shared with GPUI's accessibility adapter.
pub const PathHash = struct {
    value: u64 = 0,

    pub const EMPTY: PathHash = .{};
    pub const empty = EMPTY;

    pub fn extend(self: PathHash, id: ElementId) PathHash {
        var hash: Fx = .{ .state = self.value };
        hash.element(id);
        return .{ .value = std.math.rotl(u64, hash.state, 26) };
    }

    pub fn mixDepth(self: PathHash, depth: usize) PathHash {
        return .{ .value = self.value +% (@as(u64, depth) *% 0x9e3779b97f4a7c15) };
    }

    pub fn accesskitNodeId(self: PathHash) u64 {
        return self.value;
    }

    pub fn fromPath(path: []const ElementId) PathHash {
        var hash = empty;
        for (path) |id| hash = hash.extend(id);
        return hash;
    }
};

/// rustc-hash 2.1.4 folds integer words directly and compresses byte slices
/// before folding. A path extension finishes the hash before seeding the next.
const Fx = struct {
    state: u64,

    fn word(self: *Fx, value: u64) void {
        self.state = (self.state +% value) *% 0xf1357aea2e62a9c5;
    }

    fn mix(a: u64, b: u64) u64 {
        const product = @as(u128, a) * b;
        return @truncate(product ^ (product >> 64));
    }

    fn foldBytes(self: *Fx, data: []const u8) void {
        var a: u64 = 0x243f6a8885a308d3;
        var b: u64 = 0x13198a2e03707344;
        const n = data.len;
        if (n > 16) {
            var i: usize = 0;
            while (i + 16 < n) : (i += 16) {
                const x = std.mem.readInt(u64, data[i..][0..8], .little);
                const y = std.mem.readInt(u64, data[i + 8 ..][0..8], .little);
                const next = mix(a ^ x, 0xa4093822299f31d0 ^ y);
                a = b;
                b = next;
            }
            a ^= std.mem.readInt(u64, data[n - 16 ..][0..8], .little);
            b ^= std.mem.readInt(u64, data[n - 8 ..][0..8], .little);
        } else if (n >= 8) {
            a ^= std.mem.readInt(u64, data[0..8], .little);
            b ^= std.mem.readInt(u64, data[n - 8 ..][0..8], .little);
        } else if (n >= 4) {
            a ^= std.mem.readInt(u32, data[0..4], .little);
            b ^= std.mem.readInt(u32, data[n - 4 ..][0..4], .little);
        } else if (n > 0) {
            a ^= data[0];
            b ^= (@as(u64, data[n - 1]) << 8) | data[n / 2];
        }
        self.word(mix(a, b) ^ n);
    }

    fn string(self: *Fx, value: []const u8) void {
        self.foldBytes(value);
        self.word(0xff);
    }

    fn element(self: *Fx, id: ElementId) void {
        self.word(@backingInt(std.meta.activeTag(id)));
        switch (id) {
            .view => |v| self.word(v.asU64()),
            .view_copy => |n| self.word(n),
            .integer => |i| self.word(i),
            .name => |s| self.string(s),
            .uuid => |uuid| self.foldBytes(&uuid),
            .focus_handle => |focus_id| self.word(@backingInt(focus_id)),
            .named_integer => |named| {
                self.string(named.name);
                self.word(named.integer);
            },
            .path => |path| {
                // POSIX Path hashing skips repeated separators and internal ".".
                var chunks: u64 = 0;
                var components = std.mem.splitScalar(u8, path, '/');
                var first = true;
                while (components.next()) |part| {
                    defer first = false;
                    if (part.len == 0 or (!first and std.mem.eql(u8, part, "."))) continue;
                    chunks = std.math.rotr(u64, chunks +% part.len, 2);
                    self.foldBytes(part);
                }
                self.word(chunks);
            },
            .code_location => |loc| {
                self.string(loc.file);
                self.word(loc.line);
                self.word(loc.column);
            },
            .named_child => |named| {
                self.element(named.parent.*);
                self.string(named.name);
            },
            .opaque_id => |data| {
                self.word(data.len);
                self.foldBytes(&data);
            },
        }
    }
};

fn sameIds(left: []const ElementId, right: []const ElementId) bool {
    if (left.len != right.len) return false;
    if (left.ptr == right.ptr) return true;
    for (left, right) |a, b| if (!a.eql(b)) return false;
    return true;
}

/// Immutable path snapshot. clone() takes another reference, deinit() drops
/// one. A nonempty snapshot stores its header, IDs and strings in one allocation.
pub const GlobalElementId = struct {
    ids: []const ElementId = &.{},
    path_hash: PathHash = .EMPTY,
    storage: ?*Storage = null,

    const Storage = struct {
        refs: usize = 1,
        allocator: Allocator,
        byte_len: usize,
    };
    const alignment = @max(@alignOf(Storage), @alignOf(ElementId));
    const offset = std.mem.alignForward(usize, @sizeOf(Storage), @alignOf(ElementId));

    pub fn init(a: Allocator, ids: []const ElementId) !GlobalElementId {
        return withHash(a, ids, PathHash.fromPath(ids));
    }

    pub fn withHash(a: Allocator, ids: []const ElementId, path_hash: PathHash) !GlobalElementId {
        std.debug.assert(path_hash.value == PathHash.fromPath(ids).value);
        if (ids.len == 0) return .{};
        var total = offset +| (ids.len *| @sizeOf(ElementId));
        for (ids) |*id| total +|= id.snapshotBytes();
        if (total == std.math.maxInt(usize)) return error.OutOfMemory;
        const block = try a.alignedAlloc(u8, .fromByteUnits(alignment), total);
        errdefer a.free(block);
        const storage: *Storage = @ptrCast(block.ptr);
        storage.* = .{ .allocator = a, .byte_len = block.len };
        var buffer = std.heap.FixedBufferAllocator.init(block[offset..]);
        const arena = buffer.allocator();
        const owned = try arena.alloc(ElementId, ids.len);
        for (ids, owned) |id, *dst| dst.* = try id.copy(arena);
        return .{ .ids = owned, .path_hash = path_hash, .storage = storage };
    }

    pub fn clone(self: GlobalElementId) GlobalElementId {
        if (self.storage) |s| {
            if (s.refs == std.math.maxInt(usize)) @panic("element ID reference count overflow");
            s.refs += 1;
        }
        return self;
    }

    pub fn deinit(self: *GlobalElementId) void {
        if (self.storage) |s| {
            s.refs -= 1;
            if (s.refs == 0) {
                const block: [*]align(alignment) u8 = @ptrCast(@alignCast(s));
                s.allocator.free(block[0..s.byte_len]);
            }
        }
        self.* = .{};
    }

    pub fn hash(self: GlobalElementId) u64 {
        return self.path_hash.value;
    }

    pub fn accesskitNodeId(self: GlobalElementId) u64 {
        return self.hash();
    }

    pub fn eql(self: GlobalElementId, other: GlobalElementId) bool {
        return self.hash() == other.hash() and sameIds(self.ids, other.ids);
    }

    pub const Context = struct {
        pub fn hash(_: Context, key: GlobalElementId) u64 {
            return key.hash();
        }
        pub fn eql(_: Context, a: GlobalElementId, b: GlobalElementId) bool {
            return a.eql(b);
        }
    };

    pub fn format(self: GlobalElementId, writer: *Writer) Writer.Error!void {
        for (self.ids, 0..) |id, i| {
            if (i != 0) try writer.writeByte('.');
            try id.format(writer);
        }
    }
};

/// Borrow the current root-to-leaf path. Each push computes one additional
/// prefix. Snapshot before leaving a namespace or scheduling deferred work.
pub const ElementIdStack = struct {
    allocator: Allocator,
    ids: std.ArrayList(ElementId) = .empty,
    hashes: std.ArrayList(PathHash) = .empty,

    pub fn init(a: Allocator) ElementIdStack {
        return .{ .allocator = a };
    }

    pub fn deinit(self: *ElementIdStack) void {
        self.ids.deinit(self.allocator);
        self.hashes.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn push(self: *ElementIdStack, id: ElementId) !void {
        try self.ids.ensureUnusedCapacity(self.allocator, 1);
        try self.hashes.ensureUnusedCapacity(self.allocator, 1);
        self.hashes.appendAssumeCapacity(self.hash().extend(id));
        self.ids.appendAssumeCapacity(id);
    }

    pub fn pop(self: *ElementIdStack) ?ElementId {
        _ = self.hashes.pop();
        return self.ids.pop();
    }

    pub fn clear(self: *ElementIdStack) void {
        self.ids.clearRetainingCapacity();
        self.hashes.clearRetainingCapacity();
    }

    pub fn hash(self: *const ElementIdStack) PathHash {
        return self.hashes.getLastOrNull() orelse .EMPTY;
    }

    pub fn globalId(self: *const ElementIdStack) !GlobalElementId {
        return .withHash(self.allocator, self.ids.items, self.hash());
    }

    pub fn matches(self: *const ElementIdStack, id: GlobalElementId) bool {
        return self.hash().value == id.hash() and sameIds(self.ids.items, id.ids);
    }
};

const testing = std.testing;

test "element ID conversions preserve tags, strings, path components and display" {
    const entity = EntityId.fromU64(5);
    const loc = @src();
    try testing.expect(ElementId.textSource(loc).eql(.textLocation(loc.file, loc.line, loc.column)));
    const parent = ElementId.from(.{ "item", entity });
    const name = SharedString.newStatic("name");
    const ids = [_]ElementId{
        .from(entity),
        .from(@as(i32, -1)),
        .from(&name),
        .from(@as([16]u8, @splat(0xab))),
        .{ .focus_handle = @fromBackingInt(@intCast(12)) },
        parent,
        .{ .path = "/tmp//a/./b/" },
        .{ .code_location = .{ .file = "a.zig", .line = 3, .column = 8 } },
        .from(.{ &parent, "label" }),
        .from(@as([20]u8, @splat(10))),
    };
    // 64-bit rustc-hash 2.1.4, seeded with the previous prefix's finish().
    // Rust's derived Hash encodes tags in declaration order. UUID hashes
    // raw bytes while the fixed-size opaque array includes a length prefix.
    const vectors = [_]u64{
        0x5f9fb5436791b841, 0xbce4b05eb556eb5f, 0x8642a44f6c098c1b,
        0x82d77edc2fbb7279, 0x1c78533bc570cc68, 0xbd09dca4680b9bc4,
        0xae174a359b9523ca, 0xf7f8d4bca637f8f5, 0x6d922c7efc3459d2,
        0x92fb500bc72e33ac, 0xb66f1b7555f4ea92, 0xaec3fb8f40cd45c3,
        0xc957ca743614be63, 0xa930a49f24025714, 0xc629dc929f41f503,
    };
    const sequence = ids ++ [_]ElementId{
        .from("0123456789abcdef0123456789abcdef0123456789"), .from(""),
        .from("a"),                                          .from("abc"),
        .from("0123456789abcdef"),
    };
    var prefix = PathHash.EMPTY;
    for (sequence, vectors) |item, expected| {
        prefix = prefix.extend(item);
        try testing.expectEqual(expected, prefix.accesskitNodeId());
    }
    const prints = [_][]const u8{
        "view-4294967301",                                              "18446744073709551615", "name",
        "abababab-abab-abab-abab-abababababab",                         "FocusHandle",          "item-4294967301",
        "/tmp//a/./b/",                                                 "a.zig:3:8",            "item-4294967301-label",
        "[a, a, a, a, a, a, a, a, a, a, a, a, a, a, a, a, a, a, a, a]",
    };
    for (ids, prints) |item, expected| {
        try testing.expectFmt(expected, "{f}", .{item});
        try testing.expect(item.eql(item));
        for (ids) |other| {
            if (std.meta.activeTag(item) == std.meta.activeTag(other)) continue;
            try testing.expect(!item.eql(other));
        }
    }
    try testing.expectEqualStrings("name", try ids[2].asString());
    try testing.expectError(error.NotAString, parent.asString());
    const normalized: ElementId = .{ .path = "/tmp/a/b" };
    try testing.expect(normalized.eql(ids[6]));
    try testing.expectEqual(normalized.hash(), ids[6].hash());
    try testing.expect(!Components.eql("./name", "name"));
    try testing.expect(!Components.eql("a/../name", "name"));
    try testing.expect(ElementId.from(@src()) == .code_location);
    var snapshot = try GlobalElementId.init(testing.allocator, &ids);
    defer snapshot.deinit();
    try testing.expect(sameIds(snapshot.ids, &ids));
}

test "element path equality, incremental hash, cached node IDs and depth mixing" {
    var stack = ElementIdStack.init(testing.allocator);
    defer stack.deinit();
    var empty = try stack.globalId();
    defer empty.deinit();
    try testing.expect(empty.eql(.{}));
    for (0..8) |level| try stack.push(.namedUsize("some-container-element", level));
    const prefix = stack.hash();
    try stack.push(.from(.{ "leaf", 1 }));
    var a = try stack.globalId();
    defer a.deinit();
    var b = try GlobalElementId.init(testing.allocator, stack.ids.items);
    defer b.deinit();
    try testing.expect(a.eql(b) and stack.matches(b));
    try testing.expectEqual(a.hash(), b.hash());
    try testing.expectEqual(a.accesskitNodeId(), b.accesskitNodeId());
    _ = stack.pop();
    try testing.expectEqual(prefix, stack.hash());
    try testing.expect(!stack.matches(a));
    try stack.push(.from(.{ "leaf", @as(u32, 2) }));
    var c = try stack.globalId();
    defer c.deinit();
    try testing.expect(!a.eql(c) and a.hash() != c.hash());
    c.path_hash = a.path_hash;
    try testing.expect(!a.eql(c));
    const hash = PathHash{ .value = std.math.maxInt(u64) };
    try testing.expectEqual(hash, hash.mixDepth(0));
    try testing.expectEqual(@as(u64, 0x9e3779b97f4a7c14), hash.mixDepth(1).value);
    stack.clear();
    try testing.expect(stack.matches(.{}));
    try testing.expectEqual(null, stack.pop());
}

fn checkSnapshot(a: Allocator) !void {
    var stack = ElementIdStack.init(a);
    defer stack.deinit();
    var data = "dynamic".*;
    var parent = ElementId.from(&data);
    try stack.push(.from(.{ &parent, "child" }));
    try stack.push(.from(8));
    var original = try stack.globalId();
    var clone = original.clone();
    defer clone.deinit();
    original.deinit();
    data[0] = 'x';
    parent = .from(123);
    stack.clear();
    try testing.expectFmt("dynamic-child.8", "{f}", .{clone});
}

test "element snapshots retain borrowed bytes and named ancestors across failures" {
    try testing.checkAllAllocationFailures(testing.allocator, checkSnapshot, .{});
}

test "global element paths keep every borrowed byte and parent in one allocation" {
    var counted = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
    var name = "prefix".*;
    const parent = ElementId.from(.{ &name, 10 });
    const child = ElementId.from(.{ &parent, "x" });
    const path = [_]ElementId{
        .from("a"),
        .from(.{ &child, "grandchild" }),
        .{ .path = &name },
        .from(.{ &parent, &name }),
        .{ .code_location = .{ .file = &name, .line = 2, .column = 4 } },
        .from(&name),
    };
    var snapshot = try GlobalElementId.init(counted.allocator(), &path);
    var retained = snapshot.clone();
    defer retained.deinit();
    snapshot.deinit();
    @memset(&name, '?');
    try testing.expectEqual(1, counted.allocations);
    try testing.expectEqualStrings("prefix", retained.ids[1].named_child.parent.named_child.parent.named_integer.name);
    try testing.expectEqualStrings("prefix", retained.ids[2].path);
    try testing.expectEqualStrings("prefix", retained.ids[3].named_child.name);
    try testing.expectEqualStrings("prefix", retained.ids[4].code_location.file);
    try testing.expectEqualStrings("prefix", retained.ids[5].name);
    try testing.expectEqual(PathHash.fromPath(retained.ids), retained.path_hash);
}
