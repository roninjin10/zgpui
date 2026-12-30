//! NSAccessibilityElement implementation for the Apache-2.0 Zig rewrite of
//! crates/gpui_platform_macos/src/window.rs (AccessKit macOS node.rs).
const std = @import("std");
const a = @import("../a11y.zig");
const ns = @import("native.zig");
const objc = ns.objc;
const roles = @import("roles.zig");
const tree = @import("snapshot.zig");
const Read = @import("adapter.zig").Read;
const Id = ns.Id;
const Sel = ns.Sel;
const Bool = ns.Bool;
const boolean = objc.fromBool;
const Range = ns.Range;
const Rect = ns.Rect;
const Point = ns.Point;

var registered: ?Id = null;

/// Called on the main thread only. The runtime owns the registered class for
/// the life of the process. The ivar contains no retained objects or pointers.
pub fn register() !Id {
    if (registered) |cls| return cls;
    const cls = ns.objc_allocateClassPair(objc.class("NSAccessibilityElement"), "ZGPUIAccessibilityElement", 0) orelse return error.ElementRegistrationFailed;
    errdefer ns.objc_disposeClassPair(cls);
    const ivar = "_zgpuiToken";
    if (!objc.toBool(ns.class_addIvar(cls, ivar, @sizeOf(tree.Token), @ctz(@as(usize, @alignOf(tree.Token))), "{ZGPUIToken=QQ}")))
        return error.ElementRegistrationFailed;
    @setEvalBranchQuota(30000);
    inline for (methods) |m| try objc.addMethod(cls, m.name, m.implementation, m.encoding);
    ns.objc_registerClassPair(cls);
    tree.token_offset = @intCast(ns.ivar_getOffset(ns.class_getInstanceVariable(cls, ivar).?));
    registered = cls;
    return cls;
}

const Capability = enum {
    general,
    set_focus,
    press,
    increment,
    decrement,
    menu,
    set_value,
    expanded,
    set_expanded,
    selected,
    pick,
    rows,
    tabs,
    text,
    read_text,
    select_text,
    replace,
    row_count,
    column_count,
    row_index,
    column_index,
    level,
    index,
    legacy,
};

fn allowed(read: Read, capability: Capability) bool {
    const e = read.entry;
    const n = e.node;
    const is_enabled = !n.disabled;
    return switch (capability) {
        .general => true,
        .set_focus => is_enabled and (n.supportsAction(.focus) or e.id == read.snapshot.update.focus),
        .press => is_enabled and n.supportsAction(.click),
        .increment => is_enabled and n.supportsAction(.increment),
        .decrement => is_enabled and n.supportsAction(.decrement),
        .menu => is_enabled and n.supportsAction(.show_context_menu),
        .set_value => is_enabled and e.writable(),
        .expanded => n.expanded != null,
        .set_expanded => is_enabled and (n.supportsAction(.expand) or n.supportsAction(.collapse)),
        .selected => roles.item(n.role),
        .pick => e.selectable() and n.supportsAction(.click),
        .rows => roles.rows(n.role),
        .tabs => n.role == .tab_list,
        .text => e.doc != null,
        .read_text => e.doc != null and !e.secure,
        .select_text => is_enabled and e.doc != null,
        .replace => is_enabled and n.supportsAction(.replace_selected_text),
        .row_count => n.row_count != null,
        .column_count => n.column_count != null,
        .row_index => n.row_index != null,
        .column_index => n.column_index != null,
        .index => n.position_in_set != null or n.row_index != null or n.column_index != null,
        .level => n.level != null,
        .legacy => n.keyboard_shortcut != null or n.access_key != null or n.size_of_set != null or n.position_in_set != null or n.numeric_value_step != null or n.level != null,
    };
}

const Method = struct {
    name: [:0]const u8,
    implementation: *const anyopaque,
    encoding: [:0]const u8,
    capability: Capability,
};

