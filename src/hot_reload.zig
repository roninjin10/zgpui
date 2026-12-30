//! Typed live view replacement for development hosts. Zig rewrite of the
//! view dispatch and patch filtering in crates/gpui/src/{hot_reload,view}.rs,
//! zed-industries/gpui 8033604e6b36, Apache-2.0.
//!
//! Declare `pub const gpui_hot_reload = true;` in the executable root.
//! Install once on the UI thread with the development host's build and
//! process identities. Construct complete tables using Patch.view and
//! Patch.component. Pass a newer revision to publish to replace the entire
//! table, or publish an empty table to restore the original renderers.
//!
//! Replacement functions are normal Zig functions with the same state
//! layout and ownership rules as the originals. They must remain loaded
//! for the application lifetime, including callbacks and frame teardown.
//! connect runs the development protocol over a native WebSocket. The
//! host resolves trusted artifacts into a typed Patch on the foreground.
//! Received addresses are metadata and never invoked by the library.
const std = @import("std");
const app = @import("app.zig");
const App = app.App;
const Window = @import("window.zig").Window;
const TypeId = @import("entity.zig").TypeId;
const Allocator = std.mem.Allocator;
const root = @import("root");

pub const enabled = @import("builtin").is_test or
    (@hasDecl(root, "gpui_hot_reload") and root.gpui_hot_reload);

const development = @import("hot_reload/development.zig");
pub const Endpoint = @import("hot_reload/socket.zig").Endpoint;
pub const Host = development.Host;
pub const JumpTable = development.JumpTable;
pub const connect = development.connect;
pub const disconnect = development.disconnect;

pub const Target = struct {
    build_id: u64,
    process_id: u32,

    pub fn matches(self: Target, build_id: ?u64, process_id: ?u32) bool {
        return self.build_id == build_id and self.process_id == process_id;
    }
};

const Key = struct {
    address: usize,
    signature: *const u8,

    fn of(function: anytype) Key {
        const T = @TypeOf(function);
        comptime {
            if (@typeInfo(T) != .pointer or @typeInfo(@typeInfo(T).pointer.child) != .@"fn")
                @compileError("render dispatch requires a function pointer");
        }
        return .{ .address = @intFromPtr(function), .signature = TypeId.of(T).token };
    }
};

/// Each entry contains the replacement of one concrete render boundary.
/// Type identity matters even if an optimizer folds identical machine code.
pub const Patch = struct {
    allocator: Allocator,
    entries: std.AutoHashMapUnmanaged(Key, usize) = .empty,

    pub fn init(allocator: Allocator) Patch {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Patch) void {
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    fn add(self: *Patch, original: anytype, replacement: @TypeOf(original)) !void {
        const result = try self.entries.getOrPut(self.allocator, Key.of(original));
        if (result.found_existing) return error.DuplicateRenderer;
        result.value_ptr.* = @intFromPtr(replacement);
    }

    /// Replaces the render under the normal mutable lease for Entity(T).
    /// Erased and cached forms of the same view use this boundary too.
    pub fn view(self: *Patch, comptime T: type, render: *const fn (*T, *Window, *app.Context(T)) anyerror!Window.AnyElement) !void {
        try self.add(&Window.Views.Render(T).renderAny, render);
    }

    /// A component is consumed on every invocation, including on failure.
    pub fn component(self: *Patch, comptime T: type, render: *const fn (T, *Window, *App) anyerror!Window.AnyElement) !void {
        try self.add(&Window.Views.View(T).renderAny, render);
    }
};

/// Internal app storage. Absent in ordinary builds.
pub const State = if (!enabled) void else struct {
    target: ?Target = null,
    revision: u64 = 0,
    connection: ?*development.Connection = null,
    generation: u64 = 0,
    rendering: usize = 0,
    active: ?Patch = null,

    pub fn deinit(self: *@This()) void {
        std.debug.assert(self.rendering == 0);
        if (self.connection) |connection| connection.destroy();
        if (self.active) |*patch| patch.deinit();
        self.* = undefined;
    }
};

/// Repeated installation for the same host preserves the current patch.
pub fn install(cx: *App, target: Target) !void {
    if (!enabled) return error.HotReloadDisabled;
    const state = &cx.hot_reload;
    if (state.target) |previous| {
        if (!previous.matches(target.build_id, target.process_id)) return error.HostAlreadyInstalled;
        return;
    }
    if (state.rendering != 0) return error.FrameInProgress;
    state.target = target;
}

/// Check the destination and revision before taking ownership. A stale or
/// misdirected message returns false and leaves the caller's table intact.
/// Publication takes no allocations. Successful publication empties patch.
pub fn publish(cx: *App, build_id: ?u64, process_id: ?u32, revision: u64, patch: *Patch) !bool {
    if (!enabled) return error.HotReloadDisabled;
    const state = &cx.hot_reload;
    const target = state.target orelse return error.NoDevelopmentHost;
    if (!target.matches(build_id, process_id) or revision <= state.revision) return false;
    if (state.rendering != 0) return error.FrameInProgress;
    if (state.active) |*previous| previous.deinit();
    state.active = patch.*;
    patch.* = .init(patch.allocator);
    state.revision = revision;
    cx.refreshWindows();
    return true;
}

pub fn resolve(cx: *const App, function: anytype) @TypeOf(function) {
    if (!enabled) return function;
    const patch = cx.hot_reload.active orelse return function;
    const address = patch.entries.get(Key.of(function)) orelse return function;
    return @ptrFromInt(address);
}

test {
    _ = development;
    _ = @import("hot_reload/socket.zig");
    _ = @import("hot_reload/tests.zig");
}
