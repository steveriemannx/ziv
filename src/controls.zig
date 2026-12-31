//! Headless retained controls: panel, label, button and a `Widget` union.
//!
//! This layer owns no scene, layout, input or platform resources and never
//! allocates. Controls are plain values stored by the caller (for example in
//! `app.App` records or in a fixed array).
//!
//! ## Coordinates and clipping
//!
//! Callers pass rectangles and clips in logical layout units plus a device
//! `scale` (physical pixels per logical unit). Background commands emitted to
//! a `paint.CommandList` are expressed in physical pixels: rectangles are
//! multiplied by `scale` and border widths are at least one physical pixel.
//! `font.Engine` calls receive logical coordinates, the logical clip and the
//! device scale in `font.DrawOptions`, matching the font contract.
//!
//! Every control clips all painting to the assigned logical clip rectangle.
//! Commands are wrapped in balanced `push_clip`/`pop_clip` pairs only when the
//! control actually emits geometry; an empty, degenerate or fully clipped
//! rectangle emits nothing. If the command list is full, an error is returned
//! and the caller should reset the list before reusing it.
//!
//! ## Borrowed data and lifetime
//!
//! `Semantics.name`, `Label.text` and `Button.label` are borrowed UTF-8
//! slices. Controls never copy, allocate or free them: the caller must keep
//! the bytes alive until the value is overwritten, destroyed or no longer
//! used. Callbacks are not invoked by this module.
//!
//! `Widget` is a tagged union copied by value; copying an owning record copies
//! only the borrowed slices and state. No method takes or stores a pointer to
//! `self` in retained state.

const std = @import("std");
const geometry = @import("geometry.zig");
const paint = @import("paint.zig");
const font = @import("font.zig");

pub const Point = geometry.Point;
pub const Size = geometry.Size;
pub const Rect = geometry.Rect;
pub const Edges = geometry.Edges;
pub const Color = paint.Color;

/// Semantic role exposed by a control.
pub const SemanticsRole = enum { generic, panel, label, button };

/// Accessibility/semantic description of one control.
///
/// `name` is borrowed from the control's text; it is valid while the owning
/// widget text remains valid. No allocation is performed.
pub const Semantics = struct {
    role: SemanticsRole = .generic,
    name: []const u8 = "",
    enabled: bool = true,
    focused: bool = false,
};

/// Horizontal alignment of single-line label text inside its content box.
pub const TextAlign = enum { left, center };

fn safeScale(scale: f32) f32 {
    if (!std.math.isFinite(scale) or scale <= 0) return 1;
    return @min(scale, 64);
}

fn sanitizedPadding(edges: Edges) Edges {
    return .{
        .top = nonNegative(edges.top),
        .right = nonNegative(edges.right),
        .bottom = nonNegative(edges.bottom),
        .left = nonNegative(edges.left),
    };
}

fn nonNegative(value: f32) f32 {
    if (!std.math.isFinite(value) or value <= 0) return 0;
    return value;
}

fn finiteNonNegative(value: f32) f32 {
    if (!std.math.isFinite(value) or value <= 0) return 0;
    return value;
}

fn physicalRect(rect: Rect, scale: f32) Rect {
    return .{
        .x = rect.x * scale,
        .y = rect.y * scale,
        .width = rect.width * scale,
        .height = rect.height * scale,
    };
}

/// Converts a logical border width to physical pixels. Positive widths are
/// rounded to the nearest physical pixel and never thinner than one pixel;
/// non-finite or non-positive widths produce no border (zero).
fn physicalBorderWidth(logical_width: f32, scale: f32) f32 {
    if (!std.math.isFinite(logical_width) or logical_width <= 0) return 0;
    const scaled = logical_width * safeScale(scale);
    if (!std.math.isFinite(scaled) or scaled <= 0) return 1;
    return @max(@as(f32, 1), @round(scaled));
}

fn visibleRect(rect: Rect, clip: Rect) ?Rect {
    if (!paint.isDrawableRect(rect) or !paint.isDrawableRect(clip)) return null;
    const overlap = rect.intersection(clip) orelse return null;
    if (!paint.isDrawableRect(overlap)) return null;
    return overlap;
}

