//! Synthetic AT-SPI service tests for the Apache-2.0 Zig rewrite of
//! crates/gpui_platform_linux/src/linux/{x11,wayland}/window.rs.
const std = @import("std");
const t = std.testing;
const gpa = t.allocator;
const ax = @import("../a11y.zig");
const service = @import("service.zig");
const Factory = @import("factory.zig").Factory;
const w = @import("wire.zig");
const V = w.Value;
const tree = @import("tree.zig");
const roles = @import("roles.zig");
const Status = @import("transport.zig").Status;
const Allocator = std.mem.Allocator;
const Calls = service.Callbacks;
const X11 = struct {
    context: *anyopaque,
    init: *const fn (*anyopaque, u32, Calls) void,
    update: *const fn (*anyopaque, u32, ax.TreeUpdate) void,
    focus: *const fn (*anyopaque, u32, bool) void,
    bounds: *const fn (*anyopaque, u32, [4]f64, [4]f64) void,
    destroy: *const fn (*anyopaque, u32) void,
};
const Wayland = struct {
    context: *anyopaque,
    destroy: *const fn (*anyopaque) void,
    focus: *const fn (*anyopaque, bool) void,
    update: *const fn (*anyopaque, ax.TreeUpdate) void,
};
const Probe = struct {
    activations: usize = 0,
    deactivations: usize = 0,
    drops: usize = 0,
    actions: usize = 0,
    initial: ?ax.TreeUpdate = null,
    last: ?ax.ActionRequest = null,
    fn cast(ctx: *anyopaque) *Probe {
        return @ptrCast(@alignCast(ctx));
    }
    fn activate(ctx: *anyopaque) ?ax.TreeUpdate {
        const p = cast(ctx);
        p.activations += 1;
        return if (p.initial) |f| f.clone() else null;
    }
    fn deactivate(ctx: *anyopaque) void {
        cast(ctx).deactivations += 1;
    }
    fn drop(ctx: *anyopaque) void {
        cast(ctx).drops += 1;
    }
    fn request(ctx: *anyopaque, r: ax.ActionRequest) void {
        const p = cast(ctx);
        p.actions += 1;
        if (p.last) |*prev| prev.deinit(gpa);
        p.last = r.clone(gpa) catch unreachable;
    }
    fn callbacks(self: *Probe) Calls {
        return .{ .context = self, .activation = activate, .action = request, .deactivation = deactivate, .destroy = drop };
    }
    fn deinit(self: *Probe) void {
        if (self.last) |*prev| prev.deinit(gpa);
    }
};

const Bus = struct {
    signals: usize = 0,
    added: usize = 0,
    removed: usize = 0,
    activate: usize = 0,
    deactivate: usize = 0,
    focus: usize = 0,
    blur: usize = 0,
    changes: usize = 0,
    bounds: usize = 0,
    inserts: usize = 0,
    deletes: usize = 0,
    invalid: bool = false,
    fn sink(self: *Bus) service.Sink {
        return .{ .context = self, .send = send };
    }
    fn send(ctx: *anyopaque, s: service.Signal) !void {
        const b: *Bus = @ptrCast(@alignCast(ctx));
        b.signals += 1;
        if (w.eq(s.member, "AddAccessible")) {
            b.added += 1;
            if (!w.check(s.args, w.item)) b.invalid = true;
        } else if (w.eq(s.member, "RemoveAccessible")) {
            b.removed += 1;
            if (!w.check(s.args, "(so)")) b.invalid = true;
        } else {
            if (!w.check(s.args, "siiva{sv}")) b.invalid = true;
            if (w.eq(s.member, "Activate")) b.activate += 1;
            if (w.eq(s.member, "Deactivate")) b.deactivate += 1;
            if (w.eq(s.member, "StateChanged") and w.eq(s.args[0].s, "focused")) {
                if (s.args[1].i == 1) b.focus += 1 else b.blur += 1;
            }
            if (w.eq(s.member, "PropertyChange")) b.changes += 1;
            if (w.eq(s.member, "BoundsChanged")) b.bounds += 1;
            if (w.eq(s.member, "TextChanged")) {
                if (w.eq(s.args[0].s, "insert")) b.inserts += 1 else b.deletes += 1;
            }
        }
    }
    fn enable(f: *Factory, state: Status) *service.Service {
        const svc = f.pump();
        svc.bus_name = ":1.23";
        svc.desktop_name = ":1.1";
        svc.desktop_path = w.root;
        svc.setEnabled(state.requested());
        return svc;
    }
};
const root = w.prefix ++ "1/0";
const button = w.prefix ++ "1/2";
const field = w.prefix ++ "1/5";
const slider = w.prefix ++ "1/8";
const list = w.prefix ++ "1/10";
const button_rect = ax.Rect{ .x0 = 10, .y0 = 12, .x1 = 80, .y1 = 40 };
fn frame(a: Allocator, label: w.Str, focus: u64) !ax.TreeUpdate {
    var builder = ax.A11yNodeBuilder.init(a);
    defer builder.deinit();
    try builder.beginFrame("Editor", .{ .x1 = 200, .y1 = 120 });
    _ = try builder.push(1, .{ .role = .generic_container });
    _ = try builder.push(2, .{ .role = .button, .author_id = "save", .description = "Save document", .bounds = button_rect, .keyboard_shortcut = "Ctrl+S", .actions = .initMany(&.{ .focus, .click, .scroll_into_view, .scroll_to_point }) });
    _ = try builder.pushLeaf(3, ax.Node.text(label));
    try builder.pop();
    try builder.pop();
    _ = try builder.pushLeaf(4, .{ .role = .check_box, .disabled = true, .toggled = .mixed, .actions = .initOne(.click), .bounds = button_rect });
    _ = try builder.push(5, .{ .role = .multiline_text_input, .bounds = .{ .x0 = 20, .y0 = 50, .x1 = 100, .y1 = 80 }, .actions = .initMany(&.{ .set_text_selection, .set_value }), .text_selection = .{ .anchor = .{ .node = 7, .character_index = 1 }, .focus = .{ .node = 6, .character_index = 1 } } });
    var run = try ax.Node.textRun("Aé😃\r\n", .{ .character_lengths = &.{ 1, 2, 4, 2 }, .word_starts = &.{0}, .character_positions = &.{ 0, 10, 20, 30 }, .character_widths = &.{ 10, 10, 10, 0 } });
    run.bounds = .{ .x0 = 20, .y0 = 50, .x1 = 50, .y1 = 60 };
    _ = try builder.pushLeaf(6, run);
    var rtl = try ax.Node.textRun("אב", .{ .character_lengths = &.{ 2, 2 }, .character_positions = &.{ 0, 10 }, .character_widths = &.{ 10, 10 }, .text_direction = .right_to_left });
    rtl.bounds = .{ .x0 = 20, .y0 = 60, .x1 = 40, .y1 = 70 };
    _ = try builder.pushLeaf(7, rtl);
    try builder.pop();
    _ = try builder.pushLeaf(8, .{ .role = .slider, .label = "Volume", .numeric_value = 4, .max_numeric_value = 10, .min_numeric_value = 0, .numeric_value_step = 1, .actions = .initMany(&.{ .set_value, .increment, .decrement }) });
    _ = try builder.pushLeaf(9, .{ .role = .password_input, .value = "private", .actions = .initOne(.set_value) });
    _ = try builder.push(10, .{ .role = .list_box, .size_of_set = 3 });
    _ = try builder.pushLeaf(11, .{ .role = .list_box_option, .selected = true, .label = "One", .position_in_set = 0, .actions = .initOne(.click) });
    _ = try builder.pushLeaf(12, .{ .role = .list_box_option, .selected = false, .label = "Two", .position_in_set = 1, .actions = .initOne(.click) });
    try builder.pop();
    _ = try builder.pushLeaf(13, .{ .role = .svg_root, .description = "Symbol" });
    try builder.setFocus(focus);
    return builder.finalize();
}
const Client = struct {
    svc: *service.Service,
    a: Allocator,
    fn call(self: Client, path: w.Str, iface: w.Interface, m: w.Str, args: w.Args) !w.Args {
        return self.svc.call(self.a, path, iface.name(), m, args);
    }
    fn get(self: Client, path: w.Str, iface: w.Interface, name: w.Str) !V {
        const result = try self.svc.call(self.a, path, w.properties, "Get", &.{ V.string(iface.name()), V.string(name) });
        return result[0].variant.value.*;
    }
    fn set(self: Client, path: w.Str, iface: w.Interface, name: w.Str, value: V) !void {
        _ = try self.svc.call(self.a, path, w.properties, "Set", &.{ V.string(iface.name()), V.string(name), try value.boxed(self.a, if (value == .i) "i" else "d") });
    }
};
fn expectRect(args: w.Args, expected: [4]i32) !void {
    try t.expectEqual(4, args.len);
    for (args, expected) |v, i| try t.expectEqual(i, v.i);
}

