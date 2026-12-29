//! GPUI system window tab groups, ported from app.rs and window.rs at
//! zed-industries/gpui 8033604e6b36, Apache-2.0. Public state lives in
//! an App global. Native tab callbacks are optional and main-thread only.
//!
//! Window IDs identify non-owning handles in the platform adapter. Resolve
//! them just before use, since any foreground callback may close a window.
//! Native snapshots are borrowed until the next query. The controller owns
//! independent title references. Borrowed group slices expire on mutation.
const std = @import("std");
const app = @import("../app.zig");
const App = app.App;
const platform = @import("../platform.zig");
const WindowId = platform.types.WindowId;
const AnyWindowHandle = @import("handles.zig").AnyWindowHandle;
const SharedString = @import("../shared_string.zig").SharedString;
const Allocator = std.mem.Allocator;
pub const SystemWindowTab = platform.SystemWindowTab;
const Tab = SystemWindowTab;
const Controller = SystemWindowTabController;

/// Use a stable group iteration order for navigation and merging. Group
/// keys follow GPUI's max(live keys) + 1 rule, even after a middle removal.
pub const SystemWindowTabController = struct {
    pub const Group = std.ArrayList(Tab);
    pub const Groups = std.AutoArrayHashMapUnmanaged(usize, Group);

    allocator: Allocator,
    visible: ?bool = null,
    groups: Groups = .empty,

    pub fn new(a: Allocator) Controller {
        return .{ .allocator = a };
    }
    pub fn init(cx: *App) !void {
        try cx.setGlobal(new(cx.allocator));
    }
    pub fn deinit(self: *Controller) void {
        for (self.groups.values()) |*group| self.destroyGroup(group);
        self.groups.deinit(self.allocator);
        self.* = undefined;
    }
    fn destroyGroup(self: *Controller, group: *Group) void {
        for (group.items) |*item| item.deinit();
        group.deinit(self.allocator);
    }

    pub fn tabGroups(self: *const Controller) *const Groups {
        return &self.groups;
    }
    const Location = struct { group: usize, tab: usize };
    fn locate(self: *const Controller, id: WindowId) ?Location {
        for (self.groups.values(), 0..) |group, i| {
            if (index(group.items, id)) |j| return .{ .group = i, .tab = j };
        }
        return null;
    }
    fn index(items: []const Tab, id: WindowId) ?usize {
        for (items, 0..) |item, i| if (item.id == id) return i;
        return null;
    }
    pub fn tabs(self: *const Controller, id: WindowId) ?[]const Tab {
        const pos = self.locate(id) orelse return null;
        return self.groups.values()[pos.group].items;
    }
    pub fn tab(self: *const Controller, id: WindowId) ?*const Tab {
        const pos = self.locate(id) orelse return null;
        return &self.groups.values()[pos.group].items[pos.tab];
    }

    pub fn initVisible(cx: *App, value: bool) !void {
        const self = try cx.globalMut(Controller);
        if (self.visible == null) self.visible = value;
    }
    pub fn isVisible(self: *const Controller) bool {
        return self.visible orelse false;
    }
    pub fn setVisible(cx: *App, value: bool) !void {
        (try cx.globalMut(Controller)).visible = value;
    }
    fn now(cx: *App) std.Io.Timestamp {
        return if (cx.runtime) |rt| rt.foreground.inner.now() else .now(cx.io, .awake);
    }
    fn markActive(cx: *App, id: WindowId, at: std.Io.Timestamp) !void {
        const self = try cx.globalMut(Controller);
        const pos = self.locate(id) orelse return;
        self.groups.values()[pos.group].items[pos.tab].last_active_at = at;
    }
    pub fn updateLastActive(cx: *App, id: WindowId) !void {
        try markActive(cx, id, now(cx));
    }
    pub fn updateTabPosition(cx: *App, id: WindowId, ix: usize) !void {
        const self = try cx.globalMut(Controller);
        self.reorder(id, ix);
    }
    fn reorder(self: *Controller, id: WindowId, ix: usize) void {
        const pos = self.locate(id) orelse return;
        const group = &self.groups.values()[pos.group];
        if (ix >= group.items.len or ix == pos.tab) return;
        const moved = group.orderedRemove(pos.tab);
        group.insertAssumeCapacity(ix, moved);
    }
    /// Borrow title, retaining it only on a change. Updating an identical
    /// title must not schedule a second global observer notification.
    pub fn updateTabTitle(cx: *App, id: WindowId, title: SharedString) !void {
        const old = cx.global(Controller).tab(id) orelse return;
        if (old.title.eql(title)) return;
        const self = try cx.globalMut(Controller);
        const pos = self.locate(id).?;
        const entry = &self.groups.values()[pos.group].items[pos.tab];
        const owned = title.clone();
        entry.title.deinit();
        entry.title = owned;
    }

    fn validate(items: []const Tab) !void {
        for (items, 0..) |item, i| {
            if (index(items[0..i], item.id) != null) return error.DuplicateWindowTab;
        }
    }
    fn nextId(self: *const Controller, removing: []const Tab) !usize {
        // Compute the key before committing, so overflow and allocation
        // failure both leave the previous groups untouched.
        var limit: ?usize = null;
        for (self.groups.keys(), self.groups.values()) |key, group| {
            for (group.items) |item| if (index(removing, item.id) == null) {
                if (limit == null or key > limit.?) limit = key;
                break;
            };
        }
        return if (limit) |last| std.math.add(usize, last, 1) else 0;
    }
    pub fn addTab(cx: *App, id: WindowId, reported: []const Tab) !void {
        const self = try cx.globalMut(Controller);
        try self.add(id, reported);
    }
    fn add(self: *Controller, id: WindowId, reported: []const Tab) !void {
        const which = index(reported, id) orelse return;
        try validate(reported);
        if (self.locate(id) == null) {
            // Match all pre-existing members regardless of their order.
            // A newly opened tab appends to the user's current arrangement.
            for (self.groups.values()) |*group| {
                if (group.items.len + 1 != reported.len) continue;
                for (group.items) |item| {
                    if (index(reported, item.id) == null) break;
                } else {
                    var owned = reported[which].clone();
                    errdefer owned.deinit();
                    try group.append(self.allocator, owned);
                    return;
                }
            }
        }
        // Restores can report several overlapping windows before the next
        // activation. Reconcile them now so an ID never has two owners.
        try self.syncValidated(reported);
    }

    pub fn syncTabGroup(cx: *App, reported: []const Tab) !void {
        const self = try cx.globalMut(Controller);
        try self.sync(reported);
    }
    fn sync(self: *Controller, reported: []const Tab) !void {
        try validate(reported);
        try self.syncValidated(reported);
    }
    fn syncValidated(self: *Controller, reported: []const Tab) !void {
        if (reported.len == 0) return;
        var best: []const Tab = &.{};
        var best_count: usize = 0;
        var best_key: usize = 0;
        for (self.groups.keys(), self.groups.values()) |key, group| {
            var shared: usize = 0;
            for (group.items) |item| if (index(reported, item.id) != null) {
                shared += 1;
            };
            // The OS order can lag a drag indefinitely.
            if (shared == group.items.len and shared == reported.len) return;
            if (shared > best_count or (shared == best_count and key < best_key)) {
                best = group.items;
                best_key = key;
                best_count = shared;
            }
        }

        const key = try self.nextId(reported);
        var merged = try Group.initCapacity(self.allocator, reported.len);
        errdefer self.destroyGroup(&merged);
        // New members keep their platform positions. Fill the remaining
        // positions from the largest overlap in the user's chosen order.
        var cursor: usize = 0;
        for (reported) |item| {
            const source = if (index(best, item.id) != null) blk: {
                while (cursor < best.len) : (cursor += 1) {
                    const prior = best[cursor];
                    if (index(reported, prior.id)) |slot| {
                        cursor += 1;
                        break :blk reported[slot];
                    }
                }
                unreachable;
            } else item;
            var copy = source.clone();
            if (self.tab(source.id)) |prior| copy.last_active_at = prior.last_active_at;
            merged.appendAssumeCapacity(copy);
        }
        try self.groups.ensureUnusedCapacity(self.allocator, 1);
        for (merged.items) |item| if (self.remove(item.id)) |removed| {
            var old = removed;
            old.deinit();
        };
        self.groups.putAssumeCapacityNoClobber(key, merged);
    }

    /// The caller owns the removed value and must deinit it.
    pub fn removeTab(cx: *App, id: WindowId) !?Tab {
        return (try cx.globalMut(Controller)).remove(id);
    }
    fn remove(self: *Controller, id: WindowId) ?Tab {
        const pos = self.locate(id) orelse return null;
        const group = &self.groups.values()[pos.group];
        const result = group.orderedRemove(pos.tab);
        if (group.items.len == 0) {
            group.deinit(self.allocator);
            self.groups.orderedRemoveAt(pos.group);
        }
        return result;
    }

    pub fn moveTabToNewWindow(cx: *App, id: WindowId) !void {
        try (try cx.globalMut(Controller)).detach(id);
    }
    fn detach(self: *Controller, id: WindowId) !void {
        const entry = self.tab(id) orelse return;
        const key = try self.nextId(&.{entry.*});
        var single = try Group.initCapacity(self.allocator, 1);
        errdefer single.deinit(self.allocator);
        try self.groups.ensureUnusedCapacity(self.allocator, 1);
        single.appendAssumeCapacity(self.remove(id).?);
        self.groups.putAssumeCapacityNoClobber(key, single);
    }
    pub fn mergeAllWindows(cx: *App, id: WindowId) !void {
        try (try cx.globalMut(Controller)).merge(id);
    }
    fn merge(self: *Controller, id: WindowId) !void {
        const target = self.locate(id) orelse return;
        var count: usize = 0;
        for (self.groups.values()) |group| count += group.items.len;
        var all = try Group.initCapacity(self.allocator, count);
        all.appendSliceAssumeCapacity(self.groups.values()[target.group].items);
        for (self.groups.values(), 0..) |*group, i| {
            if (i != target.group) all.appendSliceAssumeCapacity(group.items);
            group.deinit(self.allocator);
        }
        self.groups.clearRetainingCapacity();
        self.groups.putAssumeCapacityNoClobber(0, all);
    }

    const Direction = enum {
        next,
        previous,
        fn step(self: Direction, i: usize, count: usize) usize {
            return switch (self) {
                .next => (i + 1) % count,
                .previous => if (i == 0) count - 1 else i - 1,
            };
        }
    };
    fn adjacentGroup(self: *const Controller, id: WindowId, direction: Direction) ?WindowId {
        const pos = self.locate(id) orelse return null;
        const members = self.groups.values()[direction.step(pos.group, self.groups.count())].items;
        var selected = &members[0];
        for (members[1..]) |*item| {
            // Rust Iterator::max_by_key chooses the last equal maximum.
            if (item.last_active_at.nanoseconds >= selected.last_active_at.nanoseconds) selected = item;
        }
        return selected.handle;
    }
    fn handle(cx: *const App, id: WindowId) ?AnyWindowHandle {
        const rt = cx.runtime orelse return null;
        const host = rt.lookup(id) orelse return null;
        return host.handle();
    }
    pub fn getNextTabGroupWindow(cx: *const App, id: WindowId) ?AnyWindowHandle {
        return handle(cx, cx.global(Controller).adjacentGroup(id, .next) orelse return null);
    }
    pub fn getPrevTabGroupWindow(cx: *const App, id: WindowId) ?AnyWindowHandle {
        return handle(cx, cx.global(Controller).adjacentGroup(id, .previous) orelse return null);
    }
    fn adjacent(self: *const Controller, id: WindowId, direction: Direction) ?WindowId {
        const pos = self.locate(id) orelse return null;
        const items = self.groups.values()[pos.group].items;
        return items[direction.step(pos.tab, items.len)].handle;
    }
    fn select(cx: *App, id: WindowId, direction: Direction) !void {
        const self = try cx.globalMut(Controller);
        const target = handle(cx, self.adjacent(id, direction) orelse return) orelse return;
        // Activation can synchronously invoke the backend's active callback,
        // regroup windows or remove this one. No groups are borrowed here.
        target.update(cx, struct {
            fn activate(_: anytype, window: anytype, _: *App) void {
                window.activateWindow();
            }
        }.activate) catch |err| switch (err) {
            error.WindowClosed, error.WindowBusy => {},
            else => return err,
        };
    }
    pub fn selectNextTab(cx: *App, id: WindowId) !void {
        try select(cx, id, .next);
    }
    pub fn selectPreviousTab(cx: *App, id: WindowId) !void {
        try select(cx, id, .previous);
    }
};

