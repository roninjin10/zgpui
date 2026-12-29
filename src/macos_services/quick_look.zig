//! Zig rewrite under Apache-2.0 of crates/gpui_platform_macos/src/quick_look.rs
//! in zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! All entry points, including class setup, run on the main thread. The
//! AppKit callbacks never acquire a window state lock. Quick Look can run
//! a nested event loop at any point during presentation or dismissal.

const std = @import("std");
const keyboard = @import("../keystroke.zig");
const objc = @import("objc.zig");
const Id = objc.Id;
const Sel = objc.Sel;
const send = objc.send;
const Allocator = std.mem.Allocator;
const Keystroke = keyboard.Keystroke;
const Binding = keyboard.KeybindingKeystroke;
const testing = std.testing;

extern fn objc_setAssociatedObject(object: Id, key: *const anyopaque, value: ?Id, policy: usize) void;
extern fn objc_getAssociatedObject(object: Id, key: *const anyopaque) ?Id;
extern fn objc_getClass(name: [*:0]const u8) ?Id;

/// The platform events module supplies its normal NSEvent parser so dismissal
/// honors exactly the keyboard layout and modifier semantics of window input.
/// Return an owned Keystroke allocated with the supplied allocator.
pub const ParseKeystroke = *const fn (Allocator, Id) anyerror!Keystroke;

var parse_keystroke: ?ParseKeystroke = null;
var preview_item_key: u8 = 0;
var panel_class: ?Id = null;
var attempted_load = false;
var active: ?*Shortcuts = null;

fn loadPanelClass() ?Id {
    const path = objc.string("/System/Library/Frameworks/QuickLookUI.framework") catch return null;
    const bundle = send(?Id, objc.class("NSBundle"), "bundleWithPath:", .{path}) orelse return null;
    const name = objc.string("QLPreviewPanel") catch return null;
    const cls = send(?Id, bundle, "classNamed:", .{name}) orelse return null;
    // classNamed: loads the bundle and makes the two protocols available.
    const view_class = objc_getClass("GPUIView") orelse return null;
    objc.addProtocol(view_class, "QLPreviewPanelDataSource") catch return null;
    objc.addProtocol(view_class, "QLPreviewPanelDelegate") catch return null;
    return cls;
}

fn panelClass() ?Id {
    if (!attempted_load) {
        attempted_load = true;
        panel_class = loadPanelClass();
    }
    return panel_class;
}

/// Install before objc_registerClassPair. Discard an unregistered class on
/// failure since the runtime cannot remove a partly installed method set.
pub fn addViewMethods(view_class: Id, parser: ParseKeystroke) !void {
    try objc.addMethod(view_class, "acceptsPreviewPanelControl:", &accepts, objc.bool_encoding ++ "@:@");
    try objc.addMethod(view_class, "beginPreviewPanelControl:", &begin, "v@:@");
    try objc.addMethod(view_class, "endPreviewPanelControl:", &end, "v@:@");
    try objc.addMethod(view_class, "numberOfPreviewItemsInPreviewPanel:", &count, "q@:@");
    try objc.addMethod(view_class, "previewPanel:previewItemAtIndex:", &itemAt, "@@:@q");
    try objc.addMethod(view_class, "previewPanel:handleEvent:", &handleEvent, objc.bool_encoding ++ "@:@@");
    parse_keystroke = parser;
}

fn setItem(view: Id, url: ?Id) void {
    // OBJC_ASSOCIATION_RETAIN_NONATOMIC releases the URL on replacement or
    // view destruction, independently of any MacWindow state.
    objc_setAssociatedObject(view, &preview_item_key, url, 1);
}

fn item(view: Id) ?Id {
    return objc_getAssociatedObject(view, &preview_item_key);
}

