//! GPUI entity storage and handles. Zig rewrite under Apache-2.0 of
//! zed-industries/gpui crates/gpui/src/app/entity_map.rs at
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Integration
//!
//! * Keep an EntityMap.init(allocator, io) in App.entities. The allocator and
//!   Io must outlive every handle and support the threads using them. The App
//!   thread owns the values, leases, access sets and map. Distinct handles can
//!   be cloned, downgraded, upgraded and destroyed concurrently.
//! * Handles, slots, leases and returned collections have single ownership.
//!   Use clone for another owner, defer deinit for every strong AND weak
//!   handle, and transfer ownership with intoAny/downcast. reserve(T) returns
//!   a slot. insert(&slot, value) consumes both only on success. A public
//!   deinit(self: *T) is called when the stored T is destroyed.
//!   Strong clone and weak upgrade are fallible because tracking may allocate.
//!   A successful upgrade returns null if the entity has already been released.
//! * read returns a borrowed *const T valid until the next update or cleanup.
//!   Pair lease(&handle) with defer map.endLease(&lease), likewise for erased
//!   leases. tryRead and tryLease expose recoverable errors. During effect
//!   flushing, loop over takeDropped().items until empty, run release callbacks
//!   on each item.entity, then deinit the batch. Destructors may enqueue more.
//!   EntitySet results use the map allocator. Return them with restoreAccessed
//!   or deinit them. Keep refCountsDropHandle() through App teardown if other
//!   fields may retain handles past EntityMap.deinit.
//! * Context methods take a *const Entity(T) and callback. readEntity calls
//!   it with (*const T, *const App), updateEntity with (*T, *Context), and
//!   updateWindowEntity with (*T, *Window, *Context). Use invoke(callback,
//!   .{...}) for functions and stateful callbacks with a call method. Context
//!   supplies notify(). Weak updateIn uses withWindow(id, callback), which
//!   invokes callback with (*Window, *App) and returns its result or null.
//!   asMut needs direct *App (or borrowMut() returning it) with infallible
//!   startUpdate(), notify(id), finishUpdate(). Deinit the returned guard.
//! * Tests enable leak detection. In applications use initWithOptions and
//!   pass Options.fromEnviron(process_init.minimal.environ) or set the flags directly.
//!   GPUI_LEAK_DETECTION=1 tracks handles and LEAK_BACKTRACE=1 captures
//!   allocation stacks. This module has no dependency on the rest of GPUI.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

/// SlotMap's FFI encoding has a one-based index and an odd generation.
pub const EntityId = struct {
    raw: u64,

    pub fn fromU64(value: u64) EntityId {
        return .{ .raw = value | (@as(u64, 1) << 32) };
    }

    fn init(index: u32, generation: u32) EntityId {
        return .{ .raw = (@as(u64, generation) << 32) | index };
    }

    fn indexOf(self: EntityId) u32 {
        return @truncate(self.raw);
    }

    fn generationOf(self: EntityId) u32 {
        return @truncate(self.raw >> 32);
    }

    pub fn asU64(self: EntityId) u64 {
        return self.raw;
    }

    /// Zig has no NonZeroU64. Check the invariant even in release builds.
    pub fn asNonZeroU64(self: EntityId) u64 {
        if (self.raw == 0) @panic("zero entity id");
        return self.raw;
    }

    pub fn eql(self: EntityId, other: EntityId) bool {
        return self.raw == other.raw;
    }

    pub fn order(self: EntityId, other: EntityId) std.math.Order {
        const by_index = std.math.order(self.indexOf(), other.indexOf());
        return if (by_index == .eq) std.math.order(self.generationOf(), other.generationOf()) else by_index;
    }

    pub fn hash(self: EntityId) u64 {
        return std.hash.Wyhash.hash(0, std.mem.asBytes(&self.raw));
    }

    pub fn format(self: EntityId, writer: *Io.Writer) Io.Writer.Error!void {
        try writer.print("{d}", .{self.raw});
    }
};

/// Type identity is a per-type address. Names are for diagnostics only.
pub const TypeId = struct {
    token: *const u8,
    name: []const u8,

    pub fn of(comptime T: type) TypeId {
        const Token = struct {
            var byte: u8 = 0;
            const Value = T;
        };
        return .{ .token = &Token.byte, .name = @typeName(Token.Value) };
    }

    pub fn eql(self: TypeId, other: TypeId) bool {
        return self.token == other.token;
    }

    pub fn is(self: TypeId, comptime T: type) bool {
        return self.eql(of(T));
    }
};

pub const EntitySet = std.AutoHashMapUnmanaged(EntityId, void);
pub const HandleId = struct { id: u64 = 0 };

fn leakBacktrace(environ: std.process.Environ) bool {
    const a = std.heap.page_allocator;
    const value = environ.getAlloc(a, "LEAK_BACKTRACE") catch return false;
    defer a.free(value);
    return @import("env_flag.zig").enabled(value);
}

pub const Options = struct {
    leak_detection: bool = builtin.is_test,
    leak_backtrace: ?bool = null,
    /// Include absolute file paths and instruction addresses in reports.
    full_backtraces: bool = false,

    pub fn fromEnviron(environ: std.process.Environ) Options {
        return .{
            .leak_detection = builtin.is_test or environ.containsUnemptyConstant("GPUI_LEAK_DETECTION"),
            .leak_backtrace = leakBacktrace(environ),
        };
    }
};

/// The snapshot records live entities, so cloning a pre-existing handle
/// doesn't constitute a new leak.
pub const LeakDetectorSnapshot = struct {
    entity_ids: EntitySet = .empty,
    allocator: ?Allocator = null,

    pub fn deinit(self: *LeakDetectorSnapshot) void {
        if (self.allocator) |allocator| self.entity_ids.deinit(allocator);
        self.* = undefined;
    }
};

const Trace = struct {
    addresses: []usize,
    trace: std.debug.StackTrace,

    fn capture(allocator: Allocator, caller: usize) !Trace {
        var capacity: usize = 32;
        while (true) : (capacity *= 2) {
            const addresses = try allocator.alloc(usize, capacity);
            const trace = std.debug.captureCurrentStackTrace(.{ .first_address = caller }, addresses);
            if (trace.skipped == .none or trace.return_addresses.len < capacity)
                return .{ .addresses = addresses, .trace = trace };
            allocator.free(addresses);
        }
    }
};

/// Resolve symbols only when reporting an actual leak. Capture already starts
/// at the caller of created(), omitting the detector's own frames.
const BacktraceFormatter = struct {
    trace: std.debug.StackTrace,
    full: bool,

    fn displayPath(path: []const u8, cwd: []const u8) []const u8 {
        if (cwd.len == 0) return path;
        const suffix = std.mem.cutPrefix(u8, path, cwd) orelse return path;
        if (suffix.len == 0 or !Io.Dir.path.isSep(suffix[0])) return path;
        return suffix[1..];
    }

    pub fn format(self: BacktraceFormatter, writer: *Io.Writer) Io.Writer.Error!void {
        if (self.trace.return_addresses.len == 0) return writer.writeAll("  (stack trace unavailable)\n");
        const debug_info = std.debug.getSelfDebugInfo() catch
            return writer.print("{f}", .{std.debug.FormatStackTrace{ .stack_trace = self.trace }});
        const io = std.Options.debug_io;
        var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        const cwd = if (self.full) "" else path_buffer[0 .. std.process.currentPath(io, &path_buffer) catch 0];
        var arena = std.heap.ArenaAllocator.init(std.debug.getDebugInfoAllocator());
        defer arena.deinit();
        const allocator = arena.allocator();
        for (self.trace.return_addresses) |ret| {
            defer _ = arena.reset(.retain_capacity);
            const address = ret -| @as(usize, if (builtin.cpu.arch.isSPARC()) 0 else 1);
            var symbols: std.ArrayList(std.debug.Symbol) = .empty;
            debug_info.getSymbols(io, allocator, allocator, address, true, &symbols) catch {};
            if (symbols.items.len == 0) try writer.print("  0x{x}\n", .{address});
            for (symbols.items) |symbol| {
                if (symbol.source_location) |source| {
                    if (std.mem.eql(u8, Io.Dir.path.basename(source.file_name), "test_runner.zig")) return;
                }
                if (self.full) try writer.print("  0x{x}", .{address});
                try writer.print("  {s}", .{symbol.name orelse "???"});
                if (symbol.source_location) |source| {
                    try writer.print(" at {s}:{d}:{d}", .{ displayPath(source.file_name, cwd), source.line, source.column });
                }
                try writer.writeByte('\n');
            }
        }
        if (self.trace.skipped != .none) try writer.writeAll("  (incomplete stack trace)\n");
    }
};

const LeakDetector = struct {
    const Record = struct {
        id: EntityId,
        type_name: []const u8,
        trace: ?Trace,
    };

    next_handle_id: u64 = 0,
    handles: std.AutoHashMapUnmanaged(HandleId, Record) = .empty,
    capture_traces: bool,
    full_backtraces: bool,

    fn created(self: *LeakDetector, allocator: Allocator, id: EntityId, type_name: []const u8) !HandleId {
        const handle: HandleId = .{ .id = self.next_handle_id };
        if (handle.id == std.math.maxInt(u64)) @panic("exhausted entity handle ids");
        try self.handles.ensureUnusedCapacity(allocator, 1);
        const trace = if (self.capture_traces) try Trace.capture(allocator, @returnAddress()) else null;
        self.handles.putAssumeCapacityNoClobber(handle, .{ .id = id, .type_name = type_name, .trace = trace });
        self.next_handle_id += 1;
        return handle;
    }

    fn released(self: *LeakDetector, allocator: Allocator, id: EntityId, handle: HandleId) void {
        const entry = self.handles.fetchRemove(handle) orelse @panic("detected over-release of an entity handle");
        if (!entry.value.id.eql(id)) @panic("entity handle id mismatch");
        if (entry.value.trace) |trace| allocator.free(trace.addresses);
    }

    fn snapshot(self: *const LeakDetector, allocator: Allocator) !LeakDetectorSnapshot {
        var result: LeakDetectorSnapshot = .{ .allocator = allocator };
        errdefer result.deinit();
        var it = self.handles.valueIterator();
        while (it.next()) |record| try result.entity_ids.put(allocator, record.id, {});
        return result;
    }

    fn leaks(self: *const LeakDetector, baseline: ?*const LeakDetectorSnapshot, only: ?EntityId, report: bool) usize {
        var count: usize = 0;
        var it = self.handles.iterator();
        while (it.next()) |entry| {
            const record = entry.value_ptr;
            if (only) |id| if (!record.id.eql(id)) continue;
            if (baseline) |before| if (before.entity_ids.contains(record.id)) continue;
            count += 1;
            if (!report) continue;
            std.debug.print("Leaked handle {d} for entity {s} ({f})", .{ entry.key_ptr.id, record.type_name, record.id });
            if (record.trace) |trace| {
                std.debug.print("\n{f}", .{BacktraceFormatter{ .trace = trace.trace, .full = self.full_backtraces }});
            } else {
                std.debug.print(" (export LEAK_BACKTRACE to find allocation site)\n", .{});
            }
        }
        return count;
    }

    fn deinit(self: *LeakDetector, allocator: Allocator) void {
        if (self.leaks(null, null, true) != 0) @panic("Exited with leaked handles");
        self.handles.deinit(allocator);
    }
};

const RefSlot = struct {
    generation: u32 = 1,
    count: usize = 1,
    // The same link serves either the pending FIFO or the free list. A free
    // slot has an even generation and cannot match a valid EntityId.
    next: u32 = 0,
};

