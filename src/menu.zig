//! Zig rewrite under Apache-2.0 of crates/gpui/src/platform/app_menu.rs
//! in zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Menus own their contents. Builders that take a menu or item by value
//! move it into the result. init, setItems and action constructors copy
//! borrowed inputs. Use one allocator per tree and deinit each owner once.
//! The platform registers callbacks against a weak handle, never an App.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const Action = @import("action.zig").Action;
const SharedString = @import("shared_string.zig").SharedString;
const keymap = @import("keymap.zig");
const KeyBinding = keymap.KeyBinding;

/// A native command's current availability and independently owned shortcut.
pub const MenuCommandState = struct {
    enabled: bool,
    binding: ?KeyBinding = null,

    pub fn deinit(self: *MenuCommandState, allocator: Allocator) void {
        if (self.binding) |*binding| binding.deinit(allocator);
        self.* = undefined;
    }
};

// SharedString.from retains existing handles. Menus also accept labels
// allocated in a temporary arena, so keep runtime text in the tree's allocator.
fn copyLabel(allocator: Allocator, name: anytype) SharedString.Error!SharedString {
    const T = @TypeOf(name);
    if (T == SharedString) return name.cloneInto(allocator);
    if (T == SharedString.ArcBytes or T == SharedString.CowBytes or T == @import("arc_cow.zig").ArcCowStr)
        return SharedString.init(allocator, name.asRef());
    if (@typeInfo(T) == .pointer and @typeInfo(T).pointer.size == .one and @typeInfo(std.meta.Child(T)) != .array)
        return copyLabel(allocator, name.*);
    return SharedString.from(allocator, name);
}

/// AppKit menu assignment independent of the localized title.
pub const MenuRole = enum { window, services };

/// A top-level menu or a submenu. A zero-length slice needs no allocation.
pub const Menu = struct {
    menu_role: ?MenuRole = null,
    name: SharedString,
    items: []MenuItem = &.{},
    disabled: bool = false,

    pub fn role(self: Menu, value: MenuRole) Menu {
        var result = self;
        result.menu_role = value;
        return result;
    }

    pub fn init(allocator: Allocator, name: anytype) SharedString.Error!Menu {
        return .{ .name = try copyLabel(allocator, name) };
    }

    /// Replace the current list with a deep copy. Even an overlapping
    /// source is valid and a failed copy leaves the old menu intact.
    pub fn setItems(self: *Menu, allocator: Allocator, items: []const MenuItem) Allocator.Error!void {
        const next = try cloneItems(allocator, items);
        deinitItems(allocator, self.items);
        self.items = next;
    }

    /// Transfer an existing allocation into the menu, consuming self.
    /// Use an independent slice allocated by the same allocator.
    pub fn withItems(self: Menu, allocator: Allocator, items: []MenuItem) Menu {
        deinitItems(allocator, self.items);
        return .{ .name = self.name, .items = items, .disabled = self.disabled };
    }

    pub fn withDisabled(self: Menu, disabled: bool) Menu {
        var result = self;
        result.disabled = disabled;
        return result;
    }

    pub fn clone(self: *const Menu, allocator: Allocator) Allocator.Error!Menu {
        var name = try self.name.cloneInto(allocator);
        errdefer name.deinit();
        return .{ .name = name, .menu_role = self.menu_role, .items = try cloneItems(allocator, self.items), .disabled = self.disabled };
    }

    pub fn deinit(self: *Menu, allocator: Allocator) void {
        deinitItems(allocator, self.items);
        self.name.deinit();
        self.* = undefined;
    }

    /// Deprecated in GPUI 0.4. Menus already own their contents.
    pub fn owned(self: Menu) Menu {
        return self;
    }
};

/// An OS-populated menu, such as macOS Services.
pub const OsMenu = struct {
    name: SharedString,
    menu_type: SystemMenuType,

    pub fn clone(self: *const OsMenu) OsMenu {
        return .{ .name = self.name.clone(), .menu_type = self.menu_type };
    }

    pub fn cloneInto(self: *const OsMenu, allocator: Allocator) Allocator.Error!OsMenu {
        return .{ .name = try self.name.cloneInto(allocator), .menu_type = self.menu_type };
    }

    pub fn deinit(self: *OsMenu) void {
        self.name.deinit();
        self.* = undefined;
    }

    /// Deprecated in GPUI 0.4.
    pub fn owned(self: OsMenu) OsMenu {
        return self;
    }
};

pub const SystemMenuType = enum { services };
pub const OsAction = enum { cut, copy, paste, select_all, undo, redo };

