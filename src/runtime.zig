//! Host-driven, deterministic runtime loop core.
//!
//! This module implements the host update contract described in
//! `docs/Runtime.md` without owning a scheduler, main loop, thread or heap
//! allocation. One execution context owns a `Runtime` and drives it by calling
//! `update` from an existing loop or platform callback. Headless tests drive
//! the same entry point with a fake host and clock.
//!
//! # Ownership and borrowed data
//!
//! `Runtime` owns no allocation and exposes no allocator. Its host and hook
//! contexts, and the caller-provided event scratch slice, are borrowed and must
//! outlive every call to `Runtime`; the runtime must stay at a stable address
//! while a callback can call back into it. `poll_events` fills the borrowed
//! event slice with shallow event values. Text and composition byte slices are
//! borrowed, not copied. They must stay valid through event delivery; if a
//! delivery callback returns `.failed`, the runtime retains the same batch for
//! retry, so referenced bytes must remain valid until delivery succeeds or
//! `shutdown` clears the batch.
//!
//! # Single-context execution and reentrancy
//!
//! One context owns mutation, dispatch and delivery. `Runtime` is not
//! thread-safe and requires no worker thread. If a host adds workers, they must
//! send owned messages through a host-provided synchronized queue boundary and
//! must not touch a `Runtime` or borrowed scene pointers; the single context
//! drains that queue as events or messages.
//!
//! Callbacks must not recursively enter `update`; a nested call returns
//! `error.ReentrantUpdate` before changing any state. Work requested from a
//! callback is recorded for the next turn rather than extending the current
//! one. Each update runs at most one input batch (bounded by the event scratch
//! capacity), one pass of each phase hook and one present call, so requesting
//! more work from a callback cannot starve input or loop within a turn.
//!
//! # Pending work and mapping to core invalidation
//!
//! `Work` is a small independent bit set. Repeated requests coalesce, and
//! consuming one kind never clears another. `Runtime` stays decoupled from
//! `core`; an application adapter can translate independent node or scene
//! flags into `Work` without storing runtime state in core:
//!
//! - `input`: queued host input/messages or a control wakeup event.
//! - `layout`: invalid constraints, measurements or structure.
//! - `paint`: pending `paint_pending`/visual damage.
//! - `semantics`: pending semantic or accessibility updates.
//! - `animation`: active animation or state transition work.
//! - `deadline`: a due timer, or an explicit timer work request.
//!
//! The adapter requests the corresponding `WorkKind` when a core flag is set,
//! and consumes the core flag only after the matching phase hook returns
//! `.ok` (translating core `takePaintRequest`/`takeLayoutRequest`/
//! `takeSemanticsRequest` at that boundary). Failure returns `.failed` so the
//! runtime restores that kind, and `.blocked` lets a backend wait for capacity
//! without losing work.
//!
//! # Wakeups
//!
//! `request_wakeup` is called only when immediate work remains or a deadline is
//! scheduled. Repeated work requests coalesce to one wakeup per armed change.
//! The runtime resets its armed state when `update` begins, because the host
//! has consumed the callback. `request_wakeup` must latch/coalesce the request
//! until the host runs `update`; the host must arm its wait and recheck the
//! latch so an event arriving between an empty poll and the wait is not lost.
//! A deadline at or before the host's current time must be treated as
//! immediate. A host that cannot block can use the same pending-work query and
//! wakeup contract for its next callback.
//!
//! # Failure, backpressure and shutdown
//!
//! Phase hooks return `Step`. `.ok` consumes that phase's snapshot. `.failed`
//! restores only that kind for retry and requests immediate work. `.blocked`
//! restores the kind as well but records it as blocked and does not request a
//! wakeup, so a full presentation backend is not polled in a spin. A host
//! `wake.completion` event or `notifyCapacity` clears blocked work; a
//! completion event delivered in the same update lets the later phase run.
//! Failed input delivery retains the batch and retries it before polling new
//! events, preserving order. `shutdown` cancels queued work, held events,
//! deadlines and blocked state; after it, no callback runs and no wakeup is
//! requested. A host may cancel any already-armed platform callback.

const std = @import("std");

/// Independent units of pending work. Kinds are bits in `Work`; they are not a
/// phase ordering by themselves (see `Runtime.update` for the fixed order).
pub const WorkKind = enum(u3) {
    input = 0,
    animation,
    deadline,
    layout,
    semantics,
    paint,
};

/// A coalescing set of independent pending work kinds.
///
/// Requesting an already-set kind is a no-op. `take` clears one kind and leaves
/// all others untouched. The storage is a small value type intended to live in
/// the caller's `Runtime` or work-state adapter.
pub const Work = struct {
    bits: u8 = 0,

    pub const none: Work = .{};

    fn bit(kind: WorkKind) u8 {
        return @as(u8, 1) << @backingInt(kind);
    }

    pub fn mark(self: *Work, kind: WorkKind) void {
        self.bits |= bit(kind);
    }

    pub fn clear(self: *Work, kind: WorkKind) void {
        self.bits &= ~bit(kind);
    }

    pub fn contains(self: Work, kind: WorkKind) bool {
        return (self.bits & bit(kind)) != 0;
    }

    /// Clears `kind` and reports whether it was set. Other kinds are unchanged.
    pub fn take(self: *Work, kind: WorkKind) bool {
        const had = self.contains(kind);
        self.clear(kind);
        return had;
    }

    pub fn isEmpty(self: Work) bool {
        return self.bits == 0;
    }

    pub fn count(self: Work) u8 {
        return @popCount(self.bits);
    }

    pub fn merge(self: *Work, other: Work) void {
        self.bits |= other.bits;
    }

    /// Returns the kinds in `self` that are not in `other`.
    pub fn without(self: Work, other: Work) Work {
        return .{ .bits = self.bits & ~other.bits };
    }

    pub fn eql(self: Work, other: Work) bool {
        return self.bits == other.bits;
    }
};

/// Result of a phase hook, delivery callback or present sink.
///
/// - `.ok`: the phase completed and its snapshot may be consumed.
/// - `.failed`: transient failure; the kind is restored for retry and an
///   immediate wakeup is requested.
/// - `.blocked`: the backend or hook cannot proceed until capacity/completion;
///   work is restored as blocked and no wakeup is requested for it.
pub const Step = enum {
    ok,
    failed,
    blocked,
};

/// Wakeup request derived from remaining immediate work and deadlines.
///
/// `none` is never passed to `Host.request_wakeup`; it only appears in queries
/// and reports. `at` is a monotonic timestamp in nanoseconds; a host must treat
/// a timestamp at or before its current time as immediate.
pub const Wake = union(enum) {
    none,
    immediate,
    at: i64,

    pub fn eql(a: Wake, b: Wake) bool {
        return switch (a) {
            .none => switch (b) {
                .none => true,
                else => false,
            },
            .immediate => switch (b) {
                .immediate => true,
                else => false,
            },
            .at => |ta| switch (b) {
                .at => |tb| ta == tb,
                else => false,
            },
        };
    }

    pub fn isNone(self: Wake) bool {
        return switch (self) {
            .none => true,
            else => false,
        };
    }

    pub fn isImmediate(self: Wake) bool {
        return switch (self) {
            .immediate => true,
            else => false,
        };
    }

    pub fn deadline(self: Wake) ?i64 {
        return switch (self) {
            .at => |value| value,
            else => null,
        };
    }
};

pub const Modifiers = packed struct {
    shift: bool = false,
    control: bool = false,
    alt: bool = false,
    primary: bool = false,
};

pub const PointerPhase = enum {
    down,
    move,
    up,
    cancel,
};

/// Normalized keyboard event. Text and composition are separate variants.
pub const KeyEvent = struct {
    key: u32,
    pressed: bool,
    repeat: bool = false,
    mods: Modifiers = .{},
    timestamp_ns: i64 = 0,
};

/// Committed or provisional text input, kept distinct from key events.
pub const TextEvent = struct {
    bytes: []const u8,
    timestamp_ns: i64 = 0,
};

