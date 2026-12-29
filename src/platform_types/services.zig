//! Zig rewrite under Apache-2.0 of standalone service values in
//! crates/gpui/src/platform.rs at 8033604e6b36262fd4548998ff5d0091d824ff37.
//! Callbacks use explicit contexts. A host adapter owns any external handles
//! it supplies until the callback or the associated guard releases them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

/// Foreground participation policy on macOS.
pub const ActivationPolicy = enum {
    regular,
    accessory,

    pub const default: ActivationPolicy = .regular;
};

/// Unknown covers backends that can detect low power but cannot
/// distinguish the other modes.
pub const PowerMode = enum { unknown, low_power, balanced, high_power };
pub const ThermalState = enum { nominal, fair, serious, critical };

/// Mobile lifecycle. An inactive scene is visible without input. Background
/// scenes can lose GPU resources. A disconnected scene may reconnect.
pub const AppLifecyclePhase = enum { active, inactive, background, foreground, disconnected };

/// A deferred draw retains the pending scene for another frame request.
pub const DrawOutcome = enum { presented, deferred };
pub const TasksIncluded = @import("../profiler.zig").TasksIncluded;

/// Keep a system activity alive until deinit. A guard is move-only. Its
/// release callback and context must be safe on the thread that drops it.
pub const ActivityGuard = struct {
    context: ?*anyopaque = null,
    release: ?*const fn (*anyopaque) void = null,

    /// The callback owns cleanup of the supplied context.
    pub fn init(context: *anyopaque, release: *const fn (*anyopaque) void) ActivityGuard {
        return .{ .context = context, .release = release };
    }

    /// Store a typed capture. The capture moves only on success and is
    /// passed to release by value before the allocation is destroyed.
    pub fn initOwned(allocator: Allocator, capture: anytype, comptime release: fn (@TypeOf(capture)) void) Allocator.Error!ActivityGuard {
        const Box = struct {
            allocator: Allocator,
            value: @TypeOf(capture),

            fn drop(raw: *anyopaque) void {
                const box: *@This() = @ptrCast(@alignCast(raw));
                defer box.allocator.destroy(box);
                release(box.value);
            }
        };
        const context = try allocator.create(Box);
        context.* = .{ .allocator = allocator, .value = capture };
        return init(context, Box.drop);
    }

    /// For platforms without a corresponding activity.
    pub fn noop() ActivityGuard {
        return .{};
    }

    pub fn deinit(self: *ActivityGuard) void {
        const release = self.release orelse return;
        const context = self.context.?;
        self.* = .{};
        release(context);
    }
};

pub const TimerResolutionGuard = ActivityGuard;

/// Backend-neutral AccessKit boundary. The adapter owns the context until
/// deinit. Supply destroy for owned state, or leave it null when borrowing.
/// Each callback may run on the accessibility thread. Tree updates and
/// requests move across this boundary by value.
pub fn A11yCallbacks(comptime TreeUpdate: type, comptime ActionRequest: type) type {
    return struct {
        context: *anyopaque,
        /// The GPUI queue, when provided, lives as long as this capture.
        /// Direct host integrations may supply only the callback interface.
        queue: ?*const @import("../a11y.zig").A11yCallbacks = null,
        activation: *const fn (*anyopaque) ?TreeUpdate,
        action: *const fn (*anyopaque, ActionRequest) void,
        deactivation: *const fn (*anyopaque) void,
        destroy: ?*const fn (*anyopaque) void = null,

        pub fn deinit(self: *@This()) void {
            if (self.destroy) |destroy| {
                self.destroy = null;
                destroy(self.context);
            }
        }
    };
}

pub const RunnableVariant = @import("../scheduler.zig").Runnable;

/// A simulated backend can create a distinct renderer for each window.
pub fn HeadlessRendererFn(comptime Renderer: type) type {
    return *const fn (*anyopaque) anyerror!?Renderer;
}

pub fn HeadlessRendererFactory(comptime Renderer: type) type {
    return struct {
        context: *anyopaque,
        create: HeadlessRendererFn(Renderer),
        destroy: ?*const fn (*anyopaque) void = null,

        /// A successful non-null result transfers ownership to the window.
        pub fn open(self: *const @This()) !?Renderer {
            return self.create(self.context);
        }

        pub fn deinit(self: *@This()) void {
            if (self.destroy) |destroy| {
                self.destroy = null;
                destroy(self.context);
            }
        }
    };
}

