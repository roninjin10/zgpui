//! 64-bit Fx hashing for the Apache-2.0 Zig rewrite of GPUI's
//! crates/gpui/src/asset_cache.rs. Uses the rustc-hash 2.1.4 word and
//! byte folding also used for element paths in src/element/id.zig.
const std = @import("std");

pub const Fx = struct {
    state: u64 = 0,
    pub fn word(self: *Fx, value: u64) void {
        self.state = (self.state +% value) *% 0xf1357aea2e62a9c5;
    }

    fn mix(a: u64, b: u64) u64 {
        const product = @as(u128, a) * b;
        return @truncate(product ^ (product >> 64));
    }

    fn foldBytes(self: *Fx, data: []const u8) void {
        var a: u64 = 0x243f6a8885a308d3;
        var b: u64 = 0x13198a2e03707344;
        const n = data.len;
        if (n > 16) {
            var i: usize = 0;
            while (i + 16 < n) : (i += 16) {
                const x = std.mem.readInt(u64, data[i..][0..8], .little);
                const y = std.mem.readInt(u64, data[i + 8 ..][0..8], .little);
                const next = mix(a ^ x, 0xa4093822299f31d0 ^ y);
                a = b;
                b = next;
            }
            a ^= std.mem.readInt(u64, data[n - 16 ..][0..8], .little);
            b ^= std.mem.readInt(u64, data[n - 8 ..][0..8], .little);
        } else if (n >= 8) {
            a ^= std.mem.readInt(u64, data[0..8], .little);
            b ^= std.mem.readInt(u64, data[n - 8 ..][0..8], .little);
        } else if (n >= 4) {
            a ^= std.mem.readInt(u32, data[0..4], .little);
            b ^= std.mem.readInt(u32, data[n - 4 ..][0..4], .little);
        } else if (n > 0) {
            a ^= data[0];
            b ^= (@as(u64, data[n - 1]) << 8) | data[n / 2];
        }
        self.word(mix(a, b) ^ n);
    }

    pub fn string(self: *Fx, value: []const u8) void {
        self.foldBytes(value);
        self.word(0xff);
    }

    /// Rust Path::hash on POSIX skips redundant separators and internal
    /// dots. Component lengths are folded separately to delimit the bytes.
    pub fn path(self: *Fx, bytes: []const u8) void {
        var chunks: u64 = 0;
        var components = std.mem.splitScalar(u8, bytes, '/');
        var first = true;
        while (components.next()) |part| {
            defer first = false;
            if (part.len == 0 or (!first and std.mem.eql(u8, part, "."))) continue;
            chunks = std.math.rotr(u64, chunks +% part.len, 2);
            self.foldBytes(part);
        }
        self.word(chunks);
    }

    pub fn update(self: *Fx, bytes: []const u8) void {
        self.foldBytes(bytes);
    }
    pub fn final(self: Fx) u64 {
        return std.math.rotl(u64, self.state, 26);
    }
};
