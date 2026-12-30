//! Zig rewrite under Apache-2.0 of crates/refineable/src/refineable.rs and
//! crates/refineable/derive_refineable/src/derive_refineable.rs in
//! zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! const Label = struct { size: u32 = 12, color: ?u32 = null };
//! const D = Refineable(Label);
//! var label: Label = .{};
//! D.refine(&label, &.{ .size = 16 });
//!
//! The generated D.Refinement is a plain named-field struct with defaults,
//! usable in literals. Derive operations live on D for both Label and its
//! refinement. Mark nested fields with a declaration on the base type, e.g.
//! pub const refineable_fields = .{ .size = Size, .text = TextStyle };
//! A marked field can contain either its base or its existing refinement.
//! For foreign structs, use derive(S, nested_fields) instead.
//!
//! Ordinary pointer and slice fields are views. Owning leaf types provide
//! infallible clone(), deinit() and value-based eql(other). A borrowed patch
//! can be reused after refine. refined and fromRefinement consume their inputs.
//! To borrow a descriptor that can also own its storage, declare the leaf
//! names on the base, e.g. pub const refineable_borrowed_fields = &.{"features"}.
//! These values and their backing slices must outlive the cascade and results.

const std = @import("std");
const values = @import("arc_cow.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const testing = std.testing;

/// Generic IsEmpty dispatch for a named refinement or a generated patch.
/// An optional field is present even if its payload is itself null or zero.
/// Only non-optional fields represent recursive patches.
pub fn IsEmpty(comptime T: type) type {
    return struct {
        pub fn isEmpty(patch: *const T) bool {
            if (comptime std.meta.hasFn(T, "isEmpty")) return patch.isEmpty();
            const info = @typeInfo(T).@"struct";
            inline for (info.field_names, info.field_types) |name, F| {
                const field = &@field(patch, name);
                if (@typeInfo(F) == .optional) {
                    if (field.* != null) return false;
                } else if (!IsEmpty(F).isEmpty(field)) return false;
            }
            return true;
        }
    };
}

/// Accept a patch directly or borrow it without an intermediate copy.
pub fn isEmpty(patch: anytype) bool {
    const T = @TypeOf(patch);
    if (@typeInfo(T) == .pointer) return IsEmpty(@typeInfo(T).pointer.child).isEmpty(patch);
    return IsEmpty(T).isEmpty(&patch);
}

/// Derives the operations and companion field type from a named struct.
pub fn Refineable(comptime S: type) type {
    return derive(S, if (@hasDecl(S, "refineable_fields")) S.refineable_fields else .{});
}

/// Shorthand for the generated field type.
pub fn Refinement(comptime S: type) type {
    return Refineable(S).Refinement;
}

fn nestedOps(comptime nested: anytype, comptime name: []const u8) type {
    const Type = @field(nested, name);
    // An explicit derive(...) permits foreign types to be nested too.
    if (@hasDecl(Type, "Base") and @hasDecl(Type, "Refinement")) return Type;
    return Refineable(Type);
}

fn refinementType(comptime S: type, comptime nested: anytype) type {
    const info = @typeInfo(S).@"struct";
    if (info.is_tuple) @compileError("Refineable requires a struct with named fields");
    for (std.meta.fieldNames(@TypeOf(nested))) |name| {
        if (!@hasField(S, name)) @compileError("unknown refineable field " ++ name);
    }
    var types: [info.field_names.len]type = undefined;
    var attrs: [info.field_names.len]std.lang.Type.Struct.FieldAttributes = undefined;
    for (info.field_names, info.field_types, info.field_attrs, 0..) |name, F, attr, i| {
        if (attr.@"comptime") @compileError("cannot refine comptime field " ++ name);
        const recursive = @hasField(@TypeOf(nested), name);
        const P = if (recursive) blk: {
            const N = nestedOps(nested, name);
            if (F != N.Base and F != N.Refinement)
                @compileError(name ++ " must contain the marked base type or its refinement");
            break :blk N.Refinement;
        } else if (@typeInfo(F) == .optional) F else ?F;
        types[i] = P;
        const empty: P = if (recursive) .{} else null;
        attrs[i] = .{ .default_value_ptr = &empty };
    }
    // A public companion (e.g. PointRefinement) must retain its identity
    // when passed through Cascade or used inside another refinement.
    if (@hasDecl(S, "Refinement")) {
        const R = S.Refinement;
        if (@typeInfo(R).@"struct".field_names.len != info.field_names.len)
            @compileError("unexpected field count in " ++ @typeName(R));
        for (info.field_names, info.field_types, types) |name, F, P| {
            // In Point(?T) the derive saw a generic T, not an Option.
            // Its generated ??T distinguishes clearing a field from no-op.
            if (!@hasField(R, name) or (@FieldType(R, name) != P and
                (@hasField(@TypeOf(nested), name) or @FieldType(R, name) != ?F)))
                @compileError("incompatible refinement field " ++ @typeName(R) ++ "." ++ name);
        }
        return R;
    }
    return @Struct(.auto, null, info.field_names, &types, &attrs);
}

/// Default for a type, independent of any defaults on its containing field.
/// Types with nontrivial defaults may define pub fn default() T.
fn defaultValue(comptime T: type) T {
    if (comptime std.meta.hasFn(T, "default")) return T.default();
    switch (@typeInfo(T)) {
        .@"struct", .@"enum", .@"union" => {
            if (@hasDecl(T, "default") and @TypeOf(T.default) == T) return T.default;
            if (@typeInfo(T) == .@"union" and @hasDecl(T, "ZERO") and @TypeOf(T.ZERO) == T) return T.ZERO;
        },
        else => {},
    }
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            var result: T = undefined;
            inline for (info.field_names, info.field_types, info.field_attrs) |name, F, attr| {
                if (!attr.@"comptime") {
                    @field(result, name) = if (comptime attr.defaultValue(F)) |value| value else defaultValue(F);
                }
            }
            return result;
        },
        .@"enum" => |info| return @field(T, info.field_names[0]),
        .array => |info| {
            var result: T = undefined;
            for (&result) |*item| item.* = defaultValue(info.child);
            return result;
        },
        else => return std.mem.zeroes(T),
    }
}

