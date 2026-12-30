//! AT-SPI methods and ActionRequest translation for the Apache-2.0 Zig
//! rewrite of crates/gpui_platform_linux/src/linux/{x11,wayland}/window.rs.
const std = @import("std");
const ax = @import("../a11y.zig");
const w = @import("wire.zig");
const roles = @import("roles.zig");
const tree = @import("tree.zig");
const text = @import("text.zig");
const service = @import("service.zig");
const Entry = tree.Entry;
const Window = service.Window;
const Allocator = std.mem.Allocator;
const V = w.Value;
const Str = w.Str;
const Args = w.Args;
const eq = w.eq;

fn attr(a: Allocator, list: *std.ArrayList(V), key: Str, value: ?Str) !void {
    if (value) |s| try list.append(a, .{ .entry = try w.values(a, &.{ V.string(key), V.string(s) }) });
}
pub fn attributes(a: Allocator, entry: ?*Entry) !V {
    var list: std.ArrayList(V) = .empty;
    if (entry) |e| {
        const n = e.node;
        try attr(a, &list, "id", n.author_id);
        try attr(a, &list, "roledescription", n.role_description);
        try attr(a, &list, "keyshortcuts", n.keyboard_shortcut);
        if (e.doc == null or e.doc.?.len() == 0) try attr(a, &list, "placeholder-text", n.placeholder);
        if (n.role == .@"switch") try attr(a, &list, "xml-roles", "switch");
        if (roles.role(n) == .landmark) try attr(a, &list, "xml-roles", switch (n.role) {
            .content_info, .footer => "contentinfo",
            .header => "banner",
            else => blk: {
                const tag = @tagName(n.role);
                if (std.mem.startsWith(u8, tag, "doc_")) break :blk try std.fmt.allocPrint(a, "doc-{s}", .{tag[4..]});
                break :blk tag;
            },
        });
        var size = n.size_of_set;
        var p = e.parent;
        while (size == null and p != null) : (p = p.?.parent) size = p.?.node.size_of_set;
        inline for (.{ "level", "posinset", "setsize", "rowindex", "colindex", "rowcount", "colcount" }, .{ n.level, n.position_in_set, size, n.row_index, n.column_index, n.row_count, n.column_count }, 0..) |name, v, i| {
            if (v) |number| try attr(a, &list, name, try std.fmt.allocPrint(a, "{d}", .{number +| @as(usize, if (i == 1 or i == 3 or i == 4) 1 else 0)}));
        }
    }
    return V.list("{ss}", list.items);
}

pub fn relations(svc: *service.Service, a: Allocator, entry: ?*Entry) !V {
    var list: std.ArrayList(V) = .empty;
    if (entry) |e| {
        if (roles.takesLabel(e.node.role) and e.node.label == null) {
            var refs: std.ArrayList(V) = .empty;
            for (e.children.items) |child| {
                if (child.node.role == .label or child.node.role == .image) try refs.append(a, try svc.entryRef(a, child));
            }
            if (refs.items.len > 0) try list.append(a, try V.tuple(a, &.{ .{ .u = 2 }, V.list("(so)", refs.items) }));
        }
        if (e.parent) |parent| {
            if ((e.node.role == .label or e.node.role == .image) and roles.takesLabel(parent.node.role) and parent.node.label == null)
                try list.append(a, try V.tuple(a, &.{ .{ .u = 1 }, V.list("(so)", try w.values(a, &.{try svc.entryRef(a, parent)})) }));
        }
    }
    return V.list("(ua(so))", list.items);
}

fn one(a: Allocator, v: V) !Args {
    return w.values(a, &.{v});
}
fn boolResult(a: Allocator, b: bool) !Args {
    return one(a, V.boolean(b));
}

