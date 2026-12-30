//! Public window controls, event dispatch and screen geometry. Zig rewrite
//! of crates/gpui/src/window.rs at 8033604e6b36 under Apache-2.0.
//!
//! Offscreen windows have a local viewport and keyboard but no native ID
//! or desktop services. Titles, platform state and tab slices are borrowed.
//! GPU information and rendered images are owned by their caller.
const std = @import("std");
const Window = @import("../window.zig").Window;
const gp = @import("../application.zig");
const p = @import("../platform.zig");
const t = p.types;
const g = @import("../geometry.zig");
const px = g.px;
const P = g.Pixels;
const Action = @import("../action.zig").Action;
const keymap = @import("../keymap.zig");
const keys = @import("../keystroke.zig");
const keyboard = @import("../window_keyboard.zig");
const pointer_types = @import("../window_pointer.zig");
const Hitbox = pointer_types.Hitbox;
const HitboxId = pointer_types.HitboxId;
const WindowControlArea = pointer_types.WindowControlArea;
const Point = p.Point;
const CursorStyle = @import("../style.zig").CursorStyle;
const EntityId = @import("../entity.zig").EntityId;
const KeyBinding = keymap.KeyBinding;
const KeyContext = keymap.KeyContext;
const Modifiers = keys.Modifiers;
const Keystroke = keys.Keystroke;
const FocusHandle = @import("../focus.zig").FocusHandle;
const PendingInputStatus = keyboard.PendingInputStatus;
const PendingInputObserver = keyboard.PendingInputObserver;
const Subscription = @import("../subscription.zig").Subscription;
const Allocator = std.mem.Allocator;

fn native(self: *const Window) !p.PlatformWindow {
    return (self.host orelse return error.NoPlatformWindow).native;
}
pub fn windowId(self: *const Window) ?t.WindowId {
    return if (self.host) |host| host.id else null;
}
pub fn toAsync(self: *const Window) !gp.AsyncWindowContext {
    return .init(self.app, self.windowHandle() orelse return error.NoRootView);
}
pub fn bounds(self: *const Window) p.Bounds {
    return if (self.host) |host| host.native.bounds() else .init(.{}, self.viewportSize());
}
pub fn windowBounds(self: *const Window) t.WindowBounds {
    return if (self.host) |host| host.native.windowBounds() else .{ .windowed = self.bounds() };
}
pub fn innerWindowBounds(self: *const Window) t.WindowBounds {
    return if (self.host) |host| host.native.innerWindowBounds() else self.windowBounds();
}
pub fn setBounds(self: *Window, frame: p.Bounds, display_id: ?t.DisplayId) !void {
    if (self.host) |host| return host.native.setBounds(frame, display_id);
    try self.resize(frame.size, self.scaleFactor());
}
pub fn setScaleFactor(self: *Window, scale: f32) !void {
    try self.resize(self.viewportSize(), scale);
}
pub fn setRemSize(self: *Window, value: P) void {
    if (!std.math.isFinite(value.value) or value.value <= 0 or self.state.root_rem.value == value.value) return;
    self.state.root_rem = value;
    self.refresh();
}
pub fn displayId(self: *const Window) ?t.DisplayId {
    const host = self.host orelse return null;
    return (host.native.display() orelse return null).id();
}
pub fn display(self: *const Window) ?p.PlatformDisplay {
    return self.app.findDisplay(self.displayId() orelse return null);
}
pub fn visualViewportBounds(self: *const Window) p.Bounds {
    return if (self.host) |host| host.native.visualViewportBounds() else .init(.{}, self.viewportSize());
}
pub fn insets(self: *const Window) t.WindowInsets {
    return if (self.host) |host| host.native.insets() else .{};
}
/// Clip the largest safe-area and keyboard margins against the visual
/// viewport. A hidden or completely occluded view has zero extent.
pub fn fullyVisibleBounds(self: *const Window) p.Bounds {
    const edges = self.insets().effective();
    const viewport = self.viewportSize();
    const left = edges.left.max(px(0)).min(viewport.width);
    const top = edges.top.max(px(0)).min(viewport.height);
    const right = px(viewport.width.value - @max(0, edges.right.value)).max(left);
    const bottom = px(viewport.height.value - @max(0, edges.bottom.value)).max(top);
    const safe = p.Bounds.fromCorners(.init(left, top), .init(right, bottom));
    var visible = safe.intersect(self.visualViewportBounds());
    visible.size.width = visible.size.width.max(px(0));
    visible.size.height = visible.size.height.max(px(0));
    return visible;
}