/// The nested mapping names each recursive field and its original base
/// type or derive namespace. Other fields are replaced atomically as values.
pub fn derive(comptime S: type, comptime nested: anytype) type {
    @setEvalBranchQuota(100_000);
    if (@typeInfo(S) != .@"struct") @compileError("Refineable requires a struct with named fields");
    const views: []const []const u8 = if (@hasDecl(S, "refineable_borrowed_fields")) S.refineable_borrowed_fields else &.{};
    return deriveFields(S, nested, views);
}

fn deriveFields(comptime S: type, comptime nested: anytype, comptime views: []const []const u8) type {
    @setEvalBranchQuota(100_000);
    for (views) |name| {
        if (!@hasField(S, name)) @compileError("unknown borrowed field " ++ name);
        if (@hasField(@TypeOf(nested), name)) @compileError("mark borrowed leaves on the nested type of " ++ name);
    }
    const names = std.meta.fieldNames(S);
    const R = refinementType(S, nested);
    return struct {
        const Self = @This();
        pub const Base = S;
        pub const Refinement = R;
        pub const CascadeType = CascadeFor(Self);
        /// The companion is itself refineable with the same recursive fields.
        /// Use this when a generic consumer needs the patch as its base type.
        pub const RefinementOps = deriveFields(R, nested, views);

        fn isBorrowed(comptime name: []const u8) bool {
            for (views) |view| if (std.mem.eql(u8, view, name)) return true;
            return false;
        }

        fn isNested(comptime name: []const u8) bool {
            return @hasField(@TypeOf(nested), name);
        }

        fn checkType(comptime T: type) void {
            if (T != S and T != R) @compileError("expected " ++ @typeName(S) ++ " or its refinement");
        }

        /// Independently retains every owned leaf of a base or patch.
        pub fn clone(source: anytype) @TypeOf(source) {
            const T = @TypeOf(source);
            comptime checkType(T);
            var result: T = undefined;
            inline for (names) |name| {
                const field = @field(source, name);
                @field(result, name) = if (comptime isNested(name))
                    nestedOps(nested, name).clone(field)
                else if (comptime isBorrowed(name))
                    field
                else
                    values.cloneValue(field);
            }
            return result;
        }

        /// Releases an owned base or patch. Do not use it again until assigned.
        pub fn deinit(target: anytype) void {
            comptime checkType(@TypeOf(target.*));
            inline for (names) |name| {
                const field = &@field(target, name);
                if (comptime isNested(name)) {
                    nestedOps(nested, name).deinit(field);
                } else if (comptime !isBorrowed(name)) values.deinitValue(field);
            }
            target.* = undefined;
        }

        /// Applies a borrowed patch. Missing optional values never clear data.
        pub fn refine(target: anytype, patch: *const R) void {
            apply(target, patch, false);
        }

        /// Moves both inputs into the returned value, releasing replaced leaves.
        pub fn refined(source: anytype, patch: R) @TypeOf(source) {
            var result = source;
            apply(&result, &patch, true);
            return result;
        }

        fn apply(target: anytype, patch: *const R, comptime move: bool) void {
            comptime checkType(@TypeOf(target.*));
            inline for (names) |name| {
                const dest = &@field(target, name);
                const src = &@field(patch, name);
                if (comptime isNested(name)) {
                    nestedOps(nested, name).apply(dest, src, move);
                } else if (src.*) |value| {
                    // Retain first so refining a patch with itself is safe.
                    const replacement = if (comptime move or isBorrowed(name)) value else values.cloneValue(value);
                    if (comptime !isBorrowed(name)) values.deinitValue(dest);
                    dest.* = replacement;
                }
            }
        }

        /// Null fields and recursively empty nested patches are no-ops.
        pub fn isEmpty(patch: *const R) bool {
            return IsEmpty(R).isEmpty(patch);
        }

        /// The upstream derive checks for ANY present field, including nested ones.
        pub fn isSome(patch: *const R) bool {
            return !Self.isEmpty(patch);
        }

        fn present(patch: *const R, comptime name: []const u8) bool {
            if (comptime isNested(name)) return nestedOps(nested, name).isSome(&@field(patch, name));
            return @field(patch, name) != null;
        }

        /// Tests every constraint in patch against a base or another patch.
        pub fn isSupersetOf(source: anytype, patch: *const R) bool {
            comptime checkType(@TypeOf(source.*));
            inline for (names) |name| {
                const wanted = @field(patch, name);
                if (comptime isNested(name)) {
                    if (!nestedOps(nested, name).isSupersetOf(&@field(source, name), &wanted)) return false;
                } else if (wanted != null) {
                    const actual: @FieldType(R, name) = @field(source, name);
                    if (!values.valueEql(actual, wanted)) return false;
                }
            }
            return true;
        }

        /// Returns an owned patch of source values differing from patch. An
        /// absent source value stays absent even when patch contains a value.
        pub fn subtract(source: anytype, patch: *const R) R {
            comptime checkType(@TypeOf(source.*));
            var result: R = .{};
            inline for (names) |name| {
                const supplied = @field(patch, name);
                if (comptime isNested(name)) {
                    @field(result, name) = nestedOps(nested, name).subtract(&@field(source, name), &supplied);
                } else {
                    const actual: @FieldType(R, name) = @field(source, name);
                    if (!values.valueEql(actual, supplied))
                        @field(result, name) = if (comptime isBorrowed(name)) actual else values.cloneValue(actual);
                }
            }
            return result;
        }

        /// Content equality (the PartialEq derive), including owned fields.
        pub fn eql(a: *const R, b: *const R) bool {
            return values.valueEql(a.*, b.*);
        }

        /// Converts by moving the patch and defaulting each missing field by
        /// its own type. This intentionally ignores defaults on the outer S.
        pub fn fromRefinement(patch: R) S {
            var result: S = undefined;
            inline for (names) |name| {
                const F = @FieldType(S, name);
                const field = @field(patch, name);
                @field(result, name) = if (comptime isNested(name)) blk: {
                    const N = nestedOps(nested, name);
                    break :blk if (F == N.Refinement) field else N.fromRefinement(field);
                } else if (F == @FieldType(R, name)) field else field orelse defaultValue(F);
            }
            return result;
        }

        /// Applies the merged patch atop S's default, including field defaults.
        pub fn fromCascade(cascade: *const CascadeType) S {
            return refined(defaultValue(S), cascade.merged());
        }

        /// Formatter for the generated Debug implementation.
        pub fn debug(patch: *const R) Debug {
            return .{ .patch = patch };
        }

        pub const Debug = struct {
            patch: *const R,

            pub fn format(self: Debug, writer: *Writer) Writer.Error!void {
                const display_name = comptime blk: {
                    const full = @typeName(S);
                    const name = full[0 .. std.mem.findScalar(u8, full, '(') orelse full.len];
                    const start = if (std.mem.findScalarLast(u8, name, '.')) |i| i + 1 else 0;
                    break :blk name[start..];
                };
                try writer.writeAll(display_name);
                try writer.writeAll("Refinement");
                if (names.len == 0) return;
                try writer.writeAll(" { ");
                var first = true;
                var missing = false;
                inline for (names) |name| {
                    if (present(self.patch, name)) {
                        if (!first) try writer.writeAll(", ");
                        first = false;
                        try writer.writeAll(name ++ ": ");
                        const field = &@field(self.patch, name);
                        if (comptime isNested(name)) {
                            try nestedOps(nested, name).debug(field).format(writer);
                        } else {
                            try writer.writeAll("Some(");
                            try writeDebug(writer, field.*.?);
                            try writer.writeByte(')');
                        }
                    } else missing = true;
                }
                if (missing) try writer.writeAll(if (first) ".." else ", ..");
                try writer.writeAll(" }");
            }
        };

        /// Serialize this view with std.json. Omits missing fields and nested
        /// patches which are empty, even when they contain multiple levels.
        pub fn json(patch: *const R) Json {
            return .{ .patch = patch };
        }

        pub const Json = struct {
            patch: *const R,

            pub fn jsonStringify(self: Json, jw: *std.json.Stringify) Writer.Error!void {
                if (comptime std.meta.hasFn(R, "jsonStringify")) return jw.write(self.patch.*);
                try jw.beginObject();
                inline for (names) |name| {
                    if (present(self.patch, name)) {
                        try jw.objectField(name);
                        const field = &@field(self.patch, name);
                        if (comptime isNested(name)) {
                            try jw.write(nestedOps(nested, name).json(field));
                        } else {
                            try jw.write(field.*.?);
                        }
                    }
                }
                try jw.endObject();
            }
        };

        /// The returned arena owns all parsed storage, including any clones
        /// of arena-backed handles. Use parseOwnedJson if a patch, a clone or
        /// a target refined from the patch must outlive Parsed.deinit().
        pub fn parseJson(allocator: Allocator, input: []const u8) std.json.ParseError(std.json.Scanner)!std.json.Parsed(R) {
            return std.json.parseFromSlice(R, allocator, input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        }

        /// Produces an independent patch. Release it with deinit(&patch).
        /// Owning leaves supply cloneInto(allocator). Use parseJson for views
        /// (such as raw slices) which require an enclosing storage lifetime.
        pub fn parseOwnedJson(allocator: Allocator, input: []const u8) std.json.ParseError(std.json.Scanner)!R {
            const parsed = try parseJson(allocator, input);
            defer parsed.deinit();
            return copyFromArena(allocator, parsed.value);
        }

        /// JSON Schema view. All generated fields are optional in input.
        pub const json_schema = Schema{};
        pub const Schema = struct {
            pub fn jsonStringify(_: Schema, jw: *std.json.Stringify) Writer.Error!void {
                if (@hasDecl(R, "json_schema")) return writeSchema(R, jw);
                try jw.beginObject();
                try jw.objectField("type");
                try jw.write("object");
                try jw.objectField("properties");
                try jw.beginObject();
                inline for (names) |name| {
                    try jw.objectField(name);
                    if (comptime isNested(name)) {
                        try jw.write(nestedOps(nested, name).json_schema);
                    } else {
                        try writeSchema(@FieldType(R, name), jw);
                    }
                }
                try jw.endObject();
                try jw.endObject();
            }
        };
    };
}

// An ordinary clone of a shared object can keep a pointer into the parser's
// arena. Detach at the owning leaves, cleaning up the prefix on any error.
fn copyFromArena(allocator: Allocator, value: anytype) Allocator.Error!@TypeOf(value) {
    const T = @TypeOf(value);
    if (comptime std.meta.hasFn(T, "cloneInto")) return value.cloneInto(allocator);
    if (comptime std.meta.hasFn(T, "deinit") or @typeInfo(T) == .pointer)
        @compileError("parseOwnedJson needs cloneInto(allocator) for " ++ @typeName(T) ++ " or use parseJson");
    switch (@typeInfo(T)) {
        .optional => return if (value) |v| try copyFromArena(allocator, v) else null,
        .@"struct" => |info| {
            var result: T = undefined;
            var initialized: usize = 0;
            errdefer inline for (info.field_names, info.field_attrs, 0..) |name, attr, i| {
                if (!attr.@"comptime" and i < initialized) values.deinitValue(&@field(result, name));
            };
            inline for (info.field_names, info.field_attrs, 0..) |name, attr, i| {
                if (!attr.@"comptime") @field(result, name) = try copyFromArena(allocator, @field(value, name));
                initialized = i + 1;
            }
            return result;
        },
        .array => {
            var result: T = undefined;
            var initialized: usize = 0;
            errdefer for (result[0..initialized]) |*v| values.deinitValue(v);
            for (value, &result) |element, *out| {
                out.* = try copyFromArena(allocator, element);
                initialized += 1;
            }
            return result;
        },
        .@"union" => switch (value) {
            inline else => |v, tag| return @unionInit(T, @tagName(tag), try copyFromArena(allocator, v)),
        },
        else => return value,
    }
}

/// A one-based handle returned by reserve. Zero is reserved for the base.
pub const CascadeSlot = struct { index: usize };

/// A cascade for the default derivation of S. For explicit mappings use
/// derive(S, mapping).CascadeType.
pub fn Cascade(comptime S: type) type {
    return Refineable(S).CascadeType;
}

fn CascadeFor(comptime D: type) type {
    const R = D.Refinement;
    return struct {
        const Self = @This();
        allocator: Allocator,
        foundation: R = .{},
        slots: std.ArrayList(?R) = .empty,

        /// The base is always present, including before the first reserve.
        pub fn init(allocator: Allocator) Self {
            return .{ .allocator = allocator };
        }

        /// Releases the base, every populated slot, and the slot array.
        pub fn deinit(self: *Self) void {
            D.deinit(&self.foundation);
            for (self.slots.items) |*slot| if (slot.*) |*patch| D.deinit(patch);
            self.slots.deinit(self.allocator);
            self.* = undefined;
        }

        /// Reserves a stable, initially empty slot. Failure leaves slots intact.
        pub fn reserve(self: *Self) Allocator.Error!CascadeSlot {
            try self.slots.append(self.allocator, null);
            return .{ .index = self.slots.items.len };
        }

        /// The base remains at a stable address when more slots are reserved.
        pub fn base(self: *Self) *R {
            return &self.foundation;
        }

        /// Moves a patch into a slot or clears it with null. Ownership is
        /// transferred only on success. Handles must come from this cascade.
        pub fn set(self: *Self, slot: CascadeSlot, patch: ?R) error{InvalidSlot}!void {
            if (slot.index == 0 or slot.index > self.slots.items.len) return error.InvalidSlot;
            const dest = &self.slots.items[slot.index - 1];
            if (dest.*) |*old| D.deinit(old);
            dest.* = patch;
        }

        /// Returns an independent patch, merging in reservation order.
        pub fn merged(self: *const Self) R {
            var result = D.clone(self.foundation);
            for (self.slots.items) |*slot| if (slot.*) |*patch| D.refine(&result, patch);
            return result;
        }
    };
}

fn writeDebug(writer: *Writer, value: anytype) Writer.Error!void {
    if (@TypeOf(value) == []const u8 and std.unicode.utf8ValidateSlice(value))
        return values.writeDebugString(writer, value);
    return values.writeDebug(writer, value);
}

/// Inline schemas follow std.json representations. A leaf can export its own
/// json_schema value for a custom encoding.
fn writeSchema(comptime T: type, jw: *std.json.Stringify) Writer.Error!void {
    switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum" => if (@hasDecl(T, "json_schema")) {
            // Some leaf schemas (geometry, color, style and font) are
            // already encoded JSON. Other leaves supply a typed Zig object.
            const schema = T.json_schema;
            const raw = comptime switch (@typeInfo(@TypeOf(schema))) {
                .pointer => |p| switch (p.size) {
                    .slice => p.child == u8,
                    .one => @typeInfo(p.child) == .array and @typeInfo(p.child).array.child == u8,
                    else => false,
                },
                else => false,
            };
            if (!raw) return jw.write(schema);
            try jw.beginWriteRaw();
            try jw.writer.writeAll(schema);
            jw.endWriteRaw();
            return;
        },
        else => {},
    }
    switch (@typeInfo(T)) {
        .optional => |info| {
            try jw.beginObject();
            try jw.objectField("anyOf");
            try jw.beginArray();
            try writeSchema(info.child, jw);
            try jw.write(.{ .type = "null" });
            try jw.endArray();
            try jw.endObject();
        },
        .int => |info| {
            if (info.signedness == .unsigned) {
                try jw.write(.{ .type = "integer", .minimum = 0 });
            } else try jw.write(.{ .type = "integer" });
        },
        .float => try jw.write(.{ .type = "number" }),
        .bool => try jw.write(.{ .type = "boolean" }),
        .@"enum" => |info| try jw.write(.{ .type = "string", .@"enum" = info.field_names }),
        inline .pointer, .array => |info| {
            if (@typeInfo(T) == .pointer and info.size == .one) return writeSchema(info.child, jw);
            if (info.child == u8) return jw.write(.{ .type = "string" });
            try jw.beginObject();
            try jw.objectField("type");
            try jw.write("array");
            try jw.objectField("items");
            try writeSchema(info.child, jw);
            if (@typeInfo(T) == .array) {
                try jw.objectField("minItems");
                try jw.write(info.len);
                try jw.objectField("maxItems");
                try jw.write(info.len);
            }
            try jw.endObject();
        },
        .@"struct" => |info| {
            try jw.beginObject();
            try jw.objectField("type");
            try jw.write("object");
            try jw.objectField("properties");
            try jw.beginObject();
            inline for (info.field_names, info.field_types) |name, F| {
                if (F == void) continue;
                try jw.objectField(name);
                try writeSchema(F, jw);
            }
            try jw.endObject();
            try jw.objectField("required");
            try jw.beginArray();
            inline for (info.field_names, info.field_types, info.field_attrs) |name, F, attr| {
                if (F != void and attr.default_value_ptr == null) try jw.write(name);
            }
            try jw.endArray();
            try jw.endObject();
        },
        .@"union" => |info| {
            try jw.beginObject();
            try jw.objectField("oneOf");
            try jw.beginArray();
            inline for (info.field_names, info.field_types) |name, F| {
                try jw.beginObject();
                try jw.objectField("type");
                try jw.write("object");
                try jw.objectField("properties");
                try jw.beginObject();
                try jw.objectField(name);
                try writeSchema(F, jw);
                try jw.endObject();
                try jw.objectField("required");
                try jw.write(.{name});
                try jw.objectField("additionalProperties");
                try jw.write(false);
                try jw.endObject();
            }
            try jw.endArray();
            try jw.endObject();
        },
        .void => try jw.write(.{ .type = "object", .maxProperties = 0 }),
        else => @compileError("provide a json_schema for " ++ @typeName(T)),
    }
}

