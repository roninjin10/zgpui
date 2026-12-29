//! Platform input and synthesized clicks. Zig rewrite under Apache-2.0 of
//! zed-industries/gpui crates/gpui/src/interactive.rs at
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Event literals and toPlatformInput borrow all slices (including bytes in
//! Keystroke and ExternalPaths). The sender keeps them alive through dispatch.
//! For a queue, use PlatformInput.clone and deinit the result exactly once.
//! MouseEvent, KeyEvent and GestureEvent are typed views into a stable input.
//! Read modifier state through the modifiers field. ClickEvent is synthesized
//! by dispatch and deliberately has no platform-input variant.

const std = @import("std");
const geo = @import("geometry.zig");
const keys = @import("keystroke.zig");
const Allocator = std.mem.Allocator;
const path = std.Io.Dir.path;
const Pixels = geo.Pixels;
const Position = geo.Point(Pixels);
const px = geo.px;
const Modifiers = keys.Modifiers;
const Keystroke = keys.Keystroke;
pub const Instant = std.Io.Timestamp;

pub const KeyDownEvent = struct {
    keystroke: Keystroke,
    is_held: bool = false,
    /// Character-producing combinations such as AltGr can preempt bindings.
    prefer_character_input: bool = false,

    pub const toPlatformInput = PlatformInput.from;

    pub fn eql(self: KeyDownEvent, other: KeyDownEvent) bool {
        return self.is_held == other.is_held and
            self.prefer_character_input == other.prefer_character_input and
            self.keystroke.eql(other.keystroke);
    }
};

pub const KeyUpEvent = struct {
    keystroke: Keystroke,

    pub const toPlatformInput = PlatformInput.from;
};

pub const ModifiersChangedEvent = struct {
    modifiers: Modifiers = .{},
    capslock: keys.Capslock = .{},

    pub const toPlatformInput = PlatformInput.from;
};

/// Cancellation unwinds the interaction without committing it.
pub const TouchPhase = enum {
    started,
    moved,
    ended,
    cancelled,

    pub const default: TouchPhase = .moved;
};

/// If claimed on start, this contact bypasses tap, long press and pan.
pub const TouchDragEvent = struct {
    phase: TouchPhase,
    start_position: Position,
    position: Position,

    pub const toPlatformInput = PlatformInput.from;
};

pub const BackGesturePhase = enum {
    started,
    progressed,
    committed,
    cancelled,

    pub const default: BackGesturePhase = .started;
};

/// The innermost listener under start_position can claim the entire gesture.
/// Every phase targets that same point. Progress runs from zero to one.
pub const BackGestureEvent = struct {
    phase: BackGesturePhase = .started,
    start_position: Position = .{},
    progress: f32 = 0,

    pub const toPlatformInput = PlatformInput.from;
};

pub const LongPressEvent = struct {
    phase: TouchPhase = .started,
    start_position: Position = .{},
    position: Position = .{},

    pub const toPlatformInput = PlatformInput.from;
};

/// Opaque platform contact number. Never reuse a number within one window.
pub const TouchId = enum(u64) {
    _,

    pub const default: TouchId = .init(0);

    pub fn init(value: u64) TouchId {
        return @fromBackingInt(value);
    }

    pub fn order(self: TouchId, other: TouchId) std.math.Order {
        return std.math.order(@backingInt(self), @backingInt(other));
    }
};

/// Raw contacts stay routed to the hit targets at the initial position.
/// Hardware times use the same monotonic clock as dispatch, on all samples
/// of the touch or none. Prediction affects only the output of a known pan.
pub const TouchEvent = struct {
    id: TouchId = .init(0),
    phase: TouchPhase = .moved,
    position: Position = .{},
    predicted_position: ?Position = null,
    /// Normalized to [0, 1] if available.
    force: ?f32 = null,
    timestamp: ?Instant = null,

    pub const toPlatformInput = PlatformInput.from;
};

pub const NavigationDirection = enum {
    back,
    forward,

    pub const default: NavigationDirection = .back;
};
pub const KeyboardButton = enum {
    enter,
    space,

    pub const default: KeyboardButton = .enter;
};

pub const MouseButton = union(enum) {
    left,
    right,
    middle,
    navigate: NavigationDirection,

    pub const default: MouseButton = .left;

    pub fn all() [5]MouseButton {
        return .{ .left, .right, .middle, .{ .navigate = .back }, .{ .navigate = .forward } };
    }

    pub fn eql(self: MouseButton, other: MouseButton) bool {
        return std.meta.eql(self, other);
    }
};

pub const MouseDownEvent = struct {
    button: MouseButton = .left,
    position: Position = .{},
    modifiers: Modifiers = .{},
    click_count: usize = 0,
    /// First click in a window that becomes active with this press.
    first_mouse: bool = false,

    pub const toPlatformInput = PlatformInput.from;

    pub fn isFocusing(self: MouseDownEvent) bool {
        return self.button == .left;
    }
};

pub const MouseUpEvent = struct {
    button: MouseButton = .left,
    position: Position = .{},
    modifiers: Modifiers = .{},
    click_count: usize = 0,

    pub const toPlatformInput = PlatformInput.from;

    pub fn isFocusing(self: MouseUpEvent) bool {
        return self.button == .left;
    }
};

pub const MouseClickEvent = struct {
    down: MouseDownEvent = .{},
    up: MouseUpEvent = .{},
};

pub const PressureStage = enum {
    zero,
    normal,
    force,

    pub const default: PressureStage = .zero;
};

pub const MousePressureEvent = struct {
    /// Fraction of the current pressure stage.
    pressure: f32 = 0,
    stage: PressureStage = .zero,
    position: Position = .{},
    modifiers: Modifiers = .{},

    pub const toPlatformInput = PlatformInput.from;
};

pub const KeyboardClickEvent = struct {
    button: KeyboardButton = .enter,
    bounds: geo.Bounds(Pixels) = .{},
};

pub const TouchClickEvent = struct {
    position: Position = .{},
    tap_count: usize = 0,
    /// A long press is a secondary activation for aux-click listeners.
    long_press: bool = false,
};

pub const ClickEvent = union(enum) {
    mouse: MouseClickEvent,
    keyboard: KeyboardClickEvent,
    touch: TouchClickEvent,

    pub const default: ClickEvent = .{ .keyboard = .{} };

    /// Only mouse clicks have modifiers, sampled on release.
    pub fn modifiers(self: ClickEvent) Modifiers {
        return if (self == .mouse) self.mouse.up.modifiers else .{};
    }

    pub fn position(self: ClickEvent) Position {
        return switch (self) {
            .keyboard => |event| event.bounds.bottomLeft(),
            .mouse => |event| event.up.position,
            .touch => |event| event.position,
        };
    }

    pub fn mousePosition(self: ClickEvent) ?Position {
        return if (self == .mouse) self.mouse.up.position else null;
    }

    fn buttonPair(self: ClickEvent, button: MouseButton) bool {
        return self == .mouse and self.mouse.down.button.eql(button) and self.mouse.up.button.eql(button);
    }

    pub fn isRightClick(self: ClickEvent) bool {
        return self.buttonPair(.right);
    }

    pub fn isMiddleClick(self: ClickEvent) bool {
        return self.buttonPair(.middle);
    }

    pub fn isSecondary(self: ClickEvent) bool {
        return if (self == .touch) self.touch.long_press else self.isRightClick();
    }

    pub fn standardClick(self: ClickEvent) bool {
        return switch (self) {
            .keyboard => true,
            .mouse => self.buttonPair(.left),
            .touch => |event| !event.long_press,
        };
    }

    pub fn firstFocus(self: ClickEvent) bool {
        return self == .mouse and self.mouse.down.first_mouse;
    }

    pub fn clickCount(self: ClickEvent) usize {
        return switch (self) {
            .keyboard => 1,
            .mouse => |event| event.up.click_count,
            .touch => |event| event.tap_count,
        };
    }

    pub fn isKeyboard(self: ClickEvent) bool {
        return self == .keyboard;
    }
};

pub const MouseMoveEvent = struct {
    position: Position = .{},
    pressed_button: ?MouseButton = null,
    modifiers: Modifiers = .{},

    pub const toPlatformInput = PlatformInput.from;

    pub fn dragging(self: MouseMoveEvent) bool {
        return (self.pressed_button orelse return false) == .left;
    }
};

pub const MouseExitEvent = struct {
    position: Position = .{},
    pressed_button: ?MouseButton = null,
    modifiers: Modifiers = .{},

    pub const toPlatformInput = PlatformInput.from;
};

/// Touch includes synthetic momentum following a finger pan.
pub const ScrollSource = enum {
    pointer,
    touch,

    pub const default: ScrollSource = .pointer;
};

pub const ScrollEvent = struct {
    /// The starting point of a touch pan, otherwise the pointer position.
    position: Position = .{},
    delta: ScrollDelta = .default,
    modifiers: Modifiers = .{},
    touch_phase: TouchPhase = .moved,
    source: ScrollSource = .pointer,

    pub const toPlatformInput = PlatformInput.from;
};

/// Deprecated name retained for compatibility.
pub const ScrollWheelEvent = ScrollEvent;

pub const PinchEvent = struct {
    position: Position = .{},
    /// Fractional zoom change. Positive values zoom in.
    delta: f32 = 0,
    modifiers: Modifiers = .{},
    phase: TouchPhase = .moved,

    pub const toPlatformInput = PlatformInput.from;
};

pub const ScrollDelta = union(enum) {
    pixels: Position,
    lines: geo.Point(f32),
    pages: geo.Point(f32),

    pub const default: ScrollDelta = .{ .lines = .{} };

    pub fn precise(self: ScrollDelta) bool {
        return self == .pixels;
    }

    pub fn pixelDelta(self: ScrollDelta, line_height: Pixels, viewport_size: geo.Size(Pixels)) Position {
        return switch (self) {
            .pixels => |p| p,
            .lines => |p| .init(line_height.mul(p.x), line_height.mul(p.y)),
            .pages => |p| .init(viewport_size.width.mul(p.x), viewport_size.height.mul(p.y)),
        };
    }

    /// Deprecated. Prefer applying individual pixelDelta results. Accumulate
    /// like signs independently per axis, replacing on sign or unit changes.
    pub fn coalesce(self: ScrollDelta, other: ScrollDelta) ScrollDelta {
        if (std.meta.activeTag(self) != std.meta.activeTag(other)) return other;
        return switch (self) {
            .pixels => |p| .{ .pixels = .init(
                px(combine(p.x.value, other.pixels.x.value)),
                px(combine(p.y.value, other.pixels.y.value)),
            ) },
            inline .lines, .pages => |p, tag| blk: {
                const q = @field(other, @tagName(tag));
                break :blk @unionInit(ScrollDelta, @tagName(tag), geo.Point(f32).init(combine(p.x, q.x), combine(p.y, q.y)));
            },
        };
    }

    fn combine(a: f32, b: f32) f32 {
        // Rust f32::signum distinguishes the signs of zero and propagates NaN.
        return if (px(a).signum() == px(b).signum()) a + b else b;
    }
};

// PathBuf equality compares path components. Redundant separators and
// interior "." are insignificant. A leading relative "." and ".." matter.
fn nextComponent(it: *path.NativeComponentIterator) ?[]const u8 {
    while (it.next()) |component| {
        if (it.start_index == 0 or !std.mem.eql(u8, component.name, ".")) return component.name;
    }
    return null;
}

fn pathEql(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    var left = path.componentIterator(a);
    var right = path.componentIterator(b);
    if (left.root_len != right.root_len) return false;
    for (a[0..left.root_len], b[0..right.root_len], 0..) |x, y, i| {
        if (x == y or (path.isSep(x) and path.isSep(y))) continue;
        if (@import("builtin").os.tag == .windows and i == 0 and left.root_len >= 2 and
            a[1] == ':' and b[1] == ':' and std.ascii.toUpper(x) == std.ascii.toUpper(y)) continue;
        return false;
    }
    while (nextComponent(&left)) |x| {
        if (!std.mem.eql(u8, x, nextComponent(&right) orelse return false)) return false;
    }
    return nextComponent(&right) == null;
}

/// Incoming paths are opaque platform bytes. init and paths borrow the
/// entire collection. Only clone creates an owner that needs deinit.
pub const ExternalPaths = struct {
    items: []const []const u8 = &.{},

    pub fn init(items: []const []const u8) ExternalPaths {
        return .{ .items = items };
    }

    pub fn paths(self: ExternalPaths) []const []const u8 {
        return self.items;
    }

    pub fn eql(self: ExternalPaths, other: ExternalPaths) bool {
        if (self.items.len != other.items.len) return false;
        for (self.items, other.items) |a, b| if (!pathEql(a, b)) return false;
        return true;
    }

    pub fn clone(self: ExternalPaths, allocator: Allocator) Allocator.Error!ExternalPaths {
        const result = try allocator.alloc([]const u8, self.items.len);
        errdefer allocator.free(result);
        var count: usize = 0;
        errdefer for (result[0..count]) |s| allocator.free(s);
        for (result, self.items) |*dest, s| {
            dest.* = try allocator.dupe(u8, s);
            count += 1;
        }
        return .init(result);
    }

    pub fn deinit(self: *ExternalPaths, allocator: Allocator) void {
        for (self.items) |s| allocator.free(s);
        allocator.free(self.items);
        self.* = undefined;
    }
};

/// Owns a native drag session's data. Move the payload into the session
/// or clone for another owner. The platform need not stat any files.
pub const ExternalDragPayload = union(enum) {
    files: FileDragPaths,

    pub fn eql(self: ExternalDragPayload, other: ExternalDragPayload) bool {
        return self.files.eql(other.files);
    }

    pub fn clone(self: ExternalDragPayload, allocator: Allocator) Allocator.Error!ExternalDragPayload {
        return .{ .files = try self.files.clone(allocator) };
    }

    pub fn deinit(self: *ExternalDragPayload, allocator: Allocator) void {
        self.files.deinit(allocator);
        self.* = undefined;
    }
};

/// Outbound paths. init and clone own both the entries and their bytes.
/// Pass the same allocator to deinit. entries returns a borrowed view.
pub const FileDragPaths = struct {
    pub const Entry = struct { path: []const u8, is_directory: bool };
    items: []const Entry = &.{},

    /// Keep absolute paths intact. Resolve relative paths now since the drop
    /// target may have a different working directory. Omit unresolvable entries
    /// individually. Allocation failure and I/O cancellation unwind the batch.
    pub fn init(allocator: Allocator, io: std.Io, input: []const Entry) (Allocator.Error || std.Io.Cancelable)!FileDragPaths {
        var result = try std.ArrayList(Entry).initCapacity(allocator, input.len);
        errdefer {
            for (result.items) |entry| allocator.free(entry.path);
            result.deinit(allocator);
        }
        for (input) |entry| {
            const absolute = absolutePath(allocator, io, entry.path) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |failure| return failure,
                else => {
                    std.log.warn("left out file drag path \"{f}\" ({s})", .{ std.zig.fmtString(entry.path), @errorName(err) });
                    continue;
                },
            };
            result.appendAssumeCapacity(.{ .path = absolute, .is_directory = entry.is_directory });
        }
        return .{ .items = try result.toOwnedSlice(allocator) };
    }

    fn absolutePath(allocator: Allocator, io: std.Io, name: []const u8) (Allocator.Error || std.process.CurrentPathError || error{ EmptyPath, InvalidPath })![]u8 {
        if (name.len == 0) return error.EmptyPath;
        if (@import("builtin").os.tag == .windows) {
            switch (path.getWin32PathType(u8, name)) {
                .relative, .drive_relative, .rooted => {},
                else => return try allocator.dupe(u8, name),
            }
            // Resolve drive-relative and rooted names against the native
            // per-drive current directory, without requiring the file to exist.
            if (std.mem.indexOfScalar(u8, name, 0) != null) return error.InvalidPath;
            const wide = std.unicode.wtf8ToWtf16LeAllocZ(allocator, name) catch |err| switch (err) {
                error.InvalidWtf8 => return error.InvalidPath,
                error.OutOfMemory => return error.OutOfMemory,
            };
            defer allocator.free(wide);
            const windows = std.os.windows;
            var buffer: [windows.PATH_MAX_WIDE + 1]u16 = undefined;
            const bytes = windows.ntdll.RtlGetFullPathName_U(wide.ptr, @sizeOf(@TypeOf(buffer)), &buffer, null);
            if (bytes == 0) return error.InvalidPath;
            if (bytes / 2 >= buffer.len) return error.NameTooLong;
            return try std.unicode.wtf16LeToWtf8Alloc(allocator, buffer[0 .. bytes / 2]);
        }
        if (path.isAbsolute(name)) return try allocator.dupe(u8, name);
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const n = try std.process.currentPath(io, &buffer);
        if (n == 0 or !path.isAbsolute(buffer[0..n])) return error.InvalidPath;
        // Like std::path::absolute, collapse separators and "." while
        // retaining ".." (a preceding component might be a symlink).
        var result: std.ArrayList(u8) = .empty;
        errdefer result.deinit(allocator);
        try result.appendSlice(allocator, buffer[0..n]);
        var parts = std.mem.tokenizeScalar(u8, name, '/');
        while (parts.next()) |part| {
            if (std.mem.eql(u8, part, ".")) continue;
            if (result.getLast() != '/') try result.append(allocator, '/');
            try result.appendSlice(allocator, part);
        }
        if (name[name.len - 1] == '/' and result.getLast() != '/') try result.append(allocator, '/');
        return try result.toOwnedSlice(allocator);
    }

    pub fn entries(self: FileDragPaths) []const Entry {
        return self.items;
    }

    pub fn eql(self: FileDragPaths, other: FileDragPaths) bool {
        if (self.items.len != other.items.len) return false;
        for (self.items, other.items) |a, b| {
            if (a.is_directory != b.is_directory or !pathEql(a.path, b.path)) return false;
        }
        return true;
    }

    pub fn clone(self: FileDragPaths, allocator: Allocator) Allocator.Error!FileDragPaths {
        const result = try allocator.alloc(Entry, self.items.len);
        errdefer allocator.free(result);
        var count: usize = 0;
        errdefer for (result[0..count]) |entry| allocator.free(entry.path);
        for (result, self.items) |*dest, entry| {
            dest.* = .{ .path = try allocator.dupe(u8, entry.path), .is_directory = entry.is_directory };
            count += 1;
        }
        return .{ .items = result };
    }

    pub fn deinit(self: *FileDragPaths, allocator: Allocator) void {
        for (self.items) |entry| allocator.free(entry.path);
        allocator.free(self.items);
        self.* = undefined;
    }
};

