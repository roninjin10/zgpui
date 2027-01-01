//! AppKit menus for the Apache-2.0 Zig rewrite of
//! crates/gpui_platform_macos/src/platform.rs at 8033604e.
const std = @import("std");
const n = @import("native.zig");
const objc = n.objc;
const send = n.send;
const Id = n.Id;
const Allocator = std.mem.Allocator;
const t = @import("../platform_types.zig");
const keymap = @import("../keymap.zig");
const events = @import("../macos_events.zig");
const Action = @import("../action.zig").Action;

pub const Surface = enum(isize) { main = 1 << 32, dock = 2 << 32 };
pub const Entry = struct { action: Action, disabled: bool };

/// A table owns exactly the actions for one committed menu tree. Build both
/// the actions and their native peers before retiring the previous tree.
pub const Table = struct {
    items: std.ArrayList(Entry) = .empty,

    pub fn deinit(self: *Table, a: Allocator) void {
        for (self.items.items) |entry| entry.action.deinit(a);
        self.items.deinit(a);
        self.* = .{};
    }

    pub fn push(self: *Table, a: Allocator, surface: Surface, action: Action, disabled: bool) !isize {
        const index = self.items.items.len;
        if (index >= 1 << 32) return error.MenuTooLarge;
        try self.items.ensureUnusedCapacity(a, 1);
        self.items.appendAssumeCapacity(.{ .action = try action.clone(a), .disabled = disabled });
        return @backingInt(surface) + @as(isize, @intCast(index));
    }
};

pub const Menus = struct {
    main: Table = .{},
    dock: Table = .{},
    dock_menu: ?Id = null,

    pub fn deinit(self: *Menus, a: Allocator) void {
        self.main.deinit(a);
        self.dock.deinit(a);
        if (self.dock_menu) |menu| objc.release(menu);
        self.dock_menu = null;
    }

    pub fn lookup(self: *const Menus, tag: isize) ?Entry {
        if (tag < @backingInt(Surface.main)) return null;
        const surface: Surface = if (tag >= @backingInt(Surface.dock)) .dock else .main;
        const items = if (surface == .main) self.main.items.items else self.dock.items.items;
        const idx: usize = @intCast(tag - @backingInt(surface));
        return if (idx < items.len) items[idx] else null;
    }

    /// A command may rebuild the menu in its callback.
    pub fn copyEntry(self: *const Menus, a: Allocator, tag: isize) !?Entry {
        const entry = self.lookup(tag) orelse return null;
        return .{ .action = try entry.action.clone(a), .disabled = entry.disabled };
    }

    pub fn install(self: *Menus, a: Allocator, app: Id, delegate: Id, map: *const keymap.Keymap, comptime surface: Surface, configs: if (surface == .main) []const t.Menu else []const t.MenuItem) !void {
        const pool = n.Pool.init();
        defer pool.deinit();
        var tree: Tree = .{ .a = a, .surface = surface, .delegate = delegate, .map = map };
        errdefer tree.table.deinit(a);
        const menu = try tree.newMenu();
        if (surface == .main) {
            var fallback: ?Id = null;
            for (configs) |*config| {
                const title = try n.string(config.name.asStr());
                const submenu = try tree.newMenu();
                send(void, submenu, "setTitle:", .{title});
                tree.registerRole(submenu, config.menu_role);
                try tree.addItems(submenu, config.items);
                const item = try new("NSMenuItem");
                send(void, item, "setTitle:", .{title});
                send(void, item, "setSubmenu:", .{submenu});
                send(void, menu, "addItem:", .{item});
                send(void, item, "setEnabled:", .{n.boolean(!config.disabled)});
                if (fallback == null and config.menu_role == null and std.mem.eql(u8, config.name.asStr(), "Window")) fallback = submenu;
            }
            self.main.deinit(a);
            self.main = tree.table;
            if (tree.windows == null and fallback != null) {
                const Warning = struct {
                    var issued = std.atomic.Value(bool).init(false);
                };
                if (!Warning.issued.swap(true, .monotonic))
                    std.log.warn("Selecting the Window menu by title is deprecated. Set Menu.role(.window) instead.", .{});
            }
            send(void, app, "setWindowsMenu:", .{tree.windows orelse fallback});
        } else {
            try tree.addItems(menu, configs);
            self.dock.deinit(a);
            self.dock = tree.table;
            const previous = self.dock_menu;
            self.dock_menu = objc.retain(menu);
            if (previous) |old| objc.release(old);
        }
        // setServicesMenu: takes an NSMenu, not its parent NSMenuItem.
        if (surface == .main) send(void, app, "setServicesMenu:", .{tree.services});
        if (surface == .main) send(void, app, "setMainMenu:", .{menu});
    }
};

fn new(comptime name: [:0]const u8) !Id {
    return objc.autorelease(n.get(n.class(name), "new") orelse return error.NativeAllocationFailed);
}