const Label = struct {
    size: u32 = 12,
    color: ?u32 = 0xff0000,
};
const LabelOps = Refineable(Label);
const LabelPatch = LabelOps.Refinement;

fn Pair(comptime T: type) type {
    return struct {
        x: T,
        y: T,
    };
}

const ExampleStyle = struct {
    label: Label = .{},
    text: LabelPatch = .{},
    point: Pair(i32) = .{ .x = 3, .y = 4 },
    enabled: bool = true,
    weight: ?i32 = null,

    pub const refineable_fields = .{ .label = Label, .text = Label, .point = Pair(i32) };
};
const Styles = Refineable(ExampleStyle);
const StylePatch = Styles.Refinement;

test "generated field types, defaults and optional no-op semantics" {
    try testing.expect(@FieldType(LabelPatch, "size") == ?u32);
    try testing.expect(@FieldType(LabelPatch, "color") == ?u32);
    try testing.expect(@FieldType(StylePatch, "label") == LabelPatch);
    try testing.expect(@FieldType(StylePatch, "text") == LabelPatch);
    try testing.expect(@FieldType(StylePatch, "point") == Refinement(Pair(i32)));
    try testing.expect(@FieldType(StylePatch, "enabled") == ?bool);
    try testing.expect(Styles.isEmpty(&.{}));
    try testing.expect(!Styles.isSome(&.{}));
    try testing.expect(Styles.isSome(&.{ .label = .{ .color = 0 } }));
    try testing.expect(Styles.isSome(&.{ .enabled = false }));
    var label: Label = .{};
    LabelOps.refine(&label, &.{ .size = 16 });
    try testing.expectEqual(16, label.size);
    try testing.expectEqual(0xff0000, label.color.?);
    LabelOps.refine(&label, &.{ .color = null });
    try testing.expectEqual(0xff0000, label.color.?);
    var patch: LabelPatch = .{ .size = 1 };
    LabelOps.refine(&patch, &.{ .color = 2 });
    try testing.expect(LabelOps.eql(&patch, &.{ .size = 1, .color = 2 }));
    try testing.expect(LabelOps.eql(&LabelOps.refined(patch, .{ .size = 5 }), &.{ .size = 5, .color = 2 }));
}

