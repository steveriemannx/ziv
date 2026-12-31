//! Headless retained interactive showcase composed from the Ziv modules.
//!
//! The showcase keeps one fixed-capacity `core.Scene`, one fixed-capacity
//! `layout.Layout`, one `input.InputState`, fixed description-wrap storage and
//! a fixed `paint.CommandList`. It never allocates: every method takes only
//! fixed storage owned by the `Showcase` value.
//!
//! ## Lifetime and moves
//!
//! After the first method call the value is self-referential: `scene_ids` hold
//! pointers to `self.scene`, and the scene/layout slices point into the value.
//! Construct it with `init()` and keep it at the address it is used from; do
//! not copy it after calling any other method. `init()` itself stores no
//! self-pointers, so returning the value by value is safe.
//!
//! ## Coordinates
//!
//! Layout and input work in logical units. Paint commands and software
//! rendering work in physical pixels. `resize` stores the logical viewport,
//! pixel dimensions and device scale; rendering multiplies committed logical
//! rectangles by the stored scale. Bitmap text uses a physical pixel scale
//! derived from the device scale (`max(1, round(base * scale))`, capped to fit
//! its node), so text stays crisp on Retina hosts.
//!
//! ## Frame model
//!
//! The scene and layout trees are built once and retained. `resize` re-runs
//! layout only for the new viewport (the layout module caches clean nodes),
//! rewraps the description and rebuilds interactive hit targets from committed
//! layout rects. `render` rebuilds the fixed command list and draws the frame
//! from retained state; it does not reconstruct scene or layout nodes.
//!
//! Scene invalidation flags are exercised as coalesced bookkeeping:
//! - counter/status/focus/hover changes call `scene.requestPaint` and
//!   `scene.requestSemantics` on affected nodes;
//! - the "at zero" badge uses `scene.setVisible` and is queried through
//!   `scene.isVisible` when painting;
//! - `resize` consumes layout requests after running layout;
//! - `render` consumes paint and semantics requests after building the frame.
//! `render` is idempotent: it always produces a complete frame regardless of
//! which requests were pending, so skipping a frame never loses state.

const std = @import("std");
const core = @import("core.zig");
const geometry = @import("geometry.zig");
const input = @import("input.zig");
const layout = @import("layout.zig");
const paint = @import("paint.zig");
const software = @import("software.zig");
const text_mod = @import("text.zig");
const bitmap_font = @import("bitmap_font.zig");

const Point = geometry.Point;
const Rect = geometry.Rect;
const Edges = geometry.Edges;
const Color = paint.Color;

const default_logical_width: f32 = 720;
const default_logical_height: f32 = 480;
const max_logical_extent: f32 = 100_000;
const max_device_scale: f32 = 64;

const badge_text = "RETAINED";
const label_text = "COUNTER";
const description_text = "Retained scene, fixed layout, headless input and software paint in one small Ziv window.";
const zero_badge_text = "AT ZERO";
const footer_text = "TAB FOCUS  -  SPACE/ENTER ACTIVATE  -  ESC CLEAR";
const button_labels = [button_count][]const u8{ "Increment", "Decrement", "Reset" };

const root_pad: f32 = 24;
const root_gap: f32 = 14;
const header_height: f32 = 72;
const header_pad_x: f32 = 14;
const header_pad_y: f32 = 12;
const header_gap: f32 = 14;
const accent_width: f32 = 6;
const badge_width: f32 = 92;
const badge_pill_height: f32 = 24;
const content_gap: f32 = 16;
const card_pad: f32 = 20;
const card_gap: f32 = 10;
const card_label_height: f32 = 12;
const card_value_height: f32 = 72;
const card_status_height: f32 = 12;
const zero_badge_width: f32 = 84;
const zero_badge_height: f32 = 22;
const controls_gap: f32 = 10;
const button_height: f32 = 54;
const footer_height: f32 = 9;
/// Minimum height that keeps the counter card and all three buttons intact.
const min_content_height: f32 = card_pad * 2 + card_label_height + card_value_height +
    card_status_height + zero_badge_height + card_gap * 3;

const title_base: u32 = 4;
const body_base: u32 = 2;
const small_base: u32 = 1;
const button_base: u32 = 2;
const counter_base: u32 = 7;

const scene_capacity: usize = 24;
const layout_capacity: usize = 24;
const max_commands: usize = 96;
const max_clip_depth: usize = 8;
const max_desc_clusters: usize = 256;
const max_desc_lines: usize = 160;
const max_counter: u32 = 9999;

const NodeIndex = enum(usize) {
    root,
    header,
    accent,
    header_title,
    badge,
    description,
    content,
    counter_card,
    card_label,
    counter_value,
    counter_status,
    zero_badge,
    controls,
    increment,
    decrement,
    reset,
    footer_hint,
};
const node_count: usize = 17;
comptime {
    if (@backingInt(NodeIndex.footer_hint) + 1 != node_count) @compileError("node_count is out of sync with NodeIndex");
}

const Button = enum(usize) {
    increment = 0,
    decrement = 1,
    reset = 2,
};
const button_count: usize = 3;
const button_order = [button_count]Button{ .increment, .decrement, .reset };

const Status = enum {
    ready,
    incremented,
    decremented,
    at_minimum,
    reset_done,
    at_maximum,
    focus_increment,
    focus_decrement,
    focus_reset,
};

fn statusText(status: Status) []const u8 {
    return switch (status) {
        .ready => "Ready",
        .incremented => "Incremented",
        .decremented => "Decremented",
        .at_minimum => "At minimum",
        .reset_done => "Reset",
        .at_maximum => "At maximum",
        .focus_increment => "Focus: Increment",
        .focus_decrement => "Focus: Decrement",
        .focus_reset => "Focus: Reset",
    };
}

fn focusStatus(button: Button) Status {
    return switch (button) {
        .increment => .focus_increment,
        .decrement => .focus_decrement,
        .reset => .focus_reset,
    };
}

const ColorPalette = struct {
    fill: Color,
    hover_fill: Color,
    active_fill: Color,
    border: Color,
    hover_border: Color,
    text: Color,
};

const palette_increment = ColorPalette{
    .fill = Color.rgb(30, 91, 184),
    .hover_fill = Color.rgb(42, 111, 214),
    .active_fill = Color.rgb(59, 130, 246),
    .border = Color.rgb(92, 163, 255),
    .hover_border = Color.rgb(147, 197, 253),
    .text = Color.rgb(255, 255, 255),
};

const palette_decrement = ColorPalette{
    .fill = Color.rgb(28, 47, 74),
    .hover_fill = Color.rgb(38, 64, 95),
    .active_fill = Color.rgb(51, 87, 127),
    .border = Color.rgb(62, 95, 134),
    .hover_border = Color.rgb(100, 140, 186),
    .text = Color.rgb(220, 233, 250),
};

const palette_reset = ColorPalette{
    .fill = Color.rgb(59, 30, 43),
    .hover_fill = Color.rgb(90, 42, 61),
    .active_fill = Color.rgb(122, 53, 80),
    .border = Color.rgb(184, 84, 120),
    .hover_border = Color.rgb(236, 128, 160),
    .text = Color.rgb(255, 228, 236),
};

fn paletteFor(button: Button) ColorPalette {
    return switch (button) {
        .increment => palette_increment,
        .decrement => palette_decrement,
        .reset => palette_reset,
    };
}