/// A backend can expose native tabs even when the application is built for
/// a different host OS, as the deterministic test platform does.
fn supported(native: platform.PlatformWindow) bool {
    return native.impl.has("tabbedWindows") or native.impl.has("tabBarVisible");
}

/// Called before the root view builder. On failure the new window has no
/// tab registration to tear down. Pair every success with closed().
pub fn opened(cx: *App, id: WindowId, native: platform.PlatformWindow) !void {
    if (!supported(native)) return;
    const visible = native.tabBarVisible();
    if (native.tabbedWindows()) |items| try Controller.addTab(cx, id, items);
    try Controller.initVisible(cx, visible);
}
const controller_token = @import("../entity.zig").TypeId.of(Controller).token;

// App.updateGlobal temporarily removes the value from its box. A native
// activation, title change or close can run inside that lease. Queue the
// changes in order, copying OS data before returning from the callback.
const Deferred = union(enum) {
    close: WindowId,
    title: struct { id: WindowId, value: SharedString },
    group: []Tab,
    activity: struct { id: WindowId, at: std.Io.Timestamp },

    fn enqueue(self: Deferred, cx: *App) !void {
        var owned = self;
        errdefer owned.deinit(cx.allocator);
        try cx.deferCallback(owned);
    }

    pub fn call(self: *const Deferred, cx: *App) !void {
        if (!cx.hasGlobal(Controller)) return;
        switch (self.*) {
            .close => |id| closed(cx, id),
            .title => |title| try Controller.updateTabTitle(cx, title.id, title.value),
            .group => |items| try Controller.syncTabGroup(cx, items),
            .activity => |event| try Controller.markActive(cx, event.id, event.at),
        }
    }

    pub fn deinit(self: *Deferred, allocator: Allocator) void {
        switch (self.*) {
            .title => |*title| title.value.deinit(),
            .group => |items| {
                for (items) |*item| item.deinit();
                allocator.free(items);
            },
            else => {},
        }
    }
};