test "AT-SPI X11 remote activation, initial tree, cache, screen bounds, actions and teardown" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var bus: Bus = .{};
    var probe: Probe = .{};
    defer probe.deinit();
    var builder = ax.A11yNodeBuilder.init(gpa);
    defer builder.deinit();
    try builder.beginFrame("Loading", null);
    var initial = try builder.finalize();
    defer initial.deinit();
    probe.initial = initial;
    const f = try Factory.initSynthetic(gpa, t.io, .{ .application_name = "Test" }, bus.sink());
    defer f.deinit();
    const x = f.x11As(X11);
    x.init(x.context, 45, probe.callbacks());
    x.focus(x.context, 45, true);
    x.bounds(x.context, 45, .{ -102, 20, 118, 170 }, .{ -100, 30, 100, 150 });
    x.update(x.context, 45, try frame(gpa, "Before", 2));
    _ = Bus.enable(f, .{});
    try t.expectEqual(0, probe.activations);
    const svc = Bus.enable(f, .{ .reader = true });
    const c = Client{ .svc = svc, .a = arena.allocator() };
    try t.expectEqualStrings("Loading", (try c.get(root, .accessible, "Name")).s);
    try t.expectEqual(1, bus.activate);
    try t.expectEqual(1, bus.focus);
    try t.expectEqual(1, bus.added);
    _ = Bus.enable(f, .{ .reader = true, .enabled = true });
    try t.expectEqual(1, probe.activations);
    x.update(x.context, 45, try frame(gpa, "Save", 2));
    _ = f.pump();
    try t.expectEqualStrings("Test", (try c.get(w.root, .accessible, "Name")).s);
    try t.expectEqualStrings(":1.1", (try c.get(w.root, .accessible, "Parent")).record[0].s);
    try c.set(w.root, .application, "Id", V.int(92));
    try t.expectEqual(92, (try c.get(w.root, .application, "Id")).i);
    try t.expectEqualStrings("Save", (try c.get(button, .accessible, "Name")).s);
    try t.expectEqualStrings(root, (try c.get(button, .accessible, "Parent")).record[1].o);
    try t.expectEqualStrings("save", (try c.get(button, .accessible, "AccessibleId")).s);
    try t.expectEqualStrings("push button", (try c.call(button, .accessible, "GetRoleName", &.{}))[0].s);
    try t.expectEqual(43, (try c.call(button, .accessible, "GetRole", &.{}))[0].u);
    const children = (try c.call(root, .accessible, "GetChildren", &.{}))[0].array.items;
    try t.expectEqual(7, children.len);
    try t.expectEqualStrings(button, children[0].record[1].o);
    try t.expectEqualStrings(w.null_path, (try c.call(root, .accessible, "GetChildAtIndex", &.{V.int(-1)}))[0].record[1].o);
    const cache_items = (try c.call(w.cache, .cache, "GetItems", &.{}))[0].array.items;
    try t.expectEqual(12, cache_items.len);
    try t.expectEqual(11, bus.added);
    const state = (try c.call(button, .accessible, "GetState", &.{}))[0].array.items;
    try t.expect(state[0].u & roles.State.focused.bit() != 0);
    try expectRect((try c.call(root, .component, "GetExtents", &.{.{ .u = 0 }}))[0].record, .{ -102, 20, 220, 150 });
    try expectRect((try c.call(button, .component, "GetExtents", &.{.{ .u = 0 }}))[0].record, .{ -90, 42, 70, 28 });
    try expectRect((try c.call(button, .component, "GetExtents", &.{.{ .u = 1 }}))[0].record, .{ 12, 22, 70, 28 });
    try expectRect((try c.call(button, .component, "GetExtents", &.{.{ .u = 2 }}))[0].record, .{ 12, 22, 70, 28 });
    try t.expectEqualStrings(w.prefix ++ "1/4", (try c.call(root, .component, "GetAccessibleAtPoint", &.{ V.int(-85), V.int(47), .{ .u = 0 } }))[0].record[1].o);
    try t.expect(!(try c.call(button, .component, "Contains", &.{ V.int(-20), V.int(47), .{ .u = 0 } }))[0].b);
    try t.expect((try c.call(button, .component, "GrabFocus", &.{}))[0].b);
    try t.expectEqual(ax.Action.focus, probe.last.?.action);
    try t.expect((try c.call(button, .action, "DoAction", &.{V.int(0)}))[0].b);
    try t.expectEqual(ax.Action.click, probe.last.?.action);
    try t.expectEqual(2, probe.last.?.target_node);
    try t.expect(!(try c.call(button, .action, "DoAction", &.{V.int(-1)}))[0].b);
    try t.expect(!(try c.call(w.prefix ++ "1/4", .action, "DoAction", &.{V.int(0)}))[0].b);
    try t.expectEqual(2, probe.actions);
    try t.expect((try c.call(button, .component, "ScrollTo", &.{.{ .u = 5 }}))[0].b);
    try t.expectEqual(ax.ScrollHint.right_edge, probe.last.?.data.?.scroll_hint);
    try t.expect((try c.call(button, .component, "ScrollToPoint", &.{ .{ .u = 0 }, V.int(-90), V.int(42) }))[0].b);
    try t.expectEqual(10, probe.last.?.data.?.scroll_to_point.x);
    try t.expectEqual(12, probe.last.?.data.?.scroll_to_point.y);
    try c.set(slider, .value, "CurrentValue", V.number(8.5));
    try t.expectEqual(8.5, probe.last.?.data.?.numeric_value);
    try t.expectError(error.InvalidArgs, c.set(slider, .value, "CurrentValue", V.number(std.math.nan(f64))));
    try t.expectError(error.InvalidArgs, c.set(slider, .value, "CurrentValue", V.number(11)));
    try t.expectEqual(1, (try c.get(list, .selection, "NSelectedChildren")).i);
    try t.expect((try c.call(list, .selection, "SelectChild", &.{V.int(1)}))[0].b);
    try t.expectEqual(12, probe.last.?.target_node);
    try t.expectEqual(2, bus.focus);
    const signals = bus.signals;
    x.focus(x.context, 45, true);
    x.update(x.context, 45, try frame(gpa, "Save", 2));
    _ = f.pump();
    try t.expectEqual(signals, bus.signals);
    x.bounds(x.context, 45, .{ 0, 0, 216, 140 }, .{ 8, 10, 208, 130 });
    x.update(x.context, 45, try frame(gpa, "Save as", 5));
    x.focus(x.context, 45, false);
    _ = f.pump();
    try t.expect(bus.bounds > 0 and bus.changes > 0 and bus.inserts == 1);
    try t.expectEqual(1, bus.deactivate);
    try t.expectEqual(3, bus.blur);
    _ = Bus.enable(f, .{});
    try t.expectEqual(1, probe.deactivations);
    try t.expectEqual(bus.added, bus.removed);
    try t.expectError(error.UnknownObject, c.call(root, .accessible, "GetState", &.{}));
    x.destroy(x.context, 45);
    x.destroy(x.context, 45);
    x.update(x.context, 45, try frame(gpa, "Late", 2));
    _ = f.pump();
    try t.expectEqual(1, probe.drops);
    try t.expect(!bus.invalid and svc.last_error == null);
}

