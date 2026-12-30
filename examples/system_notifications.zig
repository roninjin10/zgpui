//! Zig rewrite under Apache-2.0 of zed-industries/gpui
//! crates/gpui/examples/system_notifications.rs at 8033604e6b36.
//! Post, replace and dismiss a tagged notification. The virtual example
//! routes responses through GPUI entities without contacting the OS service.
const std = @import("std");
const gpui = @import("zgpui");
const App = gpui.App;
const Window = gpui.Window;
const Div = gpui.Div(Window);
const Context = gpui.Context(Example);
const Entity = gpui.Entity(Example);
const Response = gpui.SystemNotificationResponse;
const tag = "gpui-system-notification-example";
const body = "Shown as written: 50% done, %d, <b>, &amp; and <tag at the end";
const title = "System Notifications Example";
const size = gpui.size(gpui.px(560), gpui.px(360));

fn format(a: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !gpui.SharedString {
    const bytes = try std.fmt.allocPrint(a, fmt, args);
    defer a.free(bytes);
    return .init(a, bytes);
}

const Example = struct {
    allocator: std.mem.Allocator,
    headless: bool,
    revision: usize = 0,
    status: gpui.SharedString = .newStatic("No notification posted yet"),
    posted: ?gpui.SystemNotification = null,

    pub fn deinit(self: *Example) void {
        self.status.deinit();
        if (self.posted) |*item| item.deinit(self.allocator);
    }

    fn setStatus(self: *Example, status: gpui.SharedString, cx: *Context) void {
        self.status.deinit();
        self.status = status;
        cx.notify();
    }

    fn show(self: *Example, cx: *Context) !void {
        const a = cx.app.allocator;
        const revision = try std.math.add(usize, self.revision, 1);
        var buf: [64]u8 = undefined;
        const heading = try std.fmt.bufPrint(&buf, "Example notification {d}", .{revision});
        var item = try gpui.SystemNotification.init(a, tag, heading, body, &.{
            .{ .id = .newStatic("open"), .label = .newStatic("Open") },
            .{ .id = .newStatic("snooze"), .label = .newStatic("Snooze") },
        });
        errdefer item.deinit(a);
        const status = try format(a, "Posted notification revision {d}", .{revision});
        if (self.headless) {
            if (self.posted) |*old| old.deinit(a);
            self.posted = item;
        } else {
            cx.app.showSystemNotification(item);
            item.deinit(a);
        }
        self.revision = revision;
        self.setStatus(status, cx);
    }

    fn dismiss(self: *Example, cx: *Context) void {
        if (self.headless) {
            if (self.posted) |*item| item.deinit(cx.app.allocator);
            self.posted = null;
        } else {
            var task = cx.app.dismissSystemNotification(tag);
            task.detach();
        }
        self.setStatus(.newStatic("Dismissed the notification"), cx);
    }

    fn button(a: std.mem.Allocator, comptime id: []const u8, comptime label: []const u8, comptime handler: anytype) !Div {
        const Click = struct {
            fn clicked(_: *const gpui.ClickEvent, w: *Window, cx: *App) !void {
                var view = try w.root(Example) orelse return error.MissingRoot;
                defer view.deinit();
                try view.update(cx, handler);
            }
        };
        return (try gpui.div(Window, a)).id(id).role(.button).ariaLabel(label).tabIndex(0).px4().py2()
            .roundedMd().bg(gpui.rgb(0x3f3f46)).hover(gpui.styled(gpui.StyleRefinement{}).bg(gpui.rgb(0x52525b)).finish())
            .active(gpui.styled(gpui.StyleRefinement{}).bg(gpui.rgb(0x71717a)).finish())
            .focusVisible(gpui.styled(gpui.StyleRefinement{}).bg(gpui.rgb(0x52525b)).finish()).cursorPointer()
            .child(gpui.text(@src(), label)).onClick(Click.clicked);
    }

    fn buttons(a: std.mem.Allocator) !Div {
        var row = (try gpui.div(Window, a)).flex().gap3();
        errdefer row.deinit();
        row = row.child(try button(a, "show", "Show or replace", show));
        return row.child(try button(a, "dismiss", "Dismiss", dismiss));
    }

    pub fn render(self: *Example, _: *Window, cx: *Context) !Div {
        const a = cx.app.allocator;
        var root = (try gpui.div(Window, a)).flex().flexCol().sizeFull().gap4().p8().bg(gpui.rgb(0x18181b)).textColor(gpui.rgb(0xf4f4f5));
        errdefer root.deinit();
        root = root.child((try gpui.div(Window, a)).text2xl().child(gpui.text(@src(), "GPUI system notifications")));
        root = root.child((try gpui.div(Window, a)).textSm().textColor(gpui.rgb(0xa1a1aa)).child(gpui.text(@src(), "Post repeatedly to replace the notification with the same tag. Click the notification body or an action button to send a response back to GPUI.")));
        root = root.child(try buttons(a));
        root = root.child((try gpui.div(Window, a)).id("status").role(.status).mt2().p4().roundedMd().bg(gpui.rgb(0x27272a))
            .child(gpui.text(@src(), self.status.clone())));
        if (@import("builtin").os.tag == .macos) {
            root = root.child((try gpui.div(Window, a)).mt2().textXs().textColor(gpui.rgb(0x71717a)).child(gpui.text(@src(), "macOS only delivers notifications when this example runs from an app bundle.")));
        }
        return root;
    }
};

const Receive = struct {
    response: *const Response,

    pub fn call(self: Receive, view: *Example, cx: *Context) !void {
        const reply = self.response;
        const status = if (reply.action_id) |id|
            try format(cx.app.allocator, "Received action '{s}' for tag '{s}'", .{ id.asStr(), reply.tag.asStr() })
        else
            try format(cx.app.allocator, "Notification body clicked for tag '{s}'", .{reply.tag.asStr()});
        view.setStatus(status, cx);
    }

    fn deliver(view: *const Entity, reply: *const Response, cx: *App) !void {
        try view.update(cx, Receive{ .response = reply });
    }
};

const Native = struct {
    handle: gpui.WindowHandle(Example),
    pub fn call(self: *Native, reply: Response, cx: *App) !void {
        if (!self.handle.isOpen(cx)) return;
        var view = try self.handle.entity(cx);
        defer view.deinit();
        try Receive.deliver(&view, &reply, cx);
    }
};

const Build = struct {
    headless: bool,
    pub fn call(self: *const Build, w: *Window, cx: *App) !Entity {
        try w.a11y.setWindowTitle(title);
        return cx.create(Example{ .headless = self.headless, .allocator = cx.allocator });
    }
};

fn click(w: *Window, index: usize) !void {
    const boxes = w.pointer.recordedHitboxes();
    if (boxes.len != 2) return error.MissingNotificationButtons;
    const p = boxes[index].bounds.center();
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = p } });
    _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = p } });
    _ = try w.dispatchEvent(&.{ .mouse_up = .{ .position = p } });
}

