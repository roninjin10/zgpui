//! Portable GPUI platform interfaces, ported from crates/gpui/src/platform.rs
//! and platform/headless.rs at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Implement the methods listed by each adapter's Methods declaration on a
//! native backend. Required signatures omit the receiver. Optional signatures
//! have a leading '?'. A backend can use a value or pointer receiver and a
//! narrower error set. init borrows a stable backend, initOwned moves it on
//! success, clone retains the same backend and deinit releases one handle.
//!
//! Platform, window and display handles and callback slots are main-thread
//! values. Registration transfers a callback even when a hook is unsupported.
//! Callbacks borrow their arguments during invocation. A backend retaining
//! slices, request options or menu values must copy them. Returned slices,
//! display handles, keyboard, gesture, text and atlas adapters are borrowed.
//! openWindow, foregroundExecutor, backgroundExecutor, gpuSpecs, frameWaker,
//! tasks, path results, clipboard reads and taken input handlers return owners.
const std = @import("std");
const Allocator = std.mem.Allocator;
const t = @import("platform_types.zig");
const geo = @import("geometry.zig");
const events = @import("interactive.zig");
const keys = @import("keystroke.zig");
const a11y = @import("a11y.zig");
const binding = @import("platform/binding.zig");
const executor = @import("executor.zig");
const clipboard = @import("clipboard.zig");
const TypeId = @import("entity.zig").TypeId;
const SharedString = @import("shared_string.zig").SharedString;
const Action = @import("action.zig").Action;

pub const types = t;
pub const Point = geo.Point(geo.Pixels);
pub const Bounds = geo.Bounds(geo.Pixels);
pub const Size = geo.Size(geo.Pixels);
pub const DeviceSize = geo.Size(geo.DevicePixels);
pub const Scene = @import("scene.zig").Scene;
pub const NativeViewId = @import("scene.zig").NativeViewId;
pub const PlatformAtlas = @import("atlas.zig").PlatformAtlas;
pub const BgraImage = @import("assets.zig").BgraImage;
pub const PlatformTextSystem = @import("text_system.zig").PlatformTextSystem;
pub const PlatformGestures = @import("gestures.zig").PlatformGestures;
pub const WindowControlArea = @import("window_pointer.zig").WindowControlArea;
pub const DispatchEventResult = @import("window_keyboard.zig").DispatchEventResult;
pub const A11yCallbacks = t.A11yCallbacks(a11y.TreeUpdate, a11y.ActionRequest);
pub const ClipboardTask = executor.Task(clipboard.ClipboardReadResult);
pub const PromptTask = executor.Task(usize);
pub const ResultTask = executor.Task(anyerror!void);
pub const AtomicWriteTask = executor.Task(anyerror!bool);
pub const PathsTask = executor.Task(Outcome(?Paths));
pub const NewPathTask = executor.Task(Outcome(?Path));
pub const CredentialsTask = executor.Task(Outcome(?Credentials));
pub const ActivityTask = executor.Task(Outcome(t.ActivityGuard));
pub const JumpListTask = executor.Task(JumpList);

pub const Callback = @import("platform/callback.zig").Callback;
pub const Slot = @import("platform/callback.zig").Slot;
pub const VoidCallback = Callback(fn () void);
pub const BoolCallback = Callback(fn (bool) void);
pub const PredicateCallback = Callback(fn () bool);
pub const FrameCallback = Callback(fn (t.RequestFrameOptions) void);
pub const FrameWaker = Callback(fn () anyerror!void);
pub const InputCallback = Callback(fn (*const events.PlatformInput) DispatchEventResult);
pub const VisibilityCallback = Callback(fn (t.WindowVisibility) void);
pub const ResizeCallback = Callback(fn (Size, f32) void);
pub const ControlCallback = Callback(fn (Point) ?WindowControlArea);
pub const HitTestNativeViewCallback = Callback(fn (Point) ?NativeViewId);
pub const NativeViewCallback = Callback(fn (NativeViewId) void);
pub const NativeKeyCallback = Callback(fn (events.KeyDownEvent) bool);
pub const InsetsCallback = Callback(fn (t.WindowInsets) void);
pub const OpenUrlsCallback = Callback(fn ([]const []const u8) void);
pub const LifecycleCallback = Callback(fn (t.AppLifecyclePhase) void);
pub const MenuActionCallback = Callback(fn (*const Action) void);
pub const ValidateMenuCallback = Callback(fn (Allocator, *const Action) Allocator.Error!?t.MenuCommandState);
pub const NotificationCallback = Callback(fn (t.SystemNotificationResponse) void);

