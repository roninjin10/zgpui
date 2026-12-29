//! Linux perf_event_open backend. Zig rewrite of the perf module in
//! crates/bench_metrics/src/bench_metrics.rs under Apache-2.0.
const std = @import("std");
const linux = std.os.linux;
const counters = @import("counters.zig");
const HardwareEvent = counters.HardwareEvent;
const Allocator = std.mem.Allocator;

const Encoding = struct { kind: u32, config: u64 };
const State = extern struct { count: u64, enabled: u64, running: u64 };
const Entry = struct {
    fd: i32,
    scale: bool,
    before: State = undefined,

    fn read(self: Entry) !State {
        var result: State = undefined;
        while (true) {
            const n = linux.read(self.fd, std.mem.asBytes(&result), @sizeOf(State));
            if (linux.errno(n) == .INTR) continue;
            if (n != @sizeOf(State)) return error.PerfReadFailed;
            return result;
        }
    }
};

fn configBits(layout: []const u8, value: u64) !u64 {
    const prefix = "config:";
    if (!std.mem.startsWith(u8, layout, prefix)) return error.UnsupportedPmuFormat;
    var range = std.mem.splitScalar(u8, layout[prefix.len..], '-');
    const low = try std.fmt.parseInt(u6, range.next().?, 10);
    const high = if (range.next()) |n| try std.fmt.parseInt(u6, n, 10) else low;
    if (high < low or range.next() != null) return error.InvalidPmuRange;
    return (value & (@as(u64, std.math.maxInt(u64)) >> (63 - (high - low)))) << low;
}

fn readTrimmed(dir: std.Io.Dir, io: std.Io, path: []const u8, buf: []u8) ![]const u8 {
    return std.mem.trim(u8, try dir.readFile(io, path, buf), " \r\t\n");
}

