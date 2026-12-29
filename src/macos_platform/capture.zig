//! ScreenCaptureKit extension to the Apache-2.0 Zig rewrite of
//! crates/gpui_platform_macos/src/platform.rs. The pinned GPUI platform
//! protocol has no capture method. This opt-in one-shot API uses macOS 14+
//! and returns an owned CGImage. It never requests recording permission.
const std = @import("std");
const executor = @import("../executor.zig");
const n = @import("native.zig");
const native_display = @import("../apple_display/native.zig");
const completion = @import("completion.zig");
const Id = n.Id;
const send = n.send;
const Allocator = std.mem.Allocator;

extern fn CGPreflightScreenCaptureAccess() bool;
extern fn CGImageRetain(image: Id) Id;
extern fn CGImageRelease(image: Id) void;
extern fn CGImageGetWidth(image: Id) usize;
extern fn CGImageGetHeight(image: Id) usize;
extern fn objc_getClass(name: [*:0]const u8) ?Id;

/// The ID is a CGDirectDisplayID or CGWindowID, not a GPUI WindowId.
pub const Target = union(enum) { display: u32, window: u32 };
pub const Options = struct {
    target: Target,
    show_cursor: bool = false,
};

pub const Image = struct {
    cg_image: Id,
    pub fn width(self: Image) usize {
        return CGImageGetWidth(self.cg_image);
    }
    pub fn height(self: Image) usize {
        return CGImageGetHeight(self.cg_image);
    }
    pub fn deinit(self: *Image) void {
        CGImageRelease(self.cg_image);
        self.* = undefined;
    }
};

pub const Result = union(enum) {
    success: Image,
    failure: anyerror,
    pub fn take(self: *Result) !Image {
        defer self.* = .{ .failure = error.AlreadyTaken };
        return switch (self.*) {
            .success => |image| image,
            .failure => |err| err,
        };
    }
    pub fn deinit(self: *Result) void {
        if (self.* == .success) self.success.deinit();
        self.* = .{ .failure = error.AlreadyTaken };
    }
};

pub const Task = executor.Task(Result);
const Reply = completion.Reply(Result);

/// No prompting, even when capture was never authorized. The user may
/// explicitly grant access through System Settings outside this API.
pub fn capture(a: Allocator, io: std.Io, fg: executor.ForegroundExecutor, options: Options) Task {
    return start(a, io, fg, options) catch |err| .ready(.{ .failure = err });
}

fn start(a: Allocator, io: std.Io, fg: executor.ForegroundExecutor, options: Options) !Task {
    try n.checkMain();
    const pool = n.Pool.init();
    defer pool.deinit();
    if (n.osVersion().major < 14) return error.ScreenCaptureUnsupported;
    if (!CGPreflightScreenCaptureAccess()) return error.ScreenCaptureAccessDenied;
    // Resolve the classes at runtime so older deployment targets can still
    // launch without loading ScreenCaptureKit.
    if (objc_getClass("SCScreenshotManager") == null) {
        const path = try n.string("/System/Library/Frameworks/ScreenCaptureKit.framework");
        const framework = send(?Id, n.class("NSBundle"), "bundleWithPath:", .{path}) orelse return error.ScreenCaptureUnsupported;
        if (!n.objc.flag(framework, "load", .{})) return error.ScreenCaptureUnsupported;
    }
    const content = objc_getClass("SCShareableContent") orelse return error.ScreenCaptureUnsupported;
    const request = try a.create(Request);
    errdefer a.destroy(request);
    const pair = try Reply.init(a, io, fg);
    request.* = .{ .options = options, .reply = pair.sender };
    defer request.release();
    const block = completion.Block(Request, .capture, Request.received){ .state = request };
    send(void, content, "getShareableContentExcludingDesktopWindows:onScreenWindowsOnly:completionHandler:", .{ n.boolean(false), n.boolean(false), &block });
    return pair.task;
}

fn dimension(points: f64, scale: f32) !usize {
    const pixels = @round(points * @as(f64, scale));
    if (!std.math.isFinite(pixels) or pixels < 1 or pixels > std.math.maxInt(u32)) return error.InvalidCaptureSize;
    return @intFromFloat(pixels);
}

fn findTarget(content: Id, target: Target) ?Id {
    const list = switch (target) {
        .display => n.get(content, "displays"),
        .window => n.get(content, "windows"),
    } orelse return null;
    for (0..send(usize, list, "count", .{})) |i| {
        const item = send(Id, list, "objectAtIndex:", .{i});
        const match = switch (target) {
            .display => |id| send(u32, item, "displayID", .{}) == id,
            .window => |id| send(u32, item, "windowID", .{}) == id,
        };
        if (match) return item;
    }
    return null;
}

