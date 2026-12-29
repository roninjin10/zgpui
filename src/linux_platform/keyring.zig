//! Apache-2.0 Zig rewrite of credential methods in
//! crates/gpui_platform_linux/src/linux/platform.rs. Public libsecret API.
//! SecretValue preserves binary passwords. No plaintext persistence fallback.
const std = @import("std");
const p = @import("../platform.zig");
const Common = @import("common.zig").LinuxCommon;
const native = @import("native.zig");
const Allocator = std.mem.Allocator;
const Ptr = *anyopaque;
const Z = [*:0]const u8;
const List = extern struct { data: Ptr, next: ?*List, prev: ?*List };
const Api = struct {
    g_hash_table_new: *const fn (*const fn (Z) callconv(.c) u32, *const fn (Z, Z) callconv(.c) c_int) callconv(.c) ?Ptr,
    g_str_hash: *const fn (Z) callconv(.c) u32,
    g_str_equal: *const fn (Z, Z) callconv(.c) c_int,
    g_hash_table_insert: *const fn (Ptr, Z, Z) callconv(.c) c_int,
    g_hash_table_lookup: *const fn (Ptr, Z) callconv(.c) ?Z,
    g_hash_table_unref: *const fn (Ptr) callconv(.c) void,
    g_error_free: *const fn (Ptr) callconv(.c) void,
    g_object_unref: *const fn (Ptr) callconv(.c) void,
    g_cancellable_new: *const fn () callconv(.c) ?Ptr,
    g_cancellable_cancel: *const fn (Ptr) callconv(.c) void,
    g_list_free: *const fn (*List) callconv(.c) void,
    secret_service_get_sync: *const fn (c_int, ?Ptr, *?Ptr) callconv(.c) ?Ptr,
    secret_service_store_sync: *const fn (Ptr, ?Ptr, Ptr, ?Z, Z, Ptr, ?Ptr, *?Ptr) callconv(.c) c_int,
    secret_service_search_sync: *const fn (Ptr, ?Ptr, Ptr, c_int, ?Ptr, *?Ptr) callconv(.c) ?*List,
    secret_service_unlock_sync: *const fn (Ptr, *List, ?Ptr, ?*?*List, *?Ptr) callconv(.c) c_int,
    secret_item_get_locked: *const fn (Ptr) callconv(.c) c_int,
    secret_item_load_secret_sync: *const fn (Ptr, ?Ptr, *?Ptr) callconv(.c) c_int,
    secret_item_get_attributes: *const fn (Ptr) callconv(.c) ?Ptr,
    secret_item_get_secret: *const fn (Ptr) callconv(.c) ?Ptr,
    secret_item_delete_sync: *const fn (Ptr, ?Ptr, *?Ptr) callconv(.c) c_int,
    secret_value_new: *const fn ([*]const u8, isize, Z) callconv(.c) ?Ptr,
    secret_value_get: *const fn (Ptr, *usize) callconv(.c) ?[*]const u8,
    secret_value_unref: *const fn (Ptr) callconv(.c) void,
};

/// Shutdown must interrupt an outstanding Secret Service unlock prompt.
/// All workers borrow the same cancellable until the dispatcher joins.
pub const Cancellation = struct {
    mutex: std.Io.Mutex = .init,
    object: ?Ptr = null,
    stopped: bool = false,

    fn get(self: *Cancellation, io: std.Io, api: *const Api) !Ptr {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.stopped) return error.Canceled;
        if (self.object == null) self.object = api.g_cancellable_new() orelse return error.OutOfMemory;
        return self.object.?;
    }
    pub fn cancel(self: *Cancellation, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        self.stopped = true;
        const object = self.object;
        self.mutex.unlock(io);
        if (object) |ptr| (library() catch unreachable).g_cancellable_cancel(ptr);
    }
    pub fn deinit(self: *Cancellation) void {
        if (self.object) |ptr| (library() catch unreachable).g_object_unref(ptr);
    }
};

