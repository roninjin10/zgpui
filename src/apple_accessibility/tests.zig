//! Synthetic NSView and NSAccessibilityElement integration tests for the
//! Apache-2.0 Zig rewrite of crates/gpui_platform_macos/src/window.rs.
const std = @import("std");
const t = std.testing;
const a = @import("../a11y.zig");
const api = @import("../apple_accessibility.zig");
const ns = @import("native.zig");
const objc = ns.objc;
const send = ns.send;
const Id = ns.Id;
const Range = ns.Range;
const Rect = ns.Rect;
const Point = ns.Point;
const gpa = t.allocator;
const Adapter = api.Adapter;

fn newView() Id {
    const alloc = send(Id, objc.class("NSView"), "alloc", .{});
    return send(Id, alloc, "initWithFrame:", .{Rect{ .origin = .{ .x = 30, .y = 40 }, .size = .{ .width = 320, .height = 200 } }});
}

fn at(array: Id, i: usize) Id {
    return send(Id, array, "objectAtIndex:", .{i});
}

fn child(element: Id, i: usize) Id {
    return at(send(Id, element, "accessibilityChildren", .{}), i);
}

fn count(array: Id) usize {
    return send(usize, array, "count", .{});
}

fn expectString(want: []const u8, object: ?Id) !void {
    try t.expectEqualStrings(want, objc.utf8(object orelse return error.MissingString) orelse return error.InvalidString);
}

fn allowed(object: Id, name: [:0]const u8) bool {
    return objc.flag(object, "isAccessibilitySelectorAllowed:", .{ns.sel_registerName(name)});
}

const Fixture = struct {
    pool: objc.Pool,
    view: Id,
    ui: a.A11y,
    adapter: Adapter,

    fn init() !Fixture {
        const pool = objc.Pool.init();
        errdefer pool.deinit();
        const view = newView();
        errdefer objc.release(view);
        var ui = try a.A11y.init(gpa, t.io, .{ .window_title = "Synthetic" });
        errdefer ui.deinit();
        var callbacks = ui.callbacks(null).?;
        defer callbacks.deinit();
        const adapter = try Adapter.init(gpa, view, callbacks, .silent);
        _ = child(view, 0);
        return .{ .pool = pool, .view = view, .ui = ui, .adapter = adapter };
    }

    fn deinit(self: *Fixture) void {
        self.adapter.deinit();
        self.ui.deinit();
        objc.release(self.view);
        self.pool.deinit();
    }

    fn publish(self: Fixture, builder: *a.A11yNodeBuilder) !Id {
        var frame = try builder.finalize();
        defer frame.deinit();
        var events = (try self.adapter.updateIfActive(frame)).?;
        events.raise();
        return child(self.view, 0);
    }
};

const Observer = struct {
    view: Id,
    wake_count: usize = 0,
    posted: usize = 0,
    destroyed: usize = 0,
    bad: bool = false,

    fn record(context: ?*anyopaque, event: api.Event) void {
        const self: *Observer = @ptrCast(@alignCast(context.?));
        self.posted += 1;
        const alive = objc.flag(event.element, "isAccessibilityElement", .{});
        if (event.kind == .destroyed) self.destroyed += 1;
        if (alive == (event.kind == .destroyed)) self.bad = true;
    }

    fn wake(context: ?*anyopaque) void {
        const self: *Observer = @ptrCast(@alignCast(context.?));
        self.wake_count += 1;
        if (self.wake_count == 1 and send(?Id, self.view, "accessibilityChildren", .{}) == null) self.bad = true;
    }
};

fn buttonFrame(label: ?[]const u8) !a.TreeUpdate {
    var b = a.A11yNodeBuilder.init(gpa);
    defer b.deinit();
    try b.beginFrame("Title", .{ .x1 = 320, .y1 = 200 });
    if (label) |text| {
        var n: a.Node = .{ .role = .button, .label = text, .bounds = .{ .x0 = 10, .y0 = 20, .x1 = 100, .y1 = 60 } };
        n.addAction(.click);
        n.addAction(.focus);
        _ = try b.push(9, .init(.generic_container));
        _ = try b.pushLeaf(2, n);
        try b.pop();
        try b.setFocus(2);
    }
    return b.finalize();
}

