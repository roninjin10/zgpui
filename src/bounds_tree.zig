//! Zig rewrite under Apache-2.0 of crates/gpui/src/scene/bounds_tree.rs
//! and PrimitiveKind from crates/gpui/src/scene.rs in zed-industries/gpui
//! at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Scene can re-export PrimitiveKind directly. Own one BoundsTree per scene,
//! initialized with BoundsTree.init(allocator), and defer tree.deinit().
//! In paint order, pass clipped geometry.Bounds(geometry.ScaledPixels) to
//! `try tree.insert(bounds, kind, kind.maxSharedKind())`. For a whole layer,
//! use its greatest kind and the least of its members' maxSharedKind values.
//! The returned u32 is the draw order. Call clear() between frames to reuse
//! the page allocations.

const std = @import("std");
const geometry = @import("geometry.zig");
const Allocator = std.mem.Allocator;
const ScaledBounds = geometry.Bounds(geometry.ScaledPixels);
const assert = std.debug.assert;

/// Kinds sharing a draw order are rendered in this sequence, from back to
/// front. The enum values also form the low byte of the tree's sort keys.
pub const PrimitiveKind = enum(u8) {
    shadow,
    quad,
    path,
    underline,
    monochrome_sprite,
    subpixel_sprite,
    polychrome_sprite,
    surface,
    native_view,

    pub const default: PrimitiveKind = .quad;

    pub fn min(a: PrimitiveKind, b: PrimitiveKind) PrimitiveKind {
        return if (@backingInt(a) < @backingInt(b)) a else b;
    }

    pub fn max(a: PrimitiveKind, b: PrimitiveKind) PrimitiveKind {
        return if (@backingInt(a) > @backingInt(b)) a else b;
    }

    /// Sprites of one kind may be reordered by atlas texture. Overlapping
    /// sprites of that kind must therefore have different draw orders.
    pub fn maxSharedKind(self: PrimitiveKind) PrimitiveKind {
        return switch (self) {
            .monochrome_sprite => .underline,
            .subpixel_sprite => .monochrome_sprite,
            .polychrome_sprite => .subpixel_sprite,
            .shadow, .quad, .path, .underline, .surface, .native_view => self,
        };
    }
};

const page_capacity = 8;
const split_left_len = 4;
const tier_count = 3;
const large_tier_min_fraction = 0.25;
const medium_tier_min_fraction = 0.0625;

/// There are at most 2^31 leaf pages per tier. At depth d >= 1, the root
/// has at least two children and every other internal page has at least
/// four, requiring at least 2 * 4^(d - 1) leaves. Thus both traversals can
/// keep their entire path on the stack, even at the page index limit.
const max_depth = 16;
const page_limit = 1 << 31;

fn checkPageLimit(current: usize, additional: usize) error{PageLimitExceeded}!void {
    if (additional > page_limit - current) return error.PageLimitExceeded;
}

const NodeId = packed struct(u32) {
    index: u31,
    leaf: bool,
};

/// Ordering zero is reserved for an unsuccessful search.
const Key = u64;

inline fn makeKey(ordering: u32, kind: PrimitiveKind) Key {
    return (@as(Key, ordering) << 8) | @backingInt(kind);
}

inline fn keyOrdering(key: Key) u32 {
    return @intCast(key >> 8);
}

/// The sign bit sorts negative values first. Invert their remaining bits
/// to reverse their order. Applying the same operation decodes the result.
inline fn totalOrderBits(bits: i32) i32 {
    return bits ^ ((bits >> 31) & 0x7fff_ffff);
}

inline fn encode(value: geometry.ScaledPixels) i32 {
    return totalOrderBits(@bitCast(value.bits()));
}

inline fn decode(key: i32) f32 {
    return @bitCast(totalOrderBits(key));
}

fn heuristicExtent(low: i32, high: i32) f32 {
    const length = decode(high) - decode(low);
    return if (length > 0) length else 0;
}

/// Center keys use raw float total order, including signed zeros and NaNs.
fn centerKey(low: i32, high: i32) i32 {
    const center = decode(low) * 0.5 + decode(high) * 0.5;
    return totalOrderBits(@bitCast(center));
}

/// Store exact encoded corners so successive unions never round an edge
/// inward. Negative extents retain their original corner order.
const NodeBounds = struct {
    min_x: i32,
    min_y: i32,
    max_x: i32,
    max_y: i32,

    inline fn fromBounds(b: ScaledBounds) NodeBounds {
        // Encode four corners together. Only -0 needs canonicalization,
        // and comparing the raw bits leaves every NaN payload intact.
        const Corners = @Vector(4, i32);
        const values = @Vector(4, f32){ b.left().value, b.top().value, b.right().value, b.bottom().value };
        const raw: Corners = @bitCast(values);
        const negative_zero: Corners = @splat(std.math.minInt(i32));
        const bits = @select(i32, raw == negative_zero, @as(Corners, @splat(0)), raw);
        const keys = bits ^ ((bits >> @splat(31)) & @as(Corners, @splat(0x7fff_ffff)));
        return .{ .min_x = keys[0], .min_y = keys[1], .max_x = keys[2], .max_y = keys[3] };
    }

    inline fn halfPerimeter(self: NodeBounds) f32 {
        if ((self.min_x | self.min_y | self.max_x | self.max_y) >= 0) {
            const w = @as(f32, @bitCast(self.max_x)) - @as(f32, @bitCast(self.min_x));
            const h = @as(f32, @bitCast(self.max_y)) - @as(f32, @bitCast(self.min_y));
            return (if (w > 0) w else 0) + (if (h > 0) h else 0);
        }
        return heuristicExtent(self.min_x, self.max_x) + heuristicExtent(self.min_y, self.max_y);
    }

    inline fn intersects(self: NodeBounds, other: NodeBounds) bool {
        return self.min_x < other.max_x and self.max_x > other.min_x and
            self.min_y < other.max_y and self.max_y > other.min_y;
    }

    /// Every query intersecting inner must then intersect self, including
    /// when either rectangle has zero or negative width or height.
    inline fn contains(self: NodeBounds, inner: NodeBounds) bool {
        return self.min_x <= inner.min_x and inner.max_x <= self.max_x and
            self.min_y <= inner.min_y and inner.max_y <= self.max_y;
    }

    inline fn unite(self: NodeBounds, other: NodeBounds) NodeBounds {
        return .{
            .min_x = @min(self.min_x, other.min_x),
            .min_y = @min(self.min_y, other.min_y),
            .max_x = @max(self.max_x, other.max_x),
            .max_y = @max(self.max_y, other.max_y),
        };
    }
};

const IntLanes = @Vector(page_capacity, i32);
const FloatLanes = @Vector(page_capacity, f32);
const Matches = @Vector(page_capacity, bool);

inline fn broadcast(value: i32) IntLanes {
    return @splat(value);
}

inline fn totalOrderLanes(bits: IntLanes) IntLanes {
    return bits ^ ((bits >> @splat(31)) & broadcast(0x7fff_ffff));
}

inline fn decodeLanes(keys: IntLanes) FloatLanes {
    return @bitCast(totalOrderLanes(keys));
}

inline fn extentLanes(low: IntLanes, high: IntLanes, comptime has_negative: bool) FloatLanes {
    const length = if (has_negative)
        decodeLanes(high) - decodeLanes(low)
    else
        @as(FloatLanes, @bitCast(high)) - @as(FloatLanes, @bitCast(low));
    const zero: FloatLanes = @splat(0);
    return @select(f32, length > zero, length, zero);
}

/// Combine all four tests in SIMD lanes before packing a single bit mask.
inline fn slotMask(left: Matches, right: Matches, top: Matches, bottom: Matches) u8 {
    const none: Matches = @splat(false);
    const x = @select(bool, left, right, none);
    const y = @select(bool, top, bottom, none);
    const bits = @select(bool, x, y, none);
    const arch = @import("builtin").target.cpu.arch;
    if (arch == .aarch64 or arch == .aarch64_be) {
        // NEON can add the selected powers of two in one vector register.
        // Assigning weights by lane also fixes the bit order on big endian.
        const Weights = @Vector(page_capacity, u16);
        const weights = Weights{ 1, 2, 4, 8, 16, 32, 64, 128 };
        return @intCast(@reduce(.Add, @select(u16, bits, weights, @as(Weights, @splat(0)))));
    }
    const mask: u8 = @bitCast(bits);
    return if (arch.endian() == .big) @bitReverse(mask) else mask;
}

/// Each aligned coordinate array spans two 128-bit SIMD registers. Keep
/// unused lanes initialized because every mask reads the entire page.
const BoundsLanes = struct {
    min_x: [page_capacity]i32 align(16) = @splat(0),
    min_y: [page_capacity]i32 align(16) = @splat(0),
    max_x: [page_capacity]i32 align(16) = @splat(0),
    max_y: [page_capacity]i32 align(16) = @splat(0),

    inline fn get(self: *const BoundsLanes, slot: usize) NodeBounds {
        return .{
            .min_x = self.min_x[slot],
            .min_y = self.min_y[slot],
            .max_x = self.max_x[slot],
            .max_y = self.max_y[slot],
        };
    }

    inline fn set(self: *BoundsLanes, slot: usize, b: NodeBounds) void {
        self.min_x[slot] = b.min_x;
        self.min_y[slot] = b.min_y;
        self.max_x[slot] = b.max_x;
        self.max_y[slot] = b.max_y;
    }

    inline fn intersectionMask(self: *const BoundsLanes, q: NodeBounds) u8 {
        return slotMask(
            @as(IntLanes, self.min_x) < broadcast(q.max_x),
            @as(IntLanes, self.max_x) > broadcast(q.min_x),
            @as(IntLanes, self.min_y) < broadcast(q.max_y),
            @as(IntLanes, self.max_y) > broadcast(q.min_y),
        );
    }

    inline fn containedMask(self: *const BoundsLanes, outer: NodeBounds) u8 {
        return slotMask(
            @as(IntLanes, self.min_x) >= broadcast(outer.min_x),
            @as(IntLanes, self.max_x) <= broadcast(outer.max_x),
            @as(IntLanes, self.min_y) >= broadcast(outer.min_y),
            @as(IntLanes, self.max_y) <= broadcast(outer.max_y),
        );
    }
};

inline fn highestSlot(mask: u8) u3 {
    assert(mask != 0);
    return @intCast(7 - @clz(mask));
}

const LeafPage = Page(void);
const InternalPage = Page(NodeId);
const Split = struct { left: InternalPage.Entry, right: InternalPage.Entry };

