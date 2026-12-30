//! Windows UI Automation bridge. Zig rewrite under Apache-2.0 of the
//! accesskit_windows adapter integration in crates/gpui_platform_windows/src/
//! window.rs and window/events.rs (zed-industries/gpui 8033604e).
//! COM marshals requests to the owning apartment. Providers keep stable node
//! identities and resolve them against the current immutable TreeUpdate.
const std = @import("std");
const text_provider = @import("uia_text.zig");
const ax = @import("../a11y.zig");
const p = @import("../platform.zig");
const w = @import("win32.zig");
const Allocator = std.mem.Allocator;
const H = w.Handle;
const cc = w.cc;
const Guid = w.Guid;
const guid = Guid.parse;
const Id = ax.NodeId;
pub const unavailable: i32 = @bitCast(@as(u32, 0x80040201));
const disabled: i32 = @bitCast(@as(u32, 0x80040200));
pub const unsupported: i32 = @bitCast(@as(u32, 0x80040204));
const simple_id = guid("{d6dd68d1-86fd-4332-8666-9abedea2d24c}");
const fragment_id = guid("{f7063da8-8359-439c-9297-bbc5299a7d87}");
const root_id = guid("{620ce2a5-ab8f-40a9-86cb-de3c75599b58}");
const invoke_id = guid("{54fcb24b-e18e-47a2-b4d3-eccbe77599a2}");
const value_id = guid("{c7935180-6fb3-4201-b174-7df73adbf64a}");
const toggle_id = guid("{56d00bd0-c4f4-433c-a836-1a52a57e0892}");
const expand_id = guid("{d847d3a5-cab0-4a98-8c32-ecb45c59ad24}");
const range_id = guid("{36dc7aef-33e6-4691-afe1-2be7274b3d33}");
const scroll_item_id = guid("{2360c714-4bf1-4b26-ba65-9b21316127eb}");
const selection_item_id = guid("{2acad808-b2d4-452d-a407-91ff1ad167b2}");
extern "uiautomationcore" fn UiaReturnRawElementProvider(H, usize, isize, ?*Interface) callconv(cc) isize;
extern "uiautomationcore" fn UiaHostProviderFromHwnd(H, *?H) callconv(cc) i32;
extern "uiautomationcore" fn UiaRaiseAutomationEvent(*Interface, i32) callconv(cc) i32;
extern "uiautomationcore" fn UiaRaiseStructureChangedEvent(*Interface, i32, ?[*]i32, i32) callconv(cc) i32;
extern "uiautomationcore" fn UiaRaiseAutomationPropertyChangedEvent(*Interface, i32, Variant, Variant) callconv(cc) i32;
pub extern "oleaut32" fn SysAllocStringLen([*]const u16, u32) callconv(cc) ?[*:0]u16;
pub extern "oleaut32" fn SysFreeString(?[*:0]u16) callconv(cc) void;
pub extern "oleaut32" fn SafeArrayCreateVector(u16, i32, u32) callconv(cc) ?H;
pub extern "oleaut32" fn SafeArrayPutElement(H, *const i32, *const anyopaque) callconv(cc) i32;
pub extern "oleaut32" fn SafeArrayDestroy(H) callconv(cc) i32;
const Rect = extern struct { left: f64 = 0, top: f64 = 0, width: f64 = 0, height: f64 = 0 };
pub const Variant = extern struct {
    kind: u16 = 0,
    reserved: [3]u16 = @splat(0),
    data: extern union { number: i32, boolean: i16, string: ?[*:0]u16, double: f64, record: [2]usize } = .{ .record = .{ 0, 0 } },
    fn real(n: ?f64) Variant {
        return .{ .kind = 5, .data = .{ .double = n orelse return .{} } };
    }
    fn integer(n: i32) Variant {
        return .{ .kind = 3, .data = .{ .number = n } };
    }
    pub fn boolean(b: bool) Variant {
        return .{ .kind = 11, .data = .{ .boolean = if (b) -1 else 0 } };
    }
    fn text(a: Allocator, s: []const u8) !Variant {
        const wide = try std.unicode.utf8ToUtf16LeAlloc(a, s);
        defer a.free(wide);
        const value = SysAllocStringLen(wide.ptr, std.math.cast(u32, wide.len) orelse return error.OutOfMemory) orelse return error.OutOfMemory;
        return .{ .kind = 8, .data = .{ .string = value } };
    }
    fn clear(self: Variant) void {
        if (self.kind == 8) SysFreeString(self.data.string);
    }
};
fn roleId(role: ax.Role) i32 {
    return switch (role) {
        .button, .default_button => 50000,
        .check_box, .@"switch" => 50002,
        .combo_box, .editable_combo_box => 50003,
        .text_input, .multiline_text_input, .search_input, .password_input, .phone_number_input, .email_input, .url_input, .number_input, .date_input, .date_time_input, .month_input, .time_input, .week_input => 50004,
        .link => 50005,
        .image => 50006,
        .list_item, .list_box_option, .menu_list_option => 50007,
        .list, .list_box => 50008,
        .menu => 50009,
        .menu_bar => 50010,
        .menu_item, .menu_item_check_box, .menu_item_radio => 50011,
        .progress_indicator, .meter => 50012,
        .radio_button => 50013,
        .scroll_bar => 50014,
        .slider => 50015,
        .spin_button => 50016,
        .status => 50017,
        .tab_list => 50018,
        .tab => 50019,
        .label, .text_run, .heading, .paragraph, .caption => 50020,
        .toolbar => 50021,
        .tooltip => 50022,
        .tree => 50023,
        .tree_item => 50024,
        .group, .radio_group, .generic_container => 50026,
        .splitter => 50027,
        .grid, .tree_grid => 50028,
        .row, .cell, .grid_cell => 50029,
        .document, .web_view, .root_web_area, .pdf_root => 50030,
        .window, .dialog, .alert_dialog => 50032,
        .pane, .scroll_view => 50033,
        .header => 50034,
        .column_header, .row_header => 50035,
        .table => 50036,
        .title_bar => 50037,
        else => 50025,
    };
}
fn relative(tree: ax.TreeUpdate, id: Id, direction: i32) ?Id {
    const node = tree.get(id) orelse return null;
    switch (direction) {
        3, 4 => return if (node.children.len == 0) null else if (direction == 3) node.children[0] else node.children[node.children.len - 1],
        0, 1, 2 => for (tree.nodes) |entry| {
            const children = entry.node.children;
            const index = std.mem.indexOfScalar(Id, children, id) orelse continue;
            return switch (direction) {
                0 => entry.id,
                1 => if (index + 1 < children.len) children[index + 1] else null,
                else => if (index == 0) null else children[index - 1],
            };
        },
        else => {},
    }
    return null;
}
// Text runs under a password control must not be exported independently
// through fragment navigation, hit tests, retained providers or UIA events.
// The builder publishes children in contiguous postorder before their parent.
const Privacy = struct {
    const Interval = struct { first: usize, end: usize };
    regions: std.ArrayList(Interval) = .empty,
    deny_all: bool = false,

    fn init(a: Allocator, tree: ax.TreeUpdate) Privacy {
        var result: Privacy = .{};
        for (tree.nodes, 0..) |entry, i| {
            if (entry.node.role != .password_input or entry.node.children.len == 0) continue;
            var first = i;
            while (tree.nodes[first].node.children.len > 0) {
                const child = tree.indexOf(tree.nodes[first].node.children[0]) orelse return result.failClosed(a);
                if (child >= first) return result.failClosed(a);
                first = child;
            }
            result.regions.append(a, .{ .first = first, .end = i }) catch return result.failClosed(a);
        }
        return result;
    }
    fn failClosed(self: *Privacy, a: Allocator) Privacy {
        self.deinit(a);
        return .{ .deny_all = true };
    }
    fn deinit(self: *Privacy, a: Allocator) void {
        self.regions.deinit(a);
    }
    fn hidden(self: Privacy, tree: ax.TreeUpdate, id: Id) bool {
        if (self.deny_all) return true;
        if (self.regions.items.len == 0) return false;
        const index = tree.indexOf(id) orelse return true;
        for (self.regions.items) |r| if (r.first <= index and index < r.end) return true;
        return false;
    }
};
pub const Bridge = struct {
    allocator: Allocator,
    hwnd: ?H,
    refs: std.atomic.Value(u32) = .init(1),
    callbacks: p.A11yCallbacks,
    tree: ?ax.TreeUpdate = null,
    privacy: Privacy = .{},
    focused: bool = false,
    activating: bool = false,
    pending_focus: ?bool = null,
    pub fn init(a: Allocator, h: H, callbacks: p.A11yCallbacks) !*Bridge {
        const self = try a.create(Bridge);
        self.* = .{ .allocator = a, .hwnd = h, .callbacks = callbacks, .focused = w.GetForegroundWindow() == h };
        return self;
    }
    fn retain(self: *Bridge) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }
    pub fn release(self: *Bridge) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            if (self.tree) |*tree| tree.deinit();
            self.privacy.deinit(self.allocator);
            self.callbacks.deinit();
            self.allocator.destroy(self);
        }
    }
    pub fn disconnect(self: *Bridge) void {
        const h = self.hwnd orelse return;
        self.hwnd = null;
        if (self.tree != null) {
            _ = UiaReturnRawElementProvider(h, 0, 0, null);
            self.callbacks.deactivation(self.callbacks.context);
        }
        self.release();
    }
    pub fn getObject(self: *Bridge, wp: usize, lp: isize) ?isize {
        const object: i32 = @truncate(lp);
        if ((object != -25 and object != -4) or self.activating or self.hwnd == null) return null;
        self.retain();
        defer self.release();
        if (self.tree == null) {
            self.activating = true;
            const initial = self.callbacks.activation(self.callbacks.context);
            self.activating = false;
            // Activation may pump WM_DESTROY or replace the adapter. In that
            // case disconnect saw no tree yet. Balance successful activation
            // before releasing its capture, without publishing a dead root.
            if (self.hwnd == null) {
                if (initial) |tree| {
                    p.discard(tree);
                    self.callbacks.deactivation(self.callbacks.context);
                }
                return null;
            }
            self.tree = initial;
            if (self.tree) |tree| self.privacy = .init(self.allocator, tree);
            if (self.pending_focus) |focused| {
                self.pending_focus = null;
                self.focus(focused);
            }
        }
        const h = self.hwnd orelse return null;
        const tree = self.tree orelse return null;
        const provider = Provider.create(self, tree.tree.root) catch return null;
        defer _ = Interface.drop(&provider.simple);
        return UiaReturnRawElementProvider(h, wp, lp, &provider.simple);
    }
    pub fn focus(self: *Bridge, focused: bool) void {
        if (self.activating) {
            self.pending_focus = focused;
            return;
        }
        if (self.focused == focused) return;
        self.focused = focused;
        if (focused) self.raiseFocus();
    }
    fn raiseFocus(self: *Bridge) void {
        const tree = self.tree orelse return;
        if (!self.focused or self.hwnd == null) return;
        if (self.privacy.hidden(tree, tree.focus)) return;
        const provider = Provider.create(self, tree.focus) catch return;
        defer _ = Interface.drop(&provider.simple);
        _ = UiaRaiseAutomationEvent(&provider.simple, 20005);
    }
    pub fn update(self: *Bridge, next: ax.TreeUpdate) void {
        var old = self.tree orelse return p.discard(next);
        self.retain();
        defer self.release();
        var previous_privacy = self.privacy;
        defer previous_privacy.deinit(self.allocator);
        self.privacy = .init(self.allocator, next);
        self.tree = next;
        defer old.deinit();
        // Event delivery pumps messages. Pin both frames and publish the new
        // tree before calling UIA so nested WM_GETOBJECT sees coherent data.
        var snapshot = next.clone();
        defer snapshot.deinit();
        var structure = old.nodes.len != next.nodes.len;
        for (snapshot.nodes) |entry| {
            if (self.hwnd == null or self.tree.?.storage != snapshot.storage) return;
            const prev = old.get(entry.id) orelse {
                structure = true;
                continue;
            };
            if (self.privacy.hidden(snapshot, entry.id) or previous_privacy.hidden(old, entry.id)) continue;
            const node = &entry.node;
            if (!std.mem.eql(Id, node.children, prev.children) or node.role != prev.role) structure = true;
            const selection_changed = !std.meta.eql(node.text_selection, prev.text_selection);
            const text_changed = !sameText(node.value, prev.value);
            if ((selection_changed or text_changed) and text_provider.supports(snapshot, entry.id)) {
                const source = Provider.create(self, entry.id) catch continue;
                defer _ = Interface.drop(&source.simple);
                if (text_changed) _ = UiaRaiseAutomationEvent(&source.simple, 20015);
                if (self.hwnd == null or self.tree.?.storage != snapshot.storage) return;
                if (selection_changed) _ = UiaRaiseAutomationEvent(&source.simple, 20014);
            }
            if (sameText(nameOf(node), nameOf(prev)) and sameText(node.value, prev.value) and
                node.disabled == prev.disabled and node.toggled == prev.toggled and
                node.expanded == prev.expanded and node.selected == prev.selected and
                node.numeric_value == prev.numeric_value) continue;
            const provider = Provider.create(self, entry.id) catch continue;
            defer _ = Interface.drop(&provider.simple);
            for ([_]i32{ 30005, 30010, 30045, 30047, 30086, 30070, 30079 }) |id| {
                if (self.hwnd == null or self.tree.?.storage != snapshot.storage) return;
                if (sameProperty(id, prev, node)) continue;
                const before = provider.property(id, prev) catch continue;
                defer before.clear();
                const after = provider.property(id, node) catch continue;
                defer after.clear();
                _ = UiaRaiseAutomationPropertyChangedEvent(&provider.simple, id, before, after);
            }
        }
        if (self.hwnd == null or self.tree.?.storage != snapshot.storage) return;
        if (structure) {
            const provider = Provider.create(self, snapshot.tree.root) catch return;
            defer _ = Interface.drop(&provider.simple);
            _ = UiaRaiseStructureChangedEvent(&provider.simple, 2, null, 0);
        }
        if (old.focus != snapshot.focus) self.raiseFocus();
    }
};
fn nameOf(node: *const ax.Node) ?[]const u8 {
    // A text box's editable value is a separate property. In particular a
    // password must never become an accessible name or a change notification.
    return node.label orelse switch (node.role) {
        .text_run, .label, .paragraph, .heading, .caption, .list_marker => node.value,
        else => null,
    };
}
fn sameText(a: ?[]const u8, b: ?[]const u8) bool {
    return std.mem.eql(u8, a orelse "", b orelse "");
}
fn sameProperty(id: i32, a: *const ax.Node, b: *const ax.Node) bool {
    return switch (id) {
        30005 => sameText(nameOf(a), nameOf(b)),
        30010 => a.disabled == b.disabled,
        30045 => sameText(a.value, b.value) or (a.role == .password_input and b.role == .password_input),
        30047 => a.numeric_value == b.numeric_value,
        30079 => a.selected == b.selected,
        30086 => a.toggled == b.toggled,
        30070 => a.expanded == b.expanded,
        else => false,
    };
}
pub const Provider = struct {
    const text_table = [_]*const anyopaque{ &Interface.query, &Interface.add, &Interface.drop, &text_provider.selection, &text_provider.visible, &text_provider.fromChild, &text_provider.fromPoint, &text_provider.documentRange, &text_provider.supportedSelection };
    bridge: *Bridge,
    id: Id,
    refs: std.atomic.Value(u32) = .init(1),
    simple: Interface,
    fragment: Interface,
    root: Interface,
    invoke: Interface,
    value: Interface,
    toggle: Interface,
    expand: Interface,
    range: Interface,
    scroll_item: Interface,
    selection_item: Interface,
    text: Interface,
    pub fn create(b: *Bridge, id: Id) !*Provider {
        const self = try b.allocator.create(Provider);
        b.retain();
        self.* = .{
            .bridge = b,
            .id = id,
            .simple = .{ .table = &Interface.simple_table, .owner = self },
            .fragment = .{ .table = &Interface.fragment_table, .owner = self },
            .root = .{ .table = &Interface.root_table, .owner = self },
            .invoke = .{ .table = &Interface.invoke_table, .owner = self },
            .value = .{ .table = &Interface.value_table, .owner = self },
            .toggle = .{ .table = &Interface.toggle_table, .owner = self },
            .expand = .{ .table = &Interface.expand_table, .owner = self },
            .range = .{ .table = &Interface.range_table, .owner = self },
            .scroll_item = .{ .table = &Interface.scroll_table, .owner = self },
            .selection_item = .{ .table = &Interface.selection_table, .owner = self },
            .text = .{ .table = &text_table, .owner = self },
        };
        return self;
    }
    pub fn node(self: *Provider) ?*const ax.Node {
        if (self.bridge.hwnd == null) return null;
        const tree = self.bridge.tree orelse return null;
        if (self.bridge.privacy.hidden(tree, self.id)) return null;
        return tree.get(self.id);
    }
    fn isRoot(self: *Provider) bool {
        return self.id == (self.bridge.tree orelse return false).tree.root;
    }
    fn property(self: *Provider, id: i32, n: *const ax.Node) !Variant {
        const s: ?[]const u8 = switch (id) {
            30003 => return .integer(roleId(n.role)),
            30004 => n.role_description,
            30005 => nameOf(n),
            30006 => n.keyboard_shortcut,
            30007 => n.access_key,
            30008 => return .boolean(self.bridge.focused and self.bridge.tree.?.focus == self.id),
            30009 => return .boolean(n.actions.contains(.focus)),
            30010 => return .boolean(!n.disabled),
            30011 => n.author_id,
            30013 => n.description orelse n.tooltip,
            30016, 30017 => return .boolean(n.role != .generic_container and n.role != .unknown),
            30019 => return .boolean(n.role == .password_input),
            30023 => return .integer(if (n.orientation) |o| if (o == .horizontal) 1 else 2 else 0),
            30024 => "GPUI",
            30045 => if (n.role == .password_input) null else n.value,
            30046, 30048 => return .boolean(!n.actions.contains(.set_value)),
            30047 => return .real(n.numeric_value),
            30049 => return .real(n.min_numeric_value),
            30050 => return .real(n.max_numeric_value),
            30052 => return .real(n.numeric_value_step),
            30070 => return .integer(if (n.expanded) |v| @intFromBool(v) else 3),
            30079 => return .boolean(n.selected orelse false),
            30086 => return .integer(if (n.toggled) |v| @intCast(@backingInt(v)) else 0),
            30152 => return .integer(std.math.cast(i32, n.position_in_set orelse return .{}) orelse return .{}),
            30153 => return .integer(std.math.cast(i32, n.size_of_set orelse return .{}) orelse return .{}),
            30154 => return .integer(std.math.cast(i32, n.level orelse return .{}) orelse return .{}),
            else => null,
        };
        return if (s) |text| try .text(self.bridge.allocator, text) else .{};
    }
    pub fn action(self: *Provider, kind: ax.Action, data: ?ax.ActionData) i32 {
        const n = self.node() orelse return unavailable;
        if (n.disabled) return disabled;
        if (!n.actions.contains(kind)) return unsupported;
        const cb = self.bridge.callbacks;
        cb.action(cb.context, .{ .action = kind, .target_node = self.id, .target_tree = self.bridge.tree.?.tree_id, .data = data });
        return 0;
    }
    fn pattern(self: *Provider, id: i32) ?*Interface {
        const n = self.node() orelse return null;
        return switch (id) {
            10000 => if (n.actions.contains(.click)) &self.invoke else null,
            10002 => if (n.role != .password_input and (n.value != null or n.actions.contains(.set_value))) &self.value else null,
            10003 => if (n.numeric_value != null) &self.range else null,
            10005 => if (n.expanded != null) &self.expand else null,
            10010 => if (n.selected != null) &self.selection_item else null,
            10014 => if (text_provider.supports(self.bridge.tree.?, self.id)) &self.text else null,
            10015 => if (n.toggled != null) &self.toggle else null,
            10017 => if (n.actions.contains(.scroll_into_view)) &self.scroll_item else null,
            else => null,
        };
    }
};
pub const Interface = extern struct {
    table: *const anyopaque,
    owner: *Provider,
    const simple_table = [_]*const anyopaque{ &query, &add, &drop, &options, &pattern, &property, &host };
    const fragment_table = [_]*const anyopaque{ &query, &add, &drop, &navigate, &runtimeId, &bounds, &embedded, &setFocus, &fragmentRoot };
    const root_table = [_]*const anyopaque{ &query, &add, &drop, &fromPoint, &getFocus };
    const invoke_table = [_]*const anyopaque{ &query, &add, &drop, &invoke };
    const value_table = [_]*const anyopaque{ &query, &add, &drop, &setValue, &getValue, &readOnly };
    const toggle_table = [_]*const anyopaque{ &query, &add, &drop, &invoke, &toggleState };
    const expand_table = [_]*const anyopaque{ &query, &add, &drop, &expand, &collapse, &expanded };
    const range_table = [_]*const anyopaque{ &query, &add, &drop, &setNumber, &getNumber, &readOnly, &maximum, &minimum, &largeChange, &smallChange };
    const scroll_table = [_]*const anyopaque{ &query, &add, &drop, &scrollIntoView };
    const selection_table = [_]*const anyopaque{ &query, &add, &drop, &select, &select, &deselect, &selected, &selectionContainer };
    fn query(self: *Interface, id: *const Guid, out: *?H) callconv(cc) i32 {
        const o = self.owner;
        const found: ?*Interface = blk: {
            if (w.is(id, w.unknown) or w.is(id, simple_id)) break :blk &o.simple;
            if (w.is(id, fragment_id)) break :blk &o.fragment;
            if (w.is(id, root_id) and o.isRoot()) break :blk &o.root;
            const ids = [_]Guid{ invoke_id, value_id, range_id, expand_id, selection_item_id, text_provider.iid, toggle_id, scroll_item_id };
            for (ids, [_]i32{ 10000, 10002, 10003, 10005, 10010, 10014, 10015, 10017 }) |iid, code| {
                if (w.is(id, iid)) break :blk o.pattern(code);
            }
            break :blk null;
        };
        out.* = found;
        if (found == null) return w.no_interface;
        _ = add(self);
        return 0;
    }
    pub fn add(self: *Interface) callconv(cc) u32 {
        return self.owner.refs.fetchAdd(1, .monotonic) + 1;
    }
    pub fn drop(self: *Interface) callconv(cc) u32 {
        const o = self.owner;
        const count = o.refs.fetchSub(1, .acq_rel) - 1;
        if (count == 0) {
            const b = o.bridge;
            b.allocator.destroy(o);
            b.release();
        }
        return count;
    }
    fn options(_: *Interface, out: *i32) callconv(cc) i32 {
        out.* = 0x22;
        return 0;
    }
    fn pattern(self: *Interface, id: i32, out: *?H) callconv(cc) i32 {
        out.* = self.owner.pattern(id);
        if (out.* != null) _ = add(self);
        return 0;
    }
    fn property(self: *Interface, id: i32, out: *Variant) callconv(cc) i32 {
        out.* = .{};
        out.* = self.owner.property(id, self.owner.node() orelse return unavailable) catch return w.out_of_memory;
        return 0;
    }
    fn host(self: *Interface, out: *?H) callconv(cc) i32 {
        out.* = null;
        if (!self.owner.isRoot()) return 0;
        return UiaHostProviderFromHwnd(self.owner.bridge.hwnd orelse return unavailable, out);
    }
    fn provide(self: *Interface, id: ?Id, root: bool, out: *?H) i32 {
        out.* = null;
        const b = self.owner.bridge;
        if (b.hwnd == null) return unavailable;
        const value = id orelse return 0;
        if (b.tree.?.get(value) == null or b.privacy.hidden(b.tree.?, value)) return 0;
        if (value == self.owner.id) {
            _ = add(self);
            out.* = if (root) &self.owner.root else &self.owner.fragment;
            return 0;
        }
        const o = Provider.create(b, value) catch return w.out_of_memory;
        out.* = if (root) &o.root else &o.fragment;
        return 0;
    }
    fn navigate(self: *Interface, dir: i32, out: *?H) callconv(cc) i32 {
        return self.provide(relative(self.owner.bridge.tree.?, self.owner.id, dir), false, out);
    }
    fn runtimeId(self: *Interface, out: *?H) callconv(cc) i32 {
        out.* = null;
        if (self.owner.isRoot()) return 0;
        const array = SafeArrayCreateVector(3, 0, 3) orelse return w.out_of_memory;
        const id = self.owner.id;
        const values = [_]i32{ 3, @bitCast(@as(u32, @truncate(id >> 32))), @bitCast(@as(u32, @truncate(id))) };
        for (values, 0..) |v, i| {
            const index: i32 = @intCast(i);
            const hr = SafeArrayPutElement(array, &index, &v);
            if (hr < 0) {
                _ = SafeArrayDestroy(array);
                return hr;
            }
        }
        out.* = array;
        return 0;
    }
    fn bounds(self: *Interface, out: *Rect) callconv(cc) i32 {
        out.* = .{};
        const n = self.owner.node() orelse return unavailable;
        const r = n.bounds orelse return 0;
        var pt: w.Point = .{};
        if (w.ClientToScreen(self.owner.bridge.hwnd.?, &pt) == 0) return unavailable;
        out.* = .{ .left = r.x0 + @as(f64, @floatFromInt(pt.x)), .top = r.y0 + @as(f64, @floatFromInt(pt.y)), .width = r.x1 - r.x0, .height = r.y1 - r.y0 };
        return 0;
    }
    fn embedded(_: *Interface, out: *?H) callconv(cc) i32 {
        out.* = null;
        return 0;
    }
    fn setFocus(self: *Interface) callconv(cc) i32 {
        return self.owner.action(.focus, null);
    }
    fn fragmentRoot(self: *Interface, out: *?H) callconv(cc) i32 {
        return self.provide(self.owner.bridge.tree.?.tree.root, true, out);
    }
    fn fromPoint(self: *Interface, x: f64, y: f64, out: *?H) callconv(cc) i32 {
        out.* = null;
        var pt: w.Point = .{};
        if (w.ClientToScreen(self.owner.bridge.hwnd orelse return unavailable, &pt) == 0) return unavailable;
        const cx = x - @as(f64, @floatFromInt(pt.x));
        const cy = y - @as(f64, @floatFromInt(pt.y));
        const tree = self.owner.bridge.tree.?;
        // GPUI stores nodes in postorder, so a descendant precedes its container.
        for (tree.nodes) |entry| if (entry.node.bounds) |r| {
            if (self.owner.bridge.privacy.hidden(tree, entry.id)) continue;
            if (cx >= r.x0 and cx < r.x1 and cy >= r.y0 and cy < r.y1) return self.provide(entry.id, false, out);
        };
        return 0;
    }
    fn getFocus(self: *Interface, out: *?H) callconv(cc) i32 {
        const b = self.owner.bridge;
        return self.provide(if (b.focused) b.tree.?.focus else null, false, out);
    }
    fn invoke(self: *Interface) callconv(cc) i32 {
        return self.owner.action(.click, null);
    }
    fn toggleState(self: *Interface, out: *i32) callconv(cc) i32 {
        const node = self.owner.node() orelse return unavailable;
        out.* = @intCast(@backingInt(node.toggled orelse return unsupported));
        return 0;
    }
    fn expand(self: *Interface) callconv(cc) i32 {
        return self.owner.action(.expand, null);
    }
    fn collapse(self: *Interface) callconv(cc) i32 {
        return self.owner.action(.collapse, null);
    }
    fn expanded(self: *Interface, out: *i32) callconv(cc) i32 {
        const n = self.owner.node() orelse return unavailable;
        out.* = if (n.expanded) |v| @intFromBool(v) else 3;
        return 0;
    }
    fn setValue(self: *Interface, text: ?[*:0]const u16) callconv(cc) i32 {
        const a = self.owner.bridge.allocator;
        const utf8 = std.unicode.utf16LeToUtf8Alloc(a, std.mem.span(text orelse return w.pointer_error)) catch return w.out_of_memory;
        defer a.free(utf8);
        return self.owner.action(.set_value, .{ .value = utf8 });
    }
    fn getValue(self: *Interface, out: *?[*:0]u16) callconv(cc) i32 {
        out.* = null;
        const n = self.owner.node() orelse return unavailable;
        if (n.role == .password_input) return unsupported;
        const v = Variant.text(self.owner.bridge.allocator, n.value orelse "") catch return w.out_of_memory;
        out.* = v.data.string;
        return 0;
    }
    fn readOnly(self: *Interface, out: *i32) callconv(cc) i32 {
        out.* = @intFromBool(!(self.owner.node() orelse return unavailable).actions.contains(.set_value));
        return 0;
    }
    fn scrollIntoView(self: *Interface) callconv(cc) i32 {
        return self.owner.action(.scroll_into_view, null);
    }
    fn select(self: *Interface) callconv(cc) i32 {
        const n = self.owner.node() orelse return unavailable;
        return if (n.selected orelse false) 0 else self.owner.action(.click, null);
    }
    fn deselect(self: *Interface) callconv(cc) i32 {
        const n = self.owner.node() orelse return unavailable;
        return if (n.selected orelse false) self.owner.action(.click, null) else 0;
    }
    fn selected(self: *Interface, out: *i32) callconv(cc) i32 {
        const n = self.owner.node() orelse return unavailable;
        out.* = @intFromBool(n.selected orelse false);
        return 0;
    }
    fn selectionContainer(self: *Interface, out: *?H) callconv(cc) i32 {
        out.* = null;
        const tree = self.owner.bridge.tree orelse return unavailable;
        const id = relative(tree, self.owner.id, 0) orelse return 0;
        if (self.owner.bridge.hwnd == null) return unavailable;
        const parent = Provider.create(self.owner.bridge, id) catch return w.out_of_memory;
        out.* = &parent.simple;
        return 0;
    }
    fn setNumber(self: *Interface, n: f64) callconv(cc) i32 {
        const value = self.owner.node() orelse return unavailable;
        if (!std.math.isFinite(n) or n < (value.min_numeric_value orelse -std.math.inf(f64)) or n > (value.max_numeric_value orelse std.math.inf(f64)))
            return @bitCast(@as(u32, 0x80070057));
        return self.owner.action(.set_value, .{ .numeric_value = n });
    }
    fn getNumber(self: *Interface, out: *f64) callconv(cc) i32 {
        out.* = (self.owner.node() orelse return unavailable).numeric_value orelse return unsupported;
        return 0;
    }
    fn minimum(self: *Interface, out: *f64) callconv(cc) i32 {
        out.* = (self.owner.node() orelse return unavailable).min_numeric_value orelse 0;
        return 0;
    }
    fn maximum(self: *Interface, out: *f64) callconv(cc) i32 {
        out.* = (self.owner.node() orelse return unavailable).max_numeric_value orelse 100;
        return 0;
    }
    fn largeChange(self: *Interface, out: *f64) callconv(cc) i32 {
        if (self.owner.node() == null) return unavailable;
        out.* = std.math.nan(f64);
        return 0;
    }
    fn smallChange(self: *Interface, out: *f64) callconv(cc) i32 {
        out.* = (self.owner.node() orelse return unavailable).numeric_value_step orelse std.math.nan(f64);
        return 0;
    }
};
test "UIA ABI and common control type mapping" {
    try std.testing.expectEqual(if (@sizeOf(usize) == 8) @as(usize, 24) else 16, @sizeOf(Variant));
    try std.testing.expectEqual(50000, roleId(.button));
    try std.testing.expectEqual(50004, roleId(.password_input));
    try std.testing.expectEqual(50032, roleId(.window));
}
test "fragment navigation follows GPUI ancestry, siblings and immutable snapshots" {
    const a = std.testing.allocator;
    var builder = ax.A11yNodeBuilder.init(a);
    defer builder.deinit();
    try builder.beginFrame("test", null);
    _ = try builder.push(1, .{ .role = .group });
    _ = try builder.pushLeaf(2, .{ .role = .button, .label = "Open" });
    _ = try builder.pushLeaf(3, .{ .role = .label, .value = "Label" });
    try builder.pop();
    var tree = try builder.finalize();
    defer tree.deinit();
    try std.testing.expectEqual(@as(?Id, 1), relative(tree, 2, 0));
    try std.testing.expectEqual(@as(?Id, 3), relative(tree, 2, 1));
    try std.testing.expectEqual(@as(?Id, 2), relative(tree, 3, 2));
    try std.testing.expectEqual(@as(?Id, 2), relative(tree, 1, 3));
    try std.testing.expectEqual(@as(?Id, 3), relative(tree, 1, 4));
    try std.testing.expect(relative(tree, 2, 2) == null and relative(tree, 3, 1) == null);
    try std.testing.expectEqualStrings("Label", nameOf(tree.get(3).?).?);
    try std.testing.expect(nameOf(&.{ .role = .password_input, .value = "synthetic" }) == null);
}
test "Windows UIA COM identity and retained providers disconnect safely" {
    if (!w.windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var builder = ax.A11yNodeBuilder.init(a);
    defer builder.deinit();
    try builder.beginFrame("synthetic", null);
    var node = ax.Node.init(.slider);
    node.actions.insert(.set_value);
    node.numeric_value = 12;
    node.min_numeric_value = 0;
    node.max_numeric_value = 50;
    _ = try builder.pushLeaf(1, node);
    const Listener = struct {
        fn activation(_: H) ?ax.TreeUpdate {
            return null;
        }
        fn deactivation(_: H) void {}
        fn action(ctx: H, request: ax.ActionRequest) void {
            const n: *f64 = @ptrCast(@alignCast(ctx));
            n.* = request.data.?.numeric_value;
        }
    };
    var number: f64 = 0;
    const bridge = try a.create(Bridge);
    bridge.* = .{ .allocator = a, .hwnd = &number, .callbacks = .{ .context = &number, .activation = Listener.activation, .deactivation = Listener.deactivation, .action = Listener.action } };
    defer bridge.release();
    bridge.tree = try builder.finalize();
    const provider = try Provider.create(bridge, 1);
    defer _ = Interface.drop(&provider.simple);
    var out: ?H = null;
    try w.check(Interface.query(&provider.fragment, &w.unknown, &out));
    try std.testing.expect(out.? == @as(H, @ptrCast(&provider.simple)));
    w.release(out.?);
    try w.check(Interface.pattern(&provider.simple, 10003, &out));
    defer w.release(out.?);
    try w.check(Interface.setNumber(&provider.range, 31));
    try std.testing.expectEqual(31, number);
    try std.testing.expect(Interface.setNumber(&provider.range, 80) < 0);
    bridge.hwnd = null;
    try std.testing.expectEqual(unavailable, Interface.setNumber(&provider.range, 30));
}

test "password descendants stay private through navigation, reparenting and low memory" {
    const a = std.testing.allocator;
    var builder = ax.A11yNodeBuilder.init(a);
    defer builder.deinit();
    try builder.beginFrame(null, null);
    _ = try builder.pushLeaf(1, .{ .role = .label, .value = "Before" });
    _ = try builder.push(2, .{ .role = .password_input });
    _ = try builder.push(3, .{ .role = .group });
    _ = try builder.pushLeaf(4, try .textRun("x", .{ .character_lengths = &.{1} }));
    try builder.pop();
    try builder.pop();
    _ = try builder.pushLeaf(5, .{ .role = .button });
    var tree = try builder.finalize();
    defer tree.deinit();
    var privacy = Privacy.init(a, tree);
    defer privacy.deinit(a);
    for ([_]Id{ 3, 4 }) |id| try std.testing.expect(privacy.hidden(tree, id));
    for ([_]Id{ 0, 1, 2, 5 }) |id| try std.testing.expect(!privacy.hidden(tree, id));
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    var failure = Privacy.init(failing.allocator(), tree);
    defer failure.deinit(failing.allocator());
    try std.testing.expect(failure.hidden(tree, 4));
}