/// Use .separator and .{ .submenu = menu } directly. The latter moves
/// the menu and all its children into the new item.
pub const MenuItem = union(enum) {
    separator,
    submenu: Menu,
    system_menu: OsMenu,
    action: struct {
        name: SharedString,
        action: Action,
        os_action: ?OsAction = null,
        checked: bool = false,
        disabled: bool = false,
    },

    pub fn osSubmenu(allocator: Allocator, name: anytype, menu_type: SystemMenuType) SharedString.Error!MenuItem {
        return .{ .system_menu = .{ .name = try copyLabel(allocator, name), .menu_type = menu_type } };
    }

    /// Accept either an erased Action or a concrete registered payload.
    pub fn initAction(allocator: Allocator, name: anytype, command: anytype) SharedString.Error!MenuItem {
        var label = try copyLabel(allocator, name);
        errdefer label.deinit();
        return .{ .action = .{
            .name = label,
            .action = if (@TypeOf(command) == Action) try command.clone(allocator) else try Action.init(allocator, command),
        } };
    }

    pub fn osAction(allocator: Allocator, name: anytype, command: anytype, role: OsAction) SharedString.Error!MenuItem {
        var result = try initAction(allocator, name, command);
        result.action.os_action = role;
        return result;
    }

    /// Only actions can display a check mark.
    pub fn checked(self: MenuItem, value: bool) MenuItem {
        var result = self;
        if (result == .action) result.action.checked = value;
        return result;
    }

    pub fn isChecked(self: *const MenuItem) bool {
        return self.* == .action and self.action.checked;
    }

    /// Native system menus and separators ignore disabled state.
    pub fn disabled(self: MenuItem, value: bool) MenuItem {
        var result = self;
        switch (result) {
            .action => |*item| item.disabled = value,
            .submenu => |*menu| menu.disabled = value,
            .separator, .system_menu => {},
        }
        return result;
    }

    pub fn isDisabled(self: *const MenuItem) bool {
        return switch (self.*) {
            .action => |item| item.disabled,
            .submenu => |menu| menu.disabled,
            .separator, .system_menu => false,
        };
    }

    /// Deprecated in GPUI 0.4.
    pub fn owned(self: MenuItem) MenuItem {
        return self;
    }

    pub fn clone(self: *const MenuItem, allocator: Allocator) Allocator.Error!MenuItem {
        return switch (self.*) {
            .separator => .separator,
            .submenu => |*menu| .{ .submenu = try menu.clone(allocator) },
            .system_menu => |*menu| .{ .system_menu = try menu.cloneInto(allocator) },
            .action => |*item| blk: {
                var name = try item.name.cloneInto(allocator);
                errdefer name.deinit();
                const command = try item.action.clone(allocator);
                break :blk .{ .action = .{
                    .name = name,
                    .action = command,
                    .os_action = item.os_action,
                    .checked = item.checked,
                    .disabled = item.disabled,
                } };
            },
        };
    }

    pub fn deinit(self: *MenuItem, allocator: Allocator) void {
        switch (self.*) {
            .separator => {},
            .submenu => |*menu| menu.deinit(allocator),
            .system_menu => |*menu| menu.deinit(),
            .action => |*item| {
                item.action.deinit(allocator);
                item.name.deinit();
            },
        }
        self.* = .separator;
    }
};

/// GPUI 0.4 compatibility aliases.
pub const OwnedMenu = Menu;
pub const OwnedMenuItem = MenuItem;
pub const OwnedOsMenu = OsMenu;

fn cloneItems(allocator: Allocator, source: []const MenuItem) Allocator.Error![]MenuItem {
    const result = try allocator.alloc(MenuItem, source.len);
    var initialized: usize = 0;
    errdefer {
        for (result[0..initialized]) |*item| item.deinit(allocator);
        allocator.free(result);
    }
    for (source, result) |*src, *dst| {
        dst.* = try src.clone(allocator);
        initialized += 1;
    }
    return result;
}

fn deinitItems(allocator: Allocator, items: []MenuItem) void {
    for (items) |*item| item.deinit(allocator);
    allocator.free(items);
}

