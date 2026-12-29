//! Zig rewrite under Apache-2.0 of crates/gpui/src/inspector.rs,
//! crates/gpui_macros/src/derive_inspector_reflection.rs and Styled metadata
//! from crates/gpui/src/styled.rs and crates/gpui_macros/src/styles.rs
//! at 8033604e6b36262fd4548998ff5d0091d824ff37.
const std = @import("std");
const docs = @import("style_docs.zig");
const styled = @import("../styled.zig");
const debug = @import("builtin").mode == .debug;

/// A typed invocation thunk for a consuming unary method. The static type
/// removes the two boxes and dynamic type assertions used by Rust's Any.
pub fn FunctionReflection(comptime T: type) type {
    return struct {
        name: []const u8,
        function: *const fn (T) T,
        documentation: ?[]const u8 = null,

        pub fn invoke(self: @This(), value: T) T {
            return self.function(value);
        }
    };
}

/// Derive a static table from public functions of exactly fn(T) T in a
/// namespace. Optional documentation is a struct literal keyed by name.
/// Zig does not expose documentation comments through @typeInfo.
pub fn Reflection(comptime T: type, comptime Namespace: type, comptime documentation: anytype) type {
    return struct {
        const Entry = FunctionReflection(T);
        const table = blk: {
            @setEvalBranchQuota(200_000);
            const names = @typeInfo(Namespace).@"struct".decl_names;
            var result: [names.len]Entry = undefined;
            var n: usize = 0;
            for (names) |name| {
                const function = @field(Namespace, name);
                if (@TypeOf(function) != fn (T) T) continue;
                result[n] = .{
                    .name = name,
                    .function = function,
                    .documentation = if (@hasField(@TypeOf(documentation), name)) @field(documentation, name) else null,
                };
                n += 1;
            }
            break :blk result[0..n].*;
        };

        pub fn methods() []const Entry {
            return &table;
        }

        pub fn findMethod(name: []const u8) ?Entry {
            for (methods()) |entry| if (std.mem.eql(u8, name, entry.name)) return entry;
            return null;
        }
    };
}

/// Keep GPUI method names as data, including fractional lengths like w_1_2.
/// Bind them to the concrete camelCase setters used by this Zig port.
fn zigName(comptime name: []const u8) []const u8 {
    comptime {
        var buffer: [name.len]u8 = undefined;
        var len: usize = 0;
        var upper = false;
        for (name, 0..) |ch, i| {
            if (ch == '_' and !std.ascii.isDigit(name[i - 1])) {
                upper = true;
                continue;
            }
            buffer[len] = if (upper) std.ascii.toUpper(ch) else ch;
            len += 1;
            upper = false;
        }
        return buffer[0..len] ++ "";
    }
}

fn StyledTable(comptime T: type) type {
    const Entry = FunctionReflection(T);
    const Setters = styled.Methods(T);
    return struct {
        const Builder = struct {
            items: [if (debug) 3132 else 3130]Entry = undefined,
            count: usize = 0,

            fn append(b: *@This(), name: []const u8, doc: []const u8) void {
                b.items[b.count] = .{ .name = name, .function = @field(Setters, zigName(name)), .documentation = doc };
                b.count += 1;
            }
            fn simple(b: *@This(), entries: []const docs.Entry) void {
                for (entries) |entry| {
                    if (!debug and (std.mem.eql(u8, entry.name, "debug") or std.mem.eql(u8, entry.name, "debug_below"))) continue;
                    b.append(entry.name, entry.doc);
                }
            }
            fn expand(b: *@This(), prefixes: []const docs.Entry, suffixes: []const docs.Entry, signed: bool) void {
                for (prefixes) |p| {
                    for (suffixes) |s| {
                        const auto = std.mem.eql(u8, s.name, "auto");
                        if (auto and !p.auto) continue;
                        const doc = p.doc ++ "\n\n" ++ s.doc;
                        b.append(p.name ++ "_" ++ s.name, doc);
                        if (signed and !auto) b.append(p.name ++ "_neg_" ++ s.name, doc);
                    }
                }
            }
        };
        const table = blk: {
            @setEvalBranchQuota(5_000_000);
            var builder: Builder = .{};
            builder.expand(&docs.box_prefixes, &docs.lengths, true);
            builder.expand(&docs.corner_prefixes, &docs.radii, false);
            builder.simple(&docs.visibility);
            builder.expand(&docs.margin_prefixes, &docs.lengths, true);
            builder.expand(&docs.padding_prefixes, &docs.lengths, true);
            builder.simple(&docs.position);
            builder.expand(&docs.position_prefixes, &docs.lengths, true);
            builder.simple(&docs.overflow);
            builder.simple(&docs.cursor);
            builder.expand(&docs.border_prefixes, &docs.widths, false);
            builder.simple(&docs.box_shadow);
            builder.simple(&docs.styled);
            std.debug.assert(builder.count == builder.items.len);
            break :blk builder.items;
        };
    };
}

