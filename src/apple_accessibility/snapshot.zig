//! Immutable adapter state for the Apache-2.0 Zig rewrite of the macOS
//! accessibility integration in crates/gpui_platform_macos/src/window.rs.
//! Portable nodes live in a retained TreeUpdate. The preorder index keeps
//! hit testing and flattened navigation independent of native call depth.
const std = @import("std");
const a = @import("../a11y.zig");
const ns = @import("native.zig");
const objc = ns.objc;
const roles = @import("roles.zig");
const Document = @import("text.zig").Document;
const Allocator = std.mem.Allocator;
const Id = ns.Id;

/// An element never owns a view, an adapter, or a frame. Its view address
/// is a lookup key only. Resolution also checks exact native object identity.
pub const Token = extern struct { owner: usize, id: a.NodeId };
pub var token_offset: usize = 0;

pub fn token(object: Id) *Token {
    return @ptrFromInt(@intFromPtr(object) + token_offset);
}

pub const Value = union(enum) {
    none,
    boolean: bool,
    number: f64,
    string: []const u8,

    pub fn eql(self: Value, other: Value) bool {
        if (std.meta.activeTag(self) != std.meta.activeTag(other)) return false;
        return switch (self) {
            .none => true,
            .boolean => |v| v == other.boolean,
            .number => |v| v == other.number,
            .string => |v| std.mem.eql(u8, v, other.string),
        };
    }
};

pub const Entry = struct {
    node: *const a.Node,
    id: a.NodeId,
    first: usize,
    end: usize,
    parent: ?usize,
    container: ?usize,
    secure: bool,
    object: ?Id = null,
    title: ?[]const u8 = null,
    doc: ?*const Document = null,

    // accesskit_macos 0.27.3 node.rs (The AccessKit Authors, Apache-2.0)
    // gives these elements their spoken text through AXValue, without an
    // additional AXTitle. AXLabel is a distinct selector for Voice Control.
    fn labelInValue(self: *const Entry) bool {
        return switch (self.node.role) {
            .label, .list_box_option, .list_marker, .menu_list_option, .title_bar => true,
            else => false,
        };
    }

    fn stringValue(self: *const Entry) ?[]const u8 {
        if (self.secure) return null;
        if (self.node.value) |v| return v;
        if (self.node.role != .multiline_text_input) {
            if (self.doc) |doc| return doc.bytes;
        }
        return null;
    }

    pub fn label(self: *const Entry) ?[]const u8 {
        if (self.node.role == .label) return self.stringValue();
        return self.node.label orelse self.title;
    }

    pub fn value(self: *const Entry) Value {
        const n = self.node;
        if (n.toggled) |t| return .{ .boolean = t != .false };
        if (n.role == .tab) return .{ .boolean = n.selected orelse false };
        // Never vend cleartext through an AXValue or range on a secure field.
        if (self.secure) return .none;
        if (self.labelInValue()) {
            if (n.label) |v| return .{ .string = v };
        }
        if (self.stringValue()) |v| return .{ .string = v };
        if (n.numeric_value) |v| return .{ .number = v };
        return .none;
    }

    pub fn placeholder(self: *const Entry) ?[]const u8 {
        if (!roles.isInput(self.node.role)) return null;
        if (self.doc) |doc| {
            if (doc.runs.len > 1 or doc.length() != 0) return null;
        } else if (self.node.value) |v| {
            if (v.len != 0) return null;
        }
        return self.node.placeholder;
    }

    pub fn selectable(self: *const Entry) bool {
        return roles.item(self.node.role) and self.node.selected != null and !self.node.disabled;
    }

    pub fn writable(self: *const Entry) bool {
        return self.node.supportsAction(.set_value) or (self.doc != null and roles.isInput(self.node.role));
    }
};

const Visit = struct { index: usize, next: usize = 0, parent: ?usize, container: ?usize };

