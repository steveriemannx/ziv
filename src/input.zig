//! Headless input state, hit testing, focus and pointer capture for retained
//! `core.NodeId` targets.
//!
//! Contracts and constraints:
//! - All coordinates are logical (layout) units. Host adapters normalize
//!   device coordinates and scale before constructing events.
//! - Nothing in this module allocates and there is no global manager or
//!   scheduler. Callers own the `InputState`, the paint-ordered target slice
//!   and the focus chain.
//! - State stores only `core.NodeId` handles. It never stores `*Node`,
//!   `*Scene.Slot` or other borrowed scene pointers, so scene storage may
//!   relocate and expired IDs are rejected through a `Validator` before use.
//! - Reentrancy and structural edits: `dispatch` only resolves a route target
//!   and updates focus/capture bookkeeping. It does not invoke handlers, touch
//!   the scene or allocate. Handlers must not create, destroy, append or
//!   detach nodes while a returned route is being handled; defer structural
//!   edits until the handler returns, then call `prune` before the next
//!   dispatch so removed descendants cannot keep focus or capture. Recursive
//!   `dispatch` from a handler is unsupported because it can change
//!   focus/capture while the outer route is still live; queue events instead.
//! - A `RoutedEvent` is valid only for the current dispatch turn. Its `target`
//!   must be revalidated after a structural edit. Text and composition slices
//!   are borrowed from the caller and are valid only while the caller's event
//!   data is alive.

const core = @import("core.zig");
const geometry = @import("geometry.zig");

pub const NodeId = core.NodeId;
pub const Point = geometry.Point;
pub const Rect = geometry.Rect;

/// Caller-supplied eligibility check for ids stored in input state, targets and
/// focus chains. `Validator.fromScene` uses scene visibility so stale, foreign
/// and hidden nodes are rejected without dereferencing node storage.
pub const Validator = struct {
    context: ?*const anyopaque = null,
    is_eligible: *const fn (context: ?*const anyopaque, id: NodeId) bool,

    pub fn isEligible(self: Validator, id: NodeId) bool {
        return self.is_eligible(self.context, id);
    }

    /// Accepts only live, visible nodes in `scene`. Hidden nodes are not focus
    /// or input targets.
    pub fn fromScene(scene: *const core.Scene) Validator {
        return .{ .context = @ptrCast(scene), .is_eligible = sceneIsEligible };
    }

    /// Accepts every id. Useful with mock targets that do not live in a scene.
    pub fn any() Validator {
        return .{ .is_eligible = alwaysEligible };
    }

    fn sceneIsEligible(context: ?*const anyopaque, id: NodeId) bool {
        const scene: *const core.Scene = @ptrCast(@alignCast(context orelse return false));
        return scene.isVisible(id) catch false;
    }

    fn alwaysEligible(context: ?*const anyopaque, id: NodeId) bool {
        _ = context;
        _ = id;
        return true;
    }
};

/// One committed hit-test entry supplied by the caller. Entries are ordered
/// from first painted (bottom) to last painted (top), and the last matching
/// entry wins. `bounds` and `clip` are in the same logical coordinate space as
/// pointer positions. Nested clips should be pre-intersected by the caller.
pub const HitTarget = struct {
    id: NodeId,
    bounds: Rect,
    clip: ?Rect = null,
    visible: bool = true,
};

/// Returns the index of the topmost target containing `point`, or null.
/// Invisible entries, empty bounds and empty clips are ignored. If `validator`
/// is supplied, ineligible ids (stale, foreign or hidden) are ignored as well.
pub fn hitTestIndex(
    targets: []const HitTarget,
    point: Point,
    validator: ?Validator,
) ?usize {
    var index = targets.len;
    while (index > 0) {
        index -= 1;
        if (targetAccepts(targets[index], point, validator)) return index;
    }
    return null;
}