// Main-thread-only snapshots. A parser or close callback can synchronously
// end panel control or install new bindings while an event is being handled.
const Shortcuts = struct {
    allocator: Allocator,
    owner: Id,
    values: []Binding,
    refs: usize = 1,

    fn init(allocator: Allocator, owner: Id, source: []const Binding) !*Shortcuts {
        const result = try allocator.create(Shortcuts);
        errdefer allocator.destroy(result);
        const values = try allocator.alloc(Binding, source.len);
        errdefer allocator.free(values);
        var initialized: usize = 0;
        errdefer for (values[0..initialized]) |*value| value.deinit(allocator);
        for (values, source) |*dest, value| {
            dest.* = try value.clone(allocator);
            initialized += 1;
        }
        result.* = .{ .allocator = allocator, .owner = owner, .values = values };
        return result;
    }

    fn retain(self: *Shortcuts) *Shortcuts {
        self.refs += 1;
        return self;
    }

    fn release(self: *Shortcuts) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        const allocator = self.allocator;
        for (self.values) |*value| value.deinit(allocator);
        allocator.free(self.values);
        allocator.destroy(self);
    }

    fn install(self: *Shortcuts) void {
        const previous = active;
        active = self.retain();
        if (previous) |old| old.release();
    }

    fn remove(owner: Id) void {
        const current = active orelse return;
        if (current.owner != owner) return;
        active = null;
        current.release();
    }
};

const Control = enum { ours, other, none };

const Panel = struct {
    view: Id,
    panel: Id,

    fn control(self: Panel) Control {
        const controller = send(?Id, self.panel, "currentController", .{}) orelse return .none;
        return if (controller == self.view) .ours else .other;
    }

    fn isVisible(self: Panel) bool {
        return objc.flag(self.panel, "isVisible", .{});
    }

    fn matches(self: Panel, url: Id) bool {
        return objc.flag(item(self.view) orelse return false, "isEqual:", .{url});
    }

    fn assign(self: Panel, url: ?Id) void {
        setItem(self.view, url);
    }

    fn updateController(self: Panel) void {
        send(void, self.panel, "updateController", .{});
    }

    fn orderFront(self: Panel) void {
        send(void, self.panel, "makeKeyAndOrderFront:", .{self.view});
    }

    fn reload(self: Panel) void {
        send(void, self.panel, "reloadData", .{});
    }

    fn detach(self: Panel) void {
        setDataSourceAndDelegate(self.panel, null);
    }

    fn close(self: Panel) void {
        send(void, self.panel, "close", .{});
    }
};

fn present(panel: anytype, url: Id, shortcuts: *Shortcuts) void {
    const visible = panel.isVisible();
    if (visible and panel.control() == .ours and panel.matches(url)) {
        panel.close();
        return;
    }
    // acceptsPreviewPanelControl: requires a preview item before updating.
    panel.assign(url);
    panel.updateController();
    if (visible and panel.control() != .ours) {
        panel.assign(null);
        return;
    }

    // Hidden panels only choose a controller when ordered front.
    panel.orderFront();
    const control = panel.control();
    if (control == .ours) {
        shortcuts.install();
        panel.reload();
    } else {
        panel.assign(null);
        if (!visible and control == .none) panel.close();
    }
}

/// Borrow a live GPUIView, NSURL and bindings. Call from the main run loop
/// after checking window liveness and filtering repeat key-down opens. The
/// allocator must remain valid until control ends or windowWillClose runs.
pub fn show(allocator: Allocator, view: Id, url: Id, dismiss_keystrokes: []const Binding) !void {
    const pool = objc.Pool.init();
    defer pool.deinit();
    _ = objc.retain(view);
    defer objc.release(view);
    const window = send(?Id, view, "window", .{}) orelse return;
    if (!objc.flag(window, "isKeyWindow", .{})) return;
    const cls = panelClass() orelse {
        std.log.warn("Quick Look preview panel is unavailable", .{});
        return;
    };
    // Copy before sharedPreviewPanel or orderFront can re-enter window code.
    const shortcuts = try Shortcuts.init(allocator, view, dismiss_keystrokes);
    defer shortcuts.release();
    _ = objc.retain(url);
    defer objc.release(url);
    const panel = objc.retain(send(?Id, cls, "sharedPreviewPanel", .{}) orelse return);
    defer objc.release(panel);
    present(Panel{ .view = view, .panel = panel }, url, shortcuts);
}

