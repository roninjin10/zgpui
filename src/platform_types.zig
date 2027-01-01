//! Platform values and configuration. Zig rewrite under Apache-2.0 of
//! crates/gpui/src/platform.rs and its app_menu, deprecated, layer_shell
//! and popup modules in zed-industries/gpui at 8033604e6b36262fd4548998ff5d0091d824ff37.
//! No backend or native window is required. The host supplies display
//! snapshots, generation-aware window IDs and callbacks at the boundaries.

const std = @import("std");
const keyboard = @import("keystroke.zig");
const environment = @import("platform_types/environment.zig");
const display = @import("platform_types/display.zig");
const window = @import("platform_types/window.zig");
const buttons = @import("platform_types/buttons.zig");
const frame = @import("platform_types/frame.zig");
const dialogs = @import("platform_types/dialogs.zig");
const services = @import("platform_types/services.zig");
pub const deprecated = @import("platform_types/deprecated.zig");
pub const app_menu = @import("menu.zig");

pub const MenuRole = app_menu.MenuRole;
pub const Menu = app_menu.Menu;
pub const MenuItem = app_menu.MenuItem;
pub const MenuCommandState = app_menu.MenuCommandState;
pub const OsMenu = app_menu.OsMenu;
pub const OsAction = app_menu.OsAction;
pub const SystemMenuType = app_menu.SystemMenuType;
pub const OwnedMenu = app_menu.OwnedMenu;
pub const OwnedMenuItem = app_menu.OwnedMenuItem;
pub const OwnedOsMenu = app_menu.OwnedOsMenu;
pub const initAppMenus = app_menu.initAppMenus;
pub const AppMenuCallbacks = app_menu.AppMenuCallbacks;

pub const ActivationPolicy = services.ActivationPolicy;
pub const PowerMode = services.PowerMode;
pub const ThermalState = services.ThermalState;
pub const ActivityGuard = services.ActivityGuard;
pub const AppLifecyclePhase = services.AppLifecyclePhase;
pub const A11yCallbacks = services.A11yCallbacks;
pub const DrawOutcome = services.DrawOutcome;
pub const HeadlessRendererFn = services.HeadlessRendererFn;
pub const HeadlessRendererFactory = services.HeadlessRendererFactory;
pub const GpuStats = services.GpuStats;
pub const GpuStatsUnsupported = services.GpuStatsUnsupported;
pub const gpu_stats_unsupported_message = services.gpu_stats_unsupported_message;
pub const TasksIncluded = services.TasksIncluded;
pub const TimerResolutionGuard = services.TimerResolutionGuard;
pub const RunnableVariant = services.RunnableVariant;

pub const PromptButton = dialogs.PromptButton;
pub const PromptLevel = dialogs.PromptLevel;
pub const PathPromptOptions = dialogs.PathPromptOptions;
pub const SystemNotification = dialogs.SystemNotification;
pub const SystemNotificationAction = dialogs.SystemNotificationAction;
pub const SystemNotificationResponse = dialogs.SystemNotificationResponse;

pub const GraphicalEnvironment = environment.GraphicalEnvironment;
pub const GraphicalEnvironmentFor = environment.GraphicalEnvironmentFor;
pub const WindowingModes = environment.WindowingModes;
pub const WindowingRequest = environment.WindowingRequest;
pub const WindowingRequestFor = environment.WindowingRequestFor;
pub const layer_shell = @import("platform_types/layer_shell.zig");
pub const popup = @import("platform_types/popup.zig");

pub const PlatformInfo = keyboard.PlatformInfo;
pub const PlatformTarget = keyboard.PlatformTarget;
pub const OperatingSystem = keyboard.OperatingSystem;

pub const DisplayId = display.DisplayId;
pub const DisplayInfo = display.DisplayInfo;
pub const DisplaySet = display.DisplaySet;
pub const DisplayChanges = display.DisplayChanges;
pub const DisplayEvent = display.DisplayEvent;
pub const DEFAULT_WINDOW_SIZE = display.DEFAULT_WINDOW_SIZE;
pub const centered = display.centered;
pub const maximized = display.maximized;
pub const refreshIntervalFromHz = display.refreshIntervalFromHz;
pub const checkedRefreshIntervalFromHz = display.checkedRefreshIntervalFromHz;

