//! Normalized time, deadlines and curves. Zig rewrite under Apache-2.0 of
//! crates/gpui/src/elements/animation.rs at 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const curves = @import("../easing.zig");
const transformation = @import("../transformation.zig");
const common = @import("../element/common.zig");
const time = @import("time.zig");
const Duration = std.Io.Duration;
const Instant = std.Io.Timestamp;
const Allocator = std.mem.Allocator;

/// The absolute deadline uses the same monotonic clock as the animation.
pub const NextFrame = union(enum) { done, immediate, at: Instant };
pub const Frame = struct { delta: f32, next: NextFrame };
pub const Options = struct {
    synced_animation_epoch: Instant = .zero,
    reduce_motion: bool = false,
};

fn evaluate(curve: anytype, delta: f32) f32 {
    if (@TypeOf(curve) == transformation.Easing) return curve.apply(delta);
    return curves.sample(curve, delta);
}

/// Small copyable curves are stored by value. Pointers borrow a curve.
/// Use Animation.withOwnedEasing for shared, destructible captures.
pub const Easing = union(enum) {
    function: curves.EasingFn,
    inline_curve: Inline,
    retained: *Shared,

    const Inline = struct {
        bytes: [32]u8 align(16) = undefined,
        call: *const fn (*const Inline, f32) f32,
    };
    const Shared = struct {
        refs: usize = 1,
        sample_fn: *const fn (*const Shared, f32) f32,
        destroy: *const fn (*Shared) void,
    };

    fn init(curve: anytype) Easing {
        const T = @TypeOf(curve);
        if (T == Easing) return curve;
        if (@typeInfo(T) == .@"fn" or T == curves.EasingFn) return .{ .function = curve };
        if (@sizeOf(T) > 32 or @alignOf(T) > 16 or std.meta.hasFn(T, "deinit"))
            @compileError("pass a borrowed curve pointer or use withOwnedEasing");
        const Adapter = struct {
            fn call(data: *const Inline, delta: f32) f32 {
                const value: *const T = @ptrCast(&data.bytes);
                return evaluate(value.*, delta);
            }
        };
        var data: Inline = .{ .call = Adapter.call };
        const ptr: *T = @ptrCast(&data.bytes);
        ptr.* = curve;
        return .{ .inline_curve = data };
    }

    fn owned(a: Allocator, curve: anytype) !Easing {
        const T = @TypeOf(curve);
        const Box = struct {
            header: Shared = .{ .sample_fn = call, .destroy = destroy },
            allocator: Allocator,
            value: T,

            fn call(header: *const Shared, delta: f32) f32 {
                const self: *const @This() = @alignCast(@fieldParentPtr("header", header));
                return evaluate(&self.value, delta);
            }
            fn destroy(header: *Shared) void {
                const self: *@This() = @alignCast(@fieldParentPtr("header", header));
                const allocator = self.allocator;
                common.drop(allocator, &self.value);
                allocator.destroy(self);
            }
        };
        const box = try a.create(Box);
        box.* = .{ .allocator = a, .value = curve };
        return .{ .retained = &box.header };
    }

    pub fn sample(self: *const Easing, delta: f32) f32 {
        return switch (self.*) {
            .function => |f| f(delta),
            .inline_curve => |*data| data.call(data, delta),
            .retained => |box| box.sample_fn(box, delta),
        };
    }

    fn release(self: Easing) void {
        if (self == .retained) {
            const box = self.retained;
            box.refs -= 1;
            if (box.refs == 0) box.destroy(box);
        }
    }
};

/// A duration-based animation. Builders consume self. Copies of animations
/// with owned curves require clone() and a matching deinit().
pub const Animation = struct {
    duration: Duration,
    oneshot: bool = true,
    synced: bool = false,
    easing: Easing = .{ .function = curves.linear },
    max_fps: ?f32 = null,
    steps: ?usize = null,

    pub fn init(duration: Duration) Animation {
        return .{ .duration = duration };
    }

    pub fn clone(self: Animation) Animation {
        if (self.easing == .retained) self.easing.retained.refs += 1;
        return self;
    }

    pub fn deinit(self: *Animation) void {
        self.easing.release();
        self.* = undefined;
    }

    pub fn repeat(self: Animation) Animation {
        var result = self;
        result.oneshot = false;
        return result;
    }

    /// Lock the phase to a single origin across all windows of this App.
    pub fn repeatSynced(self: Animation) Animation {
        var result = self.repeat();
        result.synced = true;
        return result;
    }

    /// Accepts an easing function, a sample(delta) curve or a transformation Easing.
    /// The animated value may exceed the normalized interval.
    pub fn withEasing(self: Animation, curve: anytype) Animation {
        var result = self;
        result.easing.release();
        result.easing = .init(curve);
        return result;
    }

    /// Takes ownership of self and the capture only on success.
    pub fn withOwnedEasing(self: Animation, a: Allocator, curve: anytype) !Animation {
        const retained = try Easing.owned(a, curve);
        return self.withEasing(retained);
    }

    /// Nonpositive and nonfinite limits have no effect when sampled.
    pub fn withMaxFps(self: Animation, fps: f32) Animation {
        var result = self;
        result.max_fps = fps;
        return result;
    }

    /// Zero disables quantization. A nonzero count overrides max_fps.
    pub fn withSteps(self: Animation, count: usize) Animation {
        var result = self;
        result.steps = if (count == 0) null else count;
        return result;
    }

    /// Returns raw normalized time. Easing runs once, after quantization,
    /// including when motion is reduced or the duration is zero.
    pub fn frame(self: *const Animation, start: Instant, now: Instant, options: Options) Frame {
        const duration = self.duration.nanoseconds;
        if (options.reduce_motion or duration <= 0)
            return .{ .delta = if (self.oneshot) 1 else 0, .next = .done };

        var elapsed = time.since(now, if (self.synced) options.synced_animation_epoch else start);
        if (self.synced) elapsed.nanoseconds = @mod(elapsed.nanoseconds, duration);

        if (self.steps) |steps| if (steps != 0) {
            if (self.oneshot and elapsed.nanoseconds >= duration) return .{ .delta = 1, .next = .done };
            // Reduce full cycles before multiplying. At most 95 + 64 bits are
            // needed even for Duration.max and maxInt(usize) steps.
            const d: u160 = @intCast(duration);
            const phase: u160 = @intCast(@mod(elapsed.nanoseconds, duration));
            const step = phase * steps / d;
            const boundary = ((step + 1) * d + (steps - 1)) / steps;
            const delay: i96 = @intCast(boundary - phase);
            return .{
                .delta = @as(f32, @floatFromInt(@as(usize, @intCast(step)))) / @as(f32, @floatFromInt(steps)),
                .next = .{ .at = .fromNanoseconds(now.nanoseconds +| delay) },
            };
        };

        var delta = time.seconds(elapsed) / time.seconds(self.duration);
        // The continuous form presents 1.0 at exactly one duration and
        // completes (or wraps) only after crossing it.
        if (delta > 1.0) {
            if (self.oneshot) return .{ .delta = 1, .next = .done };
            delta = @rem(delta, 1.0);
        }
        if (self.max_fps) |fps| if (std.math.isFinite(fps) and fps > 0) {
            const delay = time.fromSeconds(1.0 / fps);
            return .{ .delta = delta, .next = .{ .at = .fromNanoseconds(now.nanoseconds +| delay.nanoseconds) } };
        };
        return .{ .delta = delta, .next = .immediate };
    }
};
