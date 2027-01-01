//! Command-line comparison. Zig rewrite under Apache-2.0 of
//! crates/gpui_visual_tests/src/bin/compare_scenes.rs. No renderer dependency.
const std = @import("std");
const compare = @import("compare.zig");
const Str = []const u8;
const Dir = std.Io.Dir;

pub const Options = struct {
    baseline: Str,
    current: Str,
    out: Str,
    exact_images: ?usize = null,
    pub fn parse(args: []const Str) !Options {
        var baseline: ?Str = null;
        var current: ?Str = null;
        var out: ?Str = null;
        var exact_images: ?usize = null;
        var i: usize = 0;
        while (i < args.len) : (i += 2) {
            const option = args[i];
            if (std.mem.eql(u8, option, "--exact-images")) {
                if (i + 1 == args.len) return error.MissingValue;
                exact_images = try std.fmt.parseUnsigned(usize, args[i + 1], 10);
                if (exact_images == 0) return error.EmptyCatalog;
                continue;
            }
            const dest = if (std.mem.eql(u8, option, "--baseline")) &baseline else if (std.mem.eql(u8, option, "--current")) &current else if (std.mem.eql(u8, option, "--out")) &out else return error.UnknownArgument;
            if (i + 1 == args.len) return error.MissingValue;
            dest.* = args[i + 1];
        }
        return .{ .baseline = baseline orelse return error.BaselineRequired, .current = current orelse return error.CurrentRequired, .out = out orelse return error.OutRequired, .exact_images = exact_images };
    }
};
fn footer(a: std.mem.Allocator, env: *const std.process.Environ.Map) !Str {
    const server = env.get("GITHUB_SERVER_URL") orelse return "";
    const repo = env.get("GITHUB_REPOSITORY") orelse return "";
    const run_id = env.get("GITHUB_RUN_ID") orelse return "";
    return std.fmt.allocPrint(a, "Download the visual artifacts from [this run]({s}/{s}/actions/runs/{s}) to inspect the reference, captures and differences.", .{ server, repo, run_id });
}
fn run(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    const opts = try Options.parse(args[1..]);
    const root = Dir.cwd();
    const current = try root.openDir(io, opts.current, .{});
    current.close(io);
    const out = try root.createDirPathOpen(io, opts.out, .{});
    defer out.close(io);
    var report = if (opts.exact_images) |count|
        try compare.compareExactRenderSets(init.gpa, io, root, opts.baseline, opts.current, opts.out, count)
    else
        try compare.compareRenderSets(init.gpa, io, root, opts.baseline, opts.current, opts.out, .{});
    defer report.deinit();
    try out.writeFile(io, .{ .sub_path = "report.json", .data = try std.json.Stringify.valueAlloc(a, report, .{ .whitespace = .indent_2 }) });
    try out.writeFile(io, .{ .sub_path = "report.md", .data = try report.toMarkdown(a, try footer(a, init.environ_map)) });
    try std.Io.File.stdout().writeStreamingAll(io, try report.toMarkdown(a, ""));
    return if (report.failed()) 1 else 0;
}
/// 0 passes, 1 indicates visual differences, 2 means comparison failed.
pub fn main(init: std.process.Init) u8 {
    return run(init) catch |err| {
        std.debug.print("error: {s}\nusage: compare_scenes --baseline DIR --current DIR --out DIR [--exact-images COUNT]\n", .{@errorName(err)});
        return 2;
    };
}
test "visual comparison CLI requires three directories and rejects unknown options" {
    const t = std.testing;
    try t.expectError(error.BaselineRequired, Options.parse(&.{}));
    try t.expectError(error.UnknownArgument, Options.parse(&.{"--other"}));
    try t.expectError(error.MissingValue, Options.parse(&.{"--current"}));
    const opts = try Options.parse(&.{ "--current", "b", "--baseline", "a", "--out", "c", "--out", "d" });
    try t.expectEqualStrings("d", opts.out);
    try t.expect(opts.exact_images == null);
    try t.expectError(error.EmptyCatalog, Options.parse(&.{ "--exact-images", "0" }));
    const exact = try Options.parse(&.{ "--current", "b", "--exact-images", "174", "--baseline", "a", "--out", "c" });
    try t.expectEqual(174, exact.exact_images.?);
}