fn drawLineInRect(
    engine: font.Engine,
    surface: font.Surface,
    text: []const u8,
    rect: Rect,
    clip: Rect,
    scale: f32,
    font_size: f32,
    color: Color,
    padding: Edges,
    text_align: TextAlign,
) void {
    if (text.len == 0) return;
    const visible = visibleRect(rect, clip) orelse return;
    if (!std.math.isFinite(font_size) or font_size <= 0) return;
    if (color.a == 0) return;

    const content = rect.inset(sanitizedPadding(padding));
    if (!paint.isDrawableRect(content)) return;

    const s = safeScale(scale);
    const metrics = engine.measure(text, font_size, s);
    if (!std.math.isFinite(metrics.width) or !std.math.isFinite(metrics.line_height)) return;
    if (metrics.line_height <= 0) return;

    const x = switch (text_align) {
        .left => content.x,
        .center => content.x + (content.width - metrics.width) / 2,
    };
    const y = content.y + (content.height - metrics.line_height) / 2;
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) return;

    engine.draw(surface, text, x, y, .{
        .size = font_size,
        .scale = s,
        .color = color,
        .clip = visible,
    });
}

/// Filled and optionally bordered rectangle control.
///
/// `fill` and `border` are explicit straight-alpha colors. `border_width` is a
/// logical width; `null` or a non-positive/non-finite value disables the
/// border. Painted border width is at least one physical pixel.
pub const Panel = struct {
    fill: Color = Color.transparent,
    border: Color = Color.transparent,
    border_width: ?f32 = null,

    pub fn init(fill: Color, border: Color, border_width: ?f32) Panel {
        return .{ .fill = fill, .border = border, .border_width = border_width };
    }

    pub fn semantics(self: Panel) Semantics {
        _ = self;
        return .{ .role = .panel, .name = "", .enabled = true, .focused = false };
    }

    /// Emits a clipped physical-pixel fill and/or border. No allocation.
    pub fn emitBackground(
        self: Panel,
        commands: *paint.CommandList,
        rect: Rect,
        clip: Rect,
        scale: f32,
    ) paint.CommandList.AppendError!void {
        if (visibleRect(rect, clip) == null) return;
        const has_fill = self.fill.a != 0;
        const border_logical: f32 = if (self.border_width) |width|
            if (self.border.a != 0 and std.math.isFinite(width) and width > 0) width else 0
        else
            0;
        if (!has_fill and border_logical <= 0) return;

        const s = safeScale(scale);
        const physical = physicalRect(rect, s);
        const physical_clip = physicalRect(clip, s);
        try commands.pushClip(physical_clip);
        errdefer commands.popClip() catch {};
        if (has_fill) try commands.fillRect(physical, self.fill);
        if (border_logical > 0) {
            try commands.strokeRect(physical, self.border, physicalBorderWidth(border_logical, s));
        }
        try commands.popClip();
    }
};

/// Explicit style for a single-line label.
pub const LabelStyle = struct {
    color: Color = Color.white,
    /// Logical font size. Non-finite or non-positive sizes measure and draw
    /// nothing.
    font_size: f32 = 14,
    /// Optional background fill behind the label rectangle.
    fill: ?Color = null,
    /// Logical padding used for content sizing, fill inset text alignment and
    /// background geometry.
    padding: Edges = .{},
    text_align: TextAlign = .left,
};

/// Borrowed single-line text label with optional background fill.
pub const Label = struct {
    text: []const u8 = "",
    style: LabelStyle = .{},

    pub fn init(text: []const u8, style: LabelStyle) Label {
        return .{ .text = text, .style = style };
    }

    /// Replaces the borrowed text. The previous slice is not freed.
    pub fn setText(self: *Label, text: []const u8) void {
        self.text = text;
    }

    pub fn setStyle(self: *Label, style: LabelStyle) void {
        self.style = style;
    }

    pub fn semantics(self: Label) Semantics {
        return .{
            .role = .label,
            .name = self.text,
            .enabled = true,
            .focused = false,
        };
    }

    /// Logical content size: text metrics at the current scale plus padding.
    pub fn measure(self: Label, engine: font.Engine, scale: f32) Size {
        const padding = sanitizedPadding(self.style.padding);
        const metrics = engine.measure(self.text, self.style.font_size, safeScale(scale));
        return .{
            .width = finiteNonNegative(metrics.width) + padding.horizontal(),
            .height = finiteNonNegative(metrics.line_height) + padding.vertical(),
        };
    }

    /// Emits the optional clipped background fill in physical pixels.
    pub fn emitBackground(
        self: Label,
        commands: *paint.CommandList,
        rect: Rect,
        clip: Rect,
        scale: f32,
    ) paint.CommandList.AppendError!void {
        const fill = self.style.fill orelse return;
        if (fill.a == 0) return;
        if (visibleRect(rect, clip) == null) return;
        const s = safeScale(scale);
        try commands.pushClip(physicalRect(clip, s));
        errdefer commands.popClip() catch {};
        try commands.fillRect(physicalRect(rect, s), fill);
        try commands.popClip();
    }

    /// Draws the label text into `surface`, clipped to `clip` and positioned
    /// inside the padded content box. Vertically centered; horizontally aligned
    /// per `style.text_align`.
    pub fn drawText(
        self: Label,
        engine: font.Engine,
        surface: font.Surface,
        rect: Rect,
        clip: Rect,
        scale: f32,
    ) void {
        drawLineInRect(
            engine,
            surface,
            self.text,
            rect,
            clip,
            scale,
            self.style.font_size,
            self.style.color,
            self.style.padding,
            self.style.text_align,
        );
    }
};