// Focus the button through its published accessibility node, then exercise
// GPUI's keyboard click synthesis on that same painted control.
fn replaceFromKeyboard(w: *Window, cx: *App) !void {
    var callbacks = w.a11y.callbacks(null) orelse return error.MissingAccessibility;
    defer callbacks.deinit();
    var initial = try callbacks.activation();
    initial.deinit();
    _ = try w.draw(try w.host.?.root.?.clone());
    const tree = w.tree_update orelse return error.MissingTree;
    var count: usize = 0;
    var found_status = false;
    for (tree.nodes) |entry| {
        if (entry.node.role == .status) found_status = true;
        if (entry.node.role != .button) continue;
        count += 1;
        const label = entry.node.label orelse return error.UnlabeledButton;
        if (!entry.node.supportsAction(.click) or !entry.node.supportsAction(.focus)) return error.InaccessibleButton;
        if (std.mem.eql(u8, label, "Show or replace")) {
            try callbacks.action(.{ .target_node = entry.id, .action = .focus });
        } else if (!std.mem.eql(u8, label, "Dismiss")) return error.IncorrectLabel;
    }
    if (count != 2 or !found_status) return error.IncompleteTree;
    _ = w.a11y.drainCallbacks(.{ .window = w, .app = cx, .window_focus = &w.focus_state });
    if (!w.hasFocus()) return error.UnfocusedButton;
    var key = try gpui.Keystroke.parse(cx.allocator, "enter");
    defer key.deinit(cx.allocator);
    _ = try w.dispatchEvent(&.{ .key_down = .{ .keystroke = key } });
    _ = try w.dispatchEvent(&.{ .key_up = .{ .keystroke = key } });
}