/// Returns the topmost target id containing `point`, or null.
pub fn hitTest(
    targets: []const HitTarget,
    point: Point,
    validator: ?Validator,
) ?NodeId {
    const index = hitTestIndex(targets, point, validator) orelse return null;
    return targets[index].id;
}

fn targetAccepts(target: HitTarget, point: Point, validator: ?Validator) bool {
    if (!target.visible) return false;
    if (target.bounds.isEmpty()) return false;
    if (target.clip) |clip| {
        if (clip.isEmpty()) return false;
        const clipped = target.bounds.intersection(clip) orelse return false;
        if (!clipped.contains(point)) return false;
    } else if (!target.bounds.contains(point)) {
        return false;
    }
    if (validator) |v| {
        if (!v.isEligible(target.id)) return false;
    }
    return true;
}

pub const PointerButton = enum { primary, secondary, middle, other };
pub const PointerPhase = enum { move, down, up, cancel };

/// Pointer event for the single primary pointer tracked by `InputState`.
/// `position` is in logical units and is not clamped to target bounds, so
/// captured routes may report positions outside the captured node.
pub const PointerEvent = struct {
    phase: PointerPhase,
    position: Point,
    button: ?PointerButton = null,
};

/// Wheel or scroll delta in logical units at `position`.
pub const ScrollEvent = struct {
    position: Point,
    delta: Point,
};

pub const Modifiers = struct {
    shift: bool = false,
    control: bool = false,
    alt: bool = false,
    meta: bool = false,
};

pub const NamedKey = enum {
    tab,
    enter,
    space,
    escape,
    backspace,
    delete,
    insert,
    home,
    end,
    page_up,
    page_down,
    left,
    right,
    up,
    down,
};

pub const Key = union(enum) {
    named: NamedKey,
    character: u21,
};

pub const KeyPhase = enum { down, up };

pub const KeyEvent = struct {
    phase: KeyPhase,
    key: Key,
    modifiers: Modifiers = .{},
    repeat: bool = false,
};

/// Committed text input. `text` is borrowed and UTF-8 encoded; it is valid only
/// for the dispatch that produced the route.
pub const TextEvent = struct {
    text: []const u8,
};

pub const CompositionPhase = enum { start, update, commit, cancel };

/// IME composition placeholder. `text` is borrowed UTF-8; `selection_start`
/// and `selection_end` are byte offsets within `text` when supplied.
pub const CompositionEvent = struct {
    phase: CompositionPhase,
    text: []const u8 = "",
    selection_start: ?usize = null,
    selection_end: ?usize = null,
};

pub const Event = union(enum) {
    pointer: PointerEvent,
    scroll: ScrollEvent,
    key: KeyEvent,
    text: TextEvent,
    composition: CompositionEvent,
};

/// Result of resolving an event to a target. The caller invokes its own
/// handler with this value; no callbacks are stored or called here.
pub const RoutedEvent = struct {
    target: NodeId,
    event: Event,
};

/// Placeholder keyboard/semantic action mapping.
pub const UiAction = enum {
    activate,
    dismiss,
    focus_next,
    focus_previous,
};

/// Maps a key-down event to a generic action. Returns null for key-up and
/// unmapped keys.
pub fn actionForKey(event: KeyEvent) ?UiAction {
    if (event.phase != .down) return null;
    return switch (event.key) {
        .named => |key| switch (key) {
            .enter, .space => .activate,
            .escape => .dismiss,
            .tab => if (event.modifiers.shift) .focus_previous else .focus_next,
            else => null,
        },
        .character => null,
    };
}

pub const TraversalPolicy = enum { wrap, clamp };

