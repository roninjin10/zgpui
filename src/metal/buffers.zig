//! Instance uploads and GPU completion ownership. Zig rewrite under Apache-2.0
//! of crates/gpui_renderer_metal/src/metal_renderer.rs in GPUI 8033604e.
const std = @import("std");
const m = @import("native.zig");
const a = @import("atlas.zig");
const g = @import("../geometry.zig");
const path = @import("../path.zig");
const Id = m.Id;
const Allocator = std.mem.Allocator;
const send = m.send;
const alignment = 256;
const initial_size = 2 * 1024 * 1024;
pub const max_buffer_size = 256 * 1024 * 1024;

pub const SurfaceBounds = struct {
    bounds: g.Bounds(g.ScaledPixels),
    content_mask: @import("../style.zig").ContentMask(g.ScaledPixels),
};

comptime {
    if (@sizeOf(SurfaceBounds) != 32 or @offsetOf(SurfaceBounds, "content_mask") != 16 or
        @sizeOf(m.Size) != 8 or @offsetOf(m.Size, "height") != 4) @compileError("Metal geometry ABI mismatch");
}

const Buffer = struct {
    handle: Id,
    contents: [*]u8,
    device: Id,
    generation: u64,
    size: usize,
    written: usize = 0,
    next: ?*Buffer = null,

    fn destroy(self: *Buffer, allocator: Allocator) void {
        m.release(self.handle);
        allocator.destroy(self);
    }

    fn publish(self: *Buffer) void {
        const Range = extern struct { location: usize = 0, length: usize };
        if (self.written != 0) send(void, self.handle, "didModifyRange:", .{Range{ .length = self.written }});
    }
};

fn grownSize(pool_size: usize, current: usize, required: usize) !usize {
    if (required > max_buffer_size) return error.InstanceTooLarge;
    const size = @min(max_buffer_size, @max(@max(pool_size, current) * 2, std.math.ceilPowerOfTwoAssert(usize, @max(1, required))));
    if (size <= current) return error.FrameTooLarge;
    return size;
}

/// Strong references are shared across renderers and submitted frames.
/// The allocator must be thread-safe and outlive all in-flight commands.
pub const InstanceBufferPool = struct {
    allocator: Allocator,
    refs: std.atomic.Value(usize) = .init(1),
    lock: m.Lock = .{},
    generation: u64 = 0,
    buffer_size: usize = initial_size,
    free: ?*Buffer = null,

    pub fn init(allocator: Allocator) !*InstanceBufferPool {
        const self = try allocator.create(InstanceBufferPool);
        self.* = .{ .allocator = allocator };
        return self;
    }

    pub fn retain(self: *InstanceBufferPool) *InstanceBufferPool {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn deinit(self: *InstanceBufferPool) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            self.clear();
            self.allocator.destroy(self);
        }
    }

    fn clear(self: *InstanceBufferPool) void {
        while (self.free) |buffer| {
            self.free = buffer.next;
            buffer.destroy(self.allocator);
        }
    }

    pub fn reset(self: *InstanceBufferPool, size: usize) !void {
        if (size == 0 or size > max_buffer_size) return error.InvalidBufferSize;
        self.lock.lock();
        defer self.lock.unlock();
        self.clear();
        self.generation +%= 1;
        self.buffer_size = size;
    }

    fn acquire(self: *InstanceBufferPool, device: Id, unified: bool, current: ?usize, required: usize) !*Buffer {
        self.lock.lock();
        defer self.lock.unlock();
        if (current) |old| {
            const size = try grownSize(self.buffer_size, old, required);
            if (size != self.buffer_size) {
                self.clear();
                self.buffer_size = size;
            }
        }
        var slot = &self.free;
        while (slot.*) |buffer| {
            if (buffer.device == device) {
                slot.* = buffer.next;
                buffer.next = null;
                buffer.written = 0;
                return buffer;
            }
            slot = &buffer.next;
        }
        const buffer = try self.allocator.create(Buffer);
        errdefer self.allocator.destroy(buffer);
        // Shared/write-combined or managed/default-cache.
        const options: usize = if (unified) 1 else 1 << 4;
        const handle = send(?Id, device, "newBufferWithLength:options:", .{ self.buffer_size, options }) orelse return error.BufferAllocationFailed;
        errdefer m.release(handle);
        const contents = send(?[*]u8, handle, "contents", .{}) orelse return error.UnmappedBuffer;
        buffer.* = .{ .device = device, .handle = handle, .contents = contents, .generation = self.generation, .size = self.buffer_size };
        return buffer;
    }

    fn recycle(self: *InstanceBufferPool, buffer: *Buffer) void {
        self.lock.lock();
        defer self.lock.unlock();
        if (buffer.size != self.buffer_size or buffer.generation != self.generation) return buffer.destroy(self.allocator);
        buffer.next = self.free;
        self.free = buffer;
    }
};

