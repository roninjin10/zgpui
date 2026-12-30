//! SVG loading and rendering. Adapted from GPUI svg_renderer.rs
//! (zed-industries/gpui 8033604e6b36262fd4548998ff5d0091d824ff37, Apache-2.0).
//!
//! Byte-backed documents can only reference embedded data. File access is
//! explicit through prepareSvg/loadSvg and the caller's FileSystem. No font
//! or image lookup performs network I/O. Clone retained handles before
//! sharing them and release each handle with deinit.
const std = @import("std");
const svg = @import("svg_backend");
const z2d = @import("z2d");
const g = @import("geometry.zig");
const a = @import("atlas.zig");
const assets = @import("assets.zig");
const fonts = @import("svg_renderer/fonts.zig");
const references = @import("svg_renderer/references.zig");
const path_coverage = @import("svg_renderer/coverage.zig");
const TextSystem = @import("text_system.zig").TextSystem;
const FileSystem = @import("file_system.zig").FileSystem;
const Allocator = std.mem.Allocator;
const Arc = @import("arc_cow.zig").Arc;
const Intrinsic = g.Size(f32);
const DeviceSize = a.DeviceSize;
const RenderImage = assets.RenderImage;
const Color = @import("color.zig");
const max_size = g.DevicePixels.init(8192);

pub const SMOOTH_SVG_SCALE_FACTOR: f32 = 2;
pub const RenderSvgParams = a.RenderSvgParams;
pub const SvgAlphaMask = a.SvgAlphaMask;
pub const SvgTextFont = fonts.SvgTextFont;
pub const SvgSize = union(enum) {
    /// Width constraint in device pixels. The height follows the intrinsic ratio.
    size: DeviceSize,
    /// The two dimensions may scale independently.
    exact_size: DeviceSize,
    /// Logical scale, supersampled at SMOOTH_SVG_SCALE_FACTOR.
    scale_factor: f32,
};

pub const SvgContent = union(enum) {
    embedded,
    bytes: []const u8,
    parsed: *const ParsedSvg,

    pub fn forPaint(self: SvgContent) @import("window_sprites.zig").SvgContent {
        return switch (self) {
            .embedded => .embedded,
            .bytes => |b| .{ .bytes = b },
            .parsed => |p| .{ .parsed = .init(p) },
        };
    }
};