fn encode(comptime T: type) []const u8 {
    return switch (T) {
        void => "v",
        Id, ?Id => "@",
        Sel => ":",
        Bool => objc.bool_encoding,
        isize => "q",
        Point => "{CGPoint=dd}",
        Rect => "{CGRect={CGPoint=dd}{CGSize=dd}}",
        Range => "{_NSRange=QQ}",
        else => @compileError("unsupported Objective-C type " ++ @typeName(T)),
    };
}

fn method(comptime name: [:0]const u8, comptime f: anytype, capability: Capability) Method {
    const info = @typeInfo(@TypeOf(f)).@"fn";
    comptime std.debug.assert(std.mem.countScalar(u8, name, ':') + 2 == info.param_types.len);
    const arg = if (info.param_types.len == 3) encode(info.param_types[2].?) else "";
    return .{ .name = name, .implementation = @ptrCast(&f), .encoding = encode(info.return_type.?) ++ "@:" ++ arg, .capability = capability };
}

// Use the same table for runtime registration and action discovery so AppKit
// cannot advertise a setter that the current element does not support.
const methods = blk: {
    @setEvalBranchQuota(40000);
    break :blk [_]Method{
        method("isAccessibilitySelectorAllowed:", selectorAllowed, .general),
        method("isAccessibilityElement", isElement, .general),
        method("accessibilityNotifiesWhenDestroyed", notifies, .general),
        method("accessibilityParent", parent, .general),
        method("accessibilityWindow", window, .general),
        method("accessibilityTopLevelUIElement", window, .general),
        method("accessibilityChildren", collection(.children), .general),
        method("accessibilityChildrenInNavigationOrder", collection(.children), .general),
        method("accessibilitySelectedChildren", collection(.selected), .rows),
        method("accessibilityRows", collection(.rows), .rows),
        method("accessibilitySelectedRows", collection(.selected), .rows),
        method("accessibilityTabs", collection(.tabs), .tabs),
        method("accessibilityFrame", frame, .general),
        method("accessibilityHitTest:", hitTest, .general),
        method("accessibilityRole", role, .general),
        method("accessibilitySubrole", subrole, .general),
        method("accessibilityRoleDescription", roleDescription, .general),
        method("accessibilityIdentifier", identifier, .general),
        method("accessibilityTitle", title, .general),
        method("accessibilityLabel", label, .general),
        method("accessibilityHelp", help, .general),
        method("accessibilityPlaceholderValue", placeholder, .general),
        method("accessibilityValue", value, .general),
        method("accessibilityMinValue", minimum, .general),
        method("accessibilityMaxValue", maximum, .general),
        method("accessibilityOrientation", orientation, .general),
        method("accessibilityIndex", index, .index),
        method("accessibilityDisclosureLevel", level, .level),
        method("accessibilityRowCount", count("row_count"), .row_count),
        method("accessibilityColumnCount", count("column_count"), .column_count),
        method("accessibilityRowIndexRange", axisRange("row_index"), .row_index),
        method("accessibilityColumnIndexRange", axisRange("column_index"), .column_index),
        method("isAccessibilityProtectedContent", protected, .general),
        method("isAccessibilityEnabled", enabled, .general),
        method("isAccessibilityFocused", focused, .general),
        method("isAccessibilitySelected", selected, .selected),
        method("isAccessibilityExpanded", expanded, .expanded),
        method("isAccessibilityDisclosed", expanded, .expanded),
        method("setAccessibilityFocused:", setFocused, .set_focus),
        method("setAccessibilitySelected:", setSelected, .pick),
        method("setAccessibilityExpanded:", setExpanded, .set_expanded),
        method("setAccessibilityDisclosed:", setExpanded, .set_expanded),
        method("setAccessibilityValue:", setValue, .set_value),
        method("accessibilityPerformPress", perform(.click, .press), .press),
        method("accessibilityPerformPick", perform(.click, .pick), .pick),
        method("accessibilityPerformIncrement", perform(.increment, .increment), .increment),
        method("accessibilityPerformDecrement", perform(.decrement, .decrement), .decrement),
        method("accessibilityPerformShowMenu", perform(.show_context_menu, .menu), .menu),
        method("accessibilityActionNames", actionNames, .general),
        method("accessibilityPerformAction:", performAction, .general),
        method("accessibilityAttributeNames", attributeNames, .legacy),
        method("accessibilityAttributeValue:", attributeValue, .legacy),
        method("accessibilityNumberOfCharacters", characterCount, .text),
        method("accessibilityVisibleCharacterRange", visibleRange, .text),
        method("accessibilitySelectedTextRange", selectedRange, .text),
        method("accessibilitySelectedText", selectedText, .read_text),
        method("accessibilityInsertionPointLineNumber", insertionLine, .text),
        method("accessibilityLineForIndex:", lineForIndex, .text),
        method("accessibilityRangeForLine:", rangeForLine, .text),
        method("accessibilityRangeForIndex:", rangeForIndex, .text),
        method("accessibilityStyleRangeForIndex:", styleRange, .text),
        method("accessibilityRangeForPosition:", rangeForPosition, .text),
        method("accessibilityFrameForRange:", frameForRange, .text),
        method("accessibilityStringForRange:", stringForRange, .read_text),
        method("accessibilityAttributedStringForRange:", attributedString, .read_text),
        method("setAccessibilitySelectedTextRange:", setRange, .select_text),
        method("setAccessibilitySelectedText:", replaceText, .replace),
    };
};