const color_background = Color.rgb(11, 18, 32);
const color_header_fill = Color.rgb(20, 35, 59);
const color_header_border = Color.rgb(39, 64, 95);
const color_accent = Color.rgb(56, 189, 248);
const color_badge_fill = Color.rgb(22, 48, 74);
const color_badge_border = Color.rgb(56, 120, 160);
const color_badge_text = Color.rgb(125, 211, 252);
const color_title = Color.rgb(241, 247, 255);
const color_description = Color.rgb(182, 198, 218);
const color_card_fill = Color.rgb(19, 34, 56);
const color_card_border = Color.rgb(41, 64, 94);
const color_label = Color.rgb(125, 211, 252);
const color_counter = Color.rgb(248, 250, 252);
const color_status = Color.rgb(126, 150, 179);
const color_status_focus = Color.rgb(251, 191, 36);
const color_zero_fill = Color.rgb(58, 30, 43);
const color_zero_border = Color.rgb(184, 84, 120);
const color_zero_text = Color.rgb(255, 210, 224);
const color_footer = Color.rgb(92, 114, 143);
const color_focus = Color.rgb(251, 191, 36);

fn parentOf(index: NodeIndex) ?NodeIndex {
    return switch (index) {
        .root => null,
        .header => .root,
        .accent => .header,
        .header_title => .header,
        .badge => .header,
        .description => .root,
        .content => .root,
        .counter_card => .content,
        .card_label => .counter_card,
        .counter_value => .counter_card,
        .counter_status => .counter_card,
        .zero_badge => .counter_card,
        .controls => .content,
        .increment => .controls,
        .decrement => .controls,
        .reset => .controls,
        .footer_hint => .root,
    };
}

fn rootStyle() layout.Style {
    return .{
        .direction = .column,
        .padding = Edges.all(root_pad),
        .gap = root_gap,
    };
}

fn contentStyle(height: f32) layout.Style {
    return .{
        .direction = .row,
        .width = .{ .percent = 100 },
        .height = .{ .fixed = height },
        .gap = content_gap,
    };
}

fn nodeStyle(index: NodeIndex) layout.Style {
    return switch (index) {
        .root => rootStyle(),
        .header => .{
            .direction = .row,
            .width = .{ .percent = 100 },
            .height = .{ .fixed = header_height },
            .padding = .{
                .top = header_pad_y,
                .bottom = header_pad_y,
                .left = header_pad_x,
                .right = header_pad_x,
            },
            .gap = header_gap,
        },
        .accent => .{
            .width = .{ .fixed = accent_width },
            .height = .{ .percent = 100 },
        },
        .header_title => .{
            .width = .{ .flex = 1 },
            .height = .{ .percent = 100 },
        },
        .badge => .{
            .width = .{ .fixed = badge_width },
            .height = .{ .percent = 100 },
        },
        .description => .{
            .width = .{ .percent = 100 },
            .height = .auto,
        },
        // Refined by `applyLayout` once the wrapped description height is known.
        .content => contentStyle(min_content_height),
        .counter_card => .{
            .direction = .column,
            .width = .{ .flex = 1 },
            .height = .{ .percent = 100 },
            .padding = Edges.all(card_pad),
            .gap = card_gap,
        },
        .card_label => .{
            .width = .{ .percent = 100 },
            .height = .{ .fixed = card_label_height },
        },
        .counter_value => .{
            .width = .{ .percent = 100 },
            .height = .{ .fixed = card_value_height },
        },
        .counter_status => .{
            .width = .{ .percent = 100 },
            .height = .{ .fixed = card_status_height },
        },
        .zero_badge => .{
            .width = .{ .fixed = zero_badge_width },
            .height = .{ .fixed = zero_badge_height },
        },
        .controls => .{
            .direction = .column,
            .width = .{ .flex = 1 },
            .height = .{ .percent = 100 },
            .gap = controls_gap,
        },
        .increment, .decrement, .reset => .{
            .width = .{ .percent = 100 },
            .height = .{ .fixed = button_height },
        },
        .footer_hint => .{
            .width = .{ .percent = 100 },
            .height = .{ .fixed = footer_height },
        },
    };
}

fn buttonNodeIndex(button: Button) usize {
    return switch (button) {
        .increment => @backingInt(NodeIndex.increment),
        .decrement => @backingInt(NodeIndex.decrement),
        .reset => @backingInt(NodeIndex.reset),
    };
}

fn sanitizeDimension(value: f32, fallback: f32) f32 {
    if (!std.math.isFinite(value)) return fallback;
    if (value <= 0) return 0;
    return @min(value, max_logical_extent);
}

fn sanitizeScale(value: f32) f32 {
    if (!std.math.isFinite(value) or value <= 0) return 1;
    return @min(value, max_device_scale);
}

/// Physical pixel scale for a bitmap font whose logical base scale is `base`.
/// Non-finite or sub-unit results clamp to 1 so text stays readable.
fn fontPixelScale(base: u32, device_scale: f32) u32 {
    const scaled = @as(f32, @floatFromInt(base)) * device_scale;
    if (!std.math.isFinite(scaled) or scaled <= 1.0) return 1;
    const rounded = @round(scaled);
    if (!(rounded >= 1.0)) return 1;
    if (rounded >= 64.0) return 64;
    return @intFromFloat(rounded);
}

/// Largest physical pixel scale not above the preferred scale whose measured
/// text fits inside the available physical box (never below 1).
fn fitPixelScale(text_value: []const u8, preferred_base: u32, available_width: f32, available_height: f32, device_scale: f32) u32 {
    var px = fontPixelScale(preferred_base, device_scale);
    while (px > 1) : (px -= 1) {
        const measured = bitmap_font.measure(text_value, px);
        if (measured.width <= available_width and measured.height <= available_height) break;
    }
    return px;
}

fn roundToI32(value: f32) i32 {
    if (!std.math.isFinite(value)) return 0;
    const limit: f32 = 1.0e9;
    const clamped = if (value > limit) limit else if (value < -limit) -limit else value;
    return @intFromFloat(@round(clamped));
}

