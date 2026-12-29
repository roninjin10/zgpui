//! Scoped and direct application access. Zig rewrite under Apache-2.0 of
//! crates/gpui/src/gpui.rs, app.rs, app/context.rs and app/async_context.rs.
const std = @import("std");
const app = @import("../app.zig");
const App = app.App;
const gp = @import("../application.zig");
const e = @import("../entity.zig");
const wc = @import("../window_context.zig");
const Window = @import("../window.zig").Window;
const capture = @import("../window_context/callback.zig").capture;
const Payload = @import("../element/common.zig").Payload;

pub fn Pointer(comptime C: type) type {
    return if (@typeInfo(C) == .pointer) C else *C;
}

pub fn Child(comptime C: type) type {
    return @typeInfo(Pointer(C)).pointer.child;
}

pub fn container(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => true,
        else => false,
    };
}

fn single(comptime P: type) bool {
    const p = @typeInfo(Pointer(P)).pointer;
    return p.size == .one and !p.attrs.@"allowzero" and !p.attrs.@"volatile" and container(p.child);
}

// Context(T) exposes borrowMut and its handle, but has no immutable
// borrow method. Recognize the actual specialization, never arbitrary
// structs with an 'app' field.
fn isEntityContext(comptime C: type) bool {
    if (@typeInfo(C) != .@"struct" or !@hasField(C, "handle")) return false;
    const H = @FieldType(C, "handle");
    if (@typeInfo(H) != .pointer) return false;
    const V = std.meta.Child(H);
    return container(V) and @hasDecl(V, "Value") and @TypeOf(V.Value) == type and C == app.Context(V.Value);
}

pub fn Direct(comptime C: type, comptime field: ?[]const u8) type {
    return struct {
        pub fn borrow(cx: *const C) *const App {
            return if (field) |name| @field(cx, name) else cx;
        }

        pub fn borrowMut(cx: *C) *App {
            return if (field) |name| @field(cx, name) else cx;
        }

        pub fn readApp(cx: *const C, callback: anytype) @TypeOf(e.invoke(callback, .{@This().borrow(cx)})) {
            return e.invoke(callback, .{@This().borrow(cx)});
        }

        pub fn updateApp(cx: *C, callback: anytype) @TypeOf(@This().borrowMut(cx).update(callback)) {
            return @This().borrowMut(cx).update(callback);
        }
    };
}

// The older three-argument application.AsyncWindowContext owns a weak
// app handle. Keep the owner pinned only inside each operation.
const LegacyWindow = struct {
    const C = gp.AsyncWindowContext;

    pub fn readApp(cx: *const C, cb: anytype) @TypeOf(cx.app_handle.readApp(cb)) {
        return cx.app_handle.readApp(cb);
    }

    pub fn updateApp(cx: *const C, cb: anytype) @TypeOf(cx.app_handle.updateApp(cb)) {
        return cx.app_handle.updateApp(cb);
    }

    fn scoped(cx: *const C) !wc.WindowContext {
        if (cx.app_handle.cell == null) return error.Released;
        return .fromAsync(cx);
    }

    pub fn updateForEntityCreation(cx: *const C, cb: anytype) @TypeOf(@as(*const wc.WindowContext, undefined).updateForEntityCreation(cb)) {
        var context = try scoped(cx);
        defer context.deinit();
        return context.updateForEntityCreation(cb);
    }

    pub fn windowHandle(cx: *const C) gp.AnyWindowHandle {
        return cx.window;
    }

    pub fn updateContextWindow(cx: *const C, cb: anytype) @TypeOf(@as(*const wc.WindowContext, undefined).updateContextWindow(cb)) {
        var context = try scoped(cx);
        defer context.deinit();
        return context.updateContextWindow(cb);
    }

    pub fn updateWindowEntity(cx: *const C, handle: anytype, cb: anytype) @TypeOf(@as(*const wc.WindowContext, undefined).updateWindowEntity(handle, cb)) {
        var context = try scoped(cx);
        defer context.deinit();
        return context.updateWindowEntity(handle, cb);
    }
};

// Test and benchmark sessions pin their runtime in updateApp. Resolve the
// window by ID inside that pin. This keeps a session usable across root
// replacement and applies the creation scope even for benchmark windows.
fn SessionWindow(comptime C: type) type {
    const P = @typeInfo(@TypeOf(C.updateApp)).@"fn".param_types[0].?;
    const Scoped = wc.ScopedWindowContext;
    return struct {
        pub const readApp = C.readApp;
        pub const updateApp = C.updateApp;
        pub const windowHandle = C.windowHandle;

        pub fn updateForEntityCreation(cx: P, cb: anytype) anyerror!Payload(@TypeOf(e.invoke(cb, .{@as(*App, undefined)}))) {
            const callback = capture(cb);
            const Create = struct {
                f: @TypeOf(callback),
                pub fn call(job: @This(), _: *Window, a: *App) @TypeOf(job.f.run(.{a})) {
                    return job.f.run(.{a});
                }
            };
            return updateContextWindow(cx, Create{ .f = callback });
        }

        pub fn updateContextWindow(cx: P, cb: anytype) @TypeOf(@as(*const Scoped, undefined).updateContextWindow(cb)) {
            const callback = capture(cb);
            const Job = struct {
                window: gp.AnyWindowHandle,
                f: @TypeOf(callback),
                pub fn call(job: @This(), a: *App) @TypeOf(@as(*const Scoped, undefined).updateContextWindow(cb)) {
                    var scoped = Scoped.init(a, job.window);
                    defer scoped.deinit();
                    const f = if (comptime @typeInfo(@TypeOf(cb)) == .@"fn") cb else job.f.value;
                    return scoped.updateContextWindow(f);
                }
            };
            return updateApp(cx, Job{ .window = cx.windowHandle(), .f = callback });
        }

        pub fn updateWindowEntity(cx: P, handle: anytype, cb: anytype) @TypeOf(@as(*const Scoped, undefined).updateWindowEntity(handle, cb)) {
            const callback = capture(cb);
            const Job = struct {
                window: gp.AnyWindowHandle,
                entity: @TypeOf(handle),
                f: @TypeOf(callback),
                pub fn call(job: @This(), a: *App) @TypeOf(@as(*const Scoped, undefined).updateWindowEntity(job.entity, cb)) {
                    var scoped = Scoped.init(a, job.window);
                    defer scoped.deinit();
                    const f = if (comptime @typeInfo(@TypeOf(cb)) == .@"fn") cb else job.f.value;
                    return scoped.updateWindowEntity(job.entity, f);
                }
            };
            return updateApp(cx, Job{ .window = cx.windowHandle(), .entity = handle, .f = callback });
        }
    };
}

