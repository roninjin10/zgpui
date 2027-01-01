//! Asset providers and decoded images. Zig rewrite under Apache-2.0 of
//! crates/gpui/src/assets.rs in zed-industries/gpui at
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Constructors that move storage do so on success only. Treat owning values
//! as moved unless explicitly cloned. A RenderImage handle shares immutable
//! frames and an atlas lifetime with its clones. Finish configuring the scale
//! and optional parsed SVG before publishing the image.
//!
//! Asset sources, decoders and parsed SVGs may be used from different threads.
//! Their implementations must support concurrent reads. Allocators must live
//! through final release and be usable on the threads which release handles.

const std = @import("std");
const arc = @import("arc_cow.zig");
const atlas = @import("atlas.zig");
const color = @import("color.zig");
const geometry = @import("geometry.zig");
const encoded = @import("image_format.zig");
const SharedString = @import("shared_string.zig").SharedString;
const Allocator = std.mem.Allocator;
const Duration = std.Io.Duration;
const Writer = std.Io.Writer;
const DeviceSize = geometry.Size(geometry.DevicePixels);
const testing = std.testing;

pub const Image = encoded.Image;
pub const ImageFormat = encoded.ImageFormat;
pub const ImageId = atlas.ImageId;
pub const RenderImageParams = atlas.RenderImageParams;

/// Binary asset contents. A borrowed result must have static lifetime.
pub const AssetBytes = arc.ArcCow([]const u8);
/// Names in provider order. Borrow static names or own a slice of shared strings.
/// Call deinit on the result of list, including empty results.
pub const AssetList = arc.ArcCow([]const SharedString);

// A borrowed implementation or an owned, type-erased shared implementation.
// Keep the destructor with the allocation so all three interfaces can share
// the same ownership protocol without knowledge of the concrete type.
const Context = struct {
    ptr: *const anyopaque,
    owner: ?*Owner = null,

    const Owner = struct {
        refs: std.atomic.Value(usize) = .init(1),
        allocator: Allocator,
        destroy: *const fn (*Owner) void,
    };

    fn initOwned(allocator: Allocator, value: anytype) Allocator.Error!Context {
        const Box = struct {
            owner: Owner,
            value: @TypeOf(value),

            fn destroy(owner: *Owner) void {
                const box: *@This() = @alignCast(@fieldParentPtr("owner", owner));
                arc.deinitValue(&box.value);
                owner.allocator.destroy(box);
            }
        };
        const box = try allocator.create(Box);
        box.* = .{ .owner = .{ .allocator = allocator, .destroy = Box.destroy }, .value = value };
        return .{ .ptr = &box.value, .owner = &box.owner };
    }

    fn get(self: Context, comptime T: type) *const T {
        return @ptrCast(@alignCast(self.ptr));
    }

    fn clone(self: Context) Context {
        if (self.owner) |owner| {
            if (owner.refs.fetchAdd(1, .monotonic) >= std.math.maxInt(isize))
                @panic("asset provider reference count overflow");
        }
        return self;
    }

    fn deinit(self: Context) void {
        if (self.owner) |owner| {
            if (owner.refs.fetchSub(1, .acq_rel) == 1) owner.destroy(owner);
        }
    }
};

/// A source of application assets. The default value implements the empty
/// source. Paths are UTF-8 and are forwarded verbatim, including separators.
pub const AssetSource = struct {
    context: Context = .{ .ptr = &{} },
    vtable: ?*const VTable = null,

    const VTable = struct {
        load: *const fn (Context, []const u8) anyerror!?AssetBytes,
        list: *const fn (Context, []const u8) anyerror!AssetList,
    };

    pub const empty: AssetSource = .{};

    /// Borrow a provider with load(path) !?AssetBytes and list(path) !AssetList.
    /// It must outlive this interface and every clone.
    pub fn init(provider: anytype) AssetSource {
        return bind(@TypeOf(provider.*), .{ .ptr = provider });
    }

    /// Move a provider into shared storage. Its deinit runs on final release.
    pub fn initOwned(allocator: Allocator, provider: anytype) Allocator.Error!AssetSource {
        return bind(@TypeOf(provider), try Context.initOwned(allocator, provider));
    }

    fn bind(comptime T: type, context: Context) AssetSource {
        const Adapter = struct {
            fn load(ctx: Context, path: []const u8) anyerror!?AssetBytes {
                return ctx.get(T).load(path);
            }

            fn list(ctx: Context, path: []const u8) anyerror!AssetList {
                return ctx.get(T).list(path);
            }

            const table: VTable = .{ .load = @This().load, .list = @This().list };
        };
        return .{ .context = context, .vtable = &Adapter.table };
    }

    pub fn clone(self: AssetSource) AssetSource {
        return .{ .context = self.context.clone(), .vtable = self.vtable };
    }

    pub fn deinit(self: *AssetSource) void {
        self.context.deinit();
        self.* = .empty;
    }

    /// A missing asset returns null. The caller owns a successful result.
    pub fn load(self: AssetSource, path: []const u8) anyerror!?AssetBytes {
        if (!std.unicode.utf8ValidateSlice(path)) return error.InvalidUtf8;
        const table = self.vtable orelse return null;
        return table.load(self.context, path);
    }

    /// List assets at a path, preserving order and provider errors.
    pub fn list(self: AssetSource, path: []const u8) anyerror!AssetList {
        if (!std.unicode.utf8ValidateSlice(path)) return error.InvalidUtf8;
        const table = self.vtable orelse return .fromBorrowed(&.{});
        return table.list(self.context, path);
    }
};

/// The maximum size of either the native decoder output or the BGRA copy.
/// The per-frame bound applies independently to each retained animation frame.
pub const ImageDecodeLimits = struct {
    max_image_bytes: u64 = 512 * 1024 * 1024,
    max_frame_bytes: u64 = 128 * 1024 * 1024,

    pub fn default() ImageDecodeLimits {
        return .{};
    }

    /// Before decoding a still, check both buffers and return the BGRA length.
    pub fn checkImage(self: ImageDecodeLimits, width: u32, height: u32, decoder_bytes: u64) SizeError!usize {
        return checkSize(width, height, decoder_bytes, self.max_image_bytes);
    }

    /// Check the animation canvas and each frame before allocating pixels.
    pub fn checkFrame(self: ImageDecodeLimits, width: u32, height: u32, decoder_bytes: u64) SizeError!usize {
        return checkSize(width, height, decoder_bytes, self.max_frame_bytes);
    }

    pub const SizeError = error{ InvalidImageDimensions, ImageTooLarge };

    fn checkSize(width: u32, height: u32, decoder_bytes: u64, limit: u64) SizeError!usize {
        if (width == 0 or height == 0) return error.InvalidImageDimensions;
        const count = bgraByteCount(width, height) orelse return error.ImageTooLarge;
        if (@max(decoder_bytes, count) > @min(limit, std.math.maxInt(usize)) or width > std.math.maxInt(i32) or
            height > std.math.maxInt(i32)) return error.ImageTooLarge;
        return @intCast(count);
    }

    pub fn format(self: ImageDecodeLimits, writer: *Writer) Writer.Error!void {
        try writer.print("ImageDecodeLimits {{ max_image_bytes: {d}, max_frame_bytes: {d} }}", .{
            self.max_image_bytes, self.max_frame_bytes,
        });
    }
};