pub fn isVisible(self: *const Window) bool {
    return self.visibility().isVisible();
}
pub fn isWindowHovered(self: *const Window) bool {
    return self.pointer.hovered;
}
pub fn isA11yEnabled(self: *const Window) bool {
    return self.a11y.isEnabled();
}
pub fn isResizable(self: *const Window) bool {
    return if (self.host) |host| host.options.is_resizable else false;
}
pub fn isMinimizable(self: *const Window) bool {
    return if (self.host) |host| host.options.is_minimizable else false;
}
pub fn startWindowResize(self: *const Window, edge: t.ResizeEdge) void {
    if (self.isResizable()) self.host.?.native.startWindowResize(edge);
}
pub fn titlebarDoubleClick(self: *const Window) void {
    if (self.host) |host| host.native.titlebarDoubleClick(self.isResizable(), self.isMinimizable());
}
pub fn setBackgroundAppearance(self: *Window, value: t.WindowBackgroundAppearance) void {
    if (self.host) |host| host.native.setBackgroundAppearance(value);
    self.sprite_options.background_appearance = value;
    self.refresh();
}
pub fn gpuSpecs(self: *const Window) !?p.GpuSpecs {
    return if (self.host) |host| try host.native.gpuSpecs() else null;
}
pub fn previewFile(self: *const Window, path: []const u8, toggle: Action) !void {
    const platform = try native(self);
    const a = self.allocator;
    const bindings = try self.keyboard.bindingsForAction(a, toggle);
    defer a.free(bindings);
    const strokes = try a.alloc(keys.KeybindingKeystroke, bindings.len);
    defer a.free(strokes);
    var n: usize = 0;
    for (bindings) |binding| {
        if (binding.keystrokes.len != 1) continue;
        strokes[n] = binding.keystrokes[0];
        n += 1;
    }
    platform.previewFile(path, strokes[0..n]);
}

pub fn renderToImage(self: *const Window) !p.BgraImage {
    return (try native(self)).renderToImage(self.scene());
}
pub fn captureScreenshot(self: *Window) !p.BgraImage {
    const host = self.host orelse return error.NoPlatformWindow;
    if (self.phase != .idle or host.rendering or host.root == null) return error.FrameUnavailable;
    const busy = host.busy;
    host.busy = true;
    defer if (!busy) host.leave();
    if (self.dirty) try host.draw(false);
    if (host.closing) return error.WindowClosed;
    return self.renderToImage();
}

pub fn invalidateCharacterCoordinates(self: *Window) !void {
    const update = struct {
        fn run(w: *Window, _: *@import("../app.zig").App) void {
            w.updateImePosition();
        }
    };
    try self.onNextFrame(update.run);
}