fn selector(role: ?t.OsAction) n.Sel {
    return switch (role orelse return n.sel("handleGPUIMenuItem:")) {
        .cut => n.sel("cut:"),
        .copy => n.sel("copy:"),
        .paste => n.sel("paste:"),
        .select_all => n.sel("selectAll:"),
        .undo, .redo => n.sel("handleGPUIMenuItem:"),
    };
}

const Tree = struct {
    a: Allocator,
    surface: Surface,
    delegate: Id,
    map: *const keymap.Keymap,
    table: Table = .{},
    windows: ?Id = null,
    services: ?Id = null,

    fn registerRole(self: *Tree, menu: Id, role: ?t.MenuRole) void {
        if (self.surface != .main) return;
        const target = switch (role orelse return) {
            .window => &self.windows,
            .services => &self.services,
        };
        if (target.* == null) target.* = menu;
    }

    fn newMenu(self: Tree) !Id {
        const menu = try new("NSMenu");
        send(void, menu, "setDelegate:", .{self.delegate});
        return menu;
    }

    fn addItems(self: *Tree, menu: Id, items: []const t.MenuItem) anyerror!void {
        for (items) |*item| send(void, menu, "addItem:", .{try self.makeItem(item)});
    }

    fn makeItem(self: *Tree, config: *const t.MenuItem) !Id {
        switch (config.*) {
            .separator => return n.get(n.class("NSMenuItem"), "separatorItem") orelse error.NativeAllocationFailed,
            .action => |*command| {
                const title = try n.string(command.name.asStr());
                const empty = try n.string("");
                const raw = n.get(n.class("NSMenuItem"), "alloc") orelse return error.NativeAllocationFailed;
                const item = objc.autorelease(send(?Id, raw, "initWithTitle:action:keyEquivalent:", .{ title, selector(command.os_action), empty }) orelse return error.NativeAllocationFailed);
                if (n.osVersion().major >= 12) send(void, item, "setAllowsAutomaticKeyEquivalentLocalization:", .{n.boolean(false)});
                const bindings = try self.map.bindingsForActionInContext(self.a, command.action, &.{});
                defer self.a.free(bindings);
                try setShortcut(item, if (bindings.len == 0) null else bindings[bindings.len - 1]);
                if (command.checked) send(void, item, "setState:", .{@as(isize, 1)});
                send(void, item, "setEnabled:", .{n.boolean(!command.disabled)});
                send(void, item, "setTag:", .{try self.table.push(self.a, self.surface, command.action, command.disabled)});
                return item;
            },
            .submenu, .system_menu => {
                const item = try new("NSMenuItem");
                const submenu = try self.newMenu();
                if (config.* == .submenu) {
                    self.registerRole(submenu, config.submenu.menu_role);
                    try self.addItems(submenu, config.submenu.items);
                    send(void, item, "setEnabled:", .{n.boolean(!config.submenu.disabled)});
                } else switch (config.system_menu.menu_type) {
                    .services => self.registerRole(submenu, .services),
                }
                const name = if (config.* == .submenu) config.submenu.name.asStr() else config.system_menu.name.asStr();
                send(void, item, "setSubmenu:", .{submenu});
                send(void, item, "setTitle:", .{try n.string(name)});
                return item;
            },
        }
    }
};

const Shortcut = struct { key: []const u8 = "", mask: usize = 0 };
fn shortcut(binding: ?*const keymap.KeyBinding) Shortcut {
    const strokes = (binding orelse return .{}).keystrokes;
    if (strokes.len != 1) return .{};
    const m = strokes[0].display_modifiers;
    const mask = events.ModifierFlags{ .command = m.platform, .control = m.control, .option = m.alt, .shift = m.shift };
    return .{ .key = events.keyToMenuEquivalent(strokes[0].display_key), .mask = mask.raw() };
}

pub fn setShortcut(item: Id, binding: ?*const keymap.KeyBinding) !void {
    const next = shortcut(binding);
    if (std.mem.eql(u8, n.utf8(n.get(item, "keyEquivalent")), next.key) and send(usize, item, "keyEquivalentModifierMask", .{}) == next.mask) return;
    send(void, item, "setKeyEquivalent:", .{try n.string(next.key)});
    send(void, item, "setKeyEquivalentModifierMask:", .{next.mask});
}