/// Caller-owned focus and pointer-capture bookkeeping.
pub const InputState = struct {
    focused: ?NodeId = null,
    captured: ?NodeId = null,

    pub fn focusedNode(self: *const InputState) ?NodeId {
        return self.focused;
    }

    pub fn capturedNode(self: *const InputState) ?NodeId {
        return self.captured;
    }

    /// Focuses `id` when eligible; otherwise returns false and leaves the
    /// current focus unchanged.
    pub fn focus(self: *InputState, id: NodeId, validator: Validator) bool {
        if (!validator.isEligible(id)) return false;
        self.focused = id;
        return true;
    }

    pub fn clearFocus(self: *InputState) void {
        self.focused = null;
    }

    /// Clears focus only when it currently belongs to `id`.
    pub fn loseFocus(self: *InputState, id: NodeId) bool {
        if (self.focused) |focused| {
            if (focused.eql(id)) {
                self.focused = null;
                return true;
            }
        }
        return false;
    }

    /// Clears capture only when it currently belongs to `id`.
    pub fn loseCapture(self: *InputState, id: NodeId) bool {
        if (self.captured) |captured| {
            if (captured.eql(id)) {
                self.captured = null;
                return true;
            }
        }
        return false;
    }

    /// Releases pointer capture and returns the previously captured id, if any.
    pub fn releaseCapture(self: *InputState) ?NodeId {
        const previous = self.captured;
        self.captured = null;
        return previous;
    }

    /// Clears focus and capture whose ids are no longer eligible (destroyed,
    /// stale, foreign or hidden). Call after structural edits and before
    /// dispatch when the scene may have changed.
    pub fn prune(self: *InputState, validator: Validator) void {
        if (self.focused) |id| {
            if (!validator.isEligible(id)) self.focused = null;
        }
        if (self.captured) |id| {
            if (!validator.isEligible(id)) self.captured = null;
        }
    }

    /// Moves focus to the next eligible entry in `chain` (paint-independent
    /// logical order). With `.wrap`, traversal continues at the start; with
    /// `.clamp`, it stays on the current focus at the end. If focus is not in
    /// `chain`, forward traversal starts at the first eligible entry and
    /// reverse traversal starts at the last. Stale current focus is cleared
    /// before traversal. Returns the resulting focus, or null when none exists.
    pub fn focusNext(
        self: *InputState,
        chain: []const NodeId,
        validator: Validator,
        policy: TraversalPolicy,
    ) ?NodeId {
        return self.traverse(chain, validator, policy, true);
    }

    /// Reverse counterpart of `focusNext`.
    pub fn focusPrevious(
        self: *InputState,
        chain: []const NodeId,
        validator: Validator,
        policy: TraversalPolicy,
    ) ?NodeId {
        return self.traverse(chain, validator, policy, false);
    }

    fn traverse(
        self: *InputState,
        chain: []const NodeId,
        validator: Validator,
        policy: TraversalPolicy,
        forward: bool,
    ) ?NodeId {
        if (self.focused) |id| {
            if (!validator.isEligible(id)) self.focused = null;
        }
        if (chain.len == 0) return self.focused;

        var current_index: ?usize = null;
        if (self.focused) |id| {
            for (chain, 0..) |candidate, index| {
                if (candidate.eql(id)) {
                    current_index = index;
                    break;
                }
            }
        }

        switch (policy) {
            .wrap => {
                const start = if (current_index) |index|
                    if (forward)
                        (index + 1) % chain.len
                    else
                        (index + chain.len - 1) % chain.len
                else if (forward)
                    0
                else
                    chain.len - 1;
                for (0..chain.len) |offset| {
                    const index = if (forward)
                        (start + offset) % chain.len
                    else
                        (start + chain.len - offset) % chain.len;
                    const candidate = chain[index];
                    if (validator.isEligible(candidate)) {
                        self.focused = candidate;
                        return candidate;
                    }
                }
                return self.focused;
            },
            .clamp => {
                if (current_index) |index| {
                    if (forward) {
                        var next = index + 1;
                        while (next < chain.len) : (next += 1) {
                            if (validator.isEligible(chain[next])) {
                                self.focused = chain[next];
                                return chain[next];
                            }
                        }
                    } else {
                        var previous = index;
                        while (previous > 0) {
                            previous -= 1;
                            if (validator.isEligible(chain[previous])) {
                                self.focused = chain[previous];
                                return chain[previous];
                            }
                        }
                    }
                    return self.focused;
                }
                if (forward) {
                    for (chain) |candidate| {
                        if (validator.isEligible(candidate)) {
                            self.focused = candidate;
                            return candidate;
                        }
                    }
                } else {
                    var index = chain.len;
                    while (index > 0) {
                        index -= 1;
                        if (validator.isEligible(chain[index])) {
                            self.focused = chain[index];
                            return chain[index];
                        }
                    }
                }
                return self.focused;
            },
        }
    }

    /// Resolves the current focus again at delivery time. Returns null when
    /// there is no focus or its target is stale/ineligible, so keyboard
    /// activation and semantic actions never use an expired id.
    pub fn focusedActionTarget(self: *const InputState, validator: Validator) ?NodeId {
        const id = self.focused orelse return null;
        if (!validator.isEligible(id)) return null;
        return id;
    }

    /// Resolves one event to a target and updates focus/capture:
    /// - pointer down captures the hit target; further pointer events route to
    ///   the captured target even outside its bounds until up or cancel;
    /// - pointer up/cancel release capture after resolving the route;
    /// - pointer move without capture and scroll events hit test at position;
    /// - key, text and composition events route to the current focus, clearing
    ///   focus when it is no longer eligible.
    ///
    /// Does not call handlers or modify the scene. Returns null when no
    /// eligible target exists.
    pub fn dispatch(
        self: *InputState,
        targets: []const HitTarget,
        validator: Validator,
        event: Event,
    ) ?RoutedEvent {
        return switch (event) {
            .pointer => |pointer| self.dispatchPointer(targets, validator, pointer),
            .scroll => |scroll| dispatchScroll(targets, validator, scroll),
            .key => |key| self.dispatchFocused(validator, .{ .key = key }),
            .text => |text| self.dispatchFocused(validator, .{ .text = text }),
            .composition => |composition| self.dispatchFocused(validator, .{ .composition = composition }),
        };
    }

    fn dispatchPointer(
        self: *InputState,
        targets: []const HitTarget,
        validator: Validator,
        pointer: PointerEvent,
    ) ?RoutedEvent {
        switch (pointer.phase) {
            .down => {
                const target = self.resolvePointerTarget(targets, validator, pointer.position) orelse return null;
                if (self.captured == null) self.captured = target;
                return .{ .target = target, .event = .{ .pointer = pointer } };
            },
            .move => {
                const target = self.resolvePointerTarget(targets, validator, pointer.position) orelse return null;
                return .{ .target = target, .event = .{ .pointer = pointer } };
            },
            .up => {
                const target = self.resolvePointerTarget(targets, validator, pointer.position);
                _ = self.releaseCapture();
                const resolved = target orelse return null;
                return .{ .target = resolved, .event = .{ .pointer = pointer } };
            },
            .cancel => {
                const target = self.resolvePointerTarget(targets, validator, pointer.position);
                _ = self.releaseCapture();
                const resolved = target orelse return null;
                return .{ .target = resolved, .event = .{ .pointer = pointer } };
            },
        }
    }

    fn resolvePointerTarget(
        self: *InputState,
        targets: []const HitTarget,
        validator: Validator,
        position: Point,
    ) ?NodeId {
        if (self.captured) |captured| {
            if (validator.isEligible(captured)) return captured;
            self.captured = null;
        }
        return hitTest(targets, position, validator);
    }

    fn dispatchScroll(
        targets: []const HitTarget,
        validator: Validator,
        scroll: ScrollEvent,
    ) ?RoutedEvent {
        const target = hitTest(targets, scroll.position, validator) orelse return null;
        return .{ .target = target, .event = .{ .scroll = scroll } };
    }

    fn dispatchFocused(
        self: *InputState,
        validator: Validator,
        event: Event,
    ) ?RoutedEvent {
        const target = self.focused orelse return null;
        if (!validator.isEligible(target)) {
            self.focused = null;
            return null;
        }
        return .{ .target = target, .event = event };
    }
};

