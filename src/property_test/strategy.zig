//! Generators and reductions for crates/gpui_macros/src/property_test.rs.
//! Zig rewrite under Apache-2.0, zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Rng = @import("../scheduler.zig").SeededRng;
const tree = @import("../randomized_element_tree.zig");

/// Strategies provide pub const Value, generate(self, *Generator) !Value,
/// and optionally shrink(self, *Shrinker, *Value) !void. Values are data,
/// borrowed by the test. Allocate variable-size data in the case arena.
/// Construct resources needing deinit inside the test, anew for each trial.
pub const Generator = struct {
    arena: Allocator,
    rng: Rng,
    max_local_rejects: u32 = 65536,
    local_rejects: u32 = 0,
    max_default_len: usize = 99,

    pub fn init(arena: Allocator, seed: u64) Generator {
        return .{ .arena = arena, .rng = .init(seed) };
    }

    pub fn draw(self: *Generator, strategy: anytype) anyerror!@TypeOf(strategy).Value {
        return strategy.generate(self);
    }

    pub fn reject(self: *Generator) !void {
        if (self.local_rejects >= self.max_local_rejects) return error.TooManyLocalRejects;
        self.local_rejects += 1;
    }
};

/// tryValue installs a candidate in the current argument tuple for exactly
/// one new runtime. It restores the previous value on rejection or error.
/// Custom strategies must propose strictly simpler values and respect done().
pub const Shrinker = struct {
    arena: Allocator,
    io: std.Io,
    budget: u64,
    attempts: u64 = 0,
    accepted: u64 = 0,
    started: std.Io.Timestamp,
    timeout: std.Io.Duration,
    context: *anyopaque,
    evaluate: *const fn (*anyopaque) anyerror!bool,

    pub fn done(self: *const Shrinker) bool {
        return self.attempts >= self.budget or (self.timeout.nanoseconds > 0 and
            self.started.untilNow(self.io, .awake).nanoseconds >= self.timeout.nanoseconds);
    }

    pub fn tryValue(self: *Shrinker, ptr: anytype, candidate: @TypeOf(ptr.*)) !bool {
        if (self.done()) return false;
        const old = ptr.*;
        ptr.* = candidate;
        errdefer ptr.* = old;
        self.attempts += 1;
        if (try self.evaluate(self.context)) {
            self.accepted += 1;
            return true;
        }
        ptr.* = old;
        return false;
    }

    pub fn reduce(self: *Shrinker, strategy: anytype, ptr: *@TypeOf(strategy).Value) anyerror!void {
        if (self.done()) return;
        if (comptime std.meta.hasFn(@TypeOf(strategy), "shrink")) try strategy.shrink(self, ptr);
    }
};

/// Reject an input without counting it toward the requested successful cases.
pub fn assume(condition: bool) error{RejectCase}!void {
    if (!condition) return error.RejectCase;
}

/// A scale-independent position, useful when the collection size is generated
/// separately. High multiplication avoids bias toward the first few entries.
pub const Index = struct {
    fraction: u64,

    pub fn index(self: Index, len: usize) usize {
        std.debug.assert(len > 0);
        return @intCast((@as(u128, self.fraction) * len) >> 64);
    }
};

fn Interval(comptime T: type) type {
    return struct {
        pub const Value = T;
        min: T,
        valid: bool = true,
        max: T,

        pub fn generate(self: @This(), g: *Generator) !T {
            if (!self.valid or self.min > self.max) return error.InvalidRange;
            if (@typeInfo(T) == .float) {
                if (!std.math.isFinite(self.min) or !std.math.isFinite(self.max)) return error.InvalidRange;
            }
            return g.rng.rangeAs(T, self.min, self.max);
        }

        pub fn shrink(self: @This(), s: *Shrinker, ptr: *T) !void {
            const last = if (@typeInfo(T) == .float) std.math.nextAfter(T, self.max, self.min) else self.max;
            const target = std.math.clamp(@as(T, 0), self.min, last);
            try toward(T, ptr, target, s);
        }
    };
}