pub const SvgRenderer = struct {
    allocator: Allocator,
    asset_source: assets.AssetSource,
    text_system: *TextSystem,

    /// Retains source and borrows the text system. Parsed documents keep
    /// their own font data and can outlive both the renderer and text system.
    pub fn init(allocator: Allocator, source: assets.AssetSource, text: *TextSystem) SvgRenderer {
        return .{ .allocator = allocator, .asset_source = source.clone(), .text_system = text };
    }

    pub fn clone(self: SvgRenderer) SvgRenderer {
        return init(self.allocator, self.asset_source, self.text_system);
    }

    pub fn deinit(self: *SvgRenderer) void {
        self.asset_source.deinit();
        self.* = undefined;
    }

    /// Parse SVG or SVGZ bytes, ignoring all file references.
    pub fn parseSvg(self: *const SvgRenderer, bytes: []const u8) !ParsedSvg {
        return self.parse(bytes, null);
    }

    /// Only use with trusted paths. The supplied provider may see absolute
    /// paths and '..' segments. Only direct references can request files.
    pub fn loadSvg(self: *const SvgRenderer, path: []const u8, fs: FileSystem) !ParsedSvg {
        const bytes = try fs.read(self.allocator, path, .unlimited);
        defer self.allocator.free(bytes);
        return self.prepareSvg(bytes, path, fs);
    }

    /// Load at most 64 distinct referenced paths, in order, up to 128 MiB
    /// in total. Missing or denied pictures are omitted.
    pub fn prepareSvg(self: *const SvgRenderer, bytes: []const u8, path: []const u8, fs: FileSystem) !ParsedSvg {
        return self.parse(bytes, .{ .path = path, .fs = fs });
    }

    fn parse(self: *const SvgRenderer, bytes: []const u8, files: ?references.Files) !ParsedSvg {
        const allocator = self.allocator;
        const uncompressed = try references.inflate(allocator, bytes);
        defer if (uncompressed) |buf| allocator.free(buf);
        var state: Document = .{
            .allocator = allocator,
            .tree = try svg.document.readWith(allocator, uncompressed orelse bytes, .{ .default_size = 100, .validate = false }),
        };
        errdefer state.deinit();
        const tree = &state.tree;
        const size = Intrinsic.init(@floatCast(tree.width), @floatCast(tree.height));
        inline for (.{ "width", "height" }, .{ svg.length.Axis.x, svg.length.Axis.y }) |field, axis| {
            if (tree.tree.attributeValue(tree.root_node, "", field)) |raw| {
                if (try svg.length.parse(raw, axis, .{ .width = 100, .height = 100 }) <= 0) return error.InvalidSize;
            }
        }
        if (!valid(size)) return error.InvalidSize;
        // The face walk validates and counts shapes in the same pass,
        // accepting an empty document as a transparent image.
        try state.fonts.load(allocator, self.text_system, tree);
        try state.images.load(allocator, tree, files, &state.fonts, self.text_system);
        return .{ .document = try .init(allocator, state) };
    }

    pub fn measureTextWidth(self: *const SvgRenderer, text: []const u8, font: SvgTextFont) !f32 {
        return fonts.measure(self.allocator, self.text_system, text, font);
    }

    /// Size may be a SvgSize or a floating-point scale factor.
    pub fn renderParsed(self: *const SvgRenderer, parsed: *const ParsedSvg, size: anytype) !RenderImage {
        _ = self;
        return parsed.rasterizeImage(switch (@typeInfo(@TypeOf(size))) {
            .float, .comptime_float, .comptime_int => .{ .scale_factor = size },
            .@"struct" => |info| blk: {
                if (info.field_names.len != 1) @compileError("expected one SvgSize alternative");
                const field = info.field_names[0];
                break :blk @unionInit(SvgSize, field, @field(size, field));
            },
            else => size,
        });
    }

    pub fn renderSingleFrame(self: *const SvgRenderer, bytes: []const u8, scale: f32) !RenderImage {
        var parsed = try self.parseSvg(bytes);
        defer parsed.deinit();
        return parsed.intoImage(scale);
    }

    /// Adapter for a path-backed image already read by ImageAssetLoader.
    pub fn renderPath(self: *const SvgRenderer, bytes: []const u8, path: []const u8, files: FileSystem, scale: f32) !RenderImage {
        var parsed = try self.prepareSvg(bytes, path, files);
        defer parsed.deinit();
        return parsed.intoImage(scale);
    }

    /// A null result means the embedded asset did not exist.
    pub fn resolve(self: *const SvgRenderer, path: []const u8, content: SvgContent) !?ParsedSvg {
        switch (content) {
            .parsed => |parsed| return parsed.clone(),
            .bytes => |b| return try self.parseSvg(b),
            .embedded => {
                var bytes = try self.asset_source.load(path) orelse return null;
                defer bytes.deinit();
                return try self.parseSvg(bytes.asRef());
            },
        }
    }

    /// callback.call receives a synchronous borrow of the parsed document.
    pub fn withSvg(self: *const SvgRenderer, comptime T: type, path: []const u8, content: SvgContent, callback: anytype) !?T {
        var parsed = try self.resolve(path, content) orelse return null;
        defer parsed.deinit();
        return try callback.call(&parsed);
    }

    pub fn intrinsicSize(self: *const SvgRenderer, path: []const u8, bytes: ?[]const u8) !?Intrinsic {
        var parsed = try self.resolve(path, if (bytes) |b| .{ .bytes = b } else .embedded) orelse return null;
        defer parsed.deinit();
        return parsed.intrinsicSize();
    }

    pub fn renderAlphaMask(self: *const SvgRenderer, path: []const u8, bytes: ?[]const u8, requested: DeviceSize, limit: g.DevicePixels) !?SvgAlphaMask {
        var parsed = try self.resolve(path, if (bytes) |b| .{ .bytes = b } else .embedded) orelse return null;
        defer parsed.deinit();
        return try parsed.renderAlphaMask(requested, limit);
    }
};