test "hit testing uses last-painted order, clipping and visibility" {
    const testing = @import("std").testing;
    var storage: core.Scene.FixedStorage(8) = .{};
    var scene: core.Scene = undefined;
    try scene.initFixed(storage.slots[0..]);
    defer scene.deinit();

    const background = try scene.create();
    const middle = try scene.create();
    const top = try scene.create();
    const hidden = try scene.create();
    const empty = try scene.create();
    const clipped = try scene.create();
    try scene.setVisible(hidden, false);

    const targets = [_]HitTarget{
        .{ .id = background, .bounds = .{ .x = 0, .y = 0, .width = 100, .height = 100 } },
        .{ .id = middle, .bounds = .{ .x = 20, .y = 20, .width = 60, .height = 60 } },
        .{ .id = top, .bounds = .{ .x = 30, .y = 30, .width = 20, .height = 20 } },
        .{ .id = hidden, .bounds = .{ .x = 0, .y = 0, .width = 100, .height = 100 }, .visible = false },
        .{ .id = empty, .bounds = .{ .x = 35, .y = 35, .width = 0, .height = 10 } },
        .{
            .id = clipped,
            .bounds = .{ .x = 0, .y = 0, .width = 100, .height = 100 },
            .clip = .{ .x = 70, .y = 70, .width = 20, .height = 20 },
        },
    };
    const validator = Validator.fromScene(&scene);

    try testing.expect(hitTest(&targets, .{ .x = 35, .y = 35 }, validator).?.eql(top));
    try testing.expect(hitTest(&targets, .{ .x = 25, .y = 25 }, validator).?.eql(middle));
    try testing.expect(hitTest(&targets, .{ .x = 10, .y = 10 }, validator).?.eql(background));
    // Clipped target only receives input inside its clip rectangle, allowing
    // the earlier background target to win outside it.
    try testing.expect(hitTest(&targets, .{ .x = 75, .y = 75 }, validator).?.eql(clipped));
    try testing.expect(hitTest(&targets, .{ .x = 10, .y = 75 }, validator).?.eql(background));
    // Half-open bounds exclude the right and bottom edges.
    try testing.expect(hitTest(&targets, .{ .x = 100, .y = 50 }, validator) == null);
    try testing.expect(hitTest(&targets, .{ .x = 50, .y = 100 }, validator) == null);
    try testing.expect(hitTestIndex(&targets, .{ .x = 35, .y = 35 }, validator).? == 2);

    // A hidden scene node is skipped even when the target entry says visible.
    try scene.setVisible(top, false);
    try testing.expect(hitTest(&targets, .{ .x = 35, .y = 35 }, validator).?.eql(middle));
}

