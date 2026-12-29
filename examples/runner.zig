//! Shared command-line and window ownership for the GPUI examples.
//! Each example exports launch(*App, headless) and can optionally provide
//! configure(args) and options(allocator, io). Run the native desktop
//! version by default. Pass --headless to exercise a virtual frame.
const std = @import("std");
const gpui = @import("zgpui");
const App = gpui.App;
const Window = gpui.Window;
const String = []const u8;

pub fn run(comptime Demo: type, init: std.process.Init, args: []const String) !void {
    const a = init.gpa;
    const trimmed = try a.alloc(String, args.len);
    defer a.free(trimmed);
    var count: usize = 0;
    var mode: ?bool = null;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--headless") or std.mem.eql(u8, arg, "--window")) {
            const virtual = std.mem.eql(u8, arg, "--headless");
            if (mode != null and mode.? != virtual) return error.ConflictingWindowModes;
            mode = virtual;
        } else {
            trimmed[count] = arg;
            count += 1;
        }
    }
    if (@hasDecl(Demo, "configure")) try Demo.configure(trimmed[0..count]) else if (count != 0) return error.UnexpectedArgument;
    const virtual = mode orelse false;
    var opts: gpui.ApplicationOptions = if (@hasDecl(Demo, "options")) try Demo.options(a, init.io) else .{};
    defer opts.asset_source.deinit();
    defer if (opts.file_system) |*provider| provider.deinit();
    defer if (opts.image_decoder) |*provider| provider.deinit();
    defer if (opts.http_client) |*provider| provider.deinit();
    if (opts.quit_mode == .platform_default or virtual) opts.quit_mode = .last_window_closed;
    var application = try gpui.gpui_platform.init(a, init.io, virtual, opts);
    defer application.deinit();
    var job = Launch(Demo){ .headless = virtual, .environment = init.environ_map };
    try application.run(&job);
    try application.check();
    if (!job.started) return error.ApplicationDidNotLaunch;
}

pub fn Launch(comptime Demo: type) type {
    return struct {
        headless: bool,
        environment: ?*const std.process.Environ.Map = null,
        started: bool = false,

        fn finish(window: *Window, _: *App) void {
            window.removeWindow();
        }
        pub fn call(self: *@This(), cx: *App) !void {
            errdefer cx.quit();
            if (@hasDecl(Demo, "launchWithEnvironment") and self.environment != null) {
                try Demo.launchWithEnvironment(cx, self.headless, self.environment.?);
            } else try Demo.launch(cx, self.headless);
            self.started = true;
            if (!self.headless) return;
            const windows = try cx.windows(cx.allocator);
            defer cx.allocator.free(windows);
            if (windows.len == 0) return cx.quit();
            for (windows) |handle| {
                const host = try handle.resolve(cx);
                try host.window.onNextFrame(finish);
            }
        }
    };
}