/// IME composition update, kept distinct from key and text events.
pub const CompositionEvent = struct {
    bytes: []const u8,
    cursor: usize = 0,
    committed: bool = false,
    timestamp_ns: i64 = 0,
};

/// Pointer event with adapter-normalized logical coordinates and timestamp.
pub const PointerEvent = struct {
    id: u32 = 0,
    phase: PointerPhase,
    x: f32,
    y: f32,
    timestamp_ns: i64 = 0,
};

/// Application or worker message delivered through the single-context queue.
pub const MessageEvent = struct {
    tag: u32,
    value: u64 = 0,
    timestamp_ns: i64 = 0,
};

/// Adapter-normalized viewport size in logical units.
pub const ResizeEvent = struct {
    width: u32,
    height: u32,
};

/// Adapter-normalized scale factor (logical to physical multiplier).
pub const ScaleEvent = struct {
    scale: f32,
};

pub const WakeReason = enum {
    /// Backend completed work or freed presentation capacity.
    completion,
    /// Host reported visual damage without a scene state change.
    repaint,
};

pub const WakeEvent = struct {
    reason: WakeReason,
};

/// Closed host event set. Bundled text and composition bytes are borrowed; see
/// the module documentation for their lifetime.
pub const Event = union(enum) {
    key: KeyEvent,
    text: TextEvent,
    composition: CompositionEvent,
    pointer: PointerEvent,
    message: MessageEvent,
    resize: ResizeEvent,
    scale: ScaleEvent,
    wake: WakeEvent,
};

/// Current logical viewport and scale, updated from host events.
pub const Viewport = struct {
    width: u32 = 0,
    height: u32 = 0,
    scale: f32 = 1.0,
};

/// Frame metadata passed by value to the optional present sink. The runtime
/// does not own command buffers or inspect application frame storage; the host
/// context locates those. `sequence` starts at one and advances only when a
/// present call returns `.ok`.
pub const Frame = struct {
    sequence: u64,
    viewport: Viewport,
};

/// Result of one nonblocking `Host.poll_events` call.
///
/// `count` is the number of events copied into the caller's slice in arrival
/// order, clamped by the runtime to the slice length. `more` means ready events
/// remain queued after those copied. `step` reports poll availability:
/// `.failed` restores input work for retry, `.blocked` restores it as blocked.
pub const PollResult = struct {
    count: usize = 0,
    more: bool = false,
    step: Step = .ok,
};

/// Host boundary: an explicitly borrowed opaque context plus function
/// pointers. Typed adapters cast `context` once at this boundary and establish
/// alignment and lifetime; no erased context spreads into runtime state.
///
/// Contract:
/// - `poll_events` is nonblocking, copies up to `out.len` ready events in
///   arrival order, and returns `.more` when additional events remain.
/// - `now_ns` is a monotonic clock in nanoseconds.
/// - `request_wakeup` receives only `.immediate` or `.at` and must latch the
///   earliest request until the host calls `update`; an event arriving between
///   an empty poll and the wait must still cause `update` to run.
/// - `present`, when provided, is called only for visual work. `.blocked`
///   means capacity is unavailable; the host wakes the runtime with a
///   completion event (or `notifyCapacity`) rather than a busy loop.
pub const Host = struct {
    context: *anyopaque,
    poll_events: *const fn (context: *anyopaque, out: []Event) PollResult,
    now_ns: *const fn (context: *anyopaque) i64,
    request_wakeup: *const fn (context: *anyopaque, wake: Wake) void,
    present: ?*const fn (context: *anyopaque, frame: Frame) Step = null,
};

const HookFn = *const fn (context: ?*anyopaque, runtime: *Runtime, now_ns: i64) Step;
const DeliverFn = *const fn (context: ?*anyopaque, runtime: *Runtime, events: []const Event) Step;

/// Optional phase callbacks. Each receives the same borrowed host-restored
/// context and the `*Runtime` for the duration of the call. Callbacks must not
/// retain `runtime` or event slices past return, must not move the runtime, and
/// should call `runtime.request`/`requestDeadline`/`shutdown` instead of
/// recursively calling `update`. Returning `.failed` or `.blocked` restores
/// that phase's work.
pub const Hooks = struct {
    context: ?*anyopaque = null,
    /// Delivers one drained input/message/control batch in arrival order.
    deliver_events: ?DeliverFn = null,
    /// Applies due animation and state transitions.
    animation: ?HookFn = null,
    /// Handles a due timer/deadline.
    deadline: ?HookFn = null,
    /// Recomputes layout for invalid constraints/measurements.
    layout: ?HookFn = null,
    /// Publishes semantic changes independently of drawing.
    semantics: ?HookFn = null,
    /// Generates visual commands/frame state before `Host.present`.
    paint: ?HookFn = null,
};

pub const UpdateStatus = enum {
    /// At least one phase, event batch or frame ran.
    active,
    /// No phase work was needed (input was checked nonblockingly).
    idle,
    /// The runtime is shut down; nothing was called or delivered.
    shutdown,
};

/// Result of one `update` for host diagnostics and loop decisions.
pub const UpdateReport = struct {
    status: UpdateStatus = .idle,
    events_delivered: usize = 0,
    frame_submitted: bool = false,
    wake: Wake = .none,
    pending: Work = .none,
    blocked_work: Work = .none,
};

pub const UpdateError = error{ReentrantUpdate};

