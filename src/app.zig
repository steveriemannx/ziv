//! Retained Scene/Layout/Input/Paint integration layer.
//!
//! `App` owns fixed-capacity scene and layout trees, per-node retained control
//! state, committed hit targets, cached semantic entries, reusable paint
//! command/clip storage and borrowed viewport/font state. It never allocates:
//! every capacity is a compile-time constant and capacity exhaustion is
//! reported through the documented error sets.
//!
//! ## Lifetime and moves
//!
//! Initialize an `App` in place with `init` and keep it at that address while
//! any `core.NodeId` is live. The scene stores `self` in every `NodeId`, the
//! input validator borrows `self`, and fixed storage fields are borrowed by
//! the scene, layout and command list. `deinit` is idempotent at the same
//! address and releases no heap memory. `font.Engine` is borrowed and must
//! stay valid until after `deinit`; text slices passed to `create` and
//! `setText` are borrowed (never copied) until overwritten, destroyed or
//! `deinit`.
//!
//! ## Fixed capacities and layout storage
//!
//! Scene slots and record slots may be reused after `destroy`, but layout
//! nodes are never recycled (layout has no node-removal API; `destroy` calls
//! `Layout.detach`). The total number of layout nodes created over the
//! lifetime of one `App`, including the root, is therefore bounded by
//! `max_nodes`; later creates report `error.LayoutFull` even if scene slots
//! are free.
//!
//! ## Coordinates and frames
//!
//! Layout, hit targets and semantics use logical units; paint commands and
//! software rendering use physical pixels scaled by the stored device scale.
//! `resize` stores the viewport and re-measures label/button text when the
//! scale changes. `layout` is idempotent: it runs layout, rebuilds committed
//! hit targets and consumes layout requests. `render` is a full-frame,
//! idempotent render: it validates the surface, clears, emits visible widget
//! backgrounds in painter order, rasterizes commands, draws visible text, and
//! finally consumes paint requests and refreshes/consumes semantics. A failed
//! render leaves pending requests intact.
//!
//! ## Input and callbacks
//!
//! Pointer and keyboard input use committed hit targets plus `input.InputState`.
//! Only enabled, effectively visible buttons receive pointer input and focus;
//! hidden subtrees are skipped by hit targets, rendering and semantics.
//! Callbacks are invoked synchronously after state updates and invalidation;
//! they may call any non-reentrant App mutation (`setText`, `setVisible`,
//! `destroy`, ...) but must not call `render`, `deinit` or another `pointer` /
//! `key` handler on the same App. Mutations are reflected immediately and
//! invalidations remain pending for the next frame. Semantics slices and
//! names are borrowed until the next `refreshSemantics`, `destroy`, text
//! overwrite or `deinit`.

const std = @import("std");
const core = @import("core.zig");
const geometry = @import("geometry.zig");
const layout_mod = @import("layout.zig");
const input = @import("input.zig");
const paint = @import("paint.zig");
const software = @import("software.zig");
const font = @import("font.zig");
const controls = @import("controls.zig");

pub const max_nodes = 64;
/// Command capacity covers a clear plus four balanced commands per node.
pub const max_commands = max_nodes * 4 + 16;
pub const max_hit_targets = 64;
pub const max_semantics = 64;
pub const max_clips = 16;

pub const Action = struct {
    context: ?*anyopaque = null,
    callback: *const fn (context: ?*anyopaque, node: core.NodeId) void,
};

pub const NodeSpec = struct {
    widget: controls.Widget = .none,
    style: layout_mod.Style = .{},
    content_size: layout_mod.Size = .{},
    action: ?Action = null,
};

pub const SemanticsEntry = struct {
    node: core.NodeId,
    role: controls.SemanticsRole,
    name: []const u8,
    rect: geometry.Rect,
    enabled: bool,
    focused: bool,
    hovered: bool,
    pressed: bool,
    visible: bool,
};

pub const Viewport = struct {
    logical_width: f32 = 0,
    logical_height: f32 = 0,
    pixel_width: u32 = 0,
    pixel_height: u32 = 0,
    scale: f32 = 1,
};

const Record = struct {
    active: bool = false,
    scene_id: ?core.NodeId = null,
    layout_id: layout_mod.NodeId = .{ .index = 0 },
    widget: controls.Widget = .none,
    action: ?Action = null,
    content_size: geometry.Size = .{},
};