fn selectorAllowed(this: Id, _: Sel, selector: Sel) callconv(.c) Bool {
    const read = Read.resolve(this) orelse return boolean(false);
    defer read.deinit();
    const name = std.mem.span(ns.sel_getName(selector));
    for (&methods) |*m| {
        if (std.mem.eql(u8, m.name, name)) return boolean(allowed(read, m.capability));
    }
    return boolean(false);
}

fn isElement(this: Id, _: Sel) callconv(.c) Bool {
    const read = Read.resolve(this) orelse return boolean(false);
    defer read.deinit();
    return boolean(true);
}

fn notifies(_: Id, _: Sel) callconv(.c) Bool {
    return boolean(true);
}

fn parent(this: Id, _: Sel) callconv(.c) ?Id {
    const read = Read.resolve(this) orelse return null;
    defer read.deinit();
    if (read.entry.parent) |i| return ns.borrowed(read.snapshot.entries[i].object.?);
    return read.host(true);
}

fn window(this: Id, _: Sel) callconv(.c) ?Id {
    const read = Read.resolve(this) orelse return null;
    defer read.deinit();
    return read.host(false);
}

fn collection(comptime mode: tree.Snapshot.Collection) fn (Id, Sel) callconv(.c) ?Id {
    return struct {
        fn get(this: Id, _: Sel) callconv(.c) ?Id {
            const read = Read.resolve(this) orelse return null;
            defer read.deinit();
            return read.snapshot.collection(read.entry, mode);
        }
    }.get;
}

fn frame(this: Id, _: Sel) callconv(.c) Rect {
    const read = Read.resolve(this) orelse return .{};
    defer read.deinit();
    const g = read.geometry();
    if (read.entry.node.bounds) |rect| return g.frame(rect);
    if (read.entry.id == read.snapshot.update.tree.root) return g.frame(.{ .x1 = g.size.width, .y1 = g.size.height });
    return .{};
}

fn hitTest(this: Id, _: Sel, point: Point) callconv(.c) ?Id {
    const read = Read.resolve(this) orelse return null;
    defer read.deinit();
    const p = read.geometry().devicePoint(point) orelse return null;
    return ns.borrowed(read.snapshot.hit(read.entry, p) orelse return null);
}

fn role(this: Id, _: Sel) callconv(.c) ?Id {
    const read = Read.resolve(this) orelse return roles.constant("UnknownRole");
    defer read.deinit();
    return roles.nativeRole(read.entry.node);
}

