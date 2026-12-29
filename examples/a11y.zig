//! GPUI examples/a11y.rs at 8033604e6b36, Apache-2.0.
//! The semantic tree exposes a spin button, reset button, switch, and
//! ordered tasks. The spin button also accepts accessible adjustments.
const std = @import("std");
const gpui = @import("zgpui");
const tabs = @import("tab_stop.zig");
const Window = gpui.Window;
const App = gpui.App;
const Div = gpui.Div(Window);
const div = gpui.div;
const rgb = gpui.rgb;
const px = gpui.px;
const tasks = [_][]const u8{ "Write code", "Run tests", "Ship it" };
const Tab = gpui.UnitAction("a11y_example::Tab");
const TabPrev = gpui.UnitAction("a11y_example::TabPrev");

const Demo = struct {
    const Cx = gpui.Context(Demo);
    focus: gpui.FocusHandle,
    count: i32 = 0,
    enabled: bool = false,
    label: [48]u8 = undefined,

    fn make(w: *Window, cx: *App) !gpui.Entity(Demo) {
        var focus = try cx.focusHandle();
        errdefer focus.deinit();
        try w.focus(&focus, cx);
        return cx.create(Demo{ .focus = focus });
    }
    pub fn deinit(self: *Demo) void {
        self.focus.deinit();
    }
    fn next(_: *const Tab, w: *Window, _: *App) void {
        w.focusNext();
    }
    fn prev(_: *const TabPrev, w: *Window, _: *App) void {
        w.focusPrev();
    }
    fn increment(self: *Demo, _: ?*const gpui.a11y.ActionData, _: *Window, cx: *Cx) !void {
        self.count +|= 1;
        cx.notify();
    }
    fn decrement(self: *Demo, _: ?*const gpui.a11y.ActionData, _: *Window, cx: *Cx) !void {
        self.count = @max(0, self.count - 1);
        cx.notify();
    }
    fn click(self: *Demo, _: *const gpui.ClickEvent, w: *Window, cx: *Cx) !void {
        try self.increment(null, w, cx);
    }
    fn reset(self: *Demo, _: *const gpui.ClickEvent, _: *Window, cx: *Cx) !void {
        self.count = 0;
        cx.notify();
    }
    fn toggle(self: *Demo, _: *const gpui.ClickEvent, _: *Window, cx: *Cx) !void {
        self.enabled = !self.enabled;
        cx.notify();
    }
    pub fn render(self: *Demo, _: *Window, cx: *Cx) !Div {
        const a = cx.app.allocator;
        var root = (try div(Window, a)).id("root").role(.application).ariaLabel("Accessibility Demo").trackFocus(&self.focus)
            .onAction(Tab, next).onAction(TabPrev, prev)
            .sizeFull().flex().flexCol().gap4().p4().bg(rgb(0x1e1e2e)).textColor(rgb(0xcdd6f4));
        errdefer root.deinit();
        root = root.child((try div(Window, a)).id("heading").role(.heading).ariaLevel(1).ariaLabel("Accessibility Demo").textXl().fontWeight(.BOLD)
            .child(gpui.text(@src(), "Accessibility Demo")));
        {
            var row = (try div(Window, a)).flex().itemsCenter().gap3();
            errdefer row.deinit();
            const label = try std.fmt.bufPrint(&self.label, "Counter: {d}", .{self.count});
            var value: [40]u8 = undefined;
            const display = try std.fmt.bufPrint(&value, "Count: {d}", .{self.count});
            var counter = (try div(Window, a)).id("counter").focusable().tabStop(true).role(.spin_button)
                .ariaLabel(label).ariaNumericValue(@floatFromInt(self.count)).ariaMinNumericValue(0)
                .onA11yAction(.increment, tabs.listen(cx, increment)).onA11yAction(.decrement, tabs.listen(cx, decrement))
                .onClick(tabs.listen(cx, click)).px3().py1().roundedMd().bg(rgb(0x89b4fa)).textColor(rgb(0x1e1e2e)).cursorPointer();
            {
                errdefer counter.deinit();
                row = row.child(counter.child(gpui.text(@src(), try gpui.SharedString.init(a, display))));
            }
            row = row.child((try div(Window, a)).id("reset").focusable().tabStop(true).role(.button).ariaLabel("Reset counter")
                .px3().py1().roundedMd().bg(rgb(0x585b70)).cursorPointer().onClick(tabs.listen(cx, reset))
                .child(gpui.text(@src(), "Reset")));
            root = root.child(row);
        }
        {
            var row = (try div(Window, a)).flex().itemsCenter().gap2();
            errdefer row.deinit();
            var track = (try div(Window, a)).id("toggle").focusable().tabStop(true).role(.@"switch").ariaLabel("Enable feature")
                .ariaToggled(if (self.enabled) .true else .false).w(px(44)).h(px(24)).roundedFull().cursorPointer()
                .bg(rgb(if (self.enabled) 0x89b4fa else 0x585b70)).onClick(tabs.listen(cx, toggle));
            errdefer track.deinit();
            const thumb = (try div(Window, a)).size(px(20)).roundedFull().bg(gpui.white()).mt(px(2)).ml(px(if (self.enabled) 22 else 2));
            root = root.child(row.child(track.child(thumb)).child(gpui.text(@src(), "Enable feature")));
        }
        var list = (try div(Window, a)).id("task-list").role(.list).ariaLabel("Tasks").ariaSizeOfSet(tasks.len).flex().flexCol().gap1();
        errdefer list.deinit();
        inline for (tasks, 0..) |label, i| {
            const numbered = std.fmt.comptimePrint("{d}. {s}", .{ i + 1, label });
            list = list.child((try div(Window, a)).id(gpui.ElementId.namedUsize("task", i)).role(.list_item).ariaLabel(label)
                .ariaPositionInSet(i + 1).py1().px2().child(gpui.text(@src(), numbered)));
        }
        return root.child(list);
    }
};

