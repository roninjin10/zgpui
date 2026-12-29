//! Offline filesystem and HTTP fixtures for the image examples.
//! Mirrors example_support/image_http.rs at 8033604e6b36.
const std = @import("std");
const gpui = @import("zgpui");
const source = @import("source.zig");
const http = gpui.http_client;
const Allocator = std.mem.Allocator;

pub const local_path = "/fixtures/exif-orientation-rotate-180.jpg";
pub const icon_path = "/fixtures/app-icon.png";
const Files = struct {
    pub fn read(_: *Files, a: Allocator, path: []const u8, limit: gpui.file_system.ReadLimit) ![]u8 {
        const data: []const u8 = if (std.mem.eql(u8, path, local_path)) source.oriented else if (std.mem.eql(u8, path, icon_path)) source.icon else return error.FileNotFound;
        if (limit == .bytes and data.len > limit.bytes) return error.FileTooLarge;
        return a.dupe(u8, data);
    }
};
const Fixture = struct { url: []const u8, mime: []const u8, bytes: []const u8 };
const fixtures = [_]Fixture{
    .{ .url = "https://images.example/icon.png", .mime = "image/png", .bytes = source.icon },
    .{ .url = "https://images.example/colors.svg", .mime = "image/svg+xml", .bytes = source.colors },
    .{ .url = "https://images.example/arrow.svg", .mime = "image/svg+xml", .bytes = source.arrow },
    .{ .url = "https://images.example/oriented.jpg", .mime = "image/jpeg", .bytes = source.oriented },
};
/// Keep cache entries distinct even when serving the same fixture.
pub fn url(buffer: []u8, id: usize) ![]const u8 {
    return std.fmt.bufPrint(buffer, "{s}?id={d}", .{ fixtures[id % fixtures.len].url, id });
}
const OfflineClient = struct {
    pub fn send(_: *OfflineClient, request: *http.Request) !http.Response {
        const base = std.mem.sliceTo(request.uri, '?');
        for (fixtures) |fixture| {
            if (!std.mem.eql(u8, base, fixture.url)) continue;
            var response = http.Response.init(request.allocator, .ok, try http.AsyncBody.copyBytes(request.allocator, fixture.bytes));
            errdefer response.deinit();
            try response.headers.append("content-type", fixture.mime);
            return response;
        }
        return http.Response.init(request.allocator, .not_found, .{});
    }
};
pub fn options(a: Allocator, io: std.Io) !gpui.ApplicationOptions {
    var opts = try source.options(a, io);
    errdefer opts.image_decoder.?.deinit();
    opts.file_system = try gpui.FileSystem.initOwned(a, Files{});
    errdefer opts.file_system.?.deinit();
    opts.http_client = try http.HttpClient.initOwned(a, OfflineClient{});
    return opts;
}

const Quit = gpui.UnitAction("image::Quit");
fn quit(_: *const Quit, cx: *gpui.App) void {
    cx.quit();
}
pub fn menu(cx: *gpui.App, comptime title: []const u8) !void {
    const a = cx.allocator;
    try cx.onAction(Quit, quit);
    var key = try gpui.KeyBinding.init(a, "cmd-q", .unit(Quit.action_name), null);
    defer key.deinit(a);
    try cx.bindKeys(&.{key});
    var root = try gpui.Menu.init(a, title);
    defer root.deinit(a);
    var item = try gpui.MenuItem.initAction(a, "Quit", Quit{});
    defer item.deinit(a);
    try root.setItems(a, &.{item});
    try cx.setMenus(&.{root});
}

pub fn verify(cx: *gpui.App) !void {
    const a = cx.allocator;
    const client = cx.httpClient() orelse return error.NoHttpProvider;
    for (fixtures, 0..) |fixture, id| {
        var buffer: [96]u8 = undefined;
        var response = try client.get(a, try url(&buffer, id + fixtures.len), .{}, false);
        defer response.deinit();
        if (response.status != .ok) return error.FixtureNotFound;
        const body = try response.body.readToEnd(a, 1 << 21);
        defer a.free(body);
        if (!std.mem.eql(u8, body, fixture.bytes)) return error.WrongImage;
    }
    const fs = cx.fileSystem() orelse return error.NoFileProvider;
    const bytes = try fs.read(a, local_path, .unlimited);
    defer a.free(bytes);
    if (!std.mem.eql(u8, bytes, source.oriented)) return error.WrongFile;
    var image = try source.decoded(cx, bytes);
    defer image.deinit();
    if (image.frameCount() != 1) return error.CorruptJpeg;
}

/// Drive image services and loading animations on one virtual clock. Its
/// lifetime follows the application so a final frame can still use the cache.
pub fn testClock(cx: *gpui.App) !*gpui.TestScheduler {
    var runtime = try gpui.TestRuntime.init(cx.allocator, cx.io, .withSeed(42));
    const clock = runtime.scheduler();
    cx.setGlobal(runtime) catch |err| {
        runtime.deinit();
        return err;
    };
    const fg = gpui.ForegroundExecutor.fromLocal(clock.foreground());
    defer fg.deinit();
    try gpui.asset_cache.install(cx, fg);
    try gpui.animations.install(cx, fg.inner);
    return clock;
}

/// Headless assertions run during launch, inside an App update. Explicitly
/// redraw after ticking so completions need no nested mutable App borrow.
pub fn manualRedraw(comptime Loader: type, source_key: *const Loader.Source, cx: *gpui.App) !void {
    if (!gpui.hasAsset(Loader, source_key, cx)) return error.ImageNotRequested;
    var waiting = (try gpui.assetEntry(Loader, source_key, cx)).takeWaitingViews();
    waiting.deinit();
}