pub const App = struct {
    initialized: bool = false,
    engine: font.Engine = undefined,
    clear_color: paint.Color = paint.Color.black,
    viewport: Viewport = .{},
    root_id: core.NodeId = undefined,

    scene_storage: core.Scene.FixedStorage(max_nodes) = .{},
    scene: core.Scene = .{},
    layout_nodes: [max_nodes]layout_mod.Node = undefined,
    layout_engine: layout_mod.Layout = .{},
    input_state: input.InputState = .{},

    records: [max_nodes]Record = @splat(.{}),
    hit_targets: [max_hit_targets]input.HitTarget = undefined,
    hit_target_count: usize = 0,
    semantic_entries: [max_semantics]SemanticsEntry = undefined,
    semantic_count: usize = 0,

    commands_storage: [max_commands]paint.Command = undefined,
    commands: paint.CommandList = .{},
    clip_storage: [max_clips]paint.Clip = undefined,

    pub fn init(
        self: *App,
        engine: font.Engine,
        root_style: layout_mod.Style,
        clear_color: paint.Color,
    ) error{ TooManySlots, LayoutFull }!void {
        self.* = .{
            .engine = engine,
            .clear_color = clear_color,
            .root_id = undefined,
        };
        try self.scene.initFixed(self.scene_storage.slots[0..]);
        errdefer self.scene.deinit();
        self.layout_engine = try layout_mod.Layout.initFixed(self.layout_nodes[0..], root_style);
        self.commands = paint.CommandList.initFixed(self.commands_storage[0..]);

        self.root_id = self.scene.create() catch return error.TooManySlots;
        self.records[0] = .{
            .active = true,
            .scene_id = self.root_id,
            .layout_id = self.layout_engine.root(),
        };
        self.hit_target_count = 0;
        self.semantic_count = 0;
        self.initialized = true;
    }

    /// Releases retained state. Fixed storage is cleared but not freed.
    /// Calling `deinit` again at the same address is a no-op.
    pub fn deinit(self: *App) void {
        if (!self.initialized) return;
        self.initialized = false;
        self.scene.deinit();
        self.layout_engine.deinit();
        self.commands.reset();
        self.input_state = .{};
        self.records = @splat(.{});
        self.hit_target_count = 0;
        self.semantic_count = 0;
    }

    pub fn rootId(self: *const App) core.NodeId {
        return self.root_id;
    }

    const PendingKind = enum { layout, paint, semantics };

    fn findRecordIndex(self: *const App, id: core.NodeId) ?usize {
        for (self.records, 0..) |rec, index| {
            if (!rec.active) continue;
            if (rec.scene_id) |sid| {
                if (sid.eql(id)) return index;
            }
        }
        return null;
    }

    fn nodeFlags(self: *const App, id: core.NodeId) ?*const core.Node {
        if (id.scene != &self.scene) return null;
        const index: usize = @intCast(id.index);
        if (index >= self.scene.slots.len) return null;
        const slot = &self.scene.slots[index];
        if (slot.state != .live or slot.generation != id.generation) return null;
        return &slot.node;
    }

    fn hasPending(self: *const App, kind: PendingKind) bool {
        for (self.records) |rec| {
            if (!rec.active) continue;
            const id = rec.scene_id orelse continue;
            const node = self.nodeFlags(id) orelse continue;
            const pending = switch (kind) {
                .layout => node.layout_pending,
                .paint => node.paint_pending,
                .semantics => node.semantics_pending,
            };
            if (pending) return true;
        }
        return false;
    }

    pub fn needsLayout(self: *const App) bool {
        return self.hasPending(.layout);
    }

    pub fn needsPaint(self: *const App) bool {
        return self.hasPending(.paint);
    }

    pub fn needsSemantics(self: *const App) bool {
        return self.hasPending(.semantics);
    }

    fn requestPaintSemantics(self: *App, id: core.NodeId) void {
        _ = self.scene.requestPaint(id) catch {};
        _ = self.scene.requestSemantics(id) catch {};
    }

    fn requestLayoutPaintSemantics(self: *App, id: core.NodeId) void {
        _ = self.scene.requestLayout(id) catch {};
        _ = self.scene.requestPaint(id) catch {};
        _ = self.scene.requestSemantics(id) catch {};
    }

    fn requestAll(self: *App, want_layout: bool, want_paint: bool, want_semantics: bool) void {
        for (self.records) |rec| {
            if (!rec.active) continue;
            const id = rec.scene_id orelse continue;
            if (want_layout) _ = self.scene.requestLayout(id) catch {};
            if (want_paint) _ = self.scene.requestPaint(id) catch {};
            if (want_semantics) _ = self.scene.requestSemantics(id) catch {};
        }
    }

    fn consumeLayoutRequests(self: *App) void {
        for (self.records) |rec| {
            if (!rec.active) continue;
            const id = rec.scene_id orelse continue;
            _ = self.scene.takeLayoutRequest(id) catch {};
        }
    }

    fn consumePaintRequests(self: *App) void {
        for (self.records) |rec| {
            if (!rec.active) continue;
            const id = rec.scene_id orelse continue;
            _ = self.scene.takePaintRequest(id) catch {};
        }
    }

    fn consumeSemanticsRequests(self: *App) void {
        for (self.records) |rec| {
            if (!rec.active) continue;
            const id = rec.scene_id orelse continue;
            _ = self.scene.takeSemanticsRequest(id) catch {};
        }
    }

    fn sanitizeExtent(value: f32) f32 {
        if (!std.math.isFinite(value) or value < 0) return 0;
        return value;
    }

    fn sanitizeScale(value: f32) f32 {
        if (!std.math.isFinite(value) or value <= 0) return 1;
        return value;
    }

    fn measureWidget(self: *const App, widget: controls.Widget) geometry.Size {
        return switch (widget) {
            .label, .button => widget.measure(self.engine, self.viewport.scale),
            .none, .panel => .{},
        };
    }

    fn remeasureTextWidgets(self: *App) void {
        for (&self.records) |*rec| {
            if (!rec.active) continue;
            switch (rec.widget) {
                .label, .button => {
                    const size = rec.widget.measure(self.engine, self.viewport.scale);
                    rec.content_size = size;
                    self.layout_engine.setContentSize(rec.layout_id, size);
                },
                .none, .panel => {},
            }
        }
    }

    pub fn create(
        self: *App,
        parent: core.NodeId,
        spec: NodeSpec,
    ) error{ InvalidNode, SceneFull, LayoutFull, OutOfMemory, Cycle }!core.NodeId {
        const parent_index = self.findRecordIndex(parent) orelse return error.InvalidNode;
        const parent_layout = self.records[parent_index].layout_id;
        const parent_scene = self.records[parent_index].scene_id orelse return error.InvalidNode;
        var free_index: ?usize = null;
        for (self.records, 0..) |rec, index| {
            if (!rec.active) {
                free_index = index;
                break;
            }
        }
        const record_index = free_index orelse return error.SceneFull;

        const content_size = switch (spec.widget) {
            .label, .button => self.measureWidget(spec.widget),
            .none, .panel => spec.content_size,
        };
        const layout_id = self.layout_engine.createNode(spec.style, content_size) catch |err| switch (err) {
            error.LayoutFull => return error.LayoutFull,
            error.OutOfMemory => return error.OutOfMemory,
        };
        self.layout_engine.appendChild(parent_layout, layout_id) catch |err| switch (err) {
            error.InvalidNode => return error.InvalidNode,
            error.SelfParent, error.AlreadyHasParent, error.Cycle => return error.Cycle,
        };
        errdefer self.layout_engine.detach(layout_id) catch {};

        const scene_id = self.scene.create() catch |err| switch (err) {
            error.SceneFull => return error.SceneFull,
            error.OutOfMemory => return error.OutOfMemory,
        };
        errdefer self.scene.destroy(scene_id) catch {};

        self.scene.appendChild(parent_scene, scene_id) catch |err| switch (err) {
            error.ForeignNode, error.StaleNode => return error.InvalidNode,
            error.Cycle => return error.Cycle,
        };

        self.records[record_index] = .{
            .active = true,
            .scene_id = scene_id,
            .layout_id = layout_id,
            .widget = spec.widget,
            .action = spec.action,
            .content_size = content_size,
        };
        return scene_id;
    }

    fn deactivateSubtree(self: *App, id: core.NodeId) void {
        if (self.findRecordIndex(id)) |index| {
            self.records[index] = .{};
        }
        var child = self.scene.firstChild(id) catch null;
        while (child) |child_id| : (child = self.scene.nextSibling(child_id) catch null) {
            self.deactivateSubtree(child_id);
        }
    }

    pub fn destroy(self: *App, node: core.NodeId) error{ InvalidNode, CannotDestroyRoot }!void {
        const index = self.findRecordIndex(node) orelse return error.InvalidNode;
        if (node.eql(self.root_id)) return error.CannotDestroyRoot;
        const layout_id = self.records[index].layout_id;
        const parent_opt = self.scene.parent(node) catch return error.InvalidNode;

        self.deactivateSubtree(node);
        self.layout_engine.detach(layout_id) catch {};
        self.scene.destroy(node) catch {};
        self.input_state.prune(self.validator());
        self.rebuildHitTargets();
        self.refreshSemantics();
        if (parent_opt) |parent| {
            if (self.findRecordIndex(parent) != null) {
                self.requestLayoutPaintSemantics(parent);
            }
        }
    }

    pub fn setText(self: *App, node: core.NodeId, text_value: []const u8) error{InvalidNode}!void {
        const index = self.findRecordIndex(node) orelse return error.InvalidNode;
        const rec = &self.records[index];
        switch (rec.widget) {
            .label, .button => {
                _ = rec.widget.setText(text_value);
                const size = rec.widget.measure(self.engine, self.viewport.scale);
                rec.content_size = size;
                self.layout_engine.setContentSize(rec.layout_id, size);
                self.requestLayoutPaintSemantics(node);
            },
            .none, .panel => {},
        }
    }

    pub fn setEnabled(self: *App, node: core.NodeId, enabled: bool) error{InvalidNode}!void {
        const index = self.findRecordIndex(node) orelse return error.InvalidNode;
        const rec = &self.records[index];
        switch (rec.widget) {
            .button => |*button| {
                if (!button.setEnabled(enabled)) return;
                if (!enabled) {
                    _ = self.input_state.loseFocus(node);
                    _ = self.input_state.loseCapture(node);
                }
                self.requestPaintSemantics(node);
                self.rebuildHitTargets();
            },
            else => {},
        }
    }

    fn clearSubtreeButtonStates(self: *App, id: core.NodeId) void {
        if (self.findRecordIndex(id)) |index| {
            const rec = &self.records[index];
            if (rec.widget.asButton()) |button| {
                var changed = false;
                if (button.hovered) {
                    button.hovered = false;
                    changed = true;
                }
                if (button.pressed) {
                    button.pressed = false;
                    changed = true;
                }
                if (button.focused) {
                    button.focused = false;
                    changed = true;
                }
                if (changed) self.requestPaintSemantics(id);
            }
        }
        var child = self.scene.firstChild(id) catch null;
        while (child) |child_id| : (child = self.scene.nextSibling(child_id) catch null) {
            self.clearSubtreeButtonStates(child_id);
        }
    }

    pub fn setVisible(self: *App, node: core.NodeId, visible: bool) error{InvalidNode}!void {
        if (self.findRecordIndex(node) == null) return error.InvalidNode;
        const current = self.scene.isVisible(node) catch return error.InvalidNode;
        if (current == visible) return;
        self.scene.setVisible(node, visible) catch return error.InvalidNode;
        if (!visible) {
            self.clearSubtreeButtonStates(node);
            if (self.input_state.focusedNode()) |focused| {
                if (!self.isEffectivelyVisible(focused)) _ = self.input_state.loseFocus(focused);
            }
            if (self.input_state.capturedNode()) |captured| {
                if (!self.isEffectivelyVisible(captured)) _ = self.input_state.loseCapture(captured);
            }
        }
        self.requestPaintSemantics(node);
        self.rebuildHitTargets();
    }

    pub fn setStyle(self: *App, node: core.NodeId, style: layout_mod.Style) error{InvalidNode}!void {
        const index = self.findRecordIndex(node) orelse return error.InvalidNode;
        const rec = &self.records[index];
        self.layout_engine.setStyle(rec.layout_id, style);
        self.requestLayoutPaintSemantics(node);
    }

    pub fn setContentSize(self: *App, node: core.NodeId, size: layout_mod.Size) error{InvalidNode}!void {
        const index = self.findRecordIndex(node) orelse return error.InvalidNode;
        const rec = &self.records[index];
        rec.content_size = size;
        self.layout_engine.setContentSize(rec.layout_id, size);
        self.requestLayoutPaintSemantics(node);
    }

    pub fn resize(
        self: *App,
        logical_width: f32,
        logical_height: f32,
        pixel_width: u32,
        pixel_height: u32,
        scale: f32,
    ) void {
        const next: Viewport = .{
            .logical_width = sanitizeExtent(logical_width),
            .logical_height = sanitizeExtent(logical_height),
            .pixel_width = pixel_width,
            .pixel_height = pixel_height,
            .scale = sanitizeScale(scale),
        };
        if (next.logical_width == self.viewport.logical_width and
            next.logical_height == self.viewport.logical_height and
            next.pixel_width == self.viewport.pixel_width and
            next.pixel_height == self.viewport.pixel_height and
            next.scale == self.viewport.scale)
        {
            return;
        }
        const scale_changed = next.scale != self.viewport.scale;
        self.viewport = next;
        if (scale_changed) self.remeasureTextWidgets();
        self.requestAll(true, true, true);
    }

    fn isEffectivelyVisible(self: *const App, id: core.NodeId) bool {
        var cursor: ?core.NodeId = id;
        while (cursor) |current| {
            const visible = self.scene.isVisible(current) catch return false;
            if (!visible) return false;
            cursor = self.scene.parent(current) catch return false;
        }
        return true;
    }

    fn isInputEligible(self: *const App, id: core.NodeId) bool {
        const index = self.findRecordIndex(id) orelse return false;
        if (!self.isEffectivelyVisible(id)) return false;
        return switch (self.records[index].widget) {
            .button => |button| button.enabled,
            else => false,
        };
    }

    fn eligibleCallback(context: ?*const anyopaque, id: core.NodeId) bool {
        const self: *const App = @ptrCast(@alignCast(context orelse return false));
        return self.isInputEligible(id);
    }

    fn validator(self: *const App) input.Validator {
        return .{ .context = @ptrCast(self), .is_eligible = eligibleCallback };
    }

    fn hitTargets(self: *const App) []const input.HitTarget {
        return self.hit_targets[0..self.hit_target_count];
    }

    fn rebuildTargetsFrom(self: *App, id: core.NodeId) void {
        const visible = self.scene.isVisible(id) catch return;
        if (!visible) return;
        if (self.findRecordIndex(id)) |index| {
            const rec = &self.records[index];
            const is_button = switch (rec.widget) {
                .button => |button| button.enabled,
                else => false,
            };
            if (is_button and self.hit_target_count < max_hit_targets) {
                self.hit_targets[self.hit_target_count] = .{
                    .id = id,
                    .bounds = self.layout_engine.rect(rec.layout_id),
                    .clip = self.layout_engine.clipRect(rec.layout_id),
                    .visible = true,
                };
                self.hit_target_count += 1;
            }
        }
        var child = self.scene.firstChild(id) catch null;
        while (child) |child_id| : (child = self.scene.nextSibling(child_id) catch null) {
            self.rebuildTargetsFrom(child_id);
        }
    }

    fn rebuildHitTargets(self: *App) void {
        self.hit_target_count = 0;
        self.rebuildTargetsFrom(self.root_id);
    }

    fn collectSemantics(self: *App, id: core.NodeId) void {
        const visible = self.scene.isVisible(id) catch return;
        if (!visible) return;
        if (self.findRecordIndex(id)) |index| {
            if (self.semantic_count < max_semantics) {
                const rec = &self.records[index];
                const sem = rec.widget.semantics();
                const button = rec.widget.asButtonConst();
                self.semantic_entries[self.semantic_count] = .{
                    .node = id,
                    .role = sem.role,
                    .name = sem.name,
                    .rect = self.layout_engine.rect(rec.layout_id),
                    .enabled = sem.enabled,
                    .focused = sem.focused,
                    .hovered = if (button) |b| (b.hovered and b.enabled) else false,
                    .pressed = if (button) |b| (b.pressed and b.enabled) else false,
                    .visible = true,
                };
                self.semantic_count += 1;
            }
        }
        var child = self.scene.firstChild(id) catch null;
        while (child) |child_id| : (child = self.scene.nextSibling(child_id) catch null) {
            self.collectSemantics(child_id);
        }
    }

    /// Rebuilds the cached semantic entries from retained scene, layout and
    /// control state, then consumes pending semantic requests.
    pub fn refreshSemantics(self: *App) void {
        self.semantic_count = 0;
        self.collectSemantics(self.root_id);
        self.consumeSemanticsRequests();
    }

    /// Runs layout with the stored logical viewport, rebuilds committed hit
    /// targets and consumes pending layout requests. Idempotent.
    pub fn layout(self: *App) void {
        const result = self.layout_engine.layout(.{
            .width = self.viewport.logical_width,
            .height = self.viewport.logical_height,
        });
        self.rebuildHitTargets();
        self.consumeLayoutRequests();
        if (result.changed) self.requestAll(false, true, true);
    }

    pub fn semantics(self: *App) []const SemanticsEntry {
        return self.semantic_entries[0..self.semantic_count];
    }

    pub fn semanticsCount(self: *App) usize {
        return self.semantic_count;
    }

    pub fn semanticsAt(self: *App, index: usize) ?SemanticsEntry {
        if (index >= self.semantic_count) return null;
        return self.semantic_entries[index];
    }

    pub fn nodeRect(self: *const App, node: core.NodeId) geometry.Rect {
        const index = self.findRecordIndex(node) orelse return .{};
        return self.layout_engine.rect(self.records[index].layout_id);
    }

    pub fn nodeContentRect(self: *const App, node: core.NodeId) geometry.Rect {
        const index = self.findRecordIndex(node) orelse return .{};
        return self.layout_engine.contentRect(self.records[index].layout_id);
    }

    pub fn nodeClip(self: *const App, node: core.NodeId) geometry.Rect {
        const index = self.findRecordIndex(node) orelse return .{};
        return self.layout_engine.clipRect(self.records[index].layout_id);
    }

    pub fn buttonState(self: *App, node: core.NodeId) ?controls.Button {
        const index = self.findRecordIndex(node) orelse return null;
        return switch (self.records[index].widget) {
            .button => |button| button,
            else => null,
        };
    }

    pub fn focusedNode(self: *const App) ?core.NodeId {
        return self.input_state.focusedNode();
    }

    pub fn capturedNode(self: *const App) ?core.NodeId {
        return self.input_state.capturedNode();
    }

    fn collectFocusables(self: *App, id: core.NodeId, chain: []core.NodeId, count: *usize) void {
        const visible = self.scene.isVisible(id) catch return;
        if (!visible) return;
        if (self.findRecordIndex(id)) |index| {
            const is_button = switch (self.records[index].widget) {
                .button => |button| button.enabled,
                else => false,
            };
            if (is_button and count.* < chain.len) {
                chain[count.*] = id;
                count.* += 1;
            }
        }
        var child = self.scene.firstChild(id) catch null;
        while (child) |child_id| : (child = self.scene.nextSibling(child_id) catch null) {
            self.collectFocusables(child_id, chain, count);
        }
    }

    fn focusNode(self: *App, id: core.NodeId) bool {
        const old = self.input_state.focusedNode();
        if (old) |old_id| {
            if (old_id.eql(id)) return false;
        }
        if (!self.input_state.focus(id, self.validator())) return false;
        if (old) |old_id| {
            if (self.findRecordIndex(old_id)) |index| {
                if (self.records[index].widget.asButton()) |button| {
                    if (button.setFocused(false)) self.requestPaintSemantics(old_id);
                }
            }
        }
        if (self.findRecordIndex(id)) |index| {
            if (self.records[index].widget.asButton()) |button| {
                if (button.setFocused(true)) self.requestPaintSemantics(id);
            }
        }
        return true;
    }

    fn clearFocus(self: *App) bool {
        const old = self.input_state.focusedNode() orelse return false;
        self.input_state.clearFocus();
        if (self.findRecordIndex(old)) |index| {
            if (self.records[index].widget.asButton()) |button| {
                if (button.setFocused(false)) self.requestPaintSemantics(old);
            }
        }
        return true;
    }

    fn updateHover(self: *App, point: geometry.Point) bool {
        const hovered = input.hitTest(self.hitTargets(), point, self.validator());
        var changed = false;
        for (&self.records) |*rec| {
            if (!rec.active) continue;
            const id = rec.scene_id orelse continue;
            switch (rec.widget) {
                .button => |*button| {
                    const want = if (hovered) |h| h.eql(id) else false;
                    if (button.setHovered(want)) {
                        changed = true;
                        self.requestPaintSemantics(id);
                    }
                },
                else => {},
            }
        }
        return hovered != null or changed;
    }

    pub fn pointer(self: *App, event: input.PointerEvent) bool {
        if (event.phase == .down or event.phase == .up) {
            if (event.button) |button| {
                if (button != .primary) return false;
            }
        }
        switch (event.phase) {
            .down => {
                const routed = self.input_state.dispatch(
                    self.hitTargets(),
                    self.validator(),
                    .{ .pointer = event },
                ) orelse {
                    _ = self.updateHover(event.position);
                    return false;
                };
                const target = routed.target;
                _ = self.focusNode(target);
                if (self.findRecordIndex(target)) |index| {
                    if (self.records[index].widget.asButton()) |button| {
                        var changed = false;
                        if (button.setHovered(true)) changed = true;
                        if (button.setPressed(true)) changed = true;
                        if (changed) self.requestPaintSemantics(target);
                    }
                }
                return true;
            },
            .move => {
                _ = self.input_state.dispatch(
                    self.hitTargets(),
                    self.validator(),
                    .{ .pointer = event },
                );
                return self.updateHover(event.position);
            },
            .up => {
                const captured = self.input_state.capturedNode();
                const routed = self.input_state.dispatch(
                    self.hitTargets(),
                    self.validator(),
                    .{ .pointer = event },
                );
                const hover_live = self.updateHover(event.position);
                if (captured) |target| {
                    if (self.findRecordIndex(target)) |index| {
                        if (self.records[index].widget.asButton()) |button| {
                            if (button.enabled and button.pressed) {
                                const inside = self.nodeRect(target).contains(event.position) and
                                    self.isEffectivelyVisible(target);
                                if (inside) return self.activate(target);
                                if (button.setPressed(false)) self.requestPaintSemantics(target);
                                return true;
                            }
                        }
                    }
                }
                return routed != null or hover_live;
            },
            .cancel => {
                const routed = self.input_state.dispatch(
                    self.hitTargets(),
                    self.validator(),
                    .{ .pointer = event },
                );
                var changed = routed != null;
                for (&self.records) |*rec| {
                    if (!rec.active) continue;
                    const id = rec.scene_id orelse continue;
                    switch (rec.widget) {
                        .button => |*button| {
                            var state_changed = false;
                            if (button.pressed) {
                                _ = button.setPressed(false);
                                state_changed = true;
                            }
                            if (button.hovered) {
                                _ = button.setHovered(false);
                                state_changed = true;
                            }
                            if (state_changed) {
                                changed = true;
                                self.requestPaintSemantics(id);
                            }
                        },
                        else => {},
                    }
                }
                return changed;
            },
        }
    }

    pub fn scroll(self: *App, event: input.ScrollEvent) bool {
        const routed = self.input_state.dispatch(
            self.hitTargets(),
            self.validator(),
            .{ .scroll = event },
        );
        return routed != null;
    }

    pub fn key(self: *App, event: input.KeyEvent) bool {
        const action = input.actionForKey(event) orelse return false;
        switch (action) {
            .focus_next, .focus_previous => {
                var chain: [max_nodes]core.NodeId = undefined;
                var count: usize = 0;
                self.collectFocusables(self.root_id, chain[0..], &count);
                if (count == 0) return false;
                const old = self.input_state.focusedNode();
                const next = if (action == .focus_next)
                    self.input_state.focusNext(chain[0..count], self.validator(), .wrap)
                else
                    self.input_state.focusPrevious(chain[0..count], self.validator(), .wrap);
                if (old) |old_id| {
                    if (next == null or !next.?.eql(old_id)) {
                        if (self.findRecordIndex(old_id)) |index| {
                            if (self.records[index].widget.asButton()) |button| {
                                if (button.setFocused(false)) {
                                    self.requestPaintSemantics(old_id);
                                }
                            }
                        }
                    }
                }
                if (next) |next_id| {
                    if (self.findRecordIndex(next_id)) |index| {
                        if (self.records[index].widget.asButton()) |button| {
                            if (button.setFocused(true)) self.requestPaintSemantics(next_id);
                        }
                    }
                }
                return true;
            },
            .dismiss => return self.clearFocus(),
            .activate => {
                const target = self.input_state.focusedActionTarget(self.validator()) orelse return false;
                return self.activate(target);
            },
        }
    }

    pub fn text(self: *App, event: input.TextEvent) bool {
        const routed = self.input_state.dispatch(
            self.hitTargets(),
            self.validator(),
            .{ .text = event },
        );
        return routed != null;
    }

    pub fn composition(self: *App, event: input.CompositionEvent) bool {
        const routed = self.input_state.dispatch(
            self.hitTargets(),
            self.validator(),
            .{ .composition = event },
        );
        return routed != null;
    }

    /// Activates an enabled, visible button: clears the pressed flag, requests
    /// paint and semantics for the node, then invokes its action callback (if
    /// any). The callback may mutate the App; no state is touched afterwards.
    pub fn activate(self: *App, node: core.NodeId) bool {
        const index = self.findRecordIndex(node) orelse return false;
        if (!self.isInputEligible(node)) return false;
        const action = self.records[index].action;
        switch (self.records[index].widget) {
            .button => |*button| _ = button.setPressed(false),
            else => return false,
        }
        self.requestPaintSemantics(node);
        if (action) |act| act.callback(act.context, node);
        return true;
    }

    fn emitNodeBackgrounds(
        self: *App,
        id: core.NodeId,
    ) paint.CommandList.AppendError!void {
        const visible = self.scene.isVisible(id) catch return;
        if (!visible) return;
        if (self.findRecordIndex(id)) |index| {
            const rec = &self.records[index];
            try rec.widget.emitBackground(
                &self.commands,
                self.layout_engine.rect(rec.layout_id),
                self.layout_engine.clipRect(rec.layout_id),
                self.viewport.scale,
            );
        }
        var child = self.scene.firstChild(id) catch null;
        while (child) |child_id| : (child = self.scene.nextSibling(child_id) catch null) {
            try self.emitNodeBackgrounds(child_id);
        }
    }

    fn drawNodeTexts(self: *const App, id: core.NodeId, surface: font.Surface) void {
        const visible = self.scene.isVisible(id) catch return;
        if (!visible) return;
        if (self.findRecordIndex(id)) |index| {
            const rec = &self.records[index];
            rec.widget.drawText(
                self.engine,
                surface,
                self.layout_engine.rect(rec.layout_id),
                self.layout_engine.clipRect(rec.layout_id),
                self.viewport.scale,
            );
        }
        var child = self.scene.firstChild(id) catch null;
        while (child) |child_id| : (child = self.scene.nextSibling(child_id) catch null) {
            self.drawNodeTexts(child_id, surface);
        }
    }

    /// Renders a full frame into a caller-owned RGBA8888 surface.
    ///
    /// A zero-width or zero-height surface is validated and treated as a
    /// successful no-op that still consumes pending paint and semantic
    /// requests. On any error pending requests are left intact. Text is drawn
    /// after all background commands are rasterized, in painter order, using
    /// logical coordinates and clips.
    pub fn render(
        self: *App,
        pixels: []u8,
        pixel_width: usize,
        pixel_height: usize,
        stride: usize,
    ) !void {
        const surface = try software.Surface.init(pixels, pixel_width, pixel_height, stride);
        if (pixel_width == 0 or pixel_height == 0) {
            self.refreshSemantics();
            self.consumePaintRequests();
            return;
        }
        self.commands.reset();
        try self.commands.clear(self.clear_color);
        try self.emitNodeBackgrounds(self.root_id);
        var renderer = software.Renderer.init(surface, self.clip_storage[0..]);
        try renderer.render(self.commands.slice());
        self.drawNodeTexts(self.root_id, surface);
        self.refreshSemantics();
        self.consumePaintRequests();
    }
};