/// Headless retained showcase state. See the module documentation for the
/// lifetime contract: keep the value at a stable address once any method has
/// been called.
pub const Showcase = struct {
    initialized: bool = false,

    // Self-referential retained trees. Nothing here points outside `self`, and
    // `init()` does not take any pointers, so returning `Showcase` by value is
    // safe until the first method call.
    scene_storage: core.Scene.FixedStorage(scene_capacity) = .{},
    scene: core.Scene = .{},
    layout_nodes: [layout_capacity]layout.Node = undefined,
    layout: layout.Layout = .{},
    scene_ids: [node_count]core.NodeId = undefined,
    layout_ids: [node_count]layout.NodeId = undefined,

    /// Interactive hit targets in painter order (increment, decrement, reset).
    targets: [button_count]input.HitTarget = undefined,
    target_count: usize = 0,

    state: input.InputState = .{},
    counter_value: u32 = 0,
    status: Status = .ready,
    hovered: ?Button = null,
    pressed: ?Button = null,
    dirty: bool = true,

    logical_width: f32 = default_logical_width,
    logical_height: f32 = default_logical_height,
    pixel_width: u32 = default_logical_width,
    pixel_height: u32 = default_logical_height,
    scale: f32 = 1,

    desc_line_storage: [max_desc_lines]text_mod.Line = undefined,
    desc_cluster_storage: [max_desc_clusters]text_mod.Cluster = undefined,
    desc_line_count: usize = 0,

    command_storage: [max_commands]paint.Command = undefined,
    clip_scratch: [max_clip_depth]paint.Clip = undefined,

    /// Creates a showcase value with default 720x480 logical viewport, 720x480
    /// pixels and scale 1. No pointers are captured here; retained trees are
    /// built on the first method call at the value's final address.
    pub fn init() Showcase {
        return .{};
    }

    /// Releases retained trees and resets state. Safe to call more than once
    /// and safe before any other method call.
    pub fn deinit(self: *Showcase) void {
        if (self.initialized) {
            self.scene.deinit();
            self.layout.deinit();
            self.initialized = false;
        }
        self.target_count = 0;
        self.state = .{};
        self.counter_value = 0;
        self.status = .ready;
        self.hovered = null;
        self.pressed = null;
        self.dirty = true;
        self.logical_width = default_logical_width;
        self.logical_height = default_logical_height;
        self.pixel_width = default_logical_width;
        self.pixel_height = default_logical_height;
        self.scale = 1;
        self.desc_line_count = 0;
    }

    /// Static zero-terminated window title, safe to hand to C APIs.
    pub fn title() [:0]const u8 {
        return "Ziv - Retained Showcase";
    }

    /// Current counter value for tests and host introspection.
    pub fn counter(self: *const Showcase) u32 {
        return self.counter_value;
    }

    /// Updates the logical viewport, pixel dimensions and device scale.
    ///
    /// Non-finite logical dimensions fall back to the defaults, non-positive
    /// logical dimensions collapse to zero, and non-finite or non-positive
    /// scales fall back to 1. Pixel dimensions are stored for introspection;
    /// rendering uses the stored scale and logical viewport. The retained
    /// layout tree runs only when the viewport actually needs recomputation,
    /// the description is rewrapped to the new width and hit targets are
    /// rebuilt from committed rects.
    pub fn resize(
        self: *Showcase,
        logical_width: f32,
        logical_height: f32,
        pixel_width: u32,
        pixel_height: u32,
        scale: f32,
    ) void {
        self.ensureInitialized();
        self.logical_width = sanitizeDimension(logical_width, default_logical_width);
        self.logical_height = sanitizeDimension(logical_height, default_logical_height);
        self.pixel_width = pixel_width;
        self.pixel_height = pixel_height;
        self.scale = sanitizeScale(scale);
        self.applyLayout();
        self.dirty = true;
    }

    pub fn pointer(self: *Showcase, event: input.PointerEvent) void {
        self.ensureInitialized();
        const validator = input.Validator.fromScene(&self.scene);
        const targets = self.targets[0..self.target_count];
        const routed = self.state.dispatch(targets, validator, .{ .pointer = event });

        switch (event.phase) {
            .down => {
                self.dirty = true;
                if (event.button) |button| {
                    if (button != .primary) return;
                }
                if (routed) |route| {
                    if (self.buttonForNode(route.target)) |button| {
                        // Only press when the pointer is actually inside the
                        // button; a captured second down elsewhere is ignored.
                        if (self.hitButton(event.position, validator)) |hit| {
                            if (hit == button) {
                                self.pressed = button;
                                self.focusButton(button, validator);
                                self.hovered = button;
                                self.status = focusStatus(button);
                                self.markButtonDirty(button);
                                self.markStatusDirty();
                                self.dirty = true;
                            }
                        }
                    }
                }
            },
            .move => {
                self.setHovered(self.hitButton(event.position, validator));
            },
            .up => {
                const pressed = self.pressed;
                self.pressed = null;
                self.dirty = true;
                if (pressed) |button| self.markButtonDirty(button);
                if (routed) |route| {
                    if (self.buttonForNode(route.target)) |button| {
                        const released_inside = if (self.hitButton(event.position, validator)) |hit|
                            hit == button
                        else
                            false;
                        if (pressed != null and pressed.? == button and released_inside) {
                            self.activateButton(button);
                        }
                    }
                }
                self.setHovered(self.hitButton(event.position, validator));
            },
            .cancel => {
                if (self.pressed) |button| self.markButtonDirty(button);
                self.pressed = null;
                self.setHovered(null);
                self.dirty = true;
            },
        }
    }

    /// Routes scroll events through the input state. The showcase has no
    /// scrollable region, so the routed event is intentionally ignored.
    pub fn scroll(self: *Showcase, event: input.ScrollEvent) void {
        self.ensureInitialized();
        const validator = input.Validator.fromScene(&self.scene);
        _ = self.state.dispatch(self.targets[0..self.target_count], validator, .{ .scroll = event });
    }

    pub fn key(self: *Showcase, event: input.KeyEvent) void {
        self.ensureInitialized();
        const validator = input.Validator.fromScene(&self.scene);
        const routed = self.state.dispatch(
            self.targets[0..self.target_count],
            validator,
            .{ .key = event },
        );

        const action = input.actionForKey(event) orelse return;
        switch (action) {
            .focus_next => self.moveFocus(validator, true),
            .focus_previous => self.moveFocus(validator, false),
            .dismiss => self.clearFocus(),
            .activate => {
                const target = if (routed) |route|
                    route.target
                else
                    self.state.focusedActionTarget(validator) orelse return;
                if (self.buttonForNode(target)) |button| {
                    self.activateButton(button);
                }
            },
        }
    }

    /// Routes committed text through the input state. The showcase has no text
    /// field, so the payload is safely ignored.
    pub fn text(self: *Showcase, event: input.TextEvent) void {
        self.ensureInitialized();
        const validator = input.Validator.fromScene(&self.scene);
        _ = self.state.dispatch(self.targets[0..self.target_count], validator, .{ .text = event });
    }

    /// Routes IME composition events through the input state. The payload is
    /// safely ignored; composition never allocates or mutates the counter.
    pub fn composition(self: *Showcase, event: input.CompositionEvent) void {
        self.ensureInitialized();
        const validator = input.Validator.fromScene(&self.scene);
        _ = self.state.dispatch(self.targets[0..self.target_count], validator, .{ .composition = event });
    }

    /// Renders the retained frame into `pixels` (RGBA8888, row-major, top-left
    /// origin, `stride` bytes per row). Uses the stored scale and logical
    /// viewport. Validates the buffer through `software.Surface.init` and
    /// propagates surface, command-list and renderer errors. Zero-sized targets
    /// are valid and leave without error. Allocates nothing.
    pub fn render(
        self: *Showcase,
        pixels: []u8,
        pixel_width: usize,
        pixel_height: usize,
        stride: usize,
    ) !void {
        self.ensureInitialized();
        var surface = try software.Surface.init(pixels, pixel_width, pixel_height, stride);
        if (surface.width == 0 or surface.height == 0) {
            self.consumeRequests();
            return;
        }

        var commands = paint.CommandList.initFixed(self.command_storage[0..]);
        try self.buildChrome(&commands);

        var renderer = software.Renderer.init(surface, self.clip_scratch[0..]);
        try renderer.render(commands.slice());

        self.drawText(&surface);
        self.consumeRequests();
    }

    // ------------------------------------------------------------------
    // Retained initialization

    fn ensureInitialized(self: *Showcase) void {
        if (self.initialized) return;

        self.scene.initFixed(self.scene_storage.slots[0..]) catch unreachable;
        self.layout = layout.Layout.initFixed(self.layout_nodes[0..], rootStyle()) catch unreachable;

        var raw_index: usize = 0;
        while (raw_index < node_count) : (raw_index += 1) {
            const index: NodeIndex = @fromBackingInt(@intCast(raw_index));
            const scene_id = self.scene.create() catch unreachable;
            self.scene_ids[raw_index] = scene_id;
            if (parentOf(index)) |parent| {
                const parent_id = self.scene_ids[@backingInt(parent)];
                self.scene.appendChild(parent_id, scene_id) catch unreachable;
            }

            if (index == .root) {
                self.layout_ids[raw_index] = self.layout.root();
            } else {
                const layout_id = self.layout.createNode(nodeStyle(index), .{}) catch unreachable;
                self.layout_ids[raw_index] = layout_id;
                const parent_layout = self.layout_ids[@backingInt(parentOf(index).?)];
                self.layout.appendChild(parent_layout, layout_id) catch unreachable;
            }
        }

        self.state = .{};
        self.hovered = null;
        self.pressed = null;
        self.status = .ready;
        self.desc_line_count = 0;
        self.scene.setVisible(
            self.scene_ids[@backingInt(NodeIndex.zero_badge)],
            self.counter_value == 0,
        ) catch unreachable;
        self.initialized = true;
        self.dirty = true;
        self.applyLayout();
    }

    fn applyLayout(self: *Showcase) void {
        const viewport = layout.Size{ .width = self.logical_width, .height = self.logical_height };
        const desc_index = @backingInt(NodeIndex.description);
        const content_index = @backingInt(NodeIndex.content);

        var pass: usize = 0;
        while (pass < 2) : (pass += 1) {
            const assumed_width = if (pass == 0)
                @max(0, self.logical_width - 2 * root_pad)
            else
                self.layout.rect(self.layout_ids[desc_index]).width;
            const desc_height = self.layoutDescription(assumed_width);
            // Reserve fixed space for the header, description and hint; the
            // content row fills the remainder and never collapses below the
            // minimum that keeps the card and buttons intact.
            const remaining = self.logical_height - 2 * root_pad - header_height -
                desc_height - footer_height - 3 * root_gap;
            const content_height = @max(min_content_height, remaining);
            self.layout.setContentSize(self.layout_ids[desc_index], .{ .width = 0, .height = desc_height });
            self.layout.setStyle(self.layout_ids[content_index], contentStyle(content_height));
            _ = self.layout.layout(viewport);
            const actual_width = self.layout.rect(self.layout_ids[desc_index]).width;
            if (pass == 1 or @abs(actual_width - assumed_width) <= 0.01) break;
        }

        self.rebuildTargets();
        for (self.scene_ids) |id| {
            _ = self.scene.takeLayoutRequest(id) catch {};
        }
    }

    const DescMetrics = struct {
        advance: f32,
        ascent: f32,
        descent: f32,
        line_height: f32,
        pixel_scale: u32,
    };

    fn descMetrics(self: *const Showcase) DescMetrics {
        const px = fontPixelScale(body_base, self.scale);
        const unit: f32 = @as(f32, @floatFromInt(px)) / self.scale;
        const advance = @as(f32, @floatFromInt(bitmap_font.glyph_width + bitmap_font.glyph_spacing)) * unit;
        const ascent = @as(f32, @floatFromInt(bitmap_font.glyph_height)) * unit;
        const descent = 3.0 * unit;
        return .{
            .advance = advance,
            .ascent = ascent,
            .descent = descent,
            .line_height = ascent + descent,
            .pixel_scale = px,
        };
    }

    fn layoutDescription(self: *Showcase, max_width: f32) f32 {
        const metrics = self.descMetrics();
        var monospace: text_mod.Monospace = .{
            .advance_width = metrics.advance,
            .ascent = metrics.ascent,
            .descent = metrics.descent,
            .line_height = metrics.line_height,
            .tab_columns = 4,
        };
        const limit: f32 = if (std.math.isFinite(max_width) and max_width > 0) max_width else 0;
        const view = text_mod.layout(
            description_text,
            monospace.metrics(),
            .{ .max_width = limit },
            .{
                .clusters = self.desc_cluster_storage[0..],
                .lines = self.desc_line_storage[0..],
            },
        ) catch {
            self.desc_line_count = 0;
            return metrics.line_height;
        };
        self.desc_line_count = view.lines.len;
        return view.height;
    }

    fn rebuildTargets(self: *Showcase) void {
        self.target_count = 0;
        for (button_order) |button| {
            const raw = buttonNodeIndex(button);
            const bounds = self.layout.rect(self.layout_ids[raw]);
            if (bounds.isEmpty()) continue;
            const clip = self.layout.clipRect(self.layout_ids[raw]);
            self.targets[self.target_count] = .{
                .id = self.scene_ids[raw],
                .bounds = bounds,
                .clip = clip,
                .visible = true,
            };
            self.target_count += 1;
        }
    }

    fn consumeRequests(self: *Showcase) void {
        for (self.scene_ids) |id| {
            _ = self.scene.takePaintRequest(id) catch {};
            _ = self.scene.takeSemanticsRequest(id) catch {};
        }
        self.dirty = false;
    }

    // ------------------------------------------------------------------
    // Input helpers

    fn buttonForNode(self: *const Showcase, id: core.NodeId) ?Button {
        for (button_order) |button| {
            if (id.eql(self.scene_ids[buttonNodeIndex(button)])) return button;
        }
        return null;
    }

    fn hitButton(self: *const Showcase, position: Point, validator: input.Validator) ?Button {
        const hit = input.hitTest(self.targets[0..self.target_count], position, validator) orelse return null;
        return self.buttonForNode(hit);
    }

    fn isFocused(self: *const Showcase, button: Button) bool {
        const focused = self.state.focusedNode() orelse return false;
        return focused.eql(self.scene_ids[buttonNodeIndex(button)]);
    }

    fn markButtonDirty(self: *Showcase, button: Button) void {
        const id = self.scene_ids[buttonNodeIndex(button)];
        self.scene.requestPaint(id) catch {};
        self.dirty = true;
    }

    fn markStatusDirty(self: *Showcase) void {
        const id = self.scene_ids[@backingInt(NodeIndex.counter_status)];
        self.scene.requestPaint(id) catch {};
        self.scene.requestSemantics(id) catch {};
        self.dirty = true;
    }

    fn setHovered(self: *Showcase, next: ?Button) void {
        if (self.hovered == next) return;
        if (self.hovered) |previous| self.markButtonDirty(previous);
        self.hovered = next;
        if (next) |button| self.markButtonDirty(button);
        self.dirty = true;
    }

    fn focusButton(self: *Showcase, button: Button, validator: input.Validator) void {
        const previous = self.focusedButton();
        if (previous) |old| {
            if (old == button) return;
            self.markButtonDirty(old);
        }
        const id = self.scene_ids[buttonNodeIndex(button)];
        if (self.state.focus(id, validator)) {
            self.markButtonDirty(button);
        }
    }

    fn focusedButton(self: *const Showcase) ?Button {
        const focused = self.state.focusedNode() orelse return null;
        return self.buttonForNode(focused);
    }

    fn moveFocus(self: *Showcase, validator: input.Validator, forward: bool) void {
        const chain = [button_count]core.NodeId{
            self.scene_ids[@backingInt(NodeIndex.increment)],
            self.scene_ids[@backingInt(NodeIndex.decrement)],
            self.scene_ids[@backingInt(NodeIndex.reset)],
        };
        const previous = self.focusedButton();
        const next_id = if (forward)
            self.state.focusNext(&chain, validator, .wrap)
        else
            self.state.focusPrevious(&chain, validator, .wrap);
        const next = if (next_id) |id| self.buttonForNode(id) else null;
        if (previous == next) return;

        if (previous) |button| self.markButtonDirty(button);
        if (next) |button| {
            self.markButtonDirty(button);
            self.status = focusStatus(button);
        } else {
            self.status = .ready;
        }
        self.markStatusDirty();
        self.dirty = true;
    }

    fn clearFocus(self: *Showcase) void {
        if (self.state.focusedNode() == null) return;
        if (self.focusedButton()) |button| self.markButtonDirty(button);
        self.state.clearFocus();
        self.status = .ready;
        self.markStatusDirty();
        self.dirty = true;
    }

    fn activateButton(self: *Showcase, button: Button) void {
        switch (button) {
            .increment => {
                if (self.counter_value < max_counter) {
                    self.counter_value += 1;
                    self.status = if (self.counter_value == max_counter) .at_maximum else .incremented;
                } else {
                    self.status = .at_maximum;
                }
            },
            .decrement => {
                if (self.counter_value > 0) {
                    self.counter_value -= 1;
                    self.status = if (self.counter_value == 0) .at_minimum else .decremented;
                } else {
                    self.status = .at_minimum;
                }
            },
            .reset => {
                self.counter_value = 0;
                self.status = .reset_done;
            },
        }

        const zero_visible = self.counter_value == 0;
        self.scene.setVisible(
            self.scene_ids[@backingInt(NodeIndex.zero_badge)],
            zero_visible,
        ) catch {};

        const value_id = self.scene_ids[@backingInt(NodeIndex.counter_value)];
        self.scene.requestPaint(value_id) catch {};
        self.scene.requestSemantics(value_id) catch {};
        self.markButtonDirty(button);
        self.markStatusDirty();
        self.dirty = true;
    }

    // ------------------------------------------------------------------
    // Rendering

    fn logicalRect(self: *const Showcase, index: NodeIndex) Rect {
        return self.layout.rect(self.layout_ids[@backingInt(index)]);
    }

    fn logicalContentRect(self: *const Showcase, index: NodeIndex) Rect {
        return self.layout.contentRect(self.layout_ids[@backingInt(index)]);
    }

    fn physicalRect(self: *const Showcase, rect: Rect) Rect {
        const s = self.scale;
        return .{
            .x = rect.x * s,
            .y = rect.y * s,
            .width = rect.width * s,
            .height = rect.height * s,
        };
    }

    fn borderPx(self: *const Showcase, logical_width: f32) f32 {
        return @max(1.0, @round(logical_width * self.scale));
    }

    fn physicalNodeRect(self: *const Showcase, index: NodeIndex) Rect {
        return self.physicalRect(self.logicalRect(index));
    }

    fn badgePillRect(self: *const Showcase) Rect {
        const node = self.logicalRect(.badge);
        const pill_height = @min(badge_pill_height, node.height);
        return self.physicalRect(.{
            .x = node.x,
            .y = node.y + @max(0, (node.height - pill_height) / 2),
            .width = node.width,
            .height = pill_height,
        });
    }

    fn buttonVisible(self: *const Showcase, button: Button) bool {
        return self.scene.isVisible(self.scene_ids[buttonNodeIndex(button)]) catch false;
    }

    fn buildChrome(self: *Showcase, commands: *paint.CommandList) !void {
        try commands.clear(color_background);

        const header = self.physicalNodeRect(.header);
        try commands.fillRect(header, color_header_fill);
        try commands.strokeRect(header, color_header_border, self.borderPx(1));

        try commands.fillRect(self.physicalNodeRect(.accent), color_accent);

        const pill = self.badgePillRect();
        try commands.fillRect(pill, color_badge_fill);
        try commands.strokeRect(pill, color_badge_border, self.borderPx(1));

        const card = self.physicalNodeRect(.counter_card);
        try commands.fillRect(card, color_card_fill);
        try commands.strokeRect(card, color_card_border, self.borderPx(1));

        const zero_visible = self.scene.isVisible(
            self.scene_ids[@backingInt(NodeIndex.zero_badge)],
        ) catch false;
        if (zero_visible) {
            const clip = self.physicalRect(self.logicalContentRect(.counter_card));
            try commands.pushClip(clip);
            const badge = self.physicalNodeRect(.zero_badge);
            try commands.fillRect(badge, color_zero_fill);
            try commands.strokeRect(badge, color_zero_border, self.borderPx(1));
            try commands.popClip();
        }

        for (button_order) |button| {
            if (!self.buttonVisible(button)) continue;
            const raw = buttonNodeIndex(button);
            const rect = self.physicalNodeRect(@fromBackingInt(@intCast(raw)));
            const palette = paletteFor(button);
            const focused = self.isFocused(button);
            const hovered = self.hovered != null and self.hovered.? == button;
            const active = self.pressed != null and self.pressed.? == button and hovered;

            const fill = if (active)
                palette.active_fill
            else if (hovered)
                palette.hover_fill
            else
                palette.fill;
            const border = if (focused)
                color_focus
            else if (hovered or active)
                palette.hover_border
            else
                palette.border;
            const border_width = if (focused) self.borderPx(2) else self.borderPx(1);

            try commands.fillRect(rect, fill);
            try commands.strokeRect(rect, border, border_width);

            if (focused and rect.width > border_width * 2 and rect.height > border_width * 2) {
                const bar_inset = border_width + 2 * self.scale;
                const bar_width = @min(3 * self.scale, @max(0, rect.width - 2 * bar_inset));
                const bar_height = @max(0, rect.height - 2 * bar_inset);
                if (bar_width > 0 and bar_height > 0) {
                    try commands.fillRect(.{
                        .x = rect.x + bar_inset,
                        .y = rect.y + bar_inset,
                        .width = bar_width,
                        .height = bar_height,
                    }, color_focus);
                }
            }
        }
    }

    fn drawText(self: *const Showcase, surface: *software.Surface) void {
        const s = self.scale;

        // Header title and retained badge.
        self.drawTextInRect(
            surface,
            "Ziv",
            self.physicalNodeRect(.header_title),
            title_base,
            color_title,
            .left,
            0,
            0,
        );
        self.drawTextInRect(
            surface,
            badge_text,
            self.badgePillRect(),
            small_base,
            color_badge_text,
            .center,
            4,
            0,
        );

        // Wrapped description lines from `text.layout`.
        const desc_rect = self.physicalNodeRect(.description);
        const desc_metrics = self.descMetrics();
        const px = desc_metrics.pixel_scale;
        const clip = Rect{
            .x = desc_rect.x,
            .y = desc_rect.y,
            .width = desc_rect.width,
            .height = desc_rect.height,
        };
        if (paint.isDrawableRect(clip)) {
            const origin_x = roundToI32(desc_rect.x);
            const origin_y = roundToI32(desc_rect.y);
            const line_step = roundToI32(desc_metrics.line_height * s);
            if (self.desc_line_count == 0) {
                bitmap_font.drawClipped(
                    surface,
                    description_text,
                    origin_x,
                    origin_y,
                    color_description,
                    px,
                    clip,
                );
            } else {
                const count = @min(self.desc_line_count, self.desc_line_storage.len);
                for (self.desc_line_storage[0..count], 0..) |line, line_index| {
                    const bytes = description_text[line.start..line.content_end];
                    if (bytes.len == 0) continue;
                    const y = origin_y + @as(i32, @intCast(line_index)) * line_step;
                    bitmap_font.drawClipped(surface, bytes, origin_x, y, color_description, px, clip);
                }
            }
        }

        // Counter card.
        self.drawTextInRect(
            surface,
            label_text,
            self.physicalNodeRect(.card_label),
            small_base,
            color_label,
            .left,
            0,
            0,
        );

        var number_buffer: [16]u8 = undefined;
        const number_text: []const u8 = std.fmt.bufPrint(
            number_buffer[0..],
            "{d}",
            .{self.counter_value},
        ) catch "0";
        self.drawTextInRect(
            surface,
            number_text,
            self.physicalNodeRect(.counter_value),
            counter_base,
            color_counter,
            .left,
            0,
            0,
        );

        self.drawTextInRect(
            surface,
            statusText(self.status),
            self.physicalNodeRect(.counter_status),
            small_base,
            if (self.state.focusedNode() != null) color_status_focus else color_status,
            .left,
            0,
            0,
        );

        const zero_visible = self.scene.isVisible(
            self.scene_ids[@backingInt(NodeIndex.zero_badge)],
        ) catch false;
        if (zero_visible) {
            self.drawTextInRect(
                surface,
                zero_badge_text,
                self.physicalNodeRect(.zero_badge),
                small_base,
                color_zero_text,
                .center,
                2,
                0,
            );
        }

        // Buttons.
        for (button_order) |button| {
            if (!self.buttonVisible(button)) continue;
            const raw = buttonNodeIndex(button);
            const rect = self.physicalNodeRect(@fromBackingInt(@intCast(raw)));
            const palette = paletteFor(button);
            self.drawTextInRect(
                surface,
                button_labels[@backingInt(button)],
                rect,
                button_base,
                palette.text,
                .center,
                10,
                0,
            );
        }

        // Footer hint.
        self.drawTextInRect(
            surface,
            footer_text,
            self.physicalNodeRect(.footer_hint),
            small_base,
            color_footer,
            .left,
            0,
            0,
        );
    }

    const TextAlign = enum { left, center };

    /// Fits `text_value` inside `rect` (physical pixels) after logical padding
    /// and draws it clipped to the node rectangle. Never overflows the node
    /// horizontally unless even pixel scale 1 is too large for the box.
    fn drawTextInRect(
        self: *const Showcase,
        surface: *software.Surface,
        text_value: []const u8,
        rect: Rect,
        preferred_base: u32,
        color: Color,
        text_align: TextAlign,
        pad_logical_x: f32,
        pad_logical_y: f32,
    ) void {
        if (text_value.len == 0 or !paint.isDrawableRect(rect)) return;
        const pad_x = pad_logical_x * self.scale;
        const pad_y = pad_logical_y * self.scale;
        const available_width = rect.width - 2 * pad_x;
        const available_height = rect.height - 2 * pad_y;
        if (!(available_width > 0) or !(available_height > 0)) return;

        const px = fitPixelScale(text_value, preferred_base, available_width, available_height, self.scale);
        const measured = bitmap_font.measure(text_value, px);
        const text_width = roundToI32(measured.width);
        const text_height = roundToI32(measured.height);

        const inner_x = roundToI32(rect.x + pad_x);
        const inner_y = roundToI32(rect.y + pad_y);
        const inner_width = roundToI32(available_width);
        const inner_height = roundToI32(available_height);

        const x: i32 = switch (text_align) {
            .left => inner_x,
            .center => inner_x + @divTrunc(inner_width - text_width, 2),
        };
        const y: i32 = inner_y + @divTrunc(inner_height - text_height, 2);
        bitmap_font.drawClipped(surface, text_value, x, y, color, px, rect);
    }
};

