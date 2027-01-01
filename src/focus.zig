//! Focus ownership, tab traversal and per-window focus transitions.
//! Port of GPUI's focus.rs and window/{focus,tab_stop}.rs at 8033604e6b36.
//!
//! Strong and weak handles each have one owner. Clone to retain a second
//! handle and call deinit for each owner. An allocator and Io must outlive
//! every handle. Separate handles can be used on different threads. Window
//! state and tab maps belong to the UI thread.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Action = @import("action.zig").Action;
const subscriptions = @import("subscription.zig");
const tab = @import("key_dispatch/tab_stop.zig");
pub const TabStopMap = tab.TabStopMap;
pub const TabStopOperation = tab.TabStopOperation;
pub const TabStopSnapshot = tab.TabStopSnapshot;

/// SlotMap-compatible one-based index with an odd generation.
pub const FocusId = enum(u64) {
    _,

    fn init(index: usize, generation: u32) FocusId {
        return @fromBackingInt((@as(u64, generation) << 32) | @as(u32, @intCast(index + 1)));
    }

    fn slotIndex(self: FocusId) usize {
        const low: u32 = @truncate(@backingInt(self));
        return low -% 1;
    }

    pub fn isFocused(self: FocusId, window: anytype) bool {
        if (comptime @TypeOf(window.*) != WindowFocus) return window.isFocused(self);
        return window.current == self;
    }

    pub fn contains(self: FocusId, other: FocusId, tree: anytype) bool {
        return tree.focusContains(self, other);
    }

    pub fn containsFocused(self: FocusId, window: anytype, tree: anytype) bool {
        if (comptime @TypeOf(window.*) != WindowFocus) {
            if (window.app != tree) return false;
            return self.containsFocused(&window.focus_state, &window.rendered_frame.dispatch_tree);
        }
        var handle = window.focused() orelse return false;
        defer handle.deinit();
        return self.contains(handle.id, tree);
    }

    pub fn withinFocused(self: FocusId, window: anytype, tree: anytype) bool {
        if (comptime @TypeOf(window.*) != WindowFocus) {
            if (window.app != tree) return false;
            return self.withinFocused(&window.focus_state, &window.rendered_frame.dispatch_tree);
        }
        var handle = window.focused() orelse return false;
        defer handle.deinit();
        return handle.id.contains(self, tree);
    }
};

const Slot = struct {
    generation: u32 = 1,
    refs: usize = 1,
    tab_index: isize = 0,
    tab_stop: bool = false,
    /// Intrusive FIFO of dropped slots, or the free list after reclamation.
    next: u32 = 0,
};

