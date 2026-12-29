//! Dependency-free Zig rewrite under Apache-2.0 of
//! crates/sum_tree/src/property_test.rs. Supply a seeded std.Random and a
//! generator fn(std.Random) T (or stateful call method) for replayable cases.
const std = @import("std");
const tr = @import("traits.zig");

/// Inclusive size range, including the empty sequence by default.
pub const SizeRange = struct { min: usize = 0, max: usize = 99 };

/// Generate a contextless tree with the default size distribution.
pub fn arbitrary(comptime Tree: type, a: std.mem.Allocator, random: std.Random, generate: anytype) !Tree {
    return sumTree(Tree, a, random, generate, .{}, {});
}

/// Generate a packed tree. Generator results are borrowed, as in fromIter.
pub fn sumTree(comptime Tree: type, a: std.mem.Allocator, random: std.Random, generate: anytype, size: SizeRange, cx: Tree.Context) !Tree {
    if (size.min > size.max) return error.InvalidSizeRange;
    const Input = struct {
        left: usize,
        rng: std.Random,
        generator: tr.callable(@TypeOf(generate)),

        pub fn next(it: *@This()) ?Tree.Item {
            if (it.left == 0) return null;
            it.left -= 1;
            return tr.invoke(it.generator, .{it.rng});
        }
    };
    var input = Input{ .left = random.intRangeAtMost(usize, size.min, size.max), .rng = random, .generator = generate };
    return Tree.fromIter(a, &input, cx);
}

/// Minimize a failing sequence by deleting successively smaller runs while
/// preserving the lower size bound. The predicate receives a borrowed tree.
/// The original case remains available for replay, even on allocation failure.
pub fn shrink(comptime Tree: type, original: *const Tree, min: usize, cx: Tree.Context, stillFails: anytype) !Tree {
    if (min > original.len()) return error.InvalidSizeRange;
    const a = original.allocator;
    var best = original.clone();
    errdefer best.deinit();
    const work = try a.alloc(Tree.Item, original.len());
    defer a.free(work);
    var width = best.len() - min;
    while (width > 0) : (width /= 2) {
        var start: usize = 0;
        while (width <= best.len() - min and start <= best.len() - width) {
            var it = best.iter();
            var i: usize = 0;
            while (it.next()) |item| : (i += 1) {
                if (i < start) work[i] = item.*;
                if (i >= start + width) work[i - width] = item.*;
            }
            var candidate = try Tree.fromSlice(a, work[0 .. best.len() - width], cx);
            if (tr.invoke(stillFails, .{@as(*const Tree, &candidate)})) {
                best.deinit();
                best = candidate;
            } else {
                candidate.deinit();
                start += width;
            }
        }
    }
    return best;
}