comptime {
    if (scene_capacity < node_count) @compileError("scene storage is too small");
    if (layout_capacity < node_count) @compileError("layout storage is too small");
    if (button_order.len != button_count) @compileError("button order is out of sync");
}

const testing = std.testing;

fn renderFrame(show: *Showcase, pixels: []u8, width: usize, height: usize) !void {
    try show.render(pixels, width, height, width * software.bytes_per_pixel);
}

fn frameHash(pixels: []const u8) u64 {
    var hash: u64 = 1469598103934665603;
    for (pixels) |byte| {
        hash ^= byte;
        hash *%= 1099511628211;
    }
    return hash;
}

fn countNonBackground(pixels: []const u8) usize {
    var count: usize = 0;
    var offset: usize = 0;
    while (offset + 3 < pixels.len) : (offset += 4) {
        if (pixels[offset] != color_background.r or
            pixels[offset + 1] != color_background.g or
            pixels[offset + 2] != color_background.b or
            pixels[offset + 3] != color_background.a)
        {
            count += 1;
        }
    }
    return count;
}

fn expectPixel(pixels: []const u8, width: usize, x: usize, y: usize, expected: Color) !void {
    const offset = (y * width + x) * software.bytes_per_pixel;
    try testing.expectEqual(expected.r, pixels[offset]);
    try testing.expectEqual(expected.g, pixels[offset + 1]);
    try testing.expectEqual(expected.b, pixels[offset + 2]);
    try testing.expectEqual(expected.a, pixels[offset + 3]);
}