pub const PlatformWindowFor = @import("platform/window.zig").PlatformWindowFor;
pub const PlatformWindow = PlatformWindowFor(AnyInputHandler);
pub const PlatformFor = @import("platform/platform.zig").PlatformFor;
pub const Platform = PlatformFor(AnyInputHandler);
pub const HeadlessWindowsFor = @import("platform/headless.zig").HeadlessWindowsFor;
pub const HeadlessWindows = HeadlessWindowsFor(AnyInputHandler);
pub const VisualTestPlatformFor = @import("platform/visual.zig").VisualTestPlatformFor;
pub const VisualTestPlatform = VisualTestPlatformFor(AnyInputHandler);

/// Drop an unhandled callback or moved value exactly as a native no-op does.
pub fn discard(value: anytype) void {
    var owned = value;
    owned.deinit();
}

/// Default type-erased owner for an application's concrete PlatformInputHandler.
/// The native adapter can retrieve that handler using its known application
/// type. PlatformFor and PlatformWindowFor permit storing the handler inline.
pub const AnyInputHandler = struct {
    context: *anyopaque,
    allocator: Allocator,
    type_id: TypeId,
    destroy: *const fn (Allocator, *anyopaque) void,

    pub fn init(allocator: Allocator, value: anytype) Allocator.Error!AnyInputHandler {
        const T = @TypeOf(value);
        const ptr = try allocator.create(T);
        ptr.* = value;
        return fromBox(allocator, ptr);
    }

    /// Takes ownership of storage allocated by allocator.create. A native
    /// service can change the vtable while keeping the handler address stable.
    pub fn fromBox(allocator: Allocator, ptr: anytype) AnyInputHandler {
        const T = @TypeOf(ptr.*);
        return .{
            .allocator = allocator,
            .context = ptr,
            .type_id = .of(T),
            .destroy = struct {
                fn drop(a: Allocator, p: *anyopaque) void {
                    const object: *T = @ptrCast(@alignCast(p));
                    binding.drop(a, object);
                    a.destroy(object);
                }
            }.drop,
        };
    }

    pub fn get(self: AnyInputHandler, comptime T: type) ?*T {
        if (!self.type_id.is(T)) return null;
        return @ptrCast(@alignCast(self.context));
    }

    pub fn deinit(self: *AnyInputHandler) void {
        self.destroy(self.allocator, self.context);
        self.* = undefined;
    }
};

pub const GpuSpecs = struct {
    allocator: Allocator,
    is_software_emulated: bool = false,
    device_name: []const u8,
    /// Borrowed backend identifier. Device name and driver info are owned.
    driver_name: []const u8 = "Metal",
    driver_info: []const u8,

    pub fn deinit(self: *GpuSpecs) void {
        self.allocator.free(self.device_name);
        self.allocator.free(self.driver_info);
        self.* = undefined;
    }
};

