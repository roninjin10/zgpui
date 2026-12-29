//! Credential Manager operations from crates/gpui_platform_windows/src/platform.rs.
//! Zig rewrite under Apache-2.0. Tests operate on synthetic memory only.
const std = @import("std");
const p = @import("../platform.zig");
const exec = @import("../executor.zig");
const w = @import("abi.zig");
const Allocator = std.mem.Allocator;
const max_blob = 2560;

const Credential = extern struct {
    flags: u32 = 0,
    kind: u32 = 1,
    target: ?[*:0]const u16 = null,
    comment: usize = 0,
    written: [2]u32 = .{ 0, 0 },
    blob_size: u32 = 0,
    blob: ?[*]const u8 = null,
    persist: u32 = 2,
    attribute_count: u32 = 0,
    attributes: usize = 0,
    alias: usize = 0,
    username: ?[*:0]const u16 = null,
};
extern "advapi32" fn CredWriteW(*const Credential, u32) callconv(.winapi) i32;
extern "advapi32" fn CredReadW([*:0]const u16, u32, u32, *?*Credential) callconv(.winapi) i32;
extern "advapi32" fn CredDeleteW([*:0]const u16, u32, u32) callconv(.winapi) i32;
extern "advapi32" fn CredFree(*Credential) callconv(.winapi) void;
extern "kernel32" fn GetSystemTimeAsFileTime(*[2]u32) callconv(.winapi) void;

fn targetName(a: Allocator, key: []const u8) ![:0]u16 {
    if (std.mem.findScalar(u8, key, 0) != null) return error.InvalidCredentialKey;
    return std.unicode.utf8ToUtf16LeAllocZ(a, key);
}

/// Both fields can be absent in the record returned by CredReadW.
fn copy(a: Allocator, record: *const Credential) !p.Credentials {
    const name = if (record.username) |user| std.mem.span(user) else &[_]u16{};
    const bytes = if (record.blob) |data| data[0..record.blob_size] else &[_]u8{};
    const user = try std.unicode.utf16LeToUtf8Alloc(a, name);
    errdefer a.free(user);
    return .{ .allocator = a, .username = user, .password = try a.dupe(u8, bytes) };
}

const Update = struct {
    pub const Output = anyerror!void;
    a: Allocator,
    target: [:0]u16,
    username: ?[:0]u16 = null,
    password: []u8 = &.{},

    fn init(a: Allocator, key: []const u8, name: ?[]const u8, bytes: []const u8) !Update {
        if (bytes.len > max_blob) return error.CredentialTooLarge;
        var result: Update = .{ .a = a, .target = try targetName(a, key) };
        errdefer result.deinit();
        if (name) |user| result.username = try std.unicode.utf8ToUtf16LeAllocZ(a, user);
        result.password = try a.dupe(u8, bytes);
        return result;
    }
    pub fn deinit(self: *Update) void {
        self.a.free(self.target);
        if (self.username) |user| self.a.free(user);
        std.crypto.secureZero(u8, self.password);
        self.a.free(self.password);
        self.* = undefined;
    }
    pub fn run(self: *Update) Output {
        if (self.username) |name| {
            var record: Credential = .{
                .target = self.target.ptr,
                .username = name.ptr,
                .blob = if (self.password.len == 0) null else self.password.ptr,
                .blob_size = @intCast(self.password.len),
            };
            GetSystemTimeAsFileTime(&record.written);
            if (CredWriteW(&record, 0) == 0) return error.CredentialWriteFailed;
        } else if (CredDeleteW(self.target.ptr, 1, 0) == 0) return error.CredentialDeleteFailed;
    }
};

const Read = struct {
    pub const Output = p.Outcome(?p.Credentials);
    a: Allocator,
    target: [:0]u16,

    pub fn deinit(self: *Read) void {
        self.a.free(self.target);
    }
    pub fn run(self: *Read) Output {
        var value: ?*Credential = null;
        if (CredReadW(self.target.ptr, 1, 0, &value) == 0) {
            if (w.GetLastError() == 1168) return .{ .success = null };
            return .{ .failure = error.CredentialReadFailed };
        }
        const record = value orelse return .{ .success = null };
        defer CredFree(record);
        return .{ .success = copy(self.a, record) catch |err| return .{ .failure = err } };
    }
};

pub fn update(a: Allocator, fg: exec.ForegroundExecutor, key: []const u8, user: ?[]const u8, password: []const u8) p.ResultTask {
    var job = Update.init(a, key, user, password) catch |err| return .ready(err);
    const bg = fg.backgroundExecutor();
    defer bg.deinit();
    return bg.spawnBlocking(job) catch |err| {
        job.deinit();
        return .ready(err);
    };
}

pub fn read(a: Allocator, fg: exec.ForegroundExecutor, key: []const u8) p.CredentialsTask {
    var job: Read = .{ .a = a, .target = targetName(a, key) catch |err| return .ready(.{ .failure = err }) };
    const bg = fg.backgroundExecutor();
    defer bg.deinit();
    return bg.spawnBlocking(job) catch |err| {
        job.deinit();
        return .ready(.{ .failure = err });
    };
}

fn testCopy(a: Allocator) !void {
    var job = try Update.init(a, "sample", "🐱", &.{ 1, 0, 255 });
    defer job.deinit();
    var result = try copy(a, &.{ .username = job.username.?.ptr, .blob_size = 3, .blob = job.password.ptr });
    defer result.deinit();
    try std.testing.expectEqualStrings("🐱", result.username);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 255 }, result.password);
    try std.testing.expect(result.password.ptr != job.password.ptr);
}

test "windows.credentials synthetic fields, binary copy, cancellation cleanup and allocation failures" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidCredentialKey, targetName(a, "a\x00b"));
    try std.testing.expectError(error.CredentialTooLarge, Update.init(a, "key", "", &@as([max_blob + 1]u8, @splat(1))));
    var result = try copy(a, &.{ .blob_size = 11 });
    defer result.deinit();
    try std.testing.expect(result.password.len == 0 and result.username.len == 0);
    try std.testing.checkAllAllocationFailures(a, testCopy, .{});
}