pub const FileDropEvent = union(enum) {
    entered: struct { position: Position, paths: ExternalPaths },
    pending: struct { position: Position },
    submit: struct { position: Position },
    /// Pointer left the window.
    exited,
    /// The platform-owned session finished.
    ended,

    pub const toPlatformInput = PlatformInput.from;
};

/// These non-owning tagged unions replace the sealed event traits and Any
/// downcasts. Gesture events also participate in ordinary mouse dispatch.
pub const KeyEvent = union(enum) {
    key_down: *const KeyDownEvent,
    key_up: *const KeyUpEvent,
    modifiers_changed: *const ModifiersChangedEvent,
};

pub const MouseEvent = union(enum) {
    mouse_down: *const MouseDownEvent,
    mouse_up: *const MouseUpEvent,
    mouse_pressure: *const MousePressureEvent,
    mouse_move: *const MouseMoveEvent,
    mouse_exited: *const MouseExitEvent,
    scroll: *const ScrollEvent,
    pinch: *const PinchEvent,
    long_press: *const LongPressEvent,
    touch_drag: *const TouchDragEvent,
    back_gesture: *const BackGestureEvent,
    file_drop: *const FileDropEvent,
};

pub const GestureEvent = union(enum) {
    pinch: *const PinchEvent,
    long_press: *const LongPressEvent,
    touch_drag: *const TouchDragEvent,
    back_gesture: *const BackGestureEvent,
};

