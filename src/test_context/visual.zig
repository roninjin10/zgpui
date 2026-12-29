//! Window-scoped VisualTestContext from crates/gpui/src/app/test_context.rs.
//! Zig rewrite under Apache-2.0.
const std = @import("std");
const p = @import("../platform.zig");
const app = @import("../app.zig");
const App = app.App;
const gp = @import("../application.zig");
const e = @import("../entity.zig");
const Window = @import("../window.zig").Window;
const test_context = @import("../test_context.zig");
const sim = @import("../test_platform.zig");
const session = @import("session.zig");
const input = @import("input.zig");
const events = @import("../interactive.zig");
const Modifiers = @import("../keystroke.zig").Modifiers;
const common = @import("../element/common.zig");

/// Owned snapshot of the window manager metadata. All text and every
/// dismissal keystroke stay valid across changes and window closure.
pub const WindowStatus = struct {
    arena: std.heap.ArenaAllocator,
    title: ?[]const u8 = null,
    document_path: ?[]const u8 = null,
    preview: ?@import("../test_platform/window.zig").Preview = null,

    pub fn deinit(self: *WindowStatus) void {
        self.arena.deinit();
        self.* = undefined;
    }

    fn init(allocator: std.mem.Allocator, window: sim.TestWindow) !WindowStatus {
        var result = WindowStatus{ .arena = .init(allocator) };
        errdefer result.deinit();
        const a = result.arena.allocator();
        if (window.title()) |title| result.title = try a.dupe(u8, title);
        if (window.documentPath()) |path| result.document_path = try a.dupe(u8, path);
        if (window.previewedFile()) |preview| {
            const strokes = try a.alloc(@import("../keystroke.zig").KeybindingKeystroke, preview.dismiss_keystrokes.len);
            for (strokes, preview.dismiss_keystrokes) |*out, in| out.* = try in.clone(a);
            result.preview = .{ .path = try a.dupe(u8, preview.path), .dismiss_keystrokes = strokes };
        }
        return result;
    }
};