/// The mutex guards all slots and strong counts. One implicit pin keeps
/// the allocation alive until the last strong owner releases the table.
/// Weak handles pin the allocation independently, never the slots.
const State = struct {
    allocator: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    strong: usize = 1,
    pins: std.atomic.Value(usize) = .init(1),
    slots: std.ArrayList(Slot) = .empty,
    // Lists use one-based slot numbers as in FocusId. Effect flushing can
    // check for an empty queue without locking or touching slot storage.
    dropped_head: std.atomic.Value(u32) = .init(0),
    dropped_tail: u32 = 0,
    dropped_count: usize = 0,
    free_head: u32 = 0,

    fn lock(self: *State) void {
        self.mutex.lockUncancelable(self.io);
    }
    fn unlock(self: *State) void {
        self.mutex.unlock(self.io);
    }

    fn lookup(self: *State, id: FocusId) ?*Slot {
        const i = id.slotIndex();
        if (self.strong == 0 or i >= self.slots.items.len) return null;
        const slot = &self.slots.items[i];
        if (slot.refs == 0 or id != FocusId.init(i, slot.generation)) return null;
        return slot;
    }

    fn get(self: *State, id: FocusId) ?FocusHandle {
        self.lock();
        defer self.unlock();
        const slot = self.lookup(id) orelse return null;
        slot.refs += 1;
        self.strong += 1;
        return .{ .id = id, .state = self, .tab_index = slot.tab_index, .tab_stop = slot.tab_stop };
    }

    fn weak(self: *State, id: FocusId) WeakFocusHandle {
        if (self.pins.fetchAdd(1, .monotonic) >= std.math.maxInt(isize))
            @panic("focus weak reference count overflow");
        return .{ .id = id, .state = self };
    }

    /// Called with the registry locked. A free slot always has a new
    /// generation before it can be handed back to allocate().
    fn reclaim(self: *State, output: ?[]FocusId) void {
        if (output) |ids| std.debug.assert(ids.len == self.dropped_count);
        var index: usize = 0;
        var head = self.dropped_head.load(.monotonic);
        while (head != 0) : (index += 1) {
            const i = head - 1;
            const slot = &self.slots.items[i];
            if (output) |ids| ids[index] = FocusId.init(i, slot.generation);
            head = slot.next;
            slot.generation +%= 2;
            slot.next = self.free_head;
            self.free_head = i + 1;
        }
        self.dropped_tail = 0;
        self.dropped_count = 0;
        self.dropped_head.store(0, .release);
    }

    fn unpin(self: *State) void {
        if (self.pins.fetchSub(1, .acq_rel) == 1) self.allocator.destroy(self);
    }

    fn release(self: *State, kind: union(enum) { registry, handle: FocusId }) void {
        self.lock();
        if (kind == .handle) {
            const id = kind.handle;
            const slot = self.lookup(id) orelse @panic("focus handle released twice");
            slot.refs -= 1;
            if (slot.refs == 0) {
                const index: u32 = @truncate(@backingInt(id));
                if (self.dropped_tail != 0) {
                    self.slots.items[self.dropped_tail - 1].next = index;
                } else {
                    self.dropped_head.store(index, .release);
                }
                self.dropped_tail = index;
                self.dropped_count += 1;
            }
        }
        self.strong -= 1;
        const last = self.strong == 0;
        if (last) self.slots.deinit(self.allocator);
        self.unlock();
        if (last) self.unpin();
    }
};

pub const FocusRegistry = struct {
    state: *State,

    pub fn init(allocator: Allocator, io: Io) !FocusRegistry {
        const state = try allocator.create(State);
        state.* = .{ .allocator = allocator, .io = io };
        return .{ .state = state };
    }

    pub fn deinit(self: *FocusRegistry) void {
        self.state.release(.registry);
        self.* = undefined;
    }

    pub fn allocate(self: *const FocusRegistry) !FocusHandle {
        const state = self.state;
        state.lock();
        defer state.unlock();
        const index = if (state.free_head != 0) blk: {
            const i = state.free_head - 1;
            const slot = &state.slots.items[i];
            state.free_head = slot.next;
            slot.* = .{ .generation = slot.generation };
            break :blk i;
        } else blk: {
            if (state.slots.items.len >= std.math.maxInt(u32)) return error.OutOfMemory;
            try state.slots.append(state.allocator, .{});
            break :blk state.slots.items.len - 1;
        };
        state.strong += 1;
        return .{ .id = FocusId.init(index, state.slots.items[index].generation), .state = state };
    }

    pub fn get(self: *const FocusRegistry, id: FocusId) ?FocusHandle {
        return self.state.get(id);
    }
    pub fn weak(self: *const FocusRegistry, id: FocusId) WeakFocusHandle {
        return self.state.weak(id);
    }

    /// Drain in final-release order. Caller frees the slice with the registry
    /// allocator. On allocation failure the queue remains unchanged.
    pub fn reclaimDropped(self: *const FocusRegistry) ![]FocusId {
        const state = self.state;
        state.lock();
        defer state.unlock();
        const ids = try state.allocator.alloc(FocusId, state.dropped_count);
        state.reclaim(ids);
        return ids;
    }

    /// App's allocation-free alternative to reclaimDropped. Windows carry
    /// generational IDs, so the slots themselves record which handles were
    /// retired. No registry lock is held while calling window hooks.
    pub inline fn retireDropped(self: *const FocusRegistry) bool {
        if (self.state.dropped_head.load(.acquire) == 0) return false;
        return self.retirePending();
    }

    fn retirePending(self: *const FocusRegistry) bool {
        const state = self.state;
        state.lock();
        defer state.unlock();
        if (state.dropped_count == 0) return false;
        state.reclaim(null);
        return true;
    }

    /// A handle dropped by another thread after retirement is still in
    /// this generation. Its blur belongs to a later effect boundary.
    pub fn isRetired(self: *const FocusRegistry, id: FocusId) bool {
        const state = self.state;
        state.lock();
        defer state.unlock();
        const index = id.slotIndex();
        return index < state.slots.items.len and FocusId.init(index, state.slots.items[index].generation) != id;
    }
};