test "native lazy activation, registration, host focus, geometry and identity through detach" {
    const pool = objc.Pool.init();
    defer pool.deinit();
    const view = newView();
    defer objc.release(view);
    const base = ns.object_getClass(view);
    const original_super = send(?Id, view, "superclass", .{});
    var ui = try a.A11y.init(gpa, t.io, .{ .window_title = "Start" });
    defer ui.deinit();
    var observer = Observer{ .view = view };
    var callbacks = ui.callbacks(.{ .context = &observer, .call = Observer.wake }).?;
    defer callbacks.deinit();
    var first = try buttonFrame("Open");
    defer first.deinit();
    var adapter = try Adapter.init(gpa, view, callbacks, .{ .observer = .{ .context = &observer, .call = Observer.record } });
    var attached = true;
    defer if (attached) adapter.deinit();
    const subclass = ns.object_getClass(view);
    try t.expect(subclass != base);
    try t.expectEqual(original_super, send(?Id, view, "superclass", .{}));
    try t.expectError(error.AlreadyAttached, Adapter.init(gpa, view, callbacks, .silent));
    try t.expectError(error.NotWindow, Adapter.forWindow(gpa, view, callbacks, .silent));
    try t.expect(!adapter.isActive());
    try t.expect(try adapter.updateIfActive(first) == null);
    try t.expect(try adapter.updateViewFocusState(true) == null);
    const root = child(view, 0);
    try t.expect(adapter.isActive());
    try t.expectEqual(1, observer.wake_count);
    try t.expect(objc.flag(root, "isKindOfClass:", .{objc.class("NSAccessibilityElement")}));
    try expectString("AXGroup", send(?Id, root, "accessibilityRole", .{}));
    try t.expect(send(?Id, root, "accessibilityTitle", .{}) == null);
    try t.expect(send(?Id, view, "accessibilityFocusedUIElement", .{}) == null);
    try t.expectEqual(send(Rect, view, "frame", .{}), send(Rect, root, "accessibilityFrame", .{}));
    var added = (try adapter.updateIfActive(first)).?;
    try t.expectEqual(0, observer.posted);
    try t.expectEqual(api.Notification.focus_changed, added.items()[added.items().len - 1].kind);
    added.raise();
    try t.expectEqual(root, child(view, 0));
    const button = objc.retain(child(root, 0));
    defer objc.release(button);
    try t.expectEqual(root, send(?Id, button, "accessibilityParent", .{}).?);
    try expectString("Open", send(?Id, button, "accessibilityTitle", .{}));
    try t.expectEqual(button, send(?Id, view, "accessibilityFocusedUIElement", .{}).?);
    try t.expect(objc.flag(button, "isAccessibilityFocused", .{}));
    try t.expectEqual(Rect{ .origin = .{ .x = 40, .y = 180 }, .size = .{ .width = 90, .height = 40 } }, send(Rect, button, "accessibilityFrame", .{}));
    try t.expectEqual(button, send(Id, view, "accessibilityHitTest:", .{Point{ .x = 40, .y = 220 }}));
    try t.expectEqual(root, send(Id, view, "accessibilityHitTest:", .{Point{ .x = 130, .y = 220 }}));
    try t.expectEqual(root, send(Id, view, "accessibilityHitTest:", .{Point{ .x = -500, .y = 0 }}));
    var lost = (try adapter.updateViewFocusState(false)).?;
    lost.raise();
    try t.expect(send(?Id, view, "accessibilityFocusedUIElement", .{}) == null);
    try t.expect(!objc.flag(button, "isAccessibilityFocused", .{}));
    try t.expect(try adapter.updateViewFocusState(false) == null);
    var gained = (try adapter.updateViewFocusState(true)).?;
    try t.expectEqual(1, gained.items().len);
    gained.raise();
    var changed = try buttonFrame("Changed");
    defer changed.deinit();
    var title = (try adapter.updateIfActive(changed)).?;
    try t.expectEqual(1, title.items().len);
    try t.expectEqual(api.Notification.title_changed, title.items()[0].kind);
    title.raise();
    try t.expectEqual(button, child(root, 0));
    try expectString("Changed", send(?Id, button, "accessibilityTitle", .{}));
    try t.expect(objc.flag(button, "accessibilityPerformPress", .{}));
    try t.expectEqual(2, observer.wake_count);
    var empty = try buttonFrame(null);
    defer empty.deinit();
    var removed = (try adapter.updateIfActive(empty)).?;
    try t.expect(!objc.flag(button, "isAccessibilityElement", .{}));
    try t.expect(!objc.flag(button, "accessibilityPerformPress", .{}));
    try t.expect(send(?Id, button, "accessibilityTitle", .{}) == null);
    try t.expectEqual(Rect{}, send(Rect, button, "accessibilityFrame", .{}));
    var again = (try adapter.updateIfActive(first)).?;
    const replacement = child(root, 0);
    try t.expect(replacement != button);
    try t.expect(!allowed(button, "accessibilityPerformPress"));
    removed.raise();
    again.raise();
    try t.expectEqual(1, observer.destroyed);
    adapter.deinit();
    attached = false;
    try t.expectEqual(3, observer.destroyed);
    try t.expect(!observer.bad);
    try t.expectEqual(base, ns.object_getClass(view));
    try t.expect(!objc.flag(replacement, "isAccessibilityElement", .{}));
    try t.expect(!objc.flag(root, "isAccessibilityElement", .{}));
    ui.syncActiveFlag();
    try t.expect(!ui.isActive());
    var second = try Adapter.init(gpa, view, callbacks, .silent);
    defer second.deinit();
    try t.expectEqual(subclass, ns.object_getClass(view));
    try t.expect(child(view, 0) != root);
}

fn editor(b: *a.A11yNodeBuilder, changed: bool) !void {
    try b.beginFrame(null, .{ .x1 = 320, .y1 = 200 });
    var doc = a.Node.init(.multiline_text_input);
    doc.placeholder = "type here";
    doc.text_selection = .{ .anchor = .{ .node = 13, .character_index = if (changed) 50 else 1 }, .focus = .{ .node = 11, .character_index = 1 } };
    doc.addAction(.set_text_selection);
    doc.addAction(.replace_selected_text);
    doc.addAction(.set_value);
    _ = try b.push(10, doc);
    var r1 = try a.Node.textRun(if (changed) "B🐈" else "A🐈", .{
        .character_lengths = &.{ 1, 4 },
        .character_positions = &.{ 0, 10 },
        .character_widths = &.{ 10, 20 },
        .text_direction = .left_to_right,
        .next_on_line = 12,
    });
    r1.bounds = .{ .x1 = 30, .y1 = 20 };
    _ = try b.pushLeaf(11, r1);
    var r2 = try a.Node.textRun(if (changed) "f\u{301}\r\n" else "e\u{301}\r\n", .{
        .character_lengths = &.{ 3, 2 },
        .character_positions = &.{ 0, 10 },
        .character_widths = &.{ 10, 0 },
        .text_direction = .left_to_right,
        .previous_on_line = 11,
    });
    r2.bounds = .{ .x0 = 30, .x1 = 40, .y1 = 20 };
    _ = try b.pushLeaf(12, r2);
    var r3 = try a.Node.textRun("אב", .{
        .character_lengths = &.{ 2, 2 },
        .character_positions = &.{ 0, 10 },
        .character_widths = &.{ 10, 10 },
        .text_direction = .right_to_left,
    });
    r3.bounds = .{ .y0 = 20, .x1 = 20, .y1 = 40 };
    _ = try b.pushLeaf(13, r3);
    try b.pop();
}