/// Register three (weak_handle, function) pairs. The platform retains the
/// weak handle through the last callback. upgrade() yields an optional app
/// lease with release(), clearPendingKeystrokes(), dispatchAction(Action)
/// and tryRead(). The two mutating operations enter the host's update scope.
///
/// The read lease exposes activeWindow() -> ?WindowId, findWindow(id),
/// hasGlobalActionListener(action), tryKeymap() -> ?*const Keymap, and
/// release(). A window supplies isActionAvailable(action) and contextStack().
/// All borrows, including the keymap, are pinned by the read lease. Null
/// validation tells the platform that the app, window or map was unavailable.
/// An allocation failure is reported separately to the caller.
pub fn initAppMenus(platform: anytype, weak: anytype) void {
    const Callbacks = AppMenuCallbacks(@TypeOf(weak));
    platform.onWillOpenAppMenu(weak, Callbacks.willOpen);
    platform.onValidateAppMenuCommand(weak, Callbacks.validate);
    platform.onAppMenuAction(weak, Callbacks.dispatch);
}

/// The same handlers can be used directly by hosts with their own event loop.
pub fn AppMenuCallbacks(comptime Weak: type) type {
    return struct {
        pub fn willOpen(weak: Weak) void {
            const app = weak.upgrade() orelse return;
            defer app.release();
            app.clearPendingKeystrokes();
        }

        pub fn validate(weak: Weak, allocator: Allocator, action: Action) Allocator.Error!?MenuCommandState {
            const app = weak.upgrade() orelse return null;
            defer app.release();
            const cx = app.tryRead() orelse return null;
            defer cx.release();
            const window = if (cx.activeWindow()) |id| cx.findWindow(id) orelse return null else null;
            const enabled = if (window) |w| w.isActionAvailable(action) else cx.hasGlobalActionListener(action);
            const map = cx.tryKeymap() orelse return null;
            const stack: []const keymap.KeyContext = if (window) |w| w.contextStack() else &.{};
            const bindings = try map.bindingsForActionInContext(allocator, action, stack);
            defer allocator.free(bindings);
            return .{
                .enabled = enabled,
                .binding = if (bindings.len == 0) null else try bindings[bindings.len - 1].clone(allocator),
            };
        }

        pub fn dispatch(weak: Weak, action: Action) void {
            const app = weak.upgrade() orelse return;
            defer app.release();
            app.dispatchAction(action);
        }
    };
}

test "localized menu roles survive disabled snapshots" {
    const a = testing.allocator;
    for ([_]MenuRole{ .window, .services }) |role| {
        var original = (try Menu.init(a, "Fenêtre")).role(role).withDisabled(true);
        defer original.deinit(a);
        var copy = try original.clone(a);
        defer copy.deinit(a);
        try testing.expectEqual(role, copy.menu_role.?);
        try testing.expect(copy.disabled);
    }
}

test "menu builders respect each item's supported state and snapshot independently" {
    const a = testing.allocator;
    var command = try MenuItem.initAction(a, "Toggle", Action.noAction());
    defer command.deinit(a);
    try testing.expect(!command.isChecked() and !command.isDisabled());
    command = command.checked(true).disabled(true).owned();
    try testing.expect(command.isChecked() and command.isDisabled());
    var system = (try MenuItem.osSubmenu(a, "Services", .services)).checked(true).disabled(true);
    defer system.deinit(a);
    try testing.expect(!system.isChecked() and !system.isDisabled());
    const separator: MenuItem = .separator;
    try testing.expect(!separator.checked(true).isChecked() and !separator.disabled(true).isDisabled());
    var sub = MenuItem{ .submenu = try .init(a, "Submenu") };
    defer sub.deinit(a);
    sub = sub.disabled(true).checked(true);
    try testing.expect(sub.isDisabled() and !sub.isChecked());
    var menu = (try Menu.init(a, "App")).withDisabled(true).owned();
    defer menu.deinit(a);
    try menu.setItems(a, &.{ command, separator, system, sub });
    try testing.expect(menu.disabled);
    var snapshot = try menu.clone(a);
    defer snapshot.deinit(a);
    try menu.setItems(a, menu.items[1..]);
    try testing.expectEqual(3, menu.items.len);
    try menu.setItems(a, &.{});
    try testing.expectEqual(0, menu.items.len);
    try testing.expect(snapshot.name.eqlStr("App") and snapshot.items.len == 4);
    try testing.expect(snapshot.items[0].isChecked() and snapshot.items[0].action.name.eqlStr("Toggle"));
    try testing.expect(snapshot.items[2].system_menu.menu_type == .services);
    try testing.expect(snapshot.items[3].isDisabled());
}

const OpenDocument = struct {
    pub const action_name = "menu::OpenDocument";
    path: []const u8,
};

