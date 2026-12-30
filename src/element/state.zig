//! State lives for consecutive draws. Keys pair an immutable element path
//! with a runtime type token, so multiple state types may share a single ID.
//! An entry's address stays stable when a nested callback resizes the map.
const std = @import("std");
const Allocator = std.mem.Allocator;
const app = @import("../app.zig");
const entity = @import("../entity.zig");
const ElementId = @import("id.zig").ElementId;
const GlobalElementId = @import("id.zig").GlobalElementId;
const common = @import("common.zig");
const invoke = entity.invoke;
const Payload = common.Payload;
const unwrap = common.unwrap;

/// Use the frame cache's generational record ID. Zero denotes the uncached
/// root. Only an explicit retainRecord keeps an untouched cached record alive.
pub const FrameRecordId = enum(u64) { root = 0, _ };

const Key = struct {
    path: GlobalElementId,
    token: *const u8,

    const Context = struct {
        pub fn hash(_: Context, key: Key) u64 {
            return std.hash.Wyhash.hash(key.path.hash(), std.mem.asBytes(&key.token));
        }
        pub fn eql(_: Context, a: Key, b: Key) bool {
            return a.token == b.token and a.path.eql(b.path);
        }
    };

    const SnapshotContext = struct {
        pub fn hash(_: SnapshotContext, key: Key) u64 {
            return (Context{}).hash(key);
        }
        pub fn eql(_: SnapshotContext, probe: Key, stored: Key) bool {
            if (probe.token != stored.token or probe.path.hash() != stored.path.hash() or
                probe.path.ids.len != stored.path.ids.len or stored.path.storage == null) return false;
            for (probe.path.ids, stored.path.ids) |id, prior| if (!id.sameSnapshot(prior)) return false;
            return true;
        }
    };
};

const Owner = struct { record: FrameRecordId, frame: u64 };
const Entry = struct {
    key: Key,
    owner: Owner,
    checked_out: bool = false,
    destroy: *const fn (*Entry, Allocator) void,
};

fn Slot(comptime S: type) type {
    return struct {
        const Self = @This();
        entry: Entry,
        value: ?S = null,

        fn from(entry: *Entry) *Self {
            std.debug.assert(entry.key.token == entity.TypeId.of(S).token);
            return @alignCast(@fieldParentPtr("entry", entry));
        }

        fn destroy(entry: *Entry, a: Allocator) void {
            const slot = from(entry);
            common.drop(a, &slot.value);
            entry.key.path.deinit();
            a.destroy(slot);
        }
    };
}

const Change = union(enum) {
    touch: struct { entry: *Entry, previous: ?Owner },
    retain: FrameRecordId,
    release: FrameRecordId,
};