test "native editor handles UTF-16, clusters, reversed selection, geometry, attributed strings and edits" {
    var f = try Fixture.init();
    defer f.deinit();
    var b = a.A11yNodeBuilder.init(gpa);
    defer b.deinit();
    try editor(&b, false);
    const root = try f.publish(&b);
    const field = child(root, 0);
    try t.expectEqual(0, count(send(Id, field, "accessibilityChildren", .{})));
    try expectString("AXTextArea", send(?Id, field, "accessibilityRole", .{}));
    try t.expect(send(?Id, field, "accessibilityPlaceholderValue", .{}) == null);
    try t.expectEqual(9, send(isize, field, "accessibilityNumberOfCharacters", .{}));
    try t.expectEqual(Range{ .location = 1, .length = 7 }, send(Range, field, "accessibilitySelectedTextRange", .{}));
    try expectString("🐈e\u{301}\r\nא", send(?Id, field, "accessibilitySelectedText", .{}));
    try t.expectEqual(0, send(isize, field, "accessibilityInsertionPointLineNumber", .{}));
    try t.expectEqual(Range{ .length = 7 }, send(Range, field, "accessibilityRangeForLine:", .{@as(isize, 0)}));
    try t.expectEqual(Range{ .location = 7, .length = 2 }, send(Range, field, "accessibilityRangeForLine:", .{@as(isize, 1)}));
    for ([_]isize{ -1, 2, 1000 }) |line| try t.expectEqual(Range{}, send(Range, field, "accessibilityRangeForLine:", .{line}));
    for ([_]isize{ 1, 3, 5 }) |start| {
        try t.expectEqual(Range{ .location = @intCast(start), .length = 2 }, send(Range, field, "accessibilityRangeForIndex:", .{start + 1}));
    }
    try t.expectEqual(1, send(isize, field, "accessibilityLineForIndex:", .{@as(isize, 9)}));
    try t.expectEqual(Range{ .location = 9 }, send(Range, field, "accessibilityRangeForIndex:", .{@as(isize, 9)}));
    try t.expectEqual(Range{ .length = 9 }, send(Range, field, "accessibilityStyleRangeForIndex:", .{@as(isize, 3)}));
    try expectString("🐈", send(?Id, field, "accessibilityStringForRange:", .{Range{ .location = 2, .length = 1 }}));
    const attr = send(Id, field, "accessibilityAttributedStringForRange:", .{Range{ .location = 3, .length = 4 }});
    try expectString("e\u{301}\r\n", send(?Id, attr, "string", .{}));
    try t.expectEqual(Range{ .location = 7, .length = 1 }, send(Range, field, "accessibilityRangeForPosition:", .{Point{ .x = 46, .y = 210 }}));
    try t.expectEqual(Rect{ .origin = .{ .x = 40, .y = 200 }, .size = .{ .width = 10, .height = 20 } }, send(Rect, field, "accessibilityFrameForRange:", .{Range{ .location = 7, .length = 1 }}));
    try t.expectEqual(Rect{ .origin = .{ .x = 40, .y = 200 }, .size = .{ .width = 30, .height = 40 } }, send(Rect, field, "accessibilityFrameForRange:", .{Range{ .location = 1, .length = 7 }}));
    try t.expectEqual(Rect{ .origin = .{ .x = 30, .y = 200 }, .size = .{ .height = 20 } }, send(Rect, field, "accessibilityFrameForRange:", .{Range{ .location = 9 }}));
    const invalid = Range{ .location = std.math.maxInt(usize), .length = 1 };
    try t.expect(send(?Id, field, "accessibilityStringForRange:", .{invalid}) == null);
    try t.expectEqual(Rect{}, send(Rect, field, "accessibilityFrameForRange:", .{invalid}));
    send(void, field, "setAccessibilitySelectedTextRange:", .{invalid});
    send(void, field, "setAccessibilitySelectedTextRange:", .{Range{ .location = 2, .length = 5 }});
    {
        const pool = objc.Pool.init();
        defer pool.deinit();
        send(void, field, "setAccessibilitySelectedText:", .{try objc.string("猫")});
        send(void, field, "setAccessibilityValue:", .{try objc.string("a\x00b")});
    }
    var queue = f.ui.adapter.?.take();
    defer {
        for (queue.items) |*event| event.deinit(gpa);
        queue.deinit(gpa);
    }
    try t.expectEqual(4, queue.items.len);
    try t.expect(queue.items[0] == .activation);
    try t.expectEqual(a.Action.set_text_selection, queue.items[1].action.action);
    try t.expectEqual(a.TextSelection{ .anchor = .{ .node = 11, .character_index = 1 }, .focus = .{ .node = 13, .character_index = 0 } }, queue.items[1].action.data.?.set_text_selection);
    try t.expectEqual(a.Action.replace_selected_text, queue.items[2].action.action);
    try t.expectEqualStrings("猫", queue.items[2].action.data.?.value);
    try t.expectEqualStrings("a\x00b", queue.items[3].action.data.?.value);
    try editor(&b, true);
    var update = try b.finalize();
    defer update.deinit();
    var changes = (try f.adapter.updateIfActive(update)).?;
    defer changes.deinit();
    try t.expectEqual(2, changes.items().len);
    try t.expectEqual(api.Notification.value_changed, changes.items()[0].kind);
    try t.expectEqual(api.Notification.selected_text_changed, changes.items()[1].kind);
    try t.expectEqual(Range{ .location = 1, .length = 8 }, send(Range, field, "accessibilitySelectedTextRange", .{}));
}