pub const FocusHandle = struct {
    id: FocusId,
    state: *State,
    tab_index: isize = 0,
    tab_stop: bool = false,

    pub fn clone(self: FocusHandle) FocusHandle {
        return self.state.get(self.id).?;
    }
    pub fn downgrade(self: FocusHandle) WeakFocusHandle {
        return self.state.weak(self.id);
    }
    pub fn eql(self: FocusHandle, other: anytype) bool {
        return self.id == other.id;
    }

    pub fn deinit(self: *FocusHandle) void {
        self.state.release(.{ .handle = self.id });
        self.* = undefined;
    }

    pub fn setTabIndex(self: *FocusHandle, index: isize) void {
        self.state.lock();
        defer self.state.unlock();
        self.state.lookup(self.id).?.tab_index = index;
        self.tab_index = index;
    }

    pub fn setTabStop(self: *FocusHandle, enabled: bool) void {
        self.state.lock();
        defer self.state.unlock();
        self.state.lookup(self.id).?.tab_stop = enabled;
        self.tab_stop = enabled;
    }

    /// Moves this owner into the result, without increasing the handle count.
    pub fn tabIndex(self: FocusHandle, index: isize) FocusHandle {
        var result = self;
        result.setTabIndex(index);
        return result;
    }

    /// Moves this owner into the result.
    pub fn tabStop(self: FocusHandle, enabled: bool) FocusHandle {
        var result = self;
        result.setTabStop(enabled);
        return result;
    }

    /// Window validates the registry and coordinates native composition.
    /// Low-level users can still pass the standalone WindowFocus.
    pub fn focus(self: FocusHandle, window: anytype) if (@TypeOf(window.*) == WindowFocus) void else anyerror!void {
        if (comptime @TypeOf(window.*) == WindowFocus) return window.focus(self);
        return window.focus(&self, window.app);
    }
    fn belongsTo(self: FocusHandle, window: anytype) bool {
        if (comptime @TypeOf(window.*) == WindowFocus) return self.state == window.registry.state;
        return self.state == window.app.focus_registry.state;
    }
    pub fn isFocused(self: FocusHandle, window: anytype) bool {
        return self.belongsTo(window) and self.id.isFocused(window);
    }
    pub fn containsFocused(self: FocusHandle, window: anytype, tree: anytype) bool {
        return self.belongsTo(window) and self.id.containsFocused(window, tree);
    }
    pub fn withinFocused(self: FocusHandle, window: anytype, tree: anytype) bool {
        return self.belongsTo(window) and self.id.withinFocused(window, tree);
    }
    pub fn contains(self: FocusHandle, other: FocusHandle, tree: anytype) bool {
        if (self.state != other.state) return false;
        if (comptime @hasDecl(@TypeOf(tree.*), "isFocusRendered")) {
            if (!self.belongsTo(tree)) return false;
        }
        return self.id.contains(other.id, tree);
    }
    pub fn isRendered(self: FocusHandle, tree: anytype) bool {
        if (comptime @hasDecl(@TypeOf(tree.*), "isFocusRendered")) return tree.isFocusRendered(&self);
        return tree.focusableNodeId(self.id) != null;
    }

    /// Send an action to the node which rendered this handle.
    pub fn dispatchAction(self: FocusHandle, action: Action, tree: anytype) !void {
        if (comptime @hasDecl(@TypeOf(tree.*), "dispatchActionIn")) return tree.dispatchActionIn(&self, action);
        const target = tree.focusableNodeId(self.id) orelse return;
        try tree.dispatchActionOnNode(target, action);
    }

    pub fn format(self: FocusHandle, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("FocusHandle({d})", .{@backingInt(self.id)});
    }
};