fn buttonCenter(show: *const Showcase, button: Button) Point {
    const rect = show.layout.rect(show.layout_ids[buttonNodeIndex(button)]);
    return .{ .x = rect.x + rect.width / 2, .y = rect.y + rect.height / 2 };
}

fn pointerEvent(show: *Showcase, phase: input.PointerPhase, position: Point) void {
    show.pointer(.{
        .phase = phase,
        .position = position,
        .button = if (phase == .down or phase == .up) .primary else null,
    });
}

fn clickPoint(show: *Showcase, position: Point) void {
    pointerEvent(show, .down, position);
    pointerEvent(show, .up, position);
}

fn keyPress(show: *Showcase, named: input.NamedKey, shift: bool) void {
    show.key(.{
        .phase = .down,
        .key = .{ .named = named },
        .modifiers = .{ .shift = shift },
    });
    show.key(.{
        .phase = .up,
        .key = .{ .named = named },
        .modifiers = .{ .shift = shift },
    });
}

test "initial frame has expected regions and no steady-state allocations" {
    var debug_allocator: std.heap.DebugAllocator(.{ .enable_memory_limit = true }) = .init;
    defer _ = debug_allocator.deinit();
    const gpa = debug_allocator.allocator();

    const pixels = try gpa.alloc(u8, 720 * 480 * 4);
    defer gpa.free(pixels);

    var show = Showcase.init();
    defer show.deinit();

    try testing.expectEqualStrings("Ziv - Retained Showcase", Showcase.title());
    try testing.expectEqual(@as(u32, 0), show.counter());
    try renderFrame(&show, pixels, 720, 480);

    // Background, header band and counter card are painted with opaque colors.
    try testing.expectEqual(@as(u8, 255), pixels[3]);
    try expectPixel(pixels, 720, 1, 1, color_background);
    try expectPixel(pixels, 720, 40, 30, color_header_fill);
    try expectPixel(pixels, 720, 30, 170, color_card_fill);
    try testing.expect(countNonBackground(pixels) > 50_000);

    const baseline = debug_allocator.total_requested_bytes;
    try renderFrame(&show, pixels, 720, 480);
    try testing.expectEqual(baseline, debug_allocator.total_requested_bytes);
}

