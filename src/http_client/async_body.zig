//! Zig rewrite under Apache-2.0 of crates/http_client/src/async_body.rs in
//! zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//! Like the isahc-inspired original, a body is a single sequential cursor.
//! Streaming reads suspend through the reader's std.Io runtime.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

/// Opt in to JSON serialization when converting a value to an AsyncBody.
pub fn Json(comptime T: type) type {
    return struct {
        value: T,

        pub fn intoBody(self: @This(), allocator: Allocator) !AsyncBody {
            return AsyncBody.fromJson(allocator, self.value);
        }
    };
}

pub fn json(value: anytype) Json(@TypeOf(value)) {
    return .{ .value = value };
}

pub const Inner = union(enum) {
    empty,
    bytes: Cursor,
    async_reader: Stream,

    pub const Cursor = struct {
        data: []const u8,
        position: usize = 0,
        allocator: ?Allocator = null,
    };

    pub const Stream = struct {
        context: *anyopaque,
        read_fn: *const fn (*anyopaque, []u8) anyerror!usize,
        allocator: ?Allocator = null,
        destroy_fn: ?*const fn (Allocator, *anyopaque) void = null,
    };
};

/// An independent data frame. The bytes survive subsequent reads and release
/// of the body. No heap allocation or separate destructor is needed.
pub const Frame = struct {
    pub const capacity = 8192;
    storage: [capacity]u8 = undefined,
    len: usize,

    pub fn data(self: *const Frame) []const u8 {
        return self.storage[0..self.len];
    }
};

