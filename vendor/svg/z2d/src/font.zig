// SPDX-License-Identifier: MPL-2.0
//   Copyright © 2024-2026 Chris Marchesi

//! Contains abstractions for font and collection data required for drawing
//! text.
//!
//! Font data can currently be loaded in from whole, single-font
//! TrueType/OpenType files, or from font collection files (aka TTC/TrueType
//! Font Collection files).
//!
//! Interactions with font enumeration or substitution subsystems like
//! fontconfig are not supported - this means that the font file to be used
//! must be located ahead of time and contain all of the fonts and glyphs
//! necessary to render the desired text (no falling back to other fonts).

const std = @import("std");

const Float = @import("z2d.zig").Float;

const readerInt = @import("internal/util.zig").readerInt;
const readerSeek = @import("internal/util.zig").readerSeek;

/// Errors associated with reading font file data, generally an alias for file
/// and stream read operations.
pub const ReaderError = error{ InvalidSeek, EndOfStream, ReadFailed };

/// Represents a full collection of fonts, loaded from either a single-font
/// file (e.g., .otf, .ttf), or font collection file (.ttc).
pub const File = struct {
    /// The type of the font file.
    pub const Type = enum {
        /// A file containing a single font (.otf, .ttf, etc).
        single,

        /// A file containing a collection (.ttc, etc).
        collection,
    };

    /// The binary font data.
    buffer: []const u8,

    /// The number of fonts in the font file.
    num_fonts: union(Type) {
        single: void,
        collection: u32,
    },

    /// Errors associated with loading a font from a file.
    pub const LoadFileError = LoadBufferError || std.Io.Dir.ReadFileAllocError;

    /// Opens the font or font collection file at `filename` and loads its
    /// offsets.
    ///
    /// `deinit` must be called to free the memory when you are finished with
    /// the font data.
    pub fn loadFile(io: std.Io, alloc: std.mem.Allocator, filename: []const u8) LoadFileError!File {
        return loadBuffer(try std.Io.Dir.cwd().readFileAlloc(io, filename, alloc, .unlimited));
    }

    /// Errors associated with loading a font from a buffer.
    pub const LoadBufferError = DetectFileTypeError || ReaderError;

    /// Loads and validates a font from a buffer. Expects the font to be a single
    /// font file (collections are not supported).
    ///
    /// Do not use `deinit` when using this function, as it will produce illegal
    /// behavior.
    pub fn loadBuffer(buffer: []const u8) LoadBufferError!File {
        var file = std.Io.Reader.fixed(buffer);
        switch (try detectFileType(&file)) {
            .single => return .{ .buffer = buffer, .num_fonts = .single },
            .collection => {
                // Our file type detection will leave the reader at the
                // numFonts entry, so we can just read that in.
                const num_fonts = try readerInt(&file, u32, .big);
                return .{
                    .buffer = buffer,
                    .num_fonts = .{ .collection = num_fonts },
                };
            },
        }
    }

    /// Frees the memory allocated when using `loadFile`. It's an illegal operation
    /// to use this with `loadBuffer`.
    pub fn deinit(self: *File, alloc: std.mem.Allocator) void {
        alloc.free(self.buffer);
        self.* = undefined;
    }

    /// Errors associated with loading a font from the file.
    pub const LoadFontIndexError = error{
        /// The index is out of range of the amount of fonts in the file.
        IndexOutOfRange,
    } || ReaderError || Font.LoadBufferOffsetError;

    /// Retrieves the font at `index` in the file. Performs checksum validation
    /// on the data.
    pub fn loadFontIndex(self: *const File, index: u32) LoadFontIndexError!Font {
        const offset: u32 = switch (self.num_fonts) {
            .single => single: {
                if (index != 0) {
                    return error.IndexOutOfRange;
                }
                break :single 0;
            },
            .collection => |num_fonts| collection: {
                if (index > num_fonts - 1) {
                    return error.IndexOutOfRange;
                }
                var reader: std.Io.Reader = .fixed(self.buffer);
                try readerSeek(&reader, 12 + 4 * index);
                break :collection try readerInt(&reader, u32, .big);
            },
        };

        return try Font.loadBufferOffset(self.buffer, offset);
    }

    /// Errors associated with validating the font file type.
    const DetectFileTypeError = error{
        /// The font file's magic number (first u32) does not match a supported
        /// format.
        InvalidFormat,
    } || ReaderError;

    fn detectFileType(file: *std.Io.Reader) DetectFileTypeError!Type {
        var header: [4]u8 = @splat(0);
        try file.readSliceAll(&header);

        // Font files

        if (std.mem.eql(u8, &header, &.{ '1', 0, 0, 0 })) return .single;
        if (std.mem.eql(u8, &header, "OTTO")) return .single;
        if (std.mem.eql(u8, &header, &.{ 0, 1, 0, 0 })) return .single;
        if (std.mem.eql(u8, &header, "true")) return .single;

        // Font collections
        if (std.mem.eql(u8, &header, "ttcf")) {
            // Validate the major/minor versions to ensure that they are of the
            // versions that we support.
            const major_version = try readerInt(file, u16, .big);
            const minor_version = try readerInt(file, u16, .big);
            if ((major_version == 1 or major_version == 2) and minor_version == 0) {
                return .collection;
            }
        }

        // Invalid or unrecognized format
        return error.InvalidFormat;
    }
};

