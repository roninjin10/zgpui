//! WindowPointer integration for the Zig rewrite under Apache-2.0 of
//! crates/gpui/src/window/frame_records.rs (zed-industries/gpui 8033604e6b36).

/// Supply the window_pointer module and call frame.bindPointer(&pointer.frame).
/// Keep registering callbacks on WindowPointer. Each cached pass captures its
/// exact range, so replay preserves private reference-counted registrations,
/// native indices and parent/child interleaving without exposing callback data.
/// Direct record users can also wrap owned registrations in the types below.
pub fn PointerPayloads(comptime pointer: type, comptime Handler: type, comptime E: type) type {
    return struct {
        pub const PointerRecord = pointer.PointerRecord;
        pub const Hitbox = pointer.Hitbox;
        pub const InputHandler = Handler;
        pub const Element = E;
        pub const MouseListener = struct {
            listener: pointer.MouseListener,
            hitbox: ?Hitbox = null,
            pub fn deinit(self: *@This()) void {
                if (self.listener.release) |release| release(self.listener.context);
            }
        };
        pub const TooltipRequest = struct {
            request: pointer.TooltipRequest,
            pub fn deinit(self: *@This()) void {
                const tip = self.request.tooltip;
                if (tip.release) |release| release(tip.context);
            }
        };
    };
}