fn verifyTree(w: *Window) !gpui.a11y.NodeId {
    const update = w.a11y.lastA11yTreeUpdate() orelse return error.NoTree;
    var counter: ?gpui.a11y.NodeId = null;
    var list_items: usize = 0;
    var found_switch = false;
    for (update.nodes) |entry| switch (entry.node.role) {
        .spin_button => {
            if (entry.node.numeric_value != 0 or entry.node.min_numeric_value != 0 or !entry.node.actions.contains(.increment) or !entry.node.actions.contains(.decrement)) return error.InvalidSpinButton;
            counter = entry.id;
        },
        .list_item => {
            list_items += 1;
            if (list_items > tasks.len or entry.node.position_in_set != list_items - 1 or !std.mem.eql(u8, entry.node.label orelse "", tasks[list_items - 1])) return error.InvalidTask;
        },
        .@"switch" => found_switch = entry.node.toggled == .false,
        else => {},
    };
    if (list_items != tasks.len or !found_switch) return error.MissingControl;
    return counter orelse error.MissingCounter;
}

pub fn launch(cx: *App, headless: bool) !void {
    try tabs.bind(cx, "tab", Tab);
    try tabs.bind(cx, "shift-tab", TabPrev);
    const h = try cx.openWindow(.{
        .window_bounds = .centered(null, gpui.size(px(500), px(400)), cx.platform().displayContext()),
        .titlebar = .{ .title = .newStatic("GPUI Accessibility Demo") },
    }, Demo.make);
    if (!headless) return cx.activate(true);
    const host = try h.erase().resolve(cx);
    const w = host.window;
    var callbacks = w.a11y.callbacks(null) orelse return error.NoAccessibility;
    defer callbacks.deinit();
    var initial = try callbacks.activation();
    defer initial.deinit();
    try host.draw(true);
    const id = try verifyTree(w);
    for ([_]gpui.AccessibleAction{ .decrement, .increment, .increment, .decrement }, [_]i32{ 0, 1, 2, 1 }) |action, expected| {
        if (!w.a11y.handleA11yAction(.{ .target_node = id, .action = action }, .{ .window = w, .app = cx })) return error.UnhandledAction;
        if ((try h.read(cx)).count != expected) return error.WrongCounter;
    }
    try tabs.press(w, "tab");
    try tabs.press(w, "tab");
    try host.draw(true);
    try tabs.press(w, "enter");
    if ((try h.read(cx)).count != 0) return error.ResetFailed;
    try tabs.press(w, "tab");
    try host.draw(true);
    try tabs.press(w, "enter");
    if (!(try h.read(cx)).enabled) return error.SwitchFailed;
    try host.draw(true);
    for ((w.a11y.lastA11yTreeUpdate() orelse return error.NoTree).nodes) |entry| {
        if (entry.node.role == .@"switch" and entry.node.toggled == .true) return;
    }
    return error.SwitchNotReported;
}

test "accessibility tree exposes real counter actions, list positions and switch state" {
    try tabs.testLaunch(launch);
}