/// Represents all static font data (loaded font based on family selection
/// data, table directory, metrics, etc), including any file handles associated
/// with the font.
pub const Font = struct {
    file: std.Io.Reader,
    dir: Directory,
    meta: Meta,

    /// Where this font's table directory starts in `file`: zero for a
    /// single-font file, and wherever the collection header says for a font
    /// out of a collection.
    offset: u32 = 0,

    /// Errors associated with loading a font from a buffer and selected offset.
    pub const LoadBufferOffsetError = ReaderError || Directory.InitError || Meta.InitError;

    /// Loads and validates a font from the supplied `buffer`, at the supplied
    /// `offset`. For single-font files, the offset should always be zero.
    ///
    /// Note that other than the checksum verification and the requirement for
    /// certain tables, there are no guarantees on this function with regards
    /// to correctness. Choosing the incorrect offset is likely to result in
    /// undefined behavior. It is recommended to use the functionality within
    /// `File` instead, which supplies a higher-level interface.
    pub fn loadBufferOffset(buffer: []const u8, offset: u32) LoadBufferOffsetError!Font {
        var file = std.Io.Reader.fixed(buffer);
        try readerSeek(&file, offset);
        const dir = try Directory.init(&file);
        const meta = try Meta.init(&file, dir);
        // Reset our stream before we return it
        try readerSeek(&file, 0);

        return .{
            .file = file,
            .dir = dir,
            .meta = meta,
            .offset = offset,
        };
    }

    /// Extents for the font, computed off of metrics for a supplied font size
    /// and expressed in pixels. Can be used to correctly position text.
    ///
    /// Relative vertical figures like `ascender` and `descender` are oriented
    /// with a top-left origin system, versus the bottom-left origin that fonts
    /// are normally expressed in. This means that `ascender` will usually be
    /// negative and `descender` positive.
    ///
    /// Additionally, extents are always supplied in user-space co-ordinates,
    /// due to the one-dimensional nature of most attributes. This means that
    /// any scaling or other transformations need to be applied to the result
    /// manually.
    pub const Extents = struct {
        /// The maximum distance that the font extends above the baseline.
        ascender: Float,

        /// The maximum distance that the font extends below the baseline.
        descender: Float,

        /// The recommended vertical spacing of the text, generally a result of the
        /// absolute value of the ascender, descender, and line spacing attributes
        /// of the font.
        ///
        /// A number of fonts will have zero line gaps. For those that do, the gap
        /// can be found by subtracting the absolute value of the ascender and
        /// descender from this value.
        height: Float,
    };

    /// Computes the extents for the font at the specified size in pixels.
    pub fn extents(font: *const Font, size: Float) Extents {
        const scale: Float = size / @as(Float, @floatFromInt(font.meta.units_per_em));
        const ascender: Float = @as(Float, @floatFromInt(font.meta.vertical_metrics.ascender)) * -scale;
        const descender: Float = @as(Float, @floatFromInt(font.meta.vertical_metrics.descender)) * -scale;
        const line_gap: Float = @as(Float, @floatFromInt(font.meta.vertical_metrics.line_gap)) * scale;
        // NOTE: As per the OpenType spec, the TrueType metric fields
        // possibly have negative line gap values in some legacy platforms,
        // and are treated as zero when they are encountered.
        const height = @abs(ascender) + @abs(descender) + @max(0, line_gap);
        return .{
            .ascender = ascender,
            .descender = descender,
            .height = height,
        };
    }

    /// The typographic measurements a face records beyond its outlines, in font
    /// units, for whoever positions decorations and shifted text: SVG's
    /// `text-decoration` and `baseline-shift`, CSS's `vertical-align`.
    ///
    /// Every field is null where the face does not say. Most live in two optional
    /// tables -- `OS/2` and `post` -- that plenty of fonts omit or truncate, and a
    /// sensible default for each depends on what is being drawn, so that choice
    /// is left to the caller rather than made here.
    pub const Metrics = struct {
        /// `hhea.ascender`: how far the face reaches above the baseline.
        ///
        /// The three `hhea` figures are here beside `Font.extents`, which
        /// uses the `OS/2` table's typographic ascender, descender and line
        /// gap instead when a face sets `USE_TYPO_METRICS` in
        /// `OS/2.fsSelection`. Those are a different set of numbers in many
        /// faces.
        hhea_ascender: ?i16 = null,
        /// `hhea.descender`: how far the face reaches below the baseline,
        /// negative for below it.
        hhea_descender: ?i16 = null,
        /// `hhea.lineGap`.
        hhea_line_gap: ?i16 = null,
        /// `post.underlinePosition`: the top of the underline relative to the
        /// baseline, negative for below it.
        underline_position: ?i16 = null,
        /// `post.underlineThickness`.
        underline_thickness: ?i16 = null,
        /// `OS/2.yStrikeoutPosition`: the top of the strikeout stroke above the
        /// baseline.
        strikeout_position: ?i16 = null,
        /// `OS/2.yStrikeoutSize`: its thickness.
        strikeout_size: ?i16 = null,
        /// `OS/2.ySubscriptYOffset`: how far a subscript is dropped, positive
        /// downward.
        subscript_y_offset: ?i16 = null,
        /// `OS/2.ySuperscriptYOffset`: how far a superscript is raised, positive
        /// upward.
        superscript_y_offset: ?i16 = null,
        /// `OS/2.sxHeight`, from version 2 of the table: the height of a
        /// lowercase x.
        x_height: ?i16 = null,
    };

    /// Reads the face's `Metrics` out of its `hhea`, `OS/2` and `post` tables.
    ///
    /// Looked up on demand rather than when the font is loaded, and without
    /// checking `post` against its checksum, so that a face with a damaged
    /// `post` still loads and merely has fewer metrics. Every read is
    /// bounds-checked against the buffer and the table's recorded length; a
    /// field past the end of either is null.
    pub fn metrics(self: Font) Metrics {
        const buf = self.file.buffer;
        var result: Metrics = .{};
        if (tableSlice(buf, self.offset, "hhea")) |hhea| {
            result.hhea_ascender = beInt(i16, hhea, 4);
            result.hhea_descender = beInt(i16, hhea, 6);
            result.hhea_line_gap = beInt(i16, hhea, 8);
        }
        if (tableSlice(buf, self.offset, "OS/2")) |os2| {
            const version = beInt(u16, os2, 0) orelse 0;
            result.subscript_y_offset = beInt(i16, os2, 16);
            result.superscript_y_offset = beInt(i16, os2, 24);
            result.strikeout_size = beInt(i16, os2, 26);
            result.strikeout_position = beInt(i16, os2, 28);
            if (version >= 2) result.x_height = beInt(i16, os2, 86);
        }
        if (tableSlice(buf, self.offset, "post")) |post| {
            result.underline_position = beInt(i16, post, 8);
            result.underline_thickness = beInt(i16, post, 10);
        }
        return result;
    }

    /// The bytes of the table tagged `tag` in the table directory at `start`,
    /// cut to the length the directory records and to the buffer; null where
    /// there is no such table. Table offsets are from the start of the file,
    /// even for a font in a collection.
    fn tableSlice(buf: []const u8, start: usize, tag: *const [4]u8) ?[]const u8 {
        const num_tables = beInt(u16, buf, start + 4) orelse return null;
        for (0..num_tables) |i| {
            const entry = start + 12 + i * 16;
            if (entry > buf.len or buf.len - entry < 16) return null;
            if (!std.mem.eql(u8, buf[entry..][0..4], tag)) continue;
            const offset = beInt(u32, buf, entry + 8) orelse return null;
            const len = beInt(u32, buf, entry + 12) orelse return null;
            if (offset > buf.len) return null;
            return buf[offset..][0..@min(len, buf.len - offset)];
        }
        return null;
    }

    /// A big-endian integer at `at` in `bytes`, or null past the end.
    fn beInt(comptime T: type, bytes: []const u8, at: usize) ?T {
        const n = @sizeOf(T);
        if (at > bytes.len or bytes.len - at < n) return null;
        return std.mem.readInt(T, bytes[at..][0..n], .big);
    }

    /// The length of a whole version 0 "OS/2" table, which ends with the
    /// sTypo* and usWin* vertical metrics.
    const os2_version_0_len = 78;

    /// Represents the table directory via offsets.
    const Directory = struct {
        cmap: u32,
        glyf: u32,
        head: u32,
        hhea: u32,
        hmtx: u32,
        loca: u32,

        // Kerning tables (optional)
        kern: u32,
        GPOS: u32,

        // OS/2 table (optional). Also zero when the table is too short to
        // hold the vertical metrics that are read from it.
        @"OS/2": u32,

        /// Errors associated while loading the font table directory.
        const InitError = error{
            /// A checksum failure happened in the font file (e.g., when validating a
            /// table).
            ChecksumMismatch,

            /// A required table is missing in the font's directory.
            MissingRequiredTable,
        } || ReaderError;

        fn init(file: *std.Io.Reader) InitError!Directory {
            var result: Directory = result: {
                var r: Directory = undefined;
                inline for (@typeInfo(Directory).@"struct".field_names) |f_name| {
                    @field(r, f_name) = 0;
                }

                break :result r;
            };

            // Directory offsets are taken from the font start index
            const font_start_offset = file.seek;
            const table_num_offset = 4;
            const table_dir_offset = 12;
            const table_dir_entry_len = 16;

            try readerSeek(file, font_start_offset + table_num_offset);
            const num_tables = try readerInt(file, u16, .big);

            try readerSeek(file, table_dir_offset);

            for (0..num_tables) |dir_idx| {
                try readerSeek(file, dir_idx * table_dir_entry_len + font_start_offset + table_dir_offset);
                var entry_tag: [4]u8 = undefined;
                try file.readSliceAll(&entry_tag);
                inline for (@typeInfo(Directory).@"struct".field_names) |f_name| {
                    if (std.mem.eql(u8, &entry_tag, f_name)) {
                        const checksum: u32 = try readerInt(file, u32, .big);
                        const offset: u32 = try readerInt(file, u32, .big);
                        const len: u32 = try readerInt(file, u32, .big);

                        // Validate the checksum of the table. This is a simple
                        // addition of the u32 (padded) words in the table,
                        // discarding overflow.
                        // Note that due to the way the "head" table is written
                        // (which includes a checksum adjustment written after the
                        // directory is written), we need to assume a
                        // checksumAdjustment value of zero when calculating for
                        // the "head" table.
                        var actual_checksum: u32 = 0;
                        try readerSeek(file, offset); // Table offsets are always absolute
                        const is_head = std.mem.eql(u8, f_name, "head");
                        for (0..((len + 3) / 4)) |j| {
                            if (is_head and j == 2)
                                _ = try readerInt(file, u32, .big)
                            else
                                actual_checksum, _ = @addWithOverflow(
                                    actual_checksum,
                                    try readerInt(file, u32, .big),
                                );
                        }

                        if (checksum != actual_checksum) {
                            return error.ChecksumMismatch;
                        }

                        // A version 0 OS/2 table as Apple documents it
                        // ends before sTypoAscender, at 68 bytes. Treat one
                        // that short as absent, so that vertical metrics come
                        // from hhea rather than being read out of whatever
                        // follows the table.
                        const min_len: u32 = comptime if (std.mem.eql(u8, f_name, "OS/2"))
                            os2_version_0_len
                        else
                            0;
                        const usable = len >= min_len;

                        if (usable) @field(result, f_name) = offset;
                    }
                }
            }

            inline for (@typeInfo(Directory).@"struct".field_names) |f_name| {
                comptime {
                    if (std.mem.eql(u8, f_name, "kern") or
                        std.mem.eql(u8, f_name, "GPOS") or
                        std.mem.eql(u8, f_name, "OS/2"))
                    {
                        continue;
                    }
                }

                if (@field(result, f_name) == 0) {
                    return error.MissingRequiredTable;
                }
            }

            return result;
        }
    };

    /// Represents various metadata about the font that can be looked up ahead of
    /// time.
    const Meta = struct {
        const CmapSubtable = union(enum) {
            bmp: u32,
            full: u32,
        };

        const IndexToLocFormat = enum(u16) {
            short, // u16
            long, // u32
        };

        /// Defines the vertical spacing for glyphs in the font. Note that this
        /// is different from an individual glyph's metrics and is generally
        /// used to define vertical spacing, not bounding box details. However,
        /// using this to define vertical extrema on a bounding box will give
        /// you a fast an accurate way of guaranteeing that no text is likely
        /// to lie outside of it.
        const VerticalMetrics = struct {
            ascender: i16,
            descender: i16,
            line_gap: i16,
        };

        /// The type of the suitable cmap subtable that we found. We prefer the
        /// availability of a full repertoire table. Note that if the BMP is only
        /// supported, character ranges over U+FFFF will be unsupported and will be
        /// written as character 0 (unsupported block).
        cmap_subtable_offset: CmapSubtable,

        /// Denotes that the first phantom point (the left-side bearing point) is
        /// at x=0, found in the flags of the "head" table. When this is the case,
        /// xMin == lsb and we don't perform any more offsetting.
        lsb_is_at_x_zero: bool,

        /// The width of entries in the "loca" table.
        index_to_loc_format: IndexToLocFormat,

        /// The advanceWidthMax from the "hhea" table.
        advance_width_max: u16,

        /// The numberOfHMetrics from the "hhea" table,
        number_of_hmetrics: u16,

        /// The unitsPerEm value from the "head" table.
        units_per_em: u16,

        /// The font's vertical spacing.
        vertical_metrics: VerticalMetrics,

        /// Errors associated with loading font file metadata.
        const InitError = error{
            /// No suitable cmap subtable could be found to load glyphs from.
            ///
            /// The "cmap" table must have one of the following subtables to work:
            ///
            /// * Unicode encoding (platform type 0): BMP (encoding type 3) or full
            /// (encoding type 4), or:
            ///
            /// * Windows encoding (platform type 3): BMP (encoding type 1) or full
            /// (encoding type 10).
            ///
            /// All other types are currently not supported by the library.
            NoSuitableCmapSubtable,

            /// The indexToLocFormat entry in the "head" table is an unsupported
            /// value (neither 0 or 1). This likely means that the font is
            /// corrupted.
            InvalidIndexToLocFormat,
        } || ReaderError;

        fn init(file: *std.Io.Reader, dir: Directory) InitError!Meta {
            const cmap_subtable_offset: CmapSubtable = cmap_subtable_offset: {
                // We don't really do a lot of hard work here to look for the table; we
                // just look for either Windows or Unicode platform with the appropriate
                // encoding, which will then either give us a type 4 or type 12 subtable,
                // which will be the kind that we return. We return the first match.
                var bmp_offset: u32 = 0;
                var full_offset: u32 = 0;

                const table_num_offset = dir.cmap + 2;

                const encoding_platform_unicode = 0;
                const encoding_platform_windows = 3;

                const unicode_encoding_bmp = 3;
                const unicode_encoding_full = 4;

                const windows_encoding_bmp = 1;
                const windows_encoding_full = 10;

                try readerSeek(file, table_num_offset);
                const num_tables = try readerInt(file, u16, .big);

                for (0..num_tables) |_| {
                    const platform_id = try readerInt(file, u16, .big);
                    const encoding_id = try readerInt(file, u16, .big);
                    const subtable_offset = try readerInt(file, u32, .big) + dir.cmap;

                    if (platform_id == encoding_platform_unicode) {
                        switch (encoding_id) {
                            unicode_encoding_bmp => bmp_offset = subtable_offset,
                            // Unicode full repertoire and many-to-one (format 13).
                            unicode_encoding_full, 6 => full_offset = subtable_offset,
                            else => continue,
                        }
                    }

                    if (platform_id == encoding_platform_windows) {
                        switch (encoding_id) {
                            windows_encoding_bmp => bmp_offset = subtable_offset,
                            windows_encoding_full => full_offset = subtable_offset,
                            else => continue,
                        }
                    }
                }

                break :cmap_subtable_offset if (full_offset != 0)
                    .{ .full = full_offset }
                else if (bmp_offset != 0)
                    .{ .bmp = bmp_offset }
                else
                    return error.NoSuitableCmapSubtable;
            };

            const head_flags = dir.head + 14;
            const units_per_em_offset = dir.head + 18;
            const index_to_loc_format_offset = dir.head + 50;
            try readerSeek(file, head_flags);
            const lsb_is_at_x_zero: bool = @bitCast(@as(
                u1,
                @intCast(try readerInt(file, u16, .big) & 2 >> 1),
            ));
            try readerSeek(file, index_to_loc_format_offset);
            const index_to_loc_format = try readerInt(file, u16, .big);
            try readerSeek(file, units_per_em_offset);
            const units_per_em = try readerInt(file, u16, .big);

            const advance_width_max_offset = dir.hhea + 10;
            const number_of_hmetrics_offset = dir.hhea + 34;
            try readerSeek(file, advance_width_max_offset);
            const advance_width_max = try readerInt(file, u16, .big);
            try readerSeek(file, number_of_hmetrics_offset);
            const number_of_hmetrics = try readerInt(file, u16, .big);

            // Determine vertical spacing the way FreeType does (and
            // HarfBuzz, ttf-parser and skrifa after it):
            //
            // 1. If the OS/2 table exists and sets USE_TYPO_METRICS (bit 7
            //    of fsSelection), use its sTypo* metrics.
            // 2. Otherwise, use the hhea metrics.
            // 3. If those are zero and the OS/2 table exists, use its sTypo*
            //    metrics if they are non-zero, and its usWin* metrics if not.
            const fs_selection_use_typo_metrics = 1 << 7;
            const use_typo_metrics = if (dir.@"OS/2" != 0) use_typo: {
                try readerSeek(file, dir.@"OS/2" + 62);
                const fs_selection = try readerInt(file, u16, .big);
                break :use_typo fs_selection & fs_selection_use_typo_metrics != 0;
            } else false;

            try readerSeek(file, if (use_typo_metrics) dir.@"OS/2" + 68 else dir.hhea + 4);
            var vertical_spacing: VerticalMetrics = .{
                .ascender = try readerInt(file, i16, .big),
                .descender = try readerInt(file, i16, .big),
                .line_gap = try readerInt(file, i16, .big),
            };

            if (!use_typo_metrics and dir.@"OS/2" != 0 and
                vertical_spacing.ascender == 0 and vertical_spacing.descender == 0)
            {
                try readerSeek(file, dir.@"OS/2" + 68);
                const typo: VerticalMetrics = .{
                    .ascender = try readerInt(file, i16, .big),
                    .descender = try readerInt(file, i16, .big),
                    .line_gap = try readerInt(file, i16, .big),
                };
                // usWinAscent and usWinDescent follow, both unsigned, with
                // usWinDescent measured downwards.
                const win_ascent = try readerInt(file, u16, .big);
                const win_descent = try readerInt(file, u16, .big);
                vertical_spacing = if (typo.ascender != 0 or typo.descender != 0) typo else .{
                    .ascender = @intCast(@min(win_ascent, std.math.maxInt(i16))),
                    .descender = -@as(i16, @intCast(@min(win_descent, std.math.maxInt(i16)))),
                    .line_gap = 0,
                };
            }

            return .{
                .cmap_subtable_offset = cmap_subtable_offset,
                .lsb_is_at_x_zero = lsb_is_at_x_zero,
                .index_to_loc_format = switch (index_to_loc_format) {
                    0 => .short,
                    1 => .long,
                    else => return error.InvalidIndexToLocFormat,
                },
                .advance_width_max = advance_width_max,
                .number_of_hmetrics = number_of_hmetrics,
                .units_per_em = units_per_em,
                .vertical_metrics = vertical_spacing,
            };
        }
    };
};