/// A leaf stores individual bounds. Each internal slot holds a child ID,
/// a covering rectangle and that child's exact maximum key. Keys ascend
/// within each page, so a single bit scan finds the best intersecting slot.
fn Page(comptime Child: type) type {
    return struct {
        const Self = @This();
        const Entry = struct {
            bounds: NodeBounds,
            key: Key,
            child: Child,
        };

        lanes: BoundsLanes = .{},
        keys: [page_capacity]Key = undefined,
        children: [page_capacity]Child = undefined,
        len: u8 = 0,
        // The low len bits are set. One padding byte saves rebuilding the
        // mask every time a traversal visits this page.
        used_mask: u8 = 0,

        fn isFull(self: *const Self) bool {
            return self.len == page_capacity;
        }

        fn maxKey(self: *const Self) Key {
            return self.keys[self.len - 1];
        }

        inline fn intersectionMask(self: *const Self, query: NodeBounds) u8 {
            return self.lanes.intersectionMask(query) & self.used_mask;
        }

        fn bounds(self: *const Self) NodeBounds {
            var result = self.lanes.get(0);
            for (1..self.len) |slot| result = result.unite(self.lanes.get(slot));
            return result;
        }

        fn summary(self: *const Self, index: usize) InternalPage.Entry {
            return .{
                .bounds = self.bounds(),
                .key = self.maxKey(),
                .child = .{ .index = @intCast(index), .leaf = Child == void },
            };
        }

        inline fn entry(self: *const Self, slot: usize) Entry {
            return .{ .bounds = self.lanes.get(slot), .key = self.keys[slot], .child = self.children[slot] };
        }

        inline fn set(self: *Self, slot: usize, item: Entry) void {
            self.lanes.set(slot, item.bounds);
            self.keys[slot] = item.key;
            self.children[slot] = item.child;
        }

        /// Move only the intervening entries. Strict comparisons retain
        /// the relative order of ties during both updates and appends.
        fn putSorted(self: *Self, start: usize, item: Entry) void {
            var slot = start;
            while (slot > 0 and self.keys[slot - 1] > item.key) : (slot -= 1) {
                self.set(slot, self.entry(slot - 1));
            }
            while (slot + 1 < self.len and self.keys[slot + 1] < item.key) : (slot += 1) {
                self.set(slot, self.entry(slot + 1));
            }
            self.set(slot, item);
        }

        fn update(self: *Self, slot: usize, b: NodeBounds, key: Key) void {
            self.putSorted(slot, .{ .bounds = b, .key = key, .child = self.children[slot] });
        }

        inline fn push(self: *Self, item: Entry) void {
            assert(!self.isFull());
            var slot: usize = self.len;
            self.len += 1;
            self.used_mask = (self.used_mask << 1) | 1;
            while (slot > 0 and self.keys[slot - 1] > item.key) : (slot -= 1) {
                self.set(slot, self.entry(slot - 1));
            }
            self.set(slot, item);
        }

        /// Split nine entries by center on the longer axis. The caller
        /// reserves every possible sibling on the path before editing it.
        /// Keeping the sort out of line avoids reserving its scratch
        /// space on the common insertion path.
        noinline fn split(pages: *std.ArrayList(Self), index: usize, extra: Entry) Split {
            const left = &pages.items[index];
            assert(left.isFull());
            // Only full pages split, so every lane belongs in these reductions.
            const overall = extra.bounds.unite(.{
                .min_x = @reduce(.Min, @as(IntLanes, left.lanes.min_x)),
                .min_y = @reduce(.Min, @as(IntLanes, left.lanes.min_y)),
                .max_x = @reduce(.Max, @as(IntLanes, left.lanes.max_x)),
                .max_y = @reduce(.Max, @as(IntLanes, left.lanes.max_y)),
            });
            const width = heuristicExtent(overall.min_x, overall.max_x);
            const height = heuristicExtent(overall.min_y, overall.max_y);
            const vertical = height > width;
            const low: IntLanes = if (vertical) left.lanes.min_y else left.lanes.min_x;
            const high: IntLanes = if (vertical) left.lanes.max_y else left.lanes.max_x;
            const scale: FloatLanes = @splat(0.5);
            const raw: IntLanes = @bitCast(decodeLanes(low) * scale + decodeLanes(high) * scale);
            const positions: [page_capacity]i32 = totalOrderLanes(raw);
            const b = extra.bounds;
            const last = if (vertical) centerKey(b.min_y, b.max_y) else centerKey(b.min_x, b.max_x);

            // Sort indices, moving each entry's rectangle and child only
            // once into its destination. Bias signed center keys before
            // appending the source slot as a stable tie breaker.
            var centers: [page_capacity + 1]u64 = undefined;
            for (positions ++ [_]i32{last}, 0..) |center, i| {
                const biased = @as(u32, @bitCast(center)) ^ 0x8000_0000;
                const key = (@as(u64, biased) << 32) | i;
                var j = i;
                while (j > 0 and centers[j - 1] > key) : (j -= 1) {
                    centers[j] = centers[j - 1];
                }
                centers[j] = key;
            }

            // Snapshot before rewriting the original page. The reserved
            // sibling cannot relocate pages or invalidate left.
            var entries: [page_capacity + 1]Entry = undefined;
            for (0..page_capacity) |i| entries[i] = left.entry(i);
            entries[page_capacity] = extra;
            const right_index = pages.items.len;
            const right = pages.addOneAssumeCapacity();
            right.* = .{};
            return .{
                .left = left.writePartition(index, &entries, centers[0..split_left_len]),
                .right = right.writePartition(right_index, &entries, centers[split_left_len..]),
            };
        }

        /// Sort a center-ordered partition by draw key, keeping the center
        /// order for ties. A key uses 40 bits, so four spare bits easily
        /// hold the source slot (0 through 8) during the sort.
        inline fn writePartition(self: *Self, index: usize, entries: *const [page_capacity + 1]Entry, partition: anytype) InternalPage.Entry {
            var sorted: [partition.len]u64 = undefined;
            var cover: NodeBounds = undefined;
            for (partition, 0..) |center, i| {
                const slot: u32 = @truncate(center);
                const item = entries[slot];
                cover = if (i == 0) item.bounds else cover.unite(item.bounds);
                var j = i;
                while (j > 0 and sorted[j - 1] >> 4 > item.key) : (j -= 1) {
                    sorted[j] = sorted[j - 1];
                }
                sorted[j] = (item.key << 4) | slot;
            }
            self.len = partition.len;
            self.used_mask = (1 << partition.len) - 1;
            for (sorted, 0..) |key, slot| self.set(slot, entries[@as(u4, @truncate(key))]);
            return .{
                .bounds = cover,
                .key = self.maxKey(),
                .child = .{ .index = @intCast(index), .leaf = Child == void },
            };
        }
    };
}

/// Only the first contained slot needs checking. If its key is too high,
/// so is every later key. We only attempt replacement in this leaf.
fn subsumedSlot(page: *const LeafPage, outer: NodeBounds, key: Key) ?usize {
    const mask = page.lanes.containedMask(outer) & page.used_mask;
    if (mask == 0) return null;
    const slot = @ctz(mask);
    return if (page.keys[slot] <= key) slot else null;
}

/// Choose the smallest increase in half perimeter, then the smaller
/// existing perimeter. Ties and unordered comparisons favor the first slot.
fn chooseSubtree(page: *const InternalPage, b: NodeBounds) u3 {
    const lanes = &page.lanes;
    const min_x: IntLanes = lanes.min_x;
    const min_y: IntLanes = lanes.min_y;
    const max_x: IntLanes = lanes.max_x;
    const max_y: IntLanes = lanes.max_y;
    // A unique containing child needs no growth. Multiple containers still
    // compete on perimeter. Inactive lanes may hold stale bounds after splits.
    const containing = slotMask(
        min_x <= broadcast(b.min_x),
        max_x >= broadcast(b.max_x),
        min_y <= broadcast(b.min_y),
        max_y >= broadcast(b.max_y),
    ) & page.used_mask;
    if (@popCount(containing) == 1) return @intCast(@ctz(containing));

    // The total-order transform is the identity for every nonnegative
    // bit pattern. Check all signs together, including inverted extents,
    // before reinterpreting the common positive-only page as floats.
    const signs = min_x | min_y | max_x | max_y;
    if ((@reduce(.Min, signs) | b.min_x | b.min_y | b.max_x | b.max_y) < 0) {
        @branchHint(.unlikely);
        return chooseSubtreeSigned(page.len, b, min_x, min_y, max_x, max_y);
    }
    return chooseSubtreeImpl(page.len, b, min_x, min_y, max_x, max_y, false);
}

noinline fn chooseSubtreeSigned(
    len: u8,
    b: NodeBounds,
    min_x: IntLanes,
    min_y: IntLanes,
    max_x: IntLanes,
    max_y: IntLanes,
) u3 {
    return chooseSubtreeImpl(len, b, min_x, min_y, max_x, max_y, true);
}

inline fn chooseSubtreeImpl(
    len: u8,
    b: NodeBounds,
    min_x: IntLanes,
    min_y: IntLanes,
    max_x: IntLanes,
    max_y: IntLanes,
    comptime has_negative: bool,
) u3 {
    const perimeters = extentLanes(min_x, max_x, has_negative) + extentLanes(min_y, max_y, has_negative);
    const widths = extentLanes(@min(min_x, broadcast(b.min_x)), @max(max_x, broadcast(b.max_x)), has_negative);
    const heights = extentLanes(@min(min_y, broadcast(b.min_y)), @max(max_y, broadcast(b.max_y)), has_negative);
    const sizes: [page_capacity]f32 = perimeters;
    const growth: [page_capacity]f32 = widths + heights - perimeters;
    var best: usize = 0;
    // Constant candidate indices let the compiler keep the scores in
    // registers. Stop at len even when inactive lanes contain old values.
    inline for (1..page_capacity) |slot| {
        if (slot >= len) return @intCast(best);
        if (growth[slot] < growth[best] or
            (growth[slot] == growth[best] and sizes[slot] < sizes[best]))
        {
            best = slot;
        }
    }
    return @intCast(best);
}

/// A search borrows a page only until the redundancy check preceding
/// insertion. A nonzero key without a page denotes the cached maximum.
const SearchResult = struct {
    key: Key = 0,
    lanes: ?*const BoundsLanes = null,
    slot: u3 = 0,
};

inline fn scanLeaf(page: *const LeafPage, query: NodeBounds, best: *SearchResult) void {
    assert(page.maxKey() > best.key);
    const mask = page.intersectionMask(query);
    if (mask == 0) return;
    const slot = highestSlot(mask);
    if (page.keys[slot] > best.key) {
        best.* = .{ .key = page.keys[slot], .lanes = &page.lanes, .slot = slot };
    }
}

/// An order-preserving quantization of the encoded corners. Saturate the
/// signed integer keys before decoding, so neither NaNs nor infinities can
/// reach the float-to-int conversion. Truncation and arithmetic shift are
/// monotonic, including across zero. The directory is only a broad phase.
const CellRange = struct {
    x0: i32,
    y0: i32,
    x1: i32,
    y1: i32,

    inline fn from(b: NodeBounds, tier: usize) CellRange {
        const Four = @Vector(4, i32);
        const cap: Four = @splat(@as(i32, @bitCast(@as(f32, 0x1p28))));
        const keys = @min(cap, @max(~cap, Four{ b.min_x, b.min_y, b.max_x, b.max_y }));
        const bits = keys ^ ((keys >> @splat(31)) & @as(Four, @splat(0x7fff_ffff)));
        const pixels: Four = @intFromFloat(@as(@Vector(4, f32), @bitCast(bits)));
        const shift: u5 = if (tier == 1) 7 else 5;
        const cells = pixels >> @as(@Vector(4, u5), @splat(shift));
        return .{ .x0 = cells[0], .y0 = cells[1], .x1 = cells[2], .y1 = cells[3] };
    }
};

