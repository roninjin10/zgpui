//! Deferred main-queue operations, alert sheets and Quick Look. Zig rewrite
//! under Apache-2.0 of gpui_platform_macos/src/window.rs.
const std = @import("std");
const n = @import("native.zig");
const root = @import("../macos_window.zig");
const p = @import("../platform_types.zig");
const chrome = @import("chrome.zig");
const keys = @import("../keystroke.zig");
const Block = @import("blocks.zig").Block;
const W = root.MacWindow;
const Allocator = std.mem.Allocator;
const Id = n.Id;
const send = n.send;
const dispatch = std.c.dispatch;

pub const Operation = union(enum) {
    active: bool,
    hover: bool,
    visibility,
    display,
    modifiers,
    resize: root.Size,
    bounds: struct { rect: root.Bounds, display: ?p.DisplayId },
    merge,
    detach_tab,
    activate,
    attention,
    palette,
    zoom,
    fullscreen,
    simple,
    ime,
    double_click: struct { resizable: bool, minimizable: bool },
    drag: @import("pointer.zig").Synthetic,
    alert: *Alert,

    pub fn run(self: Operation, w: *W) void {
        if (w.closed) return;
        const obj = w.window;
        switch (self) {
            .active => |active| {
                if (active) w.chrome.move(w);
                _ = w.emit("active_status_change", .{active});
            },
            .hover => |hovered| {
                _ = w.emit("hover_status_change", .{hovered});
            },
            .visibility => {
                const value = w.visibility();
                if (value == w.last_visibility or w.last_visibility == null) return;
                w.last_visibility = value;
                _ = w.emit("visibility_change", .{value});
            },
            .display => {
                _ = w.emit("display_changed", .{});
            },
            .modifiers => {
                _ = w.pass(.{ .modifiers_changed = .{ .modifiers = w.modifiers(), .capslock = w.capslock() } });
            },
            .resize => |size| send(void, obj, "setContentSize:", .{n.Size.from(size)}),
            .bounds => |bounds| {
                if (w.isSimpleFullscreen() or w.isFullscreen()) return;
                const screen = if (bounds.display) |id| n.screenFor(id) orelse return else n.get(obj, "screen") orelse n.get(n.class("NSScreen"), "mainScreen");
                const frame = if (screen) |s| n.toRect(bounds.rect, n.frame(s)) else n.Rect{ .origin = n.frame(obj).origin, .size = .from(bounds.rect.size) };
                send(void, obj, "setFrame:display:", .{ frame, n.boolean(true) });
            },
            .merge => send(void, obj, "mergeAllWindows:", .{n.nil}),
            .detach_tab => {
                send(void, obj, "moveTabToNewWindow:", .{n.nil});
                if (!w.closed) send(void, obj, "makeKeyAndOrderFront:", .{n.nil});
            },
            .activate => {
                if (!n.yes(obj, "isVisible")) send(void, w.view, "setNeedsDisplay:", .{n.boolean(true)});
                send(void, obj, "makeKeyAndOrderFront:", .{n.nil});
            },
            .attention => {
                _ = send(isize, n.app(), "requestUserAttention:", .{@as(usize, 10)});
            },
            .palette => send(void, n.app(), "orderFrontCharacterPalette:", .{obj}),
            .zoom => send(void, obj, "zoom:", .{n.nil}),
            .fullscreen => send(void, obj, "toggleFullScreen:", .{n.nil}),
            .simple => w.chrome.toggleSimple(w),
            .ime => if (n.get(n.class("NSTextInputContext"), "currentInputContext")) |ctx| send(void, ctx, "invalidateCharacterCoordinates", .{}),
            .double_click => |options| {
                if (w.isSimpleFullscreen()) return;
                switch (chrome.doubleClick(n.preference("AppleActionOnDoubleClick"), options.resizable, options.minimizable)) {
                    .ignore => {},
                    .minimize => w.minimize(),
                    .zoom => send(void, obj, "zoom:", .{n.nil}),
                    .fill => send(void, obj, if (n.responds(obj, "_zoomFill:")) "_zoomFill:" else "zoom:", .{n.nil}),
                }
            },
            .drag => |drag| drag.run(w),
            .alert => |alert| {
                const completion = AlertBlock{ .context = alert };
                send(void, alert.alert, "beginSheetModalForWindow:completionHandler:", .{ obj, &completion });
            },
        }
    }
};