test "Font.loadBufferOffset" {
    const actual: Font = try .loadBufferOffset(TestSingleFont.data, 0);
    try std.testing.expectEqualDeep(TestSingleFont.expected.directory, actual.dir);
    try std.testing.expectEqualDeep(TestSingleFont.expected.meta, actual.meta);
}

test "File.loadFile, loadBuffer, loadFontIndex e2e (single font)" {
    // NOTE: This test assumes cwd is the project root. This will possibly fail
    // if running outside of it, and is done for simplicity's sake - I don't
    // want to have to ship any sort of cwd info or what not down here from
    // build.zig just for testing purposes. Just run this using "zig build
    // test". :P
    var file: File = try .loadFile(std.testing.io, std.testing.allocator, TestSingleFont.filename);
    defer file.deinit(std.testing.allocator);
    const actual: Font = try file.loadFontIndex(0);
    try std.testing.expectEqualDeep(TestSingleFont.expected.directory, actual.dir);
    try std.testing.expectEqualDeep(TestSingleFont.expected.meta, actual.meta);
}

test "File.loadBuffer, loadFontIndex e2e (font collection)" {
    var file: File = try .loadBuffer(TestFontCollection.data);
    const actual_regular: Font = try file.loadFontIndex(0);
    try std.testing.expectEqualDeep(TestFontCollection.expected_regular.directory, actual_regular.dir);
    try std.testing.expectEqualDeep(TestFontCollection.expected_regular.meta, actual_regular.meta);
    const actual_bold: Font = try file.loadFontIndex(1);
    try std.testing.expectEqualDeep(TestFontCollection.expected_bold.directory, actual_bold.dir);
    try std.testing.expectEqualDeep(TestFontCollection.expected_bold.meta, actual_bold.meta);
}

