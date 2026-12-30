//! Differential traces against a flat array of live tiles. This model
//! knows neither the cache's table layout nor its lookup hints.
const std = @import("std");
const a = @import("../atlas.zig");
const g = @import("../geometry.zig");
const builtin = @import("builtin");

pub const trace_limit = 128;
const Paths = [66]u8;
const paths = [_]usize{ 0, 1, 2, 3, 7, 8, 15, 17, 32, 48, 49, 65 };
const Action = enum(u3) { insert, replace, empty, fail, remove, retire, probe, sweep };

fn keyFor(slot: usize, scratch: *Paths) a.AtlasKey {
    if (slot < 12) return .{ .image = .{
        .image_id = @fromBackingInt(33 + 1024 * slot),
        .frame_index = slot % 2,
    } };
    if (slot < 24) {
        // Reuse an unaligned temporary across unrelated inserts. The
        // callback overwrites it before returning the raster.
        const bytes = scratch[1..][0..paths[slot - 12]];
        @memset(bytes, @intCast(slot));
        return .{ .svg = .{ .path = bytes, .size = a.deviceSize(1, 1) } };
    }
    return .{ .glyph = .{
        .font_id = .{ .value = 3 },
        .glyph_id = .{ .value = 5 },
        .font_size = g.px(14),
        .scale_factor = 1,
        .dilation = @intCast((slot - 24) / 4),
        .subpixel_variant = .init(@intCast(slot % 4), 0),
    } };
}

const Raster = struct {
    storage: *Paths,
    action: Action,
    called: bool = false,

    fn build(self: *Raster) !?a.AtlasData {
        if (self.called) return error.DuplicateBuilder;
        self.called = true;
        @memset(self.storage, 0xee);
        return switch (self.action) {
            .fail => error.IntentionalFailure,
            .empty => null,
            else => .{ .size = a.deviceSize(1, 1), .bytes = &.{ 0, 0, 0, 255 } },
        };
    }
};

fn sameKind(target: *const a.AtlasKey, key: a.AtlasKey) bool {
    return std.meta.activeTag(target.*) == std.meta.activeTag(key);
}

/// Use the production cursor and monotone retirement checks with deterministic
/// CPU storage. A stale key can outlive its tile, even after a cursor hit.
pub const RetiringBackend = struct {
    inner: a.HeadlessAtlasBackend,
    retired: u32 = 0,

    pub fn init(allocator: std.mem.Allocator) @This() {
        return .{ .inner = .init(allocator) };
    }
    pub fn deinit(self: *@This()) void {
        self.inner.deinit();
    }
    pub fn reset(self: *@This()) void {
        self.retired = self.inner.next_id;
        self.inner.reset();
    }
    pub fn insert(self: *@This(), kind: a.AtlasTextureKind, image: bool, size: a.DeviceSize, bytes: []const u8) !a.AtlasTile {
        return self.inner.insert(kind, image, size, bytes);
    }
    pub fn remove(self: *@This(), tile: a.AtlasTile) void {
        self.retired = @max(self.retired, tile.tile_id.value);
        self.inner.remove(tile);
    }
    pub fn textureBytes(self: *const @This(), id: a.AtlasTextureId) usize {
        return self.inner.textureBytes(id);
    }
    pub fn isTileLive(self: *const @This(), tile: a.AtlasTile) bool {
        return self.inner.isTileLive(tile);
    }
    pub fn highestRetiredId(self: *const @This()) u32 {
        return self.retired;
    }
    pub const borrowed_hits = true;
};

pub const RetiringAtlas = a.AtlasState(RetiringBackend);

pub fn liveCount(state: anytype) usize {
    if (@TypeOf(state.*) == RetiringAtlas) return state.backend.inner.texture_bytes.count();
    return state.backend.texture_bytes.count();
}

pub fn replay(input: []const u8) !void {
    if (input.len > trace_limit) return error.TraceTooLong;
    try check(a.HeadlessAtlas, input);
    try check(RetiringAtlas, input);
}