/// Type-erased background raster decoder. Implementations carry their own
/// allocator and must check limits before allocating any output buffers.
pub const ImageDecoder = struct {
    context: Context,
    vtable: *const VTable,

    const VTable = struct {
        decode: *const fn (Context, []const u8, ?*const ImageFormat, ImageDecodeLimits) anyerror!?RenderImage,
        formats: ?*const fn (Context) []const ImageFormat,
        extensions: ?*const fn (Context) []const []const u8,
    };

    /// Borrow a decoder until this handle and every clone are released.
    /// Only decode is required. Both capability methods default to empty.
    pub fn init(decoder: anytype) ImageDecoder {
        return bind(@TypeOf(decoder.*), .{ .ptr = decoder });
    }

    /// Move the decoder into shared storage, suitable for background tasks.
    pub fn initOwned(allocator: Allocator, decoder: anytype) Allocator.Error!ImageDecoder {
        return bind(@TypeOf(decoder), try Context.initOwned(allocator, decoder));
    }

    fn bind(comptime T: type, context: Context) ImageDecoder {
        const Adapter = struct {
            fn decode(ctx: Context, bytes: []const u8, format: ?*const ImageFormat, limits: ImageDecodeLimits) anyerror!?RenderImage {
                return ctx.get(T).decode(bytes, format, limits);
            }

            fn formats(ctx: Context) []const ImageFormat {
                return ctx.get(T).formats();
            }

            fn extensions(ctx: Context) []const []const u8 {
                return ctx.get(T).extensions();
            }

            const table: VTable = .{
                .decode = @This().decode,
                .formats = if (@hasDecl(T, "formats")) @This().formats else null,
                .extensions = if (@hasDecl(T, "extensions")) @This().extensions else null,
            };
        };
        return .{ .context = context, .vtable = &Adapter.table };
    }

    pub fn clone(self: ImageDecoder) ImageDecoder {
        return .{ .context = self.context.clone(), .vtable = self.vtable };
    }

    pub fn deinit(self: *ImageDecoder) void {
        self.context.deinit();
        self.* = undefined;
    }

    /// Supply the declared clipboard format, or null to sniff a resource.
    /// A null result permits SVG fallback. Recognized invalid data returns
    /// an error. Each non-null result transfers one owned image handle.
    pub fn decode(self: ImageDecoder, bytes: []const u8, format: ?*const ImageFormat, limits: ImageDecodeLimits) anyerror!?RenderImage {
        return self.vtable.decode(self.context, bytes, format, limits);
    }

    /// Borrow declared formats in preference order for this decoder's lifetime.
    pub fn formats(self: ImageDecoder) []const ImageFormat {
        const get = self.vtable.formats orelse return &.{};
        return get(self.context);
    }

    /// Static raster suffixes without leading dots, excluding SVG.
    pub fn extensions(self: ImageDecoder) []const []const u8 {
        const get = self.vtable.extensions orelse return &.{};
        return get(self.context);
    }
};

/// GPUI without the optional image feature recognizes no raster formats.
/// A caller can still supply an independent ImageDecoder or try SVG.
pub const DefaultImageDecoder = struct {
    pub fn decode(_: DefaultImageDecoder, _: []const u8, _: ?*const ImageFormat, _: ImageDecodeLimits) error{}!?RenderImage {
        return null;
    }

    pub fn formats(_: DefaultImageDecoder) []const ImageFormat {
        return &.{};
    }

    pub fn extensions(_: DefaultImageDecoder) []const []const u8 {
        return &.{};
    }
};

fn bgraByteCount(width: u32, height: u32) ?u64 {
    return std.math.mul(u64, @as(u64, width) * height, 4) catch null;
}

/// Tightly packed, top-to-bottom, straight-alpha BGRA8 pixels.
pub const BgraImage = struct {
    allocator: Allocator,
    dimensions: DeviceSize,
    data: []u8,

    pub const Error = error{ InvalidBgraBuffer, DimensionOutOfRange };

    /// Take ownership of a non-sentinel allocation of exactly four bytes
    /// per pixel. On error the caller retains the unmodified allocation.
    pub fn fromBgra(allocator: Allocator, width: u32, height: u32, bytes: []u8) Error!BgraImage {
        const expected = bgraByteCount(width, height) orelse return error.InvalidBgraBuffer;
        if (expected == 0 or expected != bytes.len) return error.InvalidBgraBuffer;
        const w = std.math.cast(i32, width) orelse return error.DimensionOutOfRange;
        const h = std.math.cast(i32, height) orelse return error.DimensionOutOfRange;
        return .{ .allocator = allocator, .dimensions = atlas.deviceSize(w, h), .data = bytes };
    }

    fn visibleRgba(width: u32, height: u32, data: []u8) ![]u8 {
        const count = try ImageDecodeLimits.checkSize(width, height, 0, std.math.maxInt(usize));
        if (data.len < count) return error.InvalidBgraBuffer;
        return data[0..count];
    }

    fn swapRedBlue(data: []u8) void {
        for (std.mem.bytesAsSlice([4]u8, data)) |*p| std.mem.swap(u8, &p[0], &p[2]);
    }

    /// Take ownership on success and trim any trailing capacity.
    pub fn fromRgba(a: Allocator, width: u32, height: u32, data: []u8) !BgraImage {
        const visible = try visibleRgba(width, height, data);
        var image = try fromBgra(a, width, height, visible);
        if (visible.len != data.len) image.data = try a.realloc(data, visible.len);
        swapRedBlue(image.data);
        return image;
    }

    pub const init = fromBgra;

    /// Convert a transparent render target in place, preserving BGRA order.
    pub fn fromPremultipliedBgra(allocator: Allocator, width: u32, height: u32, bytes: []u8) Error!BgraImage {
        const image = try fromBgra(allocator, width, height, bytes);
        for (std.mem.bytesAsSlice([4]u8, bytes)) |*pixel| color.unpremultiply(pixel);
        return image;
    }

    /// Copy the pixel buffer into a separate allocation.
    pub fn clone(self: *const BgraImage, allocator: Allocator) Allocator.Error!BgraImage {
        return .{
            .allocator = allocator,
            .dimensions = self.dimensions,
            .data = try allocator.dupe(u8, self.data),
        };
    }

    pub fn deinit(self: *BgraImage) void {
        self.allocator.free(self.data);
        self.* = undefined;
    }

    pub fn eql(self: *const BgraImage, other: BgraImage) bool {
        return self.dimensions.eql(other.dimensions) and std.mem.eql(u8, self.data, other.data);
    }

    /// Dimensions in device pixels.
    pub fn size(self: *const BgraImage) DeviceSize {
        return self.dimensions;
    }

    /// Borrow the packed BGRA8 bytes in row-major order.
    pub fn asBytes(self: *const BgraImage) []const u8 {
        return self.data;
    }

    /// Each row-major pixel is [blue, green, red, alpha].
    pub fn pixels(self: *const BgraImage) []const [4]u8 {
        return std.mem.bytesAsSlice([4]u8, self.asBytes());
    }

    /// Consume this image without copying. Free the result using the original
    /// allocator, or transfer it to another owner using that allocator.
    pub fn intoBytes(self: *BgraImage) []u8 {
        const bytes = self.data;
        self.* = undefined;
        return bytes;
    }

    pub fn format(self: *const BgraImage, writer: *Writer) Writer.Error!void {
        try writer.print("BgraImage {{ size: Size {{ {f} }}, pixels: ", .{self.dimensions});
        try arc.writeDebug(writer, self.asBytes());
        try writer.writeAll(" }");
    }
};

/// A full image and the duration it is displayed.
pub const ImageFrame = struct {
    image: BgraImage,
    delay: Duration,

    pub const Error = BgraImage.Error || error{InvalidFrameDuration};

    /// Take ownership of a tightly packed BGRA8 allocation on success.
    pub fn fromBgra(allocator: Allocator, width: u32, height: u32, bytes: []u8, delay: Duration) Error!ImageFrame {
        if (delay.nanoseconds < 0) return error.InvalidFrameDuration;
        return .{ .image = try .fromBgra(allocator, width, height, bytes), .delay = delay };
    }

    pub fn fromRgba(a: Allocator, width: u32, height: u32, data: []u8, delay: Duration) !ImageFrame {
        if (delay.nanoseconds < 0) return error.InvalidFrameDuration;
        return .{ .image = try .fromRgba(a, width, height, data), .delay = delay };
    }

    pub const init = fromBgra;

    pub fn clone(self: *const ImageFrame, allocator: Allocator) Allocator.Error!ImageFrame {
        return .{ .image = try self.image.clone(allocator), .delay = self.delay };
    }

    pub fn deinit(self: *ImageFrame) void {
        self.image.deinit();
        self.* = undefined;
    }

    pub fn size(self: *const ImageFrame) DeviceSize {
        return self.image.size();
    }

    pub fn asBytes(self: *const ImageFrame) []const u8 {
        return self.image.asBytes();
    }

    pub fn format(self: *const ImageFrame, writer: *Writer) Writer.Error!void {
        try writer.print("ImageFrame {{ image: {f}, delay: ", .{self.image});
        // Duration's upstream debug representation keeps every significant
        // nanosecond and selects the largest unit up to seconds.
        const ns = @abs(self.delay.nanoseconds);
        if (self.delay.nanoseconds < 0) try writer.writeByte('-');
        const unit: u32, const suffix: []const u8 = if (ns >= std.time.ns_per_s)
            .{ std.time.ns_per_s, "s" }
        else if (ns >= std.time.ns_per_ms)
            .{ std.time.ns_per_ms, "ms" }
        else if (ns >= std.time.ns_per_us)
            .{ std.time.ns_per_us, "µs" }
        else
            .{ 1, "ns" };
        try writer.print("{d}", .{ns / unit});
        var remainder: u32 = @intCast(ns % unit);
        if (remainder != 0) try writer.writeByte('.');
        var divisor = unit;
        while (remainder != 0) {
            divisor /= 10;
            try writer.writeByte('0' + @as(u8, @intCast(remainder / divisor)));
            remainder %= divisor;
        }
        try writer.print("{s} }}", .{suffix});
    }
};

