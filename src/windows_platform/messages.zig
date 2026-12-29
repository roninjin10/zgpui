//! Zig rewrite under Apache-2.0 of crates/gpui_platform_windows/src/messages.rs.
//! The platform and top-level windows share these values and the WPARAM token.
pub const WM_GPUI_REFRESH_CURSOR = 0x401;
pub const WM_GPUI_TASK_DISPATCHED_ON_MAIN_THREAD = 0x402;
pub const WM_GPUI_DOCK_MENU_ACTION = 0x403;
pub const WM_GPUI_FORCE_UPDATE_WINDOW = 0x404;
pub const WM_GPUI_KEYBOARD_LAYOUT_CHANGED = 0x405;
pub const WM_GPUI_GPU_DEVICE_LOST = 0x406;
pub const WM_GPUI_PRESENTABILITY_CHANGED = 0x407;
pub const WM_GPUI_START_EXTERNAL_DRAG = 0x408;
pub const WM_GPUI_SHOW_WINDOW_MENU = 0x409;
pub const WM_GPUI_START_WINDOW_DRAG = 0x40a;