const testing = std.testing;
const Edges = geometry.Edges;

fn rectCenter(rect: geometry.Rect) geometry.Point {
    return .{ .x = rect.x + rect.width / 2, .y = rect.y + rect.height / 2 };
}

fn expectRectApprox(actual: geometry.Rect, expected: geometry.Rect) !void {
    try testing.expectApproxEqAbs(expected.x, actual.x, 0.001);
    try testing.expectApproxEqAbs(expected.y, actual.y, 0.001);
    try testing.expectApproxEqAbs(expected.width, actual.width, 0.001);
    try testing.expectApproxEqAbs(expected.height, actual.height, 0.001);
}

const CountContext = struct {
    app: *App,
    clicks: usize = 0,
    last: ?core.NodeId = null,
};

fn countCallback(context: ?*anyopaque, node: core.NodeId) void {
    const ctx: *CountContext = @ptrCast(@alignCast(context orelse return));
    ctx.clicks += 1;
    ctx.last = node;
}

const MutateContext = struct {
    app: *App,
    label_node: core.NodeId,
    hidden_node: core.NodeId,
    clicks: usize = 0,
};

fn mutateCallback(context: ?*anyopaque, node: core.NodeId) void {
    _ = node;
    const ctx: *MutateContext = @ptrCast(@alignCast(context orelse return));
    ctx.clicks += 1;
    ctx.app.setText(ctx.label_node, "Clicked") catch {};
    ctx.app.setVisible(ctx.hidden_node, false) catch {};
}

