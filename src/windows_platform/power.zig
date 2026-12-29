//! Zig rewrite under Apache-2.0 of crates/gpui_platform_windows/src/platform/power.rs
//! and the power request and broadcast code in src/platform.rs.
const std = @import("std");
const t = @import("../platform_types.zig");
const w = @import("abi.zig");
const Mode = t.PowerMode;
const Allocator = std.mem.Allocator;
pub const mode_changed = 0x8002;
pub const saving_status = w.Guid.parse("{e00958c0-c213-4ace-ac77-fecced2eeea5}");

const Status = extern struct {
    ac: u8,
    flags: u8,
    percent: u8,
    saver: u8,
    lifetime: u32,
    full: u32,
};
extern "kernel32" fn GetSystemPowerStatus(*Status) callconv(.winapi) i32;
extern "kernel32" fn LoadLibraryExW([*:0]const u16, usize, u32) callconv(.winapi) usize;
extern "kernel32" fn FreeLibrary(usize) callconv(.winapi) i32;
extern "kernel32" fn PowerCreateRequest(*const Reason) callconv(.winapi) usize;
extern "kernel32" fn PowerSetRequest(usize, u32) callconv(.winapi) i32;
extern "kernel32" fn PowerClearRequest(usize, u32) callconv(.winapi) i32;
extern "user32" fn RegisterSuspendResumeNotification(usize, u32) callconv(.winapi) usize;
extern "user32" fn UnregisterSuspendResumeNotification(usize) callconv(.winapi) i32;
extern "user32" fn RegisterPowerSettingNotification(usize, *const w.Guid, u32) callconv(.winapi) usize;
extern "user32" fn UnregisterPowerSettingNotification(usize) callconv(.winapi) i32;

const Reason = extern struct {
    version: u32 = 0,
    flags: u32 = 1,
    simple: [*:0]const u16,
    // Space for the larger detailed-string alternative of REASON_CONTEXT.
    reserved: extern struct { id: u16 = 0, count: u32 = 0, strings: usize = 0 } = .{},
};

const Request = struct {
    a: Allocator,
    reason: [:0]u16,
    handle: usize,

    fn release(self: Request) void {
        _ = PowerClearRequest(self.handle, 1);
        _ = w.CloseHandle(self.handle);
        self.a.free(self.reason);
    }
};

/// PowerCreateRequest retains its UTF-16 reason until CloseHandle.
pub fn preventIdleSleep(a: Allocator, reason: []const u8) !t.ActivityGuard {
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, reason);
    errdefer a.free(wide);
    const handle = PowerCreateRequest(&.{ .simple = wide.ptr });
    if (handle == 0 or handle == std.math.maxInt(usize)) return error.PowerCreateRequestFailed;
    errdefer _ = w.CloseHandle(handle);
    if (PowerSetRequest(handle, 1) == 0) return error.PowerSetRequestFailed;
    errdefer _ = PowerClearRequest(handle, 1);
    return .initOwned(a, Request{ .a = a, .reason = wide, .handle = handle }, Request.release);
}

pub fn effectiveMode(raw: i32) Mode {
    return switch (raw) {
        0 => .low_power,
        1, 2 => .balanced,
        3, 4 => .high_power,
        else => .unknown,
    };
}

pub fn saverMode(enabled: bool) Mode {
    return if (enabled) .low_power else .unknown;
}

/// Read only the broadcast payload, which is borrowed through WndProc return.
pub fn powerSavingStatus(lp: isize) ?bool {
    if (lp == 0) return null;
    const bytes: [*]const u8 = @ptrFromInt(@as(usize, @bitCast(lp)));
    if (!std.mem.eql(u8, std.mem.asBytes(&saving_status), bytes[0..16])) return null;
    if (std.mem.readInt(u32, bytes[16..20], .little) != 4) return null;
    return switch (std.mem.readInt(u32, bytes[20..24], .little)) {
        0 => false,
        1 => true,
        else => null,
    };
}

