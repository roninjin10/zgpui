//! Element animations. Zig rewrite under Apache-2.0 of
//! zed-industries/gpui crates/gpui/src/elements/animation.rs at
//! 8033604e6b36262fd4548998ff5d0091d824ff37. The typed spring driver
//! and analytic solver in spring.zig follow crates/gpui/src/spring.rs.
//!
//! At App startup call install(cx, local_executor). The App retains a clone
//! and captures a shared epoch. Drive the foreground scheduler on the window
//! thread and draw when Window.dirty is true. A host with its own timer loop
//! may instead capture syncedAnimationEpoch(cx) at startup and drive
//! nextDeadline(cx) and pollTimers(cx) against the awake clock. Route motion
//! preferences through setReduceMotion(cx, enabled). For timed sprites call
//! advanceSceneAnimations(window) before each presentation, even on reuse.
//!
//!     const pulse = Animation.init(.fromSeconds(1)).repeatSynced()
//!         .withEasing(easing.bounce(easing.easeInOut)).withMaxFps(30);
//!     const animated = withAnimation(Window, child, "pulse", pulse, resize);
//!     _ = try window.draw(animated);
//!
//! Supply resize as fn (E, f32) E or an object with a call method. A chain
//! adds an index before the value. A spring receives the resolved target
//! type. Errors propagate from callbacks. Wrappers are move-only, borrow
//! local ID names until draw ends, and own their input and callback values.
//! Callback pointers borrow their targets. Build a fresh wrapper each draw.
//! Consecutive frames and retained view records preserve animation state.
//! A wrapper dropped before conversion needs deinit(draw_allocator).
const std = @import("std");
const timeline = @import("animation/timeline.zig");
pub const Animation = timeline.Animation;
pub const Easing = timeline.Easing;
pub const Frame = timeline.Frame;
pub const NextFrame = timeline.NextFrame;
pub const Options = timeline.Options;
pub const easing = @import("easing.zig");
pub const transformation = @import("transformation.zig");

const springs = @import("spring.zig");
pub const SpringConfig = springs.SpringConfig;
pub const SpringAnimation = springs.SpringAnimation;
pub const SpringState = springs.SpringState;
pub const SpringPlayback = springs.SpringPlayback;
pub const SpringTarget = springs.SpringTarget;
pub const AnimationPhase = springs.AnimationPhase;
pub const spring = springs.SpringAnimation(void).init;
pub const SampledEasing = springs.SampledEasing;
pub const sampledEasing = springs.sampledEasing;

const runtime = @import("animation/runtime.zig");
pub const install = runtime.install;
pub const syncedAnimationEpoch = runtime.syncedAnimationEpoch;
pub const setReduceMotion = runtime.setReduceMotion;
pub const reduceMotion = runtime.reduceMotion;
pub const nextDeadline = runtime.nextDeadline;
pub const pollTimers = runtime.pollTimers;
pub const advanceSceneAnimations = runtime.advanceSceneAnimations;
const wrappers = @import("animation/elements.zig");
pub const AnimationElement = wrappers.AnimationElement;
pub const AnimationsElement = wrappers.AnimationsElement;
pub const SpringAnimationElement = wrappers.SpringAnimationElement;
pub const AnimationExt = wrappers.AnimationExt;
pub const withAnimation = wrappers.withAnimation;
pub const withAnimations = wrappers.withAnimations;
pub const withSpring = wrappers.withSpring;

test "animation boundaries and exact step deadlines" {
    const t = std.testing;
    const once = Animation.init(.fromSeconds(1));
    const end = std.Io.Timestamp.fromNanoseconds(1_000_000_000);
    const just_after = end.addDuration(.fromMilliseconds(1));
    try t.expectEqual(NextFrame.immediate, once.frame(.zero, end, .{}).next);
    try t.expectEqual(NextFrame.done, once.frame(.zero, just_after, .{}).next);
    try t.expectEqual(1, once.repeat().frame(.zero, end, .{}).delta);
    try t.expectEqual(0, once.repeatSynced().frame(.zero, end, .{}).delta);
    const stepped = once.withSteps(7);
    try t.expectEqual(142_857_143, stepped.frame(.zero, .zero, .{}).next.at.nanoseconds);
    try t.expectEqual(NextFrame.done, stepped.frame(.zero, end, .{}).next);
    try t.expectEqual(0, stepped.repeat().frame(.zero, end, .{}).delta);
}

test "animation easing handles value curves, plain functions and sampled spring overshoot" {
    const t = std.testing;
    const once = Animation.init(.fromSeconds(1));
    try t.expectEqual(0.25, once.withEasing(easing.quadratic).easing.sample(0.5));
    try t.expectEqual(0.25, once.withEasing(easing.bounce(easing.quadratic)).easing.sample(0.75));
    try t.expectEqual(0.5, once.withEasing(transformation.Easing.ease_in_out).easing.sample(0.5));
    const curve = sampledEasing(.init(100, 6, 1), 0.001);
    const duration = curve.duration;
    try t.expect(duration.nanoseconds > 0 and duration.nanoseconds < std.Io.Duration.max.nanoseconds);
    const eased = Animation.init(duration).withEasing(curve);
    try t.expectEqual(0, eased.easing.sample(0));
    try t.expectEqual(1, eased.easing.sample(1));
    try t.expect(eased.easing.sample(0.125) > 1);
}

test {
    _ = @import("animation/tests.zig");
}