const DestroyContext = struct {
    app: *App,
    destroyed: bool = false,
};

fn destroyCallback(context: ?*anyopaque, node: core.NodeId) void {
    const ctx: *DestroyContext = @ptrCast(@alignCast(context orelse return));
    ctx.destroyed = true;
    ctx.app.destroy(node) catch {};
}

fn buttonSpec(style: layout_mod.Style, action: ?Action) NodeSpec {
    return .{
        .widget = .{ .button = .{
            .label = "Button",
            .style = .{
                .fill = paint.Color.rgb(20, 100, 200),
                .hover_fill = paint.Color.rgb(30, 120, 220),
                .active_fill = paint.Color.rgb(40, 140, 240),
                .disabled_fill = paint.Color.rgb(50, 60, 70),
                .border = paint.Color.rgb(200, 200, 200),
                .hover_border = paint.Color.rgb(220, 220, 220),
                .focus_border = paint.Color.rgb(250, 200, 40),
                .disabled_border = paint.Color.rgb(80, 80, 80),
                .text = paint.Color.white,
                .disabled_text = paint.Color.rgb(120, 120, 120),
                .padding = Edges.all(4),
                .height = 24,
                .font_size = 12,
            },
        } },
        .style = style,
        .action = action,
    };
}

test "init layout render and flag consumption stay in sync" {
    var bitmap = font.BitmapEngine.init();
    var app: App = undefined;
    try app.init(bitmap.engine(), .{
        .direction = .column,
        .padding = Edges.all(5),
        .gap = 5,
    }, paint.Color.rgb(10, 20, 30));
    defer app.deinit();

    try testing.expect(app.needsLayout());
    try testing.expect(app.needsPaint());
    try testing.expect(app.needsSemantics());
    try testing.expectError(error.CannotDestroyRoot, app.destroy(app.rootId()));
    // Invalid/stale-style ids are rejected by record lookup without touching scene.
    const foreign_scene: core.Scene = undefined;
    const foreign: core.NodeId = .{ .scene = &foreign_scene, .index = 0, .generation = 1 };
    try testing.expectError(error.InvalidNode, app.destroy(foreign));
    try testing.expectError(error.InvalidNode, app.create(foreign, .{}));
    try testing.expectError(error.InvalidNode, app.setText(foreign, "x"));
    try testing.expectError(error.InvalidNode, app.setEnabled(foreign, false));
    try testing.expectError(error.InvalidNode, app.setVisible(foreign, false));
    try testing.expectError(error.InvalidNode, app.setStyle(foreign, .{}));
    try testing.expectError(error.InvalidNode, app.setContentSize(foreign, .{}));

    const root = app.rootId();
    const panel = try app.create(root, .{
        .widget = .{ .panel = .{ .fill = paint.Color.rgb(200, 30, 40) } },
        .style = .{ .width = .{ .fixed = 100 }, .height = .{ .fixed = 30 } },
    });
    const label = try app.create(root, .{
        .widget = .{ .label = .{ .text = "Hello", .style = .{ .font_size = 12 } } },
        .style = .{ .width = .{ .fixed = 80 }, .height = .{ .fixed = 20 } },
    });
    app.resize(120, 80, 120, 80, 1);
    try testing.expect(app.needsLayout());
    app.layout();
    try testing.expect(!app.needsLayout());
    try testing.expect(app.needsPaint());
    try testing.expect(app.needsSemantics());
    try expectRectApprox(app.nodeRect(root), .{ .x = 0, .y = 0, .width = 120, .height = 80 });
    try expectRectApprox(app.nodeRect(panel), .{ .x = 5, .y = 5, .width = 100, .height = 30 });
    try expectRectApprox(app.nodeRect(label), .{ .x = 5, .y = 40, .width = 80, .height = 20 });
    try expectRectApprox(app.nodeContentRect(panel), .{ .x = 5, .y = 5, .width = 100, .height = 30 });
    try expectRectApprox(app.nodeClip(panel), .{ .x = 5, .y = 5, .width = 100, .height = 30 });

    var pixels: [120 * 80 * 4]u8 = @splat(0);
    try app.render(pixels[0..], 120, 80, 120 * 4);
    try testing.expect(!app.needsPaint());
    try testing.expect(!app.needsSemantics());
    try testing.expect(!app.needsLayout());
    const surface = try software.Surface.init(pixels[0..], 120, 80, 120 * 4);
    try testing.expect(surface.getPixel(10, 10)[0] == 200);
    try testing.expect(surface.getPixel(10, 10)[1] == 30);
    try testing.expect(surface.getPixel(119, 79)[0] == 10);

    // Repeated layout after render is idempotent and does not wake flags.
    app.layout();
    try testing.expect(!app.needsLayout());
    try testing.expect(!app.needsPaint());
    try testing.expect(!app.needsSemantics());

    try testing.expect(app.semanticsCount() >= 3);
    try testing.expect(app.semanticsAt(app.semanticsCount()) == null);
    var saw_label = false;
    for (app.semantics()) |entry| {
        if (entry.node.eql(label)) {
            saw_label = true;
            try testing.expect(entry.role == .label);
            try testing.expectEqualStrings("Hello", entry.name);
            try testing.expect(entry.visible);
            try testing.expect(entry.enabled);
        }
    }
    try testing.expect(saw_label);

    // Idempotent deinit at the same address.
    app.deinit();
    app.deinit();
    try testing.expect(!app.needsLayout());
    try testing.expectEqual(@as(usize, 0), app.semanticsCount());
}