/// Shared lifetime metadata. One mutex makes upgrade-if-nonzero, final release,
/// queue linkage and leak registration a single transaction each. No value
/// destructor or application callback runs under this lock.
pub const EntityRefCounts = struct {
    allocator: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    // Both kinds of entity handle pin this allocation, like Weak<...> in Rust.
    // Only the map and explicit drop guards keep the slot table alive.
    pins: usize = 1,
    owners: usize = 1,
    slots: std.ArrayList(RefSlot) = .empty,
    first_free: u32 = 0,
    // Peek without the mutex between effects. Only publish or drain the
    // queue while locked. Zero is never a valid entity slot.
    dropped_head: std.atomic.Value(u32) = .init(0),
    dropped_tail: u32 = 0,
    detector: ?LeakDetector,

    fn lock(self: *EntityRefCounts) void {
        self.mutex.lockUncancelable(self.io);
    }

    fn unlock(self: *EntityRefCounts) void {
        self.mutex.unlock(self.io);
    }

    fn increment(count: *usize) void {
        if (count.* == std.math.maxInt(usize)) @panic("entity reference count overflow");
        count.* += 1;
    }

    fn pin(self: *EntityRefCounts) void {
        self.lock();
        defer self.unlock();
        increment(&self.pins);
    }

    fn unpinAndUnlock(self: *EntityRefCounts) void {
        self.pins -= 1;
        const last = self.pins == 0;
        self.unlock();
        if (last) self.allocator.destroy(self);
    }

    fn releaseOwner(self: *EntityRefCounts) void {
        self.lock();
        self.owners -= 1;
        if (self.owners == 0) {
            if (self.detector) |*detector| detector.deinit(self.allocator);
            self.slots.deinit(self.allocator);
        }
        self.unpinAndUnlock();
    }

    fn slotFor(self: *EntityRefCounts, id: EntityId) ?*RefSlot {
        const index = id.indexOf();
        if (self.owners == 0 or index == 0 or index > self.slots.items.len) return null;
        const slot = &self.slots.items[index - 1];
        if (slot.generation & 1 == 0 or slot.generation != id.generationOf()) return null;
        return slot;
    }

    inline fn makeHandle(self: *EntityRefCounts, id: EntityId, tid: TypeId, paired: bool) !AnyEntity {
        const handle_id = if (self.detector) |*detector|
            try detector.created(self.allocator, id, tid.name)
        else
            HandleId{ .id = 0 };
        std.debug.assert(!paired or self.detector == null);
        const pins: usize = if (paired) 2 else 1;
        self.pins = std.math.add(usize, self.pins, pins) catch @panic("entity reference count overflow");
        return .{ .entity_id = id, .entity_type = tid, .ref_counts = self, .handle_id = handle_id };
    }

    fn retain(self: *EntityRefCounts, id: EntityId, tid: TypeId, weak: bool) !?AnyEntity {
        self.lock();
        defer self.unlock();
        // Detached strong handles can still be copied after App shutdown.
        if (!weak and self.owners == 0) return try self.makeHandle(id, tid, false);
        const slot = self.slotFor(id) orelse return null;
        if (slot.count == 0) return null;
        const handle = try self.makeHandle(id, tid, false);
        increment(&slot.count);
        return handle;
    }

    fn release(self: *EntityRefCounts, id: EntityId, handle_id: HandleId) void {
        self.lock();
        defer self.unpinAndUnlock();
        if (self.owners == 0) return;
        const slot = self.slotFor(id) orelse @panic("detected over-release of an entity handle");
        if (slot.count == 0) @panic("detected over-release of an entity");
        if (self.detector) |*detector| detector.released(self.allocator, id, handle_id);
        slot.count -= 1;
        if (slot.count == 0) {
            // Final release is infallible, even with an exhausted allocator.
            if (self.dropped_tail == 0) {
                self.dropped_head.store(id.indexOf(), .release);
            } else {
                self.slots.items[self.dropped_tail - 1].next = id.indexOf();
            }
            self.dropped_tail = id.indexOf();
        }
    }
};

/// Extends the lifetime of the count table and defers the final leak check.
pub const RefCountsDropHandle = struct {
    counts: *EntityRefCounts,

    pub fn deinit(self: *RefCountsDropHandle) void {
        self.counts.releaseOwner();
        self.* = undefined;
    }
};

fn dropValue(comptime T: type, value: *T) void {
    if (comptime std.meta.hasFn(T, "deinit")) value.deinit();
}

/// An owning, type-erased box passed to release listeners and erased updates.
/// The address remains stable across map growth and lease moves.
pub const EntityValue = struct {
    ptr: ?*anyopaque,
    entity_type: TypeId,
    destroy: *const fn (Allocator, *anyopaque) void,

    pub fn init(allocator: Allocator, comptime T: type, value: T) !EntityValue {
        const box = try allocator.create(T);
        box.* = value;
        return .{
            .ptr = box,
            .entity_type = TypeId.of(T),
            .destroy = struct {
                fn destroy(a: Allocator, opaque_ptr: *anyopaque) void {
                    const typed: *T = @ptrCast(@alignCast(opaque_ptr));
                    dropValue(T, typed);
                    a.destroy(typed);
                }
            }.destroy,
        };
    }

    pub fn downcast(self: *EntityValue, comptime T: type) ?*T {
        if (!self.entity_type.is(T)) return null;
        return @ptrCast(@alignCast(self.ptr orelse return null));
    }

    pub fn downcastConst(self: *const EntityValue, comptime T: type) ?*const T {
        if (!self.entity_type.is(T)) return null;
        return @ptrCast(@alignCast(self.ptr orelse return null));
    }

    pub fn deinit(self: *EntityValue, allocator: Allocator) void {
        const ptr = self.ptr orelse return;
        self.ptr = null;
        self.destroy(allocator, ptr);
    }
};

pub const DroppedEntity = struct {
    id: EntityId,
    entity: EntityValue,
};

/// App also needs the identity of an abandoned reservation to retire
/// registrations. A null entity has no value to pass to a release callback.
pub const ReleasedSlot = struct {
    id: EntityId,
    entity: ?EntityValue,
};

/// Owns all remaining values. An individual value may be deinitialized early
/// after its release callbacks, before proceeding to the next item.
pub const DroppedEntities = struct {
    items: []DroppedEntity,
    allocator: Allocator,

    pub fn deinit(self: *DroppedEntities) void {
        for (self.items) |*item| item.entity.deinit(self.allocator);
        self.allocator.free(self.items);
        self.* = undefined;
    }
};

/// Consecutive slots, including slots drawn from the free list in reverse,
/// form a dense interval within a generation. Keep one such interval above
/// all sparse keys. Reserving the full capacity at insertion time keeps both
/// taking the public EntitySet and removing an interior key infallible.
const FrameAccesses = struct {
    sparse: EntitySet = .empty,
    sparse_ceiling: u64 = 0,
    first: u64 = 0,
    len: u32 = 0,

    pub fn count(self: *const FrameAccesses) u32 {
        return self.sparse.count() + self.len;
    }

    pub fn contains(self: *const FrameAccesses, id: EntityId) bool {
        return id.raw -% self.first < self.len or self.sparse.contains(id);
    }

    fn ensureUnusedCapacity(self: *FrameAccesses, a: Allocator, extra: u32) !void {
        const required = std.math.add(u32, self.len, extra) catch return error.OutOfMemory;
        if (required > self.sparse.available) try self.sparse.ensureUnusedCapacity(a, required);
    }

    fn materialize(self: *FrameAccesses) void {
        if (self.len == 0) return;
        for (0..self.len) |i| self.sparse.putAssumeCapacity(.{ .raw = self.first + i }, {});
        self.sparse_ceiling = self.first + (self.len - 1);
        self.len = 0;
    }

    fn putAssumeCapacity(self: *FrameAccesses, id: EntityId, _: void) void {
        if (id.raw > self.sparse_ceiling) {
            if (self.len == 0) {
                self.first = id.raw;
                self.len = 1;
                return;
            }
            const offset = id.raw -% self.first;
            if (offset < self.len) return;
            if (offset == self.len or id.raw +% 1 == self.first) {
                self.first = @min(self.first, id.raw);
                self.len += 1;
                return;
            }
            if (id.raw > self.first) {
                self.materialize();
                self.first = id.raw;
                self.len = 1;
                return;
            }
            self.sparse_ceiling = id.raw;
        }
        self.sparse.putAssumeCapacity(id, {});
    }

    /// Report only hash removals, since shrinking the interval makes no
    /// tombstones. A hole in the middle falls back to ordinary hash storage.
    fn removeSparseOrShrink(self: *FrameAccesses, id: EntityId) bool {
        const offset = id.raw -% self.first;
        if (offset < self.len) {
            if (offset == 0 or offset == self.len - 1) {
                self.first +%= @intFromBool(offset == 0);
                self.len -= 1;
                return false;
            }
            self.materialize();
        }
        if (!self.sparse.remove(id)) return false;
        if (self.sparse.count() == 0) self.sparse_ceiling = 0;
        return true;
    }
};

const AccessedEntities = struct {
    frame: FrameAccesses = .{},
    frame_removals: u32 = 0,
    frame_epoch: u64 = 1,
    scopes: std.ArrayList(EntitySet) = .empty,

    fn innermost(self: *AccessedEntities) *EntitySet {
        const scopes = self.scopes.items;
        if (scopes.len != 0) return &scopes[scopes.len - 1];
        self.frame.materialize();
        return &self.frame.sparse;
    }

    fn ensureUnusedCapacity(self: *AccessedEntities, a: Allocator, extra: u32) !void {
        if (self.scopes.items.len == 0) return self.frame.ensureUnusedCapacity(a, extra);
        try self.innermost().ensureUnusedCapacity(a, extra);
    }

    fn putAssumeCapacity(self: *AccessedEntities, id: EntityId) void {
        if (self.scopes.items.len == 0) return self.frame.putAssumeCapacity(id, {});
        self.innermost().putAssumeCapacity(id, {});
    }

    // Long-lived frames may create and drop many generations of entities.
    // A remove leaves a tombstone. Compact only after enough removals to
    // amortize a scan, and only after draining the last batch of the queue.
    fn compactFrame(self: *AccessedEntities) void {
        if (self.frame_removals < self.frame.sparse.capacity() / 4 or self.frame_removals == 0) return;
        self.frame_removals = 0;
        if (self.frame.sparse.count() == 0) {
            self.frame.sparse.clearRetainingCapacity();
        } else {
            self.frame.sparse.rehash(std.hash_map.AutoContext(EntityId){});
        }
    }

    fn clear(self: *AccessedEntities, allocator: Allocator) void {
        self.frame_removals = 0;
        for (self.scopes.items) |*scope| scope.deinit(allocator);
        self.scopes.clearRetainingCapacity();
        self.frame.sparse.clearRetainingCapacity();
        self.frame.sparse_ceiling = 0;
        self.frame.len = 0;
    }

    fn deinit(self: *AccessedEntities, allocator: Allocator) void {
        self.clear(allocator);
        self.scopes.deinit(allocator);
        self.frame.sparse.deinit(allocator);
    }
};

/// A reservation owns its initial strong handle until insertion or cancellation.
pub fn Slot(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const Value = T;
        handle: ?Entity(T),

        pub fn entityId(self: *const Self) EntityId {
            return self.handle.?.entityId();
        }

        pub fn clone(self: *const Self) !Entity(T) {
            return self.handle.?.clone();
        }

        pub fn downgrade(self: *const Self) WeakEntity(T) {
            return self.handle.?.downgrade();
        }

        pub fn deinit(self: *Self) void {
            if (self.handle) |*handle| handle.deinit();
            self.handle = null;
        }
    };
}

pub const Reservation = Slot;

/// A lease must be returned to the map, even when an update returns an error.
pub const LeaseInner = struct {
    id: EntityId,
    ref_counts: *EntityRefCounts,
    entity: ?EntityValue,

    pub fn deinit(self: *LeaseInner) void {
        if (self.entity != null) @panic("Leases must be ended with EntityMap.endLease or endLeaseErased");
    }
};

pub fn Lease(comptime T: type) type {
    return struct {
        const Self = @This();
        id: EntityId,
        inner: LeaseInner,

        pub fn get(self: *const Self) *const T {
            return self.inner.entity.?.downcastConst(T).?;
        }

        pub fn getMut(self: *Self) *T {
            return self.inner.entity.?.downcast(T).?;
        }

        pub fn deinit(self: *Self) void {
            self.inner.deinit();
        }
    };
}

const Entry = struct {
    id: EntityId,
    // Only a positive cache. Scope merges and restored frames can also
    // contain an ID we have not yet recorded through this entry.
    frame_epoch: u64 = 0,
    state: union(enum) { reserved, stored: EntityValue, leased, free } = .reserved,
};

pub const AccessError = Allocator.Error || error{
    WrongContext,
    EntityReleased,
    NotInserted,
    AlreadyLeased,
    TypeMismatch,
};

fn accessPanic(err: AccessError, operation: []const u8, type_name: []const u8) noreturn {
    switch (err) {
        error.WrongContext => @panic("used an entity with the wrong context"),
        error.AlreadyLeased, error.NotInserted, error.TypeMismatch, error.EntityReleased => std.debug.panic("cannot {s} {s} while it is already being updated", .{ operation, type_name }),
        error.OutOfMemory => @panic("out of memory recording entity access"),
    }
}