fn exerciseMenuAllocations(a: Allocator) !void {
    const long = "menu item long enough for a separate allocation";
    var menu = try Menu.init(a, long);
    defer menu.deinit(a);
    var item = (try MenuItem.osAction(a, long, OpenDocument{ .path = long }, .paste)).checked(true).disabled(true);
    defer item.deinit(a);
    var child = MenuItem{ .submenu = try .init(a, long) };
    defer child.deinit(a);
    var system = try MenuItem.osSubmenu(a, &menu.name, .services);
    defer system.deinit(a);
    try testing.expect(system.system_menu.name.asStr().ptr != menu.name.asStr().ptr);
    try child.submenu.setItems(a, &.{ item, .separator, system });
    try menu.setItems(a, &.{ item, child });
    var snapshot = try menu.clone(a);
    defer snapshot.deinit(a);
    const nested = &snapshot.items[1].submenu.items[0];
    try testing.expect(nested.isChecked() and nested.isDisabled());
    try testing.expect(nested.action.os_action == .paste);
    const payload = nested.action.action.cast(OpenDocument).?;
    try testing.expectEqualStrings(long, payload.path);
    try testing.expect(payload.path.ptr != item.action.action.cast(OpenDocument).?.path.ptr);
    try testing.expectError(error.OutOfMemory, menu.setItems(testing.failing_allocator, menu.items));
    try testing.expectEqual(2, menu.items.len);
}

test "all failed allocations unwind nested menu, name, action and snapshot ownership" {
    try testing.checkAllAllocationFailures(testing.allocator, exerciseMenuAllocations, .{});
    try testing.expectError(error.InvalidUtf8, Menu.init(testing.allocator, "\xff"));
}

const run_action = Action.unit("menu::Run");
const override_action = Action.unit("menu::Override");
const WindowId = @import("platform_types/popup.zig").WindowId;

/// Test host exercises the same read/upgrade protocol as a native menu.
const TestApp = struct {
    map: keymap.Keymap,
    stack: []const keymap.KeyContext = &.{},
    right: bool = false,
    alive: bool = true,
    updating: bool = false,
    map_busy: bool = false,
    active: ?WindowId = @fromBackingInt(@intCast(9)),
    leases: usize = 0,
    reads: usize = 0,
    pending: bool = true,
    dispatched: usize = 0,

    fn upgrade(self: *TestApp) ?*TestApp {
        if (!self.alive) return null;
        self.leases += 1;
        return self;
    }
    fn release(self: *TestApp) void {
        self.leases -= 1;
    }
    fn clearPendingKeystrokes(self: *TestApp) void {
        self.pending = false;
    }
    fn dispatchAction(self: *TestApp, action: Action) void {
        if (action.eql(run_action)) self.dispatched += 1;
    }
    fn tryRead(self: *TestApp) ?Read {
        if (self.updating) return null;
        self.reads += 1;
        return .{ .app = self };
    }
    const Read = struct {
        app: *TestApp,
        fn release(self: Read) void {
            self.app.reads -= 1;
        }
        fn activeWindow(self: Read) ?WindowId {
            return self.app.active;
        }
        fn findWindow(self: Read, id: WindowId) ?*TestApp {
            return if (@backingInt(id) == 9) self.app else null;
        }
        fn hasGlobalActionListener(_: Read, action: Action) bool {
            return action.eql(run_action);
        }
        fn tryKeymap(self: Read) ?*const keymap.Keymap {
            return if (self.app.map_busy) null else &self.app.map;
        }
    };
    fn contextStack(self: *TestApp) []const keymap.KeyContext {
        return self.stack;
    }
    fn isActionAvailable(self: *TestApp, action: Action) bool {
        return self.right and action.eql(override_action);
    }
};

const TestPlatform = struct {
    app: *TestApp,
    open_fn: *const fn (*TestApp) void = undefined,
    validate_fn: *const fn (*TestApp, Allocator, Action) Allocator.Error!?MenuCommandState = undefined,
    dispatch_fn: *const fn (*TestApp, Action) void = undefined,

    fn onWillOpenAppMenu(self: *TestPlatform, app: *TestApp, callback: @FieldType(TestPlatform, "open_fn")) void {
        std.debug.assert(self.app == app);
        self.open_fn = callback;
    }
    fn onValidateAppMenuCommand(self: *TestPlatform, app: *TestApp, callback: @FieldType(TestPlatform, "validate_fn")) void {
        std.debug.assert(self.app == app);
        self.validate_fn = callback;
    }
    fn onAppMenuAction(self: *TestPlatform, app: *TestApp, callback: @FieldType(TestPlatform, "dispatch_fn")) void {
        std.debug.assert(self.app == app);
        self.dispatch_fn = callback;
    }
};