test "mouse hover click capture cancel and disabled release" {
    var bitmap = font.BitmapEngine.init();
    var app: App = undefined;
    try app.init(bitmap.engine(), .{ .padding = Edges.all(10) }, paint.Color.rgb(5, 6, 7));
    defer app.deinit();
    app.resize(200, 100, 200, 100, 1);
    var counter: CountContext = .{ .app = &app };
    const button = try app.create(app.rootId(), buttonSpec(
        .{ .width = .{ .fixed = 100 }, .height = .{ .fixed = 40 } },
        .{ .context = &counter, .callback = countCallback },
    ));
    app.layout();
    try expectRectApprox(app.nodeRect(button), .{ .x = 10, .y = 10, .width = 100, .height = 40 });
    const center: geometry.Point = .{ .x = 50, .y = 25 };
    const outside: geometry.Point = .{ .x = 150, .y = 80 };

    // Hover enters and leaves.
    try testing.expect(app.pointer(.{ .phase = .move, .position = center }));
    try testing.expect(app.buttonState(button).?.hovered);
    try testing.expect(app.needsPaint());
    try testing.expect(app.needsSemantics());
    try testing.expect(app.pointer(.{ .phase = .move, .position = outside }));
    try testing.expect(!app.buttonState(button).?.hovered);

    // Primary down focuses, captures, hovers and presses.
    try testing.expect(app.pointer(.{ .phase = .down, .position = center, .button = .primary }));
    try testing.expect(app.capturedNode().?.eql(button));
    try testing.expect(app.focusedNode().?.eql(button));
    try testing.expect(app.buttonState(button).?.hovered);
    try testing.expect(app.buttonState(button).?.pressed);
    try testing.expect(app.buttonState(button).?.focused);

    // Captured move outside keeps capture and press but clears hover.
    try testing.expect(app.pointer(.{ .phase = .move, .position = outside }));
    try testing.expect(app.capturedNode().?.eql(button));
    try testing.expect(!app.buttonState(button).?.hovered);
    try testing.expect(app.buttonState(button).?.pressed);
    // Release outside does not activate.
    try testing.expect(app.pointer(.{ .phase = .up, .position = outside, .button = .primary }));
    try testing.expect(app.capturedNode() == null);
    try testing.expect(!app.buttonState(button).?.pressed);
    try testing.expectEqual(@as(usize, 0), counter.clicks);

    // Full click activates once and preserves focus.
    try testing.expect(app.pointer(.{ .phase = .down, .position = center, .button = .primary }));
    try testing.expect(app.pointer(.{ .phase = .up, .position = center, .button = .primary }));
    try testing.expectEqual(@as(usize, 1), counter.clicks);
    try testing.expect(counter.last.?.eql(button));
    try testing.expect(!app.buttonState(button).?.pressed);
    try testing.expect(app.buttonState(button).?.hovered);
    try testing.expect(app.focusedNode().?.eql(button));
    try testing.expect(app.capturedNode() == null);

    // Cancel clears press, hover and capture without activation.
    try testing.expect(app.pointer(.{ .phase = .down, .position = center, .button = .primary }));
    try testing.expect(app.buttonState(button).?.pressed);
    try testing.expect(app.pointer(.{ .phase = .cancel, .position = center }));
    try testing.expect(app.capturedNode() == null);
    try testing.expect(!app.buttonState(button).?.pressed);
    try testing.expect(!app.buttonState(button).?.hovered);
    try testing.expectEqual(@as(usize, 1), counter.clicks);

    // Secondary button is rejected and does not capture.
    try testing.expect(!app.pointer(.{ .phase = .down, .position = center, .button = .secondary }));
    try testing.expect(app.capturedNode() == null);

    // Disabling during a press clears capture and prevents activation on up.
    try testing.expect(app.pointer(.{ .phase = .down, .position = center, .button = .primary }));
    try app.setEnabled(button, false);
    try testing.expect(app.capturedNode() == null);
    try testing.expect(app.focusedNode() == null);
    try testing.expect(!app.buttonState(button).?.pressed);
    try testing.expect(!app.buttonState(button).?.focused);
    try testing.expect(!app.pointer(.{ .phase = .down, .position = center, .button = .primary }));
    try app.setEnabled(button, true);
    try testing.expect(app.pointer(.{ .phase = .up, .position = center, .button = .primary }) == false or counter.clicks == 1);
    try testing.expectEqual(@as(usize, 1), counter.clicks);
}