/// The closed set of inputs. Use InputEvent.from(event) for generic code.
pub const InputEvent = PlatformInput;
pub const toPlatformInput = PlatformInput.from;

pub const PlatformInput = union(enum) {
    key_down: KeyDownEvent,
    key_up: KeyUpEvent,
    modifiers_changed: ModifiersChangedEvent,
    mouse_down: MouseDownEvent,
    mouse_up: MouseUpEvent,
    mouse_pressure: MousePressureEvent,
    mouse_move: MouseMoveEvent,
    mouse_exited: MouseExitEvent,
    scroll: ScrollEvent,
    pinch: PinchEvent,
    long_press: LongPressEvent,
    touch_drag: TouchDragEvent,
    back_gesture: BackGestureEvent,
    file_drop: FileDropEvent,
    touch: TouchEvent,

    /// Reject synthesized clicks and unregistered types at compile time.
    pub fn from(event: anytype) PlatformInput {
        if (@typeInfo(@TypeOf(event)) == .pointer) return from(event.*);
        return @unionInit(PlatformInput, variant(@TypeOf(event)), event);
    }

    fn variant(comptime T: type) [:0]const u8 {
        inline for (@typeInfo(PlatformInput).@"union".field_names) |name| {
            if (@FieldType(PlatformInput, name) == T) return name;
        }
        @compileError(@typeName(T) ++ " is not a GPUI platform input");
    }

    /// Retrieve a typed reference valid until this input is replaced.
    pub fn get(self: *const PlatformInput, comptime T: type) ?*const T {
        const name = comptime variant(T);
        return if (std.meta.activeTag(self.*) == @field(std.meta.Tag(PlatformInput), name)) &@field(self, name) else null;
    }

    fn view(self: *const PlatformInput, comptime Family: type) ?Family {
        return switch (self.*) {
            inline else => |*event, tag| if (@hasField(Family, @tagName(tag)))
                @unionInit(Family, @tagName(tag), event)
            else
                null,
        };
    }

    pub fn mouseEvent(self: *const PlatformInput) ?MouseEvent {
        return self.view(MouseEvent);
    }

    pub fn keyboardEvent(self: *const PlatformInput) ?KeyEvent {
        return self.view(KeyEvent);
    }

    pub fn gestureEvent(self: *const PlatformInput) ?GestureEvent {
        return self.view(GestureEvent);
    }

    pub fn touchEvent(self: *const PlatformInput) ?*const TouchEvent {
        return self.get(TouchEvent);
    }

    /// Stable diagnostic and telemetry spelling.
    pub fn kindName(self: *const PlatformInput) []const u8 {
        return @tagName(self.*);
    }

    /// Copy every borrowed byte for deferred dispatch.
    pub fn clone(self: *const PlatformInput, allocator: Allocator) Allocator.Error!PlatformInput {
        var result = self.*;
        switch (result) {
            inline .key_down, .key_up => |*e| e.keystroke = try e.keystroke.clone(allocator),
            .file_drop => |*drop| if (drop.* == .entered) {
                drop.entered.paths = try drop.entered.paths.clone(allocator);
            },
            else => {},
        }
        return result;
    }

    /// Release a clone. Literal inputs and dispatch views remain borrowed.
    pub fn deinit(self: *PlatformInput, allocator: Allocator) void {
        switch (self.*) {
            inline .key_down, .key_up => |*e| e.keystroke.deinit(allocator),
            .file_drop => |*drop| if (drop.* == .entered) {
                drop.entered.paths.deinit(allocator);
            },
            else => {},
        }
        self.* = undefined;
    }
};