test "native role state and action selectors gate dispatch, preserve data and flatten navigation" {
    var f = try Fixture.init();
    defer f.deinit();
    var b = a.A11yNodeBuilder.init(gpa);
    defer b.deinit();
    try b.beginFrame(null, .{});
    var n = a.Node{ .role = .slider, .numeric_value = 3.5, .min_numeric_value = 1, .max_numeric_value = 5, .numeric_value_step = 0.25, .orientation = .horizontal, .description = "Volume", .author_id = "audio", .keyboard_shortcut = "cmd-v" };
    for ([_]a.Action{ .focus, .blur, .show_context_menu, .increment, .decrement, .set_value, .scroll_into_view, .scroll_down }) |action| n.addAction(action);
    _ = try b.pushLeaf(1, n);
    n.disabled = true;
    _ = try b.pushLeaf(2, n);
    _ = try b.push(3, .{ .role = .list_box, .row_count = 2 });
    var option = a.Node{ .role = .list_box_option, .selected = true, .expanded = false, .position_in_set = 0, .size_of_set = 2, .level = 2 };
    option.label = "First";
    option.addAction(.expand);
    option.addAction(.click);
    _ = try b.pushLeaf(4, option);
    option.selected = false;
    option.label = "Second";
    _ = try b.pushLeaf(5, option);
    try b.pop();
    _ = try b.push(6, .init(.tab_list));
    _ = try b.pushLeaf(7, .{ .role = .tab, .selected = true });
    try b.pop();
    _ = try b.push(8, .{ .role = .button, .toggled = .mixed });
    _ = try b.push(9, .init(.generic_container));
    _ = try b.pushLeaf(10, .text("Save"));
    _ = try b.pushLeaf(11, .{ .role = .image, .label = "File" });
    try b.pop();
    try b.pop();
    _ = try b.pushLeaf(12, .{ .role = .application });
    var update = try b.finalize();
    defer update.deinit();
    update.tree_id = @fromBackingInt(@intCast(77));
    var pending = (try f.adapter.updateIfActive(update)).?;
    pending.raise();
    const root = child(f.view, 0);
    const slider = child(root, 0);
    const disabled = child(root, 1);
    try expectString("AXSlider", send(?Id, slider, "accessibilityRole", .{}));
    try expectString("Volume", send(?Id, slider, "accessibilityHelp", .{}));
    try expectString("audio", send(?Id, slider, "accessibilityIdentifier", .{}));
    try t.expectEqual(2, send(isize, slider, "accessibilityOrientation", .{}));
    try t.expectEqual(3.5, send(f64, send(Id, slider, "accessibilityValue", .{}), "doubleValue", .{}));
    try t.expectEqual(1, send(f64, send(Id, slider, "accessibilityMinValue", .{}), "doubleValue", .{}));
    try t.expectEqual(5, send(f64, send(Id, slider, "accessibilityMaxValue", .{}), "doubleValue", .{}));
    try expectString("cmd-v", send(?Id, slider, "accessibilityAttributeValue:", .{try objc.string("AXKeyShortcuts")}));
    try t.expect(!allowed(slider, "accessibilityPerformPress"));
    try t.expect(!allowed(slider, "setAccessibilityTitle:"));
    try t.expect(!allowed(disabled, "accessibilityPerformIncrement"));
    try t.expect(!objc.flag(disabled, "isAccessibilityEnabled", .{}));
    try t.expect(!objc.flag(disabled, "accessibilityPerformIncrement", .{}));
    try t.expect(allowed(slider, "accessibilityPerformIncrement"));
    send(void, slider, "setAccessibilityFocused:", .{objc.fromBool(true)});
    send(void, slider, "setAccessibilityFocused:", .{objc.fromBool(false)});
    try t.expect(objc.flag(slider, "accessibilityPerformIncrement", .{}));
    try t.expect(objc.flag(slider, "accessibilityPerformDecrement", .{}));
    try t.expect(objc.flag(slider, "accessibilityPerformShowMenu", .{}));
    send(void, slider, "setAccessibilityValue:", .{ns.number(4.25)});
    send(void, slider, "setAccessibilityValue:", .{root});
    const names = send(Id, slider, "accessibilityActionNames", .{});
    try t.expectEqual(2, count(names));
    send(void, slider, "accessibilityPerformAction:", .{at(names, 0)});
    send(void, slider, "accessibilityPerformAction:", .{at(names, 1)});
    send(void, slider, "accessibilityPerformAction:", .{try objc.string("AXUnknown")});
    const list = child(root, 2);
    try t.expectEqual(1, send(isize, list, "accessibilityOrientation", .{}));
    try t.expectEqual(2, count(send(Id, list, "accessibilityRows", .{})));
    const rows = send(Id, list, "accessibilitySelectedRows", .{});
    try t.expectEqual(1, count(rows));
    const row = at(rows, 0);
    try t.expect(objc.flag(row, "isAccessibilitySelected", .{}));
    try t.expect(send(?Id, row, "accessibilityTitle", .{}) == null);
    try expectString("First", send(?Id, row, "accessibilityLabel", .{}));
    try expectString("First", send(?Id, row, "accessibilityValue", .{}));
    try t.expectEqual(1, send(isize, row, "accessibilityDisclosureLevel", .{}));
    try t.expect(objc.flag(row, "accessibilityPerformPick", .{}));
    send(void, row, "setAccessibilitySelected:", .{objc.fromBool(true)});
    send(void, row, "setAccessibilitySelected:", .{objc.fromBool(false)});
    send(void, row, "setAccessibilityExpanded:", .{objc.fromBool(true)});
    const tabs = child(root, 3);
    const tab = at(send(Id, tabs, "accessibilityTabs", .{}), 0);
    try t.expect(!allowed(tab, "isAccessibilitySelected"));
    try t.expect(objc.flag(send(Id, tab, "accessibilityValue", .{}), "boolValue", .{}));
    const toggle = child(root, 4);
    try expectString("AXWebApplication", send(?Id, child(root, 5), "accessibilitySubrole", .{}));
    try expectString("AXCheckBox", send(?Id, toggle, "accessibilityRole", .{}));
    try expectString("Save File", send(?Id, toggle, "accessibilityTitle", .{}));
    try expectString("Save File", send(?Id, toggle, "accessibilityLabel", .{}));
    try expectString("Save", send(?Id, child(toggle, 0), "accessibilityLabel", .{}));
    try t.expectEqual(2, count(send(Id, toggle, "accessibilityChildrenInNavigationOrder", .{})));
    try t.expectEqual(toggle, send(Id, child(toggle, 1), "accessibilityParent", .{}));
    var queue = f.ui.adapter.?.take();
    defer {
        for (queue.items) |*event| event.deinit(gpa);
        queue.deinit(gpa);
    }
    const expected = [_]a.Action{ .focus, .blur, .increment, .decrement, .show_context_menu, .set_value, .scroll_into_view, .scroll_down, .click, .click, .expand };
    try t.expectEqual(expected.len + 1, queue.items.len);
    for (queue.items[1..], expected, 0..) |event, action, i| {
        try t.expectEqual(action, event.action.action);
        try t.expectEqual(@as(a.TreeId, @fromBackingInt(@intCast(77))), event.action.target_tree);
        try t.expectEqual(@as(a.NodeId, if (i < 8) 1 else 4), event.action.target_node);
    }
    try t.expectEqual(4.25, queue.items[6].action.data.?.numeric_value);
    try t.expectEqual(a.ScrollUnit.page, queue.items[8].action.data.?.scroll_unit);
}

const Reader = struct {
    object: Id,
    start: std.atomic.Value(bool) = .init(false),
    ready: std.atomic.Value(usize) = .init(0),
    bad: std.atomic.Value(bool) = .init(false),

    fn run(self: *Reader) void {
        const pool = objc.Pool.init();
        defer pool.deinit();
        _ = self.ready.fetchAdd(1, .release);
        while (!self.start.load(.acquire)) std.atomic.spinLoopHint();
        for (0..250) |_| {
            const title = send(?Id, self.object, "accessibilityTitle", .{}) orelse {
                self.bad.store(true, .release);
                return;
            };
            const bytes = objc.utf8(title) orelse "";
            const rect = send(Rect, self.object, "accessibilityFrame", .{});
            if ((!std.mem.eql(u8, bytes, "one") and !std.mem.eql(u8, bytes, "two")) or
                rect.size.width != 90 or !objc.flag(self.object, "accessibilityPerformPress", .{}))
                self.bad.store(true, .release);
        }
    }
};