test "recursive updates include existing refinement fields and instantiated generic types" {
    const base: ExampleStyle = .{ .text = .{ .size = 20 }, .weight = -1 };
    const a: StylePatch = .{ .label = .{ .size = 15 }, .text = .{ .color = 5 }, .point = .{ .y = -9 }, .enabled = false };
    const b: StylePatch = .{ .label = .{ .color = 4 }, .point = .{ .x = 8 } };
    var changed = base;
    Styles.refine(&changed, &a);
    try testing.expectEqual(3, changed.point.x);
    try testing.expectEqual(-9, changed.point.y);
    try testing.expectEqual(20, changed.text.size.?);
    try testing.expectEqual(5, changed.text.color.?);
    try testing.expect(!changed.enabled);
    Styles.refine(&changed, &b);
    try testing.expectEqual(-1, changed.weight.?);
    const combined = Styles.refined(a, b);
    try testing.expectEqualDeep(changed, Styles.refined(base, combined));
    try testing.expect(Styles.isSupersetOf(&combined, &a));
    try testing.expect(Styles.isSupersetOf(&changed, &b));
    try testing.expect(Styles.isSupersetOf(&changed, &combined));
    try testing.expect(Styles.isSupersetOf(&a, &.{}));
    try testing.expect(!Styles.isSupersetOf(&a, &b));
    try testing.expect(!Styles.isSupersetOf(&base, &a));
    try testing.expect(!Styles.isSupersetOf(&changed, &.{ .weight = 2 }));
    try testing.expect(Styles.eql(&Styles.subtract(&combined, &a), &b));
    try testing.expect(Styles.eql(&Styles.subtract(&combined, &b), &a));
    try testing.expect(Styles.isEmpty(&Styles.subtract(&a, &combined)));
    try testing.expect(Styles.eql(&Styles.subtract(&changed, &combined), &.{ .text = .{ .size = 20 }, .weight = -1 }));
}

