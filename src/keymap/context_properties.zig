//! Predicate properties adapted from GPUI's keymap/property_tests.rs (Apache-2.0).
const std = @import("std");
const context = @import("context.zig");
const Predicate = context.KeyBindingContextPredicate;
const Node = Predicate.Node;
const KeyContext = context.KeyContext;
const testing = std.testing;

// Bit i represents a match at depth i + 1. Unlike the runtime evaluator,
// construct the entire set using intersection, union and suffix translation.
fn depths(node: *const Node, stack: []const KeyContext) u8 {
    const all = (@as(u8, 1) << @intCast(stack.len)) - 1;
    return switch (node.*) {
        .identifier, .equal => blk: {
            var result: u8 = 0;
            for (stack, 0..) |ctx, i| {
                const matches = switch (node.*) {
                    .identifier => |name| ctx.contains(name),
                    .equal => |eq| std.mem.eql(u8, ctx.get(eq.key) orelse continue, eq.value),
                    else => unreachable,
                };
                if (matches) result |= @as(u8, 1) << @intCast(i);
            }
            break :blk result;
        },
        .negate => |inner| if (depths(inner, stack) == 0) all else 0,
        .not_equal => |eq| if (depths(&.{ .equal = eq }, stack) == 0) all else 0,
        .both => |pair| depths(pair.left, stack) & depths(pair.right, stack),
        .either => |pair| depths(pair.left, stack) | depths(pair.right, stack),
        .descendant => |pair| blk: {
            var parents = depths(pair.left, stack);
            var result: u8 = 0;
            while (parents != 0) : (parents &= parents - 1) {
                const cut = @ctz(parents) + 1;
                result |= depths(pair.right, stack[cut..]) << @intCast(cut);
            }
            break :blk result;
        },
    };
}

const names = [_][]const u8{ "a", "b" };
const values = [_][]const u8{ "x", ">" };

fn generate(a: std.mem.Allocator, random: std.Random, levels: usize) !*const Node {
    const n = try a.create(Node);
    const name = names[random.uintLessThan(usize, names.len)];
    const value = values[random.uintLessThan(usize, values.len)];
    const choice = random.uintLessThan(u8, if (levels == 0) 3 else 7);
    n.* = switch (choice) {
        0 => .{ .identifier = name },
        1 => .{ .equal = .{ .key = name, .value = value } },
        2 => .{ .not_equal = .{ .key = name, .value = value } },
        3 => .{ .negate = try generate(a, random, levels - 1) },
        else => blk: {
            const pair = Predicate.Pair{
                .left = try generate(a, random, levels - 1),
                .right = try generate(a, random, levels - 1),
            };
            break :blk switch (choice) {
                4 => .{ .both = pair },
                5 => .{ .either = pair },
                else => .{ .descendant = pair },
            };
        },
    };
    return n;
}

test "generated predicate depths, compact syntax and shortcut suppression agree with a set model" {
    var prng = std.Random.DefaultPrng.init(0x47505549);
    const random = prng.random();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (0..1000) |i| {
        _ = arena.reset(.retain_capacity);
        var contexts: [5]KeyContext = @splat(.{});
        const stack = contexts[0..random.uintLessThan(usize, contexts.len + 1)];
        for (stack) |*ctx| {
            for (names) |name| switch (random.uintLessThan(u8, 4)) {
                0 => {},
                1 => try ctx.add(a, name),
                2, 3 => |v| try ctx.set(a, name, values[v - 2]),
                else => unreachable,
            };
        }
        const root = try generate(a, random, 4);
        const built = try Predicate.fromNode(a, root);
        const text = try std.fmt.allocPrint(a, "{f}", .{built});
        errdefer std.debug.print("predicate case {d}: {s}\n", .{ i, text });
        const spaced = try Predicate.parse(a, text);
        const compact = try Predicate.parse(a, try std.mem.replaceOwned(u8, a, text, " ", ""));
        try testing.expect(spaced.eql(compact));
        const set = depths(root, stack);
        const deepest: ?usize = if (set == 0) null else 8 - @clz(set);
        for ([_]Predicate{ built, spaced, compact }) |p| {
            try testing.expectEqual(deepest, p.depthOf(stack));
            try testing.expectEqual(deepest == stack.len, p.eval(stack));
        }

        const other = try generate(a, random, 3);
        const child = Node{ .descendant = .{ .left = other, .right = root } };
        const narrow = Node{ .both = .{ .left = other, .right = root } };
        const wide = Node{ .either = .{ .left = other, .right = root } };
        for ([_]*const Node{ root, root, root, &wide }, [_]*const Node{ other, &child, &narrow, &child }) |sup, sub| {
            if (sup.isSuperset(sub) and depths(sub, stack) != 0) try testing.expect(depths(sup, stack) != 0);
        }
    }
}