/// Explicit style for a button. All colors are straight alpha and fully
/// caller-selected; there is no global theme or platform lookup.
pub const ButtonStyle = struct {
    fill: Color = Color.rgb(30, 91, 184),
    hover_fill: Color = Color.rgb(42, 111, 214),
    active_fill: Color = Color.rgb(59, 130, 246),
    disabled_fill: Color = Color.rgb(35, 43, 56),
    border: Color = Color.rgb(92, 163, 255),
    hover_border: Color = Color.rgb(147, 197, 253),
    focus_border: Color = Color.rgb(251, 191, 36),
    disabled_border: Color = Color.rgb(62, 76, 98),
    text: Color = Color.white,
    disabled_text: Color = Color.rgb(130, 143, 163),
    /// Logical normal border width.
    border_width: f32 = 1,
    /// Logical focused border width (at least one physical pixel).
    focus_width: f32 = 2,
    padding: Edges = .{ .top = 8, .right = 12, .bottom = 8, .left = 12 },
    /// Preferred logical height. Non-finite or non-positive values fall back
    /// to the text line height plus vertical padding.
    height: f32 = 44,
    /// Logical font size.
    font_size: f32 = 16,
};

/// Retained button state and painting.
///
/// State fields (`enabled`, `hovered`, `pressed`, `focused`) may be updated
/// through the setters below. The visual active fill is used when the button
/// is enabled, pressed and hovered; the focused border is used whenever the
/// enabled button is focused. `label` is borrowed.
pub const Button = struct {
    label: []const u8 = "",
    style: ButtonStyle = .{},
    enabled: bool = true,
    hovered: bool = false,
    pressed: bool = false,
    focused: bool = false,

    pub fn init(label: []const u8, style: ButtonStyle) Button {
        return .{ .label = label, .style = style };
    }

    /// Replaces the borrowed label. The previous slice is not freed.
    pub fn setLabel(self: *Button, label: []const u8) void {
        self.label = label;
    }

    pub fn setStyle(self: *Button, style: ButtonStyle) void {
        self.style = style;
    }

    /// Updates enabled state. Disabling clears hover, press and focus state.
    /// Returns true when the state changed.
    pub fn setEnabled(self: *Button, enabled: bool) bool {
        if (self.enabled == enabled) return false;
        self.enabled = enabled;
        if (!enabled) {
            self.hovered = false;
            self.pressed = false;
            self.focused = false;
        }
        return true;
    }

    pub fn setHovered(self: *Button, hovered: bool) bool {
        const next = hovered and self.enabled;
        if (self.hovered == next) return false;
        self.hovered = next;
        return true;
    }

    pub fn setPressed(self: *Button, pressed: bool) bool {
        const next = pressed and self.enabled;
        if (self.pressed == next) return false;
        self.pressed = next;
        return true;
    }

    pub fn setFocused(self: *Button, focused: bool) bool {
        const next = focused and self.enabled;
        if (self.focused == next) return false;
        self.focused = next;
        return true;
    }

    /// Convenience aliases for callers that describe state updates.
    pub fn updateHover(self: *Button, hovered: bool) bool {
        return self.setHovered(hovered);
    }

    pub fn updatePress(self: *Button, pressed: bool) bool {
        return self.setPressed(pressed);
    }

    pub fn updateFocus(self: *Button, focused: bool) bool {
        return self.setFocused(focused);
    }

    pub fn semantics(self: Button) Semantics {
        return .{
            .role = .button,
            .name = self.label,
            .enabled = self.enabled,
            .focused = self.focused and self.enabled,
        };
    }

    /// Logical content size: text width plus padding, with the configured
    /// height. The width is measured through the borrowed engine at `scale`.
    pub fn measure(self: Button, engine: font.Engine, scale: f32) Size {
        const padding = sanitizedPadding(self.style.padding);
        const metrics = engine.measure(self.label, self.style.font_size, safeScale(scale));
        const width = finiteNonNegative(metrics.width) + padding.horizontal();
        const height = if (std.math.isFinite(self.style.height) and self.style.height > 0)
            self.style.height
        else
            finiteNonNegative(metrics.line_height) + padding.vertical();
        return .{ .width = width, .height = height };
    }

    /// Emits clipped fill, border and focus border in physical pixels.
    pub fn emitBackground(
        self: Button,
        commands: *paint.CommandList,
        rect: Rect,
        clip: Rect,
        scale: f32,
    ) paint.CommandList.AppendError!void {
        if (visibleRect(rect, clip) == null) return;
        const style = self.style;
        const fill = if (!self.enabled)
            style.disabled_fill
        else if (self.pressed and self.hovered)
            style.active_fill
        else if (self.hovered)
            style.hover_fill
        else
            style.fill;
        const focus_active = self.enabled and self.focused;
        const border = if (!self.enabled)
            style.disabled_border
        else if (focus_active)
            style.focus_border
        else if (self.hovered)
            style.hover_border
        else
            style.border;
        const border_logical = if (focus_active) style.focus_width else style.border_width;
        const border_visible = border.a != 0 and std.math.isFinite(border_logical) and border_logical > 0;
        const fill_visible = fill.a != 0;
        if (!fill_visible and !border_visible) return;

        const s = safeScale(scale);
        const physical = physicalRect(rect, s);
        try commands.pushClip(physicalRect(clip, s));
        errdefer commands.popClip() catch {};
        if (fill_visible) try commands.fillRect(physical, fill);
        if (border_visible) {
            try commands.strokeRect(physical, border, physicalBorderWidth(border_logical, s));
        }
        try commands.popClip();
    }

    /// Draws the borrowed label centered in the padded button rectangle.
    pub fn drawText(
        self: Button,
        engine: font.Engine,
        surface: font.Surface,
        rect: Rect,
        clip: Rect,
        scale: f32,
    ) void {
        const color = if (self.enabled) self.style.text else self.style.disabled_text;
        drawLineInRect(
            engine,
            surface,
            self.label,
            rect,
            clip,
            scale,
            self.style.font_size,
            color,
            self.style.padding,
            .center,
        );
    }
};

