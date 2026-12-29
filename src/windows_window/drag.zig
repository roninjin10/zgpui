//! OLE file drag and drop. Zig rewrite under Apache-2.0 of
//! crates/gpui_platform_windows/src/window.rs and clipboard.rs (8033604e).
const std = @import("std");
const w = @import("win32.zig");
const Window = @import("../windows_window.zig").Window;
const e = @import("../interactive.zig");
const Allocator = std.mem.Allocator;
const H = w.Handle;
const cc = w.cc;
const method = w.method;
const guid = w.Guid.parse;
const target_id = guid("{00000122-0000-0000-c000-000000000046}");
const data_id = guid("{0000010e-0000-0000-c000-000000000046}");
const helper_class = guid("{4657278a-411b-11d2-839a-00c04fd918d0}");
const helper_id = guid("{4657278b-411b-11d2-839a-00c04fd918d0}");
const Format = extern struct { format: u16 = 15, device: ?H = null, aspect: u32 = 1, index: i32 = -1, medium: u32 = 1 };
const Medium = extern struct { kind: u32 = 1, global: ?H = null, owner: ?H = null };
const Header = extern struct { offset: u32 = @sizeOf(Header), point: w.Point = .{}, non_client: i32 = 0, wide: i32 = 1 };
extern "kernel32" fn GlobalAlloc(u32, usize) callconv(cc) ?H;
extern "kernel32" fn GlobalLock(H) callconv(cc) ?H;
extern "kernel32" fn GlobalUnlock(H) callconv(cc) i32;
extern "kernel32" fn GlobalFree(H) callconv(cc) ?H;
extern "ole32" fn RegisterDragDrop(H, *Target) callconv(cc) i32;
extern "ole32" fn RevokeDragDrop(H) callconv(cc) i32;
extern "ole32" fn ReleaseStgMedium(*Medium) callconv(cc) void;
extern "shell32" fn DragQueryFileW(H, u32, ?[*]u16, u32) callconv(cc) u32;
extern "shell32" fn SHCreateDataObject(?H, u32, ?H, ?H, *const w.Guid, *?H) callconv(cc) i32;
extern "shell32" fn SHDoDragDrop(H, H, ?H, u32, *u32) callconv(cc) i32;
fn encode(a: Allocator, paths: e.FileDragPaths) ![]u16 {
    var list: std.ArrayList(u16) = .empty;
    errdefer list.deinit(a);
    for (paths.items) |entry| {
        if (entry.path.len == 0 or std.mem.indexOfScalar(u8, entry.path, 0) != null) continue;
        const str = std.unicode.wtf8ToWtf16LeAllocZ(a, entry.path) catch |err| switch (err) {
            error.InvalidWtf8 => continue,
            else => return err,
        };
        defer a.free(str);
        try list.appendSlice(a, str[0 .. str.len + 1]);
    }
    if (list.items.len == 0) return error.EmptyFileList;
    try list.append(a, 0);
    return list.toOwnedSlice(a);
}
pub const Files = struct {
    global: ?H,
    pub fn init(a: Allocator, paths: e.FileDragPaths) !Files {
        const units = try encode(a, paths);
        defer a.free(units);
        const data = std.mem.sliceAsBytes(units);
        const g = GlobalAlloc(2, try std.math.add(usize, @sizeOf(Header), data.len)) orelse return error.OutOfMemory;
        errdefer _ = GlobalFree(g);
        const raw = GlobalLock(g) orelse return error.GlobalLockFailed;
        defer _ = GlobalUnlock(g);
        const header: *Header = @ptrCast(@alignCast(raw));
        header.* = .{};
        const bytes: [*]u8 = @ptrCast(raw);
        @memcpy(bytes[@sizeOf(Header)..][0..data.len], data);
        return .{ .global = g };
    }
    pub fn deinit(self: *Files) void {
        if (self.global) |h| _ = GlobalFree(h);
        self.global = null;
    }
    pub fn run(self: *Files, h: H) !void {
        var out: ?H = null;
        try w.check(SHCreateDataObject(null, 0, null, null, &data_id, &out));
        const obj = out orelse return error.MissingDataObject;
        defer w.release(obj);
        var medium: Medium = .{ .global = self.global };
        try w.check(method(fn (H, *const Format, *Medium, i32) callconv(cc) i32, obj, 7)(obj, &.{}, &medium, 1));
        self.global = null; // IDataObject owns the HGLOBAL from this point.
        var effect: u32 = 0;
        try w.check(SHDoDragDrop(h, obj, null, 1, &effect));
    }
};
fn readPaths(a: Allocator, h: H) !e.ExternalPaths {
    const count = DragQueryFileW(h, 0xffffffff, null, 0);
    var list: std.ArrayList([]const u8) = .empty;
    for (0..count) |i| {
        const n = DragQueryFileW(h, @intCast(i), null, 0);
        if (n == 0 or n == 0xffffffff) continue;
        const buf = try a.alloc(u16, n + 1);
        const written = DragQueryFileW(h, @intCast(i), buf.ptr, n + 1);
        if (written == 0 or written > n) continue;
        try list.append(a, try std.unicode.wtf16LeToWtf8Alloc(a, buf[0..written]));
    }
    return .init(list.items);
}
/// An OLE client can outlive RevokeDragDrop. Disconnect before releasing the
/// window's reference. Each call pins the window across reentrant app input.
pub const Target = extern struct {
    table: *const anyopaque = &vtable,
    refs: u32 = 1,
    window: ?*Window,
    helper: H,
    allocator_ptr: *anyopaque,
    allocator_vtable: *const Allocator.VTable,
    const vtable = [_]*const anyopaque{ &query, &add, &drop, &enter, &over, &leave, &submit };
    pub fn init(win: *Window) !*Target {
        const a = win.allocator;
        const self = try a.create(Target);
        errdefer a.destroy(self);
        const helper = try w.com(helper_class, helper_id);
        errdefer w.release(helper);
        self.* = .{ .window = win, .helper = helper, .allocator_ptr = a.ptr, .allocator_vtable = a.vtable };
        try w.check(RegisterDragDrop(win.hwnd, self));
        return self;
    }
    pub fn revoke(self: *Target) void {
        const win = self.window orelse return;
        self.window = null;
        _ = RevokeDragDrop(win.hwnd);
        _ = drop(self);
    }
    fn query(self: *Target, id: *const w.Guid, out: *?H) callconv(cc) i32 {
        out.* = null;
        if (!w.is(id, w.unknown) and !w.is(id, target_id)) return w.no_interface;
        out.* = self;
        _ = add(self);
        return 0;
    }
    fn add(self: *Target) callconv(cc) u32 {
        return @atomicRmw(u32, &self.refs, .Add, 1, .monotonic) + 1;
    }
    fn drop(self: *Target) callconv(cc) u32 {
        const n = @atomicRmw(u32, &self.refs, .Sub, 1, .acq_rel) - 1;
        if (n == 0) {
            const a: Allocator = .{ .ptr = self.allocator_ptr, .vtable = self.allocator_vtable };
            w.release(self.helper);
            a.destroy(self);
        }
        return n;
    }
    fn enter(self: *Target, data: ?H, _: u32, pt: w.Point, effect: *u32) callconv(cc) i32 {
        effect.* = 0;
        const win = self.window orelse return 0;
        win.retain();
        defer win.release();
        _ = add(self);
        defer _ = drop(self);
        const obj = data orelse return w.pointer_error;
        if (method(fn (H, *const Format) callconv(cc) i32, obj, 5)(obj, &.{}) == 0) {
            var medium: Medium = .{};
            if (method(fn (H, *const Format, *Medium) callconv(cc) i32, obj, 3)(obj, &.{}, &medium) >= 0) {
                var arena = std.heap.ArenaAllocator.init(win.allocator);
                defer arena.deinit();
                const paths = blk: {
                    defer ReleaseStgMedium(&medium);
                    if (medium.kind != 1) return 0;
                    break :blk readPaths(arena.allocator(), medium.global orelse return 0) catch return w.out_of_memory;
                };
                if (!win.destroyed) {
                    effect.* = 1;
                    _ = win.input(.{ .file_drop = .{ .entered = .{ .position = pt.client(win.hwnd).logical(win.scale), .paths = paths } } });
                }
            }
        }
        if (!win.destroyed) _ = method(fn (H, H, H, *const w.Point, u32) callconv(cc) i32, self.helper, 3)(self.helper, win.hwnd, obj, &pt, effect.*);
        return 0;
    }
    fn over(self: *Target, _: u32, pt: w.Point, effect: *u32) callconv(cc) i32 {
        effect.* = 0;
        const win = self.window orelse return 0;
        win.retain();
        defer win.release();
        _ = add(self);
        defer _ = drop(self);
        effect.* = 1;
        _ = method(fn (H, *const w.Point, u32) callconv(cc) i32, self.helper, 5)(self.helper, &pt, 1);
        if (!win.destroyed) _ = win.input(.{ .file_drop = .{ .pending = .{ .position = pt.client(win.hwnd).logical(win.scale) } } });
        return 0;
    }
    fn leave(self: *Target) callconv(cc) i32 {
        const win = self.window orelse return 0;
        win.retain();
        defer win.release();
        _ = add(self);
        defer _ = drop(self);
        _ = method(fn (H) callconv(cc) i32, self.helper, 4)(self.helper);
        if (!win.destroyed) _ = win.input(.{ .file_drop = .exited });
        return 0;
    }
    fn submit(self: *Target, data: ?H, _: u32, pt: w.Point, effect: *u32) callconv(cc) i32 {
        effect.* = 0;
        const win = self.window orelse return 0;
        win.retain();
        defer win.release();
        _ = add(self);
        defer _ = drop(self);
        effect.* = 1;
        _ = method(fn (H, H, *const w.Point, u32) callconv(cc) i32, self.helper, 6)(self.helper, data orelse return w.pointer_error, &pt, 1);
        if (!win.destroyed) _ = win.input(.{ .file_drop = .{ .submit = .{ .position = pt.client(win.hwnd).logical(win.scale) } } });
        return 0;
    }
};
test "CF_HDROP paths are individually checked and double terminated" {
    const a = std.testing.allocator;
    const paths = e.FileDragPaths{ .items = &.{ .{ .path = "C:\\a", .is_directory = false }, .{ .path = "bad\x00suffix", .is_directory = false }, .{ .path = "猫", .is_directory = true } } };
    const units = try encode(a, paths);
    defer a.free(units);
    try std.testing.expectEqualSlices(u16, &.{ 'C', ':', '\\', 'a', 0, '猫', 0, 0 }, units);
    try std.testing.expectError(error.EmptyFileList, encode(a, .{}));
    try std.testing.expectEqual(20, @sizeOf(Header));
    if (@sizeOf(usize) == 8) {
        try std.testing.expectEqual(32, @sizeOf(Format));
        try std.testing.expectEqual(24, @sizeOf(Medium));
    }
}
fn exerciseEncoding(a: Allocator) !void {
    const paths = e.FileDragPaths{ .items = &.{ .{ .path = "C:\\example", .is_directory = false }, .{ .path = "D:\\subdir\\text 😀", .is_directory = true } } };
    const units = try encode(a, paths);
    defer a.free(units);
    try std.testing.expect(units[units.len - 2] == 0 and units[units.len - 1] == 0);
}
test "outbound file encoding unwinds each allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseEncoding, .{});
}
test "Windows CF_HDROP round trip through native shell storage without a drag session" {
    if (!w.windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const paths = e.FileDragPaths{ .items = &.{ .{ .path = "C:\\synthetic\\file 😀", .is_directory = false }, .{ .path = "D:\\synthetic", .is_directory = true } } };
    var files = try Files.init(std.testing.allocator, paths);
    defer files.deinit();
    const actual = try readPaths(arena.allocator(), files.global.?);
    try std.testing.expectEqual(2, actual.items.len);
    for (paths.items, actual.items) |expected, value| try std.testing.expectEqualStrings(expected.path, value);
}