/// A bounded spatial hash for local geometry. Store each primitive once
/// in the cell of its lower corner. An indexed upper corner can reach at
/// most the next cell on either axis. Thus all earlier hits have origins
/// between query.low - 1 and query.high, inclusive. Hash collisions only
/// add candidates, and each leaf still compares the original exact edges.
/// Long spans and crowded cells continue through the ordinary R-tree.
const LocalPages = struct {
    const side = 32;
    const chain_limit = 4;
    const PageLink = struct {
        leaf: LeafPage = .{},
        previous: u16 = 0,
        depth: u8,
        chain_max: Key,
    };
    const Row = struct {
        heads: [side]u16 = @splat(0),
        max_key: Key = 0,
    };
    const Directory = [side]Row;

    directory: ?*Directory = null,
    pages: std.ArrayList(PageLink) = .empty,
    max_key: Key = 0,

    fn deinit(self: *LocalPages, a: Allocator) void {
        if (self.directory) |d| a.destroy(d);
        self.pages.deinit(a);
    }

    fn clear(self: *LocalPages) void {
        if (self.max_key == 0) return;
        self.max_key = 0;
        self.pages.clearRetainingCapacity();
        @memset(self.directory.?, .{});
    }

    inline fn bucket(cell: i32) usize {
        return @as(u32, @bitCast(cell)) & (side - 1);
    }

    /// At most 32 * 32 * 4 one-based page IDs fit comfortably in u16.
    /// Grow before publishing a link, including when the directory is
    /// allocated successfully but the first page allocation fails.
    fn offer(self: *LocalPages, a: Allocator, b: NodeBounds, key: Key, tier: usize) !bool {
        const range = CellRange.from(b, tier);
        if (range.x1 - range.x0 > 1 or range.y1 - range.y0 > 1 or
            b.max_x < b.min_x or b.max_y < b.min_y) return false;
        const directory = self.directory orelse blk: {
            const d = try a.create(Directory);
            @memset(d, .{});
            self.directory = d;
            break :blk d;
        };
        const row = &directory[bucket(range.y0)];
        const head = &row.heads[bucket(range.x0)];
        const item = LeafPage.Entry{ .bounds = b, .key = key, .child = {} };
        var depth: u8 = 1;
        var maximum = key;
        append: {
            if (head.* != 0) {
                const current = &self.pages.items[head.* - 1];
                maximum = @max(maximum, current.chain_max);
                if (subsumedSlot(&current.leaf, b, key)) |slot| {
                    current.leaf.update(slot, b, key);
                } else if (!current.leaf.isFull()) {
                    current.leaf.push(item);
                } else {
                    if (current.depth == chain_limit) return false;
                    depth = current.depth + 1;
                    break :append;
                }
                current.chain_max = maximum;
                row.max_key = @max(row.max_key, key);
                self.max_key = @max(self.max_key, key);
                return true;
            }
        }
        const link = try self.pages.addOne(a);
        link.* = .{ .previous = head.*, .depth = depth, .chain_max = maximum };
        link.leaf.push(item);
        head.* = @intCast(self.pages.items.len);
        row.max_key = @max(row.max_key, key);
        self.max_key = @max(self.max_key, key);
        return true;
    }

    fn search(self: *const LocalPages, b: NodeBounds, tier: usize, best: *SearchResult) void {
        const range = CellRange.from(b, tier);
        const x0 = range.x0 - 1;
        const y0 = range.y0 - 1;
        // Once a full period is covered, further cells only repeat buckets.
        const x1 = @min(x0 + side - 1, range.x1);
        const y1 = @min(y0 + side - 1, range.y1);
        const directory = self.directory.?;
        var y = y0;
        while (y <= y1) : (y += 1) {
            const row = &directory[bucket(y)];
            if (row.max_key <= best.key) continue;
            var x = x0;
            while (x <= x1) : (x += 1) {
                var head = row.heads[bucket(x)];
                while (head != 0) {
                    const page = &self.pages.items[head - 1];
                    if (page.chain_max <= best.key) break;
                    if (page.leaf.maxKey() > best.key) {
                        scanLeaf(&page.leaf, b, best);
                        if (best.key == self.max_key) return;
                    }
                    head = page.previous;
                }
            }
        }
    }
};

const PageTree = struct {
    local: LocalPages = .{},
    leaf_pages: std.ArrayList(LeafPage) = .empty,
    internal_pages: std.ArrayList(InternalPage) = .empty,
    root: ?NodeId = null,
    root_bounds: NodeBounds = undefined,
    root_max_key: Key = 0,

    const PathStep = struct { page_index: u31, slot: u3 };
    const Pending = struct { page_index: u31, mask: u8 };

    fn deinit(self: *PageTree, allocator: Allocator) void {
        self.local.deinit(allocator);
        self.leaf_pages.deinit(allocator);
        self.internal_pages.deinit(allocator);
    }

    fn clear(self: *PageTree) void {
        self.local.clear();
        self.leaf_pages.clearRetainingCapacity();
        self.internal_pages.clearRetainingCapacity();
        self.root = null;
        self.root_max_key = 0;
    }

    inline fn ceiling(self: *const PageTree) Key {
        return @max(self.root_max_key, self.local.max_key);
    }

    fn search(self: *const PageTree, query: NodeBounds, tier: usize, best: *SearchResult) void {
        if (self.local.max_key > self.root_max_key) {
            self.local.search(query, tier, best);
            if (self.root_max_key > best.key) self.searchTree(query, best);
        } else {
            self.searchTree(query, best);
            if (self.local.max_key > best.key) self.local.search(query, tier, best);
        }
    }

    fn searchTree(self: *const PageTree, query: NodeBounds, best: *SearchResult) void {
        const root = self.root orelse return;
        if (self.root_max_key <= best.key or !self.root_bounds.intersects(query)) return;
        if (root.leaf) return scanLeaf(&self.leaf_pages.items[root.index], query, best);

        var stack: [max_depth]Pending = undefined;
        var depth: usize = 0;
        var index = root.index;
        var mask = self.internal_pages.items[index].intersectionMask(query);
        descend: while (true) {
            const page = &self.internal_pages.items[index];
            while (mask != 0) {
                const slot = highestSlot(mask);
                // A better hit can rule out every remaining sibling.
                if (page.keys[slot] <= best.key) break;
                mask &= ~(@as(u8, 1) << slot);
                const child = page.children[slot];
                if (child.leaf) {
                    scanLeaf(&self.leaf_pages.items[child.index], query, best);
                } else {
                    // Save one mask per branch, skipping single-child paths
                    // and remaining siblings already bounded by best.key.
                    if (mask != 0 and page.keys[highestSlot(mask)] > best.key) {
                        stack[depth] = .{ .page_index = index, .mask = mask };
                        depth += 1;
                    }
                    index = child.index;
                    mask = self.internal_pages.items[index].intersectionMask(query);
                    continue :descend;
                }
            }
            if (best.key == self.root_max_key or depth == 0) return;
            depth -= 1;
            index = stack[depth].page_index;
            mask = stack[depth].mask;
        }
    }

    /// Count the full suffix of the insertion path. Only these pages
    /// need siblings. Splitting the root also allocates a new parent.
    /// Nothing in the tree has been edited if either allocation fails.
    fn reserveSplit(self: *PageTree, allocator: Allocator, path: []const PathStep) BoundsTree.InsertError!void {
        var count: usize = 0;
        while (count < path.len) : (count += 1) {
            const step = path[path.len - count - 1];
            if (!self.internal_pages.items[step.page_index].isFull()) break;
        }
        if (count == path.len) count += 1;
        try checkPageLimit(self.leaf_pages.items.len, 1);
        try checkPageLimit(self.internal_pages.items.len, count);
        try self.leaf_pages.ensureUnusedCapacity(allocator, 1);
        try self.internal_pages.ensureUnusedCapacity(allocator, count);
    }

    fn insert(self: *PageTree, allocator: Allocator, b: NodeBounds, key: Key, tier: usize) BoundsTree.InsertError!void {
        if (tier != 0 and try self.local.offer(allocator, b, key, tier)) return;
        return self.insertTree(allocator, b, key);
    }

    fn insertTree(self: *PageTree, allocator: Allocator, b: NodeBounds, key: Key) BoundsTree.InsertError!void {
        const item: LeafPage.Entry = .{ .bounds = b, .key = key, .child = {} };
        var node = self.root orelse {
            const page = try self.leaf_pages.addOne(allocator);
            page.* = .{};
            page.push(item);
            self.root = .{ .index = 0, .leaf = true };
            self.root_bounds = b;
            self.root_max_key = key;
            return;
        };

        var path: [max_depth]PathStep = undefined;
        var depth: usize = 0;
        while (!node.leaf) {
            const page = &self.internal_pages.items[node.index];
            const slot = chooseSubtree(page, b);
            path[depth] = .{ .page_index = node.index, .slot = slot };
            depth += 1;
            node = page.children[slot];
        }

        var split: ?Split = null;
        const leaf = &self.leaf_pages.items[node.index];
        if (subsumedSlot(leaf, b, key)) |slot| {
            leaf.update(slot, b, key);
        } else if (!leaf.isFull()) {
            leaf.push(item);
        } else {
            // reserveSplit can relocate both arrays. All subsequent lookups
            // use indices, including the one for the leaf being split.
            try self.reserveSplit(allocator, path[0..depth]);
            split = LeafPage.split(&self.leaf_pages, node.index, item);
        }

        self.root_bounds = self.root_bounds.unite(b);
        self.root_max_key = @max(self.root_max_key, key);
        while (depth > 0) {
            depth -= 1;
            const step = path[depth];
            const page = &self.internal_pages.items[step.page_index];
            const slot = step.slot;
            if (split) |parts| {
                page.update(slot, parts.left.bounds, parts.left.key);
                if (page.isFull()) {
                    split = InternalPage.split(&self.internal_pages, step.page_index, parts.right);
                } else {
                    page.push(parts.right);
                    split = null;
                }
            } else {
                // Redistribution below this point adds only b and its key.
                // If both are already covered, all ancestors are up to date.
                const previous = page.lanes.get(slot);
                if (key <= page.keys[slot]) {
                    if (previous.contains(b)) break;
                    page.lanes.set(slot, previous.unite(b));
                } else {
                    page.update(slot, previous.unite(b), key);
                }
            }
        }

        if (split) |parts| {
            self.root = .{ .index = @intCast(self.internal_pages.items.len), .leaf = false };
            const new_root = self.internal_pages.addOneAssumeCapacity();
            new_root.* = .{};
            new_root.push(parts.left);
            new_root.push(parts.right);
        }
    }
};