test "pointer capture routes outside bounds and releases on up" {
    const testing = @import("std").testing;
    var storage: core.Scene.FixedStorage(4) = .{};
    var scene: core.Scene = undefined;
    try scene.initFixed(storage.slots[0..]);
    defer scene.deinit();

    const button = try scene.create();
    const other = try scene.create();
    const targets = [_]HitTarget{
        .{ .id = other, .bounds = .{ .x = 0, .y = 0, .width = 200, .height = 200 } },
        .{ .id = button, .bounds = .{ .x = 10, .y = 10, .width = 20, .height = 20 } },
    };
    const validator = Validator.fromScene(&scene);
    var state: InputState = .{};

    const down = state.dispatch(&targets, validator, .{ .pointer = .{
        .phase = .down,
        .position = .{ .x = 15, .y = 15 },
        .button = .primary,
    } }).?;
    try testing.expect(down.target.eql(button));
    try testing.expect(state.capturedNode().?.eql(button));

    const outside = state.dispatch(&targets, validator, .{ .pointer = .{
        .phase = .move,
        .position = .{ .x = 150, .y = 150 },
    } }).?;
    try testing.expect(outside.target.eql(button));

    // A second down while captured stays with the captured target.
    const nested_down = state.dispatch(&targets, validator, .{ .pointer = .{
        .phase = .down,
        .position = .{ .x = 150, .y = 150 },
        .button = .secondary,
    } }).?;
    try testing.expect(nested_down.target.eql(button));

    const up = state.dispatch(&targets, validator, .{ .pointer = .{
        .phase = .up,
        .position = .{ .x = 150, .y = 150 },
        .button = .primary,
    } }).?;
    try testing.expect(up.target.eql(button));
    try testing.expect(state.capturedNode() == null);

    // Without capture, the next move hit tests normally.
    const after = state.dispatch(&targets, validator, .{ .pointer = .{
        .phase = .move,
        .position = .{ .x = 150, .y = 150 },
    } }).?;
    try testing.expect(after.target.eql(other));
}

