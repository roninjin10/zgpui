//! Ordered, deferred notification delivery. Apache-2.0 Zig rewrite of
//! crates/gpui_platform_macos/src/window.rs and AccessKit macOS event.rs.
const std = @import("std");
const ns = @import("native.zig");
const roles = @import("roles.zig");
const tree = @import("snapshot.zig");
const a = @import("../a11y.zig");
const Snapshot = tree.Snapshot;
const Entry = tree.Entry;
const Allocator = std.mem.Allocator;

extern fn NSAccessibilityPostNotification(element: ns.Id, notification: ns.Id) void;

pub const Kind = enum {
    title_changed,
    value_changed,
    selected_text_changed,
    selected_rows_changed,
    focus_changed,
    destroyed,
    row_expanded,
    row_collapsed,
    row_count_changed,
    layout_changed,

    fn name(self: Kind) ns.Id {
        return switch (self) {
            .title_changed => roles.constant("TitleChangedNotification"),
            .value_changed => roles.constant("ValueChangedNotification"),
            .selected_text_changed => roles.constant("SelectedTextChangedNotification"),
            .selected_rows_changed => roles.constant("SelectedRowsChangedNotification"),
            .focus_changed => roles.constant("FocusedUIElementChangedNotification"),
            .destroyed => roles.constant("UIElementDestroyedNotification"),
            .row_expanded => roles.constant("RowExpandedNotification"),
            .row_collapsed => roles.constant("RowCollapsedNotification"),
            .row_count_changed => roles.constant("RowCountChangedNotification"),
            .layout_changed => roles.constant("LayoutChangedNotification"),
        };
    }
};

/// The event borrows the exact native element, including for removed IDs.
pub const Event = struct { kind: Kind, id: a.NodeId, element: ns.Id };

/// Explicit choice at attachment. Only system posts to AppKit. The observer
/// may reenter the bridge and must outlive any pending batches.
pub const Delivery = union(enum) {
    system,
    silent,
    observer: struct { context: ?*anyopaque = null, call: *const fn (?*anyopaque, Event) void },

    fn post(self: Delivery, event: Event) void {
        switch (self) {
            .silent => {},
            .system => NSAccessibilityPostNotification(event.element, event.kind.name()),
            .observer => |o| o.call(o.context, event),
        }
    }

    pub fn destroy(self: Delivery, snapshot: *const Snapshot) void {
        for (snapshot.order) |i| {
            const e = &snapshot.entries[i];
            self.post(.{ .kind = .destroyed, .id = e.id, .element = e.object orelse continue });
        }
    }
};