fn subrole(this: Id, _: Sel) callconv(.c) ?Id {
    const read = Read.resolve(this) orelse return roles.constant("UnknownSubrole");
    defer read.deinit();
    return roles.subrole(read.entry.node);
}

fn roleDescription(this: Id, _: Sel) callconv(.c) ?Id {
    const read = Read.resolve(this) orelse return null;
    defer read.deinit();
    const n = read.entry.node;
    if (n.role_description) |v| return ns.string(v);
    return ns.NSAccessibilityRoleDescription(roles.nativeRole(n) orelse return null, roles.subrole(n));
}

fn identifier(this: Id, _: Sel) callconv(.c) ?Id {
    const read = Read.resolve(this) orelse return null;
    defer read.deinit();
    return ns.string(read.entry.node.author_id);
}

fn title(this: Id, _: Sel) callconv(.c) ?Id {
    const read = Read.resolve(this) orelse return null;
    defer read.deinit();
    return ns.string(read.entry.title);
}

fn label(this: Id, _: Sel) callconv(.c) ?Id {
    const read = Read.resolve(this) orelse return null;
    defer read.deinit();
    return ns.string(read.entry.label());
}

fn help(this: Id, _: Sel) callconv(.c) ?Id {
    const read = Read.resolve(this) orelse return null;
    defer read.deinit();
    return ns.string(read.entry.node.description orelse read.entry.node.tooltip);
}

fn placeholder(this: Id, _: Sel) callconv(.c) ?Id {
    const read = Read.resolve(this) orelse return null;
    defer read.deinit();
    return ns.string(read.entry.placeholder());
}

fn value(this: Id, _: Sel) callconv(.c) ?Id {
    const read = Read.resolve(this) orelse return null;
    defer read.deinit();
    return switch (read.entry.value()) {
        .none => null,
        .string => |s| ns.string(s),
        .number => |n| ns.number(n),
        .boolean => |v| ns.send(?Id, objc.class("NSNumber"), "numberWithBool:", .{boolean(v)}),
    };
}

fn minimum(this: Id, _: Sel) callconv(.c) ?Id {
    const read = Read.resolve(this) orelse return null;
    defer read.deinit();
    return ns.number(read.entry.node.min_numeric_value);
}
fn maximum(this: Id, _: Sel) callconv(.c) ?Id {
    const read = Read.resolve(this) orelse return null;
    defer read.deinit();
    return ns.number(read.entry.node.max_numeric_value);
}

fn orientation(this: Id, _: Sel) callconv(.c) isize {
    const read = Read.resolve(this) orelse return 0;
    defer read.deinit();
    const n = read.entry.node;
    const axis = n.orientation orelse switch (n.role) {
        .list_box => a.Orientation.vertical,
        .tab_list => a.Orientation.horizontal,
        else => return 0,
    };
    return if (axis == .vertical) 1 else 2;
}

fn integer(n: usize) isize {
    return @intCast(@min(n, std.math.maxInt(isize)));
}
fn index(this: Id, _: Sel) callconv(.c) isize {
    const read = Read.resolve(this) orelse return 0;
    defer read.deinit();
    const n = read.entry.node;
    return integer(n.position_in_set orelse n.row_index orelse n.column_index orelse 0);
}
fn level(this: Id, _: Sel) callconv(.c) isize {
    const read = Read.resolve(this) orelse return 0;
    defer read.deinit();
    return integer((read.entry.node.level orelse 0) -| 1);
}
fn count(comptime field: []const u8) fn (Id, Sel) callconv(.c) isize {
    return struct {
        fn get(this: Id, _: Sel) callconv(.c) isize {
            const read = Read.resolve(this) orelse return 0;
            defer read.deinit();
            return integer(@field(read.entry.node, field) orelse 0);
        }
    }.get;
}
fn axisRange(comptime field: []const u8) fn (Id, Sel) callconv(.c) Range {
    return struct {
        fn get(this: Id, _: Sel) callconv(.c) Range {
            const read = Read.resolve(this) orelse return .{};
            defer read.deinit();
            return .{ .location = @field(read.entry.node, field) orelse return .{}, .length = 1 };
        }
    }.get;
}

