//! Leaf contexts and device-space measurement. Zig rewrite under Apache-2.0
//! of crates/gpui/src/taffy.rs. Zafi borrows each boxed context from the engine.

const std = @import("std");
const z = @import("zafi");
const g = @import("../geometry.zig");
const snap = @import("rounding.zig");
const Allocator = std.mem.Allocator;

/// A logical-pixel constraint, or an intrinsic sizing request.
pub const AvailableSpace = union(enum) {
    definite: g.Pixels,
    min_content,
    max_content,

    pub const default: AvailableSpace = .min_content;

    pub fn minSize() g.Size(AvailableSpace) {
        return .init(.min_content, .min_content);
    }

    pub fn maxSize() g.Size(AvailableSpace) {
        return .init(.max_content, .max_content);
    }

    pub fn fromPixels(pixels: g.Pixels) AvailableSpace {
        return .{ .definite = pixels };
    }

    pub fn fromSize(size: g.Size(g.Pixels)) g.Size(AvailableSpace) {
        return .init(.fromPixels(size.width), .fromPixels(size.height));
    }

    pub fn eql(self: AvailableSpace, other: AvailableSpace) bool {
        return switch (self) {
            .definite => |value| other == .definite and value.eql(other.definite),
            .min_content => other == .min_content,
            .max_content => other == .max_content,
        };
    }

    pub fn toDevice(self: AvailableSpace, scale_factor: f32) z.AvailableSpace {
        return switch (self) {
            .definite => |v| .{ .definite = v.value * scale_factor },
            .min_content => .min_content,
            .max_content => .max_content,
        };
    }

    pub fn fromDevice(space: z.AvailableSpace, scale_factor: f32) AvailableSpace {
        return switch (space) {
            .definite => |v| .fromPixels(snap.logicalMeasurementLimit(v, scale_factor)),
            .min_content => .min_content,
            .max_content => .max_content,
        };
    }
};

pub const KnownDimensions = g.Size(?g.Pixels);
pub const Constraints = g.Size(AvailableSpace);

/// The content box and optional distance from its top to the first baseline.
/// Both are in logical pixels. The adapter adds the border and padding.
pub const LeafMeasurement = struct {
    size: g.Size(g.Pixels),
    first_baseline: ?g.Pixels = null,
};

fn drop(value: anytype, allocator: Allocator) void {
    const T = @TypeOf(value.*);
    if (comptime std.meta.hasFn(T, "deinit")) {
        if (@typeInfo(@TypeOf(T.deinit)).@"fn".param_types.len == 1)
            value.deinit()
        else
            value.deinit(allocator);
    }
}