test "subtraction is directional for absent values and handles NaNs" {
    const base: Label = .{ .size = 3, .color = null };
    try testing.expect(LabelOps.eql(&LabelOps.subtract(&base, &.{}), &.{ .size = 3 }));
    try testing.expect(LabelOps.isEmpty(&LabelOps.subtract(&base, &.{ .size = 3, .color = 4 })));
    try testing.expect(!LabelOps.isSupersetOf(&base, &.{ .size = 3, .color = 4 }));
    const D = Refineable(Pair(f32));
    const patch: D.Refinement = .{ .x = std.math.nan(f32), .y = 0.0 };
    try testing.expect(!D.isSupersetOf(&patch, &patch));
    const remaining = D.subtract(&patch, &patch);
    try testing.expect(std.math.isNan(remaining.x.?));
    try testing.expectEqual(null, remaining.y);
}

test "direct conversion uses field type defaults while cascade starts from base defaults" {
    const direct = Styles.fromRefinement(.{ .label = .{ .size = 17 }, .text = .{ .color = 4 }, .point = .{ .y = 7 } });
    try testing.expectEqual(17, direct.label.size);
    try testing.expectEqual(null, direct.label.color);
    try testing.expectEqual(null, direct.text.size);
    try testing.expectEqual(4, direct.text.color.?);
    try testing.expectEqual(0, direct.point.x);
    try testing.expectEqual(7, direct.point.y);
    try testing.expect(!direct.enabled);
    var cascade = Cascade(ExampleStyle).init(testing.allocator);
    defer cascade.deinit();
    try testing.expectEqualDeep(ExampleStyle{}, Styles.fromCascade(&cascade));
    cascade.base().label.size = 17;
    try testing.expectEqual(0xff0000, Styles.fromCascade(&cascade).label.color.?);
    const WithoutDefaults = struct { count: u32, enabled: bool, item: ?i32 };
    const D = Refineable(WithoutDefaults);
    try testing.expectEqualDeep(WithoutDefaults{ .count = 2, .enabled = false, .item = null }, D.fromRefinement(.{ .count = 2 }));
}

