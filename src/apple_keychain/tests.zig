//! Portable synthetic contract tests for the Apache-2.0 Zig rewrite of
//! crates/gpui_platform_apple/src/keychain.rs. No native framework imports.

const std = @import("std");
const t = std.testing;
const errors = @import("errors.zig");
const Adapter = @import("adapter.zig").Adapter;
const fake = @import("fake.zig");
const Keychain = Adapter(Platform, fake, .generic_password);
const Internet = Adapter(Platform, fake, .internet_password);
const a = t.allocator;

const Platform = struct {
    pub const Credentials = struct {
        allocator: std.mem.Allocator,
        username: []const u8,
        password: []u8,

        fn deinit(self: *@This()) void {
            std.crypto.secureZero(u8, self.password);
            self.allocator.free(self.password);
            self.allocator.free(self.username);
            self.* = undefined;
        }
    };
};

fn expectItem(comptime Store: type, key: []const u8, name: []const u8, bytes: []const u8) !void {
    const state = &fake.state;
    var item = (try Store.readCredentials(a, key)) orelse return error.ExpectedRecord;
    defer item.deinit();
    try state.expectCalls(&.{.read});
    try t.expectEqualStrings(name, item.username);
    try t.expectEqualSlices(u8, bytes, item.password);
}

test "apple_keychain synthetic update then add, account replacement, owned binary read and exact service scope" {
    const state = &fake.state;
    defer state.reset();
    const key = "app.test:\x00α";
    var name = "\u{feff}名\x00🦊".*;
    var bytes = [_]u8{ 0, 1, 255, 128, 0 };
    try Keychain.writeCredentials(key, &name, &bytes);
    try state.expectCalls(&.{ .update, .create });
    try t.expectEqual(fake.kSecClassGenericPassword, state.records[0].?.class);
    @memset(&name, 0);
    @memset(&bytes, 0);
    try t.expect(try Keychain.readCredentials(a, "app.test:") == null);
    try state.expectCalls(&.{.read});
    var original = (try Keychain.readCredentials(a, key)).?;
    defer original.deinit();
    try state.expectCalls(&.{.read});
    try Keychain.writeCredentials(key, "changed", "replacement");
    try state.expectCalls(&.{.update});
    try expectItem(Keychain, key, "changed", "replacement");
    try Keychain.deleteCredentials(key);
    try state.expectCalls(&.{.delete});
    try t.expectEqualStrings("\u{feff}名\x00🦊", original.username);
    try t.expectEqualSlices(u8, &.{ 0, 1, 255, 128, 0 }, original.password);
    try t.expect(try Keychain.readCredentials(a, key) == null);
    try state.expectCalls(&.{.read});
    try t.expectError(error.KeychainDeleteItemNotFound, Keychain.deleteCredentials(key));
    try state.expectCalls(&.{.delete});
}

test "apple_keychain synthetic atomic add only conflicts on the same pair, both classes stay isolated" {
    const state = &fake.state;
    defer state.reset();
    try t.expect(try Keychain.writeCredentialsIfNotExists("key", "one", "first"));
    try state.expectCalls(&.{.create});
    try t.expect(!try Keychain.writeCredentialsIfNotExists("key", "one", "different"));
    try state.expectCalls(&.{.create});
    try expectItem(Keychain, "key", "one", "first");
    try t.expect(try Keychain.writeCredentialsIfNotExists("key", "two", "second"));
    try t.expect(try Keychain.writeCredentialsIfNotExists("other", "one", "unrelated"));
    try state.expectCalls(&.{ .create, .create });
    try t.expect(try Internet.readCredentials(a, "key") == null);
    try state.expectCalls(&.{.read});
    try Internet.writeCredentials("key", "one", "internet");
    try state.expectCalls(&.{ .update, .create });
    try t.expectEqual(fake.kSecClassInternetPassword, state.records[3].?.class);
    try t.expect(!try Internet.writeCredentialsIfNotExists("key", "one", ""));
    try state.expectCalls(&.{.create});
    try expectItem(Keychain, "key", "one", "first");
    try Keychain.deleteCredentials("key");
    try state.expectCalls(&.{.delete});
    try t.expect(try Keychain.readCredentials(a, "key") == null);
    try state.expectCalls(&.{.read});
    try expectItem(Keychain, "other", "one", "unrelated");
    try expectItem(Internet, "key", "one", "internet");
    try Internet.deleteCredentials("key");
    try state.expectCalls(&.{.delete});
}