/// Type erasure is confined to the Zafi boundary. All callbacks inside an
/// engine share the same per-pass context type.
pub fn Measurements(comptime Context: type) type {
    return struct {
        /// Allocated once, separately from the movable engine. References to
        /// Window/App are installed only for the synchronous layout pass.
        pub const Pass = struct {
            scale_factor: f32,
            context: Context,
            failure: ?anyerror = null,
        };

        pub const Header = struct {
            pass: *Pass,
            type_id: *const u8,
            invoke: *const fn (*Header, KnownDimensions, Constraints, bool) anyerror!LeafMeasurement,
            destroy: *const fn (*Header, Allocator) void,

            pub fn fromPtr(ptr: ?*anyopaque) ?*Header {
                return @ptrCast(@alignCast(ptr));
            }
        };

        /// One allocation contains the erased header, mutable closure and key.
        pub fn Box(comptime K: type, comptime Function: type, comptime simple: bool) type {
            const F = if (@typeInfo(Function) == .@"fn") *const Function else Function;
            const is_function = @typeInfo(F) == .pointer and @typeInfo(@typeInfo(F).pointer.child) == .@"fn";
            return struct {
                const Self = @This();
                // Mutable storage gives each specialization a distinct address.
                var type_id: u8 = 0;
                header: Header,
                key: K,
                callback: F,

                pub fn cast(header: *Header) ?*Self {
                    return if (header.type_id == &type_id) @alignCast(@fieldParentPtr("header", header)) else null;
                }

                pub fn init(pass: *Pass, key: K, callback: F) Self {
                    return .{
                        .header = .{ .pass = pass, .type_id = &type_id, .invoke = invoke, .destroy = destroy },
                        .key = key,
                        .callback = callback,
                    };
                }

                pub fn replace(self: *Self, allocator: Allocator, key: K, reuse: anytype, callback: F) bool {
                    var next = key;
                    // Two ordinary functions can have the same Zig signature.
                    // Distinguish them as Rust distinguishes closure types.
                    const same_fn = !is_function or self.callback == callback;
                    const reused = same_fn and reuse(&next, &self.key);
                    drop(&self.key, allocator);
                    drop(&self.callback, allocator);
                    self.key = next;
                    self.callback = callback;
                    return reused;
                }

                fn destroy(header: *Header, allocator: Allocator) void {
                    const self = cast(header).?;
                    drop(&self.key, allocator);
                    drop(&self.callback, allocator);
                    allocator.destroy(self);
                }

                fn invoke(header: *Header, known: KnownDimensions, space: Constraints, final: bool) anyerror!LeafMeasurement {
                    const self = cast(header).?;
                    const cx = header.pass.context;
                    const args = if (simple) .{ known, space, cx } else .{ @as(*const K, &self.key), known, space, final, cx };
                    const result = if (is_function)
                        @call(.auto, self.callback, args)
                    else if (@typeInfo(F) == .pointer)
                        @call(.auto, @typeInfo(F).pointer.child.measure, .{self.callback} ++ args)
                    else
                        @call(.auto, F.measure, .{&self.callback} ++ args);
                    const output = if (@typeInfo(@TypeOf(result)) == .error_union) try result else result;
                    return if (@TypeOf(output) == g.Size(g.Pixels)) .{ .size = output } else output;
                }
            };
        }

        const Probe = struct {
            header: *Header,
            final: bool,
            baseline: ?f32 = null,

            fn measure(raw: ?*anyopaque, known: z.Size(?f32), space: z.Size(z.AvailableSpace)) z.Size(f32) {
                const self: *Probe = @ptrCast(@alignCast(raw.?));
                const pass = self.header.pass;
                const scale = pass.scale_factor;
                const zero = z.Size(f32){ .width = 0, .height = 0 };
                if (pass.failure != null) return zero;
                const result = self.header.invoke(self.header, .{
                    .width = if (known.width) |v| snap.logicalMeasurementLimit(v, scale) else null,
                    .height = if (known.height) |v| snap.logicalMeasurementLimit(v, scale) else null,
                }, .{
                    .width = .fromDevice(space.width, scale),
                    .height = .fromDevice(space.height, scale),
                }, self.final) catch |err| {
                    // The Zafi callback is infallible. Report the first error
                    // at the pass boundary and invalidate all partial results.
                    pass.failure = err;
                    return zero;
                };
                if (result.first_baseline) |baseline| self.baseline = snap.roundToDevicePixel(baseline.value, scale);
                const size = snap.snapMeasuredSizeToDevicePixels(result.size, scale);
                return .{ .width = size.width, .height = size.height };
            }
        };

        pub fn computeLeaf(raw: ?*anyopaque, input: z.LayoutInput, _: z.NodeId, style: *const z.Style) z.LayoutOutput {
            const header = Header.fromPtr(raw) orelse return z.compute_leaf_layout(input, style, null, null);
            var probe = Probe{ .header = header, .final = input.run_mode == .perform_layout };
            var output = z.compute_leaf_layout(input, style, &probe, Probe.measure);
            if (probe.baseline) |baseline| {
                // Vertical percentages, too, resolve against the parent's width.
                const basis = input.parent_size.width orelse 0;
                const content_top = style.padding.top.resolve(basis) + style.border.top.resolve(basis);
                output.baselines.first = content_top + baseline;
            }
            return output;
        }
    };
}

test "min, max and definite space round-trip between coordinate systems" {
    const t = std.testing;
    try t.expectEqual(AvailableSpace.minSize(), Constraints{});
    const size = AvailableSpace.fromSize(.init(g.px(30), g.px(22.5)));
    try t.expect(size.eql(size) and !size.eql(AvailableSpace.minSize()));
    try t.expectEqual(36, size.width.toDevice(1.2).definite);
    try t.expectEqual(size.width, AvailableSpace.fromDevice(.{ .definite = 36 }, 1.2));
    try t.expectEqual(size.height, AvailableSpace.fromDevice(.{ .definite = 27 }, 1.2));
    inline for (.{ AvailableSpace.minSize(), AvailableSpace.maxSize() }) |intrinsic| {
        try t.expectEqual(intrinsic.width, AvailableSpace.fromDevice(intrinsic.width.toDevice(2), 2));
    }
}
