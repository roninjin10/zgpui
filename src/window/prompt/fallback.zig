//! FallbackPromptRenderer from crates/gpui/src/window/prompts.rs, pinned
//! zed-industries/gpui 8033604e6b36. Zig rewrite under Apache-2.0.
const std = @import("std");
const prompt = @import("../prompt.zig");
const app = @import("../../app.zig");
const App = app.App;
const Window = @import("../../window.zig").Window;
const Div = @import("../../div.zig").Div(Window);
const platform = @import("../../platform_types.zig");
const PromptButton = platform.PromptButton;
const PromptLevel = platform.PromptLevel;
const FocusHandle = @import("../../focus.zig").FocusHandle;
const SharedString = @import("../../shared_string.zig").SharedString;
const color = @import("../../color.zig");
const EntityId = @import("../../entity.zig").EntityId;
const ClickEvent = @import("../../interactive.zig").ClickEvent;
const Allocator = std.mem.Allocator;

/// Install with App.setPromptBuilder to use the fallback on every platform.
pub fn fallbackPromptRenderer(level: PromptLevel, message: []const u8, detail: ?[]const u8, actions: []const PromptButton, handle: prompt.PromptHandle, window: *Window, cx: *App) !prompt.RenderablePromptHandle {
    var renderer = try FallbackPromptRenderer.init(cx, level, message, detail, actions);
    var view = cx.create(renderer) catch |err| {
        renderer.deinit();
        return err;
    };
    errdefer view.deinit();
    return handle.withView(view, window, cx);
}

/// The focused panel, optional detail row, and one clickable row per action.
/// All severity levels use the same styling. The pinned renderer defines no
/// implicit default or cancel key binding and grants no button initial focus.
pub const FallbackPromptRenderer = struct {
    allocator: Allocator,
    level: PromptLevel,
    message: SharedString,
    detail: ?SharedString,
    actions: []PromptButton,
    focus: FocusHandle,

    pub fn init(cx: *App, level: PromptLevel, message: []const u8, detail: ?[]const u8, actions: []const PromptButton) !FallbackPromptRenderer {
        const a = cx.allocator;
        var title = try SharedString.init(a, message);
        errdefer title.deinit();
        var description = if (detail) |text| try SharedString.init(a, text) else null;
        errdefer if (description) |*text| text.deinit();
        var focus = try cx.focusHandle();
        errdefer focus.deinit();
        const buttons = try a.alloc(PromptButton, actions.len);
        for (actions, buttons) |*source, *dest| dest.* = source.clone();
        return .{ .allocator = a, .level = level, .message = title, .detail = description, .actions = buttons, .focus = focus };
    }

    pub fn deinit(self: *FallbackPromptRenderer) void {
        self.message.deinit();
        if (self.detail) |*text| text.deinit();
        for (self.actions) |*action| action.deinit();
        self.allocator.free(self.actions);
        self.focus.deinit();
        self.* = undefined;
    }

    pub fn focusHandle(self: *const FallbackPromptRenderer, _: *const App) FocusHandle {
        return self.focus.clone();
    }

    const Choose = struct {
        emitter: EntityId,
        index: usize,

        pub fn call(self: *const Choose, _: *const ClickEvent, window: *Window, cx: *App) !void {
            // Input can arrive between replacing the view and its next draw.
            const current = window.active_prompt orelse return;
            if (!current.view.entityId().eql(self.emitter)) return;
            window.pointer.stopPropagation();
            cx.startUpdate();
            defer cx.finishUpdate();
            try cx.emit(self.emitter, prompt.PromptResponse{ .index = self.index });
        }
    };

    fn row(a: Allocator, text: *const SharedString, small: bool) !Div {
        var outer = (try Div.init(a)).wFull().flex().flexRow().justifyAround();
        errdefer outer.deinit();
        var inner = try Div.init(a);
        if (small) outer = outer.textSm().mb2() else inner = inner.overflowHidden();
        return outer.child(inner.child(text.clone()));
    }

    fn panel(self: *const FallbackPromptRenderer, emitter: EntityId) !Div {
        const a = self.allocator;
        var card = (try Div.init(a)).id("prompt").role(.alert_dialog).ariaLabel(self.message.asStr())
            .cursorDefault().trackFocus(&self.focus).w72().bg(color.white()).roundedLg().overflowHidden().p3();
        errdefer card.deinit();
        card = card.child(try row(a, &self.message, false));
        if (self.detail) |*detail| {
            card = card.ariaDescription(detail.asStr()).child(try row(a, detail, true));
        }
        for (self.actions, 0..) |*action, index| {
            const label = action.label();
            const button = (try Div.init(a)).flex().flexRow().justifyAround()
                .border1().borderColor(color.opaqueGrey(0.2, 0.5)).mt1().roundedXs().cursorPointer().textSm()
                .child(label.clone()).id(index).role(.button).ariaLabel(label.asStr())
                .onClick(Choose{ .emitter = emitter, .index = index });
            card = card.child(button);
        }
        return card;
    }

    pub fn render(self: *FallbackPromptRenderer, _: *Window, cx: *app.Context(FallbackPromptRenderer)) !Div {
        const a = self.allocator;
        var root = (try Div.init(a)).sizeFull();
        errdefer root.deinit();
        root = root.child((try Div.init(a)).sizeFull().bg(color.opaqueGrey(0.5, 0.6)).absolute().top0().left0());
        var column = (try Div.init(a)).sizeFull().absolute().top0().left0().flex().flexCol().justifyAround();
        errdefer column.deinit();
        var center = (try Div.init(a)).wFull().flex().flexRow().justifyAround();
        errdefer center.deinit();
        return root.child(column.child(center.child(try self.panel(cx.entityId()))));
    }
};
