//! Buttons, icons, and status bar. Zig rewrite under Apache-2.0 of
//! crates/gpui_platform/benches/realistic_ui.rs in zed-industries/gpui
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const ui = @import("common.zig");
const Window = ui.Window;
const App = ui.App;
const Context = ui.Context;
const Div = ui.Div;
const div = ui.div;
const px = ui.px;
const rgb = ui.rgb;
const svg = @import("../../svg.zig");
pub const NoAction = @import("../../action.zig").NoAction;
pub const buffer_font = "Lilex";
pub const row_height = 26;
pub const Theme = struct {
    pub const background = rgb(0x1e2227);
    pub const surface = rgb(0x23272e);
    pub const elevated = rgb(0x2c313a);
    pub const editor = rgb(0x282c34);
    pub const border = rgb(0x181a1f);
    pub const border_variant = rgb(0x3a3f4b);
    pub const hover = ui.background(0x2f343e);
    pub const active = ui.background(0x353b45);
    pub const selected = rgb(0x2c3a52);
    pub const text = rgb(0xdce0e5);
    pub const muted = rgb(0xa9afbc);
    pub const placeholder = rgb(0x6b717d);
    pub const accent = rgb(0x74ade8);
    pub const selection = rgb(0x3e4451);
    pub const indent_guide = rgb(0x353a44);
    pub const created = rgb(0xa1c181);
    pub const modified = rgb(0xd0a666);
    pub const errors = rgb(0xd07277);
};
const t = Theme;
// The upstream controls exercise dispatch without changing application state.
pub fn action(_: *const NoAction, _: *Window, _: *App) void {}
pub fn down(_: *const ui.input.MouseDownEvent, _: *Window, _: *App) void {}
pub fn move(_: *const ui.input.MouseMoveEvent, _: *Window, _: *App) void {}
pub fn scroll(_: *const ui.input.ScrollEvent, _: *Window, _: *App) void {}

pub fn icon(w: *Window, path: []const u8) !svg.Svg(Window) {
    return (try svg.svgAt(Window, w.allocator, @src())).path(path).size(px(14)).flexNone().textColor(t.muted);
}
pub const Tooltip = struct {
    label: []const u8,
    pub fn call(self: *const Tooltip, _: *Window, cx: *App) !ui.Entity(Tooltip) {
        return cx.create(self.*);
    }
    pub fn render(self: *Tooltip, w: *Window, _: *Context(Tooltip)) !Div {
        return (try div(w, @src())).px2().py1().rounded(px(6)).bg(t.elevated).border1().borderColor(t.border_variant).shadowMd().textSm().child(self.label);
    }
};
pub fn iconButton(w: *Window, id: []const u8, path: []const u8, label: []const u8) !Div {
    var button = (try div(w, @src())).id(id).flex().flexNone().itemsCenter().justifyCenter().size(px(24)).rounded(px(4))
        .cursorPointer().hover(t.hover).active(t.active).onClick(ui.click).tooltip(Tooltip{ .label = label });
    errdefer button.deinit();
    return button.child(try icon(w, path));
}
pub fn textButton(w: *Window, id: []const u8, path: ?[]const u8, label: []const u8) !Div {
    var button = (try div(w, @src())).id(id).flex().flexNone().itemsCenter().gap1().h(px(24)).px1p5().rounded(px(4))
        .cursorPointer().hover(t.hover).active(t.active).onClick(ui.click);
    errdefer button.deinit();
    if (path) |p| button = button.child(try icon(w, p));
    var text = (try div(w, @src())).textSm();
    errdefer text.deinit();
    return button.child(text.child(try ui.String.init(w.allocator, label)));
}

pub fn group(w: *Window) !Div {
    return (try div(w, @src())).flex().itemsCenter().gap1();
}

pub const Cursor = struct {
    row: usize = 140,
    column: usize = 16,
    pub fn call(self: *const Cursor, status: *StatusBar, ctx: *Context(StatusBar)) void {
        status.cursor = self.*;
        ctx.notify();
    }
};
pub const StatusBar = struct {
    cursor: Cursor = .{},
    errors: usize = 3,
    warnings: usize = 12,

    pub fn render(self: *StatusBar, w: *Window, _: *Context(StatusBar)) !Div {
        var bar = (try div(w, @src())).flex().flexNone().itemsCenter().justifyBetween().h(px(30)).px1()
            .bg(t.surface).borderT1().borderColor(t.border).textSm().textColor(t.muted);
        errdefer bar.deinit();
        {
            var left = try group(w);
            errdefer left.deinit();
            left = left.child(try iconButton(w, "status-project", "icons/folder.svg", "Project Panel"));
            left = left.child(try iconButton(w, "status-git", "icons/git_branch.svg", "Git Panel"));
            left = left.child(try iconButton(w, "status-search", "icons/magnifying_glass.svg", "Search"));
            left = left.child(try iconButton(w, "status-terminal", "icons/terminal.svg", "Terminal"));
            left = left.child(try iconButton(w, "status-debug", "icons/debug.svg", "Debugger"));
            var diagnostics = (try group(w)).id("diagnostics").px1().rounded(px(4)).hover(t.hover).onClick(ui.click);
            errdefer diagnostics.deinit();
            diagnostics = diagnostics.child((try icon(w, "icons/close.svg")).textColor(t.errors));
            diagnostics = diagnostics.child(try ui.format(w.allocator, "{d}", .{self.errors}));
            diagnostics = diagnostics.child((try icon(w, "icons/warning.svg")).textColor(t.modified));
            diagnostics = diagnostics.child(try ui.format(w.allocator, "{d}", .{self.warnings}));
            bar = bar.child(left.child(diagnostics));
        }
        var right = try group(w);
        errdefer right.deinit();
        var buf: [64]u8 = undefined;
        const position = try std.fmt.bufPrint(&buf, "{d}:{d}", .{ self.cursor.row + 1, self.cursor.column + 1 });
        right = right.child(try textButton(w, "cursor-position", null, position));
        right = right.child(try textButton(w, "language", null, "Rust"));
        right = right.child(try textButton(w, "line-ending", null, "LF"));
        right = right.child(try iconButton(w, "status-agent", "icons/ai_zed.svg", "Agent Panel"));
        right = right.child(try iconButton(w, "status-bell", "icons/bell.svg", "Notifications"));
        return bar.child(right);
    }
};

pub fn titleBar(w: *Window) !Div {
    var title = (try div(w, @src())).id("title-bar").flex().flexNone().itemsCenter().justifyBetween().h(px(34)).pl(px(80)).pr2()
        .bg(t.surface).borderB1().borderColor(t.border).onClick(ui.click);
    errdefer title.deinit();
    {
        var left = try group(w);
        errdefer left.deinit();
        left = left.child(try textButton(w, "project-name", null, "zed"));
        left = left.child(try textButton(w, "branch", "icons/git_branch.svg", "gpui-realistic-ui-bench"));
        title = title.child(left);
    }
    var right = try group(w);
    errdefer right.deinit();
    right = right.child(try iconButton(w, "title-search", "icons/magnifying_glass.svg", "Search"));
    right = right.child(try iconButton(w, "title-sparkle", "icons/sparkle.svg", "Edit Predictions"));
    right = right.child(try iconButton(w, "title-settings", "icons/settings.svg", "Settings"));
    right = right.child((try div(w, @src())).flex().itemsCenter().justifyCenter().size(px(22)).roundedFull().bg(t.accent).textXs().textColor(t.background).child("AE"));
    return title.child(right);
}