test "keyboard focus traversal activation and escape" {
    var bitmap = font.BitmapEngine.init();
    var app: App = undefined;
    try app.init(bitmap.engine(), .{
        .direction = .column,
        .padding = Edges.all(5),
        .gap = 5,
    }, paint.Color.rgb(1, 1, 1));
    defer app.deinit();
    app.resize(200, 140, 200, 140, 1);
    var counter: CountContext = .{ .app = &app };
    const action: Action = .{ .context = &counter, .callback = countCallback };
    const b1 = try app.create(app.rootId(), buttonSpec(.{ .width = .{ .fixed = 80 }, .height = .{ .fixed = 24 } }, action));
    const b2 = try app.create(app.rootId(), buttonSpec(.{ .width = .{ .fixed = 80 }, .height = .{ .fixed = 24 } }, action));
    const b3 = try app.create(app.rootId(), buttonSpec(.{ .width = .{ .fixed = 80 }, .height = .{ .fixed = 24 } }, action));
    const b4 = try app.create(app.rootId(), buttonSpec(.{ .width = .{ .fixed = 80 }, .height = .{ .fixed = 24 } }, action));
    try app.setEnabled(b3, false);
    app.layout();
    try testing.expect(app.focusedNode() == null);

    const tab_down: input.KeyEvent = .{ .phase = .down, .key = .{ .named = .tab } };
    const shift_tab_down: input.KeyEvent = .{ .phase = .down, .key = .{ .named = .tab }, .modifiers = .{ .shift = true } };
    const space_down: input.KeyEvent = .{ .phase = .down, .key = .{ .named = .space } };
    const enter_down: input.KeyEvent = .{ .phase = .down, .key = .{ .named = .enter } };
    const escape_down: input.KeyEvent = .{ .phase = .down, .key = .{ .named = .escape } };

    try testing.expect(app.key(tab_down));
    try testing.expect(app.focusedNode().?.eql(b1));
    try testing.expect(app.buttonState(b1).?.focused);
    try testing.expect(app.key(tab_down));
    try testing.expect(app.focusedNode().?.eql(b2));
    try testing.expect(!app.buttonState(b1).?.focused);
    try testing.expect(app.key(tab_down));
    try testing.expect(app.focusedNode().?.eql(b4));
    try testing.expect(app.key(tab_down));
    try testing.expect(app.focusedNode().?.eql(b1));
    try testing.expect(app.key(shift_tab_down));
    try testing.expect(app.focusedNode().?.eql(b4));
    try testing.expect(!app.key(.{ .phase = .up, .key = .{ .named = .tab } }));

    try testing.expect(app.key(space_down));
    try testing.expectEqual(@as(usize, 1), counter.clicks);
    try testing.expect(counter.last.?.eql(b4));
    try testing.expect(app.key(enter_down));
    try testing.expectEqual(@as(usize, 2), counter.clicks);
    try testing.expect(app.buttonState(b4).?.focused);

    try testing.expect(app.key(escape_down));
    try testing.expect(app.focusedNode() == null);
    try testing.expect(!app.buttonState(b4).?.focused);
    try testing.expect(!app.key(escape_down));
    try testing.expect(!app.key(space_down));

    // Text, composition and scroll route without mutating upright controls.
    try testing.expect(!app.text(.{ .text = "ignored" }));
    try testing.expect(!app.composition(.{ .phase = .update, .text = "ignored" }));
    const rect = app.nodeRect(b1);
    const scroll_pos: geometry.Point = .{ .x = rect.x + rect.width / 2, .y = rect.y + rect.height / 2 };
    try testing.expect(app.scroll(.{ .position = scroll_pos, .delta = .{ .x = 0, .y = 10 } }));
    try testing.expect(app.key(tab_down));
    try testing.expect(app.focusedNode().?.eql(b1));
    try testing.expect(app.text(.{ .text = "ignored" }));
    try testing.expect(app.composition(.{ .phase = .commit, .text = "ignored" }));
    try testing.expect(app.key(escape_down));

    // Disabling the focused button clears focus; traversal starts at b2.
    try testing.expect(app.key(tab_down));
    try testing.expect(app.focusedNode().?.eql(b1));
    try app.setEnabled(b1, false);
    try testing.expect(app.focusedNode() == null);
    try testing.expect(!app.buttonState(b1).?.focused);
    try testing.expect(app.key(tab_down));
    try testing.expect(app.focusedNode().?.eql(b2));

    // Hidden buttons are skipped by traversal.
    try app.setVisible(b2, false);
    try testing.expect(app.focusedNode() == null);
    try testing.expect(app.key(tab_down));
    try testing.expect(app.focusedNode().?.eql(b4));
    try app.setVisible(b2, true);
    try app.setEnabled(b1, true);
    try testing.expect(app.key(shift_tab_down));
    try testing.expect(app.focusedNode().?.eql(b2));
    try testing.expect(app.key(tab_down));
    try testing.expect(app.focusedNode().?.eql(b4));
}

test "disabled and hidden subtrees skip targets semantics and focus" {
    var bitmap = font.BitmapEngine.init();
    var app: App = undefined;
    try app.init(bitmap.engine(), .{
        .direction = .column,
        .padding = Edges.all(5),
        .gap = 5,
    }, paint.Color.rgb(1, 2, 3));
    defer app.deinit();
    app.resize(180, 120, 180, 120, 1);
    var counter: CountContext = .{ .app = &app };
    const action: Action = .{ .context = &counter, .callback = countCallback };
    const first = try app.create(app.rootId(), buttonSpec(.{ .width = .{ .fixed = 80 }, .height = .{ .fixed = 30 } }, action));
    const panel = try app.create(app.rootId(), .{
        .widget = .{ .panel = .{ .fill = paint.Color.rgb(80, 70, 60) } },
        .style = .{ .width = .{ .fixed = 100 }, .height = .{ .fixed = 50 } },
    });
    const child = try app.create(panel, buttonSpec(.{ .width = .{ .fixed = 60 }, .height = .{ .fixed = 24 } }, action));
    app.layout();
    const first_center = rectCenter(app.nodeRect(first));
    const child_center = rectCenter(app.nodeRect(child));

    try app.setEnabled(first, false);
    try testing.expect(!app.pointer(.{ .phase = .down, .position = first_center, .button = .primary }));
    try testing.expect(app.capturedNode() == null);
    app.refreshSemantics();
    var first_entry: ?SemanticsEntry = null;
    for (app.semantics()) |entry| {
        if (entry.node.eql(first)) first_entry = entry;
    }
    try testing.expect(first_entry != null);
    try testing.expect(!first_entry.?.enabled);
    try app.setEnabled(first, true);
    try testing.expect(app.pointer(.{ .phase = .down, .position = first_center, .button = .primary }));
    try testing.expect(app.capturedNode().?.eql(first));
    _ = app.pointer(.{ .phase = .cancel, .position = first_center });

    // Hiding a leaf removes it from targets and semantics and clears focus.
    try app.setVisible(first, false);
    try testing.expect(app.focusedNode() == null);
    try testing.expect(app.capturedNode() == null);
    try testing.expect(!app.pointer(.{ .phase = .down, .position = first_center, .button = .primary }));
    try testing.expect(!app.buttonState(first).?.hovered);
    try testing.expect(!app.buttonState(first).?.pressed);
    try testing.expect(!app.buttonState(first).?.focused);
    app.refreshSemantics();
    for (app.semantics()) |entry| {
        try testing.expect(!entry.node.eql(first));
    }
    try app.setVisible(first, true);
    try testing.expect(app.pointer(.{ .phase = .move, .position = first_center }));
    try testing.expect(app.buttonState(first).?.hovered);
    _ = app.pointer(.{ .phase = .cancel, .position = first_center });
    try app.setVisible(first, false);

    // Focus and capture inside a subtree are cleared when an ancestor hides.
    const tab_down: input.KeyEvent = .{ .phase = .down, .key = .{ .named = .tab } };
    try testing.expect(app.key(tab_down));
    try testing.expect(app.focusedNode().?.eql(child));
    try testing.expect(app.pointer(.{ .phase = .down, .position = child_center, .button = .primary }));
    try testing.expect(app.capturedNode().?.eql(child));
    try testing.expect(app.buttonState(child).?.pressed);
    try app.setVisible(panel, false);
    try testing.expect(app.focusedNode() == null);
    try testing.expect(app.capturedNode() == null);
    try testing.expect(!app.buttonState(child).?.pressed);
    try testing.expect(!app.buttonState(child).?.hovered);
    try testing.expect(!app.buttonState(child).?.focused);
    try testing.expect(!app.pointer(.{ .phase = .down, .position = child_center, .button = .primary }));
    try testing.expect(!app.key(tab_down));
    app.refreshSemantics();
    for (app.semantics()) |entry| {
        try testing.expect(!entry.node.eql(panel));
        try testing.expect(!entry.node.eql(child));
    }
    try app.setVisible(panel, true);
    try testing.expect(app.key(tab_down));
    try testing.expect(app.focusedNode().?.eql(child));
    try testing.expect(app.pointer(.{ .phase = .down, .position = child_center, .button = .primary }));
    try testing.expect(app.pointer(.{ .phase = .up, .position = child_center, .button = .primary }));
    try testing.expectEqual(@as(usize, 1), counter.clicks);
}

test "destroy subtree cleanup and layout gap closure" {
    var bitmap = font.BitmapEngine.init();
    var app: App = undefined;
    try app.init(bitmap.engine(), .{
        .direction = .column,
        .padding = Edges.all(5),
        .gap = 5,
    }, paint.Color.rgb(3, 4, 5));
    defer app.deinit();
    app.resize(220, 160, 220, 160, 1);
    var counter: CountContext = .{ .app = &app };
    const action: Action = .{ .context = &counter, .callback = countCallback };
    const group = try app.create(app.rootId(), .{
        .widget = .{ .panel = .{ .fill = paint.Color.rgb(90, 80, 70) } },
        .style = .{ .width = .{ .fixed = 100 }, .height = .{ .fixed = 40 } },
    });
    const child = try app.create(group, buttonSpec(.{ .width = .{ .fixed = 60 }, .height = .{ .fixed = 24 } }, action));
    const sibling = try app.create(app.rootId(), buttonSpec(.{ .width = .{ .fixed = 100 }, .height = .{ .fixed = 30 } }, action));
    app.layout();
    try expectRectApprox(app.nodeRect(group), .{ .x = 5, .y = 5, .width = 100, .height = 40 });
    try expectRectApprox(app.nodeRect(sibling), .{ .x = 5, .y = 50, .width = 100, .height = 30 });
    const child_center = rectCenter(app.nodeRect(child));

    const tab_down: input.KeyEvent = .{ .phase = .down, .key = .{ .named = .tab } };
    try testing.expect(app.key(tab_down));
    try testing.expect(app.focusedNode().?.eql(child));
    try testing.expect(app.pointer(.{ .phase = .down, .position = child_center, .button = .primary }));
    try testing.expect(app.capturedNode().?.eql(child));
    try testing.expect(app.buttonState(child).?.pressed);

    try app.destroy(group);
    try testing.expect(app.focusedNode() == null);
    try testing.expect(app.capturedNode() == null);
    try testing.expect(app.buttonState(group) == null);
    try testing.expect(app.buttonState(child) == null);
    try testing.expect(app.nodeRect(group).isEmpty());
    try testing.expect(app.nodeRect(child).isEmpty());
    for (app.semantics()) |entry| {
        try testing.expect(!entry.node.eql(group));
        try testing.expect(!entry.node.eql(child));
    }
    try testing.expect(app.needsLayout());
    try testing.expect(app.needsPaint());
    try testing.expect(app.needsSemantics());
    try testing.expectError(error.InvalidNode, app.destroy(group));
    try testing.expectError(error.InvalidNode, app.destroy(child));
    try testing.expectError(error.InvalidNode, app.setText(child, "gone"));
    try testing.expectError(error.InvalidNode, app.setEnabled(child, false));

    app.layout();
    try testing.expect(!app.needsLayout());
    try expectRectApprox(app.nodeRect(sibling), .{ .x = 5, .y = 5, .width = 100, .height = 30 });
    var pixels: [220 * 160 * 4]u8 = @splat(0);
    try app.render(pixels[0..], 220, 160, 220 * 4);
    try testing.expect(!app.needsPaint());
    try testing.expect(!app.needsSemantics());

    // The sibling remains interactive after the subtree is gone.
    const sibling_center = rectCenter(app.nodeRect(sibling));
    _ = app.pointer(.{ .phase = .cancel, .position = .{ .x = 0, .y = 0 } });
    try testing.expect(app.pointer(.{ .phase = .down, .position = sibling_center, .button = .primary }));
    try testing.expect(app.pointer(.{ .phase = .up, .position = sibling_center, .button = .primary }));
    try testing.expectEqual(@as(usize, 1), counter.clicks);
    try testing.expect(counter.last.?.eql(sibling));
}