/// Half-open integer or finite f32/f64 interval [min, end).
pub fn range(comptime T: type, min: T, end: T) Interval(T) {
    if (min >= end) return .{ .min = min, .max = end, .valid = false };
    return .{ .min = min, .max = if (@typeInfo(T) == .float) end else end - 1 };
}

/// Inclusive integer bounds, including the full signed or unsigned domain.
pub fn inclusive(comptime T: type, min: T, max: T) Interval(T) {
    if (@typeInfo(T) != .int) @compileError("inclusive expects an integer");
    return .{ .min = min, .max = max };
}

// A zero-clamped target is always on the same side of zero as the input.
// Binary search distance in unsigned space, even for minInt. IEEE magnitudes
// are monotone as unsigned integers, including the subnormal interval.
fn toward(comptime T: type, ptr: *T, target: T, s: *Shrinker) !void {
    if (ptr.* == target or s.done()) return;
    if (try s.tryValue(ptr, target)) return;
    const U = @Int(.unsigned, @bitSizeOf(T));
    if (comptime @bitSizeOf(T) < 2) return;
    const sign: U = if (@typeInfo(T) == .float and std.math.signbit(ptr.*)) @as(U, 1) << (@bitSizeOf(U) - 1) else 0;
    const base = @as(U, @bitCast(target)) | sign;
    const start: U = @bitCast(ptr.*);
    const up = start > base and !(base == 0 and @typeInfo(T) == .int and ptr.* < 0);
    var high = if (up) start -% base else base -% start;
    var low: U = 0;
    while (high - low > 1 and !s.done()) {
        const mid = low + (high - low) / 2;
        const bits = if (up) base +% mid else base -% mid;
        if (try s.tryValue(ptr, @bitCast(bits))) high = mid else low = mid;
    }
}

fn Choice(comptime T: type) type {
    return struct {
        pub const Value = T;
        items: []const T,

        pub fn generate(self: @This(), g: *Generator) !T {
            if (self.items.len == 0) return error.EmptyChoice;
            return self.items[g.rng.range(0, self.items.len - 1)];
        }

        pub fn shrink(self: @This(), s: *Shrinker, ptr: *T) !void {
            for (self.items) |candidate| {
                if (s.done() or std.meta.eql(candidate, ptr.*)) break;
                if (try s.tryValue(ptr, candidate)) break;
            }
        }
    };
}

/// Sample a borrowed nonempty slice. Earlier members are simpler.
pub fn select(comptime T: type, items: []const T) Choice(T) {
    return .{ .items = items };
}

fn Constant(comptime T: type) type {
    return struct {
        pub const Value = T;
        value: T,
        pub fn generate(self: @This(), _: *Generator) !T {
            return self.value;
        }
    };
}

pub fn just(value: anytype) Constant(@TypeOf(value)) {
    return .{ .value = value };
}

fn Fixed(comptime S: type) type {
    return struct {
        pub const Value = S.Value;
        inner: S,
        pub fn generate(self: @This(), g: *Generator) !Value {
            return g.draw(self.inner);
        }
    };
}

pub fn noShrink(strategy: anytype) Fixed(@TypeOf(strategy)) {
    return .{ .inner = strategy };
}

fn Filter(comptime S: type) type {
    return struct {
        pub const Value = S.Value;
        inner: S,
        predicate: *const fn (Value) bool,

        pub fn generate(self: @This(), g: *Generator) !Value {
            // Reuse scratch space for locally rejected vectors and strings.
            // Accepted allocations stay in the enclosing case arena.
            const parent = g.arena;
            var scratch = std.heap.ArenaAllocator.init(parent);
            errdefer scratch.deinit();
            g.arena = scratch.allocator();
            defer g.arena = parent;
            while (true) {
                const value = try g.draw(self.inner);
                if (self.predicate(value)) return value;
                try g.reject();
                _ = scratch.reset(.retain_capacity);
            }
        }

        pub fn shrink(self: @This(), s: *Shrinker, ptr: *Value) !void {
            const Check = struct {
                value: *Value,
                predicate: *const fn (Value) bool,
                context: *anyopaque,
                evaluate: *const fn (*anyopaque) anyerror!bool,
                fn call(raw: *anyopaque) anyerror!bool {
                    const check: *const @This() = @ptrCast(@alignCast(raw));
                    return check.predicate(check.value.*) and try check.evaluate(check.context);
                }
            };
            var check = Check{ .value = ptr, .predicate = self.predicate, .context = s.context, .evaluate = s.evaluate };
            s.context = &check;
            s.evaluate = Check.call;
            defer {
                s.context = check.context;
                s.evaluate = check.evaluate;
            }
            try s.reduce(self.inner, ptr);
        }
    };
}