/// Deterministic single-context runtime state. Owns no memory and allocates
/// nothing. Construct with `init`; the address must remain stable while
/// callbacks can call `request`, `shutdown` or attempt `update`.
pub const Runtime = struct {
    host: Host,
    hooks: Hooks,
    event_buffer: []Event,

    pending: Work = .none,
    deferred: Work = .none,
    blocked: Work = .none,
    deadline_ns: ?i64 = null,
    deferred_deadline_ns: ?i64 = null,
    armed: Wake = .none,

    viewport_state: Viewport = .{},
    submitted_frames: u64 = 0,
    held_events: usize = 0,
    held_more: bool = false,
    in_update: bool = false,
    shutdown_flag: bool = false,

    /// Borrows `host`, `hooks` and `event_buffer` for the lifetime of this
    /// value. Returns `error.EmptyEventBuffer` when no batch scratch is given.
    pub fn init(host: Host, hooks: Hooks, event_buffer: []Event) error{EmptyEventBuffer}!Runtime {
        if (event_buffer.len == 0) return error.EmptyEventBuffer;
        return .{
            .host = host,
            .hooks = hooks,
            .event_buffer = event_buffer,
        };
    }

    /// Cancels all queued work and held events. Owns no allocation, so there is
    /// nothing to free; borrowed host/hook storage remains the caller's.
    pub fn deinit(self: *Runtime) void {
        self.shutdown();
    }

    /// Stops delivery and clears all queued work, deadlines, blocked state and
    /// retained event slices. Idempotent. Safe to call from a hook: the
    /// enclosing update aborts remaining phases and requests no wakeup.
    pub fn shutdown(self: *Runtime) void {
        self.shutdown_flag = true;
        self.pending = .none;
        self.deferred = .none;
        self.blocked = .none;
        self.deadline_ns = null;
        self.deferred_deadline_ns = null;
        self.armed = .none;
        self.held_events = 0;
        self.held_more = false;
    }

    pub fn isShutdown(self: *const Runtime) bool {
        return self.shutdown_flag;
    }

    /// Requests one independent work kind. Repeated requests coalesce. Outside
    /// an update, an immediate wakeup is armed once for the new plan. During
    /// an update the request is recorded for the next turn and never extends
    /// the current one. Ignored after shutdown.
    pub fn request(self: *Runtime, kind: WorkKind) void {
        if (self.shutdown_flag) return;
        if (self.in_update) {
            self.deferred.mark(kind);
            return;
        }
        self.pending.mark(kind);
        self.scheduleWakeup();
    }

    /// Schedules an optional timer at `deadline_ns` (monotonic nanoseconds).
    /// Earlier deadlines win and repeated later requests coalesce without a
    /// new wakeup. Outside an update this arms the host; during an update the
    /// deadline applies from the next turn. Ignored after shutdown.
    pub fn requestDeadline(self: *Runtime, deadline_ns: i64) void {
        if (self.shutdown_flag) return;
        if (self.in_update) {
            self.deferred_deadline_ns = earlier(self.deferred_deadline_ns, deadline_ns);
            return;
        }
        self.deadline_ns = earlier(self.deadline_ns, deadline_ns);
        self.scheduleWakeup();
    }

    /// Clears blocked work after capacity becomes available out of band. This
    /// is equivalent to a `wake.completion` event for adapters without an
    /// event queue. Clears nothing when shut down; schedules a wakeup for the
    /// now-runnable work when called outside an update.
    pub fn notifyCapacity(self: *Runtime) void {
        if (self.shutdown_flag) return;
        self.blocked = .none;
        self.scheduleWakeup();
    }

    /// Arms the host for the current pending-work/deadline plan, coalescing
    /// repeated calls with the same plan. Does nothing during an update (the
    /// end of the update arms once) or when idle/shut down.
    pub fn scheduleWakeup(self: *Runtime) void {
        if (self.shutdown_flag or self.in_update) return;
        const now_ns = self.host.now_ns(self.host.context);
        _ = self.armWakeupAt(now_ns);
    }

    /// Work queued for the next turn (including requests recorded so far in a
    /// running callback). Blocked kinds remain present here until completed.
    pub fn pendingWork(self: *const Runtime) Work {
        return self.effectivePending();
    }

    /// Kinds currently waiting for host capacity/completion.
    pub fn blockedWork(self: *const Runtime) Work {
        return self.blocked;
    }

    /// True when runnable work exists that is not blocked on capacity.
    pub fn hasImmediateWork(self: *const Runtime) bool {
        if (self.shutdown_flag) return false;
        return !self.effectivePending().without(self.blocked).isEmpty();
    }

    /// Earliest scheduled deadline, or null when none is pending. The caller
    /// compares it with its monotonic clock; it may already be due.
    pub fn nextDeadline(self: *const Runtime) ?i64 {
        if (self.shutdown_flag) return null;
        return self.effectiveDeadline();
    }

    /// Next wakeup the host needs: none when idle or only blocked, immediate
    /// for runnable work or a due deadline, else the earliest deadline.
    pub fn nextWake(self: *const Runtime, now_ns: i64) Wake {
        if (self.shutdown_flag) return .none;
        if (self.hasImmediateWork()) return .immediate;
        if (self.effectiveDeadline()) |deadline| {
            if (deadline <= now_ns) return .immediate;
            return .{ .at = deadline };
        }
        return .none;
    }

    pub fn viewport(self: *const Runtime) Viewport {
        return self.viewport_state;
    }

    pub fn submittedFrames(self: *const Runtime) u64 {
        return self.submitted_frames;
    }

    /// Runs at most one bounded turn:
    ///
    /// 1. Poll/deliver one input/message/control batch (retaining a failed
    ///    batch for retry). Resize/scale update `viewport` and request layout +
    ///    paint; host repaint requests paint; completion clears blocked work.
    /// 2. Run due animation, deadline, layout, semantics and paint/present
    ///    phases in that order, each at most once from the turn's snapshot.
    /// 3. Merge requests made during the turn for the next turn, report
    ///    remaining work and arm at most one wakeup.
    ///
    /// Requests made during callbacks never run in the same turn. Nested calls
    /// return `error.ReentrantUpdate` without changing state.
    pub fn update(self: *Runtime) UpdateError!UpdateReport {
        if (self.in_update) return error.ReentrantUpdate;
        if (self.shutdown_flag) return .{ .status = .shutdown };

        self.in_update = true;
        defer self.in_update = false;
        // The host consumed the previously armed callback when it entered us.
        self.armed = .none;

        const now_ns = self.host.now_ns(self.host.context);
        var turn = self.pending;
        self.pending = .none;
        self.deferred = .none;
        self.deferred_deadline_ns = null;

        if (self.deadline_ns) |deadline| {
            if (deadline <= now_ns) {
                self.deadline_ns = null;
                turn.mark(.deadline);
            }
        }

        var remaining: Work = .none;
        var report: UpdateReport = .{};
        var did_work = false;

        self.processInput(&turn, &remaining, &report, &did_work);
        if (self.shutdown_flag) return self.aborted(report);

        self.runPhase(.animation, self.hooks.animation, &turn, &remaining, now_ns, &did_work);
        if (self.shutdown_flag) return self.aborted(report);

        self.runPhase(.deadline, self.hooks.deadline, &turn, &remaining, now_ns, &did_work);
        if (self.shutdown_flag) return self.aborted(report);

        self.runPhase(.layout, self.hooks.layout, &turn, &remaining, now_ns, &did_work);
        if (self.shutdown_flag) return self.aborted(report);

        self.runPhase(.semantics, self.hooks.semantics, &turn, &remaining, now_ns, &did_work);
        if (self.shutdown_flag) return self.aborted(report);

        self.runPaint(&turn, &remaining, now_ns, &did_work, &report);
        if (self.shutdown_flag) return self.aborted(report);

        self.pending = remaining;
        self.pending.merge(self.deferred);
        self.deferred = .none;
        if (self.deferred_deadline_ns) |deadline| {
            self.deadline_ns = earlier(self.deadline_ns, deadline);
            self.deferred_deadline_ns = null;
        }
        // Blocked state only ever describes work that is still pending.
        self.blocked.bits &= self.pending.bits;

        report.status = if (did_work) .active else .idle;
        report.pending = self.pending;
        report.blocked_work = self.blocked;
        report.wake = self.armWakeupAt(now_ns);
        return report;
    }

    fn aborted(self: *Runtime, report: UpdateReport) UpdateReport {
        _ = self;
        var out = report;
        out.status = .shutdown;
        out.wake = .none;
        out.pending = .none;
        out.blocked_work = .none;
        return out;
    }

    fn processInput(
        self: *Runtime,
        turn: *Work,
        remaining: *Work,
        report: *UpdateReport,
        did_work: *bool,
    ) void {
        const had_input = turn.take(.input);

        if (self.held_events > 0) {
            const batch = self.event_buffer[0..self.held_events];
            const batch_more = self.held_more;
            did_work.* = true;
            const step: Step = if (self.hooks.deliver_events) |hook|
                hook(self.hooks.context, self, batch)
            else
                .ok;
            if (self.shutdown_flag) return;
            switch (step) {
                .ok => {
                    self.applyHostEvents(batch);
                    report.events_delivered += batch.len;
                    self.held_events = 0;
                    self.held_more = false;
                    self.blocked.clear(.input);
                    if (batch_more) remaining.mark(.input);
                },
                .failed, .blocked => {
                    // Retain the exact batch and retry before polling new events.
                    self.held_events = batch.len;
                    self.held_more = batch_more;
                    remaining.mark(.input);
                    self.blocked.clear(.input);
                },
            }
            return;
        }

        const poll = self.host.poll_events(self.host.context, self.event_buffer);
        if (poll.step != .ok) {
            did_work.* = true;
            remaining.mark(.input);
            if (poll.step == .blocked) {
                self.blocked.mark(.input);
            } else {
                self.blocked.clear(.input);
            }
            return;
        }

        const count = if (poll.count < self.event_buffer.len) poll.count else self.event_buffer.len;
        if (count == 0) {
            self.blocked.clear(.input);
            if (had_input) did_work.* = true;
            if (poll.more) remaining.mark(.input);
            return;
        }

        const batch = self.event_buffer[0..count];
        did_work.* = true;
        const step: Step = if (self.hooks.deliver_events) |hook|
            hook(self.hooks.context, self, batch)
        else
            .ok;
        if (self.shutdown_flag) return;
        switch (step) {
            .ok => {
                self.applyHostEvents(batch);
                report.events_delivered += batch.len;
                self.blocked.clear(.input);
                if (poll.more) remaining.mark(.input);
            },
            .failed, .blocked => {
                self.held_events = count;
                self.held_more = poll.more;
                remaining.mark(.input);
                self.blocked.clear(.input);
            },
        }
    }

    fn applyHostEvents(self: *Runtime, events: []const Event) void {
        for (events) |event| {
            switch (event) {
                .resize => |resize| {
                    if (resize.width != self.viewport_state.width or
                        resize.height != self.viewport_state.height)
                    {
                        self.viewport_state.width = resize.width;
                        self.viewport_state.height = resize.height;
                        self.deferred.mark(.layout);
                        self.deferred.mark(.paint);
                    }
                },
                .scale => |scale| {
                    if (scale.scale > 0 and scale.scale != self.viewport_state.scale) {
                        self.viewport_state.scale = scale.scale;
                        self.deferred.mark(.layout);
                        self.deferred.mark(.paint);
                    }
                },
                .wake => |wake| switch (wake.reason) {
                    .completion => self.blocked = .none,
                    .repaint => self.deferred.mark(.paint),
                },
                else => {},
            }
        }
    }

    fn runPhase(
        self: *Runtime,
        kind: WorkKind,
        hook: ?HookFn,
        turn: *Work,
        remaining: *Work,
        now_ns: i64,
        did_work: *bool,
    ) void {
        if (!turn.take(kind)) return;
        if (self.blocked.contains(kind)) {
            remaining.mark(kind);
            return;
        }
        did_work.* = true;
        const step: Step = if (hook) |callback|
            callback(self.hooks.context, self, now_ns)
        else
            .ok;
        if (self.shutdown_flag) return;
        switch (step) {
            .ok => self.blocked.clear(kind),
            .failed => {
                remaining.mark(kind);
                self.blocked.clear(kind);
            },
            .blocked => {
                remaining.mark(kind);
                self.blocked.mark(kind);
            },
        }
    }

    fn runPaint(
        self: *Runtime,
        turn: *Work,
        remaining: *Work,
        now_ns: i64,
        did_work: *bool,
        report: *UpdateReport,
    ) void {
        if (!turn.take(.paint)) return;
        if (self.blocked.contains(.paint)) {
            remaining.mark(.paint);
            return;
        }
        did_work.* = true;

        var step: Step = if (self.hooks.paint) |hook|
            hook(self.hooks.context, self, now_ns)
        else
            .ok;
        if (self.shutdown_flag) return;

        if (step == .ok) {
            if (self.host.present) |present| {
                const frame = Frame{
                    .sequence = self.submitted_frames + 1,
                    .viewport = self.viewport_state,
                };
                step = present(self.host.context, frame);
                if (self.shutdown_flag) return;
                if (step == .ok) {
                    self.submitted_frames += 1;
                    report.frame_submitted = true;
                }
            }
        }

        switch (step) {
            .ok => self.blocked.clear(.paint),
            .failed => {
                remaining.mark(.paint);
                self.blocked.clear(.paint);
            },
            .blocked => {
                remaining.mark(.paint);
                self.blocked.mark(.paint);
            },
        }
    }

    fn effectivePending(self: *const Runtime) Work {
        var work = self.pending;
        if (self.in_update) work.merge(self.deferred);
        return work;
    }

    fn effectiveDeadline(self: *const Runtime) ?i64 {
        if (self.in_update) return minOptional(self.deadline_ns, self.deferred_deadline_ns);
        return self.deadline_ns;
    }

    fn armWakeupAt(self: *Runtime, now_ns: i64) Wake {
        if (self.shutdown_flag) return .none;
        const plan = self.nextWake(now_ns);
        if (plan.eql(self.armed)) return plan;
        self.armed = plan;
        switch (plan) {
            .none => {},
            else => self.host.request_wakeup(self.host.context, plan),
        }
        return plan;
    }
};

