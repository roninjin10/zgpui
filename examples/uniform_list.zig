//! Zig rewrite of crates/gpui/examples/uniform_list.rs from
//! zed-industries/gpui at 8033604e6b36, under Apache-2.0.
//! Fifty equal-height rows, created only for the requested range.
const std = @import("std");
const gpui = @import("zgpui");
const tabs = @import("tab_stop.zig");
const Window = gpui.Window;
const Div = gpui.Div(Window);
const px = gpui.px;
const count = 50;
const labels = blk: {
    @setEvalBranchQuota(100_000);
    var names: [count][]const u8 = undefined;
    for (&names, 1..) |*name, n| name.* = std.fmt.comptimePrint("Item {d}", .{n});
    break :blk names;
};

const UniformListExample = struct {
    scroll: gpui.UniformListScrollHandle,
    last_clicked: ?usize = null,
    headless: bool,

    const Builder = struct {
        headless: bool,

        pub fn call(self: *Builder, _: *Window, cx: *gpui.App) !gpui.Entity(UniformListExample) {
            var scroll = try gpui.UniformListScrollHandle.init(cx.allocator);
            errdefer scroll.deinit();
            return cx.create(UniformListExample{ .scroll = scroll, .headless = self.headless });
        }
    };

    pub fn deinit(self: *UniformListExample) void {
        self.scroll.deinit();
    }

    const Click = struct {
        view: gpui.WeakEntity(UniformListExample),
        index: usize,

        pub fn deinit(self: *Click) void {
            self.view.deinit();
        }

        pub fn call(self: *Click, _: *const gpui.ClickEvent, _: *Window, cx: *gpui.App) !void {
            var entity = try self.view.upgrade() orelse return;
            defer entity.deinit();
            var borrow = try entity.asMut(cx);
            defer borrow.deinit();
            const view = borrow.getMut();
            view.last_clicked = self.index + 1;
            if (!view.headless) {
                var buf: [32]u8 = undefined;
                const message = try std.fmt.bufPrint(&buf, "clicked {s}\n", .{labels[self.index]});
                try std.Io.File.stdout().writeStreamingAll(cx.io, message);
            }
        }
    };

    const Rows = struct {
        view: gpui.WeakEntity(UniformListExample),

        pub fn deinit(self: *Rows) void {
            self.view.deinit();
        }

        pub fn call(self: *Rows, range: gpui.RowRange, _: *Window, cx: *gpui.App, out: *gpui.UniformListItems(Window)) !void {
            for (range.start..range.end) |index| {
                const entry = (try gpui.div(Window, cx.allocator)).id(index).role(.list_item)
                    .ariaLabel(labels[index]).ariaPositionInSet(index + 1).ariaSizeOfSet(count)
                    .focusable().tabStop(true).px2().cursorPointer()
                    .focusVisible(gpui.styled(gpui.StyleRefinement{}).bg(gpui.blue().opacity(0.15)).finish())
                    .onClick(Click{ .view = self.view.clone(), .index = index }).child(labels[index]);
                try out.append(entry);
            }
        }
    };

    pub fn render(self: *UniformListExample, _: *Window, cx: *gpui.Context(UniformListExample)) !Div {
        const a = cx.app.allocator;
        var root = (try gpui.div(Window, a)).sizeFull().bg(gpui.white());
        errdefer root.deinit();
        const entries = try gpui.uniformList(Window, a, "entries", count, Rows{ .view = cx.weakEntity() });
        return root.child(entries.hFull().role(.list).ariaLabel("Entries").trackScroll(self.scroll));
    }
};

fn clickItem(w: *Window, scroll: gpui.ScrollHandle, index: usize) !void {
    const row = scroll.boundsForItem(index) orelse return error.MissingItem;
    const at = row.center().add(scroll.offset());
    if (!scroll.bounds().contains(at)) return error.RowNotVisible;
    _ = try w.dispatchEvent(&.{ .mouse_move = .{ .position = at } });
    _ = try w.dispatchEvent(&.{ .mouse_down = .{ .position = at } });
    _ = try w.dispatchEvent(&.{ .mouse_up = .{ .position = at } });
}

/// Open the list. In headless mode click both ends through the same listeners.
pub fn launch(cx: *gpui.App, headless: bool) !void {
    try tabs.enableTraversal(cx);
    var builder = UniformListExample.Builder{ .headless = headless };
    const handle = try cx.openWindow(.{
        .window_bounds = .centered(null, gpui.size(px(300), px(300)), cx.platform().displayContext()),
    }, &builder);
    cx.activate(true);
    if (!headless) return;
    const host = try handle.erase().resolve(cx);
    const w = host.window;
    w.pointer.setHovered(true);
    const scroll = (try handle.read(cx)).scroll.state.base_handle;
    if (scroll.maxOffset().y.value <= 0 or w.pointer.recordedHitboxes().len >= count) return error.UnvirtualizedList;
    try tabs.press(w, "tab");
    try tabs.press(w, "tab");
    try host.draw(true);
    try tabs.press(w, "enter");
    if ((try handle.read(cx)).last_clicked != 2) return error.WrongKeyboardRow;
    try clickItem(w, scroll, 0);
    if ((try handle.read(cx)).last_clicked != 1) return error.FirstClick;
    _ = try w.dispatchEvent(&.{ .scroll = .{ .position = scroll.bounds().center(), .delta = .{ .pixels = .init(px(0), px(-5000)) } } });
    try host.draw(true);
    if (scroll.isScrolledToEnd() != true or scroll.topItem() == 0) return error.ScrollToEnd;
    try clickItem(w, scroll, count - 1);
    if ((try handle.read(cx)).last_clicked != count) return error.LastClick;
}

test "virtual rows dispatch clicks before and after scrolling to the bottom" {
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
