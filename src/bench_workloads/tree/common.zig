//! Shared fixtures for the Zig rewrite of crates/gpui_platform/benches/randomized_element_tree.rs
//! at zed-industries/gpui 8033604e6b36, under Apache-2.0.
const std = @import("std");
const gp = @import("../../randomized_element_tree.zig");
const bc = @import("../../bench_context.zig");
pub const App = @import("../../app.zig").App;
pub const Context = @import("../../app.zig").Context;
pub const Entity = @import("../../entity.zig").Entity;
pub const Window = @import("../../window.zig").Window;
pub const Div = @import("../../div.zig").Div(Window);
pub const Cx = bc.BenchAppContext;
pub const Win = bc.BenchWindowContext;
pub const Tree = gp.RandomizedElementTree;
pub const Config = gp.RandomizedElementTreeConfig;
pub const TreeCx = Context(Tree);
pub const g = @import("../../geometry.zig");
pub const px = g.px;
pub const rgb = @import("../../color.zig").rgb;
pub const Task = @import("../../scheduler.zig").Task;
pub const String = []const u8;
pub const installed_font = switch (@import("builtin").os.tag) {
    .macos => "Menlo",
    .windows => "Consolas",
    else => "Noto Sans Mono",
};

pub fn div(w: *Window) !Div {
    return Div.init(w.allocator);
}

/// The text element takes ownership. A borrowed slice of the formatting buffer
/// would be invalid before the layout pass.
pub fn label(w: *Window, comptime format: String, args: anytype) !@import("../../shared_string.zig").SharedString {
    var buf: [64]u8 = undefined;
    return .init(w.allocator, try std.fmt.bufPrint(&buf, format, args));
}

pub fn close(win: *Win) void {
    win.update(struct {
        fn remove(w: *Window, _: *App) void {
            w.removeWindow();
        }
    }.remove) catch |err| if (err != error.WindowClosed) win.cx.application.runtime.appContext().recordEffectError(err);
}

pub fn refresh(w: *Window, _: *App) void {
    w.refresh();
}

/// Warm both frame buffers and their scratch allocations.
pub fn warm(win: *Win) !void {
    try win.runUntilIdle();
    try win.update(refresh);
    try win.runUntilIdle();
}

pub fn report(win: *Win, name: String) !void {
    const Scene = struct {
        name: String,
        pub fn call(self: *const @This(), w: *Window, _: *App) void {
            gp.reportSceneStats(w.renderedScene(), self.name);
        }
    };
    try win.update(&Scene{ .name = name });
}

/// Present-only frames never increment the draw histogram.
pub fn draws(win: *Win) !u64 {
    return win.update(struct {
        fn count(w: *Window, _: *App) u64 {
            return w.window_profiler.draw_duration_histogram.len();
        }
    }.count);
}

pub const Mounted = struct {
    win: Win,
    tree: Entity(Tree),

    const Build = struct {
        config: Config,
        pub fn call(self: *const Build, _: *Window, cx: *App) !Entity(Tree) {
            return Tree.create(cx, self.config);
        }
    };

    pub fn init(cx: *Cx, config: Config, fixed_viewport: bool) !Mounted {
        var win = try cx.addEmptyWindow();
        errdefer close(&win);
        if (fixed_viewport) try win.simulateResize(.init(px(1200), px(900)));
        var tree = try win.replaceRoot(&Build{ .config = config });
        errdefer tree.deinit();
        try warm(&win);
        return .{ .win = win, .tree = tree };
    }

    pub fn deinit(self: *Mounted) void {
        close(&self.win);
        self.tree.deinit();
    }

    pub fn read(self: *const Mounted) *const Tree {
        return self.tree.read(self.win.cx.application.runtime.appContext());
    }
};
