//! Zig rewrite under Apache-2.0 of the dedicated thread policies in
//! zed-industries/gpui crates/gpui_platform_apple/src/dispatcher.rs
//! at 8033604e6b36262fd4548998ff5d0091d824ff37.

const std = @import("std");
const s = @import("../scheduler.zig");
const c = std.c;
const t = std.testing;

/// pthread_setname_np only names the calling thread. Take an inline copy
/// before spawn, retaining whole UTF-8 code points within Darwin's limit.
pub const Name = struct {
    bytes: [std.Thread.max_name_len:0]u8 = @splat(0),

    pub fn init(name: []const u8) !Name {
        if (std.mem.indexOfScalar(u8, name, 0) != null) return error.InvalidThreadName;
        if (!std.unicode.utf8ValidateSlice(name)) return error.InvalidUtf8;
        var result: Name = .{};
        var len = @min(name.len, result.bytes.len);
        while (len > 0 and len < name.len and name[len] & 0xc0 == 0x80) len -= 1;
        @memcpy(result.bytes[0..len], name[0..len]);
        return result;
    }

    pub fn apply(self: *const Name) void {
        _ = c.pthread_setname_np(&self.bytes);
    }
};

/// Apply only to a fresh dedicated thread. A failed policy is diagnostic,
/// never a reason to abandon the thread body after accepting ownership.
pub fn configure(priority: s.ThreadPriority) void {
    switch (priority) {
        .normal => {},
        .user_interactive => _ = c.pthread_set_qos_class_self_np(.USER_INTERACTIVE, 0),
        .utility => _ = c.pthread_set_qos_class_self_np(.UTILITY, 0),
        .high => setAudioPriority(Darwin{ .thread = pthread_mach_thread_np(c.pthread_self()) }) catch |err| {
            std.log.warn("Apple audio thread priority failed ({s})", .{@errorName(err)});
        },
    }
}

// mach/thread_policy.h. The kernel counts integer_t words, including the
// boolean fields. pthread_mach_thread_np borrows the pthread's send right.
const Flavor = enum(c_int) { extended = 1, time_constraint = 2, precedence = 3 };
const Extended = extern struct { timeshare: c_int = 0 };
const Precedence = extern struct { importance: c_int = 63 };
const TimeConstraint = extern struct {
    period: u32,
    computation: u32,
    constraint: u32,
    preemptible: c_int = 0,
};

extern "c" fn pthread_mach_thread_np(thread: c.pthread_t) c.mach_port_t;
extern "c" fn thread_policy_set(thread: c.mach_port_t, flavor: Flavor, policy: *const anyopaque, count: u32) c.kern_return_t;

const Darwin = struct {
    thread: c.mach_port_t,

    fn set(self: Darwin, flavor: Flavor, policy: anytype) bool {
        const count = @sizeOf(@TypeOf(policy)) / @sizeOf(c_int);
        return thread_policy_set(self.thread, flavor, &policy, count) == 0;
    }

    fn timebase(_: Darwin) !c.mach_timebase_info_data {
        var info: c.mach_timebase_info_data = undefined;
        if (c.mach_timebase_info(&info) != 0) return error.TimebaseUnavailable;
        return info;
    }
};

fn constraints(info: c.mach_timebase_info_data) !TimeConstraint {
    if (info.numer == 0 or info.denom == 0) return error.InvalidTimebase;
    // Preserve the f32 arithmetic and truncation of the original policy.
    // 2.9 ms is approximately 128 frames at 44.1 kHz.
    const quantum: f32 = 2.9;
    const guaranteed: f32 = 0.75 * quantum;
    const maximum: f32 = 0.85 * quantum;
    const ticks_per_ms = (@as(f32, @floatFromInt(info.denom)) / @as(f32, @floatFromInt(info.numer))) * 1_000_000;
    if (quantum * ticks_per_ms >= 0x1p32) return error.InvalidTimebase;
    return .{
        .period = @intFromFloat(quantum * ticks_per_ms),
        .computation = @intFromFloat(guaranteed * ticks_per_ms),
        .constraint = @intFromFloat(maximum * ticks_per_ms),
    };
}