pub const WindowId = popup.WindowId;
pub const WindowVisibility = window.WindowVisibility;
pub const ResizeEdge = window.ResizeEdge;
pub const WindowDecorations = window.WindowDecorations;
pub const Decorations = window.Decorations;
pub const WindowControls = window.WindowControls;
pub const Tiling = window.Tiling;
pub const WindowInsets = window.WindowInsets;
pub const WindowButton = buttons.WindowButton;
pub const WindowButtonLayout = buttons.WindowButtonLayout;
pub const MAX_BUTTONS_PER_SIDE = buttons.MAX_BUTTONS_PER_SIDE;
pub const TextRenderingMode = window.TextRenderingMode;
pub const WindowAppearance = window.WindowAppearance;
pub const WindowBackgroundAppearance = window.WindowBackgroundAppearance;
pub const WindowBounds = window.WindowBounds;
pub const WindowOptions = window.WindowOptions;
pub const WindowParams = window.WindowParams;
pub const WindowIcon = window.WindowIcon;
pub const TitlebarOptions = window.TitlebarOptions;
pub const WindowKind = window.WindowKind;
pub const ActiveWindow = window.ActiveWindow;
pub const defaultBounds = window.defaultBounds;

pub const FrameRequestSource = frame.FrameRequestSource;
pub const RequestFrameOptions = frame.RequestFrameOptions;
pub const FrameSignal = frame.FrameSignal;
pub const Instant = frame.Instant;
pub const PlatformFrameSignal = frame.PlatformFrameSignal;

/// Compile-time counterpart to GPUI's if_x11! and if_wayland! gates.
/// Supply the backend's feature flags independently of the runtime host OS.
pub const BackendFeatures = struct {
    os: OperatingSystem = environment.native_os,
    x11: bool = false,
    wayland: bool = false,

    pub fn ifX11(comptime self: BackendFeatures, comptime Items: type) type {
        return if (self.x11 and (self.os == .linux or self.os == .freebsd)) Items else struct {};
    }

    pub fn ifWayland(comptime self: BackendFeatures, comptime Items: type) type {
        return if (self.wayland and (self.os == .linux or self.os == .freebsd)) Items else struct {};
    }
};

test "platform exports and compile-time backend selection" {
    std.testing.refAllDecls(@This());
    const Both = BackendFeatures{ .os = .linux, .x11 = true, .wayland = true };
    const X11 = BackendFeatures{ .os = .freebsd, .x11 = true };
    const Other = BackendFeatures{ .os = .illumos, .x11 = true, .wayland = true };
    try std.testing.expect(Both.ifX11(u32) == u32 and Both.ifWayland(u64) == u64);
    try std.testing.expect(X11.ifX11(u32) == u32 and X11.ifWayland(u64) != u64);
    try std.testing.expect(Other.ifX11(u32) != u32 and Other.ifWayland(u64) != u64);
}

test "platform masks retain unknown bits across mutation and mask them in complements" {
    inline for (.{ DisplayChanges, WindowingModes, layer_shell.Anchor, popup.PopupConstraintAdjustment }) |Mask| {
        var value = Mask.empty();
        try std.testing.expect(value.isEmpty());
        const all = Mask.all();
        value.set(all, true);
        try std.testing.expect(value.isAll() and value.complement().isEmpty());
        const first = Mask.fromBits(1).?;
        value.toggle(first);
        try std.testing.expect(value.complement().eql(first));
        const unknown = Mask.fromBitsRetain(all.bits() + 1);
        value.insert(unknown);
        value.set(first, true);
        try std.testing.expect(value.isAll() and value.containsUnknownBits());
        value.remove(all);
        try std.testing.expect(value.eql(unknown));
        try std.testing.expect(value.complement().eql(all));
    }
}