/// On hybrid cores a task can migrate between PMUs. Open both raw events
/// and count only the time actually scheduled on each type of core.
fn encodings(io: std.Io, event: HardwareEvent, result: *[2]Encoding) ![]const Encoding {
    var len: usize = 0;
    for ([_][]const u8{ "cpu_core", "cpu_atom" }) |pmu| {
        var path: [256]u8 = undefined;
        const root = try std.fmt.bufPrint(&path, "/sys/bus/event_source/devices/{s}", .{pmu});
        var dir = std.Io.Dir.openDirAbsolute(io, root, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer dir.close(io);
        var buf: [4096]u8 = undefined;
        const kind = try std.fmt.parseInt(u32, try readTrimmed(dir, io, "type", &buf), 10);
        const data = try readTrimmed(dir, io, try std.fmt.bufPrint(&path, "events/{s}", .{event.name()}), &buf);
        var terms = std.mem.splitScalar(u8, data, ',');
        var config: u64 = 0;
        while (terms.next()) |term| {
            var pair = std.mem.splitScalar(u8, term, '=');
            const key = pair.next().?;
            const number = pair.next() orelse "1";
            const value = try std.fmt.parseInt(u64, number, if (std.mem.startsWith(u8, number, "0x")) 0 else 10);
            var layout: [128]u8 = undefined;
            config |= try configBits(try readTrimmed(dir, io, try std.fmt.bufPrint(&path, "format/{s}", .{key}), &layout), value);
        }
        result[len] = .{ .kind = kind, .config = config };
        len += 1;
    }
    if (len != 0) return result[0..len];
    const generic: linux.PERF.COUNT.HW = switch (event) {
        .instructions => .INSTRUCTIONS,
        .cycles => .CPU_CYCLES,
        .branch_misses => .BRANCH_MISSES,
        .cache_misses => .CACHE_MISSES,
        .cache_references => .CACHE_REFERENCES,
    };
    result[0] = .{ .kind = 0, .config = @backingInt(generic) };
    return result[0..1];
}

fn contribution(before: State, after: State, scale: bool, multiplexed: *bool) ?f64 {
    const running = after.running -| before.running;
    if (running == 0) return null;
    const count: f64 = @floatFromInt(after.count -| before.count);
    const enabled = after.enabled -| before.enabled;
    if (!scale or running >= enabled) return count;
    multiplexed.* = true;
    return count * @as(f64, @floatFromInt(enabled)) / @as(f64, @floatFromInt(running));
}

pub const Perf = struct {
    a: Allocator,
    event: HardwareEvent,
    entries: std.ArrayList(Entry) = .empty,
    warned: bool = false,
    generation: u64 = 0,

    pub fn init(a: Allocator, io: std.Io, event: HardwareEvent, scope: counters.MetricScope) !Perf {
        var self = Perf{ .a = a, .event = event };
        errdefer self.deinit();
        var buffer: [2]Encoding = undefined;
        const configs = try encodings(io, event, &buffer);
        if (scope == .calling_thread) {
            try self.open(0, configs);
        } else {
            var tasks = try std.Io.Dir.openDirAbsolute(io, "/proc/self/task", .{ .iterate = true });
            defer tasks.close(io);
            var it = tasks.iterate();
            var ids: std.ArrayList(i32) = .empty;
            defer ids.deinit(a);
            while (try it.next(io)) |entry| try ids.append(a, std.fmt.parseInt(i32, entry.name, 10) catch continue);
            for (ids.items) |id| try self.open(id, configs);
        }
        if (self.entries.items.len == 0) return error.PerfEventUnavailable;
        for (self.entries.items) |entry| {
            if (linux.errno(linux.ioctl(entry.fd, linux.PERF.EVENT_IOC.ENABLE, 0)) != .SUCCESS) return error.PerfEnableFailed;
        }
        return self;
    }
    pub fn deinit(self: *Perf) void {
        for (self.entries.items) |entry| _ = linux.close(entry.fd);
        self.entries.deinit(self.a);
        self.* = undefined;
    }
    fn open(self: *Perf, tid: i32, configs: []const Encoding) !void {
        try self.entries.ensureUnusedCapacity(self.a, configs.len);
        for (configs) |config| {
            var attr = linux.perf_event_attr{
                .type = @fromBackingInt(@intCast(config.kind)),
                .config = config.config,
                .read_format = 3, // TOTAL_TIME_ENABLED | TOTAL_TIME_RUNNING
                .flags = .{ .inherit = tid != 0, .disabled = true, .exclude_kernel = true, .exclude_hv = true },
            };
            const fd = linux.perf_event_open(&attr, tid, -1, -1, linux.PERF.FLAG.FD_CLOEXEC);
            switch (linux.errno(fd)) {
                .SUCCESS => self.entries.appendAssumeCapacity(.{ .fd = @intCast(fd), .scale = config.kind == 0 }),
                .SRCH, .NOENT => continue,
                .ACCES, .PERM => return error.PerfPermissionDenied,
                .NODEV, .INVAL, .OPNOTSUPP => return error.PerfEventUnavailable,
                else => return error.PerfOpenFailed,
            }
        }
    }
    pub fn start(self: *Perf) !u64 {
        self.generation +%= 1;
        for (self.entries.items) |*entry| entry.before = try entry.read();
        return self.generation;
    }
    pub fn end(self: *Perf, generation: u64) !f64 {
        if (generation != self.generation) return error.StalePerfSnapshot;
        var ran = false;
        var multiplexed = false;
        var total: f64 = 0;
        for (self.entries.items) |entry| {
            total += contribution(entry.before, try entry.read(), entry.scale, &multiplexed) orelse continue;
            ran = true;
        }
        if (!ran) return error.CounterDidNotAdvance;
        if (multiplexed and !self.warned) {
            self.warned = true;
            std.debug.print("{s} counters were multiplexed by the kernel. Counts are scaled using time_enabled/time_running.\n", .{self.event.name()});
        }
        return total;
    }
};

test "bench metrics Linux hybrid PMU layouts and multiplexing" {
    const t = std.testing;
    try t.expectEqual(0x412e, try configBits("config:0-7", 0x12e) | try configBits("config:8-15", 0x41));
    try t.expectEqual(1 << 63, try configBits("config:63", 1));
    try t.expectEqual(std.math.maxInt(u64), try configBits("config:0-63", std.math.maxInt(u64)));
    try t.expectError(error.UnsupportedPmuFormat, configBits("config1:2", 0));
    try t.expectError(error.InvalidPmuRange, configBits("config:6-2", 0));
    var scaled = false;
    const a = State{ .count = 4, .running = 1, .enabled = 2 };
    const b = State{ .count = 10, .running = 3, .enabled = 10 };
    try t.expect(contribution(b, a, true, &scaled) == null);
    try t.expectEqual(6, contribution(a, b, false, &scaled).?);
    try t.expect(!scaled);
    try t.expectEqual(24, contribution(a, b, true, &scaled).?);
    try t.expect(scaled);
}