/// A retained parsed vector document for rerasterization at paint size.
/// The SVG renderer attaches this only to vector-only images. Documents with
/// embedded raster data use the original bitmap throughout their lifetime.
pub const SvgDocument = struct {
    context: Context,
    rasterize_fn: *const fn (Context, DeviceSize) anyerror!atlas.AtlasData,

    /// Move a parsed document exposing rasterizeForPaint(size) !atlas.AtlasData.
    /// The document owns any renderer state needed by future paints.
    pub fn init(allocator: Allocator, parsed: anytype) Allocator.Error!SvgDocument {
        const T = @TypeOf(parsed);
        const Adapter = struct {
            fn rasterize(ctx: Context, requested: DeviceSize) anyerror!atlas.AtlasData {
                return ctx.get(T).rasterizeForPaint(requested);
            }
        };
        return .{ .context = try .initOwned(allocator, parsed), .rasterize_fn = Adapter.rasterize };
    }

    pub fn clone(self: SvgDocument) SvgDocument {
        return .{ .context = self.context.clone(), .rasterize_fn = self.rasterize_fn };
    }

    pub fn deinit(self: *SvgDocument) void {
        self.context.deinit();
        self.* = undefined;
    }

    /// The caller releases the returned raster with AtlasData.deinit.
    pub fn rasterizeForPaint(self: SvgDocument, requested: DeviceSize) anyerror!atlas.AtlasData {
        return self.rasterize_fn(self.context, requested);
    }
};

/// Keep the common one-frame case inline in the shared allocation. Only
/// animations need a separate allocation for the sequence of descriptors.
const FrameData = union(enum) {
    still: ImageFrame,
    animation: struct { allocator: Allocator, frames: []ImageFrame },

    fn items(self: *const FrameData) []const ImageFrame {
        return switch (self.*) {
            .still => |*single| @as(*const [1]ImageFrame, single),
            .animation => |data| data.frames,
        };
    }

    pub fn deinit(self: *FrameData) void {
        switch (self.*) {
            .still => |*single| single.deinit(),
            .animation => |data| {
                for (data.frames) |*item| item.deinit();
                data.allocator.free(data.frames);
            },
        }
    }
};

