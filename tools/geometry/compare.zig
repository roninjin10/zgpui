//! Replay the GPUI inputs from cases.rs using only the public Zig operations.
const std = @import("std");
const g = @import("src/geometry.zig");
const r = @import("src/refineable.zig");
const px = g.px;
const point = g.point;
const size = g.size;

const Stream = struct {
    bytes: []const u8,
    index: u32 = 0,
    comparisons: usize = 0,
    failures: usize = 0,

    fn read(self: *Stream, comptime T: type) T {
        if (T == f32) return @bitCast(self.read(u32));
        const n = @sizeOf(T);
        if (self.bytes.len < n) std.debug.panic("truncated GPUI case {d}", .{self.index});
        defer self.bytes = self.bytes[n..];
        return std.mem.readInt(T, self.bytes[0..n], .little);
    }

    /// Compare every component, including the sign bit on zero. Struct
    /// declaration order defines the wire order, independent of ABI layout.
    fn check(self: *Stream, label: []const u8, actual: anytype) void {
        const T = @TypeOf(actual);
        switch (@typeInfo(T)) {
            .@"struct" => |info| {
                inline for (info.field_names) |name| self.check(label, @field(actual, name));
            },
            .optional => self.check(label, actual orelse @as(i32, std.math.minInt(i32))),
            .bool => self.check(label, @as(u32, @intFromBool(actual))),
            .int, .float => {
                const Bits = if (@sizeOf(T) == 8) u64 else u32;
                const expected = self.read(Bits);
                const bits: Bits = @bitCast(actual);
                self.comparisons += 1;
                if (bits != expected) {
                    if (self.failures < 12) std.debug.print(
                        "case {d}, {s}, word {d}: GPUI 0x{x}, Zig 0x{x}\n",
                        .{ self.index, label, self.comparisons, expected, bits },
                    );
                    self.failures += 1;
                }
            },
            else => @compileError("unexpected comparison type " ++ @typeName(T)),
        }
    }
};

const Frame = struct {
    pub const refineable_fields = .{ .position = g.Point(i32), .extent = g.Size(i32) };

    position: g.Point(i32) = .init(1, 2),
    extent: g.Size(i32) = .init(3, 4),
    opacity: ?i32 = 5,
    level: i32 = 6,
};

const D = r.Refineable(Frame);

fn field(mask: u32, i: u5) ?i32 {
    if ((mask >> i) & 1 == 0) return null;
    return @as(i32, @intCast((mask >> 6) & 15)) - 8 + i;
}

fn patch(mask: u32) D.Refinement {
    return .{
        .position = .{ .x = field(mask, 0), .y = field(mask, 1) },
        .extent = .{ .width = field(mask, 2), .height = field(mask, 3) },
        .opacity = field(mask, 4),
        .level = field(mask, 5),
    };
}

fn refinements(out: *Stream, mask: u32) !void {
    const first = patch(mask);
    const second = patch(mask >> 10);
    const last = patch(mask >> 20);
    var cascade = r.Cascade(Frame).init(std.testing.allocator);
    defer cascade.deinit();
    cascade.base().* = first;
    const lo = try cascade.reserve();
    const hi = try cascade.reserve();
    try cascade.set(hi, last);
    try cascade.set(lo, second);
    out.check("first merge", cascade.merged());
    if (mask & (1 << 30) != 0) try cascade.set(lo, null);
    if (mask & (1 << 31) != 0) try cascade.set(hi, first);
    const merged = cascade.merged();
    const value = D.fromCascade(&cascade);
    out.check("merge after replacing slots", merged);
    out.check("fromCascade", value);
    out.check("fromRefinement", D.fromRefinement(merged));
    out.check("isEmpty", r.isEmpty(first));
    out.check("isSome", D.isSome(&first));
    out.check("merged isEmpty", D.isEmpty(&merged));
    out.check("refinement superset", D.isSupersetOf(&merged, &first));
    out.check("base superset", D.isSupersetOf(&value, &second));
    out.check("refinement subtract", D.subtract(&merged, &first));
    out.check("base subtract", D.subtract(&value, &second));
    out.check("refined refinement", D.refined(first, last));
    out.check("refined base", D.refined(value, last));

    const P = g.Point(?i32);
    const clear: P.Refinement = .{ .x = @as(?i32, null) };
    const after = P.init(11, null).refined(clear);
    out.check("clear optional coordinate", after);
    out.check("superset after clearing", after.isSupersetOf(clear));
    const delta = after.subtract(.{});
    out.check("subtract after clearing", delta.x != null and delta.x.? == null);
}

