//! Offline Zig modules for the vendored SVG renderer. See vendor/svg/README.md.
const std = @import("std");
const Module = std.Build.Module;

fn dependency(b: *std.Build, gpui: *Module, comptime name: []const u8) *Module {
    const root = if (comptime std.mem.eql(u8, name, "z2d")) "z2d.zig" else "root.zig";
    return b.createModule(.{
        .root_source_file = b.path("vendor/svg/" ++ name ++ "/src/" ++ root),
        .target = gpui.resolved_target,
        .optimize = gpui.optimize,
    });
}

pub fn add(b: *std.Build, gpui: *Module) void {
    const z2d = dependency(b, gpui, "z2d");
    const options = b.addOptions();
    options.addOption(bool, "simd", true);
    options.addOption(u32, "vector_length", 16);
    options.addOption(enum { single, double }, "float_precision", .double);
    z2d.addOptions("z2d_options", options);

    const images = dependency(b, gpui, "z2dimg");
    images.addImport("z2d", z2d);
    images.addImport("vp8", dependency(b, gpui, "vp8"));
    images.addImport("riff", dependency(b, gpui, "riff"));

    const xml = dependency(b, gpui, "zxml");
    xml.addImport("charset", dependency(b, gpui, "zig_charset"));
    const tree = dependency(b, gpui, "ztree");
    tree.addImport("zxml", xml);
    const css = dependency(b, gpui, "css");
    css.addImport("ztree", tree);
    const uri = dependency(b, gpui, "uri");
    uri.addImport("z46", dependency(b, gpui, "z46"));

    const svg = dependency(b, gpui, "svg");
    svg.addImport("z2d", z2d);
    svg.addImport("z2dimg", images);
    svg.addImport("zxml", xml);
    svg.addImport("ztree", tree);
    svg.addImport("css", css);
    svg.addImport("uri", uri);
    gpui.addImport("svg_backend", svg);
    gpui.addImport("z2d", z2d);
}