fn closeOwnedPanel(panel: anytype) void {
    if (panel.control() != .ours) return;
    panel.detach();
    panel.close();
    panel.updateController();
}

/// Run before releasing GPUIView. Does not load QuickLookUI or create a panel.
pub fn windowWillClose(view: Id) void {
    const cls = panel_class orelse return;
    const pool = objc.Pool.init();
    defer pool.deinit();
    setItem(view, null);
    Shortcuts.remove(view);
    if (!objc.flag(cls, "sharedPreviewPanelExists", .{})) return;
    const panel = objc.retain(send(?Id, cls, "sharedPreviewPanel", .{}) orelse return);
    defer objc.release(panel);
    closeOwnedPanel(Panel{ .view = view, .panel = panel });
}

fn accepts(view: Id, _: Sel, _: Id) callconv(.c) objc.Bool {
    return objc.fromBool(item(view) != null);
}

fn begin(view: Id, _: Sel, panel: Id) callconv(.c) void {
    setDataSourceAndDelegate(panel, view);
}

fn end(view: Id, _: Sel, panel: Id) callconv(.c) void {
    setDataSourceAndDelegate(panel, null);
    setItem(view, null);
    Shortcuts.remove(view);
}

fn setDataSourceAndDelegate(panel: Id, view: ?Id) void {
    send(void, panel, "setDataSource:", .{view});
    send(void, panel, "setDelegate:", .{view});
}

fn count(view: Id, _: Sel, _: Id) callconv(.c) isize {
    return @intFromBool(item(view) != null);
}

fn itemAt(view: Id, _: Sel, _: Id, index: isize) callconv(.c) ?Id {
    if (index != 0) return null;
    return objc.autorelease(objc.retain(item(view) orelse return null));
}

const Dismissal = enum { unhandled, consumed, close };

fn dismissal(stroke: Keystroke, repeat: bool, bindings: []const Binding) Dismissal {
    for (bindings) |binding| {
        if (stroke.shouldMatch(binding)) return if (repeat) .consumed else .close;
    }
    return .unhandled;
}

fn handleEvent(view: Id, _: Sel, panel: Id, event: Id) callconv(.c) objc.Bool {
    const key_down: usize = 10;
    if (send(usize, event, "type", .{}) != key_down or !objc.flag(panel, "isKeyWindow", .{}))
        return objc.fromBool(false);
    const preview: Panel = .{ .view = view, .panel = panel };
    if (preview.control() != .ours) return objc.fromBool(false);
    const parse = parse_keystroke orelse return objc.fromBool(false);
    const keys = active orelse return objc.fromBool(false);
    if (keys.owner != view) return objc.fromBool(false);
    const action = blk: {
        _ = keys.retain();
        defer keys.release();
        var stroke = parse(keys.allocator, event) catch return objc.fromBool(false);
        defer stroke.deinit(keys.allocator);
        break :blk dismissal(stroke, objc.flag(event, "isARepeat", .{}), keys.values);
    };
    if (action == .close) preview.close();
    return objc.fromBool(action != .unhandled);
}

test "Quick Look dismissal matches mapped bindings and consumes repeats without closing" {
    const a = testing.allocator;
    const bindings = [_]Binding{
        try Binding.fromKeystroke(a, .{ .modifiers = .{ .platform = true }, .key = "y" }),
        try Binding.fromKeystroke(a, .{ .key = "space" }),
        try Binding.init(a, .{ .key = "@" }, .{ .shift = true }, "2"),
    };
    defer for (bindings) |binding| {
        var value = binding;
        value.deinit(a);
    };
    for ([_][]const u8{ "cmd-y", "space", "cmd-shift-y", "y", "cmd-x", "shift-2->@" }, 0..) |name, i| {
        var stroke = try Keystroke.parse(a, name);
        defer stroke.deinit(a);
        const matches = i < 2 or i == 5;
        try testing.expectEqual(if (matches) Dismissal.close else .unhandled, dismissal(stroke, false, &bindings));
        try testing.expectEqual(if (matches) Dismissal.consumed else .unhandled, dismissal(stroke, true, &bindings));
    }
}

