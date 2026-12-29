//! Zig rewrite of crates/bench_metrics/src/bench_metrics.rs (Apache-2.0).
//! Native counters, allocation accounting, and scalar measurement formatters.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Atomic = std.atomic.Value;
const os = builtin.os.tag;
const String = []const u8;

pub const MetricScope = enum {
    process,
    calling_thread,

    pub fn label(self: MetricScope) String {
        return if (self == .process) "the benchmark process" else "the calling thread";
    }
};

pub const Throughput = union(enum) {
    bits: u64,
    bytes: u64,
    bytes_decimal: u64,
    elements: u64,
    elements_and_bytes: struct { elements: u64, bytes: u64 },
};

/// Construct labels at comptime. Copies, including those in a finished
/// report, remain valid after the counter and its allocator are gone.
pub const CountFormatter = struct {
    units: [4]String,
    per: [3]String,
    time: bool = false,

    pub fn init(comptime unit: String) CountFormatter {
        return .{ .units = .{ unit, "K " ++ unit, "M " ++ unit, "G " ++ unit }, .per = .{ unit ++ "/bit", unit ++ "/byte", unit ++ "/element" } };
    }
    pub fn scaleValues(self: CountFormatter, typical: f64, values: []f64) String {
        const index: usize = if (typical < 1e3) 0 else if (typical < 1e6) 1 else if (typical < 1e9) 2 else 3;
        const factors = [_]f64{ 1, 1e3, 1e6, 1e9 };
        for (values) |*value| value.* /= factors[index];
        return self.units[index];
    }
    pub fn scaleThroughputs(self: CountFormatter, typical: f64, throughput: Throughput, values: []f64) String {
        const units: f64 = @floatFromInt(switch (throughput) {
            .elements_and_bytes => |pair| pair.elements,
            inline else => |n| n,
        });
        const index: usize = switch (throughput) {
            .bits => 0,
            .bytes, .bytes_decimal => 1,
            .elements, .elements_and_bytes => 2,
        };
        if (self.time) {
            const base: f64 = if (throughput == .bytes) 1024 else 1000;
            const rate = units * 1e9 / typical;
            const power: usize = if (rate < base) 0 else if (rate < base * base) 1 else if (rate < base * base * base) 2 else 3;
            const factor = std.math.pow(f64, base, @floatFromInt(power));
            for (values) |*v| v.* = units * 1e9 / v.* / factor;
            const labels: [4]String = switch (throughput) {
                .bytes => .{ "B/s", "KiB/s", "MiB/s", "GiB/s" },
                .bytes_decimal => .{ "B/s", "KB/s", "MB/s", "GB/s" },
                .bits => .{ "bit/s", "Kbit/s", "Mbit/s", "Gbit/s" },
                else => .{ "elem/s", "Kelem/s", "Melem/s", "Gelem/s" },
            };
            return labels[power];
        }
        for (values) |*value| value.* /= units;
        return self.per[index];
    }
    pub fn scaleForMachines(self: CountFormatter, _: []f64) String {
        return self.units[0];
    }
};

pub fn add(first: f64, second: f64) f64 {
    return first + second;
}
pub fn zero() f64 {
    return 0;
}
pub fn toF64(value: f64) f64 {
    return value;
}

pub const WallTime = struct {
    io: std.Io,

    pub fn init(io: std.Io) WallTime {
        return .{ .io = io };
    }
    pub fn start(self: WallTime) std.Io.Timestamp {
        return .now(self.io, .awake);
    }
    pub fn end(self: WallTime, before: std.Io.Timestamp) std.Io.Duration {
        return .fromNanoseconds(@max(0, self.start().nanoseconds -| before.nanoseconds));
    }
    pub fn add(first: std.Io.Duration, second: std.Io.Duration) std.Io.Duration {
        return .fromNanoseconds(first.nanoseconds +| second.nanoseconds);
    }
    pub fn zero() std.Io.Duration {
        return .zero;
    }
    pub fn toF64(value: std.Io.Duration) f64 {
        return @floatFromInt(value.nanoseconds);
    }
    pub fn formatter(_: WallTime) CountFormatter {
        return .{ .units = .{ "ns", "µs", "ms", "s" }, .per = .{ "bit/s", "B/s", "elem/s" }, .time = true };
    }
};