test "apple_keychain synthetic empty values are distinct from an absent record and invalid UTF-8" {
    const state = &fake.state;
    defer state.reset();
    try t.expectError(error.InvalidUtf8, Keychain.writeCredentials("k", "\xc0\x80", ""));
    try t.expectError(error.InvalidUtf8, Keychain.writeCredentialsIfNotExists("\x80", "", ""));
    try t.expectError(error.InvalidUtf8, Keychain.readCredentials(a, "\xed\xa0\x80"));
    try t.expectError(error.InvalidUtf8, Keychain.deleteCredentials("\xff"));
    try state.expectCalls(&.{});
    try t.expect(try Keychain.writeCredentialsIfNotExists("", "", ""));
    try state.expectCalls(&.{.create});
    try expectItem(Keychain, "", "", "");
    try Keychain.writeCredentials("", "", "\xff\x00");
    try state.expectCalls(&.{.update});
    try expectItem(Keychain, "", "", "\xff\x00");
}

test "apple_keychain synthetic write preserves update and create failures, including a duplicate after a miss" {
    const state = &fake.state;
    defer state.reset();
    var call: Keychain.Call = .{};
    state.force = .{ .operation = .update, .status = -25293 };
    try t.expectError(error.KeychainUpdateAuthFailed, call.write("k", "u", "v"));
    try state.expectCalls(&.{.update});
    try t.expectEqualDeep(errors.KeychainError.fromStatus(.update, -25293), call.failure);
    state.force = .{ .operation = .update, .status = errors.duplicate_item };
    try t.expectError(error.KeychainUpdateDuplicateItem, call.write("k", "u", "v"));
    try state.expectCalls(&.{.update});
    state.force = .{ .operation = .create, .status = errors.duplicate_item };
    try t.expectError(error.KeychainCreateDuplicateItem, call.write("k", "u", "v"));
    try state.expectCalls(&.{ .update, .create });
    try t.expect(!try call.create("k", "u", "v"));
    try t.expect(call.failure == null);
    try state.expectCalls(&.{.create});
    state.force = .{ .operation = .create, .status = errors.item_not_found };
    try t.expectError(error.KeychainCreateItemNotFound, call.create("k", "u", "v"));
    try state.expectCalls(&.{.create});
    state.force = .{ .operation = .create, .status = errors.user_canceled };
    try t.expectError(error.KeychainCreateUserCanceled, call.write("k", "u", "v"));
    try state.expectCalls(&.{ .update, .create });
    try t.expectEqual(errors.KeychainOperation.create, call.failure.?.user_canceled);
    state.force = .{ .operation = .update, .status = errors.user_canceled };
    try t.expectError(error.KeychainUpdateUserCanceled, call.write("k", "u", "v"));
    try state.expectCalls(&.{.update});
}

test "apple_keychain synthetic read handles absence, cancellation, authentication failure and arbitrary status" {
    const state = &fake.state;
    defer state.reset();
    var call: Keychain.Call = .{};
    state.result_on_error = true;
    state.force = .{ .operation = .read, .status = errors.user_canceled };
    try t.expectError(error.KeychainReadUserCanceled, call.read(a, "k"));
    try t.expectEqual(errors.KeychainOperation.read, call.failure.?.user_canceled);
    try state.expectCalls(&.{.read});
    state.force = .{ .operation = .read, .status = -25293 };
    try t.expectError(error.KeychainReadAuthFailed, call.read(a, "k"));
    try state.expectCalls(&.{.read});
    for ([_]i32{ std.math.minInt(i32), -987654, 1, std.math.maxInt(i32) }) |code| {
        state.force = .{ .operation = .read, .status = code };
        try t.expectError(error.KeychainReadSecurity, call.read(a, "k"));
        try t.expectEqualDeep(errors.KeychainError.fromStatus(.read, code), call.failure);
        try state.expectCalls(&.{.read});
    }
    state.force = .{ .operation = .read, .status = errors.item_not_found };
    try t.expect(try call.read(a, "k") == null);
    try t.expect(call.failure == null);
    try state.expectCalls(&.{.read});
    state.force = .{ .operation = .delete, .status = errors.user_canceled };
    try t.expectError(error.KeychainDeleteUserCanceled, call.delete("k"));
    try state.expectCalls(&.{.delete});
    state.force = .{ .operation = .delete, .status = -25293 };
    try t.expectError(error.KeychainDeleteAuthFailed, call.delete("k"));
    try state.expectCalls(&.{.delete});
}