pub fn Methods(comptime C: type) type {
    if (C == App) return Direct(App, null);
    if (isEntityContext(C)) return Direct(C, "app");
    if (C == gp.AsyncWindowContext) return LegacyWindow;
    if (C == @import("../test_context.zig").VisualTestContext or C == @import("../bench_context.zig").BenchWindowContext)
        return SessionWindow(C);
    if (container(C) and @hasDecl(C, "gpui_context") and @TypeOf(C.gpui_context) == type)
        return C.gpui_context;
    return C;
}

fn hasCallback(comptime M: type, comptime C: type, comptime name: []const u8, comptime shared: bool, comptime arity: usize) bool {
    if (!std.meta.hasFn(M, name)) return false;
    const params = @typeInfo(@TypeOf(@field(M, name))).@"fn".param_types;
    return params.len == arity and (params[0] == *const C or (!shared and params[0] == *C)) and
        params[arity - 1] == null;
}

const Sample = struct {
    fn read(_: *const App) Sample {
        return .{};
    }
    fn update(_: *App) error{CallbackFailed}!Sample {
        return .{};
    }
    fn window(_: *Window, _: *App) Sample {
        return .{};
    }
    fn entity(_: *u8, _: *Window, _: *app.Context(u8)) error{CallbackFailed}!Sample {
        return .{};
    }
};

/// A provider must take a callback, pass the proper app pointer and
/// preserve the callback payload. Handles may add access errors.
pub fn isAppContext(comptime T: type) bool {
    if (!single(T)) return false;
    const C = Child(T);
    const M = Methods(C);
    if (!hasCallback(M, C, "readApp", true, 2) or !hasCallback(M, C, "updateApp", false, 2)) return false;
    if (Payload(@TypeOf(M.readApp(@as(*const C, undefined), Sample.read))) != Sample or
        Payload(@TypeOf(M.updateApp(@as(*C, undefined), Sample.update))) != Sample) return false;
    if (@hasDecl(M, "updateForEntityCreation")) {
        if (!hasCallback(M, C, "updateForEntityCreation", false, 2)) return false;
        if (Payload(@TypeOf(M.updateForEntityCreation(@as(*C, undefined), Sample.update))) != Sample) return false;
    }
    return true;
}

/// True for directly borrowed applications. A checked handle cannot
/// produce an unscoped pointer, even while it happens to be live.
pub fn isGlobalContext(comptime T: type) bool {
    if (!single(T) or @typeInfo(Pointer(T)).pointer.attrs.@"const") return false;
    const C = Child(T);
    if (C == wc.ScopedWindowContext) return true;
    const M = Methods(C);
    if (!std.meta.hasFn(M, "borrowMut")) return false;
    const signature = @typeInfo(@TypeOf(M.borrowMut)).@"fn";
    return signature.param_types.len == 1 and
        (signature.param_types[0] == *C or signature.param_types[0] == *const C) and signature.return_type == *App;
}

pub fn borrowMut(cx: anytype) *App {
    const C = Child(@TypeOf(cx));
    if (comptime !isGlobalContext(@TypeOf(cx))) @compileError("expected a direct mutable application borrow, use updateApp for scoped access");
    if (C == wc.ScopedWindowContext) return cx.app_handle;
    return Methods(C).borrowMut(cx);
}

pub fn canReadDirectly(comptime T: type) bool {
    const C = Child(T);
    if (C == wc.ScopedWindowContext) return true;
    const M = Methods(C);
    return std.meta.hasFn(M, "borrow") and @TypeOf(M.borrow) == fn (*const C) *const App;
}

pub fn borrow(cx: anytype) *const App {
    const C = Child(@TypeOf(cx));
    if (C == wc.ScopedWindowContext) return cx.app_handle;
    return Methods(C).borrow(cx);
}

/// Check both associated-window access and entity-window access.
pub fn isWindowContext(comptime T: type) bool {
    if (!isAppContext(T)) return false;
    const C = Child(T);
    const M = Methods(C);
    if (!std.meta.hasFn(M, "windowHandle") or @TypeOf(M.windowHandle) != fn (*const C) gp.AnyWindowHandle or
        !hasCallback(M, C, "updateContextWindow", false, 2) or !hasCallback(M, C, "updateWindowEntity", false, 3)) return false;
    if (@typeInfo(@TypeOf(M.updateWindowEntity)).@"fn".param_types[1] != null) return false;
    const cx: *C = undefined;
    return Payload(@TypeOf(M.updateContextWindow(cx, Sample.window))) == Sample and
        Payload(@TypeOf(M.updateWindowEntity(cx, @as(*const e.Entity(u8), undefined), Sample.entity))) == Sample;
}