pub const WeakFocusHandle = struct {
    id: FocusId,
    state: *State,

    pub fn upgrade(self: WeakFocusHandle) ?FocusHandle {
        return self.state.get(self.id);
    }
    pub fn clone(self: WeakFocusHandle) WeakFocusHandle {
        return self.state.weak(self.id);
    }
    pub fn eql(self: WeakFocusHandle, other: anytype) bool {
        return self.id == other.id;
    }

    pub fn deinit(self: *WeakFocusHandle) void {
        self.state.unpin();
        self.* = undefined;
    }
};

/// Use a view's focusHandle method directly, or read it through an Entity.
pub fn focusHandle(view: anytype, cx: anytype) FocusHandle {
    const T = switch (@typeInfo(@TypeOf(view))) {
        .pointer => |p| p.child,
        else => @TypeOf(view),
    };
    if (comptime std.meta.hasFn(T, "focusHandle")) return view.focusHandle(cx);
    return view.read(cx).focusHandle(cx);
}

pub const FocusGeneration = enum(u64) {
    initial = 0,
    _,

    fn advance(self: *FocusGeneration) void {
        self.* = @fromBackingInt(@backingInt(self.*) +% 1);
    }
};

pub const FocusOutEvent = struct {
    blurred: WeakFocusHandle,
    pub fn deinit(self: *FocusOutEvent) void {
        self.blurred.deinit();
    }
};

pub const WindowFocusEvent = struct {
    previous_focus_path: []const FocusId,
    current_focus_path: []const FocusId,

    fn leaf(path: []const FocusId) ?FocusId {
        return if (path.len == 0) null else path[path.len - 1];
    }

    pub fn gainedFocus(self: WindowFocusEvent, id: FocusId) bool {
        return leaf(self.previous_focus_path) != id and leaf(self.current_focus_path) == id;
    }
    pub fn lostFocus(self: WindowFocusEvent, id: FocusId) bool {
        return leaf(self.previous_focus_path) == id and leaf(self.current_focus_path) != id;
    }
    pub fn isFocusIn(self: WindowFocusEvent, id: FocusId) bool {
        return !containsId(self.previous_focus_path, id) and containsId(self.current_focus_path, id);
    }
    /// Caller owns the returned weak handle.
    pub fn focusOut(self: WindowFocusEvent, id: FocusId, registry: *const FocusRegistry) ?FocusOutEvent {
        if (!containsId(self.previous_focus_path, id) or containsId(self.current_focus_path, id)) return null;
        return .{ .blurred = registry.weak(leaf(self.previous_focus_path).?) };
    }
};

fn containsId(ids: []const FocusId, id: FocusId) bool {
    return std.mem.findScalar(FocusId, ids, id) != null;
}