test "AT-SPI Wayland no global origin, delayed first frame, replacement, duplicate ids and stale updates" {
    var bus: Bus = .{};
    var a: Probe = .{};
    var b: Probe = .{};
    defer a.deinit();
    defer b.deinit();
    const f = try Factory.initSynthetic(gpa, t.io, .{}, bus.sink());
    defer f.deinit();
    const svc = Bus.enable(f, .{ .enabled = true });
    const hook = Factory.waylandHook(Wayland);
    const id: service.WindowId = @fromBackingInt(std.math.maxInt(u64));
    try t.expectError(error.NoAccessibilityFactory, hook(null, id, a.callbacks()));
    const first = try hook(f, id, a.callbacks());
    first.focus(first.context, true);
    _ = f.pump();
    try t.expectEqual(1, a.activations);
    try t.expectEqual(0, svc.indexOf(null));
    first.update(first.context, try frame(gpa, "old", 2));
    _ = f.pump();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const c = Client{ .svc = svc, .a = arena.allocator() };
    try expectRect((try c.call(button, .component, "GetExtents", &.{.{ .u = 0 }}))[0].record, .{ 10, 12, 70, 28 });
    try t.expect((try c.call(button, .action, "DoAction", &.{V.int(0)}))[0].b);
    try t.expectEqual(1, a.actions);
    first.update(first.context, try frame(gpa, "stale", 2));
    svc.setEnabled(false);
    svc.setEnabled(true);
    _ = f.pump();
    try t.expectEqual(0, svc.indexOf(null));
    const replacement = try hook(f, id, b.callbacks());
    first.destroy(first.context);
    replacement.focus(replacement.context, true);
    _ = f.pump();
    try t.expectEqual(1, a.drops);
    try t.expectEqual(2, a.deactivations);
    try t.expectEqual(1, b.activations);
    replacement.update(replacement.context, try frame(gpa, "new", 5));
    _ = f.pump();
    try t.expectError(error.UnknownObject, c.get(button, .accessible, "Name"));
    try t.expectEqualStrings("new", (try c.get(w.prefix ++ "2/2", .accessible, "Name")).s);
    const x = f.x11As(X11);
    x.init(x.context, 1, a.callbacks());
    _ = f.pump();
    x.update(x.context, 1, try frame(gpa, "other", 2));
    _ = f.pump();
    try t.expectEqual(2, svc.indexOf(null));
    try t.expectEqual(1, (try c.call(w.prefix ++ "3/0", .accessible, "GetIndexInParent", &.{}))[0].i);
    replacement.destroy(replacement.context);
    _ = f.pump();
    try t.expectEqual(0, (try c.call(w.prefix ++ "3/0", .accessible, "GetIndexInParent", &.{}))[0].i);
    try t.expectEqual(1, b.drops);
    try t.expectEqual(1, b.deactivations);
    try t.expect(!bus.invalid and svc.last_error == null);
}