fn earlier(current: ?i64, candidate: i64) ?i64 {
    return minOptional(current, candidate);
}

fn minOptional(a: ?i64, b: ?i64) ?i64 {
    if (a) |av| {
        if (b) |bv| return if (bv < av) bv else av;
        return av;
    }
    return b;
}

const testing = std.testing;

const FakeHost = struct {
    now_ns: i64 = 0,
    events: [32]Event = undefined,
    event_len: usize = 0,
    poll_step: Step = .ok,
    present_step: Step = .ok,
    poll_calls: usize = 0,
    present_calls: usize = 0,
    wakeup_calls: usize = 0,
    last_wake: Wake = .none,
    last_frame: ?Frame = null,

    fn push(self: *FakeHost, event: Event) void {
        self.events[self.event_len] = event;
        self.event_len += 1;
    }

    fn clearWakeups(self: *FakeHost) void {
        self.wakeup_calls = 0;
        self.last_wake = .none;
    }

    fn interface(self: *FakeHost) Host {
        return .{
            .context = @ptrCast(self),
            .poll_events = fakePoll,
            .now_ns = fakeNow,
            .request_wakeup = fakeRequestWakeup,
            .present = fakePresent,
        };
    }

    fn poll(self: *FakeHost, out: []Event) PollResult {
        self.poll_calls += 1;
        if (self.poll_step != .ok) {
            return .{ .count = 0, .more = false, .step = self.poll_step };
        }
        const n = if (out.len < self.event_len) out.len else self.event_len;
        var i: usize = 0;
        while (i < n) : (i += 1) out[i] = self.events[i];
        const remain = self.event_len - n;
        i = 0;
        while (i < remain) : (i += 1) self.events[i] = self.events[i + n];
        self.event_len = remain;
        return .{ .count = n, .more = remain > 0, .step = .ok };
    }
};

fn asFake(context: *anyopaque) *FakeHost {
    return @ptrCast(@alignCast(context));
}

fn fakePoll(context: *anyopaque, out: []Event) PollResult {
    return asFake(context).poll(out);
}

fn fakeNow(context: *anyopaque) i64 {
    return asFake(context).now_ns;
}

fn fakeRequestWakeup(context: *anyopaque, wake: Wake) void {
    const self = asFake(context);
    self.wakeup_calls += 1;
    self.last_wake = wake;
}

fn fakePresent(context: *anyopaque, frame: Frame) Step {
    const self = asFake(context);
    self.present_calls += 1;
    self.last_frame = frame;
    return self.present_step;
}

const Phase = enum {
    deliver,
    animation,
    deadline,
    layout,
    semantics,
    paint,
};

const TestState = struct {
    host: FakeHost = .{},
    event_buffer: [8]Event = undefined,
    runtime: Runtime = undefined,

    deliver_step: Step = .ok,
    animation_step: Step = .ok,
    deadline_step: Step = .ok,
    layout_step: Step = .ok,
    semantics_step: Step = .ok,
    paint_step: Step = .ok,

    deliver_calls: usize = 0,
    animation_calls: usize = 0,
    deadline_calls: usize = 0,
    layout_calls: usize = 0,
    semantics_calls: usize = 0,
    paint_calls: usize = 0,
    last_now_ns: i64 = 0,

    log: [128]Phase = undefined,
    log_len: usize = 0,

    delivered: [32]Event = undefined,
    delivered_len: usize = 0,

    deadline_request_next: ?i64 = null,
    deliver_request_layout: bool = false,
    deliver_shutdown: bool = false,
    paint_request_self: bool = false,
    paint_request_layout: bool = false,
    paint_attempt_reenter: bool = false,
    reentry_rejected: bool = false,

    fn init(self: *TestState) !void {
        self.* = .{};
        self.runtime = try Runtime.init(self.host.interface(), self.hooks(), &self.event_buffer);
    }

    fn initWithBuffer(self: *TestState, buffer: []Event) !void {
        self.* = .{};
        self.runtime = try Runtime.init(self.host.interface(), self.hooks(), buffer);
    }

    fn record(self: *TestState, phase: Phase) void {
        if (self.log_len < self.log.len) {
            self.log[self.log_len] = phase;
            self.log_len += 1;
        }
    }

    fn logSlice(self: *const TestState) []const Phase {
        return self.log[0..self.log_len];
    }

    fn hooks(self: *TestState) Hooks {
        return .{
            .context = @ptrCast(self),
            .deliver_events = hookDeliver,
            .animation = hookAnimation,
            .deadline = hookDeadline,
            .layout = hookLayout,
            .semantics = hookSemantics,
            .paint = hookPaint,
        };
    }
};

