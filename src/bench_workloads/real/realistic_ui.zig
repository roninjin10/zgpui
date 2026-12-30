//! Split editor workspace and frame scenarios. Zig rewrite under Apache-2.0
//! of crates/gpui_platform/benches/realistic_ui.rs in zed-industries/gpui
//! at 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const ui = @import("common.zig");
const chrome = @import("chrome.zig");
const panels = @import("panels.zig");
const Editor = @import("editor.zig").Editor;
const Pane = @import("editor.zig").Pane;
const ProjectPanel = panels.ProjectPanel;
const AgentPanel = panels.AgentPanel;
const t = chrome.Theme;
const App = ui.App;
const Window = ui.Window;
const Div = ui.Div;
const div = ui.div;
const Context = ui.Context;
const Entity = ui.Entity;
const px = ui.px;
const width = 1728;
const height = 1080;
const left_width = 280;
const right_width = 420;
const dimensions = ui.Size.init(px(width), px(height));

fn cached(view: anytype) !Window.AnyElement {
    const patch = @import("../../styled.zig").styled(ui.Style{}).flex().flexCol().sizeFull().finish();
    return Window.E.intoAnyElement(Window.Views.AnyView.from(try view.clone()).cached(patch));
}

const Workspace = struct {
    project_panel: Entity(ProjectPanel),
    panes: [2]Entity(Pane),
    agent_panel: Entity(AgentPanel),
    status_bar: Entity(chrome.StatusBar),
    ui_font_size: f32 = 15,
    zooms: usize = 0,

    fn build(_: *Window, cx: *App) !Entity(Workspace) {
        var status = try cx.create(chrome.StatusBar{});
        errdefer status.deinit();
        var panes: [2]Entity(Pane) = undefined;
        var count: usize = 0;
        errdefer for (panes[0..count]) |*pane| pane.deinit();
        for (&panes, 0..) |*pane, i| {
            pane.* = try ui.create(cx, try Pane.init(cx, i, &status));
            count += 1;
        }
        var project = try ui.create(cx, try ProjectPanel.init(cx.allocator));
        errdefer project.deinit();
        var agent = try ui.create(cx, try AgentPanel.init(cx.allocator));
        errdefer agent.deinit();
        return cx.create(Workspace{ .project_panel = project, .panes = panes, .agent_panel = agent, .status_bar = status });
    }
    pub fn deinit(self: *Workspace) void {
        self.project_panel.deinit();
        for (&self.panes) |*pane| pane.deinit();
        self.agent_panel.deinit();
        self.status_bar.deinit();
    }

    const Zoom = struct {
        size: f32,
        pub fn call(self: *const Zoom, editor: *Editor, ctx: *Context(Editor)) void {
            editor.size = self.size;
            ctx.notify();
        }
    };
    fn setFontSize(self: *Workspace, size: f32, w: *Window, ctx: *Context(Workspace)) !void {
        self.ui_font_size = size;
        self.zooms += 1;
        for (&self.panes) |*pane| {
            var editor = try (try ctx.app.entities.tryRead(pane)).editor.clone();
            defer editor.deinit();
            try editor.update(ctx, &Zoom{ .size = size });
        }
        w.refresh();
        ctx.notify();
    }
    fn docks(self: *Workspace, w: *Window) !Div {
        const right = std.math.clamp((w.viewportSize().width.value - width) * 0.25 + right_width, 280, right_width);
        var main = (try div(w, @src())).flex().flex1().minH0();
        errdefer main.deinit();
        {
            var project = (try div(w, @src())).flexNone().w(px(left_width)).hFull().borderR1().borderColor(t.border);
            errdefer project.deinit();
            main = main.child(project.child(try cached(&self.project_panel)));
        }
        {
            var center = (try div(w, @src())).flex().flex1().minW0().hFull();
            errdefer center.deinit();
            for (&self.panes, 0..) |*pane, i| {
                var split = (try div(w, @src())).flex1().minW0().hFull();
                errdefer split.deinit();
                if (i > 0) split = split.borderL1().borderColor(t.border);
                center = center.child(split.child(try cached(pane)));
            }
            main = main.child(center);
        }
        var agent = (try div(w, @src())).flexNone().w(px(right)).hFull().borderL1().borderColor(t.border);
        errdefer agent.deinit();
        return main.child(agent.child(try cached(&self.agent_panel)));
    }
    pub fn render(self: *Workspace, w: *Window, _: *Context(Workspace)) !Div {
        var root = (try div(w, @src())).id("workspace").keyContext("Workspace").flex().flexCol().sizeFull().bg(t.background)
            .fontFamily("IBM Plex Sans").textSize(px(self.ui_font_size)).textColor(t.text).onAction(chrome.NoAction, chrome.action)
            .onMouseMove(chrome.move);
        errdefer root.deinit();
        root = root.child(try chrome.titleBar(w));
        root = root.child(try self.docks(w));
        return root.child(try self.status_bar.clone());
    }
};

pub const Scenario = enum {
    full_refresh,
    cursor_blink,
    typing,
    editor_scroll,
    project_panel_navigation,
    agent_streaming,
    hover,
    window_resize,
    font_zoom,
    pub fn label(self: Scenario) []const u8 {
        return switch (self) {
            .full_refresh => "full-refresh",
            .cursor_blink => "cursor-blink",
            .typing => "typing",
            .editor_scroll => "editor-scroll",
            .project_panel_navigation => "project-panel-navigation",
            .agent_streaming => "agent-streaming",
            .hover => "hover",
            .window_resize => "window-resize",
            .font_zoom => "font-zoom",
        };
    }
};
fn delta(step: usize, period: usize) f32 {
    const phase = step % period;
    return @floatFromInt(@min(phase, period - phase));
}
fn resizeViewport(step: usize) ui.Size {
    const d = delta(step, 32);
    return .init(px(width - d * 24), px(height - d * 12));
}
fn zoomFontSize(step: usize) f32 {
    return 11 + delta(step, 18);
}
fn hoverPosition(step: usize) ui.Point {
    const row: f32 = @floatFromInt(step % 24);
    return if (step % 48 < 24) ui.point(px(120), px(34 + chrome.row_height * (row + 0.5))) else ui.point(px(left_width + 60 + row * 40), px(50));
}

