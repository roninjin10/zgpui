//! Window-local AT-SPI projection. Apache-2.0 Zig rewrite of
//! crates/gpui_platform_linux/src/linux/{x11,wayland}/window.rs.
const std = @import("std");
const ax = @import("../a11y.zig");
const roles = @import("roles.zig");
const text = @import("text.zig");
const wire = @import("wire.zig");
const Allocator = std.mem.Allocator;
const Rect = ax.Rect;

pub const Geometry = struct {
    outer: Rect,
    inner: Rect,
    pub fn init(outer: [4]f64, inner: [4]f64) ?Geometry {
        for (outer ++ inner) |v| if (!std.math.isFinite(v)) return null;
        return .{ .outer = rect(outer), .inner = rect(inner) };
    }
    fn rect(edges: [4]f64) Rect {
        return .{ .x0 = edges[0], .y0 = edges[1], .x1 = edges[2], .y1 = edges[3] };
    }
};

pub const Entry = struct {
    id: ax.NodeId,
    node: *const ax.Node,
    parent: ?*Entry,
    children: std.ArrayList(*Entry) = .empty,
    index: usize = 0,
    first: usize,
    end: usize = 0,
    visible: bool,
    secure: bool,
    path: wire.Z,
    name: wire.Str = "",
    doc: ?text.Document = null,
    interfaces: wire.Interfaces = .empty,
    states: u64 = 0,

    pub fn description(self: *const Entry) wire.Str {
        return self.node.description orelse self.node.tooltip orelse "";
    }
    pub fn isSelected(self: *const Entry) bool {
        return self.node.selected orelse (self.node.role == .radio_button and self.node.toggled == .true);
    }
    pub fn selectedChild(self: *const Entry, index: usize) ?*Entry {
        var count: usize = 0;
        for (self.children.items) |e| if (e.isSelected()) {
            if (count == index) return e;
            count += 1;
        };
        return null;
    }
    fn finish(self: *Entry, arena: Allocator, subtree: []Entry, active: bool, focus: bool) !void {
        const n = self.node;
        if (roles.input(n.role) or n.role == .document or n.role == .terminal or n.role == .label) {
            var has_text = n.value != null or roles.input(n.role);
            for (subtree[1..]) |e| if (e.node.text_run != null) {
                has_text = true;
                break;
            };
            if (has_text) self.doc = try text.Document.init(arena, subtree, self.secure);
        }
        if (n.role == .label) {
            // Static text names come from the value, including text runs.
            // Suppress both strings when this is inside a password subtree.
            if (!self.secure) self.name = n.value orelse if (self.doc) |doc| doc.bytes else n.label orelse "";
        } else if (n.label) |label| {
            self.name = label;
        } else if (roles.takesLabel(n.role)) {
            var label: std.ArrayList(u8) = .empty;
            for (self.children.items) |child| {
                if (child.node.role != .label and child.node.role != .image) continue;
                if (child.name.len == 0) continue;
                if (label.items.len > 0) try label.append(arena, ' ');
                try label.appendSlice(arena, child.name);
            }
            self.name = label.items;
        }
        self.states = roles.states(n, self.parent == null, active, focus, self.doc != null);
        self.interfaces = .initMany(&.{ .accessible, .component });
        switch (n.role) {
            .canvas, .doc_cover, .graphics_symbol, .image, .svg_root => if (!self.secure) self.interfaces.insert(.image),
            else => {},
        }
        if (roles.actionCount(n) != 0) self.interfaces.insert(.action);
        if (n.numeric_value != null and !self.secure) self.interfaces.insert(.value);
        if (self.doc != null) {
            self.interfaces.insert(.text);
            const editable = n.supportsAction(.set_value) or n.supportsAction(.replace_selected_text);
            if (roles.input(n.role) and !self.secure and editable) self.interfaces.insert(.editable_text);
        }
        if (roles.selection(n.role)) self.interfaces.insert(.selection);
    }
};

pub const Point = struct { x: f64 = 0, y: f64 = 0 };
pub fn shift(r: Rect, delta: Point) Rect {
    return .{ .x0 = r.x0 + delta.x, .y0 = r.y0 + delta.y, .x1 = r.x1 + delta.x, .y1 = r.y1 + delta.y };
}
pub fn pixel(v: f64) i32 {
    if (std.math.isNan(v)) return 0;
    return @intFromFloat(std.math.clamp(@round(v), @as(f64, std.math.minInt(i32)), @as(f64, std.math.maxInt(i32))));
}

pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    frame: ax.TreeUpdate,
    entries: []Entry,
    lookup: []?*Entry,
    active: bool,
    geometry: ?Geometry,

    const Visit = struct { source: usize, parent: ?*Entry, secure: bool, next: usize = 0, first: usize = 0 };

    /// Build transactionally without recursing on user-controlled depth.
    /// The full frame stays retained for every borrowed node and text slice.
    pub fn init(allocator: Allocator, serial: u64, frame: ax.TreeUpdate, active: bool, geometry: ?Geometry) !Snapshot {
        const root = frame.indexOf(frame.tree.root) orelse return error.MissingRoot;
        if (frame.indexOf(frame.focus) == null) return error.MissingFocus;
        var arena: std.heap.ArenaAllocator = .init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const entries = try a.alloc(Entry, frame.nodes.len);
        const lookup = try a.alloc(?*Entry, frame.nodes.len);
        @memset(lookup, null);
        var stack: std.ArrayList(Visit) = .empty;
        defer stack.deinit(allocator);
        try stack.append(allocator, .{ .source = root, .parent = null, .secure = false });
        var count: usize = 0;
        while (stack.items.len > 0) {
            const v = &stack.items[stack.items.len - 1];
            const source = &frame.nodes[v.source];
            const n = &source.node;
            if (v.next == 0) {
                if (lookup[v.source] != null) return error.RepeatedChild;
                if (n.text_run != null and n.children.len != 0) return error.InvalidTextRun;
                const e = &entries[count];
                v.first = count;
                lookup[v.source] = e;
                count += 1;
                const visible = v.source == root or (active and frame.focus == source.id) or (n.role != .generic_container and n.role != .text_run);
                e.* = .{
                    .id = source.id,
                    .node = n,
                    .parent = v.parent,
                    .first = v.first,
                    .visible = visible,
                    .secure = v.secure or n.role == .password_input,
                    .path = if (visible) try std.fmt.allocPrintSentinel(a, wire.prefix ++ "{d}/{d}", .{ serial, source.id }, 0) else "",
                };
                if (visible) if (v.parent) |parent| {
                    e.index = parent.children.items.len;
                    try parent.children.append(a, e);
                };
            }
            const e = &entries[v.first];
            if (v.next < n.children.len) {
                const child = frame.indexOf(n.children[v.next]) orelse return error.MissingChild;
                v.next += 1;
                try stack.append(allocator, .{ .source = child, .parent = if (e.visible) e else v.parent, .secure = e.secure });
            } else {
                e.end = count;
                if (e.visible) try e.finish(a, entries[v.first..count], active, frame.focus == source.id);
                _ = stack.pop();
            }
        }
        if (count != entries.len) return error.DisconnectedNode;
        return .{ .arena = arena, .frame = frame.clone(), .entries = entries, .lookup = lookup, .active = active, .geometry = geometry };
    }
    pub fn deinit(self: *Snapshot) void {
        self.frame.deinit();
        self.arena.deinit();
        self.* = undefined;
    }
    pub fn find(self: *const Snapshot, id: ax.NodeId) ?*Entry {
        const e = self.lookup[self.frame.indexOf(id) orelse return null] orelse return null;
        return if (e.visible) e else null;
    }
    pub fn screen(self: *const Snapshot, e: *const Entry) ?Rect {
        if (self.geometry) |g| {
            if (e.parent == null) return g.outer;
            return shift(e.node.bounds orelse return null, .{ .x = g.inner.x0, .y = g.inner.y0 });
        }
        return e.node.bounds;
    }
    /// Wayland has no global offset. Preserve its device-local coordinates.
    fn origin(self: *const Snapshot, e: *const Entry, coord: u32) !Point {
        const r: Rect = switch (coord) {
            0 => return .{},
            1 => if (self.geometry) |g| g.outer else .{},
            2 => if (e.parent) |parent| self.screen(parent) orelse .{} else .{},
            else => return error.InvalidArgs,
        };
        return .{ .x = r.x0, .y = r.y0 };
    }
    pub fn localOffset(self: *const Snapshot, e: *const Entry, coord: u32) !Point {
        const o = try self.origin(e, coord);
        const inner = if (self.geometry) |g| g.inner else Rect{};
        return .{ .x = inner.x0 - o.x, .y = inner.y0 - o.y };
    }
    pub fn bounds(self: *const Snapshot, e: *const Entry, coord: u32) !?Rect {
        const o = try self.origin(e, coord);
        return shift(self.screen(e) orelse return null, .{ .x = -o.x, .y = -o.y });
    }
    pub fn hit(self: *const Snapshot, start: *Entry, x: f64, y: f64, coord: u32) !?*Entry {
        const o = try self.origin(start, coord);
        const px = x + o.x;
        const py = y + o.y;
        // Reverse preorder visits the last-painted descendants before
        // testing their ancestor. A parent need not have bounds and GPUI
        // does not imply clipping at every container boundary.
        var i = start.end;
        while (i > start.first) {
            i -= 1;
            const e = &self.entries[i];
            if (e.visible and text.contains(self.screen(e) orelse continue, px, py)) return e;
        }
        return null;
    }
};