pub fn closed(cx: *App, id: WindowId) void {
    const controller = cx.tryGlobal(Controller) orelse {
        if (cx.globals.contains(controller_token))
            (Deferred{ .close = id }).enqueue(cx) catch |err| cx.recordEffectError(err);
        return;
    };
    if (controller.tab(id) == null) return;
    const state = cx.globalMut(Controller) catch |err| fallback: {
        // Destruction cannot be rolled back. If scheduling notification
        // failed, the record must still be released before its host.
        cx.recordEffectError(err);
        const box = cx.globals.getPtr(controller_token) orelse return;
        break :fallback box.downcast(Controller) orelse return;
    };
    if (state.remove(id)) |removed| {
        var old = removed;
        old.deinit();
    }
}
pub fn titleChanged(cx: *App, id: WindowId, title: []const u8) !void {
    const controller = cx.tryGlobal(Controller) orelse {
        if (cx.globals.contains(controller_token))
            try (Deferred{ .title = .{ .id = id, .value = try .init(cx.allocator, title) } }).enqueue(cx);
        return;
    };
    const current = controller.tab(id) orelse return;
    if (current.title.eqlStr(title)) return;
    var shared = try SharedString.init(cx.allocator, title);
    defer shared.deinit();
    try Controller.updateTabTitle(cx, id, shared);
}

