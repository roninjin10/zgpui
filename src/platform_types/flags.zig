//! Zig rewrite under Apache-2.0 of the bitflags used by crates/gpui/src/platform.rs,
//! platform/layer_shell.rs and platform/popup.rs at 8033604e6b36262fd4548998ff5d0091d824ff37.

const std = @import("std");

/// Operations on the wire representation. Named bool fields in each packed
/// struct occupy the low bits. Reserved bits survive round trips via @bitCast.
pub fn Flags(comptime T: type, comptime Int: type, comptime mask: Int) type {
    return struct {
        pub const Named = struct { name: []const u8, value: T };

        // GPUI gives each named flag one distinct bit. Derive its Rust
        // spelling from the packed field, preserving declaration order.
        const named = blk: {
            var entries: [@popCount(mask)]Named = undefined;
            var count: usize = 0;
            var covered: Int = 0;
            for (@typeInfo(T).@"struct".field_names) |field| {
                if (@FieldType(T, field) != bool) continue;
                var flag = T{};
                @field(flag, field) = true;
                covered |= @as(Int, @bitCast(flag));
                const name = upper: {
                    var buf: [field.len]u8 = undefined;
                    _ = std.ascii.upperString(&buf, field);
                    break :upper buf;
                };
                entries[count] = .{ .name = &name, .value = flag };
                count += 1;
            }
            if (covered != mask or count != entries.len)
                @compileError("named flag fields must cover the specified mask");
            break :blk entries;
        };

        /// Match the exact case-sensitive name from the GPUI bitflags declaration.
        pub fn fromName(name: []const u8) ?T {
            for (named) |entry| {
                if (std.mem.eql(u8, name, entry.name)) return entry.value;
            }
            return null;
        }

        pub const NameIterator = struct {
            rest: Int,
            index: usize = 0,

            /// Only flags with a name are yielded. Names have static lifetime.
            pub fn next(it: *NameIterator) ?Named {
                while (it.index < named.len) {
                    const entry = named[it.index];
                    it.index += 1;
                    const bit = bits(entry.value);
                    if (it.rest & bit == 0) continue;
                    it.rest &= ~bit;
                    return entry;
                }
                return null;
            }

            /// Includes unknown bits even when next has returned null.
            pub fn remaining(it: NameIterator) T {
                return fromBitsRetain(it.rest);
            }
        };

        pub const Iterator = struct {
            names: NameIterator,

            /// Unknown bits are grouped into one final value for lossless iteration.
            pub fn next(it: *Iterator) ?T {
                if (it.names.next()) |entry| return entry.value;
                if (it.names.rest == 0) return null;
                const unknown = it.names.remaining();
                it.names.rest = 0;
                return unknown;
            }
        };

        pub fn iterNames(self: T) NameIterator {
            return .{ .rest = bits(self) };
        }

        pub fn iter(self: T) Iterator {
            return .{ .names = iterNames(self) };
        }

        pub fn empty() T {
            return .{};
        }

        pub fn all() T {
            return @bitCast(mask);
        }

        pub fn bits(self: T) Int {
            return @bitCast(self);
        }

        pub fn fromBits(raw: Int) ?T {
            return if (raw & ~mask == 0) @bitCast(raw) else null;
        }

        pub fn fromBitsTruncate(raw: Int) T {
            return @bitCast(raw & mask);
        }

        pub fn fromBitsRetain(raw: Int) T {
            return @bitCast(raw);
        }

        pub fn isEmpty(self: T) bool {
            return self.bits() == 0;
        }

        pub fn isAll(self: T) bool {
            return self.bits() & mask == mask;
        }

        pub fn containsUnknownBits(self: T) bool {
            return self.bits() & ~mask != 0;
        }

        pub fn contains(self: T, other: T) bool {
            return self.bits() & other.bits() == other.bits();
        }

        pub fn intersects(self: T, other: T) bool {
            return self.bits() & other.bits() != 0;
        }

        pub fn bitOr(self: T, other: T) T {
            return @bitCast(self.bits() | other.bits());
        }

        pub fn bitAnd(self: T, other: T) T {
            return @bitCast(self.bits() & other.bits());
        }

        pub fn bitXor(self: T, other: T) T {
            return @bitCast(self.bits() ^ other.bits());
        }

        pub fn difference(self: T, other: T) T {
            return @bitCast(self.bits() & ~other.bits());
        }

        /// bitflags complements only the known bits. Difference preserves
        /// any unknown bits that are absent from the right-hand side.
        pub fn complement(self: T) T {
            return fromBitsTruncate(~self.bits());
        }

        pub fn insert(self: *T, other: T) void {
            self.* = self.bitOr(other);
        }

        pub fn remove(self: *T, other: T) void {
            self.* = self.difference(other);
        }

        pub fn toggle(self: *T, other: T) void {
            self.* = self.bitXor(other);
        }

        pub fn set(self: *T, other: T, value: bool) void {
            if (value) self.insert(other) else self.remove(other);
        }

        pub fn eql(self: T, other: T) bool {
            return self.bits() == other.bits();
        }
    };
}