fn asState(context: *anyopaque) *TestState {
    return @ptrCast(@alignCast(context));
}

fn hookDeliver(context: ?*anyopaque, runtime: *Runtime, events: []const Event) Step {
    const state = asState(context.?);
    state.deliver_calls += 1;
    state.record(.deliver);
    if (state.deliver_step == .ok) {
        for (events) |event| {
            state.delivered[state.delivered_len] = event;
            state.delivered_len += 1;
        }
    }
    if (state.deliver_request_layout) runtime.request(.layout);
    if (state.deliver_shutdown) runtime.shutdown();
    return state.deliver_step;
}

fn hookAnimation(context: ?*anyopaque, runtime: *Runtime, now_ns: i64) Step {
    _ = runtime;
    const state = asState(context.?);
    state.animation_calls += 1;
    state.last_now_ns = now_ns;
    state.record(.animation);
    return state.animation_step;
}

fn hookDeadline(context: ?*anyopaque, runtime: *Runtime, now_ns: i64) Step {
    const state = asState(context.?);
    state.deadline_calls += 1;
    state.last_now_ns = now_ns;
    state.record(.deadline);
    if (state.deadline_request_next) |deadline| {
        state.deadline_request_next = null;
        runtime.requestDeadline(deadline);
    }
    return state.deadline_step;
}

fn hookLayout(context: ?*anyopaque, runtime: *Runtime, now_ns: i64) Step {
    _ = runtime;
    const state = asState(context.?);
    state.layout_calls += 1;
    state.last_now_ns = now_ns;
    state.record(.layout);
    return state.layout_step;
}

fn hookSemantics(context: ?*anyopaque, runtime: *Runtime, now_ns: i64) Step {
    _ = runtime;
    const state = asState(context.?);
    state.semantics_calls += 1;
    state.last_now_ns = now_ns;
    state.record(.semantics);
    return state.semantics_step;
}

fn hookPaint(context: ?*anyopaque, runtime: *Runtime, now_ns: i64) Step {
    const state = asState(context.?);
    state.paint_calls += 1;
    state.last_now_ns = now_ns;
    state.record(.paint);
    if (state.paint_request_self) runtime.request(.paint);
    if (state.paint_request_layout) runtime.request(.layout);
    if (state.paint_attempt_reenter) {
        if (runtime.update()) |_| {} else |err| {
            state.reentry_rejected = err == error.ReentrantUpdate;
        }
    }
    return state.paint_step;
}

test "idle update performs no work and requests no wakeup" {
    var state: TestState = .{};
    try state.init();

    const report = try state.runtime.update();
    try testing.expectEqual(UpdateStatus.idle, report.status);
    try testing.expectEqual(@as(usize, 0), report.events_delivered);
    try testing.expect(!report.frame_submitted);
    try testing.expect(report.wake.isNone());
    try testing.expect(report.pending.isEmpty());
    try testing.expectEqual(@as(usize, 0), state.host.wakeup_calls);
    try testing.expectEqual(@as(usize, 0), state.host.present_calls);
    try testing.expectEqual(@as(usize, 0), state.log_len);
    try testing.expect(!state.runtime.hasImmediateWork());
    try testing.expect(state.runtime.nextDeadline() == null);
    try testing.expect(state.runtime.nextWake(0).isNone());
}

test "work kinds are independent and coalesce" {
    var work = Work.none;
    try testing.expect(work.isEmpty());
    try testing.expect(!work.take(.paint));

    work.mark(.paint);
    work.mark(.paint);
    work.mark(.semantics);
    try testing.expectEqual(@as(u8, 2), work.count());
    try testing.expect(work.contains(.paint));
    try testing.expect(work.contains(.semantics));
    try testing.expect(!work.contains(.layout));

    try testing.expect(work.take(.paint));
    try testing.expect(!work.contains(.paint));
    try testing.expect(work.contains(.semantics));
    try testing.expect(work.take(.semantics));
    try testing.expect(work.isEmpty());
    try testing.expect(!work.take(.semantics));

    work.mark(.layout);
    work.mark(.paint);
    const only_paint = work.without(.{ .bits = Work.bit(.layout) });
    try testing.expect(only_paint.contains(.paint));
    try testing.expect(!only_paint.contains(.layout));
}

test "repeated requests coalesce work and share one wakeup" {
    var state: TestState = .{};
    try state.init();

    state.runtime.request(.paint);
    state.runtime.request(.paint);
    state.runtime.request(.layout);
    state.runtime.request(.layout);
    state.runtime.request(.semantics);

    try testing.expect(state.runtime.pendingWork().contains(.paint));
    try testing.expect(state.runtime.pendingWork().contains(.layout));
    try testing.expect(state.runtime.pendingWork().contains(.semantics));
    try testing.expect(state.runtime.hasImmediateWork());
    try testing.expectEqual(@as(usize, 1), state.host.wakeup_calls);
    try testing.expect(state.host.last_wake.isImmediate());

    // Repeated same-plan requests do not arm another host wakeup.
    state.runtime.request(.paint);
    try testing.expectEqual(@as(usize, 1), state.host.wakeup_calls);

    const report = try state.runtime.update();
    try testing.expectEqual(UpdateStatus.active, report.status);
    try testing.expectEqual(@as(usize, 0), state.animation_calls);
    try testing.expectEqual(@as(usize, 0), state.deadline_calls);
    try testing.expectEqual(@as(usize, 1), state.layout_calls);
    try testing.expectEqual(@as(usize, 1), state.semantics_calls);
    try testing.expectEqual(@as(usize, 1), state.paint_calls);
    try testing.expectEqual(@as(usize, 1), state.host.present_calls);
    try testing.expect(report.frame_submitted);
    try testing.expect(report.wake.isNone());
    try testing.expect(report.pending.isEmpty());
    try testing.expectEqual(@as(usize, 1), state.host.wakeup_calls);

    const expected = [_]Phase{ .layout, .semantics, .paint };
    try testing.expectEqualSlices(Phase, &expected, state.logSlice());
}

test "input batches are bounded, ordered and distinct from composition" {
    var state: TestState = .{};
    try state.initWithBuffer(state.event_buffer[0..2]);

    state.host.push(.{ .key = .{ .key = 7, .pressed = true, .timestamp_ns = 10 } });
    state.host.push(.{ .text = .{ .bytes = "a", .timestamp_ns = 11 } });
    state.host.push(.{ .composition = .{
        .bytes = "ni",
        .cursor = 2,
        .committed = false,
        .timestamp_ns = 12,
    } });

    var report = try state.runtime.update();
    try testing.expectEqual(UpdateStatus.active, report.status);
    try testing.expectEqual(@as(usize, 2), report.events_delivered);
    try testing.expectEqual(@as(usize, 1), state.deliver_calls);
    try testing.expectEqual(@as(usize, 2), state.delivered_len);
    try testing.expect(state.delivered[0] == .key);
    try testing.expectEqual(@as(u32, 7), state.delivered[0].key.key);
    try testing.expect(state.delivered[1] == .text);
    try testing.expectEqualStrings("a", state.delivered[1].text.bytes);
    try testing.expect(state.runtime.pendingWork().contains(.input));
    try testing.expect(report.wake.isImmediate());
    try testing.expectEqual(@as(usize, 1), state.host.wakeup_calls);

    state.host.clearWakeups();
    report = try state.runtime.update();
    try testing.expectEqual(@as(usize, 1), report.events_delivered);
    try testing.expectEqual(@as(usize, 2), state.deliver_calls);
    try testing.expectEqual(@as(usize, 3), state.delivered_len);
    try testing.expect(state.delivered[2] == .composition);
    try testing.expectEqualStrings("ni", state.delivered[2].composition.bytes);
    try testing.expect(state.runtime.pendingWork().isEmpty());
    try testing.expect(report.wake.isNone());
    try testing.expectEqual(@as(usize, 0), state.host.wakeup_calls);
}

