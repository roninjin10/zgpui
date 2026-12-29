//! Current-window lookup and creation scopes. Native Zig rewrite under
//! Apache-2.0 of crates/gpui/src/app.rs (record_frame_entity_accesses,
//! with_creation_window, ensure_window, with_window) at 8033604e6b36.
const std = @import("std");
const e = @import("../entity.zig");
const App = @import("../app.zig").App;
const Window = @import("../window.zig").Window;
const WindowId = @import("../platform_types.zig").WindowId;
const Host = @import("../application/host.zig").Host;

const Route = struct {
    entity: e.EntityId,
    window: WindowId,
    rendered: bool = false,
    creation: ?WindowId = null,
};

/// Each application owns its own table. Index by slot, check the full
/// generation on lookup. Memory is bounded by peak simultaneous slots.
/// Neither a window nor an entity is retained by this table.
pub const Routes = struct {
    inserting: ?WindowId = null,
    table: std.ArrayList(?Route) = .empty,

    pub fn deinit(self: *Routes, allocator: std.mem.Allocator) void {
        self.table.deinit(allocator);
    }

    fn prepare(cx: *App) !*Routes {
        const routes = &cx.window_routes;
        const old = routes.table.items.len;
        const count = cx.entities.entities.items.len;
        if (count > old) {
            try routes.table.resize(cx.allocator, count);
            @memset(routes.table.items[old..], null);
        }
        return routes;
    }

    fn index(id: e.EntityId) usize {
        return @as(u32, @truncate(id.asU64())) -% 1;
    }

    fn get(cx: *const App, id: e.EntityId) ?Route {
        const routes = &cx.window_routes;
        const i = index(id);
        if (i >= routes.table.items.len) return null;
        const route = routes.table.items[i] orelse return null;
        return if (route.entity.eql(id)) route else null;
    }

    fn set(self: *Routes, id: e.EntityId, window: WindowId, kind: enum { seed, insertion, frame }) void {
        const i = index(id);
        if (i >= self.table.items.len) return;
        const slot = &self.table.items[i];
        if (slot.* == null or !slot.*.?.entity.eql(id))
            slot.* = .{ .entity = id, .window = window };
        const route = &slot.*.?;
        switch (kind) {
            .seed => {},
            .insertion => if (route.creation == null) {
                route.creation = window;
                if (!route.rendered) route.window = window;
            },
            .frame => {
                route.rendered = true;
                route.window = window;
            },
        }
    }
};

/// Preflight immediately before publishing a hosted frame. A failed draw
/// must leave the previous successful frame's routing intact.
pub fn prepareFrame(window: *Window) !void {
    if (window.host != null) _ = try Routes.prepare(window.app);
}

/// Call after window_dependencies.replace succeeds. Also usable alone after
/// draw. Replaying an unchanged dependency set still changes the current
/// window. Omitting an entity in a later frame does not unseat it.
pub fn recordFrame(window: *Window) !void {
    const host = window.host orelse return;
    const routes = try Routes.prepare(window.app);
    var it = window.invalidator.tracked.keyIterator();
    while (it.next()) |id| routes.set(id.*, host.id, .frame);
}

/// Seed callbacks registered before the first render. Never redirect an
/// existing association just because another window installed a listener.
pub fn ensureWindow(cx: *App, id: e.EntityId, window: WindowId) !void {
    (try Routes.prepare(cx)).set(id, window, .seed);
}

/// The current insertion window is scoped to a call. Nested builders restore
/// the enclosing window even when a callback fails or closes its own window.
pub const CreationScope = struct {
    app: *App,
    previous: ?WindowId,

    pub fn init(cx: *App, window: WindowId) CreationScope {
        std.debug.assert(cx.depth > 0);
        const previous = cx.window_routes.inserting;
        cx.window_routes.inserting = window;
        return .{ .app = cx, .previous = previous };
    }

    pub fn deinit(self: CreationScope) void {
        self.app.window_routes.inserting = self.previous;
    }
};

/// Observer delivery uses the insertion window even if a different window
/// rendered the entity before the outer transaction finished.
pub fn creation(cx: *const App, id: e.EntityId) ?*Host {
    const rt = cx.runtime orelse return null;
    const route = Routes.get(cx, id) orelse return null;
    return rt.lookup(route.creation orelse return null);
}

/// Closing the last window never falls back to an older one.
pub fn current(cx: *const App, id: e.EntityId) ?*Host {
    const rt = cx.runtime orelse return null;
    const entry = cx.entities.entities.items;
    const index = Routes.index(id);
    if (index >= entry.len or !entry[index].id.eql(id) or entry[index].state == .free) return null;
    return rt.lookup((Routes.get(cx, id) orelse return null).window);
}

/// Preflight before committing an entity. A failed allocation leaves the
/// caller's reservation available for retry.
pub fn prepareInsertion(cx: *App) !void {
    if (cx.window_routes.inserting != null) _ = try Routes.prepare(cx);
}

pub fn inserted(cx: *App, id: e.EntityId) void {
    const window = cx.window_routes.inserting orelse return;
    cx.window_routes.set(id, window, .insertion);
}
