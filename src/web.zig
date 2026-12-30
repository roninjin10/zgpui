//! One-canvas browser platform, ported from zed-industries/gpui
//! crates/gpui_platform_web at 8033604e6b36262fd4548998ff5d0091d824ff37.
//! Apache-2.0. See web/README.md for embedding and ownership.
pub const canvas_fallback = @import("web/canvas_fallback.zig");
pub const CanvasFontFallback = canvas_fallback.CanvasFontFallback;
pub const classifyCanvasFallback = canvas_fallback.classifyCanvasFallback;
pub const WebTextSystem = @import("web/text_system.zig").WebTextSystem;
pub const WebDispatcher = @import("web/dispatcher.zig").WebDispatcher;
pub const WebDisplay = @import("web/display.zig").WebDisplay;
pub const WebKeyboardLayout = @import("web/keyboard.zig").WebKeyboardLayout;
pub const WebViewport = @import("web/viewport.zig").WebViewport;
pub const ImeMirror = @import("web/ime_mirror.zig").ImeMirror;
pub const FetchHttpClient = @import("web/http_client.zig").FetchHttpClient;
pub const FetchStream = @import("web/http_client.zig").Stream;
pub const FetchCredentials = @import("web/http_client.zig").FetchCredentials;
pub const logging = @import("web/logging.zig");
pub const initLogging = logging.initLogging;
pub const event_translation = @import("web/event_translation.zig");
pub const WebBackendPreference = @import("web/renderer.zig").WebBackendPreference;
pub const WebWindow = @import("web/window.zig").WebWindow;
pub const WebPlatform = @import("web/platform.zig").WebPlatform;
pub const WebWindowError = @import("web/platform.zig").WebWindowError;
pub const Options = @import("web/platform.zig").Options;
pub const host = @import("web/host.zig");
test {
    _ = canvas_fallback;
    _ = WebTextSystem;
    _ = WebDispatcher;
    _ = WebDisplay;
    _ = WebViewport;
    _ = ImeMirror;
    _ = FetchHttpClient;
    _ = event_translation;
    _ = @import("web/clipboard_image.zig");
    _ = @import("web/tests.zig");
}
pub const entry = @import("web/entry.zig");
