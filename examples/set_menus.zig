//! Zig rewrite under Apache-2.0 of zed-industries/gpui
//! crates/gpui/examples/set_menus.rs at 8033604e6b36.
//! Rebuild application menus after each mode change.
const std = @import("std");
const gpui = @import("zgpui");
const App = gpui.App;
const Window = gpui.Window;
const Quit = gpui.UnitAction("set_menus::Quit");
const ToggleCheck = gpui.UnitAction("set_menus::ToggleCheck");
const AppState = struct { view_mode: enum { list, grid } = .list };

const SetMenus = struct {
    fn make(_: *Window, cx: *App) !gpui.Entity(SetMenus) {
        return cx.create(SetMenus{});
    }

    pub fn render(_: *SetMenus, _: *Window, cx: *gpui.Context(SetMenus)) !gpui.Div(Window) {
        return (try gpui.div(Window, cx.app.allocator)).flex().bg(gpui.white()).sizeFull().justifyCenter()
            .itemsCenter().textXl().textColor(gpui.black()).child(gpui.text(@src(), "Set Menus Example"));
    }
};

fn quit(_: *const Quit, cx: *App) void {
    std.debug.print("Gracefully quitting the application...\n", .{});
    cx.quit();
}

fn toggle(_: *const ToggleCheck, cx: *App) !void {
    const state = try cx.globalMut(AppState);
    const previous = state.view_mode;
    state.view_mode = if (previous == .list) .grid else .list;
    errdefer state.view_mode = previous;
    try setAppMenus(cx);
}

fn modeItem(comptime name: []const u8, checked: bool) gpui.MenuItem {
    return .{ .action = .{ .name = .newStatic(name), .action = .unit(ToggleCheck.action_name), .checked = checked } };
}

fn setAppMenus(cx: *App) !void {
    const list = cx.global(AppState).view_mode == .list;
    // setMenus takes an independent deep copy, including nested items.
    var modes = [_]gpui.MenuItem{ modeItem("List", list), modeItem("Grid", !list) };
    var items = [_]gpui.MenuItem{
        .{ .system_menu = .{ .name = .newStatic("Services"), .menu_type = .services } },
        .separator,
        .{ .action = .{ .name = .newStatic("Disabled Item"), .action = .unit(ToggleCheck.action_name), .disabled = true } },
        .{ .submenu = .{ .name = .newStatic("Disabled Submenu"), .disabled = true } },
        .separator,
        modeItem("List Mode", list),
        .{ .submenu = .{ .name = .newStatic("Mode"), .items = &modes } },
        .separator,
        .{ .action = .{ .name = .newStatic("Quit"), .action = .unit(Quit.action_name) } },
    };
    try cx.setMenus(&.{.{ .name = .newStatic("set_menus"), .items = &items }});
}

fn checkMode(cx: *App, list: bool) !void {
    const menus = cx.getMenus() orelse return error.NoMenu;
    if (menus.len != 1 or menus[0].items.len != 9) return error.WrongMenu;
    const items = menus[0].items;
    const modes = items[6].submenu.items;
    if (items[0].system_menu.menu_type != .services or !items[2].action.disabled or !items[3].submenu.disabled or
        (cx.global(AppState).view_mode == .list) != list or items[5].action.checked != list or
        modes.len != 2 or modes[0].action.checked != list or modes[1].action.checked == list or
        !cx.hasGlobalActionListener(items[8].action.action)) return error.WrongMenuState;
}

/// Install both actions, then test toggling from the parent and child menus.
pub fn launch(cx: *gpui.App, headless: bool) !void {
    try cx.setGlobal(AppState{});
    cx.activate(true);
    try cx.onAction(Quit, quit);
    try cx.onAction(ToggleCheck, toggle);
    try setAppMenus(cx);
    _ = try cx.openWindow(if (headless) .{ .window_bounds = .{ .windowed = .{ .size = .init(gpui.px(640), gpui.px(480)) } } } else .{}, SetMenus.make);
    if (headless) {
        try checkMode(cx, true);
        cx.dispatchAction(cx.getMenus().?[0].items[5].action.action);
        try checkMode(cx, false);
        cx.dispatchAction(cx.getMenus().?[0].items[6].submenu.items[0].action.action);
        try checkMode(cx, true);
    }
}
