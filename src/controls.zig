//! Headless retained controls: panel, label, button, single-line text input,
//! virtual scroll list, checkbox, toggle switch, progress bar and a `Widget`
//! union.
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
//! `Semantics.name`, `Label.text`, `Button.label`, `TextInput.text`/placeholder/
//! composition and `ScrollList.items` are borrowed UTF-8 slices or slices of
//! borrowed slices. Controls never copy, allocate or free them: the caller
//! must keep the bytes alive until the value is overwritten, destroyed or no
//! longer used. `App` owns fixed buffers for text-input editing and points the
//! borrowed slices at them. Callbacks are not invoked by this module.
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
pub const SemanticsRole = enum { generic, panel, label, button, text_input, list, checkbox, @"switch", progress_bar };

/// Accessibility/semantic description of one control.
///
/// `name` is borrowed from the control's text; it is valid while the owning
/// widget text remains valid. No allocation is performed.
pub const Semantics = struct {
    role: SemanticsRole = .generic,
    name: []const u8 = "",
    enabled: bool = true,
    focused: bool = false,
    /// Toggle state for checkbox/switch semantics; null when not applicable.
    checked: ?bool = null,
    /// Normalized 0..1 value for progress-like semantics; null when N/A.
    value: ?f32 = null,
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

/// Explicit style for a single-line text input. All coordinates are logical.
pub const TextInputStyle = struct {
    fill: Color = Color.rgb(17, 27, 44),
    border: Color = Color.rgb(62, 95, 134),
    focus_border: Color = Color.rgb(251, 191, 36),
    disabled_fill: Color = Color.rgb(28, 36, 50),
    disabled_border: Color = Color.rgb(70, 82, 100),
    text: Color = Color.rgb(248, 250, 252),
    placeholder: Color = Color.rgb(120, 136, 160),
    disabled_text: Color = Color.rgb(120, 128, 140),
    selection_fill: Color = Color.rgb(59, 130, 246).withAlpha(110),
    caret: Color = Color.rgb(251, 191, 36),
    composition_text: Color = Color.rgb(147, 197, 253),
    composition_underline: Color = Color.rgb(147, 197, 253),
    /// Logical normal border width.
    border_width: f32 = 1,
    /// Logical focused border width (at least one physical pixel).
    focus_width: f32 = 2,
    padding: Edges = .{ .top = 8, .right = 12, .bottom = 8, .left = 12 },
    /// Preferred logical height. Non-finite or non-positive values fall back
    /// to the text line height plus vertical padding.
    height: f32 = 40,
    /// Minimum logical content width. Non-finite or non-positive values use
    /// only the measured text width.
    min_width: f32 = 160,
    /// Logical font size.
    font_size: f32 = 16,
    /// Logical caret width (never thinner than one physical pixel when drawn).
    caret_width: f32 = 1.5,
    /// Logical margin kept between the caret and the visible content edge.
    scroll_padding: f32 = 4,
};

/// Byte range of the current selection. `start == end` means no selection.
pub const TextSelection = struct {
    start: usize,
    end: usize,

    pub fn isEmpty(self: TextSelection) bool {
        return self.start >= self.end;
    }
};

/// Previous UTF-8 code-point boundary at or before `index`, clamped to the
/// text length. Invalid bytes advance one byte so callers cannot loop.
pub fn previousUtf8Boundary(text: []const u8, index: usize) usize {
    var cursor = @min(index, text.len);
    if (cursor == 0) return 0;
    cursor -= 1;
    while (cursor > 0 and (text[cursor] & 0xC0) == 0x80) : (cursor -= 1) {}
    return cursor;
}

/// Next UTF-8 code-point boundary after `index`, clamped to the text length.
/// Invalid lead bytes advance one byte so callers cannot loop.
pub fn nextUtf8Boundary(text: []const u8, index: usize) usize {
    if (index >= text.len) return text.len;
    const length = std.unicode.utf8ByteSequenceLength(text[index]) catch 1;
    return @min(text.len, index + @as(usize, length));
}

/// Retained single-line text input. Text, placeholder and composition slices
/// are borrowed from the caller; the control never copies, allocates or frees
/// them. `App` owns the fixed buffers and keeps these slices pointing at them.
pub const TextInput = struct {
    text: []const u8 = "",
    placeholder: []const u8 = "",
    /// Preview text from an active IME composition. It borrows caller storage
    /// and is drawn inserted over the current selection/caret.
    composition: []const u8 = "",
    style: TextInputStyle = .{},
    enabled: bool = true,
    focused: bool = false,
    /// Byte offset of the caret within `text`.
    cursor: usize = 0,
    /// Selection anchor byte offset; selection spans anchor..cursor. Null means
    /// no selection.
    selection_anchor: ?usize = null,
    /// Logical horizontal scroll offset keeping the caret visible.
    scroll_x: f32 = 0,

    pub fn init(text: []const u8, placeholder: []const u8, style: TextInputStyle) TextInput {
        return .{
            .text = text,
            .placeholder = placeholder,
            .style = style,
            .cursor = text.len,
        };
    }

    /// Replaces the borrowed text. The previous slice is not freed; cursor and
    /// selection are clamped to the new length by the caller (or via
    /// `clampState`).
    pub fn setText(self: *TextInput, text: []const u8) void {
        self.text = text;
        self.cursor = @min(self.cursor, text.len);
        if (self.selection_anchor) |anchor| self.selection_anchor = @min(anchor, text.len);
    }

    pub fn setPlaceholder(self: *TextInput, placeholder: []const u8) void {
        self.placeholder = placeholder;
    }

    pub fn setStyle(self: *TextInput, style: TextInputStyle) void {
        self.style = style;
    }

    /// Updates enabled state. Disabling clears focus and selection. Returns
    /// true when the state changed.
    pub fn setEnabled(self: *TextInput, enabled: bool) bool {
        if (self.enabled == enabled) return false;
        self.enabled = enabled;
        if (!enabled) {
            self.focused = false;
            self.selection_anchor = null;
            self.composition = "";
        }
        return true;
    }

    /// Updates focused state. Blurring clears the selection. Returns true when
    /// the state changed.
    pub fn setFocused(self: *TextInput, focused: bool) bool {
        const next = focused and self.enabled;
        if (self.focused == next) return false;
        self.focused = next;
        if (!next) self.selection_anchor = null;
        return true;
    }

    /// Sorted byte range of the current selection, clamped to `text`.
    pub fn selection(self: TextInput) TextSelection {
        const length = self.text.len;
        const cursor = @min(self.cursor, length);
        const anchor = self.selection_anchor orelse return .{ .start = cursor, .end = cursor };
        const clamped = @min(anchor, length);
        if (clamped <= cursor) return .{ .start = clamped, .end = cursor };
        return .{ .start = cursor, .end = clamped };
    }

    pub fn hasSelection(self: TextInput) bool {
        return !self.selection().isEmpty();
    }

    /// Clamps cursor and selection to the current text length.
    pub fn clampState(self: *TextInput) void {
        self.cursor = @min(self.cursor, self.text.len);
        if (self.selection_anchor) |anchor| self.selection_anchor = @min(anchor, self.text.len);
    }

    pub fn contentRect(self: TextInput, rect: Rect) Rect {
        return rect.inset(sanitizedPadding(self.style.padding));
    }

    pub fn semantics(self: TextInput) Semantics {
        const name = if (self.placeholder.len > 0 and self.text.len == 0)
            self.placeholder
        else
            self.text;
        return .{
            .role = .text_input,
            .name = name,
            .enabled = self.enabled,
            .focused = self.focused and self.enabled,
        };
    }

    /// Logical content size: max(min_width, text width + padding), with the
    /// configured height or line height + padding.
    pub fn measure(self: TextInput, engine: font.Engine, scale: f32) Size {
        const padding = sanitizedPadding(self.style.padding);
        const metrics = engine.measure(self.text, self.style.font_size, safeScale(scale));
        const text_width = finiteNonNegative(metrics.width);
        const min_width = if (std.math.isFinite(self.style.min_width) and self.style.min_width > 0)
            self.style.min_width
        else
            0;
        const width = @max(min_width, text_width + padding.horizontal());
        const height = if (std.math.isFinite(self.style.height) and self.style.height > 0)
            self.style.height
        else
            finiteNonNegative(metrics.line_height) + padding.vertical();
        return .{ .width = width, .height = height };
    }

    /// Emits clipped fill and border commands in physical pixels.
    pub fn emitBackground(
        self: TextInput,
        commands: *paint.CommandList,
        rect: Rect,
        clip: Rect,
        scale: f32,
    ) paint.CommandList.AppendError!void {
        if (visibleRect(rect, clip) == null) return;
        const style = self.style;
        const fill = if (!self.enabled) style.disabled_fill else style.fill;
        const border = if (!self.enabled)
            style.disabled_border
        else if (self.focused)
            style.focus_border
        else
            style.border;
        const border_logical = if (self.focused and self.enabled) style.focus_width else style.border_width;
        const fill_visible = fill.a != 0;
        const border_visible = border.a != 0 and std.math.isFinite(border_logical) and border_logical > 0;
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

    /// Emits selection highlight, composition underline and caret commands in
    /// physical pixels. No-op when not focused or disabled.
    pub fn emitDecorations(
        self: TextInput,
        engine: font.Engine,
        commands: *paint.CommandList,
        rect: Rect,
        clip: Rect,
        scale: f32,
    ) paint.CommandList.AppendError!void {
        if (!self.focused or !self.enabled) return;
        const visible = visibleRect(rect, clip) orelse return;
        const content = self.contentRect(rect);
        const visible_content = content.intersection(visible) orelse return;
        if (!paint.isDrawableRect(visible_content)) return;
        if (!std.math.isFinite(self.style.font_size) or self.style.font_size <= 0) return;

        const s = safeScale(scale);
        const line = engine.lineMetrics(self.style.font_size, s);
        const line_height = finiteNonNegative(line.line_height);
        if (line_height <= 0) return;

        const y = content.y + (content.height - line_height) / 2;
        const text_x = content.x - (if (std.math.isFinite(self.scroll_x)) self.scroll_x else 0);
        const sel = self.selection();
        const has_composition = self.composition.len > 0;
        const prefix_end = @min(sel.start, self.text.len);
        const prefix_width = finiteNonNegative(engine.measure(self.text[0..prefix_end], self.style.font_size, s).width);

        try commands.pushClip(physicalRect(visible_content, s));
        errdefer commands.popClip() catch {};

        var drew_any = false;
        if (has_composition) {
            const composition_width = finiteNonNegative(engine.measure(self.composition, self.style.font_size, s).width);
            if (composition_width > 0 and self.style.composition_underline.a != 0) {
                const underline_height = @max(1.0 / s, 1.0);
                const underline = Rect{
                    .x = text_x + prefix_width,
                    .y = y + line_height - underline_height,
                    .width = composition_width,
                    .height = underline_height,
                };
                if (paint.isDrawableRect(underline)) {
                    try commands.fillRect(physicalRect(underline, s), self.style.composition_underline);
                    drew_any = true;
                }
            }
            const caret_width = @max(self.safeCaretWidth(), 1.0 / s);
            const caret = Rect{
                .x = text_x + prefix_width + composition_width,
                .y = y,
                .width = caret_width,
                .height = line_height,
            };
            if (paint.isDrawableRect(caret) and self.style.caret.a != 0) {
                try commands.fillRect(physicalRect(caret, s), self.style.caret);
                drew_any = true;
            }
        } else {
            if (sel.end > sel.start and self.style.selection_fill.a != 0) {
                const end = @min(sel.end, self.text.len);
                const start_width = finiteNonNegative(engine.measure(self.text[0..sel.start], self.style.font_size, s).width);
                const end_width = finiteNonNegative(engine.measure(self.text[0..end], self.style.font_size, s).width);
                const selection_rect = Rect{
                    .x = text_x + start_width,
                    .y = y,
                    .width = end_width - start_width,
                    .height = line_height,
                };
                if (paint.isDrawableRect(selection_rect)) {
                    try commands.fillRect(physicalRect(selection_rect, s), self.style.selection_fill);
                    drew_any = true;
                }
            }
            const caret_width = @max(self.safeCaretWidth(), 1.0 / s);
            const caret = Rect{
                .x = text_x + prefix_width,
                .y = y,
                .width = caret_width,
                .height = line_height,
            };
            if (paint.isDrawableRect(caret) and self.style.caret.a != 0) {
                try commands.fillRect(physicalRect(caret, s), self.style.caret);
                drew_any = true;
            }
        }

        if (drew_any) {
            try commands.popClip();
        } else {
            // Keep balanced push/pop even when every decoration was skipped.
            try commands.popClip();
        }
    }

    fn safeCaretWidth(self: TextInput) f32 {
        if (!std.math.isFinite(self.style.caret_width) or self.style.caret_width <= 0) return 1;
        return self.style.caret_width;
    }

    /// Draws the committed text (or placeholder) and active composition
    /// preview, clipped to the content box and node clip.
    pub fn drawText(
        self: TextInput,
        engine: font.Engine,
        surface: font.Surface,
        rect: Rect,
        clip: Rect,
        scale: f32,
    ) void {
        const visible = visibleRect(rect, clip) orelse return;
        const content = self.contentRect(rect);
        const visible_content = content.intersection(visible) orelse return;
        if (!paint.isDrawableRect(visible_content)) return;
        if (!std.math.isFinite(self.style.font_size) or self.style.font_size <= 0) return;

        const s = safeScale(scale);
        const line = engine.lineMetrics(self.style.font_size, s);
        const line_height = finiteNonNegative(line.line_height);
        if (line_height <= 0) return;

        const y = content.y + (content.height - line_height) / 2;
        const text_x = content.x - (if (std.math.isFinite(self.scroll_x)) self.scroll_x else 0);
        const color = if (self.enabled) self.style.text else self.style.disabled_text;
        const has_composition = self.composition.len > 0;
        if (self.text.len == 0 and !has_composition) {
            const placeholder_color = if (self.enabled) self.style.placeholder else self.style.disabled_text;
            if (self.placeholder.len > 0 and placeholder_color.a != 0) {
                engine.draw(surface, self.placeholder, text_x, y, .{
                    .size = self.style.font_size,
                    .scale = s,
                    .color = placeholder_color,
                    .clip = visible_content,
                });
            }
            return;
        }

        if (has_composition) {
            const sel = self.selection();
            const start = @min(sel.start, self.text.len);
            const end = @min(sel.end, self.text.len);
            const prefix = self.text[0..start];
            const prefix_width = finiteNonNegative(engine.measure(prefix, self.style.font_size, s).width);
            if (prefix.len > 0 and color.a != 0) {
                engine.draw(surface, prefix, text_x, y, .{
                    .size = self.style.font_size,
                    .scale = s,
                    .color = color,
                    .clip = visible_content,
                });
            }
            if (self.composition.len > 0 and self.style.composition_text.a != 0) {
                engine.draw(surface, self.composition, text_x + prefix_width, y, .{
                    .size = self.style.font_size,
                    .scale = s,
                    .color = self.style.composition_text,
                    .clip = visible_content,
                });
            }
            const composition_width = finiteNonNegative(engine.measure(self.composition, self.style.font_size, s).width);
            const suffix = self.text[end..];
            if (suffix.len > 0 and color.a != 0) {
                engine.draw(surface, suffix, text_x + prefix_width + composition_width, y, .{
                    .size = self.style.font_size,
                    .scale = s,
                    .color = color,
                    .clip = visible_content,
                });
            }
            return;
        }

        if (self.text.len > 0 and color.a != 0) {
            engine.draw(surface, self.text, text_x, y, .{
                .size = self.style.font_size,
                .scale = s,
                .color = color,
                .clip = visible_content,
            });
        }
    }

    /// Adjusts `scroll_x` so the caret (or composition end) stays inside the
    /// content box with `scroll_padding` margin.
    pub fn ensureCaretVisible(self: *TextInput, engine: font.Engine, rect: Rect, scale: f32) void {
        const content = self.contentRect(rect);
        if (!paint.isDrawableRect(content) or !std.math.isFinite(self.style.font_size) or self.style.font_size <= 0) {
            self.scroll_x = 0;
            return;
        }
        const s = safeScale(scale);
        const sel = self.selection();
        const start = @min(sel.start, self.text.len);
        const prefix_width = finiteNonNegative(engine.measure(self.text[0..start], self.style.font_size, s).width);
        const composition_width = if (self.composition.len > 0)
            finiteNonNegative(engine.measure(self.composition, self.style.font_size, s).width)
        else
            0;
        const caret_offset = if (self.composition.len > 0)
            prefix_width + composition_width
        else
            finiteNonNegative(engine.measure(self.text[0..@min(self.cursor, self.text.len)], self.style.font_size, s).width);
        const caret_width = self.safeCaretWidth();
        const margin = if (std.math.isFinite(self.style.scroll_padding) and self.style.scroll_padding > 0)
            self.style.scroll_padding
        else
            0;
        const content_width = content.width;
        const total_width = finiteNonNegative(engine.measure(self.text, self.style.font_size, s).width);
        const max_scroll = @max(0, @max(total_width, caret_offset + caret_width) + margin - content_width);
        var scroll = if (std.math.isFinite(self.scroll_x)) @max(0, self.scroll_x) else 0;
        if (caret_offset + caret_width > scroll + content_width - margin) {
            scroll = caret_offset + caret_width - content_width + margin;
        }
        if (caret_offset < scroll + margin) {
            scroll = caret_offset - margin;
        }
        scroll = @min(@max(scroll, 0), max_scroll);
        if (!std.math.isFinite(scroll)) scroll = 0;
        self.scroll_x = scroll;
    }

    /// Maps a logical x offset inside the content box to the nearest UTF-8
    /// boundary in `text`, accounting for current horizontal scroll.
    pub fn caretFromX(self: TextInput, engine: font.Engine, local_x: f32, scale: f32) usize {
        if (self.text.len == 0 or !std.math.isFinite(local_x)) return 0;
        if (!std.math.isFinite(self.style.font_size) or self.style.font_size <= 0) return 0;
        const s = safeScale(scale);
        const target = local_x + (if (std.math.isFinite(self.scroll_x)) self.scroll_x else 0);
        var best: usize = 0;
        var best_distance: f32 = std.math.inf(f32);
        var index: usize = 0;
        while (true) {
            const width = finiteNonNegative(engine.measure(self.text[0..index], self.style.font_size, s).width);
            const distance = @abs(width - target);
            if (distance < best_distance) {
                best_distance = distance;
                best = index;
            }
            if (index >= self.text.len) break;
            const next = nextUtf8Boundary(self.text, index);
            if (next <= index) break;
            index = next;
        }
        return best;
    }
};

/// Explicit style for a fixed-row-height virtual scroll list. Only rows that
/// intersect the visible viewport are measured, painted or drawn.
pub const ScrollListStyle = struct {
    fill: Color = Color.rgb(17, 27, 44),
    border: Color = Color.rgb(35, 52, 78),
    border_width: f32 = 1,
    row_height: f32 = 28,
    font_size: f32 = 14,
    text: Color = Color.rgb(226, 232, 240),
    selected_text: Color = Color.white,
    selected_fill: Color = Color.rgb(37, 99, 235).withAlpha(170),
    scrollbar: Color = Color.rgb(100, 140, 186),
    scrollbar_track: Color = Color.rgb(30, 41, 59),
    padding: Edges = .{ .top = 4, .right = 10, .bottom = 4, .left = 8 },
    /// Minimum logical size used when layout asks for intrinsic size.
    min_width: f32 = 160,
    min_height: f32 = 80,
    scrollbar_width: f32 = 5,
};

/// Visible row range computed for one viewport. `start` is inclusive and `end`
/// is exclusive; both are clamped to `items.len` and `start <= end`.
pub const RowRange = struct {
    start: usize,
    end: usize,
};

/// Retained headless virtual list. `items` is a borrowed slice of borrowed
/// UTF-8 labels; neither the slice nor its bytes are copied or freed. Only
/// visible rows are drawn or given geometry, so large lists cost O(visible).
pub const ScrollList = struct {
    items: []const []const u8 = &.{},
    style: ScrollListStyle = .{},
    enabled: bool = true,
    focused: bool = false,
    selected: ?usize = null,
    scroll_y: f32 = 0,

    pub fn init(items: []const []const u8, style: ScrollListStyle) ScrollList {
        return .{ .items = items, .style = style };
    }

    pub fn setItems(self: *ScrollList, items: []const []const u8) void {
        self.items = items;
        if (self.selected) |selected| {
            if (selected >= items.len) self.selected = null;
        }
        if (!std.math.isFinite(self.scroll_y) or self.scroll_y < 0) self.scroll_y = 0;
    }

    pub fn setSelected(self: *ScrollList, selected: ?usize) bool {
        const next = if (selected) |index| if (index < self.items.len) selected else null else null;
        if (self.selected == next) return false;
        self.selected = next;
        return true;
    }

    pub fn setEnabled(self: *ScrollList, enabled: bool) bool {
        if (self.enabled == enabled) return false;
        self.enabled = enabled;
        if (!enabled) self.focused = false;
        return true;
    }

    pub fn setFocused(self: *ScrollList, focused: bool) bool {
        const next = focused and self.enabled;
        if (self.focused == next) return false;
        self.focused = next;
        return true;
    }

    pub fn rowHeight(self: ScrollList) f32 {
        if (!std.math.isFinite(self.style.row_height) or self.style.row_height <= 0) return 1;
        return self.style.row_height;
    }

    pub fn contentRect(self: ScrollList, rect: Rect) Rect {
        return rect.inset(sanitizedPadding(self.style.padding));
    }

    pub fn contentHeight(self: ScrollList) f32 {
        const count: f32 = @floatFromInt(self.items.len);
        const height = count * self.rowHeight();
        return if (std.math.isFinite(height) and height > 0) height else 0;
    }

    pub fn maxScroll(self: ScrollList, rect: Rect) f32 {
        const content = self.contentRect(rect);
        if (!paint.isDrawableRect(content)) return 0;
        return @max(0, self.contentHeight() - content.height);
    }

    pub fn clampScroll(self: *ScrollList, rect: Rect) void {
        const limit = self.maxScroll(rect);
        var value = if (std.math.isFinite(self.scroll_y)) self.scroll_y else 0;
        if (value < 0) value = 0;
        if (value > limit) value = limit;
        self.scroll_y = value;
    }

    pub fn scrollBy(self: *ScrollList, delta: f32, rect: Rect) bool {
        if (!std.math.isFinite(delta) or delta == 0) return false;
        const before = self.scroll_y;
        self.scroll_y += delta;
        self.clampScroll(rect);
        return self.scroll_y != before;
    }

    /// Ensures `index` is fully inside the viewport by adjusting scroll_y.
    pub fn ensureRowVisible(self: *ScrollList, index: usize, rect: Rect) bool {
        if (index >= self.items.len) return false;
        const content = self.contentRect(rect);
        if (!paint.isDrawableRect(content)) return false;
        const before = self.scroll_y;
        const row = self.rowHeight();
        const top: f32 = @as(f32, @floatFromInt(index)) * row;
        const bottom = top + row;
        const view_top = if (std.math.isFinite(self.scroll_y)) self.scroll_y else 0;
        const view_bottom = view_top + content.height;
        if (top < view_top) {
            self.scroll_y = top;
        } else if (bottom > view_bottom) {
            self.scroll_y = bottom - content.height;
        }
        self.clampScroll(rect);
        return self.scroll_y != before;
    }

    pub fn ensureSelectedVisible(self: *ScrollList, rect: Rect) bool {
        const selected = self.selected orelse return false;
        return self.ensureRowVisible(selected, rect);
    }

    pub fn visibleRange(self: ScrollList, rect: Rect) RowRange {
        const content = self.contentRect(rect);
        if (self.items.len == 0 or !paint.isDrawableRect(content)) return .{ .start = 0, .end = 0 };
        const row = self.rowHeight();
        const scroll = if (std.math.isFinite(self.scroll_y) and self.scroll_y > 0) self.scroll_y else 0;
        const first = scroll / row;
        if (!std.math.isFinite(first) or first >= @as(f32, @floatFromInt(self.items.len))) {
            return .{ .start = self.items.len, .end = self.items.len };
        }
        const start_float = @max(0, @floor(first));
        const end_float = @ceil((scroll + content.height) / row);
        const start: usize = @intFromFloat(@min(start_float, @as(f32, @floatFromInt(self.items.len))));
        const end: usize = @intFromFloat(@min(end_float, @as(f32, @floatFromInt(self.items.len))));
        return .{ .start = start, .end = @max(start, end) };
    }

    pub fn rowAtPoint(self: ScrollList, rect: Rect, point: Point) ?usize {
        const content = self.contentRect(rect);
        if (!paint.isDrawableRect(content)) return null;
        const clipped = content.intersection(rect) orelse return null;
        if (!clipped.contains(point)) return null;
        const local_y = point.y - content.y + (if (std.math.isFinite(self.scroll_y) and self.scroll_y > 0) self.scroll_y else 0);
        if (local_y < 0) return null;
        const index_float = @floor(local_y / self.rowHeight());
        if (!std.math.isFinite(index_float) or index_float < 0) return null;
        const limit: f32 = @floatFromInt(self.items.len);
        if (index_float >= limit) return null;
        const index: usize = @intFromFloat(index_float);
        if (index >= self.items.len) return null;
        return index;
    }

    pub fn semantics(self: ScrollList) Semantics {
        const name = if (self.selected) |selected|
            if (selected < self.items.len) self.items[selected] else ""
        else
            "";
        return .{
            .role = .list,
            .name = name,
            .enabled = self.enabled,
            .focused = self.focused and self.enabled,
        };
    }

    pub fn measure(self: ScrollList, engine: font.Engine, scale: f32) Size {
        _ = engine;
        _ = scale;
        const width = if (std.math.isFinite(self.style.min_width) and self.style.min_width > 0) self.style.min_width else 0;
        const height = if (std.math.isFinite(self.style.min_height) and self.style.min_height > 0) self.style.min_height else 0;
        return .{ .width = width, .height = height };
    }

    pub fn emitBackground(
        self: ScrollList,
        commands: *paint.CommandList,
        rect: Rect,
        clip: Rect,
        scale: f32,
    ) paint.CommandList.AppendError!void {
        if (visibleRect(rect, clip) == null) return;
        const style = self.style;
        const fill_visible = style.fill.a != 0;
        const border_visible = style.border.a != 0 and std.math.isFinite(style.border_width) and style.border_width > 0;
        if (!fill_visible and !border_visible) return;
        const s = safeScale(scale);
        const physical = physicalRect(rect, s);
        try commands.pushClip(physicalRect(clip, s));
        errdefer commands.popClip() catch {};
        if (fill_visible) try commands.fillRect(physical, style.fill);
        if (border_visible) {
            try commands.strokeRect(physical, style.border, physicalBorderWidth(style.border_width, s));
        }
        // Scrollbar track/thumb only when content overflows the viewport.
        const limit = self.maxScroll(rect);
        if (limit > 0 and style.scrollbar.a != 0) {
            const content = self.contentRect(rect);
            const track_width = @max(style.scrollbar_width, 1.0 / s);
            const track = Rect{
                .x = rect.x + rect.width - track_width - 2,
                .y = content.y,
                .width = track_width,
                .height = @max(0, content.height),
            };
            if (paint.isDrawableRect(track)) {
                try commands.fillRect(physicalRect(track, s), style.scrollbar_track);
                const total = self.contentHeight();
                if (total > 0) {
                    const thumb_height = @max(track_width, content.height * content.height / total);
                    const max_offset = @max(0, content.height - thumb_height);
                    const ratio = @min(@max(self.scroll_y / limit, 0), 1);
                    const thumb = Rect{
                        .x = track.x,
                        .y = track.y + max_offset * ratio,
                        .width = track.width,
                        .height = @min(thumb_height, track.height),
                    };
                    if (paint.isDrawableRect(thumb)) {
                        try commands.fillRect(physicalRect(thumb, s), style.scrollbar);
                    }
                }
            }
        }
        try commands.popClip();
    }

    pub fn emitDecorations(
        self: ScrollList,
        engine: font.Engine,
        commands: *paint.CommandList,
        rect: Rect,
        clip: Rect,
        scale: f32,
    ) paint.CommandList.AppendError!void {
        _ = engine;
        const visible = visibleRect(rect, clip) orelse return;
        const content = self.contentRect(rect);
        const visible_content = content.intersection(visible) orelse return;
        if (!paint.isDrawableRect(visible_content)) return;
        const selected = self.selected orelse return;
        if (selected >= self.items.len) return;
        if (!self.enabled or self.style.selected_fill.a == 0) return;
        const s = safeScale(scale);
        const row = self.rowHeight();
        const row_y = content.y - self.scroll_y + @as(f32, @floatFromInt(selected)) * row;
        const selection_rect = Rect{
            .x = content.x,
            .y = row_y,
            .width = content.width,
            .height = row,
        };
        if (visibleRect(selection_rect, visible_content) == null) return;
        try commands.pushClip(physicalRect(visible_content, s));
        errdefer commands.popClip() catch {};
        try commands.fillRect(physicalRect(selection_rect, s), self.style.selected_fill);
        try commands.popClip();
    }

    pub fn drawText(
        self: ScrollList,
        engine: font.Engine,
        surface: font.Surface,
        rect: Rect,
        clip: Rect,
        scale: f32,
    ) void {
        const visible = visibleRect(rect, clip) orelse return;
        const content = self.contentRect(rect);
        const visible_content = content.intersection(visible) orelse return;
        if (!paint.isDrawableRect(visible_content)) return;
        if (!std.math.isFinite(self.style.font_size) or self.style.font_size <= 0) return;
        const s = safeScale(scale);
        const line = engine.lineMetrics(self.style.font_size, s);
        const line_height = finiteNonNegative(line.line_height);
        if (line_height <= 0) return;
        const range = self.visibleRange(rect);
        if (range.start >= range.end) return;
        const row = self.rowHeight();
        const scroll = if (std.math.isFinite(self.scroll_y) and self.scroll_y > 0) self.scroll_y else 0;
        for (range.start..range.end) |index| {
            if (index >= self.items.len) break;
            const text_value = self.items[index];
            if (text_value.len == 0) continue;
            const selected = if (self.selected) |sel| sel == index else false;
            const color = if (!self.enabled)
                self.style.text.withAlpha(120)
            else if (selected)
                self.style.selected_text
            else
                self.style.text;
            if (color.a == 0) continue;
            const row_y = content.y - scroll + @as(f32, @floatFromInt(index)) * row;
            const y = row_y + (@max(row, line_height) - line_height) / 2;
            engine.draw(surface, text_value, content.x, y, .{
                .size = self.style.font_size,
                .scale = s,
                .color = color,
                .clip = visible_content,
            });
        }
    }
};

/// Explicit style for a checkbox.
pub const CheckboxStyle = struct {
    fill: Color = Color.rgb(10, 18, 31),
    hover_fill: Color = Color.rgb(20, 34, 54),
    checked_fill: Color = Color.rgb(30, 91, 184),
    hover_checked_fill: Color = Color.rgb(42, 111, 214),
    disabled_fill: Color = Color.rgb(28, 36, 50),
    border: Color = Color.rgb(100, 116, 139),
    hover_border: Color = Color.rgb(148, 163, 184),
    focus_border: Color = Color.rgb(251, 191, 36),
    disabled_border: Color = Color.rgb(70, 82, 100),
    check: Color = Color.white,
    text: Color = Color.rgb(226, 232, 240),
    disabled_text: Color = Color.rgb(120, 128, 140),
    border_width: f32 = 1,
    focus_width: f32 = 2,
    box_size: f32 = 18,
    gap: f32 = 8,
    font_size: f32 = 14,
    padding: Edges = .{},
};

/// Retained checkbox state and painting. `label` is borrowed.
pub const Checkbox = struct {
    label: []const u8 = "",
    style: CheckboxStyle = .{},
    checked: bool = false,
    enabled: bool = true,
    hovered: bool = false,
    pressed: bool = false,
    focused: bool = false,

    pub fn init(label: []const u8, style: CheckboxStyle) Checkbox {
        return .{ .label = label, .style = style };
    }

    pub fn setLabel(self: *Checkbox, label: []const u8) void {
        self.label = label;
    }

    pub fn setStyle(self: *Checkbox, style: CheckboxStyle) void {
        self.style = style;
    }

    pub fn setChecked(self: *Checkbox, checked: bool) bool {
        if (self.checked == checked) return false;
        self.checked = checked;
        return true;
    }

    pub fn toggle(self: *Checkbox) bool {
        self.checked = !self.checked;
        return self.checked;
    }

    pub fn setEnabled(self: *Checkbox, enabled: bool) bool {
        if (self.enabled == enabled) return false;
        self.enabled = enabled;
        if (!enabled) {
            self.hovered = false;
            self.pressed = false;
            self.focused = false;
        }
        return true;
    }

    pub fn setHovered(self: *Checkbox, hovered: bool) bool {
        const next = hovered and self.enabled;
        if (self.hovered == next) return false;
        self.hovered = next;
        return true;
    }

    pub fn setPressed(self: *Checkbox, pressed: bool) bool {
        const next = pressed and self.enabled;
        if (self.pressed == next) return false;
        self.pressed = next;
        return true;
    }

    pub fn setFocused(self: *Checkbox, focused: bool) bool {
        const next = focused and self.enabled;
        if (self.focused == next) return false;
        self.focused = next;
        return true;
    }

    pub fn semantics(self: Checkbox) Semantics {
        return .{
            .role = .checkbox,
            .name = self.label,
            .enabled = self.enabled,
            .focused = self.focused and self.enabled,
            .checked = self.checked,
        };
    }

    pub fn measure(self: Checkbox, engine: font.Engine, scale: f32) Size {
        const padding = sanitizedPadding(self.style.padding);
        const metrics = engine.measure(self.label, self.style.font_size, safeScale(scale));
        const box = if (std.math.isFinite(self.style.box_size) and self.style.box_size > 0) self.style.box_size else 16;
        const gap = if (std.math.isFinite(self.style.gap) and self.style.gap > 0) self.style.gap else 0;
        const label_width = if (self.label.len > 0) finiteNonNegative(metrics.width) else 0;
        const height = @max(box, if (self.label.len > 0) finiteNonNegative(metrics.line_height) else 0);
        return .{
            .width = box + (if (self.label.len > 0) gap + label_width else 0) + padding.horizontal(),
            .height = height + padding.vertical(),
        };
    }

    fn boxRect(self: Checkbox, rect: Rect) Rect {
        const padding = sanitizedPadding(self.style.padding);
        const box = if (std.math.isFinite(self.style.box_size) and self.style.box_size > 0) self.style.box_size else 16;
        const content = rect.inset(padding);
        return .{
            .x = content.x,
            .y = content.y + (content.height - box) / 2,
            .width = box,
            .height = box,
        };
    }

    pub fn emitBackground(
        self: Checkbox,
        commands: *paint.CommandList,
        rect: Rect,
        clip: Rect,
        scale: f32,
    ) paint.CommandList.AppendError!void {
        if (visibleRect(rect, clip) == null) return;
        const style = self.style;
        const box = self.boxRect(rect);
        if (!paint.isDrawableRect(box)) return;
        const fill = if (!self.enabled)
            style.disabled_fill
        else if (self.checked)
            if (self.hovered) style.hover_checked_fill else style.checked_fill
        else if (self.hovered)
            style.hover_fill
        else
            style.fill;
        const border = if (!self.enabled)
            style.disabled_border
        else if (self.focused)
            style.focus_border
        else if (self.hovered)
            style.hover_border
        else
            style.border;
        const border_width = if (self.focused and self.enabled) style.focus_width else style.border_width;
        const s = safeScale(scale);
        try commands.pushClip(physicalRect(clip, s));
        errdefer commands.popClip() catch {};
        if (fill.a != 0) try commands.fillRect(physicalRect(box, s), fill);
        if (border.a != 0 and std.math.isFinite(border_width) and border_width > 0) {
            try commands.strokeRect(physicalRect(box, s), border, physicalBorderWidth(border_width, s));
        }
        if (self.checked and style.check.a != 0) {
            const inset = box.width * 0.28;
            const mark = Rect{
                .x = box.x + inset,
                .y = box.y + inset,
                .width = @max(0, box.width - inset * 2),
                .height = @max(0, box.height - inset * 2),
            };
            if (paint.isDrawableRect(mark)) {
                try commands.fillRect(physicalRect(mark, s), if (self.enabled) style.check else style.disabled_text);
            }
        }
        try commands.popClip();
    }

    pub fn drawText(
        self: Checkbox,
        engine: font.Engine,
        surface: font.Surface,
        rect: Rect,
        clip: Rect,
        scale: f32,
    ) void {
        if (self.label.len == 0) return;
        const visible = visibleRect(rect, clip) orelse return;
        const padding = sanitizedPadding(self.style.padding);
        const content = rect.inset(padding);
        const box = self.boxRect(rect);
        const gap = if (std.math.isFinite(self.style.gap) and self.style.gap > 0) self.style.gap else 0;
        const text_rect = Rect{
            .x = box.x + box.width + gap,
            .y = content.y,
            .width = @max(0, content.x + content.width - (box.x + box.width + gap)),
            .height = content.height,
        };
        if (visibleRect(text_rect, visible) == null) return;
        const color = if (self.enabled) self.style.text else self.style.disabled_text;
        drawLineInRect(engine, surface, self.label, rect, clip, scale, self.style.font_size, color, .{
            .top = padding.top,
            .right = 0,
            .bottom = padding.bottom,
            .left = text_rect.x - rect.x,
        }, .left);
    }
};

/// Explicit style for a toggle switch.
pub const SwitchStyle = struct {
    track_off: Color = Color.rgb(51, 65, 85),
    track_on: Color = Color.rgb(30, 91, 184),
    disabled_track: Color = Color.rgb(30, 41, 59),
    border: Color = Color.rgb(100, 116, 139),
    focus_border: Color = Color.rgb(251, 191, 36),
    disabled_border: Color = Color.rgb(70, 82, 100),
    thumb: Color = Color.rgb(248, 250, 252),
    disabled_thumb: Color = Color.rgb(120, 128, 140),
    text: Color = Color.rgb(226, 232, 240),
    disabled_text: Color = Color.rgb(120, 128, 140),
    border_width: f32 = 1,
    focus_width: f32 = 2,
    track_width: f32 = 40,
    track_height: f32 = 22,
    thumb_padding: f32 = 3,
    gap: f32 = 10,
    font_size: f32 = 14,
    padding: Edges = .{},
};

/// Retained toggle switch state and painting. `label` is borrowed.
pub const Switch = struct {
    label: []const u8 = "",
    style: SwitchStyle = .{},
    checked: bool = false,
    enabled: bool = true,
    hovered: bool = false,
    pressed: bool = false,
    focused: bool = false,

    pub fn init(label: []const u8, style: SwitchStyle) Switch {
        return .{ .label = label, .style = style };
    }

    pub fn setLabel(self: *Switch, label: []const u8) void {
        self.label = label;
    }

    pub fn setStyle(self: *Switch, style: SwitchStyle) void {
        self.style = style;
    }

    pub fn setChecked(self: *Switch, checked: bool) bool {
        if (self.checked == checked) return false;
        self.checked = checked;
        return true;
    }

    pub fn toggle(self: *Switch) bool {
        self.checked = !self.checked;
        return self.checked;
    }

    pub fn setEnabled(self: *Switch, enabled: bool) bool {
        if (self.enabled == enabled) return false;
        self.enabled = enabled;
        if (!enabled) {
            self.hovered = false;
            self.pressed = false;
            self.focused = false;
        }
        return true;
    }

    pub fn setHovered(self: *Switch, hovered: bool) bool {
        const next = hovered and self.enabled;
        if (self.hovered == next) return false;
        self.hovered = next;
        return true;
    }

    pub fn setPressed(self: *Switch, pressed: bool) bool {
        const next = pressed and self.enabled;
        if (self.pressed == next) return false;
        self.pressed = next;
        return true;
    }

    pub fn setFocused(self: *Switch, focused: bool) bool {
        const next = focused and self.enabled;
        if (self.focused == next) return false;
        self.focused = next;
        return true;
    }

    pub fn semantics(self: Switch) Semantics {
        return .{
            .role = .@"switch",
            .name = self.label,
            .enabled = self.enabled,
            .focused = self.focused and self.enabled,
            .checked = self.checked,
        };
    }

    fn trackSize(self: Switch) Size {
        return .{
            .width = if (std.math.isFinite(self.style.track_width) and self.style.track_width > 0) self.style.track_width else 40,
            .height = if (std.math.isFinite(self.style.track_height) and self.style.track_height > 0) self.style.track_height else 22,
        };
    }

    pub fn measure(self: Switch, engine: font.Engine, scale: f32) Size {
        const padding = sanitizedPadding(self.style.padding);
        const metrics = engine.measure(self.label, self.style.font_size, safeScale(scale));
        const track = self.trackSize();
        const gap = if (std.math.isFinite(self.style.gap) and self.style.gap > 0) self.style.gap else 0;
        const label_width = if (self.label.len > 0) finiteNonNegative(metrics.width) else 0;
        const height = @max(track.height, if (self.label.len > 0) finiteNonNegative(metrics.line_height) else 0);
        return .{
            .width = track.width + (if (self.label.len > 0) gap + label_width else 0) + padding.horizontal(),
            .height = height + padding.vertical(),
        };
    }

    fn trackRect(self: Switch, rect: Rect) Rect {
        const padding = sanitizedPadding(self.style.padding);
        const track = self.trackSize();
        const content = rect.inset(padding);
        return .{
            .x = content.x,
            .y = content.y + (content.height - track.height) / 2,
            .width = track.width,
            .height = track.height,
        };
    }

    pub fn emitBackground(
        self: Switch,
        commands: *paint.CommandList,
        rect: Rect,
        clip: Rect,
        scale: f32,
    ) paint.CommandList.AppendError!void {
        if (visibleRect(rect, clip) == null) return;
        const style = self.style;
        const track = self.trackRect(rect);
        if (!paint.isDrawableRect(track)) return;
        const fill = if (!self.enabled)
            style.disabled_track
        else if (self.checked)
            style.track_on
        else
            style.track_off;
        const border = if (!self.enabled)
            style.disabled_border
        else if (self.focused)
            style.focus_border
        else if (self.hovered)
            style.border
        else
            style.border;
        const border_width = if (self.focused and self.enabled) style.focus_width else style.border_width;
        const s = safeScale(scale);
        try commands.pushClip(physicalRect(clip, s));
        errdefer commands.popClip() catch {};
        if (fill.a != 0) try commands.fillRect(physicalRect(track, s), fill);
        if (border.a != 0 and std.math.isFinite(border_width) and border_width > 0) {
            try commands.strokeRect(physicalRect(track, s), border, physicalBorderWidth(border_width, s));
        }
        const pad = if (std.math.isFinite(style.thumb_padding) and style.thumb_padding > 0) style.thumb_padding else 0;
        const thumb_width = @max(0, track.height - pad * 2);
        const thumb_x = if (self.checked)
            track.x + @max(0, track.width - pad - thumb_width)
        else
            track.x + pad;
        const thumb = Rect{
            .x = thumb_x,
            .y = track.y + pad,
            .width = thumb_width,
            .height = thumb_width,
        };
        if (paint.isDrawableRect(thumb)) {
            const thumb_color = if (self.enabled) style.thumb else style.disabled_thumb;
            if (thumb_color.a != 0) try commands.fillRect(physicalRect(thumb, s), thumb_color);
        }
        try commands.popClip();
    }

    pub fn drawText(
        self: Switch,
        engine: font.Engine,
        surface: font.Surface,
        rect: Rect,
        clip: Rect,
        scale: f32,
    ) void {
        if (self.label.len == 0) return;
        const visible = visibleRect(rect, clip) orelse return;
        const padding = sanitizedPadding(self.style.padding);
        const content = rect.inset(padding);
        const track = self.trackRect(rect);
        const gap = if (std.math.isFinite(self.style.gap) and self.style.gap > 0) self.style.gap else 0;
        const text_x = track.x + track.width + gap;
        const text_rect = Rect{
            .x = text_x,
            .y = content.y,
            .width = @max(0, content.x + content.width - text_x),
            .height = content.height,
        };
        if (visibleRect(text_rect, visible) == null) return;
        const color = if (self.enabled) self.style.text else self.style.disabled_text;
        drawLineInRect(engine, surface, self.label, rect, clip, scale, self.style.font_size, color, .{
            .top = padding.top,
            .right = 0,
            .bottom = padding.bottom,
            .left = text_x - rect.x,
        }, .left);
    }
};

/// Explicit style for a determinate progress bar.
pub const ProgressBarStyle = struct {
    track: Color = Color.rgb(30, 41, 59),
    fill: Color = Color.rgb(59, 130, 246),
    border: Color = Color.rgb(71, 85, 105),
    border_width: f32 = 1,
    /// Preferred logical height. Non-finite or non-positive values fall back
    /// to 12.
    height: f32 = 12,
    /// Minimum logical width used for intrinsic measurement.
    min_width: f32 = 160,
};

/// Non-interactive determinate progress bar with normalized 0..1 value.
pub const ProgressBar = struct {
    value: f32 = 0,
    style: ProgressBarStyle = .{},

    pub fn init(value: f32, style: ProgressBarStyle) ProgressBar {
        return .{ .value = clamp01(value), .style = style };
    }

    pub fn setValue(self: *ProgressBar, value: f32) bool {
        const next = clamp01(value);
        if (self.value == next) return false;
        self.value = next;
        return true;
    }

    pub fn setStyle(self: *ProgressBar, style: ProgressBarStyle) void {
        self.style = style;
    }

    pub fn semantics(self: ProgressBar) Semantics {
        return .{
            .role = .progress_bar,
            .name = "",
            .enabled = true,
            .focused = false,
            .value = clamp01(self.value),
        };
    }

    pub fn measure(self: ProgressBar, engine: font.Engine, scale: f32) Size {
        _ = engine;
        _ = scale;
        const width = if (std.math.isFinite(self.style.min_width) and self.style.min_width > 0) self.style.min_width else 0;
        const height = if (std.math.isFinite(self.style.height) and self.style.height > 0) self.style.height else 12;
        return .{ .width = width, .height = height };
    }

    pub fn emitBackground(
        self: ProgressBar,
        commands: *paint.CommandList,
        rect: Rect,
        clip: Rect,
        scale: f32,
    ) paint.CommandList.AppendError!void {
        if (visibleRect(rect, clip) == null) return;
        const style = self.style;
        if (!paint.isDrawableRect(rect)) return;
        const s = safeScale(scale);
        try commands.pushClip(physicalRect(clip, s));
        errdefer commands.popClip() catch {};
        if (style.track.a != 0) try commands.fillRect(physicalRect(rect, s), style.track);
        const fraction = clamp01(self.value);
        if (fraction > 0 and style.fill.a != 0) {
            const fill_rect = Rect{
                .x = rect.x,
                .y = rect.y,
                .width = rect.width * fraction,
                .height = rect.height,
            };
            if (paint.isDrawableRect(fill_rect)) {
                try commands.fillRect(physicalRect(fill_rect, s), style.fill);
            }
        }
        if (style.border.a != 0 and std.math.isFinite(style.border_width) and style.border_width > 0) {
            try commands.strokeRect(physicalRect(rect, s), style.border, physicalBorderWidth(style.border_width, s));
        }
        try commands.popClip();
    }

    pub fn drawText(self: ProgressBar, engine: font.Engine, surface: font.Surface, rect: Rect, clip: Rect, scale: f32) void {
        _ = self;
        _ = engine;
        _ = surface;
        _ = rect;
        _ = clip;
        _ = scale;
    }
};

fn clamp01(value: f32) f32 {
    if (!std.math.isFinite(value)) return 0;
    if (value <= 0) return 0;
    if (value >= 1) return 1;
    return value;
}

/// Tagged union of built-in controls. `.none` is a layout-only node. All
/// payloads are plain values with borrowed text slices.
pub const Widget = union(enum) {
    none,
    panel: Panel,
    label: Label,
    button: Button,
    text_input: TextInput,
    scroll_list: ScrollList,
    checkbox: Checkbox,
    @"switch": Switch,
    progress_bar: ProgressBar,

    /// Semantic description derived from retained control state.
    pub fn semantics(self: Widget) Semantics {
        return switch (self) {
            .none => .{ .role = .generic, .name = "", .enabled = true, .focused = false },
            .panel => |panel| panel.semantics(),
            .label => |label| label.semantics(),
            .button => |button| button.semantics(),
            .text_input => |text_input| text_input.semantics(),
            .scroll_list => |list| list.semantics(),
            .checkbox => |checkbox| checkbox.semantics(),
            .@"switch" => |switch_value| switch_value.semantics(),
            .progress_bar => |progress| progress.semantics(),
        };
    }

    /// Intrinsic content size for label/button/text-input/scroll-list widgets.
    /// `.none` and `.panel` have no intrinsic size and report zero; callers
    /// supply explicit content sizes for those nodes when needed.
    pub fn measure(self: Widget, engine: font.Engine, scale: f32) Size {
        return switch (self) {
            .none, .panel => .{},
            .label => |label| label.measure(engine, scale),
            .button => |button| button.measure(engine, scale),
            .text_input => |text_input| text_input.measure(engine, scale),
            .scroll_list => |list| list.measure(engine, scale),
            .checkbox => |checkbox| checkbox.measure(engine, scale),
            .@"switch" => |switch_value| switch_value.measure(engine, scale),
            .progress_bar => |progress| progress.measure(engine, scale),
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
            .text_input => |text_input| text_input.emitBackground(commands, rect, clip, scale),
            .scroll_list => |list| list.emitBackground(commands, rect, clip, scale),
            .checkbox => |checkbox| checkbox.emitBackground(commands, rect, clip, scale),
            .@"switch" => |switch_value| switch_value.emitBackground(commands, rect, clip, scale),
            .progress_bar => |progress| progress.emitBackground(commands, rect, clip, scale),
        };
    }

    /// Emits widget decorations that need font metrics (currently text-input
    /// selection, composition underline and caret). No-op for other widgets.
    pub fn emitDecorations(
        self: Widget,
        engine: font.Engine,
        commands: *paint.CommandList,
        rect: Rect,
        clip: Rect,
        scale: f32,
    ) paint.CommandList.AppendError!void {
        return switch (self) {
            .text_input => |text_input| text_input.emitDecorations(engine, commands, rect, clip, scale),
            .scroll_list => |list| list.emitDecorations(engine, commands, rect, clip, scale),
            else => {},
        };
    }

    /// Draws text for label/button/text-input widgets in logical coordinates.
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
            .text_input => |text_input| text_input.drawText(engine, surface, rect, clip, scale),
            .scroll_list => |list| list.drawText(engine, surface, rect, clip, scale),
            .checkbox => |checkbox| checkbox.drawText(engine, surface, rect, clip, scale),
            .@"switch" => |switch_value| switch_value.drawText(engine, surface, rect, clip, scale),
            .progress_bar => |progress| progress.drawText(engine, surface, rect, clip, scale),
        }
    }

    /// Updates borrowed text on labels/buttons or the borrowed slice on a text
    /// input (App replaces it with its owned buffer slice). Returns true when
    /// the widget carries text; `.none` and `.panel` are unchanged.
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
            .text_input => |*text_input| {
                text_input.setText(new_text);
                return true;
            },
            .checkbox => |*checkbox| {
                checkbox.setLabel(new_text);
                return true;
            },
            .@"switch" => |*switch_value| {
                switch_value.setLabel(new_text);
                return true;
            },
            .none, .panel, .scroll_list, .progress_bar => false,
        };
    }

    /// Updates enabled state on a button or text input. Returns true when the
    /// state changed.
    pub fn setEnabled(self: *Widget, enabled: bool) bool {
        return switch (self.*) {
            .button => |*button| button.setEnabled(enabled),
            .text_input => |*text_input| text_input.setEnabled(enabled),
            .scroll_list => |*list| list.setEnabled(enabled),
            .checkbox => |*checkbox| checkbox.setEnabled(enabled),
            .@"switch" => |*switch_value| switch_value.setEnabled(enabled),
            else => false,
        };
    }

    pub fn text(self: *const Widget) []const u8 {
        return switch (self.*) {
            .label => |label| label.text,
            .button => |button| button.label,
            .text_input => |text_input| text_input.text,
            .checkbox => |checkbox| checkbox.label,
            .@"switch" => |switch_value| switch_value.label,
            .none, .panel, .scroll_list, .progress_bar => "",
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

    pub fn asTextInput(self: *Widget) ?*TextInput {
        return switch (self.*) {
            .text_input => |*text_input| text_input,
            else => null,
        };
    }

    pub fn asTextInputConst(self: *const Widget) ?*const TextInput {
        return switch (self.*) {
            .text_input => |*text_input| text_input,
            else => null,
        };
    }

    pub fn asScrollList(self: *Widget) ?*ScrollList {
        return switch (self.*) {
            .scroll_list => |*list| list,
            else => null,
        };
    }

    pub fn asScrollListConst(self: *const Widget) ?*const ScrollList {
        return switch (self.*) {
            .scroll_list => |*list| list,
            else => null,
        };
    }

    pub fn asCheckbox(self: *Widget) ?*Checkbox {
        return switch (self.*) {
            .checkbox => |*checkbox| checkbox,
            else => null,
        };
    }

    pub fn asCheckboxConst(self: *const Widget) ?*const Checkbox {
        return switch (self.*) {
            .checkbox => |*checkbox| checkbox,
            else => null,
        };
    }

    pub fn asSwitch(self: *Widget) ?*Switch {
        return switch (self.*) {
            .@"switch" => |*switch_value| switch_value,
            else => null,
        };
    }

    pub fn asSwitchConst(self: *const Widget) ?*const Switch {
        return switch (self.*) {
            .@"switch" => |*switch_value| switch_value,
            else => null,
        };
    }

    pub fn asProgressBar(self: *Widget) ?*ProgressBar {
        return switch (self.*) {
            .progress_bar => |*progress| progress,
            else => null,
        };
    }

    pub fn asProgressBarConst(self: *const Widget) ?*const ProgressBar {
        return switch (self.*) {
            .progress_bar => |*progress| progress,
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

test "text input boundaries, selection, caret mapping and semantics" {
    try testing.expectEqual(@as(usize, 0), previousUtf8Boundary("a中b", 0));
    try testing.expectEqual(@as(usize, 0), previousUtf8Boundary("a中b", 1));
    try testing.expectEqual(@as(usize, 1), previousUtf8Boundary("a中b", 4));
    try testing.expectEqual(@as(usize, 4), previousUtf8Boundary("a中b", 5));
    try testing.expectEqual(@as(usize, 1), nextUtf8Boundary("a中b", 0));
    try testing.expectEqual(@as(usize, 4), nextUtf8Boundary("a中b", 1));
    try testing.expectEqual(@as(usize, 5), nextUtf8Boundary("a中b", 4));
    try testing.expectEqual(@as(usize, 5), nextUtf8Boundary("a中b", 5));

    var input = TextInput.init("hello", "Type here", .{});
    try testing.expectEqual(@as(usize, 5), input.cursor);
    try testing.expect(!input.hasSelection());
    input.selection_anchor = 1;
    input.cursor = 4;
    const sel = input.selection();
    try testing.expectEqual(@as(usize, 1), sel.start);
    try testing.expectEqual(@as(usize, 4), sel.end);
    try testing.expect(!sel.isEmpty());
    try testing.expect(input.setFocused(true));
    try testing.expect(input.semantics().focused);
    try testing.expect(input.semantics().role == .text_input);
    try testing.expectEqualStrings("hello", input.semantics().name);
    try testing.expect(input.setFocused(false));
    try testing.expect(input.selection_anchor == null);

    var bitmap = font.BitmapEngine.init();
    const engine = bitmap.engine();
    const measured = input.measure(engine, 1);
    try testing.expect(measured.height >= input.style.height);
    try testing.expect(measured.width >= input.style.min_width);
    const rect = Rect{ .x = 0, .y = 0, .width = 200, .height = 40 };
    const content = input.contentRect(rect);
    try testing.expect(content.x > rect.x and content.width < rect.width);
    try testing.expectEqual(@as(usize, 0), input.caretFromX(engine, -100, 1));
    try testing.expectEqual(@as(usize, 5), input.caretFromX(engine, 1000, 1));

    _ = input.setFocused(true);
    input.selection_anchor = 1;
    input.cursor = 4;
    var command_storage: [32]paint.Command = undefined;
    var commands = paint.CommandList.initFixed(command_storage[0..]);
    try commands.clear(Color.black);
    try input.emitBackground(&commands, rect, rect, 1);
    try input.emitDecorations(engine, &commands, rect, rect, 1);
    var saw_selection = false;
    var saw_caret = false;
    for (commands.slice()) |command| {
        switch (command) {
            .fill_rect => |fill| {
                if (fill.color.eql(input.style.selection_fill)) saw_selection = true;
                if (fill.color.eql(input.style.caret)) saw_caret = true;
            },
            else => {},
        }
    }
    try testing.expect(saw_selection);
    try testing.expect(saw_caret);

    // Narrow content scrolls so the caret remains visible.
    input.scroll_x = 0;
    input.selection_anchor = null;
    input.cursor = 5;
    const narrow = Rect{ .x = 0, .y = 0, .width = 30, .height = 40 };
    input.ensureCaretVisible(engine, narrow, 1);
    try testing.expect(input.scroll_x > 0);

    _ = input.setEnabled(false);
    try testing.expect(!input.focused);
    try testing.expect(input.composition.len == 0);
    var widget: Widget = .{ .text_input = input };
    try testing.expect(widget.asTextInput() != null);
    try testing.expect(widget.semantics().role == .text_input);
    try testing.expect(widget.setText("x"));
    try testing.expectEqualStrings("x", widget.text());
    try testing.expect(!widget.setEnabled(false));
}

test "text input draws composition preview and placeholder clipped to content" {
    var bitmap = font.BitmapEngine.init();
    const engine = bitmap.engine();
    var pixels: [120 * 40 * 4]u8 = @splat(0);
    const surface = try software.Surface.init(pixels[0..], 120, 40, 120 * 4);
    const rect = Rect{ .x = 0, .y = 0, .width = 120, .height = 40 };
    var input = TextInput.init("", "Placeholder", .{ .font_size = 18, .text = Color.white, .placeholder = Color.rgb(20, 20, 20) });
    input.drawText(engine, surface, rect, rect, 1);
    var painted = false;
    for (pixels) |byte| {
        if (byte != 0) painted = true;
    }
    try testing.expect(painted);

    @memset(&pixels, 0);
    const preview_surface = try software.Surface.init(pixels[0..], 120, 40, 120 * 4);
    input.setText("ab");
    input.cursor = 1;
    input.composition = "中";
    _ = input.setFocused(true);
    input.drawText(engine, preview_surface, rect, rect, 1);
    var command_storage: [16]paint.Command = undefined;
    var commands = paint.CommandList.initFixed(command_storage[0..]);
    try commands.clear(Color.black);
    try input.emitDecorations(engine, &commands, rect, rect, 1);
    var saw_underline = false;
    for (commands.slice()) |command| {
        switch (command) {
            .fill_rect => |fill| {
                if (fill.color.eql(input.style.composition_underline)) saw_underline = true;
            },
            else => {},
        }
    }
    try testing.expect(saw_underline);
}

test "scroll list virtualizes visible rows, clamps scroll and reports semantics" {
    const items = [_][]const u8{
        "row 0", "row 1", "row 2", "row 3", "row 4",
        "row 5", "row 6", "row 7", "row 8", "row 9",
    };
    var list = ScrollList.init(items[0..], .{
        .row_height = 20,
        .padding = Edges.all(2),
        .min_width = 100,
        .min_height = 40,
    });
    const rect = Rect{ .x = 0, .y = 0, .width = 120, .height = 44 };
    try testing.expectEqual(@as(f32, 200), list.contentHeight());
    try testing.expectEqual(@as(f32, 160), list.maxScroll(rect));
    const initial_range = list.visibleRange(rect);
    try testing.expectEqual(@as(usize, 0), initial_range.start);
    try testing.expectEqual(@as(usize, 2), initial_range.end);
    try testing.expect(list.scrollBy(100, rect));
    try testing.expectEqual(@as(f32, 100), list.scroll_y);
    const scrolled_range = list.visibleRange(rect);
    try testing.expectEqual(@as(usize, 5), scrolled_range.start);
    try testing.expectEqual(@as(usize, 7), scrolled_range.end);
    try testing.expect(list.scrollBy(1000, rect));
    try testing.expectEqual(@as(f32, 160), list.scroll_y);
    const end_range = list.visibleRange(rect);
    try testing.expectEqual(@as(usize, 8), end_range.start);
    try testing.expectEqual(@as(usize, 10), end_range.end);

    const content = list.contentRect(rect);
    try testing.expect(list.rowAtPoint(rect, .{ .x = content.x + 1, .y = content.y + 1 }) == 8);
    try testing.expect(list.rowAtPoint(rect, .{ .x = rect.width + 10, .y = content.y + 1 }) == null);
    try testing.expect(list.setSelected(1));
    try testing.expect(list.ensureSelectedVisible(rect));
    try testing.expect(list.scroll_y <= 20);
    try testing.expect(list.semantics().role == .list);
    try testing.expectEqualStrings("row 1", list.semantics().name);
    try testing.expect(list.setFocused(true));
    try testing.expect(list.semantics().focused);
    try testing.expect(list.setEnabled(false));
    try testing.expect(!list.focused);

    var bitmap = font.BitmapEngine.init();
    const engine = bitmap.engine();
    var command_storage: [32]paint.Command = undefined;
    var commands = paint.CommandList.initFixed(command_storage[0..]);
    try commands.clear(Color.black);
    list.scroll_y = 0;
    try list.emitBackground(&commands, rect, rect, 1);
    try list.emitDecorations(engine, &commands, rect, rect, 1);
    var saw_list = false;
    for (commands.slice()) |command| {
        switch (command) {
            .fill_rect => |fill| {
                if (fill.color.eql(list.style.scrollbar) or fill.color.eql(list.style.scrollbar_track)) {
                    saw_list = true;
                }
            },
            else => {},
        }
    }
    try testing.expect(saw_list);
}

test "checkbox and switch toggle, measure, paint state and expose semantics" {
    var bitmap = font.BitmapEngine.init();
    const engine = bitmap.engine();
    var checkbox = Checkbox.init("Remember", .{ .font_size = 14, .box_size = 18, .gap = 8 });
    const measure = checkbox.measure(engine, 1);
    try testing.expect(measure.width > 18 + 8);
    try testing.expect(measure.height >= 18);
    try testing.expect(checkbox.semantics().role == .checkbox);
    try testing.expect(checkbox.semantics().checked == false);
    try testing.expect(checkbox.toggle());
    try testing.expect(checkbox.semantics().checked == true);
    try testing.expect(checkbox.setFocused(true));
    try testing.expect(checkbox.semantics().focused);
    try testing.expect(checkbox.setHovered(true));
    try testing.expect(checkbox.setPressed(true));
    try testing.expect(checkbox.setEnabled(false));
    try testing.expect(!checkbox.hovered and !checkbox.pressed and !checkbox.focused);
    try testing.expect(!checkbox.setHovered(true));

    const rect = Rect{ .x = 0, .y = 0, .width = 140, .height = 28 };
    var command_storage: [32]paint.Command = undefined;
    var commands = paint.CommandList.initFixed(command_storage[0..]);
    try commands.clear(Color.black);
    _ = checkbox.setEnabled(true);
    checkbox.checked = true;
    try checkbox.emitBackground(&commands, rect, rect, 1);
    var saw_check = false;
    for (commands.slice()) |command| {
        switch (command) {
            .fill_rect => |fill| if (fill.color.eql(checkbox.style.check)) {
                saw_check = true;
            },
            else => {},
        }
    }
    try testing.expect(saw_check);

    var switch_value = Switch.init("Enabled", .{ .track_width = 40, .track_height = 22, .gap = 10 });
    try testing.expect(switch_value.measure(engine, 1).width > 40 + 10);
    try testing.expect(switch_value.semantics().role == .@"switch");
    try testing.expect(switch_value.semantics().checked == false);
    try testing.expect(switch_value.toggle());
    try testing.expect(switch_value.semantics().checked == true);
    try testing.expect(switch_value.setFocused(true));
    try testing.expect(switch_value.semantics().focused);

    var widget: Widget = .{ .checkbox = checkbox };
    try testing.expect(widget.asCheckbox() != null);
    try testing.expect(widget.semantics().role == .checkbox);
    try testing.expect(widget.setText("Renamed"));
    try testing.expectEqualStrings("Renamed", widget.text());
    try testing.expect(widget.setEnabled(false));
    try testing.expect(!widget.asCheckbox().?.enabled);
    widget = .{ .@"switch" = switch_value };
    try testing.expect(widget.asSwitch() != null);
    try testing.expect(widget.semantics().checked == true);
    try testing.expect(widget.setText("Mode"));
    try testing.expectEqualStrings("Mode", widget.text());
}

test "progress bar clamps value, emits proportional fill and reports semantics" {
    var progress = ProgressBar.init(1.5, .{ .min_width = 120, .height = 10 });
    try testing.expectEqual(@as(f32, 1), progress.value);
    try testing.expect(progress.semantics().role == .progress_bar);
    try testing.expectEqual(@as(?f32, 1), progress.semantics().value);
    try testing.expect(progress.setValue(0.25));
    try testing.expectEqual(@as(f32, 0.25), progress.value);
    try testing.expect(!progress.setValue(0.25));
    try testing.expect(progress.setValue(std.math.nan(f32)));
    try testing.expectEqual(@as(f32, 0), progress.value);
    try testing.expect(progress.setValue(0.5));
    var bitmap = font.BitmapEngine.init();
    const measure = progress.measure(bitmap.engine(), 1);
    try testing.expectEqual(@as(f32, 120), measure.width);
    try testing.expectEqual(@as(f32, 10), measure.height);

    const rect = Rect{ .x = 0, .y = 0, .width = 100, .height = 10 };
    var command_storage: [16]paint.Command = undefined;
    var commands = paint.CommandList.initFixed(command_storage[0..]);
    try commands.clear(Color.black);
    try progress.emitBackground(&commands, rect, rect, 1);
    var saw_fill = false;
    for (commands.slice()) |command| {
        switch (command) {
            .fill_rect => |fill| {
                if (fill.color.eql(progress.style.fill)) {
                    saw_fill = true;
                    try testing.expectApproxEqAbs(@as(f32, 50), fill.rect.width, 0.001);
                }
            },
            else => {},
        }
    }
    try testing.expect(saw_fill);
    var widget: Widget = .{ .progress_bar = progress };
    try testing.expect(widget.asProgressBar() != null);
    try testing.expect(!widget.setText("nope"));
    try testing.expect(!widget.setEnabled(false));
}