fn check(comptime State: type, input: []const u8) !void {
    const allocator = if (builtin.is_test) std.testing.allocator else if (builtin.link_libc) std.heap.c_allocator else std.heap.smp_allocator;
    var state = try State.init(allocator);
    defer state.deinit();
    const atlas = state.platform();
    var live: [32]?a.AtlasTile = @splat(null);
    var scratch: Paths = undefined;
    var highest_id: u32 = 0;
    for (input, 0..) |byte, i| {
        errdefer if (!builtin.is_test) std.debug.print("replay with zig build verify-run -- atlas-replay {x}\n", .{input[0 .. i + 1]});
        const action: Action = @fromBackingInt(@intCast(byte >> 5));
        const slot: usize = byte & 31;
        const key = keyFor(slot, &scratch);
        const expected = &live[slot];
        switch (action) {
            .insert, .replace, .fail, .empty => {
                if (action == .replace) {
                    atlas.remove(key);
                    expected.* = null;
                }
                var raster = Raster{ .storage = &scratch, .action = action };
                var failed = false;
                const tile = atlas.getOrInsertWith(key, .init(&raster, Raster.build)) catch |err| switch (err) {
                    error.IntentionalFailure => blk: {
                        failed = true;
                        break :blk null;
                    },
                    else => return err,
                };
                if (raster.called != (expected.* == null) or failed != (raster.called and action == .fail))
                    return error.WrongBuilderInvocation;
                if (expected.*) |prior| {
                    if (tile == null or !tile.?.eql(prior)) return error.ChangedTile;
                } else if (action == .empty or action == .fail) {
                    if (tile != null) return error.CachedFailedBuild;
                } else {
                    const fresh = tile orelse return error.MissingInsertion;
                    if (fresh.tile_id.value <= highest_id) return error.ReusedTileId;
                    highest_id = fresh.tile_id.value;
                    expected.* = fresh;
                }
            },
            .remove => {
                atlas.remove(key);
                expected.* = null;
            },
            .retire => {
                // Leave a stale key behind, as independent page eviction can.
                if (expected.*) |tile| state.backend.remove(tile);
                expected.* = null;
            },
            .probe => if (!std.meta.eql(expected.*, try atlas.getOrInsertWith(key, .none)))
                return error.AtlasLookupMismatch,
            .sweep => if (slot % 8 == 0) {
                state.handleDeviceLost();
                @memset(&live, null);
            } else {
                atlas.removeWhere(.init(&key, sameKind));
                const range: []?a.AtlasTile = if (slot < 12) live[0..12] else if (slot < 24) live[12..24] else live[24..];
                @memset(range, null);
            },
        }
        if (atlas.contains(keyFor(slot, &scratch)) != (expected.* != null)) return error.WrongPresence;
        var count: usize = 0;
        for (live) |tile| count += @intFromBool(tile != null);
        if (liveCount(&state) != count) return error.WrongLiveCount;
    }
    for (live, 0..) |expected, i| {
        if (!std.meta.eql(expected, try atlas.getOrInsertWith(keyFor(i, &scratch), .none)))
            return error.FinalAtlasMismatch;
    }
}

fn fuzzAtlas(_: void, smith: *std.testing.Smith) !void {
    var bytes: [trace_limit]u8 = undefined;
    const len = smith.slice(&bytes);
    try replay(bytes[0..len]);
}

test "verification atlas fuzz with mutable paths, stale entries and failed builders" {
    const all = "\xff\xff\xff\xff";
    try std.testing.fuzz({}, fuzzAtlas, .{
        .corpus = &.{
            // Repeated hits prime the cursor before independent eviction.
            all ++ "\x00\x00\x00\xa0\xc0\x00",
            all ++ "\x0e\x0e\x0e\xae\x6e\x0e",
            all ++ "\x18\x18\x18\xb8\x58\x18",
            all ++ "\x00\x02\x04\x80\x42\xa4\x64\xc2\x24\xe1",
            all ++ "\x0c\x15\x16\x17\xb5\x15\xb6\x56\xb7\x77\xf1",
            all ++ "\x18\x1a\x1f\xd8\xa0\x38\x98\xe0\xda\x1f",
        },
    });
}
