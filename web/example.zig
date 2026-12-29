//! A real GPUI view, event handler, application and platform frame loop.
const std = @import("std");
const ui = @import("zgpui");
const web = ui.web;
const W = ui.Window;
const A = std.heap.wasm_allocator;
pub const std_options = web.logging.options;
pub const panic = web.logging.panic;
comptime {
    web.entry.exportHost();
}
var backend: ?*web.WebPlatform = null;
var application: ?ui.Application = null;
var clicks: u32 = 0;
var renders: u32 = 0;
var request: ?ui.scheduler.Task(ui.http_client.Response) = null;

const Demo = struct {
    fn create(window: *W, cx: *ui.App) !ui.Entity(Demo) {
        try window.setWindowTitle("GPUI browser");
        return cx.create(Demo{});
    }
    fn clicked(_: *const ui.ClickEvent, window: *W, _: *ui.App) void {
        clicks +%= 1;
        window.refresh();
    }
    pub fn render(_: *Demo, _: *W, cx: *ui.Context(Demo)) !ui.Div(W) {
        renders +%= 1;
        const a = cx.app.allocator;
        const title = (try ui.div(W, a)).textColor(ui.rgb(0xf5f6ff)).text3xl().child("Hello, GPUI!");
        const hint = (try ui.div(W, a)).textColor(ui.rgb(0xbac8db)).textBase().child("A Zig application running in WebAssembly");
        var buf: [64]u8 = undefined;
        const msg = try std.fmt.bufPrint(&buf, "Clicked {d} times", .{clicks});
        const button = (try ui.div(W, a)).px5().py3().roundedLg().bg(ui.rgb(if (clicks % 2 == 0) 0x83e4b6 else 0xb0b5ff)).textColor(ui.rgb(0x12251d))
            .child(ui.text(@src(), try ui.SharedString.init(a, msg)));
        return (try ui.div(W, a)).sizeFull().flex().flexCol().gap4().itemsCenter().justifyCenter()
            .id("browser").bg(ui.rgb(0x172238)).onClick(clicked).child(title).child(hint).child(button);
    }
};
fn launch(cx: *ui.App) !void {
    _ = try cx.openWindow(.{}, Demo.create);
}
fn start(preference: u32) !void {
    if (backend != null) return error.AlreadyStarted;
    const io = web.entry.io();
    const platform = try web.WebPlatform.create(A, io, .{ .backend = switch (preference) {
        1 => .webgpu,
        2 => .webgl2,
        else => .auto,
    } });
    backend = platform;
    web.entry.bind(platform);
    application = try ui.Application.init(A, io, platform.platform());
    try application.?.run(launch);
    try application.?.check();
}
export fn gpui_start(preference: u32) u32 {
    start(preference) catch |err| {
        std.log.err("Browser launch failed ({s})", .{@errorName(err)});
        gpui_stop();
        return 1;
    };
    return 0;
}
export fn gpui_count() u32 {
    return clicks;
}
export fn gpui_renders() u32 {
    return renders;
}
export fn gpui_stop() void {
    web.entry.bind(null);
    if (request) |*task| {
        task.deinit();
        request = null;
    }
    if (application) |*app| {
        app.deinit();
        application = null;
    }
    if (backend) |platform| {
        platform.destroy();
        backend = null;
    }
}

// The integration runner supplies same-origin endpoints. No request is
// issued until a caller explicitly starts one.
export fn gpui_fetch(mode: u32) u32 {
    const platform = backend orelse return 1;
    if (request != null) return 2;
    const builder = ui.http_client.Request.get(A, if (mode == 0) "/payload" else "/slow");
    const req = builder.timeout(if (mode == 1) .fromMilliseconds(20) else .fromSeconds(4)).body(.{}) catch return 3;
    request = platform.fetchHttpClient().sendAsync(req) catch return 4;
    return 0;
}
export fn gpui_poll() u32 {
    if (request == null) return 1;
    const task = &request.?;
    switch (task.poll(.noop)) {
        .pending => return 0,
        .ready => |value| {
            var response = value;
            defer response.deinit();
            defer {
                request.?.deinit();
                request = null;
            }
            if (!response.isSuccess()) return 2;
            const bytes = response.body.readToEnd(A, 16384) catch return 3;
            defer A.free(bytes);
            return if (std.mem.eql(u8, bytes, "hello, GPUI 🌐")) 200 else 4;
        },
        .failed => |err| {
            request.?.deinit();
            request = null;
            return if (err == error.Timeout) 408 else 5;
        },
        .cancelled => return 6,
    }
}
