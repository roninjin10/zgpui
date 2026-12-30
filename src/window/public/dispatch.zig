//! Zig rewrite under Apache-2.0 of the update and propagation boundaries
//! in crates/gpui/src/window.rs and window/dispatch.rs at 8033604e6b36.
const app = @import("../../app.zig");
const Window = @import("../../window.zig").Window;
const CreationScope = @import("../../window_context/routes.zig").CreationScope;

/// A callback may close its host, dispatch another event, or create an
/// entity. Keep the window leased until all listener snapshots are dropped.
/// Return the lease before flushing effects so observers can update it.
pub const Update = struct {
    window: *Window,
    owner: ?app.ApplicationHandle,
    acquired: bool,
    creation: ?CreationScope,

    pub fn init(w: *Window) Update {
        const cx = w.app;
        const host = w.host;
        const owner = if (host) |h| h.rt.owner.clone() else null;
        cx.startUpdate();
        const acquired = if (host) |h| !h.busy else false;
        if (acquired) host.?.busy = true;
        return .{
            .window = w,
            .owner = owner,
            .acquired = acquired,
            .creation = if (host) |h| CreationScope.init(cx, h.id) else null,
        };
    }

    pub fn deinit(self: *Update) void {
        _ = self.finish();
    }

    /// A direct draw returns a scene borrowed from the host. Closing in
    /// a deferred effect can invalidate that borrow even after painting
    /// succeeds. Query by ID while the App is still pinned.
    pub fn finish(self: *Update) bool {
        const cx = self.window.app;
        const id = if (self.acquired) self.window.host.?.id else null;
        if (self.creation) |creation| creation.deinit();
        if (self.acquired) self.window.host.?.leave();
        // leave may have destroyed the window.
        cx.finishUpdate();
        defer if (self.owner) |*owner| owner.deinit();
        const window_id = id orelse return true;
        const rt = cx.runtime orelse return false;
        return rt.lookup(window_id) != null;
    }
};

/// Keyboard paths pass propagation explicitly. Pointer and Div callbacks
/// also consult the window's mutable flags, so save both on reentrant input.
pub const Scope = struct {
    update: Update,
    previous: ?*bool,
    nested: bool,
    propagating: bool,
    pointer_default: bool,
    key_default: bool,
    callback_error: ?anyerror,

    pub fn init(w: *Window) Scope {
        const scope = Scope{
            .update = Update.init(w),
            .previous = w.app.active_propagation,
            .nested = w.dispatching,
            .propagating = w.pointer.propagating,
            .pointer_default = w.pointer.default_prevented,
            .key_default = w.keyboard.default_prevented,
            .callback_error = w.interactions.callback_error,
        };
        w.dispatching = true;
        w.interactions.callback_error = null;
        w.app.active_propagation = &w.pointer.propagating;
        return scope;
    }

    pub fn deinit(self: *Scope) void {
        const w = self.update.window;
        const cx = w.app;
        // A second failure (e.g. an allocation while taking a listener
        // snapshot) can prevent the ordinary checkCallbacks call.
        w.interactions.checkCallbacks() catch |err| cx.recordEffectError(err);
        w.interactions.callback_error = self.callback_error;
        cx.active_propagation = self.previous;
        w.dispatching = self.nested;
        if (self.nested) {
            w.pointer.propagating = self.propagating;
            w.pointer.default_prevented = self.pointer_default;
            w.keyboard.default_prevented = self.key_default;
        }
        self.update.deinit();
    }
};