pub const SystemWindowTab = struct {
    id: t.WindowId,
    title: SharedString,
    handle: t.WindowId,
    last_active_at: std.Io.Timestamp,

    pub fn init(a: Allocator, id: t.WindowId, title: []const u8, handle: t.WindowId, last_active_at: std.Io.Timestamp) !SystemWindowTab {
        return .{ .id = id, .title = try .init(a, title), .handle = handle, .last_active_at = last_active_at };
    }

    /// Move a title and use the clock shared by the application's executor.
    pub fn new(title: SharedString, handle: t.WindowId, clock: anytype) SystemWindowTab {
        return .{ .id = handle, .title = title, .handle = handle, .last_active_at = clock.now() };
    }

    pub fn clone(self: SystemWindowTab) SystemWindowTab {
        var copy = self;
        copy.title = self.title.clone();
        return copy;
    }

    pub fn deinit(self: *SystemWindowTab) void {
        self.title.deinit();
        self.* = undefined;
    }
};

/// Error results containing owners need a destructor when a task is cancelled
/// after producing a value. take transfers that value to the caller.
pub fn Outcome(comptime T: type) type {
    return union(enum) {
        success: T,
        failure: anyerror,
        const Self = @This();

        pub fn take(self: *Self) anyerror!T {
            defer self.* = .{ .failure = error.AlreadyTaken };
            return switch (self.*) {
                .success => |value| value,
                .failure => |err| err,
            };
        }

        pub fn deinit(self: *Self) void {
            if (self.* == .success) {
                if (@typeInfo(T) == .optional) {
                    if (self.success) |*v| v.deinit();
                } else self.success.deinit();
            }
            self.* = .{ .failure = error.AlreadyTaken };
        }
    };
}

/// Paths are arbitrary platform bytes. No UTF-8 validation is imposed.
pub const Path = struct {
    pub const Input = []const u8;
    allocator: Allocator,
    bytes: []const u8,

    pub fn init(a: Allocator, bytes: []const u8) !Path {
        return .{ .allocator = a, .bytes = try a.dupe(u8, bytes) };
    }

    pub fn deinit(self: *Path) void {
        self.allocator.free(self.bytes);
        self.* = undefined;
    }
};

fn OwnedList(comptime T: type) type {
    return struct {
        allocator: Allocator,
        items: []T,
        const Self = @This();
        pub const Input = []const T.Input;

        /// Deep-copy platform path bytes before returning an asynchronous
        /// result. A partially copied directory selection is never exposed.
        pub fn init(a: Allocator, input: Input) Allocator.Error!Self {
            const items = try a.alloc(T, input.len);
            errdefer a.free(items);
            var used: usize = 0;
            errdefer for (items[0..used]) |*item| item.deinit();
            for (input, items) |source, *item| {
                item.* = try T.init(a, source);
                used += 1;
            }
            return .{ .allocator = a, .items = items };
        }

        pub fn deinit(self: *Self) void {
            for (self.items) |*item| item.deinit();
            self.allocator.free(self.items);
            self.* = undefined;
        }
    };
}