/// Owns a clone of the test application. The window identity is weak.
/// Access other app helpers through the public cx field.
pub const VisualTestContext = struct {
    const Self = @This();
    cx: test_context.TestAppContext,
    window: gp.AnyWindowHandle,

    pub fn fromWindow(handle: gp.AnyWindowHandle, cx: *const test_context.TestAppContext) Self {
        return .{ .window = handle, .cx = cx.clone() };
    }
    pub const init = fromWindow;
    pub fn clone(self: *const Self) Self {
        return .fromWindow(self.window, &self.cx);
    }
    pub fn deinit(self: *Self) void {
        self.cx.deinit();
        self.* = undefined;
    }
    pub fn windowHandle(self: *const Self) gp.AnyWindowHandle {
        return self.window;
    }
    pub fn platform(self: *const Self) *sim.TestPlatform {
        return self.cx.platform();
    }
    /// The returned inspection handle must be deinitialized. It remains
    /// inspectable after close without keeping the window registered.
    pub fn platformWindow(self: *const Self) !sim.TestWindow {
        return self.platform().window(self.window.id) orelse error.WindowClosed;
    }
    pub fn expectPlatformWindow(self: *const Self) sim.TestWindow {
        return self.platformWindow() catch std.debug.panic("simulated test window not found: WindowId({d})", .{@backingInt(self.window.id)});
    }
    pub fn update(self: *const Self, callback: anytype) anyerror!common.Payload(@TypeOf(e.invoke(callback, .{ @as(*Window, undefined), @as(*App, undefined) }))) {
        const Result = common.Payload(@TypeOf(e.invoke(callback, .{ @as(*Window, undefined), @as(*App, undefined) })));
        const Update = struct {
            cb: session.Bound(@TypeOf(callback)),
            pub fn call(job: *const @This(), _: *const Window.Views.AnyView, w: *Window, cx: *App) anyerror!Result {
                return e.invoke(job.cb, .{ w, cx });
            }
        };
        return self.cx.updateWindow(self.window, &Update{ .cb = callback });
    }
    pub const updateContextWindow = update;
    pub fn readApp(self: *const Self, cb: anytype) @TypeOf(self.cx.read(cb)) {
        return self.cx.read(cb);
    }
    pub const read = readApp;
    pub fn updateApp(self: *const Self, cb: anytype) @TypeOf(self.cx.update(cb)) {
        return self.cx.update(cb);
    }
    pub fn readEntity(self: *const Self, handle: anytype, cb: anytype) @TypeOf(self.cx.readEntity(handle, cb)) {
        return self.cx.readEntity(handle, cb);
    }
    pub fn updateEntity(self: *const Self, handle: anytype, cb: anytype) @TypeOf(self.cx.updateEntity(handle, cb)) {
        return self.cx.updateEntity(handle, cb);
    }
    pub fn updateWindowEntity(self: *const Self, handle: anytype, cb: anytype) @TypeOf(self.cx.updateWindowEntity(handle, cb)) {
        return self.cx.updateWindowEntity(handle, cb);
    }
    pub fn withWindow(self: *const Self, id: e.EntityId, cb: anytype) @TypeOf(self.cx.withWindow(id, cb)) {
        return self.cx.withWindow(id, cb);
    }
    pub fn updateForEntityCreation(self: *const Self, cb: anytype) anyerror!common.Payload(@TypeOf(e.invoke(cb, .{@as(*App, undefined)}))) {
        const Result = common.Payload(@TypeOf(e.invoke(cb, .{@as(*App, undefined)})));
        const Create = struct {
            callback: session.Bound(@TypeOf(cb)),
            pub fn call(job: *const @This(), _: *Window, cx: *App) anyerror!Result {
                return e.invoke(job.callback, .{cx});
            }
        };
        return self.update(&Create{ .callback = cb });
    }
    pub fn create(self: *const Self, value: anytype) !e.Entity(@TypeOf(value)) {
        const Create = struct {
            item: @TypeOf(value),
            pub fn call(job: *const @This(), cx: *App) !e.Entity(@TypeOf(value)) {
                return cx.create(job.item);
            }
        };
        return self.updateForEntityCreation(&Create{ .item = value });
    }
    pub fn new(self: *const Self, comptime T: type, build: anytype) !e.Entity(T) {
        const Make = struct {
            builder: session.Bound(@TypeOf(build)),
            pub fn call(job: *const @This(), cx: *App) !e.Entity(T) {
                return cx.new(T, job.builder);
            }
        };
        return self.updateForEntityCreation(&Make{ .builder = build });
    }
    pub fn runUntilParked(self: *const Self) !void {
        try self.cx.runUntilParked();
    }
    pub fn runFrame(self: *const Self) !bool {
        return self.cx.runFrame();
    }
    pub fn runUntilParkedWithFrame(self: *const Self) !void {
        try self.cx.runUntilParkedWithFrame();
    }
    pub fn advanceClock(self: *const Self, duration: std.Io.Duration) !void {
        try self.cx.advanceClock(duration);
    }
    pub fn dispatchAction(self: *const Self, action: anytype) !void {
        try self.cx.dispatchAction(self.window, action);
    }
    pub fn simulateKeystrokes(self: *const Self, strokes: []const u8) !void {
        try self.cx.simulateKeystrokes(self.window, strokes);
    }
    pub fn simulateInput(self: *const Self, text: []const u8) !void {
        try self.cx.simulateInput(self.window, text);
    }
    pub fn simulateMouseMove(self: *const Self, position: p.Point, button: ?events.MouseButton, modifiers: Modifiers) !void {
        try self.simulateEvent(input.mouseMove(position, button, modifiers));
    }
    pub fn simulateMouseDown(self: *const Self, position: p.Point, button: events.MouseButton, modifiers: Modifiers) !void {
        try self.simulateEvent(input.mouseDown(position, button, modifiers));
    }
    pub fn simulateMouseUp(self: *const Self, position: p.Point, button: events.MouseButton, modifiers: Modifiers) !void {
        try self.simulateEvent(input.mouseUp(position, button, modifiers));
    }
    pub fn simulateClick(self: *const Self, position: p.Point, modifiers: Modifiers) !void {
        var pin = self.clone();
        defer pin.deinit();
        try pin.simulateMouseDown(position, .left, modifiers);
        try pin.simulateMouseUp(position, .left, modifiers);
    }
    pub fn simulateScroll(self: *const Self, position: p.Point, delta: p.Point) !void {
        try self.simulateEvent(events.ScrollEvent{ .position = position, .delta = .{ .pixels = delta }, .source = .pointer, .touch_phase = .moved });
    }
    pub fn simulateModifiersChange(self: *const Self, mods: Modifiers) !void {
        try self.simulateEvent(events.ModifiersChangedEvent{ .modifiers = mods, .capslock = .{ .on = false } });
    }
    pub fn simulateCapslockChange(self: *const Self, on: bool) !void {
        try self.simulateEvent(events.ModifiersChangedEvent{ .modifiers = .{}, .capslock = .{ .on = on } });
    }
    pub fn simulateResize(self: *const Self, size: p.Size) !void {
        var pin = self.clone();
        defer pin.deinit();
        var item = try pin.platformWindow();
        defer item.deinit();
        item.simulateResize(size);
        try pin.cx.check();
    }
    pub fn simulateVisibilityChange(self: *const Self, visibility: p.types.WindowVisibility) !void {
        var pin = self.clone();
        defer pin.deinit();
        var item = try pin.platformWindow();
        defer item.deinit();
        item.simulateVisibilityChange(visibility);
        try pin.cx.check();
    }
    pub fn simulateScaleFactorChange(self: *const Self, scale: f32) !void {
        var pin = self.clone();
        defer pin.deinit();
        var item = try pin.platformWindow();
        defer item.deinit();
        item.simulateScaleFactorChange(scale);
        try pin.cx.check();
    }
    pub fn simulateAccessibilityActivation(self: *const Self) !void {
        var pin = self.clone();
        defer pin.deinit();
        var item = try pin.platformWindow();
        defer item.deinit();
        item.simulateAccessibilityActivation();
        try pin.runUntilParked();
    }
    pub fn debugBounds(self: *const Self, selector: []const u8) !?p.Bounds {
        const Query = struct {
            name: []const u8,
            pub fn call(query: *const @This(), w: *Window, _: *App) ?p.Bounds {
                return w.rendered_frame.debug_bounds.get(query.name);
            }
        };
        return self.update(&Query{ .name = selector });
    }
    /// Paint a concrete element and return both owned states. The caller
    /// must call deinit on the result. Space can be pixels or AvailableSpace.
    pub fn draw(self: *const Self, origin: p.Point, space: anytype, builder: anytype) !@import("rendering.zig").Painted(@TypeOf(builder)) {
        var pin = self.clone();
        defer pin.deinit();
        try pin.pendingFrame();
        var job = @import("rendering.zig").Draw(@TypeOf(builder)).init(origin, space, builder);
        return pin.update(&job);
    }
    fn pendingFrame(self: *const Self) !void {
        var item = try self.platformWindow();
        defer item.deinit();
        _ = item.simulateScheduledFrame();
        try item.check();
        try self.cx.check();
    }
    /// Redraw before the input. Recheck registration since the frame
    /// callback itself may have closed this window.
    pub fn simulateEvent(self: *const Self, event: anytype) !void {
        var pin = self.clone();
        defer pin.deinit();
        const platform_event = input.platformInput(event);
        try pin.pendingFrame();
        if (pin.platform().window(pin.window.id)) |value| {
            var item = value;
            defer item.deinit();
            _ = item.simulateInput(platform_event);
            try item.check();
        }
        try pin.runUntilParked();
    }
    pub fn deactivateWindow(self: *const Self) !void {
        var pin = self.clone();
        defer pin.deinit();
        var item = try pin.platformWindow();
        defer item.deinit();
        if (pin.platform().activeWindow() == pin.window.id) try pin.platform().setActiveWindow(null);
        try pin.runUntilParked();
    }
    pub fn simulateClose(self: *const Self) !bool {
        var pin = self.clone();
        defer pin.deinit();
        var item = try pin.platformWindow();
        defer item.deinit();
        return item.simulateShouldClose();
    }
    /// Caller owns this snapshot. Use the individual getters for borrowed data.
    pub fn windowStatus(self: *const Self, allocator: std.mem.Allocator) !WindowStatus {
        var item = try self.platformWindow();
        defer item.deinit();
        return WindowStatus.init(allocator, item);
    }
    /// Borrowed from the live window until the next title change or close.
    pub fn windowTitle(self: *const Self) !?[]const u8 {
        var item = try self.platformWindow();
        defer item.deinit();
        return item.title();
    }
    /// Borrowed until replaced or the window closes.
    pub fn documentPath(self: *const Self) !?[]const u8 {
        var item = try self.platformWindow();
        defer item.deinit();
        return item.documentPath();
    }
    /// The path and keystrokes are borrowed until replaced or closed.
    pub fn previewedFile(self: *const Self) !?@import("../test_platform/window.zig").Preview {
        var item = try self.platformWindow();
        defer item.deinit();
        return item.previewedFile();
    }
};