/// Tagged union of built-in controls. `.none` is a layout-only node. All
/// payloads are plain values with borrowed text slices.
pub const Widget = union(enum) {
    none,
    panel: Panel,
    label: Label,
    button: Button,

    /// Semantic description derived from retained control state.
    pub fn semantics(self: Widget) Semantics {
        return switch (self) {
            .none => .{ .role = .generic, .name = "", .enabled = true, .focused = false },
            .panel => |panel| panel.semantics(),
            .label => |label| label.semantics(),
            .button => |button| button.semantics(),
        };
    }

    /// Intrinsic content size for label/button widgets. `.none` and `.panel`
    /// have no intrinsic size and report zero; callers supply explicit content
    /// sizes for those nodes when needed.
    pub fn measure(self: Widget, engine: font.Engine, scale: f32) Size {
        return switch (self) {
            .none, .panel => .{},
            .label => |label| label.measure(engine, scale),
            .button => |button| button.measure(engine, scale),
        };
    }

    /// Emits clipped physical-pixel background commands for the widget.
    pub fn emitBackground(
        self: Widget,
        commands: *paint.CommandList,
        rect: Rect,
        clip: Rect,
        scale: f32,
    ) paint.CommandList.AppendError!void {
        return switch (self) {
            .none => {},
            .panel => |panel| panel.emitBackground(commands, rect, clip, scale),
            .label => |label| label.emitBackground(commands, rect, clip, scale),
            .button => |button| button.emitBackground(commands, rect, clip, scale),
        };
    }

    /// Draws text for label/button widgets in logical coordinates.
    pub fn drawText(
        self: Widget,
        engine: font.Engine,
        surface: font.Surface,
        rect: Rect,
        clip: Rect,
        scale: f32,
    ) void {
        switch (self) {
            .none, .panel => {},
            .label => |label| label.drawText(engine, surface, rect, clip, scale),
            .button => |button| button.drawText(engine, surface, rect, clip, scale),
        }
    }

    /// Updates borrowed text on labels/buttons. Returns true when the widget
    /// carries text; `.none` and `.panel` are unchanged.
    pub fn setText(self: *Widget, new_text: []const u8) bool {
        return switch (self.*) {
            .label => |*label| {
                label.setText(new_text);
                return true;
            },
            .button => |*button| {
                button.setLabel(new_text);
                return true;
            },
            .none, .panel => false,
        };
    }

    /// Updates enabled state on a button. Returns true when the state changed.
    pub fn setEnabled(self: *Widget, enabled: bool) bool {
        return switch (self.*) {
            .button => |*button| button.setEnabled(enabled),
            else => false,
        };
    }

    pub fn text(self: *const Widget) []const u8 {
        return switch (self.*) {
            .label => |label| label.text,
            .button => |button| button.label,
            .none, .panel => "",
        };
    }

    pub fn asButton(self: *Widget) ?*Button {
        return switch (self.*) {
            .button => |*button| button,
            else => null,
        };
    }

    pub fn asButtonConst(self: *const Widget) ?*const Button {
        return switch (self.*) {
            .button => |*button| button,
            else => null,
        };
    }
};