/// Main-thread state owned by the window. Its registry and hook contexts
/// must remain valid until the window is destroyed.
pub const WindowFocus = struct {
    allocator: Allocator,
    registry: *const FocusRegistry,
    hooks: Hooks,
    current: ?FocusId = null,
    enabled: bool = true,
    generation: FocusGeneration = .initial,
    lost_path: []const FocusId = &.{},
    listeners: Listeners,
    lost_listeners: LostListeners,
    activations: std.ArrayList(subscriptions.Activation) = .empty,

    /// Bridges to native views, the pending input timer and redraw scheduling.
    pub const Hooks = struct {
        context: ?*anyopaque = null,
        end_composition_before_focus: ?*const fn (?*anyopaque, FocusId) void = null,
        sync_native_view_focus: ?*const fn (?*anyopaque, ?FocusId) void = null,
        clear_pending_keystrokes: ?*const fn (?*anyopaque) void = null,
        refresh: ?*const fn (?*anyopaque) void = null,
    };

    pub const Listener = struct {
        context: ?*anyopaque = null,
        callback: union(enum) {
            any: *const fn (?*anyopaque, WindowFocusEvent, *WindowFocus) bool,
            enter: struct { id: FocusId, call: *const fn (?*anyopaque, *WindowFocus) void },
            leave: struct { id: FocusId, call: *const fn (?*anyopaque, *const FocusOutEvent, *WindowFocus) void },
        },
        release: ?*const fn (?*anyopaque) void = null,

        pub fn deinit(self: *Listener) void {
            if (self.release) |drop| drop(self.context);
        }

        fn visit(args: anytype, self: *Listener) bool {
            switch (self.callback) {
                .any => |call| return call(self.context, args.event, args.window),
                .enter => |cb| if (args.event.isFocusIn(cb.id)) cb.call(self.context, args.window),
                .leave => |cb| {
                    var event = args.event.focusOut(cb.id, args.window.registry) orelse return true;
                    defer event.deinit();
                    cb.call(self.context, &event, args.window);
                },
            }
            return true;
        }
    };

    pub const LostListener = struct {
        context: ?*anyopaque = null,
        call: *const fn (?*anyopaque, *WindowFocus) bool,
        release: ?*const fn (?*anyopaque) void = null,

        pub fn deinit(self: *LostListener) void {
            if (self.release) |drop| drop(self.context);
        }
        fn visit(window: *WindowFocus, self: *LostListener) bool {
            return self.call(self.context, window);
        }
    };

    const Listeners = subscriptions.SingleSubscriberSet(Listener);
    const LostListeners = subscriptions.SingleSubscriberSet(LostListener);

    pub fn init(allocator: Allocator, registry: *const FocusRegistry, hooks: Hooks) !WindowFocus {
        var listeners = try Listeners.init(allocator);
        errdefer listeners.deinit();
        return .{ .allocator = allocator, .registry = registry, .hooks = hooks, .listeners = listeners, .lost_listeners = try LostListeners.init(allocator) };
    }

    pub fn deinit(self: *WindowFocus) void {
        for (self.activations.items) |*token| token.deinit();
        self.activations.deinit(self.allocator);
        self.lost_listeners.deinit();
        self.listeners.deinit();
        self.* = undefined;
    }

    pub fn hasFocusIn(self: *const WindowFocus, ids: []const FocusId) bool {
        return containsId(ids, self.current orelse return false);
    }
    pub fn focusGeneration(self: *const WindowFocus) FocusGeneration {
        return self.generation;
    }
    pub fn focused(self: *const WindowFocus) ?FocusHandle {
        return self.registry.get(self.current orelse return null);
    }

    /// Only valid during a lost listener. Skip the former leaf and find
    /// the nearest live ancestor still present in the rendered frame.
    pub fn focusLostRestoreTarget(self: *const WindowFocus, tree: anytype) ?FocusHandle {
        var n = self.lost_path.len;
        while (n > 1) {
            n -= 1;
            const id = self.lost_path[n - 1];
            if (tree.focusableNodeId(id) == null) continue;
            if (self.registry.get(id)) |handle| return handle;
        }
        return null;
    }

    pub fn focus(self: *WindowFocus, handle: FocusHandle) void {
        if (!self.enabled or self.current == handle.id) return;
        const h = self.hooks;
        if (h.end_composition_before_focus) |call| call(h.context, handle.id);
        self.current = handle.id;
        if (h.sync_native_view_focus) |call| call(h.context, self.current);
        self.generation.advance();
        if (h.clear_pending_keystrokes) |call| call(h.context);
        if (h.refresh) |call| call(h.context);
    }

    pub fn blur(self: *WindowFocus) void {
        const h = self.hooks;
        if (h.clear_pending_keystrokes) |call| call(h.context);
        if (!self.enabled) return;
        if (self.current != null) self.generation.advance();
        self.current = null;
        if (h.sync_native_view_focus) |call| call(h.context, null);
        if (h.refresh) |call| call(h.context);
    }

    pub fn disableFocus(self: *WindowFocus) void {
        self.blur();
        self.enabled = false;
    }

    pub fn focusNext(self: *WindowFocus, tabs: *TabStopMap) void {
        if (!self.enabled) return;
        var handle = tabs.next(self.current) orelse return;
        defer handle.deinit();
        self.focus(handle);
    }

    pub fn focusPrev(self: *WindowFocus, tabs: *TabStopMap) void {
        if (!self.enabled) return;
        var handle = tabs.prev(self.current) orelse return;
        defer handle.deinit();
        self.focus(handle);
    }

    /// Low-level registration. Activate the returned token after this update.
    pub fn newFocusListener(self: *WindowFocus, listener: Listener) !subscriptions.Pending {
        return self.listeners.insertPending(listener);
    }

    pub fn newFocusLostListener(self: *WindowFocus, listener: LostListener) !subscriptions.Pending {
        return self.lost_listeners.insertPending(listener);
    }

    fn deferListener(self: *WindowFocus, listener: Listener) !subscriptions.Subscription {
        try self.activations.ensureUnusedCapacity(self.allocator, 1);
        const pending = try self.newFocusListener(listener);
        self.activations.appendAssumeCapacity(pending.activation);
        return pending.subscription;
    }

    /// Activate these registrations at the end of the current update.
    pub fn activatePending(self: *WindowFocus) void {
        for (self.activations.items) |*token| token.activate();
        self.activations.clearRetainingCapacity();
    }

    pub fn onFocusIn(self: *WindowFocus, handle: FocusHandle, context: ?*anyopaque, call: *const fn (?*anyopaque, *WindowFocus) void) !subscriptions.Subscription {
        return self.deferListener(.{ .context = context, .callback = .{ .enter = .{ .id = handle.id, .call = call } } });
    }

    /// The event is borrowed. Clone its blurred handle to keep it.
    pub fn onFocusOut(self: *WindowFocus, handle: FocusHandle, context: ?*anyopaque, call: *const fn (?*anyopaque, *const FocusOutEvent, *WindowFocus) void) !subscriptions.Subscription {
        return self.deferListener(.{ .context = context, .callback = .{ .leave = .{ .id = handle.id, .call = call } } });
    }

    /// Paths are root-to-leaf snapshots, independent of callbacks. The return
    /// value excludes changes from lost-focus fallback to avoid redraw loops.
    pub fn dispatchFocusEvents(self: *WindowFocus, previous: []const FocusId, previous_active: bool, current: []const FocusId, current_active: bool) !?FocusId {
        if (previous_active == current_active and std.mem.eql(FocusId, previous, current)) return self.current;
        if (previous.len != 0 and current.len == 0) {
            const saved = self.lost_path;
            self.lost_path = previous;
            defer self.lost_path = saved;
            try self.lost_listeners.retain(self, LostListener.visit);
        }
        const before = self.current;
        const event: WindowFocusEvent = .{
            .previous_focus_path = if (previous_active) previous else &.{},
            .current_focus_path = if (current_active) current else &.{},
        };
        try self.listeners.retain(.{ .event = event, .window = self }, Listener.visit);
        return before;
    }
};