/// Standalone modifier binding policy used by the interaction tests, from
/// crates/gpui/src/window.rs (ModifierState and dispatch_key_event). Feed it
/// each input once, after platform normalization. Reset on focus changes.
/// The returned keystroke borrows a static name and needs no deinit.
pub const ModifierState = struct {
    modifiers: Modifiers = .{},
    saw_other_input: bool = false,

    pub fn reset(self: *ModifierState, modifiers: Modifiers) void {
        self.* = .{ .modifiers = modifiers, .saw_other_input = true };
    }

    pub fn observe(self: *ModifierState, event: *const PlatformInput, active: bool) ?Keystroke {
        switch (event.*) {
            .modifiers_changed => |change| {
                const current = change.modifiers;
                if (!active) {
                    self.reset(current);
                    return null;
                }
                const prior = self.modifiers;
                self.modifiers = current;
                if (!current.modified() and prior.numberOfModifiers() == 1 and !self.saw_other_input) {
                    inline for (.{ "shift", "control", "alt", "platform", "function" }) |key| {
                        if (@field(prior, key)) return .{ .key = key };
                    }
                }
                if (!prior.modified() and current.numberOfModifiers() == 1) {
                    self.saw_other_input = false;
                } else if (current.numberOfModifiers() > 1) {
                    self.saw_other_input = true;
                }
            },
            .mouse_move => |move| if (move.pressed_button != null) {
                self.saw_other_input = true;
            },
            .mouse_exited, .file_drop, .key_up => {},
            else => self.saw_other_input = true,
        }
        return null;
    }
};

