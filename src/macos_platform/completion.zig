//! Native completion handlers for the Zig rewrite of
//! crates/gpui_platform_macos/src/platform.rs (Apache-2.0).
const std = @import("std");
const Allocator = std.mem.Allocator;
const scheduler = @import("../scheduler.zig");
const dropValue = @import("../scheduler/core.zig").dropValue;
const executor = @import("../executor.zig");
const n = @import("native.zig");
const Id = n.Id;

/// A single owned result crosses from a Cocoa callback (possibly on a
/// worker thread) to the foreground executor. Timer provides the synchronized
/// waker handoff. Cancelling the receiver never frees an in-flight producer.
pub fn Reply(comptime T: type) type {
    return struct {
        const Self = @This();
        allocator: Allocator,
        owners: std.atomic.Value(usize) = .init(2),
        producers: std.atomic.Value(usize) = .init(1),
        claimed: std.atomic.Value(bool) = .init(false),
        signal: scheduler.Timer.Sender,
        result: ?T = null,

        pub const Pair = struct { sender: *Self, task: executor.Task(T) };

        pub fn init(a: Allocator, io: std.Io, foreground: executor.ForegroundExecutor) !Pair {
            const state = try a.create(Self);
            errdefer a.destroy(state);
            var pair = try scheduler.Timer.init(a, io);
            errdefer {
                pair.sender.deinit();
                pair.timer.deinit();
            }
            state.* = .{ .allocator = a, .signal = pair.sender };
            const task = try foreground.spawn(Receiver{ .state = state, .timer = pair.timer });
            return .{ .sender = state, .task = task };
        }

        pub fn retain(self: *Self) void {
            _ = self.producers.fetchAdd(1, .monotonic);
        }

        /// Drop one producer. If AppKit discarded a block without calling it
        /// the receiver observes a failed poll, never a permanently hung task.
        pub fn release(self: *Self) void {
            if (self.producers.fetchSub(1, .acq_rel) != 1) return;
            if (!self.claimed.load(.acquire)) self.signal.deinit();
            self.drop();
        }

        pub fn complete(self: *Self, result: T) void {
            if (self.claimed.swap(true, .acq_rel)) {
                var duplicate = result;
                dropValue(&duplicate);
                return;
            }
            self.result = result;
            self.signal.signal();
        }

        fn drop(self: *Self) void {
            if (self.owners.fetchSub(1, .acq_rel) != 1) return;
            dropValue(&self.result);
            self.allocator.destroy(self);
        }

        const Receiver = struct {
            pub const Output = T;
            state: *Self,
            timer: scheduler.Timer,
            pub fn poll(self: *Receiver, waker: scheduler.Waker) scheduler.Poll(T) {
                switch (self.timer.poll(waker)) {
                    .pending => return .pending,
                    .ready => {},
                    else => unreachable,
                }
                const result = self.state.result orelse return .{ .failed = error.MissingNativeCompletion };
                self.state.result = null;
                return .{ .ready = result };
            }
            pub fn deinit(self: *Receiver) void {
                self.timer.deinit();
                self.state.drop();
            }
        };
    };
}

extern const _NSConcreteStackBlock: [32]?Id;
pub const Kind = enum { panel, registration, capture, image };