fn syncReport(cx: *App, items: []const Tab) !void {
    if (cx.hasGlobal(Controller)) return Controller.syncTabGroup(cx, items);
    if (!cx.globals.contains(controller_token)) return;
    const copy = try cx.allocator.alloc(Tab, items.len);
    for (copy, items) |*dst, src| dst.* = src.clone();
    try (Deferred{ .group = copy }).enqueue(cx);
}

/// Resynchronize group membership before notifying activation observers.
pub fn activated(cx: *App, native: platform.PlatformWindow, active: bool) void {
    if (!active or !supported(native)) return;
    if (native.tabbedWindows()) |items| syncReport(cx, items) catch |err| cx.recordEffectError(err);
}
/// GPUI timestamps both activation and resignation, after activation observers.
pub fn activityChanged(cx: *App, id: WindowId) void {
    const controller = cx.tryGlobal(Controller) orelse {
        if (cx.globals.contains(controller_token))
            (Deferred{ .activity = .{ .id = id, .at = Controller.now(cx) } }).enqueue(cx) catch |err| cx.recordEffectError(err);
        return;
    };
    if (controller.tab(id) == null) return;
    Controller.updateLastActive(cx, id) catch |err| cx.recordEffectError(err);
}

const Operation = enum {
    move,
    merge,
    next,
    previous,
    toggle,

    fn invoke(self: Operation, id: WindowId, native: platform.PlatformWindow, cx: *App) !void {
        switch (self) {
            .move => try Controller.moveTabToNewWindow(cx, id),
            .merge => try Controller.mergeAllWindows(cx, id),
            .next => try Controller.selectNextTab(cx, id),
            .previous => try Controller.selectPreviousTab(cx, id),
            .toggle => try Controller.setVisible(cx, native.tabBarVisible()),
        }
    }
};

