//! Status handling for the Apache-2.0 Zig rewrite of
//! crates/gpui_platform_apple/src/keychain.rs.

const std = @import("std");

pub const success = 0;
pub const user_canceled = -128;
pub const duplicate_item = -25299;
pub const item_not_found = -25300;

pub const KeychainOperation = enum {
    read,
    update,
    create,
    delete,

    fn name(self: KeychainOperation) []const u8 {
        return switch (self) {
            .read => "Read",
            .update => "Update",
            .create => "Create",
            .delete => "Delete",
        };
    }
};

pub const InvalidResponse = error{
    KeychainTrueUnavailable,
    KeychainNoItem,
    KeychainNotDictionary,
    KeychainMissingAccount,
    KeychainAccountNotString,
    KeychainMissingPassword,
    KeychainPasswordNotData,
    KeychainInvalidAccountEncoding,
    KeychainInvalidDataLength,
    KeychainMissingDataBytes,
};

fn reason(cause: InvalidResponse) []const u8 {
    return switch (cause) {
        error.KeychainTrueUnavailable => "Core Foundation true value unavailable",
        error.KeychainNoItem => "keychain returned no item",
        error.KeychainNotDictionary => "keychain item was not a dictionary",
        error.KeychainMissingAccount => "account was missing from keychain item",
        error.KeychainAccountNotString => "account was not a string",
        error.KeychainMissingPassword => "password was missing from keychain item",
        error.KeychainPasswordNotData => "password was not data",
        error.KeychainInvalidAccountEncoding => "account could not be converted to UTF-8",
        error.KeychainInvalidDataLength => "password had an invalid data length",
        error.KeychainMissingDataBytes => "password data had no bytes",
    };
}

// SecBase.h. Give common statuses distinct, operation-specific Zig errors so
// a blocking job can carry their full meaning to another thread via anyerror.
const statuses = [_]struct { code: i32, suffix: []const u8 }{
    .{ .code = user_canceled, .suffix = "UserCanceled" },
    .{ .code = -50, .suffix = "Param" },
    .{ .code = -108, .suffix = "Allocate" },
    .{ .code = -25291, .suffix = "NotAvailable" },
    .{ .code = -25292, .suffix = "ReadOnly" },
    .{ .code = -25293, .suffix = "AuthFailed" },
    .{ .code = duplicate_item, .suffix = "DuplicateItem" },
    .{ .code = item_not_found, .suffix = "ItemNotFound" },
    .{ .code = -25308, .suffix = "InteractionNotAllowed" },
    .{ .code = -26275, .suffix = "Decode" },
    .{ .code = -34018, .suffix = "MissingEntitlement" },
};

fn codeFor(comptime operation: KeychainOperation, comptime suffix: []const u8) anyerror {
    return @field(anyerror, "Keychain" ++ operation.name() ++ suffix);
}

/// Contains no borrowed arguments or native objects. Copy across threads
/// when an application needs the exact OSStatus for an unrecognized error.
pub const KeychainError = union(enum) {
    user_canceled: KeychainOperation,
    security: struct { operation: KeychainOperation, status: i32 },
    invalid_response: InvalidResponse,

    pub fn fromStatus(operation: KeychainOperation, status: i32) ?KeychainError {
        return switch (status) {
            success => null,
            user_canceled => .{ .user_canceled = operation },
            else => .{ .security = .{ .operation = operation, .status = status } },
        };
    }

    /// Recover the diagnostic from a platform task error. Unrecognized
    /// OSStatus values propagate as Keychain{Operation}Security and require
    /// Call.failure for the original number. Local allocator/input errors
    /// and other unrelated errors also return null here.
    pub fn fromError(err: anyerror) ?KeychainError {
        inline for (comptime std.meta.fieldNames(InvalidResponse)) |name| {
            const invalid = @field(InvalidResponse, name);
            if (err == invalid) return .{ .invalid_response = invalid };
        }
        inline for (std.enums.values(KeychainOperation)) |op| {
            inline for (statuses) |s| {
                if (err == codeFor(op, s.suffix)) return fromStatus(op, s.code);
            }
        }
        return null;
    }

    pub fn asError(self: KeychainError) anyerror {
        switch (self) {
            .invalid_response => |cause| return cause,
            .user_canceled => |op| switch (op) {
                inline else => |operation| return codeFor(operation, "UserCanceled"),
            },
            .security => |failure| switch (failure.operation) {
                inline else => |operation| {
                    inline for (statuses) |s| {
                        if (failure.status == s.code) return codeFor(operation, s.suffix);
                    }
                    return codeFor(operation, "Security");
                },
            },
        }
    }

    pub fn format(self: KeychainError, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .user_canceled => try writer.writeAll("Keychain access was cancelled."),
            .security => |v| try writer.print("keychain {s} failed with OSStatus {d}", .{ v.operation.name(), v.status }),
            .invalid_response => |cause| try writer.print("invalid keychain response: {s}", .{reason(cause)}),
        }
    }
};

test "apple_keychain synthetic platform errors round-trip across the anyerror boundary" {
    const t = std.testing;
    for (std.enums.values(KeychainOperation)) |op| {
        try t.expect(KeychainError.fromStatus(op, success) == null);
        for (statuses) |s| {
            const failure = KeychainError.fromStatus(op, s.code).?;
            try t.expectEqualDeep(failure, KeychainError.fromError(failure.asError()).?);
        }
    }
    try t.expect(KeychainError.fromError(error.OutOfMemory) == null);
    var buf: [128]u8 = undefined;
    try t.expectEqualStrings("keychain Update failed with OSStatus -25293", try std.fmt.bufPrint(&buf, "{f}", .{KeychainError.fromError(error.KeychainUpdateAuthFailed).?}));
    try t.expectEqualStrings("Keychain access was cancelled.", try std.fmt.bufPrint(&buf, "{f}", .{KeychainError.fromError(error.KeychainReadUserCanceled).?}));
    try t.expectEqualStrings("invalid keychain response: password was not data", try std.fmt.bufPrint(&buf, "{f}", .{KeychainError.fromError(error.KeychainPasswordNotData).?}));
}
