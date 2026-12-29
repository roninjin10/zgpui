//! Zig rewrite under Apache-2.0 of the EventEmitter association in
//! crates/gpui/src/gpui.rs and its use by app.rs and app/context.rs.
const access = @import("access.zig");
const app = @import("../app.zig");
const e = @import("../entity.zig");
const Subscription = @import("../subscription.zig").Subscription;

/// An entity can emit several unrelated event types. Use a tuple of
/// types, e.g. `pub const gpui_events = .{ Changed, Closed };`.
pub fn isEventEmitter(comptime T: type, comptime E: type) bool {
    if (!access.container(T) or !@hasDecl(T, "gpui_events")) return false;
    const events = T.gpui_events;
    const info = @typeInfo(@TypeOf(events));
    if (info != .@"struct" or !info.@"struct".is_tuple) return false;
    var found = false;
    inline for (events) |Event| {
        if (@TypeOf(Event) != type) return false;
        if (Event == E) found = true;
    }
    return found;
}

/// Checked event operations. No registry or dynamic type tags beyond
/// those already used by App are needed for the marker.
pub fn EventEmitter(comptime T: type, comptime E: type) type {
    if (!isEventEmitter(T, E)) @compileError(@typeName(T) ++ " does not declare " ++ @typeName(E) ++ " in gpui_events");
    return struct {
        pub fn emit(cx: *app.Context(T), event: E) !void {
            try cx.emit(event);
        }

        /// Preserve the callback signature of App, Context(U) or the
        /// supplied adapter. Only a successful registration owns cb.
        pub fn subscribe(cx: anytype, handle: *const e.Entity(T), cb: anytype) !Subscription {
            return cx.subscribe(handle, E, cb);
        }
    };
}
