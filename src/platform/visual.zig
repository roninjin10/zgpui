//! Native rendering with a controlled executor, matching platform/visual_test.rs.
//! This backend never runs the native event loop. The native backend must be
//! able to open windows before run. Keep the test runtime alive through
//! deinit. Clipboard writes stay local to the visual test.
const std = @import("std");
const Allocator = std.mem.Allocator;
const p = @import("../platform.zig");
const t = p.types;
const keys = @import("../keystroke.zig");
const executor = @import("../executor.zig");
const scheduler = @import("../scheduler.zig");
const clip = @import("../clipboard.zig");
const CursorStyle = @import("../style.zig").CursorStyle;

const Quit = struct {
    allocator: Allocator,
    refs: usize = 1,
    callback: p.Slot(p.PredicateCallback) = .{},

    fn release(self: *Quit) void {
        self.refs -= 1;
        if (self.refs == 0) {
            self.callback.deinit();
            self.allocator.destroy(self);
        }
    }

    fn request(self: *Quit, foreground: executor.ForegroundExecutor) !void {
        self.refs += 1;
        errdefer self.release();
        var task = try foreground.spawn(Request{ .quit = self });
        task.detach();
    }

    const Request = struct {
        pub const Output = void;
        quit: *Quit,
        pub fn poll(self: *Request, _: scheduler.Waker) scheduler.Poll(void) {
            if (self.quit.callback.take()) |callback| {
                if (callback.invoke(.{})) {
                    p.discard(callback);
                } else {
                    // A veto leaves the callback installed for another request.
                    self.quit.callback.replace(callback);
                }
            }
            return .{ .ready = {} };
        }
        pub fn deinit(self: *Request) void {
            self.quit.release();
        }
    };
};