fn enabled(this: Id, _: Sel) callconv(.c) Bool {
    const read = Read.resolve(this) orelse return boolean(false);
    defer read.deinit();
    return boolean(!read.entry.node.disabled);
}
fn protected(this: Id, _: Sel) callconv(.c) Bool {
    const read = Read.resolve(this) orelse return boolean(false);
    defer read.deinit();
    return boolean(read.entry.secure);
}
fn focused(this: Id, _: Sel) callconv(.c) Bool {
    const read = Read.resolve(this) orelse return boolean(false);
    defer read.deinit();
    return boolean(read.snapshot.focus() == read.entry);
}
fn selected(this: Id, _: Sel) callconv(.c) Bool {
    const read = Read.resolve(this) orelse return boolean(false);
    defer read.deinit();
    return boolean(read.entry.selectable() and read.entry.node.selected == true);
}
fn expanded(this: Id, _: Sel) callconv(.c) Bool {
    const read = Read.resolve(this) orelse return boolean(false);
    defer read.deinit();
    return boolean(read.entry.node.expanded orelse false);
}

fn perform(comptime action: a.Action, comptime cap: Capability) fn (Id, Sel) callconv(.c) Bool {
    return struct {
        fn invoke(this: Id, _: Sel) callconv(.c) Bool {
            const read = Read.resolve(this) orelse return boolean(false);
            defer read.deinit();
            return boolean(allowed(read, cap) and read.dispatch(read.entry, action, null));
        }
    }.invoke;
}

fn setFocused(this: Id, _: Sel, requested: Bool) callconv(.c) void {
    const read = Read.resolve(this) orelse return;
    defer read.deinit();
    if (objc.toBool(requested)) {
        if (allowed(read, .set_focus)) _ = read.dispatch(read.entry, .focus, null);
    } else if (read.entry.node.supportsAction(.blur)) {
        _ = read.dispatch(read.entry, .blur, null);
    } else {
        const root = &read.snapshot.entries[read.snapshot.root];
        if (root.node.supportsAction(.focus) or root.id == read.snapshot.update.focus)
            _ = read.dispatch(root, .focus, null);
    }
}

fn setExpanded(this: Id, _: Sel, requested: Bool) callconv(.c) void {
    const read = Read.resolve(this) orelse return;
    defer read.deinit();
    const want = objc.toBool(requested);
    const action: a.Action = if (want) .expand else .collapse;
    if (read.entry.node.expanded != want and read.entry.node.supportsAction(action))
        _ = read.dispatch(read.entry, action, null);
}

fn setSelected(this: Id, _: Sel, requested: Bool) callconv(.c) void {
    const read = Read.resolve(this) orelse return;
    defer read.deinit();
    if (allowed(read, .pick) and read.entry.node.selected != objc.toBool(requested))
        _ = read.dispatch(read.entry, .click, null);
}

fn setValue(this: Id, _: Sel, object: ?Id) callconv(.c) void {
    const v = object orelse return;
    const read = Read.resolve(this) orelse return;
    defer read.deinit();
    if (!allowed(read, .set_value)) return;
    if (objc.flag(v, "isKindOfClass:", .{objc.class("NSString")})) {
        _ = read.dispatch(read.entry, .set_value, .{ .value = objc.utf8(v) orelse return });
    } else if (objc.flag(v, "isKindOfClass:", .{objc.class("NSNumber")})) {
        _ = read.dispatch(read.entry, .set_value, .{ .numeric_value = ns.send(f64, v, "doubleValue", .{}) });
    }
}