/// App-thread storage. Only the ref_counts table is shared with handles.
/// Read-only App access still records dependencies in accessed_entities.
pub const EntityMap = struct {
    allocator: Allocator,
    ref_counts: *EntityRefCounts,
    entities: std.ArrayList(Entry) = .empty,
    accessed_entities: *AccessedEntities,
    active_leases: usize = 0,

    pub fn init(allocator: Allocator, io: Io) !EntityMap {
        return initWithOptions(allocator, io, .{});
    }

    pub fn initWithOptions(allocator: Allocator, io: Io, options: Options) !EntityMap {
        const refs = try allocator.create(EntityRefCounts);
        errdefer allocator.destroy(refs);
        const accessed = try allocator.create(AccessedEntities);
        accessed.* = .{};
        refs.* = .{
            .allocator = allocator,
            .io = io,
            .detector = if (options.leak_detection) .{
                .capture_traces = options.leak_backtrace orelse
                    (builtin.is_test and leakBacktrace(testing.environ)),
                .full_backtraces = options.full_backtraces,
            } else null,
        };
        return .{ .allocator = allocator, .ref_counts = refs, .accessed_entities = accessed };
    }

    pub fn deinit(self: *EntityMap) void {
        if (self.active_leases != 0) @panic("Leases must be ended with EntityMap.endLease or endLeaseErased");
        // Destroy values first. They may own handles to one another or to
        // themselves, and their releases still need the count table.
        for (self.entities.items) |*entry| {
            if (entry.state == .stored) entry.state.stored.deinit(self.allocator);
        }
        self.entities.deinit(self.allocator);
        self.accessed_entities.deinit(self.allocator);
        self.allocator.destroy(self.accessed_entities);
        self.ref_counts.releaseOwner();
        self.* = undefined;
    }

    pub fn refCountsDropHandle(self: *const EntityMap) RefCountsDropHandle {
        const refs = self.ref_counts;
        refs.lock();
        defer refs.unlock();
        EntityRefCounts.increment(&refs.owners);
        EntityRefCounts.increment(&refs.pins);
        return .{ .counts = refs };
    }

    pub fn leakDetectorSnapshot(self: *const EntityMap) !LeakDetectorSnapshot {
        const refs = self.ref_counts;
        refs.lock();
        defer refs.unlock();
        if (refs.detector) |*detector| return detector.snapshot(self.allocator);
        return .{ .allocator = self.allocator };
    }

    /// Count live handles to entities absent from the snapshot.
    pub fn newLeakCount(self: *const EntityMap, snapshot: *const LeakDetectorSnapshot) usize {
        const refs = self.ref_counts;
        refs.lock();
        defer refs.unlock();
        if (refs.detector) |*detector| return detector.leaks(snapshot, null, false);
        return 0;
    }

    pub fn assertNoNewLeaks(self: *const EntityMap, snapshot: *const LeakDetectorSnapshot) void {
        const refs = self.ref_counts;
        refs.lock();
        defer refs.unlock();
        if (refs.detector) |*detector| {
            if (detector.leaks(snapshot, null, true) != 0) @panic("New entity leaks detected since snapshot");
        }
    }

    /// Reserve an identity before constructing its value. The generation
    /// changes only when a previously drained slot is reused.
    pub fn reserve(self: *EntityMap, comptime T: type) !Slot(T) {
        return self.reserveForCreation(T, null);
    }

    /// App.new and App.create need a second strong owner for the creation
    /// effect. Acquire both under the reservation lock when a clone cannot
    /// fail. With leak tracking the caller must clone inside its update so
    /// allocation failures and stack traces still follow the ordinary path.
    pub fn reserveForCreation(self: *EntityMap, comptime T: type, notification: ?*?Entity(T)) !Slot(T) {
        const refs = self.ref_counts;
        refs.lock();
        defer refs.unlock();
        const free = refs.first_free;
        const id = if (free != 0)
            EntityId.init(free, refs.slots.items[free - 1].generation +% 1)
        else blk: {
            if (refs.slots.items.len >= std.math.maxInt(u32) - 1) return error.EntityCapacityExceeded;
            try refs.slots.ensureUnusedCapacity(self.allocator, 1);
            try self.entities.ensureUnusedCapacity(self.allocator, 1);
            break :blk EntityId.init(@intCast(refs.slots.items.len + 1), 1);
        };

        // Do all fallible work before making the slot visible.
        const paired = notification != null and refs.detector == null;
        const handle = try refs.makeHandle(id, TypeId.of(T), paired);
        const initial = RefSlot{ .generation = id.generationOf(), .count = if (paired) 2 else 1 };
        if (notification) |out| out.* = if (paired) .{ .any_entity = handle } else null;
        if (free != 0) {
            const slot = &refs.slots.items[free - 1];
            refs.first_free = slot.next;
            slot.* = initial;
            self.entities.items[free - 1] = .{ .id = id };
        } else {
            refs.slots.appendAssumeCapacity(initial);
            self.entities.appendAssumeCapacity(.{ .id = id });
        }
        return .{ .handle = .{ .any_entity = handle } };
    }

    /// On error the caller retains ownership of both slot and value.
    pub fn insert(self: *EntityMap, slot: anytype, value: @TypeOf(slot.*).Value) !Entity(@TypeOf(slot.*).Value) {
        const T = @TypeOf(slot.*).Value;
        const handle = slot.handle orelse return error.SlotConsumed;
        const entry = try self.lookup(&handle.any_entity);
        if (entry.state != .reserved) return error.SlotConsumed;
        const accessed = self.accessed_entities;
        try accessed.ensureUnusedCapacity(self.allocator, 1);
        const box = try EntityValue.init(self.allocator, T, value);
        accessed.putAssumeCapacity(entry.id);
        if (accessed.scopes.items.len == 0) entry.frame_epoch = accessed.frame_epoch;
        entry.state = .{ .stored = box };
        slot.handle = null;
        return handle;
    }

    /// Convenience for callers that don't need the id during construction.
    pub fn create(self: *EntityMap, comptime T: type, value: T) !Entity(T) {
        var slot = try self.reserve(T);
        defer slot.deinit();
        return self.insert(&slot, value);
    }

    fn lookup(self: *const EntityMap, handle: *const AnyEntity) AccessError!*Entry {
        if (handle.ref_counts == null) return error.EntityReleased;
        if (handle.ref_counts != self.ref_counts) return error.WrongContext;
        const index = handle.entity_id.indexOf();
        if (index == 0 or index > self.entities.items.len) return error.EntityReleased;
        const entry = &self.entities.items[index - 1];
        if (!entry.id.eql(handle.entity_id) or entry.state == .free) return error.EntityReleased;
        return entry;
    }

    fn recordAccess(self: *const EntityMap, entry: *Entry) !void {
        const accessed = self.accessed_entities;
        if (accessed.scopes.items.len != 0) return accessed.innermost().put(self.allocator, entry.id, {});
        const frame = &accessed.frame;
        // A scope merge or restore can have supplied this key even if its
        // per-entry cache is cold. Reading an existing key never requires growth.
        if (frame.len < frame.sparse.available or !frame.contains(entry.id)) {
            try frame.ensureUnusedCapacity(self.allocator, 1);
            frame.putAssumeCapacity(entry.id, {});
        }
        entry.frame_epoch = accessed.frame_epoch;
    }

    fn access(self: *const EntityMap, handle: *const AnyEntity) AccessError!*Entry {
        const entry = try self.lookup(handle);
        const accessed = self.accessed_entities;
        if (accessed.scopes.items.len != 0 or entry.frame_epoch != accessed.frame_epoch)
            try self.recordAccess(entry);
        switch (entry.state) {
            .leased => return error.AlreadyLeased,
            .reserved => return error.NotInserted,
            .free => unreachable,
            .stored => |*box| if (!box.entity_type.eql(handle.entity_type)) return error.TypeMismatch,
        }
        return entry;
    }

    pub fn tryRead(self: *const EntityMap, handle: anytype) AccessError!*const @TypeOf(handle.*).Value {
        const entry = try self.access(&handle.any_entity);
        return entry.state.stored.downcastConst(@TypeOf(handle.*).Value) orelse error.TypeMismatch;
    }

    pub fn read(self: *const EntityMap, handle: anytype) *const @TypeOf(handle.*).Value {
        return self.tryRead(handle) catch |err| accessPanic(err, "read", @typeName(@TypeOf(handle.*).Value));
    }

    pub fn tryLease(self: *EntityMap, handle: anytype) AccessError!Lease(@TypeOf(handle.*).Value) {
        if (!handle.any_entity.entity_type.is(@TypeOf(handle.*).Value)) return error.TypeMismatch;
        return .{ .id = handle.entityId(), .inner = try self.tryLeaseErased(&handle.any_entity) };
    }

    pub fn lease(self: *EntityMap, handle: anytype) Lease(@TypeOf(handle.*).Value) {
        return self.tryLease(handle) catch |err| accessPanic(err, "update", @typeName(@TypeOf(handle.*).Value));
    }

    pub fn endLease(self: *EntityMap, active: anytype) void {
        self.endLeaseErased(active.id, &active.inner);
    }

    pub fn tryLeaseErased(self: *EntityMap, handle: *const AnyEntity) AccessError!LeaseInner {
        const entry = try self.access(handle);
        const box = entry.state.stored;
        entry.state = .leased;
        self.active_leases += 1;
        return .{ .id = entry.id, .ref_counts = self.ref_counts, .entity = box };
    }

    pub fn leaseErased(self: *EntityMap, handle: *const AnyEntity, entity_type: []const u8) LeaseInner {
        return self.tryLeaseErased(handle) catch |err| accessPanic(err, "update", entity_type);
    }

    pub fn endLeaseErased(self: *EntityMap, id: EntityId, active: *LeaseInner) void {
        if (self.ref_counts != active.ref_counts or !id.eql(active.id)) @panic("lease returned to wrong entity");
        const box = active.entity orelse @panic("lease already ended");
        const entry = &self.entities.items[id.indexOf() - 1];
        if (!entry.id.eql(id) or entry.state != .leased) @panic("invalid entity lease");
        entry.state = .{ .stored = box };
        active.entity = null;
        self.active_leases -= 1;
    }

    /// Record the dependencies of a reused draw. Pending releases still
    /// exist in the slot table. Drained ids, including old generations, do not.
    pub fn extendAccessed(self: *EntityMap, ids: anytype) !void {
        const set = self.accessed_entities;
        const refs = self.ref_counts;
        refs.lock();
        defer refs.unlock();
        if (comptime @TypeOf(ids) == EntitySet or @TypeOf(ids) == *EntitySet or @TypeOf(ids) == *const EntitySet) {
            try set.ensureUnusedCapacity(self.allocator, ids.count());
            var it = ids.keyIterator();
            while (it.next()) |id| {
                if (refs.slotFor(id.*) != null) set.putAssumeCapacity(id.*);
            }
        } else {
            const slice: []const EntityId = ids;
            try set.ensureUnusedCapacity(self.allocator, std.math.cast(u32, slice.len) orelse return error.OutOfMemory);
            for (slice) |id| {
                if (refs.slotFor(id) != null) set.putAssumeCapacity(id);
            }
        }
    }

    fn invalidateFrameCache(self: *EntityMap) void {
        const accessed = self.accessed_entities;
        accessed.frame_epoch +%= 1;
        if (accessed.frame_epoch == 0) {
            for (self.entities.items) |*entry| entry.frame_epoch = 0;
            accessed.frame_epoch = 1;
        }
    }

    pub fn clearAccessed(self: *EntityMap) void {
        self.invalidateFrameCache();
        self.accessed_entities.clear(self.allocator);
    }

    pub fn pushAccessScope(self: *EntityMap) !void {
        try self.accessed_entities.scopes.append(self.allocator, .empty);
    }

    /// The returned set belongs to the caller. On OOM the scope stays open.
    pub fn popAccessScope(self: *EntityMap) !EntitySet {
        const accessed = self.accessed_entities;
        const scopes = accessed.scopes.items;
        if (scopes.len == 0) {
            if (builtin.mode.runtimeSafety()) @panic("popped an access scope that wasn't pushed");
            return .empty;
        }
        const child = &scopes[scopes.len - 1];
        if (scopes.len == 1) {
            try self.mergeAccesses(&accessed.frame, child);
        } else {
            try self.mergeAccesses(&scopes[scopes.len - 2], child);
        }
        return accessed.scopes.pop().?;
    }

    fn mergeAccesses(self: *EntityMap, parent: anytype, child: *const EntitySet) !void {
        try parent.ensureUnusedCapacity(self.allocator, child.count());
        var it = child.keyIterator();
        while (it.next()) |id| parent.putAssumeCapacity(id.*, {});
    }

    pub fn takeAccessed(self: *EntityMap) EntitySet {
        if (builtin.mode.runtimeSafety() and self.accessed_entities.scopes.items.len != 0)
            @panic("access scope left open");
        self.accessed_entities.frame.materialize();
        const result = self.accessed_entities.frame.sparse;
        self.invalidateFrameCache();
        self.accessed_entities.frame = .{};
        self.accessed_entities.frame_removals = 0;
        return result;
    }

    /// Consumes a set from takeAccessed, replacing any intervening frame.
    pub fn restoreAccessed(self: *EntityMap, entities: EntitySet) void {
        self.invalidateFrameCache();
        self.accessed_entities.frame.sparse.deinit(self.allocator);
        // A restored set may contain arbitrary IDs, including IDs from
        // generations that are not live in the map.
        self.accessed_entities.frame = .{
            .sparse = entities,
            .sparse_ceiling = if (entities.count() == 0) 0 else std.math.maxInt(u64),
        };
        self.accessed_entities.frame_removals = 0;
    }

    /// Drain final releases in FIFO order. Reservations never inserted are
    /// reclaimed silently. Nothing is removed if allocation fails or a
    /// pending value is still leased.
    pub fn takeDropped(self: *EntityMap) !DroppedEntities {
        const refs = self.ref_counts;
        refs.lock();
        defer refs.unlock();
        var len: usize = 0;
        var index = refs.dropped_head.load(.monotonic);
        while (index != 0) : (index = refs.slots.items[index - 1].next) {
            switch (self.entities.items[index - 1].state) {
                .stored => len += 1,
                .leased => return error.ActiveLease,
                .reserved => {},
                .free => unreachable,
            }
        }
        const items = try self.allocator.alloc(DroppedEntity, len);
        const drained = self.drainLocked(items);
        std.debug.assert(drained.len == len);
        return .{ .items = drained, .allocator = self.allocator };
    }

    /// Drain a bounded prefix without allocating, including during teardown.
    /// All returned values transfer to the caller. Release the lock before
    /// invoking destructors, which can queue more entities for the next batch.
    pub fn takeDroppedInto(self: *EntityMap, storage: []DroppedEntity) ![]DroppedEntity {
        return self.drainPrefix(storage);
    }

    /// Acquire the same publication as drainPrefix without entering the
    /// release callback loop or reserving its stack batch on an empty queue.
    pub inline fn hasReleased(self: *const EntityMap) bool {
        return self.ref_counts.dropped_head.load(.acquire) != 0;
    }

    /// Unlike takeDroppedInto, include a record for every expired reservation.
    /// Callers must release captured user state only after this returns.
    pub fn takeReleasedInto(self: *EntityMap, storage: []ReleasedSlot) ![]ReleasedSlot {
        return self.drainPrefix(storage);
    }

    fn drainPrefix(self: *EntityMap, storage: anytype) !@TypeOf(storage) {
        std.debug.assert(storage.len != 0);
        const refs = self.ref_counts;
        if (!self.hasReleased()) return storage[0..0];
        refs.lock();
        defer refs.unlock();
        var index = refs.dropped_head.load(.monotonic);
        var count: usize = 0;
        while (index != 0 and count < storage.len) : (index = refs.slots.items[index - 1].next) {
            switch (self.entities.items[index - 1].state) {
                .stored => count += 1,
                .leased => return error.ActiveLease,
                .reserved => if (@TypeOf(storage) == []ReleasedSlot) {
                    count += 1;
                },
                .free => unreachable,
            }
        }
        return self.drainLocked(storage);
    }

    fn drainLocked(self: *EntityMap, items: anytype) @TypeOf(items) {
        const reservations = @TypeOf(items) == []ReleasedSlot;
        const refs = self.ref_counts;
        var written: usize = 0;
        var head = refs.dropped_head.load(.monotonic);
        while (head != 0) {
            const index = head;
            if (written == items.len and (reservations or self.entities.items[index - 1].state != .reserved)) break;
            const slot = &refs.slots.items[index - 1];
            const entry = &self.entities.items[index - 1];
            std.debug.assert(slot.count == 0 and slot.generation == entry.id.generationOf());
            head = slot.next;
            slot.generation +%= 1;
            slot.next = refs.first_free;
            refs.first_free = index;
            if (self.accessed_entities.frame.removeSparseOrShrink(entry.id)) self.accessed_entities.frame_removals +|= 1;
            for (self.accessed_entities.scopes.items) |*scope| _ = scope.remove(entry.id);
            if (entry.state == .stored) {
                items[written] = .{ .id = entry.id, .entity = entry.state.stored };
                written += 1;
            } else if (reservations) {
                items[written] = .{ .id = entry.id, .entity = null };
                written += 1;
            }
            entry.state = .free;
        }
        refs.dropped_head.store(head, .release);
        if (head == 0) {
            refs.dropped_tail = 0;
            self.accessed_entities.compactFrame();
        }
        return items[0..written];
    }
};