test "semantics refresh tracks state and consumes only semantic requests" {
    var bitmap = font.BitmapEngine.init();
    var app: App = undefined;
    try app.init(bitmap.engine(), .{
        .direction = .column,
        .padding = Edges.all(4),
        .gap = 4,
    }, paint.Color.rgb(0, 0, 0));
    defer app.deinit();
    app.resize(180, 120, 180, 120, 1);
    var counter: CountContext = .{ .app = &app };
    const action: Action = .{ .context = &counter, .callback = countCallback };
    const label = try app.create(app.rootId(), .{
        .widget = .{ .label = .{ .text = "Status", .style = .{ .font_size = 12 } } },
        .style = .{ .width = .{ .fixed = 80 }, .height = .{ .fixed = 20 } },
    });
    const button = try app.create(app.rootId(), buttonSpec(.{ .width = .{ .fixed = 90 }, .height = .{ .fixed = 30 } }, action));
    app.layout();
    var pixels: [180 * 120 * 4]u8 = @splat(0);
    try app.render(pixels[0..], 180, 120, 180 * 4);
    try testing.expect(!app.needsPaint());
    try testing.expect(!app.needsSemantics());
    try testing.expect(app.buttonState(label) == null);

    try app.setText(label, "Updated");
    try testing.expect(app.needsLayout());
    try testing.expect(app.needsPaint());
    try testing.expect(app.needsSemantics());
    app.refreshSemantics();
    try testing.expect(!app.needsSemantics());
    try testing.expect(app.needsLayout());
    try testing.expect(app.needsPaint());
    var updated_entry: ?SemanticsEntry = null;
    for (app.semantics()) |entry| {
        if (entry.node.eql(label)) updated_entry = entry;
    }
    try testing.expect(updated_entry != null);
    try testing.expectEqualStrings("Updated", updated_entry.?.name);

    app.layout();
    try testing.expect(!app.needsLayout());
    try app.render(pixels[0..], 180, 120, 180 * 4);
    try testing.expect(!app.needsSemantics());
    try testing.expect(!app.needsPaint());

    const button_center = rectCenter(app.nodeRect(button));
    try testing.expect(app.pointer(.{ .phase = .down, .position = button_center, .button = .primary }));
    try app.render(pixels[0..], 180, 120, 180 * 4);
    var pressed_entry: ?SemanticsEntry = null;
    for (app.semantics()) |entry| {
        if (entry.node.eql(button)) pressed_entry = entry;
    }
    try testing.expect(pressed_entry != null);
    try testing.expect(pressed_entry.?.pressed);
    try testing.expect(pressed_entry.?.hovered);
    try testing.expect(pressed_entry.?.focused);
    try testing.expect(pressed_entry.?.enabled);
    try testing.expect(pressed_entry.?.role == .button);
    try testing.expectEqualStrings("Button", pressed_entry.?.name);
    try testing.expect(app.pointer(.{ .phase = .up, .position = button_center, .button = .primary }));
    try testing.expectEqual(@as(usize, 1), counter.clicks);
    app.refreshSemantics();
    for (app.semantics()) |entry| {
        if (entry.node.eql(button)) {
            try testing.expect(!entry.pressed);
            try testing.expect(entry.hovered);
            try testing.expect(entry.focused);
        }
    }

    // Style and content-size edits request layout, paint and semantics.
    try app.setStyle(label, .{ .width = .{ .fixed = 100 }, .height = .{ .fixed = 20 } });
    try testing.expect(app.needsLayout() and app.needsPaint() and app.needsSemantics());
    app.layout();
    try testing.expect(!app.needsLayout());
    try expectRectApprox(app.nodeRect(label), .{ .x = 4, .y = 4, .width = 100, .height = 20 });
    try app.setContentSize(button, .{ .width = 40, .height = 10 });
    try testing.expect(app.needsLayout() and app.needsPaint() and app.needsSemantics());
    app.layout();
    try expectRectApprox(app.nodeRect(button), .{ .x = 4, .y = 28, .width = 90, .height = 30 });

    try app.setEnabled(button, false);
    try testing.expect(app.needsPaint() and app.needsSemantics());
    try testing.expect(!app.needsLayout());
    try testing.expect(!app.activate(button));
    try app.setEnabled(button, true);
    try testing.expect(app.activate(button));
    try testing.expectEqual(@as(usize, 2), counter.clicks);
    try app.setVisible(button, false);
    try testing.expect(!app.activate(button));
    try testing.expect(app.needsPaint() and app.needsSemantics());
}

test "render is deterministic, clipped and scale aware" {
    var bitmap = font.BitmapEngine.init();
    var app: App = undefined;
    try app.init(bitmap.engine(), .{
        .direction = .column,
        .padding = Edges.all(5),
    }, paint.Color.rgb(7, 11, 13));
    defer app.deinit();
    app.resize(80, 60, 160, 120, 2);
    const parent = try app.create(app.rootId(), .{
        .widget = .{ .panel = .{ .fill = paint.Color.rgb(180, 40, 50) } },
        .style = .{
            .width = .{ .fixed = 20 },
            .height = .{ .fixed = 20 },
            .clip = true,
        },
    });
    const overflowing_label = try app.create(parent, .{
        .widget = .{ .label = .{
            .text = "WWWWWW",
            .style = .{
                .color = paint.Color.white,
                .fill = paint.Color.rgb(20, 90, 210),
                .font_size = 12,
                .padding = Edges.all(1),
            },
        } },
        .style = .{ .width = .{ .fixed = 100 }, .height = .{ .fixed = 20 } },
    });
    app.layout();
    try expectRectApprox(app.nodeRect(parent), .{ .x = 5, .y = 5, .width = 20, .height = 20 });
    try expectRectApprox(app.nodeRect(overflowing_label), .{ .x = 5, .y = 5, .width = 100, .height = 20 });
    try expectRectApprox(app.nodeClip(overflowing_label), .{ .x = 5, .y = 5, .width = 20, .height = 20 });

    var first: [160 * 120 * 4]u8 = @splat(0);
    var second: [160 * 120 * 4]u8 = @splat(0);
    try app.render(first[0..], 160, 120, 160 * 4);
    try testing.expect(!app.needsPaint());
    try testing.expect(!app.needsSemantics());
    try app.render(second[0..], 160, 120, 160 * 4);
    try testing.expectEqualSlices(u8, first[0..], second[0..]);
    try app.render(second[0..], 160, 120, 160 * 4);
    try testing.expectEqualSlices(u8, first[0..], second[0..]);

    const surface = try software.Surface.init(first[0..], 160, 120, 160 * 4);
    // The parent's clip is logical (5,5,20,20), i.e. physical 10..50 x 10..50.
    var saw_blue = false;
    var saw_white = false;
    for (0..120) |y| {
        for (0..160) |x| {
            const pixel = surface.getPixel(x, y);
            const inside_clip = x >= 10 and x < 50 and y >= 10 and y < 50;
            if (!inside_clip) {
                try testing.expect(pixel[0] == 7 and pixel[1] == 11 and pixel[2] == 13);
            } else {
                if (pixel[2] > 180 and pixel[0] < 60) saw_blue = true;
                if (pixel[0] > 240 and pixel[1] > 240 and pixel[2] > 240) saw_white = true;
            }
        }
    }
    try testing.expect(saw_blue);
    try testing.expect(saw_white);
    // Corner clear color is untouched.
    try testing.expect(surface.getPixel(0, 0)[0] == 7);
}