test "File.loadFontIndex, out of range error cases" {
    {
        const file: File = try .loadBuffer(TestSingleFont.data);
        try std.testing.expectError(error.IndexOutOfRange, file.loadFontIndex(1));
    }
    {
        const file: File = try .loadBuffer(TestFontCollection.data);
        try std.testing.expectError(error.IndexOutOfRange, file.loadFontIndex(2));
    }
}

test "File.detectFileType, invalid format" {
    var invalid_file: std.Io.Reader = .fixed("NFNT"); // aka Not A Font ;)
    try std.testing.expectError(error.InvalidFormat, File.detectFileType(&invalid_file));
}

test "a face's decoration and shift metrics come from OS/2 and post" {
    const font: Font = try .loadBufferOffset(TestSingleFont.data, 0);
    const m = font.metrics();
    // Inter records every one of them; what matters here is that each came
    // from where it should and is the right sign.
    try std.testing.expect(m.underline_position.? < 0);
    try std.testing.expect(m.underline_thickness.? > 0);
    try std.testing.expect(m.strikeout_position.? > 0);
    try std.testing.expect(m.strikeout_size.? > 0);
    try std.testing.expect(m.subscript_y_offset.? > 0);
    try std.testing.expect(m.superscript_y_offset.? > 0);
    try std.testing.expect(m.x_height.? > 0 and m.x_height.? < font.meta.vertical_metrics.ascender);
}