const cc: std.builtin.CallingConvention = if (@import("builtin").os.tag == .windows) .winapi else .c;
const Callback = *const fn (i32, ?*Context) callconv(cc) void;
const Register = *const fn (u32, Callback, *Context, *usize) callconv(cc) i32;
const Unregister = *const fn (usize) callconv(cc) i32;
const Target = struct {
    hwnd: usize,
    token: usize,
    send: *const fn (usize, usize, Mode) void,

    fn notify(hwnd: usize, token: usize, mode: Mode) void {
        _ = w.PostMessageW(hwnd, mode_changed, token, @backingInt(mode));
    }
};

const Context = struct {
    lock: std.atomic.Mutex = .unlocked,
    latest: ?Mode = null,
    target: ?Target = null,

    fn connect(self: *Context, target: ?Target) ?Mode {
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
        defer self.lock.unlock();
        self.target = target;
        return self.latest;
    }
    fn changed(raw: i32, context: ?*Context) callconv(cc) void {
        const self = context orelse return;
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
        defer self.lock.unlock();
        const mode = effectiveMode(raw);
        self.latest = mode;
        if (self.target) |dst| dst.send(dst.hwnd, dst.token, mode);
    }
};

/// Windows 10 1809 added the V1 exports. Resolve both or use saver broadcasts.
/// A missing handle or failed unsubscribe must keep the DLL and context alive.
pub const Registration = struct {
    a: Allocator,
    library: usize,
    unregister: Unregister,
    handle: usize,
    context: *Context,

    fn subscribe(a: Allocator) ?Registration {
        const library = LoadLibraryExW(w.wide("powrprof.dll"), 0, 0x800);
        if (library == 0) return null;
        var keep = false;
        defer if (!keep) {
            _ = FreeLibrary(library);
        };
        const register_fn: Register = @ptrCast(@alignCast(w.GetProcAddress(library, "PowerRegisterForEffectivePowerModeNotifications") orelse return null));
        const unregister_fn: Unregister = @ptrCast(@alignCast(w.GetProcAddress(library, "PowerUnregisterFromEffectivePowerModeNotifications") orelse return null));
        const registration = register(a, library, register_fn, unregister_fn) catch |err| {
            keep = err == error.UnrevocableRegistration;
            return null;
        };
        keep = true;
        return registration;
    }
    fn register(a: Allocator, library: usize, start: Register, stop: Unregister) !Registration {
        const context = try a.create(Context);
        context.* = .{};
        var handle: usize = 0;
        if (start(1, Context.changed, context, &handle) < 0) {
            a.destroy(context);
            return error.PowerRegistrationFailed;
        }
        if (handle == 0) return error.UnrevocableRegistration;
        return .{ .a = a, .library = library, .unregister = stop, .handle = handle, .context = context };
    }
    fn disconnect(self: Registration) bool {
        _ = self.context.connect(null);
        if (self.unregister(self.handle) < 0) return false;
        self.a.destroy(self.context);
        return true;
    }
    fn deinit(self: *Registration) void {
        if (self.disconnect()) _ = FreeLibrary(self.library);
        self.* = undefined;
    }
};