fn run(out: *Stream) !void {
    const a = out.read(u32);
    const b = out.read(u32);
    const mask = out.read(u32);
    const scale = out.read(f32);
    var input: [8]g.Pixels = undefined;
    for (&input) |*val| val.* = px(out.read(f32));
    const x = px(@bitCast(a));
    const y = px(@bitCast(b));
    const signed: i32 = @bitCast(a);
    const order: i32 = switch (x.cmp(y)) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
    out.check("canonical bits", g.canonicalFloatBits(x.value));
    out.check("equality", x.eql(y));
    out.check("ordering", order);
    out.check("toI32", x.toI32());
    out.check("toU32", x.toU32());
    out.check("scaled ceiling", g.DevicePixels.from(g.ScaledPixels.init(x.value)));
    out.check("integer half", g.half(&signed));
    out.check("device half", g.half(g.DevicePixels.init(signed)));
    out.check("scalar isZero", g.isZero(&x));
    out.check("signum", if (std.math.isNan(x.value)) 0 else @as(u32, @bitCast(x.signum())));

    const u, const v, const w, const h, const s, const t, const m, const k = input;
    const rect = g.bounds(point(u, v), size(w, h));
    const other = g.bounds(point(s, t), size(m, k));
    const axis: g.Axis = if (mask & 1 == 0) .vertical else .horizontal;
    const anchor: g.Anchor = @fromBackingInt(@intCast(out.index & 7));
    var edges = g.Edges(g.Pixels){ .top = u, .right = v, .bottom = w, .left = h };
    var corners = g.Corners(g.Pixels){ .top_left = u, .top_right = v, .bottom_right = w, .bottom_left = h };
    out.check("bound corner", rect.corner(anchor));
    out.check("radius", corners.corner(anchor));
    out.check("opposite", rect.corner(anchor.opposite()));
    out.check("other side", rect.corner(anchor.otherSideAlong(axis)));
    out.check("bottom anchor", anchor.isBottom());
    out.check("center anchor", anchor.isCenter());
    out.check("anchored placement", g.Bounds(g.Pixels).fromAnchorAndSize(anchor, rect.origin, rect.size));
    out.check("centered placement", g.Bounds(g.Pixels).centeredAt(rect.origin, rect.size));
    out.check("magnitude", rect.origin.magnitude());
    out.check("relativeTo", rect.origin.relativeTo(other.origin));
    out.check("clamp", rect.origin.clamp(other.origin, other.bottomRight()));
    out.check("minimum size", rect.size.min(other.size));
    out.check("maximum size", rect.size.max(other.size));
    out.check("center", rect.center());
    out.check("half perimeter", rect.halfPerimeter());
    out.check("empty", rect.isEmpty());
    out.check("zero area", rect.isZero());
    out.check("zero origin", rect.origin.isZero());
    out.check("intersects", rect.intersects(other));
    out.check("contains", rect.contains(other.origin));
    out.check("contained", rect.isContainedWithin(other));
    out.check("localize", rect.localize(other.origin) orelse g.Point(g.Pixels){});
    out.check("intersection", rect.intersect(other));
    out.check("union", rect.unite(other));
    out.check("join", rect.join(other));
    out.check("spaceWithin", rect.spaceWithin(other));
    out.check("dilate", rect.dilate(s));
    out.check("inset", rect.inset(s));
    out.check("extend", rect.extend(edges));
    out.check("scale", rect.scale(scale));
    out.check("toDevicePixels", rect.toDevicePixels(scale));
    out.check("toPixels", rect.toDevicePixels(scale).toPixels(scale));
    out.check("edge axis", g.along(&edges, axis));
    out.check("size axis", g.along(rect.size, axis));
    out.check("point axis", g.along(rect.origin, axis.invert()));
    out.check("apply to edges", g.applyAlong(&edges, axis, g.half));
    out.check("apply to point", g.applyAlong(&rect.origin, axis, g.half));
    out.check("apply to size", g.applyAlong(rect.size, axis, g.half));
    out.check("maximum edge", edges.max());
    out.check("maximum radius", corners.max());
    out.check("clamp radii", corners.clampRadiiForQuadSize(rect.size));
    out.check("zero radius", corners.isZero());
    var p = rect.origin;
    p.addAssign(other.origin);
    p.subAssign(rect.origin);
    p.mulAssign(scale);
    var scaled_rect = rect;
    scaled_rect.mulAssign(scale);
    edges.mulAssign(scale);
    corners.mulAssign(scale);
    var distance = u;
    distance.addAssign(v);
    distance.subAssign(h);
    distance.mulAssign(scale);
    distance.divAssign(px(3.25));
    var scaled = distance.scale(scale);
    scaled.divAssign(g.ScaledPixels.init(2.25));
    distance.remAssign(px(5.25));
    scaled.remAssign(g.ScaledPixels.init(7.25));
    out.check("point assignment", p);
    out.check("bounds assignment", scaled_rect);
    out.check("edge assignment", edges);
    out.check("corner assignment", corners);
    out.check("distance assignment", distance);
    out.check("scaled assignment", scaled);
    out.check("mixed-unit product", size(g.rems(u.value), g.rems(v.value)).mul(px(16)));
    out.check("rem fraction", g.relative(w.value).toPixels(.from(g.rems(h.value)), px(16)));
    out.check("golden ratio", g.phi().toPixels(.from(u), px(16)));
    out.check("degrees", g.degrees(u.value).value);
    out.check("gradians", g.gradians(w.value).value);
    out.check("turns", g.turns(v.value).value);
    try refinements(out, mask);
}

test "geometry differential against pinned GPUI" {
    const alloc = std.testing.allocator;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "cases.bin", alloc, .limited(128 * 1024 * 1024));
    defer alloc.free(bytes);
    var stream = Stream{ .bytes = bytes };
    const seed = stream.read(u64);
    const count = stream.read(u32);
    while (stream.index < count) : (stream.index += 1) try run(&stream);
    std.debug.print("seed {d}, {d} cases, {d} comparisons, {d} mismatches\n", .{
        seed, count, stream.comparisons, stream.failures,
    });
    try std.testing.expect(count >= 400);
    try std.testing.expectEqual(0, stream.bytes.len);
    try std.testing.expectEqual(0, stream.failures);
}