test "each font in a collection has its own decoration metrics" {
    // The two faces share an OS/2 layout but not a weight, and the bold one's
    // strokes are heavier: which one was read says whose table directory the
    // lookup started from.
    const file: File = try .loadBuffer(TestFontCollection.data);
    const regular = (try file.loadFontIndex(0)).metrics();
    const bold = (try file.loadFontIndex(1)).metrics();
    try std.testing.expectEqual(@as(?i16, 140), regular.underline_thickness);
    try std.testing.expectEqual(@as(?i16, 140), regular.strikeout_size);
    try std.testing.expectEqual(@as(?i16, 190), bold.underline_thickness);
    try std.testing.expectEqual(@as(?i16, 190), bold.strikeout_size);
    try std.testing.expectEqual(@as(?i16, -348), regular.underline_position);
    try std.testing.expectEqual(@as(?i16, -323), bold.underline_position);
    try std.testing.expectEqual(@as(?i16, 1118), bold.x_height);
}

test "metrics past the end of a truncated table are null, not read" {
    var bytes = TestSingleFont.data.*;
    const font: Font = try .loadBufferOffset(&bytes, 0);
    const whole = font.metrics();
    // Shorten OS/2 in the directory to twenty bytes: the offsets past it are
    // gone, the one inside it stays.
    const num_tables = std.mem.readInt(u16, bytes[4..6], .big);
    for (0..num_tables) |i| {
        const entry = 12 + i * 16;
        if (std.mem.eql(u8, bytes[entry..][0..4], "OS/2")) std.mem.writeInt(u32, bytes[entry + 12 ..][0..4], 20, .big);
    }
    // Read through the font already loaded, which shares the buffer: loading
    // it afresh would check OS/2 against its checksum and refuse the face.
    const cut = font.metrics();
    try std.testing.expectEqual(whole.subscript_y_offset, cut.subscript_y_offset);
    try std.testing.expectEqual(@as(?i16, null), cut.superscript_y_offset);
    try std.testing.expectEqual(@as(?i16, null), cut.x_height);
    try std.testing.expectEqual(whole.underline_position, cut.underline_position);
    // And a buffer that is nothing but a header has none at all.
    try std.testing.expectEqual(Font.Metrics{}, tableless: {
        var tiny = [_]u8{ 0, 1, 0, 0, 0, 0 };
        break :tableless (Font{ .file = std.Io.Reader.fixed(&tiny), .dir = undefined, .meta = undefined }).metrics();
    });
}