test "pointer clicks increment, decrement, clamp and reset the counter" {
    const pixels = try testing.allocator.alloc(u8, 720 * 480 * 4);
    defer testing.allocator.free(pixels);

    var show = Showcase.init();
    defer show.deinit();
    show.resize(720, 480, 720, 480, 1);

    try renderFrame(&show, pixels, 720, 480);
    const initial_hash = frameHash(pixels);
    try testing.expectEqual(@as(u32, 0), show.counter());

    const inc = buttonCenter(&show, .increment);
    const dec = buttonCenter(&show, .decrement);
    const reset = buttonCenter(&show, .reset);

    clickPoint(&show, inc);
    try testing.expectEqual(@as(u32, 1), show.counter());
    // Scene visibility follows the counter and paint requests coalesce.
    try testing.expect(!(try show.scene.isVisible(show.scene_ids[@backingInt(NodeIndex.zero_badge)])));
    try testing.expect(try show.scene.takePaintRequest(show.scene_ids[@backingInt(NodeIndex.counter_value)]));
    try testing.expect(show.dirty);

    try renderFrame(&show, pixels, 720, 480);
    try testing.expect(frameHash(pixels) != initial_hash);
    try testing.expect(!show.dirty);
    try testing.expect(!(try show.scene.takePaintRequest(show.scene_ids[@backingInt(NodeIndex.counter_value)])));
    // The painted frame changed in the counter value region, not just metadata.
    try expectPixel(pixels, 720, 40, 170, color_card_fill);

    clickPoint(&show, inc);
    try testing.expectEqual(@as(u32, 2), show.counter());

    clickPoint(&show, dec);
    try testing.expectEqual(@as(u32, 1), show.counter());
    clickPoint(&show, dec);
    try testing.expectEqual(@as(u32, 0), show.counter());
    try testing.expect(try show.scene.isVisible(show.scene_ids[@backingInt(NodeIndex.zero_badge)]));
    clickPoint(&show, dec);
    try testing.expectEqual(@as(u32, 0), show.counter());

    clickPoint(&show, inc);
    clickPoint(&show, inc);
    clickPoint(&show, inc);
    try testing.expectEqual(@as(u32, 3), show.counter());
    clickPoint(&show, reset);
    try testing.expectEqual(@as(u32, 0), show.counter());
}

