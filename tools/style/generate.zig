//! Generate GPUI's fluent fixed-length methods and per-element aliases.
//! Run from the package root using Zig 0.17.1.
//!
//!   zig run tools/style/generate.zig -- update
//!   zig run tools/style/generate.zig -- check
//!   zig run tools/style/generate.zig -- aliases 'style_api.Methods'
//!
//! The last form writes a block to stdout for an element implementing
//! pub fn style(self: *@This()) *StyleRefinement. The optional argument
//! names the imported Methods function in that element's scope. Avoid a
//! module alias named styled, as styled is also a method on the element.
//!
//! Values and destinations follow crates/gpui_macros/src/styles.rs.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Writer = std.Io.Writer;

const Prefix = struct {
    []const u8, // method
    []const u8, // group
    []const u8, // component list
    enum { length, definite, radius, border },
};

const prefixes = [_]Prefix{
    .{ "w", "size", "width", .length },
    .{ "h", "size", "height", .length },
    .{ "size", "size", "width height", .length },
    .{ "minSize", "min_size", "width height", .length },
    .{ "minW", "min_size", "width", .length },
    .{ "minH", "min_size", "height", .length },
    .{ "maxSize", "max_size", "width height", .length },
    .{ "maxW", "max_size", "width", .length },
    .{ "maxH", "max_size", "height", .length },
    .{ "gap", "gap", "width height", .definite },
    .{ "gapX", "gap", "width", .definite },
    .{ "gapY", "gap", "height", .definite },
    .{ "m", "margin", "top bottom left right", .length },
    .{ "mt", "margin", "top", .length },
    .{ "mb", "margin", "bottom", .length },
    .{ "my", "margin", "top bottom", .length },
    .{ "mx", "margin", "left right", .length },
    .{ "ml", "margin", "left", .length },
    .{ "mr", "margin", "right", .length },
    .{ "p", "padding", "top bottom left right", .definite },
    .{ "pt", "padding", "top", .definite },
    .{ "pb", "padding", "bottom", .definite },
    .{ "px", "padding", "left right", .definite },
    .{ "py", "padding", "top bottom", .definite },
    .{ "pl", "padding", "left", .definite },
    .{ "pr", "padding", "right", .definite },
    .{ "inset", "inset", "top right bottom left", .length },
    .{ "top", "inset", "top", .length },
    .{ "bottom", "inset", "bottom", .length },
    .{ "left", "inset", "left", .length },
    .{ "right", "inset", "right", .length },
    .{ "rounded", "corner_radii", "top_left top_right bottom_right bottom_left", .radius },
    .{ "roundedT", "corner_radii", "top_left top_right", .radius },
    .{ "roundedB", "corner_radii", "bottom_left bottom_right", .radius },
    .{ "roundedR", "corner_radii", "top_right bottom_right", .radius },
    .{ "roundedL", "corner_radii", "top_left bottom_left", .radius },
    .{ "roundedTl", "corner_radii", "top_left", .radius },
    .{ "roundedTr", "corner_radii", "top_right", .radius },
    .{ "roundedBl", "corner_radii", "bottom_left", .radius },
    .{ "roundedBr", "corner_radii", "bottom_right", .radius },
    .{ "border", "border_widths", "top right bottom left", .border },
    .{ "borderT", "border_widths", "top", .border },
    .{ "borderB", "border_widths", "bottom", .border },
    .{ "borderR", "border_widths", "right", .border },
    .{ "borderL", "border_widths", "left", .border },
    .{ "borderX", "border_widths", "left right", .border },
    .{ "borderY", "border_widths", "top bottom", .border },
};