test "native concurrent selectors observe complete snapshots and actions survive stable repaints" {
    var f = try Fixture.init();
    defer f.deinit();
    var one = try buttonFrame("one");
    defer one.deinit();
    var two = try buttonFrame("two");
    defer two.deinit();
    var batch = (try f.adapter.updateIfActive(one)).?;
    batch.raise();
    var worker = Reader{ .object = child(child(f.view, 0), 0) };
    {
        var threads: [3]std.Thread = undefined;
        var started: usize = 0;
        defer {
            worker.start.store(true, .release);
            for (threads[0..started]) |thread| thread.join();
        }
        for (&threads) |*thread| {
            thread.* = try .spawn(.{}, Reader.run, .{&worker});
            started += 1;
        }
        while (worker.ready.load(.acquire) != threads.len) std.atomic.spinLoopHint();
        worker.start.store(true, .release);
        for (0..80) |i| {
            var changes = (try f.adapter.updateIfActive(if (i % 2 == 0) two else one)).?;
            changes.raise();
        }
    }
    try t.expect(!worker.bad.load(.acquire));
    var queue = f.ui.adapter.?.take();
    defer {
        for (queue.items) |*event| event.deinit(gpa);
        queue.deinit(gpa);
    }
    try t.expectEqual(751, queue.items.len);
    for (queue.items[1..]) |event| {
        try t.expectEqual(a.Action.click, event.action.action);
        try t.expectEqual(2, event.action.target_node);
    }
}

fn failAtEveryAllocation(allocator: std.mem.Allocator, view: Id, cb: a.A11yCallbacks, old: a.TreeUpdate, next: a.TreeUpdate) !void {
    const pool = objc.Pool.init();
    defer pool.deinit();
    var adapter = try Adapter.init(allocator, view, cb, .silent);
    defer adapter.deinit();
    const root = child(view, 0);
    var initial = (try adapter.updateIfActive(old)).?;
    initial.raise();
    const original = child(root, 0);
    var changed = (adapter.updateIfActive(next) catch |err| {
        try t.expectEqual(original, child(root, 0));
        try expectString("prior", send(?Id, original, "accessibilityTitle", .{}));
        return err;
    }).?;
    changed.raise();
    var focus = (try adapter.updateViewFocusState(true)).?;
    focus.raise();
}

test "native allocation failures unwind view ownership, snapshot construction and queued events" {
    const pool = objc.Pool.init();
    defer pool.deinit();
    const view = newView();
    defer objc.release(view);
    const base = ns.object_getClass(view);
    var ui = try a.A11y.init(gpa, t.io, .{});
    defer ui.deinit();
    var cb = ui.callbacks(null).?;
    defer cb.deinit();
    var old = try buttonFrame("prior");
    defer old.deinit();
    var b = a.A11yNodeBuilder.init(gpa);
    defer b.deinit();
    try editor(&b, false);
    var next = try b.finalize();
    defer next.deinit();
    try t.checkAllAllocationFailures(gpa, failAtEveryAllocation, .{ view, cb, old, next });
    try t.expectEqual(base, ns.object_getClass(view));
}

test "native rejected frame and closed callback queue preserve reader safety" {
    const pool = objc.Pool.init();
    defer pool.deinit();
    const view = newView();
    defer objc.release(view);
    var ui = try a.A11y.init(gpa, t.io, .{});
    var live = true;
    defer if (live) ui.deinit();
    var cb = ui.callbacks(null).?;
    defer cb.deinit();
    var adapter = try Adapter.init(gpa, view, cb, .silent);
    defer adapter.deinit();
    const root = child(view, 0);
    var valid = try buttonFrame("v");
    defer valid.deinit();
    var first = (try adapter.updateIfActive(valid)).?;
    first.raise();
    const button = child(root, 0);
    var b = a.A11yNodeBuilder.init(gpa);
    defer b.deinit();
    try b.beginFrame(null, .{});
    _ = try b.pushLeaf(7, .{ .role = .button, .children = &.{0} });
    var invalid = try b.finalize();
    defer invalid.deinit();
    try t.expectError(error.RepeatedChild, adapter.updateIfActive(invalid));
    invalid.tree.root = 9999;
    try t.expectError(error.MissingRoot, adapter.updateIfActive(invalid));
    invalid.tree.root = 0;
    invalid.focus = 9999;
    try t.expectError(error.MissingFocus, adapter.updateIfActive(invalid));
    try t.expectEqual(button, child(root, 0));
    ui.deinit();
    live = false;
    try t.expect(!objc.flag(button, "accessibilityPerformPress", .{}));
    try expectString("v", send(?Id, button, "accessibilityTitle", .{}));
    const other = newView();
    defer objc.release(other);
    var detached = try Adapter.init(gpa, other, cb, .silent);
    defer detached.deinit();
    try t.expect(send(?Id, other, "accessibilityChildren", .{}) == null and !detached.isActive());
}

test "native randomized hit tests match last painted child with half-open bounds" {
    var f = try Fixture.init();
    defer f.deinit();
    var random = std.Random.DefaultPrng.init(0x8033604e);
    const rng = random.random();
    var b = a.A11yNodeBuilder.init(gpa);
    defer b.deinit();
    try b.beginFrame(null, .{ .x1 = 320, .y1 = 200 });
    var boxes: [60]a.Rect = undefined;
    for (&boxes, 1..) |*r, i| {
        const x: f64 = @floatFromInt(rng.intRangeLessThan(u16, 0, 300));
        const y: f64 = @floatFromInt(rng.intRangeLessThan(u16, 0, 180));
        r.* = .{ .x0 = x, .y0 = y, .x1 = x + 40, .y1 = y + 20 };
        _ = try b.pushLeaf(i, .{ .role = .button, .bounds = r.* });
    }
    const root = try f.publish(&b);
    const children = send(Id, root, "accessibilityChildren", .{});
    for (0..1000) |_| {
        const x: f64 = @floatFromInt(rng.intRangeLessThan(u16, 0, 330));
        const y: f64 = @floatFromInt(rng.intRangeLessThan(u16, 0, 200));
        var expected = root;
        for (boxes, 0..) |r, i| {
            if (x >= r.x0 and y >= r.y0 and x < r.x1 and y < r.y1) expected = at(children, i);
        }
        try t.expectEqual(expected, send(Id, f.view, "accessibilityHitTest:", .{Point{ .x = x + 30, .y = 240 - y }}));
    }
}