/// Fixed ABI for the three completion signatures used here. A stack block
/// borrows both references. _Block_copy acquires them exactly once for the
/// heap copy shared by AppKit's subsequent retains.
pub fn Block(comptime State: type, comptime kind: Kind, comptime callback: anytype) type {
    return extern struct {
        const Self = @This();
        const Invoke = switch (kind) {
            .panel => fn (*const Self, isize) callconv(.c) void,
            .registration => fn (*const Self, ?Id) callconv(.c) void,
            .capture, .image => fn (*const Self, ?Id, ?Id) callconv(.c) void,
        };
        isa: *const anyopaque = &_NSConcreteStackBlock,
        flags: u32 = (1 << 25) | (1 << 30),
        reserved: u32 = 0,
        invoke: *const Invoke = switch (kind) {
            .panel => panel,
            .registration => registered,
            .capture, .image => captured,
        },
        descriptor: *const Descriptor = &descriptor_value,
        state: *State,
        object: ?Id = null,

        const Descriptor = extern struct {
            reserved: usize = 0,
            size: usize = @sizeOf(Self),
            copy_fn: *const fn (*Self, *const Self) callconv(.c) void = copy,
            dispose_fn: *const fn (*const Self) callconv(.c) void = dispose,
            signature: [*:0]const u8 = switch (kind) {
                .panel => "v16@?0q8",
                .registration => "v16@?0@8",
                .capture => "v24@?0@8@16",
                .image => "v24@?0^{CGImage=}8@16",
            },
        };
        const descriptor_value = Descriptor{};
        fn copy(_: *Self, src: *const Self) callconv(.c) void {
            src.state.retain();
            if (src.object) |obj| _ = n.objc.retain(obj);
        }
        fn dispose(self: *const Self) callconv(.c) void {
            if (self.object) |obj| n.objc.release(obj);
            self.state.release();
        }
        fn panel(self: *const Self, response: isize) callconv(.c) void {
            callback(self.state, self.object.?, response);
        }
        fn registered(self: *const Self, err: ?Id) callconv(.c) void {
            callback(self.state, err);
        }
        fn captured(self: *const Self, result: ?Id, err: ?Id) callconv(.c) void {
            callback(self.state, result, err);
        }
    };
}

const testing = std.testing;
extern fn _Block_copy(block: *const anyopaque) *anyopaque;
extern fn _Block_release(block: *const anyopaque) void;

test "copied Cocoa block owns sender and panel, completes once after caller release" {
    var rt = try scheduler.TestRuntime.init(testing.allocator, testing.io, .{});
    defer rt.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(rt.scheduler().foreground());
    defer fg.deinit();
    const R = Reply(isize);
    const B = Block(R, .panel, struct {
        fn done(r: *R, obj: Id, response: isize) void {
            r.complete(n.send(isize, obj, "integerValue", .{}) + response);
        }
    }.done);
    var pair = try R.init(testing.allocator, testing.io, fg);
    defer pair.task.deinit();
    try rt.scheduler().run();
    const pool = n.Pool.init();
    const block = B{ .state = pair.sender, .object = n.send(Id, n.class("NSNumber"), "numberWithInteger:", .{@as(isize, 40)}) };
    const copy: *const B = @ptrCast(@alignCast(_Block_copy(&block)));
    pool.deinit();
    pair.sender.release();
    copy.invoke(copy, 2);
    copy.invoke(copy, 3);
    _Block_release(copy);
    try rt.scheduler().run();
    try testing.expectEqual(42, pair.task.poll(.noop).ready);
}

test "dropped receivers and missing native completions do not leak owned results or wakers" {
    const Owned = struct {
        value: *u8,
        pub fn deinit(self: *@This()) void {
            testing.allocator.destroy(self.value);
        }
    };
    var rt = try scheduler.TestRuntime.init(testing.allocator, testing.io, .{});
    defer rt.deinit();
    const fg = executor.ForegroundExecutor.fromLocal(rt.scheduler().foreground());
    defer fg.deinit();
    var pair = try Reply(Owned).init(testing.allocator, testing.io, fg);
    try rt.scheduler().run();
    pair.task.deinit();
    try rt.scheduler().run();
    pair.sender.complete(.{ .value = try testing.allocator.create(u8) });
    pair.sender.complete(.{ .value = try testing.allocator.create(u8) });
    pair.sender.release();
    var missing = try Reply(usize).init(testing.allocator, testing.io, fg);
    defer missing.task.deinit();
    missing.sender.release();
    try testing.expectError(error.MissingNativeCompletion, rt.scheduler().run());
    try testing.expectEqual(error.MissingNativeCompletion, missing.task.poll(.noop).failed);
}