/// Strong handle with runtime type information. Identity, ordering and hashing
/// use only the entity id, even for handles from distinct applications.
pub const AnyEntity = struct {
    entity_id: EntityId,
    entity_type: TypeId,
    ref_counts: ?*EntityRefCounts,
    handle_id: HandleId,

    pub fn entityId(self: *const AnyEntity) EntityId {
        return self.entity_id;
    }

    pub fn entityType(self: *const AnyEntity) TypeId {
        return self.entity_type;
    }

    pub fn clone(self: *const AnyEntity) !AnyEntity {
        const refs = self.ref_counts orelse @panic("cloned a released entity handle");
        return (try refs.retain(self.entity_id, self.entity_type, false)) orelse
            @panic("detected over-release of an entity");
    }

    pub fn downgrade(self: *const AnyEntity) AnyWeakEntity {
        const refs = self.ref_counts orelse @panic("downgraded a released entity handle");
        refs.pin();
        return .{ .entity_id = self.entity_id, .entity_type = self.entity_type, .ref_counts = refs };
    }

    /// On type mismatch the erased handle remains owned by the caller.
    pub fn downcast(self: *AnyEntity, comptime T: type) error{TypeMismatch}!Entity(T) {
        if (!self.entity_type.is(T)) return error.TypeMismatch;
        return .{ .any_entity = self.take() };
    }

    fn take(self: *AnyEntity) AnyEntity {
        if (self.ref_counts == null) @panic("moved a released entity handle");
        const result = self.*;
        self.ref_counts = null;
        return result;
    }

    pub fn deinit(self: *AnyEntity) void {
        const refs = self.ref_counts orelse return;
        self.ref_counts = null;
        refs.release(self.entity_id, self.handle_id);
    }

    pub fn hash(self: *const AnyEntity) u64 {
        return self.entity_id.hash();
    }

    pub fn eql(self: *const AnyEntity, other: anytype) bool {
        return self.entity_id.eql(other.entityId());
    }

    pub fn order(self: *const AnyEntity, other: anytype) std.math.Order {
        return self.entity_id.order(other.entityId());
    }

    pub fn format(self: AnyEntity, writer: *Io.Writer) Io.Writer.Error!void {
        try writer.print("AnyEntity {{ entity_id = {f} }}", .{self.entity_id});
    }
};

pub const ReleaseState = enum { alive, pending_cleanup, released };
// There are 63 usable bits in an id. Skip the generation's fixed low
// bit so descending ids stay distinct even across a 32-bit index wrap.
var next_invalid_id: std.atomic.Value(u64) = .init(std.math.maxInt(u63));

/// Weak handles own only a pin on the shared control block. Their upgrades
/// cannot resurrect an entity, including in the interval before takeDropped.
pub const AnyWeakEntity = struct {
    entity_id: EntityId,
    entity_type: TypeId,
    ref_counts: ?*EntityRefCounts,

    pub fn newInvalid() AnyWeakEntity {
        const serial = next_invalid_id.fetchSub(1, .seq_cst);
        if (serial == 0) @panic("exhausted invalid entity ids");
        const id = EntityId.init(@truncate(serial), @truncate((serial >> 32) * 2 + 1));
        return .{ .entity_id = id, .entity_type = TypeId.of(void), .ref_counts = null };
    }

    pub fn entityId(self: *const AnyWeakEntity) EntityId {
        return self.entity_id;
    }

    pub fn entityType(self: *const AnyWeakEntity) TypeId {
        return self.entity_type;
    }

    pub fn clone(self: *const AnyWeakEntity) AnyWeakEntity {
        if (self.ref_counts) |refs| refs.pin();
        return self.*;
    }

    pub fn deinit(self: *AnyWeakEntity) void {
        const refs = self.ref_counts orelse return;
        self.ref_counts = null;
        refs.lock();
        refs.unpinAndUnlock();
    }

    pub fn releaseState(self: *const AnyWeakEntity) ReleaseState {
        const refs = self.ref_counts orelse return .released;
        refs.lock();
        defer refs.unlock();
        const slot = refs.slotFor(self.entity_id) orelse return .released;
        return if (slot.count == 0) .pending_cleanup else .alive;
    }

    pub fn isUpgradable(self: *const AnyWeakEntity) bool {
        return self.releaseState() == .alive;
    }

    pub fn upgrade(self: *const AnyWeakEntity) !?AnyEntity {
        const refs = self.ref_counts orelse return null;
        return refs.retain(self.entity_id, self.entity_type, true);
    }

    /// Both live handles and unflushed final releases fail this check.
    pub fn assertReleased(self: *const AnyWeakEntity) void {
        const refs = self.ref_counts orelse return;
        refs.lock();
        defer refs.unlock();
        if (refs.slotFor(self.entity_id) == null) return;
        if (refs.detector) |*detector| {
            if (detector.leaks(null, self.entity_id, true) != 0)
                std.debug.panic("Handles for {s} leaked", .{self.entity_type.name});
        }
        @panic("entity is still alive, or its resources are retained until the end of the effect cycle. Enable GPUI_LEAK_DETECTION=1 to list its live handles.");
    }

    pub fn hash(self: *const AnyWeakEntity) u64 {
        return self.entity_id.hash();
    }

    pub fn eql(self: *const AnyWeakEntity, other: anytype) bool {
        return self.entity_id.eql(other.entityId());
    }

    pub fn order(self: *const AnyWeakEntity, other: anytype) std.math.Order {
        return self.entity_id.order(other.entityId());
    }

    pub fn format(self: AnyWeakEntity, writer: *Io.Writer) Io.Writer.Error!void {
        try writer.print("AnyWeakEntity {{ entity_id = {f}, entity_type = {s} }}", .{ self.entity_id, self.entity_type.name });
    }
};

fn CallbackType(comptime F: type) type {
    return if (@typeInfo(F) == .pointer) @typeInfo(F).pointer.child else F;
}

/// Context adapters can accept function pointers and stateful callbacks.
pub fn invoke(callback: anytype, args: anytype) if (std.meta.hasFn(CallbackType(@TypeOf(callback)), "call"))
    @TypeOf(@call(.auto, CallbackType(@TypeOf(callback)).call, .{callback} ++ args))
else
    @TypeOf(@call(.auto, callback, args)) {
    const C = CallbackType(@TypeOf(callback));
    if (comptime std.meta.hasFn(C, "call")) return @call(.auto, C.call, .{callback} ++ args);
    return @call(.auto, callback, args);
}

fn WriteAction(comptime T: type) type {
    return struct {
        value: T,
        consumed: bool = false,

        pub fn call(self: *@This(), target: *T, cx: anytype) @TypeOf(cx.notify()) {
            if (self.consumed) @panic("write callback invoked twice");
            self.consumed = true;
            dropValue(T, target);
            target.* = self.value;
            return cx.notify();
        }
    };
}

fn directApp(cx: anytype) if (std.meta.hasMethod(@TypeOf(cx), "borrowMut")) @TypeOf(cx.borrowMut()) else @TypeOf(cx) {
    if (comptime std.meta.hasMethod(@TypeOf(cx), "borrowMut")) return cx.borrowMut();
    return cx;
}

/// A mutable App borrow that notifies observers when explicitly released.
pub fn GpuiBorrow(comptime T: type, comptime App: type) type {
    return struct {
        const Self = @This();
        app: *App,
        active: Lease(T),

        pub fn get(self: *const Self) *const T {
            return self.active.get();
        }

        pub fn getMut(self: *Self) *T {
            return self.active.getMut();
        }

        pub fn deinit(self: *Self) void {
            self.app.notify(self.active.id);
            self.app.entities.endLease(&self.active);
            self.app.finishUpdate();
            self.* = undefined;
        }
    };
}

/// A strongly typed owning handle. A Zig assignment alone does not clone it.
pub fn Entity(comptime T: type) type {
    return struct {
        pub const Value = T;
        const Self = @This();
        any_entity: AnyEntity,

        pub fn entityId(self: *const Self) EntityId {
            return self.any_entity.entityId();
        }

        pub fn entityType(self: *const Self) TypeId {
            return self.any_entity.entityType();
        }

        pub fn clone(self: *const Self) !Self {
            return .{ .any_entity = try self.any_entity.clone() };
        }

        pub fn downgrade(self: *const Self) WeakEntity(T) {
            return .{ .any_entity = self.any_entity.downgrade() };
        }

        pub fn intoAny(self: *Self) AnyEntity {
            return self.any_entity.take();
        }

        pub fn deinit(self: *Self) void {
            self.any_entity.deinit();
        }

        pub fn read(self: *const Self, app: anytype) *const T {
            return app.entities.read(self);
        }

        pub fn readWith(self: *const Self, cx: anytype, callback: anytype) @TypeOf(cx.readEntity(self, callback)) {
            return cx.readEntity(self, callback);
        }

        pub fn update(self: *const Self, cx: anytype, callback: anytype) @TypeOf(cx.updateEntity(self, callback)) {
            return cx.updateEntity(self, callback);
        }

        pub fn updateIn(self: *const Self, cx: anytype, callback: anytype) @TypeOf(cx.updateWindowEntity(self, callback)) {
            return cx.updateWindowEntity(self, callback);
        }

        /// Consumes value, including when the context fails before calling
        /// the update. Replaces the old value and notifies exactly once.
        pub fn write(self: *const Self, cx: anytype, value: T) @TypeOf(cx.updateEntity(self, @as(*WriteAction(T), undefined))) {
            var action: WriteAction(T) = .{ .value = value };
            defer if (!action.consumed) dropValue(T, &action.value);
            return self.update(cx, &action);
        }

        pub fn asMut(self: *const Self, cx: anytype) AccessError!GpuiBorrow(T, @TypeOf(directApp(cx).*)) {
            const app = directApp(cx);
            app.startUpdate();
            errdefer app.finishUpdate();
            return .{ .app = app, .active = try app.entities.tryLease(self) };
        }

        pub fn hash(self: *const Self) u64 {
            return self.any_entity.hash();
        }

        pub fn eql(self: *const Self, other: anytype) bool {
            return self.any_entity.eql(other);
        }

        pub fn order(self: *const Self, other: anytype) std.math.Order {
            return self.any_entity.order(other);
        }

        pub fn format(self: Self, writer: *Io.Writer) Io.Writer.Error!void {
            try writer.print("Entity {{ entity_id = {f}, entity_type = {s} }}", .{ self.entityId(), @typeName(T) });
        }
    };
}