const Document = struct {
    allocator: Allocator,
    tree: svg.Document,
    fonts: fonts.Faces = .{},
    images: references.Images = .{},

    pub fn deinit(self: *Document) void {
        self.fonts.deinit(self.allocator);
        self.images.deinit(self.allocator);
        self.tree.deinit();
    }
};

pub const ParsedSvg = struct {
    document: Arc(Document),

    pub const paintRasterSize = a.paintRasterSize;

    pub fn clone(self: *const ParsedSvg) ParsedSvg {
        return .{ .document = self.document.clone() };
    }

    pub fn deinit(self: *ParsedSvg) void {
        self.document.deinit();
        self.* = undefined;
    }

    pub fn intrinsicSize(self: *const ParsedSvg) Intrinsic {
        const tree = &self.document.asRef().tree;
        return .init(@floatCast(tree.width), @floatCast(tree.height));
    }

    pub fn containsRasterImage(self: *const ParsedSvg) bool {
        return self.document.asRef().images.contains_raster;
    }

    /// Return an owned, tightly packed alpha plane for a monochrome atlas.
    pub fn renderAlphaMask(self: *const ParsedSvg, requested: DeviceSize, limit: g.DevicePixels) !SvgAlphaMask {
        if (requested.width.value <= 0 or requested.height.value <= 0) return error.InvalidSize;
        var raster = try self.rasterize(.{ .size = requested }, limit);
        defer raster.deinit();
        const alpha = try raster.allocator.alloc(u8, raster.pixels().len);
        for (alpha, raster.pixels()) |*out, pixel| out.* = pixel.a;
        return .{ .intrinsic_size = self.intrinsicSize(), .size = raster.size(), .bytes = alpha, .owner = raster.allocator };
    }

    /// Vector-only images retain this document to render at the actual paint
    /// resolution. Images with bitmap children reuse the decoded first frame.
    pub fn intoImage(self: *const ParsedSvg, scale_factor: f32) !RenderImage {
        var image = try self.rasterizeImage(.{ .scale_factor = scale_factor });
        errdefer image.deinit();
        if (!self.containsRasterImage()) {
            var retained = self.clone();
            errdefer retained.deinit();
            image.svg = try .init(self.document.asRef().allocator, retained);
        }
        return image;
    }

    fn rasterizeImage(self: *const ParsedSvg, size: SvgSize) !RenderImage {
        var target = size;
        const scale: f32 = if (target == .scale_factor) SMOOTH_SVG_SCALE_FACTOR else 1;
        if (target == .scale_factor) target.scale_factor *= scale;
        var raster = try self.rasterize(target, max_size);
        defer raster.deinit();
        const bytes = try raster.bgra(false);
        errdefer raster.allocator.free(bytes);
        const frame = try assets.ImageFrame.fromBgra(raster.allocator, @intCast(raster.surface.getWidth()), @intCast(raster.surface.getHeight()), bytes, .zero);
        var result = try RenderImage.fromFrames(raster.allocator, &.{frame});
        result.scale_factor = scale;
        return result;
    }

    /// Straight BGRA8 tile. Small tiles use 2x2 coverage samples, averaged
    /// before conversion to straight alpha to preserve color at the edges.
    pub fn rasterizeForPaint(self: *const ParsedSvg, requested: DeviceSize) !a.AtlasData {
        if (requested.width.value <= 0 or requested.height.value <= 0) return error.InvalidSize;
        const size = paintRasterSize(requested, max_size);
        const w = size.width.value;
        const h = size.height.value;
        const supersample = w * h <= 256 * 256 and @max(w, h) <= 4096;
        const sample = if (supersample) a.deviceSize(w * 2, h * 2) else size;
        var raster = try self.rasterize(.{ .exact_size = sample }, max_size);
        defer raster.deinit();
        return .{ .size = size, .bytes = try raster.bgra(supersample), .owner = raster.allocator };
    }

    fn rasterize(self: *const ParsedSvg, target: SvgSize, limit: g.DevicePixels) !Raster {
        const doc = self.document.asRef();
        const intrinsic = self.intrinsicSize();
        const desired: Intrinsic = switch (target) {
            .size => |s| intrinsic.mul(s.width.asF32() / intrinsic.width),
            .exact_size => |s| .init(s.width.asF32(), s.height.asF32()),
            .scale_factor => |factor| intrinsic.mul(factor),
        };
        const size = try capSides(desired, limit);
        const width: i32 = @intFromFloat(size.width);
        const height: i32 = @intFromFloat(size.height);
        if (width == 0 or height == 0) return error.InvalidSize;
        var surface = try z2d.Surface.init(.image_surface_rgba, doc.allocator, width, height);
        errdefer surface.deinit(doc.allocator);

        // The backend temporarily installs per-draw CSS variables and
        // measurement callbacks. Keep those on a private cursor over the
        // immutable retained tree so independent paints don't race.
        var tree = doc.tree;
        const scale = z2d.Transformation.identity.scale(size.width / tree.width, size.height / tree.height);
        try svg.raster.drawFrom(doc.allocator, &surface, &tree, tree.paths(), scale.mul(tree.transformFor(0, 0, tree.width, tree.height)), .{
            .path_coverage = .{
                .fill = path_coverage.fill,
                .stroke = path_coverage.tryStroke,
                .mask_region = path_coverage.maskRegion,
                .apply_mask = path_coverage.applyMask,
            },
            .images = doc.images.resolver(),
            .platform_fonts = doc.fonts.provider(),
            .omit_missing_resources = true,
        });
        return .{ .surface = surface, .allocator = doc.allocator };
    }
};