test "native every portable role resolves, with protected fields and empty runs" {
    var f = try Fixture.init();
    defer f.deinit();
    var b = a.A11yNodeBuilder.init(gpa);
    defer b.deinit();
    try b.beginFrame(null, .{});
    const roles = std.enums.values(a.Role);
    for (roles, 1..) |r, id| {
        if (r == .text_run or r == .generic_container) continue;
        _ = try b.pushLeaf(id, .init(r));
    }
    const root = try f.publish(&b);
    const nodes = send(Id, root, "accessibilityChildren", .{});
    try t.expectEqual(roles.len - 2, count(nodes));
    for (0..count(nodes)) |i| {
        const elem = at(nodes, i);
        try t.expect(objc.flag(elem, "isAccessibilityElement", .{}));
        try t.expect(objc.flag(send(Id, elem, "accessibilityRole", .{}), "isKindOfClass:", .{objc.class("NSString")}));
        try t.expect(objc.flag(send(Id, elem, "accessibilitySubrole", .{}), "isKindOfClass:", .{objc.class("NSString")}));
    }
    try b.beginFrame(null, .{});
    _ = try b.push(2001, .init(.document));
    _ = try b.push(2002, .{ .role = .password_input, .value = "xyz", .text_selection = .{
        .anchor = .{ .node = 2003, .character_index = 0 },
        .focus = .{ .node = 2003, .character_index = 3 },
    } });
    _ = try b.pushLeaf(2003, try a.Node.textRun("xyz", .{ .character_lengths = &.{ 1, 1, 1 } }));
    try b.pop();
    try b.pop();
    _ = try b.push(2004, .{ .role = .search_input, .placeholder = "Find", .text_selection = .{
        .anchor = .{ .node = 2005, .character_index = 999 },
        .focus = .{ .node = 2005, .character_index = 0 },
    } });
    _ = try b.pushLeaf(2005, try a.Node.textRun("", .{ .character_lengths = &.{} }));
    try b.pop();
    _ = try f.publish(&b);
    const doc = child(root, 0);
    const secure = child(doc, 0);
    try t.expect(send(?Id, doc, "accessibilityValue", .{}) == null);
    try t.expect(!allowed(doc, "accessibilityStringForRange:"));
    try t.expect(objc.flag(secure, "isAccessibilityProtectedContent", .{}));
    try expectString("AXSecureTextField", send(?Id, secure, "accessibilitySubrole", .{}));
    try t.expect(send(?Id, secure, "accessibilityValue", .{}) == null);
    try t.expect(send(?Id, secure, "accessibilitySelectedText", .{}) == null);
    try t.expect(send(?Id, secure, "accessibilityStringForRange:", .{Range{ .length = 3 }}) == null);
    const search = child(root, 1);
    try expectString("Find", send(?Id, search, "accessibilityPlaceholderValue", .{}));
    try expectString("", send(?Id, search, "accessibilityValue", .{}));
    try expectString("", send(?Id, search, "accessibilitySelectedText", .{}));
    try t.expectEqual(Rect{}, send(Rect, search, "accessibilityFrameForRange:", .{Range{}}));
}

fn rowsFrame(b: *a.A11yNodeBuilder, changed: bool) !a.TreeUpdate {
    try b.beginFrame(null, .{});
    _ = try b.push(1, .init(.list_box));
    _ = try b.pushLeaf(2, .{ .role = .list_box_option, .selected = changed });
    _ = try b.pushLeaf(3, .{ .role = .list_box_option, .selected = !changed });
    try b.pop();
    _ = try b.pushLeaf(4, .{ .role = .check_box, .toggled = if (changed) .true else .false });
    _ = try b.pushLeaf(5, .{ .role = .radio_button, .toggled = if (changed) .false else .true });
    try b.setFocus(4);
    return b.finalize();
}

test "native notifications coalesce selection and report the focused toggle last" {
    var f = try Fixture.init();
    defer f.deinit();
    var b = a.A11yNodeBuilder.init(gpa);
    defer b.deinit();
    var first = try rowsFrame(&b, false);
    defer first.deinit();
    var second = try rowsFrame(&b, true);
    defer second.deinit();
    var focus = (try f.adapter.updateViewFocusState(true)).?;
    focus.raise();
    var initial = (try f.adapter.updateIfActive(first)).?;
    initial.raise();
    var changes = (try f.adapter.updateIfActive(second)).?;
    defer changes.deinit();
    try t.expectEqual(3, changes.items().len);
    try t.expectEqual(5, changes.items()[0].id);
    try t.expectEqual(api.Notification.value_changed, changes.items()[0].kind);
    try t.expectEqual(1, changes.items()[1].id);
    try t.expectEqual(api.Notification.selected_rows_changed, changes.items()[1].kind);
    try t.expectEqual(4, changes.items()[2].id);
    try t.expectEqual(api.Notification.value_changed, changes.items()[2].kind);
    var unchanged = (try f.adapter.updateIfActive(second)).?;
    defer unchanged.deinit();
    try t.expectEqual(0, unchanged.items().len);
}

test "native focus reveals a transparent container and discards it on host focus loss" {
    var f = try Fixture.init();
    defer f.deinit();
    var b = a.A11yNodeBuilder.init(gpa);
    defer b.deinit();
    try b.beginFrame(null, .{});
    _ = try b.push(1, .init(.generic_container));
    _ = try b.pushLeaf(2, .text("Child"));
    try b.pop();
    try b.setFocus(1);
    const root = try f.publish(&b);
    const label = child(root, 0);
    try t.expectEqual(root, send(Id, label, "accessibilityParent", .{}));
    var focus = (try f.adapter.updateViewFocusState(true)).?;
    focus.raise();
    const generic = child(root, 0);
    try t.expectEqual(generic, send(Id, f.view, "accessibilityFocusedUIElement", .{}));
    try t.expectEqual(generic, send(Id, label, "accessibilityParent", .{}));
    var blur = (try f.adapter.updateViewFocusState(false)).?;
    defer blur.deinit();
    try t.expectEqual(api.Notification.destroyed, blur.items()[blur.items().len - 1].kind);
    try t.expect(!objc.flag(generic, "isAccessibilityElement", .{}));
    try t.expectEqual(label, child(root, 0));
}