/// Move-only. Empty signifies absence. A present, zero-length byte slice
/// carries different HTTP framing semantics.
pub const AsyncBody = struct {
    inner: Inner = .empty,

    pub fn empty() AsyncBody {
        return .{};
    }

    pub fn isEmpty(self: *const AsyncBody) bool {
        return self.inner == .empty;
    }

    /// Borrow immutable data that lives at least as long as the body.
    pub fn fromBytes(bytes: []const u8) AsyncBody {
        return .{ .inner = .{ .bytes = .{ .data = bytes } } };
    }

    /// Take ownership of an allocation returned by allocator.
    pub fn fromOwnedBytes(allocator: Allocator, bytes: []u8) AsyncBody {
        return .{ .inner = .{ .bytes = .{ .data = bytes, .allocator = allocator } } };
    }

    pub fn copyBytes(allocator: Allocator, bytes: []const u8) !AsyncBody {
        return fromOwnedBytes(allocator, try allocator.dupe(u8, bytes));
    }

    pub fn fromJson(allocator: Allocator, value: anytype) !AsyncBody {
        return fromOwnedBytes(allocator, try std.json.Stringify.valueAlloc(allocator, value, .{}));
    }

    /// Moves bodies, serializes Json(T), and copies byte slices. Both void
    /// and null mean absent, including nested optional inputs.
    pub fn from(allocator: Allocator, input: anytype) !AsyncBody {
        const T = @TypeOf(input);
        if (T == AsyncBody) return input;
        if (comptime std.meta.hasFn(T, "intoBody")) return input.intoBody(allocator);
        switch (@typeInfo(T)) {
            .void, .null => return empty(),
            .optional => return if (input) |value| from(allocator, value) else empty(),
            .array => return copyBytes(allocator, &input),
            .pointer => return copyBytes(allocator, input),
            else => @compileError("expected a body, bytes, void, optional or Json(T)"),
        }
    }

    /// Borrow a std.Io.Reader or a pointer with read([]u8) !usize. Custom
    /// readers use zero or error.EndOfStream for EOF and retain their errors.
    pub fn fromReader(reader_ptr: anytype) AsyncBody {
        const Adapter = struct {
            fn read(raw: *anyopaque, dest: []u8) anyerror!usize {
                const ptr: @TypeOf(reader_ptr) = @ptrCast(@alignCast(raw));
                if (@TypeOf(ptr) == *Io.Reader) {
                    // readVec may buffer data and return zero without EOF.
                    while (true) {
                        const buffered = ptr.buffered();
                        if (buffered.len != 0) {
                            const n = @min(buffered.len, dest.len);
                            @memcpy(dest[0..n], buffered[0..n]);
                            ptr.toss(n);
                            return n;
                        }
                        var vec = [_][]u8{dest};
                        const n = try ptr.readVec(&vec);
                        if (n != 0) return n;
                    }
                }
                return ptr.read(dest);
            }
        };
        return .{ .inner = .{ .async_reader = .{ .context = reader_ptr, .read_fn = Adapter.read } } };
    }

    /// Moves a reader value on success into stable storage. Readers with
    /// self-references can instead be allocated in place and passed to adoptReader.
    pub fn fromOwnedReader(allocator: Allocator, value: anytype) !AsyncBody {
        const ptr = try allocator.create(@TypeOf(value));
        ptr.* = value;
        return adoptReader(allocator, ptr);
    }

    /// Take a pointer allocated with allocator.create. Its optional deinit()
    /// runs exactly once before destroy, including on early body abandonment.
    pub fn adoptReader(allocator: Allocator, ptr: anytype) AsyncBody {
        const T = @TypeOf(ptr.*);
        var result = fromReader(ptr);
        result.inner.async_reader.allocator = allocator;
        result.inner.async_reader.destroy_fn = struct {
            fn destroy(gpa: Allocator, raw: *anyopaque) void {
                const p: *T = @ptrCast(@alignCast(raw));
                if (comptime std.meta.hasFn(T, "deinit")) p.deinit();
                gpa.destroy(p);
            }
        }.destroy;
        return result;
    }

    /// Transfer the unread body out of a request or response.
    pub fn take(self: *AsyncBody) AsyncBody {
        const moved = self.*;
        self.* = .{};
        return moved;
    }

    pub fn deinit(self: *AsyncBody) void {
        switch (self.take().inner) {
            .empty => {},
            .bytes => |cursor| if (cursor.allocator) |gpa| gpa.free(cursor.data),
            .async_reader => |stream| if (stream.destroy_fn) |destroy| destroy(stream.allocator.?, stream.context),
        }
    }

    /// A nonempty destination returns zero only on EOF. A short read is
    /// immediately observable, including when reading one HTTP frame.
    pub fn read(self: *AsyncBody, dest: []u8) anyerror!usize {
        if (dest.len == 0) return 0;
        switch (self.inner) {
            .empty => return 0,
            .bytes => |*cursor| {
                const n = @min(cursor.data.len - cursor.position, dest.len);
                @memcpy(dest[0..n], cursor.data[cursor.position..][0..n]);
                cursor.position += n;
                return n;
            },
            .async_reader => |stream| {
                const n = stream.read_fn(stream.context, dest) catch |err| switch (err) {
                    error.EndOfStream => return 0,
                    else => return err,
                };
                if (n > dest.len) return error.InvalidReadLength;
                return n;
            },
        }
    }

    pub fn nextFrame(self: *AsyncBody) !?Frame {
        var frame: Frame = .{ .len = 0 };
        frame.len = try self.read(&frame.storage);
        return if (frame.len == 0) null else frame;
    }

    /// Read up to and including max_bytes, probing one more byte for overflow.
    pub fn readToEnd(self: *AsyncBody, allocator: Allocator, max_bytes: u64) ![]u8 {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(allocator);
        var buf: [Frame.capacity]u8 = undefined;
        while (true) {
            const left = max_bytes - bytes.items.len;
            const n = try self.read(buf[0..@min(buf.len, left +| 1)]);
            if (n == 0) return bytes.toOwnedSlice(allocator);
            if (n > left) return error.StreamTooLong;
            try bytes.appendSlice(allocator, buf[0..n]);
        }
    }

    /// Expose a normal Io.Reader. Keep the body alive and read exclusively
    /// through this adapter while it has buffered bytes.
    pub fn reader(self: *AsyncBody, buffer: []u8) Reader {
        return .{
            .body = self,
            .interface = .{ .vtable = &.{ .stream = Reader.stream }, .buffer = buffer, .seek = 0, .end = 0 },
        };
    }

    pub const Reader = struct {
        body: *AsyncBody,
        interface: Io.Reader,
        err: ?anyerror = null,

        fn stream(r: *Io.Reader, writer: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
            const self: *Reader = @fieldParentPtr("interface", r);
            var scratch: [Frame.capacity]u8 = undefined;
            const dest = limit.slice(&scratch);
            if (dest.len == 0) return 0;
            const n = self.body.read(dest) catch |err| {
                self.err = err;
                return error.ReadFailed;
            };
            if (n == 0) return error.EndOfStream;
            try writer.writeAll(dest[0..n]);
            return n;
        }
    };
};