/// A spatial index for assigning draw orders to overlapping primitives.
/// Each tier has a paged R-tree. Medium and small rectangles can also use
/// bounded local leaf directories, avoiding both tree descents for nearby
/// primitives. Search considers all tiers and compares exact draw keys.
///
/// The tree owns its page buffers. Move it by value only when transferring
/// ownership, and keep its allocator alive until deinit.
pub const BoundsTree = struct {
    allocator: Allocator,
    tiers: [tier_count]PageTree = @splat(.{}),
    scene_bounds: ?NodeBounds = null,
    large_threshold: f32 = 0,
    medium_threshold: f32 = 0,
    max_leaf: ?struct { bounds: NodeBounds, key: Key } = null,

    pub const InsertError = Allocator.Error || error{ DrawOrderOverflow, PageLimitExceeded };

    /// Construct an empty tree. Storage is allocated on demand.
    pub fn init(allocator: Allocator) BoundsTree {
        return .{ .allocator = allocator };
    }

    /// Release all storage, including the capacity retained by clear.
    pub fn deinit(self: *BoundsTree) void {
        for (&self.tiers) |*tier| tier.deinit(self.allocator);
        self.* = undefined;
    }

    /// Begin a new scene with the current allocation capacity.
    pub fn clear(self: *BoundsTree) void {
        for (&self.tiers) |*tier| tier.clear();
        self.scene_bounds = null;
        self.large_threshold = 0;
        self.medium_threshold = 0;
        self.max_leaf = null;
    }

    /// Assign order 1 when nothing intersects. Otherwise reuse the highest
    /// intersecting order if every kind there is <= max_shared_kind, or
    /// advance by one. The tree remains usable and logical contents are
    /// unchanged on allocation failure, u32 order overflow or page exhaustion.
    pub fn insert(self: *BoundsTree, bounds: ScaledBounds, kind: PrimitiveKind, max_shared_kind: PrimitiveKind) InsertError!u32 {
        const b = NodeBounds.fromBounds(bounds);
        // An order-one hit below our kind and within the sharing limit
        // neither advances the order nor subsumes this entry. Seed pruning
        // with that bound so entire background tiers can be skipped.
        const floor = @min(makeKey(1, kind) - 1, makeKey(1, max_shared_kind));
        const best = self.findMaxKeyAbove(b, floor);
        var ordering: u32 = 1;
        if (best.key != 0) {
            ordering = keyOrdering(best.key);
            const winner_kind: u8 = @truncate(best.key);
            if (winner_kind > @backingInt(max_shared_kind)) {
                if (ordering == std.math.maxInt(u32)) return error.DrawOrderOverflow;
                ordering += 1;
            } else if (@backingInt(kind) <= winner_kind) {
                // The order is shared, so only the low kind byte can differ.
                // Any later query touching b must also touch its container,
                // or a replacement covering it with at least the same key.
                const winner = if (best.lanes) |lanes| lanes.get(best.slot) else self.max_leaf.?.bounds;
                if (winner.contains(b)) return ordering;
            }
        }
        try self.store(b, makeKey(ordering, kind));
        return ordering;
    }

    /// Keep page traversal and allocation off the cached containment path.
    /// Publish both summaries only after the selected tier has committed.
    fn store(self: *BoundsTree, b: NodeBounds, key: Key) InsertError!void {
        const scene, const large, const medium = if (self.scene_bounds) |old| blk: {
            if (old.contains(b)) break :blk .{ old, self.large_threshold, self.medium_threshold };
            const united = old.unite(b);
            const total = united.halfPerimeter();
            break :blk .{ united, total * large_tier_min_fraction, total * medium_tier_min_fraction };
        } else blk: {
            const total = b.halfPerimeter();
            break :blk .{ b, total * large_tier_min_fraction, total * medium_tier_min_fraction };
        };
        const tier = tierForThresholds(b, large, medium);
        try self.tiers[tier].insert(self.allocator, b, key, tier);
        self.scene_bounds = scene;
        self.large_threshold = large;
        self.medium_threshold = medium;
        if (self.max_leaf == null or key >= self.max_leaf.?.key) {
            self.max_leaf = .{ .bounds = b, .key = key };
        }
    }

    inline fn tierForThresholds(b: NodeBounds, large: f32, medium: f32) usize {
        const size = b.halfPerimeter();
        if (size > large) return 0;
        if (size > medium) return 1;
        return 2;
    }

    fn tierFor(b: NodeBounds, scene: NodeBounds) usize {
        const total = scene.halfPerimeter();
        return tierForThresholds(b, total * large_tier_min_fraction, total * medium_tier_min_fraction);
    }

    inline fn findMaxKeyAbove(self: *const BoundsTree, query: NodeBounds, floor: Key) SearchResult {
        const greatest = self.max_leaf orelse return .{};
        if (greatest.key <= floor) return .{};
        if (greatest.bounds.intersects(query)) return .{ .key = greatest.key };
        return self.searchTiers(query, floor, greatest.key);
    }

    fn searchTiers(self: *const BoundsTree, query: NodeBounds, floor: Key, upper_bound: Key) SearchResult {
        var best: SearchResult = .{ .key = floor };
        // Search the highest-key tier first to prune lower tiers immediately,
        // breaking ties in tier order (large -> medium -> small) to favor subsumption.
        var order = [tier_count]usize{ 0, 1, 2 };
        if (self.tiers[order[0]].ceiling() < self.tiers[order[1]].ceiling()) std.mem.swap(usize, &order[0], &order[1]);
        if (self.tiers[order[1]].ceiling() < self.tiers[order[2]].ceiling()) std.mem.swap(usize, &order[1], &order[2]);
        if (self.tiers[order[0]].ceiling() < self.tiers[order[1]].ceiling()) std.mem.swap(usize, &order[0], &order[1]);
        for (order) |tier_ix| {
            const tier = &self.tiers[tier_ix];
            if (tier.ceiling() <= best.key) break;
            tier.search(query, tier_ix, &best);
            if (best.key == upper_bound) break;
        }
        return if (best.key == floor) .{} else best;
    }
};

/// A small, append-only draw index. Most UI layers have only a few
/// hundred records and add adjacent primitives in paint order. Grouping
/// them consecutively avoids incremental spatial sorting and page splits.
/// Beyond the fixed limit we move the exact corner keys to the full tree.
pub const SceneIndex = struct {
    const limit = 1024;
    const per_group = page_capacity * page_capacity;
    const first_quad = makeKey(1, .quad);
    const Lanes = @Vector(page_capacity, u32);
    const Block = struct {
        bounds: NodeBounds,
        ceiling: u32,
        leaves: BoundsLanes = .{},
        keys: [page_capacity]u32 align(16) = @splat(0),

        inline fn maximum(self: *const Block, b: NodeBounds) u32 {
            const l = &self.leaves;
            const none: Matches = @splat(false);
            const x = @select(bool, @as(IntLanes, l.min_x) < broadcast(b.max_x), @as(IntLanes, l.max_x) > broadcast(b.min_x), none);
            const y = @select(bool, @as(IntLanes, l.min_y) < broadcast(b.max_y), @as(IntLanes, l.max_y) > broadcast(b.min_y), none);
            // The unused lanes have key zero and cannot win.
            return @reduce(.Max, @select(u32, @select(bool, x, y, none), @as(Lanes, self.keys), @as(Lanes, @splat(0))));
        }
    };

    const Group = struct {
        bounds: NodeBounds,
        ceiling: u32,
        blocks: [page_capacity]Block = undefined,
    };

    const Band = struct {
        groups: std.ArrayList(Group) = .empty,
        count: usize = 0,
        ceiling: u32 = 0,

        fn clear(self: *Band) void {
            self.groups.clearRetainingCapacity();
            self.count = 0;
            self.ceiling = 0;
        }

        fn query(self: *const Band, b: NodeBounds, floor: u32) u32 {
            if (self.ceiling <= floor) return floor;
            var best = floor;
            // Newer sprites in a stack carry the highest blocking key.
            // Visit them first so a coincident stack needs just one block.
            var i = self.groups.items.len;
            while (i != 0) {
                i -= 1;
                const group = &self.groups.items[i];
                if (group.ceiling <= best or !group.bounds.intersects(b)) continue;
                const n = @min(per_group, self.count - i * per_group);
                var j = (n + page_capacity - 1) / page_capacity;
                while (j != 0) {
                    j -= 1;
                    const block = &group.blocks[j];
                    if (block.ceiling <= best or !block.bounds.intersects(b)) continue;
                    best = @max(best, block.maximum(b));
                    if (best == self.ceiling) return best;
                }
            }
            return best;
        }

        fn append(self: *Band, allocator: Allocator, b: NodeBounds, key: u32) !void {
            const i = self.count % per_group;
            if (i == 0) {
                const next = try self.groups.addOne(allocator);
                next.* = .{ .bounds = b, .ceiling = key };
            }
            const group = &self.groups.items[self.count / per_group];
            group.bounds = group.bounds.unite(b);
            group.ceiling = @max(group.ceiling, key);
            const block = &group.blocks[i / page_capacity];
            const slot = i % page_capacity;
            if (slot == 0) block.* = .{ .bounds = b, .ceiling = key };
            block.bounds = block.bounds.unite(b);
            block.ceiling = @max(block.ceiling, key);
            block.leaves.set(slot, b);
            block.keys[slot] = key;
            self.ceiling = @max(self.ceiling, key);
            self.count += 1;
        }

        fn copyInto(self: *const Band, tree: *BoundsTree) BoundsTree.InsertError!void {
            for (0..self.count) |i| {
                const block = &self.groups.items[i / per_group].blocks[i % per_group / page_capacity];
                const slot = i % page_capacity;
                try tree.store(block.leaves.get(slot), block.keys[slot]);
            }
        }
    };

    allocator: Allocator,
    tree: BoundsTree,
    lower: Band = .{},
    upper: Band = .{},
    large: bool = false,

    pub fn init(a: Allocator) SceneIndex {
        return .{ .allocator = a, .tree = .init(a) };
    }
    pub fn deinit(self: *SceneIndex) void {
        self.lower.groups.deinit(self.allocator);
        self.upper.groups.deinit(self.allocator);
        self.tree.deinit();
        self.* = undefined;
    }
    pub fn clear(self: *SceneIndex) void {
        if (self.large) self.tree.clear();
        self.large = false;
        self.lower.clear();
        self.upper.clear();
    }

    // Precomputed keys are final. Moving them between spatial indexes
    // requires no ordering decisions, even when their storage order changes.
    noinline fn promote(self: *SceneIndex) BoundsTree.InsertError!void {
        errdefer self.tree.clear();
        try self.lower.copyInto(&self.tree);
        try self.upper.copyInto(&self.tree);
        self.large = true;
    }

    pub fn insert(self: *SceneIndex, bounds: ScaledBounds, kind: PrimitiveKind, max_shared_kind: PrimitiveKind) BoundsTree.InsertError!u32 {
        if (!self.large and self.lower.count + self.upper.count == limit) try self.promote();
        if (self.large) return self.tree.insert(bounds, kind, max_shared_kind);
        // At most one order is gained per insertion, so the eight kind
        // bits and the entire order fit in a u32 while the index is small.
        const b = NodeBounds.fromBounds(bounds);
        const floor: u32 = @intCast(makeKey(1, max_shared_kind));
        var best = self.upper.query(b, floor);
        // Only a shadow sharing limit can be blocked by an order-one
        // quad. This skips background and border groups on most queries.
        if (best < first_quad) best = self.lower.query(b, best);
        const order = (best >> 8) + @as(u32, @intFromBool(@as(u8, @truncate(best)) > @backingInt(max_shared_kind)));
        try self.appendKey(b, kind, order);
        return order;
    }

    /// Only for a bit-exact prefix already evaluated by this index.
    /// The small bands keep every leaf, so its key is sufficient to
    /// reconstruct the same groups, envelopes and ceilings without a
    /// second intersection search. After promotion, normal insertion
    /// also decides whether a covering leaf makes this one redundant.
    pub fn replay(self: *SceneIndex, bounds: ScaledBounds, kind: PrimitiveKind, max_shared_kind: PrimitiveKind, order: u32) BoundsTree.InsertError!void {
        if (self.large or self.lower.count + self.upper.count == limit) {
            const actual = try self.insert(bounds, kind, max_shared_kind);
            std.debug.assert(actual == order);
            return;
        }
        std.debug.assert(order > 0 and order <= self.lower.count + self.upper.count + 1);
        try self.appendKey(NodeBounds.fromBounds(bounds), kind, order);
    }

    inline fn appendKey(self: *SceneIndex, b: NodeBounds, kind: PrimitiveKind, order: u32) !void {
        const key: u32 = @intCast(makeKey(order, kind));
        const band = if (key <= first_quad) &self.lower else &self.upper;
        try band.append(self.allocator, b, key);
    }
};

const testing = std.testing;

fn rect(x: f32, y: f32, width: f32, height: f32) ScaledBounds {
    return .init(.init(.init(x), .init(y)), .init(.init(width), .init(height)));
}

test "coincident sprite stack keeps its last blocking order through promotion" {
    var index = SceneIndex.init(testing.allocator);
    defer index.deinit();
    const b = rect(0, 0, 32, 32);
    for (1..SceneIndex.limit + 4) |i| {
        try testing.expectEqual(@as(u32, @intCast(i)), try index.insert(b, .monochrome_sprite, .underline));
    }
    try testing.expect(index.large);
    try testing.expectEqual(1, try index.insert(rect(32, 0, 32, 32), .monochrome_sprite, .underline));
}

test "grouped scene index agrees with the full tree across bands, spill and clear" {
    var reference = BoundsTree.init(testing.allocator);
    defer reference.deinit();
    var subject = SceneIndex.init(testing.allocator);
    defer subject.deinit();
    var gen = std.Random.DefaultPrng.init(0xee529f ^ @as(u64, testing.random_seed));
    const random = gen.random();
    for (0..12) |frame| {
        reference.clear();
        subject.clear();
        for (0..SceneIndex.limit + 127) |i| {
            const kind: PrimitiveKind = @fromBackingInt(random.uintLessThan(u8, 9));
            const share: PrimitiveKind = @fromBackingInt(random.uintLessThan(u8, 9));
            const b = switch (frame) {
                0 => rect(0, 0, 1, 1),
                1 => rect(@as(f32, @floatFromInt(i)) * 4, -0.0, 4, 2),
                2 => rect(@bitCast(random.int(u32)), @bitCast(random.int(u32)), @bitCast(random.int(u32)), @bitCast(random.int(u32))),
                else => rect(@floatFromInt(random.int(i10)), @floatFromInt(random.int(i10)), @floatFromInt(random.int(i8)), @floatFromInt(random.int(i8))),
            };
            try testing.expectEqual(try reference.insert(b, kind, share), try subject.insert(b, kind, share));
            try testing.expectEqual(i >= SceneIndex.limit, subject.large);
        }
    }
}