test "pointer cancel and explicit capture loss release safely" {
    const testing = @import("std").testing;
    var storage: core.Scene.FixedStorage(4) = .{};
    var scene: core.Scene = undefined;
    try scene.initFixed(storage.slots[0..]);
    defer scene.deinit();

    const target = try scene.create();
    const targets = [_]HitTarget{
        .{ .id = target, .bounds = .{ .x = 0, .y = 0, .width = 10, .height = 10 } },
    };
    const validator = Validator.fromScene(&scene);
    var state: InputState = .{};

    _ = state.dispatch(&targets, validator, .{ .pointer = .{
        .phase = .down,
        .position = .{ .x = 5, .y = 5 },
        .button = .primary,
    } }).?;
    try testing.expect(state.capturedNode().?.eql(target));

    // Non-matching loss is ignored.
    var other_scene_storage: core.Scene.FixedStorage(1) = .{};
    var other_scene: core.Scene = undefined;
    try other_scene.initFixed(other_scene_storage.slots[0..]);
    defer other_scene.deinit();
    const foreign = try other_scene.create();
    try testing.expect(!state.loseCapture(foreign));
    try testing.expect(state.capturedNode().?.eql(target));

    const cancel = state.dispatch(&targets, validator, .{ .pointer = .{
        .phase = .cancel,
        .position = .{ .x = 50, .y = 50 },
    } }).?;
    try testing.expect(cancel.target.eql(target));
    try testing.expect(state.capturedNode() == null);

    _ = state.dispatch(&targets, validator, .{ .pointer = .{
        .phase = .down,
        .position = .{ .x = 5, .y = 5 },
        .button = .primary,
    } }).?;
    try testing.expect(state.loseCapture(target));
    try testing.expect(state.capturedNode() == null);
    try testing.expect(state.releaseCapture() == null);
}

