//! NSView subclass and publication boundary. Apache-2.0 Zig rewrite of
//! crates/gpui_platform_macos/src/window.rs and window/native_views.rs,
//! with the responsibilities of AccessKit macOS adapter.rs and subclass.rs.
const std = @import("std");
const a = @import("../a11y.zig");
const ns = @import("native.zig");
const objc = ns.objc;
const tree = @import("snapshot.zig");
const events = @import("events.zig");
const element = @import("element.zig");
const Id = ns.Id;
const Sel = ns.Sel;
const Snapshot = tree.Snapshot;
const QueuedEvents = events.QueuedEvents;
const Allocator = std.mem.Allocator;

extern fn objc_lookUpClass(name: [*:0]const u8) ?Id;
extern fn class_getMethodImplementation(cls: Id, selector: Sel) ?*const anyopaque;
extern fn objc_initWeak(slot: *?Id, object: ?Id) ?Id;
extern fn objc_destroyWeak(slot: *?Id) void;
extern fn objc_storeWeak(slot: *?Id, object: ?Id) ?Id;
extern fn objc_loadWeakRetained(slot: *?Id) ?Id;

// Main-thread writers build and diff outside this gate. The registry protects
// lookup through the instant a reader acquires its own snapshot reference.
// There is no reference from a native object back to the owning MacWindow.
var gate: std.c.os_unfair_lock = .{};
var head: ?*State = null;

fn lock() void {
    std.c.os_unfair_lock_lock(&gate);
}
fn unlock() void {
    std.c.os_unfair_lock_unlock(&gate);
}

const State = struct {
    allocator: Allocator,
    view: Id,
    base: Id,
    subclass: Id,
    element_class: Id,
    callbacks: a.A11yCallbacks,
    delivery: events.Delivery,
    snapshot: *Snapshot,
    active: bool = false,
    focused: bool = false,
    geometry: ns.Geometry,
    parent: ?Id = null,
    window: ?Id = null,
    next: ?*State = null,

    fn find(key: usize) ?*State {
        var next = head;
        while (next) |s| : (next = s.next) {
            if (@intFromPtr(s.view) == key) return s;
        }
        return null;
    }

    fn read(self: *State, e: *const tree.Entry) Read {
        return .{ .snapshot = self.snapshot.retain(), .entry = e, .view = self.view, .cached = self.geometry };
    }

    fn publish(self: *State, update: a.TreeUpdate, focused: bool) !QueuedEvents {
        const old = self.snapshot;
        const fresh = try Snapshot.init(self.allocator, self.view, self.element_class, update, focused, old);
        errdefer fresh.release();
        const batch = try QueuedEvents.diff(self.allocator, self.delivery, old, fresh);
        lock();
        self.snapshot = fresh;
        self.focused = focused;
        unlock();
        old.release();
        return batch;
    }
};

fn wakeNow(wake: ?a.Wake) void {
    if (wake) |w| w.call(w.context);
}

/// A single native request sees one immutable tree even if the window is
/// detached or another frame is published while the request is in flight.
pub const Read = struct {
    snapshot: *Snapshot,
    entry: *const tree.Entry,
    view: Id,
    cached: ns.Geometry,

    pub fn resolve(object: Id) ?Read {
        const key = tree.token(object).*;
        lock();
        defer unlock();
        const s = State.find(key.owner) orelse return null;
        const e = s.snapshot.find(key.id) orelse return null;
        if (!s.active or e.object != object) return null;
        return s.read(e);
    }

    fn fromView(view: Id) ?Read {
        var wake: ?a.Wake = null;
        defer wakeNow(wake);
        lock();
        defer unlock();
        const s = State.find(@intFromPtr(view)) orelse return null;
        if (!s.active) {
            // Defer the user hook until the activation and root are visible.
            // The portable queue itself never calls user code with wake null.
            var cb = s.callbacks;
            cb.wake = null;
            var initial = cb.activation() catch return null;
            initial.deinit();
            s.active = true;
            wake = s.callbacks.wake;
        }
        return s.read(&s.snapshot.entries[s.snapshot.root]);
    }

    pub fn deinit(self: Read) void {
        self.snapshot.release();
    }

    pub fn geometry(self: Read) ns.Geometry {
        if (ns.isMain()) {
            lock();
            const attached = State.find(@intFromPtr(self.view)) != null;
            unlock();
            if (attached) return .capture(self.view);
        }
        return self.cached;
    }

    pub fn host(self: Read, parent: bool) ?Id {
        lock();
        const s = State.find(@intFromPtr(self.view)) orelse {
            unlock();
            return null;
        };
        if (ns.isMain()) {
            unlock();
            if (parent) {
                if (ns.send(?Id, self.view, "accessibilityParent", .{})) |p| return p;
            }
            return ns.send(?Id, self.view, "window", .{});
        }
        const retained = if (parent) objc_loadWeakRetained(&s.parent) orelse objc_loadWeakRetained(&s.window) else objc_loadWeakRetained(&s.window);
        unlock();
        return objc.autorelease(retained orelse return null);
    }

    /// Serialize validation and queue insertion with removal. A wake may
    /// synchronously dispatch, publish a new tree, or destroy the adapter.
    pub fn dispatch(self: Read, target: *const tree.Entry, action: a.Action, data: ?a.ActionData) bool {
        var wake: ?a.Wake = null;
        defer wakeNow(wake);
        lock();
        defer unlock();
        const s = State.find(@intFromPtr(self.view)) orelse return false;
        if (target.node.disabled) return false;
        if (s.snapshot != self.snapshot) {
            // A paint can race the selector between reading its attributes
            // and queuing a press. A stable element may still receive that
            // action. Never reinterpret an edit against different text.
            const current = s.snapshot.find(target.id) orelse return false;
            const source = s.snapshot.find(self.entry.id) orelse return false;
            if (current.object != target.object or source.object != self.entry.object or
                current.node.disabled or current.node.role != target.node.role or
                !current.node.supportsAction(action)) return false;
            switch (action) {
                .set_text_selection, .replace_selected_text => return false,
                .click => if (target.node.selected != current.node.selected) return false,
                .expand, .collapse => if (target.node.expanded != current.node.expanded) return false,
                else => {},
            }
        }
        var cb = s.callbacks;
        cb.wake = null;
        cb.action(.{ .action = action, .target_node = target.id, .target_tree = self.snapshot.update.tree_id, .data = data }) catch return false;
        wake = s.callbacks.wake;
        return true;
    }
};