/// Rewrites the directory entry for `tag` in the single font in `bytes` so
/// that it records `len` and the checksum of the table as it now stands,
/// returning the table's offset.
fn testResealTable(bytes: []u8, tag: *const [4]u8, len: ?u32) usize {
    const num_tables = std.mem.readInt(u16, bytes[4..6], .big);
    for (0..num_tables) |i| {
        const entry = 12 + i * 16;
        if (!std.mem.eql(u8, bytes[entry..][0..4], tag)) continue;
        const offset = std.mem.readInt(u32, bytes[entry + 8 ..][0..4], .big);
        if (len) |l| std.mem.writeInt(u32, bytes[entry + 12 ..][0..4], l, .big);
        const table_len = std.mem.readInt(u32, bytes[entry + 12 ..][0..4], .big);
        var checksum: u32 = 0;
        for (0..(table_len + 3) / 4) |j| {
            checksum +%= std.mem.readInt(u32, bytes[offset + j * 4 ..][0..4], .big);
        }
        std.mem.writeInt(u32, bytes[entry + 4 ..][0..4], checksum, .big);
        return offset;
    }
    unreachable;
}

/// Writes `values` as consecutive big-endian 16 bit integers at `at` in the
/// table tagged `tag`, and reseals the table.
fn testPatchTable(bytes: []u8, tag: *const [4]u8, at: usize, values: []const i16) void {
    const table = testResealTable(bytes, tag, null);
    for (values, 0..) |v, i| std.mem.writeInt(i16, bytes[table + at + i * 2 ..][0..2], v, .big);
    _ = testResealTable(bytes, tag, null);
}