test "scene promotion can retry a partially copied index without losing either band" {
    var fail = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
    var subject = SceneIndex.init(fail.allocator());
    defer subject.deinit();
    const left = rect(0, 0, 12, 12);
    const right = rect(50, 0, 12, 12);
    for (0..SceneIndex.limit / 2) |i| {
        try testing.expectEqual(1, try subject.insert(left, .quad, .quad));
        // Populate distinct leaves so promotion cannot collapse every
        // record into the first allocation by containment.
        try testing.expectEqual(1, try subject.insert(rect(50, @floatFromInt(16 * i), 12, 12), .path, .path));
    }
    try testing.expectEqual(SceneIndex.limit / 2, subject.lower.count);
    try testing.expectEqual(SceneIndex.limit / 2, subject.upper.count);
    fail.fail_index = fail.alloc_index + 1;
    try testing.expectError(error.OutOfMemory, subject.insert(left, .shadow, .shadow));
    try testing.expect(!subject.large);
    fail.fail_index = std.math.maxInt(usize);
    try testing.expectEqual(2, try subject.insert(left, .shadow, .shadow));
    try testing.expectEqual(2, try subject.insert(right, .quad, .quad));
    try testing.expectEqual(3, try subject.insert(rect(0, 0, 60, 12), .shadow, .shadow));
    subject.clear();
    try testing.expectEqual(1, try subject.insert(left, .shadow, .shadow));
}

test "overlap chains advance order and disjoint primitives reuse it" {
    var tree = BoundsTree.init(testing.allocator);
    defer tree.deinit();
    for ([_]f32{ 0, 5, 10, 20, 40, 25 }, [_]u32{ 1, 2, 3, 1, 1, 2 }) |offset, expected| {
        try testing.expectEqual(expected, try tree.insert(rect(offset, offset, 10, 10), .quad, .shadow));
    }
}

const all_kinds = [_]PrimitiveKind{
    .shadow,          .quad,              .path,    .underline,   .monochrome_sprite,
    .subpixel_sprite, .polychrome_sprite, .surface, .native_view,
};

test "scene kind order, default, atlas batching and layer limits" {
    try testing.expectEqual(PrimitiveKind.quad, PrimitiveKind.default);
    const shared_limits = [_]PrimitiveKind{
        .shadow,            .quad,            .path,    .underline,   .underline,
        .monochrome_sprite, .subpixel_sprite, .surface, .native_view,
    };
    var tree = BoundsTree.init(testing.allocator);
    defer tree.deinit();
    const b = rect(1, 2, 3, 4);
    for (all_kinds, shared_limits, 0..) |kind, limit, i| {
        try testing.expectEqual(i, @backingInt(kind));
        try testing.expectEqual(limit, kind.maxSharedKind());
        for (all_kinds, 0..) |previous, j| {
            try testing.expectEqual(all_kinds[@min(i, j)], previous.min(kind));
            try testing.expectEqual(all_kinds[@max(i, j)], previous.max(kind));
            tree.clear();
            try testing.expectEqual(1, try tree.insert(b, previous, previous.maxSharedKind()));
            const expected: u32 = if (j <= @backingInt(limit)) 1 else 2;
            try testing.expectEqual(expected, try tree.insert(b, kind, kind.maxSharedKind()));
        }
    }
    tree.clear();
    try testing.expectEqual(1, try tree.insert(b, .path, .path));
    const low = PrimitiveKind.quad;
    const high = PrimitiveKind.surface;
    try testing.expectEqual(2, try tree.insert(b, high.max(low), high.maxSharedKind().min(low.maxSharedKind())));
    try testing.expectEqual(3, try tree.insert(b, .underline, .underline));
}

test "exact corner unions, touching edges and signed zero" {
    var tree = BoundsTree.init(testing.allocator);
    defer tree.deinit();
    try testing.expectEqual(1, try tree.insert(rect(0, 0, 0.1, 10), .quad, .shadow));
    try testing.expectEqual(1, try tree.insert(rect(-1000, 0, 1, 10), .path, .shadow));
    // Recomputing the right edge as -1000 + 1000.1 loses this overlap.
    try testing.expectEqual(2, try tree.insert(rect(0.09999, 0, 1, 10), .quad, .shadow));
    tree.clear();
    try testing.expectEqual(1, try tree.insert(rect(-1, 0, 1, 1), .quad, .shadow));
    try testing.expectEqual(1, try tree.insert(rect(-0.0, 0, 1, 1), .quad, .shadow));
    tree.clear();
    for ([_]ScaledBounds{
        rect(0, 0, 10, 10),   rect(10, 0, 10, 10),    rect(0, 10, 10, 10),
        rect(10, 10, 10, 10), rect(-10, -10, 10, 10),
    }) |b| try testing.expectEqual(1, try tree.insert(b, .quad, .shadow));
    try testing.expectEqual(2, try tree.insert(rect(9, 9, 2, 2), .quad, .shadow));
}

test "zero and negative sizes preserve strict corner comparisons" {
    var tree = BoundsTree.init(testing.allocator);
    defer tree.deinit();
    const items = [_]ScaledBounds{
        rect(0, 0, 100, 100),   rect(10, 10, 0, 0),       rect(10, 10, 0, 10),
        rect(50, 50, -10, -10), rect(50, 50, 10, 10),     rect(200, 200, 0, 0),
        rect(200, 200, 0, 0),   rect(300, 300, -10, -10), rect(300, 300, -10, -10),
    };
    for (items, [_]u32{ 1, 2, 2, 2, 2, 1, 1, 1, 1 }) |b, expected| {
        try testing.expectEqual(expected, try tree.insert(b, .quad, .shadow));
    }
}

test "tier thresholds are strict and the cached maximum can miss a winning leaf" {
    const scene = NodeBounds.fromBounds(rect(0, 0, 128, 128));
    for ([_]f32{ 33, 32, 9, 8, 0 }, [_]usize{ 0, 1, 1, 2, 2 }) |size, expected| {
        try testing.expectEqual(expected, BoundsTree.tierFor(NodeBounds.fromBounds(rect(0, 0, size, size)), scene));
    }
    var tree = BoundsTree.init(testing.allocator);
    defer tree.deinit();
    try testing.expectEqual(1, try tree.insert(rect(0, 0, 128, 128), .shadow, .shadow));
    try testing.expectEqual(1, try tree.insert(rect(0, 0, 32, 32), .quad, .quad));
    try testing.expectEqual(1, try tree.insert(rect(0, 0, 8, 8), .path, .path));
    try testing.expectEqual(1, try tree.insert(rect(120, 120, 8, 8), .path, .path));
    const query = rect(1, 1, 5, 5);
    try testing.expect(tree.findMaxKeyAbove(NodeBounds.fromBounds(query), 0).lanes != null);
    try testing.expectEqual(1, try tree.insert(query, .path, .path));
    try testing.expectEqual(4, (try checkInvariants(&tree, 5)).count);
    try testing.expectEqual(2, try tree.insert(query, .quad, .quad));
}

test "covered inserts honor the sharing limit for both cached and searched winners" {
    var tree = BoundsTree.init(testing.allocator);
    defer tree.deinit();
    const outer = rect(-20, -30, 80, 120);
    const inner = rect(-20, 0, 15, 20);
    const elsewhere = rect(200, 300, 80, 120);
    for ([_]bool{ false, true }) |miss| {
        for (all_kinds) |winner| {
            for (all_kinds) |kind| {
                for (all_kinds) |limit| {
                    tree.clear();
                    _ = try tree.insert(outer, winner, winner.maxSharedKind());
                    if (miss) _ = try tree.insert(elsewhere, .native_view, .native_view);
                    const shared = @backingInt(winner) <= @backingInt(limit);
                    const expected: u32 = if (shared) 1 else 2;
                    try testing.expectEqual(expected, try tree.insert(inner, kind, limit));
                    // An insert that advances the order or raises the winning
                    // kind must remain discoverable even inside the container.
                    const top = if (shared) winner.max(kind) else kind;
                    const hit = tree.findMaxKeyAbove(NodeBounds.fromBounds(inner), 0);
                    try testing.expectEqual(makeKey(expected, top), hit.key);
                }
            }
        }
    }
}

const Stats = struct {
    count: usize = 0,
    height: usize = 0,
};

/// Check reachability, occupancy, balance, key order, coverage and the
/// exact branch maxima on which the search's early exits depend.
const Audit = struct {
    tier: *const PageTree,
    seen: []bool,
    leaf_depth: ?usize = null,
    count: usize = 0,

    fn visit(self: *Audit, node: NodeId, depth: usize) anyerror!InternalPage.Entry {
        const mark = if (node.leaf) @as(usize, node.index) else self.tier.leaf_pages.items.len + node.index;
        try testing.expect(mark < self.seen.len and !self.seen[mark]);
        self.seen[mark] = true;
        try testing.expect(depth <= max_depth);
        if (node.leaf) {
            try testing.expect(node.index < self.tier.leaf_pages.items.len);
            const page = &self.tier.leaf_pages.items[node.index];
            try checkKeys(page, if (depth == 0) 1 else split_left_len);
            try testing.expectEqual(self.leaf_depth orelse depth, depth);
            self.leaf_depth = depth;
            self.count += page.len;
            return page.summary(node.index);
        }
        const page = &self.tier.internal_pages.items[node.index];
        try checkKeys(page, if (depth == 0) 2 else split_left_len);
        for (0..page.len) |slot| {
            const child = page.children[slot];
            try testing.expectEqual(page.children[0].leaf, child.leaf);
            const summary = try self.visit(child, depth + 1);
            try testing.expectEqual(summary.key, page.keys[slot]);
            try testing.expect(page.lanes.get(slot).contains(summary.bounds));
        }
        return page.summary(node.index);
    }

    fn checkKeys(page: anytype, minimum: usize) !void {
        try testing.expect(page.len >= minimum and page.len <= page_capacity);
        try testing.expectEqual((@as(u16, 1) << @intCast(page.len)) - 1, page.used_mask);
        try testing.expect(page.keys[0] != 0);
        for (1..page.len) |slot| try testing.expect(page.keys[slot - 1] <= page.keys[slot]);
    }
};

fn checkLocal(tree: *const BoundsTree, tier: usize, stats: *Stats, found_cache: *bool) !void {
    const local = &tree.tiers[tier].local;
    const pages = local.pages.items;
    if (local.max_key == 0) {
        try testing.expectEqual(0, pages.len);
        return;
    }
    try testing.expect(tier != 0);
    const seen = try testing.allocator.alloc(bool, pages.len);
    defer testing.allocator.free(seen);
    @memset(seen, false);
    var maximum: Key = 0;
    for (local.directory.?, 0..) |*row, y| {
        var row_max: Key = 0;
        for (row.heads, 0..) |first, x| {
            var head = first;
            while (head != 0) {
                try testing.expect(head <= pages.len and !seen[head - 1]);
                seen[head - 1] = true;
                const page = &pages[head - 1];
                try testing.expect(page.previous < head);
                const old = if (page.previous == 0) null else &pages[page.previous - 1];
                try testing.expectEqual(if (old) |p| p.depth + 1 else @as(u8, 1), page.depth);
                try testing.expect(page.depth <= LocalPages.chain_limit);
                try Audit.checkKeys(&page.leaf, if (first == head) 1 else page_capacity);
                try testing.expectEqual(@max(page.leaf.maxKey(), if (old) |p| p.chain_max else 0), page.chain_max);
                row_max = @max(row_max, page.leaf.maxKey());
                stats.count += page.leaf.len;
                stats.height = @max(stats.height, 1);
                for (0..page.leaf.len) |slot| {
                    const b = page.leaf.lanes.get(slot);
                    try testing.expect(tree.scene_bounds.?.contains(b));
                    const range = CellRange.from(b, tier);
                    try testing.expectEqual(x, LocalPages.bucket(range.x0));
                    try testing.expectEqual(y, LocalPages.bucket(range.y0));
                    try testing.expect(range.x1 >= range.x0 and range.x1 - range.x0 <= 1);
                    try testing.expect(range.y1 >= range.y0 and range.y1 - range.y0 <= 1);
                    if (tree.max_leaf) |cached| {
                        if (page.leaf.keys[slot] == cached.key and std.meta.eql(b, cached.bounds)) found_cache.* = true;
                    }
                }
                head = page.previous;
            }
        }
        try testing.expectEqual(row_max, row.max_key);
        maximum = @max(maximum, row_max);
    }
    try testing.expectEqual(maximum, local.max_key);
    try testing.expect(std.mem.indexOfScalar(bool, seen, false) == null);
}

