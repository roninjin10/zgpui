//! GPUI task scheduling. Zig rewrite under Apache-2.0 of
//! zed-industries/gpui crates/gpui_scheduler/src at
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Pass a thread-safe allocator and std.Io that outlive all handles. A future
//! declares Output and pub fn poll(*Self, Waker) Poll(Output). It may define
//! pub fn deinit(*Self) for cleanup on completion or cancellation. Transfer
//! owned fields out before returning them. Owned results can define deinit
//! too. Spawn moves its argument on success. A task is single-consumer.
//! Call deinit to cancel, detach to let it run, or poll it to completion.
//!
//! Runtime.scheduler() and executor.scheduler() are borrowed. Executors,
//! cloned handles and timers are owned. Deinitialize runtimes on the creating
//! thread. A backend can implement Scheduler.VTable and use Timer.init and
//! DedicatedExecutor.startThread without depending on the test loop.
//!
//! NativeRuntime.init(allocator, io, options) starts background workers.
//! Drive runtime.scheduler().tick() or run() on the main thread. Blocking
//! waits do not pump this queue. TestRuntime.init(allocator, io, config)
//! instead drives weighted, seed-replayable polls on its owner thread.
//! Its run() drains runnable work, and runWithClockAdvancement() also
//! advances through future deadlines. finish() checks foreign activity.
//! If opting into real blocking workers, keep the allocator and Io alive
//! through their completion, or retain the scheduler and call joinBlocking().
//!
//! A failed poll carries a Zig error. Native awaiters receive that error,
//! while test drivers also return it for detached tasks. Cancellation yields
//! error.TaskCancelled from blockOn or null from a fallible task. A timeout
//! leaves the caller's future in place for the next poll.

const core = @import("scheduler/core.zig");
const executors = @import("scheduler/executor.zig");
const testing = @import("scheduler/test_scheduler.zig");
const native = @import("scheduler/native.zig");

pub const Duration = core.Duration;
pub const Instant = core.Instant;
pub const SystemTime = core.SystemTime;
pub const Clock = core.Clock;
pub const TestClock = core.TestClock;
pub const LocalDispatch = core.LocalDispatch;
pub const Priority = core.Priority;
pub const ThreadPriority = core.ThreadPriority;
pub const SessionId = core.SessionId;
pub const SpawnTime = core.SpawnTime;
pub const RunnableMeta = core.RunnableMeta;
pub const RunnableBuilder = core.RunnableBuilder;
pub const Runnable = core.Runnable;
pub const Schedule = core.Schedule;
pub const ScheduleInfo = core.ScheduleInfo;
pub const Lifetime = core.Lifetime;
pub const WithInfo = core.WithInfo;
pub const Prepared = core.Prepared;
pub const Task = core.Task;
pub const AsyncTask = core.Task;
pub const FallibleTask = core.FallibleTask;
pub const AsyncFallibleTask = core.FallibleTask;
pub const Poll = core.Poll;
pub const Waker = core.Waker;
pub const WeakWaker = core.WeakWaker;
pub const Timer = core.Timer;
pub const Yield = core.Yield;
const sessions = @import("scheduler/local_session.zig");
pub const TurnKind = sessions.TurnKind;
pub const NextIdleTurn = sessions.NextIdleTurn;
pub const WakeStatus = sessions.WakeStatus;
pub const NotifyMode = sessions.NotifyMode;
pub const PerTurn = sessions.PerTurn;
pub const Coalesced = sessions.Coalesced;
pub const ForegroundSession = sessions.ForegroundSession;
pub const LocalSession = sessions.LocalSession;
pub const TestDriver = testing.TestScheduler;
pub const Scheduler = executors.Scheduler;
pub const BlockingFuture = executors.BlockingFuture;
pub const LocalExecutor = executors.LocalExecutor;
pub const SendLocalExecutor = executors.SendLocalExecutor;
pub const BackgroundExecutor = executors.BackgroundExecutor;
pub const DedicatedOptions = core.DedicatedOptions;
pub const DedicatedBuilder = executors.DedicatedBuilder;
pub const DedicatedExecutor = executors.DedicatedExecutor;
pub const ThreadLauncher = executors.ThreadLauncher;
pub const ThreadBody = executors.ThreadBody;
pub const ThreadControl = executors.ThreadControl;
pub const TestRuntime = testing.TestRuntime;
pub const TestScheduler = testing.TestScheduler;
pub const TestSchedulerConfig = testing.TestSchedulerConfig;
pub const SharedRng = testing.SharedRng;
pub const TickRange = testing.TickRange;
pub const SeededRng = testing.SeededRng;

pub const NativeRuntime = native.NativeRuntime;
pub const NativeScheduler = native.NativeScheduler;
pub const NativeOptions = native.NativeOptions;
pub const nativeBlock = native.block;

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("scheduler/tests.zig");
}
