//! Comptime delegates for crates/gpui_macros/src/derive_app_context.rs
//! and derive_window_context.rs. Zig rewrite under Apache-2.0.
const app = @import("../app.zig");
const App = app.App;
const Window = @import("../window.zig").Window;
const gp = @import("../application.zig");
const e = @import("../entity.zig");
const capture = @import("../window_context/callback.zig").capture;
const access = @import("access.zig");

fn validField(comptime C: type, comptime field: []const u8, comptime T: type) bool {
    return @typeInfo(C) == .@"struct" and @hasField(C, field) and @FieldType(C, field) == *T;
}

/// Check the same constraints as DeriveAppContext without instantiating it.
pub fn canDeriveAppContext(comptime C: type, comptime app_field: []const u8) bool {
    return validField(C, app_field, App);
}

/// Both fields must be non-optional, single-item mutable pointers.
pub fn canDeriveWindowContext(comptime C: type, comptime app_field: []const u8, comptime window_field: []const u8) bool {
    return canDeriveAppContext(C, app_field) and validField(C, window_field, Window);
}

/// Declare `pub const gpui_context = DeriveAppContext(@This(), "owner");`
/// on the containing type. Its methods can also be exported individually.
pub fn DeriveAppContext(comptime C: type, comptime app_field: []const u8) type {
    if (!canDeriveAppContext(C, app_field))
        @compileError(@typeName(C) ++ " needs a *App field named " ++ app_field);
    return access.Direct(C, app_field);
}

/// The window is already borrowed. Re-entering it by handle would fail
/// with WindowBusy, and routing by entity could select a different window.
pub fn DeriveWindowContext(comptime C: type, comptime app_field: []const u8, comptime window_field: []const u8) type {
    const A = DeriveAppContext(C, app_field);
    if (!validField(C, window_field, Window))
        @compileError(@typeName(C) ++ " needs a *Window field named " ++ window_field);
    return struct {
        pub const borrow = A.borrow;
        pub const borrowMut = A.borrowMut;
        pub const readApp = A.readApp;
        pub const updateApp = A.updateApp;

        pub fn Result(comptime R: type) type {
            return R;
        }

        fn window(cx: *const C) *Window {
            const w = @field(cx, window_field);
            if (w.app != borrow(cx)) @panic("window belongs to a different application");
            return w;
        }

        pub fn windowHandle(cx: *const C) gp.AnyWindowHandle {
            const w = window(cx);
            if (w.windowHandle()) |handle| return handle;
            // During the root builder only the ID is known.
            const host = w.host orelse @panic("an unhosted window has no window handle");
            return .{ .id = host.id, .root_type = .of(void) };
        }

        pub fn updateContextWindow(cx: *C, cb: anytype) @TypeOf(e.invoke(cb, .{ window(cx), borrowMut(cx) })) {
            return e.invoke(cb, .{ window(cx), borrowMut(cx) });
        }

        pub fn updateWindowEntity(cx: *C, handle: anytype, cb: anytype) anyerror!@import("../element/common.zig").Payload(@TypeOf(e.invoke(cb, .{
            @as(*@TypeOf(handle.*).Value, undefined), @as(*Window, undefined), @as(*app.Context(@TypeOf(handle.*).Value), undefined),
        }))) {
            const T = @TypeOf(handle.*).Value;
            const callback = capture(cb);
            const Update = struct {
                w: *Window,
                f: @TypeOf(callback),
                pub fn call(self: @This(), value: *T, context: *app.Context(T)) @TypeOf(self.f.run(.{ value, self.w, context })) {
                    return self.f.run(.{ value, self.w, context });
                }
            };
            return borrowMut(cx).updateEntity(handle, Update{ .w = window(cx), .f = callback });
        }
    };
}
