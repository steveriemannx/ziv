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
//! stay valid until after `deinit`. Label/button text slices passed to `create`
//! and `setText` are borrowed (never copied) until overwritten, destroyed or
//! `deinit`. Text-input initial text and `setText` bytes are copied into fixed
//! per-record buffers (`max_text_bytes`) and composition previews into
//! `max_composition_bytes`; scroll-list item arrays and strings are borrowed
//! from the caller. Clipboard callbacks are borrowed and their context must
//! outlive `App`; writes receive a slice borrowed for the call, while reads
//! return a slice App copies before returning.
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
//! `resize` stores the viewport and re-measures label/button/input text when
//! the scale changes. `layout` is idempotent: it runs layout, rebuilds
//! committed hit targets, keeps text-input carets and selected list rows
//! visible, and consumes layout requests. `render` is a full-frame, idempotent
//! render: it validates the surface, clears, emits visible widget backgrounds,
//! selection/caret/scroll-list decorations in painter order, rasterizes
//! commands, draws visible text (including composition previews and virtual
//! list rows), and finally consumes paint requests and refreshes/consumes
//! semantics. A failed render leaves pending requests intact.
//!
//! ## Input and callbacks
//!
//! Pointer and keyboard input use committed hit targets plus `input.InputState`.
//! Enabled, effectively visible buttons, checkboxes, switches, text inputs and
//! virtual lists receive pointer input and focus; hidden subtrees are skipped
//! by hit targets, rendering and semantics. Checkboxes/switches toggle on
//! pointer release or keyboard activation; progress bars are non-interactive
//! and expose normalized semantic values. Text inputs support single-line UTF-8 insertion,
//! backspace/delete, arrow/home/end navigation, Shift selection, drag
//! selection, Cmd/Ctrl+A/C/X/V through optional clipboard hooks, Enter action
//! invocation and IME composition preview/commit/cancel. Virtual lists render
//! only visible rows, select rows by click or keyboard, and scroll with the
//! wheel while clamping to content. Callbacks are invoked synchronously after
//! state updates and invalidation; they may call any non-reentrant App mutation
//! (`setText`, `setVisible`, `destroy`, ...) but must not call `render`,
//! `deinit` or another `pointer` / `key` handler on the same App. Mutations are
//! reflected immediately and invalidations remain pending for the next frame.
//! Semantics slices and names are borrowed until the next `refreshSemantics`,
//! `destroy`, text overwrite or `deinit`.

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
/// Maximum copied UTF-8 bytes retained per text-input node.
pub const max_text_bytes = 128;
/// Maximum composition preview bytes retained per text-input node.
pub const max_composition_bytes = 64;

/// Host clipboard hooks used by text-input copy, cut and paste shortcuts.
/// Both callbacks are optional; their context is borrowed and must stay valid
/// for the lifetime of the App. `read` receives caller-provided scratch storage
/// and returns a borrowed slice (valid at least until the next callback) or
/// null when the clipboard is empty/unavailable; App copies it immediately.
pub const Clipboard = struct {
    context: ?*anyopaque = null,
    read: ?*const fn (context: ?*anyopaque, buffer: []u8) ?[]const u8 = null,
    write: ?*const fn (context: ?*anyopaque, text: []const u8) void = null,
};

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
    checked: ?bool = null,
    value: ?f32 = null,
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
    text_buffer: [max_text_bytes]u8 = undefined,
    text_len: usize = 0,
    composition_buffer: [max_composition_bytes]u8 = undefined,
    composition_len: usize = 0,
};