test "stable base, reservation priority, skipped, cleared, replaced and invalid slots" {
    var cascade = Cascade(ExampleStyle).init(testing.allocator);
    defer cascade.deinit();
    const base = cascade.base();
    base.label.size = 1;
    base.enabled = false;
    const first = try cascade.reserve();
    for (0..500) |_| _ = try cascade.reserve();
    const last = try cascade.reserve();
    try testing.expectEqual(1, first.index);
    try testing.expect(base == cascade.base());
    try testing.expectError(error.InvalidSlot, cascade.set(.{ .index = 0 }, null));
    try testing.expectError(error.InvalidSlot, cascade.set(.{ .index = last.index + 1 }, .{}));
    try cascade.set(last, .{ .label = .{ .size = 3 } });
    try cascade.set(first, .{ .label = .{ .size = 2, .color = 0 } });
    const result = cascade.merged();
    try testing.expect(Styles.eql(&result, &.{ .label = .{ .size = 3, .color = 0 }, .enabled = false }));
    try cascade.set(last, .{ .text = .{ .size = 7 } });
    try testing.expectEqual(2, cascade.merged().label.size.?);
    try cascade.set(first, null);
    try testing.expectEqual(1, cascade.merged().label.size.?);
    try testing.expectEqual(null, cascade.merged().label.color);
    try cascade.set(last, null);
    try testing.expect(Styles.eql(base, &cascade.merged()));
    try testing.expectEqual(3, result.label.size.?);
}

test "debug shows Some wrappers, non-exhaustive fields and sparse nested structures" {
    try testing.expectFmt("LabelRefinement { .. }", "{f}", .{LabelOps.debug(&.{})});
    try testing.expectFmt("LabelRefinement { size: Some(0), .. }", "{f}", .{LabelOps.debug(&.{ .size = 0 })});
    try testing.expectFmt("LabelRefinement { size: Some(1), color: Some(2) }", "{f}", .{
        LabelOps.debug(&.{ .size = 1, .color = 2 }),
    });
    try testing.expectFmt("ExampleStyleRefinement { label: LabelRefinement { color: Some(5), .. }, enabled: Some(false), .. }", "{f}", .{
        Styles.debug(&.{ .label = .{ .color = 5 }, .enabled = false }),
    });
}

test "sparse serialization and nested deserialization with absent fields" {
    const patch: StylePatch = .{ .label = .{ .color = 1 }, .text = .{ .size = 7 }, .enabled = false };
    const expected =
        \\{"label":{"color":1},"text":{"size":7},"enabled":false}
    ;
    try testing.expectFmt("{}", "{f}", .{std.json.fmt(Styles.json(&.{}), .{})});
    try testing.expectFmt(expected, "{f}", .{std.json.fmt(Styles.json(&patch), .{})});
    const parsed = try Styles.parseJson(testing.allocator, expected);
    defer parsed.deinit();
    try testing.expect(Styles.eql(&parsed.value, &patch));
    const sparse = try Styles.parseJson(testing.allocator,
        \\{"unknown":42,"label":{},"weight":null}
    );
    defer sparse.deinit();
    try testing.expect(Styles.isEmpty(&sparse.value));
    try testing.expectError(error.DuplicateField, Styles.parseJson(testing.allocator,
        \\{"enabled":true,"enabled":false}
    ));
    try testing.expectError(error.UnexpectedToken, Styles.parseJson(testing.allocator,
        \\{"text":null}
    ));
}

test "schema describes optional leaves, nested refinements and custom string schema" {
    const SharedString = @import("shared_string.zig").SharedString;
    const Example = struct {
        mode: enum { fast, slow },
        label: Label,
        title: SharedString,
        rgb: [3]f32,
        lines: []const u32,
        data: struct { position: i32, hint: []const u8 = "" },
        token: union(enum) { some: i32, none },
        pub const refineable_fields = .{ .label = Label };
    };
    const D = Refineable(Example);
    const bytes = try std.json.Stringify.valueAlloc(testing.allocator, D.json_schema, .{});
    defer testing.allocator.free(bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, bytes, .{});
    defer parsed.deinit();
    const props = parsed.value.object.get("properties").?.object;
    try testing.expectEqualStrings("object", props.get("label").?.object.get("type").?.string);
    try testing.expectEqualStrings("string", props.get("title").?.object.get("anyOf").?.array.items[0].object.get("type").?.string);
    try testing.expectEqualStrings("slow", props.get("mode").?.object.get("anyOf").?.array.items[0].object.get("enum").?.array.items[1].string);
    try testing.expectEqual(3, props.get("rgb").?.object.get("anyOf").?.array.items[0].object.get("maxItems").?.integer);
    try testing.expectEqual(2, props.get("token").?.object.get("anyOf").?.array.items[0].object.get("oneOf").?.array.items.len);
}

test "foreign mapping, custom default and an already-derived nested patch" {
    const Point = Pair(i32);
    const Widget = struct { pos: Point, label: LabelPatch };
    const W = derive(Widget, .{ .pos = Point, .label = LabelOps });
    const Screen = struct {
        item: Widget,
        pub fn default() @This() {
            return .{ .item = .{ .pos = .{ .x = 8, .y = 9 }, .label = .{ .color = 7 } } };
        }
    };
    const D = derive(Screen, .{ .item = W });
    var cascade = D.CascadeType.init(testing.allocator);
    defer cascade.deinit();
    cascade.base().item.pos.x = 2;
    cascade.base().item.label.size = 12;
    const screen = D.fromCascade(&cascade);
    try testing.expectEqual(2, screen.item.pos.x);
    try testing.expectEqual(9, screen.item.pos.y);
    try testing.expectEqual(12, screen.item.label.size.?);
    try testing.expectEqual(7, screen.item.label.color.?);
    const direct = D.fromRefinement(cascade.merged());
    try testing.expectEqual(0, direct.item.pos.y);
    try testing.expectEqual(null, direct.item.label.color);
}