test "failed event delivery retains batch and work for ordered retry" {
    var state: TestState = .{};
    try state.init();

    state.host.push(.{ .message = .{ .tag = 1, .value = 10 } });
    state.host.push(.{ .message = .{ .tag = 2, .value = 20 } });
    state.deliver_step = .failed;

    var report = try state.runtime.update();
    try testing.expectEqual(UpdateStatus.active, report.status);
    try testing.expectEqual(@as(usize, 0), report.events_delivered);
    try testing.expectEqual(@as(usize, 1), state.deliver_calls);
    try testing.expectEqual(@as(usize, 1), state.host.poll_calls);
    try testing.expect(state.runtime.pendingWork().contains(.input));
    try testing.expect(report.wake.isImmediate());
    try testing.expectEqual(@as(usize, 1), state.host.wakeup_calls);

    // A new event arrives behind the retained batch; order must be preserved.
    state.host.push(.{ .message = .{ .tag = 3, .value = 30 } });
    state.host.clearWakeups();
    state.deliver_step = .ok;

    report = try state.runtime.update();
    try testing.expectEqual(@as(usize, 2), report.events_delivered);
    try testing.expectEqual(@as(usize, 1), state.host.poll_calls);
    try testing.expectEqual(@as(usize, 2), state.deliver_calls);
    try testing.expectEqual(@as(usize, 2), state.delivered_len);
    try testing.expectEqual(@as(u32, 1), state.delivered[0].message.tag);
    try testing.expectEqual(@as(u32, 2), state.delivered[1].message.tag);
    try testing.expect(state.runtime.pendingWork().isEmpty());
    try testing.expect(report.wake.isNone());
    try testing.expectEqual(@as(usize, 0), state.host.wakeup_calls);

    report = try state.runtime.update();
    try testing.expectEqual(@as(usize, 1), report.events_delivered);
    try testing.expectEqual(@as(u32, 3), state.delivered[2].message.tag);
}

test "resize and scale update viewport and schedule layout and paint" {
    var state: TestState = .{};
    try state.init();

    state.host.push(.{ .resize = .{ .width = 640, .height = 480 } });
    var report = try state.runtime.update();
    try testing.expectEqual(UpdateStatus.active, report.status);
    try testing.expectEqual(@as(usize, 1), report.events_delivered);
    try testing.expectEqual(@as(u32, 640), state.runtime.viewport().width);
    try testing.expectEqual(@as(u32, 480), state.runtime.viewport().height);
    try testing.expect(state.runtime.pendingWork().contains(.layout));
    try testing.expect(state.runtime.pendingWork().contains(.paint));
    try testing.expect(!state.runtime.pendingWork().contains(.semantics));
    try testing.expect(report.wake.isImmediate());
    try testing.expectEqual(@as(usize, 1), state.host.wakeup_calls);
    try testing.expectEqual(@as(usize, 0), state.host.present_calls);

    state.host.clearWakeups();
    report = try state.runtime.update();
    try testing.expectEqual(@as(usize, 1), state.layout_calls);
    try testing.expectEqual(@as(usize, 1), state.paint_calls);
    try testing.expectEqual(@as(usize, 1), state.host.present_calls);
    try testing.expect(report.frame_submitted);
    try testing.expectEqual(@as(u32, 640), state.host.last_frame.?.viewport.width);
    try testing.expectEqual(@as(f32, 1.0), state.host.last_frame.?.viewport.scale);
    try testing.expect(state.runtime.pendingWork().isEmpty());
    try testing.expect(report.wake.isNone());
    try testing.expectEqual(@as(usize, 0), state.host.wakeup_calls);

    // Duplicate resize is a no-op and does not schedule work or a wakeup.
    state.host.push(.{ .resize = .{ .width = 640, .height = 480 } });
    report = try state.runtime.update();
    try testing.expectEqual(@as(usize, 1), report.events_delivered);
    try testing.expect(state.runtime.pendingWork().isEmpty());
    try testing.expect(report.wake.isNone());
    try testing.expectEqual(@as(usize, 0), state.host.wakeup_calls);
    try testing.expectEqual(@as(usize, 1), state.layout_calls);
    try testing.expectEqual(@as(usize, 1), state.paint_calls);

    state.host.push(.{ .scale = .{ .scale = 2.0 } });
    report = try state.runtime.update();
    try testing.expectEqual(@as(f32, 2.0), state.runtime.viewport().scale);
    try testing.expect(state.runtime.pendingWork().contains(.layout));
    try testing.expect(state.runtime.pendingWork().contains(.paint));
    try testing.expect(report.wake.isImmediate());
    try testing.expectEqual(@as(usize, 1), state.host.wakeup_calls);

    report = try state.runtime.update();
    try testing.expectEqual(@as(usize, 2), state.layout_calls);
    try testing.expectEqual(@as(usize, 2), state.paint_calls);
    try testing.expectEqual(@as(f32, 2.0), state.host.last_frame.?.viewport.scale);
    try testing.expect(report.wake.isNone());
}

test "resize wakes with layout and paint only when needed" {
    var state: TestState = .{};
    try state.init();
    state.host.push(.{ .resize = .{ .width = 100, .height = 50 } });
    const report = try state.runtime.update();
    try testing.expect(report.wake.isImmediate());
    try testing.expectEqual(@as(usize, 1), state.host.wakeup_calls);
    try testing.expect(!report.frame_submitted);
    try testing.expectEqual(@as(usize, 0), state.host.present_calls);
}

test "resize and scale only create work when values change" {
    var state: TestState = .{};
    try state.init();

    // A full-size update consumes the resize work.
    state.host.push(.{ .resize = .{ .width = 800, .height = 600 } });
    _ = try state.runtime.update();
    _ = try state.runtime.update();
    try testing.expectEqual(@as(usize, 1), state.layout_calls);
    try testing.expectEqual(@as(usize, 1), state.paint_calls);

    // Bad scale values are ignored.
    state.host.push(.{ .scale = .{ .scale = 0.0 } });
    state.host.push(.{ .scale = .{ .scale = -1.0 } });
    const report = try state.runtime.update();
    try testing.expectEqual(@as(f32, 1.0), state.runtime.viewport().scale);
    try testing.expect(state.runtime.pendingWork().isEmpty());
    try testing.expect(report.wake.isNone());
}