const legacy_actions = [_]struct { name: []const u8, action: a.Action }{
    .{ .name = "AXScrollToVisible", .action = .scroll_into_view },
    .{ .name = "AXScrollUpByPage", .action = .scroll_up },
    .{ .name = "AXScrollDownByPage", .action = .scroll_down },
    .{ .name = "AXScrollLeftByPage", .action = .scroll_left },
    .{ .name = "AXScrollRightByPage", .action = .scroll_right },
    .{ .name = "AXShowTooltip", .action = .show_tooltip },
    .{ .name = "AXHideTooltip", .action = .hide_tooltip },
};

fn actionNames(this: Id, _: Sel) callconv(.c) ?Id {
    const array = ns.send(?Id, objc.class("NSMutableArray"), "array", .{}) orelse return null;
    const read = Read.resolve(this) orelse return array;
    defer read.deinit();
    if (!read.entry.node.disabled) {
        for (legacy_actions) |item| {
            if (read.entry.node.supportsAction(item.action))
                ns.send(void, array, "addObject:", .{ns.string(item.name) orelse continue});
        }
    }
    return array;
}

fn performAction(this: Id, _: Sel, action_name: ?Id) callconv(.c) void {
    const read = Read.resolve(this) orelse return;
    defer read.deinit();
    const name = objc.utf8(action_name orelse return) orelse return;
    for (legacy_actions) |item| {
        if (!std.mem.eql(u8, name, item.name) or !read.entry.node.supportsAction(item.action)) continue;
        const data: ?a.ActionData = switch (item.action) {
            .scroll_up, .scroll_down, .scroll_left, .scroll_right => .{ .scroll_unit = .page },
            else => null,
        };
        _ = read.dispatch(read.entry, item.action, data);
        return;
    }
}

// AppKit consults both the modern protocol and the informal protocol. Keep
// the latter limited to attributes with no corresponding modern selector.
const attributes = [_][]const u8{ "AXKeyShortcuts", "AXAccessKey", "AXSizeOfSet", "AXPositionInSet", "AXValueIncrement", "AXHeadingLevel" };
fn attribute(n: *const a.Node, i: usize) ?Id {
    const num = switch (i) {
        0 => return ns.string(n.keyboard_shortcut),
        1 => return ns.string(n.access_key),
        2 => n.size_of_set orelse return null,
        3 => (n.position_in_set orelse return null) +| 1,
        4 => return ns.number(n.numeric_value_step),
        5 => if (n.role == .heading) n.level orelse return null else return null,
        else => unreachable,
    };
    return ns.send(?Id, objc.class("NSNumber"), "numberWithUnsignedInteger:", .{num});
}

fn attributeNames(this: Id, _: Sel) callconv(.c) ?Id {
    const read = Read.resolve(this) orelse return null;
    defer read.deinit();
    const array = ns.send(?Id, objc.class("NSMutableArray"), "array", .{}) orelse return null;
    for (attributes, 0..) |name, i| {
        if (attribute(read.entry.node, i) != null) ns.send(void, array, "addObject:", .{ns.string(name) orelse continue});
    }
    return array;
}

fn attributeValue(this: Id, _: Sel, object: ?Id) callconv(.c) ?Id {
    const read = Read.resolve(this) orelse return null;
    defer read.deinit();
    const name = objc.utf8(object orelse return null) orelse return null;
    for (attributes, 0..) |key, i| {
        if (std.mem.eql(u8, name, key)) return attribute(read.entry.node, i);
    }
    return null;
}