pub fn modifiers(self: *const Window) keys.Modifiers {
    return self.keyboard.modifiers;
}
pub fn capslock(self: *const Window) keys.Capslock {
    return self.keyboard.capslock;
}
pub fn setModifiers(self: *Window, value: keys.Modifiers) void {
    self.keyboard.modifiers = value;
    self.pointer.modifiers = value;
}
pub fn defaultPrevented(self: *const Window) bool {
    return self.pointer.defaultPrevented();
}
pub fn zoomWindow(self: *const Window) !void {
    return (try native(self)).zoom();
}
pub fn toggleFullscreen(self: *const Window) !void {
    return (try native(self)).toggleFullscreen();
}
pub fn requestAttention(self: *const Window) void {
    if (self.host) |host| host.native.requestAttention();
}
pub fn setNativeTitlebarVisibility(self: *const Window, visible: bool) void {
    if (self.host) |host| host.native.setNativeTitlebarVisibility(visible);
}
pub fn minimizeWindow(self: *const Window) void {
    if (self.host) |host| host.native.minimize();
}
pub fn showWindowMenu(self: *const Window, position: p.Point) void {
    if (self.host) |host| host.native.showWindowMenu(position);
}
pub fn startWindowMove(self: *const Window) void {
    if (self.host) |host| host.native.startWindowMove();
}
pub fn playSystemBell(self: *const Window) void {
    if (self.host) |host| host.native.playSystemBell();
}
pub fn restoreNativeWindowState(self: *const Window, state: []const u8) void {
    if (self.host) |host| host.native.restoreNativeWindowState(state);
}
pub fn setAppId(self: *const Window, id: []const u8) void {
    if (self.host) |host| host.native.setAppId(id);
}
pub fn setInputRegion(self: *const Window, region: ?[]const p.Bounds) void {
    if (self.host) |host| host.native.setInputRegion(region);
}
pub fn requestVirtualKeyboard(self: *const Window) void {
    if (self.host) |host| host.native.showSoftKeyboard();
}
pub fn dismissVirtualKeyboard(self: *const Window) void {
    if (self.host) |host| host.native.hideSoftKeyboard();
}
pub fn setWindowEdited(self: *const Window, edited: bool) void {
    if (self.host) |host| host.native.setEdited(edited);
}
pub fn setDocumentPath(self: *const Window, path: ?[]const u8) void {
    if (self.host) |host| host.native.setDocumentPath(path);
}
pub fn toggleSimpleFullscreen(self: *const Window) void {
    if (self.host) |host| host.native.toggleSimpleFullscreen();
}
pub fn setTrafficLightPosition(self: *const Window, position: p.Point) void {
    if (self.host) |host| host.native.setTrafficLightPosition(position);
}
pub fn showCharacterPalette(self: *const Window) void {
    if (self.host) |host| host.native.showCharacterPalette();
}
pub fn mergeAllWindows(self: *const Window) void {
    if (self.host) |host| host.native.mergeAllWindows();
}
pub fn moveTabToNewWindow(self: *const Window) void {
    if (self.host) |host| host.native.moveTabToNewWindow();
}
pub fn toggleWindowTabOverview(self: *const Window) void {
    if (self.host) |host| host.native.toggleWindowTabOverview();
}
pub fn setTabbingIdentifier(self: *const Window, identifier: ?[]const u8) void {
    if (self.host) |host| host.native.setTabbingIdentifier(identifier);
}
pub fn requestDecorations(self: *const Window, decorations: t.WindowDecorations) void {
    if (self.host) |host| host.native.requestDecorations(decorations);
}
pub fn setExclusiveZone(self: *const Window, zone: g.Pixels) void {
    if (self.host) |host| host.native.setExclusiveZone(zone);
}
pub fn setExclusiveEdge(self: *const Window, edge: t.layer_shell.Anchor) void {
    if (self.host) |host| host.native.setExclusiveEdge(edge);
}
pub fn setClientCornerRadii(self: *const Window, radii: g.Corners(g.Pixels)) void {
    if (self.host) |host| host.native.setClientCornerRadii(radii);
}
pub fn windowTitle(self: *const Window) []const u8 {
    return if (self.host) |host| host.native.getTitle() else "";
}
pub fn isMaximized(self: *const Window) bool {
    return if (self.host) |host| host.native.isMaximized() else false;
}
pub fn isFullscreen(self: *const Window) bool {
    return if (self.host) |host| host.native.isFullscreen() else false;
}
pub fn isSimpleFullscreen(self: *const Window) bool {
    return if (self.host) |host| host.native.isSimpleFullscreen() else false;
}
pub fn appearance(self: *const Window) t.WindowAppearance {
    return if (self.host) |host| host.native.appearance() else .light;
}
pub fn visibility(self: *const Window) t.WindowVisibility {
    return if (self.host) |host| host.native.visibility() else .visible;
}
pub fn nativeWindowState(self: *const Window) ?[]const u8 {
    return if (self.host) |host| host.native.nativeWindowState() else null;
}
pub fn windowDecorations(self: *const Window) t.Decorations {
    return if (self.host) |host| host.native.windowDecorations() else .server;
}
pub fn windowControls(self: *const Window) t.WindowControls {
    return if (self.host) |host| host.native.windowControls() else .{};
}
pub fn canPreviewFiles(self: *const Window) bool {
    return if (self.host) |host| host.native.canPreviewFiles() else false;
}
pub fn tabbedWindows(self: *const Window) ?[]const p.SystemWindowTab {
    return if (self.host) |host| host.native.tabbedWindows() else null;
}
pub fn tabBarVisible(self: *const Window) bool {
    return if (self.host) |host| host.native.tabBarVisible() else false;
}
pub fn dispatchAction(self: *Window, action: Action) !void {
    return self.keyboard.dispatchAction(action);
}
pub fn dispatchKeystroke(self: *Window, stroke: Keystroke) !bool {
    const a = self.allocator;
    var simulated = try stroke.withSimulatedIme(a);
    defer simulated.deinit(a);
    const result = try self.dispatchInput(&.{ .key_down = .{ .keystroke = simulated } }, true);
    return !result.propagate;
}
pub fn contextStack(self: *const Window, a: Allocator) ![]KeyContext {
    return self.keyboard.contextStack(a);
}
pub fn isActionAvailable(self: *const Window, action: Action) bool {
    return self.keyboard.isActionAvailable(action);
}
pub fn isActionAvailableIn(self: *const Window, action: Action, handle: FocusHandle) bool {
    if (handle.state != self.app.focus_registry.state) return false;
    return self.keyboard.isActionAvailableIn(action, handle);
}
pub fn availableActions(self: *const Window, a: Allocator) ![]Action {
    return self.keyboard.availableActions(a);
}
pub fn bindingsForAction(self: *const Window, a: Allocator, action: Action) ![]*const KeyBinding {
    return self.keyboard.bindingsForAction(a, action);
}
pub fn highestPrecedenceBindingForAction(self: *const Window, action: Action) !?*const KeyBinding {
    return self.keyboard.highestPrecedenceBindingForAction(action);
}
pub fn bindingsForActionInContext(self: *const Window, a: Allocator, action: Action, context: KeyContext) ![]*const KeyBinding {
    return self.keyboard.bindingsForActionInContext(a, action, context);
}
pub fn highestPrecedenceBindingForActionInContext(self: *const Window, action: Action, context: KeyContext) !?*const KeyBinding {
    return self.keyboard.highestPrecedenceBindingForActionInContext(action, context);
}
pub fn bindingsForActionIn(self: *const Window, a: Allocator, action: Action, handle: FocusHandle) ![]*const KeyBinding {
    if (handle.state != self.app.focus_registry.state) return &.{};
    return self.keyboard.bindingsForActionIn(a, action, handle);
}
pub fn highestPrecedenceBindingForActionIn(self: *const Window, action: Action, handle: FocusHandle) !?*const KeyBinding {
    if (handle.state != self.app.focus_registry.state) return null;
    return self.keyboard.highestPrecedenceBindingForActionIn(action, handle);
}
pub fn possibleBindingsForInput(self: *const Window, a: Allocator, input: []const Keystroke) ![]*const KeyBinding {
    return self.keyboard.possibleBindingsForInput(a, input);
}
pub fn keystrokeTextFor(self: *const Window, a: Allocator, action: Action) ![]u8 {
    return self.keyboard.keystrokeTextFor(a, action);
}
pub fn pendingInput(self: *const Window) ?PendingInputStatus {
    return self.keyboard.pendingInput();
}
pub fn pendingInputKeystrokes(self: *const Window) ?[]const Keystroke {
    return self.keyboard.pendingInputKeystrokes();
}
/// Prefer a borrowed Entity(T) for automatic resumption on release.
pub fn setPendingInputTimeoutPaused(self: *Window, owner: anytype, paused: bool) !bool {
    if (comptime @TypeOf(owner) == EntityId) return self.keyboard.setPendingInputTimeoutPaused(owner, paused);
    return self.setPendingInputTimeoutPausedFor(owner, paused);
}
pub fn observePendingInput(self: *Window, observer: PendingInputObserver) !Subscription {
    return self.keyboard.observePendingInput(observer);
}
pub fn capturePointer(self: *Window, id: HitboxId) void {
    return self.pointer.capturePointer(id);
}
pub fn releasePointer(self: *Window) void {
    return self.pointer.releasePointer();
}
pub fn capturedHitbox(self: *const Window) ?HitboxId {
    return self.pointer.capturedHitbox();
}
pub fn captureLongPress(self: *Window, id: EntityId) void {
    return self.pointer.captureLongPress(id);
}
pub fn hasLongPressCapture(self: *const Window, id: EntityId) bool {
    return self.pointer.hasLongPressCapture(id);
}
pub fn preventDefault(self: *Window) void {
    return self.pointer.preventDefault();
}
pub fn insertWindowControlHitbox(self: *Window, area: WindowControlArea, id: HitboxId) !void {
    return self.pointer.insertWindowControlHitbox(area, id);
}
pub fn setCursorStyle(self: *Window, cursor: CursorStyle, hitbox: Hitbox) !void {
    return self.pointer.setCursorStyle(cursor, hitbox);
}
pub fn setWindowCursorStyle(self: *Window, cursor: CursorStyle) !void {
    return self.pointer.setWindowCursorStyle(cursor);
}
pub fn dispatchMouseMove(self: *Window, position: Point) !void {
    _ = try self.dispatchEvent(&.{ .mouse_move = .{ .position = position, .modifiers = self.modifiers() } });
}
pub fn touchPredictionEnabled(self: *const Window) bool {
    return self.pointer.touchPredictionEnabled();
}
pub fn setTouchPredictionEnabled(self: *Window, enabled: bool) void {
    return self.pointer.setTouchPredictionEnabled(enabled);
}
