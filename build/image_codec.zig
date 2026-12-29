//! Reuse the pinned z2dimg, z2d, VP8 and RIFF sources from vendor/svg.
//! Call after build/svg.zig. The renderer uses premultiplied pixels, while
//! GPUI's decoded and clipboard buffers must keep even fully transparent RGB.
const std = @import("std");

pub fn add(b: *std.Build, gpui: *std.Build.Module) void {
    const svg = gpui.import_table.get("svg_backend") orelse @panic("install build/svg.zig before build/image_codec.zig");
    const images = svg.import_table.get("z2dimg").?;
    // Materialize the imported sources with a straight-alpha pixel adapter
    // in the build cache. No vendored file or renderer module is changed.
    const files = b.addWriteFiles();
    const dir = files.addCopyDirectory(b.path("vendor/svg/z2dimg/src"), "codec", .{ .exclude_extensions = &.{"pixels.zig"} });
    _ = files.addCopyFile(b.path("src/image_codec/straight.zig"), "codec/pixels.zig");
    const mod = b.createModule(.{
        .root_source_file = dir.path(b, "root.zig"),
        .target = gpui.resolved_target,
        .optimize = gpui.optimize,
    });
    mod.addImport("original", images);
    for ([_][]const u8{ "z2d", "vp8", "riff" }) |name| {
        mod.addImport(name, images.import_table.get(name).?);
    }
    gpui.addImport("image_backend", mod);
}