// The foreground job and the native callback have independent weak handles.
// Never borrow the App from an AppKit action. AppKit can be re-entering an
// application update, and the selected tab can disappear before delivery.
const Route = struct {
    pub const Output = void;
    weak: app.AsyncApp,
    id: WindowId,
    op: Operation,

    fn failed(self: *const Route, err: anyerror) void {
        switch (err) {
            error.Released, error.Quitting, error.NoApplication, error.WindowClosed => return,
            else => {},
        }
        const cell = self.weak.cell orelse return;
        if (cell.strong > 0) cell.app.recordEffectError(err);
    }
    fn enqueue(self: *Route) void {
        const foreground = self.weak.foregroundExecutor() catch |err| return self.failed(err);
        defer foreground.deinit();
        var job = Route{ .weak = self.weak.clone(), .id = self.id, .op = self.op };
        var task = foreground.spawn(job) catch |err| {
            job.deinit();
            return self.failed(err);
        };
        task.detach();
    }
    pub fn poll(self: *Route, _: @import("../scheduler.zig").Waker) @import("../scheduler.zig").Poll(void) {
        self.weak.tryUpdate(self) catch |err| self.failed(err);
        return .{ .ready = {} };
    }
    pub fn call(self: *const Route, cx: *App) !void {
        const rt = cx.runtime orelse return;
        if (rt.shutting_down) return;
        const host = rt.lookup(self.id) orelse return;
        if (host.busy) return error.WindowBusy;
        host.busy = true;
        defer host.leave();
        try self.op.invoke(self.id, host.native, cx);
    }
    pub fn deinit(self: *Route) void {
        self.weak.deinit();
    }
};