test "stale and foreign ids are rejected and cleared" {
    const testing = @import("std").testing;
    var storage: core.Scene.FixedStorage(4) = .{};
    var scene: core.Scene = undefined;
    try scene.initFixed(storage.slots[0..]);
    defer scene.deinit();
    var other_storage: core.Scene.FixedStorage(2) = .{};
    var other_scene: core.Scene = undefined;
    try other_scene.initFixed(other_storage.slots[0..]);
    defer other_scene.deinit();

    const target = try scene.create();
    const foreign = try other_scene.create();
    const validator = Validator.fromScene(&scene);
    const targets = [_]HitTarget{
        .{ .id = target, .bounds = .{ .x = 0, .y = 0, .width = 10, .height = 10 } },
    };
    var state: InputState = .{};

    try testing.expect(!state.focus(foreign, validator));
    try testing.expect(state.focusedNode() == null);
    try testing.expect(state.focus(target, validator));
    _ = state.dispatch(&targets, validator, .{ .pointer = .{
        .phase = .down,
        .position = .{ .x = 5, .y = 5 },
        .button = .primary,
    } }).?;

    try scene.destroy(target);
    // Stale focus fails at delivery and is cleared.
    try testing.expect(state.dispatch(&targets, validator, .{ .key = .{
        .phase = .down,
        .key = .{ .named = .enter },
    } }) == null);
    try testing.expect(state.focusedNode() == null);
    try testing.expect(state.focusedActionTarget(validator) == null);

    // Stale capture is dropped and pointer events fall back to hit testing.
    try testing.expect(state.dispatch(&targets, validator, .{ .pointer = .{
        .phase = .move,
        .position = .{ .x = 5, .y = 5 },
    } }) == null);
    try testing.expect(state.capturedNode() == null);

    // prune also clears a stale capture/focus after structure changes.
    const fresh = try scene.create();
    const fresh_targets = [_]HitTarget{
        .{ .id = fresh, .bounds = .{ .x = 0, .y = 0, .width = 10, .height = 10 } },
    };
    try testing.expect(state.focus(fresh, validator));
    _ = state.dispatch(&fresh_targets, validator, .{ .pointer = .{
        .phase = .down,
        .position = .{ .x = 5, .y = 5 },
        .button = .primary,
    } }).?;
    try scene.destroy(fresh);
    state.prune(validator);
    try testing.expect(state.focusedNode() == null);
    try testing.expect(state.capturedNode() == null);
}

test "focus traversal wraps and clamps while skipping ineligible entries" {
    const testing = @import("std").testing;
    var storage: core.Scene.FixedStorage(6) = .{};
    var scene: core.Scene = undefined;
    try scene.initFixed(storage.slots[0..]);
    defer scene.deinit();

    const a = try scene.create();
    const b = try scene.create();
    const c = try scene.create();
    const chain = [_]NodeId{ a, b, c };
    const validator = Validator.fromScene(&scene);
    var state: InputState = .{};

    try testing.expect(state.focus(a, validator));
    try testing.expect(state.focusNext(&chain, validator, .wrap).?.eql(b));
    try testing.expect(state.focusNext(&chain, validator, .wrap).?.eql(c));
    try testing.expect(state.focusNext(&chain, validator, .wrap).?.eql(a));
    try testing.expect(state.focusPrevious(&chain, validator, .wrap).?.eql(c));
    try testing.expect(state.focusPrevious(&chain, validator, .wrap).?.eql(b));

    // Clamp stays at the ends instead of wrapping.
    try testing.expect(state.focus(c, validator));
    try testing.expect(state.focusNext(&chain, validator, .clamp).?.eql(c));
    try testing.expect(state.focus(a, validator));
    try testing.expect(state.focusPrevious(&chain, validator, .clamp).?.eql(a));
    try testing.expect(state.focusNext(&chain, validator, .clamp).?.eql(b));

    // Ineligible entries (hidden, stale) are skipped in both directions.
    try scene.setVisible(b, false);
    try testing.expect(state.focus(a, validator));
    try testing.expect(state.focusNext(&chain, validator, .clamp).?.eql(c));
    try testing.expect(state.focusPrevious(&chain, validator, .clamp).?.eql(a));
    try scene.destroy(c);
    try testing.expect(state.focusNext(&chain, validator, .wrap).?.eql(a));

    // Focus absent from the chain starts at the first or last eligible entry.
    try testing.expect(state.focus(a, validator));
    const other = try scene.create();
    try testing.expect(state.focus(other, validator));
    try testing.expect(state.focusNext(&chain, validator, .clamp).?.eql(a));
    try testing.expect(state.focus(other, validator));
    try testing.expect(state.focusPrevious(&chain, validator, .wrap).?.eql(a));

    // Missing current focus starts from the chain beginning; an empty chain
    // yields null when nothing is focused.
    state.clearFocus();
    try testing.expect(state.focusNext(&chain, validator, .wrap).?.eql(a));
    state.clearFocus();
    const empty: []const NodeId = &.{};
    try testing.expect(state.focusNext(empty, validator, .wrap) == null);
}

