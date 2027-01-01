//! A platform-neutral window backend. Open windows hold a lease, while
//! queued work and retained frame wakers reference only the control block.
//! Closing a window releases its state and lease even with a pending timer.
const std = @import("std");
const Allocator = std.mem.Allocator;
const p = @import("../platform.zig");
const t = @import("../platform_types.zig");
const keys = @import("../keystroke.zig");
const scheduler = @import("../scheduler.zig");
const ForegroundExecutor = @import("../executor.zig").ForegroundExecutor;
const HeadlessAtlas = @import("../atlas.zig").HeadlessAtlas;
const binding = @import("binding.zig");

pub const frame_interval: std.Io.Duration = .fromMicroseconds(16_667);

const Lease = struct {
    allocator: Allocator,
    refs: usize = 1,

    fn release(self: *Lease) void {
        self.refs -= 1;
        if (self.refs == 0) self.allocator.destroy(self);
    }
};

pub fn HeadlessWindowsFor(comptime Handler: type) type {
    return struct {
        const Self = @This();
        pub const Window = p.PlatformWindowFor(Handler);
        foreground: ForegroundExecutor,
        lease: *Lease,

        pub fn init(a: Allocator, foreground: ForegroundExecutor) !Self {
            const lease = try a.create(Lease);
            lease.* = .{ .allocator = a };
            return .{ .foreground = foreground.clone(), .lease = lease };
        }

        pub fn deinit(self: *Self) void {
            self.foreground.deinit();
            self.lease.release();
            self.* = undefined;
        }

        pub fn isEmpty(self: Self) bool {
            return self.lease.refs == 1;
        }

        pub fn open(self: Self, params: t.WindowParams, appearance: t.WindowAppearance) !Window {
            const a = self.lease.allocator;
            const title = if (params.titlebar) |bar| if (bar.title) |text| text.asStr() else "" else "";
            const state = try a.create(State);
            errdefer a.destroy(state);
            const text = try a.dupe(u8, title);
            errdefer a.free(text);
            var atlas = try HeadlessAtlas.init(a);
            errdefer atlas.deinit();
            state.* = .{
                .allocator = a,
                .lease = self.lease,
                .foreground = self.foreground.clone(),
                .appearance = appearance,
                .atlas = atlas,
                .frame = params.window_bounds,
                .title = text,
            };
            errdefer state.foreground.deinit();
            const window = try Window.initOwned(a, Backend{ .state = state });
            self.lease.refs += 1;
            return window;
        }

        const State = struct {
            allocator: Allocator,
            refs: usize = 1,
            closed: bool = false,
            lease: *Lease,
            foreground: ForegroundExecutor,
            appearance: t.WindowAppearance,
            atlas: HeadlessAtlas,
            frame: t.WindowBounds,
            title: []u8,
            handler: ?Handler = null,
            frame_scheduled: bool = false,
            last_frame: ?scheduler.Instant = null,
            on_request_frame: p.Slot(p.FrameCallback) = .{},
            on_resize: p.Slot(p.ResizeCallback) = .{},
            on_moved: p.Slot(p.VoidCallback) = .{},

            fn release(self: *State) void {
                self.refs -= 1;
                if (self.refs == 0) self.allocator.destroy(self);
            }

            fn close(self: *State) void {
                self.closed = true;
                self.lease.release();
                self.on_request_frame.deinit();
                self.on_resize.deinit();
                self.on_moved.deinit();
                if (self.handler) |*old| binding.drop(self.allocator, old);
                self.allocator.free(self.title);
                self.atlas.deinit();
                self.foreground.deinit();
                self.release();
            }

            fn enqueue(self: *State, event: Event) !void {
                if (self.closed) return;
                var timer: scheduler.Timer = .{};
                if (event == .frame) {
                    if (self.frame_scheduled) return;
                    if (self.last_frame) |last| {
                        const now = self.foreground.asRef().now();
                        const elapsed = @max(0, last.durationTo(now).nanoseconds);
                        if (elapsed < frame_interval.nanoseconds) {
                            timer = try self.foreground.asRef().timer(.fromNanoseconds(frame_interval.nanoseconds - elapsed));
                        }
                    }
                    self.frame_scheduled = true;
                }
                self.refs += 1;
                var future: Dispatch = .{ .state = self, .event = event, .timer = timer };
                errdefer future.deinit();
                var task = try self.foreground.spawn(future);
                task.detach();
            }

            fn change(self: *State, next: t.WindowBounds, mode_change: bool) !void {
                const previous = self.frame;
                const before = previous.getBounds();
                const after = next.getBounds();
                self.frame = next;
                errdefer self.frame = previous;
                if (mode_change or !before.size.eql(after.size)) {
                    try self.enqueue(.resize);
                } else if (!before.origin.eql(after.origin)) {
                    try self.enqueue(.moved);
                }
            }

            fn changeBounds(self: *State, frame: p.Bounds) !void {
                switch (self.frame) {
                    inline else => |_, tag| try self.change(@unionInit(t.WindowBounds, @tagName(tag), frame), false),
                }
            }

            fn wake(raw: ?*anyopaque, _: p.FrameWaker.Args) anyerror!void {
                const state: *State = @ptrCast(@alignCast(raw.?));
                try state.enqueue(.frame);
            }

            fn dropWake(raw: ?*anyopaque) void {
                const state: *State = @ptrCast(@alignCast(raw.?));
                state.release();
            }
        };

        const Event = enum { frame, moved, resize };
        const Dispatch = struct {
            pub const Output = void;
            state: *State,
            event: Event,
            timer: scheduler.Timer,
            delivered: bool = false,

            pub fn poll(self: *Dispatch, waker: scheduler.Waker) scheduler.Poll(void) {
                const state = self.state;
                if (state.closed) return .{ .ready = {} };
                if (self.timer.poll(waker) == .pending) return .pending;
                self.delivered = true;
                switch (self.event) {
                    .frame => {
                        state.frame_scheduled = false;
                        state.last_frame = state.foreground.asRef().now();
                        _ = state.on_request_frame.invoke(.{.{ .signal_source = .local_schedule }});
                    },
                    .moved => _ = state.on_moved.invoke(.{}),
                    .resize => _ = state.on_resize.invoke(.{ state.frame.getBounds().size, 1 }),
                }
                return .{ .ready = {} };
            }

            pub fn deinit(self: *Dispatch) void {
                if (!self.delivered and self.event == .frame) self.state.frame_scheduled = false;
                self.timer.deinit();
                self.state.release();
            }
        };

        const Backend = struct {
            state: *State,

            pub fn deinit(self: *Backend) void {
                self.state.close();
            }
            pub fn bounds(self: Backend) p.Bounds {
                return self.state.frame.getBounds();
            }
            pub fn windowBounds(self: Backend) t.WindowBounds {
                return self.state.frame;
            }
            pub fn contentSize(self: Backend) p.Size {
                return self.bounds().size;
            }
            pub fn isMaximized(self: Backend) bool {
                return self.state.frame == .maximized;
            }
            pub fn isFullscreen(self: Backend) bool {
                return self.state.frame == .fullscreen;
            }
            pub fn resize(self: Backend, size: p.Size) !void {
                try self.state.changeBounds(.init(self.bounds().origin, size));
            }
            pub fn setBounds(self: Backend, rect: p.Bounds, _: ?t.DisplayId) !void {
                if (!self.isFullscreen()) try self.state.changeBounds(rect);
            }
            pub fn zoom(self: Backend) !void {
                const next: t.WindowBounds = switch (self.state.frame) {
                    .windowed => |frame| .{ .maximized = frame },
                    .maximized => |frame| .{ .windowed = frame },
                    .fullscreen => self.state.frame,
                };
                try self.state.change(next, true);
            }
            pub fn toggleFullscreen(self: Backend) !void {
                const next: t.WindowBounds = if (self.isFullscreen())
                    .{ .windowed = self.bounds() }
                else
                    .{ .fullscreen = self.bounds() };
                try self.state.change(next, true);
            }

            pub fn getTitle(self: Backend) []const u8 {
                return self.state.title;
            }
            pub fn setTitle(self: Backend, title: []const u8) !void {
                const owned = try self.state.allocator.dupe(u8, title);
                self.state.allocator.free(self.state.title);
                self.state.title = owned;
            }
            pub fn setTextInputConfiguration(_: Backend, _: @import("../input.zig").TextInputConfiguration) void {}
            pub fn setInputHandler(self: Backend, value: Handler) void {
                var previous = self.state.handler;
                self.state.handler = value;
                if (previous) |*old| binding.drop(self.state.allocator, old);
            }
            pub fn takeInputHandler(self: Backend) ?Handler {
                defer self.state.handler = null;
                return self.state.handler;
            }
            pub fn frameWaker(self: Backend) ?p.FrameWaker {
                self.state.refs += 1;
                return .{ .context = self.state, .call = State.wake, .release = State.dropWake };
            }
            pub fn scheduleFrame(self: Backend) !void {
                try self.state.enqueue(.frame);
            }
            pub fn onRequestFrame(self: Backend, cb: p.FrameCallback) void {
                self.state.on_request_frame.replace(cb);
            }
            pub fn onResize(self: Backend, cb: p.ResizeCallback) void {
                self.state.on_resize.replace(cb);
            }
            pub fn onMoved(self: Backend, cb: p.VoidCallback) void {
                self.state.on_moved.replace(cb);
            }

            pub fn spriteAtlas(self: Backend) p.PlatformAtlas {
                return self.state.atlas.platform();
            }
            pub fn appearance(self: Backend) t.WindowAppearance {
                return self.state.appearance;
            }
            pub fn scaleFactor(_: Backend) f32 {
                return 1;
            }
            pub fn display(_: Backend) ?p.PlatformDisplay {
                return null;
            }
            pub fn mousePosition(_: Backend) p.Point {
                return .{};
            }
            pub fn modifiers(_: Backend) keys.Modifiers {
                return .{};
            }
            pub fn capslock(_: Backend) keys.Capslock {
                return .{};
            }
            pub fn prompt(_: Backend, _: t.PromptLevel, _: []const u8, _: ?[]const u8, _: []const t.PromptButton) ?p.PromptTask {
                return null;
            }
            pub fn activate(_: Backend) void {}
            pub fn minimize(_: Backend) void {}
            pub fn isActive(_: Backend) bool {
                return false;
            }
            pub fn isHovered(_: Backend) bool {
                return false;
            }
            pub fn visibility(_: Backend) t.WindowVisibility {
                return .hidden;
            }
            pub fn backgroundAppearance(_: Backend) t.WindowBackgroundAppearance {
                return .@"opaque";
            }
            pub fn setBackgroundAppearance(_: Backend, _: t.WindowBackgroundAppearance) void {}
            pub fn draw(_: Backend, _: *const p.Scene) t.DrawOutcome {
                return .presented;
            }
            pub fn isSubpixelRenderingSupported(_: Backend) bool {
                return false;
            }
            pub fn updateImePosition(_: Backend, _: p.Bounds) void {}
            pub fn gpuSpecs(_: Backend) ?p.GpuSpecs {
                return null;
            }
            pub fn onInput(_: Backend, cb: p.InputCallback) void {
                p.discard(cb);
            }
            pub fn onActiveStatusChange(_: Backend, cb: p.BoolCallback) void {
                p.discard(cb);
            }
            pub fn onVisibilityChange(_: Backend, cb: p.VisibilityCallback) void {
                p.discard(cb);
            }
            pub fn onHoverStatusChange(_: Backend, cb: p.BoolCallback) void {
                p.discard(cb);
            }
            pub fn onDisplayChanged(_: Backend, cb: p.VoidCallback) void {
                p.discard(cb);
            }
            pub fn onShouldClose(_: Backend, cb: p.PredicateCallback) void {
                p.discard(cb);
            }
            pub fn onClose(_: Backend, cb: p.VoidCallback) void {
                p.discard(cb);
            }
            pub fn onAppearanceChanged(_: Backend, cb: p.VoidCallback) void {
                p.discard(cb);
            }
        };
    };
}
