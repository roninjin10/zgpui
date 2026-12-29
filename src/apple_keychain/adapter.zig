//! Synchronous Keychain adapter. Apache-2.0 Zig rewrite of
//! crates/gpui_platform_apple/src/keychain.rs. The tests supply the entire
//! framework boundary at comptime, including object and dictionary operations.

const std = @import("std");
const Allocator = std.mem.Allocator;
const errors = @import("errors.zig");
const KeychainError = errors.KeychainError;

const Schema = enum { generic_password, internet_password };

pub fn Adapter(comptime p: type, comptime api: type, comptime schema: Schema) type {
    return struct {
        const Ref = api.Ref;

        fn checkLength(length: usize) !void {
            if (length > std.math.maxInt(isize)) return error.KeychainValueTooLarge;
        }

        fn string(bytes: []const u8) !Ref {
            try checkLength(bytes.len);
            if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
            return api.string(bytes) orelse error.OutOfMemory;
        }

        fn dictionary(comptime count: usize, keys: [count]Ref, values: [count]Ref) !Ref {
            return api.dictionary(&keys, &values) orelse error.OutOfMemory;
        }

        // Keep account out of the search predicate. Ordinary writes can
        // replace the username, and reads and deletes use only the key.
        fn scopeKeys() [2]Ref {
            return .{ api.kSecClass, switch (schema) {
                .generic_password => api.kSecAttrService,
                .internet_password => api.kSecAttrServer,
            } };
        }

        fn scopeValues(key: Ref) [2]Ref {
            const class = switch (schema) {
                .generic_password => api.kSecClassGenericPassword,
                .internet_password => api.kSecClassInternetPassword,
            };
            return .{ class, key };
        }

        const Input = struct {
            key: Ref,
            account: Ref,
            password: Ref,

            fn init(service: []const u8, username: []const u8, password: []const u8) !Input {
                try checkLength(password.len);
                const key = try string(service);
                errdefer api.CFRelease(key);
                const account = try string(username);
                errdefer api.CFRelease(account);
                const bytes = api.data(password) orelse return error.OutOfMemory;
                return .{ .key = key, .account = account, .password = bytes };
            }

            fn deinit(self: Input) void {
                api.CFRelease(self.password);
                api.CFRelease(self.account);
                api.CFRelease(self.key);
            }

            fn update(self: Input) !i32 {
                const query = try dictionary(2, scopeKeys(), scopeValues(self.key));
                defer api.CFRelease(query);
                const attributes = try dictionary(2, .{ api.kSecAttrAccount, api.kSecValueData }, .{ self.account, self.password });
                defer api.CFRelease(attributes);
                return api.SecItemUpdate(query, attributes);
            }

            fn add(self: Input) !i32 {
                const attributes = try dictionary(
                    4,
                    scopeKeys() ++ [2]Ref{ api.kSecAttrAccount, api.kSecValueData },
                    scopeValues(self.key) ++ [2]Ref{ self.account, self.password },
                );
                defer api.CFRelease(attributes);
                return api.SecItemAdd(attributes, null);
            }
        };

        /// Caller-local diagnostic storage. Each operation resets failure.
        /// Input and allocation errors return directly and leave it null.
        /// One instance per simultaneous call, with no shared mutable state.
        pub const Call = struct {
            failure: ?KeychainError = null,

            fn check(self: *Call, operation: errors.KeychainOperation, status: i32) !void {
                if (KeychainError.fromStatus(operation, status)) |failure| {
                    self.failure = failure;
                    return failure.asError();
                }
            }

            fn invalid(self: *Call, cause: errors.InvalidResponse) errors.InvalidResponse {
                self.failure = .{ .invalid_response = cause };
                return cause;
            }

            /// Update by service and add only if the update found no item.
            /// A competing add after a miss is a create error here.
            pub fn write(self: *Call, service: []const u8, username: []const u8, password: []const u8) !void {
                self.failure = null;
                const input = try Input.init(service, username, password);
                defer input.deinit();
                const status = try input.update();
                if (status == errors.item_not_found) return self.check(.create, try input.add());
                return self.check(.update, status);
            }

            /// A single atomic add. A duplicate service/account pair is the
            /// only status that means an existing value was left intact.
            pub fn create(self: *Call, service: []const u8, username: []const u8, password: []const u8) !bool {
                self.failure = null;
                const input = try Input.init(service, username, password);
                defer input.deinit();
                const status = try input.add();
                if (status == errors.duplicate_item) return false;
                try self.check(.create, status);
                return true;
            }

            /// Read the first matching item. Only errSecItemNotFound is
            /// absence. All fields are copied before the result is released.
            pub fn read(self: *Call, allocator: Allocator, service: []const u8) !?p.Credentials {
                self.failure = null;
                const key = try string(service);
                defer api.CFRelease(key);
                const yes = api.kCFBooleanTrue orelse return self.invalid(error.KeychainTrueUnavailable);
                const query = try dictionary(
                    4,
                    scopeKeys() ++ [2]Ref{ api.kSecReturnAttributes, api.kSecReturnData },
                    scopeValues(key) ++ [2]Ref{ yes, yes },
                );
                defer api.CFRelease(query);

                var result: ?Ref = null;
                const status = api.SecItemCopyMatching(query, &result);
                defer if (result) |owned| api.CFRelease(owned);
                if (status == errors.item_not_found) return null;
                try self.check(.read, status);
                const item = result orelse return self.invalid(error.KeychainNoItem);
                if (api.CFGetTypeID(item) != api.CFDictionaryGetTypeID())
                    return self.invalid(error.KeychainNotDictionary);
                const account = api.CFDictionaryGetValue(item, api.kSecAttrAccount) orelse
                    return self.invalid(error.KeychainMissingAccount);
                if (api.CFGetTypeID(account) != api.CFStringGetTypeID())
                    return self.invalid(error.KeychainAccountNotString);
                const password = api.CFDictionaryGetValue(item, api.kSecValueData) orelse
                    return self.invalid(error.KeychainMissingPassword);
                if (api.CFGetTypeID(password) != api.CFDataGetTypeID())
                    return self.invalid(error.KeychainPasswordNotData);

                const length = api.CFDataGetLength(password);
                if (length < 0) return self.invalid(error.KeychainInvalidDataLength);
                const bytes = if (length == 0) &.{} else blk: {
                    const ptr = api.CFDataGetBytePtr(password) orelse return self.invalid(error.KeychainMissingDataBytes);
                    break :blk ptr[0..@intCast(length)];
                };
                const name = try self.copyAccount(allocator, account);
                errdefer allocator.free(name);
                return .{ .allocator = allocator, .username = name, .password = try allocator.dupe(u8, bytes) };
            }

            fn copyAccount(self: *Call, allocator: Allocator, account: Ref) ![]u8 {
                const units = api.CFStringGetLength(account);
                if (units == 0) return allocator.alloc(u8, 0);
                var length: isize = 0;
                if (units < 0 or api.getBytes(account, units, null, &length) != units or length <= 0)
                    return self.invalid(error.KeychainInvalidAccountEncoding);
                const name = try allocator.alloc(u8, @intCast(length));
                errdefer allocator.free(name);
                var written: isize = 0;
                if (api.getBytes(account, units, name, &written) != units or written != length)
                    return self.invalid(error.KeychainInvalidAccountEncoding);
                return name;
            }

            /// Preserve deletion failures, including errSecItemNotFound.
            pub fn delete(self: *Call, service: []const u8) !void {
                self.failure = null;
                const key = try string(service);
                defer api.CFRelease(key);
                const query = try dictionary(2, scopeKeys(), scopeValues(key));
                defer api.CFRelease(query);
                try self.check(.delete, api.SecItemDelete(query));
            }
        };

        /// Replace credentials for this key, creating them if absent.
        pub fn writeCredentials(service: []const u8, username: []const u8, password: []const u8) !void {
            var call: Call = .{};
            return call.write(service, username, password);
        }

        /// Atomically create an item. False means this pair already exists.
        pub fn writeCredentialsIfNotExists(service: []const u8, username: []const u8, password: []const u8) !bool {
            var call: Call = .{};
            return call.create(service, username, password);
        }

        /// Transfer an owned credential, or null when the key is absent.
        pub fn readCredentials(allocator: Allocator, service: []const u8) !?p.Credentials {
            var call: Call = .{};
            return call.read(allocator, service);
        }

        /// Delete by service. Missing items are errors.
        pub fn deleteCredentials(service: []const u8) !void {
            var call: Call = .{};
            return call.delete(service);
        }
    };
}
