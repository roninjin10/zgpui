//! Zig rewrite under Apache-2.0 of crates/gpui_platform_windows/src/wrapper.rs.
//! An HWND is a transferable integer handle. Copying it never extends its lifetime.
pub const SafeHwnd = struct {
    raw: usize,

    pub fn init(hwnd: usize) SafeHwnd {
        return .{ .raw = hwnd };
    }

    pub fn asRaw(self: SafeHwnd) usize {
        return self.raw;
    }
};