/// The vertical metrics of the test font once `patches` have been applied.
fn testVerticalMetrics(patches: []const struct { *const [4]u8, usize, []const i16 }) !Font.Meta.VerticalMetrics {
    var bytes = TestSingleFont.data.*;
    for (patches) |p| testPatchTable(&bytes, p[0], p[1], p[2]);
    const font: Font = try .loadBufferOffset(&bytes, 0);
    return font.meta.vertical_metrics;
}

test "vertical metrics come from OS/2 only when USE_TYPO_METRICS is set" {
    // Inter records the same ascender and descender in both tables and sets
    // USE_TYPO_METRICS (fsSelection is 0x00c0), so give each table a set of
    // its own to tell which one a figure came from.
    const hhea = .{ "hhea", 4, &.{ 1900, -400, 100 } };
    const typo = .{ "OS/2", 68, &.{ 1800, -300, 50 } };
    const win = .{ "OS/2", 74, &.{ 2100, 600 } };
    const bit_clear = .{ "OS/2", 62, &.{0x0040} };
    const VM = Font.Meta.VerticalMetrics;

    try std.testing.expectEqual(
        VM{ .ascender = 1800, .descender = -300, .line_gap = 50 },
        try testVerticalMetrics(&.{ hhea, typo, win }),
    );
    try std.testing.expectEqual(
        VM{ .ascender = 1900, .descender = -400, .line_gap = 100 },
        try testVerticalMetrics(&.{ hhea, typo, win, bit_clear }),
    );
    // With nothing in hhea, the typographic set is used after all...
    const hhea_zero = .{ "hhea", 4, &.{ 0, 0, 100 } };
    try std.testing.expectEqual(
        VM{ .ascender = 1800, .descender = -300, .line_gap = 50 },
        try testVerticalMetrics(&.{ hhea_zero, typo, win, bit_clear }),
    );
    // ...and with nothing there either, the Windows clipping pair.
    const typo_zero = .{ "OS/2", 68, &.{ 0, 0, 50 } };
    try std.testing.expectEqual(
        VM{ .ascender = 2100, .descender = -600, .line_gap = 0 },
        try testVerticalMetrics(&.{ hhea_zero, typo_zero, win, bit_clear }),
    );
}

