//! Deterministic test harness for the Apache-2.0 Zig rewrite of GPUI's
//! crates/gpui/src/asset_cache.rs. Keeps App storage pinned between ticks.
const std = @import("std");
const scheduler = @import("../scheduler.zig");
const app = @import("../app.zig");
const assets = @import("../asset_cache.zig");
const executor = @import("../executor.zig");

pub const Harness = struct {
    runtime: scheduler.TestRuntime,
    owner: app.ApplicationHandle,
    cx: *app.App,
    queue: *scheduler.TestScheduler,

    pub fn init() !Harness {
        return initSeed(0);
    }
    pub fn initSeed(seed: u64) !Harness {
        const t = std.testing;
        var runtime = try scheduler.TestRuntime.init(t.allocator, t.io, .withSeed(seed));
        errdefer runtime.deinit();
        var owner = try app.ApplicationHandle.init(t.allocator, t.io);
        errdefer owner.deinit();
        const cx = &owner.cell.?.app;
        const queue = runtime.scheduler();
        const fg = executor.ForegroundExecutor.fromLocal(queue.foreground());
        defer fg.deinit();
        try assets.install(cx, fg);
        try cx.flush();
        return .{ .runtime = runtime, .owner = owner, .cx = cx, .queue = queue };
    }
    pub fn deinit(self: *Harness) void {
        self.owner.deinit();
        self.runtime.deinit();
    }
};