pub fn invoke(svc: *service.Service, a: Allocator, target: service.Target, iface: w.Interface, member: Str, args: Args) !Args {
    const win = target.window.?;
    const e = target.entry.?;
    return switch (iface) {
        .component, .image => component(svc, a, win, e, member, args),
        .action => action(a, win, e, member, args),
        .selection => selection(svc, a, win, e, member, args),
        .text => textMethod(a, win, e, member, args),
        .editable_text => edit(a, win, e, member, args),
        else => error.UnknownMethod,
    };
}
fn action(a: Allocator, win: *Window, e: *Entry, m: Str, args: Args) !Args {
    const n = e.node;
    const key = if (n.access_key != null or n.keyboard_shortcut != null)
        try std.fmt.allocPrint(a, "{s};;{s}", .{ n.access_key orelse "", n.keyboard_shortcut orelse "" })
    else
        "";
    if (eq(m, "GetActions")) {
        const list = try a.alloc(V, roles.actionCount(n));
        for (list, 0..) |*slot, i| {
            const act = roles.actionAt(n, i).?;
            slot.* = try V.tuple(a, &.{ V.string(act.name), V.string(""), V.string(if (i == 0) key else "") });
        }
        return one(a, V.list("(sss)", list));
    }
    const item = roles.actionAt(n, std.math.cast(usize, args[0].i) orelse std.math.maxInt(usize));
    if (eq(m, "DoAction")) {
        const act = item orelse return boolResult(a, false);
        const data: ?ax.ActionData = switch (act.action) {
            .scroll_up, .scroll_down, .scroll_left, .scroll_right => .{ .scroll_unit = .item },
            else => null,
        };
        return boolResult(a, win.action(e, act.action, data));
    }
    if (item == null or eq(m, "GetDescription")) return one(a, V.string(""));
    if (eq(m, "GetKeyBinding")) return one(a, V.string(if (args[0].i == 0) key else ""));
    return one(a, V.string(item.?.name));
}
fn choose(win: *Window, e: *Entry, selected: bool) bool {
    if (e.node.disabled or (e.node.selected == null and e.node.role != .radio_button)) return false;
    if (e.isSelected() == selected) return true;
    return win.action(e, .click, null);
}
fn selection(svc: *service.Service, a: Allocator, win: *Window, e: *Entry, m: Str, args: Args) !Args {
    if (eq(m, "SelectAll")) return boolResult(a, e.children.items.len == 1 and choose(win, e.children.items[0], true));
    if (eq(m, "ClearSelection")) {
        for (e.children.items) |child| if (child.isSelected() and !choose(win, child, false)) return boolResult(a, false);
        return boolResult(a, true);
    }
    const i = std.math.cast(usize, args[0].i) orelse std.math.maxInt(usize);
    if (eq(m, "GetSelectedChild")) return one(a, try svc.entryRef(a, e.selectedChild(i)));
    if (eq(m, "DeselectSelectedChild")) return boolResult(a, choose(win, e.selectedChild(i) orelse return boolResult(a, false), false));
    if (i >= e.children.items.len) return boolResult(a, false);
    const child = e.children.items[i];
    if (eq(m, "IsChildSelected")) return boolResult(a, child.isSelected());
    return boolResult(a, choose(win, child, eq(m, "SelectChild")));
}

pub fn rectArgs(a: Allocator, r: ?ax.Rect) !Args {
    const b = r orelse return w.values(a, &.{ V.int(-1), V.int(-1), V.int(-1), V.int(-1) });
    return w.values(a, &.{ V.int(tree.pixel(b.x0)), V.int(tree.pixel(b.y0)), V.int(tree.pixel(@max(b.x1 - b.x0, 0))), V.int(tree.pixel(@max(b.y1 - b.y0, 0))) });
}
fn scroll(win: *Window, e: *Entry, kind: u32) !bool {
    const data: ?ax.ActionData = if (kind == 6) null else .{ .scroll_hint = switch (kind) {
        0 => .top_left,
        1 => .bottom_right,
        2 => .top_edge,
        3 => .bottom_edge,
        4 => .left_edge,
        5 => .right_edge,
        else => return error.InvalidArgs,
    } };
    return win.action(e, .scroll_into_view, data);
}
fn scrollTo(win: *Window, e: *Entry, coord: u32, x: i32, y: i32) !bool {
    const o = try win.snapshot.?.localOffset(e, coord);
    return win.action(e, .scroll_to_point, .{ .scroll_to_point = .{ .x = @as(f64, @floatFromInt(x)) - o.x, .y = @as(f64, @floatFromInt(y)) - o.y } });
}
fn component(svc: *service.Service, a: Allocator, win: *Window, e: *Entry, m: Str, args: Args) !Args {
    const snap = &win.snapshot.?;
    if (eq(m, "Contains") or eq(m, "GetAccessibleAtPoint")) {
        const x: f64 = @floatFromInt(args[0].i);
        const y: f64 = @floatFromInt(args[1].i);
        if (eq(m, "Contains")) return boolResult(a, if (try snap.bounds(e, args[2].u)) |r| text.contains(r, x, y) else false);
        return one(a, try svc.entryRef(a, try snap.hit(e, x, y, args[2].u)));
    }
    const extents = eq(m, "GetExtents") or eq(m, "GetImageExtents");
    const position = eq(m, "GetPosition") or eq(m, "GetImagePosition");
    if (extents or position or eq(m, "GetSize") or eq(m, "GetImageSize")) {
        const coord: u32 = if (args.len > 0) args[0].u else if (eq(m, "GetImageSize")) 1 else 0;
        const rect = try rectArgs(a, try snap.bounds(e, coord));
        if (extents) return one(a, .{ .record = rect });
        return if (position) rect[0..2] else rect[2..4];
    }
    if (eq(m, "GetLayer")) return one(a, .{ .u = if (e.parent == null) 7 else if (e.node.role == .menu_list_popup or e.node.role == .tooltip) 5 else 3 });
    if (eq(m, "GetMDIZOrder")) return one(a, .{ .n = 0 });
    if (eq(m, "GetAlpha")) return one(a, V.number(1));
    if (eq(m, "GrabFocus")) return boolResult(a, win.action(e, .focus, null));
    if (eq(m, "ScrollTo")) return boolResult(a, try scroll(win, e, args[0].u));
    if (eq(m, "ScrollToPoint")) return boolResult(a, try scrollTo(win, e, args[0].u, args[1].i, args[2].i));
    // GPUI exposes no resize or reposition action on an accessibility node.
    return boolResult(a, false);
}