const SharedText = @import("shared_string.zig").SharedString;
const Text = struct { name: SharedText = .{}, hint: ?SharedText = null };
const TextBox = struct {
    text: Text = .{},
    selection: Refinement(Text) = .{},
    pub const refineable_fields = .{ .text = Text, .selection = Text };
};
const Boxes = Refineable(TextBox);
const title_one = "A label which needs a heap allocation";
const title_two = "Another label requiring a heap allocation";

test "owning leaves survive borrowed refinement, aliasing, subtraction and moved replacements" {
    var patch: Boxes.Refinement = .{
        .text = .{ .name = try .init(testing.allocator, title_one), .hint = .newStatic(title_two) },
        .selection = .{ .hint = try .init(testing.allocator, title_two) },
    };
    Boxes.refine(&patch, &patch);
    var box: TextBox = .{};
    defer Boxes.deinit(&box);
    Boxes.refine(&box, &patch);
    var delta = Boxes.subtract(&box, &.{ .text = .{ .name = .newStatic(title_one) } });
    defer Boxes.deinit(&delta);
    try testing.expectEqual(null, delta.text.name);
    try testing.expect(Boxes.isSupersetOf(&box, &patch));
    var snapshot = Boxes.clone(box);
    defer Boxes.deinit(&snapshot);
    Boxes.deinit(&patch);
    box = Boxes.refined(box, .{ .text = .{ .name = try .init(testing.allocator, title_two) } });
    try testing.expect(snapshot.text.name.eqlStr(title_one));
    try testing.expect(box.text.name.eqlStr(title_two));
    try testing.expect(delta.selection.hint.?.eqlStr(title_two));
    const D = Refineable(Text);
    const parsed = try D.parseJson(testing.allocator, "{\"name\":\"" ++ title_one ++ "\"}");
    defer parsed.deinit();
    try testing.expect(parsed.value.name.?.eql(snapshot.text.name));
    try testing.expectFmt("{\"name\":\"" ++ title_one ++ "\"}", "{f}", .{std.json.fmt(D.json(&parsed.value), .{})});
    try testing.expectFmt("TextRefinement { name: Some(\"" ++ title_one ++ "\"), .. }", "{f}", .{D.debug(&parsed.value)});
}

fn cascadeAllocations(allocator: Allocator) !void {
    var merged: Boxes.Refinement = undefined;
    {
        var cascade = Cascade(TextBox).init(allocator);
        defer cascade.deinit();
        cascade.base().text.name = try SharedText.init(allocator, title_one);
        const first = try cascade.reserve();
        try cascade.set(first, .{ .text = .{ .hint = try SharedText.init(allocator, title_two) } });
        for (0..100) |_| _ = try cascade.reserve();
        try cascade.set(first, .{ .selection = .{ .hint = try SharedText.init(allocator, title_two) } });
        const last = try cascade.reserve();
        try cascade.set(last, .{ .text = .{ .name = try SharedText.init(allocator, title_two) } });
        try cascade.set(last, null);
        merged = cascade.merged();
    }
    defer Boxes.deinit(&merged);
    try testing.expect(merged.text.name.?.eqlStr(title_one));
    try testing.expect(merged.selection.hint.?.eqlStr(title_two));
}

test "cascade allocation failures, slot replacement and independent merged lifetime" {
    try testing.checkAllAllocationFailures(testing.allocator, cascadeAllocations, .{});
    var cascade = Cascade(Label).init(testing.failing_allocator);
    defer cascade.deinit();
    cascade.base().size = 11;
    try testing.expectError(error.OutOfMemory, cascade.reserve());
    try testing.expectEqual(11, cascade.merged().size.?);
}

fn randomPatch(random: std.Random) StylePatch {
    return .{
        .label = .{
            .size = if (random.boolean()) random.int(u32) else null,
            .color = if (random.boolean()) random.int(u32) else null,
        },
        .text = .{ .size = if (random.boolean()) random.int(u32) else null },
        .point = .{
            .x = if (random.boolean()) random.int(i32) else null,
            .y = if (random.boolean()) random.int(i32) else null,
        },
        .enabled = if (random.boolean()) random.boolean() else null,
        .weight = if (random.boolean()) random.int(i32) else null,
    };
}

test "randomized cascade replacement, merge, superset and subtraction against a field-wise model" {
    var prng = std.Random.DefaultPrng.init(0x5cade);
    const random = prng.random();
    var cascade = Cascade(ExampleStyle).init(testing.allocator);
    defer cascade.deinit();
    cascade.base().* = randomPatch(random);
    var slots: [12]CascadeSlot = undefined;
    for (&slots) |*slot| slot.* = try cascade.reserve();
    var model: [slots.len]?StylePatch = @splat(null);
    for (0..600) |_| {
        const index = random.uintLessThan(usize, slots.len);
        model[index] = if (random.boolean()) randomPatch(random) else null;
        try cascade.set(slots[index], model[index]);
        var expected = cascade.base().*;
        for (model) |entry| {
            const p = entry orelse continue;
            expected.label.size = p.label.size orelse expected.label.size;
            expected.label.color = p.label.color orelse expected.label.color;
            expected.text.size = p.text.size orelse expected.text.size;
            expected.point.x = p.point.x orelse expected.point.x;
            expected.point.y = p.point.y orelse expected.point.y;
            expected.enabled = p.enabled orelse expected.enabled;
            expected.weight = p.weight orelse expected.weight;
        }
        const actual = cascade.merged();
        try testing.expectEqualDeep(expected, actual);
        const applied = Styles.fromCascade(&cascade);
        try testing.expect(Styles.isSupersetOf(&applied, &actual));
        const extra = randomPatch(random);
        const delta = Styles.subtract(&extra, &actual);
        try testing.expect(Styles.eql(&Styles.refined(actual, extra), &Styles.refined(actual, delta)));
        try testing.expectEqual(Styles.isSupersetOf(&actual, &extra), Styles.isEmpty(&delta));
    }
}

test "a refinement can be used as a recursive cascade base" {
    const D = Styles.RefinementOps;
    try testing.expect(D.Base == StylePatch);
    try testing.expect(D.Refinement == StylePatch);
    var layers = D.CascadeType.init(testing.allocator);
    defer layers.deinit();
    layers.base().label.size = 16;
    try layers.set(try layers.reserve(), .{ .label = .{ .color = 44 } });
    const result = D.fromCascade(&layers);
    try testing.expect(Styles.eql(&result, &.{ .label = .{ .size = 16, .color = 44 } }));
}