fn setAudioPriority(kernel: anytype) !void {
    if (!kernel.set(.extended, Extended{})) return error.ThreadExtendedPolicyFailed;
    if (!kernel.set(.precedence, Precedence{})) return error.ThreadPrecedencePolicyFailed;
    const policy = try constraints(try kernel.timebase());
    if (!kernel.set(.time_constraint, policy)) return error.ThreadTimeConstraintPolicyFailed;
}

test "audio thread policies use Mach ticks, fixed precedence and short circuit at each denied operation" {
    const Kernel = struct {
        calls: usize = 0,
        fail: usize,
        fn set(self: *@This(), flavor: Flavor, policy: anytype) bool {
            self.calls += 1;
            switch (@TypeOf(policy)) {
                Extended => std.debug.assert(self.calls == 1 and flavor == .extended and policy.timeshare == 0),
                Precedence => std.debug.assert(self.calls == 2 and flavor == .precedence and policy.importance == 63),
                TimeConstraint => {
                    std.debug.assert(self.calls == 4 and flavor == .time_constraint);
                    std.debug.assert(policy.period == 69_600 and policy.computation == 52_200);
                    std.debug.assert(policy.constraint == 59_160 and policy.preemptible == 0);
                },
                else => unreachable,
            }
            return self.fail != self.calls;
        }
        fn timebase(self: *@This()) !c.mach_timebase_info_data {
            self.calls += 1;
            if (self.fail == self.calls) return error.TimebaseUnavailable;
            return .{ .numer = 125, .denom = 3 };
        }
    };
    for ([_]anyerror{ error.ThreadExtendedPolicyFailed, error.ThreadPrecedencePolicyFailed, error.TimebaseUnavailable, error.ThreadTimeConstraintPolicyFailed }, 1..) |err, i| {
        var kernel: Kernel = .{ .fail = i };
        try t.expectError(err, setAudioPriority(&kernel));
        try t.expectEqual(i, kernel.calls);
    }
    var success: Kernel = .{ .fail = 0 };
    try setAudioPriority(&success);
    try t.expectEqual(4, success.calls);
    try t.expectEqual(2_900_000, (try constraints(.{ .numer = 1, .denom = 1 })).period);
    try t.expectError(error.InvalidTimebase, constraints(.{ .numer = 0, .denom = 1 }));
    try t.expectError(error.InvalidTimebase, constraints(.{ .numer = 1, .denom = 0 }));
    try t.expectError(error.InvalidTimebase, constraints(.{ .numer = 1, .denom = std.math.maxInt(u32) }));
}

test "thread names are owned, terminated and truncated on character boundaries" {
    const prefix: [std.Thread.max_name_len - 1]u8 = @splat('a');
    const name = try Name.init(&prefix ++ "🦎");
    try t.expectEqualStrings(&prefix, std.mem.sliceTo(&name.bytes, 0));
    try t.expectError(error.InvalidThreadName, Name.init("a\x00b"));
    try t.expectError(error.InvalidUtf8, Name.init("\xff"));
}

test "a new audio pthread receives the native Mach time constraint" {
    const Readback = struct {
        result: anyerror!TimeConstraint = error.NotStarted,
        expected: TimeConstraint = undefined,

        extern "c" fn thread_policy_get(thread: c.mach_port_t, flavor: Flavor, policy: *anyopaque, count: *u32, get_default: *c_int) c.kern_return_t;

        fn read(self: *@This()) !TimeConstraint {
            const kernel: Darwin = .{ .thread = pthread_mach_thread_np(c.pthread_self()) };
            self.expected = try constraints(try kernel.timebase());
            try setAudioPriority(kernel);
            var policy: TimeConstraint = undefined;
            var count: u32 = @sizeOf(TimeConstraint) / @sizeOf(c_int);
            var get_default: c_int = 0;
            if (thread_policy_get(kernel.thread, .time_constraint, &policy, &count, &get_default) != 0)
                return error.ReadTimeConstraintFailed;
            if (get_default != 0 or count != 4) return error.MissingTimeConstraint;
            return policy;
        }
        fn run(self: *@This()) void {
            self.result = self.read();
        }
    };
    var info: Readback = .{};
    (try std.Thread.spawn(.{}, Readback.run, .{&info})).join();
    const actual = try info.result;
    try t.expectEqual(info.expected.period, actual.period);
    try t.expectEqual(info.expected.computation, actual.computation);
    try t.expectEqual(info.expected.constraint, actual.constraint);
}
