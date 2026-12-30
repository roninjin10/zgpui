//! Production-mode differential checks. In particular SumTree uses its
//! shipping fan-out here, in addition to the smaller fan-out in zig test.
const std = @import("std");
const g = @import("geometry.zig");
const p = @import("window_pointer.zig");
const native = @import("native_view.zig");
const scroll = @import("verification/scroll.zig");

fn verifyHits(init: std.process.Init) !void {
    const cursor = g.point(g.px(5), g.px(5));
    const inside = g.Bounds(g.Pixels).init(.{}, g.size(g.px(10), g.px(10)));
    const outside = g.Bounds(g.Pixels).init(g.point(g.px(20), g.px(20)), inside.size);
    var buffer: [16384]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try out.interface.writeAll("length,pattern,ids,hover\n");
    var record: p.PointerRecord = .{};
    defer record.hitboxes.deinit(init.gpa);
    var test_hits: p.HitTest = .{};
    defer test_hits.deinit(init.gpa);
    var scratch: [5]p.HitboxId = undefined;
    var count: usize = 1;
    for (0..6) |n| {
        try record.hitboxes.resize(init.gpa, n);
        for (0..count) |pattern| {
            var rest = pattern;
            for (0..n) |i| {
                const digit = rest % 6;
                rest /= 6;
                // Exercise both a clipped hit and a geometric miss.
                record.hitboxes.items[n - i - 1] = .{
                    .id = .{ .value = i + 1 },
                    .bounds = if (digit < 3 and i % 2 == 0) outside else inside,
                    .content_mask = .{ .bounds = if (digit < 3 and i % 2 == 1) outside else inside },
                    .behavior = switch (digit % 3) {
                        0 => .normal,
                        1 => .block_mouse,
                        else => .block_mouse_except_scroll,
                    },
                };
            }
            try test_hits.update(init.gpa, record.hitboxes.items, cursor);
            // Frame.hitTest borrows only the recorded hitboxes and scratch.
            const frame: native.Frame = .{ .window = undefined, .hitboxes = record.hitboxes };
            const from_frame = frame.hitTest(cursor, &scratch);
            if (!test_hits.eql(&from_frame)) return error.NativeCutoffMismatch;
            for (record.hitboxes.items) |hit| {
                if (record.isHoveredAt(hit.id, cursor) != test_hits.isHovered(hit.id, null, false))
                    return error.DirectHoverMismatch;
                if (test_hits.isHovered(hit.id, null, true) or !test_hits.isHovered(hit.id, hit.id, true))
                    return error.CaptureMismatch;
            }
            var ids: u64 = 0;
            for (test_hits.ids) |id| ids = ids * 10 + id.value;
            try out.interface.print("{d},{d},{d},{d}\n", .{ n, pattern, ids, test_hits.hover_hitbox_count });
            try test_hits.update(init.gpa, record.hitboxes.items, null);
            if (test_hits.ids.len != 0 or test_hits.hover_hitbox_count != 0) return error.MissingPointerMismatch;
        }
        count *= 6;
    }
    try out.interface.flush();
}

fn campaign(seed: u64, traces: usize) !void {
    if (traces == 0) return error.EmptyCampaign;
    var random = std.Random.DefaultPrng.init(seed);
    var coverage: u16 = 0;
    var bytes: [scroll.trace_limit]u8 = undefined;
    for (0..traces) |i| {
        random.random().bytes(&bytes);
        for (0..(bytes.len - 1) / 4) |j| coverage |= @as(u16, 1) << @truncate(bytes[1 + j * 4]);
        errdefer std.debug.print("seed {d}, trace {d}, replay with zig build verify-run -- replay {x}\n", .{ seed, i, &bytes });
        try scroll.replay(&bytes);
    }
    if (coverage != 0xffff) return error.IncompleteOpcodeCoverage;
    std.debug.print("scroll seed {d}, {d} traces, {d} transitions, all 16 opcodes\n", .{ seed, traces, traces * ((bytes.len - 1) / 4) });
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "hits")) return verifyHits(init);
    if (args.len == 4 and std.mem.eql(u8, args[1], "campaign"))
        return campaign(try std.fmt.parseInt(u64, args[2], 0), try std.fmt.parseInt(usize, args[3], 0));
    if (args.len == 3 and std.mem.eql(u8, args[1], "replay")) {
        var bytes: [scroll.trace_limit]u8 = undefined;
        if (args[2].len > 2 * bytes.len) return error.TraceTooLong;
        return scroll.replay(try std.fmt.hexToBytes(&bytes, args[2]));
    }
    return error.ExpectedHitsCampaignOrReplay;
}