pub const Paths = OwnedList(Path);
pub const JumpList = OwnedList(Paths);
pub const Credentials = struct {
    allocator: Allocator,
    username: []const u8,
    password: []u8,

    pub fn init(a: Allocator, username: []const u8, password: []const u8) Allocator.Error!Credentials {
        const name = try a.dupe(u8, username);
        errdefer a.free(name);
        return .{ .allocator = a, .username = name, .password = try a.dupe(u8, password) };
    }

    pub fn deinit(self: *Credentials) void {
        std.crypto.secureZero(u8, self.password);
        self.allocator.free(self.username);
        self.allocator.free(self.password);
        self.* = undefined;
    }
};
pub const PlatformDisplay = struct {
    const Self = @This();

    pub const Methods = struct {
        id: fn () t.DisplayId,
        uuid: fn () anyerror![16]u8,
        bounds: fn () Bounds,
        refreshInterval: fn () ?std.Io.Duration,
        visibleBounds: ?fn () Bounds,
        defaultBounds: ?fn () Bounds,
    };
    impl: binding.Binding(Methods),

    /// Borrow a native backend that outlives all uses of this handle.
    pub fn init(ptr: anytype) Self {
        return .{ .impl = .init(ptr) };
    }

    /// Move the backend on success. Its deinit runs after the final release.
    pub fn initOwned(a: Allocator, backend: anytype) !Self {
        return .{ .impl = try .initOwned(a, backend) };
    }
    pub fn clone(self: Self) Self {
        return .{ .impl = self.impl.clone() };
    }
    pub fn deinit(self: *Self) void {
        self.impl.deinit();
    }

    pub fn id(self: Self) t.DisplayId {
        return self.impl.call("id", .{});
    }

    pub fn uuid(self: Self) anyerror![16]u8 {
        return self.impl.call("uuid", .{});
    }

    pub fn bounds(self: Self) Bounds {
        return self.impl.call("bounds", .{});
    }

    pub fn refreshInterval(self: Self) ?std.Io.Duration {
        return self.impl.call("refreshInterval", .{});
    }

    pub fn visibleBounds(self: Self) Bounds {
        if (self.impl.has("visibleBounds")) return self.impl.call("visibleBounds", .{});
        return self.bounds();
    }

    pub fn defaultBounds(self: Self) Bounds {
        if (self.impl.has("defaultBounds")) return self.impl.call("defaultBounds", .{});
        const frame = self.bounds();
        return .centeredAt(frame.center(), t.DEFAULT_WINDOW_SIZE.min(frame.size));
    }

    pub fn snapshot(self: Self) t.DisplayInfo {
        const frame = self.bounds();
        return .{
            .id = self.id(),
            .uuid = self.uuid() catch null,
            .bounds = frame,
            .refresh_interval = self.refreshInterval(),
            .visible_bounds = if (self.impl.has("visibleBounds")) self.visibleBounds() else null,
            .default_bounds = if (self.impl.has("defaultBounds")) self.defaultBounds() else null,
        };
    }
};
pub const PlatformHeadlessRenderer = struct {
    const Self = @This();

    pub const Methods = struct {
        renderSceneToImage: fn (*const Scene, DeviceSize) anyerror!BgraImage,
        renderScene: fn (*const Scene, DeviceSize) anyerror!void,
        spriteAtlas: fn () PlatformAtlas,
        takeGpuStats: ?fn () anyerror!t.GpuStats,
    };
    impl: binding.Binding(Methods),

    /// Borrow a native backend that outlives all uses of this handle.
    pub fn init(ptr: anytype) Self {
        return .{ .impl = .init(ptr) };
    }

    /// Move the backend on success. Its deinit runs after the final release.
    pub fn initOwned(a: Allocator, backend: anytype) !Self {
        return .{ .impl = try .initOwned(a, backend) };
    }
    pub fn clone(self: Self) Self {
        return .{ .impl = self.impl.clone() };
    }
    pub fn deinit(self: *Self) void {
        self.impl.deinit();
    }

    pub fn renderSceneToImage(self: Self, scene: *const Scene, size: DeviceSize) anyerror!BgraImage {
        return self.impl.call("renderSceneToImage", .{ scene, size });
    }

    pub fn renderScene(self: Self, scene: *const Scene, size: DeviceSize) anyerror!void {
        return self.impl.call("renderScene", .{ scene, size });
    }

    pub fn spriteAtlas(self: Self) PlatformAtlas {
        return self.impl.call("spriteAtlas", .{});
    }

    pub fn takeGpuStats(self: Self) anyerror!t.GpuStats {
        if (self.impl.has("takeGpuStats")) return self.impl.call("takeGpuStats", .{});
        return error.GpuStatsUnsupported;
    }
};

pub const NativeWindowHandle = @import("platform/window.zig").NativeWindowHandle;
pub const NativeDisplayHandle = @import("platform/window.zig").NativeDisplayHandle;
test "platform.contract public headers" {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(Platform);
    std.testing.refAllDecls(PlatformWindow);
    std.testing.refAllDecls(PlatformDisplay);
    std.testing.refAllDecls(PlatformHeadlessRenderer);
    std.testing.refAllDecls(HeadlessWindows);
}

test {
    _ = @import("platform/tests.zig");
}
