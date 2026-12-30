//! Apple framework bindings for the Zig rewrite of crates/gpui_renderer_metal/src/
//! {metal_renderer,metal_atlas}.rs, zed-industries/gpui 8033604e (Apache-2.0).
//! Only the selector dispatcher uses an untyped function pointer. Each actual
//! message is a fixed-arity C call, including by-value Metal structures.
const std = @import("std");
const builtin = @import("builtin");
const atlas = @import("../atlas.zig");
pub const ios = builtin.os.tag == .ios;
pub const Id = *anyopaque;
pub const Size = atlas.DeviceSize;
pub const max_dimension = 16384;

extern fn objc_getClass([*:0]const u8) ?Id;
extern fn sel_registerName([*:0]const u8) Id;
extern fn objc_msgSend() void;
extern fn objc_retain(Id) Id;
extern fn objc_release(Id) void;
pub extern fn objc_autoreleasePoolPush() Id;
pub extern fn objc_autoreleasePoolPop(Id) void;

pub const retain = objc_retain;
pub const release = objc_release;

// Selector identities are immutable and process-wide. Avoid acquiring the
// Objective-C runtime's selector lock for every per-draw message.
fn selector(comptime name: [:0]const u8) Id {
    const Entry = struct {
        const key = name;
        var value = std.atomic.Value(?Id).init(null);
    };
    if (Entry.value.load(.acquire)) |sel| return sel;
    const sel = sel_registerName(Entry.key.ptr);
    Entry.value.store(sel, .release);
    return sel;
}

/// Integer literals in a message are NSUInteger. Use an explicit type for
/// other arguments, in particular BOOL, CGFloat, and smaller integer types.
pub inline fn send(comptime Return: type, receiver: Id, comptime name: [:0]const u8, args: anytype) Return {
    const types = comptime blk: {
        var t: [args.len + 2]type = undefined;
        t[0] = Id;
        t[1] = Id;
        for (0..args.len) |i| {
            t[i + 2] = switch (@TypeOf(args[i])) {
                comptime_int => usize,
                comptime_float => f64,
                @TypeOf(null) => ?Id,
                else => @TypeOf(args[i]),
            };
        }
        break :blk t;
    };
    const Message = @Fn(&types, &@splat(.{}), Return, .{ .@"callconv" = .c });
    const call: *const Message = @ptrCast(&objc_msgSend);
    return @call(.auto, call, .{ receiver, selector(name) } ++ args);
}

pub fn new(comptime class_name: [:0]const u8) !Id {
    const class = objc_getClass(class_name) orelse return error.MissingFrameworkClass;
    return send(?Id, class, "new", .{}) orelse error.ObjectCreationFailed;
}

pub fn string(bytes: [:0]const u8) !Id {
    const class = objc_getClass("NSString") orelse return error.MissingFrameworkClass;
    return send(?Id, class, "stringWithUTF8String:", .{bytes.ptr}) orelse error.InvalidString;
}

pub fn utf8(ns: Id) []const u8 {
    return std.mem.span(send(?[*:0]const u8, ns, "UTF8String", .{}) orelse return "");
}

pub fn osVersion() ![]const u8 {
    const class = objc_getClass("NSProcessInfo") orelse return error.MissingFrameworkClass;
    return utf8(send(Id, send(Id, class, "processInfo", .{}), "operatingSystemVersionString", .{}));
}

pub fn logError(context: []const u8, err: ?Id) void {
    if (err) |e| std.log.warn("{s}: {s}", .{ context, utf8(send(Id, e, "localizedDescription", .{})) });
}

extern fn os_unfair_lock_lock(*Lock) void;
extern fn os_unfair_lock_unlock(*Lock) void;
pub const Lock = extern struct {
    value: u32 = 0,
    pub const lock = os_unfair_lock_lock;
    pub const unlock = os_unfair_lock_unlock;
};

extern fn MTLCopyAllDevices() ?Id;
extern fn MTLCreateSystemDefaultDevice() ?Id;

/// The returned device owns one reference. Prefer internal, low-power GPUs.
pub fn createDevice() error{NoMetalDevice}!Id {
    if (!ios) {
        if (MTLCopyAllDevices()) |devices| {
            defer release(devices);
            var best: ?Id = null;
            var rank: usize = 4;
            for (0..send(usize, devices, "count", .{})) |i| {
                const gpu = send(Id, devices, "objectAtIndex:", .{i});
                const score: usize = 2 * @as(usize, @intFromBool(send(bool, gpu, "isRemovable", .{}))) +
                    @as(usize, @intFromBool(!send(bool, gpu, "isLowPower", .{})));
                if (score < rank) {
                    rank = score;
                    best = gpu;
                }
            }
            if (best) |device| return retain(device);
        }
    }
    return MTLCreateSystemDefaultDevice() orelse error.NoMetalDevice;
}