fn WeakResult(comptime R: type) type {
    const Errors = Allocator.Error || error{EntityReleased};
    return switch (@typeInfo(R)) {
        .error_union => |info| (Errors || info.error_set)!info.payload,
        else => Errors!R,
    };
}

// Generic function bodies have to remain comptime-known while the window
// and handle are runtime values. Bind the function in a zero-sized adapter.
fn BoundWindowFunction(comptime callback: anytype) type {
    return struct {
        pub fn call(_: @This(), value: anytype, window: anytype, cx: anytype) @TypeOf(callback(value, window, cx)) {
            return callback(value, window, cx);
        }
    };
}

fn windowCallback(callback: anytype) if (@typeInfo(@TypeOf(callback)) == .@"fn") BoundWindowFunction(callback) else @TypeOf(callback) {
    if (comptime @typeInfo(@TypeOf(callback)) == .@"fn") return .{};
    return callback;
}

fn WindowAction(comptime T: type, comptime F: type) type {
    return struct {
        handle: *const Entity(T),
        callback: F,

        fn Update(comptime WindowPtr: type) type {
            return struct {
                callback: F,
                window: WindowPtr,

                pub fn call(self: @This(), value: *T, cx: anytype) @TypeOf(invoke(self.callback, .{ value, self.window, cx })) {
                    return invoke(self.callback, .{ value, self.window, cx });
                }
            };
        }

        pub fn call(self: @This(), window: anytype, app: anytype) @TypeOf(app.updateEntity(self.handle, @as(Update(@TypeOf(window)), undefined))) {
            return self.handle.update(app, Update(@TypeOf(window)){ .callback = self.callback, .window = window });
        }
    };
}

fn WindowResult(comptime T: type, comptime C: type, comptime F: type) type {
    const cx: C = undefined;
    const R = @TypeOf(cx.withWindow(@as(EntityId, undefined), @as(WindowAction(T, F), undefined)));
    const result = @typeInfo(WeakResult(@typeInfo(R).optional.child)).error_union;
    return (result.error_set || error{NoCurrentWindow})!result.payload;
}

/// A typed non-retaining handle. Callback operations hold a temporary strong
/// reference until the callback (including its error path) returns.
pub fn WeakEntity(comptime T: type) type {
    return struct {
        pub const Value = T;
        const Self = @This();
        any_entity: AnyWeakEntity,

        pub fn newInvalid() Self {
            return .{ .any_entity = AnyWeakEntity.newInvalid() };
        }

        pub fn entityId(self: *const Self) EntityId {
            return self.any_entity.entityId();
        }

        pub fn entityType(self: *const Self) TypeId {
            return self.any_entity.entityType();
        }

        pub fn clone(self: *const Self) Self {
            return .{ .any_entity = self.any_entity.clone() };
        }

        pub fn deinit(self: *Self) void {
            self.any_entity.deinit();
        }

        pub fn intoAny(self: *Self) AnyWeakEntity {
            const result = self.any_entity;
            self.any_entity.ref_counts = null;
            return result;
        }

        pub fn releaseState(self: *const Self) ReleaseState {
            return self.any_entity.releaseState();
        }

        pub fn isUpgradable(self: *const Self) bool {
            return self.any_entity.isUpgradable();
        }

        pub fn upgrade(self: *const Self) !?Entity(T) {
            return .{ .any_entity = (try self.any_entity.upgrade()) orelse return null };
        }

        pub fn assertReleased(self: *const Self) void {
            self.any_entity.assertReleased();
        }

        pub fn update(self: *const Self, cx: anytype, callback: anytype) WeakResult(@TypeOf(cx.updateEntity(@as(*const Entity(T), undefined), callback))) {
            var handle = (try self.upgrade()) orelse return error.EntityReleased;
            defer handle.deinit();
            return handle.update(cx, callback);
        }

        pub fn updateIn(self: *const Self, cx: anytype, callback: anytype) WindowResult(T, @TypeOf(cx), @TypeOf(windowCallback(callback))) {
            var handle = (try self.upgrade()) orelse return error.EntityReleased;
            defer handle.deinit();
            const bound = windowCallback(callback);
            const action: WindowAction(T, @TypeOf(bound)) = .{ .handle = &handle, .callback = bound };
            return cx.withWindow(handle.entityId(), action) orelse error.NoCurrentWindow;
        }

        pub fn readWith(self: *const Self, cx: anytype, callback: anytype) WeakResult(@TypeOf(cx.readEntity(@as(*const Entity(T), undefined), callback))) {
            var handle = (try self.upgrade()) orelse return error.EntityReleased;
            defer handle.deinit();
            return handle.readWith(cx, callback);
        }

        pub fn hash(self: *const Self) u64 {
            return self.any_entity.hash();
        }

        pub fn eql(self: *const Self, other: anytype) bool {
            return self.any_entity.eql(other);
        }

        pub fn order(self: *const Self, other: anytype) std.math.Order {
            return self.any_entity.order(other);
        }

        pub fn format(self: Self, writer: *Io.Writer) Io.Writer.Error!void {
            try writer.print("WeakEntity {{ entity_id = {f}, entity_type = {s} }}", .{ self.entityId(), @typeName(T) });
        }
    };
}

const TestEntity = struct { i: i32 };

test "accessed entity scopes" {
    const a = testing.allocator;
    var map = try EntityMap.init(a, testing.io);
    defer map.deinit();
    var first = try map.create(TestEntity, .{ .i = 1 });
    defer first.deinit();
    var second = try map.create(TestEntity, .{ .i = 2 });
    defer second.deinit();
    map.clearAccessed();

    _ = map.read(&first);
    try map.pushAccessScope();
    _ = map.read(&first);
    try map.pushAccessScope();
    _ = map.read(&second);
    var inner = try map.popAccessScope();
    defer inner.deinit(a);
    var outer = try map.popAccessScope();
    defer outer.deinit(a);
    var frame = map.takeAccessed();
    defer frame.deinit(a);

    try testing.expectEqual(1, inner.count());
    try testing.expect(inner.contains(second.entityId()));
    for ([_]EntitySet{ outer, frame }) |set| {
        try testing.expectEqual(2, set.count());
        try testing.expect(set.contains(first.entityId()));
        try testing.expect(set.contains(second.entityId()));
    }

    second.deinit();
    var dropped = try map.takeDropped();
    defer dropped.deinit();
    try map.extendAccessed(&outer);
    var reused = map.takeAccessed();
    defer reused.deinit(a);
    try testing.expectEqual(1, reused.count());
    try testing.expect(reused.contains(first.entityId()));
}

test "entity map slot assignment before cleanup" {
    var map = try EntityMap.init(testing.allocator, testing.io);
    defer map.deinit();
    var first = try map.create(TestEntity, .{ .i = 1 });
    const first_id = first.entityId();
    first.deinit();
    var second = try map.create(TestEntity, .{ .i = 2 });
    const second_id = second.entityId();
    second.deinit();
    try testing.expect(first_id.indexOf() != second_id.indexOf());

    var dropped = try map.takeDropped();
    defer dropped.deinit();
    try testing.expectEqual(2, dropped.items.len);
    try testing.expectEqual(first_id, dropped.items[0].id);
    try testing.expectEqual(second_id, dropped.items[1].id);
    try testing.expectEqual(1, dropped.items[0].entity.downcast(TestEntity).?.i);
    try testing.expectEqual(2, dropped.items[1].entity.downcast(TestEntity).?.i);
}

test "entity map weak upgrade before cleanup" {
    var map = try EntityMap.init(testing.allocator, testing.io);
    defer map.deinit();
    var handle = try map.create(TestEntity, .{ .i = 1 });
    var weak = handle.downgrade();
    defer weak.deinit();
    try testing.expectEqual(.alive, weak.releaseState());
    handle.deinit();
    try testing.expect(!weak.isUpgradable());
    try testing.expect(try weak.upgrade() == null);
    try testing.expectEqual(.pending_cleanup, weak.releaseState());
    var dropped = try map.takeDropped();
    defer dropped.deinit();
    try testing.expectEqual(1, dropped.items.len);
    try testing.expectEqual(1, dropped.items[0].entity.downcast(TestEntity).?.i);
    weak.assertReleased();

    var replacement = try map.create(i32, 3);
    defer replacement.deinit();
    try testing.expectEqual(weak.entityId().indexOf(), replacement.entityId().indexOf());
    try testing.expectEqual(3, replacement.entityId().generationOf());
    try testing.expect(try weak.upgrade() == null);
    weak.assertReleased();
    map.clearAccessed();
    try map.extendAccessed(&.{ weak.entityId(), replacement.entityId() });
    var frame = map.takeAccessed();
    defer frame.deinit(testing.allocator);
    try testing.expectEqual(1, frame.count());
    try testing.expect(frame.contains(replacement.entityId()));
}

test "leak detector snapshot no leaks" {
    var map = try EntityMap.init(testing.allocator, testing.io);
    defer map.deinit();
    var existing = try map.create(TestEntity, .{ .i = 1 });
    defer existing.deinit();
    var snapshot = try map.leakDetectorSnapshot();
    defer snapshot.deinit();
    var temporary = try map.create(TestEntity, .{ .i = 2 });
    temporary.deinit();
    var clone = try existing.clone();
    defer clone.deinit();
    map.assertNoNewLeaks(&snapshot);
}

test "leak detector snapshot detects new leak and records each handle" {
    var map = try EntityMap.initWithOptions(testing.allocator, testing.io, .{ .leak_backtrace = true });
    defer map.deinit();
    var existing = try map.create(TestEntity, .{ .i = 1 });
    defer existing.deinit();
    var snapshot = try map.leakDetectorSnapshot();
    defer snapshot.deinit();
    var leaked = try map.create(TestEntity, .{ .i = 2 });
    defer leaked.deinit();
    // Exercise the exact detector predicate used by assertNoNewLeaks without
    // terminating Zig's test process on the intentional leak.
    try testing.expectEqual(1, map.newLeakCount(&snapshot));
    var weak = leaked.downgrade();
    defer weak.deinit();
    var copy = try leaked.clone();
    defer copy.deinit();
    var upgraded = (try weak.upgrade()).?;
    defer upgraded.deinit();
    try testing.expectEqual(3, map.newLeakCount(&snapshot));
    try testing.expect(copy.any_entity.handle_id.id != upgraded.any_entity.handle_id.id);
    const record = map.ref_counts.detector.?.handles.get(upgraded.any_entity.handle_id).?;
    try testing.expectEqualStrings(@typeName(TestEntity), record.type_name);
    try testing.expect(record.trace != null);
    leaked.deinit();
    copy.deinit();
    upgraded.deinit();
    map.assertNoNewLeaks(&snapshot);
    try testing.expectEqual(.pending_cleanup, weak.releaseState());
}

test "reservation cancellation, clones during construction and wrong contexts" {
    var map = try EntityMap.init(testing.allocator, testing.io);
    defer map.deinit();
    var other = try EntityMap.init(testing.allocator, testing.io);
    defer other.deinit();
    var slot: Reservation(TestEntity) = try map.reserve(TestEntity);
    defer slot.deinit();
    var clone = try slot.clone();
    defer clone.deinit();
    var weak = slot.downgrade();
    defer weak.deinit();
    try testing.expect(weak.isUpgradable());
    try testing.expectEqual(slot.entityId(), clone.entityId());
    try testing.expectError(error.NotInserted, map.tryRead(&clone));
    try testing.expectError(error.NotInserted, map.tryLease(&clone));
    try testing.expectError(error.WrongContext, other.insert(&slot, .{ .i = 3 }));
    var handle = try map.insert(&slot, .{ .i = 4 });
    defer handle.deinit();
    try testing.expectError(error.SlotConsumed, map.insert(&slot, .{ .i = 5 }));
    try testing.expectEqual(4, map.read(&clone).i);
    var foreign = try other.create(TestEntity, .{ .i = 8 });
    defer foreign.deinit();
    try testing.expect(handle.eql(&foreign));
    try testing.expectError(error.WrongContext, other.tryRead(&handle));
    try testing.expectError(error.WrongContext, other.tryLeaseErased(&handle.any_entity));

    var abandoned = try map.reserve(u32);
    var abandoned_weak = abandoned.downgrade();
    defer abandoned_weak.deinit();
    abandoned.deinit();
    var dropped = try map.takeDropped();
    defer dropped.deinit();
    try testing.expectEqual(0, dropped.items.len);
    abandoned_weak.assertReleased();
}