const testing = std.testing;
const expect = testing.expect;
const equal = testing.expectEqual;

fn pos(x: f32, y: f32) Position {
    return .init(px(x), px(y));
}

test "all sealed inputs wrap by value and dispatch by typed reference" {
    const types = .{
        KeyDownEvent{ .keystroke = .{ .key = "x" }, .is_held = true, .prefer_character_input = true },
        KeyUpEvent{ .keystroke = .{ .key = "x" } },
        ModifiersChangedEvent{ .modifiers = .altKey(), .capslock = .{ .on = true } },
        MouseDownEvent{},
        MouseUpEvent{},
        MousePressureEvent{ .pressure = 0.7, .stage = .force },
        MouseMoveEvent{},
        MouseExitEvent{ .pressed_button = .middle },
        ScrollEvent{},
        PinchEvent{ .delta = -0.5 },
        LongPressEvent{},
        TouchDragEvent{ .phase = .started, .start_position = .{}, .position = .{} },
        BackGestureEvent{ .phase = .progressed, .progress = 0.4 },
        FileDropEvent{ .entered = .{ .position = .{}, .paths = .init(&.{"file"}) } },
        TouchEvent{ .id = .init(21), .force = 1, .predicted_position = pos(5, 7), .timestamp = .zero },
    };
    const names = [_][]const u8{
        "key_down",     "key_up",       "modifiers_changed", "mouse_down", "mouse_up",   "mouse_pressure",
        "mouse_move",   "mouse_exited", "scroll",            "pinch",      "long_press", "touch_drag",
        "back_gesture", "file_drop",    "touch",
    };
    try equal(names.len, @typeInfo(PlatformInput).@"union".field_names.len);
    inline for (types, names, 0..) |event, name, i| {
        const input: InputEvent = event.toPlatformInput();
        try testing.expectEqualStrings(name, input.kindName());
        try testing.expectEqualDeep(input, toPlatformInput(event));
        const ptr = input.get(@TypeOf(event)).?;
        try testing.expectEqualDeep(event, ptr.*);
        try equal(i < 3, input.keyboardEvent() != null);
        try equal(i >= 3 and i < 14, input.mouseEvent() != null);
        try equal(i >= 9 and i < 13, input.gestureEvent() != null);
        try equal(i == 14, input.touchEvent() != null);
        if (i < 3) try expect(@field(input.keyboardEvent().?, name) == ptr);
        if (i >= 3 and i < 14) try expect(@field(input.mouseEvent().?, name) == ptr);
        if (i >= 9 and i < 13) try expect(@field(input.gestureEvent().?, name) == ptr);
        if (i == 14) try expect(input.touchEvent().? == ptr);
        var owned = try input.clone(testing.allocator);
        defer owned.deinit(testing.allocator);
        try testing.expectEqualDeep(input, owned);
    }
}