/// GLib registers process-global GTypes and caches the SecretService. Keep
/// the DSO mapped for as long as their virtual function tables can be used.
fn library() !*const Api {
    const Lib = native.Library(Api, "libsecret-1.so.0", "");
    const Cache = struct {
        var api = std.atomic.Value(?*const Api).init(null);
        var storage: Api = undefined;
        var lock = std.atomic.Value(bool).init(false);
    };
    if (Cache.api.load(.acquire)) |api| return api;
    while (Cache.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
    defer Cache.lock.store(false, .release);
    if (Cache.api.load(.acquire)) |api| return api;
    const lib = Lib.init() catch return error.KeyringUnavailable;
    Cache.storage = lib.api;
    Cache.api.store(&Cache.storage, .release);
    return &Cache.storage;
}

const Operation = enum { read, write, delete };
fn Work(comptime op: Operation) type {
    return struct {
        const Self = @This();
        pub const Output = if (op == .read) p.Outcome(?p.Credentials) else anyerror!void;
        a: Allocator,
        common: *Common,
        key: [:0]u8,
        user: ?[:0]u8 = null,
        password: ?[]u8 = null,
        pub fn deinit(self: *Self) void {
            self.a.free(self.key);
            if (self.user) |s| self.a.free(s);
            if (self.password) |bytes| {
                std.crypto.secureZero(u8, bytes);
                self.a.free(bytes);
            }
        }
        pub fn run(self: *Self) Output {
            if (op == .read) return .{ .success = self.perform() catch |err| return .{ .failure = err } };
            _ = try self.perform();
        }
        fn perform(self: *Self) !?p.Credentials {
            const api = try library();
            const cancel = try self.common.credentials.get(self.common.io, api);
            var err: ?Ptr = null;
            defer if (err) |e| api.g_error_free(e);
            const service = api.secret_service_get_sync(0, cancel, &err) orelse return error.KeyringUnavailable;
            defer api.g_object_unref(service);
            const attrs = api.g_hash_table_new(api.g_str_hash, api.g_str_equal) orelse return error.OutOfMemory;
            defer api.g_hash_table_unref(attrs);
            _ = api.g_hash_table_insert(attrs, "credential-key", self.key);
            if (op == .write) {
                _ = api.g_hash_table_insert(attrs, "username", self.user.?);
                const bytes = self.password.?;
                const value = api.secret_value_new(if (bytes.len == 0) "" else bytes.ptr, @intCast(bytes.len), "application/octet-stream") orelse return error.OutOfMemory;
                defer api.secret_value_unref(value);
                if (api.secret_service_store_sync(service, null, attrs, null, self.key, value, cancel, &err) == 0) return error.CredentialWriteFailed;
                return null;
            }
            // Search for one match. Unlock and request its binary secret
            // separately so deletion never retrieves password material.
            const list = api.secret_service_search_sync(service, null, attrs, 0, cancel, &err) orelse {
                if (err != null) return error.CredentialSearchFailed;
                return null;
            };
            defer {
                var node: ?*List = list;
                while (node) |entry| : (node = entry.next) api.g_object_unref(entry.data);
                api.g_list_free(list);
            }
            if (api.secret_item_get_locked(list.data) != 0) {
                var first = List{ .data = list.data, .prev = null, .next = null };
                if (api.secret_service_unlock_sync(service, &first, cancel, null, &err) < 0 or err != null)
                    return error.CredentialLocked;
            }
            if (op == .delete) {
                if (api.secret_item_delete_sync(list.data, cancel, &err) == 0) return error.CredentialDeleteFailed;
                return null;
            }
            const attributes = api.secret_item_get_attributes(list.data) orelse return error.UsernameMissing;
            defer api.g_hash_table_unref(attributes);
            const username = api.g_hash_table_lookup(attributes, "username") orelse return error.UsernameMissing;
            if (api.secret_item_load_secret_sync(list.data, cancel, &err) == 0) return error.SecretMissing;
            const value = api.secret_item_get_secret(list.data) orelse return error.CredentialLocked;
            defer api.secret_value_unref(value);
            var size: usize = 0;
            const secret = api.secret_value_get(value, &size) orelse return error.SecretMissing;
            return try p.Credentials.init(self.a, std.mem.span(username), secret[0..size]);
        }
    };
}

fn start(comptime op: Operation, common: *Common, key: []const u8, user: ?[]const u8, password: ?[]const u8) !@import("../executor.zig").Task(Work(op).Output) {
    if (!std.unicode.utf8ValidateSlice(key) or (user != null and !std.unicode.utf8ValidateSlice(user.?))) return error.InvalidUtf8;
    const a = common.allocator;
    var work = Work(op){ .a = a, .common = common, .key = try native.string(a, key) };
    errdefer work.deinit();
    if (user) |name| work.user = try native.string(a, name);
    if (password) |bytes| work.password = try a.dupe(u8, bytes);
    const bg = common.foreground_executor.backgroundExecutor();
    defer bg.deinit();
    return bg.spawnBlocking(work);
}

pub fn write(common: *Common, key: []const u8, user: []const u8, password: []const u8) !p.ResultTask {
    return start(.write, common, key, user, password);
}
pub fn read(common: *Common, key: []const u8) !p.CredentialsTask {
    return start(.read, common, key, null, null);
}
pub fn delete(common: *Common, key: []const u8) !p.ResultTask {
    return start(.delete, common, key, null, null);
}
