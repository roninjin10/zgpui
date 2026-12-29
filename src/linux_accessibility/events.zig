//! Ordered AT-SPI2 cache and object events for the Apache-2.0 Zig rewrite of
//! crates/gpui_platform_linux/src/linux/{x11,wayland}/window.rs.
const std = @import("std");
const service = @import("service.zig");
const roles = @import("roles.zig");
const tree = @import("tree.zig");
const text = @import("text.zig");
const w = @import("wire.zig");
const Allocator = std.mem.Allocator;
const Entry = tree.Entry;
const Snapshot = tree.Snapshot;
const V = w.Value;
const Service = service.Service;
const obj = "org.a11y.atspi.Event.Object";
const window = "org.a11y.atspi.Event.Window";
const cache = w.Interface.cache.name();

const Writer = struct {
    svc: *Service,
    win: *service.Window,
    a: Allocator,
    fn event(self: Writer, path: w.Z, iface: w.Z, member: w.Z, detail: w.Str, d1: i32, d2: i32, sig: w.Z, data: V) !void {
        const args = [_]V{ V.string(detail), V.int(d1), V.int(d2), try data.boxed(self.a, sig), V.list("{sv}", &.{}) };
        try self.svc.emit(.{ .path = path, .interface = iface, .member = member, .args = &args });
    }
    fn state(self: Writer, e: *const Entry, key: w.Str, value: bool) !void {
        try self.event(e.path, obj, "StateChanged", key, @intFromBool(value), 0, "i", V.int(0));
    }
    fn property(self: Writer, e: *const Entry, key: w.Str, sig: w.Z, value: V) !void {
        try self.event(e.path, obj, "PropertyChange", key, 0, 0, sig, value);
    }
    fn windowEvent(self: Writer, e: *const Entry, member: w.Z) !void {
        try self.event(e.path, window, member, "", 0, 0, "s", V.string(e.name));
    }
    fn child(self: Writer, e: *Entry, added: bool) !void {
        const path = if (e.parent) |p| p.path else w.root;
        const index = if (e.parent != null) e.index else self.svc.indexOf(self.win);
        try self.event(path, obj, "ChildrenChanged", if (added) "add" else "remove", V.int(index).i, 0, "(so)", try self.svc.entryRef(self.a, e));
    }
    fn cacheAdd(self: Writer, e: *Entry) !void {
        const target = service.Target{ .window = self.win, .entry = e };
        try self.svc.emit(.{ .path = w.cache, .interface = cache, .member = "AddAccessible", .args = &.{try target.cacheItem(self.svc, self.a)} });
    }
    fn gone(self: Writer, e: *Entry) !void {
        if (e.parent == null) try self.windowEvent(e, "Destroy");
        try self.state(e, "defunct", true);
        try self.svc.emit(.{ .path = w.cache, .interface = cache, .member = "RemoveAccessible", .args = &.{try self.svc.entryRef(self.a, e)} });
    }
    fn focus(self: Writer, root: *Entry, e: *Entry, active: bool) !void {
        if (active) {
            try self.windowEvent(root, "Activate");
            try self.state(root, "active", true);
        }
        try self.state(e, "focused", true);
        try self.event(w.root, obj, "ActiveDescendantChanged", "", 0, 0, "(so)", try self.svc.entryRef(self.a, root));
        try self.event(e.path, "org.a11y.atspi.Event.Focus", "Focus", "", 0, 0, "i", V.int(0));
    }
    fn textChange(self: Writer, e: *Entry, before: text.Document, after: text.Document) !void {
        if (!w.eq(before.bytes, after.bytes)) {
            var start: usize = 0;
            while (start < @min(before.len(), after.len()) and before.scalarAt(start) == after.scalarAt(start)) start += 1;
            var old_end = before.len();
            var new_end = after.len();
            while (old_end > start and new_end > start and before.scalarAt(old_end - 1) == after.scalarAt(new_end - 1)) {
                old_end -= 1;
                new_end -= 1;
            }
            if (old_end > start) try self.event(e.path, obj, "TextChanged", "delete", V.int(start).i, V.int(old_end - start).i, "s", V.string(before.slice(.{ .start = start, .end = old_end })));
            if (new_end > start) try self.event(e.path, obj, "TextChanged", "insert", V.int(start).i, V.int(new_end - start).i, "s", V.string(after.slice(.{ .start = start, .end = new_end })));
        }
        if (!std.meta.eql(before.selection, after.selection)) try self.event(e.path, obj, "TextSelectionChanged", "", 0, 0, "i", V.int(0));
        if (before.caret != after.caret) try self.event(e.path, obj, "TextCaretMoved", "", if (after.caret) |i| V.int(i).i else -1, 0, "i", V.int(0));
    }
    fn changed(self: Writer, old: *const Snapshot, new: *const Snapshot, b: *Entry, e: *Entry) !void {
        if (!b.interfaces.eql(e.interfaces)) try self.cacheAdd(e);
        if (!w.eq(b.name, e.name)) try self.property(e, "accessible-name", "s", V.string(e.name));
        if (!w.eq(b.description(), e.description())) try self.property(e, "accessible-description", "s", V.string(e.description()));
        if (roles.role(b.node) != roles.role(e.node)) try self.property(e, "accessible-role", "u", .{ .u = @backingInt(roles.role(e.node)) });
        if (parentId(b) != parentId(e)) try self.property(e, "accessible-parent", "(so)", try self.svc.ref(self.a, if (e.parent) |p| p.path else w.root));
        if (!e.secure and b.node.numeric_value != e.node.numeric_value) if (e.node.numeric_value) |v| try self.property(e, "accessible-value", "d", V.number(v));
        const bits = b.states ^ e.states;
        if (bits != 0) {
            for (std.enums.values(roles.State)) |s| {
                if (s == .focused or s == .active or bits & s.bit() == 0) continue;
                try self.state(e, s.name(), e.states & s.bit() != 0);
            }
            if (bits & roles.State.selected.bit() != 0) if (e.parent) |p| try self.event(p.path, obj, "SelectionChanged", "", 0, 0, "i", V.int(0));
        }
        if (!std.meta.eql(old.screen(b), new.screen(e))) {
            const rect = try @import("methods.zig").rectArgs(self.a, new.screen(e));
            try self.event(e.path, obj, "BoundsChanged", "", 0, 0, "(iiii)", .{ .record = rect });
        }
        if (b.doc) |previous| if (e.doc) |current| try self.textChange(e, previous, current);
    }
};
fn parentId(e: *const Entry) ?u64 {
    return if (e.parent) |p| p.id else null;
}
fn moved(old: *const Entry, new: *const Entry) bool {
    return parentId(old) != parentId(new) or old.index != new.index;
}
fn focused(s: ?*const Snapshot) ?*Entry {
    const snap = s orelse return null;
    return if (snap.active) snap.find(snap.frame.focus) else null;
}
/// Remove children in reverse index order and add them in preorder. Focus
/// loss precedes defunct, and a new focus target is always in the cache.
pub fn change(svc: *Service, win: *service.Window, previous: ?*const Snapshot, current: ?*const Snapshot) !void {
    if (svc.sink == null) return;
    var scratch: std.heap.ArenaAllocator = .init(svc.allocator);
    defer scratch.deinit();
    const out = Writer{ .svc = svc, .win = win, .a = scratch.allocator() };
    const old_focus = focused(previous);
    const new_focus = focused(current);
    const different = old_focus == null or new_focus == null or old_focus.?.id != new_focus.?.id;
    if (old_focus) |old| {
        if (different) try out.state(old, "focused", false);
        if (new_focus == null) {
            const root = &previous.?.entries[0];
            try out.state(root, "active", false);
            try out.windowEvent(root, "Deactivate");
        }
    }
    if (previous) |before| {
        var i = before.entries.len;
        while (i > 0) {
            i -= 1;
            const e = &before.entries[i];
            if (!e.visible) continue;
            const now = if (current) |s| s.find(e.id) else null;
            if (now == null or moved(e, now.?)) try out.child(e, false);
            if (now == null) try out.gone(e);
            _ = scratch.reset(.retain_capacity);
        }
    }
    if (current) |now| {
        for (now.entries) |*e| {
            if (!e.visible) continue;
            const old = if (previous) |s| s.find(e.id) else null;
            if (old) |b| {
                try out.changed(previous.?, now, b, e);
            } else {
                try out.cacheAdd(e);
                if (e.parent == null) try out.windowEvent(e, "Create");
            }
            if (old == null or moved(old.?, e)) try out.child(e, true);
            _ = scratch.reset(.retain_capacity);
        }
        if (new_focus) |target| if (different) try out.focus(&now.entries[0], target, old_focus == null);
    }
}