const testing = std.testing;
const software = @import("software.zig");

test "label measure uses font engine metrics and padding at scale" {
    var bitmap = font.BitmapEngine.init();
    const engine = bitmap.engine();
    const label: Label = .{
        .text = "Hello",
        .style = .{ .font_size = 14, .padding = Edges.all(2) },
    };
    const metrics = engine.measure("Hello", 14, 1);
    const measured = label.measure(engine, 1);
    try testing.expect(measured.width > 4);
    try testing.expectApproxEqAbs(metrics.width + 4, measured.width, 0.001);
    try testing.expectApproxEqAbs(metrics.line_height + 4, measured.height, 0.001);
    // Empty label still reserves padding only.
    const empty: Label = .{ .style = .{ .padding = Edges.all(3) } };
    const empty_size = empty.measure(engine, 2);
    try testing.expectApproxEqAbs(6, empty_size.width, 0.001);
}

test "panel emits physical clipped fill and border with one pixel minimum" {
    var storage: [8]paint.Command = undefined;
    var commands = paint.CommandList.initFixed(storage[0..]);
    const panel: Panel = .{
        .fill = Color.rgb(10, 20, 30),
        .border = Color.rgb(200, 100, 50),
        .border_width = 1,
    };
    try panel.emitBackground(
        &commands,
        .{ .x = 2, .y = 3, .width = 10, .height = 6 },
        .{ .x = 0, .y = 0, .width = 20, .height = 20 },
        2,
    );
    const queued = commands.slice();
    try testing.expectEqual(@as(usize, 4), queued.len);
    try testing.expectEqual(std.meta.activeTag(queued[0]), .push_clip);
    try testing.expect(queued[0].push_clip.eql(.{ .x = 0, .y = 0, .width = 40, .height = 40 }));
    try testing.expectEqual(std.meta.activeTag(queued[1]), .fill_rect);
    try testing.expect(queued[1].fill_rect.rect.eql(.{ .x = 4, .y = 6, .width = 20, .height = 12 }));
    try testing.expectEqual(std.meta.activeTag(queued[2]), .stroke_rect);
    try testing.expectEqual(@as(f32, 2), queued[2].stroke_rect.width);
    try testing.expectEqual(std.meta.activeTag(queued[3]), .pop_clip);

    // Fractional border still paints at least one physical pixel.
    commands.reset();
    try panel.emitBackground(
        &commands,
        .{ .x = 0, .y = 0, .width = 10, .height = 10 },
        .{ .x = 0, .y = 0, .width = 10, .height = 10 },
        0.5,
    );
    try testing.expectEqual(@as(f32, 1), commands.slice()[2].stroke_rect.width);

    // Fully clipped or transparent panels emit nothing.
    commands.reset();
    try panel.emitBackground(
        &commands,
        .{ .x = 0, .y = 0, .width = 10, .height = 10 },
        .{ .x = 50, .y = 50, .width = 10, .height = 10 },
        1,
    );
    try testing.expectEqual(@as(usize, 0), commands.slice().len);
    const transparent: Panel = .{};
    try transparent.emitBackground(
        &commands,
        .{ .x = 0, .y = 0, .width = 10, .height = 10 },
        .{ .x = 0, .y = 0, .width = 10, .height = 10 },
        1,
    );
    try testing.expectEqual(@as(usize, 0), commands.slice().len);
}

