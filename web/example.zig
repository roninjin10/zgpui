//! A real GPUI view, event handler, application and platform frame loop.
const std = @import("std");
const ui = @import("zgpui");
const web = ui.web;
const W = ui.Window;
pub const os = struct {
    pub const heap = struct {
        pub const page_allocator = web.entry.allocator;
    };
};
const A = web.entry.allocator;
pub const std_options = web.logging.options;
pub const panic = web.logging.panic;
comptime {
    web.entry.exportHost();
}
const Editor = @import("editor.zig");
var editor: ?Editor = null;
var backend: ?*web.WebPlatform = null;
var application: ?ui.Application = null;
var show_image = false;
var clicks: u32 = 0;
var renders: u32 = 0;
var request: ?ui.scheduler.Task(ui.http_client.Response) = null;

const Demo = struct {
    fn create(window: *W, cx: *ui.App) !ui.Entity(Demo) {
        editor = .{ .focus = try cx.focusHandle() };
        try window.focus(&editor.?.focus, cx);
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
        const field = &editor.?;
        const content = if (field.value.len != 0) field.value else "Type here · العربية · AV · 👩‍💻";
        const prompt = (try ui.div(W, a)).textColor(ui.rgb(0xbac8db)).textBase()
            .child(ui.text(@src(), try ui.SharedString.init(a, content)))
            .child((try ui.canvas(W, a, Editor.prepare, field)).absolute().sizeFull());
        var root = (try ui.div(W, a)).sizeFull().flex().flexCol().gap4().itemsCenter().justifyCenter()
            .id("browser").bg(ui.rgb(0x172238)).onClick(clicked).child(title).child(hint).child(button).child(prompt);
        if (show_image) {
            // Two perpendicular cover crops and the full image share one
            // immutable atlas tile. The first crop is only its middle strip.
            const source = ui.SharedUri.newStatic("/badge.png");
            const vertical = try ui.img(W, a, source);
            root = root.child(vertical.absolute().top(ui.px(8)).left(ui.px(8)).w(ui.px(16)).h(ui.px(48)).objectFit(.cover));
            const horizontal = try ui.img(W, a, source);
            root = root.child(horizontal.absolute().top(ui.px(8)).left(ui.px(32)).w(ui.px(48)).h(ui.px(16)).objectFit(.cover));
            const image = try ui.img(W, a, source);
            root = root.child(image.absolute().top(ui.px(8)).left(ui.px(88)).size(ui.px(48)));
        }
        return root;
    }
};
fn launch(cx: *ui.App) !void {
    var client = try backend.?.fetchHttpClient().httpClient();
    defer client.deinit();
    try cx.setHttpClient(client);
    _ = try cx.openWindow(.{ .titlebar = .{ .title = .newStatic("GPUI browser") } }, Demo.create);
}
fn start(preference: u32) !void {
    if (backend != null) return error.AlreadyStarted;
    const io = web.entry.io();
    ui.gpui_platform.webInit();
    application = try ui.gpui_platform.applicationWithWebBackend(A, io, switch (preference) {
        1 => .webgpu,
        2 => .webgl2,
        else => .auto,
    });
    backend = web.entry.current() orelse return error.MissingBrowserHost;
    backend.?.on_fonts_changed = fontsChanged;
    try application.?.run(launch);
    try application.?.check();
}
export fn gpui_start(preference: u32) u32 {
    start(preference) catch |err| {
        std.log.err("Browser launch failed ({s})", .{@errorName(err)});
        // The host calls gpui_stop after any live workers have exited.
        return 1;
    };
    return 0;
}
fn fontsChanged() void {
    if (application) |*app| app.textSystem().addFonts(&.{}) catch |err| std.log.err("Font invalidation failed ({s})", .{@errorName(err)});
}
export fn gpui_count() u32 {
    return clicks;
}
export fn gpui_renders() u32 {
    return renders;
}
// Integration probe for explicit shutdown while the browser event loop is
// still running. Synchronous instance disposal cancels outstanding tasks.
const QuitProbe = struct {
    waited: bool = false,

    pub const Output = void;
    var calls: u32 = 0;
    var polls: u32 = 0;
    var drops: u32 = 0;

    fn observe(_: *ui.App) QuitProbe {
        calls += 1;
        return .{};
    }
    pub fn poll(self: *QuitProbe, waker: ui.scheduler.Waker) ui.scheduler.Poll(void) {
        polls += 1;
        if (!self.waited) {
            self.waited = true;
            waker.wakeByRef();
            return .pending;
        }
        return .{ .ready = {} };
    }
    pub fn deinit(_: *QuitProbe) void {
        drops += 1;
    }
};

export fn gpui_shutdown() u32 {
    const app = if (application) |*value| value else return 1;
    const cx = app.runtime.appContext();
    var observer = cx.onAppQuit(QuitProbe.observe) catch return 2;
    defer observer.deinit();
    cx.shutdown() catch return 3;
    cx.shutdown() catch return 4;
    return 0;
}

export fn gpui_shutdown_counts() u32 {
    return QuitProbe.calls | (QuitProbe.polls << 8) | (QuitProbe.drops << 16);
}

export fn gpui_stop() void {
    web.entry.bind(null);
    if (request) |*task| {
        task.deinit();
        request = null;
    }
    if (editor) |*field| {
        field.deinit();
        editor = null;
    }
    if (application) |*app| {
        app.deinit();
        application = null;
    }
    backend = null;
    show_image = false;
}

