//! Zig rewrite under Apache-2.0 of crates/gpui/src/file_system.rs in
//! zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Path-backed images and external SVGs use this interface. The asset cache
//! owns both successes and failures. A provider error is final, with no
//! implicit retry against the host. Embedded assets, fonts and HTTP bypass it.

const std = @import("std");
const Arc = @import("arc_cow.zig").Arc;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

/// Maximum resource size before decoding. Byte limits are inclusive.
pub const ReadLimit = union(enum) {
    unlimited,
    bytes: u64,

    pub fn eql(self: ReadLimit, other: ReadLimit) bool {
        return std.meta.eql(self, other);
    }
};

/// Attach the original resource path and limit to a caught Zig error.
/// The path is borrowed. Formatting does not allocate or access the host.
pub const ReadFailure = struct {
    path: []const u8,
    limit: ReadLimit,
    kind: anyerror,

    pub fn format(self: ReadFailure, writer: *Io.Writer) Io.Writer.Error!void {
        if (self.kind == error.InvalidInput) return writer.print("{s} is not a regular file", .{self.path});
        if (self.kind == error.FileTooLarge and self.limit == .bytes)
            return writer.print("{s} exceeds the limit of {d} bytes", .{ self.path, self.limit.bytes });
        return writer.print("{s} ({s})", .{ self.path, @errorName(self.kind) });
    }
};

/// A thread-safe resource provider. The implementation must return the whole
/// file in caller-owned memory or an error, including error.FileTooLarge when
/// the limit is exceeded. Paths are passed through byte-for-byte.
pub const FileSystem = struct {
    context: *anyopaque,
    read_fn: *const fn (*anyopaque, Allocator, []const u8, ReadLimit) anyerror![]u8,
    owner: ?Arc(Owner) = null,

    const Owner = struct {
        allocator: Allocator,
        context: *anyopaque,
        destroy: *const fn (Allocator, *anyopaque) void,

        pub fn deinit(self: *Owner) void {
            self.destroy(self.allocator, self.context);
        }
    };

    /// Borrow an implementation with read(allocator, path, limit). It must
    /// outlive this handle, all clones, and any outstanding reads.
    pub fn init(provider: anytype) FileSystem {
        const Adapter = struct {
            fn read(ctx: *anyopaque, allocator: Allocator, path: []const u8, limit: ReadLimit) anyerror![]u8 {
                const ptr: @TypeOf(provider) = @ptrCast(@alignCast(ctx));
                return ptr.read(allocator, path, limit);
            }
        };
        return .{ .context = provider, .read_fn = Adapter.read };
    }

    /// Moves the provider on success. The last clone calls its deinit, if
    /// present. Use a thread-safe allocator when sharing across tasks.
    pub fn initOwned(allocator: Allocator, provider: anytype) !FileSystem {
        const T = @TypeOf(provider);
        const ptr = try allocator.create(T);
        errdefer allocator.destroy(ptr);
        ptr.* = provider;
        var result = init(ptr);
        result.owner = try Arc(Owner).init(allocator, .{
            .allocator = allocator,
            .context = ptr,
            .destroy = struct {
                fn destroy(gpa: Allocator, ctx: *anyopaque) void {
                    const p: *T = @ptrCast(@alignCast(ctx));
                    if (comptime std.meta.hasFn(T, "deinit")) p.deinit();
                    gpa.destroy(p);
                }
            }.destroy,
        });
        return result;
    }

    pub fn clone(self: FileSystem) FileSystem {
        var copy = self;
        if (self.owner) |owner| copy.owner = owner.clone();
        return copy;
    }

    pub fn deinit(self: *FileSystem) void {
        if (self.owner) |*owner| owner.deinit();
        self.* = undefined;
    }

    /// Free a successful result with allocator.free, including results
    /// returned from a custom in-memory implementation.
    pub fn read(self: FileSystem, allocator: Allocator, path: []const u8, limit: ReadLimit) anyerror![]u8 {
        return self.read_fn(self.context, allocator, path, limit);
    }

    /// Schedule a custom provider as well as the default one. Retains owned
    /// providers and snapshots the path before returning. Await or cancel
    /// with io and free the resulting allocation on success.
    pub fn readAsync(self: FileSystem, io: Io, allocator: Allocator, path: []const u8, limit: ReadLimit) !Io.Future(anyerror![]u8) {
        const copy = try allocator.dupe(u8, path);
        return io.async(readRetained, .{ self.clone(), allocator, copy, limit });
    }

    fn readRetained(fs: FileSystem, allocator: Allocator, path: []u8, limit: ReadLimit) anyerror![]u8 {
        var retained = fs;
        defer retained.deinit();
        defer allocator.free(path);
        return retained.read(allocator, path, limit);
    }
};