/// Register all five AppKit actions as one operation. Allocate the callback
/// boxes first so a partial allocation failure cannot expose half a set.
pub fn attach(cx: *App, id: WindowId, native: platform.PlatformWindow) !void {
    if (!supported(native)) return;
    const operations = [_]Operation{ .move, .merge, .next, .previous, .toggle };
    var callbacks: [operations.len]platform.VoidCallback = undefined;
    var count: usize = 0;
    errdefer for (callbacks[0..count]) |*cb| cb.deinit();
    for (operations, &callbacks) |op, *cb| {
        var route = Route{ .weak = cx.toAsync(), .id = id, .op = op };
        errdefer route.deinit();
        cb.* = try .initOwned(cx.allocator, route, Route.enqueue);
        count += 1;
    }
    native.onMoveTabToNewWindow(callbacks[0]);
    native.onMergeAllWindows(callbacks[1]);
    native.onSelectNextTab(callbacks[2]);
    native.onSelectPreviousTab(callbacks[3]);
    native.onToggleTabBar(callbacks[4]);
}

test "system tabs concrete app and host bindings" {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(Controller);
}

test {
    _ = @import("tabs/tests.zig");
    _ = @import("tabs/hosted.zig");
}

test "system tabs wrap group selection and use most recent member with last tie winning" {
    const t = std.testing;
    var controller = Controller.new(t.allocator);
    defer controller.deinit();
    var items: [5]Tab = undefined;
    for (&items, 0..) |*item, i| {
        const id: WindowId = @fromBackingInt(i + 1);
        item.* = .{ .id = id, .handle = id, .title = .newStatic("tab"), .last_active_at = .{ .nanoseconds = i } };
    }
    try controller.sync(items[0..1]);
    try controller.sync(items[1..4]);
    try controller.sync(items[4..5]);
    const first = items[0].id;
    const last = items[4].id;
    try t.expectEqual(items[3].id, controller.adjacentGroup(first, .next).?);
    try t.expectEqual(last, controller.adjacentGroup(first, .previous).?);
    try t.expectEqual(first, controller.adjacentGroup(last, .next).?);
    controller.groups.values()[1].items[0].last_active_at.nanoseconds = 10;
    try t.expectEqual(items[1].id, controller.adjacentGroup(last, .previous).?);
    controller.groups.values()[1].items[1].last_active_at.nanoseconds = 10;
    try t.expectEqual(items[2].id, controller.adjacentGroup(first, .next).?);
    try t.expectEqual(items[3].id, controller.adjacent(items[1].id, .previous).?);
    try t.expectEqual(items[1].id, controller.adjacent(items[3].id, .next).?);
    try t.expect(controller.adjacentGroup(@fromBackingInt(19), .next) == null);
    try t.expect(controller.adjacent(@fromBackingInt(19), .previous) == null);
}

test "system tabs retain leased native reports until delivery, including allocation failure" {
    const t = std.testing;
    const Fixture = struct {
        const first: WindowId = @fromBackingInt(1);
        const second: WindowId = @fromBackingInt(2);
        const name = "title borrowed only during a native call";
        const renamed = "modified during the same controller update";

        fn change(owner: *Controller, cx: *App) !void {
            var one = try Tab.init(cx.allocator, first, name, first, .zero);
            defer one.deinit();
            var two = try Tab.init(cx.allocator, second, name, second, .zero);
            defer two.deinit();
            try syncReport(cx, &.{ one, two });
            try titleChanged(cx, second, renamed);
            activityChanged(cx, second);
            closed(cx, first);
            try t.expectEqual(0, owner.tabGroups().count());
        }
        fn run(allocator: Allocator) !void {
            var cx = try App.init(allocator, t.io);
            defer cx.deinit();
            try Controller.init(&cx);
            try cx.updateGlobal(Controller, change);
            try cx.checkEffects();
            const owner = cx.global(Controller);
            try t.expect(owner.tab(first) == null);
            try t.expect(owner.tab(second).?.title.eqlStr(renamed));
            try t.expect(owner.tab(second).?.last_active_at.nanoseconds > 0);
        }
    };
    try t.checkAllAllocationFailures(t.allocator, Fixture.run, .{});
}