test "default phases and click sources" {
    try equal(TouchPhase.moved, (TouchEvent{}).phase);
    try equal(TouchId.init(0), (TouchEvent{}).id);
    try equal(TouchPhase.moved, (PinchEvent{}).phase);
    try equal(TouchPhase.started, (LongPressEvent{}).phase);
    try equal(BackGesturePhase.started, (BackGestureEvent{}).phase);
    try equal(PressureStage.zero, (MousePressureEvent{}).stage);
    try equal(KeyboardButton.enter, ClickEvent.default.keyboard.button);
    try equal(ScrollSource.pointer, (ScrollWheelEvent{}).source);
    try equal(TouchPhase.moved, (ScrollEvent{}).touch_phase);
    try expect((ScrollEvent{}).delta == .lines);
    try expect(!(MouseMoveEvent{}).dragging());
}

test "every mouse button pairing uses release data and press focus" {
    const buttons = MouseButton.all();
    try equal(NavigationDirection.back, buttons[3].navigate);
    try equal(NavigationDirection.forward, buttons[4].navigate);
    for (buttons, 0..) |a, i| {
        try equal(i == 0, (MouseMoveEvent{ .pressed_button = a }).dragging());
        for (buttons, 0..) |b, j| {
            try equal(i == j, a.eql(b));
            const click: ClickEvent = .{ .mouse = .{
                .down = .{ .button = a, .position = pos(1, 2), .click_count = 2, .modifiers = .altKey(), .first_mouse = true },
                .up = .{ .button = b, .position = pos(3, 4), .click_count = 3, .modifiers = .shiftKey() },
            } };
            try equal(i == 0, click.mouse.down.isFocusing());
            try equal(j == 0, click.mouse.up.isFocusing());
            try equal(i == 0 and j == 0, click.standardClick());
            try equal(i == 1 and j == 1, click.isRightClick());
            try equal(i == 2 and j == 2, click.isMiddleClick());
            try equal(click.isRightClick(), click.isSecondary());
            try expect(click.position().eql(pos(3, 4)) and click.mousePosition().?.eql(pos(3, 4)));
            try expect(click.modifiers().eql(.shiftKey()));
            try expect(click.firstFocus() and !click.isKeyboard());
            try equal(3, click.clickCount());
        }
    }
    try expect(!(ClickEvent{ .mouse = .{} }).firstFocus());
}

test "keyboard anchors at bottom left and touch secondary activation has no cursor" {
    const keyboard: ClickEvent = .{ .keyboard = .{ .button = .space, .bounds = .init(pos(8, 9), .init(px(11), px(12))) } };
    try expect(keyboard.isKeyboard() and keyboard.standardClick() and !keyboard.isSecondary());
    try expect(keyboard.position().eql(pos(8, 21)));
    try equal(1, keyboard.clickCount());
    for ([_]bool{ true, false }) |hold| {
        const touch: ClickEvent = .{ .touch = .{ .position = pos(2, 3), .tap_count = 4, .long_press = hold } };
        try equal(hold, touch.isSecondary());
        try equal(!hold, touch.standardClick());
        try expect(!touch.isKeyboard() and touch.position().eql(pos(2, 3)));
        try equal(4, touch.clickCount());
        for ([_]ClickEvent{ keyboard, touch }) |click| {
            try expect(!click.modifiers().modified() and click.mousePosition() == null);
            try expect(!click.isRightClick() and !click.isMiddleClick() and !click.firstFocus());
        }
    }
}