/// Default host provider. The Io runtime supplies GPUI's background executor.
pub const LocalFileSystem = struct {
    io: Io,

    pub fn init(io: Io) LocalFileSystem {
        return .{ .io = io };
    }

    pub fn fileSystem(self: *LocalFileSystem) FileSystem {
        return .init(self);
    }

    pub fn read(self: LocalFileSystem, allocator: Allocator, path: []const u8, limit: ReadLimit) anyerror![]u8 {
        var future = try self.readAsync(allocator, path, limit);
        return future.await(self.io);
    }

    /// Copies the path before scheduling. Await or cancel the returned future
    /// using the same Io and free any successful result, even on cancellation.
    pub fn readAsync(self: LocalFileSystem, allocator: Allocator, path: []const u8, limit: ReadLimit) !Io.Future(anyerror![]u8) {
        const copy = try allocator.dupe(u8, path);
        return self.io.async(readOwnedPath, .{ self.io, allocator, copy, limit });
    }

    fn readOwnedPath(io: Io, allocator: Allocator, path: []u8, limit: ReadLimit) anyerror![]u8 {
        defer allocator.free(path);
        return readFile(io, allocator, path, limit);
    }
};

fn checkMetadata(stat: Io.File.Stat, limit: ReadLimit) !void {
    if (stat.kind != .file) return error.InvalidInput;
    if (limit == .bytes and stat.size > limit.bytes) return error.FileTooLarge;
}

/// Follow symlinks like std::fs::metadata. Check before opening because
/// opening a named pipe for reading can block indefinitely. Check the opened
/// descriptor as well in case a different object replaced the path.
pub fn readFile(io: Io, allocator: Allocator, path: []const u8, limit: ReadLimit) ![]u8 {
    if (std.mem.findScalar(u8, path, 0) != null) return error.InvalidInput;
    if (path.len == 0) return error.FileNotFound;
    const dir = Io.Dir.cwd();
    try checkMetadata(try dir.statFile(io, path, .{}), limit);
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    try checkMetadata(stat, limit);
    const max = switch (limit) {
        .unlimited => std.math.maxInt(u64),
        .bytes => |bytes| bytes,
    };
    // The empty buffer prevents speculative reads beyond max + 1.
    var reader = file.readerStreaming(io, &.{});
    return readAtMost(allocator, &reader.interface, max, std.math.cast(usize, stat.size) orelse return error.OutOfMemory) catch |err| switch (err) {
        error.ReadFailed => return reader.err orelse error.ReadFailed,
        else => return err,
    };
}

/// A metadata length is only a capacity hint. Probe at most one extra byte,
/// even on short reads, and never return a truncated result as a success.
pub fn readAtMost(allocator: Allocator, reader: *Io.Reader, max_bytes: u64, capacity: usize) ![]u8 {
    var bytes = try std.ArrayList(u8).initCapacity(allocator, @min(capacity, max_bytes));
    defer bytes.deinit(allocator);
    var scratch: [16384]u8 = undefined;
    while (true) {
        const remaining = max_bytes - bytes.items.len;
        const want = @min(remaining +| 1, scratch.len);
        const n = try reader.readSliceShort(scratch[0..want]);
        if (n > remaining) return error.FileTooLarge;
        try bytes.appendSlice(allocator, scratch[0..n]);
        if (n < want) return bytes.toOwnedSlice(allocator);
    }
}

