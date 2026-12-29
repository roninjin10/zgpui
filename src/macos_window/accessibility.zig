//! Native accessibility adapter for the Zig rewrite of
//! gpui_platform_macos/src/window.rs and window/native_views.rs under
//! Apache-2.0. NSAccessibility queries activate the portable tree lazily.
//! VoiceOver can retain removed elements. Their weak slots become null
//! before any tree memory or window state goes away.
const std = @import("std");
const a = @import("../a11y.zig");
const n = @import("native.zig");
const W = @import("../macos_window.zig").MacWindow;
const Id = n.Id;
const Sel = n.Sel;
const send = n.send;
const Text = @import("accessibility_text.zig").Text;
extern fn NSAccessibilityPostNotification(obj: Id, notification: Id) void;
const Element = struct {
    owner: *W,
    id: a.NodeId,
    object: Id,
    parent: ?a.NodeId = null,
    fn drop(self: *Element) void {
        n.slot(Element, self.object).* = null;
        n.release(self.object);
        self.owner.allocator.destroy(self);
    }
    fn get(obj: Id) ?*Element {
        return n.slot(Element, obj).*;
    }
    fn node(self: *Element) ?*const a.Node {
        const tree = self.owner.accessibility.tree orelse return null;
        return tree.get(self.id);
    }
    fn text(self: *Element) ?Text {
        const tree = self.owner.accessibility.tree orelse return null;
        const root = self.node() orelse return null;
        if (root.text_selection == null and root.text_run == null and root.value == null) {
            switch (root.role) {
                .text_input, .multiline_text_input, .search_input, .editable_combo_box, .terminal, .label => {},
                else => return null,
            }
        }
        return Text.init(tree, self.id);
    }
    fn frame(self: *Element) n.Rect {
        const w = self.owner;
        const bounds = (self.node() orelse return .{}).bounds orelse return .{};
        const scale: f64 = w.scaleFactor();
        const size = n.frame(w.view).size;
        const local = n.Rect{
            .origin = .{ .x = bounds.x0 / scale, .y = size.height - bounds.y1 / scale },
            .size = .{ .width = (bounds.x1 - bounds.x0) / scale, .height = (bounds.y1 - bounds.y0) / scale },
        };
        const in_window = send(n.Rect, w.view, "convertRect:toView:", .{ local, n.nil });
        return send(n.Rect, w.window, "convertRectToScreen:", .{in_window});
    }
    fn perform(self: *Element, action: a.Action, data: ?a.ActionData) bool {
        const w = self.owner;
        const node_value = self.node() orelse return false;
        if (w.closed or node_value.disabled or !node_value.supportsAction(action)) return false;
        w.retain();
        defer w.release();
        if (w.accessibility.external) |cb| {
            cb.action(cb.context, .{ .target_node = self.id, .target_tree = w.accessibility.tree.?.tree_id, .action = action, .data = data });
            return true;
        }
        const cb = w.accessibility.callbacks orelse return false;
        cb.action(.{ .target_node = self.id, .target_tree = w.accessibility.tree.?.tree_id, .action = action, .data = data }) catch |err| {
            w.report(err);
            return false;
        };
        return true;
    }
};
const Map = std.AutoHashMapUnmanaged(a.NodeId, *Element);
pub const Adapter = struct {
    external: ?@import("../platform.zig").A11yCallbacks = null,
    callbacks: ?a.A11yCallbacks = null,
    tree: ?a.TreeUpdate = null,
    elements: Map = .empty,
    allocator: ?std.mem.Allocator = null,
    focused: bool = false,
    updating: bool = false,
    pub fn init(self: *Adapter, callbacks: a.A11yCallbacks) void {
        const cb = callbacks.clone();
        self.deinit();
        self.callbacks = cb;
    }
    pub fn initExternal(self: *Adapter, callbacks: @import("../platform.zig").A11yCallbacks) void {
        self.deinit();
        self.external = callbacks;
    }
    pub fn deinit(self: *Adapter) void {
        var iter = self.elements.valueIterator();
        while (iter.next()) |entry| n.slot(Element, entry.*.object).* = null;
        iter = self.elements.valueIterator();
        while (iter.next()) |entry| entry.*.drop();
        if (self.allocator) |alloc| self.elements.deinit(alloc);
        if (self.tree) |*tree| tree.deinit();
        if (self.callbacks) |*cb| cb.deinit();
        var external = self.external;
        self.* = .{};
        if (external) |*cb| cb.deinit();
    }
    fn activate(self: *Adapter, w: *W) !void {
        if (self.tree != null or self.updating) return;
        if (self.external) |cb| {
            self.updating = true;
            const result = cb.activation(cb.context);
            self.updating = false;
            var tree = result orelse return;
            defer tree.deinit();
            if (w.closed or self.external == null or cb.context != self.external.?.context) return;
            return self.replace(w, tree, false);
        }
        var cb = (self.callbacks orelse return).clone();
        defer cb.deinit();
        self.updating = true;
        var tree = cb.activation() catch |err| {
            self.updating = false;
            return err;
        };
        defer tree.deinit();
        self.updating = false;
        if (w.closed or self.callbacks == null or cb.state != self.callbacks.?.state) return;
        try self.replace(w, tree, false);
    }
    pub fn update(self: *Adapter, w: *W, tree: a.TreeUpdate) !void {
        if (self.tree == null or w.closed) return;
        try self.replace(w, tree, n.get(w.view, "window") != null);
    }
    fn replace(self: *Adapter, w: *W, tree: a.TreeUpdate, notify: bool) !void {
        if (self.updating) return error.ReentrantAccessibilityUpdate;
        self.updating = true;
        defer self.updating = false;
        if (tree.get(tree.tree.root) == null) return error.MissingRoot;
        var diff = try tree.diff(w.allocator, self.tree);
        defer diff.deinit();
        var next: Map = .empty;
        errdefer {
            var it = next.valueIterator();
            while (it.next()) |entry| if (!self.elements.contains(entry.*.id)) {
                entry.*.drop();
            };
            next.deinit(w.allocator);
        }
        try next.ensureTotalCapacity(w.allocator, @intCast(tree.nodes.len));
        for (tree.nodes) |entry| {
            const element = self.elements.get(entry.id) orelse blk: {
                const element = try w.allocator.create(Element);
                errdefer w.allocator.destroy(element);
                const obj = n.get(n.class("GPUIAccessibilityElement"), "new") orelse return error.AccessibilityUnavailable;
                element.* = .{ .owner = w, .id = entry.id, .object = obj };
                n.slot(Element, obj).* = element;
                break :blk element;
            };
            next.putAssumeCapacity(entry.id, element);
        }
        var iter = next.valueIterator();
        while (iter.next()) |entry| entry.*.parent = null;
        for (tree.nodes) |entry| for (entry.node.children) |id| {
            if (next.get(id)) |child| child.parent = entry.id;
        };
        var old = self.elements;
        self.elements = next;
        self.allocator = w.allocator;
        var previous = self.tree;
        self.tree = tree.clone();
        if (previous) |*old_tree| old_tree.deinit();
        for (diff.removed.items) |id| if (old.get(id)) |removed| {
            n.slot(Element, removed.object).* = null;
            if (notify) NSAccessibilityPostNotification(removed.object, n.string("AXUIElementDestroyed"));
            removed.drop();
        };
        old.deinit(w.allocator);
        if (!notify) return;
        if (diff.added.items.len != 0 or diff.removed.items.len != 0) NSAccessibilityPostNotification(w.view, n.string("AXLayoutChanged"));
        for (diff.changed.items) |id| if (self.object(id)) |obj| NSAccessibilityPostNotification(obj, n.string("AXValueChanged"));
        if (diff.focus_changed and self.focused) self.notifyFocus(w);
    }
    fn object(self: *Adapter, id: a.NodeId) ?Id {
        return (self.elements.get(id) orelse return null).object;
    }
    fn notifyFocus(self: *Adapter, w: *W) void {
        const tree = self.tree orelse return;
        NSAccessibilityPostNotification(if (self.focused) self.object(tree.focus) orelse w.view else w.window, n.string("AXFocusedUIElementChanged"));
    }
    pub fn focus(self: *Adapter, w: *W, value: bool) void {
        if (self.focused == value) return;
        self.focused = value;
        self.notifyFocus(w);
    }
    pub fn boundsChanged(self: *Adapter, w: *W) void {
        if (self.tree != null) NSAccessibilityPostNotification(w.view, n.string("AXLayoutChanged"));
    }
};