const CheckReply = struct {
    handle: gpui.WindowHandle(Example),
    expected: []const u8,
    dismiss: bool,

    pub fn call(self: *CheckReply, cx: *App) !void {
        const view = try self.handle.read(cx);
        if (!view.status.eqlStr(self.expected)) return error.IncorrectNotificationResponse;
        if (self.dismiss) {
            const host = try self.handle.erase().resolve(cx);
            try click(host.window, 1);
            if (view.posted != null or !view.status.eqlStr("Dismissed the notification")) return error.DismissFailed;
        }
    }
};

fn exercise(cx: *App, handle: gpui.WindowHandle(Example)) !void {
    const host = try handle.erase().resolve(cx);
    var entity = try handle.entity(cx);
    defer entity.deinit();
    var sub = try cx.subscribe(&entity, Response, Receive.deliver);
    sub.detach();
    const press = @import("tab_stop.zig").press;
    try press(host.window, "tab");
    try host.draw(true);
    const first = host.window.focusedId() orelse return error.MissingNotificationFocus;
    try press(host.window, "shift-tab");
    try host.draw(true);
    if (host.window.focusedId() == null or host.window.isFocused(first)) return error.NotificationTraversalFailed;
    try click(host.window, 0);
    const view = entity.read(cx);
    if (view.revision != 1 or view.posted == null or !view.posted.?.tag.eqlStr(tag)) return error.PostFailed;
    try replaceFromKeyboard(host.window, cx);
    const item = view.posted orelse return error.NoNotification;
    if (!item.title.eqlStr("Example notification 2") or !item.body.eqlStr(body) or !item.tag.eqlStr(tag) or
        item.actions.len != 2 or !item.actions[0].id.eqlStr("open") or !item.actions[1].label.eqlStr("Snooze") or
        !view.status.eqlStr("Posted notification revision 2")) return error.ReplaceFailed;
    inline for ([_]?[]const u8{ null, "open", "snooze" }, 0..) |id, i| {
        const expected = if (id) |name| "Received action '" ++ name ++ "' for tag '" ++ tag ++ "'" else "Notification body clicked for tag '" ++ tag ++ "'";
        try cx.emit(entity.entityId(), Response{ .tag = .newStatic(tag), .action_id = if (id) |name| .newStatic(name) else null });
        try cx.deferCallback(CheckReply{ .handle = handle, .expected = expected, .dismiss = i == 2 });
    }
}

/// Use an actual native service only for an interactive desktop launch.
pub fn launch(cx: *gpui.App, headless: bool) !void {
    try @import("tab_stop.zig").enableTraversal(cx);
    if (!headless) cx.setAppIdentity("dev.zed.gpui.system-notifications", "GPUI Notifications");
    const builder = Build{ .headless = headless };
    const handle = try cx.openWindow(.{
        .window_bounds = if (headless) .{ .windowed = .{ .size = size } } else .centered(null, size, cx.platform().displayContext()),
        .titlebar = .{ .title = .newStatic(title) },
    }, &builder);
    cx.activate(true);
    if (headless) return exercise(cx, handle);
    var sub = try cx.onSystemNotificationResponse(Native{ .handle = handle });
    sub.detach();
}

test "notification controls support keyboard traversal and accessibility replacements" {
    try @import("tab_stop.zig").testLaunch(launch);
}