pub const App = struct {
    initialized: bool = false,
    engine: font.Engine = undefined,
    clear_color: paint.Color = paint.Color.black,
    viewport: Viewport = .{},
    root_id: core.NodeId = undefined,
    clipboard: Clipboard = .{},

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
            .label, .button, .text_input, .scroll_list, .checkbox, .@"switch", .progress_bar => widget.measure(self.engine, self.viewport.scale),
            .none, .panel => .{},
        };
    }

    fn remeasureTextWidgets(self: *App) void {
        for (&self.records) |*rec| {
            if (!rec.active) continue;
            switch (rec.widget) {
                .label, .button, .text_input, .scroll_list, .checkbox, .@"switch", .progress_bar => {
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
    ) error{ InvalidNode, SceneFull, LayoutFull, OutOfMemory, Cycle, TextTooLong }!core.NodeId {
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

        var widget = spec.widget;
        var initial_text_len: usize = 0;
        var initial_composition_len: usize = 0;
        if (widget.asTextInput()) |text_input| {
            if (text_input.text.len > max_text_bytes) return error.TextTooLong;
            @memcpy(self.records[record_index].text_buffer[0..text_input.text.len], text_input.text);
            text_input.text = self.records[record_index].text_buffer[0..text_input.text.len];
            initial_text_len = text_input.text.len;
            text_input.cursor = @min(text_input.cursor, text_input.text.len);
            if (text_input.selection_anchor) |anchor| {
                text_input.selection_anchor = @min(anchor, text_input.text.len);
            }
            if (text_input.composition.len > max_composition_bytes) return error.TextTooLong;
            @memcpy(
                self.records[record_index].composition_buffer[0..text_input.composition.len],
                text_input.composition,
            );
            text_input.composition = self.records[record_index].composition_buffer[0..text_input.composition.len];
            initial_composition_len = text_input.composition.len;
        }

        const content_size = switch (widget) {
            .label, .button, .text_input, .scroll_list, .checkbox, .@"switch", .progress_bar => self.measureWidget(widget),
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
            .widget = widget,
            .action = spec.action,
            .content_size = content_size,
            .text_len = initial_text_len,
            .composition_len = initial_composition_len,
        };
        return scene_id;
    }

    pub fn setClipboard(self: *App, clipboard: Clipboard) void {
        self.clipboard = clipboard;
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

    fn textInputPtr(self: *App, index: usize) ?*controls.TextInput {
        if (index >= self.records.len) return null;
        return switch (self.records[index].widget) {
            .text_input => |*text_input| text_input,
            else => null,
        };
    }

    fn textInputConst(self: *const App, index: usize) ?*const controls.TextInput {
        if (index >= self.records.len) return null;
        return switch (self.records[index].widget) {
            .text_input => |*text_input| text_input,
            else => null,
        };
    }

    fn ensureTextInputVisible(self: *App, index: usize) void {
        const rec = &self.records[index];
        const text_input = self.textInputPtr(index) orelse return;
        const rect = self.layout_engine.rect(rec.layout_id);
        text_input.ensureCaretVisible(self.engine, rect, self.viewport.scale);
    }

    fn syncTextInputWidget(self: *App, index: usize, id: core.NodeId) void {
        const rec = &self.records[index];
        const text_input = self.textInputPtr(index) orelse return;
        text_input.text = rec.text_buffer[0..rec.text_len];
        text_input.composition = rec.composition_buffer[0..rec.composition_len];
        text_input.clampState();
        const size = rec.widget.measure(self.engine, self.viewport.scale);
        rec.content_size = size;
        self.layout_engine.setContentSize(rec.layout_id, size);
        self.ensureTextInputVisible(index);
        self.requestLayoutPaintSemantics(id);
    }

    /// Replaces the text at `start..end` with `replacement`, updates the caret
    /// and selection, clears composition, and invalidates layout/paint/semantics.
    fn replaceTextInputRange(
        self: *App,
        index: usize,
        id: core.NodeId,
        start: usize,
        end: usize,
        replacement: []const u8,
    ) bool {
        if (!std.unicode.utf8ValidateSlice(replacement)) return false;
        var scratch: [max_text_bytes]u8 = undefined;
        const rec = &self.records[index];
        const clamped_start = @min(start, rec.text_len);
        const clamped_end = @min(@max(end, clamped_start), rec.text_len);
        const removed = clamped_end - clamped_start;
        const next_len = rec.text_len - removed + replacement.len;
        if (replacement.len > max_text_bytes or next_len > max_text_bytes) return false;
        @memcpy(scratch[0..clamped_start], rec.text_buffer[0..clamped_start]);
        @memcpy(scratch[clamped_start .. clamped_start + replacement.len], replacement);
        const suffix_start = clamped_end;
        const suffix_len = rec.text_len - suffix_start;
        @memcpy(
            scratch[clamped_start + replacement.len .. clamped_start + replacement.len + suffix_len],
            rec.text_buffer[suffix_start .. suffix_start + suffix_len],
        );
        @memcpy(rec.text_buffer[0..next_len], scratch[0..next_len]);
        rec.text_len = next_len;
        rec.composition_len = 0;
        if (self.textInputPtr(index)) |text_input| {
            text_input.cursor = clamped_start + replacement.len;
            text_input.selection_anchor = null;
        }
        self.syncTextInputWidget(index, id);
        return true;
    }

    fn deleteTextInputRange(self: *App, index: usize, id: core.NodeId, start: usize, end: usize) bool {
        if (start >= end) return false;
        return self.replaceTextInputRange(index, id, start, end, "");
    }

    fn clearTextInputComposition(self: *App, index: usize, id: core.NodeId, request: bool) void {
        const rec = &self.records[index];
        if (rec.composition_len == 0) {
            if (self.textInputPtr(index)) |text_input| {
                if (text_input.composition.len == 0) return;
            }
        }
        rec.composition_len = 0;
        if (self.textInputPtr(index)) |text_input| {
            text_input.composition = "";
        }
        if (request) self.requestPaintSemantics(id);
    }

    pub fn setText(self: *App, node: core.NodeId, text_value: []const u8) error{ InvalidNode, TextTooLong }!void {
        const index = self.findRecordIndex(node) orelse return error.InvalidNode;
        const rec = &self.records[index];
        switch (rec.widget) {
            .label, .button, .checkbox, .@"switch" => {
                _ = rec.widget.setText(text_value);
                const size = rec.widget.measure(self.engine, self.viewport.scale);
                rec.content_size = size;
                self.layout_engine.setContentSize(rec.layout_id, size);
                self.requestLayoutPaintSemantics(node);
            },
            .text_input => {
                if (text_value.len > max_text_bytes) return error.TextTooLong;
                @memcpy(rec.text_buffer[0..text_value.len], text_value);
                rec.text_len = text_value.len;
                rec.composition_len = 0;
                if (self.textInputPtr(index)) |text_input| {
                    text_input.cursor = text_value.len;
                    text_input.selection_anchor = null;
                    text_input.scroll_x = 0;
                }
                self.syncTextInputWidget(index, node);
            },
            .none, .panel, .scroll_list, .progress_bar => {},
        }
    }

    /// Returns a copy of the scroll-list state for `node`, or null when the
    /// node is not a scroll list. Item slices borrow the caller's storage.
    pub fn scrollListState(self: *App, node: core.NodeId) ?controls.ScrollList {
        const index = self.findRecordIndex(node) orelse return null;
        const list = self.records[index].widget.asScrollListConst() orelse return null;
        return list.*;
    }

    /// Returns a copy of the text-input state for `node`, or null when the node
    /// is not a text input. The returned slices borrow App storage.
    pub fn textInputState(self: *App, node: core.NodeId) ?controls.TextInput {
        const index = self.findRecordIndex(node) orelse return null;
        const text_input = self.textInputConst(index) orelse return null;
        return text_input.*;
    }

    pub fn textInputText(self: *App, node: core.NodeId) ?[]const u8 {
        const index = self.findRecordIndex(node) orelse return null;
        if (self.textInputConst(index) == null) return null;
        return self.records[index].text_buffer[0..self.records[index].text_len];
    }

    pub fn setEnabled(self: *App, node: core.NodeId, enabled: bool) error{InvalidNode}!void {
        const index = self.findRecordIndex(node) orelse return error.InvalidNode;
        const rec = &self.records[index];
        const changed = switch (rec.widget) {
            .button => |*button| button.setEnabled(enabled),
            .text_input => |*text_input| blk: {
                const did_change = text_input.setEnabled(enabled);
                if (did_change and !enabled) {
                    rec.composition_len = 0;
                    text_input.composition = "";
                }
                break :blk did_change;
            },
            .scroll_list => |*list| list.setEnabled(enabled),
            .checkbox => |*checkbox| checkbox.setEnabled(enabled),
            .@"switch" => |*switch_value| switch_value.setEnabled(enabled),
            else => false,
        };
        if (!changed) return;
        if (!enabled) {
            _ = self.input_state.loseFocus(node);
            _ = self.input_state.loseCapture(node);
        }
        self.requestPaintSemantics(node);
        self.rebuildHitTargets();
    }

    fn clearSubtreeInteractionStates(self: *App, id: core.NodeId) void {
        if (self.findRecordIndex(id)) |index| {
            const rec = &self.records[index];
            var changed = false;
            switch (rec.widget) {
                .button => |*button| {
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
                },
                .text_input => |*text_input| {
                    if (text_input.focused) {
                        text_input.focused = false;
                        changed = true;
                    }
                    if (text_input.selection_anchor != null) {
                        text_input.selection_anchor = null;
                        changed = true;
                    }
                    if (rec.composition_len > 0) {
                        rec.composition_len = 0;
                        text_input.composition = "";
                        changed = true;
                    }
                },
                .scroll_list => |*list| {
                    if (list.focused) {
                        list.focused = false;
                        changed = true;
                    }
                },
                .checkbox => |*checkbox| {
                    if (checkbox.hovered) {
                        checkbox.hovered = false;
                        changed = true;
                    }
                    if (checkbox.pressed) {
                        checkbox.pressed = false;
                        changed = true;
                    }
                    if (checkbox.focused) {
                        checkbox.focused = false;
                        changed = true;
                    }
                },
                .@"switch" => |*switch_value| {
                    if (switch_value.hovered) {
                        switch_value.hovered = false;
                        changed = true;
                    }
                    if (switch_value.pressed) {
                        switch_value.pressed = false;
                        changed = true;
                    }
                    if (switch_value.focused) {
                        switch_value.focused = false;
                        changed = true;
                    }
                },
                else => {},
            }
            if (changed) self.requestPaintSemantics(id);
        }
        var child = self.scene.firstChild(id) catch null;
        while (child) |child_id| : (child = self.scene.nextSibling(child_id) catch null) {
            self.clearSubtreeInteractionStates(child_id);
        }
    }

    pub fn setVisible(self: *App, node: core.NodeId, visible: bool) error{InvalidNode}!void {
        if (self.findRecordIndex(node) == null) return error.InvalidNode;
        const current = self.scene.isVisible(node) catch return error.InvalidNode;
        if (current == visible) return;
        self.scene.setVisible(node, visible) catch return error.InvalidNode;
        if (!visible) {
            self.clearSubtreeInteractionStates(node);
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

    fn widgetInteractive(widget: controls.Widget) bool {
        return switch (widget) {
            .button => |button| button.enabled,
            .text_input => |text_input| text_input.enabled,
            .scroll_list => |list| list.enabled,
            .checkbox => |checkbox| checkbox.enabled,
            .@"switch" => |switch_value| switch_value.enabled,
            else => false,
        };
    }

    fn widgetActivatable(widget: controls.Widget) bool {
        return switch (widget) {
            .button, .checkbox, .@"switch" => true,
            else => false,
        };
    }

    fn widgetHovered(widget: controls.Widget) bool {
        return switch (widget) {
            .button => |button| button.hovered and button.enabled,
            .checkbox => |checkbox| checkbox.hovered and checkbox.enabled,
            .@"switch" => |switch_value| switch_value.hovered and switch_value.enabled,
            else => false,
        };
    }

    fn widgetPressed(widget: controls.Widget) bool {
        return switch (widget) {
            .button => |button| button.pressed and button.enabled,
            .checkbox => |checkbox| checkbox.pressed and checkbox.enabled,
            .@"switch" => |switch_value| switch_value.pressed and switch_value.enabled,
            else => false,
        };
    }

    fn isInputEligible(self: *const App, id: core.NodeId) bool {
        const index = self.findRecordIndex(id) orelse return false;
        if (!self.isEffectivelyVisible(id)) return false;
        return widgetInteractive(self.records[index].widget);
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
            if (widgetInteractive(rec.widget) and self.hit_target_count < max_hit_targets) {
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
                self.semantic_entries[self.semantic_count] = .{
                    .node = id,
                    .role = sem.role,
                    .name = sem.name,
                    .rect = self.layout_engine.rect(rec.layout_id),
                    .enabled = sem.enabled,
                    .focused = sem.focused,
                    .hovered = widgetHovered(rec.widget),
                    .pressed = widgetPressed(rec.widget),
                    .visible = true,
                    .checked = sem.checked,
                    .value = sem.value,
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
        for (0..self.records.len) |index| {
            const rec = &self.records[index];
            if (!rec.active) continue;
            const id = rec.scene_id orelse continue;
            const rect = self.layout_engine.rect(rec.layout_id);
            if (self.textInputPtr(index)) |text_input| {
                const before = text_input.scroll_x;
                text_input.ensureCaretVisible(self.engine, rect, self.viewport.scale);
                if (text_input.scroll_x != before) self.requestPaintSemantics(id);
            } else if (rec.widget.asScrollList()) |list| {
                const before = list.scroll_y;
                list.clampScroll(rect);
                _ = list.ensureSelectedVisible(rect);
                if (list.scroll_y != before) self.requestPaintSemantics(id);
            }
        }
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

    pub fn checkboxState(self: *App, node: core.NodeId) ?controls.Checkbox {
        const index = self.findRecordIndex(node) orelse return null;
        return switch (self.records[index].widget) {
            .checkbox => |checkbox| checkbox,
            else => null,
        };
    }

    pub fn switchState(self: *App, node: core.NodeId) ?controls.Switch {
        const index = self.findRecordIndex(node) orelse return null;
        return switch (self.records[index].widget) {
            .@"switch" => |switch_value| switch_value,
            else => null,
        };
    }

    pub fn progressBarState(self: *App, node: core.NodeId) ?controls.ProgressBar {
        const index = self.findRecordIndex(node) orelse return null;
        return switch (self.records[index].widget) {
            .progress_bar => |progress| progress,
            else => null,
        };
    }

    /// Sets checked state for a checkbox or switch. Returns true when changed.
    pub fn setChecked(self: *App, node: core.NodeId, checked: bool) error{InvalidNode}!bool {
        const index = self.findRecordIndex(node) orelse return error.InvalidNode;
        const changed = switch (self.records[index].widget) {
            .checkbox => |*checkbox| checkbox.setChecked(checked),
            .@"switch" => |*switch_value| switch_value.setChecked(checked),
            else => false,
        };
        if (changed) self.requestPaintSemantics(node);
        return changed;
    }

    /// Sets normalized 0..1 progress value for a progress bar. Returns true
    /// when changed.
    pub fn setProgress(self: *App, node: core.NodeId, value: f32) error{InvalidNode}!bool {
        const index = self.findRecordIndex(node) orelse return error.InvalidNode;
        const changed = switch (self.records[index].widget) {
            .progress_bar => |*progress| progress.setValue(value),
            else => false,
        };
        if (changed) self.requestPaintSemantics(node);
        return changed;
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
            if (widgetInteractive(self.records[index].widget) and count.* < chain.len) {
                chain[count.*] = id;
                count.* += 1;
            }
        }
        var child = self.scene.firstChild(id) catch null;
        while (child) |child_id| : (child = self.scene.nextSibling(child_id) catch null) {
            self.collectFocusables(child_id, chain, count);
        }
    }

    fn setWidgetFocused(self: *App, id: core.NodeId, focused: bool) void {
        const index = self.findRecordIndex(id) orelse return;
        const rec = &self.records[index];
        var changed = false;
        switch (rec.widget) {
            .button => |*button| changed = button.setFocused(focused),
            .text_input => |*text_input| {
                changed = text_input.setFocused(focused);
                if (changed and !focused) {
                    if (rec.composition_len > 0) {
                        rec.composition_len = 0;
                        text_input.composition = "";
                        changed = true;
                    }
                    if (text_input.selection_anchor != null) {
                        text_input.selection_anchor = null;
                        changed = true;
                    }
                }
                if (changed and focused) self.ensureTextInputVisible(index);
            },
            .scroll_list => |*list| {
                changed = list.setFocused(focused);
                if (changed and focused) {
                    const rect = self.layout_engine.rect(rec.layout_id);
                    _ = list.ensureSelectedVisible(rect);
                }
            },
            .checkbox => |*checkbox| changed = checkbox.setFocused(focused),
            .@"switch" => |*switch_value| changed = switch_value.setFocused(focused),
            else => {},
        }
        if (changed) self.requestPaintSemantics(id);
    }

    fn focusNode(self: *App, id: core.NodeId) bool {
        const old = self.input_state.focusedNode();
        if (old) |old_id| {
            if (old_id.eql(id)) return false;
        }
        if (!self.input_state.focus(id, self.validator())) return false;
        if (old) |old_id| self.setWidgetFocused(old_id, false);
        self.setWidgetFocused(id, true);
        return true;
    }

    fn clearFocus(self: *App) bool {
        const old = self.input_state.focusedNode() orelse return false;
        self.input_state.clearFocus();
        self.setWidgetFocused(old, false);
        return true;
    }

    fn updateHover(self: *App, point: geometry.Point) bool {
        const hovered = input.hitTest(self.hitTargets(), point, self.validator());
        var changed = false;
        for (&self.records) |*rec| {
            if (!rec.active) continue;
            const id = rec.scene_id orelse continue;
            const want = if (hovered) |h| h.eql(id) else false;
            const state_changed = switch (rec.widget) {
                .button => |*button| button.setHovered(want),
                .checkbox => |*checkbox| checkbox.setHovered(want),
                .@"switch" => |*switch_value| switch_value.setHovered(want),
                else => false,
            };
            if (state_changed) {
                changed = true;
                self.requestPaintSemantics(id);
            }
        }
        return hovered != null or changed;
    }

    fn caretForPointer(self: *const App, index: usize, position: geometry.Point) usize {
        const text_input = self.textInputConst(index) orelse return 0;
        const content = text_input.contentRect(self.layout_engine.rect(self.records[index].layout_id));
        return text_input.caretFromX(self.engine, position.x - content.x, self.viewport.scale);
    }

    fn updateTextInputCaretFromPointer(
        self: *App,
        index: usize,
        id: core.NodeId,
        position: geometry.Point,
        select_anchor: bool,
    ) bool {
        const text_input = self.textInputPtr(index) orelse return false;
        if (!text_input.enabled) return false;
        const caret = self.caretForPointer(index, position);
        var changed = false;
        if (text_input.cursor != caret) {
            text_input.cursor = caret;
            changed = true;
        }
        if (select_anchor) {
            if (text_input.selection_anchor == null) {
                text_input.selection_anchor = caret;
                changed = true;
            }
        } else if (text_input.selection_anchor != null) {
            text_input.selection_anchor = null;
            changed = true;
        }
        if (changed) {
            self.ensureTextInputVisible(index);
            self.requestPaintSemantics(id);
        }
        return changed;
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
                    const record = &self.records[index];
                    var activation_changed = false;
                    switch (record.widget) {
                        .button => |*button| {
                            if (button.setHovered(true)) activation_changed = true;
                            if (button.setPressed(true)) activation_changed = true;
                        },
                        .checkbox => |*checkbox| {
                            if (checkbox.setHovered(true)) activation_changed = true;
                            if (checkbox.setPressed(true)) activation_changed = true;
                        },
                        .@"switch" => |*switch_value| {
                            if (switch_value.setHovered(true)) activation_changed = true;
                            if (switch_value.setPressed(true)) activation_changed = true;
                        },
                        else => {},
                    }
                    if (activation_changed) self.requestPaintSemantics(target);
                    if (record.widget.asButton() != null or record.widget.asCheckbox() != null or record.widget.asSwitch() != null) {
                        // activation state already updated above
                    } else if (self.textInputPtr(index) != null) {
                        // Clicking places the caret and starts a potential drag
                        // selection anchored at that position.
                        _ = self.updateTextInputCaretFromPointer(index, target, event.position, false);
                        if (self.textInputPtr(index)) |text_input| {
                            const caret = self.caretForPointer(index, event.position);
                            text_input.cursor = caret;
                            text_input.selection_anchor = caret;
                            self.ensureTextInputVisible(index);
                            self.requestPaintSemantics(target);
                        }
                    } else if (self.records[index].widget.asScrollList()) |list| {
                        const rect = self.layout_engine.rect(self.records[index].layout_id);
                        if (list.rowAtPoint(rect, event.position)) |row| {
                            _ = list.setSelected(row);
                            _ = list.ensureSelectedVisible(rect);
                            self.requestPaintSemantics(target);
                        }
                    }
                }
                return true;
            },
            .move => {
                const captured = self.input_state.capturedNode();
                _ = self.input_state.dispatch(
                    self.hitTargets(),
                    self.validator(),
                    .{ .pointer = event },
                );
                if (captured) |target| {
                    if (self.findRecordIndex(target)) |index| {
                        if (self.textInputPtr(index) != null) {
                            _ = self.updateTextInputCaretFromPointer(index, target, event.position, true);
                            return true;
                        }
                    }
                }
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
                        const is_activatable = widgetActivatable(self.records[index].widget);
                        if (is_activatable) {
                            const inside = self.nodeRect(target).contains(event.position) and
                                self.isEffectivelyVisible(target);
                            const pressed = switch (self.records[index].widget) {
                                .button => |button| button.enabled and button.pressed,
                                .checkbox => |checkbox| checkbox.enabled and checkbox.pressed,
                                .@"switch" => |switch_value| switch_value.enabled and switch_value.pressed,
                                else => false,
                            };
                            if (pressed) {
                                if (inside) return self.activate(target);
                                const cleared = switch (self.records[index].widget) {
                                    .button => |*button| button.setPressed(false),
                                    .checkbox => |*checkbox| checkbox.setPressed(false),
                                    .@"switch" => |*switch_value| switch_value.setPressed(false),
                                    else => false,
                                };
                                if (cleared) self.requestPaintSemantics(target);
                                return true;
                            }
                        }
                        if (self.textInputPtr(index) != null) {
                            _ = self.updateTextInputCaretFromPointer(index, target, event.position, true);
                            if (self.textInputPtr(index)) |text_input| {
                                if (text_input.selection_anchor) |anchor| {
                                    if (anchor == text_input.cursor) {
                                        text_input.selection_anchor = null;
                                    }
                                }
                            }
                            self.requestPaintSemantics(target);
                            return true;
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
                        .text_input => |*text_input| {
                            if (text_input.selection_anchor) |anchor| {
                                if (anchor == text_input.cursor) {
                                    text_input.selection_anchor = null;
                                    changed = true;
                                    self.requestPaintSemantics(id);
                                }
                            }
                        },
                        .checkbox => |*checkbox| {
                            var state_changed = false;
                            if (checkbox.pressed) {
                                _ = checkbox.setPressed(false);
                                state_changed = true;
                            }
                            if (checkbox.hovered) {
                                _ = checkbox.setHovered(false);
                                state_changed = true;
                            }
                            if (state_changed) {
                                changed = true;
                                self.requestPaintSemantics(id);
                            }
                        },
                        .@"switch" => |*switch_value| {
                            var state_changed = false;
                            if (switch_value.pressed) {
                                _ = switch_value.setPressed(false);
                                state_changed = true;
                            }
                            if (switch_value.hovered) {
                                _ = switch_value.setHovered(false);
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
        ) orelse return false;
        if (self.findRecordIndex(routed.target)) |index| {
            if (self.records[index].widget.asScrollList()) |list| {
                const rect = self.layout_engine.rect(self.records[index].layout_id);
                if (list.scrollBy(event.delta.y, rect)) {
                    self.requestPaintSemantics(routed.target);
                }
                return true;
            }
        }
        return true;
    }

    fn copySelection(self: *App, node: core.NodeId) bool {
        const index = self.findRecordIndex(node) orelse return false;
        const text_input = self.textInputPtr(index) orelse return false;
        const write = self.clipboard.write orelse return false;
        const sel = text_input.selection();
        if (sel.isEmpty()) return false;
        const rec = &self.records[index];
        const start = @min(sel.start, rec.text_len);
        const end = @min(sel.end, rec.text_len);
        if (start >= end) return false;
        write(self.clipboard.context, rec.text_buffer[start..end]);
        return true;
    }

    fn cutSelection(self: *App, node: core.NodeId) bool {
        const index = self.findRecordIndex(node) orelse return false;
        const text_input = self.textInputPtr(index) orelse return false;
        const sel = text_input.selection();
        if (sel.isEmpty()) return false;
        if (!self.copySelection(node)) return false;
        return self.deleteTextInputRange(index, node, sel.start, sel.end);
    }

    fn pasteClipboard(self: *App, node: core.NodeId) bool {
        const index = self.findRecordIndex(node) orelse return false;
        const read = self.clipboard.read orelse return false;
        var scratch: [max_text_bytes]u8 = undefined;
        const slice = read(self.clipboard.context, scratch[0..]) orelse return false;
        if (slice.len > max_text_bytes) return false;
        var owned: [max_text_bytes]u8 = undefined;
        @memcpy(owned[0..slice.len], slice);
        return self.insertTextInputText(index, node, owned[0..slice.len]);
    }

    fn selectAllText(self: *App, node: core.NodeId) bool {
        const index = self.findRecordIndex(node) orelse return false;
        const text_input = self.textInputPtr(index) orelse return false;
        const length = self.records[index].text_len;
        text_input.cursor = length;
        text_input.selection_anchor = 0;
        self.ensureTextInputVisible(index);
        self.requestPaintSemantics(node);
        return true;
    }

    fn insertTextInputText(self: *App, index: usize, id: core.NodeId, bytes: []const u8) bool {
        if (bytes.len == 0) return false;
        const text_input = self.textInputPtr(index) orelse return false;
        if (!text_input.enabled or !self.isEffectivelyVisible(id)) return false;
        if (std.mem.indexOfAny(u8, bytes, "\r\n") != null) return false;
        const sel = text_input.selection();
        return self.replaceTextInputRange(index, id, sel.start, sel.end, bytes);
    }

    fn moveTextInputCaret(
        self: *App,
        index: usize,
        id: core.NodeId,
        next_cursor: usize,
        extend_selection: bool,
    ) bool {
        const text_input = self.textInputPtr(index) orelse return false;
        const length = self.records[index].text_len;
        const clamped = @min(next_cursor, length);
        var changed = false;
        if (extend_selection) {
            if (text_input.selection_anchor == null) {
                text_input.selection_anchor = text_input.cursor;
                changed = true;
            }
        } else if (text_input.selection_anchor != null) {
            text_input.selection_anchor = null;
            changed = true;
        }
        if (text_input.cursor != clamped) {
            text_input.cursor = clamped;
            changed = true;
        }
        if (changed) {
            self.ensureTextInputVisible(index);
            self.requestPaintSemantics(id);
        }
        return changed or extend_selection;
    }

    fn handleTextInputKey(self: *App, node: core.NodeId, event: input.KeyEvent) bool {
        const index = self.findRecordIndex(node) orelse return false;
        const text_input = self.textInputPtr(index) orelse return false;
        if (event.phase != .down or !text_input.enabled or !self.isEffectivelyVisible(node)) return false;
        const command = event.modifiers.meta or event.modifiers.control;
        const extend_selection = event.modifiers.shift;

        switch (event.key) {
            .character => |codepoint| {
                if (command) {
                    if (codepoint == 'a' or codepoint == 'A') {
                        _ = self.selectAllText(node);
                        return true;
                    }
                    if (codepoint == 'c' or codepoint == 'C') {
                        _ = self.copySelection(node);
                        return true;
                    }
                    if (codepoint == 'x' or codepoint == 'X') {
                        _ = self.cutSelection(node);
                        return true;
                    }
                    if (codepoint == 'v' or codepoint == 'V') {
                        _ = self.pasteClipboard(node);
                        return true;
                    }
                    return false;
                }
                var encoded: [4]u8 = undefined;
                const length = std.unicode.utf8Encode(codepoint, &encoded) catch return false;
                return self.insertTextInputText(index, node, encoded[0..length]);
            },
            .named => |named| switch (named) {
                .tab, .escape => return false,
                .space => {
                    if (command) return false;
                    return self.insertTextInputText(index, node, " ");
                },
                .enter => {
                    if (command) return false;
                    if (self.records[index].action) |action| {
                        action.callback(action.context, node);
                    }
                    return true;
                },
                .left => {
                    const sel = text_input.selection();
                    var next_cursor: usize = text_input.cursor;
                    if (!extend_selection and !sel.isEmpty()) {
                        next_cursor = sel.start;
                    } else {
                        next_cursor = controls.previousUtf8Boundary(
                            self.records[index].text_buffer[0..self.records[index].text_len],
                            text_input.cursor,
                        );
                    }
                    return self.moveTextInputCaret(index, node, next_cursor, extend_selection);
                },
                .right => {
                    const sel = text_input.selection();
                    var next_cursor: usize = text_input.cursor;
                    if (!extend_selection and !sel.isEmpty()) {
                        next_cursor = sel.end;
                    } else {
                        next_cursor = controls.nextUtf8Boundary(
                            self.records[index].text_buffer[0..self.records[index].text_len],
                            text_input.cursor,
                        );
                    }
                    return self.moveTextInputCaret(index, node, next_cursor, extend_selection);
                },
                .home => return self.moveTextInputCaret(index, node, 0, extend_selection),
                .end => {
                    const length = self.records[index].text_len;
                    return self.moveTextInputCaret(index, node, length, extend_selection);
                },
                .backspace => {
                    const sel = text_input.selection();
                    if (!sel.isEmpty()) {
                        return self.deleteTextInputRange(index, node, sel.start, sel.end);
                    }
                    if (text_input.cursor == 0) return true;
                    const source = self.records[index].text_buffer[0..self.records[index].text_len];
                    const start = controls.previousUtf8Boundary(source, text_input.cursor);
                    return self.deleteTextInputRange(index, node, start, text_input.cursor);
                },
                .delete => {
                    const sel = text_input.selection();
                    if (!sel.isEmpty()) {
                        return self.deleteTextInputRange(index, node, sel.start, sel.end);
                    }
                    const length = self.records[index].text_len;
                    if (text_input.cursor >= length) return true;
                    const source = self.records[index].text_buffer[0..length];
                    const end = controls.nextUtf8Boundary(source, text_input.cursor);
                    return self.deleteTextInputRange(index, node, text_input.cursor, end);
                },
                else => return false,
            },
        }
    }

    fn handleScrollListKey(self: *App, node: core.NodeId, event: input.KeyEvent) bool {
        const index = self.findRecordIndex(node) orelse return false;
        const list = self.records[index].widget.asScrollList() orelse return false;
        if (event.phase != .down or !list.enabled or !self.isEffectivelyVisible(node)) return false;
        switch (event.key) {
            .named => |named| switch (named) {
                .tab, .escape => return false,
                .up, .down, .page_up, .page_down, .home, .end => {
                    if (list.items.len == 0) return true;
                    const rect = self.layout_engine.rect(self.records[index].layout_id);
                    const content = list.contentRect(rect);
                    const rows_fit = if (paint.isDrawableRect(content))
                        @max(1, @as(usize, @intFromFloat(@floor(content.height / list.rowHeight()))))
                    else
                        1;
                    const last = list.items.len - 1;
                    const current = list.selected orelse if (named == .up or named == .end) last else 0;
                    const next = switch (named) {
                        .up => if (current > 0) current - 1 else 0,
                        .down => if (current < last) current + 1 else last,
                        .page_up => current -| rows_fit,
                        .page_down => @min(last, current +| rows_fit),
                        .home => 0,
                        .end => last,
                        else => current,
                    };
                    const changed = list.setSelected(next);
                    const scrolled = list.ensureSelectedVisible(rect);
                    if (changed or scrolled) self.requestPaintSemantics(node);
                    return true;
                },
                .enter, .space => {
                    if (self.records[index].action) |action| {
                        action.callback(action.context, node);
                    }
                    return true;
                },
                else => return false,
            },
            .character => return false,
        }
    }

    pub fn key(self: *App, event: input.KeyEvent) bool {
        if (self.input_state.focusedNode()) |focused| {
            if (self.findRecordIndex(focused)) |index| {
                if (self.textInputPtr(index) != null) {
                    if (self.handleTextInputKey(focused, event)) return true;
                } else if (self.records[index].widget.asScrollList() != null) {
                    if (self.handleScrollListKey(focused, event)) return true;
                }
            }
        }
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
                        self.setWidgetFocused(old_id, false);
                    }
                }
                if (next) |next_id| {
                    if (old == null or !next_id.eql(old.?)) {
                        self.setWidgetFocused(next_id, true);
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
        if (self.input_state.focusedNode()) |focused| {
            if (self.findRecordIndex(focused)) |index| {
                if (self.textInputPtr(index) != null) {
                    if (!self.isEffectivelyVisible(focused)) return false;
                    return self.insertTextInputText(index, focused, event.text);
                }
            }
        }
        const routed = self.input_state.dispatch(
            self.hitTargets(),
            self.validator(),
            .{ .text = event },
        );
        return routed != null;
    }

    pub fn composition(self: *App, event: input.CompositionEvent) bool {
        if (self.input_state.focusedNode()) |focused| {
            if (self.findRecordIndex(focused)) |index| {
                if (self.textInputPtr(index) != null) {
                    return self.handleTextInputComposition(index, focused, event);
                }
            }
        }
        const routed = self.input_state.dispatch(
            self.hitTargets(),
            self.validator(),
            .{ .composition = event },
        );
        return routed != null;
    }

    fn handleTextInputComposition(
        self: *App,
        index: usize,
        id: core.NodeId,
        event: input.CompositionEvent,
    ) bool {
        const text_input = self.textInputPtr(index) orelse return false;
        if (!text_input.enabled or !self.isEffectivelyVisible(id)) return false;
        switch (event.phase) {
            .start, .update => {
                if (!std.unicode.utf8ValidateSlice(event.text)) return false;
                if (event.text.len > max_composition_bytes) return false;
                const rec = &self.records[index];
                @memcpy(rec.composition_buffer[0..event.text.len], event.text);
                rec.composition_len = event.text.len;
                text_input.composition = rec.composition_buffer[0..rec.composition_len];
                const size = rec.widget.measure(self.engine, self.viewport.scale);
                rec.content_size = size;
                self.layout_engine.setContentSize(rec.layout_id, size);
                self.ensureTextInputVisible(index);
                self.requestLayoutPaintSemantics(id);
                return true;
            },
            .commit => {
                if (event.text.len > 0) {
                    if (!std.unicode.utf8ValidateSlice(event.text)) {
                        self.clearTextInputComposition(index, id, true);
                        return false;
                    }
                    if (event.text.len > max_text_bytes) return false;
                    const sel = text_input.selection();
                    const changed = self.replaceTextInputRange(index, id, sel.start, sel.end, event.text);
                    if (!changed) self.clearTextInputComposition(index, id, true);
                    return true;
                }
                self.clearTextInputComposition(index, id, true);
                return true;
            },
            .cancel => {
                self.clearTextInputComposition(index, id, true);
                return true;
            },
        }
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
            .checkbox => |*checkbox| {
                _ = checkbox.setPressed(false);
                _ = checkbox.toggle();
            },
            .@"switch" => |*switch_value| {
                _ = switch_value.setPressed(false);
                _ = switch_value.toggle();
            },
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
            const rect = self.layout_engine.rect(rec.layout_id);
            const clip = self.layout_engine.clipRect(rec.layout_id);
            try rec.widget.emitBackground(
                &self.commands,
                rect,
                clip,
                self.viewport.scale,
            );
            try rec.widget.emitDecorations(
                self.engine,
                &self.commands,
                rect,
                clip,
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

const TestClipboard = struct {
    buffer: [max_text_bytes]u8 = undefined,
    len: usize = 0,
    writes: usize = 0,

    fn write(context: ?*anyopaque, text: []const u8) void {
        const self: *TestClipboard = @ptrCast(@alignCast(context.?));
        const n = @min(text.len, self.buffer.len);
        @memcpy(self.buffer[0..n], text[0..n]);
        self.len = n;
        self.writes += 1;
    }

    fn read(context: ?*anyopaque, out: []u8) ?[]const u8 {
        const self: *TestClipboard = @ptrCast(@alignCast(context.?));
        if (self.len == 0) return null;
        const n = @min(self.len, out.len);
        @memcpy(out[0..n], self.buffer[0..n]);
        return out[0..n];
    }

    fn clipboard(self: *TestClipboard) Clipboard {
        return .{ .context = @ptrCast(self), .write = &write, .read = &read };
    }
};

fn textInputSpec(style: layout_mod.Style, text: []const u8, placeholder: []const u8) NodeSpec {
    return .{
        .widget = .{ .text_input = controls.TextInput.init(text, placeholder, .{
            .font_size = 16,
            .height = 36,
            .min_width = 120,
        }) },
        .style = style,
        .content_size = .{},
    };
}

test "text input inserts edits selects and navigates Unicode text" {
    var bitmap = font.BitmapEngine.init();
    var app: App = undefined;
    try app.init(bitmap.engine(), .{
        .direction = .column,
        .padding = Edges.all(5),
        .gap = 5,
    }, paint.Color.rgb(2, 4, 8));
    defer app.deinit();
    app.resize(240, 120, 240, 120, 1);

    const field = try app.create(app.rootId(), textInputSpec(.{ .width = .{ .fixed = 200 } }, "ab", "Name"));
    app.layout();
    try testing.expectEqualStrings("ab", app.textInputText(field).?);
    const tab_down: input.KeyEvent = .{ .phase = .down, .key = .{ .named = .tab } };
    const escape_down: input.KeyEvent = .{ .phase = .down, .key = .{ .named = .escape } };
    try testing.expect(app.key(tab_down));
    try testing.expect(app.focusedNode().?.eql(field));
    try testing.expect(app.textInputState(field).?.focused);
    try testing.expect(app.textInputState(field).?.cursor == 2);

    // Text insertion and UTF-8 cursor movement/deletion.
    try testing.expect(app.text(.{ .text = "中" }));
    try testing.expectEqualStrings("ab中", app.textInputText(field).?);
    try testing.expectEqual(@as(usize, 5), app.textInputState(field).?.cursor);
    const left: input.KeyEvent = .{ .phase = .down, .key = .{ .named = .left } };
    const backspace: input.KeyEvent = .{ .phase = .down, .key = .{ .named = .backspace } };
    const delete: input.KeyEvent = .{ .phase = .down, .key = .{ .named = .delete } };
    try testing.expect(app.key(left));
    try testing.expectEqual(@as(usize, 2), app.textInputState(field).?.cursor);
    const right: input.KeyEvent = .{ .phase = .down, .key = .{ .named = .right } };
    try testing.expect(app.key(right));
    try testing.expectEqual(@as(usize, 5), app.textInputState(field).?.cursor);
    try testing.expect(app.key(left));
    try testing.expect(app.text(.{ .text = "X" }));
    try testing.expectEqualStrings("abX中", app.textInputText(field).?);
    try testing.expect(app.key(backspace));
    try testing.expectEqualStrings("ab中", app.textInputText(field).?);
    try testing.expect(app.key(left));
    try testing.expect(app.key(delete));
    try testing.expectEqualStrings("a中", app.textInputText(field).?);

    // Shift+selection, copy/cut/paste, select all and command shortcuts.
    const shift_left: input.KeyEvent = .{ .phase = .down, .key = .{ .named = .left }, .modifiers = .{ .shift = true } };
    try testing.expect(app.key(shift_left));
    const sel = app.textInputState(field).?.selection();
    try testing.expectEqual(@as(usize, 0), sel.start);
    try testing.expectEqual(@as(usize, 1), sel.end);
    var clipboard_store: TestClipboard = .{};
    app.setClipboard(clipboard_store.clipboard());
    const cmd_c: input.KeyEvent = .{ .phase = .down, .key = .{ .character = 'c' }, .modifiers = .{ .meta = true } };
    const cmd_x: input.KeyEvent = .{ .phase = .down, .key = .{ .character = 'x' }, .modifiers = .{ .meta = true } };
    const cmd_v: input.KeyEvent = .{ .phase = .down, .key = .{ .character = 'v' }, .modifiers = .{ .meta = true } };
    const cmd_a: input.KeyEvent = .{ .phase = .down, .key = .{ .character = 'a' }, .modifiers = .{ .meta = true } };
    try testing.expect(app.key(cmd_c));
    try testing.expectEqualStrings("a", clipboard_store.buffer[0..clipboard_store.len]);
    try testing.expect(app.key(cmd_x));
    try testing.expectEqualStrings("中", app.textInputText(field).?);
    try testing.expect(app.key(cmd_v));
    try testing.expectEqualStrings("a中", app.textInputText(field).?);
    try testing.expect(app.key(cmd_a));
    try testing.expect(app.textInputState(field).?.hasSelection());
    try testing.expect(app.text(.{ .text = "Z" }));
    try testing.expectEqualStrings("Z", app.textInputText(field).?);

    // Multiline text is rejected by a single-line input; capacity errors are
    // reported through the documented error.
    try testing.expect(!app.text(.{ .text = "a\nb" }));
    var long: [max_text_bytes + 1]u8 = @splat('x');
    try testing.expectError(error.TextTooLong, app.setText(field, long[0..]));
    try testing.expect(app.key(escape_down));
    try testing.expect(app.focusedNode() == null);
}

test "text input pointer caret drag selection and composition preview" {
    var bitmap = font.BitmapEngine.init();
    var app: App = undefined;
    try app.init(bitmap.engine(), .{
        .direction = .column,
        .padding = Edges.all(10),
        .gap = 5,
    }, paint.Color.rgb(2, 4, 8));
    defer app.deinit();
    app.resize(240, 120, 240, 120, 1);
    const field = try app.create(app.rootId(), textInputSpec(.{ .width = .{ .fixed = 200 } }, "hello", ""));
    const button = try app.create(app.rootId(), buttonSpec(.{ .width = .{ .fixed = 80 }, .height = .{ .fixed = 24 } }, null));
    app.layout();
    const rect = app.nodeRect(field);
    const content = app.textInputState(field).?.contentRect(rect);
    const mid_y = content.y + content.height / 2;

    // Click near the left edge places the caret near offset zero; drag to the
    // right selects text and release keeps a non-empty selection.
    try testing.expect(app.pointer(.{ .phase = .down, .position = .{ .x = content.x + 1, .y = mid_y }, .button = .primary }));
    try testing.expect(app.focusedNode().?.eql(field));
    try testing.expectEqual(@as(usize, 0), app.textInputState(field).?.cursor);
    try testing.expect(app.pointer(.{ .phase = .move, .position = .{ .x = content.x + 1000, .y = mid_y } }));
    try testing.expect(app.pointer(.{ .phase = .up, .position = .{ .x = content.x + 1000, .y = mid_y }, .button = .primary }));
    const dragged = app.textInputState(field).?.selection();
    try testing.expect(dragged.start == 0 and dragged.end == 5);
    try testing.expect(app.capturedNode() == null);

    // Composition preview updates without committing text, then commit inserts
    // it; cancel clears the preview.
    try testing.expect(app.composition(.{ .phase = .start, .text = "ni" }));
    try testing.expectEqualStrings("hello", app.textInputText(field).?);
    try testing.expectEqualStrings("ni", app.textInputState(field).?.composition);
    try testing.expect(app.composition(.{ .phase = .update, .text = "你" }));
    try testing.expectEqualStrings("你", app.textInputState(field).?.composition);
    try testing.expect(app.composition(.{ .phase = .commit, .text = "" }));
    try testing.expectEqualStrings("hello", app.textInputText(field).?);
    try testing.expect(app.composition(.{ .phase = .start, .text = "wo" }));
    try testing.expect(app.composition(.{ .phase = .cancel }));
    try testing.expectEqualStrings("", app.textInputState(field).?.composition);

    // Select all then commit a real composition replacement.
    const cmd_a: input.KeyEvent = .{ .phase = .down, .key = .{ .character = 'a' }, .modifiers = .{ .meta = true } };
    try testing.expect(app.key(cmd_a));
    try testing.expect(app.composition(.{ .phase = .commit, .text = "你好" }));
    try testing.expectEqualStrings("你好", app.textInputText(field).?);
    try testing.expectEqual(@as(usize, 6), app.textInputState(field).?.cursor);

    // Tab traversal includes text input and buttons; hiding/disabling clears
    // focus and composition and removes the input from hit targets.
    const tab_down: input.KeyEvent = .{ .phase = .down, .key = .{ .named = .tab } };
    try testing.expect(app.key(tab_down));
    try testing.expect(app.focusedNode().?.eql(button));
    try testing.expect(app.key(tab_down));
    try testing.expect(app.focusedNode().?.eql(field));
    try testing.expect(app.composition(.{ .phase = .start, .text = "x" }));
    try app.setEnabled(field, false);
    try testing.expect(app.focusedNode() == null);
    try testing.expect(app.textInputState(field).?.composition.len == 0);
    try app.setEnabled(field, true);
    try testing.expect(app.pointer(.{ .phase = .down, .position = .{ .x = content.x + 10, .y = mid_y }, .button = .primary }));
    try testing.expect(app.focusedNode().?.eql(field));
    try app.setVisible(field, false);
    try testing.expect(app.focusedNode() == null);
    try testing.expect(!app.pointer(.{ .phase = .down, .position = .{ .x = content.x + 10, .y = mid_y }, .button = .primary }));
    try app.setVisible(field, true);
    app.layout();
    var pixels: [240 * 120 * 4]u8 = @splat(0);
    try app.render(pixels[0..], 240, 120, 240 * 4);
    var saw_input = false;
    for (app.semantics()) |entry| {
        if (entry.node.eql(field)) {
            saw_input = true;
            try testing.expect(entry.role == .text_input);
            try testing.expectEqualStrings("你好", entry.name);
        }
    }
    try testing.expect(saw_input);
}

test "scroll list pointer selection keyboard navigation and wheel virtualization" {
    const items = [_][]const u8{
        "zero", "one", "two",   "three", "four",
        "five", "six", "seven", "eight", "nine",
    };
    var bitmap = font.BitmapEngine.init();
    var app: App = undefined;
    try app.init(bitmap.engine(), .{
        .direction = .column,
        .padding = Edges.all(10),
        .gap = 8,
    }, paint.Color.rgb(2, 4, 8));
    defer app.deinit();
    app.resize(220, 140, 220, 140, 1);
    var counter: CountContext = .{ .app = &app };
    const list_node = try app.create(app.rootId(), .{
        .widget = .{ .scroll_list = controls.ScrollList.init(items[0..], .{
            .row_height = 20,
            .padding = Edges.all(2),
        }) },
        .style = .{ .width = .{ .fixed = 180 }, .height = .{ .fixed = 62 } },
        .action = .{ .context = &counter, .callback = countCallback },
    });
    const field = try app.create(app.rootId(), textInputSpec(.{ .width = .{ .fixed = 120 } }, "x", ""));
    app.layout();
    const rect = app.nodeRect(list_node);
    const content = app.scrollListState(list_node).?.contentRect(rect);
    try testing.expectEqual(@as(usize, 3), app.scrollListState(list_node).?.visibleRange(rect).end - app.scrollListState(list_node).?.visibleRange(rect).start);

    // Pointer click selects the row under the pointer and focuses the list.
    try testing.expect(app.pointer(.{ .phase = .down, .position = .{ .x = content.x + 5, .y = content.y + 25 }, .button = .primary }));
    try testing.expect(app.pointer(.{ .phase = .up, .position = .{ .x = content.x + 5, .y = content.y + 25 }, .button = .primary }));
    try testing.expect(app.focusedNode().?.eql(list_node));
    try testing.expectEqual(@as(?usize, 1), app.scrollListState(list_node).?.selected);
    try testing.expect(app.scrollListState(list_node).?.focused);

    // Wheel scroll changes only the visible window; virtualization stays bounded.
    const before = app.scrollListState(list_node).?.scroll_y;
    try testing.expect(app.scroll(.{ .position = .{ .x = content.x + 5, .y = content.y + 5 }, .delta = .{ .x = 0, .y = 30 } }));
    try testing.expect(app.scrollListState(list_node).?.scroll_y > before);
    try testing.expect(app.needsPaint());
    const range = app.scrollListState(list_node).?.visibleRange(rect);
    try testing.expect(range.end - range.start <= 4);

    // Keyboard navigation selects and scrolls the selected row into view;
    // Enter invokes the optional action callback.
    const down_key: input.KeyEvent = .{ .phase = .down, .key = .{ .named = .down } };
    const end_key: input.KeyEvent = .{ .phase = .down, .key = .{ .named = .end } };
    const home_key: input.KeyEvent = .{ .phase = .down, .key = .{ .named = .home } };
    const enter_key: input.KeyEvent = .{ .phase = .down, .key = .{ .named = .enter } };
    try testing.expect(app.key(end_key));
    try testing.expectEqual(@as(?usize, 9), app.scrollListState(list_node).?.selected);
    try testing.expect(app.scrollListState(list_node).?.scroll_y > 0);
    try testing.expect(app.key(home_key));
    try testing.expectEqual(@as(?usize, 0), app.scrollListState(list_node).?.selected);
    try testing.expect(app.key(down_key));
    try testing.expectEqual(@as(?usize, 1), app.scrollListState(list_node).?.selected);
    try testing.expect(app.key(enter_key));
    try testing.expectEqual(@as(usize, 1), counter.clicks);

    // Tab order includes list and text input; disabling removes the list from
    // focus/hit targets and clears focused state.
    const tab_key: input.KeyEvent = .{ .phase = .down, .key = .{ .named = .tab } };
    try testing.expect(app.key(tab_key));
    try testing.expect(app.focusedNode().?.eql(field));
    try testing.expect(app.key(tab_key));
    try testing.expect(app.focusedNode().?.eql(list_node));
    try app.setEnabled(list_node, false);
    try testing.expect(app.focusedNode() == null);
    try testing.expect(!app.scrollListState(list_node).?.focused);
    try testing.expect(!app.pointer(.{ .phase = .down, .position = .{ .x = content.x + 5, .y = content.y + 5 }, .button = .primary }));
    try app.setEnabled(list_node, true);
    app.layout();
    var pixels: [220 * 140 * 4]u8 = @splat(0);
    try app.render(pixels[0..], 220, 140, 220 * 4);
    var saw_list = false;
    for (app.semantics()) |entry| {
        if (entry.node.eql(list_node)) {
            saw_list = true;
            try testing.expect(entry.role == .list);
            try testing.expectEqualStrings("one", entry.name);
        }
    }
    try testing.expect(saw_list);
}

const ToggleContext = struct {
    toggles: usize = 0,
};

fn toggleCallback(context: ?*anyopaque, node: core.NodeId) void {
    _ = node;
    const ctx: *ToggleContext = @ptrCast(@alignCast(context orelse return));
    ctx.toggles += 1;
}

test "checkbox switch and progress bar integrate with pointer keyboard semantics and rendering" {
    var bitmap = font.BitmapEngine.init();
    var app: App = undefined;
    try app.init(bitmap.engine(), .{
        .direction = .row,
        .padding = Edges.all(8),
        .gap = 10,
        .align_items = .center,
    }, paint.Color.rgb(4, 8, 12));
    defer app.deinit();
    app.resize(320, 100, 320, 100, 1);
    var toggle_ctx: ToggleContext = .{};
    const action: Action = .{ .context = &toggle_ctx, .callback = &toggleCallback };
    const checkbox = try app.create(app.rootId(), .{
        .widget = .{ .checkbox = controls.Checkbox.init("Remember", .{ .font_size = 14 }) },
        .action = action,
    });
    const switch_node = try app.create(app.rootId(), .{
        .widget = .{ .@"switch" = controls.Switch.init("Enabled", .{ .font_size = 14 }) },
        .action = action,
    });
    const progress = try app.create(app.rootId(), .{
        .widget = .{ .progress_bar = controls.ProgressBar.init(0.25, .{ .height = 10 }) },
        .style = .{ .width = .{ .fixed = 80 } },
    });
    app.layout();
    try testing.expectEqual(@as(?f32, 0.25), app.progressBarState(progress).?.semantics().value);

    // Checkbox hover, press, release toggles and invokes its callback.
    const checkbox_center = rectCenter(app.nodeRect(checkbox));
    try testing.expect(app.pointer(.{ .phase = .move, .position = checkbox_center }));
    try testing.expect(app.checkboxState(checkbox).?.hovered);
    try testing.expect(app.pointer(.{ .phase = .down, .position = checkbox_center, .button = .primary }));
    try testing.expect(app.checkboxState(checkbox).?.pressed);
    try testing.expect(app.focusedNode().?.eql(checkbox));
    try testing.expect(app.pointer(.{ .phase = .up, .position = checkbox_center, .button = .primary }));
    try testing.expect(app.checkboxState(checkbox).?.checked);
    try testing.expectEqual(@as(usize, 1), toggle_ctx.toggles);

    // Keyboard activation toggles the switch; disabled state clears focus and
    // removes it from hit targets.
    const tab_down: input.KeyEvent = .{ .phase = .down, .key = .{ .named = .tab } };
    const space_down: input.KeyEvent = .{ .phase = .down, .key = .{ .named = .space } };
    try testing.expect(app.key(tab_down));
    try testing.expect(app.focusedNode().?.eql(switch_node));
    try testing.expect(app.switchState(switch_node).?.focused);
    try testing.expect(app.key(space_down));
    try testing.expect(app.switchState(switch_node).?.checked);
    try testing.expectEqual(@as(usize, 2), toggle_ctx.toggles);
    try app.setEnabled(switch_node, false);
    try testing.expect(app.focusedNode() == null);
    try testing.expect(!app.switchState(switch_node).?.focused);
    try testing.expect(!app.pointer(.{ .phase = .down, .position = rectCenter(app.nodeRect(switch_node)), .button = .primary }));
    try app.setEnabled(switch_node, true);

    // Direct setters and progress semantics.
    try testing.expect(try app.setChecked(checkbox, false));
    try testing.expect(!try app.setChecked(checkbox, false));
    try testing.expect(try app.setProgress(progress, 0.75));
    try testing.expect(!try app.setProgress(progress, 0.75));
    try testing.expectError(error.InvalidNode, app.setChecked(.{ .scene = &app.scene, .index = 99, .generation = 1 }, true));

    // Progress bar is non-interactive and absent from hit targets; semantic
    // entries carry checked/value state.
    try testing.expect(!app.pointer(.{ .phase = .down, .position = rectCenter(app.nodeRect(progress)), .button = .primary }));
    app.refreshSemantics();
    var saw_checkbox = false;
    var saw_switch = false;
    var saw_progress = false;
    for (app.semantics()) |entry| {
        if (entry.node.eql(checkbox)) {
            saw_checkbox = true;
            try testing.expect(entry.role == .checkbox);
            try testing.expect(entry.checked == false);
        } else if (entry.node.eql(switch_node)) {
            saw_switch = true;
            try testing.expect(entry.role == .@"switch");
            try testing.expect(entry.checked == true);
        } else if (entry.node.eql(progress)) {
            saw_progress = true;
            try testing.expect(entry.role == .progress_bar);
            try testing.expectEqual(@as(?f32, 0.75), entry.value);
        }
    }
    try testing.expect(saw_checkbox and saw_switch and saw_progress);

    var pixels: [320 * 100 * 4]u8 = @splat(0);
    try app.render(pixels[0..], 320, 100, 320 * 4);
    try testing.expect(!app.needsPaint());
    try testing.expect(!app.needsSemantics());

    // Hiding clears checkbox/switch interaction state.
    try testing.expect(app.pointer(.{ .phase = .down, .position = checkbox_center, .button = .primary }));
    try testing.expect(app.checkboxState(checkbox).?.pressed);
    try app.setVisible(checkbox, false);
    try testing.expect(!app.checkboxState(checkbox).?.pressed);
    try testing.expect(!app.checkboxState(checkbox).?.hovered);
    try testing.expect(!app.checkboxState(checkbox).?.focused);
}