test "AT-SPI scalar offsets, CRLF, RTL geometry, editable content and password masking" {
    var probe: Probe = .{};
    defer probe.deinit();
    const f = try Factory.initSynthetic(gpa, t.io, .{}, null);
    defer f.deinit();
    const wl = try f.wayland(Wayland, @fromBackingInt(1), probe.callbacks());
    const svc = Bus.enable(f, .{ .reader = true });
    wl.update(wl.context, try frame(gpa, "Save", 5));
    _ = f.pump();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const c = Client{ .svc = svc, .a = arena.allocator() };
    try t.expectEqual(7, (try c.get(field, .text, "CharacterCount")).i);
    try t.expectEqual(1, (try c.get(field, .text, "CaretOffset")).i);
    try t.expectEqualStrings("é😃\r\nאב", (try c.call(field, .text, "GetText", &.{ V.int(1), V.int(-1) }))[0].s);
    try t.expectEqual(0x1f603, (try c.call(field, .text, "GetCharacterAtOffset", &.{V.int(2)}))[0].i);
    try t.expectEqualStrings("אב", (try c.call(field, .text, "GetStringAtOffset", &.{ V.int(6), .{ .u = 3 } }))[0].s);
    try t.expectEqualStrings("Aé😃\r\n", (try c.call(field, .text, "GetTextBeforeOffset", &.{ V.int(6), .{ .u = 5 } }))[0].s);
    const selected = try c.call(field, .text, "GetSelection", &.{V.int(0)});
    try t.expectEqual(1, selected[0].i);
    try t.expectEqual(6, selected[1].i);
    try t.expect((try c.call(field, .text, "SetSelection", &.{ V.int(0), V.int(6), V.int(4) }))[0].b);
    const selection = probe.last.?.data.?.set_text_selection;
    try t.expectEqual(7, selection.anchor.node);
    try t.expectEqual(1, selection.anchor.character_index);
    try t.expectEqual(6, selection.focus.node);
    try t.expectEqual(3, selection.focus.character_index);
    try t.expect((try c.call(field, .text, "SetCaretOffset", &.{V.int(7)}))[0].b);
    try t.expectEqual(2, probe.last.?.data.?.set_text_selection.focus.character_index);
    try t.expect(!(try c.call(field, .text, "SetCaretOffset", &.{V.int(8)}))[0].b);
    try t.expect(!(try c.call(field, .text, "AddSelection", &.{ V.int(1), V.int(3) }))[0].b);
    try expectRect(try c.call(field, .text, "GetCharacterExtents", &.{ V.int(5), .{ .u = 0 } }), .{ 30, 60, 10, 10 });
    try expectRect(try c.call(field, .text, "GetRangeExtents", &.{ V.int(1), V.int(7), .{ .u = 0 } }), .{ 20, 50, 30, 20 });
    try t.expectEqual(6, (try c.call(field, .text, "GetOffsetAtPoint", &.{ V.int(25), V.int(63), .{ .u = 0 } }))[0].i);
    const lines = (try c.call(field, .text, "GetBoundedRanges", &.{ V.int(20), V.int(60), V.int(20), V.int(10), .{ .u = 0 }, .{ .u = 3 }, .{ .u = 3 } }))[0].array.items;
    try t.expectEqual(1, lines.len);
    try t.expectEqualStrings("אב", lines[0].record[2].s);
    try t.expect((try c.call(field, .editable_text, "InsertText", &.{ V.int(2), V.string("☺"), V.int(3) }))[0].b);
    try t.expectEqualStrings("Aé☺😃\r\nאב", probe.last.?.data.?.value);
    try t.expect(!(try c.call(field, .editable_text, "InsertText", &.{ V.int(2), V.string("☺"), V.int(1) }))[0].b);
    try t.expect((try c.call(field, .editable_text, "DeleteText", &.{ V.int(2), V.int(5) }))[0].b);
    try t.expectEqualStrings("Aéאב", probe.last.?.data.?.value);
    try t.expectEqualStrings("•••••••", (try c.call(w.prefix ++ "1/9", .text, "GetText", &.{ V.int(0), V.int(-1) }))[0].s);
    try t.expectError(error.UnknownInterface, c.call(w.prefix ++ "1/9", .editable_text, "SetTextContents", &.{V.string("denied")}));
    try t.expectError(error.UnknownObject, c.call(w.prefix ++ "1/6", .accessible, "GetRole", &.{}));
    try t.expectError(error.InvalidArgs, c.call(field, .text, "GetText", &.{ V.int(50), V.int(99) }));
    try t.expectError(error.InvalidArgs, c.call(field, .text, "GetText", &.{ V.int(-1), V.int(0) }));
}