const testing = std.testing;
const alloc = testing.allocator;
test "focus release, non-resurrection, generation reuse and handles outliving their registry" {
    var registry = try FocusRegistry.init(alloc, testing.io);
    var handle = (try registry.allocate()).tabIndex(2).tabStop(true);
    var survivor = try registry.allocate();
    var weak = handle.downgrade();
    defer weak.deinit();
    const id = handle.id;
    var retained = handle.clone();
    handle.deinit();
    var upgraded = weak.upgrade().?;
    try testing.expect(upgraded.eql(retained) and upgraded.tab_stop and upgraded.tab_index == 2);
    upgraded.deinit();
    const Worker = struct {
        fn release(owner: FocusHandle) void {
            var current = owner;
            current.deinit();
        }
    };
    if (@import("builtin").single_threaded) {
        retained.deinit();
    } else {
        const thread = try std.Thread.spawn(.{}, Worker.release, .{retained});
        thread.join();
    }
    try testing.expect(weak.upgrade() == null and registry.get(id) == null);
    const dropped = try registry.reclaimDropped();
    defer alloc.free(dropped);
    try testing.expectEqualSlices(FocusId, &.{id}, dropped);
    var replacement = try registry.allocate();
    try testing.expect(id != replacement.id and id.slotIndex() == replacement.id.slotIndex());
    try testing.expect(weak.upgrade() == null and !replacement.tab_stop);
    replacement.deinit();
    var surviving_weak = survivor.downgrade();
    defer surviving_weak.deinit();
    registry.deinit();
    var last = surviving_weak.upgrade().?;
    survivor.deinit();
    last.deinit();
    try testing.expect(surviving_weak.upgrade() == null);
}

