//! Actions and thread-safe adapter callbacks. Zig rewrite under Apache-2.0
//! of crates/gpui/src/window/a11y.rs and the callback and action paths in
//! window.rs and platform.rs at 8033604e6b36.
const std = @import("std");
const types = @import("types.zig");
const tree = @import("tree.zig");
const input = @import("../interactive.zig");
const focus = @import("../focus.zig");
const Allocator = std.mem.Allocator;

/// Transient UI-thread context. The window and app are the same references
/// received by listeners, mouse dispatch and refresh.
pub const DispatchContext = struct {
    window: *anyopaque,
    app: *anyopaque,
    window_focus: ?*focus.WindowFocus = null,
    dispatch_event: ?*const fn (*anyopaque, input.PlatformInput, *anyopaque) void = null,
    refresh: ?*const fn (*anyopaque, *anyopaque) void = null,
};

/// Ownership transfers on successful registration. Release runs exactly once
/// on rollback, replacement, next active frame or window destruction.
pub const A11yActionListener = struct {
    context: ?*anyopaque = null,
    call: *const fn (?*anyopaque, ?*const types.ActionData, *anyopaque, *anyopaque) void,
    release: ?*const fn (?*anyopaque) void = null,

    pub fn deinit(self: *A11yActionListener) void {
        if (self.release) |drop| drop(self.context);
        self.* = undefined;
    }
};

pub const Registration = struct { action: types.Action, listener: A11yActionListener };
pub const List = std.ArrayList(Registration);

pub fn destroyList(list: *List, allocator: Allocator) void {
    for (list.items) |*reg| reg.listener.deinit();
    list.deinit(allocator);
}

/// A missing focus handle means the element has gone away since paint.
pub fn dispatchDefault(
    action: types.Action,
    bounds: ?types.Bounds,
    focus_id: ?focus.FocusId,
    cx: DispatchContext,
) bool {
    switch (action) {
        .click => {
            const dispatch = cx.dispatch_event orelse return false;
            const center = (bounds orelse return false).center();
            dispatch(cx.window, .{ .mouse_down = .{ .position = center, .click_count = 1 } }, cx.app);
            dispatch(cx.window, .{ .mouse_up = .{ .position = center, .click_count = 1 } }, cx.app);
        },
        .focus => {
            const window_focus = cx.window_focus orelse return false;
            var handle = window_focus.registry.get(focus_id orelse return false) orelse return false;
            defer handle.deinit();
            window_focus.focus(handle);
        },
        .blur => (cx.window_focus orelse return false).blur(),
        else => return false,
    }
    return true;
}

pub const Event = union(enum) {
    activation,
    deactivation,
    action: types.ActionRequest,

    pub fn deinit(self: *Event, allocator: Allocator) void {
        if (self.* == .action) self.action.deinit(allocator);
    }
};

/// A wake hook schedules UI-thread draining. The context must be thread safe
/// and live as long as the adapter handle. Never called while holding the lock.
pub const Wake = struct {
    context: ?*anyopaque = null,
    call: *const fn (?*anyopaque) void,
};

/// A single FIFO keeps actions ordered across activation transitions. The UI
/// thread owns one reference and closes the queue before releasing it.
pub const CallbackState = struct {
    allocator: Allocator,
    io: std.Io,
    refs: std.atomic.Value(usize) = .init(1),
    active: std.atomic.Value(bool) = .init(false),
    mutex: std.Io.Mutex = .init,
    closed: bool = false,
    events: std.ArrayList(Event) = .empty,
    initial_tree: tree.TreeUpdate,

    pub fn init(allocator: Allocator, io: std.Io, title: ?[]const u8) !*CallbackState {
        const shared = try allocator.create(CallbackState);
        errdefer allocator.destroy(shared);
        var builder = tree.A11yNodeBuilder.init(allocator);
        defer builder.deinit();
        try builder.beginFrame(title, null);
        shared.* = .{ .allocator = allocator, .io = io, .initial_tree = try builder.finalize() };
        return shared;
    }

    pub fn retain(self: *CallbackState, wake: ?Wake) A11yCallbacks {
        _ = self.refs.fetchAdd(1, .monotonic);
        return .{ .state = self, .wake = wake };
    }

    fn release(self: *CallbackState) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.initial_tree.deinit();
        self.allocator.destroy(self);
    }

    pub fn close(self: *CallbackState) void {
        self.mutex.lockUncancelable(self.io);
        self.closed = true;
        self.active.store(false, .seq_cst);
        var pending = self.events;
        self.events = .empty;
        self.mutex.unlock(self.io);
        for (pending.items) |*event| event.deinit(self.allocator);
        pending.deinit(self.allocator);
        self.release();
    }

    pub fn take(self: *CallbackState) std.ArrayList(Event) {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const pending = self.events;
        self.events = .empty;
        return pending;
    }
};

/// The adapter owns this handle, including one reference to the initial tree.
/// Separate clones can post concurrently using a thread-safe allocator and Io.
/// A detached adapter reports WindowClosed instead of touching a dead window.
pub const A11yCallbacks = struct {
    state: *CallbackState,
    wake: ?Wake,

    pub fn clone(self: A11yCallbacks) A11yCallbacks {
        return self.state.retain(self.wake);
    }

    pub fn deinit(self: *A11yCallbacks) void {
        self.state.release();
        self.* = undefined;
    }

    fn enqueue(self: A11yCallbacks, event: Event) !void {
        const state = self.state;
        {
            state.mutex.lockUncancelable(state.io);
            defer state.mutex.unlock(state.io);
            if (state.closed) return error.WindowClosed;
            try state.events.ensureUnusedCapacity(state.allocator, 1);
            const owned: Event = switch (event) {
                .activation, .deactivation => blk: {
                    state.active.store(event == .activation, .seq_cst);
                    break :blk event;
                },
                .action => |request| .{ .action = try request.clone(state.allocator) },
            };
            state.events.appendAssumeCapacity(owned);
        }
        if (self.wake) |wake| wake.call(wake.context);
    }

    /// Return a root-only tree immediately and schedule a full refresh.
    pub fn activation(self: A11yCallbacks) !tree.TreeUpdate {
        try self.enqueue(.activation);
        return self.state.initial_tree.clone();
    }

    pub fn deactivation(self: A11yCallbacks) !void {
        try self.enqueue(.deactivation);
    }

    pub fn action(self: A11yCallbacks, request: types.ActionRequest) !void {
        try self.enqueue(.{ .action = request });
    }
};
