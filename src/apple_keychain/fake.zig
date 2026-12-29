//! In-memory Security and Core Foundation test double for the Apache-2.0
//! Zig rewrite of crates/gpui_platform_apple/src/keychain.rs. No system APIs.

const std = @import("std");
const assert = std.debug.assert;
const errors = @import("errors.zig");
const Operation = errors.KeychainOperation;
const eql = std.mem.eql;

pub const Ref = *const Object;
const Symbol = enum { class, generic, internet, service, server, account, data, attributes, return_data, yes };
const Object = union(enum) {
    symbol: Symbol,
    string: []const u8,
    data: []const u8,
    dict: struct {
        len: usize,
        keys: [4]Ref = undefined,
        values: [4]Ref = undefined,
    },
};
pub const kSecClass: Ref = &.{ .symbol = .class };
pub const kSecClassGenericPassword: Ref = &.{ .symbol = .generic };
pub const kSecClassInternetPassword: Ref = &.{ .symbol = .internet };
pub const kSecAttrService: Ref = &.{ .symbol = .service };
pub const kSecAttrServer: Ref = &.{ .symbol = .server };
pub const kSecAttrAccount: Ref = &.{ .symbol = .account };
pub const kSecValueData: Ref = &.{ .symbol = .data };
pub const kSecReturnAttributes: Ref = &.{ .symbol = .attributes };
pub const kSecReturnData: Ref = &.{ .symbol = .return_data };
const yes: Ref = &.{ .symbol = .yes };
pub threadlocal var kCFBooleanTrue: ?Ref = yes;

// Bounded storage keeps records independent from both caller buffers and
// temporary framework handles, without a second allocator in failure tests.
const Field = struct {
    bytes: [256]u8 = undefined,
    len: usize = 0,

    fn copy(src: []const u8) Field {
        var field: Field = .{ .len = src.len };
        @memcpy(field.bytes[0..src.len], src);
        return field;
    }

    fn slice(self: *const Field) []const u8 {
        return self.bytes[0..self.len];
    }
};

const Record = struct {
    class: Ref,
    key: Field,
    account: Field,
    password: Field,

    fn matches(self: *const Record, scope: Scope) bool {
        return self.class == scope.class and eql(u8, self.key.slice(), scope.key);
    }
};

pub const State = struct {
    records: [8]?Record = @splat(null),
    // Override just one operation, so an update miss can still reach add.
    force: ?struct { operation: Operation, status: i32 } = null,
    malformed: ?errors.InvalidResponse = null,
    partial_conversion: bool = false,
    result_on_error: bool = false,
    account: Object = undefined,
    password: Object = undefined,
    calls: [4]Operation = undefined,
    count: usize = 0,
    live: usize = 0,
    fail_at: ?usize = null,
    allocations: usize = 0,

    pub fn reset(self: *State) void {
        assert(self.live == 0);
        self.* = .{};
        kCFBooleanTrue = yes;
    }

    pub fn expectCalls(self: *State, expected: []const Operation) !void {
        try std.testing.expectEqualSlices(Operation, expected, self.calls[0..self.count]);
        try std.testing.expectEqual(0, self.live);
        self.count = 0;
    }

    fn record(self: *State, operation: Operation) ?i32 {
        self.calls[self.count] = operation;
        self.count += 1;
        if (self.force) |f| if (f.operation == operation) return f.status;
        return null;
    }

    fn hasFault(self: *const State, cause: errors.InvalidResponse) bool {
        return (self.malformed orelse return false) == cause;
    }
};

pub threadlocal var state: State = .{};

fn owned(value: Object) ?Ref {
    const index = state.allocations;
    state.allocations += 1;
    if (state.fail_at == index) return null;
    const ptr = std.testing.allocator.create(Object) catch @panic("test allocator exhausted");
    state.live += 1;
    ptr.* = value;
    return ptr;
}

pub fn CFRelease(value: Ref) void {
    state.live -= 1;
    std.testing.allocator.destroy(@constCast(value));
}

pub fn string(bytes: []const u8) ?Ref {
    return owned(.{ .string = bytes });
}

pub fn data(bytes: []const u8) ?Ref {
    return owned(.{ .data = bytes });
}

pub fn dictionary(keys: []const Ref, values: []const Ref) ?Ref {
    assert(keys.len == values.len);
    var obj: Object = .{ .dict = .{ .len = keys.len } };
    @memcpy(obj.dict.keys[0..keys.len], keys);
    @memcpy(obj.dict.values[0..keys.len], values);
    return owned(obj);
}

pub fn CFDictionaryGetValue(dict: Ref, key: Ref) ?Ref {
    for (dict.dict.keys[0..dict.dict.len], 0..) |k, i| {
        if (k == key) return dict.dict.values[i];
    }
    return null;
}

pub fn CFGetTypeID(obj: Ref) usize {
    return switch (obj.*) {
        .symbol => 0,
        .dict => CFDictionaryGetTypeID(),
        .string => CFStringGetTypeID(),
        .data => CFDataGetTypeID(),
    };
}
pub fn CFDictionaryGetTypeID() usize {
    return 1;
}
pub fn CFStringGetTypeID() usize {
    return 2;
}
pub fn CFDataGetTypeID() usize {
    return 3;
}