/// A deterministic counter. The atomic must outlive the measurement.
pub const FakeCounter = struct {
    counter: *const Atomic(u64),

    pub fn init(counter: *const Atomic(u64)) FakeCounter {
        return .{ .counter = counter };
    }
    pub fn start(self: FakeCounter) u64 {
        return self.counter.load(.seq_cst);
    }
    pub fn end(self: FakeCounter, before: u64) u64 {
        return self.start() -% before;
    }
    pub fn add(first: u64, second: u64) u64 {
        return first +% second;
    }
    pub fn zero() u64 {
        return 0;
    }
    pub fn toF64(value: u64) f64 {
        return @floatFromInt(value);
    }
    pub fn formatter(_: FakeCounter) CountFormatter {
        return .init("ticks");
    }
};

pub const AllocationStats = struct {
    allocations: u64 = 0,
    allocated_bytes: u64 = 0,
    freed_bytes: u64 = 0,

    pub fn liveBytes(self: AllocationStats) i64 {
        return @bitCast(self.allocated_bytes -% self.freed_bytes);
    }
};

const Shard = struct {
    allocations: Atomic(u64) align(128) = .init(0),
    allocated_bytes: Atomic(u64) = .init(0),
    freed_bytes: Atomic(u64) = .init(0),
};
var shards: [32]Shard = @splat(.{});
var next_shard: Atomic(usize) = .init(0);
var installed: Atomic(usize) = .init(0);
threadlocal var shard_index: ?usize = null;
threadlocal var thread_stats: AllocationStats = .{};

fn shard() *Shard {
    if (shard_index == null) shard_index = next_shard.fetchAdd(1, .monotonic) % shards.len;
    return &shards[shard_index.?];
}
fn recordAllocation(n: usize) void {
    const s = shard();
    _ = s.allocations.fetchAdd(1, .monotonic);
    _ = s.allocated_bytes.fetchAdd(n, .monotonic);
    thread_stats.allocations +%= 1;
    thread_stats.allocated_bytes +%= n;
}
fn recordFree(n: usize) void {
    _ = shard().freed_bytes.fetchAdd(n, .monotonic);
}
fn totals() AllocationStats {
    var sum: AllocationStats = .{};
    for (&shards) |*s| {
        sum.allocations +%= s.allocations.load(.monotonic);
        sum.allocated_bytes +%= s.allocated_bytes.load(.monotonic);
        sum.freed_bytes +%= s.freed_bytes.load(.monotonic);
    }
    return sum;
}
/// Cumulative process totals across all wrapped allocators. A read while
/// other threads allocate is a relaxed snapshot, just as in the Rust crate.
pub fn allocationStats() ?AllocationStats {
    return if (installed.load(.acquire) == 0) null else totals();
}