fn checkInvariants(tree: *const BoundsTree, inserted: usize) !Stats {
    var stats: Stats = .{};
    var max_key: Key = 0;
    var found_cache = false;
    for (&tree.tiers, 0..) |*tier, tier_index| {
        errdefer std.debug.print("while checking tier {d}, {d} inserted\n", .{ tier_index, inserted });
        try checkLocal(tree, tier_index, &stats, &found_cache);
        max_key = @max(max_key, tier.local.max_key);
        const page_count = tier.leaf_pages.items.len + tier.internal_pages.items.len;
        const root = tier.root orelse {
            try testing.expectEqual(0, page_count);
            continue;
        };
        const seen = try testing.allocator.alloc(bool, page_count);
        defer testing.allocator.free(seen);
        @memset(seen, false);
        var audit: Audit = .{ .tier = tier, .seen = seen };
        const summary = try audit.visit(root, 0);
        try testing.expect(std.mem.indexOfScalar(bool, seen, false) == null);
        try testing.expectEqual(summary.key, tier.root_max_key);
        try testing.expect(tier.root_bounds.contains(summary.bounds));
        try testing.expect(tree.scene_bounds != null and tree.scene_bounds.?.contains(tier.root_bounds));
        stats.count += audit.count;
        stats.height = @max(stats.height, audit.leaf_depth.? + 1);
        max_key = @max(max_key, summary.key);
        if (tree.max_leaf) |cached| {
            for (tier.leaf_pages.items) |*page| {
                for (0..page.len) |slot| {
                    if (page.keys[slot] == cached.key and std.meta.eql(page.lanes.get(slot), cached.bounds)) {
                        found_cache = true;
                    }
                }
            }
        }
    }
    try testing.expect(stats.count <= inserted);
    try testing.expectEqual(inserted == 0, stats.count == 0);
    try testing.expectEqual(max_key == 0, tree.scene_bounds == null);
    try testing.expectEqual(max_key == 0, tree.max_leaf == null);
    if (tree.max_leaf) |cached| {
        try testing.expectEqual(max_key, cached.key);
        try testing.expect(found_cache);
    }
    return stats;
}

const item_count = 2500;
const check_interval = 97;

fn nested(index: usize) ScaledBounds {
    const inset = @as(f32, @floatFromInt(index)) * 0.2;
    return rect(inset, inset, 1200 - 2 * inset, 1000 - 2 * inset);
}

test "nested entries are subsumed, disjoint entries stay balanced" {
    var tree = BoundsTree.init(testing.allocator);
    defer tree.deinit();
    for (0..item_count) |i| try testing.expectEqual(1, try tree.insert(nested(i), .quad, .quad));
    try testing.expectEqual(1, (try checkInvariants(&tree, item_count)).count);
    tree.clear();
    for (0..item_count) |i| try testing.expectEqual(1, try tree.insert(nested(item_count - i - 1), .quad, .quad));
    try testing.expectEqual(1, (try checkInvariants(&tree, item_count)).count);
    tree.clear();
    for (0..item_count) |i| try testing.expectEqual(i + 1, try tree.insert(nested(item_count - i - 1), .quad, .shadow));
    try testing.expectEqual(1, (try checkInvariants(&tree, item_count)).count);
    tree.clear();
    for (0..item_count) |i| {
        const x: f32 = @floatFromInt(i * 10);
        try testing.expectEqual(1, try tree.insert(rect(x, 0, 5, 5), .quad, .shadow));
    }
    const stats = try checkInvariants(&tree, item_count);
    try testing.expectEqual(item_count, stats.count);
    try testing.expect(stats.height <= 6);
}

const KindMode = enum {
    shared,
    monochrome_sprite_underline,
    quad_shadow,
    all,

    fn kinds(self: KindMode, rng: std.Random) [2]PrimitiveKind {
        return switch (self) {
            .shared => .{ .quad, .quad },
            .monochrome_sprite_underline => .{ .monochrome_sprite, .underline },
            .quad_shadow => .{ .quad, .shadow },
            .all => .{ randomKind(rng, &all_kinds), randomKind(rng, &all_kinds) },
        };
    }
};

const kind_modes = [_]KindMode{ .shared, .monochrome_sprite_underline, .quad_shadow, .all };

fn randomKind(rng: std.Random, kinds: []const PrimitiveKind) PrimitiveKind {
    return kinds[rng.uintLessThan(usize, kinds.len)];
}

fn uniform(rng: std.Random, low: f32, high: f32) f32 {
    return low + rng.float(f32) * (high - low);
}

fn logUniform(rng: std.Random, low: f32, high: f32) f32 {
    return @exp(uniform(rng, @log(low), @log(high)));
}

const edge_values = [_]f32{
    -0.0,                            0,                               std.math.inf(f32), -std.math.inf(f32),
    std.math.floatMax(f32),          -std.math.floatMax(f32),         std.math.nan(f32), -std.math.nan(f32),
    @bitCast(@as(u32, 0x7fc0_0001)), @bitCast(@as(u32, 0xffc0_0001)),
};

fn edgeValue(rng: std.Random, low: f32, high: f32) f32 {
    return if (rng.uintLessThan(u8, 6) == 0)
        edge_values[rng.uintLessThan(usize, edge_values.len)]
    else
        uniform(rng, low, high);
}

const Scenario = enum {
    overlap,
    nested_shrinking,
    nested_growing,
    clusters,
    grid,
    stripes,
    overlay,
    random,
    touching,
    negative_sizes,
    negative_coordinates,
    edge_values,

    fn generate(self: Scenario, rng: std.Random, items: []ScaledBounds) void {
        var centers: [24][2]f32 = undefined;
        if (self == .clusters) {
            for (&centers) |*center| center.* = .{ uniform(rng, 0, 4000), uniform(rng, 0, 3000) };
        }
        for (items, 0..) |*item, i| {
            item.* = switch (self) {
                .overlap => rect(uniform(rng, 0, 200), uniform(rng, 0, 200), uniform(rng, 10, 100), uniform(rng, 10, 100)),
                .nested_shrinking => nested(i),
                .nested_growing => nested(items.len - i - 1),
                .clusters => blk: {
                    const center = centers[rng.uintLessThan(usize, centers.len)];
                    break :blk rect(
                        center[0] + uniform(rng, -60, 60),
                        center[1] + uniform(rng, -60, 60),
                        uniform(rng, 1, 40),
                        uniform(rng, 1, 40),
                    );
                },
                .grid => blk: {
                    const x: f32 = @floatFromInt(i % 50 * 20);
                    const y: f32 = @floatFromInt(i / 50 * 20);
                    break :blk if (rng.uintLessThan(u8, 10) == 0)
                        rect(x - 5, y - 5, uniform(rng, 20, 90), uniform(rng, 20, 90))
                    else
                        rect(x, y, 20, 20);
                },
                .stripes => blk: {
                    const offset: f32 = @floatFromInt(i % 200 * 18);
                    const thickness = uniform(rng, 4, 24);
                    break :blk if (i % 2 == 0)
                        rect(0, offset, 3600, thickness)
                    else
                        rect(offset, 0, thickness, 3600);
                },
                .overlay => if (i % 250 == 249)
                    rect(uniform(rng, -50, 50), uniform(rng, -50, 50), uniform(rng, 800, 1200), uniform(rng, 600, 900))
                else
                    rect(uniform(rng, 0, 1000), uniform(rng, 0, 800), uniform(rng, 2, 60), uniform(rng, 2, 20)),
                .random => rect(
                    uniform(rng, -500, 3000),
                    uniform(rng, -500, 2000),
                    logUniform(rng, 0.5, 2000),
                    logUniform(rng, 0.5, 2000),
                ),
                .touching => rect(
                    @floatFromInt(rng.uintLessThan(u32, 40) * 5),
                    @floatFromInt(rng.uintLessThan(u32, 40) * 5),
                    @floatFromInt(rng.uintLessThan(u32, 6) * 5),
                    @floatFromInt(rng.uintLessThan(u32, 6) * 5),
                ),
                .negative_sizes => rect(
                    uniform(rng, -300, 300),
                    uniform(rng, -300, 300),
                    uniform(rng, -80, 80),
                    uniform(rng, -80, 80),
                ),
                .negative_coordinates => rect(
                    uniform(rng, -5000, -1000),
                    uniform(rng, -5000, -1000),
                    logUniform(rng, 1, 1500),
                    logUniform(rng, 1, 1500),
                ),
                .edge_values => rect(
                    edgeValue(rng, -200, 200),
                    edgeValue(rng, -200, 200),
                    edgeValue(rng, -20, 100),
                    edgeValue(rng, -20, 100),
                ),
            };
        }
    }
};

/// Keep every input, including those elided by the tree. Compute the
/// lexicographic maximum using geometry directly, without encoded corners,
/// packed keys, tiers or the tree's cached maximum.
const OracleEntry = struct {
    bounds: ScaledBounds,
    order: u32,
    kind: PrimitiveKind,

    const Winner = struct {
        order: u32 = 0,
        kind: PrimitiveKind = .shadow,

        fn next(self: Winner, limit: PrimitiveKind) u32 {
            if (self.order == 0) return 1;
            return if (@backingInt(self.kind) <= @backingInt(limit)) self.order else self.order + 1;
        }
    };

    fn maximum(previous: []const OracleEntry, b: ScaledBounds) Winner {
        var best: Winner = .{};
        var i = previous.len;
        while (i != 0) {
            i -= 1;
            const candidate = previous[i];
            if (candidate.order < best.order or
                (candidate.order == best.order and @backingInt(candidate.kind) <= @backingInt(best.kind))) continue;
            if (candidate.bounds.intersects(b)) {
                best = .{ .order = candidate.order, .kind = candidate.kind };
            }
        }
        return best;
    }

    fn check(tree: *BoundsTree, entries: []OracleEntry, i: usize, b: ScaledBounds, kind: PrimitiveKind, limit: PrimitiveKind) !void {
        errdefer std.debug.print("item {d}, {any}, kind {s}, sharing through {s}\n", .{ i, b, @tagName(kind), @tagName(limit) });
        const best = maximum(entries[0..i], b);
        const hit = tree.findMaxKeyAbove(NodeBounds.fromBounds(b), 0);
        try testing.expectEqual(best.order, keyOrdering(hit.key));
        try testing.expectEqual(@backingInt(best.kind), @as(u8, @truncate(hit.key)));
        const order = best.next(limit);
        try testing.expectEqual(order, try tree.insert(b, kind, limit));
        entries[i] = .{ .bounds = b, .order = order, .kind = kind };
    }
};

fn checkScenario(tree: *BoundsTree, scenario: Scenario, seed: u64, mode: KindMode) !void {
    errdefer std.debug.print("scenario {s}, seed {d}, mode {s}\n", .{ @tagName(scenario), seed, @tagName(mode) });
    var gen = std.Random.DefaultPrng.init(seed);
    var items: [item_count]ScaledBounds = undefined;
    scenario.generate(gen.random(), &items);
    var kinds = std.Random.DefaultPrng.init(seed);
    var previous: [item_count]OracleEntry = undefined;
    for (items, 0..) |b, i| {
        const pair = mode.kinds(kinds.random());
        try OracleEntry.check(tree, &previous, i, b, pair[0], pair[1]);
        if (i % check_interval == 0) _ = try checkInvariants(tree, i + 1);
    }
    _ = try checkInvariants(tree, item_count);
}