// The integration runner supplies same-origin endpoints. No request is
// issued until a caller explicitly starts one.
export fn gpui_fetch_image() u32 {
    const app = if (application) |*value| value else return 1;
    show_image = true;
    app.update(ui.App.refreshWindows) catch return 2;
    return 0;
}

export fn gpui_fetch(mode: u32) u32 {
    const platform = backend orelse return 1;
    if (request != null) return 2;
    const builder = ui.http_client.Request.get(A, if (mode == 0) "/payload" else "/slow");
    const req = builder.header("X-Gpui-Field", "first").header("x-gpui-field", "last").timeout(if (mode == 1) .fromMilliseconds(20) else .fromSeconds(4)).body(.{}) catch return 3;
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

// Read-only view of the committed / marked field while the instance lives.
export fn gpui_field(which: u32) usize {
    const field = editor orelse return 0;
    return switch (which) {
        0 => @intFromPtr(field.value.ptr),
        1 => field.value.len,
        2 => field.selection.start,
        3 => field.selection.end,
        4 => @intFromBool(field.marked != null),
        else => 0,
    };
}

// Browser integration probe. Shape through the live PlatformTextSystem and
// include mask coverage in the results so a placement-only fix cannot pass.
export fn gpui_shape(ptr: usize, n: usize, scale: f32, result: usize) usize {
    return shape(ptr, n, scale, result, .{ .family = "serif" });
}
export fn gpui_shape_no_kern(ptr: usize, n: usize, scale: f32, result: usize) usize {
    return shape(ptr, n, scale, result, .{ .family = "serif", .features = .init(&.{.{ .tag = .expectValid("kern".*), .value = 0 }}) });
}
fn shape(ptr: usize, n: usize, scale: f32, result: usize, desc: ui.Font) usize {
    const text = @as([*]const u8, @ptrFromInt(ptr))[0..n];
    const out = @as([*]align(1) f32, @ptrFromInt(result))[0 .. 4 + n * 3];
    const system = &(backend orelse return 0).system;
    const id = system.fontId(desc) catch return 0;
    const size = ui.px(32);
    var line = system.layoutLine(A, text, size, &.{.{ .len = text.len, .font_id = id }}) catch return 0;
    defer line.deinit(A);
    out[0] = line.width.value;
    out[1] = line.ascent.value;
    out[2] = line.descent.value;
    var coverage: f64 = 0;
    var count: usize = 0;
    for (line.runs.items) |*run| for (run.glyphs.items()) |glyph| {
        const params = ui.RenderGlyphParams{ .font_id = run.font_id, .font_size = size, .glyph_id = glyph.id, .scale_factor = scale };
        const bounds = system.glyphRasterBounds(params) catch return 0;
        var mask = system.rasterizeGlyph(A, params, bounds) catch return 0;
        defer mask.deinit(A);
        var i: usize = if (glyph.is_emoji) 3 else 0;
        while (i < mask.data.len) : (i += if (glyph.is_emoji) @as(usize, 4) else 1) coverage += @floatFromInt(mask.data[i]);
        out[4 + count * 3] = @floatFromInt(glyph.index);
        out[5 + count * 3] = glyph.position.x.value;
        out[6 + count * 3] = @floatFromInt(@intFromBool(glyph.is_emoji));
        count += 1;
    };
    out[3] = @floatCast(coverage);
    return count;
}
export fn gpui_add_font(ptr: usize, n: usize) u32 {
    const bytes = @as([*]const u8, @ptrFromInt(ptr))[0..n];
    const app = if (application) |*app| app else return 1;
    app.textSystem().addFonts(&.{bytes}) catch return 2;
    return 0;
}

export fn gpui_missing_glyph_probe(phase: u32) u32 {
    const app = if (application) |*value| value else return 100;
    return @import("font_checks.zig").check(app.runtime.appContext(), &backend.?.system, phase) catch |err| {
        std.log.err("Missing glyph probe failed ({s})", .{@errorName(err)});
        return 101;
    };
}

// The installed regular fixture omits x, but the bold face includes it.
// Verify the actual selected runs, feature descriptors and source metrics.
export fn gpui_font_probe() u32 {
    const system = &(backend orelse return 1).system;
    const desc = ui.Font{ .family = "GpuiTestFallback", .features = .disableLigatures() };
    const regular = system.fontId(desc) catch return 2;
    const heavy = system.fontId(desc.bold()) catch return 3;
    const m = system.fontMetrics(regular) catch return 4;
    if (m.units_per_em != 1000 or m.ascent != 800 or m.descent != -200) return 5;
    if ((system.glyphForChar(regular, 'x') catch return 6) != null) return 7;
    if ((system.glyphForChar(heavy, 'x') catch return 8) == null) return 9;
    var line = system.layoutLine(A, "yxy", ui.px(20), &.{.{ .len = 3, .font_id = regular }}) catch return 10;
    defer line.deinit(A);
    if (line.runs.items.len != 3) return 11;
    for (line.runs.items, [_]ui.FontId{ regular, heavy, regular }) |run, expected| {
        if (!run.font_id.eql(expected)) return 12;
    }
    return 0;
}

comptime {
    if (!@import("builtin").single_threaded) {
        @export(&workerTest, .{ .name = "gpui_worker_test" });
        @export(&@import("worker_checks.zig").read, .{ .name = "gpui_worker_read" });
    }
}
fn workerTest(stage: u32) callconv(.c) u32 {
    @import("worker_checks.zig").run(backend orelse return 1, stage) catch return 2;
    return 0;
}