test "hover, press, pointer capture and cancel follow button bounds" {
    const pixels = try testing.allocator.alloc(u8, 720 * 480 * 4);
    defer testing.allocator.free(pixels);

    var show = Showcase.init();
    defer show.deinit();
    show.resize(720, 480, 720, 480, 1);

    try renderFrame(&show, pixels, 720, 480);
    const idle_hash = frameHash(pixels);

    const inc = buttonCenter(&show, .increment);
    show.pointer(.{ .phase = .move, .position = inc });
    try testing.expect(show.hovered == Button.increment);
    try renderFrame(&show, pixels, 720, 480);
    const hover_hash = frameHash(pixels);
    try testing.expect(hover_hash != idle_hash);

    // Press changes the frame again, and capture keeps the move route on the
    // pressed button while hover clears outside its bounds.
    pointerEvent(&show, .down, inc);
    try testing.expect(show.pressed == Button.increment);
    try testing.expect(show.state.capturedNode().?.eql(show.scene_ids[@backingInt(NodeIndex.increment)]));
    try renderFrame(&show, pixels, 720, 480);
    const active_hash = frameHash(pixels);
    try testing.expect(active_hash != hover_hash);

    show.pointer(.{ .phase = .move, .position = .{ .x = 4, .y = 4 } });
    try testing.expect(show.hovered == null);
    try testing.expect(show.pressed == Button.increment);
    try testing.expect(show.state.capturedNode() != null);

    // Releasing outside cancels activation and releases capture.
    pointerEvent(&show, .up, .{ .x = 4, .y = 4 });
    try testing.expectEqual(@as(u32, 0), show.counter());
    try testing.expect(show.pressed == null);
    try testing.expect(show.state.capturedNode() == null);

    // A full press-drag-release outside leaves the counter unchanged, while a
    // cancel also releases capture without activating.
    pointerEvent(&show, .down, inc);
    show.pointer(.{ .phase = .move, .position = .{ .x = 700, .y = 470 } });
    pointerEvent(&show, .up, .{ .x = 700, .y = 470 });
    try testing.expectEqual(@as(u32, 0), show.counter());

    pointerEvent(&show, .down, inc);
    pointerEvent(&show, .cancel, .{ .x = 700, .y = 470 });
    try testing.expectEqual(@as(u32, 0), show.counter());
    try testing.expect(show.state.capturedNode() == null);
    try testing.expect(show.pressed == null);

    // A click outside every target is ignored.
    clickPoint(&show, .{ .x = 4, .y = 4 });
    try testing.expectEqual(@as(u32, 0), show.counter());
}

test "keyboard focus cycles with Tab and activates with Space or Enter" {
    const pixels = try testing.allocator.alloc(u8, 720 * 480 * 4);
    defer testing.allocator.free(pixels);

    var show = Showcase.init();
    defer show.deinit();
    show.resize(720, 480, 720, 480, 1);
    try renderFrame(&show, pixels, 720, 480);
    const idle_hash = frameHash(pixels);

    keyPress(&show, .tab, false);
    try testing.expect(show.focusedButton() == .increment);
    try testing.expect(show.status == .focus_increment);
    try renderFrame(&show, pixels, 720, 480);
    const focused_hash = frameHash(pixels);
    try testing.expect(focused_hash != idle_hash);

    keyPress(&show, .space, false);
    try testing.expectEqual(@as(u32, 1), show.counter());
    try testing.expect(show.status == .incremented);

    keyPress(&show, .enter, false);
    try testing.expectEqual(@as(u32, 2), show.counter());

    // Key ups never activate.
    show.key(.{ .phase = .up, .key = .{ .named = .space } });
    show.key(.{ .phase = .up, .key = .{ .named = .enter } });
    try testing.expectEqual(@as(u32, 2), show.counter());

    // Focus moves forward through decrement and reset, then wraps.
    keyPress(&show, .tab, false);
    try testing.expect(show.focusedButton() == .decrement);
    try testing.expect(show.status == .focus_decrement);
    keyPress(&show, .enter, false);
    try testing.expectEqual(@as(u32, 1), show.counter());

    keyPress(&show, .tab, false);
    try testing.expect(show.focusedButton() == .reset);
    keyPress(&show, .space, false);
    try testing.expectEqual(@as(u32, 0), show.counter());

    keyPress(&show, .tab, false);
    try testing.expect(show.focusedButton() == .increment);
    keyPress(&show, .tab, true);
    try testing.expect(show.focusedButton() == .reset);

    // Escape clears focus; activation without focus does nothing.
    keyPress(&show, .escape, false);
    try testing.expect(show.state.focusedNode() == null);
    try testing.expect(show.status == .ready);
    keyPress(&show, .space, false);
    keyPress(&show, .enter, false);
    try testing.expectEqual(@as(u32, 0), show.counter());

    // Shift+Tab from no focus starts at the last entry.
    keyPress(&show, .tab, true);
    try testing.expect(show.focusedButton() == .reset);
}