fn viewChildren(view: Id, _: Sel) callconv(.c) ?Id {
    const read = Read.fromView(view) orelse return null;
    defer read.deinit();
    if (read.entry.object) |root| return objc.array(&.{root}) catch null;
    return read.snapshot.collection(read.entry, .children);
}

fn viewFocus(view: Id, _: Sel) callconv(.c) ?Id {
    const read = Read.fromView(view) orelse return null;
    defer read.deinit();
    const focus = read.snapshot.focus() orelse return null;
    return ns.borrowed(focus.object.?);
}

fn viewHit(view: Id, _: Sel, screen: ns.Point) callconv(.c) ?Id {
    const read = Read.fromView(view) orelse return null;
    defer read.deinit();
    const point = read.geometry().devicePoint(screen) orelse return null;
    return ns.borrowed(read.snapshot.hit(read.entry, point) orelse return null);
}

fn superclass(view: Id, _: Sel) callconv(.c) ?Id {
    // Some custom views dispatch to super using [self superclass].
    lock();
    const base = if (State.find(@intFromPtr(view))) |s| s.base else ns.object_getClass(view);
    unlock();
    return ns.class_getSuperclass(base);
}

fn viewSubclass(base: Id) !Id {
    var buf: [80]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&buf, "ZGPUIAccessibilityView_{x}", .{@intFromPtr(base)}, 0) catch unreachable;
    if (objc_lookUpClass(name)) |cls| {
        if (ns.class_getSuperclass(cls) != base or class_getMethodImplementation(cls, ns.sel_registerName("accessibilityChildren")) != @as(*const anyopaque, @ptrCast(&viewChildren)))
            return error.SubclassNameCollision;
        return cls;
    }
    const cls = ns.objc_allocateClassPair(base, name, 0) orelse return error.SubclassRegistrationFailed;
    errdefer ns.objc_disposeClassPair(cls);
    try objc.addMethod(cls, "superclass", &superclass, "#@:");
    try objc.addMethod(cls, "accessibilityChildren", &viewChildren, "@@:");
    try objc.addMethod(cls, "accessibilityChildrenInNavigationOrder", &viewChildren, "@@:");
    try objc.addMethod(cls, "accessibilityFocusedUIElement", &viewFocus, "@@:");
    try objc.addMethod(cls, "accessibilityHitTest:", &viewHit, "@@:{CGPoint=dd}");
    ns.objc_registerClassPair(cls);
    return cls;
}