pub const Snapshot = struct {
    refs: std.atomic.Value(usize) = .init(1),
    arena: std.heap.ArenaAllocator,
    update: a.TreeUpdate,
    entries: []Entry,
    order: []usize,
    root: usize,
    focused: bool,

    pub fn init(allocator: Allocator, view: Id, element_class: Id, update: a.TreeUpdate, focused: bool, previous: ?*const Snapshot) !*Snapshot {
        const root = update.indexOf(update.tree.root) orelse return error.MissingRoot;
        if (update.indexOf(update.focus) == null) return error.MissingFocus;
        const self = try allocator.create(Snapshot);
        errdefer allocator.destroy(self);
        self.* = .{ .arena = .init(allocator), .update = update.clone(), .entries = &.{}, .order = &.{}, .root = root, .focused = focused };
        errdefer self.update.deinit();
        errdefer self.arena.deinit();
        const arena = self.arena.allocator();
        self.entries = try arena.alloc(Entry, update.nodes.len);
        self.order = try arena.alloc(usize, update.nodes.len);
        const visited = try allocator.alloc(bool, update.nodes.len);
        defer allocator.free(visited);
        @memset(visited, false);
        var stack: std.ArrayList(Visit) = .empty;
        defer stack.deinit(allocator);
        try stack.append(allocator, .{ .index = root, .parent = null, .container = null });
        var count: usize = 0;
        errdefer for (self.order[0..count]) |i| {
            if (self.entries[i].object) |obj| objc.release(obj);
        };
        while (stack.items.len != 0) {
            const top = &stack.items[stack.items.len - 1];
            const i = top.index;
            const source = &update.nodes[i];
            const n = &source.node;
            const e = &self.entries[i];
            if (top.next == 0) {
                if (visited[i]) return error.RepeatedChild;
                visited[i] = true;
                if (n.role == .text_run and n.children.len != 0) return error.InvalidTextRun;
                const visible = (focused and source.id == update.focus) or (n.role != .generic_container and n.role != .text_run);
                e.* = .{
                    .id = source.id,
                    .node = n,
                    .first = count,
                    .end = count,
                    .parent = top.parent,
                    .container = top.container,
                    .secure = n.role == .password_input or
                        (top.parent != null and self.entries[top.parent.?].secure),
                };
                self.order[count] = i;
                count += 1;
                if (visible) {
                    const old = if (previous) |prev| prev.find(source.id) else null;
                    const reusable = if (old != null and previous.?.update.tree_id == update.tree_id) old.?.object else null;
                    if (reusable) |obj| {
                        e.object = objc.retain(obj);
                    } else {
                        const obj = ns.send(?Id, element_class, "new", .{}) orelse return error.NativeAllocationFailed;
                        token(obj).* = .{ .owner = @intFromPtr(view), .id = source.id };
                        e.object = obj;
                    }
                }
            }
            if (top.next < n.children.len) {
                const child = update.indexOf(n.children[top.next]) orelse return error.MissingChild;
                top.next += 1;
                try stack.append(allocator, .{
                    .index = child,
                    .parent = if (e.object != null) i else e.parent,
                    .container = if (roles.rows(n.role)) i else e.container,
                });
            } else {
                e.end = count;
                if (roles.isInput(n.role) or n.role == .label or n.role == .terminal or n.role == .document)
                    e.doc = try Document.init(arena, self.entries, self.order[e.first + 1 .. e.end], e.secure, n.text_selection);
                e.title = try self.title(arena, e);
                _ = stack.pop();
            }
        }
        if (count != update.nodes.len) return error.DisconnectedNode;
        return self;
    }

    pub fn retain(self: *Snapshot) *Snapshot {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn release(self: *Snapshot) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        const allocator = self.arena.child_allocator;
        for (self.entries) |e| if (e.object) |obj| objc.release(obj);
        self.update.deinit();
        self.arena.deinit();
        allocator.destroy(self);
    }

    pub fn find(self: *const Snapshot, id: a.NodeId) ?*const Entry {
        return &self.entries[self.update.indexOf(id) orelse return null];
    }

    pub fn focus(self: *const Snapshot) ?*const Entry {
        const e = self.focusTarget() orelse return null;
        if (e.node.role == .window or e.object == null) return null;
        return e;
    }

    /// VoiceOver needs a focus notification when focus goes back to the
    /// window, though the window group itself cannot be the first responder.
    pub fn focusTarget(self: *const Snapshot) ?*const Entry {
        return if (self.focused) self.find(self.update.focus) else null;
    }

    pub fn hit(self: *const Snapshot, root: *const Entry, p: ns.Point) ?Id {
        var i = root.end;
        while (i > root.first) {
            i -= 1;
            const e = &self.entries[self.order[i]];
            if (e.object == null) continue;
            if (ns.contains(e.node.bounds orelse continue, p)) return e.object;
        }
        return root.object;
    }

    fn title(self: *const Snapshot, arena: Allocator, e: *const Entry) !?[]const u8 {
        if (e.labelInValue() or (e.id == self.update.tree.root and e.node.role == .window)) return null;
        if (e.node.label) |label| return label;
        if (!roles.takesLabel(e.node.role)) return null;
        var buffer: std.ArrayList(u8) = .empty;
        var written = false;
        var i = e.first + 1;
        while (i < e.end) {
            const child = &self.entries[self.order[i]];
            i = if (child.node.role == .generic_container) i + 1 else child.end;
            const text = switch (child.node.role) {
                .label => child.stringValue() orelse continue,
                .image => child.node.label orelse continue,
                else => continue,
            };
            if (written) try buffer.append(arena, ' ');
            try buffer.appendSlice(arena, text);
            written = true;
        }
        return if (written) buffer.items else null;
    }

    pub const Collection = enum { children, rows, selected, tabs };

    pub fn collection(self: *const Snapshot, e: *const Entry, mode: Collection) ?Id {
        switch (mode) {
            .children => {},
            .rows, .selected => if (!roles.rows(e.node.role)) return null,
            .tabs => if (e.node.role != .tab_list) return null,
        }
        const array = ns.send(?Id, objc.class("NSMutableArray"), "array", .{}) orelse return null;
        var i = e.first + 1;
        while (i < e.end) {
            const child = &self.entries[self.order[i]];
            i += 1;
            const obj = child.object orelse continue;
            if (mode == .rows or mode == .selected) {
                if (!roles.item(child.node.role)) continue;
            }
            i = child.end;
            if (mode == .selected and child.node.selected != true) continue;
            if (mode == .tabs and child.node.role != .tab) continue;
            ns.send(void, array, "addObject:", .{obj});
        }
        return array;
    }
};

test "AX portable list options and static labels carry text in AXValue" {
    const t = std.testing;
    const option = a.Node{ .role = .list_box_option, .label = "文件", .value = "ID-8" };
    var entry = Entry{ .node = &option, .id = 1, .first = 0, .end = 1, .parent = null, .container = null, .secure = false };
    try t.expect(entry.value().eql(.{ .string = "文件" }));
    try t.expectEqualStrings("文件", entry.label().?);
    try t.expect(entry.labelInValue());
    const static_text = a.Node.text("Čaj");
    entry.node = &static_text;
    try t.expectEqualStrings("Čaj", entry.label().?);
    try t.expect(entry.value().eql(.{ .string = "Čaj" }));
    entry.secure = true;
    try t.expect(entry.value().eql(.none));
    try t.expect(entry.label() == null);
    const counter = a.Node{ .role = .spin_button, .label = "Counter", .numeric_value = 42 };
    entry.node = &counter;
    entry.secure = false;
    try t.expect(!entry.labelInValue());
    try t.expect(entry.value().eql(.{ .number = 42 }));
}