test "window generation, deferred listeners, activation paths and focus restoration" {
    var registry = try FocusRegistry.init(alloc, testing.io);
    defer registry.deinit();
    var ancestor = (try registry.allocate()).tabStop(true);
    defer ancestor.deinit();
    var missing = try registry.allocate();
    defer missing.deinit();
    var child = (try registry.allocate()).tabStop(true);
    defer child.deinit();

    const Events = struct {
        ancestor: FocusId,
        child: FocusId,
        cleared: usize = 0,
        synced: usize = 0,
        refreshed: usize = 0,
        composition: usize = 0,
        entries: usize = 0,
        exits: usize = 0,
        gains: usize = 0,
        losses: usize = 0,
        restored: bool = false,

        fn get(ptr: ?*anyopaque) *@This() {
            return @ptrCast(@alignCast(ptr.?));
        }
        fn clear(ptr: ?*anyopaque) void {
            get(ptr).cleared += 1;
        }
        fn sync(ptr: ?*anyopaque, _: ?FocusId) void {
            get(ptr).synced += 1;
        }
        fn refresh(ptr: ?*anyopaque) void {
            get(ptr).refreshed += 1;
        }
        fn end(ptr: ?*anyopaque, _: FocusId) void {
            get(ptr).composition += 1;
        }
        fn enter(ptr: ?*anyopaque, _: *WindowFocus) void {
            get(ptr).entries += 1;
        }
        fn leave(ptr: ?*anyopaque, event: *const FocusOutEvent, _: *WindowFocus) void {
            if (event.blurred.id == get(ptr).child) get(ptr).exits += 1;
        }
        fn listener(ptr: ?*anyopaque, event: WindowFocusEvent, _: *WindowFocus) bool {
            const state = get(ptr);
            if (event.gainedFocus(state.child)) state.gains += 1;
            if (event.lostFocus(state.child)) state.losses += 1;
            return true;
        }
        pub fn focusableNodeId(self: *@This(), id: FocusId) ?usize {
            return if (id == self.ancestor) 0 else null;
        }
        fn restore(ptr: ?*anyopaque, window: *WindowFocus) bool {
            const state = get(ptr);
            var handle = window.focusLostRestoreTarget(state) orelse return false;
            defer handle.deinit();
            handle.focus(window);
            state.restored = true;
            return false;
        }
    };
    var events = Events{ .ancestor = ancestor.id, .child = child.id };
    var window = try WindowFocus.init(alloc, &registry, .{
        .context = &events,
        .clear_pending_keystrokes = Events.clear,
        .sync_native_view_focus = Events.sync,
        .refresh = Events.refresh,
        .end_composition_before_focus = Events.end,
    });
    defer window.deinit();
    var incoming = try window.onFocusIn(ancestor, &events, Events.enter);
    defer incoming.deinit();
    var outgoing = try window.onFocusOut(ancestor, &events, Events.leave);
    defer outgoing.deinit();
    var any = try window.newFocusListener(.{ .context = &events, .callback = .{ .any = Events.listener } });
    defer any.deinit();
    var lost = try window.newFocusLostListener(.{ .context = &events, .call = Events.restore });
    defer lost.deinit();
    const full = &[_]FocusId{ ancestor.id, missing.id, child.id };
    _ = try window.dispatchFocusEvents(&.{}, true, full, true);
    try testing.expectEqual(0, events.entries);
    window.activatePending();
    any.activate();
    lost.activate();

    var tabs = TabStopMap.init(alloc);
    defer tabs.deinit();
    try tabs.insert(ancestor);
    try tabs.insert(child);
    window.focusNext(&tabs);
    const gen = window.focusGeneration();
    window.focus(ancestor);
    try testing.expect(gen == window.focusGeneration() and window.hasFocusIn(full));
    window.focusPrev(&tabs);
    try testing.expect(child.isFocused(&window));
    _ = try window.dispatchFocusEvents(&.{}, true, full, true);
    _ = try window.dispatchFocusEvents(full, true, full, false);
    _ = try window.dispatchFocusEvents(full, false, full, true);
    try testing.expectEqual(2, events.entries);
    try testing.expectEqual(1, events.exits);
    try testing.expectEqual(2, events.gains);
    try testing.expectEqual(1, events.losses);
    try testing.expect(window.focusLostRestoreTarget(&events) == null);
    window.blur();
    const before = try window.dispatchFocusEvents(full, true, &.{}, true);
    try testing.expectEqual(ancestor.id, before);
    try testing.expect(events.restored and window.focusLostRestoreTarget(&events) == null);
    try testing.expectEqual(2, events.exits);
    window.disableFocus();
    const disabled = window.focusGeneration();
    window.focusNext(&tabs);
    window.focus(child);
    window.blur();
    try testing.expect(disabled == window.focusGeneration() and window.current == null);
    try testing.expectEqual(3, events.composition);
    try testing.expectEqual(5, events.synced);
    try testing.expectEqual(5, events.refreshed);
    try testing.expectEqual(6, events.cleared);
}

