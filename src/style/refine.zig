//! Style patches differ from scalar geometry patches in two ways. Fields
//! such as padding are refined recursively. Optional properties such as
//! opacity remain singly optional and an absent value leaves them alone.
const std = @import("std");
const valueEql = @import("../arc_cow.zig").valueEql;
const json = @import("json.zig");

pub fn Updates(comptime T: type, comptime Patch: type) type {
    return struct {
        const fields = @typeInfo(Patch).@"struct";

        pub fn refine(self: *T, patch: Patch) void {
            refineBorrowed(self, &patch);
        }

        pub fn refineBorrowed(self: *T, patch: *const Patch) void {
            inline for (fields.field_names, fields.field_types) |field, Field| {
                const value = @field(patch.*, field);
                if (@typeInfo(Field) == .optional) {
                    if (value) |provided| @field(self, field) = provided;
                } else {
                    @field(self, field).refine(value);
                }
            }
        }

        pub fn refined(self: T, patch: Patch) T {
            var result = self;
            refine(&result, patch);
            return result;
        }

        pub fn fromCascade(layers: []const ?Patch) T {
            var result: T = .{};
            for (layers) |layer| if (layer) |patch| refine(&result, patch);
            return result;
        }

        pub fn isEmpty(self: Patch) bool {
            inline for (fields.field_names, fields.field_types) |field, Field| {
                const value = @field(self, field);
                if (@typeInfo(Field) == .optional) {
                    if (value != null) return false;
                } else if (!value.isEmpty()) return false;
            }
            return true;
        }

        pub fn isSome(self: Patch) bool {
            return !isEmpty(self);
        }

        pub fn eql(self: T, other: T) bool {
            inline for (fields.field_names) |field| {
                if (!valueEql(@field(self, field), @field(other, field))) return false;
            }
            return true;
        }

        pub fn isSupersetOf(self: T, patch: Patch) bool {
            inline for (fields.field_names, fields.field_types) |field, Field| {
                const supplied = @field(patch, field);
                if (@typeInfo(Field) == .optional) {
                    const actual: Field = @field(self, field);
                    if (supplied != null and !valueEql(actual, supplied)) return false;
                } else if (!@field(self, field).isSupersetOf(supplied)) return false;
            }
            return true;
        }

        pub fn subtract(self: T, patch: Patch) Patch {
            var result: Patch = .{};
            inline for (fields.field_names, fields.field_types) |field, Field| {
                const supplied = @field(patch, field);
                if (@typeInfo(Field) == .optional) {
                    const actual: Field = @field(self, field);
                    if (!valueEql(actual, supplied)) @field(result, field) = actual;
                } else {
                    @field(result, field) = @field(self, field).subtract(supplied);
                }
            }
            return result;
        }

        pub fn jsonStringify(self: Patch, out: *std.json.Stringify) std.json.Stringify.Error!void {
            try out.beginObject();
            const count = comptime json.fieldCount(Patch);
            inline for (fields.field_names[0..count], fields.field_types[0..count]) |field, Field| {
                const value = @field(self, field);
                if (@typeInfo(Field) == .optional) {
                    if (value) |provided| {
                        try out.objectField(field);
                        try out.write(provided);
                    }
                } else if (!value.isEmpty()) {
                    try out.objectField(field);
                    try out.write(value);
                }
            }
            try out.endObject();
        }
    };
}