test "zero surfaces consume requests and render failures preserve pending work" {
    var bitmap = font.BitmapEngine.init();
    var app: App = undefined;
    try app.init(bitmap.engine(), .{}, paint.Color.rgb(2, 3, 4));
    defer app.deinit();
    app.resize(40, 30, 40, 30, 1);
    const panel = try app.create(app.rootId(), .{
        .widget = .{ .panel = .{ .fill = paint.Color.rgb(100, 110, 120) } },
        .style = .{ .width = .{ .fixed = 20 }, .height = .{ .fixed = 15 } },
    });
    app.layout();
    try testing.expect(app.needsPaint());
    try testing.expect(app.needsSemantics());

    var empty: [0]u8 = .{};
    try app.render(empty[0..], 0, 0, 0);
    try testing.expect(!app.needsPaint());
    try testing.expect(!app.needsSemantics());
    try testing.expect(!app.needsLayout());

    try app.setStyle(panel, .{ .width = .{ .fixed = 25 }, .height = .{ .fixed = 15 } });
    try testing.expect(app.needsLayout());
    try testing.expect(app.needsPaint());
    try testing.expect(app.needsSemantics());
    app.layout();
    try testing.expect(!app.needsLayout());
    try testing.expect(app.needsPaint());
    try testing.expect(app.needsSemantics());

    var too_small: [16 * 16 * 4]u8 = @splat(0);
    try testing.expectError(error.InvalidStride, app.render(too_small[0..], 16, 16, 16 * 3));
    try testing.expectError(error.BufferTooSmall, app.render(too_small[0..], 40, 30, 40 * 4));
    try testing.expect(app.needsPaint());
    try testing.expect(app.needsSemantics());

    var valid: [40 * 30 * 4]u8 = @splat(0);
    try app.render(valid[0..], 40, 30, 40 * 4);
    try testing.expect(!app.needsPaint());
    try testing.expect(!app.needsSemantics());
    const surface = try software.Surface.init(valid[0..], 40, 30, 40 * 4);
    try testing.expect(surface.getPixel(5, 5)[0] == 100);
    try testing.expect(surface.getPixel(30, 25)[0] == 2);

    // Zero width or height with non-zero other dimension is also a valid no-op.
    try app.setVisible(panel, false);
    try testing.expect(app.needsPaint());
    try app.render(valid[0..], 0, 30, 0);
    try testing.expect(!app.needsPaint());
    try testing.expect(!app.needsSemantics());
}

test "fixed capacity failures unwind without partial records" {
    var bitmap = font.BitmapEngine.init();
    var app: App = undefined;
    try app.init(bitmap.engine(), .{
        .direction = .row,
        .gap = 1,
    }, paint.Color.rgb(1, 1, 1));
    defer app.deinit();
    app.resize(400, 100, 400, 100, 1);
    var leaves: [max_nodes - 1]core.NodeId = undefined;
    for (&leaves) |*leaf| {
        leaf.* = try app.create(app.rootId(), .{
            .style = .{ .width = .{ .fixed = 4 }, .height = .{ .fixed = 4 } },
        });
    }
    app.layout();
    try testing.expectError(error.SceneFull, app.create(app.rootId(), .{}));
    const foreign_scene: core.Scene = undefined;
    const foreign: core.NodeId = .{ .scene = &foreign_scene, .index = 0, .generation = 1 };
    try testing.expectError(error.InvalidNode, app.create(foreign, .{}));
    app.refreshSemantics();
    try testing.expectEqual(@as(usize, max_nodes), app.semanticsCount());

    // Destroying a leaf frees scene/record slots but not an unrecyclable layout slot.
    const victim = leaves[leaves.len - 1];
    try app.destroy(victim);
    app.refreshSemantics();
    try testing.expectEqual(@as(usize, max_nodes - 1), app.semanticsCount());
    try testing.expectError(error.LayoutFull, app.create(app.rootId(), .{}));
    app.refreshSemantics();
    try testing.expectEqual(@as(usize, max_nodes - 1), app.semanticsCount());
    try testing.expectError(error.InvalidNode, app.setText(victim, "gone"));

    app.layout();
    var pixels: [400 * 100 * 4]u8 = @splat(0);
    try app.render(pixels[0..], 400, 100, 400 * 4);
    try testing.expect(!app.needsPaint());
    try testing.expect(!app.needsSemantics());
}

test "resize with a scale change remeasures text widgets" {
    var bitmap = font.BitmapEngine.init();
    var app: App = undefined;
    try app.init(bitmap.engine(), .{}, paint.Color.rgb(0, 0, 0));
    defer app.deinit();
    app.resize(200, 100, 200, 100, 1);
    const label = try app.create(app.rootId(), .{
        .widget = .{ .label = .{ .text = "Hi", .style = .{ .font_size = 10 } } },
    });
    const button = try app.create(app.rootId(), buttonSpec(.{}, null));
    app.layout();
    const label_height_1 = app.nodeRect(label).height;
    const button_width_1 = app.nodeRect(button).width;
    const label_width_1 = app.nodeRect(label).width;
    var pixels: [200 * 100 * 4]u8 = @splat(0);
    try app.render(pixels[0..], 200, 100, 200 * 4);
    try testing.expect(!app.needsLayout());

    // Same metrics do not wake the app.
    app.resize(200, 100, 200, 100, 1);
    try testing.expect(!app.needsLayout());
    try testing.expect(!app.needsPaint());

    app.resize(400, 200, 400, 200, 2);
    try testing.expect(app.needsLayout());
    try testing.expect(app.needsPaint());
    try testing.expect(app.needsSemantics());
    app.layout();
    const label_height_2 = app.nodeRect(label).height;
    const button_width_2 = app.nodeRect(button).width;
    const label_width_2 = app.nodeRect(label).width;
    try testing.expect(label_height_2 > label_height_1);
    try testing.expect(label_width_2 > label_width_1);
    try testing.expect(button_width_2 != button_width_1);
    try testing.expect(!app.needsLayout());
    try testing.expect(app.needsPaint());
    try testing.expect(app.needsSemantics());
    try testing.expect(app.viewport.scale == 2);
    try testing.expect(app.viewport.pixel_width == 400);
}

test "callbacks may mutate text visibility and destroy their own node" {
    var bitmap = font.BitmapEngine.init();
    var app: App = undefined;
    try app.init(bitmap.engine(), .{
        .direction = .column,
        .padding = Edges.all(4),
        .gap = 4,
    }, paint.Color.rgb(9, 8, 7));
    defer app.deinit();
    app.resize(200, 180, 200, 180, 1);
    const label = try app.create(app.rootId(), .{
        .widget = .{ .label = .{ .text = "Before", .style = .{ .font_size = 12 } } },
        .style = .{ .width = .{ .fixed = 120 }, .height = .{ .fixed = 20 } },
    });
    const hidden = try app.create(app.rootId(), .{
        .widget = .{ .panel = .{ .fill = paint.Color.rgb(70, 80, 90) } },
        .style = .{ .width = .{ .fixed = 80 }, .height = .{ .fixed = 20 } },
    });
    var mutate: MutateContext = .{ .app = &app, .label_node = label, .hidden_node = hidden };
    const mutate_button = try app.create(app.rootId(), buttonSpec(
        .{ .width = .{ .fixed = 100 }, .height = .{ .fixed = 30 } },
        .{ .context = &mutate, .callback = mutateCallback },
    ));
    app.layout();
    var pixels: [200 * 180 * 4]u8 = @splat(0);
    try app.render(pixels[0..], 200, 180, 200 * 4);
    const mutate_center = rectCenter(app.nodeRect(mutate_button));
    try testing.expect(app.pointer(.{ .phase = .down, .position = mutate_center, .button = .primary }));
    try testing.expect(app.pointer(.{ .phase = .up, .position = mutate_center, .button = .primary }));
    try testing.expectEqual(@as(usize, 1), mutate.clicks);
    try testing.expect(app.needsLayout());
    try testing.expect(app.needsPaint());
    try testing.expect(app.needsSemantics());
    app.layout();
    try app.render(pixels[0..], 200, 180, 200 * 4);
    try testing.expect(!app.needsPaint());
    try testing.expect(!app.needsSemantics());
    try testing.expect(!app.needsLayout());
    var saw_label = false;
    for (app.semantics()) |entry| {
        try testing.expect(!entry.node.eql(hidden));
        if (entry.node.eql(label)) {
            saw_label = true;
            try testing.expectEqualStrings("Clicked", entry.name);
        }
    }
    try testing.expect(saw_label);

    // A callback that destroys its own button is safe: nothing touches the
    // record after the callback returns.
    var destroy: DestroyContext = .{ .app = &app };
    const doomed = try app.create(app.rootId(), buttonSpec(
        .{ .width = .{ .fixed = 100 }, .height = .{ .fixed = 30 } },
        .{ .context = &destroy, .callback = destroyCallback },
    ));
    app.layout();
    try app.render(pixels[0..], 200, 180, 200 * 4);
    const doomed_center = rectCenter(app.nodeRect(doomed));
    try testing.expect(app.pointer(.{ .phase = .down, .position = doomed_center, .button = .primary }));
    try testing.expect(app.pointer(.{ .phase = .up, .position = doomed_center, .button = .primary }));
    try testing.expect(destroy.destroyed);
    try testing.expect(app.buttonState(doomed) == null);
    try testing.expect(app.nodeRect(doomed).isEmpty());
    app.refreshSemantics();
    for (app.semantics()) |entry| {
        try testing.expect(!entry.node.eql(doomed));
    }
    app.layout();
    try app.render(pixels[0..], 200, 180, 200 * 4);
    try testing.expect(!app.needsPaint());
    try testing.expect(!app.needsSemantics());
}