test "native detach with an in-flight action keeps only the read snapshot alive" {
    const Barrier = struct {
        entered: std.atomic.Value(bool) = .init(false),
        resume_thread: std.atomic.Value(bool) = .init(false),
        object: Id = undefined,
        ok: bool = false,

        fn wake(ptr: ?*anyopaque) void {
            if (ns.isMain()) return;
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            self.entered.store(true, .release);
            while (!self.resume_thread.load(.acquire)) std.atomic.spinLoopHint();
        }
        fn run(self: *@This()) void {
            const pool = objc.Pool.init();
            defer pool.deinit();
            self.ok = objc.flag(self.object, "accessibilityPerformPress", .{});
            self.entered.store(true, .release);
            self.ok = self.ok and !objc.flag(self.object, "accessibilityPerformPress", .{}) and
                !objc.flag(self.object, "isAccessibilityElement", .{});
        }
    };
    const pool = objc.Pool.init();
    defer pool.deinit();
    const view = newView();
    defer objc.release(view);
    var barrier = Barrier{};
    var ui = try a.A11y.init(gpa, t.io, .{});
    var live = true;
    defer if (live) ui.deinit();
    var cb = ui.callbacks(.{ .context = &barrier, .call = Barrier.wake }).?;
    defer cb.deinit();
    var adapter = try Adapter.init(gpa, view, cb, .silent);
    defer if (live) adapter.deinit();
    try t.expect(adapter.currentTree() == null);
    const root = child(view, 0);
    var update = try buttonFrame("retained");
    var changes = (try adapter.updateIfActive(update)).?;
    update.deinit();
    changes.raise();
    var retained = adapter.currentTree().?;
    defer retained.deinit();
    barrier.object = objc.retain(child(root, 0));
    defer objc.release(barrier.object);
    const thread = try std.Thread.spawn(.{}, Barrier.run, .{&barrier});
    while (!barrier.entered.load(.acquire)) std.atomic.spinLoopHint();
    adapter.deinit();
    ui.deinit();
    live = false;
    barrier.resume_thread.store(true, .release);
    thread.join();
    try t.expect(barrier.ok);
    try t.expectEqualStrings("retained", retained.get(2).?.label.?);
}

// An NSWindow stand-in keeps this test independent of NSApplication, the
// WindowServer, screen configuration and notification delivery. The view
// and all of the vended accessibility elements are real AppKit instances.
const Offscreen = struct {
    var host: ?Id = null;
    var view: ?Id = null;
    var flipped: bool = false;
    var translated_x: f64 = 0;

    fn currentWindow(_: Id, _: ns.Sel) callconv(.c) ?Id {
        return host;
    }
    fn contentView(_: Id, _: ns.Sel) callconv(.c) ?Id {
        return view;
    }
    fn isWindow(_: Id, _: ns.Sel, cls: Id) callconv(.c) ns.Bool {
        return objc.fromBool(cls == objc.class("NSWindow") or cls == objc.class("NSObject"));
    }
    fn scale(_: Id, _: ns.Sel) callconv(.c) f64 {
        return 2;
    }
    fn isFlipped(_: Id, _: ns.Sel) callconv(.c) ns.Bool {
        return objc.fromBool(flipped);
    }
    fn toWindow(_: Id, _: ns.Sel, p: Point, _: ?Id) callconv(.c) Point {
        return .{ .x = p.x + 10, .y = (if (flipped) 100 - p.y else p.y) + 20 };
    }
    fn toScreen(_: Id, _: ns.Sel, p: Point) callconv(.c) Point {
        return .{ .x = p.x + translated_x, .y = p.y + 300 };
    }

    fn create() !void {
        const window_class = ns.objc_allocateClassPair(objc.class("NSObject"), "ZGPUIAXTestWindow", 0) orelse return error.TestRegistration;
        try objc.addMethod(window_class, "isKindOfClass:", &isWindow, objc.bool_encoding ++ "@:#");
        try objc.addMethod(window_class, "contentView", &contentView, "@@:");
        try objc.addMethod(window_class, "backingScaleFactor", &scale, "d@:");
        try objc.addMethod(window_class, "convertPointToScreen:", &toScreen, "{CGPoint=dd}@:{CGPoint=dd}");
        ns.objc_registerClassPair(window_class);
        const view_class = ns.objc_allocateClassPair(objc.class("NSView"), "ZGPUIAXTestContentView", 0) orelse return error.TestRegistration;
        try objc.addMethod(view_class, "window", &currentWindow, "@@:");
        try objc.addMethod(view_class, "accessibilityParent", &currentWindow, "@@:");
        try objc.addMethod(view_class, "isFlipped", &isFlipped, objc.bool_encoding ++ "@:");
        try objc.addMethod(view_class, "convertPoint:toView:", &toWindow, "{CGPoint=dd}@:{CGPoint=dd}@");
        ns.objc_registerClassPair(view_class);
        view = send(Id, send(Id, view_class, "alloc", .{}), "initWithFrame:", .{Rect{ .size = .{ .width = 160, .height = 100 } }});
        host = send(Id, window_class, "new", .{});
    }

    fn destroy() void {
        const window = host.?;
        host = null;
        objc.release(view.?);
        view = null;
        objc.release(window);
    }
};

test "native window hook converts a nested retina view in both orientations and tracks moves" {
    const pool = objc.Pool.init();
    defer pool.deinit();
    try Offscreen.create();
    defer Offscreen.destroy();
    var ui = try a.A11y.init(gpa, t.io, .{});
    defer ui.deinit();
    var cb = ui.callbacks(null).?;
    defer cb.deinit();
    var adapter = try Adapter.forWindow(gpa, Offscreen.host.?, cb, .silent);
    defer adapter.deinit();
    const root = child(Offscreen.view.?, 0);
    try t.expectEqual(Offscreen.host, send(?Id, root, "accessibilityParent", .{}));
    var update = try buttonFrame("Retina");
    defer update.deinit();
    var events = (try adapter.updateIfActive(update)).?;
    events.raise();
    const button = child(root, 0);
    try t.expectEqual(Offscreen.host, send(?Id, button, "accessibilityWindow", .{}));
    for ([_]bool{ false, true }) |flipped| {
        Offscreen.flipped = flipped;
        Offscreen.translated_x = if (flipped) -500 else 250;
        const x = Offscreen.translated_x + 15;
        try t.expectEqual(Rect{ .origin = .{ .x = x, .y = 390 }, .size = .{ .width = 45, .height = 20 } }, send(Rect, button, "accessibilityFrame", .{}));
        try t.expectEqual(button, send(Id, Offscreen.view.?, "accessibilityHitTest:", .{Point{ .x = x + 1, .y = 409 }}));
        adapter.refreshGeometry();
    }
}