test "AT-SPI every advertised method, properties and malformed remote calls" {
    var probe: Probe = .{};
    defer probe.deinit();
    const f = try Factory.initSynthetic(gpa, t.io, .{}, null);
    defer f.deinit();
    const x = f.x11As(X11);
    x.init(x.context, 123, probe.callbacks());
    const svc = Bus.enable(f, .{ .enabled = true });
    x.update(x.context, 123, try frame(gpa, "Save", 2));
    _ = f.pump();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const c = Client{ .svc = svc, .a = a };
    for (std.enums.values(w.Interface)) |iface| {
        const path: []const u8 = switch (iface) {
            .accessible, .component, .action => button,
            .application => w.root,
            .value => slider,
            .image => w.prefix ++ "1/13",
            .selection => list,
            .text, .editable_text => field,
            .cache => w.cache,
        };
        const xml = (try svc.call(a, path, w.introspect, "Introspect", &.{}))[0].s;
        try t.expect(std.mem.find(u8, xml, iface.name()) != null);
        const all = try svc.call(a, path, w.properties, "GetAll", &.{V.string(iface.name())});
        try t.expect(w.check(all, "a{sv}"));
        const unsupported_properties = @as(usize, @intFromBool(iface == .image)); // ImageLocale
        try t.expectEqual(iface.props().len - unsupported_properties, all[0].array.items.len);
        for (iface.methods()) |method| {
            try t.expect(std.mem.find(u8, xml, method.name) != null);
            var args: [8]V = undefined;
            for (method.input, 0..) |kind, i| args[i] = switch (kind) {
                'i' => V.int(0),
                'u' => .{ .u = 0 },
                's' => V.string(""),
                'b' => V.boolean(false),
                else => unreachable,
            };
            const answer = try c.call(path, iface, method.name, args[0..method.input.len]);
            try t.expect(w.check(answer, method.output));
            try t.expectError(error.InvalidArgs, c.call(path, iface, method.name, &.{V.number(0)}));
        }
    }
    const before = probe.actions;
    try t.expectError(error.UnknownObject, c.call(w.prefix ++ "01/2", .action, "DoAction", &.{V.int(0)}));
    try t.expectError(error.UnknownObject, c.call(w.prefix ++ "1/002", .action, "DoAction", &.{V.int(0)}));
    try t.expectError(error.UnknownInterface, c.call(w.root, .action, "DoAction", &.{V.int(0)}));
    try t.expectError(error.UnknownMethod, c.call(button, .action, "doaction", &.{V.int(0)}));
    try t.expectError(error.UnknownProperty, c.get(root, .accessible, "NoSuchProperty"));
    try t.expectError(error.PropertyReadOnly, c.set(root, .accessible, "ChildCount", V.int(0)));
    try t.expectError(error.InvalidArgs, c.set(slider, .value, "CurrentValue", V.int(2)));
    try t.expectError(error.InvalidArgs, c.call(button, .component, "GetPosition", &.{.{ .u = 99 }}));
    try t.expectError(error.InvalidArgs, c.call(button, .component, "ScrollTo", &.{.{ .u = 7 }}));
    try t.expectEqual(before, probe.actions);
}

test "AT-SPI portable callback queue wakes, copies actions and survives UI close" {
    const Capture = struct {
        callbacks: ax.A11yCallbacks,
        wakeups: usize = 0,
        dropped: bool = false,
        fn wake(ctx: ?*anyopaque) void {
            get(ctx.?).wakeups += 1;
        }
        fn get(ctx: *anyopaque) *@This() {
            return @ptrCast(@alignCast(ctx));
        }
        fn activate(ctx: *anyopaque) ?ax.TreeUpdate {
            return get(ctx).callbacks.activation() catch null;
        }
        fn action(ctx: *anyopaque, request: ax.ActionRequest) void {
            get(ctx).callbacks.action(request) catch {};
        }
        fn deactivate(ctx: *anyopaque) void {
            get(ctx).callbacks.deactivation() catch {};
        }
        fn drop(ctx: *anyopaque) void {
            const self = get(ctx);
            self.callbacks.deinit();
            self.dropped = true;
        }
    };
    var ui = try ax.A11y.init(gpa, t.io, .{ .window_title = "A" });
    var alive = true;
    defer if (alive) ui.deinit();
    var cap = Capture{ .callbacks = undefined };
    cap.callbacks = ui.callbacks(.{ .call = Capture.wake, .context = &cap }).?;
    const f = try Factory.initSynthetic(gpa, t.io, .{}, null);
    defer f.deinit();
    const x = f.x11As(X11);
    x.init(x.context, 88, .{ .context = &cap, .queue = &cap.callbacks, .activation = Capture.activate, .action = Capture.action, .deactivation = Capture.deactivate, .destroy = Capture.drop });
    const svc = Bus.enable(f, .{ .reader = true });
    ui.syncActiveFlag();
    try t.expect(ui.isActive());
    try t.expectEqual(1, cap.wakeups);
    x.update(x.context, 88, try frame(gpa, "Save", 2));
    _ = f.pump();
    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const c = Client{ .svc = svc, .a = arena.allocator() };
        try t.expect((try c.call(field, .editable_text, "DeleteText", &.{ V.int(2), V.int(5) }))[0].b);
    }
    svc.setEnabled(false);
    ui.syncActiveFlag();
    try t.expect(!ui.isActive());
    try t.expectEqual(3, cap.wakeups);
    var pending = cap.callbacks.state.take();
    defer {
        for (pending.items) |*event| event.deinit(gpa);
        pending.deinit(gpa);
    }
    try t.expectEqual(3, pending.items.len);
    try t.expect(pending.items[0] == .activation and pending.items[2] == .deactivation);
    try t.expectEqualStrings("Aéאב", pending.items[1].action.data.?.value);
    ui.deinit();
    alive = false;
    svc.setEnabled(true);
    try t.expectEqual(0, svc.indexOf(null));
    x.destroy(x.context, 88);
    try t.expect(cap.dropped);
    try t.expectEqual(3, cap.wakeups);
}