/// An owned, cheaply shareable cached image. Equality uses only the atlas ID.
/// The lifetime token may outlive the pixel data as a weak atlas reference.
pub const RenderImage = struct {
    lifetime: atlas.ImageLifetime,
    scale_factor: f32 = 1.0,
    svg: ?SvgDocument = null,
    data: ?arc.Arc(FrameData) = null,

    /// Move the individual frames in playback order, leaving ownership of
    /// the outer slice with the caller. Pixel allocations never move. On error
    /// the caller owns every frame and the slice. Empty images are supported.
    pub fn fromFrames(allocator: Allocator, frames: []const ImageFrame) Allocator.Error!RenderImage {
        if (frames.len < 2) return fromFrameData(allocator, if (frames.len == 0) null else .{ .still = frames[0] });
        const owned = try allocator.dupe(ImageFrame, frames);
        errdefer allocator.free(owned);
        return fromFrameData(allocator, .{ .animation = .{ .allocator = allocator, .frames = owned } });
    }

    /// Take an owned straight RGBA8 buffer on success. Delay the channel
    /// swap until the shared frame has been allocated so errors preserve data.
    pub fn fromRgba(a: Allocator, width: u32, height: u32, data: []u8) !RenderImage {
        const visible = try BgraImage.visibleRgba(width, height, data);
        const trim = visible.len != data.len;
        const pixels = if (trim) try a.dupe(u8, visible) else data;
        errdefer if (trim) a.free(pixels);
        const still = try ImageFrame.fromBgra(a, width, height, pixels, .zero);
        const result = try fromFrames(a, &.{still});
        BgraImage.swapRedBlue(pixels);
        if (trim) a.free(data);
        return result;
    }

    pub const init = fromFrames;

    pub const LegacyFrame = LegacyFrameType([]const u8);
    pub const OwnedLegacyFrame = LegacyFrameType([]u8);

    fn LegacyFrameType(comptime Bytes: type) type {
        return struct {
            width: u32,
            height: u32,
            bgra: Bytes,
            delay: Duration = .zero,
        };
    }

    /// Copy borrowed legacy BGRA pixels, skipping empty frames.
    pub fn fromLegacyFrames(a: Allocator, frames: []const LegacyFrame) !RenderImage {
        return importLegacy(a, LegacyFrame, frames);
    }

    /// Move distinct allocations made with a, including skipped frames.
    /// The caller keeps the descriptor slice and, on error, all pixels.
    pub fn fromOwnedLegacyFrames(a: Allocator, frames: []const OwnedLegacyFrame) !RenderImage {
        return importLegacy(a, OwnedLegacyFrame, frames);
    }

    fn importLegacy(a: Allocator, comptime Input: type, frames: []const Input) !RenderImage {
        const owned = Input == OwnedLegacyFrame;
        var count: usize = 0;
        for (frames) |item| {
            if (item.width != 0 and item.height != 0) count += 1;
        }
        var single: [1]ImageFrame = undefined;
        const out = if (count <= 1) single[0..count] else try a.alloc(ImageFrame, count);
        errdefer if (count > 1) a.free(out);
        var initialized: usize = 0;
        errdefer {
            // Until commit only the tight copies belong to us.
            var index: usize = 0;
            for (frames) |item| {
                if (index == initialized) break;
                if (item.width == 0 or item.height == 0) continue;
                if (!owned or out[index].image.data.ptr != item.bgra.ptr) out[index].deinit();
                index += 1;
            }
        }
        for (frames) |item| {
            if (item.width == 0 or item.height == 0) continue;
            const len = try ImageDecodeLimits.checkSize(item.width, item.height, 0, std.math.maxInt(usize));
            if (item.bgra.len < len) return error.InvalidBgraBuffer;
            const copy = !owned or len != item.bgra.len;
            const bytes = if (owned and !copy) item.bgra else try a.dupe(u8, item.bgra[0..len]);
            errdefer if (copy) a.free(bytes);
            out[initialized] = try .fromBgra(a, item.width, item.height, bytes, item.delay);
            initialized += 1;
        }
        const result = if (count <= 1) try fromFrames(a, out) else try fromOwnedFrames(a, out);
        if (owned) {
            for (frames) |item| {
                if (item.width == 0 or item.height == 0 or item.bgra.len != bgraByteCount(item.width, item.height).?) a.free(item.bgra);
            }
        }
        return result;
    }

    /// Also take the outer allocation on success. This lets a decoder hand
    /// off an animation built with ArrayList.toOwnedSlice directly.
    pub fn fromOwnedFrames(allocator: Allocator, frames: []ImageFrame) Allocator.Error!RenderImage {
        if (frames.len < 2) {
            const result = try fromFrames(allocator, frames);
            allocator.free(frames);
            return result;
        }
        return fromFrameData(allocator, .{ .animation = .{ .allocator = allocator, .frames = frames } });
    }

    fn fromFrameData(allocator: Allocator, frames: ?FrameData) Allocator.Error!RenderImage {
        var lifetime = try atlas.ImageLifetime.init(allocator);
        errdefer lifetime.deinit();
        return .{
            .lifetime = lifetime,
            .data = if (frames) |value| try .init(allocator, value) else null,
        };
    }

    /// A transparent still or animation for layout and painting tests.
    pub fn forTest(allocator: Allocator, frame_count: usize, width: u32, height: u32) !RenderImage {
        if (!@import("builtin").is_test) @compileError("forTest is only available in tests");
        const len = try ImageDecodeLimits.checkSize(width, height, 0, std.math.maxInt(u64));
        const frames = try allocator.alloc(ImageFrame, frame_count);
        var initialized: usize = 0;
        errdefer {
            for (frames[0..initialized]) |*item| item.deinit();
            allocator.free(frames);
        }
        for (frames) |*item| {
            const bytes = try allocator.alloc(u8, len);
            errdefer allocator.free(bytes);
            @memset(bytes, 0);
            item.* = try .fromBgra(allocator, width, height, bytes, .zero);
            initialized += 1;
        }
        return fromOwnedFrames(allocator, frames);
    }

    /// Retain all backing storage and the same atlas identity.
    pub fn clone(self: *const RenderImage) RenderImage {
        return .{
            .lifetime = self.lifetime.clone(),
            .scale_factor = self.scale_factor,
            .svg = if (self.svg) |svg| svg.clone() else null,
            .data = if (self.data) |data| data.clone() else null,
        };
    }

    pub fn deinit(self: *RenderImage) void {
        if (self.data) |*data| data.deinit();
        if (self.svg) |*svg| svg.deinit();
        self.lifetime.deinit();
        self.* = undefined;
    }

    /// The atlas lifetime is the single source of this identity.
    pub fn id(self: *const RenderImage) ImageId {
        return self.lifetime.id;
    }

    pub fn eql(self: *const RenderImage, other: RenderImage) bool {
        return self.id() == other.id();
    }

    /// The key used for a particular frame in the platform atlas.
    pub fn params(self: *const RenderImage, frame_index: usize) RenderImageParams {
        return .{ .image_id = self.id(), .frame_index = frame_index };
    }

    fn frameSlice(self: *const RenderImage) []const ImageFrame {
        return if (self.data) |data| data.asRef().items() else &.{};
    }

    fn get(self: *const RenderImage, index: usize) ?*const ImageFrame {
        const items = self.frameSlice();
        return if (index < items.len) &items[index] else null;
    }

    /// Borrow a frame's tightly packed bytes until this handle is released.
    pub fn asBytes(self: *const RenderImage, frame_index: usize) ?[]const u8 {
        const item = self.get(frame_index) orelse return null;
        return item.asBytes();
    }

    /// Missing frames have zero device size.
    pub fn size(self: *const RenderImage, frame_index: usize) DeviceSize {
        const item = self.get(frame_index) orelse return .{};
        return item.size();
    }

    /// Display dimensions after undoing the rasterization scale.
    pub fn renderSize(self: *const RenderImage, frame_index: usize) geometry.Size(geometry.Pixels) {
        const extent = self.size(frame_index);
        return .init(extent.width.toPixels(self.scale_factor), extent.height.toPixels(self.scale_factor));
    }

    /// A missing frame defaults to 100 ms. Actual zero delays are preserved.
    pub fn frameDuration(self: *const RenderImage, frame_index: usize) Duration {
        const item = self.get(frame_index) orelse return .fromMilliseconds(100);
        return item.delay;
    }

    /// Legacy image::Delay, expressed as a fraction of a millisecond.
    pub const Delay = struct {
        numerator: u32,
        denominator: u32,

        pub fn numerDenomMs(self: Delay) struct { u32, u32 } {
            return .{ self.numerator, self.denominator };
        }

        pub fn fromSaturatingDuration(duration: Duration) Delay {
            const max = std.math.maxInt(u32);
            const ns: u96 = @intCast(@max(0, duration.nanoseconds));
            const ms: u64 = @intCast(@min(max, ns / 1_000_000));
            if (ms == max) return .{ .numerator = max, .denominator = 1 };
            // Reserve room in the numerator for the whole milliseconds.
            const limit = (max + 1) / (ms + 1);
            // Track the distances to adjacent fractions, multiplied by
            // their denominators. Jump over runs of mediants on one side
            // of the target (important for delays as small as 1 ns).
            var lo: u64 = 0;
            var ld: u64 = 1;
            var hi: u64 = 1;
            var hd: u64 = 1;
            var below: u64 = @intCast(ns % 1_000_000);
            var above = 1_000_000 - below;
            while (below != 0 and above != 0 and ld + hd <= limit) {
                if (below >= above) {
                    const steps = @min(below / above, (limit - ld) / hd);
                    lo += steps * hi;
                    ld += steps * hd;
                    below -= steps * above;
                } else {
                    const steps = @min(above / below, (limit - hd) / ld);
                    hi += steps * lo;
                    hd += steps * ld;
                    above -= steps * below;
                }
            }
            // The first approximation wins a tie (smaller denominator).
            const lower = below * hd < above * ld or (below * hd == above * ld and ld <= hd);
            const den = if (lower) ld else hd;
            const num = if (lower) lo else hi;
            return .{ .numerator = @intCast(ms * den + num), .denominator = @intCast(den) };
        }
    };

    /// Prefer frameDuration for the original, unrounded duration.
    pub fn delay(self: *const RenderImage, frame_index: usize) Delay {
        return .fromSaturatingDuration(self.frameDuration(frame_index));
    }

    /// Number of frames, including zero for an empty image.
    pub fn frameCount(self: *const RenderImage) usize {
        return self.frameSlice().len;
    }

    /// Borrow a paint adapter. Keep this handle at a stable address through
    /// the call. The atlas retains only a weak reference after painting.
    pub fn atlasSource(self: *const RenderImage) atlas.ImageSource {
        return .init(self);
    }

    /// Ordinary atlas uploads borrow the original frame without copying.
    pub fn frame(self: *const RenderImage, frame_index: usize) error{InvalidFrameIndex}!atlas.AtlasData {
        const item = self.get(frame_index) orelse return error.InvalidFrameIndex;
        return .{ .size = item.size(), .bytes = item.asBytes() };
    }

    pub fn hasSvg(self: *const RenderImage) bool {
        return self.svg != null;
    }

    /// Called by the atlas on a vector cache miss, with the capped paint size.
    pub fn rasterizeForPaint(self: *const RenderImage, requested: DeviceSize) anyerror!atlas.AtlasData {
        const svg = self.svg orelse return error.NoSvg;
        return svg.rasterizeForPaint(requested);
    }

    /// Debug output includes the ID and optional first size, never pixel data.
    pub fn format(self: *const RenderImage, writer: *Writer) Writer.Error!void {
        try writer.print("ImageData {{ id: ImageId({d}), size: ", .{@backingInt(self.id())});
        if (self.get(0)) |first| {
            try writer.print("Some(Size {{ {f} }})", .{first.size()});
        } else try writer.writeAll("None");
        try writer.writeAll(" }");
    }
};

test "transparent readback preserves BGRA order and reuses the buffer" {
    const allocator = testing.allocator;
    const buffer = try allocator.dupe(u8, &.{ 16, 32, 85, 85, 0, 0, 0, 0, 1, 2, 3, 255 });
    var image = try BgraImage.fromPremultipliedBgra(allocator, 3, 1, buffer);
    const pixels = image.pixels();
    const bytes = image.intoBytes();
    defer allocator.free(bytes);
    try testing.expectEqualSlices([4]u8, &.{ .{ 48, 96, 255, 85 }, @splat(0), .{ 1, 2, 3, 255 } }, pixels);
    try testing.expect(bytes.ptr == buffer.ptr);
}

test "only exact nonzero BGRA buffers are consumed and validation precedes conversion" {
    const max = std.math.maxInt(u32);
    const cases = [_]struct { u32, u32, usize }{
        .{ 0, 1, 0 }, .{ 1, 0, 0 },     .{ 0, 0, 0 },             .{ 1, 1, 3 }, .{ 1, 1, 5 },
        .{ 1, 2, 4 }, .{ max, max, 4 }, .{ 1 << 31, 1 << 31, 0 },
    };
    for (cases) |case| {
        const bytes = try testing.allocator.alloc(u8, case[2]);
        defer testing.allocator.free(bytes);
        @memset(bytes, 42);
        try testing.expectError(error.InvalidBgraBuffer, ImageFrame.fromBgra(testing.allocator, case[0], case[1], bytes, .zero));
        try testing.expectError(error.InvalidBgraBuffer, BgraImage.fromPremultipliedBgra(testing.allocator, case[0], case[1], bytes));
        try testing.expect(std.mem.allEqual(u8, bytes, 42));
    }
    const bytes = try testing.allocator.alloc(u8, 4);
    defer testing.allocator.free(bytes);
    try testing.expectError(error.InvalidFrameDuration, ImageFrame.init(testing.allocator, 1, 1, bytes, .fromNanoseconds(-1)));
}

