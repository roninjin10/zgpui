//! Stable node identities. Zig rewrite under Apache-2.0 of crates/gpui/src/
//! element.rs (PathHash), window.rs (ElementId), elements/text.rs and
//! window/a11y.rs (synthetic children) at 8033604e6b36.
//! Use the supplied global hash directly when the window already maintains it.
//! Otherwise these helpers implement the pinned 64-bit GPUI identity encoding.
const std = @import("std");
const NodeId = @import("types.zig").NodeId;
pub const ElementId = @import("../element/id.zig").ElementId;
pub const PathHash = @import("../element/id.zig").PathHash;

const Sip = std.hash.SipHash64(1, 3);

fn feed(hash: *Sip, key: anytype) void {
    const T = @TypeOf(key);
    switch (@typeInfo(T)) {
        .comptime_int => if (key < 0) feed(hash, @as(i64, key)) else feed(hash, @as(u64, key)),
        .int => |info| {
            if (info.bits % 8 != 0) @compileError("use byte-sized integer keys");
            var bytes: [info.bits / 8]u8 = undefined;
            std.mem.writeInt(T, &bytes, key, .little);
            hash.update(&bytes);
        },
        .bool => feed(hash, @as(u8, @intFromBool(key))),
        .enum_literal => feed(hash, @tagName(key)),
        .@"enum" => feed(hash, @as(u64, @intCast(@backingInt(key)))),
        .pointer => |p| {
            if (p.size == .one and @typeInfo(p.child) == .array and @typeInfo(p.child).array.child == u8 or
                p.size == .slice and p.child == u8)
            {
                hash.update(key);
                hash.update(&.{0xff});
            } else if (p.size == .slice) {
                feed(hash, @as(u64, key.len));
                for (key) |item| feed(hash, item);
            } else @compileError("use a value or slice as a synthetic ID key");
        },
        .array => {
            feed(hash, @as(u64, key.len));
            for (key) |item| feed(hash, item);
        },
        .@"struct" => |info| {
            if (@hasDecl(T, "hashA11yKey")) return key.hashA11yKey(hash);
            inline for (info.field_names) |name| feed(hash, @field(key, name));
        },
        .optional => {
            feed(hash, @as(u64, @intFromBool(key != null)));
            if (key) |v| feed(hash, v);
        },
        .@"union" => {
            feed(hash, std.meta.activeTag(key));
            switch (key) {
                inline else => |v| feed(hash, v),
            }
        },
        .void => {},
        else => @compileError("unsupported synthetic ID key type " ++ @typeName(T)),
    }
}

/// Parent-scoped DefaultHasher encoding. Integer widths matter. Byte strings
/// are encoded as str, tuples as successive values, never pointer addresses.
pub fn syntheticNodeId(parent: NodeId, key: anytype) NodeId {
    var hash = Sip.init(&@splat(0));
    feed(&hash, parent);
    feed(&hash, key);
    return hash.finalInt();
}