pub const Binding = struct {
    buffer: Id,
    offset: usize,

    pub inline fn eql(self: Binding, other: Binding) bool {
        return self.buffer == other.buffer and self.offset == other.offset;
    }

    pub fn vertex(self: Binding, encoder: Id, index: usize) void {
        send(void, encoder, "setVertexBuffer:offset:atIndex:", .{ self.buffer, self.offset, index });
    }
    pub fn fragment(self: Binding, encoder: Id, index: usize) void {
        send(void, encoder, "setFragmentBuffer:offset:atIndex:", .{ self.buffer, self.offset, index });
    }
    pub fn both(self: Binding, encoder: Id, index: usize) void {
        self.vertex(encoder, index);
        self.fragment(encoder, index);
    }
};

pub const Bindings = struct {
    quads: Binding,
    path_tiles: Binding,
    path_curves: Binding,
    path_paints: Binding,
    shadows: Binding,
    underlines: Binding,
    monochrome_sprites: Binding,
    polychrome_sprites: Binding,
    surfaces: Binding,
    native_views: Binding,
};

const Reservation = struct { binding: Binding, bytes: []u8 };

fn byteCount(stride: usize, count: usize) !usize {
    if (count > max_buffer_size / stride) return error.InstanceTooLarge;
    return stride * count;
}

/// Each reservation has one CPU writer. Earlier buffers are retained until
/// encoding finishes, then owned by Metal until the GPU stops using them.
pub const Writer = struct {
    pool: *InstanceBufferPool,
    unified: bool,
    current: ?*Buffer,

    pub fn init(pool: *InstanceBufferPool, device: Id, unified: bool) !Writer {
        return .{ .pool = pool, .unified = unified, .current = try pool.acquire(device, unified, null, 0) };
    }

    pub fn deinit(self: *Writer) void {
        while (self.current) |buffer| {
            self.current = buffer.next;
            buffer.destroy(self.pool.allocator);
        }
    }

    fn allocate(self: *Writer, stride: usize, count: usize) !Reservation {
        const length = try byteCount(stride, count);
        var buffer = self.current.?;
        var offset = std.mem.alignForward(usize, buffer.written, alignment);
        if (offset + length > buffer.size) {
            const next = try self.pool.acquire(buffer.device, self.unified, buffer.size, length);
            next.next = buffer;
            self.current = next;
            buffer = next;
            offset = 0;
        }
        buffer.written = offset + length;
        return .{ .binding = .{ .buffer = buffer.handle, .offset = offset }, .bytes = buffer.contents[offset..][0..length] };
    }

    inline fn emptyBinding(self: *const Writer) Binding {
        return .{ .buffer = self.current.?.handle, .offset = 0 };
    }

    fn write(self: *Writer, values: anytype, comptime stride: usize) !Binding {
        const Value = @TypeOf(values[0]);
        if (@sizeOf(Value) != stride or @alignOf(Value) > alignment) @compileError("Metal shader stride mismatch for " ++ @typeName(Value));
        if (values.len == 0) return self.emptyBinding();
        const reservation = try self.allocate(stride, values.len);
        @memcpy(reservation.bytes, std.mem.sliceAsBytes(values));
        return reservation.binding;
    }

    fn writeBounds(self: *Writer, values: anytype) !Binding {
        if (values.len == 0) return self.emptyBinding();
        const reservation = try self.allocate(@sizeOf(SurfaceBounds), values.len);
        const dest: [*]SurfaceBounds = @ptrCast(@alignCast(reservation.bytes.ptr));
        for (values, 0..) |value, i| dest[i] = .{ .bounds = value.bounds, .content_mask = value.content_mask };
        return reservation.binding;
    }

    pub fn writeInstances(self: *Writer, scene: anytype) !Bindings {
        var path_tiles = self.emptyBinding();
        var path_curves = self.emptyBinding();
        var path_paints = self.emptyBinding();
        if (scene.paths.items.len != 0) {
            const allocator = self.pool.allocator;
            const Paint = @TypeOf(scene.paths.items[0].paint);
            var paints: std.ArrayList(Paint) = .empty;
            defer paints.deinit(allocator);
            var curves: std.ArrayList(path.PathCurve) = .empty;
            defer curves.deinit(allocator);
            var tiles: std.ArrayList(path.PathTile) = .empty;
            defer tiles.deinit(allocator);
            _ = try byteCount(@sizeOf(Paint), scene.paths.items.len);
            try paints.ensureTotalCapacity(allocator, scene.paths.items.len);
            for (scene.paths.items) |item| try item.appendTo(allocator, &paints, &curves, &tiles);
            // A solid interior tile may reference zero curves. Its buffer binding
            // still has to point inside an allocation, even at a page boundary.
            if (tiles.items.len != 0 and curves.items.len == 0) try curves.append(allocator, .line(.{}, .{}));
            path_tiles = try self.write(tiles.items, 56);
            path_curves = try self.write(curves.items, 40);
            path_paints = try self.write(paints.items, 112);
        }
        return .{
            .quads = try self.write(scene.quads.items, 160),
            .path_tiles = path_tiles,
            .path_curves = path_curves,
            .path_paints = path_paints,
            .shadows = try self.write(scene.shadows.items, 112),
            .underlines = try self.write(scene.underlines.items, 64),
            .monochrome_sprites = try self.write(scene.monochrome_sprites.items, 112),
            .polychrome_sprites = try self.write(scene.polychrome_sprites.items, 96),
            .surfaces = try self.writeBounds(scene.surfaces.items),
            .native_views = try self.writeBounds(scene.native_views.items),
        };
    }

    fn finish(self: *Writer) *Buffer {
        const largest = self.current.?;
        if (!self.unified) {
            var it = self.current;
            while (it) |buffer| : (it = buffer.next) buffer.publish();
        }
        self.current = largest.next;
        largest.next = null;
        self.deinit();
        return largest;
    }
};