pub const Monitor = struct {
    mode: Mode = .unknown,
    last_notified: Mode = .unknown,
    effective: ?Registration = null,
    suspend_handle: usize = 0,
    saving: usize = 0,

    pub fn init(a: Allocator, hwnd: usize, token: usize) Monitor {
        var self: Monitor = .{ .effective = Registration.subscribe(a) };
        var status: Status = undefined;
        if (GetSystemPowerStatus(&status) != 0) self.mode = saverMode(status.saver == 1);
        if (self.effective) |sub| {
            // Collapse all synchronous initial samples before exposing the mode.
            self.mode = sub.context.connect(.{ .hwnd = hwnd, .token = token, .send = Target.notify }) orelse self.mode;
        }
        return self;
    }
    pub fn observeWake(self: *Monitor, hwnd: usize) void {
        if (self.suspend_handle == 0) self.suspend_handle = RegisterSuspendResumeNotification(hwnd, 0);
    }
    pub fn observeMode(self: *Monitor, hwnd: usize) void {
        self.last_notified = self.mode;
        if (self.effective == null and self.saving == 0)
            self.saving = RegisterPowerSettingNotification(hwnd, &saving_status, 0);
    }
    pub fn changed(self: *Monitor) bool {
        if (self.last_notified == self.mode) return false;
        self.last_notified = self.mode;
        return true;
    }
    pub fn deinit(self: *Monitor) void {
        if (self.effective) |*sub| sub.deinit();
        if (self.suspend_handle != 0) _ = UnregisterSuspendResumeNotification(self.suspend_handle);
        if (self.saving != 0) _ = UnregisterPowerSettingNotification(self.saving);
        self.* = .{};
    }
};

test "windows.power initial samples, ordered changes, final callback and failure cleanup" {
    const Fake = struct {
        samples: [6]Mode = undefined,
        len: usize = 0,
        fn start(version: u32, cb: Callback, ctx: *Context, handle: *usize) callconv(cc) i32 {
            if (version != 1) return -1;
            handle.* = @intFromPtr(ctx);
            cb(0, ctx);
            cb(2, ctx);
            return 0;
        }
        fn fail(_: u32, _: Callback, _: *Context, _: *usize) callconv(cc) i32 {
            return -1;
        }
        fn stop(handle: usize) callconv(cc) i32 {
            Context.changed(2, @ptrFromInt(handle));
            return 0;
        }
        fn receive(hwnd: usize, _: usize, mode: Mode) void {
            const self: *@This() = @ptrFromInt(hwnd);
            self.samples[self.len] = mode;
            self.len += 1;
        }
    };
    try std.testing.expectError(error.PowerRegistrationFailed, Registration.register(std.testing.allocator, 0, Fake.fail, Fake.stop));
    const sub = try Registration.register(std.testing.allocator, 0, Fake.start, Fake.stop);
    var fake: Fake = .{};
    const initial = sub.context.connect(.{ .hwnd = @intFromPtr(&fake), .token = 1, .send = Fake.receive }).?;
    try std.testing.expectEqual(Mode.balanced, initial);
    for ([_]i32{ 2, 0, 1, 3, 4, -1 }) |sample| Context.changed(sample, sub.context);
    try std.testing.expect(sub.disconnect());
    try std.testing.expectEqual(6, fake.len);
    var monitor: Monitor = .{ .last_notified = initial };
    var modes: [4]Mode = undefined;
    var n: usize = 0;
    for (fake.samples) |mode| {
        monitor.mode = mode;
        if (monitor.changed()) {
            modes[n] = mode;
            n += 1;
        }
    }
    try std.testing.expectEqualSlices(Mode, &.{ .low_power, .balanced, .high_power, .unknown }, modes[0..n]);
}

test "windows.power broadcast verifies GUID, length and value before consuming unaligned data" {
    var storage: [25]u8 = @splat(0);
    const bytes = storage[1..];
    const lp = w.param(bytes);
    @memcpy(bytes[0..16], std.mem.asBytes(&saving_status));
    try std.testing.expect(powerSavingStatus(0) == null and powerSavingStatus(lp) == null);
    bytes[16] = 4;
    try std.testing.expectEqual(false, powerSavingStatus(lp).?);
    bytes[20] = 1;
    try std.testing.expectEqual(true, powerSavingStatus(lp).?);
    bytes[20] = 2;
    try std.testing.expect(powerSavingStatus(lp) == null);
    bytes[20] = 0;
    bytes[0] ^= 1;
    try std.testing.expect(powerSavingStatus(lp) == null);
}