test "empty render image and out-of-range queries are safe" {
    var image = try RenderImage.fromFrames(testing.allocator, &.{});
    defer image.deinit();
    try testing.expectEqual(0, image.frameCount());
    try testing.expect(!image.hasSvg());
    try testing.expectError(error.NoSvg, image.rasterizeForPaint(.{}));
    for ([_]usize{ 0, 1, std.math.maxInt(usize) }) |i| {
        try testing.expectEqual(DeviceSize{}, image.size(i));
        try testing.expect(image.asBytes(i) == null);
        try testing.expectEqual(geometry.Size(geometry.Pixels){}, image.renderSize(i));
        try testing.expectEqual(Duration.fromMilliseconds(100), image.frameDuration(i));
        try testing.expectError(error.InvalidFrameIndex, image.frame(i));
    }
    var buf: [128]u8 = undefined;
    const expected = try std.fmt.bufPrint(&buf, "ImageData {{ id: ImageId({d}), size: None }}", .{@backingInt(image.id())});
    try testing.expectFmt(expected, "{f}", .{image});
}

test "BGRA frames clone deeply and render images share identity and immutable storage" {
    const allocator = testing.allocator;
    const original = try allocator.dupe(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8 });
    var first = try ImageFrame.fromBgra(allocator, 2, 1, original, .fromNanoseconds(7));
    var second = try first.clone(allocator);
    try testing.expect(first.image.eql(second.image));
    try testing.expect(first.asBytes().ptr != second.asBytes().ptr);
    const buffer = second.image.intoBytes();
    second = try .fromBgra(allocator, 1, 2, buffer, .zero);
    try testing.expect(!first.image.eql(second.image));
    try testing.expectFmt("BgraImage { size: Size { 2 px (device) × 1 px (device) }, pixels: [1, 2, 3, 4, 5, 6, 7, 8] }", "{f}", .{first.image});
    var debug: [256]u8 = undefined;
    _ = try std.fmt.bufPrint(&debug, "{f}", .{first});
    var image = try RenderImage.init(allocator, &.{ first, second });
    image.scale_factor = 2;
    var retained = image.clone();
    defer retained.deinit();
    try testing.expect(image.eql(retained));
    try testing.expectEqual(image.params(1), RenderImageParams{ .image_id = image.id(), .frame_index = 1 });
    image.deinit();
    try testing.expectEqual(2, retained.frameCount());
    try testing.expectEqual(atlas.deviceSize(2, 1), retained.size(0));
    try testing.expectEqual(atlas.deviceSize(1, 2), retained.size(1));
    try testing.expectEqual(geometry.size(geometry.px(0.5), geometry.px(1)), retained.renderSize(1));
    try testing.expectEqual(Duration.fromNanoseconds(7), retained.frameDuration(0));
    try testing.expectEqual(Duration.zero, retained.frameDuration(1));
    try testing.expectEqual(Duration.fromMilliseconds(100), retained.frameDuration(2));
    try testing.expectEqual(RenderImage.Delay{ .numerator = 7, .denominator = 1_000_000 }, retained.delay(0));
    try testing.expectEqual(RenderImage.Delay{ .numerator = 0, .denominator = 1 }, retained.delay(1));
    try testing.expectEqual(RenderImage.Delay{ .numerator = 100, .denominator = 1 }, retained.delay(2));
    try testing.expect(retained.asBytes(0).?.ptr == original.ptr);
    try testing.expect(retained.asBytes(1).?.ptr == buffer.ptr);
    const expected = try std.fmt.bufPrint(&debug, "ImageData {{ id: ImageId({d}), size: Some(Size {{ 2 px (device) × 1 px (device) }}) }}", .{@backingInt(retained.id())});
    try testing.expectFmt(expected, "{f}", .{retained});
    var other = try RenderImage.forTest(allocator, 2, 2, 1);
    defer other.deinit();
    try testing.expect(!other.eql(retained));
}

test "still and animation limits bound decoder output and BGRA independently before allocation" {
    const defaults = ImageDecodeLimits.default();
    try testing.expectEqual(536870912, defaults.max_image_bytes);
    try testing.expectEqual(134217728, defaults.max_frame_bytes);
    try testing.expectError(error.ImageTooLarge, defaults.checkImage(12000, 12000, 12000 * 12000));
    try testing.expectError(error.ImageTooLarge, defaults.checkFrame(6000, 6000, 0));
    try testing.expectError(error.InvalidImageDimensions, defaults.checkImage(0, 1, 0));
    try testing.expectError(error.InvalidImageDimensions, defaults.checkFrame(1, 0, 0));
    var limits: ImageDecodeLimits = .{ .max_image_bytes = 2048, .max_frame_bytes = 0 };
    try testing.expectEqual(2048, try limits.checkImage(16, 32, 512));
    limits.max_image_bytes -= 1;
    try testing.expectError(error.ImageTooLarge, limits.checkImage(16, 32, 512));
    limits.max_image_bytes = 32;
    try testing.expectEqual(16, try limits.checkImage(2, 2, 32));
    try testing.expectError(error.ImageTooLarge, limits.checkImage(2, 2, 33));
    try testing.expectError(error.ImageTooLarge, limits.checkFrame(1, 1, 0));
    limits = .{ .max_image_bytes = 0, .max_frame_bytes = 4 };
    for (0..2) |_| try testing.expectEqual(4, try limits.checkFrame(1, 1, 4));
    try testing.expectError(error.ImageTooLarge, limits.checkImage(1, 1, 4));
    try testing.expectError(error.ImageTooLarge, limits.checkFrame(1, 1, 5));
    try testing.expectError(error.ImageTooLarge, limits.checkFrame(1, 2, 4));
    limits = .{ .max_image_bytes = std.math.maxInt(u64), .max_frame_bytes = std.math.maxInt(u64) };
    try testing.expectError(error.ImageTooLarge, limits.checkFrame(std.math.maxInt(u32), std.math.maxInt(u32), 0));
    try testing.expectError(error.ImageTooLarge, limits.checkImage(1 << 31, 1, 0));
    try testing.expectError(error.ImageTooLarge, limits.checkImage(1, 1 << 31, 0));
}

const TestAssets = struct {
    allocator: Allocator,
    drops: *usize,

    pub fn load(self: *const TestAssets, path: []const u8) !?AssetBytes {
        if (std.mem.eql(u8, path, "denied")) return error.AccessDenied;
        if (std.mem.eql(u8, path, "static")) return .fromBorrowed("\x00\xff");
        if (std.mem.eql(u8, path, "icons//✓")) return try AssetBytes.init(self.allocator, "binary\x00data");
        return null;
    }

    pub fn list(self: *const TestAssets, path: []const u8) !AssetList {
        if (!std.mem.eql(u8, path, "icons")) return error.NotADirectory;
        var name = try SharedString.init(self.allocator, "a long shared string for the second icon");
        defer name.deinit();
        return .init(self.allocator, &.{ .newStatic("✓"), name });
    }

    pub fn deinit(self: *TestAssets) void {
        self.drops.* += 1;
    }
};

fn exerciseAssets(allocator: Allocator) !void {
    var drops: usize = 0;
    var source = try AssetSource.initOwned(allocator, TestAssets{ .allocator = allocator, .drops = &drops });
    var other = source.clone();
    source.deinit();
    try testing.expectEqual(0, drops);
    var bytes, var names = blk: {
        defer other.deinit();
        var bytes = (try other.load("icons//✓")).?;
        errdefer bytes.deinit();
        break :blk .{ bytes, try other.list("icons") };
    };
    defer names.deinit();
    defer bytes.deinit();
    try testing.expectEqual(1, drops);
    try testing.expectEqualStrings("binary\x00data", bytes.asRef());
    try testing.expectEqual(2, names.asRef().len);
    try testing.expectEqualStrings("✓", names.asRef()[0].asStr());
    try testing.expectEqualStrings("a long shared string for the second icon", names.asRef()[1].asStr());
}