const Job = struct {
    allocator: Allocator,
    view: Id,
    op: Operation,
    fn execute(ctx: ?Id) callconv(.c) void {
        const job: *Job = @ptrCast(@alignCast(ctx.?));
        const pool = n.pool.init();
        defer pool.deinit();
        defer job.allocator.destroy(job);
        defer n.release(job.view);
        defer if (job.op == .alert) job.op.alert.release();
        const w = W.acquire(job.view) orelse return;
        defer w.release();
        job.op.run(w);
    }
};
pub fn schedule(w: *W, op: Operation, delay: std.Io.Duration) !void {
    const job = try w.allocator.create(Job);
    job.* = .{ .allocator = w.allocator, .view = n.retain(w.view), .op = op };
    const q = dispatch.get_main_queue();
    if (delay.nanoseconds > 0) dispatch.after_f(dispatch.time(.NOW, @intCast(delay.nanoseconds)), q, job, Job.execute) else dispatch.async_f(q, job, Job.execute);
}

/// Takes ownership of the closure on successful scheduling. Null means
/// AppKit cancelled the sheet or its window closed before presentation.
pub const PromptCallback = struct {
    context: ?Id = null,
    call: *const fn (?Id, ?usize) void,
    destroy: ?*const fn (?Id) void = null,
};
const Alert = struct {
    allocator: Allocator,
    refs: usize = 1,
    alert: Id,
    cb: PromptCallback,
    answered: bool = false,
    pub fn retain(self: *Alert) void {
        self.refs += 1;
    }
    pub fn release(self: *Alert) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        self.finish(null);
        if (self.cb.destroy) |drop| drop(self.cb.context);
        n.release(self.alert);
        self.allocator.destroy(self);
    }
    fn finish(self: *Alert, answer: ?usize) void {
        if (self.answered) return;
        self.answered = true;
        self.cb.call(self.cb.context, answer);
    }
};
const AlertBlock = Block(Alert, "v16@?0q8", &answered);
fn answered(block: *const anyopaque, value: isize) callconv(.c) void {
    AlertBlock.get(block).finish(std.math.cast(usize, value));
}
pub fn prompt(w: *W, level: p.PromptLevel, msg: []const u8, detail: ?[]const u8, answers: []const p.PromptButton, cb: PromptCallback) !void {
    if (w.closed) return error.WindowClosed;
    const alert = n.get(n.class("NSAlert"), "new") orelse return error.AlertUnavailable;
    errdefer n.release(alert);
    const style: usize = switch (level) {
        .warning => 0,
        .info => 1,
        .critical => 2,
    };
    send(void, alert, "setAlertStyle:", .{style});
    send(void, alert, "setMessageText:", .{try n.ns(msg)});
    if (detail) |value| send(void, alert, "setInformativeText:", .{try n.ns(value)});
    var focus: ?Id = null;
    for (answers, 0..) |*answer, i| {
        const button = send(Id, alert, "addButtonWithTitle:", .{try n.ns(answer.label().asStr())});
        send(void, button, "setTag:", .{@as(isize, @intCast(i))});
        if (answer.isCancel()) send(void, button, "setKeyEquivalent:", .{n.string("\x1b")}) else if (i > 0) {
            focus = button;
        }
    }
    if (focus) |button| send(void, n.get(alert, "window").?, "setInitialFirstResponder:", .{button});
    const context = try w.allocator.create(Alert);
    errdefer w.allocator.destroy(context);
    context.* = .{ .allocator = w.allocator, .alert = alert, .cb = cb };
    try schedule(w, .{ .alert = context }, .zero);
}