const Suffix = struct { []const u8, []const u8 };
const length_values = [_]Suffix{
    .{ "0", "g.px(0.0)" },
    .{ "0p5", "g.rems(0.125)" },
    .{ "1", "g.rems(0.25)" },
    .{ "1p5", "g.rems(0.375)" },
    .{ "2", "g.rems(0.5)" },
    .{ "2p5", "g.rems(0.625)" },
    .{ "3", "g.rems(0.75)" },
    .{ "3p5", "g.rems(0.875)" },
    .{ "4", "g.rems(1.0)" },
    .{ "5", "g.rems(1.25)" },
    .{ "6", "g.rems(1.5)" },
    .{ "7", "g.rems(1.75)" },
    .{ "8", "g.rems(2.0)" },
    .{ "9", "g.rems(2.25)" },
    .{ "10", "g.rems(2.5)" },
    .{ "11", "g.rems(2.75)" },
    .{ "12", "g.rems(3.0)" },
    .{ "16", "g.rems(4.0)" },
    .{ "20", "g.rems(5.0)" },
    .{ "24", "g.rems(6.0)" },
    .{ "32", "g.rems(8.0)" },
    .{ "40", "g.rems(10.0)" },
    .{ "48", "g.rems(12.0)" },
    .{ "56", "g.rems(14.0)" },
    .{ "64", "g.rems(16.0)" },
    .{ "72", "g.rems(18.0)" },
    .{ "80", "g.rems(20.0)" },
    .{ "96", "g.rems(24.0)" },
    .{ "112", "g.rems(28.0)" },
    .{ "128", "g.rems(32.0)" },
    .{ "Auto", "g.auto()" },
    .{ "Px", "g.px(1.0)" },
    .{ "Full", "g.relative(1.0)" },
    .{ "1_2", "g.relative(0.5)" },
    .{ "1_3", "g.relative(1.0 / 3.0)" },
    .{ "2_3", "g.relative(2.0 / 3.0)" },
    .{ "1_4", "g.relative(0.25)" },
    .{ "2_4", "g.relative(0.5)" },
    .{ "3_4", "g.relative(0.75)" },
    .{ "1_5", "g.relative(0.2)" },
    .{ "2_5", "g.relative(0.4)" },
    .{ "3_5", "g.relative(0.6)" },
    .{ "4_5", "g.relative(0.8)" },
    .{ "1_6", "g.relative(1.0 / 6.0)" },
    .{ "5_6", "g.relative(5.0 / 6.0)" },
    .{ "1_12", "g.relative(1.0 / 12.0)" },
};

const radius_values = [_]Suffix{
    .{ "None", "g.px(0.0)" },
    .{ "Xs", "g.rems(0.125)" },
    .{ "Sm", "g.rems(0.25)" },
    .{ "Md", "g.rems(0.375)" },
    .{ "Lg", "g.rems(0.5)" },
    .{ "Xl", "g.rems(0.75)" },
    .{ "2xl", "g.rems(1.0)" },
    .{ "3xl", "g.rems(1.5)" },
    .{ "Full", "g.px(9999.0)" },
};

const border_values = [_]Suffix{
    .{ "0", "g.px(0.0)" },
    .{ "1", "g.px(1.0)" },
    .{ "2", "g.px(2.0)" },
    .{ "3", "g.px(3.0)" },
    .{ "4", "g.px(4.0)" },
    .{ "5", "g.px(5.0)" },
    .{ "6", "g.px(6.0)" },
    .{ "7", "g.px(7.0)" },
    .{ "8", "g.px(8.0)" },
    .{ "9", "g.px(9.0)" },
    .{ "10", "g.px(10.0)" },
    .{ "11", "g.px(11.0)" },
    .{ "12", "g.px(12.0)" },
    .{ "16", "g.px(16.0)" },
    .{ "20", "g.px(20.0)" },
    .{ "24", "g.px(24.0)" },
    .{ "32", "g.px(32.0)" },
};

const preset_start = "        // BEGIN GENERATED PRESETS\n";
const preset_end = "        // END GENERATED PRESETS";
const aliases_start = "        // BEGIN GENERATED ALIASES\n";
const aliases_end = "        // END GENERATED ALIASES";

