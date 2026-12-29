//! WinRT UISettings support for the Zig rewrite under Apache-2.0 of
//! crates/gpui_platform_windows/src/{platform,util}.rs.
const std = @import("std");
const w = @import("abi.zig");
const Guid = w.Guid;
const Allocator = std.mem.Allocator;

extern "ole32" fn CoIncrementMTAUsage(*usize) callconv(.winapi) i32;
extern "ole32" fn CoDecrementMTAUsage(usize) callconv(.winapi) i32;
extern "api-ms-win-core-winrt-string-l1-1-0" fn WindowsCreateString([*]const u16, u32, *usize) callconv(.winapi) i32;
extern "api-ms-win-core-winrt-string-l1-1-0" fn WindowsDeleteString(usize) callconv(.winapi) i32;
extern "api-ms-win-core-winrt-l1-1-0" fn RoActivateInstance(usize, **Interface) callconv(.winapi) i32;

var pinned: std.atomic.Value(bool) = .init(false);

/// Keep one MTA reference for the lifetime of the process. The first activation
/// must follow this call, including when several platforms start concurrently.
pub fn keepFactoriesLoaded() !void {
    if (pinned.load(.acquire)) return;
    var cookie: usize = 0;
    if (CoIncrementMTAUsage(&cookie) < 0) return error.PinMtaFailed;
    if (pinned.swap(true, .acq_rel)) _ = CoDecrementMTAUsage(cookie);
}

const settings2 = Guid.parse("{bad82401-2721-44f9-bb91-2bb228be442f}");
const settings3 = Guid.parse("{03021be4-5254-4781-8194-5168f7d06d7b}");
const settings5 = Guid.parse("{5349d588-0cb5-5f05-bd34-706b3231f0bd}");

const Interface = extern struct {
    vtable: [*]const *const anyopaque,

    fn method(self: *Interface, index: usize, comptime T: type) *const T {
        return @ptrCast(@alignCast(self.vtable[index]));
    }
    fn release(self: *Interface) void {
        _ = self.method(2, fn (*Interface) callconv(.winapi) u32)(self);
    }
    fn activate(iid: *const Guid) !*Interface {
        const class_name = w.wide("Windows.UI.ViewManagement.UISettings");
        var name: usize = 0;
        if (WindowsCreateString(class_name, class_name.len, &name) < 0) return error.CreateStringFailed;
        defer _ = WindowsDeleteString(name);
        var settings: *Interface = undefined;
        if (RoActivateInstance(name, &settings) < 0) return error.UISettingsUnavailable;
        defer settings.release();
        var result: *Interface = undefined;
        const query = settings.method(0, fn (*Interface, *const Guid, **Interface) callconv(.winapi) i32);
        if (query(settings, iid, &result) < 0) return error.InterfaceUnavailable;
        return result;
    }
    fn scale(self: *Interface) f32 {
        var value: f64 = 1;
        if (self.method(6, fn (*Interface, *f64) callconv(.winapi) i32)(self, &value) < 0) return 1;
        return @floatCast(value);
    }
};

pub const Color = extern struct { a: u8, r: u8, g: u8, b: u8 };

pub fn foregroundColor() !Color {
    const settings = try Interface.activate(&settings3);
    defer settings.release();
    var color: Color = undefined;
    const get = settings.method(6, fn (*Interface, i32, *Color) callconv(.winapi) i32);
    if (get(settings, 1, &color) < 0) return error.GetColorFailed;
    return color;
}

pub fn autoHideScrollbars() bool {
    const settings = Interface.activate(&settings5) catch return false;
    defer settings.release();
    var auto_hide: u8 = 0;
    const get = settings.method(6, fn (*Interface, *u8) callconv(.winapi) i32);
    return get(settings, &auto_hide) >= 0 and auto_hide != 0;
}

pub fn textScaleFactor(listener: ?TextScaleListener) f32 {
    if (listener) |active| return active.settings.scale();
    const settings = Interface.activate(&settings2) catch return 1;
    defer settings.release();
    return settings.scale();
}

pub const scale_changed = 0x8001;

// TypedEventHandler<UISettings,IInspectable> is an agile IUnknown delegate.
// Only scalar tokens cross threads. Late callbacks never touch platform memory.
const Handler = extern struct {
    vtable: *const VTable = &table,
    refs: u32 = 1,
    allocator_ptr: *anyopaque,
    allocator_vtable: *const Allocator.VTable,
    hwnd: usize,
    validation: usize,
    generation: isize,

    const VTable = extern struct {
        query_interface: *const fn (*Handler, *const Guid, *?*Handler) callconv(.winapi) i32,
        add_ref: *const fn (*Handler) callconv(.winapi) u32,
        release: *const fn (*Handler) callconv(.winapi) u32,
        invoke: *const fn (*Handler, ?*anyopaque, ?*anyopaque) callconv(.winapi) i32,
    };
    const table: VTable = .{ .query_interface = query, .add_ref = retain, .release = drop, .invoke = invoke };
    const iunknown = Guid.parse("{00000000-0000-0000-c000-000000000046}");
    const agile = Guid.parse("{94ea2b94-e9cc-49e0-c0ff-ee64ca8f5b90}");
    const typed_event = Guid.parse("{2dbdba9d-20da-519d-9078-09f835bc5bc7}");

    fn query(self: *Handler, iid: *const Guid, result: *?*Handler) callconv(.winapi) i32 {
        result.* = null;
        if (!std.meta.eql(iid.*, iunknown) and !std.meta.eql(iid.*, agile) and !std.meta.eql(iid.*, typed_event))
            return @bitCast(@as(u32, 0x80004002));
        _ = retain(self);
        result.* = self;
        return 0;
    }
    fn retain(self: *Handler) callconv(.winapi) u32 {
        return @atomicRmw(u32, &self.refs, .Add, 1, .monotonic) + 1;
    }
    fn drop(self: *Handler) callconv(.winapi) u32 {
        const remaining = @atomicRmw(u32, &self.refs, .Sub, 1, .acq_rel) - 1;
        if (remaining == 0) (Allocator{ .ptr = self.allocator_ptr, .vtable = self.allocator_vtable }).destroy(self);
        return remaining;
    }
    fn invoke(self: *Handler, _: ?*anyopaque, _: ?*anyopaque) callconv(.winapi) i32 {
        _ = w.PostMessageW(self.hwnd, scale_changed, self.validation, self.generation);
        return 0;
    }
};

pub const TextScaleListener = struct {
    settings: *Interface,
    token: i64,
    generation: isize,

    pub fn init(a: Allocator, hwnd: usize, validation: usize, generation: isize) !TextScaleListener {
        const settings = try Interface.activate(&settings2);
        errdefer settings.release();
        const handler = try a.create(Handler);
        handler.* = .{ .allocator_ptr = a.ptr, .allocator_vtable = a.vtable, .hwnd = hwnd, .validation = validation, .generation = generation };
        defer _ = Handler.drop(handler);
        var token: i64 = 0;
        const add = settings.method(7, fn (*Interface, *Handler, *i64) callconv(.winapi) i32);
        if (add(settings, handler, &token) < 0) return error.TextScaleRegistrationFailed;
        return .{ .settings = settings, .token = token, .generation = generation };
    }

    pub fn deinit(self: *TextScaleListener) void {
        const remove = self.settings.method(8, fn (*Interface, i64) callconv(.winapi) i32);
        _ = remove(self.settings, self.token);
        self.settings.release();
        self.* = undefined;
    }
};