test "native activation refresh and press reach the portable listener only during UI draining" {
    const Probe = struct {
        refreshes: usize = 0,
        clicks: usize = 0,

        fn refresh(window: *anyopaque, _: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(window));
            self.refreshes += 1;
        }
        fn press(_: ?*anyopaque, _: ?*const a.ActionData, window: *anyopaque, _: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(window));
            self.clicks += 1;
        }
    };
    var f = try Fixture.init();
    defer f.deinit();
    var probe = Probe{};
    const cx = a.DispatchContext{ .window = &probe, .app = &probe, .refresh = Probe.refresh };
    try t.expectEqual(1, f.ui.drainCallbacks(cx));
    try t.expectEqual(1, probe.refreshes);
    try f.ui.startFrame(.{}, 1);
    var button = a.Node.init(.button);
    button.addAction(.click);
    const scope = try f.ui.beginElement(100, button, .{}, 1, .{});
    try f.ui.endElement(scope);
    try f.ui.addActionListener(100, .click, .{ .call = Probe.press });
    var frame = (try f.ui.finishFrame(.{})).?;
    var batch = (try f.adapter.updateIfActive(frame)).?;
    frame.deinit();
    batch.raise();
    try t.expect(objc.flag(child(child(f.view, 0), 0), "accessibilityPerformPress", .{}));
    try t.expectEqual(0, probe.clicks);
    try t.expectEqual(1, f.ui.drainCallbacks(cx));
    try t.expectEqual(1, probe.clicks);
    try t.expectEqual(0, f.ui.drainCallbacks(cx));
}

test "native randomized editor clusters round trip at every UTF-16 offset" {
    var f = try Fixture.init();
    defer f.deinit();
    var b = a.A11yNodeBuilder.init(gpa);
    defer b.deinit();
    const units = [_]struct { bytes: []const u8, length: usize }{
        .{ .bytes = "x", .length = 1 },
        .{ .bytes = "λ", .length = 1 },
        .{ .bytes = "日", .length = 1 },
        .{ .bytes = "🐈", .length = 2 },
        .{ .bytes = "\r\n", .length = 2 },
        .{ .bytes = "e\u{301}", .length = 2 },
        .{ .bytes = "👩\u{200d}💻", .length = 5 },
    };
    var prng = std.Random.DefaultPrng.init(0x20261229);
    const rng = prng.random();
    for (0..30) |_| {
        const local_pool = objc.Pool.init();
        defer local_pool.deinit();
        try b.beginFrame(null, .{});
        _ = try b.push(1, .init(.text_input));
        var expected: [60]usize = undefined;
        var count_chars: usize = 0;
        for (0..5) |j| {
            var string: [12 * 11]u8 = undefined;
            var lengths: [12]u8 = undefined;
            var len: usize = 0;
            const take = rng.intRangeAtMost(usize, 0, lengths.len);
            for (lengths[0..take]) |*out| {
                const choice = rng.intRangeLessThan(usize, 0, units.len);
                const unit = units[choice];
                expected[count_chars] = choice;
                count_chars += 1;
                @memcpy(string[len..][0..unit.bytes.len], unit.bytes);
                len += unit.bytes.len;
                out.* = @intCast(unit.bytes.len);
            }
            _ = try b.pushLeaf(10 + j, try a.Node.textRun(string[0..len], .{ .character_lengths = lengths[0..take] }));
        }
        try b.pop();
        const field = child(try f.publish(&b), 0);
        var offset: usize = 0;
        for (expected[0..count_chars]) |choice| {
            const unit = units[choice];
            const range = Range{ .location = offset, .length = unit.length };
            for (0..unit.length) |inside| {
                try t.expectEqual(range, send(Range, field, "accessibilityRangeForIndex:", .{@as(isize, @intCast(offset + inside))}));
            }
            try expectString(unit.bytes, send(?Id, field, "accessibilityStringForRange:", .{range}));
            offset += unit.length;
        }
        try t.expectEqual(@as(isize, @intCast(offset)), send(isize, field, "accessibilityNumberOfCharacters", .{}));
        try t.expectEqual(Range{ .location = offset }, send(Range, field, "accessibilityRangeForIndex:", .{@as(isize, @intCast(offset))}));
    }
}

test "native vertical runs map physical positions, carets and ranges in both directions" {
    var f = try Fixture.init();
    defer f.deinit();
    var b = a.A11yNodeBuilder.init(gpa);
    defer b.deinit();
    for ([_]a.TextDirection{ .top_to_bottom, .bottom_to_top }) |direction| {
        try b.beginFrame(null, .{});
        _ = try b.push(1, .init(.text_input));
        var run = try a.Node.textRun("ab", .{
            .character_lengths = &.{ 1, 1 },
            .character_positions = &.{ 0, 10 },
            .character_widths = &.{ 10, 10 },
            .text_direction = direction,
        });
        run.bounds = .{ .x1 = 10, .y1 = 20 };
        _ = try b.pushLeaf(2, run);
        try b.pop();
        const field = child(try f.publish(&b), 0);
        const y: f64 = if (direction == .top_to_bottom) 230 else 220;
        const rect = send(Rect, field, "accessibilityFrameForRange:", .{Range{ .length = 1 }});
        try t.expectEqual(Rect{ .origin = .{ .x = 30, .y = y }, .size = .{ .width = 10, .height = 10 } }, rect);
        try t.expectEqual(Range{ .length = 1 }, send(Range, field, "accessibilityRangeForPosition:", .{Point{ .x = 35, .y = y + 5 }}));
        try t.expectEqual(Rect{ .origin = .{ .x = 30, .y = 230 }, .size = .{ .width = 10 } }, send(Rect, field, "accessibilityFrameForRange:", .{Range{ .location = 1 }}));
    }
}
