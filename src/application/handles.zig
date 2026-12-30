//! Non-owning, typed GPUI window identities. Zig rewrite of window.rs and
//! app/async_context.rs at 8033604e6b36 under Apache-2.0.
const std = @import("std");
const e = @import("../entity.zig");
const app = @import("../app.zig");
const App = app.App;
const Window = @import("../window.zig").Window;
const WindowId = @import("../platform_types.zig").WindowId;
const Host = @import("host.zig").Host;
const AnyView = Window.Views.AnyView;
const Payload = @import("../element/common.zig").Payload;

pub const AnyWindowHandle = struct {
    id: WindowId,
    root_type: e.TypeId,

    pub fn windowId(self: AnyWindowHandle) WindowId {
        return self.id;
    }

    pub fn rootEntityTypeName(self: AnyWindowHandle) []const u8 {
        return self.root_type.name;
    }

    pub fn downcast(self: AnyWindowHandle, comptime T: type) ?WindowHandle(T) {
        if (!self.root_type.eql(.of(T))) return null;
        return .{ .id = self.id };
    }

    pub fn eql(self: AnyWindowHandle, other: AnyWindowHandle) bool {
        return self.id == other.id;
    }

    pub fn resolve(self: AnyWindowHandle, cx: *const App) !*Host {
        const host = (cx.runtime orelse return error.NoApplication).lookup(self.id) orelse return error.WindowClosed;
        if (!host.root.?.entityType().eql(self.root_type)) return error.TypeMismatch;
        return host;
    }

    pub fn isActive(self: AnyWindowHandle, cx: *const App) ?bool {
        const host = self.resolve(cx) catch return null;
        return host.window.pointer.active;
    }

    pub fn isOpen(self: AnyWindowHandle, cx: *const App) bool {
        _ = self.resolve(cx) catch return false;
        return true;
    }

    pub fn close(self: AnyWindowHandle, cx: *App) !void {
        const host = try self.resolve(cx);
        cx.startUpdate();
        defer cx.finishUpdate();
        host.close();
    }

    pub fn update(self: AnyWindowHandle, cx: *App, callback: anytype) anyerror!Payload(@TypeOf(e.invoke(callback, .{
        @as(*const AnyView, undefined), @as(*Window, undefined), cx,
    }))) {
        const host = try self.resolve(cx);
        if (host.busy) return error.WindowBusy;
        // A root replacement in the callback must not invalidate or change
        // the argument that was passed into this update.
        var snapshot = try host.root.?.clone();
        cx.startUpdate();
        defer cx.finishUpdate();
        defer snapshot.deinit();
        host.busy = true;
        defer host.leave();
        const scope = @import("../window_context/routes.zig").CreationScope.init(cx, host.id);
        defer scope.deinit();
        return e.invoke(callback, .{ @as(*const AnyView, &snapshot), host.window, cx });
    }
};

pub fn WindowHandle(comptime V: type) type {
    return struct {
        const Self = @This();
        pub const Value = V;
        id: WindowId,

        pub fn windowId(self: Self) WindowId {
            return self.id;
        }
        pub fn erase(self: Self) AnyWindowHandle {
            return .{ .id = self.id, .root_type = .of(V) };
        }
        pub fn isOpen(self: Self, cx: *const App) bool {
            return self.erase().isOpen(cx);
        }
        pub fn isActive(self: Self, cx: *const App) ?bool {
            return self.erase().isActive(cx);
        }
        pub fn close(self: Self, cx: *App) !void {
            try self.erase().close(cx);
        }
        pub fn entity(self: Self, cx: *const App) !e.Entity(V) {
            const host = try self.erase().resolve(cx);
            if (host.busy) return error.WindowBusy;
            var copy = try host.root.?.clone();
            errdefer copy.deinit();
            return copy.downcast(V);
        }
        pub fn read(self: Self, cx: *const App) !*const V {
            var handle = try self.entity(cx);
            defer handle.deinit();
            return cx.entities.tryRead(&handle);
        }
        pub fn readWith(self: Self, cx: *const App, callback: anytype) anyerror!Payload(@TypeOf(e.invoke(callback, .{ @as(*const V, undefined), cx }))) {
            return e.invoke(callback, .{ try self.read(cx), cx });
        }
        pub fn update(self: Self, cx: *App, callback: anytype) anyerror!Payload(@TypeOf(e.invoke(callback, .{
            @as(*V, undefined), @as(*Window, undefined), @as(*app.Context(V), undefined),
        }))) {
            const host = try self.erase().resolve(cx);
            if (host.busy) return error.WindowBusy;
            var root = try self.entity(cx);
            cx.startUpdate();
            defer cx.finishUpdate();
            defer root.deinit();
            host.busy = true;
            defer host.leave();
            const scope = @import("../window_context/routes.zig").CreationScope.init(cx, host.id);
            defer scope.deinit();
            var lease = try cx.entities.tryLease(&root);
            defer cx.entities.endLease(&lease);
            var context = app.Context(V){ .app = cx, .handle = &root };
            return e.invoke(callback, .{ lease.getMut(), host.window, &context });
        }
    };
}

/// Weak context suitable for main-thread tasks. A close, a type mismatch,
/// and application shutdown remain distinguishable to the caller.
pub const AsyncWindowContext = struct {
    pub const prompt = @import("../window/prompt.zig").asyncPrompt;
    pub const promptLabels = @import("../window/prompt.zig").asyncPromptLabels;

    app_handle: app.AsyncApp,
    window: AnyWindowHandle,

    pub fn init(cx: *const App, handle: AnyWindowHandle) AsyncWindowContext {
        return .{ .app_handle = cx.toAsync(), .window = handle };
    }

    pub fn clone(self: *const AsyncWindowContext) AsyncWindowContext {
        return .{ .app_handle = self.app_handle.clone(), .window = self.window };
    }
    pub fn deinit(self: *AsyncWindowContext) void {
        self.app_handle.deinit();
    }

    pub fn update(self: *const AsyncWindowContext, callback: anytype) @TypeOf(self.window.update(@as(*App, undefined), callback)) {
        const Result = @TypeOf(self.window.update(@as(*App, undefined), callback));
        const Adapter = struct {
            handle: AnyWindowHandle,
            cb: if (@typeInfo(@TypeOf(callback)) == .@"fn") *const @TypeOf(callback) else @TypeOf(callback),
            pub fn call(job: *const @This(), cx: *App) Result {
                return job.handle.update(cx, job.cb);
            }
        };
        const job = Adapter{ .handle = self.window, .cb = callback };
        return self.app_handle.tryUpdate(&job);
    }
};