/// Move-only main-thread owner. Attach before the view is shown or focused.
/// The allocator, Io and Wake context must be safe for concurrent readers.
pub const Adapter = struct {
    state: *State,

    /// Retains view and clones callbacks. On failure no attachment is made.
    pub fn init(allocator: Allocator, view: Id, callbacks: a.A11yCallbacks, delivery: events.Delivery) !Adapter {
        ns.requireMain();
        if (!objc.flag(view, "isKindOfClass:", .{objc.class("NSView")})) return error.NotView;
        lock();
        const attached = State.find(@intFromPtr(view)) != null;
        unlock();
        if (attached) return error.AlreadyAttached;
        const base = ns.object_getClass(view);
        const subclass = try viewSubclass(base);
        const element_class = try element.register();
        const state = try allocator.create(State);
        errdefer allocator.destroy(state);
        // Construct the dormant root on the main thread. Activation remains
        // lazy, including when the first request comes from another thread.
        const snapshot = try Snapshot.init(allocator, view, element_class, callbacks.state.initial_tree, false, null);
        errdefer snapshot.release();
        const geometry = ns.Geometry.capture(view);
        const window = ns.send(?Id, view, "window", .{});
        const parent = ns.send(?Id, view, "accessibilityParent", .{});
        if (ns.object_getClass(view) != base) return error.ViewClassChanged;
        state.* = .{
            .allocator = allocator,
            .view = objc.retain(view),
            .base = base,
            .subclass = subclass,
            .element_class = element_class,
            .callbacks = callbacks.clone(),
            .delivery = delivery,
            .snapshot = snapshot,
            .geometry = geometry,
        };
        _ = objc_initWeak(&state.window, window);
        _ = objc_initWeak(&state.parent, parent);
        lock();
        state.next = head;
        head = state;
        unlock();
        // No ivars are added to the existing view.
        _ = ns.object_setClass(view, subclass);
        return .{ .state = state };
    }

    /// MacWindow entry point. Supply the live NSWindow after setContentView:.
    pub fn forWindow(allocator: Allocator, window: Id, callbacks: a.A11yCallbacks, delivery: events.Delivery) !Adapter {
        ns.requireMain();
        if (!objc.flag(window, "isKindOfClass:", .{objc.class("NSWindow")})) return error.NotWindow;
        const view = ns.send(?Id, window, "contentView", .{}) orelse return error.NoContentView;
        return init(allocator, view, callbacks, delivery);
    }

    pub fn isActive(self: Adapter) bool {
        lock();
        defer unlock();
        return self.state.active;
    }

    /// Retain the published frame for inspection on any thread. Does not
    /// activate the adapter. Deinit the returned update when finished.
    pub fn currentTree(self: Adapter) ?a.TreeUpdate {
        lock();
        defer unlock();
        return if (self.state.active) self.state.snapshot.update.clone() else null;
    }

    /// Update the cached transform for background readers after window moves,
    /// changes of backing scale, and changes of the view's coordinate system.
    pub fn refreshGeometry(self: Adapter) void {
        ns.requireMain();
        const s = self.state;
        const geometry = ns.Geometry.capture(s.view);
        const window = ns.send(?Id, s.view, "window", .{});
        const parent = ns.send(?Id, s.view, "accessibilityParent", .{});
        lock();
        defer unlock();
        s.geometry = geometry;
        _ = objc_storeWeak(&s.window, window);
        _ = objc_storeWeak(&s.parent, parent);
    }

    /// Borrows update. On failure the last complete frame remains published.
    pub fn updateIfActive(self: Adapter, update: a.TreeUpdate) !?QueuedEvents {
        ns.requireMain();
        if (!self.isActive()) return null;
        self.refreshGeometry();
        return try self.state.publish(update, self.state.focused);
    }

    /// Pass isKeyWindow && gpuiViewIsFirstResponder at both transition sites.
    pub fn updateViewFocusState(self: Adapter, focused: bool) !?QueuedEvents {
        ns.requireMain();
        const s = self.state;
        if (s.focused == focused) return null;
        if (!self.isActive()) {
            s.focused = focused;
            return null;
        }
        return try s.publish(s.snapshot.update, focused);
    }

    /// Detach before destroying the renderer or releasing MacWindow's views.
    /// Drop any newer isa overlays first, in reverse installation order.
    pub fn deinit(self: *Adapter) void {
        ns.requireMain();
        const s = self.state;
        self.* = undefined;
        if (ns.object_getClass(s.view) == s.subclass) _ = ns.object_setClass(s.view, s.base);
        lock();
        var cursor = &head;
        while (cursor.* != s) cursor = &cursor.*.?.next;
        cursor.* = s.next;
        unlock();
        objc_destroyWeak(&s.window);
        objc_destroyWeak(&s.parent);
        if (s.active) {
            s.callbacks.deactivation() catch |err| switch (err) {
                // No refresh can be queued under memory pressure. The UI
                // must still stop building frames for a detached view.
                error.OutOfMemory => s.callbacks.state.active.store(false, .seq_cst),
                error.WindowClosed => {},
            };
            s.delivery.destroy(s.snapshot);
        }
        s.snapshot.release();
        s.callbacks.deinit();
        objc.release(s.view);
        s.allocator.destroy(s);
    }
};