fn setSelection(win: *Window, e: *Entry, start: i32, end: i32) bool {
    const doc = e.doc.?;
    const anchor = doc.position(std.math.cast(usize, start) orelse return false) orelse return false;
    const focus = doc.position(std.math.cast(usize, end) orelse return false) orelse return false;
    return win.action(e, .set_text_selection, .{ .set_text_selection = .{ .anchor = anchor, .focus = focus } });
}
fn textMethod(a: Allocator, win: *Window, e: *Entry, m: Str, args: Args) !Args {
    const doc = e.doc.?;
    const snap = &win.snapshot.?;
    if (eq(m, "GetText")) {
        const r = doc.range(args[0].i, args[1].i) orelse return error.InvalidArgs;
        return one(a, V.string(doc.slice(r)));
    }
    if (eq(m, "GetCharacterAtOffset")) return one(a, V.int(doc.scalarAt(std.math.cast(usize, args[0].i) orelse return one(a, V.int(-1)))));
    if (eq(m, "GetNSelections")) return one(a, V.int(@intFromBool(doc.selection != null)));
    if (eq(m, "GetSelection")) {
        if (args[0].i != 0 or doc.selection == null) return error.InvalidArgs;
        return w.values(a, &.{ V.int(doc.selection.?.start), V.int(doc.selection.?.end) });
    }
    if (eq(m, "SetCaretOffset")) return boolResult(a, setSelection(win, e, args[0].i, args[0].i));
    if (eq(m, "SetSelection")) return boolResult(a, args[0].i == 0 and setSelection(win, e, args[1].i, args[2].i));
    if (eq(m, "AddSelection")) return boolResult(a, doc.selection == null and setSelection(win, e, args[0].i, args[1].i));
    if (eq(m, "RemoveSelection")) {
        if (args[0].i != 0 or doc.selection == null) return boolResult(a, false);
        const caret = V.int(doc.caret.?).i;
        return boolResult(a, setSelection(win, e, caret, caret));
    }
    if (eq(m, "GetOffsetAtPoint")) {
        const o = try snap.localOffset(e, args[2].u);
        const i = doc.atPoint(@as(f64, @floatFromInt(args[0].i)) - o.x, @as(f64, @floatFromInt(args[1].i)) - o.y);
        return one(a, if (i) |index| V.int(index) else V.int(-1));
    }
    if (eq(m, "GetCharacterExtents") or eq(m, "GetRangeExtents")) {
        const o = try snap.localOffset(e, args[args.len - 1].u);
        const b = if (args.len == 2) doc.unitBounds(std.math.cast(usize, args[0].i) orelse return error.InvalidArgs) else doc.bounds(doc.range(args[0].i, args[1].i) orelse return error.InvalidArgs);
        return rectArgs(a, if (b) |r| tree.shift(r, o) else null);
    }
    if (eq(m, "GetBoundedRanges")) return bounded(a, doc, try snap.localOffset(e, args[4].u), args);
    if (eq(m, "ScrollSubstringTo") or eq(m, "ScrollSubstringToPoint")) {
        if (doc.range(args[0].i, args[1].i) == null) return boolResult(a, false);
        return boolResult(a, if (args.len == 3) try scroll(win, e, args[2].u) else try scrollTo(win, e, args[2].u, args[3].i, args[4].i));
    }
    // The portable tree contains no font or per-range styling.
    if (eq(m, "GetAttributeValue")) return one(a, V.string(""));
    if (eq(m, "GetDefaultAttributes") or eq(m, "GetDefaultAttributeSet")) return one(a, V.list("{ss}", &.{}));
    if (eq(m, "GetAttributes") or eq(m, "GetAttributeRun")) return w.values(a, &.{ V.list("{ss}", &.{}), V.int(0), V.int(doc.len()) });
    const kind: text.Boundary = if (eq(m, "GetStringAtOffset")) switch (args[1].u) {
        0 => .character,
        1 => .word,
        2 => .sentence,
        3 => .line,
        4 => .paragraph,
        else => return error.InvalidArgs,
    } else switch (args[1].u) {
        0 => .character,
        1 => .word,
        2 => .word_end,
        3 => .sentence,
        4 => .sentence_end,
        5 => .line,
        6 => .line_end,
        else => return error.InvalidArgs,
    };
    const at = std.math.cast(usize, args[0].i) orelse return error.InvalidArgs;
    if (at > doc.len()) return error.InvalidArgs;
    const r = doc.around(at, kind, if (eq(m, "GetTextBeforeOffset")) -1 else if (eq(m, "GetTextAfterOffset")) 1 else 0);
    return w.values(a, &.{ V.string(doc.slice(r)), V.int(r.start), V.int(r.end) });
}

