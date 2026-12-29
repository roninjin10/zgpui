//! NSAccessibility text for the Zig rewrite under Apache-2.0 of
//! crates/gpui_platform_macos/src/window.rs. The portable tree indexes
//! editor-defined units, while AppKit uses UTF-16 offsets in the whole field.
const std = @import("std");
const n = @import("native.zig");
const a = @import("../a11y.zig");
const send = n.send;
const Range = n.Range;
const Id = n.Id;

/// A borrowed postorder subtree. Avoid allocating an index or concatenating
/// text when the caller asks only for a length, selection or action.
pub const Text = struct {
    entries: []const a.NodeEntry,
    value: ?[]const u8,
    selection: ?a.TextSelection,

    pub fn init(tree: a.TreeUpdate, id: a.NodeId) ?Text {
        const end = tree.indexOf(id) orelse return null;
        const root = tree.nodes[end].node;
        if (root.role == .password_input) return null;
        var start = end;
        while (tree.nodes[start].node.children.len != 0) {
            const child = tree.indexOf(tree.nodes[start].node.children[0]) orelse return null;
            if (child >= start) return null;
            start = child;
        }
        const entries = tree.nodes[start .. end + 1];
        const has_runs = for (entries) |*entry| {
            if (entry.node.text_run != null) break true;
        } else false;
        if (!has_runs and root.value == null) return null;
        return .{
            .entries = if (has_runs) entries else &.{},
            .value = if (has_runs) null else root.value,
            .selection = root.text_selection,
        };
    }
    fn units(bytes: []const u8) usize {
        // All native tree values were validated when the frame was built.
        return std.unicode.calcUtf16LeLen(bytes) catch unreachable;
    }
    pub fn length(self: Text) usize {
        if (self.value) |v| return units(v);
        var total: usize = 0;
        for (self.entries) |*entry| {
            if (entry.node.text_run != null) total += units(entry.node.value.?);
        }
        return total;
    }
    fn offset(self: Text, position: a.TextPosition) ?usize {
        var total: usize = 0;
        for (self.entries) |*entry| {
            const run = entry.node.text_run orelse continue;
            const bytes = entry.node.value.?;
            if (entry.id == position.node) return total + units(bytes[0 .. run.byteOffset(position.character_index) orelse return null]);
            total += units(bytes);
        }
        return null;
    }
    fn positionAt(self: Text, target: usize, round_up: bool) ?a.TextPosition {
        var total: usize = 0;
        for (self.entries) |*entry| {
            const run = entry.node.text_run orelse continue;
            const bytes = entry.node.value.?;
            var begin: usize = 0;
            for (run.character_lengths, 0..) |count, index| {
                const end = begin + count;
                const next = total + units(bytes[begin..end]);
                if (target < next) {
                    const advance = target > total and round_up;
                    return .{ .node = entry.id, .character_index = index + @as(usize, @intFromBool(advance)) };
                }
                begin = end;
                total = next;
            }
            if (target == total) return .{ .node = entry.id, .character_index = run.character_lengths.len };
        }
        return null;
    }
    pub fn selected(self: Text) Range {
        const selection = self.selection orelse return .{};
        const start = self.offset(selection.anchor) orelse return .{};
        const end = self.offset(selection.focus) orelse return .{};
        return .{ .location = @min(start, end), .length = @max(start, end) - @min(start, end) };
    }
    pub fn toSelection(self: Text, value: Range) ?a.TextSelection {
        const range = value.utf16() orelse return null;
        return .{
            .anchor = self.positionAt(range.start, false) orelse return null,
            .focus = self.positionAt(range.end, range.end != range.start) orelse return null,
        };
    }
    pub fn string(self: Text) ?Id {
        if (self.value) |v| return n.ns(v) catch null;
        const result = n.get(n.class("NSMutableString"), "string") orelse return null;
        for (self.entries) |*entry| {
            if (entry.node.text_run == null) continue;
            const part = n.ns(entry.node.value.?) catch return null;
            send(void, result, "appendString:", .{part});
        }
        return result;
    }
    pub fn substring(self: Text, range: Range) ?Id {
        const r = range.utf16() orelse return null;
        const s = self.string() orelse return null;
        if (r.end > send(usize, s, "length", .{})) return null;
        return send(?Id, s, "substringWithRange:", .{range});
    }
    // Let NSString handle CRLF, Unicode paragraph separators and the empty
    // final line according to the same rules used by the AppKit text system.
    pub fn line(self: Text, index: usize) ?usize {
        const s = self.string() orelse return null;
        const len = send(usize, s, "length", .{});
        if (index > len) return null;
        const target = send(Range, s, "lineRangeForRange:", .{Range{ .location = index }});
        var start: usize = 0;
        var number: usize = 0;
        while (start < target.location) : (number += 1) {
            const r = send(Range, s, "lineRangeForRange:", .{Range{ .location = start }});
            if (r.length == 0) return null;
            start += r.length;
        }
        return number;
    }
    pub fn rangeForLine(self: Text, number: usize) Range {
        const s = self.string() orelse return .{};
        const len = send(usize, s, "length", .{});
        var start: usize = 0;
        var i: usize = 0;
        while (start <= len) : (i += 1) {
            const r = send(Range, s, "lineRangeForRange:", .{Range{ .location = start }});
            if (r.location != start) return .{};
            if (i == number) return r;
            if (r.length == 0) break;
            start += r.length;
        }
        return .{};
    }
};