fn presets(writer: *Writer) !void {
    for (prefixes, 0..) |prefix, index| {
        const name, const group, const fields, const kind = prefix;
        if (index != 0) try writer.writeAll("\n");
        try writer.print("        pub const {s} = LengthSetter(\"{s}\", \"{s}\").apply;\n", .{ name, group, fields });
        const values: []const Suffix = switch (kind) {
            .definite, .length => &length_values,
            .radius => &radius_values,
            .border => &border_values,
        };
        for (values) |value| {
            const suffix, const expression = value;
            const auto = mem.eql(u8, suffix, "Auto");
            if (auto and kind != .length) continue;
            try writer.print("        pub const {s}{s} = preset({s}, {s});\n", .{ name, suffix, name, expression });
            if (!auto and (kind == .length or kind == .definite)) {
                try writer.print("        pub const {s}Neg{s} = preset({s}, {s}.neg());\n", .{ name, suffix, name, expression });
            }
        }
    }
}

/// Only public declarations directly inside the Methods struct participate.
/// Nested helpers and file-level exports have different indentation.
fn aliases(writer: *Writer, methods: []const u8, path: []const u8, indent: []const u8) !void {
    try writer.print("{s}const StyleMethods = {s}(@This());\n", .{ indent, path });
    var lines = mem.splitScalar(u8, methods, '\n');
    while (lines.next()) |line| {
        const decl = mem.cutPrefix(u8, line, "        pub fn ") orelse
            mem.cutPrefix(u8, line, "        pub const ") orelse continue;
        const name = decl[0 .. mem.findAny(u8, decl, " (:=") orelse return error.InvalidDeclaration];
        try writer.print("{s}pub const {s} = StyleMethods.{s};\n", .{ indent, name, name });
    }
}

fn replace(allocator: Allocator, input: []const u8, start: []const u8, end: []const u8, content: []const u8) ![]const u8 {
    const before, const rest = mem.cut(u8, input, start) orelse return error.MissingStartMarker;
    _, const after = mem.cut(u8, rest, end) orelse return error.MissingEndMarker;
    return mem.concat(allocator, u8, &.{ before, start, content, end, after });
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    const cwd = std.Io.Dir.cwd();
    const methods_path = "src/style/methods.zig";
    const wrapper_path = "src/styled.zig";
    const methods = try cwd.readFileAlloc(init.io, methods_path, allocator, .limited(4 << 20));
    var output: Writer.Allocating = .init(allocator);
    if ((args.len == 3 or args.len == 2) and mem.eql(u8, args[1], "aliases")) {
        try aliases(&output.writer, methods, if (args.len == 3) args[2] else "@import(\"styled.zig\").Methods", "    ");
        return std.Io.File.stdout().writeStreamingAll(init.io, output.written());
    }
    if (args.len != 2) return error.ExpectedUpdateCheckOrAliases;
    const update = mem.eql(u8, args[1], "update");
    if (!update and !mem.eql(u8, args[1], "check")) return error.ExpectedUpdateCheckOrAliases;
    const wrapper = try cwd.readFileAlloc(init.io, wrapper_path, allocator, .limited(4 << 20));
    try presets(&output.writer);
    const new_methods = try replace(allocator, methods, preset_start, preset_end, output.written());
    var block: Writer.Allocating = .init(allocator);
    try aliases(&block.writer, new_methods, "Methods", "        ");
    const new_wrapper = try replace(allocator, wrapper, aliases_start, aliases_end, block.written());
    for ([_][]const u8{ methods_path, wrapper_path }, [_][]const u8{ methods, wrapper }, [_][]const u8{ new_methods, new_wrapper }) |path, old, new| {
        if (mem.eql(u8, old, new)) continue;
        if (!update) {
            std.debug.print("Stale generated methods in {s}. Run zig run tools/style/generate.zig -- update\n", .{path});
            return error.StaleMethods;
        }
        try cwd.writeFile(init.io, .{ .sub_path = path, .data = new });
    }
}