test "button state transitions and semantics follow enabled hover press focus" {
    var button: Button = .{ .label = "Increment" };
    try testing.expect(button.semantics().enabled);
    try testing.expect(button.setHovered(true));
    try testing.expect(!button.setHovered(true));
    try testing.expect(button.setPressed(true));
    try testing.expect(button.setFocused(true));
    try testing.expect(button.semantics().focused);
    try testing.expect(button.setEnabled(false));
    try testing.expect(!button.hovered and !button.pressed and !button.focused);
    try testing.expect(!button.semantics().enabled);
    try testing.expect(!button.setHovered(true));
    try testing.expect(!button.setEnabled(false));
    try testing.expect(button.setEnabled(true));
    try testing.expect(button.setHovered(true));
    try testing.expect(button.updatePress(true));
    try testing.expect(button.updateFocus(true));
    try testing.expect(button.hovered and button.pressed and button.focused);
}

test "button paints distinct state colors and honors scale" {
    var storage: [16]paint.Command = undefined;
    var commands = paint.CommandList.initFixed(storage[0..]);
    const style: ButtonStyle = .{
        .fill = Color.rgb(1, 1, 1),
        .hover_fill = Color.rgb(2, 2, 2),
        .active_fill = Color.rgb(3, 3, 3),
        .disabled_fill = Color.rgb(4, 4, 4),
        .border = Color.rgb(10, 10, 10),
        .hover_border = Color.rgb(11, 11, 11),
        .focus_border = Color.rgb(12, 12, 12),
        .disabled_border = Color.rgb(13, 13, 13),
        .border_width = 1,
        .focus_width = 2,
        .height = 30,
    };
    var button: Button = .{ .label = "Go", .style = style };
    const rect: Rect = .{ .x = 1, .y = 2, .width = 20, .height = 10 };
    const clip: Rect = .{ .x = 0, .y = 0, .width = 40, .height = 40 };

    try button.emitBackground(&commands, rect, clip, 2);
    try testing.expect(commands.slice()[1].fill_rect.color.eql(style.fill));
    try testing.expect(commands.slice()[2].stroke_rect.color.eql(style.border));
    try testing.expectEqual(@as(f32, 2), commands.slice()[2].stroke_rect.width);

    commands.reset();
    _ = button.setHovered(true);
    try button.emitBackground(&commands, rect, clip, 1);
    try testing.expect(commands.slice()[1].fill_rect.color.eql(style.hover_fill));
    try testing.expect(commands.slice()[2].stroke_rect.color.eql(style.hover_border));

    commands.reset();
    _ = button.setPressed(true);
    try button.emitBackground(&commands, rect, clip, 1);
    try testing.expect(commands.slice()[1].fill_rect.color.eql(style.active_fill));

    // Active appearance requires hover as well as press.
    commands.reset();
    _ = button.setHovered(false);
    try button.emitBackground(&commands, rect, clip, 1);
    try testing.expect(commands.slice()[1].fill_rect.color.eql(style.fill));

    commands.reset();
    _ = button.setFocused(true);
    _ = button.setHovered(true);
    try button.emitBackground(&commands, rect, clip, 1);
    try testing.expect(commands.slice()[2].stroke_rect.color.eql(style.focus_border));
    try testing.expectEqual(@as(f32, 2), commands.slice()[2].stroke_rect.width);

    commands.reset();
    _ = button.setEnabled(false);
    try button.emitBackground(&commands, rect, clip, 1);
    try testing.expect(commands.slice()[1].fill_rect.color.eql(style.disabled_fill));
    try testing.expect(commands.slice()[2].stroke_rect.color.eql(style.disabled_border));
}