/// Submission-order measurements from a headless renderer. Literals can
/// borrow slices. clone returns independently allocated arrays.
pub const GpuStats = struct {
    frame_times: []const std.Io.Duration = &.{},
    vertex_shader_invocations: []const u64 = &.{},
    fragment_shader_invocations: []const u64 = &.{},

    pub fn clone(self: GpuStats, allocator: Allocator) Allocator.Error!GpuStats {
        var result = GpuStats{};
        errdefer result.deinit(allocator);
        result.frame_times = try allocator.dupe(std.Io.Duration, self.frame_times);
        result.vertex_shader_invocations = try allocator.dupe(u64, self.vertex_shader_invocations);
        result.fragment_shader_invocations = try allocator.dupe(u64, self.fragment_shader_invocations);
        return result;
    }

    pub fn deinit(self: *GpuStats, allocator: Allocator) void {
        allocator.free(self.frame_times);
        allocator.free(self.vertex_shader_invocations);
        allocator.free(self.fragment_shader_invocations);
        self.* = .{};
    }
};

pub const GpuStatsUnsupported = error{GpuStatsUnsupported};
pub const gpu_stats_unsupported_message = "this renderer can't measure GPU work";

test "activity and timer guards consume even reentrant releases exactly once" {
    const Capture = struct {
        guard: *ActivityGuard,
        counter: *usize,

        fn drop(self: @This()) void {
            self.counter.* += 1;
            self.guard.deinit();
        }
    };
    var count: usize = 0;
    var guard: TimerResolutionGuard = .noop();
    guard.deinit();
    const capture: Capture = .{ .guard = &guard, .counter = &count };
    try testing.expectError(error.OutOfMemory, ActivityGuard.initOwned(testing.failing_allocator, capture, Capture.drop));
    try testing.expectEqual(0, count);
    guard = try .initOwned(testing.allocator, capture, Capture.drop);
    guard.deinit();
    guard.deinit();
    try testing.expectEqual(1, count);
}

test "accessibility and headless adapters transfer typed values, errors and cleanup" {
    const State = struct {
        value: u32 = 1,
        drops: u32 = 0,

        fn get(raw: *anyopaque) *@This() {
            return @ptrCast(@alignCast(raw));
        }
        fn activate(raw: *anyopaque) ?u32 {
            return get(raw).value;
        }
        fn act(raw: *anyopaque, request: u8) void {
            get(raw).value += request;
        }
        fn deactivate(raw: *anyopaque) void {
            get(raw).value = 0;
        }
        fn destroy(raw: *anyopaque) void {
            get(raw).drops += 1;
        }
        fn create(raw: *anyopaque) !?u32 {
            return switch (get(raw).value) {
                0 => null,
                1 => error.RendererUnavailable,
                else => |n| n,
            };
        }
    };
    var state = State{};
    var callbacks = A11yCallbacks(u32, u8){
        .context = &state,
        .activation = State.activate,
        .action = State.act,
        .deactivation = State.deactivate,
        .destroy = State.destroy,
    };
    var factory = HeadlessRendererFactory(u32){ .context = &state, .create = State.create };
    try testing.expectError(error.RendererUnavailable, factory.open());
    callbacks.action(callbacks.context, 3);
    try testing.expectEqual(4, callbacks.activation(callbacks.context).?);
    try testing.expectEqual(4, (try factory.open()).?);
    callbacks.deactivation(callbacks.context);
    try testing.expect(try factory.open() == null);
    factory.deinit();
    callbacks.deinit();
    callbacks.deinit();
    try testing.expectEqual(1, state.drops);
}

fn exerciseStats(a: Allocator) !void {
    const stats: GpuStats = .{
        .frame_times = &.{ .fromMicroseconds(500), .fromMicroseconds(750) },
        .vertex_shader_invocations = &.{ 10, 40 },
        .fragment_shader_invocations = &.{ 100, 400 },
    };
    var copy = try stats.clone(a);
    defer copy.deinit(a);
    try testing.expectEqual(750, copy.frame_times[1].toMicroseconds());
    try testing.expectEqual(10, copy.vertex_shader_invocations[0]);
    try testing.expectEqual(400, copy.fragment_shader_invocations[1]);
}

test "GPU statistics retain submission order and release partial copies" {
    try testing.checkAllAllocationFailures(testing.allocator, exerciseStats, .{});
}