test "typed and erased leases are exclusive and survive growth and error returns" {
    var map = try EntityMap.init(testing.allocator, testing.io);
    defer map.deinit();
    var handle = try map.create(TestEntity, .{ .i = 1 });
    defer handle.deinit();
    const ptr = map.read(&handle);
    var active = map.lease(&handle);
    defer active.deinit();
    try testing.expectEqual(1, active.get().i);
    try testing.expectError(error.AlreadyLeased, map.tryRead(&handle));
    try testing.expectError(error.AlreadyLeased, map.tryLease(&handle));
    try testing.expectError(error.AlreadyLeased, map.tryLeaseErased(&handle.any_entity));
    for (0..100) |i| {
        var other = try map.create(usize, i);
        other.deinit();
    }
    active.getMut().i += 1;
    map.endLease(&active);
    try testing.expect(ptr == map.read(&handle));
    try testing.expectEqual(2, map.read(&handle).i);

    var erased = map.leaseErased(&handle.any_entity, @typeName(TestEntity));
    defer erased.deinit();
    try testing.expect(erased.entity.?.downcast(i32) == null);
    erased.entity.?.downcast(TestEntity).?.i = 42;
    handle.deinit();
    try testing.expectError(error.ActiveLease, map.takeDropped());
    map.endLeaseErased(erased.id, &erased);
    var dropped = try map.takeDropped();
    defer dropped.deinit();
    try testing.expectEqual(101, dropped.items.len);
    try testing.expectEqual(42, dropped.items[100].entity.downcastConst(TestEntity).?.i);
}

test "dropping prunes frame and all open scopes, restore and clear discard previous state" {
    const a = testing.allocator;
    var map = try EntityMap.init(a, testing.io);
    defer map.deinit();
    var first = try map.create(u32, 7);
    defer first.deinit();
    var second = try map.create(u32, 8);
    defer second.deinit();
    const both = map.takeAccessed();
    _ = map.read(&second);
    map.restoreAccessed(both);
    try map.pushAccessScope();
    try map.extendAccessed(&.{ first.entityId(), first.entityId(), second.entityId() });
    try map.pushAccessScope();
    var active = map.lease(&second);
    map.endLease(&active);
    const id = second.entityId();
    second.deinit();
    try map.extendAccessed(&.{id});
    try testing.expect(map.accessed_entities.innermost().contains(id));
    var dropped = try map.takeDropped();
    defer dropped.deinit();
    try testing.expect(!map.accessed_entities.frame.contains(id));
    for (map.accessed_entities.scopes.items) |scope| try testing.expect(!scope.contains(id));
    var inner = try map.popAccessScope();
    defer inner.deinit(a);
    try testing.expectEqual(0, inner.count());
    var outer = try map.popAccessScope();
    defer outer.deinit(a);
    try testing.expectEqual(1, outer.count());
    try testing.expect(outer.contains(first.entityId()));
    try map.pushAccessScope();
    _ = map.read(&first);
    map.clearAccessed();
    var empty = map.takeAccessed();
    defer empty.deinit(a);
    try testing.expectEqual(0, empty.count());
}

test "id encoding, ordering, type erasure, equality, hashing and diagnostics" {
    const a = testing.allocator;
    var map = try EntityMap.init(a, testing.io);
    defer map.deinit();
    var handle = try map.create(TestEntity, .{ .i = 11 });
    defer handle.deinit();
    const id = handle.entityId();
    try testing.expectEqual(@as(u64, 0x100000001), id.asU64());
    try testing.expectEqual(id, EntityId.fromU64(id.asNonZeroU64()));
    try testing.expectEqual(id, EntityId.fromU64(1));
    try testing.expectEqual(.lt, id.order(EntityId.init(1, 3)));
    try testing.expectEqual(.lt, EntityId.init(1, 3).order(EntityId.init(2, 1)));
    try testing.expect(handle.entityType().is(TestEntity));
    var weak = handle.downgrade();
    defer weak.deinit();
    var weak_copy = weak.clone();
    defer weak_copy.deinit();
    var any_weak = weak_copy.intoAny();
    defer any_weak.deinit();
    try testing.expect(any_weak.entityType().eql(weak.entityType()));
    try testing.expect(weak.eql(&handle) and handle.eql(&weak));
    try testing.expectEqual(handle.hash(), weak.hash());
    try testing.expectEqual(.eq, weak.order(&handle));
    try testing.expectEqual(.eq, handle.order(&weak));
    var erased = handle.intoAny();
    defer erased.deinit();
    try testing.expectError(error.TypeMismatch, erased.downcast(i32));
    try testing.expect(erased.entityType().is(TestEntity));
    try testing.expect(any_weak.isUpgradable() and any_weak.eql(&erased));
    try testing.expectEqual(erased.hash(), any_weak.hash());
    try testing.expectEqual(.eq, erased.order(&any_weak));
    try testing.expectEqual(.eq, any_weak.order(&erased));
    var typed = try erased.downcast(TestEntity);
    defer typed.deinit();
    var upgraded = (try any_weak.upgrade()).?;
    defer upgraded.deinit();
    try testing.expect(upgraded.eql(&typed));
    try testing.expectEqual(11, map.read(&typed).i);
    const label = try std.fmt.allocPrint(a, "{f} {f} {f} {f} {f}", .{ id, typed, upgraded, weak, any_weak });
    defer a.free(label);
    try testing.expect(std.mem.startsWith(u8, label, "4294967297 Entity"));
    try testing.expect(std.mem.find(u8, label, @typeName(TestEntity)) != null);

    var invalid = AnyWeakEntity.newInvalid();
    defer invalid.deinit();
    var invalid_typed = WeakEntity(TestEntity).newInvalid();
    defer invalid_typed.deinit();
    try testing.expect(!invalid.eql(&invalid_typed));
    try testing.expect(!invalid.isUpgradable());
    try testing.expect(try invalid_typed.upgrade() == null);
    invalid.assertReleased();
    invalid_typed.assertReleased();
}

test "drop guard extends counts across shutdown and detached handles are safe" {
    var map = try EntityMap.init(testing.allocator, testing.io);
    var guard = map.refCountsDropHandle();
    var handle = try map.create(void, {});
    var weak = handle.downgrade();
    defer weak.deinit();
    _ = map.read(&handle);
    map.deinit();
    var after_shutdown = (try weak.upgrade()).?;
    handle.deinit();
    after_shutdown.deinit();
    try testing.expectEqual(.pending_cleanup, weak.releaseState());
    guard.deinit();
    weak.assertReleased();
    try testing.expect(try weak.upgrade() == null);

    var untracked = try EntityMap.initWithOptions(testing.allocator, testing.io, .{ .leak_detection = false });
    var snapshot = try untracked.leakDetectorSnapshot();
    defer snapshot.deinit();
    var detached = try untracked.create(i32, 5);
    defer detached.deinit();
    var detached_weak = detached.downgrade();
    defer detached_weak.deinit();
    untracked.assertNoNewLeaks(&snapshot);
    untracked.deinit();
    var copy = try detached.clone();
    defer copy.deinit();
    try testing.expect(copy.eql(&detached));
    try testing.expect(!detached_weak.isUpgradable());
    try testing.expect(try detached_weak.upgrade() == null);
}

const TestResource = struct {
    value: i32,
    drops: *usize,

    pub fn deinit(self: *TestResource) void {
        self.drops.* += 1;
    }
};

test "release observers see values before destruction, destructors can enqueue another batch" {
    const Owner = struct {
        child: Entity(TestResource),

        pub fn deinit(self: *@This()) void {
            self.child.deinit();
        }
    };
    var drops: usize = 0;
    var map = try EntityMap.init(testing.allocator, testing.io);
    defer map.deinit();
    var child = try map.create(TestResource, .{ .value = 8, .drops = &drops });
    defer child.deinit();
    var owner = try map.create(Owner, .{ .child = try child.clone() });
    var weak = child.downgrade();
    defer weak.deinit();
    child.deinit();
    owner.deinit();
    var batch = try map.takeDropped();
    try testing.expectEqual(1, batch.items.len);
    try testing.expect(weak.isUpgradable());
    try testing.expect(batch.items[0].entity.downcast(Owner).?.child.eql(&weak));
    batch.deinit();
    try testing.expectEqual(.pending_cleanup, weak.releaseState());
    var next = try map.takeDropped();
    try testing.expectEqual(0, drops);
    try testing.expectEqual(8, next.items[0].entity.downcast(TestResource).?.value);
    next.items[0].entity.deinit(testing.allocator);
    next.deinit();
    try testing.expectEqual(1, drops);
    weak.assertReleased();
}

test "map shutdown breaks strong reference cycles before checking for leaked handles" {
    const Node = struct {
        next: ?Entity(@This()) = null,
        drops: *usize,

        pub fn deinit(self: *@This()) void {
            if (self.next) |*next| next.deinit();
            self.drops.* += 1;
        }
    };
    var drops: usize = 0;
    var map = try EntityMap.init(testing.allocator, testing.io);
    var before = try map.leakDetectorSnapshot();
    defer before.deinit();
    var a = try map.create(Node, .{ .drops = &drops });
    var b = try map.create(Node, .{ .drops = &drops });
    var la = map.lease(&a);
    la.getMut().next = try b.clone();
    map.endLease(&la);
    var lb = map.lease(&b);
    lb.getMut().next = try a.clone();
    map.endLease(&lb);
    a.deinit();
    b.deinit();
    try testing.expectEqual(2, map.newLeakCount(&before));
    map.deinit();
    try testing.expectEqual(2, drops);
}

const TestWindow = struct { delta: i32 = 10 };

const TestApp = struct {
    entities: EntityMap,
    window: TestWindow = .{},
    current_window: ?EntityId = null,
    depth: usize = 0,
    notified: ?EntityId = null,
    notified_while_leased: bool = false,
    notify_count: usize = 0,

    const Context = struct {
        app: *TestApp,
        id: EntityId,

        pub fn notify(self: *Context) void {
            self.app.notify(self.id);
        }
    };

    pub fn startUpdate(self: *TestApp) void {
        self.depth += 1;
    }

    pub fn finishUpdate(self: *TestApp) void {
        self.depth -= 1;
    }

    pub fn notify(self: *TestApp, id: EntityId) void {
        self.notified = id;
        self.notified_while_leased = self.entities.active_leases > 0;
        self.notify_count += 1;
    }

    pub fn readEntity(self: *const TestApp, handle: anytype, callback: anytype) @TypeOf(invoke(callback, .{ handle.read(self), self })) {
        return invoke(callback, .{ handle.read(self), self });
    }

    pub fn updateEntity(self: *TestApp, handle: anytype, callback: anytype) @TypeOf(invoke(callback, .{ @as(*@TypeOf(handle.*).Value, undefined), @as(*Context, undefined) })) {
        self.startUpdate();
        defer self.finishUpdate();
        var active = self.entities.lease(handle);
        defer self.entities.endLease(&active);
        var cx: Context = .{ .app = self, .id = handle.entityId() };
        return invoke(callback, .{ active.getMut(), &cx });
    }

    pub fn updateWindowEntity(self: *TestApp, handle: anytype, callback: anytype) error{WindowClosed}!i32 {
        if (self.current_window == null) return error.WindowClosed;
        var active = self.entities.lease(handle);
        defer self.entities.endLease(&active);
        var cx: Context = .{ .app = self, .id = handle.entityId() };
        return invoke(callback, .{ active.getMut(), &self.window, &cx });
    }

    pub fn withWindow(self: *TestApp, id: EntityId, callback: anytype) ?@TypeOf(invoke(callback, .{ &self.window, self })) {
        if (self.current_window == null or !id.eql(self.current_window.?)) return null;
        return invoke(callback, .{ &self.window, self });
    }
};

const TestCallbacks = struct {
    fn read(resource: *const TestResource, _: *const TestApp) i32 {
        return resource.value;
    }

    fn increment(resource: *TestResource, _: *TestApp.Context) i32 {
        resource.value += 1;
        return resource.value;
    }

    fn fail(_: *TestResource, _: *TestApp.Context) error{UpdateFailed}!void {
        return error.UpdateFailed;
    }

    fn window(resource: *TestResource, win: *TestWindow, _: *TestApp.Context) i32 {
        resource.value += win.delta;
        return resource.value;
    }
};