fn allocationPaths(a: Allocator) !void {
    var update = try frame(a, "Save", 2);
    defer update.deinit();
    var snap = try tree.Snapshot.init(a, 1, update, true, null);
    defer snap.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var svc = service.Service{ .allocator = a, .options = .{} };
    var win = service.Window{ .serial = 1, .io = t.io, .callbacks = null, .snapshot = snap };
    svc.first = &win;
    _ = try svc.call(arena.allocator(), w.cache, w.Interface.cache.name(), "GetItems", &.{});
}
test "AT-SPI every allocation failure in projection, text and cache generation unwinds" {
    try t.checkAllAllocationFailures(gpa, allocationPaths, .{});
}
test "AT-SPI callback ownership on allocation failure and malformed frame recovery" {
    var probe: Probe = .{};
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 1 });
    const f = try Factory.initSynthetic(failing.allocator(), t.io, .{}, null);
    defer f.deinit();
    const x = f.x11As(X11);
    x.init(x.context, 1, probe.callbacks());
    try t.expectEqual(1, probe.drops);
    try t.expectError(error.OutOfMemory, f.wayland(Wayland, @fromBackingInt(1), probe.callbacks()));
    try t.expectEqual(1, probe.drops);
    failing.fail_index = std.math.maxInt(usize);
    const svc = Bus.enable(f, .{ .enabled = true });
    x.init(x.context, 2, probe.callbacks());
    _ = f.pump();
    x.update(x.context, 2, try frame(gpa, "Good", 2));
    _ = f.pump();
    var bad = try frame(gpa, "Broken", 2);
    bad.focus = 999;
    x.update(x.context, 2, bad);
    _ = f.pump();
    try t.expectEqual(error.MissingFocus, svc.last_error.?);
    try t.expectEqualStrings("Good", svc.first.?.snapshot.?.find(2).?.name);
    var builder = ax.A11yNodeBuilder.init(gpa);
    defer builder.deinit();
    try builder.beginFrame(null, null);
    _ = try builder.pushLeaf(1, .{ .role = .group, .children = &.{1} });
    var cycle = try builder.finalize();
    defer cycle.deinit();
    try t.expectError(error.RepeatedChild, tree.Snapshot.init(gpa, 1, cycle, false, null));
    failing.fail_index = failing.alloc_index;
    x.update(x.context, 2, try frame(gpa, "Lost", 2));
    x.destroy(x.context, 2);
    _ = f.pump();
    try t.expectEqual(2, probe.drops);
    try t.expectEqual(1, probe.deactivations);
}

test "AT-SPI randomized window lifetime model with XID reuse and Wayland updates" {
    var rng = std.Random.DefaultPrng.init(0x8033604e6b36262f);
    const random = rng.random();
    var bus: Bus = .{};
    var xprobe: Probe = .{};
    var wprobe: Probe = .{};
    var initial = try frame(gpa, "Initial", 2);
    defer initial.deinit();
    xprobe.initial = initial;
    wprobe.initial = initial;
    const f = try Factory.initSynthetic(gpa, t.io, .{}, bus.sink());
    defer f.deinit();
    const x = f.x11As(X11);
    var wl: ?Wayland = null;
    var x_live = false;
    var active = false;
    var x_created: usize = 0;
    var w_created: usize = 0;
    var x_active: usize = 0;
    var w_active: usize = 0;
    for (0..300) |_| {
        switch (random.intRangeAtMost(u8, 0, 7)) {
            0 => {
                if (x_live) x.destroy(x.context, 10) else {
                    x.init(x.context, 10, xprobe.callbacks());
                    x_created += 1;
                    x_active += @intFromBool(active);
                }
                x_live = !x_live;
            },
            1 => {
                if (wl) |old| {
                    old.destroy(old.context);
                    wl = null;
                } else {
                    wl = try f.wayland(Wayland, @fromBackingInt(10), wprobe.callbacks());
                    w_created += 1;
                    w_active += @intFromBool(active);
                }
            },
            2 => {
                active = !active;
                if (active) {
                    x_active += @intFromBool(x_live);
                    w_active += @intFromBool(wl != null);
                }
                _ = Bus.enable(f, .{ .reader = active });
            },
            3 => x.focus(x.context, 10, random.boolean()),
            4 => if (wl) |h| h.focus(h.context, random.boolean()),
            5 => x.update(x.context, 10, initial.clone()),
            6 => if (wl) |h| h.update(h.context, initial.clone()),
            else => x.bounds(x.context, 10, .{ 1, 1, 100, 100 }, .{ 2, 2, 99, 99 }),
        }
        const svc = f.pump();
        try t.expectEqual(if (active) @as(usize, @intFromBool(x_live)) + @intFromBool(wl != null) else 0, svc.indexOf(null));
        try t.expectEqual(x_active, xprobe.activations);
        try t.expectEqual(w_active, wprobe.activations);
        try t.expectEqual(x_created - @intFromBool(x_live), xprobe.drops);
        try t.expectEqual(w_created - @intFromBool(wl != null), wprobe.drops);
        try t.expectEqual(x_active - @intFromBool(active and x_live), xprobe.deactivations);
        try t.expectEqual(w_active - @intFromBool(active and wl != null), wprobe.deactivations);
        try t.expect(!bus.invalid and svc.last_error == null);
    }
    _ = Bus.enable(f, .{});
    try t.expectEqual(bus.added, bus.removed);
}

test "AT-SPI hit testing descends unbounded parents, preserves paint order and masks nested secure runs" {
    var b = ax.A11yNodeBuilder.init(gpa);
    defer b.deinit();
    try b.beginFrame("View", .{ .x1 = 200, .y1 = 100 });
    _ = try b.pushLeaf(1, .{ .role = .button, .bounds = button_rect });
    _ = try b.push(2, .{ .role = .document });
    _ = try b.push(3, .{ .role = .password_input, .bounds = button_rect });
    _ = try b.pushLeaf(4, try ax.Node.textRun("xy", .{ .character_lengths = &.{ 1, 1 } }));
    try b.pop();
    try b.pop();
    _ = try b.push(5, .{ .role = .generic_container });
    _ = try b.pushLeaf(6, .{ .role = .button, .bounds = .{ .x0 = 250, .x1 = 270, .y0 = 0, .y1 = 30 } });
    try b.pop();
    try b.setFocus(5);
    var update = try b.finalize();
    defer update.deinit();
    var snap = try tree.Snapshot.init(gpa, 9, update, true, null);
    defer snap.deinit();
    const start = snap.find(0).?;
    try t.expectEqual(3, (try snap.hit(start, 15, 15, 0)).?.id);
    try t.expectEqual(6, (try snap.hit(start, 255, 15, 0)).?.id);
    try t.expectEqual(null, try snap.hit(start, 1000, 15, 0));
    try t.expectEqualStrings("••", snap.find(2).?.doc.?.bytes);
    try t.expectEqualStrings("••", snap.find(3).?.doc.?.bytes);
    try t.expectEqual(5, snap.find(6).?.parent.?.id);
    var inactive = try tree.Snapshot.init(gpa, 9, update, false, null);
    defer inactive.deinit();
    try t.expectEqual(null, inactive.find(5));
    try t.expectEqual(0, inactive.find(6).?.parent.?.id);
    try t.expectEqual(null, tree.Geometry.init(.{ 0, 0, std.math.nan(f64), 1 }, .{ 0, 0, 1, 1 }));
    try t.expectEqual(std.math.maxInt(i32), tree.pixel(std.math.inf(f64)));
    try t.expectEqual(std.math.minInt(i32), tree.pixel(-std.math.inf(f64)));
}