/// Apply the predicate during both generation and shrinking.
pub fn filter(strategy: anytype, predicate: *const fn (@TypeOf(strategy).Value) bool) Filter(@TypeOf(strategy)) {
    return .{ .inner = strategy, .predicate = predicate };
}

fn Vector(comptime S: type) type {
    return struct {
        const T = S.Value;
        pub const Value = []const T;
        element: S,
        min: usize,
        end: usize,

        pub fn generate(self: @This(), g: *Generator) !Value {
            const len = try g.draw(range(usize, self.min, self.end));
            const slice = try g.arena.alloc(T, len);
            for (slice) |*item| item.* = try g.draw(self.element);
            return slice;
        }

        pub fn shrink(self: @This(), s: *Shrinker, ptr: *Value) !void {
            if (ptr.len == 0) return;
            // Never write through the caller's const slice. Two buffers allow
            // rollback without allocating another copy on each failed trial.
            var current = try s.arena.dupe(T, ptr.*);
            var spare = try s.arena.alloc(T, current.len);
            ptr.* = current;
            var chunk = current.len - self.min;
            while (chunk != 0 and !s.done()) : (chunk /= 2) {
                var offset: usize = 0;
                while (chunk <= current.len - self.min and offset <= current.len - chunk and !s.done()) {
                    const len = current.len - chunk;
                    @memcpy(spare[0..offset], current[0..offset]);
                    @memcpy(spare[offset..len], current[offset + chunk ..]);
                    if (try s.tryValue(ptr, spare[0..len])) {
                        std.mem.swap([]T, &current, &spare);
                        current = current[0..len];
                        offset = 0;
                    } else {
                        if (offset == len) break;
                        offset = @min(len, offset + chunk);
                    }
                }
            }
            for (current) |*item| {
                if (s.done()) break;
                try s.reduce(self.element, item);
            }
        }
    };
}

/// Generate min..end elements. Shrink by deleting contiguous chunks, then
/// individual elements, then simplifying the surviving values in order.
pub fn vector(element: anytype, min: usize, end: usize) Vector(@TypeOf(element)) {
    return .{ .element = element, .min = min, .end = end };
}

/// Generate ASCII strings from an ordered alphabet, e.g. alphanumerics.
pub fn text(alphabet: []const u8, min: usize, end: usize) Vector(Choice(u8)) {
    return vector(select(u8, alphabet), min, end);
}

