//! Zig rewrite under Apache-2.0 of crates/gpui_platform_macos/src/pasteboard.rs
//! and crates/gpui/src/assets/image_adapter.rs at 8033604e6b36262fd4548998ff5d0091d824ff37.
//! Work exclusively with in-memory representations, never a live pasteboard.

const std = @import("std");
const n = @import("native.zig");
const images = @import("../image_format.zig");
const ImageFormat = images.ImageFormat;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const private_prefix = "dev.gpui.image.";

const Codec = struct {
    uti: []const u8,
    format: ImageFormat,
    suffixes: []const u8,
};

fn codec(comptime uti: []const u8, comptime mime: []const u8, comptime suffixes: []const u8) Codec {
    return .{ .uti = uti, .format = .{ .mime = .newStatic("image/" ++ mime) }, .suffixes = suffixes };
}

// These are also the preferred identifiers when the type registry has no
// tags (common in sandboxed services). Only ImageIO decides availability.
// Keep GPUI's built-ins first. SVG is a pasteboard type only. TGA requires
// a type hint, so it isn't advertised for automatic resource detection.
const codecs = [_]Codec{
    codec("public.png", "png", "png apng"),
    codec("public.jpeg", "jpeg", "jpg jpeg jpe jfif"),
    codec("org.webmproject.webp", "webp", "webp"),
    codec("com.compuserve.gif", "gif", "gif"),
    codec("public.svg-image", "svg+xml", ""),
    codec("com.microsoft.bmp", "bmp", "bmp"),
    codec("public.tiff", "tiff", "tif tiff"),
    codec("com.microsoft.ico", "ico", "ico"),
    codec("public.pbm", "x-portable-anymap", "pnm pbm pgm ppm"),
    codec("public.heic", "heic", "heic"),
    codec("public.heics", "heic-sequence", "heics"),
    codec("public.heif", "heif", "heif hif"),
    codec("public.heifs", "heif-sequence", "heifs"),
    codec("public.avci", "avci", "avci"),
    codec("public.avif", "avif", "avif"),
    codec("public.avis", "avif-sequence", "avifs"),
    codec("public.jpeg-2000", "jp2", "jp2 j2k jpf jpx jpc j2c"),
    codec("public.jpeg-xl", "jxl", "jxl"),
    codec("public.mpo-image", "mpo", "mpo"),
    codec("com.apple.icns", "icns", "icns"),
    codec("com.microsoft.cur", "x-win-cursor", "cur"),
    codec("com.microsoft.dds", "vnd-ms.dds", "dds"),
    codec("com.adobe.photoshop-image", "vnd.adobe.photoshop", "psd"),
    codec("com.truevision.tga-image", "x-tga", ""),
    codec("com.ilm.openexr-image", "x-exr", "exr"),
    codec("com.sgi.sgi-image", "sgi", "sgi rgb rgba bw"),
    codec("public.radiance", "vnd.radiance", "hdr pic"),
    codec("com.apple.pict", "x-pict", "pict pct pictclipping"),
    codec("com.apple.atx", "x-atx", "atx"),
    codec("org.khronos.astc", "astc", "astc"),
    codec("org.khronos.ktx", "ktx", "ktx"),
    codec("org.khronos.ktx2", "ktx2", "ktx2"),
    codec("public.pvr", "x-pvr", "pvr"),
    codec("org.nema.dicom", "dicom", "dcm dicom"),
    codec("com.adobe.raw-image", "x-adobe-dng", "dng"),
    codec("com.canon.tif-raw-image", "x-canon-tif", ""),
    codec("com.canon.crw-raw-image", "x-canon-crw", "crw"),
    codec("com.canon.cr2-raw-image", "x-canon-cr2", "cr2"),
    codec("com.canon.cr3-raw-image", "x-canon-cr3", "cr3"),
    codec("com.dxo.raw-image", "x-dxo-dxo", "dxo"),
    codec("com.leafamerica.raw-image", "x-leaf-mos", "mos"),
    codec("com.hasselblad.fff-raw-image", "x-hasselblad-fff", "fff"),
    codec("com.hasselblad.3fr-raw-image", "x-hasselblad-3fr", "3fr"),
    codec("com.nikon.raw-image", "x-nikon-nef", "nef"),
    codec("com.nikon.nrw-raw-image", "x-nikon-nrw", "nrw"),
    codec("com.nikon.nefx-raw-image", "x-nikon-nefx", "nefx"),
    codec("com.pentax.raw-image", "x-pentax-pef", "pef"),
    codec("com.samsung.raw-image", "x-samsung-srw", "srw"),
    codec("com.sony.raw-image", "x-sony-srf", "srf"),
    codec("com.sony.sr2-raw-image", "x-sony-sr2", "sr2"),
    codec("com.sony.arw-raw-image", "x-sony-arw", "arw"),
    codec("com.sony.axr-raw-image", "x-sony-axr", "axr"),
    codec("com.epson.raw-image", "x-epson-erf", "erf"),
    codec("com.kodak.raw-image", "x-kodak-dcr", "dcr kdc"),
    codec("com.phaseone.raw-image", "x-phaseone-iiq", "iiq"),
    codec("com.fuji.raw-image", "x-fuji-raf", "raf"),
    codec("com.panasonic.raw-image", "x-panasonic-raw", "raw"),
    codec("com.panasonic.rw2-raw-image", "x-panasonic-rw2", "rw2"),
    codec("com.leica.raw-image", "x-leica-raw", ""),
    codec("com.leica.rwl-raw-image", "x-leica-rwl", "rwl"),
    codec("com.konicaminolta.raw-image", "x-minolta-mrw", "mrw"),
    codec("com.olympus.sr-raw-image", "x-olympus-sr", "srw"),
    codec("com.olympus.or-raw-image", "x-olympus-orf", "orf"),
};

