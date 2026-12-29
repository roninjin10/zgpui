//! zgpui, a Zig rewrite of GPUI.
const action = @import("action.zig");

pub const Action = action.Action;
pub const ActionBuildError = action.ActionBuildError;
pub const ActionRegistry = action.ActionRegistry;
pub const NoAction = action.NoAction;
pub const Unbind = action.Unbind;
pub const UnitAction = action.UnitAction;
pub const isNoAction = action.isNoAction;
pub const isUnbind = action.isUnbind;

pub const geometry = @import("geometry.zig");
pub const Pixels = geometry.Pixels;
pub const PrecisePixels = geometry.PrecisePixels;
pub const ScaledPixels = geometry.ScaledPixels;
pub const DevicePixels = geometry.DevicePixels;
pub const Rems = geometry.Rems;
pub const Radians = geometry.Radians;
pub const Percentage = geometry.Percentage;
pub const px = geometry.px;
pub const rems = geometry.rems;
pub const radians = geometry.radians;
pub const degrees = geometry.degrees;
pub const gradians = geometry.gradians;
pub const turns = geometry.turns;
pub const percentage = geometry.percentage;
pub const canonicalFloatBits = geometry.canonicalFloatBits;
pub const canonicalFloatCmp = geometry.canonicalFloatCmp;
pub const AbsoluteLength = geometry.AbsoluteLength;
pub const DefiniteLength = geometry.DefiniteLength;
pub const Length = geometry.Length;
pub const relative = geometry.relative;
pub const phi = geometry.phi;
pub const auto = geometry.auto;
pub const Axis = geometry.Axis;
pub const Anchor = geometry.Anchor;
pub const GridLocation = geometry.GridLocation;
pub const GridPlacement = geometry.GridPlacement;
pub const half = geometry.half;
pub const isZero = geometry.isZero;
pub const along = geometry.along;
pub const applyAlong = geometry.applyAlong;
pub const point = geometry.point;
pub const size = geometry.size;
pub const bounds = geometry.bounds;
pub const PointRefinement = geometry.PointRefinement;
pub const Point = geometry.Point;
pub const SizeRefinement = geometry.SizeRefinement;
pub const Size = geometry.Size;
pub const BoundsRefinement = geometry.BoundsRefinement;
pub const Bounds = geometry.Bounds;
pub const EdgesRefinement = geometry.EdgesRefinement;
pub const Edges = geometry.Edges;
pub const CornersRefinement = geometry.CornersRefinement;
pub const Corners = geometry.Corners;

pub const easing = @import("easing.zig");
pub const linear = easing.linear;
pub const quadratic = easing.quadratic;
pub const easeInOut = easing.easeInOut;
pub const easeOutQuint = easing.easeOutQuint;
pub const heartbeat = easing.heartbeat;
pub const bounce = easing.bounce;
pub const pulsatingBetween = easing.pulsatingBetween;

pub const transformation = @import("transformation.zig");
pub const TransformationMatrix = transformation.TransformationMatrix;
pub const Transformation = transformation.Transformation;
pub const Easing = transformation.Easing;
pub const TimedTransformation = transformation.TimedTransformation;

pub const color = @import("color.zig");
pub const rgb = color.rgb;
pub const rgba = color.rgba;
pub const swapRgbaPaToBgra = color.swapRgbaPaToBgra;
pub const unpremultiply = color.unpremultiply;
pub const Rgba = color.Rgba;
pub const hsla = color.hsla;
pub const opaqueGrey = color.opaqueGrey;
pub const transparentWhite = color.transparentWhite;
pub const yellow = color.yellow;
pub const red = color.red;
pub const green = color.green;
pub const blue = color.blue;
pub const black = color.black;
pub const white = color.white;
pub const transparentBlack = color.transparentBlack;
pub const Hsla = color.Hsla;
pub const BackgroundTag = color.BackgroundTag;
pub const ColorSpace = color.ColorSpace;
pub const LinearColorStop = color.LinearColorStop;
pub const Background = color.Background;
pub const solidBackground = color.solidBackground;
pub const patternSlash = color.patternSlash;
pub const checkerboard = color.checkerboard;
pub const linearColorStop = color.linearColorStop;
pub const linearGradient = color.linearGradient;

pub const colors = @import("colors.zig");
pub const DefaultAppearance = colors.DefaultAppearance;
pub const Colors = colors.Colors;
pub const GlobalColors = colors.GlobalColors;
pub const defaultColors = colors.defaultColors;