fn Arbitrary(comptime T: type) type {
    return struct {
        pub const Value = T;

        pub fn generate(_: @This(), g: *Generator) anyerror!T {
            switch (@typeInfo(T)) {
                .void => return {},
                .bool, .int => return g.rng.random(T),
                .float => {
                    if (T != f32 and T != f64) @compileError("choose a custom strategy for " ++ @typeName(T));
                    // Include signed zero, infinities, NaNs, subnormals and
                    // ordinary small values as well as arbitrary IEEE bits.
                    return switch (g.rng.range(0, 15)) {
                        0 => 0,
                        1 => -0.0,
                        2 => std.math.inf(T),
                        3 => -std.math.inf(T),
                        4 => std.math.nan(T),
                        5...8 => g.rng.rangeAs(T, -1, 1),
                        else => @bitCast(g.rng.random(@Int(.unsigned, @bitSizeOf(T)))),
                    };
                },
                .@"enum" => return g.draw(select(T, std.enums.values(T))),
                .optional => |opt| return if (g.rng.random(bool)) try g.draw(arbitrary(opt.child)) else null,
                .array => |array| {
                    var value: T = undefined;
                    for (&value) |*element| element.* = try g.draw(arbitrary(array.child));
                    return value;
                },
                .@"struct" => |info| {
                    var value: T = undefined;
                    inline for (info.field_names, info.field_types, info.field_attrs) |name, F, attr| {
                        if (!attr.@"comptime") @field(value, name) = try g.draw(arbitrary(F));
                    }
                    return value;
                },
                .@"union" => |info| if (info.tag_type != null) {
                    const choice = g.rng.range(0, info.field_names.len - 1);
                    inline for (info.field_names, info.field_types, 0..) |name, F, i| {
                        if (choice == i) return @unionInit(T, name, try g.draw(arbitrary(F)));
                    }
                    unreachable;
                },
                .pointer => |p| if (p.size == .slice and p.attrs.@"const" and p.sentinel_ptr == null) {
                    return g.draw(vector(arbitrary(p.child), 0, g.max_default_len +| 1));
                },
                else => {},
            }
            @compileError("provide an explicit strategy for " ++ @typeName(T));
        }

        pub fn shrink(_: @This(), s: *Shrinker, ptr: *T) anyerror!void {
            switch (@typeInfo(T)) {
                .bool => if (ptr.*) {
                    _ = try s.tryValue(ptr, false);
                },
                .int => try toward(T, ptr, 0, s),
                .float => {
                    if (std.math.isFinite(ptr.*)) {
                        try toward(T, ptr, 0, s);
                    } else if (!try s.tryValue(ptr, 0) and std.math.isInf(ptr.*)) {
                        _ = try s.tryValue(ptr, if (ptr.* < 0) -std.math.floatMax(T) else std.math.floatMax(T));
                    }
                },
                .@"enum" => try s.reduce(select(T, std.enums.values(T)), ptr),
                .optional => |opt| if (ptr.* != null and !try s.tryValue(ptr, null)) {
                    try s.reduce(arbitrary(opt.child), &ptr.*.?);
                },
                .array => |arr| for (ptr) |*item| try s.reduce(arbitrary(arr.child), item),
                .@"struct" => |info| inline for (info.field_names, info.field_types, info.field_attrs) |name, F, attr| {
                    if (!attr.@"comptime") try s.reduce(arbitrary(F), &@field(ptr.*, name));
                },
                .@"union" => switch (ptr.*) {
                    inline else => |*item| try s.reduce(arbitrary(@TypeOf(item.*)), item),
                },
                .pointer => |p| try s.reduce(vector(arbitrary(p.child), 0, std.math.maxInt(usize)), ptr),
                else => {},
            }
        }
    };
}

/// Supply T.arbitrary() to override structural generation for domain types.
pub fn arbitrary(comptime T: type) if (std.meta.hasFn(T, "arbitrary")) @TypeOf(T.arbitrary()) else Arbitrary(T) {
    if (comptime std.meta.hasFn(T, "arbitrary")) return T.arbitrary();
    return .{};
}

/// The rendering fixture owns its mutation ordering and model generator.
/// Adapt its deletion and count reductions to the same budget as other inputs.
pub const RenderHistoryStrategy = struct {
    pub const Value = tree.RenderHistory;

    pub fn generate(_: @This(), g: *Generator) !Value {
        return .generate(g.rng.random(u64));
    }

    pub fn shrink(_: @This(), s: *Shrinker, ptr: *Value) !void {
        const Predicate = struct {
            slot: *Value,
            shrinker: *Shrinker,
            failure: ?anyerror = null,
            pub fn matches(self: *@This(), candidate: *const Value) bool {
                if (self.failure != null or self.shrinker.done()) return false;
                return self.shrinker.tryValue(self.slot, candidate.*) catch |err| {
                    self.failure = err;
                    return false;
                };
            }
        };
        var predicate = Predicate{ .slot = ptr, .shrinker = s };
        var history = ptr.*;
        history.shrink(&predicate);
        if (predicate.failure) |err| return err;
        for (ptr.mutations[0..ptr.len]) |*edit| try s.reduce(arbitrary(tree.RandomizedElementTreeMutationKind), edit);
    }
};