test "AT-SPI replace-selection editor, directional scroll, cache failure and ordered frames" {
    const Lost = struct {
        fn send(_: *anyopaque, _: service.Signal) !void {
            return error.SlowBus;
        }
    };
    var p: Probe = .{};
    defer p.deinit();
    var b = ax.A11yNodeBuilder.init(gpa);
    defer b.deinit();
    try b.beginFrame("Edit", null);
    _ = try b.push(5, .{ .role = .text_input, .actions = .initMany(&.{ .set_text_selection, .replace_selected_text, .scroll_down }) });
    _ = try b.pushLeaf(6, try ax.Node.textRun("A\u{301}B", .{ .character_lengths = &.{ 3, 1 } }));
    try b.pop();
    var update = try b.finalize();
    defer update.deinit();
    update.tree_id = @fromBackingInt(123);
    const f = try Factory.initSynthetic(gpa, t.io, .{}, .{ .context = &p, .send = Lost.send });
    defer f.deinit();
    const x = f.x11As(X11);
    x.init(x.context, 22, p.callbacks());
    const svc = Bus.enable(f, .{ .enabled = true });
    x.update(x.context, 22, try frame(gpa, "superseded", 2));
    x.update(x.context, 22, update.clone());
    _ = f.pump();
    try t.expect(svc.resync);
    try t.expectEqual(error.SlowBus, svc.last_error.?);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const c = Client{ .svc = svc, .a = arena.allocator() };
    try t.expect(!(try c.call(field, .editable_text, "InsertText", &.{ V.int(1), V.string("a"), V.int(1) }))[0].b);
    try t.expectEqual(0, p.actions);
    try t.expect((try c.call(field, .editable_text, "SetTextContents", &.{V.string("new")}))[0].b);
    try t.expectEqual(2, p.actions);
    try t.expectEqual(ax.Action.replace_selected_text, p.last.?.action);
    try t.expectEqualStrings("new", p.last.?.data.?.value);
    try t.expectEqual(123, @backingInt(p.last.?.target_tree));
    try t.expect((try c.call(field, .action, "DoAction", &.{V.int(0)}))[0].b);
    try t.expectEqual(ax.Action.scroll_down, p.last.?.action);
    try t.expectEqual(ax.ScrollUnit.item, p.last.?.data.?.scroll_unit);
}

test "AT-SPI concurrent worker drains frames and cannot invoke a retired capture" {
    const Race = struct {
        f: *Factory,
        started: std.Io.Event = .unset,
        done: std.atomic.Value(bool) = .init(false),
        after_close: usize = 0,
        fn worker(self: *@This()) void {
            const svc = &self.f.service;
            self.f.drain();
            const win = svc.first.?;
            const target = win.snapshot.?.find(2).?;
            if (!win.action(target, .click, null)) @panic("initial action was rejected");
            self.started.set(t.io);
            while (!self.done.load(.acquire)) {
                self.f.drain();
                if (svc.first) |current| {
                    if (current.snapshot) |*s| _ = current.action(s.find(2).?, .click, null);
                }
                std.Thread.yield() catch {};
            }
            // The UI thread has released the callbacks, even when the remove
            // command is still pending. Its last projection cannot act.
            if (svc.first) |current| {
                if (current.snapshot) |*s| self.after_close += @intFromBool(current.action(s.find(2).?, .click, null));
            }
            self.f.drain();
        }
    };
    var p: Probe = .{};
    defer p.deinit();
    var initial = try frame(gpa, "Concurrent", 2);
    defer initial.deinit();
    p.initial = initial;
    const f = try Factory.initSynthetic(gpa, t.io, .{}, null);
    defer f.deinit();
    _ = Bus.enable(f, .{ .reader = true });
    const x = f.x11As(X11);
    x.init(x.context, 66, p.callbacks());
    var race = Race{ .f = f };
    const thread = try std.Thread.spawn(.{}, Race.worker, .{&race});
    race.started.waitUncancelable(t.io);
    for (0..100) |i| {
        x.focus(x.context, 66, i % 2 == 0);
        x.update(x.context, 66, initial.clone());
        x.update(x.context, 66, initial.clone());
    }
    x.destroy(x.context, 66);
    race.done.store(true, .release);
    thread.join();
    try t.expectEqual(0, race.after_close);
    try t.expectEqual(1, p.activations);
    try t.expectEqual(1, p.drops);
    try t.expectEqual(1, p.deactivations);
    try t.expect(p.actions > 0);
    try t.expectEqual(null, f.pump().first);
}

test "AT-SPI consecutive frames retain intermediate notifications and XID reuse gets fresh paths" {
    var bus: Bus = .{};
    var p: Probe = .{};
    var initial = try frame(gpa, "a", 2);
    defer initial.deinit();
    p.initial = initial;
    const f = try Factory.initSynthetic(gpa, t.io, .{}, bus.sink());
    defer f.deinit();
    const x = f.x11As(X11);
    x.init(x.context, 55, p.callbacks());
    const svc = Bus.enable(f, .{ .reader = true });
    x.update(x.context, 55, try frame(gpa, "b", 2));
    x.update(x.context, 55, initial.clone());
    _ = f.pump();
    try t.expectEqual(2, bus.deletes);
    try t.expectEqual(2, bus.inserts);
    try t.expectEqual(4, bus.changes);
    x.init(x.context, 55, p.callbacks());
    _ = f.pump();
    try t.expectEqual(1, p.drops);
    try t.expectEqual(1, p.deactivations);
    try t.expectEqual(2, p.activations);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const c = Client{ .svc = svc, .a = arena.allocator() };
    try t.expectError(error.UnknownObject, c.get(button, .accessible, "Name"));
    try t.expectEqualStrings("a", (try c.get(w.prefix ++ "2/2", .accessible, "Name")).s);
    try t.expect(!bus.invalid);
}

