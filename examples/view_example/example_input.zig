//! String-backed or editor-backed single line input. Zig rewrite under
//! Apache-2.0 of crates/gpui/examples/view_example/example_input.rs at
//! 8033604e6b36. Both kinds of field use the same focus and chrome.
const gpui = @import("zgpui");
const edit = @import("example_editor.zig");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const px = gpui.px;
const hsla = gpui.hsla;

pub const Source = union(enum) {
    value: edit.Value,
    editor: edit.Handle,

    pub fn deinit(self: *Source) void {
        switch (self.*) {
            inline else => |*owner| owner.deinit(),
        }
    }
    pub fn entityId(self: *const Source) gpui.EntityId {
        return switch (self.*) {
            inline else => |*owner| owner.entityId(),
        };
    }
    const Make = struct {
        value: *const edit.Value,
        w: *Window,
        pub fn call(self: *const Make, cx: *gpui.Context(edit.Editor)) !edit.Editor {
            return edit.Editor.over(self.value, self.w, cx);
        }
    };
    const Store = struct {
        value: *const edit.Value,
        pub fn call(self: *const Store, w: *Window, cx: *gpui.Context(edit.Handle)) !edit.Handle {
            return cx.app.new(edit.Editor, &Make{ .value = self.value, .w = w });
        }
    };
    fn resolve(self: *const Source, w: *Window, cx: *gpui.App) !edit.Handle {
        switch (self.*) {
            .editor => |*editor| return editor.clone(),
            .value => |*value| {
                // Only the handle is hook state. A blink notifies the editor
                // without triggering a notification of the observed string.
                var stored = try w.useState(edit.Handle, @src(), cx, &Store{ .value = value });
                defer stored.deinit();
                return stored.read(cx).clone();
            },
        }
    }

    const shadow = [_]gpui.BoxShadow{.{
        .color = hsla(220.0 / 360.0, 0.8, 0.5, 0.3),
        .offset = .init(px(0), px(0)),
        .blur_radius = px(4),
        .spread_radius = px(1),
    }};
    pub fn field(self: Source, w: *Window, cx: *gpui.App, width: gpui.Pixels, color: ?gpui.Hsla, rows: ?usize, label: []const u8) !Div {
        var source = self;
        defer source.deinit();
        var editor = try source.resolve(w, cx);
        defer editor.deinit();
        const state = editor.read(cx);
        const focused = w.isFocused(state.focus_handle.id);
        const border = if (focused) hsla(220.0 / 360.0, 0.8, 0.5, 1) else hsla(0, 0, 0.75, 1);
        var result = (try Div.init(cx.allocator)).id(if (rows != null) "text-area" else "input")
            .role(if (rows != null) .multiline_text_input else .text_input).ariaLabel(label)
            .ariaPlaceholder("Type here...").ariaValue(state.value.read(cx).asStr())
            .keyContext("TextInput").trackFocus(&state.focus_handle).cursorText()
            .w(width).bg(gpui.white()).border1().borderColor(border).rounded(px(4)).overflowHidden()
            .lineHeight(px(20)).textSize(px(14)).textColor(color orelse hsla(0, 0, 0.1, 1));
        errdefer result.deinit();
        result = edit.standardActions(result, &editor, rows != null);
        if (focused) result = result.shadow(&shadow);
        var cache = gpui.styled(gpui.StyleRefinement{}).sizeFull();
        if (rows) |count| {
            const height = 20 * @as(f32, @floatFromInt(count));
            cache = cache.h(px(height));
            result = result.h(px(height + 16)).p(px(8));
        } else {
            result = result.h(px(36)).px(px(8)).flex().itemsCenter();
        }
        return result.child(Window.Views.cached(try editor.clone(), cache.finish()));
    }
};

/// Constructors consume a handle. Clone it first if the caller also needs it.
pub const Input = struct {
    source: Source,
    box_width: gpui.Pixels = px(300),
    text_color: ?gpui.Hsla = null,
    label: []const u8 = "Text input",
    pub fn init(value: edit.Value) Input {
        return .{ .source = .{ .value = value } };
    }
    pub fn editor(handle: edit.Handle) Input {
        return .{ .source = .{ .editor = handle } };
    }
    pub fn deinit(self: *Input) void {
        self.source.deinit();
    }
    pub fn entityId(self: *const Input) gpui.EntityId {
        return self.source.entityId();
    }
    pub fn width(self: Input, pixels: gpui.Pixels) Input {
        var result = self;
        result.box_width = pixels;
        return result;
    }
    pub fn color(self: Input, value: gpui.Hsla) Input {
        var result = self;
        result.text_color = value;
        return result;
    }
    pub fn named(self: Input, name: []const u8) Input {
        var result = self;
        result.label = name;
        return result;
    }
    pub fn render(self: Input, w: *Window, cx: *gpui.App) !Div {
        return self.source.field(w, cx, self.box_width, self.text_color, null, self.label);
    }
};
