//! Persistent window frames and cached view replay. Zig rewrite under Apache-2.0
//! of crates/gpui/src/window/{frame_records,replay}.rs and the frame storage
//! in crates/gpui/src/window.rs from zed-industries/gpui
//! 8033604e6b36262fd4548998ff5d0091d824ff37.
//!
//! Window integration
//!
//! * Define a payload namespace P with MouseListener, TooltipRequest,
//!   InputHandler and Element. Optional Hitbox defaults to native_view.Hitbox.
//!   Use PointerPayloads(pointer, InputHandler, Element) for window_pointer.zig.
//! * Keep window.element_states at a stable address. Frame(P).init(allocator,
//!   dispatch_tree, &window.element_states) takes the tree on success, borrows
//!   the states, and owns its Scene, records, deferred draws and tab stops.
//!   Return the previous platform handler with records.restoreInputHandler
//!   before beginFrame(). Take the new one after finishFrame(window_active).
//! * Bracket fresh subtrees with beginPrepaint()/endPrepaint() and
//!   beginPaint(id)/endPaint(). Reuse via reusePrepaintRecord(id, focus_id)
//!   and reusePaintRecord(id, &prepaint_layouts, &paint_layouts, layouts).
//!   Record dispatch nodes with pushDispatchNode()/popDispatchNode(). Use
//!   preparePaint() after prepaint and before the first root primitive.
//!   Layout scopes to drop are in freed.layout_scopes.items until beginFrame.
//!   Retry a failed finishFrame directly. For failed drawing, unwind callbacks,
//!   call restartFrame(), reset host layout caches and redraw from the root.
//! * Call frame.bindPointer(&pointer.frame) once when using WindowPointer.
//!   Register pointer output on WindowPointer and use its hit testing and
//!   input dispatch. The frame captures and replays pointer ranges automatically.
//!   Without that binding the records expose the equivalent individual lanes.
//! * WindowMethods(Window) supplies prepaintView, paintView and transact. See replay.zig
//!   for the host hooks. FrameRecords(P) can also be used independently.
//!   Pushed listeners, requests, handlers and deferred elements transfer on
//!   success. Primitives, tab handles, strings and cache-key inputs are borrowed.
//!   Types owning resources implement deinit() or deinit(allocator).
//!   Record pointers are invalidated by record allocation. Retain IDs instead.
pub const FrameRecordId = @import("element.zig").FrameRecordId;
pub const Frame = @import("frame_records/frame.zig").Frame;
pub const FrameRecords = @import("frame_records/records.zig").FrameRecords;
pub const FrameRecord = @import("frame_records/records.zig").FrameRecord;
pub const PointerPayloads = @import("frame_records/pointer.zig").PointerPayloads;
pub const WindowMethods = @import("frame_records/replay.zig").WindowMethods;
pub const ViewRecording = @import("frame_records/replay.zig").ViewRecording;
pub const ViewCacheKey = @import("frame_records/replay.zig").ViewCacheKey;
pub const LayoutRange = @import("frame_records/replay.zig").LayoutRange;
pub const DeferredDraw = @import("frame_records/deferred.zig").DeferredDraw;
pub const DeferredDrawId = types.DeferredDrawId;
pub const FreedRecords = types.FreedRecords;
pub const FrameRecordsCheckpoint = types.FrameRecordsCheckpoint;
pub const CheckoutSlot = types.CheckoutSlot;
pub const Child = types.Child;
pub const GroupHitbox = types.GroupHitbox;
pub const GroupState = types.GroupState;
pub const InspectorElementId = @import("frame_records/metadata.zig").InspectorElementId;
pub const FrameOracleSnapshot = @import("frame_records/metadata.zig").FrameOracleSnapshot;
pub const WindowControlHitbox = types.WindowControlHitbox;
pub const WindowControlArea = types.WindowControlArea;
pub const CursorStyleRequest = types.CursorStyleRequest;
pub const FrameDirtyAccumulator = types.FrameDirtyAccumulator;
pub const DebugBoundsMap = types.DebugBoundsMap;
const types = @import("frame_records/types.zig");

test {
    _ = @import("frame_records/tests.zig");
}