/// Wrap the allocator passed into the workload. Keep this object pinned
/// while any allocator handles are in use. The inner allocator is borrowed.
/// Successful resize/remap replaces the old allocation, including in-place
/// growth. A rejected request leaves every count untouched.
pub const CountingAllocator = struct {
    inner: Allocator,

    pub fn init(inner: Allocator) CountingAllocator {
        _ = installed.fetchAdd(1, .release);
        return .{ .inner = inner };
    }
    pub fn deinit(self: *CountingAllocator) void {
        const previous = installed.fetchSub(1, .acq_rel);
        std.debug.assert(previous != 0);
        self.* = undefined;
    }
    pub fn allocator(self: *CountingAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn backing(ctx: *anyopaque) Allocator {
        return @as(*CountingAllocator, @ptrCast(@alignCast(ctx))).inner;
    }
    fn alloc(ctx: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const p = backing(ctx).rawAlloc(n, alignment, ra) orelse return null;
        recordAllocation(n);
        return p;
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) bool {
        if (!backing(ctx).rawResize(memory, alignment, n, ra)) return false;
        recordFree(memory.len);
        recordAllocation(n);
        return true;
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const p = backing(ctx).rawRemap(memory, alignment, n, ra) orelse return null;
        recordFree(memory.len);
        recordAllocation(n);
        return p;
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        backing(ctx).rawFree(memory, alignment, ra);
        recordFree(memory.len);
    }
};

pub const AllocationMetric = enum {
    allocations,
    allocated_bytes,

    pub fn unit(self: AllocationMetric) String {
        return if (self == .allocations) "allocations" else "bytes";
    }
};

pub const ResourceMetric = enum {
    voluntary_context_switches,
    minor_page_faults,

    pub fn unit(self: ResourceMetric) String {
        return if (self == .voluntary_context_switches) "context switches" else "page faults";
    }
};

pub const AllocationCounter = ScalarCounter(AllocationMetric);
pub const ResourceCounter = ScalarCounter(ResourceMetric);
fn ScalarCounter(comptime Metric: type) type {
    return struct {
        const Self = @This();
        kind: Metric,
        coverage: MetricScope,
        pub const add = @import("counters.zig").add;
        pub const zero = @import("counters.zig").zero;
        pub const toF64 = @import("counters.zig").toF64;

        pub fn init(kind: Metric, coverage: MetricScope) !Self {
            const self = Self{ .kind = kind, .coverage = coverage };
            _ = try self.start();
            return self;
        }
        pub fn metric(self: Self) Metric {
            return self.kind;
        }
        pub fn scope(self: Self) MetricScope {
            return self.coverage;
        }
        pub fn start(self: Self) !u64 {
            if (Metric == AllocationMetric) {
                if (installed.load(.acquire) == 0) return error.CountingAllocatorNotInstalled;
                const stats = if (self.coverage == .process) totals() else thread_stats;
                return if (self.kind == .allocations) stats.allocations else stats.allocated_bytes;
            }
            if (comptime os == .windows or os == .wasi or os == .freestanding or std.posix.rusage == void) return error.ResourceCountersUnavailable;
            if (self.coverage == .calling_thread and os != .linux) return error.RusageThreadRequiresLinux;
            var usage: std.posix.rusage = undefined;
            const status = std.posix.system.getrusage(if (self.coverage == .process) 0 else 1, &usage);
            if (std.posix.errno(status) != .SUCCESS) return error.GetrusageFailed;
            return @intCast(@max(0, if (self.kind == .minor_page_faults) usage.minflt else usage.nvcsw));
        }
        pub fn end(self: Self, before: u64) !f64 {
            return @floatFromInt(try self.start() -| before);
        }
        pub fn formatter(self: Self) CountFormatter {
            return switch (self.kind) {
                inline else => |kind| .init(kind.unit()),
            };
        }
    };
}

pub const HardwareEvent = enum {
    instructions,
    cycles,
    branch_misses,
    cache_misses,
    cache_references,

    pub fn unit(self: HardwareEvent) String {
        return switch (self) {
            .instructions, .cycles => @tagName(self),
            .branch_misses => "branch misses",
            .cache_misses => "cache misses",
            .cache_references => "cache references",
        };
    }
    pub fn name(self: HardwareEvent) String {
        return switch (self) {
            .instructions => "instructions",
            .cycles => "cpu-cycles",
            .branch_misses => "branch-misses",
            .cache_misses => "cache-misses",
            .cache_references => "cache-references",
        };
    }
};

const Darwin = struct {
    // sys/resource.h rusage_info_v4. XNU writes the entire flavor, including
    // the energy and lifetime fields following the two CPU counters.
    const Info = extern struct {
        uuid: [16]u8,
        through_lifetime_max_phys_footprint: [29]u64,
        instructions: u64,
        cycles: u64,
        trailing: [4]u64,
    };
    extern "c" fn proc_pid_rusage(pid: c_int, flavor: c_int, buffer: *Info) c_int;
    extern "c" fn thread_selfcounts(kind: c_int, buffer: *[2]u64, size: usize) c_int;
    fn read(kind: HardwareEvent, coverage: MetricScope) !u64 {
        if (kind != .instructions and kind != .cycles) return error.MacEventRequiresKperf;
        if (coverage == .process) {
            var info: Info = undefined;
            if (proc_pid_rusage(std.c.getpid(), 4, &info) != 0) return error.ProcessCountersUnavailable;
            return if (kind == .instructions) info.instructions else info.cycles;
        }
        var counts: [2]u64 = undefined;
        if (thread_selfcounts(1, &counts, @sizeOf(@TypeOf(counts))) != 0) return error.ThreadCountersUnavailable;
        return counts[@intFromBool(kind == .cycles)];
    }
};

const Windows = struct {
    const win = std.os.windows;
    extern "kernel32" fn QueryProcessCycleTime(handle: win.HANDLE, cycles: *u64) callconv(.winapi) i32;
    extern "kernel32" fn QueryThreadCycleTime(handle: win.HANDLE, cycles: *u64) callconv(.winapi) i32;
    fn read(kind: HardwareEvent, coverage: MetricScope) !u64 {
        if (kind != .cycles) return error.WindowsExposesOnlyCycles;
        var cycles: u64 = undefined;
        const ok = if (coverage == .process) QueryProcessCycleTime(win.GetCurrentProcess(), &cycles) else QueryThreadCycleTime(win.GetCurrentThread(), &cycles);
        if (ok == 0) return error.QueryCycleTimeFailed;
        return cycles;
    }
};

const Perf = @import("perf.zig").Perf;
/// A process or foreground hardware event. Construction probes for an
/// advancing counter. A failed probe never silently selects another metric.
pub const HardwareCounter = struct {
    kind: HardwareEvent,
    coverage: MetricScope,
    backend: if (os == .linux) Perf else void,
    pub const add = @import("counters.zig").add;
    pub const zero = @import("counters.zig").zero;
    pub const toF64 = @import("counters.zig").toF64;

    pub fn init(a: Allocator, io: std.Io, kind: HardwareEvent, coverage: MetricScope) !HardwareCounter {
        var result = HardwareCounter{
            .kind = kind,
            .coverage = coverage,
            .backend = if (os == .linux) try Perf.init(a, io, kind, coverage) else {},
        };
        errdefer result.deinit();
        const before = try result.start();
        var total: u64 = 0;
        for (0..10_000) |v| {
            total +%= v;
            std.mem.doNotOptimizeAway(total);
        }
        const delta = try result.end(before);
        if (os != .linux and delta == 0) return error.CounterDidNotAdvance;
        return result;
    }
    pub fn deinit(self: *HardwareCounter) void {
        if (os == .linux) self.backend.deinit();
        self.* = undefined;
    }
    pub fn event(self: *const HardwareCounter) HardwareEvent {
        return self.kind;
    }
    pub fn scope(self: *const HardwareCounter) MetricScope {
        return self.coverage;
    }
    /// Pair start and end on the opening thread. Linux keeps a reusable
    /// per-descriptor snapshot, so sampling allocates no memory.
    pub fn start(self: *HardwareCounter) !u64 {
        return switch (os) {
            .linux => self.backend.start(),
            .macos => Darwin.read(self.kind, self.coverage),
            .windows => Windows.read(self.kind, self.coverage),
            else => error.HardwareCountersUnavailable,
        };
    }
    pub fn end(self: *HardwareCounter, before: u64) !f64 {
        if (os == .linux) return self.backend.end(before);
        return @floatFromInt(try self.start() -| before);
    }
    pub fn formatter(self: *const HardwareCounter) CountFormatter {
        return switch (self.kind) {
            inline else => |kind| .init(kind.unit()),
        };
    }
};