pub const spring = @import("spring.zig");
pub const SpringState = spring.SpringState;
pub const SpringConfig = spring.SpringConfig;
pub const AnimationPhase = spring.AnimationPhase;
pub const Interpolate = spring.Interpolate;
pub const SpringTarget = spring.SpringTarget;
pub const SpringPlayback = spring.SpringPlayback;
pub const SpringAnimation = spring.SpringAnimation;
pub const SpringElementState = spring.SpringElementState;
pub const SampledEasing = spring.SampledEasing;
pub const sampledEasing = spring.sampledEasing;

pub const keystroke = @import("keystroke.zig");
pub const OperatingSystem = keystroke.OperatingSystem;
pub const PlatformTarget = keystroke.PlatformTarget;
pub const PlatformInfo = keystroke.PlatformInfo;
pub const Capslock = keystroke.Capslock;
pub const Modifiers = keystroke.Modifiers;
pub const keystroke_parse_expected_message = keystroke.keystroke_parse_expected_message;
pub const KEYSTROKE_PARSE_EXPECTED_MESSAGE = keystroke.keystroke_parse_expected_message;
pub const InvalidKeystrokeError = keystroke.InvalidKeystrokeError;
pub const Keystroke = keystroke.Keystroke;
pub const KeybindingKeystroke = keystroke.KeybindingKeystroke;
pub const KeystrokeDisplay = keystroke.KeystrokeDisplay;
pub const KeyEquivalents = keystroke.KeyEquivalents;
pub const PlatformKeyboardMapper = keystroke.PlatformKeyboardMapper;
pub const DummyKeyboardMapper = keystroke.DummyKeyboardMapper;
pub const PlatformKeyboardLayout = keystroke.PlatformKeyboardLayout;

pub const keymap = @import("keymap.zig");
pub const BindingIndex = keymap.BindingIndex;
pub const KeyBinding = keymap.KeyBinding;
pub const KeyBindingContextPredicate = keymap.KeyBindingContextPredicate;
pub const KeyBindingMetaIndex = keymap.KeyBindingMetaIndex;
pub const KeyContext = keymap.KeyContext;
pub const ContextEntry = keymap.ContextEntry;
pub const KeymapVersion = keymap.KeymapVersion;
pub const Keymap = keymap.Keymap;

pub const entity = @import("entity.zig");
pub const Entity = entity.Entity;
pub const AnyEntity = entity.AnyEntity;
pub const WeakEntity = entity.WeakEntity;
pub const AnyWeakEntity = entity.AnyWeakEntity;
pub const EntityId = entity.EntityId;
pub const Reservation = entity.Reservation;
pub const GpuiBorrow = entity.GpuiBorrow;
pub const EntityMap = entity.EntityMap;
pub const EntitySet = entity.EntitySet;

pub const subscription = @import("subscription.zig");
pub const Subscription = subscription.Subscription;
pub const SubscriberSet = subscription.SubscriberSet;
pub const SingleSubscriberSet = subscription.SingleSubscriberSet;

pub const arena = @import("arena.zig");
pub const ArenaBox = arena.ArenaBox;
pub const Arena = arena.Arena;

pub const queue = @import("queue.zig");
pub const PriorityQueueReceiver = queue.PriorityQueueReceiver;
pub const PriorityQueueSender = queue.PriorityQueueSender;
pub const PriorityQueue = queue.PriorityQueue;

pub const shared_string = @import("shared_string.zig");
pub const SharedString = shared_string.SharedString;

pub const shared_uri = @import("shared_uri.zig");
pub const SharedUri = shared_uri.SharedUri;

pub const arc_cow = @import("arc_cow.zig");
pub const Arc = arc_cow.Arc;
pub const ArcCow = arc_cow.ArcCow;
pub const ArcCowStr = arc_cow.ArcCowStr;

pub const refineable = @import("refineable.zig");
pub const Refineable = refineable.Refineable;
pub const Refinement = refineable.Refinement;
pub const Cascade = refineable.Cascade;
pub const CascadeSlot = refineable.CascadeSlot;

test {
    _ = action;
    _ = geometry;
    _ = easing;
    _ = transformation;
    _ = color;
    _ = colors;
    _ = spring;
    _ = keystroke;
    _ = keymap;
    _ = entity;
    _ = subscription;
    _ = arena;
    _ = queue;
    _ = shared_string;
    _ = shared_uri;
    _ = arc_cow;
    _ = refineable;
}