pub fn appleGpu(device: Id) bool {
    return send(bool, device, "supportsFamily:", .{1001});
}

pub fn testDevice() !Id {
    return createDevice() catch {
        std.debug.print("No Metal device available, skipping native test. ", .{});
        return error.SkipZigTest;
    };
}

pub const Format = enum(usize) { a8 = 1, r8 = 10, rg8 = 30, bgra8 = 80, depth32 = 252 };
pub const Storage = enum(usize) { shared, managed, private, memoryless };
pub const Usage = enum(usize) { read = 1, target = 4, read_target = 5 };

pub fn checkSize(size: Size) !void {
    if (size.width.value <= 0 or size.height.value <= 0 or size.width.value > max_dimension or size.height.value > max_dimension)
        return error.InvalidRenderTargetSize;
}

fn textureDescriptor(size: Size, format: Format, usage: Usage, storage: Storage) !Id {
    try checkSize(size);
    const descriptor = try new("MTLTextureDescriptor");
    send(void, descriptor, "setWidth:", .{size.width.toUsize()});
    send(void, descriptor, "setHeight:", .{size.height.toUsize()});
    send(void, descriptor, "setPixelFormat:", .{@backingInt(format)});
    send(void, descriptor, "setUsage:", .{@backingInt(usage)});
    send(void, descriptor, "setStorageMode:", .{@backingInt(storage)});
    return descriptor;
}

pub fn newTexture(device: Id, size: Size, format: Format, usage: Usage, storage: Storage) !Id {
    const descriptor = try textureDescriptor(size, format, usage, storage);
    defer release(descriptor);
    return send(?Id, device, "newTextureWithDescriptor:", .{descriptor}) orelse error.TextureAllocationFailed;
}

/// One shared buffer per read-only atlas texture. The caller supplies a
/// device-aligned stride and retains both the texture and its backing store.
pub fn newLinearTexture(buffer: Id, size: Size, format: Format, stride: usize) !Id {
    const descriptor = try textureDescriptor(size, format, .read, .shared);
    defer release(descriptor);
    return send(?Id, buffer, "newTextureWithDescriptor:offset:bytesPerRow:", .{ descriptor, 0, stride }) orelse error.TextureAllocationFailed;
}

pub fn textureSize(texture: Id) Size {
    return atlas.deviceSize(@intCast(send(usize, texture, "width", .{})), @intCast(send(usize, texture, "height", .{})));
}

pub const Region = extern struct {
    x: usize,
    y: usize,
    z: usize = 0,
    width: usize,
    height: usize,
    depth: usize = 1,

    pub fn init(origin: atlas.DevicePoint, size: Size) Region {
        return .{ .x = origin.x.toUsize(), .y = origin.y.toUsize(), .width = size.width.toUsize(), .height = size.height.toUsize() };
    }
};

pub extern fn CFRetain(Id) Id;
pub extern fn CFRelease(Id) void;
pub extern const kCGColorSpaceDisplayP3: Id;
pub extern fn CGColorSpaceCreateWithName(Id) ?Id;
pub extern fn CVMetalTextureCacheCreate(?Id, ?Id, Id, ?Id, *?Id) i32;
pub extern fn CVMetalTextureCacheCreateTextureFromImage(?Id, Id, Id, ?Id, usize, usize, usize, usize, *?Id) i32;
pub extern fn CVMetalTextureGetTexture(Id) ?Id;
pub extern fn CVPixelBufferGetPixelFormatType(Id) u32;
pub extern fn CVPixelBufferGetWidth(Id) usize;
pub extern fn CVPixelBufferGetHeight(Id) usize;
pub extern fn CVPixelBufferGetWidthOfPlane(Id, usize) usize;
pub extern fn CVPixelBufferGetHeightOfPlane(Id, usize) usize;
pub const full_range_420 = 0x34323066; // '420f'

test "Metal device enumeration" {
    const pool = objc_autoreleasePoolPush();
    defer objc_autoreleasePoolPop(pool);
    const device = try testDevice();
    defer release(device);
    std.debug.print("Metal device {s}, {s}. ", .{ utf8(send(Id, device, "name", .{})), try osVersion() });
}