test "counter saturates and text, composition and scroll events are safe" {
    var show = Showcase.init();
    defer show.deinit();
    show.resize(720, 480, 720, 480, 1);

    // Clicking a button focuses it, so Space activates Increment right away.
    clickPoint(&show, buttonCenter(&show, .increment));
    try testing.expect(show.focusedButton() == .increment);
    keyPress(&show, .space, false);
    try testing.expectEqual(@as(u32, 2), show.counter());

    show.text(.{ .text = "ignored text" });
    show.composition(.{ .phase = .start, .text = "a" });
    show.composition(.{ .phase = .update, .text = "ab", .selection_start = 0, .selection_end = 2 });
    show.composition(.{ .phase = .commit, .text = "ab" });
    show.composition(.{ .phase = .cancel });
    show.scroll(.{ .position = buttonCenter(&show, .increment), .delta = .{ .x = 0, .y = -12 } });
    try testing.expectEqual(@as(u32, 2), show.counter());
    try testing.expect(show.focusedButton() == .increment);

    show.counter_value = max_counter - 1;
    keyPress(&show, .space, false);
    try testing.expectEqual(max_counter, show.counter());
    try testing.expect(show.status == .at_maximum);
    keyPress(&show, .space, false);
    try testing.expectEqual(max_counter, show.counter());
    try testing.expect(show.status == .at_maximum);
}

test "resize reflows, scales to device pixels and keeps targets current" {
    const wide_pixels = try testing.allocator.alloc(u8, 1440 * 960 * 4);
    defer testing.allocator.free(wide_pixels);
    const small_pixels = try testing.allocator.alloc(u8, 360 * 300 * 4);
    defer testing.allocator.free(small_pixels);
    const tall_pixels = try testing.allocator.alloc(u8, 720 * 480 * 4);
    defer testing.allocator.free(tall_pixels);

    var show = Showcase.init();
    defer show.deinit();

    // Retina-like scale 2: logical rects map to physical pixels.
    show.resize(720, 480, 1440, 960, 2);
    try renderFrame(&show, wide_pixels, 1440, 960);
    try expectPixel(wide_pixels, 1440, 2, 2, color_background);
    try expectPixel(wide_pixels, 1440, 80, 60, color_header_fill);
    try expectPixel(wide_pixels, 1440, 60, 340, color_card_fill);
    try testing.expect(countNonBackground(wide_pixels) > 200_000);

    // Hit targets use logical coordinates regardless of device scale.
    clickPoint(&show, buttonCenter(&show, .increment));
    try testing.expectEqual(@as(u32, 1), show.counter());

    // Narrow logical viewport still lays out and clicks through to the buttons.
    show.resize(360, 300, 360, 300, 1.5);
    try renderFrame(&show, small_pixels, 360, 300);
    try testing.expect(countNonBackground(small_pixels) > 5_000);
    const inc_narrow = buttonCenter(&show, .increment);
    try testing.expect(inc_narrow.x >= 0 and inc_narrow.x < 360);
    clickPoint(&show, inc_narrow);
    try testing.expectEqual(@as(u32, 2), show.counter());

    // Shrinking and growing the same instance keeps working.
    show.resize(720, 480, 720, 480, 1);
    try renderFrame(&show, tall_pixels, 720, 480);
    try testing.expect(countNonBackground(tall_pixels) > 50_000);
    clickPoint(&show, buttonCenter(&show, .reset));
    try testing.expectEqual(@as(u32, 0), show.counter());
}

test "render clears the entire supplied surface even when it is larger" {
    const pixels = try testing.allocator.alloc(u8, 800 * 600 * 4);
    defer testing.allocator.free(pixels);
    @memset(pixels, 0xAB);

    var show = Showcase.init();
    defer show.deinit();
    show.resize(720, 480, 720, 480, 1);
    try renderFrame(&show, pixels, 800, 600);

    try expectPixel(pixels, 800, 0, 0, color_background);
    try expectPixel(pixels, 800, 799, 599, color_background);
    var offset: usize = 3;
    while (offset < pixels.len) : (offset += 4) {
        try testing.expectEqual(@as(u8, 255), pixels[offset]);
    }
}

test "zero, negative and non-finite sizes and surface errors are handled" {
    var show = Showcase.init();
    defer show.deinit();

    // Zero-size surface renders as a no-op without error.
    var empty: [0]u8 = .{};
    show.resize(0, 0, 0, 0, 1);
    try show.render(empty[0..], 0, 0, 0);
    show.resize(0, 0, 0, 0, 0);
    try show.render(empty[0..], 0, 0, 0);

    // Defensive sanitization of negative and non-finite inputs.
    show.resize(-50, std.math.nan(f32), 10, 10, std.math.inf(f32));
    try testing.expectEqual(@as(f32, 0), show.logical_width);
    try testing.expectEqual(@as(f32, default_logical_height), show.logical_height);
    try testing.expectEqual(@as(f32, 1), show.scale);
    var tiny: [16 * 16 * 4]u8 = undefined;
    try renderFrame(&show, tiny[0..], 16, 16);
    try expectPixel(tiny[0..], 16, 0, 0, color_background);

    // A collapsed viewport still paints a cleared frame.
    show.resize(1, 1, 1, 1, 1);
    var one: [4]u8 = undefined;
    try show.render(one[0..], 1, 1, 4);
    try expectPixel(one[0..], 1, 0, 0, color_background);

    // Surface validation errors propagate through render.
    show.resize(720, 480, 720, 480, 1);
    var buffer: [64 * 64 * 4]u8 = undefined;
    try testing.expectError(error.InvalidStride, show.render(buffer[0..], 16, 16, 16));
    try testing.expectError(error.BufferTooSmall, show.render(buffer[0..63], 4, 4, 16));
    try testing.expectError(error.SizeOverflow, show.render(buffer[0..], std.math.maxInt(usize), 1, 0));
}

test "deinit is idempotent and the value can be reused" {
    const pixels = try testing.allocator.alloc(u8, 720 * 480 * 4);
    defer testing.allocator.free(pixels);

    var show = Showcase.init();
    defer show.deinit();
    show.deinit();
    show.resize(720, 480, 720, 480, 1);
    try renderFrame(&show, pixels, 720, 480);
    clickPoint(&show, buttonCenter(&show, .increment));
    clickPoint(&show, buttonCenter(&show, .increment));
    try testing.expectEqual(@as(u32, 2), show.counter());

    show.deinit();
    show.deinit();
    try testing.expectEqual(@as(u32, 0), show.counter());
    try testing.expectEqual(@as(f32, 720), show.logical_width);

    // Re-initializing on first use after deinit works again.
    try renderFrame(&show, pixels, 720, 480);
    clickPoint(&show, buttonCenter(&show, .increment));
    try testing.expectEqual(@as(u32, 1), show.counter());
}
