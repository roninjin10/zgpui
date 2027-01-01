//! Standalone completion benchmark. See tools/benchmarks/README.md.
//! Output columns: chord count, blocked prefix, result count, ns/query.
const std = @import("std");
const km = @import("keymap");

pub fn main(init: std.process.Init) !void {
    const a = std.heap.smp_allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const setup = arena.allocator();
    const stack = [_]km.KeyContext{ try .parse(setup, "Workspace"), try .parse(setup, "Pane"), try .parse(setup, "Editor mode=full") };
    const prefix = try km.KeyBinding.init(setup, "ctrl-k", .unit("bench::Run"), "Editor");
    // A fourth of the chords are disabled. The remaining 256 unrelated
    // bindings model a larger keymap without increasing the completion set.
    for ([_]usize{ 8, 64, 256 }) |count| {
        var map = km.Keymap.init(a);
        defer map.deinit();
        for (0..count) |i| {
            const key = try std.fmt.allocPrint(setup, "ctrl-k k{d}", .{i});
            const binding = try km.KeyBinding.init(setup, key, .unit("bench::Open"), "Pane > Editor && mode == full");
            try map.addBindings(&.{binding});
            if (i % 4 == 0) try map.addBindings(&.{try km.KeyBinding.init(setup, key, .noAction(), "Editor")});
        }
        for (0..256) |_| try map.addBindings(&.{try km.KeyBinding.init(setup, "ctrl-j x", .unit("bench::Other"), null)});
        for ([_]bool{ false, true }) |masked| {
            if (masked) try map.addBindings(&.{prefix});
            const n = if (count == 8) @as(usize, 500) else if (count == 64) @as(usize, 100) else @as(usize, 20);
            const expected = if (masked) 0 else count - count / 4;
            for (0..2) |pass| {
                const start = std.Io.Timestamp.now(init.io, .awake);
                for (0..n) |_| {
                    const result = try map.possibleNextBindingsForInput(a, &.{prefix.keystrokes[0].inner}, &stack);
                    defer a.free(result);
                    if (result.len != expected) return error.WrongCount;
                    for (result, 0..) |b, j| {
                        // Registration order is reversed, skipping every fourth
                        // chord and accounting for inserted disabling entries.
                        const i = count - 1 - j - j / 3;
                        if (b != &map.bindings()[i + 1 + i / 4]) return error.WrongOrder;
                    }
                }
                const elapsed = start.durationTo(std.Io.Timestamp.now(init.io, .awake));
                if (pass == 1) std.debug.print("{d} {} {d} {d}\n", .{ count, masked, expected, @divTrunc(elapsed.nanoseconds, n) });
            }
        }
    }
}