const testing = std.testing;
test "replacement bounds memory and preserves other surface and live dispatch" {
    const a = testing.allocator;
    var menus: Menus = .{};
    defer menus.deinit(a);
    const tag = try menus.dock.push(a, .dock, .unit("test::Dock"), true);
    for (0..50) |_| {
        menus.main.deinit(a);
        for (0..131) |_| _ = try menus.main.push(a, .main, .unbind("test::Main"), false);
    }
    try testing.expectEqual(131, menus.main.items.items.len);
    const copy = (try menus.copyEntry(a, 1 << 32)).?;
    defer copy.action.deinit(a);
    menus.main.deinit(a);
    try testing.expect(copy.action.eql(.unbind("test::Main")) and !copy.disabled);
    try testing.expect(menus.lookup(tag).?.disabled and menus.lookup(tag).?.action.eql(.unit("test::Dock")));
    for ([_]isize{ -1, 0, 9, 1 << 32, tag + 1, std.math.maxInt(isize) }) |invalid| try testing.expect(menus.lookup(invalid) == null);
}

test "random tag resolution across independent surface rebuilds" {
    var random = std.Random.DefaultPrng.init(0x8033604e);
    const rng = random.random();
    const a = testing.allocator;
    var menus: Menus = .{};
    defer menus.deinit(a);
    var lengths = [_]usize{ 0, 0 };
    for (0..4096) |_| {
        const i = rng.uintLessThan(usize, 2);
        const table = if (i == 0) &menus.main else &menus.dock;
        const surface: Surface = if (i == 0) .main else .dock;
        if (rng.uintLessThan(u8, 10) == 0) {
            table.deinit(a);
            lengths[i] = 0;
        } else {
            const tag = try table.push(a, surface, .unit("test::Action"), lengths[i] % 2 == 1);
            try testing.expectEqual(@as(isize, @intCast(((i + 1) << 32) + lengths[i])), tag);
            lengths[i] += 1;
        }
        for (lengths, 1..) |len, number| {
            const j = rng.uintLessThan(usize, len + 2);
            const found = menus.lookup(@intCast((number << 32) + j));
            try testing.expect((found != null) == (j < len));
            if (found) |entry| try testing.expectEqual(j % 2 == 1, entry.disabled);
        }
    }
}

test "AppKit editing selectors and single-stroke shortcuts" {
    try testing.expect(selector(.undo) == selector(null) and selector(.redo) == selector(null));
    try testing.expect(selector(.select_all) == n.sel("selectAll:"));
    const a = testing.allocator;
    var chord = try keymap.KeyBinding.init(a, "cmd-k cmd-s", .unit("test::Chord"), null);
    defer chord.deinit(a);
    try testing.expectEqualStrings("", shortcut(&chord).key);
    var single = try keymap.KeyBinding.init(a, "cmd-alt-ctrl-shift-f12", .unit("test::Shortcut"), null);
    defer single.deinit(a);
    try testing.expectEqualStrings("\u{f70f}", shortcut(&single).key);
    try testing.expectEqual(@as(usize, 0x1e0000), shortcut(&single).mask);
}

test "unattached AppKit action item has role, tag, state and latest global binding" {
    const pool = n.Pool.init();
    defer pool.deinit();
    const a = testing.allocator;
    const action: Action = .unit("test::Copy");
    var config = (try t.MenuItem.osAction(a, "Copy", action, .copy)).checked(true).disabled(true);
    defer config.deinit(a);
    var bindings = [_]keymap.KeyBinding{
        try .init(a, "cmd-b", action, null),
        try .init(a, "cmd-c", action, null),
        try .init(a, "cmd-d", action, "Editor"),
    };
    defer for (&bindings) |*binding| binding.deinit(a);
    var map = try keymap.Keymap.initWithBindings(a, &bindings);
    defer map.deinit();
    var tree = Tree{ .a = a, .surface = .dock, .delegate = n.class("NSResponder"), .map = &map };
    defer tree.table.deinit(a);
    const item = try tree.makeItem(&config);
    try testing.expect(send(n.Sel, item, "action", .{}) == n.sel("copy:"));
    try testing.expectEqualStrings("Copy", n.utf8(n.get(item, "title")));
    try testing.expectEqualStrings("c", n.utf8(n.get(item, "keyEquivalent")));
    try testing.expectEqual(@as(usize, 1 << 20), send(usize, item, "keyEquivalentModifierMask", .{}));
    try testing.expectEqual(@backingInt(Surface.dock), send(isize, item, "tag", .{}));
    try testing.expectEqual(1, send(isize, item, "state", .{}));
    try testing.expect(!objc.flag(item, "isEnabled", .{}));
    try setShortcut(item, null);
    try testing.expectEqualStrings("", n.utf8(n.get(item, "keyEquivalent")));
    try testing.expectEqual(0, send(usize, item, "keyEquivalentModifierMask", .{}));
}

fn allocateTable(a: Allocator) !void {
    var table: Table = .{};
    defer table.deinit(a);
    for (0..12) |_| _ = try table.push(a, .main, .unbind("test::Owned"), false);
}

test "deep cloned menu payloads unwind at every allocation" {
    try testing.checkAllAllocationFailures(testing.allocator, allocateTable, .{});
}