test "pixel, line and page units, sign changes, signed zero and NaN" {
    const deltas = [_]ScrollDelta{
        .{ .pixels = pos(-2, 3) }, .{ .lines = .init(-2, 3) }, .{ .pages = .init(-2, 3) },
    };
    const expected = [_]Position{ pos(-2, 3), pos(-20, 30), pos(-80, 180) };
    for (deltas, expected, 0..) |a, pixels, i| {
        try equal(i == 0, a.precise());
        try expect(a.pixelDelta(px(10), .init(px(40), px(60))).eql(pixels));
        for (deltas, 0..) |b, j| {
            if (i != j) try testing.expectEqualDeep(b, a.coalesce(b));
        }
        const b: ScrollDelta = switch (a) {
            .pixels => .{ .pixels = pos(4, 5) },
            .lines => .{ .lines = .init(4, 5) },
            .pages => .{ .pages = .init(4, 5) },
        };
        try expect(a.coalesce(b).pixelDelta(px(1), .init(px(1), px(1))).eql(pos(4, 8)));
        try expect(a.coalesce(a).pixelDelta(px(1), .init(px(1), px(1))).eql(pos(-4, 6)));
    }
    const zeros: ScrollDelta = .{ .lines = .init(-0.0, 0.0) };
    const result = deltas[1].coalesce(zeros);
    try equal(-2, result.lines.x);
    try equal(3, result.lines.y);
    const swapped = deltas[1].coalesce(.{ .lines = .init(0.0, -0.0) });
    try equal(0, swapped.lines.x);
    try equal(0, swapped.lines.y);
    try expect(std.math.signbit(swapped.lines.y));
    const nan: ScrollDelta = .{ .pixels = pos(std.math.nan(f32), 1) };
    try equal(-2, nan.coalesce(deltas[0]).pixels.x.value);
    try expect(std.math.isNan(deltas[0].coalesce(nan).pixels.x.value));
}

fn exerciseOwnedPayloads(allocator: Allocator) !void {
    var key = [_]u8{'q'};
    var character = [_]u8{'@'};
    var name = [_]u8{ 'a', 'b' };
    const stroke: Keystroke = .{ .key = &key, .key_char = &character };
    const down: KeyDownEvent = .{ .keystroke = stroke, .is_held = true };
    var copy = try down.toPlatformInput().clone(allocator);
    defer copy.deinit(allocator);
    try expect(down.eql(copy.key_down));
    var up = try (KeyUpEvent{ .keystroke = stroke }).toPlatformInput().clone(allocator);
    defer up.deinit(allocator);
    const entered: FileDropEvent = .{ .entered = .{ .position = pos(1, 2), .paths = .init(&.{ &name, "second" }) } };
    var drop = try entered.toPlatformInput().clone(allocator);
    defer drop.deinit(allocator);
    const paths = drop.file_drop.entered.paths;
    try expect(entered.entered.paths.eql(paths));
    key[0] = 'x';
    character[0] = 'a';
    name[0] = 'c';
    try expect(!down.eql(copy.key_down));
    try testing.expectEqualStrings("q", up.key_up.keystroke.key);
    try testing.expectEqualStrings("@", copy.key_down.keystroke.key_char.?);
    try expect(!entered.entered.paths.eql(paths) and !paths.eql(.{}));
    try testing.expectEqualStrings("ab", paths.paths()[0]);

    var payload: ExternalDragPayload = .{ .files = try .init(allocator, testing.io, &.{
        .{ .path = "folder/./child//", .is_directory = true },
        .{ .path = "unknown/../missing.txt", .is_directory = false },
        .{ .path = &name, .is_directory = false },
    }) };
    defer payload.deinit(allocator);
    const entries = payload.files.entries();
    try equal(3, entries.len);
    for (entries) |entry| try expect(path.isAbsolute(entry.path));
    try expect(entries[0].is_directory and !entries[1].is_directory);
    if (@import("builtin").os.tag != .windows) {
        try expect(std.mem.endsWith(u8, entries[0].path, "/folder/child/"));
        try expect(std.mem.endsWith(u8, entries[1].path, "/unknown/../missing.txt"));
    }
    var other = try payload.clone(allocator);
    defer other.deinit(allocator);
    try expect(other.eql(payload));
    try expect(other.files.entries()[1].path.ptr != entries[1].path.ptr);
    try expect(!payload.files.eql(.{}));
    var modified = [_]FileDragPaths.Entry{ entries[0], entries[1], entries[2] };
    modified[0].is_directory = false;
    try expect(!payload.files.eql(.{ .items = &modified }));
}

test "queued keystrokes and file paths own their bytes and unwind every allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, exerciseOwnedPayloads, .{});
}

test "native drag leaves absolute paths untouched, drops empty entries and preserves metadata" {
    // Invalid paths intentionally exercise the warning path in this test.
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    const absolute = if (@import("builtin").os.tag == .windows) "C:\\a\\.\\file" else "/a/./file";
    var files = try FileDragPaths.init(testing.allocator, testing.io, &.{
        .{ .path = "", .is_directory = true },
        .{ .path = absolute, .is_directory = false },
        .{ .path = ".", .is_directory = true },
    });
    defer files.deinit(testing.allocator);
    try equal(2, files.entries().len);
    try testing.expectEqualStrings(absolute, files.entries()[0].path);
    try expect(!files.entries()[0].is_directory and files.entries()[1].is_directory);
    const cwd = try std.process.currentPathAlloc(testing.io, testing.allocator);
    defer testing.allocator.free(cwd);
    try testing.expectEqualStrings(cwd, files.entries()[1].path);
    for ([_]FileDropEvent{ .{ .pending = .{ .position = pos(1, 2) } }, .{ .submit = .{ .position = pos(2, 3) } }, .exited, .ended }) |event| {
        var queued = try event.toPlatformInput().clone(testing.allocator);
        defer queued.deinit(testing.allocator);
        try testing.expectEqualDeep(event, queued.mouseEvent().?.file_drop.*);
    }
}

