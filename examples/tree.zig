//! Zig rewrite of crates/gpui/examples/tree.rs from zed-industries/gpui
//! at 8033604e6b36, under Apache-2.0. Stress a deeply nested element tree.
//! GPUI_TREE_DEPTH counts wrappers around one innermost red element.
const std = @import("std");
const gpui = @import("zgpui");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const px = gpui.px;
const colors = [_]gpui.Hsla{ gpui.red(), gpui.blue(), gpui.green(), gpui.yellow() };
const default_depth = 50;

fn parseDepth(raw: []const u8) u64 {
    const digits = if (std.mem.startsWith(u8, raw, "+")) raw[1..] else raw;
    if (digits.len == 0) return default_depth;
    for (digits) |byte| if (!std.ascii.isDigit(byte)) return default_depth;
    return std.fmt.parseInt(u64, digits, 10) catch default_depth;
}

const Tree = struct {
    depth: u64,

    pub fn call(self: *Tree, _: *Window, cx: *gpui.App) !gpui.Entity(Tree) {
        return cx.create(self.*);
    }

    pub fn render(self: *Tree, _: *Window, cx: *gpui.Context(Tree)) !Div {
        const a = cx.app.allocator;
        var node = (try gpui.div(Window, a)).p0p5().bg(colors[0]);
        errdefer node.deinit();
        var level: u64 = 0;
        while (level < self.depth) {
            level += 1;
            node = (try gpui.div(Window, a)).p0p5().bg(colors[level % colors.len]).child(node);
            try node.check();
        }
        return node.id("tree").role(.image).ariaLabel("Nested rectangles in red, blue, green and yellow");
    }
};

/// Use the default depth in the headless fixture regardless of the environment.
pub fn launch(cx: *gpui.App, headless: bool) !void {
    return showTree(cx, headless, default_depth);
}

pub fn launchWithEnvironment(cx: *gpui.App, headless: bool, env: *const std.process.Environ.Map) !void {
    const depth = if (env.get("GPUI_TREE_DEPTH")) |value| parseDepth(value) else default_depth;
    return showTree(cx, headless, if (headless) default_depth else depth);
}

fn showTree(cx: *gpui.App, headless: bool, depth: u64) !void {
    var tree = Tree{ .depth = depth };
    const handle = try cx.openWindow(.{
        .window_bounds = .centered(null, gpui.size(px(300), px(300)), cx.platform().displayContext()),
    }, &tree);
    cx.activate(true);
    if (!headless) return;
    const w = (try handle.erase().resolve(cx)).window;
    const quads = w.scene().quads.items;
    if (quads.len != default_depth + 1) return error.MissingTreeLevel;
    for (quads, 0..) |quad, i| {
        if (!quad.background.solid.eql(colors[(default_depth - i) % colors.len])) return error.TreeColorOrder;
        if (i > 0 and quad.bounds.origin.x.value <= quads[i - 1].bounds.origin.x.value) return error.MissingTreePadding;
    }
}

test "depth accepts Rust unsigned decimals including zero, rejects invalid values and overflow" {
    try std.testing.expectEqual(0, parseDepth("0"));
    try std.testing.expectEqual(17, parseDepth("+017"));
    try std.testing.expectEqual(std.math.maxInt(u64), parseDepth("18446744073709551615"));
    for ([_][]const u8{ "", " 4", "1_2", "-2", "+", "18446744073709551616" }) |value|
        try std.testing.expectEqual(default_depth, parseDepth(value));
}

test "the default nested divs paint all 51 colored levels" {
    const os = @import("builtin").os.tag;
    if (os != .macos and os != .windows) return error.SkipZigTest;
    const t = std.testing;
    try gpui.profiler.initThread(t.allocator, "headless-main", gpui.profiler.systemClock(t.io));
    defer gpui.profiler.deinitThread();
    var app = try gpui.gpui_platform.init(t.allocator, t.io, true, .{ .quit_mode = .last_window_closed });
    defer app.deinit();
    var job = @import("runner.zig").Launch(@This()){ .headless = true };
    try app.run(&job);
    try t.expect(job.started);
    try t.expectEqual(0, app.runtime.windows.count());
}