test "hhea vertical metrics are offered beside the ones extents uses" {
    var bytes = TestSingleFont.data.*;
    testPatchTable(&bytes, "hhea", 4, &.{ 1900, -400, 100 });

    const font: Font = try .loadBufferOffset(&bytes, 0);
    try std.testing.expectEqual(
        Font.Meta.VerticalMetrics{ .ascender = 1984, .descender = -494, .line_gap = 0 },
        font.meta.vertical_metrics,
    );
    const m = font.metrics();
    try std.testing.expectEqual(@as(?i16, 1900), m.hhea_ascender);
    try std.testing.expectEqual(@as(?i16, -400), m.hhea_descender);
    try std.testing.expectEqual(@as(?i16, 100), m.hhea_line_gap);
}

test "an OS/2 table too short for vertical metrics is not read for them" {
    var bytes = TestSingleFont.data.*;
    testPatchTable(&bytes, "hhea", 4, &.{ 1900, -400, 100 });
    // The 68 byte table of Apple's version 0, which stops short of
    // sTypoAscender.
    _ = testResealTable(&bytes, "OS/2", 68);

    const font: Font = try .loadBufferOffset(&bytes, 0);
    try std.testing.expectEqual(@as(u32, 0), font.dir.@"OS/2");
    try std.testing.expectEqual(
        Font.Meta.VerticalMetrics{ .ascender = 1900, .descender = -400, .line_gap = 100 },
        font.meta.vertical_metrics,
    );
    // The fields the shortened table does still hold are read as before.
    try std.testing.expect(font.metrics().strikeout_position.? > 0);
}

const TestExpectedFontTableMeta = struct {
    directory: Font.Directory,
    meta: Font.Meta,
};

const TestSingleFont = struct {
    const path = "internal/test-fonts/Inter-Regular.subset.ttf";
    const filename = "src/" ++ path;
    const data = @embedFile(path);
    const expected: TestExpectedFontTableMeta = .{
        .directory = .{
            .cmap = 18720,
            .glyf = 236,
            .head = 17364,
            .hhea = 18588,
            .hmtx = 17420,
            .loca = 16776,
            .kern = 0,
            .GPOS = 19724,
            .@"OS/2" = 18624,
        },
        .meta = .{
            .cmap_subtable_offset = .{ .bmp = 18740 },
            .lsb_is_at_x_zero = true,
            .index_to_loc_format = .short,
            .advance_width_max = 5492,
            .number_of_hmetrics = 292,
            .units_per_em = 2048,
            .vertical_metrics = .{ .ascender = 1984, .descender = -494, .line_gap = 0 },
        },
    };
};

const TestFontCollection = struct {
    const data = @embedFile("internal/test-fonts/Inter-Regular-Bold.subset.ttc");
    const expected_regular: TestExpectedFontTableMeta = .{
        .directory = .{
            .cmap = 8504,
            .glyf = 304,
            .head = 8084,
            .hhea = 8372,
            .hmtx = 8140,
            .loca = 7964,
            .kern = 0,
            .GPOS = 13112,
            .@"OS/2" = 8408,
        },
        .meta = .{
            .cmap_subtable_offset = .{ .bmp = 8524 },
            .lsb_is_at_x_zero = true,
            .index_to_loc_format = .short,
            .advance_width_max = 2018,
            .number_of_hmetrics = 58,
            .units_per_em = 2048,
            .vertical_metrics = .{ .ascender = 1984, .descender = -494, .line_gap = 0 },
        },
    };
    const expected_bold: TestExpectedFontTableMeta = .{
        .directory = .{
            .cmap = 8504,
            .glyf = 15744,
            .head = 23580,
            .hhea = 23868,
            .hmtx = 23636,
            .loca = 23460,
            .kern = 0,
            .GPOS = 24644,
            .@"OS/2" = 23904,
        },
        .meta = .{
            .cmap_subtable_offset = .{ .bmp = 8524 },
            .lsb_is_at_x_zero = true,
            .index_to_loc_format = .short,
            .advance_width_max = 2125,
            .number_of_hmetrics = 58,
            .units_per_em = 2048,
            .vertical_metrics = .{ .ascender = 1984, .descender = -494, .line_gap = 0 },
        },
    };
};