test "key-down and parent binding are both observable with a nested focus context" {
    const context = @import("keymap/context.zig");
    const allocator = testing.allocator;
    var parent = try context.KeyContext.parse(allocator, "parent");
    defer parent.deinit(allocator);
    var nested = try context.KeyContext.parse(allocator, "nested");
    defer nested.deinit(allocator);
    var predicate = try context.KeyBindingContextPredicate.parse(allocator, "parent");
    defer predicate.deinit(allocator);
    var binding = try keys.KeybindingKeystroke.fromKeystroke(allocator, .{ .key = "g", .modifiers = .controlKey() });
    defer binding.deinit(allocator);
    try equal(@as(?usize, 1), predicate.depthOf(&.{ parent, nested }));
    for ([_][]const u8{ "a", "ctrl-g" }, 0..) |text, i| {
        var stroke = try Keystroke.parse(allocator, text);
        defer stroke.deinit(allocator);
        const input = PlatformInput.from(KeyDownEvent{ .keystroke = stroke });
        const event = input.keyboardEvent().?.key_down;
        try expect(event.keystroke.eql(stroke));
        try equal(i == 1, event.keystroke.shouldMatch(binding));
    }
}

fn changed(modifiers: Modifiers) PlatformInput {
    return .{ .modifiers_changed = .{ .modifiers = modifiers } };
}

test "standalone modifier binding cannot fire from a multi-modifier gesture" {
    var state: ModifierState = .{};
    for ([_]Modifiers{ .altKey(), .{ .alt = true, .shift = true }, .shiftKey(), .{} }) |mods| {
        try expect(state.observe(&changed(mods), true) == null);
    }
    inline for (.{ "shift", "control", "alt", "platform", "function" }) |key| {
        var mods: Modifiers = .{};
        @field(mods, key) = true;
        try expect(state.observe(&changed(mods), true) == null);
        const stroke = state.observe(&changed(.{}), true).?;
        try expect(stroke.isModifierKey() and !stroke.modifiers.modified());
        try testing.expectEqualStrings(key, stroke.key);
    }
    _ = state.observe(&changed(.shiftKey()), false);
    try expect(state.observe(&changed(.{}), true) == null);
    for ([_]PlatformInput{
        .{ .mouse_move = .{} },               .{ .mouse_exited = .{} },                         .{ .file_drop = .ended },
        .{ .key_up = .{ .keystroke = .{} } }, .{ .mouse_move = .{ .pressed_button = .right } }, .{ .key_down = .{ .keystroke = .{ .key = "g" } } },
        .{ .touch = .{} },
    }, 0..) |event, i| {
        _ = state.observe(&changed(.shiftKey()), true);
        try expect(state.observe(&event, true) == null);
        try equal(i < 4, state.observe(&changed(.{}), true) != null);
    }
}

test "contact identifiers retain the full ordered platform range" {
    const first: TouchId = .default;
    const last = TouchId.init(std.math.maxInt(u64));
    try equal(std.math.Order.lt, first.order(last));
    try equal(std.math.Order.gt, last.order(first));
    try equal(std.math.Order.eq, last.order(last));
}

test "drop path equality compares components without consuming parent segments" {
    const left: ExternalPaths = .init(&.{ "dir/./file", "a//b/" });
    const right: ExternalPaths = .init(&.{ "dir/file/", "a/b" });
    try expect(left.eql(right));
    try expect(!pathEql("./a", "a"));
    try expect(!pathEql("/a", "a"));
    try expect(!pathEql("a/b", "a"));
    try expect(!pathEql("a", "a/b"));
    try expect(!pathEql("dir/../a", "a"));
    try expect(pathEql("/./dir//file", "/dir/file"));
    const a: FileDragPaths = .{ .items = &.{.{ .path = "/dir/./file", .is_directory = false }} };
    const b: FileDragPaths = .{ .items = &.{.{ .path = "/dir/file", .is_directory = false }} };
    try expect(a.eql(b));
}

test "unavailable cwd skips only relative paths, cancellation releases partial native drags" {
    // Invalid paths intentionally exercise the warning path in this test.
    const log_level = testing.log_level;
    defer testing.log_level = log_level;
    testing.log_level = .err;
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const Cwd = struct {
        fn missing(_: ?*anyopaque, _: []u8) std.process.CurrentPathError!usize {
            return error.CurrentDirUnlinked;
        }
        fn canceled(_: ?*anyopaque, _: []u8) std.process.CurrentPathError!usize {
            return error.Canceled;
        }
        fn root(_: ?*anyopaque, buffer: []u8) std.process.CurrentPathError!usize {
            buffer[0] = '/';
            return 1;
        }
    };
    const input = [_]FileDragPaths.Entry{
        .{ .path = "/before", .is_directory = true },
        .{ .path = "./relative", .is_directory = false },
        .{ .path = "/after", .is_directory = false },
    };
    var io = testing.io;
    var table = io.vtable.*;
    io.vtable = &table;
    table.processCurrentPath = Cwd.missing;
    var partial = try FileDragPaths.init(testing.allocator, io, &input);
    defer partial.deinit(testing.allocator);
    try equal(2, partial.entries().len);
    try testing.expectEqualStrings("/before", partial.entries()[0].path);
    try testing.expectEqualStrings("/after", partial.entries()[1].path);
    table.processCurrentPath = Cwd.canceled;
    try testing.expectError(error.Canceled, FileDragPaths.init(testing.allocator, io, &input));
    table.processCurrentPath = Cwd.root;
    var rooted = try FileDragPaths.init(testing.allocator, io, &input);
    defer rooted.deinit(testing.allocator);
    try testing.expectEqualStrings("/relative", rooted.entries()[1].path);
}