// Exercise the real Io.Dir, Io.File and Io.Reader adapters without touching
// any host paths. A short read and a stale size can be simulated independently.
const MockFile = struct {
    kind: Io.File.Kind = .file,
    opened_kind: Io.File.Kind = .file,
    size: u64 = 3,
    contents: []const u8 = "abc",
    offset: usize = 0,
    opens: usize = 0,
    closes: usize = 0,
    fail_at: ?usize = null,
    denied: bool = false,

    const vtable = blk: {
        var v = Io.failing.vtable.*;
        v.dirStatFile = statPath;
        v.dirOpenFile = open;
        v.fileStat = stat;
        v.fileClose = close;
        v.operate = operate;
        break :blk v;
    };

    fn io(self: *MockFile) Io {
        return .{ .userdata = self, .vtable = &vtable };
    }

    fn get(ctx: ?*anyopaque) *MockFile {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn metadata(kind: Io.File.Kind, size: u64) Io.File.Stat {
        var result: Io.File.Stat = undefined;
        result.kind = kind;
        result.size = size;
        return result;
    }

    fn statPath(ctx: ?*anyopaque, _: Io.Dir, path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
        std.debug.assert(options.follow_symlinks);
        if (!std.mem.eql(u8, path, "a/../resource")) return error.FileNotFound;
        return metadata(get(ctx).kind, get(ctx).size);
    }

    fn open(ctx: ?*anyopaque, _: Io.Dir, path: []const u8, options: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
        std.debug.assert(options.follow_symlinks and options.mode == .read_only);
        std.debug.assert(std.mem.eql(u8, path, "a/../resource"));
        const self = get(ctx);
        if (self.denied) return error.AccessDenied;
        self.offset = 0;
        self.opens += 1;
        return .{ .handle = undefined, .flags = .{ .nonblocking = false } };
    }

    fn stat(ctx: ?*anyopaque, _: Io.File) Io.File.StatError!Io.File.Stat {
        return metadata(get(ctx).opened_kind, get(ctx).size);
    }

    fn close(ctx: ?*anyopaque, files: []const Io.File) void {
        get(ctx).closes += files.len;
    }

    fn operate(ctx: ?*anyopaque, op: Io.Operation) Io.Cancelable!Io.Operation.Result {
        const self = get(ctx);
        if (self.fail_at == self.offset) return .{ .file_read_streaming = error.InputOutput };
        if (self.offset == self.contents.len) return .{ .file_read_streaming = error.EndOfStream };
        const dest = op.file_read_streaming.data[0];
        const n = @min(2, dest.len, self.contents.len - self.offset);
        @memcpy(dest[0..n], self.contents[self.offset..][0..n]);
        self.offset += n;
        return .{ .file_read_streaming = n };
    }
};

test "local background reads, inclusive limits, stale size, zero and u64 max" {
    var mock: MockFile = .{};
    var local = LocalFileSystem.init(mock.io());
    var fs = local.fileSystem();
    defer fs.deinit();
    for ([_]ReadLimit{ .unlimited, .{ .bytes = 3 }, .{ .bytes = std.math.maxInt(u64) } }) |limit| {
        const data = try fs.read(testing.allocator, "a/../resource", limit);
        defer testing.allocator.free(data);
        try testing.expectEqualStrings("abc", data);
    }
    try testing.expectError(error.FileTooLarge, fs.read(testing.allocator, "a/../resource", .{ .bytes = 2 }));
    try testing.expectEqual(3, mock.opens);
    mock.size = 0;
    mock.contents = "123456789";
    mock.fail_at = 5;
    try testing.expectError(error.FileTooLarge, fs.read(testing.allocator, "a/../resource", .{ .bytes = 4 }));
    try testing.expectEqual(5, mock.offset);
    try testing.expectError(error.FileTooLarge, fs.read(testing.allocator, "a/../resource", .{ .bytes = 0 }));
    try testing.expectEqual(1, mock.offset);
    mock.contents = "";
    const empty = try fs.read(testing.allocator, "a/../resource", .{ .bytes = 0 });
    defer testing.allocator.free(empty);
    try testing.expectEqual(0, empty.len);
    try testing.expectEqual(mock.opens, mock.closes);
}

test "strict host paths, regular file checks before opening, and specific I/O errors" {
    var mock: MockFile = .{};
    const local = LocalFileSystem.init(mock.io());
    for ([_]Io.File.Kind{ .directory, .named_pipe, .character_device, .block_device, .unix_domain_socket, .unknown }) |kind| {
        mock.kind = kind;
        try testing.expectError(error.InvalidInput, local.read(testing.allocator, "a/../resource", .{ .bytes = 0 }));
    }
    try testing.expectEqual(0, mock.opens);
    mock.kind = .file;
    try testing.expectError(error.InvalidInput, local.read(testing.allocator, "a/../resource\x00suffix", .unlimited));
    try testing.expectError(error.FileNotFound, local.read(testing.allocator, "", .unlimited));
    try testing.expectError(error.FileNotFound, local.read(testing.allocator, "resource", .unlimited));
    mock.denied = true;
    try testing.expectError(error.AccessDenied, local.read(testing.allocator, "a/../resource", .unlimited));
    mock.denied = false;
    mock.opened_kind = .directory;
    try testing.expectError(error.InvalidInput, local.read(testing.allocator, "a/../resource", .unlimited));
    mock.opened_kind = .file;
    mock.fail_at = 2;
    try testing.expectError(error.InputOutput, local.read(testing.allocator, "a/../resource", .unlimited));
    try testing.expectEqual(mock.opens, mock.closes);
}

test "custom provider errors remain final and owned clones retain the provider" {
    const Virtual = struct {
        drops: *usize,

        fn read(_: *@This(), _: Allocator, path: []const u8, limit: ReadLimit) ![]u8 {
            try testing.expectEqualStrings("../virtual", path);
            try testing.expect(limit.eql(.{ .bytes = 13 }));
            return error.VirtualReadDenied;
        }

        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
    };
    var drops: usize = 0;
    var fs = try FileSystem.initOwned(testing.allocator, Virtual{ .drops = &drops });
    var retained = fs.clone();
    fs.deinit();
    try testing.expectEqual(0, drops);
    try testing.expectError(error.VirtualReadDenied, retained.read(testing.allocator, "../virtual", .{ .bytes = 13 }));
    retained.deinit();
    try testing.expectEqual(1, drops);
}

test "randomized lengths never consume more than one byte past the limit" {
    var prng = std.Random.DefaultPrng.init(0x8033604e);
    const r = prng.random();
    var buf: [40000]u8 = undefined;
    r.bytes(&buf);
    for (0..256) |_| {
        const data = buf[0..r.uintAtMost(usize, buf.len)];
        const max = r.uintAtMost(usize, buf.len);
        var reader = Io.Reader.fixed(data);
        const result = readAtMost(testing.allocator, &reader, max, r.uintAtMost(usize, buf.len));
        if (data.len > max) {
            try testing.expectError(error.FileTooLarge, result);
            try testing.expectEqual(max + 1, reader.seek);
        } else {
            const bytes = try result;
            defer testing.allocator.free(bytes);
            try testing.expectEqualSlices(u8, data, bytes);
        }
    }
}

fn checkAllocations(allocator: Allocator) !void {
    var mock: MockFile = .{ .size = 1, .contents = "growing file" };
    defer std.debug.assert(mock.opens == mock.closes);
    var fs = try FileSystem.initOwned(allocator, LocalFileSystem.init(mock.io()));
    defer fs.deinit();
    const data = try fs.read(allocator, "a/../resource", .unlimited);
    defer allocator.free(data);
    try testing.expectEqualStrings(mock.contents, data);
}

test "allocation failures release paths, provider, file, and partial reads" {
    try testing.checkAllAllocationFailures(testing.allocator, checkAllocations, .{});
}

test "async virtual provider snapshots path and retains ownership until completion" {
    const Virtual = struct {
        fn read(_: *@This(), allocator: Allocator, name: []const u8, _: ReadLimit) ![]u8 {
            return allocator.dupe(u8, name);
        }
    };
    var fs = try FileSystem.initOwned(testing.allocator, Virtual{});
    var path = "virtual/name".*;
    var future = fs.readAsync(testing.io, testing.allocator, &path, .unlimited) catch |err| {
        fs.deinit();
        return err;
    };
    fs.deinit();
    @memset(&path, 0);
    const bytes = try future.await(testing.io);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("virtual/name", bytes);
}

test "local error diagnostics preserve path and inclusive byte count" {
    try testing.expectFmt("icon.svg exceeds the limit of 12 bytes", "{f}", .{ReadFailure{
        .path = "icon.svg",
        .limit = .{ .bytes = 12 },
        .kind = error.FileTooLarge,
    }});
    try testing.expectFmt("pipe is not a regular file", "{f}", .{ReadFailure{
        .path = "pipe",
        .limit = .unlimited,
        .kind = error.InvalidInput,
    }});
}