fn known(uti: []const u8) ?Codec {
    for (codecs) |item| if (eql(u8, item.uti, uti)) return item;
    return null;
}

pub fn canonicalUti(format: ImageFormat) ?[]const u8 {
    for (codecs) |item| if (item.format.eql(format)) return item.uti;
    const mime = format.mimeType();
    if (eql(u8, mime, "image/apng")) return "public.png";
    if (eql(u8, mime, "image/x-ms-bmp")) return "com.microsoft.bmp";
    if (eql(u8, mime, "image/x-portable-bitmap") or eql(u8, mime, "image/x-portable-graymap") or
        eql(u8, mime, "image/x-portable-pixmap")) return "public.pbm";
    return null;
}

/// Return an owned format. Unrecognized and non-image pasteboard types are skipped.
pub fn imageFormatForType(allocator: Allocator, uti: []const u8) !?ImageFormat {
    if (known(uti)) |item| return item.format;
    if (std.mem.startsWith(u8, uti, private_prefix)) {
        const encoded = uti[private_prefix.len..];
        if (encoded.len % 2 != 0) return null;
        const buffer = try allocator.alloc(u8, encoded.len / 2);
        defer allocator.free(buffer);
        const mime = std.fmt.hexToBytes(buffer, encoded) catch return null;
        if (!std.unicode.utf8ValidateSlice(mime)) return null;
        return ImageFormat.fromMimeType(allocator, mime);
    }
    if (uti.len == 0 or std.mem.findScalar(u8, uti, 0) != null or !std.unicode.utf8ValidateSlice(uti)) return null;
    const pool = n.objc_autoreleasePoolPush();
    defer n.objc_autoreleasePoolPop(pool);
    const identifier = try n.string(uti);
    defer n.CFRelease(identifier);
    const kind = n.utType("typeWithIdentifier:", identifier) orelse return null;
    const mime = n.property(?n.String, kind, "preferredMIMEType") orelse return null;
    var buffer: [256]u8 = undefined;
    return ImageFormat.fromMimeType(allocator, n.toUtf8(mime, &buffer) orelse return null);
}