const Request = struct {
    refs: std.atomic.Value(usize) = .init(1),
    reply: *Reply,
    options: Options,

    pub fn retain(self: *Request) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }
    pub fn release(self: *Request) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        const a = self.reply.allocator;
        self.reply.release();
        a.destroy(self);
    }
    fn received(self: *Request, content: ?Id, failure: ?Id) void {
        if (failure != null or content == null) return self.reply.complete(.{ .failure = error.CaptureSourcesUnavailable });
        self.submit(content.?) catch |err| self.reply.complete(.{ .failure = err });
    }
    fn submit(self: *Request, content: Id) !void {
        const pool = n.Pool.init();
        defer pool.deinit();
        const item = findTarget(content, self.options.target) orelse return error.CaptureTargetNotFound;
        const manager = objc_getClass("SCScreenshotManager") orelse return error.ScreenCaptureUnsupported;
        const excluded = try n.objc.array(&.{});
        const allocated = n.get(objc_getClass("SCContentFilter"), "alloc") orelse return error.NativeAllocationFailed;
        const filter = switch (self.options.target) {
            .display => send(?Id, allocated, "initWithDisplay:excludingWindows:", .{ item, excluded }),
            .window => send(?Id, allocated, "initWithDesktopIndependentWindow:", .{item}),
        } orelse return error.InvalidCaptureFilter;
        defer n.objc.release(filter);
        const config = n.get(objc_getClass("SCStreamConfiguration"), "new") orelse return error.NativeAllocationFailed;
        defer n.objc.release(config);
        const rect = native_display.send(native_display.Rect, filter, "contentRect", .{});
        const scale = send(f32, filter, "pointPixelScale", .{});
        send(void, config, "setWidth:", .{try dimension(rect.size.width, scale)});
        send(void, config, "setHeight:", .{try dimension(rect.size.height, scale)});
        send(void, config, "setShowsCursor:", .{n.boolean(self.options.show_cursor)});
        const block = completion.Block(Reply, .image, receivedImage){ .state = self.reply };
        send(void, manager, "captureImageWithFilter:configuration:completionHandler:", .{ filter, config, &block });
    }
};

fn receivedImage(reply: *Reply, image: ?Id, failure: ?Id) void {
    if (failure != null or image == null) return reply.complete(.{ .failure = error.ScreenCaptureFailed });
    reply.complete(.{ .success = .{ .cg_image = CGImageRetain(image.?) } });
}

test "capture validates scaled sizes without requesting access or taking an image" {
    try std.testing.expectEqual(2048, try dimension(1024, 2));
    try std.testing.expectEqual(151, try dimension(100.5, 1.5));
    for ([_]f64{ 0, -1, std.math.inf(f64), std.math.nan(f64), 0x100000000 }) |points|
        try std.testing.expectError(error.InvalidCaptureSize, dimension(points, 1));
    var result: Result = .{ .failure = error.CaptureTargetNotFound };
    try std.testing.expectError(error.CaptureTargetNotFound, result.take());
    try std.testing.expectError(error.AlreadyTaken, result.take());
}

extern fn CGBitmapContextCreateImage(context: *const anyopaque) ?Id;

test "synthetic bitmap survives completion, duplicate and producer destruction" {
    const cg = @import("../apple_text/native.zig");
    const testing = std.testing;
    var rt = try @import("../scheduler.zig").TestRuntime.init(testing.allocator, testing.io, .{});
    defer rt.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(rt.scheduler().foreground());
    defer fg.deinit();
    var pair = try Reply.init(testing.allocator, testing.io, fg);
    defer pair.task.deinit();
    var pixels: [8]u8 = .{ 0, 0, 0, 255, 0, 255, 0, 255 };
    const space = cg.CGColorSpaceCreateDeviceRGB() orelse return error.OutOfMemory;
    defer cg.CGColorSpaceRelease(space);
    const context = cg.CGBitmapContextCreate(&pixels, 2, 1, 8, 8, space, 1) orelse return error.BitmapContextFailed;
    defer cg.CGContextRelease(context);
    const image = CGBitmapContextCreateImage(context) orelse return error.BitmapCreationFailed;
    const block = completion.Block(Reply, .image, receivedImage){ .state = pair.sender };
    block.invoke(&block, image, null);
    block.invoke(&block, image, null);
    CGImageRelease(image);
    pair.sender.release();
    try rt.scheduler().run();
    var result = pair.task.poll(.noop).ready;
    defer result.deinit();
    var output = try result.take();
    defer output.deinit();
    try testing.expectEqual(2, output.width());
    try testing.expectEqual(1, output.height());
}

test "source lookup and screenshot failures propagate without capture" {
    const testing = std.testing;
    var rt = try @import("../scheduler.zig").TestRuntime.init(testing.allocator, testing.io, .{});
    defer rt.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(rt.scheduler().foreground());
    defer fg.deinit();
    var first = try Reply.init(testing.allocator, testing.io, fg);
    defer first.task.deinit();
    const request = try testing.allocator.create(Request);
    request.* = .{ .reply = first.sender, .options = .{ .target = .{ .window = 1 } } };
    Request.received(request, null, null);
    request.release();
    var second = try Reply.init(testing.allocator, testing.io, fg);
    defer second.task.deinit();
    receivedImage(second.sender, null, null);
    second.sender.release();
    try rt.scheduler().run();
    try testing.expectEqual(error.CaptureSourcesUnavailable, first.task.poll(.noop).ready.failure);
    try testing.expectEqual(error.ScreenCaptureFailed, second.task.poll(.noop).ready.failure);
}
