//! Geometry refinements are sparse values. Omitted fields leave the current
//! value intact, including when multiple refinements are layered together.
const std = @import("std");
const arithmetic = @import("arithmetic.zig");

/// The same algorithm applies to both a full shape and its partial update.
/// In a bounds refinement the two fields are whole Point and Size values,
/// reflecting GPUI's lack of a nested refinement annotation on those fields.
pub fn Updates(comptime Target: type, comptime Change: type) type {
    return struct {
        const fields = @typeInfo(Change).@"struct".field_names;

        pub fn refine(self: *Target, change: Change) void {
            inline for (fields) |field| {
                if (@field(change, field)) |value| @field(self, field) = value;
            }
        }

        pub fn refined(self: Target, change: Change) Target {
            var result = self;
            refine(&result, change);
            return result;
        }

        pub fn fromCascade(layers: []const ?Change) Target {
            var result: Target = .{};
            for (layers) |layer| {
                if (layer) |change| refine(&result, change);
            }
            return result;
        }

        fn matches(comptime field: []const u8, self: Target, change: Change) bool {
            const actual = @field(self, field);
            if (Target == Change) {
                const present = actual orelse return @field(change, field) == null;
                return arithmetic.eql(present, @field(change, field) orelse return false);
            }
            return arithmetic.eql(actual, @field(change, field) orelse return false);
        }

        pub fn isSupersetOf(self: Target, change: Change) bool {
            inline for (fields) |field| {
                if (@field(change, field) != null and !matches(field, self, change)) return false;
            }
            return true;
        }

        /// Return fields of self not already present with equal values in change.
        pub fn subtract(self: Target, change: Change) Change {
            var result: Change = .{};
            inline for (fields) |field| {
                if (!matches(field, self, change)) @field(result, field) = @field(self, field);
            }
            return result;
        }

        pub fn isEmpty(self: Change) bool {
            inline for (fields) |field| {
                if (@field(self, field) != null) return false;
            }
            return true;
        }

        pub fn isSome(self: Change) bool {
            return !isEmpty(self);
        }

        pub fn jsonStringify(self: Change, out: *std.json.Stringify) std.json.Stringify.Error!void {
            try out.beginObject();
            inline for (fields) |field| {
                if (@field(self, field)) |value| {
                    try out.objectField(field);
                    try out.write(value);
                }
            }
            try out.endObject();
        }
    };
}