pub const ElementStates = struct {
    allocator: Allocator,
    entries: std.HashMapUnmanaged(Key, *Entry, Key.Context, std.hash_map.default_max_load_percentage) = .empty,
    retained: std.AutoHashMapUnmanaged(FrameRecordId, void) = .empty,
    changes: std.ArrayList(Change) = .empty,
    frame: u64 = 0,
    record: FrameRecordId = .root,
    phase: enum { idle, drawing, sweeping } = .idle,
    borrows: usize = 0,

    pub const Checkpoint = struct {
        frame: u64,
        index: usize,
        record: FrameRecordId,
        borrows: usize,
    };

    pub fn init(a: Allocator) ElementStates {
        return .{ .allocator = a };
    }

    pub fn deinit(self: *ElementStates) void {
        if (self.borrows != 0 or self.phase == .sweeping) @panic("cannot destroy borrowed GPUI element states");
        self.phase = .sweeping;
        var it = self.entries.valueIterator();
        while (it.next()) |entry| entry.*.destroy(entry.*, self.allocator);
        self.entries.deinit(self.allocator);
        self.changes.deinit(self.allocator);
        self.retained.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn count(self: *const ElementStates) usize {
        return self.entries.count();
    }

    pub fn beginFrame(self: *ElementStates) !void {
        if (self.phase != .idle) return error.FrameInProgress;
        self.frame = try std.math.add(u64, self.frame, 1);
        self.phase = .drawing;
        self.record = .root;
    }

    /// Cancel a draw before publication. Restore prior owners and destroy only
    /// newly allocated entries. Existing values keep user-authored mutations.
    pub fn abortFrame(self: *ElementStates) !void {
        try self.rollback(.{ .frame = self.frame, .index = 0, .record = .root, .borrows = 0 });
        self.retained.clearRetainingCapacity();
        self.phase = .idle;
    }

    pub fn endFrame(self: *ElementStates) !void {
        if (self.phase != .drawing) return error.NoFrame;
        if (self.borrows != 0) return error.StateInUse;
        self.phase = .sweeping;
        self.changes.clearRetainingCapacity();
        var iter = self.entries.iterator();
        while (iter.next()) |pair| {
            const entry = pair.value_ptr.*;
            if (entry.owner.frame == self.frame or self.retained.contains(entry.owner.record)) continue;
            self.entries.removeByPtr(pair.key_ptr);
            entry.destroy(entry, self.allocator);
        }
        self.retained.clearRetainingCapacity();
        self.phase = .idle;
    }

    /// Select the owner for subsequent state accesses. Restore the returned
    /// owner on exit when descending into a nested prepaint/paint record.
    pub fn setRecord(self: *ElementStates, record: FrameRecordId) FrameRecordId {
        const previous = self.record;
        self.record = record;
        return previous;
    }

    pub fn retainRecord(self: *ElementStates, record: FrameRecordId) !void {
        if (self.phase != .drawing) return error.NoFrame;
        if (record == .root) return error.CannotRetainRoot;
        if (self.retained.contains(record)) return;
        try self.changes.ensureUnusedCapacity(self.allocator, 1);
        try self.retained.put(self.allocator, record, {});
        self.changes.appendAssumeCapacity(.{ .retain = record });
    }

    /// Cancel a scheduled reuse. Entries redrawn in this frame remain live.
    pub fn releaseRecord(self: *ElementStates, record: FrameRecordId) !void {
        if (self.phase != .drawing) return error.NoFrame;
        if (!self.retained.contains(record)) return;
        try self.changes.ensureUnusedCapacity(self.allocator, 1);
        _ = self.retained.remove(record);
        self.changes.appendAssumeCapacity(.{ .release = record });
    }

    pub fn checkpoint(self: *const ElementStates) Checkpoint {
        return .{ .frame = self.frame, .index = self.changes.items.len, .record = self.record, .borrows = self.borrows };
    }

    /// Roll back owner changes in reverse order and dispose of speculative
    /// new state. Mutations to an existing value persist, as in GPUI.
    pub fn rollback(self: *ElementStates, point: Checkpoint) !void {
        if (self.phase != .drawing or point.frame != self.frame or point.index > self.changes.items.len)
            return error.InvalidCheckpoint;
        if (self.borrows != point.borrows) return error.StateInUse;
        for (self.changes.items[point.index..]) |change| {
            if (change == .touch and change.touch.entry.checked_out) return error.StateInUse;
        }
        self.phase = .sweeping;
        defer self.phase = .drawing;
        while (self.changes.items.len > point.index) {
            switch (self.changes.pop().?) {
                .retain => |record| _ = self.retained.remove(record),
                .release => |record| self.retained.putAssumeCapacity(record, {}),
                .touch => |touch| {
                    if (touch.previous) |owner| {
                        touch.entry.owner = owner;
                    } else {
                        _ = self.entries.remove(touch.entry.key);
                        touch.entry.destroy(touch.entry, self.allocator);
                    }
                },
            }
        }
        self.record = point.record;
    }

    /// Reuse the immutable ID only. Do not touch the slot, its owner, or
    /// the rollback log. The caller holds its own reference across callbacks.
    pub fn snapshotId(self: *const ElementStates, comptime S: type, stack: *const @import("id.zig").ElementIdStack) !GlobalElementId {
        const probe = Key{
            .path = .{ .ids = stack.ids.items, .path_hash = stack.hash() },
            .token = entity.TypeId.of(S).token,
        };
        if (self.entries.getAdapted(probe, Key.SnapshotContext{})) |entry| return entry.key.path.clone();
        return stack.globalId();
    }

    fn checkout(self: *ElementStates, comptime S: type, id: *const GlobalElementId) !*Slot(S) {
        if (self.phase != .drawing) return error.NoFrame;
        const key: Key = .{ .path = id.*, .token = entity.TypeId.of(S).token };
        const owner: Owner = .{ .record = self.record, .frame = self.frame };
        const slot = if (self.entries.get(key)) |entry| existing: {
            if (entry.checked_out) return error.StateInUse;
            if (!std.meta.eql(entry.owner, owner)) {
                try self.changes.append(self.allocator, .{ .touch = .{ .entry = entry, .previous = entry.owner } });
                entry.owner = owner;
            }
            break :existing Slot(S).from(entry);
        } else new: {
            try self.changes.ensureUnusedCapacity(self.allocator, 1);
            try self.entries.ensureUnusedCapacity(self.allocator, 1);
            const slot = try self.allocator.create(Slot(S));
            slot.* = .{ .entry = .{
                .key = .{ .path = id.clone(), .token = key.token },
                .owner = owner,
                .destroy = Slot(S).destroy,
            } };
            self.entries.putAssumeCapacity(slot.entry.key, &slot.entry);
            self.changes.appendAssumeCapacity(.{ .touch = .{ .entry = &slot.entry, .previous = null } });
            break :new slot;
        };
        slot.entry.checked_out = true;
        self.borrows += 1;
        return slot;
    }

    fn checkin(self: *ElementStates, entry: *Entry) void {
        std.debug.assert(entry.checked_out);
        entry.checked_out = false;
        self.borrows -= 1;
    }
};

fn First(comptime T: type) type {
    return @typeInfo(T).@"struct".field_types[0];
}

fn defaultState(comptime S: type) S {
    if (comptime std.meta.hasFn(S, "default")) return S.default();
    return switch (@typeInfo(S)) {
        .@"struct" => .{},
        .bool => false,
        .int, .float => 0,
        .optional => null,
        .void => {},
        else => @compileError("implement default() for " ++ @typeName(S)),
    };
}

/// Window mixin. The window owns element_id_stack and element_states, and
/// exposes currentView() for state-backed entities. Callbacks may be plain
/// functions or pointers to objects with a public call method.
pub fn WindowMethods(comptime W: type) type {
    return struct {
        pub fn withId(window: *W, key: anytype, callback: anytype) anyerror!Payload(@TypeOf(invoke(callback, .{window}))) {
            try window.element_id_stack.push(.from(key));
            defer _ = window.element_id_stack.pop();
            return invoke(callback, .{window});
        }

        pub const withElementNamespace = withId;

        pub fn withGlobalId(window: *W, key: anytype, callback: anytype) anyerror!Payload(@TypeOf(invoke(callback, .{ @as(*const GlobalElementId, undefined), window }))) {
            try window.element_id_stack.push(.from(key));
            defer _ = window.element_id_stack.pop();
            var id = try window.element_id_stack.globalId();
            defer id.deinit();
            return invoke(callback, .{ @as(*const GlobalElementId, &id), window });
        }

        /// The callback owns the contents of *?S during the call. Initialize
        /// an empty slot before returning successfully. Reentrant checkout of
        /// the same ID and type returns StateInUse.
        pub fn withElementStateMut(window: *W, comptime S: type, id: *const GlobalElementId, callback: anytype) anyerror!Payload(@TypeOf(invoke(callback, .{ @as(*?S, undefined), window }))) {
            const states = &window.element_states;
            const slot = try states.checkout(S, id);
            defer states.checkin(&slot.entry);
            var result = try unwrap(invoke(callback, .{ &slot.value, window }));
            if (slot.value == null) {
                common.drop(states.allocator, &result);
                return error.UninitializedElementState;
            }
            return result;
        }

        /// The callback consumes ?S and returns .{result, next_state}. As
        /// with other consuming methods it disposes the input on failure.
        pub fn withElementState(window: *W, comptime S: type, id: *const GlobalElementId, callback: anytype) anyerror!First(Payload(@TypeOf(invoke(callback, .{ @as(?S, undefined), window })))) {
            const states = &window.element_states;
            const slot = try states.checkout(S, id);
            defer states.checkin(&slot.entry);
            const value = slot.value;
            slot.value = null;
            const pair = try unwrap(invoke(callback, .{ value, window }));
            slot.value = @as(S, pair[1]);
            return pair[0];
        }

        pub fn withOptionalStateMut(window: *W, comptime S: type, id: ?*const GlobalElementId, callback: anytype) anyerror!Payload(@TypeOf(invoke(callback, .{ @as(?*S, undefined), window }))) {
            const states = &window.element_states;
            if (states.phase != .drawing) return error.NoFrame;
            const path = id orelse return invoke(callback, .{ @as(?*S, null), window });
            const slot = try states.checkout(S, path);
            defer states.checkin(&slot.entry);
            if (slot.value == null) slot.value = defaultState(S);
            return invoke(callback, .{ @as(?*S, &slot.value.?), window });
        }

        /// Outer null means anonymous. Inner null means first access.
        pub fn withOptionalElementState(window: *W, comptime S: type, id: ?*const GlobalElementId, callback: anytype) anyerror!First(Payload(@TypeOf(invoke(callback, .{ @as(??S, undefined), window })))) {
            const states = &window.element_states;
            if (states.phase != .drawing) return error.NoFrame;
            const slot = if (id) |path| try states.checkout(S, path) else null;
            defer if (slot) |s| states.checkin(&s.entry);
            const value: ??S = if (slot) |s| @as(??S, s.value) else null;
            if (slot) |s| s.value = null;
            var pair = try unwrap(invoke(callback, .{ value, window }));
            errdefer common.drop(states.allocator, &pair[0]);
            if (slot) |s| {
                s.value = pair[1] orelse return error.UninitializedElementState;
            } else if (pair[1] != null) {
                common.drop(states.allocator, &pair[1]);
                return error.AnonymousElementState;
            }
            return pair[0];
        }

        /// Returns an owned handle. A notification on this entity invalidates
        /// the view which created it. Detaching the observer does not keep the
        /// observed state alive.
        pub fn useKeyedState(window: *W, comptime S: type, key: anytype, cx: *app.App, initialize: anytype) !entity.Entity(S) {
            const Init = @TypeOf(initialize);
            const function = @typeInfo(Init) == .@"fn";
            const Builder = struct {
                win: *W,
                init: if (function) void else Init,
                pub fn call(self: *@This(), context: *app.Context(S)) !S {
                    return invoke(if (function) initialize else self.init, .{ self.win, context });
                }
            };
            const Observer = struct {
                view: entity.EntityId,
                pub fn call(self: *@This(), _: *const entity.Entity(S), context: *app.App) void {
                    context.notify(self.view);
                }
            };
            const view = window.currentView();
            try window.element_id_stack.push(ElementId.from(key));
            defer _ = window.element_id_stack.pop();
            var id = try window.element_id_stack.globalId();
            defer id.deinit();
            const states = &window.element_states;
            const slot = try states.checkout(entity.Entity(S), &id);
            defer states.checkin(&slot.entry);
            if (slot.value == null) {
                var build = Builder{ .win = window, .init = if (function) {} else initialize };
                var handle = try cx.new(S, &build);
                errdefer handle.deinit();
                var observation = try cx.observe(&handle, Observer{ .view = view });
                observation.detach();
                slot.value = handle;
            }
            return slot.value.?.clone();
        }

        /// Pass @src() at the call site to use caller location as the ID.
        pub fn useState(window: *W, comptime S: type, source: std.lang.SourceLocation, cx: *app.App, initialize: anytype) !entity.Entity(S) {
            return useKeyedState(window, S, source, cx, initialize);
        }
    };
}

const t = std.testing;
const TestWindow = struct {
    const Self = @This();
    const Methods = WindowMethods(Self);
    const withGlobalId = Methods.withGlobalId;
    const withElementState = Methods.withElementState;
    const withElementStateMut = Methods.withElementStateMut;
    const withOptionalStateMut = Methods.withOptionalStateMut;
    const withOptionalElementState = Methods.withOptionalElementState;
    const useKeyedState = Methods.useKeyedState;
    const useState = Methods.useState;

    element_states: ElementStates = .init(t.allocator),
    element_id_stack: @import("id.zig").ElementIdStack = .init(t.allocator),
    view: entity.EntityId = .fromU64(1),
    initializations: usize = 0,
    drops: usize = 0,

    fn deinit(self: *Self) void {
        self.element_states.deinit();
        self.element_id_stack.deinit();
    }
    fn currentView(self: *Self) entity.EntityId {
        return self.view;
    }
};

fn increment(value: *?usize, _: *TestWindow) usize {
    value.* = (value.* orelse 0) + 1;
    return value.*.?;
}

test "element state snapshots reuse owned IDs without borrowing state or retaining a frame" {
    var w = TestWindow{};
    defer w.deinit();
    const stack = &w.element_id_stack;
    const states = &w.element_states;
    var name = "cell".*;
    try stack.push(.{ .name = &name });
    try stack.push(.{ .integer = 42 });
    try states.beginFrame();
    var id = try states.snapshotId(usize, stack);
    defer id.deinit();
    try t.expectEqual(1, try w.withElementStateMut(usize, &id, increment));
    try states.endFrame();
    try states.beginFrame();

    // An exact hit must still work when no more snapshots can be allocated.
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    const original = stack.allocator;
    stack.allocator = failing.allocator();
    defer stack.allocator = original;
    var same = try states.snapshotId(usize, stack);
    defer same.deinit();
    try t.expectEqual(id.ids.ptr, same.ids.ptr);
    try t.expectError(error.OutOfMemory, states.snapshotId(bool, stack));
    name[0] = 'b';
    // Simulate a collision without passing a forged hash to withHash.
    const probe = Key{
        .path = .{ .ids = stack.ids.items, .path_hash = id.path_hash },
        .token = entity.TypeId.of(usize).token,
    };
    try t.expect(states.entries.getAdapted(probe, Key.SnapshotContext{}) == null);
    try states.endFrame();
    try t.expectEqual(0, states.count());
    id.deinit();
    try t.expectEqualStrings("cell", same.ids[0].name);
}

test "element state snapshot preserves raw nested path spelling and outlives rollback" {
    var w = TestWindow{};
    defer w.deinit();
    const stack = &w.element_id_stack;
    const states = &w.element_states;
    var parent: ElementId = .{ .path = "/ui//row" };
    const child: ElementId = .{ .named_child = .{ .parent = &parent, .name = "label" } };
    try stack.push(child);
    try states.beginFrame();
    const point = states.checkpoint();
    var id = try stack.globalId();
    defer id.deinit();
    try t.expectEqual(1, try w.withElementStateMut(usize, &id, increment));
    var copy = try states.snapshotId(usize, stack);
    defer copy.deinit();
    try t.expectEqual(id.ids.ptr, copy.ids.ptr);
    _ = stack.pop();
    parent = .{ .path = "/ui/./row" };
    try stack.push(child);
    var other = try states.snapshotId(usize, stack);
    defer other.deinit();
    try t.expect(other.eql(id));
    try t.expectEqualStrings("/ui/./row", other.ids[0].named_child.parent.path);
    try t.expectEqual(2, try w.withElementStateMut(usize, &other, increment));
    try states.rollback(point);
    try t.expectEqual(0, states.count());
    try states.endFrame();
    id.deinit();
    try t.expectEqualStrings("/ui//row", copy.ids[0].named_child.parent.path);
}

test "element state by value and borrowed share a slot, nested namespaces recover after errors" {
    const Callbacks = struct {
        fn empty(_: *?usize, _: *TestWindow) void {}
        fn owned(previous: ?usize, _: *TestWindow) struct { void, usize } {
            return .{ {}, previous.? + 1 };
        }
        fn otherType(slot: *?bool, _: *TestWindow) void {
            slot.* = true;
        }
        fn nested(slot: *?usize, w: *TestWindow) !void {
            var id = try w.element_id_stack.globalId();
            defer id.deinit();
            try t.expectError(error.StateInUse, w.withElementStateMut(usize, &id, increment));
            try w.withElementStateMut(bool, &id, otherType);
            for (0..64) |i| {
                var child = try GlobalElementId.init(t.allocator, &.{.from(i)});
                defer child.deinit();
                try t.expectEqual(1, try w.withElementStateMut(usize, &child, increment));
            }
            try t.expectEqual(3, slot.*.?);
            try t.expectError(error.StateInUse, w.element_states.endFrame());
            return error.TestFailure;
        }
        fn counter(id: *const GlobalElementId, w: *TestWindow) !void {
            try t.expectFmt("root.counter", "{f}", .{id.*});
            try t.expectError(error.UninitializedElementState, w.withElementStateMut(usize, id, empty));
            try t.expectEqual(1, try w.withElementStateMut(usize, id, increment));
            try w.withElementState(usize, id, owned);
            try t.expectEqual(3, try w.withElementStateMut(usize, id, increment));
            try t.expectError(error.TestFailure, w.withElementStateMut(usize, id, nested));
            try t.expectEqual(4, try w.withElementStateMut(usize, id, increment));
        }
        fn root(w: *TestWindow) !void {
            try w.withGlobalId("counter", counter);
            return error.TestFailure;
        }
    };
    var w = TestWindow{};
    defer w.deinit();
    try t.expectError(error.NoFrame, w.withElementStateMut(usize, &.{}, increment));
    try w.element_states.beginFrame();
    try t.expectError(error.FrameInProgress, w.element_states.beginFrame());
    try t.expectError(error.TestFailure, TestWindow.Methods.withElementNamespace(&w, "root", Callbacks.root));
    try t.expect(w.element_id_stack.matches(.{}));
    try w.element_states.endFrame();
    try t.expectEqual(66, w.element_states.count());
    try w.element_states.beginFrame();
    try w.element_states.endFrame();
    try t.expectEqual(0, w.element_states.count());
}

test "element optional state distinguishes anonymous from absent values" {
    const Callbacks = struct {
        fn owned(value: ??u32, _: *TestWindow) struct { u32, ?u32 } {
            const old = value orelse return .{ 0, null };
            const n = (old orelse 0) + 1;
            return .{ n, n };
        }
        fn bad(_: ??u32, _: *TestWindow) struct { void, ?u32 } {
            return .{ {}, 42 };
        }
        fn empty(_: ??u32, _: *TestWindow) struct { void, ?u32 } {
            return .{ {}, null };
        }
        fn optional(value: ?*u32, _: *TestWindow) ?u32 {
            const slot = value orelse return null;
            slot.* += 1;
            return slot.*;
        }
    };
    var w = TestWindow{};
    defer w.deinit();
    try w.element_states.beginFrame();
    try t.expectEqual(null, try w.withOptionalStateMut(u32, null, Callbacks.optional));
    try t.expectEqual(0, try w.withOptionalElementState(u32, null, Callbacks.owned));
    try t.expectError(error.AnonymousElementState, w.withOptionalElementState(u32, null, Callbacks.bad));
    try t.expectError(error.UninitializedElementState, w.withOptionalElementState(u32, &.{}, Callbacks.empty));
    try t.expectEqual(1, try w.withOptionalElementState(u32, &.{}, Callbacks.owned));
    try t.expectEqual(2, (try w.withOptionalStateMut(u32, &.{}, Callbacks.optional)).?);
    try t.expectEqual(3, try w.withOptionalElementState(u32, &.{}, Callbacks.owned));
    try w.element_states.endFrame();
}

test "element cached owner transfer, rollback, release, consecutive draws and destructors" {
    const Item = struct {
        drops: *usize,
        pub fn deinit(self: *@This()) void {
            self.drops.* += 1;
        }
        fn ensure(slot: *?@This(), w: *TestWindow) void {
            if (slot.* == null) slot.* = .{ .drops = &w.drops };
        }
    };
    const a: FrameRecordId = @fromBackingInt(@intCast(1));
    const b: FrameRecordId = @fromBackingInt(@intCast(2));
    var w = TestWindow{};
    defer w.deinit();
    const states = &w.element_states;
    try states.beginFrame();
    _ = states.setRecord(a);
    try t.expectEqual(1, try w.withElementStateMut(usize, &.{}, increment));
    try states.endFrame();
    try states.beginFrame();
    try states.retainRecord(a);
    const point = states.checkpoint();
    _ = states.setRecord(b);
    try states.retainRecord(b);
    try states.releaseRecord(a);
    try t.expectEqual(2, try w.withElementStateMut(usize, &.{}, increment));
    try w.withElementStateMut(Item, &.{}, Item.ensure);
    try states.rollback(point);
    try t.expectEqual(1, w.drops);
    try t.expectEqual(1, states.count());
    try states.endFrame();
    try states.beginFrame();
    try t.expectError(error.InvalidCheckpoint, states.rollback(point));
    _ = states.setRecord(b);
    try t.expectEqual(3, try w.withElementStateMut(usize, &.{}, increment));
    try w.withElementStateMut(Item, &.{}, Item.ensure);
    try states.endFrame();
    try states.beginFrame();
    try states.retainRecord(b);
    try states.endFrame();
    try t.expectEqual(2, states.count());
    try states.beginFrame();
    try states.retainRecord(a);
    try states.retainRecord(b);
    try states.releaseRecord(b);
    try states.endFrame();
    try t.expectEqual(2, w.drops);
    try t.expectEqual(0, states.count());
}

test "element useKeyedState and useState bind the actual App context and notify the originating view" {
    const View = struct {};
    const Actions = struct {
        notifications: usize = 0,
        pub fn call(self: *@This(), _: *const entity.Entity(View), _: *app.App) void {
            self.notifications += 1;
        }
        fn create(w: *TestWindow, _: *app.Context(usize)) usize {
            w.initializations += 1;
            return 42;
        }
        fn notify(_: *usize, cx: *app.Context(usize)) void {
            cx.notify();
        }
        fn atLocation(w: *TestWindow, cx: *app.App) !entity.Entity(usize) {
            return w.useState(usize, @src(), cx, create);
        }
    };
    var cx = try app.App.init(t.allocator, t.io);
    defer cx.deinit();
    var view = try cx.create(View{});
    defer view.deinit();
    var w = TestWindow{ .view = view.entityId() };
    defer w.deinit();
    var actions = Actions{};
    var subscription = try cx.observe(&view, &actions);
    defer subscription.deinit();
    try w.element_states.beginFrame();
    var first = try w.useKeyedState(usize, "counter", &cx, Actions.create);
    defer first.deinit();
    var located = try Actions.atLocation(&w, &cx);
    defer located.deinit();
    try w.element_states.endFrame();
    try w.element_states.beginFrame();
    var next = try w.useKeyedState(usize, "counter", &cx, Actions.create);
    defer next.deinit();
    var again = try Actions.atLocation(&w, &cx);
    defer again.deinit();
    try t.expectEqual(2, w.initializations);
    try t.expect(first.entityId().eql(next.entityId()));
    try t.expect(located.entityId().eql(again.entityId()));
    try t.expect(!located.entityId().eql(first.entityId()));
    try t.expectEqual(42, first.read(&cx).*);
    try cx.updateEntity(&first, Actions.notify);
    try cx.flush();
    try t.expectEqual(1, actions.notifications);
    try w.element_states.endFrame();
    try w.element_states.beginFrame();
    try w.element_states.endFrame();
    try w.element_states.beginFrame();
    var fresh = try w.useKeyedState(usize, "counter", &cx, Actions.create);
    defer fresh.deinit();
    try t.expect(!fresh.entityId().eql(first.entityId()));
    try t.expectEqual(3, w.initializations);
    try w.element_states.endFrame();
}