fn checkModes(scenario: Scenario, seed: u64, modes: []const KindMode) !void {
    for (modes) |mode| {
        var tree = BoundsTree.init(testing.allocator);
        defer tree.deinit();
        try checkScenario(&tree, scenario, seed, mode);
    }
}

test "brute force oracle for 1000 short random scenes" {
    for (1..1001) |seed| {
        errdefer std.debug.print("short scene seed {d}\n", .{seed});
        var tree = BoundsTree.init(testing.allocator);
        defer tree.deinit();
        var gen = std.Random.DefaultPrng.init(seed);
        const rng = gen.random();
        var previous: [100]OracleEntry = undefined;
        const count = rng.intRangeAtMost(usize, 1, previous.len);
        for (0..count) |i| {
            const b = rect(uniform(rng, -100, 100), uniform(rng, -100, 100), uniform(rng, 0, 50), uniform(rng, 0, 50));
            const kind = randomKind(rng, all_kinds[0..4]);
            const limit = randomKind(rng, all_kinds[0..4]);
            try OracleEntry.check(&tree, &previous, i, b, kind, limit);
        }
        _ = try checkInvariants(&tree, count);
    }
}

test "oracle for dense overlap" {
    try checkModes(.overlap, 1, &kind_modes);
}

test "oracle for shrinking and growing nested bounds" {
    try checkModes(.nested_shrinking, 2, &kind_modes);
    try checkModes(.nested_growing, 3, &kind_modes);
}

test "oracle for clusters" {
    try checkModes(.clusters, 4, &kind_modes);
}

test "oracle for regular grids interspersed with larger items" {
    try checkModes(.grid, 5, &kind_modes);
}

test "oracle for crossing stripes" {
    try checkModes(.stripes, 6, &kind_modes);
}

test "oracle for periodic overlays" {
    try checkModes(.overlay, 7, &kind_modes);
}

test "oracle for random scenes across size tiers" {
    for (8..11) |seed| try checkModes(.random, seed, &kind_modes);
}

test "oracle for touching edges, negative sizes and negative coordinates" {
    try checkModes(.touching, 11, &.{.all});
    try checkModes(.negative_sizes, 12, &kind_modes);
    try checkModes(.negative_coordinates, 13, &.{.all});
}

test "oracle across frames after clear" {
    var tree = BoundsTree.init(testing.allocator);
    defer tree.deinit();
    for (15..18) |seed| {
        tree.clear();
        _ = try checkInvariants(&tree, 0);
        try checkScenario(&tree, .random, seed, .all);
    }
}

test "oracle for infinities, NaN payloads, signed zeros and extreme finite pixels" {
    try checkModes(.edge_values, 20, &kind_modes);
}

test "every page growth can fail, retry cleanly and reuse all capacity after clear" {
    // Fail each allocation once, including the second reservation when
    // both the leaf and internal arrays grow. Force relocation on growth.
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    var tree = BoundsTree.init(failing.allocator());
    defer tree.deinit();

    var failures: usize = 0;
    for (0..item_count) |i| {
        const b = rect(@floatFromInt(i * 3), 0, 5, 5);
        const before = tree.scene_bounds;
        const max_before = tree.max_leaf;
        while (true) {
            const result = tree.insert(b, .quad, .shadow) catch |err| {
                if (err != error.OutOfMemory or !failing.has_induced_failure) return err;
                try testing.expect(std.meta.eql(before, tree.scene_bounds));
                try testing.expect(std.meta.eql(max_before, tree.max_leaf));
                try testing.expectEqual(i, (try checkInvariants(&tree, i)).count);
                const expected_key = if (i == 0) 0 else makeKey(@intCast(i), .quad);
                try testing.expectEqual(expected_key, tree.findMaxKeyAbove(NodeBounds.fromBounds(b), 0).key);
                failing.has_induced_failure = false;
                failing.fail_index += 1;
                failures += 1;
                continue;
            };
            try testing.expectEqual(i + 1, result);
            break;
        }
    }
    try testing.expect(failures > 3);
    try testing.expectEqual(failures, failing.allocations);
    try testing.expect((try checkInvariants(&tree, item_count)).height >= 4);
    tree.clear();
    _ = try checkInvariants(&tree, 0);
    // The next allocation still fails. This identical frame must fit.
    for (0..item_count) |i| {
        const b = rect(@floatFromInt(i * 3), 0, 5, 5);
        try testing.expectEqual(i + 1, try tree.insert(b, .quad, .shadow));
    }
    try testing.expectEqual(failures, failing.allocations);
    try testing.expect(!failing.has_induced_failure);
    try testing.expectEqual(item_count, (try checkInvariants(&tree, item_count)).count);
}

test "page ID capacity and draw order exhaustion never wrap" {
    try checkPageLimit(page_limit - 1, 1);
    try checkPageLimit(page_limit, 0);
    try testing.expectError(error.PageLimitExceeded, checkPageLimit(page_limit, 1));
    try testing.expectError(error.PageLimitExceeded, checkPageLimit(page_limit - 3, 4));
    var tree = BoundsTree.init(testing.allocator);
    defer tree.deinit();
    const b = rect(0, 0, 100, 100);
    _ = try tree.insert(b, .quad, .shadow);
    // Put the sole leaf at the last representable order without inserting
    // four billion overlapping primitives.
    const last = std.math.maxInt(u32);
    const key = makeKey(last, .quad);
    tree.tiers[0].leaf_pages.items[0].keys[0] = key;
    tree.tiers[0].root_max_key = key;
    tree.max_leaf.?.key = key;
    try testing.expectError(error.DrawOrderOverflow, tree.insert(b, .quad, .shadow));
    try testing.expectEqual(last, try tree.insert(b, .quad, .quad));
    try testing.expectEqual(1, try tree.insert(rect(200, 200, 10, 10), .quad, .shadow));
    _ = try checkInvariants(&tree, 3);
}

test "signed corner keys match scaled pixel order and preserve NaN payloads" {
    for (edge_values) |a| {
        const key = encode(.init(a));
        try testing.expectEqual(geometry.canonicalFloatBits(a), @as(u32, @bitCast(decode(key))));
        for (edge_values) |b| {
            try testing.expectEqual(geometry.canonicalFloatCmp(a, b), std.math.order(key, encode(.init(b))));
        }
    }
    var gen = std.Random.DefaultPrng.init(0xcd034eab);
    const rng = gen.random();
    for (0..10000) |_| {
        const a: f32 = @bitCast(rng.int(u32));
        const b: f32 = @bitCast(rng.int(u32));
        const key = encode(.init(a));
        try testing.expectEqual(geometry.canonicalFloatBits(a), @as(u32, @bitCast(decode(key))));
        try testing.expectEqual(geometry.canonicalFloatCmp(a, b), std.math.order(key, encode(.init(b))));
    }
}

test "vector corner encoding matches four scalar encodings including inverted extents" {
    var gen = std.Random.DefaultPrng.init(0x4289_7ca5);
    const rng = gen.random();
    for (0..4096) |i| {
        const b = rect(
            edge_values[i % edge_values.len],
            @bitCast(rng.int(u32)),
            uniform(rng, -30, 30),
            uniform(rng, -30, 30),
        );
        try testing.expectEqual(NodeBounds{
            .min_x = encode(b.left()),
            .min_y = encode(b.top()),
            .max_x = encode(b.right()),
            .max_y = encode(b.bottom()),
        }, NodeBounds.fromBounds(b));
    }
}

test "SIMD masks exclude unused slots and choose the same subtree as scalar geometry" {
    try testing.expectEqual(16, @alignOf(BoundsLanes));
    try testing.expectEqual(128, @sizeOf(BoundsLanes));
    try testing.expectEqual(4, @sizeOf(NodeId));
    try testing.expectEqual(208, @sizeOf(LeafPage));
    try testing.expectEqual(240, @sizeOf(InternalPage));
    var gen = std.Random.DefaultPrng.init(0x7a21_fbd8);
    const rng = gen.random();
    for (0..2048) |iteration| {
        var inputs: [page_capacity + 1]ScaledBounds = undefined;
        const scenario: Scenario = if (iteration % 2 == 0) .edge_values else .overlap;
        scenario.generate(rng, &inputs);
        const q = inputs[page_capacity];
        const query = NodeBounds.fromBounds(q);
        var page: InternalPage = .{};
        var hits: u8 = 0;
        var contained: u8 = 0;
        var containers: usize = 0;
        var unique: usize = 0;
        var best: usize = 0;
        var best_size: f32 = 0;
        var best_growth: f32 = 0;
        for (inputs[0..page_capacity], 0..) |b, i| {
            const corners = NodeBounds.fromBounds(b);
            const bit = @as(u8, 1) << @intCast(i);
            page.push(.{ .bounds = corners, .key = i + 1, .child = .{ .index = @intCast(i), .leaf = true } });
            if (b.intersects(q)) hits |= bit;
            if (query.contains(corners)) contained |= bit;
            try testing.expectEqual(hits, page.intersectionMask(query));
            try testing.expectEqual(contained, page.lanes.containedMask(query) & page.used_mask);
            const size = corners.halfPerimeter();
            const growth = corners.unite(query).halfPerimeter() - size;
            if (i == 0 or growth < best_growth or (growth == best_growth and size < best_size)) {
                best = i;
                best_size = size;
                best_growth = growth;
            }
            if (corners.contains(query)) {
                containers += 1;
                unique = i;
            }
            try testing.expectEqual(if (containers == 1) unique else best, chooseSubtree(&page, query));
        }
    }
}

test "splits partition by the longer axis, prefer x on ties and preserve child identities" {
    var pages = try std.ArrayList(InternalPage).initCapacity(testing.allocator, 2);
    defer pages.deinit(testing.allocator);
    for ([_]f32{ 0.5, 1, 2 }) |y_scale| {
        pages.clearRetainingCapacity();
        pages.appendAssumeCapacity(.{});
        var extra: InternalPage.Entry = undefined;
        for (0..9) |i| {
            const y: f32 = @floatFromInt(i);
            const item: InternalPage.Entry = .{
                .bounds = NodeBounds.fromBounds(rect(8 - y, y * y_scale, 1, 1)),
                .key = makeKey(@intCast(i / 3 + 1), .quad),
                .child = .{ .index = @intCast(i), .leaf = true },
            };
            if (i == 8) extra = item else pages.items[0].push(item);
        }
        const parts = InternalPage.split(&pages, 0, extra);
        const expected: [9]u31 = if (y_scale > 1)
            .{ 0, 1, 2, 3, 4, 5, 6, 7, 8 }
        else
            .{ 5, 8, 7, 6, 2, 1, 0, 4, 3 };
        try testing.expectEqual(4, pages.items[0].len);
        try testing.expectEqual(5, pages.items[1].len);
        for (pages.items, [_]InternalPage.Entry{ parts.left, parts.right }, 0..) |*page, summary, index| {
            try testing.expect(!summary.child.leaf and summary.child.index == index);
            try testing.expectEqual(page.maxKey(), summary.key);
            try testing.expectEqual(page.bounds(), summary.bounds);
            for (0..page.len) |slot| {
                const id = expected[4 * index + slot];
                try testing.expectEqual(id, page.children[slot].index);
                try testing.expectEqual(makeKey(id / 3 + 1, .quad), page.keys[slot]);
                const y: f32 = @floatFromInt(id);
                try testing.expectEqual(NodeBounds.fromBounds(rect(8 - y, y * y_scale, 1, 1)), page.lanes.get(slot));
            }
        }
    }
}