/// Return an allocator-owned identifier. A dynamic or lossy mapping uses
/// GPUI's reversible lowercase hex encoding of the canonical MIME type.
pub fn pasteboardTypeForImage(allocator: Allocator, format: ImageFormat) ![]u8 {
    if (canonicalUti(format)) |uti| {
        if (known(uti).?.format.eql(format)) return allocator.dupe(u8, uti);
    }
    const pool = n.objc_autoreleasePoolPush();
    defer n.objc_autoreleasePoolPop(pool);
    const mime = try n.string(format.mimeType());
    defer n.CFRelease(mime);
    if (n.utType("typeWithMIMEType:", mime)) |kind| {
        if (n.property(u8, kind, "isDynamic") == 0) {
            var buffer: [512]u8 = undefined;
            if (n.toUtf8(n.property(n.String, kind, "identifier"), &buffer)) |identifier| {
                if (try imageFormatForType(allocator, identifier)) |value| {
                    var reverse = value;
                    defer reverse.deinit();
                    if (reverse.eql(format)) return allocator.dupe(u8, identifier);
                }
            }
        }
    }
    return std.fmt.allocPrint(allocator, private_prefix ++ "{x}", .{format.mimeType()});
}

/// A pasteboard flavor whose bytes are borrowed for the duration of selection.
pub const ClipboardRepresentation = struct {
    uti: []const u8,
    bytes: []const u8,
};

/// Choose the first nonempty representation at the best rank. Preserve opaque
/// encoded data and SVG even when ImageIO has no decoder for the chosen type.
pub fn readClipboardImage(allocator: Allocator, choices: []const ClipboardRepresentation, preferences: images.ClipboardImagePreferences) !?images.Image {
    var best: ?ImageFormat = null;
    defer if (best) |*item| item.deinit();
    var best_rank: usize = std.math.maxInt(usize);
    var bytes: []const u8 = "";
    for (choices) |choice| {
        if (choice.bytes.len == 0) continue;
        var format = try imageFormatForType(allocator, choice.uti) orelse continue;
        const rank = preferences.rank(format);
        if (rank >= best_rank) {
            format.deinit();
            continue;
        }
        if (best) |*previous| previous.deinit();
        best = format;
        bytes = choice.bytes;
        best_rank = rank;
        if (rank == 0) break;
    }
    return try images.Image.fromBytes(allocator, best orelse return null, bytes);
}

pub fn findIdentifier(identifiers: n.Array, uti: []const u8) ?n.String {
    var buffer: [512]u8 = undefined;
    for (0..@intCast(n.CFArrayGetCount(identifiers))) |index| {
        const id: n.String = @ptrCast(n.CFArrayGetValueAtIndex(identifiers, @intCast(index)));
        if (eql(u8, n.toUtf8(id, &buffer) orelse continue, uti)) return id;
    }
    return null;
}

// assets.ImageDecoder.extensions promises static lifetime, including the
// outer slice. Intern the first complete OS snapshot in process-lifetime
// pages, independent of any particular application's asset allocator. A
// failed construction or a concurrent loser releases all of its pages.
const Suffixes = struct {
    list: std.ArrayList([]const u8) = .empty,
    var published: std.atomic.Value(?*const Suffixes) = .init(null);

    fn add(self: *Suffixes, arena: Allocator, suffix: []const u8) !void {
        if (suffix.len == 0 or std.mem.findAny(u8, suffix, "./\\\x00") != null or
            std.ascii.eqlIgnoreCase(suffix, "svg") or std.ascii.eqlIgnoreCase(suffix, "svgz")) return;
        for (self.list.items) |existing| if (std.ascii.eqlIgnoreCase(suffix, existing)) return;
        try self.list.append(arena, try std.ascii.allocLowerString(arena, suffix));
    }
};

