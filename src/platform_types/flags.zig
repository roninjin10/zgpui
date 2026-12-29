//! Zig rewrite under Apache-2.0 of the bitflags used by crates/gpui/src/platform.rs,
//! platform/layer_shell.rs and platform/popup.rs at 8033604e6b36262fd4548998ff5d0091d824ff37.

/// Operations on the wire representation. Named bool fields in each packed
/// struct occupy the low bits. Reserved bits survive round trips via @bitCast.
pub fn Flags(comptime T: type, comptime Int: type, comptime mask: Int) type {
    return struct {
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