const TestPanel = struct {
    visible: bool = false,
    before: Control = .none,
    after: Control = .none,
    url: ?Id = null,
    trace: [12]u8 = undefined,
    len: usize = 0,

    fn record(self: *@This(), event: u8) void {
        self.trace[self.len] = event;
        self.len += 1;
    }

    fn control(self: *@This()) Control {
        return self.before;
    }
    fn isVisible(self: *@This()) bool {
        return self.visible;
    }
    fn matches(self: *@This(), url: Id) bool {
        return self.url == url;
    }
    fn assign(self: *@This(), url: ?Id) void {
        self.url = url;
        self.record(if (url != null) '+' else '-');
    }
    fn updateController(self: *@This()) void {
        self.record('u');
    }
    fn orderFront(self: *@This()) void {
        self.before = self.after;
        self.record('f');
    }
    fn reload(self: *@This()) void {
        self.record('r');
    }
    fn detach(self: *@This()) void {
        self.record('d');
    }
    fn close(self: *@This()) void {
        self.record('c');
    }
};

test "Quick Look toggles the same URL, handles controller races and closes only its own panel" {
    var owner: u8 = 0;
    var url: u8 = 0;
    const keys = try Shortcuts.init(testing.allocator, &owner, &.{});
    defer keys.release();
    defer Shortcuts.remove(&owner);
    for ([_]struct { panel: TestPanel, trace: []const u8 }{
        .{ .panel = .{ .visible = true, .before = .ours, .url = &url }, .trace = "c" },
        .{ .panel = .{ .visible = true, .before = .other }, .trace = "+u-" },
        .{ .panel = .{ .visible = true, .before = .ours, .after = .none }, .trace = "+uf-" },
        .{ .panel = .{ .after = .none }, .trace = "+uf-c" },
        .{ .panel = .{ .after = .other }, .trace = "+uf-" },
        .{ .panel = .{ .after = .ours }, .trace = "+ufr" },
        .{ .panel = .{ .visible = true, .before = .ours, .after = .ours }, .trace = "+ufr" },
    }) |case| {
        var panel = case.panel;
        present(&panel, &url, keys);
        try testing.expectEqualStrings(case.trace, panel.trace[0..panel.len]);
        if (std.mem.endsWith(u8, case.trace, "r")) {
            try testing.expect(active == keys and panel.url == @as(Id, &url));
        } else if (!std.mem.eql(u8, case.trace, "c")) try testing.expect(panel.url == null);
    }
    for ([_]Control{ .ours, .other, .none }) |control| {
        var panel = TestPanel{ .before = control };
        closeOwnedPanel(&panel);
        try testing.expectEqualStrings(if (control == .ours) "dcu" else "", panel.trace[0..panel.len]);
    }
}

fn snapshotLifetimes(a: Allocator) !void {
    var first: u8 = 0;
    var second: u8 = 0;
    var key = try Binding.fromKeystroke(a, .{ .key = "space", .key_char = " " });
    defer key.deinit(a);
    const original = try Shortcuts.init(a, &first, &.{ key, key });
    defer original.release();
    defer Shortcuts.remove(&first);
    original.install();
    const snapshot = original.retain();
    defer snapshot.release();
    const replacement = try Shortcuts.init(a, &second, &.{key});
    defer replacement.release();
    defer Shortcuts.remove(&second);
    replacement.install();
    Shortcuts.remove(&first);
    try testing.expect(active == replacement);
    try testing.expectEqualStrings("space", snapshot.values[1].inner.key);
    Shortcuts.remove(&second);
    try testing.expect(active == null);
}

test "Quick Look snapshots survive reentrant replacement and partial clone failure" {
    try testing.checkAllAllocationFailures(testing.allocator, snapshotLifetimes, .{});
}