test "empty, borrowed and shared asset providers preserve binary results, names and errors" {
    const empty = AssetSource.empty;
    try testing.expect(try empty.load("") == null);
    var names = try empty.list("");
    defer names.deinit();
    try testing.expectEqual(0, names.asRef().len);

    var drops: usize = 0;
    const provider: TestAssets = .{ .allocator = testing.failing_allocator, .drops = &drops };
    var borrowed = AssetSource.init(&provider);
    var saved = borrowed.clone();
    borrowed.deinit();
    var bytes = (try saved.load("static")).?;
    defer bytes.deinit();
    try testing.expect(bytes == .borrowed);
    try testing.expectEqualStrings("\x00\xff", bytes.asRef());
    try testing.expect(try saved.load("missing") == null);
    try testing.expectError(error.AccessDenied, saved.load("denied"));
    try testing.expectError(error.NotADirectory, saved.list("missing"));
    try testing.expectError(error.InvalidUtf8, saved.load("\xff"));
    try testing.expectError(error.InvalidUtf8, saved.list("\xc0\x80"));
    saved.deinit();
    try testing.expectEqual(0, drops);
    try testing.checkAllAllocationFailures(testing.allocator, exerciseAssets, .{});
}

const TestDecoder = struct {
    allocator: Allocator,
    accepted: [2]ImageFormat,

    pub fn formats(self: *const TestDecoder) []const ImageFormat {
        return &self.accepted;
    }

    pub fn extensions(_: *const TestDecoder) []const []const u8 {
        return &.{ "custom", "png" };
    }

    pub fn decode(self: *const TestDecoder, bytes: []const u8, declared: ?*const ImageFormat, limits: ImageDecodeLimits) !?RenderImage {
        if (declared) |mime| {
            if (!mime.eql(self.accepted[0])) return null;
        } else if (!std.mem.startsWith(u8, bytes, "custom")) return null;
        if (!std.mem.eql(u8, bytes, "custom")) return error.InvalidRaster;
        const len = try limits.checkImage(1, 1, 4);
        const pixels = try self.allocator.alloc(u8, len);
        errdefer self.allocator.free(pixels);
        @memcpy(pixels, if (declared != null) &[_]u8{ 4, 5, 6, 255 } else &[_]u8{ 1, 2, 3, 255 });
        const item = try ImageFrame.fromBgra(self.allocator, 1, 1, pixels, .zero);
        return try RenderImage.fromFrames(self.allocator, &.{item});
    }
};

const TestRenderer = struct {
    allocator: Allocator,

    pub fn renderSingleFrame(self: *const TestRenderer, bytes: []const u8, scale: f32) !RenderImage {
        if (scale != 1 or !std.mem.eql(u8, bytes, "<svg/>")) return error.InvalidSvg;
        return RenderImage.forTest(self.allocator, 1, 2, 2);
    }
};

fn exerciseDecode(allocator: Allocator) !void {
    var declared = (try ImageFormat.init(allocator, "image/vnd.example.long-custom-format")).?;
    defer declared.deinit();
    var image = try Image.fromBytes(allocator, declared, "custom");
    defer image.deinit();
    var decoder = blk: {
        var provider = TestDecoder{ .allocator = allocator, .accepted = .{ declared.clone(), ImageFormat.PNG } };
        errdefer provider.accepted[0].deinit();
        break :blk try ImageDecoder.initOwned(allocator, provider);
    };
    var retained = decoder.clone();
    defer retained.deinit();
    decoder.deinit();
    try testing.expectEqual(2, retained.formats().len);
    try testing.expect(retained.formats()[0].eql(declared));
    try testing.expect(retained.formats()[1].eql(ImageFormat.PNG));
    try testing.expectEqualStrings("custom", retained.extensions()[0]);
    try testing.expectEqualStrings("png", retained.extensions()[1]);
    try testing.expect(try retained.decode("<svg/>", null, .{}) == null);
    try testing.expect(try retained.decode("custom", &ImageFormat.JPEG, .{}) == null);
    try testing.expectError(error.InvalidRaster, retained.decode("custom?", null, .{}));
    try testing.expectError(error.InvalidRaster, retained.decode("?", &declared, .{}));
    try testing.expectError(error.ImageTooLarge, retained.decode("custom", null, .{ .max_image_bytes = 3 }));

    var detected = (try retained.decode("custom", null, .{ .max_image_bytes = 4, .max_frame_bytes = 0 })).?;
    defer detected.deinit();
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 255 }, detected.asBytes(0).?);
    const renderer = TestRenderer{ .allocator = allocator };
    var clipboard = try image.toImageDataWith(&renderer, &retained);
    defer clipboard.deinit();
    try testing.expectEqualSlices(u8, &.{ 4, 5, 6, 255 }, clipboard.asBytes(0).?);
    try testing.expectError(error.UnsupportedImageFormat, image.toImageData(&renderer, DefaultImageDecoder));
}

test "decoder dispatch, clipboard integration, recognition errors and all provider allocation failures" {
    try testing.checkAllAllocationFailures(testing.allocator, exerciseDecode, .{});
}

test "no-image default recognizes nothing and declared SVG bypasses the raster decoder" {
    const fallback = DefaultImageDecoder{};
    var decoder = ImageDecoder.init(&fallback);
    defer decoder.deinit();
    try testing.expectEqual(0, decoder.formats().len);
    try testing.expectEqual(0, decoder.extensions().len);
    try testing.expect(try decoder.decode("\x89PNG\r\n\x1a\n", null, .{}) == null);
    try testing.expect(try decoder.decode("GIF89a", &ImageFormat.GIF, .{ .max_frame_bytes = 0 }) == null);

    const Reject = struct {
        pub fn decode(_: *const @This(), _: []const u8, _: ?*const ImageFormat, _: ImageDecodeLimits) !?RenderImage {
            return error.Rejected;
        }
    };
    var reject = ImageDecoder.init(&Reject{});
    defer reject.deinit();
    try testing.expectEqual(0, reject.formats().len);
    try testing.expectEqual(0, reject.extensions().len);
    const renderer = TestRenderer{ .allocator = testing.allocator };
    var svg = try Image.init(testing.allocator, ImageFormat.SVG, "<svg/>");
    defer svg.deinit();
    var result = try svg.toImageDataWith(&renderer, &reject);
    defer result.deinit();
    try testing.expectEqual(atlas.deviceSize(2, 2), result.size(0));
    try testing.expectError(error.Rejected, Image.empty().toImageDataWith(&renderer, &reject));
}

test "packed atlas borrows BGRA bytes and reaps a frame only after final release" {
    const allocator = testing.allocator;
    var state = try atlas.PackedAtlas.init(allocator);
    defer state.deinit();
    state.backend.max_dimension = .init(16);
    const platform = state.platform();
    var cache = atlas.WindowImageAtlasCache.init(allocator, atlas.max_inactive_image_atlas_bytes);
    defer cache.deinit();
    var records = atlas.PaintRecords.init(allocator);
    defer records.deinit();

    const pattern = [_]u8{ 1, 2, 3, 255, 31, 30, 29, 50, 9, 8, 7, 0, 6, 5, 4, 3 };
    const bytes = try allocator.dupe(u8, &pattern);
    const item = try ImageFrame.init(allocator, 2, 2, bytes, .zero);
    var image = try RenderImage.fromFrames(allocator, &.{item});
    const key = image.params(0);
    const source = image.atlasSource();
    try testing.expectEqual(key.image_id, source.id());
    try testing.expectEqual(1, source.frame_count);
    try testing.expect(!source.hasSvg());
    const upload = try source.frame_fn(source.context, 0);
    try testing.expect(upload.bytes.ptr == bytes.ptr and upload.owner == null);
    try testing.expectError(error.InvalidFrameIndex, source.frame_fn(source.context, 1));
    const tile = (try cache.imageTileForPaint(source, 0, null, platform, &records)).?;
    var readback: [pattern.len]u8 = undefined;
    try state.backend.readTile(tile, &readback);
    try testing.expectEqual(pattern, bytes[0..pattern.len].*);
    try testing.expectEqual([_]u8{ 1, 2, 3, 255, 6, 6, 6, 50, 0, 0, 0, 0, 0, 0, 0, 3 }, readback);
    try cache.finishFrame(platform, records.keys.items);
    records.clear();
    var retained = image.clone();
    image.deinit();
    cache.reapDroppedImages(platform, &.{}, &records);
    try testing.expect(platform.contains(.{ .image = key }));
    retained.deinit();
    cache.reapDroppedImages(platform, &.{}, &records);
    try testing.expect(!platform.contains(.{ .image = key }));
    try testing.expect(!state.backend.isTileLive(tile));
}