test "deadlines coalesce to earliest and run due work with host time" {
    var state: TestState = .{};
    try state.init();
    state.host.now_ns = 100;

    state.runtime.requestDeadline(1000);
    try testing.expectEqual(@as(?i64, 1000), state.runtime.nextDeadline());
    try testing.expect(!state.runtime.hasImmediateWork());
    try testing.expectEqual(@as(?i64, 1000), state.runtime.nextWake(100).deadline());
    try testing.expect(state.runtime.nextWake(1000).isImmediate());
    try testing.expectEqual(@as(usize, 1), state.host.wakeup_calls);
    try testing.expectEqual(@as(?i64, 1000), state.host.last_wake.deadline());

    state.runtime.requestDeadline(2000);
    try testing.expectEqual(@as(?i64, 1000), state.runtime.nextDeadline());
    try testing.expectEqual(@as(usize, 1), state.host.wakeup_calls);

    state.runtime.requestDeadline(500);
    try testing.expectEqual(@as(?i64, 500), state.runtime.nextDeadline());
    try testing.expectEqual(@as(usize, 2), state.host.wakeup_calls);
    try testing.expectEqual(@as(?i64, 500), state.host.last_wake.deadline());

    // Before the deadline, update does not run it and keeps the future wake.
    state.host.now_ns = 100;
    state.host.clearWakeups();
    var report = try state.runtime.update();
    try testing.expectEqual(@as(usize, 0), state.deadline_calls);
    try testing.expectEqual(@as(?i64, 500), state.runtime.nextDeadline());
    try testing.expectEqual(UpdateStatus.idle, report.status);
    try testing.expectEqual(@as(?i64, 500), report.wake.deadline());
    try testing.expectEqual(@as(usize, 1), state.host.wakeup_calls);

    // At the deadline the due work runs at host time and requests no wake.
    state.host.now_ns = 500;
    state.host.clearWakeups();
    state.deadline_request_next = 900;
    report = try state.runtime.update();
    try testing.expectEqual(@as(usize, 1), state.deadline_calls);
    try testing.expectEqual(@as(i64, 500), state.last_now_ns);
    try testing.expectEqual(@as(?i64, 900), state.runtime.nextDeadline());
    try testing.expect(state.runtime.pendingWork().isEmpty());
    try testing.expectEqual(@as(?i64, 900), report.wake.deadline());
    try testing.expectEqual(@as(usize, 1), state.host.wakeup_calls);

    // The newly requested deadline is due later and fires once.
    state.host.now_ns = 900;
    state.host.clearWakeups();
    report = try state.runtime.update();
    try testing.expectEqual(@as(usize, 2), state.deadline_calls);
    try testing.expectEqual(@as(i64, 900), state.last_now_ns);
    try testing.expect(state.runtime.nextDeadline() == null);
    try testing.expect(report.wake.isNone());
    try testing.expectEqual(@as(usize, 0), state.host.wakeup_calls);
}

test "blocked presentation preserves paint without spinning until completion" {
    var state: TestState = .{};
    try state.init();
    state.host.present_step = .blocked;
    state.runtime.request(.paint);
    try testing.expectEqual(@as(usize, 1), state.host.wakeup_calls);

    var report = try state.runtime.update();
    try testing.expectEqual(@as(usize, 1), state.host.present_calls);
    try testing.expect(!report.frame_submitted);
    try testing.expect(report.pending.contains(.paint));
    try testing.expect(report.blocked_work.contains(.paint));
    try testing.expect(state.runtime.blockedWork().contains(.paint));
    try testing.expect(state.runtime.pendingWork().contains(.paint));
    try testing.expect(!state.runtime.hasImmediateWork());
    try testing.expect(state.runtime.nextWake(0).isNone());
    try testing.expect(report.wake.isNone());
    try testing.expectEqual(@as(usize, 1), state.host.wakeup_calls);

    // A spurious update while still blocked neither presents nor arms a wakeup.
    state.host.clearWakeups();
    report = try state.runtime.update();
    try testing.expectEqual(@as(usize, 1), state.host.present_calls);
    try testing.expect(report.pending.contains(.paint));
    try testing.expect(report.wake.isNone());
    try testing.expectEqual(@as(usize, 0), state.host.wakeup_calls);

    // Completion in the same update clears blocked paint and lets paint run.
    state.host.present_step = .ok;
    state.host.push(.{ .wake = .{ .reason = .completion } });
    report = try state.runtime.update();
    try testing.expectEqual(@as(usize, 1), report.events_delivered);
    try testing.expectEqual(@as(usize, 2), state.host.present_calls);
    try testing.expect(report.frame_submitted);
    try testing.expectEqual(@as(u64, 1), state.host.last_frame.?.sequence);
    try testing.expect(report.pending.isEmpty());
    try testing.expect(report.blocked_work.isEmpty());
    try testing.expect(report.wake.isNone());
    try testing.expectEqual(@as(usize, 1), state.runtime.submittedFrames());
}

test "notifyCapacity unblocks work and requests a wakeup" {
    var state: TestState = .{};
    try state.init();
    state.host.present_step = .blocked;
    state.runtime.request(.paint);
    _ = try state.runtime.update();
    try testing.expect(state.runtime.blockedWork().contains(.paint));

    state.host.clearWakeups();
    state.host.present_step = .ok;
    state.runtime.notifyCapacity();
    try testing.expect(state.runtime.blockedWork().isEmpty());
    try testing.expect(state.runtime.hasImmediateWork());
    try testing.expectEqual(@as(usize, 1), state.host.wakeup_calls);
    try testing.expect(state.host.last_wake.isImmediate());

    const report = try state.runtime.update();
    try testing.expect(report.frame_submitted);
    try testing.expectEqual(@as(usize, 2), state.host.present_calls);
    try testing.expect(report.pending.isEmpty());
}

test "failed phases restore only their own pending work" {
    var state: TestState = .{};
    try state.init();
    state.layout_step = .failed;
    state.runtime.request(.layout);
    state.runtime.request(.paint);

    var report = try state.runtime.update();
    try testing.expectEqual(@as(usize, 1), state.layout_calls);
    try testing.expectEqual(@as(usize, 1), state.paint_calls);
    try testing.expectEqual(@as(usize, 1), state.host.present_calls);
    try testing.expect(report.frame_submitted);
    try testing.expect(report.pending.contains(.layout));
    try testing.expect(!report.pending.contains(.paint));
    try testing.expect(report.blocked_work.isEmpty());
    try testing.expect(report.wake.isImmediate());
    try testing.expectEqual(@as(usize, 2), state.host.wakeup_calls);

    state.host.clearWakeups();
    state.layout_step = .ok;
    report = try state.runtime.update();
    try testing.expectEqual(@as(usize, 2), state.layout_calls);
    try testing.expectEqual(@as(usize, 1), state.paint_calls);
    try testing.expectEqual(@as(usize, 1), state.host.present_calls);
    try testing.expect(report.pending.isEmpty());
    try testing.expect(report.wake.isNone());
    try testing.expectEqual(@as(usize, 0), state.host.wakeup_calls);
}

test "failed presentation preserves paint and retries with the same sequence" {
    var state: TestState = .{};
    try state.init();
    state.host.present_step = .failed;
    state.runtime.request(.paint);

    var report = try state.runtime.update();
    try testing.expectEqual(@as(usize, 1), state.host.present_calls);
    try testing.expect(!report.frame_submitted);
    try testing.expect(report.pending.contains(.paint));
    try testing.expect(report.blocked_work.isEmpty());
    try testing.expect(state.runtime.hasImmediateWork());
    try testing.expect(report.wake.isImmediate());
    try testing.expectEqual(@as(usize, 2), state.host.wakeup_calls);
    try testing.expectEqual(@as(u64, 0), state.runtime.submittedFrames());

    state.host.clearWakeups();
    state.host.present_step = .ok;
    report = try state.runtime.update();
    try testing.expectEqual(@as(usize, 2), state.host.present_calls);
    try testing.expect(report.frame_submitted);
    try testing.expectEqual(@as(u64, 1), state.host.last_frame.?.sequence);
    try testing.expect(report.pending.isEmpty());
    try testing.expect(report.wake.isNone());
    try testing.expectEqual(@as(usize, 0), state.host.wakeup_calls);
}

test "blocked layout wait does not request a wakeup" {
    var state: TestState = .{};
    try state.init();
    state.layout_step = .blocked;
    state.runtime.request(.layout);

    var report = try state.runtime.update();
    try testing.expectEqual(@as(usize, 1), state.layout_calls);
    try testing.expect(report.pending.contains(.layout));
    try testing.expect(report.blocked_work.contains(.layout));
    try testing.expect(!state.runtime.hasImmediateWork());
    try testing.expect(report.wake.isNone());

    state.host.clearWakeups();
    report = try state.runtime.update();
    try testing.expectEqual(@as(usize, 1), state.layout_calls);
    try testing.expect(report.pending.contains(.layout));
    try testing.expect(report.wake.isNone());
    try testing.expectEqual(@as(usize, 0), state.host.wakeup_calls);
}

