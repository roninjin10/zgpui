//! Browser integration probes for the shared-memory artifact. Nothing runs
//! until the harness explicitly submits a batch to the real GPUI executors.
const std = @import("std");
const ui = @import("zgpui");
const web = ui.web;
const s = ui.scheduler;
const A = web.entry.allocator;
const Counter = std.atomic.Value(u32);
const Flag = enum(u32) { failure, arrivals, submitted, delivered, timed, dedicated, readers, stopping, dropped, release, idle, blocking, aborts, queued };
var counters: [std.enums.values(Flag).len]Counter = @splat(.init(0));
fn counter(flag: Flag) *Counter {
    return &counters[@backingInt(flag)];
}
fn inc(flag: Flag) void {
    _ = counter(flag).fetchAdd(1, .acq_rel);
}
pub fn read(index: u32) callconv(.c) u32 {
    if (index >= counters.len) return 0;
    return counters[index].load(.acquire);
}
fn verify(ok: bool, code: u32) void {
    if (!ok) _ = counter(.failure).cmpxchgStrong(0, code, .acq_rel, .acquire);
}
fn fail(code: u32) s.Poll(void) {
    verify(false, code);
    return .{ .failed = error.BrowserWorkerTest };
}

// Nonzero initialization also checks that each instance initialized its TLS.
const initial = 0x5173;
threadlocal var token: u32 = initial;
fn thread(background: bool) u32 {
    const id: u32 = @intCast(std.Thread.getCurrentId());
    verify((id != 0) == background, 1);
    if (token == initial) token += id;
    verify(token == initial + id, 2);
    return id;
}
fn wait(flag: Flag, until: u32) void {
    const word = counter(flag);
    const io = web.entry.io();
    const observed = word.load(.acquire);
    if (observed < until) {
        io.futexWaitTimeout(u32, &word.raw, observed, .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } }) catch unreachable;
        verify(word.load(.acquire) >= until, 3);
    }
}
fn signal(flag: Flag) void {
    inc(flag);
    web.entry.io().futexWake(u32, &counter(flag).raw, 2);
}
const Foreground = struct {
    pub const Output = void;
    flag: Flag,
    pub fn poll(self: *Foreground, _: s.Waker) s.Poll(void) {
        _ = thread(false);
        inc(self.flag);
        return .{ .ready = {} };
    }
};
const Blocking = struct {
    pub const Output = void;
    pub fn run(_: *Blocking) void {
        _ = thread(true);
        inc(.blocking);
    }
};
const Dedicated = struct {
    hold: bool,
    pub fn start(self: *Dedicated, _: s.LocalExecutor) Future {
        const id = thread(true);
        verify(id > 2, 4);
        return .{ .id = id, .hold = self.hold };
    }
    pub const Future = struct {
        pub const Output = void;
        id: u32,
        hold: bool,
        yielded: bool = false,
        parked: ?s.Waker = null,
        pub fn poll(self: *Future, w: s.Waker) s.Poll(void) {
            verify(thread(true) == self.id, 5);
            if (!self.yielded) {
                self.yielded = true;
                w.wakeByRef();
                return .pending;
            }
            if (self.hold) {
                self.parked = w.clone();
                inc(.stopping);
                return .pending;
            }
            return .{ .ready = {} };
        }
        pub fn deinit(self: *Future) void {
            if (self.parked) |w| w.deinit();
            verify(thread(true) == self.id, 6);
            inc(if (self.hold) .dropped else .dedicated);
        }
    };
};
// The pinned WASI thread bootstrap needs a downward-growing prefix for
// stacks exceeding one Wasm page. Force both workers to use that space.
fn barrier() void {
    var bytes: [128 * 1024]u8 = undefined;
    web.entry.io().random(&bytes);
    const marker: *volatile u8 = &bytes[0];
    const id: u8 = @intCast(thread(true));
    marker.* = id;
    signal(.arrivals);
    wait(.arrivals, 2);
    verify(marker.* == id, 25);
}
const Schedule = struct {
    pub const Output = void;
    index: usize,
    sender: ui.executor.SendForegroundExecutor,
    platform: *web.WebPlatform,
    timer: ?s.Timer = null,
    pub fn deinit(self: *Schedule) void {
        self.sender.deinit();
        if (self.timer) |*t| t.deinit();
    }
    pub fn poll(self: *Schedule, w: s.Waker) s.Poll(void) {
        _ = thread(true);
        const dispatcher = self.platform.dispatcher.dispatcher();
        verify(!dispatcher.isMainThread() and dispatcher.idleTimeRemaining() == null, 7);
        if (self.timer == null) {
            if (self.index < 2) {
                // Both workers must reach this point concurrently.
                barrier();
            }
            const bg = self.platform.executor.backgroundExecutor();
            defer bg.deinit();
            if (self.index == 0) {
                var one = bg.spawnDedicated(Dedicated{ .hold = false }) catch return fail(8);
                one.detach();
                const builder = s.RunnableBuilder.init(A, web.entry.io());
                var idle = builder.spawn(Foreground{ .flag = .idle }, bg.scheduler().schedule(.{})) catch return fail(9);
                idle.task.detach();
                dispatcher.dispatchOnMainThreadWhenIdle(idle.runnable, .fromMilliseconds(20));
            }
            var delivery = self.sender.spawn(Foreground{ .flag = .delivered }) catch return fail(10);
            delivery.detach();
            self.timer = bg.timer(.fromMilliseconds(2)) catch return fail(11);
            inc(.submitted);
        }
        const result = self.timer.?.poll(w);
        if (result == .ready) inc(.timed);
        return result;
    }
};
const Reader = struct {
    pub const Output = void;
    client: web.FetchHttpClient,
    task: ?s.Task(ui.http_client.Response) = null,
    path: []const u8,
    pub fn deinit(self: *Reader) void {
        if (self.task) |*task| task.deinit();
    }
    pub fn poll(self: *Reader, w: s.Waker) s.Poll(void) {
        _ = thread(true);
        if (self.task == null) {
            const req = ui.http_client.Request.get(A, self.path).timeout(.fromSeconds(3)).body(.{}) catch return fail(12);
            self.task = self.client.sendAsync(req) catch return fail(13);
        }
        var response = switch (self.task.?.poll(w)) {
            .ready => |q| q,
            .failed, .cancelled => return fail(14),
            .pending => return .pending,
        };
        defer response.deinit();
        const bytes = response.body.readToEnd(A, 98305) catch return fail(15);
        defer A.free(bytes);
        if (bytes.len != 32768 * 3) return fail(16);
        for (0..32768) |index| {
            const triple = bytes[index * 3 ..][0..3];
            if (triple[0] != index % 251 or triple[1] != index % 239 or triple[2] != index % 227) return fail(17);
        }
        inc(.readers);
        return .{ .ready = {} };
    }
};
const Abort = struct {
    pub const Output = void;
    client: web.FetchHttpClient,
    path: []const u8,
    kind: enum { headers, body, drop, immediate },
    stream: ?*web.FetchStream = null,
    received: bool = false,
    pub fn deinit(self: *Abort) void {
        if (self.stream) |stream| stream.deinit();
    }
    pub fn poll(self: *Abort, w: s.Waker) s.Poll(void) {
        _ = thread(true);
        if (self.stream == null) {
            const req = ui.http_client.Request.get(A, self.path).timeout(.fromMilliseconds(150)).body(.{}) catch return fail(18);
            self.stream = self.client.send(req) catch return fail(19);
        }
        const stream = self.stream.?;
        switch (stream.pollHeaders(w)) {
            .pending => if (self.kind == .immediate) {
                inc(.aborts);
                return .{ .ready = {} };
            } else return .pending,
            .failed => |err| {
                if (err != error.Timeout or self.kind != .headers) return fail(20);
                inc(.aborts);
                return .{ .ready = {} };
            },
            .cancelled => return fail(21),
            .ready => {},
        }
        var byte: [1]u8 = undefined;
        while (true) switch (stream.pollRead(w, &byte)) {
            .ready => |n| {
                if (self.received or n != 1 or byte[0] != 1) return fail(22);
                self.received = true;
                if (self.kind == .drop) break;
            },
            .pending => return .pending,
            .failed => |err| {
                if (err != error.Timeout or self.kind != .body or !self.received) return fail(23);
                break;
            },
            .cancelled => return fail(24),
        };
        inc(.aborts);
        return .{ .ready = {} };
    }
};
const Queued = struct {
    pub const Output = void;
    pub const Future = Queued;
    pub fn start(_: *Queued, _: s.LocalExecutor) Future {
        verify(false, 26);
        return .{};
    }
    pub fn poll(_: *Queued, _: s.Waker) s.Poll(void) {
        return fail(27);
    }
    pub fn deinit(_: *Queued) void {
        inc(.queued);
    }
};
const Shutdown = struct {
    pub const Output = void;
    block: bool,
    parked: ?s.Waker = null,
    pub fn poll(self: *Shutdown, w: s.Waker) s.Poll(void) {
        self.parked = w.clone();
        _ = thread(true);
        inc(.stopping);
        if (self.block) wait(.release, 1);
        return .pending;
    }
    pub fn deinit(self: *Shutdown) void {
        if (self.parked) |w| w.deinit();
        inc(.dropped);
    }
};
pub fn run(platform: *web.WebPlatform, stage: u32) !void {
    _ = thread(false);
    const bg = platform.executor.backgroundExecutor();
    defer bg.deinit();
    switch (stage) {
        0 => {
            for (0..32) |i| {
                const sender = platform.executor.toSend();
                errdefer sender.deinit();
                var task = try bg.spawn(Schedule{ .index = i, .sender = sender, .platform = platform });
                task.detach();
            }
            var task = try bg.spawnBlocking(Blocking{});
            task.detach();
        },
        1 => for (0..8) |_| {
            var task = try bg.spawn(Reader{ .client = platform.fetchHttpClient(), .path = "/stream" });
            task.detach();
        },
        2 => {
            var dedicated = try bg.spawnDedicated(Dedicated{ .hold = true });
            dedicated.detach();
            for ([_]bool{ false, true, true }) |block| {
                var task = try bg.spawn(Shutdown{ .block = block });
                task.detach();
            }
        },
        3 => signal(.release),
        4 => {
            inline for (.{ .headers, .body, .drop, .immediate }, .{ "/slow", "/stalled-body", "/dropped", "/dropped-before-fetch" }) |kind, path| {
                var task = try bg.spawn(Abort{ .client = platform.fetchHttpClient(), .path = path, .kind = kind });
                task.detach();
            }
        },
        5 => {
            // Both workers are inside a poll. This batch must be dropped
            // unpolled, including the new dedicated thread's factory.
            for (0..32) |_| {
                var task = try bg.spawn(Queued{});
                task.detach();
            }
            var pending = try bg.spawnDedicated(Queued{});
            pending.detach();
        },
        else => return error.InvalidStage,
    }
}