test "option of option can explicitly replace the inner value with null" {
    const Settings = struct { state: ??i32 = 1 };
    const D = Refineable(Settings);
    const explicit: ?i32 = null;
    const change: D.Refinement = .{ .state = explicit };
    try testing.expect(D.isSome(&change));
    var settings: Settings = .{};
    try testing.expect(!D.isSupersetOf(&settings, &change));
    D.refine(&settings, &change);
    try testing.expect(settings.state != null);
    try testing.expect(settings.state.? == null);
    try testing.expect(D.isSupersetOf(&settings, &change));
    try testing.expect(D.eql(&change, &D.subtract(&settings, &.{})));
}

test "owned tagged unions, arrays and borrowed slices use their contents" {
    const Source = union(enum) { text: SharedText, none };
    const Setting = struct { source: Source, array: [2]?SharedText, name: []const u8 };
    const D = Refineable(Setting);
    var backing = "entry".*;
    var setting = Setting{
        .source = .{ .text = try .init(testing.allocator, title_one) },
        .array = .{ null, try .init(testing.allocator, title_two) },
        .name = &backing,
    };
    const patch: D.Refinement = .{
        .source = .{ .text = .newStatic(title_one) },
        .array = .{ null, .newStatic(title_two) },
        .name = "entry",
    };
    try testing.expect(D.isSupersetOf(&setting, &patch));
    var copy = D.clone(setting);
    defer D.deinit(&copy);
    D.refine(&setting, &.{ .source = .none });
    D.deinit(&setting);
    try testing.expect(D.isSupersetOf(&copy, &patch));
}

fn parseIndependentPatch(allocator: Allocator) !void {
    const RichText = struct {
        span: TextBox,
        samples: [2]SharedText,
        variant: union(enum) { title: SharedText, none },
        pub const refineable_fields = .{ .span = TextBox };
    };
    const D = Refineable(RichText);
    const json =
        \\{"span":{"text":{"name":"A label which needs a heap allocation"}},
        \\ "samples":["Another label requiring a heap allocation","yet another string with a heap allocation"],
        \\ "variant":{"title":"a tagged union that owns a shared string"}}
    ;
    var result: D.Refinement = .{};
    defer D.deinit(&result);
    {
        var patch = try D.parseOwnedJson(allocator, json);
        defer D.deinit(&patch);
        D.refine(&result, &patch);
    }
    try testing.expect(result.span.text.name.?.eqlStr(title_one));
    try testing.expect(result.samples.?[0].eqlStr(title_two));
    try testing.expect(result.variant.?.title.eqlStr("a tagged union that owns a shared string"));
}

test "owned JSON leaves survive the parsing arena and clean up all partial copies" {
    try testing.checkAllAllocationFailures(testing.allocator, parseIndependentPatch, .{});
}

test "generic debug uses the base name" {
    const D = Refineable(Pair(i32));
    try testing.expectFmt("PairRefinement { x: Some(12), .. }", "{f}", .{D.debug(&.{ .x = 12 })});
}

test "IsEmpty recognizes named and generated, optional and nested patches" {
    const Custom = struct {
        remaining: u8,
        pub fn isEmpty(self: *const @This()) bool {
            return self.remaining == 0;
        }
    };
    const custom: Custom = .{ .remaining = 0 };
    try testing.expect(IsEmpty(Custom).isEmpty(&custom));
    try testing.expect(!isEmpty(Custom{ .remaining = 1 }));
    const P = struct { custom: Custom, optional: ??u8 };
    const absent: P = .{ .custom = custom, .optional = null };
    const clear: P = .{ .custom = custom, .optional = @as(?u8, null) };
    try testing.expect(isEmpty(&absent));
    try testing.expect(!isEmpty(&clear));
    try testing.expect(isEmpty(StylePatch{}));
    try testing.expect(!isEmpty(LabelPatch{ .size = 0 }));
}

test "generic cascades preserve named geometry refinements, including nested optional units" {
    const g = @import("geometry.zig");
    const Point = g.Point(?i32);
    const Ops = Refineable(Point);
    const Patch = g.PointRefinement(?i32);
    try testing.expectEqual(Patch, Ops.Refinement);
    try testing.expectEqual(Patch, Ops.RefinementOps.Refinement);
    const clear: Patch = .{ .x = @as(?i32, null) };
    var layers = Cascade(Point).init(testing.allocator);
    defer layers.deinit();
    layers.base().* = .{ .x = 4, .y = 7 };
    try layers.set(try layers.reserve(), clear);
    const merged: Patch = layers.merged();
    try testing.expect(merged.isSome());
    try testing.expect(merged.x != null and merged.x.? == null);
    const expected = Point.init(null, 7);
    try testing.expectEqual(expected, Ops.fromRefinement(merged));
    try testing.expectEqual(expected, Ops.fromCascade(&layers));
    try testing.expect(Ops.isSupersetOf(&expected, &clear));
    try testing.expectEqual(merged, Ops.subtract(&expected, &.{}));
    try testing.expectEqual(Patch{ .y = 7 }, Ops.subtract(&expected, &clear));
    inline for (.{ g.Size(g.Length), g.Bounds(g.Pixels), g.Edges(g.AbsoluteLength), g.Corners(g.DefiniteLength) }) |Shape| {
        const D = Refineable(Shape);
        try testing.expectEqual(Shape.Refinement, D.Refinement);
        try testing.expectEqual(Shape{}, D.fromRefinement(.{}));
        try testing.expect(isEmpty(Shape.Refinement{}));
    }

    const Box = struct {
        pub const refineable_fields = .{ .point = Point };
        point: Point = .{},
    };
    const D = Refineable(Box);
    const value = Box{ .point = .init(8, 2) };
    const patch: D.Refinement = .{ .point = clear };
    try testing.expect(!isEmpty(&patch));
    try testing.expectEqual(Point.init(null, 2), D.refined(value, patch).point);
}