pub fn VisualTestPlatformFor(comptime Handler: type) type {
    return struct {
        const Self = @This();
        pub const Platform = p.PlatformFor(Handler);
        pub const Window = Platform.Window;
        const kinds = std.meta.tags(clip.ClipboardKind);
        native: Platform,
        foreground: executor.ForegroundExecutor,
        quit_state: *Quit,
        clipboards: [kinds.len]?clip.ClipboardItem = @splat(null),
        quit_error: ?anyerror = null,

        pub fn init(a: Allocator, native: Platform, foreground: executor.ForegroundExecutor) !Self {
            const state = try a.create(Quit);
            state.* = .{ .allocator = a };
            return .{ .native = native.clone(), .foreground = foreground.clone(), .quit_state = state };
        }

        pub fn deinit(self: *Self) void {
            self.quit_state.release();
            for (&self.clipboards) |*item| if (item.*) |*value| value.deinit();
            self.native.deinit();
            self.foreground.deinit();
            self.* = undefined;
        }

        pub fn platform(self: *Self) Platform {
            return .init(self);
        }
        pub fn platformInfo(self: *Self) t.PlatformInfo {
            return self.native.platformInfo();
        }
        pub fn foregroundExecutor(self: *Self) executor.ForegroundExecutor {
            return self.foreground.clone();
        }
        pub fn textSystem(self: *Self) p.PlatformTextSystem {
            return self.native.textSystem();
        }
        pub fn run(_: *Self, launch: p.VoidCallback) void {
            launch.invokeOnce(.{});
        }
        pub fn quitsAfterLastWindowByDefault(self: *Self) bool {
            return self.native.quitsAfterLastWindowByDefault();
        }
        pub fn onQuit(self: *Self, callback: p.PredicateCallback) void {
            self.quit_state.callback.replace(callback);
        }
        pub fn requestQuit(self: *Self) !void {
            try self.quit_state.request(self.foreground);
        }

        /// Platform.quit is infallible. A test can inspect a failed submission
        /// via quit_error or call requestQuit directly to propagate it.
        pub fn quit(self: *Self) void {
            self.requestQuit() catch |err| {
                self.quit_error = err;
            };
        }

        pub fn restart(_: *Self, _: ?[]const u8, _: []const []const u8) void {}
        pub fn activate(_: *Self, _: bool) void {}
        pub fn updateJumpList(_: *Self, _: []const t.MenuItem, entries: p.JumpList) p.JumpListTask {
            const allocator = entries.allocator;
            p.discard(entries);
            return .ready(.{ .allocator = allocator, .items = &.{} });
        }
        pub fn compositorName(self: *Self) []const u8 {
            return self.native.compositorName();
        }
        pub fn displays(self: *Self) []const p.PlatformDisplay {
            return self.native.displays();
        }
        pub fn primaryDisplay(self: *Self) ?p.PlatformDisplay {
            return self.native.primaryDisplay();
        }
        pub fn onDisplaysChanged(self: *Self, callback: p.VoidCallback) void {
            self.native.onDisplaysChanged(callback);
        }
        pub fn activeWindow(self: *Self) ?t.WindowId {
            return self.native.activeWindow();
        }
        pub fn windowStack(self: *Self) ?[]const t.WindowId {
            return self.native.windowStack();
        }
        pub fn openWindow(self: *Self, handle: t.WindowId, options: t.WindowParams) !Window {
            return self.native.openWindow(handle, options);
        }

        pub fn windowAppearance(self: *Self) t.WindowAppearance {
            return self.native.windowAppearance();
        }
        pub fn openUrl(self: *Self, url: []const u8) void {
            self.native.openUrl(url);
        }
        pub fn onOpenUrls(_: *Self, callback: p.OpenUrlsCallback) void {
            p.discard(callback);
        }
        pub fn registerUrlScheme(_: *Self, _: []const u8) p.ResultTask {
            return .ready({});
        }
        pub fn promptForPaths(_: *Self, _: t.PathPromptOptions) p.PathsTask {
            return .ready(.{ .success = null });
        }
        pub fn promptForNewPath(_: *Self, _: []const u8, _: ?[]const u8) p.NewPathTask {
            return .ready(.{ .success = null });
        }
        pub fn canSelectMixedFilesAndDirs(_: *Self) bool {
            return true;
        }
        pub fn revealPath(self: *Self, path: []const u8) void {
            self.native.revealPath(path);
        }
        pub fn openWithSystem(self: *Self, path: []const u8) void {
            self.native.openWithSystem(path);
        }
        pub fn onReopen(_: *Self, callback: p.VoidCallback) void {
            p.discard(callback);
        }

        pub fn appPath(self: *Self) !p.Path {
            return self.native.appPath();
        }
        pub fn pathForAuxiliaryExecutable(self: *Self, name: []const u8) !p.Path {
            return self.native.pathForAuxiliaryExecutable(name);
        }
        pub fn setCursorStyle(self: *Self, style: CursorStyle) void {
            self.native.setCursorStyle(style);
        }
        pub fn hideCursorUntilMouseMoves(self: *Self) void {
            self.native.hideCursorUntilMouseMoves();
        }
        pub fn isCursorVisible(self: *Self) bool {
            return self.native.isCursorVisible();
        }
        pub fn shouldAutoHideScrollbars(self: *Self) bool {
            return self.native.shouldAutoHideScrollbars();
        }

        pub fn readClipboard(self: *Self, kind: clip.ClipboardKind) ?clip.ClipboardItem {
            return if (self.clipboards[@backingInt(kind)]) |item| item.clone() else null;
        }
        pub fn writeClipboard(self: *Self, kind: clip.ClipboardKind, item: clip.ClipboardItem) void {
            const slot = &self.clipboards[@backingInt(kind)];
            if (slot.*) |*old| old.deinit();
            slot.* = item;
        }
        pub fn writeCredentials(_: *Self, _: []const u8, _: []const u8, _: []const u8) p.ResultTask {
            return .ready({});
        }
        pub fn readCredentials(_: *Self, _: []const u8) p.CredentialsTask {
            return .ready(.{ .success = null });
        }
        pub fn deleteCredentials(_: *Self, _: []const u8) p.ResultTask {
            return .ready({});
        }
        pub fn keyboardLayout(self: *Self) keys.PlatformKeyboardLayout {
            return self.native.keyboardLayout();
        }
        pub fn onKeyboardLayoutChange(_: *Self, callback: p.VoidCallback) void {
            p.discard(callback);
        }
        pub fn preventAppNap(_: *Self, _: []const u8) t.ActivityGuard {
            return .{};
        }
        pub fn preventIdleSleep(_: *Self, _: []const u8) p.ActivityTask {
            return .ready(.{ .failure = error.IdleSleepPreventionUnsupported });
        }
    };
}