test "page splits match scalar stable sorts for exceptional coordinates, ties and high draw orders" {
    const Entry = InternalPage.Entry;
    const Reference = struct {
        fn center(vertical: bool, entry: Entry) i32 {
            const b = entry.bounds;
            return if (vertical) centerKey(b.min_y, b.max_y) else centerKey(b.min_x, b.max_x);
        }

        fn byCenter(vertical: bool, lhs: Entry, rhs: Entry) bool {
            return center(vertical, lhs) < center(vertical, rhs);
        }

        fn byKey(_: void, lhs: Entry, rhs: Entry) bool {
            return lhs.key < rhs.key;
        }
    };

    var pages = try std.ArrayList(InternalPage).initCapacity(testing.allocator, 2);
    defer pages.deinit(testing.allocator);
    var gen = std.Random.DefaultPrng.init(0xd3f4_0835);
    const rng = gen.random();
    const scenarios = [_]Scenario{ .edge_values, .negative_sizes, .random, .overlap };
    for (0..1024) |iteration| {
        pages.clearRetainingCapacity();
        pages.appendAssumeCapacity(.{});
        var inputs: [page_capacity + 1]ScaledBounds = undefined;
        scenarios[iteration % scenarios.len].generate(rng, &inputs);
        inputs[2] = inputs[1];
        inputs[page_capacity] = inputs[5];
        var expected: [inputs.len]Entry = undefined;
        var cover = NodeBounds.fromBounds(inputs[0]);
        for (inputs, 0..) |input, i| {
            const order = std.math.maxInt(u32) - rng.uintLessThan(u32, 3);
            const entry: Entry = .{
                .bounds = NodeBounds.fromBounds(input),
                .key = makeKey(order, .native_view),
                .child = .{ .index = @intCast(i), .leaf = true },
            };
            cover = cover.unite(entry.bounds);
            if (i == page_capacity) {
                expected[i] = entry;
            } else {
                pages.items[0].push(entry);
            }
        }
        for (0..page_capacity) |slot| expected[slot] = pages.items[0].entry(slot);
        const actual = InternalPage.split(&pages, 0, expected[page_capacity]);
        const vertical = heuristicExtent(cover.min_y, cover.max_y) > heuristicExtent(cover.min_x, cover.max_x);
        std.mem.sort(Entry, &expected, vertical, Reference.byCenter);
        for (pages.items, [_]Entry{ actual.left, actual.right }, 0..) |*page, summary, index| {
            const part: []Entry = if (index == 0) expected[0..split_left_len] else expected[split_left_len..];
            std.mem.sort(Entry, part, {}, Reference.byKey);
            try testing.expectEqual(part.len, page.len);
            try testing.expectEqual(page.summary(index), summary);
            try Audit.checkKeys(page, split_left_len);
            for (part, 0..) |entry, slot| try testing.expectEqual(entry, page.entry(slot));
        }
    }
}

test "cached tier thresholds stay exact across expansion, clear and allocation failure" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
    var tree = BoundsTree.init(failing.allocator());
    defer tree.deinit();
    _ = try tree.insert(rect(0, 0, 100, 100), .quad, .quad);
    try testing.expectEqual(@as(f32, 200 * large_tier_min_fraction), tree.large_threshold);
    try testing.expectEqual(@as(f32, 200 * medium_tier_min_fraction), tree.medium_threshold);
    // Inserting a contained rectangle keeps the thresholds unchanged.
    _ = try tree.insert(rect(10, 10, 4, 4), .monochrome_sprite, .underline);
    try testing.expectEqual(@as(f32, 200 * large_tier_min_fraction), tree.large_threshold);
    // Expanding to 115 by 115 gives a half-perimeter of 230. The new
    // rectangle has 40, between 230/16 and 230/4, in the empty middle tier.
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, tree.insert(rect(95, 95, 20, 20), .underline, .underline));
    try testing.expect(failing.has_induced_failure);
    try testing.expectEqual(@as(f32, 200), tree.scene_bounds.?.halfPerimeter());
    try testing.expectEqual(@as(f32, 200 * medium_tier_min_fraction), tree.medium_threshold);
    try testing.expectEqual(@as(f32, 200 * large_tier_min_fraction), tree.large_threshold);
    failing.fail_index = std.math.maxInt(usize);
    // Expand scene bounds and verify cached thresholds match recomputed scene bounds.
    _ = try tree.insert(rect(0, 0, 400, 400), .shadow, .shadow);
    const total = tree.scene_bounds.?.halfPerimeter();
    try testing.expectEqual(total * large_tier_min_fraction, tree.large_threshold);
    try testing.expectEqual(total * medium_tier_min_fraction, tree.medium_threshold);
    tree.clear();
    try testing.expectEqual(@as(f32, 0), tree.large_threshold);
    try testing.expectEqual(@as(f32, 0), tree.medium_threshold);
}

test "local cell conversion is monotone on signed corner keys including saturation and special values" {
    var gen = std.Random.DefaultPrng.init(0x1956_2d17_b654_ad19);
    const rng = gen.random();
    const special = [_]i32{ std.math.minInt(i32), -0x7f800001, -0x4d800001, -1, 0, 1, 0x4d800000, 0x7f800000, std.math.maxInt(i32) };
    for (0..65536) |i| {
        const x = if (i < special.len) special[i] else rng.int(i32);
        const y = rng.int(i32);
        const b: NodeBounds = .{
            .min_x = x,
            .max_x = x +| 1,
            .min_y = @min(x, y),
            .max_y = @max(x, y),
        };
        for ([_]usize{ 1, 2 }) |tier| {
            const cells = CellRange.from(b, tier);
            try testing.expect(cells.x0 <= cells.x1 and cells.y0 <= cells.y1);
            const width: i32 = if (tier == 1) 128 else 32;
            const clamped = std.math.clamp(x, -0x4d800001, 0x4d800000);
            const want = @divFloor(@as(i32, @intFromFloat(decode(clamped))), width);
            try testing.expectEqual(want, cells.x0);
            try testing.expectEqual(@as(usize, @intCast(@mod(want, 32))), LocalPages.bucket(cells.x0));
        }
    }
}

test "local pages and tree overflow agree with flat paint history at fractional seams and hash aliases" {
    var tree = BoundsTree.init(testing.allocator);
    defer tree.deinit();
    var history: [384]OracleEntry = undefined;
    var gen = std.Random.DefaultPrng.init(0x782a_31ba_cc24_1410);
    const rng = gen.random();
    for (0..4) |frame| {
        tree.clear();
        try OracleEntry.check(&tree, &history, 0, rect(-256, -256, 512, 512), .shadow, .shadow);
        try OracleEntry.check(&tree, &history, 1, rect(103.25, 100.5, 80.25, 40.5), .path, .quad);
        // Distinct entries in a single cell, including the first item
        // beyond its page limit. A spill must remain visible to the grid.
        const count = LocalPages.chain_limit * page_capacity + 8;
        for (0..count) |i| {
            const x = -31.875 + @as(f32, @floatFromInt(i % 8)) * 3;
            const y = -31.875 + @as(f32, @floatFromInt(i / 8)) * 3;
            try OracleEntry.check(&tree, &history, i + 2, rect(x, y, 1.375, 1.375), .quad, .quad);
        }
        try testing.expectEqual(LocalPages.chain_limit, tree.tiers[2].local.pages.items.len);
        try testing.expect(tree.tiers[2].root != null and tree.tiers[1].local.max_key != 0);
        try OracleEntry.check(&tree, &history, count + 2, rect(-32, -32, 29, 17), .shadow, .shadow);
        for (count + 3..history.len) |i| {
            const tile: f32 = if (frame & 1 != 0) 128 else 32;
            const x = @as(f32, @floatFromInt(rng.int(i8))) * tile;
            const y = @as(f32, @floatFromInt(rng.int(i8))) * tile;
            const b = switch (i % 8) {
                0 => rect(x - 0.125, y, 0.25, tile),
                1 => rect(x + tile * LocalPages.side, y - 0.25, tile, tile + 0.5),
                2 => rect(x, y, -0.25, 0),
                3 => rect(-0.0, -0.25, 0.25, 32.125),
                4 => rect(-1e30, -1e30, 2e30, 2e30),
                5 => rect(-32.125, -32, 64.25, 64),
                6 => rect(-1.5, -1.5, 0.0625, 0.125),
                else => rect(x, y, tile * 0.875, tile * 0.25),
            };
            try OracleEntry.check(&tree, &history, i, b, randomKind(rng, &all_kinds), randomKind(rng, &all_kinds));
        }
        _ = try checkInvariants(&tree, history.len);
    }
}

test "failed local page allocation cannot publish a link or change a draw order" {
    var fail = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
    var tree = BoundsTree.init(fail.allocator());
    defer tree.deinit();
    var history: [128]OracleEntry = undefined;
    try OracleEntry.check(&tree, &history, 0, rect(-512, -512, 1024, 1024), .shadow, .shadow);
    fail.fail_index = fail.alloc_index;
    var failures: usize = 0;
    for (1..history.len) |i| {
        const b = rect(-510.5 + @as(f32, @floatFromInt(i % 16)) * 32, -509.5 + @as(f32, @floatFromInt(i / 16)) * 32, 4.25, 4.25);
        const before = tree.max_leaf;
        const scene = tree.scene_bounds;
        while (true) {
            const order = tree.insert(b, .quad, .quad) catch |err| {
                if (err != error.OutOfMemory or !fail.has_induced_failure) return err;
                try testing.expectEqual(before, tree.max_leaf);
                try testing.expectEqual(scene, tree.scene_bounds);
                try testing.expectEqual(i, (try checkInvariants(&tree, i)).count);
                const prior = OracleEntry.maximum(history[0..i], b);
                try testing.expectEqual(makeKey(prior.order, prior.kind), tree.findMaxKeyAbove(NodeBounds.fromBounds(b), 0).key);
                fail.has_induced_failure = false;
                fail.fail_index += 1;
                failures += 1;
                continue;
            };
            try testing.expectEqual(1, order);
            history[i] = .{ .bounds = b, .kind = .quad, .order = order };
            break;
        }
    }
    try testing.expect(failures >= 3);
    try testing.expectEqual(history.len, (try checkInvariants(&tree, history.len)).count);
}

test "local draw order overflow leaves the searched and cached winners intact" {
    var tree = BoundsTree.init(testing.allocator);
    defer tree.deinit();
    _ = try tree.insert(rect(-256, -256, 512, 512), .shadow, .shadow);
    const a = rect(-36.5, 1, 9, 4);
    const b = rect(64, 1, 8, 4);
    _ = try tree.insert(a, .quad, .quad);
    _ = try tree.insert(b, .quad, .quad);
    const local = &tree.tiers[2].local;
    const last = std.math.maxInt(u32);
    const key = makeKey(last, .quad);
    try testing.expectEqual(2, local.pages.items.len);
    for (local.pages.items) |*page| {
        page.leaf.keys[0] = key;
        page.chain_max = key;
    }
    local.directory.?[0].max_key = key;
    local.max_key = key;
    tree.max_leaf.?.key = key;
    for ([_]ScaledBounds{ a, b }) |bounds| {
        try testing.expectError(error.DrawOrderOverflow, tree.insert(bounds, .quad, .shadow));
        try testing.expectEqual(last, try tree.insert(bounds, .quad, .quad));
        try testing.expectEqual(3, (try checkInvariants(&tree, 3)).count);
    }
}

test "subtree containment ignores stale lanes and breaks ties by perimeter" {
    var page = InternalPage{};
    const b = NodeBounds.fromBounds(rect(-3, -2, 1, 1));
    const large = NodeBounds.fromBounds(rect(-8, -8, 16, 16));
    const outside = NodeBounds.fromBounds(rect(10, 10, 1, 1));
    for (0..page_capacity) |slot| {
        page.len = @intCast(slot + 1);
        page.used_mask = @intCast((@as(u16, 1) << @intCast(page.len)) - 1);
        for (0..page_capacity) |i| page.lanes.set(i, if (i < slot) outside else large);
        try testing.expectEqual(slot, chooseSubtree(&page, b));
    }
    page.lanes.set(1, b);
    page.lanes.set(3, b);
    try testing.expectEqual(1, chooseSubtree(&page, b));
    page.len = 2;
    page.used_mask = 3;
    page.lanes.set(1, NodeBounds.fromBounds(rect(-5, -2, 1, 1)));
    try testing.expectEqual(1, chooseSubtree(&page, b));
}
