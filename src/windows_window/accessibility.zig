//! Windows UI Automation bridge. Zig rewrite under Apache-2.0 of the
//! accesskit_windows adapter integration in crates/gpui_platform_windows/src/
//! window.rs and window/events.rs (zed-industries/gpui 8033604e).
//! COM marshals requests to the owning apartment. Providers keep stable node
//! identities and resolve them against the current immutable TreeUpdate.
const std = @import("std");
const text_provider = @import("uia_text.zig");
const semantics = @import("uia_semantics.zig");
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
const selection_id = guid("{fb8b03af-3bdf-48d4-bd36-1a65793be168}");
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
const roleId = semantics.controlType;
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
    // COM can retain a provider or a text range past WM_DESTROY. Only
    // the interfaces and their disconnected bridge can outlive the app.
    com_allocator: ?Allocator = null,
    hwnd: ?H,
    refs: std.atomic.Value(u32) = .init(1),
    // One window owner plus any operations that may pump messages. These
    // run on the window STA (ProviderOptions_UseComThreading).
    owners: usize = 1,
    callbacks: p.A11yCallbacks,
    tree: ?ax.TreeUpdate = null,
    privacy: Privacy = .{},
    focused: bool = false,
    activating: bool = false,
    pending_focus: ?bool = null,
    pub fn init(a: Allocator, h: H, callbacks: p.A11yCallbacks) !*Bridge {
        const com = std.heap.smp_allocator;
        const self = try com.create(Bridge);
        self.* = .{ .allocator = a, .com_allocator = com, .hwnd = h, .callbacks = callbacks, .focused = w.GetForegroundWindow() == h };
        return self;
    }
    pub fn comAllocator(self: *const Bridge) Allocator {
        return self.com_allocator orelse self.allocator;
    }
    fn dropRef(self: *Bridge) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) self.comAllocator().destroy(self);
    }
    fn retain(self: *Bridge) void {
        std.debug.assert(self.owners != 0);
        self.owners += 1;
    }
    pub fn release(self: *Bridge) void {
        self.owners -= 1;
        if (self.owners != 0) return;
        self.hwnd = null;
        if (self.tree) |*tree| tree.deinit();
        self.tree = null;
        self.privacy.deinit(self.allocator);
        self.privacy = .{};
        self.callbacks.deinit();
        self.dropRef();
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
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        for (snapshot.nodes) |*entry| {
            _ = scratch.reset(.retain_capacity);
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
            // A button's name can change with no local node edits. Resolve
            // old and new names against their own pinned descendants.
            const before_name = semantics.name(scratch.allocator(), old, prev) catch continue;
            const after_name = semantics.name(scratch.allocator(), snapshot, node) catch continue;
            const same_name = sameText(before_name, after_name);
            if (same_name and !text_changed and node.role == prev.role and
                node.disabled == prev.disabled and node.toggled == prev.toggled and
                node.expanded == prev.expanded and node.selected == prev.selected and
                node.position_in_set == prev.position_in_set and node.level == prev.level and
                node.numeric_value == prev.numeric_value and node.min_numeric_value == prev.min_numeric_value and
                node.max_numeric_value == prev.max_numeric_value and node.numeric_value_step == prev.numeric_value_step) continue;
            var source: ?*Provider = null;
            defer if (source) |provider| {
                _ = Interface.drop(&provider.simple);
            };
            for ([_]i32{ 30005, 30010, 30045, 30047, 30049, 30050, 30051, 30052, 30086, 30070, 30079, 30152, 30154 }) |id| {
                if (self.hwnd == null or self.tree.?.storage != snapshot.storage) return;
                if (sameProperty(id, prev, node, same_name)) continue;
                if (source == null) source = Provider.create(self, entry.id) catch break;
                const provider = source.?;
                const before = provider.property(id, prev, before_name) catch continue;
                defer before.clear();
                const after = provider.property(id, node, after_name) catch continue;
                defer after.clear();
                if (id == 30079 and semantics.selected(node) == true) {
                    _ = UiaRaiseAutomationEvent(&provider.simple, 20012);
                    if (self.hwnd == null or self.tree.?.storage != snapshot.storage) return;
                }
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
fn textValue(node: *const ax.Node) ?[]const u8 {
    return switch (node.role) {
        .password_input, .label, .text_run => null,
        else => node.value,
    };
}
fn supportsTextValue(node: *const ax.Node) bool {
    if (node.role == .password_input or node.role == .label or node.role == .text_run) return false;
    return node.value != null or (node.numeric_value == null and node.actions.contains(.set_value));
}
fn rangeValue(node: *const ax.Node, id: i32) ?f64 {
    if (node.numeric_value == null) return null;
    return switch (id) {
        30047 => node.numeric_value,
        30049 => node.min_numeric_value orelse 0,
        30050 => node.max_numeric_value orelse 0,
        // GPUI exposes a step and no separate large jump.
        30051, 30052 => node.numeric_value_step orelse 0,
        else => unreachable,
    };
}
fn sameText(a: ?[]const u8, b: ?[]const u8) bool {
    return std.mem.eql(u8, a orelse "", b orelse "");
}
fn sameProperty(id: i32, a: *const ax.Node, b: *const ax.Node, same_name: bool) bool {
    return switch (id) {
        30005 => same_name,
        30010 => a.disabled == b.disabled,
        30045 => sameText(textValue(a), textValue(b)),
        30047, 30049...30052 => rangeValue(a, id) == rangeValue(b, id),
        30079 => semantics.selected(a) == semantics.selected(b),
        30086 => semantics.toggle(a) == semantics.toggle(b),
        30070 => a.expanded == b.expanded,
        30152 => a.position_in_set == b.position_in_set,
        30154 => a.level == b.level,
        else => unreachable,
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
    selection: Interface,
    text: Interface,
    pub fn create(b: *Bridge, id: Id) !*Provider {
        const self = try b.comAllocator().create(Provider);
        _ = b.refs.fetchAdd(1, .monotonic);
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
            .selection_item = .{ .table = &Interface.selection_item_table, .owner = self },
            .selection = .{ .table = &Interface.selection_table, .owner = self },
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
    fn property(self: *Provider, id: i32, n: *const ax.Node, name: ?[]const u8) !Variant {
        const s: ?[]const u8 = switch (id) {
            30003 => return .integer(roleId(n.role)),
            30004 => n.role_description,
            30005 => name,
            30006 => n.keyboard_shortcut,
            30007 => n.access_key,
            30008 => return .boolean(self.bridge.focused and self.bridge.tree.?.focus == self.id),
            30009 => return .boolean(n.actions.contains(.focus) or self.bridge.tree.?.focus == self.id),
            30010 => return .boolean(!n.disabled),
            30011 => n.author_id,
            30013 => n.description orelse n.tooltip,
            30016, 30017 => return .boolean((n.role != .generic_container and n.role != .text_run) or (self.bridge.focused and self.bridge.tree.?.focus == self.id)),
            30019 => return .boolean(n.role == .password_input),
            30023 => return .integer(if (n.orientation) |o| if (o == .horizontal) 1 else 2 else 0),
            30024 => "GPUI",
            30028 => return .boolean(self.pattern(10005) != null),
            30031 => return .boolean(self.pattern(10000) != null),
            30033 => return .boolean(self.pattern(10003) != null),
            30035 => return .boolean(self.pattern(10017) != null),
            30036 => return .boolean(self.pattern(10010) != null),
            30037 => return .boolean(self.pattern(10001) != null),
            30040 => return .boolean(self.pattern(10014) != null),
            30041 => return .boolean(self.pattern(10015) != null),
            30043 => return .boolean(self.pattern(10002) != null),
            30045 => textValue(n),
            30046, 30048 => return .boolean(!n.actions.contains(.set_value)),
            30047, 30049...30052 => return .real(rangeValue(n, id)),
            30060, 30061 => return if (semantics.selectionContainer(n.role)) .boolean(false) else .{},
            30070 => return .integer(if (n.expanded) |v| @intFromBool(v) else 3),
            30079 => return .boolean(semantics.selected(n) orelse return .{}),
            30086 => return .integer(@intCast(@backingInt(semantics.toggle(n) orelse return .{}))),
            30101 => semantics.ariaRole(n.role),
            30152 => return .integer(semantics.oneBased(n.position_in_set) orelse return .{}),
            30153 => return .integer(std.math.cast(i32, semantics.sizeOfSet(self.bridge.tree.?, self.id) orelse return .{}) orelse return .{}),
            30154 => return .integer(semantics.oneBased(n.level) orelse return .{}),
            30174 => return .boolean(n.role == .dialog or n.role == .alert_dialog),
            else => null,
        };
        return if (s) |text| try .text(self.bridge.allocator, text) else .{};
    }
    pub fn action(self: *Provider, kind: ax.Action, data: ?ax.ActionData) i32 {
        const n = self.node() orelse return unavailable;
        if (n.disabled) return disabled;
        if (!n.actions.contains(kind)) return unsupported;
        // A synchronous action may destroy its own window. Keep the
        // capture alive until it returns, independently of the COM ref.
        self.bridge.retain();
        defer self.bridge.release();
        const cb = self.bridge.callbacks;
        cb.action(cb.context, .{ .action = kind, .target_node = self.id, .target_tree = self.bridge.tree.?.tree_id, .data = data });
        return 0;
    }
    fn pattern(self: *Provider, id: i32) ?*Interface {
        const n = self.node() orelse return null;
        return switch (id) {
            10000 => if (semantics.invocable(n)) &self.invoke else null,
            10001 => if (semantics.selectionContainer(n.role)) &self.selection else null,
            10002 => if (supportsTextValue(n)) &self.value else null,
            10003 => if (n.numeric_value != null) &self.range else null,
            10005 => if (semantics.expandable(n)) &self.expand else null,
            10010 => if (semantics.selected(n) != null) &self.selection_item else null,
            10014 => if (text_provider.supports(self.bridge.tree.?, self.id)) &self.text else null,
            10015 => if (semantics.toggle(n) != null) &self.toggle else null,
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
    const selection_table = [_]*const anyopaque{ &query, &add, &drop, &getSelection, &selectionFlag, &selectionFlag };
    const selection_item_table = [_]*const anyopaque{ &query, &add, &drop, &select, &select, &deselect, &selected, &selectionContainer };
    fn query(self: *Interface, id: *const Guid, out: *?H) callconv(cc) i32 {
        const o = self.owner;
        const found: ?*Interface = blk: {
            if (w.is(id, w.unknown) or w.is(id, simple_id)) break :blk &o.simple;
            if (w.is(id, fragment_id)) break :blk &o.fragment;
            if (w.is(id, root_id) and o.isRoot()) break :blk &o.root;
            const ids = [_]Guid{ invoke_id, selection_id, value_id, range_id, expand_id, selection_item_id, text_provider.iid, toggle_id, scroll_item_id };
            for (ids, [_]i32{ 10000, 10001, 10002, 10003, 10005, 10010, 10014, 10015, 10017 }) |iid, code| {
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
            b.comAllocator().destroy(o);
            b.dropRef();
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
        const n = self.owner.node() orelse return unavailable;
        var scratch = std.heap.ArenaAllocator.init(self.owner.bridge.allocator);
        defer scratch.deinit();
        const name = if (id == 30005) semantics.name(scratch.allocator(), self.owner.bridge.tree.?, n) catch return w.out_of_memory else null;
        out.* = self.owner.property(id, n, name) catch return w.out_of_memory;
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
        out.* = null;
        const tree = self.owner.bridge.tree orelse return unavailable;
        return self.provide(relative(tree, self.owner.id, dir), false, out);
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
        out.* = null;
        const tree = self.owner.bridge.tree orelse return unavailable;
        return self.provide(tree.tree.root, true, out);
    }
    fn fromPoint(self: *Interface, x: f64, y: f64, out: *?H) callconv(cc) i32 {
        out.* = null;
        var pt: w.Point = .{};
        if (w.ClientToScreen(self.owner.bridge.hwnd orelse return unavailable, &pt) == 0) return unavailable;
        const cx = x - @as(f64, @floatFromInt(pt.x));
        const cy = y - @as(f64, @floatFromInt(pt.y));
        const tree = self.owner.bridge.tree orelse return unavailable;
        // GPUI stores nodes in postorder, so a descendant precedes its container.
        for (tree.nodes) |entry| if (entry.node.bounds) |r| {
            if (self.owner.bridge.privacy.hidden(tree, entry.id)) continue;
            if (cx >= r.x0 and cx < r.x1 and cy >= r.y0 and cy < r.y1) return self.provide(entry.id, false, out);
        };
        return 0;
    }
    fn getFocus(self: *Interface, out: *?H) callconv(cc) i32 {
        out.* = null;
        const b = self.owner.bridge;
        const tree = b.tree orelse return unavailable;
        return self.provide(if (b.focused) tree.focus else null, false, out);
    }
    fn invoke(self: *Interface) callconv(cc) i32 {
        return self.owner.action(.click, null);
    }
    fn toggleState(self: *Interface, out: *i32) callconv(cc) i32 {
        const node = self.owner.node() orelse return unavailable;
        out.* = @intCast(@backingInt(semantics.toggle(node) orelse return unsupported));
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
        if (self.owner.node() == null) return unavailable;
        const a = self.owner.bridge.allocator;
        const utf8 = std.unicode.utf16LeToUtf8Alloc(a, std.mem.span(text orelse return w.pointer_error)) catch return w.out_of_memory;
        defer a.free(utf8);
        return self.owner.action(.set_value, .{ .value = utf8 });
    }
    fn getValue(self: *Interface, out: *?[*:0]u16) callconv(cc) i32 {
        out.* = null;
        const n = self.owner.node() orelse return unavailable;
        if (n.role == .password_input) return unsupported;
        const v = Variant.text(self.owner.bridge.allocator, textValue(n) orelse "") catch return w.out_of_memory;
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
        return self.setSelected(true);
    }
    fn deselect(self: *Interface) callconv(cc) i32 {
        return self.setSelected(false);
    }
    fn setSelected(self: *Interface, desired: bool) i32 {
        const n = self.owner.node() orelse return unavailable;
        if (n.disabled) return disabled;
        const current = semantics.selected(n) orelse return unsupported;
        return if (current == desired) 0 else self.owner.action(.click, null);
    }
    fn selected(self: *Interface, out: *i32) callconv(cc) i32 {
        const n = self.owner.node() orelse return unavailable;
        out.* = @intFromBool(semantics.selected(n) orelse return unsupported);
        return 0;
    }
    fn selectionContainer(self: *Interface, out: *?H) callconv(cc) i32 {
        out.* = null;
        const n = self.owner.node() orelse return unavailable;
        if (semantics.selected(n) == null) return unsupported;
        const tree = self.owner.bridge.tree.?;
        const id = semantics.ancestor(tree, self.owner.id, .selection) orelse return @bitCast(@as(u32, 0x80004005));
        const parent = Provider.create(self.owner.bridge, id) catch return w.out_of_memory;
        out.* = &parent.simple;
        return 0;
    }
    fn selectionFlag(self: *Interface, out: *i32) callconv(cc) i32 {
        const n = self.owner.node() orelse return unavailable;
        if (!semantics.selectionContainer(n.role)) return unsupported;
        // GPUI nodes have neither a multi-select nor a selection-required flag.
        out.* = 0;
        return 0;
    }
    fn getSelection(self: *Interface, out: *?H) callconv(cc) i32 {
        out.* = null;
        const n = self.owner.node() orelse return unavailable;
        if (!semantics.selectionContainer(n.role)) return unsupported;
        const b = self.owner.bridge;
        var arena = std.heap.ArenaAllocator.init(b.allocator);
        defer arena.deinit();
        const ids = semantics.selectedItems(arena.allocator(), b.tree.?, n) catch return w.out_of_memory;
        if (ids.len > std.math.maxInt(i32)) return w.out_of_memory;
        const array = SafeArrayCreateVector(13, 0, @intCast(ids.len)) orelse return w.out_of_memory;
        defer if (out.* == null) {
            _ = SafeArrayDestroy(array);
        };
        for (ids, 0..) |id, index| {
            if (b.privacy.hidden(b.tree.?, id)) return unavailable;
            const item = Provider.create(b, id) catch return w.out_of_memory;
            defer _ = drop(&item.simple);
            // VT_UNKNOWN retains the supplied interface until SafeArrayDestroy.
            const hr = SafeArrayPutElement(array, &@as(i32, @intCast(index)), &item.simple);
            if (hr < 0) return hr;
        }
        out.* = array;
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
        out.* = rangeValue(self.owner.node() orelse return unavailable, 30049) orelse return unsupported;
        return 0;
    }
    fn maximum(self: *Interface, out: *f64) callconv(cc) i32 {
        out.* = rangeValue(self.owner.node() orelse return unavailable, 30050) orelse return unsupported;
        return 0;
    }
    fn largeChange(self: *Interface, out: *f64) callconv(cc) i32 {
        out.* = rangeValue(self.owner.node() orelse return unavailable, 30051) orelse return unsupported;
        return 0;
    }
    fn smallChange(self: *Interface, out: *f64) callconv(cc) i32 {
        out.* = rangeValue(self.owner.node() orelse return unavailable, 30052) orelse return unsupported;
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
    try std.testing.expectEqualStrings("Label", (try semantics.name(a, tree, tree.get(3).?)).?);
    try std.testing.expect(try semantics.name(a, tree, &.{ .role = .password_input, .value = "synthetic" }) == null);
}
test "UIA action can release the last window owner before the final COM reference" {
    const t = std.testing;
    const Probe = struct {
        bridge: *Bridge,
        destroyed: usize = 0,
        retired_early: bool = false,

        fn activate(_: H) ?ax.TreeUpdate {
            return null;
        }
        fn deactivate(_: H) void {}
        fn click(ctx: H, _: ax.ActionRequest) void {
            const probe: *@This() = @ptrCast(@alignCast(ctx));
            // Model the window side of disconnect without calling Win32.
            probe.bridge.hwnd = null;
            probe.bridge.release();
            probe.retired_early = probe.destroyed != 0 or probe.bridge.tree == null;
        }
        fn destroy(ctx: H) void {
            const probe: *@This() = @ptrCast(@alignCast(ctx));
            probe.destroyed += 1;
        }
    };
    var builder = ax.A11yNodeBuilder.init(t.allocator);
    defer builder.deinit();
    try builder.beginFrame("close", null);
    _ = try builder.pushLeaf(1, .{ .role = .button, .actions = .initOne(.click) });
    const bridge = try t.allocator.create(Bridge);
    var probe = Probe{ .bridge = bridge };
    bridge.* = .{ .allocator = t.allocator, .hwnd = &probe, .callbacks = .{
        .context = &probe,
        .activation = Probe.activate,
        .deactivation = Probe.deactivate,
        .action = Probe.click,
        .destroy = Probe.destroy,
    } };
    // Hold a provider reference without constructing a Win32 vtable.
    _ = bridge.refs.fetchAdd(1, .monotonic);
    defer bridge.dropRef();
    defer if (bridge.hwnd != null) bridge.release();
    bridge.tree = try builder.finalize();
    var provider: Provider = undefined;
    provider.bridge = bridge;
    provider.id = 1;
    try t.expectEqual(0, provider.action(.click, null));
    try t.expect(!probe.retired_early);
    try t.expectEqual(1, probe.destroyed);
    try t.expect(bridge.tree == null);
    try t.expectEqual(unavailable, provider.action(.click, null));
    try t.expectEqual(1, bridge.refs.load(.acquire));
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
    _ = try builder.push(2, .{ .role = .list_box, .size_of_set = 50 });
    _ = try builder.push(3, .{ .role = .generic_container });
    _ = try builder.pushLeaf(4, .{ .role = .list_box_option, .selected = true, .position_in_set = 0 });
    try builder.pop();
    try builder.pop();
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
    var connected = true;
    defer if (connected) bridge.release();
    bridge.tree = try builder.finalize();
    // Identical snapshots must not emit notifications for derived properties.
    bridge.update(bridge.tree.?.clone());
    const list = try Provider.create(bridge, 2);
    defer _ = Interface.drop(&list.simple);
    var selection: ?H = null;
    try w.check(Interface.query(&list.simple, &selection_id, &selection));
    defer w.release(selection.?);
    try std.testing.expect(selection.? == @as(H, @ptrCast(&list.selection)));
    var array: ?H = null;
    try w.check(Interface.getSelection(&list.selection, &array));
    defer _ = SafeArrayDestroy(array.?);
    const Ole = struct {
        extern "oleaut32" fn SafeArrayGetElement(H, *const i32, *?H) callconv(cc) i32;
    };
    var result: ?H = null;
    try w.check(Ole.SafeArrayGetElement(array.?, &@as(i32, 0), &result));
    defer w.release(result.?);
    const option: *Interface = @ptrCast(@alignCast(result.?));
    try std.testing.expectEqual(4, option.owner.id);
    var container: ?H = null;
    try w.check(Interface.selectionContainer(&option.owner.selection_item, &container));
    defer w.release(container.?);
    const parent: *Interface = @ptrCast(@alignCast(container.?));
    try std.testing.expectEqual(2, parent.owner.id);
    var prop: Variant = .{};
    try w.check(Interface.property(option, 30152, &prop));
    try std.testing.expectEqual(1, prop.data.number);
    try w.check(Interface.property(option, 30153, &prop));
    try std.testing.expectEqual(50, prop.data.number);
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
    // Release the owner's tree while provider, selection, and fragment
    // interfaces still exist. The synthetic handle must never reach Win32.
    connected = false;
    bridge.release();
    try std.testing.expect(bridge.tree == null);
    try std.testing.expectEqual(unavailable, Interface.setNumber(&provider.range, 30));
    var disconnected: ?H = &number;
    try std.testing.expectEqual(unavailable, Interface.navigate(&provider.fragment, 0, &disconnected));
    try std.testing.expect(disconnected == null);
    disconnected = &number;
    try std.testing.expectEqual(unavailable, Interface.fragmentRoot(&provider.fragment, &disconnected));
    try std.testing.expect(disconnected == null);
    disconnected = &number;
    try std.testing.expectEqual(unavailable, Interface.getFocus(&provider.root, &disconnected));
    try std.testing.expect(disconnected == null);
    try std.testing.expectEqual(unavailable, Interface.setValue(&provider.value, w.wide("invalid")));
    try std.testing.expectEqual(unavailable, Interface.getSelection(&list.selection, &disconnected));
    try std.testing.expect(disconnected == null);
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

test "UIA portable control roles for switches, menu choices and graphics" {
    const t = std.testing;
    try t.expectEqual(50000, roleId(.@"switch"));
    try t.expectEqual(50013, roleId(.menu_item_radio));
    try t.expectEqual(50002, roleId(.menu_item_check_box));
    try t.expectEqual(50006, roleId(.canvas));
    try t.expectEqual(50028, roleId(.list_grid));
    try t.expectEqual(50029, roleId(.column_header));
    try t.expectEqual(50030, roleId(.terminal));
}

test "UIA portable GPUI controls expose state-specific patterns, actions and range defaults" {
    const t = std.testing;
    const a = t.allocator;
    var b = ax.A11yNodeBuilder.init(a);
    defer b.deinit();
    try b.beginFrame("Controls", null);
    _ = try b.push(1, .{ .role = .radio_group });
    _ = try b.pushLeaf(2, .{ .role = .radio_button, .toggled = .true, .actions = .initOne(.click) });
    _ = try b.pushLeaf(3, .{ .role = .radio_button, .toggled = .false, .actions = .initOne(.click) });
    _ = try b.pushLeaf(4, .{ .role = .menu_item_radio, .toggled = .false, .disabled = true });
    try b.pop();
    _ = try b.pushLeaf(5, .{ .role = .@"switch", .toggled = .true, .actions = .initOne(.click) });
    _ = try b.pushLeaf(6, .{ .role = .button, .actions = .initOne(.click) });
    _ = try b.pushLeaf(7, .{ .role = .spin_button, .numeric_value = 42, .actions = .initMany(&.{ .click, .increment, .decrement }) });
    _ = try b.pushLeaf(8, .text("Static text"));
    _ = try b.pushLeaf(9, .{ .role = .combo_box, .actions = .initOne(.click) });
    var tree = try b.finalize();
    defer tree.deinit();

    const Capture = struct {
        clicked: ?Id = null,
        fn activation(_: H) ?ax.TreeUpdate {
            return null;
        }
        fn deactivation(_: H) void {}
        fn action(context: H, request: ax.ActionRequest) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (request.action == .click) self.clicked = request.target_node;
        }
    };
    var capture: Capture = .{};
    var bridge = Bridge{ .allocator = a, .tree = tree, .hwnd = &capture, .callbacks = .{
        .context = &capture,
        .activation = Capture.activation,
        .deactivation = Capture.deactivation,
        .action = Capture.action,
    } };
    // Exercise the real provider and action logic without COM or a window.
    // Pattern lookup only returns pointers to the interface slots.
    var provider: Provider = undefined;
    provider.bridge = &bridge;
    provider.id = 1;
    var slot = Interface{ .owner = &provider, .table = &capture };
    try t.expect(provider.pattern(10001) == &provider.selection);
    provider.id = 2;
    try t.expect(provider.pattern(10010) == &provider.selection_item);
    try t.expect(provider.pattern(10015) == null and provider.pattern(10000) == null);
    var state: i32 = -1;
    try t.expectEqual(0, Interface.selected(&slot, &state));
    try t.expectEqual(1, state);
    try t.expectEqual(0, Interface.select(&slot));
    try t.expect(capture.clicked == null);
    provider.id = 3;
    try t.expectEqual(0, Interface.select(&slot));
    try t.expectEqual(3, capture.clicked.?);
    try t.expect(!sameProperty(30079, tree.get(2).?, tree.get(3).?, true));
    try t.expect(sameProperty(30086, tree.get(2).?, tree.get(3).?, true));
    provider.id = 4;
    try t.expectEqual(disabled, Interface.select(&slot));
    provider.id = 5;
    try t.expect(provider.pattern(10015) == &provider.toggle and provider.pattern(10000) == null);
    try t.expectEqualStrings("switch", semantics.ariaRole(.@"switch").?);
    provider.id = 6;
    try t.expect(provider.pattern(10000) == &provider.invoke);
    provider.id = 7;
    try t.expect(provider.pattern(10003) == &provider.range and provider.pattern(10000) == null);
    var change: f64 = 1;
    try t.expectEqual(0, Interface.maximum(&slot, &change));
    try t.expectEqual(0, change);
    try t.expectEqual(0, Interface.largeChange(&slot, &change));
    try t.expectEqual(0, change);
    const slider = ax.Node{ .role = .slider, .numeric_value = 10, .numeric_value_step = 0.25 };
    try t.expectEqual(0.25, rangeValue(&slider, 30051).?);
    try t.expectEqual(0.25, rangeValue(&slider, 30052).?);
    provider.id = 8;
    try t.expect(provider.pattern(10002) == null);
    provider.id = 9;
    try t.expect(provider.pattern(10005) == &provider.expand and provider.pattern(10000) == null);
    bridge.hwnd = null;
    try t.expectEqual(unavailable, Interface.select(&slot));
}

fn namedControls(a: Allocator, label: []const u8) !ax.TreeUpdate {
    var b = ax.A11yNodeBuilder.init(a);
    defer b.deinit();
    try b.beginFrame("Demo", null);
    _ = try b.push(1, .{ .role = .button });
    _ = try b.push(2, .{ .role = .generic_container });
    _ = try b.pushLeaf(3, .text(label));
    _ = try b.pushLeaf(4, .{ .role = .image, .label = "File" });
    try b.pop();
    _ = try b.push(5, .{ .role = .password_input });
    _ = try b.pushLeaf(6, .text("private"));
    try b.pop();
    _ = try b.push(7, .{ .role = .label });
    _ = try b.pushLeaf(8, try .textRun("é", .{ .character_lengths = &.{2} }));
    _ = try b.pushLeaf(9, try .textRun("!", .{ .character_lengths = &.{1} }));
    try b.pop();
    try b.pop();
    _ = try b.push(10, .{ .role = .list_box, .size_of_set = 12 });
    _ = try b.push(11, .{ .role = .generic_container });
    _ = try b.pushLeaf(12, .{ .role = .list_box_option, .selected = true, .position_in_set = 0 });
    _ = try b.pushLeaf(13, .{ .role = .list_box_option, .selected = false, .position_in_set = 1 });
    try b.pop();
    try b.pop();
    return b.finalize();
}

fn inspectControls(allocator: Allocator, before: ax.TreeUpdate, after: ax.TreeUpdate) !void {
    const t = std.testing;
    var temp = std.heap.ArenaAllocator.init(allocator);
    defer temp.deinit();
    const a = temp.allocator();
    const old = before.get(1).?;
    const new = after.get(1).?;
    try t.expect(old.eql(new));
    const first = try semantics.name(a, before, old);
    const second = try semantics.name(a, after, new);
    try t.expectEqualStrings("Open File é!", first.?);
    try t.expectEqualStrings("Save File é!", second.?);
    try t.expect(!sameProperty(30005, old, new, sameText(first, second)));
    var explicit = new.*;
    explicit.label = "Override";
    try t.expectEqualStrings("Override", (try semantics.name(a, after, &explicit)).?);
    try t.expectEqualSlices(Id, &.{12}, try semantics.selectedItems(a, after, after.get(10).?));
    try t.expectEqual(10, semantics.ancestor(after, 12, .selection).?);
    try t.expectEqual(12, semantics.sizeOfSet(after, 12).?);
    try t.expect(semantics.sizeOfSet(after, 10) == null);
    try t.expectEqual(1, semantics.oneBased(after.get(12).?.position_in_set).?);
    try t.expectEqual(2, semantics.oneBased(after.get(13).?.position_in_set).?);
    try t.expect(semantics.oneBased(std.math.maxInt(usize)) == null);
}

test "UIA portable derived names and inherited set size survive frame changes and allocation failure" {
    const t = std.testing;
    var before = try namedControls(t.allocator, "Open");
    defer before.deinit();
    var after = try namedControls(t.allocator, "Save");
    defer after.deinit();
    try t.checkAllAllocationFailures(t.allocator, inspectControls, .{ before, after });
}