const TestDocument = struct {
    allocator: Allocator,
    calls: *usize,
    drops: *usize,

    pub fn rasterizeForPaint(self: *const TestDocument, size: DeviceSize) !atlas.AtlasData {
        self.calls.* += 1;
        if (size.width.value == 3) return error.InvalidSvg;
        const bytes = try self.allocator.alloc(u8, atlas.AtlasTextureKind.polychrome.byteCount(size));
        @memset(bytes, 127);
        return .{ .size = size, .bytes = bytes, .owner = self.allocator };
    }

    pub fn deinit(self: *TestDocument) void {
        self.drops.* += 1;
    }
};

test "atlas rerasterizes retained SVGs at capped paint sizes, caches hits and falls back on errors" {
    const allocator = testing.allocator;
    var state = try atlas.PackedAtlas.init(allocator);
    defer state.deinit();
    state.backend.max_dimension = .init(16);
    const platform = state.platform();
    var cache = atlas.WindowImageAtlasCache.init(allocator, atlas.max_inactive_image_atlas_bytes);
    defer cache.deinit();
    var records = atlas.PaintRecords.init(allocator);
    defer records.deinit();

    var calls: usize = 0;
    var drops: usize = 0;
    var image = try RenderImage.forTest(allocator, 1, 2, 2);
    image.svg = try SvgDocument.init(allocator, TestDocument{ .allocator = allocator, .calls = &calls, .drops = &drops });
    var retained = image.clone();
    image.deinit();
    try testing.expectEqual(0, drops);
    const source = retained.atlasSource();
    try testing.expect(source.hasSvg());
    for ([_]DeviceSize{ atlas.deviceSize(64, 32), atlas.deviceSize(16, 8) }) |request| {
        const tile = (try cache.imageTileForPaint(source, 0, request, platform, &records)).?;
        try testing.expectEqual(atlas.deviceSize(16, 8), tile.bounds.size.toGeometry());
        var readback: [16 * 8 * 4]u8 = undefined;
        try state.backend.readTile(tile, &readback);
        for (std.mem.bytesAsSlice([4]u8, &readback)) |pixel|
            try testing.expectEqual([_]u8{ 63, 63, 63, 127 }, pixel);
        try testing.expectEqual(1, calls);
    }
    const fallback = (try cache.imageTileForPaint(source, 0, atlas.deviceSize(3, 3), platform, &records)).?;
    try testing.expectEqual(2, calls);
    try testing.expectEqual(atlas.deviceSize(2, 2), fallback.bounds.size.toGeometry());
    try testing.expect(platform.contains(.{ .image = retained.params(0) }));
    retained.deinit();
    try testing.expectEqual(1, drops);
}

fn exerciseFrames(allocator: Allocator) !void {
    for ([_]usize{ 0, 1, 5 }) |count| {
        var image = try RenderImage.forTest(allocator, count, 3, 2);
        defer image.deinit();
        var copy = image.clone();
        defer copy.deinit();
        try testing.expectEqual(count, copy.frameCount());
        for (0..count) |i| {
            try testing.expectEqual(24, copy.asBytes(i).?.len);
            try testing.expect(std.mem.allEqual(u8, copy.asBytes(i).?, 0));
            try testing.expectEqual(Duration.zero, copy.frameDuration(i));
        }
    }
    var calls: usize = 0;
    var drops: usize = 0;
    var image = blk: {
        const bytes = try allocator.dupe(u8, &.{ 11, 22, 33, 44 });
        errdefer allocator.free(bytes);
        const first = try ImageFrame.fromBgra(allocator, 1, 1, bytes, .zero);
        var second = try first.clone(allocator);
        errdefer second.deinit();
        break :blk try RenderImage.fromFrames(allocator, &.{ first, second });
    };
    defer image.deinit();
    image.svg = try SvgDocument.init(allocator, TestDocument{ .allocator = allocator, .calls = &calls, .drops = &drops });
    const raster = try image.rasterizeForPaint(atlas.deviceSize(2, 2));
    defer raster.deinit();
    try testing.expectEqual(1, calls);
}

test "every failed allocation preserves unconsumed frames and releases partially built images" {
    try testing.checkAllAllocationFailures(testing.allocator, exerciseFrames, .{});
}

test "randomized limits match a wide integer reference including checked size overflow" {
    var prng = std.Random.DefaultPrng.init(0xdbe1d673);
    const random = prng.random();
    for (0..5000) |i| {
        const width = if (i % 2 == 0) random.int(u32) else random.int(u16);
        const height = if (i % 2 == 0) random.int(u32) else random.int(u16);
        const bytes = @as(u128, width) * height * 4;
        const native = if (i % 3 == 0) random.int(u64) else @as(u64, width) * height;
        const bound = random.int(u64);
        const limits: ImageDecodeLimits = .{ .max_frame_bytes = bound };
        const result = limits.checkFrame(width, height, native);
        if (bytes == 0) {
            try testing.expectError(error.InvalidImageDimensions, result);
        } else if (@max(bytes, native) > bound or @max(bytes, native) > std.math.maxInt(usize) or
            width > std.math.maxInt(i32) or height > std.math.maxInt(i32))
        {
            try testing.expectError(error.ImageTooLarge, result);
        } else try testing.expectEqual(bytes, try result);
    }
}

test "randomized heterogeneous animation preserves row order, delays and scaled dimensions" {
    var prng = std.Random.DefaultPrng.init(0x198aef);
    const random = prng.random();
    const allocator = testing.allocator;
    var frames: [53]ImageFrame = undefined;
    var sizes: [frames.len]DeviceSize = undefined;
    var delays: [frames.len]Duration = undefined;
    var ptrs: [frames.len][*]const u8 = undefined;
    for (&frames, &sizes, &delays, &ptrs) |*item, *size, *delay, *ptr| {
        const width = random.intRangeAtMost(u32, 1, 16);
        const height = random.intRangeAtMost(u32, 1, 16);
        const bytes = try allocator.alloc(u8, width * height * 4);
        ptr.* = bytes.ptr;
        size.* = atlas.deviceSize(@intCast(width), @intCast(height));
        delay.* = .fromNanoseconds(random.int(u40));
        for (std.mem.bytesAsSlice([4]u8, bytes), 0..) |*pixel, i| {
            pixel.* = .{ @intCast(i % width), @intCast(i / width), 0xaa, 255 };
        }
        item.* = try ImageFrame.fromBgra(allocator, width, height, bytes, delay.*);
    }
    var image = try RenderImage.fromFrames(allocator, &frames);
    defer image.deinit();
    image.scale_factor = 1.7;
    for (0..500) |_| {
        const i = random.uintLessThan(usize, frames.len + 10);
        if (i >= frames.len) {
            try testing.expect(image.asBytes(i) == null);
            try testing.expectEqual(Duration.fromMilliseconds(100), image.frameDuration(i));
            try testing.expectEqual(geometry.Size(geometry.Pixels){}, image.renderSize(i));
            continue;
        }
        try testing.expectEqual(delays[i], image.frameDuration(i));
        try testing.expectEqual(sizes[i], image.size(i));
        try testing.expectEqual(sizes[i].width.asF32() / 1.7, image.renderSize(i).width.value);
        try testing.expectEqual(sizes[i].height.asF32() / 1.7, image.renderSize(i).height.value);
        const bytes = image.asBytes(i).?;
        try testing.expect(bytes.ptr == ptrs[i]);
        const width = sizes[i].width.toUsize();
        for (std.mem.bytesAsSlice([4]u8, bytes), 0..) |pixel, index| {
            try testing.expectEqual([4]u8{ @intCast(index % width), @intCast(index / width), 0xaa, 255 }, pixel);
        }
    }
}