pub const QuickLook = struct {
    install: *const fn (Id) anyerror!void,
    show: *const fn (Allocator, Id, Id, []const keys.KeybindingKeystroke) anyerror!void,
    close: *const fn (Id) void,
    pub fn from(comptime Service: type) QuickLook {
        const Wrapper = struct {
            fn add(c: Id) !void {
                try Service.addViewMethods(c, &@import("../macos_events.zig").parseKeystroke);
            }
        };
        return .{ .install = Wrapper.add, .show = Service.show, .close = Service.windowWillClose };
    }
};
const Preview = struct {
    allocator: Allocator,
    refs: usize = 1,
    view: Id,
    url: Id,
    keys_owned: []keys.KeybindingKeystroke,
    ran: bool = false,
    pub fn retain(self: *Preview) void {
        self.refs += 1;
    }
    pub fn release(self: *Preview) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        n.release(self.view);
        n.release(self.url);
        for (self.keys_owned) |*key| key.deinit(self.allocator);
        self.allocator.free(self.keys_owned);
        self.allocator.destroy(self);
    }
};
const PreviewBlock = Block(Preview, "v8@?0", &showPreview);
fn showPreview(block: *const anyopaque) callconv(.c) void {
    const preview = PreviewBlock.get(block);
    if (preview.ran) return;
    preview.ran = true;
    const w = W.acquire(preview.view) orelse return;
    defer w.release();
    const ql = w.quick_look orelse return;
    ql.show(w.allocator, w.view, preview.url, preview.keys_owned) catch |err| w.report(err);
}
/// Quick Look runs a nested loop, so schedule in common run-loop modes
/// instead of blocking a foreground executor task.
pub fn previewFile(w: *W, path: []const u8, dismiss: []const keys.KeybindingKeystroke) !void {
    if (w.closed or !std.Io.Dir.path.isAbsolute(path) or std.mem.findScalar(u8, path, 0) != null) return;
    if (w.quick_look == null) return error.QuickLookNotInstalled;
    if (n.get(w.window, "currentEvent")) |event| {
        if (send(usize, event, "type", .{}) == 10 and n.yes(event, "isARepeat")) return;
    }
    const a = w.allocator;
    const bytes = try a.dupeSentinel(u8, path, 0);
    defer a.free(bytes);
    const url = send(?Id, n.class("NSURL"), "fileURLWithFileSystemRepresentation:isDirectory:relativeToURL:", .{
        bytes.ptr,
        n.boolean(false),
        n.nil,
    }) orelse return;
    const preview = try a.create(Preview);
    errdefer a.destroy(preview);
    const bindings = try a.alloc(keys.KeybindingKeystroke, dismiss.len);
    errdefer a.free(bindings);
    var count: usize = 0;
    errdefer for (bindings[0..count]) |*binding| binding.deinit(a);
    for (dismiss, bindings) |source, *dest| {
        dest.* = try source.clone(a);
        count += 1;
    }
    preview.* = .{ .allocator = a, .view = n.retain(w.view), .url = n.retain(url), .keys_owned = bindings };
    defer preview.release();
    const block = PreviewBlock{ .context = preview };
    send(void, n.get(n.class("NSRunLoop"), "mainRunLoop").?, "performInModes:block:", .{ n.arrayOf(n.NSRunLoopCommonModes), &block });
}

extern fn _Block_copy(block: *const anyopaque) *const anyopaque;
extern fn _Block_release(block: *const anyopaque) void;
test "macwindow native block copies own alert completion through cancellation and duplicate answers" {
    const t = std.testing;
    const pool = n.pool.init();
    defer pool.deinit();
    const Sink = struct {
        calls: usize = 0,
        answer: ?usize = null,
        dropped: bool = false,
        fn receive(ctx: ?Id, value: ?usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            self.answer = value;
        }
        fn drop(ctx: ?Id) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.dropped = true;
        }
    };
    for ([_]bool{ false, true }) |respond| {
        var sink: Sink = .{};
        const ctx = try t.allocator.create(Alert);
        ctx.* = .{
            .allocator = t.allocator,
            .alert = n.get(n.class("NSObject"), "new").?,
            .cb = .{ .context = &sink, .call = Sink.receive, .destroy = Sink.drop },
        };
        const block = AlertBlock{ .context = ctx };
        const copy = _Block_copy(&block);
        ctx.release();
        try t.expect(!sink.dropped);
        if (respond) {
            answered(copy, 3);
            answered(copy, 4);
        }
        _Block_release(copy);
        try t.expect(sink.dropped);
        try t.expectEqual(1, sink.calls);
        try t.expectEqual(if (respond) @as(?usize, 3) else null, sink.answer);
    }
}