/// The command holds a copied stack block. There is exactly one invocation
/// per committed command, including failed commands. Cancellable frames own
/// resources directly until the last, infallible step before commit.
extern const _NSConcreteStackBlock: [32]?Id;
fn CompletionBlock(comptime Capture: type, comptime complete: fn (*Capture, Id) void) type {
    return extern struct {
        const Self = @This();
        const Descriptor = extern struct {
            reserved: usize = 0,
            size: usize = @sizeOf(Self),
            signature: [*:0]const u8 = "v16@?0@8",
        };
        const descriptor: Descriptor = .{};
        isa: *const [32]?Id = &_NSConcreteStackBlock,
        flags: u32 = 1 << 30, // BLOCK_HAS_SIGNATURE
        reserved: u32 = 0,
        invoke: *const fn (*const Self, Id) callconv(.c) void = callBlock,
        desc: *const Descriptor = &descriptor,
        capture: *Capture,

        fn callBlock(block: *const Self, command: Id) callconv(.c) void {
            complete(block.capture, command);
        }
    };
}

pub const Planes = std.ArrayList(Id);
pub fn releasePlanes(allocator: Allocator, planes: *Planes) void {
    for (planes.items) |plane| m.CFRelease(plane);
    planes.deinit(allocator);
}

const Resources = struct {
    pool: *InstanceBufferPool,
    buffer: *Buffer,
    guard: a.FrameGuard,
    planes: Planes,

    fn drop(self: *Resources) void {
        const pool = self.pool;
        self.guard.deinit();
        releasePlanes(pool.allocator, &self.planes);
        pool.recycle(self.buffer);
        pool.allocator.destroy(self);
        pool.deinit();
    }

    fn complete(self: *Resources, command: Id) void {
        if (send(usize, command, "status", .{}) == 5) {
            const autorelease = m.objc_autoreleasePoolPush();
            defer m.objc_autoreleasePoolPop(autorelease);
            const err = send(?Id, command, "error", .{});
            if (deviceRemoved(errorCode(err))) self.guard.markDeviceLost();
            m.logError("Metal command failed", err);
        }
        self.drop();
    }
};

fn errorCode(err: ?Id) ?isize {
    return send(isize, err orelse return null, "code", .{});
}

fn deviceRemoved(code: ?isize) bool {
    return code == 11 or code == 4; // DeviceRemoved or AccessRevoked
}

pub const CommandPhase = enum { pending, scheduled, completed };

fn phase(status: usize, code: ?isize) !CommandPhase {
    return switch (status) {
        3 => .scheduled,
        4 => .completed,
        5 => if (deviceRemoved(code)) error.DeviceLost else error.CommandBufferFailed,
        else => .pending,
    };
}

/// Both waitUntilScheduled and waitUntilCompleted can return after failure.
/// Only inspect the NSError when the command reports a terminal error.
pub fn commandPhase(command: Id) !CommandPhase {
    const status = send(usize, command, "status", .{});
    return phase(status, if (status == 5) errorCode(send(?Id, command, "error", .{})) else null);
}