fn exerciseFocus(gpa: Allocator) !void {
    var registry = try FocusRegistry.init(gpa, testing.io);
    defer registry.deinit();
    var window = try WindowFocus.init(gpa, &registry, .{});
    defer window.deinit();
    var tabs = TabStopMap.init(gpa);
    defer tabs.deinit();
    {
        var handle = try registry.allocate();
        defer handle.deinit();
        try tabs.beginGroup(-1);
        try tabs.insert(handle);
        try tabs.insert(handle);
    }
    try tabs.endGroup();
    tabs.clear();
    const dropped = try registry.reclaimDropped();
    defer gpa.free(dropped);
    try testing.expectEqual(1, dropped.len);
}

test "focus and tab map allocation failure cleanup" {
    try testing.checkAllAllocationFailures(alloc, exerciseFocus, .{});
}

test "focus retirement keeps FIFO generations through random slot reuse and failed snapshots" {
    var fail = testing.FailingAllocator.init(alloc, .{});
    const a = fail.allocator();
    var registry = try FocusRegistry.init(a, testing.io);
    defer registry.deinit();
    var rng = std.Random.DefaultPrng.init(0xcfa0_52a1_7644_1378 ^ @as(u64, testing.random_seed));
    var stale: [41]?WeakFocusHandle = @splat(null);
    defer for (&stale) |*weak| {
        if (weak.*) |*value| value.deinit();
    };
    for (0..12) |round| {
        try testing.expect(!registry.retireDropped());
        var handles: [stale.len]FocusHandle = undefined;
        var ids: [stale.len]FocusId = undefined;
        for (&handles) |*handle| handle.* = try registry.allocate();
        rng.random().shuffle(FocusHandle, &handles);
        for (&stale, &handles, &ids) |*weak, *handle, *id| {
            if (weak.*) |*old| {
                try testing.expect(old.upgrade() == null);
                old.deinit();
            }
            id.* = handle.id;
            weak.* = handle.downgrade();
            handle.deinit();
            try testing.expect(!registry.isRetired(id.*));
        }
        if (round % 2 == 0) {
            fail.fail_index = fail.alloc_index;
            try testing.expectError(error.OutOfMemory, registry.reclaimDropped());
            try testing.expect(registry.retireDropped());
            fail.fail_index = std.math.maxInt(usize);
        } else {
            const retired = try registry.reclaimDropped();
            defer a.free(retired);
            try testing.expectEqualSlices(FocusId, &ids, retired);
        }
        for (ids) |id| try testing.expect(registry.isRetired(id));
    }
}

test "focus weak pins survive concurrent table teardown and cannot resurrect a handle" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const Worker = struct {
        start: Io.Event = .unset,
        succeeded: bool = true,

        fn run(self: *@This(), owned: WeakFocusHandle) void {
            var weak = owned;
            defer weak.deinit();
            self.start.waitUncancelable(testing.io);
            var expired = false;
            for (0..512) |_| {
                var copy = weak.clone();
                defer copy.deinit();
                if (copy.upgrade()) |live| {
                    var temp = live;
                    temp.deinit();
                    if (expired) self.succeeded = false;
                } else expired = true;
            }
        }
    };
    var registry = try FocusRegistry.init(alloc, testing.io);
    var handle = try registry.allocate();
    var weak = handle.downgrade();
    var worker: Worker = .{};
    const thread = std.Thread.spawn(.{}, Worker.run, .{ &worker, weak }) catch |err| {
        weak.deinit();
        handle.deinit();
        registry.deinit();
        return err;
    };
    registry.deinit();
    worker.start.set(testing.io);
    handle.deinit();
    thread.join();
    try testing.expect(worker.succeeded);
}