test "keyboard and text events route through focus and clear stale focus" {
    const std = @import("std");
    const testing = std.testing;
    var storage: core.Scene.FixedStorage(4) = .{};
    var scene: core.Scene = undefined;
    try scene.initFixed(storage.slots[0..]);
    defer scene.deinit();

    const field = try scene.create();
    const validator = Validator.fromScene(&scene);
    var state: InputState = .{};

    // No focus routes nothing.
    try testing.expect(state.dispatch(&.{}, validator, .{ .key = .{
        .phase = .down,
        .key = .{ .named = .enter },
    } }) == null);

    try testing.expect(state.focus(field, validator));
    const key_route = state.dispatch(&.{}, validator, .{ .key = .{
        .phase = .down,
        .key = .{ .named = .tab },
        .modifiers = .{ .shift = true },
    } }).?;
    try testing.expect(key_route.target.eql(field));
    try testing.expect(actionForKey(key_route.event.key).? == .focus_previous);

    const text_route = state.dispatch(&.{}, validator, .{ .text = .{ .text = "héllo" } }).?;
    try testing.expect(text_route.target.eql(field));
    try testing.expect(std.mem.eql(u8, text_route.event.text.text, "héllo"));

    const composition_route = state.dispatch(&.{}, validator, .{ .composition = .{
        .phase = .update,
        .text = "に",
        .selection_start = 0,
        .selection_end = 3,
    } }).?;
    try testing.expect(composition_route.target.eql(field));
    try testing.expect(composition_route.event.composition.phase == .update);

    // Key-up still routes while focus is valid, but maps to no action.
    const key_up = state.dispatch(&.{}, validator, .{ .key = .{
        .phase = .up,
        .key = .{ .named = .space },
    } }).?;
    try testing.expect(key_up.target.eql(field));
    try testing.expect(actionForKey(key_up.event.key) == null);

    // Scroll hit tests at its position rather than using focus.
    const scroll_targets = [_]HitTarget{
        .{ .id = field, .bounds = .{ .x = 0, .y = 0, .width = 10, .height = 10 } },
    };
    const scroll_route = state.dispatch(&scroll_targets, validator, .{ .scroll = .{
        .position = .{ .x = 5, .y = 5 },
        .delta = .{ .x = 0, .y = -12 },
    } }).?;
    try testing.expect(scroll_route.target.eql(field));

    try scene.destroy(field);
    try testing.expect(state.dispatch(&.{}, validator, .{ .text = .{ .text = "x" } }) == null);
    try testing.expect(state.focusedNode() == null);
}

test "scene visibility gates focus and hit eligibility" {
    const testing = @import("std").testing;
    var storage: core.Scene.FixedStorage(2) = .{};
    var scene: core.Scene = undefined;
    try scene.initFixed(storage.slots[0..]);
    defer scene.deinit();

    const node = try scene.create();
    try scene.setVisible(node, false);
    const validator = Validator.fromScene(&scene);
    var state: InputState = .{};
    const targets = [_]HitTarget{
        .{ .id = node, .bounds = .{ .x = 0, .y = 0, .width = 10, .height = 10 } },
    };
    try testing.expect(!state.focus(node, validator));
    try testing.expect(hitTest(&targets, .{ .x = 5, .y = 5 }, validator) == null);
    try testing.expect(state.dispatch(&targets, validator, .{ .pointer = .{
        .phase = .down,
        .position = .{ .x = 5, .y = 5 },
        .button = .primary,
    } }) == null);
    try testing.expect(state.capturedNode() == null);
}