test "debug output preserves fractional nanoseconds and unit boundaries" {
    const allocator = testing.allocator;
    const bytes = try allocator.dupe(u8, &.{ 0, 0, 0, 0 });
    var item = try ImageFrame.fromBgra(allocator, 1, 1, bytes, .zero);
    defer item.deinit();
    const cases = [_]struct { i96, []const u8 }{
        .{ 0, "0ns" },                   .{ 999, "999ns" },
        .{ 1000, "1µs" },
        .{ 1234, "1.234µs" },
        .{ 1000000, "1ms" },             .{ 1000010, "1.00001ms" },
        .{ 1000000001, "1.000000001s" }, .{ std.time.ns_per_hour, "3600s" },
    };
    for (cases) |case| {
        item.delay = .fromNanoseconds(case[0]);
        var buf: [180]u8 = undefined;
        const expected = try std.fmt.bufPrint(&buf, "ImageFrame {{ image: {f}, delay: {s} }}", .{ item.image, case[1] });
        try testing.expectFmt(expected, "{f}", .{item});
    }
    try testing.expectFmt("ImageDecodeLimits { max_image_bytes: 536870912, max_frame_bytes: 134217728 }", "{f}", .{ImageDecodeLimits.default()});
}

test "concurrent owners keep shared providers, frames and atlas identity alive through final release" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const Worker = struct {
        fn run(source: AssetSource, image: RenderImage) void {
            var assets = source;
            defer assets.deinit();
            var retained = image;
            defer retained.deinit();
            for (0..1000) |i| {
                var other = assets.clone();
                defer other.deinit();
                var bytes = (other.load("static") catch unreachable).?;
                defer bytes.deinit();
                std.debug.assert(std.mem.eql(u8, bytes.asRef(), "\x00\xff"));
                var copy = retained.clone();
                defer copy.deinit();
                std.debug.assert(copy.atlasSource().id() == image.id());
                std.debug.assert(copy.asBytes(i % 3).?.ptr == image.asBytes(i % 3).?.ptr);
            }
        }
    };
    var drops: usize = 0;
    {
        var threads: [4]std.Thread = undefined;
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        var source = try AssetSource.initOwned(testing.allocator, TestAssets{ .allocator = testing.failing_allocator, .drops = &drops });
        defer source.deinit();
        var image = try RenderImage.forTest(testing.allocator, 3, 2, 1);
        defer image.deinit();
        for (&threads) |*thread| {
            var worker_source = source.clone();
            errdefer worker_source.deinit();
            var worker_image = image.clone();
            errdefer worker_image.deinit();
            thread.* = try .spawn(.{}, Worker.run, .{ worker_source, worker_image });
            started += 1;
        }
    }
    try testing.expectEqual(1, drops);
}

test "RenderImage fromRgba preserves straight alpha and caller ownership on failure" {
    const Case = struct {
        fn run(a: Allocator, extra: usize) !void {
            const original = [_]u8{ 255, 32, 0, 128, 10, 20, 30, 0, 99 };
            const input = original[0 .. 8 + extra];
            const data = try a.dupe(u8, input);
            var image = RenderImage.fromRgba(a, 2, 1, data) catch |err| {
                defer a.free(data);
                try std.testing.expectEqualSlices(u8, input, data);
                return err;
            };
            var copy = image.clone();
            image.deinit();
            defer copy.deinit();
            const pixels = copy.asBytes(0).?;
            if (extra == 0) try std.testing.expect(data.ptr == pixels.ptr);
            try std.testing.expectEqualSlices(u8, &.{ 0, 32, 255, 128, 30, 20, 10, 0 }, pixels);
            try std.testing.expectEqual(@as(i96, 0), copy.frameDuration(0).nanoseconds);
            try std.testing.expect(copy.asBytes(1) == null);
        }
    };
    const a = std.testing.allocator;
    for (0..2) |extra| try std.testing.checkAllAllocationFailures(a, Case.run, .{extra});
    try std.testing.expectError(error.InvalidImageDimensions, RenderImage.fromRgba(a, 0, 1, &.{}));
    try std.testing.expectError(error.InvalidBgraBuffer, RenderImage.fromRgba(a, 1, 1, &.{}));
}

test "RenderImage delay matches image 0.25.10 bounded fractions and saturates on overflow" {
    const cases = [_][3]u64{
        .{ 1, 1, 1_000_000 },
        .{ 13_849_968, 865623, 62500 },
        .{ 2_200_547_549_338, 3657310027, 1662 },
        .{ 14_524_959_181_773, 159774551, 11 },
        .{ 1_167_938_241_547_033, 2335876483, 2 },
        // Halfway between representable values, choose the simpler fraction.
        .{ 2_200_000_000_500_000, 2200000000, 1 },
        .{ 2_200_000_000_500_001, 2200000001, 1 },
        .{ 4_294_967_295_999_999, 4294967295, 1 },
        .{ std.math.maxInt(u64), 4294967295, 1 },
    };
    for (cases) |case| {
        const value = RenderImage.Delay.fromSaturatingDuration(.fromNanoseconds(case[0]));
        const n, const d = value.numerDenomMs();
        try testing.expectEqual(case[1], n);
        try testing.expectEqual(case[2], d);
    }
}

test "RenderImage legacy BGRA ownership commits atomically across mixed frame sizes" {
    const Case = struct {
        fn run(a: Allocator, count: usize) !void {
            const inputs = [_][]const u8{ &.{9}, &.{ 1, 2, 3, 4 }, &.{ 5, 6, 7, 8, 9 }, &.{10}, &.{ 11, 12, 13, 14, 15, 16, 17, 18 } };
            var frames: [inputs.len]RenderImage.OwnedLegacyFrame = undefined;
            var allocated: usize = 0;
            defer for (frames[0..allocated]) |item| a.free(item.bgra);
            for (frames[0..count], 0..) |*item, i| {
                item.* = .{ .width = if (i == 0) 0 else if (i == 4) 2 else 1, .height = if (i == 3) 0 else 1, .bgra = try a.dupe(u8, inputs[i]), .delay = .fromMilliseconds(@intCast(i)) };
                allocated += 1;
            }
            var result = RenderImage.fromOwnedLegacyFrames(a, frames[0..count]) catch |err| {
                for (frames[0..count], 0..) |item, i| try testing.expectEqualSlices(u8, inputs[i], item.bgra);
                return err;
            };
            allocated = 0;
            defer result.deinit();
            try testing.expectEqual(if (count == 5) @as(usize, 3) else count - 1, result.frameCount());
            if (count == 1) return;
            try testing.expect(result.asBytes(0).?.ptr == frames[1].bgra.ptr);
            try testing.expectEqualSlices(u8, inputs[1], result.asBytes(0).?);
            if (count == 2) return;
            try testing.expectEqualSlices(u8, inputs[2][0..4], result.asBytes(1).?);
            try testing.expectEqual(Duration.fromMilliseconds(2), result.frameDuration(1));
            try testing.expect(result.asBytes(2).?.ptr == frames[4].bgra.ptr);
            try testing.expectEqualSlices(u8, inputs[4], result.asBytes(2).?);
        }
    };
    for ([_]usize{ 1, 2, 5 }) |count| try testing.checkAllAllocationFailures(testing.allocator, Case.run, .{count});
}

test "RenderImage legacy input errors leave padded and exact buffers intact" {
    const a = testing.allocator;
    const padded = try a.dupe(u8, &.{ 1, 2, 3, 4, 5 });
    defer a.free(padded);
    const exact = try a.dupe(u8, &.{ 6, 7, 8, 9 });
    defer a.free(exact);
    var frames = [_]RenderImage.OwnedLegacyFrame{
        .{ .width = 1, .height = 1, .bgra = padded },
        .{ .width = 2, .height = 1, .bgra = exact },
    };
    try testing.expectError(error.InvalidBgraBuffer, RenderImage.fromOwnedLegacyFrames(a, &frames));
    frames[1].width = 1;
    frames[1].delay = .fromNanoseconds(-1);
    try testing.expectError(error.InvalidFrameDuration, RenderImage.fromOwnedLegacyFrames(a, &frames));
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5 }, padded);
    try testing.expectEqualSlices(u8, &.{ 6, 7, 8, 9 }, exact);
}