const Frame = struct {
    scenario: Scenario,
    step: usize = 0,
    pub fn call(self: *Frame, view: anytype, w: *Window, ctx: anytype) !void {
        self.step += 1;
        switch (@TypeOf(view)) {
            *Workspace => switch (self.scenario) {
                .full_refresh => {
                    w.refresh();
                    ctx.notify();
                },
                .hover => try ui.move(w, hoverPosition(self.step)),
                .font_zoom => try view.setFontSize(zoomFontSize(self.step), w, ctx),
                else => unreachable,
            },
            *Editor => {
                switch (self.scenario) {
                    .cursor_blink => view.cursor_visible = !view.cursor_visible,
                    .typing => {
                        if (self.step % 32 == 0) view.startTypingBurst(140 + (self.step / 32) % 8);
                        try view.typeCharacter('a' + @as(u8, @intCast(self.step % 26)), ctx);
                    },
                    .editor_scroll => view.scrollDown(w),
                    else => unreachable,
                }
                ctx.notify();
            },
            *ProjectPanel => {
                view.selectNext();
                ctx.notify();
            },
            *AgentPanel => {
                try view.streamWord();
                ctx.notify();
            },
            else => unreachable,
        }
    }
};
const Resize = struct {
    frame: *Frame,
    pub fn call(self: *const Resize, win: *ui.Win) !void {
        self.frame.step += 1;
        try win.simulateResize(resizeViewport(self.frame.step));
    }
};
fn fonts(cx: *App) !void {
    try cx.textSystem().addFonts(&ui.font_files);
}
fn validate(win: *ui.Win, scenario: Scenario) !void {
    const scene = try ui.scene(win);
    var buf: [96]u8 = undefined;
    ui.stats(scene, try std.fmt.bufPrint(&buf, "realistic-ui/{s}", .{scenario.label()}));
    const counts = scene.primitiveCounts();
    if (!std.meta.eql(try win.update(ui.viewport), dimensions)) return error.UnexpectedViewport;
    if (counts.monochrome_sprites + counts.subpixel_sprites <= 4000) return error.MissingWorkspaceText;
    if (counts.quads <= 150) return error.MissingWorkspaceDecoration;
    if (counts.paths >= 10) return error.UnexpectedWorkspacePaths;
    if (scenario == .typing and counts.shadows == 0) return error.MissingCompletionShadow;
}

/// Warm the workspace caches, validate the scene and time only the input
/// sequence for the requested view or window.
pub fn workspace(cx: *ui.Cx, scenario: Scenario, install_fonts: bool) !void {
    try @import("icons.zig").Assets.install(cx);
    if (install_fonts) try cx.update(fonts);
    var win = try ui.emptyWindow(cx);
    try win.simulateResize(dimensions);
    var root = try win.replaceRoot(Workspace.build);
    defer root.deinit();
    try cx.runUntilIdle();
    try ui.redraw(&win);
    const app = cx.application.runtime.appContext();
    const state = try app.entities.tryRead(&root);
    var editor = try (try app.entities.tryRead(&state.panes[0])).editor.clone();
    defer editor.deinit();
    var project = try state.project_panel.clone();
    defer project.deinit();
    var agent = try state.agent_panel.clone();
    defer agent.deinit();
    if (scenario == .typing) {
        try cx.updateEntity(&editor, Editor.openMenu);
        try cx.runUntilIdle();
    }
    try validate(&win, scenario);
    var frame = Frame{ .scenario = scenario };
    switch (scenario) {
        .full_refresh, .hover, .font_zoom => try cx.benchRenderer(&root, &frame),
        .cursor_blink, .typing, .editor_scroll => try cx.benchRenderer(&editor, &frame),
        .project_panel_navigation => try cx.benchRenderer(&project, &frame),
        .agent_streaming => try cx.benchRenderer(&agent, &frame),
        .window_resize => try win.benchWindow(&Resize{ .frame = &frame }),
    }
    const completed = switch (scenario) {
        .typing => (try app.entities.tryRead(&editor)).edits,
        .editor_scroll => (try app.entities.tryRead(&editor)).scrolls,
        .project_panel_navigation => (try app.entities.tryRead(&project)).navigations,
        .agent_streaming => (try app.entities.tryRead(&agent)).streamed_words,
        .font_zoom => (try app.entities.tryRead(&root)).zooms,
        .window_resize => blk: {
            if (!std.meta.eql(try win.update(ui.viewport), resizeViewport(frame.step))) return error.UnexpectedViewport;
            break :blk frame.step;
        },
        else => frame.step,
    };
    if (frame.step == 0 or frame.step != cx.bencher.iterations or completed != frame.step) return error.IncorrectFrameCount;
}

test "real benchmark workspace periodic motions turn and wrap" {
    const check = std.testing.expectEqual;
    try check(dimensions, resizeViewport(32));
    try check(ui.Size.init(px(1344), px(888)), resizeViewport(16));
    try check(resizeViewport(15), resizeViewport(17));
    try check(@as(f32, 20), zoomFontSize(9));
    try check(@as(f32, 11), zoomFontSize(18));
    try check(ui.point(px(340), px(50)), hoverPosition(24));
    try check(ui.point(px(120), px(47)), hoverPosition(48));
}
