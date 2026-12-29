//! Multi-line input. Zig rewrite under Apache-2.0 of
//! crates/gpui/examples/view_example/example_text_area.rs at 8033604e6b36.
const gpui = @import("zgpui");
const edit = @import("example_editor.zig");
const Source = @import("example_input.zig").Source;

/// The row count controls both the outer box and the cached editor bounds.
/// Like Input, each constructor takes ownership of its handle.
pub const TextArea = struct {
    source: Source,
    rows: usize,
    text_color: ?gpui.Hsla = null,
    label: []const u8 = "Text area",
    pub fn init(value: edit.Value, rows: usize) TextArea {
        return .{ .source = .{ .value = value }, .rows = rows };
    }
    pub fn editor(handle: edit.Handle, rows: usize) TextArea {
        return .{ .source = .{ .editor = handle }, .rows = rows };
    }
    pub fn deinit(self: *TextArea) void {
        self.source.deinit();
    }
    pub fn entityId(self: *const TextArea) gpui.EntityId {
        return self.source.entityId();
    }
    pub fn color(self: TextArea, value: gpui.Hsla) TextArea {
        var result = self;
        result.text_color = value;
        return result;
    }
    pub fn named(self: TextArea, name: []const u8) TextArea {
        var result = self;
        result.label = name;
        return result;
    }
    pub fn render(self: TextArea, w: *gpui.Window, cx: *gpui.App) !gpui.Div(gpui.Window) {
        return self.source.field(w, cx, gpui.px(400), self.text_color, self.rows, self.label);
    }
};