test "Metal submission distinguishes scheduled and complete from failure or device loss" {
    const t = std.testing;
    try t.expectEqual(CommandPhase.pending, try phase(2, null));
    try t.expectEqual(CommandPhase.scheduled, try phase(3, null));
    try t.expectEqual(CommandPhase.completed, try phase(4, null));
    try t.expectError(error.DeviceLost, phase(5, 11));
    try t.expectError(error.DeviceLost, phase(5, 4));
    try t.expectError(error.CommandBufferFailed, phase(5, 8));
    try t.expectError(error.CommandBufferFailed, phase(5, null));
}

/// Move-only command. deinit cancels an uncommitted frame or releases the
/// caller's handle to a submitted frame without waiting for completion.
pub const Frame = struct {
    command: Id,
    resources: ?*Resources,

    pub fn init(command: Id, writer: *Writer, atlas: *a.MetalAtlas, planes: *Planes) !Frame {
        const pool = writer.pool;
        const resources = try pool.allocator.create(Resources);
        errdefer pool.allocator.destroy(resources);
        const guard = try atlas.beginFrame();
        resources.* = .{ .pool = pool.retain(), .buffer = writer.finish(), .guard = guard, .planes = planes.* };
        planes.* = .empty;
        return .{ .command = m.retain(command), .resources = resources };
    }

    pub fn deinit(self: *Frame) void {
        if (self.resources) |r| r.drop();
        m.release(self.command);
        self.* = undefined;
    }

    pub fn commit(self: *Frame) void {
        const block = CompletionBlock(Resources, Resources.complete){ .capture = self.resources.? };
        self.resources = null;
        send(void, self.command, "addCompletedHandler:", .{&block});
        send(void, self.command, "commit", .{});
    }

    pub fn completed(self: *const Frame) !bool {
        return try commandPhase(self.command) == .completed;
    }

    pub fn wait(self: *const Frame) !void {
        if (self.resources != null) return error.UncommittedFrame;
        send(void, self.command, "waitUntilCompleted", .{});
        if (!try self.completed()) return error.CommandBufferIncomplete;
    }

    pub fn gpuTime(self: *const Frame) ?std.Io.Duration {
        const start = send(f64, self.command, "GPUStartTime", .{});
        const end = send(f64, self.command, "GPUEndTime", .{});
        return duration(start, end);
    }
};

fn duration(start: f64, end: f64) ?std.Io.Duration {
    if (!(start > 0 and end >= start) or !std.math.isFinite(end) or end - start >= 1e19) return null;
    return .fromNanoseconds(@intFromFloat(@round((end - start) * std.time.ns_per_s)));
}

extern fn _Block_copy(*const anyopaque) ?Id;
extern fn _Block_release(Id) void;

test "Metal completion block survives an Apple Blocks runtime copy" {
    const Capture = struct {
        count: usize = 0,
        fn complete(self: *@This(), _: Id) void {
            self.count += 1;
        }
    };
    const Block = CompletionBlock(Capture, Capture.complete);
    var capture = Capture{};
    const copied = blk: {
        const block: Block = .{ .capture = &capture };
        break :blk _Block_copy(&block) orelse return error.OutOfMemory;
    };
    defer _Block_release(copied);
    const heap: *const Block = @ptrCast(@alignCast(copied));
    heap.invoke(heap, &capture);
    try std.testing.expectEqual(1, capture.count);
}

test "Metal buffer size and timing boundaries" {
    const t = std.testing;
    const pool = try InstanceBufferPool.init(t.allocator);
    defer pool.deinit();
    try t.expectError(error.InvalidBufferSize, pool.reset(0));
    try t.expectError(error.InvalidBufferSize, pool.reset(max_buffer_size + 1));
    try t.expectEqual(initial_size * 2, try grownSize(initial_size, initial_size, 16));
    try t.expectEqual(initial_size * 8, try grownSize(initial_size, initial_size, initial_size * 4 + 1));
    try t.expectEqual(max_buffer_size, try grownSize(initial_size, initial_size, max_buffer_size));
    try t.expectError(error.FrameTooLarge, grownSize(max_buffer_size, max_buffer_size, 8));
    try t.expectError(error.InstanceTooLarge, grownSize(initial_size, initial_size, max_buffer_size + 1));
    try t.expectError(error.InstanceTooLarge, byteCount(160, std.math.maxInt(usize)));
    try t.expect(duration(0, 2) == null and duration(2, 1) == null);
    try t.expectEqual(std.Io.Duration.fromMilliseconds(125), duration(1, 1.125).?);
}