pub fn CFStringGetLength(obj: Ref) isize {
    return @intCast(std.unicode.calcUtf16LeLen(obj.string) catch unreachable);
}

pub fn getBytes(obj: Ref, units: isize, buffer: ?[]u8, used: *isize) isize {
    assert(units == CFStringGetLength(obj));
    used.* = @intCast(obj.string.len);
    if (buffer) |dest| {
        @memcpy(dest, obj.string);
        if (state.partial_conversion) used.* -= 1;
    } else if (state.hasFault(error.KeychainInvalidAccountEncoding)) return units - 1;
    return units;
}

pub fn CFDataGetLength(obj: Ref) isize {
    if (state.hasFault(error.KeychainInvalidDataLength)) return -1;
    return @intCast(obj.data.len);
}

pub fn CFDataGetBytePtr(obj: Ref) ?[*]const u8 {
    if (state.hasFault(error.KeychainMissingDataBytes) or obj.data.len == 0) return null;
    return obj.data.ptr;
}

const Scope = struct {
    class: Ref,
    key: []const u8,

    fn parse(dict: Ref, expected_count: usize) Scope {
        assert(dict.dict.len == expected_count);
        const class = CFDictionaryGetValue(dict, kSecClass).?;
        const attr = switch (class.symbol) {
            .generic => kSecAttrService,
            .internet => kSecAttrServer,
            else => unreachable,
        };
        return .{ .class = class, .key = CFDictionaryGetValue(dict, attr).?.string };
    }
};

pub fn SecItemUpdate(query: Ref, attributes: Ref) i32 {
    const scope = Scope.parse(query, 2);
    assert(attributes.dict.len == 2);
    const account = CFDictionaryGetValue(attributes, kSecAttrAccount).?.string;
    const password = CFDictionaryGetValue(attributes, kSecValueData).?.data;
    if (state.record(.update)) |status| return status;
    var match: ?*Record = null;
    for (&state.records) |*slot| {
        const item = if (slot.*) |*v| v else continue;
        if (!item.matches(scope)) continue;
        if (match != null) return errors.duplicate_item;
        match = item;
    }
    const item = match orelse return errors.item_not_found;
    item.account = .copy(account);
    item.password = .copy(password);
    return errors.success;
}

pub fn SecItemAdd(attributes: Ref, result: ?*?Ref) i32 {
    assert(result == null);
    const scope = Scope.parse(attributes, 4);
    const account = CFDictionaryGetValue(attributes, kSecAttrAccount).?.string;
    const password = CFDictionaryGetValue(attributes, kSecValueData).?.data;
    if (state.record(.create)) |status| return status;
    var free: ?*?Record = null;
    for (&state.records) |*slot| {
        if (slot.*) |*item| {
            if (item.matches(scope) and eql(u8, item.account.slice(), account)) return errors.duplicate_item;
        } else if (free == null) free = slot;
    }
    free.?.* = .{ .class = scope.class, .key = .copy(scope.key), .account = .copy(account), .password = .copy(password) };
    return errors.success;
}

pub fn SecItemCopyMatching(query: Ref, result: *?Ref) i32 {
    assert(result.* == null);
    const scope = Scope.parse(query, 4);
    assert(CFDictionaryGetValue(query, kSecReturnAttributes) == yes);
    assert(CFDictionaryGetValue(query, kSecReturnData) == yes);
    if (state.record(.read)) |status| {
        if (state.result_on_error) result.* = data("unexpected");
        return status;
    }
    for (&state.records) |*slot| {
        const item = if (slot.*) |*v| v else continue;
        if (!item.matches(scope)) continue;
        state.account = .{ .string = item.account.slice() };
        state.password = .{ .data = item.password.slice() };
        const name: Ref = &state.account;
        const bytes: Ref = &state.password;
        result.* = if (state.malformed) |cause| switch (cause) {
            error.KeychainNoItem => null,
            error.KeychainNotDictionary => data("other"),
            error.KeychainMissingAccount => dictionary(&.{kSecValueData}, &.{bytes}),
            error.KeychainAccountNotString => dictionary(&.{kSecAttrAccount}, &.{bytes}),
            error.KeychainMissingPassword => dictionary(&.{kSecAttrAccount}, &.{name}),
            error.KeychainPasswordNotData => dictionary(&.{ kSecAttrAccount, kSecValueData }, &.{ name, name }),
            else => dictionary(&.{ kSecAttrAccount, kSecValueData }, &.{ name, bytes }),
        } else dictionary(&.{ kSecAttrAccount, kSecValueData }, &.{ name, bytes });
        return errors.success;
    }
    return errors.item_not_found;
}

pub fn SecItemDelete(query: Ref) i32 {
    const scope = Scope.parse(query, 2);
    if (state.record(.delete)) |status| return status;
    var status: i32 = errors.item_not_found;
    for (&state.records) |*slot| {
        if (slot.*) |*item| {
            if (item.matches(scope)) {
                slot.* = null;
                status = errors.success;
            }
        }
    }
    return status;
}
