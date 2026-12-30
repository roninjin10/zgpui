//! Native entry point for the platform and renderer benchmark suites.
const std = @import("std");
const bench = @import("bench.zig");
const env = @import("seeds.zig").Environment;
const core = @import("bench_workloads/core.zig");
const tree = @import("bench_workloads/tree.zig");
const real = @import("bench_workloads/real.zig");
const String = []const u8;
pub const gpui_inspector_enabled = @import("bench_options").inspector;

const usage =
    \\Usage: zig build bench -Doptimize=ReleaseFast -- --suite core|tree|real
    \\       [--list | --smoke] [--filter SUBSTRING | --exact LABEL] [--cpu | --require-gpu]
    \\  core     primitives, focus cleanup, text layout, Metal atlas
    \\  tree     seeded element trees, controls, text panels and scrolling
    \\  real     workspaces, dashboard tables and inspector lifecycles
    \\Use SEED and ITERATIONS to repeat randomized inputs. Set BENCH_MEASUREMENT
    \\to wall-time, allocations, foreground-allocations or a supported counter.
    \\
;

const Options = struct {
    suite: enum { core, tree, real } = .core,
    operation: enum { run, list, smoke, help } = .run,
    renderer: enum { auto, cpu, required } = .auto,
    filter: ?String = null,
    exact: bool = false,

    fn parse(args: []const String) !Options {
        var options = Options{};
        var has_suite = false;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const flag = std.meta.stringToEnum(enum { @"--suite", @"--list", @"--smoke", @"--cpu", @"--require-gpu", @"--filter", @"--exact", @"--help" }, args[i]) orelse return error.UnknownArgument;
            switch (flag) {
                .@"--help" => return .{ .operation = .help },
                .@"--suite", .@"--filter", .@"--exact" => {
                    i += 1;
                    if (i == args.len or args[i].len == 0) return error.MissingValue;
                    if (flag == .@"--suite") {
                        if (has_suite) return error.DuplicateArgument;
                        has_suite = true;
                        options.suite = std.meta.stringToEnum(@TypeOf(options.suite), args[i]) orelse return error.UnknownSuite;
                    } else {
                        if (options.filter != null) return error.DuplicateArgument;
                        options.filter = args[i];
                        options.exact = flag == .@"--exact";
                    }
                },
                .@"--list", .@"--smoke" => {
                    if (options.operation != .run) return error.ConflictingArguments;
                    options.operation = if (flag == .@"--list") .list else .smoke;
                },
                .@"--cpu", .@"--require-gpu" => {
                    if (options.renderer != .auto) return error.ConflictingArguments;
                    options.renderer = if (flag == .@"--cpu") .cpu else .required;
                },
            }
        }
        if (!has_suite) return error.MissingSuite;
        if (options.suite == .real and options.renderer == .cpu) return error.NativeRendererRequired;
        return options;
    }

    fn run(self: Options, io: std.Io, options: bench.Options) !void {
        var output = io;
        const list = if (self.operation == .list) &printName else null;
        const smoke = self.operation == .smoke;
        switch (self.suite) {
            .core => try core.runWith(io, options, .{
                .smoke = smoke,
                .filter = self.filter,
                .exact = self.exact,
                .list = list,
                .list_context = &output,
                .renderer = switch (self.renderer) {
                    .cpu => .cpu,
                    .required => .required,
                    .auto => .auto,
                },
            }),
            .tree => try tree.runSelected(io, options, .{
                .smoke = smoke,
                .filter = self.filter,
                .exact = self.exact,
                .list = list,
                .list_context = &output,
                .renderer = if (self.renderer == .cpu) .scene_only else .platform,
            }),
            .real => try real.runSelected(io, options, .{
                .smoke = smoke,
                .filter = self.filter,
                .exact = self.exact,
                .list = list,
                .list_context = &output,
            }),
        }
    }
};

fn printName(context: ?*anyopaque, name: String) !void {
    const io: *const std.Io = @ptrCast(@alignCast(context.?));
    try std.Io.File.stdout().writeStreamingAll(io.*, name);
    try std.Io.File.stdout().writeStreamingAll(io.*, "\n");
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "--build-info")) {
        const info = "mode=" ++ @tagName(@import("builtin").mode) ++ " inspector=" ++ (if (@import("inspector.zig").enabled) "true" else "false") ++ "\n";
        return std.Io.File.stdout().writeStreamingAll(init.io, info);
    }
    const options = Options.parse(args[1..]) catch |err| {
        std.debug.print("{s}", .{usage});
        return err;
    };
    if (options.operation == .help) return std.Io.File.stdout().writeStreamingAll(init.io, usage);
    if (options.operation == .run and @import("builtin").mode == .debug) return error.ReleaseBenchmarkRequired;
    const vars = init.environ_map;
    try options.run(init.io, .{
        .environment = try env.parse(vars.get("SEED"), vars.get("ITERATIONS")),
        .mode = if (options.operation == .list) .wall_time else try bench.Mode.parse(vars.get("BENCH_MEASUREMENT")),
    });
}

test "bench CLI checks argument combinations before opening devices" {
    const t = std.testing;
    const o = try Options.parse(&.{ "--smoke", "--filter", "scroll", "--suite", "tree", "--cpu" });
    try t.expect(o.suite == .tree and o.renderer == .cpu and o.operation == .smoke);
    try t.expectEqualStrings("scroll", o.filter.?);
    try t.expect(!o.exact);
    const exact = try Options.parse(&.{ "--exact", "name", "--suite", "real" });
    try t.expect(exact.exact);
    try t.expectEqualStrings("name", exact.filter.?);
    try t.expectError(error.DuplicateArgument, Options.parse(&.{ "--filter", "abc", "--exact", "def" }));
    try t.expectError(error.MissingValue, Options.parse(&.{"--exact"}));
    try t.expectError(error.ConflictingArguments, Options.parse(&.{ "--list", "--smoke" }));
    try t.expectError(error.UnknownSuite, Options.parse(&.{ "--suite", "typo" }));
    try t.expectError(error.NativeRendererRequired, Options.parse(&.{ "--suite", "real", "--cpu" }));
    try t.expectError(error.MissingValue, Options.parse(&.{"--filter"}));
}

test "bench CLI enumerates the tree suite without opening a display" {
    const Count = struct {
        n: usize = 0,
        fn add(raw: ?*anyopaque, name: String) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try std.testing.expect(name.len > 0);
            self.n += 1;
        }
    };
    var count = Count{};
    try tree.runSelected(std.testing.io, .{ .environment = .{} }, .{ .list = Count.add, .list_context = &count });
    try std.testing.expectEqual(313, count.n);
}
test {
    _ = core;
    _ = tree;
    _ = real;
}
