//! Apple application credential storage. Zig rewrite under Apache-2.0 of
//! zed-industries/gpui crates/gpui_platform_apple/src/keychain.rs at
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Pass apple_keychain.store to MacPlatform.init. This is equivalent to
//! macos_platform.CredentialStore(platform).from(apple_keychain). For a
//! different platform use CredentialStore(p).from(Keychain(p)). Link with
//! -lc -framework Security -framework CoreFoundation on macOS and iOS.
//!
//! The default uses generic passwords and an application-supplied service.
//! Use a stable, non-secret, application-specific key. InternetKeychain(p)
//! selects GPUI's original internet-password/server schema explicitly. A
//! call only operates on the selected class, with no cross-class fallback.
//!
//! These synchronous functions belong on a blocking worker. Service and
//! username must be UTF-8. Passwords are arbitrary bytes. All arguments are
//! borrowed for the call. A read returns the first match, owned by the caller
//! until Credentials.deinit. Update and delete match by service alone. Only
//! atomic creation checks the service/account pair. Use KeychainError.fromError
//! for common platform errors and Call.failure for any native OSStatus.

const adapter = @import("apple_keychain/adapter.zig");
const native = @import("apple_keychain/native.zig");
const errors = @import("apple_keychain/errors.zig");
const platform = @import("platform.zig");

pub const KeychainOperation = errors.KeychainOperation;
pub const KeychainError = errors.KeychainError;
pub const InvalidResponse = errors.InvalidResponse;

/// Adapter for application-defined generic password services.
pub fn Keychain(comptime p: type) type {
    return adapter.Adapter(p, native, .generic_password);
}

/// Adapter for applications using upstream GPUI's server-based records.
pub fn InternetKeychain(comptime p: type) type {
    return adapter.Adapter(p, native, .internet_password);
}

pub const Call = Keychain(platform).Call;
pub const writeCredentials = Keychain(platform).writeCredentials;
pub const writeCredentialsIfNotExists = Keychain(platform).writeCredentialsIfNotExists;
pub const readCredentials = Keychain(platform).readCredentials;
pub const deleteCredentials = Keychain(platform).deleteCredentials;

/// Ready-to-use credential store for this project's platform module.
pub const store = @import("macos_platform/credentials.zig").Store(platform).from(@This());

/// Same contract, explicitly selecting the upstream internet-password class.
pub const internet_store: @TypeOf(store) = .from(InternetKeychain(platform));

test {
    _ = @import("apple_keychain/tests.zig");
}