/// Consume with raise outside all window locks, or deinit to discard. A batch
/// owns its element references independently of both adapter and snapshot.
pub const QueuedEvents = struct {
    allocator: Allocator,
    delivery: Delivery,
    events: std.ArrayList(Event) = .empty,

    pub fn items(self: *const QueuedEvents) []const Event {
        return self.events.items;
    }

    pub fn raise(self: *QueuedEvents) void {
        ns.requireMain();
        const owned = self.*;
        self.* = undefined;
        var batch = owned;
        defer batch.deinit();
        for (batch.items()) |event| batch.delivery.post(event);
    }

    pub fn deinit(self: *QueuedEvents) void {
        for (self.events.items) |event| ns.objc.release(event.element);
        self.events.deinit(self.allocator);
        self.* = undefined;
    }

    fn add(self: *QueuedEvents, e: *const Entry, kind: Kind) !void {
        const obj = e.object orelse return;
        try self.events.ensureUnusedCapacity(self.allocator, 1);
        self.events.appendAssumeCapacity(.{ .kind = kind, .id = e.id, .element = ns.objc.retain(obj) });
    }

    pub fn diff(allocator: Allocator, delivery: Delivery, old: *const Snapshot, new: *const Snapshot) !QueuedEvents {
        var result = QueuedEvents{ .allocator = allocator, .delivery = delivery };
        errdefer result.deinit();
        const flags = try allocator.alloc(Flags, new.entries.len);
        defer allocator.free(flags);
        @memset(flags, .{});
        const same_tree = old.update.tree_id == new.update.tree_id;
        // First collect causes into the surviving parent. Multiple edits to
        // runs and multiple selected items must each produce only one event.
        for (old.entries) |*before| {
            const after = if (same_tree) new.find(before.id) else null;
            if (before.node.role == .text_run and (after == null or after.?.node.role != .text_run or !sameBytes(before.node.value, after.?.node.value) or !sameParent(old, before.parent, new, after.?.parent)))
                mark(flags, old, before.parent, new, .text);
            if (roles.item(before.node.role) and before.node.selected == true and
                (after == null or after.?.object == null or after.?.node.selected != true or !sameParent(old, before.container, new, after.?.container)))
                mark(flags, old, before.container, new, .selection);
        }
        for (new.entries, flags) |*e, *f| {
            const before = if (same_tree) old.find(e.id) else null;
            if (e.node.role == .text_run and (before == null or before.?.node.role != .text_run or !sameBytes(before.?.node.value, e.node.value) or !sameParent(old, before.?.parent, new, e.parent)))
                mark(flags, new, e.parent, new, .text);
            if (roles.item(e.node.role) and e.node.selected != null and
                (if (before) |b| b.node.selected != e.node.selected or (e.node.selected == true and !sameParent(old, b.container, new, e.container)) else e.node.selected == true))
                mark(flags, new, e.container, new, .selection);
            if (before) |b| {
                if (e.object != null and e.object == b.object) {
                    f.value = !e.value().eql(b.value());
                    if (b.doc != null and e.doc != null and !std.mem.eql(u8, b.doc.?.bytes, e.doc.?.bytes)) f.text = true;
                }
            }
        }
        // VoiceOver needs text before selection and the focused toggle after
        // the other toggles. Preserve traversal order inside each group.
        const focus = new.focusTarget();
        for (new.entries, flags) |*e, *f| {
            if ((f.text and e.doc != null) or (f.value and e.value() == .boolean and focus != e)) {
                try result.add(e, .value_changed);
                f.value = false;
            }
        }
        for (new.entries, flags) |*e, f| {
            if (e.object == null) continue;
            if (f.selection) try result.add(e, .selected_rows_changed);
            const before = old.find(e.id) orelse continue;
            if (before.object != e.object) continue;
            if (!sameBytes(before.title, e.title)) try result.add(e, .title_changed);
            if (f.value) try result.add(e, .value_changed);
            if (before.doc != null and e.doc != null and !std.meta.eql(before.node.text_selection, e.node.text_selection))
                try result.add(e, .selected_text_changed);
            if (e.node.expanded != before.node.expanded and e.node.expanded != null)
                try result.add(e, if (e.node.expanded.?) .row_expanded else .row_collapsed);
            if (e.node.row_count != before.node.row_count) try result.add(e, .row_count_changed);
            if (e.node.role != before.node.role or !std.mem.eql(a.NodeId, e.node.children, before.node.children))
                try result.add(e, .layout_changed);
        }
        if (focus) |e| {
            if (old.focusTarget() == null or old.focusTarget().?.object != e.object) try result.add(e, .focus_changed);
        }
        for (old.order) |i| {
            const before = &old.entries[i];
            const after = new.find(before.id);
            if (before.object != null and (after == null or after.?.object != before.object))
                try result.add(before, .destroyed);
        }
        return result;
    }
};

const Flags = struct { value: bool = false, text: bool = false, selection: bool = false };

fn sameBytes(left: ?[]const u8, right: ?[]const u8) bool {
    if (left) |bytes| return std.mem.eql(u8, bytes, right orelse return false);
    return right == null;
}

fn sameParent(a_tree: *const Snapshot, left: ?usize, b_tree: *const Snapshot, right: ?usize) bool {
    if (left) |i| return a_tree.entries[i].id == b_tree.entries[right orelse return false].id;
    return right == null;
}

fn mark(flags: []Flags, source: *const Snapshot, index: ?usize, target: *const Snapshot, comptime field: std.meta.FieldEnum(Flags)) void {
    if (source.update.tree_id != target.update.tree_id) return;
    const id = source.entries[index orelse return].id;
    const i = target.update.indexOf(id) orelse return;
    @field(flags[i], @tagName(field)) = true;
}
