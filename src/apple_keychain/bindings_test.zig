//! Compile-only contract check for the Apache-2.0 Zig rewrite of
//! crates/gpui_platform_apple/src/keychain.rs. Keep the real platform and
//! native symbols out of the portable test binary. From the checkout run
//! zig test -j2 -fno-emit-bin --dep keychain -Mroot=src/apple_keychain/bindings_test.zig -Mkeychain=src/apple_keychain.zig

const std = @import("std");
const keychain = @import("keychain");

test "both native schemas bind all four project CredentialStore functions" {
    std.mem.doNotOptimizeAway(keychain.store);
    std.mem.doNotOptimizeAway(keychain.internet_store);
}