test "App and Context integration, writes, scoped borrows, updates and weak window lookup" {
    var drops: usize = 0;
    var app: TestApp = .{ .entities = try EntityMap.init(testing.allocator, testing.io) };
    defer app.entities.deinit();
    var handle = try app.entities.create(TestResource, .{ .value = 5, .drops = &drops });
    defer handle.deinit();
    var weak = handle.downgrade();
    defer weak.deinit();
    try testing.expectEqual(5, handle.read(&app).value);
    try testing.expectEqual(5, handle.readWith(&app, TestCallbacks.read));
    try testing.expectEqual(6, handle.update(&app, TestCallbacks.increment));
    try testing.expectEqual(6, try weak.readWith(&app, TestCallbacks.read));
    try testing.expectEqual(7, try weak.update(&app, TestCallbacks.increment));
    try testing.expectError(error.UpdateFailed, weak.update(&app, TestCallbacks.fail));
    try testing.expectEqual(0, app.entities.active_leases);
    try testing.expectError(error.WindowClosed, handle.updateIn(&app, TestCallbacks.window));
    try testing.expectError(error.NoCurrentWindow, weak.updateIn(&app, TestCallbacks.window));
    app.current_window = handle.entityId();
    try testing.expectEqual(17, try handle.updateIn(&app, TestCallbacks.window));
    try testing.expectEqual(27, try weak.updateIn(&app, TestCallbacks.window));

    handle.write(&app, .{ .value = 42, .drops = &drops });
    try testing.expectEqual(1, drops);
    try testing.expectEqual(1, app.notify_count);
    const Wrapper = struct {
        app: *TestApp,

        pub fn borrowMut(self: *@This()) *TestApp {
            return self.app;
        }
    };
    var wrapper: Wrapper = .{ .app = &app };
    var guard = try handle.asMut(&wrapper);
    try testing.expectEqual(42, guard.get().value);
    guard.getMut().value *= 2;
    try testing.expectError(error.AlreadyLeased, handle.asMut(&app));
    try testing.expectEqual(1, app.depth);
    guard.deinit();
    try testing.expectEqual(0, app.depth);
    try testing.expectEqual(2, app.notify_count);
    try testing.expectEqual(handle.entityId(), app.notified.?);
    try testing.expect(app.notified_while_leased);
    try testing.expectEqual(84, handle.read(&app).value);

    handle.deinit();
    try testing.expectError(error.EntityReleased, weak.readWith(&app, TestCallbacks.read));
    try testing.expectError(error.EntityReleased, weak.update(&app, TestCallbacks.increment));
    try testing.expectError(error.EntityReleased, weak.updateIn(&app, TestCallbacks.window));
    var dropped = try app.entities.takeDropped();
    dropped.deinit();
    try testing.expectEqual(2, drops);
}

fn allocationScenario(a: Allocator) !void {
    var map = try EntityMap.initWithOptions(a, testing.io, .{ .leak_backtrace = true });
    defer map.deinit();
    var first = try map.reserve(TestEntity);
    defer first.deinit();
    var weak = first.downgrade();
    defer weak.deinit();
    var handle = try map.insert(&first, .{ .i = 9 });
    defer handle.deinit();
    var sibling = try handle.clone();
    defer sibling.deinit();
    var upgraded = (try weak.upgrade()).?;
    defer upgraded.deinit();
    var snapshot = try map.leakDetectorSnapshot();
    defer snapshot.deinit();

    const frame = map.takeAccessed();
    defer map.restoreAccessed(frame);
    try map.pushAccessScope();
    _ = try map.tryRead(&handle);
    try map.pushAccessScope();
    var active = try map.tryLease(&sibling);
    map.endLease(&active);
    var child = try map.popAccessScope();
    defer child.deinit(a);
    var parent = try map.popAccessScope();
    defer parent.deinit(a);
    try map.extendAccessed(parent);
    map.assertNoNewLeaks(&snapshot);

    handle.deinit();
    sibling.deinit();
    upgraded.deinit();
    var dropped = try map.takeDropped();
    defer dropped.deinit();
    weak.assertReleased();
    var recycled = try map.reserve(u32);
    recycled.deinit();
}

test "all allocation failure points unwind without leaks, stranded leases or double drops" {
    try testing.checkAllAllocationFailures(testing.allocator, allocationScenario, .{});
}

test "failed insert, failed strong acquisition and failed cleanup are retryable" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const a = failing.allocator();
    var map = try EntityMap.initWithOptions(a, testing.io, .{ .leak_backtrace = true });
    defer map.deinit();
    var slot = try map.reserve(TestResource);
    defer slot.deinit();
    var weak = slot.downgrade();
    defer weak.deinit();
    var drops: usize = 0;
    const value: TestResource = .{ .drops = &drops, .value = 9 };
    try map.accessed_entities.frame.ensureUnusedCapacity(a, 1);
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, map.insert(&slot, value));
    try testing.expectEqual(0, drops);
    try testing.expectEqual(0, map.accessed_entities.frame.count());
    try testing.expectError(error.OutOfMemory, slot.clone());
    try testing.expectError(error.OutOfMemory, weak.upgrade());
    try testing.expectEqual(1, map.ref_counts.slots.items[0].count);
    failing.fail_index = std.math.maxInt(usize);
    var handle = try map.insert(&slot, value);
    const id = handle.entityId();
    failing.fail_index = failing.alloc_index;
    handle.deinit();
    try testing.expectError(error.OutOfMemory, map.takeDropped());
    try testing.expectEqual(.pending_cleanup, weak.releaseState());
    try testing.expect(map.accessed_entities.frame.contains(id));
    try testing.expect(try weak.upgrade() == null);
    failing.fail_index = std.math.maxInt(usize);
    var dropped = try map.takeDropped();
    try testing.expectEqual(1, dropped.items.len);
    try testing.expectEqual(id, dropped.items[0].id);
    dropped.deinit();
    try testing.expectEqual(1, drops);
    weak.assertReleased();
}

test "failed scope merge retains the inner scope for retry" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const a = failing.allocator();
    var map = try EntityMap.init(a, testing.io);
    defer map.deinit();
    try map.pushAccessScope();
    var handle = try map.create(u32, 1);
    defer handle.deinit();
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, map.popAccessScope());
    try testing.expectEqual(1, map.accessed_entities.scopes.items.len);
    try testing.expectEqual(0, map.accessed_entities.frame.count());
    failing.fail_index = std.math.maxInt(usize);
    var scope = try map.popAccessScope();
    defer scope.deinit(a);
    try testing.expect(scope.contains(handle.entityId()));
    try testing.expect(map.accessed_entities.frame.contains(handle.entityId()));
}

const Race = struct {
    start: Io.Event = .unset,
    failures: std.atomic.Value(usize) = .init(0),

    fn run(self: *Race, owned: Entity(u32)) void {
        var handle = owned;
        defer handle.deinit();
        var weak = handle.downgrade();
        defer weak.deinit();
        self.start.waitUncancelable(testing.io);
        for (0..256) |_| {
            var clone = handle.clone() catch return self.fail();
            defer clone.deinit();
            var upgraded = (weak.upgrade() catch return self.fail()) orelse return self.fail();
            defer upgraded.deinit();
            if (!clone.eql(&upgraded)) return self.fail();
            var another = weak.clone();
            another.deinit();
        }
        handle.deinit();
        // Once a failed upgrade observes zero, all subsequent ones must fail
        // even if the main thread reuses the slot for another entity.
        var expired = false;
        for (0..512) |_| {
            if (weak.upgrade() catch return self.fail()) |strong| {
                var temporary = strong;
                defer temporary.deinit();
                if (expired) return self.fail();
            } else {
                expired = true;
            }
        }
    }

    fn fail(self: *Race) void {
        _ = self.failures.fetchAdd(1, .monotonic);
    }
};

test "concurrent clone, downgrade, upgrade and final release race with cleanup and reuse" {
    if (builtin.single_threaded) return error.SkipZigTest;
    for ([_]bool{ false, true }) |detect| {
        var map = try EntityMap.initWithOptions(testing.allocator, testing.io, .{ .leak_detection = detect, .leak_backtrace = false });
        defer map.deinit();
        var handle = try map.create(u32, 123);
        defer handle.deinit();
        var weak = handle.downgrade();
        defer weak.deinit();
        var race: Race = .{};
        var threads: [4]std.Thread = undefined;
        var started: usize = 0;
        var seen: usize = 0;
        {
            defer {
                race.start.set(testing.io);
                for (threads[0..started]) |thread| thread.join();
            }
            for (&threads) |*thread| {
                var owned = try handle.clone();
                thread.* = std.Thread.spawn(.{}, Race.run, .{ &race, owned }) catch |err| {
                    owned.deinit();
                    return err;
                };
                started += 1;
            }
            handle.deinit();
            race.start.set(testing.io);
            for (0..256) |i| {
                var extra = try map.create(usize, i);
                extra.deinit();
                var batch = try map.takeDropped();
                defer batch.deinit();
                for (batch.items) |*item| {
                    if (item.id.eql(weak.entityId())) {
                        try testing.expectEqual(123, item.entity.downcast(u32).?.*);
                        seen += 1;
                    }
                }
            }
        }
        try testing.expectEqual(0, race.failures.load(.monotonic));
        try testing.expect(!weak.isUpgradable());
        var batch = try map.takeDropped();
        defer batch.deinit();
        for (batch.items) |item| {
            try testing.expect(item.id.eql(weak.entityId()));
            seen += 1;
        }
        try testing.expectEqual(1, seen);
        weak.assertReleased();
    }
}

test "randomized entity lifetimes, FIFO reclamation and stale generations" {
    const Model = struct {
        value: usize = 0,
        strong: [4]Entity(usize) = undefined,
        count: usize = 0,
        weak: ?WeakEntity(usize) = null,

        fn deinit(self: *@This()) void {
            for (self.strong[0..self.count]) |*handle| handle.deinit();
            if (self.weak) |*weak| weak.deinit();
        }
    };
    const Pending = struct { id: EntityId, value: usize };
    var rng = std.Random.DefaultPrng.init(0xa3fe_be12_9925_ed51 ^ @as(u64, testing.random_seed));
    const random = rng.random();
    var map = try EntityMap.initWithOptions(testing.allocator, testing.io, .{ .leak_backtrace = false });
    defer map.deinit();
    var models: [24]Model = @splat(.{});
    defer for (&models) |*model| model.deinit();
    var pending: [models.len]Pending = undefined;
    var len: usize = 0;
    var drained: usize = 0;
    for (0..6000) |step| {
        const model = &models[random.uintLessThan(usize, models.len)];
        if (random.uintLessThan(u8, 9) == 0 or len == pending.len) {
            var batch = try map.takeDropped();
            defer batch.deinit();
            try testing.expectEqual(len, batch.items.len);
            for (batch.items, pending[0..len]) |*item, expected| {
                try testing.expectEqual(expected.id, item.id);
                try testing.expectEqual(expected.value, item.entity.downcast(usize).?.*);
            }
            drained += len;
            len = 0;
            continue;
        }
        if (model.count == 0) {
            if (model.weak) |*weak| {
                try testing.expect(try weak.upgrade() == null);
                if (weak.releaseState() == .pending_cleanup) continue;
            }
            model.value = step;
            model.strong[0] = try map.create(usize, step);
            model.count = 1;
            if (model.weak) |*weak| {
                try testing.expect(!weak.eql(&model.strong[0]));
                try testing.expect(try weak.upgrade() == null);
                weak.deinit();
            }
            model.weak = model.strong[0].downgrade();
        } else {
            const index = random.uintLessThan(usize, model.count);
            const chosen = &model.strong[index];
            try testing.expectEqual(model.value, map.read(chosen).*);
            const action = random.uintLessThan(u8, 6);
            if (action < 2 and model.count < model.strong.len) {
                model.strong[model.count] = if (action == 0) try chosen.clone() else (try model.weak.?.upgrade()).?;
                model.count += 1;
            } else if (action == 2) {
                var update = map.lease(chosen);
                model.value +%= 17;
                update.getMut().* +%= 17;
                map.endLease(&update);
            } else {
                chosen.deinit();
                model.count -= 1;
                if (index != model.count) chosen.* = model.strong[model.count];
                if (model.count == 0) {
                    pending[len] = .{ .id = model.weak.?.entityId(), .value = model.value };
                    len += 1;
                }
            }
        }
        try testing.expectEqual(model.count > 0, model.weak.?.isUpgradable());
        try testing.expectEqual(model.count, map.ref_counts.slotFor(model.weak.?.entityId()).?.count);
    }
    try testing.expect(drained > 100);
}