test "absence, present zero bytes, nested options, unit, strings and JSON" {
    const none: ??[]const u8 = @as(?[]const u8, null);
    const unit: void = {};
    try testing.expect((try AsyncBody.from(testing.failing_allocator, unit)).isEmpty());
    try testing.expect((try AsyncBody.from(testing.failing_allocator, none)).isEmpty());
    try testing.expect((try AsyncBody.from(testing.failing_allocator, null)).isEmpty());
    var present = AsyncBody.fromBytes("");
    try testing.expect(!present.isEmpty());
    try testing.expect(try present.nextFrame() == null);
    const some: ?[]const u8 = "yes";
    var bytes = try AsyncBody.from(testing.allocator, some);
    defer bytes.deinit();
    try testing.expectEqualStrings("yes", (try bytes.nextFrame()).?.data());
    var body = try AsyncBody.from(testing.allocator, json(.{ .name = "a\nb", .n = 5 }));
    defer body.deinit();
    try testing.expectEqualStrings("{\"name\":\"a\\nb\",\"n\":5}", (try body.nextFrame()).?.data());
    try testing.expectError(error.OutOfMemory, AsyncBody.from(testing.failing_allocator, "copy"));
    try testing.expectError(error.OutOfMemory, AsyncBody.fromJson(testing.failing_allocator, true));
}

test "8192 byte frames share the read cursor and retain independent storage" {
    var data: [Frame.capacity * 2 + 5]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(0x8192);
    prng.random().bytes(&data);
    var body = try AsyncBody.copyBytes(testing.allocator, &data);
    defer body.deinit();
    var prefix: [3]u8 = undefined;
    try testing.expectEqual(3, try body.read(&prefix));
    const first = (try body.nextFrame()).?;
    const second = (try body.nextFrame()).?;
    const tail = (try body.nextFrame()).?;
    try testing.expect(try body.nextFrame() == null);
    body.deinit();
    try testing.expectEqualSlices(u8, data[0..3], &prefix);
    try testing.expectEqualSlices(u8, data[3..][0..8192], first.data());
    try testing.expectEqualSlices(u8, data[8195..][0..8192], second.data());
    try testing.expectEqualSlices(u8, data[16387..], tail.data());
}

test "stream short reads and errors are observable, owned reader drops once" {
    const Short = struct {
        drops: *usize,
        called: bool = false,

        pub fn read(self: *@This(), dest: []u8) !usize {
            if (self.called) return error.Disconnected;
            self.called = true;
            dest[0] = 'A';
            return 1;
        }

        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    var drops: usize = 0;
    var body = try AsyncBody.fromOwnedReader(testing.allocator, Short{ .drops = &drops });
    defer body.deinit();
    try testing.expectEqual(0, try body.read(&.{}));
    try testing.expectEqualStrings("A", (try body.nextFrame()).?.data());
    try testing.expectError(error.Disconnected, body.nextFrame());
    var adapter = body.reader(&.{});
    var buf: [1]u8 = undefined;
    try testing.expectError(error.ReadFailed, adapter.interface.readSliceShort(&buf));
    try testing.expectEqual(error.Disconnected, adapter.err.?);
    var moved = body.take();
    body.deinit();
    try testing.expectEqual(0, drops);
    moved.deinit();
    try testing.expectEqual(1, drops);
}

test "Io.Reader round trips random binary streams, overflow probes one byte" {
    var prng = std.Random.DefaultPrng.init(0xc0ffee);
    const r = prng.random();
    var bytes: [18000]u8 = undefined;
    r.bytes(&bytes);
    for (0..100) |_| {
        const data = bytes[0..r.uintAtMost(usize, bytes.len)];
        var source = Io.Reader.fixed(data);
        var body = AsyncBody.fromReader(&source);
        var buf: [23]u8 = undefined;
        var adapter = body.reader(&buf);
        const result = try adapter.interface.allocRemaining(testing.allocator, .unlimited);
        defer testing.allocator.free(result);
        try testing.expectEqualSlices(u8, data, result);
        source = .fixed(data);
        const max = r.uintAtMost(usize, bytes.len);
        const read = body.readToEnd(testing.allocator, max);
        if (data.len > max) {
            try testing.expectError(error.StreamTooLong, read);
            try testing.expectEqual(max + 1, source.seek);
        } else {
            const copy = try read;
            defer testing.allocator.free(copy);
            try testing.expectEqualSlices(u8, data, copy);
        }
    }
}
