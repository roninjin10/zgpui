//! Typed argument injection and shutdown for crates/gpui_macros/src/test.rs
//! and property_test.rs. Zig rewrite under Apache-2.0, zed-industries/gpui
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = @import("../testing.zig");
const session = @import("../test_context/session.zig");
const contexts = @import("../test_context.zig");
const e = @import("../entity.zig");
const common = @import("../element/common.zig");
const ex = @import("../executor.zig");
const App = @import("../app.zig").App;
const Test = contexts.TestAppContext;
const Visual = contexts.VisualTestContext;
const Rng = @import("../scheduler.zig").SeededRng;

const Kind = enum { app, context, visual, background, rng, value };

fn kind(comptime T: type) Kind {
    if (T == *App or T == *const App) return .app;
    if (T == *Test or T == *const Test) return .context;
    if (T == *Visual or T == *const Visual) return .visual;
    if (T == ex.BackgroundExecutor or T == *const ex.BackgroundExecutor) return .background;
    if (T == Rng or T == *Rng or T == *const Rng) return .rng;
    return .value;
}

fn guard(cx: *const App) e.RefCountsDropHandle {
    return cx.entities.refCountsDropHandle();
}

/// Specialize the whole invocation, including the generated argument tuple,
/// from a function, function pointer, or pointer to an object with pub fn call.
pub fn Harness(comptime Callback: type, comptime property: bool) type {
    const Base = if (@typeInfo(Callback) == .pointer) @typeInfo(Callback).pointer.child else Callback;
    const method = std.meta.hasFn(Base, "call");
    const F = if (method) @TypeOf(Base.call) else Base;
    if (@typeInfo(F) != .@"fn") @compileError("expected a function or a call object");
    const signature = @typeInfo(F).@"fn";
    const params = signature.param_types[@intFromBool(method)..];
    const Result = common.Payload(signature.return_type orelse @compileError("declare a GPUI test result type"));
    const is_async = Result != void;
    if (is_async and (!std.meta.hasFn(Result, "poll") or Result.Output != void))
        @compileError("return void, !void, or a future with Output = void");
    const args = comptime blk: {
        var types: [params.len]type = undefined;
        for (params, 0..) |param, i| {
            const T = param orelse @compileError("declare each GPUI test argument type");
            switch (kind(T)) {
                .app => if (property or is_async) @compileError("borrow *App only in synchronous gpuiTest, otherwise use *TestAppContext"),
                .rng => if (property) @compileError("property tests require a strategy instead of SeededRng so inputs can shrink"),
                .background => if (!property and !is_async) @compileError("BackgroundExecutor injection requires a future or a property test"),
                .value => if (!property) @compileError("unsupported gpuiTest parameter " ++ @typeName(T)),
                else => {},
            }
            types[i] = T;
        }
        break :blk types;
    };
    const Args = @Tuple(&args);

    return struct {
        const Self = @This();
        fn count(comptime k: Kind, comptime end: usize) usize {
            var n: usize = 0;
            inline for (args[0..end]) |T| n += @intFromBool(kind(T) == k);
            return n;
        }
        fn contextCount(comptime end: usize) usize {
            return count(.app, end) + count(.context, end) + count(.visual, end);
        }
        const n_apps = contextCount(args.len);
        const need_fg = is_async or count(.background, args.len) != 0;
        pub const Values = blk: {
            var types: [count(.value, args.len)]type = undefined;
            for (args, 0..) |T, i| {
                if (kind(T) == .value) types[count(.value, i)] = T;
            }
            break :blk @Tuple(&types);
        };

        allocator: Allocator,
        io: std.Io,
        name: []const u8,
        callback: session.Bound(Callback),
        values: Values,
        arguments: Args = undefined,
        apps: [n_apps]Test = undefined,
        visuals: [count(.visual, args.len)]Visual = undefined,
        guards: [n_apps]e.RefCountsDropHandle = undefined,
        rngs: [count(.rng, args.len)]Rng = undefined,
        foreground: ?ex.ForegroundExecutor = null,
        background: ?ex.BackgroundExecutor = null,
        opened: usize = 0,
        windows: usize = 0,
        failure: ?anyerror = null,
        seed: ?u64 = null,

        pub fn init(a: Allocator, io: std.Io, name: []const u8, cb: Callback, values: Values) Self {
            return .{ .allocator = a, .io = io, .name = name, .callback = cb, .values = values };
        }

        fn setup(self: *Self, ts: *testing.TestScheduler) !void {
            if (need_fg) self.foreground = .fromLocal(try ts.tryForeground());
            if (count(.background, args.len) != 0) self.background = self.foreground.?.backgroundExecutor();
            inline for (args, 0..) |T, i| {
                const j = comptime contextCount(i);
                switch (comptime kind(T)) {
                    .context, .visual, .app => {
                        const cx = &self.apps[j];
                        cx.* = try Test.forTest(self.allocator, self.io, ts, self.name);
                        self.guards[j] = cx.read(guard) catch |err| {
                            cx.deinit();
                            return err;
                        };
                        self.opened += 1;
                        if (comptime kind(T) == .visual) {
                            const visual = &self.visuals[count(.visual, i)];
                            visual.* = try cx.addEmptyWindow();
                            self.windows += 1;
                            self.arguments[i] = visual;
                        } else if (comptime kind(T) == .context) self.arguments[i] = cx;
                    },
                    .background => self.arguments[i] = if (T == ex.BackgroundExecutor) self.background.? else &self.background.?,
                    .rng => {
                        const rng = &self.rngs[count(.rng, i)];
                        rng.* = .init(ts.seed);
                        self.arguments[i] = if (T == Rng) rng.* else rng;
                    },
                    .value => self.arguments[i] = self.values[comptime count(.value, i)],
                }
            }
        }

        fn invoke(self: *Self) !void {
            const cb = if (@typeInfo(@TypeOf(self.callback)) == .pointer) self.callback else &self.callback;
            var work = try common.unwrap(e.invoke(cb, self.arguments));
            if (is_async) {
                defer common.drop(self.allocator, &work);
                try testing.TestForegroundExecutorExt.init(self.foreground.?).blockTest(&work);
            }
        }

        // Nest updates in declaration order. Every borrow ends before pumping
        // the scheduler, including when the body returns a failing assertion.
        fn borrow(self: *Self, comptime start: usize) anyerror!void {
            inline for (start..args.len) |i| {
                if (comptime kind(args[i]) == .app) {
                    const Update = struct {
                        owner: *Self,
                        pub fn call(job: *const @This(), app: *App) anyerror!void {
                            job.owner.arguments[i] = app;
                            try job.owner.borrow(i + 1);
                        }
                    };
                    return self.apps[contextCount(i)].update(&Update{ .owner = self });
                }
            }
            self.invoke() catch |err| {
                self.failure = err;
            };
        }

        /// Keep assertion errors separate from setup, scheduler and shutdown
        /// failures so an infrastructure error cannot become a counterexample.
        pub fn once(self: *Self, runtime: *testing.TestRuntime) anyerror!?anyerror {
            self.opened = 0;
            self.windows = 0;
            self.failure = null;
            self.foreground = null;
            self.background = null;
            const ts = runtime.scheduler().clone();
            defer ts.deinit();
            defer for (self.guards[0..self.opened]) |*hold| hold.deinit();
            defer ts.joinBlocking();
            var problem: ?anyerror = null;
            self.setup(ts) catch |err| {
                problem = err;
            };
            if (problem == null) self.borrow(0) catch |err| {
                problem = err;
            };
            if (self.background) |bg| bg.deinit();
            if (self.foreground) |fg| fg.deinit();
            for (self.visuals[0..self.windows]) |*visual| visual.deinit();
            for (self.apps[0..self.opened]) |*cx| {
                cx.runUntilParked() catch |err| {
                    problem = problem orelse err;
                };
                testing.TestBackgroundExecutorExt.init(cx.backgroundExecutor().*).forbidParking();
                cx.shutdown() catch |err| {
                    problem = problem orelse err;
                };
                cx.deinit();
            }
            // finish consumes the runtime and is idempotent. The outer runner
            // also calls it for callbacks that leave their runtime alive.
            runtime.finish() catch |err| {
                problem = problem orelse err;
            };
            if (problem) |err| return err;
            return self.failure;
        }

        pub fn call(self: *Self, runtime: *testing.TestRuntime, seed: u64) !void {
            self.seed = seed;
            if (try self.once(runtime)) |err| return err;
        }
    };
}