test "randomized nested draw scopes agree with a bit-set reference model" {
    const a = testing.allocator;
    var rng = std.Random.DefaultPrng.init(0x2988_b3c1_19d7_86bf ^ @as(u64, testing.random_seed));
    const random = rng.random();
    var map = try EntityMap.init(a, testing.io);
    defer map.deinit();
    var handles: [16]Entity(u32) = undefined;
    var created: usize = 0;
    defer for (handles[0..created]) |*handle| handle.deinit();
    for (&handles, 0..) |*handle, i| {
        handle.* = try map.create(u32, @intCast(i));
        created += 1;
    }
    map.clearAccessed();
    var masks: [9]u16 = @splat(0);
    var depth: usize = 0;
    for (0..3000) |_| {
        const action = random.uintLessThan(u8, 12);
        if (action == 0 and depth + 1 < masks.len) {
            try map.pushAccessScope();
            depth += 1;
            masks[depth] = 0;
        } else if (action <= 2 and depth > 0) {
            var result = try map.popAccessScope();
            defer result.deinit(a);
            try testing.expectEqual(@popCount(masks[depth]), result.count());
            for (&handles, 0..) |*handle, i| {
                const mask = @as(u16, 1) << @intCast(i);
                try testing.expectEqual(masks[depth] & mask != 0, result.contains(handle.entityId()));
            }
            masks[depth - 1] |= masks[depth];
            depth -= 1;
        } else if (action == 3 and depth == 0) {
            const frame = map.takeAccessed();
            try testing.expectEqual(@popCount(masks[0]), frame.count());
            map.restoreAccessed(frame);
        } else if (action == 4) {
            map.clearAccessed();
            depth = 0;
            masks[0] = 0;
        } else {
            const index = random.int(u4);
            const handle = &handles[index];
            if (action == 5) {
                try map.extendAccessed(&.{handle.entityId()});
            } else if (action == 6) {
                var active = map.lease(handle);
                map.endLease(&active);
            } else {
                _ = map.read(handle);
            }
            masks[depth] |= @as(u16, 1) << index;
        }
        try testing.expectEqual(@popCount(masks[0]), map.accessed_entities.frame.count());
        try testing.expectEqual(@popCount(masks[depth]), map.accessed_entities.innermost().count());
    }
}

test "weak window updates forward generic and stateful callbacks, including errors" {
    var app: TestApp = .{ .entities = try EntityMap.init(testing.allocator, testing.io) };
    defer app.entities.deinit();
    var drops: usize = 0;
    var handle = try app.entities.create(TestResource, .{ .value = 15, .drops = &drops });
    defer handle.deinit();
    var weak = handle.downgrade();
    defer weak.deinit();
    app.current_window = handle.entityId();
    const Actions = struct {
        amount: i32,

        pub fn call(self: @This(), resource: *TestResource, win: *TestWindow, _: *TestApp.Context) i32 {
            resource.value += self.amount + win.delta;
            return resource.value;
        }

        fn generic(resource: *TestResource, win: anytype, cx: anytype) i32 {
            resource.value -= win.delta;
            cx.notify();
            return resource.value;
        }

        fn fail(_: *TestResource, _: *TestWindow, _: *TestApp.Context) error{WindowFailed}!i32 {
            return error.WindowFailed;
        }
    };
    try testing.expectEqual(28, try weak.updateIn(&app, Actions{ .amount = 3 }));
    try testing.expectEqual(18, try weak.updateIn(&app, Actions.generic));
    try testing.expectError(error.WindowFailed, weak.updateIn(&app, Actions.fail));
    try testing.expectEqual(1, app.notify_count);
    try testing.expectEqual(0, app.entities.active_leases);
    app.current_window = null;
    try testing.expectError(error.NoCurrentWindow, weak.updateIn(&app, Actions.fail));
}

test "write destroys unconsumed replacement on rejected context update" {
    const Reject = struct {
        pub fn updateEntity(_: *@This(), _: *const Entity(TestResource), _: anytype) error{AppClosed}!void {
            return error.AppClosed;
        }
    };
    var map = try EntityMap.init(testing.allocator, testing.io);
    var drops: usize = 0;
    var handle = try map.create(TestResource, .{ .value = 5, .drops = &drops });
    var reject: Reject = .{};
    try testing.expectError(error.AppClosed, handle.write(&reject, .{ .value = 7, .drops = &drops }));
    try testing.expectEqual(1, drops);
    try testing.expectEqual(5, map.read(&handle).value);
    handle.deinit();
    try testing.expectError(error.EntityReleased, map.tryRead(&handle));
    map.deinit();
    try testing.expectEqual(2, drops);
}

test "backtrace formatting keeps unrelated paths and supports short and full reports" {
    try testing.expectEqualStrings("src/entity.zig", BacktraceFormatter.displayPath("/project/src/entity.zig", "/project"));
    try testing.expectEqualStrings("/projects/x", BacktraceFormatter.displayPath("/projects/x", "/project"));
    try testing.expectEqualStrings("/project/x", BacktraceFormatter.displayPath("/project/x", ""));
    var map = try EntityMap.initWithOptions(testing.allocator, testing.io, .{ .leak_backtrace = true });
    defer map.deinit();
    var handle = try map.create(u32, 1);
    defer handle.deinit();
    const record = map.ref_counts.detector.?.handles.get(handle.any_entity.handle_id).?;
    const trace = record.trace.?.trace;
    for ([_]bool{ false, true }) |full| {
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try out.writer.print("{f}", .{BacktraceFormatter{ .trace = trace, .full = full }});
        try testing.expect(out.written().len > 0);
        try testing.expect(std.mem.find(u8, out.written(), "test_runner.zig") == null);
    }
}

test "generation rollover, empty leak baseline and scope checks" {
    var map = try EntityMap.init(testing.allocator, testing.io);
    defer map.deinit();
    map.assertNoNewLeaks(&.{});
    var first = try map.reserve(u8);
    first.deinit();
    var empty = try map.takeDropped();
    empty.deinit();
    // Put the free slot at the last even generation to reach the same edge
    // as 2^31 release cycles without iterating through them.
    map.ref_counts.slots.items[0].generation = std.math.maxInt(u32) - 1;
    var last = try map.reserve(u8);
    var weak = last.downgrade();
    defer weak.deinit();
    try testing.expectEqual(std.math.maxInt(u32), last.entityId().generationOf());
    last.deinit();
    var drained = try map.takeDropped();
    drained.deinit();
    var wrapped = try map.reserve(u8);
    defer wrapped.deinit();
    try testing.expectEqual(1, wrapped.entityId().generationOf());
    try testing.expect(try weak.upgrade() == null);
    try testing.expectEqual(1, map.newLeakCount(&.{}));

    if (!builtin.mode.runtimeSafety()) {
        var missing = try map.popAccessScope();
        defer missing.deinit(testing.allocator);
        try testing.expectEqual(0, missing.count());
        try map.pushAccessScope();
        var frame = map.takeAccessed();
        defer frame.deinit(testing.allocator);
        try testing.expectEqual(0, frame.count());
    }
}

test "bounded release batches drain reservations and nested final releases without allocating" {
    var fail = testing.FailingAllocator.init(testing.allocator, .{});
    var map = try EntityMap.init(fail.allocator(), testing.io);
    defer map.deinit();
    var last = try map.create(TestEntity, .{ .i = 70 });
    defer last.deinit();
    for (0..70) |i| {
        var item = try map.create(TestEntity, .{ .i = @intCast(i) });
        item.deinit();
        var unused = try map.reserve(TestEntity);
        unused.deinit();
    }
    fail.fail_index = fail.alloc_index;
    var storage: [7]DroppedEntity = undefined;
    var seen: usize = 0;
    while (true) {
        const items = try map.takeDroppedInto(&storage);
        if (items.len == 0) break;
        for (items) |*item| {
            try testing.expectEqual(@as(i32, @intCast(seen)), item.entity.downcast(TestEntity).?.i);
            if (seen == 2) last.deinit();
            item.entity.deinit(fail.allocator());
            seen += 1;
        }
    }
    try testing.expectEqual(71, seen);
    try testing.expect(!fail.has_induced_failure);
}

test "entity effect batches compact old generations without losing surviving dependencies" {
    var map = try EntityMap.initWithOptions(testing.allocator, testing.io, .{ .leak_backtrace = false });
    defer map.deinit();
    var survivor = try map.create(u32, 42);
    defer survivor.deinit();
    var storage: [5]DroppedEntity = undefined;
    for (0..12) |round| {
        var ids: [53]EntityId = undefined;
        for (&ids, 0..) |*id, i| {
            var value = try map.create(usize, round * ids.len + i);
            id.* = value.entityId();
            value.deinit();
        }
        var count: usize = 0;
        while (true) {
            const items = try map.takeDroppedInto(&storage);
            if (items.len == 0) break;
            for (items) |*item| {
                defer item.entity.deinit(testing.allocator);
                try testing.expectEqual(ids[count], item.id);
                count += 1;
            }
        }
        try testing.expectEqual(ids.len, count);
        try testing.expectEqual(1, map.accessed_entities.frame.count());
        try testing.expect(map.accessed_entities.frame.contains(survivor.entityId()));
        try testing.expectEqual(0, map.accessed_entities.frame_removals);
    }
}

test "dense and sparse frame membership agrees with a flat model across generations" {
    const a = testing.allocator;
    var rng = std.Random.DefaultPrng.init(0x2947_d964_2a07_482c);
    const random = rng.random();
    var frame: FrameAccesses = .{};
    defer frame.sparse.deinit(a);
    var keys: [96]EntityId = undefined;
    for (&keys, 0..) |*key, i| {
        const index: u32 = @intCast(i % 32 + 1);
        key.* = switch (i / 32) {
            0 => EntityId.init(index, 1),
            1 => EntityId.init(index, 3),
            else => EntityId.init(std.math.maxInt(u32) - index, std.math.maxInt(u32)),
        };
    }
    var present: [keys.len]bool = @splat(false);
    for (0..2048) |_| {
        const action = random.uintLessThan(u8, 16);
        const first = random.uintLessThan(usize, keys.len);
        const size = random.intRangeLessThan(usize, 1, @min(keys.len - first, 16) + 1);
        if (action < 8) try frame.ensureUnusedCapacity(a, @intCast(size));
        for (0..size) |i| {
            const j = first + (if (action & 1 == 0) i else size - 1 - i);
            if (action < 8) {
                frame.putAssumeCapacity(keys[j], {});
                present[j] = true;
            } else {
                _ = frame.removeSparseOrShrink(keys[j]);
                present[j] = false;
            }
        }
        if (action == 15) frame.materialize();
        try testing.expect(frame.len <= frame.sparse.available);
        if (frame.len != 0) try testing.expect(frame.first > frame.sparse_ceiling);
        var expected: u32 = 0;
        for (keys, present) |key, found| {
            try testing.expectEqual(found, frame.contains(key));
            expected += @intFromBool(found);
        }
        try testing.expectEqual(expected, frame.count());
    }
}

test "frame ranges shrink from either end and split or transfer without allocating" {
    var fail = testing.FailingAllocator.init(testing.allocator, .{});
    const a = fail.allocator();
    var map = try EntityMap.initWithOptions(a, testing.io, .{ .leak_detection = false });
    defer map.deinit();
    var handles: [73]Entity(usize) = undefined;
    var live: [handles.len]bool = @splat(false);
    defer for (&handles, live) |*handle, owned| {
        if (owned) handle.deinit();
    };
    var storage: [handles.len]DroppedEntity = undefined;
    for (0..3) |round| {
        for (&handles, 0..) |*handle, i| {
            handle.* = try map.create(usize, i);
            live[i] = true;
        }
        const frame = &map.accessed_entities.frame;
        try testing.expectEqual(handles.len, frame.len);
        try testing.expectEqual(0, frame.sparse.count());
        fail.fail_index = fail.alloc_index;
        defer fail.fail_index = std.math.maxInt(usize);
        if (round == 2) {
            const middle = handles.len / 2;
            const missing = handles[middle].entityId();
            handles[middle].deinit();
            live[middle] = false;
            const one = try map.takeDroppedInto(&storage);
            for (one) |*item| item.entity.deinit(a);
            try testing.expectEqual(1, one.len);
            try testing.expectEqual(0, frame.len);
            try testing.expect(!frame.contains(missing));
            // Add another live run alongside the sparse survivors.
            map.clearAccessed();
            for (&handles, live) |*handle, owned| {
                if (owned) _ = try map.tryRead(handle);
            }
            try testing.expect(frame.len != 0 and frame.sparse.count() != 0);
            var snapshot = map.takeAccessed();
            defer snapshot.deinit(a);
            try testing.expectEqual(handles.len - 1, snapshot.count());
            try testing.expect(!snapshot.contains(missing));
            for (&handles, live) |*handle, owned| {
                if (owned) try testing.expect(snapshot.contains(handle.entityId()));
            }
        } else {
            // Recycling a full batch reverses the next run's slot order.
            for (&handles, 0..) |*handle, i| {
                handle.deinit();
                live[i] = false;
                const one = try map.takeDroppedInto(&storage);
                for (one) |*item| item.entity.deinit(a);
                try testing.expectEqual(1, one.len);
                try testing.expectEqual(handles.len - i - 1, frame.len);
                try testing.expectEqual(0, frame.sparse.count());
            }
        }
        try testing.expect(!fail.has_induced_failure);
    }
}