fn characterCount(this: Id, _: Sel) callconv(.c) isize {
    const read = Read.resolve(this) orelse return 0;
    defer read.deinit();
    return integer((read.entry.doc orelse return 0).length());
}
fn visibleRange(this: Id, _: Sel) callconv(.c) Range {
    const read = Read.resolve(this) orelse return .{};
    defer read.deinit();
    const doc = read.entry.doc orelse return .{};
    return .{ .length = doc.length() };
}
fn selectedRange(this: Id, _: Sel) callconv(.c) Range {
    const read = Read.resolve(this) orelse return .{};
    defer read.deinit();
    return (read.entry.doc orelse return .{}).selection orelse .{};
}
fn selectedText(this: Id, _: Sel) callconv(.c) ?Id {
    const read = Read.resolve(this) orelse return null;
    defer read.deinit();
    if (!allowed(read, .read_text)) return null;
    const doc = read.entry.doc.?;
    return ns.string(doc.slice(doc.selection orelse return null));
}
fn insertionLine(this: Id, _: Sel) callconv(.c) isize {
    const read = Read.resolve(this) orelse return 0;
    defer read.deinit();
    return integer((read.entry.doc orelse return 0).insertion_line);
}
fn lineForIndex(this: Id, _: Sel, offset: isize) callconv(.c) isize {
    if (offset < 0) return 0;
    const read = Read.resolve(this) orelse return 0;
    defer read.deinit();
    return integer((read.entry.doc orelse return 0).lineForIndex(@intCast(offset)) orelse 0);
}
fn rangeForLine(this: Id, _: Sel, line: isize) callconv(.c) Range {
    if (line < 0) return .{};
    const read = Read.resolve(this) orelse return .{};
    defer read.deinit();
    const doc = read.entry.doc orelse return .{};
    const i: usize = @intCast(line);
    return if (i < doc.lines.len) doc.lines[i] else .{};
}
fn rangeForIndex(this: Id, _: Sel, offset: isize) callconv(.c) Range {
    if (offset < 0) return .{};
    const read = Read.resolve(this) orelse return .{};
    defer read.deinit();
    return (read.entry.doc orelse return .{}).rangeForIndex(@intCast(offset));
}
fn styleRange(this: Id, _: Sel, offset: isize) callconv(.c) Range {
    if (offset < 0) return .{};
    const read = Read.resolve(this) orelse return .{};
    defer read.deinit();
    const doc = read.entry.doc orelse return .{};
    // Portable runs carry no font, color, decoration or language changes.
    return if (offset <= doc.length()) .{ .length = doc.length() } else .{};
}
fn rangeForPosition(this: Id, _: Sel, screen: Point) callconv(.c) Range {
    const read = Read.resolve(this) orelse return .{};
    defer read.deinit();
    const doc = read.entry.doc orelse return .{};
    return doc.rangeForPosition(read.geometry().devicePoint(screen) orelse return .{});
}
fn frameForRange(this: Id, _: Sel, range: Range) callconv(.c) Rect {
    const read = Read.resolve(this) orelse return .{};
    defer read.deinit();
    const doc = read.entry.doc orelse return .{};
    return read.geometry().frame(doc.frame(range) orelse return .{});
}
fn stringForRange(this: Id, _: Sel, range: Range) callconv(.c) ?Id {
    const read = Read.resolve(this) orelse return null;
    defer read.deinit();
    if (!allowed(read, .read_text)) return null;
    return ns.string(read.entry.doc.?.slice(range));
}
fn attributedString(this: Id, cmd: Sel, range: Range) callconv(.c) ?Id {
    const text = stringForRange(this, cmd, range) orelse return null;
    const obj = ns.send(?Id, objc.class("NSAttributedString"), "alloc", .{}) orelse return null;
    return objc.autorelease(ns.send(?Id, obj, "initWithString:", .{text}) orelse return null);
}
fn setRange(this: Id, _: Sel, range: Range) callconv(.c) void {
    const read = Read.resolve(this) orelse return;
    defer read.deinit();
    const doc = read.entry.doc orelse return;
    _ = read.dispatch(read.entry, .set_text_selection, .{ .set_text_selection = doc.toSelection(range) orelse return });
}
fn replaceText(this: Id, _: Sel, object: ?Id) callconv(.c) void {
    const read = Read.resolve(this) orelse return;
    defer read.deinit();
    const text = object orelse return;
    if (allowed(read, .replace) and objc.flag(text, "isKindOfClass:", .{objc.class("NSString")}))
        _ = read.dispatch(read.entry, .replace_selected_text, .{ .value = objc.utf8(text) orelse return });
}