pub const styled_reflection = struct {
    /// Borrow a declaration-ordered, immutable table for any Styled type.
    pub fn methods(comptime T: type) []const FunctionReflection(T) {
        return &StyledTable(T).table;
    }

    pub fn findMethod(comptime T: type, name: []const u8) ?FunctionReflection(T) {
        for (methods(T)) |entry| if (std.mem.eql(u8, name, entry.name)) return entry;
        return null;
    }
};

test "inspector reflection selects only consuming unary methods and keeps multiline docs" {
    const Number = struct {
        n: i32,
        pub fn double(self: @This()) @This() {
            return .{ .n = self.n * 2 };
        }
        pub fn triple(self: @This()) @This() {
            return .{ .n = self.n * 3 };
        }
        pub fn increment(self: @This()) @This() {
            return self.addOne();
        }
        pub fn quadruple(self: @This()) @This() {
            return self.double().double();
        }
        pub fn addOne(self: @This()) @This() {
            return .{ .n = self.n + 1 };
        }
        pub fn get(self: *const @This()) i32 {
            return self.n;
        }
        pub fn add(self: @This(), n: i32) @This() {
            return .{ .n = self.n + n };
        }
        pub fn set(self: *@This(), n: i32) void {
            self.n = n;
        }
    };
    const R = Reflection(Number, Number, .{ .increment = "Increments the value by one\n\nThis method has a default implementation" });
    try std.testing.expectEqual(5, R.methods().len);
    try std.testing.expectEqual(null, R.findMethod("nonexistent"));
    try std.testing.expectEqual(null, R.findMethod("get"));
    try std.testing.expectEqual(null, R.findMethod("triple").?.documentation);
    try std.testing.expectEqualStrings("Increments the value by one\n\nThis method has a default implementation", R.findMethod("increment").?.documentation.?);
    var n: Number = .{ .n = 10 };
    for ([_][]const u8{ "double", "increment", "triple" }) |name| n = R.findMethod(name).?.invoke(n);
    try std.testing.expectEqual(63, n.n);
    try std.testing.expectEqual(20, R.findMethod("quadruple").?.invoke(.{ .n = 5 }).n);
}

test "inspector Styled reflection binds all presets in upstream macro order" {
    const Patch = @import("../style.zig").StyleRefinement;
    const entries = styled_reflection.methods(Patch);
    try std.testing.expectEqual(if (debug) 3132 else 3130, entries.len);
    try std.testing.expectEqualStrings("w_0", entries[0].name);
    try std.testing.expectEqualStrings("w_neg_0", entries[1].name);
    try std.testing.expectEqualStrings(if (debug) "debug_below" else "row_span_full", entries[entries.len - 1].name);
    try std.testing.expectEqual(null, styled_reflection.findMethod(Patch, "p_auto"));
    try std.testing.expectEqual(null, styled_reflection.findMethod(Patch, "w"));
    const half = styled_reflection.findMethod(Patch, "w_1_2").?;
    try std.testing.expectEqualStrings("Sets the width of the element. [Docs](https://tailwindcss.com/docs/width)\n\n50% (1/2)", half.documentation.?);
    try std.testing.expect(half.invoke(.{}).eql(styled.styled(Patch{}).w1_2().finish()));
    var names: std.StringHashMapUnmanaged(void) = .empty;
    defer names.deinit(std.testing.allocator);
    for (entries) |entry| {
        try std.testing.expect(entry.documentation.?.len > 0);
        try std.testing.expect(!(try names.getOrPut(std.testing.allocator, entry.name)).found_existing);
        const result = entry.invoke(.{});
        if (result.isEmpty()) try std.testing.expect(std.mem.eql(u8, entry.name, "text_decoration_none") or std.mem.eql(u8, entry.name, "content_normal"));
    }
}