fn clipped(min: f64, max: f64, lo: f64, hi: f64, clip: u32) bool {
    return min >= hi or max <= lo or (clip & 1 != 0 and min < lo) or (clip & 2 != 0 and max > hi);
}
fn bounded(a: Allocator, doc: text.Document, o: tree.Point, args: Args) !Args {
    const x = @as(f64, @floatFromInt(args[0].i)) - o.x;
    const y = @as(f64, @floatFromInt(args[1].i)) - o.y;
    const right = x + @as(f64, @floatFromInt(args[2].i));
    const bottom = y + @as(f64, @floatFromInt(args[3].i));
    if (args[5].u > 3 or args[6].u > 3) return error.InvalidArgs;
    var list: std.ArrayList(V) = .empty;
    var start: ?usize = null;
    for (0..doc.len() + 1) |i| {
        if (doc.unitBounds(i)) |b| {
            if (!clipped(b.x0, b.x1, x, right, args[5].u) and !clipped(b.y0, b.y1, y, bottom, args[6].u)) {
                if (start == null) start = i;
                continue;
            }
        }
        if (start) |s| {
            try list.append(a, try V.tuple(a, &.{ V.int(s), V.int(i), V.string(doc.slice(.{ .start = s, .end = i })), try V.int(0).boxed(a, "i") }));
            start = null;
        }
    }
    return one(a, V.list("(iisv)", list.items));
}

fn edit(a: Allocator, win: *Window, e: *Entry, m: Str, args: Args) !Args {
    const doc = e.doc.?;
    const set = eq(m, "SetTextContents");
    const insert = eq(m, "InsertText");
    const r = if (set) text.Range{ .start = 0, .end = doc.len() } else doc.range(args[0].i, if (insert) args[0].i else args[1].i) orelse return boolResult(a, false);
    var middle: Str = if (set) args[0].s else "";
    if (insert) {
        const count = args[2].i;
        const s = args[1].s;
        if (count < -1 or count > s.len) return boolResult(a, false);
        middle = if (count < 0) s else s[0..@intCast(count)];
        if (!std.unicode.utf8ValidateSlice(middle)) return boolResult(a, false);
    }
    if (e.node.supportsAction(.set_value)) {
        const value = if (set) middle else try std.mem.concat(a, u8, &.{ doc.bytes[0..doc.byteAt(r.start)], middle, doc.bytes[doc.byteAt(r.end)..] });
        return boolResult(a, win.action(e, .set_value, .{ .value = value }));
    }
    // Selection and replacement are ordered by the GPUI callback FIFO.
    // Refuse edits that would split a multi-scalar editor unit.
    const selected = if (doc.selection) |range| std.meta.eql(range, r) else doc.caret == r.start and r.start == r.end;
    if (!selected) {
        if (!doc.isBoundary(r.start) or !doc.isBoundary(r.end)) return boolResult(a, false);
        if (!setSelection(win, e, V.int(r.start).i, V.int(r.end).i)) return boolResult(a, false);
    }
    return boolResult(a, win.action(e, .replace_selected_text, .{ .value = middle }));
}