test "apple_keychain synthetic null, missing, mistyped and malformed results release every object" {
    const state = &fake.state;
    defer state.reset();
    var call: Keychain.Call = .{};
    try call.write("k", "user", "data");
    try state.expectCalls(&.{ .update, .create });
    const yes = fake.kCFBooleanTrue;
    inline for (comptime std.meta.fieldNames(errors.InvalidResponse)) |name| {
        const cause = @field(errors.InvalidResponse, name);
        state.malformed = cause;
        if (cause == error.KeychainTrueUnavailable) fake.kCFBooleanTrue = null;
        defer fake.kCFBooleanTrue = yes;
        try t.expectError(cause, call.read(a, "k"));
        try t.expectEqual(cause, call.failure.?.invalid_response);
        try t.expectEqualDeep(errors.KeychainError.fromError(cause), call.failure);
        try state.expectCalls(if (cause == error.KeychainTrueUnavailable) &.{} else &.{.read});
    }
    state.malformed = null;
    state.partial_conversion = true;
    try t.expectError(error.KeychainInvalidAccountEncoding, call.read(a, "k"));
    try state.expectCalls(&.{.read});
}

fn readWithAllocator(allocator: std.mem.Allocator) !void {
    defer fake.state.expectCalls(&.{.read}) catch unreachable;
    var item = (try Keychain.readCredentials(allocator, "k")).?;
    defer item.deinit();
    try t.expectEqualStrings("user", item.username);
    try t.expectEqualStrings("data", item.password);
}

test "apple_keychain synthetic allocation failures unwind all CF inputs, dictionaries and result copies" {
    const state = &fake.state;
    defer state.reset();
    // Key, account, password, query, update attributes, then add attributes.
    for (0..6) |index| {
        state.reset();
        state.fail_at = index;
        try t.expectError(error.OutOfMemory, Keychain.writeCredentials("k", "u", "v"));
        try state.expectCalls(if (index == 5) &.{.update} else &.{});
        try t.expect(state.records[0] == null);
    }
    for (0..4) |index| {
        state.reset();
        state.fail_at = index;
        try t.expectError(error.OutOfMemory, Keychain.writeCredentialsIfNotExists("k", "u", "v"));
        try state.expectCalls(&.{});
    }
    for (0..2) |index| {
        state.reset();
        state.fail_at = index;
        try t.expectError(error.OutOfMemory, Keychain.deleteCredentials("k"));
        try state.expectCalls(&.{});
        state.reset();
        state.fail_at = index;
        try t.expectError(error.OutOfMemory, Keychain.readCredentials(a, "k"));
        try state.expectCalls(&.{});
    }
    state.reset();
    try Keychain.writeCredentials("k", "user", "data");
    try state.expectCalls(&.{ .update, .create });
    try t.checkAllAllocationFailures(a, readWithAllocator, .{});
    try expectItem(Keychain, "k", "user", "data");
}

test "apple_keychain synthetic randomized write, create, read and delete agree with a per-service model" {
    const state = &fake.state;
    defer state.reset();
    var prng = std.Random.DefaultPrng.init(0x8033604e6b36262f);
    const rng = prng.random();
    const services = [_][]const u8{ "", "a", "a\x00b", "🦊" };
    const names = [_][]const u8{ "", "\x00", "Δ", "a\u{301}", "🐾x" };
    const Model = struct { name: []const u8, len: usize, bytes: [256]u8 };
    var expected: [services.len]?Model = @splat(null);
    for (0..1024) |_| {
        const index = rng.uintLessThan(usize, services.len);
        const key = services[index];
        const current = &expected[index];
        var data: [256]u8 = undefined;
        rng.bytes(&data);
        const len = rng.uintLessThan(usize, data.len + 1);
        const name = names[rng.uintLessThan(usize, names.len)];
        switch (rng.uintLessThan(u8, 4)) {
            0 => {
                try Keychain.writeCredentials(key, name, data[0..len]);
                try state.expectCalls(if (current.* == null) &.{ .update, .create } else &.{.update});
                current.* = .{ .name = name, .len = len, .bytes = data };
            },
            1 => {
                const user = if (current.*) |v| v.name else name;
                const added = try Keychain.writeCredentialsIfNotExists(key, user, data[0..len]);
                try state.expectCalls(&.{.create});
                try t.expectEqual(current.* == null, added);
                if (added) current.* = .{ .name = name, .len = len, .bytes = data };
            },
            2 => {
                if (current.* == null) {
                    try t.expectError(error.KeychainDeleteItemNotFound, Keychain.deleteCredentials(key));
                } else {
                    try Keychain.deleteCredentials(key);
                    current.* = null;
                }
                try state.expectCalls(&.{.delete});
            },
            else => {},
        }
        @memset(&data, 0);
        if (current.*) |*v| {
            try expectItem(Keychain, key, v.name, v.bytes[0..v.len]);
        } else {
            try t.expect(try Keychain.readCredentials(a, key) == null);
            try state.expectCalls(&.{.read});
        }
    }
}