fn query(obj: Id, cmd: Sel) callconv(.c) ?Id {
    const w = W.acquire(obj) orelse return n.super(?Id, obj, n.class("NSView"), cmd, .{});
    defer w.release();
    const adapter = &w.accessibility;
    adapter.activate(w) catch |err| {
        w.report(err);
        return null;
    };
    const tree = adapter.tree orelse return n.super(?Id, obj, n.class("NSView"), cmd, .{});
    if (cmd == n.sel("accessibilityFocusedUIElement")) return if (adapter.focused) adapter.object(tree.focus) else null;
    return n.arrayOf(adapter.object(tree.tree.root) orelse return null);
}
fn hit(obj: Id, cmd: Sel, point: n.Point) callconv(.c) ?Id {
    const w = W.acquire(obj) orelse return null;
    defer w.release();
    const adapter = &w.accessibility;
    adapter.activate(w) catch |err| {
        w.report(err);
        return null;
    };
    const tree = adapter.tree orelse return n.super(?Id, obj, n.class("NSView"), cmd, .{point});
    // Tree nodes arrive in postorder. Descend into the frontmost child first.
    var current = adapter.elements.get(tree.tree.root) orelse return null;
    for (0..tree.nodes.len) |_| {
        const node = current.node() orelse break;
        var i = node.children.len;
        while (i > 0) {
            i -= 1;
            const child = adapter.elements.get(node.children[i]) orelse continue;
            const r = child.frame();
            if (point.x >= r.origin.x and point.y >= r.origin.y and point.x < r.origin.x + r.size.width and point.y < r.origin.y + r.size.height) {
                current = child;
                break;
            }
        } else break;
    }
    return current.object;
}
fn role(value: a.Role) [*:0]const u8 {
    return switch (value) {
        .button, .default_button => "AXButton",
        .radio_button, .tab => "AXRadioButton",
        .check_box, .@"switch" => "AXCheckBox",
        .link, .doc_back_link => "AXLink",
        .image, .graphics_symbol => "AXImage",
        .label, .text_run, .list_marker => "AXStaticText",
        .text_input, .search_input, .email_input, .password_input, .phone_number_input, .url_input, .number_input, .date_input, .time_input, .month_input, .week_input, .date_time_input => "AXTextField",
        .multiline_text_input, .terminal => "AXTextArea",
        .combo_box, .editable_combo_box => "AXComboBox",
        .list, .list_box, .list_grid => "AXList",
        .list_item, .tree_item, .row, .layout_table_row => "AXRow",
        .table, .grid, .layout_table => "AXTable",
        .cell, .grid_cell, .layout_table_cell, .column_header, .row_header => "AXCell",
        .tree, .tree_grid => "AXOutline",
        .slider => "AXSlider",
        .spin_button => "AXIncrementor",
        .progress_indicator, .meter => "AXProgressIndicator",
        .menu, .menu_list_popup => "AXMenu",
        .menu_item, .menu_item_check_box, .menu_item_radio => "AXMenuItem",
        .menu_bar => "AXMenuBar",
        .tab_list => "AXTabGroup",
        .toolbar => "AXToolbar",
        .scroll_view => "AXScrollArea",
        .scroll_bar => "AXScrollBar",
        .splitter => "AXSplitter",
        .window, .dialog, .alert_dialog => "AXWindow",
        .heading => "AXHeading",
        .disclosure_triangle => "AXDisclosureTriangle",
        .web_view, .root_web_area => "AXWebArea",
        .color_well => "AXColorWell",
        .radio_group => "AXRadioGroup",
        else => "AXGroup",
    };
}
fn string(value: ?[]const u8) ?Id {
    return n.ns(value orelse return null) catch null;
}
fn property(obj: Id, cmd: Sel) callconv(.c) ?Id {
    const item = Element.get(obj) orelse return null;
    const node = item.node() orelse return null;
    const w = item.owner;
    const adapter = &w.accessibility;
    if (cmd == n.sel("accessibilityRole")) return n.string(role(node.role));
    if (cmd == n.sel("accessibilityRoleDescription")) return string(node.role_description) orelse n.super(?Id, obj, n.class("NSAccessibilityElement"), cmd, .{});
    if (cmd == n.sel("accessibilityLabel") or cmd == n.sel("accessibilityTitle")) return string(node.label);
    if (cmd == n.sel("accessibilityHelp")) return string(node.description orelse node.tooltip);
    if (cmd == n.sel("accessibilityPlaceholderValue")) return string(node.placeholder);
    if (cmd == n.sel("accessibilityIdentifier")) return string(node.author_id);
    if (cmd == n.sel("accessibilityParent")) return if (item.parent) |id| adapter.object(id) else w.view;
    if (cmd == n.sel("accessibilityWindow") or cmd == n.sel("accessibilityTopLevelUIElement")) return w.window;
    if (cmd == n.sel("accessibilityChildren")) {
        const children = n.get(n.class("NSMutableArray"), "array").?;
        for (node.children) |id| if (adapter.object(id)) |child| send(void, children, "addObject:", .{child});
        return children;
    }
    if (cmd == n.sel("accessibilitySubrole")) return switch (node.role) {
        .password_input => n.string("AXSecureTextField"),
        .search_input => n.string("AXSearchField"),
        .dialog, .alert_dialog => n.string("AXDialog"),
        .@"switch" => n.string("AXSwitch"),
        else => null,
    };
    if (cmd == n.sel("accessibilitySelectedText")) {
        const text = item.text() orelse return null;
        return text.substring(text.selected());
    }
    if (cmd == n.sel("accessibilityValue")) {
        if (node.role == .password_input) return null;
        if (node.toggled) |v| return send(Id, n.class("NSNumber"), "numberWithInteger:", .{@as(isize, @backingInt(v))});
        if (node.value) |v| return string(v);
        if (item.text()) |text| return text.string();
    }
    const numeric = if (cmd == n.sel("accessibilityMinValue")) node.min_numeric_value else if (cmd == n.sel("accessibilityMaxValue")) node.max_numeric_value else node.numeric_value;
    return send(Id, n.class("NSNumber"), "numberWithDouble:", .{numeric orelse return null});
}
fn elementFrame(obj: Id, _: Sel) callconv(.c) n.Rect {
    return (Element.get(obj) orelse return .{}).frame();
}
fn flag(obj: Id, cmd: Sel) callconv(.c) n.Bool {
    const item = Element.get(obj) orelse return n.boolean(false);
    const node = item.node() orelse return n.boolean(false);
    if (cmd == n.sel("isAccessibilityFocused")) return n.boolean(item.owner.accessibility.focused and item.owner.accessibility.tree.?.focus == item.id);
    if (cmd == n.sel("isAccessibilityEnabled")) return n.boolean(!node.disabled);
    if (cmd == n.sel("isAccessibilitySelected")) return n.boolean(node.selected orelse false);
    if (cmd == n.sel("isAccessibilityExpanded")) return n.boolean(node.expanded orelse false);
    return n.boolean(true);
}
fn actionFor(cmd: Sel) ?a.Action {
    if (cmd == n.sel("accessibilityPerformPress")) return .click;
    if (cmd == n.sel("accessibilityPerformIncrement")) return .increment;
    if (cmd == n.sel("accessibilityPerformDecrement")) return .decrement;
    if (cmd == n.sel("accessibilityPerformShowMenu")) return .show_context_menu;
    if (cmd == n.sel("setAccessibilityValue:")) return .set_value;
    if (cmd == n.sel("setAccessibilitySelectedText:")) return .replace_selected_text;
    if (cmd == n.sel("setAccessibilitySelectedTextRange:")) return .set_text_selection;
    if (cmd == n.sel("setAccessibilityFocused:")) return .focus;
    return null;
}
fn allowed(obj: Id, cmd: Sel, selector: Sel) callconv(.c) n.Bool {
    const element = Element.get(obj) orelse return n.boolean(false);
    const node = element.node() orelse return n.boolean(false);
    if (selector == n.sel("setAccessibilityExpanded:")) return n.boolean(!node.disabled and (node.supportsAction(.expand) or node.supportsAction(.collapse)));
    if (actionFor(selector)) |action| return n.boolean(!node.disabled and node.supportsAction(action));
    return n.super(n.Bool, obj, n.class("NSAccessibilityElement"), cmd, .{selector});
}
fn perform(obj: Id, cmd: Sel) callconv(.c) n.Bool {
    const item = Element.get(obj) orelse return n.boolean(false);
    return n.boolean(item.perform(actionFor(cmd) orelse return n.boolean(false), null));
}
fn setFlag(obj: Id, cmd: Sel, value: n.Bool) callconv(.c) void {
    const item = Element.get(obj) orelse return;
    const yes = value != n.boolean(false);
    const action: a.Action = if (cmd == n.sel("setAccessibilityFocused:")) (if (yes) .focus else .blur) else if (yes) .expand else .collapse;
    _ = item.perform(action, null);
}
fn setValue(obj: Id, _: Sel, value: ?Id) callconv(.c) void {
    const item = Element.get(obj) orelse return;
    if (n.is(value, "NSNumber")) {
        _ = item.perform(.set_value, .{ .numeric_value = send(f64, value.?, "doubleValue", .{}) });
    } else if (n.is(value, "NSString")) _ = item.perform(.set_value, .{ .value = n.bytes(value) });
}
fn integerProperty(obj: Id, cmd: Sel) callconv(.c) isize {
    const item = Element.get(obj) orelse return 0;
    const node = item.node() orelse return 0;
    if (cmd == n.sel("accessibilityOrientation")) return switch (node.orientation orelse return 0) {
        .vertical => 1,
        .horizontal => 2,
    };
    if (cmd == n.sel("accessibilityRowCount")) return std.math.cast(isize, node.row_count orelse 0) orelse 0;
    if (cmd == n.sel("accessibilityColumnCount")) return std.math.cast(isize, node.column_count orelse 0) orelse 0;
    if (cmd == n.sel("accessibilityIndex")) return std.math.cast(isize, node.row_index orelse node.column_index orelse node.position_in_set orelse 0) orelse 0;
    const text = item.text() orelse return 0;
    if (cmd == n.sel("accessibilityNumberOfCharacters")) return @intCast(text.length());
    return @intCast(text.line(text.selected().location) orelse 0);
}
fn textFor(obj: Id) ?Text {
    return (Element.get(obj) orelse return null).text();
}
fn characterRange(obj: Id, cmd: Sel) callconv(.c) n.Range {
    const text = textFor(obj) orelse return .{};
    if (cmd == n.sel("accessibilitySelectedTextRange")) return text.selected();
    return .{ .location = 0, .length = text.length() };
}
fn stringForRange(obj: Id, _: Sel, range: n.Range) callconv(.c) ?Id {
    return (textFor(obj) orelse return null).substring(range);
}
fn rangeForLine(obj: Id, _: Sel, line: isize) callconv(.c) n.Range {
    return (textFor(obj) orelse return .{}).rangeForLine(std.math.cast(usize, line) orelse return .{});
}
fn lineForIndex(obj: Id, _: Sel, index: isize) callconv(.c) isize {
    const text = textFor(obj) orelse return n.not_found;
    return @intCast(text.line(std.math.cast(usize, index) orelse return n.not_found) orelse return n.not_found);
}
fn selectText(obj: Id, _: Sel, range: n.Range) callconv(.c) void {
    const item = Element.get(obj) orelse return;
    const text = item.text() orelse return;
    _ = item.perform(.set_text_selection, .{ .set_text_selection = text.toSelection(range) orelse return });
}
fn replaceText(obj: Id, _: Sel, value: ?Id) callconv(.c) void {
    const item = Element.get(obj) orelse return;
    if (n.is(value, "NSString")) _ = item.perform(.replace_selected_text, .{ .value = n.bytes(value) });
}
pub fn addMethods(view: Id, element: Id) !void {
    try n.add(view, "accessibilityChildren", &query, "@@:");
    try n.add(view, "accessibilityFocusedUIElement", &query, "@@:");
    try n.add(view, "accessibilityHitTest:", &hit, "@@:" ++ n.point_encoding);
    try n.addSlot(element);
    for ([_][:0]const u8{
        "accessibilityOrientation",        "accessibilityIndex",                    "accessibilityRowCount", "accessibilityColumnCount",
        "accessibilityNumberOfCharacters", "accessibilityInsertionPointLineNumber",
    }) |selector| try n.add(element, selector, &integerProperty, "q@:");
    try n.add(element, "accessibilitySelectedText", &property, "@@:");
    try n.add(element, "accessibilitySubrole", &property, "@@:");
    try n.add(element, "accessibilitySelectedTextRange", &characterRange, n.range_encoding ++ "@:");
    try n.add(element, "accessibilityVisibleCharacterRange", &characterRange, n.range_encoding ++ "@:");
    try n.add(element, "accessibilityStringForRange:", &stringForRange, "@@:" ++ n.range_encoding);
    try n.add(element, "accessibilityLineForIndex:", &lineForIndex, "q@:q");
    try n.add(element, "accessibilityRangeForLine:", &rangeForLine, n.range_encoding ++ "@:q");
    try n.add(element, "setAccessibilitySelectedTextRange:", &selectText, "v@:" ++ n.range_encoding);
    try n.add(element, "setAccessibilitySelectedText:", &replaceText, "v@:@");
    for ([_][:0]const u8{
        "accessibilityRole",
        "accessibilityRoleDescription",
        "accessibilityLabel",
        "accessibilityTitle",
        "accessibilityHelp",
        "accessibilityIdentifier",
        "accessibilityPlaceholderValue",
        "accessibilityValue",
        "accessibilityMinValue",
        "accessibilityMaxValue",
        "accessibilityParent",
        "accessibilityWindow",
        "accessibilityTopLevelUIElement",
        "accessibilityChildren",
    }) |selector|
        try n.add(element, selector, &property, "@@:");
    try n.add(element, "accessibilityFrame", &elementFrame, n.rect_encoding ++ "@:");
    for ([_][:0]const u8{
        "isAccessibilityElement",
        "isAccessibilityEnabled",
        "isAccessibilitySelected",
        "isAccessibilityExpanded",
        "isAccessibilityFocused",
    }) |selector| try n.add(element, selector, &flag, n.b ++ "@:");
    for ([_][:0]const u8{
        "accessibilityPerformPress",
        "accessibilityPerformIncrement",
        "accessibilityPerformDecrement",
        "accessibilityPerformShowMenu",
    }) |selector| try n.add(element, selector, &perform, n.b ++ "@:");
    try n.add(element, "isAccessibilitySelectorAllowed:", &allowed, n.b ++ "@::");
    try n.add(element, "setAccessibilityFocused:", &setFlag, "v@:" ++ n.b);
    try n.add(element, "setAccessibilityExpanded:", &setFlag, "v@:" ++ n.b);
    try n.add(element, "setAccessibilityValue:", &setValue, "v@:@");
}
