//! Typed, synchronous browser operations. All spans are borrowed for the
//! duration of call. The host copies data before starting asynchronous work.
//! Completion events use positive IDs, never pointers into deallocated WASM.
const std = @import("std");
const builtin = @import("builtin");
pub const wasm = builtin.cpu.arch.isWasm();
pub const Op = enum(u32) {
    now = 1,
    log,
    random,
    environment,
    snapshot,
    attach,
    detach,
    raf,
    resize,
    focus,
    title,
    fullscreen,
    url,
    cursor,
    alert,
    schedule = 20,
    cancel,
    idle_remaining,
    hold_height,
    restore_height,
    ime = 30,
    config,
    mirror,
    sync,
    measure,
    raster,
    font_add,
    font_remove,
    shape,
    clipboard_read = 40,
    clipboard_write,
    clipboard_cancel,
    fetch_init = 50,
    fetch_header,
    fetch_start,
    fetch_resume,
    fetch_cancel,
    render_init = 60,
    render_close,
    render_size,
    render_begin,
    render_end,
    render_quad,
    render_path,
    render_sprite,
    render_shadow,
    render_line,
    render_surface,
    presented,
    render_curves,
    render_tile,
    render_info,
    render_opaque,
    worker_count = 80,
    worker_request,
};
pub const Event = enum(u32) {
    job = 1,
    frame,
    viewport,
    focus,
    visibility,
    appearance,
    fullscreen,
    hover,
    close,
    restore_cursor,
    redraw,
    fonts_changed,
    down = 20,
    up,
    motion,
    leave,
    cancel,
    wheel,
    key_down,
    key_up,
    enter,
    touch_end,
    input = 40,
    before,
    selection,
    composition_start,
    composition_update,
    composition_end,
    paste,
    sync,
    clip_text = 50,
    clip_image,
    clip_complete,
    headers = 60,
    chunk,
    fetch_end,
};
pub const Packet = struct {
    id: u32 = 0,
    flags: u32 = 0,
    x: f64 = 0,
    y: f64 = 0,
    w: f64 = 0,
    h: f64 = 0,
    time: f64 = 0,
    extra: f64 = 0,
    text: []const u8 = "",
    data: []const u8 = "",
    out: []u8 = &.{},
};
extern "gpui" fn host(op: u32, id: u32, flags: u32, x: f64, y: f64, w: f64, h: f64, time: f64, extra: f64, text: [*]const u8, text_len: usize, data: [*]const u8, data_len: usize, out: [*]u8, out_len: usize) f64;
pub const Host = struct {
    context: ?*anyopaque = null,
    invoke: ?*const fn (?*anyopaque, Op, Packet) f64 = null,
    pub fn call(self: Host, op: Op, p: Packet) f64 {
        if (self.invoke) |cb| return cb(self.context, op, p);
        if (comptime wasm) return host(@backingInt(op), p.id, p.flags, p.x, p.y, p.w, p.h, p.time, p.extra, p.text.ptr, p.text.len, p.data.ptr, p.data.len, p.out.ptr, p.out.len);
        return 0;
    }
    pub fn send(self: Host, op: Op, packet: Packet) void {
        _ = self.call(op, packet);
    }
    pub fn now(self: Host) std.Io.Timestamp {
        return timestamp(self.call(.now, .{}));
    }
};
pub fn timestamp(ms: f64) std.Io.Timestamp {
    return .{ .nanoseconds = @intFromFloat(std.math.clamp(ms, 0, 1e18) * 1e6) };
}
pub fn f(n: f64) f32 {
    return @floatCast(n);
}
pub fn receive(comptime T: type, id: u32) ?T {
    return std.enums.fromInt(T, id);
}