/// Immutable ImageIO registry snapshot. All aliases for a type share the
/// identifier retained by the CFArray. The static GPUI preference order wins.
pub const Catalog = struct {
    identifiers: n.Array,
    formats: std.ArrayList(ImageFormat) = .empty,
    types: std.ArrayList(n.String) = .empty,
    suffixes: []const []const u8 = &.{},
    allocator: Allocator,

    pub fn init(allocator: Allocator) !Catalog {
        const pool = n.objc_autoreleasePoolPush();
        defer n.objc_autoreleasePoolPop(pool);
        var result = Catalog{ .allocator = allocator, .identifiers = n.CGImageSourceCopyTypeIdentifiers() orelse return error.OutOfMemory };
        errdefer result.deinit();
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        var published = false;
        defer if (!published) arena.deinit();
        const existing = Suffixes.published.load(.acquire);
        var suffixes = Suffixes{};
        for (codecs) |item| {
            if (item.format.eql(ImageFormat.SVG)) continue;
            const id = findIdentifier(result.identifiers, item.uti) orelse continue;
            try result.addFormat(id, item.format);
            var parts = std.mem.tokenizeScalar(u8, item.suffixes, ' ');
            if (existing == null) {
                while (parts.next()) |suffix| try suffixes.add(arena.allocator(), suffix);
            }
        }

        var buffer: [512]u8 = undefined;
        for (0..@intCast(n.CFArrayGetCount(result.identifiers))) |index| {
            const id: n.String = @ptrCast(n.CFArrayGetValueAtIndex(result.identifiers, @intCast(index)));
            const uti = n.toUtf8(id, &buffer) orelse continue;
            if (isVector(uti)) continue;
            const tga = eql(u8, uti, "com.truevision.tga-image");
            const kind = n.utType("typeWithIdentifier:", id) orelse continue;
            const tags = n.property(n.Dictionary, kind, "tags");
            if (n.getArray(tags, n.UTTagClassMIMEType)) |mimes| {
                for (0..@intCast(n.CFArrayGetCount(mimes))) |j| {
                    const mime = n.toUtf8(@ptrCast(n.CFArrayGetValueAtIndex(mimes, @intCast(j))), &buffer) orelse continue;
                    var format = try ImageFormat.fromMimeType(allocator, mime) orelse continue;
                    defer format.deinit();
                    if (!format.eql(ImageFormat.SVG)) try result.addFormat(id, format);
                }
            }
            if (!tga and existing == null) {
                if (n.getArray(tags, n.UTTagClassFilenameExtension)) |extensions| {
                    for (0..@intCast(n.CFArrayGetCount(extensions))) |j| {
                        const suffix = n.toUtf8(@ptrCast(n.CFArrayGetValueAtIndex(extensions, @intCast(j))), &buffer) orelse continue;
                        try suffixes.add(arena.allocator(), suffix);
                    }
                }
            }
        }
        const table = existing orelse blk: {
            const fresh = try arena.allocator().create(Suffixes);
            fresh.* = suffixes;
            if (Suffixes.published.cmpxchgStrong(null, fresh, .acq_rel, .acquire)) |winner| break :blk winner.?;
            published = true;
            break :blk fresh;
        };
        result.suffixes = table.list.items;
        return result;
    }

    pub fn deinit(self: *Catalog) void {
        n.CFRelease(self.identifiers);
        for (self.formats.items) |*format| format.deinit();
        self.formats.deinit(self.allocator);
        self.types.deinit(self.allocator);
        self.* = undefined;
    }

    fn addFormat(self: *Catalog, id: n.String, format: ImageFormat) !void {
        for (self.formats.items) |other| if (other.eql(format)) return;
        try self.types.append(self.allocator, id);
        try self.formats.ensureUnusedCapacity(self.allocator, 1);
        self.formats.appendAssumeCapacity(format.clone());
    }

    pub fn identifier(self: *const Catalog, format: ImageFormat) ?n.String {
        for (self.formats.items, self.types.items) |candidate, id| if (candidate.eql(format)) return id;
        return findIdentifier(self.identifiers, canonicalUti(format) orelse return null);
    }
};

pub fn isVector(uti: []const u8) bool {
    return eql(u8, uti, "public.svg-image") or eql(u8, uti, "com.adobe.pdf") or eql(u8, uti, "com.adobe.encapsulated-postscript");
}