test "menu shortcuts follow focus, precedence, global listeners and read availability" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    var app: TestApp = .{ .map = try .initWithBindings(a, &.{
        try KeyBinding.init(temp, "ctrl-z", run_action, null),
        try KeyBinding.init(temp, "ctrl-y", run_action, null),
        try KeyBinding.init(temp, "ctrl-a", run_action, "Root > Left"),
        try KeyBinding.init(temp, "ctrl-c", run_action, "Right"),
        try KeyBinding.init(temp, "ctrl-d", run_action, "Right"),
        try KeyBinding.init(temp, "ctrl-b", run_action, "Right"),
        try KeyBinding.init(temp, "ctrl-b", override_action, "Right"),
    }) };
    defer app.map.deinit();
    var platform = TestPlatform{ .app = &app };
    initAppMenus(&platform, &app);
    platform.open_fn(&app);
    try testing.expect(!app.pending);
    for ([_]bool{ false, true, false }) |right| {
        app.right = right;
        const stack = [_]keymap.KeyContext{
            try .parse(temp, "Root"),
            try .parse(temp, if (right) "Right" else "Left"),
        };
        app.stack = &stack;
        var state = (try platform.validate_fn(&app, a, run_action)).?;
        defer state.deinit(a);
        try testing.expectEqualStrings(if (right) "d" else "a", state.binding.?.keystrokes[0].inner.key);
        app.updating = true;
        try testing.expect(try platform.validate_fn(&app, a, run_action) == null);
        app.updating = false;
        var other = (try platform.validate_fn(&app, a, override_action)).?;
        defer other.deinit(a);
        try testing.expectEqual(right, other.enabled);
        try testing.expectEqual(right, other.binding != null);
        app.stack = &.{};
    }
    app.active = @fromBackingInt(@intCast(10));
    try testing.expect(try platform.validate_fn(&app, a, run_action) == null);
    app.active = null;
    app.map_busy = true;
    try testing.expect(try platform.validate_fn(&app, a, run_action) == null);
    app.map_busy = false;
    try testing.expectError(error.OutOfMemory, platform.validate_fn(&app, testing.failing_allocator, run_action));
    var global = (try platform.validate_fn(&app, a, run_action)).?;
    defer global.deinit(a);
    app.map.clear();
    try testing.expect(global.enabled);
    try testing.expectEqualStrings("y", global.binding.?.keystrokes[0].inner.key);
    platform.dispatch_fn(&app, run_action);
    app.alive = false;
    app.pending = true;
    platform.open_fn(&app);
    platform.dispatch_fn(&app, run_action);
    try testing.expect(app.pending and app.dispatched == 1);
    try testing.expect(try platform.validate_fn(&app, a, run_action) == null);
    try testing.expect(app.leases == 0 and app.reads == 0);
}

test "moving menu item storage preserves all native action roles" {
    const a = testing.allocator;
    const roles = [_]OsAction{ .cut, .copy, .paste, .select_all, .undo, .redo };
    var menu = try Menu.init(a, "Edit");
    defer menu.deinit(a);
    try menu.setItems(a, &.{.separator});
    const items = try a.alloc(MenuItem, roles.len);
    @memset(items, .separator);
    menu = menu.withItems(a, items);
    for (roles, menu.items) |role, *item| item.* = try .osAction(a, @tagName(role), Action.unit("menu::Edit"), role);
    var copy = try menu.clone(a);
    defer copy.deinit(a);
    menu = menu.withItems(a, &.{});
    for (roles, copy.items) |role, item| {
        try testing.expect(item.action.os_action == role);
        try testing.expect(item.action.name.eqlStr(@tagName(role)));
        try testing.expect(!item.isChecked() and !item.isDisabled());
    }
}

fn exerciseValidation(a: Allocator, app: *TestApp) !void {
    defer std.debug.assert(app.leases == 0 and app.reads == 0);
    var state = (try AppMenuCallbacks(*TestApp).validate(app, a, run_action)).?;
    defer state.deinit(a);
    try testing.expectEqual(2, state.binding.?.keystrokes.len);
}

test "validation releases read and app leases when shortcut lookup or cloning fails" {
    const a = testing.allocator;
    var chord = try KeyBinding.init(a, "ctrl-k ctrl-r", run_action, null);
    defer chord.deinit(a);
    var app = TestApp{ .map = try .initWithBindings(a, &.{chord}), .active = null };
    defer app.map.deinit();
    try testing.checkAllAllocationFailures(a, exerciseValidation, .{&app});
}