fn valid(size: Intrinsic) bool {
    return size.width > 0 and size.height > 0 and std.math.isFinite(size.width) and std.math.isFinite(size.height);
}

/// Keep fractional dimensions for the drawing transform even though the
/// underlying pixel buffer uses integer dimensions.
fn capSides(size: Intrinsic, limit: g.DevicePixels) !Intrinsic {
    if (!valid(size) or limit.value <= 0) return error.InvalidSize;
    const side = @min(max_size.asF32(), limit.asF32());
    const w = size.width;
    const h = size.height;
    if (@max(w, h) <= side) return size;
    return if (w >= h) .init(side, @max(1, @floor(h / w * side))) else .init(@max(1, @floor(w / h * side)), side);
}

const Raster = struct {
    allocator: Allocator,
    surface: z2d.Surface,

    fn size(self: *const Raster) DeviceSize {
        return a.deviceSize(self.surface.getWidth(), self.surface.getHeight());
    }

    fn pixels(self: *const Raster) []const z2d.pixel.RGBA {
        return std.mem.bytesAsSlice(z2d.pixel.RGBA, self.surface.image_surface_rgba.buf);
    }

    fn deinit(self: *Raster) void {
        self.surface.deinit(self.allocator);
    }

    fn bgra(self: *const Raster, supersample: bool) ![]u8 {
        const src = self.pixels();
        const out = try self.allocator.alloc(u8, if (supersample) src.len else 4 * src.len);
        const dst = std.mem.bytesAsSlice([4]u8, out);
        if (supersample) {
            const w: usize = @intCast(self.surface.getWidth());
            for (dst, 0..) |*pixel, i| {
                const top = i / (w / 2) * 2 * w + i % (w / 2) * 2;
                inline for (.{ "r", "g", "b", "a" }, 0..) |field, j| {
                    var sum: u16 = 0;
                    inline for (.{ top, top + 1, top + w, top + w + 1 }) |offset| sum += @field(src[offset], field);
                    pixel[j] = @intCast((sum + 2) / 4);
                }
                Color.swapRgbaPaToBgra(pixel);
            }
        } else {
            for (src, dst) |pixel, *output| {
                output.* = .{ pixel.b, pixel.g, pixel.r, pixel.a };
                Color.unpremultiply(output);
            }
        }
        return out;
    }
};

test {
    _ = path_coverage;
    _ = @import("svg_renderer/tests.zig");
}