test "shutdown cancels queued work, held events and later deliveries" {
    var state: TestState = .{};
    try state.init();
    state.host.push(.{ .key = .{ .key = 1, .pressed = true } });
    state.runtime.request(.paint);
    state.runtime.requestDeadline(100);
    state.runtime.shutdown();

    try testing.expect(state.runtime.isShutdown());
    try testing.expect(state.runtime.pendingWork().isEmpty());
    try testing.expect(!state.runtime.hasImmediateWork());
    try testing.expect(state.runtime.nextDeadline() == null);
    try testing.expect(state.runtime.nextWake(0).isNone());

    const wakeups_after_shutdown = state.host.wakeup_calls;
    const report = try state.runtime.update();
    try testing.expectEqual(UpdateStatus.shutdown, report.status);
    try testing.expectEqual(@as(usize, 0), report.events_delivered);
    try testing.expect(!report.frame_submitted);
    try testing.expect(report.wake.isNone());
    try testing.expectEqual(@as(usize, 0), state.log_len);
    try testing.expectEqual(@as(usize, 0), state.host.present_calls);
    try testing.expectEqual(wakeups_after_shutdown, state.host.wakeup_calls);

    state.runtime.request(.paint);
    state.runtime.requestDeadline(200);
    state.runtime.notifyCapacity();
    try testing.expect(state.runtime.pendingWork().isEmpty());
    try testing.expect(state.runtime.nextDeadline() == null);
    try testing.expectEqual(wakeups_after_shutdown, state.host.wakeup_calls);
}

test "shutdown inside delivery aborts later phases and clears held batch" {
    var state: TestState = .{};
    try state.init();
    state.host.push(.{ .key = .{ .key = 2, .pressed = true } });
    state.runtime.request(.paint);
    state.runtime.request(.layout);
    state.deliver_shutdown = true;

    const report = try state.runtime.update();
    try testing.expectEqual(UpdateStatus.shutdown, report.status);
    try testing.expectEqual(@as(usize, 1), state.deliver_calls);
    try testing.expectEqual(@as(usize, 0), report.events_delivered);
    try testing.expectEqual(@as(usize, 0), state.layout_calls);
    try testing.expectEqual(@as(usize, 0), state.paint_calls);
    try testing.expectEqual(@as(usize, 0), state.host.present_calls);
    try testing.expect(report.wake.isNone());
    try testing.expect(state.runtime.pendingWork().isEmpty());

    // Shutdown stopped delivery permanently; the leftover queue is untouched.
    state.deliver_shutdown = false;
    const before = state.host.event_len;
    const after = try state.runtime.update();
    try testing.expectEqual(UpdateStatus.shutdown, after.status);
    try testing.expectEqual(@as(usize, 1), state.deliver_calls);
    try testing.expectEqual(before, state.host.event_len);
}

test "reentrant update is rejected and requests wait for next turn" {
    var state: TestState = .{};
    try state.init();
    state.paint_request_self = true;
    state.paint_request_layout = true;
    state.paint_attempt_reenter = true;
    state.runtime.request(.layout);
    state.runtime.request(.paint);

    var report = try state.runtime.update();
    try testing.expectEqual(UpdateStatus.active, report.status);
    try testing.expect(state.reentry_rejected);
    try testing.expectEqual(@as(usize, 1), state.layout_calls);
    try testing.expectEqual(@as(usize, 1), state.paint_calls);
    try testing.expectEqual(@as(usize, 1), state.host.present_calls);
    try testing.expect(report.pending.contains(.layout));
    try testing.expect(report.pending.contains(.paint));
    try testing.expect(report.wake.isImmediate());

    // Self-scheduling callbacks run at most once per turn.
    report = try state.runtime.update();
    try testing.expectEqual(@as(usize, 2), state.layout_calls);
    try testing.expectEqual(@as(usize, 2), state.paint_calls);
    try testing.expectEqual(@as(usize, 2), state.host.present_calls);
    try testing.expect(report.pending.contains(.layout));
    try testing.expect(report.pending.contains(.paint));

    state.paint_request_self = false;
    state.paint_request_layout = false;
    state.paint_attempt_reenter = false;
    report = try state.runtime.update();
    try testing.expectEqual(@as(usize, 3), state.layout_calls);
    try testing.expectEqual(@as(usize, 3), state.paint_calls);
    try testing.expectEqual(@as(usize, 3), state.host.present_calls);
    try testing.expect(report.pending.isEmpty());
    try testing.expect(report.wake.isNone());
}

test "work requested during event delivery starts on the next turn" {
    var state: TestState = .{};
    try state.init();
    state.deliver_request_layout = true;
    state.host.push(.{ .key = .{ .key = 3, .pressed = true } });

    var report = try state.runtime.update();
    try testing.expectEqual(@as(usize, 1), state.deliver_calls);
    try testing.expectEqual(@as(usize, 0), state.layout_calls);
    try testing.expect(report.pending.contains(.layout));
    try testing.expect(report.wake.isImmediate());
    try testing.expectEqual(@as(usize, 1), state.host.wakeup_calls);

    state.host.clearWakeups();
    state.deliver_request_layout = false;
    report = try state.runtime.update();
    try testing.expectEqual(@as(usize, 1), state.layout_calls);
    try testing.expect(report.pending.isEmpty());
    try testing.expect(report.wake.isNone());
    try testing.expectEqual(@as(usize, 0), state.host.wakeup_calls);
}

test "host repaint wakeup schedules one paint turn" {
    var state: TestState = .{};
    try state.init();
    state.host.push(.{ .wake = .{ .reason = .repaint } });

    var report = try state.runtime.update();
    try testing.expectEqual(@as(usize, 1), report.events_delivered);
    try testing.expectEqual(@as(usize, 0), state.paint_calls);
    try testing.expect(report.pending.contains(.paint));
    try testing.expect(report.wake.isImmediate());
    try testing.expectEqual(@as(usize, 1), state.host.wakeup_calls);

    state.host.clearWakeups();
    report = try state.runtime.update();
    try testing.expectEqual(@as(usize, 1), state.paint_calls);
    try testing.expectEqual(@as(usize, 1), state.host.present_calls);
    try testing.expect(report.frame_submitted);
    try testing.expect(report.wake.isNone());
}

test "poll failure restores input work without losing queued events" {
    var state: TestState = .{};
    try state.init();
    state.host.push(.{ .message = .{ .tag = 9 } });
    state.host.poll_step = .failed;

    var report = try state.runtime.update();
    try testing.expectEqual(UpdateStatus.active, report.status);
    try testing.expectEqual(@as(usize, 0), report.events_delivered);
    try testing.expect(report.pending.contains(.input));
    try testing.expect(report.wake.isImmediate());
    try testing.expectEqual(@as(usize, 1), state.host.wakeup_calls);

    state.host.clearWakeups();
    state.host.poll_step = .ok;
    report = try state.runtime.update();
    try testing.expectEqual(@as(usize, 1), report.events_delivered);
    try testing.expectEqual(@as(u32, 9), state.delivered[0].message.tag);
    try testing.expect(report.pending.isEmpty());
    try testing.expect(report.wake.isNone());
}

test "steady-state updates use caller storage and stay bounded" {
    var state: TestState = .{};
    try state.init();

    var i: usize = 0;
    while (i < 64) : (i += 1) {
        state.runtime.request(.layout);
        state.runtime.request(.paint);
        const report = try state.runtime.update();
        try testing.expectEqual(UpdateStatus.active, report.status);
        try testing.expectEqual(i + 1, state.layout_calls);
        try testing.expectEqual(i + 1, state.paint_calls);
        try testing.expectEqual(i + 1, state.host.present_calls);
        try testing.expect(report.pending.isEmpty());
        try testing.expect(report.wake.isNone());
    }
    try testing.expect(!state.runtime.hasImmediateWork());
    try testing.expectEqual(@as(usize, 0), state.animation_calls);
    try testing.expectEqual(@as(usize, 0), state.semantics_calls);
}