test "AT-SPI Image exposes description and geometry on the simulated bus" {
    var probe: Probe = .{};
    defer probe.deinit();
    const f = try Factory.initSynthetic(gpa, t.io, .{}, null);
    defer f.deinit();
    const x = f.x11As(X11);
    x.init(x.context, 123, probe.callbacks());
    const svc = Bus.enable(f, .{ .enabled = true });
    var builder = ax.A11yNodeBuilder.init(gpa);
    defer builder.deinit();
    try builder.beginFrame("Gallery", null);
    _ = try builder.pushLeaf(1, .{ .role = .image, .label = "Map", .description = "Central station", .bounds = button_rect });
    x.bounds(x.context, 123, .{ -102, 20, 118, 170 }, .{ -100, 30, 100, 150 });
    x.update(x.context, 123, try builder.finalize());
    _ = f.pump();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const path = w.prefix ++ "1/1";
    const iface = "org.a11y.atspi.Image";
    const response = try svc.call(a, path, w.properties, "Get", &.{ V.string(iface), V.string("ImageDescription") });
    try t.expectEqualStrings("Central station", response[0].variant.value.s);
    try t.expectError(error.NotSupported, svc.call(a, path, w.properties, "Get", &.{ V.string(iface), V.string("ImageLocale") }));
    try expectRect((try svc.call(a, path, iface, "GetImageExtents", &.{.{ .u = 0 }}))[0].record, .{ -90, 42, 70, 28 });
    const pos = try svc.call(a, path, iface, "GetImagePosition", &.{.{ .u = 1 }});
    const size = try svc.call(a, path, iface, "GetImageSize", &.{});
    try expectRect(&.{ pos[0], pos[1], size[0], size[1] }, .{ 12, 22, 70, 28 });
    try t.expectError(error.InvalidArgs, svc.call(a, path, iface, "GetImagePosition", &.{.{ .u = 9 }}));
    try t.expectError(error.UnknownInterface, svc.call(a, root, iface, "GetImageSize", &.{}));
}

test "AT-SPI GPUI demo counter, toggle, list context and custom roles" {
    var probe: Probe = .{};
    defer probe.deinit();
    const factory = try Factory.initSynthetic(gpa, t.io, .{}, null);
    defer factory.deinit();
    const x = factory.x11As(X11);
    x.init(x.context, 1, probe.callbacks());
    const svc = Bus.enable(factory, .{ .enabled = true });
    var builder = ax.A11yNodeBuilder.init(gpa);
    defer builder.deinit();
    try builder.beginFrame("Accessibility Demo", null);
    _ = try builder.pushLeaf(1, .{ .role = .spin_button, .numeric_value = 1, .min_numeric_value = 0, .actions = .initMany(&.{ .increment, .decrement }) });
    _ = try builder.pushLeaf(2, .{ .role = .@"switch", .label = "Enable feature", .toggled = .true, .actions = .initOne(.click) });
    _ = try builder.push(3, .{ .role = .list, .size_of_set = 3 });
    _ = try builder.pushLeaf(4, .{ .role = .list_item, .position_in_set = 0, .label = "Write code" });
    try builder.pop();
    _ = try builder.pushLeaf(5, .{ .role = .button, .role_description = "Timeline marker" });
    _ = try builder.pushLeaf(6, .{ .role = .progress_indicator });
    _ = try builder.pushLeaf(7, .{ .role = .label, .label = "Label", .value = "Spoken text" });
    x.update(x.context, 1, try builder.finalize());
    _ = factory.pump();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const c = Client{ .svc = svc, .a = arena.allocator() };
    const counter = w.prefix ++ "1/1";
    const toggle = w.prefix ++ "1/2";
    const task = w.prefix ++ "1/4";
    const custom = w.prefix ++ "1/5";
    try t.expectEqual(52, (try c.call(counter, .accessible, "GetRole", &.{}))[0].u);
    try t.expectEqual(1, (try c.get(counter, .value, "CurrentValue")).d);
    try t.expect((try c.call(counter, .action, "DoAction", &.{V.int(0)}))[0].b);
    try t.expectEqual(ax.Action.increment, probe.last.?.action);
    try t.expectEqual(62, (try c.call(toggle, .accessible, "GetRole", &.{}))[0].u);
    const states = (try c.call(toggle, .accessible, "GetState", &.{}))[0].array.items;
    try t.expect(states[0].u & roles.State.pressed.bit() != 0);
    try t.expect(states[0].u & roles.State.checked.bit() == 0);
    try t.expect((try c.call(toggle, .action, "DoAction", &.{V.int(0)}))[0].b);
    try t.expectEqual(ax.Action.click, probe.last.?.action);
    const attrs = (try c.call(task, .accessible, "GetAttributes", &.{}))[0].array.items;
    var position = false;
    var size = false;
    for (attrs) |attr| {
        if (w.eq(attr.entry[0].s, "posinset")) position = w.eq(attr.entry[1].s, "1");
        if (w.eq(attr.entry[0].s, "setsize")) size = w.eq(attr.entry[1].s, "3");
    }
    try t.expect(position and size);
    try t.expectEqual(70, (try c.call(custom, .accessible, "GetRole", &.{}))[0].u);
    try t.expectEqualStrings("Timeline marker", (try c.call(custom, .accessible, "GetLocalizedRoleName", &.{}))[0].s);
    const progress = (try c.call(w.prefix ++ "1/6", .accessible, "GetState", &.{}))[0].array.items;
    try t.expect(progress[1].u & (roles.State.indeterminate.bit() >> 32) != 0);
    try t.expect(roles.selection(.menu) and roles.selection(.editable_combo_box));
    try t.expectEqualStrings("Spoken text", (try c.get(w.prefix ++ "1/7", .accessible, "Name")).s);
}
