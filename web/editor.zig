//! An editable line for the web example. The model owns UTF-8 and the
//! platform handler exposes UTF-16 ranges, including the composition mark.
const std = @import("std");
const ui = @import("zgpui");
const W = ui.Window;
const App = ui.App;
const R = ui.UTF16Range;
const A = std.mem.Allocator;
const Bounds = ui.input.Bounds;
const Editor = @This();

focus: ui.FocusHandle,
value: []u8 = &.{},
selection: R = .caret(0),
marked: ?R = null,
bounds: Bounds = .{},

pub fn deinit(self: *Editor) void {
    self.focus.deinit();
    std.heap.wasm_allocator.free(self.value);
}
pub fn prepare(_: Bounds, _: *W, _: *App) void {}
pub fn call(self: *Editor, bounds: Bounds, _: void, w: *W, cx: *App) !void {
    self.bounds = bounds;
    try w.handleInput(&self.focus, try .init(cx.allocator, Handler{ .editor = self }));
}

const Offset = struct { byte: usize, unit: usize };
fn offset(self: *const Editor, target: usize) Offset {
    var it = std.unicode.Utf8View.initUnchecked(self.value).iterator();
    var unit: usize = 0;
    var byte: usize = 0;
    while (unit < target) {
        const cp = it.nextCodepointSlice() orelse break;
        unit += if (cp.len == 4) @as(usize, 2) else 1;
        byte += cp.len;
    }
    return .{ .byte = byte, .unit = unit };
}
fn units(s: []const u8) usize {
    return std.unicode.calcUtf16LeLen(s) catch unreachable;
}
const Handler = struct {
    editor: *Editor,
    pub fn selectedTextRange(self: *Handler, _: bool, _: *W, _: *App) ?ui.UTF16Selection {
        return .{ .range = self.editor.selection };
    }
    pub fn markedTextRange(self: *Handler, _: *W, _: *App) ?R {
        return self.editor.marked;
    }
    pub fn unmarkText(self: *Handler, _: *W, _: *App) void {
        self.editor.marked = null;
    }
    pub fn setSelectedTextRange(self: *Handler, range: R, w: *W, _: *App) void {
        const e = self.editor;
        e.selection = .init(e.offset(range.start).unit, e.offset(range.end).unit);
        e.marked = null;
        w.notifyTextSelectionChanged(&e.focus);
    }
    pub fn textInputEditableRange(self: *Handler, _: *W, _: *App) ?R {
        return .init(0, units(self.editor.value));
    }
    pub fn textForRange(self: *Handler, a: A, r: R, adjusted: *?R, _: *W, _: *App) A.Error!?[]u8 {
        const e = self.editor;
        const lo = e.offset(r.start);
        const hi = e.offset(r.end);
        adjusted.* = .init(lo.unit, hi.unit);
        return try a.dupe(u8, e.value[lo.byte..hi.byte]);
    }
    pub fn replaceTextInRange(self: *Handler, r: ?R, text: []const u8, w: *W, _: *App) A.Error!void {
        const e = self.editor;
        const target = r orelse e.marked orelse e.selection;
        const lo = e.offset(target.start);
        const hi = e.offset(target.end);
        const a = std.heap.wasm_allocator;
        const next = try std.mem.concat(a, u8, &.{ e.value[0..lo.byte], text, e.value[hi.byte..] });
        a.free(e.value);
        e.value = next;
        e.selection = .caret(lo.unit + units(text));
        e.marked = null;
        w.notifyTextInputChanged(&e.focus);
        w.refresh();
    }
    pub fn replaceAndMarkTextInRange(self: *Handler, r: ?R, text: []const u8, selection: ?R, w: *W, cx: *App) A.Error!void {
        try self.replaceTextInRange(r, text, w, cx);
        const e = self.editor;
        const start = e.selection.end - units(text);
        e.marked = .init(start, e.selection.end);
        if (selection) |sel| e.selection = .init(start + sel.start, start + sel.end);
    }
    pub fn boundsForRange(self: *Handler, _: R, _: *W, _: *App) ?Bounds {
        return self.editor.bounds;
    }
    pub fn characterIndexForPoint(self: *Handler, _: ui.input.Point, _: *W, _: *App) ?usize {
        return self.editor.selection.end;
    }
};
