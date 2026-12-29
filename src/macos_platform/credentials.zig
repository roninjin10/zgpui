//! Background handoff for the Apple Keychain owner. Apache-2.0 Zig rewrite
//! of the credential methods in crates/gpui_platform_macos/src/platform.rs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const executor = @import("../executor.zig");

/// Synchronous native operations, supplied by the keychain module. Methods
/// must be safe to call on the blocking pool. read returns an owned result.
pub fn Store(comptime p: type) type {
    return struct {
        write: *const fn ([]const u8, []const u8, []const u8) anyerror!void,
        create: *const fn ([]const u8, []const u8, []const u8) anyerror!bool,
        read: *const fn (Allocator, []const u8) anyerror!?p.Credentials,
        delete: *const fn ([]const u8) anyerror!void,

        pub fn from(comptime keychain: type) @This() {
            return .{
                .write = keychain.writeCredentials,
                .create = keychain.writeCredentialsIfNotExists,
                .read = keychain.readCredentials,
                .delete = keychain.deleteCredentials,
            };
        }
    };
}

pub const Operation = enum { write, create, read, delete };

pub fn Job(comptime p: type, comptime operation: Operation) type {
    return struct {
        const Self = @This();
        pub const Output = switch (operation) {
            .write, .delete => anyerror!void,
            .create => anyerror!bool,
            .read => p.CredentialsTask.Output,
        };
        a: Allocator,
        store: Store(p),
        url: []u8,
        username: []u8,
        password: []u8,

        pub fn start(a: Allocator, fg: executor.ForegroundExecutor, store: Store(p), url: []const u8, username: []const u8, password: []const u8) executor.Task(Output) {
            return spawn(a, fg, store, url, username, password) catch |err| .ready(if (operation == .read) .{ .failure = err } else err);
        }
        fn spawn(a: Allocator, fg: executor.ForegroundExecutor, store: Store(p), url: []const u8, username: []const u8, password: []const u8) !executor.Task(Output) {
            const server = try a.dupe(u8, url);
            errdefer a.free(server);
            const user = try a.dupe(u8, username);
            errdefer a.free(user);
            const bytes = try a.dupe(u8, password);
            errdefer {
                std.crypto.secureZero(u8, bytes);
                a.free(bytes);
            }
            const background = fg.backgroundExecutor();
            defer background.deinit();
            return background.spawnBlocking(Self{ .a = a, .store = store, .url = server, .username = user, .password = bytes });
        }
        pub fn run(self: *Self) Output {
            return switch (operation) {
                .write => self.store.write(self.url, self.username, self.password),
                .create => self.store.create(self.url, self.username, self.password),
                .read => .{ .success = self.store.read(self.a, self.url) catch |err| return .{ .failure = err } },
                .delete => self.store.delete(self.url),
            };
        }
        pub fn deinit(self: *Self) void {
            std.crypto.secureZero(u8, self.password);
            self.a.free(self.password);
            self.a.free(self.username);
            self.a.free(self.url);
        }
    };
}