test "button measure uses configured height and text width plus padding" {
    var bitmap = font.BitmapEngine.init();
    const engine = bitmap.engine();
    const button: Button = .{
        .label = "Reset",
        .style = .{ .font_size = 16, .height = 48, .padding = .{ .left = 5, .right = 7, .top = 1, .bottom = 2 } },
    };
    const size = button.measure(engine, 2);
    const metrics = engine.measure("Reset", 16, 2);
    try testing.expectApproxEqAbs(metrics.width + 12, size.width, 0.001);
    try testing.expectEqual(@as(f32, 48), size.height);
    const fallback: Button = .{
        .label = "X",
        .style = .{ .font_size = 14, .height = -1, .padding = Edges.all(2) },
    };
    const line = engine.measure("X", 14, 1);
    try testing.expectApproxEqAbs(line.line_height + 4, fallback.measure(engine, 1).height, 0.001);
}

test "label and button text draw through font engine clipped to logical clip and scale" {
    var bitmap = font.BitmapEngine.init();
    const engine = bitmap.engine();
    var pixels: [80 * 40 * 4]u8 = @splat(0);
    const surface = try software.Surface.init(pixels[0..], 80, 40, 80 * 4);

    const label: Label = .{
        .text = "Hello",
        .style = .{
            .color = Color.rgb(255, 255, 255),
            .font_size = 14,
            .text_align = .center,
            .padding = Edges.all(1),
        },
    };
    // Clip only a left strip of the label; nothing may be painted outside it.
    label.drawText(
        engine,
        surface,
        .{ .x = 10, .y = 8, .width = 40, .height = 16 },
        .{ .x = 10, .y = 8, .width = 6, .height = 16 },
        1,
    );
    var inside = false;
    var outside = false;
    for (0..40) |y| {
        for (0..80) |x| {
            const pixel = surface.getPixel(x, y);
            if (pixel[0] == 0 and pixel[1] == 0 and pixel[2] == 0) continue;
            if (x >= 10 and x < 16 and y >= 8 and y < 24) inside = true else outside = true;
        }
    }
    try testing.expect(inside);
    try testing.expect(!outside);

    // Scale 2 routes logical coordinates and logical clip through the engine.
    @memset(&pixels, 0);
    const scaled_surface = try software.Surface.init(pixels[0..], 80, 40, 80 * 4);
    var button: Button = .{
        .label = "Go",
        .style = .{
            .font_size = 14,
            .text = Color.rgb(255, 255, 255),
            .padding = Edges.all(1),
        },
    };
    button.drawText(
        engine,
        scaled_surface,
        .{ .x = 4, .y = 4, .width = 20, .height = 12 },
        .{ .x = 4, .y = 4, .width = 20, .height = 12 },
        2,
    );
    var painted = false;
    for (0..40) |y| {
        for (0..80) |x| {
            if (surface.getPixel(x, y)[0] != 0) painted = true;
        }
    }
    try testing.expect(painted);
}

test "widget delegates, copies borrowed text and exposes button state" {
    var widget: Widget = .{ .label = .{ .text = "Title", .style = .{ .font_size = 12 } } };
    try testing.expect(widget.semantics().role == .label);
    try testing.expectEqualStrings("Title", widget.semantics().name);
    try testing.expect(widget.setText("Changed"));
    try testing.expectEqualStrings("Changed", widget.text());
    try testing.expect(widget.asButton() == null);

    widget = .{ .button = .{ .label = "Click", .style = .{ .height = 32 } } };
    try testing.expect(widget.semantics().role == .button);
    try testing.expect(widget.asButton().?.setFocused(true));
    try testing.expect(widget.semantics().focused);
    try testing.expect(widget.setEnabled(false));
    try testing.expect(!widget.asButton().?.enabled);
    try testing.expect(widget.setText("Again"));
    try testing.expectEqualStrings("Again", widget.semantics().name);
    try testing.expect(!widget.setEnabled(false));

    var panel_widget: Widget = .{ .panel = .{ .fill = Color.black } };
    try testing.expect(!panel_widget.setText("nope"));
    try testing.expect(panel_widget.semantics().role == .panel);
    var bitmap = font.BitmapEngine.init();
    const none_widget: Widget = .none;
    try testing.expect(none_widget.semantics().role == .generic);
    try testing.expectEqual(@as(f32, 0), none_widget.measure(bitmap.engine(), 1).width);
}
